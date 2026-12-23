# Reproducible benchmark baseline vs native PostgreSQL 18 (W46)

Status: **local Linux aarch64 container baseline, 2026-12-22 (W46 / G8)**.
This is the first recorded run of `scripts/bench/reproducible_bench.sh` against
the W42 `fast-profile` pgrust Linux artifact and native PostgreSQL 18 in the
same container. It is **advisory local evidence, not a CI gate baseline**: the
runner is a shared macOS/OrbStack host, not a dedicated Linux performance
runner, and several timings exceeded the noise threshold in
`docs/production/performance-gates.md`. The README's ClickBench/ClickHouse
claims remain **unverified**; this suite is the in-tree small synthetic
analytical fixture + 8 queries, not ClickBench/TPC-H/TPC-DS/TPC-C.

Outcome: the harness ran **unmodified**; pgrust `fast-profile` executed the
analytics suite in both `heap` and `columnar` storage modes and the pgbench
OLTP suite; all 8 analytical queries returned identical result digests across
native PG18.7, pgrust heap, and pgrust columnar over all 6 interleaved blocks
(30 timed samples per query per engine); every pgbench run reported 0 failed
transactions. No blocking harness bugs were found.

## Environment and artifacts

| Item | Value |
|---|---|
| Host | macOS arm64 (`Darwin 27.2.0`, Apple M5 Max), shared host; host load was high/co-tenant during the session |
| Container | Docker image `postgres:18` (`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`), user `postgres` (uid 999), Debian GNU/Linux 13 (trixie), glibc 2.41, kernel `7.2.12-orbstack-00394-gbecdd6130068` aarch64 |
| Container limits | `--cpus 4 --memory 4g --memory-swap 4g`; cgroup `cpu.max=400000 100000` (4 CPUs), `memory.max=4294967296`; `nproc` reports 18; cgroup `memory.peak` observed ~1.07 GB |
| pgrust binary | W42 `fast-profile` artifact at `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/`, `postgres` SHA-256 `0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038`, `initdb` `fc48998e...`, `psql` `cba36f45...` |
| pgrust server version | `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit` |
| Client tools (both engines) | Official PostgreSQL 18.7 from `postgres:18`: `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)`, `pgbench (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)` |
| Native PG18 server version | `PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5) on aarch64-unknown-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit` |
| Driver / checkout | `scripts/bench/reproducible_bench.sh` v1.0 at commit `d854ef69ff1908bcd829fdc5d9e27e254a189d84` (clean before this report). Raw `metadata.json` recorded `repo.commit=unknown` because the worktree `.git` pointer was outside the container mount; the checked-out commit is the value above. CPU model also was `unknown` in container `/proc/cpuinfo`; host model is from `sysctl`. |
| Fixture / query SHA-256 | `ad48676b36d402701dc8afbab8e04aded96412c91d9306aa683b7150772bd53f` (from driver `metadata.json`) |
| Fixture | `scale=1`, `seed=w11-v1`: 200,000 `events`, 2,000 `tenants`, 20,000 user id space, no indexes or constraints; ANALYZE included |

pgrust-specific runtime setup (required/documented by the W42 live harness and
README): `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
`PGRUST_PGSHAREDIR=/pgrust/share`, `-c io_method=sync`,
`-c max_stack_depth=60000`. pgrust logs an expected fallback:
`io_uring buffer reads unavailable (io_uring_setup: errno 1); falling back to
posix_fadvise readahead`, and arms a memory watchdog at 4096 MB from cgroup
`memory.max`. `io_method=sync` was set for both engines. Native PG18 cannot
accept `max_stack_depth=60000`, so it ran with its maximum `7680` kB; this is a
pgrust-specific requirement, not a matched setting.

Container lifecycle / commands (summary; temp dirs `$WORK` on host, outputs in
`/work/out/final` inside the container):

```bash
docker run -d --name w46-bench --user postgres --cpus 4 --memory 4g --memory-swap 4g \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w46-bench-baseline:/repo:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile:/pgrust:ro \
  -v "$WORK/work":/work -w /work postgres:18 sleep infinity

