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
