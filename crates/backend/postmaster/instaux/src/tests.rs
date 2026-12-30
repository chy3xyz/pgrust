use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};

use instaux_seams::{ExtValue, ExternalSample};
use openssl::asn1::Asn1Time;
use openssl::bn::BigNum;
use openssl::ec::{EcGroup, EcKey};
use openssl::hash::MessageDigest;
use openssl::nid::Nid;
use openssl::pkey::{PKey, Private};
use openssl::ssl::{
    SslAcceptor, SslConnector, SslFiletype, SslMethod, SslSession, SslSessionCacheMode, SslVersion,
};
use openssl::x509::extension::{BasicConstraints, SubjectAlternativeName};
use openssl::x509::{X509Name, X509};
use serde_json::{json, Value};

use crate::config::{self, ConfigState, Effective};
use crate::http::{read_request, HttpError, Request};
use crate::liveness::LiveView;
use crate::probes::{self, Thresholds, View};
use crate::sample::{Identity, Recovery, Sample, Usage};
use crate::shared::{PM_HOT_STANDBY, PM_RUN, PM_STARTUP};
use crate::tls::{admin_allowed, build_acceptor, peer_identities, CertInfo, TlsFiles};

const GOLDEN: &str = include_str!("../tests/golden/status_v1.json");

const FROZEN_KEYS: &[&str] = &[
    "config",
    "config.applied_hash",
    "config.decreased_sensitive",
    "config.pending_restart",
    "config.restart_ready",
    "connections",
    "connections.current",
    "connections.max",
    "crash_restart",
    "disk",
    "disk.data",
    "disk.wal",
    "disk.wal_budget_bytes",
    "epoch",
    "ext",
    "fence_reason",
    "fenced",
    "identity",
    "identity.cluster",
    "identity.incarnation",
    "identity.instance",
    "identity.system_identifier",
    "identity.version",
    "lag",
    "lag.bytes",
    "lag.ms",
    "liveness",
    "liveness.commit_age_ms",
    "liveness.lsn",
    "liveness.seq",
    "liveness.source",
    "liveness.write_wedged",
    "lsn",
    "lsn.durable",
    "lsn.flush",
    "lsn.insert",
    "lsn.log_end",
    "lsn.receive",
    "lsn.replay",
    "probes",
    "probes.live",
    "probes.live.ok",
    "probes.live.reason",
    "probes.ready",
    "probes.ready.ok",
    "probes.ready.reason",
    "probes.startup",
    "probes.startup.ok",
    "probes.startup.reason",
    "role",
    "sample_age_ms",
    "schema",
    "server_state",
    "term",
    "timeline",
    "tls",
    "tls.aux",
    "tls.aux.not_after",
    "tls.aux.serial",
    "tls.server",
    "tls.server.not_after",
    "tls.server.serial",
    "disk.data.avail_bytes",
    "disk.data.total_bytes",
    "disk.wal.avail_bytes",
    "disk.wal.total_bytes",
];

const NULLABLE_OBJECTS: [&str; 5] = ["ext", "disk.data", "disk.wal", "tls.aux", "tls.server"];

fn limits() -> Thresholds {
    Thresholds {
        ready_commit_age_ms: 5_000,
        ready_lag_ms: 10_000,
        startup_stall_ms: 60_000,
        wedge_ms: 10_000,
    }
}

fn fixture() -> Sample {
    Sample {
        taken_ms: 10_000,
        identity: Identity {
            cluster: "t-123".into(),
            instance: "t-123-1".into(),
            incarnation: "3".into(),
            system_identifier: 7_412_345_678_901_234_567,
            version: "0.3 (PostgreSQL 18.6)".into(),
        },
        recovery: Recovery::Done,
        hot_standby: false,
        timeline: 2,
        insert_lsn: Some(0x3_0000_0060),
        flush_lsn: Some(0x3_0000_0060),
        receive_lsn: None,
        replay_lsn: None,
        progress_ms: 9_000,
        external: ExternalSample {
            term: Some(5),
            durable_lsn: Some(0x3_0000_0060),
            log_end_lsn: Some(0x3_0000_0060),
            ext: vec![
                ("archive_lsn".into(), ExtValue::Text("3/0".into())),
                ("consumers".into(), ExtValue::Int(2)),
            ],
        },
        live: LiveView {
            source: "local",
            seq: 42,
            lsn: Some(0x3_0000_0060),
            acked_ms: Some(9_800),
            external_wedged: false,
        },
        lag_bytes: None,
        lag_ms: None,
        config: ConfigState {
            applied_hash: Some("ab".repeat(32)),
            pending_restart: vec!["shared_buffers".into()],
            decreased: vec![("max_connections".into(), 50)],
            restart_ready: true,
        },
        data_disk: Some(Usage {
            total_bytes: 100 << 30,
            avail_bytes: 60 << 30,
        }),
        wal_disk: Some(Usage {
            total_bytes: 20 << 30,
            avail_bytes: 19 << 30,
        }),
        wal_budget_bytes: 1 << 30,
        connections: 3,
        max_connections: 100,
        tls_aux: Some(CertInfo {
            serial: "1A2B".into(),
            not_after: 1_800_000_000,
        }),
        tls_server: Some(CertInfo {
            serial: "3C4D".into(),
            not_after: 1_790_000_000,
        }),
    }
}

fn view(s: Option<&Sample>) -> View<'_> {
    View {
        now_ms: 10_100,
        pm_state: PM_RUN,
        fatal_error: false,
        pm_state_ms: 1_000,
        started_ms: 500,
        sample: s,
        epoch: 7,
        fenced: false,
        fence_reason: String::new(),
        write_wedged: false,
        limits: limits(),
        ha_lease: None,
    }
}

fn key_paths(v: &Value, prefix: &str, full: bool, out: &mut Vec<String>) {
    if let Value::Object(m) = v {
        for (k, child) in m {
            let p = if prefix.is_empty() {
                k.clone()
            } else {
                format!("{prefix}.{k}")
            };
            out.push(p.clone());
            if p != "ext" && (full || !NULLABLE_OBJECTS.contains(&p.as_str())) {
                key_paths(child, &p, full, out);
            }
        }
    }
}

fn keys_of(json: &str, full: bool) -> Vec<String> {
    let v: Value = serde_json::from_str(json).expect("status is JSON");
    let mut out = Vec::new();
    key_paths(&v, "", full, &mut out);
    out.sort();
    out
}

