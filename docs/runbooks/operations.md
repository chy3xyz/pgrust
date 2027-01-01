# pgrust Operations Runbook

Operational baseline for running the pgrust single-process, thread-model server
on a VPS, container, or systemd host. pgrust is `v0.4-beta`: keep native
PostgreSQL 18 as the source of truth for data you cannot lose, and treat this
document as the deployment/restart/health baseline. Related documents:
`README.md` (deployment, Docker, GUCs), `docs/production/GOALS.md` (production
readiness goals), and `docs/design/connection-scaling.md` (admission/queue
GUCs, fd/thread ceilings).

Owned elsewhere (handoff pointers, not duplicated here):

- **Backup / restore / PITR:** `docs/runbooks/backup-restore-pitr.md` and
  `scripts/ops/` (`backup_logical.sh`, `restore_drill.sh`, `pitr_drill.sh`;
  W3). Requires official PostgreSQL 18 tools; pgrust-side PITR/basebackup is
  gated/experimental and **NEEDS-VERIFICATION**.
- **Upgrade / on-disk format policy and migration tooling:**
  `docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`,
  `scripts/ops/preflight_upgrade.sh`, and `scripts/ops/logical_upgrade.sh` (W7);
  columnar v0.3 → v0.4 requires dump/restore (see `README.md`). No native
  `pg_upgrade`; no live upgrade drill result is recorded in this checkout.
- **Security baseline / TLS / pg_hba templates:** `SECURITY.md`,
  `docs/security/hardening.md`, `docs/security/threat-model.md`,
  `deploy/security/pg_hba.conf.template`,
  `deploy/security/postgresql.hardening.conf`, and `deny.toml` (W4).
- **Metrics, alerts, health-check automation, optional instance aux JSON:**
  `deploy/monitoring/healthcheck.sh`, `deploy/monitoring/alerts.yml`,
  `deploy/monitoring/queries.sql`, and `docs/runbooks/observability.md` (W5).
- **HA supervisor / external fencing providers:** `docs/production/etcd-ha-supervisor.md`
  and `docs/production/ha-fencing-providers.md` plus `scripts/ha/` (W252
  Redfish/IPMI/SSH adapters; offline stubs only, operator-owned
  STONITH/credentials/audit, `production_supported=false`).
- **Replication / failover validation:** `docs/runbooks/replication-failover.md`
  and `scripts/replication/` (W6); pgrust replication/failover paths remain
  **NEEDS-VERIFICATION** and native PostgreSQL 18 stays the source of truth.
- **Clean 24–72h soak host wake guard:** `docs/runbooks/soak-host-wake-guard.md`
  and `scripts/soak/host_wake_guard.sh` (W169) for host-awake preflight,
  watch/guard, and pmset/monitor log verification before/after long soaks.
- **Release / supply chain:** `docs/release/process.md`,
  `docs/release/supply-chain.md`, `RELEASE_CHECKLIST.md`,
  `scripts/release/build_release.sh`, and `.github/workflows/release.yml`
  (W12 scaffold; GA TODOs documented there).

## 1. Required runtime baseline

pgrust needs these settings before the server starts; they are not defaults the
kernel will pick for you:

| Setting | Required value | Where it is set | Why |
|---|---|---|---|
| Dedicated account | `postgres` user/group | systemd unit / service manager | Never run the server as root. Data dir must be owned by this user, mode `0700`. |
| Rust thread stack | `RUST_MIN_STACK=33554432` (32 MiB) | `pgrust.service` (`Environment=` + `/usr/bin/env`), supervisor exports it | Per-thread Rust stacks; too small causes stack overflow/abort or boot failure. |
| Process stack limit | `ulimit -s 65520` / systemd `LimitSTACK=65520K` | systemd `LimitSTACK=`, supervisor raises `ulimit -s` | Large per-statement frames; `max_stack_depth=60000` assumes this limit. |
| I/O method | `io_method=sync` | `pgrust.service` ExecStart / supervisor command line | Supported production baseline; `worker` is experimental. |
| Stack depth GUC | `max_stack_depth=60000` (kB) | `pgrust.service` ExecStart / supervisor command line | Must stay below the 65520 KiB process stack limit. |
| Unix socket dir | e.g. `/run/pgrust` | `-c unix_socket_directories=...` | Local admin/health-check connections; created by systemd `RuntimeDirectory=`. |
| Share tree | `share/` beside binary, or `PGRUST_PGSHAREDIR` | release tarball layout / env file | `postgres.bki`, timezone, extension files. Missing share fails startup. |
| Listener/port | `listen_addresses`, `port` | `${PGDATA}/postgresql.conf` or `PGRUST_EXTRA_OPTS` | Keep network exposure deliberate; see W4 for TLS/auth. |

Verification (run as the service user before starting, or use
`pgrust-supervisor.sh --check`):

```bash
/opt/pgrust/bin/postgres --version
ulimit -s                      # expect 65520 (KiB); or raise with: ulimit -s 65520
echo "${RUST_MIN_STACK:-unset}" # expect 33554432
systemctl show pgrust -p LimitSTACK,LimitNOFILE,OOMScoreAdjust,NoNewPrivileges,MainPID,Restart
```

Notes:

- pgrust has **no `pg_ctl`**; start the server binary in the foreground
  (`postgres -D <datadir> ...`) under systemd or the supervisor. Stop it with
  `SIGINT` (fast shutdown) or `SIGTERM` (graceful smart shutdown); see §8.
- Current builds fork a lightweight postmaster crash-supervisor parent that
  can restart a crashed server generation (backend signal/panic) when the
  server was ready and `restart_after_crash=on` (default). Startup crashes,
  fatal whole-process aborts/signals, OOM kills, or `restart_after_crash=off`
  still exit the top-level process; systemd/the external supervisor handles
  those. See §6.
- Do not use `--no-supervisor` in production (debugger/simulation aid only).

## 2. Host layout and initialization

Release tarball layout: `/opt/pgrust/bin/postgres`, `/opt/pgrust/bin/initdb`,
and `/opt/pgrust/bin/share/`. Keep `share/` beside the binary (or set
`PGRUST_PGSHAREDIR`).

```bash
# Dedicated account and directories.
sudo useradd --system --home-dir /var/lib/pgrust --shell /usr/sbin/nologin postgres
sudo install -d -m 0755 -o root -g root /opt/pgrust
# Unpack the pgrust release tarball into /opt/pgrust (bin/ and share/).
sudo install -d -m 0700 -o postgres -g postgres /var/lib/pgrust
sudo install -d -m 0755 -o postgres -g postgres /run/pgrust /var/log/pgrust

# Initialize once, as postgres, into an empty directory.
sudo -u postgres /opt/pgrust/bin/initdb \
  -D /var/lib/pgrust --no-locale --encoding UTF8 -U postgres
```

- Only `UTF8` is accepted as a server encoding in v0.4. SQL_ASCII and other
  non-UTF8 server encodings are refused at `CREATE DATABASE`/template
  inheritance and at connection time (`docs/design/carve-ratifications.md` §11
  Addendum, 2026-09-16); initialize and use `UTF8`.
- `PGDATA` must be owned by `postgres` and mode `0700`; `initdb` refuses a
  non-empty directory. The on-disk format matches PostgreSQL 18, but pgrust's
  own `initdb` is the supported path.
- Keep `/opt/pgrust` root-owned and read-only to the service; put data,
  socket, logs, and crash artifacts on writable paths for `postgres`.
- On non-systemd hosts `/run` is usually tmpfs: create `/run/pgrust` at boot
  (for example `/etc/tmpfiles.d/pgrust.conf` with
  `d /run/pgrust 0755 postgres postgres -`) or point `PGRUST_SOCKET_DIR` at a
  persistent directory writable by `postgres`.

## 3. systemd deployment

Files:

- `deploy/systemd/pgrust.service` → `/etc/systemd/system/pgrust.service`
- `deploy/systemd/pgrust.env.example` → `/etc/pgrust/pgrust.env`

Install/update:

```bash
sudo install -d -m 0755 /etc/pgrust
sudo install -m 0644 deploy/systemd/pgrust.service /etc/systemd/system/pgrust.service
sudo install -m 0640 -o root -g postgres deploy/systemd/pgrust.env.example /etc/pgrust/pgrust.env
sudoedit /etc/pgrust/pgrust.env        # PGRUST_BIN, PGDATA, socket/log dirs, extra args
sudo systemd-analyze verify /etc/systemd/system/pgrust.service  # if available
sudo systemctl daemon-reload
sudo systemctl enable --now pgrust
systemctl status pgrust
journalctl -u pgrust -f
```

Unit behavior and customization:

- The unit creates/owns `/var/lib/pgrust` (`StateDirectory=`), `/var/log/pgrust`
  (`LogsDirectory=`), and `/run/pgrust` (`RuntimeDirectory=`), runs with
  `WorkingDirectory=/var/lib/pgrust`, drops to `postgres:postgres`, sets
  `RUST_MIN_STACK=33554432`, `LimitSTACK=65520K`, `LimitNOFILE=131072`,
  `TasksMax=65536`, `OOMScoreAdjust=-500`, `OOMPolicy=continue`, and passes
  `-c io_method=sync -c max_stack_depth=60000`.
