# Live SQL regression baseline (upstream PostgreSQL 18.6 corpus vs pgrust)

Status: W31 deliverable (2026-12-22). Expanded 112-test follow-up (W35):
`docs/production/sql-regression-expanded-results.md`. This document records the first live run
of the real upstream PostgreSQL SQL regression suite (`pg_regress` + vendored
`crates/postgres-18.6-reference/src/test/regress` SQL/expected corpus) against
a disposable pgrust cluster on macOS arm64.

This is a **baseline**, not a pass claim and not production evidence. The
runner executes unmodified upstream SQL and compares against unmodified
upstream expected outputs; it does not normalize diffs to hide mismatches.
The smoke and extended subsets below are small, and the full upstream schedule
has not been run.

## Host and build under test

- Host: macOS arm64 (Darwin 27.2.0, Apple clang 21.0.0).
- pgrust binaries (read-only use of the W24 dev build):
  `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug`
  (`postgres`, `initdb`, `psql`, staged `share/`).
- Reported versions:
  - `postgres --version`: `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`
  - `initdb --version`: `initdb (pgrust) 18.6`
  - `psql --version`: `psql (PostgreSQL) 18.6 (pgrust)`
  - live `SELECT version()`: `PostgreSQL 18.6 (pgrust 0.4-beta, build bd3510b)`
- Official PostgreSQL tools used to build/run the driver:
  `/Users/nx3/hb/bin` (Homebrew PostgreSQL 18.7; `pg_config`,
  `psql (PostgreSQL) 18.7 (Homebrew)`, headers/libs under
  `/Users/nx3/hb/include/postgresql@18` and
  `/Users/nx3/hb/lib/postgresql@18`).
- Vendored corpus/driver source:
  `crates/postgres-18.6-reference/src/test/regress/` (unmodified; 233 `sql/`
  files, 265 `expected/` files, `parallel_schedule`, `data/`, `pg_regress.c`,
  `pg_regress_main.c`).

## Tool build method

`pg_regress` is compiled from the vendored 18.6 `pg_regress.c` +
`pg_regress_main.c` against the official PG18 headers/libs, into the run
directory (reused if an explicit `--work-dir` already contains the binary).
The compile recipe discovered during this work:

1. Generate a temporary `pg_config_paths.h` with `PGBINDIR`, `PKGLIBDIR`, etc.
   from `pg_config` (the vendored tree has no generated header).
2. Compile with frontend + server include paths
   (`$includedir/internal`, `$includedir/server`, `$includedir`), the `-I`
   flags extracted from `pg_config --cppflags` (only `-I*`; the host's stale
   `-isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX27.sdk` breaks
   clang), `-DHOST_TUPLE=...`, `-DSHELLPROG="/bin/sh"`, and link against
   `-L$libdir $(pg_config --libs) -lpq` plus the `-L*` flags from
   `pg_config --ldflags` (needed for `libintl` on this host).
3. The resulting binary reports `pg_regress (PostgreSQL) 18.7 (Homebrew)`
   because it is compiled against PG18.7 headers/libs, while its C source is
   the vendored 18.6 copy. It runs the 18.6 corpus; no vendored files are
   edited.

`scripts/regress/run-sql-regression.sh` automates this build (log:
`logs/pg_regress-build.log` in the run directory).

### Client psql finding

`pg_regress` invokes `psql` with `-X -a -q ...` for every test (and for
database setup). pgrust's bundled `psql` rejects `-a`:

```text
psql: error: unrecognized option "-a"
```

`-a` is required to echo SQL into the result file so it matches the upstream
expected outputs. The harness therefore uses the **official PostgreSQL 18
`psql`** from `--pg-bin` as the client (`pg_regress --bindir=$PG_BIN`) while
the server under test is pgrust over the unix socket. This is a real pgrust
psql compatibility gap, recorded here rather than worked around by changing
expected outputs. The script does not use pgrust `pg_ctl` (pgrust has none)
because pg_regress runs with `--use-existing` against a cluster started by
the harness.

## Harness

New script: `scripts/regress/run-sql-regression.sh` (bash 3.2 safe).

