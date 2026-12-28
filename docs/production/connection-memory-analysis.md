# Per-connection memory analysis (W64, aarch64 Linux fast-profile)

Status: local controlled measurement, 2026-12-22 (Phase 3 W64). Companion to
[`soak-linux-results.md`](soak-linux-results.md) (W45) and
[`connection-scaling.md`](../design/connection-scaling.md). This is a
short-run container lab on a shared developer VM, **not** a 24–72h soak and not
a production certification. It root-causes the W45 warmed Linux floor
(~1.89–2.31 MB/conn) and measures concrete reduction options.

**Headline:** at 500 idle connections on the default Linux configuration,
incremental steady memory is **2.08 MB/conn** against a fresh baseline
(**2.15 MB/conn** against the post-cleanup floor). About **90%** of that is
committed pages in Hearth's process-wide warm page pool (the global allocator
default on Linux aarch64/x86_64), not thread stacks (9%) or live catalog
contexts. Enabling the existing `PGRUST_POOL_IDLE_TAIL=1` pagepool switch cuts
the floor by **0.94 MB/conn** to **1.13 MB/conn** (fresh-baseline accounting;
1.20 MB/conn vs post-cleanup floor). Selecting
`PGRUST_ALLOCATOR=mimalloc` produces nearly the same steady RSS/PSS
(**1.11 MB/conn** delta). The ≤1 MB/conn target is therefore within reach on
Linux without large Rust changes, but is still ~0.1–0.2 MB/conn above target
at 500 idle connections after either allocator mitigation and needs a 5k /
long-soak / latency validation.

**5k validation follow-up (W66):** [`idletail-5k-results.md`](idletail-5k-results.md)
runs the scaled Linux legs on this artifact. `PGRUST_POOL_IDLE_TAIL=1` measures
**1.238 MB/conn** at 5k idle (75 s) and **1.246 MB/conn** at 5k idle + 64
active (45 s), down from W45 defaults 2.308/2.331 MB/conn (saving
~1.07–1.09 MB/conn); `PGRUST_ALLOCATOR=mimalloc` measures **1.128 MB/conn** at
5k idle. All legs had 0 errors/timeouts/cancels, and the reactivation latency
probe found no measurable regression under idletail; the ≤1 MB/conn target
remains unmet at 5k (~0.13–0.24 MB/conn over) pending long-soak/isolated-host
gates.

**W123 default-on follow-up:** `PGRUST_POOL_IDLE_TAIL` is now **default ON for
Linux Hearth** (explicit opt-out `PGRUST_POOL_IDLE_TAIL=0`/`false`/`off`;
non-Linux defaults off; `PGRUST_ALLOCATOR=mimalloc` ignores it). On a current
fast-profile artifact, default-on measured **1.150 MB/conn** at 1k idle,
**1.246 MB/conn** at 5k idle and **1.264 MB/conn** at 5k idle + 64 active
versus explicit opt-out **1.961 / 2.507 / 2.334 MB/conn** (0 errors/timeouts/
cancels, 0 passivations in timeout-60 legs). Reactivation probes showed no
consistent regression within shared-VM noise; `PGRUST_ALLOCATOR=mimalloc`
reproduced 1.130 MB/conn and `PGRUST_POOL_PEAK_RELEASE=1` did not improve on
default-on (1.273). ≤1 MB/conn is still **not met** (+0.15–0.26 MB/conn over);
the 24–72h soak and isolated-host p99 gate remain open. Details and exact
commands are in the W123 section of [`idletail-5k-results.md`](idletail-5k-results.md).

**W128 context/cache/TLS follow-up:** on the current branch base, three
per-session allocation cuts measured **1.0826 / 1.2031 / 1.2088 MB/conn** at
1k idle / 5k idle / 5k+64 active versus same-base HEAD control **1.1571 /
1.2821 / 1.2750** (**−0.075 / −0.079 / −0.066 MB/conn**), all 0 errors/
timeouts/cancels and no consistent reactivation-latency regression in
interleaved 200/5k probes; 5k opt-out `PGRUST_POOL_IDLE_TAIL=0` was 2.0530
MB/conn (final default saves 0.850). The `pgrust: memctx` context forest
dropped **413,704 → 330,624 B/conn** (−83,080 B: MessageContext 64→16 KiB,
SysCacheShapeMemos 32→8 KiB, OpClassCache 17.5→8 KiB) and the new Linux
zero-page stack/TLS trim saves a measured 4 KiB/conn after full backend init.
≤1 MB/conn is still **not met** (+0.083 / +0.203 / +0.209 MB/conn over);
details are in the W128 section of [`idletail-5k-results.md`](idletail-5k-results.md).

**W239 reduction follow-up:** on a fresh Linux arm64 fast-profile artifact
from current main (`postgres` SHA-256 `cd9de5b7...`), four bounded changes
(small-start session roots, lazy init-file relcache L1 shells, idle zero-stack/
TLS trim, and smaller per-session contexts) bring the measured default-config
idle floor **below the ≤1 MB/conn target at every measured scale**:
**0.590 / 0.902 / 0.922 / 0.887 MB/conn** at 100 / 500 / 1,000 / 5,000 idle
connections versus paired W237 baseline **0.721 / 1.007 / 1.062 / 1.150
MB/conn** (RSS and PSS within 0.002 MB/conn; saving **0.105–0.263 MB/conn**),
with 0 errors/timeouts/cancels and CRUD/DDL/query + `pg_checksums` checks
passing. This is a short local arm64 Docker fast-profile measurement, not a
24–72 h soak or 5k+64 active validation; details, artifact hashes and honest
limits are in the W239 section below.

All "MB" values below are `KiB / 1024` (MiB), matching the W45 analyzer
convention. Raw kernel units are KiB.

## Environment and build

| Item | Value |
|---|---|
| Host | macOS arm64 Darwin 27.2.0, Apple M5 Max, 18 CPUs, 48 GiB RAM; Docker/OrbStack |
| Container | `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), kernel `7.2.12-orbstack-00394-gbecdd6130068` aarch64, Debian 12, glibc 2.36, Python 3.11.2 |
| Artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/` mounted read-only at `/artifacts`: pgrust `0.4-beta` (`PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`), W42/W45 fast-profile optimized, `lto=false`, `strip=false`, debug info, default features (`pagepool-global` / Hearth, `native-code`); `postgres` SHA-256 `d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851`, `initdb` `fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906`, `psql` `cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26` |
| Server limits | `ulimit -n 1048576`, `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `PGRUST_PGSHAREDIR=/artifacts/share`, `PGRUST_TZDIR=/artifacts/share/timezone` |
| Server config | fresh disposable cluster per leg: `initdb --no-locale --encoding UTF8 -U postgres -A trust`; `port=55432`, `listen_addresses=127.0.0.1`, `unix_socket_directories=/tmp/w64`, `max_connections=1000` (100/6000 only for baseline scaling), `shared_buffers=16MB`, `io_method=sync`, `max_stack_depth=60000`, `log_connections=off`, `log_disconnections=off`, `log_min_messages=debug1` (to count idle-passivation log lines). `idle_passivate_timeout` 60s for warmed legs, 5s for passivated legs; defaults otherwise (`pgrust.memory_release_idle=1000ms`, `pgrust.memory_release_threshold=65536kB`, `idle_passivate_stack=on`, `autovacuum=on`) |
| Container setup | unprivileged `lab` user; `-v .../full-fast-profile:/artifacts:ro -v .../w64-memory-analysis:/repo:ro`; `--ulimit nofile=1048576:1048576`; container sysctls `net.core.somaxconn=8192`, `net.ipv4.tcp_max_syn_backlog=8192`, `net.ipv4.ip_local_port_range=10000 65000` |
| Shared-host caveat | other swarm containers ran on the same 18-CPU Docker VM during measurements; active throughput/latency are informational only. Guest wall time was checked against host wall time; no host-sleep contamination observed in retained legs. |

## Exact commands and instrumentation

Container and fresh leg (same lifecycle as W45, with a raw-socket client in
place of pgbench for controlled warm/idle timing):

```bash
docker run -d --name w64-memlab --hostname w64-memlab \
  --ulimit nofile=1048576:1048576 \
  --sysctl net.core.somaxconn=8192 \
  --sysctl net.ipv4.tcp_max_syn_backlog=8192 \
  --sysctl "net.ipv4.ip_local_port_range=10000 65000" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile:/artifacts:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w64-memory-analysis:/repo:ro \
  -w /repo rust:1.96-bookworm sleep infinity
