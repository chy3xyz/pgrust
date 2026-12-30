mod common;

use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use common::*;
use serde_json::Value;

use pgrust_ha_supervisor::engine::Engine;
use pgrust_ha_supervisor::etcd::EtcdClient;
use pgrust_ha_supervisor::fence::FenceOutcome;
use pgrust_ha_supervisor::lease::{parse_lease_state, LeaseRole, LeaseState};
use pgrust_ha_supervisor::log::Logger;
use pgrust_ha_supervisor::watchdog::Watchdog;

struct Node {
    _dir: TempDir,
    lease_path: std::path::PathBuf,
    engine: Engine,
    aux: MockAux,
    fence: MockFence,
    logs: Arc<Mutex<Vec<u8>>>,
}

impl Node {
    fn new(
        pki: &Pki,
        fake: &FakeEtcd,
        node_id: &str,
        renew_ms: u64,
        fencing_timeout_s: u64,
        aux: MockAux,
        fence: MockFence,
    ) -> Self {
        Self::new_with_lease_ttl(
            pki,
            fake,
            node_id,
            renew_ms,
            10,
            fencing_timeout_s,
            aux,
            fence,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn new_with_lease_ttl(
        pki: &Pki,
        fake: &FakeEtcd,
        node_id: &str,
        renew_ms: u64,
        lease_ttl_seconds: u64,
        fencing_timeout_s: u64,
        aux: MockAux,
        fence: MockFence,
    ) -> Self {
        let dir = TempDir::new(node_id);
        let mut cfg = make_config(dir.path(), node_id, &fake.url(), pki);
        cfg.renew_interval_ms = renew_ms;
        cfg.lease_ttl_seconds = lease_ttl_seconds;
        cfg.poll_interval_ms = 10;
        cfg.fencing_timeout_seconds = fencing_timeout_s;
        cfg.lease_state_file = dir
            .file("pgrust-ha-lease.state")
            .to_string_lossy()
            .into_owned();
        let etcd = EtcdClient::new(&[fake.url()], "", "", "", true, 3000, None).unwrap();
        let (logger, logs) = Logger::capture(&cfg.cluster_id, &cfg.node_id);
        let engine = Engine::with_clients(
            &cfg,
            etcd,
            Box::new(aux.clone()),
            Box::new(fence.clone()),
            logger,
            Watchdog::disabled(),
        )
        .unwrap();
        Node {
            lease_path: std::path::PathBuf::from(&cfg.lease_state_file),
            _dir: dir,
            engine,
            aux,
            fence,
            logs,
        }
    }

    fn state(&self) -> LeaseState {
        let text = std::fs::read_to_string(&self.lease_path).unwrap();
        parse_lease_state(&text).unwrap()
    }

    fn log_text(&self) -> String {
        let guard = self.logs.lock().unwrap();
        String::from_utf8_lossy(&guard).into_owned()
    }

    fn log_events(&self) -> Vec<Value> {
        self.log_text()
            .lines()
            .map(|line| serde_json::from_str::<Value>(line).unwrap())
            .collect()
    }
}

fn fresh_fake() -> FakeEtcd {
    FakeEtcd::start(None)
}

#[test]
fn acquire_promote_renews_state_and_structured_logs() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-acquire");
    let pki = gen_pki(&dir.file("pki"));
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );

