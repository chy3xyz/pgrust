# Expanded live SQL regression results (upstream PostgreSQL 18.6 corpus vs pgrust)

Status: W35 deliverable (2026-12-22). This expands the W31 24-test baseline
recorded in `docs/production/sql-regression-live-results.md` to **112 unique
upstream tests**. It is a live run against the fixed W32 dev binary; it is not
a pass claim and no expected outputs or test SQL were modified.

> **Current baseline after W37-W40: 98 PASS / 14 FAIL** (W37 retracted `gin`
> as host Maintenance Sleep; W38/W39 fixed internal errors in
> `subselect`/`aggregates`/`join` without flipping those tests; W40 fixed
> `json`). The per-test table and counts below preserve the original W35
> 96/16 run and are superseded by
> [`sql-regression-triage.md`](sql-regression-triage.md), which contains the
> current 14-test triage, policy/dispositions, `euc_kr` build-profile finding,
> `injection_points` staging note, and `sysviews`/parallel-aggregate status.
>
> **W49 Linux full-feature update (2026-12-22): 99 PASS / 13 FAIL of the same
> 112 tests** on the Linux aarch64 `fast-profile` + `main_main/full` artifact:
> `euc_kr` now **PASSES**, and the remaining 13 failures match the macOS
> baseline with no new Linux-only failures. See
> [`sql-regression-linux-full-results.md`](sql-regression-linux-full-results.md).

## Build and environment under test

- Worktree for this report: `swarm/w35-sql-regress-expanded`
  (`/Users/nx3/ws_outrepo/pgrust-wt/w35-sql-regress-expanded`).
- Server under test (read-only W32 build):
  `/Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug`
  (`postgres`, `initdb`, `psql`, staged `share/`).
- Live server log build identity: `pgrust 0.4-beta, build cf7b2e9`; versions
  reported by the script:
  - `postgres`: `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`
  - `initdb`: `initdb (pgrust) 18.6`
  - bundled `psql`: `psql (PostgreSQL) 18.6 (pgrust)`
- Official tools used for `pg_regress` build and as the client:
  `/Users/nx3/hb/bin` (`PostgreSQL 18.7 (Homebrew)`; `psql (PostgreSQL) 18.7
  (Homebrew)`), matching the W31/W32 harness setup.
- Host: macOS arm64. Fresh disposable cluster per batch (UTF8, no locale,
  trust auth, unix socket only, dynamic port, `io_method=sync`,
  `max_stack_depth=60000`, `shared_buffers=16MB`, `ulimit -s 65520`,
  `RUST_MIN_STACK=33554432`), all managed by
  `scripts/regress/run-sql-regression.sh`.

## Test selection methodology

Selection is deterministic and explicit (no `--schedule` flattening for this
run). The 112 tests come from upstream `parallel_schedule` groups 1-3, 5-7,
9, and selected group-10/later independent tests, chosen to maximize
type/expression/select/catalog/DDL coverage while keeping each run usable:

- **Group 1 (types, 20 tests)**: all of `boolean` through `regproc`.
- **Group 2 (geometry/date/network/ranges, 21 tests)**: `rangetypes` plus all
  of `strings md5 numerology point lseg line box path polygon circle date
  time timetz timestamp timestamptz interval inet macaddr macaddr8
  multirangetypes`.
- **Group 3 (expressions/catalog/misc, 12 new tests)**: `geometry horology
  tstypes regex misc_sanity comments expressions unicode xid mvcc database
  euc_kr` (with geometry/time dependencies `point..interval` run first in the
  same batch). `type_sanity` and `opr_sanity` were left out because the
  harness explicitly excludes them as C `regress.so` tests.
- **DDL/index group (24 tests)**: `create_misc create_operator
  create_procedure create_table create_schema create_index
  create_index_spgist index_including index_including_gist create_aggregate
  create_function_sql create_cast constraints select inherit typed_table
  vacuum drop_if_exists updatable_views roleattributes create_am hash_func
  errors infinite_recurse` (all non-excluded tests from groups 5-7;
  `create_type`/`create_view`/`triggers` excluded by the script as
  C-extension tests).
- **Select/DML group (20 new tests)**: `select_into select_distinct
  select_distinct_on select_implicit select_having subselect union case join
  aggregates transactions random portals arrays btree_index hash_index update
  delete namespace prepared_xacts`, with prerequisite `create_misc` and
  `create_aggregate` run first in the same batch.
