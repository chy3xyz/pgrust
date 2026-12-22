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

**W123 follow-up (2026-12-23):** idle-tail release is now **default ON for
Linux Hearth** with explicit opt-out (`PGRUST_POOL_IDLE_TAIL=0`/`false`/`off`;
non-Linux defaults off; `PGRUST_ALLOCATOR=mimalloc` ignores the switch), and
was revalidated on a current fast-profile artifact: default-on measured
**1.150 MB/conn** at 1k idle, **1.246 MB/conn** at 5k idle and **1.264
MB/conn** at 5k idle + 64 active, versus explicit opt-out **1.961 / 2.507 /
2.334 MB/conn**, with 0 errors/timeouts/cancels and no consistent reactivation
latency regression (shared-VM noise caveat applies). The ≤1 MB/conn target is
still **not met** (+0.15–0.26 MB/conn) and the 24–72h soak remains open. See
“W123 follow-up: default-on adoption” below.

**W128 context/cache/TLS follow-up (2026-12-23):** on the same branch base,
conditional on the W123 default-on idle tail, W128 cuts per-session allocation
and trims zero stack/TLS pages: final artifact **1.0826 / 1.2031 / 1.2088
MB/conn** RSS (PSS 1.0821 / 1.2030 / 1.2086) at 1k idle / 5k idle / 5k+64
active versus same-base HEAD control **1.1571 / 1.2821 / 1.2750** (**−0.075 /
−0.079 / −0.066 MB/conn**), 0 errors/timeouts/cancels; opt-out
`PGRUST_POOL_IDLE_TAIL=0` at 5k idle measured **2.0530** (default saves 0.850).
Interleaved 200/5k reactivation probes show no consistent regression. ≤1
MB/conn remains **not met** (+0.083/+0.203/+0.209 MB/conn over). See the W128
section below.

**W133 long-soak follow-up (2026-12-23):** added repeatable 24–72h
orchestration (`scripts/soak/soak_long.sh` checkpoints/status/collect and
`scripts/soak/linux_container_soak.sh`) and started a detached 24h 5k-idle
Linux soak (`w133-soak-24h`) on a current fast-profile artifact (`postgres`
SHA-256 `8da3a44d...`). At 37 min wall (~21 min active; a 960s host/VM
suspension gap was detected and reported by `--status`):
5,000 connections, 5,049 threads, 0 errors/timeouts/cancels; the 5-minute
checkpoint was an honest FAIL at 1.015 MB/conn during the post-burst
transient, then settled to **0.9819 MB/conn** at 900s and **0.9807 MB/conn**
at 2101s (`pass=true`, thin ~0.018 MB/conn margin, diagnostic slope −154 to
−184 MB/h R²<0.02). This is ~0.22 MB/conn below W128's 75s single-burst 5k
leg (cause not isolated: staggered 5×15s ramp and/or W129–W132 artifact
delta). **In progress, not a clean 24h/72h result** (suspend gap must be
noted or rerun on a wake-locked host). Evidence/commands:
[`soak-linux-results.md`](soak-linux-results.md) (W133 section).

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

## W123 follow-up: default-on adoption (2026-12-23)

Phase 3 W123 implements the W66 recommendation's default-on step for Linux
Hearth and re-measures it on a fresh artifact built from base commit
`0d8bcee2eb` + W123 changes. This remains a shared-VM short-run container lab
(container logs `2026-12-22T19:13–19:31Z`), **not** an isolated-host p99
certification or a 24–72h soak.

### Code/default change and tests

- `crates/_support/pagepool/src/small.rs` (`tail_env_on`/`tail_on`): unset or
  unrecognized `PGRUST_POOL_IDLE_TAIL` is **on** on Linux, **off** on
  non-Linux; explicit `0`/`false`/`off` opts out on every platform; explicit
  `1`/`true`/`on` opts in on every platform; values are trimmed and ASCII
  case-insensitive. `idle_tails` still requires `on()` (Hearth serving), so
  the `PGRUST_ALLOCATOR=mimalloc` hatch ignores the switch. Updated comments,
  `deploy/systemd/pgrust.env.example`, `docs/runbooks/operations.md`, and
  `scripts/soak/reactivation_latency.py` docstring.
