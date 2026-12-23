# Real systemd lifecycle + core-dump live results (W63)

Status: W63 deliverable (2026-12-22). Live Linux **aarch64** Docker run of the
`deploy/systemd/pgrust.service` unit under **real systemd PID 1**, plus
file-based core-dump capture under systemd and `pgrust-supervisor.sh`.
pgrust remains `v0.4-beta`; this is a local container drill, not a production
certification. No Rust source was changed.

## Environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T09:00Z–09:17Z |
| Host | macOS Darwin 27.2.0 arm64, Docker 29.8.2 (Docker Desktop/OrbStack Linux VM) |
| Container kernel | `Linux ... 7.2.12-orbstack-00394-gbecdd6130068 #1 SMP PREEMPT ... aarch64 GNU/Linux` |
| Container image | Built from `ubuntu:24.04` + `apt-get install systemd systemd-sysv dbus dbus-user-session procps iproute2 util-linux ca-certificates`; systemd **255 (255.4-1ubuntu8.19)** |
| Container mode | `--privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock --tmpfs /tmp --security-opt seccomp=unconfined --security-opt apparmor=unconfined --stop-signal=SIGRTMIN+3 ... /sbin/init` |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/` (full-profile fast build); `postgres` SHA-256 `d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851` |
| pgrust versions | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, `initdb (pgrust) 18.6`, `psql (PostgreSQL) 18.6 (pgrust)` |
| Repo base | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w63-systemd-core`, branch `swarm/w63-systemd-core`, base `530e8aac48da4e52af76f768589f3539ee72409b` |
| Container paths | `/opt/pgrust/bin/{postgres,initdb,psql}` + `/opt/pgrust/bin/share`, `/etc/systemd/system/pgrust.service`, `/etc/pgrust/pgrust.env`, `/var/lib/pgrust`, `/run/pgrust`, `/var/log/pgrust` |
| Kernel core settings | `/proc/sys/kernel/core_pattern` = `core`, `/proc/sys/kernel/core_uses_pid` = `1`, `/proc/sys/fs/suid_dumpable` = `0` |

Real systemd boot was **not blocked** by this Docker Desktop setup: the base
`ubuntu:24.04` image simply did not include systemd until installed, then PID 1
`/sbin/init` reached `systemctl is-system-running` = `running` with 0 failed
units. No host VM/real-host systemd boot was available here.

## Exact commands

Container image/start (host):

```bash
docker run -d --name w63-sd-build ubuntu:24.04 sleep infinity
docker exec w63-sd-build bash -c '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends systemd systemd-sysv \
    dbus dbus-user-session procps iproute2 util-linux ca-certificates
'
docker commit w63-sd-build w63-systemd-ubuntu:latest
docker rm -f w63-sd-build w63-sd-probe

docker run -d --name w63-sd --privileged --cgroupns=host \
  --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
  --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
  --stop-signal=SIGRTMIN+3 w63-systemd-ubuntu:latest /sbin/init
# systemctl is-system-running -> running; 0 loaded failed units

# Install account, layout, pgrust binaries/share, unit, env example
docker exec w63-sd bash -c '
  groupadd --system postgres
  useradd --system --gid postgres --home-dir /var/lib/pgrust --shell /usr/sbin/nologin postgres
  install -d -m 0755 /opt/pgrust/bin /etc/pgrust
  install -d -m 0700 -o postgres -g postgres /var/lib/pgrust
  install -d -m 0755 -o postgres -g postgres /run/pgrust /var/log/pgrust
'
docker cp <artifact>/postgres w63-sd:/opt/pgrust/bin/postgres
docker cp <artifact>/initdb   w63-sd:/opt/pgrust/bin/initdb
docker cp <artifact>/psql     w63-sd:/opt/pgrust/bin/psql
docker cp <artifact>/share    w63-sd:/opt/pgrust/bin/share
docker cp deploy/systemd/pgrust.service w63-sd:/etc/systemd/system/pgrust.service
docker cp deploy/systemd/pgrust.env.example w63-sd:/etc/pgrust/pgrust.env
docker exec w63-sd bash -c '
  chmod 0755 /opt/pgrust/bin/{postgres,initdb,psql}
  chmod 0640 /etc/pgrust/pgrust.env; chown root:postgres /etc/pgrust/pgrust.env
  chown -R root:root /opt/pgrust; chmod -R go-w /opt/pgrust
  su -s /bin/bash postgres -c "PGRUST_PGSHAREDIR=/opt/pgrust/bin/share /opt/pgrust/bin/initdb -D /var/lib/pgrust --no-locale --encoding UTF8 -U postgres"
  systemd-analyze verify /etc/systemd/system/pgrust.service
  systemctl daemon-reload
  systemctl enable --now pgrust
'
```

