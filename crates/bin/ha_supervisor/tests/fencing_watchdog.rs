mod common;

use std::fs;
use std::time::{Duration, Instant};

use common::*;

use pgrust_ha_supervisor::aux::{AuxControl, AuxStatus};
use pgrust_ha_supervisor::config::Config;
use pgrust_ha_supervisor::engine::Engine;
use pgrust_ha_supervisor::etcd::EtcdClient;
use pgrust_ha_supervisor::fence::{CommandFenceRunner, FenceOutcome, FenceRequest, FenceRunner};
use pgrust_ha_supervisor::lease::parse_lease_state;
use pgrust_ha_supervisor::log::Logger;
use pgrust_ha_supervisor::watchdog::Watchdog;

fn write_script(path: &std::path::Path, body: &str) {
    write_mode(path, body.as_bytes(), 0o755);
}

fn req() -> FenceRequest {
    FenceRequest {
        cluster_id: "cluster-1".into(),
        old_node_id: "old-node".into(),
        old_term: 3,
        new_term: 4,
        reason: "failover".into(),
    }
}

#[test]
fn fence_runner_direct_argv_env_timeout_and_failures() {
    let tmp = TempDir::new("fence-runner");
    let out = tmp.file("out.txt");
    let script = tmp.file("fence.sh");
    write_script(
        &script,
        "#!/bin/sh\nprintf 'arg=<%s>\\n' \"$@\" > \"$1\"\nprintf 'PGRUST_FENCE_NODE=%s\\n' \"$PGRUST_FENCE_NODE\" >> \"$1\"\nprintf 'PGRUST_FENCE_TERM=%s\\n' \"$PGRUST_FENCE_TERM\" >> \"$1\"\nprintf 'PGRUST_FENCE_NEW_TERM=%s\\n' \"$PGRUST_FENCE_NEW_TERM\" >> \"$1\"\nprintf 'PGRUST_FENCE_CLUSTER=%s\\n' \"$PGRUST_FENCE_CLUSTER\" >> \"$1\"\nprintf 'PGRUST_FENCE_REASON=%s\\n' \"$PGRUST_FENCE_REASON\" >> \"$1\"\nenv > \"$2\"\nprintf 'FENCE_OUTPUT_SECRET_CANARY\\n'\nprintf 'FENCE_OUTPUT_SECRET_CANARY\\n' >&2\nexit 0\n",
    );
    let marker = tmp.file("pwned");
    let tricky_arg = format!("literal; touch {}", marker.display());
    // Script's $1 is the selected output path; pass real output path separately.
    let env_dump = tmp.file("env.txt");
    let args_script = tmp.file("fence_args.sh");
    write_script(
        &args_script,
        "#!/bin/sh\nout=\"$1\"; envout=\"$2\"; shift 2\nprintf '%s\\n' \"$@\" > \"$out\"\necho \"PGRUST_FENCE_NODE=$PGRUST_FENCE_NODE\" >> \"$out\"\necho \"PGRUST_FENCE_TERM=$PGRUST_FENCE_TERM\" >> \"$out\"\necho \"PGRUST_FENCE_NEW_TERM=$PGRUST_FENCE_NEW_TERM\" >> \"$out\"\necho \"PGRUST_FENCE_CLUSTER=$PGRUST_FENCE_CLUSTER\" >> \"$out\"\necho \"PGRUST_FENCE_REASON=$PGRUST_FENCE_REASON\" >> \"$out\"\nenv > \"$envout\"\necho FENCE_OUTPUT_SECRET_CANARY\necho FENCE_OUTPUT_SECRET_CANARY >&2\nexit 0\n",
    );
    let mut runner = CommandFenceRunner::new(
        Some(vec![
            args_script.to_string_lossy().into_owned(),
            out.to_string_lossy().into_owned(),
            env_dump.to_string_lossy().into_owned(),
            tricky_arg.clone(),
            "second arg".into(),
        ]),
        Duration::from_secs(2),
    )
    .unwrap();
    let outcome = runner.run(&req());
    assert_eq!(outcome, FenceOutcome::Confirmed);
    assert_eq!(outcome.summary(), "confirmed");
    let out_text = fs::read_to_string(&out).unwrap();
    assert!(out_text.contains(&format!("literal; touch {}", marker.display())));
    assert!(out_text.contains("PGRUST_FENCE_NODE=old-node"));
    assert!(out_text.contains("PGRUST_FENCE_TERM=3"));
    assert!(out_text.contains("PGRUST_FENCE_NEW_TERM=4"));
    assert!(out_text.contains("PGRUST_FENCE_CLUSTER=cluster-1"));
    assert!(out_text.contains("PGRUST_FENCE_REASON=failover"));
    assert!(!marker.exists(), "shell interpretation occurred");
    let env_text = fs::read_to_string(&env_dump).unwrap();
    assert!(env_text.contains("PGRUST_FENCE_NODE=old-node"));
    assert!(env_text.contains("PGRUST_FENCE_REASON=failover"));
    assert!(
        !env_text.contains("PATH="),
        "inherited PATH leaked into fence env"
    );
    assert!(
        !env_text.contains("OPENCODE"),
        "inherited env leaked into fence env"
    );
    // Raw stdout/stderr were discarded; summary has no script output.
    assert!(!outcome.summary().contains("SECRET_CANARY"));

    // Nonzero exit -> unconfirmed with exit code only.
    let bad = tmp.file("fence_exit3.sh");
    write_script(&bad, "#!/bin/sh\necho SECRET_CANARY >&2\nexit 3\n");
    let mut runner = CommandFenceRunner::new(
        Some(vec![bad.to_string_lossy().into_owned()]),
        Duration::from_secs(2),
    )
    .unwrap();
    let outcome = runner.run(&req());
    assert_eq!(outcome, FenceOutcome::NonZero(3));
    assert_eq!(outcome.summary(), "unconfirmed:exit_code=3");
    assert!(!outcome.summary().contains("SECRET_CANARY"));

    // Timeout -> killed and bounded.
    let slow = tmp.file("fence_slow.sh");
    write_script(&slow, "#!/bin/sh\nsleep 5\n");
    let mut runner = CommandFenceRunner::new(
        Some(vec![slow.to_string_lossy().into_owned()]),
        Duration::from_millis(150),
    )
    .unwrap();
    let start = Instant::now();
    let outcome = runner.run(&req());
    assert_eq!(outcome, FenceOutcome::TimedOut);
    assert!(
        start.elapsed() < Duration::from_millis(900),
        "timeout not bounded: {:?}",
        start.elapsed()
    );

    // Missing command / spawn failure fail closed.
    let mut runner = CommandFenceRunner::new(None, Duration::from_secs(1)).unwrap();
    assert_eq!(runner.run(&req()), FenceOutcome::NotConfigured);
    let mut runner = CommandFenceRunner::new(
        Some(vec!["/definitely/not/here".into()]),
        Duration::from_secs(1),
    )
    .unwrap();
    assert!(matches!(runner.run(&req()), FenceOutcome::SpawnFailed(_)));
    assert!(CommandFenceRunner::new(Some(vec![]), Duration::from_secs(1)).is_err());
    let _ = script;
}

