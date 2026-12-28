# Extended upstream SQL regression results (W212 + W216 batch2 + W221 batch3 + W225 batch4, non-gating)

Status: W212 deliverable (2026-12-28), updated by W216 batch2 (2026-12-28),
W221 batch3 (2026-12-28), and W225 batch4 (2026-12-28) on branch
`swarm/w225-sql-extended-batch4`, base `6199b6a5e6`. This adds a
deterministic, bounded **non-gating extended coverage lane** beyond the
112-test SQL regression policy baseline in
[`regression-divergence-policy.md`](regression-divergence-policy.md). The
112-test policy allowlist, `scripts/regress/sql_divergence_register.json`,
expected outputs, and test SQL are unchanged; no failing extended test was
added to any policy allowlist. This is local disposable-Docker evidence, not
hosted CI and not a product pass claim.

**Live result (Linux aarch64, W199/W168 `main_main/full` artifact):
5 batches, 35 additional upstream tests + 1 baseline prerequisite
(`create_index`) = 36 requested → extended 29 PASS / 6 FAIL / 0 SKIP,
prerequisite 0 PASS / 1 FAIL (known tie-order baseline divergence) = 29 PASS /
7 FAIL / 0 SKIP total; harness status OK, 0 timeouts, 0 missing TAP results,
0 internal errors.**

Evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended/` —
`README.md`, `env/{plan.txt,batches.tsv,env.txt,commands.txt,artifact-sha256.txt,share-sha256.txt,share-manifest-sha256.txt,container-env.txt,pgrust-versions.txt,container-script.sh,docker-exit-code.txt}`,
`logs/docker-run.log`, `reports/extended-sql-report.{md,json}` plus per-batch
`reports/<batch>.md`, and raw `sql/<batch>/` (`pg_regress.log`, `run.out`,
`exit_code`, `regression.diffs`, `results/<test>.out`, `server.log`,
`setup.log`, `initdb.log`). Preserved report hashes:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended/reports/extended-sql-report.json`
SHA-256 `6b2e733292bae326b44cb0945c10b80515d678fad0be73826d9edacf5cdfa5d5`;
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended/reports/extended-sql-report.md`
SHA-256 `864896a9bff9119c7bf9eb4910dce41e4115611b1d4845d8baa57c12a7c5c7a1`.

## W216 batch2 update (2026-12-28): second curated batch and profiles

W216 extends the same lane with a second curated selection of **32 additional
upstream 18.6 tests** in 5 new batches, all disjoint from the 112-test policy
baseline and from W212's 35 tests. The lane now has explicit profiles:
`--profile all` (default: batch1 + batch2), `--profile batch1` (W212 35 tests),
and `--profile batch2` (W216 32 tests); `--plan`/`--check`/`--dry-run`/live and
report JSON/Markdown expose the profile. Combined selection is 67 extended
tests + 12 baseline prerequisite runs (79 requested; bounds raised to 15..80
extended / 80 total requested, per-batch max 20). A baseline prerequisite may
be reused by different batches because each batch gets a fresh cluster, while
duplicate prerequisites within one batch remain rejected. Offline
`scripts/regress/test_extended_sql_regression.sh` is **130 passed, 0 failed**
(was 88; includes profile plans/checks/dry-run/live filtering, duplicate
prerequisite negative, and updated counts).

**Live result (profile all, Linux aarch64, same W199/W168 `main_main/full`
artifact): 10 batches, 67 extended + 12 baseline prerequisite runs = 79
requested → extended 53 PASS / 14 FAIL / 0 SKIP, prerequisite 9 PASS / 3 FAIL
/ 0 SKIP = total 62 PASS / 17 FAIL / 0 SKIP; harness OK, 0 timeouts, 0 missing
TAP results, 0 internal errors, 0 skipped.** W216 batch2 alone: extended 24
PASS / 8 FAIL, prerequisite 9 PASS / 2 FAIL, total 33 PASS / 10 FAIL (43
requested).

| Batch | Profile | Timeout | Baseline prerequisites | Extended tests (all outside 112 baseline) |
|---|---|---:|---|---|
| `dml` | W216 | 300s | none | `insert_conflict returning merge fast_default rowtypes` |
| `query_rules` | W216 | 300s | none | `rules rangefuncs plancache functional_deps polymorphism` |
| `partition` | W216 | 420s | none | `hash_part partition_info partition_aggregate partition_join partition_prune indexing` |
| `planner` | W216 | 300s | none | `explain memoize tuplesort join_hash` |
| `catalog_xml` | W216 | 420s | `create_index line lseg box path polygon circle geometry hash_index create_index_spgist brin` (all baseline) | `stats_ext stats alter_operator amutils cluster collate object_address oidjoins reindex_catalog xml xmlmap sanity_check` |

Prerequisites are grouped to reproduce upstream schedule state: the
`catalog_xml` batch runs type fixture tests before `geometry`/`line`/etc. so
`geometry` and `amutils` see `box_tbl`/`circle_tbl`/`gcircleind`/
`hash_i4_index`/`sp_*_ind`/`botharrayidx`/`brinidx`/`onek_hundred`, and runs
`stats_ext` before `stats` (the former defines `check_estimated_rows()`
consumed by `stats`; both extended tests pass). `sanity_check` runs last in
`catalog_xml`; `xml`/`xmlmap` and `cluster`/`collate`/`object_address`/
`oidjoins`/`reindex_catalog` pass.

| Batch | Extended | Prereq | Requested | PASS | FAIL | SKIP | Harness |
|---|---:|---:|---:|---:|---:|---:|---|
| `ddl` | 8 | 0 | 8 | 7 | 1 | 0 | ok |
| `query` | 12 | 0 | 12 | 10 | 2 | 0 | ok |
| `planner_json` | 7 | 0 | 7 | 4 | 3 | 0 | ok |
| `brin` | 2 | 1 | 3 | 2 | 1 | 0 | ok |
| `catalog` | 6 | 0 | 6 | 6 | 0 | 0 | ok |
| `dml` | 5 | 0 | 5 | 3 | 2 | 0 | ok |
| `query_rules` | 5 | 0 | 5 | 5 | 0 | 0 | ok |
| `partition` | 6 | 0 | 6 | 3 | 3 | 0 | ok |
| `planner` | 4 | 0 | 4 | 1 | 3 | 0 | ok |
| `catalog_xml` | 12 | 11 | 23 | 21 | 2 | 0 | ok |
| **Total** | **67** | **12** | **79** | **62** | **17** | **0** | **ok** |

Evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w216-sql-extended-batch2/` —
`README.md`, same `env/`/`logs/`/`reports/`/`sql/<batch>/` layout as W212,
186 hashed files in report JSON. Preserved report hashes:
`reports/extended-sql-report.json` SHA-256
`c42840b7e6c63893f3e2b501c0e658f9a534fc56f0eabd3486378a7e6850a517`;
`reports/extended-sql-report.md` SHA-256
`5edff17d0ee060bfedd121fbda19ceb5cb3e9c624d22711a2563bb6ddad50ab9`.
Same W199/W168 artifact and artifact/share hashes as W212, same digest-pinned
`postgres:18` image, Debian 13 aarch64 and `postgresql-server-dev-18=18.7-1`
+ pinned `libpq5/libpq-dev=18.7-1` container packages (`env/container-env.txt`).
Exact command (also in `env/commands.txt`):

