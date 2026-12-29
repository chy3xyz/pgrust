# Live pgrust replication drill results

Status: W25 deliverable (2026-12-22), extended by W125 (2026-12-23), W127
(2026-12-23), W140 (2026-12-23), W142 (2026-12-23), W148 (2026-12-23), and
W150 (2026-12-23).
First recorded live pgrust-target runs of the replication harness
in `scripts/replication/` were on macOS; W125 adds fresh Linux aarch64 evidence
for the experimental pgrust promotion path (disposable native PG18.7 primary
+ pgrust standby, `pg_promote`, timeline bump, post-promote writes/reads,
data checksums), sustained/reconnect/crash stress, and manual TLS/SCRAM
experiments. W127 adds automated `--tls-scram` drill options and a gated
experimental HA split-brain/fencing characterization drill (unfenced old
primary still writable, timeline divergence, naive rejoin failure, rebuild
from the promoted pgrust node, cascading native standby, bounded RPO/RTO with
an injected replication gap). Results remain from disposable single-host runs
on local development artifacts. They are **not** a production certification
and do not close the gated promotion/failover or advanced logical-replication
gaps.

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
- **Synchronous replication / RPO/RTO:** at W125 time synchronous mode was not
  yet live-tested (async streaming means RPO > 0). W140 later live-validated
  synchronous replication (see W140 section); power-loss fsync drill and
  long-duration/high-load testing remain open; stress was bounded (single
  schema/table, one host, short runtime), not 24–72h soak or
  multi-database/tablespace/columnar.
- **TLS/SCRAM:** proven in manual scripts and an existing-mode experiment, not
  in the default drill workflow (default remains localhost trust and
  `primary_conninfo` without explicit SSL parameters; no cert rotation,
  mTLS, hostname-verification negatives, or credential-store integration).
- **Environment/CI:** one Linux aarch64 `fast-profile` default-features
  artifact only; no x86_64, release/dist/full-feature, macOS/Windows, or CI
  wiring for experimental promotion/stress/TLS. Logical advanced features and
  pgrust-as-publisher remain unverified from W25.

## W127 follow-up (2026-12-23): automated TLS/SCRAM and gated split-brain/fencing

**Scope and artifact.** W127 extended `scripts/replication/physical_failover_drill.sh`
with disposable TLS/SCRAM options and added `scripts/replication/ha_splitbrain_drill.sh`
plus offline tests `scripts/replication/test_replication_drills.sh`. No Rust
source was changed (no pgrust recovery/walsender/promotion bug was found). Live
runs used the current Linux aarch64 artifact from W125 under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/` (official PG18.7 tools
from `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`;
pgrust `postgres` SHA-256 `215aa6876cd55054cb4cc1b3a10ec263992f0996b1a900807dfe70202fc06f09`,
`initdb` `3466cc16...`, `psql` `6f227769...`; artifact base `5ddf424028`).
Worktree HEAD `e1139df7bc` differs from that artifact base only in unrelated
W123/W124 changes (`pg_checksums`, `pg_waldump`, `pagepool` idle-tail), with no
replication/promotion Rust changes. Container `w127-ha-lab` (`postgres:18`,
user `postgres`, unprivileged), Linux 7.2.12-orbstack aarch64, OpenSSL 3.5.10,
bash 5.2.37; repo mounted read-only. Evidence outside the repo:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w127-ha/` (`README.md`,
`evidence/*.json`, `logs/`, `run-logs/`).

**New options / scenarios.**

- `physical_failover_drill.sh --tls-scram`: disposable-primary-only TLS + SCRAM
  failover option. Generates a self-signed certificate (SAN `IP:127.0.0.1`) in
  the disposable run dir with `openssl`, requires `hostssl` +
  `scram-sha-256` with `hostnossl` TCP rejected, uses a generated mode-0600
  passfile and `sslmode=verify-full` for `psql`, `pg_basebackup`, and
  `primary_conninfo`, and verifies client/replica/walsender/post-promote TLS in
  the JSON report (`tls.*` fields, steps `tls_scram_auth`,
  `tls_replication_channel`, `tls_post_promote`). The password is never passed
  in argv or printed/reported; cert/key/passfile are removed with the run dir
  unless `--keep`. Default behavior/gates are unchanged (no TLS flag keeps the
  localhost trust path; pgrust promotion still exits 3 by default; native
  version-tag comparison remains unchanged).
- `ha_splitbrain_drill.sh` (gated, disposable-only; live requires
  `--experimental-split-brain`, otherwise exit 3 without creating run dirs):
  native PG18 old primary + pgrust standby, bounded insert load, simulated
  replication gap (temporary old-primary `pg_hba.conf` replication-reject rule
  + reload + walsender termination, then extra marker batch while the old
  primary stays running/writable), promote pgrust standby with
  `pg_promote(true, timeout)`, measure bounded RPO/RTO, record unfenced
  split-brain/divergence/timeline history, stop old primary and attempt naive
  standby rejoin, rebuild a fresh native standby via official `pg_basebackup`
  from the promoted pgrust node, and add a cascading native standby from the
  rebuilt standby. Supports `--check`/`--dry-run` and `--no-replication-gap`.
- `test_replication_drills.sh`: 13 offline stub-binary tests covering help,
  `--check` (trust/TLS/native/pgrust/gated), TLS existing-primary rejection,
  split-brain gates/port/schema/load-batch validation, and no temp dirs on the
  gated path. `bash -n`, ShellCheck 0.12.0, and the test script PASS.

**Exact live commands (inside `w127-ha-lab`, user `postgres`, from read-only `/repo`).**

```sh
# 1. Automated TLS/SCRAM + experimental pgrust promotion
scripts/replication/physical_failover_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /artifacts/bin --pgrust-share-dir /artifacts/bin/share \
  --replica-flavor pgrust --experimental-pgrust-promote --tls-scram \
  --primary-port 55462 --replica-port 55463 --timeout 90 \
  --work-dir /evidence/work --report /evidence/evidence/pgrust-tls-scram.json --keep

# 2. Gated pgrust default (no experimental flag) -> exit 3
scripts/replication/physical_failover_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /artifacts/bin --pgrust-share-dir /artifacts/bin/share \
  --replica-flavor pgrust --primary-port 55472 --replica-port 55473 \
  --timeout 90 --work-dir /evidence/work --report /evidence/evidence/pgrust-gated.json

# 3. Native PG18.7 reference promotion (trust path) -> exit 0
scripts/replication/physical_failover_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --replica-flavor native \
  --primary-port 55482 --replica-port 55483 --timeout 90 \
  --work-dir /evidence/work --report /evidence/evidence/native-reference.json

# 4. Gated split-brain/fencing scenario
scripts/replication/ha_splitbrain_drill.sh --experimental-split-brain \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /artifacts/bin --pgrust-share-dir /artifacts/bin/share \
  --old-primary-port 55452 --promoted-port 55453 --rebuilt-port 55454 --cascade-port 55455 \
  --timeout 90 --work-dir /evidence/work \
  --report /evidence/evidence/ha-splitbrain.json --keep
```

**Live results.**

| Run | Result | Evidence |
|---|---|---|
| pgrust `--tls-scram --experimental-pgrust-promote` | PASS exit 0 | `evidence/pgrust-tls-scram.json`; `hostnossl` rejected; client/replica/walsender/post-promote TLS `TLSv1.3`; `sslmode=verify-full` + `scram-sha-256` passfile; catch-up LSN `0/30003F8` checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28`; timeline `00000001` -> `00000002` WAL file `000000020000000000000003`; promoted write/read PASS; `data_checksums=on/on`; no secret in report/stdout/stderr |
| pgrust gated default | PASS_WITH_GATED_PROMOTE exit 3 | `evidence/pgrust-gated.json`; streaming/read-only PASS then gate without `pg_promote` |
| native PG18.7 reference | PASS exit 0 | `evidence/native-reference.json`; native promotion + timeline 1 -> 2 |
| host macOS smoke: native `--tls-scram` | PASS exit 0 | `host-smoke/native-tls.json`; official Homebrew PG18.7 + OpenSSL 4.1.1, `TLSv1.3`, bash 3.2 syntax compatibility exercised |
| HA split-brain/fencing (`--experimental-split-brain`) | PASS exit 0 (24 s) | `evidence/ha-splitbrain.json`, `run-logs/splitbrain-*` |

Split-brain/fencing report highlights (experimental characterization only):

- Old native PG18.7 primary remained **writable after pgrust promotion**
  (`old_primary_writable_after_promote=true`: accepted diverged row id=1001;
  `automatic_fencing=false`, `automatic_split_brain_resolution=false`).
- Timeline divergence: old primary stayed on `00000001`; promoted pgrust moved
  to `00000002` with `00000002.history` present; promoted accepted id=2001,
  old primary did not have it, promoted did not have old id=1001; checksums
  diverged (`old=4:99cd90...`, `promoted=4:3ae521...`).
- Bounded async RPO/RTO under load (batch 20 rows, replication gap injected
  via temporary `pg_hba` reject + walsender termination + 20 marker rows):
  old primary rows at watermark 140 vs promoted rows `<= watermark` 120 ->
  **20 rows lost**, LSN lag **3048 bytes** at promotion; RTO from promote
  request to accepted write **126 ms** (promote call returned 114 ms,
  `pg_is_in_recovery=false` 118 ms).
- Naive old-primary rejoin as standby pointed at the promoted node failed to
  catch up: standbys log `new timeline 2 forked off current database system
  timeline 1 before current recovery point 0/300CBB8`, `End of WAL reached on
  timeline 1 at 0/3009B70`, and retry `waiting for WAL to become available at
  0/3002000`; a rebuild/fresh basebackup is required (pgrust has no
  `pg_rewind`).
- Rebuild: official `pg_basebackup -X stream -c fast` + `pg_verifybackup` from
  the promoted pgrust node on timeline 2 succeeded; rebuilt native standby
  caught up (checksum `4:3ae521f3a9238a35f857b553cf95764a`). Native PG18
  initially aborted recovery with `max_worker_processes = 8 is a lower setting
  than on the primary server, where its value was 16`; the drill now reads the
  promoted node's `max_worker_processes` (pgrust default 16 vs native PG18
  default 8) and starts rebuilt/cascade native standbys with the matching
  value. This is a configuration/default compatibility requirement, not a
  pgrust recovery bug.
- Cascading standby: promoted pgrust -> rebuilt native standby -> second
  native standby (`pg_basebackup` from the rebuilt standby) both applied a new
  promoted write id=2002; checksums matched
  `5:2035dcb8ee2aec2c8d53ea5ef204df11`.
- Cleanup: disposable run dirs (including TLS cert/key/passfile) and socket
  dirs removed inside the container; evidence reports/logs copied out.

### Remaining gaps after W127

- **Not production failover/fencing.** Nothing implements fencing, quorum,
  STONITH, leader election, automatic failover, or split-brain prevention;
  W127 demonstrated that an unfenced old primary stays writable and diverges.
  pgrust promotion remains gated/experimental and native PG18 remains the
  production reference.
- **RPO/RTO scope.** The measured 20-row/3048-byte loss and ~126 ms RTO are
  single-run localhost Docker results under a small synthetic load and a
  simulated replication gap (`pg_hba` reject), not real network partition,
  host/process failure, power loss, high load, multi-region latency, or
  sustained soak; the W127 split-brain drill used async replication (RPO > 0)
  and did not exercise synchronous mode. W140 later live-validated
  synchronous commits (RPO=0 for acknowledged commits under an active sync
  configuration; see W140 section), which remains a disposable-cluster
  safety demonstration, not production HA evidence.
- **Timeline/rejoin/cascade scope.** One promo 1 -> 2 failover was exercised
  (old-primary timeline 1 divergence + rebuild from promoted node on timeline
  2 + two-level native cascade). Repeated promotions/multi-failover timeline
  chains, `pg_rewind` (not shipped by pgrust), pgrust cascading standby
  (replica feeding replica), and old-pgrust-primary -> native-promotion
  variants remain unverified.
- **TLS/SCRAM scope.** Automated `--tls-scram` covers disposable self-signed
  cert + `verify-full` + SCRAM passfile and cleans up; no CA/rotation/expiry
  drill, mTLS, CRL, hostname-mismatch negative, credential-store integration,
  or existing-primary TLS option (callers still supply `PGSSLMODE` etc.).
  Default (without `--tls-scram`) remains localhost trust.
- **Environment/CI.** Still one Linux aarch64 `fast-profile` artifact reused
  from W125 (no fresh W127 rebuild; no x86_64/release/full-feature/macOS/Windows
  evidence). W134 later wires the offline tests into `script-dry-runs` and the
  experimental promotion/TLS/split-brain drills into the separate opt-in
  `.github/workflows/experimental-live-drills.yml` (not a PR/production gate;
  hosted run pending); see W134 addendum below.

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
   production failover, production synchronous HA, or CI coverage without
   recorded runs (W140 recorded disposable synchronous replication evidence;
   see below).

## W134 addendum — experimental workflow wiring (2026-12-23)

W134 adds `.github/workflows/experimental-live-drills.yml` (weekly Sunday
04:37 UTC + `workflow_dispatch` inputs `self_pitr`/`replication`/`split_brain`
default `true`), explicitly experimental and not a production/PR gate. The
`build-artifact` job builds `--profile fast-profile` default features
(`main_main`, `initdb`, `psql`, `pg_controldata_cli`, `pg_checksums_cli`,
`pg_waldump_cli`) and uploads `pgrust-fast-profile-experimental` (binaries +
staged `share/`). The `replication` job runs in disposable `postgres:18` as
non-root `postgres` (`--network none`, tmpfs `/tmp`, read-only repo/artifact,
writable `/out`):

1. offline `scripts/replication/test_replication_drills.sh` (13 cases);
2. default gate `scripts/replication/physical_failover_drill.sh --pg-bin
   /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share
   --replica-flavor pgrust --timeout 90`, required to exit 3 with
   `PASS_WITH_GATED_PROMOTE` and a `GATED` promote step;
3. explicit experimental `physical_failover_drill.sh ... --replica-flavor
   pgrust --experimental-pgrust-promote --tls-scram --primary-port 55462
   --replica-port 55463 --timeout 90 --report /out/replication-tls-scram.json`,
   required to exit 0/PASS with `experimental_pgrust_promote=true`,
   `production_supported=false`, TLS/SCRAM verify-full, and timeline bump.

The `split-brain` job runs `ha_splitbrain_drill.sh --experimental-split-brain
--pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir
/art/share --old-primary-port 55452 --promoted-port 55453 --rebuilt-port 55454
--cascade-port 55455 --timeout 90`, requiring exit 0/PASS,
`experimental_split_brain=true`, `production_supported=false`, unfenced old
primary writable, no automatic fencing/resolution, divergence and timeline
history, and injected replication gap. `scripts/ci/experimental_report.py`
validates each JSON and appends an explicit `EXPERIMENTAL — not production
evidence` summary; unexpected SKIP/dry-run/status/flags fail closed. Artifacts:
`experimental-replication-report` and `experimental-split-brain-report` (30
days: JSON/MD reports, console/offline logs, copied diagnostic server/TLS
logs). The disposable worker run dirs are removed inside the container before
the mount is uploaded, so no generated TLS cert/key/passfile or data dir is
included. The offline `test_replication_drills.sh` self-test is also wired
into `scripts/ci/verify-all.sh --lane script-dry-runs` (nightly
`script-gates`).

Local validation (2026-12-23, W134): ran the workflow's `replication` and
`split-brain` job run steps locally on macOS arm64 Docker `postgres:18`
(digest `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`)
against the existing Linux arm64 `fast-profile` artifact
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/bin`; local artifact
has `postgres`/`initdb`/`psql`/`share`, so only its presence check for the
three extra CLIs was relaxed and the build/upload actions were not run).
Results: offline tests 13/13; default gate exit 3 `PASS_WITH_GATED_PROMOTE`
(2 s, `promote` GATED); experimental TLS/SCRAM promotion `PASS` (2 s,
`experimental_pgrust_promote=true`, TLSv1.3 client/replica/walsender/post-
promote, timeline 00000001 -> 00000002); split-brain `PASS` (24 s, old
primary writable/unfenced, divergence and timeline history, 20 rows / 3048 B
loss under injected gap, RTO ~105-118 ms, naive rejoin failed, rebuilt +
cascading standbys caught up). Uploaded-artifact directory check confirmed no
`work` dir or cert/key/passfile remained. Hosted GitHub Actions dispatch has
**not** run yet; no hosted run ID/artifact is claimed. After merge, dispatch
the workflow and record the run before treating the cadence as evidenced.
This remains experimental disposable-cluster characterization, **not**
production failover/fencing evidence; native PostgreSQL 18 remains the source
of truth.

## W140 follow-up (2026-12-23): synchronous replication live validation

**Scope.** Determine whether synchronous replication actually works in pgrust
and record the acknowledged-commit safety property (RPO=0 for commits that
return success while synchronous mode is healthy), plus config/release/cancel
and promotion behavior. Disposable single-host clusters only; this does **not**
certify production HA/failover.

