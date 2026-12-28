# Experimental pgrust PITR/basebackup live results (W43)

Status: W43 deliverable plus W111 self-restore, W116 repeatable-mode, W119
concurrent-writer/columnar, W126 extra-database/DDL/by-reference, W141
multi-promotion timeline-history/archive-corruption, W143
extension/large-object/long-transaction/tablespace, W146 full-feature
library-backed-extension, W149 WALGEN wiring, W153 current-tree
full-feature-extension/workflow, and W155 WALGEN publish fault-injection/
offline-repair addenda (2026-12-22/23). Live Linux **aarch64**
container attempt of the gated experimental pgrust PITR/basebackup path in
`scripts/ops/pitr_drill.sh --source-flavor pgrust --experimental-pgrust`,
using the W42 fast-profile pgrust binaries
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/`) as the source
and official PostgreSQL 18.7 tools as backup/verify client and disposable
restore target. W111 (below) extends the same script with an explicit pgrust
restore target and records one experimental pgrust self-restore drill; W116
adds the repeatable `self-pitr` harness mode and negatives; W119 adds
concurrent-writer-during-basebackup and `pgrcolumnar`-table scenarios. These
likewise are not production evidence.

Result after one minimal harness-only fix to `scripts/ops/pitr_drill.sh`:
**PASS** for the experimental cross-check on this single Linux build/host. This
is **not** production PITR evidence. pgrust remains `v0.4-beta`, is not
recommended as a production primary, and pgrust-side PITR/restore tooling is
still absent/unvalidated; native PostgreSQL 18 remains the source of truth and
supported PITR path. No Rust source was changed, and the experimental gate
default is unchanged (without `--experimental-pgrust`, `--source-flavor pgrust`
still exits 3).

**W111 addendum (2026-12-22):** extending `pitr_drill.sh` with
`--target-flavor pgrust --target-pg-bin DIR` and running the live Linux
aarch64 drill with pgrust as the restore target **PASSED** (fresh basebackup
to `--target-time now`, reused basebackup to `--target-lsn`, small table; one
corrupted-archive negative test failed as intended and one early-target
assertion failed as intended). See the W111 section below. This is still a
single experimental artifact/run, not production PITR readiness.

## Environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T05:13Z–05:15Z |
| Docker host | macOS 27.2.1 arm64, Docker 29.8.2 |
| Container | `postgres:18` image (Debian GNU/Linux 13 trixie, glibc 2.41), arm64, non-root `postgres` (uid 999) |
| Container kernel | `Linux 4132489a9aac 7.2.12-orbstack-00394-gbecdd6130068 #1 SMP PREEMPT ... aarch64 GNU/Linux` |
| pgrust binary | `/art/postgres`, `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, SHA-256 `0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038` (fast-profile artifact built in `rust:1.96-bookworm`) |
| pgrust initdb / psql | `initdb (pgrust) 18.6`, `psql (PostgreSQL) 18.6 (pgrust)` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin`: `pg_basebackup`, `pg_verifybackup`, `postgres`, `psql` all 18.7 (Debian 18.7-1.pgdg13+5) |
| Repository base | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w43-ops-crash-pitr`, branch `swarm/w43-ops-crash-pitr`, base `d854ef69ff` |
| pgrust source settings | `wal_level=logical`, `archive_mode=on`, `archive_command='cp %p /tmp/w43-pitr/wal/%f'`, `archive_timeout=0`, `max_wal_senders=10`, `shared_buffers=16MB`, `listen_addresses=127.0.0.1`, port `55453`, private socket dir `/tmp/w43-pitr/socket`, UTF8, trust auth |
| Restore target settings | native PostgreSQL 18.7 disposable cluster on port `55433`, unix socket only (`listen_addresses=''`), `recovery_target_action='promote'`, generated `restore_command` reading the read-only archive |
| Runtime baseline | `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `-c io_method=sync -c max_stack_depth=60000`, `-c shared_buffers=16MB` |

The pgrust source reported:

```text
version:   PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit
wal_level: logical
archive_mode: on
archive_command: cp %p /tmp/w43-pitr/wal/%f
max_worker_processes: 16
max_wal_senders: 10
max_prepared_transactions: 0
max_locks_per_transaction: 64
max_connections: 100
```

## Source setup and exact commands

Container (mounted read-only artifacts and repo; all state under `/tmp`):

```bash
docker run -d --name w43-ops --user postgres:postgres -e HOME=/tmp \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile:/art:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w43-ops-crash-pitr:/repo:ro \
  -w /tmp postgres:18 sleep infinity

docker exec w43-ops bash -c '
  mkdir -p /tmp/w43-pitr/socket /tmp/w43-pitr/wal
  ulimit -s 65520
  PGRUST_PGSHAREDIR=/art/share PGRUST_TZDIR=/art/share/timezone \
    /art/initdb -D /tmp/w43-pitr/data --no-locale --encoding UTF8 -U postgres -A trust
  cat >> /tmp/w43-pitr/data/postgresql.conf <<EOF
listen_addresses = '\''127.0.0.1'\''
port = 55453
unix_socket_directories = '\''/tmp/w43-pitr/socket'\''
wal_level = logical
archive_mode = on
archive_command = '\''cp %p /tmp/w43-pitr/wal/%f'\''
archive_timeout = 0
max_wal_senders = 10
shared_buffers = 16MB
EOF
'
# Started the pgrust source with RUST_MIN_STACK=33554432, ulimit -s 65520,
# PGRUST_PGSHAREDIR=/art/share, PGRUST_TZDIR=/art/share/timezone,
# /art/postgres -D /tmp/w43-pitr/data -c io_method=sync -c max_stack_depth=60000 ...
```

Seeded source table and checked archiving:

```sql
CREATE TABLE w43_pitr(id int primary key, note text);
INSERT INTO w43_pitr VALUES (1, 'seed-row-before-basebackup');
SELECT pg_switch_wal();   -- returned 0/179F5F0; /tmp/w43-pitr/wal/000000010000000000000001 appeared
```

Gate behavior (no experimental flag):

```bash
docker exec w43-ops bash -c '
  bash /repo/scripts/ops/pitr_drill.sh \
    --source-flavor pgrust --pg-bin /usr/lib/postgresql/18/bin \
    --source-host 127.0.0.1 --source-port 55453 --source-user postgres --source-db postgres \
    --wal-archive /tmp/w43-pitr/wal --target-time now --switch-wal \
    --after-backup-sql "SELECT 1" --verify-sql "SELECT true" --port 55433
  echo gate_rc=$?
'
```

```text
pitr_drill.sh: error: pgrust-specific basebackup/PITR is gated: pgrust release tarballs do not ship pg_basebackup/pg_verifybackup/pg_ctl, and pgrust basebackup/recovery is not production-validated yet.
pitr_drill.sh:        Use the native PostgreSQL 18 reference drill (--source-flavor native, default), or pass --source-flavor pgrust --experimental-pgrust to run the experimental cross-check against a native PG18 disposable target.
pitr_drill.sh:        See docs/runbooks/backup-restore-pitr.md.
gate_rc=3
```

Dry run with explicit experimental acknowledgement:

```bash
bash /repo/scripts/ops/pitr_drill.sh \
  --source-flavor pgrust --experimental-pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55453 --source-user postgres --source-db postgres \
  --wal-archive /tmp/w43-pitr/wal \
  --target-time now --switch-wal \
  --after-backup-sql "INSERT INTO w43_pitr VALUES (2, 'after-basebackup')" \
  --table w43_pitr --expect-rows w43_pitr=2 \
  --verify-sql "SELECT count(*) = 2 FROM w43_pitr" \
  --port 55433 --dry-run
# exit 0
```

```text
pitr_drill.sh: dry-run: validation OK
pitr_drill.sh: dry-run: source=pgrust 127.0.0.1:55453/postgres user=postgres wal_level=logical archive_mode=on
pitr_drill.sh: dry-run: would run pg_basebackup -X stream into a disposable data dir
pitr_drill.sh: dry-run: wal_archive=/tmp/w43-pitr/wal
pitr_drill.sh: dry-run: target_time=now
pitr_drill.sh: dry-run: would run 1 --after-backup-sql statement(s) on source
pitr_drill.sh: dry-run: would call pg_switch_wal() and wait up to 60s for archiving
pitr_drill.sh: dry-run: would start disposable PostgreSQL 18 on port 55433, recover, verify in database 'postgres', then clean up
```

## First full attempt — blocked by recovery parameter default mismatch

Command (same as the passing run below, with `--keep`):

```bash
bash /repo/scripts/ops/pitr_drill.sh \
  --source-flavor pgrust --experimental-pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55453 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/w43-pitr/wal \
  --after-backup-sql "INSERT INTO w43_pitr VALUES (2, 'after-basebackup')" \
  --switch-wal --archive-wait 20 --target-time now \
  --table w43_pitr --expect-rows w43_pitr=2 \
  --verify-sql "SELECT count(*) = 2 FROM w43_pitr" \
  --port 55433 --timeout 60 --keep
```

Result: **exit 1** at restore target startup, after all pgrust backup/archive
steps had already succeeded:

```text
pitr_drill.sh: running pg_basebackup from 127.0.0.1:55453 (streaming WAL)
pitr_drill.sh: pg_basebackup complete in 0s
pitr_drill.sh: verifying base backup with pg_verifybackup
pitr_drill.sh: pg_verifybackup OK
pitr_drill.sh: executed --after-backup-sql #1 on source
pitr_drill.sh: captured --target-time now as 2026-12-22 05:13:23.735139+00 (source clock)
pitr_drill.sh: wrote post-target marker transaction on source so recovery can stop at captured time
pitr_drill.sh: archived WAL segment 000000010000000000000004 is present in /tmp/w43-pitr/wal
pitr_drill.sh: starting disposable PostgreSQL 18 recovery on port 55433 (unix socket only)
2026-12-22 05:13:24.772 UTC [4762] LOG:  database system was interrupted; last known up at 2026-12-22 05:13:23 UTC
2026-12-22 05:13:25.189 UTC [4762] LOG:  starting backup recovery with redo LSN 0/3000028, checkpoint LSN 0/3000080, on timeline ID 1
2026-12-22 05:13:25.190 UTC [4762] LOG:  restored log file "000000010000000000000003" from archive
2026-12-22 05:13:25.192 UTC [4762] LOG:  starting point-in-time recovery to 2026-12-22 05:13:23.735139+00
2026-12-22 05:13:25.193 UTC [4762] FATAL:  recovery aborted because of insufficient parameter settings
2026-12-22 05:13:25.193 UTC [4762] DETAIL:  max_worker_processes = 8 is a lower setting than on the primary server, where its value is 16.
2026-12-22 05:13:25.193 UTC [4762] HINT:  You can restart the server after making the necessary configuration changes.
pitr_drill.sh: error: disposable recovery failed or did not reach target within 60s (see PostgreSQL log above)
```

Cause: the base backup copied the pgrust-initialized `postgresql.conf`, which
leaves `max_worker_processes` commented (the sample text shows the upstream
value `#max_worker_processes = 8`). pgrust's actual default is 16, while the
native PostgreSQL 18.7 target's compiled default is 8. PostgreSQL recovery
aborts when target parameters are below the primary's recorded values.

Manual confirmation on the preserved disposable copy: appending
`max_worker_processes = 16` and starting the same native PG18 target recovered
successfully:

```text
LOG:  starting point-in-time recovery to 2026-12-22 05:13:23.735139+00
LOG:  redo starts at 0/3000028
LOG:  restored log file "000000010000000000000004" from archive
LOG:  recovery stopping before commit of transaction 755, time 2026-12-22 05:13:23.738287+00
LOG:  selected new timeline ID: 2
LOG:  archive recovery complete
LOG:  database system is ready to accept connections
# query: f | PostgreSQL 18.7 ... | 2 rows (seed + after-backup; marker transaction excluded)
```

## Harness fix in `scripts/ops/pitr_drill.sh`

Minimal, harness-only fix (no Rust/product code, no gate/default change):

- Source metadata now also reads `current_setting()` for `max_connections`,
  `max_worker_processes`, `max_wal_senders`, `max_prepared_transactions`, and
  `max_locks_per_transaction`; each value is validated as a non-negative
  integer.
- The disposable recovery configuration appended to the copied
  `postgresql.conf` now pins those five settings to the source's values after
  any copied settings, because PostgreSQL recovery requires the target's values
  to be at least the primary's.

Generated recovery settings excerpt (from the passing run):

```conf
# --- pitr_drill.sh recovery settings (disposable copy) ---
restore_command = '''/tmp/pgrust-pitr-drill.vgPeeV/restore_wal.sh'' %f %p'
recovery_target_time = '2026-12-22 05:14:33.657212+00'
recovery_target_action = 'promote'
recovery_target_inclusive = on
archive_mode = off
max_connections = 100
max_worker_processes = 16
max_wal_senders = 10
max_prepared_transactions = 0
max_locks_per_transaction = 64
```

Validation of the edited script:

```text
bash -n scripts/ops/pitr_drill.sh        # OK
shellcheck scripts/ops/pitr_drill.sh     # exit 0, no findings (ShellCheck 0.12.0)
scripts/ops/pitr_drill.sh --help         # exit 0
```

## Passing experimental pgrust run

Same command as the first attempt (with source table reset to the single seed
row before this run):

```bash
bash /repo/scripts/ops/pitr_drill.sh \
  --source-flavor pgrust --experimental-pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55453 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/w43-pitr/wal \
  --after-backup-sql "INSERT INTO w43_pitr VALUES (2, 'after-basebackup')" \
  --switch-wal --archive-wait 20 --target-time now \
  --table w43_pitr --expect-rows w43_pitr=2 \
  --verify-sql "SELECT count(*) = 2 FROM w43_pitr" \
  --port 55433 --timeout 60 --keep
# exit 0
```

```text
pitr_drill.sh: warning: experimental pgrust source path enabled: pgrust basebackup/PITR is not production-validated; restore target is a native PostgreSQL 18 disposable cluster
pitr_drill.sh: running pg_basebackup from 127.0.0.1:55453 (streaming WAL)
pitr_drill.sh: pg_basebackup complete in 1s
pitr_drill.sh: verifying base backup with pg_verifybackup
pitr_drill.sh: pg_verifybackup OK
pitr_drill.sh: executed --after-backup-sql #1 on source
pitr_drill.sh: captured --target-time now as 2026-12-22 05:14:33.657212+00 (source clock)
pitr_drill.sh: wrote post-target marker transaction on source so recovery can stop at captured time
pitr_drill.sh: archived WAL segment 000000010000000000000007 is present in /tmp/w43-pitr/wal
pitr_drill.sh: starting disposable PostgreSQL 18 recovery on port 55433 (unix socket only)
pitr_drill.sh: recovery promoted after 1s (pg_is_in_recovery=false)
pitr_drill.sh: table w43_pitr: rows=2 (expected OK)
pitr_drill.sh: --verify-sql #1: OK
pitr_drill.sh: recovered_server=PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5) on aarch64-unknown-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
pitr_drill.sh: PITR_DRILL_OK source_flavor=pgrust source=127.0.0.1:55453/postgres basebackup=fresh target=time:2026-12-22 05:14:33.657212+00 verify_db=postgres tables=1 verify_sql=1 recovery_seconds=1 total_seconds=1
```

`pg_verifybackup` log:

```text
backup successfully verified
```

Recovered native PostgreSQL 18.7 target log (kept run directory):

```text
LOG:  starting backup recovery with redo LSN 0/6000028, checkpoint LSN 0/6000080, on timeline ID 1
LOG:  restored log file "000000010000000000000006" from archive
LOG:  starting point-in-time recovery to 2026-12-22 05:14:33.657212+00
LOG:  redo starts at 0/6000028
LOG:  restored log file "000000010000000000000007" from archive
LOG:  completed backup recovery with redo LSN 0/6000028 and end LSN 0/6000120
LOG:  consistent recovery state reached at 0/6000120
LOG:  database system is ready to accept read-only connections
LOG:  recovery stopping before commit of transaction 769, time 2026-12-22 05:14:33.660855+00
LOG:  redo done at 0/7009F18 ...
LOG:  last completed transaction was at log time 2026-12-22 05:14:33.652587+00
LOG:  selected new timeline ID: 2
LOG:  archive recovery complete
LOG:  database system is ready to accept connections
LOG:  received fast shutdown request
LOG:  database system is shut down
```

The archive directory contained the streamed/archived 16 MiB WAL segments
`000000010000000000000001` … `000000010000000000000007` plus the backup history
file `000000010000000000000003.00000028.backup` written by pgrust's archiver.
The recovered cluster contained exactly the 2 expected rows (pre-backup seed +
post-backup insert); the post-target marker transaction was not replayed.
The disposable target server was stopped and cleaned up by the script.

### Native PG18 reference sanity check after the harness fix

To check the harness change did not regress the supported native path, a
disposable native PostgreSQL 18.7 source was run on port 55454 with the same
`wal_level=logical`/`archive_mode=on` archive setup and a small table
`w43_pitr_native`, then the same script with default native flavor:

```bash
bash /repo/scripts/ops/pitr_drill.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55454 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/w43-native/wal \
  --after-backup-sql "INSERT INTO w43_pitr_native VALUES (2, 'native-after-backup')" \
  --switch-wal --archive-wait 20 --target-time now \
  --table w43_pitr_native --expect-rows w43_pitr_native=2 \
  --verify-sql "SELECT count(*) = 2 FROM w43_pitr_native" \
  --port 55434 --timeout 60 --keep
# exit 0
```

```text
pitr_drill.sh: pg_verifybackup OK
pitr_drill.sh: recovery promoted after 2s (pg_is_in_recovery=false)
pitr_drill.sh: table w43_pitr_native: rows=2 (expected OK)
pitr_drill.sh: --verify-sql #1: OK
pitr_drill.sh: PITR_DRILL_OK source_flavor=native source=127.0.0.1:55454/postgres basebackup=fresh target=time:2026-12-22 05:14:57.990488+00 verify_db=postgres tables=1 verify_sql=1 recovery_seconds=2 total_seconds=2
```

## Bugs and observations

- **Harness bug found and fixed:** `pitr_drill.sh` did not propagate the
  source's required recovery minimum parameters into the disposable target
  configuration. This fails whenever the target's compiled/config default is
  lower than the source's recorded value, as here for pgrust
  `max_worker_processes=16` vs native PG18 default `8`. Fixed in
  `scripts/ops/pitr_drill.sh` as described above; native check still passes.
- **Product/config observation (not changed in W43):** the pgrust-initialized
  `postgresql.conf` sample comments show `#max_worker_processes = 8`, while the
  running pgrust server reports 16. This default/sample drift is worth a
  compatibility-matrix/config-sample follow-up; the harness fix is defensive
  for any source flavor, but pgrust's compiled defaults still differ from
  native PG18.
- No pgrust crash, archive error, or data mismatch was observed during the
  passing run. pgrust source startup emits informational lines (cost profile,
  `global allocator: hearth`, `gravity` catalog/cache warming, `io_uring ...
  falling back to posix_fadvise readahead`, memory watchdog) with no errors.
- The source was mutated only by the drill's documented options
  (`--after-backup-sql`, marker transaction for `--target-time now`, and
  `--switch-wal`).

## What is proven vs still NEEDS-VERIFICATION

### Proven on this build/container (experimental cross-check)

- pgrust supports `wal_level=logical`, `archive_mode=on`, and a shell
  `archive_command`; completed WAL segments (and a `.backup` history file) were
  archived locally, and `pg_switch_wal()` worked.
- Official PG18.7 `pg_basebackup -X stream -c fast` against a pgrust 0.4-beta
  source completed, and official `pg_verifybackup` verified the produced plain
  base backup and `backup_manifest` (`backup successfully verified`).
- Post-backup DML on pgrust was captured in basebackup/WAL; a native PG18.7
  disposable target restored from that pgrust base backup plus the pgrust WAL
  archive to the captured `--target-time now`, stopped before the post-target
  marker transaction, promoted to a new timeline (`timeline ID: 2`), and served
  the expected 2 rows with passing `--table`/`--expect-rows` and `--verify-sql`
  assertions (`recovery_seconds=1`, `total_seconds=1`).
- The pgrust gate without `--experimental-pgrust` still exits 3; `--dry-run`
  validates source/tools/archive without mutating or starting the target.
- The `pitr_drill.sh` harness fix passes both the experimental pgrust run and a
  native PG18 reference drill.

### Still NEEDS-VERIFICATION / not proven

- **Production PITR on pgrust:** W43 was a single experimental cross-check
  restoring into native PG18. W111 (below) validated a single small-table
  experimental pgrust self-restore (`--target-flavor pgrust`) on one Linux
  arm64 artifact, including `--target-time now`, `--target-lsn` with a reused
  base backup, and a corrupted WAL segment negative test. This is still not
  production PITR evidence: pgrust is not a validated PITR primary and ships
  no `pg_basebackup`/`pg_verifybackup`/`pg_ctl`/`pg_restore`; scale,
  concurrent writes, columnar, archive failure, offsite/encryption, and
  scheduled drills remain open. Production PITR remains native PostgreSQL 18.
- **PITR variants not exercised:** W111 exercised `--target-lsn` on pgrust,
  reuse of an existing `--basebackup` directory, and a target before the
  backup checkpoint (recovery promoted to base-backup state; assertions
  caught the missing post-backup row). Still unexercised: multiple target
  points, multiple promotions/timeline-history restores, and
  `archive_timeout`-driven archiving.
- **Scale/workload/edge data:** concurrent writes during basebackup, large
  databases, multiple tables/databases/tablespaces/extensions, large objects,
  `pgrcolumnar` tables, sequences, DDL during backup, and long-running
  transactions were not tested. Only a tiny heap table with a primary key was
  used.
- **Archive failure and corruption:** W111 tested a corrupted archived WAL
  segment (recovery failed with FATAL and nonzero exit). Still untested:
  failed `archive_command`, missing/partial WAL segments, archive
  retention/pruning, disk full (`ENOSPC`), I/O errors (`EIO`), fsync failure,
  and power loss.
- **Operational concerns:** offsite/encrypted archive copies, archive backlog
  monitoring, restore to production hardware, RTO/RPO policy sign-off, and
  repeatable scheduled drills remain open.
- **Platform/build/CI coverage:** one Linux arm64 fast-profile artifact in one
  container; release/full-feature build, x86_64, CI wiring, and repeated runs
  remain unverified.

## W111 addendum — pgrust self-restore target live results (2026-12-22)

Status: W111 live Linux **aarch64** container drill of the extended
`scripts/ops/pitr_drill.sh` with **pgrust as both source and restore target**
(`--source-flavor pgrust --target-flavor pgrust --target-pg-bin /art`), using
the W101 current fast-profile artifact (`w101-current/bin`, built from
`4fc1e7f8a9`) and official PostgreSQL 18.7 tools for `pg_basebackup`,
`pg_verifybackup`, `psql`, and source checks. Result: **PASS** for fresh
basebackup to `--target-time now`, reused basebackup to `--target-lsn`, and a
native PG18 default-target regression run; negative corrupted-archive and
early-target runs failed as intended. **No pgrust Rust source change was
required**; the blocker was harness capability, not pgrust recovery code. This
is one experimental artifact/run on a tiny heap table, not production PITR
evidence; pgrust remains `v0.4-beta` and is not recommended as a production
primary.

### Environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T18:00Z–18:02Z |
| Docker host / container | Docker `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie), non-root `postgres`; Linux `5b29c110e3b8 7.2.12-orbstack-00394-gbecdd6130068` aarch64 |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin` mounted read-only at `/art` (`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`) |
| Artifact hashes | `postgres` `6e307ae1eb382f15959433c2ea5e70856ebff8b9048d0b4c13a4a11e97074fdb`; `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`; `psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`pg_basebackup`, `pg_verifybackup`, `postgres`, `psql` all 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w111-pgrust-pitr`, branch `swarm/w111-pgrust-pitr` (base `7b966c5883`); live-tested `pitr_drill.sh` SHA-256 `b4825a84d007f6ed0112d806c69ceff0747ce106859a9ee7e9dacd9a94d6a634` |
| pgrust source settings | `wal_level=logical`, `archive_mode=on`, `archive_command='cp %p /tmp/w111/wal/%f'`, `archive_timeout=0`, `max_wal_senders=10`, `shared_buffers=16MB`, port 55453, trust auth |
| Target settings | disposable pgrust copy on port 55433/55435/55436/55437, `listen_addresses=''`, private unix socket dir, `restore_command` reading read-only archive, `recovery_target_time`/`recovery_target_lsn`, `recovery_target_action='promote'`, `archive_mode=off`, source parameter minimums pinned as W43 |
| Runtime baseline | `PGRUST_PGSHAREDIR=/art/share`, `PGRUST_TZDIR=/art/share/timezone`, `RUST_MIN_STACK=33554432`, `ulimit -s 65520`, `-c io_method=sync -c max_stack_depth=60000` |

### Script changes validated

`scripts/ops/pitr_drill.sh` now supports an explicit restore target while
defaulting to native:

- `--target-flavor native|pgrust` (default `native`); pgrust target requires
  `--experimental-pgrust` (exit 3 otherwise, like the pgrust source gate) and
  `--target-pg-bin DIR`.
- `--target-pg-bin DIR` resolves pgrust `postgres` (verified by `--version` to
  report `pgrust` and PostgreSQL 18), optional pgrust `psql` (falls back to
  `--pg-bin` `psql`), and share tree; `--target-pgrust-sharedir DIR` /
  `PGRUST_PGSHAREDIR` / `PGRUST_TZDIR` override or provide it.
- The pgrust target is started with the share/timezone environment, default
  `RUST_MIN_STACK=33554432`, a 60 MB stack limit, and
  `-c io_method=sync -c max_stack_depth=60000`; recovery config, promotion
  wait, table/checksum/SQL verification, cleanup, and native default are
  otherwise unchanged. `PITR_DRILL_OK` now includes `target_flavor=...`.
- Added offline `scripts/ops/test_pitr_drill.sh` (stub binaries, 12 cases)
  covering help, native dry-run, source/target gates, `--experimental-pgrust`
  and `--target-pg-bin` validation, pgrust target dry-run (both flavors),
  wrong target binary, missing share, and explicit sharedir. `bash -n` and
  shellcheck 0.12.0 pass.

Source setup and drill command (fresh basebackup, `--target-time now`):

```bash
docker run -d --name w111-pitr --user postgres:postgres -e HOME=/tmp \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin:/art:ro \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w111-pgrust-pitr:/repo:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w111-pitr:/evidence \
  -w /tmp postgres:18 sleep infinity
# Source: pgrust initdb --no-locale --encoding UTF8 -U postgres -A trust,
# append the settings above, start with the runtime baseline, then:
#   CREATE TABLE w111_pitr(id int primary key, note text);
#   INSERT INTO w111_pitr VALUES (1, 'seed-before-basebackup');
#   SELECT pg_switch_wal(); -- segment 000000010000000000000001 archived
docker exec w111-pitr bash -lc 'bash /repo/scripts/ops/pitr_drill.sh \
  --source-flavor pgrust --experimental-pgrust \
  --target-flavor pgrust --target-pg-bin /art \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55453 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/w111/wal \
  --after-backup-sql "INSERT INTO w111_pitr VALUES (2, '''after-basebackup''')" \
  --switch-wal --archive-wait 20 --target-time now \
  --table w111_pitr --expect-rows w111_pitr=2 \
  --verify-sql "SELECT count(*) = 2 FROM w111_pitr" \
  --verify-sql "SELECT count(*) = 0 FROM w111_pitr WHERE id = 2 AND note <> '''after-basebackup'''" \
  --port 55433 --timeout 60 --keep'
```

Result (`--target-time now`, exit 0):