docker exec w64-memlab useradd -m -s /bin/bash lab

# Per leg: fresh initdb, fresh server process
docker exec --user lab w64-memlab bash -c '
  pkill -TERM -x postgres 2>/dev/null || true; sleep 1
  rm -rf /tmp/w64/data; mkdir -p /tmp/w64/data
  ulimit -n 1048576; ulimit -s 65520
  export PGRUST_PGSHAREDIR=/artifacts/share PGRUST_TZDIR=/artifacts/share/timezone
  /artifacts/initdb -D /tmp/w64/data --no-locale --encoding UTF8 -U postgres -A trust \
    > /tmp/w64/initdb.log 2>&1'
docker exec -d --user lab w64-memlab bash -c '
  ulimit -n 1048576; ulimit -s 65520
  export RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR=/artifacts/share PGRUST_TZDIR=/artifacts/share/timezone
  exec /artifacts/postgres -D /tmp/w64/data \
    -c port=55432 -c listen_addresses=127.0.0.1 -c unix_socket_directories=/tmp/w64 \
    -c max_connections=1000 -c shared_buffers=16MB -c io_method=sync -c max_stack_depth=60000 \
    -c idle_passivate_timeout=60 \
    -c log_connections=off -c log_disconnections=off -c log_min_messages=debug1 \
    > /tmp/w64/server.log 2>&1'
```

The client harness was a throwaway Python 3 raw PostgreSQL v3 wire client
(spawned per leg, not committed) that:

1. started N connections (startup + AuthenticationOk/ParameterStatus/
   BackendKeyData/ReadyForQuery), then sent one `SELECT 1;` on all N
   connections to arm the idle timer (`ready_for_query`);
2. read server `/proc/<pid>/smaps_rollup`, `/proc/<pid>/smaps`,
   `/proc/<pid>/status`, `/proc/<pid>/fd` for the crash supervisor and server
   child once per second (plus baseline and post-disconnect samples);
3. on a designated connection sent `pgrust: memctx;` (superuser NOTICE rows)
   at steady state / after passivation;
4. closed all connections and sampled post-disconnect reclamation.

`pgrust: memctx` was verified with the artifact psql as well:

```bash
/artifacts/psql -X -h 127.0.0.1 -p 55432 -U postgres -d postgres -c 'pgrust: memctx'
/artifacts/psql -X -h 127.0.0.1 -p 55432 -U postgres -d postgres \
  -f /repo/scripts/memory-broker-views.sql   # optional views, applied once to fresh DB