struct CapturingAux {
    status: AuxStatus,
    fenced_calls: usize,
    promote_calls: usize,
}

impl AuxControl for CapturingAux {
    fn status(&mut self) -> Result<AuxStatus, String> {
        Ok(self.status.clone())
    }
    fn role(&mut self) -> Result<pgrust_ha_supervisor::aux::AuxRoleInfo, String> {
        Ok(pgrust_ha_supervisor::aux::AuxRoleInfo {
            role: self.status.role.clone(),
            term: self.status.term,
            timeline: Some(1),
            fenced: self.status.fenced,
            incarnation: self.status.incarnation.clone(),
        })
    }
    fn fence(
        &mut self,
        fenced: bool,
        _epoch: u64,
        _incarnation: &str,
        _reason: &str,
    ) -> Result<pgrust_ha_supervisor::aux::AuxFenceResult, String> {
        if fenced {
            self.fenced_calls += 1;
        }
        self.status.fenced = fenced;
        Ok(pgrust_ha_supervisor::aux::AuxFenceResult {
            fenced,
            terminated: Some(0),
        })
    }
    fn promote(
        &mut self,
        epoch: u64,
        _incarnation: &str,
        expected_term: u64,
        _wait: u64,
    ) -> Result<pgrust_ha_supervisor::aux::AuxPromoteResult, String> {
        self.promote_calls += 1;
        self.status.role = "primary".into();
        self.status.fenced = false;
        self.status.epoch = epoch;
        self.status.term = Some(expected_term);
        Ok(pgrust_ha_supervisor::aux::AuxPromoteResult {
            promoted: true,
            term: Some(expected_term),
            timeline: Some(1),
        })
    }
}

