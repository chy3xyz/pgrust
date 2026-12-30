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

**W133 long-soak follow-up (2026-12-23; interrupted, gap-tainted):** added
`scripts/soak/soak_long.sh` (24–72h orchestrator with
checkpoints/status/collect) and `scripts/soak/linux_container_soak.sh`
(disposable-cluster in-container launcher), fixed wrapper process
self-matching in `connection_soak.sh` server discovery, validated them with
smoke/dry-run/analyzer self-tests, and started a **detached 24h 5k-idle Linux
soak** on a current `fast-profile` artifact (`postgres` SHA-256
`8da3a44d20e5f30ab34f155e6a2a32145d39d37e1d0822df828f76927d8892ac`) in
container `w133-soak-24h` output under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/`. At 37 min
wall (~21 min active runtime; see suspension gap below) it was alive with
5,000/5,000 connections, 5,049 threads, 0 errors/timeouts/cancels and a
plateau of ~5,324–5,345 MB RSS / ~5,305–5,326 MB PSS = **~0.978–0.982
MB/conn**; the 900s and 2101s checkpoints report `pass=true` at **0.9819**
and **0.9807 MB/conn** (thin ~0.018–0.019 MB/conn margin, diagnostic slope
−154 to −184 MB/h). A host/VM suspension gap of 960s (1140→2100s, ~31 missed
30s samples) was detected in the wall clock, and the run then ended early at
~1h30m (last sample 2026-12-22T22:46:13Z, elapsed 5460s, 153 rows; last
checkpoint 5400s/151 rows `pass=true` at **0.9783 MB/conn**) when the
OrbStack VM slept and was restarted to recover the Docker daemon
(`Exited (255)`; no `summary.json` or `container-meta.json`). Original output
is preserved under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/`
with key evidence copied to `out-24h-gap-tainted/` (status snapshot,
metadata, checkpoints, samples, docker inspect/logs). **Interrupted/gap-tainted
incomplete run, not a 24h PASS**; see “W133 24h Linux soak (gap-tainted,
ended early)” below.

**W139 clean wake-locked follow-up (2026-12-23, IN PROGRESS):** hardened
`soak_long.sh`/`linux_container_soak.sh` (`--dry-run`/`--status`/`--collect`,
`--force`/mixed-mode validation, omitted-`--output-dir` handling,
`long-soak-meta.json` fallback, launcher status/collect delegation), added
offline `scripts/soak/test_soak_long.sh` (71 checks) plus
`soak_report.py --self-test` to `scripts/ci/verify-all.sh --lane
script-dry-runs`, and started a fresh current-main (`b3fefa20a3`) fast-profile
24h 5k-idle Linux soak in container `w139-soak-24h-clean` under host
`caffeinate -dimsu -t 120000` (pid 23344), output under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean/`
(artifact `postgres` SHA-256
`32f380d99ed6233514fa81c72e27cdea01463f729855042a805963d3f357658c`). At
20m30s (`--status` 2026-12-22T23:21:55Z, 43 complete samples): 5,000/5,000
connections, 5,049 threads, 0 errors/timeouts/cancels/sampler/server errors,
cadence `max_gap_s=30 missed_intervals~0` (clean, no warning), latest
**0.9753 RSS / 0.9773 PSS MB/conn**; the 1200s checkpoint is `pass=true` at
**0.9774 MB/conn** (steady RSS 5,323.77 MB, peak 5,480.95 MB, ~0.0226
MB/conn margin; diagnostic slope −78.9 MB/h, R²=0.0023; 300s/600s checkpoints
were the expected honest transient FAIL 1.0044/0.9986). **Still running, not
a completed clean 24h/72h PASS**; see “W139 24h Linux soak (clean
wake-locked, in progress)” below for exact evidence and pending collection
steps. Host `caffeinate` and the container remain running at session end.

**W145 bounded soak CI lane (2026-12-23):** added
`.github/workflows/soak-ci.yml` (weekly Sunday 04:47 UTC + `workflow_dispatch`)
with `soak-offline` self-tests, a fast-profile artifact build, and a bounded
disposable `postgres:18` container soak (default 10m, 1000 idle + 64 active
read-only clients, 4×5s ramp, 15s samples, 120s checkpoints; inputs capped at
30m / 1500 idle + 128 active). Hardened `soak_long.sh` (early-abort
log/meta preservation, HUP=129, bounded TERM→SIGKILL escalation),
`linux_container_soak.sh` (scoped cluster-only cleanup instead of broad
`pkill -x postgres`, `stop_status`/`signaled_pids` in `server-stop.log`,
`soak_summary`/`long_soak_meta` embedded in `container-meta.json`),
`connection_soak.sh` (also filter wrapper `--pgrep-pattern` command lines from
server discovery), and added `scripts/soak/soak_ci_report.py` (hard gate +
honest report-only/`--enforce-thresholds` analyzer policy + Markdown/JSON
report). Offline `test_soak_long.sh` grew to 101 checks (interrupt/early-abort/
stuck-driver/report policy/cadence/missing artifacts) and
`soak_ci_report.py --self-test` (6 cases) is wired into `script-dry-runs`.
Local Docker validation of the same container command (using the W139 Linux
arm64 fast-profile artifact read-only, 5m hold, 1000 idle + 64 active, 15s
samples, 60s checkpoints) **PASSED**: container/soak rc 0, 24 rows / 317s,
1064 connections / 1113 threads, 0 errors/timeouts/sampler/server/cancels,
0.9888 MB/conn (peak 1.0273), short-window slope −199.4 MB/h (R² 0.0879,
21 hold points; transient, not leak evidence), all 6 analyzer checks PASS,
clean cadence `max_gap_s=15 missed_intervals=0`, report gate PASS, cleanup
`stop_status=stopped signaled_pids=3`. Artifacts/logs under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w145-soak-ci/bounded-1k64-5m/`
(and `run-local.sh`). This bounded lane is **NOT a 24h/72h replacement**; the
workflow has not yet been dispatched on GitHub Actions, and the clean W139 24h
run remains in progress.