fn frozen(full: bool) -> Vec<String> {
    let mut f: Vec<String> = FROZEN_KEYS
        .iter()
        .filter(|k| {
            full || !NULLABLE_OBJECTS
                .iter()
                .any(|n| k.starts_with(&format!("{n}.")))
        })
        .map(|k| k.to_string())
        .collect();
    f.sort();
    f
}

#[test]
fn status_v1_matches_golden() {
    let s = fixture();
    let rendered = crate::status::render(&view(Some(&s)));
    if std::env::var_os("INSTAUX_BLESS").is_some() {
        std::fs::write(
            concat!(env!("CARGO_MANIFEST_DIR"), "/tests/golden/status_v1.json"),
            format!("{rendered}\n"),
        )
        .unwrap();
        return;
    }
    assert_eq!(
        rendered,
        GOLDEN.trim_end(),
        "status schema v1 is frozen: bump the schema, never edit in place"
    );
}

#[test]
fn status_v1_key_set_is_frozen_with_and_without_a_sample() {
    let s = fixture();
    assert_eq!(
        keys_of(&crate::status::render(&view(Some(&s))), true),
        frozen(true)
    );
    assert_eq!(
        keys_of(&crate::status::render(&view(None)), false),
        frozen(false)
    );
    assert_eq!(keys_of(GOLDEN, true), frozen(true));
    assert_eq!(
        crate::status::STATUS_SCHEMA,
        "pgrust.instance_aux.status/v1"
    );
}

#[test]
fn ready_follows_acknowledged_liveness_commits() {
    let mut s = fixture();
    assert!(probes::ready(&view(Some(&s))).ok);
    s.live.acked_ms = Some(10_100 - 5_001);
    let r = probes::ready(&view(Some(&s)));
    assert!(!r.ok && r.reason.unwrap().contains("acknowledged liveness commit"));
    s.live.acked_ms = None;
    assert!(!probes::ready(&view(Some(&s))).ok);
    let s = fixture();
    let mut v = view(Some(&s));
    v.write_wedged = true;
    assert!(!probes::ready(&v).ok);
    v.write_wedged = false;
    v.fenced = true;
    assert!(!probes::ready(&v).ok);
}

#[test]
fn ready_and_role_during_recovery_and_on_standby() {
    let mut s = fixture();
    s.recovery = Recovery::Crash;
    let mut v = view(Some(&s));
    v.pm_state = PM_STARTUP;
    assert_eq!(probes::role(&v), "recovering");
    assert!(!probes::ready(&v).ok);
    assert!(probes::live(&v).ok);
    assert!(
        probes::startup(&v).ok,
        "recovery made progress within the stall window"
    );
    v.now_ms = 9_000 + 60_001;
    assert!(
        !probes::startup(&v).ok,
        "no progress for longer than the stall window"
    );
    assert!(probes::live(&v).ok, "liveness never depends on the server");
    v.fatal_error = true;
    assert_eq!(probes::role(&v), "recovering");
    let mut s = fixture();
    s.recovery = Recovery::Archive;
    s.hot_standby = true;
    s.lag_ms = Some(9_000);
    let mut v = view(Some(&s));
    v.pm_state = PM_HOT_STANDBY;
    assert_eq!(probes::role(&v), "standby");
    assert!(probes::ready(&v).ok);
    s.lag_ms = Some(10_001);
    let mut v = view(Some(&s));
    v.pm_state = PM_HOT_STANDBY;
    assert!(!probes::ready(&v).ok);
}

#[test]
fn ready_fails_on_a_stale_sample() {
    let s = fixture();
    let mut v = view(Some(&s));
    v.now_ms = s.taken_ms + probes::SAMPLE_STALE_MS + 1;
    let r = probes::ready(&v);
    assert!(!r.ok && r.reason.unwrap().contains("sample"));
}

#[test]
fn cnpg_7045_parameter_names_are_refused_by_shape() {
    for bad in [
        "log_diconnections=",
        "#\narchive_command",
        "1work_mem",
        "a..b",
        "",
        "work mem",
        "a.",
        ".a",
    ] {
        assert!(!config::name_shape_ok(bad), "{bad:?}");
    }
    for good in [
        "work_mem",
        "log_disconnections",
        "pgrust.instance_aux",
        "auto_explain.log_min_duration",
        "a$b",
    ] {
        assert!(config::name_shape_ok(good), "{good:?}");
    }
}

#[test]
fn rendered_values_escape_like_the_config_lexer() {
    let params = vec![
        ("a".to_string(), "it's".to_string()),
        ("b".to_string(), "c:\\x\n\t\u{8}\u{c}\r".to_string()),
    ];
    let text = config::render(&params);
    assert!(text.contains("a = 'it''s'\n"), "{text}");
    assert!(text.contains("b = 'c:\\\\x\\n\\t\\b\\f\\r'\n"), "{text}");
    let mut vars = Vec::new();
    guc_file::ParseConfigFp(
        text.as_bytes(),
        std::path::Path::new("managed.conf"),
        0,
        types_error::LOG,
        &mut vars,
    )
    .expect("the rendering parses");
    let got: Vec<(String, String)> = vars
        .iter()
        .map(|v| {
            (
                v.name.clone().unwrap_or_default(),
                v.value.clone().unwrap_or_default(),
            )
        })
        .collect();
    assert_eq!(got, params);
}

#[test]
fn startup_cross_checks_refuse_what_kills_the_next_start() {
    let parsed = vec![
        ("superuser_reserved_connections".to_string(), 3),
        ("reserved_connections".to_string(), 0),
        ("max_connections".to_string(), 3),
        ("wal_level".to_string(), 0),
        ("archive_mode".to_string(), 1),
        ("max_wal_senders".to_string(), 10),
        ("summarize_wal".to_string(), 0),
        ("min_wal_size".to_string(), 16),
        ("max_wal_size".to_string(), 1024),
    ];
    let r = config::startup_checks(&Effective::for_tests(&parsed), 16);
    let msgs: Vec<&str> = r.iter().map(|r| r.message.as_str()).collect();
    assert_eq!(r.len(), 4, "{msgs:?}");
    assert!(msgs[0].contains("must be less than \"max_connections\""));
    assert!(msgs[1].contains("WAL archival cannot be enabled"));
    assert!(msgs[2].contains("WAL streaming"));
    assert!(msgs[3].contains("\"min_wal_size\" must be at least twice"));
}