- Tests added/updated: `small::tests::tail_env_default_and_explicit_values`
  (lib unit) and `tests/idle_tails.rs`
  `idle_tail_default_is_on_for_linux_hearth_with_explicit_opt_out` (fresh-child
  process probes for unset/1/true/on/0/false/off/OFF, since the switch is read
  once at pool init).
- Validation commands/results: `cargo test --locked --offline -p pagepool
  --lib` (12 passed), `--features global` (15 passed), Docker Linux
  `idle_tails` (3 passed), `idle_tails_held` (1 passed),
  `idle_tails_held_budgeted` (1 passed), `tenants_default` (1 passed),
  `global_policy` (1 passed, 1 ignored child), clippy clean. Docker TSan
  (`scripts/pagepool-tsan.sh --docker --filter lib,idle_tails`) passed 4
  targets: lib (15 tests), idle_tails (3), idle_tails_held (1),
  idle_tails_held_budgeted (1), all PASS under `-Zsanitizer=thread` (rc=0).

### Artifact and exact commands

Artifact outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w123-idletail/bin/`
(container `rust:1.96-bookworm`, Rust 1.96.0; `cargo build --locked --profile
fast-profile -p main_main -p initdb -p psql -j 12`; 131 s build). SHA-256:
`postgres` `0db53722eecfe734f811b990a79f209328cdf7ee8773bc3204ff73443fe47438`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876`.

```bash
# Build container: worktree mounted ro at /repo, artifact target at /artifacts/target.
docker run -d --name w123-build --ulimit nofile=1048576:1048576 \
  -v "$WT:/repo:ro" -v "$ART:/artifacts" -e CARGO_TARGET_DIR=/artifacts/target \
  -w /repo rust:1.96-bookworm sleep infinity
docker exec w123-build bash -c '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -y --no-install-recommends \
    build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates
  rustup toolchain install 1.96.0 --profile minimal
  export RUSTUP_TOOLCHAIN=1.96.0
  cd /repo && cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12
'
```

```bash
# Lab container w123-lab (unprivileged user lab): same ulimits/sysctls/PGDG 18.7 client
# tools as W66; fresh initdb + server per leg. Helper scripts are outside the repo at
# $ART/run_leg_container.sh, $ART/run_latency_container.sh and orchestrated by
# $ART/run_soak_all.sh / run_soak_extra.sh / run_latency_all.sh / run_latency_repeat.sh.
docker exec --user lab w123-lab bash /artifacts/run_leg_container.sh \
  <LEG> <IDLE> <ACTIVE> <HOLD> "<EXTRA_ENV>"
# EXTRA_ENV: unset (default-on) or PGRUST_POOL_IDLE_TAIL=0 (opt-out baseline);
# extra legs PGRUST_POOL_PEAK_RELEASE=1 and PGRUST_ALLOCATOR=mimalloc.
# Latency probe (fresh server per probe, idle_passivate_timeout 60 or 5):
docker exec --user lab w123-lab bash /artifacts/run_latency_container.sh \
  <NAME> <CONNS> <CYCLES> <IDLE_SECONDS> <PASS_TIMEOUT> "<EXTRA_ENV>"
# which runs scripts/soak/reactivation_latency.py on 127.0.0.1:55432 as postgres.
```

### Soak results

