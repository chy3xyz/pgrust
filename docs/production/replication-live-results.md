# Live pgrust replication drill results

Status: W25 deliverable (2026-12-22), extended by W125 (2026-12-23). First
recorded live pgrust-target runs of the replication harness in
`scripts/replication/` were on macOS; W125 adds fresh Linux aarch64 evidence
for the experimental pgrust promotion path (disposable native PG18.7 primary
+ pgrust standby, `pg_promote`, timeline bump, post-promote writes/reads,
data checksums), sustained/reconnect/crash stress, and manual TLS/SCRAM
experiments. Results remain from disposable single-host runs on local
development artifacts. They are **not** a production certification and do not
close the gated promotion/failover or advanced logical-replication gaps.

**Production posture is unchanged:** native PostgreSQL 18 remains the source of
truth and the failover path. pgrust is the read-only analytical replica /
subscriber; pgrust promotion/failover remains gated/experimental and not
production supported.

## Builds and host used

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-21T18:42Z–18:43Z (local 2026-12-22 CST) |
| Host | macOS 27.2.1 (Darwin 27.2.0, `aarch64-apple-darwin`), Apple arm64 |
| Worktree | `/Users/nx3/ws_outrepo/pgrust-wt/w25-live-replication`, branch `swarm/w25-live-replication` |
| pgrust build (read-only) | `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug` (w24 worktree HEAD `b655e5de864c34419d8e09afef7f11927e783593`) |
| pgrust `postgres --version` | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` |
| pgrust `initdb --version` | `initdb (pgrust) 18.6` |
| pgrust runtime identity | `PostgreSQL 18.6 (pgrust 0.4-beta, build bd3510b) on aarch64-apple-darwin, 64-bit` |
| pgrust share tree | `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share` (`postgres.bki`, timezone, etc. present) |
| Official PG18 tools | `/Users/nx3/hb/bin`: `postgres`, `initdb`, `psql`, `pg_basebackup`, `pg_verifybackup`, `pg_dump` all `18.7 (Homebrew)` |
| Shell/tools | GNU bash 3.2.57 (macOS), ShellCheck 0.12.0 |
| Runtime baseline | `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `-c io_method=sync -c max_stack_depth=60000`, UTF8 clusters, trust auth on `127.0.0.1`, disposable ports 56440–56447 |

The pgrust dev build emits two non-fatal startup notices during these runs:
`WARNING: regexp engines: spencer only — RE2 was not linked into this build`
and the debug cost-profile log line. Neither affected replication behavior.

## Harness changes

None were required. `scripts/replication/preflight.sh`,
`logical_drill.sh`, and `physical_failover_drill.sh` already accept
`--pgrust-bin` / `--pgrust-share-dir` and the `--target-flavor pgrust` /
`--replica-flavor pgrust` modes, run disposable temp clusters on non-default
ports, and clean up only their own processes and temp directories.

## Commands run and results

All commands were run from the W25 worktree with a fresh `mktemp -d` work
directory (removed after inspection). Reports were written under that temp
directory; the server/temp directories were cleaned up after capturing the
excerpts below. No w24 files were modified.

### 1. Preflight `--for all` — PASS (exit 0)

```bash
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w25-preflight.XXXXXX")
scripts/replication/preflight.sh \
  --pg-bin /Users/nx3/hb/bin \
  --pgrust-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pgrust-share-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share \
  --work-dir "$WORK" --for all \
  --source-port 56440 --target-port 56441 \
  --primary-port 56442 --replica-port 56443
```

Result: `Summary: PASS=24 WARN=1 FAIL=0`, `Preflight result: PASS`, exit 0.
Support matrix:

| Matrix row | Result | Detail |
|---|---|---|
| `logical_drill_ready` | PASS | official PG18 source + pgrust subscriber prerequisites present |
| `logical_snapshot_fallback` | PASS | `pg_dump` + pgrust target available |
| `physical_drill_ready` | PASS | official PG18 basebackup/verify tools + pgrust replica binaries present |
| `pgrust_promotion` | WARN (GATED) | promotion not production-validated; drill exits 3 unless `--experimental-pgrust-promote` |

All binary/version checks (PG18.7 tools, pgrust postgres/initdb/share tree),
work-dir probe, four free/distinct ports, and environment checks passed.