    node.engine.startup().unwrap();
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.term, 1);
    assert_eq!(st.lease_remaining_ms, 0);

    node.engine.step();
    assert!(node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Primary);
    assert_eq!(st.term, 1);
    assert!(st.epoch >= 1);
    assert_eq!(st.leader, "node-a");
    assert!(st.lease_remaining_ms > 0 && st.lease_remaining_ms <= st.lease_ttl_ms);
    assert_eq!(st.lease_ttl_ms, 10_000);

    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"1");
    let leader: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/leader").unwrap()).unwrap();
    assert_eq!(leader["node_id"], "node-a");
    assert_eq!(leader["term"].as_u64(), Some(1));
    assert!(leader["lease_id"].as_i64().unwrap() > 0);
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "node-a");
    assert_eq!(last["term"].as_u64(), Some(1));
    assert!(node.fence.requests().is_empty());

    let promotes = node.aux.promote_calls();
    assert_eq!(promotes.len(), 1);
    match &promotes[0] {
        AuxCall::Promote {
            epoch,
            incarnation,
            expected_term,
            wait_seconds,
        } => {
            assert!(*epoch >= 1);
            assert_eq!(incarnation, "1");
            assert_eq!(*expected_term, 1);
            assert_eq!(*wait_seconds, 1);
        }
        _ => unreachable!(),
    }
    let fences = node.aux.fence_calls();
    assert!(fences
        .iter()
        .any(|c| matches!(c, AuxCall::Fence { fenced: false, .. })));

    // Next renewal writes a new renew_seq and picks up a higher aux epoch.
    node.aux.set_epoch(5);
    thread::sleep(Duration::from_millis(35));
    let seq_before = node.state().renew_seq;
    node.engine.step();
    let st2 = node.state();
    assert!(st2.renew_seq > seq_before);
    assert_eq!(st2.term, 1);
    assert_eq!(st2.epoch, 5);
    assert!(fake.count_requests("/v3/lease/keepalive") >= 2);

    let events = node.log_events();
    assert!(events
        .iter()
        .all(|e| e.get("action").is_some() && e.get("ts_unix_ms").is_some()));
    assert!(events.iter().any(|e| e["action"] == "leader_ready"));
    assert!(events
        .iter()
        .any(|e| e["action"] == "renewed" && e["term"] == 1 && e["role"] == "primary"));
}

#[test]
fn election_cas_conflict_and_term_monotonic_across_lease_expiry() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-election");
    let pki = gen_pki(&dir.file("pki"));

    // CAS conflict: leader key appears between the range read and txn.
    {
        let mut node = Node::new(
            &pki,
            &fake,
            "conflict-node",
            30,
            1,
            MockAux::new(),
            MockFence::confirmed(),
        );
        fake.set_behavior(|b| {
            b.inject_conflict_before_txn = Some((
                b"/pgrust/test-cluster/ha/leader".to_vec(),
                br#"{"node_id":"other","term":1,"lease_id":"55"}"#.to_vec(),
            ));
        });
        node.engine.startup().unwrap();
        node.engine.step();
        assert!(!node.engine.is_leader());
        assert_eq!(node.state().role, LeaseRole::Standby);
        assert!(node.aux.promote_calls().is_empty());
        assert!(node.aux.fence_calls().is_empty());
        assert!(fake.key("/pgrust/test-cluster/ha/term").is_none());
        let logs = node.log_text();
        assert!(logs.contains("acquire_conflict"), "{logs}");
        fake.delete_key("/pgrust/test-cluster/ha/leader");
        // Restore fake lease state for the next part.
        fake.expire_all_leases();
    }

    let mut node_a = Node::new(
        &pki,
        &fake,
        "node-a",
        30,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    let mut node_b = Node::new(
        &pki,
        &fake,
        "node-b",
        30,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    node_a.engine.startup().unwrap();
    node_a.engine.step();
    assert!(node_a.engine.is_leader());
    assert_eq!(node_a.state().term, 1);

    // B follows A's term and does not promote or fence.
    node_b.engine.startup().unwrap();
    node_b.engine.step();
    assert!(!node_b.engine.is_leader());
    assert_eq!(node_b.state().role, LeaseRole::Standby);
    assert_eq!(node_b.state().term, 1);
    assert_eq!(node_b.state().lease_remaining_ms, 0);
    assert!(node_b.aux.promote_calls().is_empty());
    assert!(node_b.aux.fence_calls().is_empty());

    // Leader lease expires; B re-acquires with term+1 and fences old leader A.
    fake.expire_all_leases();
    node_b.engine.step();
    assert!(node_b.engine.is_leader());
    assert_eq!(node_b.state().role, LeaseRole::Primary);
    assert_eq!(node_b.state().term, 2);
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"2");
    let fence_reqs = node_b.fence.requests();
    assert_eq!(fence_reqs.len(), 1);
    assert_eq!(fence_reqs[0].old_node_id, "node-a");
    assert_eq!(fence_reqs[0].old_term, 1);
    assert_eq!(fence_reqs[0].new_term, 2);
    assert_eq!(fence_reqs[0].cluster_id, "test-cluster");
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "node-b");
    assert_eq!(last["term"].as_u64(), Some(2));

    // A's keepalive fails after expiry; it fences local pgrust and steps down.
    thread::sleep(Duration::from_millis(45));
    node_a.engine.step();
    assert!(!node_a.engine.is_leader());
    assert_eq!(node_a.state().role, LeaseRole::Standby);
    assert_eq!(node_a.state().lease_remaining_ms, 0);
    assert!(node_a.aux.fence_calls().iter().any(
        |c| matches!(c, AuxCall::Fence { fenced: true, reason, .. } if reason == "keepalive_failed")
    ));
    // Next follower iteration observes term 2 and writes it to its standby state.
    node_a.engine.step();
    let state_a = node_a.state();
    assert_eq!(state_a.role, LeaseRole::Standby);
    assert_eq!(state_a.term, 2);
    assert_eq!(state_a.epoch, 2);
    assert!(node_b.engine.is_leader());
    assert_eq!(node_b.state().term, 2);
}