It:

- validates built pgrust binaries/share tree and official PG18 tools;
- compiles/caches vendored `pg_regress` into the run dir;
- starts a disposable pgrust cluster with
  `initdb --no-locale --encoding UTF8 -U postgres -A trust`, a fresh temp data
  dir, a short `/tmp/pgrust-sql-sock.XXXXXX` unix-socket dir, a dynamic port,
  `listen_addresses=''`, `io_method=sync`, `max_stack_depth=60000`,
  `shared_buffers=16MB`, `ulimit -s 65520`, `RUST_MIN_STACK=33554432`;
- creates the `regression` database and applies upstream `test_setup.sql`
  as fixture setup, logging its errors. Upstream `test_setup.sql` creates a
  C-language helper `binary_coercible` from `regress.so`; pgrust does not
  support loading arbitrary C extensions, so that one statement fails
  (`could not access file ".../regress.dylib": No such file or directory`).
  The essential fixture tables (`int4_tbl`, `text_tbl`, `char_tbl`, `onek`)
  are verified to exist before tests run. `test_setup` itself is not compared
  as a test;
- runs real `pg_regress --use-existing --host=<socket> --port=<port>
  --user=postgres --bindir=<PG18 bin> --inputdir=<vendored regress>
  --expecteddir=<vendored expected> --outputdir=<run>/out <tests>` with an
  overall timeout;
- captures `out/results/*.out`, `out/regression.diffs`, `logs/*`, writes a
  Markdown report with `--report`, and stops only its own server and removes
  only its own temp dirs unless `--keep`/explicit `--work-dir`.

Built-in exclusions with reasons (skipped with a reported reason, never
silently passed):

- `test_setup` — fixture setup SQL only; uses the unsupported C `regress.so`
  helper `binary_coercible`; applied separately as fixture, not compared.
- `alter_generic`, `compression_pglz`, `conversion`, `create_function_c`,
  `create_type`, `create_view`, `encoding`, `foreign_data`,
  `indirect_toast`, `lock`, `misc_functions`, `misc`, `triggers`,
  `type_sanity` — SQL requires `CREATE FUNCTION ... LANGUAGE C` /
  `LOAD .../regress.so` (unsupported by pgrust).

Additional exclusions can be requested with `--exclude-pattern` (shell glob,
reported with reason). `--schedule FILE` flattens `test:` lines from a
pg_regress schedule to sequential tests and applies the same built-in
exclusions.

## Validation performed

```bash
cd /Users/nx3/ws_outrepo/pgrust-wt/w31-sql-regress
bash -n scripts/regress/run-sql-regression.sh
/bin/bash -n scripts/regress/run-sql-regression.sh
shellcheck scripts/regress/run-sql-regression.sh
bash scripts/regress/run-sql-regression.sh --help
bash scripts/regress/run-sql-regression.sh --dry-run \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin
```

All passed (`bash -n` under GNU bash 3.2.57 and macOS `/bin/bash` 3.2.57;
shellcheck 0.12.0 clean; `--help` exit 0; `--dry-run` printed resolved config,
planned steps and the 13-test smoke list with exit 0 and no server/files
created).

## Live run 1 — two-test harness validation

```bash
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests boolean,int4 \
  --work-dir /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-run-2 \
  --report /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-report-2.md
```

Result: **PASS — 2/2** (`boolean`, `int4`), pg_regress rc=0. Server stopped and
socket removed on cleanup.

## Live run 2 — smoke suite (`--suite smoke`)

Smoke list (13 tests): `boolean char name varchar text int2 int4 int8 oid
float4 float8 select_having select_into`.

```bash
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --suite smoke \
  --work-dir /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-smoke \
  --report /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-smoke-report.md
```

Result: **FAIL — 11 passed, 2 failed, 0 skipped** (pg_regress rc=1).

| Test | Status |
|---|---|
| boolean | PASS |
| char | PASS |
| name | PASS |
| varchar | PASS |
| text | PASS |
| int2 | PASS |
| int4 | PASS |
| int8 | PASS |
| oid | PASS |
| float4 | PASS |
| float8 | **FAIL** |
| select_having | PASS |
| select_into | **FAIL** |

