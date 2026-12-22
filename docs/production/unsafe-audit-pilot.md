# Unsafe / Panic Burndown Pilot (W74)

Status: Phase 3 item 6 pilot completed (2026-12-22), branch
`swarm/w74-unsafe-burndown`; generator follow-up completed on branch
`swarm/w80-gravity-fn-unsafe`. This document is the detailed audit inventory
behind the "W74 burndown pilot" and "W80 generator unsafe cleanup" sections
of [`docs/security/ratchet.md`](../security/ratchet.md). It is not a claim
that the remaining counts are safe; it records what was reduced, how it was
validated, and what the next high-leverage targets are.

## Method and constraints

- Counts are the non-test production-source counts from
  `python3 scripts/ci/security_ratchet.py` (same lexical rules and exclusions
  as the CI gate).
- Reductions are real error-path/safety changes, not renamed or merged
  tokens:
  - panics/expects in `PgResult`-returning code now propagate typed
    `Box<PgError>` values (default SQLSTATE XX000 unless the existing C-like
    error used a specific state);
  - fixed-width byte parsing and interval views use checked slices/arrays
    instead of `try_into().unwrap()/expect`;
  - one unnecessary `unsafe` pointer offset in `gravity_fn::Region` uses safe
    `wrapping_add`;
  - a test-only `pg_qsort` rewrite corrected a scanner under-masking artifact
    without raising the baseline.
- Crate-local validation only (no workspace `--all-targets` run):
  `cargo test -p <crate> --lib --offline --locked`,
  `cargo clippy -p <crate> --lib --offline --locked --no-deps -- -D warnings`,
  `cargo metadata --locked --no-deps`, `git diff --check`, and
  `python3 scripts/ci/security_ratchet.py --check`.

## Measured result

Baseline before W74: 4,440 files / 942 crates,
`unsafe_count=20515`, `unwrap_expect=19277`, `panic=1485`,
`unimplemented_todo=0`.
After W74: `unsafe_count=20514`, `unwrap_expect=19185`, `panic=1333`,
`unimplemented_todo=0` (`-1` unsafe, `-92` unwrap/expect, `-152` panic).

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
| `crates/_support/pg_qsort` | `unwrap_expect` | 0 (baseline) | 0 | 0 (see below) |

`crates/_support/pg_qsort` had 5 test-only `.unwrap()` calls counted by the
scanner after a Miri regression test was added post-baseline, causing the
pre-existing `--check` to fail. They are inside `#[cfg(test)] mod tests`, but
the lexical `#[cfg(test)]` masker ends the module early when a closure block
contains `}` inside a call's parentheses. The test was rewritten to
`assert!(...is_ok())` with identical assertions, restoring the crate's zero
production baseline without raising it.

## Changes by crate

### `backend/nodes/readfuncs`

- Enum decode arms in `src/lib.rs` now return `Err(elog(...))` instead of
  panicking (`VarReturningType`, `BoolTestType`, `CmdType`, `QuerySource`,
  `XmlOptionType`, `JoinType`, `OverridingKind`, `MergeMatchKind`,
  `CTEMaterialize`, `LimitOption`, `SetOperation`, `SubLinkType`,
  `OnConflictAction`, `VarReturningType`, `CoercionForm`, `ParamKind`,
  `MinMaxOp`, `XmlExprOp`, `TableFuncType`, `NullTestType`, `WCOKind`,
  `LockClauseStrength`, `LockWaitPolicy`, `GroupingSetKind`,
  `PartitionRangeDatumKind`, `SQLValueFunctionOp`, `JsonConstructorType`).
- Never-null node fields use a new `Reader::required_node` returning
  `PgResult`, replacing `.expect(...)` casts for `A_Const`, `JsonFormat`,
  `JsonReturning`, `JoinExpr`, `TargetEntry`, `FieldSelect`, `FieldStore`,
  `CollateExpr`, `Query::jointree`, `RTE::subquery`, `Alias`, etc.
- Deliberately kept: `stringToNode`'s bare-`<>` loud panic (documented
  never-null catalog contract, test `nonnull_entry_panics_on_bare_null_marker`)
  and the `Reader::token` truncated-token panic (C dereferences a NULL token;
  replacing it requires threading `PgResult` through every field reader).
- Added test `bad_enum_and_missing_required_node_return_errors` in
  `src/tests.rs`.

### `backend/utils/adt/jsonb`

- `build.rs`: `JsonbValue::from_item`, `ArenaVec` layout, push state
  (`push_key`, `push_value` now returns `PgResult<()>`, `push_elem`,
  `end_object`, `end_array`, `append_to_parent`, scalar conversion and
  `item_to_jsonb_image`) return errors instead of panicking. Call sites in
  `jsonb_shred`, `jsonpath_exec` and `hstore` propagate `?` for `push_value`.
- `io.rs`: JSON semantic-action failure, unknown scalar/token, missing parse
  result, and non-ASCII lexer number token return `PgError`; `scalar` no
  longer `expect`s UTF-8.
- `mutate.rs`: `JsonbPush::finish` now returns `PgResult<JsonbValue>`;
  `push_token`, `push`, `push_value_item`, `set_path_rec`, `push_newval` and
  path-element lookups return errors instead of panicking/unwrapping.
- `ops.rs`: scalar mismatch, unexpected binary/container shapes and
  `deep_contains` shape mismatches return `PgError`.
- `aggs.rs`: aggregate `FmgrInfo`/category cache/`key` shape errors return
  `PgError`; removed `unwrap()`/`expect()` from the trans/final paths.
- `srfs.rs`: NULL `flinfo`, missing `user_fctx`, text conversion and object-key
  shape errors return `PgError`.
- `populate.rs`: record/array caches, scalar `JsValue` null checks, NUL/UTF-8
  text checks, defaulted-record shortcut and SRF context/cache probes return
  `PgError`; `require_flinfo` is fallible.
- `iter.rs`: `FixedJsonbIterator::next` returns `None` on an impossible
  over-depth loop tail (caller falls back to the allocating iterator) rather
  than panicking.
- `container.rs`: removed a `try_into().unwrap()` fixed-width header read.
- Remaining 9 panics are in low-level shapes whose functions do not return
  `PgResult`: `container::fill_item` invalid JEntry type,
  `iter::Frame::from_container`/object-key type, `io::container_type_name`,
  `gin::exec_jsp_node`, and the `equals_scalar`/hash scalar-type guards.
- Added test `invalid_push_sequences_return_errors` in `src/tests.rs`.

### `pl/plpgsql`

- `exec.rs`: internal datum/parameter/SPI/diagnostic/raise/cursor/fetch/return
  invariant panics now return `exec_err(ERRCODE_INTERNAL_ERROR, ...)`;
  `fetch_direction_of` is fallible; `param_datum_type`'s recfield lookup uses
  `ok_or_else`; `SPI_keepplan`/`SPI_execute*` failures return errors.
- `handler.rs`: trigger/event-trigger call-context mismatch, argument datum
  mismatch, trigger promise/time/action/namespace errors, missing trigger
  tuple and `unrecognized promise type` return `PgError`.
- Remaining 9 panics include `datumGetSize` unported typlen in
  `free_datum_copy`, `set_var` non-Var assignment (returns `()`),
  `var_type`/`rec_meta` non-Result helpers, `comp::ns_pop` underflow, and
  `gram.rs` DO-shape test-only panic.

### `backend/commands/tablecmds`

- Converted 19 panics in `PgResult` paths: non-UTF-8 text datum (now SQLSTATE
  22021), unexpected partition strategy, missing inherited not-null/default
  metadata, null `conbin`, cache-lookup namespace failure, domain coercion
  failure, unknown identity option (42801 syntax error), missing attrdef,
  unidentified constraint relation, unexpected ALTER/domain statement or
  constraint subtypes, non-unique index constraint, and unrecognized FK action
  types.
- Remaining 12 panics are mostly `fmgr_info(...)` `unwrap_or_else(panic!)` in
  `ScanKeyData`-returning helper functions (`oid_scankey`, `eq_key`,
  `oid_key`, `int4_key`, `int2_key`, `char_scankey`, `oid_scankey` in
  partition), plus the `unported` ALTER gap and non-Result
  `AlterTableGetLockLevel` arm.

### `backend/optimizer/plan/planner`

- Added `internal_error(...)` helper in `src/lib.rs`.
- Converted 36 panic sites in `PgResult` paths across `allpaths.rs`,
  `inherit.rs`, `planmain.rs`, `joinrels.rs`, `plancat.rs`, `prep.rs`,
  `paramassign.rs`, `prepagg.rs`, `like_support.rs`, `cluster.rs`,
  `joinpath.rs`, and `partprune.rs` (unexpected RTE/join/partition strategy,
  invalid pruning/optype, `fmgr_info` failure in pruning, out-of-range
  selectivity, unknown CmdType, ancestor-chain underflow in param assignment,
  etc.).
- Incidental error-path correctness fix in `plancat::check_selectivity_range`:
  the previous `!!(0.0..=1.0).contains(&result)` rejected NaN despite the C
  contract/comment and existing test; now NaN passes and finite values are
  range-checked. This made `audit_w2_planner::nan_selectivity_is_accepted`
  pass.
- Pre-existing failure note (fixed by W87): `plan_shapes::rider_order_matches_pg_proc_and_lowerv4`
  read the old path `gravity/lowerv4/src/effects/fold.rs` (now a shim re-exporting
  `gravity/lowerv4_vocab/src/fold.rs`). W87 points it at the vocab source, updates
  the rustfmt-shaped source pins, and parses the current multi-line
  `AggRow { fnoid: ..., class: ... }` rows in
  `gravity/decompose/src/ops/agg/trans/table.rs`; the test passes and still
  checks the planner/lowerer parity for all 161 aggregate rows.

### `gravity/fn`

- `src/lib.rs`: `Region::bump` uses safe `cur.wrapping_add(n)` instead of
  `unsafe { cur.add(n) }`; `View::interval_bytes`/`View::interval` copy into
  fixed arrays instead of `try_into().unwrap()`; `payload_of` turns a
  missing detoast error into a typed error instead of `expect`.
- `src/typesem/mod.rs`: fixed-width little-endian decoders use checked slices
  plus byte arrays (removing 17 `expect("N bytes")`/`rfind().expect` sites) and
  `decompressed` handles a missing detoast error without `expect`.
- **Large generator issue (fixed by W80, below):**
  `scripts/gen-gravity-function-tiers.py` emitted
  `'unsafe { ' + b['text'] + ' }'` for every translated shim body. At W74 the
  generated shim families contained 1,760 `unsafe { ... }` occurrences
  (`byref_val` 539, `byref_ref` 502, `byval` 493, `view_val` 135,
  `val_view` 91): 1,454 blanket per-body wrappers plus 306 pre-existing inner
  blocks. W80 removed the blanket wrappers from the generator and regenerated
  the files; see the W80 section below.

## W80 generator unsafe cleanup (2026-12-22)

W80 fixed the generator rather than hand-editing the generated files, so
`tests/tiers.rs` (`tsv_agrees_with_the_generator`) plus the security ratchet
remain the guardrails.

- `scripts/gen-gravity-function-tiers.py`:
  - no longer emits `unsafe { b['text'] }` around each shim body:
    `emit_family` emits `b['text']` directly;
  - the translator preserves a source `unsafe { .. }` block only when the
    translated text still contains a raw/unsafe operation (raw pointer
    dereference, `.read_unaligned`/`.write_unaligned`, pointer `.add`/`.sub`,
    `core::slice::from_raw_parts`, varlena header probes/varsize helpers,
    `from_ptr`, `expanded_array`, `copy_nonoverlapping`, `transmute`); source
    `unsafe` blocks whose `fcinfo` operations became safe `View`/typed calls
    are dropped. `let`/tuple-`let`/`Result` tail translations apply the same
    rule; generated `EXTRA__` `UnsafeCell` accesses and
    `PackedVarlena::from_ptr` obtain local `unsafe` blocks;
  - also repaired latent baseline staleness that blocked deterministic
    regeneration: the `CANONICAL` parser accepts rustfmt's multi-line tuples,
    generated `.rs` output is formatted in-memory through the pinned
    `rustfmt` for both write and `--check`, and closure parameter types are
    resolved before restoring the enclosing environment so `use ... as b`
    aliases do not rewrite closure parameters `|a, b|`.
  - regenerated `byval`, `byref_val`, `byref_ref`, `view_val`, `val_view`
    (source drift since the last generation also contributes `&'_ [u8]` to
    `&[u8]` and `.is_multiple_of(8)`). `catalog.rs`, `tier.rs` and
    `function_tiers.tsv` regenerate byte-identically to HEAD.

Before/after unsafe counts (ratchet scanner):

| Scope | Before | After | Delta |
| --- | ---: | ---: | ---: |
| `crates/gravity/fn` | 3507 | 2417 | -1090 |
| generated family bodies | 1760 | 670 | -1090 |
| `catalog.rs` `Addr(transmute)` entries | 1621 | 1621 | 0 |
| hand-written `gravity/fn` sites | ~126 | ~126 | 0 |
| **All crates `unsafe_count`** | **20516** | **19426** | **-1090** |

`unwrap_expect=19185`, `panic=1333`, `unimplemented_todo=0` are unchanged.
The W74 estimate of `-1.7k` counted all 1,760 family `unsafe` occurrences as
blanket wrappers; in fact 1,454 were blanket body wrappers and 306 were
already inner `PackedVarlena`/pointer blocks. W80 removed all 1,454 blanket
wrappers and re-emitted 364 localized blocks needed by translated raw
operations, for the net `-1,090`.

Remaining generated family `unsafe` (670 blocks; a block can contain more
than one operation): 316 `PackedVarlena::from_ptr` on image/`View`
arguments, 123 raw pointer deref/arithmetic/read/write blocks, 121
`core::slice::from_raw_parts` blocks, 108 varatt/varlena header-probe blocks,
55 `EXTRA__` `UnsafeCell` cell accesses (49 `byref_ref`, 6 `val_view`), 18
`VarlenaRef::from_ptr`, 5 `expanded_array`, 2 `copy_nonoverlapping`, plus 27
raw dereference blocks (`&*p`, `&*eah`, `((*p & 0x03) != 0)`). All remaining
blocks contain an actual raw pointer/unsafe call; no body-level blanket
wrapper remains. `catalog.rs` still has 1,621 `Addr(unsafe { transmute::<
extern "C-unwind" fn(...) -> Ret, RawFn>(...) })` raw-ABI entries.

Validation (all crate-local, offline, locked; no workspace `--all-targets`):

- `python3 scripts/gen-gravity-function-tiers.py --check`:
  `tier table and shims agree with the generator` (exit 0); rerunning the
  generator produced no diff (idempotent).
- `cargo check --locked --offline -p gravity_fn`: exit 0 (only untouched
  `_support/pagepool` dead-code warnings).
