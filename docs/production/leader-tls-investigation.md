# Debug `leader_tls` FREE-touch error investigation and fix

Status: W38 deliverable (2026-12-22). Root-caused the debug-only SQL regression
failures reported in
[`sql-regression-expanded-results.md`](sql-regression-expanded-results.md) §2:

```text
ERROR:  leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim
```

`subselect`'s lateral `group by` query and `aggregates`' `group by unique1
having sum(fivethous) > 4975` query hit this internal ERROR instead of returning
their 10 and 48 rows. The same guard also rejected `execute foo(false)` in
`join`. This was a debug-guard false positive for a legitimate per-thread
catalog-free codegen region on a pool claim thread, not a hidden release
correctness bug.

## Reproducer

The upstream fixture (`test_setup.sql`) populates `tenk1` (10000 rows). Against
the pre-fix debug binary, the two upstream queries fail as follows:

```sql
-- from sql/aggregates.sql (expected 48 rows starting unique1=4976, sum=976)
set work_mem='64kB';
select unique1, count(*), sum(twothousand) from tenk1
group by unique1
having sum(fivethous) > 4975
order by sum(twothousand);
-- ERROR:  leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim

-- from sql/subselect.sql (expected 10 rows: ten 0..9, sum = ten*2000)
select t1.ten, sum(x) from
  tenk1 t1 left join lateral (
    select t1.ten + t2.ten as x, t2.fivethous from tenk1 t2
  ) ss on t1.unique1 = ss.fivethous
group by t1.ten
order by t1.ten;
-- ERROR:  leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim

-- from sql/join.sql
prepare foo(bool) as
  select count(*) from tenk1 a left join tenk1 b
    on (a.unique2 = b.unique1 and exists
        (select 1 from tenk1 c where c.thousand = b.unique2 and $1));
execute foo(true);   -- 10000
execute foo(false);  -- 10000 on the fixed debug binary; leader_tls error before
```

To start a disposable debug cluster with the pre-fix or fixed tree:

```bash
BIN=target/debug
RUN=$(mktemp -d "$TMPDIR/w38-repro.XXXXXX")
mkdir -p "$RUN/data" "$RUN/sock"
PGRUST_PGSHAREDIR="$BIN/share" PGRUST_TZDIR="$BIN/share/timezone" \
  "$BIN/initdb" -D "$RUN/data" --no-locale --encoding UTF8 -U postgres -A trust
ulimit -s 65520
RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR="$BIN/share" \
PGRUST_TZDIR="$BIN/share/timezone" \
  "$BIN/postgres" -D "$RUN/data" -k "$RUN/sock" -p 58235 \
  -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 \
  -c shared_buffers=16MB &
# create regression database, then apply test_setup.sql with
# PG_ABS_SRCDIR=crates/postgres-18.6-reference/src/test/regress
# PG_LIBDIR=... PG_DLSUFFIX=.so (the single expected error is regress.so)
```

The harness wrapper
`scripts/regress/run-sql-regression.sh --bin-dir target/debug --pg-bin
/Users/nx3/hb/bin --tests subselect,aggregates --timeout 180` also reproduces it
on the old binary and shows no `leader_tls` error on the fixed binary.

## Root cause

Runtime execution of these queries uses Gravity pool claims. A worker arms its
leader's session carry and enters the debug claim counter:

- `crates/gravity/pool/src/lib.rs:414` — a section claim arms `stamp.arm()`
  (`SessionCarry::arm`); background jobs do the same at line 125.
- `crates/gravity/hosts/src/worker_arm.rs:116-121` — `SessionCarry::arm`
  calls `claim_enter()`; `Carried::drop` calls `claim_leave()`.
- `crates/gravity/hosts/src/worker_arm.rs:647-670` — `IN_CLAIM` and `in_claim()`
  are the debug-only probe installed by `arm_once` at line 624.
- `crates/_support/leader_tls/src/lib.rs:53-78` — every `leader_tls!` static
  deref calls `touch`, which raises XX000 `leader_tls: <path> <static> touched
  in a pool claim` whenever `in_claim()` is true.

A claim lazily compiles a Gravity program on the pool thread through the
backend code cache/raw compile path:

- `crates/gravity/backend/src/cache.rs:167` —
  `gravity_deps::catalog_free(|| compile(ctx))`.
- `crates/gravity/backend/src/raw.rs:22` — same `catalog_free` around
  `compile_owned`.
- `crates/gravity/deps/src/lib.rs:737-739` documents why this is legitimate:
  the code generator's output is a function of the program alone and it may run
  on a thread other than the lowering's recording. Catalog reads inside it are
  counted in the process-wide `FREE_READS`/`FREE_FIRST` atomics, never recorded
  into the lowering's dependency stack.

Two debug-guard interactions caused the error:

1. `FREE` (the catalog-free nesting counter) was inside a `leader_tls!` block
   (`crates/gravity/deps/src/lib.rs`, old lines 426-434), even though it is
   per-thread codegen machinery: a pool claim's own `catalog_free` must set its
   own `FREE`, and its value is never carried from a leader. The first
   `FREE.with(...)` in `catalog_free` raised the reported error at old line 712.
