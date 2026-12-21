# Live connection/memory soak validation results (macOS arm64, dev build)

Status: W27 short-run validation (2026-12-22). This records an actual live run
of `scripts/soak/connection_soak.sh` and `scripts/soak/soak_report.py` against
a disposable pgrust server. It is a **short validation of the harness and a
baseline sample**, not a 24–72h soak, not a 5k-connection Linux run, and not
a release/full-feature performance measurement. The automated checks
**FAIL** on the per-connection memory and RSS-slope thresholds, as expected
for a short run on this build; see the honest results below.

## Environment and build

- Host: Apple M5 Max (`Mac17,6`), 18 CPUs, 48 GiB RAM, macOS 27.2.1
  (`Darwin 27.2.0 arm64`), date 2026-12-22 (local CST; CSV timestamps are UTC
  on 2026-12-21).
- Server build: pgrust `0.4-beta` (`PostgreSQL 18.6 (pgrust 0.4-beta, build
  bd3510b) on aarch64-apple-darwin, 64-bit`), **dev profile**, read-only
  prebuilt binary directory
  `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug`.
  - `postgres`, `initdb`, `psql` all from that directory;
    `share/` staged beside the binaries.
- Clients: official Homebrew PostgreSQL 18.7 tools via
  `--pg-bin /Users/nx3/hb/bin` (`psql 18.7`, `pgbench 18.7`), Python 3.9.6
  (`/usr/bin/python3`), bash 3.2.57, ShellCheck 0.12.0.
- Server runtime: `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
  `-c io_method=sync -c max_stack_depth=60000`, `shared_buffers=16MB`,
  `max_connections=500`, `listen_addresses=127.0.0.1`, trust auth from
  `initdb -A trust`, private Unix socket directory under the disposable temp
  dir, dynamic non-default TCP port `62625`.
- Note: this pgrust build runs a **crash-supervisor parent process plus a
  server child process** (both named `postgres`, same command line), not one
  process. `--server-pid` samples one PID only; the full-tree runs use
  `--pgrep-pattern "postgres -D /tmp/pgrust-w27-live/data"` and report
  `server_processes=2`, `server_pids=<supervisor>;<child>`.

### Disposable cluster setup (exact commands)

```bash
BASE=/tmp/pgrust-w27-live
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
# PORT was 62625 for this run.

BIN=/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug
export PGRUST_PGSHAREDIR="$BIN/share"
export PGRUST_TZDIR="$BIN/share/timezone"

"$BIN/initdb" -D "$BASE/data" --no-locale --encoding UTF8 -U postgres -A trust

(
  ulimit -s 65520
  export RUST_MIN_STACK=33554432
  exec "$BIN/postgres" -D "$BASE/data" \
    -c port="$PORT" \
    -c listen_addresses=127.0.0.1 \
    -c unix_socket_directories="$BASE" \
    -c shared_buffers=16MB \
    -c max_connections=500 \
    -c io_method=sync \
    -c max_stack_depth=60000 \
    -c log_connections=off -c log_disconnections=off \
    > "$BASE/server.log" 2>&1
) &
echo $! > "$BASE/pid"
/Users/nx3/hb/bin/pg_isready -h 127.0.0.1 -p "$PORT"
```

No user tables were created; the active profile used `SELECT 1;`.

### Soak commands

All runs used `ulimit -n 4096` and a fresh server start per leg, with a fresh
output directory and the server log tail enabled:

```bash
cd /Users/nx3/ws_outrepo/pgrust-wt/w27-live-soak
ulimit -n 4096

# 100 idle, full process tree (supervisor + server child)
bash scripts/soak/connection_soak.sh \
  --host 127.0.0.1 --port "$PORT" --user postgres --db postgres \
  --idle-conns 100 --hold-seconds 20 --sample-interval 2 \
  --pgrep-pattern "postgres -D $BASE/data" --data-dir "$BASE/data" \
  --server-log "$BASE/server.log" \
  --pg-bin /Users/nx3/hb/bin \
  --output-dir "$BASE/soak-100-fixed2"

# 300 idle, full process tree
bash scripts/soak/connection_soak.sh \
  --host 127.0.0.1 --port "$PORT" --user postgres --db postgres \
  --idle-conns 300 --hold-seconds 20 --sample-interval 2 --jobs 8 \
  --pgrep-pattern "postgres -D $BASE/data" --data-dir "$BASE/data" \
  --server-log "$BASE/server.log" \
  --pg-bin /Users/nx3/hb/bin \
  --output-dir "$BASE/soak-300"

