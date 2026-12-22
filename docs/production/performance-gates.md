# Performance regression gates and claim verification

Status: **procedure + scaffolding** (2026-12-22). No performance gate is wired
into CI yet: `.github/workflows/ci.yml`, `.github/workflows/nightly.yml`, and
`scripts/ci/verify-all.sh` have no benchmark lane, and no benchmark baselines
or raw artifacts are checked in. A first local Linux arm64 container baseline
against native PG18 is recorded in
[`benchmark-baseline-results.md`](benchmark-baseline-results.md); it ran on a
shared host with noisy OLTP/analytical samples and is advisory only (no gate
enabled). The executable pieces added for this work are:

- `scripts/bench/reproducible_bench.sh` — local/CI-runnable driver with
  environment metadata, warmup/timed repetitions, JSON/CSV artifacts, and
  explicit test-schema safety.
- `benchmarks/queries/` — deterministic synthetic analytical fixture + 8
  representative SQL queries.
- `benchmarks/README.md` — verified inventory of existing assets, gaps, and
  required metadata.

Until a self-hosted runner, baselines, and a workflow are added and calibrated,
performance numbers are **advisory only**.

## README performance claims: verification status

The following claims appear in the repository's public documentation. They are
listed here as claims, not facts. All are **unverified**: this checkout has no
ClickBench/TPC runner, no ClickHouse comparison harness, no raw results, and no
pinned hardware/version artifacts for them.