#[test]
fn http_requests_parse_and_bound() {
    let raw = b"POST /v1/config/check?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello";
    let r = read_request(&mut &raw[..]).unwrap();
    assert_eq!(
        r,
        Request {
            method: "POST".into(),
            path: "/v1/config/check".into(),
            body: b"hello".to_vec()
        }
    );
    let chunked = b"POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n";
    assert_eq!(
        read_request(&mut &chunked[..]),
        Err(HttpError::Unsupported("transfer-encoding"))
    );
    let big = format!(
        "POST / HTTP/1.1\r\nContent-Length: {}\r\n\r\n",
        crate::http::MAX_BODY + 1
    );
    assert_eq!(read_request(&mut big.as_bytes()), Err(HttpError::TooLarge));
    assert_eq!(
        read_request(&mut &b"GARBAGE\r\n\r\n"[..]),
        Err(HttpError::Malformed("request line"))
    );
    assert_eq!(read_request(&mut &b""[..]), Err(HttpError::Closed));
}

#[test]
fn admin_identities_match_exactly_or_by_prefix() {
    let ids = vec!["pfa@node-7".to_string(), "spiffe://pf/pfa".to_string()];
    assert!(admin_allowed(&ids, "pfd, pfa@*"));
    assert!(admin_allowed(&ids, "\"spiffe://pf/pfa\""));
    assert!(!admin_allowed(&ids, "pfd"));
    assert!(!admin_allowed(&ids, ""));
    assert!(!admin_allowed(&[], "*"));
}

#[test]
fn persisted_state_round_trips() {
    let p = crate::state::Persisted {
        epoch: 42,
        fenced: true,
        reason: "term superseded\nby 7".into(),
    };
    let q = crate::state::parse(&crate::state::render(&p));
    assert_eq!(
        (q.epoch, q.fenced, q.reason.as_str()),
        (42, true, "term supersededby 7")
    );
    assert_eq!(crate::state::parse(""), crate::state::Persisted::default());
}

fn lease_text(
    schema: &str,
    term: u64,
    epoch: u64,
    role: &str,
    leader: &str,
    renew_seq: u64,
    ttl: u64,
    remaining: u64,
    updated: i64,
) -> String {
    format!(
        "schema={schema}\nterm={term}\nepoch={epoch}\nrole={role}\nleader={leader}\nrenew_seq={renew_seq}\nlease_ttl_ms={ttl}\nlease_remaining_ms={remaining}\nupdated_unix_ms={updated}\n"
    )
}

const TEST_WALL_MS: i64 = 1_700_000_000_000;

fn valid_lease(term: u64, epoch: u64, role: &str, renew_seq: u64, remaining: u64) -> Vec<u8> {
    lease_text(
        "pgrust-ha-lease-v1",
        term,
        epoch,
        role,
        "node-1",
        renew_seq,
        10_000,
        remaining,
        1_700_000_000_000,
    )
    .into_bytes()
}

#[test]
fn ha_lease_parser_accepts_contract_and_rejects_bad_schema() {
    let ok = crate::ha::parse_lease(&valid_lease(7, 3, "primary", 11, 5000)).unwrap();
    assert_eq!(ok.term, 7);
    assert_eq!(ok.epoch, 3);
    assert_eq!(ok.role, crate::ha::Role::Primary);
    assert_eq!(ok.leader, "node-1");
    assert_eq!(ok.renew_seq, 11);
    assert_eq!(ok.lease_ttl_ms, 10_000);
    assert_eq!(ok.lease_remaining_ms, 5000);
    assert_eq!(ok.updated_unix_ms, 1_700_000_000_000);

    let base = |f: &dyn Fn(&mut String)| {
        let mut t = String::from_utf8(valid_lease(1, 1, "standby", 0, 10_000)).unwrap();
        f(&mut t);
        crate::ha::parse_lease(t.as_bytes())
    };
    assert!(base(&|t| *t = t.replace("pgrust-ha-lease-v1", "pgrust-ha-lease-v2")).is_err());
    assert!(base(&|t| *t = t.replacen("term=1", "term=0", 1)).is_err());
    assert!(base(&|t| *t = t.replacen("epoch=1", "epoch=0", 1)).is_err());
    assert!(base(&|t| *t = t.replace("role=standby", "role=leader")).is_err());
    assert!(base(&|t| *t = t.replace("leader=node-1", "leader=bad leader")).is_err());
    assert!(
        base(&|t| *t = t.replace("leader=node-1", &format!("leader={}", "a".repeat(129)))).is_err()
    );
    assert!(
        base(&|t| *t = t.replace("lease_remaining_ms=10000", "lease_remaining_ms=10001")).is_err()
    );
    assert!(base(&|t| *t = t.replace("lease_ttl_ms=10000", "lease_ttl_ms=0")).is_err());
    assert!(base(&|t| *t = t.replace("lease_ttl_ms=10000", "lease_ttl_ms=3600001")).is_err());
    assert!(base(&|t| *t = t.replace("renew_seq=0", "renew_seq=-1")).is_err());
    assert!(
        base(&|t| *t = t.replace("updated_unix_ms=1700000000000", "updated_unix_ms=-1")).is_err()
    );
    assert!(
        base(&|t| *t = t.replace("updated_unix_ms=1700000000000", "updated_unix_ms=1.5")).is_err()
    );
    assert!(base(&|t| t.push_str("extra=1\n")).is_err());
    assert!(base(&|t| t.push_str("term=2\n")).is_err());
    assert!(base(&|t| t.push('\n')).is_err());
    assert!(base(&|t| *t = t.replacen("schema=pgrust-ha-lease-v1\n", "", 1)).is_err());
    assert!(base(&|t| *t = t.replace("term=1\n", "term=1 \n")).is_err());
    assert!(crate::ha::parse_lease(&[0xff, 0xfe]).is_err());
    assert!(crate::ha::parse_lease(b"").is_err());
    let mut no_newline = valid_lease(2, 2, "primary", 1, 1000);
    no_newline.pop();
    assert_eq!(crate::ha::parse_lease(&no_newline).unwrap().term, 2);
    assert_eq!(
        crate::ha::parse_lease(&valid_lease(1, 1, "standby", 0, 10_000))
            .unwrap()
            .role,
        crate::ha::Role::Standby
    );
}

