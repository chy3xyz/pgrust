# Static Security / Panic Ratchet

Status: active CI gate (2026-12-22). Implements the G1 requirement in
[`docs/production/GOALS.md`](../production/GOALS.md) for a lint ratchet on new
`unsafe` / `unwrap` / `expect` / `panic!` usage while allowing gradual
reduction. It complements the production-readiness security baseline in
[`docs/security/threat-model.md`](threat-model.md) and
[`docs/security/hardening.md`](hardening.md).

- Script: [`scripts/ci/security_ratchet.py`](../../scripts/ci/security_ratchet.py)
- Baseline: [`scripts/ci/security-baseline.json`](../../scripts/ci/security-baseline.json)
- Local lane: `scripts/ci/verify-all.sh --lane security-ratchet`
- Nightly workflow: `.github/workflows/nightly.yml` (`script-gates` job)

## Why this exists

pgrust is a single-process, multi-threaded server: an `unsafe` memory-safety
bug or a panic reachable from client input can take down every session in the
process (`docs/security/threat-model.md` §3.1). The existing tree already carries
substantial debt in `unsafe` blocks/items and panic-family
sites. This gate makes that debt monotonically non-increasing without blocking
incremental cleanup:

- every crate/metric must stay **at or below** its committed baseline;
- reductions are allowed immediately and should be locked in with `--update`;
- any increase requires an explicit baseline update and review.

## What is counted (and how)

The scanner is stdlib-only Python 3 and deterministic (sorted traversal, sorted
JSON keys, no timestamps). It reads UTF-8 `.rs` files under `crates/` and:

1. **Masks comments and literals** so patterns in documentation, comments, and
   strings are not counted:
   - line comments `//...` and nested block comments `/* ... */`;
   - normal/byte/C strings with escapes, raw strings `r"..."`/`r#"..."#`/
     `br#"..."#`/`cr#"..."#`, and complete char literals.
   - Offsets and newlines are preserved, so reported line numbers refer to
     the original file.
2. **Masks whole test-only `#[cfg(...)]` items** using balanced
   parenthesis/bracket/brace tracking (after comment/string masking): `mod`,
   `fn`, `impl`, `struct`, `enum`, `union`, `trait`, `extern`, `static`,
   `const`, `type`, `use`, `pub...`, `unsafe`/`async`/`default`/`auto`,
   `macro_rules!`, and macro item invocations such as `thread_local! { ... }`
   (including path-qualified macro items). Recognized test-only predicates are
   `#[cfg(test)]` and `all(...)` conjunctions containing a test-only predicate
   (for example `#[cfg(all(test, feature = "x"))]`), as well as nested
   `all`/`any` combinations that are exclusively active under test. Other
   forms are left counted conservatively: `#[cfg(not(test))]`,
   `#[cfg(any(test, feature = "..."))]`, `#[cfg_attr(test, ...)]` (which only
   applies an attribute under test, not the item itself), and statement/
   expression-level `#[cfg(test)]` on non-item forms such as `let` bindings.
3. **Counts these metrics** (text occurrences, not semantic AST nodes):

| Metric | Counted forms |
|---|---|
| `unsafe_count` | `unsafe { ... }` blocks plus `unsafe fn`, `unsafe impl`, `unsafe trait`, `unsafe extern` items and `unsafe auto trait`. One count per keyword+form. |
| `unwrap_expect` | Method calls `.unwrap()` (empty parentheses, optional whitespace) and `.expect(` calls. `unwrap_or`, `unwrap_err`, `expect_err`, and free/associated functions are not matched. |
| `panic` | `panic!(`, including `std::panic!(`. `panic_any!`, `assert!`, and `debug_assert!` are not counted. |
| `unimplemented_todo` | `unimplemented!(` and `todo!(`. Currently zero in non-test source; kept in the baseline so new uses fail. |

### Path exclusions (exact heuristic)

Excluded from scanning:

- **Reference snapshot:** everything under `crates/postgres-18.6-reference/`.
- **Test paths:** any path with a directory component named `tests` or
  `testdata`; files named `tests.rs`; files ending in `_tests.rs`.
- **Inline test-only `#[cfg(...)]` items:** masked as described above.
- **Non-source lint ledger data:** `crates/gravity/lint/THREAD-STATE/` and
  `crates/gravity/lint/SCOPE-DEBT/`. These directories contain prose/TSV ledger
  files whose filenames happen to end in `.rs` (flattened source paths); they
  are not Rust source and are not compiled.

Everything else under `crates/**/*.rs` is counted, including `src/`, root
entrypoints, `examples/`, `benches/`, and `build.rs`. Test-helper modules whose
filenames do not match the patterns above (for example `src/testkit.rs` or
`src/testmod.rs`) remain counted conservatively; the ratchet prefers a small
over-count over brittle filename heuristics. Test-only code under excluded
paths is not tracked by this gate.

### Crate attribution

A source file belongs to the nearest ancestor directory (up to `crates/`) that
contains a `Cargo.toml`; the crate key is that repo-relative directory path
(for example `crates/backend/optimizer/plan/planner`). Files without any
ancestor `Cargo.toml` fall back to `crates/<top-level-dir>`.

### What is not excluded

- Feature-gated or platform-gated production code is counted even if a given
  build does not compile it.
- Macro bodies are counted at their definition/use site textually; macro
  expansions and generated code are not separately counted.
- Doc comments are comments and excluded; markdown/prose files are not
  scanned.

## Baseline and commands

The baseline is a sorted JSON document with `schema: 1`, per-crate aggregates
(`files` plus the four metrics), and `totals`. `files` is informational;
gating compares only the four metrics. The checked-in baseline is the current
tree snapshot documented below.

```sh
# Verify current tree does not exceed baseline (CI gate; exit 1 on increase)
python3 scripts/ci/security_ratchet.py --check

# Same, machine-readable JSON (violations, deltas, top files/lines, reductions)
python3 scripts/ci/security_ratchet.py --check --json

# Regenerate baseline after reviewing changes (sorted/deterministic output)
python3 scripts/ci/security_ratchet.py --update

# Scan another checkout/root (e.g. a fixture)
python3 scripts/ci/security_ratchet.py --check --root /path/to/repo

# Hermetic temp-fixture self-test of counting/exclusions/regression behavior
python3 scripts/ci/security_ratchet.py --self-test

# Local verification lane (runs --self-test and --check)
scripts/ci/verify-all.sh --lane security-ratchet
```

Behavior:

- `--check` loads `scripts/ci/security-baseline.json` under `--root` (default:
  this repository), scans the tree, and compares **each crate/metric pair**
  against baseline. A missing or invalid baseline is a failure (exit 1) with a
  clear message; there is no silent pass.
- A count equal to or lower than baseline passes. A crate absent from baseline
  has baseline 0, so a new crate with any counted metric fails. A reduced or
  removed crate is a reduction (never a failure). Reductions are reported and
  do not require an immediate update.
- Any `current > baseline` fails with exit 1 and prints per-crate/metric
  baseline/current/delta lines, top offending files (with first line numbers)
  in the violating crate, and the top offending crates per metric in the
  current tree. Counts are per crate/metric, so reductions in one crate/metric
  do not offset increases in another crate or metric.
- `--update` rewrites the baseline from the current tree. It never hides a
  failure automatically; review the diff before committing. Output is
  deterministic (sorted keys, no timestamp).
- `--json` emits JSON for `--check` (including violations and reductions) and
  `--update` summaries. Exit codes: 0 success, 1 ratchet/baseline/self-test
  failure, 2 usage error.

Because the baseline stores per-crate aggregates (not per-line locations), line
numbers are reported for the current top offending files in a violating crate;
they identify where to look but cannot by themselves prove which line is new
versus pre-existing debt. The committed baseline stays small and reviewable.

## Ratchet policy

1. **Never raise the baseline silently.** Do not run `--update` merely to make
   a failing PR green. Baseline updates are reviewed changes with a reason in
   the commit/PR description.
2. **Ratchet down after cleanup.** When a PR removes debt, run `--update` in
   the same or a follow-up change after review so the lower counts become the
   new ceiling.
3. **New `unsafe` / panic sites get extra scrutiny.** Adding `unsafe` requires
   a safety argument/comment and reviewer attention; adding `unwrap`/`expect`/
   `panic!`/`todo!` in input-reachable or server-shared paths requires a typed
   error or explicit invariant justification. Prefer fixing usage or adding an
   explicit exception/update over lowering the bar globally. The existing
   semantic debt lists under `crates/gravity/lint/` (for example
   `LIMIT-PANIC-DEBT`, `STACK-DEBT`, `ALLOCLINT-DEBT`) remain authoritative
   for their narrower rules; this ratchet is a broad coarse guardrail.
4. **Same-crate offsets only if intentional.** If a change genuinely trades
   existing debt for new code, the clean approach is to remove at least as much
   in the same crate/metric so no baseline raise is needed; otherwise update
   the baseline explicitly and record why.
5. **Test exclusions are not permission to hide tests.** Excluded test paths
   are outside this production-code ratchet; they still need normal review and
   the narrower test/ownership checks.

## W74 burndown pilot (2026-12-22)

Phase 3 item 6 ran a focused, honest burndown pilot across top panic/unwrap
crates and the hand-written `gravity/fn` safety boundary. Details and the
remaining-offender audit inventory are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md).
Baseline before/after (all crate-local tests/clippy passed unless noted):

