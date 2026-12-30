//! Prometheus text-format rendering for the aux `GET /metrics` endpoint.
//!
//! Metric names and labels follow the shipped `pgrust_instance_aux_*` bridge
//! contract (`deploy/monitoring/pgrust_aux_bridge.py`) so a native scrape and a
//! textfile bridge scrape are interchangeable for the alert rules. Values are
//! gauges; booleans are `1`/`0`; null/unknown fields are omitted rather than
//! emitted as zero.

use std::fmt::{Display, Write};

use crate::names::pm_state_name;
use crate::probes::{self, View};
use crate::sample::Usage;
use crate::tls::CertInfo;

/// Prometheus text exposition format 0.0.4 content type.
pub(crate) const CONTENT_TYPE: &str = "text/plain; version=0.0.4; charset=utf-8";

struct Family {
    name: &'static str,
    help: &'static str,
    samples: Vec<(String, String)>,
}

struct PromOut {
    families: Vec<Family>,
}

fn flag(v: bool) -> u8 {
    if v { 1 } else { 0 }
}

/// Escape a label value for Prometheus text format: backslash, double quote and
/// newline are the only defined escapes; other control characters are replaced
/// with a space so they can never break a sample line.
pub(crate) fn escape_label_value(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    out
}

impl PromOut {
    fn new() -> Self {
        PromOut { families: Vec::new() }
    }

    fn gauge(&mut self, name: &'static str, help: &'static str, labels: &[(&str, &str)], value: impl Display) {
        let mut sample_labels = String::new();
        if !labels.is_empty() {
            sample_labels.push('{');
            for (i, (key, value)) in labels.iter().enumerate() {
                if i > 0 {
                    sample_labels.push(',');
                }
                let _ = write!(sample_labels, "{}=\"{}\"", key, escape_label_value(value));
            }
            sample_labels.push('}');
        }
        let sample = (sample_labels, value.to_string());
        if let Some(f) = self.families.iter_mut().find(|f| f.name == name) {
            f.samples.push(sample);
        } else {
            self.families.push(Family {
                name,
                help,
                samples: vec![sample],
            });
        }
    }

    fn finish(self) -> String {
        let mut out = String::new();
        for family in self.families {
            let _ = writeln!(out, "# HELP {} {}", family.name, family.help);
            let _ = writeln!(out, "# TYPE {} gauge", family.name);
            for (labels, value) in family.samples {
                let _ = writeln!(out, "{}{} {}", family.name, labels, value);
            }
        }
        out
    }
}

fn usage(m: &mut PromOut, disk: &str, u: Usage) {
    let (total_name, total_help, avail_name, avail_help, used_name, used_help) = match disk {
        "data" => (
            "pgrust_instance_aux_disk_data_total_bytes",
            "instance_aux disk.data.total_bytes from /metrics",
            "pgrust_instance_aux_disk_data_avail_bytes",
            "instance_aux disk.data.avail_bytes from /metrics",
            "pgrust_instance_aux_disk_data_used_bytes",
            "instance_aux disk.data used bytes (total_bytes - avail_bytes)",
        ),
        _ => (
            "pgrust_instance_aux_disk_wal_total_bytes",
            "instance_aux disk.wal.total_bytes from /metrics",
            "pgrust_instance_aux_disk_wal_avail_bytes",
            "instance_aux disk.wal.avail_bytes from /metrics",
            "pgrust_instance_aux_disk_wal_used_bytes",
            "instance_aux disk.wal used bytes (total_bytes - avail_bytes)",
        ),
    };
    m.gauge(total_name, total_help, &[], u.total_bytes);
    m.gauge(avail_name, avail_help, &[], u.avail_bytes);
    m.gauge(used_name, used_help, &[], u.total_bytes.saturating_sub(u.avail_bytes));
}

fn cert(m: &mut PromOut, name: &str, c: &CertInfo) {
    m.gauge(
        "pgrust_instance_aux_tls_not_after_timestamp_seconds",
        "instance_aux TLS certificate not_after Unix timestamp in seconds",
        &[("cert", name)],
        c.not_after,
    );
}

