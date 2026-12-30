mod common;

use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};

use common::*;
use serde_json::Value;

use pgrust_ha_supervisor::check::run_check;
use pgrust_ha_supervisor::config::{
    load_config, parse_config, read_auth_password, validate_runtime_files, Config,
};
use pgrust_ha_supervisor::lease::{parse_lease_state, LeaseRole, LeaseState, LeaseStateWriter};

fn write_config(tmp: &TempDir, value: &Value, mode: u32) -> std::path::PathBuf {
    let path = tmp.file("supervisor.json");
    write_mode(&path, value.to_string().as_bytes(), mode);
    path
}

fn valid_config_value(tmp: &TempDir, pki: &Pki) -> Value {
    config_json(
        "node-a",
        "https://127.0.0.1:1",
        "https://127.0.0.1:1",
        pki,
        &tmp.file("lease.state"),
    )
}

#[test]
fn parse_config_is_strict_and_validates_relationships() {
    let tmp = TempDir::new("cfg-parse");
    let pki = gen_pki(&tmp.file("pki"));
    let base = valid_config_value(&tmp, &pki);
    let parsed = parse_config(&base.to_string()).unwrap();
    assert_eq!(parsed.cluster_id, "test-cluster");
    assert_eq!(parsed.node_id, "node-a");
    assert_eq!(parsed.lease_ttl_seconds, 10);
    assert!(parsed.fencing_command.is_none());

    // Unknown top-level and nested fields rejected.
    let mut v = base.clone();
    v["extra"] = Value::Bool(true);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("unknown field"));
    let mut v = base.clone();
    v["etcd"]["extra"] = Value::Bool(true);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("unknown field"));
    let mut v = base.clone();
    v["aux"]["extra"] = Value::Bool(true);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("unknown field"));

    // Missing fields rejected.
    for key in [
        "schema",
        "cluster_id",
        "node_id",
        "etcd",
        "key_prefix",
        "lease_ttl_seconds",
        "renew_interval_ms",
        "fencing_command",
        "fencing_timeout_seconds",
        "aux",
        "lease_state_file",
        "poll_interval_ms",
        "watchdog_notify",
    ] {
        let mut v = base.clone();
        v.as_object_mut().unwrap().remove(key);
        assert!(
            parse_config(&v.to_string()).is_err(),
            "missing {key} accepted"
        );
    }
    let mut v = base.clone();
    v["etcd"]
        .as_object_mut()
        .unwrap()
        .remove("allow_insecure_http");
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["aux"].as_object_mut().unwrap().remove("incarnation");
    assert!(parse_config(&v.to_string()).is_err());

    // TTL/renew/timeout margins.
    let mut v = base.clone();
    v["lease_ttl_seconds"] = Value::from(1);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("lease_ttl_seconds"));
    let mut v = base.clone();
    v["renew_interval_ms"] = Value::from(5000);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("renew_interval_ms"));
    let mut v = base.clone();
    v["renew_interval_ms"] = Value::from(0);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["etcd"]["request_timeout_ms"] = Value::from(6000);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("request_timeout_ms"));
    let mut v = base.clone();
    v["poll_interval_ms"] = Value::from(0);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["fencing_timeout_seconds"] = Value::from(0);
    assert!(parse_config(&v.to_string()).is_err());

    // HTTP endpoint requires explicit opt-in; aux never permits HTTP.
    let mut v = base.clone();
    v["etcd"]["endpoints"] = serde_json::json!(["http://127.0.0.1:1"]);
    v["etcd"]["allow_insecure_http"] = Value::Bool(false);
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("allow_insecure_http"));
    let mut v = base.clone();
    v["etcd"]["endpoints"] = serde_json::json!(["http://127.0.0.1:1"]);
    v["etcd"]["allow_insecure_http"] = Value::Bool(true);
    assert!(parse_config(&v.to_string()).is_ok());
    let mut v = base.clone();
    v["aux"]["url"] = Value::String("http://127.0.0.1:1".into());
    assert!(parse_config(&v.to_string()).unwrap_err().contains("https"));

    // Safe ids, key prefix, paths and URLs.
    let mut v = base.clone();
    v["node_id"] = Value::String("bad/node".into());
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["node_id"] = Value::String("node with space".into());
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["aux"]["incarnation"] = Value::String("../1".into());
    assert!(parse_config(&v.to_string()).is_err());
    for prefix in [
        "pgrust/ha",
        "/Pgrust/ha",
        "/pgrust//ha",
        "/pgrust/ha/",
        "/pgrust/../ha",
        "/",
    ] {
        let mut v = base.clone();
        v["key_prefix"] = Value::String(prefix.into());
        assert!(
            parse_config(&v.to_string()).is_err(),
            "prefix {prefix} accepted"
        );
    }
    let mut v = base.clone();
    v["lease_state_file"] = Value::String("relative.state".into());
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["etcd"]["ca_file"] = Value::String("/tmp/../etc/ca".into());
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["etcd"]["endpoints"] = serde_json::json!(["https://127.0.0.1:1/path"]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["etcd"]["endpoints"] = serde_json::json!(["https://user@127.0.0.1:1"]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["etcd"]["endpoints"] = serde_json::json!([]);
    assert!(parse_config(&v.to_string()).is_err());

    // Fencing argv strictness.
    let mut v = base.clone();
    v["fencing_command"] = serde_json::json!([]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["fencing_command"] = serde_json::json!(["relative-cmd"]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["fencing_command"] = serde_json::json!(["/bin/true", "bad\0arg"]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["fencing_command"] = serde_json::json!(["/bin/true", ""]);
    assert!(parse_config(&v.to_string()).is_err());
    let mut v = base.clone();
    v["fencing_command"] = serde_json::json!(["/bin/true", "arg"]);
    let cfg = parse_config(&v.to_string()).unwrap();
    assert_eq!(
        cfg.fencing_command.unwrap(),
        vec!["/bin/true".to_string(), "arg".to_string()]
    );

    // Auth fields paired and validated.
    let mut v = base.clone();
    v["etcd"]["auth_user"] = Value::String("root".into());
    assert!(parse_config(&v.to_string())
        .unwrap_err()
        .contains("auth_password_file"));
    let mut v = base.clone();
    v["etcd"]["auth_user"] = Value::String("root user".into());
    v["etcd"]["auth_password_file"] = Value::String("/tmp/pw".into());
    assert!(parse_config(&v.to_string()).is_err());
}

#[test]
fn config_file_permissions_symlink_and_runtime_validation() {
    let tmp = TempDir::new("cfg-files");
    let pki = gen_pki(&tmp.file("pki"));
    let value = valid_config_value(&tmp, &pki);

    let path = write_config(&tmp, &value, 0o644);
    let err = load_config(path.to_str().unwrap()).unwrap_err();
    assert!(err.contains("0600"), "{err}");

    let symlink_path = tmp.file("supervisor-link.json");
    symlink(&path, &symlink_path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let err = load_config(symlink_path.to_str().unwrap()).unwrap_err();
    assert!(err.contains("symlink"), "{err}");

    let cfg = load_config(path.to_str().unwrap()).unwrap();
    assert_eq!(cfg.node_id, "node-a");
    let validation = validate_runtime_files(&cfg).unwrap();
    assert_eq!(validation.etcd_tls, "tls");
    assert_eq!(validation.aux_tls, "tls");
    assert!(!validation.auth_configured);
    assert_eq!(validation.lease_state_status, "absent");

    // run_check performs no network/aux calls or mutations and returns a plan.
    let report = run_check(path.to_str().unwrap()).unwrap();
    assert_eq!(report["schema"], "pgrust-ha-check-v1");
    assert_eq!(report["ok"], true);
    assert_eq!(report["network_calls_performed"], false);
    assert_eq!(report["mutations_performed"], false);
    assert_eq!(report["lease_state_status"], "absent");
    assert!(report["plan"].as_array().unwrap().len() >= 6);
    assert!(!tmp.file("lease.state").exists());

    // Missing/unloadable TLS material rejected; mismatched key rejected.
    let mut bad = value.clone();
    bad["etcd"]["cert_file"] =
        Value::String(tmp.file("missing.crt").to_string_lossy().into_owned());
    let cfg = parse_config(&bad.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg).is_err());
    let mut bad = value.clone();
    bad["aux"]["key_file"] = Value::String(pki.wrong_client_key.to_string_lossy().into_owned());
    let cfg = parse_config(&bad.to_string()).unwrap();
    let err = validate_runtime_files(&cfg).unwrap_err();
    assert!(err.contains("aux TLS"), "{err}");

    // Fencing executable exists/executable validation.
    let fence_ok = tmp.file("fence-ok");
    write_mode(&fence_ok, b"#!/bin/sh\nexit 0\n", 0o755);
    let mut v = value.clone();
    v["fencing_command"] = serde_json::json!([fence_ok.to_string_lossy()]);
    let cfg = parse_config(&v.to_string()).unwrap();
    let fv = validate_runtime_files(&cfg).unwrap();
    assert_eq!(
        fv.fencing_executable.as_deref(),
        Some(fence_ok.to_str().unwrap())
    );
    // check reports when the fence timeout may outlive the acquisition lease.
    let mut v_long_fence = v.clone();
    v_long_fence["fencing_timeout_seconds"] = Value::from(30);
    v_long_fence["lease_ttl_seconds"] = Value::from(10);
    let cfg_long = parse_config(&v_long_fence.to_string()).unwrap();
    let report_long = pgrust_ha_supervisor::check::check_report_from_config(
        &cfg_long,
        &validate_runtime_files(&cfg_long).unwrap(),
    );
    assert_eq!(report_long["fencing_timeout_may_outlive_lease_ttl"], true);
    assert!(report_long["plan"]
        .as_array()
        .unwrap()
        .iter()
        .any(|p| p.as_str().unwrap_or("").contains("may-outlive")));
    let report_short = run_check(path.to_str().unwrap()).unwrap();
    assert_eq!(report_short["fencing_timeout_may_outlive_lease_ttl"], false);
    let mut v = value.clone();
    v["fencing_command"] = serde_json::json!(["/definitely/not/a/real/fencing-binary"]);
    let cfg = parse_config(&v.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg).is_err());
    let non_exec = tmp.file("fence-noexec");
    write_mode(&non_exec, b"#!/bin/sh\nexit 0\n", 0o644);
    let mut v = value.clone();
    v["fencing_command"] = serde_json::json!([non_exec.to_string_lossy()]);
    let cfg = parse_config(&v.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg)
        .unwrap_err()
        .contains("not executable"));

    // Auth password file mode/first-line contract.
    let pw = tmp.file("etcd.pw");
    write_mode(&pw, b"secret-pass\nignored\n", 0o644);
    let mut v = value.clone();
    v["etcd"]["auth_user"] = Value::String("root".into());
    v["etcd"]["auth_password_file"] = Value::String(pw.to_string_lossy().into_owned());
    let cfg = parse_config(&v.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg).unwrap_err().contains("0600"));
    fs::set_permissions(&pw, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        read_auth_password(pw.to_str().unwrap()).unwrap(),
        "secret-pass"
    );
    let cfg = parse_config(&v.to_string()).unwrap();
    let fv = validate_runtime_files(&cfg).unwrap();
    assert!(fv.auth_configured);
    write_mode(&pw, b"\nsecret\n", 0o600);
    assert!(read_auth_password(pw.to_str().unwrap())
        .unwrap_err()
        .contains("empty"));
    let link = tmp.file("etcd-pw-link");
    symlink(&pw, &link).unwrap();
    assert!(read_auth_password(link.to_str().unwrap())
        .unwrap_err()
        .contains("symlink"));

    // lease_state_file existing symlink/loose mode rejected.
    let lease_target = tmp.file("real.state");
    write_mode(&lease_target, b"x", 0o600);
    let lease_link = tmp.file("lease.state");
    symlink(&lease_target, &lease_link).unwrap();
    let mut v = value.clone();
    v["lease_state_file"] = Value::String(lease_link.to_string_lossy().into_owned());
    let cfg = parse_config(&v.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg)
        .unwrap_err()
        .contains("symlink"));
    fs::remove_file(&lease_link).unwrap();
    write_mode(&lease_link, b"x", 0o644);
    let cfg = parse_config(&v.to_string()).unwrap();
    assert!(validate_runtime_files(&cfg).unwrap_err().contains("0600"));
}

