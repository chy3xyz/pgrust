# pgrust Grafana dashboards (W217, W229 memory pool)

Production dashboard artifacts for the observability stack in
`deploy/monitoring/`:

| File | Purpose |
|---|---|
| `pgrust-overview.json` | Grafana dashboard `pgrust-overview` (`schemaVersion` 39): 67 panel entries (7 rows + 60 `stat`/`timeseries` panels) with 112 PromQL targets, 8 template variables. Covers all 36 SQL metrics (10 alert contract + 26 W229 diagnostic `pgrust_memory_pool_*`), all 36 native `pgrust_instance_aux_*` gauges (29 core + 7 optional W257 HA lease gauges), all 26 watcher textfile metrics, aux bridge timestamps, `node_exporter` host capacity, and `up`. |
| `dashboards-provisioning.yaml` | Example Grafana file-provisioning provider for `/var/lib/grafana/dashboards/pgrust` (no credentials, no datasource secrets). |
| `README.md` | This document: scrape/job assumptions, variables, panel/metric mapping, provisioning steps, validation, and limits. |

The dashboard itself contains no secrets, no hardcoded datasource uid, no
inline credentials, and no raw SQL/log text. All panels use the
`${datasource}` template variable for their Prometheus datasource.

---

## 1. Prometheus scrape/job label assumptions

The default variable values match the example scrape configurations in
`deploy/monitoring/README.md` (§2 and §3.5). If your deployment uses different
job names, change the corresponding dashboard variable; do not hardcode job
names into alert rules unless you also relabel.

| Job variable (default) | Source / scrape config | Metrics used by the dashboard |
|---|---|---|
| `job` (`pgrust`) | Prometheus scrape of external `postgres_exporter` (`postgres_exporter.yml` custom queries). `PgrustInstanceDown` uses `up{job="pgrust"}`. Target `instance` label is per deployment (example `pgrust-main`). | `pgrust_connections_current`, `pgrust_connections_max`, `pgrust_admission_gate_waiters`, `pgrust_active_queries_over_60s`, `pgrust_checksum_failures_total`, `pgrust_replication_lag_seconds`, `pgrust_replication_streaming_standbys`, `pgrust_replication_expected_standbys`, `pgrust_wal_receiver_connected`, `pgrust_wal_archiver_failing`; W229 diagnostic `pgrust_memory_pool_*` (requires optional view); `up`. |
| `node_job` (`node`) | Prometheus scrape of external `node_exporter` with `--collector.textfile.directory` (watcher textfile) and filesystem/memory/systemd collectors. Watcher metrics arrive through the `node` job/instance labels, not through `pgrust`. | Host `node_filesystem_avail_bytes`, `node_filesystem_size_bytes`, `node_filesystem_files`, `node_filesystem_files_free`, `node_memory_MemAvailable_bytes`, `node_memory_MemTotal_bytes`, `node_systemd_unit_state`; watcher `pgrust_healthcheck_exit_code`, `pgrust_crash_log_events_total`, memory watchdog/governor/cancel counters, admission queue/notice gauges, slow-query counter, disk gauges, TLS expiry, backup/restore/PITR reports, `pgrust_watcher_last_run_timestamp_seconds`. |
| `aux_job` (`pgrust-aux`) | Direct Prometheus mTLS scrape of the opt-in `pgrust.instance_aux` native read-only `GET /metrics` endpoint (`honor_labels: true` recommended to preserve `identity_info{instance}`; otherwise Prometheus stores it as `exported_instance`). For `pgrust_aux_bridge.sh` textfile deployments set `aux_job=node` and `aux_instance` to the node_exporter target (the bridge file is collected by `node_exporter`). | All 36 `pgrust_instance_aux_*` gauges from `crates/backend/postmaster/instaux/src/metrics.rs` (29 core + 7 optional W257 HA lease gauges emitted only when `pgrust.ha_lease_file` is configured), plus bridge-only `pgrust_instance_aux_last_success_timestamp_seconds` / `_scrape_timestamp_seconds` when using the bridge. |

Important label caveats:

- `postgres_exporter` must keep `--metric-prefix=pg` (default) so custom query
  keys emit the exact `pgrust_*` names (see `deploy/monitoring/README.md` §1.1).
- The watcher textfile is only scraped when `node_exporter` runs with
  `--collector.textfile.directory=<dir>` and the `.prom` file is readable
  (mode `0644`); metrics absent because a source is not deployed intentionally
  show "No data" rather than false zeros.
