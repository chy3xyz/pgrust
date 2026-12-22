# SQL regression failure triage (W41)

Status: W41 deliverable (2026-12-22), branch `swarm/w41-sql-triage`. This is a
triage and disposition record for the upstream PostgreSQL 18.6 SQL regression
corpus run by `scripts/regress/run-sql-regression.sh`; it is **not** a new live
run and does not claim production readiness. Evidence comes from the recorded
W31/W35/W37-W40 live runs, the vendored unmodified SQL/expected corpus under
`crates/postgres-18.6-reference/src/test/regress/`, and source inspection of the
current checkout. No expected output or test SQL was modified.

## Current baseline

- **112 unique upstream tests attempted → 98 PASS / 14 FAIL** on the macOS
  arm64 plain dev-profile build (`target/debug`), with upstream `pg_regress`
  (built from the vendored 18.6 source against official PG18.7 tools) and the
  official PG18 `psql` as client.
- Historical W35 run: 96 PASS / 16 FAIL of 112. Since then:
  - W37 retracted the `gin` "hang" as host Maintenance Sleep (false positive;
    `gin` matches upstream output and is now PASS), +1 PASS.
  - W38 fixed the debug-only `leader_tls` FREE-touch error affecting
    `subselect`/`aggregates`/`join`; those tests still fail on their unrelated
    plan/order/`balk` diffs, so the pass count did not change.
  - W39 fixed the `join` D1018 lowerer refusal; the query now returns the
    expected 0 rows, but `join` still fails on unrelated plan/order diffs.
  - W40 fixed the `json` stack-depth error class (54001 with standard HINT);
    `json` is now PASS, +1 PASS.
  - `sysviews` remains the documented `Caller tuples` architectural difference.
- Remaining 14 failures: `inet`, `geometry`, `euc_kr`, `create_index`,
  `updatable_views`, `select_distinct`, `select_distinct_on`, `subselect`,
  `union`, `join`, `aggregates`, `portals`, `btree_index`, `sysviews`.

The harness still uses official PG18 `psql` as its client. pgrust's bundled
`psql` gained `-a` (W34) and core `\pset` (W36); remaining psql gaps are tracked
in `docs/production/psql-pset-compat.md` and are not one of the 14 failures.

## Triage policy / disposition rules

Recommended policy for owner sign-off (W41 does not ratify product policy on
its own):

1. **No silent exclusion or normalization.** Every upstream test failure stays
   visible in raw `pg_regress` output until it is fixed, carved/ratified, or
   recorded as an accepted divergence with a named reason. The harness's
   built-in exclusions stay limited to tests that require the unsupported C
   `regress.so` extension plus `test_setup` fixture handling.
2. **Tie/unordered output is not a compatibility surface.** Per
   `docs/conformance/tie-ordering.md`, guaranteed surfaces are key order across
   tie groups, the row multiset within equal-key groups, and LIMIT/OFFSET
   boundaries; order within an equal-key tie group (and any result without
   `ORDER BY`) is explicitly not guaranteed. Byte-comparing such rows against a
   single upstream run is an artifact of the unmodified corpus. Disposition:
   accept as conformance-legal divergence with owner sign-off, and gate any
   future expected-divergence mode with tie-normalized comparisons (never hide
   whole tests).
3. **Result-neutral plan/EXPLAIN shape differences are tracked, not treated as
   SQL result bugs.** Different scan choices, index-only vs index/seq scans,
   Incremental Sort vs Sort, MergeAppend/Append, InitPlan LIMIT optimization,
   or Materialize wrappers change `EXPLAIN` text and performance but not query
   results. Disposition: accept as known result-neutral divergence pending
   owner sign-off, with planner-parity items scheduled as performance/cost
   follow-ups. `EXPLAIN` text must not be fabricated to match PostgreSQL, and
   plan shape must not silently gate SQL correctness claims.