#[test]
fn ha_tracker_deadline_renewal_and_expiry() {
    let mut t = crate::ha::Tracker::new(100);
    let s = t.poll(
        1000,
        TEST_WALL_MS,
        Ok(valid_lease(1, 1, "primary", 1, 1000)),
    );
    assert_eq!(
        s,
        crate::ha::Status::Valid {
            term: 1,
            epoch: 1,
            role: crate::ha::Role::Primary
        }
    );
    assert_eq!(t.deadline_ms(), 1900, "now + remaining - margin");
    assert_eq!(t.tracked_term(), Some(1));
    assert_eq!(t.tracked_epoch(), 1);

    // Same content does not renew the deadline.
    let s = t.poll(
        1800,
        TEST_WALL_MS,
        Ok(valid_lease(1, 1, "primary", 1, 1000)),
    );
    assert!(matches!(s, crate::ha::Status::Valid { .. }));
    assert_eq!(t.deadline_ms(), 1900);

    // New content (renew_seq change) refreshes the deadline.
    let s = t.poll(
        1800,
        TEST_WALL_MS,
        Ok(valid_lease(1, 1, "primary", 2, 1000)),
    );
    assert!(matches!(s, crate::ha::Status::Valid { .. }));
    assert_eq!(t.deadline_ms(), 2700);

    // Higher term/epoch updates stored values and deadline.
    let s = t.poll(2500, TEST_WALL_MS, Ok(valid_lease(2, 2, "primary", 3, 500)));
    assert_eq!(
        s,
        crate::ha::Status::Valid {
            term: 2,
            epoch: 2,
            role: crate::ha::Role::Primary
        }
    );
    assert_eq!(t.deadline_ms(), 2900);
    assert_eq!(t.tracked_term(), Some(2));
    assert_eq!(t.tracked_epoch(), 2);

    assert!(matches!(
        t.poll(2899, TEST_WALL_MS, Ok(valid_lease(2, 2, "primary", 3, 500))),
        crate::ha::Status::Valid { .. }
    ));
    assert_eq!(
        t.poll(2900, TEST_WALL_MS, Ok(valid_lease(2, 2, "primary", 3, 500))),
        crate::ha::Status::Invalid(crate::ha::Problem::Expired)
    );
    // Once the deadline passes, unchanged content stays expired.
    assert_eq!(
        t.poll(4000, TEST_WALL_MS, Ok(valid_lease(2, 2, "primary", 3, 500))),
        crate::ha::Status::Invalid(crate::ha::Problem::Expired)
    );
}

#[test]
fn ha_tracker_wall_clock_rejects_stale_future_and_suspend_leases() {
    // A lease file left on disk after power loss / long downtime is still
    // "remaining=ttl" in its own text, but its updated_unix_ms is old. On a
    // restarted process (monotonic clock reset) it must be expired immediately.
    let mut t = crate::ha::Tracker::new(100);
    let bytes = valid_lease(5, 3, "primary", 1, 5000);
    assert_eq!(
        t.poll(1000, TEST_WALL_MS + 5000, Ok(bytes.clone())),
        crate::ha::Status::Invalid(crate::ha::Problem::Expired)
    );
    assert_eq!(t.tracked_term(), Some(5));
    assert_eq!(t.tracked_epoch(), 3);

    // Partial wall-clock age reduces the local monotonic deadline.
    let mut t2 = crate::ha::Tracker::new(100);
    assert_eq!(
        t2.poll(1000, TEST_WALL_MS + 1000, Ok(bytes.clone())),
        crate::ha::Status::Valid {
            term: 5,
            epoch: 3,
            role: crate::ha::Role::Primary
        }
    );
    assert_eq!(
        t2.deadline_ms(),
        4900,
        "1000 + (5000 - 1000 age - 100 margin)"
    );

    // A timestamp far in the future is refused fail-closed.
    let mut t3 = crate::ha::Tracker::new(100);
    assert!(matches!(
        t3.poll(1000, TEST_WALL_MS - 2000, Ok(bytes.clone())),
        crate::ha::Status::Invalid(crate::ha::Problem::Invalid(_))
    ));
    assert_eq!(t3.tracked_term(), Some(5));

    // Unchanged content cannot outlive its wall deadline even if the
    // monotonic clock is frozen/slow (VM suspend): first poll valid, second
    // poll with wall past updated+remaining-margin must expire.
    let mut t4 = crate::ha::Tracker::new(100);
    assert!(matches!(
        t4.poll(1000, TEST_WALL_MS + 100, Ok(bytes.clone())),
        crate::ha::Status::Valid { .. }
    ));
    assert_eq!(
        t4.poll(1100, TEST_WALL_MS + 5000, Ok(bytes)),
        crate::ha::Status::Invalid(crate::ha::Problem::Expired)
    );
}

#[test]
fn ha_tracker_margin_stale_missing_invalid_and_role_fence_policy() {
    let mut t = crate::ha::Tracker::new(500);
    assert_eq!(
        t.poll(100, TEST_WALL_MS, Ok(valid_lease(5, 2, "primary", 1, 1000))),
        crate::ha::Status::Valid {
            term: 5,
            epoch: 2,
            role: crate::ha::Role::Primary
        }
    );
    assert_eq!(t.deadline_ms(), 600);

    // Renewal at or below the safety margin is invalid immediately.
    assert_eq!(
        t.poll(150, TEST_WALL_MS, Ok(valid_lease(5, 2, "primary", 2, 500))),
        crate::ha::Status::Invalid(crate::ha::Problem::WithinMargin)
    );
    // Lower term is stale and does not replace the stored term/deadline.
    assert_eq!(
        t.poll(160, TEST_WALL_MS, Ok(valid_lease(4, 3, "primary", 3, 1000))),
        crate::ha::Status::Invalid(crate::ha::Problem::TermStale { term: 4, stored: 5 })
    );
    assert_eq!(t.tracked_term(), Some(5));
    assert_eq!(t.tracked_epoch(), 2);
    // Missing and invalid/unreadable files invalidate immediately.
    assert_eq!(
        t.poll(170, TEST_WALL_MS, Err(crate::ha::ReadError::Missing)),
        crate::ha::Status::Invalid(crate::ha::Problem::Missing)
    );
    assert!(matches!(
        t.poll(
            180,
            TEST_WALL_MS,
            Err(crate::ha::ReadError::Io("permissions".into()))
        ),
        crate::ha::Status::Invalid(crate::ha::Problem::Invalid(_))
    ));
    assert!(matches!(
        t.poll(190, TEST_WALL_MS, Ok(b"schema=bad\n".to_vec())),
        crate::ha::Status::Invalid(crate::ha::Problem::Invalid(_))
    ));

    // A valid renewal supersedes and refreshes.
    assert_eq!(
        t.poll(200, TEST_WALL_MS, Ok(valid_lease(6, 3, "primary", 4, 2000))),
        crate::ha::Status::Valid {
            term: 6,
            epoch: 3,
            role: crate::ha::Role::Primary
        }
    );
    assert_eq!(t.tracked_term(), Some(6));
    assert_eq!(t.tracked_epoch(), 3);

    // role=standby remaining=0 is the supervisor's invalidation write.
    let standby_zero = t.poll(300, TEST_WALL_MS, Ok(valid_lease(6, 3, "standby", 5, 0)));
    assert_eq!(
        standby_zero,
        crate::ha::Status::Invalid(crate::ha::Problem::WithinMargin)
    );

    let standby = t.poll(310, TEST_WALL_MS, Ok(valid_lease(7, 4, "standby", 6, 5000)));
    assert_eq!(
        standby,
        crate::ha::Status::Valid {
            term: 7,
            epoch: 4,
            role: crate::ha::Role::Standby
        }
    );
    assert_eq!(
        crate::ha::fence_reason(&standby, false, 7, 4),
        None,
        "standby is not fenced for lease state"
    );
    let reason = crate::ha::fence_reason(&standby, true, 7, 4).unwrap();
    assert!(
        reason.contains("standby") && reason.contains("term=7"),
        "{reason}"
    );

    let expired = crate::ha::Status::Invalid(crate::ha::Problem::Expired);
    assert_eq!(crate::ha::fence_reason(&expired, false, 7, 4), None);
    let reason = crate::ha::fence_reason(&expired, true, 7, 4).unwrap();
    assert!(
        reason.contains("expired") && reason.contains("epoch=4"),
        "{reason}"
    );
}