Note: the table below records the W80 delta on the pre-W82 scanner
baseline; the merged snapshot above is 18,576 unsafe after both changes.

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/nodes/readfuncs` | `panic` | 28 | 1 | -27 |
| `crates/backend/nodes/readfuncs` | `unwrap_expect` | 27 | 1 | -26 |
| `crates/backend/utils/adt/jsonb` | `panic` | 50 | 9 | -41 |
| `crates/backend/utils/adt/jsonb` | `unwrap_expect` | 63 | 21 | -42 |
| `crates/pl/plpgsql` | `panic` | 38 | 9 | -29 |
| `crates/pl/plpgsql` | `unwrap_expect` | 211 | 210 | -1 |
| `crates/backend/commands/tablecmds` | `panic` | 31 | 12 | -19 |
| `crates/backend/optimizer/plan/planner` | `panic` | 150 | 114 | -36 |
| `crates/gravity/fn` | `unsafe_count` | 3508 | 3507 | -1 |
| `crates/gravity/fn` | `unwrap_expect` | 136 | 113 | -23 |
| **Totals** | `unsafe_count` | 20515 | 20514 | -1 |
| **Totals** | `unwrap_expect` | 19277 | 19185 | -92 |
| **Totals** | `panic` | 1485 | 1333 | -152 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Changes were real error-path/safety improvements: panics and `expect`s in
`PgResult`-returning code now propagate `Box<PgError>`; fixed-width byte
reads and interval views use checked slices/arrays; `gravity_fn::Region`
uses safe `wrapping_add` instead of raw pointer `add`; and `JsonbPush::finish`
and `JsonbBuildState::push_value` are fallible with callers updated across
`jsonb_shred`, `jsonpath_exec`, and `hstore`. `pg_qsort`'s baseline stayed 0;
a post-baseline test-only `.unwrap()` set that the lexical masker
mis-counted was rewritten to equivalent `assert!(...is_ok())` checks rather
than raising the baseline (the masker itself was fixed in W82 below).

Audit highlights and next steps:

- **Generated `gravity/fn` shims / raw ABI follow-ups:** the blanket
  per-body `unsafe` wrapper is gone (W80, `-1,090` unsafe; see W80 section
  below). Next, centralize the 1,621 `catalog.rs` `Addr(transmute)` ABI casts
  behind one audited raw-fn constructor, and add safe `View`/cell helpers to
  cover the remaining 670 localized raw-operation blocks.
- **Scanner lexical limitation (fixed in W82):** `#[cfg(test)]` item masking
  previously ended early when a test module contained a block/closure inside
  call parentheses; W82 fixed delimiter tracking and refreshed the baseline
  (see W82 section below).
- **Remaining top offenders:** `planner` still has 2,427 `unwrap_expect` and
  114 `panic`; `jsonb` has 9 remaining non-Result shape panics; `plpgsql` has
  9; `tablecmds` has 12 (mostly `ScanKeyData` helpers that need fallible
  `fmgr_info`); `gravity/fn` hand-written code has ~126 unsafe sites and the
  generated families above; Snowball (1,244), kernels (1,057),
  driver/exec/execexpr (~1,405), and raw lowering modules remain the main
  unsafe audit categories. See the pilot audit doc for the full inventory,
  test notes (including the pre-existing stale `planner`
  `rider_order_matches_pg_proc_and_lowerv4` path pin), and prioritized next
  tasks.

## W82 masker fix (2026-12-22)

The W74 pilot exposed a scanner bug in `_find_item_end` (reproduced by
`crates/_support/pg_qsort`): `{` was only counted when `paren == 0 &&
bracket == 0`, while every `}` decremented brace depth. A test module
containing a closure/block inside call parentheses therefore ended at the
first closure `}`, leaving the rest of the test module counted as production
code. The change is scanner-only; no Rust source was edited to change counts.

### Fix and recognized scope

- `_find_item_end` now uses a single delimiter stack for `()`, `[]`, and `{}`,
  so nested closures/blocks inside calls, arrays, attributes, and const
  expressions stay inside the item. An item ends at a top-level `}` or `;`
  only; interior `)`/`]` closes cannot terminate it.
- `_find_macro_end` uses the same balanced-delimiter stack for macro bodies
  (`macro_rules!`, item macros such as `thread_local!`, and path-qualified
  macros). Character offsets and newlines are preserved by existing
  space-masking.
- Attributes are parsed rather than regex-matched. `#[cfg(test)]` and
  test-only `all(...)` predicates are masked; `not(test)`, non-test-only
  `any(...)`, `cfg_attr(...)`, and statement/expression-level cfg attributes
  remain conservatively counted. See "What is counted (and how)" above.
- `--self-test` now includes a hermetic masked fixture crate (26 checks
  total) covering closures/blocks inside call parentheses, nested delimiters,
  strings/comments with braces, extra attributes, `impl`/`fn`/`const`/`static`/
  `mod`/`macro_rules!`/item-macro forms, `cfg(all(test, ...))`, line-offset
  preservation, and non-test-only `cfg`/`cfg_attr`/statement cases that must
  stay counted.

### Before/after baseline

Refreshed with `python3 scripts/ci/security_ratchet.py --update` on
4,440 files / 942 crates. No crate/metric increased; 256 crate/metric pairs
and 656 file/metric entries decreased (all expected test-module masking
corrections). The scanner-only delta is:

| Metric | Before (HEAD baseline) | After (W82) | Delta |
| --- | ---: | ---: | ---: |
| `unsafe_count` | 20,516 | 19,666 | -850 |
| `unwrap_expect` | 19,185 | 14,593 | -4,592 |
| `panic` | 1,333 | 1,156 | -177 |
| `unimplemented_todo` | 0 | 0 | 0 |

Largest per-crate reductions (all `unwrap_expect` unless noted):
`gravity/lowerv4` 763→224 (-539), `backend/optimizer/plan/planner`
2,427→1,999 (-428), `backend/access/pgrcolumnar/pgrc_am` 379→35 (-344),
`gravity/exec` 478→144 (-334), `bin/fuzzgen` 319→85 (-234),
`gravity/kernels` `unsafe_count` 1,057→860 (-197), `gravity/exec`
`unsafe_count` 466→291 (-175), `gravity/lowerv4` `unsafe_count` 455→309
(-146), `gravity/hosts` 521→393 (-128), `interfaces/pgclient` 135→8 (-127).
The W74 `pg_qsort` crate remains at 0 for `unwrap_expect`, `panic`, and
`unimplemented_todo` (10 `unsafe_count`).

Remaining limitations are unchanged in kind: this is a lexical ratchet with
no reachability/semantic analysis, does not mask `cfg_attr`, inner
`#![cfg(test)]` attributes, or non-test-only cfg forms, ignores macro
expansions/generated code as separate sites, and still relies on the existing
path exclusions for external test files/helpers.

## W80 generator unsafe cleanup (2026-12-22)

Follow-up to W74 on branch `swarm/w80-gravity-fn-unsafe`: fixed the
`gravity/fn` shim generator so translated bodies no longer carry a blanket
`unsafe { ... }` wrapper, then regenerated all affected family files and
locked the reduction into the baseline. Details are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w80-generator-unsafe-cleanup-2026-12-22).

Note: the table below records the W80 delta on the pre-W82 scanner
baseline; the merged snapshot above is 18,576 unsafe after both changes.

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/fn` | `unsafe_count` | 3507 | 2417 | -1090 |
| **Totals** | `unsafe_count` | 20516 | 19426 | -1090 |
| **Totals** | `unwrap_expect` | 19185 | 19185 | 0 |
| **Totals** | `panic` | 1333 | 1333 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

What changed:

- `scripts/gen-gravity-function-tiers.py` emits `b['text']` directly (no
  outer `unsafe { .. }`); a source `unsafe { .. }` block is re-emitted only
  when the translated text still contains a raw/unsafe operation (raw
  pointer deref, pointer arithmetic/`read_unaligned`/`write_unaligned`,
  `from_raw_parts`, varlena header probes, `from_ptr`, `expanded_array`,
  `copy_nonoverlapping`, `transmute`). Generated `EXTRA__` cell accesses and
  `PackedVarlena::from_ptr` are wrapped locally. The generator also gained
  rustfmt-aware multi-line `CANONICAL` parsing, in-memory `rustfmt`
  formatting for deterministic `--check`, and correct closure parameter
  shadowing of `use ... as b` aliases; `--check` was stale at baseline and
  now passes.
- Generated family `unsafe` occurrences: 1,760 -> 670 (removed 1,454
  blanket wrappers, kept/re-emitted 364 localized blocks; 306 pre-existing
  inner `PackedVarlena`/pointer blocks remain). `catalog.rs` keeps its
  1,621 `Addr(transmute)` raw-ABI casts; hand-written `gravity/fn` is
  unchanged (~126 sites). Remaining generated blocks: 316
  `PackedVarlena::from_ptr`, 123 raw pointer deref/arithmetic/read/write,
  121 `from_raw_parts`, 108 varatt probes, 55 `EXTRA__` `UnsafeCell`, 18
  `VarlenaRef::from_ptr`, 5 `expanded_array`, 2 `copy_nonoverlapping`, 27
  other raw derefs (blocks can overlap categories).

Validation (offline, locked, crate-local):

- `python3 scripts/gen-gravity-function-tiers.py --check` passed and a
  regeneration rerun produced no diff.
- `cargo check --locked --offline -p gravity_fn`, `cargo test --locked
  --offline -p gravity_fn --lib` (71 passed), and `cargo clippy --locked
  --offline -p gravity_fn --lib --no-deps -- -D warnings` passed.
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers::`: 8 passed, 1 failed (`t_tiers::lints`, pre-existing: untagged
  allocation sites in untouched hand-written files and rustfmt-moved
  `// alloc:` tags; per-file untagged counts in generated files are
  identical before/after). `--skip lints` passes all 8.
- `cargo metadata --locked --no-deps`, `git diff --check`, and
  `security_ratchet.py --check` / `--update` / `--self-test` (20 checks)
  passed; baseline diff touches only `crates/gravity/fn` (`unsafe_count`) and
  totals `unsafe_count`.