- Native `pgrust.instance_aux` metrics require opt-in `pgrust.instance_aux=on`,
  server cert/key/CA, and a trusted monitoring client certificate. If aux is
  disabled and no bridge timer is enabled, the aux panels/alerts stay silent.
- `pgrust_connection_queue_depth` and admission-stats gauges require scheduling
  `psql -c 'pgrust: admission stats'` into a watched log/journal (see
  `deploy/monitoring/README.md` §3.6). Without it those panels are absent.
- `pgrust_replication_expected_standbys` is a literal in
  `postgres_exporter.yml` (0 disables `PgrustReplicationBroken`); edit it per
  deployment. Replication metrics are absent without standbys.
- Backup/restore/PITR gauges are absent until report wiring exists
  (`--report-dir`/`--backup-report` etc, see `deploy/monitoring/README.md`
  §3.4).
- W229 `pgrust_memory_pool_*` metrics are absent until a superuser applies
  `scripts/memory-broker-views.sql` (the optional `pgrust_memory_pool` view,
  OID 9082). If the view is missing the pool exporter queries error and the
  pool panels show "No data"; apply the view (or remove the pool query keys
  from a copy of the exporter config). `resident_bytes`/`resident_age_ms` are
  additionally absent before the first purger present sweep and when the pool
  is off; under `PGRUST_ALLOCATOR=mimalloc` Hearth pool fields read zero/off
  and the allocator panel label is `mimalloc`.

## 2. Template variables

| Variable | Type | Default | Purpose |
|---|---|---|---|
| `datasource` | datasource (`prometheus`) | Grafana's selected Prometheus datasource | Referenced by every panel/target datasource as `${datasource}`. No hardcoded datasource uid. |
| `job` | query `label_values(up, job)` | `pgrust` | postgres_exporter scrape job for SQL contract panels and `PgrustInstanceDown` status. |
| `instance` | query `label_values(up{job="$job"}, instance)` | All | Multi-select/filter by pgrust target instance (one dashboard works per instance or across hosts; select one for a focused view). |
| `node_job` | query `label_values(up, job)` | `node` | node_exporter scrape job for host and watcher-textfile metrics. |
| `node_instance` | query `label_values(up{job="$node_job"}, instance)` | All | Multi-select/filter node_exporter targets/hosts. |
| `aux_job` | query `label_values(up, job)` | `pgrust-aux` | Native mTLS aux scrape job (or `node` when using the aux bridge textfile). |
| `aux_instance` | query `label_values(up{job="$aux_job"}, instance)` | All | Multi-select/filter aux targets/hosts. |
| `mountpoint` | query `label_values(node_filesystem_avail_bytes, mountpoint)` | `/var/lib/pgrust` | Filesystem mountpoint for host disk/inode panels (adjust per deployment; PGDATA/WAL/logs may be separate mounts). |

Multi-host operation: each panel filters by the selected `instance` /
`node_instance` / `aux_instance` regex (All = `.*`). Select a single instance
for a per-primary/standby view, or All for a fleet overview; label legends
include the instance label.

## 3. Panel/metric mapping and alert thresholds

Rows and panel groups in `pgrust-overview.json`:

1. **Status & availability** — `up` (`PgrustInstanceDown`), watcher
   `pgrust_healthcheck_exit_code` (`PgrustHealthcheckUnhealthy` >=2,
   `PgrustHealthcheckDegraded` ==1), `pgrust_instance_aux_up/ready`
   (`PgrustInstanceAuxNotReady`), `pgrust_instance_aux_fenced` /
   `pgrust_instance_aux_crash_restart` (`PgrustInstanceFenced`,
   `PgrustAuxReportsCrashRestart`), `node_systemd_unit_state{name="pgrust.service",state="failed"}`
   (`PgrustSystemdUnitFailed`).
2. **Instance aux (mTLS `/metrics` or bridge textfile)** — all 36 native
   gauges: `up`, `ready`, `probe_startup_ok`, `probe_live_ok`, `fenced`,
   `crash_restart`, `role_info`, `server_state_info`, `epoch`, `identity_info`,
   `timeline`, `sample_age_ms`, `liveness_seq`, `liveness_source_info`,
   `wal_budget_bytes`, `connections_current`, `connections_max`, `term`,
   `write_wedged`, `liveness_commit_age_ms`, data/wal
   `disk_{total,avail,used}_bytes`, `lag_bytes`, `lag_ms`,
   `tls_not_after_timestamp_seconds`, optional W257
   `ha_lease_{valid,remaining_ms,wall_remaining_ms,term,epoch,role_info,block_info}`;
   plus bridge-only `last_success_timestamp_seconds` /
   `scrape_timestamp_seconds`. TLS panel
   thresholds mirror the 14d warning / 3d critical alert baselines (authoritative
   alert metric is watcher `pgrust_tls_cert_expiry_timestamp_seconds`).