| Leg (hold, sample) | Baseline RSS / PSS (MB) | Peak RSS / PSS (MB) | Hold-median RSS / PSS (MB) | End RSS / PSS (MB) | Steady MB/conn RSS / PSS | Peak-delta MB/conn RSS / PSS | Threads base→hold→post | Errors / timeouts / cancels |
|---|---|---|---|---|---|---|---|---|
| 1k idle default-on (30s, 2s) | 446.82 / 417.73 | 1713.44 / 1683.72 | 1597.02 / 1567.30 | 1126.34 / 1096.84 | **1.150 / 1.150** | 1.267 / 1.266 | 49→1049→49 | 0 / 0 / 0 |
| 1k idle `PGRUST_POOL_IDLE_TAIL=0` (30s, 2s) | 444.87 / 415.80 | 3328.86 / 3299.16 | 2405.72 / 2375.96 | 1813.36 / 1783.72 | **1.961 / 1.960** | 2.884 / 2.883 | 49→1049→49 | 0 / 0 / 0 |
| 5k idle default-on (75s, 2s) | 447.87 / 418.79 | 7557.59 / 7528.09 | 6678.41 / 6653.62 | 5348.55 / 5319.42 | **1.246 / 1.247** | 1.422 / 1.422 | 49→5049→49 | 0 / 0 / 0 |
| 5k idle `PGRUST_POOL_IDLE_TAIL=0` (75s, 2s) | 441.56 / 412.51 | 14617.82 / 14588.42 | 12975.62 / 12945.78 | 11715.16 / 11685.98 | **2.507 / 2.507** | 2.835 / 2.835 | 49→5049→49 | 0 / 0 / 0 |
| 5k+64 active default-on (45s, 2s) | 443.23 / 414.16 | 10057.57 / 10138.07 | 6844.92 / 6815.21 | 5357.31 / 5328.07 | **1.264 / 1.264** | 1.899 / 1.920 | 49→5113→49 | 0 / 0 / 0 |
| 5k+64 active `PGRUST_POOL_IDLE_TAIL=0` (45s, 2s) | 436.73 / 407.66 | 14857.30 / 14827.63 | 12256.61 / 12226.50 | 10821.04 / 10791.84 | **2.334 / 2.334** | 2.848 / 2.848 | 49→5113→49 | 0 / 0 / 0 |
| 5k idle default-on + `PGRUST_POOL_PEAK_RELEASE=1` (75s, 2s) | 430.38 / 401.29 | 8253.28 / 8325.85 | 6794.68 / 6764.71 | 5456.33 / 5427.01 | 1.273 / 1.273 | 1.565 / 1.585 | 49→5049→49 | 0 / 0 / 0 |
| 5k idle `PGRUST_ALLOCATOR=mimalloc` (75s, 2s) | 444.80 / 354.13 | 6096.84 / 6005.28 | 6093.39 / 6001.82 | 707.90 / 617.20 | **1.130 / 1.130** | 1.130 / 1.130 | 47→5047→47 | 0 / 0 / 0 |

- Default-on vs explicit opt-out saving: **0.811 MB/conn** at 1k idle
  (−41%), **1.261 MB/conn** at 5k idle (−50%), **1.070 MB/conn** at 5k+64
  active (−46%). Default-on 5k idle (1.246) matches W66's 1.238 within
  shared-VM noise; 5k+64 active is 1.264 vs W66 1.246. The current artifact's
  explicit `=0` 5k-idle baseline (2.507) ran higher than W45/W66's 2.308–2.331;
  the opt-out 5k+64 leg (2.334) matches W45 (2.331), so relative saving is
  reported per contemporaneous pair.
- All legs: `server_alive=1`, `activity_ok=1`, `admission_stats_ok=1`,
  `sampler_errors_total=0`, `server_errors_total=0`, `query_cancels_total=0`,
  `conns_admission_waiting=0`; full connection targets reached (1,000 / 5,000 /
  5,064); threads 49→1049/5049/5113→49; data dir ~39.6 MB stable; logs had no
  `ERROR`/`PANIC`/cancel/OOM lines and only the expected shutdown
  `FATAL: terminating connection due to administrator command`; 0 passivation
  lines (`idle_passivate_timeout=60` warmed floor). Active leg default-on
  processed 32,260,615 transactions (0 failed, avg 0.089 ms, 717,286 tps) vs
  opt-out 34,462,982 (0 failed, avg 0.084 ms, 766,092 tps): single-run active
  tps on the shared VM is informational and not an isolated throughput gate.
- Further reduction probes: `PGRUST_POOL_PEAK_RELEASE=1` on default-on was
  **slightly worse** (1.273 vs 1.246 MB/conn; peak 8253 vs 7558 MB) — no
  further gain from this lever. `PGRUST_ALLOCATOR=mimalloc` reproduced W66's
  lowest floor at **1.130 MB/conn** (peak 6097 MB, post-disconnect 708 MB) but
  still remains above 1.0 MB/conn and is an allocator-wide alternative.
- **≤1 MB/conn target: still NOT met.** Default-on leaves ~**+0.246 MB/conn**
  at 5k idle (~1.23 GB total), ~**+0.264 MB/conn** at 5k+64 active (~1.34 GB),
  and ~+0.15 MB/conn at 1k idle; the analyzer also keeps its honest FAIL on
  `--max-mb-per-conn 1.0` and on the short-run slope check.

### Reactivation latency