#[test]
fn fence_failure_output_secret_not_in_supervisor_logs_and_no_promote() {
    let tmp = TempDir::new("fence-secret");
    let pki = gen_pki(&tmp.file("pki"));
    let fake = FakeEtcd::start(None);
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let script = tmp.file("leaky-fence.sh");
    write_script(
        &script,
        "#!/bin/sh\necho SUPERSECRET_FENCE_STDOUT\necho SUPERSECRET_FENCE_STDERR >&2\nexit 9\n",
    );
    let mut cfg: Config = make_config(tmp.path(), "node-a", &fake.url(), &pki);
    cfg.fencing_command = Some(vec![script.to_string_lossy().into_owned()]);
    cfg.fencing_timeout_seconds = 1;
    cfg.lease_state_file = tmp.file("lease.state").to_string_lossy().into_owned();
    let aux = CapturingAux {
        status: AuxStatus {
            role: "standby".into(),
            fenced: false,
            epoch: 1,
            incarnation: Some("1".into()),
            term: Some(1),
        },
        fenced_calls: 0,
        promote_calls: 0,
    };
    let etcd = EtcdClient::new(&[fake.url()], "", "", "", true, 800, None).unwrap();
    let (logger, logs) = Logger::capture("test-cluster", "node-a");
    let mut engine = Engine::with_clients(
        &cfg,
        etcd,
        Box::new(aux),
        Box::new(CommandFenceRunner::from_config(&cfg).unwrap()),
        logger,
        Watchdog::disabled(),
    )
    .unwrap();
    engine.startup().unwrap();
    engine.step();
    assert!(!engine.is_leader());
    let state = parse_lease_state(&fs::read_to_string(&cfg.lease_state_file).unwrap()).unwrap();
    assert_eq!(state.role.as_str(), "standby");
    assert_eq!(state.lease_remaining_ms, 0);
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"2");
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    let last = fake.key("/pgrust/test-cluster/ha/last_leader").unwrap();
    assert!(String::from_utf8_lossy(&last).contains("old-node"));
    let log_text = String::from_utf8_lossy(&logs.lock().unwrap()).into_owned();
    assert!(
        !log_text.contains("SUPERSECRET_FENCE"),
        "secret leaked to logs: {log_text}"
    );
    assert!(log_text.contains("unconfirmed:exit_code=9"), "{log_text}");
    let calls = &log_text;
    assert!(!calls.contains("leader_ready"), "{calls}");
}

#[test]
fn watchdog_notify_filesystem_and_abstract_socket() {
    let tmp = TempDir::new("watchdog");
    let rx = WatchdogReceiver::new(tmp.path());
    let socket = rx.path.to_string_lossy().into_owned();
    let mut wd = Watchdog::for_socket(true, Some(socket));
    assert!(wd.enabled());
    wd.ready();
    assert_eq!(rx.recv().as_deref(), Some("READY=1"));
    wd.watchdog();
    assert_eq!(rx.recv().as_deref(), Some("WATCHDOG=1"));
    wd.stopping();
    assert_eq!(rx.recv().as_deref(), Some("STOPPING=1"));
    assert!(!wd.last_send_failed());

    let mut disabled = Watchdog::for_socket(false, Some(rx.path.to_string_lossy().into_owned()));
    assert!(!disabled.enabled());
    disabled.ready();
    assert!(rx.recv().is_none());
    let mut bad = Watchdog::for_socket(
        true,
        Some(tmp.file("missing-socket").to_string_lossy().into_owned()),
    );
    bad.ready();
    assert!(bad.last_send_failed());

    // NOTIFY_SOCKET environment read path.
    std::env::set_var("NOTIFY_SOCKET", &rx.path);
    let mut from_env = Watchdog::from_config(true);
    assert!(from_env.enabled());
    from_env.ready();
    assert_eq!(rx.recv().as_deref(), Some("READY=1"));
    std::env::remove_var("NOTIFY_SOCKET");
    let no_notify = Watchdog::from_config(true);
    assert!(!no_notify.enabled());

    #[cfg(target_os = "linux")]
    {
        use std::os::linux::net::SocketAddrExt;
        use std::os::unix::net::{SocketAddr, UnixDatagram};
        let name = format!("pgrust-ha-wd-{}", std::process::id());
        let addr = SocketAddr::from_abstract_name(name.as_bytes()).unwrap();
        let bind = UnixDatagram::bind_addr(&addr).unwrap();
        bind.set_read_timeout(Some(Duration::from_millis(500)))
            .unwrap();
        let mut wd = Watchdog::for_socket(true, Some(format!("@{name}")));
        wd.ready();
        let mut buf = [0u8; 64];
        let n = bind.recv(&mut buf).unwrap();
        assert_eq!(&buf[..n], b"READY=1");
    }
}

#[test]
fn fence_runner_ignores_arguments_as_code() {
    let tmp = TempDir::new("fence-no-shell");
    let marker = tmp.file("injected");
    let script = tmp.file("noop.sh");
    write_script(&script, "#!/bin/sh\nexit 0\n");
    let mut runner = CommandFenceRunner::new(
        Some(vec![
            script.to_string_lossy().into_owned(),
            format!("$(touch {})", marker.display()),
            format!(";touch {}", marker.display()),
            "`touch x`".into(),
        ]),
        Duration::from_secs(1),
    )
    .unwrap();
    assert_eq!(runner.run(&req()), FenceOutcome::Confirmed);
    assert!(!marker.exists());
}
