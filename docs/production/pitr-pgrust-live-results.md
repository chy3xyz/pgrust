# Experimental pgrust PITR/basebackup live results (W43)

Status: W43 deliverable (2026-12-22). Live Linux **aarch64** container attempt
of the gated experimental pgrust PITR/basebackup path in
`scripts/ops/pitr_drill.sh --source-flavor pgrust --experimental-pgrust`,
using the W42 fast-profile pgrust binaries
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/`) as the source
and official PostgreSQL 18.7 tools as backup/verify client and disposable
restore target.

Result after one minimal harness-only fix to `scripts/ops/pitr_drill.sh`:
**PASS** for the experimental cross-check on this single Linux build/host. This
is **not** production PITR evidence. pgrust remains `v0.4-beta`, is not
recommended as a production primary, and pgrust-side PITR/restore tooling is
still absent/unvalidated; native PostgreSQL 18 remains the source of truth and
supported PITR path. No Rust source was changed, and the experimental gate
default is unchanged (without `--experimental-pgrust`, `--source-flavor pgrust`
still exits 3).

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

- **Production PITR on pgrust:** this was a single experimental cross-check.
  pgrust is not a validated PITR primary and ships no
  `pg_basebackup`/`pg_verifybackup`/`pg_ctl`/`pg_restore`; nothing here
  validates restoring **into** pgrust, pgrust's own PITR tooling, or pgrust as
  source of truth. Production PITR remains native PostgreSQL 18.
- **PITR variants not exercised:** `--target-lsn` on pgrust, reuse of an
  existing `--basebackup` directory (`--basebackup`), targets before/after
  checkpoints, multiple target points, multiple promotions/timeline handling,
  and `archive_timeout`-driven archiving.
- **Scale/workload/edge data:** concurrent writes during basebackup, large
  databases, multiple tables/databases/tablespaces/extensions, large objects,
  `pgrcolumnar` tables, sequences, DDL during backup, and long-running
  transactions were not tested. Only a tiny heap table with a primary key was
  used.
- **Archive failure and corruption:** failed `archive_command`, missing/partial
  WAL segments, corrupted archive files, archive retention/pruning, disk full
  (`ENOSPC`), I/O errors (`EIO`), fsync failure, and power loss were not tested.
- **Operational concerns:** offsite/encrypted archive copies, archive backlog
  monitoring, restore to production hardware, RTO/RPO policy sign-off, and
  repeatable scheduled drills remain open.
- **Platform/build/CI coverage:** one Linux arm64 fast-profile artifact in one
  container; release/full-feature build, x86_64, CI wiring, and repeated runs
  remain unverified.

## Related documents

- `scripts/ops/pitr_drill.sh` (harness fix in this branch)
- `docs/runbooks/backup-restore-pitr.md`
- `docs/production/GOALS.md` (G1, G7)
- `docs/production/linux-build-live-results.md`
- `docs/production/supervisor-live-results.md`

## Cleanup

The pgrust source, native reference source, disposable restore targets, all
temporary directories under `/tmp` inside the container, and the `w43-ops`
container were removed after capturing the evidence above. No other running
containers or host artifacts were modified.
