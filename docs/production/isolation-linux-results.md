# Isolation/regression overlay Linux results (W50)

Status: W50 deliverable (2026-12-22), branch `swarm/w50-linux-isolation`.
This records the first complete Linux run of the vendored PostgreSQL 18.6
isolation harness (`pg_isolation_regress`/`isolationtester`) built through
`scripts/regress/run-isolation-overlay.sh` against a Linux arm64 pgrust
test-module build. It is local Docker evidence on one aarch64 host, not a
GitHub Actions run; x86_64 Linux, macOS reruns, and CI wiring remain open.

No test specs or expected outputs were modified. No Rust source was changed.
The only repository script change is a small Linux library-directory
compatibility fix in `scripts/regress/run-isolation-overlay.sh` (see below).

## Environment

| Item | Value |
|---|---|
| Docker host | macOS arm64 (`Darwin 27.2.0`, Apple arm64), Docker 29.8.2 |
| Container kernel | `Linux ... 7.2.12-orbstack-00394-gbecdd6130068 aarch64 GNU/Linux` (OrbStack) |
| Build container | `rust:1.96-bookworm`, Debian 12 (bookworm), glibc 2.36; `rustc`/`cargo` 1.96.0 installed via rustup to match `rust-toolchain.toml` |
| Isolation container | `postgres:18`, Debian 13 (trixie), PGDG `postgresql-server-dev-18` **18.7-1.pgdg13+5**, `cc` (Debian gcc 14.2.0), `bison` 3.8.2, `flex` 2.6.4, Python 3.13.5 |
| pgrust identity | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; server version `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit` |
| Run user | unprivileged `pgrust` user (PostgreSQL refuses to run as root) |
| Base commit | `73f40fa1a9` plus the `run-isolation-overlay.sh` `--pkglibdir` fix committed with this report |

## Test-module build

`injection_points` and `test_custom_types` share-file staging and seam
registration are gated at compile time by `PGRUST_TEST_MODULES=1`
(`crates/backend/main/main_main/build.rs`, `crates/_support/seams_init/src/lib.rs`,
see `docs/production/full-feature-build-results.md` and
`docs/production/sql-regression-triage.md`). Both builds below set that
variable; neither is a shipped product binary.

Build dependencies were installed inside the `rust:1.96-bookworm` container
(`build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates`),
with host `~/.cargo` mounted at `/cargo` and `CARGO_HOME=/cargo`.

### 1. Plain-features test-module build

```sh
docker run -d --name w50-build \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w50-linux-isolation:/repo \
  -v /Users/nx3/.cargo:/cargo -e CARGO_HOME=/cargo -w /repo \
  rust:1.96-bookworm sleep infinity

docker exec w50-build bash -c '
  cd /repo
  PGRUST_TEST_MODULES=1 cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql -j 12
'
```

- Result: **PASS**, fresh build duration **90 s** (`Finished fast-profile
  profile [optimized] target(s) in 1m 29s`), same 11 pre-existing warnings as
  the W42/W48 builds.
- Verified `target/fast-profile/share/extension/` contained
  `injection_points.control`, `injection_points--1.0.sql`,
  `test_custom_types.control`, and `test_custom_types--1.0.sql`.
- Used for the first pgrc/vendor/overlay runs below. Its `share/` includes
  `pgrowlocks.control`/SQL files (staged unconditionally), but the plain
  default feature set does not compile/register the `pgrowlocks` contrib
  module, so `CREATE EXTENSION pgrowlocks` fails at load time on this build
  (see failure category below). That is the same `contrib` gating documented
  in `docs/production/full-feature-build-results.md`.

### 2. Full-feature test-module build (saved artifact)

Incremental rebuild in the same container after the plain build:

```sh
docker exec w50-build bash -c '
  cd /repo
  PGRUST_TEST_MODULES=1 cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql --features main_main/full -j 12
'
```

- Result: **PASS**, incremental duration **94 s** (`Finished fast-profile
  profile [optimized] target(s) in 1m 33s`).
- This build includes `main_main/full` (`contrib`, `pgcrypto`,
  `cjk-encodings`, `snowball-languages`, `parquet-codecs`, `vendored-openssl`)
  plus `PGRUST_TEST_MODULES=1` test-module staging/registration. It was used
  for the clean full 510-test schedule and the second explicit pgrc run.
