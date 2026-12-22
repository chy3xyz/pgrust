# Idle-tail and mimalloc connection-memory validation (W66, 5k Linux)

Status: local controlled Linux aarch64 short-run validation, 2026-12-22
(Phase 3 W66). Companion to [`soak-linux-results.md`](soak-linux-results.md)
(W45 default 1k/5k legs) and
[`connection-memory-analysis.md`](connection-memory-analysis.md) (W64 500-conn
breakdown and reduction experiments). This is a short-run container lab on a
shared developer VM, **not** a 24–72h soak and not a production certification.

**Headline:** `PGRUST_POOL_IDLE_TAIL=1` (the existing Hearth pagepool switch)
scales to 5k Linux connections on the full fast-profile artifact: steady
incremental memory drops from W45's **2.308 MB/conn** to **1.238 MB/conn** at
5k idle (**−1.070 MB/conn**, −46%) and from **2.331 MB/conn** to **1.246
MB/conn** at 5k idle + 64 active (**−1.085 MB/conn**, −47%). `PGRUST_ALLOCATOR=mimalloc`
reaches **1.128 MB/conn** at 5k idle (with lower burst peak/end memory).
All legs had 0 client errors, 0 admission-queue timeouts, 0 query cancels and
0 server errors, and reached full connection targets (1,000 / 5,000 / 5,064).
The reactivation latency probe (`scripts/soak/reactivation_latency.py`) found
**no measurable latency regression** under idletail within shared-VM noise
(5k-connection bulk wake p99 131–169 ms, 200-connection p99 13.3–15.2 ms,
0 errors). The **≤1 MB/conn target is still not met** at 5k: idletail leaves
~0.24 MB/conn over target and mimalloc ~0.13 MB/conn over; the analyzer keeps
its honest FAIL on `--max-mb-per-conn 1.0` and on the short-run slope check.

All “MB” values below are `KiB / 1024` (MiB), matching W45/W64 conventions.
PSS is from `/proc/<pid>/smaps_rollup` summed over the pgrust crash-supervisor
parent and server child; steady values are hold-phase medians.

## Environment and build

| Item | Value |
|---|---|
| Host | macOS arm64 Darwin 27.2.0, Apple M5 Max, 18 CPUs, 48 GiB RAM; Docker/OrbStack |
| Container | `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), kernel `7.2.12-orbstack-00394-gbecdd6130068` aarch64, Debian 12, glibc 2.36, Python 3.11.2 |
| Artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/` mounted read-only at `/artifacts`: `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`; `postgres` SHA-256 `d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851`, `initdb` `fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906`, `psql` `cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26` (same artifact as W64) |
| Client tools | PG18.7 PGDG bookworm: `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg12+5)`, `pgbench (PostgreSQL) 18.7 (Debian 18.7-1.pgdg12+5)` via `--pg-bin /usr/lib/postgresql/18/bin` |
| Server limits | `ulimit -n 1048576`, `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `PGRUST_PGSHAREDIR=/artifacts/share`, `PGRUST_TZDIR=/artifacts/share/timezone` |
| Client limits | `ulimit -n 65536` (5k sockets + headroom), `ulimit -u 128559` |
| Container sysctls | `net.core.somaxconn=8192`, `net.ipv4.tcp_max_syn_backlog=8192`, `net.ipv4.ip_local_port_range=10000 65000`; VM THP `[madvise]`, `vm.overcommit_memory=1`, `vm.swappiness=20` |
| Server config | Fresh disposable cluster per leg: `initdb --no-locale --encoding UTF8 -U postgres -A trust`; `port=55432`, `listen_addresses=127.0.0.1`, `max_connections=6000`, `shared_buffers=16MB`, `io_method=sync`, `max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`, `log_min_messages=debug1`; defaults otherwise (`idle_passivate_timeout=60s`, `idle_passivate_stack=on`, `catcache_size_limit=2048`, `relcache_size_limit=512`, `shared_catalog_cache=on`, `max_active_queries=0`, `connection_queue_size=0`) |
| Latency probes | Fresh disposable cluster per probe with the same config plus `-c idle_passivate_timeout=5` (passivation included) or `60` (idle release only) |
| Shared-host caveat | Other swarm containers/tests ran on the same 18-CPU Docker VM. Active tps/latency are informational; guest wall time matched host wall time on all retained legs (no host-sleep gap observed). |

## Exact commands and environment

Server start helper (one fresh `initdb` + server per leg, `EXTRA_ENV` empty
for baseline, `PGRUST_POOL_IDLE_TAIL=1` or `PGRUST_ALLOCATOR=mimalloc` for
mitigation legs):

```bash
docker run -d --name w66-lab --hostname w66-lab \
  --ulimit nofile=1048576:1048576 \
  --sysctl net.core.somaxconn=8192 \
  --sysctl net.ipv4.tcp_max_syn_backlog=8192 \
  --sysctl "net.ipv4.ip_local_port_range=10000 65000" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile:/artifacts:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w66-idletail-5k:/repo:ro \
  -w /repo rust:1.96-bookworm sleep infinity