`scripts/soak/reactivation_latency.py` (fresh server per probe; same config
plus `idle_passivate_timeout=5` or `60`; default-on unset vs explicit `=0`).
First run plus a repeated pair (`-r2`) are both shown because other swarm
containers (`w124-build-tools`, `w125-repl-lab`) drove shared-host load
average to ~16–20 on 18 CPUs during probes. All probes had 0 errors and
`pass=true`; logs had only the expected shutdown FATAL. Passivation lines:
0 for timeout 60, exactly 10,000 (2 cycles × 5,000) for clean timeout-5 probes;
the first `5k-t5-default` probe had a 7.6 s connect (host contention) so 1,522
early sessions passivated before the warm query (`11,522` lines) and is marked
as contaminated.

| Probe (conns, idle, timeout) | Variant / run | Cycle | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) | Errors |
|---|---|---|---|---|---|---|---|
| 5,000, 12s, timeout 60 | default run 1 | 1 / 2 | 207.638 / 175.363 | 323.510 / 244.542 | 329.935 / 253.112 | 332.392 / 254.911 | 0 |
| 5,000, 12s, timeout 60 | `=0` run 1 | 1 / 2 | 599.784 / 620.074 | 921.062 / 925.584 | 934.094 / 946.548 | 956.548 / 952.823 | 0 |
| 5,000, 12s, timeout 60 | default r2 | 1 / 2 | 108.723 / 73.440 | 139.541 / 97.007 | 143.862 / 99.974 | 145.476 / 100.865 | 0 |
| 5,000, 12s, timeout 60 | `=0` r2 | 1 / 2 | 109.639 / 96.760 | 141.824 / 121.080 | 144.937 / 123.867 | 146.631 / 125.277 | 0 |
| 5,000, 12s, timeout 5 (includes passivation) | default run 1 (contaminated connect) | 1 / 2 | 801.024 / 176.674 | 1167.715 / 251.622 | 1194.905 / 257.139 | 1205.538 / 258.867 | 0 |
| 5,000, 12s, timeout 5 | `=0` run 1 | 1 / 2 | 174.750 / 160.865 | 270.952 / 201.455 | 277.507 / 205.063 | 280.939 / 206.417 | 0 |
| 5,000, 12s, timeout 5 | default r2 (clean 10k passivations) | 1 / 2 | 158.335 / 143.167 | 263.551 / 214.819 | 267.641 / 224.952 | 268.763 / 228.289 | 0 |
| 5,000, 12s, timeout 5 | `=0` r2 (clean 10k passivations) | 1 / 2 | 267.453 / 106.549 | 442.129 / 145.889 | 456.690 / 148.497 | 460.158 / 149.812 | 0 |
| 200, 8s, timeout 60 | default | 1 / 2 / 3 | 3.195 / 11.759 / 12.612 | 4.222 / 16.624 / 16.393 | 4.310 / 16.973 / 16.596 | 4.489 / 17.177 / 16.801 | 0 |
| 200, 8s, timeout 60 | `=0` | 1 / 2 / 3 | 10.647 / 12.374 / 11.395 | 14.380 / 17.449 / 14.775 | 14.483 / 17.755 / 14.989 | 14.561 / 18.467 / 15.130 | 0 |

Interpretation: there is **no consistent reactivation-latency regression**
from making idle-tail default-on. The clean repeated timeout-60 probes are
essentially equal at cycle 1 and faster at cycle 2 under default-on; the
timeout-5 repeated probes are mixed (default faster cycle 1, slower cycle 2)
and both single runs are dominated by shared-host contention (the first
timeout-60 `=0` probe and the first timeout-5 default probe are obvious
outliers). The 200-connection probe is mixed and within shared-VM variance.
This supports keeping default-on for Linux Hearth, but the absolute p99
numbers here are not an isolated-host latency certification; repeat on a
quiet dedicated Linux host and extend to 24–72h.

## W128 follow-up: context/cache/TLS trimming (2026-12-23)

Phase 3 W128 reduces the live per-backend floor left after W123 on the current
branch base (`e1139df7bc`). This remains a shared-VM short-run container lab,
**not** an isolated-host p99 certification or a 24–72h soak.

### Code changes and tests

- `crates/backend/tcop/postgres/src/main_loop.rs`: MessageContext's
  per-session first block 64 KiB → 16 KiB (1,040 B live at idle; the
  multi-statement O(N + len) session test still passes).