Runtime/client checks:

```bash
docker exec w63-sd bash -c '
  systemctl status pgrust --no-pager
  journalctl -u pgrust --no-pager
  systemctl show pgrust -p MainPID,ActiveState,SubState,ExecMainStatus,NRestarts,LimitSTACK,LimitNOFILE,LimitCORE,TasksMax,OOMScoreAdjust,ProtectSystem,ReadWritePaths
  PID=$(systemctl show -p MainPID --value pgrust)
  grep -E "Max stack size|Max open files|Max core file size" /proc/$PID/limits
  grep -E "^(Uid|Gid|Umask|NoNewPrivs|Cap|Seccomp)" /proc/$PID/status
  tr "\0" "\n" < /proc/$PID/environ | sort
  cat /proc/$PID/oom_score_adj
  grep -E " / |/var/lib/pgrust|/var/log/pgrust|/run/pgrust|/tmp|/home|/root" /proc/$PID/mountinfo
'
printf "select version(); select current_setting('io_method'), current_setting('max_stack_depth'), current_setting('unix_socket_directories');\n" |
  docker exec -i w63-sd su -s /bin/bash postgres -c \
  "/opt/pgrust/bin/psql -h /run/pgrust -U postgres -d postgres -At"
```

## Live results

| # | Check | Result | Evidence |
|---|---|---|---|
| 1 | Real systemd PID 1 boot in Docker | **PASS** | `/proc/1/comm` = `systemd`; `systemctl is-system-running` = `running`; 0 failed units. |
| 2 | `systemd-analyze verify` of unit (pre/post edit) | **PASS** | exit 0, no diagnostics. |
| 3 | Enable/start unit, journald logs, psql | **PASS** | `ActiveState=active/SubState=running`, MainPID 196 (child generation 198); journald lines `pgrust[198]: ... database system is ready to accept connections`; journal fields `SYSLOG_IDENTIFIER=pgrust`, `_SYSTEMD_UNIT=pgrust.service`, `_TRANSPORT=stdout`; psql returned `PostgreSQL 18.6 (pgrust 0.4-beta) ...`, `sync|60000kB|/run/pgrust`; timezone query/set `America/New_York` worked from `/opt/pgrust/bin/share/timezone`. |
| 4 | Runtime limits, env, privileges, cgroup, sandbox | **PASS** | See evidence below: stack `67092480` (65520 KiB) soft+hard, NOFILE `131072`, default core soft `0`/hard `unlimited`; `RUST_MIN_STACK=33554432`; CapEff/CapBnd 0; `NoNewPrivs=1`; `Umask=0077`; `oom_score_adj=-500`; cgroup `pids.max=65536`; `/` mount `ro` with read-write bind mounts only for `/var/lib/pgrust`, `/var/log/pgrust`, `/run/pgrust`; private `/tmp`, hidden `/home`/`/root`; sandbox probe writes OK only to the three writable paths and fails on `/opt/pgrust`, `/etc/pgrust`, `/var/lib`, `/home`. `systemd-analyze security`: overall exposure `4.1 OK`. |
| 5 | `systemctl reload pgrust` (SIGHUP) | **PASS** | exit 0; MainPID unchanged; journal `received SIGHUP, reloading configuration files`. |
| 6 | `systemctl restart pgrust` | **PASS** | exit 0; MainPID 196 -> 427; journal `received fast shutdown request` -> `shutting down` -> `Stopped` -> `Started`; `ExecMainStatus=0`; seeded `w63_probe` row survived. |
| 7 | `kill -9` MainPID -> `Restart=on-failure` | **PASS** | 1s later `ActiveState=activating/SubState=auto-restart`, `MainPID=0`, `ExecMainStatus=9`; journal `Main process exited, code=killed, status=9/KILL`, `Failed with result 'signal'`; after `RestartSec=5s`, journal `Scheduled restart job, restart counter is at 1`, new MainPID 529, `NRestarts=1`; WAL recovery logs (`database system was not properly shut down; automatic recovery in progress`, redo, checkpoint, ready); row `1|before-restart` intact. |
| 8 | `systemctl stop pgrust` (SIGINT) | **PASS** | exit 0; journal `received fast shutdown request` -> `shutting down` -> `Deactivated successfully`; `ActiveState=inactive/SubState=dead`, `MainPID=0`, `ExecMainStatus=0`; `/run/pgrust` removed; no pgrust processes left; no restart. |
| 9 | Crash-loop `StartLimit` + `reset-failed` | **PASS** | Repeated `kill -9` MainPID: restarts 1..9 succeeded at 5s cadence; on kill #10 unit entered `ActiveState=failed/SubState=failed`, `Result=signal`, journal `Start request repeated too quickly` / `Failed to start pgrust.service`; `systemctl reset-failed pgrust && systemctl start pgrust` recovered (`active/running`, `NRestarts=0`, recovery logs). |
| 10 | `PGRUST_EXTRA_OPTS` from `/etc/pgrust/pgrust.env` | **PASS** | Set `PGRUST_EXTRA_OPTS=-c port=55453 -c listen_addresses=127.0.0.1`; after restart `/proc/<pid>/cmdline` had both args, `/run/pgrust/.s.PGSQL.55453` existed and psql on port 55453 returned `1`. |
| 11 | Core capture with §7 drop-in only on original unit | **FAIL (gap fixed)** | `LimitCORE=infinity` drop-in made `/proc/<pid>/limits` unlimited/unlimited, but with original cwd `/` and `ProtectSystem=strict` the default `core_pattern=core` had nowhere writable to write `/core.<pid>`; SIGSEGV exited `code=killed, status=11/SEGV` and **no core file** appeared. |
| 12 | Core capture after `WorkingDirectory=/var/lib/pgrust` fix | **PASS** | `LimitCORE=infinity` drop-in only; SIGSEGV MainPID -> systemd `Main process exited, code=dumped, status=11/SEGV`, `Failed with result 'core-dump'`; core `/var/lib/pgrust/core.1525` created mode `0600` `postgres:postgres`, ELF magic `7f 45 4c 46`, logical size `99,484,557,312` bytes (~93 GiB), `26,432` 512-byte blocks (~13 MiB sparse), systemd restarted after 5s (`NRestarts=1`), data `1|before-restart` intact. |
| 13 | Supervisor core discovery + crash JSON | **PASS** | Supervisor run with `PGRUST_CORE_ULIMIT=unlimited`, cwd `/var/lib/pgrust`; child limits `Max core file size unlimited/unlimited`, stack 65520 KiB; SIGSEGV child -> crash JSON `exit_code=139`, `signal=SIGSEGV`, `core_ulimit:"unlimited"`, `core_pattern:"core"`, `core_pattern_type:"file"`, `core_candidates:"/var/lib/pgrust/core.1956,./core.1956"`; core file `core.1956` present; restart 1s later; later SIGTERM clean exit 0, PID file removed, no processes. |
| 14 | `systemd-coredump` pipe / `coredumpctl` | **SKIP (blocker)** | Container `core_pattern` is `core` and is a VM-global sysctl shared across Docker containers; container image did not include `systemd-coredump`, and changing `core_pattern` could affect other containers on the same Docker Desktop VM. See host/VM plan below. |
| 15 | `bash -n` + ShellCheck on supervisor script | **PASS** | `bash -n` exit 0; ShellCheck 0.12.0 exit 0. Script unchanged (no bug found). |