**Fresh artifact/host.** Built in Docker `rust:1.96-bookworm` from worktree
HEAD base `b3fefa20a3` plus the W140 Rust edits below with
`cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12`
(`BUILD_RC=0`, `Finished fast-profile profile in 1m 28s`;
`logs/build.log`, `logs/build.rc`). Artifact under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w140-syncrep/bin/`:
`postgres` SHA-256 `6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql` `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`
(pgrust `0.4-beta`, PostgreSQL 18.6 compatible). Official PG18 tools:
`PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)` from the `postgres:18` image
(`5bf055c7e002`). Lab container `w140-syncrep-lab` (`postgres:18`, user
`postgres`, repo and artifact mounted read-only, `/out` writable), host macOS
arm64/Docker OrbStack Linux 7.2.12 aarch64. Findings were first reproduced on
the W125 artifact (`logs/sync_run2.log`, `logs/multi_run2.log`,
`logs/apply_check2b.log`, `logs/promote_sync5.log`, `logs/native_primary1.log`);
the fresh W140 artifact below is the evidence record.

**Rust changes in W140.** No wait-queue/release/config/promotion safety bug was
found. Edits: corrected stale "syncrep unported / async only" comments in
`crates/backend/access/transam/xact/src/engine.rs`,
`crates/backend/access/transam/twophase/src/core.rs`,
`crates/backend/postmaster/checkpointer/src/lib.rs`, and
`crates/backend/replication/walsender/src/streaming.rs`; fixed a thread-model
fidelity bug in `crates/backend/replication/syncrep/src/lib.rs` where the C
walsender-static `announce_next_takeover` stayed false across reused walsender
threads, so a new session becoming sync on a reused thread would miss the
"is now a synchronous standby" LOG; `SyncRepInitConfig` now re-arms it when a
slot moves from priority 0 to nonzero, with a unit test in `syncrep/src/tests.rs`
(`cargo test -p syncrep --lib`: 10 passed; `cargo clippy -p syncrep --lib`
clean; touched Rust files pass `rustfmt --check`).

**New drill and tests.** Added `scripts/replication/sync_replication_drill.sh`
(`--check` dry-run validation and live JSON report) covering config
syntax/range validation, `FIRST 1` priority takeover, `ANY 1`/`ANY 2` quorum,
`on`/`remote_write`/`remote_apply` with `pg_wal_replay_pause()`,
`SyncRep` wait/cancel warning, dead sync standby blocking, promotion
acked-commit RPO=0, timeline bump, empty `pg_stat_replication`, and clearing
copied `synchronous_standby_names` on the promoted node. Extended
`scripts/replication/test_replication_drills.sh` with 6 offline cases (19
total; all pass). `--check` log: `logs/final-sync-rep-check.log`.

**Exact live commands (inside `w140-syncrep-lab`, user `postgres`, from read-only `/repo`):**

```sh
# 0. Offline tests
scripts/replication/test_replication_drills.sh

# 1. Two-standby pgrust synchronous-replication drill (JSON report)
scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /artifacts --pgrust-share-dir /artifacts/share \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --work-dir /tmp/w140/finaltest --timeout 30 \
  --report /out/evidence/sync-replication-report.json

# 2. Native PG18.7 primary -> pgrust synchronous standby (ad-hoc evidence script)
bash /out/scripts/w140_native_primary.sh

# 3. Physical streaming no-promote regression check on the fresh artifact
scripts/replication/physical_failover_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /artifacts --pgrust-share-dir /artifacts/share \
  --replica-flavor pgrust --no-promote \
  --primary-port 55462 --replica-port 55463 --timeout 60 \
  --work-dir /tmp/w140/work --report /out/evidence/physical-no-promote-regression.json
```

**Results (fresh W140 artifact).**

| Run | Result | Key evidence |
|---|---|---|
| Offline tests | PASS 19/19 | `logs/final-test-replication-drills.log` |
| `sync_replication_drill.sh` | PASS exit 0, 7 steps, ~25 s | `evidence/sync-replication-report.json`, `logs/final-sync-rep.log` |
| Native PG18.7 primary -> pgrust sync standby | PASS exit 0 | `logs/final-native-primary.log` |
| Physical no-promote regression | PASS exit 0 | `evidence/physical-no-promote-regression.json`, `logs/final-physical-no-promote.log` |

Sync drill report highlights (all on the fresh W140 artifact):

- **Config validation:** `ALTER SYSTEM SET synchronous_standby_names = '2 ('`
  rejected with syntax error; `'0 (s1)'` rejected with "number of synchronous
  standbys (0) must be greater than zero"; prior empty setting preserved.
- **Priority `FIRST 1 (s1, s2)`:** `pg_stat_replication` showed `s1 streaming
  sync_priority=1 sync_state=sync`, `s2 priority=2 potential`. With s1 paused
  by `SIGSTOP`, a `synchronous_commit=on` insert stayed blocked (client alive,
  `pg_stat_activity` `wait_event_type=IPC`, `wait_event=SyncRep`). Killing s1
  (`SIGKILL`) made walsender drop it; s2 became `sync_priority=2 sync_state=sync`
  and released the commit (row 100 applied on s2); s1 restarted and re-streamed.
- **Quorum `ANY 1 (s1, s2)` / `ANY 2 (s1, s2)`:** both candidates reported
  `sync_priority=1 sync_state=quorum`. With s1 paused, `ANY 1` commit completed
  through s2 (row 200 applied on s2); `ANY 2` with s1 paused blocked
  (`wait_event SyncRep`) and completed after `SIGCONT` (row 201 on both).
- **Replay pause (`remote_apply` vs `on`):** with `synchronous_standby_names='s1'`
  (s1 sync/priority 1, s2 async/priority 0) and `pg_wal_replay_pause()` on s1,
  a `synchronous_commit=on` insert completed after flush
  (`flush_lsn=0/4007360`, `primary_lsn=0/4007360`) while row 300 was **not
  visible** on s1; `synchronous_commit=remote_apply` for row 301 stayed
  blocked (`wait_event SyncRep`) until `pg_wal_replay_resume()`, then row 301
  was visible on s1. `synchronous_commit=remote_write` row 302 acked.
  (`remote_flush` is not a valid PostgreSQL GUC value; `on` is remote flush.)
- **Cancel:** with s1 paused, a waiting commit was canceled via
  `pg_cancel_backend()`; client saw the C warning `canceling wait for
  synchronous replication due to user request` / detail "transaction has
  already committed locally, but might not have been replicated", committed
  locally (row 320 present on primary), and row 320 reached s1 after resume.
- **Dead sync standby / promotion RPO=0:** acked rows 400 (`on`), 401
  (`remote_apply`), 402 (`remote_write`), 403 (`remote_apply` marker) were
  present on s1 before failure. Switching sync to s2 and killing s2 made a
  `synchronous_commit=on` row 410 stay blocked (`wait_event SyncRep`) until
  canceled (no silent RPO>0 success); `synchronous_commit=local` row 411
  completed while s2 was dead. Primary was killed (`SIGKILL`), s1 promoted
  with `pg_promote(true, 60)` returning `t`, recovery false, timeline
  `00000001 -> 00000002`, all acked rows `[400,401,402,403]` present,
  `pg_stat_replication` empty. Because s1's copied config still had
  `synchronous_standby_names='s1'`, a new `synchronous_commit=on` row 420
  blocked (`wait_event SyncRep`); `ALTER SYSTEM SET
  synchronous_standby_names=''` + `pg_reload_conf()` woke it (row 420
  completed), and a subsequent `on` commit row 421 completed normally.
- **Native PG18.7 primary -> pgrust sync standby:** official native PG18.7
  primary + pgrust standby from `pg_basebackup`/`pg_verifybackup`;
  `ALTER SYSTEM SET synchronous_standby_names='s1'` + reload gave
  `pg_stat_replication` `s1 active/streaming sync_priority=1 sync_state=sync`.
  `on`/`remote_apply`/`remote_write` rows 1-3 applied. Pausing pgrust standby
  blocked native `on` commit (`wait_event SyncRep`); after resume it completed
  (row 10 applied). With pgrust replay paused, native `on` commit completed in
  17 ms while row 20 was not visible; native `remote_apply` row 21 blocked
  (`wait_event SyncRep`) until replay resume then row 21 visible. Killing
  pgrust standby left native `pg_stat_replication` empty and blocked the `on`
  commit; `pg_cancel_backend` emitted the C warning and committed row 30
  locally; `synchronous_commit=local` succeeded while dead.
- **Physical no-promote regression:** PASS (`pg_basebackup`/`pg_verifybackup`,
  both recovery/streaming, data checksums on/on, catch-up LSN `0/30002A8`,
  checksum `3:d8d21dd395e4bc0352270d7ab1ec5f28`, read-only rejection).

**Observations / semantics to document (not bugs).**

- `statement_timeout` does not interrupt a sync-rep commit wait: C/PostgreSQL
  disables statement timeout before `CommitTransactionCommand`
  (`finish_xact_command`), so pgrust matches C here. Operators must use
  `pg_cancel_backend`/terminate or alter/reset `synchronous_standby_names` +
  reload to release a blocked commit.
- A dead sync standby leaves commits waiting indefinitely (C/PostgreSQL
  behavior); there is no automatic failover/quorum manager. `synchronous_commit=local`
  and clearing `synchronous_standby_names` still commit locally.
- A promoted node that inherited `synchronous_standby_names` in its config
  file blocks new synchronous commits until the GUC is cleared; clearing via
  `ALTER SYSTEM` + reload wakes pending waiters. No automatic reset on
  promotion.
- `remote_flush` is not a GUC value; use `on` (or the internal mode via
  `remote_write`/`remote_apply` tests).

### Remaining gaps after W140

- **Disposable safety evidence, not production HA/failover.** No fencing,
  quorum manager, leader election, automatic failover, network partition,
  multi-host latency, or power-loss test; no evidence that pgrust itself
  should be a production primary or failover target. Native PG18 remains the
  source of truth.
- **Scale/environment.** Single-host localhost Docker, small synthetic rows,
  one Linux aarch64 `fast-profile` artifact; no high-load/long-duration soak,
  multi-database/tablespace/columnar workload, x86_64/release/full-feature, or
  CI workflow wiring for the new sync drill (offline tests are wired via
  `test_replication_drills.sh`).
- **Coverage.** No pgrust primary -> native PG18 sync standby run, no
  prepared-transaction (2PC) live sync wait test, no TLS+SCRAM synchronous
  drill (TLS streaming/promotion covered separately in W127), no repeated
  timeline/failover chain, no pgrust cascading sync standby, no hard
  power-loss/fsync fault injection. (W142 below later added TLS+SCRAM sync,
  2PC sync waits, a bounded high-load sync commit scenario, and experimental
  CI wiring; the other gaps remain open.)

## W142 follow-up (2026-12-23): sync-rep TLS/SCRAM, 2PC, bounded high-load, CI

**Scope.** Extend `scripts/replication/sync_replication_drill.sh` and wire it
into the experimental live-drill workflow. Script/docs/CI only: no Rust change
and no pgrust bug found (the W140 artifact at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w140-syncrep/bin/` was reused:
`postgres` SHA-256 `6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`,
base `b3fefa20a3` + W140; official PG18.7 tools from `postgres:18`
`5bf055c7e002`, Linux aarch64 Docker, disposable single host). Evidence is
under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w142-syncrep/`
(`evidence/sync-rep-trust.json`, `evidence/sync-rep-tls.json`,
`logs/final-sync-rep-trust.log`, `logs/final-sync-rep-tls.log`,
`logs/test-replication-drills.log`, `logs/script-lint.log`,
`logs/script-dry-runs.log`).

**Drill additions.**

- `--tls-scram` (requires `openssl`): disposable self-signed cert (SAN
  `IP:127.0.0.1`), `hostssl` + `scram-sha-256` with mode-0600 passfile,
  `hostnossl` TCP rejected, `sslmode=verify-full` for psql/basebackup/
  `primary_conninfo`, TLS verified via `pg_stat_ssl` on primary/replica1/
  replica2 clients, both walsenders, and post-promote client. Password is
  generated in the run dir, never printed or passed in argv; cert/key/passfile
  are removed with the run dir.
- `twophase_sync`: with `synchronous_standby_names='s1'` and s1 paused,
  `BEGIN; INSERT; PREPARE TRANSACTION` blocks on `SyncRep` (prepared state is
  local, row invisible), resumes and prepares; `COMMIT PREPARED` with s1
  paused blocks on `SyncRep`, resumes and row 350 is visible/applied on
  primary+s1. Dead sync standby s2 blocks `PREPARE TRANSACTION` on `SyncRep`
  until `pg_cancel_backend` emits the C warning; the local prepared state is
  rolled back after restoring s1, and s2 is restarted.
- `high_load_sync`: bounded `--load-workers` (default 4, max 8) x
  `--load-commits` (default 25, max 200, total <=1000) concurrent psql commit
  workers (`synchronous_commit=on`) against the sync standby; parses psql
  `	iming` per-commit latencies (min/avg/p95/max), records elapsed,
  throughput, acked commit count, and verifies every acked row is present on
  primary and replay-verified on s1 with matching checksum and `sync_state=sync`.
  Fails past bounded timeout (`2*--timeout`) or the 2000 ms average-latency
  disposable sanity bound (explicitly not a production SLA/perf gate).
- Report adds `production_supported=false`, `tls`, `two_phase`, and
  `high_load` fields; `--check` reports TLS mode, load plan, and new scenario
  names. Existing steps/gates are preserved.

**Live commands (inside disposable `postgres:18` container, `--network none`,
user `postgres`, repo and `/art` read-only, `/out` writable):**

```sh
bash scripts/replication/test_replication_drills.sh   # 23 passed, 0 failed
scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --work-dir /tmp/w142 --timeout 30 --report /out/sync-rep-trust.json
scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --tls-scram --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --work-dir /tmp/w142 --timeout 30 --report /out/sync-rep-tls.json
python3 scripts/ci/experimental_report.py sync-rep     /out/sync-rep-trust.json
python3 scripts/ci/experimental_report.py sync-rep-tls /out/sync-rep-tls.json
```

**Results (W142, fresh runs, `LEFTOVER=0` in `/tmp/w142` after cleanup).**

| Run | Result | Key evidence |
|---|---|---|
| Offline tests (postgres:18, `--network none`) | PASS 23/23 (was 19; +4 sync tests) | `logs/test-replication-drills.log` |
| Default trust sync drill | PASS exit 0, 10 steps | `evidence/sync-rep-trust.json`, `logs/final-sync-rep-trust.log` |
| `--tls-scram` sync drill | PASS exit 0, 11 steps | `evidence/sync-rep-tls.json`, `logs/final-sync-rep-tls.log` |
| `experimental_report.py sync-rep` / `sync-rep-tls` | PASS (fail-closed validators) | summary output in logs/evidence |
| `verify-all.sh --lane script-lint` / `script-dry-runs` | PASS (112 scripts bash -n, 35 shellcheck, 11 YAML/actionlint, 117 py_compile; offline suites) | `logs/script-lint.log`, `logs/script-dry-runs.log` |

Key measurements:

- **TLS/SCRAM (trust vs TLS):** non-SSL TCP rejected by `hostnossl`; TLSv1.3
  on primary/replica1/replica2 clients, both walsenders (`2` TLS walsenders),
  and post-promote client; `tls.enabled=true`,
  `mode=self-signed-disposable`, `auth=scram-sha-256`,
  `sslmode=verify-full`, `nonssl_rejected=true`.
- **2PC (both runs):** `prepare_waited=true` / `prepare_wait_event=SyncRep`,
  `commit_prepared_waited=true` / `commit_prepared_wait_event=SyncRep`,
  `dead_standby_waited=true`, `rows_applied=1` (row 350). During the paused
  PREPARE wait, `pg_prepared_xacts` already lists the gid while the row stays
  invisible (matches C `PrepareTransaction` MarkAsPrepared-then-SyncRepWait);
  the initial drill assertion expecting `count=0` was wrong and was replaced
  by a row-invisibility check.
- **Bounded high-load (4 workers x 25 = 100 commits):** trust run: 100/100
  acked, elapsed 64 ms, 1562.5 commits/s, commit latency ms min 0.066 / avg
  0.299 / p95 0.923 / max 2.160; TLS run: 100/100 acked, elapsed 60 ms,
  1666.7 commits/s, min 0.101 / avg 0.405 / p95 1.033 / max 1.708; both
  `sync_state=sync`, all acked rows present on primary+s1 with checksum
  `100:6df89a1cf3906d84f616a01da2be22bf` (single-host localhost disposable
  sanity numbers, not production throughput/latency).
- **Regression:** all W140 steps still PASS (config validation, FIRST
  takeover, ANY1/ANY2, remote_apply vs on, cancel warning, dead-standby
  block, promotion acked rows `[400,401,402,403]`, timeline 1->2, inherited
  sync-names block + clear).
- **Errors fixed during W142 validation (drill script only, no pgrust bug):**
  (1) `COMMIT PREPARED` combined with `SET synchronous_commit=on` in one psql
  `-c` string ran inside an implicit transaction block and errored; changed to
  a single `COMMIT PREPARED` statement (default `on` applies). (2) The
  promoted-node commit probes used direct psql without TLS env in `--tls-scram`
  mode; fixed to use the shared client env/passfile. (3) The W140 acked-row
  query `id >= 400` overlapped high-load ids 1001+; narrowed to 400..403.
- **CI wiring:** `.github/workflows/experimental-live-drills.yml` adds
  `workflow_dispatch` input `sync_rep` (default true) and a `sync-rep` job
  running offline tests, default trust sync drill, and experimental
  `--tls-scram` sync drill in `postgres:18` (`--network none`, tmpfs `/tmp`,
  non-root, logs copied, run dir including cert/key/passfile removed before
  upload); `scripts/ci/experimental_report.py` adds fail-closed `sync-rep` and
  `sync-rep-tls` validators. `actionlint`, YAML parse, script-lint, and
  script-dry-runs pass locally; hosted dispatch has **not** run yet.

**Remaining gaps after W142.** Still disposable single-host safety/semantics
evidence, **not production HA or performance evidence**: no fencing/quorum
manager/automatic failover, no long soak/network partitions/power-loss,
no multi-host latency, x86_64/release/full-feature artifacts remain open, no
pgrust primary -> native PG18 sync standby run, no pgrust cascading sync
standby, no repeated timeline/failover chain, cert rotation/mTLS/credential
stores unverified, and the new workflow job has not yet been dispatched hosted.
`sync_replication_drill.sh` remains experimental/not a production HA claim;
native PostgreSQL 18 remains the source of truth.

## W148 follow-up (2026-12-23): bounded soak, standby pause/restart faults, cross-flavor native standby

**Scope.** Extend synchronous-replication hardening with (a) a bounded
sustained soak (`--soak-seconds`, default 30 s, 0 disables or 5..120;
`--soak-workers`, default 4, 1..8) measuring per-commit latency
p50/p95/p99, throughput, worker errors/timeouts, and verifying every
acknowledged row on primary + sync standby, including standby pause
(`SIGSTOP`) and kill/restart fault injection during the soak; and (b) a
cross-flavor pgrust primary -> official PostgreSQL 18.7 synchronous standby
drill (`--replica-flavor native`, same full matrix). Script/workflow/docs only:
**no Rust change and no pgrust sync-rep/walsender/xact bug found.** This is
still disposable single-host experimental evidence, **not** production
HA/failover/fencing/quorum-manager or a production SLA/long-duration soak.

**Artifact/host.** Reused the W140 Linux aarch64 `fast-profile` artifact
copied to `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w148-syncrep/bin/`
(no Rust changes since W140; `postgres` SHA-256
`6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`, `initdb`
`3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql`
`6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`;
pgrust `0.4-beta`, PostgreSQL 18.6 compatible). Official PG18 tools/standby:
`PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)` from `postgres:18` image
`5bf055c7e002`. Lab containers ran `postgres:18` as user `postgres`,
`--network none`, tmpfs `/tmp`, repo/artifact read-only, `/out` writable;
host macOS arm64/Docker OrbStack Linux 7.2.12 aarch64. All run directories
(including generated TLS key/cert/passfile) were removed after copying logs;
`work/` is absent and evidence/logs are under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w148-syncrep/`.

