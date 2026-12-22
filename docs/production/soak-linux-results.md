# Linux connection and memory soak results (W45, aarch64 fast-profile)

Status: local Linux aarch64 **short-run** validation, 2026-12-22 (Phase 2 W45).
This is the first Linux connection-scale and memory soak evidence for pgrust,
using the prebuilt `fast-profile` artifacts from
[`linux-build-live-results.md`](linux-build-live-results.md) inside a
`rust:1.96-bookworm` container. It is **not** a 24–72h soak, **not** a
dedicated-host benchmark, and **not** a release/full-feature Linux
distribution measurement.

**Follow-up (W64):** [`connection-memory-analysis.md`](connection-memory-analysis.md)
breaks down the ~2.3 MB/conn floor measured here (90% Hearth warm-pool
retained pages, 9% thread stacks) and measures `PGRUST_POOL_IDLE_TAIL=1` /
mimalloc reductions on the same artifact/config; read it before quoting or
tuning these numbers.

**5k mitigation follow-up (W66):** [`idletail-5k-results.md`](idletail-5k-results.md)
validates `PGRUST_POOL_IDLE_TAIL=1` at 5k on the full fast-profile artifact:
**1.238 MB/conn** at 5k idle and **1.246 MB/conn** at 5k idle + 64 active
(W45 defaults 2.308/2.331 MB/conn), zero errors/timeouts/cancels, and
`PGRUST_ALLOCATOR=mimalloc` at **1.128 MB/conn** 5k idle; a new
`scripts/soak/reactivation_latency.py` probe found no measurable reactivation
latency regression under idletail. Target ≤1 MB/conn still not met.

**W123 default-on follow-up:** `PGRUST_POOL_IDLE_TAIL` is now default ON for
Linux Hearth (`=0`/`false`/`off` explicit opt-out; non-Linux default off;
mimalloc ignores it). On a current fast-profile artifact (W123) default-on vs
explicit `=0` measured **1.150 vs 1.961 MB/conn** at 1k idle (**1.246 vs
2.507** at 5k idle, **1.264 vs 2.334** at 5k+64 active), all with 0 errors/
timeouts/cancels and full connection counts; reactivation probes show no
consistent regression within shared-VM noise; `PGRUST_ALLOCATOR=mimalloc`
reproduced **1.130 MB/conn** at 5k idle and `PGRUST_POOL_PEAK_RELEASE=1` did
not improve default-on (1.273). The ≤1 MB/conn target remains **NOT met**
(+0.15–0.26 MB/conn over), and the 24–72h soak remains open. Exact commands and
legs are in `docs/production/idletail-5k-results.md`.

**W128 follow-up:** per-session context/cache/TLS trimming on the current
branch base (`e1139df7bc`) measured **1.0826 / 1.2031 / 1.2088 MB/conn**
RSS/PSS at 1k idle / 5k idle / 5k+64 active versus same-base HEAD control
**1.1571 / 1.2821 / 1.2750** (−0.075 / −0.079 / −0.066 MB/conn), all 0
errors/timeouts/cancels; 5k opt-out `PGRUST_POOL_IDLE_TAIL=0` measured
**2.0530** (final default saves 0.850). `pgrust: memctx` context forest fell
413,704 → 330,624 B/conn and backend thread stack VMAs 192 → 188 KiB/conn.
≤1 MB/conn still **not met** (+0.083–0.209 MB/conn); interleaved latency probes
show no consistent regression, 24–72h soak remains open. Details in the W128
section of [`idletail-5k-results.md`](idletail-5k-results.md).

All three clean legs kept the server alive with zero client errors, zero
admission-queue timeouts, zero server errors and zero query cancels, reached
their full connection targets (1,000 / 5,000 / 5,064) on Linux, and produced
PSS alongside RSS. The harness thresholds nevertheless **FAIL** for memory and
slope on every leg: steady warmed memory is **1.89–2.33 MB/connection**
(1.89 MB/conn at 1k, **2.31 MB/conn at 5k idle**), so the ≤1 MB/connection
target in `docs/production/GOALS.md` is **not met**. Short-run slope numbers
are dominated by the connection-burst transient and cannot resolve a long-term
RSS creep; the 24–72h stability gate remains open.

## Environment and build