# 100 idle + 16 active (read-only SELECT 1), full process tree
bash scripts/soak/connection_soak.sh \
  --host 127.0.0.1 --port "$PORT" --user postgres --db postgres \
  --idle-conns 100 --active-conns 16 --active-query 'SELECT 1;' \
  --hold-seconds 20 --sample-interval 2 \
  --pgrep-pattern "postgres -D $BASE/data" --data-dir "$BASE/data" \
  --server-log "$BASE/server.log" \
  --pg-bin /Users/nx3/hb/bin \
  --output-dir "$BASE/soak-mixed-fixed"

# Standalone analyzer validation on the 100-idle CSV (exit 1 = threshold fail)
python3 scripts/soak/soak_report.py \
  --csv "$BASE/soak-100-fixed2/samples.csv" \
  --summary-json "$BASE/soak-100-fixed2/standalone-summary.json" \
  --target-conns 100 --max-mb-per-conn 1.0 --max-slope-mb-per-hour 1.0
```

An earlier clean 100-idle run used `--server-pid 93353` (the server child
only, excluding the supervisor) and is listed separately to show the process
split.

## Results (actual observed values)

All runs: server remained alive (`server_alive=1` at every sample),
`activity_ok=1`, `admission_stats_ok=1`, achieved connections reached the
target, first `idle_passivate_timeout` (60s) was not reached, shell/Python
driver exit code **1** (threshold FAIL).

| Run | Target (idle+active) | Baseline RSS | Peak RSS | Hold-median RSS | End RSS | MB/conn (steady / peak) | Full-hold slope MB/h (R², points) | Client errors / failed tx | Timeouts / server errors / cancels |
|---|---|---|---|---|---|---|---|---|---|
| 100 idle, server child PID only (`--server-pid`) | 100 | 187.828 MB | 372.281 MB | 369.953 MB | 348.109 MB | 1.821 / 1.845 | 13507.4 (0.208, 11) | 0 / 0 | 0 / n/a / n/a |
| 100 idle, full tree | 100 | 273.188 MB | 465.219 MB | 463.828 MB | 439.406 MB | 1.906 / 1.920 | 11460.7 (0.286, 11) | 0 / 0 (400 tx) | 0 / 0 / 0 |
| 300 idle, full tree | 300 | 273.469 MB | 821.406 MB | 817.156 MB | 743.062 MB | 1.812 / 1.827 | 41112.1 (0.268, 11) | 0 / 0 (1200 tx) | 0 / 0 / 0 |
| 100 idle + 16 active, full tree | 116 | 273.188 MB | 494.938 MB | 491.266 MB | 466.188 MB | 1.880 / 1.912 | 8486.3 (0.185, 11) | 0 / 0 | 0 / 0 / 0 |

Additional observations:

- **Threads** (`ps -M` summed across both processes): baseline 47 (supervisor
  + server child), 100 idle hold 147, 300 idle hold 347, mixed 116 hold 163.
  This matches one thread per connection plus baseline workers.
- **Achieved connections**: `conns_total=100`/`300`/`116`,
  `conns_idle` ≈ target during hold; mixed active samples showed 0–6 of 16
  active at a given instant (pgbench simple queries are sub-millisecond and
  samples catch them between statements), `conns_active=0`/`conns_idle=116`
  at other instants. No idle-in-transaction sessions, no admission waiters.
- **Client workload summaries** (after the `stop_children` fix let pgbench
  flush): 100 idle = 400 tx, 0 failed, latency average ~5010 ms, tps ~19.96;
  300 idle = 1200 tx, 0 failed, initial connection ~233 ms, tps ~59.82;
  mixed active 16 = 2,151,945 tx, 0 failed, latency average 0.149 ms, tps
  ~107,631; mixed idle 100 = 400 tx, 0 failed, tps ~19.96.
- **RSS slope nuance**: the analyzer's full-hold slope above is dominated by
  the connection-establishment step inside the `hold` phase. The observed
  load jump (100 idle: ~195 MB from baseline to steady) is not a per-hour
  leak rate; with a 20s hold the linear fit over 11 samples is dominated by
  the first ~2s ramp and has low R². Restricting to the loaded steady tail
  (`elapsed_s >= 2`) still gives positive RSS growth far above the 1 MB/h
  gate on these short runs: 100 idle ~1013 MB/h (R² 0.80,
  +6.30 MB over 18s), 300 idle ~1871 MB/h (R² 0.95, +10.58 MB over 18s),
  mixed ~1547 MB/h (R² 0.94, +7.77 MB over 16s). This is a short-run
  observation (allocator/page warming or a real creep cannot be separated
  in 20s); it is reported honestly as a slope check FAIL, not dismissed.
- **Per-connection memory**: full-tree warm delta is ~1.81–1.91 MB/conn on
  this debug build/macOS host, above the 1.0 MB/conn gate → FAIL. The
  child-only run reports 1.82 MB/conn because it excludes the supervisor's
  ~85 MB baseline RSS (shared pages included by sum, no PSS on macOS).
- **Disk/retention**: output `samples.csv`, `summary.json`, `run-meta.json`,
  `logs/`, `scripts/` written; no changes to server config or data were
  made by the driver. Data dir existed before/after; server log showed only
  expected startup lines plus client `Connection reset by peer` LOG lines
  from forcibly closed clients after the run (not counted as server errors
  by the analyzer regex).

## Harness issues found and fixed in this worktree

1. **`stop_children` killed pgbench before its summary/error log flushed**
   (observed on clean runs: `logs/client-pgbench-*.log` contained only the
   version banner, so a failed-run summary could be lost). Fixed in
   `scripts/soak/connection_soak.sh`: at normal completion, wait up to 3
   seconds for child clients to exit naturally before TERM/KILL; signal
   traps set `CHILD_FAST_STOP=1` so Ctrl-C/TERM still stops immediately.
   Re-test produced complete pgbench summaries with 0 failed transactions.
2. **Documentation stated pgrust is one process and pgrust `--server-pid`
   is the server PID**. This build's crash supervisor forks a server child:
   sampling only one PID under-reports footprint/threads; full-tree runs
   need `--pgrep-pattern` matching the dedicated data dir (or omitting
   discovery to sum all matching postgres processes). Updated the usage
   help and `docs/production/soak-and-connection-testing.md`.
3. **Idle passivation documentation mismatch**: the idle profile's generated
   `idle.sql` is `SELECT 1;` + `\sleep 5`, so each idle client resets the
   one-shot `idle_passivate_timeout` (default 60s) every ~5s. Standard idle
   rows therefore measure the warmed floor, not the passivated floor.
   Updated `docs/production/soak-and-connection-testing.md`; to measure
   passivation use a server with a shorter `idle_passivate_timeout` than the
   inter-query interval or a separate quiet-client lab harness. An attempted
   switch to sleep-only `idle.sql` was reverted after pgbench 18.7 with 100
   clients unexpectedly took ~929s for a 20s run with `\sleep 5` only.
4. **Short-hold slope contamination**: with one ramp step, the first hold
   sample is taken immediately after spawning clients (partially loaded),
   so the full-hold OLS slope includes the load step. This is an analyzer
   methodology limitation for short runs (documented in the soak doc); long
   holds amortize it, and the live report includes tail-only slope numbers.

## Validation performed

- `bash -n scripts/soak/connection_soak.sh` — PASS.
- `shellcheck scripts/soak/connection_soak.sh` (ShellCheck 0.12.0) — PASS
  (no diagnostics; exit 0).
- `python3 -m py_compile scripts/soak/soak_report.py` — PASS.
- `python3 scripts/soak/soak_report.py --self-test` — PASS (`self-test OK:
  6 cases passed`).
- `scripts/soak/connection_soak.sh --dry-run ...` — PASS (plan output, no
  server connection).
- Standalone `soak_report.py --csv ...` on the 100-idle fixed run — ran,
  produced valid `standalone-summary.json`, exit 1 (same threshold FAIL as
  in-run summary).
- Live runs above against the disposable pgrust cluster; all child processes
  stopped, server terminated with SIGTERM, temp dir cleaned up.

## Limitations and recommended next steps

- **Not a production soak**: holds were 20s, not 24–72h; no passivation
  window was reached; no admission-gate/connection-queue/overload leg,
  no restart/crash-recovery, no C PostgreSQL 18 comparison on identical
  hardware, and no p99 collector (pgbench logs not enabled with `-l`).
- **Not 5k Linux**: macOS thread ceiling (~2048/process) and short hold
  cannot validate D4. Run the matrix (with Linux tuning from the soak doc)
  on a dedicated Linux host, using full-tree discovery (`--pgrep-pattern`)
  and PSS.
- **Debug build overhead**: these binaries are dev-profile debug builds
  (`bd3510b`), with debug allocator/stack overhead; numbers are not
  comparable to release/Linux per-connection figures or the historical
  campaign numbers.
- **macOS RSS only**: no PSS (`smaps_rollup` absent), so summing supervisor +
  child counts shared pages twice; child-only vs full-tree numbers differ by
  the supervisor's memory. Use Linux PSS for comparisons to C PostgreSQL.
- **Next**: (a) add a long Linux hold (24h/72h) with full-tree process
  discovery and PSS; (b) measure warmed vs passivated floors explicitly
  (short `idle_passivate_timeout` or quiet-client harness); (c) inspect
  tail RSS growth over a longer run to distinguish allocator transients from
  real creep; (d) consider phase-aware slope (exclude the ramp transition or
  compute slope only on loaded hold samples) in `soak_report.py` with
  unit-test updates; (e) wire the harness into nightly CI only after a
  provisioned Linux soak host exists.