**Drill additions (`scripts/replication/sync_replication_drill.sh`).**

- `soak_sync_faults`: continuous concurrent `synchronous_commit=on` workers
  (persistent psql sessions over FIFOs with `\timing`; client wall-clock
  per-commit latency) for the requested bounded duration. Aggregates min /
  avg / p50 / p95 / p99 / max ms and throughput, fails on any worker error,
  missing INSERT tag, or bounded timeout, and verifies the exact per-worker
  acknowledged id ranges on primary and replay-verified sync standby with
  matching count/checksum and `sync_state=sync`. During the soak it pauses the
  sync standby (~25%, `SIGSTOP` all processes) and kills/restarts it (~55%),
  requiring queued `SyncRep` waiters (`>=1`) while unavailable and complete
  release after resume/reconnect. It also runs a `statement_timeout='200ms'`
  commit probe while paused: it must remain blocked on `SyncRep` (C semantics:
  statement timeout is disabled before commit), then commit on resume and
  apply on the standby (row 450). Report adds `soak` fields
  (`acked_commits`, `commits_per_second`, `latency_ms_min/avg/p50/p95/p99/max`,
  `all_rows_present_primary/standby`, `sync_standby_state`, `worker_errors`,
  `standby_pause_injected`, `standby_restart_injected`,
  `queued_waiters_during_pause/restart`, `queued_released`,
  `statement_timeout_ignored`) plus `replica_flavor`/`replica_version`.
- `--replica-flavor native`: standbys are official PG18 `postgres` binaries
  from `--pg-bin` instead of pgrust; `--check` validates the native binary and
  prints `replica_flavor`, soak plan, and scenario names. Native recovery
  settings are passed (`max_worker_processes=32`, `max_wal_senders=10`,
  `max_replication_slots=10`, `max_prepared_transactions=10`) because the
  pgrust primary's pg_control records `max_worker_processes=16` (native
  default 8 refuses startup). Process-tree helpers now include descendants so
  native child processes (which rewrite argv, e.g. `postgres: walreceiver`,
  without the data-dir path) are actually paused/killed with the postmaster.
- Offline tests extended to 30 cases (was 23; +7 for native flavor, soak
  bounds/disable/plan, help/check). `.github/workflows/experimental-live-drills.yml`
  sync-rep job adds a cross-flavor native standby run and a fail-closed soak /
  cross-flavor evidence validation step; hosted dispatch remains blocked/not
  run (GitHub Actions disabled). No Rust files changed; no Rust test/clippy
  rerun was required (artifact unchanged).
- Script-only fixes found during live validation: (1) native standby startup
  recovery GUCs (above); (2) `pids_of` recursion for native child processes
  (argv-only matching only SIGSTOPped the postmaster, so the walreceiver kept
  acking and the paused-standby commit did not block); (3) soak marker escaping
  (double-quoted `printf` turned `\echo` into ESC + `cho`, causing psql syntax
  errors); (4) added the statement_timeout-during-SyncRep-wait assertion.

**Live commands (inside disposable `postgres:18` containers, `--network none`, user `postgres`, repo/artifact read-only, `/out` writable):**

```sh
# Offline tests in postgres:18 (no server)
bash scripts/replication/test_replication_drills.sh

# Default trust path, default 30s soak x 4 workers
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --work-dir /out/work --timeout 30 --keep --report /out/evidence/sync-rep-trust.json

# TLS/SCRAM + 2PC + soak combined
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --tls-scram --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --work-dir /out/work --timeout 30 --keep --report /out/evidence/sync-rep-tls.json

# Cross-flavor: pgrust primary -> official PG18.7 synchronous standbys
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --replica-flavor native --primary-port 55492 --replica1-port 55493 --replica2-port 55494 \
  --work-dir /out/work --timeout 30 --keep --report /out/evidence/sync-rep-native.json
```

**Results (W148, fresh runs on the reused artifact).**

| Run | Result | Key evidence |
|---|---|---|
| Offline tests in `postgres:18 --network none` | PASS 30/30 (was 23) | `logs/test-replication-drills.log` |
| Default trust sync drill (soak 30s x 4) | PASS exit 0, 11 steps | `evidence/sync-rep-trust.json`, `logs/final-sync-rep-trust.log` |
| `--tls-scram` sync drill (soak 30s x 4, 2PC combined) | PASS exit 0, 12 steps | `evidence/sync-rep-tls.json`, `logs/final-sync-rep-tls.log` |
| `--replica-flavor native` (pgrust primary -> PG18.7 standby, soak 30s x 4) | PASS exit 0, 11 steps | `evidence/sync-rep-native.json`, `logs/final-sync-rep-native.log` |
| `experimental_report.py sync-rep` / `sync-rep-tls` validators | PASS (native report validated as sync-rep) | `logs/experimental-report.log` |

Bounded soak measurements (client-observed persistent-psql commit latency;
single-host localhost, max includes the injected ~1.5 s pause/restart window,
**not** a production SLA/benchmark):

| Run | Acked commits | Elapsed | Throughput | Latency ms min / avg / p50 / p95 / p99 / max | Checksum (primary=sync standby) |
|---|---|---|---|---|---|
| Trust (4 workers) | 21,976 | 29,195 ms | 752.7/s | 1.561 / 3.829 / 3.189 / 4.931 / 6.560 / 1536.407 | `21976:13d04245c26242cdd10bfe20f07311d1` |
| TLS/SCRAM (4 workers) | 23,727 | 29,521 ms | 803.7/s | 1.534 / 3.597 / 2.971 / 4.757 / 6.245 / 1560.926 | `23727:49d22484471db0e63dd93aa7ec3a3434` |
| Native PG18.7 standbys (4 workers) | 18,711 | 29,811 ms | 627.7/s | 1.642 / 4.654 / 3.767 / 7.185 / 9.567 / 1524.626 | `18711:228eb0060d67bc7c2cb3050e140ef76b` |

All three runs: `worker_errors=0`, all acknowledged soak rows present on
primary and sync standby, final `sync_standby_state=sync`; pause injection
observed queued `SyncRep` waiters `5` and kill/restart injection observed `4`,
both released; `statement_timeout=200ms` probe stayed blocked on `SyncRep`
while paused, then committed and applied row 450 on resume;
`queued_released=true` and `statement_timeout_ignored=true`. All prior
scenarios still PASS in all runs (config validation, FIRST takeover, ANY1/ANY2,
replay pause, cancel warning, 2PC waits/dead-standby boundary, 100-commit
high-load: trust 59 ms / 1694.9/s p95 2.275 ms; TLS 63 ms / 1587.3/s p95
2.216 ms; native 60 ms / 1666.7/s p95 2.428 ms, all 100 acked and checksum
`100:6df89a1cf3906d84f616a01da2be22bf`; dead-standby block, promotion acked rows
`[400,401,402,403]`, timeline `00000001->00000002`, empty
`pg_stat_replication`, inherited sync-names block + clear). TLS run kept
TLSv1.3 on primary/replica1/replica2 clients, both walsenders and
post-promote, non-SSL rejected. Native run reports
`replica_version=postgres (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)` and
proves pgrust primary walsender + native PG18.7 standby streaming, sync
wait/release, replay pause, 2PC sync waits, soak faults, and promotion all
work cross-flavor. Cleanup verified: `/out/work` removed, no cert/key/passfile
in evidence/logs.

**Remaining gaps after W148.** Still disposable single-host experimental
safety/semantics evidence, **not** production HA/failover or performance
evidence: no fencing/quorum manager/leader election/automatic failover; no
long-duration (hours/24-72h) soak, real network partition/netem latency,
multi-host latency, or power-loss/fsync fault injection (bounded 30s soak with
SIGSTOP/SIGKILL restart is not a substitute); x86_64/release/full-feature
artifacts remain unverified; pgrust cascading synchronous standby and repeated
timeline/failover chains remain unverified; cert rotation/mTLS/credential
stores unverified; hosted `experimental-live-drills` `sync-rep` dispatch has
still not run (GitHub Actions disabled; no hosted run ID claimed).
`sync_replication_drill.sh` remains experimental/not a production HA claim;
native PostgreSQL 18 remains the source of truth.


## W150 follow-up (2026-12-23): cascading sync standby, repeated promotion chain, 120 s soak

**Scope.** Extend disposable synchronous-replication hardening with (a) a
pgrust **cascading standby** scenario (`--cascade`): primary -> direct sync
standby s1 -> cascading standby s3 served by s1's cascading walsender; (b) a
**repeated promotion/timeline chain** (`--promotion-chain`): rebuild s3 from
the promoted timeline-2 s1 with official `pg_basebackup`, attach it as the new
sync standby, write acked rows, promote s3 to timeline 3, verify acked rows /
full-table checksum / copied sync-config reset and TLS across the chain; and
(c) a 120 s bounded soak run (expanded 5..120 option already in W148).
Script/workflow/docs only: **no Rust change and no pgrust sync-rep/walsender/
xact bug found.** Still disposable single-host experimental safety/semantics
evidence, **not** production HA/failover/fencing/quorum-manager or a
long-duration/production-SLA soak.

**Artifact/host.** Reused the same W140 Linux aarch64 `fast-profile` artifact
copied to `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w150-syncrep/bin/`
(`postgres` SHA-256
`6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`, `initdb`
`3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql`
`6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`; pgrust
`0.4-beta`, PostgreSQL 18.6 compatible). Official PG18 tools: `PostgreSQL
18.7 (Debian 18.7-1.pgdg13+5)` from `postgres:18` image `5bf055c7e002`.
Containers ran `postgres:18` as user `postgres`, `--network none`, tmpfs
`/tmp`, repo/artifact read-only, `/out` writable; host macOS arm64/Docker
OrbStack Linux 7.2.12 aarch64. All run dirs (including generated TLS
cert/key/passfile) were removed after copying logs; `/out/work` is empty and
evidence/logs are under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w150-syncrep/`.

**Drill additions (`scripts/replication/sync_replication_drill.sh`).**

- `--cascade` (+ `--cascade-port`, default 55455): basebackup a third node s3
  and point it at s1 (not primary); assert s1 sees s3 streaming and primary
  does not. Configuring s1 `synchronous_standby_names='s3'` still yields s3
  `sync_priority=0`/`sync_state=async` in `pg_stat_replication` (C
  `SyncRepGetStandbyPriority` `am_cascading_walsender` gate: synchronous
  cascade is disallowed). Wraps acked `on`/`remote_write`/`remote_apply` rows
  (600..604) through both s1 and s3 with matching checksum. Pauses s1 replay:
  primary `remote_apply` blocks on `SyncRep` while cascading s3 receives and
  applies received-not-replayed row 603 via `GetStandbyFlushRecPtr` and s1
  does not see it; resume releases/commits. Kills s3 and verifies a primary
  sync `on` commit (604) still succeeds via s1; restarts s3 and verifies
  catch-up. Keeps s3 running through the first promotion and asserts it
  follows promoted s1 to timeline 2 and applies post-promotion row 421.
- `--promotion-chain`: captures promoted s1 timeline 2, kills/recreates s3
  via official `pg_basebackup` + `pg_verifybackup` from promoted s1, starts it
  with copied `synchronous_standby_names='s3'` config, sets s1 sync names
  `s3`, waits for `sync_state=sync`, writes acked rows 700..703 and compares
  full-table checksum on s1+s3. Kills s1, promotes s3 to timeline 3, verifies
  timeline 2->3, acked rows and checksum preserved, `pg_stat_replication`
  empty, copied sync names still set block row 704 on `SyncRep` until cleared,
  then rows 704/705 commit. Under `--tls-scram`, also verifies TLSv1.3 on the
  cascade client/cascading walsender, chain walsender and timeline-3 client.
- Report adds `ports.cascade`, `cascade` fields (rows/checksum/priority/state/
  pause wait/receive-while-paused/dead-cascade commit/catch-up/followed
  promotion/timeline/TLS) and `promotion_chain` fields (rebuilt-from-promoted,
  timelines, acked rows/checksum, sync state, copied-sync block/clear,
  post-promote rows/TLS). `--check` prints cascade/promotion plan and optional
  scenarios; offline tests extended 30 -> 34; `.github/workflows/experimental-live-drills.yml`
  sync-rep trust/TLS/native runs pass `--cascade --promotion-chain`, and the
  validation step + `scripts/ci/experimental_report.py` fail closed on the new
  fields; workflow actionlint/YAML local PASS, hosted dispatch still pending.

**Live commands (inside disposable `postgres:18` containers, `--network none`, user `postgres`, repo/artifact read-only, `/out` writable):**

```sh
bash scripts/replication/test_replication_drills.sh

# Trust + cascade + repeated chain + 120 s bounded soak
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --cascade --promotion-chain --soak-seconds 120 --soak-workers 4 \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 --cascade-port 55455 \
  --work-dir /out/work --timeout 90 --report /out/evidence/sync-rep-cascade-trust-120s.json

# TLS/SCRAM + cascade + repeated chain + 60 s bounded soak
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --tls-scram --cascade --promotion-chain --soak-seconds 60 --soak-workers 4 \
  --primary-port 55472 --replica1-port 55473 --replica2-port 55474 --cascade-port 55475 \
  --work-dir /out/work --timeout 90 --report /out/evidence/sync-rep-cascade-tls-60s.json

# Cross-flavor native standbys + cascade + repeated chain + 30 s bounded soak
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --replica-flavor native --cascade --promotion-chain --soak-seconds 30 --soak-workers 4 \
  --primary-port 55492 --replica1-port 55493 --replica2-port 55494 --cascade-port 55495 \
  --work-dir /out/work --timeout 90 --report /out/evidence/sync-rep-cascade-native-30s.json
