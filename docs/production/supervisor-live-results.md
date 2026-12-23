# Supervisor/systemd live crash-restart drill results (W43)

Status: W43 deliverable (2026-12-22). Live Linux **aarch64** container run of
`deploy/supervisor/pgrust-supervisor.sh` against the fast-profile pgrust binary
from W42 (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/`), plus
static `systemd-analyze verify` of `deploy/systemd/pgrust.service`.

This is local Docker evidence on one arm64 host, not a systemd boot test and not
a production certification. pgrust remains `v0.4-beta` and is not recommended
for production use. No Rust source was changed. No supervisor or systemd script
bug was found; `deploy/supervisor/pgrust-supervisor.sh` and `deploy/systemd/*`
were **not** modified.

## Environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T05:01Z–05:16Z |
| Docker host | macOS 27.2.1 arm64, Docker 29.8.2 |
| Container | `postgres:18` image (Debian GNU/Linux 13 trixie, glibc 2.41), arm64, non-root user `postgres` (uid 999) |
| Container kernel | `Linux 4132489a9aac 7.2.12-orbstack-00394-gbecdd6130068 #1 SMP PREEMPT ... aarch64 GNU/Linux` |
| pgrust binary | `/art/postgres` (mounted read-only from the W42 fast-profile artifact directory), `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, SHA-256 `0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038` |
| pgrust `initdb` / `psql` | `/art/initdb` `initdb (pgrust) 18.6`; `/art/psql` `psql (PostgreSQL) 18.6 (pgrust)` |
| pgrust share tree | `/art/share` (`PGRUST_PGSHAREDIR=/art/share`, `PGRUST_TZDIR=/art/share/timezone`) |
| Official PG18 tools | `postgres` / `psql` 18.7 (Debian 18.7-1.pgdg13+5), used only as a client/oracle |
| systemd tooling | `systemd-analyze` 257 (257.13-1~deb13u1) already present in the container |
| Repository base | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w43-ops-crash-pitr`, branch `swarm/w43-ops-crash-pitr`, base `d854ef69ff` |
| Runtime baseline | `ulimit -s 65520` (supervisor raises it from container default 8192), `RUST_MIN_STACK=33554432`, `-c io_method=sync -c max_stack_depth=60000`, `-c shared_buffers=16MB`, private `/tmp/w43-sup` paths and TCP port 55451 |

The pgrust fast-profile binaries were built in `rust:1.96-bookworm` (glibc 2.36;
see `docs/production/linux-build-live-results.md`) and ran unchanged in the
newer Debian 13/glibc 2.41 `postgres:18` container.

## Exact commands

Container and cluster setup (run from the host; repo and artifacts mounted
read-only, all state under `/tmp` inside the container):

```bash
docker run -d --name w43-ops --user postgres:postgres -e HOME=/tmp \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile:/art:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w43-ops-crash-pitr:/repo:ro \
  -w /tmp postgres:18 sleep infinity

docker exec w43-ops bash -c '
  mkdir -p /tmp/w43-sup
  ulimit -s 65520
  PGRUST_PGSHAREDIR=/art/share PGRUST_TZDIR=/art/share/timezone \
    /art/initdb -D /tmp/w43-sup/data --no-locale --encoding UTF8 -U postgres -A trust
'
```

Supervisor `--check` (exact output captured):

```bash
docker exec w43-ops bash -c '
  export PGRUST_BIN=/art/postgres PGDATA=/tmp/w43-sup/data \
    PGRUST_SOCKET_DIR=/tmp/w43-sup/socket PGRUST_LOG_DIR=/tmp/w43-sup/logs \
    PGRUST_ARTIFACT_DIR=/tmp/w43-sup/crash PGRUST_PID_FILE=/tmp/w43-sup/supervisor.pid \
    PGRUST_PGSHAREDIR=/art/share PGRUST_TZDIR=/art/share/timezone
  bash /repo/deploy/supervisor/pgrust-supervisor.sh --check \
    --restart-base-delay 1 --restart-max-delay 4 --max-restarts 2 \
    --restart-window 300 --stable-uptime 60 \
    -- -c listen_addresses=127.0.0.1 -c port=55451 -c shared_buffers=16MB
'
```

```text
pgrust-supervisor resolved configuration:
  binary=/art/postgres
  data_dir=/tmp/w43-sup/data
  socket_dir=/tmp/w43-sup/socket
  log_dir=/tmp/w43-sup/logs
  artifact_dir=/tmp/w43-sup/crash
  pid_file=/tmp/w43-sup/supervisor.pid
  pgrust_pgsharedir=/art/share
  rust_min_stack=33554432
  stack_limit_kb=65520
  io_method=sync
  max_stack_depth=60000
  restart_base_delay=1
  restart_max_delay=4
  max_restarts=2
  restart_window=300
  stable_uptime=60
  stop_timeout=90
  core_ulimit=0
  pgrust_core_ulimit_override=
  command=/art/postgres -D /tmp/w43-sup/data -c io_method=sync -c max_stack_depth=60000 -c unix_socket_directories=/tmp/w43-sup/socket -c listen_addresses=127.0.0.1 -c port=55451 -c shared_buffers=16MB
check: OK
```

Normal supervised invocation (environment as above):

```bash
bash /repo/deploy/supervisor/pgrust-supervisor.sh \
  --restart-base-delay 1 --restart-max-delay 4 --max-restarts 2 \
  --restart-window 300 --stable-uptime 60 \
  -- -c listen_addresses=127.0.0.1 -c port=55451 -c shared_buffers=16MB
```

A temporary in-container orchestrator (outside the repository, removed with the
container) started the supervisor per scenario, waited for readiness with
official PG18 `psql` over the private socket, sent signals, recorded `wait`
exit codes, inspected `/proc/<pid>/limits` and `/proc/<pid>/environ`, and checked
logs/artifacts/PID-file/process cleanup. Because the orchestrator launched the
supervisor as a background job of a non-interactive shell, it used
`env --default-signal=INT --default-signal=QUIT ... bash ...` so SIGINT was not
inherited as ignored; this is a test-harness detail, not a supervisor change.

Static unit validation:

```bash
docker exec w43-ops systemd-analyze verify --man=no /repo/deploy/systemd/pgrust.service
# exit 0, no output
```

## Live drill results

All scenarios used the same disposable cluster (recreated/preserved as noted)
and port 55451. Every scenario ended with no supervisor or pgrust processes and
no leftover PID file.

| Scenario | Result | Evidence |
|---|---|---|
| A. `--check` valid configuration | **PASS** | `check: OK`, exit 0; resolved command carries `-D`, `io_method=sync`, `max_stack_depth=60000`, `unix_socket_directories`, and extra args; `PGRUST_PGSHAREDIR` and restart policy reported. |
| B. Server start + runtime baseline | **PASS** | Server ready over unix socket: `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit|sync|60000kB|16MB`. Top-level supervised child `/proc/<pid>/limits`: `Max stack size 67092480 67092480 bytes` (65520 KiB soft/hard). Child environment: `RUST_MIN_STACK=33554432`, `PGDATA=/tmp/w43-sup/data`, `PGRUST_PGSHAREDIR=/art/share`, `PGRUST_TZDIR=/art/share/timezone`. |
| C. Graceful SIGTERM | **PASS** | `wait_rc=0`, `pidfile_exists=no`, `crash_dir_count=0`, `procs_left=0`. Log: `received SIGTERM; beginning graceful shutdown` -> `forwarded SIGTERM to child pid 2939` -> `child run #1 pid=2939 exited status=0` -> `graceful shutdown complete (signal SIGTERM, child status 0); not restarting`. |
| D. Graceful SIGINT | **PASS** | `wait_rc=0`, `pidfile_exists=no`, `crash_dir_count=0`, `procs_left=0` (no second server run started). |
| E. `kill -9` on server process tree -> crash artifact + restart + data recovery | **PASS** | Committed row seeded before kill; killed pgrust top-level crash supervisor and server generation (`top=3259 generation=3261`). Supervisor logged `exited status=137`, wrote one `crash-*.json` and one `crashes.jsonl` line, waited 1s, started run #2 (`pid=3416`), readiness returned 0, and recovered `1:committed-before-kill9`. Clean stop after restart: `rc=0`, PID file removed. |
| F. Crash-loop backoff and budget exhaustion (`--restart-base-delay 1 --restart-max-delay 2 --max-restarts 3 --restart-window 300 --stable-uptime 60`) | **PASS** | Four `kill -9` process-tree events. Recorded restart delays were `1`, `2`, `2` seconds (exponential capped at max 2); run #4 crash recorded `will_restart:false`, `restart_reason:"max_restarts_exceeded"`, `restarts_in_window:3`, `max_restarts:3`. Supervisor exited `1`, wrote 4 crash JSON files and 4 JSONL lines, and removed its PID file. |
| G. Clean stop during restart backoff (`--restart-base-delay 5 --restart-max-delay 5 --max-restarts 5`) | **PASS** | After `kill -9` and seeing `restarting in 5s`, SIGTERM to supervisor exited `wait_rc=0`, removed PID file, left `run_log_count=1` (no restart), `server_procs_left=0`. Log: `shutdown requested during restart backoff; exiting cleanly`. |
| H. `--check` invalid configuration (`RUST_MIN_STACK=1024`) | **PASS** | Exit 2; output ended `check: FAILED (1 error(s))`; child was never started. |
| I. `systemd-analyze verify` | **PASS (static only)** | `systemd-analyze verify --man=no /repo/deploy/systemd/pgrust.service` exited 0 with no diagnostics. This is static parsing only, not a systemd boot. |

### Key excerpts

`kill -9` crash record (`/tmp/w43-sup/crash/crash-20261222T050713Z-run1.json`,
first restart):

```json
{
  "timestamp_utc": "2026-12-22T05:07:13Z",
  "supervisor_pid": 3207,
  "child_pid": 3259,
  "run_number": 1,
  "exit_code": 137,
  "signal_number": 9,
  "signal_name": "SIGKILL",
  "uptime_seconds": 1,
  "last_log_path": "/tmp/w43-sup/logs/pgrust-20261222T050712Z-run1.log",
  "core_ulimit": "0",
  "core_pattern": "core",
  "core_pattern_type": "file",
  "core_candidates": "",
  "will_restart": true,
  "restart_delay_seconds": 1,
  "restarts_in_window": 1,
  "max_restarts": 2,
  "restart_window_seconds": 300,
  "restart_reason": "crash_restart"
}
```

Matching `crashes.jsonl` line:

```json
{"timestamp_utc":"2026-12-22T05:07:13Z","timestamp_epoch":1797916033,"hostname":"4132489a9aac","supervisor_pid":3207,"child_pid":3259,"run_number":1,"exit_code":137,"signal_number":9,"signal_name":"SIGKILL","uptime_seconds":1,"last_log_path":"/tmp/w43-sup/logs/pgrust-20261222T050712Z-run1.log","core_pattern_type":"file","core_candidates":"","will_restart":true,"restart_delay_seconds":1,"restarts_in_window":1,"max_restarts":2,"restart_window_seconds":300,"restart_reason":"crash_restart"}
```

Supervisor log around restart:

```text
2026-12-22T05:07:13Z [pgrust-supervisor] crash: child pid 3259 run #1 exit_code=137 signal=SIGKILL uptime=1s will_restart=true reason=crash_restart artifact=/tmp/w43-sup/crash/crash-20261222T050713Z-run1.json
2026-12-22T05:07:13Z [pgrust-supervisor] restarting in 1s (restart 1/2 within 300s window)
2026-12-22T05:07:14Z [pgrust-supervisor] started child run #2 pid=3416 log=/tmp/w43-sup/logs/pgrust-20261222T050714Z-run2.log
```

Restarted pgrust server log (tail) showed crash recovery, then serving the
committed row:

```text
2026-12-22 05:07:14.494 UTC [1002] LOG:  redo starts at 0/1766C00
2026-12-22 05:07:14.494 UTC [1002] LOG:  invalid record length at 0/179E618: expected at least 24, got 0
2026-12-22 05:07:14.495 UTC [1002] LOG:  redo done at 0/179E0C0 system usage: CPU: user: 0.00 s, system: 0.00 s, elapsed: 0.00 s
2026-12-22 05:07:14.496 UTC [1000] LOG:  checkpoint starting: end-of-recovery immediate wait
...
2026-12-22 05:07:14.573 UTC [3418] LOG:  database system is ready to accept connections
```

Crash-loop backoff/exhaustion (`crashes.jsonl` decisions):

```text
run #1: exit_code=137 signal=SIGKILL will_restart=true  restart_delay_seconds=1 restarts_in_window=1 max_restarts=3 reason=crash_restart
run #2: exit_code=137 signal=SIGKILL will_restart=true  restart_delay_seconds=2 restarts_in_window=2 max_restarts=3 reason=crash_restart
run #3: exit_code=137 signal=SIGKILL will_restart=true  restart_delay_seconds=2 restarts_in_window=3 max_restarts=3 reason=crash_restart
run #4: exit_code=137 signal=SIGKILL will_restart=false restart_delay_seconds=0 restarts_in_window=3 max_restarts=3 reason=max_restarts_exceeded
```

Diagnostic: `RUST_MIN_STACK=1024` rejected by `--check` with exit 2 and one
configuration error; `bash -n` and ShellCheck 0.12.0 pass on
`deploy/supervisor/pgrust-supervisor.sh` with no findings.

### Additional observation: top-level pgrust process killed alone

In a separate disposable run, `kill -9` was sent only to the top-level pgrust
process (`pid 5306`, child of the external supervisor) and **not** to its
server-generation child (`pid 5308`). The external supervisor still observed
`exit_code=137 signal=SIGKILL`, wrote a crash JSON, restarted run #2
(`pid 5446` / generation `5448`), and run #2 logged
`database system is ready to accept connections` and served
`SELECT pg_backend_pid(), count(*) FROM w43_crash_probe` (`1` row). No orphan
listener/bind conflict occurred in this single trial. This does not prove child
cleanup for every timing/architecture; full-tree crash is the deterministic
supervisor test above.

## Bugs found and script changes

- No bug was found in `deploy/supervisor/pgrust-supervisor.sh`.
- No bug was found in `deploy/systemd/pgrust.service` or
  `deploy/systemd/pgrust.env.example`.
- No repository files were changed for this drill. Both scripts were validated
  with `bash -n`, `shellcheck` 0.12.0 (exit 0), and `--help` (exit 0).

## What is proven vs still NEEDS-VERIFICATION

### Proven on this build/container

- Supervisor validates configuration (`--check` exit 0; invalid stack exits 2)
  and builds the documented command line and environment.
- It enforces/raises the stack limit to 65520 KiB, exports
  `RUST_MIN_STACK=33554432`, and starts pgrust with `io_method=sync`,
  `max_stack_depth=60000`, private socket dir, and extra server args.
- Graceful SIGTERM and SIGINT stop the server with supervisor exit 0, no crash
  artifact, no restart, and PID-file cleanup.
- `kill -9` of the pgrust process tree is captured as exit 137 / SIGKILL JSON and
  JSONL crash artifacts, restarted automatically with backoff, preserves server
  logs, and recovers committed data.
- Backoff is 1s, 2s, 2s (base 1, cap 2); the restart budget (`max_restarts=3`)
  stops restarting and exits 1 with `max_restarts_exceeded`.
- SIGTERM during restart backoff exits 0 cleanly without launching another run.
- Static `systemd-analyze verify` accepts the unit file with no diagnostics.

### Still NEEDS-VERIFICATION / not proven

- **Real systemd boot/execution:** no systemd PID 1 boot was performed inside
  the container. `Type=simple`, `User=/Group=postgres`, `StateDirectory=`,
  `LogsDirectory=`, `RuntimeDirectory=`, `ProtectSystem=strict` with
  `ReadWritePaths=`, `PrivateTmp=`, `NoNewPrivileges=`, capability/namespace
  restrictions, `MemoryDenyWriteExecute=false`, `UMask=0077`,
  `LimitSTACK=65520K`, `LimitNOFILE=131072`, `TasksMax=65536`,
  `OOMScoreAdjust=-500`, `KillSignal=SIGINT`, `KillMode=mixed`,
  `TimeoutStopSec=90s`, `Restart=on-failure`, `RestartSec=5s`, and
  `StartLimitIntervalSec=300`/`StartLimitBurst=10` are statically present but
  not executed under real systemd. No systemd/container init integration or
  journald log capture was tested.
- **Core dumps:** container `ulimit -c` was 0; crash artifacts correctly recorded
  `core_ulimit:"0"` and `core_pattern:"core"` (`core_pattern_type:"file"`), and
  no core file was produced. Enabling `PGRUST_CORE_ULIMIT=unlimited`, verifying
  core file placement/rotation, and systemd-coredump/`coredumpctl` integration
  remain unverified.
- **Panic/abort and fatal signals other than SIGKILL:** SIGABRT/Rust panic under
  the external supervisor, start-up crash before readiness, and signal-name
  mapping for SIGSEGV/SIGABRT/SIGTERM were not exercised in this drill.
- **Stop-timeout path:** the server stopped immediately on SIGTERM/SIGINT;
  `PGRUST_STOP_TIMEOUT` elapsed-then-SIGKILL behavior was not exercised.
- **SIGHUP reload forwarding** and **stable-uptime restart-budget reset** were
  not exercised.
- **Long-running restart storms/soak**, crash during an active write workload,
  filesystem errors (`ENOSPC`/`EIO`), fsync failure, and power-loss behavior
  remain out of scope here (see `docs/production/fault-injection-matrix.md`).
- **Production posture:** pgrust is `v0.4-beta`; this run is one local Linux
  arm64 container drill on one fast-profile build, not a release/full-feature
  build, x86_64, CI run, or production qualification.

## Related documents

- `deploy/supervisor/pgrust-supervisor.sh`
- `deploy/systemd/pgrust.service`, `deploy/systemd/pgrust.env.example`
- `docs/runbooks/operations.md`
- `docs/production/linux-build-live-results.md`
- `docs/production/fault-injection-pgrust-results.md`
- `docs/production/GOALS.md` (G1, G2, G7)

## Cleanup

All drill processes, sockets, temporary directories inside the container, and
the `w43-ops` container were removed after capturing the excerpts above. No
other running containers or host artifacts were modified.

---

## W180 update (2026-12-23): clean-host containment drill + supervisor fixes

W180 reran the supervisor live drill in a fresh disposable Ubuntu 24.04 arm64
container (`--network none`, non-root `postgres` uid 997) on the W168 pgrust
0.4-beta arm64 release artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`) using
the new reusable `scripts/ops/supervisor_live_drill.sh` (private
unix-socket-only cluster, official PG18.7 `psql` copied from `postgres:18`).
All **37 checks passed**: normal start/PID file/current.log/run-log,
SQL/healthcheck/`/proc` stack 67092480 bytes + `RUST_MIN_STACK=33554432` +
uid 997, SIGHUP reload, graceful SIGTERM/SIGINT exit 0/no crash artifact/row
intact, real process-tree SIGKILL crash loop (4 crash JSON + 4 ordered
`crashes.jsonl` records, `exit_code=137`, `signal_number=9`,
`signal_name=SIGKILL`, core/log fields, delays 1s/2s/2s, committed rows
2/3/4/5 recovered), budget exhaustion (`will_restart=false`,
`max_restarts_exceeded`, supervisor exit 1) with fresh recovery of all 5 rows,
stale PID recovery, live duplicate/invalid PID refusal exit 2 without clobber,
timeout subtree SIGKILL on stub parent+child, no orphan timer `sleep`, and no
secret-sentinel leak.

Two real supervisor bugs were fixed in `deploy/supervisor/pgrust-supervisor.sh`
(no Rust changes): duplicate supervisor start previously overwrote
`supervisor.pid`, clobbered `current.log` and wrote a crash artifact into the
live instance before its child failed to bind; now PID file acquisition is
atomic, live duplicate/invalid PIDs are refused (exit 2) before touching
logs/artifacts/child, and stale dead-PID files are removed with a warning.
Stop-timeout SIGKILL previously killed only the top-level pid (could orphan
forked generations) and timer cancellation orphaned its `sleep <timeout>`
helper; now the timeout kills the child descendant tree and the timer trap
kills its sleep child. New 20-case offline
`scripts/ops/test_supervisor_live_drill.sh` (bash 3.2 + shellcheck clean) is
wired into `scripts/ci/verify-all.sh --lane script-dry-runs`. Clean-host
installed-cluster validation (root-owned read-only `/opt/pgrust` + docs, 0700
PGDATA, 0750 logs, root refusal, `deploy/security` hardening templates live
with TLSv1.3+SCRAM, plaintext/wrong-password rejection, healthcheck healthy)
also passed; real systemd 255 PID1 drill is recorded in
`docs/production/systemd-live-results.md`. Details/commands/limitations and
rollback are in `docs/runbooks/operations.md` §13; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/`. Still local
single-container arm64 evidence; open gaps include real host/VM/OOM/power-loss,
core dumps/systemd-coredump, HA/fencing, extension isolation, x86_64/hosted CI
and release-tarball docs packaging.

---

## W184 update (2026-12-23): cgroup OOM/core capture and supervisor memory note

W184 exercised cgroup v2 OOM and core capture through the systemd unit path
(`docs/runbooks/operations.md` §14; `docs/production/systemd-live-results.md`
W184 update; 48/48 live checks, 55/55 offline `test_oom_coredump_drill.sh`),
not through `pgrust-supervisor.sh`. Observed: pgrust's default memory guard
cancelled a 512 MB query under `MemoryMax=384M` in 0.67 s without OOM;
forced child-generation OOM (`memory_cancel_threshold=0`) recovered in 0.92 s
via postmaster parent reinit and forced whole-unit OOM group restart took
5.8 s via systemd; file core `core.8413` (mode 0600, sparse 99.48 GB logical /
12.1 MiB allocated) was captured under `/var/lib/pgrust`; kernel
`systemd-coredump` pipe capture was refused in container namespaces (exact
blocker recorded, sysctls restored). No supervisor bug was found or change
needed in W184.

Important operational boundary: `pgrust-supervisor.sh` is a process
watchdog/crash-artifact wrapper and does **not** create a cgroup, set
`memory.max`/`memory.high`, or otherwise cap RSS (a shell `ulimit` is not a
reliable memory ceiling for pgrust's threads/JIT). Run the supervisor under
the `deploy/systemd/pgrust.service` memory drop-in (`MemoryMax=`, swap 0,
leave `MemoryHigh` unset or equal to `MemoryMax`) or inside a container with
a `--memory`/cgroup v2 limit; do not rely on the supervisor alone for OOM
containment. Remaining gaps unchanged: real host/VM/non-privileged
systemd/AppArmor/SELinux, kernel pipe/systemd-coredump capture, x86_64/hosted
CI, multi-node HA/fencing, extension isolation and long soak.