```text
pitr_drill.sh: pg_basebackup complete in 2s
pitr_drill.sh: pg_verifybackup OK
pitr_drill.sh: executed --after-backup-sql #1 on source
pitr_drill.sh: captured --target-time now as 2026-12-22 18:00:34.561158+00 (source clock)
pitr_drill.sh: wrote post-target marker transaction on source so recovery can stop at captured time
pitr_drill.sh: archived WAL segment 000000010000000000000003 is present in /tmp/w111/wal
pitr_drill.sh: starting disposable pgrust recovery target on port 55433 (unix socket only)
pitr_drill.sh: recovery promoted after 2s (pg_is_in_recovery=false)
pitr_drill.sh: table w111_pitr: rows=2 (expected OK)
pitr_drill.sh: --verify-sql #1: OK
pitr_drill.sh: --verify-sql #2: OK
pitr_drill.sh: recovered_server=PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit
pitr_drill.sh: PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust source=127.0.0.1:55453/postgres basebackup=fresh target=time:2026-12-22 18:00:34.561158+00 verify_db=postgres tables=1 verify_sql=2 recovery_seconds=2 total_seconds=2
```

The restored copy retained the `PGRUST_FORMAT` marker from pgrust initdb
(`marker_version=1`, `pgrust_format_version=1`, `pg_compat_version=18.6`,
`catalog_version_no=202506291`). pgrust target log excerpt:

```text
LOG:  starting backup recovery with redo LSN 0/2000028, checkpoint LSN 0/2000080, on timeline ID 1
LOG:  restored log file "000000010000000000000002" from archive
LOG:  starting point-in-time recovery to 2026-12-22 18:00:34.561158+00
LOG:  redo starts at 0/2000028
LOG:  restored log file "000000010000000000000003" from archive
LOG:  completed backup recovery with redo LSN 0/2000028 and end LSN 0/2000120
LOG:  consistent recovery state reached at 0/2000120
LOG:  recovery stopping before commit of transaction 755, time 2026-12-22 18:00:34.566926+00
LOG:  redo done at 0/3007180 ... elapsed: 0.03 s
LOG:  selected new timeline ID: 2
LOG:  archive recovery complete
LOG:  database system is ready to accept connections
LOG:  received fast shutdown request
LOG:  database system is shut down
```

### `--target-lsn` with reused base backup

Prepared on the same source: created table
`w111_lsn(id int primary key, note text)` with seed row 1, took official
`pg_basebackup -D /tmp/w111/basebackup-lsn -X stream -c fast` and verified it,
inserted row 2 (`after-basebackup-lsn`), captured
`SELECT pg_current_wal_lsn()` as `0/60065C0`, inserted row 3
(`after-target-lsn`), called `pg_switch_wal()` and waited for segment
`000000010000000000000006` in the archive. Then:

```bash
docker exec w111-pitr bash -lc 'bash /repo/scripts/ops/pitr_drill.sh \
  --source-flavor pgrust --experimental-pgrust \
  --target-flavor pgrust --target-pg-bin /art \
  --pg-bin /usr/lib/postgresql/18/bin \
  --source-host 127.0.0.1 --source-port 55453 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/w111/wal \
  --basebackup /tmp/w111/basebackup-lsn \
  --target-lsn 0/60065C0 \
  --table w111_lsn --expect-rows w111_lsn=2 \
  --verify-sql "SELECT count(*) = 2 FROM w111_lsn" \
  --verify-sql "SELECT count(*) = 0 FROM w111_lsn WHERE id = 3" \
  --port 55435 --timeout 60 --keep'
```

Result (exit 0): `pg_verifybackup OK`; pgrust target restored segments
`000000010000000000000005` and `000000010000000000000006` from the archive,
logged `recovery stopping after WAL location (LSN) "0/60065C0"`, selected
timeline ID 2, promoted in 2s, and returned `table w111_lsn: rows=2 (expected
OK)` with both `--verify-sql` assertions OK; row 3 was not visible.
`PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... basebackup=existing
target=lsn:0/60065C0 ... recovery_seconds=2 total_seconds=2`.

### Native default regression

A disposable official PostgreSQL 18.7 source on port 55454 with the same
archive setup ran the default native target drill (fresh basebackup,
`--after-backup-sql`, `--switch-wal`, `--target-time now`, small table
`w111_native`, port 55438) and exited 0 with
`PITR_DRILL_OK source_flavor=native target_flavor=native ... basebackup=fresh
target=time:2026-12-22 18:01:36.031523+00 verify_db=postgres tables=1
verify_sql=1 recovery_seconds=2 total_seconds=2` and recovered server
`PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)`.

### Negative tests and caveats

- **Corrupted archived WAL segment:** copied the archive and overwrote the
  first 8 KiB of `000000010000000000000005` with random bytes; re-ran the
  reused-basebackup `--target-lsn` drill on port 55436 with `--timeout 15`.
  Result: **exit 1**; pgrust logged `invalid magic number D5B6 in WAL segment
  000000010000000000000005`, `invalid checkpoint record`, `FATAL: could not
  locate required checkpoint record at 0/5000080`, and shut down. The script
  reported `disposable recovery failed or did not reach target`.
- **Target before backup checkpoint:** re-ran the reused-basebackup drill with
  `--target-time "2000-01-01 00:00:00+00"` (port 55437). Recovery did **not**
  reject the early target; it promoted after 1s to the base-backup state
  (row 1) and the drill failed with **exit 1** at `row count mismatch for table
  'w111_lsn': expected 2, recovered 1`. Caveat: choose targets after the base
  backup and keep verification assertions strict; promotion alone does not
  prove the target was after the checkpoint.

### W111 remaining gaps (not production PITR evidence)

- One Linux arm64 fast-profile artifact (`4fc1e7f8a9`) and one tiny heap table
  with a primary key; no x86_64/release builds, multiple databases/schemas/
  tablespaces/extensions, large objects, sequences, DDL during backup,
  long-running transactions, or `pgrcolumnar` tables.
- No concurrent writes during basebackup, connection load, large database/
  archive scale, or measured RTO/RPO beyond this toy run; promotion/timeline
  handling only single promotion to timeline 2.
- Archive failure modes remain unverified: failed `archive_command`, missing/
  partial segments (only corrupted segment tested), retention/pruning, full
  disk, EIO/fsync/power loss, offsite replication/encryption, archive backlog
  monitoring, and scheduled repeatable drills.
- No pgrust-native `pg_basebackup`/`pg_verifybackup`/`pg_ctl`/`pg_restore`
  or upgrade tooling; production PITR remains native PostgreSQL 18 as source
  of truth. CI wiring for this experimental self-restore path is not added.

### W111 cleanup

The `w111-pitr` container and `/tmp/w111` / `/tmp/pgrust-pitr-drill.*` state
inside it were removed after capturing logs/evidence outside the repository at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w111-pitr/`; no host packages
were installed, the host `~/.cargo` was not mounted writable, and the main
repository was not touched.

## W116 addendum — repeatable experimental self-PITR drill mode and negative coverage (2026-12-22)

Status: W116 wires a repeatable experimental pgrust self-PITR drill mode into
`scripts/ci/live-pgrust-drills.sh` (`--modes self-pitr`) and extends the
offline `scripts/ops/test_pitr_drill.sh` suite. One live Linux **aarch64**
Docker `postgres:18` run on the W109 current artifact (built from
`7b966c5883`) passed the new mode including archive-failure,
missing-segment, and target-before-backup negatives. This remains **gated
experimental evidence, not production PITR**; pgrust is still `v0.4-beta`,
native PostgreSQL 18 remains the supported PITR path, and the mode was
intentionally **not** added to the weekly `live-smoke` workflow or any PR
mandatory gate.

### Harness mode and gating

- `scripts/ci/live-pgrust-drills.sh` now accepts `--modes self-pitr` (and
  includes it in `--modes all`). Without `--experimental-pgrust-pitr` it only
  invokes `scripts/ops/pitr_drill.sh --source-flavor pgrust --target-flavor
  pgrust --target-pg-bin <bin-dir>` without the experimental flag, asserts the
  target gate exits `3` with the expected gate message, and records an explicit
  `SKIP` (never PASS for the drill).
- With `--experimental-pgrust-pitr`, the mode requires official PostgreSQL 18
  `pg_basebackup`, `pg_verifybackup`, and `psql` (resolved from `--pg-bin`/
  `PG_BIN` or `initdb` on `PATH`; a separate narrower tool check means a
  missing `pg_dump`/`pg_restore` does not hide working basebackup tools). If
  those are unavailable the step records `SKIP` with the exact reason instead
  of PASS. The mode uses the built artifact's `postgres`/`initdb`/`psql` and
  share tree for both the disposable source (`wal_level=logical`,
  `archive_mode=on`, local `archive_command`, unix socket only) and the
  `pitr_drill.sh --target-flavor pgrust` restore target.
- When tools are available the single `self-pitr` step runs, in order:
  1. fresh official `pg_basebackup` + `pg_verifybackup` -> pgrust target,
     `--after-backup-sql` insert, `--switch-wal`, `--target-time now`, table
     row-count and SQL assertions (`PITR_DRILL_OK ... target_flavor=pgrust
     ... basebackup=fresh`);
  2. reused plain basebackup -> pgrust target, `--target-lsn` captured after
     the base backup, post-target insert excluded (`basebackup=existing`);
  3. **missing segment negative:** copies the archive, removes the WAL segment
     containing the target LSN, expects `pitr_drill.sh` exit `1` with
     `disposable recovery failed or did not reach target within`;
  4. **target-before-backup negative:** reuses the basebackup with
     `--target-time '2000-01-01 00:00:00+00'`, expects exit `1` and
     `row count mismatch` (promotion alone is not proof the target was reached);
  5. **archive failure negative:** a second disposable source runs with
     `archive_command=false` and `--archive-wait 2`; expects `pitr_drill.sh`
     exit `1` with `timed out after 2s waiting for` the switched segment.
- The mode reports `SKIP` (overall `PASS_WITH_SKIPS`, exit `0`) for the default
  gate check and for missing PG18 tools; it reports `FAIL`/exit `1` if an
  experimental sub-drill or expected negative does not behave as documented.

### Live validation (W109 artifact, Linux arm64 Docker)

Environment:

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T18:25Z–18:26Z (harness JSON 18:25:48Z–18:26:08Z) |
| Host / container | macOS arm64 Docker 29.8.2, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie), non-root `postgres`, kernel `7.2.12-orbstack-00394-gbecdd6130068` aarch64 |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin` mounted read-only at `/art` (W109 current fast-profile artifact of `7b966c5883`); `postgres` `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`pg_basebackup`, `pg_verifybackup`, `psql`/`postgres` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w116-pitr-ci`, branch `swarm/w116-pitr-ci` (base `d1f635bc6a`), including the W116 harness/test/doc edits |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w116-pitr-ci/` (reports, JSON, console logs, kept run directory with every `self-pitr` sub-log) |

Command run in the container (repo and artifact mounted read-only, reports in
`/out`):

```bash
bash /repo/scripts/ci/live-pgrust-drills.sh   --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin   --modes self-pitr --experimental-pgrust-pitr   --timeout 60 --keep   --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json
```

Result: **exit 0**, JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, duration 20s
(`self-pitr` step 18s). Step detail: `fresh time-now rows=3;
reused-basebackup target-lsn rows=2; negatives exited 1 as expected
(missing-segment recovery failure, early-target row-count mismatch, failing
archive_command wait timeout) (NOT production evidence)`.

Exact sub-log highlights from the kept run directory:

```text
self-pitr-time.log:
  pg_verifybackup OK
  recovery promoted after 1s (pg_is_in_recovery=false)
  recovered_server=PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit
  PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... basebackup=fresh target=time:2026-12-22 18:25:52.903632+00 verify_db=postgres tables=1 verify_sql=2 recovery_seconds=1 total_seconds=1

self-pitr-lsn.log:
  pg_verifybackup OK
  recovery promoted after 2s (pg_is_in_recovery=false)
  recovered_server=PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit
  PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... basebackup=existing target=lsn:0/6006850 verify_db=postgres tables=1 verify_sql=2 recovery_seconds=2 total_seconds=2

self-pitr-missing-segment.log:
  pg_verifybackup OK
  pitr_drill.sh: error: disposable recovery failed or did not reach target within 20s (see PostgreSQL log above)   # exit 1 as expected

self-pitr-early-target.log:
  pg_verifybackup OK
  recovery promoted after 1s (pg_is_in_recovery=false)
  pitr_drill.sh: error: row count mismatch for table 'public.self_pitr_lsn': expected 2, recovered 1   # exit 1 as expected

self-pitr-archive-fail.log:
  pg_verifybackup OK
  pitr_drill.sh: error: timed out after 2s waiting for 000000010000000000000003 in .../self-pitr/fail-wal (check source archive_command/archive_mode)   # exit 1 as expected
```

Gating/SKIP live checks on the same artifact:

- `--modes self-pitr` **without** `--experimental-pgrust-pitr`: JSON
  `status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL / 1 SKIP, exit 0; `self-pitr`
  detail is `pgrust self-PITR path gated by pitr_drill.sh (exit 3); not
  executed; pass --experimental-pgrust-pitr ...`.
- `--modes self-pitr --experimental-pgrust-pitr --pg-bin /tmp/no-such-pg`: JSON
  `status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL / 1 SKIP, exit 0; `self-pitr`
  detail is `experimental pgrust self-PITR skipped: official PostgreSQL 18
  tools (pg_basebackup, pg_verifybackup, psql) unavailable: official
  PostgreSQL 18 tools directory does not exist: /tmp/no-such-pg`; the drill
  is not reported as PASS.
- `--dry-run` on the same image: exit 0, JSON `DRY_RUN`, 1 PASS (prerequisites)
  / 0 FAIL / 3 SKIP with the planned `self-pitr` gate plan;
  `self_pitr_pg_tools_ok=true`.

### Offline script tests (W116 `test_pitr_drill.sh`)

`scripts/ops/test_pitr_drill.sh` now runs **29 cases** (was 12) on both host
and inside the Linux container; all pass. Added coverage:
archive directory missing/not-a-directory/no-segment (`WAL archive directory
does not exist`, `no archived WAL segment files`), missing
`backup_manifest` in `--basebackup`, unsupported/invalid flags and option
combinations (unknown option, invalid source/target flavor, mutually exclusive
`--target-time`/`--target-lsn`, `now` without `--switch-wal`, malformed LSN,
missing verification assertion, port 5432, `--archive-wait 0`,
`--target-pgrust-sharedir` with native target, missing target bin/sharedir
dirs), and a stub `pg_basebackup` failure path (exit 1 with
`pg_basebackup failed`). `bash -n`, `shellcheck`, and `verify-all.sh --lane
script-lint` are clean.

### W116 remaining gaps and wiring decision

- **Not wired into `.github/workflows/live-smoke.yml` or PR gates.** The
  weekly `ubuntu-24.04` job runs only `core,columnar,health,supervisor`: it
  does not install official PG18 tools, and this path is explicitly
  experimental. The workflow comment documents the opt-in command; an
  opt-in container job or scheduled experimental lane remains future work.
- **W119 follow-up:** concurrent-writer-during-basebackup and small
  `pgrcolumnar` scenarios are covered in the W119 addendum below; larger
  scale/DDL/multi-tablespace/by-reference columnar/offsite gaps remain open.
- Still **not production PITR evidence**: one Linux arm64 fast-profile artifact
  and one tiny heap table per sub-drill; no concurrent writes during
  basebackup (addressed for a small window by W119 below), large databases/
  archives, multiple databases/schemas/
  tablespaces/extensions, sequences/DDL during backup, `pgrcolumnar` tables,
  multiple promotions/timeline-history restores, archive retention/pruning,
  archive backlog monitoring, offsite/encryption, ENOSPC/EIO/fsync/power loss,
  x86_64/release builds, or measured RTO/RPO policy. Columnar PITR, concurrent
  writes, and fsync/power-loss crash consistency remain open/unverified.
- pgrust still ships no native `pg_basebackup`/`pg_verifybackup`/`pg_ctl`/
  `pg_restore`; the harness still depends on official PG18 tools for the
  base backup/verify/verification client, and native PostgreSQL 18 remains the
  supported production PITR path.

### W116 cleanup

The `w116-pitr` container and all `/tmp` state inside it were removed after
capturing reports/logs/evidence outside the repository at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w116-pitr-ci/`; no host packages
were installed, host `~/.cargo` was never mounted, and the main repository was
not touched.

## W119 addendum — concurrent writer during basebackup and pgrcolumnar PITR (2026-12-22)

Status: W119 extends the experimental `self-pitr` drill to cover a **bounded
concurrent writer during fresh `pg_basebackup`** and a **`pgrcolumnar` table
with DML/update/delete/flush/compaction**, then live-validated both on the W109
current Linux **aarch64** artifact (`7b966c5883`) in Docker `postgres:18` with
official PostgreSQL 18.7 tools. Result: **PASS** for both new scenarios plus
the existing time-now/LSN/negative cases; **no pgrust Rust source change was
required and no pgrust blocker was hit** in these scenarios. This remains one
small-scale experimental artifact/run, not production PITR evidence.

### Harness additions

- `scripts/ops/pitr_drill.sh` now accepts experimental options (all require
  `--experimental-pgrust`):
  - `--concurrent-writer-sql SQL` (repeatable), `--concurrent-writer-interval
    SECONDS` (default `0.02`), and `--concurrent-writer-max N` (default
    `200`): runs SQL on the source in a background commit loop while a fresh
    `pg_basebackup` runs, stops the loop before `--after-backup-sql`, and fails
    honestly if the loop errors or commits no iteration during `pg_basebackup`.
    Rejected with `--basebackup` (no fresh base backup to overlap).
  - `--after-target-sql SQL` (repeatable): runs on the source after the
    recovery target is captured (for `--target-time now`, after the
    post-target marker transaction) so rows written by it must be excluded by
    recovery.
  - `PITR_DRILL_OK` now reports `concurrent_writer=<n>` and
    `after_target_sql=<n>`; `--dry-run` reports the planned writer/target SQL.
- `scripts/ci/live-pgrust-drills.sh --modes self-pitr --experimental-pgrust-pitr`
  now also runs:
  1. **Concurrent writer during basebackup:** seed two heap rows, run a
     background writer inserting `during-basebackup` rows through a fresh
     basebackup, then `--after-backup-sql` inserts one `after-backup` row and
     records the pre-target count in a control table, and `--after-target-sql`
     inserts one `after-target` row. Recovery asserts total rows equal the
     recorded pre-target count, all `during-basebackup` rows are present, the
     `after-backup` row is present, the `after-target` row is absent, and ids
     are contiguous (no lost/duplicated committed row).
  2. **`pgrcolumnar` table PITR:** registers `pgrcolumnar`, creates a columnar
     table, inserts/updates/deletes rows, flushes twice with `pgrc_flush`,
     runs `pgrc_compact(..., 'concat')`, then backs up and recovers to
     `--target-time now` with one post-backup insert and one post-target insert;
     recovery asserts 5 rows, `sum(val)=42.0`, deleted row absent, post-backup
     row present, post-target row absent, and `pgrcolumnar` present in `pg_am`.
- `scripts/ops/test_pitr_drill.sh` now runs **38 cases** (was 29): added help,
  experimental-gating, `--basebackup` incompatibility, interval/max validation,
  dry-run reporting, and stub writer-failure paths.

### Live validation (W109 artifact, Linux arm64 Docker)

Environment:

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T18:42:07Z–18:42:42Z (harness JSON duration 35s) |
| Host / container | macOS arm64 Docker, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie), non-root `postgres`, aarch64 |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin` mounted read-only at `/art` (`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, built from `7b966c5883`); `postgres` `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`pg_basebackup`, `pg_verifybackup`, `postgres`, `psql` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w119-pitr-concurrent-columnar`, branch `swarm/w119-pitr-concurrent-columnar` (base `7b6c4dd536`), including W119 harness/test/doc edits |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w119-pitr/` (`env.txt`, reports, JSON, console logs, kept run directory with every sub-drill log) |

Command in the container (repo and artifact mounted read-only, reports in
`/out`):

```bash
bash /repo/scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin \
  --modes self-pitr --experimental-pgrust-pitr \
  --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json
```

Result: **exit 0**, JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, duration 35s
(`self-pitr` step 33s). Step detail: `fresh time-now rows=3;
reused-basebackup target-lsn rows=2; concurrent-writer-during-basebackup
fresh time-now with post-target row excluded; pgrcolumnar table
DML/flush/concat-compaction time-now rows=5 with post-target row excluded;
negatives exited 1 as expected ... (NOT production evidence)`.

Exact sub-log highlights (kept run directory copied to
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w119-pitr/self-pitr-rundir/`):

```text
self-pitr-concurrent.log:
  starting concurrent writer loop on source (1 SQL statement(s), interval=0.02s, max=200)
  concurrent writer committed 1 iteration(s) before pg_basebackup started
  running pg_basebackup from .../source-socket:22112 (streaming WAL)
  concurrent writer committed 35 iteration(s) during pg_basebackup (total=36)
  pg_basebackup complete in 1s
  pg_verifybackup OK
  executed --after-backup-sql #1 on source
  captured --target-time now as 2026-12-22 18:42:22.488933+00 (source clock)
  wrote post-target marker transaction on source so recovery can stop at captured time
  executed --after-target-sql #1 on source
  recovery promoted after 1s (pg_is_in_recovery=false)
  table public.self_pitr_concurrent: rows=39 (no --expect-rows assertion)
  --verify-sql #1..#5: OK
  PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... basebackup=fresh target=time:2026-12-22 18:42:22.488933+00 verify_db=postgres tables=1 verify_sql=5 concurrent_writer=1 after_target_sql=1 recovery_seconds=1 total_seconds=1
  # 39 rows = 2 seed + 36 writer commits (1 before + 35 during basebackup) + 1 after-backup; post-target row excluded

self-pitr-columnar.log:
  running pg_basebackup ... pg_basebackup complete in 1s
  pg_verifybackup OK
  executed --after-backup-sql #1 on source
  captured --target-time now as 2026-12-22 18:42:25.692930+00 (source clock)
  wrote post-target marker transaction on source so recovery can stop at captured time
  executed --after-target-sql #1 on source
  recovery promoted after 2s (pg_is_in_recovery=false)
  table public.self_pitr_columnar: rows=5 (expected OK)
  --verify-sql #1..#5: OK
  PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... basebackup=fresh target=time:2026-12-22 18:42:25.692930+00 verify_db=postgres tables=1 verify_sql=5 concurrent_writer=0 after_target_sql=1 recovery_seconds=2 total_seconds=2
  # pgrcolumnar source had insert/update/delete + pgrc_flush x2 + pgrc_compact('concat');
  # recovered 5 rows, sum(val)=42.0, deleted id=3 absent, after-backup id=6 present, after-target id=7 absent, pg_am has pgrcolumnar
```

Gating/dry-run/offline checks on the same container/artifact:

- `--modes self-pitr` **without** `--experimental-pgrust-pitr`: exit 0,
  `SKIP` detail `pgrust self-PITR path gated by pitr_drill.sh (exit 3)` (never
  drill PASS).
- `--modes self-pitr --experimental-pgrust-pitr --dry-run`: exit 0, planned
  `self-pitr` step `SKIP` listing the new concurrent-writer and pgrcolumnar
  scenarios; `self_pitr_pg_tools_ok=true`.
- `scripts/ops/test_pitr_drill.sh` passed **38/38** cases both on the macOS
  host and inside the Linux container; `bash -n` and `shellcheck` clean.

### Findings, non-blockers, and remaining gaps (W119)

- **No pgrust blocker found for these small scenarios; no Rust fix needed.**
  Default `pgrust.pgrc_parts_in_wal=bytes` meant columnar parts were carried in
  WAL/base backup and stock PG18 `pg_basebackup`/`pg_verifybackup` handled the
  small columnar table; pgrust self-restore recovered catalog AM, rows, and
  tombstones/compaction output correctly.
- **Not tested by W119:** `pgrust.pgrc_archive_parts=on` by-reference
  (`FILE_REF`/spool/`.pgrc` archive) PITR path, large columnar tables or
  multi-part/background compaction, concurrent columnar DML/compaction, WALGEN
  missing-generation negatives, concurrent writer rollbacks/errors/high write
  volume, multiple databases/schemas/tablespaces/extensions/large objects/
  sequences/DDL during backup/long-running transactions, multiple
  promotions/timeline history, archive retention/pruning/backlog monitoring,
  ENOSPC/EIO/fsync/power loss, offsite/encryption, x86_64/release builds, CI
  wiring, and RTO/RPO policy. Archive-command failure is covered by W116.
- **Still not production PITR evidence.** Native PostgreSQL 18 remains the
  supported PITR path; pgrust is `v0.4-beta` and this `self-pitr` mode remains
  gated/experimental and not wired into `live-smoke` or PR gates.

### W119 cleanup