4. **Plan-dependent semantics need an explicit parallel/Gather ruling.**
   pgrust's planner intentionally sets `assess_parallel = false` and never
   builds `Gather`/parallel paths
   (`crates/backend/optimizer/plan/planner/src/lib.rs:358-362`, citing
   Gravity milestone-1b decision 6); `max_parallel_workers_per_gather` is used
   as the Gravity section width ceiling, not as a PostgreSQL parallel plan
   request. This decision is **not** currently listed in
   `docs/design/carve-ratifications.md`. It affects plan-shape diffs across
   `aggregates`, `select_distinct`, `union`, `join`, and others, and it changes
   the observed result of upstream `balk` (expected NULL from PostgreSQL's
   parallel combine function vs pgrust's serial `495000`). Disposition:
   explicit owner ruling required: either ratify the architectural divergence
   (parallel plans/Gather/partial-aggregate plan surface intentionally absent;
   Gravity width remains internal) or charter a PostgreSQL-compatible parallel
   plan/aggregate-combine implementation. Do not fake `Gather` nodes.
5. **Architectural memory-context emulation gap (`sysviews`).** Disposition:
   accept/carve with owner sign-off (W40 recommendation), or charter the
   Gravity-sort memory-context refactor if exact `pg_backend_memory_contexts`
   parity is required. Never fabricate a `Caller tuples` row in the view.
6. **Build-profile features are not product bugs, and must be stated in the
   baseline.** `euc_kr` needs `main_main/cjk-encodings`, included in
   `main_main/full` but not in the plain dev default. Keep the plain-build
   failure visible and record the build profile; the full/release Linux build
   must pass it. Do not add a permanent harness exclusion that would hide a
   broken full build.
7. **Test-only extension modules are a build/staging contract.** Both
   `injection_points` share-file staging and seam registration are gated at
   build time by `PGRUST_TEST_MODULES=1`; this is tied to W48/Linux test builds
   and the isolation overlay, not to the 112 SQL tests.

## Per-test triage

| Test | Failure hunks / evidence (expected vs actual) | Category | Production impact | Disposition / next action |
|---|---|---|---|---|
| `inet` | Two `ORDER BY i` result hunks tie on rows with equal `i = '10.1.2.3/8'` (different `c` values) and swap relative row order; row values/multiset identical (W35 §8). | Tie/unordered output only | None to SQL results; order within equal `i` is unspecified by `ORDER BY`. | **Accept with owner sign-off** under tie-ordering policy; tie-normalized gate/metadata; no engine change recommended. |
| `geometry` | `ORDER BY distance, area(c1.f1), p1.f1[0]` leaves equal-key circle/point rows tied at `Infinity`/`NaN` distance; pgrust swaps circle rows such as `< (1,2),3 >` and `< (5,1),3 >` (W35). Values/multiset match. | Tie/unordered output only | None to SQL results; ties are unspecified, and queries without `ORDER BY` have no guaranteed order. | **Accept with owner sign-off**; tie-normalize/tie-annotate comparison; no code fix. |
| `euc_kr` | Single query `SELECT POSITION(convert_from('\xbcf6c7d0','EUC_KR') IN convert_from('\xb0fac7d02c20bcf6c7d02c20b1e2bcfa2c20bbee','EUC_KR'))` expected `5`; actual `ERROR: could not access file "utf8_and_euc_kr": No such file or directory`. | Missing build feature module (`cjk-encodings` in `main_main/full`), plain dev-profile build | Client encoding conversions to/from EUC_KR unavailable in plain dev builds; release/full is documented to ship them. | **Build-profile disposition / W48 validation**: rebuild with `--features main_main/full` (includes `cjk-encodings`) and rerun; no permanent exclusion; document plain-vs-full profile in CI. |
| `create_index` | `SELECT * FROM point_tbl ORDER BY f1 <-> '0,1'` ties at infinite distance; pgrust swaps `(Infinity,1e+300)` and `(1e+300,Infinity)`; row values identical (W35 §8). | Tie-order output only | None to SQL results; distance ties are unspecified. | **Accept with owner sign-off** under tie-ordering policy; no engine change. |
| `updatable_views` | `SELECT * FROM v1 WHERE b=8` has no `ORDER BY`; pgrust returns the same four rows (`t1,t11,t12,t111`) in a different order from expected (`t111,t12,t11,t1`). Values match. | Unordered output only | None under SQL semantics; upstream expected encodes append-arm order; callers must not rely on it. | **Accept with owner sign-off** under unordered-output policy; optional future planner/append order parity only if desired. |
| `select_distinct` | Multiple `EXPLAIN` hunks (Incremental Sort/Index Scan or Index Only Scan expected vs Sort/Seq Scan; parallel DISTINCT expected `Gather Merge`/`HashAggregate`/`Parallel Seq Scan` vs serial; LIMIT 1 optimization shapes) plus unordered `SELECT DISTINCT four FROM tenk1` row order; result sets match. | Planner/EXPLAIN shape + unordered output + parallel-plan subset | Plan/performance differences and unguaranteed row order; query results correct. | **Accept result-neutral plan/order divergence with owner sign-off + follow-up planner parity** (Incremental Sort/covering index/hash choice); parallel subset covered by parallel/Gather ruling. |
| `select_distinct_on` | `EXPLAIN` for `DISTINCT ON` with `ORDER BY`: expected `Limit -> Index Scan using tenk1_hundred`; pgrust `Limit -> Sort -> Seq Scan` with filter; additional `distinct_on_tbl` pathkey/Incremental Sort plans differ. Results match. | Planner/EXPLAIN shape only | Plan/performance only; results correct. | **Accept result-neutral plan divergence with owner sign-off + follow-up planner path selection/Incremental Sort parity**. |
| `subselect` | Planner/`EXPLAIN` shape hunks (scan/index/parallel/misc path choices) and any unordered-row hunks; W38 fixed the real internal `leader_tls` error on the lateral `GROUP BY` query (now returns expected 10 rows). No remaining internal error known. | Planner/EXPLAIN shape (+ possible unordered output) | Plan/performance and unguaranteed row order; values correct after W38. | **Accept result-neutral plan/order divergence with owner sign-off + follow-up planner parity**; keep W38 regression test. |
| `union` | Multiple `EXPLAIN (costs off)` hunks: expected index-only scans (`tenk1_unique1`/`tenk1_unique2`), MergeAppend, parallel Append/Gather, index joins; pgrust chooses other scan/join/serial shapes. Set-operation result values match (W35). | Planner/EXPLAIN shape only + parallel-plan subset | Plan/performance only; results correct. | **Accept result-neutral plan divergence with owner sign-off + follow-up planner parity**; parallel subset covered by parallel/Gather ruling. |
| `join` | Planner/`EXPLAIN` shape hunks across many `EXPLAIN` statements plus unordered full-join row order (query without `ORDER BY`). W39 fixed D1018 refusal (now 0 rows); W38 fixed `leader_tls` (`execute foo(false)` now 10000). | Planner/EXPLAIN shape + unordered output (real bugs already fixed) | Plan/performance and unguaranteed row order; no remaining value error known. | **Accept result-neutral plan/order divergence with owner sign-off + follow-up planner parity**; keep W38/W39 regression tests. |
| `aggregates` | (a) min/max InitPlan hunks: expected `Result -> InitPlan -> Limit -> Index Only Scan` vs pgrust generic aggregate shape; (b) parallel aggregate/Append hunks: expected `Finalize Aggregate -> Gather -> Partial Aggregate -> Parallel ...` vs serial; (c) `balk` parallel-combine test expects NULL (combinefn returns NULL in PG parallel plan) vs pgrust serial `495000`; W38 fixed `leader_tls` (grouped query now 48 rows). Ordinary aggregate values match. | Planner/EXPLAIN shape + parallel/Gather architecture (plan-dependent `balk` result) | Plan/performance only for normal aggregates; `balk` combines a deliberately failing combine function and only differs because the parallel plan is absent. Gravity section width is not exposed as PG parallel aggregate plans. | **Requires parallel/Gather owner ruling** (accept architectural divergence/carve or charter PG-compatible partial-aggregate/Gather implementation); min/max InitPlan selection = follow-up planner parity; document `balk` as plan-dependent upstream test, not a serial aggregate bug. |
| `portals` | `EXPLAIN (costs off) DECLARE ... CURSOR` hunks: index-only/index/seq scan choice for `onek` cursor, and scroll-cursor plans expected `Materialize -> ProjectSet/Result` vs pgrust omitting `Materialize`; cursor fetch results match. | Planner/EXPLAIN shape only | Plan/performance only; results correct. | **Accept result-neutral plan divergence with owner sign-off + follow-up planner parity** (scroll cursor Materialize wrapper/scan choice). |
| `btree_index` | `EXPLAIN (costs off)` scan-plan hunks plus unordered result rows: `thousand IN (182,183) AND tenthous > 7550` returns same values in different order, and `SELECT DISTINCT hundred ... IN (47,48,72,82)` returns same values in different order without `ORDER BY`. Some upstream comments rely on physical 8K page/high-key layout. | Planner/EXPLAIN shape + unordered output | Plan/performance and unguaranteed row order; values match. | **Accept result-neutral plan/order divergence with owner sign-off + follow-up planner parity**; do not chase page-layout-specific expected order. |
| `sysviews` | Expected one row from `pg_backend_memory_contexts WHERE name='Caller tuples'` (`type=Bump`, `name=Caller tuples`, `total_bytes>0=t`, `total_nblocks=2`, `free_bytes>0=t`, `free_chunks=0`); actual 0 rows. All other `sysviews` output matched in W40 rerun. | Architectural/emulation divergence (Gravity sort engine vs PostgreSQL `tuplesort`) | Low: affects memory-context inspection/diagnostic view only, not user query results. | **Accept architectural divergence with owner sign-off (W40 recommendation)** / add carve entry and divergence register; do not fake a context row; alternate charter: move Gravity sort storage into real named Bump context. |

## Focused findings

### `euc_kr` is a plain-build feature omission, not a missing staged file

- `main_main`'s default features are `pagepool-global` and `native-code`
  (`crates/backend/main/main_main/Cargo.toml` lines 15-16); `main_main/full`
  adds `cjk-encodings` (line 33). `cjk-encodings` forwarding is at
  `crates/backend/main/main_main/Cargo.toml:24` (`conv/cjk-encodings`).
- `main_main` depends on `conv` with `default-features = false`
  (`crates/backend/main/main_main/Cargo.toml:78`), so even though `conv`'s own
  default includes `cjk-encodings`, the server build must opt in.
- The conversion procs are in-tree Rust compiled under `#[cfg(feature =
  "cjk-encodings")]` (`crates/backend/utils/mb/conv/src/lib.rs`: module decls
  and `CONV_BUILTINS` entries `4364 euc_kr_to_utf8`,
  `4365 utf8_to_euc_kr`, CJK/MIC procs, etc.; unit test
  `cjk_libraries_gated_whole` in `crates/backend/utils/mb/conv/src/tests.rs`
  pins 42 gated OIDs). There is no file to stage into `share/`.
- The catalog rows exist from `postgres.bki` with `probin =
  '$libdir/utf8_and_euc_kr'`/`$libdir/euc_kr_and_mic`. `fmgr_core` consults
  `conv::conv_builtin` (`crates/backend/utils/fmgr/fmgr_core/src/lib.rs:1014`)
  before the generic C-language/dlopen arm; without the feature the lookup
  misses and falls into the C-language path, surfacing C's missing-library
  error `could not access file "utf8_and_euc_kr": No such file or directory`.
- Expected `euc_kr` output is `position = 5`; with `cjk-encodings` compiled the
  conversion path and its unit tests exist, but **no live full-feature run was
  performed in W41**. W42/W48 must verify Linux `main_main/full` and record the
  actual SQL result before claiming it passes.
- Minor doc/comment inconsistency for W48: comments in
  `crates/backend/main/main_main/Cargo.toml` and
  `crates/backend/utils/mb/conv/Cargo.toml` say CJK encodings are on by
  default/available, while the actual `main_main` default feature list omits
  them (README "Building from source" matches the actual list). Reconcile
  comments when touching features.

### `injection_points` staging/registration (tie to W48/isolation)

- `crates/backend/main/main_main/build.rs:60-62` reads `PGRUST_TEST_MODULES`;
  `stage_contrib` (`crates/backend/main/main_main/build.rs:140-163`) stages
  `injection_points` and `test_custom_types` extension/share files only when
  the env var equals `1`, and removes stale staged files otherwise.
- `crates/_support/seams_init/src/lib.rs:24-27` records `TEST_MODULES` at
  compile time from `option_env!("PGRUST_TEST_MODULES")`; `init_all_with_transport`
  (lines 327-331) calls `injection_points::init_seams()` and
  `test_custom_types::init_seams()` only when that compile-time flag is true.
- Therefore a build must set `PGRUST_TEST_MODULES=1` before compiling
  `main_main`/`seams_init` (not merely at server runtime); cargo
  `rerun-if-env-changed` is emitted by `main_main/build.rs` for staging, while
  the `option_env!` registration is compile-time and may require a clean/
  recompiled `seams_init`. Product/release builds leave it off intentionally;
  it is a test-only module whose control/SQL files should not ship in product
  tarballs unless W48 explicitly stages them. Full details of current
  isolation-overlay impact are in `docs/production/isolation-live-results.md`.
- `injection_points` is not part of the 112-test SQL selection and is not one
  of the 14 failures; W48 should validate a Linux test build with
  `PGRUST_TEST_MODULES=1` and confirm `CREATE EXTENSION injection_points`
  succeeds. Do not enable it in release/product builds by default.

### `sysviews` `Caller tuples` policy

- W40's investigation (`docs/production/json-sysviews-fixes.md` §2) established
  that pgrust's named cursor `ORDER BY` executes through the Gravity sort
  engine (slot/driver regions), not through pgrust's `tuplesort` path that
  creates a `Bump` context named `Caller tuples`
  (`crates/backend/utils/sort/tuplesort/src/lib.rs` contains `Caller tuples`,
  but that path is not exercised by this cursor query). The view itself is
  reporting real memory contexts honestly; the gap is architectural.
- Policy recommendation: keep `sysviews` as a visible failure until the owner
  ratifies an accepted-divergence/carve entry. If ratified, add it to the
  carve/divergence register and use a narrow, documented allowlist for this
  hunk (not a blanket `sysviews` exclusion, because the rest of the test
  matches and could regress). Rejected alternative: fabricate a context row
  (misreports memory ownership).

### Parallel/Gather and aggregate combine status

- The planner code contains parallel-path machinery, but SQL planning is
  deliberately serialized at
  `crates/backend/optimizer/plan/planner/src/lib.rs:358-362`:
  `assess_parallel = false`, `max_parallel_hazard = PROPARALLEL_UNSAFE`, with a
  comment citing Gravity decision 6 that the planner never builds Gather or
  parallel paths and `max_parallel_workers_per_gather` stays readable as the
  Gravity section width ceiling. Gravity's runtime has its own parallel
  width/worker machinery and low-level aggregate-split/combine forms exist in
  `crates/gravity/decompose/src/ops/shared/agg.rs` and
  `crates/gravity/hosts/src/ops/agg/trans/hosted*.rs`, but standard SQL plans
  do not expose PostgreSQL's `Gather`/`Partial Aggregate`/`Finalize Aggregate`
  nodes and the planner does not request partial aggregation for `balk`.
- Consequence: result-neutral plan diffs in `aggregates`, `select_distinct`,
  `union`, `join`, etc.; plus `balk`'s expected NULL vs serial `495000`. This
  is an architectural choice, not a small bug, and is not in
  `docs/design/carve-ratifications.md`; owner ruling is required under G5.

### `create_index` / `brin` `tenk1_unique1` prerequisite

- Upstream `brin.sql` assumes state created by `create_index.sql`; without it,
  `relation "tenk1_unique1" does not exist` is a **batch-selection
  prerequisite artifact**, not a brin/product bug. W35 batch F4 reran
  `create_index,brin` together and `brin` passed; `create_index` still failed
  only on its tie-order hunk. Keep prerequisites co-selected in selection
  metadata/reports; do not count missing-prerequisite runs as new failures.
- W39 also documented that `join`'s original D1018 shape depended on whether
  `create_index`'s `tenk1_thous_tenthous` index existed; the fix covers the
  no-index batch ordering and the standalone reproducer. Keep that context in
  mind if future batches reorder DDL tests.

### Harness/policy note

`scripts/regress/run-sql-regression.sh` was intentionally **not** changed to
exclude `sysviews`, `euc_kr`, or any of the 14 failures. Its built-in
exclusions remain limited to `test_setup` and the 15 C `regress.so` tests.
Explicit `--exclude-pattern` remains available for narrowing a run and is
always reported with a reason. The script's stale note that pgrust `psql`
rejects `-a` was updated to reflect W34/W36 while keeping official PG18 `psql`
as the default client.

## Validation performed in W41

- Static inspection of docs, vendored SQL/expected, and source paths cited
  above; no new live server or full Rust build was run in W41.
- `python3 scripts/ci/check_doc_paths.py` (after adding this document and
  updating the expanded-results pointer).
- `bash -n scripts/regress/run-sql-regression.sh` and `/bin/bash -n` (macOS
  bash 3.2 compatibility), plus `shellcheck` if available and `--dry-run`
  selection checks for `sysviews`/`euc_kr` (no server started).

## Recommended next actions

1. **Owner/coordinator policy ruling** on: (a) tie/unordered output acceptance
   under `docs/conformance/tie-ordering.md`, (b) result-neutral plan/EXPLAIN
   divergence acceptance, (c) parallel/Gather architecture (carve or
   implement), (d) `sysviews` `Caller tuples` accept/carve. Record rulings in
   `docs/design/carve-ratifications.md` or an accepted-divergence register.
2. **W42/W48**: run the Linux full-feature build
   (`--features main_main/full`, plus `PGRUST_TEST_MODULES=1` for the test-only
   build variant) and rerun the 112 tests; `euc_kr` should be reclassified from
   build-profile failure to PASS if the full feature works. Record actual
   results; do not claim a new count before the run.
3. Add a narrow expected-divergence/tie-normalized comparison gate only after
   policy sign-off; keep raw `pg_regress` results available and never exclude
   whole tests or hide value mismatches. Each entry should name the test,
   hunk/query, category, and ruling.
4. Schedule planner-parity follow-ups where valuable for performance
   (`select_distinct`, `select_distinct_on`, `union`, `portals`, `btree_index`,
   min/max InitPlan in `aggregates`, `join`/`subselect` scan/join choices).
5. If the parallel ruling is "implement", charter PostgreSQL-compatible
   `Gather`/partial/final aggregate planning and combine semantics separately;
   if "accept/carve", document the architectural boundary and keep `balk` as a
   known plan-dependent divergence.
6. If `sysviews` parity is demanded, charter moving Gravity sort row storage
   into a real named `Bump` memory context; do not fabricate the view row.