- **JSON/access-method/catalog batch (15 tests)**: `brin gin gist spgist json
  jsonb jsonpath jsonpath_encoding json_encoding sysviews dependency dbsize
  tablesample init_privs drop_operator replica_identity`. `brin` requires
  `create_index` state (`tenk1_unique1`) and was re-run with `create_index`
  first; `gist`/`spgist` were re-run separately after the batch hit the `gin`
  hang. `gin` itself hung and timed out.

Explicitly **not** selected (kept out, not counted as script-skipped):
- fixture `test_setup` and the 15 built-in C `regress.so` exclusions
  (`alter_generic`, `compression_pglz`, `conversion`, `create_function_c`,
  `create_type`, `create_view`, `encoding`, `foreign_data`, `indirect_toast`,
  `lock`, `misc_functions`, `misc`, `triggers`, `type_sanity`), because pgrust
  does not support loading the C `regress.so` extension; the script's
  built-in exclusion reasons are unchanged;
- huge data-load/time tests (`copy`, `copyselect`, `copydml`, `copyencoding`,
  `copy2`, `insert`, `insert_conflict`, `numeric_big`, `plpgsql`, `psql`,
  `rules`, `window`, `with`, `privileges`, `rowsecurity`, `foreign_key`,
  `alter_table`, `stats_ext`, `stats_import`, `publication`, `subscription`,
  `event_trigger*`, `tablespace`, `collate.*`, `compression*`, `xml*`,
  `partition_*`, `select_parallel`, `write_parallel`, `vacuum_parallel`,
  `maintain_every`, `sanity_check`, and `select_views`/`foreign_data` etc.
  because they are long, depend on extensions/restarts/prior DDL state, or
  test features outside this coverage slice);
- tests that assume earlier `create_index`/`create_misc`/`create_aggregate`
  state unless that prerequisite is included in the same batch.

The fixed script was not changed (`git diff -- scripts/regress/run-sql-regression.sh`
is empty). Every batch used unmodified upstream SQL/expected files and the
official PG18 `psql` client as before (pgrust `psql` still rejects `-a`).

## Exact live commands and per-batch outcomes

Common paths: `T=/private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode`,
`--bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug`,
`--pg-bin /Users/nx3/hb/bin`. Each batch used fresh `--work-dir`/`--report`
under `$T`.

```bash
T=/private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode
BIN=/Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug

# Batch A - group 1 types
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "boolean,char,name,varchar,text,int2,int4,int8,oid,float4,float8,bit,numeric,txid,uuid,enum,money,rangetypes,pg_lsn,regproc" \
  --timeout 600 --work-dir "$T/w35-batch-a" --report "$T/w35-batch-a-report.md"

# Batch B - group 2 (with dependency rangetypes first)
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "rangetypes,strings,md5,numerology,point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,inet,macaddr,macaddr8,multirangetypes" \
  --timeout 900 --work-dir "$T/w35-batch-b" --report "$T/w35-batch-b-report.md"

# Batch C - geometry/time dependencies + group 3
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,geometry,horology,tstypes,regex,misc_sanity,comments,expressions,unicode,xid,mvcc,database,euc_kr" \
  --timeout 900 --work-dir "$T/w35-batch-c" --report "$T/w35-batch-c-report.md"

# Batch D - DDL/index group
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "create_misc,create_operator,create_procedure,create_table,create_schema,create_index,create_index_spgist,index_including,index_including_gist,create_aggregate,create_function_sql,create_cast,constraints,select,inherit,typed_table,vacuum,drop_if_exists,updatable_views,roleattributes,create_am,hash_func,errors,infinite_recurse" \
  --timeout 900 --work-dir "$T/w35-batch-d" --report "$T/w35-batch-d-report.md"

# Batch E - select/DML group with prerequisites
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "create_misc,create_aggregate,select_into,select_distinct,select_distinct_on,select_implicit,select_having,subselect,union,case,join,aggregates,transactions,random,portals,arrays,btree_index,hash_index,update,delete,namespace,prepared_xacts" \
  --timeout 900 --work-dir "$T/w35-batch-e" --report "$T/w35-batch-e-report.md"

# Batch F - JSON/AM/catalog (hit gin hang; overall timeout killed batch)
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "brin,gin,gist,spgist,json,jsonb,jsonpath,jsonpath_encoding,json_encoding,sysviews,dependency,dbsize,tablesample,init_privs,drop_operator,replica_identity" \
  --timeout 900 --work-dir "$T/w35-batch-f" --report "$T/w35-batch-f-report.md"

# Batch F2 - remaining JSON/catalog tests (without gin/brin/gist/spgist)
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "json,jsonb,jsonpath,jsonpath_encoding,json_encoding,sysviews,dependency,dbsize,tablesample,init_privs,drop_operator,replica_identity" \
  --timeout 600 --work-dir "$T/w35-batch-f2" --report "$T/w35-batch-f2-report.md"

# Batch F3 - gist/spgist separately
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "gist,spgist" --timeout 180 \
  --work-dir "$T/w35-batch-f3" --report "$T/w35-batch-f3-report.md"

# Batch F4 - brin with its required create_index prerequisite
bash scripts/regress/run-sql-regression.sh --bin-dir "$BIN" --pg-bin /Users/nx3/hb/bin \
  --tests "create_index,brin" --timeout 240 \
  --work-dir "$T/w35-batch-f4" --report "$T/w35-batch-f4-report.md"
```

