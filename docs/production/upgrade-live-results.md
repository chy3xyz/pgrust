# Live upgrade/preflight tooling validation results (W26)

Status: live validation record (2026-12-22) for pgrust `v0.4-beta` on macOS
arm64. This is the first execution of
`scripts/ops/preflight_upgrade.sh` and `scripts/ops/logical_upgrade.sh`
against a disposable pgrust source cluster. It is a same-release logical
round-trip and read-only preflight proof, not a cross-version upgrade or
production certification. pgrust remains `v0.4-beta` and is not recommended as
a production primary.

## Environment, builds, and tools

- Host: macOS arm64 (Darwin 26), current user `nx3`, GNU bash 3.2.57,
  ShellCheck 0.12.0, Python 3.9 for free-port selection/JSON validation.
- pgrust build (read-only, existing w24 worktree, **no Rust build run**):
  `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug`
  - build source commit `b655e5de86`, build id `bd3510b`;
  - `postgres --version` -> `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`;
  - `postgres -V` -> `postgres (PostgreSQL) 18.6`;
  - `initdb --version` -> `initdb (pgrust) 18.6`;
  - `psql --version` -> `psql (PostgreSQL) 18.6 (pgrust)`;
  - staged share tree `<bin>/share` with `postgres.bki`, `timezone/`, and
    48 extension `*.control` files;
  - dev-profile note: logs contain `WARNING: regexp engines: spencer only — RE2
    was not linked into this build`; not related to upgrade behavior.
- Official PostgreSQL tools: `/Users/nx3/hb/bin` (Homebrew PostgreSQL 18.7):
  `pg_dump`, `pg_restore`, `psql`, `pg_dumpall`, `postgres`, `initdb` all report
  18.7. Only client tools and pgrust were used for the upgrade drill; native
  PG18 was not used as either source or target in this drill.
- Disposable source runtime:
  `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
  `PGRUST_PGSHAREDIR=<bin>/share`, `PGRUST_TZDIR=<bin>/share/timezone`,
  `-c listen_addresses= -c io_method=sync -c max_stack_depth=60000
  -c shared_buffers=16MB`, private Unix socket directory under a fresh
  `mktemp -d` directory, local trust auth (`-A trust`), UTF8, data checksums
  enabled, dynamic non-default port. All servers, new data directories, dumps,
  and temp run directories were removed after the run; no spawned process was
  left behind.

## Source cluster and representative data

Initialized and started with:

```bash
W24=/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug
HB=/Users/nx3/hb/bin
ulimit -s 65520
export RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR="$W24/share" PGRUST_TZDIR="$W24/share/timezone"
"$W24/initdb" -n -D "$PGDATA" --no-locale --encoding=UTF8 -U postgres \
  -A trust --data-checksums --no-instructions
"$W24/postgres" -D "$PGDATA" -k "$SOCKDIR" -p "$PORT" \
  -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 \
  -c shared_buffers=16MB
```

Source schema/data loaded over the Unix socket with official PG18 `psql`:
`CREATE ROLE app_ro LOGIN`; databases `appdb` and `analytics` in addition to
`postgres`; in `appdb`: `accounts` (`integer` PK, unique email, numeric check,
boolean/timestamp defaults, `jsonb`, UTF-8 text `café 日本語`), `orders`
(identity PK, FK to `accounts`, check, non-unique B-tree index), `order_seq` +
`legacy_orders` sequence default, view `active_accounts`,
`CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler`,
`events ... USING pgrcolumnar` with a non-unique B-tree index, then
insert/update/delete leaving 3 rows and `sum(val)=9.5`; in `analytics`:
`daily_stats` (PK, check, index), `stats_seq`, view `high_days`.
Observed source values: `accounts=3`, `orders=3`, `legacy_orders=2`,
`events=3` (`sum=9.5`), `daily_stats=3`, `active_accounts=2`, `high_days=1`,
`order_seq last_value=1002 is_called=t`, `stats_seq last_value=50 is_called=t`,
7 public indexes and 19 public constraints in `appdb`.

## 1. Preflight (`scripts/ops/preflight_upgrade.sh`)

### Online run (source server running)

```bash
scripts/ops/preflight_upgrade.sh \
  --data-dir "$PGDATA" \
  --pgrust-bin "$W24" \
  --current-pgrust-bin "$W24" \
  --pg-bin "$HB" \
  --host "$SOCKDIR" --port "$PORT" --user postgres --db postgres \
  --target-dir "$RUNROOT" \
  --scan-v03-columnar \
  --json > preflight.json
