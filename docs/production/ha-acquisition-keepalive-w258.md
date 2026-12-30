# HA acquisition lease keepalive and pre-leader_ready verification (W258)

W258 closes the W256/W257 supervisor follow-up for runtime etcd lease renewal
while acquisition is blocked in the external fence command or aux
unfence/promote/poll wait. Scope is code + offline integration tests against
the existing fake etcd and mock aux/fence fixtures; no new live etcd, aux,
hardware, or multi-node fault-injection run was performed. `pgrust` HA remains
`production_supported=false`; native PostgreSQL 18 remains the production
source of truth.

## What changed

- **`crates/bin/ha_supervisor/src/engine.rs`**
  - `on_acquired` starts an `Engine`-owned `LeaseKeepalive` immediately after
    the acquisition log entry, before aux status, external fencing, aux
    unfence, `/v1/promote`, or the aux promotion poll loop. It remains active
    until acquisition either fails, reaches final pre-`leader_ready` checks,
    or shutdown runs.
  - The helper spawns a dedicated thread named `pgrust-ha-acquire-<term>`
    with its own `EtcdClient::from_config`. Every
    `renew_interval_ms` it calls only `/v3/lease/keepalive` for the candidate
    lease id. It never writes the lease-state file, never calls aux, and never
    writes/deletes etcd keys or publishes leadership.
  - The thread records `renewals`, `failures`, `last_ttl_seconds`, and a
    bounded/truncated `last_error`; keepalive errors do not panic. Spawn or
    client-init failure logs `acquire_keepalive_unavailable` and the existing
    fail-closed synchronous acquisition checks remain in force.
  - `LeaseKeepalive` has an RAII `Drop` fallback and explicit stop+join via a
    channel before: every `fail_acquired` path, final `leader_ready` checks,
    and `shutdown`. Stopping logs `acquire_keepalive` (info, only if there was
    at least one renewal or failure) with `role=standby`, the acquisition
    `term`, `renewals`, `failures`, `last_ttl_seconds`, and optional bounded
    `last_error`; no secret or fence-provider output is logged.
  - After the candidate has been promoted locally (or was already primary for
    the self-old-leader case), and after stopping/joining the background
    thread, the supervisor now performs a final synchronous
    `/v3/lease/keepalive` (returned TTL must be > 0) and linearizable
    `verify_leader_and_term` ownership check before writing the final primary
    lease state and emitting `leader_ready`. Final remaining TTL is derived
    from the returned keepalive TTL, capped to `lease_ttl_ms` and at least
    1 ms.
  - Any failure in these final checks goes through `fail_acquired` instead of
    publishing `leader_ready`: `lease_expired_before_leader_ready`,
    `lease_lost_before_leader_ready`, `leader_key_lost_before_leader_ready`,
    or `leader_verify_failed` (plus existing `lease_state_write_failed`).
    These paths write standby/invalid state, fence local pgrust, restore
    `last_leader` best-effort where applicable, revoke the lease, and clear
    leadership state.
  - Existing external-fence failure semantics are unchanged:
    timeout/nonzero/spawn failure remains `FENCE_UNCONFIRMED` with old
    `last_leader` preserved and no promotion. If etcd is unreachable/partitioned
    during a blocking fence and the lease expires, the failure still occurs
    before `record_last_leader`; higher-term retries fence the old leader
    again (W254 behavior). If lease or leader/term ownership is lost later
    during aux unfence/promote wait, the new final checks fail closed.
- **`crates/bin/ha_supervisor/tests/common/mod.rs`**
  - `MockAux` gains an optional `with_promote_hook` callback invoked after the
    mock promote state update, letting tests block or inject etcd/key loss
    during promotion without changing production code paths.
