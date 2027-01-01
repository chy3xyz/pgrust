# pgrust HA Deployment Runbook (etcd supervisor + lease gate)

Status: **experimental deployment artifacts; pgrust HA remains
`production_supported=false`**. This runbook covers installing and operating
the existing W247/W248/W250 HA stack (built-in lease gate + `pgrust-ha` etcd
supervisor + external fencing command hook) using the hardened systemd unit
and example configuration in `deploy/ha/`. It is not a production
certification. Native PostgreSQL 18 remains the source of truth for data you
cannot lose, and a production HA claim still requires real BMC/cloud STONITH,
hardware watchdog validation, multi-fault-domain placement, and hosted CI/live
qualification documented below.

Related documents:

Repo-only design and lab records (not shipped in release tarballs; consult a
repository checkout):

- `docs/production/etcd-ha-supervisor.md` — `pgrust-ha` config schema,
  lease-state contract, fencing/promotion state machine, systemd notify
  behavior.
- `docs/production/etcd-ha-live.md` — W250 live 3-node etcd lab sequence and
  limits (including lab SSH pkill fencing).
- `docs/production/etcd-ha-lab.md` — W249 lab etcd reference
  (TLS/auth/RBAC/gateway quirks; lab only).

Packaged runbooks and artifacts:

- [`docs/runbooks/operations.md`](operations.md) — pgrust service unit,
  baseline GUCs, logs/health checks.
- [`docs/runbooks/replication-failover.md`](replication-failover.md) —
  replication topology, promotion/rebuild boundaries, production rule.
- [`deploy/ha/README.md`](../../deploy/ha/README.md) — artifacts, fencing
  command contract, hardware watchdog guidance.

## 0. Artifacts and validation helpers

| Path | Purpose |
|---|---|
| [`deploy/ha/pgrust-ha.service`](../../deploy/ha/pgrust-ha.service) | Hardened `Type=notify` unit for `pgrust-ha`. |
| [`deploy/ha/pgrust-ha-supervisor.json.example`](../../deploy/ha/pgrust-ha-supervisor.json.example) | Placeholder `pgrust-ha-supervisor-config-v1` JSON with all required fields; no secrets. |
| [`deploy/ha/pgrust.ha.conf.example`](../../deploy/ha/pgrust.ha.conf.example) | pgrust GUC fragment for `instance_aux` mTLS + `ha_lease_file` + safety margin. |
| [`scripts/ha/check_ha_units.sh`](../../scripts/ha/check_ha_units.sh) | Static validator, installed-state permission/config checker, and dry-run-friendly install helper. |
| [`scripts/ha/test_ha_systemd_units.sh`](../../scripts/ha/test_ha_systemd_units.sh) | Offline tests plus optional disposable real-systemd container live drill. |

Run these before/after installing on every node:

```bash
scripts/ha/check_ha_units.sh
scripts/ha/check_ha_units.sh --installed
scripts/ha/test_ha_systemd_units.sh
/opt/pgrust/bin/pgrust-ha check --config /etc/pgrust/ha-supervisor.json
```

The helper never prints secrets or file contents; it validates permissions and
schema/path expectations only. `pgrust-ha check` is offline (no etcd/aux network
calls or mutations) and prints a `pgrust-ha-check-v1` JSON plan.

## 1. Topology and prerequisites

Minimum architecture for any HA attempt (all still experimental):

- **etcd**: an odd-sized (3 or 5) quorum cluster, TLS/mTLS enabled with
  client-cert auth and auth/RBAC. Separate etcd members from pgrust data nodes
  and place them across independent failure domains (rack/AZ/power/network).
  The repo does not ship a production etcd systemd unit; use a maintained etcd
  deployment per its upstream documentation. For etcd v3.5 with auth +
  `client-cert-auth`, the `/v3/` JSON gateway rejects non-empty-CN client
  certs (HTTP 400): issue a dedicated **empty-CN** gateway client cert for
  `pgrust-ha` and authenticate with bearer token (`etcd.auth_user` +
  `etcd.auth_password_file`). Prefer etcd JWT tokens with a shared signing key
  over default simple 300 s tokens; `pgrust-ha` re-authenticates once on
  401/403 but token expiry/restarts can add latency.