```

`/proc/<pid>/smaps` mappings were bucketed by observed VMA shape:
`thread-stack-360M` = the 368,184 KiB anonymous thread stack mappings created
by `child_thread_stack_size()`; `anon-huge` = anonymous mappings ≥100 MiB
(dominated by Hearth's reservation mapping on Linux; mimalloc's segment
mappings on the mimalloc leg); `postgres-image`, `shared-libs`, `main-stack`,
`anon-other`. A transient 32 MiB anonymous VMA was excluded from the stack
bucket when it appeared during warm-up (not a backend thread stack); all
per-conn breakdowns below use the 368 MiB stack mapping count/bytes and the
`anon-huge` bucket.

Passivation was confirmed by both `idle passivation:` DEBUG1 lines in the
server log and the live-byte drop in `pgrust: memctx` (`relcache_entries`
139 → 22, `catcache_total_tuples` 6 → 0). Log counts were exact: 1/10/100/500
passivation lines for N=1/10/100/500 with `idle_passivate_timeout=5`, 0 lines
for timeout=60 legs. No `ERROR`/`FATAL`/`PANIC`/crash lines occurred during any
measurement (only expected administrator-shutdown lines after stop).

## Results

### Baseline and fixed process-size scaling

Fresh, no-client server baseline (`shared_buffers=16MB`, `io_method=sync`,
`max_stack_depth=60000`, thread count 47, fd count 91–92):

| `max_connections` | Fresh server RSS / PSS (MB) | Threads | Note |
|---|---|---|---|
| 100 | 218.03 / 191.37 | 47 | ~3 s settle; same ~223 MB range as W45-style warmup |
| 1000 | **253.32 / 226.68** | 47 | settled series (range across fresh boots 253.3–256.9 / 226.7–230.6); immediate-after-ready boots read 255–275 MB while startup allocations were still live |
| 6000 | **416.56 / 389.94** | 47 | reproduces W45 baseline 425–436 MB (immediate-sampling convention) |

Fixed size grows ~**34.5 KiB per `max_connections` slot** (`(416.56-218.03)/
(6000-100)` × 1024), consistent with fixed ProcArray/connection-slot arrays;
this is a max_connections configuration cost, not a per-live-connection cost.

**Startup-retained cleanup is ~32–35 MB.** Leave a fresh server idle, connect
one client, run `SELECT 1`, and wait ~11–12 s: total RSS drops to
**221.57 / 193.98 MB** at N=1 (warmed) and **221.99 / 194.32 MB** (passivated),
about 32–35 MB below the fresh baseline. Post-disconnect floors settle to the
same ~220–225 MB range. The trigger is the default idle memory release
(`pgrust.memory_release_idle=1000ms`) plus the Hearth purger's later trim, not
passivation. This fixed cleanup explains why small-N and fresh-baseline deltas
can look negative; per-connection comparisons below therefore report both the
paired fresh-baseline delta and the post-cleanup floor delta.

### Idle connections — default Hearth (`PGRUST_ALLOCATOR` unset), 2026-12-22

Steady samples are last samples after the plateau (N=1/10: 15–20 s; N=100:
20–25 s; N=500: 25 s). Raw bytes: RSS/PSS from `/proc/<pid>/smaps_rollup`
summed over supervisor + server child. The server child holds all backend
threads (supervisor is 1 thread, ~39.8 MB RSS / 25.9 MB PSS).

| N idle | State (timeout) | Steady RSS / PSS (MB) | Threads | FDs | Δ vs paired fresh baseline (MB/conn, RSS / PSS) | Δ vs cleaned floor ~221.8 MB (MB/conn) | Passivation log lines |
|---|---|---|---|---|---|---|---|
| 0 | fresh baseline (60s) | 253.32 / 226.68 | 47 | 92 | — | — | 0 |
| 1 | warmed steady (60s) | 221.57 / 193.98 | 49 | 97 | −31.7 / −32.1 (startup cleanup) | ~0 | 0 |
| 1 | passivated (5s) | 221.99 / 194.32 | 49 | 97 | −31.4 / −31.8 | ~0 | 1 |
| 10 | warmed steady (60s) | 242.67 / 215.06 | 58 | 142 | −13.6 / −13.2 (startup cleanup) | **2.11** | 0 |
| 10 | passivated (5s) | 244.35 / 216.68 | 58 | 142 | −12.4 / −12.0 | **2.24** | 10 |
| 100 | warmed steady (60s) | 432.41 / 404.83 | 148 | 592 | **1.79 / 1.78** | **2.11** | 0 |
| 100 | passivated (5s) | 433.66 / 406.02 | 148 | 592 | 1.54 / 1.52 (paired baseline was 273.0 MB; see noise note) | **2.12** | 100 |
| 500 | warmed steady (60s) | **1294.61 / 1267.10** | 548 | 2593 | **2.08 / 2.08** | **2.15** | 0 |
| 500 | passivated (5s) | **1294.68 / 1267.11** | 548 | 2593 | 2.08 / 2.08 | **2.15** | 500 |

Notes:

- W45 reported 1.889 MB/conn at 1k and 2.308 MB/conn at 5k. This lab sees a
  consistent **2.08–2.15 MB/conn** at N=10/100/500 default Hearth; the ~0.2
  MB/conn gap from W45's 1k figure is in the expected range for different
  connection counts, startup-cleanup treatment, and runs on the shared VM.
- Passivation at 5 s does **not** lower the settled RSS/PSS floor compared
  with warmed steady state. The idle timer's earlier release stage
  (`pgrust.memory_release_idle=1000ms`) already returns the allocator-retained
  pages that RSS can reclaim; passivation then drops live catalog bytes
  (`memctx`: relcache 139→22 entries, catcache 6→0 tuples, forest used
  172,412→155,740 B, relcache global-heap estimate 122,320→19,360 B per
  backend) but those freed blocks stay in the shared Hearth pool and do not
  reduce RSS until much heavier pressure.
- Per-connection kernel-visible quantities beyond memory: **+1 thread and
  +5 file descriptors per idle connection** (e.g. N=500: 548−47=501 threads,
  2593−92=2501 fds; the extra thread/fd at N=500 is the one transient
  sampler/probe connection's parked backend, not part of the N=500 clients).
  This matches the single-process fd-budget model in W45.

### Breakdown at 500 idle connections (default Hearth)

Steady vs paired fresh baseline: total ΔRSS 1041.29 MB, ΔPSS 1040.43 MB for
500 connections = **2.083 / 2.081 MB/conn**.

| Component (`smaps` bucket / probe) | Total delta at 500 (MB) | Per-conn (MB/conn) | Share of delta | Evidence |
|---|---|---|---|---|
| Hearth reservation (`anon-huge`) | 937.16 | **1.874** | **90.0%** | `smaps` anonymous reservation bucket; `anon-huge` RSS 1,145,484 KB steady vs ~184 MB baseline |
| Thread stacks (368 MiB mappings) | 93.75 | **0.1875** | **9.0%** | 500 new 368,184 KiB anonymous stack VMAs, exactly 1 per connection; `memctx` stack census for one idle backend: region 368,188 KiB, resident/dirty **52 KiB**, depth ~148 KiB |
| postgres image / shared libs / `anon-other` | ~8–10 total | ~0.01–0.02 | <1% | file-backed code pages faulted by sessions (+3.7 MB image delta; PSS delta smaller) and small anon misc |
| Threads / FDs | — | 1 thread, 5 fds | — | `/proc/<pid>/status`, `/proc/<pid>/fd` |

Per-backend `pgrust: memctx` live accounting at N=500 steady (representative
connection, warmed then passivated):

| Field | Warmed | Passivated (5s) |
|---|---|---|
| Context forest grand total / used (B) | 413,704 / 172,412 | 413,704 / 155,740 |
| `relcache entries` / `nailed` | 139 / 22 | 22 / 22 |
| `relcache est_global_heap_bytes` (B) | 122,320 | 19,360 |
| `relcache l2 shells` mirrors/live | 139 / 139 | 22 / 22 |
| `catcache total_tuples` / `shared` / `arena_bytes` | 6 / 6 / 12,088 | 0 / 0 / 12,088 |
| `plancache sources/plans/saved` | 0/0/0 | 0/0/0 |
| slot census (`resowner` arena) | 4,096 B | 4,096 B |
| process-wide L2 cache | 433 entries, 595,163 B (shared by all) | same |
| process-wide mcx context blocks | 209,651,360 B (~200 MiB) | ~same |
| stack region/resident/dirty (KiB) | 368,188 / 52 / 52 | 368,188 / 52 / 52 |
| allocator stats reported by `memctx` (mimalloc hook) | current_rss 5,242,880 B; current_commit 1,154,629,632 B | current_rss 5,242,880 B; current_commit 1,152,524,288 B |

Largest per-backend contexts (warmed, `total` bytes): CacheMemoryContext
97,280; MessageContext 65,536; second CacheMemoryContext 49,672; SysCacheShapeMemos
32,768; OpClassCache 17,544; PqComm 16,384; smgr relation table 10,760; SnapMgr
8,192; plus ~8 KiB each TopMemoryContext/Portal hash/TransactionAbortContext/
PgStat Pending/collation/TypCache etc.

Interpretation:

- **Live per-backend contexts are only ~0.4 MB** (forest total 413.7 KB,
  process-wide 209.65 MB / 500 ≈ 419 KB) plus **~0.12 MB** relcache heap
  entries on the global allocator = **~0.55 MB/conn** live.
- **~1.5 MB/conn is retained, not live: committed Hearth pool pages** that
  remain in the warm page pool after backend bootstrap/query churn. Hearth's
  global `PoolAlloc` uses 64 KiB runs/small tier and keeps freed runs warm;
  at idle release the pool hook (`bin/postgres.rs:825-834` →
  `pagepool::release_heap()` / `pagepool::global.rs:609` → `small::trim()`,
  `small.rs:1095`) returns this thread's empty runs to the shared pool but
  does not return run tails/pages to the OS; the purger only releases under
  pressure. This matches the Wave-4 macOS finding that the floor was
  allocator page geometry rather than stacks or caches, but on Linux the
  default allocator is Hearth, not mimalloc, making the retained pool larger.
- Thread stacks reserve **368,188 KiB virtual per backend** (not physical:
  `max_stack_depth=60000` × `STACK_DEPTH_SCALE=6` + 8 MiB slop ≈ 360 MiB,
  `stack_depth_core/src/lib.rs:61,326`, `launch_backend/src/lib.rs:1069-1101`)
  but standby RSS is only **~52 KiB** (`memctx` mincore) to **~192 KiB**
  (smaps mapping delta per new thread, including stack-page accounting).
  Stacks are a real but secondary **~0.19 MB/conn (9%)**, not the ~2 MB cause.
  The `memctx` `high_water_kb=368188` was misleading on Linux because
  `pagegive::pin_thread_stack` pins the lowest stack page, making mincore
  report the full region as touched; resident/dirty bytes remain 52 KiB.
  (W237 fixed both that pin distortion and a pre-existing mincore tag-width
  bug in `stack_mem`; see the W237 section below.)
- Shared L2 cache is 595 KB process-wide (~1.2 KB/conn at 500), plancache is
  zero on this workload, and snapshots/plan caches are not the problem.

### Reduction experiments

| Experiment (N unless noted) | Fresh baseline RSS / PSS (MB) | Steady RSS / PSS (MB) | Δ vs baselines (MB/conn RSS / PSS) | Δ vs cleaned floor (MB/conn) | Passivation logs | Result |
|---|---|---|---|---|---|---|
| Default Hearth, N=500 (control) | 257.21 / 230.56 | 1294.61 / 1267.10 | **2.083 / 2.081** | 2.15 | 0 (timeout 60) | baseline |
| `PGRUST_POOL_IDLE_TAIL=1`, N=500, warmed | 255.47 / 228.81 | **822.61 / 795.09** | **1.134 / 1.133** | **1.20** | 0 | **−0.94 MB/conn total, −95% of Hearth excess** |
| `PGRUST_POOL_IDLE_TAIL=1`, N=500, timeout 5s | 255.62 / 228.96 | 799–815 / 772–788 (plateau oscillates) | 1.09–1.12 / 1.09–1.11 | 1.15–1.19 | **500** | same floor; passivation verified |
| `PGRUST_POOL_IDLE_TAIL=1 PGRUST_POOL_PEAK_RELEASE=1`, N=500 | 255.48 / 228.78 | 822.08 / 794.52 | 1.133 / 1.132 | 1.20 | 0 | no material further gain |
| `PGRUST_ALLOCATOR=mimalloc`, N=500 | 272.60 / 184.32 | **829.48 / 740.27** | **1.114 / 1.112** | ~1.19 | 0 | mimic Hearth+idle-tail steady RSS; lower PSS at same RSS |
| `PGRUST_POOL_IDLE_TAIL=1`, N=100, warmed | 257.21 / 230.56 | **339.18 / 311.59** | **0.820 / 0.814** | 1.18 | 0 | below 1 MB/conn on fresh-baseline convention |
| `PGRUST_POOL_IDLE_TAIL=1`, `max_stack_depth=8000` (RUST_MIN_STACK=32 MiB), N=100 | 257.22 / 230.57 | 339.44 / 311.85 | 0.822 / 0.816 | 1.18 | 0 | identical; reservation shrinks 368→~56 MiB, RSS unchanged |
| Default `RUST_MIN_STACK=32 MiB`, `ulimit -s 65520` | — | included above | — | — | — | RUST_MIN_STACK only raises the floor; computed 368 MiB reservation is from `max_stack_depth=60000`, so lowering env does not change it; lowering max_stack_depth cuts VA only, not RSS |

Breakdown of the idletail N=500 steady delta vs paired fresh baseline:
`anon-huge` 478,040 KiB = 0.934 MB/conn, thread stacks 0.1875 MB/conn, misc
~0.012 MB/conn; total 1.134 MB/conn. The idletail path is in
`crates/_support/pagepool/src/small.rs:1150-1230` (`TAIL_SWITCH` reads
`PGRUST_POOL_IDLE_TAIL`; `give_idle_tails` returns pages past each partial
run's last used block to the OS) and is invoked from `passivate.rs:94`
(idle release stage) and `passivate.rs:170-178` (`idle_timer_fired`), via
`pagepool::idle_tails` (`pagepool/src/lib.rs:805`). It was default-off through
W66; W123 makes it default-on for Linux Hearth (`tail_on()` reads
`PGRUST_POOL_IDLE_TAIL`, with explicit `0`/`false`/`off` opt-out, explicit
`1`/`true`/`on` opt-in, non-Linux default off, and the mimalloc hatch still
ignoring it). `PEAK_RELEASE` only trims on claim climbs and did not change idle
steady state in W64 (nor improve on default-on in W123 at 5k: 1.273 vs 1.246
MB/conn).

Mimalloc's lower floor is consistent with its release hook calling
`mi_collect(true)` (`crates/_support/allocarena/src/lib.rs:542-560` and
`bin/postgres.rs` hooks) which returns free segments more aggressively than
Hearth's warm-pool trim. Its fresh baseline RSS/PSS is higher/disproportionate
(272.60 / 184.32 MB vs 255 / 229 Hearth) because its reservation/shared-page
mix differs; the per-connection deltas are nearly identical to
Hearth+idletail (1.114 vs 1.134 MB/conn RSS, 1.112 vs 1.133 PSS).

### Active query memory

100 idle connections + 64 active clients looping `SELECT 1;` (same server,
`idle_passivate_timeout=60`, 12 s settle for idle baseline, 8 s active,
sampled 0.5 s):

| State | RSS / PSS (MB) | Threads | Stack RSS (MB) | Note |
|---|---|---|---|---|
| 100 idle settled | 428.57 / 400.79 | 148 | 26.46 | ~2.15 MB/conn vs clean floor |
| + 64 active `SELECT 1;` | **565.21 / 537.43** | 212 | 38.46 | **+2.14 MB per active connection** over idle (RSS and PSS delta both ~136.6 MB); 431,384 queries, 0 errors, mean client RTT 1.33 ms |
| after stopping active loops (~3 s) | 438.59 / 410.80 | 148 | 26.46 | returns to idle + ~10 MB residual |

Active clients add one thread + 0.19 MB stack RSS each plus per-active-session
working/retained pool pages; the same Hearth retention mechanism dominates
the +2.14 MB/active-connection delta. A single 80,000-row `md5(g)` sort query
peaked at **454.11 / 425.45 MB** (+25.5 / +24.7 MB over the 428.6 / 400.8 idle
state, 34 ms), and was still +19.2 MB after 1.5 s idle because freed sort
memory was below `pgrust.memory_release_threshold=65536kB` and/or remained in
the warm pool; this is transient active-statement memory, not the idle floor.

### Optional memory broker views

`scripts/memory-broker-views.sql` applied cleanly as superuser on a fresh
database (`rc=0`, 12 views created). During a 100-idle-connection run (~9 s
after warm-up, before full plateau) `pgrust_memory_reconcile` reported:
`owners_held=61,637,852 B`, `allocator_retained=219,937,740 B`,
`accounts_resident=153,895,988 B`, `keepers=8,320 B`, `thread_stacks` not
measured, and `pgrust_memory_owners` held rows; `pgrust_memory_settings`
confirmed `env allocator=hearth`, `pool_mcx=1`, `pool_gravity=1`,
`reuse_before_release=0`, `pool_cache=0`, `pool_keepers=0`, `cache_purge_now=0`,
and GUC defaults `pgrust.memory_release_idle=1000 ms`,
`pgrust.memory_release_threshold=65536 kB`, `pgrust.memory_ladder=off`,
`pgrust.memory_ledger_v2=off`, plus memory-policy knob
`backend_thread_reuse=0`, `backend_thread_reuse_idle_ms=30000`,
`backend_thread_reuse_keep=0`. The views confirm the material split is
allocator-retained (~210–220 MB at 100 connections) rather than mcx context
owners (~59 MB), but their `allocator_retained` term is a process ledger that
does not by itself separate Hearth's free runs from live heap and its
`thread_stacks` term is explicitly unmeasured; the `pgrust: memctx` + smaps
probe is the direct decomposition used above.

## W128 follow-up: per-session context/cache/TLS trimming (2026-12-23)

W128 targets the live per-backend estate left after W123's default-on
`PGRUST_POOL_IDLE_TAIL`:

- `crates/backend/tcop/postgres/src/main_loop.rs`: MessageContext's
  per-session keeper block 64 KiB → 16 KiB (1,040 B live at idle; the W128
  session test still holds a multi-statement message O(N + len)).
- `crates/backend/utils/cache/cache_syscache/src/projections.rs`: the four
  `SysCacheShapeMemos` maps preallocate 8 entries instead of 64 (they grow on
  demand), cutting that root's idle footprint 32,768 → 8,192 B.
- `crates/backend/utils/cache/relcache_build/src/index.rs`: `OpClassCache`
  preallocates 8 entries instead of 64 (17,544 → 8,192 B).
- `crates/_support/pagegive/src/lib.rs` +
  `crates/backend/postmaster/launch_backend/src/lib.rs`: new Linux
  `release_zeroed_stack_pages()` runs at each spawned child thread's top
  256 KiB stack/TLS window; after `mincore` residency filtering it
  `MADV_DONTNEED`s only all-zero private pages (via the existing
  `give_back_stack` split path) with signals blocked, preserving live frames,
  TCB/DTV, initialized TLS, and all-zero-read-as-zero semantics. Nonzero pages
  and the pinned lowest stack page are untouched; nonresident pages are not
  faulted just to test them. A new `pagegive` unit test verifies live TLS and
  zero-TLS semantics across the call. Measured effect is modest (188 vs
  192 KiB per new backend stack VMA after full connection init, 176 vs 192 KiB
  on baseline workers), because backend bootstrap touches most of the static
  TLS block, so this is not presented as a large floor win.

`pgrust: memctx` at 500 idle connections (fresh server, `SELECT 1;`, 12 s
settle): context forest grand total **413,704 → 330,624 B/conn** and
process-wide context blocks **209,651,360 → 168,111,360 B** (−83,080 B/conn);
the three affected roots read MessageContext 16,384 B (used 1,040),
SysCacheShapeMemos 8,192 B (used 1,760), OpClassCache 8,192 B (used 1,176);
relcache global heap (122,320 B) and the two CacheMemoryContext roots
(97,280 + 49,672 B) are unchanged. Live 1k/5k/5k+64 soak comparisons against
the same-base HEAD binary and opt-out numbers are in the W128 section of
[`idletail-5k-results.md`](idletail-5k-results.md). At 500 the probe delta was
1.0094 MB/conn on the final artifact. The ≤1 MB/conn target is still unmet at
1k/5k (+0.083/+0.203 MB/conn measured); remaining gap is dominated by the
relcache/catcache roots plus ~0.44–0.56 MB/conn residual pool/allocator
geometry and ~0.19 MB/conn thread stack/TLS blocks.

## W223 follow-up: Hearth pool observability (2026-12-28)

This is an observability-only change (no behavior change, no new live
measurement): the W64/W128 recommendation 4 Hearth pool surface is now
implemented. `pagepool::accounting()` exposes a safe read-only snapshot
(allocator choice/env/hearth_default/pool_allocates/pool_on, `Stats`, present
sweep resident bytes/age, idle-tail default/switch/active and counters/times),
with `pgrust: memctx` appending four bounded `memctx: pool ...` lines and the
optional `pgrust_memory_pool` SQL view/function (OID 9082) reporting the same
fields as `kind/name/value/source/note` rows; `pgrust_memory_settings` adds
`pool_idle_tail` and `pool_peak_release` env rows. Pool off reports zeros/off
and NULL resident rows. **Honest gaps remain:** the ≤1 MB/conn target is still
unmet (W123/W128 still measure ~1.08–1.26 MB/conn), no per-connection
live/stack reduction was done in W223, `memctx` stack `high_water_kb` and the
broker `thread_stacks`/`allocator_retained` gaps above remain, mimalloc fields
remain mimalloc-specific, and W223 itself added no `postgres_exporter` metric
or Grafana dashboard panel (the optional view is queried from `queries.sql`
§11).

## W229 follow-up: Hearth pool metrics + dashboard (2026-12-28)

W229 surfaces the W223 `pgrust_memory_pool` accounting as production
observability without changing behavior or memory use (W231 later
live-validated this surface on a fresh main artifact):
`deploy/monitoring/postgres_exporter.yml` and `metrics_queries.sql` now export
26 diagnostic
`pgrust_memory_pool_*` gauges (claimed/warm_free/lazy_committed/in_use_total/
resident/warm_target/moved_vmas bytes; warm split by `part`: zero/dirty/
central/shelved/dead/stranded/parked/waste; in-use bytes by 16 `tag` labels;
allocator/build/pool/idle-tail flags; cumulative idle-tail
cuts/runs/bytes/defers/splits/stops/ns/max_ns; allocator info label
`hearth`/`mimalloc`; resident sweep age; warm-free share of claimed bytes),
requiring a superuser to
apply `scripts/memory-broker-views.sql` first. The W217 Grafana dashboard
gains a Hearth memory-pool row (10 panels, ids 55–64) and the static validator
covers all 36 SQL names (10 original alert-contract metrics + 26 diagnostics;
no new alert rule/threshold) plus a 105-expression `promtool check rules`
pass in the cached digest-pinned Prometheus image. In the dashboard,
`claimed_bytes` vs `warm_free_bytes`/`in_use_total_bytes`/`resident_bytes`
and the warm split/per-tag panels expose the retained pool estate; idle-tail
active/counters show whether `PGRUST_POOL_IDLE_TAIL` is giving tail bytes
back (the W64/W128 ~0.94 MB/conn release at 500 connections), and the
warm-free share stat summarizes retention at a glance. **Honest limits:**
static validation only — no live `postgres_exporter`/Prometheus/Grafana
scrape or render, no live Linux SQL execution of the new queries — and this is
observability only: the ≤1 MB/conn target is still unmet (~1.08–1.26 MB/conn
in W123/W128), no per-connection live/stack reduction was done, mimalloc
fields remain mimalloc-specific (Hearth fields read zero/off under mimalloc),
and multi-host/clean-host/x86_64/hosted validation remains open.

## W231 follow-up: Hearth pool observability live validation (2026-12-28)

W231 closed the W223/W229 live-validation gap by building a fresh Linux
aarch64 fast-profile artifact from current main `adece599da` (builder
`w168-arm64-builder:rust1.96`, isolated cloned caches; `postgres` SHA-256
`d92fb1bb...`) and running it in disposable `postgres:18 --network none` as
non-root `postgres`: superuser-applied `scripts/memory-broker-views.sql`,
`pgrust: memctx` bounded pool lines (existing lines preserved), non-superuser
rejection, `pgrust_memory_pool`/`pgrust_memory_settings` rows (50 pool rows,
`pool_idle_tail`/`pool_peak_release` rows), grant/execute/view SELECT
semantics, coherent pool-stat movement under a small workload plus concurrent
sessions, all five W229 SQL queries as superuser and least-privilege role,
and a real cached `postgres_exporter` 0.21.1 scrape emitting all 26
`pgrust_memory_pool_*` names (48 series, `pg_up 1`, query-load-error 0). A
`PGRUST_ALLOCATOR=mimalloc` leg confirmed pool-off zeros/off and SQL NULL
resident rows (W229 resident query returns 0 rows). **Observability is now
live-validated; per-connection memory behavior is unchanged and the ≤1 MB/conn
target is still unmet** (~1.08–1.26 MB/conn in W123/W128): no live/stack
reduction was done, mimalloc-specific fields remain limited, and the evidence
is one local arm64 Docker host/fast-profile instance with no live
Prometheus/Grafana render (and no x86_64/clean-host/multi-host/hosted CI).
Details are in
[`observability-live-results.md`](observability-live-results.md) W231 and
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w231-live-memory-observability/`.

