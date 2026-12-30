# pgrust Observability and Alerting Runbook

Operational guide for monitoring a pgrust `v0.4-beta` (PostgreSQL 18.6
compatible) deployment on a VPS. Companion files:

- `deploy/monitoring/healthcheck.sh` — dependency-light process/socket/SQL/disk
  health check (`--brief`, `--json`, optional replication/archiver/TLS checks).
- `deploy/monitoring/postgres_exporter.yml` and
  `deploy/monitoring/metrics_queries.sql` — read-only custom queries for
  `postgres_exporter --extend.query-path` producing the SQL-backed `pgrust_*`
  metrics named in `alerts.yml`.
- `deploy/monitoring/pgrust_metrics_watcher.sh` (and `.py`) — one-shot/daemon
  watcher writing Prometheus textfile metrics atomically for crash/log
  counters, `pgrust: admission stats` NOTICE gauges (queue depth/active
  queries), healthcheck exit code, backup/restore/PITR drill reports, disk
  usage, and TLS certificate expiry.
- `deploy/monitoring/pgrust_aux_bridge.sh` (and `.py`) — one-shot/daemon
  read-only mTLS bridge scraping `pgrust.instance_aux` `GET /v1/status` into
  `pgrust_instance_aux_*` Prometheus textfile metrics atomically. The same
  opt-in listener also serves a native read-only Prometheus text
  `GET /metrics` endpoint (see §1.4) for direct mTLS Prometheus scraping.
- `deploy/monitoring/pgrust-watcher.service` / `.timer` and
  `deploy/monitoring/pgrust-aux-bridge.service` / `.timer` — example systemd
  oneshot timer wiring for the watcher and aux bridge.
- `deploy/monitoring/tests/test_monitoring.py` — stdlib unittest fixture and
  local mTLS mock-server regressions for both wrappers.
- `deploy/monitoring/dashboards/pgrust-overview.json` — Grafana dashboard
  `pgrust-overview` (W217, W229 memory pool, W257 HA lease; schemaVersion 39;
  67 panels / 112 targets) covering SQL contract (alert metrics + W229
  `pgrust_memory_pool_*` diagnostics), native aux `/metrics` (36 gauges
  including optional W257 HA lease gauges), watcher textfile, host capacity,
  replication, and TLS/backup/drill signals; `deploy/monitoring/dashboards/README.md` documents
  job-label assumptions, variables, metric/panel mapping, and provisioning;
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml` is an example
  Grafana file-provisioning provider (no credentials).
- `deploy/monitoring/tests/test_dashboards.py` and
  `scripts/ops/test_monitoring_dashboards.py` — deterministic stdlib static
  dashboard validator (JSON/schema/layout, datasource/template refs, parsed
  metric contract allowlists and required coverage, secret scan, optional
  `promtool check rules`) and unittest wrapper.
- `deploy/monitoring/README.md` — deployment wiring, Prometheus scrape
  example, metric-to-alert map, dashboard provisioning, and known gaps.
- `deploy/monitoring/alerts.yml` — Prometheus alerting rules with the metric
  sources called out inline (no remaining `CONTRACT-UNAVAILABLE` rules).
- `deploy/monitoring/queries.sql` — verified read-only SQL for `psql` or manual
  evidence capture.
- `docs/runbooks/operations.md` — install, systemd/supervisor, shutdown,
  crash artifacts, core dumps, log rotation, and common failure modes (W2).
- `docs/production/GOALS.md` — production-readiness scope and known blockers.

Owned elsewhere (handoff pointers, not duplicated here):

- **Backup / restore / PITR:** `docs/runbooks/backup-restore-pitr.md` and
  `scripts/ops/` (`backup_logical.sh`, `restore_drill.sh`, `pitr_drill.sh`;
  W3; live drill results still need to be recorded). The watcher ingests their
  report files into backup/restore/PITR metrics; see §8 and
  `deploy/monitoring/README.md`.
- **TLS/security baseline and `pg_hba.conf` templates:** `SECURITY.md`,
  `docs/security/hardening.md`, `docs/security/threat-model.md`, and
  `deploy/security/` (W4).
- **Upgrade/format policy:** `docs/architecture/format-and-upgrade-policy.md`,
  `docs/runbooks/upgrade.md`, and `scripts/ops/` (W7); columnar v0.3 → v0.4
  requires dump/restore (see `README.md`).
- **Replication/failover:** `docs/runbooks/replication-failover.md` and
  `scripts/replication/` (W6); live pgrust replication validation remains
  NEEDS-VERIFICATION.
- **Soak/memory:** `docs/production/soak-and-connection-testing.md` and
  `scripts/soak/` (W8).

> **Honesty note.** pgrust has **no always-on built-in Prometheus exporter and
> no SQL-backed `/metrics` endpoint**. W217 ships Grafana dashboard artifacts
> under `deploy/monitoring/dashboards/` (statically validated only — no live
> Grafana server, datasource provisioning, or render was run), while recording
> rules are still not shipped. Since W100, the
> opt-in `pgrust.instance_aux` mTLS listener also serves a native read-only
> Prometheus text `GET /metrics` endpoint for `pgrust_instance_aux_*`
> status/probe/disk/liveness/role/timeline/fence/TLS-expiry gauges; it is
> **off by default**, requires a configured listener plus TLS cert/key/CA and a
> trusted client certificate (there is no plaintext or unauthenticated mode),
> and does not expose SQL-backed metrics. The `deploy/monitoring/` layer still
> ships the configuration and wrapper scripts that turn real SQL/log/drill and
> optional instance_aux JSON signals into the `pgrust_*` contract metrics in
> `alerts.yml`; the operator must run external `postgres_exporter` and
> `node_exporter` (textfile collector) processes and wire the opt-in sources.
> Every alert now has a shipped concrete source or operator-deployed bridge
> (native aux `/metrics` scrape or mTLS bridge for `pgrust_instance_aux_*`;
> watcher parsing of `pgrust: admission stats` NOTICE lines for
> `pgrust_connection_queue_depth`). Metrics stay absent (alerts silent) until
> the corresponding source is enabled/configured; see §8 and
> `deploy/monitoring/README.md`. Queries and scripts were originally verified
> against source/catalog, synthetic artifacts, and a local temporary mTLS mock
> server (W5/W13/W20). A live Linux aarch64 validation (W58, 2026-12-22) then
> exercised a pgrust 0.4-beta server with `postgres_exporter` 0.21.1,
> Prometheus/promtool 3.17.0, `healthcheck.sh`, the watcher, and the opt-in
> `instance_aux` mTLS bridge; results and exact commands are in
> `docs/production/observability-live-results.md`. The W100 native `/metrics`
> endpoint is covered by local Rust unit tests and compiled e2e tests
> (`crates/backend/postmaster/instaux`); W178 additionally live-validated it
> with a real Prometheus 3.17.0 mTLS scrape (26 gauges, stability window,
> 39 rules loaded/unit-tested at that time) in a disposable Docker drill. See
> §9/§10 and the W178 section of the live results doc. W257 adds 7 optional
> HA-lease aux gauges (`pgrust_instance_aux_ha_lease_*`, emitted only when
> `pgrust.ha_lease_file` is configured) and 2 HA-lease alert rules
> (`PgrustHALeaseInvalid`, `PgrustHALeaseExpiring`, 41 total), plus dashboard
> panels 65-67; validation was local unit/bridge-fixture/promtool (3.17.0)
> static only, no new live drill. W195 additionally live-validated
> a real `node_exporter` textfile scrape of the watcher output
> (healthcheck exit_code 0 healthy / 2 stopped), a real Alertmanager
> firing+resolved notification for `PgrustInstanceDown` (live test-copy
> `for: 0s`; production `for: 2m` unchanged), and positive standby
> replication metrics from a `pg_basebackup`-cloned hot standby
> (streaming=1, lag gauge, WAL receiver streaming) — see the W195 section
> of the live results doc.
> W217 added `deploy/monitoring/dashboards/pgrust-overview.json` (53 panel
> entries / 5 rows, 48 panels, 78 targets; 10 SQL + 29 native aux + 26
> watcher + 2 bridge timestamp metrics; 8 variables) with a deterministic
> stdlib validator (`scripts/ops/test_monitoring_dashboards.py`) checking
> JSON/schema/layout, datasource/template references, parsed metric allowlists
> and full contract coverage, secret patterns, and optional `promtool check
> rules`; see §5 and `deploy/monitoring/dashboards/README.md`. W229 extends
> the dashboard to 64 entries (6 rows / 58 panels, 105 targets) with a Hearth
> memory-pool row for 26 diagnostic `pgrust_memory_pool_*` exporter gauges
> from the optional `pgrust_memory_pool` view (SQL contract now 36 = 10 alert
> + 26 pool diagnostics; no new alert rules at W229). W257 extends the dashboard
> to 67 entries (7 rows / 60 panels, 112 targets) with HA lease panels 66-67
> and 7 optional native aux HA lease gauges (native contract 36). Validation was static only (no
> live Grafana rendering/datasource wiring or live postgres_exporter/
> Prometheus scrape in W229); multi-host/clean-host deployments, x86_64, and
> hosted CI remain open.
> Still run `deploy/monitoring/queries.sql`/`metrics_queries.sql` on your own
> scratch server before depending on optional views/extensions or replication.

---

## 1. What is actually available

### 1.1 Built-in SQL statistics

`crates/bin/initdb/share/system_views.sql` ships the view definitions and
`crates/backend/utils/adt/pgstatfuncs/` implements the underlying
`pg_stat_get_*` functions. The following views are defined in that catalog:

| View | Useful for | Notes |
|---|---|---|
| `pg_stat_activity` | sessions, states, active/long queries, wait events, application_name, `query_id` | `track_activities=on` default; `query` text visibility depends on privileges (`pg_read_all_stats` or superuser). |
| `pg_stat_database` | commits/rollbacks, blocks/tuples, temp files/bytes, deadlocks, `checksum_failures`, sessions, parallel workers | `checksum_*` are NULL unless data checksums are enabled (pgrust `initdb` enables them by default). |
| `pg_stat_all_tables` / `pg_stat_user_tables` / `pg_stat_xact_*` | scans, writes, dead/live tuples, vacuum/analyze ages | Requires `track_counts=on` (default). |
| `pg_statio_all_tables`, `pg_statio_*_indexes`, `pg_statio_*_sequences` | buffer/cache IO by relation | |
| `pg_stat_all_indexes` / `pg_stat_user_indexes` | index usage | |
| `pg_stat_io` | reads/writes/fsync/evictions by backend/object/context | `read_time`/`write_time`/`fsync_time` useful only with `track_io_timing=on` (default off). |
| `pg_stat_wal` | WAL records/FPI/bytes/`wal_buffers_full` | |
| `pg_stat_checkpointer` | timed/requested/done checkpoints, restartpoints, write/sync times, buffers written | Counters/times only; no last-checkpoint timestamp in this view. |
| `pg_stat_bgwriter` | clean buffers, maxwritten_clean, buffers_alloc | |
| `pg_stat_archiver` | archived/failed counts, last WAL/time | Check `archive_mode`; archiving is off unless configured. |
| `pg_stat_slru` | SLRU cache hits/reads/writes/flushes | |
| `pg_stat_replication` | streaming standbys, LSNs, write/flush/replay lag, sync state | Empty without a configured standby. Replication production validation is G3. |
| `pg_replication_slots`, `pg_stat_replication_slots` | slot activity/retained WAL/spill stats | |
| `pg_stat_wal_receiver` | standby receiver status/LSN/timestamps | **Do not select `conninfo`**: it can contain a password. |
| `pg_stat_database_conflicts` | standby recovery conflicts | |
| `pg_stat_ssl` | TLS enabled/cipher/version/bits per session | Does **not** show certificate expiry. |
| `pg_stat_gssapi` | GSSAPI auth fields | |
| `pg_stat_progress_analyze` / `_vacuum` / `_cluster` / `_create_index` / `_basebackup` / `_copy` | long-running utility progress | |
| `pg_stat_subscription`, `pg_stat_subscription_stats`, `pg_stat_recovery_prefetch`, `pg_stat_user_functions` | optional/feature-specific | Verify rows appear when the feature is configured. |
| `pg_settings`, `pg_backend_memory_contexts` | configuration, per-backend memory contexts | `pg_backend_memory_contexts` needs `pg_read_all_stats`/superuser. |

Verified helper functions used in `queries.sql`: `version()`,
`current_database()`, `pg_postmaster_start_time()`, `pg_is_in_recovery()`,
`pg_last_wal_receive_lsn()`, `pg_last_wal_replay_lsn()`, `pg_wal_lsn_diff()`,
`pg_backend_pid()`, `current_setting()`. Replication/slot implementation code
exists under `crates/backend/replication/` (walsender, walreceiver, slots,
logical, syncrep); end-to-end failover validation remains G3 work.

### 1.2 Memory watchdog, cancellations, and optional memory views

- The memory watchdog (`pgrust.memory_watchdog=on` by default) samples
  periodically (`pgrust.memory_watchdog_interval=1000` ms) and logs escalating
  tier lines at `pgrust.memory_watchdog_threshold=80` → default tiers
  **80 / 90 / 95 %** of the limit (`pgrust.memory_watchdog_limit`, else the
  cgroup v2 `memory.max`, else physical memory). It also logs when usage
  recedes and re-arms. See §4.2 for exact log prefixes.
- At `pgrust.memory_cancel_threshold=90` % (default), the watchdog cancels the
  running statement holding the most memory (at least 32 MB) with an
  out-of-memory error (SQLSTATE 53200). `pgrust.memory_governor_threshold=0`
  (off by default) is a separate allocation-failure governor;
  `pgrust.statement_mem_limit=0` (off) and `pgrust.memory_target=0` (derived)
  are additional pgrust knobs.
- `scripts/memory-broker-views.sql` defines `pgrust_memory_budget`,
  `pgrust_memory_broker`, `pgrust_memory_accounts`, `pgrust_memory_ladder`,
  `pgrust_memory_ladder_episodes`, `pgrust_memory_settings`,
  `pgrust_memory_pool`, etc. over reserved builtins (OIDs 9070–9082,
  `crates/gravity/hosts/src/membroker/view.rs`).
  **These views are created on demand by a superuser; the shipped catalog has
  no such views** (the script header says so; it starts with `DROP IF EXISTS`).
  Apply it once per database where you want memory observability. The
  `pgrust_memory_settings` view also surfaces `pgrust.memory*` GUCs from
  `pg_settings` plus the `pool_idle_tail` (`PGRUST_POOL_IDLE_TAIL`, default on
  for Linux Hearth) and `pool_peak_release` (`PGRUST_POOL_PEAK_RELEASE`) env
  rows. The optional `pgrust_memory_pool` view (W223) is the SQL read-only
  surface for process-wide Hearth page-pool state: allocator choice/env,
  `pool_allocates`/`pool_on`, `claimed`, `warm_free` with its `warm_*` split,
  `lazy_committed`, `in_use_total` plus per-tag rows, last-sweep `resident`
  bytes/age (NULL before the first sweep), and idle-tail
  default/switch/active/counters; the pool off reports zeros/off. W237 adds
  two more kinds: `stack` (8 process-wide thread-stack rows from Linux
  `/proc/self/smaps`: `regions`, `mapped_bytes`, `resident_bytes`,
  `main_mapped_bytes`, `main_resident_bytes`, `largest_mapped_bytes`,
  `largest_resident_bytes`, `locked_bytes`; NULL/source `unavailable` off
  Linux) and `retained` (14 allocator-retained decomposition rows:
  `allocator`, `allocator_resident`, `mimalloc_resident`, `pool_present`,
  `pool_present_free` Hearth free-present lower bound, `resident_source`,
  `allocator_live`, `live`, `live_source`, `accounts_heap`,
  `not_resident_heap`, `given_back`, `retained`,
  `method=resident_minus_live_plus_not_resident`). `thread_stacks` in
  `pgrust_memory_reconcile` is now measured resident stack Rss (was NULL) and
  `allocator_retained` is defined as `max(0, allocator_resident - live +
  not_resident_heap)` with its inputs/source exposed (`allocator_count` under
  `PGRUST_ALLOC_COUNT=1`, else `accounts_door1`; mimalloc falls back to
  `allocarena` committed-slice mincore when kernel VMA naming is unavailable,
  otherwise unavailable — never faked). W229 exposes the original pool rows as
  26 diagnostic gauges through `postgres_exporter.yml`/`metrics_queries.sql`
  (`pgrust_memory_pool_*`, requiring the view to be applied first) and ships a
  Hearth memory-pool row in the Grafana dashboard (W237 added no exporter
  metric/dashboard panel; the new `stack`/`retained` kinds are psql/evidence
  surfaces); there is still no dedicated alert rule or threshold for these
  gauges, and `pgrust_memory_budget`/`..._broker`/`..._accounts`/`..._ladder`
  remain psql/evidence views from `queries.sql` §11.
- `pgrust: memctx` is a superuser simple-query debug command that dumps the
  current backend's memory context forest and cache-entry counts as NOTICEs
  (`psql -c 'pgrust: memctx'`). W223 appends bounded `memctx: pool ...` lines
  with the same process-wide pool fields (allocator/env, claimed/warm/resident,
  in-use totals/per-tag, idle-tail default/switch/counters/times); pool off
  reports zeros/off, and existing memctx lines are unchanged. W237 clarifies
  the stack line (`region_kb` = virtual pthread reservation, `depth_now_kb` =
  current frame depth, `resident_kb`/`dirty_kb` actual residency, and
  `high_water_kb` the deepest touch excluding an isolated pinned low page,
  with `pin_excluded_kb` reporting the excluded page) and adds two bounded
  lines: `memctx: stacks regions=... mapped_kb=... resident_kb=...
  main_mapped_kb=... main_resident_kb=... largest_mapped_kb=...
  largest_resident_kb=... locked_kb=... source=proc_smaps` and
  `memctx: allocator_retained allocator=... resident=...
  mimalloc_resident=... pool_present=... pool_present_free=...
  resident_source=... allocator_live=... live=... live_source=...
  accounts_heap=... not_resident_heap=... given_back=... retained=...
  method=resident_minus_live_plus_not_resident` (unavailable fields `na`).

### 1.3 Admission gate and connection queue signals

`max_active_queries=0` (off by default) is the D1 transaction-grain admission
gate; `connection_queue_size=0` (off) and `connection_queue_timeout=5000` ms
are the D6 connection queue (`docs/design/connection-scaling.md`).

Verified observability surfaces:

- Waiters at the admission gate appear in `pg_stat_activity` with
  `wait_event_type='Extension'` and `wait_event='MaxActiveQueries'`.
- Gravity memory waits appear as `wait_event_type='Extension'`,
  `wait_event='GravityMemory'` (custom wait event from the executor).
- Connection-queue wait/exit messages are logged with
  `connection admission queue: ...` (§4.2).
- `psql ... -c 'pgrust: admission stats'` emits one NOTICE with active/waiters/
  total waits/wait ms for the gate and queued/total_queued/served/timeouts/
  hangups for the queue. It is a pgrust simple-query debug command, **not
  PostgreSQL SQL** and not a SQL view. There is no SQL counter view for the
  connection queue. The watcher parses that exact NOTICE log line into gauges
  (`pgrust_connection_queue_depth`, alias `pgrust_admission_queue_depth`,
  `pgrust_admission_active_queries`,
  `pgrust_admission_stats_waiters`, `pgrust_admission_stats_total_wait_ms`,
  `pgrust_admission_stats_observed_timestamp_seconds`); see §8.2/§8.3 for
  scheduling requirements.

### 1.4 Optional instance aux HTTPS JSON and `/metrics` (`pgrust.instance_aux`)

pgrust can run an auxiliary process that serves a **mutually authenticated TLS
HTTP/JSON** control/status interface. It is **off by default**
(`pgrust.instance_aux=false`, PGC_POSTMASTER). When enabled, both read and
write endpoints require a client certificate trusted by
`pgrust.instance_aux_ca_file`; the TLS acceptor sets
`PEER | FAIL_IF_NO_PEER_CERT`. There is no plaintext HTTP mode.

Minimum configuration (restart required; paths must be readable by `postgres`):

```ini
pgrust.instance_aux = on
pgrust.instance_aux_listen = '127.0.0.1:9432'    # or pgrust.instance_aux_socket = '/run/pgrust/aux.sock'
pgrust.instance_aux_cert_file = '/etc/pgrust/tls/aux-server.crt'
pgrust.instance_aux_key_file = '/etc/pgrust/tls/aux-server.key'
pgrust.instance_aux_ca_file = '/etc/pgrust/tls/aux-ca.crt'
pgrust.instance_aux_admin_identities = 'pgrust-controller'  # SAN identities allowed to mutate
pgrust.instance_aux_cluster = 'prod-main'
pgrust.instance_aux_instance = 'prod-main-1'
pgrust.instance_aux_incarnation = '1'
```

The aux process size: one auxiliary process slot. Optional tuning GUCs:
`pgrust.instance_aux_ready_commit_age` (5000 ms),
`pgrust.instance_aux_ready_lag` (10000 ms),
`pgrust.instance_aux_startup_stall` (60000 ms),
`pgrust.instance_aux_liveness_interval` (1000 ms),
`pgrust.instance_aux_wedge_timeout` (10000 ms). Default state/managed-conf
paths are `pgrust_instance_aux.state` and `pgrust.managed.conf` relative to the
data directory.

Read endpoints (GET; still require a trusted client certificate; the same
policy applies to `/metrics` and `/v1/status` — any trusted client certificate
may read, `admin_identities` only gates mutating POST routes):

| Endpoint | Response |
|---|---|
| `/v1/status` | JSON schema `pgrust.instance_aux.status/v1` (fields below); unchanged by `/metrics` |
| `/v1/role` | `role`, `term`, `timeline`, `fenced`, `incarnation` |
| `/v1/probe/startup` | JSON `{"ok": bool, "reason": string|null}`; HTTP 200 / 503 |
| `/v1/probe/ready` | JSON `{"ok": bool, "reason": string|null}`; HTTP 200 / 503 |
| `/v1/probe/live` | JSON `{"ok": bool, ...}`; currently returns ok while the aux listener answers |
| `/metrics` | Native Prometheus text format 0.0.4 (`Content-Type: text/plain; version=0.0.4; charset=utf-8`), all gauges; read-only GET |

Mutating endpoints: `POST /v1/config/check` (not admin-gated),
`POST /v1/config/apply`, `/v1/promote`, `/v1/fence`, `/v1/roles/apply`,
`/v1/tls/reload` (admin identity required). `/update` is refused with HTTP 410.
Only the read endpoints are relevant to monitoring; do not expose mutating
routes to a monitoring network path. Non-GET `/metrics` (including with an
admin certificate) returns HTTP 405 JSON `method_not_allowed` and runs no
job/mutation.

Example reads (no secrets in output; certificate/key paths are local):

```bash
curl -sS --fail-with-body \
  --cacert /etc/pgrust/tls/aux-ca.crt \
  --cert /etc/pgrust/tls/aux-client.crt \
  --key /etc/pgrust/tls/aux-client.key \
  https://127.0.0.1:9432/v1/status

