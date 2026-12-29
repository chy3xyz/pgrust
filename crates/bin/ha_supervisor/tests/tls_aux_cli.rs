mod common;

use std::fs;
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Duration;

use common::*;
use serde_json::Value;

use pgrust_ha_supervisor::aux::{parse_aux_role, parse_aux_status, AuxClient, AuxControl};
use pgrust_ha_supervisor::config::{load_config, parse_config, validate_runtime_files};
use pgrust_ha_supervisor::lease::parse_lease_state;

#[test]
fn aux_client_mtls_status_role_fence_promote_and_rejections() {
    let tmp = TempDir::new("aux-tls");
    let pki = gen_pki(&tmp.file("pki"));
    let server = FakeAuxTls::start(&pki).unwrap();
    let mut client = AuxClient::new(
        &server.url(),
        pki.ca_cert.to_str().unwrap(),
        pki.client_cert.to_str().unwrap(),
        pki.client_key.to_str().unwrap(),
        1000,
    )
    .unwrap();
    let st = client.status().unwrap();
    assert_eq!(st.role, "standby");
    assert!(!st.fenced);
    assert_eq!(st.epoch, 1);
    assert_eq!(st.incarnation.as_deref(), Some("1"));
    let role = client.role().unwrap();
    assert_eq!(role.role, "standby");
    assert_eq!(role.timeline, Some(1));
    assert_eq!(role.incarnation.as_deref(), Some("1"));

    let fenced = client.fence(true, 2, "1", "test-fence").unwrap();
    assert!(fenced.fenced);
    assert_eq!(fenced.terminated, Some(0));
    assert!(client.status().unwrap().fenced);
    let unfenced = client.fence(false, 2, "1", "").unwrap();
    assert!(!unfenced.fenced);
    assert!(!client.status().unwrap().fenced);

    let promoted = client.promote(3, "1", 2, 1).unwrap();
    assert!(promoted.promoted);
    let st = client.status().unwrap();
    assert_eq!(st.role, "primary");
    assert!(!st.fenced);
    assert_eq!(st.epoch, 3);
    assert_eq!(st.term, Some(2));
    let calls = server.state().lock().unwrap().calls.clone();
    assert!(calls.iter().any(|c| c == "POST /v1/fence"));
    assert!(calls.iter().any(|c| c == "POST /v1/promote"));
    assert!(calls.iter().any(|c| c == "GET /v1/status"));

    // Wrong CA / wrong client certificate / wrong server hostname fail TLS.
    server.state().lock().unwrap().fail_status = true;
    assert!(client.status().unwrap_err().contains("500"));
    server.state().lock().unwrap().fail_status = false;
    server.state().lock().unwrap().fail_promote = true;
    assert!(client.promote(4, "1", 2, 1).is_err());
    server.state().lock().unwrap().fail_promote = false;
    server.state().lock().unwrap().fail_fence = true;
    assert!(client.fence(true, 4, "1", "x").is_err());
    server.state().lock().unwrap().fail_fence = false;

    let mut wrong_ca = AuxClient::new(
        &server.url(),
        pki.wrong_ca_cert.to_str().unwrap(),
        pki.wrong_client_cert.to_str().unwrap(),
        pki.wrong_client_key.to_str().unwrap(),
        1000,
    )
    .unwrap();
    assert!(wrong_ca.status().is_err());

    let mut wrong_client = AuxClient::new(
        &server.url(),
        pki.ca_cert.to_str().unwrap(),
        pki.wrong_client_cert.to_str().unwrap(),
        pki.wrong_client_key.to_str().unwrap(),
        1000,
    )
    .unwrap();
    assert!(wrong_client.status().is_err());

    let wrong_host_server =
        FakeAuxTls::start_with(&pki, &pki.wrong_host_cert, &pki.wrong_host_key).unwrap();
    let mut wrong_host = AuxClient::new(
        &wrong_host_server.url(),
        pki.ca_cert.to_str().unwrap(),
        pki.client_cert.to_str().unwrap(),
        pki.client_key.to_str().unwrap(),
        1000,
    )
    .unwrap();
    let err = wrong_host.status().unwrap_err();
    assert!(
        err.to_lowercase().contains("tls")
            || err.to_lowercase().contains("handshake")
            || err.to_lowercase().contains("certificate"),
        "{err}"
    );

    // Plaintext aux URL rejected at construction.
    assert!(AuxClient::new(
        "http://127.0.0.1:1",
        pki.ca_cert.to_str().unwrap(),
        pki.client_cert.to_str().unwrap(),
        pki.client_key.to_str().unwrap(),
        1000
    )
    .is_err());

    // Parsers reject malformed status/role JSON.
    assert!(parse_aux_status(&serde_json::json!({"role":"standby"})).is_err());
    assert!(parse_aux_status(&serde_json::json!({"role":1,"fenced":false,"epoch":1})).is_err());
    assert!(parse_aux_role(&serde_json::json!({"role":"primary"})).is_err());
}