```

**Results (W150).**

| Run | Result | Key evidence |
|---|---|---|
| Offline tests in `postgres:18 --network none` | PASS 34/34 (was 30) | `logs/offline-tests.log` |
| Trust cascade+chain, soak 120 s x 4 | PASS exit 0, 14 steps | `evidence/sync-rep-cascade-trust-120s.json`, `logs/final-cascade-trust-120s.log` |
| TLS/SCRAM cascade+chain, soak 60 s x 4 | PASS exit 0, 15 steps | `evidence/sync-rep-cascade-tls-60s.json`, `logs/final-cascade-tls-60s.log` |
| Native PG18.7 standbys cascade+chain, soak 30 s x 4 | PASS exit 0, 14 steps | `evidence/sync-rep-cascade-native-30s.json`, `logs/final-cascade-native-30s.log` |
| `experimental_report.py sync-rep` / `sync-rep-tls` / `sync-rep` native | PASS (fail-closed cascade/chain validation) | `logs/experimental-report.log` |

Bounded soak measurements (client-observed persistent-psql commit latency;
single-host localhost, max includes injected pause/restart window, **not** a
production SLA):

| Run | Acked commits | Elapsed | Throughput | Latency ms min / avg / p50 / p95 / p99 / max | Soak checksum |
|---|---|---|---|---|---|
| Trust 120 s | 87,435 | 119,880 ms | 729.4/s | 1.458 / 3.866 / 3.389 / 6.397 / 9.413 / 1522.936 | `87435:0fdcb0fe55749f454e963b486061127f` |
| TLS/SCRAM 60 s | 45,992 | 59,584 ms | 771.9/s | 1.595 / 3.689 / 3.117 / 5.974 / 8.908 / 1563.443 | `45992:86c8062dad8afdbdf35bccb9785e847c` |
| Native PG18.7 standbys 30 s | 23,210 | 29,713 ms | 781.1/s | 1.514 / 3.698 / 3.018 / 5.064 / 7.055 / 1544.036 | `23210:20608407daeeacf11f99327966b5fa32` |

All runs: `worker_errors=0`, all acked rows present primary+sync standby,
`sync_standby_state=sync`, pause/restart queued `SyncRep` waiters 5/4 released,
`statement_timeout` probe ignored during wait and applied row 450 on resume.
Cascade in all runs: rows `600,601,602,603,604` checksum
`5:51020af811a876a017378d48e5a69a6f`, s3 `sync_priority=0`/`sync_state=async`
even with s1 sync names `s3`, remote_apply wait `SyncRep` while s1 replay
paused and s3 received row 603, dead s3 did not block primary row 604, s3
caught up, followed promoted s1 to timeline 2. Promotion chain in all runs:
rebuilt s3 from promoted s1 via pg_basebackup+verify, s3 `sync_state=sync`,
acked rows `700,701,702,703`, timeline 2->3, acked rows/checksum preserved,
empty `pg_stat_replication`, copied sync names blocked row 704 on `SyncRep`
until cleared then rows 704/705 committed; full-table checksums: trust
`87562:0b00f064d42f86686f1019a5811aa52f`, TLS
`46119:30d604d1ff43265abda8f64ea5f12453`, native
`23337:f2699ecf420f8385d4927db091319a84`. TLS run verified TLSv1.3 on
primary/replica1/replica2 clients, both initial walsenders, cascade
client/cascading walsender, chain walsender and timeline-3 client; non-SSL
rejected. Secret scan found no cert/key/passfile/password markers in evidence or
logs (the TLS log only contains the non-secret disposable role name in its
setup line). Cleanup verified `/out/work` empty.

**Remaining gaps after W150.** Still disposable single-host experimental
safety/semantics evidence, **not** production HA/failover or performance:
no fencing/quorum manager/leader election/automatic failover; no
long-duration (hours/24-72h) soak, real network partition/netem latency,
multi-host latency, or power-loss/fsync fault injection; x86_64/release/
full-feature artifacts remain unverified; cascading standby is async-only by
C design (no cascaded synchronous durability); repeated chain covers two
promotions (timeline 1->2->3) not arbitrary long chains; cert rotation/mTLS/
credential stores unverified; hosted `experimental-live-drills` `sync-rep`
dispatch still not run (GitHub Actions disabled; no hosted run ID claimed).
`sync_replication_drill.sh` remains experimental/not a production HA claim;
native PostgreSQL 18 remains the source of truth.

## W156 — deterministic TCP partition proxy + TLS cert/credential rotation (Linux aarch64)

Date: 2026-12-23 UTC. Scope: extend the disposable synchronous-replication drill
with (a) `--partition-proxy` (route sync standby s1 through a privilege-free
disposable TCP proxy, `scripts/replication/tcp_partition_proxy.pl`, for
freeze/drop/reconnect and bounded per-direction delay) and (b)
`--cert-rotation` (requires `--tls-scram`; rotate disposable CA/server
cert+key/client trust bundle via reload and rotate SCRAM password/passfile).
**Disposable single-host experimental safety/semantics evidence, NOT production
HA/fencing/quorum-manager/SLA/multi-host-network or external PKI/HSM/
credential-store evidence.** No pgrust Rust sync-rep/walsender/TLS bug was
found (pgrust reloads TLS cert/key/CA on `pg_reload_conf`/SIGHUP, preserves
existing established TLS sessions, and walsenders reconnect with the new
cert/trust bundle).

### Artifact / host

- Reused W140/W150 Linux aarch64 `fast-profile` artifact copied to
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w156-syncrep/bin/`; `postgres`
  SHA-256 `6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`.
- Official PG18 tools/standby `PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)` from
  `postgres:18`; containers run as user `postgres`, `--network none`, tmpfs
  `/tmp`, repo/artifact read-only, `/out` writable; all run dirs/containers
  removed, `work/` empty, evidence/logs under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w156-syncrep/`.
- Proxy: Perl 5 core modules (`IO::Socket::INET`, `IO::Select`, `Time::HiRes`)
  because the official `postgres:18` drill image has perl but no `python3`;
  no kernel `tc netem`/iptables privileges, no payload logging, TLS stays
  end-to-end. Freeze = SIGSTOP/SIGCONT; drop = SIGUSR1 closes active
  connections + rejects new connects while listener stays bound; resume =
  SIGUSR2.

### Commands (inside disposable `postgres:18` container, `--network none`)

```sh
bash scripts/replication/test_replication_drills.sh

# Trust + partition proxy (20 ms/direction) + cascade/chain + 10 s soak
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --partition-proxy --proxy-delay-ms 20 --proxy-commits 20 \
  --cascade --promotion-chain --cascade-port 55455 \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --soak-seconds 10 --soak-workers 2 --work-dir /out --timeout 90 \
  --keep --report /out/sync-rep-trust-proxy-cascade-chain-10s.json

# TLS/SCRAM + cert/credential rotation + partition proxy (50 ms/direction)
# + cascade/chain + 10 s soak
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --tls-scram --cert-rotation \
  --partition-proxy --proxy-delay-ms 50 --proxy-commits 20 --proxy-port 55476 \
  --cascade --promotion-chain --cascade-port 55475 \
  --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --soak-seconds 10 --soak-workers 2 --work-dir /out --timeout 90 \
  --keep --report /out/sync-rep-tls-rotation-proxy-cascade-chain-10s.json

python3 scripts/ci/experimental_report.py sync-rep /out/evidence/...trust....json
python3 scripts/ci/experimental_report.py sync-rep-tls /out/evidence/...tls....json
```

### Results

| Run | Result | Evidence |
|---|---|---|
| Offline tests in `postgres:18 --network none` | PASS 60/60 (was 49; +options/validation/proxy forwarding) | `logs/offline-tests.log` |
| Trust + partition proxy + cascade/chain + 10 s soak | PASS exit 0, 15 steps | `evidence/sync-rep-trust-proxy-cascade-chain-10s.json`, `logs/final-trust-proxy-cascade-chain-10s.log`, `logs/trust-proxy.log` |
| TLS/SCRAM + cert rotation + partition proxy + cascade/chain + 10 s soak | PASS exit 0, 17 steps | `evidence/sync-rep-tls-rotation-proxy-cascade-chain-10s.json`, `logs/final-tls-rotation-proxy-cascade-chain-10s.log`, `logs/tls-proxy.log` |
| `experimental_report.py sync-rep` / `sync-rep-tls` | PASS, fail-closed on new `partition_proxy`/`cert_rotation` fields | `logs/experimental-report.log` |
| `script-lint` / `script-dry-runs` / `doc-paths` / `security-ratchet` / `git diff --check` | PASS | `logs/script-lint.log`, `logs/script-dry-runs.log`, `logs/doc-paths.log`, `logs/security-ratchet.log` |

Partition proxy results (both runs):

- Sync standby s1 streamed and stayed `sync_state=sync` through the proxy;
  observed accepted connections 4 (trust) / 7 (TLS).
- SIGSTOP freeze: synchronous_commit=on blocked on `SyncRep`; after SIGCONT
  the commit completed (`INSERT 0 1`) and row 500 was present/replayed on s1.
- SIGUSR1 partition drop closed the active walsender connection/rejected new
  connects: walsender left `pg_stat_replication`, synchronous_commit=on blocked
  on `SyncRep` (no silent ack), a local `synchronous_commit=local` commit row
  511 succeeded on the old primary while s1 stayed in recovery (unfenced old
  primary writable; `automatic_failover=false`, `automatic_fencing=false`; no
  production fencing/auto-failover claim; see W127 split-brain characterization).
- SIGUSR2 resume: s1 reconnected through the proxy, caught up, released/acked
  row 510 (blocked during partition), replicated local row 511, and resumed
  sync row 512; acked rows `500,510,511,512` checksum
  `4:269fb4092f6d6c114573d317eac20ecf` matched primary+s1.
- Bounded delay latency (client-observed `synchronous_commit=on`, 20 commits,
  **not** a production SLA):
  - Trust, 20 ms/direction: min/avg/p50/p95/p99/max =
    `42.981/49.943/45.687/87.640/88.294/88.294` ms.
  - TLS/SCRAM (verify-full through proxy + TLS walsender), 50 ms/direction:
    min/avg/p50/p95/p99/max =
    `103.089/115.970/108.339/150.468/152.191/152.191` ms.
  - Latency row checksum `20:8cb28bba060ff15250837ee71c483d1d` matched on s1.
- 10 s soak with proxy active: trust 237 acked / 0 worker errors; TLS 91 acked
  / 0 worker errors; pause/restart queued SyncRep waiters 3/2 released; all
  acked rows primary+s1; `sync_state=sync`; cascade/chain still PASS.

TLS cert/credential rotation results (TLS run):

- Disposable CA + server leaf rotated on disk (serial `1001 -> 2002`, SHA-256
  fingerprint changed, `not_after` changed Dec 24 -> Dec 25 2026), overlap CA
  bundle installed then narrowed to new CA; primary+s1+s2 reloaded via
  `pg_reload_conf`/SIGHUP; `openssl s_client -starttls postgres` verified new
  serial/fingerprint/not_after on primary (and s1/s2 reload).
- New connections reject old-only CA; an established persistent TLS client
  session survived reload (same backend pid, committed sync row 480).
- Existing walsenders were terminated; s1+s2 reconnected with TLSv1.3 using the
  rotated cert/trust bundle and new SCRAM passfile; sync rows 481/482 applied;
  acked rows `480,481,482` present.
- SCRAM password rotated on primary and replicated to s1/s2; mode-0600 passfile
  rewritten with proxy-port entry; old password rejected, new password accepted
  on primary+s1+s2; walsenders reconnected again; no disposable password/cert
  secret found in server logs/steps (credential DDL suppresses
  `log_min_error_statement` for statement logging in debug1 logs).
- TLS/SCRAM + proxy passfile fix: standby connections through the proxy now use
  a passfile entry for `--proxy-port`; `--cert-rotation` requires `--tls-scram`.
- Soak drain monitor fixed to avoid busy-waiting for zero SyncRep waiters under
  continuous proxy-delayed workers (probe completion/replay + acked-line
  progress are the release signals).

**Remaining gaps after W156.** Still disposable single-host experimental
safety/semantics evidence, **not** production HA/failover/SLA: no
fencing/quorum manager/leader election/automatic failover; no hours/24-72h
soak; no real multi-host network/netem/cross-host latency (the proxy is a
localhost deterministic TCP fault injector, not production network
emulation); no power-loss/fsync fault injection; no external PKI/HSM/mTLS
client-certificate auth or production credential-store integration (rotation
here is self-signed disposable CA/leaf + passfile); x86_64/release/full-feature
artifacts and hosted `experimental-live-drills` `sync-rep` dispatch remain
unverified; pgrust promotion remains gated/experimental. Native PostgreSQL 18
remains the source of truth.

## W159 — partition-triggered failover, split-brain characterization, rejoin/rebuild chain under sync replication (Linux aarch64)

Date: 2026-12-23 UTC. Scope: disposable single-host experimental drill of
**partition-triggered failover + split-brain + rejoin/rebuild + second
promotion** under synchronous replication. No pgrust Rust change/bug was found;
no Rust files changed. This is **NOT** production HA/fencing/quorum/automatic
failover evidence; the old primary remains unfenced (or manually SIGSTOPped
with `--failover-fence-policy stop`, which is still a manual drill policy, not
fencing). Native PostgreSQL 18 remains the source of truth.

### Script / test / workflow changes

- `scripts/replication/sync_replication_drill.sh` adds `--partition-failover`
  (requires `--partition-proxy`) and `--failover-fence-policy
  unfenced|stop` (default `unfenced`). After the existing steps it starts a
  fresh disposable primary+s1 pair (same ports; TLS/passfile reused when
  `--tls-scram`/`--cert-rotation` active): s1 streams via the proxy and is
  sync; acked `synchronous_commit=on` row 800 and `remote_apply` row 801 are
  verified on both with checksum `2:d68a7d8eb9e27ddb653cfd441aeeb554`.
  `SIGUSR1` drops the proxy; a sync commit row 802 blocks on `SyncRep` (no
  silent ack), is canceled with the C warning (characterized correctly: C
  cancel completes the already-flushed commit locally without sync ack, row
  802 is local-only), and old primary accepts explicit local-only row 810
  (and row 811 after promotion when unfenced). s1 is promoted with
  `pg_promote(true, timeout)` while old primary stays TL1/running (unfenced)
  or was manually SIGSTOPped first (`stop`); promoted s1 is TL2 with acked
  rows/checksum preserved, local-only rows `802,810[,811]` absent, copied
  `synchronous_standby_names='s1'` blocks a commit (row 803 canceled -> local
  commit per C) until cleared via `ALTER SYSTEM`/reload. Old primary is
  stopped, its diverged data dir wiped, and rebuilt as a standby from
  promoted s1 via official `pg_basebackup` + `pg_verifybackup`; it rejoins
  async (old primary timeout/timeline check), catches up to promoted full
  checksum `4:801082725adfdc67c85a99d2314efd74` with local-only rows absent,
  becomes the sync standby `oldp` (`sync_state=sync`), receives new sync rows
  `820,821,822` (checksum `3:20d04cf83c1b47c7f6cdfb2f55006e2b`), then after
  killing promoted s1 is promoted to timeline 3 (preserving acked rows
  `800,801,820,821,822`, checksum
  `7:5573b3d2dc130a0ae42ac3dcbfae3283`, empty `pg_stat_replication`, local-only
  rows absent); copied `synchronous_standby_names='s1'` on the rebuilt node
  blocks row 823 until cleared (row 823 canceled -> local commit per C), then
  post-promotion rows 824/825 commit. `--tls-scram` verifies the rejoin sync
  walsender and second-promote client over TLS.
- Report adds a fail-closed `partition_failover` block; `scripts/ci/
  experimental_report.py` sync-rep/sync-rep-tls validators and
  `.github/workflows/experimental-live-drills.yml` sync-rep trust/TLS runs
  (now with `--partition-proxy --partition-failover`) check it; native run
  remains without partition-failover. `test_replication_drills.sh` adds 5
  offline cases (65 total).

### Commands / results (reused W140/W150 Linux aarch64 artifact, official PG18.7 tools, `postgres:18 --network none`)

```sh
# Offline tests in postgres:18 --network none
bash scripts/replication/test_replication_drills.sh

# Trust + 20 ms proxy + partition failover + 10 s soak + cascade/chain
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --partition-proxy --proxy-delay-ms 20 --proxy-commits 10 \
  --partition-failover --soak-seconds 10 --soak-workers 2 \
  --cascade --promotion-chain --cascade-port 55455 \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --work-dir /out/work --timeout 90 --keep \
  --report /out/evidence/sync-rep-trust-partition-failover-10s.json

# TLS/SCRAM + cert rotation + 50 ms proxy + partition failover + 10 s soak + cascade/chain
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --tls-scram --cert-rotation \
  --partition-proxy --proxy-delay-ms 50 --proxy-commits 10 \
  --partition-failover --soak-seconds 10 --soak-workers 2 \
  --cascade --promotion-chain --cascade-port 55475 \
  --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --work-dir /out/work --timeout 90 --keep \
  --report /out/evidence/sync-rep-tls-partition-failover-10s.json

# Stop-policy variant (manual SIGSTOP before promote; no cascade/chain; soak off)
bash /repo/scripts/replication/sync_replication_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin --pgrust-bin /art --pgrust-share-dir /art/share \
  --partition-proxy --proxy-delay-ms 20 --proxy-commits 5 \
  --partition-failover --failover-fence-policy stop \
  --soak-seconds 0 --load-workers 2 --load-commits 5 \
  --primary-port 55482 --replica1-port 55483 --replica2-port 55484 \
  --proxy-port 55486 --work-dir /out/work --timeout 90 --keep \
  --report /out/evidence/sync-rep-trust-partition-failover-stop-policy.json
```

Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w159-syncrep/`
(`evidence/`, `logs/`, `README.md`). Reused artifact `bin/postgres` SHA-256
`6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`;
containers ran `--user postgres --network none`, tmpfs `/tmp`, repo/artifact
read-only, `/out` writable; all containers/run dirs cleaned.

| Run | Result | Evidence |
|---|---|---|
| Offline tests in `postgres:18 --network none` | PASS 65/65 (+5) | `logs/offline-tests.log` |
| Trust + proxy + partition failover + 10 s soak + cascade/chain | PASS exit 0, 16 steps | `evidence/sync-rep-trust-partition-failover-10s.json`, `logs/trust-partition-failover.log`, `logs/trust-run/` |
| TLS/SCRAM + cert rotation + proxy + partition failover + 10 s soak + cascade/chain | PASS exit 0, 18 steps | `evidence/sync-rep-tls-partition-failover-10s.json`, `logs/tls-partition-failover.log`, `logs/tls-run/` |
| Stop policy (`--failover-fence-policy stop`) | PASS exit 0, 12 steps | `evidence/sync-rep-trust-partition-failover-stop-policy.json`, `logs/trust-partition-failover-stop-policy.log`, `logs/stop-run/` |
| `experimental_report.py` sync-rep / sync-rep-tls on all reports | PASS | `logs/experimental-report-*.log` |

Partition-failover highlights (trust/unfenced; TLS identical chain plus
TLSv1.3 rejoin walsender and second-promote client; stop policy has
`old_primary_stopped_before_promotion=true`, `old_primary_writable_after_promote=false`,
local-only rows `802,810`):

- Proxy drop blocked row 802 sync commit on `SyncRep` until canceled; C cancel
  warning emitted and row 802 completed **locally without sync ack**; old
  primary accepted local-only rows 810 (during partition) and 811 (after
  promotion, unfenced). `automatic_failover=false`, `automatic_fencing=false`.
- Promoted s1 moved TLI `1 -> 2` while unfenced old primary stayed TLI 1
  (`timeline_diverged=true`); acked rows `800,801` checksum
  `2:d68a7d8eb9e27ddb653cfd441aeeb554` preserved on promoted; local-only rows
  `802,810,811` absent there. Copied `synchronous_standby_names='s1'` blocked
  row 803 on `SyncRep` until cleared (canceled -> local commit characterized).