- **`crates/bin/ha_supervisor/tests/leadership.rs`**
  - `Node::new_with_lease_ttl` allows short 2 s test leases with
    `renew_interval_ms` 40-50 ms and fencing timeout 1 s.
  - Five new regression tests:
    - `fencing_keeps_candidate_lease_alive_without_publishing_primary`: during
      a 320 ms blocking fence hook, background keepalive renewals are observed,
      aux promotion has not started, and the lease-state file is still
      `standby` with `remaining_ms=0`; acquisition then reaches primary/term 2,
      logs `acquire_keepalive` + `leader_ready`, and stops renewing after the
      thread is joined.
    - `fencing_timeout_stops_keepalive_and_fails_closed`: during a 220 ms
      timed-out fence hook, background keepalive runs; after failure the node
      stays standby, does not promote or write a leader key, old `last_leader`
      is preserved, the lease is revoked, `fence_unconfirmed` is logged, and no
      further keepalive requests occur.
    - `promotion_wait_keeps_candidate_lease_alive`: during a 320 ms blocking
      aux promote hook, at least two candidate lease keepalives complete;
      acquisition then becomes primary with a valid remaining TTL, logs
      `acquire_keepalive` + `leader_ready`, and stops keepalive after join.
    - `lease_loss_during_promotion_fails_closed_before_leader_ready`: the
      promote hook expires the candidate lease; after aux reports primary the
      final keepalive fails and the node writes standby, fences local aux,
      removes the leader key/lease, logs no `leader_ready`, and logs the
      `lease_lost_before_leader_ready` reason.
    - `leader_key_loss_before_leader_ready_fails_closed`: the promote hook
      removes the etcd leader key while the lease remains valid; the final
      leader/term verify fails closed, aux is fenced, lease is revoked, standby
      state is written, and no `leader_ready` is logged.

## Validation

Local macOS arm64, offline, 2026-12-30:

```bash
cargo fmt -p pgrust_ha_supervisor -- --check
cargo clippy -p pgrust_ha_supervisor --all-targets --locked --offline -- -D warnings
cargo test -p pgrust_ha_supervisor --locked --offline
```

- `pgrust_ha_supervisor`: **33 integration tests passed** (config/lease 5,
  etcd client 4, fencing/watchdog 4, leadership **16**, aux TLS/CLI 4); unit
  test binaries have 0 tests.
- `cargo fmt --check`, `cargo clippy --all-targets -D warnings`, `doc-paths`,
  `script-lint`, `cargo xtask check workspace-deps --enforce`,
  `security-ratchet`, and `git diff --check` pass.
- No production dependency or lockfile changes; no new configuration keys,
  lease-file fields, etcd key names, or aux API fields.

## Honest limits / remaining gaps

- Keepalive is acquisition-scoped: it runs from after the acquisition CAS
  through `leader_ready`, failure cleanup, or shutdown. It does not add a
  separate steady-state leader keepalive thread, supervisor/etcd Prometheus
  metrics, alert rules, or the read-only `pgrust-ha status` CLI; those remain
  follow-ups.
- This is offline fake-etcd/mock-aux evidence only. No new live slow-fence,
  slow-promote, etcd-partition, real hardware fence, or multi-node pgrust
  failover run was performed in W258. The W254/W255 live labs predate this
  change.
- The keepalive improves liveness for fence/promote waits when etcd is
  reachable, and the final synchronous check reduces the stale-candidate
  window. It does not replace etcd quorum/linearizability/auth/TLS, the
  external fencing provider, pgrust's own lease gate/fencing, or the W256
  `pgrust-ha check` liveness warning when fencing timeout >= lease TTL. If
  etcd is partitioned or renewal fails until lease expiry, acquisition still
  fails closed and retries under a higher term.
- Stopping the background thread joins it; if it is mid-request against a
  stalled etcd endpoint, stop/join can wait up to the configured etcd request
  timeout (bounded to <= half the lease TTL by config validation), the same
  bound as other synchronous etcd calls.
- pgrust HA remains `production_supported=false`; the production HA gates in
  `docs/production/ha-qualification-checklist.md` (real BMC/cloud fencing,
  hardware watchdog/power-loss, independent failure domains, partition/clock
  fault injection, HA write-load soak, hosted CI, external audit) remain open.
