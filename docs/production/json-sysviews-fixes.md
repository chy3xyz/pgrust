# W40: JSON stack-depth error class and `sysviews` `Caller tuples` investigation

Status: W40 deliverable (2026-12-22), branch `swarm/w40-json-sysviews`.
Scope: the two remaining medium/low real diffs from the W35 expanded SQL
regression run (`docs/production/sql-regression-expanded-results.md` §§5-6):
`json` recursion error classification and `sysviews` missing `Caller tuples`
memory-context row.

## 1. `json` — deep nesting under `max_stack_depth` returned 22P02 instead of 54001

### Root cause

PostgreSQL's `json_in` validates through the recursive-descent parser, which
calls `check_stack_depth()` at every object/array recursion level
(`jsonapi.c`). Under `max_stack_depth = '100kB'` the regression inputs
`repeat('[', 10000)::json` and `repeat('{"a":', 10000)::json` therefore raise
`ERROR: stack depth limit exceeded` (SQLSTATE 54001, with the standard
`max_stack_depth` HINT).

pgrust's parser (`crates/backend/utils/adt/json/src/jsonapi.rs`
`parse_object`/`parse_array` and their semantic-action twins) already called
`stack_depth::check_stack_depth_weighted()`, but on native targets that
function was deliberately identical to `check_stack_depth()`. The global
`STACK_DEPTH_SCALE` compensates for Rust frames on other recursion chains
(planner/analyzer/JSONPath etc.): 32x at opt-level 0, 6x optimized. The JSON
parser's frames are much closer to C's, so that scale over-relaxed the guard:

- Measured pgrust JSON stack per level in the dev (opt-level 0) build:
  `[` 176 B, `{"a":` 192 B. C (PG 18.7, `max_stack_depth=100kB`) trips between
  975-1000 nested `[` (~104 B/level) and 700-800 nested `{"a":` (~130 B/level).
- With `STACK_DEPTH_SCALE=32`, 10000 nested levels used ~1.76 MB / ~1.92 MB
  against an enforced budget of 3.2 MB, so the parser reached end-of-input and
  emitted `invalid input syntax for type json` / `The input string ended
  unexpectedly.` instead of the stack-depth error.
- Optimized (check-test opt-level 1) measured pgrust frames: `[` 96 B,
  `{"a":` 64 B; the 6x scale similarly allowed ~6-10x deeper input than C.

### Fix

`crates/backend/utils/misc/stack_depth_core/src/lib.rs`:

- Replaced `WASM_NATIVE_HEAVY_WEIGHT` (10 on wasm32, 1 elsewhere) with
  `NATIVE_HEAVY_WEIGHT`: 10 on wasm32 (existing engine-vs-shadow calibration),
  20 at opt-level 0 and 6 optimized on native. `check_stack_depth_weighted`
  charges the measured stack depth by that weight before comparing against
  `MAX_STACK_DEPTH_BYTES`.
- Effective native JSON budget is therefore ~160 kB at opt-level 0 and 100 kB
  optimized for a 100 kB GUC setting: opt-level 0 trips at ~909 nested `[` /
  ~833 nested `{"a":` (C ~985 / ~760); optimized at ~1041 / ~1562. It still
  honours the GUC, thread-stack ceiling clamp, and raises the exact
  `stack depth limit exceeded` error + HINT through the existing
  `stack_depth_exceeded` path.
- wasm32 behaviour is unchanged (`NATIVE_HEAVY_WEIGHT = 10`).

No parser structure change was needed; `json_in` propagates the `PgResult`
from `jsonapi::parse` directly, so no invalid-syntax wrapper is added.

### Tests

- `crates/backend/utils/adt/json/src/tests.rs`:
  `deep_json_nesting_hits_the_stack_depth_guard` sets `max_stack_depth=100`,
  parses 10000 nested `[` and 10000 nested `{"a":`, asserts SQLSTATE 54001,
  message `stack depth limit exceeded`, no DETAIL, and the standard HINT;
  also checks ordinary nesting still parses.
- `crates/backend/utils/misc/stack_depth_core/src/tests.rs`: updated
  `weighted_check_charges_native_json_frames_and_engine_ratio_is_calibrated`
  to pin `NATIVE_HEAVY_WEIGHT` per target/opt-level and retain the existing
  engine-to-shadow ratio assertion.

### Results

- `cargo test --locked --offline -p stack_depth_core --lib` — 8 passed.
- `cargo test --locked --offline -p stack_depth --lib` — 8 passed.
- `cargo test --locked --offline -p adt_json --lib` — 46 passed (dev/opt0).
- `cargo test --locked --offline -p adt_json --profile check-test --lib deep_json_nesting_hits_the_stack_depth_guard`
  — passed (optimized opt1).
