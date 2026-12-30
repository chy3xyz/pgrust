# pgrust Monitoring Deployment (postgres_exporter + watcher)

pgrust has **no always-on built-in exporter for SQL-backed `pgrust_*` metrics**.
The opt-in `pgrust.instance_aux` mTLS listener now also serves a native
read-only Prometheus text `GET /metrics` endpoint for
`pgrust_instance_aux_*` gauges (off by default, trusted client certificate
required, no plaintext mode). This directory contains the missing
exporter/wrapper layer that turns verified SQL views and operational signals
into the `pgrust_*` contract metrics referenced by
`deploy/monitoring/alerts.yml`, plus (W217) Grafana dashboard artifacts under
`deploy/monitoring/dashboards/` (statically validated; live Grafana rendering
not yet run):

| File | Purpose |
|---|---|
| `healthcheck.sh` | One-shot process/socket/SQL/disk (+ optional replication/archiver/TLS) health check with `--json` and exit code 0/1/2/3. |
| `postgres_exporter.yml` | `postgres_exporter` custom-query YAML (`--extend.query-path`) emitting SQL-backed `pgrust_*` metrics with the exact names/labels the alert rules expect. |
| `metrics_queries.sql` | Read-only copy of those SQL queries for review or manual `psql` verification; keep in sync with `postgres_exporter.yml`. |
| `pgrust_metrics_watcher.sh` | Launcher for `pgrust_metrics_watcher.py` (Python 3 stdlib). One-shot or daemon watcher writing Prometheus textfile metrics atomically. |
| `pgrust_metrics_watcher.py` | Implementation: crash artifacts/log scan, admission-stats NOTICE gauge parsing, backup/restore/PITR reports, healthcheck execution, disk usage, TLS cert expiry. |
| `pgrust_aux_bridge.sh` | Launcher for `pgrust_aux_bridge.py` (Python 3 stdlib). One-shot or daemon mTLS bridge scraping instance_aux `GET /v1/status` into Prometheus textfile metrics atomically (alternative to native `/metrics`). |
| `pgrust_aux_bridge.py` | Implementation: HTTPS/mTLS `/v1/status` GET + JSON parse and `pgrust_instance_aux_*` metrics; fixture mode for offline validation. |
| `live_observability_drill.sh` | Disposable Docker end-to-end drill (W178): default-off check, mTLS native `/metrics`/`/v1/status` + rejection paths, workload, live healthcheck/watcher/exporter/Prometheus, promtool config/rules/test-rules/metrics, and down-state alerts. Supports `--help`, `--check`, `--dry-run`, `--artifact-dir`, `--evidence-dir`, `--observe-seconds`, `--allow-pull`, `--keep`. |
| `live_observability_check.sh` | In-container assertion phases used by the drill (mTLS HTTP, exporter, node_exporter textfile, standby replication, Prometheus API/query, Alertmanager webhook, down/recovery transitions). |
| `alertmanager_webhook_receiver.py` | Stdlib loopback webhook receiver used **only** by the live drill to capture Alertmanager payloads to a JSONL evidence file. Not a production receiver. |
| `pgrust-watcher.service`, `pgrust-watcher.timer` | Example systemd oneshot service + 30s timer for the watcher. |
| `pgrust-aux-bridge.service`, `pgrust-aux-bridge.timer` | Example systemd oneshot service + 15s timer for the mTLS aux bridge. |
| `dashboards/pgrust-overview.json` | Grafana dashboard `pgrust-overview` (`schemaVersion` 39; W217, W229 memory-pool row, W257 HA-lease row): 67 panel entries (7 rows + 60 stat/timeseries panels, 112 PromQL targets), 8 template variables, covering all 36 SQL metrics (10 alert contract + 26 W229 diagnostic `pgrust_memory_pool_*`), all 36 native `pgrust_instance_aux_*` gauges (29 core + 7 optional W257 HA lease gauges), all 26 watcher textfile metrics, aux bridge timestamps, host capacity, and `up`. No secrets/hardcoded datasource uid. |
| `dashboards/dashboards-provisioning.yaml` | Example Grafana file-provisioning provider (path `/var/lib/grafana/dashboards/pgrust`; no credentials). |
| `dashboards/README.md` | Dashboard scrape/job label assumptions, variables, metric-to-panel/alert mapping, provisioning/import steps, validation, limits. |
| `tests/test_monitoring.py` | Stdlib unittest regression suite (fixture + local mTLS mock HTTPS server + watcher fixture/log + healthcheck process-selection tests). |
| `tests/test_dashboards.py` | Stdlib unittest wrapper invoking the W217 dashboard validator and its fail-closed self-tests, plus W229 memory-pool metric/query mirror checks. |
| `tests/alerts_unit_tests.yml` | `promtool test rules` cases for all 41 alert expressions/labels/severities/annotations plus a healthy no-alert baseline (W178). |
| `alerts.yml` | Prometheus alert rules with source/availability comments. |
| `queries.sql` | Broader read-only observability SQL for `psql` / evidence capture. |

External components still required: **Prometheus**, **`postgres_exporter`**
(implements the custom queries), and **`node_exporter`** with
`--collector.textfile.directory` (for the watcher textfile and for `node_*`
filesystem/memory/systemd alert rules).

> Validation scope: the SQL was originally verified against the shipped
> catalog (`crates/bin/initdb/share/system_views.sql`) and `queries.sql`; the
> YAML, watcher, and aux bridge were validated with syntax/parse checks, a
> local temporary mTLS mock HTTPS server and synthetic-artifact smoke tests
> (see §6). A live Linux aarch64 validation (pgrust 0.4-beta full-fast-profile,
> `postgres_exporter` 0.21.1, Prometheus/promtool 3.17.0, live watcher /
> healthcheck, and live opt-in `instance_aux` mTLS bridge) was then recorded
> in `docs/production/observability-live-results.md`; no SQL or config fixes
> were needed (plus a W178 healthcheck process-detection fix noted in §7).
> W100 added the native read-only `instance_aux` `GET /metrics` endpoint
> (local Rust unit/compiled-e2e tests); W178 then live-validated it with a real
> Prometheus 3.17.0 mTLS scrape (26 gauges, stability window, 0 alerts), plus
> default-off behavior, rejection paths, live healthcheck/watcher,
> `postgres_exporter` ingestion, and `promtool test rules` for all 39 alerts
> at that time in the disposable `live_observability_drill.sh` workflow (see
> the W178 section in the live results doc; W257 adds 2 optional HA-lease
> rules for 41 total). W217 added the Grafana dashboard artifacts
> under `dashboards/` with a deterministic stdlib validator
> (`scripts/ops/test_monitoring_dashboards.py`) that checks JSON/schema/layout,
> datasource and template-variable references, every metric/expression against
> the parsed source contracts (36 SQL = 10 alert + 26 W229 diagnostic pool
> metrics, 29 native aux at W217, 26 watcher + bridge timestamps, `node_*`/`up`
> from alerts), full contract coverage, secret-like content, and optional
> `promtool check rules`. W229 added the Hearth memory-pool row to the
> dashboard and the `pgrust_memory_pool_*` exporter queries (static validation
> only; no live `postgres_exporter`/Prometheus/Grafana scrape in W229). W234
> then live-validated the stack on one local arm64 Docker host (fresh W231
> pgrust artifact, real `postgres_exporter` 0.21.1, Prometheus 3.17.0,
> Alertmanager, node_exporter, Grafana 13.4.1): `pg_up 1`, 26
> `pgrust_memory_pool_*` names / 48 series, all 105 dashboard targets + 39
> alert expressions parse/type OK in Prometheus API (no defect found;
> aux/watcher/standby fixtures were not deployed), Grafana dashboard
> provisioned and live datasource queries passed, image render SKIP (no
> renderer plugin); see the W234 section in `observability-live-results.md`.
> W257 adds optional instance-aux HA lease diagnostics (`ext.ha_lease_*` via
> bridge, native `/metrics` gauges only when `pgrust.ha_lease_file` is set),
> two alert rules (`PgrustHALeaseInvalid`, `PgrustHALeaseExpiring`, 41 total),
> dashboard panels 65-67, and static/bridge-fixture/promtool validation; no
> new live Prometheus/Grafana drill was run in W257.
> Run the same checks on your scratch server before depending on
> deployment-specific privileges, replication, or optional views.

---

## 1. Metric sources (what is concrete vs unavailable)

### 1.1 `postgres_exporter` custom queries (`postgres_exporter.yml`)

`postgres_exporter` names a custom-query metric `<query_key>_<column>`, where
`<query_key>` is the YAML top-level key with its first `pg` replaced by
`--metric-prefix` (default `pg`). All keys here start with `pgrust_`, so with
the default prefix the exposed names match `alerts.yml` exactly:

| Alert(s) | Metric(s) | Query source |
|---|---|---|
| `PgrustConnectionsHigh`, `PgrustConnectionsCritical` | `pgrust_connections_current`, `pgrust_connections_max` | `pgrust_connections`: client-backend rows in `pg_stat_activity`, `max_connections` |
| `PgrustAdmissionGateWaiting` | `pgrust_admission_gate_waiters` | `pgrust_admission_gate`: `wait_event_type='Extension' AND wait_event='MaxActiveQueries'` |
| `PgrustLongRunningQueries` | `pgrust_active_queries_over_60s` | `pgrust_active_queries`: active client queries >60s |
| `PgrustChecksumFailure` | `pgrust_checksum_failures_total{datname}` | `pgrust_checksum_failures`: `pg_stat_database.checksum_failures` (NULL rows skipped) |
| `PgrustReplicationLagHigh`, `PgrustReplicationLagCritical` | `pgrust_replication_lag_seconds{application_name}` | `pgrust_replication_lag`: max `replay_lag` seconds per `application_name` |
| `PgrustReplicationBroken` | `pgrust_replication_streaming_standbys`, `pgrust_replication_expected_standbys` | `pgrust_replication`: streaming standby count, literal expected count |
| `PgrustWalReceiverDown` | `pgrust_wal_receiver_connected` | `pgrust_wal_receiver`: only emitted on a standby |
| `PgrustWalArchiverFailing` | `pgrust_wal_archiver_failing` | `pgrust_wal_archiver`: `pg_stat_archiver` vs `archive_mode` |
| *none (diagnostic, W229)* | `pgrust_memory_pool_{pool_allocates,pool_on,hearth_default,global_build,claimed_bytes,warm_free_bytes,lazy_committed_bytes,in_use_total_bytes,moved_vmas_bytes,warm_target_bytes,idle_tail_default,idle_tail_switch,idle_tail_active,idle_tail_cuts_total,idle_tail_runs_total,idle_tail_bytes_total,idle_tail_defers_total,idle_tail_splits_total,idle_tail_stops_total,idle_tail_ns_total,idle_tail_max_ns}` | `pgrust_memory_pool`: pivoted from optional view rows (`kind/name/value/source/note`; pool/warm/idle_tail/allocator flags) |

Notes:

- The config uses the legacy custom-query syntax (`--extend.query-path`),
  which is deprecated upstream but still supported in `postgres_exporter`
  0.21.1 (live-tested 2026-12-22; logs a deprecation WARN) and v0.11.x. It is
  **not** the `--config.file` auth-module YAML; do not pass it to
  `--config.file`. Check your pinned exporter version's flags before
  upgrading.
- Keep `--metric-prefix` at its default (`pg`). A different prefix rewrites the
  `pg` at the start of every `pgrust_` key and breaks metric names.
- Grant the exporter role `pg_read_all_stats` (or connect as `postgres` over
  the local socket) so activity/replication wait fields are visible:

  ```sql
  CREATE ROLE pgrust_monitor LOGIN;
  GRANT pg_read_all_stats TO pgrust_monitor;
  ```

- Prefer a peer-auth local socket or `--datasource.pass-file`/`PGPASSFILE` over
  putting a password in `DATA_SOURCE_NAME`/argv. Never log DSNs.
- Query `pgrust_replication` (expected standbys) is a literal `0` in the YAML;
  replace `0` with the expected standby count to enable
  `PgrustReplicationBroken`. On a server with no standbys, leave it 0.
- `pgrust_wal_receiver_connected` emits no row on a primary (the SQL is gated
  on `pg_is_in_recovery()`), so `PgrustWalReceiverDown` does not false-fire on
  a primary. `conninfo` is never selected.
- **W229 Hearth pool metrics are diagnostic and require the optional view.**
  A superuser must apply `scripts/memory-broker-views.sql` once per database
  (it drops/recreates the views, including `pgrust_memory_pool`, W223 OID
  9082) before the `pgrust_memory_pool*` exporter queries return samples; if
  the view is absent those queries error and their metrics are absent (apply
  the script first, or remove the `pgrust_memory_pool*` keys from a copy of
  `postgres_exporter.yml`). The 26 exported diagnostic metric names are:
  `pgrust_memory_pool_claimed_bytes`, `_warm_free_bytes`,
  `_lazy_committed_bytes`, `_in_use_total_bytes`, `_moved_vmas_bytes`,
  `_warm_target_bytes`, `_pool_allocates`, `_pool_on`, `_hearth_default`,
  `_global_build`, `_idle_tail_default`, `_idle_tail_switch`,
  `_idle_tail_active`, `_idle_tail_cuts_total`, `_idle_tail_runs_total`,
  `_idle_tail_bytes_total`, `_idle_tail_defers_total`, `_idle_tail_splits_total`,
  `_idle_tail_stops_total`, `_idle_tail_ns_total`, `_idle_tail_max_ns`,
  `_resident_bytes`, `_resident_age_ms`, `_warm_bytes{part}`,
  `_in_use_bytes{tag}`, and `_allocator_info{allocator}` (all prefixed
  `pgrust_memory_pool`). `resident_bytes`/`resident_age_ms` are absent before
  the first present sweep and when the pool is off (NULL rows are filtered, not
  emitted as zero). Idle-tail `_total` gauges are cumulative since server
  start; there are no new alert rules/thresholds for these diagnostics (the 10
  original alert-contract SQL metrics are unchanged). Other optional
  memory views (`pgrust_memory_budget`, `..._broker`, `..._accounts`,
  `..._ladder`, `pgrust_memory_settings`) remain psql/evidence queries in
  `deploy/monitoring/queries.sql` §11; `pgrust: memctx` also appends bounded
  `memctx: pool ...` NOTICE lines for direct psql checks.

### 1.2 Watcher (`pgrust_metrics_watcher.sh` / `.py`)

| Metric(s) | Signal / source |
|---|---|
| `pgrust_healthcheck_exit_code` | Executes `healthcheck.sh --json` (plus any `--healthcheck-arg`); parses JSON `exit_code`/process rc; 0 healthy, 1 degraded, 2 unhealthy, 3 usage/execution failure. |
| `pgrust_crash_log_events_total{source}` | Counts parsed records in `<artifact-dir>/crashes.jsonl` (`source="crashes_jsonl"`) and matching lines in supervisor/server logs (`source="supervisor_log"` / `"server_log"`) or `journalctl` (`source="journal"`). Patterns: `was terminated by signal`, `all server processes terminated; reinitializing`, `shutting down due to startup process failure`, `crash: child pid `. |
| `pgrust_memory_watchdog_tier_events_total{tier,source}` | Log scan of `memory use N% of limit crossed the T% tier:` → `{tier="T",source=...}`. |
| `pgrust_memory_governor_refused_total{source}` | Log scan of `memory governor refused`. |
| `pgrust_memory_cancel_events_total{kind,source}` | Log scan of cancel lines (`kind="cancel"`: `canceling the statement holding the most memory`, `canceling the statement furthest past its fair share`, `canceling the largest holder`) and `kind="session_terminate"` (`terminating the session of pid`). |
| `pgrust_slow_query_log_events_total{source}` | Log scan of `duration: N ms` lines (requires `log_min_duration_statement >= 0` or `log_duration`). |
| `pgrust_connection_queue_timeouts_total{source}` | Log scan of `connection admission queue: timeout after `. |
| `pgrust_connection_queue_depth`, `pgrust_admission_queue_depth`, `pgrust_admission_active_queries`, `pgrust_admission_stats_waiters`, `pgrust_admission_stats_total_wait_ms`, `pgrust_admission_stats_observed_timestamp_seconds` | Parsed from `pgrust: admission stats` NOTICE lines (`admission stats: max_active_queries active=N waiters=N ... \| connection_queue queued=N ...`); latest values are gauges persisted in state, updated on each observed NOTICE. `pgrust_connection_queue_depth` is the alert metric (`pgrust_admission_queue_depth` is an alias for the same queued value). Metric is absent until a line is scanned. |
| `pgrust_backup_last_exit_code`, `pgrust_backup_last_success_timestamp_seconds` | Parsed `backup_logical.sh` report (`backup complete:` success marker or wrapper `EXIT_CODE=N`; success timestamp from dump `.meta` `finished_at_utc`/`created_at_utc`, else report mtime). |
| `pgrust_restore_drill_last_exit_code`, `pgrust_restore_drill_last_success_timestamp_seconds` | Parsed `restore_drill.sh` report (`RESTORE_DRILL_OK` or `EXIT_CODE=N`). |
| `pgrust_pitr_drill_last_exit_code`, `pgrust_pitr_drill_last_success_timestamp_seconds` | Parsed `pitr_drill.sh` report (`PITR_DRILL_OK` or `EXIT_CODE=N`). |
| `pgrust_tls_cert_expiry_timestamp_seconds{cert}` | `--tls-cert NAME=PATH` → `openssl x509 -in PATH -noout -enddate`; Unix epoch seconds. Unreadable/unparseable/missing openssl emits `0` (trips the critical expiry rule). |
| `pgrust_disk_path_present{path}`, `pgrust_disk_used_percent{path}`, `pgrust_disk_free_bytes{path}`, `pgrust_disk_total_bytes{path}`, `pgrust_disk_inodes_used_percent{path}` | `statvfs` on `--data-dir`, `<data-dir>/pg_wal`, `--log-dir`, `--artifact-dir`, `--report-dir`, and repeatable `--disk-path` values. Auxiliary to `node_exporter` disk metrics; `PgrustDiskSpace*`/`PgrustInodes*` rules still use `node_filesystem_*`. |
| `pgrust_watcher_last_run_timestamp_seconds` | Watcher liveness timestamp (set on every successful render). |