| Claim (source) | Stated comparison / setup | Repository evidence in this checkout | Status |
|---|---|---|---|
| “pgrust with pgrcolumnar … runs ClickBench's analytical queries up to 1,600x faster than PostgreSQL (per query, cold runs, against PostgreSQL's published results on the same instance type)” (`README.md`, Performance) | Per-query cold-run ClickBench speedup vs PostgreSQL's published results on `c8g.4xlarge` (AWS Graviton4) | No ClickBench data loader, query set, runner, raw timings, pinned pgrust/PostgreSQL versions, GUCs, or result digests. `benchmarks/pgo/denylist/analytics-skeletons.sql` stores only skeletons for a different purpose (PGO non-overlap). Comparing against another project's published numbers is not a same-host measurement. | **unverified** |
| “Gravity … runs analytical queries as much as 3x faster than ClickHouse” (`README.md`, What's new in v0.4-beta) | Aggregate/“as much as” analytical comparison vs ClickHouse | No ClickHouse version/config, query workload, dataset, runner, or raw measurements. | **unverified** |
| “The Linux builds are profile-guided optimized.” (`README.md`, Quickstart) | Build-process statement, not a numeric performance claim | PGO training corpus and lint are present; the local/release PGO build scripts referenced by `benchmarks/pgo/README.md` (`benchmarks/build-pgo.sh`, `scripts/release/*`) are absent. | Not a numeric claim; PGO reproduction incomplete in this checkout |

Verification rule: a claim moves from **unverified** only when the repository
links to (a) a pinned command/procedure, (b) pinned source commit + build
manifest + tool versions, (c) the exact workload/data/scale and parameters,
(d) raw per-run artifacts with hardware fingerprint, and (e) reproducible result
correctness/digests. Until then, documentation must describe the numbers as
unverified claims and must not repeat them as established fact.

## Metrics to track

Collect raw samples and report at least these dimensions; do not collapse a
run to a single opaque number.

| Metric | Definition / capture | Primary use |
|---|---|---|
| Per-query wall time | Client-observed elapsed time around one statement (`psql \timing`, milliseconds) per repetition; report all samples, min/mean/p50/p95/max/stdev. | Analytical latency trend and PR gate. |
| OLTP throughput | `pgbench` `tps` per timed run (transactions/s), with client/thread count, protocol, scale, and transaction count recorded. | Transactional regression trend. |
| OLTP latency | `pgbench` `latency average` plus per-transaction latency log (`-l`) p50/p95 in ms. | Tail-latency regression. |
| Correctness digest | SHA-256 of `psql -At` query output for each analytical query; `number of failed transactions` for pgbench. | Validity check; mismatch/errors always fail. |
| Server CPU time / instructions | Server CPU seconds from `/proc/<pid>/stat` (Linux) or `ps aux`; **CPU instructions/cycles** via `perf stat -e instructions,cycles` when available and permitted. Record `unavailable` rather than estimating if `perf`/PMU is blocked (common in containers/VMs). | Microarchitectural regression signal; separates fewer instructions from faster clocks. |
| Memory | Server peak RSS (`VmHWM` from `/proc/<pid>/status`, or cgroup `memory.peak`) and client peak RSS where practical. For pgrust’s thread model, report process RSS and note it includes all connections/buffers. | Detect memory regressions/leaks under benchmark load. |
| Query latency distribution | p50 and p95 over timed repetitions (nearest-rank definition in the driver). | Stable statistic less sensitive to single-run jitter than min/max. |
| Optional I/O / cache stats | Disk bytes via `/proc/diskstats` or `iostat`, buffer/cache hit counters if exposed, server log warnings. | Diagnose cold/warm or storage regressions. |

The new driver records wall time, p50/p95, TPS/latency, result digests, and
metadata. CPU instruction capture, server RSS/CPU time, and server-log
collection are runner-side extensions to add in the nightly gate phase.

## Baselines vs native PostgreSQL 18

- **Same runner, same host, same session**: pgrust and native PostgreSQL 18
  (18.6 target, official PG18 client tools) must run on the same physical
  machine, same OS/kernel, same CPU/memory/disk, same connection method
  (local socket unless network is the subject), and same client tool versions.
  Never compare against published results from another host.
- **Same logical workload**: same fixture generator, `--scale`, `--seed`,
  query files, pgbench scale/workload/protocol/clients/threads/transactions,
  warmups, and repetitions. Record `queries_sha256`, row counts, and on-disk
  bytes.
- **Matched configuration**: use identical values for portable GUCs
  (`shared_buffers`, `work_mem`, `max_parallel_workers`,
  `max_parallel_workers_per_gather`, `max_worker_processes`,
  `effective_cache_size`, planner cost values, `synchronous_commit`, etc.).
  Record engine-specific differences separately (e.g. pgrcolumnar cache GUCs,
  `io_method`, `RUST_MIN_STACK`); never hide them.
- **Two pgrust storage modes**: compare `pgrust columnar` and `pgrust heap` to
  `native PG18 heap`. This shows whether a change is general engine behavior or
  columnar-specific.
- **Interleave runs**: run baseline/candidate (and PG18/pgrust) in alternating
  or ABBA order across repeated blocks to cancel thermal drift and
  background load. Do not run all PG18 runs first and all pgrust runs later.
- **Report per query**: publish per-query ratios and absolute times plus a
  clearly labelled summary (e.g. geometric mean); a single max/aggregate ratio
  hides regressions and is easy to misread as an average.
- **Cold vs warm state is explicit**: define cold as a freshly started server
  before the first query (record uptime; dropping OS page cache usually needs
  root and may be disallowed—do not claim it unless verified). Warm is after
  the documented warmup runs. Report which state was measured.
- **Reference claim hardware**: the README claims mention AWS `c8g.4xlarge`
  (Graviton4); use that class only if you can pin the instance type, AMI/kernel,
  CPU model, and measure both engines on it. The synthetic gate baseline should
  be tied to its own named runner fingerprint.

## Noise, variance, and validity rules

1. **Correctness before speed**: if any query errors, the result digest differs
   from the baseline/other engine, or pgbench reports failed transactions, the
   run is **invalid**. Do not compare timings from an invalid run.
2. **Hardware fingerprint**: record CPU model, logical/physical cores, SMT,
   memory, disk/fs, kernel/OS, virtualization/instance type, governor and cgroup
   limits. A candidate run whose fingerprint differs from the baseline is
   **incomparable**: warn/skip, never fail the performance threshold, and
   refresh the baseline on the new runner only after calibration.
3. **Dedicated runner**: no concurrent CI jobs or developer workloads; run
   benchmarks sequentially; pin CPU affinity when available (`taskset -c`),
   set `LC_ALL=C`, `TZ=UTC`, and record CPU governor/turbo state. Do not run
   gating benchmarks on shared GitHub-hosted runners.
4. **Warmup**: at least 2 warmups for analytical queries and OLTP; discard
   warmups from statistics but record that they ran. For cold-cache runs, start
   a fresh server per repetition and record load/startup time.
5. **Repetitions**: minimum 5 timed reps for analytical queries and 3 for
   pgbench runs in a gating lane (the driver supports `--reps`). Report every
   sample; never silently drop outliers. If an outlier must be explained, show
   the sample and the reason.
6. **Noise floor / variance check**: compute coefficient of variation
   (`stdev/mean`) and `max/min` of the stable statistic (p50). If p50 CV > 10%
   (or `max/min > 1.5` for queries whose p50 > 1 ms) on a supposedly stable
   runner, mark the result **noisy/inconclusive**: rerun later; do not attribute
   it to the code change. For tiny queries (< 1 ms), fixed client overhead
   dominates; gate on absolute time floor or increase repetitions/scale instead
   of trusting small percentages.
7. **Compare like statistics**: gate on p50 (and separately p95) plus absolute
   time; use min only as telemetry for best-case latency. Require the change to
   exceed both a relative threshold and an absolute floor (below), reducing
   false positives from sub-millisecond noise.
8. **Significance**: require at least 2 of 3 repeated runs (or non-overlapping
   confidence intervals / bootstrap check) before a blocking decision; use a
   rolling median of the last N baseline runs (N ≥ 10 after warm-up) rather
   than one baseline run.
9. **Slow drift and regressions**: keep a trend view across commits; a slow
   multi-commit drift below the per-PR threshold is escalated when the nightly
   rolling median moves past the warn threshold.
10. **Environment changes are not regressions**: record runner image updates,
    compiler/toolchain updates, and PGO binary changes. Refresh baselines
    intentionally and keep the old baseline for comparison/history.

## Threshold policy (fail vs warn)

Thresholds are starting calibration values for the synthetic suite and must be
tuned after the baseline stabilization period. Percentages are relative to the
rolling baseline median for the same hardware fingerprint, scale, and workload.
The absolute floor prevents noise from blocking sub-millisecond queries.

| Signal | Warn | Fail (blocking) | Notes |
|---|---|---|---|
| Query error / server crash / timeout | — | Always | Any non-zero exit, disconnect, or server death fails immediately. |
| Result digest mismatch | — | Always | Comparison invalid; do not report timings from the run. |
| pgbench failed transactions > 0, missing/malformed output | — | Always | Do not ignore partial failures. |
| Metadata missing (commit, server version, GUCs, hardware fingerprint) | Warn | Fail in publishing/gate checks | Cannot attribute or reproduce the result. |
| Analytical p50 regression | > 10% **and** > 1 ms | > 20% **and** > 2 ms **and** 2 of 3 runs exceed | Do not gate on < 1 ms deltas; use more reps/scale if needed. |
| Analytical p95 regression | > 20% **and** > 2 ms | > 40% **and** > 5 ms **and** 2 of 3 runs exceed | Tail spikes often noisy; require repeat confirmation. |
| OLTP TPS drop | > 5% | > 10% **and** 2 of 3 runs | Report latency alongside TPS. |
| OLTP latency average / p95 increase | > 10% | > 20% **and** 2 of 3 runs | Use absolute floor of 0.5 ms for average latency. |
| Server peak RSS increase | > 10% or > 32 MiB | > 25% and > 128 MiB confirmed in 2 runs | Separate leak/regression check; report absolute values. |
| CPU instructions increase (`perf` available) | > 5% | > 10% confirmed in 2 runs | Only when hardware counters are available; if `perf` is unavailable record “unavailable” and skip this check (do not fail). |
| Noise/invalid runner state (CV > 10%, fingerprint mismatch, co-tenancy detected) | Warn, mark inconclusive | — | Rerun on a quiet runner; never fail the code change for runner noise. |

Policy rules:

- **Correctness and crashes block immediately at every phase.**
- **Performance thresholds start as warnings.** A performance fail is enabled
  only after the baseline stabilization period on a fixed self-hosted runner
  and after the threshold has been reviewed (see phased rollout).
- **Warn vs fail reporting**: every gate result must state status
  (`pass`/`warn`/`fail`/`inconclusive`/`skipped`), the exact threshold and
  observed delta, sample count, CV, and artifact link. Warnings must not be
  silently discarded.
- **Escalation**: a warn on the same metric/workload for 3 consecutive nightly
  runs escalates to a tracked issue; PR blocking is reserved for confirmed
  regressions on the stable gate subset.

## Runner hardware and environment requirements

For a gating (fail-capable) runner:

- **Dedicated Linux x86_64 or aarch64** host/VM with fixed CPU model; prefer
  bare metal or a dedicated cloud instance with no noisy-neighbor sharing.
  Shared GitHub-hosted runners are for `--plan`/smoke jobs only, never for
  pass/fail performance gates.
- **Reference-class capacity**: at least 16 logical CPUs and 32 GiB RAM for
  the full suite/baseline comparable to the README's `c8g.4xlarge` claim
  class; the synthetic scale=1 suite can run on smaller hosts for smoke, but
  its baseline is valid only on the same recorded host class. Free disk
  sufficient for data + artifacts (recommend ≥ 50 GiB local SSD/NVMe, exact
  size recorded); avoid network filesystems for data directories.
- **Fixed software image**: pinned OS/kernel version and image digest, pinned
  PG18 client tools (`psql`/`pgbench`; record exact package/binary version),
  pinned Rust toolchain and build flags; pgrust server built from the commit
  under test with a recorded build manifest (and PGO corpus sha if PGO).
- **Stable CPU state**: performance governor, documented turbo/boost state,
  recorded SMT/NUMA topology, no background services/containers competing for
  CPU/IO; if using cgroups, record `cpu.max`/`memory.max` and pin/limit
  appropriately.
- **Deterministic locale/TZ**: `LC_ALL=C`, `TZ=UTC`; local Unix socket
  connection unless network performance is the explicit subject.
- **Health preflight**: verify server reachable, `SELECT version()` recorded,
  test DB/schema explicit, no production databases; refuse reserved
  DB/schema names (the driver enforces this).
- **Fingerprint check**: runner records a hardware/software fingerprint in
  every artifact; a fingerprint change invalidates cross-run comparisons
  until a new baseline is established.

## Artifact storage

Every run produces a self-describing directory (driver already writes the
first four items):

```text
bench-results/<run-id>/
  metadata.json      # environment, commit, server version, GUCs, workload config
  results.json       # structured per-workload samples + stats + result digests
  results.csv        # long-form metrics per repetition
  raw/               # raw psql/pgbench outputs, timing logs, fixture output
  runner/            # (nightly gate addition) fingerprint, perf stat, server RSS/CPU, server log
```

Recommended CI storage:

- Upload each run as a CI artifact named with
  `bench/<commit>/<run-id>/<runner-fingerprint>/<suite>`; retain raw artifacts
  for at least 90 days for nightly runs and permanently (or release-lifetime)
  for results cited publicly.
- Keep **immutable** baselines in a dedicated baseline store (object storage
  or a separately managed repo/branch) keyed by
  `hardware-fingerprint / workload / scale / metric`. Do not overwrite
  baselines in place; promote a new baseline with a recorded reason and keep
  history for trend/diff.
- Record artifact checksums and the exact command/workflow run URL in the
  publication/README result link. Large datasets and raw logs belong in
  artifact storage, not git; only small, versioned metadata/baseline summaries
  should be tracked.
- Schema-version artifacts (`schema_version` in JSON/CSV metadata) so the
  comparator can evolve without silently misreading old runs.
- Never store passwords/connection secrets in artifacts; redact or omit
  credentials (the driver never records passwords).

## Phased rollout plan

| Phase | Scope | Blocking behavior | Exit criteria |
|---|---|---|---|
| **0 — Now (this change)** | Driver + synthetic analytical suite + inventory + this methodology. Local/manual runs on disposable test DBs. | No CI gate; all README perf claims remain **unverified**. | `bash -n`/shellcheck clean, `--plan` works, fixture/queries run on native PG18 dry run, documented commands executable. |
| **1 — Nightly advisory** | Add a benchmark lane on a dedicated self-hosted runner (later PR; not in this change’s write scope): build pgrust, run driver analytics (heap + columnar) and pgbench OLTP, plus native PG18 baseline on the same host; upload artifacts and publish trend table. | Advisory/warn only; no performance fail. | 10–20 stable nightly runs with recorded fingerprints; baseline CV/noise assessed; artifacts retained. |
| **2 — Warn gate + baseline calibration** | Establish rolling baseline per hardware fingerprint; enable warn thresholds (table above); add RSS/CPU/perf capture on runner; link trend dashboards. | Nightly warns on threshold exceedance; correctness/crash failures fail. | At least 2 weeks of stable runs; thresholds reviewed; flaky/noisy queries excluded or scaled up with rationale. |
| **3 — PR blocking smoke** | Run a short fixed-runner smoke subset on relevant PRs (analytics scale 1 subset + pgbench short run) with correctness/crash and gross-regression checks. | Block on correctness/crash and confirmed gross regressions (e.g. > 25% p50 or > 15% TPS with repeat confirmation); full thresholds remain nightly. | Stable low false-positive rate over ≥ 20 PRs; clear rerun/inconclusive procedure. |
| **4 — Claim verification** | Add pinned official benchmark runners (ClickBench, TPC-H/TPC-DS/TPC-C as appropriate, plus release PGO build scripts) with pinned data/licenses, versions, hardware, and raw artifacts. Re-measure both engines on the same host and update the claims table with evidence links. | Published claim gate: no README numeric claim without linked reproducible artifacts. | Each README performance claim either has reproducible evidence on pinned hardware or is removed/reworded as unverified; PGO binaries reproducible from manifest/corpus sha. |

### CI integration sketch (for the later workflow-owning task)

The gate task (W1/W11 follow-up) can add a lane without changing the default PR
build cost too much:

```sh
# nightly, self-hosted runner, after creating disposable test DBs:
scripts/bench/reproducible_bench.sh \
  --database "$BENCH_DB" --schema "$BENCH_SCHEMA" \
  --suite analytics --storage heap --init \
  --scale 1 --warmups 2 --reps 5 --output "$ARTIFACTS/pg18-heap"
# repeat with --storage columnar against the pgrust server's test DB,
# then --suite oltp; upload "$ARTIFACTS" and compare p50/p95/TPS/RSS to the
# baseline store with the warn/fail policy above.
```

Prerequisites before making that lane fail-capable: self-hosted runner
provisioned with the hardware/environment requirements, baseline storage
writable, comparator implemented and tested against noisy/fingerprint-mismatch
fixtures, and a documented rerun/waiver process. Until then, the driver and
this document are the reproducible foundation only.