```bash
cd /Users/nx3/ws_outrepo/pgrust-wt/w216-sql-extended-batch2
bash scripts/regress/run-extended-sql-regression.sh --check
DOCKER=docker bash scripts/regress/run-extended-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art \
  --artifacts-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w216-sql-extended-batch2 \
  --postgres-image postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  --pgdg-libpq-pin 18.7-1.pgdg13+5 --profile all --timeout 1800
```

## W221 batch3 update (2026-12-28): third curated batch

W221 adds a third curated selection of **20 additional upstream 18.6 SQL
tests** in 6 new batches, disjoint from the 112-test policy baseline and from
W212/W216's 67 tests. `run-extended-sql-regression.sh` now supports
`--profile {all,batch1,batch2,batch3}` (default `all` = batch1 + batch2 +
batch3, 87 extended tests); bounds are 15..100 extended / 120 total requested
(per-batch max 20). Batch3 adds 4 baseline prerequisite runs (`numeric` for
`numeric_big`, `create_misc` for `with` and `select_parallel`, and
`create_index` for `alter_table`), for 16 prerequisites / 103 requested in
profile all. Offline `scripts/regress/test_extended_sql_regression.sh` is
**158 passed, 0 failed** (was 130; adds batch3 plans/checks/dry-run/live
filtering, duplicate-prerequisite negative, updated bounds/counts).

`opr_sanity` was evaluated and deliberately left unselected: it calls the C
`binary_coercible(oid, oid)` helper from `test_setup`'s unsupported
`regress.so`, producing 14 missing-function errors; it remains in the
unselected set below (C `regress.so`/helper constraint). No expected output,
SQL, policy allowlist, or divergence register was changed.

| Batch | Timeout | Baseline prerequisite | Extended tests (all outside 112 baseline) |
|---|---:|---|---|
| `numeric_window` | 420s | `numeric` (baseline) | `numeric_big window temp matview compression` |
| `queries_cte` | 420s | `create_misc` (baseline) | `with insert foreign_key` |
| `security` | 420s | none | `privileges rowsecurity` |
| `alter_table` | 420s | `create_index` (baseline) | `alter_table` |
| `parallel` | 420s | `create_misc` (baseline) | `select_parallel write_parallel vacuum_parallel maintain_every` |
| `catalog_ts` | 420s | none | `stats_import tsearch tsdicts psql_crosstab psql_pipeline` |

**Live result (profile all, Linux aarch64, same W199/W168 `main_main/full`
artifact): 16 batches, 87 extended + 16 baseline prerequisite runs = 103
requested → extended 69 PASS / 18 FAIL / 0 SKIP, prerequisite 12 PASS / 4 FAIL
/ 0 SKIP = total 81 PASS / 22 FAIL / 0 SKIP; harness OK, 0 timeouts, 0 missing
TAP results, 0 internal errors, 0 skipped.** Existing W212+W216 results were
unchanged (extended 53 PASS / 14 FAIL, prerequisite 9 PASS / 3 FAIL). W221
batch3 alone (`--profile batch3`): extended **16 PASS / 4 FAIL / 0 SKIP**,
prerequisite 3 PASS / 1 FAIL (`create_index` known tie-order), total **19
PASS / 5 FAIL / 0 SKIP** (24 requested).

| Batch | Extended | Prereq | Requested | PASS | FAIL | SKIP | Harness |
|---|---:|---:|---:|---:|---:|---:|---|
| `numeric_window` | 5 | 1 | 6 | 5 | 1 (`window`) | 0 | ok |
| `queries_cte` | 3 | 1 | 4 | 3 | 1 (`with`) | 0 | ok |
| `security` | 2 | 0 | 2 | 2 | 0 | 0 | ok |
| `alter_table` | 1 | 1 | 2 | 1 | 1 (`create_index` prereq) | 0 | ok |
| `parallel` | 4 | 1 | 5 | 3 | 2 (`select_parallel`, `write_parallel`) | 0 | ok |
| `catalog_ts` | 5 | 0 | 5 | 5 | 0 | 0 | ok |
| **Total** | **20** | **4** | **24** | **19** | **5** | **0** | **ok** |