### Selected evidence

Unit start/status and journald:

```text
● pgrust.service - pgrust PostgreSQL-compatible database server
     Loaded: loaded (/etc/systemd/system/pgrust.service; enabled; preset: enabled)
     Active: active (running) since Tue 2026-12-22 09:01:59 UTC; 3s ago
   Main PID: 196 (postgres)
      Tasks: 47 (limit: 65536)
     CGroup: .../system.slice/pgrust.service
             ├─196 /opt/pgrust/bin/postgres -D /var/lib/pgrust -c io_method=sync -c max_stack_depth=60000 -c unix_socket_directories=/run/pgrust
             └─198 /opt/pgrust/bin/postgres -D /var/lib/pgrust -c io_method=sync -c max_stack_depth=60000 -c unix_socket_directories=/run/pgrust

Dec 22 09:01:59 ... pgrust[198]: 2026-12-22 09:01:59.409 GMT [198] LOG:  starting pgrust 0.4-beta (PostgreSQL 18.6 compatible)
Dec 22 09:01:59 ... pgrust[198]: 2026-12-22 09:01:59.409 GMT [198] LOG:  listening on Unix socket "/run/pgrust/.s.PGSQL.5432"
Dec 22 09:01:59 ... pgrust[198]: 2026-12-22 09:01:59.436 GMT [198] LOG:  database system is ready to accept connections
```