- Rebuild from promoted s1 via official `pg_basebackup` + `pg_verifybackup`
  (old data dir wiped); rejoin async (`sync_priority=0`, `sync_state=async`,
  `received_tli=2`), local-only rows `802,810,811` excluded, full checksum
  `4:801082725adfdc67c85a99d2314efd74` matched; became sync standby with
  post-rejoin sync rows `820,821,822` checksum
  `3:20d04cf83c1b47c7f6cdfb2f55006e2b`.
- Second promotion `2 -> 3` preserved acked rows `800,801,820,821,822`
  checksum `7:5573b3d2dc130a0ae42ac3dcbfae3283`, empty
  `pg_stat_replication`, local-only rows absent; copied sync names blocked row
  823 until cleared (canceled -> local commit characterized), then post-promote
  rows 824/825 committed. TLS run: cert rotation still PASS, fresh phase role
  and passfile reused, rejoin walsender `TLSv1.3`, second-promote client
  `TLSv1.3`, no secret leak.

**Remaining gaps after W159.** Still disposable single-host experimental
safety/semantics evidence, **not** production HA/failover/SLA: no automatic
fencing/quorum manager/leader election/automatic failover (manual `stop`
policy only); no hours/24-72h soak; no true power-loss/fsync/pg_control or
disk fault injection; no real multi-host network/netem/cross-host latency
(proxy is localhost deterministic TCP fault injection); no external
PKI/HSM/mTLS client-certificate auth or credential-store integration; no
arbitrary-length promotion chains beyond TLI3; x86_64/release/full-feature
artifacts and hosted `experimental-live-drills` `sync-rep` dispatch remain
unverified; pgrust promotion remains gated/experimental. Native PostgreSQL 18
remains the source of truth.

## W163 — experimental single-host quorum+fencing coordinator characterization (Linux aarch64)

Date: 2026-12-23 UTC. Scope: disposable single-host safety-property
characterization of a **quorum-gated, manually fenced promotion coordinator**
around synchronous replication. No pgrust Rust change/bug was found; no Rust
files changed. This is **NOT** a production HA manager, consensus protocol,
fencing system, or STONITH/quorum implementation: the three witnesses are
independent localhost TCP processes (`scripts/replication/quorum_witness.pl`)
with per-witness file-backed state, a single-host shared-localhost simulation
(no Byzantine/Raft/Paxos consensus, no network-partition/multi-host model, no
hardware fencing, no production lease service/SLA/RTO claim). Native
PostgreSQL 18 remains the source of truth.

### Script / test / workflow changes

- `scripts/replication/ha_quorum_drill.sh` (gated: live execution requires
  `--experimental-ha-quorum`, otherwise exit 3 without creating temp dirs;
  `--check`/`--dry-run` validates tools/ports/work dir and starts nothing):
  starts 3 localhost TCP witness servers, acquires lease epoch 1 for the
  primary from 3/3 voters, starts a disposable pgrust primary + synchronous
  standby (`s1` streamed through the existing deterministic TCP partition
  proxy), and commits acked sync rows `900` (`synchronous_commit=on`) and
  `901` (`remote_apply`) verified on both with checksum
  `2:c98bcffbbdfddb8ec06ffa9bb4e2b0e0`. Kills witnesses w2/w3 (minority 1/3)
  and drops the proxy: primary lease epoch 1 renewal gets 1/3 grants
  (`NO_MAJORITY`) and fails; standby promotion request at epoch 2 gets 1/3
  grants and is refused (`NO_MAJORITY`); the gate does not call `pg_promote`
  (standby stays in recovery, no timeline 2 history). A proxy-blocked sync
  commit row `902` waits on `SyncRep`, is canceled with the C warning, and is
  characterized as an unacknowledged local-only old-primary commit. Restores
  w2/w3 and attempts stale epoch 1 promotion for the standby: all 3 witnesses
  refuse with `code=STALE_EPOCH` (0/3 grants); promotion remains gated and no
  new timeline is created. With 2/3 majority (w1+w2; w3 killed), epoch 2 is
  granted for the standby; the coordinator then manually SIGSTOP-fences the
  old-primary process tree (`policy=manual-sigstop`, 2/2 processes stopped)
  **before** promotion and probes writes (rows 903/905 rejected/timeout or
  connection failed; fenced old primary accepts no new writes). Only then
  `pg_promote(true, 90)` runs: timeline `1 -> 2`, acked rows `900,901` +
  checksum preserved on promoted, local-only row `902` absent, copied
  `synchronous_standby_names='s1'` cleared, post-promotion row `904`
  committed; post-promotion write probe to the fenced old primary also
  rejected (`no_dual_writable_rows=true`). Old primary is stopped, wiped and
  rebuilt from the promoted node via official `pg_basebackup` +
  `pg_verifybackup`, rejoins async (received timeline 2, local-only row 902
  excluded, acked rows 900/901 checksum preserved), then sync as `oldp`; new
  sync rows `910,911,912` replicate with checksum
  `3:16254b4e3416482fcc2b546713de3462`, full checksum
  `7:36c7b3396567e6233ed99c16103165e7` matches. Report records `drill`,
  `lease_epochs`, `quorum_votes`, `fence`, `promotion` allowed/refused
  reasons, old/new timeline, acked/local-only rows, `automatic_failover=false`,
  `automatic_fencing=false`, `production_supported=false`, topology marker,
  and PASS/FAIL status.
- `scripts/replication/quorum_witness.pl`: small Perl core-module witness
  (`PING`/`STATUS`/`VOTE <term> <candidate> <ttl_ms>`) with atomic state-file
  persistence; grants strictly increasing terms or same-holder renewal, and
  refuses older terms or a different holder at an already-voted term with
  `STALE_EPOCH`. Simulation helper only; killed witnesses simulate
  unavailability.
- `scripts/ci/experimental_report.py` adds fail-closed `ha-quorum` validator
  (requires PASS/exit 0; gated semantics `--experimental-ha-quorum` default
  exit 3/manual gated promotion; 3 voters majority 2; majority initial lease
  and majority promotion; minority renewal/promotion refusal with
  `NO_MAJORITY`; stale epoch refusal with `STALE_EPOCH` and 0/3 grants;
  fence-before-promote with manual SIGSTOP and no accepted old-primary writes;
  `production_supported=false`, `automatic_failover=false`,
  `automatic_fencing=false`, consensus-simulation/topology marker; acked rows
  preserved/local-only excluded/no dual-writable; rebuild/rejoin and new sync
  checks). Rejects tampered reports.
- `scripts/replication/test_ha_quorum_report.py` adds 13 Python report
  validator tests (valid synthetic report + per-field tamper rejection).
  `scripts/replication/test_replication_drills.sh` adds 10 offline cases for
  the new drill (help, witness syntax + vote/stale/persistence smoke,
  `--check`, gate dry-run, default exit 3 with no temp dirs, ports/timeout
  validation), now **75 offline tests**. `.github/workflows/
  experimental-live-drills.yml` adds gated `ha_quorum` dispatch input (default
  true), syntax/witness/Python-test build checks, and an experimental
  `ha-quorum` job (postgres:18 `--network none`, artifact/repo read-only,
  fail-closed report validation + tamper-rejection host check, artifact
  upload); actionlint local PASS.

### Commands / results (reused W140 Linux aarch64 artifact, official PG18.7 tools, `postgres:18 --network none`)

```sh
# Offline tests in postgres:18 --network none (no python3 in image)
bash scripts/replication/test_replication_drills.sh

# Live gated single-host quorum+fencing coordinator drill
bash /repo/scripts/replication/ha_quorum_drill.sh \
  --experimental-ha-quorum \
  --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /art --pgrust-share-dir /art/share \
  --primary-port 55452 --standby-port 55453 --proxy-port 55456 \
  --witness1-port 55461 --witness2-port 55462 --witness3-port 55463 \
  --work-dir /out/work --report /out/evidence/ha-quorum.json \
  --timeout 90 --keep

# Host report validation + Python validator/tamper tests
python3 scripts/ci/experimental_report.py ha-quorum \
  /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w163-ha-quorum/evidence/ha-quorum.json
python3 scripts/replication/test_ha_quorum_report.py
```

Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w163-ha-quorum/`
(`evidence/ha-quorum.json`, `logs/`, `README.md`). Reused artifact
`bin/postgres` SHA-256
`6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`;
container ran `--user postgres --network none`, tmpfs `/tmp`, repo/artifact
read-only, `/out` writable; container/run dirs cleaned.

| Run | Result | Evidence |
|---|---|---|
| Offline tests in `postgres:18 --network none` | PASS 75/75 (+10) | `logs/offline-tests.log` |
| Offline tests on host | PASS 75/75 | `logs/offline-tests-host.log` |
| Python `ha-quorum` validator tests (host) | PASS 13/13 | `logs/python-report-tests.log` |
| Live quorum+fencing drill (`--experimental-ha-quorum`) | PASS exit 0, 8 steps | `evidence/ha-quorum.json`, `logs/ha-quorum-trust.log`, `logs/quorum-*.log` |
| `experimental_report.py ha-quorum` on live report | PASS | `logs/experimental-report-ha-quorum.log` |
| Tamper rejection (8 mutations of live report) | all exit 1 rejected | `logs/tamper-tests.log` |

Highlights: witnesses w1+w2+w3 grant epoch 1 (3/3); primary minority renewal
1/3 (`NO_MAJORITY`); minority standby epoch 2 grant 1/3 (`NO_MAJORITY`),
promotion gated/standby still in recovery; stale epoch 1 refused by all three
witnesses (`STALE_EPOCH`, 0/3 grants), no new timeline; majority epoch 2 grant
2/3 (w1 renewal + w2 new term; w3 unavailable); manual SIGSTOP fence 2/2
processes, post-fence/post-promotion write probes rejected; `pg_promote=t`,
timeline `1->2`, acked rows `900,901` checksum
`2:c98bcffbbdfddb8ec06ffa9bb4e2b0e0` preserved, local-only row `902` absent,
copied sync names cleared, post-promotion row `904`; rebuild/rejoin basebackup
+ verifybackup, received timeline 2, local-only excluded, acked preserved,
async then sync `oldp`, new sync rows `910,911,912` checksum
`3:16254b4e3416482fcc2b546713de3462`, final checksum
`7:36c7b3396567e6233ed99c16103165e7`. Report labels
`experimental_ha_quorum=true`, `production_supported=false`,
`automatic_failover=false`, `automatic_fencing=false`,
`consensus_simulation=true`.

**Remaining gaps after W163.** Still a disposable single-host safety-property
simulation harness, **not** production HA: no real multi-host network/quorum
or network-partition consensus (single-host localhost TCP witnesses backed by
files; killing the process is the only unavailable/failure model), no
Byzantine/Raft/Paxos/leader-election/lease service, no STONITH/IPMI/PDU/cloud
fencing or fencing hardware, no automatic failover/fencing/quorum manager, no
true power-loss/fsync/pg_control/disk fault injection, no hours/24-72h soak, no
multi-host latency/netem, no external PKI/HSM/mTLS, no arbitrary-length
promotion chain or x86_64/release/hosted workflow dispatch evidence; pgrust
promotion/failover remains gated/experimental. Native PostgreSQL 18 remains
the source of truth.

## W167 — real kernel network namespaces + veth + tc netem + iptables DROP partition drill (Linux aarch64)

Date: 2026-12-23 UTC. Scope: first **real kernel network fault** drill for
pgrust synchronous replication — two disposable pgrust servers in separate
Linux network namespaces connected by a veth pair, with `tc netem delay` on
both veth directions and `iptables` (`nf_tables`) INPUT/OUTPUT DROP between
the namespaces for a real kernel partition. No pgrust Rust bug was found and
no Rust files changed. This remains **experimental single-host characterization
inside a disposable privileged container**, not multi-host physical networking,
production latency/SLA evidence, automatic failover/fencing, quorum/consensus,
or production HA evidence. `production_supported=false`,
`automatic_failover=false`, `automatic_fencing=false`. Native PostgreSQL 18
remains the source of truth.

### Feasibility probe (exact commands/output)

Host: macOS arm64, Docker 29.8.2, OrbStack kernel
`Linux 7.2.12-orbstack-00394-gbecdd6130068` (aarch64); official
`postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
(PG 18.7, Debian 13 trixie). The stock `postgres:18` image has `unshare` but
**no** `ip`, `tc`, `iptables`, `nft`, `capsh`; `/lib/modules` does not exist.
A disposable image was built from that digest with apt
`iproute2` 6.15.0-1 (`ip utility, iproute2-6.15.0, libbpf 1.5.0`; same `tc`),
`iptables` 1.8.11-2 (`iptables v1.8.11 (nf_tables)`), `nftables` 1.1.3-1
(`nftables v1.1.3`) and `procps` 4.0.4.

Probe results in `docker run --privileged --network none` (root, full caps
`CapEff: 000001ffffffffff`):

| Probe command | Result |
|---|---|
| `ip netns add pgns1; ip netns add pgns2` | rc 0; `ip netns list` shows both |
| `ip link add veth-p type veth peer name veth-s` + move endpoints into netns + `10.200.1.1/24` / `10.200.1.2/24` + up | rc 0; both veth/loopback UP; namespace-to-namespace ping 0.774 ms |
| `ip netns exec pgns1 tc qdisc add dev veth-p root netem delay 50ms` | rc 0; qdisc `netem 8004: root refcnt 19 limit 1000 delay 50ms`; 3 pings 51.3/54.0/55.1 ms avg 53.467 ms |
| `tc qdisc ... netem delay 20ms loss 100%` | rc 0; `ping -c 2 -W 1`: 2 transmitted, 0 received, 100% packet loss rc 1 |
| `tc qdisc ... netem delay 20ms loss 10% reorder 25% 50%` | rc 0; qdisc accepted/listed |
| `ip netns exec pgns1 iptables -A OUTPUT -d 10.200.1.2 -p tcp --dport 5432 -j DROP` | rc 0; `iptables -S` shows `-A OUTPUT -d 10.200.1.2/32 -p tcp -m tcp --dport 5432 -j DROP`; ICMP still passed; delete rc 0 |
| `ip netns exec pgns1 nft add table/chain/rule ... drop` | rc 0; `nft list ruleset` shows rule; delete table rc 0 |
| `modprobe sch_netem` / `modprobe ifb` | rc 1 (`Module ... not found in directory /lib/modules/7.2.12-orbstack-...`) but netem/ifb are built into the OrbStack kernel; netem worked without loading a module |
| `docker run --user postgres --cap-add SYS_ADMIN --cap-add NET_ADMIN` | `CapEff: 0000000000000000`; `ip netns add` fails `mkdir /run/netns failed: Permission denied` rc 1; `ip link add ... veth` fails `RTNETLINK answers: Operation not permitted` rc 2 |

Because `--user postgres` loses effective capabilities even with
`--cap-add`, the drill runs the container as root (`--privileged --network
none`) for netns/veth/qdisc/iptables setup and uses
`setpriv --reuid=postgres --regid=postgres --init-groups` to drop to uid 999
(`postgres`) for `initdb`, `postgres`, `pg_basebackup`, `verifybackup` and
`psql` processes; feasibility confirms `root -> postgres` privilege drop.

### Script / test / workflow changes

- `scripts/replication/network_partition_drill.sh` (gated: live execution
  requires `--experimental-netns-partition`, otherwise exit 3 GATED without
  creating temp dirs/namespaces; `--check`/`--dry-run` validates tools/ports/
  options without root or side effects; bounded `--timeout`, `--commits`,
  `--delay-ms`, `--block-hold-ms`; trap cleanup of processes, iptables rules,
  qdiscs, namespaces/veth and report JSON): creates two netns
  (`w167p<pid>-p/-s`), veth pair (`vp<pid>`/`vs<pid>`, `10.200.1.1/24` /
  `10.200.1.2/24`), runs feasibility probes (netns/veth/loopback/netem/
  iptables), starts pgrust primary + synchronous standby `s1` over the real
  veth, then runs baseline sync commits, bidirectional netem delay sync
  commits with latency min/avg/p50/p95/p99/max + qdisc packet stats, iptables
  DROP partition with SyncRep wait/cancel (C warning), local-only commit while
  standby is in recovery and walsender timeout/disconnect, restore/reconnect
  (new walsender pid) + catch-up, resumed `on`/`remote_apply` sync commits, and
  final checksum comparison. Report includes feasibility/network/netem/latency/
  baseline/delayed/partition/recovery/steps/cleanup proof fields with
  `experimental_netns_partition=true`,
  `production_supported=false`, `automatic_failover=false`,
  `automatic_fencing=false` and a single-host-namespaces scope marker.
- `scripts/replication/network_partition_image.Dockerfile`: digest-pinned
  `postgres@sha256:5bf055c7...` + `iproute2`, `iptables`, `nftables`, `procps`
  for the privileged disposable drill image; prints tool versions at build.
- `scripts/ci/experimental_report.py netns-partition`: fail-closed validator
  requiring PASS/exit 0, experimental flag/production/failover/fencing false,
  single-host-namespaces topology marker, real netns/veth/loopback/netem/
  iptables feasibility + tool versions + privilege drop, netem applied/removed
  with qdisc packet counts >0, latency ordering/delta/observed-delay checks,
  baseline/delayed sync checksum matches, iptables DROP rules for standby IP,
  blocked wait event `SyncRep`, bounded wait, C cancel warning, local-only
  `300,301`, no silent ack, old/new walsender pids, restore/reconnect/
  catch-up/acked checksum/local-only replication/resumed sync/final checksum
  and rows count `2*commits+5`, required PASS steps, and complete cleanup.
