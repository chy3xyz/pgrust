# Benchmarks

Status: **inventory + local bounded smoke gate** (2026-12-23, W189). Nothing
in this directory is a verified production performance result or production
SLA. The top-level README performance claims (ClickBench "up to 1,600x" vs
PostgreSQL, "as much as 3x faster than ClickHouse") are recorded as
**unverified** in
[`docs/production/performance-gates.md`](../docs/production/performance-gates.md);
this repository does not currently contain the data, query text, runner, raw
outputs, or pinned environment needed to reproduce them. W189 adds a real
bounded local benchmark gate, offline self-tests, a tiny local Observed
reference baseline, and an unexecuted gated/manual workflow for the in-tree
synthetic fixture only.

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
| `scripts/bench/reproducible_bench.sh` | Bash benchmark driver: configurable `PG_BIN`/connection, explicit test DB/schema safety checks, analytics suite setup/run via `psql \timing`, official `pgbench` OLTP suite, warmup + timed reps, metadata/JSON/CSV artifacts. W189 v1.1 adds p99 stats, per-query row counts, timed-output repeat verification, and explicit `oltp_storage`. | Yes (bash 3.2+; `--help`, `--plan`; requires `psql`/`pgbench` and a reachable server for run mode). | Only destructive mode is explicit `--init`, which drops/recreates only the validated test schema. |
| `scripts/bench/bench_gate.sh` | Reproducible bounded gate: digest-pinned `postgres:18`, `--user postgres`, `--network none`, no host ports, bounded `--duration`/`--iterations`/`--warmup`, optional baseline compare/report-only vs `--enforce-regression`, deterministic report (`pgrust-bench-gate-report-v1`) + Markdown + raw logs. | Yes; `--help`, `--check`, `--dry-run`, `--from-raw` offline; default run needs Docker + artifact dir; `--check`/`--dry-run`/self-tests need no Docker. | Local smoke-v1 only (200k events/2k tenants, 8 queries columnar+heap, pgbench scale 1); checksums/rows/timed outputs fail closed. |
| `scripts/bench/bench_runner.sh` | In-container runner used by `bench_gate.sh`: fresh initdb Unix-socket pgrust server, runs `reproducible_bench.sh` for analytics columnar/heap + pgbench OLTP, captures server peak RSS/cgroup limits, writes `runner.env`/logs. | Runs inside digest-pinned `postgres:18` as `postgres`; not intended on the host. | No TCP listener/host ports; ephemeral work dir cleaned by gate unless `--keep`. |
| `scripts/bench/bench_gate_report.py` | Host-side stdlib reporter/validator: checks golden expected checksums/rows, raw result/times/timed-output integrity, fixture counts, pgbench failed transactions, baseline schema/config/comparability, noise CV threshold, absolute floors, report JSON/MD, history, `emit-baseline`. | Yes (Python 3 stdlib). | Bare-host baseline compare is report-only by default; noisy/incomparable comparisons are skipped, not failed. |
| `benchmarks/queries/expected-checksums.json`, `benchmarks/queries/expected-results/*.result` | Golden `psql -At` outputs + SHA-256/row counts for the 8 synthetic queries at scale=1 seed=w11-v1. | Read by `bench_gate.sh --check` and report validation. | Same digests as W46 PG18.7 heap / pgrust heap+columnar; not published benchmark queries. |
| `benchmarks/baselines/linux-arm64-smoke.json` | Local Observed reference baseline emitted from the W189 run1 report on the shared arm64 host + W168 artifact (`f1f6ea6c2e`, tarball `97b6218d...`). | Validated by `--check --baseline ...`; compared by `bench_gate.sh --baseline`. | **Local Observed reference only, not a universal SLA**; shared-host Run 2 variance was 1.4–4.3x on noisy queries, so default comparison is report-only. |
| `scripts/bench/test_bench_gate.sh` + `test_bench_gate_fixtures.py` | Offline fixture/stub self-tests (76 cases) for help/check/dry-run, report schema, baseline compare/report-only/enforced/floor/noise/incomparable, tamper/error/missing/baseline failures, history, deterministic sections. | Yes, no Docker/PostgreSQL required; wired into `verify-all.sh --lane script-dry-runs`. | Synthetic raw fixtures only; live run evidence is external local Docker evidence recorded in docs, not hosted CI. |
| `.github/workflows/performance-bench.yml` | Weekly+manual gated bounded benchmark workflow: build fast-profile artifact, offline tests, `postgres:18` digest-pinned benchmark with `--baseline ... --require-baseline`, report upload. | Config locally actionlint/YAML-validated; **not yet dispatched on GitHub Actions** (Actions disabled here). | Ubuntu x86_64 baseline mismatch => performance compare skipped as incomparable; correctness/checksums/baseline format fail closed. Not a production SLA gate. |
| `crates/gravity/abi/benches/hostcall.rs` (`[[bench]]` in `crates/gravity/abi/Cargo.toml`) | In-tree ABI host-call microbenchmark (plain test with fixed iterations, not Criterion). | Requires Rust build (`cargo` bench/test target); not run in this task. | Microbenchmark only; no end-to-end server measurement and not wired into CI. |
| `crates/gravity/fn/tests/hostcall.rs` | P7 host-call microbenchmark as a test with fixed iterations. | Requires Rust test build; not run here. | Internal microbenchmark; not a benchmark gate. |
| `crates/gravity/backend/wasm/tests/bench.rs` | WebAssembly backend benchmark test. | Requires Rust/WASM test build; not run here. | Internal microbenchmark; not a benchmark gate. |
| `scripts/dev-build-matrix.py`, `scripts/analyze-cargo-timings.py` | Build-lane timing/inventory helpers and Cargo timing analyzer. | Yes (Python 3, no server). | Build/developer tooling, not database query performance. |