Process limits/status/cgroup/sandbox:

```text
Max stack size            67092480             67092480             bytes
Max open files            131072               131072               files
Max core file size        0                    unlimited            bytes   # default; unlimited/unlimited with LimitCORE=infinity
Uid: 997  Gid: 997  Umask: 0077  NoNewPrivs: 1  Seccomp: 2
CapInh/CapPrm/CapEff/CapBnd/CapAmb: 0000000000000000
oom_score_adj: -500
cgroup pids.max=65536 pids.current=47
environment: PGDATA=/var/lib/pgrust PGRUST_BIN=/opt/pgrust/bin/postgres
  PGRUST_PGSHAREDIR=/opt/pgrust/bin/share PGRUST_SOCKET_DIR=/run/pgrust
  PGRUST_LOG_DIR=/var/log/pgrust RUST_MIN_STACK=33554432
mountinfo: / ro ; /var/lib/pgrust rw ; /var/log/pgrust rw ; /run/pgrust rw ;
  /tmp systemd-private-... ; /home and /root inaccessible tmpfs
sandbox probe:
WRITE_OK /var/lib/pgrust/.w63
WRITE_OK /var/log/pgrust/.w63
WRITE_OK /run/pgrust/.w63
WRITE_FAIL /opt/pgrust/.w63
WRITE_FAIL /etc/pgrust/.w63
WRITE_FAIL /var/lib/.w63
WRITE_FAIL /home/.w63
systemd-analyze security: Overall exposure level for pgrust.service: 4.1 OK :-)
```

SIGKILL auto-restart:

```text
09:03:50 systemd[1]: pgrust.service: Main process exited, code=killed, status=9/KILL
09:03:50 systemd[1]: pgrust.service: Failed with result 'signal'.
09:03:56 systemd[1]: pgrust.service: Scheduled restart job, restart counter is at 1.
09:03:56 systemd[1]: Started pgrust.service - pgrust PostgreSQL-compatible database server.
09:03:56 pgrust[530]: ... database system was not properly shut down; automatic recovery in progress
09:03:56 pgrust[530]: ... database system is ready to accept connections
# after restart: MainPID=529 NRestarts=1 ExecMainStatus=0 ActiveState=active
```

Start-limit exhaustion (after repeated SIGKILLs; unit had no LimitCORE drop-in):

```text
09:16:24 systemd[1]: pgrust.service: Scheduled restart job, restart counter is at 10.
09:16:24 systemd[1]: pgrust.service: Start request repeated too quickly.
09:16:24 systemd[1]: pgrust.service: Failed with result 'signal'.
09:16:24 systemd[1]: Failed to start pgrust.service - pgrust PostgreSQL-compatible database server.
# Result=signal NRestarts=10 ExecMainStatus=9 ActiveState=failed SubState=failed
# systemctl reset-failed pgrust && systemctl start pgrust -> active/running, NRestarts=0
```

Core dump with updated unit (`LimitCORE=infinity` drop-in only):

```text
09:12:42 systemd[1]: pgrust.service: Main process exited, code=dumped, status=11/SEGV
09:12:42 systemd[1]: pgrust.service: Failed with result 'core-dump'.
# core stat: /var/lib/pgrust/core.1525 size=99484557312 blocks=26432 block_size=512 mode=600 owner=postgres:postgres
# ELF magic: 7f 45 4c 46
# psql after restart: 1|before-restart ; pg_postmaster_start_time()=2026-12-22 09:12:47.820632+00
```