#[test]
fn ha_lease_file_is_fail_closed_for_type_and_permissions() {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("instaux-ha-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("lease");
    let path_str = path.to_string_lossy().into_owned();
    let bytes = valid_lease(1, 1, "primary", 1, 5000);
    let write = |mode: u32| {
        let _ = std::fs::remove_file(&path);
        std::fs::write(&path, &bytes).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
    };

    assert_eq!(
        crate::ha::read_lease_file(&path_str),
        Err(crate::ha::ReadError::Missing)
    );

    write(0o600);
    assert_eq!(crate::ha::read_lease_file(&path_str).unwrap(), bytes);
    let parsed = crate::ha::parse_lease(&crate::ha::read_lease_file(&path_str).unwrap()).unwrap();
    assert_eq!(parsed.term, 1);

    for mode in [0o640, 0o604, 0o660, 0o622, 0o644] {
        write(mode);
        let err = crate::ha::read_lease_file(&path_str).unwrap_err();
        assert!(
            matches!(err, crate::ha::ReadError::Io(ref m) if m.contains("permissions")),
            "{mode:o}: {err:?}"
        );
    }

    let link = dir.join("link");
    let _ = std::fs::remove_file(&link);
    std::os::unix::fs::symlink(&path, &link).unwrap();
    let err = crate::ha::read_lease_file(&link.to_string_lossy()).unwrap_err();
    assert!(
        matches!(err, crate::ha::ReadError::Io(_)),
        "symlink must fail closed: {err:?}"
    );
    assert!(
        crate::ha::read_lease_file(&dir.to_string_lossy()).is_err(),
        "directory is not a regular file"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn ha_startup_requires_instance_aux_and_absolute_path() {
    assert_eq!(crate::server::ha_startup_check("", false), Ok(false));
    assert_eq!(crate::server::ha_startup_check("", true), Ok(false));
    let e = crate::server::ha_startup_check("/var/lib/pgrust/ha/lease", true).unwrap();
    assert!(e);
    assert!(
        crate::server::ha_startup_check("/var/lib/pgrust/ha/lease", false)
            .unwrap_err()
            .contains("requires pgrust.instance_aux = on")
    );
    assert!(crate::server::ha_startup_check("relative/lease", true)
        .unwrap_err()
        .contains("absolute path"));
    assert!(crate::server::ha_startup_check("/tmp/bad\0path", true).is_err());
}

#[test]
fn ha_runtime_status_and_promote_precheck_use_fresh_lease() {
    use std::os::unix::fs::PermissionsExt;
    crate::ha::reset_for_tests();
    let dir = std::env::temp_dir().join(format!("instaux-ha-rt-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("lease");
    let path_str = path.to_string_lossy().into_owned();
    let write = |bytes: &[u8]| {
        let tmp = dir.join("lease.tmp");
        std::fs::write(&tmp, bytes).unwrap();
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::rename(&tmp, &path).unwrap();
    };

    let lease_bytes = |term: u64, epoch: u64, role: &str, seq: u64, remaining: u64| {
        lease_text(
            "pgrust-ha-lease-v1",
            term,
            epoch,
            role,
            "node-1",
            seq,
            60_000,
            remaining,
            crate::shared::wall_ms(),
        )
        .into_bytes()
    };
    write(&lease_bytes(7, 2, "primary", 1, 60_000));
    crate::ha::init_from_gucs(&path_str, 500).unwrap();
    assert!(crate::ha::configured());
    assert_eq!(crate::ha::reported_term(), Some(7));
    assert_eq!(crate::ha::promote_check(Some(7)), Ok(()));
    assert!(crate::ha::promote_check(Some(8))
        .unwrap_err()
        .contains("does not match expected_term 8"));

    write(&lease_bytes(7, 2, "standby", 2, 0));
    assert!(crate::ha::promote_check(Some(8)).is_err());
    assert!(crate::ha::reported_term().is_none_or(|t| t != 8));

    write(&lease_bytes(8, 3, "primary", 3, 60_000));
    assert_eq!(crate::ha::promote_check(Some(8)), Ok(()));
    assert_eq!(crate::ha::reported_term(), Some(8));
    assert!(matches!(
        crate::ha::current_status(crate::shared::now_ms()),
        Some(crate::ha::Status::Valid {
            term: 8,
            epoch: 3,
            role: crate::ha::Role::Primary
        })
    ));

    crate::ha::reset_for_tests();
    assert!(!crate::ha::configured());
    assert_eq!(crate::ha::reported_term(), None);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn role_timestamps_convert_to_postgres_epoch() {
    assert_eq!(
        crate::roles::parse_rfc3339_utc("2000-01-01T00:00:00Z"),
        Some(0)
    );
    let ts = crate::roles::parse_rfc3339_utc("2026-12-31T23:59:58.5Z").unwrap();
    assert_eq!(
        crate::roles::pg_timestamp_text(ts),
        "2026-12-31 23:59:58.500000+00"
    );
    assert_eq!(crate::roles::parse_rfc3339_utc("2026-12-31T23:59:58"), None);
    assert_eq!(
        crate::roles::parse_rfc3339_utc("2026-13-01T00:00:00Z"),
        None
    );
}

#[test]
fn role_requests_refuse_plaintext_passwords() {
    let body = br#"{"roles":[{"name":"app","verifier":"hunter2"}]}"#;
    let err = crate::roles::parse_request(body).unwrap_err();
    assert_eq!(err.status, 422);
    assert!(err.body.contains("plaintext_password_refused"));
    let body = br#"{"roles":[{"name":"app","login":true,"in_roles":["b","a","a"],"valid_until":"2030-01-01T00:00:00Z"}]}"#;
    let d = crate::roles::parse_request(body).unwrap();
    assert_eq!(d[0].in_roles, vec!["a", "b"]);
    assert!(d[0].login && d[0].inherit && !d[0].superuser && d[0].connection_limit == -1);
    assert!(crate::roles::is_reserved("pg_monitor"));
}

#[test]
fn update_and_unknown_endpoints_are_refused() {
    let r = crate::api::handle(
        &Request {
            method: "POST".into(),
            path: "/update".into(),
            body: vec![],
        },
        &[],
    );
    assert_eq!(r.status, 410);
    let r = crate::api::handle(
        &Request {
            method: "GET".into(),
            path: "/v1/nope".into(),
            body: vec![],
        },
        &[],
    );
    assert_eq!(r.status, 404);
    let r = crate::api::handle(
        &Request {
            method: "GET".into(),
            path: "/v1/promote".into(),
            body: vec![],
        },
        &[],
    );
    assert_eq!(r.status, 405);
}

fn prom_sample<'a>(text: &'a str, series: &str) -> &'a str {
    let prefix = format!("{series} ");
    text.lines()
        .find_map(|l| l.strip_prefix(&prefix))
        .unwrap_or_else(|| panic!("missing sample {series} in:\n{text}"))
}

fn assert_prometheus_text(text: &str) {
    assert!(text.ends_with('\n'), "text format ends with a newline");
    let mut types = std::collections::BTreeSet::new();
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("# TYPE ") {
            let (name, kind) = rest.split_once(' ').unwrap();
            assert_eq!(kind, "gauge", "{line}");
            assert!(name.starts_with("pgrust_instance_aux_"), "{line}");
            assert!(types.insert(name.to_string()), "duplicate TYPE {name}");
        } else if let Some(rest) = line.strip_prefix("# HELP ") {
            let (name, help) = rest.split_once(' ').unwrap();
            assert!(name.starts_with("pgrust_instance_aux_"), "{line}");
            assert!(!help.is_empty(), "{line}");
            assert!(!help.contains('\n'), "{line}");
        } else {
            assert!(!line.is_empty(), "no blank lines in text format");
            let (series, value) = line.rsplit_once(' ').unwrap();
            let name = series.split('{').next().unwrap();
            assert!(types.contains(name), "sample before TYPE: {line}");
            assert!(value.parse::<f64>().is_ok(), "non-numeric value: {line}");
            assert!(!line.contains('\r'), "no stray carriage returns: {line}");
        }
    }
}

#[test]
fn metrics_endpoint_renders_prometheus_text_for_fixture() {
    let s = fixture();
    let text = crate::metrics::render(&view(Some(&s)));
    assert_prometheus_text(&text);

    assert_eq!(prom_sample(&text, "pgrust_instance_aux_up"), "1");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_ready"), "1");
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_probe_startup_ok"),
        "1"
    );
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_probe_live_ok"), "1");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_fenced"), "0");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_crash_restart"), "0");
    assert_eq!(
        prom_sample(&text, r#"pgrust_instance_aux_role_info{role="primary"}"#),
        "1"
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_server_state_info{server_state="run"}"#
        ),
        "1"
    );
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_epoch"), "7");
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_identity_info{cluster="t-123",instance="t-123-1",incarnation="3"}"#
        ),
        "1"
    );
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_timeline"), "2");
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_sample_age_ms"),
        "100"
    );
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_liveness_seq"), "42");
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_liveness_source_info{source="local"}"#
        ),
        "1"
    );
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_term"), "5");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_write_wedged"), "0");
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_liveness_commit_age_ms"),
        "300"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_wal_budget_bytes"),
        "1073741824"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_connections_current"),
        "3"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_connections_max"),
        "100"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_disk_data_total_bytes")
            .parse::<u64>()
            .unwrap(),
        100u64 << 30
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_disk_data_avail_bytes")
            .parse::<u64>()
            .unwrap(),
        60u64 << 30
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_disk_data_used_bytes")
            .parse::<u64>()
            .unwrap(),
        40u64 << 30
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_disk_wal_total_bytes")
            .parse::<u64>()
            .unwrap(),
        20u64 << 30
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_disk_wal_used_bytes")
            .parse::<u64>()
            .unwrap(),
        1u64 << 30
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_tls_not_after_timestamp_seconds{cert="aux"}"#
        ),
        "1800000000"
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_tls_not_after_timestamp_seconds{cert="server"}"#
        ),
        "1790000000"
    );
    assert!(!text.contains("pgrust_instance_aux_lag_bytes"));
    assert!(!text.contains("pgrust_instance_aux_lag_ms"));
}