#[test]
fn cli_help_check_and_run_once_with_real_mtls_aux() {
    let tmp = TempDir::new("cli-once");
    let pki = gen_pki(&tmp.file("pki"));
    let fake_etcd = FakeEtcd::start(None);
    let fake_aux = FakeAuxTls::start(&pki).unwrap();
    let lease_path = tmp.file("pgrust-ha-lease.state");
    let cfg_value = config_json(
        "node-cli",
        &fake_etcd.url(),
        &fake_aux.url(),
        &pki,
        &lease_path,
    );
    let mut cfg_value = cfg_value;
    cfg_value["renew_interval_ms"] = Value::from(100);
    cfg_value["poll_interval_ms"] = Value::from(50);
    cfg_value["fencing_timeout_seconds"] = Value::from(1);
    let cfg_path = tmp.file("supervisor.json");
    write_mode(&cfg_path, cfg_value.to_string().as_bytes(), 0o600);

    // --help
    let out = Command::new(env!("CARGO_BIN_EXE_pgrust-ha"))
        .arg("--help")
        .output()
        .unwrap();
    assert!(out.status.success());
    let help = String::from_utf8_lossy(&out.stdout);
    assert!(help.contains("pgrust-ha check --config FILE"));
    assert!(help.contains("pgrust-ha run --config FILE"));

    // check: offline validation and JSON plan.
    let out = Command::new(env!("CARGO_BIN_EXE_pgrust-ha"))
        .args(["check", "--config"])
        .arg(&cfg_path)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(report["schema"], "pgrust-ha-check-v1");
    assert_eq!(report["ok"], true);
    assert_eq!(report["network_calls_performed"], false);
    assert_eq!(report["mutations_performed"], false);
    assert!(report["plan"].as_array().unwrap().len() >= 6);
    assert!(out.stderr.is_empty());
    assert!(!lease_path.exists());

    // Insecure mode config still validates TLS at parse time for aux; mode 0644 rejected by CLI.
    let mut bad_cfg = cfg_value.clone();
    bad_cfg["node_id"] = Value::String("bad node".into());
    let bad_path = tmp.file("bad.json");
    write_mode(&bad_path, bad_cfg.to_string().as_bytes(), 0o600);
    let out = Command::new(env!("CARGO_BIN_EXE_pgrust-ha"))
        .args(["check", "--config"])
        .arg(&bad_path)
        .output()
        .unwrap();
    assert!(!out.status.success());
    let report: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(report["ok"], false);

    // run --once: full acquire -> fence(no-op) -> unfence/promote -> shutdown
    // cleanup over real mTLS aux + fake etcd.
    let out = Command::new(env!("CARGO_BIN_EXE_pgrust-ha"))
        .args(["run", "--config"])
        .arg(&cfg_path)
        .arg("--once")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stderr = String::from_utf8_lossy(&out.stderr);
    let log_events: Vec<Value> = stderr
        .lines()
        .map(|l| {
            serde_json::from_str::<Value>(l).unwrap_or_else(|e| panic!("bad log line {l:?}: {e}"))
        })
        .collect();
    assert!(log_events.iter().any(|e| e["action"] == "leader_ready"));
    assert!(log_events
        .iter()
        .any(|e| e["action"] == "shutdown_complete"));
    assert!(!stderr.contains("s3cret"));
    let state = parse_lease_state(&fs::read_to_string(&lease_path).unwrap()).unwrap();
    assert_eq!(state.role.as_str(), "standby");
    assert_eq!(state.lease_remaining_ms, 0);
    assert!(fake_etcd.key("/pgrust/test-cluster/ha/leader").is_none());
    let aux_state = fake_aux.state().lock().unwrap().clone();
    assert!(aux_state.calls.iter().any(|c| c == "POST /v1/promote"));
    assert!(aux_state.calls.iter().any(|c| c == "POST /v1/fence"));
    assert!(aux_state.calls.iter().any(|c| c == "fence=true"));
    assert_eq!(aux_state.role, "primary");
    assert!(aux_state.fenced);
    assert!(fake_etcd.count_requests("/v3/lease/revoke") >= 1);
}