Supervisor core crash JSON excerpt (`crash-20261222T091427Z-run1.json`):

```json
{
  "child_pid": 1956,
  "exit_code": 139,
  "signal_number": 11,
  "signal_name": "SIGSEGV",
  "core_ulimit": "unlimited",
  "core_pattern": "core",
  "core_pattern_type": "file",
  "core_candidates": "/var/lib/pgrust/core.1956,./core.1956",
  "will_restart": true,
  "restart_delay_seconds": 1,
  "restarts_in_window": 1,
  "max_restarts": 2,
  "restart_reason": "crash_restart"
}
```

### Environment observations / benign caveats

- `systemctl show -p LimitCORE` printed `LimitCORE=infinity` even while the
  actual `/proc/<pid>/limits` soft limit was `0` (hard `unlimited`) on a fresh
  unit. Always check `/proc/<pid>/limits` (or the drop-in applied) when
  enabling core dumps. The runbook was updated with this warning.
- During SIGKILL/SIGSEGV recovery systemd sometimes logged `Unit process <pid>
  (postgres) remains running after unit stopped` after sending SIGKILL to the
  child generation. Process-table checks after each restart showed no leftover
  old processes; this appears to be a container/systemd cgroup-view timing
  message in this privileged Docker setup, not an orphan. Check with `pgrep`
  on a real host.
- In manual crash probes, a SIGSEGV sent immediately after a fresh start
  occasionally returned `kill` status 0 without immediate exit; repeating the
  signal (or a later attempt) produced the expected exit `11/SEGV` and core.
  This was not isolated to a unit/script defect (no Rust source changes were
  made); operators should confirm process exit (`kill -0`) when drilling crash
  capture manually. Systemd and supervisor handling of every actual exit was
  correct.
- `Documentation=file:/opt/pgrust/docs/runbooks/operations.md` in the unit
  points at a docs path not installed by the release tarball layout in §2;
  harmless for execution, noted for packaging follow-up.

## Bugs found and repo changes

1. **`deploy/systemd/pgrust.service` — file-based core dumps had no writable
   cwd.** With `ProtectSystem=strict`, `/` is read-only; the documented
   `LimitCORE=infinity` drop-in alone produced no core for the default
   `core_pattern=core` because the process cwd was `/`. Added
   `WorkingDirectory=/var/lib/pgrust` (the writable `StateDirectory`, also
   PGDATA by default) plus a comment; verified the drop-in-only core test then
   wrote `/var/lib/pgrust/core.<pid>`.
2. **`docs/runbooks/operations.md` §7/§3** — clarified that the unit does not
   set `LimitCORE` and that systemd's default soft core limit in this test was
   off (verify `/proc/<pid>/limits`, not just `systemctl show`), that file core
   patterns resolve relative to cwd and need `WorkingDirectory`/`ReadWritePaths`
   under `ProtectSystem=strict`, that the supervisor only scans default
   `core`/`core.<pid>` candidates, and that pgrust cores can be very
   large/sparse (~93 GiB logical / ~13 MiB sparse here) and delay restart.
   Updated §3 unit behavior to mention `WorkingDirectory=/var/lib/pgrust`.
3. **`deploy/supervisor/pgrust-supervisor.sh`** — no bug found; no change.
   Verified `PGRUST_CORE_ULIMIT=unlimited` applies to child limits and
   `core_candidates` discovers the actual `$PGDATA/core.<pid>` file.

`deploy/systemd/pgrust.env.example` needed no change.

## Blockers / still NEEDS-VERIFICATION

- **`systemd-coredump`/pipe core capture (`coredumpctl`):** not executed here
  because `core_pattern` is VM-global in Docker Desktop and changing it could
  affect other containers; `systemd-coredump` package was not installed in the
  test image. File-based cores (`core` + `core_uses_pid=1`) are proven.
- **Non-privileged / real-host systemd:** this container used `--privileged`,
  `--cgroupns=host`, `seccomp=unconfined`, `apparmor=unconfined` to let systemd
  boot in Docker. Real host systemd/AppArmor/SELinux/container cgroup
  delegation and distro kernel configs still need validation.