- `scripts/replication/test_netns_partition_report.py`: 10 Python report
  tests (valid synthetic report + tamper rejection across production claims,
  gate, feasibility, network, netem, latency, partition, recovery, steps and
  cleanup). `scripts/replication/test_replication_drills.sh` adds 11 offline
  cases (help, check dry-run, check with experimental flag, default exit-3
  gate with no temp dirs, missing net-tool prereq, port 5432/duplicates,
  delay-ms/block-hold-ms bounds, isolated-subnet IP validation, Python report
  validator when python3 is available), now **86 offline tests** on host
  (85 in the postgres image where python3 is absent and the Python report case
  is skipped). `.github/workflows/experimental-live-drills.yml` adds a
  gated `netns_partition` dispatch input (default true) and a `netns-partition`
  job building the disposable netns-tools image, running the drill in
  `docker run --privileged --network none`, validating the report +
  tamper-rejection on the host, and uploading logs/report; local `actionlint`
  PASS. Hosted dispatch remains pending.

### Commands / results (`postgres:18` digest + apt tools image, reused W140 artifact)

```sh
docker build -t pgrust-netns-partition:local \
  -f scripts/replication/network_partition_image.Dockerfile scripts/replication
docker run --rm --privileged --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=2g -e HOME=/tmp -e TMPDIR=/tmp \
  -v /repo:/repo:ro -v /art:/art:ro -v /out:/out:rw -w /repo \
  pgrust-netns-partition:local bash /repo/scripts/replication/network_partition_drill.sh \
  --experimental-netns-partition --pg-bin /usr/lib/postgresql/18/bin \
  --pgrust-bin /art --pgrust-share-dir /art/share \
  --primary-port 55482 --standby-port 55483 --commits 20 --delay-ms 25 \
  --block-hold-ms 1000 --timeout 60 --work-dir /out/work \
  --report /out/evidence/netns-partition.json --keep

python3 scripts/ci/experimental_report.py netns-partition \
  /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w167-netns/evidence/netns-partition.json
python3 scripts/replication/test_netns_partition_report.py
bash scripts/replication/test_replication_drills.sh
```