State/dedupe and output behavior:

- `--state-file` (default `<output>.state.json`) persists per-file byte
  offsets + inode/device, counters, and last report status/success timestamp.
  Offsets advance only past complete newline-terminated lines. A changed inode
  or truncated file resets that file's offset to 0; a missing file is skipped
  safely. On the **first** run there is no state, so existing logs/artifacts
  are backfilled from the beginning; later runs/restarts do not recount. Delete
  the state file only if you intend to reset counters/re-scan.
- Reports are gauges backed by state: a failed report updates
  `*_last_exit_code` but preserves the last successful timestamp; deleting or
  rotating old report files does not erase the last success. A metric is absent
  until a report has been parsed (so alerts stay silent if report wiring is not
  configured).
- Admission-stats gauges (`pgrust_connection_queue_depth`,
  `pgrust_admission_active_queries`, diagnostic admission gauges) are latest
  NOTICE values persisted in state; they are absent until the first exact
  `pgrust: admission stats` NOTICE line is scanned (see §3.6).
- Output is written to a temp file in the destination directory, fsynced, and
  replaced atomically (`os.replace`). The state file is written atomically
  after the output.
- `--once` runs one cycle; otherwise the watcher loops every `--interval`
  seconds (default 30) and exits cleanly on SIGINT/SIGTERM.
- `--journal-unit UNIT` uses `journalctl -u UNIT --cursor-file <state>.journal-<unit>.cursor`
  so journal scans resume after the last cursor. If you enable journal scanning,
  avoid also scanning duplicate supervisor/server file logs (the `source` label
  distinguishes them, but alert counters are per source and would add up).
- Secrets: the watcher never emits log line bodies, healthcheck details, DSNs,
  `conninfo`, certificate contents, or passwords. Warnings name only
  stage/path/error class.

### 1.3 Aux metrics (native `/metrics` or `pgrust_aux_bridge.sh` / `.py`)

The opt-in `pgrust.instance_aux` mTLS listener serves a native read-only
`GET /metrics` endpoint (Prometheus text format 0.0.4,
`Content-Type: text/plain; version=0.0.4; charset=utf-8`) that emits the same
`pgrust_instance_aux_*` alert/diagnostic gauges as the bridge from the last
published aux sample. It is covered by the same trusted-client-certificate
policy as `/v1/status` (any trusted client cert may read; admin identities only
gate mutating POST routes), rejects non-GET with HTTP 405 JSON, has no job or
admin side effects, and leaves `/v1/status` JSON unchanged. Native-only extras
are `pgrust_instance_aux_identity_info{cluster,instance,incarnation}`,
`pgrust_instance_aux_liveness_seq`, and
`pgrust_instance_aux_liveness_source_info{source}`. Bridge-only persisted
`pgrust_instance_aux_last_success_timestamp_seconds` /
`_scrape_timestamp_seconds` are not emitted natively (Prometheus records
scrape time/`up`). Label values escape `\\`, `\"`, `\n` with other control
characters replaced by spaces; booleans are 1/0; null fields are omitted.

Prometheus reserves the `instance` target label. With the default
`honor_labels: false`, the scraped
`pgrust_instance_aux_identity_info{instance="<configured instance>"}` label is
stored as `exported_instance`; set `honor_labels: true` on the `pgrust-aux`
job to preserve the identity label (W178 validated this with Prometheus
3.17.0; the generated `up` series still carries the target instance).

`pgrust_aux_bridge` remains supported for `node_exporter` textfile deployments:
it performs a read-only HTTPS GET of the opt-in `pgrust.instance_aux` endpoint
`GET /v1/status` with mutual TLS and writes Prometheus textfile metrics
atomically. It never calls mutating aux routes.

| Alert(s) | Metric(s) | Source in `/v1/status` JSON |
|---|---|---|
| `PgrustInstanceAuxNotReady` | `pgrust_instance_aux_ready` | `probes.ready.ok` (1/0); a bridge scrape failure also writes `pgrust_instance_aux_up 0` and `pgrust_instance_aux_ready 0` |
| `PgrustInstanceFenced` | `pgrust_instance_aux_fenced` | `fenced` (1/0) |
| `PgrustHALeaseInvalid` | `pgrust_instance_aux_ha_lease_valid` | `ext.ha_lease_valid` (1/0; emitted when HA configured) |
| `PgrustHALeaseExpiring` | `pgrust_instance_aux_ha_lease_remaining_ms` | `ext.ha_lease_remaining_ms` (<2000 warning) |
| `PgrustAuxReportsCrashRestart` | `pgrust_instance_aux_crash_restart` | `crash_restart` (1/0) |

Additional diagnostic gauges emitted from the same JSON:

| Metric(s) | JSON field |
|---|---|
| `pgrust_instance_aux_up` | 1 on successful HTTP 200 JSON parse, 0 on scrape failure |
| `pgrust_instance_aux_probe_startup_ok`, `_probe_live_ok` | `probes.startup.ok`, `probes.live.ok` (1/0) |
| `pgrust_instance_aux_role_info{role}`, `_server_state_info{server_state}` | `role`, `server_state` (info gauges = 1) |
| `pgrust_instance_aux_write_wedged`, `_liveness_commit_age_ms` | `liveness.write_wedged`, `liveness.commit_age_ms` (omitted when null) |
| `pgrust_instance_aux_epoch`, `_term`, `_timeline`, `_sample_age_ms` | same fields (omitted when null; term/timeline/sample optional) |
| `pgrust_instance_aux_disk_data_total_bytes`, `_avail_bytes`, `_used_bytes`; same for `disk_wal` | `disk.data.*`, `disk.wal.*` (`used = total - avail` when both present) |
| `pgrust_instance_aux_wal_budget_bytes` | `disk.wal_budget_bytes` |
| `pgrust_instance_aux_lag_bytes`, `_lag_ms` | `lag.bytes`, `lag.ms` (omitted when null) |
| `pgrust_instance_aux_connections_current`, `_connections_max` | `connections.current`, `connections.max` |
| `pgrust_instance_aux_tls_not_after_timestamp_seconds{cert="aux|server"}` | `tls.aux.not_after`, `tls.server.not_after` (Unix seconds; omitted when null) |
| `pgrust_instance_aux_ha_lease_valid` | `ext.ha_lease_valid` (1 valid / 0 blocked; W257, emitted only when HA configured) |
| `pgrust_instance_aux_ha_lease_remaining_ms`, `_ha_lease_wall_remaining_ms` | `ext.ha_lease_remaining_ms`, `ext.ha_lease_wall_remaining_ms` (min of local monotonic/wall deadlines, and wall-only deadline; W257) |
| `pgrust_instance_aux_ha_lease_term`, `_ha_lease_epoch` | `ext.ha_lease_term`, `ext.ha_lease_epoch` (W257) |
| `pgrust_instance_aux_ha_lease_role_info{role}`, `_ha_lease_block_info{block}` | `ext.ha_lease_role`, `ext.ha_lease_block` (info gauges = 1; W257) |
| `pgrust_instance_aux_last_success_timestamp_seconds`, `_scrape_timestamp_seconds` | Bridge state/persisted last successful scrape and last attempt timestamps |

Null values are treated as absent (the metric is omitted, not emitted as 0 or
NaN). Missing/invalid `probes.ready.ok` or non-object JSON is a parse failure.
On a connection/TLS/HTTP/JSON failure the bridge writes failure metrics
(`pgrust_instance_aux_up 0`, `pgrust_instance_aux_ready 0`, last successful
timestamp if state exists), exits non-zero in `--once` mode, and logs only the
stage and error class (never response bodies, certificate/key contents, or
secrets). There are no remaining `CONTRACT-UNAVAILABLE` alert rules in
`alerts.yml`; the sources below still require operator deployment/wiring.