- `ProtectSystem=strict` makes the host read-only except API dirs and
  `ReadWritePaths=/var/lib/pgrust /var/log/pgrust /run/pgrust`. If you move
  `PGDATA` (or socket/log dirs) in `pgrust.env`, add the new path via a
  drop-in:
  ```bash
  sudo systemctl edit pgrust
  # [Service]
  # ReadWritePaths=/srv/pgrust/data
  ```
  `EnvironmentFile=` overrides `Environment=`, so keep path values in
  `/etc/pgrust/pgrust.env` and only add extra writable paths in the drop-in.
- `MemoryDenyWriteExecute=false` is intentional: the Gravity JIT emits
  executable machine code. Do not turn on W^X or seccomp policies that block
  `PROT_EXEC`.
- `Restart=on-failure`, `RestartSec=5s`, and `StartLimitIntervalSec=300` /
  `StartLimitBurst=10` bound whole-unit crash loops. After a start-limit hit,
  fix the cause, then `sudo systemctl reset-failed pgrust`.
- `OOMPolicy=continue` is required for pgrust's two-process (postmaster
  crash-supervisor parent + server-generation child) design. If the kernel OOM
  killer kills the child generation, the parent reinitializes it in-place
  (~0.1–1 s observed in W184); systemd's default `OOMPolicy=stop` would instead
  try to stop the whole unit on the child OOM kill (W184 observed a 90 s
  `TimeoutStopSec` wait before SIGKILL + `RestartSec`, ~95 s outage). With
  `OOMPolicy=continue`, a MainPID/postmaster OOM kill still fails the unit and
  `Restart=on-failure` restarts it after `RestartSec=5s`.
- **Bounded memory (cgroup v2):** pgrust reads the cgroup v2 memory limit for
  its own memory budget/watchdog. Add a drop-in for a dedicated memory ceiling,
  for example `systemctl edit pgrust`:
  ```ini
  [Service]
  MemoryAccounting=yes
  MemoryMax=384M
  MemorySwapMax=0
  ```
  Size `MemoryMax` above the fresh-cluster baseline (W184 measured ~250 MB
  peak RSS; 384M was used for the small fixture; 256M is tight). Leave
  `MemoryHigh` unset (`memory.high=max`) or set it equal to `MemoryMax`; a
  lower `MemoryHigh` makes the kernel throttle allocations and pgrust warns
  `Set MemoryHigh equal to MemoryMax`, with W184 observing 1,490+ throttle
  events and ~114 s to reach OOM. With the default
  `pgrust.memory_cancel_threshold=90`, a 512 MB query under `MemoryMax=384M`
  was cancelled with a SQL out-of-memory error in <1 s, no cgroup OOM kill,
  same MainPID and committed rows intact. W184 also forced real kernel OOMs:
  child-generation OOM recovered via parent reinit in 0.92 s
  (`memory.events oom/oom_kill 0->1`), and whole-unit cgroup OOM
  (`memory.oom.group=1`) made systemd restart the bounded unit in 5.8 s with
  WAL recovery and no data corruption. See §14 and
  `scripts/ops/oom_coredump_drill.sh`.
- **External supervisor memory cap:** `pgrust-supervisor.sh` does not create
  a cgroup or enforce a memory limit (a shell `ulimit` is not a reliable RSS
  cap for a threaded/JIT server). Run it under systemd with the drop-in above,
  or give its container a `--memory`/cgroup v2 limit; do not rely on the
  supervisor alone to contain memory exhaustion.
- **Live drill evidence (W180, 2026-12-23):** the unit was validated under real
  systemd 255 PID 1 in a disposable Ubuntu 24.04 arm64 container on the current
  pgrust 0.4-beta artifact (see §13): `systemd-analyze verify` exit 0,
  `systemd-analyze security --offline=yes` 4.1 OK, `systemctl enable --now`,
  `systemctl reload` (SIGHUP, MainPID unchanged), `kill -9` MainPID ->
  `Restart=on-failure`/`RestartSec=5s` restart with committed row recovery,
  start-limit exhaustion after 9 additional kills (`failed`, restart
  counter 10) then `systemctl reset-failed` + start recovery, and
  `systemctl stop` clean `inactive/dead`/`ExecMainStatus=0` with no processes
  or socket left. This is local container evidence, not a production host/VM
  or multi-node HA/fencing qualification; see §13.
- `LimitNOFILE=131072` covers roughly 1,900 sessions at pgrust's ~68 fds/session
  reservation (162 sessions reserve ~10,962). Raise via a drop-in for larger
  `max_connections`; also verify `fs.nr_open`/`fs.file-max` and host memory.
- `systemctl reload pgrust` sends SIGHUP (`ExecReload=`) to reload
  `postgresql.conf`/`pg_hba.conf` and SIGHUP-scoped GUCs without restarting.
- **Linux Hearth idle-tail release is on by default (W123):** on Linux, the
  default Hearth allocator returns idle pagepool run tails to the OS at the
  idle release point (`PGRUST_POOL_IDLE_TAIL`, measured 2.31 → 1.24 MB/conn
  at 5k idle). To restore the old retention behavior set
  `PGRUST_POOL_IDLE_TAIL=0` (also accepts `false` or `off`) in
  `/etc/pgrust/pgrust.env` and restart; `1`/`true`/`on` forces it on for
  non-Linux Hearth runs. Non-Linux defaults off, and
  `PGRUST_ALLOCATOR=mimalloc` ignores the switch. Evidence and the remaining
  ≤1 MB/conn gap are in `docs/production/idletail-5k-results.md`.

Updating the binary (also take a backup first; see §12):

```bash
sudo systemctl stop pgrust          # graceful SIGINT; waits up to 90s
# Replace /opt/pgrust (bin/ + share/) with the new release; keep the old tree for rollback.
/opt/pgrust/bin/postgres --version
sudo systemctl start pgrust
sudo systemctl status pgrust --no-pager
# Verify version and health (§9); watch journalctl -u pgrust for errors.
```

## 4. Supervisor deployment (non-systemd / container / VPS)

`deploy/supervisor/pgrust-supervisor.sh` is a bash watchdog for hosts without
systemd or as a container entrypoint. It enforces the same stack/env/GUC
baseline, captures stdout/stderr to timestamped run logs, writes crash
artifacts, forwards SIGTERM/SIGINT/SIGHUP, and restarts with bounded
exponential backoff.

```bash
sudo install -m 0755 deploy/supervisor/pgrust-supervisor.sh /usr/local/sbin/pgrust-supervisor.sh

# Validate config without starting anything:
sudo -u postgres env \
  PGRUST_BIN=/opt/pgrust/bin/postgres \
  PGDATA=/var/lib/pgrust \
  PGRUST_SOCKET_DIR=/run/pgrust \
  PGRUST_LOG_DIR=/var/log/pgrust \
  PGRUST_ARTIFACT_DIR=/var/log/pgrust/crash \
  PGRUST_PID_FILE=/run/pgrust/supervisor.pid \
  /usr/local/sbin/pgrust-supervisor.sh --check

# Run in the foreground (systemd/container CMD/init script):
sudo -u postgres env \
  PGRUST_BIN=/opt/pgrust/bin/postgres PGDATA=/var/lib/pgrust \
  PGRUST_SOCKET_DIR=/run/pgrust PGRUST_LOG_DIR=/var/log/pgrust \
  PGRUST_ARTIFACT_DIR=/var/log/pgrust/crash \
  PGRUST_PID_FILE=/run/pgrust/supervisor.pid \
  /usr/local/sbin/pgrust-supervisor.sh -- -c listen_addresses=127.0.0.1 -c port=5432
```

- `--help` lists all flags. `--check` (alias `--dry-run`) validates binary,
  data dir (`PGDATA/PG_VERSION`), writable log/artifact/socket/pid paths,
  `RUST_MIN_STACK`, stack limit, and prints the resolved command.
- Always passes `-D "$PGDATA" -c io_method=sync -c max_stack_depth=60000`
  (plus `-c unix_socket_directories="$PGRUST_SOCKET_DIR"` when non-empty).
  Extra server args go after `--` (preferred) or in `PGRUST_EXTRA_ARGS`
  (whitespace-split; avoid spaces in values).
- Supervisor always exports `RUST_MIN_STACK=33554432`, raises `ulimit -s` to
  `PGRUST_STACK_LIMIT_KB` (default 65520) before spawning, and fails fast if
  the hard stack limit cannot be raised. `--check` reports this before start.
- Key knobs (env or flags): `PGRUST_BIN`, `PGDATA`/`--data-dir`,
  `PGRUST_SOCKET_DIR`, `PGRUST_LOG_DIR`, `PGRUST_ARTIFACT_DIR`,
  `PGRUST_PID_FILE`, `PGRUST_PGSHAREDIR`, `PGRUST_RESTART_BASE_DELAY` (1s),
  `PGRUST_RESTART_MAX_DELAY` (60s), `PGRUST_MAX_RESTARTS` (5),
  `PGRUST_RESTART_WINDOW` (300s), `PGRUST_STABLE_UPTIME` (60s),
  `PGRUST_STOP_TIMEOUT` (90s), `PGRUST_CORE_ULIMIT` (e.g. `unlimited`).
- `PGRUST_SKIP_DATA_CHECK=1` and `PGRUST_ALLOW_LOW_STACK=1` are test/debug
  escapes only; do not use them in production.
