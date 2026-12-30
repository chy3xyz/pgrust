# W256 — HA data-plane wall-deadline gate and supervisor hardening

Status: code/test hardening on top of W254/W255; pgrust HA remains
`production_supported=false`. No new live hardware evidence was produced in
W256; validation was offline unit/integration plus the live instaux e2e suite
(14/14) on the local macOS arm64 debug artifact and Homebrew PG18.7
initdb/psql. Native PG18 remains the production source of truth.

## Changes

1. **Data-plane wall-deadline gate (`init_small/src/instaux.rs`)**
   - `publish_ha_lease` now publishes both the monotonic deadline and the
     wall-clock deadline (`updated_unix_ms + remaining - margin`) from the W255
     Tracker.
   - `ha_primary_block_at`/`ha_primary_lease_block`/`ha_write_gate_error`
     check both `pg_clock::mono_ms()` vs monotonic deadline and
     `pg_clock::wall_us()/1000` vs wall deadline (when >0). A wall-clock jump
     or frozen/suspended monotonic clock can no longer leave the connection
     admission / statement / commit gate writable until the next aux tick.
   - Unit test publishes a valid monotonic deadline with an already-expired
     wall deadline and asserts the write gate returns SQLSTATE 57P03 expired.

2. **Stale lease diagnostics + parser bounds (`instaux/src/ha.rs`)**
   - The tracker adopts parsed `term`/`epoch` after the within-margin check
     and before wall-clock rejection, so a stale primary lease reports its
     real term/epoch in fence reason/status instead of `(term=0 epoch=0)`;
     `standby remaining=0` still does not adopt a term.
   - Parser rejects `lease_ttl_ms > 3_600_000` (matches supervisor TTL max
     3600s) and negative `updated_unix_ms`; parser unit tests updated.
   - New e2e test
     `ha_primary_starting_with_stale_lease_is_immediately_fenced` writes
     `remaining=60s` with `updated_unix_ms` 2 minutes old, asserts startup
     fences with `HA lease expired (term=3 epoch=2)` and rejects read/write
     with `the database system is fenced`.

3. **Supervisor cleanup + check liveness note (`ha_supervisor`)**
   - `on_acquired` pre-`last_leader` failure paths (11 call sites: aux
     status/identity failures, local-primary-other fail-closed, lease
     keepalive/verify failures before `record_last_leader`) now pass
     `restore=false`: `last_leader` was never modified by acquisition after the
     W254 fix, so restore CAS attempts were redundant/noisy. Post-update
     failures keep `restore=true`.
   - `pgrust-ha check` report now includes
     `fencing_timeout_may_outlive_lease_ttl` and adds a plan warning
     `warning-fencing-timeout-Ns-may-outlive-Ms-acquisition-lease-retries-are-fail-closed`
     when a fencing timeout >= acquisition lease TTL is configured (liveness
     hint; failure stays fail-closed, and runtime lease keepalive during a
     long fence remains open work). Config/lease test covers both true/false.

## Validation

- `cargo test --locked --offline -p instaux --lib`: **26 passed / 0 failed**
- `cargo test --locked --offline -p init_small --lib`: **22 passed / 0 failed**
- `cargo test --locked --offline -p pgrust_ha_supervisor`: **28 passed** (all
  integration groups; config/lease 5, etcd 4, fencing/watchdog 4, leadership
  11, tls/aux/cli 4)
- `cargo test --locked --offline -p instaux --test e2e` with
  `PGRUST_BIN=target/debug/postgres` and `PGBIN=/Users/nx3/hb/bin` (Homebrew
  PG 18.7 initdb/psql): **14/14 passed**, including the new stale-lease e2e.
- `cargo clippy --locked --offline -p instaux -p init_small -p
  pgrust_ha_supervisor --all-targets -- -D warnings` (see repo validation
  record), `cargo fmt --check`, `doc-paths`, `script-lint`,
  `security-ratchet`.

## Honest limits

- W256 is code/e2e only; W255 remains the sole real hardware power-cut cycle
  (one manual Mac mini unplug on macOS/APFS). Data-plane wall-deadline gate was
  not re-run under a real VM suspend/clock-jump fault injection.
- Supervisor runtime keepalive during a long fence was not implemented in
  W256; only the check-time liveness warning was added, and W254-style
  fail-closed higher-term retries remain the behavior when fencing outlives
  the lease even with W258's acquisition keepalive if etcd renewal itself
  fails. W258 later added acquisition-scoped background keepalive and final
  `leader_ready` re-verification with offline fake-etcd/mock-aux tests only
  (`docs/production/ha-acquisition-keepalive-w258.md`).
- No new fencing provider/hardware validation, Linux filesystem power-loss,
  etcd production operations, HA soak, hosted CI or external audit; pgrust HA
  remains `production_supported=false`.