Batch3 extended passing (16): `numeric_big`, `temp`, `matview`, `compression`,
`insert`, `foreign_key`, `privileges`, `rowsecurity`, `alter_table`,
`vacuum_parallel`, `maintain_every`, `stats_import`, `tsearch`, `tsdicts`,
`psql_crosstab`, `psql_pipeline`. Passing prerequisites (3): `numeric` and
`create_misc` (twice). `create_index` in `alter_table` is the same accepted
baseline tie-order divergence, still creates `onek_unique1`, and `alter_table`
then passes.

Evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3/` —
root `README.md`, profile-all `env/`/`logs/`/`reports/`/`sql/<batch>/` (same
layout as W216), plus `profile-batch3/` with the separate `--profile batch3`
live run (its own `env/`/`logs/`/`reports/`/`sql/`). Preserved report hashes:
profile all `reports/extended-sql-report.json` SHA-256
`97a93cb120114f4a95d3dafa85689d7a9c6ece570394ab36788973d9d5def161`,
`reports/extended-sql-report.md` SHA-256
`bf01278ec249a325e1685d6dc9dfa6b74f4acd89155644038708ca91d879603c`;
profile batch3 `profile-batch3/reports/extended-sql-report.json` SHA-256
`29f2cc821b31ecd3f39eeec021a73719c734c2efef6351c2b8ad190e1af72670`,
`profile-batch3/reports/extended-sql-report.md` SHA-256
`7bbf03e580928663cacace497d11b0582e69850d72b881d3aae98ad404a8e712`.
Same W199/W168 artifact and artifact/share hashes as W212/W216, same
digest-pinned `postgres:18` image, Debian 13 aarch64 and
`postgresql-server-dev-18=18.7-1` + pinned `libpq5/libpq-dev=18.7-1`.
Exact commands:

```bash
cd /Users/nx3/ws_outrepo/pgrust-wt/w221-sql-extended-batch3
bash scripts/regress/run-extended-sql-regression.sh --check
DOCKER=docker bash scripts/regress/run-extended-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art \
  --artifacts-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3 \
  --postgres-image postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  --pgdg-libpq-pin 18.7-1.pgdg13+5 --profile all --timeout 1800
DOCKER=docker bash scripts/regress/run-extended-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art \
  --artifacts-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3/profile-batch3 \
  --postgres-image postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  --pgdg-libpq-pin 18.7-1.pgdg13+5 --profile batch3 --timeout 1800