Remaining unsafe categories and next steps: `catalog.rs` `Addr(transmute)`
(1,621) can be centralized behind one audited raw-fn constructor; the 670
localized body blocks can shrink via safe `View` payload/interval helpers
and an `EXTRA__` cell accessor; Snowball (1,244), kernels (1,057),
driver/exec/execexpr (~1,405), lowering raw modules (455), and support
runtime crates remain the next unsafe audit targets. Fix the pre-existing
`t_tiers::lints` allocation-tag drift (generator/rustfmt tag placement plus
hand-written sites) as a separate reviewed change.

## W85 catalog raw-ABI constructor (2026-12-22)

Follow-up to W80 on branch `swarm/w85-catalog-addr`: centralized all 1,621
generated `catalog.rs` `Addr(unsafe { transmute::<extern "C-unwind" fn(...)
-> Ret, RawFn>(...) })` entries behind one audited constructor in
hand-written `gravity/fn` code, and converted the two hand-written
`shims/text.rs` twins to it too, then regenerated and refreshed the baseline.
Details and the SAFETY/representation argument are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w85-catalog-raw-abi-constructor-2026-12-22).

`gravity_fn::Addr::from_fn(code: *const ()) -> Addr` is a `const fn`
(required by the `static SHIMS` initializer) with `#[inline(always)]`; it
contains the single `unsafe { core::mem::transmute::<*const (), RawFn>(code)
}`. The generator now emits `Addr::from_fn(shim_fn as extern "C-unwind"
fn(...) -> Ret as *const ())` for every entry, so rustc checks each function
item against its exact shim signature before erasing the code pointer. A
const `size_of::<RawFn>() == size_of::<*const ()>` assertion pins pointer
representation; the erased `RawFn` is only read as an integer address by
`Shim::addr()` (hosts cast it back to the typed signature before calling).
Unit and tier tests check address round-trips/invocation and spot-check all
five generated families plus the `text.rs` twins.

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/fn` | `unsafe_count` | 2416 | 794 | -1622 |
| **Totals** | `unsafe_count` | 18576 | 16954 | -1622 |
| **Totals** | `unwrap_expect` | 14613 | 14613 | 0 |
| **Totals** | `panic` | 1156 | 1156 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Sub-counts: `catalog.rs` 1621 -> 0, `text.rs` twins 2 -> 0, `lib.rs` helper
0 -> 1, generated family localized blocks 670 -> 670, other hand-written
`gravity/fn` 123 -> 123. Baseline diff touches only
`crates/gravity/fn` (`unsafe_count`) and totals `unsafe_count`.

Validation (offline, locked, crate-local):

- `python3 scripts/gen-gravity-function-tiers.py --check`: exit 0;
  regeneration idempotent.
- `cargo test --locked --offline -p gravity_fn --lib`: 72 passed, 0 failed.
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers:: --skip lints`: 9 passed, 0 failed. `t_tiers::lints` still failed
  with the pre-existing untagged-allocation list at W85 (resolved by W87 on
  merge).
- `cargo clippy --locked --offline -p gravity_fn --lib --no-deps -- -D
  warnings`: exit 0.
- `cargo metadata --locked --no-deps`, `git diff --check`,
  `security_ratchet.py --check` / `--update` / `--check` / `--self-test`
  (26 checks): passed. Baseline before/after: `gravity/fn` 2416 -> 794,
  totals 18576 -> 16954.

Remaining unsafe in `gravity/fn` (794): 670 localized generated body blocks
in `byref_val.rs` 380, `byref_ref.rs` 272, `view_val.rs` 12,
`val_view.rs` 6 (`byval.rs` 0) — 316 `PackedVarlena::from_ptr`, 123 raw
pointer ops, 121 `from_raw_parts`, 108 varatt probes, 55 `EXTRA__`
`UnsafeCell`, 18 `VarlenaRef::from_ptr`, 5 `expanded_array`, 2
`copy_nonoverlapping`, 27 other — plus 124 hand-written sites including the
one audited `Addr::from_fn` helper (`lib.rs` 22, `srf.rs` 28,
`arena/raw.rs` 27, `keysem/call/raw.rs` 10, `srf_fmgr.rs` 10,
`fmgr_call.rs` 9, `result_life.rs` 5, `agg_final.rs` 4, and smaller raw
boundary/alias modules). Next: safe `View`/payload/`EXTRA__` helpers for the
670 generated blocks and an SRF/arena boundary review; the pre-existing
`t_tiers::lints` allocation-tag drift was fixed by W87 on merge; then Snowball (1,244),
kernels (860), and execexpr/driver/support crates remain the next large
unsafe targets.

## W86 localized shim unsafe reduction (2026-12-22)

Follow-up to W80 and W85 on branch `swarm/w86-shim-unsafe2` (merged after
W85): replaced the high-frequency localized raw shim idioms with safe
`View`/slice/`ShimExtra` helpers and regenerated from the generator. W85's
`Addr::from_fn` constructor and 1,621 `catalog.rs` entries are preserved.
Details and remaining categories are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w86-localized-shim-unsafe-reduction-2026-12-22).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/fn` | `unsafe_count` | 794 | 165 | -629 |
| **Totals** | `unsafe_count` | 16954 | 16325 | -629 |
| **Totals** | `unwrap_expect` | 14613 | 14613 | 0 |
| **Totals** | `panic` | 1156 | 1156 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

What changed:

- `crates/gravity/fn/src/lib.rs`: added `ShimExtra<T>` (`RefCell`-backed
  per-shim `fn_extra` slot with `with_slot`; re-entrant use panics instead of
  aliasing), `View::timetz` (field-wise 12-byte `timetz` read),
  `View::varlena_is_plain`, and `View::varlena_is_short`; existing
  `View::interval` now backs interval reads. W85's `Addr::from_fn` remains.
- `crates/gravity/fn/src/shims/raw.rs`: added slice-bounded
  `packed_image(&[u8])` (validates 1B/4B-U form, header bytes, and declared
  size <= slice before the single audited `PackedVarlena::from_ptr`),
  `image_is_plain`/`image_is_short`, and `oidvector_parts(View)` (alignment,
  header, varsize, and `vector_dim1_fits` checked, returning in-slice
  references via one audited cast), plus 4 unit tests.
- `scripts/gen-gravity-function-tiers.py`: emits `ShimExtra` slots and safe
  slot accesses, maps image `arg_varlena_packed`/scratch packed constructors to
  `packed_image`, and applies exact safe-idiom rewrites after translation for
  interval/timetz reads, image-slice `from_raw_parts`/`varsize_any`/
  header-probe shapes, and oidvector blocks (`rewrite_safe`); W85's
  `Addr::from_fn` catalog emission is preserved. Regenerated `byref_val`,
  `byref_ref`, `view_val`, `val_view`, and `catalog.rs` (with W85
  `Addr::from_fn`, 1,621 entries); `byval`, `tier.rs`, `function_tiers.tsv`
  unchanged.
- Generated family bodies: 670 -> 38 localized unsafe blocks (`byref_val` 19,
  `byref_ref` 19; `view_val`/`val_view`/`byval` 0). Hand-written `gravity/fn`
  sites (including W85 `Addr::from_fn` and W86 helpers): 124 -> 127 (+3
  audited helper sites). `catalog.rs` has 0 unsafe sites with 1,621
  `Addr::from_fn` entries (W85).

Validation (offline, locked, crate-local, on the merged tree):

- `python3 scripts/gen-gravity-function-tiers.py --check` passed; regeneration
  rerun produced no diff.
- `cargo test --locked --offline -p gravity_fn --lib`: 76 passed (71 existing
  + W85 `Addr::from_fn` test + 4 W86 helper tests). `cargo clippy --locked
  --offline -p gravity_fn --lib --no-deps -- -D warnings`: exit 0. `cargo
  metadata --locked --no-deps`: exit 0; `git diff --check`: clean.
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers:: --skip lints`: 9 passed (including W85
  `shim_addresses_are_the_typed_entry_points`); full `t_tiers::` at W86: 9
  passed, 1 failed (`t_tiers::lints`, pre-existing allocation-tag drift;
  resolved by W87 on merge). Extra targeted:
  `t_differential::` 3 passed, `hostcall` 8 passed.
- `python3 scripts/ci/security_ratchet.py --check` before/after (crate
  794 -> 165, totals 16954 -> 16325), `--update`, `--check` OK, `--self-test`
  26 checks OK. Baseline diff changes only `crates/gravity/fn`
  (`unsafe_count`) and totals `unsafe_count`.

Remaining generated family unsafe (38): 10 datum-backed
`PackedVarlena::from_ptr`, 10 expanded-array `expanded_array`/`&*eah`, 6
`int8_avg` transarray raw blocks, 6 oidvector hash blocks (`hashoidvector` /
`hashoidvectorextended`), 3 `int2vectorout` blocks, 1 `gtsvectorout` raw image
block, and 2 `jsonpath_out`/`jsonpath_send` payload-header `sub(4)` slices.
Remaining hand-written sites total 127, including W85's one `Addr::from_fn`
helper (`lib.rs` 22, `srf.rs` 28, `arena/raw.rs` 27, `keysem/call/raw.rs` 10,
`srf_fmgr.rs` 10, `fmgr_call.rs` 9, `result_life.rs` 5, `agg_final.rs` 4,
`shims/raw.rs` 4, and smaller raw boundary/alias modules). Next targets: the
remaining shim families or Snowball/kernels/driver unsafe boundaries.

## W87 pre-existing test fixes (merged 2026-12-22)

Merged after W85/W86 on main `64a4d5dfdf`; preserves W85's `Addr::from_fn`
constructor (1,621 `catalog.rs` entries) and W86's safe shim helpers. Details
are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w87-pre-existing-test-fixes-2026-12-22).