- `postgres` is 114,950,248 bytes and links only `libstdc++.so.6`,
  `libgcc_s.so.1`, `libm.so.6`, `libc.so.6` (vendored static OpenSSL);
  `initdb`/`psql` are byte-identical to the W42/W48 artifacts.
- `share/` has 880 files (876 from the full/plain build plus 4
  test-module files) and 50 staged extension controls (48 plus
  `injection_points` and `test_custom_types`).

Live extension check against a disposable cluster from the saved artifact
(`test-modules-test.log` in the artifact directory):

```text
CREATE EXTENSION
     extname      | extversion
------------------+------------
 injection_points | 1.0
(1 row)
 injection_points_fns
----------------------
                    5
(1 row)
CREATE EXTENSION
      extname      | extversion
-------------------+------------
 test_custom_types | 1.0
(1 row)
```

### Saved artifact (outside the repository)

Path: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/test-modules-fast-profile/`

```text
postgres                    114,950,248 B full-features + PGRUST_TEST_MODULES=1
initdb                      W42/W48-identical binary
psql                        W42/W48-identical binary
share/                      880 files, 50 extension controls incl.
                            injection_points and test_custom_types
SHA256SUMS                  binaries
build.log                   full + test-modules build log (94 s)
build-plain-test-modules.log plain + test-modules build log (90 s)
binary-info.txt             ldd, versions, hashes, extension file listing
share-file-list.txt         sorted relative paths under share/
staged-extension-controls.txt
test-modules-test.log       live CREATE EXTENSION check above
isolation-full-510.md       full 510-test run report (full test-mod build)
isolation-full-510-pg_isolation_regress.log
isolation-full-510-server.log
isolation-overlay-388-plain-test-modules.md
isolation-overlay-388-plain-test-modules-regression.diffs
isolation-overlay-388-plain-test-modules-regression.out
isolation-vendor-122-plain-test-modules.md
isolation-vendor-5.md
isolation-pgrc-18.md
isolation-pgrc-18-full-test-modules.md
```

The artifact directory holds the final full+test-modules binaries; the plain
test-modules build log is retained for reference but its binaries were
replaced by the full build. SHA-256 of the saved binaries:

```text
fee4c87a0cdc8208838ad651cf177a0395096c637c8a5a382d0d01b611db8890  postgres
fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906  initdb
cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26  psql
```

## Isolation harness build on Linux

The `postgres:18` container had only runtime PostgreSQL; the official PG18.7
headers/libs were installed inside the container:

```sh
docker run -d --name w50-iso \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w50-linux-isolation:/repo \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/test-modules-fast-profile:/artifact:ro \
  -w /repo postgres:18 sleep infinity

docker exec w50-iso bash -c '
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    postgresql-server-dev-18 build-essential bison flex python3
  useradd -m -s /bin/bash pgrust
'
```

Invocation shape (run as `pgrust` user):

```sh
docker exec -u pgrust w50-iso bash -c 'cd /repo &&
  scripts/regress/run-isolation-overlay.sh \
    --bin-dir /artifact \
    --pg-bin /usr/lib/postgresql/18/bin \
    --schedule <vendor|overlay|full> \
    --timeout 60 --report /tmp/<report>.md'