- Container/init notes: run the supervisor as the foreground entrypoint so the
  runtime forwards stop signals; set the container stop grace period longer
  than `PGRUST_STOP_TIMEOUT`; persist `PGDATA`, log dir, and artifact dir on
  volumes; keep `RUST_MIN_STACK`/stack limit in the container definition or
  rely on the supervisor's defaults. Do not run the server as PID 1 without
  the supervisor/init wrapper.
- The supervisor atomically acquires `PGRUST_PID_FILE` and removes it on
  clean exit. If the file names a live process it refuses to start with exit 2
  (duplicate-instance guard, before touching logs/current.log/crash artifacts);
  a stale PID file whose process is gone is removed with a warning. An invalid
  PID file is refused (exit 2) rather than overwritten; confirm no supervisor
  is running and remove it.
- Stop it with `kill -TERM "$(cat /run/pgrust/supervisor.pid)"` (or SIGINT
  when running in the foreground); it forwards the signal to the server and
  waits. If the child ignores the signal, it sends SIGKILL after
  `PGRUST_STOP_TIMEOUT` to the child **and its descendant server processes**
  (best effort via `ps`; install `procps`/a working `ps` on minimal hosts).
  The timer is cancelled on a normal child exit without leaving an orphan
  `sleep` process. The supervisor process inherits the caller's umask: run it
  under `umask 077` (systemd uses `UMask=0077`) or keep the log directory
  `0750 postgres` so run logs/artifacts are not readable by other users.
- Reusable live drill (W180): `scripts/ops/supervisor_live_drill.sh --check`
  validates the drill plan without files/server; a live run requires a
  non-root user and a release `--bin-dir` (e.g.
  `scripts/ops/supervisor_live_drill.sh --bin-dir /opt/pgrust/bin --psql psql --work-dir /tmp/w180-live --keep`)
  and exercises start/SQL/healthcheck, SIGHUP, graceful SIGTERM/SIGINT,
  real SIGKILL crash backoff/artifacts/data recovery, stale/duplicate PID,
  and timeout subtree SIGKILL. Offline stub coverage is
  `scripts/ops/test_supervisor_live_drill.sh` (20 tests, wired into
  `verify-all.sh --lane script-dry-runs`).

## 5. Supervisor logs and crash artifacts

| Path | Contents |
|---|---|
| `<log-dir>/pgrust-<UTC-timestamp>-run<N>.log` | Child stdout+stderr for each server launch (both internal postmaster crash-supervisor and server-generation output). |
| `<log-dir>/current.log` | Symlink to the latest run log (`tail -f` this). |
| `<log-dir>/supervisor.log` | Supervisor lifecycle: start/stop, signal forwarding, crashes, restart delays, stop-timeout SIGKILL. |
| `<artifact-dir>/crash-<UTC-timestamp>-run<N>.json` | One JSON record per abnormal top-level exit. |
| `<artifact-dir>/crashes.jsonl` | Append-only JSON Lines stream of crash records (for alerting/ingestion). |

Crash JSON fields include: `timestamp_utc`/`timestamp_epoch`, `hostname`,
`supervisor_pid`, `child_pid`, `run_number`, `binary`, `data_dir`, `command`,
`exit_code`, `signal_number`, `signal_name`, `uptime_seconds`, `last_log_path`,
`supervisor_log_path`, `core_ulimit`, `core_pattern`, `core_pattern_type`,
`core_note`, `core_candidates`, `will_restart`, `restart_delay_seconds`,
`restarts_in_window`, `max_restarts`, `restart_window_seconds`,
`restart_reason`.

Restart policy:

- Non-zero exit or signal -> write artifact, restart with delay
  `min(base * 2^(n-1), max)` (defaults 1s, 2s, 4s, ... capped at 60s).
- At most `PGRUST_MAX_RESTARTS` (default 5) restarts within
  `PGRUST_RESTART_WINDOW` (default 300s); exceeding the budget exits 1.
- If the child stayed up at least `PGRUST_STABLE_UPTIME` (default 60s), the
  restart budget/backoff resets.
- Exit 0 is a clean shutdown: the supervisor exits 0 and does not restart.
- Configuration/validation/PID-file errors exit 2 before starting the child.

Live validation (W180) exercised SIGKILL of the real server process tree with
`--restart-base-delay 1 --restart-max-delay 2 --max-restarts 3`: crash JSON/
JSONL records captured `exit_code=137`, `signal_number=9`, `signal_name=SIGKILL`,
log/core fields, and delays 1s/2s/2s; committed rows were intact after each
restart; the fourth crash wrote `will_restart:false`,
`restart_reason:"max_restarts_exceeded"` and exited 1; a fresh supervisor
recovered all committed rows. See §13 for exact evidence and limitations.

## 6. Crash and restart interpretation

Two layers can restart pgrust; read logs/artifacts to see which one fired:

1. **Internal pgrust postmaster crash supervisor** (inside the binary):
   forks a small parent before server startup; if a ready server generation
   dies from a backend signal/panic (or asks for crash restart) and
   `restart_after_crash=on`, it terminates the old generation, reinitializes,
   and starts a new generation while preserving listen sockets. Logs show
   messages such as `terminated by signal N`, `all server processes
   terminated; reinitializing`, or `shutting down due to startup process
   failure`. The top-level PID stays alive, so systemd/external supervisor
   does not see a restart. Watch logs for repeated internal restarts.
2. **External systemd or `pgrust-supervisor.sh`**: sees the top-level process
   exit. systemd restarts on non-zero/signal (`Restart=on-failure`,
   `RestartSec=5s`, max 10 starts/5 min); the supervisor writes a crash JSON
   and restarts with bounded exponential backoff. Startup crash, exit 1,
   `restart_after_crash=off`, fatal whole-process abort, SIGKILL/OOM, or a
   crash of the internal supervisor itself land here.

Exit status interpretation (shell `wait` convention: signal = `128 + N`):

| Status | Meaning |
|---|---|
| `0` | Clean shutdown (or normal exit); no restart. |
| `1` | Startup failure / fatal server exit / supervisor crash-loop budget exhausted. Check last log and crash JSON. |
| `2` | Supervisor configuration/validation error (before child start). |
| `130` (`128+2`) | SIGINT; usually operator graceful shutdown. |
| `134` (`128+6`) | SIGABRT; Rust panic/abort or assertion. |
| `137` (`128+9`) | SIGKILL; OOM killer or stop-timeout SIGKILL. Check `dmesg`/journal for OOM. |
| `139` (`128+11`) | SIGSEGV; memory-safety fault; capture core dump if possible. |
| `143` (`128+15`) | SIGTERM; operator/container stop or external kill. |

Crash-loop procedure:

1. Stop the restart loop first: `sudo systemctl stop pgrust` (or SIGTERM the
   supervisor), and if systemd hit its start limit run
   `sudo systemctl reset-failed pgrust` only after the fix.
2. Read the latest `<artifact-dir>/crash-*.json`, its `last_log_path`, and
   `journalctl -u pgrust` / `supervisor.log`; check `dmesg -T | tail` for OOM
   or hardware errors and `df -h` for disk full.
3. Fix the cause (permissions, port conflict, stack env, disk, bad config,
   binary mismatch), then start and watch the first minutes of logs.
4. Do not delete WAL/data files to "fix" startup failures; restore from backup
   if the data directory is damaged (see §12).

## 7. Core dump enablement

Core dumps are off by default (`ulimit -c 0` on many hosts). Enable only when
you can store and protect them (they contain database memory/data).

**systemd:** the unit does not set `LimitCORE`; in this test systemd's default
left the soft limit off (soft `0`, hard `unlimited`). Verify `Max core file
size` in `/proc/<pid>/limits`, not just `systemctl show -p LimitCORE`. Add a
drop-in and restart the unit:

```bash
sudo systemctl edit pgrust
# [Service]
# LimitCORE=infinity
sudo systemctl daemon-reload
sudo systemctl restart pgrust
```

**Supervisor:** set `PGRUST_CORE_ULIMIT=unlimited` (or a numeric block limit)
and make sure the hard limit allows it (`ulimit -H -c`); the supervisor applies
`ulimit -c` before spawning and records the effective `core_ulimit` and
`/proc/sys/kernel/core_pattern` in each crash JSON. It checks the default
`core` / `core.<pid>` candidates in `$PGDATA` and the supervisor cwd; custom
`core_pattern` templates need a manual path check.

**Kernel/host:**

- Linux: inspect `/proc/sys/kernel/core_pattern` and
  `/proc/sys/kernel/core_uses_pid`.
  - A path pattern (e.g. `core`, `/var/lib/pgrust/core.%p`) writes a file
    relative to the crashed process cwd or absolute; ensure the directory is
    writable by `postgres` and has free space. The unit sets
    `WorkingDirectory=/var/lib/pgrust` and `ReadWritePaths=/var/lib/pgrust`, so
    default `core`/`core.<pid>` files land in PGDATA even under
    `ProtectSystem=strict`; if you relocate PGDATA or use a custom relative
    pattern, update `WorkingDirectory=`/`ReadWritePaths=` in a drop-in or use
    an absolute path under a writable directory.
  - A pipe pattern (`|/usr/lib/systemd/systemd-coredump ...`) delegates to a
    helper; use `coredumpctl list pgrust` / `coredumpctl info <pid>` where
    systemd-coredump is installed. Make the pattern persistent via
    `/etc/sysctl.d/` or the distro's systemd-coredump configuration.