- **OOM killer / cgroup memory limit:** `OOMScoreAdjust=-500` was verified in
  `/proc/<pid>/oom_score_adj`, and SIGKILL recovery was proven, but no cgroup
  memory pressure/OOM kill drill was run (container had no cgroup memory limit
  set). `TasksMax=65536` verified in cgroup `pids.max`.
- **journald persistence/rotation and host disk pressure:** this container used
  volatile `/run/log/journal`; persistent journald retention/rotation and
  large-core disk impact remain host checks.
- **Startup failure modes** (bad config/port conflict/missing PGDATA) and
  `systemctl reload` under a realistic changed config were not exhaustively
  drilled; normal reload was verified.
- **Production posture:** single fast-profile build, arm64, one local
  container; not x86_64/release/full soak/qualification. pgrust remains
  `v0.4-beta`.

## Recommended host/VM verification plan

Run on a disposable Linux VM (Ubuntu 24.04+/Debian 13, systemd ≥ 255) after
the container drill:

```bash
# 1. Install unit/user/layout/initdb as in docs/runbooks/operations.md §2/§3.
sudo systemd-analyze verify /etc/systemd/system/pgrust.service
sudo systemctl daemon-reload && sudo systemctl enable --now pgrust
systemctl status pgrust --no-pager
journalctl -u pgrust -f

# 2. Verify real host isolation/limits/cgroup
PID=$(systemctl show -p MainPID --value pgrust)
grep -E 'Max stack size|Max open files|Max core file size' /proc/$PID/limits
cat /proc/$PID/oom_score_adj
systemctl status pgrust --no-pager   # Tasks limit 65536, cgroup path

# 3. Lifecycle (graceful restart/stop, SIGKILL auto-restart, start-limit)
sudo systemctl restart pgrust
sudo kill -9 "$(systemctl show -p MainPID --value pgrust)"
journalctl -u pgrust --since '2 minutes ago' | tail -40
sudo systemctl stop pgrust
sudo systemctl reset-failed pgrust

# 4. File-core path (if host core_pattern is a path, e.g. 'core')
sudo systemctl edit pgrust    # [Service] LimitCORE=infinity (WorkingDirectory already set)
sudo systemctl daemon-reload && sudo systemctl restart pgrust
grep 'Max core' /proc/$(systemctl show -p MainPID --value pgrust)/limits
sudo kill -s SEGV "$(systemctl show -p MainPID --value pgrust)"
ls -lh /var/lib/pgrust/core.* ; journalctl -u pgrust -n 30 --no-pager
# remove the LimitCORE drop-in and verify /proc limit returns to soft 0

# 5. systemd-coredump pipe path on the VM
sudo apt-get install -y systemd-coredump   # or distro equivalent
cat /proc/sys/kernel/core_pattern
# If not already piped, set persistently and apply:
#   /etc/sysctl.d/50-pgrust-coredump.conf:
#   kernel.core_pattern=|/usr/lib/systemd/systemd-coredump %P %u %g %s %t %c %h
sudo sysctl --system
sudo systemctl restart pgrust
sudo kill -s SEGV "$(systemctl show -p MainPID --value pgrust)"
coredumpctl list pgrust
coredumpctl info --no-pager "$(coredumpctl list --no-legend pgrust | tail -1 | awk '{print $5}')"
# confirm storage/compression/retention under /var/lib/systemd/coredump and disk headroom
```

For production, keep core capture opt-in and space-bounded (finite
`LimitCORE`, `systemd-coredump` storage limits, or `ProcessSizeMax`/
`ExternalSizeMax` tuning) because pgrust's large reserved address space makes
core images very large/sparse and writes can delay restart; monitor PGDATA and
coredump filesystem usage. If PGDATA is relocated from `/var/lib/pgrust`, add
a matching `WorkingDirectory=`/`ReadWritePaths=` drop-in.

## Cleanup

The test container (`w63-sd`), committed test image (`w63-systemd-ubuntu`),
in-container clusters, logs, sockets, crash artifact dirs and all `core.*`
files were removed after capturing the evidence above. Only repository doc/unit
changes were committed; no Rust source or other files were touched.

---

## W180 update (2026-12-23): clean-host real systemd 255 re-validation