2. `catalog_free` and `Free::drop` called `rearm()`, which recomputed `ARMED`
   by reading the leader-class statics `STACK` and `SUPPRESS` (old lines
   440-444). Even after making `FREE` a plain thread-local, `rearm()` would
   still raise on `STACK`/`SUPPRESS` when called from a claim's `catalog_free`
   entry/exit. (`note`/`replay`/`note_setting` already branch on `FREE > 0`
   before touching `STACK`, so only `rearm` crossed into leader state.)

This is debug-only: release builds expand `leader_tls!` to ordinary
`thread_local!` blocks and install no probe, so release behavior was already
correct and hidden no data race or stale leader read. The fix keeps the guard
for genuine leader-class statics (`STACK`, `SUPPRESS`, `MISS` and all other
`leader_tls!` declarations).

## Fix

- `crates/gravity/deps/src/lib.rs`
  - Moved `FREE` out of the `leader_tls!` block to a plain `thread_local!`, and
    documented that it is the thread's own catalog-free marker, valid on a
    pool claim.
  - Replaced `rearm()` (which read `STACK`/`SUPPRESS` from every boundary) with
    three bits in the plain thread-local `ARMED` cell: `RECORDING_BIT`,
    `CATALOG_FREE_BIT`, `SUPPRESSED_BIT`. `Recording::start`/`pop`,
    `suppressed`/`Suppress::drop`, and `catalog_free`/`Free::drop` update only
    their own bits; `armed()` derives the same answer from the bits. A claim's
    `catalog_free` therefore touches only plain thread-locals and the global
    free-read atomics; `Recording` still touches the guarded `STACK` and
    `suppressed` still touches the guarded `SUPPRESS`, so misuse on a claim
    still raises.
  - Added debug-only regression test
    `a_catalog_free_region_on_a_claim_thread_is_its_own_marker`: installs a
    probe classifying a named thread as a claim and enters nested
    `catalog_free` regions there, asserting `armed()` inside/outside. This fails
    on the pre-fix code with the XX000 `leader_tls` error.
- `crates/gravity/lint/THREAD-STATE/gravity.deps.src.lib.rs`
  - `FREE` carry changed `leader` -> `thread` with explanation.
  - `ARMED` note updated to describe the maintained bits instead of `rearm`.

No other leader-class static was changed, and the `leader_tls!` guard itself
was not weakened.

## Validation

- `cargo test --locked --offline -p gravity_deps`: all 17 unit tests passed
  (including `a_catalog_free_region_on_a_claim_thread_is_its_own_marker`) plus
  the `own_ddl` integration test (1 passed).
- `rustfmt --check crates/gravity/deps/src/lib.rs`: clean.
- `python3 crates/gravity/lint/rules/run.py --root .`: no new failures for
  `gravity.deps.src.lib.rs`; the tree still has its pre-existing unrelated
  lint failures (94 failures before this change).
- `cargo build --locked --offline -p main_main -p initdb`: succeeded from this
  worktree.
- Live direct check with the rebuilt debug server and `test_setup.sql`:
  - aggregates query: 48 rows, starting `4976 | 1 | 976`, ending `9999 | 1 |
    1999` (matches expected);
  - subselect lateral query: 10 rows, `ten = 0..9`, sums `0, 2000, ..., 18000`
    (matches expected);
  - `execute foo(true)` and `execute foo(false)`: both `10000`;
  - no `leader_tls`/PANIC entries in the server log.
- `scripts/regress/run-sql-regression.sh --bin-dir target/debug --pg-bin
  /Users/nx3/hb/bin --tests subselect,aggregates --timeout 180` (fresh temp
  work dir, removed after): pg_regress reports both tests still FAIL for their
  already-documented planner/EXPLAIN/ordering/`balk` diffs, with **zero**
  `leader_tls`/`FREE touched` occurrences in `out/regression.diffs` and no
  errors in the server log for these queries. Both tests completed quickly
  (2.5 s and 7.8 s), so no environmental timeout was involved.
- `cargo test --locked --offline -p gravity_hosts --lib
  claim_census_is_pinned` did not compile due to an unrelated pre-existing test
  build error at `crates/gravity/hosts/src/ops/scan/index_window/raw.rs:41`
  (`c"name"` `*const i8` vs expected `*const u8`). The crates registry row
  edit was checked by the lint runner above.

## Remaining diffs / recommended next steps

- `subselect` and `aggregates` still fail on the same unrelated planner/EXPLAIN
  differences (missing parallel/Gather plans, index/scan choices, unordered
  rows) and `aggregates`' `balk` parallel-combine semantics (`495000` vs NULL);
  those are separate from the fixed `leader_tls` error. `join`'s
  `execute foo(false)` now returns its expected `10000` instead of the debug
  error, while its D1018 fix is covered by W39.
- Recommended next task: tackle the missing parallel plan/aggregate combine
  semantics and remaining planner/EXPLAIN diffs, or the critical GIN
  posting-tree delete hang.
