//! Offline `pgrust-ha check` validation and plan report. Never contacts etcd
//! or aux and never mutates the lease state file.

use serde_json::{json, Value};

use crate::config::{load_config, validate_runtime_files, Config, FileValidation};

pub const CHECK_SCHEMA: &str = "pgrust-ha-check-v1";

fn check_plan(cfg: &Config) -> Vec<String> {
    let mut plan = vec![
        "load-owner-only-config-and-offline-validate-tls-fence-and-paths".to_string(),
        "write-standby-invalid-lease-state-on-startup".to_string(),
        format!(
            "read-etcd-keys-under-{}-term-leader-last_leader",
            cfg.key_prefix
        ),
        format!(
            "acquire-etcd-lease-ttl-{}s-with-cas-term-increment",
            cfg.lease_ttl_seconds
        ),
        "fence-previous-last_leader-before-promotion".to_string(),
        "unfence-and-promote-local-pgrust-over-mtls-aux-after-confirmed-fence".to_string(),
        format!(
            "renew-etcd-lease-every-{}ms-and-rewrite-lease-state-file-atomically",
            cfg.renew_interval_ms
        ),
        "fence-local-pgrust-and-write-standby-on-lease-loss-or-etcd-unavailability".to_string(),
    ];
    if cfg.fencing_command.is_some() {
        plan.push(format!(
            "external-fencing-enabled-timeout-{}s-direct-argv",
            cfg.fencing_timeout_seconds
        ));
        if cfg.fencing_timeout_seconds >= cfg.lease_ttl_seconds {
            plan.push(format!(
                "warning-fencing-timeout-{}s-may-outlive-{}s-acquisition-lease-retries-are-fail-closed",
                cfg.fencing_timeout_seconds, cfg.lease_ttl_seconds
            ));
        }
    } else {
        plan.push(
            "no-external-fencing-command-configured-fail-closed-if-old-leader-must-be-fenced"
                .to_string(),
        );
    }
    if cfg.watchdog_notify {
        plan.push("sd_notify-ready-watchdog-stopping-when-NOTIFY_SOCKET-is-set".to_string());
    }
    plan
}

pub fn check_report_from_config(cfg: &Config, validation: &FileValidation) -> Value {
    let fencing = match &cfg.fencing_command {
        Some(argv) => json!({
            "configured": true,
            "program": validation.fencing_executable,
            "argv_count": argv.len(),
            "timeout_seconds": cfg.fencing_timeout_seconds,
        }),
        None => json!({
            "configured": false,
            "program": Value::Null,
            "argv_count": 0,
            "timeout_seconds": cfg.fencing_timeout_seconds,
        }),
    };
    let watchdog_socket_set = std::env::var("NOTIFY_SOCKET")
        .ok()
        .filter(|s| !s.is_empty())
        .is_some();
    let fencing_timeout_may_outlive_lease =
        cfg.fencing_command.is_some() && cfg.fencing_timeout_seconds >= cfg.lease_ttl_seconds;
    json!({
        "schema": CHECK_SCHEMA,
        "ok": true,
        "fencing_timeout_may_outlive_lease_ttl": fencing_timeout_may_outlive_lease,
        "cluster_id": cfg.cluster_id,
        "node_id": cfg.node_id,
        "key_prefix": cfg.key_prefix,
        "etcd": {
            "endpoints": cfg.etcd.endpoints,
            "transport": validation.etcd_tls,
            "tls_min_version": "TLSv1.2",
            "auth_configured": validation.auth_configured,
            "request_timeout_ms": cfg.etcd.request_timeout_ms,
            "allow_insecure_http": cfg.etcd.allow_insecure_http,
        },
        "lease_ttl_seconds": cfg.lease_ttl_seconds,
        "renew_interval_ms": cfg.renew_interval_ms,
        "poll_interval_ms": cfg.poll_interval_ms,
        "fencing": fencing,
        "aux": {
            "url": cfg.aux.url,
            "transport": validation.aux_tls,
            "incarnation": cfg.aux.incarnation,
        },
        "lease_state_file": cfg.lease_state_file,
        "lease_state_status": validation.lease_state_status,
        "watchdog_notify": cfg.watchdog_notify,
        "watchdog_socket_configured": watchdog_socket_set,
        "network_calls_performed": false,
        "mutations_performed": false,
        "plan": check_plan(cfg),
    })
}

pub fn run_check(config_path: &str) -> Result<Value, String> {
    let cfg = load_config(config_path)?;
    let validation = validate_runtime_files(&cfg)?;
    Ok(check_report_from_config(&cfg, &validation))
}