```

### W221 failure triage

All 4 new batch3 extended failures are result-neutral plan-shape, ordered-
fixture, or parallel/Gather carve differences; **0 new `+ERROR:` lines**, no
new value bug, timeout, unsupported-feature, or C-extension failure was found,
and no Rust fix or allowlist/register/SQL/expected change was made.

| Failing test | Diff observation | Category | Disposition |
|---|---|---|---|
| `window` | 67 hunks: 63 unordered/tie-order fixture hunks (`empsalary` queries without outer `ORDER BY` or with tied `ORDER BY` keys in `rank/row_number/first_value/last_value/ntile`; rows are permutations of the same multiset) + 4 EXPLAIN-only plan-shape hunks (Nested Loop/index-only vs Sort/Hash Join, window join plans); no errors | Unordered/tie-order fixture output + result-neutral plan-shape | Corpus ordering fixture / planner-parity follow-up; no engine fix |
| `with` | 3 EXPLAIN-only hunks: materialized CTE plans use Seq Scan/Sort/Hash Semi Join instead of Index Only Scan/Nested Loop/Merge Semi Join; query result rows/values match | Result-neutral plan-shape | Planner-parity follow-up |
| `select_parallel` | 46 hunks: 44 EXPLAIN-only parallel plan-shape hunks (Expected Gather/Parallel Append/Parallel Seq Scan vs serial Append/Seq Scan/Aggregate), 1 missing `parallel worker` context line on a division-by-zero query, and 1 `pg_stat_database` parallel worker launch/launch count `t\|t` vs `f\|f`; query result values match and no new errors | Parallel/Gather carve (§12) + plan-shape + parallel instrumentation/stat fields | Parallel executor/planner follow-up; not a query value bug |
| `write_parallel` | 4 EXPLAIN-only hunks: `CREATE TABLE AS`/`SELECT INTO`/`CREATE MATERIALIZED VIEW`/prepared CTAS plans expected Finalize/Partial HashAggregate + Gather/Parallel Seq Scan vs serial HashAggregate + Seq Scan; DDL and writes complete, no errors | Result-neutral plan-shape + parallel/Gather carve | Parallel planner follow-up; not a write value bug |
| `create_index` (prereq, `alter_table`) | 1 tie-order hunk: infinite-distance `ORDER BY f1 <-> '0,1'` swaps `(Infinity,1e+300)` / `(1e+300,Infinity)` | Known accepted 112-test baseline tie-order divergence | Unchanged baseline policy; still creates `onek_unique1`, so `alter_table` runs and passes |

Category totals for the 4 extended failures: 2 pure plan-shape (`with`,
`write_parallel` including parallel carve), 1 unordered/tie-order fixture +
plan-shape (`window`), 1 parallel/Gather carve + plan-shape/stat/context fields
(`select_parallel`). No failures were added to any allowlist/register.

Remaining unselected upstream SQL corpus after W221: **19 of 233** tests
(112 baseline + 87 extended + 15 harness-excluded C/test_setup = 214; 19
unselected): `collate.icu.utf8`, `collate.linux.utf8`,
`collate.windows.win1252`, `copy`, `copy2`, `copydml`, `copyencoding`,
`copyselect`, `event_trigger`, `event_trigger_login`, `largeobject`, `numa`,
`opr_sanity` (needs C `regress.so` `binary_coercible` helper), `plpgsql`,
`psql`, `publication`, `select_views`, `subscription`, `tablespace`.

### W225 batch4 update (2026-12-28): final batch, explicit exclusions, full 233-file accounting

W225 adds the final curated batch: **14 additional upstream 18.6 SQL tests**
in 7 batches, disjoint from the 112-test policy baseline and from
W212/W216/W221's 87 tests (**101 selected extended tests total**). The
remaining corpus is now explicit and machine-readable in the script's static
`explicit_excluded_spec` table (5 entries with reasons), and `--plan`/`--check`
validate full corpus accounting: **112 baseline + 101 selected extended + 15
built-in harness exclusions (`test_setup` + 14 C `regress.so` tests) + 5
explicit exclusions = 233 upstream `sql/*.sql` files** (0 unaccounted).
`--profile {all,batch1,batch2,batch3,batch4}` is supported (default `all` =
all 23 batches / 101 extended + 20 baseline prerequisite runs = 121 requested);
bounds are updated to **10..110 extended / 130 total requested**, per-batch max
20. Batch4 adds 4 baseline prerequisite runs: `create_index,create_am` before
`psql` and `create_index,create_am` before `event_trigger`/`event_trigger_login`
(`create_am` needs `create_index` fixtures `fast_emp4000`/`grect2ind`; both
batches get fresh clusters, so reuse across batches is allowed).

| Batch | Timeout | Baseline prerequisites | Extended tests (all outside 112 baseline) |
|---|---:|---|---|
| `copy_io` | 420s | none | `copy copyselect copydml copyencoding` |
| `copy2_lobj` | 420s | none | `copy2 largeobject` |
| `plpgsql` | 600s | none | `plpgsql` |
| `psql` | 600s | `create_index create_am` | `psql` |
| `event_triggers` | 420s | `create_index create_am` | `event_trigger event_trigger_login` |
| `pubsub` | 420s | none | `publication subscription` |
| `numa_tablespace` | 420s | none | `numa tablespace` |

Explicit exclusions (static in `run-extended-sql-regression.sh`; copied to
`env/excluded-tests.tsv` in live evidence):

| Excluded test | Reason |
|---|---|
| `collate.icu.utf8` | Requires ICU collation provider/locale fixtures (no ICU collations in pgrust or lane container); ICU-provider-specific fixture |
| `collate.linux.utf8` | Requires Linux/glibc full locale set + OS-specific collation output; non-portable environment-dependent fixture |
| `collate.windows.win1252` | Windows-only WIN1252/Visual C++/mingw collation fixture (unconditionally skips on Linux) |
| `opr_sanity` | Requires C `regress.so` `binary_coercible(oid, oid)` helper from `test_setup` (unsupported; 14 missing-function errors, evaluated W221) |
| `select_views` | Depends on `create_view` fixture objects (`create_view` is harness-excluded because it requires C `regress.so` `interpt_pp`) |

Offline `scripts/regress/test_extended_sql_regression.sh` is **208 passed, 0
failed** (was 158; adds batch4 plans/checks/dry-run/live filtering, explicit
exclusion overlap/duplicate/accounting negative tests, updated counts/bounds);
`bash -n` and shellcheck clean.

**Live result (profile all, Linux aarch64, same W199/W168 `main_main/full`
artifact): 23 batches, 101 extended + 20 baseline prerequisite runs = 121
requested → extended 81 PASS / 20 FAIL / 0 SKIP, prerequisite 14 PASS / 6 FAIL
/ 0 SKIP = total 95 PASS / 26 FAIL / 0 SKIP; harness OK, 0 timeouts, 0 missing
TAP results, 0 internal errors, 0 skipped.** Existing W212/W216/W221 results
are unchanged (extended 69 PASS / 18 FAIL; prerequisite 12 PASS / 4 FAIL);
batch4 adds extended **12 PASS / 2 FAIL** (`copy2`, `plpgsql`) and prerequisite
**2 PASS / 2 FAIL** (`create_am` x2 pass; `create_index` x2 known accepted
tie-order). Profile batch4 alone (`profile-batch4/`): 7 batches / 18
requested → extended **12 PASS / 2 FAIL / 0 SKIP**, prerequisite **2 PASS / 2
FAIL**, total **14 PASS / 4 FAIL / 0 SKIP**; harness OK.

| Batch | Extended | Prereq | Requested | PASS | FAIL | SKIP | Harness |
|---|---:|---:|---:|---:|---:|---:|---|
| `copy_io` | 4 | 0 | 4 | 4 | 0 | 0 | ok |
| `copy2_lobj` | 2 | 0 | 2 | 1 (`largeobject`) | 1 (`copy2`) | 0 | ok |
| `plpgsql` | 1 | 0 | 1 | 0 | 1 (`plpgsql`) | 0 | ok |
| `psql` | 1 | 2 | 3 | 2 (`create_am`, `psql`) | 1 (`create_index` prereq) | 0 | ok |
| `event_triggers` | 2 | 2 | 4 | 3 (`create_am`, `event_trigger`, `event_trigger_login`) | 1 (`create_index` prereq) | 0 | ok |
| `pubsub` | 2 | 0 | 2 | 2 (`publication`, `subscription`) | 0 | 0 | ok |
| `numa_tablespace` | 2 | 0 | 2 | 2 (`numa`, `tablespace`) | 0 | 0 | ok |
| **Total** | **14** | **4** | **18** | **14** | **4** | **0** | **ok** |

Batch4 extended passing (12): `copy`, `copyselect`, `copydml`, `copyencoding`,
`largeobject`, `psql`, `event_trigger`, `event_trigger_login`, `publication`,
`subscription`, `numa`, `tablespace`. `create_am` prerequisite passes (x2);
`create_index` prerequisite is the same accepted 112-baseline tie-order
divergence (x2) and still provides `fast_emp4000`/`grect2ind`, so `create_am`
and both `event_trigger` tests run and pass.

### W225 failure triage

- **`copy2`** (extended, 1 diff hunk / 3 `+ERROR` lines): `CREATE TABLE
  hard_err(foo widget)` fails with `type "widget" does not exist`, then `COPY
  hard_err ...` fails `relation "hard_err" does not exist`. `widget` is created
  by upstream `create_type`, which is a built-in harness exclusion because it
  requires C `regress.so` functions (`widget_in/widget_out`). This is a
  missing-C-fixture prerequisite gap (not a `copy2` engine regression); every
  other COPY/trigger/on_error/default case in `copy2` matches. Kept selected so
  the gap stays visible; no SQL/expected/allowlist change.
- **`plpgsql`** (extended, 1 EXPLAIN-only hunk): with `set debug_parallel_query
  = on`, `EXPLAIN (VERBOSE, COSTS OFF) SELECT error_trap_test()` expects
  `Gather` (Workers Planned: 1, Single Copy: true) around `Result`; pgrust
  emits `Result` only. All PL/pgSQL execution/output lines (4778-line SQL,
  5856-line expected) match; result-neutral plan-shape + parallel/Gather carve
  (§12), planner follow-up.
- **`psql`** (extended, passed byte-for-byte in both final profile runs): all
  psql meta-command/client output matches. A reconnaissance run with an
  incomplete `create_am` prerequisite (missing `create_index`) showed one
  hunk at `select 1/(15-unique2) from tenk1 order by unique2 limit 19;`
  (expected 10 rows then division-by-zero; pgrust returned the error without
  streaming prior rows). The upstream test itself comments that this case is
  timing-dependent with parallel query; after the correct prerequisite chain
  both final runs passed this hunk. Track row-streaming-before-error timing as
  a psql/portal follow-up, not a value bug.
- **`create_index` prerequisite (x2)**: known accepted 112-baseline tie-order
  divergence (infinite-distance `ORDER BY f1 <-> '0,1'`), still creates the
  needed `fast_emp4000`/`grect2ind` fixtures; not a new divergence.

No new real value/error bug, timeout, unsupported-feature crash, or
C-extension failure was found in batch4; no Rust fix was applied and no
expected/SQL/allowlist/register file was changed.

Evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w225-sql-extended-batch4/` —
root `README.md`, profile-all `env/` (including `excluded-tests.tsv`)/`logs/`/
`reports/`/`sql/<batch>/`, plus `profile-batch4/` with the separate
`--profile batch4` run. Preserved report hashes: profile all
`reports/extended-sql-report.json` SHA-256
`3881fb537a99b2f5261f33bbaa145c9d73414d8b4dc9f42b0f4d9f3274223cd8`,
`reports/extended-sql-report.md` SHA-256
`096adf92d12ea078ff42fbe92343acf90db210dfde08ae0de7b706fcb3af6f63`;
profile batch4 `profile-batch4/reports/extended-sql-report.json` SHA-256
`e16d45e63d9c682cecc4baab2f2a8488b96a20d8d73bf84ac37bf7ea1e86d7c8`,
`profile-batch4/reports/extended-sql-report.md` SHA-256
`f20fadf984fb2ab7bc6669f5b335205e020dc0f2323527999d18950142c6fa45`.
Same W199/W168 artifact and artifact/share hashes as W212/W216/W221, same
digest-pinned `postgres:18` image, Debian 13 aarch64 and
`postgresql-server-dev-18=18.7-1` + pinned `libpq5/libpq-dev=18.7-1`.
Exact commands are in each `env/commands.txt`; both ran `--check` first.

### W216 failure triage

No new value bug, internal error, new `+ERROR:` line, timeout, unsupported
feature, or C-extension requirement was found in the 8 new batch2 extended
failures; no Rust fix was applied and no allowlist/register/SQL/expected file
was touched. The 24 passing batch2 extended tests include `insert_conflict`,
`returning`, `fast_default`, `rules`, `rangefuncs`, `plancache`,
`functional_deps`, `polymorphism`, `hash_part`, `partition_info`, `indexing`,
`tuplesort`, `stats_ext`, `stats`, `alter_operator`, `amutils`, `cluster`,
`collate`, `object_address`, `oidjoins`, `reindex_catalog`, `xml`, `xmlmap`,
`sanity_check`.

| Failing test | Diff observation | Category | Disposition |
|---|---|---|---|
| `merge` | 6 hunks: MERGE trigger/NOTICE and RETURNING row order differs (no ORDER BY); EXPLAIN ANALYZE shows `actual: not counted`, omits Sort Method/Memory; query rows match | Unordered/nondeterministic fixture output + EXPLAIN ANALYZE instrumentation/format shape | Corpus fixture/explain follow-up; no value fix |
| `rowtypes` | 8 hunks: EXPLAIN index-only/bitmap vs seq-scan+sort; three `row_to_json` two-row outputs swap order without ORDER BY; values/rows match as multiset | Result-neutral plan-shape + unordered fixture output | Planner-parity/corpus follow-up |
| `partition_aggregate` | 19 EXPLAIN-only hunks: Finalize/Partial HashAggregate, Merge Append, parallel Aggregate/Gather vs Append/Sort/serial; result rows match | Result-neutral plan-shape + ratified parallel/Gather carve (§12) | Planner/parallel-parity follow-up |
| `partition_join` | 2 EXPLAIN-only hunks: Merge Append/Group vs Append/Sort, missing parallel Gather; query result rows match | Result-neutral plan-shape + parallel/Gather carve | Planner/parallel-parity follow-up |
| `partition_prune` | 11 EXPLAIN-only hunks: Memoize/parallel Append/Gather and plan shape (including expected errors unchanged); no new errors | Result-neutral plan-shape + parallel/Gather carve | Planner/parallel-parity follow-up |
| `explain` | 4 EXPLAIN hunks: generic_plan index vs seq scan, JSON plan fields/Parallel Aware/Gather Merge, Window storage fields vs pgrust `Gravity:` diagnostics; no new errors | EXPLAIN format/plan-shape (result-neutral) | EXPLAIN/planner-parity follow-up |
| `memoize` | 14 plan-shape hunks: Nested Loop/Memoize + Index Only Scan expected vs Merge Join/Seq Scan, aggregate shapes; results match | Result-neutral plan-shape | Planner-parity follow-up |
| `join_hash` | 19 hunks: parallel/Gather/Parallel Hash plan shape plus executor hash-batching stats differ (`original|final` 1|8 vs expected 1|2/1|4; final multibatch false vs true); count query results match (20000) | Plan-shape + parallel/Gather carve + executor hash-batching statistic difference (no user-visible value mismatch) | Planner/hash-join-batching follow-up; not a query value bug |

Known accepted baseline prerequisite failures remain visible and unchanged:
`create_index` (tie-order; `brin` and `catalog_xml`) and `geometry`
(tie-order 2 hunks; `catalog_xml`). They still created `tenk1_unique1` and the
geometry fixture objects, so all enabled extended tests ran; these are not new
divergences and are already covered by the 112-test accepted policy/register.

Remaining unselected upstream SQL corpus after W216: **39 of 233** tests
(112 baseline + 67 extended + 15 harness-excluded C/test_setup = 194; 39
unselected): `alter_table`, ICU/Linux/Windows collation (`collate.icu.utf8`,
`collate.linux.utf8`, `collate.windows.win1252`), `compression`, heavy COPY/
INSERT (`copy`, `copy2`, `copydml`, `copyencoding`, `copyselect`, `insert`),
`event_trigger`, `event_trigger_login`, `foreign_key`, `largeobject`,
`maintain_every`, `matview`, `numa`, `numeric_big`, `opr_sanity`, `plpgsql`,
`privileges`, `psql`, `psql_crosstab`, `psql_pipeline`, `publication`,
`rowsecurity`, `select_parallel`, `select_views`, `stats_import`,
`subscription`, `tablespace`, `temp`, `tsdicts`, `tsearch`, `vacuum_parallel`,
`window`, `with`, `write_parallel`.

## Lane deliverables

- `scripts/regress/run-extended-sql-regression.sh` — deterministic curated
  plan (`--plan`), offline validation (`--check`), no-Docker/no-write
  `--dry-run`, and live mode (`--bin-dir`, `--artifacts-dir`,
  digest-pinned `postgres:18` image, `--only-batch`, `--timeout`, `--strict`).
  Profiles: `all` (default, batch1+batch2+batch3+batch4 = 101 extended
  tests), `batch1` (W212), `batch2` (W216), `batch3` (W221), `batch4` (W225);
  bounds 10..110 extended / 130 total requested, per-batch max 20. Static
  `explicit_excluded_spec` table records the 5 non-runnable remaining tests
  with reasons; `--plan`/`--check` validate full 233-file corpus accounting
  (112 baseline + selected extended + 15 harness-excluded + 5 explicit).
  Live mode invokes the existing `scripts/regress/run-sql-regression.sh` per
  batch in one disposable container; it never modifies SQL/expected files,
  installs host packages, or uses broad Docker kill/prune. Raw results/diffs
  are copied into the artifacts directory; JSON + Markdown reports and hashes
  are generated offline from raw artifacts. Harness errors, missing/mismatched
  TAP results, missing reports/results, timeouts, and unexpected exit codes
  fail closed (exit 1); test failures are reported honestly and non-gating by
  default (exit 0, `completed-with-failures`), or exit 1 with `--strict`.
- `scripts/regress/test_extended_sql_regression.sh` — offline test suite (no
  Docker daemon/server/network; fake `DOCKER` stub writes synthetic raw batch
  artifacts): **208 passed, 0 failed** (W225 update; was 158). Covers profiles
  (`all`/`batch1`/`batch2`/`batch3`/`batch4`), explicit-exclusion
  overlap/duplicate/accounting negatives, help/usage refusals (unknown
  option, conflicting modes, bad timeout/platform/unpinned image/artifacts
  inside repo), `--plan`/`--check` no-Docker/no-apt and determinism, 112-name
  baseline parse/overlap/exclusion/prerequisite/bound checks, unknown-test and
  mutated-selection negative cases, dry-run no-Docker/no-files, report
  parser/JSON/Markdown/hash generation for pass/fail/skip, non-gating vs
  `--strict`, and fail-closed missing TAP/timeout/missing report/nonzero
  container exit/missing artifact cases.

## Selection rationale and plan

The extended tests are 35 upstream SQL tests **disjoint from the 112-test
baseline** (the script parses the baseline from
`scripts/ci/linux-full-regress.sh` and `--check` asserts 112 unique names, no
extended overlap, prerequisites only from the baseline, no `test_setup` or C
`regress.so` exclusions). W212 bounded its selection to 15-40 extended tests
(W216 raises the combined profile bound to 15-80) and chose them from upstream
`parallel_schedule`/SQL contents for bounded runtime,
no C-extension requirement, and coverage gaps not represented in the baseline:
DDL/constraints/sequences/generated columns, TID/bitmap/combocid/advisory-lock/
prepare/LIMIT/SRF-executor paths, SQL/JSON constructors/query functions/
`JSON_TABLE`/`jsonb_jsonpath`, BRIN bloom/multi access methods (with the
baseline `create_index` prerequisite for `tenk1_unique1`), and catalog/role/
GUC/password/security-label/reloptions/UTF-8 collation. Heavy/unsafe candidates
(`copy*`, `insert*`, `plpgsql`, `alter_table`, `window`, `with`, `privileges`,
`foreign_data`, C `regress.so` tests, ICU/Windows collation fixtures, and
extension/largeobject/tablespace tests) remain unselected.

| Batch | Timeout | Baseline prerequisite | Extended tests (all outside 112 baseline) |
|---|---:|---|---|
| `ddl` | 300s | none | `sequence identity create_table_like generated_stored generated_virtual truncate domain without_overlaps` |
| `query` | 300s | none | `limit prepare incremental_sort tid tidscan tidrangescan bitmapops combocid async advisory_lock predicate portals_p2` |
| `planner_json` | 300s | none | `sqljson sqljson_queryfuncs sqljson_jsontable jsonb_jsonpath groupingsets equivclass tsrf` |
| `brin` | 420s | `create_index` (baseline) | `brin_bloom brin_multi` |
| `catalog` | 300s | none | `collate.utf8 create_role password security_label guc reloptions` |

`test_setup.sql` is applied by `run-sql-regression.sh` for every batch as
before. The `brin` prerequisite runs first in the same fresh cluster and is
counted separately; it is the known baseline tie-order divergence, not an
extended test.

## Environment and artifact provenance

| Item | Value |
|---|---|
| Host | macOS arm64 (`Darwin 27.2.0`), Docker 29.8.2 arm64 |
| Container image | digest-pinned `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (`postgres:18`, Debian GNU/Linux 13 trixie, aarch64) |
| Server under test | W199 artifact `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art` (W168 arm64 `main_main/full` dist build; `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, initdb 18.6, bundled psql 18.6) |
| Artifact provenance | W168 arm64 `pgrust-0.4-beta-linux-aarch64.tar.gz`, SHA-256 `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae` (same W175/W199 binary set) |
| Artifact binary hashes | `postgres` `f360a12389b0e019cef2037310861f5752769146aaa9a391ec65490dedb01aa8`; `initdb` `d7344798b67808588deb50d8ec556370f4647908d31a4d891f13079e7bec1bb7`; `psql` `97231b94e06d0f8272a1a2e1e89fd4c31b51847cbfb73cd124725d30aab55d03`; `share/postgres.bki` `ba43fc265c5e477644ac7c28b1771e42d020ee76520cb80bf9a82074a9e90756`; 876 `share/` files manifest SHA-256 `a496a972a158be5bb0e90622c89c4a50795bd16e3b5d97c59405daa8e667158b` |
| Official PG18 tools | Debian PGDG `PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)`, `psql 18.7`, `postgresql-server-dev-18=18.7-1.pgdg13+5`; `gcc 14.2.0-19` (`build-essential=12.12`) |
| libpq pin | `libpq5=18.7-1.pgdg13+5`, `libpq-dev=18.7-1.pgdg13+5` (disposable container only; no host installs) |
| Other container packages | `libreadline-dev=8.2-6`, `libssl-dev=3.5.10-1~deb13u1`, `zlib1g-dev=1:1.3.dfsg+really1.3.1-1+deb13u1`, `python3=3.13.5-1`, `procps=2:4.0.4-9` |
| Corpus | Unmodified vendored `crates/postgres-18.6-reference/src/test/regress/` (233 `sql/*.sql`) |

Exact live command (also stored in `env/commands.txt`):

```bash
cd /Users/nx3/ws_outrepo/pgrust-wt/w212-sql-extended-coverage
bash scripts/regress/run-extended-sql-regression.sh --check
DOCKER=docker bash scripts/regress/run-extended-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art \
  --artifacts-dir /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended \
  --postgres-image postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  --pgdg-libpq-pin 18.7-1.pgdg13+5 --timeout 1800
```

## Live results table

| Batch | Extended | Prereq | Requested | PASS | FAIL | SKIP | Harness |
|---|---:|---:|---:|---:|---:|---:|---|
| `ddl` | 8 | 0 | 8 | 7 | 1 (`generated_virtual`) | 0 | ok |
| `query` | 12 | 0 | 12 | 10 | 2 (`limit`, `incremental_sort`) | 0 | ok |
| `planner_json` | 7 | 0 | 7 | 4 | 3 (`sqljson`, `groupingsets`, `tsrf`) | 0 | ok |
| `brin` | 2 | 1 | 3 | 2 (`brin_bloom`, `brin_multi`) | 1 (`create_index`, prerequisite) | 0 | ok |
| `catalog` | 6 | 0 | 6 | 6 | 0 | 0 | ok |
| **Total** | **35** | **1** | **36** | **29** | **7** | **0** | **ok** |

All 35 extended tests ran to completion with raw results; 29 matched upstream
expected output exactly, including `sequence`, `identity`, `create_table_like`,
`generated_stored`, `truncate`, `domain`, `without_overlaps`, all query-batch
tests except `limit`/`incremental_sort` (`prepare`, `tid`, `tidscan`,
`tidrangescan`, `bitmapops`, `combocid`, `async`, `advisory_lock`, `predicate`,
`portals_p2`), SQL/JSON (`sqljson_queryfuncs`, `sqljson_jsontable`,
`jsonb_jsonpath`), `equivclass`, BRIN bloom/multi, and all catalog tests
(`collate.utf8`, `create_role`, `password`, `security_label`, `guc`,
`reloptions`).

## Failure triage

No failure is a new value bug, internal error, timeout, unsupported/C-extension
failure, or fixture/prerequisite artifact. Each maps to an already-documented
policy category or a corpus query whose output is not SQL-deterministic:

| Failing test | Kind | Diff hunks / observed | Category | Disposition |
|---|---|---|---|---|
| `generated_virtual` | extended | 1 EXPLAIN-only hunk: `GROUPING SETS ... HAVING c=20` expected `HashAggregate` vs pgrust `Append` of per-group aggregates; result rows match | Result-neutral plan-shape | Known plan-shape policy category; planner-parity follow-up (no allowlist change) |
| `limit` | extended | 3 EXPLAIN-only hunks: `Index Scan using tenk1_unique2` expected vs `Result -> Sort -> Seq Scan` (also index-only scan vs HashAggregate); query results match | Result-neutral plan-shape | Planner-parity follow-up |
| `incremental_sort` | extended | 6 EXPLAIN-only hunks: parallel `Gather`/`Gather Merge`/`Parallel Seq Scan` expected vs serial `Seq Scan`/serial incremental sort; also index vs seq choices; results match | Result-neutral plan-shape + ratified parallel/Gather architectural carve (`docs/design/carve-ratifications.md` §12) | Parallel planner carve + planner-parity follow-up; not a value bug |
| `sqljson` | extended | 1 hunk: window `JSON_ARRAYAGG(bar) FILTER (...) OVER (PARTITION BY bar % 2)` over `VALUES` has no window `ORDER BY`: row order differs and array order `[3,5,5]` vs `[5,3,5]` for the same three values | Unordered/nondeterministic test output (no `ORDER BY` in window/query; same value multiset) | Corpus/plan-order fixture behavior; explicit `ORDER BY`/within-aggregate ordering cases pass; no engine fix |
| `groupingsets` | extended | 18 hunks: EXPLAIN shape (`Append` vs `MixedAggregate`/`HashAggregate`, scan choice, min/max InitPlan) plus unordered row order for queries without full `ORDER BY`; values/multisets match | Result-neutral plan-shape + unordered/tie-order output | Planner-parity follow-up; not a value bug |
| `tsrf` | extended | 3 hunks: `GROUP BY CUBE ... ORDER BY dataa/g` ties/output without full sort key reorder rows; `SELECT DISTINCT ON (g) ... generate_series(1,3)` without `ORDER BY` picks arbitrary input row per `g` (`(3,2,2)` vs `(5,1,2)`); results/deterministic cases match | Unordered/nondeterministic output (`DISTINCT ON` without `ORDER BY`) | Corpus fixture relies on unspecified row choice; not an engine value bug |
| `create_index` | baseline prerequisite in `brin` | 1 tie-order hunk: infinite-distance `ORDER BY f1 <-> '0,1'` swaps `(Infinity,1e+300)` / `(1e+300,Infinity)` | Known 112-test baseline tie-order divergence (accepted policy/register) | Unchanged baseline policy; prerequisite still created `tenk1_unique1`, so `brin_bloom`/`brin_multi` ran and passed |

Category totals for the 6 extended failures: 1 pure plan-shape
(`generated_virtual`), 3 plan-shape-dominant (`limit`, `incremental_sort`
including parallel/Gather carve, `groupingsets` including unordered rows), 2
unordered/nondeterministic fixture outputs (`sqljson`, `tsrf`). No trivial real
bug was found that warranted a pgrust Rust fix or a new regression test; no
fix was applied and no expected/SQL file was modified. The 112-test policy
baseline remains 99 PASS / 13 FAIL / 0 unexpected (W175/W208), and the
13-entry register is untouched.

## Gap list / follow-ups

- **Planner parity** remains the main extended-lane gap: index-only/index scan
  choice, incremental sort/Gather Merge/serial-vs-parallel paths, grouping
  sets `Append`/`MixedAggregate` shape, and min/max InitPlan selection. These
  affect `limit`, `incremental_sort`, `generated_virtual`, `groupingsets` and
  overlap existing baseline planner follow-ups.
- **Corpus queries without deterministic ordering** (`sqljson` window
  `JSON_ARRAYAGG`, `tsrf` `DISTINCT ON` without `ORDER BY`, partial `ORDER BY`
  ties) produce legal plan-dependent differences; future extended-lane
  semantic normalization could track these separately instead of raw byte
  comparison, but must not edit upstream SQL/expected files.
- **Coverage accounting:** 233 upstream `sql/*.sql` files are fully accounted
  for after W225: 112 policy baseline + 101 selected extended + 15 built-in
  harness exclusions (`test_setup` + 14 C `regress.so` tests) + 5 explicit
  static exclusions (`collate.icu.utf8`, `collate.linux.utf8`,
  `collate.windows.win1252`, `opr_sanity`, `select_views`) = 233, remaining
  unselected 0. Explicit exclusions are non-runnable fixtures/dependencies, not
  passing tests; `copy2` remains selected but has one diff hunk because its
  `widget` type fixture lives in harness-excluded `create_type`.
- **New W225 follow-ups:** `copy2` C-fixture gap (`create_type`/`widget`);
  `plpgsql` parallel/Gather plan-shape hunk; `psql` timing-sensitive
  rows-before-error streaming case (passed in final runs, observed once in
  reconnaissance); `create_am` prerequisite requires `create_index` fixtures
  (now encoded).
- **Automation:** the extended lane is not wired into `verify-all.sh` or
  workflows (out of W212 scope; 112-test policy gate unchanged). Hosted
  Actions remain disabled on the fork; this evidence is local arm64 Docker
  only (no x86_64 run, no artifact rebuild).
- **Known 112 baseline prerequisite failure:** `brin` batch includes
  `create_index` only for `tenk1_unique1`; its accepted tie-order diff stays
  visible as a prerequisite failure in the extended report and is not a new
  divergence.
