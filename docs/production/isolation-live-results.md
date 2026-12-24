# Isolation/regression overlay live results (W30)

Status: W30 deliverable (2026-12-22). This records the restored executable
isolation/regression test path for `regress/isolation-overlay/` using the
vendored PostgreSQL 18.6 upstream harness, compiled in a temporary directory
and run against a disposable live pgrust cluster on macOS arm64.

The vendor reference tree was not modified. Expected outputs were not
rewritten or replaced. Results below are from one dev-profile pgrust build on
one host; this is an initial execution result, not a full-suite pass.

## Harness and tool build

New script: `scripts/regress/run-isolation-overlay.sh` (bash 3.2 compatible).

It does the following in a temporary work tree:

1. Compiles `isolationtester` and `pg_isolation_regress` from the read-only
   vendored sources:
   - `crates/postgres-18.6-reference/src/test/isolation/isolationtester.c`
   - `crates/postgres-18.6-reference/src/test/isolation/isolation_main.c`
   - `crates/postgres-18.6-reference/src/test/isolation/specparse.y`
   - `crates/postgres-18.6-reference/src/test/isolation/specscanner.l`
   - `crates/postgres-18.6-reference/src/test/regress/pg_regress.c`
2. Generates `specparse.c`/`specparse.h` with local `bison -d` (2.3) and
   `specscanner.c` with local `flex` (2.6.4), plus a minimal temporary
   `pg_config_paths.h` (`PGBINDIR`, `PKGLIBDIR`, `PG_LIBDIR`, `HOST_TUPLE`,
   `SHELLPROG`). No generated files are written into the repository.
3. Compiles with local `cc` against the installed official PostgreSQL 18.7
   headers/libs discovered via `pg_config` (`/Users/nx3/hb/bin/pg_config` on
   this host; server headers under
   `/Users/nx3/hb/include/postgresql@18/server`, internal frontend headers
   under `/Users/nx3/hb/include/postgresql@18/internal`, libraries under
   `/Users/nx3/hb/lib/postgresql@18`). Link libraries used on this host:
   `-lpgcommon -lpgport -lpq -lintl -lm`. The script filters a nonexistent
   `-isysroot` SDK path emitted by this Homebrew `pg_config` and retries link
   variants if needed.
4. Assembles a shadow input tree in temp: vendor `specs/` and `expected/`
   copied first, then `regress/isolation-overlay/specs/` and `expected/`
   copied over them (overlay files replace same-named vendor files; e.g.
   `expected/deadlock-parallel.out`). Result on this checkout: **568 specs,
   539 expected outputs** (124 vendor specs + 444 overlay specs; 133 vendor
   expected + 407 overlay expected, with `deadlock-parallel.out` replacing the
   vendor file). The default `full` schedule is the vendor
   `isolation_schedule` (122 tests) plus overlay `schedule.extra` (388 tests)
   = **510 scheduled tests**, all with specs and canonical expected outputs.
5. Starts a disposable pgrust cluster with `initdb --no-locale --encoding
   UTF8 -U postgres -A trust`, `RUST_MIN_STACK=33554432`, `ulimit -s 65520`,
   unix socket only (`listen_addresses=''`), a dynamic free port, and
   `-c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB`.
   Runtime identity observed: `PostgreSQL 18.6 (pgrust 0.4-beta, build
   bd3510b) on aarch64-apple-darwin, 64-bit`.
6. Runs `pg_isolation_regress` with `--bindir=<pgrust bin dir>` so database
   creation uses pgrust `psql`, and `PGHOST`/`PGPORT`/`PGUSER=postgres` over
   the unix socket. `--timeout N` sets readiness timeout and exports
   `PG_TEST_TIMEOUT_DEFAULT=N/2` for `isolationtester`. Expected outputs are
   compared by the upstream diff logic; diffs are preserved in the report and
   optional `--keep` work tree.
7. Cleans up only its own server process and temporary work/socket directories
   unless `--keep` is given.

### pgrcolumnar prelude