### 2. Logical replication drill (native PG18.7 publisher -> pgrust subscriber) — PASS (exit 0)

```bash
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w25-logical.XXXXXX")
scripts/replication/logical_drill.sh \
  --pg-bin /Users/nx3/hb/bin \
  --pgrust-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pgrust-share-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share \
  --mode logical --target-flavor pgrust \
  --source-port 56440 --target-port 56441 --timeout 90 \
  --work-dir "$WORK" --report "$WORK/report.json" --keep
```

Result: `status=PASS`, `exit_code=0`, 5 s, schema
`pgrust_drill_20261221184234_91860`. Steps recorded by the report:

| Step | Status | Evidence |
|---|---|---|
| `create_test_schema` | PASS | `pgrust_drill_...` schema, `items(id, note, val)` + `item_seq`; source seeded 3 rows, target empty |
| `create_publication` | PASS | publication `..._pub` on native PG18.7 source |
| `create_subscription` | PASS | subscription `..._sub`, slot `..._slot`, `copy_data=true` on pgrust target |
| `initial_table_sync` | PASS | initial checksum `3:6c55fb80be3a9729f53d5ee6a7fecba0`; `pg_subscription_rel.srsubstate='r'` |
| `dml_insert_update_delete` | PASS | INSERT id=4, UPDATE id=2, DELETE id=3 -> 3 rows, checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28` matching source/target |
| `sequence_caveat` | OBSERVED | source sequence state `100:true`, target `100:false` (diverged as expected; sequence-generated row replicated by value) |
| `ddl_not_replicated` | PASS | source `ALTER TABLE ... ADD COLUMN tag text` not reflected on target (column count 0) |
| `manual_ddl_apply_and_replicate` | PASS | manual target `ALTER TABLE`, then tagged row replicated; final checksum `5:33c92ebce7ea8bbe12aac0954ca1415f` |
| `final_subscription_check` | PASS | subscription enabled `t`, ready relations `1`, final checksums match |

Source log excerpt confirmed `CREATE_REPLICATION_SLOT ... LOGICAL pgoutput`,
`START_REPLICATION ... LOGICAL ... (proto_version '4', streaming 'parallel',
origin 'any', publication_names '"pgrust_drill_..._pub"')`, and tablesync slot
creation/use. Target pgrust log confirmed:

```text
LOG:  logical replication apply worker for subscription "pgrust_drill_20261221184234_91860_sub" has started
LOG:  logical replication table synchronization worker for subscription "pgrust_drill_20261221184234_91860_sub", table "items" has started
LOG:  logical replication table synchronization worker for subscription "pgrust_drill_20261221184234_91860_sub", relation OID 16385 has finished
```

There were no replication errors or crashes on either side. The `FATAL:
terminating logical replication worker due to administrator command` lines at
the end are from the drill's intentional fast shutdown.

### 3. Logical snapshot fallback drill (non-replicating) — PASS (exit 0)

```bash
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w25-snapshot.XXXXXX")
scripts/replication/logical_drill.sh \
  --pg-bin /Users/nx3/hb/bin \
  --pgrust-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pgrust-share-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share \
  --mode snapshot-fallback --target-flavor pgrust \
  --source-port 56444 --target-port 56445 --timeout 90 \
  --work-dir "$WORK" --report "$WORK/report.json"
```

Result: `status=PASS`, `exit_code=0`, 5 s, schema
`pgrust_drill_20261221184245_92897`. Official PG18.7 `pg_dump --data-only
--no-owner --no-privileges --schema=...` restored into pgrust via `psql`.

| Step | Status | Evidence |
|---|---|---|
| `initial_snapshot_restore` | PASS | checksum `3:6c55fb80be3a9729f53d5ee6a7fecba0` matched source |
| `delta_not_auto_applied` | PASS | target stayed at initial snapshot checksum while source moved to `3:d8d21dd395e4bc0352270d7ab1ec5f28` (expected stale delta; RPO is refresh interval) |
| `snapshot_refresh` | PASS | truncate target + fresh dump/restore; checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28` |
| `sequence_caveat` | OBSERVED | source `100:false`, target `100:false` (sequence was never called in this mode, so this run does not prove `setval` handling for a called sequence) |
| `ddl_not_replicated` | PASS | source `ALTER TABLE ADD COLUMN tag` not present on target |
| `manual_ddl_apply_and_refresh` | PASS | manual target DDL + fresh snapshot; 4 rows, checksum `4:fd5d5b5049d91b4cc5b3320587d685fc` |