- **Size/time warning:** pgrust reserves large address ranges (JIT/arenas), so
  a core can be very large and can delay restart while the kernel writes it
  (observed ~93 GiB logical, ~13 MiB sparse on disk for a fresh cluster). Use
  `systemd-coredump` or a finite `LimitCORE=` where appropriate, check disk
  space/inodes before enabling, and do not copy sparse cores with tools that
  expand holes. W184's `core.8413` was 99,483,385,856 logical bytes (~92.7 GiB)
  but only 12,120 KiB allocated.
- **Container caveat (W184):** a privileged systemd container that installs
  the `systemd-coredump` package will apply its
  `/usr/lib/sysctl.d/50-coredump.conf` to the shared VM-global kernel sysctls
  (`kernel.core_pattern=|/usr/lib/systemd/systemd-coredump ...`,
  `fs.suid_dumpable=2`) at boot; avoid/mask that in shared-kernel containers
  and restore the host's previous values afterward. On the OrbStack kernel,
  the kernel refused the pipe helper inside container namespaces
  (`coredump: core_pattern handlers not supported in namespaces`), so
  `coredumpctl list` stayed empty. Test `systemd-coredump` on a real host/VM;
  file cores under `WorkingDirectory=/var/lib/pgrust` work in the container
  with `core_pattern=core` (mode `0600 postgres:postgres`, sparse, readable
  only by postgres/root; deleted after metadata capture). W184's
  `scripts/ops/oom_coredump_drill.sh` verifies file cores or, if a pipe
  pattern is active, `coredumpctl list/info` + stored file.
- macOS: check `sysctl kern.corefile` (e.g. `/cores/core.%P`); ensure the
  target directory exists and is writable.
- Restrict core-file permissions/retention; disable unlimited cores again
  after capturing what you need on space-constrained hosts.

## 8. Graceful shutdown

- **systemd:** `sudo systemctl stop pgrust`. The unit sends `SIGINT` to the
  main process (`KillSignal=SIGINT`), waits up to `TimeoutStopSec=90s`, then
  sends `SIGKILL` to remaining processes (`KillMode=mixed`). Check
  `systemctl show pgrust -p ExecMainStatus` and journal for a clean exit.
- **Supervisor:** `kill -TERM "$(cat /run/pgrust/supervisor.pid)"` (or SIGINT
  in the foreground). The supervisor forwards the same signal to the server,
  waits up to `PGRUST_STOP_TIMEOUT` (default 90s), then SIGKILLs the child and
  its descendant processes. It exits 0 without writing a crash artifact,
  removes its PID file, and cancels the timeout timer without orphaning its
  sleep helper. A second supervisor using the same PID file is refused with
  exit 2 while the first is alive; stale PID files are replaced with a warning.
  Live SIGTERM/SIGINT graceful stops passed on the current artifact (W180 §13).
- **Direct/manual:** `kill -INT <postmaster pid>` is pgrust's fast shutdown
  (same as Ctrl-C; safe). Prefer systemd or the supervisor PID file so the
  restart logic is notified. Avoid `kill -9` except as a last resort; it
  leaves crash recovery for the next start and can leave stale socket/lock
  files if processes remain.
- Verify the process and socket are gone before maintenance/upgrade; do not
  start a second server on the same data directory/port.

## 9. Health checks

There is no built-in HTTP health endpoint in the default configuration; use
SQL over the Unix socket (or configured listener) plus process/log checks.
W5 provides the dependency-light health check
`deploy/monitoring/healthcheck.sh` (process, socket/TCP, SQL `SELECT 1`, data
dir writability, disk/inode thresholds, optional `--check-replication`,
`--check-archiver`, and `--ssl-cert` expiry; `--brief`, `--json`; exit codes
`0` healthy / `1` degraded / `2` unhealthy / `3` usage). Run it as the
`postgres` service user (or with a least-privilege monitoring role) via a
systemd timer/cron; see `docs/runbooks/observability.md` §2 for full usage,
role setup, textfile alerting, and limitations.

Manual liveness checks:

```bash
# Unit/process alive
systemctl is-active pgrust
test -S /run/pgrust/.s.PGSQL.5432 && echo "socket present"

# SQL liveness (socket; avoid relying on network exposure)
PGCONNECT_TIMEOUT=3 psql -h /run/pgrust -p 5432 -U postgres -d postgres \
  -tAc 'SELECT 1'

# Confirm you reached pgrust, not a C PostgreSQL on the same host/port
PGCONNECT_TIMEOUT=3 psql -h /run/pgrust -p 5432 -U postgres -d postgres \
  -tAc 'SELECT version()'

# W5 healthcheck (example: local socket + systemd-style paths)
sudo -u postgres deploy/monitoring/healthcheck.sh \
  --data-dir /var/lib/pgrust --socket-dir /run/pgrust \
  --port 5432 --user postgres --database postgres --json

# Listeners / sockets (Linux)
ss -ltnp | grep ':5432'
ss -lx | grep '.s.PGSQL.5432'
```

Metrics, SQL probes, alert rules, and response playbooks live in
`docs/runbooks/observability.md` with `deploy/monitoring/alerts.yml` and
`deploy/monitoring/queries.sql`. There is no built-in Prometheus exporter,
`/metrics` endpoint, or bundled dashboard; `alerts.yml` metrics are contract
metrics that require an external SQL exporter, log watcher, textfile writer,
or an instance-aux JSON bridge. The optional `pgrust.instance_aux` process is
**off by default** (`pgrust.instance_aux=false`, restart required); when
enabled it serves a mutually authenticated TLS HTTP/JSON control/status API
(no plaintext HTTP mode; client cert trusted by `pgrust.instance_aux_ca_file`)
on `pgrust.instance_aux_listen` or `pgrust.instance_aux_socket`. Read-only
monitoring endpoints are `GET /v1/status`, `/v1/role`, `/v1/probe/startup`,
`/v1/probe/ready`, and `/v1/probe/live`; `/v1/probe/live` only checks the aux
listener, so prefer `/v1/probe/ready` or `healthcheck.sh`. The response is
JSON, not Prometheus exposition, and mutating endpoints (`/v1/config/*`,
`/v1/promote`, `/v1/fence`, `/v1/roles/apply`, `/v1/tls/reload`) are
admin-gated and must not be exposed to monitoring networks. Details and
verified GUCs are in `docs/runbooks/observability.md` §1.4.

Also monitor: recent crash artifacts (`ls -lt <artifact-dir>/crash-*.json`),
log error patterns, disk space/inodes on `PGDATA` and log dirs (`df -h`,
`df -i`), fd/thread counts on Linux (`ls /proc/<pid>/fd | wc -l`,
`grep Threads /proc/<pid>/status`), and repeated internal restart messages in
logs.

## 10. Log locations and rotation

- **systemd:** server stdout/stderr go to journald (`StandardOutput=journal`,
  `SyslogIdentifier=pgrust`): `journalctl -u pgrust`, `journalctl -u pgrust -f`,
  `journalctl -u pgrust --since '1 hour ago'`, `journalctl -u pgrust -p err`.
  Control size/retention in `/etc/systemd/journald.conf` (`SystemMaxUse=`,
  `MaxRetentionSec=`) and vacuum with `journalctl --vacuum-size=...`.
- **Supervisor:** see §5. Timestamped run logs and `supervisor.log` are plain
  files; `current.log` points at the active/latest run. Run logs are not
  automatically rotated/deleted. Use logrotate or a cron/systemd-timer cleanup,
  e.g. `/etc/logrotate.d/pgrust`:
  ```
  /var/log/pgrust/*.log {
      daily
      rotate 14
      compress
      missingok
      notifempty
      copytruncate
      su postgres postgres
  }
  ```
  `copytruncate` handles the child's open log fd; alternatively rotate only
  completed `pgrust-*.log` files. Retain crash JSON/JSONL per your incident
  policy (e.g. prune `crash-*.json` older than 30–90 days), and never delete the
  newest artifact while investigating a crash.
- Watch for: startup/ready lines, `crash:` supervisor records, internal
  `all server processes terminated; reinitializing`, `shutting down due to
  startup process failure`, `No space left on device`, OOM lines, and
  authentication/TLS errors (after W4 security templates are applied); see
  `docs/runbooks/observability.md` §4.2 for exact log patterns and alert
  signals.

## 11. Common failure modes