| Batch | Tests attempted | PASS | FAIL | Script SKIP | pg_regress rc | Wall duration | Notes |
|---|---:|---:|---:|---:|---:|---:|---|
| A group 1 | 20 | 20 | 0 | 0 | 0 | 9.0s | |
| B group 2 | 21 | 20 | 1 | 0 | 1 | 11.4s | `inet` fail |
| C group 3 | 25 | 23 | 2 | 0 | 1 | 11.6s | `geometry`, `euc_kr` fail |
| D DDL/index | 24 | 22 | 2 | 0 | 1 | 30.3s | `create_index`, `updatable_views` fail |
| E select/DML | 22 | 14 | 8 | 0 | 1 | 39.8s | 8 planner/executor failures |
| F JSON/AM (first attempt) | 16 | 0 | 1 | 0 | 124 | 16m26s | `brin` failed (missing prerequisite); `gin` hung until 900s timeout; remaining 14 rerun in F2-F4 |
| F2 JSON/catalog | 12 | 10 | 2 | 0 | 1 | 4m50s | `json`, `sysviews` fail (wall time included ~4m43 startup stall) |
| F3 gist/spgist | 2 | 2 | 0 | 0 | 0 | 17m05s | wall time included ~16m55 fixture/setup stall; tests themselves ~7s |
| F4 create_index+brin | 2 | 1 | 1 | 0 | 1 | 11.1s | `brin` PASS with prerequisite; `create_index` same tie-order diff |
| **Unique final totals** | **112** | **96** | **16** | **0** | — | — | accounting for reruns: `gin` counted as timeout/fail, `brin` final PASS |

The long F2/F3 wall times were stalls before/around cluster setup on the
shared host (timestamped logs show the tests completed in milliseconds to
seconds once pg_regress started); they are not test loops. The 112-test
selection itself is the requested coverage set; all runs used fresh clusters
and cleaned up their servers/sockets (script trap).

## Per-test final status and triage

`PASS` means exact upstream expected-output match. `FAIL` categories:
- **Order-tie/nondeterministic order**: expected output depends on
  PostgreSQL tie-break or unordered row order, not SQL-guaranteed order.
- **Planner/EXPLAIN only**: plan shape/index choice/parallelism differs; query
  results otherwise match.
- **Real product error/hang**: query errors internally or never completes.
- **Unsupported/missing feature or emulation**: explicit feature gap or
  non-UTF8 module missing.
- **Selection dependency artifact**: passed when prerequisite run in batch.