Related non-benchmark assets: `.github/workflows/ci.yml` has 5 jobs (xtask,
check-fast, lint-fast, check-dev, core tests) and no benchmark/performance job;
`.github/workflows/nightly.yml` mirrors `scripts/ci/verify-all.sh` (which now
runs offline bench gate check/dry-run + fixture self-tests in
`script-dry-runs` only) and has no live benchmark lane; W189 adds the separate
gated/manual `.github/workflows/performance-bench.yml` (config validated
locally, not yet executed on hosted Actions). There is no Criterion dependency
or other `[[bench]]` target found beyond the ABI host-call target above.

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

# W189 bounded benchmark gate offline checks (no Docker/PostgreSQL)
scripts/bench/bench_gate.sh --check
scripts/bench/bench_gate.sh --dry-run
scripts/bench/test_bench_gate.sh

# W189 live gate in digest-pinned postgres:18 (Docker; artifact dir has bin/ or tarball)
scripts/bench/bench_gate.sh \
  --artifact-dir /path/to/pgrust-artifact-or-extracted-tarball \
  --evidence-dir bench-results/gate-run1

# Compare against the checked-in local Observed reference baseline (report-only by default)
scripts/bench/bench_gate.sh \
  --artifact-dir /path/to/pgrust-artifact-or-extracted-tarball \
  --evidence-dir bench-results/gate-run2 \
  --baseline benchmarks/baselines/linux-arm64-smoke.json --require-baseline \
  --history bench-results/history.jsonl
# Add --enforce-regression only on a dedicated pinned matching runner.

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
- **Production benchmark CI gate**: W189 adds `.github/workflows/performance-bench.yml`
  (gated/manual, locally validated only; hosted dispatch pending/Actions
  disabled), a checked-in local Observed reference baseline (arm64 smoke only),
  noise-aware report-only comparator, RSS capture, and offline tests. Still
  missing: dedicated pinned Linux self-hosted runner/fingerprint calibration,
  rolling nightly baseline/trend store, x86_64 baseline, hosted run evidence,
  perf/instructions/server CPU time/on-disk-size capture, and cold-cache
  control. Shared-host local baseline is **not** a production SLA.
- **Protocol support**: no `pg_stat_statements`/server-side CPU/instruction
  capture in the driver and no cold-cache control (OS page cache drop/fresh
  restart) beyond the caller starting a fresh server.
- **Test-DB lifecycle**: standalone `reproducible_bench.sh` still requires a
  caller-provisioned disposable test database/server; W189 `bench_gate.sh` and
  `bench_runner.sh` provision an ephemeral Unix-socket cluster/database inside
  the container (never a host server).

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

W189 local gate evidence (shared macOS/OrbStack arm64 host, W168 artifact
`f1f6ea6c2e` tarball `97b6218d...`, digest-pinned `postgres:18`, two live runs)
is recorded in `docs/production/benchmark-baseline-results.md` and outside the
repo under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/`.
Repeatability was honest but noisy (Run 2 p50 was 1.06–4.25x Run 1 on small
queries; 35 noisy skips + 8 report-only heap regressions; enforcing would fail
on the shared host). The baseline is labelled **local Observed reference
only**; ClickBench/ClickHouse/PGO claims remain unverified.

## Rules for changing benchmark assets

- Do not add statements from the PGO corpus to `benchmarks/queries/` or
  measure published benchmark queries with a PGO binary trained on them; keep
  the PGO denylist and lint intact.
- Do not add a performance claim or number to documentation without a
  reproducible command, pinned environment, raw artifacts, and result digest.
- Do not put large datasets, downloaded benchmark data, or secrets in git;
  generate deterministic fixtures locally and store artifacts per the
  performance-gate artifact policy.