- Live regression rerun: see "Live validation" below.

## 2. `sysviews` — `Caller tuples` row in `pg_backend_memory_contexts`

### Investigation (no code change)

The upstream test (`sysviews.sql:23-33`) opens a cursor over an `ORDER BY`
query, fetches one row, and expects one `Bump` context named `Caller tuples`
with `total_nblocks=2`, `total_bytes>0`, `free_bytes>0`, `free_chunks=0`.

Why PostgreSQL has that row:

- In PostgreSQL, `ExecSort` (`nodeSort.c`) builds a `tuplesort` state under the
  portal's `ExecutorState` on the first fetch. `tuplesort_begin_batch`
  (`tuplesort.c:771-778`) creates `state->base.tuplecontext` as a `Bump`
  context named `Caller tuples` (unbounded sort; `TupleSortUseBumpTupleCxt`)
  and stores the caller tuples in it. After `FETCH 1`, the portal remains open
  and the cursor's `SortState`/`tuplesort` stays alive until `PortalDrop`, so
  `pg_backend_memory_contexts` walks the live `ExecutorState -> TupleSort main
  -> Caller tuples` subtree.

Why pgrust does not:

- Named SQL cursors in pgrust are served by the Gravity runner
  (`crates/gravity/exec/src/runner/portal.rs` `bind_owned`, and
  `crates/gravity/exec/src/runner/execute.rs` `fetch`/`step`), not by the
  classic `nodeSort`/pgrust `tuplesort` path. A live probe of the pgrust W32
  debug server during the exact `sysviews` cursor showed 61 memory contexts
  (including `PortalPlanContext`, `GravityGrant`, `GravityEntry`,
  `ExecutorState`, `tuplestore` etc.) and zero `Caller tuples` / `TupleSort
  main` contexts. Gravity's sort keeps its rows in Gravity driver/breaker
  regions (`GravityGrant`/slot regions, `gravity_kernels::ops::sort`), not in
  a pgrust `mcx` memory context named `Caller tuples`.
- pgrust does have a `Caller tuples` child context in
  `crates/backend/utils/sort/tuplesort/src/lib.rs`
  (`begin_common`/`reset_tuplecontext`), used by code that actually calls the
  pgrust `Tuplesort` API (e.g. ordered-set aggregates, some index builds,
  `DISTINCT` fallbacks). That path is not exercised by this cursor query. Even
  there, the sort root is currently created as a standalone root
  (`MemoryContext::new("TupleSort main")`, grafted under `TopMemoryContext` by
  `mcxt_stats::backend_context_tree`), not as a child of `ExecutorState`, but
  it would still appear in the view while live.

Conclusion: the missing row is an architectural/emulation difference, not a
lost cleanup or a bug in `mcx`/`pg_get_backend_memory_contexts`. Producing the
row would require either moving Gravity sort row storage into a real pgrust
`Bump` memory context named `Caller tuples` (major sort-engine refactor) or
fabricating a fake context row in the system view; the latter would misreport
memory ownership and was intentionally not done. `sysviews` remains a known
upstream-expected-output divergence for the `Caller tuples` query (the rest of
`sysviews` already matched in W35).

## Live validation

- Build: `cargo build --locked --offline -p main_main -p initdb -p psql` in
  this worktree (target/debug) — succeeded (`Finished dev profile ... in 1m 08s`).
- Regression rerun command (fresh disposable cluster, upstream SQL/expected
  unmodified, official PG18 `psql`):
  `bash scripts/regress/run-sql-regression.sh --bin-dir target/debug --pg-bin /Users/nx3/hb/bin --tests json,sysviews --timeout 180 ...`
- Results:
  - `json`: **PASS** (`ok 1 - json 404 ms`). The `repeat('[', 10000)::json`
    and `repeat('{"a":', 10000)::json` cases now emit
    `ERROR: stack depth limit exceeded` with the expected
    `HINT: Increase the configuration parameter "max_stack_depth" (currently
    100kB), ...`, matching upstream `json.out` exactly.
  - `sysviews`: **FAIL** (only the documented `Caller tuples` query hunk:
    expected 1 `Bump | Caller tuples` row, got 0 rows; all other sysviews
    output matched).
- Extra compatibility check: live `jsonb` regression **PASS** (`ok 1 - jsonb
  943 ms`), and `cargo test --locked --offline -p adt_jsonb --lib` — 39 passed,
  confirming the shared weighted parser guard still handles jsonb deep-nesting
  inputs correctly.

## Remaining diffs

- `sysviews`: only the `Caller tuples` row query (architectural Gravity-sort
  vs PostgreSQL-tuplesort memory-context difference documented above; no fake
  row added).
- `json`: none — fixed and verified live.