**W246 clean 24h x86_64 VPS soak (2026-12-30):** a separate fresh x86_64
`dist`/`main_main/full` artifact (`2e28f540c6`, `postgres` SHA-256
`826de9ed...`, built locally for Linux x86_64) completed the default soak
harness for 24h at **3,000 idle connections** on a dedicated Ubuntu 24.04
VPS with no host sleep or cadence gaps: 2,892 samples, `max_gap_s=31`,
`missed_intervals=0`, 289 checkpoints, **0** errors/timeouts/cancels/sampler/
server errors, server alive throughout and graceful shutdown; steady RSS delta
**0.7264 MB/conn** (<1.0 limit; peak-delta 0.9224), hold slope **−3.428 MB/h**
(<1.0 limit; R²=0.0860), all 7 analyzer checks PASS, local re-analysis matches
`summary.json`. This closes the clean 24h x86_64 3,000-idle evidence gap (the
W133/W139 runs were gap-tainted/incomplete), but is **not** the 72h G3 gate,
not active/OLTP, not 5k-connection validation, and not multi-run/hosted CI.
Evidence and exact files:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`; details
in the W246 section below.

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

## W133 24h Linux soak (gap-tainted, ended early)

Status: **INTERRUPTED / GAP-TAINTED — not a 24h PASS** (launched
2026-12-22T21:15:11Z; last sample 22:46:13Z, elapsed 5460s, 153 rows; last
checkpoint 5400s/151 rows `pass=true` at 0.9783 MB/conn; ended early at
~1h30m when the OrbStack VM slept at host 06:45:40 local and was restarted to
recover Docker). This section is a historical record of the artifact build,
detached container/run identity, early ramp/plateau evidence, the detected
960s host/VM suspension gap, and the monitoring/collection path. There is no
`summary.json` or `container-meta.json`. Preserved evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/` (original)
and `out-24h-gap-tainted/` (key files copied before/at interruption). Do not
quote it as stable or completed 24h/72h evidence.

### Harness additions and validation (W133)

- `scripts/soak/soak_long.sh` — long-soak wrapper around
  `connection_soak.sh` (`--duration 24h/72h`, `--checkpoint-interval`,
  periodic stable snapshots analyzed into `checkpoints/`, `--status`,
  `--collect`, `long-soak-meta.json`, signal forwarding). Bash 3.2-safe,
  shellcheck clean, `--dry-run` delegates to `connection_soak.sh --dry-run`.
- `scripts/soak/linux_container_soak.sh` — in-container disposable-cluster
  launcher (fresh `initdb`/server, W123/W128 profile, runs `soak_long.sh`,
  stops its own server, writes `container-meta.json`); dry-run/shellcheck
  clean.
- `scripts/soak/connection_soak.sh`: `collect_server_pids` now also skips
  `soak_long.sh`/`linux_container_soak.sh` command lines so a wrapper's
  `--pgrep-pattern` argument cannot be mistaken for a server process.
- Validation before the long run: `soak_report.py --self-test` 6/6;
  `shellcheck` clean on all three scripts; 12s smoke leg inside the same
  container (108 target = 100 idle + 8 active, 1s samples, 3s checkpoints)
  completed with `server_processes=2`, `threads=49+108=157`, PSS populated,
  0 errors/timeouts/cancels, 7 checkpoints written, `--status` and
  `--collect` both verified (honest FAIL at 1.459 MB/conn with exit 1;
  collect re-ran analyzer to the same result). Smoke data lived in
  `/tmp/w133-smoke` inside the container, not in the long-run output.

### Artifact and environment

- Build: Docker `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`),
  `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12`
  on worktree base commit `4631bbd4d71e` (fresh target, 1m33s), Rust 1.96.0;
  staged under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/bin/`.
- SHA-256: `postgres`
  `8da3a44d20e5f30ab34f155e6a2a32145d39d37e1d0822df828f76927d8892ac`,
  `initdb`
  `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
  `psql`
  `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`
  (`SHA256SUMS` in the same dir).
- Container: `w133-soak-24h` (id
  `0e5737c11bd9569ae1a161a39d7aade50d22feeb3292057c020893341f4c3465`),
  same 18-CPU/31.36 GiB/33 GiB-swap OrbStack VM and kernel as W45/W123/W128
  (`7.2.12-orbstack-00394-gbecdd6130068`, aarch64), `--ulimit
  nofile=1048576:1048576`, sysctls `somaxconn=8192`,
  `tcp_max_syn_backlog=8192`, `ip_local_port_range=10000 65000`; PG18.7
  client tools at `/usr/lib/postgresql/18/bin`; unprivileged user `lab`.
- Server config: fresh `initdb --no-locale --encoding UTF8 -U postgres -A
  trust` under `/out/run/data`; `port=55432`, `listen_addresses=127.0.0.1`,
  `max_connections=6000`, `shared_buffers=16MB`, `io_method=sync`,
  `max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`,
  `log_min_messages=debug1`, server `ulimit -n 1048576`, `ulimit -s 65520`,
  `RUST_MIN_STACK=33554432`; default-on Linux Hearth idle-tail (no
  `PGRUST_POOL_IDLE_TAIL` override), default allocator; client `ulimit -n
  65536`.