#[test]
fn keepalive_failure_and_lost_leader_key_fence_local() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-keepalive");
    let pki = gen_pki(&dir.file("pki"));
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(node.engine.is_leader());
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_some());
    let lease_id = fake.key_lease("/pgrust/test-cluster/ha/leader").unwrap();

    // Leader key disappears while the lease is still alive.
    fake.delete_key("/pgrust/test-cluster/ha/leader");
    thread::sleep(Duration::from_millis(35));
    node.engine.step();
    assert!(!node.engine.is_leader());
    assert_eq!(node.state().role, LeaseRole::Standby);
    assert!(node
        .aux
        .fence_calls()
        .iter()
        .any(|c| matches!(c, AuxCall::Fence { fenced: true, epoch, .. } if *epoch >= 1)));
    assert!(fake.requests().iter().any(|r| r.path == "/v3/lease/revoke"));
    assert!(fake.with_state(|s| !s.leases.contains_key(&lease_id)));

    // Keepalive HTTP failure also fences local, writes standby, revokes.
    let mut node2 = Node::new(
        &pki,
        &fake,
        "node-b",
        20,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    node2.engine.startup().unwrap();
    node2.engine.step();
    assert!(node2.engine.is_leader());
    fake.set_behavior(|b| b.fail_keepalive_http500 = true);
    thread::sleep(Duration::from_millis(35));
    node2.engine.step();
    assert!(!node2.engine.is_leader());
    assert_eq!(node2.state().role, LeaseRole::Standby);
    assert_eq!(node2.state().lease_remaining_ms, 0);
    let logs = node2.log_text();
    assert!(logs.contains("keepalive_failed"), "{logs}");
    assert!(logs.contains("leadership_lost"), "{logs}");
    assert!(logs.contains("fence_local"), "{logs}");
}