3. **SQL contract (postgres_exporter)** — the 10 alert-contract names from
   `postgres_exporter.yml`/`metrics_queries.sql`: connections current/max +
   80%/90% utilization (`PgrustConnectionsHigh/Critical`),
   `pgrust_admission_gate_waiters` (`PgrustAdmissionGateWaiting`),
   `pgrust_active_queries_over_60s` (`PgrustLongRunningQueries`),
   `pgrust_checksum_failures_total` 5m increase (`PgrustChecksumFailure`),
   `pgrust_replication_lag_seconds` 30s/300s (`PgrustReplicationLagHigh/Critical`),
   `pgrust_replication_streaming_standbys` vs
   `pgrust_replication_expected_standbys` (`PgrustReplicationBroken`),
   `pgrust_wal_receiver_connected` (`PgrustWalReceiverDown`),
   `pgrust_wal_archiver_failing` (`PgrustWalArchiverFailing`); plus the 26
   W229 `pgrust_memory_pool_*` diagnostics detailed in row 6 (no alert rule).
4. **Watcher textfile (node_exporter)** — all 26 watcher metrics:
   `pgrust_healthcheck_exit_code` history, `pgrust_watcher_last_run_timestamp_seconds`
   freshness, `pgrust_crash_log_events_total` 15m increase
   (`PgrustCrashRestartLogged`), `pgrust_memory_watchdog_tier_events_total`
   (`PgrustMemoryPressure`, `PgrustMemoryPressureCritical` 90/95),
   `pgrust_memory_governor_refused_total` (`PgrustMemoryGovernorRefusing`),
   `pgrust_memory_cancel_events_total` (`PgrustMemoryQueryCanceled`),
   `pgrust_connection_queue_depth`/`pgrust_admission_queue_depth`/
   `pgrust_admission_active_queries`/`pgrust_admission_stats_waiters`/
   `pgrust_admission_stats_total_wait_ms`/
   `pgrust_admission_stats_observed_timestamp_seconds`
   (`PgrustConnectionQueueWaiting`), `pgrust_connection_queue_timeouts_total`
   5m increase (`PgrustConnectionQueueTimeouts`),
   `pgrust_slow_query_log_events_total` 10m increase >10
   (`PgrustSlowQueriesLogged`), `pgrust_disk_path_present`/`used_percent`/
   `free_bytes`/`total_bytes`/`inodes_used_percent` (watcher diagnostic
   statvfs; authoritative `PgrustDiskSpace*`/`PgrustInodes*` alerts use
   `node_filesystem_*`), `pgrust_tls_cert_expiry_timestamp_seconds`
   (`PgrustTLSCertExpiringSoon` <14d, `PgrustTLSCertExpiringCritical` <3d),
   backup/restore/PITR `*_last_exit_code` and `*_last_success_timestamp_seconds`
   (`PgrustBackupFailed/Stale`, `PgrustRestoreDrillFailed/Stale`,
   `PgrustPITRDrillFailed/Stale`).
5. **Host capacity (node_exporter)** — filesystem used % and inode used %
   (`PgrustDiskSpaceHigh/Critical`, `PgrustInodesHigh/Critical`, 80%/90%),
   host memory available/used %
   (`PgrustHostMemoryLow/Critical`, available <10%/<5% i.e. used >90%/>95%).