#[test]
fn lease_state_contract_atomic_mode_and_validation() {
    let tmp = TempDir::new("lease-state");
    let state_path = tmp.file("pgrust-ha-lease.state");
    let mut writer = LeaseStateWriter::new(state_path.to_str().unwrap(), 10_000).unwrap();
    let primary = writer.write_primary(3, 4, "node-a", 9_500).unwrap();
    assert_eq!(primary.term, 3);
    assert_eq!(primary.epoch, 4);
    assert_eq!(primary.role, LeaseRole::Primary);
    assert_eq!(primary.lease_ttl_ms, 10_000);
    assert_eq!(primary.lease_remaining_ms, 9_500);
    assert_eq!(primary.renew_seq, 1);
    let meta = fs::symlink_metadata(&state_path).unwrap();
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    let text = fs::read_to_string(&state_path).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 9);
    assert_eq!(lines[0], "schema=pgrust-ha-lease-v1");
    assert_eq!(lines[1], "term=3");
    assert_eq!(lines[2], "epoch=4");
    assert_eq!(lines[3], "role=primary");
    assert_eq!(lines[4], "leader=node-a");
    assert_eq!(lines[5], "renew_seq=1");
    assert_eq!(lines[6], "lease_ttl_ms=10000");
    assert_eq!(lines[7], "lease_remaining_ms=9500");
    assert!(lines[8].starts_with("updated_unix_ms="));
    assert!(text.ends_with('\n'));
    let parsed = parse_lease_state(&text).unwrap();
    assert_eq!(parsed, primary);

    // Every renewal changes renew_seq (and updated timestamp); remaining is
    // capped to ttl.
    let p2 = writer.write_primary(3, 4, "node-a", 99_999).unwrap();
    assert_eq!(p2.renew_seq, 2);
    assert_eq!(p2.lease_remaining_ms, 10_000);
    assert!(p2.updated_unix_ms >= primary.updated_unix_ms);

    // Standby resets remaining to 0.
    let standby = writer.write_standby(5, 6, "node-b").unwrap();
    assert_eq!(standby.role, LeaseRole::Standby);
    assert_eq!(standby.lease_remaining_ms, 0);
    assert_eq!(standby.renew_seq, 3);
    let text = fs::read_to_string(&state_path).unwrap();
    assert!(text.contains("role=standby\n"));
    assert!(text.contains("lease_remaining_ms=0\n"));

    // No temp files left behind.
    let entries: Vec<String> = fs::read_dir(tmp.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n != "pgrust-ha-lease.state")
        .collect();
    assert!(entries.is_empty(), "leftover temp files: {entries:?}");

    // Invalid states rejected by validate/render/parse.
    let mut bad = primary.clone();
    bad.role = LeaseRole::Primary;
    bad.lease_remaining_ms = 0;
    assert!(bad.validate().is_err());
    bad.role = LeaseRole::Standby;
    bad.lease_remaining_ms = 5;
    assert!(bad.validate().is_err());
    bad.lease_remaining_ms = 0;
    bad.term = 0;
    assert!(bad.validate().is_err());
    bad.term = 1;
    bad.epoch = 0;
    assert!(bad.validate().is_err());
    bad.epoch = 1;
    bad.leader = "bad/leader".into();
    assert!(bad.validate().is_err());
    let mut invalid_text = text.clone();
    invalid_text.push_str("unknown=1\n");
    assert!(parse_lease_state(&invalid_text).is_err());
    assert!(parse_lease_state("schema=pgrust-ha-lease-v1\nterm=0\n").is_err());
    assert!(parse_lease_state(&text.replace("schema=pgrust-ha-lease-v1", "schema=other")).is_err());

    // Active state validated by FileValidation report.
    let pki = gen_pki(&tmp.file("pki2"));
    let cfg_json = config_json(
        "node-a",
        "https://127.0.0.1:1",
        "https://127.0.0.1:1",
        &pki,
        &state_path,
    );
    let cfg: Config = parse_config(&cfg_json.to_string()).unwrap();
    let fv = validate_runtime_files(&cfg).unwrap();
    assert_eq!(fv.lease_state_status, "valid");
}