| Symptom | Likely cause / diagnosis | Fix |
|---|---|---|
| `FATAL: lock file "/run/pgrust/.s.PGSQL.5432.lock" already exists` or `Address already in use` | Port/socket in use (another pgrust or a stock PostgreSQL). `ss -ltnp`, `ss -lx`, check `SELECT version()` before connecting. | Stop the conflicting server or set a different `port`/`unix_socket_directories`/`listen_addresses`. Do not delete a live lock file. |
| Startup fails immediately with stack/thread overflow or abort | `RUST_MIN_STACK` missing/too low or `ulimit -s` below 65520. | Ensure `RUST_MIN_STACK=33554432`, `LimitSTACK=65520K` (systemd) or run under the supervisor (it raises `ulimit -s` and fails fast if it cannot). Verify with `--check`/`systemctl show`. |
| `max_stack_depth` errors or query stack failures | `max_stack_depth=60000` not paired with a 65520 KiB stack limit, or CLI args overridden in `PGRUST_EXTRA_OPTS`/config. | Keep the unit/supervisor command-line GUCs; do not raise `max_stack_depth` above the process stack limit. |
| Permission denied on data/WAL/socket/log files | `PGDATA` not owned by `postgres`/mode not `0700`; socket or log dir not writable; `ProtectSystem=strict` blocks a custom path. | `chown -R postgres:postgres /var/lib/pgrust && chmod 0700 /var/lib/pgrust`; fix dir ownership; add custom paths to `ReadWritePaths=` via drop-in. Run `initdb` as `postgres`, never root. |
| `Read-only file system` under systemd | Custom `PGDATA`/log/socket path outside the writable paths. | Add the path with `systemctl edit pgrust` → `[Service] ReadWritePaths=/path`. |
| `could not open directory ".../share/timezone"` or missing `postgres.bki` | Binary moved away from its `share/` tree. | Keep `share/` beside the binary or set `PGRUST_PGSHAREDIR` (and ensure it is readable by `postgres`). |
| `No space left on device` / `ENOSPC`; server crashes or restarts | Data/WAL/columnar growth, logs/artifacts, or core dumps filled the disk. | Check `df -h`, `df -i`, `du -sh /var/lib/pgrust /var/log/pgrust`; stop the restart loop; remove old rotated logs/artifacts/cores; expand storage; never delete WAL or data files manually—use backup/restore/PITR procedures. |
| Crash loop, systemd `start request repeated too quickly` / unit failed | Repeated startup crash or fatal exit hit `StartLimitBurst=10` in 300s; supervisor hit `max_restarts`. | Read latest crash JSON + `last_log_path` + journal/dmesg; fix cause; `systemctl reset-failed pgrust`; restart. |
| Repeated internal restart lines in log without unit restart | pgrust postmaster crash supervisor is restarting server generations after backend crashes/panics. | Treat as a serious bug/crash signal; capture logs/core, stop traffic, reproduce on a copy, report with artifact. |
| OOM kill (`137`, `Out of memory: Killed process` in dmesg) | Host memory pressure or too many connections/queries. | Check `OOMScoreAdjust=-500` applied, connection/memory budget GUCs, host memory; reduce load/connections; consider larger host. |
| `cannot create socket` / missing `/run/pgrust` | Socket directory absent or not writable; systemd `RuntimeDirectory` removed on stop or path override mismatch. | Ensure `/run/pgrust` exists and is owned/writable by `postgres` (or let systemd create it); supervisor creates it when parent is writable. |
| Wrong server behavior/version | Connected to stock PostgreSQL on the same port, or old binary still running. | `SELECT version()`; check `postgres --version` and `systemctl show -p MainPID`; verify `/opt/pgrust` replacement and restart. |

## 12. Backup, upgrade, and handoff pointers

- **Backup/restore/PITR:** follow `docs/runbooks/backup-restore-pitr.md` and
  the tooling under `scripts/ops/` (`backup_logical.sh`, `restore_drill.sh`,
  `pitr_drill.sh`). Take and verify a backup before every binary/config/format
  change; run periodic restore drills and record RTO/RPO. pgrust does not ship
  native `pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/
  `pg_checksums`; use official PostgreSQL 18 client tools via `PG_BIN`/
  `--pg-bin` where the backup runbook specifies. `pitr_drill.sh` defaults to a
  native PG18 reference drill; its pgrust source path is gated behind
  `--experimental-pgrust` and is not production PITR evidence. Live drill
  results are not recorded in this checkout; pgrust-side PITR remains
  **NEEDS-VERIFICATION**.
- **Upgrade:** follow `docs/architecture/format-and-upgrade-policy.md` and
  `docs/runbooks/upgrade.md`; run `scripts/ops/preflight_upgrade.sh`
  (read-only) before any upgrade. Stop gracefully, back up, install the new
  release tree alongside the old one (keep rollback), verify
  `postgres --version` and `share/`, start, then run health checks (§9) and
  watch logs. In-place binary swap is only for same-format releases; any
  format change (including v0.3 → v0.4 columnar) requires logical dump/restore
  (`scripts/ops/logical_upgrade.sh` + official PG18 `pg_dump`/`pg_restore`).
  There is no native `pg_upgrade`; test upgrades on a copy first and record
  drill results (runtime upgrade path **NEEDS-VERIFICATION** until then).
- **Rollback:** stop, restore the previous binary tree, and if any on-disk
  format change occurred restore the matching verified backup; never downgrade
  in place against a newer data directory without format guidance. See
  `docs/runbooks/upgrade.md` §9 and `docs/runbooks/backup-restore-pitr.md` §8
  for rollback decision trees.
- **Security:** use `SECURITY.md` for vulnerability reporting,
  `docs/security/hardening.md` + `deploy/security/` for TLS/HBA templates, and
  `docs/security/threat-model.md` for known risks.
- **Observability:** see `docs/runbooks/observability.md` and
  `deploy/monitoring/` (`healthcheck.sh`, `alerts.yml`, `queries.sql`); §9
  above covers manual health checks and the optional off-by-default mTLS
  `pgrust.instance_aux` JSON endpoint.
- **Replication/failover:** follow `docs/runbooks/replication-failover.md` and
  `scripts/replication/`; native PostgreSQL 18 remains the source of truth and
  pgrust promotion/failover is gated/experimental (**NEEDS-VERIFICATION**).
- **Release/supply chain:** see `docs/release/process.md`,
  `docs/release/supply-chain.md`, `RELEASE_CHECKLIST.md`,
  `scripts/release/build_release.sh`, and `.github/workflows/release.yml`.
  GA-blocking TODOs (signing/notarization, SBOM, provenance, cargo-audit,
  Docker publish, glibc floor) are documented there.

## 13. W180 clean-host/systemd/supervisor live drill (2026-12-23)

Disposable local Linux **aarch64** Docker drill (`ubuntu:24.04` + apt-installed
systemd 255.4-1ubuntu8.19, dbus, procps/psmisc, iproute2, util-linux, openssl,
python3; no host package installs) on the W168 pgrust 0.4-beta arm64 release
tarball (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`, build
`main_main/full`; binaries show `PostgreSQL 18.6 compatible`). Official
PostgreSQL 18.7 `psql` (copy of the `postgres:18` client plus its libs) was
used for SQL/TLS/SCRAM checks; pgrust's own bundled `psql` is not used for TLS
client tests because it lacks client `sslmode`/TLS option support. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/`
(`README.md`, `env.txt`, `logs/`, `live-work/`, `clean-host-logs/`,
`clean-host-validation.sh`, `systemd-live-validation.sh`). This is one local
container drill on one build, not a production host/VM or HA certification.
pgrust remains `v0.4-beta`.

### Clean-host layout/hardening validation

Installed root-owned read-only release tree `/opt/pgrust/{bin,bin/share,*.md}`
plus read-only `docs/runbooks/operations.md` (the release tarball itself still
omits `docs/`, so clean-host setup installed it from the repo for the unit's
`Documentation=` path), `/etc/pgrust/pgrust.env` mode `0640 root:postgres`,
`postgres` system account, PGDATA `/var/lib/pgrust` mode `0700
postgres:postgres`, `/run/pgrust` `0755`, `/var/log/pgrust` `0750`, hardening
GUCs from `deploy/security/postgresql.hardening.conf` and HBA from
`deploy/security/pg_hba.conf.template` (local peer + `hostssl` SCRAM, explicit
`hostnossl reject`), self-signed `server.crt`/`server.key` (`server.key` 0600).
Validation passed (`clean-host-validation.log`): release/docs readable and not
writable by `postgres`; root execution of both `postgres` and `initdb` refused
(exit 1, no `postmaster.pid`/target left); installed supervisor start produced
soft/hard `Max stack size 67092480` bytes (65520 KiB), `RUST_MIN_STACK=33554432`,
uid 997, GUCs `io_method=sync`, `max_stack_depth=60000kB`, `ssl=on`,
`password_encryption=scram-sha-256`, `listen_addresses=localhost`,
`data_checksums=on`; TCP `PGSSLMODE=require` + password authenticated with
`ssl=true version=TLSv1.3`; plaintext TCP rejected by `pg_hba.conf`
(`no encryption`) and wrong password rejected (`password authentication failed`);
`healthcheck.sh --json` healthy exit 0; `ss` showed loopback-only TCP
`127.0.0.1:5432`/`[::1]:5432` + unix socket in a `--network none` container
(no host ports); supervisor SIGTERM stop exit 0, PID file/socket gone, no
crash artifact.

### Supervisor live drill (`scripts/ops/supervisor_live_drill.sh`)

`scripts/ops/supervisor_live_drill.sh` is a reusable disposable live drill
(requires non-root, `--bin-dir`, `python3`; temp cluster with
`listen_addresses=''`, unix socket only, private work dir, `--check`/`--dry-run`,
`--evidence-dir`, `--keep`). Live run on the artifact passed **37 passed,
0 failed** (`logs/supervisor-live-drill.log`, raw case logs/artifacts under
`live-work/`):

- Normal start: PID file == supervisor PID, `current.log` symlink + timestamped
  run log readiness, `/proc` stack limit 67092480 bytes, `RUST_MIN_STACK=33554432`,
  non-root uid 997, SQL `pgrust 0.4-beta`, `io_method=sync`,
  `max_stack_depth=60000kB`, `data_checksums=on`, healthcheck JSON healthy;
  seeded committed row.
- SIGHUP forwarded (`forwarded SIGHUP`; server log `received SIGHUP, reloading
  configuration files`) with supervisor/server/PID unchanged and SQL alive.
- Graceful SIGTERM and SIGINT each exit 0, remove PID file/socket, write no
  crash artifact, and leave the committed row intact across restart.
- Real SIGKILL of the server process tree (top + generation) with
  `--restart-base-delay 1 --restart-max-delay 2 --max-restarts 3
  --restart-window 300 --stable-uptime 60`: four crashes produced four
  `crash-<UTC>-runN.json` + four ordered `crashes.jsonl` records with
  `exit_code=137`, `signal_number=9`, `signal_name=SIGKILL`, `uptime_seconds`,
  last/supervisor log paths, core pattern/ulimit/note fields, `command` with
  required GUCs; restart delays 1s/2s/2s and counts 1/2/3; committed row count
  recovered after every restart (2/3/4/5 rows); fourth crash recorded
  `will_restart:false`, `restart_delay_seconds:0`,
  `restart_reason:"max_restarts_exceeded"` and supervisor exited 1; a fresh
  supervisor recovered all 5 committed rows and stopped cleanly with no new
  crash artifact.
- Stale PID file (dead pid replaced with warning), live duplicate supervisor
  refused exit 2 without touching PID file/supervisor.log/child/DB, invalid
  PID file refused exit 2 without overwrite.
- Stop-timeout SIGKILL escalation with a stub server that ignores
  SIGTERM/SIGINT and forks a child: after `--stop-timeout 1`, supervisor sent
  SIGKILL to child + descendant, exited 0 with no crash artifact; graceful
  immediate exit with `--stop-timeout 47` left no orphan `sleep 47` process.
- Secret sentinel exported into the supervisor/server environment absent from
  all logs/crash artifacts.

Bugs fixed during the drill (no Rust changes):

1. `deploy/supervisor/pgrust-supervisor.sh`: duplicate supervisor previously
   overwrote `supervisor.pid`, truncated/clobbered `current.log` and wrote a
   crash artifact into a live instance before its child failed to bind. Now the
   PID file is atomically created only after checking for a live PID, stale
   files (dead PID) are removed with a log warning, invalid PID files and live
   duplicates exit 2 before any logs/artifacts/child start.
2. Stop-timeout SIGKILL previously killed only the top-level child pid (could
   orphan forked generations) and cancelling the stop timer orphaned its
   `sleep <timeout>` child. Now timeout kills the child and descendant tree
   (best effort `ps` walk) and the timer trap cancels/kills its sleep helper;
   graceful stops leave no timer sleep behind.

Offline stub tests: `scripts/ops/test_supervisor_live_drill.sh` (20 passed,
0 failed; bash 3.2 + shellcheck clean) cover help/dry-run/usage,
normal/SIGHUP, SIGTERM/SIGINT, clean exit 0, nonzero exit artifact,
SIGKILL backoff/budget, stop during backoff, stale/duplicate/invalid PID,
stop-timeout subtree kill and timer cleanup. Wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`.