| Test | Status | Failure category / triage |
|---|---|---|
| boolean, char, name, varchar, text, int2, int4, int8, oid, float4, float8, bit, numeric, txid, uuid, enum, money, rangetypes, pg_lsn, regproc | PASS | — |
| strings, md5, numerology, point, lseg, line, box, path, polygon, circle, date, time, timetz, timestamp, timestamptz, interval, macaddr, macaddr8, multirangetypes | PASS | — |
| inet | FAIL | Order-tie/nondeterministic order: two `ORDER BY i` result sets differ only in relative order of rows with equal `i` (`10.1.2.3/8` ties). |
| geometry | FAIL | Order-tie/nondeterministic order: `ORDER BY distance, area(c1.f1), p1.f1[0]` leaves equal-key circle/point rows tied; pgrust swaps `< (1,2),3 >` and `< (5,1),3 >` for infinite/NaN distance rows. |
| euc_kr | FAIL | Unsupported/missing feature: `convert_from(..., 'EUC_KR')` errors `could not access file "utf8_and_euc_kr": No such file or directory`; non-UTF8 conversion module is not built/staged. |
| horology, tstypes, regex, misc_sanity, comments, expressions, unicode, xid, mvcc, database | PASS | — |
| create_misc, create_operator, create_procedure, create_table, create_schema, create_index_spgist, index_including, index_including_gist, create_aggregate, create_function_sql, create_cast, constraints, select, inherit, typed_table, vacuum, drop_if_exists, roleattributes, create_am, hash_func, errors, infinite_recurse | PASS | — |
| create_index | FAIL | Order-tie/nondeterministic order: `ORDER BY f1 <-> '0,1'` ties `(Infinity,1e+300)` and `(1e+300,Infinity)` at infinite distance; pgrust swaps the two rows. |
| updatable_views | FAIL | Order-tie/nondeterministic order: `SELECT * FROM v1 WHERE b=8` has no `ORDER BY`; pgrust returns `t1,t11,t12,t111` rather than expected `t111,t12,t11,t1`. |
| select_into, select_implicit, select_having, case, transactions, random, arrays, hash_index, update, delete, namespace, prepared_xacts | PASS | — |
| select_distinct | FAIL | Planner/EXPLAIN only + unordered result order: lacks Incremental Sort/Gather Merge/parallel plans and chooses `Seq Scan`/`HashAggregate` where expected uses index/parallel plans; `SELECT DISTINCT four` row order differs without `ORDER BY`. |
| select_distinct_on | FAIL | Planner/EXPLAIN only: expected `Limit -> Index Scan using tenk1_hundred`; pgrust plans `Limit -> Sort -> Seq Scan` with filter. |
| subselect | FAIL | Planner/EXPLAIN only for most hunks **plus real product error** `leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim` on lateral-reference `group by` query (expected 10 result rows, pgrust emits internal ERROR). |
| union | FAIL | Planner/EXPLAIN only: index-only scans/merge append/parallel/index joins differ; set-result values match. |
| join | FAIL | Planner/EXPLAIN only for most hunks **plus real product error** `gravity: refused (graph: lower: lowerv4: Shape: a nest inner with a LIMIT, a join or a keeping op, or over a breaker other than a Material (D1018) (node 5))` replacing a 0-row result; also row-order diff for full join without `ORDER BY`. |
| aggregates | FAIL | Planner/EXPLAIN (min/max InitPlan, parallel aggregate, parallel paths) **plus real product error** `leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim` replacing 48-row grouped result, **plus** `balk` aggregate compare: expected NULL (parallel combine function returns NULL) vs pgrust `495000` because parallel combine path is not taken. |
| portals | FAIL | Planner/EXPLAIN only: index scan vs seq scan; scroll cursor expected `Materialize` wrapper, pgrust omits it (`Result`/`ProjectSet` directly). |
| btree_index | FAIL | Planner/EXPLAIN only + row order without `ORDER BY` (`thousand IN (182,183)` result rows reordered; `SELECT DISTINCT hundred` unordered output reordered). |
| json | FAIL | Product behavior/error-class difference: under `max_stack_depth=100kB`, `repeat('[',10000)::json` and `repeat('{"a":',10000)::json` expected `stack depth limit exceeded`; pgrust returns `invalid input syntax for type json`/`The input string ended unexpectedly` (parser does not hit PG-style stack guard). |
| jsonb, jsonpath, jsonpath_encoding, json_encoding | PASS | — |
| sysviews | FAIL | Unsupported/emulation gap: `pg_backend_memory_contexts` has no `Caller tuples` Bump row for open cursor/tuplesort context (expected 1 row, pgrust 0 rows); system-view internals differ from PostgreSQL. |
| dependency, dbsize, tablesample, init_privs, drop_operator, replica_identity | PASS | — |
| gist, spgist | PASS | — |
| brin | PASS | Initially failed only because `tenk1_unique1` from `create_index` had not run yet (`relation "tenk1_unique1" does not exist`); passed when `create_index,brin` run together. Selection dependency artifact, not product bug. |
| gin | FAIL (timeout/hang) | Real product hang: completed `gin_clean_pending_list`, inserts and `@>` queries, then stuck on `delete from t_gin_test_tbl where j @> array[2];` (posting-tree test) for >900s; harness timed out and terminated the connection. |

## Counts

