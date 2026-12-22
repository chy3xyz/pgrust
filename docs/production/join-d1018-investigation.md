# `join` D1018 refusal investigation and fix

Status: W39 deliverable (2026-12-22). Root-caused the `join` SQL regression
failure reported in
[`sql-regression-expanded-results.md`](sql-regression-expanded-results.md)
§3: upstream `join.sql`'s "variant that isn't quite a star-schema case"
returned

```text
ERROR:  gravity: refused (graph: lower: lowerv4: Shape: a nest inner with a LIMIT, a join or a keeping op, or over a breaker other than a Material (D1018) (node 5))
```

instead of PostgreSQL's expected `0 rows`. The shape is a served-road gap
rather than an intentional carve; a minimal fix in the kept-build held road is
implemented and regression-tested below.

## Reproducer

The upstream query (around line 1324 of
`crates/postgres-18.6-reference/src/test/regress/sql/join.sql`) is:

```sql
select ss1.d1 from
  tenk1 as t1
  inner join tenk1 as t2 on t1.tenthous = t2.ten
  inner join
    int8_tbl as i8
    left join int4_tbl as i4
      inner join (select 64::information_schema.cardinal_number as d1
                  from tenk1 t3,
                       lateral (select abs(t3.unique1) + random()) ss0(x)
                  where t3.fivethous < 0) as ss1
      on i4.f1 = ss1.d1
    on i8.q1 = i4.f1
  on t1.tenthous = ss1.d1
where t1.unique1 < i4.f1;
```

Against the W32 debug binary it returns `0 rows` when `create_index`'s
`tenk1_thous_tenthous` index exists (the inner index scan keeps the nested
lateral `Result` inside the build pipeline as a simple index source); without
that index (the W35 batch-E order: `test_setup` plus `create_misc` and
`create_aggregate`, no `create_index`) the planner puts the lateral
`Nested Loop -> Result` inside a hash-build chain and the same query raises the
D1018 error at node 5.

A standalone minimal reproducer (no `tenk1` fixture needed) is:

```sql
create table m_t1(unique1 int, tenthous int, ten int);
create table m_t3(unique1 int, fivethous int);
create table m_i4(f1 int);
create table m_i8(q1 int8);
insert into m_t1 select i, i, i from generate_series(0, 9999) i;
insert into m_t3 select i, i from generate_series(0, 9999) i;
insert into m_i4 values (0), (64), (1), (-1), (2);
insert into m_i8 values (0), (64), (1);
analyze m_t1; analyze m_t3; analyze m_i4; analyze m_i8;

select ss1.d1 from m_t1 as t1
  inner join m_t1 as t2 on t1.tenthous = t2.ten
  inner join m_i8 as i8
    left join m_i4 as i4
      inner join (select 64::information_schema.cardinal_number as d1
                  from m_t3 t3,
                       lateral (select abs(t3.unique1) + random()) ss0(x)
                  where t3.fivethous < 0) as ss1
      on i4.f1 = ss1.d1
    on i8.q1 = i4.f1
  on t1.tenthous = ss1.d1
where t1.unique1 < i4.f1;
```

It produces the same error on the unmodified binary:

```text
ERROR:  gravity: refused (graph: lower: lowerv4: Shape: a nest inner with a LIMIT, a join or a keeping op, or over a breaker other than a Material (D1018) (node 5))
```

Replacing `abs(t3.unique1) + random()` with `abs(t3.unique1)` makes the query
return `0 rows`: the planner removes the unused lateral `Result` once the
volatile call is gone. The refusal is not a server crash; the server log only
has the normal lowerer refusal line:

```text
gravity lowerv4: refused node=5 Shape { why: ShapeWhy("a nest inner with a LIMIT, a join or a keeping op, or over a breaker other than a Material (D1018)") }
```

## Root cause

The offending plan shape (plan node ids from W32 `debug_print_plan`) is:

```text
Nested Loop (node 0; join filter t1.unique1 < i4.f1)
  outer: Nested Loop (node 1) -> SeqScan i8 (2) x SeqScan i4 (3)
  inner: HashJoin (node 4; t2.ten = t1.tenthous)
           probe: SeqScan t2 (node 5)
           build: Hash (node 6) over HashJoin (node 7; t1.tenthous = d1)
                    probe: SeqScan t1 (node 8)
                    build: Hash (node 9) over NestedLoop (node 10)
                             outer: SeqScan t3 (node 11)
                             inner: Result (node 13; abs(t3.unique1) + random())
```

Decompose builds three pipelines (all with empty rerun sets because the top
nest has no parameters):

- `p0` (producer of build slot 0): `Range t3 -> Nest(inner Result with random())
  -> Build slot 0`;
- `p1` (producer of build slot 1): `Range t1 -> Probe slot 0 -> Build slot 1`;
- root `p2`: `Range i8 -> Nest i4 -> Nest(inner node 5)` where inner node 5 is
  `Range t2 -> Probe slot 1`.

`inner_probe::ok` rejects the probe in inner node 5 (`node=5`):