#[test]
fn metrics_render_failure_and_fenced_values_and_omit_nulls() {
    let mut s = fixture();
    s.live.acked_ms = None;
    s.live.seq = 0;
    s.data_disk = None;
    s.wal_disk = None;
    s.tls_aux = None;
    s.tls_server = None;
    s.lag_bytes = Some(4096);
    s.lag_ms = Some(1500);
    let mut v = view(Some(&s));
    v.fenced = true;
    v.write_wedged = true;
    v.epoch = 0;
    let text = crate::metrics::render(&v);
    assert_prometheus_text(&text);
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_up"), "1");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_ready"), "0");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_fenced"), "1");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_write_wedged"), "1");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_lag_bytes"), "4096");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_lag_ms"), "1500");
    assert!(!text.contains("pgrust_instance_aux_liveness_commit_age_ms"));
    assert!(!text.contains("pgrust_instance_aux_disk_data_"));
    assert!(!text.contains("pgrust_instance_aux_disk_wal_"));
    assert!(!text.contains("pgrust_instance_aux_tls_not_after_timestamp_seconds"));

    // No sample yet: metadata is still answered, sample-derived gauges are omitted.
    let text = crate::metrics::render(&view(None));
    assert_prometheus_text(&text);
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_ready"), "0");
    assert_eq!(prom_sample(&text, "pgrust_instance_aux_probe_live_ok"), "1");
    assert_eq!(
        prom_sample(&text, r#"pgrust_instance_aux_role_info{role="starting"}"#),
        "1"
    );
    assert!(!text.contains("pgrust_instance_aux_identity_info"));
    assert!(!text.contains("pgrust_instance_aux_timeline"));
    assert!(!text.contains("pgrust_instance_aux_connections_current"));
    assert!(!text.contains("pgrust_instance_aux_tls_not_after_timestamp_seconds"));
}

