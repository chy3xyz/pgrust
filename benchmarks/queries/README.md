# Synthetic analytical benchmark queries

This directory is a small, self-contained analytical suite for the reproducible
benchmark driver in [`scripts/bench/reproducible_bench.sh`](../../scripts/bench/reproducible_bench.sh).
It is **not** ClickBench, TPC-H, TPC-DS, or TPC-C, and it does not reproduce or
validate the performance claims in the top-level README. Those claims are
tracked as **unverified** in
[`docs/production/performance-gates.md`](../../docs/production/performance-gates.md).

## Files

| Path | Purpose |
|---|---|
| `fixture.sql` | Deterministic schema + row generator + `ANALYZE`. Creates `tenants` and `events` with `USING :"table_am"` (`heap` or `pgrcolumnar`). |
| `queries/q01_scan_window.sql` | Range predicate on date column + text equality + scalar aggregate (scan/pruning + filter). |
| `queries/q02_group_aggregate.sql` | Grouped aggregation over two low-cardinality dictionary columns, nullable numeric sum, top-N ordering. |
| `queries/q03_join_aggregate.sql` | Hash join `events` × `tenants`, grouped aggregate, sort/limit. |
| `queries/q04_topn_sort_limit.sql` | Group by higher-cardinality integer key, sum/count, full sort + `LIMIT 10`. |
| `queries/q05_string_expressions.sql` | `LIKE` prefix predicate, `lower()` expression, `IN` list over text, grouped aggregate. |
| `queries/q06_date_expressions.sql` | `date_trunc('month', ...)`, `extract(isodow ...)`, timestamp range predicate, grouped aggregate. |
| `queries/q07_selective_scan.sql` | Selective integer status/date predicate with grouped `count`/`max`. |
| `queries/q08_count_distinct_topn.sql` | Per-tenant `count(DISTINCT user_id)` with sort + `LIMIT 10`. |

## Fixture

`fixture.sql` accepts three `psql` variables:

- `scale` (default `1`): `scale = 1` generates 200,000 `events`, 20,000 users
  (only a range/id space; no user table is materialized), and 2,000 `tenants`.
- `seed` (default `w11-v1`): mixed into every `md5()` row hash. The same
  `(scale, seed)` produces identical rows on native PostgreSQL 18 and pgrust.
- `table_am` (default `heap`): `heap` or `pgrcolumnar`. For pgrust columnar,
  first register the access method in the test database:

  ```sql
  CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
  ```

No `random()`, clock, `COPY` scratch file, or downloaded dataset is used. The
schema has no indexes or constraints so foreign key/index behavior does not
hide scan/aggregate/join differences; both engines receive the same logical
rows and the same SQL.

The generator is intentionally simple: independent 28-bit `md5` hashes per
column, array lookups for dictionary-like text, a deterministic timestamp
linear across the 90-day window, nullable `amount` and `payload`, and a
status-code distribution weighted toward `200`. It is representative enough to
exercise basic operator paths, not a statistical model of a real workload.

## Running

Through the driver (recommended; records environment/version/GUC metadata):

```bash
# pgrust columnar
PG_BIN=/path/to/pgrust/bin scripts/bench/reproducible_bench.sh \
  --host /tmp --port 5433 --user postgres --database pgrust_bench \
  --schema w11_bench --suite analytics --storage columnar --init \
  --scale 1 --warmups 2 --reps 5 --output bench-results/pgrust-col

# native PostgreSQL 18 heap
PG_BIN=/usr/lib/postgresql/18/bin scripts/bench/reproducible_bench.sh \
  --host /tmp --port 5432 --user postgres --database pg18_bench \
  --schema w11_bench --suite analytics --storage heap --init \
  --scale 1 --warmups 2 --reps 5 --output bench-results/pg18-heap
```

The driver (v1.1):

1. Creates/drops only the explicitly named test schema when `--init` is passed.
2. Loads `fixture.sql` with `psql -v table_am=... -v scale=... -v seed=...`.
3. For each query file, executes it once for a deterministic result digest,
   then runs `warmups + reps` statements in one client session with `\timing on`.
   It verifies that stripping `Time:` lines from the timed output equals the
   reference result repeated `warmups + reps` times (rejecting fast-but-wrong
   results before reporting timings) and records the result row count.
4. Reports wall time samples, min/mean/p50/p95/p99/max/stdev, and the result
   digest in `metadata.json`, `results.json`, and `results.csv`.
5. OLTP `latency_p99_ms` is also reported; metadata distinguishes
   `analytics_storage` from `oltp_storage=heap`.

Golden outputs for scale=1 seed=w11-v1 live in
`benchmarks/queries/expected-results/*.result` with SHA-256/row-count manifest
`benchmarks/queries/expected-checksums.json`; the digests match W46 native
PG18.7 heap and pgrust heap/columnar and are used fail-closed by
`scripts/bench/bench_gate.sh`.

For the full bounded gate (digest-pinned `postgres:18`, `--user postgres`,
`--network none`, no host ports, fresh Unix-socket server, analytics columnar
+ heap + pgbench tpcb-like, JSON/Markdown report, optional baseline):

```bash
scripts/bench/bench_gate.sh --check
scripts/bench/bench_gate.sh --dry-run
bash scripts/bench/test_bench_gate.sh
scripts/bench/bench_gate.sh --artifact-dir /path/to/artifact-or-tarball \
  --evidence-dir bench-results/gate-run1
```

Manual use inside an empty schema:

```bash
CREATE SCHEMA w11_bench;
PGOPTIONS='-c search_path=w11_bench' psql -X -v ON_ERROR_STOP=1 \
  -v table_am=heap -v scale=1 -v seed=w11-v1 \
  -f benchmarks/queries/fixture.sql
PGOPTIONS='-c search_path=w11_bench' psql -X -v ON_ERROR_STOP=1 \
  -f benchmarks/queries/queries/q01_scan_window.sql
```

## Honesty and interpretation notes

- Results are client-observed wall time per statement (includes result
  formatting/transfer of the small result sets). They are not server CPU time
  or instruction counts; use `perf stat` or server instrumentation for CPU
  microarchitecture claims.
- The suite does not control OS page cache, CPU frequency, or concurrent
  background compaction/checkpointing. The driver records cache-relevant GUCs
  and environment metadata, but a published result must also state cold vs
  warm cache and whether the server was freshly started.
- The fixture is tiny at `scale=1` (relative to production datasets). Timings
  may be dominated by fixed overhead; increase `--scale` for scaling tests and
  report the scale, total on-disk size, and row counts.
- Every query has deterministic ordering (including tie-breakers) so the
  result digest should match between pgrust columnar, pgrust heap, and native
  PostgreSQL 18. A digest mismatch means the comparison is invalid; record the
  failure instead of quoting the timing.
- Do not add these statements to `benchmarks/pgo/corpus/` or derive them from
  the PGO denylist. The PGO corpus has a mechanical non-overlap lint that is
  intentionally separate from this measurement suite.