`pgrcolumnar` is a user-minted access method in pgrust (not created by
`initdb`), and the overlay `pgrc-*` specs call `pgrc_seal`, `pgrc_flush`,
`pgrc_compact`, and `pgrc_tombstones` as database-level wrappers. When any
selected runnable test name starts with `pgrc-`, the script (mode `auto`,
overridable with `--pgrc-prelude` / `--no-pgrc-prelude`) creates the
`isolation_regression` database with the same database settings
`pg_isolation_regress` uses, applies this prelude, and runs
`pg_isolation_regress --use-existing`:

```sql
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
CREATE FUNCTION pgrc_flush(regclass) RETURNS integer
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';
CREATE FUNCTION pgrc_compact(regclass, text) RETURNS integer
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';
CREATE FUNCTION pgrc_tombstones(regclass) RETURNS bigint
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_tombstones';
CREATE PROCEDURE pgrc_seal(regclass) LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pgrc_flush($1);
END $$;
```

This changes only the test database environment, not specs or expected
outputs. Without the prelude, `pgrc-dd` fails at setup with
`ERROR: access method "pgrcolumnar" does not exist` (observed below).

## Live runs

All runs used the live dev binary directory read-only:
`/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug`, official PG
18.7 `pg_config` at `/Users/nx3/hb/bin`, and disposable clusters/temp
directories that were stopped/removed after capturing results. Reports were
written outside the work trees and are referenced by name below (they are
temporary files, not committed).

### 1. Tooling proof, raw overlay without prelude

```bash
scripts/regress/run-isolation-overlay.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests epq-storm-seqscan,read-only-anomaly,pgrc-dd \
  --timeout 30 --report .../w30-live1.md
```

Result: **2 passed / 1 failed / 0 skipped** (tool exit 1, 4 s).

- PASS `epq-storm-seqscan` (overlay)
- PASS `read-only-anomaly` (vendor)
- FAIL `pgrc-dd`: `setup failed: ERROR: access method "pgrcolumnar" does not exist`

This proves the compiled upstream harness drives multiple concurrent sessions
against live pgrust and compares expected output, and documents why the
pgrcolumnar prelude is needed for `pgrc-*` specs.

### 2. Small subset with prelude

```bash
scripts/regress/run-isolation-overlay.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests pgrc-dd,pgrc-uu,pgrc-ud,epq-storm-seqscan \
  --timeout 30 --report .../w30-live2.md
```

Result: **PASS — 4 passed / 0 failed / 0 skipped** (tool exit 0, 6 s,
pgrcolumnar prelude auto-applied).

### 3. Vendor upstream subset

```bash
scripts/regress/run-isolation-overlay.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests deadlock-simple,deadlock-parallel,fk-contention,read-write-unique,serializable-parallel \
  --timeout 15 --report .../w30-live-vendor5.md
```

Result: **PASS — 5 passed / 0 failed / 0 skipped** (tool exit 0, 4 s).
`deadlock-parallel` uses the overlay's accepted-divergence expected output
(pgrust never launches parallel workers); this is not evidence of parallel
worker support.

### 4. pgrc overlay specs with expected outputs (18 selected)

All `pgrc-*` specs that have an expected file in the overlay were selected:

```bash
scripts/regress/run-isolation-overlay.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --tests pgrc-catalog-order,pgrc-compile-rr,pgrc-d4854-election-pin,pgrc-dd,pgrc-fb-snap,pgrc-lock-keyshare,pgrc-lock-multixact,pgrc-lock-traversal,pgrc-publish-deadlock,pgrc-rr-view-front,pgrc-seal-updater,pgrc-ssi-skew,pgrc-tomb-gravity,pgrc-tomb-race,pgrc-ud,pgrc-uu,pgrc-vacuum-am-race,pgrc-vacuum-xid \
  --timeout 20 --keep --report .../w30-live-pgrc.md
```

Result: **FAIL — selected 18, runnable 16, 10 passed / 6 failed / 2 skipped**
(tool exit 1, 9 s).

Passed (10):

- `pgrc-compile-rr`
- `pgrc-dd`
- `pgrc-lock-keyshare`
- `pgrc-publish-deadlock`
- `pgrc-rr-view-front`
- `pgrc-seal-updater`
- `pgrc-ssi-skew`
- `pgrc-ud`
- `pgrc-uu`
- `pgrc-vacuum-am-race`