6. **Hearth memory pool (W229, optional `pgrust_memory_pool` view)** —
   postgres_exporter query keys `pgrust_memory_pool`,
   `pgrust_memory_pool_resident`, `pgrust_memory_pool_warm`,
   `pgrust_memory_pool_in_use`, `pgrust_memory_pool_allocator` (panels 55-64,
   row id 54):
   - **Memory pool bytes:** `claimed_bytes`, `warm_free_bytes`,
     `in_use_total_bytes`, `lazy_committed_bytes`, `resident_bytes`,
     `warm_target_bytes`, `moved_vmas_bytes`.
   - **Memory pool warm free split:** `warm_bytes{part}` (zero/dirty/central/
     shelved/dead/stranded/parked/waste).
   - **Memory pool in-use by tag (top 10):** `in_use_bytes{tag}` (16 bounded
     tags; sum equals `in_use_total_bytes`).
   - **State & build flags:** `pool_allocates`, `pool_on`, `hearth_default`,
     `global_build`; **Idle-tail flags:** `idle_tail_default`,
     `idle_tail_switch`, `idle_tail_active`.
   - **Idle-tail counters:** `idle_tail_bytes_total`, `idle_tail_runs_total`,
     `idle_tail_cuts_total`, `idle_tail_defers_total`,
     `idle_tail_splits_total`, `idle_tail_stops_total`, `idle_tail_ns_total`,
     `idle_tail_max_ns` (cumulative since server start; exported as gauges
     with `_total` names).
   - **Allocator / resident / ratio:** `allocator_info{allocator}` (hearth or
     mimalloc), `resident_age_ms`, and a warm-free share stat
     `100 * warm_free_bytes / claimed_bytes` (visual diagnostic, no alert).
   - Interpretation: `claimed_bytes` is pool RAM claimed from the OS;
     `warm_free_bytes` is free-but-retained pool memory (split by `part`);
     `in_use_total_bytes` is live tagged memory; `resident_bytes` is
     present-less-metadata from the last purger sweep (age `resident_age_ms`).
     High `warm_free_bytes`/`claimed_bytes` and `resident_bytes` while
     `idle_tail_active=1` is the ~1 MB/conn retained-pool signal from
     `docs/production/connection-memory-analysis.md`; `idle_tail_*_total`
     counters show whether tail cuts are returning resident bytes. These
     panels are diagnostic only — no alert rule, severity, or threshold
     contract. Under mimalloc the Hearth fields are zero/off, resident series
     are absent, and mimalloc-specific fields remain limited.

7. **HA lease (W257, optional `pgrust.ha_lease_file`)** — panels 66-67 after
   row id 65: `ha_lease_valid`, `ha_lease_remaining_ms` (min monotonic/wall
   deadline), `ha_lease_wall_remaining_ms`, `ha_lease_term`, `ha_lease_epoch`,
   `ha_lease_role_info{role}`, `ha_lease_block_info{block}`. All series are
   emitted only when HA is configured (aux `ext.ha_lease_*` or native
   `/metrics`); `PgrustHALeaseInvalid` fires when valid=0 for 1m,
   `PgrustHALeaseExpiring` warns when valid=1 and remaining_ms<2000 for 30s.
   Panels are diagnostic; see `docs/production/ha-observability-w257.md`.

Panel thresholds mirror the alert rule thresholds where an alert exists, but
the alert rules in `alerts.yml` remain the alerting source of truth; dashboard
thresholds are visual only. Tune `postgres_exporter.yml` expected standbys,
watcher intervals/report paths, and `mountpoint` to your deployment.

## 4. Provisioning and import steps

The dashboard uses only standard Grafana JSON (schemaVersion 39: rows, stat,
timeseries) and the `${datasource}` variable. It contains no credentials and
no datasource URL/auth configuration.

### File provisioning (recommended)

1. Install/copy `deploy/monitoring/dashboards/pgrust-overview.json` to the
   Grafana dashboard directory, for example:
   ```bash
   sudo install -d -m 0755 /var/lib/grafana/dashboards/pgrust
   sudo install -m 0644 deploy/monitoring/dashboards/pgrust-overview.json \
     /var/lib/grafana/dashboards/pgrust/pgrust-overview.json
   ```
2. Copy/adjust `deploy/monitoring/dashboards/dashboards-provisioning.yaml` to
   `/etc/grafana/provisioning/dashboards/pgrust.yaml` (adjust `options.path`
   if your Grafana uses a different dashboards directory):
   ```bash
   sudo install -m 0644 deploy/monitoring/dashboards/dashboards-provisioning.yaml \
     /etc/grafana/provisioning/dashboards/pgrust.yaml
   ```
3. Configure the Prometheus datasource in Grafana through your existing
   datasource provisioning/UI (not shipped here; keep credentials in Grafana
   provisioning secrets or your secrets manager, never in this repo/dashboard).
4. Reload/restart Grafana (`systemctl reload grafana-server` or
   `systemctl restart grafana-server` depending on packaging) and open
   **Dashboards → pgrust → pgrust Observability Overview** (`uid=pgrust-overview`).
