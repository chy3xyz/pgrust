# Live HA fault injection on 3-node etcd (W254)

Status: **lab live fault-injection evidence, not production HA**. W254 exercised
the W247 lease gate + W248 `pgrust-ha` supervisor + W252 hardened SSH fencing
adapter against a freshly rebuilt real 3-node etcd v3.5.37 cluster on
VPS1/VPS2/VPS3. VPS4 (24 h soak) was not touched during W254; the separate
W246 soak later completed as a clean 24 h 3,000-idle PASS (see
`docs/production/soak-linux-results.md`). pgrust HA remains
`production_supported=false`; native PostgreSQL 18 remains the production source
of truth. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w254-ha-fault-injection/`.

## Topology and artifacts

- Fresh etcd lab: v3.5.37 official tarball SHA-256
  `0efac60d...` verified; `etcd` `03446c3e...` / `etcdctl` `d06209fc...`,
  new CA/certs/token `pgrust-etcd-ha-lab-w254-20261230`, TLS/mTLS + auth/RBAC
  (`pgrust` rw `/pgrust/`), peer-restricted firewall. Repository helper
  `scripts/ha/etcd_lab_setup.sh` was fixed during setup for a `set -u` EXIT
  trap bug (`tmpdir` unbound after local function returned) and its install
  path was re-validated.
- pgrust data nodes VPS1/VPS2: W250 x86_64 `postgres` artifact, TLSv1.3+SCRAM,
  mTLS `instance_aux`, `pgrust.ha_lease_file`, 8 s etcd lease / 2 s renew /
  500 ms safety margin. `fencing_command` used the W252 hardened
  `fence_provider_ssh.sh` with strict `known_hosts`, dedicated owner-only
  identity key, `BatchMode`/`IdentitiesOnly`/`ConnectTimeout`, killing
  `pgrustlab` postgres and verifying via `pgrep`; supervisor fence timeout 20 s,
  provider request 4 s / connect 3 s / verify 12 s.
- pgrust-ha fix artifact built locally in the cached x86_64 Docker builder
  (21 s, `dist` profile) after the bug below: `pgrust-ha` SHA-256
  `504c783c...`.

## Scenario A — etcd quorum loss (2/3 members stopped)

1. VPS2 primary term 2 (sync `ANY 1 (vps1)`) with VPS1 sync standby.
2. Stopped etcd on VPS2 (T `1798562652324`) and VPS3 (`1798562656740`),
   leaving only VPS1 etcd (1/3, no quorum).
3. VPS2 supervisor logged `leader_verify_failed` (`1798562660981`),
   `leadership_lost` and `fence_local confirmed` (`1798562661177`); aux became
   `fenced=true` with reason `leader_verify_failed`. A direct write attempt at
   `1798562701569` failed with
   `FATAL: the database system is fenced`; row 911 was absent.
   VPS1 supervisor logged `fail_closed` `etcd_unavailable` and remained
   standby (no promotion).
4. Restarted etcd on VPS2/VPS3. VPS2 acquired term 3... (observed term 2)
   `acquired old_leader=vps2 old_term=1 term=2` at `1798562716070`,
   `fencing_old_leader_self`, `leader_ready epoch=2 term=2` at
   `1798562716970`. Row 912 was inserted after recovery; rows 900, 901, 910,
   912 present and 911 absent.
5. Honest note: the per-tick write probe script was not started because of a
   transient SSH timeout during setup; the fenced write was captured as a
   direct attempt (single timestamp) rather than a continuous probe.

## Scenario C — blocked fencing (live fence-failure negative) and safety fix

### First run exposed a real safety bug (pre-fix)

With VPS1→VPS2 SSH port 22 dropped (management SSH from the test host and
etcd/streaming unaffected), VPS2 supervisor was SIGKILLed, so VPS2's local
lease gate fenced it and VPS1 acquired term 3. The fence provider failed after
~13 s (`unconfirmed:exit_code=1`), longer than the 8 s acquisition lease.
The old implementation had written `last_leader = self/term3` inside the
acquire transaction and tried to restore the previous leader with a compare
CAS on the leader/term keys; because the lease had expired during fencing the
restore failed (`restore_last_leader_failed compare_failed`). On the next
iteration term 4 read `last_leader = vps1/term3`, treated it as self
(`fencing_old_leader_self`), and promoted **without confirming the real old
leader VPS2**. VPS2 was already locally fenced by W247 so no dual write
occurred, but S3 (fence-before-promote for the real old leader) was violated.
Pre-fix logs are kept in the evidence as
`logs/bug-prefix-vps1-supervisor-old-binary.log` and
`logs/bug-prefix-vps2-probe-old-binary.log`.

### Fix

- The acquire CAS transaction now writes only `term` and `leader`; it no
  longer touches `last_leader`.
- `last_leader` is updated to the new candidate by a compare CAS (leader exact
  bytes + term value) only **after** the old leader was confirmed fenced (or
  was self/none), keepalive/leader/term verification passed and aux status1
  was valid.
- `FENCE_UNCONFIRMED` leaves `last_leader` untouched (no restore needed), so a
  retry always fences the real old leader even if the acquisition lease expired
  during fencing.
- Regression test:
  `fence_failure_with_lease_expiry_keeps_old_leader_and_retries_fence_never_promotes`
  in `crates/bin/ha_supervisor/tests/leadership.rs` (fake etcd lease expiry
  hook during fence; asserts two retries both fence `old-node` and never
  promote). `cargo test --locked --offline -p pgrust_ha_supervisor` 28
  integration tests pass; clippy `-D warnings`/fmt pass.

### Re-run with fixed binary

1. Fresh HA bootstrap term 1 (VPS2 primary, VPS1 standby), sync
   `ANY 1 (vps1)` configured, sync-acked rows 920/921 written and visible on
   VPS1 (`4 rows max 921`).
2. Dropped VPS1→VPS2 SSH:22; started probe; SIGKILLed VPS2 supervisor at
   T0 `1798563546522`.
3. VPS1 supervisor showed term 2, 3, 4, 5, 6, 7, 8 each with
   `acquired old_leader=vps2 old_term=1` and
   `fence_old_leader fence_result=unconfirmed:exit_code=1` /
   `fence_unconfirmed`; never changed old_leader to self, never
   `leader_ready`; aux stayed `role=standby`. VPS2 local lease gate rejected
   writes (`FATAL: the database system is fenced`; an immediately started
   probe recorded only fenced/refused errors; that probe file was later
   overwritten during the Scenario B rebuild — the vps1 supervisor log is the
   retained evidence for the repeated fail-closed attempts).
4. Removed the SSH drop rule. Term 9 `acquired old_leader=vps2 old_term=1`
   `1798563653998`, `fence_old_leader confirmed` `1798563656442` (W252 SSH
   provider killed VPS2 postgres and verified absent), `leader_ready epoch=9
   term=9` `1798563656978`. Aux VPS1 `primary fenced=false epoch=9 term=9
   timeline=3`. Rows 900, 901, 920, 921 were intact (sync-acked 920/921 RPO 0)
   and row 922 was written; VPS2 postgres gone; etcd `term=9 leader=vps1`.

## Scenario B — primary isolated from etcd only, standby takeover

1. VPS2 was rebuilt via official PG18 `pg_basebackup` TLS/SCRAM from VPS1
   timeline 3, started as standby and observed term 9 leader VPS1.
2. Created a probe table on VPS1; stopped VPS1's local etcd member and dropped
   VPS1 OUTPUT TCP 2379/2380 (all etcd egress; etcd VPS2+VPS3 kept 2/3
   quorum; SSH/streaming untouched) at T0 `1798563836829`.
3. VPS1 local probe: successful writes until lease expiry, first `FATAL: the
   database system is fenced` at `1798563842006` (+5.18 s after T0; 21 fenced
   results), first `Connection refused` at `1798563847517` after remote fence
   killed VPS1 postgres. VPS1 supervisor logged `keepalive_failed`
   (`1798563846062`), `leadership_lost`, `fence_local confirmed`
   (`1798563846131`), then `fail_closed etcd_unavailable`; aux VPS1/report
   unreachable because postgres was killed (pgrep empty).
4. VPS2 supervisor (2/3 etcd reachable through VPS2/VPS3): `acquired
   old_leader=vps1 old_term=9 term=10` `1798563845683`,
   `fence_old_leader confirmed` `1798563848903` (W252 SSH provider from VPS2
   to VPS1), `leader_ready epoch=10 term=10` `1798563849657`; aux VPS2
   `primary fenced=false epoch=10 term=10 timeline=4`.
5. VPS2 wrote row `923 w254-after-partition-takeover`; rows 900–923 (including
   922) intact; etcd keys `term=10 leader={"node_id":"vps2","term":10}`.
   VPS1 postgres killed; VPS1 supervisor remained `fail_closed`.

## Evidence files

`logs/vps1-supervisor-fixed-all-scenarios.log`,
`logs/vps1-probe-scenarioB-partition.log`,
`logs/vps2-supervisor-scenarioB-takeover.log`,
`logs/vps1-server.log`, `logs/vps2-server.log`,
`logs/vps2-rejoin-basebackup.log`, `logs/vps1-lease-state-after-partition.txt`,
`logs/bug-prefix-*` (pre-fix bug), `logs/x86_64-pgrust-ha-build.log`,
`bin/pgrust-ha` (fixed hash), `bin/pgrust-ha.sha256`, sanitized summary.
No passwords/private keys included.

## Honest limits

- Fencing provider is the W252 hardened SSH `pkill` adapter on lab hosts using
  a dedicated key (now strict known_hosts/identity), **not** a BMC/Redfish/IPMI
  or cloud STONITH device and not hardware power-off; correctness/dual
  control/audit/SI certification remain operator-owned.
- etcd and pgrust data nodes share the same 3 VPS; no separate witness,
  multi-AZ/region, disk loss/corruption/restore, packet loss/latency/clock
  skew, hardware watchdog/power-loss, cert rotation/CRL, HA write load soak or
  hosted CI.
- Lease TTL was 8 s and the blocked fence provider took ~13 s, so every
  blocked attempt also expired its acquisition lease. After the fix this is
  fail-closed and liveness-safe (higher-term retries); sizing TTL above the
  fence budget or renewing during fencing remains operational guidance, not a
  safety requirement.
- The fixed-run VPS2 probe file was overwritten during the Scenario B rebuild;
  the pre-fix probe file and the fixed-run supervisor logs are retained.
- pgrust HA remains `production_supported=false`.