### Real systemd PID1 drill

Privileged disposable container (`--privileged --cgroupns=host --network none
--tmpfs /run --tmpfs /run/lock --tmpfs /tmp --security-opt
seccomp=unconfined --security-opt apparmor=unconfined --stop-signal=SIGRTMIN+3
... /sbin/init`) booted systemd as PID 1 (`systemctl is-system-running =
running`, 0 failed units; `logs/systemd-analyze.log`,
`logs/systemd-live-validation.log`, `logs/systemd-journal.log`):

- `systemd-analyze verify /etc/systemd/system/pgrust.service` exit 0 with no
  diagnostics; `systemd-analyze security --offline=yes` overall exposure
  **4.1 OK** (with `MemoryDenyWriteExecute=false` expected for Gravity JIT).
- `systemctl enable --now pgrust`: active/running, journald capture, SQL over
  `/run/pgrust` peer and TCP TLSv1.3+SCRAM; plaintext/wrong-password negatives
  rejected; `systemctl show`/`/proc`: `User=postgres` uid 997, stack
  67092480/67092480 bytes, NOFILE 131072, core soft 0/hard unlimited (unit does
  not enable cores), `NoNewPrivs=1`, all capabilities zero,
  `Seccomp=2`, `Umask=0077`, `oom_score_adj=-500`, `TasksMax=65536`,
  `ProtectSystem=strict`, `ReadWritePaths=/var/lib/pgrust /var/log/pgrust
  /run/pgrust`, `WorkingDirectory=/var/lib/pgrust`, `Restart=on-failure`,
  `RestartSec=5s`, `StartLimitBurst=10`, `KillMode=mixed`, `KillSignal=SIGINT`
  (`2`), `RUST_MIN_STACK=33554432`; `/` read-only and write probes succeeded
  only in the three writable paths, failed in `/opt/pgrust`, `/etc/pgrust`,
  `/var/lib`, `/home`.
- `systemctl reload pgrust`: exit 0, MainPID unchanged, journal
  `received SIGHUP, reloading configuration files`.
- `kill -9` MainPID: systemd recorded `code=killed, status=9/KILL`, failed with
  `result 'signal'`, auto-restart scheduled after 5s (`NRestarts=1`,
  `ExecMainStatus=0`), WAL recovery ready, committed row intact.
- Bounded start limit: 9 more SIGKILLs reached restart counter 10/`Start
  request repeated too quickly` -> ActiveState=failed/SubState=failed
  (`Result=signal`, `NRestarts=10`); `systemctl reset-failed pgrust` +
  `systemctl start pgrust` recovered active/running with row intact.
- `systemctl stop pgrust`: journal `received fast shutdown request` ->
  `database system is shut down` -> `Deactivated successfully`; state
  inactive/dead, `ExecMainStatus=0`, MainPID 0, socket removed, no pgrust
  processes left. The known container-only journal note `Unit process ...
  remains running after unit stopped` appeared during SIGKILL recovery, but
  process-table/socket checks after each transition were clean (same benign
  container/systemd observation recorded in W63).

### Rollback and remaining gaps

- W180 changed only `deploy/supervisor/pgrust-supervisor.sh`, new
  `scripts/ops/supervisor_live_drill.sh` + `scripts/ops/test_supervisor_live_drill.sh`,
  `scripts/ci/verify-all.sh` (wiring) and docs. `deploy/systemd/*` and
  `deploy/security/*` templates were validated unchanged. Rollback is restoring
  the prior supervisor script (the new PID guard and descendant SIGKILL are
  backward compatible; keeping old artifacts/logs is safe). For release
  rollback use the normal §3/§12 backup + previous tree procedure; W180 did not
  exercise binary/format rollback (covered by W173/W174/W177).
- Not covered: production host/VM/real hardware boot, non-privileged systemd
  delegation/AppArmor/SELinux, x86_64 or hosted CI, hardware power loss/torn
  writes/fsync fault matrix, multi-node HA/quorum/fencing, native C extension
  isolation (no C extension ABI), scheduled long soak, and documentation
  packaging inside the release tarball (docs were installed from the repo into
  `/opt/pgrust/docs` for this drill). W184 closed the OOM-killer/cgroup memory
  pressure drill and container file-core capture gap (§14); kernel pipe/
  `systemd-coredump` capture remains blocked in-container and needs a host/VM.
  The supervisor PID guard only protects a shared PID file; separate data-dir
  locking remains pgrust's own `postmaster.pid` check.

## 14. W184 cgroup OOM memory-pressure and core capture live drill (2026-12-23)