5. Select the Prometheus datasource in the `datasource` variable drop-down if
   the dashboard does not automatically bind a default; verify `job`,
   `node_job`, `aux_job`, and `mountpoint` resolve to your scrape labels. If a
   variable is empty, check Prometheus `/targets` and the example scrape config
   in `deploy/monitoring/README.md`.

### Manual import (UI/API)

1. Grafana **Dashboards → New → Import** (or `POST /api/dashboards/import`
   with your own auth) and upload `pgrust-overview.json`.
2. Choose the Prometheus datasource when prompted (the dashboard's
   `datasource` variable is bound to it at runtime; no hardcoded uid is
   embedded).
3. Save/import; the dashboard uid is `pgrust-overview`. No secrets are needed
   inside the dashboard JSON.

## 5. Validation and limits

Static validation (stdlib Python only, no Grafana server required):

```bash
python3 scripts/ops/test_monitoring_dashboards.py
python3 scripts/ops/test_monitoring_dashboards.py --self-test
python3 scripts/ops/test_monitoring_dashboards.py --json
```

The validator parses the dashboard JSON and checks:

- valid JSON, `schemaVersion` >= 36, `uid`/filename match, title/tags, unique
  positive panel ids, valid 24-column grid positions without overlap, target
  `refId`s and non-empty `expr`s;
- `datasource` template variable and `${datasource}` references on panels,
  targets, and query variables; every `$var` reference resolves to a defined
  template variable;
- every metric/identifier in every PromQL expression is known from the parsed
  contracts (`alerts.yml` expressions, `postgres_exporter.yml`/
  `metrics_queries.sql` SQL metrics, `instaux/src/metrics.rs` native gauges,
  `pgrust_aux_bridge.py` bridge timestamps, `pgrust_metrics_watcher.py`
  watcher metrics, and `node_*`/`up` from alerts) and fails closed on unknown
  or misnamed metrics, parser/source drift, or duplicate/secret-like keys and
  credential patterns;
- dashboard coverage of all 36 SQL (10 alert + 26 W229 pool diagnostic), 36
  native aux (29 core + 7 optional W257 HA lease), 26 watcher, and 2 bridge
  timestamp metrics;
- `queries.sql` still contains the expected observability queries including
  `pgrust_memory_pool`; the exporter YAML still queries that view;
- optional `promtool check rules` on a temporary generated file with all
  dashboard expressions when a local `promtool` binary is available; if
  `promtool` is absent the validator prints an explicit `SKIP` line and still
  performs static checks. W217 ran `promtool check rules` on the generated
  78-expression file inside the digest-pinned cached
  `prom/prometheus@sha256:a6f2ddb4...` image (`SUCCESS: 78 rules found`);
  W229's 105-expression dashboard file was checked in the same cached image:
  **`SUCCESS: 105 rules found`** (see §5 / `docs/production/observability-live-results.md` W229).

Limits: W217/W229 validated the dashboard statically only; W257 extends it
statically with the HA lease row (67 panels / 112 targets; validator PASS).
**W234 live-validated** it on one local arm64 Docker host at that time: all 105 targets passed
Prometheus 3.17.0 API instant/range validation (0 parse/type errors; 41
non-empty, 64 legitimately empty without aux/watcher/standby/systemd/TLS-
report fixtures), and Grafana 13.4.1 file-provisioned the datasource +
dashboard (`uid=pgrust-overview`, 64 panels, 105 targets match repo) with
7/7 live `/api/ds/query` queries returning data. Still open: Grafana image
render/screenshot or browser UI (stock image has no renderer plugin), live
Alertmanager notification receivers/retest, multi-host/clean-host
deployments, x86_64/hosted CI, and optional extension/non-pool memory-broker
dashboards (`pgrust_memory_budget`/`..._broker`/`..._ladder`/`..._settings`).
The dashboard does not include recording rules; add those separately if you
need to reduce PromQL load on large fleets. `instance_aux` panels remain empty
unless aux mTLS scraping or the bridge is deployed; the Hearth memory-pool
row remains empty until `scripts/memory-broker-views.sql` is applied; absent
metrics are shown as "No data", never fabricated as zero. Hearth memory-pool
metrics do not reduce the ≤1 MB/conn floor (still ~1.08–1.26 MB/conn in
W123/W128) and mimalloc-specific fields remain limited.