#[test]
fn ambiguous_txn_fails_closed_and_next_acquire_uses_higher_term() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-ambiguous");
    let pki = gen_pki(&dir.file("pki"));
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    fake.set_behavior(|b| b.ambiguous_txn_apply_then_500 = true);
    node.engine.startup().unwrap();
    node.engine.step();
    // txn was applied server-side but response was ambiguous: no promote, no
    // leadership assumption, lease revoked, standby invalid state.
    assert!(!node.engine.is_leader());
    assert_eq!(node.state().role, LeaseRole::Standby);
    assert_eq!(node.state().lease_remaining_ms, 0);
    assert!(node.aux.promote_calls().is_empty());
    assert!(fake.count_requests("/v3/lease/revoke") >= 1);
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"1");
    let logs = node.log_text();
    assert!(logs.contains("acquire_ambiguous"), "{logs}");
    assert!(logs.contains("acquire_ambiguous_readback"), "{logs}");

    // Next iteration observes persisted term 1 (no reuse/lowering) and acquires term 2.
    node.engine.step();
    assert!(node.engine.is_leader());
    assert_eq!(node.state().term, 2);
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"2");
    let promotes = node.aux.promote_calls();
    assert_eq!(promotes.len(), 1);
    // old last_leader was self from the ambiguous txn: no external fence needed.
    assert!(node.fence.requests().is_empty());
    match &promotes[0] {
        AuxCall::Promote { expected_term, .. } => assert_eq!(*expected_term, 2),
        _ => unreachable!(),
    }
}

#[test]
fn fence_unconfirmed_restores_last_leader_and_never_promotes() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-fence-unconfirmed");
    let pki = gen_pki(&dir.file("pki"));
    let fence = MockFence::outcome(FenceOutcome::NonZero(7));
    let mut node = Node::new(&pki, &fake, "node-a", 20, 1, MockAux::new(), fence);
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert_eq!(st.term, 2);
    assert!(node.aux.promote_calls().is_empty());
    assert!(node.aux.fence_calls().is_empty());
    let reqs = node.fence.requests();
    assert_eq!(reqs.len(), 1);
    assert_eq!(reqs[0].old_node_id, "old-node");
    assert_eq!(reqs[0].old_term, 1);
    assert_eq!(reqs[0].new_term, 2);
    assert_eq!(reqs[0].reason, "failover");
    // last_leader restored to old leader for retry; leader key released.
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "old-node");
    assert_eq!(last["term"].as_u64(), Some(1));
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"2");
    let logs = node.log_text();
    assert!(logs.contains("fence_unconfirmed"), "{logs}");
    assert!(logs.contains("unconfirmed:exit_code=7"), "{logs}");
    assert!(!logs.contains("leader_ready"), "{logs}");

    // Missing fencing command is also FENCE_UNCONFIRMED.
    let fake2 = fresh_fake();
    fake2.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake2.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let mut node2 = Node::new(
        &pki,
        &fake2,
        "node-a",
        20,
        1,
        MockAux::new(),
        MockFence::outcome(FenceOutcome::NotConfigured),
    );
    node2.engine.startup().unwrap();
    node2.engine.step();
    assert!(!node2.engine.is_leader());
    assert!(node2.aux.promote_calls().is_empty());
    assert!(node2.log_text().contains("unconfirmed:no_fencing_command"));
    assert!(fake2.key("/pgrust/test-cluster/ha/leader").is_none());
}

#[test]
fn local_primary_with_other_old_leader_fails_closed_and_fences_local() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-local-primary");
    let pki = gen_pki(&dir.file("pki"));
    let aux = MockAux::new();
    aux.set_primary("primary", false);
    let mut node = Node::new(&pki, &fake, "node-a", 20, 1, aux, MockFence::confirmed());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    assert_eq!(node.state().role, LeaseRole::Standby);
    assert_eq!(node.state().lease_remaining_ms, 0);
    assert!(node.aux.promote_calls().is_empty());
    assert!(
        node.fence.requests().is_empty(),
        "must fail closed before exterior fence"
    );
    let fence_calls = node.aux.fence_calls();
    assert!(fence_calls.iter().any(|c| matches!(
        c,
        AuxCall::Fence { fenced: true, reason, .. } if reason == "local_primary_old_leader_other"
    )));
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "old-node");
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
}