- **pgrust data nodes**: at least two, with unique identity (`cluster_id`,
  `node_id`, `instance_aux_incarnation`, lease file path per node; all nodes in
  the same cluster share `cluster_id` and etcd `key_prefix`). Streaming
  replication is configured per `replication-failover.md`; native PG18 stays
  available as the fallback source of truth.
- **`pgrust.instance_aux=on`**: mTLS-only listener (loopback or narrowly
  firewalled), server cert/key/CA, client CA and `admin_identities` matching
  the `pgrust-ha` aux client certificate SAN. No plaintext HTTP mode exists.
- **`pgrust.ha_lease_file`**: absolute path to an owner-only `0600`
  supervisor-written lease file in a dedicated `0700` directory (default
  `/var/lib/pgrust-ha`), never inside PGDATA.
- **Fencing provider**: an operator-supplied executable behind
  `fencing_command` that actually removes the old node's write access
  (IPMI/Redfish/cloud instance fence or equivalent STONITH). W252 owns
  `scripts/ha/fence_provider_*` providers/patterns; do not implement secrets
  inside config/unit/env files. The W250 lab SSH `pkill postgres` is **not**
  production fencing.
- **Host watchdog**: a real hardware `/dev/watchdog` configured through
  systemd `RuntimeWatchdogSec=`/`RebootWatchdogSec=` plus independent
  out-of-band fencing; see `deploy/ha/README.md`.
- **Accounts and paths**: dedicated `postgres` user/group; release tree under
  `/opt/pgrust` (`bin/postgres`, `bin/initdb`, `bin/share`, `bin/pgrust-ha`);
  `/etc/pgrust` root-owned not writable by `postgres`; `/var/lib/pgrust`
  (PGDATA) `0700 postgres`; `/var/lib/pgrust-ha` (supervisor state) `0700
  postgres`.

## 2. Install order (per node)

Do not start HA on a node until its per-node identity and permissions are
correct. Install and validate etcd first; each pgrust node can join once etcd
is healthy and its local files are ready.

### 2.1 etcd and PKI

1. Bring up etcd, verify quorum/health and TLS/mTLS/Auth/RBAC following your
   etcd operator runbook. Restrict client/peer ports to known peers/nodes.
2. Issue/store certificates (public certs/CA in `/etc/pgrust/tls`, private
   keys owner-readable only):
   - etcd CA + empty-CN gateway client cert/key for `pgrust-ha`
     (`/etc/pgrust/tls/etcd-ca.crt`, `etcd-gateway-client.crt/.key`);
   - `pgrust.instance_aux` CA + server cert/key for pgrust
     (`aux-ca.crt`, `aux-server.crt/.key`), plus a client cert/key for the
     supervisor (`ha-aux-client.crt/.key`) with SAN identity
     `pgrust-controller` (or whichever identity you list in
     `pgrust.instance_aux_admin_identities`);
   - optional monitoring client cert/key (read-only access to `/v1/status` and
     `/metrics`).
3. Write the etcd user password to a single-line file
   `/etc/pgrust/secrets/etcd-pgrust-password`, owner `postgres`, mode `0600`,
   non-symlink. Never put the password in JSON, unit, env file, argv, shell
   history, or logs.

### 2.2 pgrust configuration

1. Install the pgrust release under `/opt/pgrust` (root-owned, read-only to
   `postgres`; `pgrust-ha` is `0755`). Initialize PGDATA (or join via basebackup
   with per-node config rewrite below).
2. Install the HA GUC fragment:

   ```bash
   install -m 0640 -o root -g postgres \
     deploy/ha/pgrust.ha.conf.example /etc/pgrust/postgresql.ha.conf
   $EDITOR /etc/pgrust/postgresql.ha.conf   # per-node identity + paths
   ```

   Add `include_if_exists = '/etc/pgrust/postgresql.ha.conf'` to
   `${PGDATA}/postgresql.conf`. `include_if_exists` lets a non-HA cluster start
   if the fragment is absent; use `include` instead if a missing HA fragment
   must fail startup. Keep `postgresql.ha.conf` readable by `postgres` but not
   writable by it (`root:postgres 0640`).
3. Per-node values must be unique and consistent across
   `postgresql.ha.conf` and `/etc/pgrust/ha-supervisor.json`:
   `cluster_id`, `node_id`/`instance`, `incarnation`, `lease_state_file` (and
   aux listen URL `127.0.0.1:9432`). Bump `incarnation` on every rejoin/rebuild
   so stale commands for the old incarnation are refused.