# Native Prometheus scrape (read-only; direct mTLS, no bridge needed)
curl -sS --fail-with-body \
  --cacert /etc/pgrust/tls/aux-ca.crt \
  --cert /etc/pgrust/tls/aux-client.crt \
  --key /etc/pgrust/tls/aux-client.key \
  -H 'Accept: text/plain' \
  https://127.0.0.1:9432/metrics
```

`GET /metrics` renders gauges from the same last-published sample and view as
`/v1/status` with metric names/labels matching the shipped
`pgrust_aux_bridge` contract (`pgrust_instance_aux_*`): `up` (always 1 while
answering), `ready` (`probes.ready.ok`), `probe_startup_ok`,
`probe_live_ok`, `fenced`, `crash_restart`, `role_info{role}`,
`server_state_info{server_state}`, `epoch`, `identity_info{cluster,instance,
incarnation}`, `timeline`, `sample_age_ms`, `liveness_seq`,
`liveness_source_info{source}`, `term`, `write_wedged`,
`liveness_commit_age_ms`, `disk_{data,wal}_{total,avail,used}_bytes`,
`wal_budget_bytes`, `lag_bytes`, `lag_ms`, `connections_current`,
`connections_max`, and `tls_not_after_timestamp_seconds{cert="aux|server"}`.
Booleans are `1`/`0`; null/unknown fields are omitted; label values escape
`\\`, `\"` and newline per the text format and replace other control
characters with spaces. Bridge-only persisted `last_success_timestamp_seconds`/
`scrape_timestamp_seconds` are not emitted natively (Prometheus supplies scrape
time and `up`); the bridge remains supported for `node_exporter` textfile
deployments and `/v1/status` JSON consumers. A native scrape failure shows up
as Prometheus `up == 0`/stale samples, while `PgrustInstanceAuxNotReady` keys
off `pgrust_instance_aux_ready`; add an `up` alert for the native aux job if
you rely on it for liveness. Prometheus reserves the `instance` label: with
default `honor_labels: false`, `pgrust_instance_aux_identity_info{instance=...}`
is stored with `exported_instance`; set `honor_labels: true` on the
`pgrust-aux` scrape job to preserve the identity label (validated W178 with
Prometheus 3.17.0). W178 live-validated this mTLS `/metrics` scrape (26
gauges, six scrapes over 10 s, target up, 0 alerts), rejected missing/foreign
client certs, wrong CA and plaintext HTTP, confirmed POST returns 405, and
verified a fresh default cluster has `pgrust.instance_aux=off` with no aux
listener on port 9432.

`/v1/status` includes (from `crates/backend/postmaster/instaux/src/status.rs`
and `sample.rs`):

- `identity` (`cluster`, `instance`, `incarnation`, `system_identifier`,
  `version`), `role`, `server_state`, `fenced`, `fence_reason`, `epoch`, `term`,
  `timeline`.
- `crash_restart` (true when the postmaster records a fatal error / crash
  recovery) and `lsn` (`insert`, `flush`, `receive`, `replay`, `durable`,
  `log_end`).
- `lag.bytes` / `lag.ms` (standby recovery lag when recovering),
  `liveness.source`/`seq`/`lsn`/`commit_age_ms`/`write_wedged`.
- `probes.startup`, `probes.ready`, `probes.live` each with `ok`/`reason`.
- `config.applied_hash`, `config.pending_restart[]`,
  `config.decreased_sensitive[]`, `config.restart_ready`.
- `disk.data` and `disk.wal` each `{total_bytes, avail_bytes}` from `statvfs`,
  `wal_budget_bytes`, `connections.current`, `connections.max`.
- `tls.aux` and `tls.server` each `{serial, not_after}` where `not_after` is a
  Unix timestamp in seconds (server entry only when `ssl=on`).
- `sample_age_ms`, and `ext` (custom extra fields when installed).

Ready-probe behavior (`probes.rs`): fails if fenced, not accepting (`fatal_error`
or postmaster not RUN/HOT_STANDBY), aux sample older than 5 s, crash recovery
in progress, no acknowledged liveness commit within `ready_commit_age`, writes
wedged, hot standby inactive, or standby lag above `ready_lag`. Startup probe
fails after `startup_stall` without progress. `live` is currently an
always-ok listener check, so use `ready`/`status` for server health.

`deploy/monitoring/pgrust_aux_bridge.sh`/`.py` (and `pgrust-aux-bridge.service`/
`.timer`) remains supported for textfile deployments: it fetches `/v1/status`
and emits the same `pgrust_instance_aux_*` metrics plus bridge-only
last-success/scrape timestamps, writing `up 0`/`ready 0` on scrape failure
(non-zero `--once` exit) and omitting fenced/crash gauges. For direct
Prometheus scraping over mTLS, point Prometheus at the native `/metrics`
endpoint instead (scrape config example in `deploy/monitoring/README.md` §3.5).
Both require opt-in `pgrust.instance_aux=on` and the mTLS CA/client cert/key.
Cross-reference: `docs/runbooks/operations.md` §9 (health checks) documents
that there is no built-in HTTP health endpoint; that remains true for the
default configuration, while the aux endpoint is opt-in and mTLS-only.

### 1.5 Logs and crash artifacts

- systemd deployment sends stdout/stderr to journald (`SyslogIdentifier=pgrust`).
- Non-systemd deployments can use `deploy/supervisor/pgrust-supervisor.sh`,
  which writes timestamped run logs, `supervisor.log`, `current.log` symlink,
  and crash artifacts (`crash-<UTC>-run<N>.json`, append-only `crashes.jsonl`).
  This is the only source of structured crash JSON in-tree.