#[test]
fn old_leader_self_with_local_primary_writes_lease_unfences_without_external_fence() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"node-a","term":1}"#,
    );
    let dir = TempDir::new("pki-old-self");
    let pki = gen_pki(&dir.file("pki"));
    let aux = MockAux::new();
    aux.set_primary("primary", true);
    let mut node = Node::new(&pki, &fake, "node-a", 20, 1, aux, MockFence::confirmed());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Primary);
    assert_eq!(st.term, 2);
    assert_eq!(st.leader, "node-a");
    assert!(st.lease_remaining_ms > 0);
    assert!(node.fence.requests().is_empty());
    assert!(node.aux.promote_calls().is_empty());
    let fences = node.aux.fence_calls();
    assert_eq!(fences.len(), 1);
    assert!(
        matches!(&fences[0], AuxCall::Fence { fenced: false, epoch, incarnation, .. } if *epoch >= 2 && incarnation == "1")
    );
    assert!(!node.aux.handle().lock().unwrap().fenced);
}

#[test]
fn promotion_failure_and_timeout_fence_local_release_lease_and_standby() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-promote-fail");
    let pki = gen_pki(&dir.file("pki"));
    let aux = MockAux::new();
    aux.handle().lock().unwrap().fail_promote = true;
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        aux.clone(),
        MockFence::confirmed(),
    );
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    assert_eq!(node.state().role, LeaseRole::Standby);
    assert_eq!(node.state().lease_remaining_ms, 0);
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert!(fake.key("/pgrust/test-cluster/ha/last_leader").is_none());
    assert!(fake.with_state(|s| s.leases.is_empty()));
    let fence_calls = node.aux.fence_calls();
    assert!(fence_calls.iter().any(|c| matches!(
        c,
        AuxCall::Fence { fenced: true, reason, .. } if reason == "aux_promote_failed"
    )));
    assert!(!node.log_text().contains("leader_ready"));

    // Promote succeeds response but status never becomes primary -> timeout.
    let fake2 = fresh_fake();
    let aux2 = MockAux::new();
    aux2.handle().lock().unwrap().promote_no_effect = true;
    let mut node2 = Node::new(
        &pki,
        &fake2,
        "node-b",
        20,
        1,
        aux2.clone(),
        MockFence::confirmed(),
    );
    node2.engine.startup().unwrap();
    node2.engine.step();
    assert!(!node2.engine.is_leader());
    assert_eq!(node2.state().role, LeaseRole::Standby);
    assert_eq!(node2.state().lease_remaining_ms, 0);
    assert!(fake2.key("/pgrust/test-cluster/ha/leader").is_none());
    let logs = node2.log_text();
    assert!(logs.contains("promotion_timeout"), "{logs}");
    assert!(aux2
        .fence_calls()
        .iter()
        .any(|c| matches!(c, AuxCall::Fence { fenced: true, reason, .. } if reason == "promotion_timeout")));
}

#[test]
fn follower_observes_new_term_fences_stale_primary_and_fail_closed_on_etcd_error() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"2");
    fake.seed_key(
        "/pgrust/test-cluster/ha/leader",
        br#"{"node_id":"node-b","term":2,"lease_id":"0"}"#,
    );
    let dir = TempDir::new("pki-follower");
    let pki = gen_pki(&dir.file("pki"));
    let aux = MockAux::new();
    aux.set_primary("primary", false);
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        aux.clone(),
        MockFence::confirmed(),
    );
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.term, 2);
    assert_eq!(st.epoch, 2);
    assert_eq!(st.lease_remaining_ms, 0);
    assert!(node.aux.promote_calls().is_empty());
    let fence_calls = node.aux.fence_calls();
    assert_eq!(fence_calls.len(), 1);
    assert!(
        matches!(&fence_calls[0], AuxCall::Fence { fenced: true, epoch, reason, .. } if *epoch >= 2 && reason == "standby_watch")
    );

    // Once already fenced, another poll does not fence repeatedly.
    node.engine.step();
    assert_eq!(node.aux.fence_calls().len(), 1);

    // etcd unavailable: fail closed writes standby and fences local primary.
    let fake2 = fresh_fake();
    let aux2 = MockAux::new();
    aux2.set_primary("primary", false);
    let mut node2 = Node::new(
        &pki,
        &fake2,
        "node-c",
        20,
        1,
        aux2.clone(),
        MockFence::confirmed(),
    );
    node2.engine.startup().unwrap();
    fake2.set_behavior(|b| b.fail_all_http500 = true);
    node2.engine.step();
    assert!(!node2.engine.is_leader());
    assert_eq!(node2.state().role, LeaseRole::Standby);
    assert!(node2.state().lease_remaining_ms == 0);
    assert!(node2.log_text().contains("etcd_unavailable"));
    assert!(aux2.fence_calls().iter().any(
        |c| matches!(c, AuxCall::Fence { fenced: true, reason, .. } if reason == "etcd_unavailable")
    ));
}