Fixture setup: essential tables OK; 1 logged `ERROR:` (expected unsupported
`regress.dylib` C helper in `test_setup.sql`).

## Live run 3 — extended 24-test subset

```bash
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests "boolean,char,name,varchar,text,int2,int4,int8,oid,float4,float8,bit,numeric,txid,uuid,enum,money,rangetypes,pg_lsn,regproc,select_having,case,strings,select_into" \
  --work-dir /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-extended \
  --report /private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode/w31-extended-report.md
```

Result: **FAIL — 22 passed, 2 failed, 0 skipped** (pg_regress rc=1).

Additional passing tests over the smoke list: `bit`, `numeric`, `txid`,
`uuid`, `enum`, `money`, `rangetypes`, `pg_lsn`, `regproc`, `case`, `strings`.
Failures are the same two: `float8`, `select_into`.

## Live run 4 — schedule parsing + explicit exclusions + temp cleanup

Mini schedule containing `test_setup`, `create_function_c`, `boolean`, `int4`
was run with no `--work-dir` (auto temp dir) and `--report` outside the temp
dir:

```bash
cat > "$TMPD/w31-mini-schedule" <<'EOF'
# mini schedule
test: test_setup
test: create_function_c boolean
test: int4
EOF
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --schedule "$TMPD/w31-mini-schedule" \
  --report "$TMPD/w31-mini-report.md"
```

Result: **PASS — 2 passed, 2 skipped**; `test_setup` and `create_function_c`
were reported as skipped with their explicit reasons; automatic temp run dir
and `/tmp/pgrust-sql-sock.*` were removed on exit. `--dry-run --tests
boolean,int4 --exclude-pattern 'int*'` also correctly reported `int4` skipped
and planned only `boolean`.

## Representative diffs (unmodified expected vs actual)

### `float8` — `atanh('nan')` rejected instead of returning NaN

```diff
@@ -785,11 +785,7 @@
 SELECT atanh(float8 '-infinity');
 ERROR:  input is out of range
 SELECT atanh(float8 'nan');
- atanh 
--------
-   NaN
-(1 row)
-
+ERROR:  input is out of range
```

pgrust raises `input is out of range` for `atanh(float8 'nan')`; PostgreSQL
returns `NaN`.

### `select_into` — EXPLAIN ANALYZE label for never-executed plan nodes

```diff
@@ -40,10 +40,10 @@
 EXPLAIN (ANALYZE, COSTS OFF, SUMMARY OFF, TIMING OFF, BUFFERS OFF)
   CREATE TABLE selinto_schema.tbl_nodata2 (a) AS
   SELECT generate_series(1,3) WITH NO DATA;
-          QUERY PLAN           
--------------------------------
- ProjectSet (never executed)
-   ->  Result (never executed)
+             QUERY PLAN             
+------------------------------------
+ ProjectSet (actual: not counted)
+   ->  Result (actual: not counted)
 (2 rows)
```

Same difference appears again for `EXECUTE data_sel WITH NO DATA` at
`select_into.out` line ~65: pgrust prints `(actual: not counted)` where
PostgreSQL prints `(never executed)` for plan nodes in a `WITH NO DATA` CTAS.

No other diffs occurred in the 24-test subset. The full
`out/regression.diffs` was captured in the run directory before cleanup.

## W32 fixes (2026-12-22)

Both real product diffs from live run 3 were fixed in worktree
`/Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs` (branch
`swarm/w32-fix-regression-diffs`) and re-verified live against a fresh
dev-profile build of `main_main`/`initdb`/`psql` in that worktree.

- `float8` — `atanh(float8 'nan')`: `datanh` now uses C `float.c`'s ordered
  range check (`arg1 < -1.0 || arg1 > 1.0`), so NaN passes through to libm
  `atanh` and returns `NaN` instead of raising `input is out of range`.
  `dacosh` already matched C's `arg1 < 1.0` NaN behavior (no code change).
  Unit coverage for NaN was added in
  `crates/backend/utils/adt/float/src/tests.rs`, keeping the
  platform-libm bit test.