Failed (6) — all fail at setup for the same missing extension, not an
expected-output divergence:

- `pgrc-catalog-order`
- `pgrc-d4854-election-pin`
- `pgrc-fb-snap`
- `pgrc-tomb-gravity`
- `pgrc-tomb-race`
- `pgrc-vacuum-xid`

Observed diff/result text for each:

```text
setup failed: ERROR:  extension "injection_points" is not available
HINT:  The extension must first be installed on the system where PostgreSQL is running.
```

The staged pgrust share tree (`target/debug/share/extension/`) has no
`injection_points` extension files. (`pgrowlocks` files are present.)

Skipped (2) — honest skip because the overlay provides only a variant
expected file (`pgrc-lock-multixact_1.out`, `pgrc-lock-traversal_1.out`) and
no canonical `.out`; upstream `pg_isolation_regress` requires the canonical
expected file before it checks `_1` alternatives:

- `pgrc-lock-multixact` — missing canonical expected output (only a variant expected file exists)
- `pgrc-lock-traversal` — missing canonical expected output (only a variant expected file exists)

No expected file was copied/renamed to force these to run.

### 5. Overlay schedule (388 tests) — partial run, all reported tests passed

```bash
scripts/regress/run-isolation-overlay.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --schedule overlay --timeout 15 --keep \
  --report .../w30-live-overlay.md
```

The run was stopped manually after about **1 hour** because a handful of tests
took 10–17 minutes each. Before interruption, the partial
`pg_isolation_regress` log had **86 `ok` results and 0 `not ok` results**
(no expected-output failures in those 86 tests). No final report was written
because the harness was interrupted; the partial work directory was removed
after inspection. Slow tests observed in that partial run:

| Test | Reported runtime |
|---|---:|
| `w5-ml-flip` | 621,912 ms (~10.4 min) |
| `d839-pgrc-rr-view` | 838,696 ms (~14.0 min) |
| `lockrows-d3818-left-fills` | 1,034,621 ms (~17.2 min) |
| `lockrows-d3611-joined-lock` | 1,059,344 ms (~17.7 min) |
| `w4-epq-mergejoin` | 10,076 ms |
| `w6-epq-nestloop` | 6,085 ms |
| `lockrows-d3846-drain-subplan` | 4,452 ms |
| `d696-prefix` | 4,090 ms |
| `lockrows-nest-recheck` | 4,036 ms |

All four 10+ minute tests eventually reported `ok` with matching expected
output. The cause of the latency was not diagnosed in this workstream (the
per-step `isolationtester` timeout path is only evaluated on select timeout
branches; whether these are slow pgrust queries, lock-wait detection, or
another latency is open). The full 510-test schedule was therefore not
completed in this run.

## Static and script validation

- `/bin/bash -n scripts/regress/run-isolation-overlay.sh` — **OK** (macOS
  `/bin/bash` 3.2.57).
- `shellcheck scripts/regress/run-isolation-overlay.sh` (ShellCheck 0.12.0) —
  **OK**, exit 0.
- `--help` — **OK**, exit 0.
- `--dry-run --schedule full` — **OK**, exit 0; selected 510, runnable 510,
  skipped 0, prelude no, missing prerequisites none.
- `--dry-run --tests pgrc-lock-multixact,pgrc-dd` — **OK**, exit 0; skipped
  `pgrc-lock-multixact` with the variant-only reason and planned prelude for
  `pgrc-dd`.
- Cleanup test with an existing empty `--work-dir` and no `--keep`:
  exit 0; the work directory was left empty, the `/tmp/pgrust-iso-sock.*`
  socket directory was removed, and no pgrust/isolation processes remained.

## Blockers and gaps

1. **`injection_points` extension unavailable in the staged pgrust build.**
   Six `pgrc-*` specs fail at setup before any isolation step runs. This is a
   real environment/product gap, not a test-harness failure. `injection_points`
   is a PostgreSQL contrib module; pgrust's staged `share/extension/` does not
   include it (and no Rust build was attempted here).