The `w119-pitr` container and all `/tmp` state inside it were removed after
capturing evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w119-pitr/`; no host packages
were installed, host `~/.cargo` was never mounted, and the main repository was
not touched.

## W126 addendum — extra database/DDL/sequence and pgrcolumnar by-reference PITR (2026-12-22)

Status: W126 extends the experimental `self-pitr` drill to (a) an **extra
database with schema, sequence, concurrent DDL during basebackup, and
post-backup DDL/data**, and (b) the **`pgrcolumnar` by-reference /
`pgrc_archive_parts` path** with a missing-archive-part negative, adding
experimental `--source-guc` to `scripts/ops/pitr_drill.sh`. Result: **PASS**
for both new scenarios plus the existing scenarios/negatives on the W109
Linux aarch64 artifact; **no pgrust Rust change was required and no pgrust
blocker was found**. Still one small-scale experimental artifact/run, not
production PITR evidence.

### Harness additions

- `scripts/ops/pitr_drill.sh` adds `--source-guc NAME=VALUE` (repeatable;
  experimental, requires `--experimental-pgrust`; validated as
  `NAME=VALUE` without whitespace). It is applied via `PGOPTIONS` only to
  source `psql` sessions (metadata, post-backup/post-target SQL, target clock
  and marker transaction), not to `pg_basebackup`. It lets drills enable
  pgrust session options such as `pgrust.pgrc_parts_in_wal=reference`,
  `pgrust.pgrc_archive_parts=on`, and `pgrust.pgrc_ref_min_bytes=1` for
  by-reference columnar writes. `PITR_DRILL_OK` now reports `source_gucs=N`;
  `--dry-run` prints each planned setting. Existing `--source-db` plus
  `--verify-db` semantics allow verifying a database other than `postgres`
  in the recovered whole-cluster copy.
- `scripts/ci/live-pgrust-drills.sh --modes self-pitr --experimental-pgrust-pitr`
  now also runs:
  1. **Extra database/schema/sequence + DDL during and after backup
     (`self_pitr_extra`):** creates a database, schema `app`, sequence
     `app.item_seq`, and table `app.ddl_items` with seed rows; runs a fresh
     `pg_basebackup` while a bounded concurrent writer repeatedly executes
     `ALTER TABLE app.ddl_items ADD COLUMN IF NOT EXISTS during_col text ...;
     INSERT ... 'during-basebackup' ...`; after the backup executes DDL
     (`ALTER TABLE ... ADD COLUMN after_col ...`, `CREATE TABLE app.ddl_after`)
     and post-backup inserts plus a control table recording pre-target row
     count/sequence state; after the target runs post-target inserts into both
     tables. Recovery asserts the pre-target row count matches (post-target
     rows excluded), concurrent/after-backup rows and both added columns are
     present, `app.ddl_after` has exactly its post-backup row, and the
     recovered sequence is at least the pre-target value with nextval past it.
  2. **`pgrcolumnar` by-reference/`pgrc_archive_parts` PITR:** seeds a
     columnar table and takes a plain `pg_basebackup` before the post-backup
     reference (its `pg_pgrc_spool` is empty and its manifest has no
     `pg_pgrc_spool` entries); the positive drill passes `--source-guc` for
     `pgrust.pgrc_parts_in_wal=reference`,
     `pgrust.pgrc_archive_parts=on`, `pgrust.pgrc_ref_min_bytes=1` and
     `--after-backup-sql`/`--after-target-sql` inserting rows plus
     `pgrc_flush`. The archive contains 6 `<segment>.<8-hex-offset>.pgrc`
     part files. Recovery to `--target-time now` recovers 3 rows
     (`sum(val)=6.0`, post-target row excluded, `pgrcolumnar` AM present) from
     the basebackup plus archived WAL/`.pgrc` parts via `restore_command`.
     The negative copies the archive, removes all `*.pgrc` parts, reuses the
     same basebackup and captured target time, and requires exit 1 with a
     fail-loud missing-part error.
- `scripts/ops/test_pitr_drill.sh` now runs **44 cases** (was 38): adds
  post-backup DDL dry-run, extra-database/verify-db dry-run, `--source-guc`
  experimental gating/validation/missing-value/dry-run cases.

### Live validation (W109 artifact, Linux arm64 Docker)

Environment:

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T19:27:46Z–19:28:37Z (harness duration 51s; `self-pitr` step 49s) |
| Host / container | macOS arm64 Docker, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie), non-root `postgres`, aarch64 |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin` mounted read-only at `/art/bin` (`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, built from `7b966c5883`); `postgres` `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`postgres`, `pg_basebackup`, `pg_verifybackup`, `psql` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w126-pitr-hardening`, branch `swarm/w126-pitr-hardening` (base `5ddf424028`), including W126 harness/test/doc edits |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w126-pitr/` (`env.txt`, reports/JSON, console/gate/dry-run logs, Linux 44-case test log, `self-pitr-rundir/` with all sub-drill logs and the kept WAL archive/`.pgrc` parts) |

Command in the container (worktree and artifact mounted read-only, reports in
`/out`):

```bash
bash /repo/scripts/ci/live-pgrust-drills.sh   --bin-dir /art/bin --pg-bin /usr/lib/postgresql/18/bin   --modes self-pitr --experimental-pgrust-pitr   --timeout 60 --keep   --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json
```

Result: **exit 0**, JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 51s
(`self-pitr` step 49s). Step detail includes extra
database/schema/sequence + concurrent and post-backup DDL, pgrcolumnar
by-reference `pgrc_archive_parts` PITR with archived `.pgrc` parts and
missing-archive-part negative (NOT production evidence).

Exact sub-log highlights (kept run directory copied to
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w126-pitr/self-pitr-rundir/`):

```text
self-pitr-ddl.log:
  starting concurrent writer loop on source (1 SQL statement(s), interval=0.02s, max=200)
  concurrent writer committed 1 iteration(s) before pg_basebackup started
  running pg_basebackup from .../source-socket:46719 (streaming WAL)
  concurrent writer committed 88 iteration(s) during pg_basebackup (total=89)
  pg_basebackup complete in 3s
  pg_verifybackup OK
  executed --after-backup-sql #1..#3 on source
  captured --target-time now as 2026-12-22 19:28:12.723724+00 (source clock)
  wrote post-target marker transaction on source so recovery can stop at captured time
  executed --after-target-sql #1..#2 on source
  archived WAL segment 00000001000000000000000F is present in .../wal-now
  recovery promoted after 2s (pg_is_in_recovery=false)
  table app.ddl_items: rows=92; table app.ddl_after: rows=1 (expected OK)
  --verify-sql #1..#10: OK
  PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust source=.../self_pitr_extra basebackup=fresh target=time:... verify_db=self_pitr_extra tables=2 verify_sql=10 concurrent_writer=1 after_target_sql=2 source_gucs=0 recovery_seconds=2 total_seconds=2
  # 92 rows = 2 seed + 89 concurrent DDL/insert iterations (1 before + 88 during backup) + 1 after-backup; post-target rows excluded; both added columns and sequence safety assertions OK

self-pitr-columnar-ref.log:
  copying existing base backup into disposable work dir
  pg_verifybackup OK
  executed --after-backup-sql #1 on source
  captured --target-time now as 2026-12-22 19:28:18.907999+00 (source clock)
  wrote post-target marker transaction on source so recovery can stop at captured time
  executed --after-target-sql #1 on source
  archived WAL segment 000000010000000000000012 is present in .../wal-now
  recovery promoted after 3s (pg_is_in_recovery=false)
  table public.self_pitr_columnar_ref: rows=3 (expected OK)
  --verify-sql #1..#4: OK
  PITR_DRILL_OK ... basebackup=existing target=time:... verify_db=postgres tables=1 verify_sql=4 concurrent_writer=0 after_target_sql=1 source_gucs=3 recovery_seconds=3 total_seconds=4
  # basebackup had empty pg_pgrc_spool/0 manifest references; wal-now held 6 archived .pgrc parts; recovered 3 rows/sum=6.0, post-target row excluded, pgrcolumnar AM present

self-pitr-columnar-ref-missing-part.log:
  copying existing base backup into disposable work dir
  pg_verifybackup OK
  starting disposable pgrust recovery target on port 25192 (unix socket only)
  ... restored log file "000000010000000000000012" from archive
  ... FATAL: pgrc: the file referenced at 0/1201D870 (base/5/pgrc_16492/tmp-915-0.pgrct, 1816 bytes) is not available
  ... HINT: Its bytes are not in WAL. Restore it through restore_command with pgrust.pgrc_archive_parts=on, or run the primary with pgrust.pgrc_parts_in_wal=bytes.
  ... CONTEXT: WAL redo at 0/1201D870 for pgrc/FILE_REF: dir 1663/5/16492 tmp-915-0.pgrct len 1816 crc F5715E1B masks 2 [0+64] [1704+96]
  pitr_drill.sh: error: disposable recovery failed or did not reach target within 20s (see PostgreSQL log above)
```

Gating/dry-run/offline checks on the same container/artifact:

- `--modes self-pitr` **without** `--experimental-pgrust-pitr`: exit 0, JSON
  `PASS_WITH_SKIPS` (3 PASS / 0 FAIL / 1 SKIP); `self-pitr` SKIP detail records
  `pitr_drill.sh (exit 3)` gate, never drill PASS.
- `--modes self-pitr --experimental-pgrust-pitr --dry-run`: exit 0, JSON
  `DRY_RUN`; planned `self-pitr` SKIP lists the new extra-database/DDL/sequence,
  by-reference `pgrc_archive_parts`, and missing-archive-part scenarios.
- `scripts/ops/test_pitr_drill.sh` passed **44/44** cases both on the macOS
  host and inside the Linux container; `bash -n` and `shellcheck` clean.

### Findings, non-blockers, and remaining gaps (W126)

- **No pgrust blocker found; no Rust fix needed.** Stock PG18 `pg_basebackup`/
  `pg_verifybackup` handled an extra database with schema/sequence and DDL
  during/after backup, and pgrust self-restore recovered that database,
  catalog columns, rows, and sequence state. For `pgrcolumnar`, per-session
  `pgrust.pgrc_parts_in_wal=reference` + `pgrust.pgrc_archive_parts=on` +
  `pgrust.pgrc_ref_min_bytes=1` produced `FILE_REF` records and archived
  `.pgrc` parts; recovery fetched them through `restore_command` to restore
  the post-backup row/part and failed loudly when the archive parts were
  removed (the missing-part error is the documented fail-loud `FILE_REF`
  check, distinct from a WALGEN-stamp/generation negative).
- **Sequence PITR expectation corrected (not a pgrust bug):** an initial
  assertion required recovered `last_value` to equal the pre-target captured
  value exactly; PostgreSQL sequence WAL logs ahead by `SEQ_LOG_VALS`/cache,
  so recovery may advance the sequence past the target while preserving
  uniqueness. The drill now asserts `last_value >= pre_target_seq` and that
  `nextval` is greater than the pre-target value, matching PostgreSQL
  semantics. No source change was made.
- **Not tested by W126:** extensions/tablespaces, large objects,
  long-running transactions, high-volume/MVCC scale, multiple
  promotions/timeline history, WALGEN-stamp missing-generation or corrupted
  part bytes, large/concurrent columnar DML or compaction, Parquet,
  replication consistency, archive retention/pruning/backlog monitoring,
  ENOSPC/EIO/fsync/power loss, offsite/encryption, x86_64/release builds,
  scheduled CI wiring, and RTO/RPO policy. Archive failure and missing
  segment/part are covered negatively.
- **Still not production PITR evidence.** Native PostgreSQL 18 remains the
  supported PITR path; pgrust is `v0.4-beta` and this `self-pitr` mode remains
  gated/experimental and not wired into `live-smoke` or PR gates. W134 adds a
  separate opt-in experimental workflow (see addendum below).

### W126 cleanup

The `w126-pitr` container and all `/tmp` state inside it were removed after
capturing evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w126-pitr/`; no host packages
were installed, host `~/.cargo` was never mounted, and the main repository was
not touched.

## W134 addendum — experimental workflow wiring (2026-12-23)

W134 adds `.github/workflows/experimental-live-drills.yml` (weekly Sunday
04:37 UTC + `workflow_dispatch` inputs `self_pitr`/`replication`/`split_brain`
default `true`), explicitly labeled experimental and not a PR/production gate.
The `build-artifact` job builds `--profile fast-profile` with default features
(`main_main`, `initdb`, `psql`, `pg_controldata_cli`, `pg_checksums_cli`,
`pg_waldump_cli`) and uploads `pgrust-fast-profile-experimental` (binaries +
staged `share/`). The `self-pitr` job downloads that artifact and runs in
disposable `postgres:18` as non-root `postgres` (`--network none`, tmpfs
`/tmp`, read-only repo/artifact, writable `/out`):

1. offline `scripts/ops/test_pitr_drill.sh` (44/44);
2. default gate `scripts/ci/live-pgrust-drills.sh --bin-dir /art --pg-bin
   /usr/lib/postgresql/18/bin --modes self-pitr --timeout 60` (no experimental
   flag), required to stay `PASS_WITH_SKIPS` with `self-pitr` SKIP / exit 3;
3. explicit experimental `scripts/ci/live-pgrust-drills.sh --bin-dir /art
   --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr
   --experimental-pgrust-pitr --timeout 60 --report /out/self-pitr-report.md
   --json-report /out/self-pitr-report.json`, required to be `PASS` with 0
   SKIP; failures fail the job.

`scripts/ci/experimental_report.py self-pitr-gate` / `self-pitr` validates the
JSON statuses, SKIP/PASS counts, and not-production-evidence markers, then
appends an explicit `EXPERIMENTAL — not production evidence` summary. Reports
and logs are uploaded as `experimental-self-pitr-report` (30 days). The cheap
offline `scripts/ops/test_pitr_drill.sh` self-test is also wired into
`scripts/ci/verify-all.sh --lane script-dry-runs` (nightly `script-gates`).

Local validation (2026-12-23, W134): ran the workflow's `self-pitr` job run
steps locally on macOS arm64 Docker `postgres:18` (digest
`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`)
against the existing Linux arm64 `fast-profile` artifact
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/bin`; local artifact
has `postgres`/`initdb`/`psql`/`share`, so only its presence check for the
three extra CLIs was relaxed and the build/upload actions were not run).
Results: offline tests 44/44; default gate JSON `PASS_WITH_SKIPS` (3 PASS / 0
FAIL / 1 SKIP, `self-pitr` SKIP with exit-3 gate detail); experimental
`--modes self-pitr --experimental-pgrust-pitr` JSON `PASS` (4 PASS / 0 FAIL /
0 SKIP, 26 s total, `self-pitr` step 25 s) with fresh/reused-backup,
concurrent-writer, `pgrcolumnar`, extra-database/DDL/sequence, by-reference
`pgrc_archive_parts`, and all expected negatives. Hosted GitHub Actions
dispatch has **not** run yet; no hosted run ID/artifact is claimed. After
merge, dispatch the workflow and record the run before treating the cadence as
evidenced. This remains experimental small-scale evidence, not production
PITR; native PostgreSQL 18 remains the supported PITR path.

## W141 addendum — multi-promotion timeline history and archive-corruption negatives (2026-12-22/23)

Status: W141 extends the experimental `self-pitr` drill to **multi-promotion
timeline history (timeline 1 -> 2 -> 3)** and **archived-WAL/`.pgrc` corruption
negatives**, live-validated on Linux **aarch64** Docker `postgres:18` with the
existing W109 Linux artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin`,
built from `7b966c5883`) and official PostgreSQL 18.7 tools. Result: **PASS**
for the full experimental suite (4 PASS / 0 FAIL / 0 SKIP, 43 s total,
`self-pitr` step 42 s), default gate **PASS_WITH_SKIPS** (3 PASS / 0 FAIL /
1 SKIP, `self-pitr` gate exit 3), dry-run `DRY_RUN`, and offline
`scripts/ops/test_pitr_drill.sh` **58/58** cases. **No pgrust Rust source change
was required and no pgrust recovery/archive bug was found**; this remains
experimental small-scale evidence and **not** production PITR.

### Harness additions

- `scripts/ops/pitr_drill.sh` adds:
  - `--target-timeline latest|N`: emits `recovery_target_timeline` for the
    disposable recovery (history files are fetched through `restore_command`).
  - `--expect-timeline N`: asserts the promoted target's timeline via
    `pg_walfile_name(pg_current_wal_lsn())` and checks the timeline history
    file(s) in the recovered `pg_wal` (`N.history`, plus `(N-1).history` for
    N > 2). `PITR_DRILL_OK` now includes `timeline=N` and
    `after_promote_sql=N`.
  - `--after-promote-sql SQL` (repeatable, experimental, requires
    `--experimental-pgrust`): runs SQL on the recovered disposable target
    after promotion and before verification (for writing new-timeline rows).
  - `--promote-archive DIR` (experimental, requires `--experimental-pgrust`):
    existing writable directory; the disposable promoted target runs with
    `archive_mode=on` and an atomic `archive_command` script writing to DIR.
    After `--after-promote-sql`, `pitr_drill.sh` captures `promoted_lsn`,
    writes a post-promotion marker transaction, calls `pg_switch_wal()`,
    waits for the promoted timeline history file and WAL segment(s), logs
    `captured promote target lsn as X/Y (promoted timeline N)`, and reports
    `promoted_lsn=X/Y` in `PITR_DRILL_OK`. `--wal-archive` remains read-only
    unless the caller explicitly passes the same directory as
    `--promote-archive`.
- `scripts/ci/live-pgrust-drills.sh --modes self-pitr` adds:
  - **Scenario 7 (multi-promotion timeline history):** takes a base backup of
    `public.self_pitr_timeline` (2 seed rows) on timeline 1; drill 1 inserts
    row 3 after the backup, recovers with `--target-timeline latest
    --expect-timeline 2`, inserts row 4 via `--after-promote-sql`, and
    archives timeline-2 WAL plus `00000002.history` via `--promote-archive`.
    The harness checks the history contents (`1` -> switchpoint) and
    timeline-2 segment, merges the timeline-1 and promoted archives, and runs
    drill 2 from the **same base backup** with `--target-lsn <promoted_lsn>
    --target-timeline latest --expect-timeline 3`; it asserts 4 rows (rows
    3 and 4 present), timeline 3, and both `00000003.history` and
    `00000002.history` in the recovered `pg_wal`.
  - **Corruption negatives (all must exit 1):** missing timeline history for
    explicit `--target-timeline 2` (`FATAL: recovery target timeline 2 does
    not exist`); corrupted archived `.pgrc` part bytes (all parts overwritten
    with garbage; `FATAL: pgrc: the file restored from the archive ... does
    not hold the referenced bytes`); truncated archived WAL segment
    (`FATAL: archive file "<name>" has wrong size: 21 instead of 16777216`);
    and a full-size zeroed/garbage WAL segment (`LOG: invalid magic number
    0000 ...` then `FATAL: recovery ended before configured recovery target
    was reached`).
- `scripts/ops/test_pitr_drill.sh` now runs **58 cases** (was 44): adds
  timeline validation/dry-run, experiment gating for `--after-promote-sql` /
  `--promote-archive`, empty SQL/missing/not-a-directory validation, and
  combined promote-archive dry-run.

### Live validation (W109 artifact, Linux arm64 Docker)

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T23:05:28Z–23:06:20Z (full run 43 s, `self-pitr` 42 s; gate 2 s) |
| Host / container | Docker 29.8.2 on macOS arm64, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie), non-root `postgres`, network not needed for this run |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin` mounted read-only at `/art` (`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, built from `7b966c5883`): `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `postgres` `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `psql` `24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`postgres`, `pg_basebackup`, `pg_verifybackup`, `psql` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w141-pitr-timeline`, branch `swarm/w141-pitr-timeline`, base `b3fefa20a3ee4b00735432d379c860c47c199a6c` |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w141-pitr/` (`env.txt`, `log-excerpts.txt`, `out/` reports/JSON/logs, `self-pitr-rundir/` with all sub-drill logs and kept archives) |

Container commands (worktree and artifact mounted read-only, reports in
`/out`):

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

Results (all exit 0): full run JSON `status=PASS`, 4 PASS / 0 FAIL / 0 SKIP,
43 s (`self-pitr` 42 s); gate JSON `status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL /
1 SKIP with `self-pitr` SKIP detail `pitr_drill.sh (exit 3)`; dry-run JSON
`status=DRY_RUN` with the planned `self-pitr` SKIP listing the new
multi-promotion/corruption scenarios; offline tests 58/58.

Exact sub-log highlights (kept under `w141-pitr/self-pitr-rundir/self-pitr/`):

```text
self-pitr-timeline-promote1.log:
  recovered target timeline: 2 (wal file 000000020000000000000015)
  timeline history file 00000002.history present in recovered pg_wal
  timeline 2 matches --expect-timeline
  executed --after-promote-sql #1 on recovered target
  wrote post-promotion marker transaction on recovered target for promoted_lsn=0/15012AF8
  promoted timeline history file 00000002.history is present in .../timeline-promote-archive
  promoted WAL segment 000000020000000000000015 is present in .../timeline-promote-archive
  captured promote target lsn as 0/15012AF8 (promoted timeline 2)
  table public.self_pitr_timeline: rows=4 (expected OK)
  PITR_DRILL_OK ... basebackup=existing target=time:... timeline=2 after_promote_sql=1 target_timeline=latest promoted_lsn=0/15012AF8 recovery_seconds=1 total_seconds=2
timeline-promote-archive/00000002.history:
  1	0/15004968	before 2026-12-22 23:05:58.433806+00
timeline-promote-archive/:
  00000002.history  000000020000000000000015

self-pitr-timeline-promote2.log:
  recovered target timeline: 3 (wal file 000000030000000000000015)
  timeline history file 00000003.history present in recovered pg_wal
  parent timeline history file 00000002.history present in recovered pg_wal
  timeline 3 matches --expect-timeline
  table public.self_pitr_timeline: rows=4 (expected OK)
  PITR_DRILL_OK ... basebackup=existing target=lsn:0/15012AF8 timeline=3 after_promote_sql=0 target_timeline=latest recovery_seconds=1 total_seconds=1

self-pitr-missing-timeline-history.log:
  FATAL: recovery target timeline 2 does not exist

self-pitr-columnar-ref-corrupt-part.log:
  FATAL: pgrc: the file restored from the archive for the reference at 0/1201D8D0 (base/5/pgrc_16492/tmp-840-2147483649.pgrct) does not hold the referenced bytes

self-pitr-truncated-segment.log:
  FATAL: archive file "000000010000000000000006" has wrong size: 21 instead of 16777216

self-pitr-garbage-segment.log:
  LOG: invalid magic number 0000 in WAL segment 000000010000000000000006, LSN 0/6000000, offset 0
  FATAL: recovery ended before configured recovery target was reached
```

### Findings, non-blockers, and remaining gaps (W141)

- **No pgrust blocker found; no Rust fix needed.** pgrust restored across
  two promotions using the archived timeline history and timeline-2 WAL from
  the same timeline-1 base backup, wrote the promoted timeline history/WAL
  with `archive_mode=on` after promotion, and failed loudly (nonzero/exit 1)
  for truncated/garbage WAL segments, corrupted archived `.pgrc` bytes, and a
  missing timeline history file. Existing scenarios/negatives remained green.
- **Still untested (remaining gaps):** extensions, tablespaces, large objects,
  long-running transactions, high-volume/MVCC scale, WALGEN-stamp
  missing-generation negative (the archived `.pgrc` part bytes corruption
  covers corrupt part content, not the separate WALGEN generation-stamp
  check), archive retention/pruning/backlog monitoring, ENOSPC/EIO/fsync/
  power loss, offsite/encryption, x86_64/release builds, hosted CI wiring, and
  RTO/RPO policy. `scripts/ci/verify-all.sh` help text and the experimental
  workflow comment still mention the historical 44-case count.
- **Still not production PITR evidence.** Native PostgreSQL 18 remains the
  supported PITR path; pgrust is `v0.4-beta` and the `self-pitr` mode remains
  gated/experimental.

### W141 cleanup

The `w141-pitr` container and all `/tmp` state inside it were removed after
capturing evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w141-pitr/`; no host packages
were installed, host `~/.cargo` was never mounted, and the main repository was
not touched.

## W143 addendum — extensions, large objects, long-running transactions, and tablespaces (2026-12-23)

Status: W143 extends the experimental `self-pitr` drill to **in-tree SQL-only
extensions, large objects, long-running transactions, and tablespaces**, live
validated on Linux **aarch64** Docker `postgres:18` with a fresh W143
fast-profile artifact built from the current tree (`c59b1b4758` plus W143
script/doc changes; no Rust source changes). Result: **PASS** for the full
experimental suite (4 PASS / 0 FAIL / 0 SKIP, 72 s total, `self-pitr` 70 s),
default gate **PASS_WITH_SKIPS** (3 PASS / 0 FAIL / 1 SKIP, `self-pitr` gate
exit 3), dry-run `DRY_RUN`, and offline `scripts/ops/test_pitr_drill.sh`
**71/71** cases (host and container). **No pgrust recovery/archive/LO/
tablespace/extension/long-transaction bug was found and no Rust fix was
required.** This remains experimental small-scale evidence and **not**
production PITR.

### Harness additions

- `scripts/ops/pitr_drill.sh` adds:
  - `--relocate-tablespaces` (fresh basebackup only; rejected with
    `--basebackup`): queries source user tablespaces with non-empty locations
    and passes `pg_basebackup -T LOCATION=<run-dir>/tablespaces/<oid>` for each.
    `--dry-run` lists each mapping; logs `tablespace map: source=... target=...`
    and reports `tablespaces=N` in `PITR_DRILL_OK`. The restored
    `pg_tblspc/<oid>` symlink resolves to the mapped disposable directory
    (removed with the run dir), while the `pg_tablespace` catalog keeps the
    original source location as in stock PostgreSQL base backups.
  - `--long-transaction-sql SQL` (repeatable, experimental, fresh basebackup
    only) and `--long-transaction-outcome abort|commit-before-target|
    commit-after-target` (default `abort`). `pitr_drill.sh` opens a background
    source `psql` session over a FIFO (`application_name=pitr_drill_long_tx`),
    sends `BEGIN` plus the SQL statements before `pg_basebackup`, and waits for
    `pg_stat_activity` state `idle in transaction` at a marker query before
    starting the backup. `abort` rolls back after verification (uncommitted
    rows/DDL must be absent after PITR); `commit-before-target` commits after a
    fresh backup/verify and before post-backup SQL/target capture (changes
    present); `commit-after-target` commits after target capture (changes
    excluded). Cleanup terminates the session and aborts any open transaction
    if the drill fails. `--dry-run` reports the planned statements/outcome and
    `PITR_DRILL_OK` reports `long_transaction_sql=N` plus
    `long_transaction_outcome=MODE`.
- `scripts/ci/live-pgrust-drills.sh --modes self-pitr` adds:
  - **Scenario 8 (in-tree SQL-only extension):** `CREATE EXTENSION intagg`,
    table `self_pitr_ext_items` seeded through `int_array_aggregate`, enum view
    `self_pitr_ext_view` using `int_array_enum`; post-backup insert/table
    `self_pitr_ext_after`, post-target row; recovery asserts extension version
    `1.1`, aggregate/enum functions usable, view rows=5, table rows 2/1, and
    post-target row excluded. `intagg` is the staged extension with no
    `module_pathname`/`LANGUAGE C` (pure SQL + internal builtins); library
    extensions such as `pgcrypto`/`hstore`/`uuid-ossp` are unavailable in this
    default fast-profile build (`could not access file`), because contrib
    runtime builtins are only compiled under `main_main/full`.
  - **Scenario 9 (large object):** creates LO 4242 with 3000 bytes
    (`repeat('LO-BEFORE-', 300)`, spanning multiple LO pages), appends
    `LO-AFTER` after backup plus creates LO 4243 via `lo_from_bytea`, and
    creates post-target LO 4244; recovery asserts exact `lo_get` bytes for
    4242/4243, post-target 4244 absent, references table rows=2, and join to
    `pg_largeobject_metadata`.
  - **Scenario 10a/10b/10c (long-running transactions):** separate fresh
    basebackups per outcome. `abort`: uncommitted insert plus DDL (ALTER on a
    separate pre-existing table and CREATE TABLE) held across `pg_basebackup`,
    target capture, recovery, and verification, then rolled back; recovery
    asserts rows=3 (no uncommitted row/column/table) and post-target row absent.
    `commit-before-target`: long transaction inserts row 2 and adds column
    `committed_before_col` after backup/verify and before target capture;
    recovery asserts it is present alongside post-backup row 3 and post-target
    row 4 excluded. `commit-after-target`: long transaction inserts row 2 and
    creates a table after target capture; recovery asserts row 2 and the table
    are excluded while post-backup row 3 is present.
  - **Scenario 11 (tablespace):** `CREATE TABLESPACE self_pitr_ts LOCATION
    <run-dir>/self-pitr/tablespace-src` and table+index in that tablespace;
    drill runs fresh `pg_basebackup` with `--relocate-tablespaces` mapping to
    `<pitr-run-dir>/tablespaces/16613`; recovery asserts table rows=2 with
    expected notes, post-target row excluded, `pg_tablespace` row exists,
    `pg_tablespace_location` is under `/tablespaces/`, and both table and index
    `pg_relation_filepath` start with `pg_tblspc/`.
- `scripts/ops/test_pitr_drill.sh` now runs **71 cases** (was 58): adds 13
  cases for `--relocate-tablespaces` basebackup conflict/dry-run/mapping,
  `--long-transaction-sql` experimental gating/empty SQL/outcome validation/
  missing outcome SQL/basebackup conflict/dry-run outcomes; stub psql handles
  `pg_tablespace_location`.

### Live validation (fresh W143 artifact, Linux arm64 Docker)

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-23T00:13:31Z–00:14:44Z (full run 72 s, `self-pitr` 70 s; gate 1 s) |
| Host / container | Docker 29.8.2 on macOS arm64, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie, official PG18.7 tools), non-root `postgres` |
| pgrust artifact | Fresh W143 fast-profile build in Docker `rust:1.96-bookworm` (`rustc 1.96.0`), `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12` -> `BUILD_RC=0`, 88 s (`Finished ... in 1m 27s`); isolated cargo volume, host `~/.cargo` not mounted. Artifact at `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w143-pitr/bin` mounted read-only at `/art`; 48 staged extension controls |
| Artifact hashes | `postgres` SHA-256 `50cd2ec2d78277c994c9ebaf8585a0d03cbb96cfa731fcf44de7ed2086ed318f`; `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`; `psql` `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a` (`bin/SHA256SUMS`) |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`postgres`, `pg_basebackup`, `pg_verifybackup`, `psql` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w143-pitr-objects`, branch `swarm/w143-pitr-objects`, base `c59b1b4758`, W143 script/test/doc edits only (no Rust edits) |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w143-pitr/` (`env.txt`, `log-excerpts.txt`, `README.md`, `logs/build.log`, `out/` reports/JSON/logs, `out/self-pitr-rundir/` kept run logs) |

Exact commands in the container (worktree/artifact read-only, reports in
`/out`):

```bash
docker exec w143-pitr-lab bash -lc 'cd /repo && bash scripts/ops/test_pitr_drill.sh'
docker exec w143-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json'
docker exec w143-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json'
docker exec w143-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --dry-run --report /out/self-pitr-dry-run.md \
  --json-report /out/self-pitr-dry-run.json'
```

Results (all exit 0): offline **71/71** host and container; full run JSON
`status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 72 s (`self-pitr` 70 s); gate JSON
`status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL / 1 SKIP with `self-pitr` SKIP detail
`pitr_drill.sh (exit 3)`; dry-run JSON `status=DRY_RUN` (1 PASS / 0 FAIL /
3 SKIP) listing the new extension/large-object/long-transaction/tablespace
scenarios.

Exact new sub-log highlights (kept under `w143-pitr/out/self-pitr-rundir/self-pitr/`):

```text
self-pitr-extension.log:
  table public.self_pitr_ext_items: rows=2 (expected OK)
  table public.self_pitr_ext_after: rows=1 (expected OK)
  --verify-sql #1..#8: OK
  PITR_DRILL_OK ... tables=2 verify_sql=8 ... after_target_sql=1 tablespaces=0 long_transaction_sql=0 recovery_seconds=1 total_seconds=1