- `gravity_lint::alloc_sites` accepts rustfmt-moved `// alloc:` tags on the
  next standalone line or within the allocation's own balanced expression;
  the generator tags allocation lines after rustfmt and formats again; the
  hand-written `gravity/fn` tag drift is fixed. `t_tiers::` passes 9/9.
- `planner` `plan_shapes::rider_order_matches_pg_proc_and_lowerv4` reads
  `gravity/lowerv4_vocab/src/fold.rs`, pins its current source, and parses the
  multi-line aggregate table; planner `--lib` passes 404/404.
- macOS `pagepool` `tests::pool_kernels`: `Shelf` flushes via Rust TLS `Drop`
  instead of a pthread-key destructor (which runs after TLS teardown on macOS),
  removing the two `unsafe` pthread calls; `pagepool --lib` passes 12/12.

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/_support/pagepool` | `unsafe_count` | 309 | 307 | -2 |
| **Totals** | `unsafe_count` | 16325 | 16323 | -2 |

`unwrap_expect=14613`, `panic=1156`, `unimplemented_todo=0` are unchanged.

## W95 gravity/fn raw shim boundaries (2026-12-22)

Follow-up to W85/W86 on branch `swarm/w95-gravity-fn-rest`: removed all 38
remaining generated-family unsafe blocks and tightened hand-written raw-read
boundaries in `crates/gravity/fn` without changing ABI, error messages or
allocation tags. Details and helper SAFETY arguments are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w95-remaining-gravityfn-raw-shim-boundaries-2026-12-22).

- `crates/gravity/fn/src/shims/raw.rs`: added `datum_packed` (bounded
  `packed_image` over a live datum image), `expanded_array_image` (validates
  1B_E expanded tag, pointer extent/slice bounds, non-null and alignment
  before the audited `expanded_array` borrow), `int2vector_parts` (checked
  header/allocation/bounds/alignment), `int8_transdata` (bounded 4B/short/
  detoast transarray read), `detoasted_image` and `jsonpath_image`; refactored
  `oidvector_parts` into `oidvector_checked` with parsed header bytes and one
  audited cast (also serves `hashoidvector`/`hashoidvectorextended` values
  bytes). Helper unsafe count 4 -> 5 (3 audited new/rewritten boundaries plus
  existing `varlena_image`/`packed_image`).
- `scripts/gen-gravity-function-tiers.py`: `rewrite_safe` maps the expanded
  array, oidvector hash, int2vectorout, int8 transarray, datum-backed packed
  varlena, gtsvectorout and jsonpath image shapes to those helpers;
  `arg_varlena_packed` on datum class emits `datum_packed`. Regenerated
  `byref_val.rs`/`byref_ref.rs` deterministically; all 38 generated blocks are
  gone (0 remaining).
- Hand-written reductions: `lib.rs` region writers each use one bounded-reserve
  unsafe block (region_datum/spill/payload_of also consolidated; 22 -> 15);
  `srf.rs` `plain_image`/`payload` use safe bounded varlena-image helpers
  (28 -> 26); `typesem/mod.rs` `by_id` memo stores `Option<&'static Form>`
  (2 -> 1); `agg_final/raw.rs` `datum_num` reads a bounded image with an
  aligned short-header copy (2 -> 1), shared by `datum_mantissa` and
  `num_cmp_mantissa` (public raw-entry functions retain unsafe signatures).
  Removal of the transarray `Layout::from_size_align(...).expect(...)` sites
  also drops `unwrap_expect` by 4.

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/fn` | `unsafe_count` | 165 | 117 | -48 |
| `crates/gravity/fn` | `unwrap_expect` | 66 | 62 | -4 |
| **Totals** | `unsafe_count` | 16319 | 16271 | -48 |
| **Totals** | `unwrap_expect` | 14613 | 14609 | -4 |
| **Totals** | `panic` | 1156 | 1156 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The 117 remaining `gravity/fn` unsafe sites are hand-written only:
`arena/raw.rs` 27, `srf.rs` 26, `lib.rs` 15, `srf_fmgr.rs` 10,
`typesem/keysem/call/raw.rs` 10, `fmgr_call.rs` 9, `shims/raw.rs` 5,
`result_life.rs` 5, `agg_final.rs` 4, `pool_catalog/raw.rs` 2, `resolved.rs`
2, `agg_final/raw.rs` 1 — host-ABI/ownership/allocator boundaries left
documented rather than mechanically wrapped. Validation (offline, locked,
crate-local): generator `--check` passed and regeneration idempotent; `cargo
test --locked --offline -p gravity_fn --lib` 81 passed; `gravity_fn_suite --
t_tiers::` 10 passed including `lints`; `t_differential::` 3 passed; clippy
`--lib --no-deps -- -D warnings` clean; `cargo metadata --locked --no-deps`,
`git diff --check`, `security_ratchet.py --check/--update/--check/--self-test`
(26 checks), and `check_doc_paths.py` (2 changed docs, 181 citations, 0
missing) all passed. Baseline diff touches only `crates/gravity/fn`
(`unsafe_count` 165 -> 117, `unwrap_expect` 66 -> 62) and totals
(`16319 -> 16271`, `14613 -> 14609`).

## Current baseline snapshot (2026-12-22)

Generated with `python3 scripts/ci/security_ratchet.py --update` on the
merged baseline after W115/W121/W122/W130/W131/W132 (adds W131
`bufmgr` phase-2 helpers and W132 `gravity/exec` safe byte/raw helpers).
Scanned: **4,451 files in 945 crate directories**.

| Metric | Count |
|---|---:|
| `unsafe_count` | 14,076 |
| `unwrap_expect` | 13,968 |
| `panic` | 1,130 |
| `unimplemented_todo` | 0 |

Top offenders by crate (current snapshot):

### `unsafe_count`

| Crate | Count |
| --- | ---: |
| `crates/backend/snowball/dict_snowball` | 731 |
| `crates/gravity/kernels` | 619 |
| `crates/gravity/lowerv4` | 286 |
| `crates/_support/pagepool` | 303 |
| `crates/gravity/hosts` | 296 |
| `crates/gravity/exec` | 204 |
| `crates/_support/mcx` | 271 |
| `crates/gravity/abi` | 268 |
| `crates/backend/optimizer/plan/planner` | 260 |
| `crates/backend/access/gin/gin` | 250 |

### `unwrap_expect`

| Crate | Count |
| --- | ---: |
| `crates/backend/optimizer/plan/planner` | 1999 |
| `crates/backend/nodes/nodes_core` | 537 |
| `crates/backend/parser/gram_core` | 504 |
| `crates/gravity/hosts` | 393 |
| `crates/backend/utils/adt/ruleutils` | 342 |
| `crates/backend/commands/tablecmds` | 340 |
| `crates/backend/nodes/copyfuncs` | 324 |
| `crates/gravity/decompose` | 309 |
| `crates/backend/parser/parser_analyze` | 239 |
| `crates/backend/tcop/utility` | 232 |

### `panic`

| Crate | Count |
| --- | ---: |
| `crates/backend/optimizer/plan/planner` | 113 |
| `crates/backend/utils/adt/ruleutils` | 33 |
| `crates/backend/utils/adt/jsonpath_exec` | 26 |
| `crates/backend/executor/execexpr` | 25 |
| `crates/backend/utils/sort/tuplesort` | 15 |
| `crates/backend/access/common/reloptions` | 14 |
| `crates/backend/catalog/aclchk` | 14 |
| `crates/backend/parser/gram_core` | 14 |
| `crates/backend/tcop/postgres` | 14 |
| `crates/_support/pgsync` | 12 |

`unimplemented_todo` is zero across all crates at this snapshot.

These are static text counts with the exclusions above; they are not directly
comparable to the raw whole-tree grep counts quoted in `threat-model.md`
(which included test modules and did not mask comments/strings). Do not treat
a low count in a crate as evidence of memory safety.

## Limitations and complements

- **No semantics or reachability.** The ratchet cannot tell whether an
  `unsafe` block is sound, whether `unwrap()` is on a trusted invariant, or
  whether a panic is reachable from untrusted input. It only prevents the
  coarse debt from growing under the defined heuristic.
- **Lexical heuristics, not a Rust parser.** Comment/string masking and
  test-only `#[cfg(...)]` item masking are best-effort lexical matching.
  `cfg_attr`, non-test-only `any(...)`/`not(test)`, inner `#![cfg(test)]`
  attributes, statement/expression-level cfg attributes, unusual
  macro/attribute/item forms, and generated code may be under- or
  over-masked; path-based test exclusions leave some test helpers counted.
  Changes to the counting rules must be reviewed and documented here and in
  the script.
- **Not a replacement for deeper gates.** Use this alongside:
  - `cargo-geiger`-style dependency/unsafe reporting and manual unsafe
    inventory/ownership review (planned, not wired here);
  - Miri / ASan / TSan sanitizer and fuzzing lanes for unsafe, FFI, parser,
    columnar/Parquet, WAL, and JIT code (tracked in
    `docs/production/GOALS.md` / `verification-gaps.md`);
  - the existing `crates/gravity/lint` debt ledgers and rules;
  - code review of every new `unsafe` block and input-reachable panic path.
- **Test and generated code are outside this count.** Test-only debt is not
  tracked here; macro expansions/generated files are only counted as source
  text where present.

## W94 gravity/kernels unsafe reduction (2026-12-22)

