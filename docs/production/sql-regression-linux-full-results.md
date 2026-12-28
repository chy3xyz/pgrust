# Linux full-feature SQL regression results (upstream PostgreSQL 18.6 corpus vs pgrust)

Status: W49 deliverable (2026-12-22), branch `swarm/w49-linux-sql-regress`.
This records a live Linux **aarch64** run of the 112-test expanded SQL
regression selection against the read-only full-feature (`main_main/full`)
`fast-profile` pgrust artifact. It is local Docker evidence, not a GitHub
Actions run, and is not a pass claim.

**Result: 112 unique upstream tests attempted → 99 PASS / 13 FAIL** (0
script-reported skips) on Linux aarch64 full-feature build. `euc_kr` now
**PASSES** (the W35 plain-build failure is gone), and all 13 remaining
failures are the same tests and categories as the macOS 98/14 baseline (W41
triage) minus `euc_kr`: **no new Linux-only failures** were observed.

This is a bounded 112-test subset and does not run the complete upstream
`parallel_schedule` corpus. No expected outputs or test SQL were modified.
pgrust remains `v0.4-beta` and is not recommended for production use.

## W175 fresh current-main run and semantic classification (2026-12-23)

Status: W175 follow-up on branch `swarm/w175-sql-regression-semantic` based on
main `c1b403aa53`. This reran the same unmodified nine-batch 112-test selection
in Linux Docker (`postgres:18`, aarch64) and machine-checked every diff hunk
against the expected outputs. No expected output, test SQL, or Rust source was
edited.