#[test]
fn shutdown_revokes_fences_writes_standby_and_is_idempotent() {
    let fake = fresh_fake();
    let dir = TempDir::new("pki-shutdown");
    let pki = gen_pki(&dir.file("pki"));
    let mut node = Node::new(
        &pki,
        &fake,
        "node-a",
        20,
        1,
        MockAux::new(),
        MockFence::confirmed(),
    );
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(node.engine.is_leader());
    let revokes_before = fake.count_requests("/v3/lease/revoke");
    node.engine.shutdown("signal");
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert!(fake.count_requests("/v3/lease/revoke") > revokes_before);
    assert!(node
        .aux
        .fence_calls()
        .iter()
        .any(|c| matches!(c, AuxCall::Fence { fenced: true, reason, .. } if reason == "shutdown")));
    let events_before = node.log_events().len();
    let fence_calls_before = node.aux.calls().len();
    node.engine.shutdown("signal");
    assert_eq!(node.aux.calls().len(), fence_calls_before);
    assert_eq!(node.log_events().len(), events_before);
}

#[test]
fn fencing_keeps_candidate_lease_alive_without_publishing_primary() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-fence-keepalive");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let hook_state = state.clone();
    let lease_path: Arc<Mutex<Option<std::path::PathBuf>>> = Arc::new(Mutex::new(None));
    let hook_lease = lease_path.clone();
    let aux = MockAux::new();
    let hook_aux = aux.clone();
    let fence = MockFence::confirmed().with_hook(move || {
        std::thread::sleep(Duration::from_millis(320));
        let keepalives = hook_state
            .lock()
            .unwrap()
            .requests
            .iter()
            .filter(|r| r.path == "/v3/lease/keepalive")
            .count();
        assert!(
            keepalives >= 1,
            "no background keepalive during blocking fence: {keepalives}"
        );
        assert!(
            hook_aux.promote_calls().is_empty(),
            "promotion started while fence was still blocking"
        );
        let path = hook_lease
            .lock()
            .unwrap()
            .clone()
            .expect("lease path initialized before step");
        let text = std::fs::read_to_string(path).unwrap();
        let st = parse_lease_state(&text).unwrap();
        assert_eq!(st.role, LeaseRole::Standby);
        assert_eq!(st.lease_remaining_ms, 0);
    });
    let mut node = Node::new_with_lease_ttl(&pki, &fake, "node-a", 50, 2, 1, aux, fence);
    *lease_path.lock().unwrap() = Some(node.lease_path.clone());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Primary);
    assert_eq!(st.term, 2);
    assert!(st.lease_remaining_ms > 0);
    assert_eq!(node.aux.promote_calls().len(), 1);
    let leader: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/leader").unwrap()).unwrap();
    assert_eq!(leader["node_id"], "node-a");
    let keepalives_after_promote = fake.count_requests("/v3/lease/keepalive");
    assert!(keepalives_after_promote >= 1);
    let logs = node.log_text();
    assert!(logs.contains("acquire_keepalive"), "{logs}");
    assert!(logs.contains("leader_ready"), "{logs}");
    // The background thread was stopped and joined before promotion completed.
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(
        fake.count_requests("/v3/lease/keepalive"),
        keepalives_after_promote
    );
}