- Run: 5,000 idle connections, 0 active, ramp 5×15s (1k per step), hold 24h,
  sample 30s, checkpoint 300s, thresholds `max-mb-per-conn=1.0`,
  `max-slope-mb-per-hour=1.0`, `max-errors=0`, `max-timeouts=0`.
- Outputs (host bind mount, writable): `/out` ->
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/`:
  `container.log`, `setup.log`, `run/{server.log,server.pid,initdb.log,
  container-meta.json,soak-driver.stdout.log,soak/{samples.csv,summary.json,
  run-meta.json,long-soak-meta.json,checkpoints/...}}`.

### Early ramp/plateau samples (UTC 2026-12-22; 30s sample interval)

| Elapsed | Phase | Conns / threads | RSS MB | PSS MB | Delta RSS MB/conn | Delta PSS MB/conn |
|---|---|---|---|---|---|---|
| 0s (baseline) | baseline | 0 / 49 | 435.90 | 407.31 | — | — |
| 0s | ramp | 127 / 125 | 605.79 | 650.76 | 0.0340 | 0.0487 |
| 30s | ramp | 2,118 / 2,125 | 2,581.18 | 2,593.98 | 0.4291 | 0.4373 |
| 60s | hold | 4,108 / 4,109 | 4,526.36 | 4,516.21 | 0.8181 | 0.8218 |
| 90s | hold | 5,000 / 5,049 | 5,518.32 | 5,488.25 | 1.0165 | 1.0162 |
| 120s | hold | 5,000 / 5,049 | 5,504.21 | 5,474.14 | 1.0137 | 1.0134 |
| 180s | hold | 5,000 / 5,049 | 5,511.82 | 5,481.75 | 1.0152 | 1.0149 |
| 270s | hold | 5,000 / 5,049 | 5,477.32 | 5,455.53 | 1.0083 | 1.0096 |
| 300s | hold | 5,000 / 5,049 | 5,481.13 | 5,459.42 | 1.0090 | 1.0104 |
| 330s | hold | 5,000 / 5,049 | 5,469.90 | 5,448.19 | 1.0068 | 1.0082 |
| 390s | hold | 5,000 / 5,049 | 5,343.04 | 5,324.01 | 0.9814 | 0.9833 |
| 600s | hold | 5,000 / 5,049 | 5,348.82 | 5,330.05 | 0.9826 | 0.9845 |
| 660s | hold | 5,000 / 5,049 | 5,321.90 | 5,303.13 | 0.9772 | 0.9792 |
| 900s | hold | 5,000 / 5,049 | 5,335.12 | 5,317.05 | 0.9798 | 0.9820 |
| 1140s | hold | 5,000 / 5,049 | 5,332.48 | 5,313.71 | 0.9793 | 0.9813 |
| 2100s (after 960s gap) | hold | 5,000 / 5,049 | 5,324.17 | 5,305.40 | 0.9777 | 0.9796 |
| 2190s | hold | 5,000 / 5,049 | 5,331.22 | 5,312.45 | 0.9791 | 0.9810 |

Checkpoints (300s interval, `checkpoints/checkpoints.log`):

| Checkpoint | Rows | Steady RSS MB | MB/conn | Slope MB/h (R²) | `pass` | Errors/timeouts/sampler/server/cancels |
|---|---|---|---|---|---|---|
| 300s | 12 | 5,511.82 | 1.0152 | 7,447.6 (0.2703) | false (memory) | 0/0/0/0/0 |
| 600s | 21 | 5,473.33 | 1.0075 | 456.0 (0.0079) | false (memory) | 0/0/0/0/0 |
| 900s | 32 | 5,345.43 | **0.9819** | −184.1 (0.0053) | **true** (thin margin) | 0/0/0/0/0 |
| 2101s | 41 | 5,339.40 | **0.9807** | −153.7 (0.0120) | **true** (thin margin) | 0/0/0/0/0 |

The 300s/600s slopes are dominated by the connection ramp and an early
~130 MB step-down at ~390s (from ~5,470 MB to ~5,343 MB) inside the
5-minute windows; they are diagnostic only. Over the loaded plateau
(elapsed ≥300s, 33 points through 2190s), OLS RSS slope is **−116 MB/h,
R²=0.17** — no positive creep signal in the first ~37 min wall (~21 min
active), but this window cannot bound a 24h slope and is not leak evidence
either way. The 900s/2101s checkpoints are `pass=true` because the
hold-median plateau settled below the 1.0 MB/conn target, but the margin is
only **~0.018–0.019 MB/conn (~90–95 MB RSS)**; slow creep above ~5,436 MB RSS
for most of the run could flip `per_connection_memory` back to FAIL, and the
final whole-hold slope/median at 24h is the gate. Observed plateau is
~1.007–1.017 MB/conn in the first 5–6 minutes and ~0.977–0.982 MB/conn after
~390s, lower than W128's single-burst 5k-idle 1.2031 MB/conn measured over a
75s hold (W128's short hold captured the higher post-burst transient and/or
ramp/artifact differences; the current run's ramp is staggered 5×15s vs
W128's one-shot 5k burst, and the artifact also includes W129–W132). Cause is
not isolated here and the ≤1 MB/conn target is not proven until the 24h
summary completes.

#### Host/VM suspension gap (detected, ongoing run)

The 30s CSV cadence has a **960s gap from elapsed 1140s to 2100s**
(2026-12-22T21:34:13Z → 21:50:13Z, ~15.5 min, 31 missed 30s intervals and 3
missed 300s checkpoints). The container's monotonic process age (`ps etime`
~20m50s at wall 21:51) was ~15 min behind wall since start, consistent with
the OrbStack VM/host being suspended while wall time (`date +%s`) jumped.
`soak_long.sh --status` now reports `cadence: expected_interval_s=30
max_gap_s=960 missed_intervals~31` plus a warning, so suspension is not
silently read as continuous runtime. The soak processes resumed cleanly
(server alive, 5,000 connections, same 5,049 threads, memory flat ~5.33 GB,
0 errors); the wall timer still ends ~21:16Z next day but the run will have
~23h44m actual active runtime. Keep the run running, but treat it as
**24h wall with a documented suspend gap**, not a clean continuous 24h/72h
leg; for G3 exit evidence rerun on a wake-locked/dedicated Linux host or
record `missed_intervals~0` alongside the final summary (this is the same
host-maintenance-sleep caveat recorded for W45).

Supplementary early checks (through 37 min wall / 2190s elapsed):
`server_processes=2` (supervisor + server child), `server_alive=1`,
`activity_ok=1`, `admission_stats_ok=1`, `conns_admission_waiting=0`; data
dir ~39,620–39,780 kB (fresh cluster, ~160 kB growth, stable after ramp);
server log has zero `ERROR`/`FATAL`/`PANIC`/OOM/cancel lines (only expected
debug1 `idle memory release: allocator release done` lines, ~107 MB by 37 min
wall / ~4 GB/day projected — host has >1.2 TiB free; monitor disk use).
`docker logs w133-soak-24h` shows container progress lines; detailed
driver/checkpoint lines are in `out-24h/run/soak-driver.stdout.log` and
`checkpoints/checkpoints.log` (the current run was launched before the
launcher switched to `tee`; future runs stream them into container stdout
too).

### Historical monitor and collect commands (container removed after archive)

```bash
OUT=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h
# The w133-soak-24h container exited (255) and was removed after archiving;
# historical inspection commands were:
#   docker ps --filter name=w133-soak-24h
#   docker logs --tail 50 w133-soak-24h
#   docker exec --user lab w133-soak-24h bash -c \
#     'cd /repo && bash scripts/soak/soak_long.sh --status --output-dir /out/run/soak'
bash scripts/soak/soak_long.sh --status --output-dir "$OUT/run/soak"
# Preserved files: out-24h-gap-tainted/{status-at-interruption.txt,
# docker-inspect-exited.json,docker-logs.txt,README.md,run/soak/...}
tail -n 20 "$OUT/run/soak/checkpoints/checkpoints.log"
# Partial re-analysis (interrupted run) with recorded thresholds:
bash scripts/soak/soak_long.sh --collect --force --output-dir "$OUT/run/soak"
# Equivalent direct analyzer command:
python3 scripts/soak/soak_report.py \
  --csv "$OUT/run/soak/samples.csv" \
  --summary-json "$OUT/run/soak/summary.json" \
  --metadata "$OUT/run/soak/run-meta.json" \
  --target-conns 5000 --max-mb-per-conn 1.0 \
  --max-slope-mb-per-hour 1.0 --max-errors 0 --max-timeouts 0
