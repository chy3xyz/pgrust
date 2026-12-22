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
2. **Masks whole `#[cfg(test)]` items** using brace/semicolon/macro-delimiter
   matching (after comment/string masking): `mod`, `fn`, `impl`, `struct`,
   `enum`, `union`, `trait`, `extern`, `static`, `const`, `type`, `use`,
   `pub...`, `unsafe`/`async`/`default`/`auto`, `macro_rules!`, and macro item
   invocations such as `thread_local! { ... }`. Only the exact `#[cfg(test)]`
   attribute is recognized; statement/expression-level attributes that are not
   an item and other `cfg` forms (for example `#[cfg(all(test, ...))]`) remain
   counted conservatively.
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
- **Inline `#[cfg(test)]` items:** masked as described above.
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
than raising the baseline.

Audit highlights and next steps:

- **Generated `gravity/fn` shims were the top unsafe opportunity**
  (addressed by W80 below). `scripts/gen-gravity-function-tiers.py` wrapped
  every translated shim body in a blanket `unsafe { ... }` (1,760 `unsafe`
  occurrences across `byref_val`, `byref_ref`, `byval`, `view_val`,
  `val_view` — 1,454 per-body wrappers plus 306 inner blocks), plus 1,621
  `Addr(transmute)` entries in `catalog.rs`. W80 fixed the generator and
  regenerated rather than hand-editing.
- **Scanner lexical limitation:** `#[cfg(test)]` item masking can end early
  when a test module contains a block/closure inside call parentheses
  (`{` inside parentheses is not counted, `}` is), so some test-only sites are
  conservatively counted. Fixing this belongs in a reviewed scanner change
  with a fresh baseline review.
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

## W80 generator unsafe cleanup (2026-12-22)

Follow-up to W74 on branch `swarm/w80-gravity-fn-unsafe`: fixed the
`gravity/fn` shim generator so translated bodies no longer carry a blanket
`unsafe { ... }` wrapper, then regenerated all affected family files and
locked the reduction into the baseline. Details are in
[`docs/production/unsafe-audit-pilot.md`](../production/unsafe-audit-pilot.md#w80-generator-unsafe-cleanup-2026-12-22).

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
  passed; baseline diff touches only `crates/gravity/fn.unsafe_count` and
  totals `unsafe_count`.

Remaining unsafe categories and next steps: `catalog.rs` `Addr(transmute)`
(1,621) can be centralized behind one audited raw-fn constructor; the 670
localized body blocks can shrink via safe `View` payload/interval helpers
and an `EXTRA__` cell accessor; Snowball (1,244), kernels (1,057),
driver/exec/execexpr (~1,405), lowering raw modules (455), and support
runtime crates remain the next unsafe audit targets. Fix the pre-existing
`t_tiers::lints` allocation-tag drift (generator/rustfmt tag placement plus
hand-written sites) as a separate reviewed change.

## Current baseline snapshot (2026-12-22)

Generated with `python3 scripts/ci/security_ratchet.py --update` on the
worktree baseline commit (refreshed by W74, then ratcheted down by W80).
Scanned: **4,440 files in 942 crate directories**.

| Metric | Count |
|---|---:|
| `unsafe_count` | 19,426 |
| `unwrap_expect` | 19,185 |
| `panic` | 1,333 |
| `unimplemented_todo` | 0 |

Top offenders by crate (current snapshot):

### `unsafe_count`

| Crate | Count |
| --- | ---: |
| `crates/gravity/fn` | 2417 |
| `crates/backend/snowball/dict_snowball` | 1244 |
| `crates/gravity/kernels` | 1057 |
| `crates/gravity/driver` | 475 |
| `crates/gravity/exec` | 466 |
| `crates/backend/executor/execexpr` | 464 |
| `crates/gravity/lowerv4` | 455 |
| `crates/_support/types/nodes` | 425 |
| `crates/_support/mcx` | 358 |
| `crates/gravity/abi` | 344 |

### `unwrap_expect`

| Crate | Count |
| --- | ---: |
| `crates/backend/optimizer/plan/planner` | 2427 |
| `crates/gravity/lowerv4` | 763 |
| `crates/backend/nodes/nodes_core` | 537 |
| `crates/gravity/hosts` | 521 |
| `crates/backend/parser/gram_core` | 504 |
| `crates/gravity/exec` | 478 |
| `crates/gravity/decompose` | 416 |
| `crates/backend/access/pgrcolumnar/pgrc_am` | 379 |
| `crates/backend/utils/adt/ruleutils` | 342 |
| `crates/backend/commands/tablecmds` | 340 |

### `panic`

| Crate | Count |
| --- | ---: |
| `crates/backend/optimizer/plan/planner` | 114 |
| `crates/backend/utils/adt/ruleutils` | 33 |
| `crates/gravity/lowerv4` | 26 |
| `crates/backend/utils/adt/jsonpath_exec` | 26 |
| `crates/backend/executor/execexpr` | 26 |
| `crates/gravity/hosts` | 18 |
| `crates/bin/fuzzgen` | 17 |
| `crates/backend/utils/sort/tuplesort` | 15 |
| `crates/backend/tcop/postgres` | 14 |
| `crates/backend/replication/walreceiver` | 14 |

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
  `#[cfg(test)]` item masking are best-effort lexical matching. Path-based test
  exclusions leave some test helpers counted, and unusual attribute/item forms
  may be under- or over-masked. Changes to the counting rules must be reviewed
  and documented here and in the script.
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