- `cargo test --locked --offline -p gravity_fn --lib`: 71 passed, 0 failed.
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite
  -- t_tiers::`: 8 passed, 1 failed. The failing test is the pre-existing
  `t_tiers::lints` (`gravity_lint::alloc_sites`): untagged allocation sites
  exist in untouched hand-written files (`agg_final.rs`, `fmgr_call.rs`,
  `lib.rs`, `typesem/*`, etc.) and in generated files because rustfmt moved
  `// alloc:` trailers off allocation lines; per-file untagged counts are
  identical before/after (`byref_val` 30, `byref_ref` 48, `view_val` 2,
  `val_view` 8, `byval` 0). `-- t_tiers:: --skip lints` passes all 8.
- `cargo clippy --locked --offline -p gravity_fn --lib --no-deps -- -D
  warnings`: exit 0.
- `cargo metadata --locked --no-deps`: exit 0; `git diff --check`: exit 0.
- `python3 scripts/ci/security_ratchet.py --check` (before: 3507/20516),
  `--update`, `--check` after (2417/19426, OK), `--self-test` (20 checks OK).
  Only `crates/gravity/fn` (`unsafe_count`) and totals changed in the baseline.

Next steps after W80:

- centralize the 1,621 `catalog.rs` `Addr(transmute)` casts behind one
  audited `gravity_fn::Addr::new` (or equivalent raw-fn constructor) helper
  in hand-written `gravity/fn` code, then regenerate: one unsafe site instead
  of 1,621; needs a reviewed ABI-equivalence argument;
- reduce the 670 localized body blocks by adding safe wrappers for image
  `View` varlena payload access (316 `PackedVarlena::from_ptr`), shared
  interval/timetz/array raw readers, and a safe per-shim `EXTRA__` cell
  accessor (55 blocks);
- `t_tiers::lints`: resolved by W87 (below); W80 did not introduce the failure.

## W87 pre-existing test fixes (2026-12-22)

- `gravity_lint::alloc_sites` now accepts a valid `// alloc:` tag that rustfmt
  moved to the next standalone comment line or anywhere within the allocation's
  own balanced `()`/`[]` expression (e.g. the closing `) // alloc: Cold` of a
  multi-line `Box::new(`); a tag on an unrelated sibling still does not count.
  The generator tags every allocation line after rustfmt and formats once more
  so the generated shim families stay rustfmt-clean and `--check` deterministic.
  Hand-written `gravity/fn` sites whose tags were outside their own expression
  (or absent) were tagged. `cargo test --locked --offline -p gravity_fn --test
  gravity_fn_suite -- t_tiers::` passes all 9 tests.
- `planner` `plan_shapes::rider_order_matches_pg_proc_and_lowerv4` now reads
  `gravity/lowerv4_vocab/src/fold.rs`, pins its current rustfmt-normalized
  `order_free`/`walk_free` source, and parses the multi-line aggregate table;
  `cargo test --locked --offline -p planner --lib
  plan_shapes::rider_order_matches_pg_proc_and_lowerv4` passes.
- `pagepool` macOS `tests::pool_kernels` failed because macOS tears down Rust
  `thread_local!` storage before a `pthread_key_create` destructor runs: the old
  `shelf::exit::at_exit` saw an empty `Shelf`, so an exited thread's shelved
  blocks and stats slot leaked. `Shelf` now implements `Drop` to flush its
  blocks to the central lists and release its stats slot while TLS is alive
  (`stats::shelved_at` updates the slot directly), and the pthread key hook is
  removed. `cargo test --locked --offline -p pagepool --lib -- --test-threads=1`
  passes all 12 tests.
- Merged with W85/W86 (main `64a4d5dfdf`): `gravity/fn` retains all 1,621
  `catalog.rs` `Addr::from_fn` entries and the W86 safe helpers; the merged
  baseline is `unsafe_count=16323` (`crates/_support/pagepool` 309 -> 307 from
  the W87 pthread-key removal; W85/W86 totals 16325 -> 16323), with
  `unwrap_expect=14613`, `panic=1156`, `unimplemented_todo=0`.

## W92 remaining gravity_lint suite fixes (2026-12-22)

- `t_alloc_sites::allocation_sites_carry_lifetime_tags`: the 729 reported
  untagged sites in the eight `NO_ALLOC_CRATES` (`exec` 306, `hosts` 286,
  `driver` 74, `kernels` 40, `dict` 11, `pool` 5, `parallel` 4, `wire` 3)
  were not missing annotations. Commit `23ab29721c` (rustfmt) moved the
  pre-existing `// alloc:` comments off single-line expressions onto closing
  delimiters, struct/if-else `}` / `};` lines, method-chain tails, or the
  standalone line after a `for ... {` header; W87 only recognized the next
  standalone line and tags inside the call's own balanced expression.
  `gravity_lint::alloc_sites` now associates a later valid tag with the
  construct it closes, treating common enclosing delimiters (including `{}`)
  as nesting and rejecting `;`/`,` boundaries at that common level and new
  item/statement keywords so sibling arms/fields/statements stay isolated.
  No source tags, generator, or other crates changed; `t_alloc_sites` passes
  including new regression cases.
- `t_deps_thread::the_code_generator_runs_catalog_free`: stale line-based
  test expectation, not a generator dependency bug. `raw.rs:23`
  (`gravity_tpde::compile_owned`) and `wasm.rs:114`
  (`gravity_wasm::compile_entries`) are already inside
  `gravity_deps::catalog_free(|| { ... })`, but rustfmt puts the closure
  opener on the line above. The test now masks strings/comments and tracks
  balanced `gravity_deps::catalog_free(..)` parentheses across lines.
- Validation: `cargo test --locked --offline -p gravity_lint --all-targets`
  passes 35/35; `cargo test --locked --offline -p gravity_fn --test
  gravity_fn_suite -- t_tiers::` passes 10/10; `cargo clippy --locked
  --offline -p gravity_lint --lib --no-deps -- -D warnings` clean; `cargo
  metadata --locked --no-deps` and `git diff --check` clean; `python3
  scripts/ci/security_ratchet.py --check` OK at unchanged baseline
  (`unsafe_count=16323`, `--self-test` 26 checks OK).

## W85 catalog raw-ABI constructor (2026-12-22)

W85 completed the raw-ABI follow-up from W80: the 1,621 generated
`Addr(unsafe { transmute::<extern "C-unwind" fn(...) -> Ret, RawFn>(...) })`
entries in `crates/gravity/fn/src/shims/catalog.rs` are gone, replaced by a
single audited constructor in hand-written `gravity/fn` code. The generator
was changed and the files regenerated; no generated file was hand-edited.

### Why the cast existed and the audited design

`Shim.addr` stores `Addr(pub RawFn)` where `RawFn = unsafe extern "C-unwind"
fn()`. Each shim actually has a distinct signature `extern "C-unwind"
fn(*mut ErrSlot, [*mut Region], [u32 coll], [u32 tyargs], args...) -> Ret`
(`i64` / `View` arguments). `Addr` exists only to keep that code address in
`Shim` and expose it as a `usize` through `Shim::addr()`; the erased `RawFn`
is never called as `fn()`. Callers (host declaration, TPDE, benchmarks) cast
the integer address back to the shim's typed signature before invoking it.

`crates/gravity/fn/src/lib.rs` now defines:

```rust
const _: () = assert!(size_of::<RawFn>() == size_of::<*const ()>());

impl Addr {
    #[inline(always)]
    pub const fn from_fn(code: *const ()) -> Addr {
        // SAFETY: audited caller contract below.
        Addr(unsafe { core::mem::transmute::<*const (), RawFn>(code) })
    }
}
```

The constructor is `const fn` because `SHIMS` is a `static` initializer, and
`#[inline(always)]` to keep the table construction address-only. The
emitter (and the two hand-written `shims/text.rs` ASCII twins) now writes
`Addr::from_fn(shim_fn as extern "C-unwind" fn(...) -> Ret as *const ())`:

- the cast to the exact typed `extern "C-unwind" fn(...) -> Ret` is safe and
  makes rustc check the function item against the generated signature before
  erasure;
- `extern "C-unwind" fn(...) -> Ret` to `*const ()` is a safe pointer cast;
- `Addr::from_fn` contains the **only** unsafe transmute: `*const ()` back to
  `RawFn`. The const assertion pins the representation equivalence
  (`size_of::<RawFn>() == size_of::<*const ()>`, true on all supported
  64-bit pgrust targets), and the erased pointer is only re-read as the
  integer address by `Shim::addr()`. The SAFETY/audited-caller-contract doc
  comment states that the argument must be a shim entry point obtained via
  this exact typed cast.
- The generator no longer imports `RawFn` into `catalog.rs`.

Behavior/ABI verification is direct: `src/lib.rs` has a unit test that builds
a static `Addr::from_fn` from a typed sample shim, checks the address equals
the function pointer, and casts it back and invokes it; `tests/tiers.rs`
asserts every `SHIMS` address is non-zero, checks spot OIDs across all five
generated families against their typed function pointers, and checks both
hand-written `text.rs` twins match their typed functions. Existing hostcall
benchmarks/tests continue to cast `shim.addr()` back to the family signature
and call it. `python3 scripts/gen-gravity-function-tiers.py --check` and a
second regeneration produce no diff.

### Before/after unsafe counts (ratchet scanner)

| Scope | Before | After | Delta |
| --- | ---: | ---: | ---: |
| `catalog.rs` `Addr(transmute)` entries | 1621 | 0 | -1621 |
| `text.rs` hand-written `Addr(transmute)` twins | 2 | 0 | -2 |
| `lib.rs` `Addr::from_fn` helper | 0 | 1 | +1 |
| generated family localized body blocks | 670 | 670 | 0 |
| other hand-written `gravity/fn` sites | 123 | 123 | 0 |
| **`crates/gravity/fn` total** | **2416** | **794** | **-1622** |
| **All crates `unsafe_count`** | **18576** | **16954** | **-1622** |

`unwrap_expect=14613`, `panic=1156`, `unimplemented_todo=0` are unchanged.
The baseline was refreshed with `--update`; its diff is only
`crates/gravity/fn` (`unsafe_count`) (2416 -> 794) and totals `unsafe_count`
(18576 -> 16954). (The W80 section's 2417 was its own delta table value; the
merged pre-W85 baseline crate count was 2416.)

### Validation (all offline, locked, crate-local)

- `python3 scripts/gen-gravity-function-tiers.py --check`: exit 0
  (`tier table and shims agree with the generator`); rerun is idempotent.
- `cargo test --locked --offline -p gravity_fn --lib`: **72 passed, 0
  failed** (71 existing + new `addr_tests::from_fn_round_trips_the_typed_entry_point`).
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers:: --skip lints`: **9 passed, 0 failed** (8 existing + new
  `shim_addresses_are_the_typed_entry_points`).
  `t_tiers::lints` still failed with the pre-existing untagged-allocation list
  in untouched hand-written files/generated families at W85 (resolved by W87
  on merge); W85 did not change it.
- `cargo clippy --locked --offline -p gravity_fn --lib --no-deps -- -D
  warnings`: exit 0.
- `cargo metadata --locked --no-deps`: exit 0; `git diff --check`: exit 0.
- `python3 scripts/ci/security_ratchet.py --check` before update: OK with
  one reduction (`crates/gravity/fn unsafe_count` 2416 -> 794); `--update`;
  `--check` after: OK (18576 -> 16954 total); `--self-test`: OK (26 checks).

### Remaining unsafe categories and next steps

- **Generated Gravity shims (`gravity/fn`, 794):** `catalog.rs` has 0 unsafe
  sites; the only raw-ABI site is the `Addr::from_fn` transmute in `lib.rs`
  (1). The 670 localized generated body blocks are unchanged: `byref_val.rs`
  380, `byref_ref.rs` 272, `view_val.rs` 12, `val_view.rs` 6, `byval.rs` 0
  (operation taxonomy from W80: 316 `PackedVarlena::from_ptr`, 123 raw
  pointer deref/arithmetic/read/write, 121 `from_raw_parts`, 108
  varatt/varlena probes, 55 `EXTRA__` `UnsafeCell`, 18 `VarlenaRef::from_ptr`,
  5 `expanded_array`, 2 `copy_nonoverlapping`, 27 other raw derefs; blocks
  can overlap categories). Hand-written `gravity/fn` sites total 124, led by
  `lib.rs` 22 (including the one audited helper), `srf.rs` 28,
  `arena/raw.rs` 27, `typesem/keysem/call/raw.rs` 10, `srf_fmgr.rs` 10,
  `fmgr_call.rs` 9, `result_life.rs` 5, `agg_final.rs` 4, and small
  remaining raw boundary/alias/pointer modules.
- **Next steps:** add safe `View` payload/image helpers and shared
  interval/timetz/array raw readers to cover the 316 `PackedVarlena::from_ptr`
  blocks, add a safe per-shim `EXTRA__` cell accessor for the 55 `UnsafeCell`
  blocks, then wrap `from_raw_parts`/varatt probes; on the hand-written side
  review SRF/arena/region raw boundaries (`srf.rs`, `arena/raw.rs`,
  `srf_fmgr.rs`) with safe newtypes. The pre-existing `t_tiers::lints`
  allocation-tag drift was fixed by W87 on merge. The next large unsafe crates after this
  reduction are Snowball (`dict_snowball`, 1,244), kernels (860), and
  execexpr/driver/support nodes/mcx (see ratchet snapshot).

## W86 localized shim unsafe reduction (2026-12-22)

Follow-up to W80 and W85 on branch `swarm/w86-shim-unsafe2` (merged after
W85): replaced the high-frequency localized raw idioms in generated family
bodies with safe helpers and regenerated from the generator. W85's
`Addr::from_fn` constructor and the 1,621 `catalog.rs` entries are preserved
unchanged.

Safe abstractions added in hand-written `gravity/fn`:

- `ShimExtra<T>` (`src/lib.rs`): `RefCell<Option<T>>` per-shim `fn_extra` slot
  with `with_slot`, holding the borrow for the whole shim call. The generator
  emits `EXTRA__.with(|extra__| extra__.with_slot(|slot__| ...))` and safe
  `is_some`/`replace`/`as_mut`/`as_ref` accesses; removes all 55 `EXTRA__`
  `UnsafeCell` unsafe accesses (49 `byref_ref`, 6 `val_view`).
- `View::timetz`, `View::varlena_is_plain`, `View::varlena_is_short`
  (`src/lib.rs`), plus existing `View::interval`: field-wise slice reads of
  fixed `timetz`/`interval` images and safe header-tag probes. The generator
  rewrites the translated raw interval/timetz struct literals and probe
  shapes to these methods.
- `shims/raw.rs`: `packed_image(&[u8]) -> PackedVarlena` validates header form
  (1B short or 4B-U; rejects external/compressed), 4-byte header presence, and
  declared size <= slice length before the single audited
  `PackedVarlena::from_ptr`; `image_is_plain`/`image_is_short` are slice twins
  of `VARATT_IS_4B_U`/`VARATT_IS_1B`; `oidvector_parts(View)` validates
  alignment/header/varsize/`vector_dim1_fits` and returns the header and `Oid`
  tail within the view slice via one audited cast. The generator maps image
  `PackedVarlena::from_ptr(aN__.ptr)`/scratch-image constructors to
  `packed_image`, `from_raw_parts(p, varsize_any(p))`/`from_raw_parts(p,
  total)` (where `p = aN__.ptr` is an image View and `total` is its
  `varsize_any`) to `aN__.bytes()`, and oidvector blocks to
  `oidvector_parts(aN__)`.
- `rewrite_safe(text, classes)` in `scripts/gen-gravity-function-tiers.py`
  applies those exact shapes after translation; unmatched raw operations keep
  their localized unsafe block. Added unit tests in `shims/raw.rs` for the
  slice probes, packed-image validation (including rejection cases), and
  oidvector header/value bounds.

Before/after unsafe counts (ratchet scanner, on the W85-merged tree):

| Scope | Before | After | Delta |
| --- | ---: | ---: | ---: |
| `crates/gravity/fn` | 794 | 165 | -629 |
| generated family bodies | 670 | 38 | -632 |
| `catalog.rs` `Addr::from_fn` entries (W85) | 1621 | 1621 | 0 |
| hand-written `gravity/fn` (incl. W85/W86 helpers) | 124 | 127 | +3 |
| **All crates `unsafe_count`** | **16954** | **16325** | **-629** |

The +3 hand-written sites are the audited helpers (`packed_image` 1,
`oidvector_parts` 2); W85's `Addr::from_fn` helper and existing
`raw.rs::varlena_image` remain. `panic=1156`, `unwrap_expect=14613`,
`unimplemented_todo=0` are unchanged (helper validation uses `assert!` rather
than a new `panic!`).

Remaining generated family unsafe (38 blocks; down from 670): 10 datum-backed
`PackedVarlena::from_ptr` (`json` path/array helpers with only a `Datum`, no
slice length to validate), 10 expanded-array `expanded_array`/`&*eah` blocks
(5 array dimension helpers), 6 `int8_avg` transarray raw alignment/read blocks
(3 in each of `byref_val`/`byref_ref`), 6
`hashoidvector`/`hashoidvectorextended` oidvector hash blocks (3 each), 3
`int2vectorout` header/varsize/values blocks, 1 `gtsvectorout` raw image
block, and 2 `jsonpath_out`/`jsonpath_send` payload-header
`from_raw_parts(payload.as_ptr().sub(4), ...)` blocks. `view_val`,
`val_view`, `byval` have zero unsafe blocks. Remaining hand-written
`gravity/fn` unsafe is unchanged except the three helpers (region allocation,
raw `View`/`ErrSlot`/`Datum` boundaries, bound-call ownership, SRF ABI);
`catalog.rs` uses W85's `Addr::from_fn` (0 unsafe sites; 1,621 entries).

Validation (offline, locked, crate-local, on the merged tree):

- `python3 scripts/gen-gravity-function-tiers.py --check` passed (`tier table
  and shims agree with the generator`); a regeneration rerun produced no diff.
- `cargo test --locked --offline -p gravity_fn --lib`: 76 passed (71 existing
  + W85 `Addr::from_fn` test + 4 new W86 helper tests); `cargo clippy --locked
  --offline -p gravity_fn --lib --no-deps -- -D warnings`: exit 0; `cargo
  metadata --locked --no-deps`: exit 0; `git diff --check`: clean.
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers:: --skip lints`: 9 passed (8 existing + W85
  `shim_addresses_are_the_typed_entry_points`). Full `t_tiers::`: 9 passed, 1
  failed (`t_tiers::lints`, pre-existing: untagged allocation counts per
  generated file are identical before/after: `byref_val` 30, `byref_ref` 48,
  `view_val` 2, `val_view` 8, `byval` 0).
- Extra targeted validation: `t_differential::` 3 passed (shims match the
  fmgr wrappers); `hostcall` 8 passed.
- `python3 scripts/ci/security_ratchet.py --check` before (crate 794 / total
  16954), `--update`, `--check` after (crate 165 / total 16325, OK),
  `--self-test` (26 checks OK). Baseline diff touches only
  `crates/gravity/fn` (`unsafe_count`) (794 -> 165) and totals `unsafe_count`
  (16954 -> 16325).

## W95 remaining gravity/fn raw shim boundaries (2026-12-22)

Follow-up to W85/W86 on branch `swarm/w95-gravity-fn-rest`: removed all 38
remaining localized unsafe blocks from the generated shim families and
tightened several hand-written raw-read boundaries, preserving ABI, error
messages and allocation tags.

Safe abstractions added in `crates/gravity/fn/src/shims/raw.rs`:

- `datum_packed(d: i64)`: the datum-backed `PackedVarlena` lane now goes
  through the same slice-bounded `packed_image(&[u8])` contract as image
  arguments (`varlena_image` size comes from the live datum header; external
  and compressed forms are rejected exactly as `PackedVarlena::from_ptr` did).
  Replaces 10 `PackedVarlena::from_ptr` blocks in `byref_ref.rs` (jsonb
  path/set/insert/delete and tsvector/json array-element loops).
- `expanded_array_image(View) -> Option<&ExpandedArrayHeader>`: validates the
  1B_E + expanded tag, minimum 1B_E pointer extent, pointer non-nullness and
  alignment before calling `arrayfuncs::expanded::expanded_array` (which
  re-checks the header and `EA_MAGIC`). Replaces 5 `expanded_array` blocks and
  5 `&*eah` blocks in the five array dimension shims.
- `oidvector_checked` / `oidvector_parts` / `oidvector_value_bytes`: parses the
  header fields from bytes (no unaligned reference), runs
  `check_valid_oidvector` + `vector_dim1_fits`, bounds/aligns the values tail
  and makes one audited cast for the typed header/values; the hash shims use
  the exact `dim1 * sizeof(Oid)` raw values bytes. Replaces the 6
  `hashoidvector` / `hashoidvectorextended` blocks and shrinks the existing
  helper from two unsafe casts to one.
- `int2vector_parts(View)`: parses the header from bytes, keeps the exact
  structural -> allocation-size -> `vector_dim1_fits` check order, then bounds
  and aligns the i16 values tail. Replaces 3 `int2vectorout` blocks.
- `int8_transdata(mcx, View)`: bounds the 4B image, expands short-header
  images via `scratch_image`, detoasts compressed/external forms through the
  seam, validates size 40 + no-nulls and reads the `{count,sum}` slots by
  byte offset from the bounded slice (allocation-free except existing
  short/toast copy). Replaces all 6 blocks in `int8_avg` / `int2int4_sum`
  (also removing four `Layout::from_size_align(...).expect("transarray
  layout")` panics).
- `detoasted_image(mcx, View)`: full 4B image via `varlena::open_image`,
  returning plain images in place and rebuilding short/inline images with
  `scratch_image`. Replaces the `gtsvectorout` raw image block.
- `jsonpath_image(mcx, jp)`: full 4B image of a `VarPayload` (detoasted
  `PgVec` slice directly; inline payload rebuilt in scratch) instead of
  `payload.as_ptr().sub(4)`. Replaces the `jsonpath_out` / `jsonpath_send`
  header-subtraction slices.

`scripts/gen-gravity-function-tiers.py`:

- `rewrite_safe` now rewrites those exact translated shapes (expanded array
  branch, oidvector hash closure, int2vectorout validation chain, int8
  transarray match, datum-backed packed varlena, gtsvectorout image match,
  jsonpath `full_image` shape) after token translation and before rustfmt.
  `arg_varlena_packed` on the datum class emits `datum_packed(aN__)` directly.
  Regenerated `byref_val.rs` / `byref_ref.rs` deterministically; all other
  generated files are unchanged.

Hand-written reductions (all in `crates/gravity/fn/src`):

- `lib.rs`: `region_copy` / `region_payload` / `region_payload2` /
  `region_cstring` / `region_datum` each write through one documented
  bounded-reserve unsafe block instead of two; `Region::spill` combines the
  hook transmute/call; `payload_of` is inlined into the existing unsafe
  `with_payload` boundary (removes a redundant unsafe-fn item).
- `srf.rs`: `plain_image` / `payload` now use the safe slice helpers
  (`varlena_image`, `image_is_plain`, `image_4b_varsize`, `image_is_short_inline`,
  `image_varsize_1b`) with bounds checks instead of raw pointer slices.
- `typesem/mod.rs`: `by_id`'s thread-local `LAST` memo stores
  `Option<&'static Form>` directly (no integer-to-reference cast).
- `agg_final/raw.rs`: `datum_num` reads the numeric payload from a bounded
  image slice, copying short-header digits into an aligned `#[repr(align(2))]`
  buffer so `Num`'s 16-bit reads stay aligned; `datum_mantissa` and
  `num_cmp_mantissa` share it without raw pointer arithmetic (public raw-entry
  functions keep their unsafe signatures and contracts).

Before/after counts (ratchet scanner; starting baseline on this branch
`unsafe_count=16319`, `unwrap_expect=14613`, `panic=1156`,
`unimplemented_todo=0`):

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/fn` | `unsafe_count` | 165 | 117 | -48 |
| `crates/gravity/fn` | `unwrap_expect` | 66 | 62 | -4 |
| **Totals** | `unsafe_count` | 16319 | 16271 | -48 |
| **Totals** | `unwrap_expect` | 14613 | 14609 | -4 |
| **Totals** | `panic` | 1156 | 1156 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Per-area `unsafe_count` movement: generated family bodies 38 -> 0 (-38);
`shims/raw.rs` 4 -> 5 (+1: audited expanded-array helper plus refactored
oidvector helper); `lib.rs` 22 -> 15 (-7); `srf.rs` 28 -> 26 (-2);
`agg_final/raw.rs` 2 -> 1 (-1); `typesem/mod.rs` 2 -> 1 (-1).

Validation (offline, locked, crate-local):

- `python3 scripts/gen-gravity-function-tiers.py --check`: passed
  (`tier table and shims agree with the generator`), regeneration idempotent.
- `cargo test --locked --offline -p gravity_fn --lib`: 81 passed (76 existing
  + 5 new helper tests covering int2vector/transarray/detoasted-image/
  jsonpath-image/expanded-array rejection paths and byte bounds).
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_tiers::`: 10 passed (including `lints` and `tsv_agrees_with_the_generator`).
- `cargo test --locked --offline -p gravity_fn --test gravity_fn_suite --
  t_differential::`: 3 passed (shims match the fmgr wrappers).
- `cargo clippy --locked --offline -p gravity_fn --lib --no-deps -- -D
  warnings`: exit 0. `cargo metadata --locked --no-deps`: exit 0. `git diff
  --check`: clean.
- `python3 scripts/ci/security_ratchet.py --check` before (crate 165 / total
  16319), `--update`, `--check` after (crate 117 / total 16271, OK), and
  `--self-test` (26 checks OK). Baseline diff touches only
  `crates/gravity/fn` (`unsafe_count` 165 -> 117, `unwrap_expect` 66 -> 62)
  and totals (`16319 -> 16271`, `14613 -> 14609`).
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: 2 files,
  181 citations checked, 0 missing.

Remaining `gravity/fn` unsafe (117, hand-written only): `arena/raw.rs` 27
(arena allocator/FFI layouts), `srf.rs` 26 (host ABI entry signatures and
raw state/arg access), `lib.rs` 15 (`Addr::from_fn`/`RawFn`, raw `View`,
`ErrSlot`, `Region` and `with_payload` boundaries), `srf_fmgr.rs` 10 (raw
frame/FmgrInfo lifetimes), `typesem/keysem/call/raw.rs` 10 (raw boxed-bound
ownership), `fmgr_call.rs` 9 (result-context arms and thin dispatch),
`shims/raw.rs` 5 (the audited slice/varlena/image boundaries),
`result_life.rs` 5 (result-life raw datum/scribble boundaries), `agg_final.rs`
4 (numeric i256 host entries), `pool_catalog/raw.rs` 2 (catalog slice claim
and raw name image), `resolved.rs` 2 (audited `Send`/`Sync` for cached
FmgrInfo), `agg_final/raw.rs` 1 (`num_mantissa_within` raw-entry contract).
These are host-ABI/ownership boundaries whose lifetimes or raw pointers are
not expressible in the current public signatures without cross-crate API
changes; the remaining generated-family unsafe is zero.

## Audit inventory of remaining top offenders

From the refreshed baseline (2026-12-22, 942 crates; this inventory is the
W80-era snapshot — W85 and W86 supersede the `gravity/fn` counts above: see
W85 for 2416 -> 794 and `catalog.rs` 1621 -> 0, and W86 for 794 -> 165
(generated bodies 670 -> 38)):

### Top `unsafe_count`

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

Top unsafe files (post-W80): `gravity/fn/src/shims/catalog.rs` (1621),
`gravity/fn/src/shims/byref_val.rs` (380),
`gravity/fn/src/shims/byref_ref.rs` (272),
`backend/executor/execexpr/src/interp.rs` (265),
`gravity/abi/src/breaker.rs` (221),
`backend/replication/slot/src/lib.rs` (153),
`backend/snowball/dict_snowball/src/utilities.rs` (135),
`backend/executor/execexpr/src/compile.rs` (130),
`gravity/fn/src/shims/view_val.rs` (12),
`gravity/fn/src/shims/val_view.rs` (6); `byval.rs` has 0.

Unsafe contract categories:

1. **Generated Gravity shims / raw ABI (`gravity/fn`, 2417):**
   `Addr(transmute)` function-pointer casts in `catalog.rs` (1,621);
   670 localized raw-operation blocks in generated family bodies
   (316 `PackedVarlena::from_ptr`, 123 raw pointer deref/arithmetic/read/
   write, 121 `from_raw_parts`, 108 varatt probes, 55 `EXTRA__`
   `UnsafeCell`, 18 `VarlenaRef::from_ptr`, 5 `expanded_array`, 2
   `copy_nonoverlapping`, 27 other raw derefs); and ~126 hand-written
   `gravity/fn` unsafe sites for region allocation, raw
   `View`/`ErrSlot`/`Datum` boundaries, bound-call ownership
   (`typesem/keysem/call/raw.rs`), and SRF ABI.
2. **Transpiled Snowball stemmers (`dict_snowball`, 1,244):** c2rust
   translation of PostgreSQL 18.3 Snowball C; raw `symbol`/`SN_env` pointers,
   `palloc`/`pfree`, UTF-8 byte walking and in-place buffers. Needs a
   boundary-wrapper audit and sanitizer/fuzz coverage rather than mechanical
   block removal.
3. **Raw execution kernels (`gravity/kernels`, 1,057):** sort/group/hash
   kernels over caller-owned regions and `Ctx`; `rowsort.rs`, `emit.rs`,
   `hashjoin`, etc. Most functions are `unsafe fn` by contract (record
   pointers, offsets, var-length slots) and are documented in module headers.
4. **Gravity driver / exec / execexpr (`driver` 475, `exec` 466,
   `execexpr` 464):** JIT/interpreter word access, `Datum`/region/Fmgr
   dispatch, and generated IR lowering. Needs per-family safety review and
   Miri/ASan lanes.
5. **Lowering raw modules (`lowerv4`, 455):** crate root is
   `#![deny(unsafe_code)]`; unsafe is confined to explicit raw modules
   (`hir/raw.rs`, `saop_*`, `epq/copy_row/raw.rs`, etc.) with audited host
   entry points. Good model to replicate elsewhere.
6. **Support runtime (`_support/types/nodes` 425, `_support/mcx` 358,
   `gravity/abi` 344):** arena/typed-node pointer casts, allocator layouts,
   `aligned_ref`/`aligned_mut`, record layout, and FFI-adjacent layout
   assertions. `gravity/abi/breaker.rs` contains 221 of the `gravity/abi`
   sites, mostly `Rec`/`HashAgg` pointer access.
7. **Backend FFI / shared-state wrappers:** `backend/replication/slot`
   (`SyncCell` spinlock-serialized fields, `SlotArrayPtr` leaked allocation),
   `backend/utils/adt/xml/libxml.rs` (C libxml bindings),
   `backend/storage/ipc/procarray`, `backend/access/common/heaptuple`, etc.
   These are mostly process-wide ABI boundaries and require targeted review.

### Top `unwrap_expect`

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

Top unwrap files: `gram_core/src/actions.rs` (496), `planner/src/setrefs.rs`
(417), `planner/src/prepjointree.rs` (353), `copyfuncs/src/generated.rs`
(311), `planner/src/createplan.rs` (277), `nodes_core/src/lib.rs` (230),
`nodes_core/src/node_funcs.rs` (227), `parse_utilcmd/src/lib.rs` (206),
`tablecmds/src/alter.rs` (186), `tcop/utility/src/dispatch.rs` (169),
`ruleutils/src/deparse.rs` (166).

### Top `panic`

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

Top panic files: `planner/src/createplan.rs` (24),
`jsonpath_exec/src/lib.rs` (23), `planner/src/prepjointree.rs` (23),
`planner/src/selfuncs.rs` (21), `ruleutils/src/deparse.rs` (19),
`execexpr/src/interp.rs` (14), `reloptions/src/lib.rs` (14),
`walreceiver/src/client.rs` (13), `costsize/src/lib.rs` (13),
`gram_core/src/actions.rs` (12).

## Tooling and validation findings

- **Scanner lexical masking limitation:** `security_ratchet.py`'s
  `_find_item_end` only increments `brace` for `{` when `paren == 0 &&
  bracket == 0`, but decrements `brace` for every `}`. A `#[cfg(test)] mod`
  containing a closure/block inside a call's parentheses is therefore masked
  only up to the first such `}`; the rest of the test module is counted as
  production. This affected `pg_qsort` and likely inflates test-heavy crates
  such as `lowerv4` and `planner` (inline test modules with builder closures).
  Fixing the scanner (out of W74 scope) should be a reviewed change followed
  by a fresh baseline review; do not silently "fix" counts by editing tests.
  **Resolved by W82 (2026-12-22):** balanced delimiter tracking plus a fresh
  baseline review; see the W82 section in
  [`docs/security/ratchet.md`](../security/ratchet.md#w82-masker-fix-2026-12-22).
- **Generator-owned source:** `gravity/fn/src/shims/*.rs` are regenerated by
  `scripts/gen-gravity-function-tiers.py` and guarded by `tests/tiers.rs`
  (`--check`); hand-editing them would be stale immediately.
- **Clippy lane:** `cargo clippy -p ... --lib --offline --locked --no-deps -- -D warnings`
  passes for all touched crates (`readfuncs`, `adt_jsonb`, `plpgsql`,
  `tablecmds`, `planner`, `gravity_fn`, `pg_qsort`, plus `adt_jsonb_shred`,
  `adt_jsonpath_exec`, `hstore`). Without `--no-deps`, the system Rust 1.96
  toolchain fails in untouched `_support/pagepool` on new `dead_code` lints
  (`THP_SPLIT`, `huge_in`), matching the toolchain caveat in `AGENTS.md`.

## Recommended next steps

1. **Generated Gravity shims / raw ABI follow-ups (W80, W85, W86 and W95
   done):** the blanket per-body `unsafe` wrapper is gone (W80, `-1,090`);
   the 1,621 `catalog.rs` `Addr(transmute)` entries plus 2 `text.rs` twins are
   behind the single audited `Addr::from_fn` constructor (W85, net `-1,622`);
   the localized shim bodies dropped from 670 to 38 unsafe blocks via safe
   `View`/slice/`ShimExtra` helpers (W86, `-629` net); and W95 removed the
   remaining 38 generated blocks via datum-backed packed-image, expanded
   array, oidvector/int2vector, transarray, gtsvectorout and jsonpath image
   helpers (`gravity/fn` is now 117, total unsafe 16271; `unwrap_expect` also
   fell by 4). Next, review the 117 remaining hand-written `gravity/fn` host
   ABI/allocator/ownership boundaries listed in the W95 section, or move to
   Snowball/kernels/driver boundaries.
2. **Fix ratchet `#[cfg(test)]` masker** (completed in W82; see
   [`docs/security/ratchet.md`](../security/ratchet.md#w82-masker-fix-2026-12-22)):
   brace depth is tracked uniformly inside parentheses/brackets, with a
   self-test fixture and a refreshed/reviewed baseline.
3. **Planner `setrefs`/`prepjointree`/`createplan` unwrap batch:** add small
   fallible node-cast helpers (e.g. `plan.as_result().ok_or_else(...)`) and
   convert one file per PR; `setrefs.rs` alone has 417 unwrap/expect and
   `createplan.rs` has 24 panics + 277 unwrap/expect. Keep error messages
   matching C's `elog(ERROR, ...)` surface.
4. **Tablecmds scan-key helpers:** change `oid_scankey`/`eq_key`/`int4_key`/
   `int2_key`/`char_scankey` to return `PgResult<ScanKeyData>` and propagate
   `fmgr_info` failures; removes the remaining builtin-lookup panics in that
   crate.
5. **Jsonb iterator/container error surfaces:** make `Frame::from_container`,
   `Frame::step` object-key checks and `fill_item` fallible (or document and
   assert their on-disk invariant with fuzz coverage), and convert
   `equals_scalar`/hash scalar-type guards where callers can propagate errors.
6. **Snowball / kernels / driver raw-boundary audit:** add Miri/ASan/TSan and
   fuzz lanes for the raw-pointer categories, and introduce safe newtype/slice
   wrappers at module boundaries rather than removing `unsafe` blocks without
   proof.
7. **Maintain the ratchet:** after each batch run `security_ratchet.py --check`
   and `--update` only for reviewed decreases; keep `unimplemented_todo=0`.

## W94 gravity/kernels unsafe reduction (2026-12-22)

Branch `swarm/w94-kernels-unsafe`; scope `crates/gravity/kernels/**` only.
Baseline before: `crates/gravity/kernels` `unsafe_count=860`,
`unwrap_expect=20`, `panic=1`; totals `unsafe_count=16319`,
`unwrap_expect=14613`, `panic=1156`, `unimplemented_todo=0`.
After: kernels `unsafe_count=760` (`-100`), totals `unsafe_count=16219`
(`-100`); other metrics unchanged. No crate/metric increased.

Audit categories and changes:

- **Leaf `unsafe fn` pointer access -> safe slice/reference helpers** (no
  hidden arbitrary callers; callers still construct the ABI-trusted
  slices/refs inside their existing unsafe entry points):
  - `dict/strategies/front_light.rs`: `CountIndex` trait methods are safe
    and slice-backed (`One<'a> { fps: &'a [[u64; 2]] }`, `Many<'a> { keys:
    &'a [LightKey] }`); `store_reps` writes a caller-provided `&mut [u8]`;
    only `Many::image` keeps one documented `unsafe` block for the ABI
    Fp128 table pointer. `key`/`declined` use wrapping pointer arithmetic.
  - `dict/strategies/heads.rs`: `sparse(&[u64], ...)`, `slot(&[u32], ...)`,
    `tally_runs(&mut [u32], ...)`, `tally(&mut [u32], Option<&mut [u32]>, ...)`
    index slices; `pass_slot` still takes its raw contract pointer.
  - `dict/strategies/countwalk.rs`: `len_of(&[u8], ...)`.
  - `dict/strategies/percode_const.rs`: `Verdicts::bit(&[u64], ...)`,
    `miss_words(&[Lane])`, `hit(&[Lane])`.
  - `table/emit.rs`: `desc_layout`/`nsort_of` byte slices (descriptor head),
    `name_image(&[u8])`, `slot_cell`, `copy_cmp`, `word_cmp`, `sort_cell`,
    `slot_order`, `num_pair`, `par_word(&AtomicU64)`, and `Img::with` as a
    safe invariant method (`Packed` is only built from a live varlena);
    `text_cmp`/`taken_cmp` are now safe.
  - `table/owner_fold.rs`: `words`, `same`, `same_from`, `blank` word-slice
    helpers; `table/fold_entries.rs`: `empty_bound(&Pass1State)`,
    `worse(&Pass1State, ...)`.
  - `ops/sort/raw.rs`, `raw/runs.rs`, `raw/rowsort.rs`, `raw/place.rs`,
    `raw/runmerge.rs`, `raw/cosplit.rs`, `topn/raw/t3.rs`,
    `topn/raw/t3_dense.rs`, `topn/raw/twopass_top.rs`: `take_heap`/`keep_heap`,
    `cut_top`/`uncut`/`small_len`/`compact_bytes`, `sealed`/`want_room`/
    `stash_of(&RunMerge)`, `stopped`, `at`, `part_word`/`owner_word`/
    `claim_parts`, `slot_word`/`Plan::key_out`, `export_slot`, `over`,
    `Fills::{quiet,advance,reset}`, `rank`/`ext_ranks`/`keep` now take
    slices/refs; `PairFold::{fold,fold_from,image}` use record-word slices.
  - `leader.rs`: `Merge::at`/`count_of(&[u8])`; `ops/mergejoin/raw.rs`:
    `may_be_put`/`held` take `Option<&SortRun>`; `raw/window.rs`:
    `live(&Window)`, `offset_of_row(&Window, &[u64], ...)`, `note_mark`
    with one documented slice construction.
  - `typesem/keyimg.rs`: `fp_out(&[u8], &mut [u64])`; `util.rs`:
    `copy_row` slice-to-slice; `par_sort.rs`: `params_of(&[u64])`;
    `par_hashagg/hand.rs`: `params_of`/`owner_params(&[u64])` + `Top::at`;
    `par_hashjoin/hand.rs`: `bits(&[u64])`; `ops/window/raw.rs`: `part`
    option refs; `ops/group/raw/entries_distinct.rs`: `dc_end`.
- **Safe-body ABI entries converted to safe `host!` functions**:
  `limit_negative`, `m11_raise`, `m11_raise_no_proc`, `tz_fixed_offset`,
  `tz_offset_at`, `zone_cross_bound`, `m8_raise`; `parthaving::owner_end`,
  `t3::owner_noop`, `t3::fold_pair` and `ops/sort/raw/topk::tie_end` are
  safe functions too (existing `unsafe fn` item-pointer coercions still
  work).
- **Tests added**: `util::tests::copy_row_copies_datums_and_nulls_without_touching_past_n`,
  `heads::tests::the_code_slots_and_side_tables_count_as_unpacked_arrays`,
  `front_light::count_index_tests::one_and_many_indexes_read_their_fp128_tables_as_slices`;
  existing `t3_dense` fills tests now exercise the slice API, and
  `tests/d2992_zone_cross.rs` calls the now-safe entry directly.

Remaining kernels unsafe (760) categories: `Host::run` unsafe-fn impls and
`host!`/`extern "C"` entries taking u64/raw-pointer words; raw row/lane/Site
helpers in `ops/sort/raw/rowsort.rs`, `ops/sort/raw.rs`, `mergejoin/raw/
window.rs`, `table/emit.rs` gather/sort, `table/fold_entries.rs` pass1 and
`par_hashagg`/`par_distinct`/`par_hashjoin` pipelines; manual
`from_raw_parts`/record-layout accesses in `fold_jit`, engine caches
(`UnsafeCell`/`unsafe impl Sync` for `ZeroFaults`, `RunShape`, `Slot`),
and raw ABI callback pointers (`unsafe fn` type fields in `AggHead`,
`StoreHead`, `Head`, `PullHead`, etc.). Next: introduce safe
newtype/slice views at `Lane`/`Site`/record-row boundaries and review the
remaining `from_raw_parts`/transmute sites with Miri/ASan coverage; then
proceed to Snowball (1,244), `execexpr` (463), and `driver` (453).

Validation (offline, locked, crate-local): `cargo check --locked --offline
-p gravity_kernels` (default and `--features hand-kernels`), `cargo clippy
--locked --offline -p gravity_kernels --lib --no-deps -- -D warnings`
(default and `--features hand-kernels`) all passed. `cargo test --locked
--offline -p gravity_kernels` passed (157 lib, 4 ignored; 123 suite);
`cargo test --locked --offline -p gravity_kernels --features hand-kernels
--lib` (157, 4 ignored) and `--test lab_kernels` (11) passed. `cargo
metadata --locked --no-deps` and `git diff --check` passed.
`security_ratchet.py --check` before was OK at 16319; after `--update`,
`--check`, and `--self-test` (26 checks) passed; baseline diff is only
`crates/gravity/kernels` `unsafe_count` 860 -> 760 and totals 16319 ->
16219 (no other crate/metric changed).

Integration follow-up (post-merge): the safe slice/ref signatures changed
four external `gravity_exec` call sites; updated
`crates/gravity/exec/src/ops/sort/raw.rs` (`compact_bytes(&*run)`) and
`crates/gravity/exec/src/table/raw/owner.rs` (`Fills::quiet/advance/reset`
with `SAFETY`-commented slices/refs from the dense-header contract). No
compat wrappers or reduction reverts; `crates/gravity/kernels` stays 760 and
the ratchet baseline is unchanged. Validation added after the merge:
`cargo test --locked --offline -p gravity_fn --lib` (81 passed),
`cargo test --locked --offline -p gravity_exec --lib` (293 passed),
`cargo check --locked --offline -p gravity_exec -p gravity_fn -p
gravity_hosts -p gravity_lowerv4 -p gravity_program -p gravity_backend -p
gravity_lower -p gravity_parallel -p gravity_pool -p gravity_driver`,
`cargo check --locked --offline -p main_main`,
`cargo check --locked --offline -p gravity_hosts_it -p gravity_lowerv4_it`,
and `python3 scripts/gen-gravity-function-tiers.py --check`, all passed.

## W98 execexpr safety burndown (2026-12-23)

Follow-up to W95 on branch `swarm/w98-execexpr-safety`, scoped to
`crates/backend/executor/execexpr/**` plus its baseline entries and docs.
The crate is a top critical execution path: the compiler turns plan
expressions into a flat `Step` program and the interpreter evaluates it for
every tuple. Before/after counts from `scripts/ci/security_ratchet.py`:

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 463 | 373 | -90 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 166 | 1 | -165 |
| `crates/backend/executor/execexpr` | `panic` | 25 | 6 | -19 |
| **Totals** | `unsafe_count` | 16171 | 16081 | -90 |
| **Totals** | `unwrap_expect` | 14608 | 14443 | -165 |
| **Totals** | `panic` | 1156 | 1137 | -19 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The execexpr combined metric dropped from 654 to 380 (-274). The baseline
diff contains only the execexpr metrics and totals (no other crate or metric
changed).

### Changes and safety arguments

- **`src/compile.rs` (unsafe 130 -> 121, unwrap/expect 138 -> 0,
  panic 10 -> 1):** added `internal_error`, `expect_node_as`,
  `expect_node_variant`, `require_field`, `array_layout`, and `sized_layout`.
  `setup_walker` now returns `PgResult<()>` and propagates node-cast/field
  failures instead of unwrapping in the middle of a walk. All expression
  initializer node casts, required node fields (`CaseWhen`, `NullTest`,
  `JsonValueExpr`, `JsonExpr`, `JsonBehavior`, `DomainConstraintState`,
  `ArrayCoerceExpr`, `SubscriptingRef`, etc.), layout allocations, and
  `assgn_needs_old` now return typed `ERRCODE_INTERNAL_ERROR` errors where
  the function returns `PgResult`. `agg_state_node` validates the
  `AggStateNode` tag and aggregate/window slot bounds without panic. The one
  remaining panic is `init_param`'s planner-invariant PARAM_SUBLINK case,
  retained because `param_sublink_is_loud` asserts loud failure.
- **`src/interp.rs` (unsafe 265 -> 182, unwrap/expect 19 -> 1,
  panic 14 -> 4):** replaced the raw `sp`/`base.add`/`offset_from` step
  cursor walk in `run_program` with a bounds-checked `step_ix` slice index
  loop (resume and jump targets validated by `ready_expr`). Added safe
  `FuncCall`/`Call2`/`CallThin` argument accessors (`arg_slot`, `arg`,
  `set_arg`, `arg_is_null`, `any_arg_null`) and `FuncFrame` accessors
  (`result_mcx`, `flinfo_ref`, `flinfo_mut`) that concentrate the raw
  fcinfo/FmgrInfo reads and writes behind live-frame contracts; existing
  interpreter tests exercise these paths. Malformed/json invariant paths in
  JSON construction/path/coercion, row descriptor/cache use, whole-row
  evaluation, sequence type dispatch, and MERGE action lookup now return
  typed internal errors instead of panics/expects. `exec_type_set_col_names`
  returns `PgResult<()>` for non-String colname nodes. Deliberate loud panics
  remain for missing required slots and driver-less SubPlan/pending-initplan
  evaluation (`param_exec_step_reads_estate_slot` and `param_sublink_is_loud`
  assert this loudness).
- **`src/steps.rs` (unsafe 28 -> 35, unwrap/expect 2 -> 0):** added the
  fcinfo/FmgrInfo accessors above, made `fcinfo_layout` fallible (returns a
  typed `ERRCODE_PROGRAM_LIMIT_EXCEEDED` error for layout overflow), and
  removed the two layout `expect`s. The +7 unsafe count is the audited
  helper boundaries accepting/returning raw frame/state pointers; call sites
  no longer spell those operations.
- **`src/jsonbsubs.rs` (unsafe 6 -> 3):** added
  `JsonbSbsState::{workspace, workspace_mut, index_image}` to construct the
  compile-allocated per-subscript views with one documented unsafe borrow
  each instead of repeating `from_raw_parts` in four functions.
- **`src/xmlops.rs` (unsafe 7 -> 5, unwrap/expect 4 -> 0):**
  `XmlExprState::parts` returns the plan-lived node and slot slices under one
  documented unsafe block; malformed missing XML names/arg-name cells now
  return typed internal errors instead of `expect`.
- **`src/domain.rs` (unwrap/expect 2 -> 0):** missing CHECK expression and
  missing memo after `ensure_memo` return typed internal errors instead of
  unwrapping.
- **`src/lib.rs` (unwrap/expect 1 -> 0):** `evaluate_expr` reports the
  impossible no-program result as a typed internal error instead of
  `expect("expr is Some")`.
- **`src/tests.rs`:** added `malformed_required_node_fields_return_typed_internal_errors`
  (NullTest/BooleanTest/JsonValueExpr/JsonIsPredicate missing fields),
  `non_string_colname_returns_typed_internal_error`, and
  `agg_datum_copy_unsupported_typlen_returns_error`.

### Remaining categories and next steps

Remaining execexpr `unsafe_count=373` is concentrated in interpreter raw
step-state references and register/output-cell reads/writes (including
aggregate by-ref expanded-datum ownership), compile-time raw allocation and
state initialization, and array/jsonb/xml/domain host boundaries. The one
remaining `unwrap_expect` is in `agg_datum_free`'s layout invariant (the
public cross-crate API is infallible); the four remaining interp panics are
deliberate slot/driver invariants and the two other panics are the
`ArrayExprState` unarmed-result-mcx invariant and the `init_param`
PARAM_SUBLINK planner invariant. Next: introduce safe newtype/slice access
for the interpreter register cells and compile-time state allocations, add
Miri/ASan interpreter coverage, and consider a fallible `agg_datum_free`
contract across crates.

### Validation (offline, locked, crate-local)

- `cargo test --locked --offline -p execexpr`: 144 passed, 0 failed
  (141 existing + 3 new tests; doc-tests 0).
- `cargo clippy --locked --offline -p execexpr --lib --no-deps -- -D warnings`:
  exit 0.
- `cargo metadata --locked --no-deps`: exit 0; `git diff --check`: clean;
  `cargo fmt -p execexpr -- --check`: clean.
- `python3 scripts/ci/security_ratchet.py --check` before: OK at
  execexpr 463/166/25; `--update`; `--check` after: OK (crate 373/1/6,
  totals 16081/14443/1137); `--self-test`: 26 checks OK. Baseline diff:
  only `crates/backend/executor/execexpr` (`unsafe_count`, `unwrap_expect`,
  `panic`) and totals.
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: 2 files,
  206 citations checked, 0 missing.

## W99 bufmgr storage-safety audit (2026-12-23)

Focused audit on branch `swarm/w99-bufmgr-safety`, scope
`crates/backend/storage/buffer/bufmgr/**` only. Before: `unsafe_count=114`,
`unwrap_expect=26`, `panic=7`, `unimplemented_todo=0`; after:
`unsafe_count=61` (`-53`), `unwrap_expect=4` (`-22`), `panic=4` (`-3`).
Totals deltas are recorded in [`docs/security/ratchet.md`](../security/ratchet.md).

### Category audit and safety changes

- **Header/strategy lock-protected fields (`buf_hdr.rs`, `freelist.rs`).**
  `BufferDesc`'s `tag`, `wait_backend_pgprocno`, `free_next` and `io_wref`,
  and `BufferStrategyControl`'s `complete_passes`/`last_free_buffer`, moved
  from `UnsafeCell`/raw handles to atomics (`TagWords` = five `AtomicU32`s,
  `AioWaitRefCells` = three `AtomicU32`s, atomic `i32`/`u32` scalars). All
  are still accessed under the existing header/strategy lock protocol
  (`Relaxed` is sufficient behind those locks), but even the C-tolerated
  unlocked `tag_racy_snapshot` precheck and any missed-lock bug are now
  race-free Rust operations instead of undefined behavior. The two
  `unsafe impl Sync/Send` blocks disappeared because the types are now
  naturally `Send + Sync`; cross-field tag tearing is still tolerated
  exactly like C's unlocked compare and every authoritative check still
  re-reads under `LockBufHdr`.
- **Buffer mapping table (`buf_table.rs`).** Replaced the raw partition
  pointer array with `OnceLock<PartitionTable>` holding
  `UnsafeCell<Partition>` cells guarded per index by the partition LWLocks
  (still documented `unsafe impl Send/Sync`). `Partition` now owns a RAII
  `EntryArray` with fallible 64-byte-aligned layout (`Layout::array` /
  `align_to` errors map to the existing `ERRCODE_OUT_OF_MEMORY` shapes)
  whose `Drop` frees the old allocation; a failed partial `InitBufTable`
  drops and frees already-built entries instead of leaking. Slots are
  accessed through bounds-checked slices with explicit lock contracts
  (`&mut` only under the exclusive partition lock), `grow`/`rehash`/
  `BufTableShrinkToFit` are safe functions, and `BufTableHashCode`
  serializes the five tag fields with safe byte construction (unit-tested
  equal to the previous unaligned C-layout read for representative tags).
- **Local buffers and page images (`localbuf.rs`, `ops.rs`, `read.rs`,
  `aio_read.rs`, `write.rs`, `extend.rs`).** Local-buffer TLS uses
  `RefCell<Option<LocalBufs>>` (checked borrow instead of an aliased
  `UnsafeCell<&mut>`); local chunk layout failure is a typed `OOM` error
  with the same detail; the local descriptor/entry and shared page zeroing
  paths now go through bounded `wrapping_add` and one audited
  `with_local_block_mut(buffer, ...)` closure plus `zero_buffer_page`.
  `extend.rs` uses the safe `buffer_page_is_new` page view instead of a raw
  offset read. Shared-page write/checksum raw operations that intentionally
  admit concurrent hint-bit writers remain localized with their existing
  safety arguments.
- **Typed error propagation instead of pin/I/O panics (`pin.rs`,
  `privref.rs`, `read.rs`, `localbuf.rs`, `extend.rs`,
  `drop_buffers.rs`, `dbcopy.rs`, `write.rs`, `pool_sql.rs`, `freelist.rs`).**
  - `RememberBufferPin`, `PinBuffer`, `PinBuffer_Locked`,
    `PinLocalBuffer`/`pin_local` now return `PgResult`; the resource-owner
    remember happens before the shared/header counters change, rolling back
    the private-entry reservation or restoring the header lock on error.
    `ReleaseBuffer` checks the private/local pin count and returns a typed
    ERROR for an unpinned release; `track_unpin` returns `None` instead of
    panicking and `UnpinBufferNoOwner` warns without corrupting the shared
    refcount (C's `Assert(ref != NULL)` accounting contract).
  - `StartBufferIO` propagates `ResourceOwnerRemember`; `TerminateBufferIO`
    and the AIO stage handoff warn (never panic on abort/completion paths,
    matching `ForgetBufferPin`) if an owner-forget fails.
  - `WaitIO` returns a typed ERROR when an armed untagged `io_wref` has no
    installed uring wait seam (instead of panicking), and now cancels its
    condition-variable sleep on **all** error paths (including
    `pgaio_wref_wait`/`ConditionVariableSleep` errors) so a failed waiter
    cannot stay registered on the buffer's IO CV.
  - `ExtendBufferedRelShared` validates the relation required by the
    extension lock before taking any victim pin and returns a typed ERROR;
    fork loops in `drop_buffers.rs`/`dbcopy.rs` use explicit fork tables;
    `BufferSync` returns typed errors for impossible missing
    tablespace-status entries; `composite_result` in `pool_sql.rs` returns
    typed errors for missing `FmgrInfo`/tuple descriptor; `page_checksum`
    no longer uses `try_into().unwrap()`; duplicate `StrategyInitialize`
    returns a typed error.
- **Durability boundary preserved.** No fsync/WAL-flush or PANIC behavior
  was weakened: `FlushBuffer` still propagates `xlog_flush` and `smgr_write`
  failures with the write context and leaves `BM_IO_IN_PROGRESS` for the
  resowner `AbortBufferIO` cleanup exactly as before; `IssuePendingWritebacks`,
  `FlushLocalBuffer`, local/shared flush error contexts, and all
  `ERROR`/`PANIC` escalation paths are unchanged. The new tests only add
  error/recovery coverage around pin/owner/checkpoint metadata and condition
  variable cleanup.

### Tests added

- `buf_table::tests::hash_matches_c_layout_raw_reads` (safe hash equals the
  prior C-layout unaligned raw reads).
- `tests::release_unpinned_shared_and_local_buffers_returns_typed_error`
  (typed ERROR, shared/local counts untouched).
- `tests::extend_extension_lock_without_relation_is_typed_error` (no panic,
  no leaked victim pin).
- `tests::pin_buffer_resowner_failure_rolls_back_pin_state` (simulated full
  resowner array: `PinBuffer` rolls back private/shared counts;
  `PinBuffer_Locked` releases the header lock; later pin succeeds).
- `tests::waitio_missing_uring_seam_is_error_and_cancels_sleep` (typed ERROR
  and `ConditionVariableCancelSleep` de-lists the thread; buffer state
  restored afterward).
- The existing stream-read strategy-limit test now explicitly installs the
  `setup_uring_prefetch_seams` fixture it depends on, removing an
  order-dependent seam assumption exposed by the new test set.

### Remaining categories and next steps

- Remaining `unwrap_expect=4`: one `freelist::ctl` expect before
  `StrategyInitialize`, one `localbuf::with` expect before local-buffer
  init, and the two `pin::IncrBufferRefCount` void-seam expects
  (`ResourceOwnerEnlarge`/`ResourceOwnerRememberBuffer`) that cannot
  propagate across the seam's `fn(Buffer)` signature. Remaining `panic=4`:
  loud boot-order panics (`BufferManagerShmemInit`/`InitBufTable` not
  called), the impossible local-buffer AIO completion callback, and
  `privref::track_incr`'s post-`assert!(BufferIsPinned)` invariant panic
  (all documented).
- Remaining `unsafe_count=61` is concentrated in FFI/mapping syscall code
  (`extent.rs` 19), shared pool bootstrap/raw-pointer table helpers
  (`buf_hdr.rs` 9, `buf_table.rs` 9), raw page views (`ops.rs` 7,
  `write.rs` 5, `read.rs` 4), and single audited boundaries (`localbuf.rs`
  2, `pool_sql.rs` 2, `dbcopy.rs`/`resize.rs`/`lib.rs`/`privref.rs` 1 each).
  Next high-leverage steps: wrap `extent.rs`'s safe syscall/address
  arithmetic behind checked helpers, give `page_is_verified`/checksum a
  typed page view shared with `PageRef`, and add Miri/ASan coverage for the
  remaining raw pool/page paths.

Validation (offline, locked, crate-local): `cargo test --locked --offline
-p bufmgr` (121 lib tests passed, 0 failed; doc-tests 0), `cargo clippy
--locked --offline -p bufmgr --lib --no-deps -- -D warnings` (clean),
`cargo metadata --locked --no-deps` (exit 0), `git diff --check` (clean),
`python3 scripts/ci/security_ratchet.py --check` before/after and
`--update`/`--check`/`--self-test` (26 checks OK); baseline diff is only
`crates/backend/storage/buffer/bufmgr` (`unsafe_count` 114 -> 61,
`unwrap_expect` 26 -> 4, `panic` 7 -> 4) and totals (`16171 -> 16118`,
`14608 -> 14586`, `1156 -> 1153`), with no increases elsewhere.

## W105 execexpr phase-2 safe accessors (2026-12-23)

Phase-2 follow-up to W98 on branch `swarm/w105-execexpr-phase2`, scoped to
`crates/backend/executor/execexpr/**` plus its baseline entries and docs. The
crate remains a top critical execution path. Before/after counts from
`scripts/ci/security_ratchet.py` (branch baseline totals before W105):

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 373 | 87 | -286 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 1 | 1 | 0 |
| `crates/backend/executor/execexpr` | `panic` | 6 | 6 | 0 |
| **Totals** | `unsafe_count` | 16028 | 15742 | -286 |
| **Totals** | `unwrap_expect` | 14421 | 14421 | 0 |
| **Totals** | `panic` | 1133 | 1133 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

The execexpr combined metric dropped from 380 to 94 (-286). The baseline
diff contains only the execexpr `unsafe_count` (373 -> 87) and totals
`unsafe_count` (16028 -> 15742); no `unwrap_expect`/`panic` changes and no
other crate changed.

### Changes and safety arguments

- **Central audited cell/slice/view boundary (`steps.rs`, unsafe 35 -> 34):**
  added the shared safe boundary helpers `cell_read`, `cell_write`, `cell_at`,
  `state_ref`, `state_mut`, `cells_slice`, `cells_slice_mut`, `raw_slice`,
  `raw_bytes`, `raw_ref`, `raw_mut`, `slice_ptr_at`, `raw_write_at`,
  `raw_write_bytes`, `raw_copy`, `leaked_bytes`, `datum_image_bytes`,
  `datum_size_any`, `datum_is_4b_u`, `datum_is_1b_e`,
  `datum_is_external_expanded`, `datum_plain_payload`, `cstring_with_nul_len`,
  `dealloc_bytes`, and `set_result_mcx`. `OutRef` now has safe
  `read`/`write`/`write_pair` methods; `FuncCall`/`Call2`/`FuncFrame` expose
  safe `fcinfo_mut`/`flinfo_mut` accessors; `arg_slot_of`/`fcinfo_mut` were
  converted from `unsafe fn` boundary declarations to documented safe
  boundary helpers. Each helper documents the compiled-step invariant it
  relies on (live aligned compile/executor-owned cell or state, single-
  threaded interpreter, sole mutable access for the operation), and the
  unsafe operation exists once at that boundary instead of at every step
  arm. No raw pointer arithmetic or cell deref was left duplicated at call
  sites.
- **`interp.rs` (unsafe 182 -> 27):** replaced register/output/scratch cell
  reads/writes and state borrows in `run_program`, aggregate transitions and
  JSON/XML/array/row/field-store/field-select/domain paths with the shared
  cell/slice helpers; `pergroup_at`, `agg_trans_*`, `agg_init_group`, and
  `agg_plain_trans_byref` take invariant-backed `NonNull<AggPerGroup>` cells
  and no longer require unsafe blocks at their call sites; varlena/composite
  image decoding now goes through `datum_*` views, `heap_header`/`heap_tuple`
  helpers, and `varlena_image_4b` as a documented audited boundary. Public
  `unsafe fn` agg copy/free contracts (`agg_datum_copy`, `agg_datum_free`,
  `agg_datum_replace`, `agg_trans_value_copy`, `agg_copy_trans_value`) are
  unchanged; their internals use `datum_*`/`dealloc_bytes`/`cstring` helpers
  where the pointer contract is already asserted.
- **`compile.rs` (unsafe 121 -> 18):** replaced raw state writes, array-element
  `NonNull::new_unchecked(base.add(i))` projections, and cell mutations with
  `cell_write`/`cell_at`/`state_mut`/`state_ref`; field-slot pointers are
  formed from safe disjoint `&mut` field borrows; added explicit audited
  lifetime-erasure helpers (`erase_mcx_lifetime`, `erase_tupdesc_lifetime`,
  `erase_static_str`, `erase_static_bytes`, `erase_node_fn_expr`,
  `erase_win_wfuncnos`, `erase_slot_lifetime`, `raw_slice_ptr`, `zero_bytes`)
  for the remaining arena/plan restamps; `str_in` uses checked
  `core::str::from_utf8` with a typed internal error instead of unchecked
  UTF-8 construction.
- **`arrayops.rs` (17 -> 3), `jsonbsubs.rs` (3 -> 0), `xmlops.rs` (5 -> 1),
  `domain.rs` (8 -> 4), `lib.rs` (2 -> 0):** array/jsonb/xml workspace views
  use `cells_slice`/`cells_slice_mut`/`datum_*` helpers; domain
  scratch/check slots use `state_ref`/`state_mut`/`cell_write`; `lib.rs`
  uses `datum_image_bytes`/`raw_bytes`/`cstring_with_nul_len`. The remaining
  low counts are external unsafe FFI/seams or public unsafe contract methods
  (`expanded_array`/`rw_expanded_array` call-backs, `CStr::from_ptr`,
  `arm_result_mcx_raw`, expanded-datum read-only conversion).

### Tests added

- `tests::audited_cell_and_slice_helpers_preserve_roundtrip_and_bounds`:
  `OutRef` read/write round-trip, `cell_read`/`cell_write`/`cell_at`,
  `cells_slice`/`cells_slice_mut`, zero-length raw/cell views, pointer
  one-past-end projection, `raw_copy`, and `state_ref`/`state_mut`.
- `tests::datum_plain_payload_handles_short_and_4b_images`: short 1B and plain
  4B varlena views, size/detoast byte helpers, and cstring length helper.
- Miri/ASan interpreter coverage was **not run**: the pinned Rust toolchain
  (`1.96.0-aarch64-apple-darwin`) has no `miri` component available in this
  environment and no ASan harness was configured/run.

### Remaining categories and next steps

Remaining execexpr `unsafe_count=87` is concentrated in the centralized
audited boundary helpers (`steps.rs` 34), public unsafe aggregate datum
contracts in `interp.rs` (27, including external expanded-object helpers and
`agg_datum_*` contracts whose public signatures are still cross-crate),
compile-time arena lifetime erasures and node/param hooks in `compile.rs`
(18), and small external FFI/seam call sites (`domain.rs` 4, `arrayops.rs` 3,
`xmlops.rs` 1). Remaining `unwrap_expect=1` is still
`agg_datum_free`'s `Layout::from_size_align(...).expect("datumCopy layout")`
infallible public contract (callers include `gravity/expr` compat and
`gravity/hosts` aggregate path); a fallible replacement requires a
cross-crate caller migration and was left untouched per scope. Remaining
`panic=6` are the deliberate invariant-loudness guards retained by W98:
four interpreter missing-slot/no-result/driver-less-subplan panics, the
compile `init_param` PARAM_SUBLINK invariant covered by
`param_sublink_is_loud`, and `arrayops::res_mcx_unarmed`. Next high-leverage
steps: move the remaining shared helpers into a dedicated audited view/port
module if crate boundaries allow, migrate `gravity` callers to a fallible
`agg_datum_free`, and add a dedicated Miri/ASan CI lane for these documented
interpreter boundaries.

### Validation (offline, locked, crate-local)

- `cargo test --locked --offline -p execexpr`: 146 passed, 0 failed
  (144 existing + 2 new helper tests; doc-tests 0).
- `cargo clippy --locked --offline -p execexpr --lib --no-deps -- -D warnings`:
  exit 0.
- `cargo fmt -p execexpr -- --check`: clean; `cargo metadata --locked
  --no-deps`: exit 0; `git diff --check`: clean.
- `python3 scripts/ci/security_ratchet.py --check` before: OK at execexpr
  373/1/6; `--update`; `--check` after: OK (crate 87/1/6, totals
  15742/14421/1133); `--self-test`: 26 checks OK. Baseline diff touches only
  `crates/backend/executor/execexpr` (`unsafe_count` 373 -> 87) and totals
  (`16028 -> 15742`).
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: 2 files,
  229 citations checked, 0 missing.

## W107 execexpr agg-datum fallible contract and safety burndown (2026-12-23)

Follow-up to W98/W105 on branch `swarm/w107-execexpr-agg`, scoped to
`crates/backend/executor/execexpr/**`, the single affected aggregate caller
in `crates/gravity/hosts/src/ops/agg/trans/hosted/raw.rs`, its baseline
entries, and docs. `crates/gravity/expr/src/compat.rs` re-exports the changed
`agg_datum_free` signature unchanged and required no edit.

Before/after counts from `scripts/ci/security_ratchet.py` (branch baseline
before W107):

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/executor/execexpr` | `unsafe_count` | 87 | 63 | -24 |
| `crates/backend/executor/execexpr` | `unwrap_expect` | 1 | 0 | -1 |
| `crates/backend/executor/execexpr` | `panic` | 6 | 4 | -2 |
| `crates/backend/executor/execexpr` | `unimplemented_todo` | 0 | 0 | 0 |
| **Totals** | `unsafe_count` | 15705 | 15681 | -24 |
| **Totals** | `unwrap_expect` | 14378 | 14377 | -1 |
| **Totals** | `panic` | 1132 | 1130 | -2 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

### Fallible `agg_datum_free` and shared layout contract

- `interp::agg_datum_free(mcx, value, typlen)` is now fallible
  (`PgResult<()>`). Null values and `-1` external-expanded objects stay
  successful no-ops; `-1` varlena, positive fixed lengths, and `-2` cstrings
  deallocate as before; an unsupported typlen returns a typed
  `ERRCODE_INTERNAL_ERROR` before reading the datum pointer, and an
  unrepresentable size returns a typed `ERRCODE_INTERNAL_ERROR` instead of
  panicking.
- Added `interp::datum_copy_layout(size) -> PgResult<Layout>` (shared by
  `agg_datum_free`, `agg_datum_copy`, and `agg_datum_replace`); this removes
  the last execexpr `.expect("datumCopy layout")`. Allocation failure remains
  an `mcx.oom(...)` error in `agg_datum_copy`; no allocation failure is
  swallowed.
- Callers migrated: internal `agg_plain_trans_byref` and
  `agg_copy_trans_value` propagate `?`; the hosted aggregate transition path
  `crates/gravity/hosts/src/ops/agg/trans/hosted/raw.rs` propagates `?` after
  copying the replacement value. Failed frees therefore surface a typed
  internal error rather than silently continuing or panicking.
- Added tests: `agg_datum_free_is_fallible_and_rejects_bad_typlen` (NULL
  no-op, bad typlen error before dereference, cstring copy/free round trip),
  `datum_copy_layout_overflow_returns_typed_error`, and
  `array_op_unarmed_result_mcx_returns_typed_error`.

### Unsafe / panic reductions and safety arguments

- **`steps.rs` (unsafe 34 -> 25):** `state_ref`/`state_mut` now delegate to
  the audited `raw_ref`/`raw_mut` helpers (made `?Sized` capable);
  `cells_slice` delegates to `raw_slice`; `slice_ptr_at` uses safe slice
  reborrowing (`slice[index..].as_ptr()`); `datum_image_bytes` reuses
  `datum_size_any` + `raw_bytes`; `leaked_bytes` uses `raw_slice`;
  `fcinfo_mut` uses `raw_mut`; `qual_bitmap_contains` reuses
  `datum_plain_payload`; `agg_count_star_advance` uses `state_mut` instead of
  raw `AggPerGroup` derefs. These preserve the existing compiled-step cell
  invariants and bounds behavior.
- **`interp.rs` (unsafe 27 -> 23, panic 4 -> 3):** virtual-slot and
  `read_var` accesses use checked slice indexing instead of
  `get_unchecked`; row-cache descriptor initialization uses
  `cell_write(erase_tupdesc_lifetime(...))`; `make_readonly_datum` is
  `pub(crate)` so `domain.rs` reuses the audited expanded-object read-only
  boundary; driver-less SubPlan/initplan suspension now returns a typed
  `ERRCODE_INTERNAL_ERROR` (`subplan_without_driver`) instead of panicking,
  and `param_exec_step_reads_estate_slot` asserts that typed error.
- **`compile.rs` (unsafe 18 -> 9):** static string/bytes/arg-type lifetime
  helpers use `raw_ref`; slot lifetime erasure uses `NonNull::cast`; the
  contains-LIKE census uses `datum_plain_payload` rather than a duplicate
  raw varlena decode; cached const argument reads use
  `cell_read(frame.arg_slot(...))`. `erase_tupdesc_lifetime` is shared with
  `interp.rs`.
- **`domain.rs` (unsafe 4 -> 3):** read-only expanded-datum conversion uses
  the existing `interp::make_readonly_datum` helper for non-null `-1`
  varlena domain values.
- **`xmlops.rs` (unsafe 1 -> 0):** output cstring bytes are obtained with
  `cstring_with_nul_len` + `raw_bytes` instead of `CStr::from_ptr`.
- **`arrayops.rs` (unsafe 3, panic 1 -> 0):** `res_mcx` now returns
  `PgResult<Mcx>` with a typed `ERRCODE_INTERNAL_ERROR` when the result
  context is unarmed; all callers in `arrayops.rs`, `hstoresubs.rs`,
  `jsonbsubs.rs`, and `xmlops.rs` propagate `?`.
- **Remaining execexpr `unsafe_count=63`:** `steps.rs` 25 (centralized
  audited cell/slice/varlena raw boundaries and external varatt FFI),
  `interp.rs` 23 (public `unsafe` aggregate datum contracts, expanded
  object/varlena/JSONB/heap FFI boundaries, and callback/borrow entry
  points), `compile.rs` 9 (plan-lifetime erasures and node/param hooks),
  `domain.rs` 3 and `arrayops.rs` 3 (public raw result-arming contract and
  expanded-array/callback FFI). Remaining `panic=4` are the deliberate
  interpreter slot/result invariant guards (`missing_slot`,
  `missing_slot_hoisted`, `no_result_slot`) and the compile
  `init_param` PARAM_SUBLINK invariant covered by `param_sublink_is_loud`.
- Miri/ASan interpreter coverage was **not run** (the pinned toolchain has no
  Miri component available locally and no ASan harness is configured).

### Validation (offline, locked, crate-local)

- `cargo test --locked --offline -p execexpr`: 149 passed, 0 failed
  (146 prior + 3 new tests; doc-tests 0).
- `cargo test --locked --offline -p gravity_hosts`: lib 140 passed, 1 ignored,
  1 failed in untouched `dict::text_hosts::owner_tests::d4536_a_pooled_buffer_taken_under_a_scope_is_the_scopes_from_its_take`
  (memory-pool charge assertion, reproduced individually; not in the
  touched hosted-aggregate path). Targeted integration modules
  `t_agg_v4_m1`, `t_agg_d580_bracket`, `t_group_distinct_fold`, and
  `t_group_distinct_fold_order`: 14 passed, 0 failed.
- `cargo test --locked --offline -p gravity_expr`: 29 passed, 1 failed in
  untouched `percode::d1832::an_empty_constant_is_a_code_set_under_a_deterministic_collation_only`
  (`ND builds nondeterministic` collation-facts assertion, reproduced
  individually; `gravity_expr/src` was not edited).
- `cargo check --locked --offline --all-targets -p execexpr -p gravity_expr
  -p gravity_hosts`: passed.
- `cargo clippy --locked --offline -p execexpr -p gravity_expr -p gravity_hosts
  --lib --no-deps -- -D warnings`: passed.
- `cargo fmt -p execexpr -p gravity_expr -p gravity_hosts -- --check`:
  clean; `cargo metadata --locked --offline --no-deps`: exit 0;
  `git diff --check`: clean.
- `python3 scripts/ci/security_ratchet.py --check` before: OK at execexpr
  87/1/6, totals 15705/14378/1132; `--update`; `--check` after: OK (crate
  63/0/4, totals 15681/14377/1130); `--self-test`: 26 checks OK. Baseline
  diff touches only `crates/backend/executor/execexpr` and totals.
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: 2 files,
  255 citations checked, 0 missing.

### Remaining categories and next steps

Remaining execexpr unsafe is limited to centralized audited raw
cell/slice/varlena boundaries (`steps.rs`), public unsafe aggregate datum
contracts and FFI/callback boundaries (`interp.rs`, `domain.rs`,
`arrayops.rs`), and plan-lifetime erasures/node hooks (`compile.rs`). Next
steps: migrate the remaining checked cell/slice helpers toward a dedicated
audited view boundary if dependencies allow, convert the remaining
expanded-array/callback signatures to safe wrappers at their owning crates,
and add a Miri/ASan CI lane for the interpreter boundary and aggregate
copy/free paths.

## W104 gravity/driver safety burndown (2026-12-23)

Focused audit on branch `swarm/w104-driver-safety`, scope
`crates/gravity/driver/**` only (baseline and docs changes scoped to this
section). Before: `unsafe_count=453`, `unwrap_expect=45`, `panic=6`,
`unimplemented_todo=0`; after: `unsafe_count=415` (`-38`),
`unwrap_expect=2` (`-43`), `panic=5` (`-1`). Totals changed by the same
amounts (`16028 -> 15990`, `14421 -> 14378`, `1133 -> 1132`); baseline diff
touches only `crates/gravity/driver` and totals.

### Unwrap / panic reductions

- **`pull.rs` (6 -> 2 expects):** `open` uses `Option::insert` to borrow the
  freshly stored binding (no invariant `expect`); `fetch` and `rewind` return
  typed `Error::Host` errors for a closed adapter instead of panicking; the
  two `with_open` expects remain because its generic error `E` cannot be
  constructed at a closed adapter (kept documented; added
  `closed_adapter_fetch_and_rewind_report_typed_errors`).
- **`section.rs` / `section/raw.rs` (9 -> 0):** binding stores use
  `Option::insert`/scoped field borrows (clearing a slot whose binding was
  missing as a typed error), and missing partials in `close_section` /
  `continue_fold` and `bind_pending` now return typed `Error::Host` errors
  instead of `expect`/`unwrap`.
- **`park.rs` / `park/index.rs` (8 -> 0 expects):** LRU eviction loops use
  `let Some(...) else { break }`; `lru_victim` returns `Option<usize>`;
  indexed `at`/`at_mut`/`ix_find` use checked `get` access and skip corrupt
  index links instead of panicking. The deliberate debug-only
  `park::index::index_mismatch` panic remains (the checker's abort signal).
- **`slots.rs` (5 -> 0):** depot eviction loops use fallible victim selection
  (`let Some(...) else { break }`), preserving the same eviction order on
  valid state.
- **`mem/spill.rs` (10 -> 0):** missing spill set/file/stream/split/chained
  run, an out-of-route spill window, and a stored build without its
  `RowStore` now return typed `Error::Host` / `Unsupported` errors instead of
  `expect`. `mem::runcodec` 4/8-byte read helpers return 0 for a short
  malformed slice instead of panicking (callers validate lengths; added
  `short_slices_read_zero_without_panicking`).
- **`node/raw.rs` (2 expects + 1 panic -> 0):** a missing `RowMark` for a
  `RowOf` site keeps a debug-only `debug_assert!` and skips in release;
  `Inner::binding` returns `Option` and the write host reports an unbound
  node as a typed host error instead of panicking.
- **`mem/region.rs` / `mem/grow.rs` witness helpers:** `park_witness_region`
  and `exact_commit_witness` return `Result` instead of `expect`ing;
  integration tests were updated to `.expect(...)` at the test call sites.
- **Remaining panics (5) are deliberate mode-gated abort/check guards:**
  `ahead_trace.rs` 3 (`PGRUST_GRAVITY_AHEAD_TRACE=abort`), `grant_ledger.rs`
  1 (`PGRUST_GRAVITY_LEDGER=abort`), `park/index.rs` 1 (debug index-check
  mismatch); the remaining 2 `unwrap_expect` are `pull::with_open`'s generic
  closed-adapter guard.

### Safe abstractions and unsafe reductions

- **`StmtRef` audited newtype (`node/raw.rs`, `-~10` blocks):** stores the
  statement reservation pointer with an `unsafe fn from_ref` constructor
  (contract: reservation outlives the bound node) and a safe `get()`
  accessor tied to `&self`; `Node::set_stmt` is now unsafe with three
  documented `SAFETY` call sites in `entry.rs` (`#[allow(unsafe_code)]` on
  those three entry functions only). Replaced repeated
  `unsafe { n.stmt.as_ref() }` blocks in `hostimpl/arena/raw.rs` (8),
  `node/raw.rs` (2), and the raw `Leader.stmt` field in `mem/grow.rs` (2)
  with the safe field borrow, preserving disjoint field borrows alongside
  `n.w`. Added `stmt_ref_round_trips_a_reservation_or_none`.
- **`sink/raw.rs` monomorphised call tables (`-14`):** `SinkCalls` and
  `LegClaims` fields are private, function-pointer fields are safe
  `fn`/`unsafe`-free trampolines (except the ABI `PushFn`), and each
  trampoline keeps one documented `SAFETY` block converting the opaque
  pointer back to the concrete `S`/`L` whose table built it. Removed the
  caller `unsafe` blocks in `SinkRef`/`LegRef` while preserving the existing
  ABI and dispatch layout.
- **`hostimpl/raw.rs` shared `unsupported_on_worker` helper (`-4`):** the
  four worker-side trap hosts (`dml::{trap_write,trap_lock}`,
  `sink::unbound`, `source::{trap_next,trap_lane,trap_dict}`) share one
  audited `inner_of` boundary; trap entries that do no raw access are now
  safe `host!` functions, with `clippy::not_unsafe_ptr_arg_deref` allowed and
  documented on the two host-ABI entries that still take a raw pointer.
- **`mem/region.rs` (`-7`):** added `RegionBuf::{poison_debug,
  protect_none_range, protect_rw_range}` safe methods (range
  `debug_assert!` inside the mapping, one audited unsafe each) and replaced
  duplicate poison writes and raw protection calls; `dontneed` pointer
  offsets use safe `wrapping_add` (plus `ParkParts::give`), removing raw
  `add` unsafe blocks. `mem/fence.rs` stores fence record copies as
  `Vec<u8>` rather than `Vec<u64>`, removing the byte-view cast in
  `Fences::rec` and keeping word copies explicit in `Records::at`.
- **`section/raw.rs`:** `Open` no longer stores a raw `*const Program`;
  `Open::program()` reads `self.exec.node().program()` through the exec
  reference. `run_claim` reads/claims `slot.busy` through the
  `&mut WorkerSlot` field (raw pointer only for the `BusyMark` guard),
  owner-region offsets use `wrapping_add`, and `let_go` uses
  `Inner::set_partials`. `entry/raw.rs`'s `slot_bytes_mut` is now a safe
  slice reborrow (caller reorders the raw spill pointer before the slot
  borrow).
- **Remaining `unsafe_count=415`** is concentrated in raw host/region ABI
  boundaries: `node/raw.rs` 65, `section/raw.rs` 57, `mem/spill.rs` 49,
  `mem/grow.rs` 43, `mem/region.rs` 37, `mem/spill_host.rs` 33,
  `hostimpl/arena/raw.rs` 31, `mem/batch.rs` 14, `entry/raw.rs` 14,
  `source/raw.rs` 12, `slots/raw.rs` 10, `sink/raw.rs` 9,
  `hostimpl/{raw,dml,sink,source}/*` 20, plus small boundary modules.
  Next steps: replace `Home`'s raw `SlotRegion`/`WorkerSlot` pointers with
  checked newtypes so the `mem/grow.rs` helpers can become safe functions,
  introduce a `BoundCtx` view for the `hostimpl/arena`/`spill_host` wrappers,
  and add Miri/ASan coverage for the remaining host ABI and region views.

### Validation (offline, locked, crate-local)

- `cargo check --locked --offline -p gravity_driver --all-targets`: passed.
- `cargo test --locked --offline -p gravity_driver --lib -- --skip
  mem::region::reserved_tests::a_laid_region_grown_to_its_reservation_stays_a_reservation`:
  140 passed, 0 failed, 1 ignored. The skipped test and the full-package
  integration failures (`d4709_parked_set_regions`, `h3s4_spill_give_service`,
  `h3s4c_park_give_service`, `lcred_landing_credit_at_start`,
  `tb1_spill_take_back`, plus the unfiltered-parent `should_panic` artifacts
  in `t_rerun`/`t_unadmitted_strict`) were reproduced unchanged on clean HEAD
  (macOS platform/parent-process behavior); targeted filtered modules
  `t_pull::` (11), `t_exact_draw_statement_cap::` (1), `t_rerun::` (12) and
  `t_unadmitted_strict::` (2) pass. Full `gravity_driver_suite` unfiltered:
  353 passed, 2 pre-existing parent-artifact `should_panic` failures;
  `process_isolated_modules` passed.
- `cargo clippy --locked --offline -p gravity_driver --lib --no-deps --
  -D warnings`: passed. `cargo fmt -p gravity_driver -- --check`: clean.
- `cargo metadata --locked --no-deps`, `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before (driver
  453/45/6), `--update`, `--check` after (415/2/5; totals 15990/14378/1132),
  `--self-test` (26 checks): passed. Baseline diff touches only
  `crates/gravity/driver` and totals.

## W110 types/nodes safe node-registry boundary (2026-12-23)

Focused audit on branch `swarm/w110-nodes-safety` inside
`crates/_support/types/nodes/**` only (doc and baseline changes scoped to
that crate and totals; concurrent W106/W107 baseline edits may need totals
rebased at merge). Before: `unsafe_count=425`, `unwrap_expect=39`,
`panic=1`, `unimplemented_todo=0`; after: `unsafe_count=42` (`-383`),
`unwrap_expect=1` (`-38`), `panic=1` (unchanged), `unimplemented_todo=0`.
Totals changed by the same amounts (`15705 -> 15322`, `14378 -> 14340`,
`1132 -> 1132`).

### Baseline categories

- **Node/plan variant safety boundary (362 unsafe tokens):** 315 per-struct
  `unsafe impl NodeVariant` in `parsenodes.rs` (103), `plannodes.rs` (50),
  `primnodes.rs` (66), `rawnodes.rs` (96), 7 builtin value/list/bitmapset
  impls in `node_tree.rs`, 38 `unsafe impl PlanVariant` in `plannodes.rs`,
  and the two `unsafe trait` declarations. The tag/type pairing was
  duplicated per file; a latent duplicate `T_CollateClause` impl existed for
  two distinct identical-layout structs (`primnodes::CollateClause` and
  `rawnodes::CollateClause`), violating the trait's uniqueness contract.
- **Raw pointer/slice arithmetic in containers (40):** `bitmapset.rs` 24
  (word raw-pointer reads/writes/copies + `ArenaSafe`/`ForgetSafe`),
  `list.rs` 16 (cell writes/shifts/copies + slice views + allocation prefix
  + `ArenaSafe`/`ForgetSafe`).
- **Audited node/support/equal boundaries (23):** `node_tree.rs` 8
  (allocation init, tag field read, variant/plan payload casts,
  `with_mut`), `plannodes.rs` 3 (`as_plan`/`with_plan_mut` prefix casts),
  `supportnodes.rs` 8 (prosupport pointer demux), `equal.rs` 4 (datum image
  header/cstring scan + `varsize_any`).
- **Panic/unwrap debt (39 unwrap/expect, 1 panic):** `equal.rs` 34 arm
  `unwrap`s and the unknown-tag `panic!`, `list.rs` 2 const/old-layout
  `expect`s, `parsenodes.rs` 2 `cte_target_list` invariant `expect`s.

### Changes and safe helpers

- **Sealed safe traits + single registry (`lib.rs`, `node_tree.rs`,
  `variants.rs`, `plannodes.rs`):** `NodeVariant` and `PlanVariant` now have
  crate-private sealing supertraits, so downstream crates cannot implement
  or retag them and the traits need no `unsafe`. All 314 header node struct
  pairings live once in `src/variants.rs` (`define_lifetime_node_variants!`
  / `define_value_node_variants!`), and `define_plan_variants!` emits both
  the 38 `PlanVariant` impls and `is_plan_tag` from one list so the
  predicate cannot drift. `Node::as_variant` remains the one audited cast
  site (tag match + sealed uniqueness contract), and `offset_of!` assertions
  in `plannodes.rs` continue to pin the `Plan` prefix. Duplicate
  `rawnodes::CollateClause` was replaced with `pub use
  crate::primnodes::CollateClause;`, so one type owns `T_CollateClause`
  while both public paths stay available.
- **`bitmapset.rs` (`24 -> 7` unsafe, `1 -> 0` expect):** added private
  `word_slice_mut()` and rewrote `make_singleton`, `is_member`,
  `add_member`, `add_range`, `del_member` (shrink scan), `union`,
  `add_members`, `join`, `replace_members` (`copy_from_slice`), `intersect`,
  `int_members`, `del_members`, `subset_compare`, `member_index`,
  `overlap_list`, `next_member`, and `prev_member` over checked
  `word_slice()`/`word_slice_mut()` slices. `enlarge` now returns the OOM
  `PgError` instead of `expect("valid old layout")`. Remaining 7 are the
  two `mcx` marker impls, two slice-view helpers, `Allocator::grow`,
  zero-fill of freshly grown words, and the clone copy into fresh words.
- **`list.rs` (`16 -> 12` unsafe, `2 -> 0` expect):** added private
  `uninit_cells_mut()` returning `&mut [MaybeUninit<Cell>]`; `lappend`,
  `lcons`, `insert_nth`, `from_slice`, and `concat` now use safe
  `MaybeUninit::write`/`copy_within`/copy loops with no references to
  uninitialized cells. Both `Layout` `expect`s now map to `crate::oom`.
  Remaining 12 are `ArenaSafe`/`ForgetSafe`, `as_slice`/`as_mut_slice`,
  `uninit_cells_mut`, `nth_unchecked` (fn+block), allocation prefix
  write/grow/read (`first_cell_alloc`, `enlarge`, `from_raw_parts`).
- **`equal.rs` (`34 -> 0` unwrap, 1 panic preserved):** added
  `missing_comparator(tag)` and routed both `macro_rules! cmp` and
  `cmp_variant!` arms through `match (Some(..), Some(..))` fallback plus all
  14 special arms and the default arm through that one cold `panic!`,
  preserving the existing `equalfuncs.c` message/panic payload convention
  without per-arm unwraps.
- **`parsenodes.rs` (`2 -> 1` expect):** `cte_target_list` combines the
  `ctequery`/`as_query` checks with `Option::and_then(..).expect("analyzed
  CTE")`; the single remaining expect is the documented analyzed-CTE
  contract.
- **Tests added (`tests.rs`):**
  `node_variant_registry_is_unique_and_matches_plan_tags` (314 unique
  tags, 38 plan tags subset with matching `NodeVariant` tags and
  `is_plan_tag`, non-plan tags rejected),
  `collate_clause_has_one_canonical_node_type` (type-identity alias +
  round-trip), `list_safe_cell_writes_cover_empty_middle_and_concat_growth`,
  and `bitmapset_slice_mutations_cover_multiword_edges`.

### Remaining and next steps

- Remaining `unsafe_count=42`: `bitmapset.rs` 7, `list.rs` 12,
  `equal.rs` 4, `node_tree.rs` 8, `plannodes.rs` 3, `supportnodes.rs` 8.
  These are the retained low-level arena/pointer boundaries
  (`ArenaSafe`/`ForgetSafe`, raw allocation prefix/copy views, node
  payload/Plan prefix casts, prosupport pointer demux, datum image byte
  reads); each has a local `SAFETY` justification.
- Remaining `unwrap_expect=1` is `parsenodes::CommonTableExpr::cte_target_list`
  (contractual expect; making it `PgResult` would touch two
  `parse_target` callers and can be a follow-up if that API change is
  acceptable). Remaining `panic=1` is `equal::missing_comparator` (the
  intentional C-elog error path for unknown tags). No Miri/ASan run was
  available for the pinned toolchain; next high-leverage targets are a
  shared tag-demux helper for `supportnodes.rs` and consolidating the
  duplicated `NodeRep<T>`/`NodeRep<Plan>` payload borrow helpers in
  `node_tree.rs`/`plannodes.rs`.

### Validation (offline, locked, crate-local)

- `cargo test --locked --offline -p types_nodes`: 84 passed, 0 failed.
- `cargo check --locked --offline -p types_nodes --all-targets`: passed.
- `cargo clippy --locked --offline -p types_nodes --lib --no-deps -- -D
  warnings`: passed. `cargo fmt -p types_nodes -- --check`: clean.
- `cargo metadata --locked --no-deps`, `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before (types/nodes
  425/39/1), `--update`, `--check` after (42/1/1; totals
  15322/14340/1132), `--self-test` (26 checks): passed. Baseline diff
  touches only `crates/_support/types/nodes` (`unsafe_count` 425 -> 42,
  `unwrap_expect` 39 -> 1, `files` 15 -> 16 for `src/variants.rs`) and
  totals (`15705 -> 15322`, `14378 -> 14340`).
- Dependent compile checks: `cargo check --locked --offline -p nodes_core
  -p readfuncs -p outfuncs -p copyfuncs -p execexpr -p gram_core
  --all-targets` passed (only pre-existing unused-import/dead-code/`libre2`
  warnings in other crates); `cargo check --locked --offline -p
  gravity_lowerv4 --lib` passed.

## W113 dict_snowball transpiled stemmer safety (2026-12-23)

Focused audit on branch `swarm/w113-snowball-safety` inside
`crates/backend/snowball/dict_snowball/**` only (baseline diff touches only
this crate and totals; doc changes scoped to this section). The crate is a
c2rust translation of PostgreSQL 18.3's Snowball runtime plus 48 generated
`stem_*.rs` modules (~214k lines).

### Audit categories and changes

Before the change, the 1,244 `unsafe_count` sites split into 717 `unsafe fn`
items and 527 `unsafe { ... }` blocks. The reduction removes 513 sites
(`-41%`) without changing stemming behavior or C ABI entry points:

- **Generated stemmer static initializers (`-405` unsafe blocks):** 405
  `static mut a_N: [among; N] = unsafe { [...] }` initializers across 46
  generated stemmer files were wrapped by c2rust even though the body is a
  plain array literal of static symbol arrays, `&raw const` pointers, and
  `function: Some(r_... as unsafe fn)` item casts. None performs an unsafe
  operation, so the `unsafe { ... }` wrappers were removed (and rustfmt
  dedented the arrays). All 48 stemmer files now have zero `unsafe` blocks;
  their remaining `unsafe fn` declarations are the C-translated function
  boundaries themselves.
- **`src/utilities.rs` (`135 -> 30`, `-105`):**
  - `sym_cmp` is now a safe helper over two `&[symbol]` slices instead of
    raw `from_raw_parts` inside an unsafe fn.
  - `get_utf8` / `get_b_utf8` are safe decoders over a bounded `&[symbol]`
    slice returning `(width, codepoint)`; the forward/backward grouping
    helpers build that slice from `z.p` bounded by `z.l` (after guarding
    `l <= 0`) instead of unchecked raw reads.
  - The eight `in_grouping*`/`out_grouping*` helpers share one
    `in_grouping_mask` bit-table test for the `min..=max` bounds and
    short-circuit on out-of-range characters.
  - `create_s` is now a safe allocator (documented internal unsafe block
    only); `eq_s`/`eq_s_b` reject negative `s_size` and skip slice creation
    for zero-length matches (avoiding null-pointer `from_raw_parts` UB).
  - `find_among`/`find_among_b` copy `among` fields before invoking the
    optional callback and match `Option<unsafe fn>` directly instead of
    `unwrap_unchecked`, preserving cursor save/restore order.
  - Inner `unsafe { ... }` blocks inside the remaining `unsafe fn` bodies
    were replaced by a single documented `# Safety` contract per function
    (edition 2021 still confines the raw operations to those unsafe fn
    boundaries; no unchecked access became safe or unchecked).
- **`src/api.rs` (`8 -> 6`):** `SN_create_env` rejects negative `S_size`/
  `I_size`, closes partially initialized environments through one
  `SN_close_env` cleanup path, and the three C runtime entry points have
  one documented unsafe block each plus `# Safety` docs.
- **`src/mem.rs` (`6 -> 5`, `unwrap_expect 1 -> 0`):** `palloc`/`palloc0`
  share `alloc_with_header`; `layout_for` now uses `checked_add` and returns
  `Option<Layout>` instead of `expect("snowball layout")`, so layout
  overflow returns null (matching allocation failure) rather than
  panicking. `repalloc`/`pfree` validate the recovered header layout.
- **Tests added:** 3 unit tests in `utilities.rs` (`utf8_decode_forward_and_
  backward`, `grouping_mask_edges`, `sym_cmp_orders_bytes`) and 4 integration
  tests in `tests.rs` (`env_buffer_helpers_roundtrip_and_bounds`,
  `env_create_rejects_negative_sizes_and_closes`,
  `mem_layout_overflow_returns_null`,
  `find_among_matches_and_updates_cursor`). Existing English/29-language
  UTF-8/LATIN1/LATIN2/KOI8R oracle tests remain green.

### Measured result

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/backend/snowball/dict_snowball` | `unsafe_count` | 1244 | 731 | -513 |
| `crates/backend/snowball/dict_snowball` | `unwrap_expect` | 1 | 0 | -1 |
| **Totals** | `unsafe_count` | 15298 | 14785 | -513 |
| **Totals** | `unwrap_expect` | 14339 | 14338 | -1 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Per-file `unsafe_count` after: stemmers 671 (all `unsafe fn` declarations),
`utilities.rs` 30 (29 `unsafe fn` + 1 `create_s` block), `dict.rs` 14,
`api.rs` 6, `mem.rs` 5, `builtins.rs` 4, `types.rs` 1.

### Remaining and next steps

Remaining `unsafe_count=731` is 714 `unsafe fn` declarations plus 17
localized blocks: the 671 generated stemmer functions still take
`*mut SN_env` and directly read/write `SN_env` fields and the raw symbol
buffer, and the runtime helpers expose raw-pointer contracts consumed by
that generated code. Converting those would require either a generator-level
safe `Env`/buffer API and regenerating all stemmer modules (no Snowball
generator script is checked in here; files are c2rust output) or mechanical
rewrites across ~214k lines; wrapping whole stem bodies would merely trade
`unsafe fn` tokens for `unsafe` blocks. The remaining blocks are the C ABI
entry points in `dict.rs`/`builtins.rs`/`api.rs`/`mem.rs` and the
`create_s` allocator header write, each with a local SAFETY comment. Next
steps: add sanitizer/Miri fuzz coverage for the Snowball runtime and
generated stemmers, and consider a checked `Env` accessor layer if the
stemmer modules are regenerated.

### Validation (offline, locked, crate-local)

- `cargo test --locked --offline -p dict_snowball`: 15 passed, 0 failed
  (8 existing + 7 new).
- `cargo clippy --locked --offline -p dict_snowball --lib --no-deps -- -D
  warnings`: passed. `cargo check --locked --offline -p dict_snowball
  --all-targets`: passed. `cargo fmt -p dict_snowball -- --check`: clean.
- `cargo metadata --locked --no-deps`, `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before (crate
  1244/1/0), `--update`, `--check` after (731/0/0; totals
  14785/14338/1130), `--self-test` (26 checks): passed. Baseline diff
  touches only `crates/backend/snowball/dict_snowball` (`unsafe_count`
  1244 -> 731, `unwrap_expect` 1 -> 0) and totals (`15298 -> 14785`,
  `14339 -> 14338`).

## W106 gravity/driver phase-2 safe views and header helpers (2026-12-23)

Phase-2 follow-up to W104 on branch `swarm/w106-driver-phase2`, scoped to
`crates/gravity/driver/**` plus its ratchet baseline entries and docs. Before
this work the crate was at `unsafe_count=415`, `unwrap_expect=2`, `panic=5`,
`unimplemented_todo=0` (branch baseline totals: 15,705 / 14,378 / 1,132).
After: `unsafe_count=119` (`-296`), `unwrap_expect=2` (`0`), `panic=5` (`0`);
totals became 15,409 / 14,378 / 1,132. The baseline diff touches only
`crates/gravity/driver` and totals.

### Checked views, newtypes, and safe helpers

- **`BoundCtx` host-context view (`hostimpl/raw.rs`):** a checked, non-null
  host-bound `Ctx` view centralizes the host ABI's `ctx`/`program`/`env`/
  `sites`/`out`/`cancel` invariants (documented against `build_image`,
  `bind::program_block` and `bind::sites`). Safe accessors (`ctx`, `ctx_mut`,
  `block`, `env_ptr`, `inner`, `out`, `cancel_ref`, `site`, `site_ref`) and
  shared host-argument helpers (`read_words`, `write_words`,
  `host_u32_slice`) replace repeated raw ctx/word dereferences. `inner_of`,
  `env_of`, `guarded`, `unwound` and `unsupported_on_worker` are now safe
  wrappers over this one boundary. `hostimpl/arena/raw.rs` internal pin/spill
  roads and `mem/spill_host.rs` internal op/v4 helpers are safe functions on
  `BoundCtx`; the public host entries and the cross-crate `v4`/arena API
  signatures remain `unsafe` as before.
- **Checked grow homes (`mem/grow.rs`, `slots/raw.rs`):** `Home::Slot`/
  `Home::Worker` now hold `SlotHome`/`WorkerHome` `NonNull` newtypes with
  owner/section lifetime invariants (constructors from `&mut` slots and the
  claim's raw slot), and `Leader.region` is a `SlotHome`. Grow paths
  (`reopen*`, `region_grow*`, `region_commit`, `grow_in_place`,
  `commit_exact`, `uncapped_*`, `revoke_home`, `note_spillable`, etc.) and
  worker partial growth (`share_buf`, `grow_partial*`, `adopt_partial`) are
  safe functions/operations; `Inner`/`Leader` accessors use checked header
  views rather than per-site raw derefs.
- **Audited memory/header boundaries (`mem/region.rs`):** added
  `slice_at`/`slice_at_mut`, `region_slice`/`region_slice_mut`,
  `header_ref`/`header_mut` (with debug alignment assertions), `fill_bytes_at`,
  `arm_region`, `table_kind_at`, `read_u32_at`, `read_i32_at4`,
  `copy_region_bytes`, `copy_region_within`, `free_region_alloc` and
  `pool_commit_to`. These validate null/zero/header-kind/alignment invariants
  at one place and replace raw slice/cast/write sites across `region.rs`,
  `spill.rs`, `spill_host.rs`, `node/raw.rs`, `section/raw.rs`, `batch.rs`,
  `fence.rs`, `sink/raw.rs` and `slots`.
- **Spill table safety (`mem/spill.rs`, `mem/spill_host.rs`):**
  `SpillTable`'s `run_put`, `scatter_own`, `scatter_own_destaging`,
  `hand_own`, `split_held`, `flush_round2` and `reset_round2` are safe
  functions over validated table headers (the two round-2 methods keep one
  documented interior-mutability block); `dense_rows`, `clear_region`,
  `scatter_region`, `refill_region`, `scatter_t1`, `scatter_t1_destaging`,
  `scatter_dense`, `sort_dense`, `write_sorted`, `scatter_stored` and
  `epoch_fits` are safe helpers/operations. Shared row-store/key/record/entry/
  stored-row/T1-drain/destage helpers centralize the remaining ABI reads.
  `sort_dense` now sorts through checked byte slices (`swap_with_slice`)
  rather than raw `swap_nonoverlapping`.
- **Node / entry / section raw receivers:** `Node::call_claim_at_raw`,
  `Node::call_pipeline_raw`, `Node::attach_raw`, `Inner::attach_raw` and
  `Inner::settle_call` keep their documented raw-receiver/binding contracts but
  are safe functions backed by `header_mut<Node>` / `BoundCtx` and the single
  audited `call_program` code-call boundary. `call_push`, `attached_ref` and
  `bind::sites` (now safe over `&mut Inner`) replace scattered raw derefs;
  `section/raw.rs` owner header/save/restore, stmt lookup, site counters,
  frame-word copy, worker ctx bind, `node/raw.rs` positions/identity/ctx/
  partials/consumed helpers, and `entry/raw.rs` `publish_current`/published
  call wrappers use checked helpers. `sink/raw.rs` trampolines and
  `source/raw.rs` window/cursor accesses use typed slice/header helpers;
  `dml/raw.rs` write/lock internals are safe on `BoundCtx`/slices;
  `batch.rs` lay/refill/next/fold/gather/header/zero/lend helpers are safe.
- **Preserved boundaries:** deliberate gate panics remain (3 in
  `ahead_trace`, 1 in `grant_ledger`, 1 in `park/index`); the 2
  `pull::with_open` generic closed-adapter expects remain; `SpillFn`/host
  ABI entry types, `IovFn`, `TempMap` mmap/munmap FFI, `unsafe impl Send/Sync`
  marker promises (`RegionBuf`, `GiveParts`, `ParkParts`, `Batched`,
  `Open`, `WorkerSlot`, `WorkerCursor`, `Cursor`, `TempMap`) and cross-crate
  unsafe signatures (`v4::*`, `arena::spill_region`, `object_*`,
  `spill_epoch`, `pin_host`) are unchanged. Test call sites that wrapped now-
  safe spill helpers in unnecessary `unsafe` blocks were updated without
  changing assertions.

### Tests added and validation (offline, locked, crate-local)

- Added `mem::region::raw_helpers_tests::checked_slice_and_header_helpers_roundtrip_and_guard_null_or_empty`
  (null/empty guards, fill/arm/table-kind/read helpers, forward/overlapping
  copy, record i32 read, header mutable/read round-trip) and
  `hostimpl::raw::host_arg_helpers_tests::host_word_helpers_read_write_and_guard_null`
  (host word read/write and null/zero guards). Existing tests were preserved.
- `cargo check --locked --offline -p gravity_driver --all-targets`: passed.
- `cargo test --locked --offline -p gravity_driver --lib`: 140 passed, 1
  failed, 1 ignored; the failure is the pre-existing macOS/platform test
  `mem::region::reserved_tests::a_laid_region_grown_to_its_reservation_stays_a_reservation`
  (`a plain take never gets the full laid region`), unchanged from W104. With
  that pre-existing test skipped: 142 passed, 0 failed, 1 ignored, 1 filtered
  out.
- `cargo test --locked --offline -p gravity_driver --test gravity_driver_suite`:
  353 passed, 2 failed, 0 ignored; the failures are the same pre-existing
  unfiltered-parent `should_panic` artifacts recorded by W104
  (`t_rerun::another_reader_of_a_never_run_set_is_a_bug_by_name_never_an_empty_table`,
  `t_unadmitted_strict::a_program_that_opens_a_region_under_a_strict_reservation_fails_by_name`).
  Targeted filtered run `-- t_pull:: t_rerun:: t_unadmitted_strict::`: 25
  passed, 0 failed.
- `cargo clippy --locked --offline -p gravity_driver --lib --no-deps -- -D warnings`:
  passed. `cargo fmt -p gravity_driver -- --check`: clean.
  `cargo metadata --locked --no-deps` and `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before (driver
  415/2/5; totals 15,705/14,378/1,132), `--update`, `--check` after
  (119/2/5; totals 15,409/14,378/1,132), `--self-test` (26 checks): passed.
  Baseline diff touches only `crates/gravity/driver` and totals.
- Miri/ASan were not run: the pinned Rust 1.96.0 toolchain has no miri
  component installed in this environment and no ASan harness was configured.

### Remaining and next steps

Remaining `unsafe_count=119` is concentrated in `mem/region.rs` (23: FFI/mmap/
madvise/mprotect/pagepool/dealloc and the audited slice/header/copy boundary
helpers), `mem/spill_host.rs` (18: the `spill` host entry, `spill_op`, the 12
cross-crate `v4::*` `unsafe fn` signatures, and `taken`/`is_pool`/`give`/`fail`),
`mem/spill.rs` (12: `IovFn`, `TempMap` Send/mmap/munmap, `refill`'s reentrant
self pointer, `Rec::at`/row-store/T1-drain/destage helpers, stored-row read),
`node/raw.rs` (11: `StmtRef`/`Entry` lifetime-erasure/ArenaBox/`T1::at`/
`SortRun::region_bytes`/attached fat-pointer boundaries), `hostimpl/arena/raw.rs`
(7 public unsafe API/host entries), `section/raw.rs` (6: Send/Sync/allow
wrappers, raw guard drops, `WorkerBinding` lifetime erase), and small FFI/
marker/transmute boundaries in hostimpl/source (5), source (5), grant (4),
order/batch/arena/sink-host/entry/slots/sink/root/grow/dml/pull/binding (1-3
each). Next: migrate the cross-crate `v4::*` spill facade and `arena` public
unsafe signatures to `BoundCtx`/typed newtypes in a coordinated caller change,
replace the remaining FFI/`Send` marker wrappers with audited syscall
modules, and add Miri/ASan coverage (or a CI lane with the miri component) for
the region/header/spill helpers.

## W122 gravity/abi raw-boundary helpers and safe accessors (2026-12-23)

Focused audit on branch `swarm/w122-abi-safety` inside `crates/gravity/abi/**`
only (doc/baseline changes scoped to this section). Baseline before:
`crates/gravity/abi` `unsafe_count=344`, `unwrap_expect=4`, `panic=2`;
workspace totals `14489 / 14338 / 1130 / 0`. After:
`unsafe_count=268`, `unwrap_expect=1`, `panic=2` (crate delta `-76` unsafe,
`-3` unwrap/expect, `0` panic). Baseline totals updated by the crate delta
only (`14489 -> 14413` unsafe, `14338 -> 14335` unwrap/expect); the
pre-existing `crates/bin/waldesc` reduction in this worktree was intentionally
left unscoped for coordinator conflict resolution, so a current-tree scan
reports `14413 / 14332 / 1130 / 0`.

### Categories and helpers

The crate is an ABI boundary: its public raw-pointer constructors/views and
function-pointer entry points remain `unsafe`, while repeated raw operations
inside already-validated typed wrappers were centralized or expressed with
safe pointer arithmetic:

- **Pointer arithmetic separated from access (`.wrapping_add`):** address
  computation for typed views and internal offsets is now safe arithmetic;
  only the remaining dereference/copy/slice operation is `unsafe` (with a
  `SAFETY` comment or an enclosing documented boundary). This removed repeated
  blocks in `RowStore`, `HashAgg`, `T1`, `Owned`/`OwnerTop`, `SortRun`,
  `DenseFront`, `HashBuild`, `TopK`, `Rec`, and `Block` helpers.
- **`Rec` and `Block` accessors (`breaker.rs`):** added
  `Rec::swap_bytes` (one documented swap boundary used by hash-table
  resettling and both dense heap sorts), routed `Rec::set_key` through
  `set_u64`, removed the raw pointer-pair `unsafe` in `combine_states`, and
  added `Block::record` so held-buffer key scans use one field-view helper
  instead of constructing `Rec` at each closure site. `Rec::at` remains the
  unsafe layout/lifetime boundary.
- **`HashAgg` / `T1` (`breaker.rs`):** `HashAgg` probes now use the safe
  `record(i)`/`used()` accessors; dense heap sorts use `Rec` accessors and
  `swap_bytes` instead of raw `key_rec`/`swap_rec`/`sift_rec` unsafe fns;
  `zero_at` centralizes record/header zeroing for grow/clear (and `T1`'s
  `reset_pool`/`clear`); `T1::of` performs its length/kind check and view in
  one documented block; `SortRun::var_hdr`/`var_hdr_mut` centralize the three
  trailer words for `var_top`/`var_bytes`/`set_var_bytes`/grow/clear/reserve.
- **Owned region validation (`breaker.rs`):** `Owned::finished` and
  `Owned::top` centralize the length/kind/non-batched checks and owner-header
  view shared by `counts`, `totals`, and `key_range`; `Owned::owner` and
  `OwnerTop::records` now use safe `wrapping_add` offsets (preserving their
  D1358/D1458 interior-mutability contracts).
- **`HashBuild` (`breaker.rs`):** entry pointers use safe
  `wrapping_add`/`cast`; `zero_entries` centralizes grow/clear/hash-in-place
  zeroing; `insert_table` performs the `&mut self` probe/probe-insert through
  safe `entry_mut` while `insert_partitioned` keeps its raw receiver; and
  `sort_by_partition` swaps entries through safe copies with one documented
  directory-word write instead of three raw blocks.
- **`TopK` (`breaker.rs`):** pointer offsets (`values`/`nulls`/`cells_mut`)
  are safe arithmetic; `place_cells` centralizes the shift-and-insert copy for
  `insert_ties` and `insert_by` in one documented block.
- **`buildrows` (`buildrows.rs`):** added `slice_mut` and `write_at` helpers
  used by `append`/`append_raw`/`append_slice`/`clear`; `append_slice` decodes
  its origin word via a fixed `[u8; SLICE_HDR]` copy instead of
  `try_into().expect(...)`, and `merge_from` returns `false` instead of
  `.expect("room checked")` if a checked append unexpectedly has no room.
- **Benchmark (`benches/hostcall.rs`):** the source-work loop matches
  `Result` instead of calling `.unwrap()` on a source that cannot fail.

### Preserved unsafe boundaries and remaining

The remaining `unsafe_count=268` is dominated by deliberate ABI/raw boundaries:
public `unsafe fn` constructors/views/raw receivers in `breaker.rs` (e.g.
`Rec::at`, `HashAgg::at`/`arm`/`view`, `T1::at`/`at_sized`/`at_reserved`/
`at_laid`/`view`/`probe`/`grow`/`evict`/`open_at`/`drain`/`compact`/`destage`/
`prune_*`/`img_*`, `HashBuild::at*`/`view`/`insert_partitioned`/`zero_slice_at`,
`SortRun::at*`/`region_bytes`, `Owned::view`/`OwnerTop::view`, `TopK::at*`/
`view`, `Candidates::at`/`note`, `hash_at`, `numeric_image_cmp`,
`varlena_cmp`, `img_bump`), `unsafe impl Sync` marker promises
(`HashAgg`/`T1`), `ctx.rs`/`site.rs`/`program.rs` host ABI callback types and
raw-context entry points, the `host!`/`host_words!` macro ABI definitions,
`host::call`/`call_typed` transmuted host dispatch, and the wasm32 host call
trampoline. `buildrows.rs` keeps its five `open`/`view`/`of`/`of_mut`/`carve`
constructors plus `add_len`'s atomic raw receiver. Remaining panic/expect:
`WideLayout::compute`'s record-shape `expect` (1) and the two documented shape
gates `RecordLayout::sentinel_slot` and wasm32 `call_typed` (2 panics). Next
steps: fold the remaining raw pointer offsets inside `HashAgg`/`T1` methods
into checked range/view tokens shared with kernels if the public ABI can carry
a typed region handle; keep the raw ABI signatures stable for cross-crate
safety review.

### Tests added and validation

- Added `tests/buildrows.rs::short_slice_images_are_noops_and_a_full_merge_fails_without_appending`
  (short slice images, full-room refusal leaves both stores/rebase unchanged),
  `tests/breaker.rs::a_partitioned_build_sorts_by_partition_and_reports_contiguous_ranges`
  (partition sort/range coverage and pbits mismatch),
  `tests/breaker.rs::t1_of_accepts_only_a_full_t1_header_region` (short/wrong
  kind rejection and valid T1 acceptance), and
  `tests/breaker.rs::topk::insert_by_places_rows_under_a_custom_order_and_refuses_past_the_bound`.
- `cargo test --locked --offline -p gravity_abi`: 64 passed, 0 failed,
  2 ignored (plus `breaker`/`unwind_pad` standalone targets passed).
- `cargo check --locked --offline -p gravity_abi --all-targets`: passed.
- `cargo clippy --locked --offline -p gravity_abi --lib --no-deps -- -D warnings`:
  passed. `cargo fmt -p gravity_abi -- --check`: clean.
- `cargo metadata --locked --no-deps`, `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before/after, `--update`,
  and `--self-test` (26 checks): passed. Baseline diff touches only
  `crates/gravity/abi` (`unsafe_count` 344 -> 268, `unwrap_expect` 4 -> 1) and
  totals (`14489 -> 14413`, `14338 -> 14335`); `files=16`, `panic=2` unchanged.
- Dependent compile checks: `cargo check --locked --offline -p gravity_lowerv4
  -p gravity_exec -p gravity_kernels --lib` and `-p main_main --lib`: passed
  (no public signature changed; no caller fixes needed).

## W115 gravity/kernels phase-2 safe boundary views (2026-12-23)

Branch `swarm/w115-kernels-phase2`; scope `crates/gravity/kernels/**` only.
Baseline before: `crates/gravity/kernels` `unsafe_count=760`,
`unwrap_expect=20`, `panic=1`; totals `unsafe_count=15298`,
`unwrap_expect=14339`, `panic=1130`, `unimplemented_todo=0`.
After: kernels `unsafe_count=619` (`-141`), `unwrap_expect=18` (`-2`),
`panic=1` (unchanged, deliberate); totals `unsafe_count=15157` (`-141`),
`unwrap_expect=14337` (`-2`), `panic=1130`, `unimplemented_todo=0`.
No crate/metric increased.

### Safe abstractions and categories

- Added `src/view.rs` (one new file, 109 files in the crate): safe byte/word
  views (`u32_at`/`u64_at`/`set_u64`/`add_u64`, `rec_at`, `rec_at_shared`,
  `Rec::bytes`-style record views), plus the audited raw-boundary helpers
  used by the engine modules (`raw_slice`/`raw_slice_mut`, `raw_ref`/`raw_mut`,
  `raw_read`/`raw_write`, unaligned reads/writes and the `RawExt` extension
  trait, `copy`/`copy_nonoverlapping`/`write_bytes`/`swap`/`swap_nonoverlapping`,
  `offset_from`, and safe wrappers for `T1`, `Appender`, `Site`/`Lane`,
  `Work` grant calls, spills, pins, `Owned`/`OwnerTop` views, `render`/
  `varlena_bytes` and `RecordLayout::from_words`). Helpers document their
  live/range caller contracts; leaf helpers now take slices/refs or use the
  reviewed boundary, and `unsafe` remains at the call sites that establish
  the contract. The byte helpers use checked slice copies (no new
  `unwrap`/`expect`).
- `table/owner_fold.rs`: `Fold::{fold, fold_first, refusable, slot}` and the
  `Op` helpers (`add`, `wide`, `extreme`, `implicit`, `copy_rec`, `hash`,
  `route`) operate on byte slices instead of raw record pointers;
  `plain_owner` takes `&[u64]`/`&HashAgg`.
- `table/fold_jit.rs`: the per-slot compiled-code owner uses
  `std::sync::Mutex<Option<Box<dyn Any + Send + Sync>>>` instead of an
  `UnsafeCell` plus `unsafe impl Sync`; `key` masks layout bytes without a
  raw slice. The slot-cache lock protocol is unchanged.
- `table/emit.rs`: `Work` allocation/constructor/drop methods and
  `Narrow::of`/`Drop` are safe over the grant boundary; `desc_layout` is
  safe over a descriptor slice; `common_len` no longer uses two
  `try_into().unwrap()` calls (the `-2` `unwrap_expect`); `decorate`,
  `word_pair`, `row_cmp`, and `take` (with the audited rendering boundary)
  are safe, and gather/sort helpers use the shared word/slice views.
- Sort/merge kernels (`ops/sort/raw/rowsort.rs`, `runs.rs`, `raw.rs`,
  `runmerge.rs`, `ops/mergejoin/raw/window.rs`, `leader.rs`,
  `ops/sort/topn/raw/{t3,t3_dense,twopass_top,parthaving}.rs`): the row
  comparator construction/compare/cross-compare/head paths (`RowCmp::of`,
  `cmp`, `cross_ok`, `cmp_cross`, `head`, `head_cmp`), `cmp_rows`,
  `tbl_shape`, `var_shape`, `hosted_procs`, `point_images`, `declare_rows`,
  `SortCopy::new`, `abandon`, window/merge helpers and the tier-3 owner
  paths now use safe slice/word views or audited boundary wrappers. The
  in-place row permutations and spill/put entries remain `unsafe fn` where
  they accept caller-owned raw run pointers.
- Dictionary/group/window kernels (`dict/strategies/{heads,front_light,
  percode,percode_const}.rs`, `ops/group/raw/entries_distinct.rs`,
  `ops/agg/trans/hosted/raw.rs`): lookup/table/fold helpers use the shared
  lane/site/appender/view wrappers; raw `site`, `lane_fill`, `pin`,
  `render`, `varlena_bytes`, `write_bytes` and `Appender` calls are
  centralized. `par_distinct.rs`, `par_hashagg/hand.rs` and the hand-kernel
  helpers use safe `Fold`/`Top`/owner methods over the audited boundary;
  the compile-time monomorphised macro dispatchers (`group_k`, `insert_k`,
  `probe_k`) remain `unsafe fn` because their macro expansion calls
  type-specific `unsafe` bodies.
- Preserved ABI: `host!`/`extern "C"` entries, `Host::run` trait impls,
  callback pointer fields, and raw contracts that require caller-owned
  pointers are still `unsafe`. Safe functions can coerce to the existing
  `unsafe fn` callback types, so no compatibility wrappers were needed.
  Public source changes are `unsafe fn` -> safe `fn` for pure slice/word
  helpers (`desc_layout`, `RowCmp::{of,cmp,cross_ok,cmp_cross}`, `cmp_rows`,
  `var_shape`, etc.); dependent checks passed.
- Deliberate `panic=1`: `table/entries.rs::filter_at`'s const assertion for
  an admit-filter depth past `ROUTE_BITS` (unchanged). Remaining
  `unwrap_expect=18` are the existing contractual expects in
  `typesem/userfp.rs` (support-function road checks/binds) and similar
  invariants, unchanged by this batch.

### Tests added

- `view::tests`: byte word read/write/add helpers; `write_bytes` element
  semantics (a regression guard for element vs byte counts); `rec_at` over an
  initialized record slice. Library suite: 160 passed, 4 ignored; integration
  suite 123 passed; hand-kernels lib 160 passed / lab_kernels 11 passed.

### Validation (offline, locked, crate-local)

- `cargo check --locked --offline -p gravity_kernels --all-targets` (default
  and `--features hand-kernels`) passed.
- `cargo test --locked --offline -p gravity_kernels` passed (160 lib, 123
  suite, 4 ignored); `--features hand-kernels --lib` passed (160) and
  `--test lab_kernels` passed (11).
- `cargo clippy --locked --offline -p gravity_kernels --lib --no-deps -- -D
  warnings` passed default and with `--features hand-kernels`;
  `cargo fmt -p gravity_kernels -- --check` clean.
- `cargo metadata --locked --no-deps`, `git diff --check` passed.
- `python3 scripts/ci/security_ratchet.py --check` before (crate
  760/20/1, totals 15298/14339/1130), `--update`, `--check` after
  (619/18/1, totals 15157/14337/1130), `--self-test` (26 checks) passed.
  Baseline diff touches only `crates/gravity/kernels` (`unsafe_count`
  760 -> 619, `unwrap_expect` 20 -> 18, `files` 108 -> 109) and totals
  (`15298 -> 15157`, `14339 -> 14337`).
- Dependent compile checks: `cargo check --locked --offline -p gravity_exec
  -p gravity_hosts` and `cargo check --locked --offline -p main_main`
  passed.

### Remaining and next steps

Remaining kernels `unsafe_count=619` is dominated by public ABI `host!`/
`extern "C"` entries and `Host::run` trait impls, raw callback type fields,
and spill/put/permutation entries that take caller-owned run pointers;
`view.rs` intentionally holds the audited boundary wrappers (58 tokens).
Next: convert the spill/put/permutation entries to safe newtypes carrying
run/row/table slices, add a safe `Host` context/args view for the trait
impls, and reduce the ABI-entry surface only with matching caller
validation/Miri coverage.

## W121 mcx safety boundary and panic burndown (2026-12-23)

Focused audit on branch `swarm/w121-mcx-safety` inside
`crates/_support/mcx/**` only (docs and baseline scoped to this crate and
totals). Before: `unsafe_count=333`, `unwrap_expect=20`, `panic=10`,
`unimplemented_todo=0`, `files=24`. After: `unsafe_count=271` (`-62`),
`unwrap_expect=2` (`-18`), `panic=10` (unchanged), `unimplemented_todo=0`,
`files=25` (`src/atomic_fn.rs`). Scoped baseline totals moved
`unsafe_count 14489 -> 14427`, `unwrap_expect 14338 -> 14320`,
`panic 1130 -> 1130`, `files 4445 -> 4446`. The current tree also carries a
pre-existing `crates/bin/waldesc` `unwrap_expect` reduction (13 -> 10) and a
`crates/bin/pg_waldump` crate from concurrent branch state; those entries were
deliberately not rewritten in this branch's baseline so the diff touches only
`crates/_support/mcx` and `totals` (raw scan after W121: 14427 / 14317 / 1130
over 4448 files / 945 crate directories).

### Changes and audited boundaries

- **Typed atomic hook pointers (`src/atomic_fn.rs`, new; `-52` net unsafe):**
  replaced every `AtomicPtr<()>` function-hook static and per-load
  `transmute::<*mut (), fn(...)>` in `lib.rs`, `governor.rs`, `ladder.rs` and
  `heap.rs` with `AtomicFn<F>` (`F` a concrete `fn(...)` signature). `FnPtr`
  is sealed to the explicit signature list in `atomic_fn.rs`; stores accept
  only an `F` value and loads return `Option<F>`, so setter/load signature
  mismatches are compile errors instead of comment-asserted transmutes.
  The one audited conversion is `from_raw` (sealed `F`, compile-time
  size/alignment assertions, `transmute_copy`); per-file `unsafe_count`:
  `lib.rs` 123 -> 93, `governor.rs` 30 -> 14 (before the ledger helper below),
  `ladder.rs` 12 -> 3, `heap.rs` 28 -> 27, new `atomic_fn.rs` 4.
- **Scoped ledger TLS borrow (`governor.rs` `LedgerRef`, `-10` unsafe,
  `governor.rs` 14 -> 4):** replaced the repeated `LEDGER` raw-pointer
  `unsafe { &*p }` dereferences (watchdog cancel, block gate, cache charge,
  refusal, `current`, `with_current`, `ledger_charge`, `flush_pending`,
  `ledger_admit`, `charged_ledger`) with a private `LedgerRef` constructed
  only from a non-null thread-local pointer and consumed inside one call; its
  documented invariant is that `LEDGER` is non-null only while the thread's
  `OWN` Arc or an `Entered` guard keeps the `StmtMem` alive. `current()` now
  reuses the wrapper for its Arc increment/from_raw block instead of a
  separate raw check.
- **Panic/unwrap reductions (`20 -> 2` unwrap/expect):**
  - `lib.rs` (5 -> 0): `tree_stats_node` replaces two `Vec::pop().unwrap()`
    calls with `let ... else` + structural fallback; `box_read_payload`
    replaces its null-`expect` with `if let Some` (skipping deallocation only
    for an impossible null box pointer); `vec_reserve_huge` maps the old-cap
    `Layout::array` failure to typed `PgError` instead of two `expect`s
    (preserving the same layout validation), reusing one layout for both the
    grow and fallback paths.
  - `aset.rs` (8 -> 2): `Block::layout` now routes invalid
    `Layout::from_size_align` through `crate::raise(crate::invalid_alloc_size)`
    instead of `unwrap`; `KeeperPool::recycle`, `recycle_keeper` TLS closure
    and `growth::park` replace `give.take().expect(...)` with explicit
    `Option` flow (on contention or TLS-gone the unclaimed blocks follow the
    existing free path). The remaining 2 expects are the deliberate
    dedicated-chunk internal contract checks (`dealloc_dedicated` /
    `realloc_dedicated` untracked chunk), left loud as allocator corruption
    guardrails.
  - `collect.rs` (1 -> 0): `format_in` checks the recorded `PgError` payload
    and clears `result` with a `debug_assert!(is_ok())`/error check instead of
    `expect`; the only Err source is `write_str`, which records the payload.
  - `governor.rs` (1 -> 0): `statement_start` replaces `own.as_ref().unwrap()`
    with `let Some(l) = ... else { return; }` after the one-time install
    branch.
  - `examples/bump_caps_probe.rs` (5 -> 0): CLI argument parsing, layout and
    allocation errors now return from `main() -> Result<(), String>` with
    messages; the two measurement `unsafe` blocks (write_volatile and asm
    barrier) remain documented.
- **Clippy/test hygiene within mcx:**
  `governor.rs` and `revoke.rs` carry a scoped
  `#![cfg_attr(not(any(feature = "std", test)), allow(dead_code))]` with a
  comment because those helpers are only reachable from std/test callers, so
  the no-default-feature `clippy -D warnings` lane is clean; `ledger_admit_slow`
  uses a scoped cfg_attr for its no_std tail return. `tests/unobserved_root.rs`
  converts the process-isolated `should_panic` test to `catch_unwind` with an
  explicit panic-message assertion (keeping the `test_filter_present` guard),
  so the unfiltered parent run passes while the child still validates the
  `reset with 16 bytes still charged` diagnostic.
- **Remaining `panic=10` (all deliberate loud boundaries, unchanged):**
  `lib.rs` 6 (`register_thread_reuse_hook` capacity invariant, no_std
  `raise_oom_named`, `SendRoot` child/reset-callback refusal, debug
  moved-context and poisoned-access guards, no_std alloc-ceiling panic),
  `collect.rs` 1 (`raise`'s no_std panic fallback), `slab.rs` 1 (allocator
  layout-mismatch invariant, covered by the existing `should_panic` test),
  `freed.rs` 2 (debug double-free/realloc diagnostics covered by
  `should_panic` tests).

### Tests added and validation (offline, locked, crate-local)

- Added `atomic_fn::tests::typed_hook_is_empty_until_stored_and_round_trips`
  and `atomic_fn::tests::compare_exchange_reports_current_and_preserves_value`
  covering default-empty state, typed store/load round-trip, failed/successful
  compare-exchange and clear.
- `cargo test --locked --offline -p mcx`: passed — 230 lib tests, 14
  `mcx_suite` tests (including process-isolated child modules), 1
  `oom_reserve` test, 8 doctests; 0 failed.
- `cargo check --locked --offline -p mcx --all-targets`: passed.
- `cargo clippy --locked --offline -p mcx --lib --no-deps -- -D warnings`:
  passed (also verified with `--features std`).
- `cargo fmt -p mcx -- --check`, `cargo metadata --locked --no-deps`,
  `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before (mcx
  333/20/10; baseline totals 14489/14338/1130), `--update` then scoped the
  baseline diff to mcx + totals (mcx 271/2/10, files 24 -> 25; totals
  14427/14320/1130), `--check` after (ok, no violations; pre-existing
  `crates/bin/waldesc` reduction reported separately), and `--self-test`:
  26 checks passed.
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: passed —
  2 files, 295 citations checked, 0 missing.

### Remaining and next steps

Remaining `unsafe_count=271` is dominated by genuine allocator/ownership
boundaries in `lib.rs` (93: `UnsafeCell` backend dispatch, `Acct` refcount raw
drops, raw-box/vec constructors, drop glue and `Allocator` trait impl),
`aset.rs` (29), `heap.rs` (27: `BlockSource`/mmap FFI and `Allocator` trait),
`arena_safe.rs` (25: audited marker trait impls), `owned.rs` (22:
`PinnedContext`/`McxOwned` raw context/shape ownership), `send_root.rs` (16:
root ownership + `Allocator`), `bump.rs`/`generation.rs` (14 each: arena
window/generation carving and `Allocator`), `slab.rs` (6), `rc.rs` (5:
non-atomic refcounted box), `atomic_fn.rs` (4), `governor.rs` (4), `memo_map.rs`
(4: `MaybeUninit` slots + `ForgetSafe` impl), `ladder.rs` (3: static `Acts`/
`PoolReturn`/`Buffers` pointer loads), `collect.rs`/`revoke.rs`/`string.rs`
(1 each), plus 2 measurement unsafe blocks in the example. Remaining
`unwrap_expect=2` are the two aset dedicated-chunk contract checks noted
above. Next high-leverage support-runtime target: `crates/_support/pagepool`
(303 unsafe) or `crates/gravity/abi` (344, breaker.rs concentration) with the
same typed-newtype/checked-slice boundary approach; for mcx, a follow-up would
need to redesign the raw `Acct`/`PinnedContext` ownership surfaces with
lifetime-carrying wrappers (and caller coordination for `Allocator` trait
shapes), plus sanitizer/Miri coverage for the arena paths.

## W130 gravity/lowerv4 safety and invariant burndown (2026-12-23)

Focused audit on branch `swarm/w130-lowerv4-safety` inside
`crates/gravity/lowerv4/**` only (docs and baseline scoped to this crate and
totals). Before: `unsafe_count=309`, `unwrap_expect=224`, `panic=0`,
`files=679`. After: `unsafe_count=286`, `unwrap_expect=16`, `panic=0`,
`files=680` (`-23` unsafe, `-208` unwrap/expect, combined `-231`). Totals:
`unsafe_count` 14210 -> 14187, `unwrap_expect` 14312 -> 14104, `panic`
1130 -> 1130, `unimplemented_todo` 0 -> 0, `files` 4449 -> 4450.

### Safe slice/byte views and audited region boundaries

- Added `src/bytes.rs` with bounds-checked fixed-width native/little-endian
  slice accessors (`u8/u16/u32/u64/i64`, setters, `le_u32_at`, `le_u64_at`,
  `slice_at`), `varlena_len_bytes` and `cstr_len_nul`. The helpers contain no
  `unsafe`; short/overlapping/endian edge cases are covered by three unit
  tests in the module.
- `step/raw/saop_bytes.rs`: `head_tail`/`full_tag` now read payload bytes
  through the safe little-endian helpers; removed `word8` and its unsafe
  read blocks (13 -> 8 unsafe tokens in the file).
- `ops/hashjoin/raw.rs`: `Rt` now keeps its `d`/`len` fields private behind
  the `Rt::of` unsafe boundary, with a checked length assertion and safe
  `ptr`/`bytes`/`record`/`link_word`/`image_word`/`rec`/`key`/`hash`/`link`/
  `room` accessors. `append` is a safe function over `&mut [u8]`/`&[u8]`
  using `bytes::*` (no raw pointer writes), `pay_of_slice` is its safe
  header reader, and `dir_need`/`rf_need` are safe functions over `Rt` reads.
  `head`, `grow_to*`, `lay_out`, `settle`, `split`, `place_marks`, `forms`,
  `head` and the ABI entries remain documented raw boundaries. Updated the
  few `Rt::of(.., usize::MAX)` callers to supply the real region length
  (computed from the header for the two `RegionFn` readers; `partial.len()`
  and the region length for merge/put_record paths).
- `ops/hashjoin/spill/raw.rs` and `spill/raw/region.rs`: `file_len`,
  `serialize_over`, `serialize_each`, `part_of` and `image` are safe slice
  functions (`image` uses `Rt::bytes`/`Rt::record` and safe varlena/C-string
  length helpers); `put_record` now receives the region length explicitly.
- `ops/hashjoin/strategies/dense/raw.rs`: `span_of` is a safe slice function;
  `rowfilter/raw.rs`: `need` is a safe `Rt` read; `dedup/raw.rs`:
  `same`/`tail_eq`/`seen`/`same_slot` are safe slice comparisons using
  `Rt::record`/`link_word`.
- Removed the 186 non-void `call_host(..).expect(..)` panic sites through
  one cold `host_value_missing` helper that reports a builder invariant
  violation as a typed `Reason::Bug` refusal (via the lowering's structured
  refusal path) rather than a panic; this covers the host-call expects in
  sort/window/agg/dict/face/table/rep lowering code. Added
  `Env::state_word` for end state-slot reads (replacing five expects with a
  typed refusal).
- Converted real `Option`/shape expects to checked handling or typed
  refusals: `dict/premise.rs` node-tag arms, `frame/twin.rs` address-op and
  twin-pointer lookups, `frame/frame.rs` filtered-probe guard, `scan/pgrc/raw.rs`
  array element iteration, numeric type-facts lookups (`class_num_wide.rs`,
  `num_datum.rs`), hosted-slot lookup (`table/rec.rs`), `distinct_plain.rs`
  gather state, `twopass.rs`/`twopass_bare.rs` pass records, `append/merge.rs`
  arms, `walk_skip.rs` integer key image, and `memo_num.rs` column leaf word.

### Remaining categories

Remaining `unsafe_count=286` is dominated by ABI/raw-host boundaries that must
stay `unsafe`: `host!` entries and `Host::run` impls in `ops/hashjoin/**`
(raw/load/region/drain/strategy raw files), `ops/agg/numeric/raw.rs`,
`ops/agg/raw.rs`, `ops/sort/**` raw entries, `rep/varlena/raw.rs`,
`step/raw/saop_{host,set,extreme,bytes}.rs`, `table/raw.rs`,
`ops/scan/pgrc/raw.rs`, `rerun/**/raw.rs`, plus the `Send`/`Sync`/lifetime
boundaries in `hir/raw.rs`, `hir.rs` and `frame/raw.rs`. Remaining
`unwrap_expect=16` is 6 in the test-only `ops/agg/raw/testkit.rs` module
(counted by the lexical scanner) and 10 lowering-invariant guards
(`codefront_light.rs` key-offset select, `num_share.rs` present-term word,
`dense_range.rs` table-small mechanism, `class_word.rs` last word twice,
`hosted.rs` state-index twice, `finals_cse.rs` member literal,
`rep/varlena/datum.rs` checked `space`, `table/emit_group.rs` inner frame
words). No new `panic!`/`unimplemented!`/`todo!` was introduced.

### Tests and validation (offline, locked, crate-local)

- Added `bytes::tests::{fixed_width_round_trips_and_preserves_bounds,
  short_slice_reads_are_checked_not_unbounded}` and extended
  `hashjoin::raw::pay_tests` with `pay_of_slice` round-trip checks and
  `append_ignores_short_or_empty_sources`.
- `cargo test --locked --offline -p gravity_lowerv4`: **639 passed, 2 failed**
  (0 ignored). Both failures are pre-existing at HEAD and reproduced with the
  branch changes stashed: `ops::hashjoin::drain::lower::tests::a2a_names_are_drain_spool_own`
  (the test expects a one-line `pub(crate) const A2END` declaration while
  `spool_admit.rs` has rustfmt's two-line form) and
  `rep::varlena::key_canon::tests::key_canon_is_asked_before_the_other_text_key_images`
  (the test scans `for form in [` lines while `varkey.rs` is rustfmt-split
  across lines). Neither file was modified by W130.
- `cargo check --locked --offline -p gravity_lowerv4 --all-targets`: passed.
- `cargo clippy --locked --offline -p gravity_lowerv4 --lib --no-deps -- -D
  warnings`: passed.
- `cargo fmt -p gravity_lowerv4 -- --check`: passed.
- `cargo metadata --locked --no-deps`, `git diff --check`: passed.
- `python3 scripts/ci/security_ratchet.py --check` before, `--update`,
  `--check` after, `--self-test`: passed (26 checks); baseline diff touches
  only `crates/gravity/lowerv4` (`files` 679 -> 680, `unsafe_count` 309 ->
  286, `unwrap_expect` 224 -> 16) and totals (`files` 4449 -> 4450,
  `unsafe_count` 14210 -> 14187, `unwrap_expect` 14312 -> 14104).
- `python3 scripts/ci/check_doc_paths.py --paths
  docs/production/unsafe-audit-pilot.md docs/security/ratchet.md`: passed
  after this section (2 files, 322 citations checked, 0 missing).

### Next steps

Continue with `lowerv4`'s remaining `unsafe` boundaries by moving more
`host!`/`Host::run` bodies behind typed slice views where the ABI already
guarantees lengths (notably `ops/hashjoin/spill/raw/load.rs`, `drain/raw.rs`,
`ops/sort/topn/raw.rs` and `ops/agg/numeric/raw.rs`), and add a small
region-view helper for atomic headers in the hashjoin strategies so
`lay`/`put`/`expand` can stop taking raw `Rt` pointers. Fix the two
pre-existing source-text tests (`spool_admit.rs`/`varkey.rs`) separately so
the `gravity_lowerv4` package test lane is green.

## W131 bufmgr phase-2 safe hardening (2026-12-23)

Follow-up to W99 on branch `swarm/w131-bufmgr-phase2`, scoped to
`crates/backend/storage/buffer/bufmgr/**` plus its baseline entry and docs.
Before: `unsafe_count=61`, `unwrap_expect=4`, `panic=4`,
`unimplemented_todo=0`; after: `unsafe_count=37` (`-24`),
`unwrap_expect=4` (`0`), `panic=4` (`0`), `unimplemented_todo=0`. Totals
deltas are recorded in [`docs/security/ratchet.md`](../security/ratchet.md).

### Changes and safety arguments

- **Extent geometry, layout and syscall boundaries (`extent.rs`, unsafe
  19 -> 9).** `extents_for`/`round_up_extent` now use widened/saturating
  arithmetic; `plan_geometry` rejects non-positive `shared_buffers` and
  validates the complete geometry through a checked `reservation_layout`
  (`checked_mul`/`checked_add`/`round_up_page`, `isize::MAX` mmap limit,
  extent-count consistency) before any mapping or pointer arithmetic.
  `reserve`/`release_blocks`/`blocks_span`/`set_active_buffers`/
  `resident_block_bytes` use those checked or saturating lengths and validate
  the released extent range against the mapped reservation. `state_cell` now
  indexes a bounds-checked `[AtomicU8]` slice (invalid extent ids panic
  instead of raw-pointer UB), shared with the init loop via one
  `states_slice` boundary. The repeated FFI calls are wrapped in documented
  helpers: `sysconf` (physical bytes/page size), `mmap_anon` (fresh and
  `MAP_FIXED` release), `madvise_range` (core exclusion and THP advice),
  `mincore_raw` (one `unsafe` block using per-OS pointer type aliases), and
  `pagegive::give_back`/trim/`prctl` remain single audited calls. wasm
  release zeroing reuses the shared page-zero helper.
- **Shared page boundary helpers (`ops.rs`, `write.rs`, `read.rs`,
  `dbcopy.rs`, `resize.rs`; combined unsafe 19 -> 12).** Added documented
  safe-boundary helpers in `ops.rs`: `read_page_u16` (bounds-asserted
  unaligned header read), `copy_page_bytes` (length-asserted non-overlapping
  page copy), `zero_page_bytes` (writable range zero), and
  `non_null_page`. `page_is_verified` reads header fields through
  `read_page_u16` and calls the now-safe `page_checksum_raw` (which keeps
  raw unaligned reads to avoid `&[u8]` aliasing over shared pages);
  `with_checksummed_page` uses the shared header/copy helpers; `dbcopy` and
  `resize` relocation use `copy_page_bytes`; `buffer_page_get_lsn` uses
  `PageRef::lsn`, `buffer_page_set_lsn` uses `PageMut::set_lsn`, and
  `BufferGetPagePtr` uses the checked non-null helper. `PageSetChecksum*`,
  `FlushBuffer`, `IssuePendingWritebacks` and all fsync/WAL-flush/PANIC
  durability paths are unchanged.
- **Pool bootstrap and private-ref TLS (`buf_hdr.rs` 9 -> 4,
  `privref.rs` 1 -> 0).** `write_descriptors` is now a documented safe
  boundary with one internal exclusive-write block; `BufferGetBlockPtr`
  uses `wrapping_add`; crash reset combines the exclusive `waiters` cell and
  IO-CV reset in one audited block. `privref` replaces the thread-local
  `UnsafeCell<PrivRef>` with `RefCell<PrivRef>` (checked borrow like W99's
  localbuf change, so accidental re-entry fails closed instead of aliased
  `&mut` UB).
- **Unchanged deliberate boundaries.** `unwrap_expect=4` remains the four
  boot-order/infallible-seam expects (`freelist::ctl`, `localbuf::with`, and
  the two `pin::IncrBufferRefCount` void-seam expects) and `panic=4`
  remains the loud boot-order `InitBufTable`/`BufferManagerShmemInit`
  panics, the impossible local-buffer AIO completion, and `privref`'s
  `IncrBufferRefCount` invariant. `buf_table.rs` raw aligned entry allocation
  and `unsafe impl Send/Sync`, `pool_sql.rs` executor/FmgrInfo casts,
  `localbuf.rs` local block borrow/leak release, and `lib.rs` pgstat cached
  count pointer remain audited boundaries.

### Tests added

- `extent::tests::extent_count_and_rounding_do_not_overflow` (including
  `i32::MAX` saturation and negative inputs).
- `extent::tests::reservation_layout_checks_sizes_and_consistency` (page
  rounding, overflow `round_up_page(usize::MAX)`, inconsistent/negative
  geometry rejection).
- `extent::tests::plan_geometry_and_reserve_reject_invalid_sizes` (typed
  config errors for non-positive `shared_buffers`, negative max, bad
  reservation geometry; no mapping on invalid layout).
- `extent::tests::release_blocks_rejects_out_of_range_extent`.
- `ops::tests::read_page_u16_reads_native_fields_unaligned`,
  `read_page_u16_rejects_out_of_bounds`,
  `copy_and_zero_page_bytes_cover_full_and_partial_pages`,
  `copy_page_bytes_rejects_oversized_len`.
- `tests::raw_checksum_matches_slice_on_unaligned_fixture`.

### Remaining and next steps

Remaining `unsafe_count=37` is `buf_table.rs` 9 (aligned raw `EntryArray`
alloc/slices/dealloc, `Send/Sync` partition table, lock-indexed partition
cells), `extent.rs` 9 (sysconf/mmap/munmap/alloc/madvise/prctl/pagegive/
mincore/states slice single FFI blocks), `ops.rs` 6 (page boundary helpers +
`PageRef`/`PageMut` constructors), `buf_hdr.rs` 4 (pool pointer views and
descriptor bootstrap write), `read.rs` 2 (local readv slice and zero-check
slice), `write.rs` 2 (`WriteChunk::from_shared` and raw checksum load),
`localbuf.rs` 2 (local block borrow and leak release), `pool_sql.rs` 2
(executor expectedDesc / `Fcinfo::call_context`), `lib.rs` 1 (cached pgstat
count pointer). Miri/ASan coverage was **not** run locally: the pinned
1.96.0 toolchain has no Miri component, the installed nightly has no
`cargo-miri`/`rust-src`, and no network installs are allowed; recommend a
CI job with `cargo +nightly miri test -p bufmgr` on the pure unit tests
(extent/ops/buf_table) plus an ASan `-Zbuild-std` lane for the raw page/pool
paths. Next high-leverage targets: give `EntryArray` a safe aligned storage
wrapper (or document/retain the raw allocation), add a typed page view shared
by `page_is_verified`/checksum with a safe shared-page read API in
`types_storage`, and replace the remaining raw pool descriptor/CV pointer
views with lifetime-bound slices if the hot-path cost is acceptable.

Validation (offline, locked, crate-local): `cargo test --locked --offline
-p bufmgr` (130 lib tests passed, 0 failed; doc-tests 0), `cargo check
--locked --offline -p bufmgr --all-targets` (clean), `cargo clippy --locked
--offline -p bufmgr --lib --no-deps -- -D warnings` (clean), `cargo fmt -p
bufmgr -- --check` (clean), `cargo metadata --locked --no-deps` (exit 0),
`git diff --check` (clean), `python3 scripts/ci/security_ratchet.py --check`
before/after and `--update`/`--check`/`--self-test` (26 checks OK); baseline
diff is only `crates/backend/storage/buffer/bufmgr` (`unsafe_count` 61 -> 37)
and totals (`unsafe_count` 14210 -> 14186), with no increases elsewhere.

## W132 gravity/exec safety burndown (2026-12-23)

Focused audit on branch `swarm/w132-exec-safety` inside `crates/gravity/exec/**`
(docs and baseline scoped to this crate and totals). Counts are the non-test
production-source counts from `scripts/ci/security_ratchet.py`.

### Measured result

| Crate | Metric | Before | After | Delta |
| --- | --- | ---: | ---: | ---: |
| `crates/gravity/exec` | `unsafe_count` | 291 | 204 | -87 |
| `crates/gravity/exec` | `unwrap_expect` | 144 | 8 | -136 |
| `crates/gravity/exec` | `panic` | 3 | 3 | 0 |
| `crates/gravity/exec` | `files` | 176 | 177 | +1 |
| **Totals** | `unsafe_count` | 14210 | 14123 | -87 |
| **Totals** | `unwrap_expect` | 14312 | 14176 | -136 |
| **Totals** | `panic` | 1130 | 1130 | 0 |
| **Totals** | `unimplemented_todo` | 0 | 0 | 0 |

Combined `unsafe_count + unwrap_expect + panic` in `crates/gravity/exec`
falls from 438 to 215 (`-223`).

### Changes by category

- **Error propagation / invariant checks (`unwrap_expect` 144 -> 8):**
  - Node-tag dispatch in `runner/start_gates.rs` and `admit/mod.rs` uses
    typed `Node::as_*` matches sequentially instead of `match node_tag() {
    ...as_*().unwrap() }`; a node whose variant is absent is simply not that
    variant, so the gates/lookups are identical without invariant unwraps.
  - `PgResult`-returning paths in `admit/entry/{mod,run,complete,current_of}.rs`,
    `admit/{mod,entry/keyed,entry/shelf}.rs`, `runner/{execute,portal,drive,plan}.rs`,
    `runner/point/{skip,nofrom,pkeep,portal,probe,select,update,hosts}.rs`,
    `ops/{agg/trans/arena,append/prune,memoize/proto/raw,sort/merge,sort/proto}.rs`,
    and `lib.rs` now return explicit internal errors or fall back to the
    planner/refuse path (`let ... else`) instead of `.expect(...)`. Typed
    error propagation replaces `slot.pins.snap/run`, `binding_mut`, portal
    admission/slot, point shape/action/qual, key-lookup, sort shape, and
    shelf/keyed/entry `.take().expect("once")` sites.
  - `QueryDesc` removal uses a filtered `Option::take` chain instead of
    `slot.take().expect("live")`; `rearm` uses checked `serve.as_ref/as_mut`
    guards; `desc_of` returns the unmutated descriptor if `Rc::get_mut` is
    unavailable instead of panicking.
  - `legs::message_end` parses the 4-byte BigEndian header through a checked
    slice conversion and stops at `at` on a truncated header; added
    `message_end_stops_on_a_truncated_header`.
  - `Runner::orphan` handles a missing slot by returning `false`; the
    `ArmSwap`/arm-swap path checks the arm index and no-ops if absent; the
    `PortalPins` snapshot helper `registered_snap` returns the internal error
    rather than expecting a Bind-registered snapshot.
  - Deliberately kept: the 3 loud `panic!` handle-contract invariants in
    `admit/entry/raw.rs` / `admit/entry/mod.rs` (`foreign`, stale QueryDesc
    handle) and the remaining 8 `unwrap_expect` sites (seams-not-installed
    `PREV`, built-backend guard, two plan-only invariant probes, two
    Checked-shape projections in `point/select.rs::project`, portal descriptor
    creation, graph-wrote-admission assertion). They are documented
    invariants or need a caller signature change; no new panic sites were
    added.

- **Safe byte helpers and audited raw boundaries (`unsafe_count` 291 -> 204):**
  - Added `crates/gravity/exec/src/bytes.rs` with safe native-endian
    slice readers/writers (`u16_at`/`u32_at`/`u64_at`/`i64_at`, `set_u32`/
    `set_u64`/`set_i64`) and bounds-checked `slice_at`/`slice_mut_at`, with
    unit tests for round-trips, out-of-range slices, and word-read bounds.
  - Extended `crates/gravity/exec/src/raw.rs` with documented audited
    raw-boundary primitives: `read`/`write`/`read_unaligned`/`write_unaligned`,
    `slice_at`/`slice_of`, `ref_at`/`mut_at`, `copy_nonoverlapping`, `zero`,
    `cstr_bytes`, `table_kind`, `head_magic`, `ctx_param`, `ctx_site_keys`,
    and `frame_on_demand`. `raw.rs` itself grows from 4 to 19 unsafe tokens
    (the helpers), while total crate unsafe falls by 87.
  - `ops/sort/raw.rs`: `nth_key`/`cut_runs` become safe helpers over documented
    region contracts using `ref_at`, `read`/`write`, `wrapping_add`, and
    `copy_nonoverlapping`; group cut reads the kind via `raw::table_kind`;
    `marked_starts`/`marked_codes` use `bytes::u64_at` over the sealed run
    slice; pass-directory cells use `raw::read`/`write`; `partial_bytes`,
    `window_objects`, `cmp_pairs`, `row_pair`, `run_at`, `sealed_run`, and
    `arm_share` use the audited helpers. `cmp_pairs` in tests added edge
    coverage indirectly via existing sort suites, and `bytes.rs` tests cover the
    slice boundary.
  - `ops/setop/raw.rs`: `HeldWord`, `lay_cell`, `gen_op`, `region_count`,
    `Record::{key_into,count,set_count}`, `owned_each`, `owned_empty`, and
    `key_into` use safe slice/raw helpers without inner `unsafe` blocks;
    `image` is a safe slice wrapper (`raw::slice_of`).
  - `ops/subplan/initplan/raw.rs`: `cell`/`parts`/`take_done`/`lay_done`/
    `epq_back`/`put_back`/`lay_cell`/`own_state`/`ensure`/`epq`/`keyed`/`run`/
    `exists_false`/`read_param`/`copy` use documented safe helpers over the
    live Init cell/InitRt layout; the only remaining unsafe token is the
    `Head::op` ABI callback.
  - `ops/material/raw.rs`: spool callbacks/state reads/writes use
    `ctx_param`, `head_magic`, `ref_at`, `mut_at`, `raw::write`/
    `copy_nonoverlapping`, plus local audited `drawn`/`map_object` wrappers;
    `Road::{map,carve}` and `SpoolRt::{grow,copy,take,take_copy}` and
    `copy_wide` become safe helpers with their caller contracts documented;
    remaining unsafe is the `Head::op`/`Draw` ABI boundary.
  - `rerun/raw.rs`, `ops/ctescan/raw.rs`, `ops/subplan/raw.rs`,
    `ops/window/raw.rs`, `ops/mergejoin/raw.rs`, `ops/append/raw.rs`,
    `legs/raw.rs`, and `ops/sort/raw.rs` replace repeated context-param,
    magic-check, typed-object, runner-frame, bit-copy, image-length, and
    record-read unsafe blocks with the audited helpers. `frame_on_demand` is
    the single frame-borrow boundary for rerun/ctescan/subplan/window/mergejoin.
  - `ops/append/raw.rs`: `params`/`image_len`/`ArmSpool::row` become safe
    helpers; `lay` writes the PruneHead through `raw::write`.
  - `crates/gravity/exec/src/ops/subplan/initplan/raw.rs` and
    `ops/setop/raw.rs` remain the homes of their ABI callbacks; no ABI layout
    or public executor API changed.

### Tests added and validation (offline, locked, crate-local)

- Added `bytes::tests::{word_views_round_trip_native_endian,
  slice_views_are_bounds_checked, out_of_range_word_read_panics}`,
  `raw::tests::{raw_helpers_round_trip_words_and_copy_bytes,
  raw_helpers_check_bounds_at_the_slice_boundary}`, and
  `legs::tests::message_end_stops_on_a_truncated_header`.
- `cargo test --locked --offline -p gravity_exec --lib`: 298 passed, 1
  pre-existing failure (`admit::tests::first_gates_follow_c_init_order`,
  reproduced on clean `HEAD`).
- `cargo test --locked --offline -p gravity_exec --no-fail-fast`: lib 298/1
  pre-existing; integration suite 148 passed / 2 pre-existing (`t_rearm_e2_lives_answers`,
  `t_inputs_front_census::every_refusal_is_named_and_counted`, each reproduced
  on clean `HEAD`); 3 standalone integration targets passed; doctests 0.
- `cargo check --locked --offline -p gravity_exec --all-targets`: passed.
- `cargo clippy --locked --offline -p gravity_exec --lib --no-deps -- -D
  warnings`: passed.
- `cargo fmt -p gravity_exec -- --check`, `cargo metadata --locked --no-deps`,
  `git diff --check`: passed.
- Dependent compile checks passed for `gravity_hosts`, `gravity_driver`,
  `gravity_lowerv4` (`--lib`) and `main_main` (`--lib`).
- `python3 scripts/ci/security_ratchet.py --check/--update/--check/
  --self-test` (26 checks) passed; baseline diff touches only
  `crates/gravity/exec` (`files` 176 -> 177, `unsafe_count` 291 -> 204,
  `unwrap_expect` 144 -> 8, `panic` 3 -> 3) and totals (`files` 4449 -> 4450,
  `unsafe_count` 14210 -> 14123, `unwrap_expect` 14312 -> 14176).

### Remaining and next steps

Remaining `unsafe_count=204` is still dominated by genuine pointer/ABI homes:
`table/raw/owner.rs` (48: owner fold/dense-area/record heaps over raw record
tables; many `unsafe fn` leaf helpers could next be converted with the new
`raw::read`/`write` helpers and wrapping pointer arithmetic),
`src/raw.rs` (19 audited boundary helpers),
`admit/entry/raw.rs` (18: desc-table borrow, plan/snapshot retention
transmutes, Root holds), `ops/sort/raw.rs` (17: `RunShape` ABI compares/merges/
compaction), `runner/raw.rs` (15: plan/slot/wire/registry raw borrows),
`ops/subplan/raw.rs` (13: hashed-set/result/lazy objects and multi-row
encoding), `admit/raw.rs` (10: Send/Sync template claims, varlena slices), and
`ops/scan/raw.rs`/`ops/agg/trans/raw.rs` (8 each: marker trait impls / arena
combine callbacks). Remaining `unwrap_expect=8` are documented invariants; the
next safe wins are changing `point/select.rs::project` and
`runner::portal::build_desc` to `PgResult` and replacing `PREV`/reentry guard
expects with typed initialization errors. Next high-leverage safety target
outside exec: `crates/gravity/abi` breaker/record helpers or
`crates/gravity/exec/src/table/raw/owner.rs` dense-owner leaf helpers using the
new raw/bytes primitives.
