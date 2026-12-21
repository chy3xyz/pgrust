# Benchmarks

Status: **inventory + harness scaffolding** (2026-12-22). Nothing in this
directory is a verified production performance result. The top-level README
performance claims (ClickBench "up to 1,600x" vs PostgreSQL, "as much as 3x
faster than ClickHouse") are recorded as **unverified** in
[`docs/production/performance-gates.md`](../docs/production/performance-gates.md);
this repository does not currently contain the data, query text, runner, raw
outputs, or pinned environment needed to reproduce them.

## Verified inventory of assets in this checkout

All counts below were read from the tracked files in this checkout; no Rust
build, server benchmark, or published claim was executed to produce this
inventory.

| Path | What it is | Runnable today? | Notes |
|---|---|---|---|
| `benchmarks/pgo/README.md` | Documentation for the PGO training corpus and denylist rules. | Documentation only. | References `benchmarks/build-pgo.sh`, `scripts/release/linux-builder.sh`, and `scripts/release/pgo-train.sh`, which are **absent** from this checkout (see Missing assets). |
| `benchmarks/pgo/corpus/analytics-pulse.sql` | 88 analytical training statements, ids `J1`…`J88`, one per line. | Yes, via `psql` against a loaded fixture; not wired into CI. | Training corpus, not a measurement suite. Written from shape classes, not published benchmark queries. |
| `benchmarks/pgo/corpus/analytics-pulse-fixture.sql` | Deterministic SQL fixture ("pulse": 6 relations; 8M `events` default, 36 columns; SQL `generate_series`/`hashint8extended`/`md5`, no `random()` or external data). | Yes, on a server that supports the fixture (uses `pgrcolumnar`, `COPY TO/FROM` server-side scratch files). | Default load is ~3.7 GB for `events`; requires superuser and server-local scratch files; not a small CI fixture. |
| `benchmarks/pgo/corpus/analytics-pulse-engines.tsv` | Per-statement engine class (`w8` vs `default`) for the 88 analytical statements. | Input to `gen-corpus.sh`. | Shape-class assignment used by the PGO training vectors. |
| `benchmarks/pgo/corpus/oltp-generic.sql` | 20 transactional statement classes, ids `O1`…`O20`. | Yes, via `psql`; not a self-contained benchmark driver. | Statement-class list of record for PGO training. |
| `benchmarks/pgo/corpus/oltp-schema.sql` | Training fixture DDL for the transactional corpus (7 heap tables, 3 unique/btree indexes). | Yes, via `psql`. | Comments note intended pgrust schema constraints (`No PRIMARY KEY / NOT NULL on non-catalog relations`); do not treat as a generic pgbench schema. |
| `benchmarks/pgo/corpus/QUARANTINE.tsv` | Shape ids held out of emitted training vectors. | N/A. | Header-only in this checkout (0 quarantined rows). |
| `benchmarks/pgo/gen-corpus.sh` | Deterministic expander for the PGO corpus into profile-run SQL/pgbench-style files; re-runs the overlap lint; prints/writes corpus sha256. | Yes, no server required (`benchmarks/pgo/gen-corpus.sh <out-dir>`). | Emits SQL and `.pgbench` prepared-protocol scripts; does not run them. Determinism comes from fixed LCG seeds and SQL hash functions. |
| `benchmarks/pgo/lint-training-overlap.sh` + `.awk` | Mechanical proof that training statements do not overlap the denylist (exact canonical form and column-blind skeletons), plus self-test. | Yes (bash + awk only). | Verified locally: default run prints `PROOF disjoint - 148 training statements (146 distinct canonical forms) ... 0 of 156 denied ...` and exits 0; `--self-test` prints `self-test PASS (6 cases)` and exits 0. |
| `benchmarks/pgo/denylist/analytics-skeletons.sql`, `tpch-official.sql`, `tpcds-official.sql`, `oltp-official.sql`, `EXEMPTIONS.txt` | Column-blind skeletons / canonical-form sha256 hashes of published analytical, TPC-H (22 templates), TPC-DS (99 templates), and transactional statement vectors; exemptions currently empty. | Lint input only. | **Not runnable queries and not benchmark data**: the query text is deliberately not kept in this tree, and there is no data generator for TPC-H/TPC-DS/ClickBench. |
| `benchmarks/queries/fixture.sql`, `benchmarks/queries/queries/*.sql`, `benchmarks/queries/README.md` | New small synthetic analytical suite (schema + deterministic `md5` fixture, 8 queries) for heap vs `pgrcolumnar` vs native PostgreSQL 18 comparisons. | Yes, with official PostgreSQL 18 `psql` and a disposable test server/database. | Self-contained and honest; **not** ClickBench/TPC-H/TPC-DS. See `benchmarks/queries/README.md`. |
| `scripts/bench/reproducible_bench.sh` | New bash benchmark driver: configurable `PG_BIN`/connection, explicit test DB/schema safety checks, analytics suite setup/run via `psql \timing`, official `pgbench` OLTP suite, warmup + timed reps, metadata/JSON/CSV artifacts. | Yes (bash 3.2+; `--help`, `--plan`; requires `psql`/`pgbench` and a reachable server for run mode). | Only destructive mode is explicit `--init`, which drops/recreates only the validated test schema. |
| `crates/gravity/abi/benches/hostcall.rs` (`[[bench]]` in `crates/gravity/abi/Cargo.toml`) | In-tree ABI host-call microbenchmark (plain test with fixed iterations, not Criterion). | Requires Rust build (`cargo` bench/test target); not run in this task. | Microbenchmark only; no end-to-end server measurement and not wired into CI. |
| `crates/gravity/fn/tests/hostcall.rs` | P7 host-call microbenchmark as a test with fixed iterations. | Requires Rust test build; not run here. | Internal microbenchmark; not a benchmark gate. |
| `crates/gravity/backend/wasm/tests/bench.rs` | WebAssembly backend benchmark test. | Requires Rust/WASM test build; not run here. | Internal microbenchmark; not a benchmark gate. |
| `scripts/dev-build-matrix.py`, `scripts/analyze-cargo-timings.py` | Build-lane timing/inventory helpers and Cargo timing analyzer. | Yes (Python 3, no server). | Build/developer tooling, not database query performance. |

Related non-benchmark assets: `.github/workflows/ci.yml` has 5 jobs (xtask,
check-fast, lint-fast, check-dev, core tests) and no benchmark/performance job;
`.github/workflows/nightly.yml` mirrors `scripts/ci/verify-all.sh` and also has
no benchmark lane; `scripts/ci/verify-all.sh` has no benchmark lane. There is no
Criterion dependency or other `[[bench]]` target found beyond the ABI host-call
target above.

## What can be run today

From the repository root, without building Rust:

```bash
# PGO overlap proof and self-test (no server, no corpus emitted)
benchmarks/pgo/lint-training-overlap.sh
benchmarks/pgo/lint-training-overlap.sh --self-test

# Deterministic expansion of the PGO corpus into a scratch directory
# (does not execute the SQL; inspect and remove afterwards)
tmp="$(mktemp -d)"
benchmarks/pgo/gen-corpus.sh "$tmp"
ls "$tmp"
rm -rf "$tmp"

# New benchmark driver: plan only (validates args, contacts nothing, writes nothing)
scripts/bench/reproducible_bench.sh --plan \
  --database bench_test --schema w11_bench --suite analytics --storage heap

# Driver analytics against native PostgreSQL 18 (disposable test DB/schema)
scripts/bench/reproducible_bench.sh \
  --host /tmp --port 5432 --user postgres --database pg18_bench \
  --schema w11_bench --suite analytics --storage heap --init \
  --scale 1 --warmups 2 --reps 5 --output bench-results/pg18-heap

# Driver analytics against pgrust columnar (test DB already created; pgrust server)
PG_BIN=/path/to/pgrust/bin scripts/bench/reproducible_bench.sh \
  --host /tmp --port 5433 --user postgres --database pgrust_bench \
  --schema w11_bench --suite analytics --storage columnar --init \
  --scale 1 --warmups 2 --reps 5 --output bench-results/pgrust-col

# Driver OLTP via official PG18 pgbench built-in workload in the test schema
scripts/bench/reproducible_bench.sh \
  --database bench_test --schema w11_bench --suite oltp --init \
  --scale 1 --clients 1 --threads 1 --transactions 200 --warmups 2 --reps 5
```

Running the PGO analytics/training corpus end-to-end currently requires
manually loading `gen-corpus.sh` output with `psql` as shown in
`benchmarks/pgo/README.md`; the scripts that orchestrate training and the PGO
build (`scripts/release/pgo-train.sh`, `benchmarks/build-pgo.sh`) are not
present.

## Missing assets (verified absent)

- **ClickBench**: no data download/loader, no query text, no runner, no raw
  measurements, no pinned version or GUCs. The README claim cannot be
  reproduced from this checkout.
- **ClickHouse comparison**: no ClickHouse schema/query runner, version,
  hardware, or raw measurements for the "3x faster" claim.
- **TPC-H / TPC-DS / TPC-C**: only skeleton/hash denylist files under
  `benchmarks/pgo/denylist/`; no query text, no `dbgen`/`dsdgen` integration, no
  data, no runner, and no licensing/data-generation procedure.
- **PGO build reproduction**: `benchmarks/build-pgo.sh`,
  `scripts/release/linux-builder.sh`, and `scripts/release/pgo-train.sh` are
  referenced by `benchmarks/pgo/README.md` but do not exist in this checkout
  (`scripts/release/` is absent).
- **CI gate**: no benchmark/performance workflow, no baseline storage, no
  trend comparator, no runner-hardware fingerprint/self-hosted runner
  configuration, no `perf`/RSS capture, and no gate script in `scripts/ci/`.
- **Protocol support**: no `pg_stat_statements`/server-side CPU/instruction
  capture in the driver and no cold-cache control (OS page cache drop/fresh
  restart) beyond the caller starting a fresh server.
- **Test-DB lifecycle**: the driver does not create a database or start/stop a
  server; the caller must provision a disposable test database/server.

## Required metadata for any published benchmark result

A number must never be quoted without the artifacts that produced it. The
driver writes `metadata.json` (`schema_version: 1`) containing the subset it
can collect safely; published results should also include the additional
fields marked "manual/runner".

**Source and binary**

- Git commit (`git rev-parse HEAD`), branch, tracked-dirty flag (and ideally
  dirty diff hash); `PGRUST_BUILD_ID` / `select version()` build id.
- Build profile (`dist`/`release`/debug), enabled features
  (`main_main/full` vs default features), Rust toolchain version
  (`rust-toolchain.toml`/`rustc -Vv`), linker and CPU target flags.
- For PGO binaries: build manifest, `PGO-CORPUS sha256=...` training log line,
  and confirmation that the training corpus is disjoint from the measured
  statements (`lint-training-overlap.sh` result).
- Client tool versions: `psql --version`, `pgbench --version` (must be official
  PostgreSQL 18 client tools; record exact version and package/source).

**Server and configuration**

- `SELECT version()`, `server_version_num`, `server_encoding`, current user,
  database, schema, and access method (`heap` vs `pgrcolumnar`).
- Relevant GUCs: at minimum a selected configuration set (`shared_buffers`,
  `work_mem`, `maintenance_work_mem`, `effective_cache_size`,
  `max_parallel_workers`, `max_parallel_workers_per_gather`,
  `max_worker_processes`, `max_connections`, `random_page_cost`,
  `seq_page_cost`, `jit`, `synchronous_commit`, `io_method`,
  `max_stack_depth`, and pgrust cache settings if present) **plus** all GUCs
  whose `setting` differs from `reset_val`. Record server start time/uptime and
  whether the server was freshly started for the run.
- Environment variables that affect the server (`RUST_MIN_STACK`,
  `ulimit -s`, `PGRUST_PGSHAREDIR`, etc.) and `PGOPTIONS` used by the client.

**Hardware / host**

- `uname -srm`, OS distribution/version, kernel version, CPU model and ISA,
  logical CPU count, SMT setting, memory total, swap/cgroup limits.
- Disk device/filesystem/mount and free space for the data directory and
  output directory; instance type/cloud provider or VM hypervisor.
- CPU frequency governor, turbo/boost state, NUMA topology, and whether the
  runner is dedicated (manual/runner fields; not collected by the driver).
- Container limits (`cpu.max`, `memory.max`) if containerized.

**Workload and run**

- Suite name, storage method, fixture/harness revision (`queries_sha256`),
  scale, seed, exact commands, warmups, timed repetitions, client/thread/
  transaction counts, pgbench protocol and random seed, statement timeout.
- Data size (row counts and on-disk bytes), fixture load path and load time.
- Cache state: cold (freshly started server, no prior queries) vs warm
  (explicit warmup), and whether OS page cache was dropped (usually not, unless
  documented).
- Raw per-repetition samples, result digest/hash per query (to prove both
  engines returned identical rows), and raw client/server outputs.
- Timestamp (UTC), driver version, exit status, and any warnings (CV/noise,
  failed transactions, query errors).

## Reproducing and comparing

```bash
# 1. Create disposable test databases on each server (never use postgres/template*):
#    createdb -h /tmp -p 5433 -U postgres pgrust_bench
#    createdb -h /tmp -p 5432 -U postgres pg18_bench
# 2. Run the same fixture/query suite and parameters against each server:
#    use scripts/bench/reproducible_bench.sh with --storage columnar (pgrust)
#    and --storage heap (native PG18), same --scale/--seed/--warmups/--reps.
# 3. Compare p50/p95 and sample dispersion, and verify result_sha256 matches.
```

Use the same physical host and connection type for both engines (or record
that they were not the same), keep GUCs equal where applicable, and prefer
interleaved repeated runs. See
[`docs/production/performance-gates.md`](../docs/production/performance-gates.md)
for methodology, thresholds, runner requirements, and artifact storage.

## Rules for changing benchmark assets

- Do not add statements from the PGO corpus to `benchmarks/queries/` or
  measure published benchmark queries with a PGO binary trained on them; keep
  the PGO denylist and lint intact.
- Do not add a performance claim or number to documentation without a
  reproducible command, pinned environment, raw artifacts, and result digest.
- Do not put large datasets, downloaded benchmark data, or secrets in git;
  generate deterministic fixtures locally and store artifacts per the
  performance-gate artifact policy.