- `deploy/monitoring/pgrust_metrics_watcher.sh` converts these signals into
  `pgrust_crash_log_events_total{source}` (parsing `crashes.jsonl`, supervisor/
  server `*.log` files, or `journalctl --journal-unit`) and log-based memory/
  slow-query/queue timeout counters; it tracks file offsets/cursor state so
  restarts do not double count. See §8.
- Built-in logging collector: `logging_collector=off` by default. With
  `logging_collector=on`, `log_destination` accepts `stderr`, `syslog`,
  `csvlog`, and `jsonlog` (combinations allowed; `csvlog`/`jsonlog` require the
  collector). Files live under `log_directory` (default `log` relative to
  PGDATA), names from `log_filename`, rotation by `log_rotation_age` (1d) and
  `log_rotation_size` (10MB), `log_truncate_on_rotation`, and `log_file_mode`
  (0600). `current_logfiles` records active destinations. The supervisor does
  not auto-rotate its logs; use logrotate (example in `operations.md` §10).
- Default `log_line_prefix = '%m [%p] '`; default `log_timezone = 'GMT'`.
- `jsonlog` fields emitted by `crates/backend/postmaster/syslogger/src/errlog.rs`:
  `timestamp`, `user`, `dbname`, `pid`, `remote_host`, `remote_port`,
  `session_id`, `line_num`, `ps`, `session_start`, `vxid`, `txid`,
  `error_severity`, `state_code`, `message`, `detail`, `hint`,
  `internal_query`, `internal_position`, `context`, `statement`,
  `cursor_position` (when applicable), `func_name`/`file_name`/`file_line_num`
  (verbose verbosity), `application_name`, `backend_type`, `leader_pid`,
  `query_id`. `csvlog` carries the PostgreSQL 18 column order
  (`timestamp,user,dbname,pid,remote_host:port,session_id,line_num,ps,
  session_start,vxid,txid,error_severity,state_code,message,detail,hint,
  internal_query,internal_position,context,statement,cursor_position,
  func_name,file_name,file_line_num,application_name,backend_type,leader_pid,
  query_id`).
- Log privacy: statement logs (`log_statement`, `log_min_duration_statement`)
  can capture SQL text; `log_parameter_max_length=-1` (default) logs full bind
  values when statement logging applies, while
  `log_parameter_max_length_on_error=0` (default) truncates bind values on
  error. Avoid `log_statement=all` in production, restrict log access, and
  never send `pg_stat_wal_receiver.conninfo` to dashboards or tickets.

### 1.6 Optional compiled-in contrib

`crates/contrib/pg_stat_statements/` provides the Rust module and extension SQL
(`extension/pg_stat_statements*.sql`, `pg_stat_statements.control`). The shipped
`main_main/full` feature set includes the contrib collection, and
`crates/backend/main/main_main/build.rs` stages extension SQL from contrib into
`share/extension` at build time. This tree has no checked-in
`crates/bin/initdb/share/extension/` directory, so verify your binary's share
tree:

- Enable at boot with pgrust's compiled-in preload GUC
  `preload_contrib = 'pg_stat_statements'` (restart required). Do not rely on
  `shared_preload_libraries` for compiled-in modules.
- Then `CREATE EXTENSION pg_stat_statements;` and check
  `SELECT * FROM pg_available_extensions WHERE name = 'pg_stat_statements';`.
- If the module or extension SQL is absent in your build (for example a
  minimal/dev or dist binary without staged extension files), `CREATE EXTENSION`
  fails or `pg_stat_statements` functions report that the module must be loaded.
  `pg_stat_statements` is optional; no alert depends on it.

---

## 2. Health check (`deploy/monitoring/healthcheck.sh`)

Syntax and usage:

```bash
# Validate syntax and lint locally (no server needed)
bash -n deploy/monitoring/healthcheck.sh
shellcheck deploy/monitoring/healthcheck.sh
deploy/monitoring/healthcheck.sh --help

# Typical systemd/local-socket check as the postgres service user
sudo -u postgres /usr/local/lib/pgrust/healthcheck.sh \
  --data-dir /var/lib/pgrust --socket-dir /run/pgrust \
  --port 5432 --user postgres --database postgres

# TCP + JSON + optional probes + TLS certificate expiry
./deploy/monitoring/healthcheck.sh \
  --tcp-host 127.0.0.1 --port 5432 --data-dir /var/lib/pgrust \
  --user pgrust_health --database postgres \
  --check-replication --check-archiver \
  --ssl-cert /etc/pgrust/tls/server.crt \
  --json

# Single-line for shell monitoring
./deploy/monitoring/healthcheck.sh --data-dir /var/lib/pgrust --brief
```

Checks performed:

1. **process** — PID file (`--pid-file` / `PGRUST_PID_FILE`) if supplied;
   otherwise `pgrep -f "-D <data-dir>"`, then `pgrep -x postgres`. Checks
   `kill -0` and rejects a zombie. For systemd, pass `--pid-file` or use the
   process lookup; for supervisor, `PGRUST_PID_FILE` is the supervisor PID.
2. **transport** — Unix socket `SOCKET_DIR/.s.PGSQL.PORT` must be a socket, or
   for `--tcp-host` a TCP connection preflight with `nc` or bash `/dev/tcp`.
   Unix socket mode relies on the SQL check for accept/auth (a stale socket
   alone is not sufficient proof of liveness).
3. **sql** — `psql` (explicit `--psql`, `PGRUST_PSQL`, `psql` in `PATH`, then
   `/opt/pgrust/bin/psql`) runs `SELECT 1` with `-X -q -A -t`,
   `ON_ERROR_STOP=1`, stdin `/dev/null`, and stdout/stderr sanitized (newlines
   collapsed, `password=`/`PGPASSWORD=`/URI credentials redacted, 240-char
   cap). The script detects pgrust's own psql port via `--version` and omits
   stock psql's `-w` flag, which the pgrust psql port does not accept.
   Passwords are never passed as arguments; use peer auth, `.pgpass`, or
   `PGPASSWORD` in the service environment.
4. **data_dir** — directory exists, is writable, and a temporary
   `.pgrust-healthcheck.XXXXXX` file can be created and removed. Run as the
   `postgres` service account for an authoritative test; when run as root the
   detail notes that the check was root.
5. **disk_used** / **disk_inodes** — `df -P -k` (and `-i`) percentage used for
   the data directory filesystem against `--disk-warn` (80) and `--disk-crit`
   (90). Inode statistics are skipped if the filesystem does not report them.
6. Optional `--check-replication` — calls `pg_is_in_recovery()`. On a primary,
   queries `pg_stat_replication` for standby count and max
   `EXTRACT(EPOCH FROM replay_lag)`; on a standby checks
   `pg_stat_wal_receiver.status = 'streaming'`. Thresholds `--lag-warn` (30 s)
   and `--lag-crit` (300 s). Probe errors are warnings (degraded), not fatal.
7. Optional `--check-archiver` — reads `pg_stat_archiver` and
   `current_setting('archive_mode')`; skipped when `archive_mode=off`; warns
   when the latest failed attempt is newer than the latest archived WAL.
8. Optional `--ssl-cert FILE` — `openssl x509 -checkend` for warning/critical
   days (`--cert-warn-days` 30, `--cert-crit-days` 7); no network call. Missing
   `openssl` is a warning; unreadable/expired cert is critical.

Exit codes (also in `--json` `exit_code`):

| Code | Status | Meaning |
|---|---|---|
| `0` | `healthy` | All checks ok (explicit skips are allowed). |
| `1` | `degraded` | At least one warning, no critical failure. |
| `2` | `unhealthy` | At least one critical failure. |
| `3` | usage error | Bad option/threshold/combination; the check did not run. |

Details:

- `--brief` prints one line `healthy|degraded|unhealthy name=status ...`.
  `--json` prints one JSON object `{status, exit_code, critical, warning,
  checks:[{name,status,detail}]}`. They are mutually exclusive (exit 3).
- `timeout`/`gtimeout` is used as a hard command wrapper when available.
  Without it, the script relies on `PGCONNECT_TIMEOUT=3` and `PGOPTIONS`
  `statement_timeout=5000` (stock psql honors both; **pgrust's own psql port
  does not read those two env vars**, so install coreutils `timeout` or use a
  stock PostgreSQL psql if the server can hang). `PGRUST_HEALTHCHECK_SQL_TIMEOUT_MS`
  adjusts the SQL timeout (default 5000 ms), `PGCONNECT_TIMEOUT` the connect
  timeout (default 3 s).
- **Least-privilege monitoring role:** psql connects as `--user`/`--database`.
  Connect over the Unix socket with peer auth or create a dedicated role with
  `pg_read_all_stats` for optional probes and full activity/replication fields:

  ```sql
  CREATE ROLE pgrust_health LOGIN;
  GRANT pg_read_all_stats TO pgrust_health;
  ```

  Do not put passwords on the healthcheck command line; configure
  `/var/lib/pgrust/.pgpass` (mode 0600 owned by the service user) or the
  service environment.
- **Scheduling:** the script is one-shot. Run it from the bundled watcher
  (`deploy/monitoring/pgrust_metrics_watcher.sh --once`, which executes
  `healthcheck.sh --json` and writes `pgrust_healthcheck_exit_code` plus the
  other watcher metrics into the node_exporter textfile), via
  `deploy/monitoring/pgrust-watcher.timer`, or from your own timer/cron wrapper.
  `deploy/monitoring/README.md` §3 has the full invocation and example timer
  service; see §8 below for the watcher contract. Do not run a second writer
  for `pgrust_healthcheck_exit_code` unless you disable the watcher healthcheck
  with `--no-healthcheck`.

---

## 3. GUCs relevant to observability (verified defaults)

Values below were read from `crates/backend/utils/misc/guc_tables/src/tables.rs`.
Contexts are noted only where they matter (`POSTMASTER` needs restart, `SIGHUP`
can reload, `SUSET` is superuser/session). Always verify the running values
with `queries.sql` §10 (`pg_settings`).

| GUC | Default | Notes |
|---|---|---|
| `track_activities` | `on` | Enables `pg_stat_activity` command/state/timestamps. |
| `track_counts` | `on` | Enables table/database counters. |
| `track_io_timing` | `off` | Turn on to populate `pg_stat_io` / `pg_stat_database` timing fields (has overhead). |
| `track_wal_io_timing` | `off` | WAL IO timing. |
| `track_functions` | `none` (`off`) | Enables `pg_stat_user_functions`. |
| `compute_query_id` | `auto` | Query IDs in `pg_stat_activity`/`pg_stat_statements`. |
| `stats_fetch_consistency` | `cache` | Stats snapshot consistency (`none`/`cache`/`snapshot`). |
| `log_min_duration_statement` | `-1` (disabled) | Set e.g. `1000` (ms) to log `duration: N ms  statement: ...`; `log_duration`, sampling GUCs exist. |
| `log_statement` | `none` | `none`/`ddl`/`mod`/`all`; avoid `all` in production. |
| `log_min_error_statement` | `error` | Statements causing errors at/above this level are logged. |
| `log_connections` | `''` (off) | List options: `receipt`, `authentication`, `authorization`, `setup_durations`, `all` (also accepts bool words). |
| `log_disconnections` | `off` | Logs end of session including duration. |
| `log_line_prefix` | `%m [%p] ` | |
| `log_timezone` | `GMT` | Timestamps in server logs and jsonlog/csvlog. |
| `log_destination` | `stderr` | Accepts `stderr`, `syslog`, `csvlog`, `jsonlog`; csvlog/jsonlog require `logging_collector=on`. |
| `logging_collector` | `off` | Enables file collector with rotation. |
| `log_rotation_age` / `log_rotation_size` | `1d` / `10MB` | `log_truncate_on_rotation=off` default. |
| `log_checkpoints` | `on` | Logs checkpoints. |
| `log_autovacuum_min_duration` | `600000` ms | `-1` disables; `0` logs all. |
| `log_lock_waits` | `off` | Logs lock waits past `deadlock_timeout`. |
| `log_lock_failures` | `off` | Logs lock failures. |
| `log_temp_files` | `-1` | `0` logs all temp files. |
| `log_parameter_max_length` / `_on_error` | `-1` / `0` | Watch statement-log privacy. |
| `max_connections` | `100` | POSTMASTER. |
| `superuser_reserved_connections` / `reserved_connections` | `3` / `0` | POSTMASTER. |
| `max_active_queries` | `0` (off) | Admission gate (SIGHUP). |
| `connection_queue_size` / `connection_queue_timeout` | `0` (off) / `5000` ms | Connection queue (POSTMASTER / SIGHUP). |
| `statement_timeout` / `idle_in_transaction_session_timeout` | `0` / `0` | Off by default; consider setting for primary workloads. |
| `pgrust.memory_watchdog` | `on` | Watchdog logs tiers, arms/re-arms, cancels. |
| `pgrust.memory_watchdog_interval` | `1000` ms | SIGHUP. |
| `pgrust.memory_watchdog_threshold` | `80` | Base tier; tiers `T`, `T+(100-T)/2`, `T+3*(100-T)/4` → 80/90/95. |
| `pgrust.memory_watchdog_limit` | `0` (cgroup `memory.max` else physical) | `MB`; SIGHUP. |
| `pgrust.memory_watchdog_dump` | `on` | Requests context dumps when tier fires. |
| `pgrust.memory_cancel_threshold` | `90` (%) | Cancel largest statement past this percent; `0` disables. |
| `pgrust.memory_governor_threshold` | `0` (off) | Separate allocation-failure governor percent. |
| `pgrust.memory_target` | `0` (derived) | Upper bound on cache+execution memory budget. |
| `pgrust.memory_broker` | `advise` | `off`/`advise`/`on` (developer-facing). |
| `pgrust.memory_ladder` | `off` | `off`/`shadow`/`on` (developer-facing). |
| `pgrust.memory_cancel_rule` | `threshold` | `threshold`/`projection`. |
| `pgrust.statement_mem_limit` | `0` (off) | Per-statement memory cap (`kB`). |
| `work_mem` / `shared_buffers` | `4096 kB` / `16384` blocks | Capacity tuning. |
| `ssl` | `off` | SIGHUP; `ssl_cert_file` default `server.crt`, `ssl_key_file` default `server.key`, `ssl_ca_file` default empty (relative paths resolve under PGDATA per PostgreSQL convention). TLS hardening templates are in `deploy/security/`. |
| `archive_mode` / `archive_command` | `off` / `''` | POSTMASTER / SIGHUP. |
| `wal_level` / `max_wal_senders` / `max_replication_slots` | `replica` / `10` / `10` | POSTMASTER. |
| `preload_contrib` | `''` | pgrust compiled-in contrib preload list (e.g. `pg_stat_statements`). |
| `pgrust.instance_aux` | `off` | POSTMASTER; see §1.4. |
| `pgrust.instance_aux_ready_commit_age` / `_ready_lag` / `_startup_stall` | `5000` / `10000` / `60000` ms | Probe thresholds. |
| `pgrust.instance_aux_liveness_interval` / `_wedge_timeout` | `1000` / `10000` ms | Liveness sampling. |