pub(crate) fn render(v: &View<'_>) -> String {
    let s = v.sample;
    let mut m = PromOut::new();

    m.gauge(
        "pgrust_instance_aux_up",
        "1 when the instance_aux /metrics endpoint is answering",
        &[],
        1,
    );
    m.gauge(
        "pgrust_instance_aux_ready",
        "instance_aux probes.ready.ok from /metrics (1 ready, 0 not ready)",
        &[],
        flag(probes::ready(v).ok),
    );
    m.gauge(
        "pgrust_instance_aux_probe_startup_ok",
        "instance_aux probes.startup.ok from /metrics (1 ok, 0 failed)",
        &[],
        flag(probes::startup(v).ok),
    );
    m.gauge(
        "pgrust_instance_aux_probe_live_ok",
        "instance_aux probes.live.ok from /metrics (1 ok, 0 failed)",
        &[],
        flag(probes::live(v).ok),
    );
    m.gauge(
        "pgrust_instance_aux_fenced",
        "instance_aux fenced flag from /metrics (1 fenced)",
        &[],
        flag(v.fenced),
    );
    m.gauge(
        "pgrust_instance_aux_crash_restart",
        "instance_aux crash_restart flag from /metrics (1 crash restart)",
        &[],
        flag(v.fatal_error),
    );

    m.gauge(
        "pgrust_instance_aux_role_info",
        "instance_aux role label from /metrics",
        &[("role", probes::role(v))],
        1,
    );
    let server_state = pm_state_name(v.pm_state);
    m.gauge(
        "pgrust_instance_aux_server_state_info",
        "instance_aux server_state label from /metrics",
        &[("server_state", server_state)],
        1,
    );
    m.gauge(
        "pgrust_instance_aux_epoch",
        "instance_aux epoch from /metrics",
        &[],
        v.epoch,
    );
    if let Some(s) = s {
        m.gauge(
            "pgrust_instance_aux_identity_info",
            "instance_aux identity labels from /metrics",
            &[
                ("cluster", s.identity.cluster.as_str()),
                ("instance", s.identity.instance.as_str()),
                ("incarnation", s.identity.incarnation.as_str()),
            ],
            1,
        );
        m.gauge(
            "pgrust_instance_aux_timeline",
            "instance_aux timeline from /metrics",
            &[],
            s.timeline as u64,
        );
        m.gauge(
            "pgrust_instance_aux_sample_age_ms",
            "instance_aux sample age in milliseconds",
            &[],
            v.now_ms - s.taken_ms,
        );
        m.gauge(
            "pgrust_instance_aux_liveness_seq",
            "instance_aux liveness sequence from /metrics",
            &[],
            s.live.seq,
        );
        m.gauge(
            "pgrust_instance_aux_liveness_source_info",
            "instance_aux liveness source label from /metrics",
            &[("source", s.live.source)],
            1,
        );
        m.gauge(
            "pgrust_instance_aux_wal_budget_bytes",
            "instance_aux disk.wal_budget_bytes from /metrics",
            &[],
            s.wal_budget_bytes,
        );
        m.gauge(
            "pgrust_instance_aux_connections_current",
            "instance_aux connections.current from /metrics",
            &[],
            s.connections as i64,
        );
        m.gauge(
            "pgrust_instance_aux_connections_max",
            "instance_aux connections.max from /metrics",
            &[],
            s.max_connections as i64,
        );
    }
    if let Some(term) = s.and_then(|s| s.external.term) {
        m.gauge(
            "pgrust_instance_aux_term",
            "instance_aux term from /metrics",
            &[],
            term,
        );
    }
    if let Some(ha) = &v.ha_lease {
        m.gauge(
            "pgrust_instance_aux_ha_lease_valid",
            "instance_aux HA lease valid from /metrics (1 valid)",
            &[],
            flag(ha.valid),
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_remaining_ms",
            "instance_aux HA lease remaining until local fence deadline (min mono/wall)",
            &[],
            ha.remaining_ms,
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_wall_remaining_ms",
            "instance_aux HA lease remaining until wall deadline",
            &[],
            ha.wall_remaining_ms,
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_term",
            "instance_aux HA lease term from /metrics",
            &[],
            ha.term,
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_epoch",
            "instance_aux HA lease epoch from /metrics",
            &[],
            ha.epoch,
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_role_info",
            "instance_aux HA lease role info (primary|standby|none)",
            &[("role", ha.role)],
            1,
        );
        m.gauge(
            "pgrust_instance_aux_ha_lease_block_info",
            "instance_aux HA lease block reason info",
            &[("block", ha.block)],
            1,
        );
    }
    m.gauge(
        "pgrust_instance_aux_write_wedged",
        "instance_aux liveness.write_wedged flag from /metrics (1 wedged)",
        &[],
        flag(v.write_wedged),
    );
    if let Some(age) = probes::commit_age(v) {
        m.gauge(
            "pgrust_instance_aux_liveness_commit_age_ms",
            "instance_aux liveness.commit_age_ms from /metrics",
            &[],
            age,
        );
    }
    if let Some(u) = s.and_then(|s| s.data_disk) {
        usage(&mut m, "data", u);
    }
    if let Some(u) = s.and_then(|s| s.wal_disk) {
        usage(&mut m, "wal", u);
    }
    if let Some(v) = s.and_then(|s| s.lag_bytes) {
        m.gauge(
            "pgrust_instance_aux_lag_bytes",
            "instance_aux lag.bytes from /metrics",
            &[],
            v,
        );
    }
    if let Some(v) = s.and_then(|s| s.lag_ms) {
        m.gauge(
            "pgrust_instance_aux_lag_ms",
            "instance_aux lag.ms from /metrics",
            &[],
            v,
        );
    }
    if let Some(c) = s.and_then(|s| s.tls_aux.as_ref()) {
        cert(&mut m, "aux", c);
    }
    if let Some(c) = s.and_then(|s| s.tls_server.as_ref()) {
        cert(&mut m, "server", c);
    }

    m.finish()
}