W180 revalidated `deploy/systemd/pgrust.service` unchanged under real systemd
255.4-1ubuntu8.19 PID 1 in a fresh privileged `--network none` Ubuntu 24.04
arm64 container installed with the W168 pgrust 0.4-beta arm64 artifact
(`f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`) and the
`deploy/security` hardening templates (TLSv1.3 + SCRAM, local peer socket).

- `systemd-analyze verify /etc/systemd/system/pgrust.service` exit 0 with no
  diagnostics; `systemd-analyze security --offline=yes` **4.1 OK**
  (`MemoryDenyWriteExecute=false` intentional for Gravity JIT).
- `systemctl enable --now pgrust`: active/running, journald capture; uid 997
  `postgres`, stack 67092480/67092480 bytes, NOFILE 131072, core soft 0/hard
  unlimited, NoNewPrivs=1, all caps zero, Seccomp=2, UMask=0077,
  oom_score_adj=-500, TasksMax=65536, ProtectSystem=strict with writable
  probes only `/var/lib/pgrust`, `/var/log/pgrust`, `/run/pgrust` (denied
  `/opt/pgrust`, `/etc/pgrust`, `/var/lib`, `/home`), Restart=on-failure/
  RestartSec=5s/StartLimitBurst=10/KillMode=mixed/KillSignal=SIGINT;
  `RUST_MIN_STACK=33554432`; SQL/TLSv1.3+SCRAM positive, plaintext TCP and
  wrong password rejected.
- `systemctl reload pgrust`: exit 0, MainPID unchanged, journal `received
  SIGHUP, reloading configuration files`.
- `kill -9` MainPID -> `code=killed, status=9/KILL`/result `signal`, restart
  after 5s (`NRestarts=1`, `ExecMainStatus=0`), WAL recovery, committed row
  intact. Nine additional SIGKILLs hit StartLimit (restart counter 10,
  `Start request repeated too quickly`, ActiveState=failed/SubState=failed,
  `NRestarts=10`, `Result=signal`); `systemctl reset-failed pgrust` +
  `systemctl start pgrust` recovered active/running with the row intact.
- `systemctl stop pgrust`: `received fast shutdown request` ->
  `database system is shut down` -> `Deactivated successfully`; inactive/dead,
  `ExecMainStatus=0`, MainPID 0, socket removed, no pgrust processes left.
  The same benign container journal note `Unit process ... remains running
  after unit stopped` seen in W63 appeared during SIGKILL recovery; process
  table/socket checks after transitions were clean.