#[test]
fn fencing_timeout_stops_keepalive_and_fails_closed() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-fence-timeout-keepalive");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let hook_state = state.clone();
    let fence = MockFence::outcome(FenceOutcome::TimedOut).with_hook(move || {
        std::thread::sleep(Duration::from_millis(220));
        let keepalives = hook_state
            .lock()
            .unwrap()
            .requests
            .iter()
            .filter(|r| r.path == "/v3/lease/keepalive")
            .count();
        assert!(
            keepalives >= 1,
            "no background keepalive during timed-out fence: {keepalives}"
        );
    });
    let mut node = Node::new_with_lease_ttl(&pki, &fake, "node-a", 40, 2, 1, MockAux::new(), fence);
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert_eq!(st.term, 2);
    assert!(node.aux.promote_calls().is_empty());
    assert!(node.aux.fence_calls().is_empty());
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "old-node");
    assert_eq!(last["term"].as_u64(), Some(1));
    assert_eq!(fake.with_state(|s| s.leases.len()), 0);
    let keepalives_after_failure = fake.count_requests("/v3/lease/keepalive");
    assert!(keepalives_after_failure >= 1);
    let logs = node.log_text();
    assert!(logs.contains("acquire_keepalive"), "{logs}");
    assert!(logs.contains("fence_unconfirmed"), "{logs}");
    assert!(logs.contains("unconfirmed:timeout"), "{logs}");
    assert!(!logs.contains("leader_ready"), "{logs}");
    std::thread::sleep(Duration::from_millis(160));
    assert_eq!(
        fake.count_requests("/v3/lease/keepalive"),
        keepalives_after_failure
    );
}

#[test]
fn promotion_wait_keeps_candidate_lease_alive() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-promote-keepalive");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let hook_state = state.clone();
    let aux = MockAux::new().with_promote_hook(move || {
        std::thread::sleep(Duration::from_millis(320));
        let keepalives = hook_state
            .lock()
            .unwrap()
            .requests
            .iter()
            .filter(|r| r.path == "/v3/lease/keepalive")
            .count();
        assert!(
            keepalives >= 2,
            "expected background keepalive during promotion wait, got {keepalives}"
        );
    });
    let mut node =
        Node::new_with_lease_ttl(&pki, &fake, "node-a", 50, 2, 1, aux, MockFence::confirmed());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Primary);
    assert_eq!(st.term, 2);
    assert!(st.lease_remaining_ms > 0);
    let keepalives_after_promote = fake.count_requests("/v3/lease/keepalive");
    assert!(keepalives_after_promote >= 2);
    let logs = node.log_text();
    assert!(logs.contains("acquire_keepalive"), "{logs}");
    assert!(logs.contains("leader_ready"), "{logs}");
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(
        fake.count_requests("/v3/lease/keepalive"),
        keepalives_after_promote
    );
}

#[test]
fn lease_loss_during_promotion_fails_closed_before_leader_ready() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-promote-lease-loss");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let hook_state = state.clone();
    let aux = MockAux::new().with_promote_hook(move || {
        expire_all_leases_in(&hook_state);
    });
    let mut node =
        Node::new_with_lease_ttl(&pki, &fake, "node-a", 40, 2, 1, aux, MockFence::confirmed());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert_eq!(st.term, 2);
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert!(fake.with_state(|s| s.leases.is_empty()));
    let logs = node.log_text();
    assert!(!logs.contains("\"action\":\"leader_ready\""), "{logs}");
    assert!(logs.contains("lease_lost_before_leader_ready"), "{logs}");
    assert!(node.aux.fence_calls().iter().any(|c| matches!(
        c,
        AuxCall::Fence { fenced: true, reason, .. } if reason == "lease_lost_before_leader_ready"
    )));
}