- `crates/backend/utils/cache/cache_syscache/src/projections.rs`: the four
  `SysCacheShapeMemos` maps preallocate capacity 8 instead of 64 (grow on
  demand).
- `crates/backend/utils/cache/relcache_build/src/index.rs`: `OpClassCache`
  capacity 8 instead of 64.
- `crates/_support/pagegive/src/lib.rs`: new Linux
  `release_zeroed_stack_pages()` scans the top 256 KiB of the calling
  thread's stack mapping with `mincore`, checks each resident page for
  all-zero bytes, blocks maskable signals while checking/releasing, and
  `MADV_DONTNEED`s contiguous zero runs via the existing `give_back_stack`
  split path. Zero TLS/stack pages read back as zero after release, so
  zero-initialized TLS and untouched stack keep their semantics; live frames,
  TCB/DTV, initialized/nonzero pages and the pinned lowest stack page are
  never touched, and nonresident pages are not faulted just to inspect them.
  `crates/backend/postmaster/launch_backend/src/lib.rs` calls it once at each
  of its five child-thread spawn sites. The `name_allocator`/`name_pool`
  prctl wrapper was shared so the crate's unsafe-token count stays flat
  (security ratchet unchanged).
- Tests: `pagegive` lib 9 passed including new
  `release_zeroed_stack_pages_keeps_live_tls_and_zero_tls_semantics`;
  `cache_syscache` lib 14 passed; `relcache_build` lib 10 passed;
  `postgres` targeted session test
  `simple_query_multi_statement_message_does_not_retain_n_times_len` passed;
  `launch_backend` lib 27 passed; targeted `cargo clippy --profile
  fast-profile` for pagegive/launch_backend/cache_syscache/relcache_build/
  postgres passed; `scripts/ci/verify-all.sh --lane
  {doc-paths,script-lint,security-ratchet}` all passed (ratchet unchanged,
  no baseline edit needed).

### Artifact and exact commands

Final W128 artifact outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w128-mem/bin-final/` (container
`rust:1.96-bookworm`, Rust 1.96.0; `cargo build --locked --profile
fast-profile -p main_main -p initdb -p psql -j 12`, 77 s). SHA-256: `postgres`
`29c09c0a1beba444f9876d1b4cdb5cff9cbfcedff0ea09effd5ee21d95fa0ffa`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql` `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`.
Same-base HEAD control (`e1139df7bc`, stashed W128 changes, same build command)
is `bin-head/postgres` SHA-256
`1a015ccc55e0508f8e2fff46e3971be9f96b6d2c1fc57434e3da66743b646217`;
historical W123 artifact measured in the same lab was `bin-baseline/postgres`
`0db53722eecfe734f811b990a79f209328cdf7ee8773bc3204ff73443fe47438`.

```bash
# Build container: worktree mounted read-only at /repo, artifact at /artifacts.
docker exec w128-build bash -c '
  export RUSTUP_TOOLCHAIN=1.96.0; cd /repo
  cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12'
# Per leg (fresh initdb/server, same config/ulimits/sysctls as W123/W66):
docker exec --user lab w128-lab bash /artifacts/run_leg_container.sh   <LEG> <IDLE> <ACTIVE> <HOLD> "<EXTRA_ENV>"
# Latency probe (fresh server per probe, idle_passivate_timeout=60):
docker exec --user lab w128-lab bash /artifacts/run_latency_container.sh   <NAME> 200 3 8 60 ""          # and: <NAME> 5000 2 12 60 ""
```

### Soak results (final artifact vs same-base HEAD control)