| Item | Value |
|---|---|
| Host | macOS arm64 Darwin 27.2.0, Apple M5 Max (`Mac17,6`), 18 CPUs, 48 GiB RAM; Docker 29.8.2 |
| Container kernel / OS | `Linux w45-linux-soak 7.2.12-orbstack-00394-gbecdd6130068 #1 SMP PREEMPT Thu Oct 22 22:17:17 UTC 2026 aarch64 GNU/Linux`; Debian GNU/Linux 12 (bookworm), glibc 2.36-9+deb12u14, bash 5.2.15 |
| Container image | `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`) |
| Container resources | 18 CPUs (`cpu.max=max 100000`), Docker VM `MemTotal` 32,880,040 kB (~31.36 GiB) + 33 GiB swap, `memory.max=max` (no container memory limit), THP `always [madvise] never`, `vm.overcommit_memory=1`, `vm.swappiness=20` |
| Container user | unprivileged `soak` (uid 1000, no capabilities); `initdb` refuses root |
| Server binaries | `/artifacts` read-only mount of `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/`: `postgres` SHA-256 `0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038`, `initdb` `fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906`, `psql` `cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26`, staged `share/` |
| Server build | pgrust `0.4-beta` (`PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`); W42 `fast-profile` (optimized release-family, `lto=false`, `strip=false`, default features only; not `release`/full dist; includes debug info) |
| Client tools | Official PostgreSQL 18.7 from PGDG bookworm: `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg12+5)`, `pgbench (PostgreSQL) 18.7 (Debian 18.7-1.pgdg12+5)`; Python 3.11.2; pgrust's `psql` was available but the sampler/workload used PG18.7 tools via `--pg-bin /usr/lib/postgresql/18/bin` (bookworm's `postgresql-client-18` lacks `pgbench`; it was extracted from the `postgresql-18` `.deb` to `/usr/lib/postgresql/18/bin/pgbench`) |
| Server limits | `ulimit -n 1048576`, `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `PGRUST_PGSHAREDIR=/artifacts/share`, `PGRUST_TZDIR=/artifacts/share/timezone` |
| Client limits | `ulimit -n 65536` (5k sockets + headroom), `ulimit -u 128559` |
| Sysctls | Container netns set via `docker --sysctl`: `net.core.somaxconn=8192`, `net.ipv4.tcp_max_syn_backlog=8192` (defaults observed: 4096/2048), `net.ipv4.ip_local_port_range=10000 65000`; VM-global: `kernel.threads-max=257118`, `kernel.pid_max=4194304`, `vm.max_map_count=1048576`, `fs.nr_open=2147483584`, `fs.file-max=9223372036854775807` |
| Server config | Fresh disposable cluster per leg, `initdb --no-locale --encoding UTF8 -U postgres -A trust`; `port=55432`, `listen_addresses=127.0.0.1`, `max_connections=6000`, `shared_buffers=16MB`, `io_method=sync`, `max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`; defaults for `max_active_queries=0`, `connection_queue_size=0`, `idle_passivate_timeout=60s`, `superuser_reserved_connections=3`, `reserved_connections=0` |
| Shared-host caveat | Other swarm containers were running on the same 18-CPU Docker VM (`w48-full-build` observed at ~1140% CPU before/during the early runs, then `w49-sqlregress`/`w50-iso` later). Active-workload tps/latency are therefore **not** isolated performance baselines. |

### Container setup and fd-limit finding

The first container was created with `--ulimit nofile=65536:65536` and the
server was started with the same `ulimit -n 65536`. It failed at startup before
accepting any client:

```text
WARNING:  the open file limit leaves 10 file descriptors per session when all 6078 sessions are busy
FATAL:  AcquireExternalFD, for epoll_create1, failed: Too many open files
LOG:  database system is shut down
```

pgrust runs the whole server in one process with one fd table; its fd budget
reserves 5 setup fds per child session plus an equal per-session cache share
(48 `FD_MINFREE` + 10 `NUM_RESERVED_FDS` for no warning) across
`max_connections` + auxiliary sessions. At `max_connections=6000` (~6,078
sessions), 65,536 fds is too small to boot. Recreating the container with
`--ulimit nofile=1048576:1048576` and starting the server with
`ulimit -n 1048576` booted cleanly with no per-session fd warning. This is a
documentation/tuning correction for pgrust soak runs, not a Rust source change.

### Exact commands

```bash
# Container (second, working attempt; first attempt used nofile=65536 and failed above).
docker run -d --name w45-linux-soak --hostname w45-linux-soak \
  --ulimit nofile=1048576:1048576 \
  --sysctl net.core.somaxconn=8192 \
  --sysctl net.ipv4.tcp_max_syn_backlog=8192 \
  --sysctl "net.ipv4.ip_local_port_range=10000 65000" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile:/artifacts:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w45-linux-soak:/repo:ro \
  -w /repo rust:1.96-bookworm sleep infinity