#[test]
fn metrics_label_values_escape_without_invalid_escapes() {
    assert_eq!(
        crate::metrics::escape_label_value("a\"b\\c\nline\r\tend"),
        "a\\\"b\\\\c\\nline  end"
    );
    assert_eq!(crate::metrics::escape_label_value("plain"), "plain");

    let mut s = fixture();
    s.identity.cluster = "cl\"u\\st\nline\r\t".into();
    s.identity.instance = "inst\"1".into();
    let text = crate::metrics::render(&view(Some(&s)));
    assert_prometheus_text(&text);
    assert!(
        text.contains("cluster=\"cl\\\"u\\\\st\\nline  \""),
        "escaped labels present:\n{text}"
    );
    assert!(
        text.contains(r#"instance="inst\"1""#),
        "quoted label value present:\n{text}"
    );
    // Every backslash in the label area must start one of the three valid escapes.
    for line in text.lines().filter(|l| l.contains("identity_info{")) {
        let labels = line.split_once('{').unwrap().1;
        let mut chars = labels.chars();
        while let Some(c) = chars.next() {
            if c == '\\' {
                let next = chars.next().expect("escape has a following character");
                assert!(
                    matches!(next, '\\' | '"' | 'n'),
                    "invalid escape \\{next} in {line}"
                );
            }
        }
    }
}

#[test]
fn metrics_route_is_read_only_get_and_keeps_content_type() {
    let req = |method: &str| Request {
        method: method.into(),
        path: "/metrics".into(),
        body: vec![],
    };
    let r = crate::api::handle(&req("GET"), &[]);
    assert_eq!(r.status, 200);
    assert_eq!(r.content_type, crate::metrics::CONTENT_TYPE);
    assert!(r.body.starts_with("# HELP pgrust_instance_aux_up "));
    assert_prometheus_text(&r.body);

    let mut method_denied = None;
    for method in ["POST", "PUT", "DELETE"] {
        let denied = crate::api::handle(&req(method), &["pfd".into()]);
        assert_eq!(denied.status, 405, "{method}");
        assert_eq!(denied.content_type, crate::http::JSON_CONTENT_TYPE);
        assert!(
            denied.body.contains("method_not_allowed"),
            "{method}: {}",
            denied.body
        );
        method_denied = Some(denied);
    }
    assert!(pgsync::lock(&crate::shared::SHARED.jobs).pending.is_none());

    let status = crate::api::handle(
        &Request {
            method: "GET".into(),
            path: "/v1/status".into(),
            body: vec![],
        },
        &[],
    );
    assert_eq!(status.status, 200);
    assert_eq!(status.content_type, crate::http::JSON_CONTENT_TYPE);
    assert!(status
        .body
        .starts_with("{\"schema\":\"pgrust.instance_aux.status/v1\""));

    let mut wire = Vec::new();
    crate::http::write_response(&mut wire, &method_denied.unwrap()).unwrap();
    let wire = String::from_utf8(wire).unwrap();
    assert!(
        wire.contains(&format!(
            "HTTP/1.1 405 Method Not Allowed\r\nContent-Type: {}\r\n",
            crate::http::JSON_CONTENT_TYPE
        )),
        "{wire}"
    );
    let mut wire = Vec::new();
    crate::http::write_response(
        &mut wire,
        &crate::http::Response::metrics(200, "# HELP x y\n".into()),
    )
    .unwrap();
    let wire = String::from_utf8(wire).unwrap();
    assert!(
        wire.contains(&format!(
            "HTTP/1.1 200 OK\r\nContent-Type: {}\r\nContent-Length: 11\r\n",
            crate::metrics::CONTENT_TYPE
        )),
        "{wire}"
    );
    assert!(wire.ends_with("\r\n\r\n# HELP x y\n"), "{wire}");
}

fn tls_key() -> PKey<Private> {
    let group = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1).unwrap();
    PKey::from_ec_key(EcKey::generate(&group).unwrap()).unwrap()
}

fn tls_cert(
    serial: u32,
    key: &PKey<Private>,
    san: Option<&str>,
    issuer: Option<(&X509, &PKey<Private>)>,
) -> X509 {
    let mut name = X509Name::builder().unwrap();
    name.append_entry_by_nid(Nid::COMMONNAME, san.unwrap_or("instaux test ca"))
        .unwrap();
    let name = name.build();
    let mut b = X509::builder().unwrap();
    b.set_version(2).unwrap();
    b.set_serial_number(&BigNum::from_u32(serial).unwrap().to_asn1_integer().unwrap())
        .unwrap();
    b.set_subject_name(&name).unwrap();
    b.set_issuer_name(issuer.map_or(&*name, |(ca, _)| ca.subject_name()))
        .unwrap();
    b.set_pubkey(key).unwrap();
    b.set_not_before(&Asn1Time::days_from_now(0).unwrap())
        .unwrap();
    b.set_not_after(&Asn1Time::days_from_now(1).unwrap())
        .unwrap();
    let ext = match san {
        None => BasicConstraints::new().critical().ca().build().unwrap(),
        Some(dns) => SubjectAlternativeName::new()
            .dns(dns)
            .build(&b.x509v3_context(issuer.map(|(ca, _)| &**ca), None))
            .unwrap(),
    };
    b.append_extension(ext).unwrap();
    b.sign(issuer.map_or(key, |(_, k)| k), MessageDigest::sha256())
        .unwrap();
    b.build()
}