No unit/env/security template change was required. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/` (`logs/
systemd-analyze.log`, `logs/systemd-live-validation.log`,
`logs/systemd-journal.log`, `systemd-live-validation.sh`, `README.md`);
details/commands/limitations in `docs/runbooks/operations.md` §13. Remaining:
real host/VM/ non-privileged systemd/AppArmor/SELinux, x86_64/hosted CI,
OOM-killer/cgroup memory pressure, power loss/torn writes, systemd-coredump
pipe capture (file-core in W63), local-container-only single host, HA/fencing
and native extension isolation.

---

## W184 update (2026-12-23): cgroup-v2 OOM memory pressure + core capture

W184 ran `scripts/ops/oom_coredump_drill.sh` (**48 passed, 0 failed**) in a
fresh privileged Ubuntu 24.04 arm64 container with systemd 255.4 PID 1 and
`--cgroupns=private --network none`, using the same W168 pgrust 0.4-beta arm64
artifact (`f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`) and clean-host
layout (`/opt/pgrust`, postgres uid 996 here, PG16 apt psql client for SQL).
The private cgroup namespace exposed a writable delegated cgroup v2 memory
controller (`cpuset cpu io memory pids`), `/system.slice/pgrust.service`
`memory.max/high/swap.max/oom.group/memory.events`, with no VM-global cgroup
writes.

- Bounded drop-in: `MemoryMax=384M` (fresh-cluster status peak ~250 MB; 256M
  is tight), `MemorySwapMax=0`, `memory.high=max` (default unset).
  `MemoryHigh=300M < MemoryMax=384M` was probed and rejected by the drill:
  pgrust warned `Set MemoryHigh equal to MemoryMax` and the kernel throttled
  (`memory.events high` 1,490+, 7–10 s SQL connect, ~114 s to reach OOM).
- Default pressure guard: a 512 MB SQL allocation under `MemoryMax=384M` and
  default `pgrust.memory_cancel_threshold=90` was cancelled with SQL
  `ERROR: out of memory ... memory_cancel_threshold canceled` in 0.67 s, no
  `oom_kill` increment, same MainPID, committed rows intact.
- Forced child-generation OOM (`pgrust.memory_cancel_threshold=0` drill
  override): kernel killed the server-generation child (unit `memory.events`
  `oom 0->1`, `oom_kill 0->1`, peak 402,644,992 / max 402,653,184 bytes); the
  postmaster parent reinitialized a new generation in **0.920 s** under the
  same MainPID; systemd logged the OOM notice; pgrust logged signal 9 child
  termination, `reinitializing`, WAL `automatic recovery`, ready. Committed
  rows 1,2 survived; open uncommitted row id 999 absent.
- Real unit fix: with systemd's default `OOMPolicy=stop`, that child OOM made
  systemd enter `deactivating/stop-sigterm`, wait the full 90 s
  `TimeoutStopSec` (`State 'stop-sigterm' timed out. Killing.`), then SIGKILL
  + 5 s `RestartSec` (~95 s outage) even though pgrust recovered internally.
  `deploy/systemd/pgrust.service` now sets `OOMPolicy=continue`, keeping the
  unit active for internal generation recovery while MainPID death still
  triggers `Restart=on-failure`.
- Forced whole-unit cgroup OOM (`memory.oom.group=1`): root `memory.events`
  `oom_kill 6->9`, `oom_group_kill 1->2`; systemd recorded
  `Main process exited, code=killed, status=9/KILL` / `Failed with result
  'signal'` and restarted MainPID 6680->8413, ready in **5.798 s**,
  `NRestarts 0->1`; new cgroup still `memory.max=402653184`,
  `memory.oom.group=0`. Committed rows 1,2,3 survived; uncommitted id 998
  absent; WAL recovery clean.
- Coredump: the container installed `systemd-coredump`; its sysctl snippet
  changed shared OrbStack VM-global sysctls to pipe `systemd-coredump`
  (`fs.suid_dumpable=2`), but the kernel refused the pipe helper in container
  namespaces (`coredump: core_pattern handlers not supported in namespaces` /
  `format_corename failed, aborting core`), so `coredumpctl list` was empty
  and `/var/lib/systemd/coredump` empty — exact blocker recorded, not faked.
  Sysctls were restored (`core`, `core_uses_pid=1`, `suid_dumpable=0`) and
  proved via a fresh container after removal. File-core path (restored
  `core_pattern=core`, drill `LimitCORE=infinity`): SIGSEGV MainPID (3 signal
  attempts) -> `code=dumped, status=11/SEGV` / `Failed with result
  'core-dump'`; `/var/lib/pgrust/core.8413`, ELF `7f454c46`, mode `0600`
  `postgres:postgres`, logical 99,483,385,856 bytes / 12,120 KiB allocated
  (sparse), head-4KiB SHA-256
  `c77020291c3f0bfbc2e6cfe5b749887e3d32b7a8f5809a515699d55c67bc2252`; unreadable
  by `nobody`; removed after metadata; secret sentinel absent; committed row
  survived; offline `pg_checksums --check` rc 0 (`Files scanned: 958`,
  `Blocks scanned: 2806`, `Bad checksums: 0`); restarted SQL OK; healthcheck
  healthy; cleanup restored baseline unit (`memory.max=max`, core soft 0).
- `systemd-analyze verify` exit 0 and `systemd-analyze security --offline=yes`
  **4.1 OK** on the updated unit. New reusable drill
  `scripts/ops/oom_coredump_drill.sh` + 55-case offline
  `scripts/ops/test_oom_coredump_drill.sh` (wired into `script-dry-runs`).
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/`
  (`README.md`, `env.txt`, `live/`, `logs/`); details in
  `docs/runbooks/operations.md` §14. Remaining: real host/VM and
  non-privileged systemd/AppArmor/SELinux, kernel pipe/systemd-coredump
  capture (blocked in container namespaces), x86_64/hosted CI, power loss/fsync,
  multi-node HA/fencing, native extension isolation and long soak.