```

The W133 container was removed only after archiving. A 72h G3 rerun uses a
fresh `OUT`/run dir and `--duration 72h` (plus `--active-conns 64
--active-query 'SELECT 1;'` for S6) per
[`soak-and-connection-testing.md`](soak-and-connection-testing.md); W139's
clean wake-locked 24h run is recorded below.

## W139 24h Linux soak (clean wake-locked, in progress)

Status: **IN PROGRESS** as of 2026-12-22T23:21:55Z (launched 23:01:11Z;
soak driver started 23:01:14Z), not complete and not a 24h PASS. This section
records the current-main artifact, detached container/run identity, host
wake-lock, early ramp/plateau evidence, and exact monitor/collect commands.
Expected completion is ~2026-12-23T23:02Z wall (2026-12-24 ~07:02 CST;
`long-soak-meta.json` `status=completed`, `summary.json` written, and
`container-meta.json` `soak_rc` 0 or 1); wall elapsed must be checked against
`--status` cadence (`max_gap_s=30 missed_intervals~0` for a clean leg). The
container and host `caffeinate` were left running at session end; do not stop
or reboot OrbStack while the run is active.

### Harness hardening and validation (W139)

- `scripts/soak/soak_long.sh`: rejects `--force` without `--collect` and
  mixed modes (`--dry-run --status`, `--status --collect`, etc.); prepares the
  auto output dir before building the child command (omitted `--output-dir` no
  longer passes an empty argument); falls back to `long-soak-meta.json` for
  thresholds/sample interval when `run-meta.json` is absent.
- `scripts/soak/linux_container_soak.sh`: adds `--status` / `--collect`
  (and `--collect --force`) delegation to `soak_long.sh` for `RUN_DIR/soak`;
  `--dry-run` remains side-effect-free and works without a local artifact.
- Offline coverage: new `scripts/soak/test_soak_long.sh` (71 checks: help,
  side-effect-free dry-run, mode/force validation, non-empty dir refusal
  before client start, status cadence/gap/delta, collect PASS/honest
  threshold FAIL/refusal while running/`--force`, missing samples,
  `long-soak-meta.json` fallback, launcher delegation/rc propagation) and
  `scripts/soak/soak_report.py --self-test` (6 cases) are wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs` alongside existing
  soak/ops/replication dry-runs; `script-lint`, `doc-paths`,
  `security-ratchet`, and `git diff --check` also pass.
- `soak-long.sh`/`linux_container_soak.sh` help and `docs/production/soak-and-connection-testing.md`
  now document the `--status`/`--collect` delegation and host wake-lock
  (`caffeinate -dimsu -t ...`) / OrbStack sleep guard.

### Artifact, container, and host wake-lock