- **Total unique tests selected/attempted: 112**
- **PASS: 96**
- **FAIL: 16** (`inet`, `geometry`, `euc_kr`, `create_index`,
  `updatable_views`, `select_distinct`, `select_distinct_on`, `subselect`,
  `union`, `join`, `aggregates`, `portals`, `btree_index`, `json`,
  `sysviews`, `gin`)
- **Script-reported SKIP: 0** (the 15 built-in C-extension exclusions plus
  `test_setup` were not requested in these batches; they remain explicitly
  excluded by the harness)
- Re-run accounting: `create_index` was rerun as prerequisite in F4 (same
  FAIL), `brin` rerun PASS, `gist`/`spgist` rerun PASS; `gin` remains the
  single timeout failure.

## Representative diffs (unmodified excerpts)

### 1. `gin` — hang on posting-tree delete (real product bug, critical)

Server was terminated by the overall timeout after 900s. Last result output:

```text
select count(*) from t_gin_test_tbl where j @> '{}'::int[];
 count
-------
 20006
(1 row)
-- test vacuuming of posting trees
delete from t_gin_test_tbl where j @> array[2];
FATAL:  terminating connection due to administrator command
```

Server log at termination confirmed the active statement was
`delete from t_gin_test_tbl where j @> array[2];`.

### 2. `subselect` and `aggregates` — internal `leader_tls` ERROR (real product bug, high)

**W38 update (2026-12-22): fixed.** See
[`leader-tls-investigation.md`](leader-tls-investigation.md). `FREE` is now a
per-thread marker (not leader-class) and `ARMED` no longer reads leader-class
`STACK`/`SUPPRESS` at a `catalog_free` boundary; both queries return their
expected 48/10 rows (and `execute foo(false)` returns 10000) on the debug
binary with no `leader_tls` error, while both tests still fail on their
previously reported planner/EXPLAIN/ordering/`balk` diffs.

Original failure:

```diff
@@ subselect: lateral group-by query @@
- ten |  sum
------+-------
-   0 |     0
-   1 |  2000
...
-(10 rows)
+ERROR:  leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim
```

```diff
@@ aggregates: group by unique1 having sum(fivethous) > 4975 @@
- unique1 | count | sum
---------+-------+------
-    4976 |     1 |  976
...
-(48 rows)
+ERROR:  leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim
```

### 3. `join` — runtime lowerer refusal D1018 (real product bug/unsupported shape, high)

**W39 update (2026-12-22): fixed.** See
[`join-d1018-investigation.md`](join-d1018-investigation.md). The upstream
query now returns `(0 rows)` with no D1018 refusal in `join`'s
`regression.diffs`/server log; `join` still fails for its unrelated
planner/EXPLAIN diffs, unordered-row diff, and the `leader_tls` error on
`execute foo(false)`.

Original failure:

```diff
@@ join.out @@
 where t1.unique1 < i4.f1;
- d1
-----
-(0 rows)
+ERROR:  gravity: refused (graph: lower: lowerv4: Shape: a nest inner with a LIMIT, a join or a keeping op, or over a breaker other than a Material (D1018) (node 5))
```

### 4. `aggregates` — parallel combine result semantics (real behavior difference tied to missing parallel aggregation)

```diff
 EXPLAIN (COSTS OFF) SELECT balk(hundred) FROM tenk1;
-                               QUERY PLAN
- Finalize Aggregate
-   ->  Gather
-         Workers Planned: 4
...
+       QUERY PLAN
+ Aggregate
+   ->  Seq Scan on tenk1
...
 SELECT balk(hundred) FROM tenk1;
- balk
-------
- 
-(1 row)
+  balk
+--------
+ 495000
+(1 row)
```

### 5. `json` — stack-depth error class mismatch

```diff
 SET max_stack_depth = '100kB';
 SELECT repeat('[', 10000)::json;
-ERROR:  stack depth limit exceeded
-HINT:  Increase the configuration parameter "max_stack_depth" (currently 100kB), after ensuring the platform's stack depth limit is adequate.
+ERROR:  invalid input syntax for type json
+DETAIL:  The input string ended unexpectedly.
```

### 6. `sysviews` — missing `Caller tuples` memory context

```diff
 select type, name, total_bytes > 0, total_nblocks, free_bytes > 0, free_chunks
 from pg_backend_memory_contexts where name = 'Caller tuples';
- type |     name      | ?column? | total_nblocks | ?column? | free_chunks
-------+---------------+----------+---------------+----------+-------------
- Bump | Caller tuples | t        |             2 | t        |           0
-(1 row)
+ type | name | ?column? | total_nblocks | ?column? | free_chunks
+------+------+----------+---------------+----------+-------------
+(0 rows)
```