# Client tools inside the container (PGDG PostgreSQL 18 repo).
docker exec w45-linux-soak bash -c '
  set -e
  apt-get update -qq
  apt-get install -y --no-install-recommends ca-certificates curl gnupg
  install -d /usr/share/postgresql-common/pgdg
  curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" > /etc/apt/sources.list.d/pgdg.list
  apt-get update -qq
  apt-get install -y --no-install-recommends postgresql-client-18
  cd /tmp && apt-get download postgresql-18
  mkdir -p pgextract && dpkg-deb -x postgresql-18_*.deb pgextract
  install -m 0755 pgextract/usr/lib/postgresql/18/bin/pgbench /usr/lib/postgresql/18/bin/pgbench
  rm -rf pgextract postgresql-18_*.deb
  useradd -m -s /bin/bash soak
'

# Fresh disposable cluster per leg (1k-idle, 5k-idle, 5k-idle-64a-45s).
docker exec --user soak w45-linux-soak bash -c '
  set -euo pipefail
  ulimit -n 1048576
  ulimit -s 65520
  export PGRUST_PGSHAREDIR=/artifacts/share PGRUST_TZDIR=/artifacts/share/timezone
  rm -rf /tmp/w45/data /tmp/w45/legs/<LEG>
  mkdir -p /tmp/w45/legs/<LEG>
  /artifacts/initdb -D /tmp/w45/data --no-locale --encoding UTF8 -U postgres -A trust \
    > /tmp/w45/legs/<LEG>/initdb.log 2>&1
'
docker exec -d --user soak w45-linux-soak bash -c '
  ulimit -n 1048576
  ulimit -s 65520
  export RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR=/artifacts/share PGRUST_TZDIR=/artifacts/share/timezone
  exec /artifacts/postgres -D /tmp/w45/data \
    -c port=55432 -c listen_addresses=127.0.0.1 -c unix_socket_directories=/tmp/w45 \
    -c max_connections=6000 -c shared_buffers=16MB -c io_method=sync -c max_stack_depth=60000 \
    -c log_connections=off -c log_disconnections=off \
    > /tmp/w45/legs/<LEG>/server.log 2>&1
'
# Wait until /artifacts/psql -h 127.0.0.1 -p 55432 -U postgres -d postgres -c "SELECT 1" succeeds.

# 1k idle clean leg (hold 30s, sample 2s).
docker exec --user soak w45-linux-soak bash -c '
  ulimit -n 65536
  cd /repo
  timeout 120 bash scripts/soak/connection_soak.sh \
    --host 127.0.0.1 --port 55432 --user postgres --db postgres \
    --idle-conns 1000 --hold-seconds 30 --sample-interval 2 --jobs 8 \
    --pgrep-pattern "postgres -D /tmp/w45/data" \
    --data-dir /tmp/w45/data --server-log /tmp/w45/legs/1k-idle/server.log \
    --pg-bin /usr/lib/postgresql/18/bin \
    --output-dir /tmp/w45/legs/1k-idle/soak
'

# 5k idle clean leg (required minimum: 5k held 60-90s; hold 75s, sample 2s).
docker exec --user soak w45-linux-soak bash -c '
  ulimit -n 65536
  cd /repo
  timeout 150 bash scripts/soak/connection_soak.sh \
    --host 127.0.0.1 --port 55432 --user postgres --db postgres \
    --idle-conns 5000 --hold-seconds 75 --sample-interval 2 --jobs 8 \
    --pgrep-pattern "postgres -D /tmp/w45/data" \
    --data-dir /tmp/w45/data --server-log /tmp/w45/legs/5k-idle/server.log \
    --pg-bin /usr/lib/postgresql/18/bin \
    --output-dir /tmp/w45/legs/5k-idle/soak
'