```

Result: **exit 0**, JSON valid (`python3 -m json.tool`), human run exit 0;
`PASS 34 / WARN 4 / FAIL 0`, overall `WARN`.

Notable PASS checks:

- pgrust target/current `postgres`, `-V`, `initdb` identify pgrust 0.4-beta /
  PostgreSQL 18.6; official PG18.7 `pg_dump`, `pg_restore`, `psql`, `pg_dumpall`
  accepted by major version 18; share tree + 48 extension controls found.
- Data directory: mode 700, `PG_VERSION=18`, `base/` + `pg_wal/`,
  `global/pg_control` size 8192 parsed read-only:
  `pg_control_version=1800`, `catalog_version_no=202506291`,
  `maxAlign=8`, `blcksz=8192`, `xlog_seg_size=16777216`, `float8ByVal=1`,
  `data_checksum_version=1`; `--scan-v03-columnar` found no v0.3 `V1_MAGIC`
  main-fork segment among 1516 `base/*` files.
- Online: server `18.6`/`180006` flavor pgrust, `data_directory` matches
  `--data-dir`, not in recovery, `data_checksums=on` matches control file, all
  databases UTF8, 1 user role, no user tablespaces/slots, 1 pgrcolumnar table
  (`appdb:public.events`) across 3 databases, 3 extension rows all matching
  target control `default_version`.

Expected WARN items (exact details):

- `binary.upgrade_pair`: target and current pgrust report the same version
  `0.4-beta` (same build was passed as both target and current evidence).
- `datadir.state`: `control state=6 (in production)` while the source server
  was online.
- `service.running`: `postmaster.pid PID ... is alive (server running)`.
- `online.roles`: 1 non-builtin role present; `logical_upgrade.sh` does not
  restore globals/roles (`pg_dumpall --globals-only` is separate).

### Offline run after graceful shutdown + read-only proof

After `kill -INT` and graceful shutdown, a manifest of the source data
directory was recorded before and after two offline preflight runs (file
list, SHA-256 of every file, file sizes and mtimes; 4,879 manifest lines):

```bash
scripts/ops/preflight_upgrade.sh \
  --data-dir "$PGDATA" --pgrust-bin "$W24" --pg-bin "$HB" \
  --offline --target-dir "$RUNROOT" --scan-v03-columnar --json
```

Result: **exit 0**, JSON valid; `PASS 23 / WARN 2 / FAIL 0`, overall `WARN`.
`datadir.state` became `control state=1 (shut down)` and `service.running`
became `no postmaster.pid present`; `--scan-v03-columnar` scanned 1521
`base/*` files with no v0.3 magic. Remaining WARNs: optional
`binary.current.pgrust` not provided, and `online.checks` skipped due to
`--offline`.

**Read-only verification: PASS** — `diff` of the before/after manifests was
empty (`DATADIR_MUTATION_CHECK: PASS`: no changes to file list, contents,
sizes, or mtimes). Online queries are SELECT/SHOW only; no script error or
write occurred. No preflight script changes were needed for this local
cluster: `--data-dir`, `--pgrust-bin`, `--current-pgrust-bin`, `--pg-bin`,
`--host` (Unix socket dir), `--port`, `--user`, `--db`, `--target-dir`,
`--offline`, `--scan-v03-columnar`, and `--json` all behaved as documented.

## 2. Logical upgrade (`scripts/ops/logical_upgrade.sh`)

### Target semantics (important)

The script's target is **pgrust only**, not native PostgreSQL 18:
`--new-pgrust-bin` is required and must report pgrust 0.4-beta compatible with
PostgreSQL 18.6 plus `initdb (pgrust) 18.6`. Passing official PG18 binaries as
the target is refused (observed, exit 1):

```text
logical_upgrade.sh: error: target postgres is not pgrust compatible with PostgreSQL 18.6: postgres (PostgreSQL) 18.7 (Homebrew)
```

Therefore this drill is **pgrust 0.4-beta (18.6) -> pgrust 0.4-beta (18.6)**
using official PG18.7 `pg_dump`/`pg_restore`; it is not a cross-version
upgrade and not a native-PG18-target migration.

### Dry run and safety guards

Command (dynamic source port and new target port, private Unix socket only):

```bash
TMPDIR="$RUNROOT_PARENT" scripts/ops/logical_upgrade.sh \
  --pg-bin "$HB" --new-pgrust-bin "$W24" \
  --host "$SOCKDIR" --port "$PORT" --user postgres --all-databases \
  --source-datadir "$PGDATA" \
  --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
  --new-port "$NEWPORT" --dry-run
```

Result: **exit 0**, `dry-run: validation OK`; resolved `pg_dump`/`pg_restore`
from `$HB`, target pgrust 18.6 and share dir, source `18.6
(server_version_num=180006)`, databases `(3): analytics appdb postgres`,
checksums enabled for all tables; `--new-datadir` and `--dump-dir` were not
created.

Safety checks (all behaved safely; failures here are expected refusal tests):

| Test | Result |
|---|---|
| Non-empty `--new-datadir` | **FAIL as designed** (exit 1): `refusing non-empty --new-datadir: ... (choose a new or empty directory)`; existing file untouched |
| Missing `--new-datadir` | **FAIL as designed** (exit 2 usage error): `missing --new-datadir DIR` |
| `--new-datadir` inside `--source-datadir` | **FAIL as designed** (exit 1): `refusing: --new-datadir (.../srcdb/newchild) is the same as or inside the old/source data directory (.../srcdb)` |
| Native PG18 binaries as `--new-pgrust-bin` | **FAIL as designed** (exit 1): target is not pgrust compatible (see above) |

### Real drill #1: all databases (pre-fix script)

```bash
TMPDIR="$RUNROOT_PARENT" scripts/ops/logical_upgrade.sh \
  --pg-bin "$HB" --new-pgrust-bin "$W24" \
  --host "$SOCKDIR" --port "$PORT" --user postgres --all-databases \
  --source-datadir "$PGDATA" \
  --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
  --new-port 65017 --keep
```

Result: **exit 0**, `LOGICAL_UPGRADE_OK ... databases=3 tables=5 checksums=5
checksum_skipped=0 extensions_upgraded=0 verify_sql=0`.

- Dumps (custom format, SHA-256 self-verified): `analytics` 2,888 bytes,
  `appdb` 7,796 bytes, `postgres` 1,057 bytes.
- New pgrust cluster initialized UTF8/checksums/trust; temporary server started
  on a private socket only and reported `18.6`/pgrust/`data_checksums=on`;
  `analytics` and `appdb` created UTF8 from `template0`; source `postgres`
  reused the fresh cluster's `postgres`; `pg_restore --exit-on-error
  --no-owner --no-privileges --no-tablespaces` exited 0 for all three.
- Verification: `analytics` tables=1 checksums=1; `appdb` tables=4 checksums=4
  columnar=1; `postgres` tables=0; all row counts and automatic table
  checksums matched source.
- Independent post-restore target inspection (started the new data directory
  read-only/disposable on a short private socket, then stopped it):
  - databases `analytics|UTF8`, `appdb|UTF8`, `postgres|UTF8`;
  - `appdb`: accounts=3, orders=3, legacy_orders=2, events=3,
    active_accounts=2, events_sum=9.5, jsonb/UTF-8 note `café 日本語`, 7 public
    indexes and 19 public constraints, `pgrcolumnar` access method present,
    `events` relam `pgrcolumnar`, sequences `order_seq 1002/t` and
    `stats_seq 50/t` matching source;
  - `analytics`: daily_stats=3, high_days=1, stats_seq 50/t matching source.
  - `pg_restore --list` of the appdb dump contains
    `ACCESS METHOD - pgrcolumnar`, `TABLE public events`, `TABLE DATA public
    events`, and `INDEX public events_kind_idx` plus the ordinary tables,
    sequences, views, constraints, and FK.

**Columnar result:** the v0.4 `pgrcolumnar` table (access method registration,
columnar table, non-unique index, inserted then updated/deleted rows) dumped
with official PG18.7 `pg_dump` and restored into the new pgrust v0.4 target
without error; no columnar limitation triggered in this same-release drill.
The script did not mask any restore failure (exit-on-error, restore logs
tailed on failure), but no restore failure occurred. v0.3 columnar refusal,
v0.3 dump tooling, and native PG18 columnar targets are still unverified (see
below).

**Limitations observed/expected:** the source role `app_ro` (and other
globals/roles) is not restored by per-database dumps (`--no-owner
--no-privileges --no-tablespaces`); preflight warned about it. Tablespaces,
ACLs, database-level settings, replication slots, and cross-database snapshot
atomicity are also not handled by this script (as documented in its help and
the runbook).

### Bug found and fixed: false ERROR/FATAL log warning

On the successful pre-fix run, the script printed:

```text
logical_upgrade.sh: warning: temporary server log contains ERROR/FATAL/PANIC lines; inspect .../postgres.log (or keep logs with --keep):
2026-12-22 02:45:13.822 CST [18460] WARNING:  regexp engines: spencer only — RE2 was not linked into this build (regex_engine=auto has no re2 tier; SET regex_engine=re2 will error)
2026-12-22 02:45:13.848 CST [1002] LOG:  gravity: columnar catalog loaded: 0 relations, 0 generations, 0 parts, sections 0 complete / 0 completed in 0 us (0 bytes held), 0 errors, 7 us, part fds 0 open of 16
2026-12-22 02:45:16.457 CST [1035] FATAL:  terminating connection due to administrator command
```

Cause: the exit-time log scan used case-insensitive substring matching
`grep -qiE 'FATAL|PANIC|ERROR'`, which matched the warning word `error)`, the
informational phrase `0 errors`, and the normal shutdown
`FATAL: terminating connection due to administrator command` emitted when
background workers are disconnected. It also told operators to inspect a run
directory that is deleted unless `--keep` was passed.

Fix (`scripts/ops/logical_upgrade.sh` only): match severity tokens
case-sensitively at a message boundary
`(^|[[:space:]])(ERROR|FATAL|PANIC):`, filter the expected administrator-
command shutdown FATAL line, and mention `--keep` in the warning. Genuine
ERROR/FATAL/PANIC log lines are still reported (tail 10).

### Real drill #2: post-fix single database with rename/custom assertions

```bash
TMPDIR="$RUNROOT_PARENT" scripts/ops/logical_upgrade.sh \
  --pg-bin "$HB" --new-pgrust-bin "$W24" \
  --host "$SOCKDIR" --port 54307 --user postgres \
  --db appdb --source-datadir "$PGDATA" \
  --new-datadir "$NEWDATA2" --dump-dir "$DUMPDIR2" \
  --new-port 54308 --target-db appdb_restored \
  --table accounts --expect-rows accounts=3 \
  --verify-sql "SELECT count(*) = 3 FROM accounts"
```

Result: **exit 0**, `LOGICAL_UPGRADE_OK ... databases=1 tables=4 checksums=4
checksum_skipped=0 extensions_upgraded=0 verify_sql=1`; custom assertion
`table accounts (appdb_restored): rows=3 (expected OK)`; no false
`ERROR/FATAL/PANIC` log warning was emitted (`LOG_WARNING_CHECK: PASS`).
Post-fix `--dry-run` also exited 0 and created no files.

## 3. Static validation (worktree, 2026-12-22)

| Check | Result |
|---|---|
| `bash -n scripts/ops/preflight_upgrade.sh` | **PASS** (exit 0) |
| `bash -n scripts/ops/logical_upgrade.sh` | **PASS** (exit 0) |
| `shellcheck scripts/ops/preflight_upgrade.sh` (0.12.0) | **PASS** (exit 0, no findings) |
| `shellcheck scripts/ops/logical_upgrade.sh` (0.12.0) | **PASS** (exit 0, no findings) |
| `preflight_upgrade.sh --help` | **PASS** (exit 0) |
| `logical_upgrade.sh --help` | **PASS** (exit 0) |
| `logical_upgrade.sh --dry-run` pre- and post-edit | **PASS** (exit 0, no files created) |
| JSON outputs (`--json` online/offline) | **PASS** (`python3 -m json.tool`) |

## 4. Proven vs still NEEDS-VERIFICATION

### Proven by this live run

- `preflight_upgrade.sh` works online and offline against a real pgrust
  0.4-beta local cluster, parses read-only control-file fields, detects UTF8
  databases, checksums, pgrcolumnar table, non-builtin role warning, and
  emits valid PASS/WARN/FAIL JSON. Offline run left the stopped data directory
  byte/size/mtime-identical.
- `logical_upgrade.sh` enforces required/empty non-overlapping `--new-datadir`,
  rejects native PG18 as target, uses official PG18.7 `pg_dump`/`pg_restore`
  and pgrust `initdb`/`postgres`, creates a fresh UTF8 checksummed pgrust
  target, restores multiple databases including source `postgres` reuse, and
  verifies table lists, row counts, table checksums, columnar table lists,
  extensions, `--target-db`, `--table`, `--expect-rows`, and `--verify-sql`.
- Same-release pgrust v0.4 logical round-trip preserves ordinary tables,
  constraints, indexes, views, sequences (values), jsonb/UTF8 data, and a
  `pgrcolumnar` access method/table/data/index. The false log-warning bug was
  fixed and re-verified with a real post-fix run.

### Still NEEDS-VERIFICATION / not claimed

- **Cross-version pgrust upgrade** (e.g. `v0.3` -> `v0.4` or a future
  release): not tested; only one pgrust build (`0.4-beta`, build `bd3510b`)
  was available. No second version binary/share was used.
- **Downgrade / in-place binary swap:** not tested; no newer/older binary pair
  and no format-changing dataset. Same-format in-place swap and rollback still
  rely on the runbook policy, not live evidence.
- **v0.3 columnar upgrade:** no v0.3 binary/tooling/sample data was available.
  The `V1_MAGIC` refusal path and "dump with v0.3 tooling then restore" flow
  remain unexecuted; `--scan-v03-columnar` was only verified as a negative
  scan (no v0.3 files).
- **Native PostgreSQL 18 <-> pgrust:** not exercised. `logical_upgrade.sh`
  refuses native PG18 as target (observed); using native PG18 as a source is
  supported by the script code but was not run here. Manual logical export
  from pgrust to native PG18 (where no `pgrcolumnar` AM/format exists) remains
  unverified. Non-UTF8 native source transcoding was not tested.
- **Columnar depth/limitations:** the same-release v0.4 columnar table round
  trip passed. Compaction/multi-part columnar tables, `sorted_by`/reloptions,
  add/drop column schema evolution, large columnar volumes, v0.3 format,
  native-PG18 restore of pgrust columnar data, and any explicit restore error
  path remain unverified. No columnar restore failure occurred in this drill
  to capture.
- **Explicit pgrust format marker:** implemented after the W26 live run:
  `PGDATA/PGRUST_FORMAT` is written by `initdb` and validated by server startup,
  preflight (`datadir.pgrust_format`), and `pg_combinebackup`; see
  `docs/architecture/format-and-upgrade-policy.md` §3.1. Unit tests and
  `scripts/ops/test_preflight_upgrade.sh` cover valid/legacy/malformed/newer/
  mismatched markers, but preflight has not yet been re-run live against a
  freshly initialized cluster carrying the marker, and no cross-version
  marker-bump drill exists. Serialized `RM_PGRC_ID` WAL/columnar format
  compatibility across releases remains a design/open item.
- **Preflight negative/edge cases:** corrupt/truncated control file, control
  CRC mismatch (not checked by script), wrong catalog version, non-UTF8
  database, v0.3 segment positive hit, `--strict` failure behavior, and
  native PG18 online flavor (`native-or-unknown`) were not exercised live.
- **Logical upgrade coverage gaps:** globals/roles are **not** restored
  (observed source role warning; no restore attempted); `pg_dumpall
  --globals-only` was not run; tablespaces, owners/ACLs/privileges,
  database-level settings/comments, replication slots/subscriptions, large
  objects, and cross-database snapshot consistency were not tested.
  `--compress`, `--checksum-row-limit`, `--no-checksums`, extension version
  changes/`ALTER EXTENSION UPDATE`, and large-database timing/space behavior
  were not exercised live.
- **Production cutover:** temporary trust auth on a private socket, config/
  `pg_hba.conf` handoff, service stop/start, rollback drill, and post-cutover
  application smoke tests were not performed by design.

## Conclusion and recommended next task

Preflight and logical upgrade tooling are now validated end-to-end on a real
disposable pgrust 0.4-beta cluster, with one real script bug fixed (false log
scan warning). This run does **not** validate a cross-version upgrade,
downgrade, or native PG18 migration.

Recommended next task: obtain/build a second pgrust release (or a v0.3
fixture/tooling) and run the same preflight + logical upgrade drill as a true
cross-version upgrade, including a v0.3 columnar table refusal/dump/restore
test and a native PG18 source/target interoperability drill; add negative
preflight fixtures (wrong catalog/control fields, non-UTF8 DB, synthetic v0.3
magic file) and wire these live upgrade drills into CI when release artifacts
are available.

## W101 live `PGRUST_FORMAT` marker validation (2026-12-23)

Status: **live Linux aarch64 validation** of the W97 format marker on a fresh
Linux `fast-profile` build of checkout `4fc1e7f8a9` (worktree
`/Users/nx3/ws_outrepo/pgrust-wt/w101-live-validation`). This closes the W26
"preflight has not been re-run live against a freshly initialized cluster
carrying the marker" gap and exercises malformed/newer marker refusal on the
real server binary. It is not a cross-version marker-bump upgrade drill.

Environment: artifact `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin/`
(`postgres` SHA-256 `6e307ae1eb382f15959433c2ea5e70856ebff8b9048d0b4c13a4a11e97074fdb`,
`initdb` `3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876`),
run inside a disposable `postgres:18` container (Debian 13, official PostgreSQL
18.7 client tools `/usr/lib/postgresql/18/bin`) as unprivileged user
`postgres` with `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
`PGRUST_PGSHAREDIR=/pgrust-bin/share`, `PGRUST_TZDIR=/pgrust-bin/share/timezone`.

### `initdb` marker and real server startup

```bash
/pgrust-bin/initdb -D /work/data --no-locale --encoding=UTF8 \
  -U postgres -A trust --data-checksums --no-instructions
```

`initdb` exited 0 and wrote `PGDATA/PGRUST_FORMAT` mode 0600 (162 bytes):

```text
marker_version=1
pgrust_format_version=1
pg_compat_version=18.6
pg_control_version=1800
catalog_version_no=202506291
xlog_page_magic=0xD118
pgrc_format_version=1
```

The real server started from that data directory with
`-c listen_addresses= -c io_method=sync -c max_stack_depth=60000
-c shared_buffers=16MB -c fsync=on`; `SELECT 1` returned `1`, `version()`
reported `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`,
and `SHOW data_directory` returned `/work/data`. Graceful `SIGINT` shutdown
logged `received fast shutdown request` ... `database system is shut down`.

### Online/offline preflight against the marker-bearing cluster

```bash
scripts/ops/preflight_upgrade.sh \
  --data-dir /work/data --pgrust-bin /pgrust-bin --current-pgrust-bin /pgrust-bin \
  --pg-bin /usr/lib/postgresql/18/bin --share-dir /pgrust-bin/share \
  --host /work --port 55420 --user postgres --db postgres \
  --target-dir /work --scan-v03-columnar --json
```

- Online: **exit 0**, JSON valid, `PASS 35 / WARN 4 / FAIL 0`, overall `WARN`.
  `datadir.pgrust_format` **PASS**: `PGRUST_FORMAT marker valid:
  marker_version=1 pgrust_format_version=1 pg_compat_version=18.6
  pg_control_version=1800 catalog_version_no=202506291 xlog_page_magic=0xD118
  pgrc_format_version=1`. Expected WARNs: same target/current version
  `0.4-beta`, `datadir.permissions` checker root vs owner postgres,
  `datadir.state` control state 6 (in production), `service.running` alive
  `postmaster.pid`.
- Offline after graceful shutdown: **exit 0**, `PASS 26 / WARN 3 / FAIL 0`,
  `datadir.pgrust_format` **PASS**; remaining WARNs are same-version pair,
  permissions checker mismatch, and `online.checks` skipped for `--offline`.
  A SHA-256 manifest of all files under `/work/data` before and after the
  offline preflight was identical (`diff` empty).

### Malformed and newer marker refusal on the real binary

Original marker restored between cases; each case then started the server in
the foreground with `timeout 25` and captured exit status/log:

| Marker case | `preflight_upgrade.sh --offline` | Real server startup |
|---|---|---|
| Malformed line 2 (`this-is-not-key-value`) | exit 1, `datadir.pgrust_format` FAIL: `malformed marker line (expected key=value): this-is-not-key-value` | exit 1; `FATAL: data directory format marker is invalid`; `DETAIL: File "/work/data/PGRUST_FORMAT": malformed marker line 2 (expected key=value)`; `HINT: Restore the data directory from backup or reinitialize it with initdb; do not edit PGRUST_FORMAT.` |
| Newer `pgrust_format_version=2` | exit 1, `datadir.pgrust_format` FAIL: `data directory uses newer pgrust_format_version=2 (this release supports 1); dump/restore into a new cluster or use matching binaries` | exit 1; `FATAL: database files are incompatible with server`; `DETAIL: The data directory's pgrust format marker "/work/data/PGRUST_FORMAT" is not compatible with this server: data directory uses newer pgrust_format_version 2 (this server supports 1).` |

Both refusal logs contain only the typed `FATAL`/`DETAIL`/`HINT` lines, with no
Rust panic or abort diagnostics. After restoring the original marker byte-for-byte
(`cmp` identical), the server restarted on `/work/data`, `SELECT 1` returned
`1`, and graceful shutdown again logged `database system is shut down`.

Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/`:
`evidence/w97-{initdb.log,preflight-online.json,preflight-offline.json,preflight-malformed.json,preflight-newer.json}`
and `logs/w97-{initdb-marker.txt,server-start.txt,shutdown-offline.txt,marker-refusals.txt,restore-start.txt,restore-stop.txt}`.
No script or Rust source changes were needed for W97. Remaining open:
cross-version marker bump/downgrade with a second binary, `pg_combinebackup`
live marker refusal, and native PostgreSQL 18 interoperability.


## W173 real v0.3.1 -> v0.4 cross-version upgrade, columnar dump/restore, and swap/rollback (2026-12-23)

Status: **live Linux aarch64 validation** of a real cross-version upgrade from
git commit `1bc8065fa9` (`pgrust v0.3.1`, branch history) to the current
`v0.4-beta` build, including a real v0.3 `pgrcolumnar` table, same-format
v0.4 build swap, failed-restore safety, and rollback. All runs were in
disposable `postgres:18` containers (`--network none --user postgres`, uid
999, official PostgreSQL 18.7 tools `/usr/lib/postgresql/18/bin`, Debian 13).
Evidence root: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/`
(`evidence/` includes JSON/logs/napshot manifests/dumps; `live/run.sh` is the
exact driver; `snapshot`/v0.4 target data dirs remain under `live-work/`).
No Rust engine bug or logical-upgrade behavior bug was found; one preflight
gap was fixed (legacy current release without `initdb`). No hosted Actions
claim is made.

### Artifacts, versions, and hashes

- **v0.3.1 source/build:** `git archive 1bc8065fa9` to an isolated source dir
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/src-v031`, tree
  SHA-256 `82e4405cb9a0e76aaef85c83d9c5ca776fd434f042aaceddcd8f710d80fe8a64`),
  built in `w168-arm64-builder:rust1.96` (Rust 1.96.0, libre2-dev) with
  isolated `CARGO_HOME`/`CARGO_TARGET_DIR` under the artifact directory:
  `cargo build --release --locked --bin postgres`. Only `postgres` is shipped
  by that release (`bin-v031/postgres`, 58,584,008 bytes, SHA-256
  `ca214f2ab9a54cdc451e4015c153b31cf6139ef70a334b704feec83c7fad1334`);
  `--version` -> `pgrust 0.3.1 (PostgreSQL 18.6 compatible)`, `-V` ->
  `postgres (PostgreSQL) 18.6`; `version()` ->
  `PostgreSQL 18.6 (pgrust 0.3.1) on aarch64-unknown-linux-gnu, 64-bit`.
  Build log `logs/build-v031.log`; metadata `evidence/v031-build-info.json`.
  v0.3.1 shipped no `initdb`, `psql`, or `pg_dump`; official PG18.7 initdb/psql
  and share were used with the v0.3.1 server, as that release's README
  required.
- **v0.4 build A:** W168 release tarball
  `pgrust-0.4-beta-linux-aarch64.tar.gz` (SHA-256
  `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`,
  BUILD_INFO commit `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b`, build ID
  `f1f6ea6`, dist/`main_main/full`), extracted read-only; `bin/postgres`
  SHA-256 `f360a12389b0e019cef2037310861f5752769146aaa9a391ec65490dedb01aa8`,
  `initdb` `d7344798b67808588deb50d8ec556370f4647908d31a4d891f13079e7bec1bb7`,
  `psql` `97231b94e06d0f8272a1a2e1e89fd4c31b51847cbfb73cd124725d30aab55d03`.
- **v0.4 build B (same-format swap):** W157 release tarball
  `pgrust-0.4-beta-linux-aarch64.tar.gz` (SHA-256
  `05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`,
  BUILD_INFO commit `43a5936828ebf478f5c0d503d2e293335644fa85`, build ID
  `43a5936`, dist/`main_main/full`); `bin/postgres` SHA-256
  `0dd1dd2b25a9c1b4d71ba9774558f45be85e6f9b93a612be05e276534288c663`.
  Both v0.4 builds write the same 162-byte `PGRUST_FORMAT` tuple
  (`marker_version=1`, `pgrust_format_version=1`, `pg_compat_version=18.6`,
  `pg_control_version=1800`, `catalog_version_no=202506291`,
  `xlog_page_magic=0xD118`, `pgrc_format_version=1`).
- Official tools used for SQL/globals/dump/restore: PostgreSQL 18.7 from
  `postgres:18` (Debian 18.7-1.pgdg13+5); hashes in
  `evidence/00-binary-sha256.txt`.

### Source cluster and real v0.3 columnar format

Official PG18.7 `initdb` (UTF8, data checksums, `--no-locale`, trust on a
private Unix socket) created a `PG_VERSION=18` / `catalog_version_no=202506291`
cluster with **no** `PGRUST_FORMAT` marker, as expected for the pre-marker
v0.3.1 release. v0.3.1 started with official share
`/usr/share/postgresql/18` + `/usr/share/zoneinfo`, `ulimit -s 65520`,
`RUST_MIN_STACK=33554432`, `io_method=sync`, `max_stack_depth=60000`.

Schema/data loaded (`evidence/logs/01-source-setup.log`,
`evidence/01-source-*.txt`): role `app_ro`; databases `appdb` and `analytics`;
in `appdb`: `accounts` (PK, unique email, unique lower(email) index,
numeric check, defaults, jsonb `{"tier":"gold","tags":["a","b"],"note":"café
日本語"}`, UTF-8 text `café 日本語`, nullable row), `orders` (identity PK, FK,
checks, unique `(account_id,amount)`, non-unique account/status B-tree
indexes), `order_seq` + `legacy_orders` sequence default, views
`active_accounts`/`order_totals`, and `CREATE ACCESS METHOD pgrcolumnar TYPE
TABLE HANDLER heap_tableam_handler` + `events (id int, kind text, val bigint,
event_date date, note text) USING pgrcolumnar` loaded in two INSERT statements
(5 rows, `sum(val)=150`); in `analytics`: `daily_stats` (PK, check, unique +
non-unique indexes), `stats_seq`, view `high_days`. Observed source values:
`accounts=3` balance `205.50`, `accounts_md5=e11a0d0f...`, `orders=3`
`7985987c...`, `legacy_orders=2` `fb43d213...`, `order_seq=1002|true`,
`events_count=5`, `events_sum=150`, `stats_seq=50|true`, `active_accounts`
2 rows, `order_totals` 2 rows, 8 public indexes, 24 public constraints.

`events` occupies a single old-format main-fork segment file
`base/16385/16455` (8192 bytes; `sha256
7a04e57dd293d6956efbbb0af41df3a1e2e4f8f1d550458439bd05e59a9adc1d`). First 8
bytes are `31 65 72 6f 74 73 62 63` = little-endian
`0x6362_7374_6f72_6531` (`CB_MAGIC`/`V1_MAGIC`, ASCII `1erotsbc`/cbstore1);
offset 8 u32 is old `CB_VERSION=8`. There is no per-table `pgrc_*` directory.
Old v0.3.1 capabilities observed: `UPDATE events` and `DELETE FROM events`
are unsupported (`XX000: pgrcolumnar does not support system columns`), no
`pgrc_flush` helper exists in `pg_proc` (statement-end flush publishes), and
data stayed `5|150`; old columnar is append/COPY/scan-only.

### 1. Preflight: real v0.3.1 detection, positive scan, legacy binaries, read-only proof

Before the fix, running current preflight with `--current-pgrust-bin` pointing
at the real v0.3.1 artifact exited 1 solely because `binary.current.initdb`
was a FAIL (`missing executable: /v031/initdb`); captured in
`evidence/00-baseline-preflight-v031-missing-current-initdb.json`
(`PASS 29 / WARN 3 / FAIL 1`). v0.3.x shipped only the server binary (using
official PG18 initdb), so `preflight_upgrade.sh` now records a **WARN** for a
missing current initdb with that explanation while the target `--pgrust-bin`
still FAILs if pgrust initdb is missing. Offline tests cover both cases.

Final results (`evidence/03-preflight-*.json`, all `--json` valid):

- **Offline, stopped v0.3.1 source** (`--scan-v03-columnar --offline`):
  **exit 0, `PASS 29 / WARN 4 / FAIL 0`, overall WARN**. WARNs:
  `binary.current.initdb` (legacy missing, explained); `datadir.pgrust_format`
  legacy absent; **`datadir.columnar_v03` WARN: found 1 v0.3.x pgrcolumnar
  main-fork segment (V1_MAGIC) among 1515 `base/*` files scanned: 16455**;
  `online.checks` skipped offline. `datadir.pgrust_format` WARN text explains
  legacy acceptance and no marker write.
- **Read-only proof:** full manifest (file list/SHA-256/size/mtime) of the
  stopped source before and after offline preflight was identical
  (`03-readonly-before.hash == 03-readonly-after.hash
  0feae265...32185384b`; `03-readonly-diff.txt` empty). Preflight did not
  write or create `PGRUST_FORMAT`.
- **Offline ordinary-only copy** (v0.3.1 served a copy and dropped `events` +
  `pgrcolumnar`; magic manifest empty): **exit 0, `PASS 30 / WARN 3 / FAIL 0`**;
  `datadir.columnar_v03` **PASS**: no v0.3 V1_MAGIC found among `base/*` (scan
  differentiates positive/negative).
- **Online while v0.3.1 source server was running** (same options + socket/
  port): **exit 0, `PASS 37 / WARN 6 / FAIL 0`, overall WARN**. In addition to
  legacy initdb/marker/positive scan, expected WARNs `datadir.state` control
  state 6 (in production) and `service.running` PID alive; **`online.roles`
  WARN: 1 non-builtin role present; logical_upgrade.sh does not restore
  globals/roles**; PASS checks include `online.server_version`
  (`18.6`/`180006` flavor pgrust with `pgrust 0.3.1` banner),
  `online.data_directory`, checksums `on`, all UTF8, no tablespaces/slots,
  `online.columnar` (`1 pgrcolumnar table across 3 databases: appdb:public.events`),
  extensions (3 rows, default versions match target share).
- **Offline on fresh v0.4 target after logical upgrade** (with current v0.3.1
  evidence): **exit 0, `PASS 31 / WARN 2 / FAIL 0`**; `datadir.pgrust_format`
  **PASS** (`PGRUST_FORMAT marker valid: marker_version=1
  pgrust_format_version=1 ...`), `datadir.columnar_v03` **PASS** no v0.3
  magic; WARNs only legacy current initdb + offline online-checks skipped.
- **Offline on swap cluster** with target A / current B: **exit 0,
  `PASS 31 / WARN 2 / FAIL 0`**; marker valid PASS, no v0.3 magic PASS; WARNs
  same `0.4-beta` version pair (build IDs differ in SQL `version()`; preflight
  compares release versions) + offline online-checks skipped.

### 2. Direct v0.4 startup on copies of v0.3.1 data dirs (no `PGRUST_FORMAT`)

- **(a) Ordinary-only v0.3.1 dir:** v0.4 (`build f1f6ea6`) **started**,
  accepted the missing `PGRUST_FORMAT` as legacy, `SHOW data_checksums=on`,
  and `ordinary_core` snapshot (`accounts/orders/legacy_orders` counts, row
  MD5s, jsonb/UTF-8, sequence `1002|true`, views) matched source exactly.
  After graceful stop, `PGRUST_FORMAT` was still **absent** (v0.4 did not
  write/upgrade the marker). Verdict `04-direct-ordinary-verdict.txt`.
- **(b) Columnar-bearing v0.3.1 dir:** v0.4 **started** and ordinary tables
  matched source; `events` existed. `SELECT count(*), sum(val) FROM events`,
  `SELECT * FROM events`, `INSERT`, `UPDATE`, and `DELETE` each returned the
  typed error **SQLSTATE `0A000`**:
  `pgrcolumnar: table "events" is in the v0.3.x columnar format, which this
  server does not read` with hint `Dump pgrcolumnar tables with the v0.3.x
  binary before upgrading, and restore them after.` (`04-direct-columnar-refusal.log`).
  No rows were returned and no wrong/empty data was fabricated; the server
  stayed up and logged typed ERRORs, no Rust panic/abort. The old columnar
  file SHA-256 was unchanged after startup/queries (`04-direct-columnar-verdict.txt`);
  `PGRUST_FORMAT` remained absent. `v0.4 pg_checksums --check -D` on the
  stopped copy exited **1** read-only with
  `file ".../base/16385/16455" is a pgrcolumnar v0.3 segment file (V1_MAGIC);
  v0.3 columnar data is not readable by this version and requires dump/restore
  with the v0.3 binary` and `Bad columnar files: 1`; before/after full
  manifest diff was empty (`04-pgchecksums-readonly.diff`).
- **Conclusion:** legacy absence of `PGRUST_FORMAT` is tolerated on v0.4
  startup for ordinary v0.3 data without mutation; v0.3 columnar is refused
  loudly with `0A000`, never silently read/overwritten; logical dump/restore
  is required for columnar data.

### 3. Real logical upgrade v0.3.1 -> v0.4 (`logical_upgrade.sh`)

- **Source globals warning/limitation:** preflight online warned
  `online.roles: 1 non-builtin role(s) present`. Official PG18.7
  `pg_dumpall --globals-only` against the v0.3.1 source captured `CREATE ROLE
  app_ro` (plus `postgres`) (`evidence/05-globals-only.sql`). `logical_upgrade.sh`
  intentionally restores no globals/roles (`--no-owner --no-privileges
  --no-tablespaces`); the v0.4 target has `app_ro` count **0** and no
  app-object owners/privileges restored (documented limitation; manual
  globals apply is required).
- **Dry-run:** exit 0, `dry-run: validation OK`, source `18.6
  server_version_num=180006`, databases `analytics appdb postgres`, created
  neither `--new-datadir` nor `--dump-dir` (`05-logical-rcs.txt`).
- **Safety refusals:** non-empty `--new-datadir` exit 1 (`refusing non-empty
  --new-datadir`); `--new-datadir` inside `--source-datadir` exit 1
  (`is the same as or inside the old/source data directory`); exit codes
  recorded in `05-logical-rcs.txt`.
- **Real `--all-databases` run:** exit 0,
  `LOGICAL_UPGRADE_OK new_datadir=/work/v04-upgrade new_port=55441
  dump_dir=/work/dumps databases=3 tables=5 checksums=5 checksum_skipped=0
  extensions_upgraded=0 verify_sql=0`; each DB verified with
  `appdb: tables=4 checksums=4 columnar=1`. Dumps copied to
  `evidence/dumps/`: `analytics` 3,159 B (`9c9d3c57...`), `appdb` 9,298 B
  (`45af7dec...`), `postgres` 1,071 B (`7f02a5e6...`) with `.sha256`/`.meta`.
  `pg_restore --list` on the appdb dump contains `ACCESS METHOD - pgrcolumnar`,
  `TABLE public events`, `TABLE DATA public events`, `accounts`, `orders`,
  `legacy_orders`, sequences, both views, PK/unique/FK/check constraints and
  indexes (`05-pg_restore-list-appdb_*.txt`).
- **Independent v0.4 target inspection:** target `PGRUST_FORMAT` valid (above);
  all connectable DBs UTF8; `appdb` snapshot (ordinary + columnar + catalog)
  and `analytics` snapshot are byte-identical to the source snapshots
  (`01-source-appdb-snapshot.txt` vs `05-target-appdb-snapshot.txt`; all
  `05-diff-*.txt` empty):
  - accounts 3 rows / balance 205.50 / md5 `e11a0d0f...`; UTF-8/jsonb
    `alice@example.com|café 日本語|café 日本語`; orders 3 / `7985987c...`;
    legacy_orders 2 / `fb43d213...`; `order_seq=1002|true`;
    views active_accounts 2 rows / order_totals `1:2:15.75,2:1:20.00`;
  - **v0.3 columnar `events` restored into v0.4 new format:** count 5, sum
    150, values identical including UTF-8/date
    (`1:click:10:2026-01-01:café,...`), `relam=pgrcolumnar`;
  - analytics `daily_stats=3` md5 `aeb670a7...`, `stats_seq=50|true`,
    `high_days=2026-01-02:50,2026-01-03:70`, indexes=3/constraints=5;
  - catalogs identical: tables `accounts,events,legacy_orders,orders`, views
    `active_accounts,order_totals`, 8 indexes, 24 constraints in appdb.
- **Target columnar on-disk conversion:** `events` `pg_relation_filepath` is
  `base/16403/16423`: main fork is an empty 0-byte file and the new v0.4
  columnar data lives in sibling `base/16403/pgrc_16423/` (`CURRENT`,
  `manifest-1/2.pgrcm`, `part-1.pgrc`, `part-1-stats-1.pgrcs`, `WALGEN`,
  `rowid`, `segext`, `bankstats-2.pgrcbs`). Whole-target magic scan found no
  v0.3 `V1_MAGIC` files (`05-target-magic-files.txt` empty). Target offline
  preflight validated marker and scan.
- **Source untouched / failed-restore safety:** source `base/` manifest hash
  was identical before/after the successful upgrade and failed-restore test
  (`05-source-base-unchanged-*.txt` empty), and the source v0.3 columnar file
  SHA-256 was unchanged; the only full-manifest diff was the running source's
  `pg_wal` segment write/mtime (`05-source-full-runtime-diff.txt`). A
  fault-injected `pg_restore` wrapper (runs real `--section=pre-data`, then
  exits 1) made `logical_upgrade.sh` exit 1 with
  `pg_restore failed for source database 'appdb' -> target 'appdb'`; the
  partial target data dir was preserved (`PGRUST_FORMAT` present), temp run
  dir under `TMPDIR` was removed (no `--keep`), dump remained in
  `--dump-dir`, and restarting v0.4 on the partial target showed `accounts`
  and `events` tables exist with 0 rows (`05-failed-target-partial-state.txt`).
  Source server remained intact and responsive.
- **Rollback after v0.3 -> v0.4:** v0.3.1 was restarted on a copy of the clean
  pre-upgrade stopped snapshot (`v031-snapshot`), reporting `pgrust 0.3.1`;
  role `app_ro` count 1; ordinary/columnar/analytics snapshots matched
  original (`05-rollback-diff-*.txt` empty); old columnar file present with
  first 8 bytes `3165726f74736263`. The untouched snapshot remains under
  `live-work/v031-snapshot`.

### 4. Same-format in-place v0.4 build swap + rollback

Fresh cluster initialized by build A (`f1f6ea6`, W168 `dist`); marker 162 B
SHA-256 `f14b40baabfb9fc5fd178934adcb606bbaca66050acae51c37a39138c4bbfc6b`.
Run sequence: A1 start -> create ordinary `kv` (PK/check/view/sequence) +
v0.4 `col` `USING pgrcolumnar` (2 rows, sum 300) -> stop -> B start (build
`43a5936`, W157 `dist`) on same data dir (SQL `version()` shows build
`43a5936`, identical pre-write snapshot) -> B inserts ordinary row + columnar
row -> stop -> A2 restart (`build f1f6ea6`) reads both B-written rows
(`kv_count=4`, `kv_md5=aea05a6c...`; `col_count=3`, `col_sum=600`,
`col_rows=1:alpha:100,2:beta:200,3:gamma:300`) -> stop. `PGRUST_FORMAT` hash
and bytes were identical after A1/B/A2
(`06-swap-marker-hashes.txt`); snapshots diff empty; offline preflight marker
valid/PASS. This validates same-format in-place swap and rollback between two
different v0.4 commits/build IDs, including new-format columnar data.

### 5. Fixes, static validation, and remaining gaps

- **Fixed preflight gap:** `scripts/ops/preflight_upgrade.sh` treats a
  missing `initdb` in `--current-pgrust-bin` as WARN (legacy v0.3.x shipped
  only `postgres`), while a missing target initdb remains FAIL; help text
  updated for v0.3 tooling/logical path. `scripts/ops/test_preflight_upgrade.sh`
  extended with legacy-current/target-noinitdb and positive/negative
  `--scan-v03-columnar` cases and wired into `scripts/ci/verify-all.sh --lane
  script-dry-runs`. `scripts/ops/logical_upgrade.sh` help corrected to the
  verified v0.3.1 server + official PG18 `pg_dump` path (no logic change was
  needed).
- **Offline tests:** `bash scripts/ops/test_preflight_upgrade.sh` passes all
  21 cases (7 marker + 7 CRC + 2 optional-tool failure + 1 checksum-disabled
  + 2 legacy-current + 2 scan-v03); shellcheck clean.
- **Static/lane validation (host macOS arm64 worktree, final tree):**
  `bash -n` PASS; `shellcheck` PASS on `preflight_upgrade.sh`,
  `logical_upgrade.sh`, `test_preflight_upgrade.sh`, `verify-all.sh`;
  `scripts/ci/verify-all.sh --lane script-lint` PASS (bash -n 131 scripts,
  shellcheck 54 scripts, workflow YAML/actionlint, py_compile);
  `--lane script-dry-runs` PASS (now includes
  `scripts/ops/test_preflight_upgrade.sh offline tests OK`; shim self-test
  documented SKIP on macOS `/proc/self/fd`); `--lane doc-paths` PASS (4457
  citations, 0 missing); `--lane security-ratchet` PASS (no Rust/source
  baseline increase); `--lane gaps` exits 0 report-only; `git diff --check`
  PASS.
- **Remaining gaps/limits:** native PostgreSQL 18 interop and native-PG18
  upgrades are separate/not covered here; globals/roles (including
  `app_ro`)/tablespaces/owners/ACLs/database settings are not restored by
  `logical_upgrade.sh` (manual `pg_dumpall --globals-only` + metadata apply
  required); v0.3.1 old columnar has no UPDATE/DELETE/pgrc_flush and only
  non-null supported types; `--scan-v03-columnar` scans default `base/` only
  (large >1 GiB split parts still carry `V1_MAGIC` on segment 0); no in-place
  v0.3->v0.4 columnar migration exists (logical dump/restore only); no large
  columnar/multi-segment reloption/extension-version upgrade drill; production
  cutover/TLS/service handoff not exercised; no hosted CI run.