---

## 4. What to monitor

### 4.1 Monitoring plan

| Area | Primary signal (built-in source) | Bundled export path (external daemons still required) |
|---|---|---|
| Liveness / health | `SELECT 1` over socket, `pg_stat_activity` (or instaux `/v1/probe/ready`), process/systemd state | watcher runs `healthcheck.sh --json` → `pgrust_healthcheck_exit_code`; `up{job="pgrust"}` via postgres_exporter job; instaux readiness via shipped `pgrust_aux_bridge` (`pgrust_instance_aux_*`). |
| Crash / restart | Log patterns (§4.2), supervisor crash JSON/JSONL, instaux `crash_restart` | watcher `pgrust_crash_log_events_total{source}` from `crashes.jsonl` and supervisor/server/journal logs; instaux `crash_restart` via shipped mTLS aux bridge (`pgrust_instance_aux_crash_restart`). |
| Disk / inodes | `df` via healthcheck; instaux `disk.data/wal`; node_exporter filesystem metrics | `node_exporter --collector.filesystem` for `node_filesystem_*` alerts; watcher also emits `pgrust_disk_*{path}` diagnostically; aux bridge emits `pgrust_instance_aux_disk_*` gauges. |
| Memory pressure / cancellations | Watchdog log lines (§4.2); memory broker/ladder views and `pgrust_memory_pool` Hearth pool accounting after applying `scripts/memory-broker-views.sql` (W237 `stack`/`retained` rows; `pgrust_memory_reconcile` measured `thread_stacks`/defined `allocator_retained`); `pgrust: memctx` pool lines plus stack semantics/stacks/allocator_retained lines; instaux? (no memory fields) | watcher log counters (`pgrust_memory_watchdog_tier_events_total`, `pgrust_memory_governor_refused_total`, `pgrust_memory_cancel_events_total`); `node_exporter` for host memory; W229 `postgres_exporter` diagnostic `pgrust_memory_pool_*` gauges (claimed/warm_free split/in_use/resident/lazy_committed/idle-tail/allocator, optional view required) and the dashboard Hearth memory-pool row. |
| Connections / admission | `pg_stat_activity` states/waits; `pgrust: admission stats`; connection queue logs; instaux `connections` | postgres_exporter for `pgrust_connections_*`, `pgrust_admission_gate_waiters`; watcher counts queue timeouts from logs and parses scheduled admission-stats NOTICE lines into `pgrust_connection_queue_depth`/`pgrust_admission_active_queries`; aux bridge emits connection gauges. |
| Replication | `pg_stat_replication`, `pg_stat_wal_receiver`, `pg_replication_slots`, instaux `lag`/`lsn` | postgres_exporter custom queries for lag/streaming/wal receiver; only populated when replication configured; aux bridge emits lag/term/timeline gauges. |
| WAL archive | `pg_stat_archiver`; logs `archive command ...` | postgres_exporter `pgrust_wal_archiver_failing`; archiver failure logs available via log pipeline/watcher patterns (not a separate alert contract). |
| Checksums | `pg_stat_database.checksum_failures`; logs (§4.2) | postgres_exporter `pgrust_checksum_failures_total{datname}`; checksums on by default. |
| Slow queries | `log_min_duration_statement` log lines; `pg_stat_activity`; optional `pg_stat_statements` | watcher `pgrust_slow_query_log_events_total` (enable GUC deliberately); postgres_exporter `pgrust_active_queries_over_60s`. |
| TLS expiry | instaux `tls.server/aux.not_after`; healthcheck `--ssl-cert`; `pg_stat_ssl` only shows cipher/session | watcher `--tls-cert NAME=PATH` → `pgrust_tls_cert_expiry_timestamp_seconds{cert}`; aux bridge emits `pgrust_instance_aux_tls_not_after_timestamp_seconds{cert}`. |
| Backup / restore / PITR drill | `scripts/ops/backup_logical.sh`, `restore_drill.sh`, `pitr_drill.sh` reports (`docs/runbooks/backup-restore-pitr.md`) | watcher parses operator report files → `pgrust_backup_*`, `pgrust_restore_drill_*`, `pgrust_pitr_drill_*`; metric absent until a report is wired/seen. |

When `pgrust.instance_aux` is enabled, scrape its native mTLS `GET /metrics`
directly or deploy `pgrust_aux_bridge` for the node_exporter textfile; both
expose the `pgrust_instance_aux_*` gauges above. Collect every 15–30 s for SQL
counters/gauges (use `rate()`/`increase()` on monotonic counters, resetting when
`stats_reset` changes), 60 s for logs and node metrics, 5 min for healthcheck
textfile if not alerting faster, and hourly for certificate/drill timestamps.

### 4.2 Log fields and patterns to watch

Use `journalctl -u pgrust -f` on systemd hosts, `tail -f
<log-dir>/current.log` plus `<log-dir>/supervisor.log` with the supervisor, or
the `jsonlog`/`csvlog` files when `logging_collector=on`. Exact substrings
verified in source:

| Pattern (case-sensitive substring) | Source / meaning | Operator action |
|---|---|---|
| `server process was terminated by signal` / `was terminated by signal` / `server process (PID` + `terminated by signal` | Postmaster crash handler / supervisor reaping a dead backend or whole server (`crates/backend/postmaster/postmaster/src/crash_signals.rs`, `supervisor.rs`). | Treat as a crash bug. Do not ignore repeated internal restarts. Capture newest crash JSON, last log, core, dmesg, `/v1/status`. |
| `all server processes terminated; reinitializing` | Internal postmaster crash supervisor restarting a server generation after a crash/fatal error. | The top-level PID may stay alive; systemd does not see a restart. Preserve logs and report. |
| `shutting down due to startup process failure` | Startup process failed during recovery/startup; whole server shuts down. | Follow operations §6/§11; inspect `restart_after_crash`, WAL, permissions, disk. |
| `database system is ready to accept connections` / `database system is shut down` | Startup/shutdown lifecycle markers. | Correlate restarts/outages; check for unexpected ready after crash lines. |
| `memory watchdog: armed: limit=` | Watchdog found a limit and its tiers (`source=pgrust.memory_watchdog_limit`/cgroup/physical). | Confirms which limit/watchdog applies; if `idle: no memory limit signal` appears, set `pgrust.memory_watchdog_limit` or a cgroup limit. |
| `memory watchdog: memory use ` + `% of limit crossed the ` + `% tier:` | Tier warning (default 80/90/95%) with usage/limit/RSS/cgroup/accounted details. Emitted once per tier per excursion. | Investigate memory holders (memory broker views, `pg_stat_activity`); reduce concurrency/large work_mem or add memory. |
| `memory watchdog: memory use receded to` | Usage fell below the re-arm threshold; watchdog re-armed. | Incident recovery marker. |
| `memory watchdog: resident ` + `is past ` + `canceling the statement holding the most memory` (or `canceling the statement holding the most memory`) | Watchdog canceled the largest statement past `memory_cancel_threshold` (default 90%); client sees out-of-memory error SQLSTATE 53200. | Capture victim pid, resident/charged MB, ranked candidates; reduce load; check query memory usage. |
| `terminating the session of pid` / `canceling the statement holding the most memory` | Memory pressure escalation (ladder R6 timeout/never-answered cancel can terminate the session). | Same as above; preserve logs; if unexpected, file a bug with memory settings. |
| `memory watchdog: memory governor refused` | Allocation refused by memory governor; includes refusal count and offending context/name/projected MB. | Precedes query failures; inspect memory and statement patterns. |
| `out of memory` + SQLSTATE `53200` on client/error logs | Statement cancellation/refusal surfaced to client (server log depends on `log_min_error_statement`, default `ERROR`). | Correlate with watchdog lines; do not mask with retry storms. |
| `connection admission queue: entered (depth ` | D6 connection queue parked a connection (`connection_queue_size` > 0). Includes depth/size/timeout. | Check connection churn, max_connections, long transactions. |
| `connection admission queue: admitted after ` | Queued connection got a slot after N ms. | Latency/queue metrics; watch upward trend. |
| `connection admission queue: timeout after ` | Queued connection exceeded `connection_queue_timeout` and fails with 53300. | Critical client-impacting event; raise capacity or fix slow slot holders. |
| `connection admission queue: client disconnected while queued` | Client hung up while queued. | Expected client timeout/retry pattern; correlates with queue delay. |
| `page verification failed, calculated checksum` | Checksum mismatch found on a page (`bufmgr` PageIsVerified). May be preceded/followed by `invalid page in block ...`. | **Critical**: checksum failure counter increments; preserve logs, stop writes if corruption spreads, inspect storage, restore from verified backup; keep `ignore_checksum_failure=off`. |
| `invalid page in block ` + `of relation` | Corrupt page (zeroed or error path). `ignoring checksum failure in block` appears when `ignore_checksum_failure` is on. | Same as checksum failure; never rely on ignore mode for production. |
| `archive command failed with exit code` / `archive command was terminated by signal` | Archiver `archive_command` failed or died by signal. | Check `archive_command`, permissions, destination space; `pg_stat_archiver.last_failed_time`; WAL retention grows. |
| `No space left on device` (including `could not extend file` / `could not write to WAL`) | Filesystem full/inodes exhausted. | Stop restart loops; free safe space/logs/artifacts; expand volume; follow backup/restore for data safety; never delete WAL/data files manually. |
| `deadlock detected` | Deadlock detector aborted a transaction. | Check `pg_stat_database.deadlocks`, queries/locks; reduce conflicting transaction order. |
| `process ` + ` still waiting for ` + ` after ` | Lock wait logged when `log_lock_waits=on`. | Inspect blocking pids/locks; set `lock_timeout`/fix application. |
| `duration: ` + ` ms  statement: ` / `duration: ` + ` ms` | Slow query logging (`log_min_duration_statement`) or `log_duration`; extended protocol variants use `parse`/`bind`/`execute`. Requires GUC enabled (default off). | Triage slow queries with `EXPLAIN` and `pg_stat_statements`; watch sensitive literals. |
| `statement: ` | `log_statement` (default `none`). | Audit/DDL change correlation; avoid `all` in prod. |
| `still waiting for all required WAL segments to be archived` | Backup/restore waiting on archive. | Check archiver; restore drill. |

Log-based alerts are exported by `deploy/monitoring/pgrust_metrics_watcher.sh`:
it scans supervisor/server `*.log` files under `--log-dir` (deduping the
`current.log` symlink by inode) and/or `journalctl --journal-unit pgrust` with
a persistent cursor, and emits `pgrust_crash_log_events_total{source}`,
`pgrust_memory_watchdog_tier_events_total{tier,source}`,
`pgrust_memory_governor_refused_total{source}`,
`pgrust_memory_cancel_events_total{kind,source}`,
`pgrust_slow_query_log_events_total{source}`,
`pgrust_connection_queue_timeouts_total{source}`, and the latest admission
stats NOTICE gauges (`pgrust_connection_queue_depth`,
`pgrust_admission_active_queries`, `pgrust_admission_stats_waiters`,
`pgrust_admission_stats_total_wait_ms`,
`pgrust_admission_stats_observed_timestamp_seconds`) to the node_exporter
textfile. The admission stats command is read-only and must be scheduled
periodically into watched logs/journal (e.g. `psql -c 'pgrust: admission
stats' >> /var/log/pgrust/admission-stats.log 2>&1`); no SQL view exists and
the metric is absent until the first exact NOTICE line is scanned.
File offsets are persisted in `--state-file`, so restarts do not recount lines
(the first run backfills existing files). If you also run a log pipeline for
search/dashboards (Loki/Promtail, Vector, Fluent Bit, Alloy), keep its queries
separate from these Prometheus counters; examples for log-platform search:

```logql
{unit="pgrust"} |= "all server processes terminated; reinitializing"
{unit="pgrust"} |= "page verification failed, calculated checksum"
{unit="pgrust"} |= "canceling the statement holding the most memory"
```

### 4.3 SQL for key stats

Use `deploy/monitoring/queries.sql` directly:

```bash
psql -X -h /run/pgrust -p 5432 -U postgres -d postgres \
  -v ON_ERROR_STOP=1 -f deploy/monitoring/queries.sql
```

Sections 1–10 work with the shipped catalog (assuming privileges); section 9
(`pg_stat_statements`) requires the optional extension/preload; section 11
(memory broker/ladder views and `pgrust_memory_pool`) requires a superuser to
apply `scripts/memory-broker-views.sql` first. The W229 `pgrust_memory_pool_*`
exporter metrics/dashboard row require the same optional view; apply it before
expecting pool samples. Key one-liners:

```sql
-- Sessions by state
SELECT COALESCE(state,'background') AS state, count(*)
FROM pg_stat_activity GROUP BY 1 ORDER BY 2 DESC;

-- Admission gate waiters and Gravity memory waits
SELECT wait_event_type, wait_event, count(*) AS sessions
FROM pg_stat_activity
WHERE wait_event_type = 'Extension'
GROUP BY 1,2 ORDER BY 3 DESC;

-- Long-active queries (replace 60s threshold as needed)
SELECT pid, usename, datname, state, wait_event_type, wait_event,
       EXTRACT(EPOCH FROM (now() - query_start))::numeric(12,1) AS runtime_s,
       substr(query, 1, 200) AS query
FROM pg_stat_activity
WHERE state = 'active' AND query_start IS NOT NULL
  AND pid <> pg_backend_pid()
  AND now() - query_start > interval '60 seconds'
ORDER BY query_start ASC;

-- Database health counters
SELECT datname, numbackends, xact_commit, xact_rollback, deadlocks,
       temp_files, temp_bytes, checksum_failures, checksum_last_failure
FROM pg_stat_database ORDER BY datname;

-- Checkpoint/WAL/archiver snapshot
SELECT num_timed, num_requested, num_done, write_time, sync_time, buffers_written
FROM pg_stat_checkpointer;
SELECT wal_records, wal_fpi, wal_bytes, wal_buffers_full FROM pg_stat_wal;
SELECT archived_count, failed_count, last_archived_time, last_failed_time,
       current_setting('archive_mode') AS archive_mode
FROM pg_stat_archiver;

-- Primary replication lag (when standbys exist)
SELECT application_name, state, sent_lsn, replay_lsn,
       EXTRACT(EPOCH FROM replay_lag) AS replay_lag_s
FROM pg_stat_replication ORDER BY application_name;
```