## W237 follow-up: stack / thread-stack / allocator-retained accounting (2026-12-28)

W237 closes the remaining code-completable accounting gaps from W223/W231,
without changing per-connection memory behavior or claiming any reduction.
Source changes: `pagegive` (safe process-wide stack census), `postgres`
`stack_mem`/`memctx`, `memruntime`, `allocarena`, `gravity_hosts` membroker
pool/view rows and `scripts/memory-broker-views.sql` comments; no OUT-column
change and no monitoring exporter/dashboard change.

- **`memctx` stack census fixed.** `stack_mem::stack_census` had a
  pre-existing `Vec<i32>` type-inference bug: `mincore` wrote one `u8` tag per
  page but the loop read `i32` values (four page tags each), and the pinned
  lowest page (`pagegive::pin_thread_stack` mlock) was counted as charged
  stack. Live before: `region_kb=368188 resident_kb=52 high_water_kb=368188`
  (latent tag-width bug masked by the pin page at index 0). W237 types the
  tag vector as `Vec<u8>` and excludes an isolated pinned low page from
  `high_water` (a genuinely contiguous deep stack still counts it), adding
  `pin_excluded_kb`. Live after: `stack region_kb=368188 depth_now_kb=148
  resident_kb=192 dirty_kb=192 high_water_kb=192 pin_excluded_kb=4` across all
  three legs. Semantics are now explicit: `region_kb` is the virtual pthread
  reservation (guard excluded), `depth_now_kb` the current frame depth,
  `resident_kb`/`dirty_kb` actual resident pages (mincore), and
  `high_water_kb` the deepest touched page excluding an isolated pinned page.