4. Start/restart `pgrust.service` (after backing up existing cluster state per
   `operations.md`) and confirm the aux listener answers over mTLS on loopback:

   ```bash
   curl -sS --fail-with-body \
     --cacert /etc/pgrust/tls/aux-ca.crt \
     --cert /etc/pgrust/tls/ha-aux-client.crt \
     --key /etc/pgrust/tls/ha-aux-client.key \
     https://127.0.0.1:9432/v1/status
   ```

### 2.3 Supervisor config and unit

1. Install the supervisor config from the example (do not leave placeholder
   `.invalid` hosts or a placeholder fencing executable in production):

   ```bash
   install -m 0600 -o postgres -g postgres \
     deploy/ha/pgrust-ha-supervisor.json.example \
     /etc/pgrust/ha-supervisor.json
   $EDITOR /etc/pgrust/ha-supervisor.json
   ```

   Replace etcd endpoints, TLS/secret file paths, `fencing_command`,
   `cluster_id`, `node_id`, `key_prefix`, and incarnation. The file must be a
   non-symlink regular file with exact mode `0600`; unknown/missing fields are
   rejected by `pgrust-ha`. `watchdog_notify` must be `true` for this unit.
   Keep `fencing_timeout_seconds` well below `lease_ttl_seconds` (example: TTL
   10 s, renew 2 s, request timeout 2500 ms, fence timeout 3 s): fencing runs
   after lease acquisition and before the next keepalive, so a fence that can
   outlast the lease guarantees a fail-closed failure.
2. Validate offline before starting:

   ```bash
   chown postgres:postgres /etc/pgrust/ha-supervisor.json
   chmod 0600 /etc/pgrust/ha-supervisor.json
   /opt/pgrust/bin/pgrust-ha check --config /etc/pgrust/ha-supervisor.json
   ```

   Check the JSON plan: etcd/aux transport `tls`, auth configured, fencing
   executable resolved, lease state path valid, `watchdog_notify=true`.
3. Install the unit and helper checks (or install manually from the unit
   header):

   ```bash
   scripts/ha/check_ha_units.sh --install --apply
   scripts/ha/check_ha_units.sh --installed
   systemctl daemon-reload
   systemctl enable --now pgrust-ha
   ```

   `check_ha_units.sh --install` is dry-run by default; `--apply` writes the
   unit/example/doc files under `/etc/systemd/system`, `/etc/pgrust` and
   `/opt/pgrust/docs` and never creates/overwrites the active
   `/etc/pgrust/ha-supervisor.json` or `/etc/pgrust/postgresql.ha.conf`.
   `--installed` verifies unit/config/state/TLS/auth/fence permissions and
   rejects placeholder `.invalid` endpoints.
4. `pgrust-ha.service` runs `/opt/pgrust/bin/pgrust-ha run --config
   /etc/pgrust/ha-supervisor.json` as `User=postgres`, `Type=notify`,
   `WatchdogSec=45s`, `Restart=on-failure`/`RestartSec=5s` with
   `StartLimitIntervalSec=300`/`StartLimitBurst=10`, `TimeoutStopSec=30s`,
   `ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true`,
   `PrivateDevices=true`, `NoNewPrivileges=true`, empty
   `CapabilityBoundingSet=`/`AmbientCapabilities=`,
   `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`,
   `MemoryDenyWriteExecute=true`, `ReadOnlyPaths=/etc/pgrust /opt/pgrust`,
   and `ReadWritePaths=/var/lib/pgrust-ha` only (plus `StateDirectory=pgrust-ha`
   mode `0700`). It is `After=network-online.target pgrust.service`; there is
   no hard etcd unit dependency because etcd is an external cluster dependency
   — when etcd is unreachable the supervisor stays standby/fail-closed.
   The software watchdog only restarts the supervisor; it does not power-cycle
   the host.