self-pitr-large-object.log:
  table public.self_pitr_lo_refs: rows=2 (expected OK)
  --verify-sql #1..#6: OK
  PITR_DRILL_OK ... tables=1 verify_sql=6 ... after_target_sql=1 tablespaces=0 long_transaction_sql=0 recovery_seconds=1 total_seconds=1

self-pitr-longtx-abort.log:
  holding uncommitted long-running transaction open on source (2 SQL statement(s), outcome=abort)
  recovery promoted after 1s (pg_is_in_recovery=false)
  table public.self_pitr_longtx: rows=3 (expected OK)
  --verify-sql #1..#5: OK
  rolled back uncommitted long-running transaction on source after verification
  PITR_DRILL_OK ... long_transaction_sql=2 long_transaction_outcome=abort recovery_seconds=1 total_seconds=2

self-pitr-longtx-commit-before.log:
  committed long-running transaction on source before target capture
  table public.self_pitr_longtx_before: rows=3 (expected OK)
  --verify-sql #1..#4: OK
  PITR_DRILL_OK ... long_transaction_sql=2 long_transaction_outcome=commit-before-target recovery_seconds=1 total_seconds=1

self-pitr-longtx-commit-after.log:
  committed long-running transaction on source after target capture (must be excluded by recovery)
  table public.self_pitr_longtx_after: rows=2 (expected OK)
  --verify-sql #1..#3: OK
  PITR_DRILL_OK ... long_transaction_sql=2 long_transaction_outcome=commit-after-target recovery_seconds=1 total_seconds=1

self-pitr-tablespace.log:
  tablespace map: source=/tmp/pgrust-live-drills.6SvGK8/self-pitr/tablespace-src target=/tmp/pgrust-pitr-drill.KIjUdL/tablespaces/16613
  pg_verifybackup OK
  recovery promoted after 1s (pg_is_in_recovery=false)
  table public.self_pitr_ts_items: rows=2 (expected OK)
  --verify-sql #1..#6: OK
  PITR_DRILL_OK ... tables=1 verify_sql=6 ... after_target_sql=1 tablespaces=1 long_transaction_sql=0 recovery_seconds=1 total_seconds=1
```

### Findings, non-blockers, and remaining gaps (W143)

- **No pgrust blocker found; no Rust fix required.** pgrust restored
  in-tree SQL-only extension objects, large-object bytes (including multi-page
  LO 4242 plus post-backup LO 4243 and post-target exclusion), all three
  long-running-transaction outcomes with pg_stat_activity/FIFO coordination,
  and a relocated tablespace with table/index filepaths under `pg_tblspc` and
  rows present. Existing W43/W111/W116/W119/W126/W141 scenarios and negatives
  remained green.
- **Tablespace mapping is required for stock `pg_basebackup`:** with a live
  tablespace directory, plain `pg_basebackup -D` failed with `directory
  ".../tablespace-src" exists but is not empty`; `--relocate-tablespaces`
  passes `-T source=<run-dir>/tablespaces/<oid>` and both `pg_verifybackup` and
  pgrust recovery succeed. This is standard PostgreSQL basebackup behavior
  handled by the harness, not a pgrust recovery bug. The recovered catalog
  still records the original source location; only the `pg_tblspc` symlink
  resolves to the mapped disposable directory.
- **Extension coverage is SQL-only by design in this default build:** the
  fast-profile artifact stages 48 controls but `CREATE EXTENSION pgcrypto` /
  `hstore` / `uuid-ossp` fail with `could not access file` because the contrib
  runtime builtins are feature-gated under `main_main/full`; `intagg` works
  because it is pure SQL + internal builtins. PITR of library-backed extensions
  (`pgcrypto`/`hstore`/etc.) remains untested here (W48 validated extension
  creation/use on a full-feature binary, not PITR); use a `--features
  main_main/full` artifact for that follow-up.
- **Harness lessons (not pgrust defects):** pgrust (like PostgreSQL) rejects
  `CREATE TABLESPACE` inside a multi-statement `psql -c` implicit transaction
  block, so the harness issues it as a separate command; an initial long-tx
  abort scenario ran `ALTER TABLE` on the same table a post-backup insert
  targeted, blocking on the expected `AccessExclusiveLock`, so the scenario
  alters a separate table. The commit-before-target hook runs immediately after
  basebackup/verify (before post-backup SQL) so committed DDL is visible to
  subsequent source SQL.
- **Still untested (remaining gaps):** library-backed extension PITR
  (`pgcrypto`/`hstore`/etc. on a full-feature build), multiple tablespaces or
  `CREATE TABLESPACE` after backup, very large/multi-GB LOs or `lo_import`/
  `lo_export` filesystem paths, WALGEN-stamp missing-generation negative (the
  archived `.pgrc` part corruption covers corrupt part content, not the
  WALGEN generation-stamp check), high-volume/MVCC/columnar scale, prepared/
  two-phase xacts or error-injected long transactions, archive retention/
  pruning/backlog monitoring, ENOSPC/EIO/fsync/power loss, offsite/encryption,
  x86_64/release builds, hosted CI wiring (workflow/verify-all comments still
  mention older case counts), and RTO/RPO policy.
- **Still not production PITR evidence.** Native PostgreSQL 18 remains the
  supported PITR path; pgrust is `v0.4-beta` and the `self-pitr` mode remains
  gated/experimental.

### W143 cleanup

The `w143-pitr-lab` and `w143-build` containers, isolated cargo volume, and
all `/tmp` state inside containers were removed after capturing evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w143-pitr/`; no host packages
were installed, host `~/.cargo` was never mounted, and the main repository was
not touched.

## W146 addendum — full-feature library-backed extension PITR and WALGEN investigation (2026-12-23)

Status: W146 validated the experimental `self-pitr` path on a fresh Linux
**aarch64** fast-profile artifact built with `--features main_main/full`,
adding **library-backed in-tree extension PITR** (`pgcrypto` 1.4, `hstore`
1.8, `uuid-ossp` 1.1) and a fail-closed `--require-library-extensions` option.
Result: **PASS** for the full experimental suite (4 PASS / 0 FAIL / 0 SKIP,
79 s, `self-pitr` 78 s), default gate **PASS_WITH_SKIPS** (3 PASS / 0 FAIL /
1 SKIP, `self-pitr` gate exit 3), dry-run **DRY_RUN**, full
`core,columnar,health,supervisor` smoke PASS (11 PASS / 0 FAIL / 0 SKIP), and
offline `scripts/ops/test_pitr_drill.sh` **79/79** cases (host and container).
**No pgrust extension/backup/recovery Rust bug was found and no Rust fix was
required.** This remains experimental small-scale evidence and **not**
production PITR.

### Harness additions

- `scripts/ops/pitr_drill.sh` adds repeatable `--verify-extension
  NAME[=VERSION]` (for example `--verify-extension pgcrypto=1.4`). After
  recovery it queries the recovered target's `pg_extension`, fails if the
  extension is absent or has the wrong version, logs
  `extension NAME: version V (expected OK)`, prints the planned check in
  `--dry-run`, and reports `extensions=N` in `PITR_DRILL_OK`.
- `scripts/ci/live-pgrust-drills.sh --modes self-pitr` adds **Scenario 12
  (library-backed in-tree extensions)**. It creates `pgcrypto`, `hstore`, and
  `uuid-ossp`; creates table `public.self_pitr_libext_items` with `hstore`,
  `uuid`, and `bytea` columns plus btree (digest) and GIN (`hstore`) indexes
  and a custom SQL function `public.self_pitr_libext_hmac` wrapping
  `hmac()`; after backup it inserts row 2 (digest/hmac/AES/hstore/uuid),
  creates a post-backup `uid` index and `public.self_pitr_libext_after`
  table/row; after target capture it inserts post-target row 3 and table row
  2 that must be excluded. Recovery verifies extension versions via
  `--verify-extension`, `digest('abc','sha256')`, hmac wrapper equivalence,
  AES-CBC decrypt round-trips, `hstore` `->`/`@>`, deterministic
  `uuid_generate_v5`, both tables/rows, all three indexes, and post-target
  exclusion. The scenario runs before the tablespace scenario so its fresh
  `pg_basebackup` is not blocked by the live source tablespace directory
  (the W143 `pg_basebackup` tablespace-relocation lesson).
- On an artifact without contrib runtime builtins (default fast-profile
  build), Scenario 12 records `library-backed extension PITR skipped (artifact
  lacks contrib runtime builtins: ERROR: could not access file "pgcrypto":
  No such file or directory ...)` in the step detail instead of claiming
  coverage. `--require-library-extensions` (requires
  `--experimental-pgrust-pitr`) makes that condition a hard FAIL so a
  full-feature run cannot silently skip extension coverage.
- `scripts/ops/test_pitr_drill.sh` now runs **79 cases** (was 71): adds 8
  `--verify-extension` help/validation/empty/invalid/version/dry-run cases.

### Live validation (fresh W146 full-feature artifact, Linux arm64 Docker)

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-23T00:28:27Z–00:29:46Z (full run 79 s, `self-pitr` 78 s; gate 2 s at 00:29:58Z–00:30:00Z; dry-run 00:30:01Z) |
| Host / container | Docker 29.8.2 on macOS arm64, `postgres:18` image `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579` (Debian 13 trixie, official PG18.7 tools), non-root `postgres` |
| Build | Docker `rust:1.96-bookworm` (`rustc 1.96.0`), installed `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates`; isolated `w146-cargo-home`/`w146-cargo-target` volumes (host `~/.cargo` not mounted); `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql --features main_main/full -j 12` -> `BUILD_RC=0`, 106 s (`Finished ... in 1m 46s`) |
| pgrust artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w146-pitr-full/bin` mounted read-only at `/art`; 48 staged extension controls; `main_main/full` (cjk-encodings, pgcrypto, contrib, parquet-codecs, snowball-languages, vendored-openssl) |
| Artifact hashes | `postgres` SHA-256 `bd9fc67302207ae4223bae64fc205512d6a8a151f3a842335435fd5dfac910ea`; `initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`; `psql` `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a` (`bin/SHA256SUMS`) |
| Official PG18 tools | `/usr/lib/postgresql/18/bin` (`postgres`, `pg_basebackup`, `pg_verifybackup`, `psql` 18.7 Debian 18.7-1.pgdg13+5) |
| Repository state | worktree `/Users/nx3/ws_outrepo/pgrust-wt/w146-full-ext-pitr`, branch `swarm/w146-full-ext-pitr`, base `5050df4ca3`, W146 script/test/doc edits only (no Rust edits) |
| Evidence outside repo | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w146-pitr-full/` (`env.txt`, `log-excerpts.txt`, `README.md`, `logs/build.log`, `out/` reports/JSON/logs/kept run dir, `out/default-artifact/`) |

Exact commands in the container (worktree/artifact read-only, reports in
`/out`):

```bash
docker exec w146-pitr-lab bash -lc 'cd /repo && bash scripts/ops/test_pitr_drill.sh'
docker exec w146-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --require-library-extensions --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json'
docker exec w146-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json'
docker exec w146-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --require-library-extensions --dry-run \
  --report /out/self-pitr-dry-run.md --json-report /out/self-pitr-dry-run.json'
docker exec w146-pitr-lab bash -lc 'cd /repo && bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes core,columnar,health,supervisor \
  --timeout 180 --report /out/full-smoke.md --json-report /out/full-smoke.json'
```

Results (all exit 0): offline **79/79** host and container; full run JSON
`status=PASS`, 4 PASS / 0 FAIL / 0 SKIP, 79 s (`self-pitr` 78 s); gate JSON
`status=PASS_WITH_SKIPS`, 3 PASS / 0 FAIL / 1 SKIP with `self-pitr` SKIP detail
`pitr_drill.sh (exit 3)`; dry-run JSON `status=DRY_RUN` (1 PASS / 0 FAIL /
3 SKIP) listing the library-backed extension scenario/`--verify-extension`;
full smoke JSON PASS 11/0/0.

Exact library-extension sub-log highlights (kept under
`w146-pitr-full/out/self-pitr-rundir/self-pitr/self-pitr-library-extensions.log`):

```text
pitr_drill.sh: pg_verifybackup OK
pitr_drill.sh: recovery promoted after 1s (pg_is_in_recovery=false)
pitr_drill.sh: table public.self_pitr_libext_items: rows=2 (expected OK)
pitr_drill.sh: table public.self_pitr_libext_after: rows=1 (expected OK)
pitr_drill.sh: --verify-sql #1..#12: OK
pitr_drill.sh: extension pgcrypto: version 1.4 (expected OK)
pitr_drill.sh: extension hstore: version 1.8 (expected OK)
pitr_drill.sh: extension uuid-ossp: version 1.1 (expected OK)
pitr_drill.sh: PITR_DRILL_OK ... basebackup=fresh target=time:2026-12-23 00:29:33.507598+00 verify_db=postgres tables=2 verify_sql=12 ... after_target_sql=1 ... timeline=2 ... extensions=3 tablespaces=0 ... recovery_seconds=1 total_seconds=1
```

Default-artifact compatibility check (W143 default fast-profile artifact,
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w143-pitr/bin`, current W146
harness, `--modes self-pitr --experimental-pgrust-pitr` without
`--require-library-extensions`): exit 0, `self-pitr` PASS (66 s) with explicit
detail `library-backed extension PITR skipped (artifact lacks contrib runtime
builtins: ERROR: could not access file "pgcrypto": No such file or directory
CONTEXT: SQL statement "CREATE FUNCTION digest(text, text) ..." extension
script file "pgcrypto--1.3.sql", near line 6)`. Re-running that default
artifact with `--require-library-extensions` failed closed as intended (exit 1,
`self-pitr` FAIL with the same exact load error). `--require-library-extensions`
without `--experimental-pgrust-pitr` exits 2 with a usage error.

### WALGEN generation-stamp investigation

The W143 next suggestion to add a live **WALGEN-stamp missing-generation**
recovery negative was investigated and is **not feasible in the current tree
without implementing the mechanism**: `pgrc_am::walgen` defines `WalGen`,
`WALGEN` encode/decode, and `missing_generation` (unit-tested only);
`catalog/storage_xlog` and `rmgrdesc` handle redo/description of
`XLOG_SMGR_TABLE_DIR_GEN` (`0x80`) and write a `WALGEN` file; but no code in
the repository emits `XLOG_SMGR_TABLE_DIR_GEN` on publish (the `pgrc_am`
Cargo comment references a `standby.rs log_published_generation` that is not
present) and no catalog loader reads `WALGEN` or calls `missing_generation`.
A live full-feature run with published `pgrcolumnar` tables left no `WALGEN`
file under the source data directory. The W149 follow-up then wired the publish producer and catalog loader:
logged publishes emit `XLOG_SMGR_TABLE_DIR_GEN` and write `WALGEN`, the loader
validates it against manifests/parts, and live recovery preserves/rebuilds it
while removed/truncated/missing-generation/mismatched stamps fail loudly.
See `docs/production/pitr-pgrust-live-results.md` W149 addendum.

### Findings, non-blockers, and remaining gaps (W146)

- **No pgrust blocker found; no Rust fix required.** Full-feature pgrust
  created and used `pgcrypto`/`hstore`/`uuid-ossp` (including custom SQL
  wrapper function, btree + GIN hstore indexes, AES-CBC encrypt/decrypt, hstore
  containment, deterministic UUID v5), archived/restored them through a fresh
  basebackup + WAL PITR into a pgrust target, verified extension versions and
  data, and excluded post-target rows. Existing intagg/LO/long-tx/tablespace/
  timeline/columnar/negatives scenarios stayed green.
- **Harness ordering bug found and fixed during W146:** running the new
  extension scenario after the tablespace scenario made fresh `pg_basebackup`
  fail with `directory ".../tablespace-src" exists but is not empty`; moving
  Scenario 12 before Scenario 11 fixed it (standard PostgreSQL behavior, not a
  pgrust bug).
- **Default artifact behavior is explicit:** non-full builds skip library
  extension PITR with the exact load error; use `--require-library-extensions`
  for full-artifact gates/CI so missing contrib runtime fails closed.
- **Still untested (remaining gaps):** WALGEN-stamp missing-generation negative
  (unwired mechanism above), other/contrib extension upgrade scripts and
  `shared_preload_libraries` extensions (for example `pg_cron`/`pg_stat_statements`),
  multiple/large tablespaces, multi-GB/import-export LOs, high-volume/MVCC/
  columnar scale, prepared/two-phase xacts, archive retention/pruning/backlog
  monitoring, ENOSPC/EIO/fsync/power loss, offsite/encryption, x86_64/release
  builds, hosted CI wiring (the weekly experimental workflow still uses the
  default-feature artifact and does not pass `--require-library-extensions`),
  and RTO/RPO policy.
- **Still not production PITR evidence.** Native PostgreSQL 18 remains the
  supported PITR path; pgrust is `v0.4-beta` and the `self-pitr` mode remains
  gated/experimental.

### W146 cleanup

The `w146-build`, `w146-pitr-lab`, and `w146-default-lab` containers,
isolated cargo volumes, and all `/tmp` state inside containers were removed
after capturing evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w146-pitr-full/`; no host
packages were installed, host `~/.cargo` was never mounted, and the main
repository was not touched.

## W149 addendum — WALGEN publication/loader wiring and live PITR negatives (2026-12-23)

Status: W149 wired the documented D3150 `WALGEN` generation stamp end to end:
every logged columnar publish emits `XLOG_SMGR_TABLE_DIR_GEN` (`RM_SMGR`,
info `0x80`) with the `WalGen` payload and writes/replaces `dir/WALGEN`
through `WALGEN.tmp` + durable rename; catalog load reads and validates the
stamp against manifests/parts, failing loudly (typed `ERRCODE_DATA_CORRUPTED`)
on missing/corrupt/missing-generation/mismatched stamps. Result on a fresh
Linux **aarch64** fast-profile artifact (`main_main`, `initdb`, `psql`,
`pg_waldump_cli`; default features): all live WALGEN checks **PASS**,
existing `columnar,self-pitr` harness **PASS 5/0/0** (85 s), and unit/offline
suites green. Experimental small-scale evidence, **not** production PITR.

### Implementation and legacy policy

- **Producer** (`pgrc_write::publish::publish_with_files` + `WalSink::publish_gen`):
  after the `PUBLISH` record/apply and only for a WAL-logging sink
  (`sink.logs()`), the publisher inserts `XLOG_SMGR_TABLE_DIR_GEN`
  (`pgrc_wal::insert::XlogSink`, `RM_SMGR_ID = 2`,
  `XLOG_SMGR_TABLE_DIR_GEN | XLR_SPECIAL_REL_UPDATE`) and runs the stamp
  write inside one `DELAY_CHKPT_START` critical section; a no-xid publisher
  flushes the SMGR record before applying, like its PUBLISH record. Payload is
  the 12-byte relation locator (native-endian, matching `storage_xlog` redo)
  followed by `WalGen`'s 32-byte little-endian `(gen, publisher_fxid,
  base_gen, base_publisher_fxid)`; the base publisher comes from the base
  manifest. `pgrc_write::plan::write_dir_gen` writes `WALGEN.tmp`, fsyncs it,
  renames to `WALGEN` and fsyncs the directory (the same effect as
  `storage_xlog::redo_table_dir_gen`). `WALGEN.tmp` is removed by
  end-of-recovery cleanup; `WALGEN` is preserved and carried by the normal
  directory copy/basebackup paths.
- **Stamp type** moved to `pgrc_format::wal::WalGen` (re-exported from
  `pgrc_am::walgen` so existing paths remain), with structural validation
  (`check_entries`: 1-2 entries, positive gen/publisher, base below latest).
- **Legacy policy** (`MANIFEST_RESERVED_WALGEN = 1` in
  `ManifestHeader::reserved`, no format-version bump): logged publishers set
  the bit and inherit it from their base. A directory whose manifests carry
  the bit requires a present, valid `WALGEN`; pre-existing/seldom-used
  directories with no stamped manifest (legacy v0.4/pre-D3150, or unlogged/
  no-WAL sinks) may omit it and still load. Removing `WALGEN` after a stamped
  publish is therefore detected, while untouched legacy directories remain
  readable. Older binaries ignore the reserved field; format policy documented
  in `docs/architecture/format-and-upgrade-policy.md`.
- **Loader** (`pgrc_am::catalog::load_dir_with`): reads `WALGEN` (absent is
  allowed only when no kept manifest has the reserved bit), rejects malformed
  or structurally invalid stamps, calls `missing_generation(entries,
  effective_committed_gen, committed)` so a committed entry above the
  effective generation fails with `missing_generation` (missing files), and
  cross-checks entry generation/publisher against loaded manifests (and an
  existing on-disk base/earlier manifest), the effective manifest's
  `prev_gen`/base chain, and checks a stale stamp when the effective manifest
  is stamped. A load refusal keeps the existing server startup-loudness
  contract: `prime_columnar` records the typed error, logs a WARNING, and any
  statement resolving the relation fails with that error (`missing_generation`
  / `WALGEN is corrupt or truncated` / mismatch), never an empty/stale table.
- **Tests added:** `pgrc_write` producer/order and WALGEN chain asserts
  (including `PUBLISH` then `TABLE_DIR_GEN` per publish and stamped manifests);
  `pgrc_wal` payload layout and model redo of the stamp; `pgrc_am` loader
  validation matrix (legacy optional, stamped missing/corrupt/truncated,
  missing generation, publisher/base-chain mismatch, matching chain load);
  `storage_xlog`/`rmgrdesc` redo and description paths retained and live
  exercised; QA model (`walmodel`) carries the stamp through crash/replay and
  residue checks require it for stamped generations.

### Live validation (fresh W149 fast-profile artifact, Linux arm64 Docker)

| Item | Value |
|---|---|
| Build | Docker `rust:1.96-bookworm` (image `rustc 1.96.1`, offline cargo registry snapshot); `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql -j 12` `BUILD_RC=0` (1m 23s) + `-p pg_waldump_cli` `PGWDUMP_RC=0` (18.86s) |
| Worktree / base | `/Users/nx3/ws_outrepo/pgrust-wt/w149-walgen-wiring`, branch `swarm/w149-walgen-wiring`, base `cefe243c0a` |
| Artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w149-walgen/bin`: `postgres` `7ed600e63aebb7cb482f6c3fd05e4b5605e34d87ba9146616f935f7db0a6edd4`, `initdb` `ada3506b...eef95ab`, `psql` `0b23fd73...e777a`, `pg_waldump` `17133312...87db` (`SHA256SUMS`); incremental rebuild log `build-revalidate.log` |
| Live runtime | `postgres:18` official tools 18.7; `initdb -D ... --no-locale --encoding UTF8 -U postgres -A trust`; source `wal_level=logical archive_mode=on`, Unix socket only; `/art/pg_waldump` |
| Evidence | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w149-walgen/` (`env.txt`, `README.md`, `logs/build.log`, `out/live-walgen.sh`, `out/live-console.log`, `out/live-run/`, `out/live-smoke/`) |

Live sequence: created `public.walgen_t` `USING pgrcolumnar`, inserted 5 rows
with `pgrc_flush` and `pgrc_compact` (WALGEN ended at generations 6/7,
publishers 759), took BASE1 (`pg_basebackup -X stream -c fast`,
`pg_verifybackup` OK; WALGEN `(6 759, 7 759)`), published post-backup row 6
(generation 10, WALGEN `(9 760, 10 760)`), archived WAL via `pg_switch_wal`,
and took BASE2. `pg_waldump` over archived WAL showed 10 `Storage`
`TABLE_DIR_GEN` records with full chain fields, e.g.:

```text
rmgr: Storage len (rec/tot): 70/70, tx: 757, lsn: 0/01BACA38, prev 0/01BAC988,
  desc: TABLE_DIR_GEN base/16384/pgrc_16388 gen 1 publisher 757 base 0 base publisher 0
rmgr: Storage len (rec/tot): 70/70, tx: 760, lsn: 0/03006708, prev 0/03006600,
  desc: TABLE_DIR_GEN base/16384/pgrc_16388 gen 10 publisher 760 base 9 base publisher 760
