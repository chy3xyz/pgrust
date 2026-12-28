# Extended upstream SQL regression results (W212, non-gating)

Status: W212 deliverable (2026-12-28), branch
`swarm/w212-sql-extended-coverage`, base `c901d87029`. This adds a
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

## Lane deliverables

- `scripts/regress/run-extended-sql-regression.sh` — deterministic curated
  plan (`--plan`), offline validation (`--check`), no-Docker/no-write
  `--dry-run`, and live mode (`--bin-dir`, `--artifacts-dir`,
  digest-pinned `postgres:18` image, `--only-batch`, `--timeout`, `--strict`).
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
  artifacts): **88 passed, 0 failed**. Covers help/usage refusals (unknown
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
`regress.so` exclusions). Selection is bounded to 15-40 extended tests and
chosen from upstream `parallel_schedule`/SQL contents for bounded runtime,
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
- **Coverage gap:** 233 upstream `sql/*.sql` files total; after 112 baseline +
  35 extended + 15 harness-excluded (`test_setup` + 14 C `regress.so` tests),
  71 remain unselected (heavy data-load/copy/insert/plpgsql/window/with/
  alter_table/privileges/foreign_key, extension/contrib/tablespace/largeobject/
  event_trigger/publication/subscription, ICU/Windows collation, partition/
  partition_prune/indexing/stats/tuplesort/memoize/explain/expression-heavy
  planner suites, etc.). This lane is intentionally bounded, not full-corpus.
- **Automation:** the extended lane is not wired into `verify-all.sh` or
  workflows (out of W212 scope; 112-test policy gate unchanged). Hosted
  Actions remain disabled on the fork; this evidence is local arm64 Docker
  only (no x86_64 run, no artifact rebuild).
- **Known 112 baseline prerequisite failure:** `brin` batch includes
  `create_index` only for `tenk1_unique1`; its accepted tie-order diff stays
  visible as a prerequisite failure in the extended report and is not a new
  divergence.