5. Verify startup:

   ```bash
   systemctl status pgrust-ha --no-pager
   journalctl -u pgrust-ha --since "5 min ago" --no-pager
   SYSTEMD_LOG_LEVEL=info journalctl -u pgrust-ha -o cat -n 20
   systemctl show pgrust-ha -p MainPID,WatchdogUSec,Restart,User,Group,ReadWritePaths
   stat -c '%U:%G %a %n' /var/lib/pgrust-ha 2>/dev/null || \
     stat -f '%Su:%Sg %Lp %N' /var/lib/pgrust-ha
   cat /var/lib/pgrust-ha/lease.state
   ```

   Expected: supervisor logs JSON lines with action `startup` (role standby),
   systemd ActiveState `active`/`running` with `NRestarts=0`; lease file exists
   mode `0600` owned by `postgres` with `schema=pgrust-ha-lease-v1`. First node
   in a fresh cluster logs `no_previous_leader`, acquires a term, fences if a
   previous leader exists (or no_previous_leader), writes primary lease state,
   unfences/promotes via aux (`leader_ready`), and `GET /v1/status` reports
   `role=primary`, `fenced=false`, term/timeline/epoch. Additional nodes join
   as standby (`role=standby`, lease `role=standby`,
   `lease_remaining_ms=0`).

### 2.4 Joining a new/rebuilt standby node

1. Take a fresh official PG18 `pg_basebackup` from the current primary into a
   new empty directory (see `replication-failover.md`); verify it with
   `pg_verifybackup`. pgrust does not ship `pg_rewind`; never reuse a diverged
   node's data dir in place.
2. Because basebackup copies `postgresql.conf` (including
   `postgresql.ha.conf` via the include and any inline HA GUCs) from the
   primary, rewrite **all per-node values** on the rebuilt standby before
   starting it: `node_id`/`instance_aux_instance`, unique
   `instance_aux_incarnation` (bump it), and `ha_lease_file` path if per-node.
   Also ensure `/etc/pgrust/ha-supervisor.json` matches this node and its
   `lease_state_file` is a standby path/state, not a copy of the primary's
   primary lease. W250 observed this failure mode after basebackup.
3. Start `pgrust` as a standby first; verify recovery/read-only and aux status
   shows standby/fenced as expected. Remove any stale supervisor lease file
   for this node (or let the supervisor overwrite it with standby state),
   validate `pgrust-ha check`, then enable/start `pgrust-ha`. It should observe
   the current term/leader and remain standby; a negative
   `POST /v1/promote` with `expected_term` must fail with 409 `term_mismatch`
   until the node owns a valid primary lease.
4. For an old primary that must rejoin: stop its supervisor first (graceful
   shutdown fences local pgrust and writes standby state), stop pgrust, take
   backups/evidence, then rebuild from the current primary as above. Confirm
   the old node cannot write (`pg_is_in_recovery=true`/read-only) before
   allowing traffic.

## 3. Normal operation, upgrade, and rollback

### 3.1 Health checks

- `systemctl is-active pgrust pgrust-ha`; `systemctl show pgrust-ha -p
  NRestarts,ActiveState,SubState,WatchdogUSec,ExecMainStatus`.
- Supervisor JSON logs via `journalctl -u pgrust-ha` (never contains auth
  passwords/tokens, TLS key material, or fencing stdout/stderr). Key actions:
  `startup`, `acquired`, `fence_old_leader`, `fence_unconfirmed`,
  `leader_ready`, `renewed`, `leadership_lost`, `fail_closed`,
  `lease_state_write_failed`, `shutdown_complete`.
- Lease state file: `schema=pgrust-ha-lease-v1`, `role`, `term`, `epoch`,
  `leader`, `renew_seq` advancing while primary, `lease_remaining_ms` fresh
  within TTL minus margin; mode 0600 owner postgres non-symlink.
- Aux `/v1/status` over mTLS: `role`, `fenced`, `epoch`, `term`, `timeline`,
  identity `cluster`/`instance`/`incarnation`; `/v1/role`; `/metrics`
  (`pgrust_instance_aux_fenced`, `_ready`, `_role_info`, `_term`, `_epoch`,
  `_timeline`, `_up`, `_tls_not_after_timestamp_seconds`). Existing alert
  rules in `deploy/monitoring/alerts.yml` include `PgrustInstanceFenced` and
  `PgrustInstanceAuxNotReady`; wire auxiliary `/metrics` scrape (direct mTLS
  or bridge) and alert additionally on supervisor `FENCE_UNCONFIRMED`/fencing
  failures, etcd unavailability/fail-closed logs, supervisor restart count,
  watchdog kills, lease file freshness, and unexpected term/leader changes or
  simultaneous primaries.
- etcd: member health/list/endpoint status, quorum, latency, auth token/JWT
  config, key prefix (`term`, `leader`, `last_leader`).