- **Process-wide `thread_stacks` measured** (`pagegive::thread_stacks()`,
  Linux `/proc/self/smaps`): counts main `[stack]` plus pthread stacks
  (anonymous `ac`/no-huge `rw-p` runs after anonymous guard VMAs, excluding
  <64 KiB signal-altstack-sized guarded chunks); reports mapped virtual bytes,
  resident Rss, main/largest/locked bytes. `pgrust: memctx` adds
  `stacks regions=... mapped_kb=... resident_kb=... main_mapped_kb=...
  main_resident_kb=... largest_mapped_kb=... largest_resident_kb=...
  locked_kb=... source=proc_smaps` (live default/Hearth: 47–49 regions,
  ~14.5 GB mapped virtual, ~8.3–8.8 MB resident Rss, ~188–200 KiB largest
  resident, ~192 KiB locked). `pgrust_memory_pool` gains kind `stack`
  (8 rows: `regions`, `mapped_bytes`, `resident_bytes`,
  `main_mapped_bytes`, `main_resident_bytes`, `largest_mapped_bytes`,
  `largest_resident_bytes`, `locked_bytes`; NULL/source `unavailable` off
  Linux). The broker `pgrust_memory_reconcile` term `thread_stacks` is now
  measured resident Rss instead of NULL, plus info rows
  `thread_stacks_mapped`, `allocator_resident`, `mimalloc_resident`,
  `pool_present`, `pool_present_free`; `threads` notes the correspondence.