```

The script compiled `isolationtester` and `pg_isolation_regress` from the
read-only vendored sources with `bison`/`flex` and
`/usr/lib/postgresql/18/bin/pg_config` (PostgreSQL 18.7 Debian package), and
linked with `-lpgcommon -lpgport -lpq -lm`. Version output:
`isolationtester (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5); pg_regress
(PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)`.

### Linux compatibility fix in the script

On Debian/Ubuntu PGDG packages, `pg_config` splits frontend libraries across
two directories:

- `pg_config --libdir` = `/usr/lib/aarch64-linux-gnu` (contains `libpq.so`)
- `pg_config --pkglibdir` = `/usr/lib/postgresql/18/lib` (contains
  `libpgcommon.a` and `libpgport.a`)

The W30 script only added `-L"$PG_LIBDIR"` to link commands, so
`-lpgcommon`/`-lpgport` would not be found on this layout. The minimal fix:

- resolve `PG_PKGLIBDIR=$("$PG_CONFIG" --pkglibdir)` in `resolve_pg_config`;
- build `LIBDIR_FLAGS=(-L"$PG_LIBDIR")` and append `-L"$PG_PKGLIBDIR"` when it
  is set, exists, and differs from `PG_LIBDIR`;
- use `"${LIBDIR_FLAGS[@]}"` in all three link variants;
- include the second directory in the reported tool-build method line.

macOS/Homebrew behavior is unchanged (`--libdir` and `--pkglibdir` either
resolve to the same directory or `--pkglibdir` is absent, so only the
original `-L` is passed). The script remains Bash 3.2 compatible (plain
arrays only, no associative arrays).

## Test selection and schedules

- **Vendor subset (5):** `deadlock-simple`, `deadlock-parallel`,
  `fk-contention`, `read-write-unique`, `serializable-parallel`
  (`--tests`, `--timeout 15`).
- **Explicit pgrc selection (18):** the 18 `pgrc-*` specs that have expected
  files in `regress/isolation-overlay/expected/` (16 canonical `.out` plus 2
  `_1.out`-only), matching the W30 selection: `pgrc-catalog-order`,
  `pgrc-compile-rr`, `pgrc-d4854-election-pin`, `pgrc-dd`, `pgrc-fb-snap`,
  `pgrc-lock-keyshare`, `pgrc-lock-multixact`, `pgrc-lock-traversal`,
  `pgrc-publish-deadlock`, `pgrc-rr-view-front`, `pgrc-seal-updater`,
  `pgrc-ssi-skew`, `pgrc-tomb-gravity`, `pgrc-tomb-race`, `pgrc-ud`,
  `pgrc-uu`, `pgrc-vacuum-am-race`, `pgrc-vacuum-xid` (`--tests`,
  `--timeout 20`; pgrcolumnar prelude auto-applied).
- **Vendor schedule (122):** vendored `isolation_schedule`
  (`crates/postgres-18.6-reference/src/test/isolation/isolation_schedule`).
- **Overlay schedule (388):** `regress/isolation-overlay/schedule.extra`.
- **Full schedule (510):** vendor 122 + overlay 388.

Schedule note: `schedule.extra` currently lists **only two pgrc-named tests**
(`d839-pgrc-rr-view` at line 67 and `nestfast-d3636-am-pgrc-to-heap` at line
384). The 16 runnable pgrc specs above are therefore exercised only by the
explicit `--tests` selection, not by the 388/510 schedules; the 2 variant-only
specs are skipped by the script when explicitly selected. The full 510
count should not be read as covering all 18 `pgrc-*` expected-output specs.

## Results

All runs use the script's disposable cluster under `/tmp` and the unix socket
only (`listen_addresses=''`, `io_method=sync`, `max_stack_depth=60000`,
`shared_buffers=16MB`, `RUST_MIN_STACK=33554432`, `ulimit -s 65520`).

| Run | Build | Selected | Runnable | Passed | Failed | Skipped | Tool exit | Wall (harness) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Vendor subset (5) | plain + test-mod | 5 | 5 | 5 | 0 | 0 | 0 | 2 s |
| pgrc selection (18) | plain + test-mod | 18 | 16 | 16 | 0 | 2 | 0 | 10 s |
| pgrc selection (18) | full + test-mod | 18 | 16 | 16 | 0 | 2 | 0 | 10 s |
| Vendor schedule (122) | plain + test-mod | 122 | 122 | 122 | 0 | 0 | 0 | 34 s |
| Overlay schedule (388) | plain + test-mod | 388 | 388 | 383 | 5 | 0 | 1 | 101 s |
| Full schedule (510) | full + test-mod | 510 | 510 | 510 | 0 | 0 | 0 | 2501 s measured; 146.4 s sum of test runtimes (2354 s host-sleep gap) |

### injection_points and variant-only specs

- The 6 previously blocked `pgrc-*` specs now **all pass** on both test-module
  builds (pgrcolumnar prelude applied):
  `pgrc-catalog-order`, `pgrc-d4854-election-pin`, `pgrc-fb-snap`,
  `pgrc-tomb-gravity`, `pgrc-tomb-race`, `pgrc-vacuum-xid`. Representative
  runtimes from the full test-mod run: 127 ms to 2531 ms, with no setup error.
- `pgrc-lock-multixact` and `pgrc-lock-traversal` remain **honestly skipped**
  (`missing canonical expected output (only a variant expected file exists)`):
  the overlay only provides `pgrc-lock-multixact_1.out` and
  `pgrc-lock-traversal_1.out`. Upstream `pg_isolation_regress` requires a
  canonical `<test>.out` before checking `_1` alternatives; the script does not
  fabricate one. They are not in `schedule.extra`, so they do not affect the
  388/510 counts.

### Plain-build overlay failures (5) — missing contrib feature, not isolation divergence

On the plain default-feature test-module build, the 388-test overlay schedule
had **383 passed / 5 failed / 0 skipped** (101 s). All five failures failed at
spec setup before any isolation step ran:

- `lockrows-d3506-gw-in-lock`
- `lockrows-d3506-gw013-exists`
- `lockrows-d3506-gw013-exists-sort`
- `lockrows-d3650-gw-one-queue`
- `lockrows-d3647-gw-batch`

All five have the identical cause:

```text
setup failed: ERROR:  could not access file "pgrowlocks": No such file or directory
CONTEXT:  SQL statement "CREATE FUNCTION pgrowlocks(...) AS '$libdir/pgrowlocks', 'pgrowlocks' LANGUAGE C ..."
extension script file "pgrowlocks--1.2.sql", near line 6
```

Expected/actual diff excerpt for `lockrows-d3506-gw-in-lock` (expected 681
lines of permutations; actual is 15 lines ending in setup failure):

```diff
@@ -1,681 +1,15 @@
 Parsed test spec with 5 sessions

 starting permutation: s1get s2get s2rows s4locks s4free s1c s2c s4show
