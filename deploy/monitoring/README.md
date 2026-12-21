# pgrust Monitoring Deployment (postgres_exporter + watcher)

pgrust has **no built-in `/metrics` endpoint**. This directory contains the
missing exporter/wrapper layer that turns verified SQL views and operational
signals into the `pgrust_*` contract metrics referenced by
`deploy/monitoring/alerts.yml`:

| File | Purpose |
|---|---|
| `healthcheck.sh` | One-shot process/socket/SQL/disk (+ optional replication/archiver/TLS) health check with `--json` and exit code 0/1/2/3. |
| `postgres_exporter.yml` | `postgres_exporter` custom-query YAML (`--extend.query-path`) emitting SQL-backed `pgrust_*` metrics with the exact names/labels the alert rules expect. |
| `metrics_queries.sql` | Read-only copy of those SQL queries for review or manual `psql` verification; keep in sync with `postgres_exporter.yml`. |
| `pgrust_metrics_watcher.sh` | Launcher for `pgrust_metrics_watcher.py` (Python 3 stdlib). One-shot or daemon watcher writing Prometheus textfile metrics atomically. |
| `pgrust_metrics_watcher.py` | Implementation: crash artifacts/log scan, backup/restore/PITR reports, healthcheck execution, disk usage, TLS cert expiry. |
| `pgrust-watcher.service`, `pgrust-watcher.timer` | Example systemd oneshot service + 30s timer for the watcher. |
| `alerts.yml` | Prometheus alert rules with source/availability comments. |
| `queries.sql` | Broader read-only observability SQL for `psql` / evidence capture. |

External components still required: **Prometheus**, **`postgres_exporter`**
(implements the custom queries), and **`node_exporter`** with
`--collector.textfile.directory` (for the watcher textfile and for `node_*`
filesystem/memory/systemd alert rules).

> Validation scope: the SQL was verified against the shipped catalog
> (`crates/bin/initdb/share/system_views.sql`) and `queries.sql`; the YAML and
> watcher were validated with syntax/parse checks and synthetic-artifact smoke
> tests. No live pgrust server or `postgres_exporter` was run in this worktree.
> Run `metrics_queries.sql` on a scratch server before depending on it.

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

Notes:

- The config uses the legacy custom-query syntax (`--extend.query-path`),
  which is deprecated upstream but still supported in `postgres_exporter`
  v0.11.x and documented v0.15+ releases. It is **not** the `--config.file`
  auth-module YAML; do not pass it to `--config.file`. Check your pinned
  exporter version's flags before upgrading.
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

### 1.3 External / contract-unavailable

| Alert(s) | Metric(s) | Status |
|---|---|---|
| `PgrustInstanceDown` | `up{job="pgrust"}` | External: Prometheus scrape of the postgres_exporter job named `pgrust` (see example below). |
| `PgrustSystemdUnitFailed` | `node_systemd_unit_state` | External: `node_exporter --collector.systemd`. |
| `PgrustDiskSpaceHigh/Critical`, `PgrustInodesHigh/Critical` | `node_filesystem_*` | External: `node_exporter` filesystem collector (mountpoint tuning required). |
| `PgrustHostMemoryLow/Critical` | `node_memory_*` | External: `node_exporter` memory collector (or cgroup exporter). |
| `PgrustInstanceAuxNotReady`, `PgrustInstanceFenced`, `PgrustAuxReportsCrashRestart` | `pgrust_instance_aux_ready`, `pgrust_instance_aux_fenced`, `pgrust_instance_aux_crash_restart` | **Contract-unavailable**: requires opt-in `pgrust.instance_aux=on`, mTLS client cert, and an external bridge scraping `/v1/status` JSON. Not bundled. |
| `PgrustConnectionQueueWaiting` | `pgrust_connection_queue_depth` | **Contract-unavailable**: no SQL view; only `psql -c 'pgrust: admission stats'` NOTICE has current `queued=`. Needs an operator bridge; not emitted by watcher/exporter. Timeouts are available via logs. |

---

## 2. Deploying `postgres_exporter`

1. Install `postgres_exporter` (external package/binary/image; no network
   installs are performed by this repo).
2. Copy `postgres_exporter.yml` to e.g. `/etc/pgrust/postgres_exporter.yml`.
3. Run with the custom query file and a least-privilege DSN, for example:

   ```bash
   postgres_exporter \
     --extend.query-path=/etc/pgrust/postgres_exporter.yml \
     --datasource.uri=/run/pgrust:5432/postgres?sslmode=disable \
     --web.listen-address=127.0.0.1:9187
   ```

   Use `--datasource.user-file`/`--datasource.pass-file` or peer auth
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
   privileges/standby/checksum availability).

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

---

## 4. Alert-to-source summary

All alerts in `alerts.yml` are accounted for:

| Category | Alerts | Source |
|---|---|---|
| Availability | `PgrustInstanceDown` | Prometheus `up{job="pgrust"}` scraping `postgres_exporter` |
| Availability | `PgrustHealthcheckUnhealthy`, `PgrustHealthcheckDegraded` | watcher `pgrust_healthcheck_exit_code` |
| Availability | `PgrustSystemdUnitFailed` | `node_exporter` systemd collector |
| Availability | `PgrustInstanceAuxNotReady`, `PgrustInstanceFenced` | **contract-unavailable** (external mTLS `/v1/status` bridge) |
| Crash | `PgrustCrashRestartLogged` | watcher `pgrust_crash_log_events_total` |
| Crash | `PgrustAuxReportsCrashRestart` | **contract-unavailable** (external mTLS bridge) |
| Capacity | `PgrustDiskSpaceHigh/Critical`, `PgrustInodesHigh/Critical` | `node_exporter` filesystem collector (watcher disk metrics are auxiliary) |
| Memory | `PgrustMemoryPressure`, `PgrustMemoryPressureCritical`, `PgrustMemoryGovernorRefusing`, `PgrustMemoryQueryCanceled` | watcher log counters |
| Memory | `PgrustHostMemoryLow/Critical` | `node_exporter` memory collector |
| Connections | `PgrustConnectionsHigh/Critical`, `PgrustAdmissionGateWaiting` | `postgres_exporter` custom queries |
| Connections | `PgrustConnectionQueueTimeouts` | watcher log counter |
| Connections | `PgrustConnectionQueueWaiting` | **contract-unavailable** (no SQL view; needs admission-stats bridge) |
| Reliability | `PgrustChecksumFailure`, `PgrustWalArchiverFailing` | `postgres_exporter` custom queries |
| Reliability | `PgrustReplicationLagHigh/Critical`, `PgrustReplicationBroken`, `PgrustWalReceiverDown` | `postgres_exporter` custom queries (only populated when replication is configured) |
| Backup/drill | `PgrustBackupFailed/Stale`, `PgrustRestoreDrillFailed/Stale`, `PgrustPITRDrillFailed/Stale` | watcher report ingestion |
| TLS | `PgrustTLSCertExpiringSoon/Critical` | watcher `--tls-cert` (also healthcheck `--ssl-cert`/aux bridge) |
| Queries | `PgrustSlowQueriesLogged` | watcher log counter (requires slow-query GUC) |
| Queries | `PgrustLongRunningQueries` | `postgres_exporter` custom query |

---

## 5. Validation commands

```bash
# Shell syntax/lint
bash -n deploy/monitoring/pgrust_metrics_watcher.sh
bash -n deploy/monitoring/healthcheck.sh
shellcheck deploy/monitoring/pgrust_metrics_watcher.sh   # if installed

# Python syntax
python3 -m py_compile deploy/monitoring/pgrust_metrics_watcher.py

# YAML parsing (Ruby stdlib Psych; or PyYAML if installed)
ruby -ryaml -e 'YAML.load_file("deploy/monitoring/alerts.yml"); YAML.load_file("deploy/monitoring/postgres_exporter.yml"); puts "YAML OK"'
python3 -c 'import yaml; [yaml.safe_load(open(p)) for p in ("deploy/monitoring/alerts.yml","deploy/monitoring/postgres_exporter.yml")]' 2>/dev/null || true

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
`pgrust_user_queries_load_error == 0` and the expected `pgrust_*` samples.

---

## 6. Known gaps and limitations

- **No live validation event:** SQL was checked against catalog definitions;
  actual view population/privileges should be confirmed on a scratch server.
  `postgres_exporter` custom-query support is version-dependent; pin a version
  that still honors `--extend.query-path` (or convert to an equivalent SQL
  exporter/recording rules if upstream removes it).
- **`pgrust_connection_queue_depth` is not exported.** No SQL view exists;
  only `pgrust: admission stats` prints `queued=`. `PgrustConnectionQueueWaiting`
  stays contract-unavailable until an operator bridge parses that command.
- **`instance_aux` metrics are not exported.** `pgrust_instance_aux_ready`,
  `_fenced`, and `_crash_restart` need a separate mTLS client/bridge scraping
  `/v1/status` (do not expose mutating aux routes to monitoring). Those alerts
  stay contract-unavailable.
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
  (usage/exec failure) counts as unhealthy for the `>=2` alert.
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
- **No `promtool`/live Prometheus validation** was run in this workspace; run
  `promtool check rules deploy/monitoring/alerts.yml` where available.
- **`postgres_exporter` default collectors** may emit overlapping `pg_*`
  metrics; this config only guarantees the `pgrust_*` custom metrics. Use
  `--no-collector.*` or `--disable-default-metrics` if you want only custom
  queries (note `pg_user_queries_load_error` then still reports load errors).