# 5k idle + 64 active read-only clients (hold 45s, sample 2s).
docker exec --user soak w45-linux-soak bash -c '
  ulimit -n 65536
  cd /repo
  timeout 120 bash scripts/soak/connection_soak.sh \
    --host 127.0.0.1 --port 55432 --user postgres --db postgres \
    --idle-conns 5000 --active-conns 64 --active-query "SELECT 1;" \
    --hold-seconds 45 --sample-interval 2 --jobs 8 \
    --pgrep-pattern "postgres -D /tmp/w45/data" \
    --data-dir /tmp/w45/data --server-log /tmp/w45/legs/5k-idle-64a-45s/server.log \
    --pg-bin /usr/lib/postgresql/18/bin \
    --output-dir /tmp/w45/legs/5k-idle-64a-45s/soak
'
```

`--pgrep-pattern "postgres -D /tmp/w45/data"` sums the crash-supervisor parent
and the server child (`server_processes=2`) and excludes client/sampler
processes. Each leg's `samples.csv`, `summary.json`, `run-meta.json`, `logs/`
and workload scripts were produced under `/tmp/w45/legs/<LEG>/soak/`.

## Results

All “MB” values below follow the harness/analyzer convention (KiB / 1024,
i.e. MiB); PSS is from `/proc/<pid>/smaps_rollup` summed over the supervisor
and server child. Steady values are hold-phase medians; end is the `post`
sample after stopping the driver's clients. Fresh `initdb` and server start
were used for every leg so baselines are cold processes with no retained
memory from previous legs.

| Leg (hold, sample) | Baseline RSS / PSS (MB) | Peak RSS / PSS (MB) | Hold-median RSS / PSS (MB) | End RSS / PSS (MB) | Steady MB/conn RSS / PSS | Peak MB/conn RSS | Threads base→hold→post | Connections | Errors / timeouts / cancels | Analyzer slope MB/h (R², points) |
|---|---|---|---|---|---|---|---|---|---|---|
| 1k idle (30s, 2s) | 435.8 / 379.8 | 3166.3 / 3109.5 | 2325.1 / 2268.3 | 1923.0 / 1866.3 | **1.889 / 1.889** | 2.731 | 49→1049→49 | 1000 idle, full by ~2s | 0 / 0 / 0 | 6609.3 (0.0011, 16) FAIL |
| 5k idle (75s, 2s) | 425.1 / 371.9 | 14205.0 / 14150.9 | 11967.1 / 11916.5 | 10771.1 / 10741.9 | **2.308 / 2.309** | 2.756 | 49→5049→49 | 5000 idle, full by ~3s | 0 / 0 / 0 | 11194.2 (0.0013, 39) FAIL |
| 5k idle + 64 active (45s, 2s) | 424.8 / 396.2 | 14356.8 / 14313.8 | 12227.9 / 12198.3 | 10708.2 / 10679.4 | **2.331 / 2.331** | 2.751 | 49→5113→49 | 5064 total (5000 idle + 64 active), full by ~4s | 0 / 0 / 0 | 89994.4 (0.0191, 24) FAIL |

Additional per-leg details:

- **All legs**: `server_alive=1`, `activity_ok=1`, `admission_stats_ok=1`,
  `sampler_errors_total=0`, `server_errors_total=0`, `query_cancels_total=0`,
  `conns_admission_waiting=0`; server log contained 17 startup/watchdog lines
  with no `ERROR`/`FATAL`/`PANIC`/cancel lines during the soak; data directory
  stayed at ~39,616–39,696 kB with no workload growth. The only `FATAL` lines
  observed were expected `terminating connection due to administrator command`
  during later clean shutdown.
- **Connections/threads**: thread count is exactly baseline workers + one per
  connection (`49 + 1000 = 1049`, `49 + 5000 = 5049`, `49 + 5064 = 5113`).
  Ramp reached target in 2–4s; pgbench reported initial connection times:
  1k idle 205.5 ms, 5k idle 2052.0 ms, active 64 clients 20.4 ms (the active
  leg's idle-client connections were also complete by the 4s sample).
- **Client workload summaries**: 1k idle 6,000 tx, 0 failed, avg latency
  5006.5 ms, 199.7 tps; 5k idle 75,000 tx, 0 failed, avg latency 5046.4 ms,
  990.8 tps; 64 active `SELECT 1;` clients 32,650,476 tx, 0 failed, avg
  latency 0.088 ms, 725,863 tps (combined, on the shared VM — informational
  only, not a benchmark baseline). The active leg's idle pgbench log flushed
  only its banner before the driver stopped children (3s grace vs ~2s 5k
  connect time; active pgbench summary is complete).
- **Peak memory vs host/container**: peak server-tree RSS was 14.70 GB
  (14,701,408 kB, ~14.0 GiB) on the 5k+64 active leg, ~47% of the Docker VM's
  31.36 GiB RAM with no container memory limit and 33 GiB swap; the pgrust
  memory watchdog was armed at `limit=32109 MB` (90% tier ~28.9 GB, 95%
  tier ~30.5 GB) and logged no pressure/cancel events. No OOM, no swap
  concern and no connection refusals occurred.
- **Burst transient vs plateau**: peak RSS occurs 2–7s into the burst (e.g.
  5k idle: 14.55 GB at elapsed 7s) and settles to ~12.22–12.35 GB by ~20s
  (~15% drop) with ±0.5–1% fluctuations and no monotonic rise over the
  remaining hold. The analyzer's full-hold slope includes this burst step
  inside the `hold` phase, so its huge slope and low R² are short-run
  artifacts plus noise; loaded-tail fits over these 30–75s windows are also
  non-monotonic/noisy and cannot distinguish a real long-term leak from
  allocator/page transients. This is why the slope check remains FAIL and is
  not evidence either way for the unresolved soak RSS-creep marker.
- **PSS confirmation**: PSS tracks RSS within ~44–64 MB of shared pages at
  5k (e.g. 5k idle steady 11916.5 vs 11967.1 MB; steady delta/MB per conn
  2.309 PSS vs 2.308 RSS), so the per-connection floor is not a
  shared-page double-count artifact. At 1k the steady PSS and RSS per-conn
  deltas are both 1.889 MB/conn.
- **Non-linear scaling 1k → 5k**: 5k steady delta is ~11.5 GB vs ~1.89 GB at
  1k (5× connections would linearly predict ~9.45 GB), i.e. +~0.42 MB/conn
  (~22%) higher warmed floor at 5k. The mechanism is not root-caused here
  (candidate areas: per-thread allocator/heap pages, stack-committed pages,
  shared L2/cache adoption, fixed structures; needs `pgrust: memctx`/census
  or allocator instrumentation on a longer run).
- **Post-disconnect retention**: the immediate `post` sample still shows
  large retained RSS (5k idle 10.77 GB, 5k+64 10.71 GB vs 12.2–12.5 GB steady;
  1k 1.92 GB vs 2.33 GB). A manual idle check ~34s after the 5k idle run
  ended showed the server tree down to RSS 581,924 kB / PSS 551,815 kB at 49
  threads, so most allocator/page memory is reclaimed over tens of seconds
  after clients disconnect. This is why each leg starts a fresh server; a
  single long run should record post-disconnect time series separately.
- **Warmed floor only**: the generated idle script queries `SELECT 1;` then
  `\sleep 5`, resetting `idle_passivate_timeout=60s` every ~5s. These numbers
  are therefore the **warmed** floor, not the passivated floor.

## Target verdict

- **≤1 MB/connection target: NOT MET.** Clean Linux fast-profile runs measure
  **1.889 MB/conn** at 1k idle, **2.308 MB/conn** at 5k idle and **2.331
  MB/conn** at 5k idle + 64 active on steady RSS and PSS (~1.9–2.3× the
  target), with peak-delta 2.73–2.76 MB/conn. With W123 default-on idletail
  the artifact improved to **1.150 / 1.246 / 1.264 MB/conn**; W128 further
  measured **1.0826 / 1.2031 / 1.2088 MB/conn** against same-base HEAD
  **1.1571 / 1.2821 / 1.2750** (−0.075 / −0.079 / −0.066), still **+0.083**
  at 1k and **+0.203 / +0.209 MB/conn** over target at 5k / 5k+64. Report
  this as a measured gap, not a pass; do not raise `--max-mb-per-conn` to
  make it green.
- **5k connection liveness on Linux: confirmed for these short legs.** 5,000
  idle and 5,000+64 active connections were accepted on one server process
  (one thread per connection), alive, with zero client/server errors, zero
  queue timeouts and zero cancels. This is not the full D4 gate: 5k idle is
  not equivalent to an active/OLTP workload, and the tps@64 flat-within-5%
  from 0 to 5k idle comparison was not measured.
- **24–72h stability / RSS creep: still open.** Holds were 30–75s; no claim
  about hourly leak rate or 72h stability can be made from these runs.

## Harness issues found and fixed in this worktree

1. **Transient `pgrep` matches corrupted process count and blanked Linux
   PSS** in `scripts/soak/connection_soak.sh` (`collect_server_pids`).
   - Before fix: a 1k idle run reported `server_processes=3` with a changing
     extra PID (`6194;6205;6429`) that had already exited by the following
     `ps -p ... -o command=` check (`cmd` empty). It was accepted as a server
     process; in `sample_server_procs` the vanished PID had no readable
     `/proc/<pid>/smaps_rollup`, which set `pss_available=0` and cleared
     `pss_kb` for **every** sample. `soak_report.py` then printed `PSS not
     available in CSV (macOS or unreadable smaps_rollup); RSS only` on
     Linux.
   - Fix: skip matches whose `ps` command is empty (transient/exited wrapper
     or command-substitution subshell) and skip `pgrep`/`ps` command lines.
     Existing filters for `connection_soak.sh`, `pgbench` and `psql` remain.
   - Re-test: same leg after fix reports `server_processes=2` (supervisor +
     server child), `pss_kb` populated in every sample and `baseline/peak/
     end.pss_kb` in `summary.json`; the “PSS not available” note disappears.
     All three clean legs above were run with the fixed script.
2. **Server fd-limit tuning guidance was wrong for pgrust 5k** in the script
   `--help`/tuning notes and
   [`soak-and-connection-testing.md`](soak-and-connection-testing.md):
   `ulimit -n >= target+256` / `65536` is a client-side figure; pgrust's
   single-process fd table needs much more at `max_connections=6000`. Updated
   the notes/docs to distinguish client vs server fd limits, document the
   observed `AcquireExternalFD ... Too many open files` startup FATAL at
   65,536, and recommend ~>=384k (1,048,576 used and verified clean) for 6k
   `max_connections`.
3. **Not changed (documented limitations)**: `soak_report.py` full-hold
   slope still includes the burst transition for short holds (existing W27
   methodology note; the honest FAIL stays); `summary.json` reports PSS for
   baseline/peak/end only, so steady PSS here was read from `samples.csv`;
   the 3s `stop_children` grace can miss the idle pgbench summary when 5k
   clients connect in ~2s and the hold is short (seen in the 45s active leg).

## Comparison to macOS short results

Baseline data is [`soak-live-results.md`](soak-live-results.md) (macOS arm64
dev/debug build `bd3510b`, 20s holds, RSS only, full supervisor+child tree):

| Platform / build | Leg | Steady MB/conn | Peak MB/conn | Baseline RSS | Notes |
|---|---|---|---|---|---|
| macOS arm64 debug (W27) | 100 idle, 20s | 1.906 | 1.920 | 273.2 MB | RSS only, no PSS |
| macOS arm64 debug (W27) | 300 idle, 20s | 1.812 | 1.827 | 273.5 MB | RSS only, no PSS |
| macOS arm64 debug (W27) | 100 idle + 16 active, 20s | 1.880 | 1.912 | 273.2 MB | RSS only, no PSS |
| Linux aarch64 fast-profile (W45) | 1k idle, 30s | 1.889 | 2.731 | 435.8 MB | PSS 1.889 MB/conn steady |
| Linux aarch64 fast-profile (W45) | 5k idle, 75s | 2.308 | 2.756 | 425.1 MB | PSS 2.309 MB/conn steady |
| Linux aarch64 fast-profile (W45) | 5k idle + 64 active, 45s | 2.331 | 2.751 | 424.8 MB | PSS 2.331 MB/conn steady |

Both platforms exceed the ≤1 MB/connection target by roughly 1.8–2.3× on
steady warmed memory. Linux fast-profile is similar to macOS debug at 1k
(1.89 vs ~1.81–1.91 MB/conn) and ~20–27% higher at 5k, while peak-delta
MB/conn is higher on Linux (2.73–2.76 vs 1.83–1.92) because of the larger
connection-burst peak. These are not like-for-like comparisons: macOS numbers
are debug-profile build/RSS-only/no PSS, Linux numbers are fast-profile/summed
PSS+supervisor+child, allocator differs by platform (server log reports
Hearth on Linux aarch64/x86_64 vs mimalloc elsewhere), baseline RSS is higher
on Linux (425–436 MB vs 273 MB), and hold lengths/config/host differ. The
historical Linux D4 note in `connection-scaling.md` (~6 MB/conn, measurement
notes absent from this checkout) is not directly reproduced here; this
fast-profile/defaults/`max_connections=6000`/`shared_buffers=16MB` short run
measures ~2.3 MB/conn warmed at 5k, still far above target.

## Limitations

- **Short runs**: 30s, 45s and 75s holds only; not 24–72h, no slow-drift or
  passivation-cycle evidence. The analyzer slope FAIL is expected on these
  windows and does not quantify long-term creep.
- **Host sleep caveat**: host macOS maintenance sleep occurred during an
  earlier 30s 5k+64-active attempt: container guest timestamps showed the run
  took 35s (05:16:39–05:17:14 guest) while the host shell command exceeded
  180s, host `ps` showed >10m elapsed, and guest wall time resumed later.
  That attempt was discarded and the active leg was repeated cleanly (guest
  05:58:14–05:59:04, 50s; host wall 51s). Always compare host wall time with
  container uptime/log timestamps before calling a run slow.
- **Shared container/VM**: OrbStack Docker VM with other swarm containers
  active (concurrent builds/tests), loopback TCP clients and server on the
  same host, no cgroup memory/CPU limit, VM swap 33 GiB, THP madvise. Not a
  dedicated or bare-metal Linux host; active tps/latency are informational.
- **Build/profile**: W42 `fast-profile` default-feature binaries (optimized
  but not `release`/`main_main full` dist; debug info present; no PGO/LTO or
  strip); not the Linux x86_64 target, not a packaged release tarball. macOS
  comparison is a debug-profile build. Do not quote these as release/Linux
  distribution numbers.
- **5k idle is not active/OLTP**: the active leg used only 64 clients running
  one trivial read-only `SELECT 1;`; no writes, joins, sort/hash memory
  pressure, transaction churn, reconnect storm, admission gate
  (`max_active_queries=0`), connection queue (`connection_queue_size=0`), or
  pooler interaction was exercised. Latency p50/p95/p99 were not collected
  (only pgbench averages), and D4's tps-flat-within-5% gate was not run.
- **Warmed floor only**: idle script's ~5s SELECT resets the 60s passivation
  timer; passivated floor was not measured. Post-disconnect reclamation was
  observed only as a single manual idle check (~34s), not a time series.
- **PSS scope**: PSS is the Linux fair metric and confirms RSS, but multi-run
  variance was not measured (one clean run per row) and steady PSS was
  extracted from CSV rather than summarized by `soak_report.py`.
- **No C PostgreSQL 18 comparison** on identical hardware/config was run in
  W45; no `pgrust: memctx`/census or ledger diagnostics were collected in these
  legs.

## Recommended next steps

1. **Run the long Linux soak (24–72h)** on a dedicated/awake Linux host or a
   runner with suspend detection, using the fixed harness, fresh disposable
   cluster, server `nofile >= 1048576` (or >= ~384k for 6k max_connections),
   sample interval 30–60s, and full supervisor+child process discovery; track
   phase-aware RSS/PSS slope, retained memory after disconnect and errors.
   Keep `--max-mb-per-conn 1.0` and record the expected FAIL until floor work
   lands (or formally revise/document the target).
2. **Attack the ~2.3 MB/conn warmed floor** (currently 1.9–2.3× target):
   collect `pgrust: memctx`/census and allocator/stack breakdown at 1k vs 5k to
   explain the +0.42 MB/conn non-linearity; inspect per-thread heap/stack
   committed pages, cache adoption and heap sharding; measure the passivated
   floor with quiet clients or shorter `idle_passivate_timeout`; reassess
   `max_connections`/`shared_buffers`/allocator choices. Record warmed and
   passivated MB/conn per platform/config before/after.
3. **Complete the D4 fleet gates and methodology**: 2k/5k idle + 64 active
   on an isolated host with p50/p95/p99 and tps@64 flat-within-5% from 0 to
   5k idle; admission-gate (`max_active_queries`, non-superuser) and queue
   rows; C PostgreSQL 18 PSS comparison on the same host/config; consider a
   phase-aware loaded-window slope report (while keeping the default threshold
   honest) and extending `summary.json` with steady PSS; consider increasing
   child exit grace or connecting before starting the hold clock so 5k idle
   pgbench summaries flush on short holds; wire the Linux soak into nightly
   only once a provisioned Linux soak host exists.
4. **Packaging/docs follow-up**: propagate the server `nofile` requirement
   (`~>=384k` for 6k sessions; 1048576 tested) into deployment/systemd and
   container soak guidance; validate a full/release Linux artifact and x86_64
   before quoting production numbers.