# pgrust initdb/run (unprivileged postgres user)
ulimit -s 65520
RUST_MIN_STACK=33554432 /pgrust/initdb -D /work/pgrust/data \
  --no-locale --encoding UTF8 -U postgres -A trust
PGRUST_PGSHAREDIR=/pgrust/share RUST_MIN_STACK=33554432 \
  /pgrust/postgres -D /work/pgrust/data -k /work/pgrust/sock -p 55432 \
  -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 \
  -c shared_buffers=128MB -c max_worker_processes=8 \
  -c max_parallel_workers=8 -c max_parallel_workers_per_gather=2

# native PG18 initdb/run
/usr/lib/postgresql/18/bin/initdb -D /work/pg18/data \
  --no-locale --encoding UTF8 -U postgres -A trust
/usr/lib/postgresql/18/bin/postgres -D /work/pg18/data -k /work/pg18/sock -p 55433 \
  -c listen_addresses= -c io_method=sync -c shared_buffers=128MB \
  -c max_stack_depth=7680 -c max_worker_processes=8 \
  -c max_parallel_workers=8 -c max_parallel_workers_per_gather=2

# test databases (never postgres/template*)
# bench_pgrust on socket /work/pgrust/sock:55432; bench_pg18 on /work/pg18/sock:55433
```

Both servers were started at `2026-12-22T05:05:52Z` and remained up while the
driver was invoked sequentially per block. This measured the **warm-server /
warm-OS-cache** state (no OS cache drop, no server restart between blocks);
each query/OLTP run still passed `--init` and had 2 untimed warmup runs.

Driver commands used for each block:

```bash
# analytics (per engine; storage=heap for PG18 and pgrust, columnar for pgrust)
bash /repo/scripts/bench/reproducible_bench.sh \
  --host SOCK --port PORT --user postgres --database DB \
  --schema w11_bench --suite analytics --storage heap|columnar --init \
  --scale 1 --seed w11-v1 --warmups 2 --reps 5 \
  --pg-bin /usr/lib/postgresql/18/bin --output /work/out/final/RUN

# OLTP default check (3 interleaved blocks)
bash /repo/scripts/bench/reproducible_bench.sh \
  --host SOCK --port PORT --user postgres --database DB \
  --schema w11_bench --suite oltp --init --scale 1 \
  --oltp-workload tpcb-like --protocol simple --clients 1 --threads 1 \
  --transactions 200 --warmups 2 --reps 5 \
  --pg-bin /usr/lib/postgresql/18/bin --output /work/out/final/RUN