### 7. `euc_kr` — missing non-UTF8 conversion module

```diff
 SELECT POSITION(
   convert_from('\xbcf6c7d0', 'EUC_KR') IN
   convert_from('\xb0fac7d02c20bcf6c7d02c20b1e2bcfa2c20bbee', 'EUC_KR'));
-...
+ERROR:  could not access file "utf8_and_euc_kr": No such file or directory
```

### 8. Tie/unordered order and planner examples (not value mismatches)

```diff
@@ inet: ORDER BY i ties at 10.1.2.3/8 @@
- 10.0.0.0/32 | 10.1.2.3/8
  10.0.0.0/8  | 10.1.2.3/8
+ 10.0.0.0/32 | 10.1.2.3/8
  10.0.0.0/8  | 10.1.2.3/8

@@ create_index: ORDER BY f1 <-> '0,1' ties at Infinity @@
- (Infinity,1e+300)
  (1e+300,Infinity)
+ (Infinity,1e+300)

@@ select_distinct: planner shape @@
-Unique
-  ->  Incremental Sort
-        Presorted Key: hundred
-        ->  Index Scan using tenk1_hundred on tenk1
+Unique
+  ->  Sort
+        Sort Key: hundred, two
+        ->  Seq Scan on tenk1
+              Disabled: true
```

## Top real product bugs/regressions found (prioritized)

1. **Critical — GIN posting-tree delete hang (`gin`)**: statement
   `delete from t_gin_test_tbl where j @> array[2];` never completed within
   900s after otherwise fast GIN operations. Needs a focused reproducer on
   the smallest GIN table/row set, profiling where scan/delete blocks, and a
   timeout/regression test.
2. **High — debug-build `leader_tls` FREE-touch error (`subselect`,
   `aggregates`) — fixed W38 (2026-12-22), see
   [`leader-tls-investigation.md`](leader-tls-investigation.md)**: two
   unrelated aggregate/queries failed with
   `leader_tls: gravity/deps/src/lib.rs FREE touched in a pool claim`
   instead of returning rows; the debug guard false-positive on a pool claim's
   legitimate `catalog_free` codegen region is removed and unit-tested.
3. **High — runtime lowerer refusal D1018 (`join`)**: a correlated/lateral
   join shape with subquery/limit returns `gravity: refused ... D1018
   (node 5)` instead of the expected 0 rows. This is a real execution failure
   (unsupported shape surfacing as SQL error), not just an EXPLAIN
   formatting diff.
4. **Medium — JSON recursion guard mismatch (`json`)**: deeply nested JSON is
   rejected with `invalid input syntax` instead of PostgreSQL's
   `stack depth limit exceeded`; query is still rejected, but error
   classification/resource-limit semantics differ.
5. **Medium — missing parallel aggregation/plan features affecting semantics
   (`aggregates` / planner groups)**: pgrust never chooses `Gather`/`Gather
   Merge`/partial aggregate paths in these tests, and `balk` returns
   `495000` instead of `NULL` because the parallel combine-returning-NULL
   path is not exercised. Fixing parallel aggregation will also reduce many
   EXPLAIN diffs (currently 7 tests fail only on plan/EXPLAIN differences:
   `select_distinct`, `select_distinct_on`, `union`, `portals`, plus plan
   hunks in `subselect`, `join`, `aggregates`, `btree_index`).
6. **Low — catalog compatibility (`sysviews`)**: `pg_backend_memory_contexts`
   does not expose the PostgreSQL `Caller tuples` Bump context for an open
   cursor; either emulate the expected memory-context naming/rows or document
   this as an intentional system-view divergence.
7. **Low — output ordering/tie-break differences**: `inet`, `geometry`,
   `create_index`, `updatable_views`, plus unordered rows in `join`/
   `btree_index`/`select_distinct`. These are spec-legal differences (SQL
   leaves ties/unordered rows unspecified) but cause upstream expected-output
   diffs; they may also merit matching PostgreSQL sort stability/heap scan
   order if upstream compatibility is a goal.

## Unsupported-feature exclusions and rationale

- **Existing harness exclusions (unchanged)**: `test_setup` is fixture SQL
  only (its C helper `binary_coercible` fails because pgrust cannot load
  `regress.dylib`, expected and logged). The 15 tests
  `alter_generic`, `compression_pglz`, `conversion`, `create_function_c`,
  `create_type`, `create_view`, `encoding`, `foreign_data`,
  `indirect_toast`, `lock`, `misc_functions`, `misc`, `triggers`,
  `type_sanity` require the C-language `regress.so` extension, unsupported by
  pgrust. Keep them explicitly skipped with reasons; do not hide their diffs.
