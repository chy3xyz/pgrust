# Observability stack live validation results (W58)

Status: local Linux **aarch64** Docker validation, 2026-12-22. This records the
first live run of the `deploy/monitoring/` observability stack against a real
pgrust server: `healthcheck.sh --json`, `promtool` rule/config validation,
`postgres_exporter` custom SQL metrics, a Prometheus scrape/query/rule-load,
the Python watcher (live healthcheck/log/admission-stats plus synthetic
crash/report/TLS fixtures), and the opt-in `pgrust.instance_aux` mTLS bridge
against a live `/v1/status` endpoint. pgrust remains `v0.4-beta` and is not
recommended for production use.

No Rust source, SQL query, alert expression, watcher/bridge script, or test was
changed by this validation. Only documentation/comment fixes were needed
(see [Fixes](#fixes-applied)).

## Environment

| Item | Value |
|---|---|
| Host | macOS arm64 (`Darwin 27.2.0`, Docker 29.8.2) |
| Server container | `postgres:18` (`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`), Debian GNU/Linux 13 (trixie), glibc 2.41, arm64 |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/` (`postgres` sha256 `d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851`, `initdb` `fc48998e...`, `psql` `cba36f45...`), copied read-only into `/opt/pgrust/{bin,share}` |
| pgrust version | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on `aarch64-unknown-linux-gnu`; `initdb (pgrust) 18.6`; `psql (PostgreSQL) 18.6 (pgrust)` |
| Prometheus / promtool | `prom/prometheus:latest` (`sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c`), Prometheus/promtool **3.17.0** (go1.27.4, linux/arm64) |
| postgres_exporter | `prometheuscommunity/postgres-exporter:latest` (`sha256:3b8e05a84282cd1199ad2fb6c66f362738bf4c68c1547d8f4226a34a7dd6d8d7`), **0.21.1** (go1.27.4, linux/arm64) |
| Container tools | Python 3.13.5, OpenSSL 3.5.10, curl, bash/coreutils |
| Repo mount | `/Users/nx3/ws_outrepo/pgrust-wt/w58-observability-live` mounted read-only at `/repo` |
| Cargo/Rust | Not used; no build performed |

Runtime setup in the disposable container:

```sh
# as root in w58-pgrust
apt-get update && apt-get install -y --no-install-recommends python3 curl ca-certificates
su -s /bin/bash postgres -c \
  "PGRUST_PGSHAREDIR=/opt/pgrust/share /opt/pgrust/bin/initdb \
   -D /tmp/pgrust-data --no-locale --encoding UTF8 -U postgres -A trust"

# as postgres
export PGRUST_PGSHAREDIR=/opt/pgrust/share
export RUST_MIN_STACK=33554432
ulimit -s 65520
/opt/pgrust/bin/postgres -D /tmp/pgrust-data \
  -c listen_addresses='*' -c port=5432 \
  -c unix_socket_directories=/tmp/pgrust-run \
  -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB \
  -c logging_collector=off -c log_min_duration_statement=0 \
  -c log_line_prefix='%m [%p] ' \
  -c pgrust.instance_aux=on \
  -c pgrust.instance_aux_listen=127.0.0.1:9432 \
  -c pgrust.instance_aux_cert_file=/tmp/pgrust-aux-tls/aux-server.crt \
  -c pgrust.instance_aux_key_file=/tmp/pgrust-aux-tls/aux-server.key \
  -c pgrust.instance_aux_ca_file=/tmp/pgrust-aux-tls/ca.crt \
  -c pgrust.instance_aux_admin_identities=pgrust-controller \
  -c pgrust.instance_aux_cluster=w58-main \
  -c pgrust.instance_aux_instance=w58-main-1 \
  -c pgrust.instance_aux_incarnation=1
```

`initdb` produced `data_checksums=on`, `archive_mode=off`. A disposable
`host all all 0.0.0.0/0 trust` line was appended to `pg_hba.conf` (reloaded via
`SELECT pg_reload_conf()`) so the exporter container could reach pgrust over
the Docker network. The mTLS test PKI was generated with OpenSSL: CA +
`localhost`/`127.0.0.1` server cert (EKU serverAuth) + `pgrust-monitor` client
cert with DNS SAN (EKU clientAuth). These are disposable test settings, not
deployment recommendations.

## Results summary

| Check | Result | Evidence |
|---|---|---|
| Live pgrust server + `healthcheck.sh --json` (process/socket/SQL/data-dir/disk + `--check-replication --check-archiver --ssl-cert`) | **PASS** | exit 0, `"status": "healthy"`, 0 critical / 0 warning; replication ok (primary, no standbys), archiver skip (`archive_mode=off`), disk_inodes skip not reported, ssl_cert ok |
| `promtool check rules deploy/monitoring/alerts.yml` | **PASS** | `SUCCESS: 39 rules found` (promtool 3.17.0) |
| `promtool check config` on example config with alerts rule file | **PASS** | config valid; 1 rule file, 39 rules |
| `postgres_exporter` 0.21.1 with `--extend.query-path=.../postgres_exporter.yml` | **PASS** | `pg_up 1`; `pg_exporter_user_queries_load_error{filename=".../postgres_exporter.yml"} 0`; 10 `pgrust_*` samples / 8 distinct names; no SQL errors |
| Least-privilege role `pgrust_monitor` + `GRANT pg_read_all_stats` running `metrics_queries.sql` and exporter | **PASS** | psql `ON_ERROR_STOP=1` exit 0; exporter same series with `pg_up 1` |
| Live Prometheus 3.17.0 scrape/query/rule load | **PASS** | target `job=pgrust` `up`; `up{job="pgrust"} == 1`; API queries return the exporter series; `/api/v1/rules` shows 39 rules in 7 groups |
| Watcher `--once` (live healthcheck + live server log + live admission-stats NOTICE + synthetic crash/report/TLS fixtures) | **PASS** (1 promtool style lint) | exit 0; 42 samples / 24 names, all parsed; `pgrust_healthcheck_exit_code 0`, `pgrust_connection_queue_depth 0`, counters backfilled then deduped on rerun |
| Aux bridge `--once` mTLS live `/v1/status` | **PASS** (2 promtool style lints) | `curl` 200 JSON; bridge exit 0; 25 samples / 25 names, all parsed; `up 1`, `ready 1`, `fenced 0`, `crash_restart 0`, TLS expiry present |
| `promtool check metrics` on exporter `/metrics` | **PASS for `pgrust_*`** | custom `pgrust_*` series have no lint errors; default `pg_*` emulated collectors emit upstream naming lint warnings (exit 3 overall, not caused by this config) |
| `queries.sql` (broader optional SQL) | **SKIP** | Contains optional `pg_stat_statements`/memory-broker-view sections requiring preload/on-demand setup; not required for the alert metrics |
| External `node_exporter` scrape/textfile collection, systemd units, dashboards, alert notification | **SKIP** | Not deployed in this validation |
| Real standby replication metrics (`pgrust_replication_lag_seconds`, `pgrust_wal_receiver_connected`) | **SKIP** | Disposable server is a primary with no standbys; expected absence confirmed |

## Exact validation commands and outputs

### 1. Healthcheck live

```sh
docker exec -u postgres w58-pgrust bash -c '
  export PGRUST_PGSHAREDIR=/opt/pgrust/share
  /repo/deploy/monitoring/healthcheck.sh --json \
    --data-dir /tmp/pgrust-data --socket-dir /tmp/pgrust-run --port 5432 \
    --user postgres --database postgres --psql /opt/pgrust/bin/psql \
    --check-replication --check-archiver --ssl-cert /tmp/pgrust-certs/server.crt \
    --cert-warn-days 10 --cert-crit-days 3'
```

Output excerpt (exit 0):

```json
{
  "status": "healthy",
  "exit_code": 0,
  "critical": 0,
  "warning": 0,
  "checks": [
    {"name": "process", "status": "ok", "detail": "pid 3538 alive (postgres)"},
    {"name": "transport", "status": "ok", "detail": "unix socket /tmp/pgrust-run/.s.PGSQL.5432 exists"},
    {"name": "sql", "status": "ok", "detail": "SELECT 1 succeeded via unix socket /tmp/pgrust-run as postgres/postgres"},
    {"name": "data_dir", "status": "ok", "detail": "data directory /tmp/pgrust-data writable"},
    {"name": "disk_used", "status": "ok", "detail": "filesystem 4% used; thresholds 80%/90%"},
    {"name": "disk_inodes", "status": "skip", "detail": "inode usage not reported for /tmp/pgrust-data"},
    {"name": "replication", "status": "ok", "detail": "primary: no standbys connected (pg_stat_replication empty)"},
    {"name": "archiver", "status": "skip", "detail": "archive_mode=off; archiver not configured"},
    {"name": "ssl_cert", "status": "ok", "detail": "certificate /tmp/pgrust-certs/server.crt valid for at least 10 days"}
  ]
}
```

### 2. promtool rules/config

```sh
docker run --rm -v "$REPO":/repo:ro --entrypoint /bin/promtool \
  prom/prometheus:latest check rules /repo/deploy/monitoring/alerts.yml
# Checking /repo/deploy/monitoring/alerts.yml
#   SUCCESS: 39 rules found

docker run --rm -v "$REPO":/repo:ro -v "$tmp":/cfg:ro --entrypoint /bin/promtool \
  prom/prometheus:latest check config /cfg/prometheus.yml
# Checking /cfg/prometheus.yml
#   SUCCESS: 1 rule files found
#  SUCCESS: /cfg/prometheus.yml is valid prometheus config file syntax
# Checking /repo/deploy/monitoring/alerts.yml
#   SUCCESS: 39 rules found
```

### 3. postgres_exporter live against pgrust

```sh
printf 'pgrust_monitor\n' > "$tmp/user"
docker run -d --name w58-exporter --network w58-obs \
  -v "$REPO":/repo:ro -v "$tmp":/auth:ro -p 127.0.0.1:19187:9187 \
  prometheuscommunity/postgres-exporter:latest \
  --extend.query-path=/repo/deploy/monitoring/postgres_exporter.yml \
  --datasource.uri=w58-pgrust:5432/postgres?sslmode=disable \
  --datasource.user-file=/auth/user \
  --web.listen-address=:9187
```

Exporter log notes: `The extended queries.yaml config is DEPRECATED`
(expected for `--extend.query-path`), and a benign WARN about the default
`postgres_exporter.yml` `--config.file` not existing. It reported
`Semantic version changed ... from=0.0.0 to=18.6.0`.

Exported `pgrust_*` samples (final scrape, 10 samples / 8 names; label
`server="w58-pgrust:5432"` on all):

```text
pg_up 1
pg_exporter_user_queries_load_error{filename="/repo/deploy/monitoring/postgres_exporter.yml",hashsum="51c37f8db562f86d2f537123d2f89b909c4b57c1f6ee17b17abc8c398fcce28d"} 0
pgrust_active_queries_over_60s{server="w58-pgrust:5432"} 0
pgrust_admission_gate_waiters{server="w58-pgrust:5432"} 0
pgrust_checksum_failures_total{datname="postgres",server="w58-pgrust:5432"} 0
pgrust_checksum_failures_total{datname="template0",server="w58-pgrust:5432"} 0
pgrust_checksum_failures_total{datname="template1",server="w58-pgrust:5432"} 0
pgrust_connections_current{server="w58-pgrust:5432"} 2
pgrust_connections_max{server="w58-pgrust:5432"} 100
pgrust_replication_expected_standbys{server="w58-pgrust:5432"} 0
pgrust_replication_streaming_standbys{server="w58-pgrust:5432"} 0
pgrust_wal_archiver_failing{server="w58-pgrust:5432"} 0
```

`pgrust_wal_receiver_connected` (primary-only) and
`pgrust_replication_lag_seconds` (no rows in empty `pg_stat_replication`) were
absent by design. `pgrust_admission_gate_waiters` and
`pgrust_active_queries_over_60s` returned rows with 0.

Manual SQL verification (`metrics_queries.sql`) succeeded with
`ON_ERROR_STOP=1` as both `postgres` and the least-privilege role:

```sql
CREATE ROLE pgrust_monitor LOGIN;
GRANT pg_read_all_stats TO pgrust_monitor;
```

```sh
/opt/pgrust/bin/psql -X -v ON_ERROR_STOP=1 -h /tmp/pgrust-run -p 5432 \
  -U pgrust_monitor -d postgres -f /repo/deploy/monitoring/metrics_queries.sql
```

All 8 queries returned expected result sets (connections `2 | 100`, waiters 0,
over_60s 0, checksum failures 3 databases with 0, replication lag empty,
streaming/expected `0 | 0`, wal receiver empty, archiver failing 0). No SQL
errors and no query/config changes were required.

### 4. Prometheus live scrape/query/rule load

Prometheus 3.17.0 started with the example scrape config (`rule_files:
/repo/deploy/monitoring/alerts.yml`, `job_name: pgrust` targeting
`w58-exporter:9187`). API checks:

```text
/api/v1/targets -> pgrust pgrust-main up http://w58-exporter:9187/metrics (no lastError)
/api/v1/query?query=up{job="pgrust"} -> up{job="pgrust",instance="pgrust-main"} 1
pgrust_connections_current 1 ['2']
pgrust_connections_max 1 ['100']
pgrust_admission_gate_waiters 1 ['0']
pgrust_active_queries_over_60s 1 ['0']
pgrust_checksum_failures_total 3 ['0', '0', '0']
pgrust_wal_archiver_failing 1 ['0']
pgrust_replication_streaming_standbys 1 ['0']
pgrust_replication_expected_standbys 1 ['0']
/api/v1/rules -> 39 rules in 7 groups
```

### 5. Watcher live run

The watcher was run as `postgres` with live healthcheck execution, the live
server log (`log_min_duration_statement=0`), a live admission-stats NOTICE
captured from `psql -c 'pgrust: admission stats'`, synthetic crash artifacts,
report files (one failed PITR report), and a temporary self-signed cert for
`--tls-cert`:

```sh
docker exec -u postgres w58-pgrust bash -c '
  cd /repo
  export PGRUST_PGSHAREDIR=/opt/pgrust/share
  deploy/monitoring/pgrust_metrics_watcher.sh --once \
    --output /tmp/pgrust-monitor/pgrust_watcher.prom \
    --state-file /tmp/pgrust-monitor/state.json \
    --data-dir /tmp/pgrust-data --log-dir /tmp/pgrust-logs \
    --artifact-dir /tmp/pgrust-artifacts --report-dir /tmp/pgrust-reports \
    --healthcheck-script /repo/deploy/monitoring/healthcheck.sh \
    --healthcheck-arg=--data-dir=/tmp/pgrust-data \
    --healthcheck-arg=--socket-dir=/tmp/pgrust-run \
    --healthcheck-arg=--port=5432 \
    --healthcheck-arg=--user=postgres \
    --healthcheck-arg=--database=postgres \
    --healthcheck-arg=--psql=/opt/pgrust/bin/psql \
    --tls-cert server=/tmp/pgrust-certs/server.crt'
```

Live admission-stats command output:

```text
NOTICE:  admission stats: max_active_queries active=0 waiters=0 total_waits=0 total_wait_ms=0 | connection_queue queued=0 total_queued=0 served=0 timeouts=0 hangups=0
```

Result: exit 0, 42 samples / 24 distinct metric names, all lines parseable
(0 bad lines), including representative samples:

```text
pgrust_healthcheck_exit_code 0
pgrust_connection_queue_depth 0
pgrust_admission_stats_observed_timestamp_seconds 1797927897
pgrust_crash_log_events_total{source="crashes_jsonl"} 1
pgrust_crash_log_events_total{source="supervisor_log"} 1
pgrust_memory_watchdog_tier_events_total{source="supervisor_log",tier="90"} 1
pgrust_memory_governor_refused_total{source="supervisor_log"} 1
pgrust_memory_cancel_events_total{kind="cancel",source="supervisor_log"} 1
pgrust_memory_cancel_events_total{kind="session_terminate",source="supervisor_log"} 1
pgrust_connection_queue_timeouts_total{source="supervisor_log"} 1
pgrust_slow_query_log_events_total{source="server_log"} 1678
pgrust_backup_last_exit_code 0
pgrust_backup_last_success_timestamp_seconds 1797927897.607111
pgrust_restore_drill_last_exit_code 0
pgrust_pitr_drill_last_exit_code 1
pgrust_tls_cert_expiry_timestamp_seconds{cert="server"} 1800519897
pgrust_watcher_last_run_timestamp_seconds 1797927897
```

Re-running with the same state file left crash/memory/queue counters unchanged
(offset dedupe verified); the live slow-query counter continued incrementing
as new server log lines were appended. Synthetic `supervisor.log` lines placed
in `--log-dir` are required for log counters; `crashes.jsonl` lives in
`--artifact-dir` (confirmed).

### 6. Aux bridge live mTLS

pgrust was restarted with opt-in `pgrust.instance_aux=on` and the test PKI
above. `curl --cacert --cert --key https://127.0.0.1:9432/v1/status` returned
HTTP 200 JSON (`schema: pgrust.instance_aux.status/v1`, `role: primary`,
`server_state: run`, `fenced: false`, `crash_restart: false`,
`probes.{startup,ready,live}.ok: true`, `tls.aux.not_after` present,
`tls.server: null` because `ssl=off`). The bridge was then run live:

```sh
docker exec -u postgres w58-pgrust bash -c '
  cd /repo
  deploy/monitoring/pgrust_aux_bridge.sh --once \
    --url https://127.0.0.1:9432/v1/status \
    --ca-file /tmp/pgrust-aux-tls/ca.crt \
    --cert-file /tmp/pgrust-aux-tls/aux-client.crt \
    --key-file /tmp/pgrust-aux-tls/aux-client.key \
    --timeout 5 \
    --output /tmp/pgrust-monitor/pgrust_aux_bridge.prom \
    --state-file /tmp/pgrust-monitor/aux-state.json'
```

Result: exit 0, 25 samples / 25 distinct names, all parseable; key samples:

```text
pgrust_instance_aux_up 1
pgrust_instance_aux_ready 1
pgrust_instance_aux_fenced 0
pgrust_instance_aux_crash_restart 0
pgrust_instance_aux_role_info{role="primary"} 1
pgrust_instance_aux_server_state_info{server_state="run"} 1
pgrust_instance_aux_probe_startup_ok 1
pgrust_instance_aux_probe_live_ok 1
pgrust_instance_aux_tls_not_after_timestamp_seconds{cert="aux"} 1800519981
pgrust_instance_aux_last_success_timestamp_seconds 1797927994
pgrust_instance_aux_scrape_timestamp_seconds 1797927994
```

`server_state` is emitted verbatim from `/v1/status` (`run` on live pgrust;
unit-test fixtures use `running`/`stopping` merely to exercise label changes).
No alert depends on that label value.

### 7. promtool lint notes

`promtool check metrics` on the watcher/aux textfiles exits 3 only for
Prometheus metric-naming style guidance on abbreviated units:

- watcher: `pgrust_admission_stats_total_wait_ms`
- aux bridge: `pgrust_instance_aux_liveness_commit_age_ms`,
  `pgrust_instance_aux_sample_age_ms`

Prometheus itself scrapes/parses these names, and all three wrappers' outputs
were parseable by the unit-test parser and `promtool` (promtool checks style
before exiting). Renaming to `_seconds` (with value conversion) would be a
metric-contract change and is left as a follow-up rather than changing
unrelated shipped metric names in this validation pass. For the exporter
`/metrics`, `promtool check metrics` reports naming warnings only for the
upstream default `pg_*` collector metrics; the custom `pgrust_*` metrics have
no lint findings.

## Fixes applied

Only documentation/comments were changed; no SQL query, alert expression,
script logic, or test needed a bug fix.

- `deploy/monitoring/README.md`:
  - corrected the exporter load-error metric name from the non-existent
    `pgrust_user_queries_load_error` to the actual v0.21.1 name
    `pg_exporter_user_queries_load_error{filename,hashsum}` (0 = loaded);
  - updated the deployment example to pass `--datasource.user-file` (in
    v0.21.1 `--datasource.uri` is `host:port/dbname`/socket path without the
    `postgresql://` scheme; without a user file it defaults to the exporter
    OS user, e.g. `nobody` in the container image) and documented the benign
    default `--config.file` WARN;
  - updated `--extend.query-path` compatibility note to live-tested 0.21.1
    (still logs upstream DEPRECATED warning);
  - updated the validation-scope note and Known gaps to reference this live
    validation and state the remaining gaps;
  - clarified `promtool check metrics` output includes default `pg_*`
    collector lint warnings, and documented the watcher `_ms` lint.
- `deploy/monitoring/postgres_exporter.yml`: comment-only update for tested
  exporter version and `--datasource.user-file` usage.
- `docs/runbooks/observability.md`: honesty note and §8.1/§9 updated from
  "no live validation" to reference this live run, tested exporter version,
  role selection via `--datasource.user-file`, and
  `pg_exporter_user_queries_load_error`.

Test harness issues encountered (not repo bugs): initial exporter attempts
used a `postgresql://` scheme inside `--datasource.uri` (double-prefixed DSN)
and no user file (role `nobody`), and the first pgrust start bound only
`127.0.0.1` so the separate exporter container could not connect; all were
corrected in the disposable test environment.

## Repository validation checks

Run on the worktree after the doc/comment fixes (using macOS host tools):

- `python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v`
  — **11 tests OK** (bridge fixture/mTLS mock, watcher admission-stats).
- `python3 -m py_compile deploy/monitoring/pgrust_metrics_watcher.py
  deploy/monitoring/pgrust_aux_bridge.py deploy/monitoring/tests/test_monitoring.py`
  — OK.
- `bash -n deploy/monitoring/healthcheck.sh
  deploy/monitoring/pgrust_metrics_watcher.sh deploy/monitoring/pgrust_aux_bridge.sh`
  — OK.
- `shellcheck deploy/monitoring/healthcheck.sh
  deploy/monitoring/pgrust_metrics_watcher.sh deploy/monitoring/pgrust_aux_bridge.sh`
  — exit 0 (ShellCheck 0.12.0).
- `ruby -ryaml -e 'YAML.load_file("deploy/monitoring/alerts.yml");
  YAML.load_file("deploy/monitoring/postgres_exporter.yml")'` — `YAML OK`.
- After restarting the exporter against the final (comment-only updated)
  `postgres_exporter.yml`, `/metrics` again showed `pg_up 1`,
  `pg_exporter_user_queries_load_error{...} 0`, and all 10 `pgrust_*` samples.

## Remaining gaps

- Only one disposable Linux aarch64 primary was exercised; no real standby,
  replication lag/WAL receiver positive samples, or archiver failure values.
- No alert-firing/notification end-to-end test (`for:` timers, Alertmanager),
  no dashboards/recording rules (none are shipped), and no external
  `node_exporter`/textfile-collector scrape or systemd unit runtime check.
- `queries.sql` optional sections (`pg_stat_statements`, memory broker views)
  were not run because they require preload/on-demand view setup.
- Watcher/aux textfiles have three `_ms` metric-name lint findings noted above;
  a future contract bump could convert them to seconds.
- `instance_aux` failure path against the live server (e.g. untrusted client
  cert) was not separately run live; it is covered by unit/mTLS mock tests.
- Validation was local Docker, not CI; no GitHub Actions run evidence.

## Cleanup

Containers `w58-pgrust`, `w58-exporter`, `w58-prom`, Docker network
`w58-obs`, and temporary host files/logs were removed after validation. The
host pgrust checkout/worktree was only mounted read-only in containers and no
host cargo cache was mounted.

## W100 native `/metrics` addendum (not a live validation)

W100 subsequently added a native read-only Prometheus text `GET /metrics`
endpoint to the opt-in `pgrust.instance_aux` mTLS listener
(`crates/backend/postmaster/instaux/src/metrics.rs`). It exports the same
`pgrust_instance_aux_*` alert/diagnostic gauge names as `pgrust_aux_bridge`
plus `pgrust_instance_aux_identity_info{cluster,instance,incarnation}`,
`_liveness_seq`, and `_liveness_source_info{source}`, with
`Content-Type: text/plain; version=0.0.4; charset=utf-8`, the same trusted
client-certificate policy as `/v1/status`, read-only GET (non-GET returns HTTP
405 JSON), and `/v1/status` JSON unchanged. No live server binary or
Prometheus scrape was available for this change: validation in the W100
worktree is local Rust unit tests (`cargo test --locked --offline -p instaux
--lib`: 19 passed), compiled e2e tests (`--no-run`), clippy, and static checks;
the live `tests/e2e.rs` test is skipped unless `PGRUST_BIN`/`PGBIN` point at a
built pgrust server and was not run here. W58 live results above remain for
`/v1/status` + bridge; a live Prometheus scrape of the native `/metrics`
endpoint remains to be recorded.

## W101 live native `/metrics` validation over mTLS (2026-12-23)

Status: **live Linux aarch64 validation** of the W100 native
`pgrust.instance_aux` `GET /metrics` endpoint on a fresh `fast-profile` build
of checkout `4fc1e7f8a9`. This closes the W100 "no live server binary" gap and
records a live scrape/body check; it is not a long-running Prometheus server
scrape.

Artifact: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin/`
(`postgres` SHA-256 `6e307ae1eb382f15959433c2ea5e70856ebff8b9048d0b4c13a4a11e97074fdb`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876`),
run in a disposable `rust:1.96-bookworm` container as unprivileged user
`postgres`. Disposable PKI: CA + server cert (`CN=localhost`,
`SAN=DNS:localhost,IP:127.0.0.1`, EKU serverAuth) + client cert `CN=pfgw`
(EKU clientAuth, non-admin) + admin cert `CN=pfd` + foreign-CA client cert.

Server config added to a fresh `initdb` cluster:

```text
pgrust.instance_aux = on
pgrust.instance_aux_listen = '127.0.0.1:9432'
pgrust.instance_aux_socket = '/work/aux.sock'
pgrust.instance_aux_cert_file = '/work/certs/server.crt'
pgrust.instance_aux_key_file = '/work/certs/server.key'
pgrust.instance_aux_ca_file = '/work/certs/ca.crt'
pgrust.instance_aux_admin_identities = 'pfd, pfa@*'
pgrust.instance_aux_cluster = 'w101-e2e'
pgrust.instance_aux_instance = 'w101-main-1'
pgrust.instance_aux_incarnation = '1'
```

Server started with the standard runtime baseline (`ulimit -s 65520`,
`RUST_MIN_STACK=67108864`, `-c io_method=sync -c max_stack_depth=60000
-c autovacuum=off`); `SELECT 1` passed over the main unix socket.

Live HTTP results with curl + mTLS (`reader` cert unless noted):

| Request | Result |
|---|---|
| `GET https://127.0.0.1:9432/metrics` (TCP) | **200 OK**, `Content-Type: text/plain; version=0.0.4; charset=utf-8`, `Content-Length: 4923`, `Cache-Control: no-store`; 4923-byte Prometheus text saved |
| `GET https://localhost/metrics` via `--unix-socket /work/aux.sock` | **200 OK**, same content type, 4923 bytes; all 26 metric families and 26 samples validated |
| `GET /v1/status` via aux unix socket | **200 OK**, `Content-Type: application/json`, schema `pgrust.instance_aux.status/v1`, `probes.ready.ok=true` |
| `POST /metrics` with admin cert + `{}` body | **405 Method Not Allowed**, `Content-Type: application/json`, `{"error":"method_not_allowed","message":"/metrics expects GET"}` |
| `GET /metrics` with no client certificate | TLS failure, no HTTP response: curl rc 56, `tlsv13 alert certificate required` |
| `GET /metrics` with foreign-CA client cert | TLS failure, no HTTP response: curl rc 56, `tlsv1 alert unknown ca` |
| `GET /metrics` without trusting the test CA | curl rc 60, `self-signed certificate in certificate chain` |

Body validation (same assertions as `metrics_endpoint_exposes_prometheus_text_read_only_over_mtls`
in `crates/backend/postmaster/instaux/tests/e2e.rs`): body ends with newline;
every `# TYPE` is `gauge` with unique names; every sample name has a preceding
`# TYPE` and starts with `pgrust_instance_aux_`; 26 metric families / 26
samples; exact expected values for `up=1`, `ready=1`, `fenced=0`,
`crash_restart=0`, `probe_startup_ok=1`, `probe_live_ok=1`,
`role_info{role="primary"}=1`, `server_state_info{server_state="run"}=1`, and
`identity_info{cluster="w101-e2e",instance="w101-main-1",incarnation="1"}=1`;
`timeline`, `sample_age_ms` (>=0), disk data/WAL total bytes, `wal_budget_bytes`,
`connections_max`, and `tls_not_after_timestamp_seconds{cert="aux"}` are
positive; no `cert="server"` sample with `ssl=off`. Full TCP and Unix bodies
were both 4923 bytes and passed.

`promtool` (`prom/prometheus:latest`, Prometheus 3.17.0) results on the live
TCP body:

- `promtool check metrics` (default lint) parsed all 26 metrics and exited
  **3** with only the two known naming lints already recorded in W58:
  `pgrust_instance_aux_liveness_commit_age_ms metric names should not contain
  abbreviated units` and `pgrust_instance_aux_sample_age_ms metric names should
  not contain abbreviated units` (metric contract names unchanged in W100).
- `promtool check metrics --lint=none --extended` exited **0**, reporting 26
  metrics each with cardinality 1 (total 26).

Server logs contained no `panicked at` / error diagnostics during the endpoint
requests; graceful `SIGINT` shutdown completed (`database system is shut down`).
Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/`:
`evidence/w100-metrics-tcp.txt`, `evidence/w100-metrics-unix.txt`,
`evidence/w100-status-unix.json`, `evidence/w100-metrics-post-admin.json`,
`logs/w100-metrics-curl.txt`,
`logs/w100-metrics-validation.txt`, `logs/w100-promtool-check-metrics*.txt`.
No Rust or test changes were needed. Remaining open: a live Prometheus server
scrape/rule evaluation of the native `/metrics` endpoint (W58 covered the
bridge/exporter scrape path), and `_ms` naming contract lint cleanup if a
future metric-name contract bump is planned.

## W178 live observability/metrics/alert validation (2026-12-23)

Status: **live Linux aarch64 Docker validation of the complete local
observability path**, including the W100 native opt-in
`pgrust.instance_aux` `GET /metrics` endpoint scraped by a real Prometheus
3.17.0 server over mTLS. This closes the remaining "live Prometheus scrape of
native `/metrics`" gap from W100/W101. No Rust source changed.

| Item | Value |
|---|---|
| pgrust artifact | W168 release tarball `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/out/arm64/pgrust-0.4-beta-linux-aarch64.tar.gz` (commit `f1f6ea6c2e`, SHA-256 `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`, `pgrust 0.4-beta` / PostgreSQL 18.6 compatible, build `f1f6ea6`) |
| Runtime container | `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663` (Debian bookworm; pgrust runs non-root as uid/gid 65534 `nobody`; `--network none`) |
| Prometheus / promtool | `prom/prometheus@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c` (3.17.0) |
| postgres_exporter | `prometheuscommunity/postgres-exporter@sha256:3b8e05a84282cd1199ad2fb6c66f362738bf4c68c1547d8f4226a34a7dd6d8d7` (0.21.1) |
| Isolation | pgrust container `--network none`, no published host ports; Prometheus and exporter share pgrust's private loopback network namespace (`--network container:<pgrust>`); all listeners on 127.0.0.1 (aux 9432, exporter 19187, Prometheus 19090) |
| Disposable PKI | OpenSSL 3.0.20 in-container test CA + server (`CN=localhost`, SAN `DNS:localhost,IP:127.0.0.1`, serverAuth) + `w178-monitor`/`w178-admin` client certs + foreign CA/client (365-day test certs in temporary dir, removed; no key material in evidence/logs) |
| Reusable drill | `deploy/monitoring/live_observability_drill.sh` + `deploy/monitoring/live_observability_check.sh`; offline tests `scripts/ops/test_observability_live_drill.sh` (8/8) and `deploy/monitoring/tests/alerts_unit_tests.yml` |
| Evidence | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability/` (`README.md`, `env.txt`, `summary.txt`, `config/prometheus.yml`, `evidence/`, `logs/`, `console.log`) |

### Exact live command

```bash
bash deploy/monitoring/live_observability_drill.sh \
  --artifact-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/out/arm64 \
  --evidence-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability \
  --observe-seconds 10
```

The same script supports `--help`, `--check` (no containers, verifies pinned
local images + artifact SHA + host tools), `--dry-run` (prints plan, writes
nothing), `--allow-pull` for exact-digest pulls when an image is absent, and
`--keep` for debugging. It uses no unpinned image tags and installs no host
packages.

### What was validated live (all PASS)

| Area | Result |
|---|---|
| Default opt-in behavior | Fresh cluster without aux GUCs: `SHOW pgrust.instance_aux` = **off**, `healthcheck.sh --json` exit **0** status healthy, both `http://127.0.0.1:9432/metrics` and `https://...` fail rc=7 (`http_code=000`, connection refused); no listener on 9432. |
| Opt-in live workload | `pgrust.instance_aux=on` with test mTLS PKI on 127.0.0.1:9432, port 55432, max_connections=100, `io_method=sync`. Workload created `pgrust_monitor` + `pg_read_all_stats`, `obs_probe` table, inserts, transaction rollback, intentional division-by-zero and missing-relation errors, 12+ statements, `CHECKPOINT`, and `pgrcolumnar` access method/table/insert/select/CHECKPOINT (**PASS**). Admission-stats NOTICE captured (`active=0 waiters=0 ... queued=0 ...`). |
| `healthcheck.sh --json` (healthy) | Exit **0**, `status=healthy`, critical=0 warning=0; process/transport/sql/data_dir/disk_used/replication/ssl_cert ok; archiver skip (`archive_mode=off`); 365-day test cert ok. |
| Watcher live | `pgrust_metrics_watcher.sh --once` exit 0; `pgrust_healthcheck_exit_code 0`, `pgrust_connection_queue_depth 0` (admission NOTICE parsed; alias/admission gauges present), `pgrust_slow_query_log_events_total{source="server_log"} > 10`, TLS expiry + disk gauges present, watcher timestamp fresh. |
| Native mTLS `/metrics` & `/v1/status` | HTTP **200**, `Content-Type: text/plain; version=0.0.4; charset=utf-8`, `Cache-Control: no-store`, 4925 bytes, 26 families/26 samples (all `pgrust_instance_aux_*`): `up=1`, `ready=1`, startup/live probes=1, `fenced=0`, `crash_restart=0`, `write_wedged=0`, `role_info{role="primary"}=1`, `server_state_info{server_state="run"}=1`, `identity_info{cluster="w178-main",instance="w178-main-1",incarnation="1"}=1`, `timeline=1`, `connections_max=100`, `wal_budget_bytes>0`, disk data/wal used=`total-avail`, `tls_not_after_timestamp_seconds{cert="aux"}>now`, no `cert="server"` (`ssl=off`). `/v1/status` schema `pgrust.instance_aux.status/v1` all expected fields match. |
| mTLS/HTTP rejection | No client cert: TLS handshake failure rc=56 no HTTP (`tlsv13 alert certificate required`); foreign client cert: rc=56 no HTTP (`tlsv1 alert unknown ca`); wrong CA trust: rc=60 no HTTP; plaintext HTTP: rc=56 no HTTP; `POST /metrics` with admin cert: HTTP **405** JSON `{"error":"method_not_allowed","message":"/metrics expects GET"}`. No response body/key material leaked. |
| postgres_exporter | `pg_up 1`, `pg_exporter_user_queries_load_error 0`; 10 `pgrust_*` samples / 8 names (`connections_current=2`, `connections_max=100`, checksum failures 0 for 3 DBs, active queries 0, admission waiters 0, replication streaming/expected 0, archiver failing 0); primary omits `pgrust_wal_receiver_connected` and `pgrust_replication_lag_seconds` as designed. |
| Prometheus live scrape/query | Both targets up (`pgrust-aux` direct mTLS `/metrics`, `pgrust` exporter); `/api/v1/query` returns all **26 native** `pgrust_instance_aux_*` series with expected values and the **10 SQL/exporter contract names** (`pgrust_*`, `pg_up`, `pg_exporter_user_queries_load_error`); identity_info keeps `instance="w178-main-1"` (`honor_labels: true`); `/api/v1/rules` has **39 alerting rules in 7 groups**, all health ok; `/api/v1/alerts` empty. |
| Scrape stability | 10 s observation window: **6 aux scrapes + 6 exporter scrapes** in 2m window, both targets still up, `pgrust_instance_aux_liveness_seq` advanced `1798036410894 -> 1798036410903`, 0 alerts. |
| promtool | `check config` PASS (1 rule file); `check rules alerts.yml` `SUCCESS: 39 rules found`; `test rules deploy/monitoring/tests/alerts_unit_tests.yml` **SUCCESS** (39 firing expression/label/severity/annotation cases + healthy no-fire baseline); `check metrics --lint=none --extended` exit 0 (26 metrics); default `check metrics` exits 3 only for the two known `_ms` naming lints (`sample_age_ms`, `liveness_commit_age_ms`). |
| Down/fault state | After SIGINT shutdown: aux `/metrics` rc=7/`http_code=000`; `healthcheck.sh --json` exit **2** status unhealthy (`process`, `transport`, `sql` critical); watcher writes `pgrust_healthcheck_exit_code 2`; after stopping exporter, Prometheus `up{job="pgrust"}=0`, `up{job="pgrust-aux"}=0`, expression `up{job="pgrust"} == 0` matches one series, `/api/v1/alerts` shows `PgrustInstanceDown` **pending** (shipped `for: 2m`; firing transition verified in promtool unit tests). |
| Alert rules | All 39 alerts (including every critical rule) have promtool unit tests checking expressions, labels, severity and annotations; healthy baseline asserts no alerts fire for representative normal metrics. |

### Config used by the live Prometheus drill

```yaml
global:
  scrape_interval: 2s
  scrape_timeout: 1500ms
  evaluation_interval: 2s
rule_files:
  - /repo/deploy/monitoring/alerts.yml
scrape_configs:
  - job_name: pgrust-aux
    honor_labels: true
    scheme: https
    metrics_path: /metrics
    static_configs:
      - targets: ['127.0.0.1:9432']
    tls_config:
      ca_file: /certs/ca.crt
      cert_file: /certs/client.crt
      key_file: /certs/client.key
      server_name: localhost
  - job_name: pgrust
    static_configs:
      - targets: ['127.0.0.1:19187']
```

`honor_labels: true` is recommended for the native aux job: with Prometheus's
default `honor_labels: false`, the scraped `instance` label on
`pgrust_instance_aux_identity_info` conflicts with Prometheus's target
`instance` label and is stored as `exported_instance`. The `up` series still
uses the target address with `honor_labels: true`. This setting and the
Prometheus direct-scrape example are documented in `deploy/monitoring/README.md`
§3.5 and `docs/runbooks/observability.md` §1.4.

### Fixes applied

- **`deploy/monitoring/healthcheck.sh` (real script bug):** process detection
  via `pgrep -f -- "-D $DATA_DIR" | head -n1` could pick a root-owned
  `su ... -D PGDATA` launcher wrapper when healthcheck ran as `postgres`;
  `kill -0` then failed with EPERM and reported a false critical
  `pid <wrapper> is not running` even though `SELECT 1` was healthy. Fixed by
  scanning `pgrep` candidates for the first accessible non-zombie process whose
  `comm` matches `--process-name` (or falling back safely when `ps` is
  unavailable), with regression test
  `HealthcheckProcessSelectionTests.test_skips_unusable_first_pgrep_candidate`
  in `deploy/monitoring/tests/test_monitoring.py` (12 unittest tests pass).
- **Docs/example config:** added `honor_labels: true` to the direct native aux
  scrape example and documented Prometheus's reserved `instance` label
  behavior. No SQL, alert expression, watcher, bridge, Cargo, or Rust source
  changes were needed; no Rust bug was found.
- **New tooling/tests:** `deploy/monitoring/live_observability_drill.sh`,
  `deploy/monitoring/live_observability_check.sh`,
  `deploy/monitoring/tests/alerts_unit_tests.yml`,
  `scripts/ops/test_observability_live_drill.sh` (8 checks; wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs` together with the
  `deploy/monitoring/tests` unittest suite).

### Repository checks run for W178

- `bash scripts/ops/test_observability_live_drill.sh` — **8 passed, 0 failed**
- `python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v` —
  **12 tests OK** (includes healthcheck process-selection regression)
- `bash -n` + `shellcheck` on changed/new shell scripts — clean
- `scripts/ci/verify-all.sh --lane script-dry-runs` — **PASS**
- `scripts/ci/verify-all.sh --lane doc-paths` — **PASS**
- `scripts/ci/verify-all.sh --lane security-ratchet` — **PASS**
- `git diff --check` — clean

### Remaining gaps

- Only one disposable Linux aarch64 **primary** was exercised; real standby
  replication metrics (`pgrust_replication_lag_seconds`,
  `pgrust_wal_receiver_connected`), archiver failure values, and a live
  two-node topology remain unvalidated locally (covered by synthetic promtool
  rule tests only for expressions).
- Watcher textfile metrics were validated directly and by promtool unit tests,
  not scraped through an actual `node_exporter` textfile collector; alert
  expressions for log/drill/healthcheck/watcher metrics are unit-tested with
  synthetic series rather than fired end-to-end through Alertmanager. Live
  Prometheus ingestion covered the native aux endpoint and the SQL exporter.
- `PgrustInstanceDown` was observed live as `pending` (the shipped rule has
  `for: 2m`); firing after 2m and `for` durations are verified in promtool
  rule unit tests, not by waiting 2m in the drill or sending notifications.
- No bundled dashboards/recording rules; optional `queries.sql` sections
  (`pg_stat_statements`, memory broker views) were not run because they require
  preload/on-demand setup.
- `promtool check metrics` default lint still reports the two pre-existing
  `_ms` metric-name warnings (unchanged contract names); `_ms` rename would be
  a metrics-contract change.
- Local Docker validation only (no hosted GitHub Actions run / x86_64); no
  clean-host systemd/supervisor deployment or node_exporter runtime check.

## W195 observability closure: node_exporter textfile + Alertmanager live notification (2026-12-24)

Status: **live Linux aarch64 Docker validation PASS** extending the W178
drill (`deploy/monitoring/live_observability_drill.sh`, same W168 arm64
artifact `97b6218d...`, Prometheus/promtool 3.17.0, exporter 0.21.1) with
three previously open items: a real `node_exporter` textfile scrape of the
watcher output, a real Alertmanager firing/resolved notification, and
positive standby replication metrics. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w195-observability2/`
(`README.md`, `env.txt`, `summary.txt`, `console.log`, `config/`,
`evidence/`, `logs/`; 69 evidence files, containers removed). New
digest-pinned images pulled by digest on 2026-12-24 (no unpinned tags in
the drill): `prom/node-exporter@sha256:7296504d...` (1.13.1) and
`prom/alertmanager@sha256:4e3d029e...` (0.35.1), plus the already-pinned
`postgres@sha256:5bf055c7...` (PG18) used only for `pg_basebackup`.

| Area | Result |
|---|---|
| node_exporter textfile scrape | **PASS.** Real node_exporter 1.13.1 (`--collector.textfile.directory=/textfile`, tester/sharing the pgrust loopback netns) serves the watcher file. Direct curl assertions: `node_textfile_scrape_error 0`, `pgrust_healthcheck_exit_code 0` healthy / `2` after stop, `pgrust_connection_queue_depth 0`, slow-query counter present, TLS expiry + disk + watcher gauges (evidence `node-exporter-validation*.txt`). Prometheus job `node` queries return healthcheck 0 then 2 (`prometheus-query-node-*.json`); node target stays `up` after pgrust stops (textfile keeps last values), 6 node scrapes in the stability window. `promtool check metrics --lint=none` on the watcher file also PASS. |
| Watcher atomicity/perms | **PASS (documented, no fix needed).** `evidence/watcher-textfile-perms.txt`: output mode **0644** (required so the node_exporter user can read it; writes are temp-file + fsync + rename in the same directory, so readers never see a partial file), state file **0600**, no `.pgrust-watcher.*` temp leftovers after runs. The temp name has no `.prom` suffix so the textfile collector ignores in-flight writes. |
| Alertmanager live firing | **PASS.** Live Prometheus loads a generated **test copy** `config/alerts-live-test.yml` identical to production `alerts.yml` except `PgrustInstanceDown for: 0s` (production keeps `for: 2m`, promtool-checked + unit-tested unchanged; offline test asserts this). After stopping pgrust + exporter, Prometheus `PgrustInstanceDown= firing` (critical/`service="pgrust"`, annotations summary/description) is delivered by real Alertmanager 0.35.1 (`group_by: [alertname]`, `send_resolved: true`, `amtool check-config` PASS) to a loopback stdlib webhook receiver (`deploy/monitoring/alertmanager_webhook_receiver.py`, JSONL append): `evidence/alertmanager-webhook-firing.json` + `alertmanager-alerts-firing.json` (API active). A bonus `PgrustSlowQueriesLogged` (warning, via the `node`/watcher job) also fired in its own group. |
| Alertmanager resolved | **PASS.** After restarting primary + exporter and watcher returning to exit_code 0, Alertmanager sent the resolved notification (`evidence/alertmanager-webhook-resolved.json`, alert status `resolved`, receiver `webhook`). Raw payloads: `evidence/alertmanager-webhook-payloads.jsonl` (3 records); redaction scan clean (no passwords/keys; generatorURL is the container-loopback Prometheus URL). |
| Standby replication metrics | **PASS.** Best-effort block clones the primary with official PG18 `pg_basebackup -R` (pgrust tarball ships no pg_basebackup; host replication hba line + `ALTER ROLE pgrust_monitor REPLICATION` in the disposable drill only) and starts a pgrust hot standby (`w195_standby`, streaming WAL). Primary exporter then reports `pgrust_replication_streaming_standbys{server="127.0.0.1:55432"} 1` and `pgrust_replication_lag_seconds{application_name="w195_standby"} 0.014` (`evidence/standby-validation.txt`, `exporter-metrics-standby.prom`); superuser and exporter-role `pg_stat_replication` views agree (`streaming`, lag 0.014; `standby-primary-replication.txt`); standby SQL returns `t\|streaming\|1` (in recovery, WAL receiver streaming, wal-receiver exporter query `connected=1`; `standby-sql.txt`, conninfo never selected). |

Bugs found and fixed in the drill tooling during W195 (no production
script/Rust/SQL/alert-expression changes):

- `live_observability_check.sh` standby poll regex required whitespace
  right after the metric name, missing the `{server=...}` label set — the
  exporter in fact reported `streaming_standbys{...} 1` throughout.
  Fixed to allow optional labels; genuine metrics were positive.
- `live_observability_drill.sh` `run_check` masked check-script failures
  because the trailing `sync_out` returned 0; it now propagates the
  check exit code (this had masked the standby phase failure in an early
  W195 attempt and falsely recorded PASS — caught by the evidence
  diagnostics, fixed, and re-run clean).
- `prometheus-down` instant query raced the 2 s node scrape after the
  watcher rewrite; it now polls for `pgrust_healthcheck_exit_code==2`.
- Alertmanager per-alert status is authoritative in the check (a group
  payload's top-level status can differ when another alert in the group
  is firing); drill config now also sets `group_by: [alertname]`.

Offline tests: `scripts/ops/test_observability_live_drill.sh` now
**13/13** (adds W195 pinned-digest/phase wiring, production `for: 2m`
guard, watcher atomic 0644/0600 contract, and a live loopback webhook
receiver POST→JSONL test); wired into `verify-all.sh --lane
script-dry-runs` as before.

### Remaining gaps after W195

- Still a single Docker host/arm64, loopback-only topology (shared netns):
  no multi-host network, no clean-host systemd/supervisor deployment,
  no x86_64 or hosted CI run. Dashboards/recording rules remain unshipped.
- The live firing uses the labelled test-copy `for: 0s` override by
  design; the production `for: 2m` transition itself is covered by
  promtool unit tests, not by a 2-minute live wait. Alertmanager
  clustering/HA, real notification receivers (PagerDuty/Slack/email),
  and Alertmanager persistence across restarts are operator deployment
  concerns not exercised here (single-node, loopback, `--storage.path`
  in the disposable volume).
- Standby metrics were validated on a freshly cloned, caught-up standby
  with near-zero lag (0.014 s); sustained lag, archiver failure values,
  failover/promotion metrics, and slot lag remain covered by synthetic
  promtool tests and the replication drills, not by this observability
  drill. The exporter role needs superuser or `REPLICATION` visibility
  for `pg_stat_replication` rows (`pg_read_all_stats` alone returned the
  rows in this build once REPLICATION was granted; verify on your build).

## W217 monitoring dashboards: static validation (2026-12-28)

Status: **static validation PASS; no live Grafana server/render run**. W217
closed the documented "no dashboards" artifact gap with production Grafana
artifacts under `deploy/monitoring/dashboards/`:

- **Dashboard artifact:** `deploy/monitoring/dashboards/pgrust-overview.json`
  (`uid=pgrust-overview`, title `pgrust Observability Overview`, tags
  `pgrust`/`postgres`/`observability`/`metrics`, `schemaVersion=39`): 53
  panel entries (5 rows + 48 stat/timeseries panels, 78 PromQL targets, no
  duplicate ids/overlapping gridPos) across Status & availability, Instance
  aux (mTLS `/metrics` or bridge textfile), SQL contract (postgres_exporter),
  Watcher textfile (node_exporter), and Host capacity rows. 8 template
  variables: `datasource` (Prometheus datasource picker, referenced as
  `${datasource}` on every panel/target/query variable, no hardcoded uid),
  `job`, `instance`, `node_job`, `node_instance`, `aux_job`, `aux_instance`,
  `mountpoint`.
- **Metric coverage:** all 10 `postgres_exporter` SQL contract metrics
  (`pgrust_connections_current/max`, `pgrust_admission_gate_waiters`,
  `pgrust_active_queries_over_60s`, `pgrust_checksum_failures_total`,
  `pgrust_replication_lag_seconds`,
  `pgrust_replication_streaming_standbys/expected_standbys`,
  `pgrust_wal_receiver_connected`, `pgrust_wal_archiver_failing`); all 29
  native `pgrust_instance_aux_*` gauges from
  `crates/backend/postmaster/instaux/src/metrics.rs` (W195 live scrape
  observed 26; `lag_bytes`/`lag_ms`/`term` are conditional) plus 2
  bridge-only timestamps; all 26 watcher textfile metrics (healthcheck exit
  code/history, crash/memory counters, admission-stats queue/gate gauges and
  timeout counter, slow-query counter, 5 disk gauges, TLS expiry, 6
  backup/restore/PITR exit/success gauges, watcher last-run); host
  `node_filesystem_*`, `node_memory_*`, `node_systemd_unit_state`, and `up`.
  Thresholds mirror `alerts.yml` where an alert exists (healthcheck 1/2,
  connections 80%/90%, disk/inodes 80%/90%, host memory used 90%/95%,
  replication lag 30s/300s, TLS expiry 14d/3d, backup stale 26h,
  restore 8d, PITR 92d, slow-query >10/10m, etc.).
- **Provisioning/import notes:** `deploy/monitoring/dashboards/README.md`
  documents scrape/job label assumptions matching this repo
  (`job=pgrust`, `node_job=node`, `aux_job=pgrust-aux` or `node` with aux
  bridge, `mountpoint=/var/lib/pgrust`), variable behavior, metric-to-panel
  and alert mapping, file-provisioning/import steps, and limits.
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml` is an example
  Grafana file-provisioning provider with no credentials/secrets.
- **Validator:** `scripts/ops/test_monitoring_dashboards.py` (stdlib Python
  only) parses the dashboard and checks JSON/schemaVersion/uid/title/tags,
  unique panel ids, grid bounds/overlap, non-empty targets/refIds/exprs,
  datasource/template-variable references, secret-like keys/values, full
  contract coverage, and every metric/identifier in every expression against
  source-parsed allowlists (`alerts.yml` expressions,
  `postgres_exporter.yml`/`metrics_queries.sql` SQL metrics,
  `instaux/src/metrics.rs` native gauges, `pgrust_aux_bridge.py` bridge
  timestamps, `pgrust_metrics_watcher.py` watcher metrics, `node_*`/`up` from
  alerts) with explicit expected-contract equality checks (fail closed on
  missing/misnamed/drifted metrics). It optionally runs
  `promtool check rules` over a temporary rule file containing every dashboard
  expression; local `promtool` was absent in W217 so the run printed an
  explicit `SKIP (promtool not available locally)` and completed static
  validation. As an additional optional check, the cached digest-pinned
  `prom/prometheus@sha256:a6f2ddb4...` image was run with `promtool check rules`
  on a generated 78-rule file: **SUCCESS: 78 rules found** (container-only
  evidence; the validator still prints explicit SKIP when local `promtool` is
  absent). `--self-test` mutation checks **9 passed, 0 failed**
  (bad JSON, unknown/generic metric, duplicate id, undefined variable,
  hardcoded datasource, secret value, grid bounds, missing required metric).
  `deploy/monitoring/tests/test_dashboards.py` wraps the validator in the
  existing unittest discovery.
- **Validation commands (W217 run):**
  - `python3 scripts/ops/test_monitoring_dashboards.py --json` — **PASS**,
    contract `sql=10 native_aux=29 bridge_only=2 watcher=26 alert_exprs=39
    allowed=75`, dashboard `panels=53 targets=78 metrics=75`, `promtool: SKIP
    (promtool not available locally)`.
  - `python3 scripts/ops/test_monitoring_dashboards.py --self-test` —
    **9 passed, 0 failed**.
  - `python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v`
    — all tests pass (existing monitoring/bridge/watcher/healthcheck plus
    3 new dashboard validator tests).
  - `bash scripts/ops/test_observability_live_drill.sh` — 13/13 pass
    (unchanged drill contract).
  - `scripts/ci/verify-all.sh --lane doc-paths`, `--lane script-lint`,
    `--lane security-ratchet` — PASS (no `verify-all.sh`/workflow edits;
    main agent may wire `python3 scripts/ops/test_monitoring_dashboards.py`
    into `script-dry-runs`; unittest discovery already covers it through
    `deploy/monitoring/tests/test_dashboards.py`).
- **Evidence:**
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w217-monitoring-dashboards/`
  (`README.md`, validator logs/JSON, `--self-test` log, unittest log, shell
  test log, gate logs, `sha256sums.txt`, `metric-inventory.txt`).
- **Remaining gaps after W217:** no live Grafana server/datasource
  provisioning/render/screenshot/browser UI (static validation only); no
  recording rules; no optional `queries.sql` extension/memory-broker dashboard
  panels; still single-dev-host verification / no multi-host or clean-host
  Grafana+Prometheus deployment, no x86_64 or hosted CI run; live
  Alertmanager notification receivers/clustering/HA remain operator
  deployment concerns. Dashboard panels intentionally show "No data" when an
  optional source (aux mTLS, standbys, admission-stats NOTICE schedule, drill
  reports) is not deployed.

## W229 Hearth memory-pool metrics + dashboard row: static validation (2026-12-28)

Status: **static validation PASS; no live postgres_exporter/Prometheus/Grafana
scrape or render**. W229 surfaces the W223 `pgrust_memory_pool` SQL accounting
through the W217 monitoring contract:

- **postgres_exporter custom queries:** `deploy/monitoring/postgres_exporter.yml`
  / `deploy/monitoring/metrics_queries.sql` add five diagnostic query keys
  (`pgrust_memory_pool`, `pgrust_memory_pool_resident`,
  `pgrust_memory_pool_warm`, `pgrust_memory_pool_in_use`,
  `pgrust_memory_pool_allocator`) producing 26 gauges:
  `pgrust_memory_pool_{pool_allocates,pool_on,hearth_default,global_build,
  claimed_bytes,warm_free_bytes,lazy_committed_bytes,in_use_total_bytes,
  moved_vmas_bytes,warm_target_bytes,idle_tail_default,idle_tail_switch,
  idle_tail_active,idle_tail_cuts_total,idle_tail_runs_total,
  idle_tail_bytes_total,idle_tail_defers_total,idle_tail_splits_total,
  idle_tail_stops_total,idle_tail_ns_total,idle_tail_max_ns,resident_bytes,
  resident_age_ms,warm_bytes{part},in_use_bytes{tag},allocator_info{allocator}}`.
  Values are pivoted from view rows `kind/name/value/source/note` with
  non-numeric allocator rows excluded; resident metrics are emitted only when
  non-NULL (`HAVING COUNT(*) > 0`), so they are absent before the first present
  sweep/pool-off rather than fabricated zero. **Requires** a superuser to apply
  `scripts/memory-broker-views.sql` (`pgrust_memory_pool` view, OID 9082) before
  the queries can return samples. The 10 existing alert-contract SQL metrics
  are unchanged and no new alert rule/threshold was added; the validator's
  alert-reference gate still requires those 10 in `alerts.yml` and treats the
  26 W229 gauges as dashboard/export diagnostics.
- **Grafana dashboard:** `deploy/monitoring/dashboards/pgrust-overview.json`
  (`version` 2, `schemaVersion` 39) now has 64 panel entries (6 rows + 58
  stat/timeseries panels, 105 PromQL targets, 8 template variables, 101 metric
  tokens = all allowed contract metrics). New row id 54 "Hearth memory pool
  (W229, optional pgrust_memory_pool view)" adds panels 55-64: memory pool
  bytes (claimed/warm_free/in_use_total/lazy_committed/resident/warm_target/
  moved_vmas), warm-free split by `part`, in-use top-10 tags, pool state/build
  flags, idle-tail flags, cumulative idle-tail bytes/runs/cuts, idle-tail work
  counters/time, allocator info, resident sweep age, and warm-free share of
  claimed bytes (diagnostic visual only). Descriptions explain claimed vs warm/
  in-use/resident and the ~1 MB/conn retained-pool / idle-tail interpretation.
- **Validator/contract updates:** `scripts/ops/test_monitoring_dashboards.py`
  expects 36 SQL metrics (10 alert + 26 W229 diagnostics), requires the 10
  alert-contract SQL metrics in `alerts.yml`, requires `pgrust_memory_pool` in
  `queries.sql` and `FROM pgrust_memory_pool` in the exporter YAML, covers all
  36 SQL + 29 native aux + 26 watcher + 2 bridge-only metrics, adds a 10th
  fail-closed self-test mutation (missing memory-pool metric coverage), and
  still reports explicit `promtool: SKIP (promtool not available locally)`.
  `deploy/monitoring/tests/test_dashboards.py` asserts `sql_metrics=36`,
  `panel_count>=64`, `target_count>=105`, `metrics_used=101`, all 12 key pool
  metrics covered, and exporter/manual/`queries.sql` mirror content.
- **Validation commands (W229 run):**
  - `python3 scripts/ops/test_monitoring_dashboards.py --json` — **PASS**,
    contract `sql=36 native_aux=29 bridge_only=2 watcher=26 alert_exprs=39
    allowed=101`, dashboard `panels=64 targets=105 metrics=101`,
    `promtool: SKIP (promtool not available locally)`.
  - `python3 scripts/ops/test_monitoring_dashboards.py --self-test` —
    **10 passed, 0 failed**.
  - Cached digest-pinned `prom/prometheus@sha256:a6f2ddb4...` `promtool check
    rules` on the generated 105-expression dashboard rule file —
    **`SUCCESS: 105 rules found`** (container-only additional check).
  - `python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v`
    — **16 tests OK** (includes new W229 exporter/mirror test).
  - `bash scripts/ops/test_observability_live_drill.sh` — **13 passed, 0
    failed** (alerts.yml remains 39 rules; offline drill contract unchanged).
  - `python3 scripts/ops/test_memory_views.py` — **OK (89 checks; 13 functions,
    13 views, 19 settings switches)** (W223 SQL/Rust contract unchanged).
  - Native PostgreSQL 18 disposable SQL smoke (`postgres:18` cached digest,
    `--network none`, mock `pgrust_memory_pool` table with the W223
    `kind/name/value/source/note` shape and pool-on/off fixtures): all five
    exported queries execute; pool-on asserts scalar/subquery values, warm
    split 8 parts summing to warm_free, 16 in-use tags summing to in_use_total,
    resident rows present; pool-off/mimalloc asserts zeros/off, resident absent
    when NULL, allocator=mimalloc. **SQL_SMOKE_ON_OK / SQL_SMOKE_OFF_OK**
    (`sql-smoke-pg18.log`; native PG18 maturity check only — not live pgrust).
  - `scripts/ci/verify-all.sh --lane doc-paths`, `--lane script-lint`,
    `--lane security-ratchet` — **PASS** (no `verify-all.sh`/workflow edits).
- **Evidence:**
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w229-memory-pool-metrics/`
  (`README.md`, validator logs/JSON, `--self-test` log, unittest log, shell
  test log, W223 memory-views log, promtool container log, metric inventory,
  gate logs, `sha256sums.txt`).
- **Remaining gaps after W229:** static validation only — no live
  `postgres_exporter`/Prometheus/Grafana scrape or dashboard render, no live
  Linux SQL execution of the new pool queries; the optional
  `pgrust_memory_pool` view must be applied by a superuser before pool metrics
  appear; no new alert rule/threshold was added (pool panels are diagnostic);
  observability only — no ≤1 MB/conn reduction (W123/W128 still ~1.08–1.26
  MB/conn), no per-connection live/stack reduction; mimalloc-specific fields
  remain limited (Hearth fields zero/off under mimalloc); non-pool memory views
  (budget/broker/ladder/settings) are still not dashboarded; multi-host/
  clean-host/x86_64/hosted CI remain open.

## W231 Hearth memory observability + W229 metrics: live validation (2026-12-28)

Status: **live validation PASS on a fresh Linux aarch64 artifact built from
current main `adece599da`**. This closes the W223/W229 "no live Linux server /
SQL view / `postgres_exporter`" gap. No Rust, SQL, monitoring query, or
dashboard defect was found, so no code fix was needed; W231 changes docs and
evidence only. pgrust remains `v0.4-beta`, and this is observability closure,
not a per-connection memory reduction or production certification.

- **Fresh artifact:** built in existing builder image
  `w168-arm64-builder:rust1.96` (`rustc/cargo 1.96.0`) from worktree
  `swarm/w231-live-memory-observability` (base/commit `adece599da`) with
  `cargo build --locked --offline --profile fast-profile --target
  aarch64-unknown-linux-gnu -p main_main -p initdb -p psql` using isolated
  APFS-cloned `CARGO_HOME`/`CARGO_TARGET_DIR` caches (no host `~/.cargo`;
  build `113 s`). Version `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on
  `aarch64-unknown-linux-gnu`. `postgres` SHA-256
  `d92fb1bb9ff3869a0e694bd753373b1659d3fc2dd453ac2c55e14881cce2dda3`,
  `initdb` `1cbe01cba9e42a92bb9e6d0a93c6bada5f51b3f8ca650a65dbc2f1e0d2f18767`,
  `psql` `a1863d7e1e922007144f3cd194e927324c72b7816c06d853301b1eb05b978059`,
  share manifest `a496a972a158be5bb0e90622c89c4a50795bd16e3b5d97c59405daa8e667158b`
  (same as W215); binary `strings` contains `memctx: pool` and
  `pgrust_memory_pool`.
- **Primary live leg:** disposable `postgres:18`
  (`sha256:5bf055c7...`, `--network none`, `--user postgres`), fresh `initdb`,
  pgrust started with `shared_buffers=16MB io_method=sync
  max_stack_depth=60000 listen_addresses=''` on a Unix socket; superuser
  applied `scripts/memory-broker-views.sql` (all 13 functions/views created,
  no errors). Default Hearth allocator with Linux idle-tail default on:
  - **`pgrust: memctx`:** superuser rc 0; existing context forest, relcache,
    catcache, plancache, l2cache, process-wide context blocks, stack, and
    allocator lines are preserved, followed by four bounded
    `memctx: pool ...` NOTICE lines. Line 1 reported `allocator=hearth
    allocator_env=unset allocator_env_unknown=none hearth_default=1
    pool_allocates=1 pool_on=1` plus non-zero `claimed`, `warm_free`,
    `lazy_committed`, `in_use_total`, `resident`, `resident_age_ms`; the warm
    line's `zero+dirty+central+shelved+dead` equaled `warm_free`; all 16
    `in_use` tags summed to `in_use_total`; idle-tail line had all 12 fields
    plus 16 histogram entries (`default=1 switch=1 active=1`, zero counters);
    no negative or absurd values. Non-superuser role rejected with `ERROR:
    pgrust: memctx requires superuser` (rc 1).
  - **Views/functions:** `SELECT * FROM pgrust_memory_pool` returned 50
    distinct rows across six kinds (`allocator` 5, `pool` 8, `warm` 8,
    `resident` 2, `in_use` 16, `idle_tail` 11), values text, resident
    bytes/age non-NULL from the latest present sweep, no SQL errors.
    `pgrust_memory_settings` returned 163 rows including new
    `pool_idle_tail` (`PGRUST_POOL_IDLE_TAIL`: value 1, default 1, source
    default) and `pool_peak_release` (`PGRUST_POOL_PEAK_RELEASE`: 0, 0,
    default) rows plus allocator/tenant switches. The `LANGUAGE internal`
    aliases resolve through the reserved builtin OIDs (9081/9082 in
    `view.rs`/`seams_init`), while their `pg_proc` catalog rows get dynamic
    OIDs in a fresh cluster (observed 16441/16447) — expected, not a defect.
  - **Grant/execute semantics:** view SELECT denied before grant; direct
    function EXECUTE allowed by the default PUBLIC function grant, denied
    after `REVOKE EXECUTE ON FUNCTION pgrust_memory_pool() FROM PUBLIC`, and
    allowed after `GRANT EXECUTE ... TO w231_ro`; view SELECT allowed after
    `GRANT SELECT ON pgrust_memory_pool TO w231_ro`. The least-privilege role
    (`pg_read_all_stats` + those grants) also ran all five W229 queries.
  - **Workload movement:** a small table/sort/join/analyze workload plus three
    concurrent sleeping sessions moved pool accounting coherently
    (`claimed` 191,107,072 → 298,061,824, `in_use_total` 112,106,496 →
    180,477,952, `in_use.mcx` 131,072 → 327,680); after sessions closed and
    3 s idle `claimed` was 235,409,408, `warm_free` 59,688,448, resident
    210,391,040. Every snapshot held the warm/in-use sum invariants and
    non-negative bounds; the second `memctx` reflected moved values; server
    log had only the expected permission ERRORs plus shutdown admin FATAL, no
    panic/assert/crash.
  - **W229 SQL queries:** all five queries extracted from
    `deploy/monitoring/metrics_queries.sql` (`pgrust_memory_pool`,
    `_resident`, `_warm`, `_in_use`, `_allocator`) ran in psql as superuser
    and as the least-privilege role: base 21 columns/1 row with Hearth/pool/
    idle-tail flags 1 and numeric gauges; resident 1 non-NULL row; warm
    exactly 8 `part` rows; in-use exactly 16 `tag` rows; allocator `hearth|1`.
    Full `metrics_queries.sql` also ran with rc 0 and no SQL errors.
  - **Pool-off leg (`PGRUST_ALLOCATOR=mimalloc`, same artifact/network
    none):** `memctx` reported `allocator=mimalloc allocator_env=mimalloc
    allocator_env_unknown=none hearth_default=1 pool_allocates=0 pool_on=0
    claimed=0 warm_free=0 lazy_committed=0 in_use_total=0 resident=na
    resident_age_ms=na`, all warm/in-use zero, idle-tail `default=1 switch=0
    active=0`; view had 50 rows with both resident values SQL NULL; W229
    resident query returned 0 rows via `HAVING COUNT(*) > 0`; base flags were
    pool off/zeros, warm 8 zeros, in-use 16 zeros, allocator `mimalloc|1`;
    `pgrust_memory_settings` reported allocator=mimalloc source environment,
    `pool_idle_tail` value 0/default 1, `pool_peak_release` 0/0.
- **Real `postgres_exporter` 0.21.1:** cached digest-pinned
  `prometheuscommunity/postgres-exporter@sha256:3b8e05a8...` against a second
  disposable pgrust container on a private Docker bridge, fresh view plus
  least-privilege `pgrust_monitor` role: `pg_up 1`,
  `pg_exporter_user_queries_load_error 0`, all 26 W229
  `pgrust_memory_pool_*` metric names present as 48 series (21 scalars + 2
  resident + 8 `part` warm + 16 `tag` in-use + 1 `allocator="hearth"`), plus
  the 8 present existing alert SQL names (10-name contract; lag/wal-receiver
  absent as primary/empty). All pool values finite non-negative with
  `server="w231-exp-pgrust:5432"`. Exporter's unrelated default `wal`
  collector logged a pre-existing `pg_ls_waldir` permission denial under
  `pg_read_all_stats`; custom query load error stayed 0 and no custom query
  logged an error. Cached digest-pinned `promtool check metrics` on the
  exporter `pgrust_*` families parsed all 34 families with no syntax/type/
  duplicate errors, exiting 3 only for W229 naming-style lints (`_total` on
  cumulative gauges per W229's documented gauge semantics and abbreviated
  `_ns`/`_ms` units in three names); no rules/thresholds changed.
- **Validation/evidence:** end-to-end Python validation **716 passed, 0
  failed** (`live/live-validation.json`); evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w231-live-memory-observability/`
  (`README.md`, `env.txt`, `logs/linux-build.log`,
  `env-artifact-sha256.txt`, `live/main/`, `live/mimalloc/`,
  `live/exporter/`, `live/w229_queries.json`, `live/validate_live.py`,
  `logs/live-validation.log`, `cleanup.log`). Build caches were deleted after
  evidencing; all containers/networks were removed; offline repo gates
  (memory-views, dashboard validator/unittest, offline drill, doc-paths,
  script-lint, security-ratchet) pass (see `logs/gate-*.log`).
- **Honest limits after W231:** single local arm64 Docker host, non-root
  `postgres`, fast-profile build (`main_main/full` dist not rebuilt here), one
  server instance; no live Prometheus scrape/query, Grafana
  datasource/render/browser run, Alertmanager, or node_exporter in W231; no
  x86_64, clean-host, multi-host, or hosted CI; optional views still require a
  superuser to apply `scripts/memory-broker-views.sql` first; pool metrics
  remain diagnostic (no alert rule); mimalloc's Hearth pool fields are
  zero/off by design; observability only — **≤1 MB/conn target still unmet**
  (~1.08–1.26 MB/conn in W123/W128), no per-connection live/stack reduction,
  `memctx` stack high-water / broker `thread_stacks`/`allocator_retained`
  gaps remain; exporter default `wal` collector permission denial and
  promtool style lints on W229 gauge names remain open (unrelated/pre-existing
  style, no functional SQL error).

## W234 live Prometheus scrape, PromQL + provisioned Grafana validation (2026-12-28)

Status: **live validation PASS on one local arm64 Docker host** using the
fresh W231 pgrust Linux arm64 artifact (`postgres` SHA-256
`d92fb1bb...`) in a private user-defined bridge with real
`postgres_exporter` 0.21.1, Prometheus 3.17.0, Alertmanager, node_exporter,
and a freshly pulled Grafana 13.4.1. This closes the W229/W231 "no live
Prometheus scrape/PromQL/Grafana datasource" gap. No Rust, SQL, monitoring
query, alert, dashboard, or validator defect was found, so W234 changes docs
and evidence only (no code/config/test changes).

- **Live topology (disposable, named containers/network `w234-prom-net`,
  loopback-only host ports; all removed after evidencing):** pgrust ran from
  the W231 artifact in `postgres:18` (`sha256:5bf055c7...`, `--user postgres`,
  fresh `initdb`, TCP listen on the bridge, trust HBA for the private
  network); superuser applied `scripts/memory-broker-views.sql`; least-
  privilege `pgrust_monitor` (`pg_read_all_stats` + view SELECT/function
  EXECUTE) was used by the exporter; a small table/aggr workload plus two
  idle client sessions and a 1 s short-query churn loop kept
  connections/pool metrics nonzero without a >60 s active query.
  `postgres_exporter` (`sha256:3b8e05a8...`) ran the repo
  `deploy/monitoring/postgres_exporter.yml` via `--extend.query-path` and
  `--datasource.user-file`; Prometheus (`sha256:a6f2ddb4...`) loaded the repo
  `deploy/monitoring/alerts.yml` and scraped jobs `pgrust` (exporter) and
  `node` (node_exporter `sha256:7296504d...`); Alertmanager
  (`sha256:4e3d029e...`) was wired and active. Grafana
  `13.4.1` (`sha256:5733544633c2...`, pulled during W234) was file-provisioned
  with a Prometheus datasource and the repo `pgrust-overview.json` dashboard.
- **Exporter scrape:** `pg_up 1`,
  `pg_exporter_user_queries_load_error 0`, active-query/admission/connection
  SQL metrics live (`pgrust_connections_current 4`,
  `pgrust_connections_max 100`, `pgrust_active_queries_over_60s 0`,
  `pgrust_admission_gate_waiters 0`, checksum counters 0, streaming/expected
  standbys 0, archiver failing 0). All **26 W229 `pgrust_memory_pool_*` names
  / 48 series** appeared (21 scalars + 2 resident + 8 `part` warm + 16 `tag`
  in-use + 1 `allocator="hearth"`); live values were nonzero (first scrape
  `claimed 241,573,888`, `warm_free 90,025,472`, `in_use_total 144,552,448`,
  `resident_bytes 219,308,032`, `pool_on 1`, `idle_tail_active 1`,
  `idle_tail_cuts_total 6`, `idle_tail_runs_total 67`). The 8 present
  alert-contract SQL names matched W231; `pgrust_replication_lag_seconds`
  and `pgrust_wal_receiver_connected` were legitimately absent on a primary
  with no standby. The pre-existing default `wal` collector
  `pg_ls_waldir` permission denial remained in exporter logs; `promtool check
  metrics` parsed the scrape with no syntax/type/duplicate errors, exiting 3
  only for naming-style lints on upstream `pg_*` and 10 W229 `_total`/`_ns`/
  `_ms` names.
- **Live PromQL validation:** every one of the **105 dashboard targets** (`101`
  metric tokens) and **39 alert expressions** was run against Prometheus
  `/api/v1/query` (instant) with Grafana variables substituted
  (`job=pgrust`, `node_job=node`, `instance/node_instance/aux_instance=.*`,
  `mountpoint=/etc/hosts`), and range-vector expressions also against
  `/api/v1/query_range`: **0 parse/type errors** in both APIs. Dashboard
  results: **41 non-empty, 64 empty**; all 64 empties were expected and
  documented per record — aux mTLS/bridge not deployed, watcher textfile not
  run, no standby/replication fixture (lag/wal-receiver SQL-gated on primary),
  no systemd in the disposable container, no TLS/backup report wiring. All 39
  alert rules loaded in Prometheus with names matching `alerts.yml` (7 groups,
  39 rules), `/api/v1/alerts` was empty (healthy baseline, 0 firing), and the
  alert expressions evaluated empty because their firing thresholds are false.
  Key live checks passed: `up{job="pgrust"}==1`, `pg_up==1`, pool claimed/
  warm/in-use/resident > 0, pool flags `==1`, warm 8 parts/in-use 16 tags,
  connections > 1, replication standby/expected 0, archiver 0, and the two
  primary-absent replication metrics empty as expected.
- **Grafana provisioning/load (no image render claimed):** Grafana
  `/api/health` `database=ok` (13.4.1); provisioned Prometheus datasource and
  `uid=pgrust-overview` dashboard (`provisioned=true`, folder `pgrust`,
  `schemaVersion=39`, 64 panels, 105 targets exactly matching the repo JSON)
  loaded via `/api/dashboards/uid/pgrust-overview`; 7/7 live queries through
  Grafana `/api/ds/query` returned data frames (`up`, connections, pool
  claimed/warm/in-use/allocator, connection utilization) and label values
  `job`/`instance` resolved through the Grafana proxy. Image render is an
  honest **SKIP**: stock Grafana has no image-renderer plugin (`/render/...`
  HTTP 500, log `rendering service not available`); no screenshot/browser
  render was performed or claimed.
- **Validation/evidence:** Prometheus API validation JSON/scripts/logs at
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w234-live-prometheus-metrics/`
  (`README.md`, `env.txt`, `scripts/`, `conf/`, `logs/`, `live/`,
  `api/promql-validation.json`, `api/grafana-validation.json`,
  `api/targets.json`, `api/rules.json`, `api/alerts.json`, `cleanup.log`).
  Offline gates: dashboard self-test 10/0, validator PASS (`sql=36`,
  `allowed=101`; local promtool SKIP), monitoring unittest 16 OK,
  `test_memory_views.py` 89 OK, offline observability drill 13/13,
  doc-paths/script-lint/security-ratchet PASS. All containers/network
  removed (`cleanup.log`); no main-repo/workflow/verify-all edits.
- **Honest limits after W234:** single local arm64 Docker host/one server
  instance/fresh W231 fast-profile artifact (not rebuilt or dist
  `main_main/full`); no multi-host/clean-host/x86_64/hosted CI; Grafana
  image was pulled fresh and verified by API/query, but no image renderer/
  screenshot/browser UI run; Alertmanager was active with a default receiver
  but no notification delivery/webhook was re-tested; node_exporter ran in a
  disposable container without systemd and only container mountpoints
  (filesystem PromQL validated with `mountpoint=/etc/hosts`); aux mTLS and
  watcher textfile sources were not deployed (their panels/targets are
  legitimately empty); no standby/replication fixture (lag/wal-receiver
  empty); optional `pgrust_memory_pool` view still requires superuser apply;
  pool metrics remain diagnostic (no alert rule); exporter default `wal`
  collector permission denial and `promtool` naming-style lints remain open
  (pre-existing/unrelated); observability only — **≤1 MB/conn target still
  unmet** (W123/W128 ~1.08–1.26 MB/conn), no per-connection live/stack
  reduction, `memctx` stack high-water / broker `thread_stacks`/
  `allocator_retained` gaps remain.

## W237 update (2026-12-28): stack / thread-stack / allocator-retained accounting live results

- **Closed (code + live small-container evidence):** W223/W231's remaining
  code-completable accounting gaps are closed: `memctx` stack census fixed
  (typed mincore tag vector `Vec<u8>` — a pre-existing `i32` inference bug
  grouped four pages per iteration — plus excluding an isolated
  `pagegive::pin_thread_stack` low page from `high_water_kb`, reporting
  `pin_excluded_kb`), process-wide `thread_stacks` measured via
  `pagegive::thread_stacks()` over Linux `/proc/self/smaps` (main `[stack]` +
  pthread stacks, mapped/resident/main/largest/locked), and
  `allocator_retained` defined with explicit source (`allocator_count` with
  `PGRUST_ALLOC_COUNT=1`, else `accounts_door1`), measured Hearth
  `pool_present_free` lower bound, and a mimalloc fallback over
  `allocarena` committed 64 KiB slices when kernel VMA naming is unavailable.
  `pgrust_memory_pool` now returns 72 rows/8 kinds (was 50/6) by adding
  `stack` (8) and `retained` (14) rows; `pgrust_memory_reconcile` now measures
  `thread_stacks` and adds allocator-resident/pool-present/thread-stack info
  rows; `pgrust: memctx` preserves existing lines and adds the `stacks` and
  `allocator_retained` lines. Performance behavior/memory target unchanged.
- **Fresh artifact:** built from branch `swarm/w237-memory-accounting-gaps`
  (base `6a6000b8a9`) in `w168-arm64-builder:rust1.96` with isolated
  APFS-cloned `CARGO_HOME`/`CARGO_TARGET_DIR` caches and `cargo build --locked
  --offline --profile fast-profile --target aarch64-unknown-linux-gnu
  -p main_main -p initdb -p psql` (`logs/linux-build.log`); final `postgres`
  SHA-256 `a7010bd71b6d112012520bb46296de87376225ec0756ce1b4da047ccff4d388d`,
  `initdb` `1cbe01cb...`, `psql` `900390fe...`. Version `pgrust 0.4-beta
  (PostgreSQL 18.6 compatible) on aarch64-unknown-linux-gnu`; binary includes
  the new memctx/pool accounting strings (`logs/artifact-check.log`).
- **Live legs (all PASS, 723 assertions):** disposable `postgres:18`
  (`sha256:5bf055c7...`, `--network none`, `--user postgres`), fresh
  initdb/Unix socket, superuser applied `scripts/memory-broker-views.sql`:
  default Hearth, `PGRUST_ALLOCATOR=mimalloc`, and `PGRUST_ALLOC_COUNT=1`
  (three independent server instances). Each leg validated:
  - **`pgrust: memctx`:** existing lines preserved; stack line now
    `region_kb=368188 depth_now_kb=148 resident_kb=192 dirty_kb=192
    high_water_kb=192 pin_excluded_kb=4` (all three legs; was misleading
    `high_water_kb=368188` before W237); new `stacks` line (47–49 regions,
    ~14.5–16.0 GB mapped virtual, ~8.3–8.8 MB resident Rss, main 132 KiB
    mapped/~72–76 KiB resident, largest mapped 368 MiB/largest resident
    ~200 KiB, ~184–192 KiB locked, source `proc_smaps`); new
    `allocator_retained` line with all inputs/source/method and exact
    `retained = max(0, resident - live + not_resident_heap)` (default before:
    hearth, resident 137,641,984, mimalloc_resident 0, pool_present
    137,641,984, pool_present_free 15,466,496,
    resident_source=hearth_pool_present, live 41,191,197 accounts_door1,
    not_resident_heap 12,582,912, retained 109,033,699; after workload
    retained 120,959,545; mimalloc before/after: resident 160,878,592 →
    192,344,064, retained 131,940,693 → 124,466,123,
    resident_source=allocarena_committed_slices; alloc-count leg:
    allocator_live 48,826,992 → 121,115,240, live_source=allocator_count,
    retained 103,511,440 → 117,460,376). Pool lines remained coherent;
    non-superuser rejected (`requires superuser`).
  - **Views/functions:** `pgrust_memory_pool` 72 distinct rows/8 kinds
    (`allocator` 5, `pool` 8, `warm` 8, `resident` 2, `in_use` 16,
    `idle_tail` 11, `stack` 8, `retained` 14); stack rows match proc smaps and
    bounds; retained rows hold the exact formula and Hearth/mimalloc source
    expectations (mimalloc pool rows zero/off, `pool_present_free` NULL,
    committed-slice allocator_resident > 0; Hearth free-present lower bound
    0 < value <= pool_present). `pgrust_memory_reconcile` `thread_stacks`
    measured 8.58–8.84 MB resident with mapped info 14.87–15.88 GB (was NULL);
    `threads` 47–49; allocator/pool info rows present. `pgrust_memory_accounts`
    exposes allocator_resident/retained and mimalloc/pool/pool-free rows.
    Function EXECUTE/view SELECT grant semantics rechecked.
  - **Workload/snapshots:** all 72-key snapshots (before/after workload/
    during concurrent sessions/after sessions/after idle) passed coherence
    checks; concurrent sessions added 3 thread stacks (~1.13 GB mapped,
    ~0.5 MB resident); Hearth workload moved claimed/in-use/retained stats
    then idle release moved claimed/warm; mimalloc kept pool-off zeros, moved
    allocator retained under workload; server logs had no panic/assert/crash
    and only expected permission-denied/shutdown messages.
  - **W229 compatibility:** all five extracted `metrics_queries.sql` queries
    and the full `metrics_queries.sql` returned rc 0/no ERROR as superuser
    and least-privilege role (base 21 cols/1 row, resident 1/0 rows by
    allocator, warm 8 parts, in-use 16 tags, allocator label). No exporter or
    dashboard rebuild/scrape was performed in W237 (the W229 SQL filters still
    select the same 26 metrics; view additions are new kinds).
- **Offline/gates:** Rust unit tests updated/added (pagegive parser/format 2
  host + 12 Linux including spawned-stack live test inside builder; postgres
  lib 80 incl. stack high-water/pin/format/regression; memruntime allocator
  filtered 6; gravity_hosts c11 3) and targeted `cargo check`/`clippy -D
  warnings`; memory-views contract 103 checks; security-ratchet unchanged
  (no new unsafe/panic/unwrap); rustfmt clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w237-memory-accounting-gaps/`
  (`README.md`, `art/`, `logs/`, `live/{main,mimalloc,alloccnt}/`,
  `live/validate_live.py`, `live/live-validation.json`).
- **Honest limits after W237:** one local arm64 Docker/fast-profile host,
  three separate disposable single-server legs; no x86_64/clean-host/
  multi-host/hosted CI; optional views still need superuser apply;
  `thread_stacks` is Linux `/proc/self/smaps` only (not macOS) and uses stack
  VMA shape heuristics; `allocator_retained` remains a composition (Hearth has
  no allocator-internal retained stat; mimalloc committed-slice fallback
  excludes allocarena `own` range and OS arenas when `PGRUST_ALLOC_ARENAS=0`,
  then reports unavailable); no live Prometheus/Grafana render/exporter scrape
  in W237; observability only — **≤1 MB/conn target still unmet**
  (~1.08–1.26 MB/conn W123/W128), no per-connection live/stack reduction.


## W257: HA lease instance-aux observability (static/fixture/promtool only)

- Added `/v1/status` `ext.ha_lease_*`, native `/metrics`
  `pgrust_instance_aux_ha_lease_*` (7 optional gauges, emitted only when
  `pgrust.ha_lease_file` is configured), and the same bridge textfile gauges.
- Added `PgrustHALeaseInvalid` (valid==0 for 1m) and `PgrustHALeaseExpiring`
  (valid==1 and remaining_ms<2000 for 30s): 41 alert rules in 7 groups with
  promtool 3.17.0 unit tests and dashboard row/panels 65-67 (67 panels, 112
  targets; validator contract 36 native aux / 36 SQL / 26 watcher / 2 bridge).
- Validation was local Rust unit tests (instaux lib 27), Python monitoring
  tests (17), dashboard validator/self-test, `test_observability_live_drill.sh`
  (13), promtool `check rules` (41 SUCCESS) + `test rules` (SUCCESS). No new
  live Prometheus/Grafana scrape or alert-firing drill; details and limits in
  `docs/production/ha-observability-w257.md`.