-step s1get: WITH j AS (SELECT ...
-...
+setup failed: ERROR:  could not access file "pgrowlocks": No such file or directory
+CONTEXT:  SQL statement "CREATE FUNCTION pgrowlocks(...) AS '$libdir/pgrowlocks', 'pgrowlocks'
+...
+extension script file "pgrowlocks--1.2.sql", near line 6
```

The plain build stages `share/extension/pgrowlocks.control` and SQL scripts
unconditionally, but `pgrowlocks` is a `contrib` module not compiled into
default features. Re-running the full 510-test schedule on the
`main_main/full` test-module build resolved all five: **510/510 passed**.
This is the same build-profile gating class as W48's `euc_kr`/`pgcrypto`
findings, not a pgrust isolation or locking bug.

### Full 510-test schedule (full + test-modules)

```text
1..510
# All 510 tests passed.
```

- Selected 510, runnable 510, passed 510, failed 0, skipped 0, tool exit 0.
- Sum of reported per-test runtimes: **146,419 ms** (146.4 s) for all 510
  tests, including database setup/teardown overhead outside the per-test
  isolationtester intervals.
- No test failed, hung, or hit the 30 s per-step timeout. No expected output
  was rewritten and `regression.diffs` was empty.
- Slowest tests (all normal, seconds not minutes):
  `idxmorsel-ranges-split-vacuum` 9006 ms, `eval-plan-qual` 8829 ms,
  `idxmorsel-fullrange-vm` 6492 ms, `modifytable-d3605-nest-build` 6391 ms,
  `idxmorsel-leaves-split-vacuum` 6014 ms, `idxmorsel-image-split-vacuum`
  5367 ms, `idxmorsel-leaves-ios-vm` 3046 ms, `receipt-report` 2573 ms.
- The four tests that appeared to take 10–17 minutes on macOS in W30 ran in
  under a second on Linux: `w5-ml-flip` 148 ms, `d839-pgrc-rr-view` 230 ms,
  `lockrows-d3818-left-fills` 843 ms, `lockrows-d3611-joined-lock` 256 ms.
  `w4-epq-mergejoin` 284 ms, `w6-epq-nestloop` 577 ms, `d696-prefix` 310 ms.
  This independently confirms the W33 retraction in
  `docs/production/isolation-slow-tests.md`: the macOS times were host sleep,
  not pgrust latency.
- `deadlock-parallel` uses the overlay accepted-divergence expected file
  (`regress/isolation-overlay/expected/deadlock-parallel.out`); its pass does
  not demonstrate parallel workers (pgrust still launches none).

### Host-sleep artifact during the full run

The full 510-test run's harness wall duration was 2501 s, but the container
logged a **2354.5 s gap** between consecutive test activity:

```text
2026-12-22 05:17:32.926 UTC  ... last server log line before gap
2026-12-22 05:56:47.443 UTC  next server log line (checkpoint starting)
```

The macOS host `pmset -g log` shows sleep windows over that same interval
(`Idle Sleep`/`Maintenance Sleep` at 13:16:53 CST, `Maintenance Sleep` at
13:26:43, `Sleep Service Back to Sleep` at 13:43:35, wake at 13:56:47 CST).
The Docker VM paused and its clock jumped; the sum of per-test runtimes
remained 146.4 s, no per-test timeout fired, and all 510 tests passed once the
host resumed. This is classified as a **host-sleep wall-time artifact**, not
pgrust slowness or a test hang. The 388-test overlay (101 s) and 122-test
vendor (34 s) runs completed without a sleep gap.

## Comparison with the macOS partial results (W30)

| Item | macOS arm64 dev profile (W30) | Linux arm64 test-module build (W50) |
|---|---|---|
| Vendor 5-test subset | 5/5 PASS | 5/5 PASS |
| Explicit pgrc selection (18) | 16 runnable: 10 PASS / 6 FAIL (`injection_points` unavailable); 2 variant-only skipped | 16 runnable: **16 PASS / 0 FAIL**; 2 variant-only skipped (both plain and full test-mod builds) |
| Vendor schedule (122) | Not completed | **122/122 PASS** (34 s, plain test-mod) |
| Overlay schedule (388) | Partial manual stop at 86 ok / 0 not ok due macOS host sleep | **383 PASS / 5 FAIL** on plain test-mod (all 5 = missing `pgrowlocks` contrib); **388/388 PASS** within full 510 run on full test-mod |
| Full combined schedule (510) | Never completed | **510/510 PASS / 0 FAIL / 0 SKIP**, tool exit 0 |
| Slow-test hypothesis | 10–17 min tests later traced to host sleep | Max test 9.0 s; former 10–17 min tests < 1 s; W33 retraction confirmed |

The W30 blockers `injection_points` unavailable and "full schedule never
completed" are both resolved for this Linux arm64 configuration. The
variant-only expected-file gap (`pgrc-lock-multixact_1.out`,
`pgrc-lock-traversal_1.out`) remains open by design; no expected file was
copied or renamed.

## Script validation

- `bash -n scripts/regress/run-isolation-overlay.sh` — **OK**.
- `shellcheck scripts/regress/run-isolation-overlay.sh` (ShellCheck 0.12.0) —
  **OK**, exit 0.
- Linux container `--dry-run` as unprivileged user with the saved full
  test-mod artifact — **OK**: selected 510, runnable 510, skipped 0, missing
  prerequisites none.
- `python3 scripts/ci/check_doc_paths.py` — **OK** after adding this file and
  the pointer edits.
- All temporary containers (`w50-build`, `w50-iso`), kept work directories,
  and `/tmp` socket directories were removed during cleanup; the saved artifact
  directory outside the repository remains for follow-up.

## Blockers and next steps

1. **Contrib gating is part of the isolation environment contract.** Plain
   builds lack `pgrowlocks` (and other contrib modules), causing 5 setup
   failures in the overlay schedule. Use a `main_main/full` test-module build
   for the full isolation lane, or document/automate the expected feature set
   in CI. `PGRUST_TEST_MODULES=1` is still required for `injection_points`;
   neither gate belongs in shipped release binaries.
2. **Schedule coverage gap for `pgrc-*` specs.** `regress/isolation-overlay/schedule.extra`
   includes only 2 pgrc-named tests; the 16 runnable expected-output pgrc
   specs (which depend on the pgrcolumnar prelude) must be run explicitly or
   added to a prelude-aware schedule in a follow-up (outside this
   workstream's file scope). The full 510 count is 510/510, plus 16/16
   explicit pgrc passes and 2 variant-only skips.
3. **Variant-only expected outputs remain unresolved.** Decide whether to add
   canonical `.out` baselines for `pgrc-lock-multixact`/`pgrc-lock-traversal`
   or extend the harness to accept variant-only expectations without silently
   changing expected results.
4. **Host sleep still affects Docker-VM wall-clock measurements on this macOS
   host.** Record per-test sums and server-log gaps alongside harness wall
   duration, or run long schedules on CI where the host cannot sleep. Do not
   report the 2501 s wall duration as pgrust runtime.
5. **CI wiring and x86_64 remain unvalidated.** `scripts/regress/run-isolation-overlay.sh`
   is still standalone; `scripts/ci/verify-all.sh` still documents the
   isolation-overlay exit-78 gap. Add a scheduled Linux lane with a
   `main_main/full` + `PGRUST_TEST_MODULES=1` build (and prelude-aware pgrc
   selection) after owner review of the schedule/feature contract.