Do not dump `pg_stat_wal_receiver.conninfo` (may include passwords). For a
monitoring role, grant `pg_read_all_stats` (or use `postgres` over the local
socket) so replication details and full activity/wait fields are visible;
`pg_stat_activity.query` of other users is restricted without it.

---

## 5. Dashboards: shipped dashboard, provisioning, and layout recommendation

### 5.1 Shipped dashboard (W217, W229 memory pool)

`deploy/monitoring/dashboards/pgrust-overview.json` implements the core
observability rows for one or more instances. Details live in
`deploy/monitoring/dashboards/README.md`; summary:

- **UID/title/tags:** `pgrust-overview`, `pgrust Observability Overview`,
  tags `pgrust`, `postgres`, `observability`, `metrics`; Grafana
  `schemaVersion` 39 (7 rows + 60 `stat`/`timeseries` panels, 112 PromQL
  targets after W257). No secrets, placeholder credentials, hardcoded datasource uid,
  or raw SQL/log bodies.
- **Template variables:** `datasource` (Prometheus datasource picker,
  referenced as `${datasource}` on every panel/target/query variable), `job`
  (default `pgrust`), `instance` (multi/All), `node_job` (default `node`),
  `node_instance` (multi/All), `aux_job` (default `pgrust-aux`; set to `node`
  for aux-bridge textfile deployments), `aux_instance` (multi/All),
  `mountpoint` (default `/var/lib/pgrust`). These defaults match the scrape
  examples in `deploy/monitoring/README.md` §2 and §3.5.
- **Panel/metric coverage:**
  - **Status & availability:** `up{job="pgrust"}`, watcher
    `pgrust_healthcheck_exit_code`, `pgrust_instance_aux_up`/`ready`/`fenced`/
    `crash_restart`, `node_systemd_unit_state{name="pgrust.service",state="failed"}`.
  - **Instance aux (mTLS `/metrics` or bridge):** all 36 native
    `pgrust_instance_aux_*` gauges from
    `crates/backend/postmaster/instaux/src/metrics.rs` (probes, flags, role/
    state/identity/epoch/term/timeline/liveness seq/age/wedged, connections,
    data/wal disk bytes + budget, lag bytes/ms, TLS expiry) plus optional
    W257 HA lease gauges (`ha_lease_valid`, `_remaining_ms`,
    `_wall_remaining_ms`, `_term`, `_epoch`, `_role_info`, `_block_info`;
    emitted only when `pgrust.ha_lease_file` is set) and bridge-only
    `last_success_timestamp_seconds`/`scrape_timestamp_seconds`.
  - **SQL contract (`postgres_exporter`):** all 36 names from
    `postgres_exporter.yml`/`metrics_queries.sql` — the 10 alert-contract
    names (connections current/max + 80%/90%, admission gate waiters, active
    queries >60s, checksum failure increase, replication lag 30s/300s,
    streaming vs expected standbys, WAL receiver connected, WAL archiver
    failing) plus the 26 W229 diagnostic `pgrust_memory_pool_*` gauges.
  - **Hearth memory pool (W229, optional `pgrust_memory_pool` view):** pool
    bytes (claimed/warm_free/in_use_total/lazy_committed/resident/warm_target/
    moved_vmas), warm-free split by `part`, in-use top tags, pool/build/
    idle-tail flags (`1` on, `0` off), idle-tail release/work cumulative
    counters (`bytes_total`/`runs_total`/`cuts_total`/`defers_total`/
    `splits_total`/`stops_total`/`ns_total`/`max_ns`), allocator info label
    (`hearth`/`mimalloc`), resident sweep age, and warm-free share of claimed
    bytes. No alert rule/threshold contract; interpretation notes are in
    `deploy/monitoring/dashboards/README.md` §3 row 6.
  - **HA lease (W257, optional `pgrust.ha_lease_file`):** panels 66-67 show
    `/v1/status` `ext.ha_lease_*` (bridge) or native `/metrics` gauges:
    validity, remaining until local fence deadline (min monotonic/wall),
    wall-only remaining, term/epoch, role/block info labels. `valid=0` for 1m
    triggers `PgrustHALeaseInvalid`; `valid=1` with `remaining_ms<2000` for
    30s warns `PgrustHALeaseExpiring`. Series absent when HA is not
    configured.
  - **Watcher textfile (`node_exporter`):** all 26 watcher metrics
    (healthcheck exit code/history, watcher last-run age, crash/memory
    counters, admission queue depth/alias/active/waiters/total_wait_ms/
    observed age and timeout increase, slow-query increase, disk path
    present/used/free/total/inodes, TLS expiry days, backup/restore/PITR exit
    codes and success ages).
  - **Host capacity (`node_exporter`):** filesystem bytes/inodes used %
    (80%/90%), host memory used/available % (alerts at available <10%/<5%
    i.e. used >90%/>95%).
- **Expected alerts / symptoms:** panels carry thresholds matching
  `alerts.yml` where an alert exists (healthcheck 1/2, connections 80%/90%,
  disk/inodes 80%/90%, host memory 90%/95%, replication lag 30s/300s, TLS
  expiry 14d/3d, backup stale 26h, restore stale 8d, PITR stale 92d, slow
  queries >10/10m, crash/queue-timeout/archiver/checksum events, etc.).
  Alerts in `alerts.yml` remain the alerting source of truth; use §6 response
  steps when a panel/threshold turns red. Absent series (aux disabled, no
  standbys, no admission-stats NOTICE schedule, no drill reports, missing
  exporter/textfile) show "No data" rather than false zeros.