- **New explicit gap for this expanded run**: `euc_kr` needs the
  `utf8_and_euc_kr` conversion module; it is missing from the W32 staged
  `share/`/build path (`could not access file "utf8_and_euc_kr"`). Either
  stage/build the encoding conversion modules or add `euc_kr` (and other
  non-UTF8 conversion tests) to explicit exclusions with this reason.
- **Selection exclusions**: tests requiring massive data loads or long
  server-state sequences/extension installations were not selected (see
  methodology list). `gin` is not excluded as unsupported because it starts
  executing correctly and then hangs — that is a product bug to investigate,
  not an intentional skip.
- **Prerequisite ordering**: `brin` requires `create_index` in the same
  cluster (`tenk1_unique1`); it passes when ordered correctly. Document this
  in batch selection rather than treating the missing table error as a pgrust
  bug.

## Recommended next fixes / tasks

1. Fix the GIN posting-tree delete hang first (critical blocker for any GIN
   index workload) and add a minimal regression test reproducing it.
2. Fix the `leader_tls` pool-claim FREE error triggered by `subselect` and
   `aggregates` queries; run the debug binary against those two tests as
   acceptance. (Done W38: see
   [`leader-tls-investigation.md`](leader-tls-investigation.md).)
3. Fix or explicitly lower the D1018 shape from `join` so the query returns
   rows/supported error semantics rather than an internal refusal.
4. Implement/verify parallel plan generation and parallel aggregate combine
   semantics (`select_distinct`, `select_distinct_on`, `aggregates`,
   `union`, `join` planner diffs, `balk` NULL combine), plus Index Only
   Scan/Incremental Sort/Gather plan parity where feasible.
5. Tighten JSON parser recursion/stack-depth handling to emit PostgreSQL's
   `stack depth limit exceeded` class under `max_stack_depth`.
6. Decide policy for `pg_backend_memory_contexts` compatibility (`Caller
   tuples` row) and non-UTF8 encoding conversion modules (`utf8_and_euc_kr`);
   add explicit exclusions only if intentionally unsupported.
7. Keep the harness unmodified; add `euc_kr`/prerequisite metadata to future
   suite selection docs, and re-run the 112-test expanded set after fixes to
   track 96/112 → higher pass count. The built-in C-extension exclusions and
   `psql -a` client limitation remain documented blockers.

## W37 GIN hang fix (correction: host maintenance sleep, not a product hang)

Status: W37 investigation (2026-12-22). **Outcome: no pgrust product hang or
code defect was found, and no Rust source/test changes were required.** This
section corrects the earlier W35 triage above that classified `gin` as a
"critical real product hang"; the evidence below shows the >900s stall was the
shared macOS host entering Maintenance Sleep mid-test, not a GIN or pgrust
loop/deadlock.

### Root cause

The host running the regression harness suspends periodically for macOS
`Maintenance Sleep` (observed durations 238s–1038s). During suspend all
processes, including the pgrust postmaster/backends, the harness timeout loop,
and the shell tool, stop making progress; on wake the harness observes the
elapsed wall-clock time, fires its timeout, terminates the connection, and
records the last SQL statement as if it had been stuck. `pmset -g log` confirms
a 919s Maintenance Sleep from `2026-12-22 08:50:17` to `09:05:36` CST. A direct
W37 rerun of `brin,gin` overlapped that exact sleep window: the server log's
last SQL activity was at `08:50:11` (the `gin` test was executing
`analyze t_gin_test_tbl;` when the host slept), there were no log lines during
the sleep, and the server logged the timeout-driven
`FATAL: terminating connection due to administrator command` /
`STATEMENT: analyze t_gin_test_tbl;` and fast shutdown at `09:05:37`. The same
binary and SQL passed in ~9s on the next fresh-cluster run. Repeated host
sleeps also match the W35 report's 4m43s / 16m55s "startup stalls" in F2/F3,
so the W35 `gin` timeout on `delete from t_gin_test_tbl where j @> array[2];`
has the same environmental signature rather than a reproducible pgrust hang.

### Attempted minimal reproducer

