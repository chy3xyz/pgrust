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
  `scripts/ops/` (W3).
- **Upgrade / on-disk format policy and migration tooling:** W7; columnar
  v0.3 → v0.4 requires dump/restore (see `README.md`).
- **Security baseline / TLS / pg_hba templates:** W4 (`docs/security/`,
  `deploy/security/`).
- **Metrics, alerts, health-check automation:** W5 (`deploy/monitoring/`).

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

- pgrust supports `UTF8` and `SQL_ASCII` server encodings; use `UTF8`.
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
  (`LogsDirectory=`), and `/run/pgrust` (`RuntimeDirectory=`), drops to
  `postgres:postgres`, sets `RUST_MIN_STACK=33554432`, `LimitSTACK=65520K`,
  `LimitNOFILE=131072`, `TasksMax=65536`, `OOMScoreAdjust=-500`, and passes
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
- `LimitNOFILE=131072` covers roughly 1,900 sessions at pgrust's ~68 fds/session
  reservation (162 sessions reserve ~10,962). Raise via a drop-in for larger
  `max_connections`; also verify `fs.nr_open`/`fs.file-max` and host memory.
- `systemctl reload pgrust` sends SIGHUP (`ExecReload=`) to reload
  `postgresql.conf`/`pg_hba.conf` and SIGHUP-scoped GUCs without restarting.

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
- The supervisor writes its own PID to `PGRUST_PID_FILE` and removes it on
  clean exit. Stop it with `kill -TERM "$(cat /run/pgrust/supervisor.pid)"`
  (or SIGINT when running in the foreground); it forwards the signal to the
  server and waits. If the child ignores the signal, it sends SIGKILL after
  `PGRUST_STOP_TIMEOUT`.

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
- Configuration errors exit 2 before starting the child.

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

**systemd:** add a drop-in and restart the unit:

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
`/proc/sys/kernel/core_pattern` in each crash JSON.

**Kernel/host:**

- Linux: inspect `/proc/sys/kernel/core_pattern`.
  - A path pattern (e.g. `core`, `/var/lib/pgrust/core.%p`) writes a file
    relative to the crashed process cwd or absolute; ensure the directory is
    writable by `postgres` and has free space. Supervisor also checks common
    `core*` candidates in `PGDATA` and cwd and records `core_candidates`.
  - A pipe pattern (`|/usr/lib/systemd/systemd-coredump ...`) delegates to a
    helper; use `coredumpctl list pgrust` / `coredumpctl info <pid>` where
    systemd-coredump is installed. Make the pattern persistent via
    `/etc/sysctl.d/` or the distro's systemd-coredump configuration.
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
  waits up to `PGRUST_STOP_TIMEOUT` (default 90s), then SIGKILLs the child.
  It exits 0 without writing a crash artifact.
- **Direct/manual:** `kill -INT <postmaster pid>` is pgrust's fast shutdown
  (same as Ctrl-C; safe). Prefer systemd or the supervisor PID file so the
  restart logic is notified. Avoid `kill -9` except as a last resort; it
  leaves crash recovery for the next start and can leave stale socket/lock
  files if processes remain.
- Verify the process and socket are gone before maintenance/upgrade; do not
  start a second server on the same data directory/port.

## 9. Health checks

There is no built-in HTTP health endpoint; use SQL over the Unix socket (or
configured listener) plus process/log checks:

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

# Listeners / sockets (Linux)
ss -ltnp | grep ':5432'
ss -lx | grep '.s.PGSQL.5432'
```

Also monitor: recent crash artifacts (`ls -lt <artifact-dir>/crash-*.json`),
log error patterns, disk space/inodes on `PGDATA` and log dirs (`df -h`,
`df -i`), fd/thread counts on Linux (`ls /proc/<pid>/fd | wc -l`,
`grep Threads /proc/<pid>/status`), and repeated internal restart messages in
logs. W5 adds metrics/alerts on top of these signals.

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
  authentication/TLS errors (once W4 templates are applied).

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

## 12. Backup and upgrade handoff

- **Backup/restore/PITR:** follow `docs/runbooks/backup-restore-pitr.md` and
  the tooling under `scripts/ops/` (W3). Take and verify a backup before every
  binary/config/format change; run periodic restore drills and record RTO/RPO.
  pgrust does not ship native `pg_dump`/`pg_restore`/`pg_basebackup`/
  `pg_upgrade`/`pg_checksums`; use PostgreSQL 18 client tools where the backup
  runbook specifies.
- **Upgrade:** stop gracefully, back up, install the new release tree alongside
  the old one (keep rollback), verify `postgres --version` and `share/`, start,
  then run health checks (§9) and watch logs. Test upgrades on a copy first.
  On-disk/WAL/columnar format compatibility and migration tooling are owned by
  W7; v0.3 columnar tables require dump/restore into v0.4 (`README.md`).
- **Rollback:** stop, restore the previous binary tree, and if any on-disk
  format change occurred restore the matching verified backup; never downgrade
  in place against a newer data directory without format guidance.