# Container packages: PGDG bookworm postgresql-client-18 (18.7) + pgbench
# extracted from the postgresql-18 .deb, procps, unprivileged user lab.

# Per leg (inside container as lab):
ulimit -n 1048576; ulimit -s 65520
export PGRUST_PGSHAREDIR=/artifacts/share PGRUST_TZDIR=/artifacts/share/timezone
pkill -TERM -x postgres 2>/dev/null || true; sleep 1
/artifacts/initdb -D "$BASE/data" --no-locale --encoding UTF8 -U postgres -A trust \
  > "$BASE/initdb.log" 2>&1
nohup env RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR=/artifacts/share \
  PGRUST_TZDIR=/artifacts/share/timezone $EXTRA_ENV \
  /artifacts/postgres -D "$BASE/data" \
    -c port=55432 -c listen_addresses=127.0.0.1 -c unix_socket_directories="$BASE" \
    -c max_connections=6000 -c shared_buffers=16MB -c io_method=sync -c max_stack_depth=60000 \
    -c log_connections=off -c log_disconnections=off -c log_min_messages=debug1 \
    > "$BASE/server.log" 2>&1 &
# wait for SELECT 1, sleep 2s, then:
ulimit -n 65536
timeout 180 bash scripts/soak/connection_soak.sh \
  --host 127.0.0.1 --port 55432 --user postgres --db postgres \
  --idle-conns "$IDLE" --active-conns "$ACTIVE" --active-query "SELECT 1;" \
  --hold-seconds "$HOLD" --sample-interval 2 --jobs 8 \
  --pgrep-pattern "postgres -D $BASE/data" \
  --data-dir "$BASE/data" --server-log "$BASE/server.log" \
  --pg-bin /usr/lib/postgresql/18/bin \
  --output-dir "$BASE/soak"
```

Leg matrix (`EXTRA_ENV`, hold, idle/active):

| Leg | `EXTRA_ENV` | Hold | Connections |
|---|---|---|---|
| `leg1-idletail-5k-idle` | `PGRUST_POOL_IDLE_TAIL=1` | 75 s | 5,000 idle |
| `leg2-idletail-5k-64a` | `PGRUST_POOL_IDLE_TAIL=1` | 45 s | 5,000 idle + 64 active `SELECT 1;` |
| `leg3-mimalloc-5k-idle` | `PGRUST_ALLOCATOR=mimalloc` | 75 s | 5,000 idle |
| `leg4-idletail-1k-idle` | `PGRUST_POOL_IDLE_TAIL=1` | 30 s | 1,000 idle |

Reactivation latency probe (fresh server per probe; same config, plus
`idle_passivate_timeout=5` or `60`; `$EXTRA_ENV` empty for baseline or
`PGRUST_POOL_IDLE_TAIL=1`; warm query then repeat idle cycles and concurrent
`SELECT 1;` on every connection):

```bash
ulimit -n 65536
python3 scripts/soak/reactivation_latency.py \
  --host 127.0.0.1 --port 55432 --user postgres --db postgres \
  --conns 5000 --cycles 2 --idle-seconds 12 --timeout 30 \
  --output-json "$BASE/out/latency.json"