### 1.4 External / operator-deployed sources

| Alert(s) | Metric(s) | Status |
|---|---|---|
| `PgrustInstanceDown` | `up{job="pgrust"}` | External: Prometheus scrape of the postgres_exporter job named `pgrust` (see example below). |
| `PgrustSystemdUnitFailed` | `node_systemd_unit_state` | External: `node_exporter --collector.systemd`. |
| `PgrustDiskSpaceHigh/Critical`, `PgrustInodesHigh/Critical` | `node_filesystem_*` | External: `node_exporter` filesystem collector (mountpoint tuning required). |
| `PgrustHostMemoryLow/Critical` | `node_memory_*` | External: `node_exporter` memory collector (or cgroup exporter). |
| `PgrustInstanceAuxNotReady`, `PgrustInstanceFenced`, `PgrustAuxReportsCrashRestart`, `PgrustHALeaseInvalid`, `PgrustHALeaseExpiring` | `pgrust_instance_aux_*` | Native opt-in `pgrust.instance_aux` `GET /metrics` over mTLS (direct Prometheus scrape) or shipped `pgrust_aux_bridge.sh`/`pgrust-aux-bridge.service` + `.timer` with node_exporter textfile collector; both require `pgrust.instance_aux=on` and a monitoring client cert/key trusted by `pgrust.instance_aux_ca_file`. HA lease metrics/rules are emitted only when `pgrust.ha_lease_file` is configured (W257). |
| `PgrustConnectionQueueWaiting` | `pgrust_connection_queue_depth` | Shipped watcher parses `pgrust: admission stats` NOTICE lines from `--log-dir`/journal; requires an operator timer/cron running that read-only command into the watched logs (no SQL view exists). Timeouts are separately counted from logs. |

---

## 2. Deploying `postgres_exporter`

1. Install `postgres_exporter` (external package/binary/image; no network
   installs are performed by this repo).
2. Copy `postgres_exporter.yml` to e.g. `/etc/pgrust/postgres_exporter.yml`.
3. Run with the custom query file and a least-privilege DSN, for example:

   ```bash
   printf 'pgrust_monitor\n' | sudo tee /etc/pgrust/exporter-user >/dev/null
   postgres_exporter \
     --extend.query-path=/etc/pgrust/postgres_exporter.yml \
     --datasource.uri=/run/pgrust:5432/postgres?sslmode=disable \
     --datasource.user-file=/etc/pgrust/exporter-user \
     --web.listen-address=127.0.0.1:9187
   ```

   In `postgres_exporter` 0.21.1 `--datasource.uri` takes `host:port/dbname`
   /socket path plus query params (do not prepend `postgresql://`, and select
   the role with `--datasource.user-file`/`--datasource.pass-file` or peer auth
   — without a user file it defaults to the exporter process OS user, e.g.
   `nobody` in the container image). A WARN about the missing default
   `--config.file=postgres_exporter.yml` is benign when only
   `--extend.query-path` is used. Use `--datasource.pass-file` or peer auth
   (`pg_hba.conf` local peer/trust for `pgrust_monitor` on the socket); do not
   put credentials in a world-readable unit file or shell history.
4. Check it locally (read-only):

   ```bash
   curl -fsS http://127.0.0.1:9187/metrics | grep -E '^pgrust_'
   # or if promtool is installed:
   promtool check metrics < <(curl -fsS http://127.0.0.1:9187/metrics)
   ```

   Expected names include `pgrust_connections_current`, `pgrust_connections_max`,
   `pgrust_admission_gate_waiters`, `pgrust_active_queries_over_60s`,
   `pgrust_checksum_failures_total`, `pgrust_replication_*`,
   `pgrust_wal_receiver_connected`, `pgrust_wal_archiver_failing` (subject to
   privileges/standby/checksum availability), plus the W229
   `pgrust_memory_pool_*` diagnostics only after `scripts/memory-broker-views.sql`
   is applied. To confirm the custom query file
   loaded without errors, check
   `pg_exporter_user_queries_load_error{filename="..."} 0` (v0.21.1 name; 1
   means parse/load error). `promtool check metrics` lints all emulated `pg_*`
   collector metrics too and may report upstream naming warnings for those;
   the `pgrust_*` custom metrics have no lint errors.

### Example Prometheus scrape config

```yaml
rule_files:
  - /etc/prometheus/rules/pgrust-alerts.yml   # deploy/monitoring/alerts.yml

scrape_configs:
  # Alert PgrustInstanceDown uses up{job="pgrust"} — keep this job name.
  - job_name: pgrust
    scrape_interval: 30s
    scrape_timeout: 10s
    static_configs:
      - targets: ['127.0.0.1:9187']
        labels:
          instance: pgrust-main

  # node_exporter must expose the textfile collector directory.
  - job_name: node
    scrape_interval: 30s
    static_configs:
      - targets: ['127.0.0.1:9100']
```

If your Prometheus job name differs, change `job="pgrust"` in the alert or
add a relabel/relabel label `job: pgrust` on the postgres_exporter target.

---

## 3. Deploying the watcher and textfile collector

### 3.1 `node_exporter` textfile directory

`node_exporter` must run with the textfile collector enabled and read the
directory where the watcher writes:

```bash
node_exporter \
  --collector.textfile.directory=/var/lib/node_exporter/textfile_collector
```

Create the directory and make it writable by the watcher user (`postgres` in
the examples; use a dedicated monitoring user if you prefer, but then run
`healthcheck.sh` with enough permission to read PGDATA/socket or accept
degraded write-test warnings):

```bash
sudo install -d -m 0755 -o postgres -g postgres /var/lib/node_exporter/textfile_collector
```

Only `*.prom` files in that directory are scraped; the watcher's
`.state.json`/`.journal-*.cursor` files are ignored. Keep the state file
outside the textfile directory or with the default `.prom.state.json` suffix
(not `.prom`).

Atomicity/permissions (live-validated W195): the watcher writes a temp file
(`.pgrust-watcher.*`, no `.prom` suffix) in the target directory, fsyncs,
`fchmod`s it to **0644**, then `os.replace()`s it onto the `.prom` path and
fsyncs the directory — node_exporter readers therefore never see a partial
file. 0644 (not 0600) is deliberate: the node_exporter user must be able to
read the file. The state file is written the same way with mode **0600**.
If you run the watcher and node_exporter under different users, keep the
textfile directory writable by the watcher user and readable/traversable
by the node_exporter user, and verify with
`stat -c %a <textfile>.prom` (expect 644) after a manual `--once` run.

### 3.2 Run modes

**A. systemd timer (recommended; one-shot cycle every 30s).** Install
`deploy/monitoring/pgrust-watcher.service` and `pgrust-watcher.timer` to
`/etc/systemd/system/`, install the scripts under `/usr/local/lib/pgrust/`
(including `healthcheck.sh`, `pgrust_metrics_watcher.sh`, and `.py`), adjust
paths, then:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now pgrust-watcher.timer
systemctl list-timers pgrust-watcher.timer
journalctl -u pgrust-watcher.service -n 50 --no-pager
```

**B. Long-running daemon** (`Type=simple`, `ExecStart=... --interval 30` in
place of `--once` and timer) or cron:

```cron
* * * * * postgres /usr/local/lib/pgrust/pgrust_metrics_watcher.sh --once >>/var/log/pgrust/watcher.log 2>&1
```

### 3.3 Example invocation

```bash
deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output /var/lib/node_exporter/textfile_collector/pgrust_watcher.prom \
  --state-file /var/lib/pgrust-monitoring/watcher-state.json \
  --data-dir /var/lib/pgrust \
  --log-dir /var/log/pgrust \
  --artifact-dir /var/log/pgrust/crash \
  --report-dir /var/lib/pgrust-monitoring/reports \
  --healthcheck-script /usr/local/lib/pgrust/healthcheck.sh \
  --healthcheck-arg=--data-dir=/var/lib/pgrust \
  --healthcheck-arg=--socket-dir=/run/pgrust \
  --healthcheck-arg=--user=postgres \
  --healthcheck-arg=--database=postgres \
  --tls-cert server=/etc/pgrust/tls/server.crt \
  --tls-cert aux=/etc/pgrust/tls/aux.crt