| Leg (hold, sample) | Baseline RSS / PSS (MB) | Peak RSS / PSS (MB) | Hold-median RSS / PSS (MB) | End RSS / PSS (MB) | Steady MB/conn RSS / PSS | Peak-delta MB/conn | Threads | Errors / timeouts / cancels |
|---|---|---|---|---|---|---|---|---|
| HEAD 1k idle (30s, 2s) | 437.96 / 408.94 | 1711.54 / 1681.99 | 1595.11 / 1565.56 | 1053.33 / 1024.01 | **1.1571 / 1.1566** | 1.2736 | 49→1049→49 | 0 / 0 / 0 |
| **W128 final 1k idle** (30s, 2s) | 435.55 / 406.27 | 1670.52 / 1640.73 | 1518.17 / 1488.38 | 1198.09 / 1168.59 | **1.0826 / 1.0821** | 1.2350 | 49→1049→49 | 0 / 0 / 0 |
| HEAD 5k idle (75s, 2s) | 442.91 / 413.88 | 8324.07 / 8294.72 | 6853.55 / 6823.76 | 5439.63 / 5410.56 | **1.2821 / 1.2820** | 1.5762 | 49→5049→49 | 0 / 0 / 0 |
| **W128 final 5k idle** (75s, 2s) | 435.75 / 406.48 | 8832.22 / 8802.62 | 6451.23 / 6421.25 | 5154.06 / 5124.93 | **1.2031 / 1.2030** | 1.6793 | 49→5049→49 | 0 / 0 / 0 |
| HEAD 5k+64 active (45s, 2s) | 442.79 / 413.77 | 7786.28 / 7747.79* | 6899.24 / 6869.22 | 4910.63 / 4881.52 | **1.2750 / 1.2748** | 1.4501* | 49→5113→49 | 0 / 0 / 0 |
| **W128 final 5k+64 active** (45s, 2s) | 436.50 / 407.27 | 7318.54 / 7081.56 | 6557.94 / 6527.76 | 5236.30 / 5207.04 | **1.2088 / 1.2086** | 1.3590 | 49→5113→49 | 0 / 0 / 0 |
| W128 final `PGRUST_POOL_IDLE_TAIL=0`, 5k idle (75s, 2s) | 435.52 / 406.31 | 14525.63 / 14496.11 | 10700.73 / 10670.85 | 9506.18 / 9476.96 | **2.0530 / 2.0529** | 2.8180 | 49→5049→49 | 0 / 0 / 0 |

\*The HEAD 5k+64 peak sample was taken during the connection ramp (4,880
threads / 4,889 connections); hold samples reached the full 5,113 threads /
5,064 connections. Peak deltas are therefore not directly comparable for that
row; steady hold medians are. All legs: `server_alive=1`, `activity_ok=1`,
`admission_stats_ok=1`, `sampler_errors_total=0`, `server_errors_total=0`,
`query_cancels_total=0`, `conns_admission_waiting=0`, full connection targets
(1,000 / 5,000 / 5,064), 0 passivation lines (warmed floor, timeout 60), and
only the expected shutdown `FATAL: terminating connection due to administrator
command` in server logs.

- **Paired W128 saving vs same-base HEAD:** **−0.0745 MB/conn** at 1k idle,
  **−0.0790 MB/conn** at 5k idle (~395 MB total), **−0.0662 MB/conn** at
  5k+64 active (~335 MB total); PSS deltas are identical within 0.001
  MB/conn. The historical W123 artifact rerun in the same lab measured
  1.1509 / 1.2832 / 1.2572 MB/conn, consistent with the HEAD control
  (run-to-run shared-VM drift ~±0.04 MB/conn).
- **Context census at 500 idle connections** (`pgrust: memctx` on final
  artifact): forest grand total **330,624 B/conn** vs W64 baseline
  **413,704 B/conn** (−83,080 B/conn); process-wide context blocks
  209,651,360 → 168,111,360 B; MessageContext 16,384 B (used 1,040),
  SysCacheShapeMemos 8,192 B (used 1,760), OpClassCache 8,192 B (used 1,176).
  New backend thread stack VMAs measured 188 KiB resident vs 192 KiB baseline
  (4 KiB/conn saved after full connection init; baseline worker threads dropped
  192→176 KiB). The 500-conn probe steady delta was 1.0094 MB/conn.
- **Opt-out/default pair on final artifact:** 5k idle `=0` 2.0530 vs default
  1.2031 MB/conn (saving **0.850 MB/conn**, 41%); all 0 errors/timeouts.
- **Target verdict:** ≤1 MB/conn still **NOT met**. Final default leaves
  **+0.083 MB/conn** at 1k, **+0.203 MB/conn** at 5k idle (~1.0 GB total),
  and **+0.209 MB/conn** at 5k+64 active (~1.06 GB total). The analyzer keeps
  its honest FAIL on `per_connection_memory` and `rss_slope`.

### Reactivation latency (interleaved same-time pairs, HEAD vs final)

Fresh server per probe, `idle_passivate_timeout=60`; each row is one probe
run against the active artifact. All probes: 0 errors, 0 passivation lines,
only expected shutdown FATAL. Host load varied over the session (earlier
200-conn probes varied 3–13 ms across runs on both binaries), so only
contemporaneous HEAD/final pairs are reported.