- **`allocator_retained` defined and improved.** The process-wide retained
  accounting is explicitly `max(0, allocator_resident - live_used +
  not_resident_heap)` with `live_source=allocator_count` only when
  `PGRUST_ALLOC_COUNT=1` armed the allocator wrapper, else `accounts_door1`
  (door-1 account heap); `pgrust: memctx` and `pgrust_memory_pool` kind
  `retained` (14 rows) expose every input, `method=resident_minus_live_plus_not_resident`,
  and `resident_source`. Under Hearth, `allocator_resident` is the Hearth pool
  present bytes (`resident_source=hearth_pool_present`), and
  `pool_present_free` is the present sweep's directly measured free-run lower
  bound (excludes thread shelves, central lists and small-tier free slots);
  under mimalloc, named `[anon:mimalloc]` mappings are used when the kernel
  supports `PR_SET_VMA_ANON_NAME`, else W237 falls back to mincore over the
  pgrust arenas' committed 64 KiB slices (`allocarena::for_each_committed_range`;
  `resident_source=allocarena_committed_slices`, as on this OrbStack kernel
  where no `[anon:mimalloc]` VMA names appear). Live mimalloc leg now reports
  real nonzero `allocator_resident` (~160–192 MB), `retained` (~117–134 MB)
  and `allocator_retained` (~130–132 MB) instead of the earlier 0 fallback;
  default Hearth reports ~137–219 MB resident and ~108–121 MB retained.
  **Honest limits:** this remains a composition, not an allocator-internal
  Hearth retention statistic; the mimalloc committed-slice fallback excludes
  the `allocarena::own` cache-image range and mimalloc OS arenas when
  `PGRUST_ALLOC_ARENAS=0` (then resident is unavailable rather than faked).
- **SQL/live validation.** Fresh Linux aarch64 fast-profile artifact
  (`postgres` SHA-256 `a7010bd7...`) built with W231's isolated-cache method
  and validated in disposable `postgres:18 --network none --user postgres` on
  three legs (default Hearth, `PGRUST_ALLOCATOR=mimalloc`,
  `PGRUST_ALLOC_COUNT=1`): superuser-applied views, both `memctx` captures,
  grants/non-superuser rejection, 72-row `pgrust_memory_pool` across 8 kinds
  (was 50/6), coherent snapshots across workload/concurrent sessions/idle,
  `pgrust_memory_reconcile`/`pgrust_memory_accounts` new fields, all five W229
  SQL queries and full `metrics_queries.sql` (`rc=0`, no ERROR), no
  panic/assert/crash; validation **723/723 checks PASS**. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w237-memory-accounting-gaps/`.
- **Honest limits:** accounting only — **≤1 MB/conn target still unmet**
  (~1.08–1.26 MB/conn in W123/W128; no live/stack reduction in W237); single
  local arm64 Docker/fast-profile host, no x86_64/clean-host/multi-host/hosted
  CI; optional views still require superuser apply; `thread_stacks` is a
  Linux smaps estimate (not macOS), and `allocator_retained` remains an
  accounting composition (mimalloc fallback coverage above; Hearth has no
  allocator-internal retained stat); no exporter metric/dashboard change or
  live Prometheus/Grafana scrape in W237 (W229/W231 surfaces unchanged; view
  filters keep the 26 pool metrics / 48 series intact).

## W239 follow-up: per-connection floor reduction below 1 MB/conn (2026-12-28)

W239 attacks the remaining live/stack estate with four bounded changes, after
profiling the W237 artifact (`postgres` SHA-256 `a7010bd7...`) with the
accurate `memctx` stack/stacks/retained accounting:

- **Session roots start small** (`crates/_support/mcx/src/lib.rs`):
  `mcx::session_root` now uses the existing 1 KiB small first block
  (`ALLOCSET_SMALL_INITSIZE`, C's AllocSet small start) instead of the 8 KiB
  default keeper; it still grows geometrically to `MAX_BLOCK_SIZE` on demand.
  Added `MemoryContext::new_start_small_wholesale` for the idle-reset
  `GravityPointRun` root. New unit test
  `session_root_starts_small_and_grows_on_demand`.
- **Lazy init-file relcache L1 shells** (`relcache/src/initfile.rs`): the L2
  routing loader still publishes/adopts the shared `RelCoreShared` for every
  init-file entry, but inserts only the 22 **nailed** entries into the
  backend's L1 relcache; non-nailed entries stay one shared-L2 lookup away and
  take their shell through the existing `miss_via_l2` path (the same path
  idle passivation uses) on first use. This drops per-backend relcache entries
  from **139 to 28**, estimated relcache global-heap bytes from **122,320 to
  24,640 B/conn**, and `CacheMemoryContext` (relcache) from **49,672 to
  33,288 B/conn** while keeping the shared L2 core set unchanged.
- **Idle zero stack/TLS trim** (`postgres/src/passivate.rs`): W128 ran
  `pagegive::release_zeroed_stack_pages()` only once at thread spawn, before
  backend init writes/clears TLS slots. W239 runs the same safe trim (signals
  blocked, only all-zero private pages in the top 256 KiB stack/TLS window
  `MADV_DONTNEED`ed; live frames/nonzero pages untouched, zero-read semantics
  preserved) at the idle release stage and at passivation (for
  `pgrust.memory_release_idle=0`). Measured `memctx` stack resident
  **192 → 180 KiB/conn**; process-wide stack RSS saved ~12 KiB/conn.
- **Smaller per-session contexts**: MessageContext first block 16 → 8 KiB
  (C's `ALLOCSET_DEFAULT_INITSIZE`), PqComm send-buffer context sized 12 KiB
  so its header + 8 KiB send buffer fit one block (16 → 12 KiB), ErrorContext
  small child, TransactionAbortContext and RecordTransactionCommit scratch
  start small, and GravityPointRun starts 1 KiB wholesale. No semantics or
  query behavior changes; long messages/statements still grow on demand.

Artifact built from the modified worktree with W231/W237's isolated-cache
method (`w168-arm64-builder:rust1.96`, APFS-cloned caches, `cargo build
--locked --offline --profile fast-profile --target aarch64-unknown-linux-gnu
-p main_main -p initdb -p psql`, 60 s final; `postgres` SHA-256
`cd9de5b7c9371db05657145c1540b25e572c4599496b364ebfa0b4b25ed3d0f9`).
Measured in disposable `postgres:18 --network none --user postgres` on a fresh
cluster per leg with the same harness for baseline W237 artifact and W239
final (default Hearth + default-on `PGRUST_POOL_IDLE_TAIL`; raw-wire v3 idle
connections, one `SELECT 1;` per connection, 15–30 s settle, 8–10 s hold,
`/proc` RSS/PSS summed over supervisor + server child):

| N idle | Baseline RSS / PSS (MB/conn) | W239 final RSS / PSS (MB/conn) | Saving (MB/conn) | Threads / FDs final | Errors / timeouts / cancels |
|---|---|---|---|---|---|
| 100 | 0.7211 / 0.7211 | **0.5896 / 0.5897** | 0.1316 | 148 / 593 | 0 / 0 / 0 |
| 500 | 1.0069 / 1.0055 | **0.9018 / 0.9001** | 0.1051 | 548 / 2593 | 0 / 0 / 0 |
| 1,000 | 1.0622 / 1.0623 | **0.9219 / 0.9220** | 0.1403 | 1048 / 5093 | 0 / 0 / 0 |
| 5,000 | 1.1501 / 1.1500 | **0.8873 / 0.8872** | 0.2627 | 5048 / 25093 | 0 / 0 / 0 |

At 500 idle connections `pgrust: memctx` moved context forest grand total
**330,624 → 262,016 B/conn** (used 152,140 → 137,020), relcache entries
**139 → 28** with `est_global_heap_bytes` **122,320 → 24,640**, stack
resident **192 → 180 KiB/conn**; process-wide context blocks dropped
**168.1 → 132.7 MB** at 500 and **1841.2 → 1446.9 MB** at 5,000. Per-connection
thread/fd counts were unchanged (+1 thread, +5 fds per idle connection).

**Correctness/smoke (fresh W239 artifact, disposable `postgres:18 --network
none --user postgres`):** CRUD (insert/update/delete/select, unique/primary
key, join/group/having, numeric), DDL (create/alter/drop table/index/view/
sequence), temp table, savepoint/rollback, PREPARE/EXECUTE/DEALLOCATE,
catalog queries and cross-connection DDL invalidation all exited 0; official
`pg_checksums --check -D` on a `--data-checksums` cluster reported **950 files /
2,904 blocks / 0 bad checksums** (`rc=0`); `scripts/memory-broker-views.sql`
applied (rc 0) and `memctx`/`pgrust_memory_pool`/`pgrust_memory_reconcile`/
`pgrust_memory_settings` snapshots with 100 idle connections all rc 0; server
logs had 0 `ERROR`/`FATAL`/`PANIC`/cancel lines (only the expected shutdown
FATAL). Rust tests: mcx 231 (incl. new test), relcache 55, pqcomm 28, postgres
80, xact 26/1 ignored, backend_startup 23, gravity_exec 299 all pass;
clippy `-D warnings` on changed crates (gravity_exec with pre-existing
`tpde_elf_mapper` `missing_transmute_annotations` allowed because it is an
untouched dependency on this compiler), rustfmt clean on changed files,
security-ratchet unchanged (14076/13967/1130), doc-paths/script-lint clean.
Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w239-memory-reduction/`
(`README.md`, `measurements-summary.tsv`, raw `baseline/` and `new/` logs,
`validation/`, `logs/`, `art-final/`).