```

Useful flags (see `--help`):

- `--output FILE` (default `$PGRUST_WATCHER_OUTPUT` or
  `/var/lib/node_exporter/textfile_collector/pgrust_watcher.prom`)
- `--state-file FILE` (default `$PGRUST_WATCHER_STATE_FILE` or
  `<output>.state.json`)
- `--once`, `--interval SEC` (daemon loop), `--version`, `--help`
- `--data-dir`, `--log-dir`, `--artifact-dir`, repeatable `--disk-path`
- `--report-dir DIR` and explicit `--backup-report`, `--restore-drill-report`,
  `--pitr-drill-report`
- `--journal-unit UNIT` (repeatable; uses `journalctl --cursor-file`)
- `--healthcheck-script FILE`, repeatable `--healthcheck-arg ARG`,
  `--healthcheck-timeout SEC`, `--no-healthcheck`
- `--tls-cert NAME=PATH` (repeatable; e.g. `server=...`, `aux=...`)

Use `--no-healthcheck` only if another component already writes
`pgrust_healthcheck_exit_code` (for example an existing timer service). With
healthcheck enabled, the watcher runs it synchronously each cycle; keep
`--healthcheck-timeout` below the interval/timer period.

### 3.4 Wiring backup / restore / PITR drill reports

`scripts/ops/*.sh` print their result to stdout/stderr and exit 0/non-zero;
they do not write metric files themselves. The watcher parses **report files**
created by your schedule wrapper. Capture stdout+stderr and append an
`EXIT_CODE=N` line (the scripts' success markers `backup complete:`,
`RESTORE_DRILL_OK`, and `PITR_DRILL_OK` are also recognized, but the explicit
exit code distinguishes usage errors and wrapper failures):

```bash
REPORT_DIR=/var/lib/pgrust-monitoring/reports
install -d -m 0750 -o postgres -g postgres "$REPORT_DIR"

# Daily logical backup (one invocation per database; adjust options)
rc=0
scripts/ops/backup_logical.sh \
  --pg-bin "$PG_BIN" --db appdb --output-dir /var/backups/pgrust/logical \
  --compress zstd:3 --keep 14 >"$REPORT_DIR/backup.log" 2>&1 || rc=$?
printf 'EXIT_CODE=%s\n' "$rc" >>"$REPORT_DIR/backup.log"

# Weekly restore drill
rc=0
scripts/ops/restore_drill.sh \
  --pg-bin "$PG_BIN" --dump /var/backups/pgrust/logical/appdb_latest.dump \
  --require-checksum --table public.my_table --expect-rows public.my_table=42 \
  >"$REPORT_DIR/restore-drill.log" 2>&1 || rc=$?
printf 'EXIT_CODE=%s\n' "$rc" >>"$REPORT_DIR/restore-drill.log"

# Quarterly / change-triggered PITR drill
rc=0
scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" --source-host "$SOURCE_HOST" --source-user "$SOURCE_USER" \
  --wal-archive /srv/pgwal --target-time '2026-12-22 12:00:00+00' \
  --table public.my_table \
  >"$REPORT_DIR/pitr-drill.log" 2>&1 || rc=$?
printf 'EXIT_CODE=%s\n' "$rc" >>"$REPORT_DIR/pitr-drill.log"
```

`--report-dir` selects the newest regular file matching `backup*.log|.txt|.out`,
`restore*.log|.txt|.out`, and `pitr*.log|.txt|.out` by mtime per kind. Explicit
`--backup-report`/`--restore-drill-report`/`--pitr-drill-report` override
discovery. For backup success timestamps the watcher reads
`<dump>.meta`'s `finished_at_utc`/`created_at_utc` when the report contains a
`backup complete: <path>` line; otherwise it uses the report mtime. Reports can
contain SQL error text; the watcher does not copy report contents into metrics.
Restrict report-file permissions (they may include connection details from
tool errors) and never pass passwords on the command line.

A missing report file leaves that metric absent and its alerts silent; this is
intentional so operators who do not configure drills are not spammed, but it
also means a broken report path disables the backup alerts. Verify metrics
appear after the first wrapper run:

```bash
grep -E '^pgrust_(backup|restore_drill|pitr_drill)_' \
  /var/lib/node_exporter/textfile_collector/pgrust_watcher.prom
```

### 3.5 Deploying instance aux metrics (native `/metrics` or mTLS bridge)

Both modes use the opt-in `pgrust.instance_aux` mTLS listener
(`crates/backend/postmaster/instaux/src/{api.rs,metrics.rs,status.rs}`) and
require mutual TLS; there is no plaintext HTTP mode. Configure the server as in
`docs/runbooks/observability.md` §1.4 (`pgrust.instance_aux=on`,
`instance_aux_cert_file`, `instance_aux_key_file`, `instance_aux_ca_file`,
`instance_aux_listen`) and issue a monitoring client certificate signed by the
aux CA:

```bash
# Example client cert (use your existing PKI/security runbook in production)
openssl req -new -newkey rsa:2048 -nodes \
  -keyout /etc/pgrust/tls/aux-client.key \
  -out /etc/pgrust/tls/aux-client.csr -subj '/CN=pgrust-monitor'
openssl x509 -req -in /etc/pgrust/tls/aux-client.csr \
  -CA /etc/pgrust/tls/aux-ca.crt -CAkey /etc/pgrust/tls/aux-ca.key \
  -CAcreateserial -out /etc/pgrust/tls/aux-client.crt -days 365
chmod 0600 /etc/pgrust/tls/aux-client.key
chgrp postgres /etc/pgrust/tls/aux-client.key
```

Verify the read-only endpoints manually (`curl` prints fields only; do not
paste keys or stored server secrets into tickets):

```bash
curl -sS --fail-with-body \
  --cacert /etc/pgrust/tls/aux-ca.crt \
  --cert /etc/pgrust/tls/aux-client.crt \
  --key /etc/pgrust/tls/aux-client.key \
  https://127.0.0.1:9432/v1/status | python3 -m json.tool

# Native Prometheus endpoint (read-only GET; non-GET returns 405)
curl -sS --fail-with-body \
  --cacert /etc/pgrust/tls/aux-ca.crt \
  --cert /etc/pgrust/tls/aux-client.crt \
  --key /etc/pgrust/tls/aux-client.key \
  https://127.0.0.1:9432/metrics | grep -E '^pgrust_instance_aux_'
```

**Option A — direct native Prometheus scrape (no bridge timer needed):**

```yaml
scrape_configs:
  - job_name: pgrust-aux
    honor_labels: true   # keep identity_info{instance=...}; otherwise Prometheus renames it exported_instance
    scheme: https
    metrics_path: /metrics
    scrape_interval: 15s
    scrape_timeout: 5s
    tls_config:
      ca_file: /etc/pgrust/tls/aux-ca.crt
      cert_file: /etc/pgrust/tls/aux-client.crt
      key_file: /etc/pgrust/tls/aux-client.key
      # server_name must match a SAN of the aux server cert (e.g. localhost or 127.0.0.1)
    static_configs:
      - targets: ['127.0.0.1:9432']
```

The native endpoint serves the `pgrust_instance_aux_*` gauges in §1.3 over the
same mTLS listener and trusted-client-certificate policy as `/v1/status`; use a
dedicated monitoring certificate with a non-admin identity and keep the
listener on a local/private network. Prometheus records a native scrape failure
as `up{job="pgrust-aux"} == 0` (and the gauges become stale/absent);
`PgrustInstanceAuxNotReady` keys off `pgrust_instance_aux_ready`, so add an
`up` alert for the aux job if you rely on the native endpoint for liveness. If
Prometheus cannot hold client certificates (or you use the `node_exporter`
textfile collector), use Option B. W178 live-validated this direct mTLS scrape
against pgrust 0.4-beta with Prometheus 3.17.0 (26 native gauges, six scrapes
over 10 s, target up, 0 alerts; missing/foreign client certs, wrong CA,
plaintext HTTP and POST were also checked).

**Option B — bridge timer → Prometheus textfile.** Run one bridge cycle and
inspect the metrics:

```bash
/usr/local/lib/pgrust/pgrust_aux_bridge.sh --once \
  --url https://127.0.0.1:9432/v1/status \
  --ca-file /etc/pgrust/tls/aux-ca.crt \
  --cert-file /etc/pgrust/tls/aux-client.crt \
  --key-file /etc/pgrust/tls/aux-client.key \
  --timeout 5 \
  --output /var/lib/node_exporter/textfile_collector/pgrust_aux_bridge.prom \
  --state-file /var/lib/pgrust-monitoring/aux-bridge-state.json
grep -E '^pgrust_instance_aux_' \
  /var/lib/node_exporter/textfile_collector/pgrust_aux_bridge.prom
```

Flags: `--url`, `--ca-file`, `--cert-file`, `--key-file` (pair required),
`--timeout` (default 5 s), `--output`, optional `--state-file` (persists last
successful timestamp), `--once`, `--interval` (default 15 s), `--version`,
`--help`. `--insecure` disables certificate verification and is for tests
only; `--input-fixture FILE` reads local status JSON instead of HTTPS for
offline tests. Environment defaults: `PGRUST_AUX_URL`,
`PGRUST_AUX_CA_FILE`, `PGRUST_AUX_CERT_FILE`, `PGRUST_AUX_KEY_FILE`,
`PGRUST_AUX_BRIDGE_OUTPUT`, `PGRUST_AUX_BRIDGE_STATE_FILE`.

Install `pgrust_aux_bridge.sh`/`.py` with the other scripts under
`/usr/local/lib/pgrust/`, install `pgrust-aux-bridge.service` and
`pgrust-aux-bridge.timer` to `/etc/systemd/system/` (adjust `User`, paths,
and cert paths), then:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now pgrust-aux-bridge.timer
systemctl list-timers pgrust-aux-bridge.timer
journalctl -u pgrust-aux-bridge.service -n 50 --no-pager
```

Behavior and safety:

- Metrics are written atomically (temp file in output dir + `os.replace`),
  mode 0644; state (if configured) is written atomically mode 0600.
- On connection/TLS/HTTP/parse failure the bridge overwrites its output with
  `pgrust_instance_aux_up 0`, `pgrust_instance_aux_ready 0`, and the last
  successful timestamp from state if known; `--once` exits non-zero (daemon
  mode retries every `--interval`). `PgrustInstanceAuxNotReady` therefore
  fires after 2m; `fenced`/`crash_restart` are omitted on scrape failure so
  they cannot false-fire from stale data.
- Null JSON fields are omitted; nothing from the response body except the
  selected numeric/label fields is emitted. Warnings contain only the scrape
  stage and exception class, never certificate/key material or secrets.
- Keep the service user able to read the aux CA and client cert/key; restrict
  `/etc/pgrust/tls` and key permissions. Only `/v1/status` (bridge) or
  read-only `GET /metrics` (native) are read; never expose mutating aux routes
  to monitoring.
- If `pgrust.instance_aux=off` or neither native scrape nor bridge is deployed,
  no `pgrust_instance_aux_*` metrics exist and the aux alerts stay silent (use
  `/v1/status` manually or the native/bridge liveness metric when enabled).
- `pgrust-aux-bridge.service` uses `StateDirectory=pgrust-monitoring`, matching
  the watcher; if you use a different state directory, adjust both units.

### 3.6 Connection queue depth from `pgrust: admission stats`

`pgrust: admission stats` is a read-only pgrust simple-query command (not SQL)
that emits one NOTICE:

```
admission stats: max_active_queries active=N waiters=N total_waits=N total_wait_ms=N | connection_queue queued=N total_queued=N served=N timeouts=N hangups=N
```

The watcher regex-parses that exact line from `*.log` files in `--log-dir`
(or `journalctl --journal-unit`) and emits gauges: `pgrust_connection_queue_depth`
(`queued`, used by `PgrustConnectionQueueWaiting`), `pgrust_admission_active_queries`,
`pgrust_admission_queue_depth` (alias of `pgrust_connection_queue_depth`),
`pgrust_admission_stats_waiters`, `pgrust_admission_stats_total_wait_ms`, and
`pgrust_admission_stats_observed_timestamp_seconds`. Values persist in
watcher state until a newer NOTICE is observed; the metric is absent until the
first line is scanned. Schedule the command periodically (e.g. every 15–30 s)
into a watched, postgres-readable log file, or into the watched journal; use
peer auth/local socket and never put passwords in argv:

```cron
# Example cron entry running as postgres (or use a systemd timer):
* * * * * psql -X -q -A -t -h /run/pgrust -p 5432 -U postgres -d postgres \
  -c 'pgrust: admission stats' >> /var/log/pgrust/admission-stats.log 2>&1
```

The file must match `*.log` directly under `--log-dir` (not rotated/compressed)
or be written to a journal unit configured with `--journal-unit`. Verify:

```bash
tail -n 5 /var/log/pgrust/admission-stats.log
grep -E '^pgrust_(connection_queue_depth|admission_)' \
  /var/lib/node_exporter/textfile_collector/pgrust_watcher.prom
```

The gauge is only as fresh as the last scheduled NOTICE line; alert on
`pgrust_admission_stats_observed_timestamp_seconds` staleness if needed. Queue
timeouts are counted separately by the watcher from
`connection admission queue: timeout after ` log lines
(`pgrust_connection_queue_timeouts_total{source}`).

---

## 4. Alert-to-source summary

All alerts in `alerts.yml` are accounted for:

| Category | Alerts | Source |
|---|---|---|
| Availability | `PgrustInstanceDown` | Prometheus `up{job="pgrust"}` scraping `postgres_exporter` |
| Availability | `PgrustHealthcheckUnhealthy`, `PgrustHealthcheckDegraded` | watcher `pgrust_healthcheck_exit_code` |
| Availability | `PgrustSystemdUnitFailed` | `node_exporter` systemd collector |
| Availability | `PgrustInstanceAuxNotReady`, `PgrustInstanceFenced` | native aux `/metrics` scrape or bridge `pgrust_instance_aux_ready`, `_fenced` (opt-in mTLS; see §3.5) |
| HA lease | `PgrustHALeaseInvalid`, `PgrustHALeaseExpiring` | native aux `/metrics` scrape or bridge `pgrust_instance_aux_ha_lease_*` (`ext.ha_lease_*`; only when `pgrust.ha_lease_file` is set; W257) |
| Crash | `PgrustCrashRestartLogged` | watcher `pgrust_crash_log_events_total` |
| Crash | `PgrustAuxReportsCrashRestart` | native aux `/metrics` scrape or bridge `pgrust_instance_aux_crash_restart` (see §3.5) |
| Capacity | `PgrustDiskSpaceHigh/Critical`, `PgrustInodesHigh/Critical` | `node_exporter` filesystem collector (watcher disk metrics are auxiliary) |
| Memory | `PgrustMemoryPressure`, `PgrustMemoryPressureCritical`, `PgrustMemoryGovernorRefusing`, `PgrustMemoryQueryCanceled` | watcher log counters |
| Memory | `PgrustHostMemoryLow/Critical` | `node_exporter` memory collector |
| Connections | `PgrustConnectionsHigh/Critical`, `PgrustAdmissionGateWaiting` | `postgres_exporter` custom queries |
| Connections | `PgrustConnectionQueueTimeouts` | watcher log counter |
| Connections | `PgrustConnectionQueueWaiting` | watcher admission-stats NOTICE parser → `pgrust_connection_queue_depth` (schedule `psql -c 'pgrust: admission stats'` into logs; see §3.6) |
| Reliability | `PgrustChecksumFailure`, `PgrustWalArchiverFailing` | `postgres_exporter` custom queries |
| Reliability | `PgrustReplicationLagHigh/Critical`, `PgrustReplicationBroken`, `PgrustWalReceiverDown` | `postgres_exporter` custom queries (only populated when replication is configured) |
| Backup/drill | `PgrustBackupFailed/Stale`, `PgrustRestoreDrillFailed/Stale`, `PgrustPITRDrillFailed/Stale` | watcher report ingestion |
| TLS | `PgrustTLSCertExpiringSoon/Critical` | watcher `--tls-cert` (also healthcheck `--ssl-cert`/aux bridge) |
| Queries | `PgrustSlowQueriesLogged` | watcher log counter (requires slow-query GUC) |
| Queries | `PgrustLongRunningQueries` | `postgres_exporter` custom query |

---

## 5. Grafana dashboards (W217)

`deploy/monitoring/dashboards/pgrust-overview.json` is the shipped production
dashboard for the metric contracts above. Full details (variables, per-panel
metric/alert mapping, thresholds, provisioning, limits) are in
`deploy/monitoring/dashboards/README.md`; key points:

- **Job assumptions:** default variables `job=pgrust` (postgres_exporter
  scrape; `PgrustInstanceDown` uses `up{job="pgrust"}`), `node_job=node`
  (node_exporter + textfile collector for watcher metrics and host
  `node_*`), `aux_job=pgrust-aux` (direct mTLS native `GET /metrics`; set
  `aux_job=node`/`aux_instance=<node target>` if using the aux bridge
  textfile), `mountpoint=/var/lib/pgrust` (host filesystem panels). Variables
  `instance`, `node_instance`, `aux_instance` are multi-select/All filters;
  `datasource` is a Prometheus datasource picker referenced as `${datasource}`
  everywhere (no hardcoded uid/credentials). All SQL panels include
  `job=~"$job", instance=~"$instance"`, watcher/host panels include
  `job=~"$node_job", instance=~"$node_instance"`, and aux panels include
  `job=~"$aux_job", instance=~"$aux_instance"`.
- **Provisioning:** copy `deploy/monitoring/dashboards/pgrust-overview.json` to
  `/var/lib/grafana/dashboards/pgrust/` and
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml` to
  `/etc/grafana/provisioning/dashboards/pgrust.yaml` (adjust paths), configure
  the Prometheus datasource separately in Grafana (keep credentials outside
  this repo), then reload Grafana. Manual UI import also works: select the
  Prometheus datasource when prompted; uid is `pgrust-overview`.
- **Thresholds:** panel visual thresholds mirror `alerts.yml` where an alert
  exists (healthcheck 1/2, connections 80%/90%, disk/inodes 80%/90%, host
  memory used >90%/>95%, replication lag 30s/300s, TLS expiry 14d/3d, backup
  stale 26h, restore stale 8d, PITR stale 92d, slow queries >10/10m, crash
  events >0, etc.). Alert rules remain the alerting source of truth.
- **Validation:** `python3 scripts/ops/test_monitoring_dashboards.py` (and
  `--self-test`, `--json`) validates statically; explicit `SKIP` is printed
  when local `promtool` is absent (W217 also checked the generated 78-rule
  expression file with digest-pinned container `promtool check rules`:
  `SUCCESS: 78 rules found`). It checks all dashboard PromQL expressions
  against parsed metric allowlists from `alerts.yml`,
  `postgres_exporter.yml`/`metrics_queries.sql`,
  `crates/backend/postmaster/instaux/src/metrics.rs`,
  `pgrust_aux_bridge.py`, and `pgrust_metrics_watcher.py`, and requires all
  **36 SQL** (10 alert contract + 26 W229 diagnostic pool metrics), 36 native
  aux (29 core + 7 optional W257 HA lease gauges), 26 watcher, and 2 bridge
  timestamp metrics to be covered.
  `tests/test_dashboards.py` runs it in the existing
  `deploy/monitoring/tests` unittest discovery and checks the W229
  exporter/mirror SQL contract.
- **W257 HA-lease row:** `HA lease (W256/W257, optional pgrust.ha_lease_file)`
  adds 2 panels (ids 66-67) after row id 65: validity/remaining_ms/
  wall_remaining_ms and term/epoch/role_info/block_info. Series are emitted
  only when `pgrust.ha_lease_file` is configured (`ext.ha_lease_*` via bridge
  or native `/metrics` gauges); otherwise panels show No data and the two
  alerts stay silent. See §3.5 for the underlying lease model and
  `docs/production/ha-observability-w257.md`.
- **W229 memory-pool row:** `Hearth memory pool (W229, optional
  pgrust_memory_pool view)` adds 10 panels (ids 55-64) covering claimed/warm/
  in-use/lazy/resident/warm-target/moved-vmas bytes, warm-free split by
  `part`, in-use top tags, pool/allocator/build/idle-tail flags, idle-tail
  release/work counters, allocator info, resident sweep age, and warm-free
  share of claimed bytes. Interpretation: `claimed_bytes` is OS-claimed pool
  RAM, `warm_free_bytes` is free-but-retained pool memory (split by `part`),
  `in_use_total_bytes` is live tagged bytes (sum of `in_use_bytes{tag}`),
  `resident_bytes` is present-less-metadata from the most recent purger sweep
  (age in `resident_age_ms`). The ~1 MB/conn retention discussed in
  `docs/production/connection-memory-analysis.md` shows up as high
  `warm_free_bytes`/`claimed_bytes` and `resident_bytes` with
  `idle_tail_active` 1; idle-tail cuts increment `idle_tail_*_total` and
  return resident bytes (W64/W128: `PGRUST_POOL_IDLE_TAIL=1` cut ~0.94 MB/conn
  at 500 connections; ≤1 MB/conn target is still unmet). Under mimalloc
  (`allocator="mimalloc"`, `pool_allocates=0`) Hearth fields are zeros/off and
  resident series are absent; remaining mimalloc-specific fields are not
  covered by this row.
- **Limits:** W217/W229 were static validation only; **W234 live-validated**
  real `postgres_exporter`/Prometheus scraping and PromQL (105 dashboard
  targets + 39 alert expressions at that time, 0 parse/type errors; W257
  dashboard has 112 targets and 41 rules, statically validated) plus Grafana 13.4.1
  file-provisioned datasource/dashboard API load and live `/api/ds/query`
  (7/7) on one local arm64 Docker host. Still open: no Grafana image
  render/screenshot or browser UI (stock image has no renderer plugin), no
  Alertmanager notification delivery retest, no multi-host/clean-host/x86_64/
  hosted CI, aux mTLS/watcher/standby fixtures not deployed live in W234
  (their targets legitimately empty), no recording rules, optional extension/
  non-pool memory-broker panels (budget/broker/ladder/settings) still not
  dashboarded; metrics stay absent (panels show No data) until the
  corresponding exporter, textfile/aux/mTLS source, report wiring, and (for
  the pool row) `scripts/memory-broker-views.sql` are deployed. Pool gauges
  are diagnostic only (no alert rule/severity/threshold contract);
  mimalloc-specific fields remain limited.

---

## 6. Validation commands

```bash
# Shell syntax/lint
bash -n deploy/monitoring/pgrust_metrics_watcher.sh
bash -n deploy/monitoring/pgrust_aux_bridge.sh
bash -n deploy/monitoring/healthcheck.sh
bash -n deploy/monitoring/live_observability_drill.sh
bash -n deploy/monitoring/live_observability_check.sh
shellcheck deploy/monitoring/pgrust_metrics_watcher.sh deploy/monitoring/pgrust_aux_bridge.sh \
  deploy/monitoring/healthcheck.sh deploy/monitoring/live_observability_drill.sh \
  deploy/monitoring/live_observability_check.sh   # if installed

# Python syntax
python3 -m py_compile deploy/monitoring/pgrust_metrics_watcher.py \
  deploy/monitoring/pgrust_aux_bridge.py deploy/monitoring/tests/test_monitoring.py

# YAML parsing (Ruby stdlib Psych; or PyYAML if installed)
ruby -ryaml -e 'YAML.load_file("deploy/monitoring/alerts.yml"); YAML.load_file("deploy/monitoring/postgres_exporter.yml"); puts "YAML OK"'
python3 -c 'import yaml; [yaml.safe_load(open(p)) for p in ("deploy/monitoring/alerts.yml","deploy/monitoring/postgres_exporter.yml")]' 2>/dev/null || true

# Bridge + watcher + healthcheck-process + dashboard unit/fixture/mTLS-mock regressions
python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v
deploy/monitoring/pgrust_aux_bridge.sh --help
deploy/monitoring/pgrust_metrics_watcher.sh --help

# Dashboard static validation (stdlib; explicit promtool SKIP if absent)
python3 scripts/ops/test_monitoring_dashboards.py
python3 scripts/ops/test_monitoring_dashboards.py --self-test
python3 scripts/ops/test_monitoring_dashboards.py --json

# W178 offline tests + disposable Docker live drill (no host ports; pinned images)
bash scripts/ops/test_observability_live_drill.sh
deploy/monitoring/live_observability_drill.sh --check
deploy/monitoring/live_observability_drill.sh --dry-run
deploy/monitoring/live_observability_drill.sh \
  --artifact-dir "${PGRUST_ARTIFACT_DIR:-/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/out/arm64}" \
  --evidence-dir /tmp/pgrust-observability-evidence --observe-seconds 10

# Alert unit tests (all 41 rules, firing cases + healthy baseline)
docker run --rm --entrypoint /bin/promtool \
  -v "$PWD:/repo:ro" \
  prom/prometheus@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c \
  test rules /repo/deploy/monitoring/tests/alerts_unit_tests.yml

# Native instance_aux /metrics endpoint (Rust unit tests; e2e needs PGRUST_BIN/PGBIN)
cargo test --locked --offline -p instaux --lib
cargo test --locked --offline -p instaux --no-run
# With a running pgrust server + aux PKI:
# curl -sS --fail-with-body --cacert CA --cert CLIENT --key KEY \\
#   https://127.0.0.1:9432/metrics | grep -E '^pgrust_instance_aux_'
# Optional Prometheus text lint: promtool check metrics < /tmp/aux.prom

# Optional systemd unit syntax check where systemd is installed:
systemd-analyze verify deploy/monitoring/pgrust-aux-bridge.service \
  deploy/monitoring/pgrust-aux-bridge.timer 2>/dev/null || true

# Watcher help and synthetic smoke test in temp dirs
deploy/monitoring/pgrust_metrics_watcher.sh --help
TMP=$(mktemp -d)
mkdir -p "$TMP/logs" "$TMP/crash" "$TMP/reports"
printf '{"timestamp_utc":"2026-12-22T00:00:00Z","exit_code":1}\n' > "$TMP/crash/crashes.jsonl"
printf '2026-12-22T00:00:00Z memory watchdog: memory use 91%% of limit crossed the 90%% tier: usage=1\n' > "$TMP/logs/supervisor.log"
printf 'RESTORE_DRILL_OK mode=local\nEXIT_CODE=0\n' > "$TMP/reports/restore-drill.log"
deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output "$TMP/pgrust.prom" --state-file "$TMP/state.json" \
  --data-dir "$TMP" --log-dir "$TMP/logs" --artifact-dir "$TMP/crash" \
  --report-dir "$TMP/reports" --no-healthcheck
cat "$TMP/pgrust.prom"
# Re-run: counters must not increase again (state offsets)
deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output "$TMP/pgrust.prom" --state-file "$TMP/state.json" \
  --data-dir "$TMP" --log-dir "$TMP/logs" --artifact-dir "$TMP/crash" \
  --report-dir "$TMP/reports" --no-healthcheck
grep pgrust_crash_log_events_total "$TMP/pgrust.prom"
```

Manual SQL verification on a scratch server:

```bash
psql -X -v ON_ERROR_STOP=1 -h /run/pgrust -p 5432 -U postgres -d postgres \
  -f deploy/monitoring/metrics_queries.sql
```

If `postgres_exporter` is available: run it with
`--extend.query-path=deploy/monitoring/postgres_exporter.yml` and check
`pg_exporter_user_queries_load_error{filename="..."} == 0` (v0.21.1 metric
name) and the expected `pgrust_*` samples. Live validation results and exact
commands are in `docs/production/observability-live-results.md`.

---

## 7. Known gaps and limitations

- **Live validation is a single disposable Linux primary:** W178/W195 ran 39 rules (W257 adds two optional HA lease rules, 41 total, validated locally with promtool 3.17.0 check rules/test rules + healthy baseline)
  `promtool check rules` and load in Prometheus 3.17.0; W58/W101/W178
  live-validated the exporter custom SQL, least-privilege `pgrust_monitor`
  role, watcher/healthcheck, opt-in `instance_aux` mTLS bridge and native
  `/metrics` scrape (26 gauges at that time; W257 adds 7 optional HA lease gauges, 41 alert unit tests including firing/healthy
  cases; see `docs/production/observability-live-results.md`). W195 then
  live-validated a real node_exporter 1.13.1 textfile scrape of the watcher
  (healthcheck exit_code 0/2 through node_exporter and Prometheus job
  `node`), a real Alertmanager 0.35.1 firing+resolved webhook notification
  for `PgrustInstanceDown` (labelled live test-copy `for: 0s`; production
  `for: 2m` unchanged), and positive standby replication metrics from a
  `pg_basebackup`-cloned pgrust hot standby (streaming=1, lag gauge,
  WAL-receiver=1; the exporter role needs REPLICATION visibility for
  `pg_stat_replication` rows). W217 shipped statically validated Grafana
  dashboards (`dashboards/pgrust-overview.json` + provisioning example); still
  unvalidated here: live Grafana server/datasource provisioning/rendering,
  multi-host/clean-host deployments, real notification receivers, and
  x86_64/hosted CI. Confirm view
  population/privileges on your own scratch server.
  `postgres_exporter` custom-query support is version-dependent; pin a version
  that still honors `--extend.query-path` (tested 0.21.1; deprecated upstream —
  or convert to an equivalent SQL exporter/recording rules if upstream removes
  it).
- **`pgrust_connection_queue_depth` is log-bridged, not SQL-backed.** No SQL
  view exists; only `pgrust: admission stats` NOTICE output has `queued=`. The
  watcher parses that exact line from `--log-dir`/journal; if you do not
  schedule the psql command, the metric stays absent (alert silent). The gauge
  is only as fresh as the last observed NOTICE; check
  `pgrust_admission_stats_observed_timestamp_seconds`. The command must run
  with a role allowed to run pgrust debug commands (e.g. `postgres` over the
  local socket) and its output log must be readable by the watcher.
- **`instance_aux` metrics require opt-in mTLS deployment.** Either scrape the
  native read-only `GET /metrics` endpoint with Prometheus `tls_config` client
  certs or run `pgrust_aux_bridge.sh`/`pgrust-aux-bridge.service` over mTLS;
  `pgrust.instance_aux=on`, server cert/key/CA, and a monitoring client
  cert/key must already be configured. If aux is disabled or neither native
  scrape nor bridge timer is enabled, `pgrust_instance_aux_*` metrics are
  absent and the aux alerts stay silent. On a bridge scrape failure the bridge
  writes `up 0` and `ready 0` (non-zero `--once` exit) and omits
  `fenced`/`crash_restart`; native scrape failures are reflected by Prometheus
  `up`/missing samples. Never expose mutating aux routes to monitoring. The
  native/bridge TLS-expiry gauges are not a replacement for the watcher unless
  you map `pgrust_instance_aux_tls_not_after_timestamp_seconds` in
  dashboards/alerts. The native `/metrics` endpoint has local Rust
  unit/compiled-e2e coverage and W178 live Prometheus 3.17.0 mTLS scrape/API
  coverage (`prometheus.yml` in the drill; `honor_labels: true` preserves
  `identity_info{instance}`); the bridge was live-validated in W58.
- **Drill alerts depend on operator report wiring.** Without
  `--backup-report`/`--report-dir`, drill metrics are absent (alerts silent).
  The watcher does not schedule backups/drills and does not verify report
  authenticity; treat report files as trusted local state.
- **Log scans cover exact substrings** (`was terminated by signal`,
  `all server processes terminated; reinitializing`, etc.) and
  `duration: N ms`. Rotated/compressed logs not matching `*.log` are not read.
  First run backfills existing files; deleting state re-scans/duplicates
  counters. With `--journal-unit` plus file logs, each source keeps its own
  counter and duplicate real events appear under multiple `source` labels.
- **Watcher healthcheck runs under the watcher's user.** Running as root makes
  `healthcheck.sh`'s PGDATA write test non-authoritative (detail notes it);
  run as `postgres` or the deployment's service user. Healthcheck exit 3
  (usage/exec failure) counts as unhealthy for the `>=2` alert. W178 fixed
  `healthcheck.sh`'s process fallback to skip inaccessible/zombie/wrapper
  PIDs when scanning `pgrep` matches (a root-owned `su ... -D PGDATA` wrapper
  could otherwise make the process check falsely critical under the postgres
  user); regression test in `tests/test_monitoring.py`.
- **TLS checks require `openssl`.** Missing `openssl` or an unreadable cert
  emits expiry `0`, intentionally tripping the critical alert. Certificate
  renewal/reload remains an operator procedure (see security runbook).
- **Disk metrics use `path`; alert rules use `node_filesystem_*`.** Keep
  `node_exporter` filesystem collector (and mountpoint labels) for
  `PgrustDiskSpace*`/`PgrustInodes*`; watcher disk metrics are diagnostic.
- **Node memory/systemd metrics** require `node_exporter` (systemd collector on
  Linux); the watcher does not scrape host memory or unit state.
- **`pgrust_replication_expected_standbys` is a literal in YAML** (default 0
  disables `PgrustReplicationBroken`); edit it per deployment/standby count.
- **`promtool`/live Prometheus validation was run on 2026-12-22 (W58/W101)
  and 2026-12-23 (W178)** (promtool 3.17.0: `check rules` 39 rules,
  `check config`, `test rules` 40 cases, live mTLS native `/metrics` +
  exporter scrape/query/rule load; see
  `docs/production/observability-live-results.md`). The watcher textfile
  has one Prometheus naming-style lint (`pgrust_admission_stats_total_wait_ms`
  abbreviated unit; Prometheus scrapes it fine) and the exporter's default
  `pg_*` collectors have upstream naming lint warnings; re-run promtool with
  your pinned version.
- **`postgres_exporter` default collectors** may emit overlapping `pg_*`
  metrics; this config only guarantees the `pgrust_*` custom metrics. Use
  `--no-collector.*` or `--disable-default-metrics` if you want only custom
  queries (note `pg_exporter_user_queries_load_error` then still reports load
  errors).
- **W229 pool metrics need the optional view and were statically validated
  only.** Apply `scripts/memory-broker-views.sql` as superuser before the
  `pgrust_memory_pool*` queries can return samples; no live
  `postgres_exporter`/Prometheus/Grafana scrape or dashboard render was run in
  W229. No new alert rules were added for the pool gauges. The dashboard
  covers Hearth pool fields only; mimalloc-specific fields remain
  mimalloc-specific/limited, and the ≤1 MB/conn target is not reduced or
  claimed by this observability work. Multi-host, clean-host, x86_64, and
  hosted CI validation remain open.