- **Fresh result: 112 unique tests -> 99 PASS / 13 FAIL / 0 unexpected / 0
  conflicts / 0 missing / 0 error markers.** Raw evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w175-sql-semantic/` (9 batches
  under `sql/` with `pg_regress.log`, `regression.diffs`, preserved
  `results/*.out`, logs and reports; policy summary generated
  `2026-12-23T13:43:14Z` UTC). `scripts/ci/linux-full-regress.sh --modes sql
  --semantic-report` returned 0 and the policy gate stayed PASS; the optional
  semantic report is additional evidence and does not change the policy gate
  allowlist/exit rules.
- **Artifact provenance (honest profile note):** W175 reused the W168 arm64
  `main_main/full` tarball built from clean commit
  `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (tarball SHA-256
  `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`,
  `BUILD_INFO.json` profile `dist`, features `main_main/full`, target
  `aarch64-unknown-linux-gnu`). `git diff f1f6ea6c2e..c1b403aa53` changes only
  docs, scripts, `.github/workflows/`, and `RELEASE_CHECKLIST.md` — no crates,
  `Cargo.toml`, or `Cargo.lock` — so the server binary code is identical to
  current main. Unpacked artifact binary SHA-256: `postgres`
  `f360a12389b0e019cef2037310861f5752769146aaa9a391ec65490dedb01aa8`,
  `initdb` `d7344798b67808588deb50d8ec556370f4647908d31a4d891f13079e7bec1bb7`,
  `psql` `97231b94e06d0f8272a1a2e1e89fd4c31b51847cbfb73cd124725d30aab55d03`.
  This is a `dist` artifact rather than the W49 `fast-profile` reference; SQL
  outcomes matched 99/13, but future reference runs should rebuild
  `fast-profile` with an isolated cache if profile parity is required.
- **Semantic verifier:**
  `scripts/regress/analyze_sql_divergences.py` (stdlib Python 3, unmodified
  expected/SQL inputs) plus 23 offline synthetic-fixture tests
  `scripts/regress/test_analyze_sql_divergences.py` wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`. It parses expected/actual
  psql table/diagnostic blocks (including psql alternate expected variants such
  as `prepared_xacts_1.out`), verifies non-`EXPLAIN` result row multisets and
  `ORDER BY` tie-key sequences, separates `EXPLAIN` plan-shape blocks, reports
  the narrow `aggregates`/`sysviews` deltas explicitly, and fails closed on any
  value/missing-row mismatch, added `ERROR`/`FATAL`/`PANIC` marker, missing
  known test, or unclassified diff hunk.
- **Classification of the fresh run:** 112 test statuses = 99
  `result-equivalent`, 4 `tie-order`, 7 `plan-shape`, 2
  `plan-dependent-architectural`, 0 `mismatch`. All **118** pg_regress diff
  hunks classified, 0 unclassified hunks, 0 real result mismatches:
  `explain-shape=105`, `tie-order=6`, `unordered-order=3`,
  `explain-shape+unordered-order=2`,
  `explain-shape+plan-dependent-balk=1`, `sysviews-caller-tuples=1`.
  - Tie/unordered (`inet` 2 tie hunks; `geometry` 2 tie hunks; `create_index`
    1 tie hunk in D and 1 in F4; `updatable_views` 1 unordered hunk for
    `SELECT * FROM v1 WHERE b=8`): row multisets equal and `ORDER BY` key
    sequences unchanged within tie groups.
  - Planner shape (`select_distinct` 6 hunks incl. 1 mixed with unordered row
    order; `select_distinct_on` 1; `subselect` 14; `union` 8 in this run;
    `join` 53 incl. 1 unordered full-join result; `portals` 3; `btree_index`
    6 incl. 1 unordered-plus-explain mixed): all non-`EXPLAIN` results
    verified expected-equivalent; `EXPLAIN` text differences remain
    plan-shape only.
  - `aggregates` 19 hunks (18 `EXPLAIN` + hunk 16 with `EXPLAIN` and
    `plan-dependent-balk`): ordinary aggregate results match; `SELECT
    balk(hundred) FROM tenk1;` expected NULL vs actual `495000` is reported as
    an explicit parallel/Gather plan-dependent semantic delta, not a full pass.
  - `sysviews` 1 hunk: all other output matches; only `Caller tuples` expected
    1 `Bump` row vs actual 0 rows is reported as the architectural delta.
- **Run-to-run note:** two fresh W175 runs both produced 99 PASS / 13 FAIL / 0
  unexpected. The unordered `union` query
  `select x from (values (array[1, 2]), ...)` happened to match expected row
  order in the archived run (8 hunks) and had swapped an unordered row in the
  earlier run (9 hunks); the verifier classifies both as plan-shape with
  non-`EXPLAIN` results multiset-equivalent. Archived report hashes:
  semantic Markdown
  `4ed56ea6c26a6b021ecd59014e498fd3630f3731fe239ce53fd461164190dd49`,
  semantic JSON
  `1b46a233a4ef9c11a52dcc53fed4776b333a325aabcb1d6621c570bab46f2519`,
  policy summary
  `4e0246e8e060490b8d1b9934222cd25da3b604d88d661e445270de9613c81491`.
  The per-test full SHA-256 results and diff hashes are recorded in the
  archived JSON report. Owner ratifications for plan-shape, parallel/Gather,
  and `sysviews` remain pending (see
  [`regression-divergence-policy.md`](regression-divergence-policy.md)); W175
  does not ratify any carve.

## Environment

| Item | Value |
|---|---|
| Docker host | macOS arm64 (`Darwin 27.2.0`), Docker 29.8.2 |
| Container image | `postgres:18` (`5bf055c7e002`), Debian GNU/Linux 13 (trixie), glibc `2.41-12+deb13u6`, Linux aarch64 (OrbStack kernel) |
| Server under test | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile` mounted read-only at `/artifacts` in the container |
| pgrust binaries | `postgres` 114,945,360 bytes SHA-256 `d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851`; `initdb` SHA-256 `fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906`; staged `share/` (876 files) |
| pgrust versions | `postgres`: `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; `initdb`: `initdb (pgrust) 18.6`; `psql`: `psql (PostgreSQL) 18.6 (pgrust)` |
| Build profile / features | `fast-profile` with `--features main_main/full` (includes `cjk-encodings`, `pagepool-global`, `pgcrypto`, `parquet-codecs`, `snowball-languages`, `contrib`, `vendored-openssl`; `native-code` default). See [`full-feature-build-results.md`](full-feature-build-results.md). |
| Official PG18 tools | Image's `/usr/lib/postgresql/18/bin` (`pg_config`, `psql`, headers): `PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)`, `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)` |
| Compiler | `gcc (Debian 14.2.0-19) 14.2.0` (installed in container) |
| Regression corpus | Unmodified vendored `crates/postgres-18.6-reference/src/test/regress/` (233 `sql/`, 265 `expected/`, vendored 18.6 `pg_regress.c`/`pg_regress_main.c`) |
| Unprivileged user | Existing container user `postgres` (uid 999); initdb and server run as non-root |

## Container provisioning and tool-build method

The pgrust Linux binary runs directly in the `postgres:18` image (newer glibc
is backward compatible with the bookworm-built binary). The image has
`pg_config`/`psql`/libpq runtime but lacks headers and a C compiler, so the
driver build dependencies were installed inside the disposable container only
(no host package installs):

```sh
docker run -d --name w49-sqlregress \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w49-linux-sql-regress:/repo:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile:/artifacts:ro \
  -w /repo postgres:18 sleep infinity

docker exec w49-sqlregress bash -c '
  set -e
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential postgresql-server-dev-18 python3 procps
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libselinux1-dev libzstd-dev liblz4-dev libxslt1-dev libxml2-dev \
    libpam0g-dev libkrb5-dev zlib1g-dev libreadline-dev libnuma-dev libssl-dev
  # postgresql-server-dev-18 pulled libpq-dev/libpq5 19.0 from trixie-pgdg;
  # pin both to the PG18.7 toolchain that the image tools use.
  DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends \
    libpq5=18.7-1.pgdg13+5 libpq-dev=18.7-1.pgdg13+5
'
```

`pg_regress` is compiled from vendored 18.6 source against the Debian PG18.7
headers/libs into each run directory by
`scripts/regress/run-sql-regression.sh`; the resulting binary reports
`pg_regress (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)`. The script's
fixture/cluster/client behavior is unchanged from
[`sql-regression-live-results.md`](sql-regression-live-results.md): official
PG18 `psql` is the `pg_regress --bindir` client, `test_setup.sql` is applied
separately (1 expected `regress.so` error logged, essential tables verified),
and each batch uses a fresh disposable cluster (`initdb --no-locale --encoding
UTF8 -U postgres -A trust`, unix socket only, dynamic port,
`io_method=sync`, `max_stack_depth=60000`, `shared_buffers=16MB`,
`ulimit -s 65520`, `RUST_MIN_STACK=33554432`).

### Minimal Linux compatibility fix in `scripts/regress/run-sql-regression.sh`

Debian splits PostgreSQL's include/lib layout differently from Homebrew, so
the original compile command failed on Linux:

1. `pg_config --includedir` is `/usr/include/postgresql`, while
   `--includedir-server` is `/usr/include/postgresql/18/server`. The script
   only added `-I$inc/server` (which does not exist on Debian), so
   `common/fe_memutils.h` was not found. Fix: also pass
   `-I$inc_server` from `pg_config --includedir-server`, keeping the original
   `internal` include first for the Homebrew/macOS layout.
2. `pg_config --libdir` is `/usr/lib/aarch64-linux-gnu`, while
   `--pkglibdir` is `/usr/lib/postgresql/18/lib` where `libpgcommon.a` and
   `libpgport.a` live. Fix: also pass `-L$pkglib` from
   `pg_config --pkglibdir`. Debian's `pg_config --libs` also references
   libselinux/zstd/lz4/xslt/pam/krb5/readline/numa dev libraries, provisioned
   in the container via the apt command above.

The change is additive/ordering-safe for macOS:
`inc_server` equals `$inc/server` and `pkglib` equals `$lib` on the Homebrew
layout. Validation: `bash -n script` (macOS bash 3.2.57 and system bash),
`/bin/bash -n`, `shellcheck 0.12.0` clean, and a host macOS compile with the
same updated flags against `/Users/nx3/hb/bin/pg_config` produced
`pg_regress (PostgreSQL) 18.7 (Homebrew)` (host default `internal` headers
retained first). Linux dry-run and live smoke (`boolean,euc_kr`) also passed.

## Test selection and exclusions

The 112 unique tests are the exact union of the W35 batches documented in
[`sql-regression-expanded-results.md`](sql-regression-expanded-results.md),
with `gin` run separately as in W37 (`G` below). Built-in harness exclusions
(`test_setup` fixture plus the 15 C `regress.so` tests) were not requested;
script-reported skips = 0. The explicit exclusions (huge data loads, extension-
or restart-dependent tests, out-of-scope schedules) remain as listed in the
expanded-results methodology; no expected output or SQL was edited.

Batches executed inside the container (fresh `--work-dir` per batch; all
tests unmodified):

```sh
run_batch A 600 "boolean,char,name,varchar,text,int2,int4,int8,oid,float4,float8,bit,numeric,txid,uuid,enum,money,rangetypes,pg_lsn,regproc"
run_batch B 900 "rangetypes,strings,md5,numerology,point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,inet,macaddr,macaddr8,multirangetypes"
run_batch C 900 "point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,geometry,horology,tstypes,regex,misc_sanity,comments,expressions,unicode,xid,mvcc,database,euc_kr"
run_batch D 900 "create_misc,create_operator,create_procedure,create_table,create_schema,create_index,create_index_spgist,index_including,index_including_gist,create_aggregate,create_function_sql,create_cast,constraints,select,inherit,typed_table,vacuum,drop_if_exists,updatable_views,roleattributes,create_am,hash_func,errors,infinite_recurse"
run_batch E 900 "create_misc,create_aggregate,select_into,select_distinct,select_distinct_on,select_implicit,select_having,subselect,union,case,join,aggregates,transactions,random,portals,arrays,btree_index,hash_index,update,delete,namespace,prepared_xacts"
run_batch F2 600 "json,jsonb,jsonpath,jsonpath_encoding,json_encoding,sysviews,dependency,dbsize,tablesample,init_privs,drop_operator,replica_identity"
run_batch F3 180 "gist,spgist"
run_batch F4 240 "create_index,brin"
run_batch G 180 "gin"
```

where each `run_batch` invokes:

```sh
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /artifacts --pg-bin /usr/lib/postgresql/18/bin \
  --tests "$tests" --timeout "$timeout" \
  --work-dir "/tmp/w49final3/$name" --report "/tmp/w49final3/reports/$name.md"
```

The clean final run was invoked from the host under `caffeinate` to avoid the
shared host's macOS Maintenance Sleep:

```sh
caffeinate -dimsu docker exec -u postgres w49-sqlregress \
  bash /tmp/w49final3/run-all.sh
```

The full sequence completed in ~52 s wall time (2026-12-22T05:57:27Z to
05:58:19Z), with each batch 3–16 s.

## Batch results

| Batch | Tests attempted | PASS | FAIL | SKIP | pg_regress rc | Wall |
|---|---:|---:|---:|---:|---:|---:|
| A types | 20 | 20 | 0 | 0 | 0 | 5 s |
| B group 2 | 21 | 20 | 1 (`inet`) | 0 | 1 | 4 s |
| C group 3 + geometry/time deps | 25 | 24 | 1 (`geometry`) | 0 | 1 | 5 s |
| D DDL/index | 24 | 22 | 2 (`create_index`, `updatable_views`) | 0 | 1 | 16 s |
| E select/DML | 22 | 14 | 8 | 0 | 1 | 6 s |
| F2 JSON/catalog | 12 | 11 | 1 (`sysviews`) | 0 | 1 | 3 s |
| F3 gist/spgist | 2 | 2 | 0 | 0 | 0 | 5 s |
| F4 create_index+brin | 2 | 1 | 1 (`create_index`) | 0 | 1 | 3 s |
| G gin | 1 | 1 | 0 | 0 | 0 | 5 s |
| **Unique union** | **112** | **99** | **13** | **0** | — | **~52 s total** |

Accounting for reruns/prerequisites: `rangetypes` appears in A and B; the
geometry/time prerequisite tests appear in B and C; `create_misc` and
`create_aggregate` appear in D and E; `create_index` appears in D and F4;
`brin` passes only when `create_index` runs first (selection prerequisite
artifact, as in W35/W41); all repeated test statuses were consistent across
batches.

### PASS (99)

- **Types / expressions / catalog (50 new)**: `boolean`, `char`, `name`,
  `varchar`, `text`, `int2`, `int4`, `int8`, `oid`, `float4`, `float8`, `bit`,
  `numeric`, `txid`, `uuid`, `enum`, `money`, `rangetypes`, `pg_lsn`,
  `regproc`, `strings`, `md5`, `numerology`, `point`, `lseg`, `line`, `box`,
  `path`, `polygon`, `circle`, `date`, `time`, `timetz`, `timestamp`,
  `timestamptz`, `interval`, `macaddr`, `macaddr8`, `multirangetypes`,
  `horology`, `tstypes`, `regex`, `misc_sanity`, `comments`, `expressions`,
  `unicode`, `xid`, `mvcc`, `database`, `euc_kr`
- **DDL/index (22 new)**: `create_misc`, `create_operator`,
  `create_procedure`, `create_table`, `create_schema`,
  `create_index_spgist`, `index_including`, `index_including_gist`,
  `create_aggregate`, `create_function_sql`, `create_cast`, `constraints`,
  `select`, `inherit`, `typed_table`, `vacuum`, `drop_if_exists`,
  `roleattributes`, `create_am`, `hash_func`, `errors`, `infinite_recurse`
- **Select/DML (12 new)**: `select_into`, `select_implicit`,
  `select_having`, `case`, `transactions`, `random`, `arrays`, `hash_index`,
  `update`, `delete`, `namespace`, `prepared_xacts`
- **JSON/access-method/catalog (11 new)**: `json`, `jsonb`, `jsonpath`,
  `jsonpath_encoding`, `json_encoding`, `dependency`, `dbsize`,
  `tablesample`, `init_privs`, `drop_operator`, `replica_identity`
- **Remaining (4 new)**: `gist`, `spgist`, `brin`, `gin`

### FAIL (13) — same tests/categories as macOS baseline

| Test | Failure category / evidence on Linux |
|---|---|
| `inet` | Tie/unordered row order only: same two `ORDER BY i` swaps of `10.0.0.0/32` vs `10.0.0.0/8` at `i = 10.1.2.3/8`; 2 hunks, values/multiset identical. |
| `geometry` | Tie/unordered row order only: same circle-row swaps at `Infinity`/`NaN` distance; 2 hunks. |
| `create_index` | Tie/unordered row order only: `(Infinity,1e+300)` / `(1e+300,Infinity)` swap at infinite distance; 1 hunk (same in D and F4). |
| `updatable_views` | Unordered row output only: `SELECT * FROM v1 WHERE b=8` returns the same 4 rows in a different order; 1 hunk. |
| `select_distinct` | Planner/`EXPLAIN` shape (+ unordered/parallel subset): 6 hunks; result sets match. |
| `select_distinct_on` | Planner/`EXPLAIN` shape only: 1 hunk. |
| `subselect` | Planner/`EXPLAIN` shape only (plus unguaranteed row order if any): 14 hunks; no `leader_tls`/internal error. |
| `union` | Planner/`EXPLAIN` shape (+ parallel subset): 9 hunks; set values match. |
| `join` | Planner/`EXPLAIN` shape + unordered full-join rows: 53 hunks; no D1018 refusal / `leader_tls` error. |
| `aggregates` | Planner/`EXPLAIN` shape + parallel/Gather architecture (`balk` NULL vs serial `495000`): 19 hunks. |
| `portals` | Planner/`EXPLAIN` shape only: 3 hunks. |
| `btree_index` | Planner/`EXPLAIN` shape + unordered rows: 6 hunks. |
| `sysviews` | Architectural/emulation gap: 1 hunk, `pg_backend_memory_contexts WHERE name='Caller tuples'` returns 0 rows expected 1. |

All 13 match the dispositions and root causes in
[`sql-regression-triage.md`](sql-regression-triage.md). Diff scan of the final
Linux output found **no** added `ERROR:`, `FATAL:`, `panic`, `leader_tls`,
`gravity: refused ... D1018`, or missing conversion-module lines; the only
`FATAL: terminating connection due to administrator command` lines in server
logs are the harness's expected clean shutdown signals. Server startup logs
report `LOG:  starting pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on Linux
aarch64.

## `euc_kr` result (W48 follow-up closed)

This was the only intentional delta from the W35/macOS plain-build baseline.
On the full-feature Linux artifact `euc_kr` now matches upstream exactly, with
no diff hunk:

```text
ok 25        - euc_kr                                      6 ms
SELECT POSITION(
        convert_from('\xbcf6c7d0', 'EUC_KR') IN
        convert_from('\xb0fac7d02c20bcf6c7d02c20b1e2bcfa2c20bbee', 'EUC_KR'));
 position
----------
        5
(1 row)
```

This confirms `main_main/full` (`cjk-encodings`) closes the missing
`utf8_and_euc_kr` conversion gap end-to-end under the real upstream
`pg_regress` test, not only the W48 standalone query probe. Plain default
builds remain without CJK conversion modules and are expected to fail
`euc_kr` until/unless the feature profile changes; do not add a permanent
harness exclusion for it.

## Representative diffs (final Linux run, unmodified excerpts)

### Tie/unordered order (`inet`, `geometry`, `create_index`, `updatable_views`)

```diff
@@ -465,8 +465,8 @@  (inet)
       c      |      i
 -------------+-------------
  10.0.0.0/8  | 9.1.2.3/8
- 10.0.0.0/32 | 10.1.2.3/8
  10.0.0.0/8  | 10.1.2.3/8
+ 10.0.0.0/32 | 10.1.2.3/8
  10.0.0.0/8  | 10.1.2.3/8

@@ -186,8 +186,8 @@  (create_index)
  (10,10)
  (-5,-12)
  (5.1,34.5)
- (Infinity,1e+300)
  (1e+300,Infinity)
+ (Infinity,1e+300)
  (NaN,NaN)
```

### `sysviews` missing `Caller tuples` memory context

```diff
 select type, name, total_bytes > 0, total_nblocks, free_bytes > 0, free_chunks
 from pg_backend_memory_contexts where name = 'Caller tuples';
- type |     name      | ?column? | total_nblocks | ?column? | free_chunks
--------+---------------+----------+---------------+----------+-------------
- Bump | Caller tuples | t        |             2 | t        |           0
-(1 row)
+ type | name | ?column? | total_nblocks | ?column? | free_chunks
+------+------+----------+---------------+----------+-------------
+(0 rows)
```

### Planner/`EXPLAIN` shape (`aggregates`, `join`, `subselect`, `select_distinct`, etc.)

```diff
 explain (costs off)
   select min(unique1) from tenk1;
-                         QUERY PLAN
-------------------------------------------------------------
- Result
-   InitPlan 1
-     ->  Limit
-           ->  Index Only Scan using tenk1_unique1 on tenk1
-                 Index Cond: (unique1 IS NOT NULL)
-(5 rows)
+       QUERY PLAN
+-------------------------
+ Aggregate
+   ->  Seq Scan on tenk1
+(2 rows)
```

The full E-batch diffs are 111 hunks across eight tests
(`select_distinct` 6, `select_distinct_on` 1, `subselect` 14, `union` 9,
`join` 53, `aggregates` 19, `portals` 3, `btree_index` 6). No value-changing
internal errors or hangs occurred; `infinite_recurse` passed in ~5.5 s and
`gin` passed in ~0.4–0.6 s (no timeout/hang).

## Comparison to macOS debug baseline

| | macOS arm64 W41 baseline | Linux aarch64 W49 full-feature |
|---|---|---|
| Server build | plain dev-profile (`target/debug`) | `fast-profile` + `main_main/full` |
| Tests attempted (unique) | 112 | 112 |
| PASS | 98 | **99** |
| FAIL | 14 | **13** |
| SKIP (script-reported) | 0 | 0 |
| `gin` | PASS (W37 retraction) | PASS |
| `json` | PASS (W40 fix) | PASS |
| `euc_kr` | FAIL (plain build lacks `cjk-encodings`) | **PASS** |
| Remaining failures | `inet geometry create_index updatable_views select_distinct select_distinct_on subselect union join aggregates portals btree_index sysviews` | identical 13 tests |
| New Linux-only failures | — | **0** |

The +1 PASS / −1 FAIL delta is entirely `euc_kr`. The 13 remaining failures
have the same tests, same diff categories, and same representative hunks as
the macOS baseline (the macOS docs' W35 historical count was 96/16 before
W37 `gin` and W40 `json` fixes). No locale, aarch64-endianness, glibc, or
PG18.7-vs-18.6 corpus artifact changed any test outcome.

## Limitations and honest notes

- **Local Docker evidence only**: not a GitHub Actions run; only aarch64
  Linux was tested. Linux x86_64, release/dist profile, and `strip`/LTO
  packaging remain unvalidated.
- **Host Maintenance Sleep**: a first clean-script attempt at 05:17Z without
  `caffeinate` hit macOS Maintenance Sleep during Batch D; its wall time
  inflated to 2369 s and `pg_regress` timed out (`rc=124`) on
  `infinite_recurse` even though the other batches were 3–9 s. `pmset -g log`
  confirmed the sleep intervals. The entire 112-test sequence was then rerun
  cleanly under `caffeinate -dimsu` (05:57:27Z–05:58:19Z, all batches 3–16 s)
  and all results above are from that undamaged run. The first damaged attempt
  is classified as environmental, not a product timeout.
- **Subset, not full schedule**: 112 of 233 SQL files; the complete
  `parallel_schedule` (including extension/restart/large-data/parallel tests)
  was not run.
- **Version skew (same as macOS)**: vendored `pg_regress`/corpus source is
  PostgreSQL 18.6 while compiled/linked against Debian PostgreSQL 18.7
  headers/libs; the driver reports 18.7. Debian's default `libpq-dev` from
  `trixie-pgdg` was 19.0, so `libpq5`/`libpq-dev` were explicitly downgraded
  to `18.7-1.pgdg13+5` in the container to avoid mixing PG19 frontend headers
  with PG18 server headers. A stale first attempt with PG19 `internal/c.h`
  exposed a signal-signature mismatch; pinning PG18.7 resolved it and the
  final script keeps `internal` headers first for macOS compatibility.
- **Client**: official PG18 `psql` remains default client; pgrust's bundled
  `psql` was not the driver for these tests.
- **Exclusions**: `test_setup` and the 15 C `regress.so` tests remain excluded
  by the harness as documented; no expected output normalization was applied.
- **Temporary evidence** outside the repo: full per-batch reports and
  `regression.diffs` were captured under the host temp dir
  `/private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w49-linux-sql-regress-final/`
  (reports, diffs-B/C/D/E/F2/F4, run-all.out); disposable container and
  in-container work directories were removed after validation.

## Recommended next steps

1. Keep the Linux full-feature run as the reference build-profile evidence for
   SQL regression; if plain builds are shipped, document `euc_kr` as a
   plain-profile failure rather than a product defect (or enable
   `cjk-encodings` in the shipped profile).
2. Use the accepted-divergence/parallel-Gather owner rulings from W41 to turn
   the 13 known failures into either fixes (planner parity, `sysviews`
   memory-context emulation, tie-order policy) or a narrow tie/plan-aware
   comparison gate; do not hide whole tests or value mismatches.
3. Add a bounded Linux x86_64 and release-profile run of the same 112-test
   selection, and schedule `scripts/regress/run-sql-regression.sh` in CI with
   `caffeinate`-equivalent runner sleep prevention (CI runners do not sleep)
   and explicit PG18 `postgresql-server-dev`/`libpq-dev` pins.

> **Update (W176 cross-platform follow-up, 2026-12-23):** the 112-test SQL
> regression baseline and policy are unchanged (no SQL/expected-output edits).
> `scripts/ci/linux-full-regress.sh` now defaults to digest-pinned
> `rust@sha256:a339861...`/`postgres@sha256:5bf055c7...` images, accepts
> `--platform` for every container run, pins `libpq5`/`libpq-dev` to
> `18.7-1.pgdg13+5` in the isolation container as well as SQL, and fixes rustup
> installation when a registry-only `--cargo-home` cache is mounted at
> `/cargo`. The scheduled `linux-regress.yml` lane is digest/`--platform`
> pinned, but hosted Actions remain disabled (HTTP 422); W176's local x86_64
> run covers build+isolation, not a new SQL run. See
> [`isolation-linux-results.md`](isolation-linux-results.md) and
> `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w176-isolation/`.


## W208 addendum (2026-12-28): ratified divergence register + always-on semantic gate

Owner dispositions for all 13 remaining failures are now recorded in
`scripts/regress/sql_divergence_register.json` (schema
`pgrust-sql-divergence-register/v1`, 13 entries, 118-hunk budget):
4 tie/unordered countersigned baseline rows (`inet`, `geometry`,
`create_index`, `updatable_views`); 7 result-neutral plan-shape accepted rows
(`select_distinct`, `select_distinct_on`, `subselect`, `union`, `join`,
`portals`, `btree_index`) with re-open triggers and non-blocking planner-parity
follow-ups; `aggregates` parallel/Gather carve (`carve-ratifications.md` §12);
`sysviews` Gravity memory-context carve (§13). No expected outputs or SQL were
modified.

`scripts/ci/linux-full-regress.sh` now always enforces the hunk-level semantic
gate (`analyze_sql_divergences.py --register ... --expected-total 112`) after
the raw policy gate; `--semantic-report` is a legacy no-op. The gate rejects
status mismatches, labels outside the register, hunk-budget overflow, missing
or extra register entries, value/multiset changes, added error/panic/refusal
markers, and unclassified hunks; exact matches are improvements. Offline
analyzer tests are **30** (23 original + 7 register/loader/CLI cases). Running
the updated analyzer with the register against the preserved W175 evidence
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w175-sql-semantic/`, 112 tests)
returns exit 0 with `register_issue_count=0` and decision counts
`tie-or-unordered:accepted-baseline=4`,
`plan-shape:accepted-result-neutral-plan-shape=7`,
`parallel-gather-architecture:architectural-carve=1`,
`gravity-memory-context:architectural-carve=1`, 118 classified hunks and 0
real mismatches. This is an analyzer/gate validation against preserved W175
raw results; it is not a new live Docker `pg_regress` run and does not change
the raw 99 PASS / 13 FAIL baseline. Hosted CI remains disabled on the fork.