1. The quiet kept-build road (`kept_side(p1)`) requires every build-side
   expression to be `still` (acts nowhere, raises nothing). The nested
   `Nest`/`Result` in feeder `p0` has `facts.volatility == Volatile` and
   `facts.raise_free == false` (conservative effects reading of `random()`), so
   `nest_step_quiet(..., acts=false)` rejects it.
2. The held kept-build road (`D3378`, `probe::kept_held`) is the intended road
   for a kept build whose side may raise/call, with op 14 holding its error
   until the probe's first row. `fed_held_side(p1)` accepts `p1`'s own side
   (`held_node` permits builtin code including `random()`), but the shared
   `held_feeders` check rejects feeder `p0` because
   `own_side(p0) == Side::UserFn`: D1005's side class lumps a builtin VOLATILE
   function in with user functions.
3. `p0` itself satisfies `held_side(p0)`: it is unfed, its source is a heap
   scan, and every expression in its ops/nest/build keys is builtin code with
   no user calls (`held_node`). Its volatile call count is free under the
   count-free rule already used by `kept_held`, and any error is held by the
   consuming build's op 14 (if the volatile side makes the general probe lazy,
   errors occur at the consumer's first probe row, matching PG's outer-first
   build).

There is no carve ratification or design note reserving this shape. D1018's
fail-closed refusal is working as intended for genuinely unserved inner shapes,
but `held_feeders`'s `own_side != Side::UserFn` check is narrower than the
sibling `held_side`/`held_node` rule it already uses for fed builds (D3937,
D4101, D3378). This is a gap in that served road, not an intentional carve.

## Fix

- `crates/gravity/lowerv4/src/ops/hashjoin/strategies/rtfilter.rs`: factored
  `held_feeders` into `held_feeders_by(gx, b, ok)`, preserving the existing
  `own_side != Side::UserFn` predicate and geometry checks.
- `crates/gravity/lowerv4/src/ops/hashjoin/probe.rs`: `fed_held_side` now
  accepts a feeder when either the existing `own_side != Side::UserFn` holds, or
  the feeder is an unfed all-builtin build side in no rerun set
  (`held_side(gx, x)`, helper `held_feeder`). This keeps user
  functions/operators/locks/`nextval`/SubPlans rejected by `held_node`, while
  allowing a builtin VOLATILE call such as `random()` in the already-supported
  held kept-build chain.
- Added fixture
  `crates/gravity/lowerv4/tests/fixtures/m8/d1018/join-kept-probe.plan`
  (captured from `debug_print_plan`, with the `information_schema.cardinal_number`
  domain coercion unwrapped to int4 because the crate rig catalog has no
  information_schema domain facts) and test
  `t_nestloop_m8_l0w::a_kept_build_whose_feeder_nests_a_volatile_result_serves`
  in `crates/gravity/lowerv4/tests/nestloop_m8_l0w.rs`.

## Validation

- `cargo test -p gravity_lowerv4_it --test lowerv4_suite t_nestloop_m8_l0w:: --locked --offline`:
  14 passed, including `a_kept_build_whose_feeder_nests_a_volatile_result_serves`.
  Before the fix the new fixture fails in `lower_fixture` with the exact
  `D1018` node-5 refusal.
- `cargo test -p gravity_lowerv4 --lib --locked --offline`: 636 passed, 2
  unrelated source-inspection tests failed in files untouched by this change
  (`ops::hashjoin::drain::lower::tests::a2a_names_are_drain_spool_own` and
  `rep::varlena::key_canon::tests::key_canon_is_asked_before_the_other_text_key_images`).
  Neither test touches the modified files; they pin source text in
  `drain/lower.rs`/`varkey.rs` that is already inconsistent in this tree.
- `cargo build --bin postgres --locked --offline` succeeded. A live server
  started from `target/debug/postgres` (debug binary built from this worktree)
  returned `(0 rows)` for both the upstream query (against a `test_setup`
  database with `tenk1_thous_tenthous` absent) and the minimal `m_t*` query
  above, with no refusal in the server log.
- `scripts/regress/run-sql-regression.sh --bin-dir target/debug --pg-bin
  /Users/nx3/hb/bin --tests join --timeout 180 --work-dir ... --report ...`:
  `pg_regress` returned `1` (`join` FAIL, 6.6 s wall), as expected because
  `join` still has unrelated planner/EXPLAIN diffs and a `leader_tls` failure
  on `execute foo(false)`. The D1018 error is gone: `regression.diffs` and
  `logs/server.log` contain zero `D1018` occurrences, and `results/join.out`
  now shows the expected:

  ```text
  select ss1.d1 from ... where t1.unique1 < i4.f1;
   d1
  ----
  (0 rows)
  ```

## Remaining issues / recommended next step

- The fix covers one unfed all-builtin feeder build level (the shape in
  `join`); deeper chains where a volatile feeder is itself fed by another build
  still use the conservative `own_side` rule and will refuse at D1018. If
  observed, extend the same predicate recursively with the same op-14 holding
  argument.
- The `join` test still has expected planner/EXPLAIN diffs and unordered-row
  diffs unrelated to D1018 (tracked in `sql-regression-expanded-results.md`).