- **Provisioning / import:** copy
  `deploy/monitoring/dashboards/pgrust-overview.json` to
  `/var/lib/grafana/dashboards/pgrust/` and
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml` to
  `/etc/grafana/provisioning/dashboards/pgrust.yaml` (adjust paths); configure
  the Prometheus datasource separately in Grafana (keep credentials in your
  secrets manager, not in this repo/dashboard); reload Grafana. Manual UI
  import also works — choose the Prometheus datasource when prompted. See
  `deploy/monitoring/dashboards/README.md` §4.
- **Validation and limits:** `python3 scripts/ops/test_monitoring_dashboards.py`
  (plus `--self-test`/`--json`) validates statically: parsed JSON,
  schemaVersion/uid/title/tags, unique positive panel ids and non-overlapping
  24-column grid positions, target refIds/exprs, datasource/template-variable
  references, every metric/identifier in every expression against contracts
  parsed from `alerts.yml`, `postgres_exporter.yml`/`metrics_queries.sql`,
  `instaux/src/metrics.rs`, `pgrust_aux_bridge.py`, and
  `pgrust_metrics_watcher.py`, full 36/36/26/2 coverage (W257 native contract
  36 = 29 core + 7 optional HA lease), no secret-like
  keys/values, and optional `promtool check rules` over all expressions
  (explicit `SKIP` if local `promtool` is absent). W217/W229 ran this
  statically only; there was no live Grafana server/datasource provisioning
  or render/screenshot, no recording rules, no live postgres_exporter/
  Prometheus scrape of the W229 pool metrics, no extension/non-pool
  memory-broker dashboard panels (`budget`/`broker`/`ladder`/`settings`), and
  multi-host/clean-host/x86_64/hosted CI remain open. The Hearth memory-pool
  row is diagnostic only, does not reduce the ≤1 MB/conn floor
  (~1.08–1.26 MB/conn W123/W128), and under mimalloc the Hearth fields are
  zeros/off (mimalloc-specific fields remain limited).

### 5.2 Extended layout recommendation

For deployments that need more than the shipped dashboard, build one
dashboard per primary/standby instance with a `job="pgrust"` label and
host/cluster variables covering the rows below (the shipped dashboard covers
rows 1, 3, 4, 6, 8, 10, 11 in core form; remaining items need additional
queries/views). Suggested rows, top to bottom:

1. **Status strip** — `up{job="pgrust"}`, `pgrust_healthcheck_exit_code`,
   `pgrust_instance_aux_up`, `pgrust_instance_aux_ready`,
   `pgrust_instance_aux_fenced`, `pgrust_instance_aux_crash_restart`; version/
   build/uptime from `SELECT version()`, `pg_postmaster_start_time()`. Source:
   exporter, healthcheck textfile, opted-in aux native `/metrics` scrape or
   aux bridge textfile.
2. **Crashes & restarts** — rate of `pgrust_crash_log_events_total` (or backup:
   increase over 15m/1h) and latest supervisor crash artifact timestamp; table
   of recent crash JSON fields summarized by a small exporter is optional.
3. **Capacity** — filesystem used % and free bytes/inodes for PGDATA, `pg_wal`,
   log and artifact directories (node_exporter or healthcheck/instaux disk
   fields); `wal_budget_bytes`/WAL directory usage from instaux if enabled.
4. **Connections & admission** — sessions by `pg_stat_activity.state`,
   connections current/max %, admission-gate waiters (`Extension/
   MaxActiveQueries`), connection queue depth and timeout rate
   (`pgrust_connection_queue_depth` from watcher parsing scheduled
   `pgrust: admission stats` NOTICE lines; `pgrust_connection_queue_timeouts_total`
   from logs), active queries count, latest `pgrust_admission_active_queries`.
5. **Query activity** — sessions by `wait_event_type/wait_event` (top 10),
   active query runtime p50/p95/max, long-running count >60s, idle-in-tx count
   and max age; optional top queries table from `pg_stat_statements`.
6. **Memory** — host/cgroup memory used and available; memory watchdog tier
   events by tier (`pgrust_memory_watchdog_tier_events_total`), governor
   refusals, cancel events; charts from memory broker views if applied
   (`pgrust_memory_budget.b_bytes/free_b_bytes/unattributed_bytes`,
   `pgrust_memory_broker.current_bytes` by consumer, ladder waits/cancels).
7. **WAL, checkpoint, IO** — rates of `pg_stat_wal` (wal_bytes, wal_records,
   wal_buffers_full), checkpoint counts/times and buffers written
   (`pg_stat_checkpointer`), `pg_stat_io` read/write/fsync time by backend/object
   (with `track_io_timing=on`), `pg_stat_bgwriter.buffers_alloc`, SLRU activity.
8. **Archiver & replication** — `pg_stat_archiver` last success/failure age and
   failed count; `pg_stat_replication` lag per application/state and
   `pg_stat_replication` row count vs expected; standby `pg_stat_wal_receiver`
   status and LSN diff; replication slot active/retained status.
9. **Database reliability** — per-database commit/rollback rates, deadlocks,
   temp files/bytes, sessions abandoned/fatal/killed, `checksum_failures` delta
   (alert threshold 0), and last `checksum_last_failure` age.
10. **Slow queries & logs** — slow query log event rate, longest active query;
    log line error-severity rate by pipeline (if log aggregation is available);
    never display raw SQL text with credentials/literals on shared screens.
11. **TLS & backup/restore** — days until certificate expiry per `cert` label
    (`pgrust_tls_cert_expiry_timestamp_seconds{cert="server|aux"}` from watcher
    `--tls-cert`, or `pgrust_instance_aux_tls_not_after_timestamp_seconds` from
    the aux bridge), backup last success age/exit code, restore and PITR drill
    last success age/exit code (from watcher report metrics).

Use `increase()`/`rate()` on counters (not raw counter values) and make
`stats_reset` visible or reset dashboards when stats are reset.

---

## 6. Alerting and response steps

`deploy/monitoring/alerts.yml` defines rule groups for availability, crash
recovery, disk/inodes, memory, connections, reliability (checksum/archive/
replication), backup/restore, TLS, and slow queries. Load it with your
Prometheus-compatible rules engine (`promtool check rules
deploy/monitoring/alerts.yml` if Prometheus tooling is available). Rules are
only active when their **contract metrics** exist; check the header of
`alerts.yml` and `deploy/monitoring/README.md` for the metric-to-source map.
All rules have a shipped concrete source (postgres_exporter/node_exporter,
watcher, or the opt-in aux bridge); see §8.3 for deployment/freshness
requirements of the two bridged sources.

Response playbooks:

### Server down / unhealthy / failed unit (`PgrustInstanceDown`,
`PgrustHealthcheckUnhealthy`, `PgrustSystemdUnitFailed`)

1. Confirm whether only the exporter/scrape is down or the server itself:
   run `healthcheck.sh` locally (as `postgres`) over the socket. Check
   `systemctl status pgrust`, `journalctl -u pgrust -n 200`, supervisor
   `current.log`/`supervisor.log`, and `pgrep -af postgres`.
2. If the unit hit the start limit (`StartLimitBurst=10` in 300 s), stop
   restart loops before fixing the cause (`systemctl stop pgrust`), then
   `systemctl reset-failed pgrust` only after the fix (operations §6/§11).
3. Preserve evidence first (§7): newest crash JSON, logs, `dmesg -T | tail`,
   core if enabled. Check disk/inodes and memory/OOM before restarting.
4. Do not delete WAL/data/lock files to force startup. If data files are
   damaged, follow backup/restore (`docs/runbooks/backup-restore-pitr.md`); do
   not start a second server on the same data directory/port/socket.

### Crash restart logged / aux reports `crash_restart`
(`PgrustCrashRestartLogged`, `PgrustAuxReportsCrashRestart`)

1. Treat as a crash bug unless an operator/SIGKILL/OOM is known. Stop the
   external restart loop long enough to collect:
   newest `<artifact-dir>/crash-*.json`, `crashes.jsonl` tail,
   `last_log_path`/`current.log`, `journalctl -u pgrust` around the crash,
   `dmesg -T` OOM/hardware lines, and core (`coredumpctl info` or configured
   core path). Enable cores per operations §7 only when storage permits.
2. Distinguish internal postmaster restarts (`all server processes terminated;
   reinitializing` with top-level PID unchanged) from external systemd/supervisor
   restarts (crash JSON/unit restart). Repeated internal restarts are serious:
   reduce traffic/reproduce on a copy and report with artifacts.
3. Check stack/env baseline (`RUST_MIN_STACK=33554432`, `LimitSTACK=65520K`,
   `max_stack_depth=60000`, `io_method=sync`) and recent binary/config changes.
4. Only restart normally after the cause is understood/mitigated; verify
   `healthcheck.sh` healthy and watch `ready` probe/logs for recurrence.

### Disk >80% / >90% / inodes high (`PgrustDiskSpaceHigh`,
`PgrustDiskSpaceCritical`, `PgrustInodesHigh`, `PgrustInodesCritical`)

1. Identify the filesystem and growth source: `df -h`, `df -i`,
   `du -sh /var/lib/pgrust/* /var/log/pgrust /var/lib/pgrust/pg_wal`,
   `ls -lt` crash artifacts/cores, `pg_stat_archiver` failures.
2. Free only safe space: rotate/remove old rotated logs/artifacts/cores;
   fix WAL archiving if archived WAL is accumulating; expand the volume.
   Never `rm` live WAL/data files or `pg_wal` directories.
3. Watch for `No space left on device` errors and crash loops; stop writes/load
   before the filesystem hits 100%, and verify backups remain intact.

### Backup failed/stale or restore/PITR drill failed/stale (`PgrustBackupFailed`,
`PgrustBackupStale`, `PgrustRestoreDrillFailed`, `PgrustRestoreDrillStale`,
`PgrustPITRDrillFailed`, `PgrustPITRDrillStale`)

1. These rules are fed by `pgrust_metrics_watcher.sh` parsing report files
   written by the operator's backup/drill wrapper (`EXIT_CODE=N` plus the
   scripts' `backup complete:`, `RESTORE_DRILL_OK`, `PITR_DRILL_OK` markers).
   If no report path is configured or seen, the metric is absent and the rule
   stays silent — check `deploy/monitoring/README.md` §3.4 first when a drill
   alert never fires.
2. Check the backup job log, destination free space/credentials, and whether the
   last verified backup exists. Preserve the failed run's log.
3. Re-run the dump/restore drill against native PostgreSQL 18 on a disposable
   instance (`scripts/ops/restore_drill.sh` / `pitr_drill.sh`); record RTO/RPO
   and restore verification (use official PostgreSQL 18 client tools as
   documented in `docs/runbooks/backup-restore-pitr.md`).
4. Do not assume a fresh dump is recoverable until a restore drill succeeds;
   escalate data-safety risk if two consecutive runs fail.

### Replication lag / broken / WAL receiver down (`PgrustReplicationLagHigh`,
`PgrustReplicationLagCritical`, `PgrustReplicationBroken`,
`PgrustWalReceiverDown`)

1. Only applicable if a standby is configured (G3 replication hardening is
   pending). On primary run `queries.sql` §7 (`pg_stat_replication`,
   `pg_replication_slots`); on standby inspect `pg_stat_wal_receiver` status and
   logs **without printing `conninfo`**.
2. Check primary WAL generation, network throughput/latency, standby disk/CPU,
   recovery conflicts, and active replication slots (`wal_status`,
   `safe_wal_size`, `inactive_since`).
3. If lag is unbounded or receiver is down, protect primary availability (WAL
   retention/slot `max_slot_wal_keep_size`) and decide failover only per the
   replication runbook (W6/G3). Preserve `pg_stat_*` snapshots and logs.

### High connections / admission wait / queue timeouts
(`PgrustConnectionsHigh`, `PgrustConnectionsCritical`,
`PgrustAdmissionGateWaiting`, `PgrustConnectionQueueWaiting`,
`PgrustConnectionQueueTimeouts`)

1. Query `pg_stat_activity` by state/application/user; find idle-in-transaction
   sessions and long active transactions (`queries.sql` §2). Run
   `psql -c 'pgrust: admission stats'` to read gate/queue counters.
2. Check for connection leaks/retry storms, pooler misconfiguration, or
   `max_active_queries`/`connection_queue_size`/`connection_queue_timeout`
   settings. Terminate only confirmed leaked/idle sessions
   (`pg_terminate_backend`), preferably after capturing evidence.
3. Protect reserved slots (`superuser_reserved_connections`); avoid raising
   `max_connections` beyond memory/fd (`LimitNOFILE`) capacity without
   measuring per-connection memory.

### Memory pressure / governor refusals / cancellation
(`PgrustMemoryPressure`, `PgrustMemoryPressureCritical`,
`PgrustMemoryGovernorRefusing`, `PgrustMemoryQueryCanceled`,
`PgrustHostMemoryLow`, `PgrustHostMemoryCritical`)

1. Read the memory watchdog log lines (tier, limit source, RSS/cgroup/accounted
   details) and note `pgrust.memory_watchdog_limit`,
   `pgrust.memory_watchdog_threshold`, `pgrust.memory_cancel_threshold`,
   `pgrust.memory_target`, `pgrust.statement_mem_limit` values.
2. If optional views are installed, query `pgrust_memory_budget`,
   `pgrust_memory_broker`, `pgrust_memory_accounts`, `pgrust_memory_ladder`,
   `pgrust_memory_pool` and `pgrust_memory_settings` (`queries.sql` §11);
   otherwise inspect top statements via `pg_stat_activity`/
   `pg_stat_statements` and `pgrust: memctx` (including its `memctx: pool`
   lines) for a backend.
3. Reduce concurrency/large sorts/hash loads, adjust `work_mem` or admission
   limits, and verify the container/cgroup (`memory.max` vs actual host memory)
   so the watchdog limit matches the intended budget. Capture watchdog lines
   before/after incident for bug reports; do not disable the watchdog in
   production.

### Checksum failures (`PgrustChecksumFailure`)

1. Confirm `checksum_failures` increased in `pg_stat_database` and correlate
   with log lines `page verification failed, calculated checksum ...` /
   `invalid page in block ... of relation ...`.
2. Treat as storage corruption until disproven: preserve logs and affected
   relation/block names, check `dmesg` for I/O/storage errors, stop writes if
   corruption is spreading, and verify `ignore_checksum_failure` remains off.
3. Restore/recover from a verified backup/PITR (see
   `docs/runbooks/backup-restore-pitr.md`; use official PostgreSQL 18 tools).
   Do not run destructive checksum-zeroing tools casually.

### Slow queries / long-running queries (`PgrustSlowQueriesLogged`,
`PgrustLongRunningQueries`)

1. Inspect slow log lines (`duration: N ms  statement: ...`), active queries and
   wait events (`queries.sql` §2), and optional `pg_stat_statements` top
   queries (§9). Capture `EXPLAIN (ANALYZE, BUFFERS, VERBOSE)` / `EXPLAIN
   (FORMAT JSON)` for representative statements (remember `ANALYZE` executes
   the statement; use a copy or read-only statement).
2. Check lock waits (`log_lock_waits`), temp file spills (`log_temp_files`,
   `pg_stat_database.temp_bytes`), memory waits, and plan regressions. Tune
   indexes/queries or set `statement_timeout`/`idle_in_transaction_session_timeout`
   only with application agreement. Slow query logging can expose SQL text;
   restrict log access.

### TLS certificate expiring/expired (`PgrustTLSCertExpiringSoon`,
`PgrustTLSCertExpiringCritical`)

1. Check expiry with `openssl x509 -in <cert> -noout -dates -subject
   -issuer`; identify whether `cert="server"` (`ssl_cert_file`) or `cert="aux"`
   (`pgrust.instance_aux_cert_file`) is affected. The watcher emits
   `pgrust_tls_cert_expiry_timestamp_seconds{cert}` for each `--tls-cert
   NAME=PATH` it is given; a value of `0` means the file was unreadable or
   `openssl` failed (also critical).
2. Renew/replace the certificate and key per the security baseline
   (`docs/security/`, `deploy/security/`), keep permissions/ownership (key
   readable only by `postgres`), and reload/restart as required
   (`pgrust.instance_aux` supports `POST /v1/tls/reload` admin endpoint; server
   TLS uses SIGHUP reload where supported).
3. Verify with `/v1/status` `tls.*.not_after` (or `healthcheck.sh --ssl-cert`)
   and a fresh TLS connection.

### WAL archiver failing (`PgrustWalArchiverFailing`)

1. Check `archive_mode`, `archive_command`, destination path/permissions/space,
   and log lines `archive command failed ...` / `archive command was terminated
   by signal ...`.
2. Fix the archive command/destination; watch WAL directory growth and disk
   alerts; confirm `pg_stat_archiver.last_archived_time` advances. Do not
   disable archiving to clear the alert without an explicit retention decision.

### Instance aux not ready / fenced (`PgrustInstanceAuxNotReady`,
`PgrustInstanceFenced`)

1. Check the bridge metric `pgrust_instance_aux_up`/`ready` and its stderr
   (`journalctl -u pgrust-aux-bridge.service` if using the example timer) for
   the failure stage (`connection`, `http_status`, `parse`, `tls_config`);
   `up 0`/`ready 0` can mean the aux process is down, certs/CA are rejected,
   or a scrape failed. Then `curl` `/v1/status` with the client cert; inspect
   `probes.ready.reason`, `fenced`/`fence_reason`, `crash_restart`,
   `liveness.write_wedged`, `liveness.commit_age_ms`, `disk.*.avail_bytes`,
   `lag.*`.
2. If fenced, follow the lifecycle controller/fencing procedure; do not
   manually delete the state file (`pgrust_instance_aux.state`) or fence
   metadata without understanding epoch/term. If ready fails due to writes
   wedged/commit age, investigate disk/WAL stall before restarting.

### HA lease invalid/expiring (`PgrustHALeaseInvalid`, `PgrustHALeaseExpiring`)

1. Confirm HA is intended on this instance (`pgrust.ha_lease_file` set); the
   `pgrust_instance_aux_ha_lease_*` series are absent otherwise.
2. Check `ext.ha_lease_block` / `block_info` (`ok`, `ha_lease_expired`,
   `ha_lease_missing`, `ha_lease_invalid`, `ha_lease_term_stale`,
   `ha_lease_within_margin`, or `ha_lease_role_standby`) and `/v1/status`
   `fence_reason`; inspect `pgrust-ha` supervisor logs, etcd quorum, lease
   state file mode/owner/content age (`updated_unix_ms`), and
   `pgrust-ha status`/`check` output. Do not hand-edit the lease file or
   bypass fencing; a primary that fences itself requires controller
   unfence/promote with higher term/epoch per `ha-production-deployment.md`.
3. Expiring warnings with `valid=1` mean renewals are late or clock freshness
   is off: check supervisor etcd latency/quorum, fencing runs blocking renewal,
   host clock/NTP, and the W256 dual monotonic/wall deadline gate.

---

## 7. Capturing evidence for bug reports

Capture and attach a redacted bundle; keep timestamps in UTC, note the exact
build/commit, and record whether stock PostgreSQL 18 reproduces the behavior.
Never include passwords, `PGPASSWORD`, `.pgpass`, full `pg_stat_wal_receiver.
conninfo`, TLS private keys, or unsanitized SQL with sensitive literals.

1. **Identity and environment**

   ```bash
   /opt/pgrust/bin/postgres --version
   psql -X -h /run/pgrust -p 5432 -U postgres -d postgres -c 'SELECT version();'
   uname -a
   systemctl show pgrust -p MainPID,ExecMainStatus,ExecMainSignal,Restart,NRestarts,LimitSTACK,LimitNOFILE,TasksMax,OOMScoreAdjust,NoNewPrivileges
   systemctl status pgrust --no-pager
   # If not systemd:
   ps -ef | grep '[p]ostgres'
   ulimit -a
   cat /proc/$(pgrep -x postgres | head -1)/status 2>/dev/null | grep -E 'Threads|VmRSS|VmHWM'
   ```

   Include `PGRUST_PGSHAREDIR`/install layout and pgrust GUCs from `queries.sql`
   §10 (`pg_settings` subset). `SELECT version()` includes the build commit.

2. **Logs and crash artifacts**

   ```bash
   journalctl -u pgrust --since '30 min ago' --no-pager > pgrust-journal.txt
   # or supervisor:
   ls -lt /var/log/pgrust/
   cp -a /var/log/pgrust/current.log pgrust-current.log
   cp -a /var/log/pgrust/supervisor.log pgrust-supervisor.log
   # Crash records (preserve newest; do not delete while investigating):
   ls -lt <artifact-dir>/crash-*.json | head
   cp -a "$(ls -t <artifact-dir>/crash-*.json | head -1)" pgrust-crash.json
   tail -n 50 <artifact-dir>/crashes.jsonl > pgrust-crashes-tail.jsonl
   # Core dumps / OOM evidence:
   dmesg -T | tail -n 200 > dmesg-tail.txt
   coredumpctl list pgrust 2>/dev/null; coredumpctl info <pid> 2>/dev/null
   cat /proc/sys/kernel/core_pattern
   ```

   If `logging_collector=on`, record `current_logfiles` and collect the matching
   stderr/csvlog/jsonlog files. Note `log_line_prefix` and `log_timezone`.

3. **SQL evidence** (read-only unless noted)

   - Run `deploy/monitoring/queries.sql` sections relevant to the symptom and
     save output with headers (`psql -X -e` or redirect).
   - Active/waiting sessions: `SELECT * FROM pg_stat_activity` filtered to
     active/long/idle-in-transaction; include `wait_event_type`, `wait_event`,
     `query_start`, `state_change`, `application_name`, `backend_type`.
   - Counters: `pg_stat_database`, `pg_stat_wal`, `pg_stat_checkpointer`,
     `pg_stat_bgwriter`, `pg_stat_archiver`, `pg_stat_io`, `pg_stat_replication`,
     `pg_stat_wal_receiver` (omit `conninfo`).
   - Memory: watchdog lines; if the views are installed, `pgrust_memory_budget`,
     `pgrust_memory_broker`, `pgrust_memory_accounts`, `pgrust_memory_ladder`;
     for a specific backend as superuser `psql -c 'pgrust: memctx'`.
   - Plans: `EXPLAIN (ANALYZE, BUFFERS, VERBOSE) <query>` or `EXPLAIN (FORMAT
     JSON) <query>`; for planner/optimizer bugs also `EXPLAIN (VERBOSE,
     COSTS)` without `ANALYZE` if the statement modifies data.
   - Slow queries: if `pg_stat_statements` is available, include top rows and
     `pg_stat_statements_info`; otherwise the slow log excerpt.

4. **Reproduction details**

   Minimal SQL/schema/data or workload generator, concurrency and timing,
   client/driver and pgrust version, relevant `SHOW` values (`work_mem`,
   `max_active_queries`, `connection_queue_*`, memory knobs, `io_method`,
   `max_stack_depth`), and whether the issue reproduces on a copy/stock
   PostgreSQL 18. Archive logs, artifacts, query output, and config snapshots
   together (e.g. `tar czf pgrust-evidence-<UTC>.tgz <bundle>`), after
   redacting secrets.

---

## 8. Exporter and watcher layer (`deploy/monitoring/`)

The W5 monitoring baseline now includes the exporter/wrapper layer that feeds
the `pgrust_*` contract metrics. Full deployment commands, Prometheus scrape
config, report-wrapper examples, and the per-alert source table live in
`deploy/monitoring/README.md`; this section summarizes the runbook contract.

### 8.1 `postgres_exporter.yml` (SQL-backed metrics)

`deploy/monitoring/postgres_exporter.yml` is a `postgres_exporter` custom-query
file passed with `--extend.query-path` (legacy/deprecated upstream option but
still supported in v0.11.x and live-tested in v0.21.1 on 2026-12-22; it is
**not** the `--config.file` auth YAML).
Metric names are `<query_key>_<column>` with the first `pg` in the key replaced
by `--metric-prefix` (keep the default `pg`); every key starts with `pgrust_`,
so exposed names match `alerts.yml` exactly. `metrics_queries.sql` contains the
same read-only SQL for manual verification.

| Metric | Query / alert |
|---|---|
| `pgrust_connections_current`, `pgrust_connections_max` | `pg_stat_activity` client backends, `max_connections` → `PgrustConnectionsHigh/Critical` |
| `pgrust_admission_gate_waiters` | `pg_stat_activity` `Extension/MaxActiveQueries` → `PgrustAdmissionGateWaiting` |
| `pgrust_active_queries_over_60s` | active client queries >60s → `PgrustLongRunningQueries` |
| `pgrust_checksum_failures_total{datname}` | `pg_stat_database.checksum_failures` (NULL skipped) → `PgrustChecksumFailure` |
| `pgrust_replication_lag_seconds{application_name}` | max `pg_stat_replication.replay_lag` per app → `PgrustReplicationLagHigh/Critical` |
| `pgrust_replication_streaming_standbys`, `pgrust_replication_expected_standbys` | streaming count vs YAML literal (0 disables) → `PgrustReplicationBroken` |
| `pgrust_wal_receiver_connected` | standby-only `pg_stat_wal_receiver.status='streaming'` → `PgrustWalReceiverDown` |
| `pgrust_wal_archiver_failing` | `pg_stat_archiver` vs `archive_mode` → `PgrustWalArchiverFailing` |

Grant the exporter role `pg_read_all_stats` (or connect as `postgres` over the
local socket). `pg_stat_wal_receiver.conninfo` is never selected. In
`postgres_exporter` 0.21.1 select the role with `--datasource.user-file`
(alone, the URI defaults to the exporter OS user, e.g. `nobody` in the
container image) and use `--datasource.pass-file`/peer auth, not credentials
in argv; `--datasource.uri` is `host:port/dbname` (no `postgresql://` scheme).
Confirm the custom query file loaded via
`pg_exporter_user_queries_load_error{filename="..."} == 0`. Keep the
Prometheus scrape job named `pgrust` so `PgrustInstanceDown`'s
`up{job="pgrust"}` matches.

### 8.2 `pgrust_metrics_watcher.sh` (textfile metrics)

`deploy/monitoring/pgrust_metrics_watcher.sh` launches
`pgrust_metrics_watcher.py` (Python 3 stdlib; optional `openssl`/`journalctl`).
It writes a Prometheus textfile atomically (temp file + `os.replace`) for the
`node_exporter` textfile collector (`--collector.textfile.directory`). Flags:
`--once`, `--interval SEC` (default 30), `--output FILE`, `--state-file FILE`,
`--data-dir`, `--log-dir`, `--artifact-dir`, repeatable `--disk-path`,
`--report-dir`, explicit `--backup-report`/`--restore-drill-report`/
`--pitr-drill-report`, repeatable `--healthcheck-arg`, `--healthcheck-script`,
`--healthcheck-timeout`, `--no-healthcheck`, repeatable `--tls-cert NAME=PATH`,
and repeatable `--journal-unit UNIT`. `deploy/monitoring/pgrust-watcher.service`
+ `.timer` are a 30s oneshot systemd example.

Signals and output:

- **Crash/log counters:** parses `<artifact-dir>/crashes.jsonl`, supervisor and
  server `*.log` files (deduping the `current.log` symlink by inode), and
  optional `journalctl -u UNIT --cursor-file`. Emits
  `pgrust_crash_log_events_total{source}`, memory watchdog tier / governor /
  cancel counters, `pgrust_slow_query_log_events_total{source}`, and
  `pgrust_connection_queue_timeouts_total{source}`. File offsets (inode/device
  + byte offset) and journal cursor persist in `--state-file`, so restarts do
  not double count; first run backfills existing files, missing files are
  skipped, and truncation/rotation resets that file's offset. Only complete
  newline-terminated lines are counted.
- **Admission stats gauges:** parses the exact `admission stats:
  max_active_queries active=N waiters=N total_waits=N total_wait_ms=N |
  connection_queue queued=N total_queued=N served=N timeouts=N hangups=N`
  NOTICE line emitted by `psql -c 'pgrust: admission stats'` and emits
  `pgrust_connection_queue_depth` (queued; `PgrustConnectionQueueWaiting`),
  `pgrust_admission_queue_depth` (alias of the same value),
  `pgrust_admission_active_queries`, `pgrust_admission_stats_waiters`,
  `pgrust_admission_stats_total_wait_ms`, and
  `pgrust_admission_stats_observed_timestamp_seconds`. Latest values persist
  in state; absent until an operator schedules the read-only command into
  `--log-dir`/journal (`deploy/monitoring/README.md` §3.6).
- **Drill reports:** parses operator-written report files for
  `backup_logical.sh` (`backup complete:` / `.meta` timestamp), an
  `EXIT_CODE=N` wrapper line, and `restore_drill.sh` (`RESTORE_DRILL_OK`) /
  `pitr_drill.sh` (`PITR_DRILL_OK`), emitting `pgrust_backup_*`,
  `pgrust_restore_drill_*`, `pgrust_pitr_drill_*` exit codes and last-success
  timestamps. State preserves the last success across report rotation/failure;
  metrics are absent until a report is seen. See `deploy/monitoring/README.md`
  §3.4 for the wrapper snippets.
- **Healthcheck:** executes `healthcheck.sh --json` (plus configured args) and
  emits `pgrust_healthcheck_exit_code` (0/1/2/3; execution timeout/missing
  script reports 3). `--no-healthcheck` disables it.
- **TLS expiry:** `--tls-cert NAME=PATH` runs `openssl x509 -enddate` and emits
  `pgrust_tls_cert_expiry_timestamp_seconds{cert}`; unreadable/missing openssl
  emits 0 (intentionally trips the critical alert).
- **Disk:** `statvfs` on PGDATA, `pg_wal`, log dir, artifact dir, report dir,
  and `--disk-path` values emits `pgrust_disk_path_present{path}`,
  `pgrust_disk_used_percent{path}`, `pgrust_disk_free_bytes{path}`,
  `pgrust_disk_total_bytes{path}`, and `pgrust_disk_inodes_used_percent{path}`.
  `PgrustDiskSpace*/PgrustInodes*` rules still use `node_filesystem_*` from
  `node_exporter`; watcher disk metrics are auxiliary.
- **Liveness:** `pgrust_watcher_last_run_timestamp_seconds`.

The watcher never emits log line bodies, healthcheck detail text, DSNs,
certificate contents, or passwords.

### 8.3 Bridged sources and deployment requirements

All alert rules in `alerts.yml` now map to shipped sources; two require
explicit operator wiring (metrics stay absent and their alerts silent until
wired):

1. **Instance aux metrics (native mTLS `GET /metrics` or
   `deploy/monitoring/pgrust_aux_bridge.sh`/`.py`,
   `pgrust-aux-bridge.service`/`.timer`):** the native `/metrics` endpoint
   returns Prometheus text directly over the existing mTLS listener (read-only
   GET, same trusted-client-cert policy, non-GET 405); point Prometheus at
   `https://<aux-listen>/metrics` with `tls_config` CA/client cert (`deploy/monitoring/README.md`
   §3.5). The bridge remains for textfile/node_exporter deployments: it
   performs a read-only mTLS `GET /v1/status` and writes atomically:
   - `pgrust_instance_aux_up` (1 while answering/native or HTTP 200 + valid
     JSON/bridge, 0 on bridge failure)
   - `pgrust_instance_aux_ready` (`probes.ready.ok`; also 0 on bridge failure)
   - `pgrust_instance_aux_fenced` (`fenced`; omitted on bridge failure)
   - `pgrust_instance_aux_crash_restart` (`crash_restart`; omitted on failure)
   - optional HA lease gauges (only when `pgrust.ha_lease_file` is set):
     `pgrust_instance_aux_ha_lease_valid`, `_remaining_ms`,
     `_wall_remaining_ms`, `_term`, `_epoch`, `_role_info{role}`,
     `_block_info{block}` from `ext.ha_lease_*` (native `/metrics` emits the
     same gauges)
   - diagnostic gauges listed in §1.4 (`probes.{startup,live}.ok`, role/
     server_state info, identity info, liveness seq/source/commit age/
     write_wedged, sample_age_ms, epoch/term/timeline, disk data/wal
     total/avail/used + wal budget, lag bytes/ms, connections current/max, TLS
     `not_after` by cert; bridge-only last-success/scrape timestamps).

   Requires `pgrust.instance_aux=on` and the aux CA/client cert/key readable
   by the service user; configure the unit paths as in
   `deploy/monitoring/README.md` §3.5. Bridge `--once` exits non-zero on
   connection/TLS/HTTP 503/JSON parse failure; warnings log only stage and
   exception class. Never fetch mutating aux routes from monitoring. Null JSON
   fields are omitted; no response body/secrets are emitted.
