# Connection-scale and memory soak testing

Status: W8 deliverable (2026-12-22). Harness and methodology for measuring
connection memory, admission behavior, and long-run RSS stability. This is a
measurement asset, not a claim that the known risks are closed. It is not
wired into the 24–72h production gate (see
[Gaps and unknowns](#gaps-and-unknowns)); W145 adds a bounded weekly+manual
hosted CI lane (`.github/workflows/soak-ci.yml`, default 10m, 1k idle + 64
active, NOT a 24h replacement) plus offline report/gate self-tests. A live
short-run harness validation on macOS arm64 (dev build) is recorded in
[`soak-live-results.md`](soak-live-results.md); first Linux aarch64
fast-profile short runs (1k/5k idle and 5k idle + 64 active) are recorded in
[`soak-linux-results.md`](soak-linux-results.md). Both are short holds, not a
24–72h soak. W133 added `scripts/soak/soak_long.sh` (checkpoints/status/
collect) and `scripts/soak/linux_container_soak.sh`, and started a detached
24h 5k-idle Linux soak (`w133-soak-24h`); that run was **gap-tainted**
(960s host/VM suspend gap) and ended early at ~1h30m when the OrbStack VM
slept and was restarted to recover Docker, so it is incomplete evidence only
(preserved under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/`
and `out-24h-gap-tainted/`). W139 hardened the wrapper and added offline
`--dry-run`/`--status`/`--collect` self-tests wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`, then started a 24h run
(`w139-soak-24h-clean`) under host `caffeinate` (PID 23344). On 2026-12-23
`pmset -g log` proved the host entered **Clamshell Sleep** at 02:39:34Z and
only woke at 06:22:43Z despite `caffeinate` (`caffeinate` cannot override
lid-close sleep): `--status` showed `max_gap_s=13349 missed_intervals~453`,
and the saved pmset log verifies as a 13,389s/3h43m max sleep episode with 2
clamshell events. W139 is therefore **gap-tainted/incomplete evidence, not a
clean 24h result** (evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/`). W169 adds
`scripts/soak/host_wake_guard.sh` preflight/watch/saved-log verification and
offline `scripts/soak/test_host_wake_guard.sh` (wired into `script-dry-runs`)
so the next 24h/72h rerun fails closed on battery, closed lid/clamshell,
missing wake-lock, or any host suspend gap; see the host wake-guard section
and [`docs/runbooks/soak-host-wake-guard.md`](../runbooks/soak-host-wake-guard.md).
Do not quote either W133 or W139 as a completed clean 24h/72h result; analyzer
thresholds are unchanged and must not be relaxed to hide host gaps. W171
closes the cadence-reporting gap: `soak_report.py` now gates `sample_cadence`
against `sample_interval_s` (default 0 allowed missed intervals, post-sample
excluded) and emits a `cadence` summary object, so `connection_soak.sh`/
`soak_long.sh` checkpoints and `--collect` fail closed on host/VM wall-time
gaps. Re-analysis of a read-only copy of W139's in-progress CSV reports
`[FAIL] sample_cadence` (`missed_intervals=681`, `max_gap_s=13349`, 3 gaps)
while `per_connection_memory`/`rss_slope`/errors still PASS (evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w171-long-soak-cadence/`). The
already-running W139 automation still uses its old worktree scripts, so its
final collect must still be recorded as gap-tainted manually; future runs use
the gated analyzer. **W246 (2026-12-30)** then completed a separate clean 24h
3,000-idle Linux x86_64 soak on a dedicated Ubuntu 24.04 VPS using the default
harness and thresholds (fresh local `dist`/full artifact from `2e28f540c6`):
2,892 samples, `max_gap_s=31`, `missed_intervals=0`, 0 errors/timeouts/
cancels, 289 checkpoints, 0.7264 MB/conn steady delta, slope −3.428 MB/h
(R²=0.0860), all 7 checks PASS, graceful shutdown; local re-analysis matches
`summary.json`. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/` and
`docs/production/soak-linux-results.md` W246 section. This closes the clean
24h x86_64 3,000-idle result, not the 72h G3 gate, active/5k workload,
multi-run variance, or hosted CI.

## Why this exists

`docs/production/GOALS.md:43-44` records the open connection/memory risks:

- **~3 MB per connection vs the ≤1 MB target** (`GOALS.md:104-106`).
- **5k-connection validation on Linux is pending** (D4 fleet legs;
  `docs/design/connection-scaling.md:54,365-376`).
- **An unresolved soak RSS-growth marker** (`GOALS.md:44`).
- Admission gate + pooler interaction and a **24–72h soak** are part of G3
  (`GOALS.md:104-110`); the G3 exit gate requires a **72h soak stable with
  documented memory/latency**.

The connection-scaling campaign landed substantial wins, but did not hit the
≤1 MB bar. `docs/design/connection-scaling.md:15-39` reports warmed **3.46**
and passivated **2.99** fp MB/conn on macOS against the ≤1 MB target; the
remaining floor is allocator page geometry (mimalloc per-thread heaps), not
caches. D4 Linux validation found **mechanisms PASS, memory numbers DO NOT
TRANSFER**: Linux idle floor is ~6 MB/conn RSS (~4.3x the macOS fp numbers),
plus an unresolved soak RSS-creep flag (`connection-scaling.md:9-13`). The
measurement notes referenced there (`notes/connection-scaling-measurements.md`)
are not present in this checkout (`docs/production/verification-gaps.md:45`),
so the harness is the reproducible measurement path going forward.

This document defines:

1. How to run the soak harness and analyzer.
2. The 24–72h soak matrix, ramp steps, and workload profiles.
3. What to record and how pass/fail is decided.
4. Linux host tuning for 5k connections.
5. The pgrust GUCs/defaults that matter, with source paths.
6. How to compare against C PostgreSQL 18.
7. Explicit gaps and unknowns.

## Harness files and quick start

Files:

- `scripts/soak/connection_soak.sh` — configurable soak driver (bash,
  `set -euo pipefail`, `--help`, `--dry-run`/`--plan`).
- `scripts/soak/soak_report.py` — stdlib-only analyzer (linear RSS slope,
  per-connection memory estimate, `sample_cadence` gap gate from
  `--metadata` `sample_interval_s` or `--expected-sample-interval`,
  `--max-missed-intervals` default 0, threshold checks, `cadence`/`checks`
  summary JSON, `--self-test` with synthetic CSVs).
- `scripts/soak/soak_long.sh` — 24–72h orchestrator around
  `connection_soak.sh`: `--duration`, periodic stable checkpoints,
  `--status`, `--collect`, wrapper metadata/exit propagation, `--dry-run`
  (W133).
- `scripts/soak/linux_container_soak.sh` — in-container disposable-cluster
  launcher that runs `soak_long.sh` against a fresh `initdb`/server and
  records `container-meta.json`/`server.log` (W133).
- `scripts/soak/soak_ci_report.py` — bounded-CI gate/report generator: reads
  `container-meta.json`, `long-soak-meta.json`, `summary.json` and
  `samples.csv`, enforces hard errors/timeouts/cadence/artifact checks, reports
  analyzer threshold failures honestly under report-only or `--enforce-thresholds`
  policy, and emits Markdown + JSON (W145).
- `scripts/soak/test_soak_long.sh` — offline tests for the wrappers and CI
  report (W139/W145).
- `scripts/soak/host_wake_guard.sh` (+ `host_wake_guard.py`) — host-awake
  preflight (`--check`/`--preflight-file`), background `--watch`/`--start`
  monitor with gap/lid/power/caffeinate checks, `--status`, and
  pmset/monitor `--verify-log` for clean 24h/72h host windows (W169).
- `scripts/soak/test_host_wake_guard.sh` — offline shim/fixture tests for
  `host_wake_guard.sh` (W169).

The driver assumes the server is already running. It never starts/stops the
server, never edits `postgresql.conf`/GUCs/sysctls, never writes tables, and
kills only the child PIDs it spawned. Workload queries are read-only:
`--active-query` must start with `SELECT`, `WITH`, `VALUES`, `TABLE`, or
`SHOW`, may not contain `;` inside, and is rejected if it contains write/DDL
keywords (`INSERT`, `UPDATE`, `DELETE`, `DROP`, `ALTER`, `CREATE`, `TRUNCATE`,
`GRANT`, `REVOKE`, `COPY`, `VACUUM`, `REFRESH`, `REINDEX`, `CLUSTER`, `MERGE`,
`CALL`, `DO`, `LOCK`, `COMMENT`).

### Quick commands

```bash
# Inspect the plan, tools, prerequisite warnings, and Linux tuning notes.
scripts/soak/connection_soak.sh --dry-run \
  --host 127.0.0.1 --port 5432 --user postgres --db postgres \
  --idle-conns 1000 --active-conns 64 --hold-seconds 24h \
  --sample-interval 30 --ramp-steps 4 --ramp-interval 60 \
  --output-dir /var/tmp/soak-1k-24h

# 100 idle connections, 5-minute hold.
scripts/soak/connection_soak.sh --idle-conns 100 --hold-seconds 300 \
  --output-dir /var/tmp/soak-100

# 5,000 idle connections on a tuned Linux host (server max_connections must
# be > 5000 + reserved + 1 sampler; driver refuses otherwise).
scripts/soak/connection_soak.sh --host 10.0.0.10 --port 5432 \
  --user soak --db postgres \
  --idle-conns 5000 --hold-seconds 24h --sample-interval 30 \
  --pgrep-pattern 'postgres -D /var/lib/pgrust/data' \
  --data-dir /var/lib/pgrust/data \
  --server-log /var/log/pgrust/postgres.log \
  --output-dir /var/tmp/soak-5k-idle

# Mixed idle + read-only active workload (pgbench custom SELECT script).
scripts/soak/connection_soak.sh --idle-conns 1000 --active-conns 64 \
  --active-query 'SELECT count(*) FROM pg_class' \
  --hold-seconds 24h --sample-interval 30 \
  --output-dir /var/tmp/soak-1k-64a

# Analyze an existing CSV standalone (exit 0 pass, 1 fail, 2 input error).
# Fail-closed cadence check needs the expected sample interval from metadata
# (sample_interval_s) or --expected-sample-interval; missing it fails
# sample_cadence instead of silently skipping the gap gate.
python3 scripts/soak/soak_report.py --csv /var/tmp/soak-1k-24h/samples.csv \
  --summary-json /var/tmp/soak-1k-24h/summary.json \
  --metadata /var/tmp/soak-1k-24h/run-meta.json \
  --target-conns 1064 --max-mb-per-conn 1.0 --max-slope-mb-per-hour 1.0

# Synthetic analyzer unit tests (stdlib only, no server needed).
python3 scripts/soak/soak_report.py --self-test
```

Exit codes: `0` soak completed and all checks passed; `1` soak completed but
one or more thresholds/checks failed; `2` usage/configuration error; `3`
prerequisite/runtime error (missing tool, no server, probe failure, analyzer
failure).

### What the driver does

- Resolves `psql`/`pgbench` preferring explicit `--psql`/`--pgbench`, then
  `--pg-bin`/`PG_BIN`, repo-local pgrust clients
  (`target/release/psql`, `target/debug/psql`, `bin/psql`), PostgreSQL 18
  paths (`/usr/lib/postgresql/18/bin`, `/usr/local/pgsql/bin`,
  `/opt/homebrew/opt/postgresql@18/bin`, `/usr/local/opt/postgresql@18/bin`),
  then `PATH`. `pgbench` is required for idle connections; active workload
  falls back to `psql` `\watch` workers if `pgbench` is absent (best effort;
  `pgbench` is recommended).
- Discovers the server PID via `--server-pid`, or `--pgrep-pattern` (all
  matching PIDs summed; use this for C PostgreSQL postmaster + backends, and
  for pgrust's crash-supervisor parent + server child), or default
  `pgrep -x postgres`. `--server-pid` samples exactly one PID: with pgrust's
  crash supervisor the parent stays resident while the server child holds
  the backends, so sampling only one misses the other's RSS/threads. On
  Linux sum PSS for shared pages; on macOS RSS-only sums double-count shared
  pages. Filters out its own shell/client processes and transient `pgrep`
  matches whose command has already vanished (fixed in W45: a vanished PID
  used to count as an extra server process and force `pss_kb` empty for the
  whole Linux run).
- Probes the server read-only (`SELECT 1`, `SELECT version()`, selected
  `pg_settings`) and refuses to run if target + 1 sampler connection exceeds
  `max_connections`, unless `--allow-over-max-connections` is passed. It
  warns if the ordinary (non-reserved) ceiling is exceeded.
- Checks client `ulimit -n` and `ulimit -u` against target connections + 256
  headroom; warns on macOS when target > 2000 (~2048 thread ceiling per
  process).
- Writes `run-meta.json`, `samples.csv`, `logs/`, and `scripts/` under
  `--output-dir` (refuses to reuse a non-empty output directory).
- Samples `baseline` before load, `ramp`/`hold` during load, and `post` after
  stopping its own workload children. At normal completion it waits up to 3
  seconds for client children to exit naturally so pgbench flushes summary
  and error logs before TERM/KILL; signal traps skip the grace period.
- Runs `soak_report.py` to write `summary.json` and exits with the analyzer's
  pass/fail code.

Workload clients are started with `PGAPPNAME=connection_soak` so they do not
accidentally match pgrust's default `pgrust.admission_bypass_applications`
list (which includes interactive tools such as `psql`; `pgbench` is not in the
list — `connection-scaling.md:351-358`). The sampling `psql` keeps its default
application name so, when the soak user is a superuser, it can still bypass a
full connection queue to take samples. Note the corollary: admission-gate
(`max_active_queries`) tests must use a **non-superuser** role because
superusers and replication connections are exempt from D1
(`crates/backend/tcop/postgres/src/admission.rs:66-78`).

### Sampling and outputs

Per-interval CSV columns (`samples.csv`):

- Identity/time: `timestamp`, `epoch`, `elapsed_s`, `phase`
  (`baseline`/`ramp`/`hold`/`post`), `target_idle`, `target_active`,
  `target_conns`.
- Server process: `server_pids`, `server_processes`, `server_alive`, `rss_kb`,
  `pss_kb` (Linux `/proc/<pid>/smaps_rollup`; empty on macOS), `threads`
  (`/proc/<pid>/status` on Linux; `ps -M` on macOS).
- Connections (`pg_stat_activity` if available): `activity_ok`, `conns_total`,
  `conns_active`, `conns_idle`, `conns_idle_in_tx`,
  `conns_admission_waiting` (wait event type `Extension`, event
  `MaxActiveQueries`). The view is defined in
  `crates/bin/initdb/share/system_views.sql:878-904`.
- Admission/queue (`pgrust: admission stats` if available):
  `admission_stats_ok`, `admission_active`, `admission_waiters`,
  `admission_total_waits`, `admission_total_wait_ms`, `connqueue_queued`,
  `connqueue_total_queued`, `connqueue_served`, `connqueue_timeouts`,
  `connqueue_hangups`. The debug command and NOTICE format are in
  `crates/backend/tcop/postgres/src/simple_query.rs:436-450`; counters come
  from `crates/backend/tcop/postgres/src/admission.rs` and
  `crates/backend/storage/lmgr/lmgr_proc/src/connqueue.rs`. On C PostgreSQL
  this command is unavailable and the fields are empty; that is expected.
- Errors/timeouts: `errors_delta`, `errors_total` (cumulative matching client
  log lines: `ERROR:`, `FATAL:`, `PANIC:`, timeout/connection failure, out of
  memory), `timeouts_delta`, `timeouts_total` (cumulative connection-queue
  timeouts from admission stats when available), `sampler_errors_total`
  (`pg_stat_activity` sampling failures), optional `server_errors_total` and
  `query_cancels_total` (tail of `--server-log` from its start-of-run offset;
  counts `ERROR:/FATAL:/PANIC:/out of memory/terminating connection` and
  `canceling statement`).
- Disk: `disk_used_kb`, `disk_avail_kb`, `disk_used_pct` for `--data-dir` (or
  output dir if no data dir), plus `data_dir_kb` (`du -sk` of `--data-dir`
  when provided).

`summary.json` (schema `pgrust-soak-summary/1`) records baseline, peak, end,
steady-state (hold median) RSS, linear RSS slope (`slope_mb_per_hour`,
`slope_mb_per_day`, R², points, basis), `mb_per_conn` and
`mb_per_conn_peak`, errors/timeouts/cancels, thresholds, per-check pass/fail,
overall `pass`, notes, and embedded `run-meta.json` (config, tool versions,
server version/GUC snapshot, host `uname`, ulimits).

Thresholds (configurable):

| Check | CLI option | Default | Meaning |
|---|---|---|---|
| Per-connection memory | `--max-mb-per-conn` | `1.0` | `(median hold RSS − baseline RSS) / 1024 / target_conns`; `mb_per_conn_peak` is also reported but not gated |
| RSS slope | `--max-slope-mb-per-hour` | `1.0` | OLS slope of RSS MB vs elapsed hours over hold samples (fallback: load/all rows) |
| Client errors | `--max-errors` | `0` | Final cumulative `errors_total` |
| Queue timeouts | `--max-timeouts` | `0` | Final cumulative `timeouts_total` |
| Samples | — | `>= 2` | At least two RSS samples |
| Server alive | — | alive | No sample with `server_alive=0` |

The analyzer skips rows without valid `rss_kb`; missing optional columns are
reported in `notes` and do not crash it. PSS and admission/queue counters are
optional because macOS lacks PSS and C PostgreSQL lacks the pgrust debug
command.

## Long-soak orchestration and Linux container procedure (W133)

`soak_long.sh` wraps `connection_soak.sh` for multi-hour runs. It does not
start/stop a server and does not change workload/config semantics: it passes
the same read-only workload and thresholds through to `connection_soak.sh`,
then adds duration handling, checkpoints, status, collection, and run
metadata.

### Orchestrator quick commands

```bash
# Dry-run only: prints wrapper plan + connection_soak prerequisite/tuning checks.
scripts/soak/soak_long.sh --dry-run \
  --duration 24h --idle-conns 5000 --active-conns 0 \
  --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
  --checkpoint-interval 300 --output-dir /var/tmp/soak-5k-24h

# 24h 5k-idle run against an already-running server (fresh empty output dir).
scripts/soak/soak_long.sh \
  --host 127.0.0.1 --port 55432 --user postgres --db postgres \
  --duration 24h --idle-conns 5000 --active-conns 0 \
  --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
  --checkpoint-interval 300 \
  --pgrep-pattern 'postgres -D /var/lib/pgrust/soak/data' \
  --data-dir /var/lib/pgrust/soak/data \
  --server-log /var/lib/pgrust/soak/server.log \
  --pg-bin /usr/lib/postgresql/18/bin \
  --output-dir /var/tmp/soak-5k-24h

# 72h G3 release-gate profile: 5k idle + 64 active read-only clients.
scripts/soak/soak_long.sh --host 127.0.0.1 --port 55432 \
  --user postgres --db postgres --duration 72h \
  --idle-conns 5000 --active-conns 64 --active-query 'SELECT 1;' \
  --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
  --checkpoint-interval 300 \
  --pgrep-pattern 'postgres -D /var/lib/pgrust/soak/data' \
  --pg-bin /usr/lib/postgresql/18/bin \
  --output-dir /var/tmp/soak-5k-64a-72h

# Live progress (read-only; works from host on bind-mounted run dir too).
scripts/soak/soak_long.sh --status --output-dir /var/tmp/soak-5k-24h

# Final/partial analysis with thresholds recorded in run-meta.json.
scripts/soak/soak_long.sh --collect --output-dir /var/tmp/soak-5k-24h
```

`--duration` and `--checkpoint-interval` accept integer seconds or `s`/`m`/
`h`/`d` suffixes. `--output-dir` must be absent/empty in run mode (refused
otherwise, same policy as `connection_soak.sh`); `--dry-run` writes nothing.

Outputs added under `--output-dir`:

- `checkpoints/latest.csv` — stable snapshot of complete rows from
  `samples.csv` (partial trailing line dropped).
- `checkpoints/latest.json`, `checkpoints/latest.txt` — last checkpoint
  analysis (same `soak_report.py` thresholds as the run).
- `checkpoints/checkpoint-NNNN.json` — retained numbered checkpoint summaries;
  `checkpoints/checkpoints.log` — one progress line per checkpoint (elapsed,
  rows, pass flag, steady RSS MB, peak PSS MB, MB/conn, slope/R², errors,
  timeouts, analyzer rc).
- `soak-long.pid`, `long-soak-command.txt`, `soak-long.driver.log` — driver
  PID, shell-quoted invocation, and a copy of the driver log.
- `long-soak-meta.json` — `schema=pgrust-long-soak-meta/1`, wrapper config,
  `status` (`running`/`completed`/`aborted`/`interrupted`), `driver_pid`,
  timestamps, `elapsed_s`, `driver_rc`, `checkpoints_written`,
  `summary_file`.
- `summary.json` is written by `connection_soak.sh` at completion (exit 0/1)
  exactly as before. If the driver is killed/interrupted before that, the
  wrapper writes `summary.partial.json` instead of overwriting a final
  summary. `--collect` refuses while `long-soak-meta.json` says `running`
  or the driver PID is alive unless `--force` is passed, then snapshots
  `samples.csv` and writes/refreshes `summary.json` using the thresholds from
  `run-meta.json`.
- Signal handling forwards TERM/INT to the driver (which stops only its own
  children), records `status=interrupted`/`interrupted_signal`, and exits
  143/130. A run whose driver is not visible in the caller's PID namespace
  (e.g. container host) is still recognized via `long-soak-meta.json`
  `status=running`; use `docker exec` for the live PID check.
- `--status` also reports CSV cadence (`max_gap_s`, `missed_intervals~N`) and
  warns on gaps larger than the expected `sample_interval_s`, catching
  host/VM suspension or sampler stalls. `elapsed_s` is wall clock, so a
  suspended VM counts wall time without continuous soak runtime: record the
  gap, and for clean 24h/72h evidence run on a wake-locked/dedicated host or
  rerun if `missed_intervals` is nonzero.
- **W139 hardening:** `soak_long.sh` now refuses `--force` without `--collect`
  and mixed modes (`--dry-run --status`, etc.), resolves an auto/omitted
  `--output-dir` before building the child command (no empty `--output-dir`
  argument), and falls back to `long-soak-meta.json` for thresholds/sample
  interval when `run-meta.json` is absent (e.g. forced partial collection).
  `linux_container_soak.sh` adds `--status` and `--collect` (plus
  `--collect --force`) delegation to `soak_long.sh` for `RUN_DIR/soak`.
  `scripts/soak/test_soak_long.sh` covers these modes offline (dry-run writes
  nothing, status cadence/delta, collect PASS/honest FAIL/refusal/--force,
  metadata fallback, launcher delegation); `soak_report.py --self-test` and
  the new test are wired into `scripts/ci/verify-all.sh --lane
  script-dry-runs`.
- **W171 cadence gate:** `soak_long.sh` checkpoints and `--collect` pass
  `--expected-sample-interval` from `run-meta.json`/`long-soak-meta.json` to
  `soak_report.py` (which also derives it from `--metadata`). `summary.json`
  includes `cadence` (`expected_interval_s`, `max_gap_s`, `missed_intervals`,
  `gap_count`, `row_count`, `elapsed_row_count`, `allowed_missed_intervals`)
  and a `sample_cadence` check; default allowed missed intervals is 0, and
  missing expected interval/insufficient cadence rows fail closed. The final
  `post` sample is excluded from cadence (consistent with bounded CI), while
  memory/slope/error/timeout thresholds are unchanged. `--status` retains the
  live cadence warning and its summary digest shows `[FAIL] sample_cadence`
  after a gapped collect/checkpoint. Do not use `--max-missed-intervals` to
  green a release claim (diagnostic only); W139 final collection remains
  gap-tainted regardless of its old automation's summary.

`connection_soak.sh` server-process discovery filters out wrapper processes
(`soak_long.sh`, `linux_container_soak.sh`) as well as `connection_soak.sh`/
`psql`/`pgbench`/`pgrep` and any command line carrying `--pgrep-pattern` so
that the `--pgrep-pattern` argument passed to a wrapper is not mistaken for a
server process (verified in a short smoke: `server_processes=2`,
`threads=49+108=157` for 100 idle + 8 active).

- **W145 hardening and bounded CI lane:** `soak_long.sh` now preserves the
  driver log and writes `long-soak-meta.json` `status=aborted` even when the
  driver fails before creating `samples.csv`, maps HUP to exit 129, and on
  interruption bounds TERM→SIGKILL escalation with
  `SOAK_LONG_KILL_GRACE_SECONDS` (default 30s) so a stuck driver cannot hang
  the wrapper. `linux_container_soak.sh` cleanup no longer runs broad
  `pkill -x postgres`; it signals only its own `SERVER_PID` and processes
  matching `postgres -D <run-dir>/data` (supervisor + child), records
  `stop_status`/`signaled_pids` in `server-stop.log`, and embeds
  `soak_summary`/`long_soak_meta` digests (pass, MB/conn, slope, errors,
  failed checks) in `container-meta.json`. `.github/workflows/soak-ci.yml`
  adds a bounded hosted lane (Sunday 04:47 UTC + `workflow_dispatch`):
  offline soak self-tests, a fast-profile artifact build, and a
  `postgres:18` disposable-container run (default 10m, 1000 idle + 64 active
  read-only clients, 4×5s ramp, 15s samples, 120s checkpoints, inputs capped at
  30m / 1500 idle + 128 active). `soak_ci_report.py` gates on artifacts,
  completed metadata/exit codes, zero client/admission/sampler/server errors
  and cancels, server-alive samples, clean cadence (excluding the post-shutdown
  sample), requested duration, achieved connection target and threshold
  consistency; analyzer threshold failures are reported honestly and only fail
  the job when dispatched with `enforce_thresholds=true` (default report-only
  warning, explicitly not a green memory/slope result). Artifacts
  `soak-report` include `soak-report.md/.json`, container log/rc, `samples.csv`,
  `summary.json`, `run-meta.json`, `long-soak-meta.json`, `container-meta.json`,
  `checkpoints/`, `server.log` and stop logs. This lane is **not** a 24h/72h
  replacement; the hosted workflow is locally validated and not yet dispatched
  on GitHub Actions (see [`soak-linux-results.md`](soak-linux-results.md) W145
  section for local Docker evidence and exact commands).

### Honest long-soak pass/fail criteria

The analyzer thresholds and checks are unchanged by the wrapper:
`--max-mb-per-conn 1.0` (`(hold-median RSS − baseline RSS)/1024/target_conns`),
`--max-slope-mb-per-hour 1.0` (OLS over hold-phase samples; `R²` reported),
`--max-errors 0`, `--max-timeouts 0`, `>=2` RSS samples, server alive in every
sample. Supplementary manual checks remain: `server_errors_total=0`,
`query_cancels_total=0`, `sampler_errors_total=0`, achieved connections equal
target, stable thread count (`baseline workers + connections`), bounded disk.

- **Checkpoint slopes are diagnostic, not the gate.** Early checkpoints
  include the connection ramp/burst inside the short window; slopes can be
  huge positive or negative and `pass=false` because `per_connection_memory`
  already exceeds 1.0 (known floor ~1.08–1.21 MB/conn). Only the final
  whole-run `summary.json` is the run result; a checkpoint is not leak
  evidence either way.
- **Do not adjust thresholds to make a run green.** With W123 default-on +
  W128 reductions the measured floor is ~1.08 (1k) / 1.20 (5k) / 1.21
  (5k+64) MB/conn, so `per_connection_memory` is expected to FAIL against
  the 1.0 threshold until floor work lands (or the target is formally
  revised and documented). A 24h/72h run passes only if ALL analyzer checks
  pass and manual supplementary checks are clean; a long run with zero
  errors and near-zero slope but 1.20 MB/conn is **memory gate FAIL, stability
  evidence PASS** and must be reported that way.
- **Slope interpretation over 24–72h:** the gate remains `slope_mb_per_hour
  <= 1.0` (default); the unresolved RSS-creep marker historically calls for
  tightening once a baseline exists (e.g. `<=0.5` MB/h or near-zero within
  noise, plus `R²`/residual inspection for step changes). Report baseline,
  steady/peak/end RSS and PSS, MB/conn, slope MB/h and MB/day, `R²`, sample
  count, duration, and errors/timeouts/cancels. A single 24h run is one
  sample of evidence, not 72h G3 exit; repeat 72h rows on separate boots.
- **Collect after completion:** wait until `long-soak-meta.json` has
  `status=completed` (or the container has exited with rc 0/1), inspect
  `summary.json`/`checkpoints/checkpoints.log`/`server.log`, then run
  `soak_long.sh --collect --output-dir DIR` to re-analyze with the same
  thresholds if needed. Treat exit 1 as an honest threshold/check FAIL.

### Linux container follow-up (detached 24–72h run)

Build a current Linux `fast-profile` artifact outside the repo (Docker
`rust:1.96-bookworm`, Rust 1.96.0; W128 took 77 s incremental, W133 fresh
target 1m33s):

```bash
ART=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak
WT=/Users/nx3/ws_outrepo/pgrust-wt/w133-long-soak
docker run -d --name w133-build --hostname w133-build \
  --ulimit nofile=1048576:1048576 \
  -v "$WT:/repo:ro" -v "$ART:/artifacts" -e CARGO_TARGET_DIR=/artifacts/target \
  -w /repo rust:1.96-bookworm sleep infinity
docker exec w133-build bash -c '
  set -e; export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -y --no-install-recommends \
    build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates
  cd /repo && cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql -j 12'
mkdir -p "$ART/bin"
cp "$ART"/target/fast-profile/{postgres,initdb,psql} "$ART/bin/"
cp -R "$ART"/target/fast-profile/share "$ART/bin/share"
(cd "$ART/bin" && sha256sum postgres initdb psql > SHA256SUMS)
```

Prepare a lab container with the W123/W128 client tools and unprivileged
user, mount the artifact read-only at `/artifacts`, the repo read-only at
`/repo`, and the output directory writable at `/out`. The container main
process tails `/out/container.log` so `docker logs` shows the live run:

```bash
OUT=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h
mkdir -p "$OUT" && chmod 777 "$OUT"
docker run -d --name w133-soak-24h --hostname w133-soak-24h \
  --ulimit nofile=1048576:1048576 \
  --sysctl net.core.somaxconn=8192 \
  --sysctl net.ipv4.tcp_max_syn_backlog=8192 \
  --sysctl "net.ipv4.ip_local_port_range=10000 65000" \
  -v "$ART:/artifacts:ro" -v "$WT:/repo:ro" -v "$OUT:/out" \
  -w /repo rust:1.96-bookworm \
  bash -c 'while [ ! -f /out/container.log ]; do sleep 1; done; exec tail -n +1 -f /out/container.log'

# Once (as root inside container): PG18.7 client + pgbench + procps/python3 + user lab.
docker exec w133-soak-24h bash -c '
  set -e; export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --no-install-recommends ca-certificates curl gnupg procps python3 util-linux
  install -d /usr/share/postgresql-common/pgdg
  curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
    https://www.postgresql.org/media/keys/ACCC4CF8.asc
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" \
    > /etc/apt/sources.list.d/pgdg.list
  apt-get update -qq && apt-get install -y --no-install-recommends postgresql-client-18
  cd /tmp && apt-get download postgresql-18
  mkdir -p pgextract && dpkg-deb -x postgresql-18_*.deb pgextract
  install -m 0755 pgextract/usr/lib/postgresql/18/bin/pgbench /usr/lib/postgresql/18/bin/pgbench
  rm -rf pgextract postgresql-18_*.deb
  useradd -m -s /bin/bash lab 2>/dev/null || true
  chown -R lab:lab /out'

# Dry-run first (no files written). Then start detached 24h run (or 72h).
docker exec --user lab w133-soak-24h bash /repo/scripts/soak/linux_container_soak.sh \
  --run-dir /out/run --artifact-dir /artifacts --repo-dir /repo \
  --duration 24h --idle-conns 5000 --active-conns 0 \
  --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
  --checkpoint-interval 300 --dry-run
docker exec -d --user lab -e SOAK_COMMIT="$(git rev-parse --short=12 HEAD)" w133-soak-24h \
  bash -c 'bash /repo/scripts/soak/linux_container_soak.sh \
    --run-dir /out/run --artifact-dir /artifacts --repo-dir /repo \
    --duration 24h --idle-conns 5000 --active-conns 0 \
    --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
    --checkpoint-interval 300 > /out/container.log 2>&1'
```

`linux_container_soak.sh` creates a fresh cluster under `/out/run/data`
(`initdb --no-locale --encoding UTF8 -U postgres -A trust`), starts pgrust
with the pinned profile (`port=55432`, `listen_addresses=127.0.0.1`,
`max_connections=6000`, `shared_buffers=16MB`, `io_method=sync`,
`max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`,
`log_min_messages=debug1`, server `ulimit -n 1048576`, `ulimit -s 65520`,
`RUST_MIN_STACK=33554432`, default-on Linux Hearth `PGRUST_POOL_IDLE_TAIL`),
runs `soak_long.sh` with client `ulimit -n 65536` and PG18.7
`psql`/`pgbench`, then stops only its own server and writes
`/out/run/container-meta.json` (artifact SHA-256s, config, rc, timings,
uname/CPU/RAM, `pool_idle_tail_env=unset`, `allocator_env=unset`). For 72h
use `--duration 72h` and a fresh `--run-dir`/host `OUT`; for the mixed D4/G3
leg add `--active-conns 64 --active-query 'SELECT 1;'` (or pass extra
`soak_long.sh` flags after `--`).

Inspect/monitor/collect:

```bash
docker ps --filter name=w133-soak-24h
docker logs --tail 50 w133-soak-24h
docker exec --user lab w133-soak-24h bash -c \
  'cd /repo && bash scripts/soak/soak_long.sh --status --output-dir /out/run/soak'
# Or via the launcher's --status/--collect delegation (RUN_DIR/soak):
docker exec --user lab w133-soak-24h bash /repo/scripts/soak/linux_container_soak.sh \
  --run-dir /out/run --repo-dir /repo --status
# Host-side read-only status also works on the bind mount:
bash scripts/soak/soak_long.sh --status --output-dir "$OUT/run/soak"
# Completion: /out/run/soak/long-soak-meta.json status=completed and
# /out/run/soak/summary.json exist; container-meta.json has soak_rc.
cat "$OUT/run/container-meta.json"
tail -n 20 "$OUT/run/soak/checkpoints/checkpoints.log"
bash scripts/soak/soak_long.sh --collect --output-dir "$OUT/run/soak"
```

### Host wake-lock and OrbStack sleep guard (W139/W169)

On macOS/OrbStack, host sleep pauses the Docker VM: the soak sampler and
container freeze, `soak_long.sh --status` later reports a `max_gap_s` gap /
`missed_intervals>0`, and the Docker socket can hang on wake (W133 lost its
run this way at ~1h30m, after an earlier 960s gap). **Caffeinate is necessary
but not sufficient:** W139's host still entered Clamshell Sleep on battery
with the lid closed at 02:39:34Z–06:22:43Z; `caffeinate -dimsu` cannot
override clamshell/lid-close sleep. Before starting any detached multi-hour
soak from the macOS host, keep the lid open on AC power (or have the owner
run `sudo pmset -a disablesleep 1` manually and restore it afterward, or use a
dedicated Linux host/VM configured never to suspend), hold an explicit
wake-lock that outlives the planned hold plus margin, and confirm it asserts:

```bash
ART=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak
nohup caffeinate -dimsu -t 120000 > "$ART/caffeinate.log" 2>&1 &
echo $! > "$ART/caffeinate.pid"
ps -o pid,etime,command -p "$(cat "$ART/caffeinate.pid")"
pmset -g assertions | grep -A2 caffeinate
# Expect PreventUserIdleSystemSleep and PreventUserIdleDisplaySleep assertions.
# -t is seconds: 120000s (~33h) covers a 24h hold; use e.g. 300000s for 72h.
```

Keep the `caffeinate` process alive for the whole run; do not stop/reboot
OrbStack or Docker while the soak container is active. If the host/VM sleeps
or the container restarts anyway, preserve the output as gap-tainted/
incomplete (`--collect --force` writes `summary.json` from complete rows) and
rerun cleanly on a fresh output directory. Confirm cadence early and at
completion: `--status` should report `max_gap_s` ≈ sample interval and
`missed_intervals~0`. W139's run (`w139-soak-24h-clean`) is **gap-tainted**
despite `caffeinate` (see intro/W139 result above and
[`soak-host-wake-guard.md`](../runbooks/soak-host-wake-guard.md)); do not start
the next 24h/72h clean run without the W169 preflight and guard below.

#### Host-awake preflight + guard (W169)

`scripts/soak/host_wake_guard.sh` is a local, read-only host check/monitor; it
never changes `pmset`/sysfs settings, never requires sudo, never stops or
modifies a soak container/server, and does not change analyzer thresholds.

```bash
ART=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/<new-clean-run>
GUARD=scripts/soak/host_wake_guard.sh

# Preflight: macOS fails on battery/discharging (unless --allow-battery, an
# explicit non-gated warning override), closed clamshell, or missing active
# caffeinate PreventSystemSleep assertion; warns on recent pmset sleep history.
# Linux checks sysfs AC/battery, ACPI lid if present, and systemd-inhibit.
bash "$GUARD" --check --evidence-dir "$ART/host-wake-guard"
bash "$GUARD" --preflight-file "$ART/host-wake-guard/host-wake-guard-preflight.json"

# Start guard before the soak (duration >= hold+ramp+margin; 0 = until TERM):
nohup bash "$GUARD" --watch --evidence-dir "$ART/host-wake-guard" \
  --duration 25h --interval 30 > "$ART/host-wake-guard/watch.stdout" 2>&1 &

# While running: read-only status; fails/stops on wall clock gap > --max-gap
# (default interval+5s), closed lid, battery/discharging, or lost caffeinate.
bash "$GUARD" --status --evidence-dir "$ART/host-wake-guard"

# After completion/collect: verify guard log and saved pmset log (default
# --max-sleep-s 0; any clamshell or sleep episode fails with exit 1).
bash "$GUARD" --verify-log "$ART/host-wake-guard/host-wake-guard.log" \
  --evidence-dir "$ART/host-wake-guard"
pmset -g log > "$ART/pmset-at-end.log"
START_EPOCH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["started_epoch"])' \
  "$ART/host-wake-guard/host-wake-guard.json")"
bash "$GUARD" --verify-log "$ART/pmset-at-end.log" \
  --since "$START_EPOCH" --evidence-dir "$ART/host-wake-guard-pmset-verify"
```

Exit codes: 0 clean/pass, 1 fail/violation, 2 usage, 3 prerequisite/missing
file. Evidence: `host-wake-guard-preflight.{json,txt}`,
`host-wake-guard.{json,log,pid}`, `host-wake-guard-verify.{json,txt}` under
`--evidence-dir`. Owner requirements and exact W139 incident details are in
[`docs/runbooks/soak-host-wake-guard.md`](../runbooks/soak-host-wake-guard.md).
`scripts/soak/test_host_wake_guard.sh` covers clean/dirty preflight, minimal
Linux checks, W139 clamshell-gap/idle/incomplete pmset fixtures, window
filters, and short clean/gap/lid/battery/TERM watch runs with PATH shims; it
is wired into `scripts/ci/verify-all.sh --lane script-dry-runs`. Next clean
24h/72h rerun plan: resolve host wake safety per the runbook (lid open+AC or
owner `sudo pmset -a disablesleep 1` or dedicated Linux host), pass preflight,
run the guard over the full soak window, collect with existing commands, and
require clean status + both `--verify-log` exits 0 before calling the run
clean. W169 local validation evidence is outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w169-soak-guard/`.

Do not kill the detached container before the hold ends; if it dies early
(`long-soak-meta.json` still `status=running` and samples stop advancing),
inspect `/out/run/server.log` and `/out/container.log`, then collect the
partial CSV with `--collect --force` (writes `summary.json` from complete
rows) and record it as an aborted/incomplete run, not a 24h pass. Container
CPU/RAM is the shared Docker VM (no cgroup limit); 5k idle uses ~2.4k threads
at plateau and ~6–7 GB RSS in W128, so check host free RAM before starting
and keep the server/proxy loopback tuning above. Leave the container running
until collection is complete; remove it only after archiving `/out`.

## Methodology

### Environment pinning and preconditions

Record in the run output / report (the driver embeds most of this in
`run-meta.json`):

- pgrust (or C PostgreSQL 18) build/commit and binary path; `SELECT version()`.
- Host: CPU model/count, RAM, kernel (`uname -a`), virtualization/bare metal,
  storage, THP/overcommit/swappiness/cgroup v2 memory limit.
- Client placement (same host loopback vs separate host/network); client
  `ulimit -n`/`ulimit -u`; `PG_BIN`/client versions.
- Server config: `max_connections`, `superuser_reserved_connections`,
  `reserved_connections`, `max_active_queries`, `connection_queue_size`,
  `connection_queue_timeout`, `idle_passivate_timeout`,
  `idle_passivate_stack`, `shared_catalog_cache`, `catcache_size_limit`,
  `relcache_size_limit`, `io_method`, `shared_buffers`, `work_mem`,
  `max_stack_depth`, and memory-watchdog/budget GUCs. Use a fixed config per
  matrix row; do not change server config mid-run.
- `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `-c io_method=sync`,
  `-c max_stack_depth=60000` are the documented pgrust startup settings
  (`README.md:97-104,192-199,360-363`).

Use a dedicated server/cluster for soaks. The driver counts all client
backends in `pg_stat_activity` (excluding its own sampler connection), so
unrelated clients contaminate connection counts and memory readings.

### Phases, warm-up, and passivation

1. **Baseline**: one sample before any workload clients are spawned. This is
   the RSS floor of the running server with no soak connections (but includes
   whatever caches/buffers are already warm). Record it; do not compare
   against a cold process after restart unless the run starts immediately
   after server start.
2. **Ramp**: spawn idle/active clients in equal steps
   (`--ramp-steps`, `--ramp-interval`). Ramp steps let you observe connect
   bursts and admission queueing; for D4 the recommended steps are
   0 → 100 → 500 → 1,000 → 2,000 → 5,000 connections (or at least
   100 → 1k → 5k) with a short settle at each step.
3. **Hold**: keep clients open for `--hold-seconds`. For idle profiles the
   pgbench script is `SELECT 1;` followed by `\sleep 5`, so connections are
   idle in `pg_stat_activity` most of the time but still execute a read every
   ~5s. That periodic query resets pgrust's one-shot idle passivation timer,
   so with the default `idle_passivate_timeout=60s` standard idle rows
   measure the **warmed** floor, not the passivated floor. To observe
   passivation, use a server configured with `idle_passivate_timeout` below
   the inter-query interval (e.g. 3s) or a separate quiet-client lab harness
   that holds sessions without periodic queries, and record which mode was
   used. Warmed memory is what a burst of new sessions pays before
   passivation; passivated memory is the long-idle steady state.
4. **Post**: stop only the driver's own children, wait briefly, and sample
   again. `end` in the summary is the last RSS sample (post-load); the
   difference from baseline shows retained memory after clients disconnect.
5. **Reactivation (optional, separate script)**: after passivation, send one
   catalog-heavy read query on idle sessions and record the reactivation
   latency/peak; `connection-scaling.md:304-307` reports ~4ms worst probe on
   macOS. The current driver does not implement a reactivation burst.

### Connection ramp steps

- Use `--ramp-steps`/`--ramp-interval` for linear steps; for a specific
  sequence (100/1k/5k) run separate matrix rows or a short custom ramp.
- Watch `conns_total` vs target during ramp: pgbench/psql connection setup
  can lag; if `conns_total` never reaches target, the MB/conn estimate is
  diluted. The analyzer uses the configured target (`target_conns`), not
  observed connections; check the CSV connection columns for the achieved
  count.
- For queue testing, intentionally set target > `max_connections - band`
  with `connection_queue_size > 0` and `--allow-over-max-connections`; expect
  queueing and possibly 53300 timeouts after `connection_queue_timeout`.
  Remember D6 queue waiters are parked before PGPROC allocation, so they do
  not appear in `pg_stat_activity`; `pgrust: admission stats`
  (`connqueue_queued`, `total_queued`, `served`, `timeouts`, `hangups`) is
  the authoritative source. `connection_queue_size=0` restores immediate
  53300 at the ceiling (`connection-scaling.md:317-363`).
- For admission-gate testing, set `max_active_queries` > 0 and run active
  clients as a **non-superuser** role; superusers/replication bypass D1.
  Waiters appear in `pg_stat_activity` as `Extension` / `MaxActiveQueries`
  (`admission.rs:88-90`) and counters via `pgrust: admission stats`. The gate
  is transaction-grain: a transaction holds its slot until transaction end
  (`admission.rs:1-78`; `connection-scaling.md:107-129`).

### Workload profiles

| Profile | Driver settings | Query/behavior | Notes |
|---|---|---|---|
| Idle floor | `--idle-conns N --active-conns 0` | pgbench custom script `SELECT 1; \sleep 5` | Idle connections stay open and mostly idle; default 60s passivation is not reached because the ~5s SELECT resets the timer, so this measures the warmed floor. For passivated floor use a shorter `idle_passivate_timeout` or a quiet-client lab harness. Requires pgbench. |
| Warmed idle | same, short hold (< `idle_passivate_timeout`) or sample during ramp/hold before 60s | same | Captures warmed per-connection memory (cache estate); compare with passivated. |
| Active read | `--active-conns N --active-query 'SELECT ...'` | pgbench `-f active.sql` (`SELECT 1;` default); read-only | Use a representative read query (e.g. catalog count or analytical SELECT on a prepared read-only fixture). No DDL/DML. |
| Mixed | `--idle-conns N --active-conns M` | idle + active clients | D4 gate: 2k/5k idle + 64 active; tps@64-active flat within 5% from 0 to 5k idle (`connection-scaling.md:372-376`). |
| Admission gate | mixed with server `max_active_queries=16`, non-superuser | active transactions > gate | Expect queueing, no starvation; p99 should improve or not regress vs ungated; zero errors/timeouts with sufficient timeout. |
| Connection queue burst | target > max_connections, `connection_queue_size>0`, `--allow-over-max-connections` | short burst/ramp | Zero errors if queue fits; timeout leg exercises 53300 after `connection_queue_timeout`. D6 e2e coverage is `scripts/release/connqueue-bypass-e2e.sh` per design doc. |
| Memory pressure / cancel (lab) | read-only large sort/hash join or test-only `pgrust.memory_watchdog_test_hog` in a disposable lab | read-only; no destructive DDL | Verify memory watchdog/cancel logs and `query_cancels_total`; not a normal production soak profile. |

No workload profile may run destructive DDL or modify data. The driver only
supports a single read-only `--active-query`; for a complex read-only pgbench
script, adapt the generated `scripts/active.sql` in a separate lab harness
(and keep the same read-only rule).

## 24–72h soak matrix

Run each row on a pinned host/config, archive the whole output directory, and
compare against the baseline row and C PostgreSQL 18 where applicable.

| ID | Connections (idle + active) | Duration | Workload | Primary purpose / gate |
|---|---|---|---|---|
| S0 | 0 + 0 (baseline; driver requires >0, so use a minimal 1-connection baseline or separate server baseline sample) | 1–24h | idle server | RSS floor, background cache/allocator drift, no-connection stability |
| S1 | 100 idle | 24h | idle hold | Warmed vs passivated MB/conn; small-scale regression gate |
| S2 | 1,000 idle | 24h | idle hold | Mid-scale MB/conn, thread/fd behavior, passivation floor |
| S3 | 5,000 idle | 24h | idle hold | **Linux only**; D4 5k idle leg; RSS/PSS floor, thread ceiling, admission queue not active |
| S4 | 100 idle + 16 active | 24h | read-only `SELECT` | Mixed workload baseline; p99 if available |
| S5 | 1,000 idle + 64 active | 24h | read-only `SELECT` | D4-like mixed scaling; admission gate optional |
| S6 | 5,000 idle + 64 active | **72h** | read-only `SELECT` | **G3 release gate**: stable memory/latency; D4 tps@64 flat within 5% from 0 to 5k idle; Linux only |
| S7 | 1,000 idle + 64 active, `max_active_queries=16`, non-superuser | 24h | read-only transactions | Admission gate fairness/no starvation; queue depth/time; no errors |
| S8 | burst over ceiling with `connection_queue_size` > 0 | 1–24h / burst | connect burst + active | D6 queueing, timeouts, hangups, reserved-slot bypass behavior |
| S9 | 1,000 idle + 64 active (C PostgreSQL 18 reference) | 24h | same read-only profile | C comparison on identical host/config; PSS-aware process sum |

Guidance:

- **S0**: the driver currently requires at least one connection; for a true
  0-connection server baseline, take a baseline RSS sample externally or run
  a 1-idle-connection row and treat the pre-load `baseline` row as the floor.
- **24h vs 72h**: 24h rows catch ramp/passivation issues and short-term
  drift; 72h is required for the G3 release gate and to distinguish slow RSS
  creep from noise. Repeat the release row at least twice on separate boots
  before declaring stability.
- **Sample interval**: 5–10s for ramp/short runs; 30–60s for 24–72h runs
  (a 72h run at 30s is ~8,640 rows; at 5s ~51,840 rows). Keep the interval
  fixed per row and record it.
- **Repetitions**: at least 2 runs per matrix row for regression claims;
  record run-to-run spread (peak/steady MB/conn and slope).
- **Pooler interaction**: pgrust's design rejects a built-in transaction
  pooler (`connection-scaling.md:64-70`). If an external pooler (e.g.
  pgbouncer) is in front, run a separate matrix with the pooler and compare
  session vs transaction pooling; the driver measures the server process
  only, so record pooler process memory separately. Admission-gate behavior
  is transaction-grain and matches transaction-pooling slot semantics
  (`connection-scaling.md:114-129`).

## What to record

Minimum per run (summary JSON + CSV already capture most):

- **RSS floor**: baseline RSS before load; warmed hold RSS; passivated RSS
  after `idle_passivate_timeout` (record the time and sample). On Linux also
  record **PSS** from `/proc/<pid>/smaps_rollup`; PSS is the fair metric when
  shared pages exist (and is required for meaningful C PostgreSQL multi-process
  comparison). On macOS PSS is unavailable; RSS only.
- **Per-connection memory**: `(steady hold RSS − baseline RSS) / 1024 /
  target_conns` (driver/analyzer `mb_per_conn`), plus `mb_per_conn_peak`.
  Report both warmed and passivated values; do not quote a single number
  without the phase and platform.
- **RSS slope**: linear slope over hold phase in MB/hour (and MB/day), with
  R² and number of points. Treat a positive slope with R² high and magnitude
  above the configured threshold as a failure; also inspect residuals/phase
  plot for step changes (passivation, compaction, cache warm-up) that a
  single linear fit can smear.
- **Query cancels**: `query_cancels_total` from `--server-log` (matches
  `canceling statement`); also inspect server log for memory-watchdog
  cancellations/out-of-memory messages (`pgrust.memory_cancel_threshold`
  behavior). Expect 0 cancels in normal read-only soak rows; nonzero is only
  expected in the memory-pressure lab profile.
- **Errors/timeouts**: `errors_total` (client workload errors), `timeouts_total`
  (D6 connection-queue timeouts), `connqueue_hangups`, `sampler_errors_total`,
  `server_errors_total`. Record exact SQLSTATE/text for any non-zero count.
  Zero client errors/timeouts is the normal soak requirement.
- **Admission counters**: `admission_active`, `admission_waiters`,
  `admission_total_waits`, `admission_total_wait_ms`, queue
  queued/total/served/timeouts/hangups; note that D6 queued connections are
  not in `pg_stat_activity` until they get a PGPROC.
- **Connections/threads**: achieved `conns_total`/`conns_idle`/`conns_active`
  from `pg_stat_activity`; server `threads` from proc sampling; process count
  (pgrust normally shows 2 with the crash supervisor parent + server child;
  C PostgreSQL sums postmaster + backends).
- **Disk**: filesystem used/available/percent for data dir and `du -sk` of
  data dir; a read-only soak should show no meaningful data-dir growth
  (WAL/checkpoint/temp effects should be explained).
- **p99 latency (if available)**: the driver does not compute latency. When
  needed, collect pgbench transaction logs (`pgbench -l --log-prefix ...`,
  optionally `--sampling-rate` to bound size) or an external latency
  collector, and record p50/p95/p99, tps, and failures per matrix row.
  For admission-gate rows, compare p99 gated vs ungated (D1 gate:
  `connection-scaling.md:144-147`); for D4, record tps at 64 active with 0 vs
  5k idle connections (must stay within 5%).
- **Environment**: host/kernel/CPU/RAM, client placement, pgrust build and
  `SELECT version()`, server GUC snapshot, ulimits, THP/overcommit/cgroup,
  exact command line, and any server log excerpts around anomalies.

## Acceptance criteria

### Per-run checks (automated by `soak_report.py`)

A run passes only if all of these pass:

1. `samples`: at least two valid RSS samples.
2. `sample_cadence`: `missed_intervals <= --max-missed-intervals` (default 0)
   computed on adjacent non-`post` samples from the expected interval
   (`--expected-sample-interval` or metadata `sample_interval_s`). Missing
   expected interval, fewer than two elapsed rows, non-monotonic elapsed time,
   or any gap above the allowed count fails closed; `summary.cadence` records
   `expected_interval_s`/`max_gap_s`/`missed_intervals`/`gap_count`/counts.
   Host/VM suspension or sampler stalls are gap-tainted/incomplete evidence,
   never a clean 24h/72h PASS; the explicit `--max-missed-intervals` override
   is for diagnostics only and must not be used to green a release claim.
3. `server_alive`: no sample shows the server process exited.
4. `per_connection_memory`: `mb_per_conn <= --max-mb-per-conn` (default
   `1.0` MB/conn, the G3 target). **Current known state**: the macOS campaign
   measured 3.46 warmed / 2.99 passivated fp MB/conn
   (`connection-scaling.md:15-39`), and the D4 Linux idle floor is ~6 MB/conn
   RSS (`connection-scaling.md:9-13`), so current pgrust runs are expected to
   **fail** this default gate until the floor work lands or the target is
   formally revised. Do not hide that by raising the threshold in a release
   report; record the threshold and exception explicitly.
5. `rss_slope`: `slope_mb_per_hour <= --max-slope-mb-per-hour` (default
   `1.0` MB/h). For the unresolved soak RSS-creep marker, tighten the release
   gate (e.g. `0.5` MB/h or near-zero within noise) once a baseline is
   established; record slope, R², and duration.
6. `errors`: final `errors_total <= --max-errors` (default 0). Any non-zero
   count must be triaged from logs; expected queue-timeout scenario rows may
   set `--max-timeouts`/`--max-errors` explicitly and document why.
7. `timeouts`: final `timeouts_total <= --max-timeouts` (default 0).
8. Supplementary (not currently gated, inspect manually): `server_errors_total`
   and `query_cancels_total` zero for normal rows; `sampler_errors_total` zero
   (or explained); disk growth bounded; achieved connections equal target;
   `conns_admission_waiting` and queue counters consistent with the scenario.

### Release / G3 exit criteria

From `GOALS.md:104-110` and `connection-scaling.md:100-105,365-376`:

- **72h soak stable** with documented memory/latency (matrix S6): server alive,
  zero unplanned client errors/timeouts/cancels, RSS slope within the agreed
  threshold, no monotonic RSS creep unexplained by workload, p99/tps
  documented.
- **5k connections on Linux validated**: 5k idle + 64 active, mechanisms and
  memory measured on the fleet; D4 gate **tps@64-active flat within 5% from
  0 to 5k idle connections**.
- **≤1 MB/connection target reached or revised target documented**:
  `GOALS.md:104-105` says "reach ≤1 MB per connection target (or document the
  revised target)"; the campaign's honest verdict is the bar is not hit yet
  (`connection-scaling.md:15-39`). Until then, report the measured warmed and
  passivated MB/conn by platform and the named floor causes.
- **Soak RSS creep resolved**: the unresolved marker from the D4/notes
  measurements must be reproduced by the harness and either fixed or bounded
  with evidence (slope/R² over 72h, phase-separated warm-up/passivation).
- **Admission gate + pooler interaction exercised**: D1 gate fairness/no
  starvation and D6 queue behavior, plus a pooler comparison if a pooler is in
  front; no permanent freezes; timeouts/53300 behavior matches documented
  semantics.
- **C PostgreSQL 18 comparison recorded** on identical hardware/config
  (PSS-aware, same client workload): pgrust vs C MB/conn, slope, latency,
  errors.

For beta/regression gating before the target is met, treat the matrix as a
**regression ratchet**: require no worse MB/conn/slope/error counts than the
previous accepted baseline on the same platform/config, with the known
target gaps listed explicitly. An automated gate must run the same command
and thresholds; a report that cannot be reproduced from the repo does not
count (`GOALS.md:21-25`).

## Linux host tuning checklist (5k connections)

Read-only notes; the driver never changes these. Inspect with `ulimit -n`,
`ulimit -u`, `sysctl`, `/proc/sys/...`, `/sys/kernel/mm/transparent_hugepage/enabled`.

### Client and server limits

- **File descriptors**: raise client shell `ulimit -n` to at least
  `target + 256` (65536 is ample for 5k client sockets). The **server**
  limit is separate for pgrust: one process has one fd table, and the fd
  budget reserves 5 setup fds per child session (`PER_SESSION_SETUP_FDS`)
  plus an equal cache share per session (48 `FD_MINFREE` + 10
  `NUM_RESERVED_FDS` to avoid the per-session warning) across
  `max_connections` plus auxiliary sessions. For `max_connections=6000`
  (~6078 sessions) that is ~384k fds to avoid pgrust's "open file limit
  leaves N descriptors per session" warning; 65536 failed startup in W45
  with `AcquireExternalFD, for epoll_create1, failed: Too many open files`
  and FATAL before any client connected. Use e.g. `ulimit -n 1048576` /
  `LimitNOFILE=1048576` for the server and check its startup log;
  1,048,576 booted with no fd warning in the W45 Linux runs.
  `connection-scaling.md:383-386` notes one pgrust process has one fd table
  and that 162 sessions already reserve 10,962 fds; the referenced
  `docs/file-descriptors.md` is not present in this checkout.
- **Threads/processes**: `ulimit -u` / systemd `LimitNPROC` >= `target + 256`;
  `kernel.threads-max` > target (pgrust uses one thread per connection;
  `carve-ratifications.md:130-164`, `connection-scaling.md:159-166`). Also
  `kernel.pid_max` high enough if the client uses psql worker processes
  (pgbench uses threads, not one process per connection).
- **Stacks**: server start with `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
  `-c max_stack_depth=60000` (`README.md:97-104,360-363`). Verify reserved
  vs committed thread stacks; Linux default stack rlimit affects reservations.
- **macOS**: per-process thread ceiling ~2,048 (`connection-scaling.md:54,89`);
  5k validation must run on Linux. The driver warns for >2,000 target on
  Darwin.

### Network

- `net.core.somaxconn` >= 4096 (8,192 for bursty 5k) and
  `net.ipv4.tcp_max_syn_backlog` >= 4096; `net.core.netdev_max_backlog`
  adequate for the NIC.
- `net.ipv4.ip_local_port_range` wide enough for the client connection count
  (e.g. `10000 65000` gives ~55k ports; a single host making 5k connections
  plus reconnect churn needs headroom). Use `net.ipv4.tcp_tw_reuse=1` for
  client-side churn if appropriate; keep server side sane.
- `fs.file-max` and `fs.nr_open` above target + overhead; check
  `cat /proc/sys/fs/file-max`.

### Memory / VM

- `vm.max_map_count` >= `target * 2` (each thread stack and mappings count).
- `vm.overcommit_memory`: `0` (heuristic) or `1` (always overcommit) rather
  than strict `2`, because thousands of thread stacks reserve virtual address
  space without committing pages; record the setting and `CommitLimit`.
- Transparent huge pages: prefer `madvise` or `never` for stable RSS/PSS
  measurements; `always` can inflate RSS/PSS and confuse per-connection
  comparisons. pgrust's `pgrust.buffer_pool_thp` default is `false`
  (`crates/backend/utils/misc/guc_tables/src/tables.rs:1887`); if enabled,
  record it.
- Low `vm.swappiness` (e.g. 1–10) and adequate RAM; avoid swap-induced RSS
  noise. In containers, record cgroup v2 `memory.max`/`memory.current`; the
  pgrust memory watchdog defaults to the cgroup limit when
  `pgrust.memory_watchdog_limit=0` (`tables.rs:2150`).

### Server configuration for 5k

- `max_connections` must exceed `target + superuser_reserved_connections +
  reserved_connections + 1 sampler` (default `max_connections=100`,
  `superuser_reserved_connections=3`, `reserved_connections=0`; raise is
  deferred until D4, `connection-scaling.md:55,388-389`). The driver fails
  fast if target+1 > `max_connections` (override only for intentional queue
  tests with `--allow-over-max-connections`).
- `io_method`: pgrust accepts `sync` and `worker` only; `io_uring` is
  deliberately unlisted (`carve-ratifications.md:166-195`;
  `crates/backend/storage/aio/aio_core/src/lib.rs:54-73,568-623`). Default is
  `sync` in pgrust, diverging from C 18's `worker` default
  (`tables.rs:2470-2473`); pin and record `io_method` for comparisons.
- `shared_buffers` default 16384 blocks (8kB blocks = 128MB;
  `tables.rs:1991`); size for host RAM and leave room for per-connection
  memory and page cache.
- `idle_passivate_timeout=60` default (`tables.rs:1983`) and
  `idle_passivate_stack=on` default (`tables.rs:1903`); keep defaults for
  standard matrix rows and record any change.
- `max_active_queries=0` default (gate off; `tables.rs:1974`) and
  `connection_queue_size=0` default (queue off; `tables.rs:1978`) unless the
  matrix row specifically exercises D1/D6.

## Known pgrust GUCs and defaults (from code)

Line references are to this checkout. Context abbreviations: POSTMASTER =
requires restart; SIGHUP = reload; USERSET = session/user; BACKEND = startup
packet/backend.

### Connections, admission, passivation, I/O

| GUC | Context | Default | Behavior / notes | Source |
|---|---|---|---|---|
| `max_connections` | POSTMASTER | `100` | Max concurrent connections; max `MAX_BACKENDS=262143`; default raise deferred until D4 | `crates/backend/utils/misc/guc_tables/src/tables.rs:1969`; `consts.rs:139`; `connection-scaling.md:55` |
| `superuser_reserved_connections` | POSTMASTER | `3` | Slots reserved for superusers; part of D6 bypass band | `tables.rs:1970` |
| `reserved_connections` | POSTMASTER | `0` | Slots reserved for `pg_use_reserved_connections` roles; part of band | `tables.rs:1971` |
| `max_active_queries` | SIGHUP | `0` (off) | D1 admission gate at **transaction grain**, FIFO; slot held to transaction end; superusers/replication exempt; waiters show as `Extension`/`MaxActiveQueries`; counters via `pgrust: admission stats` | `tables.rs:1974`; `crates/backend/tcop/postgres/src/admission.rs:1-95`; `simple_query.rs:436-450` |
| `connection_queue_size` | POSTMASTER | `0` (off) | D6 bounded FIFO for over-limit connections; 0 = immediate SQLSTATE 53300; waiters beyond bound fail immediately; adds headroom to pmchild pool at boot | `tables.rs:1978`; `crates/backend/storage/lmgr/lmgr_proc/src/connqueue.rs:1-90` |
| `connection_queue_timeout` | SIGHUP | `5000` ms | Max wait in D6 queue; 0 = wait forever; expiry raises 53300 | `tables.rs:1984`; `connqueue.rs:28-30` |
| `pgrust.admission_bypass` | BACKEND | `off` | Startup-packet claim to skip queue (verified after auth; only superuser/`pg_use_reserved_connections` gets reserved band); no effect when queue size 0 | `tables.rs:1904-1914` |
| `pgrust.admission_bypass_applications` | SIGHUP | interactive/admin tool prefixes (psql, pgcli, pgAdmin, ...; never pgbench/drivers/poolers) | Case-insensitive startup `application_name` prefix claim | `tables.rs:2376-2383`; `connection-scaling.md:351-358` |
| `idle_passivate_timeout` | SIGHUP | `60` s | After idle outside transaction, passivate caches (drop L1 relcache/catcache/generic plan bodies; return retained allocator memory); 0 disables | `tables.rs:1983`; `crates/backend/tcop/postgres/src/passivate.rs:1-63` |
| `idle_passivate_stack` | SIGHUP | `on` | Release dirty idle thread-stack pages below parked frame at passivation (Linux `MADV_DONTNEED`, macOS `MADV_FREE_REUSABLE`); no effect if timeout 0 | `tables.rs:1903`; `connection-scaling.md:27-30` |
| `catcache_size_limit` | SIGHUP | `2048` | Per-session catcache tuple cap (0=off); trims at idle point | `tables.rs:1988` |
| `relcache_size_limit` | SIGHUP | `512` | Per-session relcache entry cap (0=off); LRU eviction | `tables.rs:1989` |
| `shared_catalog_cache` | POSTMASTER | `on` | Shared L2 immutable catalog/relcache cores; off = private caches like stock PG | `tables.rs:1915` |
| `io_method` | POSTMASTER | `sync` | Options only `sync`, `worker`; `io_uring` unlisted; pgrust default `sync` vs C 18 `worker` | `tables.rs:2470-2473`; `carve-ratifications.md:166-195`; `crates/backend/storage/aio/aio_core/src/lib.rs:54-73,568-623` |
| `shared_buffers` | POSTMASTER | `16384` blocks (128 MB) | GUC unit blocks (8kB) | `tables.rs:1991` |
| `work_mem` | USERSET | `4096` kB | Per-operation sort/hash workspace | `tables.rs:2008` |
| `max_stack_depth` | SUSET | `100` kB | README startup uses `-c max_stack_depth=60000` with `ulimit -s 65520` and `RUST_MIN_STACK=33554432` | `tables.rs:2011`; `README.md:97-104,360-363` |

### Memory budget, watchdog, and cancel behavior

| GUC | Context | Default | Behavior / notes | Source |
|---|---|---|---|---|
| `pgrust.memory_watchdog` | SIGHUP | `on` | Postmaster memory sampler; logs ledgers/context dumps at thresholds; idles after one boot line with no limit/cgroup | `tables.rs:1881-1889` |
| `pgrust.memory_watchdog_dump` | SIGHUP | `on` | On breach, request memory-context dumps from live backends | `tables.rs:1916-1919` |
| `pgrust.memory_watchdog_interval` | SIGHUP | `1000` ms | Sampler cadence | `tables.rs:2143` |
| `pgrust.memory_watchdog_threshold` | SIGHUP | `80` % | Base warning tier; escalation T, T+(100−T)/2, T+3(100−T)/4 | `tables.rs:2144` |
| `pgrust.memory_watchdog_limit` | SIGHUP | `0` (MB) | 0 = use cgroup v2 `memory.max`; else physical memory (limit for thresholds) | `tables.rs:2150` |
| `pgrust.memory_target` | SIGHUP | `0` (MB) | 0 = derived from limit less OS reserve/page-cache floor, capped by governor bar; setting only lowers it | `tables.rs:2151` |
| `pgrust.memory_cancel_threshold` | SIGHUP | `90` % | Past this % of limit, cancel running statement holding most memory (≥32 MB) with out-of-memory error; 0=off | `tables.rs:2149` |
| `pgrust.memory_cancel_rule` | SIGHUP | `threshold` | `threshold` (default) or `projection`; threshold cancel remains backstop | `tables.rs:2418` |
| `pgrust.memory_governor_threshold` | SIGHUP | `0` % (off) | Allocation failure (53200) past % of limit; 0=off | `tables.rs:2147` |
| `pgrust.statement_mem_limit` | USERSET | `0` kB (off) | Per-statement memory-context cap across its threads; 0=off | `tables.rs:2148` |
| `pgrust.memory_release_threshold` | SIGHUP | `65536` kB | Freed bytes after statement peak above which memory is returned to OS before next command; 0=disables | `tables.rs:2156` |
| `pgrust.memory_ladder` | SIGHUP | `off` | `off`/`shadow`/`on` memory ladder decisions; `on` makes ladder decide cancels | `tables.rs:2419` |
| `pgrust.memory_broker` | SIGHUP | `advise` | `off`/`advise`/`on` one memory budget; `advise` computes/reports without applying | `tables.rs:2469` |
| `pgrust.memory_broker_actuators` | SIGHUP | `all` | Reclaimer/caches/work_pool/part_cache/shared_buffers when broker on | `tables.rs:2368` |
| `pgrust.memory_revoke` | SIGHUP | `off` | Ladder may ask statements to spill | `tables.rs:1890` |
| `pgrust.memory_ledger_v2` | SIGHUP | `off` | Rank cancels by owner-held bytes | `tables.rs:1891` |
| `pgrust.memory_page_cache_floor_mb` / `pgrust.memory_reserve_mb` | SIGHUP | `0` / `0` | 0 = derived OS reserve / page-cache floor in budget | `tables.rs:2153-2154` |
| `pgrust.condition_cache_size` | USERSET | `-1` (derived) | Columnar condition-cache budget; -1 = 1/64 machine RAM capped by Gravity grant pool | `tables.rs:2141` |
| `pgrust.buffer_pool_thp` | POSTMASTER | `off` | Linux-only request for THP on buffer-pool reservation; refuses start elsewhere | `tables.rs:1887` |
| `pgrust.memory_watchdog_test_hog` | SUSET | `0` MB | Test-only leak/plain-heap hog for watchdog tests; not for production soak | `tables.rs:2167` |

Observability helpers (not GUCs):

- `pgrust: admission stats` — read-only debug command returning one NOTICE
  with D1/D6 counters (`simple_query.rs:436-450,496`); parsed by the driver.
- `pgrust: memctx` — superuser-gated memory-census dump (`simple_query.rs:248-258,502`);
  not sampled by the driver.
- `scripts/memory-broker-views.sql` — optional SQL to create memory broker
  views over internal builtins; requires DDL, so the soak driver does not
  apply it. A separate superuser setup can create them for extra memory
  introspection.
- `pg_stat_activity` columns `state`, `wait_event_type`, `wait_event`,
  `application_name`, `backend_type`, `query` (`system_views.sql:878-904`).

## Comparing against C PostgreSQL 18

Run the same matrix row on C PostgreSQL 18 on identical hardware/config and
client placement. Pin the comparison:

1. **Same host/config**: same CPU/RAM/kernel/THP/ulimits, same client host
   (loopback vs network), same client binaries (PG18 `psql`/`pgbench`), same
   `max_connections`, `shared_buffers`, `work_mem`, `max_stack_depth`.
2. **Server encoding**: pgrust accepts only UTF8 server encoding
   (`carve-ratifications.md:362-391`); initialize C with
   `initdb --encoding=UTF8` and use the same database/schema/data fixture.
3. **`io_method`**: pin explicitly on both sides (e.g. `io_method=sync`) or
   record the divergence: pgrust defaults to `sync`, C 18 defaults to
   `worker` (`carve-ratifications.md:166-195`; `tables.rs:2470-2473`).
4. **Process model**: pgrust backends are threads in the server child process
   (`carve-ratifications.md:130-164`) plus a small crash-supervisor parent
   that forks the server child; C PostgreSQL is postmaster + per-backend
   processes. With `--server-pid` on C you measure only the postmaster, not
   the backends; on pgrust you measure only one of supervisor/child. Use
   `--pgrep-pattern` to match all server processes (verify
   `server_processes` > 1 in CSV), and prefer **PSS** on Linux: summing RSS
   across C processes double-counts shared buffers; PSS apportions shared
   pages. pgrust has no per-backend processes, but supervisor + child share
   pages too; on macOS RSS-only sums double-count them. Record
   `server_processes` and whether PSS was available.
5. **GUC parity**: C 18 has no `max_active_queries`, `connection_queue_size`,
   `idle_passivate_timeout`, `shared_catalog_cache`, `catcache_size_limit`,
   `relcache_size_limit`, or `pgrust.*` memory GUCs. `pgrust: admission stats`
   is unavailable on C; the analyzer notes empty admission columns and gates
   errors/timeouts from client logs. For pooler/admission comparison, run C
   with pgbouncer (separate process memory) and pgrust with D1/D6; do not
   compare gated pgrust against ungated C without stating it.
6. **Same matrix and thresholds**: run S1/S2/S5/S6 on both, same sample
   interval/hold/ramp, compare warmed/passivated MB/conn, RSS slope, p99/tps
   (if collected), errors/timeouts, and disk. Record C's baseline RSS floor
   too (shared_buffers + postmaster).
7. **Known baseline from campaign**: Phase 0 measured pgrust warmed 3.2–4.4
   vs C 8.6–14.1 MB/conn on macOS (`connection-scaling.md:41-44,80-98`);
   reconnect/connect ~1ms both; idle tps flat at 400 both. Treat those as
   historical macOS data points, not substitutes for a fresh Linux run.

## Gaps and unknowns

- **Target not met**: pgrust is ~3 MB/conn on macOS (3.46 warmed / 2.99
  passivated fp) vs ≤1 MB target; Linux D4 idle floor reported ~6 MB/conn RSS
  and an unresolved soak RSS-creep marker (`connection-scaling.md:9-39`;
  `GOALS.md:43-44`). This harness measures the gap; it does not close it.
- **5k Linux validation partly measured, long gate pending**: W45 local
  Linux aarch64 fast-profile short legs (1k idle 30s, 5k idle 75s, 5k idle +
  64 active 45s) are in [`soak-linux-results.md`](soak-linux-results.md):
  5k connections reached in ~3s with zero errors/timeouts and populated PSS,
  but warmed steady memory is 1.89–2.33 MB/conn (PSS 2.309 MB/conn at 5k idle,
  2.331 with 64 active), above the 1 MB target, and holds were short. D4
  fleet gates (24–72h soak,
  2k/5k idle + 64 active tps@64 flat within 5%, passivated floor, C
  PostgreSQL 18 comparison) remain pending (`connection-scaling.md:54,365-376`).
  The driver checks `max_connections`/ulimits and warns on macOS >2k, but it
  cannot validate kernel/thread/fd ceilings on the target host by itself.
- **Measurement notes missing**: `notes/connection-scaling-measurements.md`
  (and the `notes/` tree) is referenced by the design doc but absent in this
  checkout (`verification-gaps.md:45`); `docs/file-descriptors.md` referenced
  at `connection-scaling.md:383` is also absent. Historical numbers cited here
  are therefore documentation claims until reproduced by this harness.
- **Bounded CI lane added, 24–72h still requires a dedicated host**: W145
  wires `.github/workflows/soak-ci.yml` (bounded 10m disposable-container lane,
  weekly+manual, report-only threshold policy by default) and the offline
  soak self-tests run in nightly `script-dry-runs`; the 24–72h soak matrix and
  a provisioned/wake-locked Linux soak host remain separate required evidence
  (`GOALS.md` G3/G8). A bounded CI lane or a report-only threshold pass does
  not count as the 24–72h stability gate.
- **No server lifecycle**: driver assumes an already-running server and does
  not restart, initialize, or configure it. `pgrust` has no native `pg_ctl`
  (`GOALS.md:41-43`); use the documented foreground start or an external
  supervisor.
- **pgbench availability**: pgrust release tarballs carry `postgres`,
  `initdb`, and `psql` (`README.md:57-59`); `pgbench` comes from PG18 client
  tools. Idle connections require `pgbench`; active fallback to `psql \watch`
  is best effort and may show fewer active samples than pgbench.
- **PSS on macOS**: unavailable; macOS numbers are RSS only and cannot be
  compared one-to-one with Linux PSS. `ps -M` thread counts may be permission
  sensitive for other users' processes.
- **Optional stats**: `pgrust: admission stats` is an internal debug command
  whose NOTICE text is not a stable public API; the driver parses it
  defensively and marks unavailable on C PostgreSQL. D6 queue waiters have no
  PGPROC and therefore do not appear in `pg_stat_activity`; only the stats
  counters show them. `pg_stat_activity` counts require the view/permission
  and exclude the sampler connection via `pid <> pg_backend_pid()`.
- **Admission gate exemptions**: superusers and replication connections are
  exempt from `max_active_queries`; run D1 gate rows as a non-superuser role.
  With a full connection queue, a non-superuser sampler using psql's default
  application name may be refused; use a superuser for queue-only sampling or
  accept `sampler_errors_total` on overload rows and document it.
- **Server log tailing**: `--server-log` counts only new lines from its
  start-of-run offset, matches fixed regexes, and does not handle log rotation
  beyond offset reset on shrink. Query cancels/memory watchdog messages are
  only visible if the server logs them; configure `log_min_messages`/logging
  appropriately in the soak config.
- **p99 latency not computed**: driver collects errors/timeouts and memory
  only. Use pgbench `-l` (with `--sampling-rate`) or an external collector and
  attach p50/p95/p99/tps to the report manually.
- **Memory broker views/census**: driver does not create
  `scripts/memory-broker-views.sql` objects (would require DDL) and does not
  call superuser-gated `pgrust: memctx`; per-account/owner memory breakdown
  needs a separate setup/run.
- **Sampling limitations**: linear slope is sensitive to phase changes
  (passivation, cache warm-up, compaction); inspect the CSV/plots and use
  phase-separated analysis. With one ramp step (`--ramp-steps 1`), the first
  `hold` sample is taken immediately after spawning clients and can be
  partially loaded, so the full-hold slope includes the connection/load step;
  short holds exaggerate this (long holds amortize it, or analyze loaded
  steady-state samples separately). RSS includes allocator-retained pages and
  OS page cache for the process; PSS only exists on Linux. `mb_per_conn` uses
  the configured target connection count; verify achieved connections in CSV.
- **Passivation not covered by default idle rows**: the generated idle
  script queries every ~5s, resetting `idle_passivate_timeout` (default 60s);
  use a shorter timeout or quiet-client lab harness as described in
  [Phases, warm-up, and passivation](#phases-warm-up-and-passivation).
- **C comparison caveats**: process-sum RSS double-counts shared memory;
  `io_method` defaults differ; pgrust-only admission/memory GUCs have no C
  equivalents; C lacks pgrust's D1/D6 features. Document all differences with
  the comparison.
- **`max_connections` default remains 100**: raising it is deferred until D4
  (`connection-scaling.md:55,388-389`); 1k/5k runs require explicit server
  configuration, which the driver checks but never changes.
- **`io_method`**: only `sync` and `worker`; `io_uring` is unlisted pending its
  lane (`carve-ratifications.md:166-195`). Soak results are for the chosen
  method; record it.

## W139 final collect (2026-12-23)

Final `--collect` (old worktree analyzer) rc=0: rows=2089, duration 86465s, 0.9834 MB/conn, slope +0.0697 MB/h, 0 errors. This run is **gap-tainted**, not a clean PASS: host Clamshell Sleep 02:39:34Z-06:22:43Z gave `max_gap_s=13349 missed_intervals=799 gaps=4`; the W171 cadence-gated analyzer on a read-only copy exits 1 with `[FAIL] sample_cadence`. Thresholds unchanged; clean rerun requires wake-safe host + W169 host wake guard. Evidence under `w139-soak/collect-final-2026-12-23.txt`, `collect-gated-copy-2026-12-23.txt`, `status-final-2026-12-23.txt`.