| Probe (conns, idle, cycles) | Variant / run | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) | Errors |
|---|---|---|---|---|---|---|
| 200, 8s, 3 cycles | HEAD run 1 | 12.419 / 11.571 / 11.301 | 16.698 / 15.788 / 16.373 | 17.133 / 16.165 / 16.717 | 18.133 / 16.435 / 17.505 | 0 |
| 200, 8s, 3 cycles | final run 1 | 12.462 / 11.177 / 12.251 | 17.134 / 15.655 / 14.988 | 17.516 / 16.032 / 15.285 | 18.620 / 17.356 / 15.960 | 0 |
| 200, 8s, 3 cycles | HEAD run 2 | 11.891 / 12.889 / 12.171 | 16.145 / 17.235 / 17.543 | 16.978 / 18.271 / 17.897 | 17.232 / 18.552 / 18.717 | 0 |
| 200, 8s, 3 cycles | final run 2 | 12.127 / 11.150 / 11.668 | 16.617 / 15.284 / 15.708 | 17.317 / 15.668 / 16.139 | 17.557 / 15.870 / 16.968 | 0 |
| 5,000, 12s, 2 cycles | HEAD run 1 | 106.721 / 77.318 | 144.473 / 104.019 | 149.224 / 106.995 | 150.897 / 107.925 | 0 |
| 5,000, 12s, 2 cycles | final run 1 | 93.991 / 72.620 | 118.029 / 93.925 | 123.088 / 96.268 | 125.133 / 97.235 | 0 |
| 5,000, 12s, 2 cycles | HEAD run 2 | 99.292 / 71.228 | 126.809 / 93.394 | 131.869 / 95.921 | 134.375 / 96.922 | 0 |
| 5,000, 12s, 2 cycles | final run 2 | 106.258 / 75.230 | 133.145 / 96.784 | 139.678 / 99.614 | 142.913 / 100.973 | 0 |

Interpretation: **no consistent reactivation-latency regression**. The
200-connection pairs are within ~1 ms p50 and ~1 ms p99; the 5k bulk-wake
pairs are mixed (final faster in run 1, slightly slower in run 2) within
shared-VM variance of ±10–20 ms. 5k wake RTT remains dominated by simultaneous
loopback wake contention and is not an isolated-host p99 certification.

### Remaining gap and next steps

At the final 5k idle floor (1.2031 MB/conn), the remaining ~0.20 MB/conn gap
to ≤1 MB/conn is still dominated by: relcache/catcache context blocks (~97 +
50 KB), relcache global-heap entries (~122 KB/conn warmed, ~19 KB
passivated), ~188 KiB thread stack/TLS per backend, and ~0.44–0.56 MB/conn
residual page-pool/allocator geometry. Recommended next: (a) re-run
`PGRUST_ALLOCATOR=mimalloc` with W128 changes (context reductions are
allocator-independent and may combine with mimalloc's lower retention);
(b) attack relcache/catcache preload/context slack and the residual pool
geometry with measurements; (c) run the 24–72h soak and isolated-host p99
gates. Caveats unchanged from W123: fast-profile arm64 artifact, 30–75 s
holds, shared 18-CPU VM, loopback clients, warmed floor (no passivation in
soak legs), `SELECT 1` idle/active workload only, and no 24–72h drift claim.

## Recommendation and caveats

1. **Adopted in W123: `PGRUST_POOL_IDLE_TAIL` is default ON for Linux Hearth**
   with explicit opt-out `PGRUST_POOL_IDLE_TAIL=0`/`false`/`off` (non-Linux
   defaults off; mimalloc ignores it), documented in
   `deploy/systemd/pgrust.env.example` and the runbook. W123 re-measured the
   default-on vs opt-out pair on a current artifact and found no consistent
   latency regression; see the W123 section above.
2. **Remaining gates:** repeat the latency/throughput gates (and 1k→5k mixed
   workload) on an isolated Linux host with p50/p95/p99 and 24–72h stability,
   plus CRUD/DDL/pagepool regression suites. Keep the ≤1 MB/conn target
   honest: default-on still leaves ~0.15–0.26 MB/conn over target (live
   contexts + ~0.19 MB/conn thread stacks + residual allocator retention).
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