#[test]
fn lease_state_rejects_symlink_targets_and_parents() {
    let tmp = TempDir::new("lease-symlink");
    let real_dir = tmp.file("real");
    fs::create_dir_all(&real_dir).unwrap();
    let real_dir = fs::canonicalize(&real_dir).unwrap();
    let real_target = real_dir.join("other.state");
    write_mode(&real_target, b"x", 0o600);
    let link_path = real_dir.join("lease.state");
    symlink(&real_target, &link_path).unwrap();
    let err = LeaseStateWriter::new(link_path.to_str().unwrap(), 10_000).unwrap_err();
    assert!(err.contains("symlink"), "{err}");

    let parent_link = tmp.file("parent-link");
    symlink(&real_dir, &parent_link).unwrap();
    let child = parent_link.join("state");
    let err = LeaseStateWriter::new(child.to_str().unwrap(), 10_000).unwrap_err();
    assert!(err.contains("parent"), "{err}");

    // Existing lease state with loose mode rejected.
    let loose = real_dir.join("loose.state");
    write_mode(&loose, b"x", 0o644);
    assert!(LeaseStateWriter::new(loose.to_str().unwrap(), 10_000).is_err());
    let missing_parent = real_dir.join("no-such-dir").join("state");
    assert!(LeaseStateWriter::new(missing_parent.to_str().unwrap(), 10_000).is_err());
}

#[test]
fn lease_state_writer_recovers_sequence_from_existing_file() {
    let tmp = TempDir::new("lease-seq");
    let path = tmp.file("lease.state");
    let mut writer = LeaseStateWriter::new(path.to_str().unwrap(), 5_000).unwrap();
    let _ = writer.write_primary(1, 1, "n1", 4_000).unwrap();
    let _ = writer.write_primary(1, 1, "n1", 4_000).unwrap();
    drop(writer);
    let mut writer = LeaseStateWriter::new(path.to_str().unwrap(), 5_000).unwrap();
    let state = writer.write_standby(2, 2, "n2").unwrap();
    assert_eq!(state.renew_seq, 3);
    let parsed = parse_lease_state(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(parsed.renew_seq, 3);
    assert_eq!(parsed.role, LeaseRole::Standby);
    let state = LeaseState {
        term: 1,
        epoch: 1,
        role: LeaseRole::Primary,
        leader: "n1".into(),
        renew_seq: 1,
        lease_ttl_ms: 1000,
        lease_remaining_ms: 2000,
        updated_unix_ms: 0,
    };
    assert!(state.render().is_err());
}