The suspected statement was exercised with the exact upstream posting-tree
section (`crates/postgres-18.6-reference/src/test/regress/sql/gin.sql`,
insert 20000 rows into temp `t_gin_test_tbl`, `gin_clean_pending_list`,
`analyze`, `@>` selects, `delete ... where j @> array[2]`, `vacuum`), both as
full `gin` and after `brin` in the same fresh database. No SQL-only reduction
hangs. W37 ran:

- 130 fresh-cluster `gin`/`brin,gin` iterations via direct `psql` and cached
  `pg_regress` harnesses (including 12 workers under host load up to ~75):
  **130 passed, 0 hangs**.
- 15 same-server fresh-database iterations of `brin,gin`: **15 passed, 0
  hangs**.
- Repeated official script runs: `gin` **PASS** in ~9s each time; `brin,gin`
  gives `brin`'s pre-existing missing-`tenk1_unique1` diff and `gin` **PASS**.

### Fix

None needed in pgrust; no Rust files changed. (No targeted unit test was added
because there is no product defect to guard; the existing `gin` SQL regression
already covers the posting-tree delete/vacuum path and passes.)

### Verification commands and results

Using the read-only W32 debug binary:

```bash
T=/private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug \
  --pg-bin /Users/nx3/hb/bin --tests gin --timeout 120 \
  --work-dir "$T/w37-final-gin" --report "$T/w37-final-gin-report.md"
# => ok 1 - gin 9238 ms; PASS: 1 passed, 0 failed, 0 skipped

bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug \
  --pg-bin /Users/nx3/hb/bin --tests "brin,gin" --timeout 120 \
  --work-dir "$T/w37-final-brin-gin" --report "$T/w37-final-brin-gin-report.md"
# => not ok 1 - brin (pre-existing missing tenk1_unique1 diff)
# => ok 2 - gin 9035 ms
```

### Remaining gin diffs

None: the `gin` SQL regression output matches upstream `expected/gin.out`
exactly in every W37 run. The only remaining `brin,gin` failure is the
already-documented `brin` prerequisite/order artifact when `create_index` is
not run first.

### Recommendation

Disable host sleep (`caffeinate -dimsu` or power settings) for long regression
runs, or have the harness detect wall-clock gaps / suspend and mark affected
timeouts as environmental rather than product failures. This is a harness/ops
follow-up, not a pgrust code fix.

## W40 follow-up: `json` and `sysviews` diffs

Status: W40 (2026-12-22), details in
`docs/production/json-sysviews-fixes.md`.

- `json`: **fixed**. Deep JSON nesting under `max_stack_depth=100kB` now
  raises SQLSTATE 54001 `stack depth limit exceeded` with the standard HINT
  (`crates/backend/utils/misc/stack_depth_core` native JSON stack-weight
  calibration; unit tests in `adt_json`/`stack_depth_core`). Live rerun on the
  W40 dev build: `json` PASS.
- `sysviews`: **investigated, left unchanged**. The missing `Caller tuples`
  row is because pgrust's named cursor `ORDER BY` runs through the Gravity
  sort engine (slot regions), not the PostgreSQL-compatible pgrust
  `tuplesort` path that creates a `Bump` context named `Caller tuples`. Live
  rerun still shows only that one `sysviews` hunk (0 rows vs expected 1);
  documented as an architectural/emulation divergence rather than faking a
  context row in the view.

## W48 update: `euc_kr` resolved by full-feature build

Status: W48 (2026-12-22), details in
`docs/production/full-feature-build-results.md`.

- `euc_kr`: **resolved on `main_main/full` builds**, not a product defect in
  the conversion code. The W35 failure was a plain default build without
  `cjk-encodings`; the CJK conversions are Rust built-ins in the `conv` crate
  and resolve without any `utf8_and_euc_kr` shared file once that feature is
  on. A local Linux aarch64 `fast-profile` build with
  `--features main_main/full` passed the exact upstream query
  (`POSITION(convert_from(...) IN convert_from(...))` = `5`), EUC_KR
  round-trip, and BIG5/SJIS probe. The same probes against the W42 plain
  artifact still fail with `could not access file "utf8_and_euc_kr"`.
- The full 112-test expanded set was not rerun on the full binary; this
  update verifies the specific failing `euc_kr` query plus extension,
  pgcrypto and Snowball probes. Plain default builds remain without CJK
  conversion modules.
- `injection_points` remains unavailable on both plain and full builds by
  default; see `docs/production/full-feature-build-results.md` for the
  `PGRUST_TEST_MODULES=1` test-build gate.