### 4. Physical streaming drill, pgrust replica, non-promoting — PASS (exit 0)

```bash
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w25-physical.XXXXXX")
scripts/replication/physical_failover_drill.sh \
  --pg-bin /Users/nx3/hb/bin \
  --pgrust-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pgrust-share-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share \
  --replica-flavor pgrust --no-promote \
  --primary-port 56442 --replica-port 56443 --timeout 90 \
  --work-dir "$WORK" --report "$WORK/report.json" --keep
```

Result: `status=PASS`, `exit_code=0`, 2 s, schema
`pgrust_drill_20261221184253_93882`, slot `..._slot`.

| Step | Status | Evidence |
|---|---|---|
| `primary_test_schema` | PASS | disposable native PG18.7 primary (`wal_level=replica`), 3 seed rows, checksum `3:6c55fb80be3a9729f53d5ee6a7fecba0` |
| `create_physical_slot` | PASS | physical slot `pgrust_drill_..._slot` created on primary |
| `pg_basebackup` | PASS | official PG18.7 `pg_basebackup -X stream -c fast` into disposable replica dir |
| `pg_verifybackup` | PASS | `pg_verifybackup` verified `backup_manifest` (`backup successfully verified`) |
| `start_replica` | PASS | pgrust replica in recovery (`pg_is_in_recovery()=true`), identity `PostgreSQL 18.6 (pgrust 0.4-beta, build bd3510b)` |
| `streaming_catchup` | PASS | primary LSN `0/30002A8`, replica replay LSN `0/30002A8`, checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28` after INSERT/UPDATE/DELETE |
| `lag_observation` | OBSERVED | primary `pg_stat_replication` replay lag `0B`; slot state `active=t`, `restart_lsn=0/30002A8`, `confirmed_flush_lsn=` empty (physical slot) |
| `replica_read_only` | PASS | write rejected: `ERROR:  cannot execute INSERT in a read-only transaction` |
| `promote` | SKIP | skipped by `--no-promote` |

pgrust replica log excerpt confirmed startup, recovery, and streaming:

```text
LOG:  starting backup recovery with redo LSN 0/2000028, checkpoint LSN 0/2000080, on timeline ID 1
LOG:  entering standby mode
LOG:  consistent recovery state reached at 0/2000120
LOG:  database system is ready to accept read-only connections
LOG:  started streaming WAL from primary at 0/3000000 on timeline 1
ERROR:  cannot execute INSERT in a read-only transaction
```

The `FATAL: terminating walreceiver process due to administrator command` line
at the end came from the drill's intentional fast shutdown, not a crash.

### 5. Physical pgrust default gated mode (no experimental promotion) — PASS_WITH_GATED_PROMOTE (exit 3)

To verify the gate still blocks pgrust promotion by default, the same physical
drill was run without `--no-promote` or `--experimental-pgrust-promote` on
fresh ports 56446/56447:

```bash
scripts/replication/physical_failover_drill.sh \
  --pg-bin /Users/nx3/hb/bin \
  --pgrust-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --pgrust-share-dir /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug/share \
  --replica-flavor pgrust \
  --primary-port 56446 --replica-port 56447 --timeout 90 \
  --work-dir "$WORK" --report "$WORK/report.json"
```

Result: `status=PASS_WITH_GATED_PROMOTE`, `exit_code=3`, 2 s, schema
`pgrust_drill_20261221184301_94880`. All streaming/read-only steps passed
again; `promotion.performed=false`, `promotion.gated=true`,
`promotion.production_supported=false`, and step `promote` = `GATED`. No
`pg_promote()` call was made. The `--experimental-pgrust-promote` path was
deliberately not run.

## W125 follow-up (2026-12-23): Linux promotion, sustained/reconnect, TLS/SCRAM

Fresh Linux aarch64 artifact built from base HEAD
`5ddf424028a781c7544e235689fdcece192e0ea4` (branch
`swarm/w125-replication-failover`, no Rust changes) in Docker
`rust:1.96-bookworm` with Rust/Cargo 1.96.0:
`cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12`
(`BUILD_RC=0`, 145 s). Artifact `postgres` SHA-256
`215aa6876cd55054cb4cc1b3a10ec263992f0996b1a900807dfe70202fc06f09`
(pgrust `0.4-beta`, PostgreSQL 18.6 compatible); official tools
`PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)` from `postgres:18` image
`5bf055c7e002`. Evidence/logs/scripts outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/`.

