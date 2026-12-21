# Live pgrust replication drill results

Status: W25 deliverable (2026-12-22). First recorded live pgrust-target runs of
the replication harness in `scripts/replication/`. Results are from one
disposable-cluster run on one macOS arm64 host against one dev-profile pgrust
build. They are **not** a production certification and do not close the gated
promotion/failover or advanced logical-replication gaps.

**Production posture is unchanged:** native PostgreSQL 18 remains the source of
truth and the failover path. pgrust is the read-only analytical replica /
subscriber; pgrust promotion/failover is still gated and not production
supported.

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
  (`--experimental-pgrust-promote` skipped; no native PG18 reference promotion
  run either in this W25 pass). Production failover remains native PG18 ->
  native PG18.
- **Long-running/restart behavior:** streaming reconnect/resume after
  primary/replica/network interruption, WAL retention and slot behavior under
  load, and multi-timeline/restart handling were not exercised.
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
- **TLS/SCRAM/passfile auth:** drills used trust auth on `127.0.0.1` only.
  TLS and password/passfile replication paths were not exercised.
- **Existing-instance guarded mode:** only disposable clusters and localhost
  were exercised; existing guarded (`pgrust_drill_*`) paths, remote hosts,
  Linux, release/full-feature builds, and long-duration/soak runs are
  unverified.
- **DDL scope:** only a single `ALTER TABLE ... ADD COLUMN` non-replication
  check; no destructive DDL, type changes, or schema evolution sequence.

## Bugs and observations

- No pgrust replication runtime bug or crash was observed in these drills.
- No harness bug blocked execution; the existing flags and cleanup traps
  worked as documented.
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

1. Run the gated `--experimental-pgrust-promote` drill on disposable clusters
   as characterization only, and record the result separately from production
   evidence; keep production failover on native PG18.
2. Add a follow-up harness check (after approval) to query pgrust replica views
   (`pg_stat_wal_receiver`, `pg_stat_subscription`,
   `pg_stat_subscription_stats`) on success and record them in the JSON report.
3. Exercise larger/multi-table sync, restart/reconnect recovery, TLS/passfile
   auth, and release-profile builds on a Linux host; then wire the replication
   drills into the nightly/live harness workflow.
4. Fix the two minor drill report gaps above (sequence note, snapshot-mode
   `nextval()` coverage) in the W6 harness scope, with `bash -n`/ShellCheck
   regression checks.

## Related documents

- `docs/runbooks/replication-failover.md`
- `docs/production/live-verification.md` (W22 live smoke harness; replication
  was out of scope there)
- `docs/production/GOALS.md` (G3)