- `select_into` — EXPLAIN ANALYZE never-executed nodes: served EXPLAIN
  ANALYZE plans that never ran (`EXEC_FLAG_WITH_NO_DATA`, e.g. CTAS /
  `EXECUTE ... WITH NO DATA`, whose `NoMovementScanDirection` skips
  execution) now answer 0 rows and 0 loops for every node
  (`never_executed_rows` in
  `crates/gravity/exec/src/admit/entry/instrument.rs`). The printer
  therefore emits PostgreSQL's `(never executed)` in text and 0 rows/loops
  in structured formats, while genuinely served-but-uncounted nodes keep
  `(actual: not counted)` / `"Actual Counted": false`. Targeted tests were
  added in `crates/gravity/exec/tests/admit_entry_handles.rs` and
  `crates/backend/commands/explain/src/tests.rs`.

Validation commands and results (fresh worktree `target/`, offline):

```bash
cargo test --locked --offline -p adt_float --lib
# 28 passed; 0 failed (22.5s)
cargo test --locked --offline -p explain --lib
# 33 passed; 0 failed (51.9s)
cargo test --locked --offline -p gravity_exec --test gravity_exec_suite t_admit_entry_handles::
# 5 passed; 0 failed, 145 filtered out (29.8s)
cargo build --locked --offline -p main_main -p initdb -p psql
# dev profile built (16m16s from cold target)
bash scripts/regress/run-sql-regression.sh \
  --bin-dir target/debug --pg-bin /Users/nx3/hb/bin \
  --tests float8,select_into
# PASS: 2 passed, 0 failed, 0 skipped (pg_regress rc=0)
bash scripts/regress/run-sql-regression.sh \
  --bin-dir target/debug --pg-bin /Users/nx3/hb/bin \
  --suite smoke
# PASS: 13 passed, 0 failed, 0 skipped (was 11/13)
bash scripts/regress/run-sql-regression.sh \
  --bin-dir target/debug --pg-bin /Users/nx3/hb/bin \
  --tests "boolean,char,name,varchar,text,int2,int4,int8,oid,float4,float8,bit,numeric,txid,uuid,enum,money,rangetypes,pg_lsn,regproc,select_having,case,strings,select_into"
# PASS: 24 passed, 0 failed, 0 skipped (was 22/24)
```

Updated live pass counts: smoke **13/13** (was 11/13); extended subset
**24/24** (was 22/24). Temporary clusters, sockets, run directories and
reports from these runs were removed. The pgrust `psql` `-a` gap remains
unaddressed (out of scope; the harness still uses official PG18 `psql` as
the client).

## W34 psql -a (2026-12-22)

Worktree `/Users/nx3/ws_outrepo/pgrust-wt/w34-psql-echo-all`
(branch `swarm/w34-psql-echo-all`). Implemented `-a` / `--echo-all` in the
bundled `crates/bin/psql`:

- Each non-interactive input line is echoed to stdout (flushed) before
  parsing/execution, matching `mainloop.c`: SQL, comments, meta-commands, and
  blank lines inside quoted literals/block comments are echoed; empty lines
  outside quotes are skipped as C psql does. `-q` does not suppress the echo.
  `-c` action strings are echoed before execution (`startup.c`). COPY FROM
  STDIN data lines are not echoed (C `handleCopyIn` reads them directly).
  Interactive stdin is not echoed; `\i` included files are echoed under
  `-a`. Blank lines inside quoted literals/block comments are now also kept
  in the scanned SQL text (previously dropped) to match C query-buffer
  handling.
- Unit/integration tests cover option parsing, option acceptance (no longer
  "unrecognized option"), a scripted stdout-order/blank-line test against a
  fake PostgreSQL v3 wire server, and `-c` action echo.

Validation:

```bash
cargo test --locked --offline -p psql
# 50 unit tests passed; 9 psql_suite integration tests passed (including registry guard)
cargo build --locked --offline -p psql
# succeeded
```

Live comparison against disposable pgrust server (W24 binaries, read-only)
with official PG18.7 `psql` on a sample script containing comments, SQL,
meta-commands, a blank line inside a string literal/block comment, and a
`COPY ... FROM STDIN` block:

```bash
psql -X -a -q -v ON_ERROR_STOP=1 -d postgres -f sample.sql
```

Result: pgrust psql and official psql both rc=0, stdout/stderr byte-identical
(460 bytes each); COPY data lines were not echoed by either client.

`pg_regress` with pgrust psql as the actual client was validated by pointing
`--pg-bin` at a temp dir symlinking official `pg_config` and this worktree's
`target/debug/psql` (using W24 server/initdb binaries read-only):

```bash
bash scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin "$TMPBIN" --tests boolean,int4 --timeout 120
```

Result: `int4` passed; `boolean` failed only because pgrust psql still lacks
`\pset` (`boolean.sql` runs `\pset null '(null)'`; pgrust prints
`invalid command \pset` and NULLs render empty, producing the expected diff).
Fixture setup via `psql -X -a -q < test_setup.sql` completed and created all
4 fixture tables; `-a` itself works with the real pg_regress invocation.
Remaining psql gaps observed: `\pset` (blocks `boolean`), and other C psql
options/long options still unimplemented (e.g. `--csv`, `-e`, `-E`, `-P`,
`-o`, `-L`, `-1`, etc.).

## Blockers and honest limitations

- **pgrust psql `-a` fixed in W34; `\pset` still missing**: the harness
  invokes official PG18 psql for its historical runs, and pg_regress can now
  invoke pgrust psql with `-a` (validated with `int4`), but `boolean` still
  needs `\pset` support. Other bundled-psql gaps remain (see W34 note).
- **No C extension ABI / `regress.so`**: 15 upstream tests require the
  C-language `regress` extension and are excluded with reasons; upstream
  `test_setup.sql`'s C helper `binary_coercible` fails as expected. Tests that
  depend on `binary_coercible` or other C helpers are not covered.
- **Fixture setup is not compared**: `test_setup.sql` is run as fixture SQL,
  not as a pg_regress test, because its C-helper error would fail the
  comparison. Essential fixture tables are verified; the setup log is
  retained and its error count is reported.
- **Only 24 tests attempted** out of 233 SQL files. The full
  `parallel_schedule` (147 lines, ~200+ tests) was not run; several later
  tests depend on earlier DDL/state, extensions, or features not yet triaged.
  `--schedule` currently flattens the schedule to sequential tests and would
  need runtime/disk budgeting for the full corpus.
- **Version skew in the driver build**: vendored `pg_regress` C source is
  18.6, compiled against official PG18.7 headers/libs (Homebrew); its
  `--version` reports 18.7. No source edits were made. Ideally build against
  the same 18.6 headers/libs or vendor the matching generated header.
- **macOS arm64 dev-profile build only**: no Linux or release/full-feature
  pgrust run was performed; no CI wiring was added.
- **No pgrust `pg_ctl`**: not needed because the harness starts the server
  directly and pg_regress uses `--use-existing`; cleanup sends SIGINT/TERM/KILL
  to its own server PID only.
- **No expected-output normalization**: failures above are real pgrust
  differences; no test SQL or expected files were modified.

## Next steps

1. Triage and fix the two real diffs (`atanh(nan)` and EXPLAIN ANALYZE
   `(never executed)` labeling) and add targeted tests.
2. Expand the baseline by schedule group (type/expression groups first),
   keeping explicit C-extension exclusions and recording every diff; avoid
   running the full schedule until timeouts and state dependencies are
   understood.
3. Decide whether to wire `scripts/regress/run-sql-regression.sh --suite smoke`
   into a scheduled live job (like `live-smoke`) with an explicit expected
   failure/allowlist policy rather than masking diffs; the smoke suite
   currently fails 2/13 by design (real bugs).
4. Extend pgrust `psql` compatibility beyond `-a` (implement `\pset`, then
   other pg_regress/client options) so the driver can use the shipped client
   for the wider suite.
5. Consider a small C-extension substitute or explicit `regress` extension
   shim only if pgrust ever adds a safe test-extension path; otherwise keep
   those 15 tests explicitly excluded and documented.
