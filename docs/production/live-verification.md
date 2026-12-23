# Live pgrust verification harness

Status: W22 deliverable (2026-12-22). This document describes
`scripts/ci/live-pgrust-drills.sh`, the reusable live verification harness for
already-built pgrust binaries. The harness turns several previously
`NEEDS-VERIFICATION` runtime paths into executable PASS/FAIL/SKIP checks while
keeping the existing honesty rules: missing prerequisites are never reported as
PASS, gated experimental paths are SKIPped explicitly, and every run writes a
machine-readable JSON report plus a Markdown summary.

A live run was subsequently executed on macOS arm64 against a dev-profile build
(commit `b655e5de86`, build id `bd3510b`); see
[Current results](#current-results). PITR and long soak remain explicit SKIPs.
pgrust remains `v0.4-beta` and is not recommended for production use.

A scheduled Linux CI job (`.github/workflows/live-smoke.yml`, W29) wires a
subset of the harness on GitHub Actions `ubuntu-24.04`; it has not yet been
executed, so no GitHub Actions run evidence exists yet (see
[Integration status](#integration-status)).

## What the harness verifies

The script starts one disposable pgrust cluster under a fresh `mktemp -d` run
directory, using a private short unix-socket directory, a dynamically chosen
free port, `listen_addresses=''` (unix socket only), trust auth, and the
documented runtime baseline:

- `RUST_MIN_STACK=33554432`
- `ulimit -s 65520`
- `-c io_method=sync -c max_stack_depth=60000`
- `-c shared_buffers=16MB` (small disposable footprint)
- pgrust `initdb -D <data> --no-locale --encoding UTF8 -U postgres -A trust`

The harness checks that `<bin-dir>/postgres`, `<bin-dir>/initdb`, and
`<bin-dir>/psql` exist and are executable, that `postgres` and `initdb`
identify as pgrust, and that the share tree (`postgres.bki`, plus `timezone/`
when present) is staged beside the binaries or via `PGRUST_PGSHAREDIR`. It
exports `PGRUST_PGSHAREDIR` and `PGRUST_TZDIR` for child processes when the
share tree is found. It never builds anything and never touches existing data
directories or ports.

Modes are selected with `--modes` (comma-separated; default `all`):

| Mode | What runs | PASS / SKIP rules |
|---|---|---|
| `core` | `select version()`, `SHOW server_encoding`, create database/table, insert/select/update/delete, `BEGIN`/`UPDATE`/`ROLLBACK` rollback check, basic types (integer, numeric, boolean, timestamp, NULL), aggregates, join, sort, UTF-8 non-ASCII text, and the UTF-8-only `CREATE DATABASE ... ENCODING 'SQL_ASCII'` rejection gate | Fails if the server is not pgrust, encoding is not UTF8, SQL assertions fail, or `SQL_ASCII` creation unexpectedly succeeds. The UTF-8-only gate PASSes only when creation is rejected with an encoding/UTF8-related error. |
| `columnar` | `CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler`, `CREATE TABLE ... USING pgrcolumnar`, insert/select/update/delete | If `CREATE ACCESS METHOD` fails with an unavailable/not-supported error, SKIPs with the exact error. Once registration succeeds, any subsequent failure is FAIL (not masked). |
| `health` | `deploy/monitoring/healthcheck.sh --json` against the live cluster, asserting exit 0 and `"status": "healthy"` | FAILs on non-healthy exit/status; disk thresholds are relaxed to 99/100 to avoid disposable-host disk noise. |
| `backup-restore` | `scripts/ops/backup_logical.sh` against the pgrust server, then `scripts/ops/restore_drill.sh --mode local` into a disposable native PostgreSQL 18 cluster with row-count, UTF-8 value, marker, and checksum assertions | SKIPs with the exact reason when official PostgreSQL 18 tools (`pg_dump`, `pg_restore`, `initdb`, `postgres`, `psql`) are unavailable via `--pg-bin`, `PG_BIN`, or `initdb` on `PATH`. Fails if the tools are present and any step fails. |
| `pitr` | Default: invokes `scripts/ops/pitr_drill.sh --source-flavor pgrust` without the experimental flag, asserts the gate exits 3, then SKIPs the gated pgrust PITR path. With `--experimental-pgrust-pitr`: starts a second disposable pgrust cluster with `wal_level=logical` and local WAL archiving, then runs the gated `pitr_drill.sh --source-flavor pgrust --experimental-pgrust` cross-check into a native PG18 restore target. | Default SKIP is explicit and never reported as PASS. Experimental mode FAILs honestly if archiving, `pg_basebackup`, recovery, or verification fails; it is **not production evidence**. SKIPs if official PG18 tools are absent. |
| `self-pitr` | Default: invokes `scripts/ops/pitr_drill.sh --source-flavor pgrust --target-flavor pgrust --target-pg-bin <bin-dir>` without the experimental flag, asserts the target gate exits 3 with the expected message, then SKIPs. With `--experimental-pgrust-pitr`: starts a disposable pgrust source (`wal_level=logical`, local archiving) using the built artifact's `initdb`/`postgres`/`psql`, requires official PG18 `pg_basebackup`/`pg_verifybackup`/`psql`, and runs pgrust-source -> pgrust-target `pitr_drill.sh --source-flavor pgrust --target-flavor pgrust --experimental-pgrust` for (1) fresh basebackup + `--target-time now`, (2) reused basebackup + `--target-lsn`, (3) concurrent writer during fresh `pg_basebackup` (bounded writer loop with committed rows plus post-backup/post-target inclusion/exclusion checks via `--concurrent-writer-sql`/`--after-target-sql`), (4) `pgrcolumnar` table with insert/update/delete, `pgrc_flush`, `pgrc_compact(..., 'concat')` and PITR row/AM assertions, (5) extra database with schema/sequence plus concurrent DDL during `pg_basebackup` and post-backup DDL/data with post-target exclusion, (6) `pgrcolumnar` by-reference `pgrc_archive_parts` PITR via `--source-guc` (`reference`/`on`/min-bytes) with archived `.pgrc` parts fetched by `restore_command`, (7) multi-promotion timeline history (timeline 1 -> 2 with `--promote-archive` writing `00000002.history` + timeline-2 WAL, then restore from the same base backup + merged archive with `--target-lsn`/`--target-timeline latest` to timeline 3 via `--expect-timeline`), plus (8) missing-segment, (9) target-before-backup (`2000-01-01`), (10) failing `archive_command` (`false`, `--archive-wait 2`), (11) missing-archive-part (removed `.pgrc`), (12) corrupted-archive-part (garbage bytes in `.pgrc`), (13) truncated and garbage archived WAL segment, and (14) missing-timeline-history negatives that must exit 1. | Default gate SKIP is explicit and never reported as PASS. If the narrower official PG18 tools (`pg_basebackup`, `pg_verifybackup`, official `psql`) are unavailable, the experimental mode SKIPs with the exact reason (overall `PASS_WITH_SKIPS`, not PASS for the drill). FAILs if any happy path or expected negative misbehaves. **Experimental, not production evidence**; never part of PR gates. |
| `supervisor` | `deploy/supervisor/pgrust-supervisor.sh --check` against the initialized disposable data directory | Cheap configuration/binary/share/stack check only; no server is started under the supervisor and no crash/restart drill is claimed. |
| `soak` | Nothing | Always SKIPped with a documented reason: a sustained connection/RSS soak is not a cheap smoke check. Use `scripts/soak/connection_soak.sh` and `docs/production/soak-and-connection-testing.md` separately. |

The core, columnar, health, backup/restore, and supervisor steps all run
against the same disposable cluster (with backup/restore and experimental PITR
using their own disposable native PG18 targets; experimental `self-pitr` uses
its own disposable pgrust source and target). Typical runtime for the
default live set is expected to be well under 90 seconds when binaries and
PG18 tools are available; the long soak, replication, and failover drills are
deliberately out of scope.

### PASS / FAIL / SKIP and reports

- Every step is recorded with status, duration, detail, and step log path.
- Any FAIL makes the live exit code nonzero (1).
- SKIP is honest and does not fail the run; the overall status is
  `PASS_WITH_SKIPS` when there are no FAILs and at least one SKIP.
- A Markdown report and JSON report are always written (including dry-run and
  failure paths). They include PASS/FAIL/SKIP counts, durations, resolved
  binary/share/PG18 paths, tool and server versions, and tailed logs for each
  failed step.
- `--dry-run` prints the resolved configuration and planned steps, records
  planned steps as SKIP, writes reports with overall status `DRY_RUN`, and
  exits 0. Missing prerequisites are reported as SKIP in dry-run (so an
  unbuilt checkout can still validate the harness); a live run treats missing
  prerequisites as FAIL and exits 1.
- Cleanup traps stop only the server process(es) started by the harness
  (SIGINT, then SIGTERM, then SIGKILL if needed) and remove only the harness's
  own temp/socket directories unless `--keep` is passed.

## Building pgrust binaries first

No Rust build was run while writing this harness. Build the server, `initdb`,
and pgrust's `psql` first, with the share tree staged beside the binaries:

```bash
# Faster local iteration profile (binary + share tree under target/fast-profile/)
cargo build --locked --profile fast-profile -p main_main -p initdb -p psql

# Shipped feature set / release profile (README.md "Building from source")
cargo build --release --locked -p main_main -p initdb -p psql --features main_main/full
```

`main_main/full` enables the shipped feature set (CJK encodings, `pgcrypto`,
Parquet codecs, Snowball stemmers, contrib extensions, pool allocator). A plain
build skips some of those modules. The staged share tree must be present beside
the binaries (for example `target/release/share/` or
`target/fast-profile/share/`); alternatively set `PGRUST_PGSHAREDIR`.

Then run the harness against that directory:

```bash
scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile
```

The default `--bin-dir` is `$PGRUST_BIN_DIR` if set, otherwise
`target/release` under the repository root. Relative paths resolve from the
current directory.

## Exact usage

```bash
scripts/ci/live-pgrust-drills.sh --help

# Validate paths/tools and print the plan without starting a server (exit 0)
scripts/ci/live-pgrust-drills.sh --dry-run --bin-dir target/release

# Live smoke with reports
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release \
  --report /tmp/pgrust-live-report.md \
  --json-report /tmp/pgrust-live-report.json

# Subset of modes, with official PostgreSQL 18 tools for backup/restore
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release \
  --pg-bin /usr/lib/postgresql/18/bin \
  --modes core,columnar,health,backup-restore,supervisor

# Keep disposable logs/data/socket directory after shutdown
scripts/ci/live-pgrust-drills.sh --bin-dir target/release --keep

# Explicitly opt into the gated experimental pgrust PITR cross-check
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release --modes pitr --experimental-pgrust-pitr

# Explicitly opt into the gated experimental pgrust source -> pgrust target
# self-restore drill (needs official PG18 pg_basebackup/pg_verifybackup/psql)
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release --pg-bin /usr/lib/postgresql/18/bin \
  --modes self-pitr --experimental-pgrust-pitr
```

Options: `--bin-dir DIR`, `--pg-bin DIR`, `--modes LIST`, `--timeout SECONDS`
(default 60), `--keep`, `--experimental-pgrust-pitr`, `--report FILE`,
`--json-report FILE`, `--dry-run`/`--check`, and `-h`/`--help`. Without explicit
report paths, the Markdown report defaults to `$GITHUB_STEP_SUMMARY` in append
mode when set, else `/tmp/pgrust-live-drills-report.md`; the JSON report
defaults to the sibling `.json` (or `/tmp/pgrust-live-drills-report.json` when
appending to the Actions summary).

## Current results

### Live run (macOS arm64, dev-profile build, 2026-12-22)

Command:

```bash
scripts/ci/live-pgrust-drills.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pg-bin /Users/nx3/hb/bin \
  --report /tmp/pgrust-live-report/report.md \
  --json-report /tmp/pgrust-live-report/report.json \
  --timeout 120
```

Result: **exit 0** (`PASS_WITH_SKIPS`, 11 PASS / 0 FAIL / 2 SKIP; binary built
from the macOS portability fix commit `b655e5de86`, build id `bd3510b`):

- PASS `prerequisites` — pgrust `0.4-beta` PostgreSQL 18.6-compatible,
  `initdb (pgrust) 18.6`, `psql (PostgreSQL) 18.6 (pgrust)`, share tree staged;
- PASS `initdb` — disposable cluster initialized (`--no-locale --encoding UTF8`);
- PASS `server_start` — ready over unix socket with `io_method=sync`,
  `max_stack_depth=60000`, `shared_buffers=16MB`, `ulimit -s 65520`,
  `RUST_MIN_STACK=33554432`;
- PASS `core_version` — `PostgreSQL 18.6 (pgrust 0.4-beta, build bd3510b) on
  aarch64-apple-darwin, 64-bit`, `server_encoding=UTF8`;
- PASS `core_dml` — database/table create, insert/select/update/delete, NULL and
  UTF-8 text checks;
- PASS `core_transaction` — BEGIN/INSERT/UPDATE/ROLLBACK left values unchanged;
- PASS `core_types` — basic types, aggregates, join and sort assertions;
- PASS `core_encoding_gate` — `CREATE DATABASE ... ENCODING 'SQL_ASCII'`
  rejected with the UTF-8-only error;
- PASS `columnar` — `pgrcolumnar` registered; insert/select/update/delete
  verified (final 2 rows, sum 14.0);
- PASS `health` — `deploy/monitoring/healthcheck.sh --json` returned
  `status=healthy`, exit 0;
- PASS `backup-restore` — `backup_logical.sh` dumped pgrust DB with official
  PG18 `pg_dump` (sha256 OK); `restore_drill.sh` restored into a disposable
  native PostgreSQL 18 cluster and verified marker/rows/UTF-8 value;
- SKIP `pitr` — pgrust PITR path gated by `pitr_drill.sh` (exit 3), not
  production evidence;
- PASS `supervisor` — `pgrust-supervisor.sh --check` accepted binary/share/
  data-dir/stack config (configuration check only; no crash/restart drill);
- SKIP `soak` — long connection/RSS soak not part of smoke run.

Note: the first live run exposed an arithmetic error in this harness's initial
columnar assertion (`sum(val)=6.0` for values 1.5+2.5+3.5); it was corrected
to `7.5` (commit `1a1231cdbf`) and the rerun passed. A separate manual live
smoke also confirmed CRUD, transaction rollback, columnar CRUD, healthcheck,
and logical backup on the same build. This is a smoke gate, not a full
production certification.

### Static and dry-run validation (worktree, 2026-12-22)

- `bash -n scripts/ci/live-pgrust-drills.sh` — **OK** (GNU bash 3.2.57, the
  macOS system bash).
- `shellcheck scripts/ci/live-pgrust-drills.sh` — **OK** (ShellCheck 0.12.0,
  exit 0).
- `scripts/ci/live-pgrust-drills.sh --help` — **OK** (exit 0).
- `scripts/ci/live-pgrust-drills.sh --dry-run --report ... --json-report ...`
  — **OK** (exit 0; overall `DRY_RUN`; 0 pass / 0 fail / 10 skip; resolved bin
  dir `target/release`; official PostgreSQL 18.7 tools detected on the host
  via `PATH`, but no pgrust binaries were present so prerequisites were SKIPped;
  JSON validated with `python3 -m json.tool`).
- `scripts/ci/live-pgrust-drills.sh --modes core,health --dry-run ...` —
  **OK** (exit 0; only planned core/health steps plus prerequisites/initdb/
  server start).
- `scripts/ci/live-pgrust-drills.sh --report ... --json-report ...` (live mode
  with missing pgrust binaries) — **expected FAIL**, exit 1; wrote both reports
  with `prerequisites` FAIL and failure log tail; JSON valid.
- Invalid option checks (`--modes bogus`, `--timeout 0`, identical report and
  JSON paths) — **expected usage errors**, exit 2.

**Other not performed:** PITR cross-check (gated), long soak, replication/
failover, upgrade drill, and full columnar/compaction tests remain unexecuted;
official PostgreSQL 18.7 tools were used for backup/restore into native PG18
only and are not pgrust server evidence.

### W116 live self-PITR harness validation (Linux arm64 Docker, 2026-12-22)

`--modes self-pitr --experimental-pgrust-pitr` was executed in a disposable
Docker `postgres:18` container (image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`)
on the host, against the W109 Linux arm64 fast-profile artifact
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin`, built from
`7b966c5883`) and official PG18.7 tools at `/usr/lib/postgresql/18/bin`.
Commands:

```bash
docker exec w116-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json'
docker exec w116-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json'
docker exec w116-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /tmp/no-such-pg --modes self-pitr \
  --experimental-pgrust-pitr --timeout 60 --report /out/self-pitr-notools.md \
  --json-report /out/self-pitr-notools.json'
```

Results (all exit 0, reports/JSON/logs kept outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w116-pitr-ci/`):

- Experimental run: JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 20s total
  (`self-pitr` step 18s). Fresh basebackup -> pgrust target `--target-time now`
  passed (`PITR_DRILL_OK ... target_flavor=pgrust ... basebackup=fresh`,
  rows=3); reused basebackup -> pgrust target `--target-lsn 0/6006850` passed
  (`basebackup=existing`, rows=2). Negatives exited 1 as expected:
  missing-segment recovery failure (`disposable recovery failed...`),
  early-target row-count mismatch (`expected 2, recovered 1`), and failing
  `archive_command=false` archive wait timeout (`timed out after 2s waiting for
  000000010000000000000003`).
- Gate run (no `--experimental-pgrust-pitr`): JSON `status=PASS_WITH_SKIPS`,
  3 PASS / 0 FAIL / 1 SKIP; `self-pitr` SKIP detail records
  `pitr_drill.sh (exit 3)` gate.
- Missing PG18 tools run (`--pg-bin /tmp/no-such-pg`): JSON
  `status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL / 1 SKIP; `self-pitr` SKIP detail
  records the unavailable `pg_basebackup`/`pg_verifybackup`/`psql` directory;
  the drill is not reported as PASS.
- Offline `scripts/ops/test_pitr_drill.sh` now passes 29 cases on host and in
  the Linux container (archive missing/not-dir/no-segment, bad
  `--basebackup`, unsupported flags/combinations, stub `pg_basebackup`
  failure). `bash -n` and `shellcheck` pass for both scripts.

This is one experimental artifact/small-table run plus documented negatives; it
is not production PITR evidence. See
`docs/production/pitr-pgrust-live-results.md` (W116 addendum) for full detail.

### W126 live self-PITR extension validation (Linux arm64 Docker, 2026-12-22)

`--modes self-pitr --experimental-pgrust-pitr` was re-run in a disposable
`postgres:18` container against the same W109 Linux arm64 fast-profile artifact
(`postgres` SHA-256 `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`,
`initdb` `3466cc16...`, `psql` `24fb963c...`) and official PG18.7 tools. Commands:

```bash
docker exec w126-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art/bin --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json'
docker exec w126-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art/bin --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json'
docker exec w126-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art/bin --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --dry-run --report /out/self-pitr-dry-run.md \
  --json-report /out/self-pitr-dry-run.json'
```

Results (exit 0 each; evidence outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w126-pitr/`):

- Experimental run: JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 51s total
  (`self-pitr` step 49s). Existing time-now/LSN/concurrent/`pgrcolumnar`
  scenarios and negatives still passed. New extra-database scenario
  (`self_pitr_extra`, schema `app`, sequence `app.item_seq`, concurrent DDL +
  insert during a fresh backup) had 88 writer iterations during
  `pg_basebackup` and recovered 92 rows (pre-target count; post-target rows
  excluded), both added columns, `app.ddl_after` row, and a sequence value at
  least pre-target with `nextval` past it. New by-reference scenario took a
  base backup with empty `pg_pgrc_spool`/0 manifest spool entries, configured
  `pgrust.pgrc_parts_in_wal=reference` + `pgrust.pgrc_archive_parts=on` +
  `pgrust.pgrc_ref_min_bytes=1` via `pitr_drill.sh --source-guc`, archived 6
  `.pgrc` part files, and recovered 3 rows/sum 6.0 (post-target row excluded).
- Missing-archive-part negative: removing all `*.pgrc` from a copied archive
  made recovery exit 1 with
  `FATAL: pgrc: the file referenced at 0/1201D870 (...tmp-915-0.pgrct, 1816 bytes) is not available`
  and the documented hint/context.
- Gate run (no `--experimental-pgrust-pitr`): JSON `status=PASS_WITH_SKIPS`,
  3 PASS / 0 FAIL / 1 SKIP; `self-pitr` SKIP records the `pitr_drill.sh
  (exit 3)` gate, never drill PASS.
- Dry-run: JSON `status=DRY_RUN`, planned `self-pitr` SKIP lists the
  extra-database/DDL/sequence, by-reference `pgrc_archive_parts`, and
  missing-archive-part scenarios.
- Offline `scripts/ops/test_pitr_drill.sh` passed **44/44** cases both on the
  macOS host and in the container; `bash -n`/`shellcheck` clean.

This is still one experimental small-scale artifact/run, not production PITR
evidence. No pgrust Rust change was needed. Sequence PITR checks assert the
PostgreSQL semantics (sequence may log ahead past the target while remaining
monotonic/unique), not exact equality. Extensions/tablespaces, large objects,
long transactions, WALGEN-stamp/corrupted-part negatives, multiple promotions/
timeline history, larger/concurrent columnar workloads, fsync/power loss,
archive retention/offsite/encryption, x86_64/release, and CI wiring remain
open. See `docs/production/pitr-pgrust-live-results.md` (W126 addendum).

### W141 live self-PITR timeline-history and corruption validation (Linux arm64 Docker, 2026-12-22)

`--modes self-pitr --experimental-pgrust-pitr` was re-run in a disposable
`postgres:18` container against the same W109 Linux arm64 fast-profile artifact
(`postgres` SHA-256 `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`,
`initdb` `3466cc16...`, `psql` `24fb963c...`) and official PG18.7 tools.
Commands (worktree/artifact mounted read-only, reports in `/out`):

```bash
docker exec w141-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json'
docker exec w141-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json'
docker exec w141-pitr bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --dry-run --report /out/self-pitr-dry-run.md \
  --json-report /out/self-pitr-dry-run.json'
docker exec w141-pitr bash -lc 'cd /repo && bash scripts/ops/test_pitr_drill.sh'
```

Results (all exit 0; evidence outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w141-pitr/`):

- Experimental run: JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 43s total
  (`self-pitr` 42s). All prior scenarios/negatives still passed. New
  multi-promotion scenario: timeline-1 base backup (`self_pitr_timeline`) ->
  recovery/promotion to timeline 2 with row 3 (after backup) and row 4
  (`--after-promote-sql`), `00000002.history` + timeline-2 WAL archived via
  `--promote-archive` (`promoted_lsn=0/15012AF8`) -> merged archive restored
  from the same base backup to timeline 3 with 4 rows and both
  `00000003.history`/`00000002.history` in recovered `pg_wal`.
- New negatives exited 1 with the expected failure modes: corrupted `.pgrc`
  archive part bytes (`FATAL: pgrc: the file restored from the archive ...
  does not hold the referenced bytes`), truncated WAL segment (`archive file
  "..." has wrong size: 21 instead of 16777216`), garbage zeroed WAL segment
  (`invalid magic number 0000` + `FATAL: recovery ended before configured
  recovery target was reached`), and missing timeline history for explicit
  `--target-timeline 2` (`FATAL: recovery target timeline 2 does not exist`).
- Gate run (no `--experimental-pgrust-pitr`): JSON `status=PASS_WITH_SKIPS`,
  3 PASS / 0 FAIL / 1 SKIP; `self-pitr` SKIP records the `pitr_drill.sh
  (exit 3)` gate, never drill PASS.
- Dry-run: JSON `status=DRY_RUN`; planned `self-pitr` SKIP lists multi-promotion
  timeline history and the new corruption negatives.
- Offline `scripts/ops/test_pitr_drill.sh` passed **58/58** cases both on the
  macOS host and in the Linux container; `bash -n`/`shellcheck` clean.

This is still experimental small-scale evidence, not production PITR. No pgrust
Rust change was needed and no pgrust recovery/archive bug was found. Remaining
gaps: extensions/tablespaces, large objects, long-running transactions,
WALGEN-stamp missing-generation negative, high-volume/MVCC/columnar workloads,
fsync/power loss, archive retention/offsite/encryption, x86_64/release builds,
hosted CI wiring, and RTO/RPO policy. See
`docs/production/pitr-pgrust-live-results.md` (W141 addendum).

### W146 full-feature library-backed extension PITR validation (Linux arm64 Docker, 2026-12-23)

W146 built a fresh Linux arm64 fast-profile artifact with
`--features main_main/full` (Docker `rust:1.96-bookworm`, `rustc 1.96.0`,
106 s, `postgres` SHA-256
`bd9fc67302207ae4223bae64fc205512d6a8a151f3a842335435fd5dfac910ea`, 48 staged
extension controls) and re-ran the experimental `self-pitr` harness with the
new library-backed extension scenario and `--require-library-extensions`
(evidence outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w146-pitr-full/`). Results (all
exit 0): experimental run JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 79 s
(`self-pitr` 78 s); default gate `PASS_WITH_SKIPS` (3/0/1, `self-pitr` gate
exit 3); dry-run `DRY_RUN`; full `core,columnar,health,supervisor` smoke PASS
11/0/0; offline `scripts/ops/test_pitr_drill.sh` **79/79** (host and
container). New Scenario 12 created `pgcrypto` 1.4, `hstore` 1.8, and
`uuid-ossp` 1.1, a table with `hstore`/`uuid`/`bytea` columns, a custom SQL
wrapper function, btree + GIN `hstore` indexes, post-backup row/index/table,
and post-target rows; pgrust PITR recovery verified extension versions via new
`--verify-extension NAME[=VERSION]` (`extensions=3` in `PITR_DRILL_OK`),
digest/hmac/AES decrypt/hstore operators/`uuid_generate_v5`, both tables, all
indexes, and post-target exclusion. No pgrust Rust fix was needed.

On the default-feature W143 artifact (no `--require-library-extensions`),
`self-pitr` still passed with explicit detail
`library-backed extension PITR skipped (artifact lacks contrib runtime
builtins: ERROR: could not access file "pgcrypto": No such file or directory
...)`; `--require-library-extensions` requires `--experimental-pgrust-pitr`
and fails closed when contrib runtime is missing. W146 also investigated the
WALGEN missing-generation negative and found `WalGen`/`missing_generation` and
`XLOG_SMGR_TABLE_DIR_GEN` redo/description present but unwired. **W149 wired
the producer and loader and live-validated it:** every logged publish emits
`TABLE_DIR_GEN` and writes `WALGEN`; catalog load validates manifests/parts/
chain; BASE1 PITR preserved `WALGEN`, BASE1 with `WALGEN` deleted rebuilt it by
redo, and removed/truncated/missing-generation/removed-part negatives exited 1
with typed refusals (fresh Linux arm64 fast-profile artifact; evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w149-walgen/`). Remaining gaps:
WALGEN hot-standby/streaming-failover/multi-table/DDL/power-loss/scale
validation, other/`shared_preload_libraries` extensions, multiple/large
tablespaces, multi-GB/import-export LOs, high-volume/MVCC/columnar scale,
fsync/power loss, archive retention/offsite/encryption, x86_64/release builds,
hosted CI wiring (W153 fixed the workflow artifact to full features +
`--require-library-extensions`; hosted Actions execution remains blocked),
and RTO/RPO policy. See `docs/production/pitr-pgrust-live-results.md` (W146,
W149 and W153 addenda).

### W153 full-feature extension PITR on W149+ WALGEN tree + workflow full-artifact (Linux arm64 Docker, 2026-12-23)

W153 built a fresh current Linux arm64 fast-profile artifact with all six
binaries and `--features main_main/full` from base `afc16a8350` (includes W149
WALGEN publish/loader; Docker `rust:1.96-bookworm`, `rustc 1.96.0`, isolated
cargo volumes, 96 s, 48 staged extension controls, `postgres` SHA-256
`4818f18662c43a7640990f1891ea71932a00c1bfb58f7f2b49461cbcb863cd1a`) and
reran the experimental `self-pitr` harness with
`--experimental-pgrust-pitr --require-library-extensions` (evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/`). Results (all
exit 0): experimental JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 53 s;
default gate `PASS_WITH_SKIPS` (3/0/1, `self-pitr` gate exit 3); dry-run
`DRY_RUN` (1/0/3); `--require-library-extensions` without
`--experimental-pgrust-pitr` exit 2; full `core,columnar,health,supervisor`
smoke PASS 11/0/0; offline `test_pitr_drill.sh` **79/79** in `postgres:18`.
Library-backed extensions `pgcrypto` 1.4 / `hstore` 1.8 / `uuid-ossp` 1.1
passed with versions verified (`extensions=3`), 12 verify-SQL checks, tables
and post-target exclusions; existing intagg/LO/long-tx/tablespace/timeline/
columnar/by-reference scenarios and expected negatives stayed green. WALGEN
stamps were present in source data dirs/base backups (for example `pgrc-walgen
1` entries `8 780` / `9 782` and `9 786` / `10 788`) and columnar PITR
recovered them without load refusal. No pgrust extension/PITR/columnar-WALGEN
bug was found; no Rust fix was needed.

Workflow/gating update: `.github/workflows/experimental-live-drills.yml`
`build-artifact` now builds all six packages with `--features
main_main/full`, fails closed if `pgcrypto`/`hstore`/`uuid-ossp`/`intagg`
controls are absent, and the `self-pitr` experimental step passes
`--require-library-extensions` (default gate still PASS_WITH_SKIPS/exit 3;
reports/logs unchanged). `scripts/ci/experimental_report.py self-pitr` now
fails closed if the report detail says library-backed extension PITR skipped
or lacks the full-feature extension coverage marker (W153 report accepted,
W149 default-artifact report rejected exit 1). Local workflow-step validation
and `actionlint`/shellcheck/`verify-all.sh` lanes passed; **hosted dispatch
remains blocked** (`HTTP 422 Actions has been disabled for this repository`).
Still experimental small-scale evidence, not production PITR: WALGEN
hot-standby/streaming-failover/multi-table/DDL/power-loss/scale, other/
`shared_preload_libraries` extensions, multiple/large tablespaces, multi-GB/
import-export LOs, scale, fsync/power loss, archive retention/offsite/
encryption, x86_64/release, RTO/RPO and hosted CI remain open. See
`docs/production/pitr-pgrust-live-results.md` (W153 addendum).

## Integration status

- Workflow: `.github/workflows/live-smoke.yml` (W29; weekly Sunday 04:17 UTC +
  `workflow_dispatch`, single `live-smoke` job on `ubuntu-24.04`,
  `timeout-minutes: 60`, `permissions: contents: read`, concurrency group
  `live-smoke-${{ github.ref }}`).
- Build: installs Rust 1.96.0 + `Swatinem/rust-cache@v2`
  (`shared-key: live-smoke`); apt installs
  `build-essential pkg-config libre2-dev libssl-dev`; runs
  `bash -n scripts/ci/live-pgrust-drills.sh`; then
  `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql`
  with default features only. No `main_main/full`: the Snowball stemmers,
  extra contrib extensions, and vendored OpenSSL are skipped; `native-code`,
  `pagepool-global`, and `pgrcolumnar` are included (columnar is not
  feature-gated).
- Live run: `scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile
  --modes core,columnar,health,supervisor --timeout 180 --report
  "$RUNNER_TEMP/pgrust-live-report.md" --json-report
  "$RUNNER_TEMP/pgrust-live-report.json"`; the Markdown report is appended to
  `$GITHUB_STEP_SUMMARY`, and both reports are uploaded as the
  `live-pgrust-report` artifact (`if: always()`).
- Covered: `core`, `columnar`, `health`, `supervisor` (`--check` configuration
  validation only).
- Not CI-wired here: `backup-restore` (omitted from `--modes`; needs official
  PostgreSQL 18 tools), `pitr` and `self-pitr` (gated/experimental;
  `self-pitr` also needs official PG18 `pg_basebackup`/`pg_verifybackup`/`psql`,
  which this job does not install), replication/failover, upgrade, long soak,
  crash injection, the shipped `main_main/full` dist-profile release build
  (release workflow), and Linux aarch64. The W116 `self-pitr` live run was
  local Docker only; `self-pitr` remains intentionally outside `live-smoke`
  and all PR mandatory gates. W134 adds a separate explicit experimental
  workflow for it (below).
- Status: **workflow added, not yet executed on GitHub Actions.** No GitHub
  Actions run result or artifact is recorded in this checkout; the macOS live
  run below remains the only recorded live execution.

### Experimental live-drills workflow (W134, W153 full-feature artifact)

`.github/workflows/experimental-live-drills.yml` wires the gated experimental
live drills without promoting them to production or PR gates. It is triggered
weekly on Sunday 04:37 UTC (offset from nightly 03:17, macos 03:47, live-smoke
04:17, linux-regress 05:17) and by `workflow_dispatch` with boolean inputs
`self_pitr`, `replication`, and `split_brain` (all default `true`; the build
job always runs). Permissions are `contents: read`, concurrency group
`experimental-live-drills-${{ github.ref }}`, and no secrets are used.

Jobs and exact commands (all containers are disposable `postgres:18`, run as
non-root `--user postgres`, `--network none`, read-only repo/artifact mounts,
`/tmp` tmpfs, writable `/out` report mount):

- `build-artifact` (ubuntu-24.04, 90 min): Rust 1.96.0 + rust-cache, apt
  `build-essential pkg-config libre2-dev libssl-dev`, `bash -n` on
  `scripts/ci/live-pgrust-drills.sh`, `scripts/ops/pitr_drill.sh`,
  `scripts/replication/physical_failover_drill.sh`,
  `scripts/replication/ha_splitbrain_drill.sh`, `py_compile` on
  `scripts/ci/experimental_report.py`; builds
  `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql
  -p pg_controldata_cli -p pg_checksums_cli -p pg_waldump_cli --features
  main_main/full` (W153 full-feature build), verifies staged
  `pgcrypto`/`hstore`/`uuid-ossp`/`intagg` extension controls, and uploads
  `pgrust-fast-profile-experimental` (the six binaries plus staged `share/`,
  retention 14 days).
- `self-pitr` (30 min, needs `build-artifact`): downloads the artifact and runs
  inside `postgres:18` (1) offline `bash scripts/ops/test_pitr_drill.sh` (79
  cases), (2) the gated default `scripts/ci/live-pgrust-drills.sh --bin-dir
  /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr --timeout 60`,
  which must stay `PASS_WITH_SKIPS` with `self-pitr` **SKIP** (gate exit 3),
  then (3) `scripts/ci/live-pgrust-drills.sh ... --modes self-pitr
  --experimental-pgrust-pitr --require-library-extensions --timeout 60
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json`,
  which must be `PASS` with 0 SKIP; uploads `experimental-self-pitr-report`
  (30 days: gate/experimental MD+JSON, console logs, offline test log).
- `replication` (30 min, needs `build-artifact`): runs offline `bash
  scripts/replication/test_replication_drills.sh` (13 cases), then expects
  `scripts/replication/physical_failover_drill.sh --pg-bin
  /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share
  --replica-flavor pgrust --timeout 90` (no experimental flag) to exit 3 with
  `PASS_WITH_GATED_PROMOTE` and a `GATED` promote step; then runs the explicit
  experimental drill with `--experimental-pgrust-promote --tls-scram
  --primary-port 55462 --replica-port 55463`, requiring exit 0, `PASS`,
  `promotion.experimental_pgrust_promote=true`, `production_supported=false`,
  TLS/SCRAM verify-full and timeline bump. Uploads
  `experimental-replication-report` (30 days: reports, console/offline logs,
  and copied diagnostic server/TLS logs; the kept worker run dir is removed
  inside the container before the mount is uploaded, so no generated cert/key/
  passfile or data dir is uploaded).
- `split-brain` (30 min, needs `build-artifact`): runs `bash
  scripts/replication/ha_splitbrain_drill.sh --experimental-split-brain
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir
  /art/share --old-primary-port 55452 --promoted-port 55453 --rebuilt-port
  55454 --cascade-port 55455 --timeout 90`; uploads
  `experimental-split-brain-report` (30 days: JSON report, console log, copied
  diagnostic logs; run data dir removed inside the container).

Honesty/gating policy: jobs fail on drill errors; after each container run
`scripts/ci/experimental_report.py <kind> <report.json>` validates the JSON and
appends an explicit `EXPERIMENTAL — not production evidence` Markdown summary.
Unexpected SKIP/dry-run status, missing not-production-evidence markers, or a
missing experimental flag fails closed; default gate checks still prove exit 3
/ SKIP is preserved. W153 also makes `experimental_report.py self-pitr` fail
closed if the full-feature library-backed extension scenario was skipped or
its coverage marker is missing. `scripts/ci/verify-all.sh --lane script-dry-runs` (nightly
`script-gates`) also now runs the offline `test_pitr_drill.sh` and
`test_replication_drills.sh` self-tests, so the cheap offline tests are gated
while live drills remain experimental-only.

Local validation (2026-12-23, W134): the three drill jobs' workflow run steps
were executed locally on macOS arm64 Docker `postgres:18` (digest
`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`)
against the existing Linux arm64 `fast-profile` artifact
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/bin`, which provides
`postgres`/`initdb`/`psql`/`share`; the local harness relaxed only the
artifact-presence loop for the three read-only CLIs, and did not run
`build-artifact` or the GitHub upload/download actions). All steps exited 0:
self-PITR gate `PASS_WITH_SKIPS` (3 PASS / 0 FAIL / 1 SKIP, `self-pitr` SKIP
exit 3), experimental self-PITR `PASS` (4 PASS / 0 FAIL / 0 SKIP, 26 s);
offline replication tests 13/13, default pgrust promotion gate exit 3
`PASS_WITH_GATED_PROMOTE`, experimental TLS/SCRAM promotion `PASS` (timeline
00000001 -> 00000002, TLSv1.3); split-brain `PASS` (24 s; old primary writable
without fencing, timeline divergence, 20 rows/3048 B loss under injected gap,
RTO ~105-118 ms). `actionlint` passed on all 10 workflow YAMLs, `script-lint`
passed (including `py_compile` of the new helper), and `script-dry-runs` passed
with the new offline tests. **Hosted Actions execution is still required**:
the workflow has not been dispatched yet and no hosted artifacts/run IDs are
claimed; after merge, dispatch `workflow_dispatch` and record the run ID and
artifact results before treating the cadence as evidenced.

## Integration path for nightly CI

The W22 worktree intentionally did not modify `.github/workflows/**`,
`scripts/ci/verify-all.sh`, or other existing files. W29 adds the scheduled
`live-smoke` workflow described above for the `core,columnar,health,supervisor`
subset; the remaining follow-ups are:

1. Add a build/artifact job that compiles pgrust (for example
   `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql`
   or the release/full build) and uploads `postgres`, `initdb`, `psql`, and the
   staged `share/` tree (for example as a `pgrust-bin` artifact).
2. In the live job, download/extract that artifact into a bin directory and run
   `scripts/ci/live-pgrust-drills.sh --bin-dir <artifact-bin> --report ... --json-report ...`.
   When the runner has official PostgreSQL 18 tools, pass `--pg-bin <pg18-bin>`
   (or use a `postgres:18`-based container that retains the official client
   tools) so `backup-restore` runs instead of SKIPping.
3. Upload the Markdown/JSON reports as an Actions artifact and append the
   Markdown to `$GITHUB_STEP_SUMMARY` (the harness already supports
   `GITHUB_STEP_SUMMARY` append mode when `--report` is omitted).
4. Start with `--modes core,columnar,health,supervisor` as the first live gate,
   add `backup-restore` once PG18 tools are guaranteed, and keep `pitr` and
   `self-pitr` as explicit default SKIPs unless a separate opt-in experimental
   job is created (for example a non-blocking `postgres:18` container job with
   the built artifact and `--experimental-pgrust-pitr`). W134 added that
   separate experimental workflow (see above); `live-smoke` is unchanged.
5. Add a matching lane in `scripts/ci/verify-all.sh` and a job in
   `.github/workflows/nightly.yml` only after the build/artifact job exists;
   until then the harness remains runnable manually and by the dry-run checks
   above.

## Limitations and remaining NEEDS-VERIFICATION areas

The harness is a live smoke gate, not a production-readiness certification. It
does **not** close these gaps:

- **Replication/failover:** no pgrust logical subscriber, physical streaming
  replica, or promotion drill is run here. `scripts/replication/preflight.sh`,
  `scripts/replication/logical_drill.sh`, and
  `scripts/replication/physical_failover_drill.sh` remain the dedicated
  harnesses; pgrust-side replication/promotion paths remain
  NEEDS-VERIFICATION and promotion remains gated/experimental.
- **Backup/restore/PITR/upgrade:** backup/restore covers only one logical
  database via official PostgreSQL 18 `pg_dump`/`pg_restore` into a native PG18
  target. pgrust has no native `pg_dump`/`pg_restore`/`pg_basebackup`/
  `pg_verifybackup`/`pg_checksums`/`pg_upgrade`; pgrust PITR/basebackup and
  self-restore are gated/experimental and the opt-in cross-check/self-PITR
  modes are not production evidence. W116 added a repeatable `self-pitr` mode
  and live-validated small-table time/LSN plus archive-failure/missing-segment/
  early-target negatives; W119 added experimental concurrent-writer-during-
  basebackup and small `pgrcolumnar` DML/flush/compaction PITR scenarios and
  live-passed them on the W109 Linux arm64 artifact; W126 added
  extra-database/schema/sequence + DDL during/after backup and `pgrcolumnar`
  by-reference `pgrc_archive_parts` scenarios with a missing-archive-part
  negative; W141 added multi-promotion timeline history (1 -> 2 -> 3) and
  corrupted `.pgrc` archive-part, truncated/garbage WAL-segment, and
  missing-timeline-history negatives, also live-passed on the W109 artifact;
  W143 added SQL-only extension `intagg`, large objects, long transactions,
  and a relocated tablespace on a fresh default-feature artifact; W146 added
  library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`,
  `--verify-extension`, `--require-library-extensions`) on a fresh
  `main_main/full` artifact, and found the WALGEN missing-generation mechanism
  unwired at that time; W149 then wired the publish producer and catalog
  loader (`WALGEN` written/validated, preserved/rebuilt through PITR, typed
  fail-loud negatives) on a fresh fast-profile artifact; W153 reran the
  full-feature library-backed extension self-PITR (`--require-library-extensions`)
  on a fresh current W149+ full-feature artifact and wired the experimental
  workflow to build/use full features with fail-closed report validation.
  Larger scale, other/`shared_preload_libraries` extensions, WALGEN
  hot-standby/streaming-failover/multi-table/DDL/power-loss validation,
  fsync/power loss, archive retention/offsite/encryption and hosted CI
  execution (Actions disabled) remain open. No upgrade drill from a prior
  pgrust release or native PG18 is run.
- **Columnar depth:** only a small `pgrcolumnar` access-method and
  insert/select/update/delete smoke is covered (W119 also covers one small
  flush/concat-compaction table through PITR restore; W126 covers a small
  by-reference `pgrc_archive_parts` PITR table plus missing-archive-part
  negative). Concurrent compaction,
  `ON CONFLICT`/`MERGE` refusal boundaries, Parquet codecs, larger columnar
  backup/PITR/replication consistency, and the `pgrc_qa` suites remain
  NEEDS-VERIFICATION.
- **Soak/connection scale:** `soak` is always SKIPped here; 5k-connection Linux
  validation, per-connection memory targets, and the 24–72h RSS-creep gate are
  still open.
- **Health/observability:** `healthcheck.sh` is exercised against one live
  disposable cluster, but the external Prometheus exporter/textfile/log watcher,
  alert rules, TLS/auth hardening, and clean-host deployment are not exercised.
- **Supervisor:** only `--check` configuration validation is run; no
  supervised server start, crash artifact, restart-backoff, or clean-host
  systemd drill is claimed.
- **Core SQL coverage:** the core mode is a small compatibility smoke (types,
  DML, transactions, aggregates/join/sort, UTF8, encoding gate), not the full
  regression/isolation/differential/fuzz/crash-simulator suites.
- **Performance/release:** no ClickBench/pgbench benchmark, PGO/tuned artifact,
  signing/notarization/SBOM/provenance, or Docker release image check is run.

See `docs/production/verification-gaps.md` and `docs/production/GOALS.md` for
the authoritative remaining gap inventory and status.