**Honest limits / remaining gap:** the ≤1 MB/conn target is met on these
measured default-config Linux arm64 fast-profile **idle** legs (100–5,000
connections), but this round does **not** close the 24–72 h soak,
5k+64 active-client, isolated-host p99, x86_64/clean-host/multi-host/hosted
CI, or full SQL-regression gates; the lazy-initfile change should still be
checked against cold-planning/EXPLAIN(BUFFERS) and workload
reactivation-latency suites (the `miss_via_l2` adopt path is the existing
passivation path, but W239 did not rerun the W123/W128 interleaved p99 probes).
Residual steady memory is still ~**0.40–0.45 MB/conn** allocator/Hearth-pool
geometry (small-tier free runs/shelves beyond idle-tail) plus ~0.25–0.29
MB/conn live contexts, 24 KiB/conn relcache heap and ~180 KiB/conn
stack/TLS/depth. Next steps: run the 5k+64 active and 24–72 h soak legs on
this artifact, run full regression/isolated-host p99 gates, then attack the
remaining Hearth small-tier retained geometry or active-session contexts if a
clean-host floor below ~0.9 MB/conn is required.

## Conclusions

1. **The per-connection floor is dominated by Hearth retained pool pages, not
   caches, stacks, snapshots, or plan memory.** At 500 idle connections with
   default Linux config, incremental steady RSS/PSS is **2.08 MB/conn**
   (2.15 MB/conn against post-cleanup floor): **1.87 MB/conn (90%) Hearth
   `anon-huge` pool pages**, **0.19 MB/conn (9%) thread stacks**, and
   <1% image/misc. Live mcx contexts are ~0.42 MB/conn plus ~0.12 MB/conn
   relcache global heap (~0.55 MB live total); ~1.5 MB/conn is allocator
   retention.
2. **The base process is ~253 MB RSS / 227 MB PSS at `max_connections=1000`**
   (`shared_buffers=16MB`), plus ~34.5 KiB per `max_connections` slot
   (218 MB at 100, 417 MB at 6000) and **~32–35 MB startup-retained memory**
   that the first idle session releases down to ~222 MB. W45's 425–436 MB
   baseline at `max_connections=6000` is reproduced.
3. **Passivation works but does not move RSS at this workload.** The 5 s
   timeout produced exact passivation log counts and dropped live relcache/
   catcache bytes (~120 KB/conn in `memctx` live totals), yet the 25 s steady
   RSS/PSS floor is identical to warmed steady state because the default
   1 s idle release already returned what the warm pool releases on idle and
   the freed cache blocks remain in the pool.
4. **The ~1 MB/conn excess is a Linux allocator-default issue, not an
   architecture ceiling.** Enabling `PGRUST_POOL_IDLE_TAIL=1` cuts Hearth's
   steady floor by **0.94 MB/conn** at 500 connections to **1.13 MB/conn**
   (fresh-baseline accounting; 1.20 vs cleaned floor; N=100 is 0.82 / 1.18).
   `PGRUST_ALLOCATOR=mimalloc` reaches essentially the same steady RSS/PSS
   (~1.11 MB/conn delta), showing both paths recover the same ~0.94–0.97
   MB/conn Hearth-retained estate. This also explains the Linux-vs-macOS gap:
   macOS uses mimalloc and measured 1.81–1.91 MB/conn (debug build, RSS only),
   whereas Linux aarch64 defaults to Hearth and measured 1.89–2.31 MB/conn;
   this lab's Linux mimalloc steady delta is 1.11 MB/conn (fast-profile, PSS
   available), so allocator choice/retention is the main cross-platform
   difference (with build-profile/hold/maxconn caveats).
5. **Remaining gap to ≤1 MB/conn after idletail/mimalloc is ~0.1–0.2 MB/conn**
   at 500 connections: ~0.19 MB/conn thread stacks + ~0.55 MB/conn live
   contexts + ~0.35–0.45 MB/conn residual allocator/overhead. W128 cut the
   measured 1k/5k floor by a further ~0.07–0.08 MB/conn (context forest
   −83 KB/conn, stack/TLS −4 KB/conn), leaving ~+0.083/+0.203 MB/conn at the
   1k/5k final artifact. **W239** adds small-start session roots, lazy
   init-file relcache shells, idle zero-stack/TLS trim and smaller session
   contexts, measuring **0.590 / 0.902 / 0.922 / 0.887 MB/conn** at 100 / 500 /
   1,000 / 5,000 idle connections (paired baseline **0.721 / 1.007 / 1.062 /
   1.150**), so the measured idle floor is now below ≤1 MB/conn at all four
   scales; 24–72 h soak, 5k+64 active and isolated-host p99 gates remain open.
   Active query loops add ~2.1 MB per active connection while running (same
   pool mechanism); a sort statement adds ~25 MB transiently and retains
   ~19 MB past 1.5 s.