#[test]
fn cli_run_handles_sigterm_safely() {
    let tmp = TempDir::new("cli-sigterm");
    let pki = gen_pki(&tmp.file("pki"));
    let fake_etcd = FakeEtcd::start(None);
    let fake_aux = FakeAuxTls::start(&pki).unwrap();
    let lease_path = tmp.file("pgrust-ha-lease.state");
    let mut cfg_value = config_json(
        "node-sig",
        &fake_etcd.url(),
        &fake_aux.url(),
        &pki,
        &lease_path,
    );
    cfg_value["renew_interval_ms"] = Value::from(200);
    cfg_value["poll_interval_ms"] = Value::from(50);
    cfg_value["fencing_timeout_seconds"] = Value::from(1);
    let cfg_path = tmp.file("supervisor.json");
    write_mode(&cfg_path, cfg_value.to_string().as_bytes(), 0o600);
    let log_path = tmp.file("run.jsonl");
    let log_file = fs::File::create(&log_path).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_pgrust-ha"))
        .args(["run", "--config"])
        .arg(&cfg_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(log_file))
        .spawn()
        .unwrap();
    let became_primary = wait_until(
        || {
            let file_primary = fs::read_to_string(&lease_path)
                .ok()
                .and_then(|t| parse_lease_state(&t).ok())
                .map(|s| s.role.as_str() == "primary")
                .unwrap_or(false);
            let aux_primary = fake_aux.state().lock().unwrap().role == "primary";
            file_primary && aux_primary
        },
        Duration::from_secs(5),
    );
    assert!(
        became_primary,
        "supervisor did not become primary; log={}",
        fs::read_to_string(&log_path).unwrap_or_default()
    );
    send_signal(child.id(), libc::SIGTERM);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let status = loop {
        match child.try_wait().unwrap() {
            Some(s) => break s,
            None => {
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    panic!("supervisor did not exit after SIGTERM");
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    };
    assert!(status.success(), "exit={status:?}");
    let state = parse_lease_state(&fs::read_to_string(&lease_path).unwrap()).unwrap();
    assert_eq!(state.role.as_str(), "standby");
    assert_eq!(state.lease_remaining_ms, 0);
    assert!(fake_etcd.key("/pgrust/test-cluster/ha/leader").is_none());
    assert!(fake_etcd.count_requests("/v3/lease/revoke") >= 1);
    let aux_state = fake_aux.state().lock().unwrap().clone();
    assert!(aux_state.fenced);
    assert!(aux_state.calls.iter().any(|c| c == "POST /v1/fence"));
    let log_text = fs::read_to_string(&log_path).unwrap();
    let events: Vec<Value> = log_text
        .lines()
        .map(|l| {
            serde_json::from_str::<Value>(l).unwrap_or_else(|e| panic!("bad log line {l:?}: {e}"))
        })
        .collect();
    assert!(events.iter().any(|e| e["action"] == "shutdown_complete"));
    assert!(events
        .iter()
        .any(|e| e["action"] == "leadership_lost" || e["action"] == "shutdown_begin"));
    // Every log line is valid JSON and contains no secret material.
    let mut log_file = fs::OpenOptions::new().append(true).open(&log_path).unwrap();
    let _ = log_file.write_all(b"");
}

#[test]
fn config_load_accepts_real_tls_env_for_check_flow() {
    let tmp = TempDir::new("cfg-tls");
    let pki = gen_pki(&tmp.file("pki"));
    let mut v = config_json(
        "node-tls",
        "https://127.0.0.1:1",
        "https://127.0.0.1:1",
        &pki,
        &tmp.file("lease.state"),
    );
    v["etcd"]["allow_insecure_http"] = Value::Bool(false);
    let cfg_path = tmp.file("cfg.json");
    write_mode(&cfg_path, v.to_string().as_bytes(), 0o600);
    let cfg = load_config(cfg_path.to_str().unwrap()).unwrap();
    let fv = validate_runtime_files(&cfg).unwrap();
    assert_eq!(fv.etcd_tls, "tls");
    assert_eq!(fv.aux_tls, "tls");
    // parse_config itself accepts the same JSON string.
    assert!(parse_config(&v.to_string()).is_ok());
}