2. **Connection queue depth (`pgrust_connection_queue_depth`):** no SQL view
   exists; only `psql -c 'pgrust: admission stats'` NOTICE output exposes live
   `queued=`. The watcher parses the exact NOTICE line from `*.log` in
   `--log-dir` or `journalctl --journal-unit` and emits
   `pgrust_connection_queue_depth` (alias `pgrust_admission_queue_depth`) plus
   `pgrust_admission_active_queries`,
   `pgrust_admission_stats_waiters`, `pgrust_admission_stats_total_wait_ms`,
   and `pgrust_admission_stats_observed_timestamp_seconds` (§8.2). Schedule
   the read-only command periodically into watched logs/journal (example cron
   in `deploy/monitoring/README.md` §3.6). The gauge is only as fresh as the
   last observed NOTICE; timeouts are separately counted from logs.

Everything else in `alerts.yml` maps to `postgres_exporter.yml`, the watcher,
or standard `node_exporter`/`up` metrics; see `deploy/monitoring/README.md` §4.

---

## 9. Known observability gaps (verified against this checkout)

### Verified present / usable

- Catalog views and `pg_stat_get_*` implementations listed in §1.1;
  `pgrust: admission stats` and `pgrust: memctx` debug commands; memory
  watchdog tier/cancel/governor log lines; admission gate wait events
  (`Extension/MaxActiveQueries`, `Extension/GravityMemory`); connection queue
  log lines.
- Optional `pgrust.instance_aux` mTLS HTTPS JSON status/probes
  (`/v1/status`, `/v1/role`, `/v1/probe/{startup,ready,live}`) with disk,
  connections, lag, liveness, config pending restart, and TLS expiry fields,
  plus the native read-only Prometheus text `GET /metrics` endpoint (same
  trusted-client-cert policy, no plaintext mode).
- Log destinations `stderr`/`syslog`/`csvlog`/`jsonlog` with `logging_collector`
  rotation; structured csvlog/jsonlog writers; supervisor crash JSON/JSONL and
  timestamped logs; systemd journald integration.
- Memory broker/ladder/budget SQL views via
  `scripts/memory-broker-views.sql` (on demand, superuser).
- Compiled-in contrib `pg_stat_statements` source and extension SQL under
  `crates/contrib/pg_stat_statements/`; `preload_contrib` GUC.