fn tls_exchange(
    acceptor: &SslAcceptor,
    connector: &SslConnector,
    ticket: Option<&SslSession>,
) -> Result<(bool, Vec<String>), String> {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    std::thread::scope(|s| {
        let server = s.spawn(|| -> Result<(bool, Vec<String>), String> {
            let mut tls = acceptor
                .accept(listener.accept().unwrap().0)
                .map_err(|e| e.to_string())?;
            let mut byte = [0u8];
            tls.read_exact(&mut byte)
                .and_then(|_| tls.write_all(&byte))
                .map_err(|e| e.to_string())?;
            let _ = tls.shutdown();
            Ok((tls.ssl().session_reused(), peer_identities(tls.ssl())))
        });
        let mut ssl = connector
            .configure()
            .unwrap()
            .into_ssl("localhost")
            .unwrap();
        if let Some(t) = ticket {
            // SAFETY: the session was issued to an earlier connection through this connector's context.
            unsafe { ssl.set_session(t) }.unwrap();
        }
        let client = ssl
            .connect(TcpStream::connect(addr).unwrap())
            .map_err(|e| e.to_string())
            .and_then(|mut tls| {
                let mut byte = *b"x";
                tls.write_all(&byte)
                    .and_then(|_| tls.read_exact(&mut byte))
                    .map_err(|e| e.to_string())?;
                // Without a close_notify, OpenSSL marks the client's session unresumable.
                let _ = tls.shutdown();
                Ok(())
            });
        match (client, server.join().unwrap()) {
            (Ok(()), server) => server,
            (Err(c), server) => Err(format!("client: {c}; server: {server:?}")),
        }
    })
}

#[test]
fn tls_clients_that_try_to_resume_get_a_full_handshake_with_their_identity() {
    let dir = std::env::temp_dir().join(format!("instaux-tls-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = |name: &str| dir.join(name).to_string_lossy().into_owned();
    let (ca_key, server_key, client_key) = (tls_key(), tls_key(), tls_key());
    let ca = tls_cert(1, &ca_key, None, None);
    let server = tls_cert(2, &server_key, Some("localhost"), Some((&ca, &ca_key)));
    let client = tls_cert(3, &client_key, Some("pfa"), Some((&ca, &ca_key)));
    std::fs::write(path("ca.pem"), ca.to_pem().unwrap()).unwrap();
    std::fs::write(path("server.pem"), server.to_pem().unwrap()).unwrap();
    std::fs::write(
        path("server.key"),
        server_key.private_key_to_pem_pkcs8().unwrap(),
    )
    .unwrap();
    let files = TlsFiles {
        cert: path("server.pem"),
        key: path("server.key"),
        ca: path("ca.pem"),
    };
    let pfa = || Ok((false, vec!["pfa".to_string()]));
    for version in [SslVersion::TLS1_3, SslVersion::TLS1_2] {
        let issued = Arc::new(Mutex::new(None));
        let mut b = SslConnector::builder(SslMethod::tls_client()).unwrap();
        b.set_ca_file(path("ca.pem")).unwrap();
        b.set_certificate(&client).unwrap();
        b.set_private_key(&client_key).unwrap();
        b.set_max_proto_version(Some(version)).unwrap();
        b.set_session_cache_mode(SslSessionCacheMode::CLIENT);
        let slot = issued.clone();
        b.set_new_session_callback(move |_, s| *slot.lock().unwrap() = Some(s));
        let connector = b.build();

        let aux = build_acceptor(&files).unwrap();
        assert_eq!(tls_exchange(&aux, &connector, None), pfa(), "{version:?}");
        let ticket = issued.lock().unwrap().take();
        assert_eq!(
            tls_exchange(&aux, &connector, ticket.as_ref()),
            pfa(),
            "{version:?}"
        );
        assert!(
            ticket.is_none(),
            "{version:?}: the aux issued a resumable session"
        );

        let mut other = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls_server()).unwrap();
        other
            .set_certificate_chain_file(path("server.pem"))
            .unwrap();
        other
            .set_private_key_file(path("server.key"), SslFiletype::PEM)
            .unwrap();
        assert_eq!(
            tls_exchange(&other.build(), &connector, None),
            Ok((false, vec![])),
            "{version:?}"
        );
        let stale = issued.lock().unwrap().take();
        assert!(stale.is_some(), "{version:?}");
        let reloaded = build_acceptor(&files).unwrap();
        assert_eq!(
            tls_exchange(&reloaded, &connector, stale.as_ref()),
            pfa(),
            "{version:?}"
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn status_ext_and_metrics_expose_ha_lease_snapshot() {
    use crate::ha::LeaseStatus;
    let s = fixture();
    let mut v = view(Some(&s));
    v.ha_lease = Some(LeaseStatus {
        valid: true,
        block: "ok",
        role: "primary",
        term: 12,
        epoch: 9,
        remaining_ms: 12345,
        wall_remaining_ms: 13000,
    });
    let st: Value = serde_json::from_str(&crate::status::render(&v)).unwrap();
    assert_eq!(st["ext"]["ha_lease_valid"], json!(true));
    assert_eq!(st["ext"]["ha_lease_block"], json!("ok"));
    assert_eq!(st["ext"]["ha_lease_role"], json!("primary"));
    assert_eq!(st["ext"]["ha_lease_term"], json!(12));
    assert_eq!(st["ext"]["ha_lease_epoch"], json!(9));
    assert_eq!(st["ext"]["ha_lease_remaining_ms"], json!(12345));
    assert_eq!(st["ext"]["ha_lease_wall_remaining_ms"], json!(13000));

    let text = crate::metrics::render(&v);
    assert_prometheus_text(&text);
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_valid"),
        "1"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_remaining_ms"),
        "12345"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_wall_remaining_ms"),
        "13000"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_term"),
        "12"
    );
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_epoch"),
        "9"
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_ha_lease_role_info{role="primary"}"#
        ),
        "1"
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_ha_lease_block_info{block="ok"}"#
        ),
        "1"
    );

    v.ha_lease = Some(LeaseStatus {
        valid: false,
        block: "ha_lease_expired",
        role: "none",
        term: 12,
        epoch: 9,
        remaining_ms: 0,
        wall_remaining_ms: 0,
    });
    let text = crate::metrics::render(&v);
    assert_eq!(
        prom_sample(&text, "pgrust_instance_aux_ha_lease_valid"),
        "0"
    );
    assert_eq!(
        prom_sample(
            &text,
            r#"pgrust_instance_aux_ha_lease_block_info{block="ha_lease_expired"}"#
        ),
        "1"
    );
}