Focused audit/reduction on branch `swarm/w94-kernels-unsafe` inside
`crates/gravity/kernels` only (doc and baseline changes scoped to this
section). Full inventory, helpers, and validation details are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w94-gravitykernels-unsafe-reduction-2026-12-22).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/kernels` | `unsafe_count` | 860 | 760 | -100 |
| **Totals** | `unsafe_count` | 16319 | 16219 | -100 |
| **Totals** | `unwrap_expect` | 14613 | 14613 | 0 |
| **Totals** | `panic` | 1156 | 1156 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The reduction replaces leaf `unsafe fn` pointer dereference/arithmetic and
raw pointer parameter contracts with safe slice/reference helpers (including
`CountIndex::image/prefetch/store_reps/fold_reps` on slice-backed views,
`Fills::{quiet,advance,reset}`, `copy_row`, `head` slot/tally helpers,
`PairFold` record-word slices, `slot_word`/`Plan::key_out`, `Img::with`,
and pure-safety `host!` entries), preserving ABI/function-pointer shapes and
existing behavior. Remaining kernels unsafe is concentrated in ABI word/raw
pointer entry points, `Host::run` implementations, manual record/lane/row
boundaries, and `fold_jit`/`unsafe impl Sync` sites; Snowball (1,244),
execexpr (463), and driver (453) remain the next large unsafe targets.

Validation: `cargo check` and `cargo clippy --lib --no-deps -- -D warnings`
passed with and without `--features hand-kernels`; `cargo test -p
gravity_kernels` (157 lib, 123 suite; 4 ignored), hand-kernels lib (157) and
`lab_kernels` (11) passed; `cargo metadata --locked --no-deps` and
`git diff --check` passed; `security_ratchet.py --update` changed only
`crates/gravity/kernels` `unsafe_count` and totals `unsafe_count`, with
`--check` and `--self-test` (26 checks) passing.

Integration follow-up (post-merge): updated the four `gravity_exec` callers
of the new safe slice/ref APIs (`RunShape::compact_bytes(&SortRun)` in
`crates/gravity/exec/src/ops/sort/raw.rs`; `Fills::{quiet,advance,reset}` in
`crates/gravity/exec/src/table/raw/owner.rs`), with `SAFETY` comments on the
trusted raw-pointer slice constructions. No compatibility wrappers or
reverts were needed and the kernel count stayed `760` (baseline unchanged).
Verified: `cargo test --locked --offline -p gravity_fn --lib` (81 passed),
`cargo test -p gravity_exec --lib` (293 passed), `cargo check` for
`gravity_exec`, `gravity_fn`, `gravity_hosts`, `gravity_lowerv4`,
`gravity_program`, `gravity_backend`, `gravity_lower`, `gravity_parallel`,
`gravity_pool`, `gravity_driver`, `gravity_hosts_it`, `gravity_lowerv4_it`,
and `main_main`; `gen-gravity-function-tiers.py --check` and
`git diff --check` passed.

## W98 execexpr safety burndown (2026-12-23)

Follow-up to W95 on branch `swarm/w98-execexpr-safety` inside
`crates/backend/executor/execexpr/**` (doc and baseline changes scoped to
this section). Details, per-file categories, safety arguments, and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w98-execexpr-safety-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 463 | 373 | -90 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 166 | 1 | -165 |
| `crates/backend/executor/execexpr` | `panic` | 25 | 6 | -19 |
| **Totals** | `unsafe_count` | 16171 | 16081 | -90 |
| **Totals** | `unwrap_expect` | 14608 | 14443 | -165 |
| **Totals** | `panic` | 1156 | 1137 | -19 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change converted compile-time node/field/layout casts and setup-walker
failures to typed `PgResult` internal errors; replaced the interpreter's raw
step-pointer cursor with a bounds-checked indexed loop; centralized
`fcinfo`/`FmgrInfo` argument access behind documented `FuncCall`/`Call2`/
`CallThin`/`FuncFrame` helpers; and converted malformed JSON/XML/row/domain/
aggregate invariant paths to typed errors while retaining deliberate loud
panics for missing slots, driver-less subplans, unarmed array result mcx, and
the planner-rewritten PARAM_SUBLINK case tested by existing tests. Remaining
`unwrap_expect=1` is `agg_datum_free`'s layout invariant; remaining panics
are those invariant guards. Validation (offline, locked, crate-local):
`cargo test --locked --offline -p execexpr` passed 144/144 (3 new regression
tests), `cargo clippy --locked --offline -p execexpr --lib --no-deps -- -D
warnings` passed, `cargo metadata --locked --no-deps` and `git diff --check`
passed, and `security_ratchet.py --check` / `--update` / `--check` /
`--self-test` (26 checks) passed. Baseline diff touches only
`crates/backend/executor/execexpr` (`unsafe_count` 463 -> 373,
`unwrap_expect` 166 -> 1, `panic` 25 -> 6) and the matching totals.

## W99 bufmgr storage-safety audit (2026-12-23)

Focused audit on branch `swarm/w99-bufmgr-safety` inside
`crates/backend/storage/buffer/bufmgr` only (doc and baseline changes
scoped to this section). Full categories, safety arguments, and validation
are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/storage/buffer/bufmgr` | `unsafe_count` | 114 | 61 | -53 |
| `crates/backend/storage/buffer/bufmgr` | `unwrap_expect` | 26 | 4 | -22 |
| `crates/backend/storage/buffer/bufmgr` | `panic` | 7 | 4 | -3 |
| **Totals** | `unsafe_count` | 16171 | 16118 | -53 |
| **Totals** | `unwrap_expect` | 14608 | 14586 | -22 |
| **Totals** | `panic` | 1156 | 1153 | -3 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The reduction converts lock-protected buffer-header/strategy control fields
to atomics (removing the `UnsafeCell` race hazard and both `unsafe impl
Sync/Send`), rebuilds the dense buffer lookup table around RAII fallible
entry arrays with lock-scoped checked slices, replaces local-buffer TLS
`UnsafeCell` borrowing with `RefCell` and one audited page-borrow closure,
and propagates pin/owner/checkpoint/IO-wait invariant failures as typed
`PgResult` errors (with rollback/lock restore and condition-variable cleanup)
instead of panicking. fsync/WAL-flush error escalation and `PANIC`
durability semantics are unchanged.

Validation (offline, locked, crate-local): `cargo test --locked --offline
-p bufmgr` (121 passed), `cargo clippy --locked --offline -p bufmgr --lib
--no-deps -- -D warnings` (clean), `cargo metadata --locked --no-deps`,
`git diff --check`, and `security_ratchet.py --check/--update/--check/
--self-test` (26 checks OK). Baseline diff touches only
`crates/backend/storage/buffer/bufmgr` (`unsafe_count` 114 -> 61,
`unwrap_expect` 26 -> 4, `panic` 7 -> 4) and totals (`16171 -> 16118`,
`14608 -> 14586`, `1156 -> 1153`).

## W105 execexpr phase-2 safe accessors (2026-12-23)

Follow-up to W98 on branch `swarm/w105-execexpr-phase2` inside
`crates/backend/executor/execexpr/**` (doc and baseline changes scoped to this
section). Full helpers/categories, per-file safety arguments, remaining
categories, and validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w105-execexpr-phase-2-safe-accessors-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 373 | 87 | -286 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 1 | 1 | 0 |
| `crates/backend/executor/execexpr` | `panic` | 6 | 6 | 0 |
| **Totals** | `unsafe_count` | 16028 | 15742 | -286 |
| **Totals** | `unwrap_expect` | 14421 | 14421 | 0 |
| **Totals** | `panic` | 1133 | 1133 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Added shared audited cell/slice/state/datum boundary helpers in `steps.rs`
(with safe `OutRef` accessors and safe `FuncCall`/`Call2`/`FuncFrame` fcinfo
and FmgrInfo access), replaced raw register/output/state accesses in
`interp.rs`, array/jsonb/xml/domain workspace and raw allocation/field-slot
operations in `compile.rs`, while leaving the public infallible
`agg_datum_*` contracts and deliberate invariant-loud panics unchanged. The
one remaining `unwrap_expect` is `agg_datum_free`'s layout invariant; the
remaining 6 panics are the documented invariant guards. Miri/ASan coverage was
not run (no Miri component available for the pinned toolchain; no ASan
harness run). Validation (offline, locked, crate-local): `cargo test --locked
--offline -p execexpr` passed 146/146 (2 new helper tests), `cargo clippy
--locked --offline -p execexpr --lib --no-deps -- -D warnings` passed,
`cargo fmt -p execexpr -- --check`, `cargo metadata --locked --no-deps` and
`git diff --check` passed, and `security_ratchet.py --check` / `--update` /
`--check` / `--self-test` (26 checks) passed. Baseline diff touches only
`crates/backend/executor/execexpr` (`unsafe_count` 373 -> 87) and totals
(`16028 -> 15742`).

## W107 execexpr agg-datum fallible contract and safety burndown (2026-12-23)

Follow-up to W98/W105 on branch `swarm/w107-execexpr-agg` inside
`crates/backend/executor/execexpr/**` plus the affected hosted-aggregate
caller in `crates/gravity/hosts/src/ops/agg/trans/hosted/raw.rs` (doc and
baseline changes scoped to this section). Full contract, helper safety
arguments, validation notes, and remaining categories are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w107-execexpr-agg-datum-fallible-contract-and-safety-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 87 | 63 | -24 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 1 | 0 | -1 |
| `crates/backend/executor/execexpr` | `panic` | 6 | 4 | -2 |
| **Totals** | `unsafe_count` | 15705 | 15681 | -24 |
| **Totals** | `unwrap_expect` | 14378 | 14377 | -1 |
| **Totals** | `panic` | 1132 | 1130 | -2 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Made `agg_datum_free` fallible (`PgResult<()>`) with a shared
`datum_copy_layout` helper, returning typed `ERRCODE_INTERNAL_ERROR` errors
for layout overflow and unsupported by-ref typlens while preserving OOM
propagation; migrated internal callers and the `gravity/hosts` aggregate
transition caller with `?`, and re-export compatibility in `gravity/expr`
needed no edit. Removed 24 remaining execexpr unsafe tokens through safe
slice indexing, shared `raw_ref`/`raw_mut`/`raw_slice`/`cell_write`
helpers, `datum_plain_payload` reuse, `NonNull::cast` lifetime erasure, and
`cstring_with_nul_len` output decoding. Converted the array-op unarmed
result-context panic and driver-less SubPlan suspension panic to typed
internal errors, and updated tests. Remaining execexpr `unsafe_count=63`
is centralized audited raw cell/varlena helpers (`steps.rs` 25), public
unsafe aggregate/copy contracts and FFI boundaries (`interp.rs` 23),
plan-lifetime erasures/node hooks (`compile.rs` 9), domain result-arming
(`domain.rs` 3), and expanded-array/callback FFI (`arrayops.rs` 3);
remaining `panic=4` are the deliberate missing-slot/no-result guards and
the compile PARAM_SUBLINK invariant. Miri/ASan coverage was not run locally
(no Miri component for the pinned toolchain; no ASan harness).

Validation (offline, locked, crate-local): `cargo test --locked --offline
-p execexpr` passed 149/149 (3 new tests); `cargo check --locked --offline
--all-targets -p execexpr -p gravity_expr -p gravity_hosts` passed; clippy
`--lib --no-deps -- -D warnings` passed for those crates; `cargo fmt` check,
`cargo metadata --locked --offline --no-deps`, `git diff --check`,
`security_ratchet.py --check` / `--update` / `--check` / `--self-test`
(26 checks) passed; baseline diff touches only
`crates/backend/executor/execexpr` and totals. `gravity_hosts` and
`gravity_expr` had one unrelated pre-existing-style failure each in untouched
modules (`dict::text_hosts::owner_tests::d4536...`,
`percode::d1832::an_empty_constant...`), reproduced individually; targeted
hosted-aggregate integration modules passed 14/14.

## W104 gravity/driver safety burndown (2026-12-23)

Focused audit on branch `swarm/w104-driver-safety` inside
`crates/gravity/driver/**` only (doc and baseline changes scoped to this
section). Full category audit, safe helpers, SAFETY arguments, pre-existing
test notes, and validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w104-gravitydriver-safety-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/driver` | `unsafe_count` | 453 | 415 | -38 |
| `crates/gravity/driver` | `unwrap_expect` | 45 | 2 | -43 |
| `crates/gravity/driver` | `panic` | 6 | 5 | -1 |
| **Totals** | `unsafe_count` | 16028 | 15990 | -38 |
| **Totals** | `unwrap_expect` | 14421 | 14378 | -43 |
| **Totals** | `panic` | 1133 | 1132 | -1 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change adds the audited `StmtRef` reservation pointer newtype (unsafe
constructor, safe field-borrow accessor) and removes repeated raw statement
derefs across `hostimpl/arena`, `node/raw`, `mem/grow`; makes the
`SinkCalls`/`LegClaims` monomorphised trampolines safe private function
pointers with one documented unsafe conversion each; centralizes worker trap
hosts behind one `unsupported_on_worker` boundary; adds bounded
`RegionBuf` poison/protection helpers and safe `wrapping_add` offsets; stores
fence copies as bytes (`Vec<u8>`) with no byte-view cast; drops the raw
`Open.program` pointer in favour of the exec's program reference; and
converts closed pull adapter, missing spill/section/park/RowMark/shift,
malformed short-slice and witness-helper paths to typed errors or checked
fallbacks (keeping the 5 deliberate mode-gated abort/check panics and 2
`pull::with_open` generic-adapter expects). Tests added:
`short_slices_read_zero_without_panicking`,
`closed_adapter_fetch_and_rewind_report_typed_errors`, and
`stmt_ref_round_trips_a_reservation_or_none`; witness test call sites were
updated for the fallible helper API.

Validation (offline, locked, crate-local): `cargo check --locked --offline
-p gravity_driver --all-targets` passed; `cargo test --locked --offline
-p gravity_driver --lib` passed 140/140 (1 pre-existing platform test
skipped; full-package macOS/pre-existing failures reproduced unchanged on
clean HEAD, with targeted filtered suite modules passing); `cargo clippy
--locked --offline -p gravity_driver --lib --no-deps -- -D warnings` clean;
`cargo fmt -p gravity_driver -- --check`, `cargo metadata --locked
--no-deps`, `git diff --check`, and `security_ratchet.py --check/--update/
--check/--self-test` (26 checks) passed. Baseline diff touches only
`crates/gravity/driver` (`unsafe_count` 453 -> 415, `unwrap_expect` 45 -> 2,
`panic` 6 -> 5) and totals (`16028 -> 15990`, `14421 -> 14378`, `1133 ->
1132`).

## W110 types/nodes safe node-registry boundary (2026-12-23)

Focused audit on branch `swarm/w110-nodes-safety` inside
`crates/_support/types/nodes/**` only (doc and baseline changes scoped to
this section). Full category inventory, safety arguments, helper notes, and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w110-typesnodes-safe-node-registry-boundary-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/_support/types/nodes` | `unsafe_count` | 425 | 42 | -383 |
| `crates/_support/types/nodes` | `unwrap_expect` | 39 | 1 | -38 |
| `crates/_support/types/nodes` | `panic` | 1 | 1 | 0 |
| **Totals** | `unsafe_count` | 15705 | 15322 | -383 |
| **Totals** | `unwrap_expect` | 14378 | 14340 | -38 |
| **Totals** | `panic` | 1132 | 1132 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change makes `NodeVariant`/`PlanVariant` safe sealed traits and moves
every node-struct tag pairing into one audited registry
(`src/variants.rs`), removing 362 `unsafe impl`/`unsafe trait` tokens and
fixing a latent duplicate `T_CollateClause` implementation
(`rawnodes::CollateClause` now re-exports the canonical
`primnodes::CollateClause`). `Bitmapset`/`List` pointer arithmetic now goes
through checked slices and a `MaybeUninit` cell view (`-17`/`-4` unsafe),
and `equal()`'s 34 arm `unwrap`s collapse into one documented
`missing_comparator` error path (`-38` unwrap/expect overall including the
two `List` layout expects and one `cte_target_list` invariant). Tests add
registry tag/uniqueness and plan-tag agreement, the CollateClause alias
round-trip, and list/bitmap multiword edge cases.

Validation (offline, locked, crate-local): `cargo test --locked --offline
-p types_nodes` passed 84/84; `cargo check --locked --offline -p types_nodes
--all-targets` passed; `cargo clippy --locked --offline -p types_nodes --lib
--no-deps -- -D warnings` clean; `cargo fmt -p types_nodes -- --check`,
`cargo metadata --locked --no-deps`, `git diff --check`, and
`security_ratchet.py --check/--update/--check/--self-test` (26 checks)
passed. Dependent compile checks passed for `nodes_core`, `readfuncs`,
`outfuncs`, `copyfuncs`, `execexpr`, `gram_core` (`--all-targets`) and
`gravity_lowerv4` (`--lib`). Baseline diff touches only
`crates/_support/types/nodes` (`unsafe_count` 425 -> 42, `unwrap_expect`
39 -> 1, `files` 15 -> 16 for `src/variants.rs`) and totals
(`15705 -> 15322`, `14378 -> 14340`); concurrent W106/W107 baseline updates
may need totals rebased at merge.

## W113 dict_snowball transpiled stemmer safety (2026-12-23)

Focused audit on branch `swarm/w113-snowball-safety` inside
`crates/backend/snowball/dict_snowball/**` only (doc and baseline changes
scoped to this section). Full category inventory, safety arguments, helper
notes, and validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w113-dict_snowball-transpiled-stemmer-safety-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/snowball/dict_snowball` | `unsafe_count` | 1244 | 731 | -513 |
| `crates/backend/snowball/dict_snowball` | `unwrap_expect` | 1 | 0 | -1 |
| **Totals** | `unsafe_count` | 15298 | 14785 | -513 |
| **Totals** | `unwrap_expect` | 14339 | 14338 | -1 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The reduction removes 405 unnecessary `unsafe { ... }` wrappers around
generated `static mut a_N: [among; N]` array initializers (plain literals of
static symbol arrays and `&raw const` pointers; no unsafe operation), so all
48 generated stemmer files have zero unsafe blocks and only their C-translated
`unsafe fn` declarations remain (671). In `utilities.rs` (135 -> 30) it adds
safe slice-based `sym_cmp` and UTF-8 decoders `get_utf8`/`get_b_utf8`, a
shared grouping-bit mask helper, a safe `create_s`, negative-size/zero-length
guards in `eq_s`/`eq_s_b`, callback-safe `find_among`/`find_among_b`
(`Option` match instead of `unwrap_unchecked`), and `# Safety` docs with one
boundary per remaining unsafe fn. `api.rs` (8 -> 6) rejects negative env sizes
and documents one block per C entry point; `mem.rs` (6 -> 5) shares the
allocation helper and replaces `layout_for(...).expect(...)` with checked
`Option<Layout>` returning null on overflow (removing the crate's last
`unwrap_expect`). Seven targeted tests cover UTF-8 forward/backward edge
cases, grouping masks, byte compare, env buffer round-trips, negative sizes,
layout overflow, and `find_among`/`find_among_b` cursor updates; all 8 existing
language/reference oracle tests stay green.

Validation (offline, locked, crate-local): `cargo test --locked --offline -p
dict_snowball` passed 15/15; `cargo check --locked --offline -p dict_snowball
--all-targets` and `cargo clippy --locked --offline -p dict_snowball --lib
--no-deps -- -D warnings` clean; `cargo fmt -p dict_snowball -- --check`,
`cargo metadata --locked --no-deps`, `git diff --check`, and
`security_ratchet.py --check/--update/--check/--self-test` (26 checks)
passed. Baseline diff touches only `crates/backend/snowball/dict_snowball`
(`unsafe_count` 1244 -> 731, `unwrap_expect` 1 -> 0) and totals
(`15298 -> 14785`, `14339 -> 14338`).

## W106 gravity/driver phase-2 safe views and header helpers (2026-12-23)

Phase-2 follow-up to W104 on branch `swarm/w106-driver-phase2` inside
`crates/gravity/driver/**` only (doc and baseline changes scoped to this
section). Full helper/category audit, safety arguments, test notes, remaining
categories and validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w106-gravitydriver-phase-2-safe-views-and-header-helpers-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/driver` | `unsafe_count` | 415 | 119 | -296 |
| `crates/gravity/driver` | `unwrap_expect` | 2 | 2 | 0 |
| `crates/gravity/driver` | `panic` | 5 | 5 | 0 |
| **Totals** | `unsafe_count` | 15705 | 15409 | -296 |
| **Totals** | `unwrap_expect` | 14378 | 14378 | 0 |
| **Totals** | `panic` | 1132 | 1132 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change adds the audited `BoundCtx` host-context view (checked non-null
bound ctx with safe ctx/program/env/site/out/cancel and host-word accessors),
checked `SlotHome`/`WorkerHome` `NonNull` newtypes for `mem/grow.rs` `Home` and
`Leader`, safe shared memory/header helpers (`slice_at`, `region_slice`,
`header_ref`/`header_mut` with debug alignment checks, fill/arm/table-kind/
header reads, copy/free/pool-commit helpers), and safe spill table/scatter/
refill/helper operations. Host ABI entries and cross-crate `v4`/arena unsafe
signatures were preserved; deliberate panic gates and the 2 `pull::with_open`
expects remain. Tests added:
`mem::region::raw_helpers_tests::checked_slice_and_header_helpers_roundtrip_and_guard_null_or_empty`
and `hostimpl::raw::host_arg_helpers_tests::host_word_helpers_read_write_and_guard_null`.

Validation (offline, locked, crate-local): `cargo check --locked --offline
-p gravity_driver --all-targets` passed; `cargo test --locked --offline
-p gravity_driver --lib` 140 passed / 1 pre-existing macOS failure / 1 ignored
(with that pre-existing test skipped: 142 passed, 0 failed, 1 ignored);
`cargo test --locked --offline -p gravity_driver --test gravity_driver_suite`
353 passed / 2 pre-existing unfiltered-parent `should_panic` artifacts (same
as W104; targeted `t_pull:: t_rerun:: t_unadmitted_strict::` 25 passed);
`cargo clippy --locked --offline -p gravity_driver --lib --no-deps --
-D warnings` clean; `cargo fmt -p gravity_driver -- --check`,
`cargo metadata --locked --no-deps`, `git diff --check`, and
`security_ratchet.py --check` / `--update` / `--check` / `--self-test` (26
checks) passed. Baseline diff touches only `crates/gravity/driver`
(`unsafe_count` 415 -> 119) and totals (`15705 -> 15409`). Miri/ASan were not
run (no miri component available for the pinned toolchain; no ASan harness).

## W122 gravity/abi raw-boundary helpers and safe accessors (2026-12-23)

Focused audit on branch `swarm/w122-abi-safety` inside
`crates/gravity/abi/**` only (doc and baseline changes scoped to this
section). Full category inventory, safety arguments, helper notes, and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w122-gravityabi-raw-boundary-helpers-and-safe-accessors-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/abi` | `unsafe_count` | 344 | 268 | -76 |
| `crates/gravity/abi` | `unwrap_expect` | 4 | 1 | -3 |
| `crates/gravity/abi` | `panic` | 2 | 2 | 0 |
| **Totals** | `unsafe_count` | 14489 | 14413 | -76 |
| **Totals** | `unwrap_expect` | 14338 | 14335 | -3 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change separates safe pointer arithmetic (`.wrapping_add`) from the
remaining documented dereference/copy/slice blocks across `RowStore`,
`HashAgg`, `T1`, `Owned`/`OwnerTop`, `SortRun`, `DenseFront`, `HashBuild`,
`TopK`, `Rec`, and `Block`; adds `Rec::swap_bytes`, `Block::record`,
`HashAgg`/`T1::zero_at`, `SortRun::var_hdr`/`var_hdr_mut`, `Owned::finished`/
`Owned::top`, `HashBuild::zero_entries`/`insert_table`, `TopK::place_cells`,
and `RowStore::slice_mut`/`write_at` helpers; and removes the `buildrows`
`expect` origin parse and merge failure (`merge_from` now returns `false`) plus
the benchmark loop's `.unwrap()`. Public unsafe ABI constructors/views,
`unsafe impl Sync` markers, host callback types/macros/dispatch, and the two
shape-gate panics (`sentinel_slot`, wasm32 `call_typed`) are preserved; the
one remaining `expect` is `WideLayout::compute`'s record-shape invariant.
Tests added cover short slice images/full merge refusal, partitioned build
sorting/ranges, `T1::of` region shape checks, and `TopK::insert_by` custom
order placement.

Validation (offline, locked, crate-local): `cargo test --locked --offline -p
gravity_abi` passed 64/0/2 ignored (plus `breaker` and `unwind_pad` targets);
`cargo check --locked --offline -p gravity_abi --all-targets` and `cargo
clippy --locked --offline -p gravity_abi --lib --no-deps -- -D warnings` clean;
`cargo fmt -p gravity_abi -- --check`, `cargo metadata --locked --no-deps`,
`git diff --check`, and `security_ratchet.py --check/--update/--check/
--self-test` (26 checks) passed. Baseline diff touches only
`crates/gravity/abi` and totals (the pre-existing unscoped `waldesc`
reduction was left for coordinator merge; current-tree scan totals are
`14413 / 14332 / 1130 / 0`). Dependent compile checks passed for
`gravity_lowerv4`, `gravity_exec`, `gravity_kernels`, and `main_main`
(`--lib`).

## W115 gravity/kernels phase-2 safe boundary views (2026-12-23)

Follow-up to W94 on branch `swarm/w115-kernels-phase2` inside
`crates/gravity/kernels/**` (doc and baseline changes scoped to this
section). Details, helper safety contracts, categories and validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w115-gravitykernels-phase-2-safe-boundary-views-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/kernels` | `unsafe_count` | 760 | 619 | -141 |
| `crates/gravity/kernels` | `unwrap_expect` | 20 | 18 | -2 |
| `crates/gravity/kernels` | `panic` | 1 | 1 | 0 |
| **Totals** | `unsafe_count` | 15298 | 15157 | -141 |
| **Totals** | `unwrap_expect` | 14339 | 14337 | -2 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change adds `src/view.rs` with checked byte/word and record views plus
audited raw-boundary wrappers (row/lane/site/record/table/appender/work
operations), converts `owner_fold`'s word helpers to byte slices,
replaces `fold_jit`'s `UnsafeCell`/`unsafe impl Sync` slot storage with a
mutex-guarded owner, makes `table/emit` `Work`/`Narrow`/`desc_layout` and
`common_len` safe (dropping two `try_into().unwrap()`), and converts the
row/table/merge/window/leader/dict/tier-3 helpers to the shared views
(including `RowCmp` comparison/head paths, `cmp_rows`, `var_shape`,
`point_images`, `SortCopy::new`, `declare_rows` and `abandon`). Public
`host!`/`extern "C"` entries, `Host::run` impls and raw callback fields stay
`unsafe`; the remaining deliberate `panic=1` is
`table/entries.rs::filter_at`'s const depth assertion. Validation (offline,
locked, crate-local): `cargo check --all-targets` (default and
`--features hand-kernels`), `cargo test` (160 lib, 123 suite, 4 ignored;
hand-kernels lib 160 / lab_kernels 11), clippy `--lib --no-deps -- -D
warnings` (both feature sets), `cargo fmt -- --check`, `cargo metadata
--locked --no-deps`, `git diff --check`, and `security_ratchet.py
--check/--update/--check/--self-test` (26 checks) all passed; dependent
`gravity_exec`, `gravity_hosts` and `main_main` checks passed. Baseline
diff touches only `crates/gravity/kernels` (`unsafe_count` 760 -> 619,
`unwrap_expect` 20 -> 18, `files` 108 -> 109) and totals
(`15298 -> 15157`, `14339 -> 14337`).

## W121 mcx safety boundary and panic burndown (2026-12-23)

Focused audit on branch `swarm/w121-mcx-safety` inside
`crates/_support/mcx/**` only (docs and baseline scoped to this crate and
totals). Full category inventory, helper notes, safety arguments, tests and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w121-mcx-safety-boundary-and-panic-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/_support/mcx` | `unsafe_count` | 333 | 271 | -62 |
| `crates/_support/mcx` | `unwrap_expect` | 20 | 2 | -18 |
| `crates/_support/mcx` | `panic` | 10 | 10 | 0 |
| **Totals** | `unsafe_count` | 14489 | 14427 | -62 |
| **Totals** | `unwrap_expect` | 14338 | 14320 | -18 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The reduction adds the sealed typed `AtomicFn<F>` boundary (new
`src/atomic_fn.rs`) to replace all function-hook `AtomicPtr<()>` statics and
`transmute` loads across `lib.rs`/`governor.rs`/`ladder.rs`/`heap.rs`, and a
private scoped `LedgerRef` TLS borrow helper in `governor.rs` replacing
repeated `LEDGER` raw-pointer dereferences. Panic/unwrap cleanup removes
`Vec::pop`/layout/format/CLI expects and `statement_start`'s unwrap, keeps
the two deliberate aset dedicated-chunk expects and all 10 loud panic
boundaries (thread-hook capacity, `SendRoot` refusals, debug moved/poisoned
context guards, no_std OOM/alloc-ceiling/raise fallbacks, slab layout
mismatch and debug double-free diagnostics). `governor.rs`/`revoke.rs` add a
no_std-only dead-code allow so the no-default-feature clippy lane passes, and
`tests/unobserved_root.rs` uses `catch_unwind` so the process-isolated
`should_panic` test passes in the unfiltered parent while still asserting the
message.

Validation (offline, locked, crate-local): `cargo test --locked --offline -p
mcx` passed 230 lib + 14 `mcx_suite` + 1 `oom_reserve` + 8 doctests;
`cargo check --locked --offline -p mcx --all-targets` passed; `cargo clippy
--locked --offline -p mcx --lib --no-deps -- -D warnings` passed (also with
`--features std`); `cargo fmt -p mcx -- --check`, `cargo metadata --locked
--no-deps`, `git diff --check`, `check_doc_paths.py` (2 changed docs, 295
citations checked, 0 missing), and `security_ratchet.py --check/--update/
--check/--self-test` (26 checks) passed. The scoped baseline diff touches
only `crates/_support/mcx` (`files` 24 -> 25, `unsafe_count` 333 -> 271,
`unwrap_expect` 20 -> 2) and totals (`unsafe_count` 14489 -> 14427,
`unwrap_expect` 14338 -> 14320, `files` 4445 -> 4446); the concurrent
pre-existing `crates/bin/waldesc` reduction and new `pg_waldump` entry were
left out of this branch's baseline for coordinator merge, so raw scan totals
are 14427 / 14317 / 1130 (4448 files / 945 crates).

## W130 gravity/lowerv4 safety and invariant burndown (2026-12-23)

Focused audit on branch `swarm/w130-lowerv4-safety` inside
`crates/gravity/lowerv4/**` only (docs and baseline scoped to this crate and
totals). Full helper/category notes, tests, remaining inventory and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w130-gravitylowerv4-safety-and-invariant-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/lowerv4` | `unsafe_count` | 309 | 286 | -23 |
| `crates/gravity/lowerv4` | `unwrap_expect` | 224 | 16 | -208 |
| `crates/gravity/lowerv4` | `panic` | 0 | 0 | 0 |
| **Totals** | `unsafe_count` | 14210 | 14187 | -23 |
| **Totals** | `unwrap_expect` | 14312 | 14104 | -208 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The change adds safe slice byte accessors (`src/bytes.rs`), makes `Rt`'s
region view private with safe checked record/key/hash/link/room reads, and
converts the hashjoin append/serialize/image/dense/dedup/rowfilter helpers
and `saop_bytes` tag reads to safe slice operations. It also replaces 186
non-void `call_host(..).expect(..)` sites with one typed-refusal helper and
turns real `Option`/shape expects (state slots, node-tag arms, twin/merge
lookups, numeric facts, pass records, gather state, etc.) into checked
handling or `Reason::Bug` refusals. Remaining `unsafe_count=286` is dominated
by `host!`/`Host::run` ABI entries and raw region files; remaining
`unwrap_expect=16` is 6 in the test-only `ops/agg/raw/testkit.rs` module and
10 lowering-invariant guards.

Validation (offline, locked, crate-local): `cargo test --locked --offline -p
gravity_lowerv4` passed 639/641 with the two pre-existing HEAD source-text
failures (`ops::hashjoin::drain::lower::tests::a2a_names_are_drain_spool_own`
and `rep::varlena::key_canon::tests::key_canon_is_asked_before_the_other_text_key_images`,
reproduced unchanged with W130 changes stashed); `cargo check --locked
--offline -p gravity_lowerv4 --all-targets`, clippy `--lib --no-deps -- -D
warnings`, `cargo fmt -p gravity_lowerv4 -- --check`, `cargo metadata
--locked --no-deps`, `git diff --check`, and `security_ratchet.py
--check/--update/--check/--self-test` (26 checks) passed. Baseline diff
touches only `crates/gravity/lowerv4` (`files` 679 -> 680, `unsafe_count`
309 -> 286, `unwrap_expect` 224 -> 16) and totals (`files` 4449 -> 4450,
`unsafe_count` 14210 -> 14187, `unwrap_expect` 14312 -> 14104).
`check_doc_paths.py` passed on both changed docs (2 files, 314 citations
checked, 0 missing).

## W131 bufmgr phase-2 safe hardening (2026-12-23)

Follow-up to W99 on branch `swarm/w131-bufmgr-phase2` inside
`crates/backend/storage/buffer/bufmgr/**` (doc and baseline changes scoped
to this crate and totals). Full categories, checked helpers, tests and
validation are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w131-bufmgr-phase-2-safe-hardening-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/storage/buffer/bufmgr` | `unsafe_count` | 61 | 37 | -24 |
| `crates/backend/storage/buffer/bufmgr` | `unwrap_expect` | 4 | 4 | 0 |
| `crates/backend/storage/buffer/bufmgr` | `panic` | 4 | 4 | 0 |
| **Totals** | `unsafe_count` | 14210 | 14186 | -24 |
| **Totals** | `unwrap_expect` | 14312 | 14312 | 0 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Added checked extent geometry/reservation layout arithmetic and release-range
validation, bounds-checked extent state slices, documented safe syscall
wrappers (`sysconf`, `mmap`, `madvise`, `mincore`), shared page
read/copy/zero boundary helpers reused by read/write/checksum/dbcopy/resize,
`PageRef`/`PageMut` LSN views, a safe `write_descriptors` boundary and
`RefCell` private-ref TLS. Remaining `unsafe_count=37` is centralized raw
allocation/pool/page/syscall boundaries; `unwrap_expect=4` and `panic=4` are
the documented deliberate boot-order/void-seam/invariant boundaries
unchanged. Miri/ASan were not run locally (missing components and no network
installs; recommend CI Miri/ASan lanes). Validation (offline, locked,
crate-local): `cargo test --locked --offline -p bufmgr` (130 passed),
`cargo check --locked --offline -p bufmgr --all-targets` (clean), `cargo
clippy --locked --offline -p bufmgr --lib --no-deps -- -D warnings` (clean),
`cargo fmt -p bufmgr -- --check`, `cargo metadata --locked --no-deps`,
`git diff --check`, `check_doc_paths.py`, and `security_ratchet.py --check/
--update/--check/--self-test` (26 checks) passed. Baseline diff touches only
`crates/backend/storage/buffer/bufmgr` (`unsafe_count` 61 -> 37) and totals
(`14210 -> 14186`).

## W132 gravity/exec safety burndown (2026-12-23)

Focused panic/unwrap/unsafe reduction on branch `swarm/w132-exec-safety`
inside `crates/gravity/exec/**` only (docs and baseline scoped to this crate
and totals). Full category inventory, helper contracts, tests, and validation
are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w132-gravityexec-safety-burndown-2026-12-23).

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/exec` | `unsafe_count` | 291 | 204 | -87 |
| `crates/gravity/exec` | `unwrap_expect` | 144 | 8 | -136 |
| `crates/gravity/exec` | `panic` | 3 | 3 | 0 |
| **Totals** | `unsafe_count` | 14210 | 14123 | -87 |
| **Totals** | `unwrap_expect` | 14312 | 14176 | -136 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The reduction converts 136 invariant `unwrap`/`expect` sites in node-dispatch,
admission/entry, portal/runner, point-plan, sort/merge/memoize, and
legs/message-framing paths into typed `PgResult` error propagation, checked
optional branches, or explicit planner/refusal fallbacks; the 3 loud
QueryDesc-handle contract panics stay intentional. It adds safe byte/word
slice views in `crates/gravity/exec/src/bytes.rs` (with bounds/round-trip
tests) and documented audited raw-boundary helpers in
`crates/gravity/exec/src/raw.rs`, then uses them to replace repeated raw
pointer reads/writes, context-param/magic/object lookups, runner-frame
borrows, and region walks across rerun/ctescan/subplan/initplan/window/
mergejoin/append/material/setop/sort/legs raw homes. ABI `Head::op` callbacks
and owner-fold raw tables stay as explicit unsafe boundaries; no ABI layout or
public executor API changed. Added/updated tests: `bytes` word/slice/bounds,
`raw` word/copy/slice bounds, and `legs::message_end` truncated-header edge.

Validation (offline, locked, crate-local): `cargo test --locked --offline -p
gravity_exec --no-fail-fast` passed 298 lib + 148 suite + 3 standalone
integration targets + 0 doctests, with 3 pre-existing failures reproduced on
clean `HEAD` (`admit::tests::first_gates_follow_c_init_order`,
`t_rearm_e2_lives_answers::every_declared_live_answers_exactly_the_questions_it_writes`,
`t_inputs_front_census::every_refusal_is_named_and_counted`); `cargo check
--locked --offline -p gravity_exec --all-targets`, `cargo clippy --locked
--offline -p gravity_exec --lib --no-deps -- -D warnings`, `cargo fmt -p
gravity_exec -- --check`, `cargo metadata --locked --no-deps`, `git diff
--check`, `check_doc_paths.py`, and `security_ratchet.py --check/--update/
--check/--self-test` (26 checks) passed; dependent compile checks passed for
`gravity_hosts`, `gravity_driver`, `gravity_lowerv4`, and `main_main` (`--lib`).
Scoped baseline diff touches only `crates/gravity/exec` (`files` 176 -> 177,
`unsafe_count` 291 -> 204, `unwrap_expect` 144 -> 8) and totals (`files` 4449
-> 4450, `unsafe_count` 14210 -> 14123, `unwrap_expect` 14312 -> 14176).