- `deploy/monitoring/healthcheck.sh`, `alerts.yml`, `queries.sql`,
  `postgres_exporter.yml`, `metrics_queries.sql`,
  `pgrust_metrics_watcher.sh`/`.py`, `pgrust-watcher.service`/`.timer`,
  `deploy/monitoring/dashboards/pgrust-overview.json`,
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml`,
  `deploy/monitoring/dashboards/README.md`,
  `deploy/monitoring/tests/test_dashboards.py`,
  `scripts/ops/test_monitoring_dashboards.py`,
  `deploy/monitoring/README.md`; `deploy/supervisor/pgrust-supervisor.sh`;
  `deploy/systemd/pgrust.service`.
- Backup/restore/PITR tooling (`scripts/ops/backup_logical.sh`,
  `restore_drill.sh`, `pitr_drill.sh`) and `docs/runbooks/backup-restore-pitr.md`;
  security/TLS baseline (`docs/security/`, `deploy/security/`, `SECURITY.md`).

### Missing / requires external component or future workstream

- **No always-on built-in Prometheus exporter or SQL-backed `/metrics`**;
  recording rules and optional `queries.sql` extension/memory-broker dashboard
  panels are not shipped. Grafana dashboard artifacts are shipped and
  statically validated (W217; `deploy/monitoring/dashboards/pgrust-overview.json`,
  provisioning example, README, validator), but live Grafana server/datasource
  provisioning, rendering/screenshot, and browser UI were not exercised. The
  opt-in `pgrust.instance_aux` listener
  serves a native read-only Prometheus text `GET /metrics` for
  `pgrust_instance_aux_*` gauges (W100), but it is off by default, requires
  configured mTLS server/client certificates, and does not export SQL-backed
  `pgrust_*` metrics. `postgres_exporter.yml` and the watcher must be run
  alongside externally installed `postgres_exporter` and `node_exporter`
  (textfile collector). `postgres_exporter --extend.query-path` is deprecated
  upstream (tested with 0.21.1 on 2026-12-22; live results in
  `docs/production/observability-live-results.md`); confirm the pinned exporter
  version still supports it. W178/W195 live validation covered a single
  loopback Docker primary (native `/metrics`, node_exporter textfile scrape,
  Alertmanager firing/resolved webhook, standby replication metrics); live
  Grafana dashboard rendering, multi-host/clean-host deployments, real
  notification receivers, and x86_64/hosted CI remain to verify in deployment.
  The W100 native
  `/metrics` endpoint has local Rust unit/compiled-e2e coverage and W178 live
  Prometheus 3.17.0 mTLS scrape evidence (26 gauges, stability window,
  rejection paths, default-off behavior; see
  `docs/production/observability-live-results.md`). W178 also live-validated
  healthcheck (healthy and exit 2 after stop), watcher output,
  `postgres_exporter` custom queries ingested by Prometheus, and promtool unit
  tests for all 39 alert rules at that time (41 rules after W257, validated
  locally with promtool 3.17.0 `check rules` and `test rules`).
- **No default HTTP health endpoint.** Cross-reference:
  `docs/runbooks/operations.md` §9 states there is no built-in HTTP health
  endpoint; that is true for default config. `pgrust.instance_aux` is opt-in,
  requires restart, mTLS cert/key/CA, and is JSON-only (not a plain
  unauthenticated health route). `/v1/probe/live` is effectively an aux
  listener liveness check (always ok in current `probes.rs`); prefer `ready` or
  `healthcheck.sh`.
- **Backup/restore drill runbook and tooling are present**
  (`docs/runbooks/backup-restore-pitr.md`, `scripts/ops/backup_logical.sh`,
  `restore_drill.sh`, `pitr_drill.sh`). The watcher can ingest operator report
  files (see `deploy/monitoring/README.md`), but there is no built-in backup
  schedule; without configured report files backup/restore/PITR metrics are
  absent. pgrust-side PITR is gated/experimental and no live drill result is
  recorded in this checkout.
- **Security/TLS templates are present** (`SECURITY.md`,
  `docs/security/hardening.md`, `docs/security/threat-model.md`,
  `deploy/security/`); certificate rotation/reload procedure and template
  validation still require a live deployment rehearsal. `ssl` defaults off, and
  `pg_stat_ssl` does not expose certificate expiry (use `healthcheck.sh
  --ssl-cert`, the watcher `--tls-cert`, or instance aux `tls.*`).
- **Instance aux metrics require opt-in mTLS deployment.** Either scrape the
  native `GET /metrics` endpoint directly with Prometheus `tls_config` client
  certificates or run the shipped `pgrust_aux_bridge.sh`/
  `pgrust-aux-bridge.service` (read-only `/v1/status` GET → textfile); both
  need `pgrust.instance_aux=on`, server cert/key/CA, and a monitoring client
  cert/key. If aux is disabled or neither scrape nor bridge timer is enabled,
  `pgrust_instance_aux_*` metrics are absent and aux alerts stay silent. The
  native endpoint omits bridge-only state timestamps; `up` is 1 while it
  answers and Prometheus records scrape-level `up`/time. Its
  `tls.*.not_after` gauges are diagnostic; alerts use
  `pgrust_tls_cert_expiry_timestamp_seconds` from watcher `--tls-cert`. The
  shipped W217 dashboard includes both the watcher TLS expiry panel and an
  aux `pgrust_instance_aux_tls_not_after_timestamp_seconds` panel.
- **Connection queue depth is log-bridged, not SQL-backed.** No SQL view;
  only `pgrust: admission stats` output has live `queued=`. The watcher parses
  that exact NOTICE line into `pgrust_connection_queue_depth`; the metric is
  absent unless the read-only command is scheduled into watched logs/journal,
  and is only as fresh as the last observed line
  (`pgrust_admission_stats_observed_timestamp_seconds`). Timeouts are counted
  from logs by the watcher.
- **Watcher scan scope/caveats:** scans only `*.log` directly in `--log-dir`
  (rotated/compressed files excluded) and optional `journalctl` cursor;
  substring patterns are exact; first run backfills existing files and deleting
  state re-scans; enabling both file logs and journal double-counts across
  `source` labels. Backup success timestamps come from `<dump>.meta` when
  available, else report mtime.
- **TLS checks need `openssl`.** Missing `openssl` or unreadable cert emits
  expiry 0 (trips critical). `ssl` defaults off; `pg_stat_ssl` shows
  ciphers/sessions only, not expiry. Renewal/reload remains operator procedure
  per `docs/security/` and `deploy/security/`.
- **No native PostgreSQL server utility suite**: no `pg_ctl`, `pg_isready`,
  `pg_dump`, `pg_restore`, `pg_basebackup`, `pg_verifybackup`, `pg_upgrade`,
  `pg_rewind`, or `pg_checksums` (per `docs/production/GOALS.md` and repo
  binaries); release tarball README lists `postgres`, `initdb`, and `psql`.
  Use `healthcheck.sh` (SQL) instead of `pg_isready`; use official PostgreSQL 18
  client tools where the backup/restore runbook specifies.
- **`pg_stat_statements` is optional and build/share dependent**: it requires
  `preload_contrib = 'pg_stat_statements'` (restart), `CREATE EXTENSION`, and
  staged extension files in `share/extension`; minimal/dev or dist binaries may
  not include them. Verify `pg_available_extensions` before relying on it.
  No alert depends on it.
- **Memory broker/ladder/pool views are not shipped in the catalog**; a
  superuser must apply `scripts/memory-broker-views.sql` (drops/recreates
  views). The W229 `pgrust_memory_pool_*` exporter queries and dashboard row
  therefore stay absent/erroring until the view is applied; they are
  diagnostic gauges only (no new alert rules) and were statically validated
  only (no live scrape in W229). The memory watchdog logs remain available
  without those views. `pgrust.memory_
  ledger_v2`, `memory_ladder=shadow/on`, `memory_cancel_rule=projection`, and
  `memory_revoke` are advanced/off-by-default knobs; do not assume their
  behavior in production monitoring without validation.
- **No checkpoint-lag / last-checkpoint timestamp metric** in
  `pg_stat_checkpointer`/`pg_stat_bgwriter` (counts/times/`stats_reset` only;
  `log_checkpoints=on` logs checkpoint events). Healthcheck has no checkpoint
  gate; monitor checkpointer counters and logs instead.
- **Replication is implemented in-tree but not production-validated**:
  end-to-end physical/logical replication, failover, and lag alerts (G3) are
  pending; W6 delivered `scripts/replication/` and
  `docs/runbooks/replication-failover.md` harnesses/runbook, but no live pgrust
  drill result is recorded here. Replication metrics are absent/empty without
  configured standbys, and `pg_stat_wal_receiver.conninfo` is sensitive (never
  selected by the bundled queries). Slot/streaming behavior has not been
  live-tested.
- **No built-in cgroup/host memory metrics**: `node_exporter` does not export
  cgroup v2 `memory.max`/`memory.current`/`memory.events`; use cAdvisor, a
  textfile collector, or node cgroup metrics if the host/container has a cgroup
  limit. The watchdog's limit source and refusal/cancel logs are the in-process
  signal; `PgrustHostMemory*` requires node_exporter.
- **Crash artifacts are supervisor-only**: systemd deployments use journald
  and core dumps (off by default per operations §7); the internal postmaster
  crash-supervisor restarts generations inside the same top-level PID and logs
  lines plus instance_aux `crash_restart` (when enabled). The watcher counts
  log/crash-JSONL events but does not capture new artifacts/cores itself.
- **Log-based signals depend on GUCs and log access**: slow query logs are
  disabled by default (`log_min_duration_statement=-1`), may contain sensitive
  SQL/bind values, and `log_statement=all` is unsafe in production. The watcher
  scans files/journal readable by its service user; it does not redact log
  storage (only output metrics are secret-free).
- **Healthcheck limitations**: one-shot (run via watcher/timer/cron); temporary
  dotfile write in PGDATA; root write-test caveat; Unix socket mode verifies
  socket existence and relies on psql for accept/auth; TCP preflight needs `nc`
  or bash `/dev/tcp`; hard timeout requires `timeout`/`gtimeout` (pgrust's own
  psql port does not support `-w`, `PGCONNECT_TIMEOUT`, or `PGOPTIONS`). It
  intentionally does not verify backup freshness, checksum details, or
  replication byte lag on standbys. W178 fixed the `pgrep` process fallback to
  scan candidates for an accessible non-zombie process whose comm matches
  `--process-name`, skipping launcher/wrapper PIDs (e.g. root-owned `su ...
  -D PGDATA`) that previously caused a false process-critical failure when
  healthcheck ran as `postgres`; regression test added in
  `deploy/monitoring/tests/test_monitoring.py`.
- **Validation scope differs by component**: W5/W13/W20 validated SQL,
  watcher, and bridge with source/catalog review, syntax/parse checks, fixture
  tests, synthetic temp-dir artifacts, and a local temporary mTLS mock HTTPS
  server; W58 then live-validated `healthcheck.sh`, watcher, `postgres_exporter`
  0.21.1, Prometheus 3.17.0, and the bridge against a real pgrust 0.4-beta
  primary (see `docs/production/observability-live-results.md`). W100's native
  aux `/metrics` endpoint is validated locally with Rust unit tests and
  compiled e2e tests (e2e requires built pgrust binaries,
  `PGRUST_BIN`/`PGBIN`); W178 live-validated it with Prometheus 3.17.0 over
  mTLS in a disposable Docker drill, including promtool check
  config/rules/test-rules/metrics and healthcheck/watcher/exporter live
  paths. Verify
  optional views/extensions and counter semantics on a scratch server; values
  that depend on disabled GUCs (`track_io_timing`, `track_functions`,
  `track_wal_io_timing`) or disabled/absent features (replication, slots,
  checksums off) may be zero, NULL, or empty.
- **Supervisor logs are not auto-rotated**; configure logrotate/cleanup (see
  operations §10) or `logging_collector` rotation; preserve crash artifacts per
  policy. Watcher state tracks offsets per path; rotation/truncation resets.

---

## 10. Quick checklist for a VPS deployment

1. Deploy with systemd (`deploy/systemd/`) or the supervisor; keep
   `RUST_MIN_STACK`, `LimitSTACK`, `io_method=sync`, `max_stack_depth=60000`,
   dedicated `postgres` user, and `PGDATA` mode 0700 (operations §1–§4).
2. Ensure `PGDATA`/`pg_wal`/log/artifact filesystems have alerting at 80/90%
   bytes and inodes; add logrotate for supervisor logs or enable
   `logging_collector=on` with rotation.
3. Install `node_exporter` with `--collector.textfile.directory` and the
   systemd/filesystem/memory collectors; create the textfile directory writable
   by the watcher user.
4. Install `postgres_exporter` with
   `--extend.query-path=/etc/pgrust/postgres_exporter.yml` and a least-privilege
   role (`pg_read_all_stats`); scrape it as Prometheus job `pgrust`.
5. Install `deploy/monitoring/pgrust_metrics_watcher.sh`/`.py` +
   `healthcheck.sh` (and `pgrust-watcher.service`/`.timer` or daemon/cron) with
   `--output`, `--state-file`, `--data-dir`, `--log-dir`, `--artifact-dir`,
   healthcheck args, optional `--report-dir`, `--tls-cert`, and either file logs
   or `--journal-unit pgrust` (not both unless duplicate sources are acceptable).
6. Wire backup/restore/PITR drill reports (`EXIT_CODE=N` + script markers) into
   the watcher report directory; run periodic restore/PITR drills and record
   RTO/RPO per `docs/runbooks/backup-restore-pitr.md`.
7. Enable only the GUCs you need: `log_min_duration_statement` (slow queries),
   `track_io_timing` (IO), `log_lock_waits` (lock waits),
   `pgrust.memory_*` defaults; apply `scripts/memory-broker-views.sql` if you
   want the Hearth pool dashboard row / `pgrust_memory_pool_*` exporter
   gauges (or the optional budget/ladder psql views). Avoid
   `log_statement=all`.
8. Optionally enable `pgrust.instance_aux` with mTLS and either scrape its
   native read-only `GET /metrics` directly with Prometheus `tls_config`
   client certs (set `honor_labels: true` on the `pgrust-aux` job to preserve
   `identity_info{instance}`, else it is stored as `exported_instance`) or
   deploy `deploy/monitoring/pgrust_aux_bridge.sh`/`.py` +
   `pgrust-aux-bridge.service`/`.timer` for `pgrust_instance_aux_*`
   alerts/metrics; restrict `instance_aux_admin_identities` and do not expose
   mutating routes or the listener to untrusted networks. For a disposable
   end-to-end validation, run `deploy/monitoring/live_observability_drill.sh`
   (W178/W195 evidence in `docs/production/observability-live-results.md`;
   W195 adds real node_exporter textfile scraping, Alertmanager
   firing+resolved delivery to a loopback webhook receiver
   (`deploy/monitoring/alertmanager_webhook_receiver.py` is drill-only —
   configure a real receiver in production), and standby metrics).
9. Schedule `psql -X -q -A -t -c 'pgrust: admission stats'` periodically into a
   watched log/journal for `pgrust_connection_queue_depth`/active-query gauges
   (`deploy/monitoring/README.md` §3.6); verify
   `pgrust_admission_stats_observed_timestamp_seconds` stays fresh.
10. Keep TLS/security templates (`deploy/security/`, `docs/security/`) and
    certificate renewal in place; point watcher `--tls-cert server=...`/`aux=...`
    at deployed certificates (and native `/metrics` scrape `tls_config` or
    bridge `--ca-file`/`--cert-file`/`--key-file` at the aux PKI).
11. Re-run `queries.sql`/`metrics_queries.sql` on a scratch server after
    upgrades, verify `pgrust_watcher_last_run_timestamp_seconds` is fresh, and
    revisit thresholds against real workload; report any crash with captured
    evidence (§7).
12. Provision the Grafana dashboard: copy
    `deploy/monitoring/dashboards/pgrust-overview.json` to the Grafana
    dashboard directory and `dashboards-provisioning.yaml` to the Grafana
    dashboard provisioning directory (adjust paths), configure the
    Prometheus datasource separately with credentials kept in Grafana/secrets
    management, select the datasource and matching `job`/`node_job`/`aux_job`/
    `mountpoint` variables, and run
    `python3 scripts/ops/test_monitoring_dashboards.py` after any edit (see
    `deploy/monitoring/dashboards/README.md` and §5.1). W217 validated the
    dashboard statically only; confirm live rendering on your Grafana host.
