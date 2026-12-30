//! etcd lease-backed leader election, external fence, aux unfence/promote,
//! lease-state publication and fail-closed step-down state machine.

use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::aux::{AuxClient, AuxControl, AuxStatus};
use crate::config::Config;
use crate::etcd::{
    parse_tolerant_i64, parse_tolerant_u64, Compare, EtcdClient, RangeResult, TxnOp, TxnRequest,
};
use crate::fence::{CommandFenceRunner, FenceOutcome, FenceRequest, FenceRunner};
use crate::lease::{validate_node_id, LeaseRole, LeaseState, LeaseStateWriter};
use crate::log::Logger;
use crate::watchdog::Watchdog;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum WrittenKind {
    Primary,
    Standby,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct WrittenSnapshot {
    kind: WrittenKind,
    term: u64,
    epoch: u64,
    leader: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeaderDoc {
    pub node_id: String,
    pub term: u64,
    pub lease_id: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LastLeader {
    pub node_id: String,
    pub term: u64,
}

fn truncate_err(s: &str) -> String {
    let cleaned: String = s.chars().filter(|c| !c.is_control()).take(300).collect();
    cleaned
}

#[derive(Default)]
struct LeaseKeepaliveStats {
    renewals: u64,
    failures: u64,
    last_ttl_seconds: Option<i64>,
    last_error: Option<String>,
}

/// Background keepalive for the candidate acquisition lease while blocking
/// acquisition steps run (external fence, aux unfence/promote/poll wait). It
/// only calls `/v3/lease/keepalive` on the candidate lease id: it never writes
/// the lease-state file, calls aux, or mutates etcd keys. The thread is always
/// stopped and joined before failure cleanup or leader_ready publication.
struct LeaseKeepalive {
    term: u64,
    stop_tx: Option<mpsc::Sender<()>>,
    handle: Option<JoinHandle<LeaseKeepaliveStats>>,
}

impl LeaseKeepalive {
    fn stop(mut self) -> LeaseKeepaliveStats {
        self.stop_and_join()
    }

    fn stop_and_join(&mut self) -> LeaseKeepaliveStats {
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
        match self.handle.take() {
            Some(handle) => handle.join().unwrap_or_else(|_| LeaseKeepaliveStats {
                failures: 1,
                last_error: Some("acquisition keepalive thread panicked".into()),
                ..LeaseKeepaliveStats::default()
            }),
            None => LeaseKeepaliveStats::default(),
        }
    }
}

impl Drop for LeaseKeepalive {
    fn drop(&mut self) {
        let _ = self.stop_and_join();
    }
}

fn spawn_lease_keepalive(cfg: &Config, term: u64, lease_id: i64) -> Result<LeaseKeepalive, String> {
    let (stop_tx, stop_rx) = mpsc::channel::<()>();
    let thread_cfg = cfg.clone();
    let interval = Duration::from_millis(cfg.renew_interval_ms.max(1));
    let handle = thread::Builder::new()
        .name(format!("pgrust-ha-acquire-{term}"))
        .spawn(move || {
            let mut stats = LeaseKeepaliveStats::default();
            let mut client = match EtcdClient::from_config(&thread_cfg) {
                Ok(client) => client,
                Err(e) => {
                    stats.failures = 1;
                    stats.last_error = Some(truncate_err(&format!("client init: {e}")));
                    return stats;
                }
            };
            loop {
                match stop_rx.recv_timeout(interval) {
                    Ok(()) | Err(RecvTimeoutError::Disconnected) => break,
                    Err(RecvTimeoutError::Timeout) => {}
                }
                match client.lease_keepalive(lease_id) {
                    Ok(ttl) => {
                        stats.renewals = stats.renewals.saturating_add(1);
                        stats.last_ttl_seconds = Some(ttl);
                    }
                    Err(e) => {
                        stats.failures = stats.failures.saturating_add(1);
                        stats.last_error = Some(truncate_err(&e));
                    }
                }
            }
            stats
        })
        .map_err(|e| format!("spawn acquisition keepalive thread: {e}"))?;
    Ok(LeaseKeepalive {
        term,
        stop_tx: Some(stop_tx),
        handle: Some(handle),
    })
}

fn parse_term_bytes(bytes: &[u8]) -> Result<u64, String> {
    let text = std::str::from_utf8(bytes).map_err(|_| "term key is not UTF-8".to_string())?;
    let trimmed = text.trim();
    if let Ok(v) = trimmed.parse::<u64>() {
        if v >= 1 {
            return Ok(v);
        }
        return Err("term key value must be >= 1".into());
    }
    if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
        if let Some(v) = parse_tolerant_u64(&value) {
            if v >= 1 {
                return Ok(v);
            }
        }
    }
    Err("term key value is not a valid positive integer".into())
}

fn parse_leader_bytes(bytes: &[u8]) -> Result<LeaderDoc, String> {
    let value: Value =
        serde_json::from_slice(bytes).map_err(|e| format!("leader key JSON: {e}"))?;
    let obj = value
        .as_object()
        .ok_or_else(|| "leader key is not a JSON object".to_string())?;
    let node_id = obj
        .get("node_id")
        .and_then(Value::as_str)
        .ok_or_else(|| "leader key missing node_id".to_string())?
        .to_string();
    validate_node_id(&node_id)?;
    let term = obj
        .get("term")
        .and_then(parse_tolerant_u64)
        .filter(|t| *t >= 1)
        .ok_or_else(|| "leader key missing/invalid term".to_string())?;
    let lease_id = match obj.get("lease_id") {
        None | Some(Value::Null) => None,
        Some(v) => {
            let id = parse_tolerant_i64(v)
                .ok_or_else(|| "leader key has invalid lease_id".to_string())?;
            if id > 0 {
                Some(id)
            } else {
                None
            }
        }
    };
    Ok(LeaderDoc {
        node_id,
        term,
        lease_id,
    })
}

fn parse_last_leader_bytes(bytes: &[u8]) -> Result<LastLeader, String> {
    let value: Value =
        serde_json::from_slice(bytes).map_err(|e| format!("last_leader key JSON: {e}"))?;
    let obj = value
        .as_object()
        .ok_or_else(|| "last_leader key is not a JSON object".to_string())?;
    let node_id = obj
        .get("node_id")
        .and_then(Value::as_str)
        .ok_or_else(|| "last_leader key missing node_id".to_string())?
        .to_string();
    validate_node_id(&node_id)?;
    let term = obj
        .get("term")
        .and_then(parse_tolerant_u64)
        .filter(|t| *t >= 1)
        .ok_or_else(|| "last_leader key missing/invalid term".to_string())?;
    Ok(LastLeader { node_id, term })
}

fn encode_last_leader(last: &LastLeader) -> Vec<u8> {
    let value = json!({"node_id": last.node_id, "term": last.term});
    serde_json::to_vec(&value).unwrap_or_else(|_| {
        format!(
            "{{\"node_id\":\"{}\",\"term\":{}}}",
            last.node_id, last.term
        )
        .into_bytes()
    })
}

fn range_term(range: &RangeResult) -> Result<u64, String> {
    if range.kvs.is_empty() {
        return Ok(0);
    }
    if range.kvs.len() != 1 {
        return Err("term range returned more than one key".into());
    }
    parse_term_bytes(&range.kvs[0].value)
}

fn range_leader(range: &RangeResult) -> Result<Option<LeaderDoc>, String> {
    if range.kvs.is_empty() {
        return Ok(None);
    }
    if range.kvs.len() != 1 {
        return Err("leader range returned more than one key".into());
    }
    Ok(Some(parse_leader_bytes(&range.kvs[0].value)?))
}

fn range_last_leader(range: &RangeResult) -> Result<Option<LastLeader>, String> {
    if range.kvs.is_empty() {
        return Ok(None);
    }
    if range.kvs.len() != 1 {
        return Err("last_leader range returned more than one key".into());
    }
    Ok(Some(parse_last_leader_bytes(&range.kvs[0].value)?))
}

pub struct Engine {
    cfg: Config,
    etcd: EtcdClient,
    aux: Box<dyn AuxControl>,
    fence: Box<dyn FenceRunner>,
    lease: LeaseStateWriter,
    log: Logger,
    watchdog: Watchdog,
    observed_term: u64,
    epoch: u64,
    known_leader: Option<String>,
    last_written: Option<WrittenSnapshot>,
    last_unavailable_log: Option<(String, Instant)>,
    is_leader: bool,
    lease_id: Option<i64>,
    leader_term: u64,
    leader_epoch: u64,
    next_renew: Option<Instant>,
    acquisition_keepalive: Option<LeaseKeepalive>,
    stopped: bool,
}

impl Engine {
    pub fn new(cfg: &Config, log: Logger) -> Result<Self, String> {
        let etcd = EtcdClient::from_config(cfg)?;
        let aux: Box<dyn AuxControl> = Box::new(AuxClient::from_config(cfg)?);
        let fence: Box<dyn FenceRunner> = Box::new(CommandFenceRunner::from_config(cfg)?);
        let watchdog = Watchdog::from_config(cfg.watchdog_notify);
        Self::with_clients(cfg, etcd, aux, fence, log, watchdog)
    }

    pub fn with_clients(
        cfg: &Config,
        etcd: EtcdClient,
        aux: Box<dyn AuxControl>,
        fence: Box<dyn FenceRunner>,
        log: Logger,
        watchdog: Watchdog,
    ) -> Result<Self, String> {
        let lease = LeaseStateWriter::new(&cfg.lease_state_file, cfg.ttl_ms())?;
        Ok(Engine {
            cfg: cfg.clone(),
            etcd,
            aux,
            fence,
            lease,
            log,
            watchdog,
            observed_term: 0,
            epoch: 0,
            known_leader: None,
            last_written: None,
            last_unavailable_log: None,
            is_leader: false,
            lease_id: None,
            leader_term: 0,
            leader_epoch: 0,
            next_renew: None,
            acquisition_keepalive: None,
            stopped: false,
        })
    }

    pub fn config(&self) -> &Config {
        &self.cfg
    }

    pub fn is_leader(&self) -> bool {
        self.is_leader
    }

    pub fn observed_term(&self) -> u64 {
        self.observed_term
    }

    fn start_acquisition_keepalive(&mut self, term: u64, lease_id: i64) {
        self.stop_acquisition_keepalive();
        match spawn_lease_keepalive(&self.cfg, term, lease_id) {
            Ok(keepalive) => {
                self.acquisition_keepalive = Some(keepalive);
            }
            Err(e) => {
                self.log.warn(
                    "acquire_keepalive_unavailable",
                    json!({"role":"standby","term":term,"error":truncate_err(&e)}),
                );
            }
        }
    }

    fn stop_acquisition_keepalive(&mut self) {
        let Some(keepalive) = self.acquisition_keepalive.take() else {
            return;
        };
        let term = keepalive.term;
        let stats = keepalive.stop();
        if stats.renewals == 0 && stats.failures == 0 {
            return;
        }
        let mut extra = json!({
            "role":"standby",
            "term":term,
            "renewals":stats.renewals,
            "failures":stats.failures,
            "last_ttl_seconds":stats.last_ttl_seconds,
        });
        if let Some(err) = stats.last_error {
            extra["last_error"] = Value::String(err);
        }
        self.log.info("acquire_keepalive", extra);
    }

    fn term_key(&self) -> Vec<u8> {
        format!("{}/term", self.cfg.key_prefix).into_bytes()
    }

    fn leader_key(&self) -> Vec<u8> {
        format!("{}/leader", self.cfg.key_prefix).into_bytes()
    }

    fn last_leader_key(&self) -> Vec<u8> {
        format!("{}/last_leader", self.cfg.key_prefix).into_bytes()
    }

    fn snapshot(state: &LeaseState) -> WrittenSnapshot {
        WrittenSnapshot {
            kind: match state.role {
                LeaseRole::Primary => WrittenKind::Primary,
                LeaseRole::Standby => WrittenKind::Standby,
            },
            term: state.term,
            epoch: state.epoch,
            leader: state.leader.clone(),
        }
    }

    fn write_standby_state(
        &mut self,
        term: u64,
        epoch: u64,
        leader: &str,
        force: bool,
    ) -> Result<(), String> {
        let term = term.max(1);
        let epoch = epoch.max(1);
        let snap = WrittenSnapshot {
            kind: WrittenKind::Standby,
            term,
            epoch,
            leader: leader.to_string(),
        };
        if !force && self.last_written.as_ref() == Some(&snap) {
            return Ok(());
        }
        match self.lease.write_standby(term, epoch, leader) {
            Ok(state) => {
                self.last_written = Some(Self::snapshot(&state));
                Ok(())
            }
            Err(e) => {
                self.log.error(
                    "lease_state_write_failed",
                    json!({"role":"standby","term":term,"epoch":epoch,"leader":leader,"error":truncate_err(&e)}),
                );
                Err(e)
            }
        }
    }

    fn write_primary_state(
        &mut self,
        term: u64,
        epoch: u64,
        remaining_ms: u64,
    ) -> Result<LeaseState, String> {
        match self
            .lease
            .write_primary(term, epoch, &self.cfg.node_id, remaining_ms)
        {
            Ok(state) => {
                self.last_written = Some(Self::snapshot(&state));
                Ok(state)
            }
            Err(e) => {
                self.log.error(
                    "lease_state_write_failed",
                    json!({"role":"primary","term":term,"epoch":epoch,"leader":self.cfg.node_id,"error":truncate_err(&e)}),
                );
                Err(e)
            }
        }
    }

    fn revoke_best_effort(&mut self, lease_id: i64, reason: &str) {
        let role = if self.is_leader { "primary" } else { "standby" };
        let term = self.leader_term.max(self.observed_term).max(1);
        let leader = self
            .known_leader
            .clone()
            .unwrap_or_else(|| self.cfg.node_id.clone());
        match self.etcd.lease_revoke(lease_id) {
            Ok(()) => {
                self.log.info(
                    "lease_revoked",
                    json!({"role":role,"term":term,"leader":leader,"reason":reason}),
                );
            }
            Err(e) => {
                self.log.warn(
                    "lease_revoke_failed",
                    json!({"role":role,"term":term,"leader":leader,"reason":reason,"error":truncate_err(&e)}),
                );
            }
        }
    }

    fn log_unavailable(&mut self, action: &str, reason: &str, error: &str) {
        let now = Instant::now();
        let should_log = match &self.last_unavailable_log {
            Some((last_reason, at)) => {
                last_reason != reason || now.duration_since(*at) >= Duration::from_secs(5)
            }
            None => true,
        };
        if should_log {
            self.log.warn(
                action,
                json!({
                    "role": if self.is_leader { "primary" } else { "standby" },
                    "term": self.observed_term.max(1),
                    "leader": self.known_leader.clone().unwrap_or_else(|| self.cfg.node_id.clone()),
                    "reason": reason,
                    "error": truncate_err(error),
                }),
            );
            self.last_unavailable_log = Some((reason.to_string(), now));
        }
    }

    fn clear_unavailable_log(&mut self) {
        self.last_unavailable_log = None;
    }

    fn update_epoch_from_aux(&mut self, status: &AuxStatus) {
        self.epoch = self.epoch.max(status.epoch).max(self.observed_term).max(1);
    }

    fn incarnation_matches(&self, status: &AuxStatus) -> bool {
        match &status.incarnation {
            Some(inc) => inc == &self.cfg.aux.incarnation,
            None => true,
        }
    }

    fn fence_local_aux(&mut self, reason: &str, term: u64, epoch_hint: u64, force: bool) {
        let mut epoch = epoch_hint.max(self.epoch).max(term).max(1);
        let mut should_fence = force;
        match self.aux.status() {
            Ok(status) => {
                if status.epoch > self.epoch {
                    self.epoch = status.epoch;
                }
                epoch = epoch.max(self.epoch).max(status.epoch).max(1);
                if status.role == "primary" && (!status.fenced || force) {
                    should_fence = true;
                }
            }
            Err(_) => {
                if force {
                    should_fence = true;
                }
            }
        }
        if !should_fence {
            return;
        }
        match self
            .aux
            .fence(true, epoch, &self.cfg.aux.incarnation, reason)
        {
            Ok(res) => {
                let fence_result = if res.fenced {
                    "confirmed"
                } else {
                    "unexpected_response"
                };
                self.log.warn(
                    "fence_local",
                    json!({
                        "role":"standby",
                        "term":term,
                        "epoch":epoch,
                        "leader":self.cfg.node_id,
                        "reason":reason,
                        "fence_result":fence_result,
                    }),
                );
            }
            Err(e) => {
                self.log.warn(
                    "fence_local",
                    json!({
                        "role":"standby",
                        "term":term,
                        "epoch":epoch,
                        "leader":self.cfg.node_id,
                        "reason":reason,
                        "fence_result":"failed",
                        "error":truncate_err(&e),
                    }),
                );
            }
        }
    }

    /// Write initial standby/invalid state and send systemd READY=1.
    pub fn startup(&mut self) -> Result<(), String> {
        let term = self.observed_term.max(1);
        let epoch = self.epoch.max(1);
        let leader = self
            .known_leader
            .clone()
            .unwrap_or_else(|| self.cfg.node_id.clone());
        self.write_standby_state(term, epoch, &leader, true)?;
        self.watchdog.ready();
        self.log.info(
            "startup",
            json!({"role":"standby","term":term,"epoch":epoch,"leader":leader,"watchdog_notify":self.watchdog.enabled()}),
        );
        Ok(())
    }

    pub fn step(&mut self) {
        if self.is_leader {
            self.leader_iteration();
        } else {
            self.follower_iteration();
        }
        self.watchdog.watchdog();
    }

    fn follower_iteration(&mut self) {
        let term_key = self.term_key();
        let leader_key = self.leader_key();
        let term_range = self.etcd.kv_range(&term_key);
        let leader_range = self.etcd.kv_range(&leader_key);
        let (term_range, leader_range) = match (term_range, leader_range) {
            (Ok(t), Ok(l)) => (t, l),
            (t_res, l_res) => {
                let mut parts = Vec::new();
                if let Err(e) = t_res {
                    parts.push(format!("term: {e}"));
                }
                if let Err(e) = l_res {
                    parts.push(format!("leader: {e}"));
                }
                let detail = parts.join("; ");
                self.log_unavailable("fail_closed", "etcd_unavailable", &detail);
                let term = self.observed_term.max(1);
                let epoch = self.epoch.max(term).max(1);
                let leader = self
                    .known_leader
                    .clone()
                    .unwrap_or_else(|| self.cfg.node_id.clone());
                let _ = self.write_standby_state(term, epoch, &leader, false);
                self.fence_local_aux("etcd_unavailable", term, epoch, false);
                return;
            }
        };
        let observed = match range_term(&term_range) {
            Ok(v) => v,
            Err(e) => {
                self.log_unavailable("fail_closed", "corrupt_term_key", &e);
                let term = self.observed_term.max(1);
                let epoch = self.epoch.max(term).max(1);
                let leader = self
                    .known_leader
                    .clone()
                    .unwrap_or_else(|| self.cfg.node_id.clone());
                let _ = self.write_standby_state(term, epoch, &leader, false);
                self.fence_local_aux("corrupt_term_key", term, epoch, false);
                return;
            }
        };
        let leader_doc = match range_leader(&leader_range) {
            Ok(v) => v,
            Err(e) => {
                self.log_unavailable("fail_closed", "corrupt_leader_key", &e);
                let term = self.observed_term.max(1);
                let epoch = self.epoch.max(term).max(1);
                let leader = self
                    .known_leader
                    .clone()
                    .unwrap_or_else(|| self.cfg.node_id.clone());
                let _ = self.write_standby_state(term, epoch, &leader, false);
                self.fence_local_aux("corrupt_leader_key", term, epoch, false);
                return;
            }
        };
        self.clear_unavailable_log();
        let mut term_increased = false;
        if observed > self.observed_term {
            self.observed_term = observed;
            term_increased = true;
        }
        if let Some(doc) = &leader_doc {
            self.known_leader = Some(doc.node_id.clone());
            if doc.term > self.epoch {
                self.epoch = doc.term;
            }
            if doc.term > self.observed_term {
                // A leader key term ahead of a missing/old term key is still a
                // term increase that must fence any stale local primary.
                self.observed_term = doc.term;
                term_increased = true;
            }
        } else {
            self.known_leader = None;
        }
        if observed > self.epoch {
            self.epoch = observed;
        }
        if term_increased {
            let term = self.observed_term.max(1);
            let epoch = self.epoch.max(term).max(1);
            let leader = leader_doc
                .as_ref()
                .map(|d| d.node_id.clone())
                .unwrap_or_else(|| self.cfg.node_id.clone());
            let _ = self.write_standby_state(term, epoch, &leader, true);
            self.log.info(
                "observed_term",
                json!({"role":"standby","term":term,"epoch":epoch,"leader":leader}),
            );
        }
        let term = self.observed_term.max(1);
        let epoch = self.epoch.max(term).max(1);
        self.fence_local_aux("standby_watch", term, epoch, false);
        if leader_doc.is_none() {
            self.try_acquire();
        }
    }

    fn parse_term_for_acquire(&self, range: &RangeResult) -> Result<(u64, Compare), String> {
        if range.kvs.is_empty() {
            return Ok((0, Compare::create_revision(self.term_key(), 0)));
        }
        if range.kvs.len() != 1 {
            return Err("term range returned more than one key".into());
        }
        let kv = &range.kvs[0];
        let term = parse_term_bytes(&kv.value)?;
        if kv.mod_revision == 0 {
            return Err("term key has mod_revision 0".into());
        }
        Ok((
            term,
            Compare::mod_revision(self.term_key(), kv.mod_revision),
        ))
    }

    fn abort_acquire(&mut self, action: &str, detail: &str, lease_id: i64) {
        self.log.warn(
            action,
            json!({
                "role":"standby",
                "term":self.observed_term.max(1),
                "epoch":self.epoch.max(1),
                "leader":self.known_leader.clone().unwrap_or_else(|| self.cfg.node_id.clone()),
                "error":truncate_err(detail),
            }),
        );
        let term = self.observed_term.max(1);
        let epoch = self.epoch.max(term).max(1);
        let leader = self
            .known_leader
            .clone()
            .unwrap_or_else(|| self.cfg.node_id.clone());
        let _ = self.write_standby_state(term, epoch, &leader, true);
        self.fence_local_aux(action, term, epoch, false);
        self.revoke_best_effort(lease_id, action);
    }

    fn try_acquire(&mut self) {
        let lease_id = match self.etcd.lease_grant(self.cfg.lease_ttl_seconds) {
            Ok(id) => id,
            Err(e) => {
                self.log_unavailable("acquire_grant_failed", "lease_grant_failed", &e);
                let term = self.observed_term.max(1);
                let epoch = self.epoch.max(term).max(1);
                let leader = self
                    .known_leader
                    .clone()
                    .unwrap_or_else(|| self.cfg.node_id.clone());
                let _ = self.write_standby_state(term, epoch, &leader, false);
                return;
            }
        };
        let term_key = self.term_key();
        let term_range = match self.etcd.kv_range(&term_key) {
            Ok(r) => r,
            Err(e) => {
                self.abort_acquire("acquire_term_read_failed", &e, lease_id);
                return;
            }
        };
        let (observed_term, term_compare) = match self.parse_term_for_acquire(&term_range) {
            Ok(v) => v,
            Err(e) => {
                self.abort_acquire("acquire_term_corrupt", &e, lease_id);
                return;
            }
        };
        let last_range = match self.etcd.kv_range(&self.last_leader_key()) {
            Ok(r) => r,
            Err(e) => {
                self.abort_acquire("acquire_last_leader_read_failed", &e, lease_id);
                return;
            }
        };
        let old_last = match range_last_leader(&last_range) {
            Ok(v) => v,
            Err(e) => {
                self.abort_acquire("acquire_last_leader_corrupt", &e, lease_id);
                return;
            }
        };
        let Some(new_term) = observed_term.checked_add(1) else {
            self.abort_acquire("acquire_term_overflow", "term overflow", lease_id);
            return;
        };
        let leader_doc = json!({
            "node_id": self.cfg.node_id,
            "term": new_term,
            "lease_id": lease_id,
        });
        let leader_bytes = match serde_json::to_vec(&leader_doc) {
            Ok(b) => b,
            Err(e) => {
                self.abort_acquire("acquire_encode_failed", &e.to_string(), lease_id);
                return;
            }
        };
        let txn = TxnRequest {
            compare: vec![Compare::create_revision(self.leader_key(), 0), term_compare],
            success: vec![
                TxnOp::Put {
                    key: self.term_key(),
                    value: new_term.to_string().into_bytes(),
                    lease: None,
                },
                TxnOp::Put {
                    key: self.leader_key(),
                    value: leader_bytes.clone(),
                    lease: Some(lease_id),
                },
            ],
            failure: Vec::new(),
        };
        match self.etcd.kv_txn(&txn) {
            Ok(resp) if resp.succeeded => {
                self.on_acquired(new_term, lease_id, old_last, leader_bytes);
            }
            Ok(_) => {
                self.log.info(
                    "acquire_conflict",
                    json!({"role":"standby","term":new_term}),
                );
                self.revoke_best_effort(lease_id, "acquire_conflict");
            }
            Err(e) => {
                self.log.warn(
                    "acquire_ambiguous",
                    json!({"role":"standby","term":observed_term.max(1),"error":truncate_err(&e)}),
                );
                // Best-effort linearizable readback while the txn result is
                // ambiguous; never infer leadership from it, always revoke and
                // remain standby.
                let leader_readback = match self.etcd.kv_range(&self.leader_key()) {
                    Ok(r) => match range_leader(&r) {
                        Ok(Some(doc)) => format!("leader={} term={}", doc.node_id, doc.term),
                        Ok(None) => "leader=none".to_string(),
                        Err(err) => format!("leader_corrupt={err}"),
                    },
                    Err(err) => format!("leader_readback_failed={err}"),
                };
                let term_readback = match self.etcd.kv_range(&self.term_key()) {
                    Ok(r) => match range_term(&r) {
                        Ok(v) => format!("term_key={v}"),
                        Err(err) => format!("term_key_corrupt={err}"),
                    },
                    Err(err) => format!("term_readback_failed={err}"),
                };
                let readback = format!("{leader_readback} {term_readback}");
                self.log.warn(
                    "acquire_ambiguous_readback",
                    json!({"role":"standby","term":observed_term.max(1),"readback":truncate_err(&readback)}),
                );
                let term = self.observed_term.max(1);
                let epoch = self.epoch.max(term).max(1);
                let leader = self
                    .known_leader
                    .clone()
                    .unwrap_or_else(|| self.cfg.node_id.clone());
                let _ = self.write_standby_state(term, epoch, &leader, true);
                self.revoke_best_effort(lease_id, "acquire_ambiguous");
            }
        }
    }

    fn verify_leader_and_term(&mut self, term: u64, lease_id: i64) -> Result<bool, String> {
        let term_range = self.etcd.kv_range(&self.term_key())?;
        let observed = range_term(&term_range)?;
        if observed != term {
            return Ok(false);
        }
        let leader_range = self.etcd.kv_range(&self.leader_key())?;
        let Some(doc) = range_leader(&leader_range)? else {
            return Ok(false);
        };
        if doc.node_id != self.cfg.node_id || doc.term != term {
            return Ok(false);
        }
        if let Some(id) = doc.lease_id {
            if id != lease_id {
                return Ok(false);
            }
        } else {
            return Ok(false);
        }
        Ok(true)
    }

    /// Record the newly acquired candidate as `last_leader` only after the
    /// previous leader has been confirmed fenced (or was self/none) and the
    /// lease/leader/term keys are still verified as ours. Keeping the old
    /// last_leader untouched until this point means a failed fence (including
    /// one where the acquisition lease expired during fencing and restore
    /// would fail) can never overwrite the real old leader with self and make
    /// a later retry skip the external fence.
    fn record_last_leader(
        &mut self,
        new_term: u64,
        lease_id: i64,
        old_last: &Option<LastLeader>,
        leader_bytes: &[u8],
    ) -> bool {
        let last_doc = json!({
            "node_id": self.cfg.node_id,
            "term": new_term,
        });
        let last_bytes = match serde_json::to_vec(&last_doc) {
            Ok(b) => b,
            Err(e) => {
                self.log.warn(
                    "last_leader_update_failed",
                    json!({"role":"standby","term":new_term,"reason":"encode_failed","error":truncate_err(&e.to_string())}),
                );
                self.fail_acquired(
                    "last_leader_encode_failed",
                    new_term,
                    lease_id,
                    old_last,
                    leader_bytes,
                    false,
                    true,
                );
                return false;
            }
        };
        let txn = TxnRequest {
            compare: vec![
                Compare::value(self.leader_key(), leader_bytes.to_vec()),
                Compare::value(self.term_key(), new_term.to_string().into_bytes()),
            ],
            success: vec![TxnOp::Put {
                key: self.last_leader_key(),
                value: last_bytes,
                lease: None,
            }],
            failure: Vec::new(),
        };
        match self.etcd.kv_txn(&txn) {
            Ok(resp) if resp.succeeded => true,
            Ok(_) => {
                self.log.warn(
                    "last_leader_update_failed",
                    json!({"role":"standby","term":new_term,"reason":"compare_failed"}),
                );
                self.fail_acquired(
                    "last_leader_update_failed",
                    new_term,
                    lease_id,
                    old_last,
                    leader_bytes,
                    false,
                    true,
                );
                false
            }
            Err(e) => {
                self.log.warn(
                    "last_leader_update_failed",
                    json!({"role":"standby","term":new_term,"reason":"etcd_error","error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "last_leader_update_ambiguous",
                    new_term,
                    lease_id,
                    old_last,
                    leader_bytes,
                    false,
                    true,
                );
                false
            }
        }
    }

    fn restore_last_leader(
        &mut self,
        old: &Option<LastLeader>,
        our_leader_bytes: &[u8],
        new_term: u64,
    ) {
        let txn = TxnRequest {
            compare: vec![
                Compare::value(self.leader_key(), our_leader_bytes.to_vec()),
                Compare::value(self.term_key(), new_term.to_string().into_bytes()),
            ],
            success: match old {
                Some(last) => vec![TxnOp::Put {
                    key: self.last_leader_key(),
                    value: encode_last_leader(last),
                    lease: None,
                }],
                None => vec![TxnOp::Delete {
                    key: self.last_leader_key(),
                }],
            },
            failure: Vec::new(),
        };
        match self.etcd.kv_txn(&txn) {
            Ok(resp) => {
                if !resp.succeeded {
                    self.log.warn(
                        "restore_last_leader_failed",
                        json!({"reason":"compare_failed","term":new_term}),
                    );
                }
            }
            Err(e) => {
                self.log.warn(
                    "restore_last_leader_failed",
                    json!({"reason":"etcd_error","term":new_term,"error":truncate_err(&e)}),
                );
            }
        }
    }

    fn fail_acquired(
        &mut self,
        reason: &str,
        new_term: u64,
        lease_id: i64,
        old_last: &Option<LastLeader>,
        our_leader_bytes: &[u8],
        fence_local: bool,
        restore: bool,
    ) {
        self.stop_acquisition_keepalive();
        let term = self.observed_term.max(new_term).max(1);
        self.observed_term = term;
        let epoch = self.epoch.max(new_term).max(term).max(1);
        self.epoch = epoch;
        let leader = old_last
            .as_ref()
            .map(|l| l.node_id.clone())
            .unwrap_or_else(|| self.cfg.node_id.clone());
        self.log.warn(
            "acquire_failed",
            json!({
                "role":"standby",
                "term":term,
                "epoch":epoch,
                "leader":leader,
                "reason":reason,
                "fence_local":fence_local,
            }),
        );
        let _ = self.write_standby_state(term, epoch, &leader, true);
        if restore {
            self.restore_last_leader(old_last, our_leader_bytes, new_term);
        }
        self.fence_local_aux(reason, term, epoch, fence_local);
        self.revoke_best_effort(lease_id, reason);
        self.is_leader = false;
        self.lease_id = None;
        self.leader_term = 0;
        self.leader_epoch = 0;
        self.next_renew = None;
    }

    fn on_acquired(
        &mut self,
        new_term: u64,
        lease_id: i64,
        old_last: Option<LastLeader>,
        leader_bytes: Vec<u8>,
    ) {
        self.observed_term = self.observed_term.max(new_term);
        let old_node = old_last.as_ref().map(|l| l.node_id.clone());
        let old_term = old_last.as_ref().map(|l| l.term).unwrap_or(0);
        let old_is_self = old_node.as_deref() == Some(self.cfg.node_id.as_str());
        let old_is_other = matches!(&old_node, Some(n) if n != &self.cfg.node_id);
        self.log.info(
            "acquired",
            json!({
                "role":"standby",
                "term":new_term,
                "old_leader":old_node,
                "old_term":old_term,
            }),
        );
        self.start_acquisition_keepalive(new_term, lease_id);
        let status0 = match self.aux.status() {
            Ok(s) => s,
            Err(e) => {
                self.log.warn(
                    "aux_status_failed",
                    json!({"phase":"acquire","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "aux_status_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
        };
        if !self.incarnation_matches(&status0) {
            self.fail_acquired(
                "aux_incarnation_mismatch",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                false,
                false,
            );

            return;
        }
        self.update_epoch_from_aux(&status0);
        if status0.role == "primary" && !old_is_self {
            self.log.warn(
                "fail_closed_local_primary",
                json!({"role":"primary","term":new_term,"old_leader":old_node,"epoch":self.epoch}),
            );
            self.fail_acquired(
                "local_primary_old_leader_other",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                true,
                false,
            );

            return;
        }
        if old_is_other {
            let req = FenceRequest {
                cluster_id: self.cfg.cluster_id.clone(),
                old_node_id: old_node.clone().unwrap_or_default(),
                old_term,
                new_term,
                reason: "failover".into(),
            };
            let outcome = self.fence.run(&req);
            self.log.info(
                "fence_old_leader",
                json!({
                    "role":"standby",
                    "term":new_term,
                    "old_leader":old_node,
                    "old_term":old_term,
                    "fence_result":outcome.summary(),
                }),
            );
            if !outcome.confirmed() {
                self.log.warn(
                    "fence_unconfirmed",
                    json!({
                        "role":"standby",
                        "term":new_term,
                        "old_leader":old_node,
                        "old_term":old_term,
                        "fence_result":outcome.summary(),
                    }),
                );
                self.fail_acquired(
                    "fence_unconfirmed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
        } else if old_is_self {
            self.log.info(
                "fencing_old_leader_self",
                json!({"role":"standby","term":new_term}),
            );
        } else {
            self.log.info(
                "no_previous_leader",
                json!({"role":"standby","term":new_term}),
            );
        }
        match self.etcd.lease_keepalive(lease_id) {
            Ok(ttl) if ttl > 0 => {}
            Ok(_) => {
                self.fail_acquired(
                    "lease_expired_before_promote",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
            Err(e) => {
                self.log.warn(
                    "lease_keepalive_failed",
                    json!({"phase":"acquire","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "lease_lost_before_promote",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
        }
        match self.verify_leader_and_term(new_term, lease_id) {
            Ok(true) => {}
            Ok(false) => {
                self.fail_acquired(
                    "leader_key_not_owned",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
            Err(e) => {
                self.log.warn(
                    "leader_verify_failed",
                    json!({"phase":"acquire","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "leader_verify_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
        }
        let status1 = match self.aux.status() {
            Ok(s) => s,
            Err(e) => {
                self.log.warn(
                    "aux_status_failed",
                    json!({"phase":"before_unfence","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "aux_status_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    false,
                    false,
                );

                return;
            }
        };
        if !self.incarnation_matches(&status1) {
            self.fail_acquired(
                "aux_incarnation_mismatch",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                false,
                false,
            );

            return;
        }
        self.update_epoch_from_aux(&status1);
        if status1.role == "primary" && !old_is_self {
            self.fail_acquired(
                "local_primary_old_leader_other",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                true,
                false,
            );

            return;
        }
        if !self.record_last_leader(new_term, lease_id, &old_last, &leader_bytes) {
            return;
        }
        let epoch = self.epoch.max(new_term).max(status1.epoch).max(1);
        self.epoch = epoch;
        if let Err(e) = self.write_primary_state(new_term, epoch, self.cfg.ttl_ms()) {
            self.log.error(
                "acquire_failed",
                json!({"role":"standby","term":new_term,"epoch":epoch,"reason":"lease_state_write_failed","error":truncate_err(&e)}),
            );
            self.fail_acquired(
                "lease_state_write_failed",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                false,
                true,
            );
            return;
        }
        match self.aux.fence(false, epoch, &self.cfg.aux.incarnation, "") {
            Ok(res) if !res.fenced => {}
            Ok(_) => {
                self.fail_acquired(
                    "aux_unfence_mismatch",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
            Err(e) => {
                self.log.warn(
                    "aux_unfence_failed",
                    json!({"term":new_term,"epoch":epoch,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "aux_unfence_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        }
        let status2 = match self.aux.status() {
            Ok(s) => s,
            Err(e) => {
                self.log.warn(
                    "aux_status_failed",
                    json!({"phase":"after_unfence","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "aux_status_after_unfence_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        };
        if !self.incarnation_matches(&status2) {
            self.fail_acquired(
                "aux_incarnation_mismatch",
                new_term,
                lease_id,
                &old_last,
                &leader_bytes,
                true,
                true,
            );
            return;
        }
        self.update_epoch_from_aux(&status2);
        let epoch_now = self
            .epoch
            .max(epoch)
            .max(status2.epoch)
            .max(new_term)
            .max(1);
        self.epoch = epoch_now;
        if status2.role == "primary" {
            if status2.fenced {
                self.fail_acquired(
                    "aux_still_fenced",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        } else {
            let wait_seconds = self.cfg.fencing_timeout_seconds.clamp(1, 600);
            match self
                .aux
                .promote(epoch_now, &self.cfg.aux.incarnation, new_term, wait_seconds)
            {
                Ok(res) if res.promoted => {}
                Ok(_) => {
                    self.fail_acquired(
                        "promote_not_confirmed",
                        new_term,
                        lease_id,
                        &old_last,
                        &leader_bytes,
                        true,
                        true,
                    );
                    return;
                }
                Err(e) => {
                    self.log.warn(
                        "aux_promote_failed",
                        json!({"term":new_term,"epoch":epoch_now,"error":truncate_err(&e)}),
                    );
                    self.fail_acquired(
                        "aux_promote_failed",
                        new_term,
                        lease_id,
                        &old_last,
                        &leader_bytes,
                        true,
                        true,
                    );
                    return;
                }
            }
            let deadline = Instant::now() + Duration::from_secs(wait_seconds);
            loop {
                let last_detail = match self.aux.status() {
                    Ok(s) => {
                        if !self.incarnation_matches(&s) {
                            self.fail_acquired(
                                "aux_incarnation_mismatch",
                                new_term,
                                lease_id,
                                &old_last,
                                &leader_bytes,
                                true,
                                true,
                            );
                            return;
                        }
                        self.update_epoch_from_aux(&s);
                        if s.role == "primary" && !s.fenced {
                            break;
                        }
                        format!("role={} fenced={}", s.role, s.fenced)
                    }
                    Err(e) => e,
                };
                if Instant::now() >= deadline {
                    self.log.warn(
                        "promotion_timeout",
                        json!({"term":new_term,"epoch":epoch_now,"detail":truncate_err(&last_detail)}),
                    );
                    self.fail_acquired(
                        "promotion_timeout",
                        new_term,
                        lease_id,
                        &old_last,
                        &leader_bytes,
                        true,
                        true,
                    );
                    return;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        self.stop_acquisition_keepalive();
        let final_ttl_secs = match self.etcd.lease_keepalive(lease_id) {
            Ok(ttl) if ttl > 0 => ttl,
            Ok(_) => {
                self.fail_acquired(
                    "lease_expired_before_leader_ready",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
            Err(e) => {
                self.log.warn(
                    "lease_keepalive_failed",
                    json!({"phase":"before_leader_ready","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "lease_lost_before_leader_ready",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        };
        match self.verify_leader_and_term(new_term, lease_id) {
            Ok(true) => {}
            Ok(false) => {
                self.fail_acquired(
                    "leader_key_lost_before_leader_ready",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
            Err(e) => {
                self.log.warn(
                    "leader_verify_failed",
                    json!({"phase":"before_leader_ready","term":new_term,"error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "leader_verify_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        }
        let final_epoch = self.epoch.max(epoch_now).max(new_term).max(1);
        self.epoch = final_epoch;
        let remaining = u64::try_from(final_ttl_secs)
            .ok()
            .and_then(|s| s.checked_mul(1000))
            .unwrap_or(self.cfg.ttl_ms())
            .min(self.cfg.ttl_ms())
            .max(1);
        match self.write_primary_state(new_term, final_epoch, remaining) {
            Ok(_) => {}
            Err(e) => {
                self.log.error(
                    "acquire_failed",
                    json!({"role":"standby","term":new_term,"epoch":final_epoch,"reason":"lease_state_write_failed","error":truncate_err(&e)}),
                );
                self.fail_acquired(
                    "lease_state_write_failed",
                    new_term,
                    lease_id,
                    &old_last,
                    &leader_bytes,
                    true,
                    true,
                );
                return;
            }
        }
        self.is_leader = true;
        self.lease_id = Some(lease_id);
        self.leader_term = new_term;
        self.leader_epoch = final_epoch;
        self.next_renew = Some(Instant::now() + Duration::from_millis(self.cfg.renew_interval_ms));
        self.known_leader = Some(self.cfg.node_id.clone());
        self.log.info(
            "leader_ready",
            json!({
                "role":"primary",
                "term":new_term,
                "epoch":final_epoch,
                "leader":self.cfg.node_id,
                "lease_ttl_ms":self.cfg.ttl_ms(),
            }),
        );
    }

    fn lose_leadership(&mut self, reason: &str) {
        let term = self.leader_term.max(self.observed_term).max(1);
        let epoch = self.epoch.max(self.leader_epoch).max(term).max(1);
        self.epoch = epoch;
        self.log.warn(
            "leadership_lost",
            json!({
                "role":"standby",
                "term":term,
                "epoch":epoch,
                "leader":self.cfg.node_id,
                "reason":reason,
            }),
        );
        let node_id = self.cfg.node_id.clone();
        let _ = self.write_standby_state(term, epoch, &node_id, true);
        self.fence_local_aux(reason, term, epoch, true);
        if let Some(lease_id) = self.lease_id.take() {
            self.revoke_best_effort(lease_id, reason);
        }
        self.is_leader = false;
        self.leader_term = 0;
        self.leader_epoch = 0;
        self.next_renew = None;
        self.known_leader = None;
    }

    fn leader_iteration(&mut self) {
        let now = Instant::now();
        if let Some(next) = self.next_renew {
            if now < next {
                return;
            }
        }
        let Some(lease_id) = self.lease_id else {
            self.lose_leadership("missing_lease_id");
            return;
        };
        let term = self.leader_term;
        let ttl_secs = match self.etcd.lease_keepalive(lease_id) {
            Ok(t) => t,
            Err(e) => {
                self.log.warn(
                    "keepalive_failed",
                    json!({"role":"primary","term":term,"leader":self.cfg.node_id,"error":truncate_err(&e)}),
                );
                self.lose_leadership("keepalive_failed");
                return;
            }
        };
        if ttl_secs <= 0 {
            self.lose_leadership("lease_expired");
            return;
        }
        match self.verify_leader_and_term(term, lease_id) {
            Ok(true) => {}
            Ok(false) => {
                self.log.warn(
                    "leader_key_lost",
                    json!({"role":"primary","term":term,"leader":self.cfg.node_id}),
                );
                self.lose_leadership("leader_key_lost_or_term_changed");
                return;
            }
            Err(e) => {
                self.log.warn(
                    "leader_verify_failed",
                    json!({"role":"primary","term":term,"leader":self.cfg.node_id,"error":truncate_err(&e)}),
                );
                self.lose_leadership("leader_verify_failed");
                return;
            }
        }
        let status = match self.aux.status() {
            Ok(s) => s,
            Err(e) => {
                self.log.warn(
                    "aux_status_failed",
                    json!({"role":"primary","term":term,"leader":self.cfg.node_id,"error":truncate_err(&e)}),
                );
                self.lose_leadership("aux_status_failed");
                return;
            }
        };
        if !self.incarnation_matches(&status) {
            self.lose_leadership("aux_incarnation_mismatch");
            return;
        }
        self.update_epoch_from_aux(&status);
        if status.role != "primary" || status.fenced {
            self.log.warn(
                "local_role_not_primary",
                json!({"role":status.role,"term":term,"leader":self.cfg.node_id,"fenced":status.fenced}),
            );
            self.lose_leadership("local_not_primary_unfenced");
            return;
        }
        let ttl_ms = u64::try_from(ttl_secs)
            .ok()
            .and_then(|s| s.checked_mul(1000))
            .unwrap_or(self.cfg.ttl_ms())
            .min(self.cfg.ttl_ms())
            .max(1);
        let epoch = self
            .epoch
            .max(self.leader_epoch)
            .max(term)
            .max(status.epoch)
            .max(1);
        self.epoch = epoch;
        self.leader_epoch = epoch;
        match self.write_primary_state(term, epoch, ttl_ms) {
            Ok(state) => {
                self.next_renew =
                    Some(Instant::now() + Duration::from_millis(self.cfg.renew_interval_ms));
                self.log.info(
                    "renewed",
                    json!({
                        "role":"primary",
                        "term":term,
                        "epoch":epoch,
                        "leader":self.cfg.node_id,
                        "lease_ttl_ms":state.lease_ttl_ms,
                        "lease_remaining_ms":state.lease_remaining_ms,
                        "renew_seq":state.renew_seq,
                    }),
                );
            }
            Err(e) => {
                self.log.error(
                    "lease_state_write_failed",
                    json!({"role":"primary","term":term,"leader":self.cfg.node_id,"error":truncate_err(&e)}),
                );
                self.lose_leadership("lease_state_write_failed");
            }
        }
    }

    /// One loop iteration for tests / `--once`.
    pub fn run_iterations(
        &mut self,
        max_iterations: Option<u64>,
        stop: &dyn Fn() -> bool,
    ) -> Result<(), String> {
        self.startup()?;
        let mut iterations = 0u64;
        while !stop() {
            self.step();
            iterations = iterations.saturating_add(1);
            if let Some(limit) = max_iterations {
                if iterations >= limit {
                    break;
                }
            }
            let until = Instant::now() + Duration::from_millis(self.cfg.poll_interval_ms.max(10));
            while Instant::now() < until {
                if stop() {
                    break;
                }
                let left = until.saturating_duration_since(Instant::now());
                std::thread::sleep(left.min(Duration::from_millis(25)));
            }
        }
        let reason = if stop() { "signal" } else { "iteration_limit" };
        self.shutdown(reason);
        Ok(())
    }

    pub fn run(&mut self, stop: &dyn Fn() -> bool) -> Result<(), String> {
        self.run_iterations(None, stop)
    }

    pub fn shutdown(&mut self, reason: &str) {
        if self.stopped {
            return;
        }
        self.stop_acquisition_keepalive();
        self.stopped = true;
        let term = self.leader_term.max(self.observed_term).max(1);
        let epoch = self.epoch.max(self.leader_epoch).max(term).max(1);
        self.log.info(
            "shutdown_begin",
            json!({
                "role": if self.is_leader { "primary" } else { "standby" },
                "term":term,
                "epoch":epoch,
                "leader":self.known_leader.clone().unwrap_or_else(|| self.cfg.node_id.clone()),
                "reason":reason,
            }),
        );
        let node_id = self.cfg.node_id.clone();
        if self.is_leader {
            if let Some(lease_id) = self.lease_id.take() {
                self.revoke_best_effort(lease_id, "shutdown");
            }
            self.fence_local_aux("shutdown", term, epoch, true);
            let _ = self.write_standby_state(term, epoch, &node_id, true);
        } else {
            self.fence_local_aux("shutdown", term, epoch, false);
            let _ = self.write_standby_state(term, epoch, &node_id, true);
        }
        self.is_leader = false;
        self.leader_term = 0;
        self.leader_epoch = 0;
        self.next_renew = None;
        self.watchdog.stopping();
        self.log.info(
            "shutdown_complete",
            json!({"role":"standby","term":term,"epoch":epoch,"leader":self.cfg.node_id,"reason":reason}),
        );
    }
}

// Re-export for tests/consumers that inspect fence outcomes.
pub fn fence_outcome_confirmed(outcome: &FenceOutcome) -> bool {
    outcome.confirmed()
}