## Prioritized recommendations and next steps

1. **Adopted in W123: `PGRUST_POOL_IDLE_TAIL` is default ON for Linux Hearth**
   with explicit opt-out `PGRUST_POOL_IDLE_TAIL=0`/`false`/`off` (non-Linux
   defaults off; mimalloc ignores it; see `small.rs` `tail_env_on`). W66/W123
   evidence: ~0.81–1.26 MB/conn saved across 1k/5k/5k+64 pairs, 0 errors/
   timeouts/cancels, pagepool unit/integration tests pass, and reactivation
   probes show no consistent latency regression within shared-VM noise.
   Remaining gates: CRUD/DDL/SQL regression, isolated-host p99 certification,
   and 24–72h drift. `PGRUST_ALLOCATOR=mimalloc` remains the allocator-wide
   alternative (1.130 MB/conn at 5k idle in W123) requiring its own workload
   validation.
2. **Re-run the 5k Linux legs on your host/isolated lab and a 24–72h soak**
   (`PGRUST_POOL_IDLE_TAIL` now default-on, with an explicit `=0` comparison
   leg) to confirm the 1k→5k scaling and check drift. Keep the ≤1 MB/conn
   target honest; default-on still measures ~1.15–1.26 MB/conn (W123) until
   stack/live/residual-allocator work lands.
3. **Attack the remaining ~0.2–0.4 MB/conn live/stack estate only with
   measurements:** (a) thread reuse (`backend_thread_reuse=1` memory-policy
   knob, default 0; cpool D4682) for churn and active pools, checking parked
   heap bound; (b) stack RSS: per-backend 368 MiB virtual reservation is not
   physical, but ~52–192 KiB/conn actual stack and pin behavior are measurable;
   lower `max_stack_depth` alone does not help RSS; (c) per-backend large
   contexts (CacheMemoryContext 97+50 KB, MessageContext 64 KB,
   SysCacheShapeMemos 32 KB, OpClassCache 17 KB) and relcache global-heap
   entries (122 KB/conn warmed, 19 KB passivated) could be trimmed/cached
   further, but only ~0.5 MB total floor movable and requires care.
4. **Observability follow-ups (Hearth pool surface implemented in W223):**
   `pgrust: memctx` allocator fields are still mimalloc-centric
   (`current_rss` ~5 MB is not process RSS); the new Hearth fields come from
   `pagepool::accounting()`: `pgrust: memctx` appends bounded `memctx: pool ...`
   lines for allocator choice/env (`allocator`, `allocator_env`,
   `allocator_env_unknown`, `hearth_default`, `pool_allocates`, `pool_on`),
   `claimed`, `warm_free` with the `warm_zero/warm_dirty/central/shelved/dead/
   stranded/parked/waste` split, `lazy_committed`, `in_use_total` plus all 16
   tag rows, `resident` bytes/age from the last present sweep, and idle-tail
   default/switch/active/cuts/runs/bytes/defers/splits/stops/ns/max_ns/hist;
   the pool off reports zeros/off. `pgrust_memory_settings` adds
   `pool_idle_tail` (`PGRUST_POOL_IDLE_TAIL`, default on for Linux Hearth) and
   `pool_peak_release` (`PGRUST_POOL_PEAK_RELEASE`) rows beside the existing
   allocator/pool tenant switches, and `scripts/memory-broker-views.sql` adds
   the optional read-only `pgrust_memory_pool` view/function (reserved OID
   9082) exposing the same fields (values as text; resident bytes/age NULL
   before the first sweep). Still open: `memctx` stack
   `high_water_kb=368188` is distorted by `pagegive::pin_thread_stack`; the
   broker views' `thread_stacks` is unmeasured and `allocator_retained` is a
   coarse ledger term; no `postgres_exporter` metric or Grafana dashboard panel
   was added in W223 (the pool view is an optional SQL surface for
   `queries.sql` §11); W229 now exports the pool rows as diagnostic
   `postgres_exporter` gauges and adds the Grafana Hearth memory-pool row
   (W229 static; **W231 live-validated** the views, `memctx` lines and real
   `postgres_exporter` scrape on a fresh main artifact, no new alert rule).
   mimalloc fields remain mimalloc-specific. The ≤1 MB/conn target is still
   unmet and no per-connection live/stack reduction is claimed here.
   **W237 update (2026-12-28):** the remaining accounting gaps above are
   addressed — `memctx` stack `high_water_kb` pin distortion (and a mincore
   tag-width bug) fixed, process-wide `thread_stacks` measured and exposed in
   `memctx`/`pgrust_memory_pool`/`pgrust_memory_reconcile`, and
   `allocator_retained` defined with explicit sources plus a real Hearth
   free-present lower bound and mimalloc committed-slice fallback; see the
   W237 section. Still accounting-only, no per-connection live/stack
   reduction, mimalloc-specific gaps and the ≤1 MB/conn target remain.
5. **Retain the W45/D4 gates:** fixed 34.5 KiB/max_connections cost, startup
   cleanup ~32–35 MB, and 5 fd + 1 thread per connection should be documented
   in deployment sizing; run the 24–72h uninterrupted Linux soak after mitigation
   and include C PostgreSQL 18 PSS on identical hardware/config.

## Limitations

- **Short holds, idle workload**: 15–25 s plateaus and an 8 s active loop only;
  no 24–72h creep, reconnect storm, transaction churn, prepared statements,
  writes, or admission/queue stress. All active stats are informational on a
  shared OrbStack VM.
- **Container/arm64/fast-profile**: `rust:1.96-bookworm` on aarch64, W42/W45
  fast-profile artifact with default features and debug info, not release/full
  dist, not x86_64, not bare metal. No C PostgreSQL 18 comparison leg was run.
- **Raw-socket client for scale**: N idle connections were held by a throwaway
  Python v3 wire client; official/artifact `psql` was used for direct
  `pgrust: memctx` and memory-broker-view verification. Client processes ran in
  the same container but `/proc` sampling summed only the supervisor and
  server child; client memory was not included.
- **Baseline/background noise**: fresh-server baselines varied by ~10–35 MB
  because startup allocations and background autovacuum/checkpoint/purger
  activity overlapped early samples; one passivated N=100 fresh baseline read
  273.0 MB and one N=10 early run showed a transient 32 MiB VMA / +50 MB
  fluctuation. Tables use paired baselines and settled samples; small-N
  (1/10) numbers are noisier than N=100/500. Autovacuum template1 activity
  appeared at ~30 s in no-client logs.
- **Passivation timeout set to 5 s** (instead of default 60 s) to fit the lab;
  this verifies mechanism but may change timer coalescing/allocator timing.
  Warmed legs used timeout 60 s with one `SELECT 1` per connection rather than
  W45's repeated ~5 s query loop.
- **Idletail latency/throughput was measured only in short shared-VM labs**:
  W66 and W123 ran reactivation probes (0 errors; no consistent regression
  within shared-VM noise) and W123 validated the default-on/opt-out memory
  pairs, but there is still no isolated-host p99 certification, CRUD/DDL/SQL
  workload regression gate, or 24–72h soak for default-on idletail or Linux
  mimalloc.
- **`memctx` probes perturb one connection**: the designated connection's
  `pgrust: memctx` query re-arms its idle timer and adds a small transient
  allocation; per-conn live numbers are representative, not exact accounting
  of every backend. `process-wide mcx context blocks` parser captured bytes
  only (209,651,360 B at 500 warmed); broker-view numbers were taken at ~9 s
  on 100 connections before full plateau.
- **Shared VM**: other swarm containers consumed CPU/RAM concurrently; guest
  wall time matched host wall time for retained legs, but active throughput
  (431k `SELECT 1` / 8.5 s) and latency are not isolated benchmarks.