Reused artifact `bin/postgres` SHA-256
`6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`
(pgrust `0.4-beta (PostgreSQL 18.6 compatible) / initdb (pgrust) 18.6`,
official PG `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)`). Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w167-netns/`
(`probe/`, `evidence/netns-partition.json`, `logs/final/`, `scripts/`,
`README.md`).

| Run | Result | Evidence |
|---|---|---|
| Offline tests on host | PASS 86/86 | `logs/offline-tests-host.log` |
| Offline tests in disposable image (`--network none`) | PASS 85/85 (Python report case skipped: no python3) | `logs/offline-tests-container.log` |
| Python `netns-partition` report tests | PASS 10/10 | `logs/python-report-tests.log` |
| Live real netns/netem/iptables drill (`--experimental-netns-partition`) | PASS exit 0, 6 steps | `evidence/netns-partition.json`, `logs/final/stderr.log`, `logs/final/*.log` |
| `experimental_report.py netns-partition` on live report | PASS | `logs/experimental-report-netns-partition.log` |
| Tamper rejection (15 live-report mutations) | all exit 1 rejected | `logs/tamper-tests.log` |

Live highlights (default 20 commits, 25 ms netem per direction, 1000 ms block
hold):

- Feasibility: netns/veth/loopback/netem/iptables all true; kernel
  `Linux 7.2.12-orbstack-00394-gbecdd6130068`; root -> `postgres` uid drop.
- Baseline over veth: sync acked rows `100..119` checksum
  `20:090506079bd2258d142349db85cc7e97` matched primary+standby; latency
  min/avg/p50/p95/p99/max `0.698/1.367/0.828/1.229/11.118/11.118` ms.
- `tc netem delay 25ms` on both veth ends: sync acked rows `200..219`
  checksum `20:8686b8e3706f356ff398d714c4cf7278` matched; qdisc sent packets
  primary=47, standby=63 (dropped/overlimits/requeues 0); latency
  min/avg/p50/p95/p99/max `51.904/54.934/54.187/60.002/61.317/61.317` ms;
  delta avg `+53.567` ms; qdisc removed.
- `iptables` partition rules `-A INPUT -s 10.200.1.2/32 -j DROP` and
  `-A OUTPUT -d 10.200.1.2/32 -j DROP` in primary netns; standby->primary TCP
  probe failed `timeout expired` (probe exit 2). Sync commit row `300` blocked
  `1029` ms on wait event `SyncRep`, canceled via `pg_cancel_backend`, emitted
  C warning `canceling wait for synchronous replication due to user request`,
  and completed locally per C SyncRep cancel semantics (no silent sync ack);
  local-only row `301` (`synchronous_commit=local`) committed while standby
  remained in recovery; local-only rows `300,301` absent from standby during
  partition; walsender pid `1064` disconnected after `wal_sender_timeout`.
- Restore: DROP rules removed; walsender reconnected new pid `1090` in
  `1054` ms; standby caught up in `11` ms; acked rows `100..119,200..219`
  checksum `40:f1e6d80e8c81e72751f908ade34f42d8` preserved; local-only rows
  `300,301` replicated checksum `2:c712576b4ad27898b146a0967b8ebabb`;
  resumed sync rows `400` (`on`), `401` (`remote_apply`) checksum
  `2:538d205933a057eb2bec9dcb39f47426` acked; final checksum
  `45:78929e0a25af4eff7d1d6d506f19efb3` over 45 rows matched; cleanup
  processes/netns/veth/qdisc/iptables all removed.

**Remaining gaps after W167.** Still disposable single-host Linux network
namespaces inside a privileged container/VM: not multi-host physical network,
multi-host clocks/asymmetric routes, bandwidth/latency production SLAs,
long-running packet loss/corruption/reorder/blackhole beyond bounded delay and
DROP, no hours/24–72h soak, no true power-loss/fsync faults, no automatic
failover/fencing/quorum manager or multi-host HA consensus, no external
PKI/HSM/mTLS credential stores, no arbitrary promotion chains or x86_64/release
hosted-drill dispatch (new `netns-partition` workflow job locally validated
with actionlint only; hosted Actions run pending). pgrust promotion remains
gated/experimental; native PostgreSQL 18 remains the source of truth.

### W170 experimental automatic failover state machine characterization (2026-12-23)

- `scripts/replication/ha_auto_failover_drill.sh`: gated
  `--experimental-ha-auto-failover` (default exit 3, no temp dirs), `--check`/
  `--dry-run`, bounded `--lease-ms`/`--renew-ms`/`--failure-timeout-ms`/
  `--timeout`, `--report`, reuse of W140 pgrust artifact + official PG18 tools
  in disposable `postgres:18 --network none`. Models a bounded automatic state
  machine `STABLE -> SUSPECT -> FENCING -> PROMOTING -> REJOIN` (terminal
  refusal `REFUSED`) with 3 localhost Perl TCP witnesses
  (`scripts/replication/quorum_witness.pl`), majority lease epoch + renewal
  loop, bounded probes (primary SQL timeout, old-primary process table, lease
  renewal majority/expiry, sync standby state), and **local process-stop
  fencing only** (`fencing_kind=local_process_stop`: SIGCONT+SIGKILL old
  primary process tree with process-table + write-probe confirmation).
- Negative B (witness minority 1/3 + proxy-dropped primary partition): renewal
  refused `NO_MAJORITY`; bounded SyncRep row 902 canceled without sync ack
  (local-only); coordinator enters `SUSPECT`, waits failure timeout, epoch 2
  standby grant gets 1/3 -> `REFUSED` at quorum check with `NO_MAJORITY`, no
  fence, no `pg_promote`, standby stays in recovery, timeline unchanged.
  Restarted witnesses refuse stale epoch 1 by 3/3 (`STALE_EPOCH`).
- Negative C (ambiguous fence confirmation / fence-command failure shim, old
  primary alive, majority reachable, lease expired): coordinator gets epoch 2
  majority 3/3 then enters `FENCING`; injected local fence failure yields
  `REFUSED` with `FENCE_UNCONFIRMED`, no promotion attempted, standby in
  recovery, timeline unchanged, no dual-writable rows.
- Positive A (SIGSTOP old primary + expired lease + partitioned replication,
  majority witnesses reachable + sync standby): bounded SQL failure detected
  (`failed_rc=2`), failure window 1000 ms re-confirmed, epoch 2 majority 3/3,
  automatic local process-stop fence confirmed (2 -> 0 processes, post-fence
  probe `connection_failed_rc=2`) **before** `pg_promote(true, 90)` returned
  `t`, timeline 1 -> 2, acked rows `900,901` checksum
  `2:850c772cd103294627846cf1521af5f9` preserved, local-only row 902 absent,
  copied `synchronous_standby_names='s1'` cleared, post-promotion row 904,
  post-promotion old-primary write probe rejected, no dual-writable accepted
  rows. Lab failure-injected-to-promotion-complete latency 3634 ms (single-host
  disposable observation only, not an SLA). Rejoin wipes the dead old primary,
  rebuilds from the promoted node via official `pg_basebackup` +
  `pg_verifybackup`, attaches async then sync (`received_tli=2`, local-only row
  902 excluded, acked checksum matched, full checksum
  `4:026463d53ad1d1f98bf57bfae846c497`), replicates new sync rows
  `910,911,912` checksum `3:746c7b644154d539b00e6e8d17e1ce13`, final checksum
  `7:7d804ec50ad782e8721b8baf388e03ff` matched. Report flags
  `experimental_ha_auto_failover=true`, `production_supported=false`,
  `automatic_failover=true` (positive path exercised),
  `automatic_fencing=true` only for `fencing_kind=local_process_stop`,
  `consensus_simulation=true`, `stonith_proof=false`,
  `production_fencing=false`.
- `scripts/ci/experimental_report.py ha-auto-failover`: fail-closed validator
  requiring the exact flags/gate/bounded config, state machine states and
  per-scenario transition order/reasons, positive fence-confirmed-before-
  promotion, both negative refusals (`NO_MAJORITY`, `FENCE_UNCONFIRMED`),
  stale-epoch refusal, healthy/minority leases/votes, fence confirmation +
  protections, acked/local-only/blocked-sync invariants, rejoin checksums and
  bounded lab RTO/RPO; rejects production/consensus/STONITH claim tampering.
  `scripts/replication/test_ha_auto_failover_report.py`: 17 Python report
  tests. `scripts/replication/test_replication_drills.sh` adds 11 offline
  cases (help, check dry-run no temp artifacts, experimental check flags,
  default exit-3 gate, port 5432/duplicates, lease/renew/failure-timeout
  bounds and renew<=lease, missing pgrust binary). Offline: **97 passed** on
  host, **96 passed** in `postgres:18` (Python report case skipped without
  python3). Static local validation updated in `scripts/ci/verify-all.sh`
  (`script-dry-runs` runs the new Python report tests) and the gated
  `ha_auto_failover` dispatch input/job in
  `.github/workflows/experimental-live-drills.yml` (actionlint PASS; hosted
  dispatch pending).
- Live validation in `postgres:18 --network none` on reused W140 Linux arm64
  artifact (`bin/postgres` SHA-256
  `6c3e8077fe7f5a5dba000f1b99c91467a40e12e25a6ac102dadc09e2f63094c7`,
  official PG18.7 tools): live drill PASS exit 0 (7 steps, 14 s);
  `experimental_report.py ha-auto-failover` PASS; 14 live-report tamper
  mutations all rejected exit 1. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w170-ha-auto-failover/`
  (`evidence/ha-auto-failover.json`, `logs/live-run.log`,
  `logs/offline-tests*.log`, `logs/python-report-tests.log`,
  `logs/experimental-report.log`, `logs/tamper-tests.log`, `logs/run/`).
  No pgrust Rust bug/fix found.

**Remaining gaps after W170.** Still single-host disposable localhost witness
simulation + local process-stop fencing only: **not** production HA, not
Byzantine/Raft/Paxos consensus, not STONITH/hardware/platform fencing, no
remote power/network/IO fencing, no storage-level lease enforcement against a
stale writer, no multi-host partitions/asymmetric links/clock skew, no
production failure detector or guaranteed bounds, no autonomous continuous
reconciliation/automatic rejoin, no true power-loss/fsync faults, no hours/
24–72h soak, no x86_64/release or hosted workflow dispatch. Lab RTO/RPO are
disposable observations only, not guarantees. Promotion remains
gated/experimental; native PostgreSQL 18 remains the source of truth.

## W181 — experimental multi-container HA + quorum + container-stop fencing drill (Linux aarch64 containers)

Date: 2026-12-23. Host: macOS arm64 + OrbStack Docker 29.8.2 (linux/arm64);
pgrust Linux artifact from W168 (`commit f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b`,
`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`);
official tools from local `postgres:18` image (`psql (PostgreSQL) 18.7
(Debian 18.7-1.pgdg13+5)`, `pg_basebackup`, `pg_verifybackup`).

- New gated drill `scripts/replication/ha_multicontainer_drill.sh` plus
  container helper `scripts/replication/ha_multicontainer_node.sh`:
  `--experimental-ha-multicontainer` required for live Docker execution
  (default exit 3 without creating temp dirs/containers/networks/volumes;
  `--check`/`--dry-run` validates artifact/options without contacting Docker;
  bounded `--lease-ms` 500..60000, `--renew-ms` 50..10000 <= lease-ms,
  `--failure-timeout-ms` 100..30000, `--timeout` 1..600; `--report`, `--keep`;
  container-internal ports 5432 refused; no host ports). Helper runs database
  servers as `postgres` (root entrypoint only chowns container-local volumes
  then drops via `gosu`); pgrust binaries are bind-mounted read-only; official
  `postgres:18` supplies tools and coordinator/psql client.
- Live topology (single Docker host, isolated user-defined bridge network
  `w181-ha-1798040467-48795-net`, subnet `192.168.147.0/24`, zero published
  host ports): six separate containers with separate PID/network namespaces:
  primary `w181-ha-1798040467-48795-primary` (192.168.147.6, pgrust),
  standby `w181-ha-1798040467-48795-standby` (192.168.147.7, pgrust sync
  standby `s1`), coordinator/tooling `w181-ha-1798040467-48795-coordinator`,
  three independent Perl TCP witness containers
  `w181-ha-1798040467-48795-w1/w2/w3` (`quorum_witness.pl` on port 7000 with
  persistent per-witness state volumes), plus five named volumes.
- Live command (default cleanup, no `--keep`):
  `scripts/replication/ha_multicontainer_drill.sh --experimental-ha-multicontainer
  --pgrust-artifact-tar .../w168-container/out/arm64/pgrust-0.4-beta-linux-aarch64.tar.gz
  --pgrust-sha256 97b6218d...825ae --pg-image postgres:18 --lease-ms 2000
  --renew-ms 200 --failure-timeout-ms 500 --timeout 30 --report report.json`.
  Result: **PASS** exit 0, 9 steps (all PASS), validator PASS.
- Positive A: initial lease epoch 1 (3/3), sync acked rows `900,901` checksum
  `2:630ae18318c6127c910e2e6091bc1702` matched on both, timeline 1, three
  healthy renewals (3/3). Failure injected by real `docker network disconnect`
  of primary container (old IP 192.168.147.6; process still running);
  bounded SQL probe timed out (`timeout`, detected 1068 ms after injection);
  local-only row `902` committed via old-primary container-local Unix socket;
  synchronous row `903` blocked on `SyncRep` and bounded client timeout
  (`timeout 2`) left no ack and no commit (`unacked_rows=""`, `committed=false`,
  no silent ack); failure window + lease expiry waited; witnesses granted
  standby promotion epoch 2 majority 3/3; external **container_stop** fence
  (`docker stop --timeout 5`) confirmed container not running (`running
  true -> false`, exit 0) and post-fence write probe rejected
  (`connect_failed_rc=2`) **before** `pg_promote(true, 30)=t`; timeline
  1 -> 2; acked rows/checksum preserved; local-only row 902 absent; copied
  `synchronous_standby_names='s1'` cleared; post-promotion row `904` committed;
  post-promotion old-primary write probe rejected (`connect_failed_rc=2`); no
  dual-writable accepted rows. Bounded host-orchestrated client retry loop to
  standby container IP 192.168.147.7 succeeded on attempt 2 (1 failed attempt
  read-only in recovery; elapsed 1686 ms). Observed lab failover RTO
  6326 ms from failure injection to promotion completion (single-Docker-host
  disposable observation, includes in-drill local-only/unacked
  characterization; **not** a production SLA). Report flags:
  `experimental_ha_multicontainer=true`, `production_supported=false`,
  `automatic_failover=true` (positive path exercised),
  `automatic_fencing=true`, `fencing_kind=container_stop`,
  `fencing_scope=local_docker_daemon`, `multi_host=false`,
  `consensus_simulation=true`, `stonith_proof=false`,
  `production_fencing=false`.
- Rejoin: stopped old primary container and its volume removed, fresh volume
  recreated, rebuilt as standby from promoted container via official
  `pg_basebackup` + `pg_verifybackup`; rejoined async (`received_tli=2`,
  acked checksum preserved, local-only 902 excluded, full checksum
  `4:9be9392bee8337f36a9b9d32cc2a6372`), then sync (`oldp`), replicated new
  sync rows `910,911,912` checksum `3:f13045110ca89aebeca4da1b541c2c20`,
  final full checksum `7:5875c2f0a55ea4f453755e87e533b242` matched on both at
  timeline 2.
- Negative B (after rejoin): stopped witness containers w2/w3 (majority
  unavailable); current primary renewal epoch 2 got 1/3 `NO_MAJORITY`;
  promotion attempt epoch 3 candidate primary got 1/3 `NO_MAJORITY` ->
  refused, no fence/promote, standby in recovery, timeline stayed 2 with no
  timeline 3 history; restarted witnesses, stale epoch 1 promotion attempt got
  0/3 `STALE_EPOCH` refused, standby in recovery, timeline unchanged.
- Negative C (after rejoin): current primary container network disconnected
  (probe `timeout`) with witness majority epoch 4 3/3 available, container-stop
  command failure injected by targeting a nonexistent container (rc=1
  `No such container`); fence unconfirmed -> `FENCE_UNCONFIRMED` refusal, no
  `pg_promote`, old primary container still running/alive, standby in recovery
  and rejected write row `907` (read-only), timeline stayed 2 with no timeline
  3 history, no dual-writable accepted rows; network restored, primary
  reachable, sync replication resumed and full checksum matched.
- Cleanup: default run removed all containers, network and 5 volumes, leftovers
  0/0/0, no published host ports; validator `scripts/ci/experimental_report.py
  ha-multicontainer` PASS; new `scripts/replication/test_ha_multicontainer_report.py`
  15 Python report tests (offline, synthetic valid report + tamper rejection);
  `scripts/replication/test_replication_drills.sh` 107 passed/0 failed (+10
  offline cases for help/check/gate/5432/timing bounds/artifact validation);
  wired into `scripts/ci/verify-all.sh --lane script-dry-runs`; no pgrust Rust
  bug or Rust change found.
- Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w181-ha-multicontainer/`
  (`report.json`, `drill-stdout.log`, `drill-stderr.log`,
  `validator-summary.txt`, `validator-stderr.txt`).

**Remaining gaps after W181.** Single Docker host and local Docker daemon
only: separate containers/PID/network namespaces on a bridge network are
**not** multi-host or physical network separation, not independent failure
domains across machines, and no hosted/x86_64 evidence. Witnesses remain a
simplified Perl TCP/file-backed lease simulation (no Raft/Paxos/Byzantine
consensus, no production lease service, no durable quorum log). Fencing is
`container_stop` via the local Docker daemon (`fencing_scope=local_docker_daemon`,
`stonith_proof=false`, `production_fencing=false`; no out-of-band power/PDU/
BMC/network/storage fencing, no storage-level lease enforcement against a
stale writer, no partition-healing fencing of a reconnected old primary beyond
fresh rebuild). Failure detection is bounded SQL probing only; RTO/RPO are
single-host lab observations, not production SLA or guaranteed bounds; no
autonomous continuous reconciliation/automatic rejoin, no multi-failover long
soak, no power-loss/fsync faults. pgrust promotion/failover remains
gated/experimental; native PostgreSQL 18 remains the source of truth.

## W186 — SyncRep wait timeout/interrupt handling fix (2026-12-24)

Date: 2026-12-24. Host: macOS arm64 + OrbStack Docker 29.8.2 (linux/arm64).
Worktree branch `swarm/w186-syncrep-timeout` based on main `053db1289d`;
fresh Linux arm64 `main_main/full` dist build from this worktree (`postgres`
SHA-256 `c574af7fa7787aecd9fd0c0925f58c4c7847d279526d27240fb7148b007d99e7`,
`initdb` `d7344798b67808588deb50d8ec556370f4647908d31a4d891f13079e7bec1bb7`,
artifact tar SHA-256 `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`);
official tools from local `postgres:18` image (`psql 18.7`). Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`.

- **Bug / root cause (reproduced on old W168 artifact):** in pgrust's
  thread model, timeout handlers run at a deferred `ProcessTimeoutInterrupt`
  drain, while `WaitLatch`/`WaitLatchOrSocket` drained timeouts only *after*
  the wait returned. C's SIGALRM handler runs at delivery, setting handler
  state (e.g. `QueryCancelPending`) before the waiter's next check. If a
  timeout post landed before the caller's `ResetLatch()`, the reset cleared
  the only latch wake; `SyncRepWaitForLSN` then parked in
  `WaitLatch(..., WL_LATCH_SET|WL_POSTMASTER_DEATH, -1)` without running the
  timeout handler until an unrelated wake. This is exposed by
  `COMMIT PREPARED`/`ROLLBACK PREPARED`: unlike normal `finish_xact_command`,
  portal execution keeps `statement_timeout` armed through
  `FinishPreparedTransaction` (interrupts held), and a timeout firing while
  processing a large prepared transaction (8000 savepoints, timeout 1ms)
  before the SyncRep wait entry could hang until the standby resumed or an
  external cancel. Old artifact: 1/8 runs hung with client `timeout 3`
  rc=124 / elapsed 2003ms, `waiters=1`, row absent, prepared txn left; native
  PG18.7 warns and completes locally in ~11ms. Fix:
  `WaitLatch`/`WaitLatchOrSocket` now drain pending timeout interrupts (then
  thread signals, so `StatementTimeoutHandler`'s self-SIGINT is delivered
  before parking) at entry; `SyncRepWaitForLSN` also best-effort
  `SyncRepCancelWait`-unlinks on any `WaitLatch`/handler error so no queued
  PGPROC can remain in `SyncRepQueue`. Added Rust regression test
  `latch::tests::wait_latch_drains_timeout_delivered_before_reset_latch`
  (also covers `WaitLatchOrSocket` entry drain).

- **C vs pgrust behavior matrix (verified against native PostgreSQL 18.7 in
  `postgres:18 --network none`, same SQL with sync standby `s1` stopped):**

  | Scenario (sync standby down) | Native PG18.7 | pgrust before W186 | pgrust after W186 |
  |---|---|---|---|
  | Normal `INSERT` with `statement_timeout=500ms`, `synchronous_commit=on` | Timeout ignored (disabled before `CommitTransactionCommand`); blocks on `SyncRep` >1.2s, commits after release | Same (matches C) | Same |
  | `pg_cancel_backend` on waiter | WARNING `canceling wait for synchronous replication due to user request` + local `INSERT 0 1`; row replicated after release | Same (~26ms) | Same (~5-6ms) |
  | `pg_terminate_backend` on waiter | WARNING `canceling the wait ... administrator command` + connection lost; row committed locally, backend gone | Same (~9ms) | Same (~5-7ms) |
  | Client disconnect while waiting | Backend stays `wait_event=SyncRep`; commits locally/replicates after release | Same | Same |
  | `COMMIT PREPARED` with `statement_timeout=500ms` | Timeout armed; WARNING user request + local `COMMIT PREPARED`, prepared state consumed; replicates after release (~512ms) | Same (~509ms) | Same (~508ms) |
  | Large `COMMIT PREPARED` (8000 savepoints) `statement_timeout=1ms` (fires before wait entry) | WARNING user request + local `COMMIT PREPARED` (~11ms) | **Hangs** until client/wake (1/8 runs rc=124, waiter queued, prepared left) | WARNING + local `COMMIT PREPARED`, 8/8 (~5-10ms), `waiters=0`, `prepared_left=0` |
  | `statement_timeout=0` (disabled) + sync commit | Blocks until cancel; cancel warning then local commit | Same | Same |

  All rows committed in the fixed/native matrix: primary=standby checksum
  `7:c7c1a24dd67927e4f4d201563fad0fb4` (rows `1..7`); `waiters_final=0`,
  `prepared_final=0`. No silent sync ack: a canceled/terminated/timed-out
  wait emits the C WARNING, commits only locally, and the row reaches the
  standby only after resume; normal sync commits still wait for standby
  flush/release (RPO=0 acked invariant unchanged).
- **Commands / logs** (all under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`):
  `logs/build.log` (BUILD_RC=0), `logs/native-matrix-v2.log`,
  `logs/pgrust-matrix-oldart-v2.log`, `logs/pgrust-matrix-fixed.log`,
  `logs/pgrust-timeout-wakeup-oldart-8x.log`,
  `logs/pgrust-timeout-wakeup-fixed-8x.log`; scripts in `scripts/`; fresh
  artifact in `artifact/`. Cargo tests: `cargo test -p latch -p syncrep
  --lib --locked` 27 + 10 passed; `cargo check -p main_main --locked
  --offline` passed; `scripts/ci/verify-all.sh --lane security-ratchet`
  passed (also doc-paths/script-lint/script-dry-runs checked).
- **Remaining HA gaps:** no production HA/fencing/quorum/failover; this
  confirms pgrust matches C SyncRep interrupt/timeout semantics (including
  that `statement_timeout` cannot bound a normal sync commit — use
  `pg_cancel_backend`/`pg_terminate_backend`/connection close or clear
  `synchronous_standby_names`), single-host Linux arm64 evidence only, no
  x86_64/release/hosted CI or multi-host network partition/soak.

## W206 — external fencing provider hook + failure-detector/RTO/RPO SLA reporting (2026-12-28)

Improved code-level production-readiness seams in the existing **experimental
single-Docker-host** multi-container HA drill; still not production HA/multi-host
evidence. `scripts/replication/ha_multicontainer_drill.sh` adds:

- **External fencing provider hook:** `--fencing-command CMD` + `--fencing-timeout S`
  (1..120, default 10) replace built-in `docker stop` in the positive fencing
  phase and negative-C injected fence failure. Contract: command runs via
  `bash -c` with validated safe env identifiers `PGRUST_FENCE_NODE`,
  `PGRUST_FENCE_EPOCH`, `PGRUST_FENCE_TARGET`, `PGRUST_FENCE_TARGET_IP`,
  `PGRUST_FENCE_ROLE=old_primary`, `PGRUST_FENCE_REASON`; exit 0 within timeout
  means confirmed fence (still followed by bounded write-probe rejection),
  nonzero/timeout/missing command => fail-closed `FENCE_UNCONFIRMED`, no
  promotion. Raw command never logged/in report; stdout/stderr captured
  bounded (<=1024 B + truncation) and redacted; report adds `fencing_provider`
  (`container_stop`|`external_command`), `fencing_command_configured`,
  `fencing_kind`/`fencing_scope`, fence `provider/command_configured/
  timeout_seconds/result/timed_out/evidence_captured/durations_ms/
  output_excerpt` and negative-fence equivalents. Default with no
  `--fencing-command` preserves container_stop behavior. No built-in
  IPMI/cloud/STONITH provider, no consensus implementation, no multi-host
  validation (`stonith_proof=false`, `production_fencing=false`,
  `multi_host=false`, `consensus_simulation=true`).
- **Bounded failure detector + RTO/RPO/SLA:** `--probe-interval-ms`
  (50..10000, default 200), `--failure-threshold` (1..10 consecutive failed
  probes, default 1, bounded by `--timeout`), `--promote-timeout-ms`
  (100..600000, default derived from `--timeout`). Report records failure
  detected -> fence start/confirm -> promote -> first successful client
  write/read timestamps, `rto_rpo.rto_ms` (detected -> client success) alongside
  legacy `failover_rto_ms`, and `rto_rpo.rpo` (acked committed 2, acked lost 0,
  local-only row 902 excluded, unacked row 903 not committed, `rpo_rows_lost=0`).
  Optional `--sla-rto-ms N` / `--sla-rpo-rows N` produce `sla` PASS/FAIL/
  NOT_CONFIGURED checks that are **report-only** by default; `--enforce-sla`
  requires a threshold and aborts fail-closed (exit 1, status FAIL) when
  missed. These are operator lab thresholds, not production SLA claims.
- **Validator/tests/docs:** `experimental_report.py ha-multicontainer` validates
  the new optional fields and external-provider/SLA fail-closed rules while
  keeping legacy W193/W181 reports without W206 fields valid;
  `test_ha_multicontainer_report.py` now **24 tests** (17 -> 24, +7:
  legacy compatibility, external positive, failure-detector/RTO/RPO/SLA
  tamper and missing/malformed negatives, report-only FAIL accepted,
  enforced-FAIL PASS rejected); `test_replication_drills.sh` now **122
  passed/0 failed** (114 -> 122, +8); `bash -n` and shellcheck clean. Runbook
  and GOALS/README/verification-gaps updated with honest single-host scope.

**Live validation** (macOS arm64 + OrbStack Docker 29.8.2 linux/arm64, official
`postgres:18`, W186-fixed arm64 artifact tar SHA-256
`b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`; lease
2000ms/renew 200ms/failure-timeout 500ms/timeout 30s; no published host ports;
every run cleaned its own containers/network/5 volumes, leftovers 0/0/0):

1. External hook stub, positive fence confirmed + negative exit-1 injected
   failure: provider=external_command, command_configured=true, timeout_s=5,
   result=confirmed, exit=0, evidence_captured=true; output excerpt
   `fenced node=primary epoch=2 target=... password=[REDACTED] connection ok`
   (injected fake `SUPERSECRET`/`abc123` absent from report/logs); failure
   threshold 2/interval 100ms/promote timeout 15000ms; positive fence confirmed
   before `pg_promote=t`, timeline 1->2; `rto_ms=5711`,
   `failover_rto_ms=7708`, `rpo_rows_lost=0`; SLA limits 30000ms/0 rows PASS
   with `--enforce-sla`. Negative C target `*-injected-missing` external hook
   rc=1, timed_out=false, `unconfirmed_exit_rc_1` => `FENCE_UNCONFIRMED`, no
   promote, old primary alive, timeline unchanged, replication resumed;
   redacted excerpt `token=[REDACTED] ...`. Drill exit 0, validator PASS.
2. External hook, negative timeout mode (`W206_FENCE_NEG_TIMEOUT=1`,
   `--fencing-timeout 2`): positive confirmed (rto_ms=5774,
   failover_rto_ms=6504, rpo 0); negative C rc=124 timed_out=true
   `unconfirmed_timeout` => `FENCE_UNCONFIRMED`, no timeline bump, old primary
   alive; SLA report-only PASS. Drill exit 0, validator PASS.
3. Default `container_stop` regression: provider=container_stop,
   command_configured=false, timeout_s=5, action `docker stop --timeout 5
   container ...`, write probes rejected, timeline 1->2; rto_ms=5564,
   failover_rto_ms=6331, rpo_rows_lost=0; optional SLA rto limit 1ms =>
   `rto_check=FAIL`, `overall=FAIL`, `report_only=true`, drill status PASS
   (report-only). Drill exit 0, validator PASS.
4. Enforce-SLA fail-closed: default container_stop with rto limit 1ms and
   `--enforce-sla` -> exit 1 status FAIL with error `SLA enforcement failed
   (--enforce-sla): observed_rto_ms=5723 limit_rto_ms=1 (FAIL);
   observed_rpo_rows=0 limit_rpo_rows=0 (PASS)`, cleanup 0/0/0; validator exit 1
   refusing FAIL report.
5. Artifact note: `/w199-nbd-fixed/art` is the W168 arm64 artifact (postgres
   `f360a123...`), predating the W186 SyncRep lost-wakeup fix; it timed out in
   the existing `syncrep_timeout_semantics` iteration 5 (rc=124 3044ms >2500ms
   bound) before W206 negative/SynRep steps completed (log preserved as
   `w199-w168-artifact-syncrep-hang-stderr.log`); full runs used the W186-fixed
   artifact required by the existing W193 gate.

Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/`
(`README.md`, `env.txt`, stub scripts, `report-*.json`,
`drill-*-stdout/stderr.log`, `validator-*`, `sha256sums.txt`). No pgrust Rust
change needed. Remaining blockers: still single Docker host/local bridge;
no multi-host network/high-load validation, no built-in IPMI/cloud/power
STONITH provider integration or production consensus, no production failure
detector/autonomous HA manager; external hook is an operator-supplied
integration seam only; production multi-host RTO/RPO SLA still unverified/open.

## W220 — external fencing hook + failure-detector/RTO/RPO/SLA parity for experimental auto-failover and quorum drills (2026-12-28)

Brought the W206 operator-supplied external fencing hook and
failure-detector/RTO/RPO/SLA reporting seams to the other two experimental HA
drills. Still **single-host disposable witness/process-stop simulation**:
`production_supported=false`, `stonith_proof=false`, `production_fencing=false`,
`consensus_simulation=true` (auto-failover `automatic_fencing=true` only for
the exercised local process-stop/external hook path; quorum keeps
`automatic_failover=false`, `automatic_fencing=false`); not multi-host,
STONITH/out-of-band/storage fencing, production consensus/HA or production SLA.
No pgrust Rust change, no workflow/CI/verify-all edit.

- **`scripts/replication/ha_auto_failover_drill.sh`:** optional
  `--fencing-command CMD` + `--fencing-timeout S` (1..120, default 10) replace
  the built-in local SIGCONT+SIGKILL process-stop action in the positive fence
  and negative-C injected fence failure. Command runs via `bash -c` with
  validated safe env `PGRUST_FENCE_NODE`, `PGRUST_FENCE_EPOCH`,
  `PGRUST_FENCE_TARGET`, `PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE`,
  `PGRUST_FENCE_REASON`; exit 0 within timeout = confirmed fence (still
  followed by bounded post-fence write-probe rejection), nonzero/timeout/
  missing command => fail-closed `FENCE_UNCONFIRMED` with no promotion. Raw
  command is never logged/in report; stdout/stderr is captured in its own
  process group, bounded (<=1024 B + truncation) and redacted. Default with no
  hook preserves local process-stop behavior
  (`fencing_kind=fencing_provider=local_process_stop`,
  `fencing_command_configured=false`). Report adds `fencing_provider`,
  `fencing_command_configured`, `fencing_scope`, fence
  `provider/scope/command_configured/timeout_seconds/result/timed_out/
  evidence_captured/durations_ms/output_excerpt/exit_code` and negative-fence
  equivalents; failure_detection positive timestamps; `rto_rpo.rto_ms`
  (failure detected -> first successful client write/read row 904 on promoted
  primary), full phase timestamps, `rpo` (acked 2/lost 0/local-only 902
  excluded/unacked 0) alongside legacy `failover_rto_ms`; `sla` block with
  optional `--sla-rto-ms N` / `--sla-rpo-rows N` (PASS/FAIL/NOT_CONFIGURED,
  report-only default, `--enforce-sla` requires a threshold and aborts
  fail-closed exit 1/status FAIL when missed).
- **`scripts/replication/ha_quorum_drill.sh`:** same `--fencing-command` /
  `--fencing-timeout` contract replaces manual SIGSTOP in the positive fence
  and adds a new negative fence-unconfirmed refusal
  (`negative_fence_failure` / `negative_fence_unconfirmed_refusal` step:
  witness majority epoch 2 available but injected fence failure =>
  `FENCE_UNCONFIRMED`, no promote, standby in recovery, timeline unchanged, old
  primary alive, no dual-written rows). Default preserves manual SIGSTOP
  (`fencing_kind=fencing_provider=manual_sigstop`,
  `fencing_command_configured=false`). Report gains `fencing_provider`/
  `fencing_command_configured`/`fencing_scope`, `config`, `failure_detection`
  timings, `fence` provider/result/timed-out/evidence/output fields,
  `negative_fence_failure`, `rto_rpo` (`rto_ms` = failure detected -> row 904 on
  promoted primary; acked 2/lost 0/local-only 902 excluded/unacked 0; legacy
  `failover_rto_ms`), and `sla` report-only/enforce-fail block with same
  options. `automatic_failover=false`, `automatic_fencing=false` unchanged.
- **Validator/tests/docs:** `scripts/ci/experimental_report.py`
  (`ha-quorum`, `ha-auto-failover`) validates the W220 optional additions
  fail-closed (external-provider consistency, redacted bounded evidence,
  timeout/result/timed-out, negative fence refusal, failure-detector timing,
  RTO/RPO timestamp/definition/ordering/`rpo` consistency, SLA
  limits/checks/overall/enforce/report-only, rejects enforced-FAIL PASS) while
  keeping legacy reports without W220 fields valid. Python report tests:
  `test_ha_quorum_report.py` **20** (+7), `test_ha_auto_failover_report.py`
  **23** (+6), `test_ha_multicontainer_report.py` **24** unchanged — all pass;
  `test_replication_drills.sh` **136 passed/0 failed** (+14); `bash -n`,
  shellcheck, doc-paths, script-lint and security-ratchet checked. Runbook +
  GOALS/README/verification-gaps updated with explicit single-host/
  integration-seam caveats.

**Live validation** (macOS arm64 + OrbStack Docker 29.8.2 linux/arm64,
official `postgres:18 --network none`, reused W186-fixed arm64 artifact
`b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`, stub
`sigstop`s old-primary process by target port and emits fake
`password=SUPERSECRET...`/`secret=abc123`/`token=SUPERSECRET...` values to
exercise redaction; each drill ran as `postgres` with repo/artifact read-only;
no leftover containers/run dirs):

| Drill/run | Key observed result | Exit / validator |
|---|---|---|
| Auto-failover external hook exit-1 negative + enforce SLA | provider=`external_command`, command_configured=true, timeout_s=5, result=confirmed, exit=0, evidence_captured=true, excerpt `fenced node=primary epoch=2 target=old_primary:55502 password=[REDACTED] secret=[REDACTED] connection ok`; fake secrets absent from report/logs; negative C target `old_primary:55502-injected-missing` rc=1 timed_out=false `unconfirmed_exit_rc_1` => `FENCE_UNCONFIRMED`, no promote, old primary alive, timeline unchanged 1; fence before `pg_promote=t`, timeline 1->2; `rto_ms=3011`, `failover_rto_ms=4277`, `rpo_rows_lost=0`; SLA rto 60000ms/rpo 0 PASS with `--enforce-sla` | exit 0, validator PASS |
| Auto-failover external hook timeout negative (`--fencing-timeout 2`, stub sleeps 30s) | positive confirmed (`rto_ms=3005`, `failover_rto_ms=4260`, rpo 0); negative C rc=124 timed_out=true `unconfirmed_timeout` => `FENCE_UNCONFIRMED`, no timeline bump, old primary alive; SLA report-only PASS | exit 0, validator PASS |
| Auto-failover default local process-stop regression + report-only SLA fail (`--sla-rto-ms 1 --sla-rpo-rows 0`) | provider=kind=`local_process_stop`, command_configured=false, timeout_s=10, result=confirmed, exit=0, process-stop fence confirmed before promote, timeline 1->2; `rto_ms=1851`, `failover_rto_ms=3119`, rpo 0; `sla overall=FAIL rto_check=FAIL report_only=true enforce=false` accepted in PASS report | exit 0, validator PASS |
| Auto-failover `--enforce-sla` fail-closed (rto limit 1ms) | error `SLA enforcement failed (--enforce-sla): observed_rto_ms=1860 limit_rto_ms=1 (FAIL); observed_rpo_rows=0 limit_rpo_rows=0 (PASS)`, status FAIL exit 1, `rto_ms=1860`, rpo 0 | exit 1 (expected), validator exit 1 refuses FAIL report |
| Quorum external hook exit-1 negative + enforce SLA | provider=`external_command`, command_configured=true, timeout_s=5, result=confirmed, exit=0, evidence_captured=true, excerpt `fenced node=primary epoch=2 target=old_primary:55452 password=[REDACTED] secret=[REDACTED] connection ok`; negative fence-unconfirmed refusal rc=1 timed_out=false `unconfirmed_exit_rc_1` => `FENCE_UNCONFIRMED` with majority epoch 2 grant 2/3, no promote, standby in recovery, timeline 2 absent, old primary alive, no dual-write; positive fence confirmed before `pg_promote=t`, timeline 1->2; `rto_ms=4281`, `failover_rto_ms=4352`, rpo 0; SLA rto 120000ms/rpo 0 PASS with enforce | exit 0, validator PASS |
| Quorum external hook timeout negative (`--fencing-timeout 2`) | positive confirmed (`rto_ms=6446`, `failover_rto_ms=6526`, rpo 0); negative refusal rc=124 timed_out=true `unconfirmed_timeout` => `FENCE_UNCONFIRMED`, no timeline bump, old primary alive; SLA report-only PASS | exit 0, validator PASS |
| Quorum default manual SIGSTOP regression + report-only SLA fail (`--sla-rto-ms 1 --sla-rpo-rows 0`) | provider=kind=`manual_sigstop`, command_configured=false, timeout_s=10, result=confirmed, exit=0, SIGSTOP fence before promote, timeline 1->2; `rto_ms=4423`, `failover_rto_ms=4519`, rpo 0; `sla overall=FAIL rto_check=FAIL report_only=true` accepted in PASS report | exit 0, validator PASS |
| Quorum `--enforce-sla` fail-closed (rto limit 1ms) | error `SLA enforcement failed (--enforce-sla): observed_rto_ms=4586 limit_rto_ms=1 (FAIL); observed_rpo_rows=0 limit_rpo_rows=0 (PASS)`, status FAIL exit 1 | exit 1 (expected), validator exit 1 refuses FAIL report |

Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/`
(`README.md`, `env.txt`, `w220-fence-stub.sh`, `report-*.json`,
`drill-*-stdout/stderr.log`, `validator-*-summary.txt`/`stderr.txt`,
`fence-invocations*.log`, `sha256sums.txt`). **Remaining caveats:** still
single-host experimental witness/process-stop simulation, not multi-host,
STONITH/out-of-band/storage fencing, production consensus/HA manager or
production RTO/RPO SLA; the external hook is an operator-supplied integration
seam only (no built-in IPMI/cloud/power provider); quorum remains manual
(`automatic_failover=false`, `automatic_fencing=false`); production multi-host
failure detection/fencing/consensus/SLA and x86_64/hosted CI remain open.

## W193 — SyncRep timeout/cancel semantics as repeatable multi-container HA drill gate (2026-12-24)

Date: 2026-12-24. Host: macOS arm64 + Docker (linux/arm64, local `postgres:18` image, `psql 18.7`). Worktree branch `swarm/w193-syncrep-timeout-drill` based on main `371177bf51` (includes W186 `b22619a35f`); no pgrust Rust code changed. Fresh W186 Linux arm64 dist artifact tarball SHA-256 `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662` (`postgres` SHA-256 `c574af7fa7787aecd9fd0c0925f58c4c7847d279526d27240fb7148b007d99e7`). Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`.

- **Repeatable gate stage:** `scripts/replication/ha_multicontainer_drill.sh` now
  runs a tenth `syncrep_timeout_semantics` stage after rejoin and the negative
  B/C scenarios (network already restored and sync standby streaming). It
  prepares 6 two-phase transactions on the current primary while the sync
  standby is connected (one normal prepared txn + `5x` prepared transactions
  each with 8000 `SAVEPOINT`/`RELEASE SAVEPOINT` pairs), disconnects the
  standby container (`docker network disconnect`) so SyncRep waits block, runs
  a bounded C-contract matrix, reconnects the standby (`--alias primary`),
  waits for sync reattachment/row catch-up, verifies checksums and a healthy
  post-resume sync commit row 930, and cleans up. Every COMMIT PREPARED and
  cancel/terminate client runs under a `timeout` guard (4s/3s/30s); the stage
  fails closed on any hang, missing C warning/DETAIL, prepared leftover,
  queued waiter, silent ack, or checksum mismatch.
- **C-contract matrix observed (native PG18.7 reference from W186; fixed pgrust
  artifact; all rows 920..929 local-only on primary and absent on the
  partitioned standby before resume):**
  - Normal sync commit row 920 with `SET statement_timeout='500ms'; SET
    synchronous_commit=on; INSERT ...`: timeout ignored before commit (C
    `finish_xact_command`), stayed blocked on `SyncRep` `observed_ms=1366`
    (`> 1.2s`), `alive_after_1200ms=true`,
    `row_committed_before_release=false`; released via `pg_cancel_backend`
    `rc=0` in 53ms with the C WARNING `canceling wait for synchronous
    replication due to user request` + DETAIL + local commit.
  - `COMMIT PREPARED` row 921 with `statement_timeout='500ms'`: `rc=0`
    `elapsed_ms=571`, C WARNING + DETAIL + `COMMIT PREPARED`, prepared state
    consumed (`prepared_left=0`, waiters 0), local commit.
  - Big `COMMIT PREPARED` rows 922..926 (`8000` savepoints,
    `statement_timeout='1ms'`, repeated N=5): all `rc=0`, all emitted C
    WARNING + DETAIL + `COMMIT PREPARED`, prompt durations `51..58 ms`
    (`duration_min_ms=51`, `duration_max_ms=58`), `hang_detected=false`,
    `waiters_final=0`, `prepared_final=0`, all 5 rows committed locally.
  - `pg_cancel_backend` row 927: `wait_event=SyncRep`, `rc=0`
    `elapsed_ms=63`, C WARNING + DETAIL + local commit.
  - `pg_terminate_backend` row 928: `wait_event=SyncRep`, `rc=2`
    `elapsed_ms=55`, C WARNING `canceling the wait for synchronous
    replication and terminating connection due to administrator command` +
    DETAIL + connection lost, local commit, `backend_gone=true`.
  - Client disconnect row 929: killed client psql inside primary container;
    backend remained `wait_event=SyncRep` (`backend_still_waiting=true`) and
    committed/replicated only after standby resume
    (`replicated_after_resume=true`).
  - Before resume: `primary_rows_before_resume=9` (920..928),
    `standby_rows_before_resume=0`; no silent sync ack. After reconnect: sync
    standby reattached, rows 920..929 replicated, waiters drained, healthy sync
    row 930 committed/replicated (`post_resume_sync_ok=true`), rows 920..929
    checksum `10:fe4fcb72b2919deb7363f0e79e544b4e`, full-table checksum
    `18:797825775d54c5b453bf260c8d792a04` identical primary=standby,
    `waiters_final=0`, `prepared_final=0`.
- **Report/validator/tests:** report adds top-level `syncrep_timeout` block
  (`status`, `standby_partitioned`, `c_contract_verified`,
  `statement_timeout_commit_ignored`, `normal_sync_commit`,
  `commit_prepared` iterations/big_savepoints/durations/waiters_final/
  prepared_final/normal_500ms, `cancel`, `terminate`, `client_disconnect`,
  pre-resume row counts, restored/replication_resumed/post_resume_sync,
  rows_checksum/primary_checksum/standby_checksum/checksums_match,
  waiters_final/prepared_final, `no_silent_sync_ack`). Strict fail-closed
  `scripts/ci/experimental_report.py ha-multicontainer` validation requires
  the block and rejects hang/missing warning/nonzero waiters/prepared
  leftovers/silent ack/checksum mismatch; old W181 reports lacking
  `syncrep_timeout` are intentionally rejected (drill/report schema is
  strict; synthetic fixture updated). Tests: `test_ha_multicontainer_report.py`
  17 Python tests (+2), `test_replication_drills.sh` 114 passed/0 failed (+7),
  `verify-all.sh` lane comments updated; no `.github/workflows` changes.
- **Live full drill result:** `ha_multicontainer_drill.sh
  --experimental-ha-multicontainer` on the W186 artifact PASS exit 0 in 32s
  with all previous steps (initial lease, cluster sync acked, healthy
  renewals, positive partition/fence/promote, client retry, rejoin, negative
  B/C) plus `syncrep_timeout_semantics` PASS (6s); report validator PASS;
  default cleanup removed containers/network/5 volumes (leftovers 0/0/0, no
  host ports). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`
  (`report.json`, `drill-stdout.log`, `drill-stderr.log`,
  `validator-summary.txt`, `validator-stderr.txt`, `README.md`).
- **Remaining gaps:** same single Docker host/local bridge and single-host lab
  scope as W181/W186; no x86_64/release/hosted CI or production HA; normal
  synchronous commits still cannot be bounded by `statement_timeout` (C
  semantics: use cancel/terminate/clear `synchronous_standby_names`).

## W245 real 3-VPS multi-host HA/fencing/rejoin lab (2026-12-29)

- **Environment:** three dedicated KVM x86_64 VPS (Ubuntu 22.04/24.04; aliases
  VPS1/VPS2/VPS3, public SSH 22 used only as out-of-band management) with a
  fresh x86_64 pgrust artifact built locally from current main `2e28f540c6`
  (`dist` profile, `main_main/full`, max GLIBC 2.34; `postgres` SHA-256
  `826de9edf7dbffa989c1128a09e6647e2312d2d3fe505434dd9a87fbb11d93e6`,
  `initdb` `c383ba03...`, `psql` `31845c64...`, `pg_checksums` `a1776c8a...`,
  `pg_controldata` `7fe82a14...`, `pg_waldump` `b2d26e97...`) uploaded to
  `/opt/pgrust-lab`; official PostgreSQL 18.7 client tools
  (`pg_basebackup`/`pg_verifybackup`/`psql`) installed; pgrust runs as
  unprivileged `pgrustlab`. TLS 1.3 self-signed CA/server cert (SANs for all
  three hosts + localhost/127.0.0.1) and SCRAM-SHA-256 roles `repl`/`app`;
  `hostssl ... scram-sha-256`, `hostnossl ... reject`; high ports
  56432/56440 restricted to peer addresses; all temporary firewall rules,
  witness processes, data dirs, and copied SSH key were removed afterward.
- **Topology:** VPS1 pgrust primary + witness1; VPS2 synchronous pgrust
  standby + witness2; VPS3 coordinator/client + witness3 (three independent
  Perl `quorum_witness.pl` TCP voters across hosts; simplified simulation, not
  consensus).
- **Observed PASS sequence:** baseline `vps2|streaming|quorum|1`, timeline 1,
  acked rows 900/901 md5 `aadcda34a1d70607ee6d582eab6c26a4`, epoch 1 grant 3/3;
  real iptables partition of VPS1 data/witness ports 56432/56440 against peers
  -> coordinator SQL probe timeout (`timeout expired`), witness1 unreachable,
  witnesses W2+W3 grant epoch 2 to standby 2/3 majority; isolated old primary
  local-only row 902 via `synchronous_commit=local` committed, synchronous
  write 903 with `statement_timeout=1500ms` timed out at client (rc124) with
  row absent (no silent ack); negative unreachable fence hook rc255 =>
  `FENCE_UNCONFIRMED`, standby stayed recovery=true/timeline 1, no promote;
  positive real remote process fence from VPS3 over SSH killed VPS1 pgrust
  (`FENCE_CONFIRMED`, no process/psql probe failed) and **only then**
  `pg_promote(true,60)` on VPS2 -> recovery=false, post-promotion checkpoint
  **timeline 2**, cleared `synchronous_standby_names`, acked rows 900/901
  preserved (RPO acked lost 0; 902/903 excluded); TLS/SCRAM client retry from
  VPS3 committed row 904 (operator-in-the-loop partition->client write
  observation **57.23 s**, includes manual detection/fence sequence; not SLA);
  partition restored, witness epoch 2 reconciled 3/3, stale epoch 1 refused
  3/3; NO_MAJORITY after stopping W2/W3: only W1 granted term 3 (1/3, majority
  false); VPS1 rebuilt from promoted VPS2 via official PG18 `pg_basebackup`
  over TLS/SCRAM, started standby (recovery=true/timeline 2), VPS2
  `synchronous_standby_names='ANY 1 (vps1)'` yielded
  `vps1|streaming|quorum|1`, new sync rows 905/906 replicated, both nodes 5
  rows md5 `b1c06468bf313b01fd07b4162bd5da41` ids `900,901,904,905,906`;
  offline stopped `pg_checksums --check` on both: 954 files / 2882 blocks,
  **0 bad checksums**. Structured report in
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w245-vps-multihost/evidence/`.
- **Honest limits:** this is real multi-host/network separation on three public
  KVM VPS, but still experimental: simplified Perl witness quorum (no
  Raft/Paxos/Byzantine consensus), remote SSH process kill fencing (not
  STONITH/hardware/cloud power fence), management SSH network not partitioned,
  small deterministic fixture, no high load/24-72h soak on HA cluster, no
  multi-region/latency/DNS/service switch/p99/RTO-RPO SLA, no real power
  loss/VM reset, no hosted CI. pgrust HA remains `production_supported=false`;
  native PostgreSQL 18 remains source of truth.


## Related documents

- `docs/runbooks/replication-failover.md`
- `docs/production/live-verification.md` (W22 live smoke harness; replication
  was out of scope there)
- `docs/production/GOALS.md` (G3)