- Build: Docker `rust:1.96-bookworm`,
  `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12`
  on current main worktree commit `b3fefa20a3ee4b00735432d379c860c47c199a6c`
  (fresh target, 1m23s); staged under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/bin/`.
- SHA-256: `postgres`
  `32f380d99ed6233514fa81c72e27cdea01463f729855042a805963d3f357658c`,
  `initdb`
  `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
  `psql`
  `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`
  (`SHA256SUMS` in the same dir); server version `PostgreSQL 18.6 (pgrust
  0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`.
- Container: `w139-soak-24h-clean` (id
  `317d111a03363f733841ca2c7ebc7d0dbe8423a8bc299104c52b14e9b605905e`,
  started 2026-12-22T23:00:59Z, `Up 20 minutes` at snapshot), same 18-CPU /
  31.36 GiB / 33 GiB-swap OrbStack VM/kernel as W133 (`7.2.12-orbstack-00394-gbecdd6130068`),
  `--ulimit nofile=1048576:1048576`, sysctls `somaxconn=8192`,
  `tcp_max_syn_backlog=8192`, `ip_local_port_range=10000 65000`; PG18.7
  client tools at `/usr/lib/postgresql/18/bin`; unprivileged user `lab`.
- Mounts (read-only except output): `/artifacts:ro` ->
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak`; `/repo:ro` ->
  `/Users/nx3/ws_outrepo/pgrust-wt/w139-soak-clean` (keep this worktree until
  completion/archive); `/out` ->
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean`.
- Host wake-lock: `nohup caffeinate -dimsu -t 120000 ...` detached, PID
  **23344** (PPID 1, `caffeinate -dimsu -t 120000`; log
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/caffeinate.log`,
  pid file `caffeinate.pid`, started ~2026-12-22T22:59Z, expires ~33h later,
  after the expected finish). `pmset -g assertions` showed active
  `PreventUserIdleSystemSleep`, `PreventUserIdleDisplaySleep`,
  `PreventSystemSleep`, `UserIsActive`, and `PreventDiskIdle` assertions owned
  by pid 23344; if it ever dies, renew with another
  `nohup caffeinate -dimsu -t 120000 ... &` before continuing.
- Server config: fresh `initdb --no-locale --encoding UTF8 -U postgres -A
  trust` under `/out/run/data`; `port=55432`, `listen_addresses=127.0.0.1`,
  `max_connections=6000`, `shared_buffers=16MB`, `io_method=sync`,
  `max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`,
  `log_min_messages=debug1`, server `ulimit -n 1048576`, `ulimit -s 65520`,
  `RUST_MIN_STACK=33554432`, default-on Linux Hearth idle-tail (no
  `PGRUST_POOL_IDLE_TAIL` override), default allocator; client `ulimit -n
  65536`.
- Run: 5,000 idle, 0 active, ramp 5×15s, hold 24h, sample 30s, checkpoint
  300s, thresholds `max-mb-per-conn=1.0`, `max-slope-mb-per-hour=1.0`,
  `max-errors=0`, `max-timeouts=0`; `SOAK_COMMIT=b3fefa20a3ee`.
- Outputs under `/out` ->
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean/`:
  `setup.log`, `dry-run.txt`, `container.log`, and
  `run/{initdb.log,server.log,server.pid,soak-driver.stdout.log,container-meta.json,
  soak/{samples.csv,summary.json,run-meta.json,long-soak-meta.json,
  soak-long.driver.log,long-soak-command.txt,checkpoints/...}}`;
  `container-meta.json`/`summary.json` are absent while in progress.

### Initial ramp/plateau evidence (UTC 2026-12-22; 30s sample interval)

| Elapsed | Phase | Conns / threads | RSS MB | PSS MB | Delta RSS MB/conn | Delta PSS MB/conn |
|---|---|---|---|---|---|---|
| 0s (baseline) | baseline | 0 / 49 | 436.58 | 407.64 | — | — |
| 0s | ramp | 110 / 116 | 579.89 | 593.23 | 0.0287 | 0.0371 |
| 30s | ramp | 2,082 / 2,084 | 2,524.03 | 2,503.57 | 0.4175 | 0.4192 |
| 60s | hold | 4,105 / 4,091 | 4,461.46 | 4,441.82 | 0.8050 | 0.8068 |
| 90s | hold | 5,000 / 5,049 | 5,480.95 | 5,450.91 | 1.0089 | 1.0087 |
| 120s | hold | 5,000 / 5,049 | 5,480.78 | 5,450.73 | 1.0089 | 1.0086 |
| 300s | hold | 5,000 / 5,049 | 5,440.57 | 5,421.16 | 1.0008 | 1.0027 |
| 390s | hold | 5,000 / 5,049 | 5,323.41 | 5,304.12 | 0.9774 | 0.9793 |
| 600s | hold | 5,000 / 5,049 | 5,332.87 | 5,313.95 | 0.9792 | 0.9812 |
| 900s | hold | 5,000 / 5,049 | 5,316.53 | 5,297.61 | 0.9760 | 0.9780 |
| 1200s | hold | 5,000 / 5,049 | 5,313.62 | 5,294.70 | 0.9754 | 0.9774 |
| 1230s | hold | 5,000 / 5,049 | 5,313.31 | 5,294.39 | 0.9753 | 0.9773 |

Checkpoints (300s interval, `checkpoints/checkpoints.log`):

| Checkpoint | Rows | Steady RSS MB | MB/conn | Slope MB/h (R²) | `pass` | Errors/timeouts/sampler/server/cancels |
|---|---|---|---|---|---|---|
| 300s | 12 | 5,458.77 | 1.0044 | 7,420.6 (0.2573) | false (memory) | 0/0/0/0/0 |
| 600s | 21 | 5,429.50 | 0.9986 | 678.7 (0.0169) | false (memory) | 0/0/0/0/0 |
| 900s | 32 | 5,323.88 | **0.9775** | −18.0 (0.0001) | **true** (thin margin) | 0/0/0/0/0 |
| 1200s | 42 | 5,323.77 | **0.9774** | −78.9 (0.0023) | **true** (thin margin) | 0/0/0/0/0 |

The 300s/600s checkpoints are the same expected post-burst/ramp transient as
W133 (honest memory FAIL; slopes dominated by the step-down at ~390s); the
900s and 1200s checkpoints are `pass=true` with **~0.0225 MB/conn (~113 MB
RSS) margin**, so slow creep above ~5,437 MB steady RSS could flip the memory
gate back to FAIL; only the final 24h summary is the gate. Over the loaded
plateau (elapsed ≥390s, 29 points through 1230s), RSS ranged
5,299.91–5,332.87 MB (median 5,318.90), PSS 5,280.99–5,313.95 MB (median
5,299.98), median delta **0.9765 RSS / 0.9785 PSS MB/conn**; no positive
creep in this 20m window (diagnostic slope only, not leak evidence either
way).

At snapshot 2026-12-22T23:21:55Z: `--status` reports `samples
complete_rows=43`, latest elapsed 1230s, 5,000/5,000 connections, 5,049
threads (`49+5000`), 0 errors/timeouts/sampler/server/query-cancel totals,
`cadence: expected_interval_s=30 max_gap_s=30 missed_intervals~0` (no gap
warning), server process discovery `server_processes=2` (supervisor + server
child), data dir ~39 MB, `server.log` 112 MB at 20m (~5.5 MB/min; host has
>1.2 TiB free; monitor disk), and no `ERROR`/`FATAL`/`PANIC` lines. Both host
and `docker exec --user lab w139-soak-24h-clean bash
/repo/scripts/soak/linux_container_soak.sh --run-dir /out/run --repo-dir
/repo --status` (launcher delegation) work live; the latter shows `driver:
running (pid=6195)`.

### Monitor and collect (exact commands)

```bash
WT=/Users/nx3/ws_outrepo/pgrust-wt/w139-soak-clean
ART=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak
OUT=$ART/out-24h-clean

# Container + host wake-lock + cadence/status (safe while running)
docker ps --filter name=w139-soak-24h-clean
docker logs --tail 50 w139-soak-24h-clean
ps -o pid,ppid,stat,etime,command -p "$(cat "$ART/caffeinate.pid")"
pmset -g assertions | grep -A1 "pid $(cat "$ART/caffeinate.pid")" | head -12
bash "$WT/scripts/soak/soak_long.sh" --status --output-dir "$OUT/run/soak"
# Inside the container (also works via launcher --status):
docker exec --user lab w139-soak-24h-clean \
  bash /repo/scripts/soak/linux_container_soak.sh \
    --run-dir /out/run --repo-dir /repo --status

# Completion checklist: long-soak-meta.json status=completed, summary.json
# exists, container-meta.json has soak_rc, cadence missed_intervals~0.
cat "$OUT/run/soak/long-soak-meta.json"
cat "$OUT/run/container-meta.json"        # after completion: status/soak_rc
tail -n 20 "$OUT/run/soak/checkpoints/checkpoints.log"
cat "$OUT/run/soak/summary.json"
# Re-analyze/final collect with thresholds recorded in run-meta.json:
bash "$WT/scripts/soak/soak_long.sh" --collect --output-dir "$OUT/run/soak"
```

At completion, record the final `summary.json` checks honestly (all checks
must pass for a PASS; a memory floor above 1.0 MB/conn is an honest memory
FAIL / stability evidence, not a reason to raise thresholds). Check
`container-meta.json` `soak_rc` (0 pass / 1 threshold fail), confirm
`long-soak-meta.json` `status=completed`, confirm `max_gap_s=30
missed_intervals~0`, archive `/out-24h-clean` (and note the artifact hash /
container ID), and only then remove `w139-soak-24h-clean` (after archive and
coordinator confirmation; keep the worktree mount available until then).
If the run dies/aborts early, inspect `container.log` and
`$OUT/run/server.log`, then `bash scripts/soak/soak_long.sh --collect --force
--output-dir "$OUT/run/soak"` and record it as incomplete/gap-tainted, not a
24h PASS.

## W145 bounded soak CI lane and local Docker validation

Status: W145 added `.github/workflows/soak-ci.yml` (bounded hosted lane,
**NOT** a 24h/72h replacement) and validated the same container command
locally in Docker. Hosted dispatch is still pending; W139's clean 24h 5k-idle
run remains in progress (see above) and is not a completed 24h PASS.

### Workflow

- Triggers: weekly Sunday 04:47 UTC schedule plus `workflow_dispatch` inputs
  (`duration` default `10m`, `idle_conns` `1000`, `active_conns` `64`,
  `sample_interval` `15`, `checkpoint_interval` `120`, `max_mb_per_conn`
  `1.0`, `max_slope_mb_per_hour` `1.0`, `enforce_thresholds` false). Inputs
  are validated before running (duration ≤30m, idle ≤1500, active ≤128,
  idle+active ≤1500, sample 1–300s, checkpoint 10–1800s and ≥ sample).
- Jobs:
  - `soak-offline`: `bash -n` + `shellcheck -S warning scripts/soak/*.sh`,
    `py_compile`, `soak_report.py --self-test`,
    `soak_ci_report.py --self-test`, `test_soak_long.sh` (101 checks).
  - `build-artifact`: `cargo build --locked --profile fast-profile -p
    main_main -p initdb -p psql`, staged as `bin/{postgres,initdb,psql,share}`
    with `SHA256SUMS` (same fast-profile default-feature build as
    `live-smoke.yml`).
  - `bounded-soak`: downloads the artifact, pulls `postgres:18`, installs
    `python3` inside the disposable container, and runs
    `linux_container_soak.sh --run-dir /out/run --artifact-dir /artifacts
    --repo-dir /repo --duration <duration> --idle-conns <idle>
    --active-conns <active> --ramp-steps 4 --ramp-interval 5
    --sample-interval <sample> --checkpoint-interval <checkpoint>
    -- --max-mb-per-conn <max_mb> --max-slope-mb-per-hour <max_slope>`
    as unprivileged `postgres` under a 1500s container timeout; container
    cleanup is forced in an `if: always()` step.
- Threshold policy: analyzer thresholds stay at documented defaults and are
  never raised to green a run. Hard failures always fail the job (missing or
  incomplete artifacts, timeout/SIGKILL/runtime rc, non-completed metadata,
  nonzero client/admission/sampler/server errors or query cancels, server
  death, cadence gap, short duration, under-target connections, rc/summary
  mismatch). Analyzer threshold failures are reported honestly; default
  `enforce_thresholds=false` is report-only (warning in the report and job
  summary, explicitly not a green memory/slope result), while
  `enforce_thresholds=true` fails the job.
- Artifacts: `soak-report` uploads `$RUNNER_TEMP/soak-out/soak-report.md`,
  `soak-report.json`,
  `soak-report.stdout.txt`, `container.log`, `container-rc.txt`,
  `container-meta.json`, `initdb.log`, `server.log`, `server-stop.log`,
  `soak-driver.stdout.log`, `samples.csv`, `summary.json`, `run-meta.json`,
  `long-soak-meta.json`, `long-soak-command.txt`, `soak-long.driver.log`,
  `checkpoints/checkpoints.log`, `latest.json/.txt` and numbered checkpoint
  JSONs (`if: always()`).

### Local Docker validation (workflow command proof)

Command script:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w145-soak-ci/run-local.sh`.
It mirrors the `bounded-soak` container command with the W139 Linux aarch64
fast-profile artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak`,
mounted read-only; `postgres` SHA-256
`32f380d99ed6233514fa81c72e27cdea01463f729855042a805963d3f357658c`, pgrust
0.4-beta / PostgreSQL 18.6 compatible), W145 worktree mounted `/repo:ro`, and
`postgres:18` (Debian trixie) with `python3` installed inside the container.
Container `w145-soak-ci-local` was removed after exit; no host packages were
installed. This local run used the existing W139 artifact (not a fresh build
of the W145 commit) and a 5m hold / 60s checkpoints (shorter than the workflow
defaults); hosted `build-artifact` builds fresh from the dispatched commit.