### Script fix/enhancement

`scripts/replication/physical_failover_drill.sh` now also verifies
`data_checksums=on` on primary and replica, records replica
`pg_stat_wal_receiver` fields on the success path, verifies the post-promotion
timeline bump (`pg_walfile_name()` TLI `N` -> `N+1`), and emits
`promotion.timeline_bumped`/`primary_timeline`/`promoted_timeline` plus
`checks.primary_data_checksums`/`replica_data_checksums`. Native PG18
reference behavior, gating (exit 3 by default for pgrust), cleanup and `--check`
are preserved (`bash -n`, ShellCheck 0.12.0, both `--check` modes PASS). No
Rust source bug was found; no Rust files changed.

### Live results

| Run | Result | Key evidence |
|---|---|---|
| pgrust `--experimental-pgrust-promote` | PASS exit 0 (3 s) | `pg_basebackup`/`pg_verifybackup` PASS; `data_checksums=on/on`; catch-up LSN `0/30002A8` checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28`; read-only rejection PASS; `pg_promote(true, 90)`=`t`, `pg_is_in_recovery()=false`; data checksum + probe INSERT/read PASS; timeline `00000001` -> `00000002`, WAL file `000000020000000000000003`; `00000002.history` written |
| native PG18.7 `--replica-flavor native` | PASS exit 0 | Same streaming/promotion/timeline-bump checks (TLI 1 -> 2), `production_supported=true` |
| pgrust gated default | PASS_WITH_GATED_PROMOTE exit 3 | Streaming/read-only PASS; no `pg_promote()` called; `timeline_bumped=false` |
| pgrust `--no-promote` | PASS exit 0 | Streaming/read-only PASS |
| Sustained/reconnect stress (6 phases) | PASS | ~17 MB payload/write loop across WAL segments + checkpoints, replica clean restart catch-up, primary clean stop/restart while streaming (walreceiver reconnects ~5 s), replica `SIGKILL` + standby crash-recovery catch-up, fenced promotion + timeline 2 + probe write/read, official `pg_checksums --check` `Bad checksums: 0` (955 files/6639 blocks), promoted standalone restart keeps timeline 2/checksum |
| TLS verify-full + SCRAM manual drill | PASS | Primary `hostnossl` rejected; client/streaming TLS `TLSv1.3`, passfile mode 0600; `pg_basebackup` + pgrust streaming/catch-up/read-only/promotion/timeline 1 -> 2/write/read PASS; primary walsender `pg_stat_ssl` `t|TLSv1.3` |
| Existing-primary mode + TLS/SCRAM passfile through drill | PASS exit 0 | `--primary-mode existing --primary-passfile ... --allow-primary-writes --slot ...` with `PGSSLMODE=verify-full`; pgrust replica also served TLS verify-full; schema/slot cleanup verified `0|0`; password absent from report/output |

pgrust replica log (baseline and enhanced run) shows the promotion sequence:
`received promote request`, walreceiver terminated by administrator command,
`selected new timeline ID: 2`, `archive recovery complete`,
`checkpoint starting: force`, `database system is ready to accept connections`,
clean shutdown checkpoint. The reconnect stress log shows replication
termination on primary stop followed by `started streaming WAL from primary`
after retry; the standby `SIGKILL` restart recovered standby state and caught
up. Test scripts used self-signed certs/SCRAM in disposable containers only;
credentials were never written to reports/logs/argv.

### Remaining gaps after W125

- **Promotion/failover stays gated/experimental**; pgrust is still not a
  production failover target. No HA fencing/split-brain prevention, quorum,
  leader election, automatic failover, or old-primary fencing was tested; only
  one timeline bump per run and no timeline divergence/rejoin or multi-standby
  cascade.
- **Synchronous replication / RPO/RTO:** `SyncRepWaitForLSN` remains unported;
  async streaming means RPO > 0. No measured RPO/RTO, power-loss fsync drill,
  or long-duration/high-load test; stress was bounded (single schema/table,
  one host, short runtime), not 24–72h soak or multi-database/tablespace/columnar.
- **TLS/SCRAM:** proven in manual scripts and an existing-mode experiment, not
  in the default drill workflow (default remains localhost trust and
  `primary_conninfo` without explicit SSL parameters; no cert rotation,
  mTLS, hostname-verification negatives, or credential-store integration).
- **Environment/CI:** one Linux aarch64 `fast-profile` default-features
  artifact only; no x86_64, release/dist/full-feature, macOS/Windows, or CI
  wiring for experimental promotion/stress/TLS. Logical advanced features and
  pgrust-as-publisher remain unverified from W25.

## Validation of harness scripts

No replication scripts were edited by W25, but all three were validated:

- `bash -n scripts/replication/preflight.sh` — OK
- `bash -n scripts/replication/logical_drill.sh` — OK
- `bash -n scripts/replication/physical_failover_drill.sh` — OK
- `shellcheck` 0.12.0 on all three — OK (exit 0, no findings)
- `--help` on all three — OK (exit 0)

Cleanup was verified after the runs: no drill `postgres` processes remained,
no `/tmp/pgrust-repl-sock.*` directories remained, and all W25 temp work
directories were removed.

## What is proven vs still NEEDS-VERIFICATION

### Proven on this build/host (single disposable run)

- The preflight matrix detects both flavors and correctly reports pgrust
  promotion as WARN/GATED.
- Logical replication from **native PG18.7 publisher -> pgrust 0.4-beta
  subscriber** works end-to-end for a plain table with a primary key:
  `CREATE PUBLICATION`/`CREATE SUBSCRIPTION`, slot creation, tablesync copy,
  INSERT/UPDATE/DELETE apply, row-level checksum match, sequence-state
  divergence for a `nextval()`-generated row, DDL non-replication, and
  manual target DDL followed by replicated tagged row.
- The documented snapshot fallback works from native PG18.7 `pg_dump
  --data-only` into pgrust via `psql`, including refresh and manual DDL +
  refresh.
- Physical streaming from **native PG18.7 primary -> pgrust 0.4-beta
  replica** works end-to-end for the disposable drill: official
  `pg_basebackup -X stream -c fast`, `pg_verifybackup`, `standby.signal` +
  `primary_conninfo` + physical slot, recovery/hot-standby startup, WAL
  streaming, LSN + row-checksum catch-up, primary `pg_stat_replication` lag
  observation (0B), slot active, and read-only write rejection.
- The pgrust promotion gate (exit 3 `PASS_WITH_GATED_PROMOTE`, no promotion)
  behaves as documented.

### Still NEEDS-VERIFICATION / not proven

- **Promotion/failover:** `pg_promote()` on pgrust, timeline bump/divergence
  handling, post-promotion writes, and any failover/RPO/RTO behavior. Not run
  in the W25 pass (`--experimental-pgrust-promote` skipped; no native PG18
  reference promotion run either in this W25 pass). W125 later ran these on a
  Linux disposable artifact (see W125 section above); production failover
  remains native PG18 -> native PG18, and HA fencing/split-brain/RPO/RTO are
  still unproven.
- **Long-running/restart behavior:** streaming reconnect/resume after
  primary/replica/network interruption, WAL retention and slot behavior under
  load, and multi-timeline/restart handling were not exercised in W25 (W125
  exercised bounded reconnect/crash stress on Linux; long-running/soak and
  multi-timeline remain open).
- **Monitoring view fields on pgrust:** the success paths did not query
  pgrust-side `pg_stat_wal_receiver`, `pg_stat_subscription`,
  `pg_stat_subscription_stats`, or `pg_stat_replication_slots`; only primary
  `pg_stat_replication`/`pg_replication_slots` and subscriber
  `pg_subscription`/`pg_subscription_rel` were observed. Treat pgrust view
  fields as unverified.
- **Logical scope:** only a plain heap table with a primary key. Not tested:
  large initial sync/multiple tables, parallel apply, streaming transactions
  under load, two-phase, row filters, column lists, schema publications,
  partitioned tables, generated columns, binary COPY, `pgrcolumnar` targets,
  origin forwarding, conflict handling, subscription disable/alter/drop, or
  publisher-side pgrust (still refused/not claimed).
- **Sequence behavior in snapshot fallback:** the drill never called
  `nextval()` in snapshot mode, so whether `pg_dump --data-only` emits and
  pgrust restores `setval` for a called sequence remains NEEDS-VERIFICATION.
- **TLS/SCRAM/passfile auth:** W25 drills used trust auth on `127.0.0.1` only;
  W125 characterized TLS verify-full + SCRAM passfile streaming/promotion and
  existing-primary mode manually (see W125 section), but the default drill
  path still uses trust auth and TLS/cert rotation/credential management are
  not integrated.
- **Existing-instance guarded mode:** only disposable clusters and localhost
  were exercised; existing guarded (`pgrust_drill_*`) paths, remote hosts,
  Linux, release/full-feature builds, and long-duration/soak runs are
  unverified.
- **DDL scope:** only a single `ALTER TABLE ... ADD COLUMN` non-replication
  check; no destructive DDL, type changes, or schema evolution sequence.

## Bugs and observations

- W25 and W125 observed no pgrust replication runtime bug, panic, or crash in
  the drills (including pgrust promotion, timeline bump, restart/reconnect,
  standby crash recovery, and TLS/SCRAM manual runs).
- No W25 harness bug blocked execution; the existing flags and cleanup traps
  worked as documented.
- W125 enhanced `physical_failover_drill.sh` to check `data_checksums=on`,
  record replica `pg_stat_wal_receiver`, and verify the post-promotion
  timeline bump in the report/steps; this closes the W25 report gaps without
  changing native behavior or the pgrust promotion gate. W125 also found that
  `--primary-mode existing` against a TLS/SCRAM primary requires the drill's
  replica psql connection to speak TLS/trust (or the replica to start with
  `ssl=on`), and verified that copying primary `postgresql.conf` SSL settings
  through basebackup makes pgrust serve TLS as well. Harness experiment only;
  the default drill remains localhost trust auth.
- Minor harness observation: `logical_drill.sh` computes a detailed
  `SEQ_NOTE` for the sequence caveat but `write_report_to` emits a generic
  `caveats.sequence.note`; the detailed observation is present in the
  `sequence_caveat` step detail and stderr. Consider using `SEQ_NOTE` in the
  JSON `caveats.sequence.note` in a follow-up.
- `logical_drill.sh` snapshot-fallback does not call the sequence, so its
  `sequence_caveat` observation is weak; consider adding a `nextval()` call
  before refresh to actually test `pg_dump` sequence `setval` handling.
- `physical_failover_drill.sh` queries replica-side `pg_stat_wal_receiver`
  only on timeout; consider recording it on success too for monitoring-view
  evidence.
- The dev build logs a RE2-not-linked warning (`regexp_engine=auto` spencer
  only); unrelated to replication but worth knowing when comparing builds.

## Recommended next steps

1. Keep pgrust promotion gated while HA safety is reviewed: add fencing /
   split-brain tests with the old primary still reachable, multi-timeline
   divergence/rejoin and cascading standby tests, and measure RPO/RTO under
   load/failure; production failover stays native PG18 until then.
2. Run sustained/high-load (multi-GB WAL, 24h+), multi-database/tablespace/
   columnar, release/x86_64 artifacts, and wire the promotion/stress/TLS
   experiments into an explicit non-production nightly/opt-in lane with
   archived JSON reports.
3. Decide whether to add explicit TLS/cert options to
   `physical_failover_drill.sh` (instead of relying on manual script/env) and
   test cert rotation/hostname-verification negatives and credential stores.
4. Keep the W25/W125 remaining gaps in runbooks honest; do not claim
   production failover, synchronous RPO=0, or CI coverage without recorded
   runs.

## Related documents

- `docs/runbooks/replication-failover.md`
- `docs/production/live-verification.md` (W22 live smoke harness; replication
  was out of scope there)
- `docs/production/GOALS.md` (G3)