# also --conns 200 --cycles 3 --idle-seconds 8 --timeout 30
```

## Soak leg results

| Leg (hold, sample) | Baseline RSS / PSS (MB) | Peak RSS / PSS (MB) | Hold-median RSS / PSS (MB) | End RSS / PSS (MB) | Steady MB/conn RSS / PSS | Peak-delta MB/conn RSS / PSS | Threads base→hold→post | Errors / timeouts / cancels |
|---|---|---|---|---|---|---|---|---|
| 1k idle idletail (30s, 2s) | 442.67 / 413.38 | 3192.54 / 3163.25 | 1603.68 / 1574.40 | 1176.03 / 1146.34 | **1.161 / 1.161** | 2.750 / 2.750 | 49→1049→49 | 0 / 0 / 0 |
| 5k idle idletail (75s, 2s) | 449.36 / 420.08 | 8677.21 / 8249.80 | 6637.30 / 6607.74 | 5378.50 / 5349.03 | **1.238 / 1.238** | 1.646 / 1.566 | 49→5049→49 | 0 / 0 / 0 |
| 5k idle + 64 active idletail (45s, 2s) | 442.77 / 413.51 | 8329.00 / 8299.90 | 6752.15 / 6723.05 | 2655.60 / 2626.15 | **1.246 / 1.246** | 1.557 / 1.557 | 49→5113→49 | 0 / 0 / 0 |
| 5k idle mimalloc (75s, 2s) | 447.72 / 356.81 | 6090.38 / 5999.17 | 6086.97 / 5995.76 | 710.73 / 619.83 | **1.128 / 1.128** | 1.129 / 1.129 | 47→5047→47 | 0 / 0 / 0 |

All legs: `server_alive=1`, `activity_ok=1`, `admission_stats_ok=1`,
`sampler_errors_total=0`, `server_errors_total=0`, `query_cancels_total=0`,
`conns_admission_waiting=0`; achieved connection counts 1,000 / 5,000 / 5,064
(idle steady `conns_total` 5,000; 5k+64 5,064); server logs contained no
`ERROR`/`FATAL`/`PANIC`/cancel/out-of-memory lines and 0 passivation lines
(`idle_passivate_timeout=60`, idle script's ~5s SELECT resets the timer — these
are warmed-floor numbers). Hold-tail RSS ranges: 1k idletail
1587.69–1608.55 MB; 5k idletail 6605.31–6669.35 MB; 5k+64 idletail
6709.76–6768.98 MB; 5k mimalloc 6086.95–6090.38 MB. The analyzer still FAILs
`per_connection_memory` (all >1.0 MB/conn) and `rss_slope` (short hold includes
the connection-burst transition; see W45 caveat — not leak evidence either
way).

### Comparison against W45 default and W64 500-conn results

| Configuration | Conns | Steady MB/conn RSS / PSS | Source |
|---|---|---|---|
| W45 default Hearth, 1k idle 30s | 1,000 | 1.889 / 1.889 | `soak-linux-results.md` |
| W45 default Hearth, 5k idle 75s | 5,000 | 2.308 / 2.309 | `soak-linux-results.md` |
| W45 default Hearth, 5k+64 active 45s | 5,064 | 2.331 / 2.331 | `soak-linux-results.md` |
| W64 default Hearth, 500 idle | 500 | 2.083 / 2.081 | `connection-memory-analysis.md` |
| W64 `PGRUST_POOL_IDLE_TAIL=1`, 500 idle | 500 | 1.134 / 1.133 | `connection-memory-analysis.md` |
| W64 `PGRUST_ALLOCATOR=mimalloc`, 500 idle | 500 | 1.114 / 1.112 | `connection-memory-analysis.md` |
| **W66 `PGRUST_POOL_IDLE_TAIL=1`, 1k idle 30s** | 1,000 | **1.161 / 1.161** | this doc |
| **W66 `PGRUST_POOL_IDLE_TAIL=1`, 5k idle 75s** | 5,000 | **1.238 / 1.238** | this doc |
| **W66 `PGRUST_POOL_IDLE_TAIL=1`, 5k+64 active 45s** | 5,064 | **1.246 / 1.246** | this doc |
| **W66 `PGRUST_ALLOCATOR=mimalloc`, 5k idle 75s** | 5,000 | **1.128 / 1.128** | this doc |

- **Saving scales to 5k:** idletail cuts **1.070 MB/conn** at 5k idle and
  **1.085 MB/conn** at 5k+64 active vs W45 default (steady RSS 6637 MB vs
  11967 MB at 5k idle; steady delta 6,188 MB vs 11,542 MB). At 1k the saving
  is 0.728 MB/conn (1.161 vs 1.889).
- **Reduced 1k→5k non-linearity:** idletail steady floor rises only
  **+0.077 MB/conn** from 1k to 5k (1.161 → 1.238), vs **+0.419 MB/conn** for
  W45 default (1.889 → 2.308). W64's 500-conn idletail 1.134 → W66 5k 1.238 is
  +0.104 MB/conn over 10× connections.
- **Mimalloc at 5k:** 1.128 MB/conn is 0.110 MB/conn below idletail, only
  +0.014 MB/conn above W64's 500-conn mimalloc figure (1.114), and its peak
  (6090 MB, peak-delta 1.129) is far below idletail's burst peak (8677 MB,
  1.646); post-disconnect end RSS is also much lower (711 vs 5379 MB). Idle
  transaction tps was 994.95 (75,000 tx, 0 failed, avg latency 5025.4 ms,
  initial connection 1404.7 ms).
- **Active workload (5k+64):** 35,701,431 transactions in 45 s, 0 failed,
  avg latency 0.081 ms, tps 794,272.9 (shared VM; W45's 5k+64 active leg
  measured 725,863 tps on the same shared VM family — no throughput
  regression, informational only). Active clients add only ~0.008 MB/conn
  over the 5k idle idletail floor.
- **Target verdict:** ≤1 MB/conn still **NOT met** at 5k (idletail 1.238,
  mimalloc 1.128; ~0.13–0.24 MB/conn above target). Both paths recover the
  W64-identified Hearth retention estate without Rust changes. Do not raise
  `--max-mb-per-conn` to make the analyzer green.

## Reactivation latency

`scripts/soak/reactivation_latency.py` (stdlib asyncio raw v3 wire client,
trust auth) connects N clients, runs one `SELECT 1;` on all to arm idle timers,
sleeps `--idle-seconds`, then fires `SELECT 1;` concurrently on all previously
idle connections and records per-connection RTT. Fresh disposable server per
probe; baseline (`EXTRA_ENV` empty) vs `PGRUST_POOL_IDLE_TAIL=1`; all probes
had `total_errors=0` (`pass=true`) and server logs had 0
`ERROR`/`FATAL`/`PANIC`/cancel lines. `idle_passivate_timeout=5` probes logged
exactly 10,000 `idle passivation` lines (2 idle cycles × 5,000 connections);
`timeout=60` probes logged 0.

| Probe (conns, idle, timeout) | Variant | Cycle | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) | Errors |
|---|---|---|---|---|---|---|---|
| 5,000, 12s, timeout 60 (release/idletail only) | baseline | 1 / 2 | 108.667 / 95.916 | 145.862 / 136.918 | 152.342 / 140.933 | 153.836 / 141.740 | 0 |
| 5,000, 12s, timeout 60 | idletail | 1 / 2 | 108.916 / 87.463 | 146.757 / 123.265 | 151.169 / 126.394 | 152.567 / 127.586 | 0 |
| 5,000, 12s, timeout 5 (includes passivation) | baseline | 1 / 2 | 112.857 / 95.277 | 153.485 / 132.979 | 157.291 / 136.106 | 158.888 / 137.357 | 0 |
| 5,000, 12s, timeout 5 | idletail | 1 / 2 | 128.437 / 86.470 | 165.208 / 127.592 | 168.699 / 131.302 | 170.905 / 132.888 | 0 |
| 200, 8s, timeout 60 | baseline | 1 / 2 / 3 | 10.203 / 11.033 / 10.132 | 13.579 / 14.212 / 13.603 | 13.838 / 14.414 / 13.918 | 14.439 / 15.004 / 14.123 | 0 |
| 200, 8s, timeout 60 | idletail | 1 / 2 / 3 | 9.786 / 11.634 / 9.632 | 13.475 / 14.904 / 13.101 | 13.713 / 15.180 / 13.316 | 13.863 / 15.381 / 13.461 | 0 |

Interpretation:

- **No measurable reactivation regression under idletail.** The 5k bulk wakes
  show run-to-run variance of ±15–18 ms at p50/p99 on the shared 18-CPU VM
  (all 5,000 queries fired simultaneously; passivation rebuild plus thread
  wake contention dominates the ~90–170 ms bulk-wake RTT). Idletail cycle 1 at
  timeout 5 was +15.6 ms p50 vs baseline, while cycle 2 was −8.8 ms p50; at
  timeout 60 cycle 1 was flat (+0.25 ms p50) and cycle 2 was faster. The
  200-connection probe (lower contention, 0.05 s connect) shows identical
  distributions (idletail p99 13.3–15.2 ms vs baseline 13.8–14.4 ms).
- **No errors/timeouts/failed queries** in any probe, including passivation
  with idletail enabled.
- Probes were run on a shared host with loopback clients; they show no
  regression signal but are not an isolated p99 latency certification.

## Recommendation and caveats

1. **Adopt `PGRUST_POOL_IDLE_TAIL=1` as the documented Linux/Hearth opt-in
   mitigation now**, and keep it recommended in
   `deploy/systemd/pgrust.env.example` (commented, with the mimalloc
   alternative noted). Evidence: ~1.07–1.09 MB/conn saved at 1k–5k, 0 errors/
   timeouts/cancels, active tps not regressed, no reactivation latency signal.
   It is a single existing Hearth pagepool switch, scoped to Linux Hearth
   memory retention; no Rust change is required.
2. **Do not change the Rust default blindly from this lab.** Before making
   idletail default-on, repeat the latency/throughput gates (and 1k→5k mixed
   workload) on an isolated Linux host with p50/p95/p99 and 24–72h stability,
   plus CRUD/DDL/pagepool regression suites. Keep the ≤1 MB/conn target
   honest: residual ~0.13–0.24 MB/conn over target is live contexts + ~0.19
   MB/conn thread stacks + residual allocator retention.
3. **`PGRUST_ALLOCATOR=mimalloc` is the alternative for lowest floor and
   burst peak** (1.128 MB/conn at 5k, peak 6.09 GB vs idletail 8.68 GB,
   post-disconnect 0.71 GB vs 5.38 GB), but it is an allocator-wide choice;
   validate workload/throughput/latency on the target host before selecting it
   over idletail.
4. **Caveats:** fast-profile arm64 full artifact (not a release tarball or
   x86_64), 30–75 s holds (no 24–72h drift claim), shared 18-CPU VM with
   other containers (tps/latency informational), loopback clients, idle
   workload is `SELECT 1;`/`\sleep 5` and active workload is `SELECT 1;` only
   (no writes/joins/sorts/DDL/pooler/admission-gate/connection-queue rows),
   warmed floor (passivation timeout 60 in soak legs), single run per leg, and
   no C PostgreSQL 18 comparison in this work. Host wall time matched guest
   logs; no host-sleep contamination observed.