# extended OLTP (3 interleaved blocks; longer 1000 tx/client run)
# same flags with --schema w11_oltp --transactions 1000
```

Analytics were run in 6 interleaved blocks (blocks 1-3 and 4-6), cycling order
across `PG18 heap`, `pgrust heap`, and `pgrust columnar` rather than grouping
one engine first. Each engine thus contributed 6 blocks x 5 timed reps = 30
samples per query. Container `/proc/loadavg` was 0.75-1.34 during the matched
blocks, but the shared host still showed co-tenant CPU contention (see caveats).

## Matched server configuration (PG18 vs pgrust)

Portable GUCs were passed identically on both server startup commands
(`shared_buffers=128MB`, `io_method=sync`, `max_worker_processes=8`,
`max_parallel_workers=8`, `max_parallel_workers_per_gather=2`), with other
portable values left at their equal in-tree defaults. The table below records
the exact values observed by the driver in `metadata.json`.

| GUC | Native PG18.7 | pgrust 0.4-beta |
|---|---|---|
| `shared_buffers` (raw `metadata.json`) | `16384 8kB` (128 MB) | `16384 8kB` (128 MB) |
| `work_mem` / `maintenance_work_mem` | `4096 kB` / `65536 kB` | `4096 kB` / `65536 kB` |
| `effective_cache_size` | `524288 8kB` (4 GB) | `524288 8kB` (4 GB) |
| `random_page_cost` / `seq_page_cost` | `4` / `1` | `4` / `1` |
| `max_connections` | `100` | `100` |
| `max_worker_processes` | `8` | `8` |
| `max_parallel_workers` | `8` | `8` |
| `max_parallel_workers_per_gather` | `2` | `2` |
| `io_method` | `sync` | `sync` |
| `jit` / `synchronous_commit` | `on` / `on` | `on` / `on` |
| `max_stack_depth` | `7680 kB` (PG max) | `60000 kB` (pgrust required) |
| pgrust-specific defaults | n/a | `pgrust.condition_cache=full`, `pgrust.dict_filter_cache=on`, `pgrust.zone_store=on`, `pgrust.allocator=hearth`, `pgrust.regex_re2_linked=on`, `pgrust.condition_cache_size=65536 kB` |

Note: an initial exploratory run with engine defaults (before explicit matching)
had pgrust `max_parallel_workers=16` and `max_parallel_workers_per_gather=4`
versus PG18 `8`/`2`; it is excluded from the baseline numbers below. The
baseline uses the matched settings above. pgrust-specific cache GUCs have no
native PG counterpart and were left at pgrust defaults; their contribution was
not ablated here.

## Analytical suite results (warm state, n=30 samples/query/engine)

Times are client-observed `psql \timing` wall milliseconds including result
formatting for tiny result sets; p50/p95 are nearest-rank across all 30 timed
samples (6 blocks x 5 reps). "Speedup" is PG18 p50 / pgrust p50 (>1 means
pgrust faster). Raw per-rep samples are not committed; they were produced in
`/work/out/final/*/raw/` and summarized here.

| Query | PG18.7 heap p50 / p95 (ms) | pgrust heap p50 / p95 (ms) | Heap speedup | pgrust columnar p50 / p95 (ms) | Columnar speedup |
|---|---:|---:|---:|---:|---:|
| q01_scan_window | 4.378 / 5.459 | 1.673 / 1.944 | 2.62x | 0.190 / 0.355 | 23.04x |
| q02_group_aggregate | 10.673 / 13.849 | 3.999 / 5.864 | 2.67x | 1.043 / 1.298 | 10.23x |
| q03_join_aggregate | 14.285 / 17.586 | 4.739 / 5.233 | 3.01x | 1.482 / 2.330 | 9.64x |
| q04_topn_sort_limit | 7.974 / 10.711 | 2.169 / 2.795 | 3.68x | 0.710 / 0.857 | 11.23x |
| q05_string_expressions | 6.046 / 7.093 | 3.042 / 3.647 | 1.99x | 0.271 / 0.332 | 22.31x |
| q06_date_expressions | 48.255 / 84.907 | 2.711 / 3.270 | 17.80x | 1.250 / 1.512 | 38.60x |
| q07_selective_scan | 4.285 / 5.723 | 1.877 / 2.221 | 2.28x | 0.177 / 0.293 | 24.21x |
| q08_count_distinct_topn | 25.601 / 32.869 | 9.473 / 17.234 | 2.70x | 2.906 / 3.387 | 8.81x |

Summary:

- pgrust **heap** vs native PG18 heap: geomean p50 speedup **3.38x**
  (range 1.99x-17.80x); geometric mean p95 speedup **3.47x**.
- pgrust **columnar** vs native PG18 heap: geomean p50 speedup **16.18x**
  (range 8.81x-38.60x); geometric mean p95 speedup **15.61x**.
- pgrust columnar vs pgrust heap: geomean p50 speedup **4.79x**.
- Equivalently, pgrust/PG18 p50 wall-time ratios were ~0.296 for heap and
  ~0.062 for columnar.

Correctness: all 8 query result SHA-256 digests were identical across PG18.7
heap, pgrust heap, and pgrust columnar in every block (all 8 queries x 3
engines x 6 blocks), and fixture row counts were 200,000 `events` / 2,000
`tenants` on both engines. Digests:

```text
q01_scan_window         a59dd70a0fc8b26a829852fbd80b8bb06389186e23f6177a70b6daf57bf22e83
q02_group_aggregate     d11ec24df0721f435460b6b1010336b2c90500693991a85972d32b6959a067bc
q03_join_aggregate      8139a9de1ed22c9f6a22cb41bc2f6a827d0aa03f15a142226ced8a90e89e36bf
q04_topn_sort_limit     1aadd7a5347465dede950bc66adab53e6b16a494202d03aa13da0c7839c2df1f
q05_string_expressions  78852c6f35202a6dd56cef6c4b842922dfb1f2cb1973d7421ac68e92910a5c19
q06_date_expressions    c68875b61031efa669929d317805af63c684870a5be3eee5a096e598cfb1072f
q07_selective_scan      3e958b8fa40d0e515d445cf51b95351eabd70b2afd1234a9a61fa5e0a61dc056
q08_count_distinct_topn  839d7c400dabb0e2e2df0f69517217b6db98ed5718043c7071a399a071bd06be
```

Noise: several per-query CVs exceeded the performance-gate 10% threshold,
notably pgrust heap `q02` (41.7%, one slow outlier; max 13.855 ms),
pgrust heap `q08` (23.4%), pgrust columnar `q01` (27.5%), `q03` (19.7%),
`q07` (44.9%, max 0.622 ms), and PG18 `q06` (19.0%). Sub-millisecond pgrust
columnar timings are dominated by client/round-trip fixed overhead and fixed
noise floors; treat relative percentages there as indicative only. The large
absolute gaps (e.g., PG18 q06 48 ms vs pgrust 1.25-2.71 ms) are much larger
than host jitter.

## OLTP pgbench results (warm state, n=15 samples/engine)

Both engines ran official `pgbench` 18.7 `tpcb-like`, scale 1, 1 client, 1
thread, simple protocol, deterministic `--random-seed=42`, 2 warmups and 5
timed reps per block across 3 interleaved blocks. Every run processed all
transactions with **0 failed transactions**. Latency p50/p95 are from the
per-transaction pgbench log (`-l`), aggregated across reps as the driver's
per-run p50/p95 samples.

Extended run (`--transactions 1000`, ~0.2-0.5 s per timed run):

| Metric (per timed run) | PG18.7 mean / median / CV | pgrust mean / median / CV | pgrust/PG18 mean / median |
|---|---:|---:|---:|
| Throughput TPS | 4779.4 / 5184.8 / 21.5% | 3455.4 / 4192.7 / 29.2% | 0.723 / 0.809 |
| Latency average (ms) | 0.227 / 0.193 / 39.2% | 0.318 / 0.239 / 33.6% | 1.403 / 1.238 |
| Transaction latency p50 (ms) | 0.205 / 0.181 / 31.0% | 0.274 / 0.229 / 25.6% | 1.336 / 1.265 |
| Transaction latency p95 (ms) | 0.350 / 0.253 / 82.0% | 0.648 / 0.302 / 69.3% | 1.852 / 1.194 |

Default-driver run (`--transactions 200`, ~0.1 s per timed run, 15 samples):

| Metric | PG18.7 mean / median / CV | pgrust mean / median / CV | pgrust/PG18 mean / median |
|---|---:|---:|---:|
| Throughput TPS | 3192.7 / 2652.2 / 33.2% | 2638.9 / 2410.1 / 24.1% | 0.827 / 0.909 |
| Latency average (ms) | 0.346 / 0.377 / 31.6% | 0.399 / 0.415 / 22.4% | 1.151 / 1.101 |
| Latency p50 (ms) | 0.292 / 0.310 / 28.7% | 0.321 / 0.337 / 18.1% | 1.099 / 1.087 |
| Latency p95 (ms) | 0.673 / 0.576 / 59.4% | 0.911 / 1.078 / 43.6% | 1.354 / 1.872 |

OLTP is **noisy/inconclusive** on this shared host: CV was 21-33% even with
1000 transactions/client, and block-level throughput shifted sharply between
blocks for both engines (block 1/2/3 TPS ranges: PG18 `4869-5295`,
`2098-5185`, `5174-5280`; pgrust `4193-4326`, `2710-4386`, `2148-2236`).
Median suggests pgrust TPS is ~0.81x PG18 and average latency ~1.24x higher in
this run, but the 200-tx and 1000-tx runs disagree on exact magnitude and both
exceed the noise threshold; do not treat these OLTP ratios as a stable
regression baseline without a dedicated runner. No pgrust crash, query error,
or transaction failure occurred.

## Harness validation and observations

- `bash -n scripts/bench/reproducible_bench.sh` and `shellcheck scripts/bench/reproducible_bench.sh` pass.
- `--plan` works; `--storage columnar` registered `pgrcolumnar` via the
  driver's guarded DO block and loaded the fixture with `USING pgrcolumnar`;
  pgrust's server log confirmed `gravity: columnar catalog loaded: 2 relations,
  2 generations, 1 parts... 0 errors`.
- `psql` 18.7 client connected to pgrust 18.6 server with no protocol issue;
  `\timing` parsing, 30-field JSON/CSV artifacts, pgbench log latency parsing,
  and failure-transaction checks all worked. All 30 run directories' metadata
  and results JSON parsed and all CSV rows had 7 fields.
- No blocking harness bug was found; no script/query changes were needed.
- Minor follow-ups observed (not changed in this baseline):
  1. Metadata `workload.storage` records the CLI `--storage` value; for an
     OLTP-only run with `--storage columnar` it would misleadingly label the
     heap pgbench tables as columnar (the OLTP result item itself hardcodes
     heap).
  2. Inside the container, git metadata was `unknown` because only the
     worktree files were mounted (the `.git` pointer was not); run artifacts
     should record the checked-out commit explicitly or mount/supply it.
  3. The default `--transactions 200` produces ~0.1 s timed runs at these
     rates, too short for stable OLTP ratios; the driver has no duration mode
     (`-T`) or automatic CV/noise flag, and no cross-run digest comparator.
  4. Server uptime/start time, cold-vs-warm state, OS cache-drop status,
     per-process server RSS/CPU, `perf stat` instructions/cycles, and on-disk
     table sizes are not recorded by the driver (runner-side extension still
     needed per performance-gates.md).

## Caveats and interpretation

- **Not a dedicated runner**: both engines ran in the same container, but the
  host was shared with other workloads; host CPU contention caused block-level
  throughput shifts and outlier samples even though container load average was
  ~1 during the matched blocks. Per `performance-gates.md`, results with
  CV > 10% are marked noisy/inconclusive; this is a smoke/first baseline, not
  a fail-capable gate baseline.
- **Synthetic tiny fixture**: scale 1 has 200,000 events / 2,000 tenants with
  no indexes. pgrust heap and columnar both beat native PG18 substantially on
  this fixture; the result is not evidence for ClickBench/TPC-H/TPC-DS claims
  or for larger/real datasets, and pgrust heap is a different engine path, not
  a claim of native PostgreSQL heap parity.
- **Warm state**: servers were started once at `2026-12-22T05:05:52Z`; no OS cache
  drop or fresh-server cold measurement is included. Fixture was reloaded by
  each `--init` block, and 2 warmups per query/run were discarded from stats.
- **Config scope**: matched portable GUCs as listed; pgrust-specific caches
  and `max_stack_depth=60000` were left at pgrust requirements/defaults.
  `shared_buffers=128MB` was explicitly set on both; `metadata.json`'s
  `gucs_selected` table above records the exact observed values.
- **Measurement overhead**: `psql` wall time includes client timing and
  sending small result sets; no server CPU time or instruction counts were
  captured. `memory.peak` is container-wide, not per-process pgrust RSS.
- Host sleep/clock check: container run timestamps from `2026-12-22T05:06:00Z`
  through `05:07:30Z` were continuous with per-run durations of ~1-3 s and no
  anomalous wall-clock gap during the measured blocks.

## Recommended next benchmark / performance work

1. Run this exact harness on a dedicated non-sleeping Linux runner (arm64 and
   x86_64) with fixed CPU governor/turbo, pinning (`taskset`/cpuset), and no
   co-tenant work; record the hardware fingerprint and use `--reps` >= 5,
   preferably multiple blocks. Only then treat p50/p95/TPS ratios as gate
   candidates.
2. Increase the fixture scale (e.g., `--scale 5` or `10`) and/or repetitions
   so pgrust columnar queries are well above the sub-millisecond client floor;
   report row counts, on-disk bytes, and load time alongside timings.
3. Extend OLTP sampling (`--transactions` >= 1000 or duration mode), add
   multiple clients/threads (e.g., 4/8/16) and `extended`/`prepared` protocol
   tests; keep the digest/failed-transaction validity checks.
4. Add runner-side metadata capture (server uptime, cold/warm flag, cache-drop
   policy, per-process RSS/CPU, `perf stat` if permitted, data size) and an
   automated cross-engine result-digest comparator + CV/noise classifier with
   output statuses matching `performance-gates.md`.
5. Ablate pgrust-specific GUCs (`pgrust.condition_cache`,
   `pgrust.dict_filter_cache`, `pgrust.zone_store`, parallel worker settings)
   against matched PG18 settings to attribute the heap/columnar speedups; do
   not claim README ClickBench/ClickHouse numbers from this synthetic suite.

---

## W189 addendum — bounded benchmark gate + local smoke baseline (2026-12-23, local arm64 Docker)

Status: **local Observed reference evidence on the same shared macOS/OrbStack
arm64 host, not a dedicated runner, not a production SLA, and not
ClickBench/TPC-H/TPC-DS/TPC-C.** The README ClickBench/ClickHouse/PGO claims
remain **unverified**. Evidence outside the repo:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/` (`README.md`,
`evidence-env.txt`, `SHA256SUMS`, `run1/`, `run2/`,
`run2-enforce-replay/`, driver logs). Repo artifacts:
`scripts/bench/bench_gate.sh`, `scripts/bench/bench_runner.sh`,
`scripts/bench/bench_gate_report.py`, `scripts/bench/test_bench_gate.sh`
(76 offline cases), `benchmarks/queries/expected-checksums.json`,
`benchmarks/queries/expected-results/*.result`,
`benchmarks/baselines/linux-arm64-smoke.json`, and
`.github/workflows/performance-bench.yml` (locally actionlint/YAML validated;
not dispatched on GitHub Actions because Actions is disabled here).

### Artifact and environment

- W168 full artifact `pgrust-0.4-beta-linux-aarch64.tar.gz`, tarball SHA-256
  `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`,
  `BUILD_INFO` commit `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (profile
  `dist`, features `main_main/full`, rustc 1.96.0, dirty=false); `postgres`
  binary SHA-256 `f360a123...d01aa8`. W189 gate checkout commit
  `c9721b643793c2a9b995ab7890a763dc7e91a231` based on main `053db1289d`;
  after `f1f6ea6c2e` main changed only psql/scripts/docs (plus W184 service),
  and W189 changed no server Rust, so the artifact server source is exact for
  this gate.
- Image `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  (multi-arch `postgres:18`), container `--user postgres --network none
  --cpus 4 --memory 4g --memory-swap 4g`, no published ports. Server
  `PostgreSQL 18.6 (pgrust 0.4-beta, build f1f6ea6) on
  aarch64-unknown-linux-gnu, 64-bit`; official PG18.7 `psql`/`pgbench`.
- Workload: fixed `w11-synthetic-smoke-v1`, scale=1 seed=w11-v1 (200,000
  events / 2,000 tenants), 8 golden checksummed queries on `pgrcolumnar` and
  heap, pgbench `tpcb-like` 1 client/1 thread simple protocol scale 1,
  `--iterations 5 --warmup 2 --transactions 500`, warm-server/warm-cache
  fresh cluster per run. Server VmHWM ~24,988 kB, cgroup memory.peak
  584–643 MB, `RUNNER_WALL_SECONDS` 8 s (Run 1) / 12 s (Run 2).

### Correctness and results (two live runs)

Both runs passed fail-closed correctness: fixture rows 200,000/2,000; all 8
query SHA-256 digests matched the golden manifest (and W46 PG18.7/pgrust
digests) in both columnar and heap; raw result/times/timed-output repeat
checks passed; pgbench failed transactions 0, client errors 0.

Run 1 (baseline observation; report `run1/report.json`):

- Columnar p50/p95/p99 range: q01 0.189/0.311/0.311 ms, q02
  1.005/1.078/1.078, q03 1.925/2.024/2.024, q04 0.738/0.763/0.763, q05
  0.235/0.314/0.314, q06 1.329/1.463/1.463, q07 0.170/0.204/0.204, q08
  3.031/3.212/3.212; aggregate 919.6 queries/s.
- Heap p50/p95/p99 range: q01 1.882/2.011/2.011, q02 4.219/4.434/4.434, q03
  4.952/5.094/5.094, q04 2.489/2.610/2.610, q05 3.189/3.844/3.844, q06
  2.839/2.948/2.948, q07 1.904/1.998/1.998, q08 18.507/19.817/19.817;
  aggregate 198.3 queries/s.
- OLTP: TPS p50 2089.0 (samples min 1845.2 / max 2294.1, CV 8.0%); latency
  average p50 0.479 ms, p95 0.542 ms, p99 0.542 ms; latency p50 p50 0.389 ms;
  latency p95 p50 1.112 ms (CV 23.1% noisy); latency p99 p50 1.630 ms.

Repeatability / variance (Run 2 vs Run 1, same host/artifact, baseline
compare report-only + history):

- Run 2 was slower and noisier on the shared host (W139 soak running):
  columnar p50 ratios 2.11x–4.25x (all columnar queries noisy, CV
  11.2%–65.9%), heap p50 ratios 1.06x–2.08x, OLTP TPS p50 1534.1 (0.734x,
  CV 28.6%).
- Default report-only Run 2 **PASSED** with 43 warnings: 35 comparisons
  skipped as `inconclusive-noisy`, 8 `regression-report-only` findings (heap
  q03/q04/q05/q06), 0 enforced. Offline replay of Run 2 raw with
  `--enforce-regression` (`run2-enforce-replay/report.json`) failed with
  exit 1 and 8 enforced failures — proof enforcement works and proof the
  shared-host baseline must not be enforced.

### Baseline policy

- `benchmarks/baselines/linux-arm64-smoke.json` is emitted from Run 1 with
  `status: local-observed-reference` and explicit notes; it records exact
  artifact/image/kernel/CPU config, fixture/query checksums, raw samples, and
  thresholds. It is **not a universal SLA** and is valid only as a local
  smoke reference.
- `--baseline FILE` always validates structure, kind, fixed scale/seed/query
  set, golden checksum equality, and fixture counts fail-closed; missing/
  malformed baseline or `--require-baseline` failure exits nonzero before
  Docker. Checksum mismatch against baseline always fails.
- Performance comparison defaults to report-only (`--max-regression-pct 25`,
  p50/avg absolute floor 1 ms, p95/p99 floor 2 ms, OLTP TPS floor 100 tps).
  `--enforce-regression` only fails non-noisy (CV ≤ 10%) and comparable
  (arch/image/kernel/CPU count match) comparisons; noisy comparisons are
  `inconclusive-noisy` and skipped; hardware mismatch is
  `skipped-incomparable`, per the policy above.
- `.github/workflows/performance-bench.yml` runs on Ubuntu x86_64 with the
  arm64 baseline validated fail-closed for format/checksums, performance
  comparison reported incomparable (so no flaky cross-arch fail), offline
  tests first, bounded inputs/timeouts, digest-pinned image, report artifact
  upload; hosted dispatch pending.

### Bugs/observations fixed vs W11/W46 baseline

- `reproducible_bench.sh` v1.1 adds p99 stats, per-query result rows,
  timed-output equality verification (stripped `Time:` lines must equal the
  reference result repeated `warmups+reps` times), and `oltp_storage=heap`
  metadata (W46 noted OLTP storage mislabel risk).
- `benchmarks/queries/expected-results/` golden outputs make fast-but-wrong
  answers fail even without a baseline; raw `*.result`/`*.times`/`*.timed.out`
  and fixture counts are cross-checked by the reporter.
- Runs still not covered/verified: ClickBench, ClickHouse comparison, TPC-H/
  TPC-DS/TPC-C, PGO build reproduction, full TPC/OLTP concurrency scale,
  dedicated Linux runner/x86_64 baseline, hosted Actions, perf/instructions/
  CPU-time/disk-size capture, cold-cache control, and production SLA.