- Host: `systemctl show -p RuntimeWatchdogUSec,RebootWatchdogUSec`;
  `/dev/watchdog*` loaded; NTP synchronized; firewall permits only expected
  peers; TLS certificate expiry (`not_after` metric).
- Fencing provider: exercise in staging (non-destructive/dry-run if provider
  supports it), verify audit logs and credentials/cert expiry; a silent fence
  failure blocks failover by design (`FENCE_UNCONFIRMED`, no promotion).

### 3.2 Upgrade procedure

1. Take a verified backup (`backup-restore-pitr.md`) and record current
   etcd keys/term/lease and `/v1/status` on all nodes.
2. Upgrade one node at a time starting with standbys: `systemctl stop
   pgrust-ha` (graceful revoke/fence/standby, exit 0), then `systemctl stop
   pgrust`, replace `/opt/pgrust` release atomically, verify
   `pgrust-ha --help`/`postgres --version`/share tree, run `pgrust-ha check`,
   start `pgrust` then `pgrust-ha`, and verify standby status/streaming before
   moving on.
3. Upgrade/restart etcd members one at a time after confirming quorum; never
   lose quorum during rolling operations. Avoid simultaneous rolling restarts
   that could exceed lease TTL if all etcd endpoints are unavailable.
4. Upgrade the leader last (or planned switchover by stopping its supervisor
   and waiting for a standby to acquire the next term and confirm fencing),
   then repeat steps on the old leader. Do not delete etcd `term`/`leader`/
   `last_leader` keys or stale lease state while any supervisor is running.
5. Rollback: stop supervisor/unit, restore previous binaries and config,
   validate `pgrust-ha check`, start pgrust then supervisor. Terms remain
   monotonic; never roll back etcd keys to reuse/lower a term.

### 3.3 Certificate rotation

- Keep private keys out of repo/logs/config values; only file paths are in
  `ha-supervisor.json` and `postgresql.ha.conf`. Supervisor TLS materials are
  loaded at process start and by `pgrust-ha check`; changing cert files or
  paths requires a graceful `systemctl restart pgrust-ha` (which revokes its
  lease and fences local primary; coordinate so another node can take over or
  expect brief write fencing). Never hot-swap only one of CA/client/key
  without updating the bundle and rerunning `pgrust-ha check`.
- pgrust aux server cert/key can be reloaded via the aux admin route
  `POST /v1/tls/reload` (or SIGHUP/restart per `docs/runbooks/observability.md`);
  pgrust server TLS uses `ssl_cert_file`/`ssl_key_file` reload rules. Verify
  `tls_not_after` metrics and test connections after each roll.
- etcd server/peer/client cert rolling rotation requires etcd membership-aware
  rolling restart (one member at a time, verify quorum/health). Rotate leaf
  certs before CA expiry; trust bundles may contain old+new CA during overlap.
- CRL/revocation is not automated end-to-end in this repo's supervisor/aux
  setup; keep expiry windows and revocation runbooks explicit, and remove
  compromised client certs from CA/admin identities/etcd RBAC. Avoid rotating
  all nodes' certs in the same maintenance window.

### 3.4 Rejoin and failure recovery

- **Supervisor killed/crashed (e.g., SIGKILL):** systemd restarts it after
  `RestartSec=5s` under `Restart=on-failure`; if it was leader, etcd lease
  expiry + local lease gate fence the old pgrust writes (W250 observed ~5.8 s
  local fence with 8 s TTL/500 ms margin), another node acquires the next term
  after fencing confirmation. On restart it writes standby state; if it still
  owns the etcd lease/leader key it can resume/win a later term through the
  normal acquire path; otherwise follow standby/rejoin checks.
- **Host reboot/power loss:** ensure pgrust starts then supervisor; stale
  lease file is overwritten standby at startup; an old node that lost power
  cannot renew its lease and must be fenced by the new leader's
  `fencing_command` before promotion. Hardware watchdog/STONITH must actually
  power-cycle/isolate a hung node. Rebuild a node that diverged.
- **Lease file deleted/corrupted/too-permissive:** pgrust fail-closed fences
  local primary (writes rejected with `FATAL: the database system is fenced`,
  SQLSTATE `57P03`); supervisor rewrites standby/primary atomically on next
  loop if directory writable; fix ownership `0600 postgres` and parent dir
  `0700` (non-symlink). Never edit the file manually while running.