#[test]
fn leader_key_loss_before_leader_ready_fails_closed() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-leader-key-loss");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let hook_state = state.clone();
    let aux = MockAux::new().with_promote_hook(move || {
        let mut s = hook_state.lock().unwrap();
        s.keys.remove(b"/pgrust/test-cluster/ha/leader".as_slice());
    });
    let mut node =
        Node::new_with_lease_ttl(&pki, &fake, "node-a", 40, 2, 1, aux, MockFence::confirmed());
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert_eq!(st.term, 2);
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert!(fake.with_state(|s| s.leases.is_empty()));
    assert!(node.aux.state.lock().unwrap().fenced);
    let logs = node.log_text();
    assert!(!logs.contains("\"action\":\"leader_ready\""), "{logs}");
    assert!(
        logs.contains("leader_key_lost_before_leader_ready"),
        "{logs}"
    );
    assert!(node.aux.fence_calls().iter().any(|c| matches!(
        c,
        AuxCall::Fence { fenced: true, reason, .. }
            if reason == "leader_key_lost_before_leader_ready"
    )));
}

#[test]
fn fence_failure_with_lease_expiry_keeps_old_leader_and_retries_fence_never_promotes() {
    let fake = fresh_fake();
    fake.seed_key("/pgrust/test-cluster/ha/term", b"1");
    fake.seed_key(
        "/pgrust/test-cluster/ha/last_leader",
        br#"{"node_id":"old-node","term":1}"#,
    );
    let dir = TempDir::new("pki-fence-expiry");
    let pki = gen_pki(&dir.file("pki"));
    let state = fake.state();
    let fence = MockFence::outcome(FenceOutcome::NonZero(1))
        .with_hook(move || expire_all_leases_in(&state));
    let mut node = Node::new(&pki, &fake, "node-a", 20, 1, MockAux::new(), fence);
    node.engine.startup().unwrap();
    node.engine.step();
    assert!(!node.engine.is_leader());
    let st = node.state();
    assert_eq!(st.role, LeaseRole::Standby);
    assert_eq!(st.lease_remaining_ms, 0);
    assert_eq!(st.term, 2);
    assert!(node.aux.promote_calls().is_empty());
    assert!(node.aux.fence_calls().is_empty());
    let reqs = node.fence.requests();
    assert_eq!(reqs.len(), 1);
    assert_eq!(reqs[0].old_node_id, "old-node");
    assert_eq!(reqs[0].old_term, 1);
    assert_eq!(reqs[0].new_term, 2);
    // Lease expiry during fencing makes any restore compare fail, but
    // last_leader must still be the real old leader (never overwritten by self).
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "old-node");
    assert_eq!(last["term"].as_u64(), Some(1));
    assert!(fake.key("/pgrust/test-cluster/ha/leader").is_none());
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"2");
    assert!(!node.log_text().contains("leader_ready"));

    // A retry must fence old-node again, not skip fencing because last_leader
    // was clobbered with self.
    node.engine.step();
    assert!(!node.engine.is_leader());
    assert!(node.aux.promote_calls().is_empty());
    let reqs = node.fence.requests();
    assert_eq!(reqs.len(), 2);
    assert_eq!(reqs[1].old_node_id, "old-node");
    assert_eq!(reqs[1].old_term, 1);
    assert_eq!(reqs[1].new_term, 3);
    let last: Value =
        serde_json::from_slice(&fake.key("/pgrust/test-cluster/ha/last_leader").unwrap()).unwrap();
    assert_eq!(last["node_id"], "old-node");
    assert_eq!(last["term"].as_u64(), Some(1));
    assert_eq!(fake.key("/pgrust/test-cluster/ha/term").unwrap(), b"3");
    assert!(!node.log_text().contains("leader_ready"));
}