2. **Variant-only expected files.** `pgrc-lock-multixact` and
   `pgrc-lock-traversal` have only `_1.out` in the overlay. Standard
   `pg_isolation_regress` needs a canonical `<test>.out`; the runner reports
   them as SKIP rather than fabricating one.
3. **Full schedule runtime.** Four overlay tests took 10–17 minutes each
   despite `--timeout 15`, so the 388-test overlay schedule and 510-test full
   schedule need sharding or an overnight run (and investigation of the
   latency). A complete pass/fail count for all 510 tests is not yet available.
4. **Parallel workers.** pgrust has no parallel workers; the overlay's
   `deadlock-parallel.out` replacement is an accepted divergence, so its pass
   does not verify parallel behavior.
5. **CI wiring.** This script is standalone; `scripts/ci/verify-all.sh` still
   reports `isolation-overlay` as the documented exit-78 gap and
   `.github/workflows/**` was not changed in this workstream.

## Recommended next steps

1. Provide/stage `injection_points` for pgrust test builds (or document the
   extension requirement and mark those 6 specs as environment-skipped), then
   rerun the 6 failing `pgrc-*` specs.
2. Investigate the 10–17 minute runtimes of `w5-ml-flip`,
   `d839-pgrc-rr-view`, `lockrows-d3818-left-fills`, and
   `lockrows-d3611-joined-lock` (profile pgrust execution and lock-wait
   detection); this is a potential production latency finding independent of
   correctness.
3. Run the remaining overlay schedule tests and the 122 vendor tests in
   shards/overnight, then record a complete full-schedule count and first
   failures in this document.
4. Decide how the overlay should represent variant-only expected outputs
   (canonical `.out` vs variant handling) without silently changing expected
   results.
5. When a disposable pgrust DUT is available in CI, wire
   `scripts/regress/run-isolation-overlay.sh` into a scheduled lane and replace
   the documented isolation-overlay gap tripwire (outside this workstream's
   file scope).


> **Update (W33 follow-up):** the four 10–17 minute wall times reported above
> (and the partial-schedule manual stop) were subsequently traced to repeated
> macOS host sleep intervals (`pmset -g log`: `Entering Sleep ... 904/966/971
> secs`) matching the checkpoint/test wall time, not to pgrust slowness. See
> [`isolation-slow-tests.md`](isolation-slow-tests.md). Re-run the full schedule
> on an awake host/CI to obtain true timings and full pass/fail counts.

> **Update (W50 follow-up):** Linux arm64 runs using a
> `main_main/full` + `PGRUST_TEST_MODULES=1` test build completed the full
> 510-test schedule (510/510 PASS) and the 16 runnable explicit `pgrc-*`
> tests (including the 6 previously blocked `injection_points` specs) in about
> 146 s of per-test runtime; the 2 variant-only specs remain skipped. See
> [`isolation-linux-results.md`](isolation-linux-results.md).

> **Update (W176 cross-platform follow-up, 2026-12-23):** macOS arm64 was
> re-checked with the existing W166 full-feature (`main_main/full`) dist
> artifact (`build 46e2a10`, no `PGRUST_TEST_MODULES=1`) and Homebrew PG18.7
> (`/Users/nx3/hb/bin/pg_config`). The harness compiled and linked with
> `-lpgcommon -lpgport -lpq -lintl -lm`; `--dry-run --schedule full` reported
> 510 selected / 510 runnable / 0 skipped / no missing prerequisites. The
> 15-test selected subset (5 vendor + 10 runnable `pgrc-*` overlay specs,
> prelude auto-applied) passed 15/15 in 5 s (subset report under the evidence directory). A fresh
> `PGRUST_TEST_MODULES=1` macOS build and full/overlay schedule rerun were
> **not** attempted because `scripts/soak/host_wake_guard.sh --check` failed
> preflight (`AppleClamshellState=Yes`/lid closed, battery discharging; exit
> 1). Evidence:
> `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w176-isolation/macos/`.
> See [`isolation-linux-results.md`](isolation-linux-results.md) for W176's
> x86_64 Linux and CI-wiring results.