- **etcd quorum loss/unreachable:** no new leadership can be acquired, current
  leader cannot renew and steps down/fences local pgrust, aux promotion/unfence
  is fail-closed; restore etcd quorum first, then verify standby/primary
  states; avoid manual lease-file edits to force writes.
- **Aux TLS/status failure:** supervisor refuses unfence/promote, steps down
  and fences; verify auxiliary certs, admin identity, listener/firewall, and
  `pgrust.instance_aux=on`.

## 4. Failure modes and safety behavior

| Failure | Expected fail-closed behavior | Operator action |
|---|---|---|
| `fencing_command` nonzero/timeout/missing | `FENCE_UNCONFIRMED`; no aux promote; best-effort `last_leader` restore + lease revoke + standby state; retry later | Fix provider/credentials/network; check `fence_unconfirmed` logs; never force promotion |
| etcd unreachable or quorum lost | Follower stays standby/fail-closed; leader fails keepalive/verify, writes standby, fences local primary, revokes best-effort | Restore etcd quorum/TLS/auth; check `fail_closed` reason logs |
| etcd term/leader key lost or corrupt | Malformed/ambiguous responses fail closed (no assume leadership); stale local primary fenced | Inspect etcd keys/backups; do not manually lower/delete term casually |
| Config 0600/symlink/field error | `pgrust-ha run` exits before READY; systemd start failure (bounded by StartLimit) | Run `pgrust-ha check`; fix config mode/owner/schema; `systemctl reset-failed pgrust-ha` after fix |
| Lease directory full/unwritable or wrong mode | Lease write fails; supervisor steps down/fences; `lease_state_write_failed` error | Fix state dir perms/disk; ensure `/var/lib/pgrust-ha` on persistent writable storage |
| pgrust restart/crash or aux unreachable | Supervisor loses aux ownership, steps down, fences local, stays standby | Let pgrust recover, verify aux/status; watch term/fence sequence |
| Supervisor watchdog expiry (`WatchdogSec=45s`) | systemd kills/restarts supervisor as failed; local lease gate expires/fences writes until another node confirms fence and promotes | Check supervisor logs/CPU/network hang; inspect `systemd-analyze`/journal; ensure `WatchdogSec` still exceeds configured worst-case poll+timeouts |
| Node hangs/power lost | etcd lease expires; new leader must confirm real fencing (hardware watchdog/STONITH) before promotion; old node must not write on reboot (lease gate/fenced state) | Verify old node powered off/isolated; rebuild diverged node from current primary |
| Clock skew | etcd leases use server TTL; aux lease local deadline is derived from `remaining_ms`; large clock jumps affect timestamps/alerts | Keep NTP/chrony; investigate before failover |
| Wrong/reused per-node identity after basebackup | Supervisor incarnation/instance mismatch; promotion/status fail closed | Rewrite per-node GUC/config, bump incarnation, rebuild or re-run validation |

## 5. Monitoring and alerting checklist

- Systemd/journald: `pgrust-ha` unit active/running, `NRestarts`, `ExecMainStatus`,
  `WatchdogUSec`, `systemctl show -p ReadWritePaths,ProtectSystem,NoNewPrivileges`,
  `systemd-analyze security --offline=yes pgrust-ha.service`; alert on failed
  unit, restart bursts, watchdog/start-limit events, JSON log errors/actions
  `fence_unconfirmed`, `fail_closed`, `leadership_lost`,
  `lease_state_write_failed`, `restore_last_leader_failed`.
- Lease state: file exists mode 0600 owned postgres, no symlink; `renew_seq`
  and `updated_unix_ms` advance while primary; `role` matches aux status;
  alert on missing/stale/standby-on-primary/mismatch and on lease state dir
  space/permission drift.
- Aux mTLS `/metrics`/status: `pgrust_instance_aux_fenced==1`,
  `pgrust_instance_aux_ready!=1`, `role_info` not primary on intended leader,
  unexpected term/epoch/timeline jumps, certificate expiry; existing alerts
  `PgrustInstanceFenced`, `PgrustInstanceAuxNotReady`. W257 adds optional HA
  lease gauges `pgrust_instance_aux_ha_lease_{valid,remaining_ms,
  wall_remaining_ms,term,epoch,role_info,block_info}` (emitted only when
  `pgrust.ha_lease_file` is configured, via aux `/metrics` or bridge
  `ext.ha_lease_*`) and rules `PgrustHALeaseInvalid` (valid=0 for 1m) and
  `PgrustHALeaseExpiring` (remaining_ms<2000 for 30s); see
  `docs/production/ha-observability-w257.md`. Supervisor/etcd metrics and
  alerts are still not shipped; add them in your monitoring system.