```

Recovery results (all in `out/live-run/`):

- **Positive preserve (BASE1 + archived WAL to target time):** promoted,
  rows=6:21, `WALGEN` preserved `(9 760, 10 760)`.
- **Positive rebuild (BASE1 with table-dir `WALGEN` deleted before restore):**
  promoted, rows=6:21, redo of `XLOG_SMGR_TABLE_DIR_GEN` recreated `WALGEN`
  with `(9 760, 10 760)`. (At the hot-standby consistency point before redo
  reached the post-backup stamp the loader logged the expected refusal; the
  post-promotion catalog served the relation and the redo-rebuilt stamp.)
- **Negatives (BASE2 copy; no post-backup `TABLE_DIR_GEN` to replay), each
  psql exit 1 with the typed catalog refusal:**
  - `WALGEN` removed: `missing_generation: ... has no WALGEN stamp for its
    stamped generation 10`.
  - `WALGEN` truncated: `.../WALGEN is corrupt or truncated`.
  - `WALGEN` rewritten to name committed generation 11 above effective 10:
    `missing_generation: ... names committed generation 11 above effective
    generation 10; its files are missing`.
  - one `part-*.pgrc` removed: `pgrc read: io error at part open (errno 2)`.
- **Normal harness:** `scripts/ci/live-pgrust-drills.sh --modes
  columnar,self-pitr --experimental-pgrust-pitr` on the same artifact:
  `PASS 5/0/0` in 85 s (`self-pitr` 83 s; default artifact explicitly skipped
  library-backed extensions), `out/live-smoke/report.{md,json}`.

### Offline verification and remaining gaps (W149)

- Offline: `pgrc_write` 317 passed / 1 ignored, `pgrc_am` 223 passed / 6
  ignored, `pgrc_wal` 22 passed, `pgrc_qa_suite` 43 passed, `pgrc_format` 174
  passed / 3 ignored; `storage_xlog` 3, `rmgrdesc` 6 + `rmgr` 2,
  `catalog_storage` 8 lib + 1 integration passed; `cargo fmt --all -- --check`
  passed for changed files; `cargo clippy --no-deps --lib -- -D warnings` on
  changed crates passed (pre-existing unrelated `pgrc_qa` test clippy lint
  `needless_range_loop` in `dml_compaction.rs` remains); `cargo metadata
  --no-deps --locked` OK; `git diff --check` OK.
- **Remaining gaps:** no live hot-standby streaming/failover drill for
  WALGEN (only recovery/PITR); no multi-table/DDL/TRUNCATE/rewrite/POWER-LOSS/
  fsync-fault WALGEN soak; `WALGEN` is not emitted by `NoWal`/unlogged sinks
  (legacy optional policy); artifact build used container `rustc 1.96.1`
  rather than pinned 1.96.0 (code/tests also run on host pinned toolchain);
  full-feature extension PITR was not rerun on this W149 artifact (W146
  artifact/full-feature coverage remains separate); same broader PITR gaps
  (scale, `shared_preload_libraries`, multi-GB LOs, tablespaces, x86_64/
  release, archive retention/offsite/encryption, scheduled CI, RTO/RPO)
  remain open. WALGEN checks are experimental fail-loud validation, not a
  repair path.

## W153 addendum — full-feature extension PITR on W149+ WALGEN tree and workflow full-artifact wiring (2026-12-23)

Status: W153 reran the experimental full-feature extension `self-pitr` drill
on a **fresh current Linux aarch64 artifact** built from base `afc16a8350`
(which includes W149 WALGEN publish/loader wiring plus W150/W151). Result:
experimental `self-pitr` **PASS** (4 PASS / 0 FAIL / 0 SKIP, 53 s,
`self-pitr` 53 s) with `--experimental-pgrust-pitr
--require-library-extensions`; default gate **PASS_WITH_SKIPS** (3 PASS /
0 FAIL / 1 SKIP, `self-pitr` SKIP via `pitr_drill.sh` exit 3); dry-run
**DRY_RUN** (1 PASS / 0 FAIL / 3 SKIP); `--require-library-extensions`
without `--experimental-pgrust-pitr` exits 2 usage error; full
`core,columnar,health,supervisor` smoke **PASS 11/0/0**; offline
`scripts/ops/test_pitr_drill.sh` **79/79** inside `postgres:18`. **No pgrust
extension/PITR/columnar-WALGEN bug was found and no Rust fix was required.**
This remains experimental small-scale evidence and **not** production PITR.

### Build and artifact (latest W149+ code)

Docker `rust:1.96-bookworm` (`rustc 1.96.0`), isolated named cargo
home/target volumes (host `~/.cargo` never mounted), apt `build-essential
pkg-config libre2-dev libssl-dev python3 procps ca-certificates perl`:
`cargo build --locked --profile fast-profile -p main_main -p initdb -p psql
-p pg_controldata_cli -p pg_checksums_cli -p pg_waldump_cli --features
main_main/full -j 12` -> `BUILD_RC=0`, 96 s (`Finished ... in 1m 36s`),
48 staged extension controls. Artifact
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/bin` hashes
(`SHA256SUMS`): `postgres`
`4818f18662c43a7640990f1891ea71932a00c1bfb58f7f2b49461cbcb863cd1a`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql` `6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a`,
`pg_controldata`
`291ebb20698f5f60d3d89327574f636c19fda3fbd7208f88d7592c0c837bfc86`,
`pg_checksums`
`6b599a94f69de31d4949c55ebcfe6b9031d35eb49c76b77507d1c57b4a7fd93e`,
`pg_waldump`
`ab48e78c1c293334495620281418623fb615f87e4abd4c7e8e0201e13cbb259e`.

Live container: `postgres:18` image
`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
(non-root `postgres`, `--network none`, official PG18.7 tools in
`/usr/lib/postgresql/18/bin`, read-only repo/artifact mounts, evidence at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/`). Exact
commands/results:

```bash
bash scripts/ops/test_pitr_drill.sh  # 79/79 PASS
bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --require-library-extensions --timeout 60 --keep \
  --report /out/self-pitr-report.md --json-report /out/self-pitr-report.json
# exit 0, PASS 4/0/0, 53 s (self-pitr 53 s)
bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --timeout 60 --report /out/self-pitr-gate.md --json-report /out/self-pitr-gate.json
# exit 0, PASS_WITH_SKIPS 3/0/1 (self-pitr SKIP via pitr_drill.sh exit 3)
bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin --modes self-pitr \
  --experimental-pgrust-pitr --require-library-extensions --dry-run \
  --report /out/self-pitr-dry-run.md --json-report /out/self-pitr-dry-run.json
# exit 0, DRY_RUN 1/0/3
bash scripts/ci/live-pgrust-drills.sh \
  --bin-dir /art --pg-bin /usr/lib/postgresql/18/bin \
  --modes core,columnar,health,supervisor --timeout 180 \
  --report /out/full-smoke.md --json-report /out/full-smoke.json
# exit 0, PASS 11/0/0
```

Library extension sub-log highlights
(`out/self-pitr-rundir/self-pitr/self-pitr-library-extensions.log`):
`pg_verifybackup OK`; `table public.self_pitr_libext_items: rows=2 (expected
OK)`; `table public.self_pitr_libext_after: rows=1 (expected OK)`;
`--verify-sql #1..#12: OK`; `extension pgcrypto: version 1.4 (expected OK)`;
`extension hstore: version 1.8 (expected OK)`; `extension uuid-ossp: version
1.1 (expected OK)`; `PITR_DRILL_OK ... basebackup=fresh ... tables=2
verify_sql=12 ... after_target_sql=1 ... timeline=2 ... extensions=3 ...`.
The full run also passed intagg, large-object, three long-transaction
outcomes, relocated tablespace, timeline 1->2->3, columnar/by-reference, and
all expected negatives.

WALGEN presence on the W149+ tree: the run's source data dirs and base
backups contained WALGEN stamps from logged columnar publishes (for example
`base/5/pgrc_16422/WALGEN` `pgrc-walgen 1` entries `8 780` / `9 782`,
`base/5/pgrc_16492/WALGEN` entries `9 786` / `10 788`, and by-reference
basebackup later `2 783` / `3 783`). Both `self_pitr_columnar` and
`self_pitr_columnar_ref` recovered and verified rows/AM with no WALGEN load
refusal. This revalidates W149 WALGEN publish/loader behavior on a
full-feature build through the normal self-PITR harness (W149's dedicated
preserve/rebuild/negative WALGEN drill remains separate).

### Workflow/gating changes (W153)

- `.github/workflows/experimental-live-drills.yml`: `build-artifact` now builds
  all six binaries with `--features main_main/full`, fails closed if
  `share/extension/{pgcrypto,hstore,uuid-ossp,intagg}.control` are missing
  before/after staging, and uploads the same
  `pgrust-fast-profile-experimental` artifact (shared by replication/sync-rep/
  split-brain, which now also use full features; their commands are
  unchanged). The experimental `self-pitr` container command now passes
  `--require-library-extensions`; the default-gate step remains without the
  experimental flag and must stay `PASS_WITH_SKIPS`/exit 3. Reports/logs are
  still uploaded (`experimental-self-pitr-report`, 30 days).
- `scripts/ci/experimental_report.py self-pitr` now fails closed if the step
  detail says `library-backed extension PITR skipped` or lacks the
  `library-backed extensions pgcrypto=1.4/hstore=1.8/uuid-ossp=1.1` coverage
  marker. Validated: W153 full report accepted (exit 0), W149 default-feature
  report rejected (exit 1) with the skipped-extension error.
- Local validation: the workflow self-pitr container steps (offline tests,
  default gate, experimental run with `--require-library-extensions`) were
  executed against the fresh W153 artifact in Docker `postgres:18`;
  `actionlint`, `bash -n`, `shellcheck`, `verify-all.sh` lanes
  (`script-lint`, `script-dry-runs`, `doc-paths`, `security-ratchet`) and
  `git diff --check` passed. **Hosted Actions dispatch remains blocked**
  (`HTTP 422 Actions has been disabled for this repository`); no hosted run is
  claimed.

### Remaining gaps (W153)

Still experimental small-scale evidence, **not production PITR**: WALGEN
hot-standby/streaming failover, multi-table/DDL/TRUNCATE/rewrite and
multi-generation crash/power-loss/fsync soak; other extensions (including
`shared_preload_libraries` such as `pg_cron`/`pg_stat_statements` and upgrade
scripts); multiple/large tablespaces; multi-GB/import-export LOs;
high-volume/MVCC/columnar scale; prepared/two-phase transactions; archive
retention/pruning/backlog monitoring; ENOSPC/EIO/fsync/power loss;
offsite/encryption; x86_64/release builds; RTO/RPO policy; and hosted CI
execution (Actions disabled for the repository). See the W153 evidence
directory above. Native PostgreSQL 18 remains the supported PITR path.

## W152 addendum — WALGEN lifecycle, hot-standby streaming, failover and recovery negatives (2026-12-23)

Status: W152 added `scripts/replication/walgen_lifecycle_drill.sh` (disposable
pgrust WALGEN lifecycle/hot-standby/failover drill) with `--check`/validation
cases in `scripts/replication/test_replication_drills.sh` (49 offline cases
total, 15 new) and ran it live on Linux **aarch64** against the existing W149
fast-profile artifact (`postgres` SHA-256 `7ed600e6...`; the binary includes
the WALGEN producer/loader code). All 18 live stages **PASS**; the default
gated run exits 3 and `--no-promote` exits 0 as documented. **No pgrust
WALGEN/hot-standby/DDL/reclaim bug was found and no Rust change was needed.**
This is experimental small-scale fail-loud evidence, **not** production PITR;
fsync/EIO/ENOSPC/power-loss fault injection remains open (the crash stage is
SIGQUIT recovery, not fsync fault injection).

### Live validation (W152)

| Item | Value |
|---|---|
| Worktree / base | `/Users/nx3/ws_outrepo/pgrust-wt/w152-walgen-lifecycle`, branch `swarm/w152-walgen-lifecycle`, base `afc16a8350` (includes W149 `83422fa510`) |
| Artifact | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w152-walgen/bin` (copied from the W149 artifact; `sha256sum -c SHA256SUMS` OK): `postgres` `7ed600e63aebb7cb482f6c3fd05e4b5605e34d87ba9146616f935f7db0a6edd4`, `initdb` `ada3506b...eef95ab`, `psql` `0b23fd73...e777a`, `pg_waldump` `17133312...87db` |
| Live runtime | `postgres:18` image (`5bf055c7e002...`), official PG18.7 tools `/usr/lib/postgresql/18/bin` (`psql`/`pg_basebackup`/`pg_verifybackup`), non-root `postgres` user, `io_method=sync`, `max_stack_depth=60000`, ports `55481`/`55482` |
| Command | `docker run --rm --user postgres --name w152-live -v /Users/nx3/ws_outrepo/pgrust-wt/w152-walgen-lifecycle:/repo:ro -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w152-walgen/bin:/art:ro -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w152-walgen/out:/out -e ART=/art postgres:18 bash -c 'bash /repo/scripts/replication/walgen_lifecycle_drill.sh --artifact-dir /art --pg-bin /usr/lib/postgresql/18/bin --work-dir /tmp --evidence-dir /out/live-run --experimental-pgrust-promote > /out/live-console.log 2>&1'` |
| Evidence | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w152-walgen/` (`README.md`, `env.txt`, `out/live-console.log`, `out/live-run/`, `out/live-gated.log` + `live-gated/`, `out/live-no-promote.log` + `live-no-promote/`, `out/live-walgen-lifecycle.sh`) |
| Live result | `ALL WALGEN LIFECYCLE CHECKS PASSED` (exit 0); 18 PASS lines in `out/live-run/summary.txt` |

Live stages (all seconds/values from `out/live-run/summary.txt`):

- **Multi-table setup:** 5 `pgrcolumnar` tables (`events`, `metrics`,
  `ddl_t`, `rewrite_t`, `drop_me`) published with WALGEN aligned to `CURRENT`
  (`events=6:21:210`, `metrics=2`, `ddl_t=2`, `rewrite_t=3`, `drop_me=1`).
- **DDL:** `ALTER TABLE ADD COLUMN` (fastadd metadata publish, gen advanced),
  `DROP COLUMN`, `RENAME COLUMN`, with insert/flush after each; `ddl_t=5:15`
  with `label='five'` and final WALGEN `(13 764, 14 764)`.
- **TRUNCATE relfilenumber change:** `metrics` `base/16384/16400 ->
  base/16384/16490`; old directory removed; new directory stamped WALGEN
  `(2 766, 3 766)`; repopulated `2:21:2100`.
- **Rewrite/rename:** `ALTER COLUMN TYPE` rewrote `rewrite_t`
  `base/16384/16422 -> base/16384/16495` (old dir removed); `VACUUM FULL`
  advanced gen 4 -> 6 with WALGEN `(5 770, 6 771)`.
- **Reclaim/drop:** `DELETE` + compact, then 4 insert/flush/compact rounds;
  `events=21` WALGEN `(23 778, 24 778)` latest == `CURRENT`, base entry
  preserved; `DROP TABLE drop_me` removed `base/16384/pgrc_16432`.
- **Clean restart:** catalog reloaded from disk; all active-table checksums
  and WALGEN aligned.
- **Crash recovery (SIGQUIT):** published `ddl_t` row 6, stopped immediately,
  removed `ddl_t/WALGEN` before restart; `XLOG_SMGR_TABLE_DIR_GEN` redo
  rebuilt WALGEN `(17 780, 18 780)` and `ddl_t=6:21` (crash recovery, not
  fsync/power-loss injection).
- **`pg_waldump`:** archived WAL segment `000000010000000000000002` has 60
  `rmgr: Storage ... TABLE_DIR_GEN` records across 7 table directories; the
  last `events` record `gen 24 publisher 778 base 23 base publisher 778`
  matches its `WALGEN` entries (`out/live-run/pg_waldump-table-dir-gen.txt`).
- **Basebackup:** official PG18.7 `pg_basebackup -X stream -c fast` +
  `pg_verifybackup` OK with 4 active tables; WALGEN files match primary; no
  dropped/old directories.
- **Hot standby streaming:** pgrust standby (`standby.signal` +
  `primary_conninfo`) in recovery; checksums match all 4 tables; writes
  rejected read-only. Post-basebackup DDL (`ADD COLUMN note`), `TRUNCATE
  metrics`, `ALTER TYPE` rewrite of new `stream_rw`, `VACUUM FULL`,
  create/publish/drop `drop_stream`, delete+compact streamed to LSN
  `0/506F6B8`; standby checksums and WALGEN match primary, old/dropped dirs
  absent, unaffected tables readable.
- **Pause/resume:** `pg_wal_replay_pause()` held back a new events generation
  (LSN `0/5071948`) while queries stayed at the old count; resume caught up
  with matching checksums/WALGEN.
- **Kill/restart:** replay paused, events row published, standby killed with
  `SIGKILL` (LSN `0/5073D28`), restarted and caught up with matching
  checksums/WALGEN.
- **WALGEN negatives (recovery standby):** fresh post-`CHECKPOINT`
  `pg_basebackup` copy, primary stopped before restart so no newer
  `TABLE_DIR_GEN` redo can rewrite the mutated stamp; each returned psql exit
  1 with the typed refusal while `metrics` still read `2:6100`, then recovered
  after restoring WALGEN and restarting:
  - corrupt/truncated: `WALGEN is corrupt or truncated`;
  - removed: `missing_generation: ... has no WALGEN stamp for its stamped generation 35`;
  - stale (base entry only): `WALGEN is stale: newest entry generation 34 is below effective generation 35`;
  - missing generation (committed gen 36 above effective 35):
    `missing_generation: ... names committed generation 36 above effective generation 35; its files are missing`.
- **Promotion (experimental):** `pg_promote(true, 90)` returned `t`, timeline
  `00000001 -> 00000002`, promoted checksums and WALGEN valid; post-promote
  events publish (WALGEN `(37 795, 38 795)`) and new `promoted_t` (WALGEN
  `(2 796, 3 796)`) persisted across a clean restart.
- **Gating paths:** default run exited 3 (`GATED`, `out/live-gated.log`),
  `--no-promote` exited 0 after streaming/negatives
  (`out/live-no-promote.log`).

Negative-path nuance: when a standby restarts from a backup checkpoint whose
WAL range still contains `TABLE_DIR_GEN` records (for example after a SIGKILL
restart or if newer publishes were streamed after the backup), redo replays
those records and rewrites a mutated `WALGEN` from WAL — the WAL is
authoritative, not a silent stale read. The drill therefore runs the loader
negatives on a fresh post-`CHECKPOINT` recovery copy with the primary stopped,
which isolates the catalog load refusal deterministically. No Rust change was
made.

### Offline verification and remaining gaps (W152)

- `scripts/replication/test_replication_drills.sh`: 49 passed / 0 failed
  (15 new WALGEN drill cases: `--help`, `--check` plan/ports/no temp/evidence
  artifacts, gating flags, option validation, missing artifact, pgrust binary
  in `--pg-bin`, wrong PG major). `bash -n` and ShellCheck 0.12.0 clean on
  `scripts/replication/walgen_lifecycle_drill.sh` and
  `scripts/replication/test_replication_drills.sh`. Local lanes
  `script-dry-runs`, `script-lint`, `doc-paths`, `security-ratchet` and
  `git diff --check` passed; no Rust source changed so no crate test/ratchet
  delta.
- **Remaining gaps:** fsync/EIO/ENOSPC/power-loss fault injection (still open;
  the SIGQUIT crash step is not fsync/power-loss evidence); multi-node
  network-partition/fencing/quorum/automatic failover; larger-scale multi-table
  WALGEN soak; x86_64/release artifact runs; scheduled CI wiring for this
  drill; WALGEN repair path (still fail-loud); the artifact is the reused W149
  fast-profile build (which includes the WALGEN code but not unrelated
  W150/W151 changes).

## W155 addendum — WALGEN publish fault injection and explicit offline repair (2026-12-23)

Status: W155 added a deterministic one-shot `LD_PRELOAD` WALGEN publish fault
shim (`scripts/ops/walgen_fault_shim.c` with offline self-test
`scripts/ops/test_walgen_fault_shim.sh`), a disposable live fault + repair
drill (`scripts/ops/walgen_fault_repair_drill.sh` with 19-case offline test
`scripts/ops/test_walgen_fault_repair_drill.sh`), and an explicit offline
WALGEN repair mode in `pg_checksums` (`--repair-walgen`, implemented in
`crates/bin/pg_checksums/src/repair.rs` with candidate validation in
`walgen.rs`). Live Linux **aarch64** validation reused the W149 artifact
(`postgres` SHA-256 `7ed600e6...`) with a freshly built Linux release
`pg_checksums` (`c4dddc2e...`) and Linux shim (`a637e64b...`): **16 PASS
stages + `WALGEN_FAULT_DRILL_RESULT: PASS`**; the W152 lifecycle drill
regression on the same artifact also passed (`--no-promote` exit 0, 16 PASS).
This is experimental small-scale error-return evidence, **not** a power-loss/
torn-write/reordered-write/ENOSPC filesystem lab; repair is an explicit
offline operator action, never automatic during server startup.

### Live validation (W155)

| Item | Value |
|---|---|
| Worktree | `/Users/nx3/ws_outrepo/pgrust-wt/w155-walgen-repair`, branch `swarm/w155-walgen-repair` |
| Artifact / binaries | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w155-walgen/`: reused W149 `postgres` `7ed600e63aebb7cb482f6c3fd05e4b5605e34d87ba9146616f935f7db0a6edd4`, `initdb`/`psql` from `w149-walgen/bin`; new `pg_checksums` `c4dddc2ee5fcfcaff247670ee68544273bc8d5033ee7e226544dd62de161bae1`; new `walgen_fault_shim.so` `a637e64b2113758d0d6bd9d02d99913706073c7643fdb7ee65decfda37fb7b49` |
| Runtime | Docker `postgres:18` (`5bf055c7e002...`), non-root `postgres`, `io_method=sync`, `max_stack_depth=60000`, port `55831`, work dir `/tmp`, evidence mounted at `/evidence/run`; shim built in `rust:1.96-bookworm`, `pg_checksums` built there with `--locked --offline --release` |
| Evidence / logs | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w155-walgen/` (`README.md`, `env.txt`, `logs/`, `live-evidence/run/`, `live-evidence/w152-no-promote/`, `out/`) |
| Live command | `docker run --rm --user postgres --name w155-live -v .../w149-walgen/bin:/art:ro -v .../w155-walgen/out:/out:ro -v .../w155-walgen-repair:/repo:ro -v .../w155-walgen/live-evidence:/evidence postgres:18 bash /repo/scripts/ops/walgen_fault_repair_drill.sh --artifact-dir /art --pg-checksums /out/pg_checksums --shim /out/walgen_fault_shim.so --work-dir /tmp --evidence-dir /evidence/run --port 55831` |

Publish fault-injection cases (one-shot shim, target table directory matched
by `pgrc_<rel>`; each logs `injected <op> errno=<n> path=...`):

- **`fsync_tmp` EIO / ENOSPC:** `fsync(WALGEN.tmp)` fails inside the critical
  section -> `PANIC: pgrc write: fsync failed ...` (psql rc 2); failed row
  never becomes visible; previous `WALGEN` (`2 757 / 3 757` then `5 758 / 6 758`)
  and `CURRENT` remain valid; supervisor auto-recovers; retry publish
  advances to gen 6 / gen 9 and clean restart preserves rows/checksums/WALGEN.
- **`rename` EIO:** `rename(WALGEN.tmp -> WALGEN)` fails -> `PANIC: pgrc write:
  rename failed ...`; old stamp retained (`8 759 / 9 759`), failed row absent,
  retry publish gen 12 + clean restart aligned.
- **`fsync_dir` EIO:** directory fsync fails after the `WALGEN` rename ->
  `PANIC`; recovered server keeps committed effective gen 12 with a
  structurally valid stamp naming failed uncommitted gen 13
  (`pgrc-walgen 1|12 760|13 761|`). The loader treats the failed publisher as
  uncommitted (not a missing committed generation), queries/checksums stay at
  committed data, retry publish gen 15 replaces the stamp, and clean stop/
  restart satisfies strict `WALGEN == CURRENT`. Recorded in
  `fault-fsync-dir-eio.txt` / `-shim.log`; no silent data loss or stale
  effective generation.
- **`open_tmp` EACCES:** `open(WALGEN.tmp, O_CREAT...)` fails ->
  `PANIC: pgrc write: create_rw failed ...`; old stamp retained (`14 761 / 15 761`),
  failed row absent, retry publish gen 18 + clean restart aligned.
- **Final offline check:** clean shutdown + `pg_checksums --check --wal-dir
  <archive> --wal-dir <pg_wal> -D <pgdata>` exit 0, read-only (PGDATA hash
  unchanged), `Columnar WAL generations bound: 18`, `Bad columnar WAL
  generations: 0`.

Offline repair mode (`pg_checksums --repair-walgen --wal-dir DIR ... -D PGDATA`):
requires shut-down cluster and at least one `--wal-dir`; plans every table
directory before writing any stamp; validates CURRENT/manifests/parts via the
existing `--check` binding and validates the complete candidate stamp through
the same WALGEN binding rules (`check_candidate_stamp`). It writes
`WALGEN.tmp` -> fsync file -> rename `WALGEN` -> fsync directory and changes
nothing else. On the live repair cluster (`base/16384/pgrc_16388`, effective
gen 9, stamp `pgrc-walgen 1|8 758|9 758|`, 9 matching WAL records):

- **Positives:** missing, corrupt/truncated, stale (gen 8 only), and tampered
  publisher (5000) WALGEN each produced typed loader refusal before repair
  (`missing_generation`, `WALGEN is corrupt or truncated`, `WALGEN is stale`,
  `WALGEN entry generation 9 publisher 5000 disagrees with manifest publisher
  758`), `--check --wal-dir` exit 1, then `--repair-walgen` exit 0 with
  `WALGEN repaired: 1` (`gen 9 publisher 758 base 8 publisher 758 (9 WAL
  records)`), exact restored stamp bytes, no `WALGEN.tmp`, `--check` exit 0
  with empty stderr, and server reload accepted rows=5.
- **Negatives (exit 1, refusal message, zero files changed):** WAL ahead
  (early gen-1 PGDATA copy + final WAL), WAL behind (final PGDATA + early WAL),
  broken `CURRENT`, broken effective manifest. Unit tests additionally cover
  missing base-generation proof, conflicting effective-gen WAL publisher,
  missing intermediate WAL generation, incompatible/unreferenced chain,
  legacy unstamped skip, and manifest-chain-only reconstruction when WAL has
  no locator records.
- **Legacy policy:** unstamped directory with no WALGEN/WAL records is skipped
  untouched; an unstamped directory carrying WALGEN/WAL records is refused.

### Offline verification and remaining gaps (W155)

- `pg_checksums_cli`: 51 CLI tests (was 47; 4 new repair test groups) + 13 unit
  tests pass; `clippy --all-targets --no-deps -D warnings`, `fmt --check`,
  `cargo metadata --no-deps`, `cargo xtask check workspace-deps --enforce`,
  and `security-ratchet --check` all pass (unchanged baseline
  `unwrap_expect=13967`). `test_walgen_fault_shim.sh` PASS in
  `rust:1.96-bookworm`; `test_walgen_fault_repair_drill.sh` 19 passed / 0
  failed; `bash -n`/ShellCheck clean; `verify-all.sh` lanes
  `script-lint`/`script-dry-runs`/`doc-paths`/`security-ratchet`/`git diff
  --check` pass (new drill `--help` covered by default script-dry-runs loop;
  new offline tests run explicitly, not yet wired into CI workflow).
- W152 lifecycle regression on the same artifact: `--no-promote` exit 0, 16
  PASS stages (multi-table DDL/TRUNCATE/rewrite/reclaim/drop, clean+SIGQUIT
  crash recovery, 60 `TABLE_DIR_GEN` records, `pg_basebackup`/
  `pg_verifybackup`, hot-standby streaming, pause/SIGKILL restart, four typed
  WALGEN negatives).
- **Remaining gaps:** true power-loss / torn-sector / reordered-write /
  filesystem ENOSPC or dm-error hardware-adjacent fault labs; the shim models
  error returns only and the WALGEN write has an observed safe crash window
  where a failed `fsync_dir` leaves an uncommitted higher-generation stamp
  until the next publish; multi-node network partition/fencing/quorum/
  automatic failover; larger multi-table WALGEN scale/soak; x86_64/release
  artifact; scheduled CI wiring for the new fault/repair drill and
  `--repair-walgen`; archive retention/offsite/encryption; automatic repair
  remains intentionally unimplemented; `pg_checksums` repair operates offline
  on a stopped cluster and cannot infer commit status across all publishers or
  reconstruct missing manifests/parts.

## W158 addendum — WALGEN repair write-fault hardening and CI wiring (2026-12-23)

Status: W158 hardened the W155 offline `pg_checksums --repair-walgen` write
path and wired WALGEN fault/repair coverage into cheap and experimental CI.
**No pgrust server/WALGEN producer bug was found; the changes are limited to
offline repair/CLI tooling, scripts/CI, workflow, and docs.** Still
experimental deterministic error-return evidence, **not** a production PITR/HA
or power-loss/torn-write hardware lab.

Repair write-path hardening (`crates/bin/pg_checksums/src/{repair,main}.rs`):

- `write_stamp` now creates `WALGEN.tmp` with `create_new` (never overwrites a
  leftover/symlink), still writes + fsyncs it, renames atomically to `WALGEN`,
  then fsyncs the table directory. Pre-rename failures preserve the old
  `WALGEN` untouched and remove the tmp file; if cleanup itself fails the error
  names the stale tmp file (loud, no silent ignore). A post-rename directory
  fsync failure reports that `WALGEN` was replaced but may not be durable, and
  a rerun is an idempotent `WALGEN already valid: 1` no-op once valid.
- Planning refuses a pre-existing `WALGEN.tmp` leftover before any write
  (`WALGEN repair refused (no files changed)`), so stale partial stamps are
  surfaced to the operator instead of silently reused.
- `RepairError` distinguishes planning refusal (no files changed) from a
  write-time failure (headline now says `WALGEN repair failed while writing
  WALGEN`, reports any earlier table stamp replaced before failure, and tells
  the operator to re-run; it no longer falsely claims no files changed).
- Existing stopped-cluster check, plan-all-tables-before-write, candidate
  stamp validation, typed refusals, legacy skip, and idempotent rerun behavior
  are unchanged.
- `walgen.rs` WAL-generation binding now selects a canonical base chain from
  the newest observed `TABLE_DIR_GEN` record downward (anchored by the live
  effective manifest when newest is live) and ignores off-chain duplicate
  records from abandoned/aborted publishes instead of failing `--check
  --wal-dir`; the bound count reflects selected chain generations and verbose
  notes report ignored off-chain records. This fixes a real false-positive
  conflict observed when the W155 live fault drill retried a failed publish
  with a new publisher fxid; a clean fixture with two off-chain duplicates
  passes with 3 bound generations.

Fault/crash tests and shim:

- `scripts/ops/walgen_fault_shim.c` adds a one-shot `write_tmp` injection
  (writes half the buffer via the real syscall, then returns an error) to model
  a torn/partial `WALGEN.tmp`; `scripts/ops/test_walgen_fault_shim.sh`
  exercises it (`PASS` on Linux).
- `crates/bin/pg_checksums/tests/cli.rs` adds repair tests: stale
  `WALGEN.tmp` refusal with zero writes, non-shutdown/running cluster refusal,
  multi-table planning abort writes no repairable sibling, Unix table-dir
  permission failure preserves old stamp/no tmp/rerun succeeds, and a Linux
  `LD_PRELOAD` shim test covering `open_tmp` EACCES, `write_tmp` EIO partial
  tmp cleanup, `fsync_tmp` ENOSPC, `rename` EIO (old stamp preserved,
  byte-identical tree), and `fsync_dir` EIO (new stamp in place after rename,
  no tmp, loud error, rerun idempotent), each followed by `--check` PASS.
  `pg_checksums_cli`: **56 CLI + 13 unit** tests on Linux (55 CLI + 13 unit on
  macOS, where the Linux-only shim test is cfg-excluded) in `cargo test
  --locked --offline --release -p pg_checksums_cli`.
- `scripts/ops/walgen_fault_repair_drill.sh` adds six live repair-fault stages
  using the same shim (open tmp EACCES, partial write tmp EIO, fsync tmp
  ENOSPC, rename EIO, table-dir fsync EIO, stale tmp refusal) and a
  `--json-report PATH` PASS summary validated fail-closed by
  `scripts/ci/experimental_report.py walgen-fault-repair` (requires 22 PASS
  stages and exact case lists/experimental/error-return markers).
  `scripts/ops/test_walgen_fault_repair_drill.sh` now has **23 offline cases**.

CI wiring:

- `scripts/ci/verify-all.sh --lane script-dry-runs` now runs
  `scripts/ops/test_walgen_fault_repair_drill.sh` (23 cases) and
  `scripts/ops/test_walgen_fault_shim.sh` (PASS on Linux; explicit `SKIP` on
  macOS where `/proc/self/fd` is unavailable, surfaced not hidden). Stale
  case-count help/comments were corrected (PITR 79, replication 65, WALGEN
  23).
- `.github/workflows/experimental-live-drills.yml` gains a gated `walgen` job
  (`walgen_fault_repair` dispatch input, default true): the build-artifact job
  compiles and stages `walgen_fault_shim.so`, and the job runs the offline shim
  self-test, offline drill tests and live `walgen_fault_repair_drill.sh` in
  `postgres:18 --network none`, validates the JSON report with
  `experimental_report.py`, then runs the W152 `walgen_lifecycle_drill.sh`
  regression with `--no-promote`, and uploads report/logs. No fake PASS:
  result counts, marker lines, JSON fields, and report validation are all
  fail-closed.

Local Linux arm64 Docker equivalent (reused W149 artifact
`postgres` `7ed600e6...`, fresh `pg_checksums` SHA-256
`f2d0c252a81547cb145e96dc6455db934b3af567e31f1763146c0574e94e52d0`, fresh Linux
shim SHA-256 `7f4f00652d73feab1351a86566e5276e1cd10583ba617ef79cc98d7eb0ba959a`,
`postgres:18` digest `5bf055c7...`, `--network none --user postgres`): live
WALGEN fault/repair drill **22 PASS stages** + `WALGEN_FAULT_DRILL_RESULT:
PASS`, including all five publish fault cases and six repair-fault/stale-tmp
cases (old stamp preserved pre-rename, tmp cleaned, dir-fsync rerun
idempotent), plus W152 lifecycle regression **16 PASS stages** with
`--no-promote`; JSON validated by `experimental_report.py walgen-fault-repair`.
Three consecutive live drill runs passed after the canonical-chain fix.
Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w158-walgen-ci/`
(`README.md`, `env.txt`, `build.log`, `linux-cargo-test.log`, `live-run.log`,
`live-w152.log`, `live-out/`). Hosted Actions remain disabled (HTTP 422), so
the new `walgen` workflow job has local-equivalent validation only and no
hosted run/artifact URL is claimed.

Remaining gaps: true power-loss / torn-sector / reordered-write / filesystem
ENOSPC or dm-error hardware-adjacent fault labs; multi-node partition/
fencing/quorum/automatic failover; larger-scale WALGEN soak; x86_64/release
artifact validation; archive retention/offsite/encryption; automatic repair
(intentionally unimplemented; `--repair-walgen` is explicit offline operator
action only and cannot infer commit status across all publishers or
reconstruct missing manifests/parts); hosted `experimental-live-drills.yml`
dispatch.

## W161 addendum — real filesystem/block-device fault lab + WALGEN recovery fix (2026-12-23)

Status: W161 built and live-validated a **real loopback-ext4 + device-mapper
block-layer fault lab** for pgrust WAL/WALGEN/checkpoint/columnar publish
durability in disposable privileged Docker (`scripts/ops/
filesystem_fault_drill.sh`, 23-case offline test, Dockerfile). It is **not**
true power-loss evidence: the OrbStack Linux 7.2.12 aarch64 kernel's
`dmsetup targets` exposes only `striped v1.7.0`, `linear v1.5.0`,
`error v1.7.0` (driver 4.50.0, library 1.02.205); `dm-flakey` and
`dm-delay` are absent, so dropped/torn unflushed writes are neither available
nor faked. Real primitives used: loop devices, `dm-linear`/`dm-error`
(block-layer EIO), real ext4 (small filesystem filled for ENOSPC, `e2fsck
-fy`/remount after emergency-ro), and SIGKILL of the whole pgrust process
group followed by loop/dm detach-reattach and ext4 remount.

Live validation (fresh Linux arm64 fast-profile artifact built from current
code with Rust 1.96.0 in `rust:1.96-bookworm`, offline registry; `postgres`
SHA-256 `72d5f01e3bebefc82497ff85602c21922e4a3d11430e40b1ad77ed88fb59e140`,
`pg_checksums` `035bc1ac92da7ea08b39ce587dac6d4e10bf3bfc8b3957973aaa3586874e6f4e`;
`w161-powerloss-lab:local` = `postgres:18@sha256:5bf055c7...` + dmsetup
2:1.02.205-2/e2fsprogs 1.47.2-3+b12/util-linux 2.41.5-0+deb13u1;
`postgres:18 --network none --privileged`, container-local `--work-dir /tmp`,
evidence bind `/out`): **6 PASS stages** + `FILESYSTEM_FAULT_DRILL_RESULT:
PASS` (JSON PASS, `true_power_loss: false`, `dm_flakey_available: false`):

- `probe-prereqs`: privileged loop + dm-linear/dm-error ext4 mounts work;
  dm targets recorded; no torn/dropped block writes.
- `enospc-publish`: real ext4 ENOSPC (avail=250880B): SQL rc=1 `could not
  extend file "base/16384/16400": No space left on device`; failed row
  absent, old WALGEN/CURRENT/table-dir unchanged (`pgrc-walgen 1|2 757|3 757|`);
  free space + retry + clean restart rows=3:6; `pg_checksums --check
  --wal-dir` read-only PASS.
- `enospc-repair`: real ext4 ENOSPC (avail=0) during `--repair-walgen` on a
  WALGEN-removed table: exit 1 headline
  `WALGEN repair failed while writing WALGEN` + `No space left on device`,
  no WALGEN/tmp created, PGDATA hash unchanged; free space -> exact stamp
  restored (`WALGEN repaired: 1`), `--check` + server reload rows=3:6 PASS.
- `block-eio-publish`: real `dm-error` EIO during columnar publish (SQL rc=2
  connection dropped while the server PANIC/recovered on `Read-only file
  system`); old WALGEN/CURRENT (`pgrc-walgen 1|5 758|6 758|`) intact;
  dm-linear restored + offline `e2fsck -fy` rc=0 + rw remount; committed
  rows=4:10 survived, failed row absent; retry publish gen 9 + clean restart
  + read-only `--check` PASS.
- `block-eio-checkpoint`: real block EIO during `CHECKPOINT` after committed
  columnar+heap rows (SQL rc=2, checkpointer PANIC/EIO logged in
  `block-eio-checkpoint` server log); e2fsck/remount; committed t=6:4013 and
  heap=3:6 survived, failed h row absent; retry CHECKPOINT + clean restart +
  read-only `--check` PASS (gen 12).
- `crash-kill9-remount`: open transaction `BEGIN; INSERT 9001; SELECT
  pgrc_flush(); SELECT pg_sleep(30)` published an uncommitted generation
  (`pgrc-walgen 1|17 764|18 764|`, CURRENT 18); whole process group
  SIGKILLed, loop/dm detached and recreated, ext4 remounted; recovery kept
  committed t=7:6033 and heap=3:6, excluded row 9001, and normalized
  `WALGEN/CURRENT` to `pgrc-walgen 1|14 763|15 763|` at gen 15. Offline
  `--check --wal-dir` then typed-refused the aborted WAL publish record
  (`missing_generation: ... WAL generation record gen 18 ... ahead of live
  effective generation 15`; no WALGEN-stamp mismatch), `--repair-walgen`
  refused exit 1 with `no files changed`, and a committed retry publish
  (gen 18) made `--check --wal-dir` PASS read-only.

Real pgrust bug fixed: the crash exposed that recovery cleanup left `WALGEN`
naming an aborted publish generation above `CURRENT` (old artifact failed
agreement with gen 18 vs CURRENT 15; an old-artifact probe on the same shape
stale gen 6 vs effective 3 observed offline `--check --wal-dir` failing with
`missing_generation: WALGEN stamp names generation 6 above effective
generation 3` plus the aborted WAL-record-ahead error, and `--repair-walgen`
refusing).
`storage_xlog` redo now records replayed `TABLE_DIR_GEN` stamps in
`pgrc_am::walgen::recovery_stamp_for`; `pgrc_wal::cleanup` passes the
effective committed stamp to
`pgrc_write::cleanup::cleanup_dir_keeping_with_stamp`, which rewrites
`WALGEN` via its durable tmp+fsync+rename+dir-fsync path only when every
stamp entry above effective belongs to an aborted publisher (base-manifest
fallback; in-progress/committed/corrupt/mismatched stamps untouched).
`pgrc_qa/tests/clog_fence.rs` adds three cleanup-normalization regression
tests; host affected tests: pgrc_write 317 passed/1 ignored, pgrc_wal 22,
pgrc_am 223/6 ignored, storage_xlog 3, pgrc_qa suite 46. Offline tests wired
into `verify-all.sh --lane script-dry-runs` and the experimental `walgen`
workflow job (offline only; privileged live job not wired; hosted Actions
disabled, no hosted run claimed).

Remaining: true power-loss / dropped-write / torn-sector lab needs a Linux
host/VM with `dm-flakey`/`dm-delay` and a controlled power-cut/VM discard
harness; at W161 time offline `--check --wal-dir` conservatively refused
aborted publish WAL records ahead of effective, which W165 closed via
stopped-primary `pg_xact`+`pg_control` commit-status awareness (provably
aborted ahead records ignored/counted and check passes, repair no-op exit 0;
committed/in-progress/unknown/prepared remain conservative refusals); the W161
filesystem drill was updated to assert the W165 aborted-ignore pass/no-op.
Multi-node partition/fencing, scale soak,
x86_64/release, archive/offsite/encryption, automatic repair remain open.
Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w161-powerloss/`
(`README.md`, `env.txt`, `live-run.log`, `live-out/`, `logs/`).


## W165 addendum — offline pg_checksums commit-status awareness for aborted publish WAL records (2026-12-23)

Status: W165 added conservative offline publisher transaction-status awareness
to `pg_checksums --check --wal-dir` and `--repair-walgen` (new
`crates/bin/pg_checksums/src/xact.rs`; `walgen.rs`/`repair.rs`/`main.rs`
changes). It closes the W161 typed-refusal limitation for a crash-killed or
explicitly aborted publish whose `TABLE_DIR_GEN` WAL record remains ahead of
the effective `CURRENT` generation, without weakening checks for committed
or unproven publishers.

Offline evidence source: the stopped cluster's `pg_xact` CLOG SLRU segments
(2 bits/xid, `BLCKSZ*4` xids/page, 32 pages/segment, `{:04X}` segment names)
plus the shutdown checkpoint's `pg_control` `checkPointCopy.nextXid`. A
64-bit `publisher_fxid` is trusted only when below `nextXid` and equal to the
reconstructed `FullTransactionIdFromAllowableAt(nextXid, xid)` (recycled /
older-epoch slots are `unknown`). `pg_xact` `COMMITTED` is committed;
`ABORTED` is aborted; `SUB_COMMITTED` is unknown (no offline pg_subtrans walk);
missing/truncated segment or page is unknown. `IN_PROGRESS` is treated as a
proven crash-implicit abort only when `pg_control` state is a clean primary
`DB_SHUTDOWNED` shutdown, the xid is in the recent-past window below
`nextXid`, and no matching prepared-transaction file
`pg_twophase/<epoch:08X><xid:08X>` exists; `DB_SHUTDOWNED_IN_RECOVERY`
(standby/PITR image, publisher could still commit upstream), prepared
transactions, and unknown/ambiguous evidence stay `in_progress`/`unknown`
and fail closed. WAL commit/abort records were not chosen as the primary
source: `RM_XACT` records carry a bare 32-bit `xl_xid` without epoch and a
crash-killed publisher has no abort record at all.

Semantics:

- Ahead-of-effective `TABLE_DIR_GEN` records whose publisher is provably
  aborted are ignored and counted (`Columnar WAL aborted generation records
  ignored: N`; verbose per-table note with gen/publisher/LSN/timeline; repair
  prints `WALGEN aborted WAL generation records ignored: N` and verbose notes).
- Committed ahead records still fail typed `missing_generation` with
  `publisher fxid ... status committed`; in-progress/recovery/prepared/unknown
  ahead records still fail typed with their status reason. Malformed,
  structurally invalid, and conflicting same-LSN duplicate records still fail
  in the WAL scanner before status handling. `WALGEN` vs `CURRENT` stamp
  binding and `MANIFEST_RESERVED_WALGEN` checks are unchanged (a stamp naming
  an ahead generation still errors).
- `--repair-walgen` plans from the active chain after ignoring only provably
  aborted ahead records (valid stamp is an idempotent no-op, missing/corrupt
  stamp reconstructs from the valid effective chain), and still refuses with
  zero writes when an ahead publisher is committed, in-progress/prepared, or
  unknown.

Tests: `cargo test --locked --offline -p pg_checksums_cli` on macOS:
**60 CLI + 17 unit** pass (Linux cfg adds the Linux-only shim test: **61 CLI
+ 17 unit**); fmt and `cargo clippy --locked --offline -p pg_checksums_cli
--all-targets -- -D warnings` pass; `security_ratchet.py --check` pass.
Added CLI tests cover explicit CLOG-aborted and crash-implicit in-progress
ahead records ignored with read-only check/summary/verbose note, committed
ahead refusal, recovery-state in-progress refusal, prepared-file refusal,
missing/truncated/epoch-aliased CLOG unknown refusal, aborted-vs-committed
same-generation conflict, malformed/conflicting-duplicate non-masking, and
repair safe paths/refusals; unit tests cover full-xid epoch reconstruction,
CLOG location math, and fail-closed status classification.

Live validation in disposable `postgres:18 --network none --user postgres`
using the W161 Linux arm64 pgrust artifact (`postgres`/`initdb`/`psql` +
share) and a fresh fast-profile `pg_checksums` built from current code in
`rust:1.96-bookworm` with the offline registry (SHA-256
`805e491af772d01ea86edba79c8647466d394a5361ce31674dc636ba679a8a6e`): real
`initdb`, columnar publish committed gen 3, an open transaction
`BEGIN; INSERT 9001; SELECT pgrc_flush('t');` flushed uncommitted gen 6
(`WALGEN pgrc-walgen 1|5 758|6 758|`, CURRENT 6), SIGKILL of the client and
server process group, crash recovery normalized `WALGEN/CURRENT` back to gen
3 and excluded row 9001, and `pg_xact` status for publisher fxid 758 was
observed as `0` (in-progress/crash-implicit abort). Offline
`--check --verbose --wal-dir ARCH --wal-dir pg_wal -D PGDATA` exited 0
read-only with 6 records, 3 bound, 0 missing, **3 aborted ignored**
(`Columnar WAL aborted generation records ignored: 3`; verbose listed gen
4/5/6 publisher 758 ahead of effective gen 3; PGDATA hash unchanged);
`--repair-walgen --verbose` exited 0 with `WALGEN repaired: 0`, `already
valid: 1`, `ignored: 3`, no files changed. Negative copies of that real
stopped PGDATA: CLOG slot flipped to committed -> exit 1 `missing_generation`
with `status committed` and ignored 0; added prepared-transaction file ->
`status in-progress` and check/repair refusal (no files changed); removed
`pg_xact` -> `status unknown` and ignored 0. A later committed publish (gen
6) + clean shutdown passed read-only `--check --wal-dir` with 0 bad
generations (rows 3:2024). Result `W165_LIVE_RESULT: PASS`. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w165-walgen-offline/`
(`README.md`, `env.txt`, `logs/`, `out/`, `live/run.sh`, `evidence/`).

Remaining limits: offline status relies on a cleanly stopped primary's
`pg_xact` + shutdown `pg_control`; `DB_SHUTDOWNED_IN_RECOVERY`/standby/PITR
in-progress publishers still fail closed (WAL commit/abort record epoch
correlation not implemented), subcommitted xids via `pg_subtrans` are not
resolved, and prepared/ambiguous publishers are not auto-ignored or repaired.
True power-loss/dropped/torn block writes (dm-flakey absent), multi-node
partition/fencing, scale soak, x86_64/release, archive/offsite/encryption,
and hosted Actions dispatch remain open.

## W188 addendum — offline pg_checksums recovery-state, RM_XACT WAL, pg_subtrans and prepared resolution (2026-12-24)

Status: W188 extended the W165 offline publisher commit-status oracle
(`crates/bin/pg_checksums/src/{xact,wal,walgen,repair,main}.rs`) without
weakening fail-closed behavior. The oracle now combines CLOG (`pg_xact`),
full-xid/control-window validation, correlated standard `RM_XACT_ID` WAL
records, complete `pg_subtrans` parent chains, and `pg_twophase` state files.
Every verdict reports its evidence source
(`[evidence: CLOG|WAL|CLOG+WAL|prepared-file|none]`); verbose ignored notes and
errors include the per-record
status/reason/source. Ahead `TABLE_DIR_GEN` records are still ignored only when
the publisher is provably aborted, and repair still writes nothing on any
unproven/refused status.

Classification matrix (all sources read-only):

- **Publisher fxid validation (all sources):** normal 32-bit xid; `fxid <
  checkPointCopy.nextXid`; `fxid == FullTransactionIdFromAllowableAt(nextXid,
  xid)`; when checkpoint `oldestXid` is a normal xid, its reconstructed full
  xid must not exceed `nextXid` and `fxid >= oldest_full` (rejects future,
  epoch-aliased/older-epoch, truncated/frozen/recycled slots and inconsistent
  control windows as `unknown`). `pg_control` state must be `DB_SHUTDOWNED` or
  `DB_SHUTDOWNED_IN_RECOVERY`.
- **`pg_xact` CLOG (full `BLCKSZ` page required; missing/truncated =
  unavailable, never guessed):** `COMMITTED` -> committed, `ABORTED` ->
  aborted. In `DB_SHUTDOWNED_IN_RECOVERY` (standby/PITR) these explicit
  terminal statuses are trusted (`committed` still refuses ahead records,
  `aborted` can prove an ahead record aborted); `IN_PROGRESS` in recovery stays
  `in-progress` because the publisher could still commit upstream.
  `IN_PROGRESS` is a crash-implicit abort only for clean primary
  `DB_SHUTDOWNED` shutdown with in-window fxid and no matching prepared file
  (nor a WAL `PREPARE` record).
- **`RM_XACT_ID` WAL correlation:** `wal.rs` decodes and validates standard
  `COMMIT`/`ABORT`/`COMMIT_PREPARED`/`ABORT_PREPARED`/`PREPARE` records
  (PG18 `xl_xact_commit`/`xl_xact_abort` xinfo/xinfo payloads, prepared
  `twophase_xid` from `xl_xact_twophase`, 72-byte `xl_xact_prepare` header
  magic/xid/gid/layout validation, subxact lists; `ASSIGNMENT`/`INVALIDATIONS`
  skipped). Malformed/truncated/negative-count/unknown-opcode records are
  reported (`Bad WAL transaction records: N`, exit 1) and refuse repair before
  writes. Because WAL carries only the bare 32-bit xid, an event is correlated
  to a publisher fxid only after the full-xid/`oldestXid` validation above,
  and only when its LSN is after the latest `TABLE_DIR_GEN` record for that
  publisher fxid (rejecting older-epoch WAL with the same low 32 bits); for
  clean primary `DB_SHUTDOWNED`, events beyond the non-zero shutdown
  checkpoint LSN are ignored (not applied to this image). Terminal WAL
  records may supplement missing/truncated CLOG (`[evidence: WAL]`); WAL
  `PREPARE` alone stays `in-progress`; `COMMIT_PREPARED`/`ABORT_PREPARED`
  resolve a prepared file. WAL records containing subxacts also map those
  child xids to the tree's terminal/prepared status.
- **Conflicts / precedence:** CLOG terminal + WAL same terminal -> terminal
  (`CLOG+WAL`); CLOG terminal vs opposite WAL terminal -> `unknown` with
  explicit conflict diagnostic (`CLOG+WAL`); CLOG `IN_PROGRESS` + WAL
  terminal -> WAL terminal (`CLOG+WAL`); CLOG missing/truncated + WAL
  terminal/prepared -> WAL; prepared file only -> `in-progress`
  (`prepared-file`); WAL commit+abort for one xid, or a WAL `PREPARE` after a
  terminal record, -> `unknown` conflict. No ambiguous/conflicting evidence
  ever ignores an ahead record.
- **`pg_subtrans` SUB_COMMITTED resolution:** a complete `pg_subtrans` SLRU
  page is read (4-byte parent per xid, 2 KiB xids/page x 32 pages/segment,
  missing/truncated = unavailable); the parent must be normal, older than the
  child in full-xid order, inside the validated window, and itself resolved
  (bounded 1024-link chain, cycle detection). Parent committed/aborted ->
  child committed/aborted; clean-primary parent in-progress without prepared
  file -> crash-aborted; recovery/prepared in-progress -> `in-progress`;
  missing/invalid/truncated chain -> `unknown`.
- **Prepared files:** `pg_twophase/<epoch:08X><xid:08X>` presence keeps
  missing-CLOG or in-progress publishers `in-progress` unless a correlated
  terminal WAL record resolves them; file contents are not parsed.

Tests: `cargo test --locked --offline -p pg_checksums_cli` on macOS:
**68 CLI + 25 unit** pass (Linux cfg adds the Linux-only shim CLI test:
**69 CLI + 25 unit**; was 60/61 + 17). New tests cover recovery-state
committed/aborted/in-progress, real/synthetic WAL commit/abort/prepare/
prepared records and epoch/LSN/checkpoint filtering, CLOG-vs-WAL and WAL
self-conflicts, missing/truncated CLOG with/without WAL, `pg_subtrans`
committed/aborted/missing/truncated/cycle/invalid-parent, prepared-file
resolution/fail-closed, oldest/future/recycled fxid windows, malformed XACT
records (check exit 1 + repair refusal zero writes), WAL-proven/recovery
repair rebuilds, and unchanged legacy/WALGEN binding. `cargo fmt -p
pg_checksums_cli -- --check` and `cargo clippy --locked --offline -p
pg_checksums_cli --all-targets -- -D warnings` pass.

Live validation in disposable `postgres:18 --network none --user postgres`
using the W161 Linux arm64 pgrust artifact read-only and a fresh fast-profile
`pg_checksums` built from this worktree in `rust:1.96-bookworm` (SHA-256
`45fbd59e491351fe2d59407f185735bf7b2797a3833f9bcd3dcede40510186f5`):
- Real crash-killed uncommitted publish (publisher fxid 757, xid 757;
  checkpoint oldest 745/next 758; CLOG status 0): `--check --verbose --wal-dir`
  exit 0 read-only, 3 ahead records ignored with `[evidence: CLOG]`,
  `Bad columnar WAL generations: 0`, no malformed RM_XACT on real WAL;
  `--repair-walgen` no-op exit 0 unchanged files.
- `DB_SHUTDOWNED_IN_RECOVERY` copies (real stopped PGDATA with control state
  patched + CRC recomputed): in-progress -> exit 1 `status in-progress`/not a
  clean primary, ignored 0; explicit CLOG aborted -> exit 0 ignored 3
  (`[evidence: CLOG]`), repair no-op; explicit CLOG committed -> exit 1
  `status committed`, ignored 0, repair refused zero writes.
- Synthetic prepared file on the crash fixture -> exit 1 `status in-progress`
  + prepared-file detail, ignored 0; repair refused with hash unchanged.
- Synthetic `pg_subtrans` complete page: committed parent -> exit 1 committed
  (resolved parent detail); aborted parent -> exit 0 ignored 3
  (`[evidence: CLOG]`); missing/truncated `pg_subtrans` -> exit 1 unknown
  fail-closed ignored 0.
- Fresh cluster explicit `ROLLBACK` publish fixture (real WAL `RM_XACT ABORT`
  record, clean-stop CLOG status 2; baseline effective table dir restored so
  the rollback publishes are ahead): base check exit 0 ignored 3; removed
  `pg_xact` -> exit 0 ignored 3 with `WAL RM_XACT abort record ... proves
  aborted [evidence: WAL]`; truncated `pg_xact/0000` -> same WAL-proven pass;
  CLOG committed override + real WAL abort -> exit 1 `status unknown`
  conflict ignored 0; `--repair-walgen` with missing `pg_xact`+missing
  `WALGEN` -> `WALGEN repaired: 1`, ignored 3, restored byte-identical
  effective stamp and follow-up check exit 0.
Result `W188_LIVE_RESULT: PASS`; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w188-pgchecksums-xact/`
(`README.md`, `env.txt`, `logs/`, `out/pg_checksums`, `live/run.sh`,
`evidence/`). Containers/temp were removed; no host packages installed.

Remaining limits: the recovery/standby checks used `DB_SHUTDOWNED_IN_RECOVERY`
state-patched copies of a real stopped PGDATA (a real live standby stop
is now covered by W200 at the end of this document), not a separately built live
hot-standby/PITR stop; recovery in-progress still fails closed (upstream could
commit); WAL epochs are correlated conservatively via `nextXid`/`oldestXid` +
post-`TABLE_DIR_GEN` LSN (+ primary checkpoint bound) because WAL carries no
full xid, so any remaining ambiguity stays unknown; prepared-file contents and
partial `pg_subtrans` pages are not parsed; true power-loss/torn-write/dm-flakey
lab, actual hot-standby shutdown, multi-node fencing/scale soak, x86_64/release
and hosted Actions dispatch remain open.

## W190 gated pgrust self-PITR cadence (2026-12-24)

`scripts/ops/pitr_cadence.sh` gained a gated experimental pgrust mode:
`--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR` (exit 3/refusal
without the gate; gate/artifact options are usage errors with
`--mode native`; native mode/tests unchanged). It validates the pgrust
artifact (pgrust-reporting `postgres`/`psql`, PG18 major, share tree with
`postgres.bki`/`timezone/`, optional `--require-library-extensions`
pgcrypto/hstore/uuid-ossp controls), requires a plain basebackup with at
least one WALGEN stamp matching a `manifest-<gen>.pgrcm` PRCM header
(stamped-bit/`WALGEN.tmp`/symlink/corrupt/mismatch all fail closed), and
structurally validates any by-reference `.pgrc` archive parts
(`PGRC2FMT`/`PRC2`, prefix segment archived). Reports/history add
`flavor`/`experimental=true`/`production_supported=false`/`gate` and a
`pgrust.*` object (artifact, share, WALGEN counts/SHA-256, `.pgrc`
counts/SHA-256). `scripts/ops/pitr_drill.sh --offline` now also accepts
matching pgrust/pgrust flavors with `--experimental-pgrust`
`--target-pg-bin DIR` (mixed flavors and source-mutating options rejected;
offline mode no longer requires `pg_basebackup`).

Live validation in disposable `postgres:18 --network none --user postgres`
(official PG18.7) with the W168 arm64 full-feature artifact
(`f1f6ea6c2e`, `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, mounted at
`/art/bin`): pgrust source with ordinary `public.marker` (5 timeline rows)
plus `pgrcolumnar` `public.events` (seed + `pgrc_flush`, before/after-target
rows + flushes), official `pg_basebackup -X none` (plain; WALGEN
`pgrc-walgen 1 / 2 756 / 3 756` with `manifest-1..3.pgrcm` in
`base/5/pgrc_16393`), 5 archived segments (83,886,080 B), source stopped
before cadence:

- missing gate: exit 3;
- gated `--check`: PASS (`PITR_CADENCE_PLAN_OK ... flavor=pgrust
  experimental=true production_supported=false walgen_stamps=1 pgrc_parts=0`);
- gated `--verify-only --require-library-extensions`: PASS (manifest by
  `pg_verifybackup`, `pg_waldump` 5/5, RPO 1 s, library extensions recorded);
- full drill to target time: PASS (`marker rows=2`, `events rows=3`,
  before-target present / after-target absent both tables,
  `PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust ... offline=1`;
  RTO 2 s / recovery 2 s, RPO 1 s, temp clean);
- early-target drill: PASS (marker rows=1; RTO 3 s / recovery 2 s, RPO 4 s);
- history: mode 0600, pre-existing line preserved + PASS/PASS/PASS/FAIL
  pgrust records (5 lines);
- negatives 5/5 fail closed: corrupt WAL header (`pg_waldump rejected WAL
  segment ...005`), missing segment `...0002`, WALGEN publisher mismatch
  (`WALGEN latest entry (3 757) does not match any pgrc manifest header`),
  wrong early-target assertion (drill FAIL + history FAIL), missing gate
  exit 3 above. Inline parts mode: `pgrc_archive_parts=0`.

Offline: `test_pitr_cadence.sh` **130 passed** and `test_pitr_drill.sh`
**89 cases** pass on the host (bash -n/shellcheck clean), including gated
pgrust artifact/WALGEN/manifest/`.pgrc`/tar/full-drill/LSN cases and the
new offline pgrust dry-run cases. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w190-self-pitr-cadence/`
(`README.md`, `live_validation.sh`, `live-run.log`, `live/`, `offline/`).
Remaining: by-reference `.pgrc` parts in a live cadence fixture (offline
synthetic coverage only here), production-scale RTO/RPO, offsite/immutable
transport + encryption, x86_64/hosted CI/scheduled pgrust-mode timers.
Not production PITR evidence.

## W194 addendum — pg_checksums all-zero future WAL segment discovery (2026-12-24)

Status: W194 fixes the W192 NBD power-loss drill finding that
`pg_checksums --check --wal-dir` rejected a clean all-zero future WAL segment
(`000000010000000000000002`) with `invalid WAL page magic 0x0000` (evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/evidence-drop/powercut-drop-uncommitted-checksums.err`;
the drill had worked around it by deleting the zero segment before the
read-only check). Root cause: WAL-directory discovery read the segment size
from every segment's first long page header and rejected magic `0x0000`
before any scan, so a preallocated future segment failed discovery even
though it contains no records.

Semantics (implemented in `crates/bin/pg_checksums/src/wal.rs`
`classify_segment`/`scan_wal_dirs`, shared by the FILE_REF binding, XACT WAL
evidence, WALGEN binding, and `--repair-walgen` paths):

- A segment whose every byte is zero is a future/uninitialized segment. When
  it trails the last initialized segment of its timeline it is skipped with a
  `skipped all-zero WAL segment ...` diagnostic and counted as
  `Columnar WAL zero segments skipped` (`WALGEN skipped all-zero WAL segments`
  for `--repair-walgen`), like a clean zero tail.
- An all-zero segment followed by an initialized segment on the same timeline
  is a fatal `missing_records` gap. WAL insert proceeds in segment order, so
  a later initialized segment proves records were written through the zero
  segment and skipping it could hide records needed for binding.
  `pg_control` stores no checkpoint-end/insert LSN (only the checkpoint redo
  lower bound), so such a segment cannot be proven preallocation beyond the
  checkpoint end; fail closed.
- Partially zero segments (zero magic with any nonzero byte), nonzero bad
  magic, and invalid segment sizes keep the typed `invalid WAL page magic` /
  segment-size failures. A zero segment with the wrong file length fails
  typed. Segment size is taken from any initialized segment, else a previous
  `--wal-dir`, else inferred from the zero files' lengths.
- The W154 recycled/stale-page resume inside initialized segments (clean
  zero tail in segment N, initialized segment N+1 scanned) is unchanged;
  classification only removes all-zero files from run grouping.

Tests: 4 new CLI tests in `crates/bin/pg_checksums/tests/cli.rs` (trailing
zero segments pass+summary including an only-zero directory; zero-before-valid
gap rejection; nonzero bad-magic and partially-zero rejection; repair gap
refusal with byte-identical snapshot plus trailing-zero repair success).
`cargo test -p pg_checksums_cli`: **72 CLI + 25 unit pass** (was 68+25);
`cargo fmt --check` and `cargo clippy --all-targets -- -D warnings` clean.

Live validation (Docker `postgres:18 --network none`, Linux aarch64 binary
built in `w168-arm64-builder:rust1.96`; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w194-zero-wal/` with
`live_drill.sh`/`live_run.log`): native PG18 cluster, `initdb
--data-checksums`, seeded/switched/checkpointed and cleanly stopped.
pgrust `pg_checksums --check` on the normal PGDATA passed with and without
`--wal-dir=pg_wal` (no regression; native `pg_checksums` control also rc=0).
Appending a synthetic all-zero segment `000000010000000000000004` (16 MiB) to
a copy of `pg_wal` then passed rc=0 with
`skipped all-zero WAL segment "...0004" ...` and
`Columnar WAL zero segments skipped: 1`. Reference behavior: native
`pg_waldump` reading sequentially stops at the clean zero tail inside the
last initialized segment (`invalid record length ... got 0`, rc=1); the
offline binding scanner's clean-tail treatment is the declared pgrust
semantics from W154, now extended to whole trailing zero segments.

Remaining: W192-style NBD power-loss rerun with the fixed binary was
completed in W199 (retained zero segment skipped/counted, corrupt-WAL
negative rejected; no delete-the-segment workaround; `test_powerloss_nbd_drill.sh`
18 PASS); x86_64/hosted CI and scale remain open as elsewhere in this
document.

## W196 by-reference `.pgrc` live self-PITR cadence (2026-12-24)

W196 closes the W190 by-reference live-cadence gap (W190 live run had
`pgrc_archive_parts=0`, inline WAL `.pgrc` parts only).

- **Validator fix (`pitr_cadence.sh`):** `validate_pgrc_part` previously
  accepted only `PGRC2FMT`/`PRC2` part files. A real by-reference flush also
  archives its `PRCS` sidecars (payload length at offset 24, kind 1..8 at
  offset 36, version 1 at offset 40, `48+payload+4 == size`) and `PRCB`
  bankstats plane (version 1 at offset 4, `meta_len` u64 at offset 32,
  `48 <= meta_len <= size`); those were rejected as corrupt. Structural
  validation now covers all three kinds per `pgrc_format`; byte-level
  CRC/content binding stays `pg_checksums`'/the loader's job.
- **Count assertion:** new `--expect-pgrc-archive-parts N` (env
  `PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS`, `--mode pgrust` only, rejected
  with native mode) fails closed exit 1 on any exact-count mismatch in
  check/verify-only/full modes and is recorded in JSON/Markdown/history
  (`pgrc_archive_parts_expected`, `pgrc_archive_parts_ok`) and the dry-run
  plan line (`pgrc_parts_expected=`).
- **Live fixture** (`postgres:18 --network none`, non-root `postgres`, W168
  arm64 `main_main/full` artifact, source GUCs `pgrc_parts_in_wal=reference`,
  `pgrc_archive_parts=on`, `pgrc_ref_min_bytes=1`; 3000 pre-backup events /
  3 spool parts in PGDATA; official `pg_basebackup -X none` with WALGEN
  `2 756 / 3 756`): 26 by-reference `.pgrc` archive parts (26 `FILE_REF`,
  22 `TABLE_DIR_GEN` records via bundled `pg_waldump`), 7 WAL segments,
  34 archive files. **9 checks PASS / 0 failed, 8 negatives PASS / 0
  failed:** `--check`/`--verify-only --expect-pgrc-archive-parts 26` PASS
  (RPO 1 s), full target-time drill PASS (`pgrc_parts=26`, `marker=2`,
  `events=3`, RTO 2 s/recovery 2 s), direct `pitr_drill.sh` keep PASS,
  restored PGDATA `pg_checksums --check --pgrc-archive --wal-dir` PASS,
  history pre-existing line preserved (`lines=4`, mode 0600); negatives:
  missing gate exit 3, corrupt archive part (`...0001.00802690.pgrc`),
  removed archive part count mismatch (`expected=26 found=25`), removed
  part full-drill typed `FILE_REF` failure, WALGEN publisher mismatch
  (757 vs manifest), `pg_checksums` corrupt/missing archive part exit 1.
  Reports/history keep `experimental=true`, `production_supported=false`;
  this remains gated experimental evidence, not production PITR.
- **Offline:** `test_pitr_cadence.sh` **141 passed** (was 130; adds
  PRCB/PRCS structural accept/reject, exact/mismatch/no-expect-count, and
  gate/native-rejection cases); `test_pitr_drill.sh` 89 cases unchanged.
  Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w196-pitr-byref/`
  (`live_validation.sh`, `live-run.log`, `live/`, `artifacts/`).
- **Remaining:** production-scale/large-archive RTO/RPO SLA, external
  immutable offsite + encryption/HSM/KMS, archive retention cadence,
  x86_64/hosted CI and scheduled pgrust-mode timer firing. Native PG18
  remains the production PITR path.

## Related documents

- `scripts/ops/pitr_drill.sh` (harness fix in W43, pgrust target in W111, concurrent-writer/after-target options in W119, experimental source-session GUC in W126, timeline/promotion options in W141, tablespace-relocation and long-running-transaction options in W143, `--verify-extension` in W146)
- `scripts/ops/test_pitr_drill.sh` (W111 offline tests, extended by W116, W119, W126, W141, W143 and W146 to 79 cases; W190 offline pgrust self-restore cases bring it to 89)
- `scripts/ops/pitr_cadence.sh` + `scripts/ops/test_pitr_cadence.sh` (W185 native cadence, 100 cases; W190 gated pgrust self-PITR mode, 130 cases; W196 by-reference validation + count assertion, 141 cases)
- `scripts/replication/walgen_lifecycle_drill.sh` (W152 WALGEN lifecycle/hot-standby/failover/recovery-negative drill with `--check`)
- `scripts/replication/test_replication_drills.sh` (W152 adds 15 WALGEN drill offline cases; 49 total)
- `scripts/ops/walgen_fault_shim.c` and `scripts/ops/test_walgen_fault_shim.sh` (W155/W158 one-shot LD_PRELOAD WALGEN publish fsync/rename/open/write/dir-fsync fault-injection shim + self-test)
- `scripts/ops/walgen_fault_repair_drill.sh` and `scripts/ops/test_walgen_fault_repair_drill.sh` (W155/W158 live publish/repair-fault drill with `--check`/`--json-report` + 23 offline cases)
- `scripts/ops/filesystem_fault_drill.sh`, `scripts/ops/test_filesystem_fault_drill.sh` and `scripts/ops/filesystem_fault_drill.Dockerfile` (W161 privileged-Docker loop/dm-linear/dm-error ext4 ENOSPC + block EIO + SIGKILL/detach-remount drill, 23 offline cases; WALGEN aborted-publish recovery normalization fix)
- `crates/bin/pg_checksums/src/{main,repair,walgen,wal,xact}.rs` (W154/W155/W158/W165/W188 WALGEN binding, `--repair-walgen` offline repair mode/write-fault hardening, offline `pg_xact`/`pg_subtrans`/`pg_twophase` + correlated RM_XACT WAL aborted-publisher classification; W194 all-zero future WAL segment discovery)
- `scripts/ci/live-pgrust-drills.sh` (live harness; W116 `self-pitr` mode, W119 concurrent-writer and pgrcolumnar scenarios, W126 extra-database/DDL/sequence and pgrcolumnar by-reference scenarios, W141 multi-promotion timeline history and archive-corruption negatives, W143 extension/large-object/long-transaction/tablespace scenarios, W146 library-backed extension scenario and `--require-library-extensions`)
- `scripts/ci/experimental_report.py` (W134 workflow report validators; W153 `self-pitr` full-feature library-extension coverage fail-closed check; W158 `walgen-fault-repair` report validator)
- `docs/runbooks/backup-restore-pitr.md`
- `docs/production/GOALS.md` (G1, G7)
- `docs/production/linux-build-live-results.md`
- `docs/production/supervisor-live-results.md`

## Cleanup

The pgrust source, native reference source, disposable restore targets, all
temporary directories under `/tmp` inside the container, and the `w43-ops`
container were removed after capturing the evidence above. No other running
containers or host artifacts were modified.

## W200 real stopped hot-standby PGDATA pg_checksums (2026-12-28)

W200 closes the W188 remaining gap ("recovery/standby evidence used
state-patched real PGDATA copies, no separately built live standby stop").

- **Code:** read-only `pg_checksums --check` (including `--wal-dir` checks)
  now accepts `DB_IN_ARCHIVE_RECOVERY` (state 5, immediate/crash-stopped
  standby) with a loud `cluster is in archive recovery state` warning while
  still running all checksum/columnar/WALGEN/WAL checks; mutating modes
  (`--enable`/`--disable`/`--repair-walgen`) still require clean shutdown
  states. `XactStatusOracle` trusts explicit CLOG `COMMITTED`/`ABORTED` in
  archive-recovery state while `IN_PROGRESS` remains fail-closed. Tests:
  `pg_checksums_cli` **26 unit + 74 CLI** (2 new CLI tests), fmt/clippy
  `-D warnings` clean, security-ratchet OK.
- **Live drill** (`scripts/ops/standby_pgchecksums_drill.sh`, offline
  `test_standby_pgchecksums_drill.sh` 9 PASS wired into script-dry-runs;
  disposable `postgres:18 --network none`, W168 pgrust arm64 artifact,
  official PG18 pg_basebackup/pg_verifybackup/psql, fixed binary SHA-256
  `e5797c57...853f3c`): primary -> physical hot standby with
  `pgrcolumnar`/`pgrc_flush` and heap committed, rolled-back, and open-txn
  workload; standby replayed to LSN `0/40000F8`, matching rows
  (`heap=[1:committed,2:committed-2]`,
  `columnar=[1:base1,2:base2,3:committed-flush]`), WALGEN/CURRENT=9 agree.
  **11 checks + 7 negatives PASS**: fast-stop (SIGTERM, state 2),
  immediate-stop (SIGQUIT, state 5) and crash-kill (SIGKILL, state 5)
  copies pass `--check --wal-dir` and plain `--check` read-only
  (before/after tree hashes equal, 0 bad checksums/columnar files/WAL
  generations, state-5 warning present, `--enable` refused with
  `cluster must be shut down`, byte-identical); negatives corrupt heap
  page, corrupt columnar part, corrupt WAL magic (`invalid WAL page
  magic`), truncated WAL, empty `--wal-dir`, missing `--wal-dir` path all
  fail closed (rc=1). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w200-standby-pgchecksums/`.
  Still single-host small-scale experimental evidence
  (`production_supported=false`); multi-node/fencing/scale, x86_64/hosted
  CI and online recovery checks remain open.

## W219 pgrust-source encrypted WAL + encrypted basebackup + PITR (2026-12-28)

Scope: live validation of encrypted WAL archiving, encrypted immutable-offsite
basebackup, and PITR recovery for a **pgrust 0.4 source** (W210/W214 previously
validated encrypted WAL/basebackup only with native PostgreSQL 18 sources).
This remains small-scale arm64 experimental evidence; `production_supported=false`
and the gated pgrust self-PITR cadence/drill gate are unchanged. Native
PostgreSQL 18 remains the production PITR path.

- **Artifact/environment:** W199 pgrust arm64 art (`postgres` 0.4-beta
  PostgreSQL 18.6-compatible build `f1f6ea6`, artifact tarball sha256
  `97b6218d...825ae`, `pg_checksums` W199 binary) in disposable
  `postgres:18 --network none --user postgres` (arm64, official PG18.7
  `pg_basebackup`/`pg_verifybackup`, OpenSSL 3.5.10); host macOS 27.2.1 arm64
  Docker 29.8.2. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/`.
- **Source fixture:** pgrust `initdb` cluster with `wal_level=logical`,
  `archive_mode=on`, `archive_command` invoking `wal_archive_crypt.sh push
  --offsite-dir ... --offsite-immutable`, and pgrust by-reference columnar
  parts (`pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`,
  `pgrust.pgrc_ref_min_bytes=1`). Workload: `markers` before_backup,
  before_target, after_target, post_target, post_switch; `items` 20 rows;
  `pgrcolumnar` `events` batches 1-6 (3000 pre-backup, 4000 at T1, 5000 at T2,
  7000 final) with `pgrc_flush` each; `CHECKPOINT` +
  `pg_switch_wal`. Archive quiescent at 27 encrypted local/offsite entries
  (4 WAL segments + 1 `.backup` history + 22 pgrust `.pgrc` by-reference
  parts), all offsite objects mode 0444 with append-only immutable manifest;
  `wal_archive_crypt.sh verify --offsite-immutable` PASS.
- **Basebackup:** `basebackup_crypt.sh backup --offsite-immutable
  --offsite-chattr` using official PG18 `pg_basebackup`/`pg_verifybackup`
  against the pgrust source produced a 24,852,512 B ciphertext (plaintext tar
  24,852,480 B), local mode 600, offsite mode 444, honest chattr-unavailable
  warning, no plaintext basebackup/tar/workdir, ciphertext not readable as
  PG_VERSION/backup_label/START WAL LOCATION/markers; `verify --list
  --offsite-immutable` PASS. `restore` local and immutable-offsite fallback
  (absent local backup dir) each passed explicit official `pg_verifybackup
  --no-parse-wal`; restored PGDATA contained pgrust columnar
  manifest/part/WALGEN files.
- **PITR T1/T2 (pgrust target):** `basebackup_crypt.sh restore` +
  `restore_command` invoking `wal_archive_crypt.sh fetch` from local/offsite
  encrypted archive, `recovery_target_time` T1/T2, inclusive, promote:
  - T1 (`2026-12-28 08:26:22.828062+00`): markers
    `before_backup,before_target` (later markers absent), items=20,
    pgrcolumnar events=4000 with MD5 `763376d1852e0973c35ec82e247c75f7`,
    `pgrcolumnar` AM present, `pg_is_in_recovery()=f`, timeline 2,
    post-promote `CHECKPOINT` timeline 2, stopped `pgrust pg_checksums --check`
    rc=0 (0 bad checksums/columnar files).
  - T2 (`2026-12-28 08:26:24.913930+00`): markers
    `after_target,before_backup,before_target` (post_target/post_switch absent),
    items=20, pgrcolumnar events=5000 with MD5
    `56e2fc93404a5aca0070a65bb7208fdb`, `pgrcolumnar` AM present,
    `pg_is_in_recovery()=f`, timeline 2, post-promote `CHECKPOINT` timeline 2,
    stopped `pgrust pg_checksums --check` rc=0.
  pgrust recovery invoked `restore_command` for archived `.pgrc` parts and
  fetched them from the encrypted archive. (`pg_checksums --check --wal-dir`
  is not claimed for a promoted PITR target: archived source WAL contains
  later columnar generations ahead of the restored target.)
- **Fix:** extended `scripts/ops/wal_archive_crypt.sh` accepted `%f` names to
  include pgrust by-reference archived columnar parts
  `[0-9A-F]{24}.[0-9A-F]{8}.pgrc` (previously W210's allowlist would reject
  these pgrust `archive_command`/`restore_command` names and stall archiving);
  push/fetch/verify/manifests treat them as opaque encrypted objects.
  `scripts/ops/test_wal_archive_crypt.sh` **134 passed** (+10) and
  `scripts/ops/test_basebackup_crypt.sh` **254 passed** (+11, pgrust-flavored
  nested `pgrcolumnar` fixture); bash -n/shellcheck 0.12.0 clean.
- **Negatives (18 fail-closed PASS):** basebackup wrong passphrase (`bad
  decrypt`), corrupt/missing local object verify+restore, tampered manifest
  verify+restore, writable immutable offsite verify+restore, tampered
  immutable manifest verify (all failed restores left targets absent); WAL
  wrong-passphrase fetch, corrupt/missing WAL verify+fetch, tampered WAL
  manifest fetch, writable immutable offsite WAL verify, and real pgrust
  recovery startup with wrong WAL passphrase (no promotion, process exited).
  Secret sweep PASS (passphrases generated in-container, absent from
  logs/manifests/artifacts).
- **Remaining gaps:** small-scale arm64 single-container evidence only; local
  0444/append-only offsite is not cloud WORM/remote transport; passphrase-only
  AES-256-CBC/PBKDF2 (no AEAD/MAC/KMS/HSM/automatic key rotation); pgrust
  self-PITR cadence/drill remains gated experimental with
  `production_supported=false`; no x86_64/hosted CI, multi-GB/scale RTO/RPO,
  scheduled cadence/timer firing, or promoted-target `--wal-dir` checksum
  binding; encrypted helpers are not wired into `pitr_drill.sh`/
  `pitr_cadence.sh`/`backup_cadence.sh`.

## W222 encrypted PITR cadence verification (2026-12-28)

Scope: automated verification and recorded native-PostgreSQL-18 encrypted PITR
cadence using `scripts/ops/pitr_encrypted_cadence.sh` (wrapping W210
`wal_archive_crypt.sh` + W214 `basebackup_crypt.sh`, with W219 `.pgrc`
verify-only compatibility), offline `scripts/ops/test_pitr_encrypted_cadence.sh`,
and `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer`. This is the
native PostgreSQL 18 encrypted path; pgrust-source full encrypted PITR cadence
remains gated/experimental (`production_supported=false` for pgrust-source
modes) and pgrust remains `v0.4-beta`; existing `pitr_drill.sh`/
`pitr_cadence.sh` are unchanged.

- **Offline:** `scripts/ops/test_pitr_encrypted_cadence.sh` **209 passed,
  0 failed** (bash 3.2/bash -n + shellcheck 0.12.0 clean): help/usage rc2
  refusals, passphrase mode/symlink/empty checks, missing tool/script checks,
  check/dry-run no-write/no-restore assertions, verify-only report/history
  schema/0600/preexisting-line preservation, secret sweep, age/RPO stale and
  future plus malformed/missing manifests, `.pgrc` verify-only
  (`pgrc_part_count`), full stub PITR orchestration/restore config/
  restore_command script/offsite args/targets/cleanup, restore/rows/checksum/
  SQL/timeline/history negatives, timeout/RTO budget, non-empty work-dir
  refusal, and static deploy unit/env markers. `systemd-analyze verify
  --man=false` reported no warnings in a disposable `postgres:18` container;
  units were not installed/enabled/fired.
- **Live:** disposable `postgres:18 --network none --user postgres` arm64
  (PostgreSQL 18.7, OpenSSL 3.5.10) native PG18 source with W210 encrypted
  `archive_command` + immutable WAL offsite and W214 encrypted basebackup
  (24,657,952 B local/offsite, offsite mode 0444, immutable offsite manifest)
  + immutable basebackup offsite; 5 encrypted WAL entries (4 segments +
  `.backup` history). `verify-only` PASS (age 8s, RPO 3s); full encrypted PITR
  T1/T2 PASS with marker assertions (`before_backup`/`before_target` only at
  T1; `after_target` added at T2; `post_target`/`post_switch` excluded),
  `public.items` 20 rows, promoted timeline 2, RTO 2s each (recovery 1s each);
  reports atomic mode-0600 and history 6 lines (3 PASS/3 FAIL, mode 0600).
  10 fail-closed negative invocations exited 1 with cleanup: wrong passphrase
  (no target started), corrupt/missing/tampered encrypted basebackup
  object/manifest, corrupt/missing/tampered WAL object/manifest, missing marker
  assertion, stale age/RPO (`max=0`), and timeout recovery (fetch-hang shim).
  Secret sweep PASS; no disposable work dirs/processes remained. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`.
- **Report/scope semantics:** report schema
  `pgrust-encrypted-pitr-cadence-report-v1`, history schema
  `pgrust-encrypted-pitr-cadence-history-v1`; reports carry
  `experimental=false`, `production_supported=true` scoped to
  `native-pg18-encrypted-pitr-cadence`, `encryption` (`aead=false`, `kms=false`,
  `key_id=none`), separate offsite `basebackup_dir`/`wal_dir` +
  `immutable`/`local_only=true`/`worm=false`, and an explicit `limitations`
  list. Passphrase values never appear in argv/logs/reports/history.
- **Limits/gaps:** passphrase-only OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256
  (no AEAD/MAC authentication, no KMS/HSM hook, no automatic key rotation;
  shared passphrase file for basebackup + WAL); separate local mode-0444/
  append-only immutable offsites are not cloud object-lock/WORM or remote
  transport; reports/history are local files unless shipped to central
  alerting; timer was statically validated only, not installed or fired on a
  systemd host; small single-host arm64 fixture RTO/RPO (1s) is not a
  production SLA; no x86_64/hosted CI/large-scale validation; `.pgrc`
  verify-only compatibility only, full pgrust-source encrypted cadence remains
  gated/experimental; existing `pitr_drill.sh`/`pitr_cadence.sh`/
  `backup_cadence.sh` unchanged and no pgrust Rust change.

## W226 authenticated encryption (encrypt-then-MAC HMAC-SHA256) (2026-12-28)

Scope: added encrypt-then-MAC HMAC-SHA256 authentication across the encrypted
logical backup (`backup_logical.sh`/`restore_drill.sh`/`rekey_backup_envelope.sh`/
`backup_cadence.sh`), encrypted WAL archive (`wal_archive_crypt.sh`), encrypted
basebackup (`basebackup_crypt.sh`), and `pitr_encrypted_cadence.sh` verify/restore
paths via shared streaming helper `scripts/ops/hmac_sha256_file.pl` (Perl core
`Digest::SHA`). Key schedule: `mac_key = HMAC-SHA256(passphrase first line or
raw unwrapped KMS-envelope DEK, "pgrust-encrypt-then-mac-v1")`; tag over
canonical authenticated metadata/manifest context + ciphertext bytes
(`mac_alg=hmac-sha256`, `ciphertext_mac=<64 hex>`, constant-time comparison).
Manifests upgraded to `pgrust-wal-archive-manifest-v2`/immutable-v2,
`pgrust-basebackup-manifest-v2`/immutable-v2, and logical
`pgrust-immutable-offsite-manifest-v2`; legacy v1/missing-MAC encrypted
artifacts are refused fail-closed. Passphrase/key stays in file/private temp
only, never argv/logs/meta/reports.

- **Offline:** `test_backup_encryption.sh` 45 passed, `test_backup_immutable_kms.sh`
  73 passed, `test_wal_archive_crypt.sh` 146 passed, `test_basebackup_crypt.sh`
  267 passed, `test_pitr_encrypted_cadence.sh` 209 passed, `test_backup_cadence.sh`
  50 passed (0 failed; bash -n/shellcheck clean). Added tamper cases for
  ciphertext flip with recomputed sidecar/manifest hash, stored MAC, manifest
  sha256/key_id/encryption/authenticated metadata, legacy-v1/missing-MAC,
  wrong passphrase, and immutable metadata/MAC mismatch.
- **Live:** disposable `postgres:18 --network none --user postgres` arm64
  (PostgreSQL 18.7, OpenSSL 3.5.10, Perl 5.40.1 with core `Digest::SHA`).
  Encrypted logical backup + immutable 0444 offsite + `--offsite-verify-immutable`
  + `restore_drill.sh` (`RESTORE_DRILL_OK`) PASS; encrypted WAL archive 6 entries
  (5 segments + `.backup`) local/offsite immutable verify PASS + fetch plaintext
  SHA-256 match; encrypted basebackup 32,604,192 B ciphertext verify + restore +
  explicit `pg_verifybackup --no-parse-wal` PASS; encrypted PITR via W210 fetch
  recovered T1 markers `before_backup,before_target` (excluded `after_target`),
  promoted timeline 2; `pitr_encrypted_cadence.sh --verify-only` PASS with
  `encryption.mac_alg=hmac-sha256`, `authenticated=true`, JSONL
  `"mac":"hmac-sha256"`, and tampered-MAC copy FAIL. 24 fail-closed negatives
  (logical 7, WAL 8, basebackup 8, cadence 1) all rc=1 with no target/partial
  artifacts; secret sweep PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`.
- **Limits:** still OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 with
  encrypt-then-MAC HMAC-SHA256 atop it (no AEAD/GCM); MAC key derives from the
  same passphrase file or KMS-envelope DEK (no separate KMS/HSM MAC key or
  automatic rotation); local 0444/append-only immutable offsite is not cloud
  WORM/remote transport; W203/W210/W214/W222 gaps (globals, tablespace symlink
  layouts, native-PG18-only cadence, operator-managed retention/transport/
  archiver monitoring, timer firing) unchanged; pre-W226 encrypted artifacts/v1
  manifests fail closed and need re-creation or explicit external handling; no
  pgrust Rust change.

## W227 gated experimental pgrust-source encrypted PITR cadence (2026-12-28)

Scope: extend W222 `scripts/ops/pitr_encrypted_cadence.sh` with an explicitly
gated experimental pgrust-source encrypted PITR cadence (`--mode pgrust
--experimental-pgrust-pitr --pgrust-bin DIR`) leveraging W219's live-validated
pgrust-source encrypted WAL/basebackup flow. Native mode remains the default
supported PostgreSQL 18 path; gated pgrust mode is small-scale arm64
experimental evidence only (`experimental=true`,
`production_supported=false`, pgrust remains beta, native PG18 remains the
production PITR path). Existing `wal_archive_crypt.sh`/`basebackup_crypt.sh`/
`pitr_drill.sh`/`pitr_cadence.sh` were not modified.

- **Gate/mode design:** `--mode native|pgrust` (default native; explicit
  `--mode native` allowed); `--mode pgrust` requires
  `--experimental-pgrust-pitr` (otherwise exit **3** with a gated/not
  production message) and `--pgrust-bin DIR` (usage error if omitted). The
  gate flag, `--pgrust-bin`, `--pgrust-sharedir` and
  `--expect-pgrc-archive-parts` are rejected with native mode (exit 2).
  Pgrust mode validates the artifact: pgrust `postgres`/`psql` report pgrust
  and PostgreSQL 18-compatible, share tree has `postgres.bki` + `timezone/`
  (`--pgrust-sharedir`/`PGRUST_PGSHAREDIR` or `<bin>/share`), and
  `pg_checksums` resolves from the pgrust artifact or official PG18 fallback
  (major 18 enforced); official PG18 `pg_verifybackup` is still required for
  the encrypted basebackup helpers.
- **W219 `.pgrc` archive structure:** WAL manifest `.pgrc` archive parts are
  accepted as opaque encrypted entries and structurally validated/counted
  (`wal_archive.pgrc_part_count`/`pgrc_part_bytes`/`pgrc_part_files`,
  `pgrust.pgrc_archive_parts`/bytes/expected/ok); malformed names fail closed;
  `--expect-pgrc-archive-parts N` asserts exact count. Full drill restores via
  `basebackup_crypt.sh restore`, recovers through the disposable pgrust target
  (`PGRUST_PGSHAREDIR`/`PGRUST_TZDIR`, `restore_command` invoking
  `wal_archive_crypt.sh fetch`), asserts pgrust identity + `pgrcolumnar`
  access method + markers/rows/table checksums/`--verify-sql`/timeline for
  `--target-time` or `--target-lsn`, then stops the server and runs stopped
  `pg_checksums -D <pgdata> --check`. Reports/history carry
  `experimental=true`, `production_supported=false`,
  `scope=experimental-pgrust-source-encrypted-pitr-cadence`,
  `source_flavor=pgrust`, `target_flavor=pgrust`, `gate` and `pgrust` detail
  objects; native reports preserve `experimental=false`,
  `production_supported=true` and native scope with additive fields only.
- **Offline:** `scripts/ops/test_pitr_encrypted_cadence.sh` **300 passed,
  0 failed** after merging W226/W228 (209 native cases preserved + MAC/TLS env
  cases; bash -n + shellcheck 0.12.0 clean):
  gate exit-3/rejections, explicit native mode, pgrust artifact/share/checksum
  negatives, gated check/dry-run no-write/no-restore plans, verify-only
  report/history/0600/secret checks, `.pgrc` expected-count mismatch/malformed
  name negatives, full stub pgrust target drill (`pgrust-target`,
  `pg-checksums`, `pg_checksums --check` invocation, cleanup, server stop),
  LSN/generic target, pgrust checksum/row negatives, deploy unit/env pgrust
  markers. Offline logs in `offline/`.
- **Live:** disposable `postgres:18 --network none --user postgres` arm64
  (W199 pgrust 0.4-beta artifact `f1f6ea6`, official PG18.7
  `pg_basebackup`/`pg_verifybackup`, OpenSSL 3.5.10). Pgrust source:
  `wal_level=logical`, `archive_mode=on`,
  `pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`,
  `pgrust.pgrc_ref_min_bytes=1`, shared passphrase file, encrypted
  `archive_command` (`wal_archive_crypt.sh push --offsite-immutable`) and
  encrypted basebackup (`basebackup_crypt.sh backup --offsite-immutable
  --offsite-chattr`; 24,852,512 B ciphertext, local 600/offsite 444).
  Workload: markers `before_backup`/`before_target`/`after_target`/
  `post_target`/`post_switch`, `items` 20 rows, `pgrcolumnar` `events`
  batches 1-6 with `pgrc_flush`, CHECKPOINT/pg_switch_wal. Archive quiescent
  at 27 encrypted local/offsite entries (4 WAL segments + 1 `.backup` + 22
  `.pgrc` parts; `wal_archive_crypt.sh verify --offsite-immutable` PASS).
  - Gated no-flag invocation exit **3** (`gated/experimental`).
  - `--verify-only` PASS: age 12s, RPO 4s, `pgrc_parts=22` (95,450 B),
    `experimental=true`, `production_supported=false`, `source_flavor=pgrust`,
    report/markdown mode 0600.
  - Full **T1** PASS (`2026-12-28 10:57:41.102442+00`): markers
    `before_backup,before_target` (2), items=20, pgrcolumnar events=4000
    checksum `c4f656c7b44cb47244c316e5a32f3dcd`, match; promoted timeline 2;
    pgrust identity/`pgrcolumnar` AM; stopped `pgrust pg_checksums --check`
    PASS (`Data checksum version: 1`, rc=0); RTO 2s, recovery 1s.
  - Full **T2** PASS (`2026-12-28 10:57:43.170057+00`): markers
    `before_backup,before_target,after_target` (3), items=20, pgrcolumnar
    events=5000 checksum `06c0f02997ae4f777eed0bb440485268`, match; promoted
    timeline 2; pgrust identity/`pgrcolumnar` AM; stopped `pgrust
    pg_checksums --check` PASS; RTO 2s, recovery 2s.
  - Reports/markdown/history mode 0600; history 10 lines (3 PASS/7 FAIL:
    verify-only + T1 + T2 PASS; wrong passphrase, corrupt/missing/tampered
    basebackup, tampered WAL manifest, missing marker, timeout FAIL).
  - Negatives all fail closed with `temp_clean=true`: wrong passphrase
    (restore failed), corrupt basebackup, missing basebackup, tampered
    basebackup manifest, tampered WAL manifest, missing marker
    (`--verify-sql` non-truthy), timeout recovery (fetch-hang wrapper,
    `did not promote within 3s`). Secret sweep PASS (passphrase generated in
    container `/tmp`, absent from logs/reports/history/ciphertexts/manifests);
    no plaintext basebackup/tar/workdir remained. Evidence
    `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`.
- **Docs/deploy:** `docs/runbooks/backup-restore-pitr.md` §5.1.3 tool row and
  pgrust gate/timer notes; `deploy/backup/pgrust-pitr-encrypted-verify.service`,
  `.timer`, `deploy/backup/pgrust-backup.env.example` note pgrust mode is
  experimental/gated (`PITR_ENCRYPTED_PGRUST_BIN`/
  `PITR_ENCRYPTED_PGRUST_SHAREDIR` optional, opt-in via
  `PITR_ENCRYPTED_ARGS`).
- **Merged W226/W227 MAC-authenticated live rerun:** reran the gated
  pgrust-source drill on merged main (W226 authenticated manifests + W228 TLS
  env fixes) with `scripts/ops` mounted read-only into disposable arm64
  `postgres:18 --network none`: encrypted 24,852,512 B basebackup + 27
  encrypted WAL entries (4 segments + `.backup` + 22 `.pgrc`), immutable 0444
  offsites; verify-only PASS (`pgrc_parts=22`), T1/T2 pgrust-target PASS
  (4000/5000 pgrcolumnar events checksums, markers, timeline 2, pgrust
  `pg_checksums --check`), 7 fail-closed negatives (no-gate rc3,
  wrong-passphrase refused at ciphertext MAC verification, corrupt/missing/
  tampered basebackup manifest, tampered WAL manifest, missing marker,
  timeout), secret sweep/plaintext cleanup PASS. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/merged-w226-mac/`.
- **Honest limits/gaps:** small-scale arm64 single-container pgrust-source
  experimental evidence only (`experimental=true`,
  `production_supported=false`; native PG18 remains the production PITR path);
  passphrase-only AES-256-CBC/PBKDF2 with W226 encrypt-then-MAC HMAC-SHA256
  over ciphertext + authenticated manifest fields (no AEAD/GCM, no separate
  KMS/HSM MAC key/hook, no automatic key rotation; shared basebackup+WAL
  passphrase); local 0444/append-only
  offsite is not cloud WORM/remote transport; reports/history local files;
  timer not installed/fired on a systemd host; no x86_64, hosted CI, scale
  RTO/RPO SLA, or promoted-target `--wal-dir` checksum binding; existing
  `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` unchanged; no pgrust
  Rust change.


## W232 pgrust 0.4 TLS/SCRAM source encrypted basebackup / gated PITR cadence (2026-12-28)

Live validation in a disposable `postgres:18 --network none --user postgres`
arm64 container (official PG18.7, OpenSSL 3.5.10, W199 pgrust 0.4-beta
artifact `f1f6ea6`), scripts mounted read-only from main, no containers remain.
Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`.

- **Topology/source:** pgrust 0.4 source on port 55821 with ephemeral
  CA/server cert (CN=localhost, SAN DNS:localhost/IP:127.0.0.1), `ssl=on`,
  `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM hashes for
  `migrator`/`repl`, `wal_level=logical`, `archive_mode=on`,
  `pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`,
  `pgrust.pgrc_ref_min_bytes=1`, encrypted `archive_command`
  (`wal_archive_crypt.sh push --offsite-immutable`); `psql` TLS check
  `migrator|true|TLSv1.3`; wrong CA/wrong password/`sslmode=disable` probes
  rejected.
- **Encrypted basebackup:** `basebackup_crypt.sh backup --offsite-immutable
  --offsite-chattr` using libpq TLS env only (`PGHOST/PGPORT/PGUSER=repl/
  PGPASSFILE/PGSSLMODE=verify-full/PGSSLROOTCERT`, no password argv) produced
  32,778,272 B ciphertext (local 0600, offsite immutable 0444, honest chattr
  unavailable warning), `pgrust-basebackup-manifest-v2` +
  `pgrust-basebackup-immutable-manifest-v2` with `mac_alg=hmac-sha256`/
  `ciphertext_mac`, no plaintext tar/workdir; local+offsite immutable verify
  PASS with inherited TLS env; wrong-passphrase verify failed at ciphertext
  MAC verification; wrong-CA/wrong-password/`sslmode=disable` backups rc=1
  with no published label.
- **Encrypted WAL archive:** 27 encrypted entries (4 WAL segments + 1
  `.backup` history file + 22 pgrust `.pgrc` by-reference parts) in
  `pgrust-wal-archive-manifest-v2` + immutable v2 with HMAC-SHA256; local,
  offsite, and immutable verify PASS with inherited TLS env; wrong-passphrase
  verify failed at ciphertext MAC verification.
- **Gated encrypted PITR cadence:** `pitr_encrypted_cadence.sh --mode pgrust
  --experimental-pgrust-pitr --pgrust-bin /art/bin --pg-bin
  /usr/lib/postgresql/18/bin` with source TLS env inherited. No-gate negative
  exit 3 (`gated/experimental`). `--verify-only` PASS (report/markdown/history
  mode 0600, `experimental=true`, `production_supported=false`,
  `source_flavor=pgrust`, `target_flavor=pgrust`, `pgrc_archive_parts=22`,
  `mac_alg=hmac-sha256`, `authenticated=true`, `age_ok`/`rpo_ok`/`verified`
  true, `drill.performed=false`). Full **T1** PASS
  (`2026-12-28 11:38:55.674388+00`): markers
  `before_backup,before_target` (2), `items=20`, `pgrcolumnar` events=4000
  checksum `c4f656c7b44cb47244c316e5a32f3dcd` match, promoted timeline 2,
  pgrust identity/`pgrcolumnar` AM, stopped pgrust `pg_checksums --check`
  PASS, RTO 3s/recovery 1s. Full **T2** PASS
  (`2026-12-28 11:38:57.775145+00`): markers including `after_target` (3),
  events=5000 checksum `06c0f02997ae4f777eed0bb440485268` match, timeline 2,
  pgrust `pg_checksums --check` PASS, RTO 3s/recovery 2s. History 3 lines all
  PASS with `experimental=true`/`production_supported=false`/
  `source_flavor=pgrust`; reports/history mode 0600; no secrets.
- **Offsite fallback/cleanup/secret sweep:** `basebackup_crypt.sh restore
  --backup-dir <absent> --offsite-dir ... --offsite-immutable` with inherited
  TLS env + explicit `pg_verifybackup` PASS; no plaintext
  basebackup/tar/workdir; secret sweep PASS for DB passwords and encryption
  passphrase across logs/reports/manifests/objects/public server log (raw
  container log ephemeral and public copy redacted).
- **Offline tests:** `scripts/ops/test_pitr_encrypted_cadence.sh` **304
  passed, 0 failed** (was 300; W232 adds gated pgrust full drill with inherited
  source TLS env, pgrust target process strips `PGPASSWORD`/`PGPASSFILE`, no
  secret in report/history/logs); `scripts/ops/test_basebackup_crypt.sh`
  **278** (was 274; backup TLS env forwarding), `test_apply_replication_plan.sh`
  **151** (was 148), `test_wal_archive_crypt.sh` 146 unchanged; `bash -n`,
  shellcheck, doc-paths, script-lint, security-ratchet clean. No Rust or
  script behavior changes; docs updated.
- **Honest limits/non-claims:** single-container loopback small fixture only;
  pgrust remains beta and gated pgrust-source encrypted PITR remains
  experimental (`experimental=true`, `production_supported=false`; native PG18
  remains production); passphrase-only AES-256-CBC/PBKDF2 with W226
  encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated manifest fields
  (no AEAD/GCM, no separate KMS/HSM MAC key/hook, no automatic rotation; shared
  basebackup+WAL passphrase); local 0444/append-only offsite is not cloud
  WORM/remote transport; restore target remains private Unix-socket trust
  auth; no multi-host/DNS/service switch/cutover certification/large
  scale/x86_64/hosted CI/external PKI/CRL/mTLS/cert rotation; timer not
  installed/fired; no promoted-target `--wal-dir` checksum binding.

## W235 real systemd PID1 encrypted PITR timer live-fire (2026-12-28)

Closed the W222/W227 gap "systemd timer statically verified only, not
installed/fired on a systemd host" for a disposable privileged Linux arm64
container with real systemd 257 PID1 (not a real host/VM). Image
`w235-systemd-pitr:local` (`sha256:04a6582c0139a0e4d0ab2dbe409029008db6f4598fb0ad0d21576e7e071576c1`)
built locally from `postgres:18` (Debian trixie, official PG18.7 tools,
OpenSSL 3.5.10, Perl, pgrust uid 999) plus apt `systemd-sysv`/`dbus`/
`dbus-user-session`/`procps`/`iproute2`/`util-linux`/`ca-certificates`/
`python3-minimal`, masked `systemd-modules-load.service`, repo service+timer
and env installed verbatim at documented paths; container launched with
`--privileged --cgroupns=host --network none --tmpfs /run --tmpfs /run/lock
--tmpfs /tmp` (noexec) `--security-opt seccomp=unconfined --security-opt
apparmor=unconfined --stop-signal=SIGRTMIN+3 /sbin/init`
(`is-system-running=running`, 0 failed units). Ephemeral random passphrases
stayed inside container `/etc/pgrust-backup` mode 0600 and were never
logged/copied; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`.

- **Native PG18 timer live-fire:** fixture native PG18.7 source with encrypted
  WAL archive (`wal_archive_crypt.sh push --offsite-immutable`, 5 encrypted WAL
  files incl. `.backup`) + encrypted basebackup (`basebackup_crypt.sh backup
  --offsite-immutable`, 24,657,952 B local 0600 / offsite 0444, manifests and
  immutable append-only manifests) under `/var/backups/pgrust/*`; env from
  `deploy/backup/pgrust-backup.env.example` with label `w235-live-001` and
  `PITR_ENCRYPTED_ARGS=--target-time ... --expect-timeline 2 --table
  public.marker --expect-rows public.marker=2 --table public.items
  --expect-rows public.items=20 --expect-checksum public.items=...`. Static
  timer inspected (`OnCalendar=*-*-* 04:10:00`, `Persistent=true`,
  `AccuracySec=1m`, `RandomizedDelaySec=10m`); container-only drop-in
  `OnCalendar=`/`OnActiveSec=2s`/`OnUnitActiveSec=15s` rapid-fired the
  unchanged unit. `systemctl enable --now pgrust-pitr-encrypted-verify.timer`
  fired full PASS run #1 (`TriggeredBy=...timer`, report/history mode 0600,
  `status=PASS`/`exit_code=0`, `experimental=false`/`production_supported=true`/
  `scope=native-pg18-encrypted-pitr-cadence`, drill performed+verified,
  target_time `2026-12-28T13:34:10.772531+00`, timeline 2, age 11s, RPO 3s,
  RTO 1s, recovery 1s, offsite immutable local-only/worm=false) and automatic
  timer rerun PASS #2 (RTO 2s, recovery 1s); manual `systemctl start` PASS #3
  (RTO 1s, recovery 0s). History 3 PASS lines preserved.
- **Failure paths (fail closed, no mutation):** env pointed at wrong
  passphrase 0600 file -> timer-triggered service exited 1, FAIL report/history
  (`ciphertext MAC verification failed` for basebackup + WAL, `drill.performed=
  false`), timer stayed `active/waiting` with NextElapse advanced and
  automatically retried #5 FAIL; one byte corrupted in local
  `basebackup.tar.enc` -> timer-triggered service exited 1, FAIL report/history
  (`ciphertext sha256 mismatch`, drill not performed). Fixture hashes
  unchanged by failed invocations (corrupt test snapshot unchanged
  post-run), no leftover postgres/work dir, secret sweep found neither
  passphrase in journal/reports/history/logs/evidence.
- **Gated pgrust-source timer live-fire (experimental):** second env/fixture
  with W199 pgrust 0.4-beta arm64 artifact mounted read-only at
  `/opt/pgrust-art/bin`, pgrust by-reference columnar source (events 1-3=3000
  pre-backup, batch4=4000 at T1, batches 5-6 post-T1), 22 `.pgrc` archive parts
  (95,450 B) and W226 MAC manifests; `PITR_ENCRYPTED_ARGS=--mode pgrust
  --experimental-pgrust-pitr --pgrust-bin /opt/pgrust-art/bin --pg-bin
  /usr/lib/postgresql/18/bin ...`. Timer-triggered PASS #1 and automatic rerun
  PASS #2 (`experimental=true`, `production_supported=false`,
  `scope=experimental-pgrust-source-encrypted-pitr-cadence`,
  `source_flavor=target_flavor=pgrust`, `gate_acknowledged=true`, marker=2,
  items=20+MD5, events=4000 checksum
  `c4f656c7b44cb47244c316e5a32f3dcd`, `.pgrc` expected=22/ok=true, timeline 2,
  pgrust identity/`pgrcolumnar`, stopped pgrust `pg_checksums --check` PASS,
  RTO 4s/recovery 2s, history 2 PASS lines mode 0600, secret sweep clean).
- **Real bug fixed:** under systemd `PrivateTmp=true` backed by a noexec `/tmp`
  (the container `--tmpfs /tmp` mount), `restore_command` executing
  `restore_wal.sh` directly failed `Permission denied`. `pitr_encrypted_cadence.sh`
  now writes `restore_command = '/bin/sh ''<script>'' %f %p'`; offline
  `test_pitr_encrypted_cadence.sh` now **325/325** (2 new cases: `/bin/sh`
  restore_command form + `/bin/sh` invocation) and bash -n/shellcheck clean.
- **Validation:** `test_pitr_encrypted_cadence.sh` 325 passed/0 failed;
  `bash -n`/shellcheck clean; doc-paths/script-lint/security-ratchet PASS.
- **Honest limits:** disposable privileged arm64 container/systemd, not a
  real host/VM, non-privileged systemd/AppArmor/SELinux, or boot-time hardware;
  timer rapid-fire drop-in only in container; single-host small fixture; no
  multi-host/x86_64/hosted CI/large-scale RTO-RPO SLA; passphrase-only
  AES-256-CBC/PBKDF2 with W226 encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM,
  built-in external KMS/HSM or automatic key rotation) and local
  0444/append-only offsites (not cloud WORM/remote transport); reports/history
  local files; gated pgrust mode remains beta/experimental
  (`production_supported=false`), native PG18 remains the supported PITR path;
  promoted-target `--wal-dir` checksum binding remains open.

## W241 independent MAC key / KMS MAC hook with pgrust 0.4 TLS/SCRAM source and gated PITR cadence (2026-12-28)

Integration validation of W230 independent MAC key/KMS hook + W226
encrypt-then-MAC + W228/W232 TLS/SCRAM + W227 gated pgrust PITR in one
disposable arm64 `postgres:18 --network none --user postgres` container
(official PG18.7 tools, OpenSSL 3.5.10, Perl 5.40.1, W199 pgrust 0.4-beta
artifact `f1f6ea6` at `/art/bin`), scripts mounted read-only from main; no
W241 containers remain. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`.

- **Topology/source:** pgrust 0.4 TLS/SCRAM source on port 55921 with
  ephemeral CA/server cert (CN=localhost, SAN DNS:localhost/IP:127.0.0.1),
  `ssl=on`, `hostssl replication repl`/`hostssl all all` `scram-sha-256`,
  `hostnossl ... reject`, SCRAM hashes for `migrator`/`repl`,
  `wal_level=logical`, `archive_mode=on`, by-reference columnar settings
  (`pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`,
  `pgrust.pgrc_ref_min_bytes=1`), and encrypted `archive_command`
  (`wal_archive_crypt.sh push --offsite-immutable --mac-key-file ...
  --mac-key-id w241-independent-mac-1`); `psql` TLS check
  `migrator|true|TLSv1.3`; wrong CA/wrong password/`sslmode=disable` probes
  rejected. Independent MAC key was a random 64-byte raw 0600 file in
  container `/tmp` (value never argv/logs/reports); KMS hook read envelope
  stdin, received `MAC_KEY_ID`, emitted key bytes only on stdout (private
  0600 temp) and logged only the key id.
- **Encrypted basebackup/WAL:** `basebackup_crypt.sh backup --offsite-immutable
  --offsite-chattr` via libpq TLS env only produced 32,778,272 B ciphertext
  (local 0600, offsite immutable 0444, honest chattr-unavailable warning) with
  W230 v3 manifests (`pgrust-basebackup-manifest-v3` 15 fields /
  immutable `pgrust-basebackup-immutable-manifest-v3` 12 fields,
  `mac_key_source=independent`, `mac_key_id=w241-independent-mac-1`,
  `mac_alg=hmac-sha256`); local+offsite verify PASS with TLS env and with
  `BASEBACKUP_MAC_KEY_FILE`/`BASEBACKUP_MAC_KEY_ID` env. Encrypted WAL
  archive settled at 27 entries at quiescence (4 segments + 1 `.backup` + 22
  `.pgrc`, 95,450 B) in WAL manifest v3 (14 fields) + immutable v3 (12
  fields), local/offsite/immutable verify PASS and fetch exact SHA PASS with
  inherited TLS env; KMS MAC hook basebackup backup/offsite verify/restore +
  `pg_verifybackup` PASS (hook invoked with envelope + key id), adding a
  second basebackup `*.backup` history and new segments so the final archive
  manifest seen by cadence verify-only contained 30 entries (6 segments + 2
  `.backup` + 22 `.pgrc`).
- **Gated pgrust PITR cadence:** `pitr_encrypted_cadence.sh --mode pgrust
  --experimental-pgrust-pitr --pgrust-bin /art/bin --pg-bin
  /usr/lib/postgresql/18/bin` with independent MAC CLI and
  `PITR_ENCRYPTED_MAC_*` env and source TLS env inherited. No-gate negative
  exit 3 (`gated/experimental`). `--verify-only` PASS report/markdown/history
  mode 0600: `encryption.mac_alg=hmac-sha256`,
  `mac_key_source=independent`, `mac_key_id=w241-independent-mac-1`,
  `authenticated=true`, `mac_kms_hook=false` (KMS-env verify-only report
  `mac_kms_hook=true`, hook invoked twice, `MAC_KEY_ID` correct), `pgrc_parts=22`,
  `experimental=true`, `production_supported=false`, `source_flavor/target_flavor=pgrust`.
  Full **T1** PASS via `PITR_ENCRYPTED_MAC_KEY_FILE`/`PITR_ENCRYPTED_MAC_KEY_ID`
  env: markers `before_backup,before_target` (2), items=20, pgrcolumnar events
  4000 checksum `c4f656c7b44cb47244c316e5a32f3dcd` match, timeline 2, pgrust
  target/`pg_checksums --check` PASS, RTO 3s/recovery 2s. Full **T2** PASS via
  CLI: markers including `after_target` (3), events 5000 checksum
  `06c0f02997ae4f777eed0bb440485268` match, timeline 2, pg_checksums PASS, RTO
  4s/recovery 3s. History 3 PASS lines with `mac_alg`/`mac_key_source=independent`/
  `mac_key_id`/`authenticated=true`/`experimental=true`/`production_supported=false`/
  `gate_acknowledged=true`/`pgrc_archive_parts=22`.
- **Negatives (58, fail closed, no target/partial publish, no workdir left):**
  basebackup/WAL missing/wrong MAC key, wrong id, 0644/short/missing key file,
  tampered `mac_key_source`/`mac_key_id`/metadata/ciphertext/v3 header/v3
  immutable manifest, restore/fetch missing/wrong key, wrong passphrase
  restore/fetch/full cadence T1, wrong passphrase verify-only observation
  (independent MAC verify authenticates ciphertext without decrypting; fails
  closed at restore/fetch), wrong CA/wrong password/`sslmode=disable` and
  missing-MAC-key backups with no published label, cadence verify-only tampered
  base/WAL source/id/ciphertext/metadata/v3 header, cadence full T1
  wrong/missing key (`drill.performed=false`, no target), KMS hook exit-1/short
  output; 18 cadence FAIL reports/history mode 0600. Secret sweep PASS:
  independent/wrong MAC key, passphrase/wrong passphrase, DB passwords absent
  from logs/reports/manifests/objects/public server log; no plaintext
  basebackup/tar/workdir; source public log password-redacted.
- **Offline regression tests:** `test_basebackup_crypt.sh` **317** (was 308),
  `test_wal_archive_crypt.sh` **182** (was 175), `test_pitr_encrypted_cadence.sh`
  **341** (was 325); new cases cover independent-MAC env propagation,
  verify wrong passphrase no-decrypt observation, restore/fetch wrong
  passphrase fail-closed with target absent, tampered v3 immutable manifest
  cross-check preserving 0444, and cadence env verify-only/full drill
  restore/fetch MAC arg propagation. No production script bug exposed (W230/
  W232 propagation/parsing/report fields were correct); `bash -n`/shellcheck
  clean.
- **Honest limits:** small-scale arm64 single-container experimental gated
  pgrust (`production_supported=false`; pgrust beta; native PG18 remains the
  production PITR path); passphrase-only AES-256-CBC/PBKDF2 + W230 independent
  MAC/KMS operator hook (no AEAD/GCM, no built-in external KMS/HSM/cloud
  client, no cloud WORM, no automatic rotation); temporary restore target
  private Unix-socket trust auth; independent-MAC verify-only does not decrypt
  so wrong passphrase is only detected at restore/fetch/full drill; no
  multi-host/DNS/x86_64/hosted CI/scale RTO-RPO SLA; bundled W199 pgrust psql
  predates client TLS (official PG18 clients used over TLS).