Run parameters and result (output under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w145-soak-ci/bounded-1k64-5m/`):

| Item | Value |
| --- | --- |
| Workload | 1000 idle + 64 active read-only (`SELECT 1;`), 4×5s ramp, 5m hold, 15s samples, 60s checkpoints |
| Container/soak rc | `container_rc=0`, `soak_rc=0`, `long-soak-meta.status=completed`, `driver_rc=0`, elapsed 319s |
| Samples/cadence | 24 rows, duration 317s, `max_gap_s=15 missed_intervals=0` |
| Connections/threads | 1064/1064 target reached, 1113 threads, server alive in all samples |
| Errors/timeouts | 0 client errors, 0 admission timeouts, 0 sampler/server errors, 0 query cancels |
| Memory | baseline 438.86 MB, steady 1490.94 MB, peak 1531.86 MB, end 1082.16 MB; **0.9888 MB/conn** (peak-delta 1.0273) |
| Slope | −199.41 MB/h over 21 hold points, R²=0.0879 (short-window transient; not leak evidence) |
| Analyzer checks | all 6 PASS (`samples`, `server_alive`, `per_connection_memory`, `rss_slope`, `errors`, `timeouts`) |
| Checkpoints | 6 written; 60s/120s transient FAIL (0.9991/1.0054 MB/conn), 180s–final PASS (0.9890→0.9888 MB/conn) |
| Report gate | `soak_ci_report.py` Gate PASS (report-only policy; analyzer PASS, no failed checks) |
| Cleanup | `server-stop.log`: `cleanup_rc=0 stop_status=stopped signaled_pids=3`; scoped to own cluster (no broad `pkill -x postgres`) |

Recorded files include `soak-report.md/.json/.stdout.txt`, `container.log`,
`container-rc.txt`, `run/container-meta.json` (with embedded `soak_summary`
and `long_soak_meta`), `run/server.log`, `run/server-stop.log`,
`run/soak/samples.csv`, `summary.json`, `run-meta.json`, `long-soak-meta.json`,
`long-soak-command.txt`, `soak-long.driver.log`, `logs/`, `scripts/` and
`checkpoints/checkpoint-000{1..6}.json` + `checkpoints.log`. The disposable
cluster data dir was removed after archiving logs/artifacts.

### Validation and remaining gaps

- Local gates passed: `actionlint .github/workflows/*.yml` (12 workflows),
  `bash -n` + `shellcheck` on `scripts/soak/*.sh`, `py_compile`,
  `test_soak_long.sh` (101 checks), `soak_report.py --self-test` (6 cases),
  `soak_ci_report.py --self-test` (6 cases), `verify-all.sh --lane
  {script-lint,script-dry-runs,doc-paths,security-ratchet}`, and
  `git diff --check`.
- Remaining: first hosted dispatch of `soak-ci.yml` (fresh artifact build in
  CI); clean 24h W139 run completion/collection (~2026-12-23T23:02Z expected)
  and 72h G3 soak on a dedicated/wake-locked Linux host; this 5m lane does not
  prove long-term RSS creep, passivated floor, or release/x86_64 numbers. The
  default report-only policy does not turn a memory-threshold FAIL into green
  evidence.

## W246 clean 24 h 3,000-connection Linux x86_64 soak (2026-12-30)

Status: **PASS** for the documented 24-hour idle-connection soak on one
dedicated Ubuntu 24.04.3 x86_64 VPS (VPS4), 2 vCPU / ~3.8 GiB RAM / 1 GiB swap,
running as unprivileged `pgrustlab`. This is separate from W133/W139/W145 and
is the first clean 24h Linux x86_64 result in this project.

- **Artifact:** local `x86_64-unknown-linux-gnu` `dist` profile
  `main_main/full`, source commit `2e28f540c6`, rustc 1.96.0, builder
  `w160-x86-builder:rust1.96` (Debian bookworm glibc 2.36, max GLIBC 2.34);
  `postgres` SHA-256
  `826de9edf7dbffa989c1128a09e6647e2312d2d3fe505434dd9a87fbb11d93e6`,
  `initdb` `c383ba03b9935a399c42129d9332be533878b32a138288f4f8d6841289c720a9`,
  `psql` `31845c6471fdfe88a226233b663b5317685dcda45c9a17365869af48689f68f2`;
  server string `PostgreSQL 18.6 (pgrust 0.4-beta, build 2e28f54) on
  x86_64-unknown-linux-gnu, 64-bit`. Artifact provenance is in
  `evidence/art/BUILD_INFO.txt`.
- **Run:** fresh data-checksum-enabled `initdb` (`--no-locale --encoding
  UTF8`, `port=55432`, loopback only, `max_connections=6000`, `shared_buffers`
  2048×8kB, default `PGRUST_POOL_IDLE_TAIL`); official PG18.7 `pgbench`/`psql`
  clients; `soak_long.sh` with `--idle-conns 3000 --active-conns 0
  --ramp-steps 10 --ramp-interval 30 --duration 24h --sample-interval 30
  --checkpoint-interval 300` and defaults (`max_mb_per_conn 1.0`,
  `max_slope_mb_per_hour 1.0`, `max_errors 0`, `max_timeouts 0`, 0 allowed
  missed intervals). Kernel warning `net.ipv4.tcp_max_syn_backlog=256` below
  the harness's 4096 recommendation was recorded and not tuned; all 3,000
  connections reached target.
- **Time:** started `2026-12-29T05:54:19Z`, completed
  `2026-12-30T05:58:58Z`; analyzed duration 86,676 s (~24.08 h), 2,892 rows /
  2,891 elapsed rows, 289 checkpoints (final `pass=true`).
- **Result:** all 7 analyzer checks PASS — `samples` (2,892), `sample_cadence`
  (expected 30 s, `max_gap_s=31.0`, `gap_count=0`, `missed_intervals=0`),
  `server_alive` (alive; 3,000 idle connections, peak 3,035 threads),
  `per_connection_memory` (**0.7264 MB/conn**, limit 1.0; peak-delta 0.9224),
  `rss_slope` (**−3.428 MB/h**, limit 1.0, R² 0.0860, 2,881 hold points;
  steady RSS 2,566.438 MB, baseline 387.121 MB, peak 3,154.344 MB, end
  2,187.988 MB), `errors` 0, `timeouts` 0; sampler/server errors and query
  cancels 0; PSS baseline 367.366 MB / peak 3,145.363 MB. Shutdown:
  `server-stop.log` `cleanup_rc=0 stop_status=stopped signaled_pids=3`.
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`
  contains `README.md`, `evidence/soak-run-24h/{container-meta.json,run-meta.json,long-soak-meta.json,summary.json,samples.csv,soak-long.driver.log,checkpoints/,logs/,scripts/,server.log,server-stop.log,initdb.log,soak-launch.log,soak-driver.stdout.log}`,
  artifact `evidence/art/BUILD_INFO.txt` / `evidence/art/bin/SHA256SUMS`, and independent local
  `reanalysis-summary.json` from current `soak_report.py` (matches summary on
  all keys except `generated_at`). Selected hashes are in
  `evidence/SHA256SUMS`. VPS4 temporary soak data/artifact and temporary
  authorized key were removed after collection.
- **Honest limits:** one 24h 3,000-idle run on a single 2-vCPU/4-GiB cloud VPS
  over loopback; not 72h G3, not 5k connections, not active/OLTP, no p99
  latency, no passivated-floor or reconnect-storm measurement, no native
  PostgreSQL 18 comparison, no multi-run variance, no HA/power-loss
  component, no hosted CI run, and the artifact is a local dist/full build
  rather than a signed release tarball. This does not close the 72h G3 exit
  gate or the wide inactive-connection/load gates.

## Limitations

- **Scope of this section:** these limitations apply to W45/W139/W145 and to
  the remaining gaps after W246. W246 above is a clean 24h x86_64 3,000-idle
  VPS result, but it does not close the 72h G3 gate, active/5k-64 release
  soak, or multi-run/hosted CI gaps.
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

1. **Complete the 72h G3 Linux soak** on a dedicated/awake Linux host or a
   runner with suspend detection, using the fixed harness, fresh disposable
   cluster, server `nofile >= 1048576` (or >= ~384k for 6k max_connections),
   sample interval 30–60s, and full supervisor+child process discovery; track
   phase-aware RSS/PSS slope, retained memory after disconnect and errors.
   W246 (above) already completed the clean 24h 3,000-idle x86_64 VPS leg;
   the 72h G3 row, 5k/active legs, and multi-run/hosted CI remain open. Keep
   `--max-mb-per-conn 1.0` unchanged.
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