- etcd: member health/quorum, leader changes, disk fsync latency, auth token
  errors, prefix keys `term`/`leader`/`last_leader`, endpoint reachability from
  every data node. Alert on failure to reach quorum and on fencing attempts.
- Fencing/hardware: provider audit logs, BMC/cloud API auth/rate-limit errors,
  `/dev/watchdog` feed/reboot logs, `RuntimeWatchdogUSec`,
  `RebootWatchdogUSec`, NTP sync. Test that hardware watchdog actually
  reboots in staging; don't assume it.
- Capacity: PGDATA/WAL/lease state disk, memory, open files, replication
  lag/streaming per `docs/runbooks/observability.md` and
  `replication-failover.md`.

## 6. Cleanup / decommission / rollback to non-HA

Only after stopping traffic and confirming no HA node will promote:

1. Stop supervisors gracefully (`systemctl disable --now pgrust-ha` on all HA
   nodes): each revokes its lease if leader, fences local pgrust via aux, and
   writes standby/inactive lease state (`lease_remaining_ms=0`).
2. Stop pgrust or remove the HA fragment from `postgresql.conf`: remove
   `include_if_exists '/etc/pgrust/postgresql.ha.conf'` (or disable
   `pgrust.ha_lease_file`), restart pgrust and verify normal non-HA writes with
   aux either disabled or unchanged; keep aux if monitoring still needs it.
3. Remove `/etc/systemd/system/pgrust-ha.service` (and any drop-ins),
   `systemctl daemon-reload`, remove `/etc/pgrust/ha-supervisor.json*` if
   decommissioning. Preserve `/var/lib/pgrust-ha/lease.state` and
   `journalctl -u pgrust-ha` logs/evidence as needed, then remove state dir
   only after no process needs it.
4. Clean etcd keys under the cluster's `key_prefix` (`term`, `leader`,
   `last_leader`) only when decommissioning the entire HA cluster and no
   supervisor is running; deleting term history can allow lower terms on a
   future bootstrap and must be treated as a new cluster. Use RBAC-scoped etcd
   credentials and never print secrets.
5. Revoke/rotate etcd/aux client certificates and fencing provider credentials
   if nodes are retired; remove firewall rules for retired peers; confirm no
   stale pgrust/aux/supervisor processes or listeners remain.

## 7. Validation and evidence limits

- This worker validated artifacts with `scripts/ha/check_ha_units.sh`,
  `scripts/ha/test_ha_systemd_units.sh` (offline unit/config/GUC/helper cases
  and optional disposable real-systemd container live drill), `pgrust-ha
  check` against generated test fixtures, `bash -n`/`shellcheck`, and repo
  gates (`doc-paths`, `script-lint`, `security-ratchet`, `git diff --check`).
  See the commit/evidence notes for exact PASS/SKIP results.
- The optional live drill runs the real `pgrust-ha` binary under a disposable
  privileged Docker container with real systemd 257 (repo W235/W238 pattern)
  and verifies `systemd-analyze verify`, systemd `Type=notify` startup
  (`READY=1`), `WATCHDOG=1` stability (`NRestarts=0`), restart after `SIGKILL`
  (`Restart=on-failure`), graceful stop (`STOPPING=1`, exit 0, standby lease
  state mode 0600), and secret sweep. It uses loopback port 1 for etcd so no
  external etcd/aux/fencing happens; it is not a live failover test.
- **Still open / not validated:** real production systemd host/VM boot
  (not a privileged container), real BMC/Redfish/IPMI/cloud STONITH fencing
  provider and destructive fence validation (W252 scope), real hardware
  watchdog power-cycle/reboot, multi-fault-domain etcd/data placement, real
  3+ node multi-host pgrust failover/systemd persistence across reboot, etcd
  JWT/rotation, cert rotation/CRL in a live HA sequence, HA write-load/partition/
  clock-skew/soak/hosted CI, SI/safety certification, production monitoring
  rules. pgrust HA remains `production_supported=false`; native PostgreSQL 18
  remains the production source of truth until those gates close.