Reusable `scripts/ops/oom_coredump_drill.sh` (root, disposable systemd host/
container only; `--help`/`--check`/`--dry-run`, `--unit`, `--bin-dir`,
`--psql`, `--healthcheck`, `--data-dir`, `--socket-dir`, `--port`, `--os-user`,
`--db-user`, `--db-name`, `--memory-max`, `--memory-high`, `--alloc-mb`,
`--timeout`, `--evidence-dir`, `--skip-guard`/`--skip-oom`/`--skip-core`) plus
offline `scripts/ops/test_oom_coredump_drill.sh` (**55 passed, 0 failed**, bash
3.2 + ShellCheck clean, wired into `verify-all.sh --lane script-dry-runs`).
Live run inside a privileged Ubuntu 24.04 arm64 systemd 255 container
(`--cgroupns=private --network none`, delegated `cpuset cpu io memory pids`,
private cgroupns root exposing `/system.slice/pgrust.service` memory.max/high/
swap.max/oom.group/memory.events) on the current W168 0.4-beta arm64 artifact
(`f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`; PG16 apt psql client used
only for drill SQL — the artifact's own psql works too): **48 passed, 0
failed**, exit 0. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/` (`README.md`,
`env.txt`, `live/`, `logs/`, validation scripts).

- **Cgroup/OOM feasibility:** cgroup v2 unified hierarchy was mounted
  read-write with all delegated controllers; `--cgroupns=private` gave the
  container its own cgroup root (no OrbStack VM-global cgroup writes),
  `memory.max`/`memory.high`/`memory.swap.max`/`memory.oom.group`/`memory.events`
  were writable and the unit cgroup enforced `MemoryMax=384M`,
  `MemorySwapMax=0`, `memory.high=max` (baseline fresh-cluster memory peak
  ~250 MB; 256M is too tight). `MemoryHigh=300M < MemoryMax=384M` was probed
  and caused kernel throttling (`memory.events high` 1,490+; SQL connection
  setup took 7–10 s; ~114 s to OOM) plus pgrust warning `Set MemoryHigh equal
  to MemoryMax or leave unset`; the drill rejects `--memory-high <
  --memory-max` and defaults to unset.
- **Default memory-pressure guard (no kernel OOM):** with the unit's default
  `pgrust.memory_cancel_threshold=90`, a 512 MB SQL allocation under
  `MemoryMax=384M` was cancelled by pgrust's memory watchdog at 90% of the
  cgroup limit with `ERROR: out of memory ... pgrust.memory_cancel_threshold
  canceled...` in 0.67 s; root and unit `memory.events oom_kill` did not
  increment, the unit stayed active with the same MainPID, and committed rows
  stayed intact (peak ~387 MB, below max).
- **Forced child-generation OOM:** with the drill-only GUC override
  `-c pgrust.memory_cancel_threshold=0` (delivered via a temporary
  `EnvironmentFile=` drop-in; removed at cleanup), a 512 MB query hit
  `MemoryMax=384M`: kernel OOM killed the server-generation child
  (unit `memory.events` `oom 0->1`, `oom_kill 0->1`, peak 402,644,992 bytes vs
  402,653,184 max), and the postmaster parent reinitialized a new generation
  under the same MainPID in **0.920 s** (systemd `A process of this unit has
  been killed by the OOM killer`, pgrust `server process ... terminated by
  signal 9`, `reinitializing`, WAL `automatic recovery` -> ready). With
  `OOMPolicy=continue`, systemd kept the unit active (MainPID unchanged,
  `NRestarts=0`); committed rows 1,2 survived and the open uncommitted
  transaction row (id 999) was absent.
- **Unit OOM bug fixed (`deploy/systemd/pgrust.service`):** with systemd's
  default `OOMPolicy=stop` for services, the same child-generation OOM made
  systemd enter `deactivating/stop-sigterm`, wait the full 90 s
  `TimeoutStopSec` (observed `State 'stop-sigterm' timed out. Killing.`), then
  SIGKILL + `RestartSec=5s` (~95 s outage) even though pgrust had already
  recovered internally in ~0.1 s. Added `OOMPolicy=continue` (with comment);
  MainPID death still triggers `Restart=on-failure`.
- **Forced whole-unit OOM group (`memory.oom.group=1`):** after arming the
  drill unit cgroup's `memory.oom.group=1`, the 512 MB query caused the kernel
  to kill all unit processes (root `memory.events oom_kill 6->9`,
  `oom_group_kill 1->2`; timeline captured unit `oom_kill`/`oom_group_kill`).
  systemd recorded `A process of this unit has been killed by the OOM killer`,
  `Main process exited, code=killed, status=9/KILL`, `Failed with result
  'signal'`, and restarted the unit after `RestartSec=5s`: new MainPID
  6680->8413 ready in **5.798 s**, `NRestarts 0->1`, new cgroup still
  `memory.max=402653184` with `memory.oom.group=0`. Committed rows 1,2,3
  survived (including the row committed just before the kill) and the open
  uncommitted row (id 998) was absent; WAL automatic recovery clean.
- **Core dump/`systemd-coredump`:** the container booted with
  `systemd-coredump` installed and its sysctl snippet set the VM-global
  OrbStack sysctls (`core_pattern=|...systemd-coredump...`,
  `fs.suid_dumpable=2`; W63 recorded defaults `core`, core_uses_pid=1,
  suid_dumpable=0). A SIGSEGV recovery attempt showed `systemd-coredump.socket`
  active and `coredumpctl` installed, but the kernel refused the pipe helper
  in container namespaces: `coredump: core_pattern handlers not supported in
  namespaces`, `format_corename failed, aborting core`; `coredumpctl list` ->
  `No coredumps found`, `/var/lib/systemd/coredump` empty. The sysctls were
  restored (`core`, 1, 0) and proved restored with a fresh container after
  removal (`logs/coredump-pipe-blocker.log`, `logs/sysctl-restore-*.log`); no
  coredump was faked. With restored file `core_pattern=core` and the drill
  `LimitCORE=infinity` drop-in, SIGSEGV MainPID (3 signal attempts, matching
  W63's transient first-signal observation) produced systemd `Main process
  exited, code=dumped, status=11/SEGV` / `Failed with result 'core-dump'` and
  `core.8413` in `/var/lib/pgrust`: ELF magic `7f454c46`, mode `0600`
  `postgres:postgres`, logical 99,483,385,856 bytes (~92.7 GiB) but only
  12,120 KiB allocated (sparse), head-4KiB SHA-256
  `c77020291c3f0bfbc2e6cfe5b749887e3d32b7a8f5809a515699d55c67bc2252`; `nobody`
  could not read it under 0700 PGDATA; removed immediately after metadata.
  Secret-env sentinel absent from journal/evidence; committed row survived;
  `pg_checksums --check` on the stopped cluster rc=0 (`Files scanned: 958`,
  `Blocks scanned: 2806`, `Bad checksums: 0`); restarted SQL OK; healthcheck
  `--json` exit 0 healthy; cleanup removed the drop-in/env and restored the
  baseline unit (`memory.max=max`, core soft 0/unlimited, no `core.*` files,
  rows intact).
- **Supervisor note:** `pgrust-supervisor.sh` has no cgroup/memory-limit
  mechanism; run it under the systemd unit drop-in above or a container
  `--memory`/cgroup v2 ceiling. W184 did not change the supervisor.
- **Remaining gaps:** single local arm64 container, not real host/VM/hardware
  boot or non-privileged systemd/AppArmor/SELinux; `systemd-coredump` kernel
  pipe capture blocked in container namespaces (file core verified);
  x86_64/hosted CI; multi-node HA/quorum/fencing; native C extension
  isolation; power-loss/torn writes/fsync matrix; long soak/scheduled drills.
  pgrust remains `v0.4-beta`.

## 15. W247 built-in HA leader-lease fencing

Opt-in HA data-plane fencing is driven by a supervisor-written lease file; HA
is off unless `pgrust.ha_lease_file` (PGC_POSTMASTER, default `''`) is a
non-empty absolute path. When set, startup requires `pgrust.instance_aux=on`
(fail closed), and `pgrust.ha_lease_safety_margin_ms` (PGC_POSTMASTER, default
`500`, range `0..60000`) is subtracted from the lease's remaining time before
local expiry.

Lease file schema (`pgrust-ha-lease-v1`, key=value lines, atomic owner-only
0600; symlinks/non-regular/group-or-other-accessible files and unknown,
duplicate, or missing fields are rejected fail-closed):

```
schema=pgrust-ha-lease-v1
term=<u64 >=1>
epoch=<u64 >=1>
role=primary|standby
leader=<[A-Za-z0-9._-]{1,128}>
renew_seq=<u64>
lease_ttl_ms=<u64 >0>
lease_remaining_ms=<u64 <= lease_ttl_ms>
updated_unix_ms=<i64>
```

The aux monitor polls the file every <=100ms. A new valid content with
`term >= stored_term`, `remaining_ms > margin`, and a fresh wall-clock
timestamp refreshes the monotonic deadline and updates stored term/epoch;
wall-clock age (`now_unix_ms - updated_unix_ms`) is subtracted from
`remaining_ms` before deriving the deadline, a timestamp >1 s in the future is
invalid, and `age >= remaining_ms` is expired immediately (W255 crash-restart
fix: a stale lease file left after power loss is not trusted for its old
`remaining_ms` when the process restarts with a reset monotonic clock). A wall
deadline is also checked on unchanged content so a frozen/suspended monotonic
clock cannot extend the lease; unchanged content otherwise does not extend the
deadline. Missing/invalid/unreadable files, `term < stored_term`,
`remaining_ms <= margin`, wall expiry, monotonic deadline expiry, or a
`role=standby` lease on a local primary mark the primary invalid and fence it: `fenced=true` is set and
persisted in `pgrust_instance_aux.state` (with the HA reason), existing
client/walsender sessions get SIGTERM, and new connections, statements, and
commit/prepare paths are rejected with SQLSTATE `57P03` and a message
containing `the database system is fenced`. A standby with a missing/invalid
lease stays readable in recovery, but promotion is refused. Renewals never
auto-unfence; the supervisor must write a valid primary lease and explicitly
`POST /v1/fence {"fenced":false,...}` (or start from clean unfenced state).
`/v1/status` and `/v1/role` report the lease `term` when HA is enabled;
`/v1/promote` with `expected_term` validates the fresh lease role/term/expiry
and returns 409 `term_mismatch` on failure. Production still requires a real
etcd/lease supervisor, watchdog, external fencing/STONITH design, and live
qualification; pgrust makes no production HA claim from this mechanism alone.

**W256 data-plane wall gate:** the published lease view includes both the
monotonic deadline and the wall deadline (`updated_unix_ms + remaining_ms -
safety_margin_ms`). Connection admission / statement / commit / prepare gates
check both against `pg_clock::mono_ms()` and `pg_clock::wall_us()/1000`, so a
wall-clock jump or frozen monotonic clock cannot leave a primary writable until
the next aux tick. Parser bounds: `lease_ttl_ms <= 3_600_000` and
`updated_unix_ms >= 0`. Stale primary leases now report their parsed term/epoch
in the fence reason (e.g. `HA lease expired (term=3 epoch=2)`); standby
`remaining=0` leases still report `term=null`.

## 16. W259 single-node support matrix and read-only preflight

Frozen single-node scope, baseline settings, unsupported features, and next
gates are in `docs/production/single-node-support-matrix.md`. Before starting
or cutting over a single-node service, run the read-only preflight:

```bash
scripts/ops/single_node_preflight.sh \
  --pgrust-dir /opt/pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --deploy-dir /path/to/repo/deploy \
  --backup-env /etc/pgrust/backup.env \
  --data-dir /var/lib/pgrust \
  --expected-owner postgres \
  --strict
```

The preflight never starts/stops or modifies the server or PGDATA, never
writes files, never sources or executes an env file, and never reads
table/WAL/catalog file contents. `--backup-env` is parsed line-by-line and
only file/secret ownership+mode metadata is checked (secret values and file
contents are never printed); active secret-value keys such as `PGPASSWORD`
fail. `--data-dir` checks metadata only (`PG_VERSION` major marker `18`,
`PGRUST_FORMAT` markers including `pg_compat_version=18.6`,
`global/pg_control` presence, signal files, active `pgrust.ha_lease_file`);
omit either optional input to receive a WARN, which `--strict` turns into
exit 1. `--json` emits a single machine-readable document; `--help` requires
no host environment. Exit codes: `0` no FAIL (no WARN under `--strict`), `1`
FAIL or strict WARN, `2` usage error.

**W265 `--online` read-only live check (opt-in):** adds one `psql -X -w -A
-t -F '|' -v ON_ERROR_STOP=1` read-only `SELECT` batch via the official
PostgreSQL 18 `psql` from `--pg-bin` (default host `/run/pgrust`, port 5432,
user `postgres`, db `postgres`; override with `$PGHOST`/`$PGPORT`/`$PGUSER`/
`$PGDATABASE` or `--online-host/-port/-user/-db`; never accepts a password on
the command line and never prints credentials) and records nine `online.*`
checks: connection, `version()` contains `PostgreSQL 18.6` + `pgrust
0.4-beta`, `server_version=18.6`/`server_version_num=180006`,
`server_encoding=UTF8` with zero non-UTF8 databases, `data_checksums=on`,
`pg_is_in_recovery()=false`, `io_method=sync`, `max_stack_depth=60000` or
`60000kB`, and `pgrust.ha_lease_file` unset. Example after the service is
running as the `postgres` service account:

```bash
runuser -u postgres -- /opt/pgrust/scripts/ops/single_node_preflight.sh \
  --pgrust-dir /opt/pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --backup-env /etc/pgrust/backup.env \
  --data-dir /var/lib/pgrust \
  --expected-owner postgres \
  --online
```

While the server runs with `--data-dir`, the only expected WARN is
`data_dir.running` (`postmaster.pid` present), so an online run uses normal
(non-`--strict`) exit status. **W265 correction:** pgrust `initdb` writes the
major-version marker `18` to `PG_VERSION` (not `18.6`; the 18.6 compatibility
version is in `PGRUST_FORMAT` `pg_compat_version=18.6`), matching
`scripts/ops/preflight_upgrade.sh`'s `EXPECTED_PG_VERSION_FILE_MAJOR=18`;
W259's preflight/docs previously expected `18.6` and W265 fixes that check
and its tests.

The preflight does **not** prove backup/restore/PITR success or RTO/RPO,
extension/table behavior, fsync/power-loss behavior, soak/OLTP results,
audit/signing, or HA/fencing readiness. Offline mode cannot verify server
encoding; `--online` verifies only the live baseline above (or use
`scripts/ops/preflight_upgrade.sh` for online upgrade checks). W260 updates `scripts/release/build_release.sh`
to stage `scripts/ops/`, `deploy/`, and `docs/runbooks/` in release tarballs
(recorded in `BUILD_INFO.json` `payload_dirs`/layout), so
`scripts/ops/single_node_preflight.sh` invoked from an unpacked tarball
resolves that tarball's `deploy/` by default (`--deploy-dir` still overrides).
Release tarballs still do **not** ship official PostgreSQL 18 backup/restore/
client tools; install official PG18 separately and pass `--pg-bin`. W261 and
W262 rebuilt and live-smoked real W260-layout tarballs locally on macOS arm64
and on Linux aarch64/x86_64 respectively
(`docs/release/release-artifact-validation.md` §13–§14); prebuilt
W157/W160/W166 tarballs still predate the payload, and no upload/hosted run
occurred. W263 audited an unpacked W262 tarball for standalone use
(`docs/release/release-artifact-validation.md` §15): all 29 packaged
`scripts/ops/test_*.sh` suites pass under Debian 12 (`mawk`), including
`test_preflight_upgrade.sh` (share fallback now checks `<root>/bin/share` before
repo shares) and `test_wal_archive_crypt.sh` (POSIX/mawk-compatible 64-hex
check); `deploy/ha/pgrust-ha.service` `Documentation=` references only the
packaged runbook; `deploy/monitoring/live_observability_drill.sh` requires
`--artifact-dir` or `PGRUST_ARTIFACT_DIR` for `--check`/`run` (no host-specific
default). Repo-only Python contract helpers (`scripts/ops/test_memory_views.py`,
`scripts/ops/test_monitoring_dashboards.py`, and one
`deploy/monitoring/tests/test_dashboards.py` case) emit explicit repo-only
SKIP/exit 77 (or `unittest` skip) when run from an unpacked tarball where
`docs/production/`, `scripts/replication/`, `scripts/ci/`, and `crates/` are
absent; they remain full checks in a repository checkout. Helpers/tests that
still consume those repo-only paths are not all standalone from the tarball.
W263 changed no package payload counts. The W261/W262 tarballs remain
historical records with pre-W263 payload files; W264 added the repo-only
standalone audit helper, fixed repo-only markdown links in packaged
runbooks, and rebuilt all three tarballs from clean `755441d3c7` so the
current macOS arm64 / Linux aarch64 / Linux x86_64 artifacts include the
W263/W264 payload fixes (`docs/release/release-artifact-validation.md`
§16: packaged smoke `SMOKE_OK`, preflight 22 PASS/2 WARN/0 FAIL, and
audit helper full 41/0 Linux aarch64, 41/0 Linux x86_64 emulated, static
12/0 macOS). Passing preflight is a prerequisite check, not production
certification; pgrust remains `v0.4-beta` and not recommended for
production.

**W265 live systemd drill (repo-only, disposable container):** the repo-only
`scripts/ci/single_node_systemd_drill.sh` (offline test
`scripts/ci/test_single_node_systemd_drill.sh` 74/0, wired into `verify-all.sh
--lane script-dry-runs`) executed the deployment shape above end-to-end
inside a privileged arm64 Debian 13 container with real systemd 257.13 PID1
(`--network none`, Docker marker): W264 Linux aarch64 tarball (SHA-256
`46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`, `build
755441d`) plus a W265 preflight overlay via `--preflight-script` and
`--replace-install` (the base image had a W238 fixture tree), with official
PostgreSQL 18.7 tools at `/usr/lib/postgresql/18/bin`. Result **18 PASS / 0
FAIL**: install to `/opt/pgrust`, `postgres` uid 999, PGDATA
0700, pgrust `initdb` (`PG_VERSION=18`, `PGRUST_FORMAT pg_compat_version=18.6`,
data checksums on), unit/env install (`systemd-analyze verify` ok), offline
preflight strict 37 PASS/0 WARN/0 FAIL, systemd start to SQL-ready 222 ms
(MainPID 1009; `LimitSTACK=67092480`, `LimitNOFILE=131072`, `TasksMax=65536`,
`OOMScoreAdjust=-500`, `Restart=on-failure`, `ProtectSystem=strict`), online
preflight 45 PASS / 1 expected WARN (`data_dir.running`) / 0 FAIL with 9/9
`online.*` PASS, heap 42 rows + pgrcolumnar 1,000 rows, official PG18
`backup_logical.sh --encrypt none` (6,179 B, 139 ms, mode 0600), native PG18
`restore_drill.sh` `RESTORE_DRILL_OK` (3,871 ms, tables=2), SIGHUP reload
(same MainPID), `kill -9` MainPID crash restart in 5,709 ms (`NRestarts=1`,
post-backup row persisted `items=43|946`), stop 39 ms + start 224 ms,
`pg_checksums --check` 1,257 files / 3,838 blocks / 5 columnar / 0 bad.
Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`
(`artifacts/pgrust-single-node-drill/report.json`, `logs/`). **Limits:** one
local privileged arm64 container run (not a real host/VM, not x86_64/hosted
CI); the W264 tarball is a pre-W265 payload (W265 preflight was overlaid, so
W264 tarballs do not contain W265 changes); restore is native PG18 logical
restore only (not into pgrust; no PITR/WAL archive or production RPO/RTO
claim); small fixture, no power-loss/fsync, workload/soak, HA/fencing,
signing, audit, or production-readiness proof.
