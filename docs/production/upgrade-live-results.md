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

## W174 native PostgreSQL 18 <-> pgrust live interoperability (2026-12-23)

Status: live validation record for bidirectional logical migration between a
native PostgreSQL 18 cluster and pgrust `v0.4-beta` on Linux arm64 (Docker
`postgres:18`, `--network none`, non-root `postgres` uid 999, disposable
clusters/sockets/dumps removed/archived after the drill). It proves logical
dump/restore interop with official PG18.7 tools on a representative fixture;
it is not a production certification, cross-version pgrust upgrade, or
in-place native PG18 data-dir handoff. Evidence is under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/`.

### Environment, artifacts, and tools

- Host: macOS arm64 (Darwin 26) driving Docker/OrbStack
  `postgres:18` (`5bf055c7e002`, Debian 13 trixie, official PostgreSQL
  `18.7-1.pgdg13+5`) with `--network none`; all commands ran inside the
  container as `postgres` (uid 999).
- Official PG18 tools: `/usr/lib/postgresql/18/bin`
  (`postgres`, `initdb`, `pg_ctl`, `pg_dump`, `pg_restore`, `psql`,
  `pg_dumpall`, `pg_config` all `18.7`); target extension dir
  `/usr/share/postgresql/18/extension` (`pgcrypto 1.4`, `hstore 1.8`,
  `uuid-ossp 1.1` available).
- pgrust source/target artifact: reused W168 Linux arm64 dist tarball
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/out/arm64-rerun/pgrust-0.4-beta-linux-aarch64.tar.gz`
  SHA-256 `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`,
  source commit `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (`0.4-beta`,
  `main_main/full`, includes W165); extracted to
  `/work/pgrust/pgrust-0.4-beta-linux-aarch64/bin` (`postgres --version` ->
  `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, `postgres -V` -> `postgres
  (PostgreSQL) 18.6`, `initdb --version` -> `initdb (pgrust) 18.6`, 228
  extension files / 48 `*.control`).
- No pgrust Rust code or `Cargo.lock` changed; script/docs only.

### Fixture clusters and representative data

**Native PG18 source** `/work/run/native-data` created with official
`initdb -n -D /work/run/native-data --no-locale --encoding=UTF8 -U postgres
-A trust --data-checksums --no-instructions`, started with `pg_ctl` on
`/work/run/native-sock:55432` (private Unix socket, `listen_addresses=''`):

- databases `appdb` (UTF8), `analytics` (UTF8), `postgres` (UTF8),
  `latin1db` (`TEMPLATE template0 ENCODING 'LATIN1' LC_COLLATE 'C'
  LC_CTYPE 'C'`, table `public.latin1_notes` with `café`/`naïve` stored in
  LATIN1 bytes `caf e9`/`na ef 76 65`), plus template0/template1;
- roles `app_owner LOGIN`, `app_ro LOGIN` with `ALTER ROLE app_ro SET
  statement_timeout = '30s'`, role comment on `app_owner`; database comment
  on `appdb` and `ALTER DATABASE appdb SET work_mem='8MB'`;
- `appdb`: schema `app`; enum `app.mood`; domain `app.positive_amount`;
  tables `accounts` (PK, unique email, check/domain, JSONB, text[], UTF-8
  `café 日本語 😀`, table/column comments), `orders` (identity PK, FK to
  accounts, check, 2 indexes incl unique), `legacy_orders` +
  `order_seq` (last_value 1002/is_called t), `journal` (enum, bytea, int[],
  jsonb, date), `settings` (PK + `hstore`), `blobs` (large object oid;
  `lo_from_bytea` + `lo_put`, 43 bytes `native patched-ject payload café
  日本語`); views `active_accounts` (2 rows), `order_totals` (3 rows);
  extensions `pgcrypto 1.4`, `hstore 1.8`, `uuid-ossp 1.1`; 9 app indexes,
  33 app constraints; `digest('hello-world','sha256')` =
  `afa27b44...e286d`, `uuid_generate_v5(uuid_ns_url(),...)` =
  `68b3e694-dd08-51de-a943-be8a0428e088`;
- `analytics`: `daily_stats` (3 rows, check/index/array), `daily_log`
  (2 rows, sequence default), `stats_seq` (50/t), view `high_days` (2 rows);
- `postgres`: `server_notes` (2 rows), view `server_notes_v` (2 rows).

**pgrust 0.4 source** `/work/run/pgrust-source` created with pgrust `initdb
-n -D ... --no-locale --encoding=UTF8 -U postgres -A trust --data-checksums
--no-instructions` (`PGRUST_PGSHAREDIR=<bin>/share`,
`RUST_MIN_STACK=33554432`, `ulimit -s 65520`, `io_method=sync`,
`max_stack_depth=60000`), started on `/work/run/pgrust-source-sock:55440`:

- databases `plaindb` (rich ordinary-only fixture: same schema/type/jsonb/
  array/sequence/view/FK/check/index/comment/role/extension/LO shape as
  native `appdb` with LO text `pgrust patched-ject payload café 日本語`),
  `analytics` (3/2/2 rows, `stats_seq` 50/t), `postgres` (`server_notes` 2
  rows + view), `appdb` (`CREATE ACCESS METHOD pgrcolumnar TYPE TABLE
  HANDLER heap_tableam_handler; CREATE TABLE public.events (id, kind, val)
  USING pgrcolumnar;` with index `events_kind_idx`, insert/update/delete
  leaving 3 rows `1:alpha:1.5, 2:beta:2.5, 4:delta:5.0` sum 9, view
  `event_totals`, ordinary `event_categories`/`event_notes` with FK);
- roles `app_owner`/`app_ro` with `statement_timeout=30s` and role comment;
  `plaindb` comment and `ALTER DATABASE plaindb SET work_mem='8MB'`.

### 1. Native PG18 source -> pgrust target

#### Preflight against native cluster

Online (source running):

```bash
/scripts/preflight_upgrade.sh \
  --data-dir /work/run/native-data \
  --pgrust-bin /work/pgrust/pgrust-0.4-beta-linux-aarch64/bin \
  --current-pgrust-bin /work/pgrust/pgrust-0.4-beta-linux-aarch64/bin \
  --pg-bin /usr/lib/postgresql/18/bin \
  --share-dir /work/pgrust/pgrust-0.4-beta-linux-aarch64/bin/share \
  --host /work/run/native-sock --port 55432 --user postgres --db postgres \
  --target-dir /work/run --scan-v03-columnar --json
```

Result: **exit 0**, valid JSON, `PASS 36 / WARN 7 / FAIL 0`, overall
`WARN`; human run identical. Native flavor handling observed: `online.flavor`
PASS `flavor=native-or-unknown`; `datadir.control*`/geometry/checksums CRC
PASS (`pg_control_version=1800 catalog_version_no=202506291
maxAlign=8 blcksz=8192 xlog_seg_size=16777216`); `datadir.pgrust_format`
WARN missing marker (accepted legacy native baseline, no write);
`online.server_version` WARN `18.7 (Debian 18.7-1.pgdg13+5)` vs policy
baseline 18.6; `online.encoding` WARN `latin1db=LATIN1`; `online.roles` WARN
2 non-builtin roles; `online.extensions` PASS 7 rows all matching target
control `default_version`; `online.columnar` PASS none across 4 connectable
databases; expected `binary.upgrade_pair`/`datadir.state`/`service.running`
WARNs.

Offline after graceful `pg_ctl stop -m fast` with two preflight runs
(`--offline --scan-v03-columnar --json` and human): **exit 0** each,
`PASS 30 / WARN 3 / FAIL 0` (`datadir.pgrust_format`, `datadir.state` PASS
state=1, `datadir.controldata_tool` PASS via packaged pgrust
`pg_controldata` on the native data dir, `datadir.columnar_v03` PASS no
`V1_MAGIC` among 1837 files, `online.checks` skipped WARN). A full
path/size/mode/mtime/SHA-256 manifest of `/work/run/native-data` was
byte-identical before and after both offline runs
(`ee15d235ea48188b644da3a8f7c911b6144f94f6346ad4de25cfb8340e30a228` both).

#### Logical upgrade dry-run and real run

```bash
TMPDIR=/work/run /scripts/logical_upgrade.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --new-pgrust-bin /work/pgrust/pgrust-0.4-beta-linux-aarch64/bin \
  --share-dir /work/pgrust/pgrust-0.4-beta-linux-aarch64/bin/share \
  --host /work/run/native-sock --port 55432 --user postgres \
  --db appdb --db analytics --db postgres \
  --source-datadir /work/run/native-data \
  --new-datadir /work/run/pgrust-target-native-1 \
  --dump-dir /work/run/dumps-native-to-pgrust --new-port 55434 --dry-run
```

Result: **exit 0**, `dry-run: validation OK`, source `18.7
(server_version_num=180007)`, databases `(3): appdb analytics postgres`;
no target/dump directories created. The same dry-run with
`--all-databases` listed `(4): analytics appdb latin1db postgres` (before
the non-UTF8 guard; see below).

Real run (same arguments without `--dry-run`, with `--keep`): **exit 0**,
`LOGICAL_UPGRADE_OK new_datadir=/work/run/pgrust-target-native-1
new_port=55434 dump_dir=/work/run/dumps-native-to-pgrust databases=3
tables=9 checksums=9 checksum_skipped=0 extensions_upgraded=0 verify_sql=0`.

- Dumps (custom format, SHA-256 self-verified): `appdb`
  15,865 B `2ba289f5...029810`, `analytics` 4,344 B
  `69c09106...3900c0f`, `postgres` 2,235 B `c2badf6b...7a284`;
  `.sha256`/`.meta` written, `pg_restore --list` readable.
- pgrust target initialized UTF8/checksums (`SHOW data_checksums=on`,
  `data_directory` matches), server ready
  `18.6 (PostgreSQL 18.6 (pgrust 0.4-beta, build f1f6ea6) on
  aarch64-unknown-linux-gnu, 64-bit)`; `pg_restore --exit-on-error
  --no-owner --no-privileges --no-tablespaces` exit 0 for all three
  databases (source `postgres` reused the fresh cluster's `postgres`).
- Verification: `appdb` tables=6 checksums=6 columnar=0; `analytics`
  tables=2 checksums=2; `postgres` tables=1 checksums=1; extension names/
  versions match (`hstore 1.8`, `pgcrypto 1.4`, `plpgsql 1.0`,
  `uuid-ossp 1.1` in appdb); no false ERROR/FATAL log warning (post-edit
  rerun into `/work/run/pgrust-target-native-2`, dump dir
  `/work/run/dumps-native-to-pgrust-2`, port 55437 also exit 0 with
  identical 3/9/9 counts and clean server log).
- Independent post-restore inspection (started the target data dir on a
  private socket, then stopped; log clean): databases
  `analytics|UTF8 appdb|UTF8 postgres|UTF8`; `appdb` counts accounts=3,
  orders=4, legacy_orders=2, journal=2, settings=2, blobs=1,
  active_accounts=2, order_totals=3; `order_seq=1002/true`; UTF-8 note
  `café 日本語 😀`; JSONB `{"tier": "gold", "langs": ["en", "ja"]}`;
  tags `vip,beta`; enum/array `mood=happy nums={1,2,3}`; hstore
  `"name"=>"café"`; LO 43 bytes identical (`native patched-ject payload
  café 日本語`); table/column comments preserved; `pgrust_am_count=0`;
  app indexes=9, constraints=33; sequences in analytics `stats_seq=50/true`,
  view `high_days=2`; `postgres` server_notes=2/server_notes_v=2.
  Extensions/digest/uuid values match source; enum/domain types present
  (`mood|e`, `positive_amount|d`). **Not migrated (documented limits):**
  non-builtin roles `roles_present=0`, database comment `<null>`,
  database-level `work_mem=4096` (source 8MB), user tablespaces/slots/ACLs
  (none in fixture except LIMIT).

#### Non-UTF8 native source handling (new early refusal)

Live negative with `latin1db` (`--db latin1db --new-datadir
/work/run/pgrust-target-latin1 --dump-dir /work/run/dumps-latin1 --new-port
55436`): before the guard, `pg_dump` emitted source-encoding LATIN1 COPY
bytes (`caf e9`), pgrust restored transcoded UTF-8 content (`caf c3 a9`),
but automatic table checksum verification failed (`source=d24eec...,
target=e9454c...`) after creating the dump/target (exit 1, no silent
success). Fix in `scripts/ops/logical_upgrade.sh`: query each source
database encoding during validation (before dry-run exit/dump/initdb) and
refuse non-UTF8/unknown encodings with a clear remediation message; no
dump or target is created. Re-verified live after the fix:

- `--db latin1db --dry-run`: **exit 1**
  `logical_upgrade.sh: error: refusing non-UTF8 source database(s):
  latin1db=LATIN1; ...Convert each source database to UTF8 first ... no dump
  or target was created by this run`; no directories created.
- `--all-databases` real run: **exit 1**, same refusal naming
  `latin1db=LATIN1`; no dumps/target created.
- Offline coverage added to `scripts/ops/test_native_pg_migrate.sh`
  (`logical-non-utf8-refused`), wired into `verify-all.sh
  --lane script-dry-runs`.

### 2. pgrust 0.4 source -> native PostgreSQL 18 target

New tool `scripts/ops/native_pg_migrate.sh` (official PG18
`pg_dump`/`pg_restore`/`psql`/`initdb`/`postgres`, optional `--globals` via
`pg_dumpall`, private socket/new port, empty/new `--new-datadir`,
SHA-256 dumps, manual cutover only). Offline tests:
`scripts/ops/test_native_pg_migrate.sh` (26 cases).

```bash
# ordinary-only + globals + columnar refusal/conversion examples
TMPDIR=/work/run /scripts/native_pg_migrate.sh \
  --new-pg-bin /usr/lib/postgresql/18/bin \
  --host /work/run/pgrust-source-sock --port 55440 --user postgres \
  --db plaindb --db analytics --db postgres \
  --source-datadir /work/run/pgrust-source \
  --new-datadir /work/run/native-target-plain-1 \
  --dump-dir /work/run/dumps-pgrust-to-native-plain \
  --new-port 55450 --globals --keep
```

- Dry-run (`--dry-run`, no `--globals`): **exit 0**, validation OK, target
  official `postgres`/`initdb` `18.7`, source `18.6 (180006)
  flavor=pgrust`, databases `(3)`, `columnar=none`,
  `extensions=verified available in /usr/share/postgresql/18/extension`,
  `globals=disabled` warning, no target/dump dirs created.
- Invalid targets/safety (all exit 1 before target/dump writes): pgrust
  binaries as `--new-pg-bin` -> `required 'postgres' must be official
  PostgreSQL 18, not pgrust: pgrust 0.4-beta (PostgreSQL 18.6
  compatible)`; non-empty `--new-datadir` refused and sentinel file
  SHA-256 unchanged, dump dir absent; columnar default refusal with
  pre-existing empty target dir leaves it empty and dump dir absent;
  unsupported extension (`--extension-dir` with only `plpgsql.control`)
  refused listing `plaindb:hstore=1.8 plaindb:pgcrypto=1.4
  plaindb:uuid-ossp=1.1`, no dirs created.
- Ordinary-only real run + `--globals` (command above): **exit 0**,
  `NATIVE_PG_MIGRATE_OK ... databases=3 tables=9 checksums=9
  checksum_skipped=0 views=4 sequences=4 indexes=14 constraints=16
  large_objects=1 extensions_upgraded=0 columnar_converted=0 globals=1`.
  Dumps: `plaindb` 15,865 B `e2e9876d...6f9b54`, `analytics` 4,106 B
  `8ec04d45...a9d1d`, `postgres` 2,217 B
  `68325310...881bae`; globals SQL
  `36815758...c463` (mode 0600, content never logged). Target native
  PG18.7 `data_checksums=on`, `version=180007`; `pg_restore` exit 0 for
  all three databases; globals filtered only bootstrap superuser
  `CREATE/ALTER ROLE postgres` and restored roles/settings. Verification
  passed: table lists/access methods, row counts + MD5 checksums, views
  names + row counts, sequence lists + `last_value/is_called`, index and
  constraint lists, extensions, large-object content hashes, and role
  list/attributes/settings match source.
- Independent native target inspection (started data dir, then stopped):
  UTF8; extensions `hstore|1.8,pgcrypto|1.4,plpgsql|1.0,uuid-ossp|1.1`;
  `plaindb` accounts=3 orders=4 legacy_orders=2 journal=2 settings=2
  blobs=1 active_accounts=2 order_totals=3; `order_seq=1002/true`;
  `café 日本語 😀`; JSONB/array/enum/hstore values match; LO text
  `pgrust patched-ject payload café 日本語` (43 B); table/column comments
  preserved; accounts AM `heap`; indexes=9 constraints=33; roles
  `app_owner`, `app_ro` (with `statement_timeout=30s`) restored
  (`roles_present=2`); `analytics` daily_stats=3 daily_log=2 high_days=2
  stats_seq=50/true; `postgres` server_notes=2/server_notes_v=2.
  Documented limits observed: `plaindb` database comment `<null>` and
  `work_mem=4096` (source 8MB) not migrated; tablespaces/slots/ACLs not
  migrated.

#### Columnar handling: default fail-closed + explicit conversion

- Default refusal (`--db appdb`, no conversion flag, real and dry-run):
  **exit 1**, no dump/target created, message lists
  `appdb:public.events` and remediation `--convert-columnar-to-heap` or
  manual SQL/COPY/CREATE TABLE AS export; "pgrcolumnar data is never
  silently dropped."
- Conversion dry-run (`--convert-columnar-to-heap --dry-run`): **exit 0**,
  `columnar=convert-to-heap (1 table(s): appdb:public.events; explicit
  conversion removes pgrcolumnar access method)`. Columnar tables with
  reloptions (`sorted_by=kind`) or partitioned (`relkind=p`) are refused
  (offline tests).
- Conversion real run:

```bash
TMPDIR=/work/run /scripts/native_pg_migrate.sh \
  --new-pg-bin /usr/lib/postgresql/18/bin \
  --host /work/run/pgrust-source-sock --port 55440 --user postgres \
  --db appdb --source-datadir /work/run/pgrust-source \
  --new-datadir /work/run/native-target-columnar-converted \
  --dump-dir /work/run/dumps-pgrust-to-native-columnar \
  --new-port 55451 --globals --convert-columnar-to-heap --keep
```

  **exit 0**, `NATIVE_PG_MIGRATE_OK ... databases=1 tables=3 checksums=3
  views=1 sequences=0 indexes=3 constraints=3 large_objects=0
  extensions_upgraded=0 columnar_converted=1 globals=1`; `pg_restore
  --no-owner --no-privileges --no-tablespaces -f -` plain SQL transformed
  to remove `CREATE ACCESS METHOD pgrcolumnar` and restore
  `default_table_access_method=heap`; converted SQL SHA-256
  `5a2ef2f3...4cf4ac`; psql restore exit 0; table AM comparison verified
  every source table is `heap` on target and `pg_am` has no
  `pgrcolumnar`. Independent native target inspection: `events_rows=3
  sum=9`, `events_values=1:alpha:1.5,2:beta:2.5,4:delta:5`,
  `events_am=heap`, `events_kind_idx=1`,
  `event_totals=alpha:1.5,beta:2.5,delta:5`, `event_categories=2`,
  `event_notes=2`, `fk_count=1`, `pgrust_am_count=0`, roles restored incl
  `statement_timeout=30s`.

Note: native PG18 technically re-creates `pgrcolumnar` as a user access
method wrapping `heap_tableam_handler` if restored directly; the tool does
not rely on that and defaults to fail-closed. `--convert-columnar-to-heap`
produces ordinary heap tables and verifies the AM is `heap` on the native
target. Still unrequested/unsupported: columnar `sorted_by`/reloptions
conversion (refused), partitioned columnar conversion (refused), manual
export path for those, and large-scale/columnar-differential validation.

### 3. Static tests and validation (2026-12-23)

| Check | Result |
|---|---|
| `bash scripts/ops/test_native_pg_migrate.sh` | **26 passed, 0 failed** (bash 3.2.57 on macOS host; help/guards/dry-run/columnar refusal+conversion/extension/globals/non-UTF8 logical guard) |
| `bash scripts/ops/test_preflight_upgrade.sh` | **PASS** (7 marker + 7 CRC + 2 optional-tool failure + 1 checksum-disabled; preflight unchanged) |
| `bash -n` / `shellcheck` changed scripts | **PASS** (`native_pg_migrate.sh`, `test_native_pg_migrate.sh`, `logical_upgrade.sh`, `verify-all.sh`) |
| `scripts/ci/verify-all.sh --lane script-dry-runs` | **PASS** (includes new `test_native_pg_migrate.sh` block) |
| `scripts/ci/verify-all.sh --lane doc-paths` | **PASS** |
| `git diff --check` | **PASS** |

### 4. Proven vs remaining gaps (W174)

Proven live (local Linux arm64 Docker, one disposable fixture):
native PG18.7 UTF8 source (multiple DBs, types/enum/domain/JSONB/arrays/
bytea, sequences, views, FKs/checks/indexes, pgcrypto/hstore/uuid-ossp,
large object, comments, roles, LATIN1 negative) -> pgrust 0.4 via
preflight online/offline (read-only manifest unchanged), `logical_upgrade.sh
--dry-run`/real all UTF8 DBs; pgrust 0.4 source (ordinary + pgrcolumnar) ->
native PG18.7 target via `native_pg_migrate.sh` dry-run/real with globals,
columnar default refusal, explicit `--convert-columnar-to-heap` conversion
and heap AM/data verification, unsupported-extension/guard refusals, and
independent target queries. Logical upgrade non-UTF8 early refusal fixed
and tested; no pgrust Rust bug fixed (script/docs only). Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/`.

Still NEEDS-VERIFICATION / not claimed:
- production cutover/rollback drill, service config (`pg_hba.conf`/
  `postgresql.conf`), TLS/SCRAM, long-running/large-data dump+restore timing
  and space, x86_64/release artifact, hosted CI wiring;
- database-level owners/ACLs/comments/settings, tablespaces, replication
  slots/subscriptions, cross-database snapshot consistency remain manual
  (observed not migrated both directions); pgrust->native globals require
  `--globals` (implemented/tested live) and role password hashes remain in
  mode-0600 dump files; pgrust->native does not migrate `--globals`
  automatically without the flag (warning printed);
- columnar conversion with reloptions/partitioning/other pgrust-only
  objects (refused), large-scale/compaction/sorted_by columnar conversion,
  view dependency edge cases, and native->pgrust non-UTF8 conversion
  (refused by design; manual UTF8 conversion path untested here);
- v0.3 -> v0.4 pgrust upgrade and cross-version pgrust marker/catalog
  bumps remain separate open work.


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

## W177 migration metadata/tablespace/replication closure (2026-12-23)

Status: **live Linux aarch64 validation** in a disposable Docker
`postgres:18 --network none` container as non-root `postgres` (uid 999,
official PG18.7 tools `/usr/lib/postgresql/18/bin`) using the reused W168
pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`).
Closed the W174 metadata/replication fidelity gaps with explicit,
backward-compatible flags and fail-closed guards; no pgrust Rust code or
`Cargo.lock` changed (script/docs only). Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w177-migration-metadata/`
(`README.md`, `env.log`, `fixtures/`, `dumps/`, `logs/`, `evidence/`).

### Options and semantics (both scripts)

- `--globals` (existing on `native_pg_migrate.sh`, added to
  `logical_upgrade.sh`): official PG18 `pg_dumpall --globals-only` from source
  into `--dump-dir/globals_<UTC>.sql` + `.sha256` + `.meta` (all mode `0600`,
  contents/password hashes never printed or logged; partial files cleaned on
  failure). Restore runs before any database restore and skips only the
  target bootstrap superuser's `CREATE ROLE <su>`/`ALTER ROLE <su> WITH ...`
  statements, then verifies role names/login/superuser attributes and role
  settings (`rolconfig`, e.g. `statement_timeout`). Without `--globals` both
  scripts print an explicit warning that roles/globals were not migrated.
- `--metadata` (new, both scripts; requires `--globals`, exit 2 otherwise):
  runs `pg_restore` without `--no-owner --no-privileges` (still
  `--no-tablespaces`; converted columnar plain SQL also keeps owners/grants),
  then applies and verifies per-database owner, ACL (full `datacl` via
  `REVOKE`/`GRANT` including PUBLIC reset), comment and database-level
  settings (`pg_db_role_setting`, `setrole = 0`). Also verifies schema/
  table/view/sequence/function owners, effective privileges
  (`acldefault`/`aclexplode`), table/schema/column comments, and publications
  (`pg_publication` owner + tables). Without `--metadata` default restore
  keeps `--no-owner --no-privileges --no-tablespaces` and prints an explicit
  warning listing what was not migrated.
- Fail-closed source guards (before dump/target creation, including dry-run;
  no dirs created): non-default source tablespaces (`pg_tablespace.oid >=
  16384`), replication slots (`pg_replication_slots`), and subscriptions
  (`pg_subscription`). Clear remediation/manual recreate guidance; never
  silently dropped. Publications are included by `pg_dump` and verified with
  `--metadata`.
- Bugs found and fixed during live validation (script-only): PostgreSQL 18
  stores database settings in `pg_db_role_setting` (not `pg_database.datconfig`);
  relation metadata SQL needed `relkind::text` and `acldefault(...::"char")`
  casts; database ACL apply needed an unconditional `REVOKE ALL ... FROM
  PUBLIC` when source `datacl` is non-null.

### Live results

Commands (native source fixture; pgrust source analogous on port 55442):

```bash
bash /work/scripts/ops/logical_upgrade.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --new-pgrust-bin /work/art/pgrust-0.4-beta-linux-aarch64/bin \
  --share-dir /work/art/pgrust-0.4-beta-linux-aarch64/bin/share \
  --host /work/art/run/native-source-sock --port 55440 --user postgres \
  --db metadb --db analytics --db postgres \
  --source-datadir /work/art/run/native-source \
  --new-datadir /work/art/run/pgrust-target-5 \
  --dump-dir /work/art/dumps/native-to-pgrust \
  --new-port 55434 --globals --metadata --keep

bash /work/scripts/ops/native_pg_migrate.sh \
  --new-pg-bin /usr/lib/postgresql/18/bin \
  --host /work/art/run/pgrust-source-sock --port 55442 --user postgres \
  --db metadb \
  --source-datadir /work/art/run/pgrust-source \
  --new-datadir /work/art/run/native-target-1 \
  --dump-dir /work/art/dumps/pgrust-to-native-metadata \
  --new-port 55450 --globals --metadata --keep
```

1. **Native PG18.7 source -> pgrust 0.4 (`logical_upgrade.sh --globals
   --metadata`):** exit 0,
   `LOGICAL_UPGRADE_OK ... databases=3 tables=7 checksums=7 checksum_skipped=0
   extensions_upgraded=0 verify_sql=0 globals=1 metadata=1`. Source fixture:
   roles `app_owner`/`app_ro` with passwords (hashes in globals SQL only) and
   `statement_timeout=45s/30s`; `metadb` owned by `app_owner`, comment,
   `work_mem=8MB` + `idle_in_transaction_session_timeout=120s`, PUBLIC revoked,
   `app_ro` grants (`CONNECT, TEMPORARY ... WITH GRANT OPTION`); schema `app`
   owned by `app_owner` with `USAGE` to `app_ro`; tables/views/sequence/
   function owned by `app_owner` with SELECT/INSERT/EXECUTE grants and
   comments on table/column/function; types/domain/JSONB/arrays/hstore/bytea/
   LO 43 B; extensions `hstore/pgcrypto/uuid-ossp`; publication `metadb_pub`;
   `analytics` owner/comment/settings/grants; `postgres` reused. Script
   verified metadata equality across all 3 DBs and roles. Independent target
   inspection (`logs/pgrust-target-native-to-pgrust-inspect.txt`) confirmed:
   `metadb|app_owner|app_owner=CTc/app_owner,app_ro=T*c*/app_owner|native
   metadata database comment|idle_in_transaction_session_timeout=120s;
   work_mem=8MB`; `analytics|app_owner|=Tc/app_owner,app_owner=CTc/app_owner,
   app_ro=c/app_owner|...`; roles `app_owner`/`app_ro` restored with settings
   and password_set=true; schema/table/view/sequence/function owners+ACLs+
   comments match; `pub=metadb_pub|postgres|app.accounts,app.orders`;
   accounts=3, orders=4, `order_seq=1002/true`, view=2, UTF-8/HStore/JSONB
   values, LO len 43/md5 `dd4df424...7e2b`, extensions hstore 1.8/pgcrypto
   1.4/plpgsql/uuid-ossp 1.1.
2. **pgrust 0.4 source -> native PG18.7 (`native_pg_migrate.sh --globals
   --metadata`):** exit 0, `NATIVE_PG_MIGRATE_OK ... databases=1 tables=4
   checksums=4 checksum_skipped=0 views=1 sequences=2 indexes=6 constraints=9
   large_objects=1 extensions_upgraded=0 columnar_converted=0 globals=1
   metadata=1`. Independent target inspection
   (`logs/native-target-pgrust-to-native-inspect.txt`) confirmed `metadb`
   owner `app_owner`, ACL `app_owner=CTc/app_owner,app_ro=T*c*/app_owner`,
   comment `pgrust metadata database comment`, settings
   `idle_in_transaction_session_timeout=120s;work_mem=8MB`; roles/role
   settings restored (`statement_timeout=45s/30s`, passwords present without
   printing hashes); schema/table/view/sequence owners+ACLs+comments match;
   publication `metadb_pub` with tables; accounts=3/orders=4/view=2/
   `order_seq=1002/true`, UTF-8/JSONB/hstore/arrays, LO 43 B md5
   `95786a16...6a63`, extensions hstore/pgcrypto/plpgsql/uuid-ossp.
3. **Columnar policy with metadata enabled:** default `native_pg_migrate.sh
   --db appdb --globals --metadata` exit 1 before dump/target creation
   (`appdb:public.events`, remediation; no target/dump dirs); explicit
   `--convert-columnar-to-heap --globals --metadata` exit 0
   (`NATIVE_PG_MIGRATE_OK ... tables=3 checksums=3 views=1 indexes=3
   constraints=3 columnar_converted=1 globals=1 metadata=1`). Independent
   native target confirmed `appdb` comment/owner/settings (`work_mem=6MB`),
   `events`/`event_categories`/`event_notes` owner `app_owner` + grants to
   `app_ro` + table comment, all heap, `pg_am` has no `pgrcolumnar`, events
   3 rows/sum values `1:alpha:1.5,2:beta:2.5,4:delta:5`, view
   `alpha:1.5,beta:2.5,delta:5`, roles/settings restored.
4. **Negatives/guards (all exit 1 with no dump/target dirs unless noted):**
   - non-default tablespace: native source `CREATE TABLESPACE w177_ts` ->
     `logical_upgrade.sh` refused listing `w177_ts`; pgrust source
     `CREATE TABLESPACE w177_pg_ts` -> `native_pg_migrate.sh` refused listing
     `w177_pg_ts`; both dropped after test.
   - replication slot: native source physical slot `w177_slot` ->
     `logical_upgrade.sh` refused `w177_slot|physical|`; pgrust source
     physical slot `w177_pg_slot` -> `native_pg_migrate.sh` refused same; both
     dropped after test.
   - subscription: native source `analytics` subscription `w177_sub` ->
     `logical_upgrade.sh` refused `source database 'analytics' has
     subscription(s): w177_sub`; dropped after test.
   - non-UTF8 `latin1db` -> `logical_upgrade.sh --globals --metadata` refused
     before dump/target creation; `--metadata` without `--globals` exit 2 on
     both scripts; default `logical_upgrade.sh` run without flags exit 0 with
     explicit `globals/roles are NOT migrated` and `database-level owners/
     ACLs/comments/settings ... not migrated` warnings
     (`LOGICAL_UPGRADE_OK ... globals=0 metadata=0`).
   - non-empty `--new-datadir` sentinel SHA-256 unchanged and no dump dir;
     `--new-datadir` inside source datadir refused with no dirs created;
     post-restore `--verify-sql 'SELECT false'` failed exit 1 while source
     logical snapshot diff was empty and the partial new target datadir/dumps
     remained for inspection.
5. **Secret handling:** all `globals_*.sql` files are mode `0600`; metadata
   and `.sha256` contain no password hashes; scan of all script logs/meta/
   evidence for `SCRAM-SHA-256$` and fixture plaintext passwords found no
   leaks (`NO_LEAK`/`LOGS_META_NO_SECRET_LEAK`). Globals SQL files are kept as
   sensitive dump-dir artifacts (documented; purge/encrypt as needed).

### Validation and remaining gaps

- Offline: `bash scripts/ops/test_native_pg_migrate.sh` **38 passed, 0
  failed** (extended with `--metadata` requires `--globals`, tablespace/slot/
  subscription refusals on both scripts, metadata dry-run info, logical
  `--globals` missing `pg_dumpall` refusal, metadata=disabled default
  warning; bash 3.2.57 host); `bash -n` and `shellcheck` clean on
  `logical_upgrade.sh`, `native_pg_migrate.sh`,
  `test_native_pg_migrate.sh`; existing `script-dry-runs` wiring unchanged.
- Docs: `docs/production/upgrade-live-results.md` (this section),
  `docs/runbooks/upgrade.md`, `docs/architecture/format-and-upgrade-policy.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- Remaining: user tablespaces and replication slots/subscriptions are refused
  rather than auto-migrated (manual recreate/rehearsal still required);
  cross-database snapshot consistency; production cutover/rollback/TLS/SCRAM
  handoff, role password-login validation/policy rotation, large-scale/timing,
  x86_64/release/hosted CI; pgrust source `pg_dumpall` globals password hash
  storage format is engine-specific (role restore/settings verified, login
  password behavior not tested); columnar reloptions/partitioned conversion
  and v0.3 `--globals --metadata` real rerun remain open.

## W191 migration tablespace mapping and replication plans (2026-12-24)

Status: **live Linux aarch64 validation** in a disposable Docker
`postgres:18 --network none` container as non-root `postgres` (uid 999,
official PG18.7 tools `/usr/lib/postgresql/18/bin`) using the reused W168
pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`).
Script/docs-only work; no pgrust Rust code or `Cargo.lock` changed. Evidence
root: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w191-migration-tablespaces/`
(`env.log`, `README.md`, `fixtures/`, `dumps/`, `logs/`, `scripts/ops/`).

### New options and fail-closed semantics (both scripts)

- `--tablespace-map OLD=NEW` (repeatable) and `--tablespace-dir NEW=ABS_DIR`
  (repeatable) explicitly migrate non-default source tablespaces
  (`pg_tablespace.oid >= 16384`). Every source non-default tablespace must be
  mapped once with a unique target name; duplicate/unknown/conflicting maps,
  a target without `--tablespace-dir`, an unreferenced target dir, relative
  paths, symlink components, non-empty dirs, dirs not owned by the service
  user, owner-rwx violations, group/other-writable dirs, and overlaps with
  source/old/new data directories are refused before dump/target writes. With
  no map, source non-default tablespaces still fail closed with the same
  remediation guidance. Target dirs are created mode `0700` when missing only
  after validation and target startup; existing dirs must be empty.
- With tablespaces mapped, target tablespaces are created on the fresh target
  with the source owner (`CREATE TABLESPACE ... OWNER ... LOCATION ...`);
  tablespace owners require `--globals` unless they equal the target bootstrap
  superuser. `pg_dumpall --roles-only` is used instead of `--globals-only` so
  source tablespace paths are never replayed; role `default_tablespace`
  settings are remapped. Source DDL is rendered to plain SQL and rewritten to
  target tablespace names (`TABLESPACE ...` and `SET default_tablespace =
  ...`, quoted or unquoted), with a pre-restore leftover check; restore uses
  `psql -v ON_ERROR_STOP=1` without `--no-tablespaces`. Database default
  tablespace (`CREATE DATABASE ... TABLESPACE` / reused `postgres`), tables,
  indexes, partitions and database-level ownership are preserved.
- Verification now compares source vs mapped-target database default
  tablespaces, every user relation/index/partition placement by tablespace
  name, and target user tablespace list/owner; no object may silently stay in
  the default tablespace.
- `--slot-mode refuse|manifest` and `--subscription-mode refuse|manifest`
  (default `refuse`), with `--replication-plan FILE` required for any manifest
  mode. Default refusal text and fail-closed no-write behavior are preserved
  and now name the manifest remediation. Manifest mode records full
  non-secret slot metadata (`slot_name`, `slot_type`, `database`, `plugin`,
  `temporary`, `active`, `restart_lsn`, `confirmed_flush_lsn`) and
  subscription metadata (`database`, `subname`, `owner`, `enabled`, `active`,
  `slotname`, `publications`, `binary`, `stream`) into a new, non-symlink,
  mode-`0600` plan file written atomically (never overwritten; `--dry-run`
  does not create it; parent must exist or be `--dump-dir`). Conninfo is
  replaced server-side with `REDACTED` and never selected/logged.
- Slots/subscriptions are **never auto-copied**: per-database `pg_dump` now
  passes `--no-subscriptions` (PG18 `pg_dump` otherwise emits
  `CREATE SUBSCRIPTION ... CONNECTION '...password...'`), and restore target
  slots/subscriptions are verified to be 0; warnings and the OK summary
  clearly report source counts, plan path and manual recreate required.
  Explicit `manifest` mode allows recording active slots/subscriptions
  (`active=true` in the plan; operator must stop the subscriber and resync).
- Script-only defects found/fixed during live validation: PG18 `pg_dump`
  emits unquoted `SET default_tablespace = <name>;` (rewrite handles both
  quoted and unquoted); PG18 `pg_dump` includes subscriptions by default (added
  `--no-subscriptions` to prevent secret conninfo in dumps/targets); PG18
  `pg_subscription` is a shared catalog, so per-database subscription
  detection/verification filters by `subdbid = current database oid`
  (otherwise unrelated databases were falsely refused and multi-DB manifests
  duplicated rows); placement verification SQL corrected to join
  `pg_database.dattablespace` -> `pg_tablespace.spcname`.

### Live results

Commands (final scripts; native source port 55440, pgrust source 55442):

```bash
bash /work/art/scripts/ops/logical_upgrade.sh \
  --pg-bin /usr/lib/postgresql/18/bin \
  --new-pgrust-bin /work/art/pgrust-0.4-beta-linux-aarch64/bin \
  --share-dir /work/art/pgrust-0.4-beta-linux-aarch64/bin/share \
  --host /work/art/run/native-source-sock --port 55440 --user postgres \
  --db appdb --source-datadir /work/art/run/native-source \
  --new-datadir /work/art/run/pgrust-target-final \
  --dump-dir /work/art/dumps/native-to-pgrust-final --new-port 55438 \
  --globals --metadata \
  --tablespace-map w191_ts=w191_pg_final \
  --tablespace-dir w191_pg_final=/work/art/run/ts-pgrust-final \
  --tablespace-map w191_ts2=w191_pg_final2 \
  --tablespace-dir w191_pg_final2=/work/art/run/ts-pgrust-final-2 \
  --slot-mode manifest --subscription-mode manifest \
  --replication-plan /work/art/dumps/native-to-pgrust-final/replication-plan.txt

bash /work/art/scripts/ops/native_pg_migrate.sh \
  --new-pg-bin /usr/lib/postgresql/18/bin \
  --host /work/art/run/pgrust-source-sock --port 55442 --user postgres \
  --db appdb --source-datadir /work/art/run/pgrust-source \
  --new-datadir /work/art/run/native-target-1 \
  --dump-dir /work/art/dumps/pgrust-to-native-w191 --new-port 55450 \
  --globals --metadata \
  --tablespace-map w191_pg_src_ts=w191_native_ts \
  --tablespace-dir w191_native_ts=/work/art/run/ts-native-w191 \
  --slot-mode manifest \
  --replication-plan /work/art/dumps/pgrust-to-native-w191/replication-plan.txt
```

1. **Native PG18.7 -> pgrust 0.4 with mapped tablespaces, slots/subscription
   plan (`logical-w191-final-success.log`):** exit 0,
   `LOGICAL_UPGRADE_OK ... tables=4 checksums=4 ... globals=1 metadata=1
   tablespaces_mapped=2 replication_plan=... replication_source_slots=1
   replication_source_subscriptions=1`. Source fixture: roles `app_owner`
   (with `statement_timeout` and role `default_tablespace = w191_ts`) and
   `app_ro` with test-only passwords; two user tablespaces owned by
   `app_owner` (`w191_ts` used as `appdb` default + `w191_ts2` for partitioned
   tables/table/index); `pg_default`/explicit placements across `plain_t`,
   `part_t`/`part_t_p1`, `default_t`, `second_plain` and indexes; publication
   `w191_pub`, `hstore`, inactive logical slot `w191_slot` (`test_decoding`),
   and disabled subscription `w191_sub` with a test-only password in its
   conninfo. Independent target inspection
   (`logs/logical-target-final-inspect.txt`) confirmed target tablespaces
   `w191_pg_final|app_owner` and `w191_pg_final2|app_owner`; `appdb` owner,
   comment, DB default `w191_pg_final`; every table/index/partition in the
   mapped target tablespace (none fell back to default); rows `3/2/2/2`,
   UTF-8 text; role settings including remapped
   `default_tablespace=w191_pg_final`; slots=0, subscriptions=0; `hstore`
   extension and publication owner preserved. The plan file is mode `0600`
   and records `slot=name=w191_slot;type=logical;database=appdb;
   plugin=test_decoding;...;restart_lsn=0/1C18660;
   confirmed_flush_lsn=0/1C18698;migrated=false;manual_recreate=required`
   and `subscription=database=appdb;name=w191_sub;owner=app_owner;
   enabled=false;active=false;slotname=w191_sub_slot;
   publications=w191_pub;...;conninfo=REDACTED;...`.
2. **pgrust 0.4 -> native PG18.7 with mapped tablespace and physical slot
   plan (`native-w191-success.log`):** exit 0,
   `NATIVE_PG_MIGRATE_OK ... tables=3 checksums=3 ... globals=1 metadata=1
   tablespaces_mapped=1 replication_plan=... replication_source_slots=1
   replication_source_subscriptions=0`. Source fixture: pgrust user
   tablespace `w191_pg_src_ts` owned by `app_owner` (DB default and table/
   index placements), role `app_owner` with
   `default_tablespace = w191_pg_src_ts`, physical slot `w191_pg_slot`.
   Independent native target inspection
   (`logs/native-target-pgrust-to-native-inspect.txt`) confirmed tablespace
   `w191_native_ts|app_owner|/work/art/run/ts-native-w191`, DB default mapped,
   all three tables/indexes in the mapped tablespace, rows `3/2/2`, UTF-8,
   role setting remapped to `w191_native_ts`, slots=0, subscriptions=0; plan
   mode `0600` records `type=physical`, empty plugin/database/LSN fields,
   `migrated=false;manual_recreate=required`.
3. **Active slot behavior:** with an active `test_decoding` slot held by
   `pg_recvlogical`, explicit manifest mode exit 0 and wrote
   `active=true` in `dumps/active-plan/replication-plan.txt` alongside the
   inactive slot/subscription; target verified slots=0/subscriptions=0 and
   warnings repeated manual recreate/resync (`logical-w191-active-slot-success.log`).
   The receiver was stopped and the slot dropped; default `refuse` still fails
   closed on slots and subscriptions before dump/target/plan writes.
4. **Role password login/rotation drill (`logs/auth-drill-summary.txt`):**
   restored native-source SCRAM hashes in the pgrust target allowed the
   original source password to log in over a local TCP `scram-sha-256`
   `pg_hba.conf` rule (`app_owner`); a wrong password was rejected;
   `ALTER ROLE ... PASSWORD` on the target succeeded; the old password was
   then rejected and the rotated password logged in successfully. Password
   values were test-only and never logged/printed by the scripts.
5. **Extension version update drill (`logical-ext-upgrade.log`):** native
   PG18 source database `extdb` with `pgcrypto` installed at older version
   `1.3` and a table/2 rows was migrated by `logical_upgrade.sh --globals`
   into fresh pgrust target with two mapped tablespaces and slot manifest;
   exit 0 reported `extension 'pgcrypto' version changed 1.3 -> 1.4
   (target default_version)` and `extensions_upgraded=1`; unrelated appdb
   subscription was not falsely attributed to `extdb` after the shared-catalog
   fix, and the plan was created inside the previously missing `--dump-dir`.
6. **Negatives (all fail closed; no target/dump dirs created unless noted):**
   - unmapped source tablespace refused both directions
     (`logical-unmapped-refused.log`, `native-tablespace-unmapped-refused.log`);
   - duplicate/conflicting mapping exit 2 (`logical-duplicate-map-refused.log`);
     missing `--tablespace-dir` exit 2 (`logical-missing-dir-refused.log`);
   - non-empty target tablespace dir refused with sentinel unchanged
     (`logical-nonempty-dir-refused.log`); unsafe mode `777` dir refused
     (`logical-unsafe-dir-refused.log`);
   - default slot refusal includes remediation (`logical-slot-default-refused.log`,
     `native-slot-default-refused.log`); default subscription refusal
     (`logical-subscription-default-refused.log`); slot manifest with
     subscription mode left `refuse` still refuses subscription before plan
     write (`slot-manifest-still-refuses-subscriptions` offline case);
   - dry-run with maps/manifest exit 0 creates no plan/dump/target dirs
     (`logical-map-manifest-dryrun.log`).
7. **Secret handling:** plan mode `0600`; `conninfo=REDACTED`; dumps built
   with `--no-subscriptions`; scan of all logs, dumps, evidence and run dirs
   for test-only plaintext passwords and the subscription conninfo string
   found no leaks; only mode-`0600` `globals_*.sql`/filtered globals contain
   SCRAM verifier hashes (documented sensitive artifacts, never printed).

### Validation and remaining gaps

- Offline: `bash scripts/ops/test_native_pg_migrate.sh` **68 passed, 0 failed**
  (was 38; new cases cover tablespace map/dir validation/duplicates/unknowns/
  symlink/non-empty/unsafe/overlap/owner-role/globals, manifest option guards,
  manifest/active dry-runs, plan path overwrite/symlink/parent/dump-dir,
  mixed refuse/manifest behavior, logical dry-runs). `bash -n` and
  `shellcheck` clean on all three scripts; `verify-all.sh` lanes
  `doc-paths`, `script-lint`, `script-dry-runs`, `security-ratchet` and
  `git diff --check` recorded in the W191 commit/verification.
- Docs: this section, `docs/runbooks/upgrade.md`,
  `docs/architecture/format-and-upgrade-policy.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- Remaining: slots/subscriptions are planned for manual recreate, not
  auto-recreated; LSN/decoding state resets and subscribers must resync;
  active slots/subscriptions are recorded with `active=true` but require
  operator stop/resync; conninfo is intentionally not stored in the plan
  (operator must retain credentials securely); cross-database snapshot
  consistency remains non-atomic (per-database dumps use separate snapshots;
  quiesce writes); target tablespace directories are outside the target data
  dir and must be preserved and backed up with it; mappings are
  simple-identifier names `[A-Za-z_][A-Za-z0-9_]*` (other source tablespace
  names fail closed); pgrust-generated `CREATE TABLESPACE`/mapped restore is
  live-validated on arm64 Docker small fixtures only (no x86_64/release,
  large-scale/perf, crash/power-loss during target creation, Windows/macOS
  bash live validation); no Rust changes or engine fixes were needed.

## W197 migration fidelity tail: role password login, extension updates, cross-DB checks (2026-12-24)

Status: **live Linux aarch64 validation** in a disposable Docker
`postgres:18 --network none` container as non-root `postgres` (uid 999,
official PG18.7 tools `/usr/lib/postgresql/18/bin`) using the reused W168
pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`).
Builds on W191 (tablespace/slot mapping); script/docs only, no Rust changes.
Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w197-migration-extupdate/`
(`README.md`, `fixtures/` live drill driver, `logs/`, `dumps/`, `run/`).

### Options added to both migration scripts

- `--test-role-login USER:PASSFILE` (repeatable, requires `--globals`):
  after globals restore, for each non-bootstrap-superuser role the scripts
  compare `pg_authid.rolpassword` source vs target (hashes never printed,
  both must be non-empty), require `rolcanlogin=true`, then temporarily
  rewrite target `pg_hba.conf` (bootstrap superuser `trust` first-match,
  tested roles `scram-sha-256`, original rules after), reload, log in live
  via psql with `PGPASSWORD` from the passfile first line (env only, never
  argv/logged), prove a wrong password is rejected, restore the original
  `pg_hba.conf`, and reload. Malformed specs, duplicate users, the bootstrap
  superuser, missing/unreadable/empty passfiles fail closed (exit 2/1)
  before any dump/target write. Fixes found live: PG18
  `pg_stat_activity` has no `xmin` column (see below), and a killed
  `pg_sleep` client leaves its backend in an open transaction until
  terminated server-side.
- `--update-extensions`: preflight (both scripts, always) now warns
  `extension default_version mismatch (preflight): db:ext source=X
  target_default=Y` when a source extension version differs from the target
  control `default_version` (native previously only checked availability;
  logical previously had no ext preflight loop). After restore, for each
  restored extension not at the target default the scripts run
  `ALTER EXTENSION "<name>" UPDATE` in deterministic name order,
  fail-closed, and re-check the version equals the target default;
  extensions already at default are reported and skipped. Honest mechanics:
  `pg_dump` emits `CREATE EXTENSION ... WITH SCHEMA ...` with no `VERSION`
  (evidence `logs/dump-create-extension.txt`), so `pg_restore` normally
  creates extensions directly at the target default and `ALTER` runs 0
  times (`extensions_updated=0`, `extensions_upgraded=2` in the drills);
  the flag guards any restore path that lands below default. A genuine
  `ALTER EXTENSION UPDATE` drill (below) proves the update path itself.
- `--pre-dump-check` / `--require-quiesced`: before dumping, per database
  record `pg_current_xact_id()`, `pg_snapshot_xmin(pg_current_snapshot())`,
  other client backends with open transactions (`xact_start IS NOT NULL`)
  and active backends (`pg_stat_activity`, own backend excluded), warn when
  recorded xids differ across databases, and (with `--require-quiesced`,
  which implies `--pre-dump-check`) fail closed before any dump/target
  write when another client transaction is open/active. This is sequential
  per-database recording only — explicitly **not** an atomic cross-database
  snapshot guarantee (differing xids are expected even with no writers);
  freeze writes/final dump remains the procedure. Final OK lines carry
  `pre_dump_check=`, `require_quiesced=`, `pre_dump_snapshot_mismatch_warn=`,
  `extensions_updated=`, `role_logins_tested=`.

### Live results (`logs/drill-console.log`, `logs/drill-summary.txt`)

1. **Native PG18.7 -> pgrust 0.4** (`logical_upgrade.sh --globals
   --test-role-login app_owner:PASS --test-role-login app_ro:PASS
   --update-extensions --pre-dump-check`, DBs `appdb`+`analytics`): exit 0,
   `LOGICAL_UPGRADE_OK ... tables=4 checksums=4 extensions_upgraded=2
   extensions_updated=0 role_logins_tested=2 pre_dump_check=1
   require_quiesced=0 pre_dump_snapshot_mismatch_warn=1 globals=1`.
   Fixture: `pgcrypto` at 1.3 and `hstore` at 1.4 (target defaults 1.4/1.8),
   preflight WARN listed both; both SCRAM logins passed with wrong-password
   rejection; per-extension "already at target default_version" reported.
2. **pgrust 0.4 -> native PG18.7** (`native_pg_migrate.sh --globals
   --test-role-login x2 --update-extensions --require-quiesced`): exit 0,
   `NATIVE_PG_MIGRATE_OK ... tables=3 checksums=3 extensions_upgraded=2
   extensions_updated=0 role_logins_tested=2 pre_dump_check=1
   require_quiesced=1 pre_dump_snapshot_mismatch_warn=0 globals=1`
   (single DB, quiesced clean). Independent target inspections
   (`logs/inspect-*.txt`) confirmed both targets `pgcrypto=1.4`,
   `hstore=1.8`, identical crypto/hstore row hashes, `plain_t` count 3,
   and both roles `canlogin=true|has_hash=true` (hash presence only).
3. **Genuine ALTER EXTENSION UPDATE drill** (`logs/alter-extension-drill.log`):
   native scratch DB with `pgcrypto` 1.3 + `hstore` 1.4;
   `ALTER EXTENSION pgcrypto UPDATE TO '1.4'` and `hstore UPDATE TO '1.8'`
   succeeded with the pgcrypto data md5 unchanged
   (`81e20f296f718ecf34a7c0b48a82ae1a` before/after) and hstore row intact.
4. **Negatives:** `--require-quiesced` with a `pg_sleep` open transaction
   exited 1 (`appdb(open_txns=1,active=1)`...) with no target created;
   wrong-password `--test-role-login` exited 1 at live login (hash equality
   passed first) and left no temporary `local all app_owner scram-sha-256`
   line in the target `pg_hba.conf`. Test passwords were generated inside
   the container, kept in mode-0600 passfiles, never printed, and deleted
   at drill end; log scan found no SCRAM verifier in `logs/` (hashes only
   in mode-0600 `dumps/*/globals_*.sql`, documented sensitive artifacts).

### Validation and remaining gaps

- Offline: `bash scripts/ops/test_native_pg_migrate.sh` **86 passed,
  0 failed** (was 68; new cases cover help, role-login guards
  requires-globals/malformed/bad-user/duplicate/bootstrap-superuser/
  missing/empty passfile/no-password-leak dry-runs both scripts,
  extension preflight mismatch warn/no-warn both scripts, and
  `--pre-dump-check`/`--require-quiesced` clean/violation/multi-DB
  mismatch-warn dry-runs both scripts; stubs gained `STUB_PRE_DUMP` and
  logical `pg_extension` handling). `bash -n`/`shellcheck` clean on all
  three scripts.
- Remaining: `--update-extensions` ALTER branch is not triggered by the
  normal `pg_restore` path (restore creates at target default; drill
  evidence above) — it guards non-default landings and is fail-closed code
  covered by dry-run/offline guards plus the standalone ALTER drill, not a
  live script-level ALTER; cross-database atomicity is still **not**
  provided (`--pre-dump-check`/`--require-quiesced` only record/prove
  quiescence at check time — writers after the check/during dumps are not
  fenced); role-login verification uses the `postgres` database for the
  live login (requires default PUBLIC CONNECT there) and reads
  `pg_authid.rolpassword` (source superuser needed); slots/subscriptions,
  LSN reset, tablespace-dir preservation, production cutover/TLS,
  large-scale/x86_64/hosted CI remain as in W191.


## W202 semi-automatic apply of the migration replication plan (2026-12-28)

Status: **live Linux arm64 validation on native PG18.7 target+source** in a
disposable Docker `postgres:18 --network none` container as non-root
`postgres` (uid 999, official PG18.7 tools `/usr/lib/postgresql/18/bin`).
No Rust changes and no pgrust artifact needed (two fresh native clusters,
publisher port 55461 and target port 55462, both `wal_level=logical`, trust
auth). Script/docs-only work. Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w202-replication-plan/`
(`README.md`, `env.log`, `sha256sums.txt`, `plan.txt`, `fixtures/`,
`logs/`, `reports/`, `scripts/`).

### New standalone script and semantics

- `scripts/ops/apply_replication_plan.sh` consumes the W191 mode-0600 plan
  (`format=pgrust-migration-replication-plan-v1`, identical shape emitted by
  both migration scripts) and semi-automatically recreates its replication
  slots then subscriptions. Subscription conninfo is supplied separately via
  `--conninfo-file FILE` (mode 0600/0400, non-symlink; lines
  `subscription=<database>.<name><TAB><conninfo>` with `#` comments/blank
  lines; every plan subscription requires exactly one entry and extra entries
  are refused). Conninfo must be `REDACTED` in the plan, is never accepted in
  argv, is sent to psql through stdin only, and is redacted/absent from
  stdout/stderr/reports/logs.
- Strict parser/security: plan must be non-symlink regular file mode
  0600/0400 and start with the exact format line; duplicate/unknown/malformed
  header fields and entries, unexpected fields, header count/presence/mode
  contradictions, non-redacted conninfo, temporary slots, invalid simple
  identifiers (`[A-Za-z_][A-Za-z0-9_]*`, 1-63 chars; publications comma list
  each validated/deduplicated) and missing/malformed conninfo entries are
  refused. `--check` validates arguments/files only and writes nothing;
  `--dry-run` validates and prints planned actions/masked SQL
  (`CONNECTION 'REDACTED'`) with no target connection, no mutations and no
  files; `--report-json FILE` writes an atomic mode-0600 status/count report
  with no secrets on real apply runs (not allowed with `--check`/`--dry-run`).
- Apply is fail-closed and idempotent: target connectivity (`SELECT 1`) and
  all slot/subscription preflight checks run before any mutation. Logical
  slot databases, target subscription databases and owner roles must exist;
  existing target slots must match type/database/plugin and be
  non-temporary; existing subscriptions must match
  owner/slotname/publications/enabled/binary/stream (conninfo is never
  selected/compared) or apply fails closed. Missing slots are created via
  `pg_create_physical_replication_slot(name)` or
  `pg_create_logical_replication_slot(name, plugin)` (slots first), then
  missing subscriptions via `CREATE SUBSCRIPTION ... WITH (slot_name,
  create_slot, enabled, binary, streaming)` plus
  `ALTER SUBSCRIPTION ... OWNER TO`. `create_slot=false` when a plan slot has
  the same name as the subscription `slotname`, otherwise
  `create_slot=true` (post-cutover/resync case); stream values
  `f/t/p` and `off/on/parallel` normalize to `off/on/parallel`.
  `migrated=false;manual_recreate=required` is enforced. Temporary slots
  (`temporary=true`) are refused explicitly because they are session-scoped
  and cannot be recreated persistently. Target connection uses libpq
  env/pgpass/PGHOST/PGPORT/PGUSER/PGPASSFILE or
  `--pg-bin/--target-psql --target-host/--target-port/--target-user/
  --target-socket`; passwords are refused as argv options.
- Publications are publisher-side objects; apply does not require a same-named
  target publication, and `CREATE SUBSCRIPTION` connects to the publisher and
  fails closed on bad conninfo/missing publication/connectivity. Apply does
  not configure `wal_level`, create roles/databases/tables, wait for initial
  table sync, or monitor subscription health after creation; operators must
  still handle publisher-side old subscriptions/slots and subscriber resync.

### Live results (`logs/live-run.log`, `logs/verify-after-apply1.txt`)

Plan fixture: physical slot `w202_phys_slot`, logical slot `w202_log_slot`
(`test_decoding`, database `appdb`), subscription `w202_sub` (owner
`app_owner`, enabled true, slotname `w202_sub_slot`, publication
`w202_pub`, binary false, stream parallel, `conninfo=REDACTED`); source
`appdb` published table `t(id,v)` with 3 rows, target `appdb` had role
`app_owner` (superuser fixture) and empty table `t`; conninfo file contained
a test-only password marker and was not copied into evidence.

1. `--dry-run` and `--check`: exit 0, masked `CONNECTION 'REDACTED'` SQL,
   `CHECK_OK ... slots=2 subscriptions=1`, no connection/files, no secret.
2. **Apply #1 (`logs/apply1.log`, `reports/report1.json`):** exit 0,
   `slots_planned=2 slots_applied=2 slots_skipped=0
   subscriptions_planned=1 subscriptions_applied=1 subscriptions_skipped=0`;
   report mode 0600 `PASS` applied 3 skipped 0 no secret. Target inspection:
   physical `w202_phys_slot` and logical `w202_log_slot` (`test_decoding`,
   `appdb`) exist; subscription `w202_sub` exists owned by `app_owner`,
   enabled, slotname `w202_sub_slot`, publications `{w202_pub}`, binary
   false, substream `p`; `pg_stat_subscription` active pid with LSNs;
   publisher has slot `w202_sub_slot` (`pgoutput`); initial 3 rows synced and
   a post-subscription source insert (`id=4`) streamed to target (4 rows).
3. **Apply #2 idempotent (`logs/apply2.log`, `reports/report2.json`):** exit
   0, applied 0 skipped 3, report mode 0600 `PASS` applied 0 skipped 3, slot
   and subscription counts unchanged.
4. **Negatives (all exit 1 fail-closed, no mutation):** insecure conninfo
   mode 0644, wrong plan format v2, existing slot plugin mismatch
   (`test_decoding` vs `pgoutput`, mode 0600 `FAIL` report), missing target
   owner role `missing_owner`. Secret scan across logs/reports/plan clean;
   psql argv logs contained no conninfo.

### Validation and remaining gaps

- Offline: `bash scripts/ops/test_apply_replication_plan.sh` **102 passed,
  0 failed** (help/usage/auth-argv refusals; plan/conninfo symlink/mode/
  missing/malformed/duplicate/unknown headers/fields/identifiers/counts/
  non-redacted conninfo/temporary/insecure; check creates nothing; dry-run
  masked SQL/no mutation; apply exact SQL/order, slot+subscription options,
  create_slot match policy, no-subscription plan, idempotent skip, slot/sub
  mismatch, missing owner/db, connect/psql/create/alter failures, secret
  redaction even when stub echoes SQL/password, report mode/overwrite/symlink/
  parent). `bash -n`/`shellcheck` clean; real W191 plan fixture accepted by
  `--check` (`logs/w191-fixture-check.log`); `verify-all.sh` lanes
  `doc-paths`, `script-lint`, `security-ratchet` and `git diff --check`
  recorded in the W202 commit.
- Remaining (not production cutover certification): semi-automatic apply
  still requires an operator-supplied mode-0600 conninfo secrets file and
  subscriber resync/publisher-side cleanup; no credential storage/rotation;
  target must already have `wal_level=logical` (logical slots), roles,
  databases and tables; apply does not wait for initial sync/worker health
  (an ad-hoc non-superuser owner probe left the worker inactive while apply
  still created the subscription; grant privileges/verify
  `pg_stat_subscription`); live validation is native PG18.7 target+source on
  arm64 Docker only (pgrust-target live apply not separately exercised;
  W168 artifact unused), small fixture, no x86_64/hosted CI, no cutover/TLS/
  production hardening; `create_slot=false` policy only offline-covered.

## W205 (2026-12-28): extension compatibility boundary + cutover drill

Status: live evidence on disposable `postgres:18 --network none`
(`postgres` uid, official PG18.7 tools) with the W168/W199 pgrust 0.4-beta
arm64 artifact (`/work/pgrust`, 48 staged `share/extension/*.control` files;
list saved in evidence `pgrust-extension-controls.txt`). Fixture: native
PG18.7 `appdb` with `pgcrypto=1.3`, `hstore=1.4`, `accounts` (bytea digest),
`attrs` (hstore), `orders` + `order_seq` (`setval=42`), `cutover_probe`
(1 row), roles `app_owner`/`app_writer`; `app_writer` table write grants
revoked before the drill (freeze step). Runner/evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w205-cutover-extension/`.

**Extension preflight (fail-closed):**

- Supported (`logical_upgrade.sh` and `native_pg_migrate.sh --dry-run
  --extension-preflight --require-quiesced`): both exit 0 with
  `preflight_ok=3 preflight_missing=0` (plpgsql+pgcrypto+hstore); logical log
  includes `extension-preflight=enabled` and pgcrypto 1.3 vs target default
  1.4 mismatch warning; no target/dump created.
- Unsupported: source `extunsupported` database with a synthetic SQL-only
  extension named `postgis` (fixture control/SQL mounted into the disposable
  container; not real PostGIS - all 46 stock native PG18 controls are bundled
  by this pgrust artifact, so a synthetic control is used to exercise a
  missing target control). `logical_upgrade.sh --db extunsupported
  --extension-preflight --dry-run` exited 1 with
  `refusing migration: source extension(s) are not available in the pgrust
  target` + `extunsupported:postgis=3.4` + `no C ABI/dlopen` boundary
  wording and no target/dump. `cutover_drill.sh --dry-run --db
  extunsupported` also exited 1 (`CUTOVER_DRILL_DRY_RUN_FAIL
  status=failed_preflight`, no target/dump/work/evidence paths created).
- `--allow-missing-extension` unsafe override and malformed extension
  metadata refusal are covered by offline tests only (not run live).

**Cutover drill (`scripts/ops/cutover_drill.sh`):**

1. **Clean native PG18.7 -> pgrust 0.4** (`--switch-sql "INSERT INTO
   cutover_probe VALUES (100,'switched')"` + read-only rollback probe):
   **PASS rc=0**. Migration preflight `preflight_ok=3 missing=0`; migration
   log `LOGICAL_UPGRADE_OK ... extensions_preflight_ok=3
   extensions_preflight_missing=0` with pgcrypto 1.3->1.4 and hstore
   1.4->1.8; independent target verification matched 4 tables/checksums,
   1 sequence (`42|t`), 3 extension names; source snapshot byte-identical
   before/after; simulated switch write visible on target
   (`probe=2|1:initial,100:switched`) while source stayed `probe=1|1:initial`
   and `accounts` md5 unchanged (`d7c8e4df81a58e0836e34ae2a85e32e9`);
   rollback probe succeeded. Report (`clean-cutover/cutover-drill-report.json`):
   `status=passed`, `production_supported=false`, `verification_ok=1`,
   `source_unchanged=1`, `source_serviceable=1`, `rollback_ready=1`,
   `switch_simulated=1`, `writes_visible_on_target=1`; timings_seconds
   preflight=0 migration=4 verify=1 switch=0 rollback_check=0 downtime=5
   rto=5 rto_achieved=1 rpo_rows=0 total=6; counters databases=1 tables=4
   checksums=4 sequences=1 extensions=3 switch_statements=1
   rollback_probes=1. Independent target inspection confirmed extensions
   `hstore=1.8,pgcrypto=1.4,plpgsql=1.0`, roles
   `app_owner,app_writer`, sequence `42|t`.
2. **Active writer / `--require-quiesced` negative:** `pg_sleep(120)` open
   transaction on `appdb`; cutover exited 1 with `require-quiesced found
   open/active client transaction(s)`, `failed_preflight` report
   (`production_supported=false`), no target/dump created; after killing the
   sleeper open transactions returned to 0.
3. **Rollback/no-change-on-failure:** `--simulate-verification-failure`
   after a real migration (migration completed in ~4-5s) exited 1 with
   `status=failed_verification_rollback_source_retained`; source snapshot
   before/after identical (`source_unchanged=1`, `source_serviceable=1`,
   `rollback_ready=1`), `switch_simulated=0`,
   `writes_visible_on_target=0`, `rto_achieved=0`; separate inspection of
   the migrated-but-unswitched target data dir showed `probe=1|1:initial`
   and `forbidden_rows=0` (switch SQL `id=200` not executed). Source db
   remained serviceable with original extensions/sequence and no writes.
4. Fixture cleanup: container `--rm`, source server stopped, no passwords or
   secrets in evidence; evidence directory contains only logs/reports.

**Offline/docs:** `scripts/ops/test_native_pg_migrate.sh` **97 passed**
(was 86; W205 extension preflight supported/missing/override/malformed/
counters for both scripts), new `scripts/ops/test_cutover_drill.sh` **20
passed** (help/args/flavor guards, dry-run supported/unsupported/active
writer/malformed for both directions, local workdir/symlink guards, static
markers). Docs: `docs/production/extension-support-boundary.md`,
`docs/runbooks/upgrade.md` §7.6, `docs/production/GOALS.md`,
`docs/production/verification-gaps.md`, `README.md`.

Limits: synthetic `postgis` control fixture (not a live PostGIS/TimescaleDB/
Citus install); small-scale single DB native->pgrust only (pgrust->native
cutover drill not run live in W205; W197/W174 cover the underlying
direction); cutover script times are whole seconds; RPO rows=0 only for the
frozen drill; quiescence is check-time (not write fencing); no production
config/TLS/DNS/service switch; **production_supported=false** procedural
evidence only; large-scale/x86_64/hosted CI remain open.

## W211 upgrade completeness: pgrust->native cutover, pgrust-target plan apply, extension preflight (2026-12-28)

Status: **live Linux arm64 validation** in disposable Docker
`postgres:18 --network none` containers as non-root `postgres` (uid 999,
official PG18.7 tools `/usr/lib/postgresql/18/bin`), reusing the pgrust
0.4-beta arm64 artifact at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art`
(`PostgreSQL 18.6 (pgrust 0.4-beta, build f1f6ea6)`). Script/docs/tests only;
no Rust changes. Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w211-upgrade-completeness/`
(`README.md`, `env.log`, `logs/`, `reports/`, `fixtures/`, `scripts/`,
`sha256sums.txt`, plus cutover report subdirectories).

### Script fixes and fixture

- `scripts/ops/cutover_drill.sh` gains `--convert-columnar-to-heap` (forwarded
  to `native_pg_migrate.sh` only with `--target-mode native`; usage error with
  a pgrust target) and records `convert_columnar_to_heap` in
  `cutover-drill-report.json`. Previously a pgrust->native cutover drill with
  `pgrcolumnar` tables could not forward the required conversion flag and
  failed closed before migration.
- `logical_upgrade.sh` and `native_pg_migrate.sh` extension-preflight
  refusals now include `extensions_preflight_missing=<N>` alongside the
  existing `db:ext=version` list and boundary wording.
- Added clearly labelled synthetic SQL-only fixture
  `scripts/ops/fixtures/w211-test-share/extension/w211_fixture_ext.control`
  and `w211_fixture_ext--1.0.sql` (`W211 TEST FIXTURE ONLY`, not a real
  upstream/contrib/PostGIS extension).

### 1. Cutover drill pgrust 0.4 -> native PG18.7 (`logs/task1-*`)

Fixture `appdb`: heap tables `accounts` (pgcrypto digests), `attrs` (hstore),
`orders` + `order_seq` (`setval=42,true`), `cutover_probe` (1 row), and
`pgrcolumnar` table `events` (3 rows inserted, 1 updated, 1 deleted via
`CREATE ACCESS METHOD pgrcolumnar ... USING pgrcolumnar`); extensions
`pgcrypto=1.3`, `hstore=1.4`, `plpgsql=1.0`.

1. **Clean cutover PASS rc=0** with `--convert-columnar-to-heap`,
   `--switch-sql "INSERT INTO cutover_probe(id,note) VALUES (100,'switched')"`
   and read-only `--rollback-probe-sql "SELECT count(*) FROM accounts"`:
   `CUTOVER_DRILL_OK status=passed production_supported=false source_mode=pgrust
   target_mode=native`; report `clean-cutover/cutover-drill-report.json`
   `status=passed`, `convert_columnar_to_heap=1`, `verification_ok=1`,
   `source_unchanged=1`, `source_serviceable=1`, `rollback_ready=1`,
   `switch_simulated=1`, `writes_visible_on_target=1`; timings preflight=0
   migration=4 verify=1 switch=0 rollback_check=0 downtime=5 rto=5
   rto_achieved=1 rpo_rows=0 total=6; counters databases=1 tables=5
   checksums=5 sequences=1 extensions=3 switch_statements=1
   rollback_probes=1. Target inspection: extensions
   `hstore=1.8,pgcrypto=1.4,plpgsql=1.0`, `events` access method `heap`,
   matching row checksums, sequence `42|t`, role `app_owner`, probe
   `2:1:initial,100:switched` (target write visible). Source inspection after
   all drills: `events` still `pgrcolumnar`, extensions still
   `hstore=1.4,pgcrypto=1.3`, probe `1:1:initial`, sequence `42|t` unchanged
   and serviceable for rollback.
2. **Negatives:** columnar fixture without `--convert-columnar-to-heap`
   dry-run exited 1 listing `pgrcolumnar` and remediation, creating no
   target/dump/work/evidence; `pg_sleep(120)` open transaction made the live
   drill exit 1 `failed_preflight` with
   `require-quiesced found open/active client transaction(s)`, report
   `status=failed_preflight`, no target/dump; `--simulate-verification-failure`
   after a real migration exited 1
   `failed_verification_rollback_source_retained`, source snapshot
   byte-identical and serviceable, `switch_simulated=0`,
   `writes_visible_on_target=0`, and independent target inspection showed
   pre-switch `probe=1:1:initial` with `forbidden_rows=0` (the switch SQL's
   `id=200` row was not inserted).
3. Separate probe confirmed pgrust 0.4 can create `uuid-ossp` 1.1
   (`logs/pgrust-uuid-ossp-probe.log`).

### 2. `apply_replication_plan.sh` against pgrust 0.4 target (`logs/task2-*`)

Native PG18.7 publisher (`wal_level=logical`, table `t(id,v)` with 3 rows,
publication `w202_pub`, loopback trust) + pgrust 0.4 target (`wal_level=logical`,
`app_owner` superuser role, `appdb` with empty table `t`). Plan in exact
`pgrust-migration-replication-plan-v1` shape: physical slot `w202_phys_slot`,
logical slot `w202_log_slot` (`test_decoding`, `appdb`), subscription
`w202_sub` (owner `app_owner`, enabled true, slotname `w202_sub_slot`,
publication `w202_pub`, binary false, stream parallel, `conninfo=REDACTED`);
conninfo supplied only via mode-0600 file with a test-only password marker.

- `--dry-run` printed masked `CONNECTION 'REDACTED'` SQL; `--check` printed
  `CHECK_OK ... slots=2 subscriptions=1`; no secret leak.
- **Apply #1 PASS** (`reports/task2-apply1-pgrust.json`): 2 slots applied and
  1 subscription applied (`APPLY_REPLICATION_PLAN_OK ... slots_applied=2
  slots_skipped=0 subscriptions_applied=1 subscriptions_skipped=0`). Target
  has physical `w202_phys_slot` and logical `w202_log_slot`
  (`test_decoding`/`appdb`); subscription `w202_sub` owned by `app_owner`,
  enabled, slotname `w202_sub_slot`, publications `{w202_pub}`, binary false,
  substream `p`; `pg_stat_subscription` active with matching LSNs; publisher
  has active slot `w202_sub_slot` (`pgoutput`); initial 3 rows synced and a
  post-subscription source insert (`id=4`) streamed to the pgrust target
  (4 rows: `1|one,2|two,3|three,4|four`). Pgrust 0.4 supports these
  `CREATE SUBSCRIPTION` options including `streaming=parallel`,
  `ALTER SUBSCRIPTION ... OWNER TO`, physical/logical slot creation and
  logical apply streaming.
- **Apply #2 idempotent PASS** (`reports/task2-apply2-pgrust.json`): applied
  0 skipped 3 (2 slots + 1 subscription), counts unchanged.
- **Negatives all exit 1, no mutation:** insecure conninfo mode 0644, wrong
  plan format v2, existing slot plugin mismatch (`test_decoding` vs
  `pgoutput`, FAIL report `reports/task2-neg-mismatch-pgrust.json`), missing
  target owner role `missing_owner`; target counts remained 2 slots/1
  subscription. Secret marker scan across logs/reports/plan clean.
- Status: live apply is now validated on **native PG18.7 target (W202) and
  pgrust 0.4 target (W211)**. Still requires operator conninfo secrets file,
  target `wal_level=logical`/roles/DBs/tables, publisher-side old
  subscription/slot cleanup and subscriber resync; apply does not wait for
  initial sync/worker health or monitor lag.

### 3. Extension preflight (`logs/task3-*`)

- Real control comparison: stock `postgres:18` image has **46** extension
  controls; pgrust 0.4 artifact share has **48**; native-only controls absent
  from pgrust = **none**; pgrust-only = `pg_cron`, `vector`
  (`logs/task3-control-diff.txt`). Thus no real stock native PG18 extension
  control is missing from this pgrust artifact; no PostGIS/plpython/contrib
  install is claimed. The clearly labelled SQL-only fixture
  `w211_fixture_ext` (mounted only into the disposable container's native
  extension dir to create it in a source DB) exercises missing-target-control
  refusal.
- **Supported PASS:** source DB with `pgcrypto=1.3`, `hstore=1.4`,
  `uuid-ossp=1.1` (plus plpgsql): both `logical_upgrade.sh` and
  `native_pg_migrate.sh` dry-run preflight exit 0 with
  `preflight_ok=4 preflight_missing=0` and pgcrypto/hstore version-mismatch
  warnings. A live `logical_upgrade.sh --globals --metadata
  --update-extensions --extension-preflight --require-quiesced` completed
  (`LOGICAL_UPGRADE_OK ... extensions_upgraded=2 extensions_updated=0
  extensions_preflight_ok=4 extensions_preflight_missing=0`, pgcrypto 1.3->1.4,
  hstore 1.4->1.8, uuid-ossp 1.1); target inspection confirmed all three
  extensions, identical crypto checksum, uuid-ossp row count 2 and
  `uuid_generate_v4() IS NOT NULL` true, plain rows 2.
- **Unsupported fixture refusal:** `logical_upgrade.sh --dry-run` exited 1
  with `refusing migration: source extension(s) are not available in the
  pgrust target ... extunsupported_fixture:w211_fixture_ext=1.0;
  extensions_preflight_missing=1` and no target/dump. `cutover_drill.sh
  --dry-run` exited 1 `CUTOVER_DRILL_DRY_RUN_FAIL status=failed_preflight`
  with the same counter/name and no target/dump/work/evidence; the live
  cutover refusal exited 1 with report `status=failed_preflight`, no
  target/dump. `--allow-missing-extension w211_fixture_ext` dry-run exited 0
  with `preflight_ok=1 preflight_missing=0 preflight_allowed_missing=1` and
  the unsafe-override warning, no target/dump.

### Validation and remaining gaps

- Offline: `scripts/ops/test_cutover_drill.sh` **23 passed, 0 failed** (was
  20; new `--convert-columnar-to-heap` help/usage, pgrust->native columnar
  refusal-vs-convert dry-runs, missing-extension counter assertion, report
  field marker); `scripts/ops/test_native_pg_migrate.sh` **97 passed, 0
  failed** (missing-extension cases assert `extensions_preflight_missing=N`);
  `scripts/ops/test_apply_replication_plan.sh` **102 passed, 0 failed**;
  `bash -n`/`shellcheck` clean. Lanes `doc-paths`, `script-lint`,
  `security-ratchet` recorded in the W211 commit.
- Remaining (not production cutover certification): small-scale local arm64
  Docker only; trust auth on loopback/private sockets, no TLS/SCRAM
  production credentials, no DNS/service switch or production config;
  large-scale/perf, x86_64, hosted CI and production cutover certification
  remain open; cutover timings are whole seconds and RPO=0 only for the frozen
  drill; quiescence is check-time (not fencing); unsupported-extension fixture
  is synthetic (no real missing stock control and no live PostGIS/plpython
  install); apply pgrust-target fixture uses a superuser subscription owner
  and does not validate apply-worker health/lag or long-running streaming.

## W224 replication plan apply sync/health wait (2026-12-28)

Status: **live Linux arm64 validation** in disposable Docker
`postgres:18 --network none` as non-root `postgres` (uid 999, official PG18.7
tools; pgrust 0.4-beta arm64 artifact `f1f6ea6` from
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art` for the
pgrust target). Script/docs/tests only; no Rust changes. Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w224-apply-plan-health/`
(`README.md`, `sha256sums.txt`, `scripts/`, `fixtures/`, `logs/`, `reports/`;
env logs under `logs/`). Closes the W202/W211 open gap where apply created
slots/subscriptions without waiting for initial sync/worker health.
Historical W202/W211 notes above remain as recorded at those commits.

### Flags and semantics (`scripts/ops/apply_replication_plan.sh`)

- `--wait-sync-timeout SECONDS` (default `0` = legacy no-wait; integer
  0-86400): after creating **or idempotently skipping** each plan
  subscription, poll the target every 0.2s (bounded by SECONDS, no
  busy-spin) until an enabled subscription has an active leader apply worker
  (`pg_stat_subscription.pid` non-empty, `relid IS NULL`), all
  `pg_subscription_rel` rows have `srsubstate='r'` (zero rows / empty
  publication passes once worker is active), and, when `--max-lag-bytes` is
  set, target-side lag is within bound. On timeout exit 1 with last snapshot
  and FAIL report; missing/malformed/unsupported health catalogs/SQL also
  fail closed immediately with a clear diagnostic.
- `--require-worker-healthy`: requires `--wait-sync-timeout > 0`; rejects any
  plan subscription with `enabled=false` during validation (exit 1 before
  target connection/mutation). Without it, disabled plan subscriptions are
  reported `status=disabled` / `worker=not_required`, `waited_ms=0`, and are
  never waited (no worker is expected).
- `--max-lag-bytes N` (requires wait > 0; 0-999999999999999): bounds
  best-effort target-side receive lag `greatest(0, pg_wal_lsn_diff(
  pg_current_wal_lsn(), coalesce(latest_end_lsn, received_lsn)))`; if LSN/lag
  is unavailable the wait times out fail-closed. This is **not**
  publisher-side retained WAL/commit lag.
- `--check`/`--dry-run` validate option bounds/dependencies and print the
  settings without connecting/writing; `--report-json` remains atomic
  mode-0600 and now includes `sync` summary and `subscription_sync` entries
  (`database`, `name`, `status`, `waited_ms`, `worker`, `tables_total`,
  `tables_ready`, `pending_tables`, `lag_bytes`, `pid`, `received_lsn`,
  `latest_end_lsn`); no conninfo/secrets. Existing apply/idempotent/skip
  semantics and legacy default (no wait) are preserved.
- pgrust compatibility: pgrust 0.4 exposes compatible
  `pg_stat_subscription(pid,relid,received_lsn,latest_end_lsn...)`,
  `pg_subscription_rel(srsubstate)` columns and `pg_wal_lsn_diff`/
  `pg_current_wal_lsn`, but its gravity planner refuses a combined
  multi-subquery health SELECT with `gravity: refused (graph: lower: lowerv4:
  Shape: a spooled drain ... D2129)`. Apply therefore uses two simple stats
  queries (worker/lag row + table-sync count aggregate) that pass both native
  PG18.7 and pgrust 0.4; SQL/column errors still fail closed with the
  diagnostic above. Offline stub tests cover both the query-success path and
  error/malformed fail-closed paths.

### Live native PG18.7 target+source (`logs/native-*`, `reports/native-*`)

Fixture: two fresh native clusters on 127.0.0.1 ports 55461 (source) and
55462 (target), both `wal_level=logical`, trust auth; source `appdb`
`t(id,v)` rows 1-3 + publication `w202_pub` (plus `bad_tbl`/`w224_pub_bad`),
target role `app_owner` + `appdb` empty `t`; plan slots `w202_phys_slot` /
`w202_log_slot` (`test_decoding`) + subscription `w202_sub`
(`enabled=true`, slotname `w202_sub_slot`, `stream=parallel`);
conninfo only via mode-0600 file with test-only marker (not copied).

1. `--check`/`--dry-run` with `--wait-sync-timeout 30
   --require-worker-healthy --max-lag-bytes 104857600`: exit 0, settings
   printed, masked `CONNECTION 'REDACTED'`, no connect/writes/secret.
2. **Apply #1 with wait** (`reports/native-apply1.json`): exit 0; output
   `subscription_sync database=appdb name=w202_sub status=synced
   waited_ms=2325 worker=active pid=208 tables_total=1 tables_ready=1
   pending_tables=0 lag_bytes=15008 max_lag_bytes=104857600 ...`; target rows
   immediately after wait = 3, `pg_subscription_rel=t|r`,
   `pg_stat_subscription=leader pid 208`, publisher slot active `pgoutput`,
   report PASS with `sync`/`subscription_sync`. Post-apply source insert
   `id=4` streamed to target (rows `1..4`).
3. **Apply #2 idempotent with wait**: exit 0, slots applied 0 skipped 2,
   subscription applied 0 skipped 1, still waits/synced (`waited_ms=11`,
   `lag_bytes=15040`), report PASS.
4. **Disabled plan + strict rejection:** disabled plan (`enabled=false`) with
   wait 5s created subscription and reported `status=disabled waited_ms=0
   worker=not_required`; same plan with `--require-worker-healthy` exited 1
   during validation (`enabled=false`) before connecting/mutating.
5. **Negative timeout fail-closed:** fresh subscription `w224_sub_timeout`
   to publication `w224_pub_bad` whose target table has a CHECK constraint
   blocking initial copy. Apply with `--wait-sync-timeout 2
   --require-worker-healthy` exited 1: `timed out after 2s ... status=timeout
   waited_ms=2077 worker=active tables_total=1 tables_ready=0
   pending_tables=1 lag_bytes=19776`; report FAIL with `subscription_sync`
   status `timeout`, `failed=1`, no secret. After dropping the constraint and
   refreshing publication, rerun apply with wait exited 0, skipped existing
   subscription (`applied=0 skipped=1`), waited to synced
   (`waited_ms=3169`, rel `bad_tbl|r`, rows `1..3` copied).
6. Secret scan across logs/reports/fixtures/plans clean; psql argv contains
   no conninfo.

### Live pgrust 0.4 target (`logs/pgrust-*`, `reports/pgrust-*`)

Native PG18.7 publisher (port 55461, `appdb.t` 1-3, `w202_pub`) plus pgrust
0.4-beta target (port 55462, `wal_level=logical`, `app_owner` superuser,
`appdb.t`), same plan shape/conninfo marker. Recorded catalog schema
(`logs/pgrust-stats-schema.txt`): `pg_stat_subscription` columns include
`subname,worker_type,pid,leader_pid,relid,received_lsn,latest_end_lsn,...`;
`pg_subscription_rel` has `srsubid,srrelid,srsubstate,srsublsn`;
`pg_current_wal_lsn`/`pg_wal_lsn_diff` exist.

1. `--check`/`--dry-run` with wait/require/max-lag: exit 0, masked SQL/settings
   printed, no secret.
2. **Apply #1 to pgrust target with wait** (`reports/pgrust-apply1.json`):
   exit 0; `subscription_sync ... status=synced waited_ms=1140 worker=active
   pid=1061 tables_total=1 tables_ready=1 pending_tables=0 lag_bytes=0
   max_lag_bytes=104857600 ...`; target rows immediately after wait = 3, rel
   `t|r`, leader stat pid 1061, publisher slot active; report PASS/no secret.
   Source insert `id=4` streamed to pgrust target (`1..4`).
3. **Apply #2 idempotent with wait**: exit 0, applied 0 skipped 3, synced
   (`waited_ms=20`, `lag_bytes=0`), report PASS/no secret.
4. Improvement recorded from a pre-fix probe: the original combined health
   SELECT failed closed on pgrust with gravity D2129 and a FAIL report; the
   two-simple-query implementation above removes the planner incompatibility
   while retaining fail-closed handling for unsupported/malformed catalogs.

### Validation and remaining gaps

- Offline: `scripts/ops/test_apply_replication_plan.sh` **148 passed, 0
  failed** (was 102; new option validation/dry-run/check no-IO, active/synced,
  empty publication, inactive/tables/lag timeouts, health SQL error/malformed,
  lag threshold/unavailable, disabled behavior, strict disabled rejection
  before connect, idempotent rerun with wait + inactive timeout, timeout=0
  legacy, report fields and secret sweep). `bash -n`/`shellcheck` clean;
  `doc-paths`, `script-lint`, `security-ratchet` clean (recorded in W224
  commit).
- Remaining (not production cutover certification): publisher-side old
  subscription/slot cleanup and subscriber resync still operator work;
  TLS/SCRAM/DNS/production cutover/service switching still out of scope;
  `lag_bytes` is best-effort target-side receive lag (not publisher retained
  WAL/commit lag) and waits are apply-time only (no continuous monitoring,
  long-running load or stress); large scale, x86_64 and hosted CI remain
  open; both fixtures use small single-database/single-table setups and
  superuser subscription owners.

## W228 TLS/SCRAM upgrade/migration/apply/encrypted-backup validation (2026-12-28)

Status: **live Linux arm64 Docker validation** in disposable
`postgres:18 --network none` as non-root `postgres` (official PG18.7;
pgrust 0.4-beta arm64 artifact from
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/art`, build
`f1f6ea6`, also used for `cutover_drill` target/source). Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w228-tls-scram-migration/`
(`README.md`, `env.txt`, `scripts/`, `logs/`, `reports/`, manifests,
`object-hashes.txt`, `scripts-sha256.txt`, `sha256sums.txt`). Prior upgrade/
migration/apply/backup live evidence used trust auth; W228 establishes a
loopback TLS/SCRAM topology with ephemeral CA/server cert
(CN=localhost, SAN DNS:localhost/IP:127.0.0.1), `ssl=on`,
`hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM role hashes,
mode-0600 `PGPASSFILE`/password files, and `PGSSLMODE=verify-full` +
`PGSSLROOTCERT`. Passwords/certs generated inside container `/tmp`, never in
argv/logs/evidence; public cert copies only; secret sweeps passed.

### Fixes (scripts only; no Rust changes)

- `scripts/ops/basebackup_crypt.sh`: **real bug fixed** — local `verify` and
  `restore` failed closed with `connection options (--host/--port/--user/
  --password-file) are only valid with backup` whenever the operator shell
  exported standard libpq env (`PGHOST`/`PGPORT`/`PGUSER`), which broke
  encrypted restore/verify after any TLS/SCRAM backup. Explicit CLI connection
  arguments are now tracked separately (`*_ARG_SET`) from env defaults:
  `backup` still honors libpq env and CLI args; `restore`/`verify` are
  local-only and ignore inherited PGHOST/PGPORT/PGUSER/PGPASSFILE/PGSSLMODE/
  PGSSLROOTCERT; explicit CLI connection options outside `backup` are still
  rejected; env `PGPORT` validation applies only to backup/explicit CLI.
  Help documents TLS/SCRAM env and local-only restore/verify behavior.
- `scripts/ops/apply_replication_plan.sh`: target psql now runs with `-w`
  (never prompts; credentials only via libpq env/PGPASSFILE) and help
  documents TLS env and unchanged conninfo `sslmode`/`sslrootcert` keywords.
- `scripts/ops/{logical_upgrade,native_pg_migrate,cutover_drill,
  pitr_encrypted_cadence}.sh`: temporary target/restore postgres processes are
  started with `env -u PGPASSWORD -u PGPASSFILE`, so source credentials are
  not inherited into the target server process environment (private 0700 Unix
  socket trust auth unchanged). Helps document libpq TLS/SCRAM source env.
- Tests: `test_basebackup_crypt.sh` **261 passed** (was 254; inherited
  libpq/TLS env pass-through on verify/restore, explicit CLI still rejected,
  backup invalid env port; help markers); `test_native_pg_migrate.sh` **98**
  (was 97; TLS help + target server env-hygiene guards);
  `test_pitr_encrypted_cadence.sh` **212** (2 new: inherited source TLS env
  full drill PASS and stub postgres env proves PGPASSWORD/PGPASSFILE unset);
  `test_apply_replication_plan.sh` **148** (updated psql argv assertion for
  `-w` + help markers); `test_cutover_drill.sh` **23** (help/static env
  hygiene). All existing tests green; `bash -n`/`shellcheck` clean on touched
  scripts/tests.

### Live flows (all PASS)

1. **Native PG18.7 TLS/SCRAM source -> pgrust 0.4 target**:
   `logical_upgrade.sh --globals --metadata --test-role-login app_owner/app_ro
   --update-extensions --pre-dump-check --password-file` (source TCP
   `verify-full`) exit 0, `LOGICAL_UPGRADE_OK`, `role_logins_tested=2`;
   native source `log_connections` recorded 131 SCRAM auth + 131 TLS
   (TLSv1.3) lines; target `PGRUST_FORMAT` 162 B, dump metadata/sha256
   preserved. `cutover_drill.sh` native->pgrust with `PGPASSFILE` exit 0
   `CUTOVER_DRILL_OK status=passed`, report `verification_ok=1`,
   `rollback_ready=1`, switch write visible, source unchanged.
2. **Pgrust 0.4 TLS/SCRAM source -> native PG18.7 target**:
   pgrust TLS server with same cert/HBA/SCRAM roles; `psql` verified
   `migrator|true|TLSv1.3`; `native_pg_migrate.sh --globals --metadata
   --test-role-login ... --convert-columnar-to-heap --update-extensions`
   exit 0 `NATIVE_PG_MIGRATE_OK columnar_converted=1 role_logins_tested=2`;
   `cutover_drill.sh` pgrust->native exit 0 `CUTOVER_DRILL_OK status=passed`
   (verification/rollback/switch checks, columnar converted). **Fail-closed
   negatives (7/7 rc=1, no target/dump created):** logical wrong CA, wrong
   password, `PGSSLMODE=disable`; native_pg_migrate wrong CA/wrong
   password/`PGSSLMODE=disable`; cutover_drill wrong CA.
3. **`apply_replication_plan.sh` TLS/SCRAM** (native PG18.7 TLS/SCRAM
   publisher + target, `verify-full`, `PGPASSFILE`; conninfo file mode 0600
   tab-delimited with space-separated libpq keywords incl.
   `sslmode=verify-full sslrootcert=...`): `--check`/`--dry-run` PASS (masked
   `CONNECTION 'REDACTED'`, no secret); apply #1 with
   `--wait-sync-timeout 60 --require-worker-healthy --max-lag-bytes 104857600`
   created 2 slots + 1 subscription, `subscription_sync ... status=synced
   waited_ms=292 worker=active tables_total=1 tables_ready=1 lag_bytes=4856`,
   report PASS, publisher walsender
   `appdb|w228_sub|true|TLSv1.3|app_owner`; initial 3 rows synced + streamed
   row 4; apply #2 idempotent skipped=3 synced; 6 negatives rc=1 with no
   mutations (target wrong CA/wrong password/`sslmode=disable`; subscription
   conninfo wrong password/wrong CA/`sslmode=disable`; only positive
   subscription exists), source/target server logs show SCRAM+TLS, secret
   sweep clean for script logs/reports/plans and sanitized public server logs
   (PostgreSQL raw target logs failed `CREATE SUBSCRIPTION` statements with
   conninfo text under default `log_min_error_statement=error`; W228 evidence
   target log is password-redacted, and production should restrict/redact
   target logs or use a target-owned `passfile=` conninfo option).
4. **Encrypted backup/PITR from TLS/SCRAM source** (native PG18.7 TLS/SCRAM
   source, encrypted WAL archive_command + immutable offsite):
   `basebackup_crypt.sh backup --offsite-immutable --offsite-chattr` with
   libpq env `PGHOST/PGPORT/PGUSER=repl/PGPASSFILE/PGSSLMODE=verify-full/
   PGSSLROOTCERT` produced 32,655,392 B ciphertext (local 0600, offsite 0444,
   manifests verified, no plaintext tar/workdir), source log confirms
   `repl` SCRAM+TLS pg_basebackup; 3 negatives wrong CA/wrong
   password/`sslmode=disable` rc=1 with no published label; 5 encrypted WAL
   entries verified; `pitr_encrypted_cadence.sh` full T1 drill PASS while
   inheriting source TLS env (`timeline=2`, `before_backup,before_target`,
   items=20 MD5 match, RTO 2s/recovery 1s, report status PASS, history/JSON/MD
   written); `basebackup_crypt.sh restore` from immutable offsite fallback +
   direct W210 `restore_command` fetch recovered T2
   (`after_target,before_backup,before_target`, items 20, timeline 2); secret
   sweep clean for DB passwords and encryption passphrase.

### Remaining gaps / non-claims

- Single-container loopback (`--network none`, 127.0.0.1/::1) small fixture
  only; no multi-host network/DNS/service switch, production cutover
  certification, large scale, x86_64, or hosted CI.
- Migration/cutover target temporary server and encrypted PITR restore target
  remain private 0700 Unix-socket trust auth (no target TLS listener
  configured/tested); production target `pg_hba.conf`/TLS install remains
  manual. Live apply TLS/SCRAM used native PG18.7 target+publisher; pgrust 0.4
  target TLS apply/outbound TLS subscription worker was not separately
  exercised (pgrust TLS targets/migration and W211/W224 trust-target apply
  are separate evidence).
- `basebackup_crypt`/encrypted PITR TLS-source validation used native PG18.7;
  pgrust-source encrypted basebackup/PITR over TLS/SCRAM was not separately
  run (W219 pgrust source encrypted PITR used private socket/trust).
  Passphrase-only AES-256-CBC/PBKDF2, local 0444 immutable offsite (not cloud
  WORM/remote transport), no AEAD/KMS/rotation, timer not fired; ephemeral
  certs/public cert copies only, no external PKI/CRL/mTLS or cert-rotation
  drill in W228.

## W233 post-cutover replication plan cleanup (2026-12-28)

Status: **live Linux arm64 validation** in disposable Docker
`postgres:18 --network none` as non-root `postgres` (native PG18.7 TLS/SCRAM
source publisher + target, ephemeral CA/server cert, `hostssl ... scram-sha-256`,
`hostnossl ... reject`, mode-0600 `PGPASSFILE`, `verify-full`). Script/tests/
docs only; no Rust changes. Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w233-replication-plan-cleanup/`
(`README.md`, `sha256sums.txt`, `scripts/`, `fixtures/`, `logs/`, `reports/`).
Closes the W202/W211/W224 open gap for safe publisher-side old slot and
target-subscription cleanup; it does **not** implement automatic resync.

### CLI and safety (`scripts/ops/cleanup_replication_plan.sh`)

- `--plan FILE` consumes the same strict `pgrust-migration-replication-plan-v1`
  mode-0600 plan as `apply_replication_plan.sh` (same parser/identifier/slot/
  subscription validation; temporary/mismatched/unsafe entries refused).
  `--drop-slots` selects publisher-side cleanup on source (plan slots plus
  subscription `slotname`s, deduplicated); `--drop-subscriptions` selects
  target-side cleanup; `--mode slots|subscriptions|all` is the equivalent
  explicit selector (mutually exclusive with the drop flags).
- Destructive runs require both explicit scope and `--apply
  --confirm-cutover`; missing guard exits 1 before any connection/mutation and
  writes a FAIL report if requested. Without `--apply` the tool is dry-run
  only (prints planned SQL, no connection/mutation/files); `--check` validates
  arguments/plan only; `--report-json` is allowed only with `--apply`, atomic
  mode 0600, schema `pgrust-replication-plan-cleanup-report-v1` with
  status/counts/per-object outcomes/errors and no secrets/conninfo.
- Connection selection mirrors apply: target `--target-psql`/`--pg-bin`/
  `--target-host|--target-socket`/`--target-port`/`--target-user`, source
  `--source-psql`/`--source-host|--source-socket`/`--source-port`/
  `--source-user`; standard libpq env (`PGHOST/PGPORT/PGUSER/PGPASSWORD/
  PGPASSFILE/pgpass/PGSSLMODE/PGSSLROOTCERT/PGSSLROOTCERT`) applies to both,
  `psql` runs with `-w`, passwords are rejected in argv, and the cleanup never
  reads or prints subscription conninfo (DROP SUBSCRIPTION uses target catalog
  state).
- Fail-closed preflight runs for all subscriptions and slots before the first
  mutation. Existing target subscriptions must match plan owner/slotname/
  publications/binary/stream (enabled may be true/false; enabled idle
  subscriptions are disabled before DROP); missing target database fails
  closed; missing subscriptions/slots are skipped idempotently. Any active
  subscription worker pid or other active transaction in the subscription DB,
  or active publisher slot/wal sender (`active=true`/`active_pid`), is refused
  without termination; `--wait-timeout SECONDS` (0-86400, default 0) polls
  every 0.2s per object up to the bound and fails closed on timeout with last
  state. Runtime temporary or metadata-mismatched source slots fail closed.
- `--mode all` drops target subscriptions first, then source slot candidates.
  DROP SUBSCRIPTION may auto-remove its publisher slot via stored conninfo;
  the slot phase rechecks each slot and skips already-absent slots, then
  post-mutation verification requires selected subscriptions/slots to be
  gone. Idempotent rerun skips missing objects and exits 0.
- Limits: no automatic resync/new subscriptions, no publication/target-slot/
  WAL-archive/old-data-dir deletion, no backend termination, no cutover
  execution. Cleanup after cutover only; operator must separately resync or
  recreate subscribers (e.g. re-apply a fresh plan with health wait).

### Live native PG18.7 TLS/SCRAM (`logs/*`, `reports/*`)

Fixture: fresh source port 55561 and target port 55562 (`appdb.t` rows 1-3,
`w233_pub`; source slots `w233_phys_slot`/`w233_log_slot`; target empty `t`;
plan subscription `appdb.w233_sub`, slotname `w233_sub_slot`, mode 0600;
conninfo only in mode-0600 file with generated test password, never copied).

1. Existing `apply_replication_plan.sh --wait-sync-timeout 30
   --require-worker-healthy --max-lag-bytes 104857600` PASS
   (`reports/apply-plan.json`): target slots + subscription created, source
   subscription slot active, initial rows=3, streamed row id=4 visible;
   server logs confirm TLSv1.3 + SCRAM.
2. `cleanup --check` / `--dry-run --mode all`: exit 0, no mutation, required
   `DRY_RUN` subscription and 3 slot actions printed, no secret; destructive
   `--apply` without `--confirm-cutover` exit 1 no mutation.
3. Negatives (all exit 1, FAIL reports, **no mutation/no termination**):
   active subscription with apply worker refused (`refusing to drop
   active/busy subscription ... workers=...`); active publisher
   `w233_sub_slot` refused (`active=true active_pid=...`); bounded
   `--wait-timeout 1` on active subscription exited after 1s with timeout
   diagnostic; TLS/SCRAM wrong CA, wrong password, `PGSSLMODE=disable`, and
   source wrong CA all failed closed at connectivity with no mutation.
4. Simulated cutover: source writes frozen, target `ALTER SUBSCRIPTION
   w233_sub DISABLE`, waited until target worker pids=0 and source
   `w233_sub_slot` `active=false` (`logs/cutover-disable.log`,
   `logs/summary.txt`).
5. Cleanup `--mode all --apply --confirm-cutover --wait-timeout 30` PASS
   (`logs/apply-all.log`, `reports/apply-all.json`): disabled subscription
   dropped (DROP SUBSCRIPTION auto-dropped its publisher slot via stored TLS
   conninfo), plan slots `w233_phys_slot`/`w233_log_slot` dropped, derived
   `w233_sub_slot` recheck skipped as already absent; final target
   subscriptions=0, source slots=0, target rows=4 retained; report PASS with
   `slots {planned:2,candidates:3,dropped:2,skipped:1}`, `subscriptions
   {planned:1,dropped:1,skipped:0,disabled:0}`.
6. Idempotent rerun same command PASS (`logs/rerun.log`,
   `reports/rerun.json`): dropped=0 skipped=4 (`subscriptions_skipped=1
   slots_skipped=3`), report PASS.
7. Secret sweep clean across logs/reports/fixtures (generated passwords absent,
   `password=REDACTED` only; raw server logs kept only in `/tmp`, copied as
   password-redacted logs in evidence). Disposable container removed; no broad
   prune/kill used.

### Offline / gates

- `bash scripts/ops/test_cleanup_replication_plan.sh` -> **134 passed, 0
  failed** (also 134 passed inside the live container). Coverage includes
  help/usage/option bounds, destructive guards, strict plan parser/identifiers/
  injection refusal, plan file security, check/default dry-run no-connection/
  no-files, stateful stub subscription/slot drop order and counters, idempotent
  missing skip, DROP SUBSCRIPTION auto-drop + recheck, mismatch/active/temporary/
  timeout/query/alter/drop/verify failures with redacted FAIL reports, report
  path security and atomic 0600/no tmp, psql argv `-w`/explicit source+target
  args, TLS/env pass-through, secret sweep.
- `bash -n` and `shellcheck` clean on both new scripts; `verify-all.sh` lanes
  `doc-paths`, `script-lint`, `security-ratchet` clean (recorded in W233
  commit). `scripts/ci/verify-all.sh` was not edited; the new offline suite is
  not wired into `script-dry-runs` in this worktree (manual run + live
  container run recorded).

### Remaining gaps / non-claims

Single-container loopback small fixture only (`--network none`); explicit
operator `--confirm-cutover` guard required (tool does not verify target
promotion or application cutover); no automatic subscriber resync, no
publication/target-side slot/WAL-retention/WAL-archive cleanup, no backend
termination, no multi-host/DNS/service-switch/production cutover certification,
no large-scale/x86_64/hosted CI. Live source/target were native PG18.7
TLS/SCRAM; pgrust-target subscription cleanup is implemented against the same
catalog columns but was not separately live-run in W233. DROP SUBSCRIPTION
still depends on the target catalog conninfo reaching the old publisher to
auto-drop its slot (followed by explicit source slot cleanup); the tool does
not validate that source and target are distinct clusters beyond operator
selection/guard.


## W240 cleanup_replication_plan.sh against pgrust 0.4 TLS/SCRAM target (2026-12-28)

Status: **live Linux arm64 validation** in one disposable `postgres:18
--network none --user postgres --rm` loopback container (PostgreSQL 18.7,
OpenSSL 3.5.10, pgrust 0.4-beta W199 artifact build `f1f6ea6`, PostgreSQL 18.6
compatible). Closes the W233 follow-up gap "pgrust-target cleanup not
separately live-run". No Rust changes; **no cleanup script behavior change**
(no real script bug exposed). Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w240-pgrust-target-cleanup/`
(`README.md`, `env.txt`, `scripts-sha256.txt`, `sha256sums.txt`, script
snapshots, redacted plan fixture, `logs/`, `reports/`).

### Live flow (`logs/`, `reports/`)

Topology: native PG18.7 TLS/SCRAM publisher port 55911 + pgrust 0.4 TLS/SCRAM
target port 55912; ephemeral CA + server cert SAN `localhost,127.0.0.1`,
`ssl=on`, `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM role
hashes, mode-0600 `PGPASSFILE`, `verify-full`; official PG18 `psql` as TLS
client for both sides (W199 bundled pgrust `psql` predates client TLS).
Small fixture `appdb.t(id,v)` rows 1-3, publication `w240_pub`, plan slots
`w240_phys_slot`/`w240_log_slot`, target plan subscription `appdb.w240_sub`
(`slotname=w240_sub_slot`, `stream=parallel`, redacted mode-0600 plan;
conninfo only in mode-0600 file, never copied).

1. pgrust target catalog probes (`logs/probe-*.log`): `pg_subscription` has
   `subname/subowner/subenabled/subslotname/subpublications/subbinary/
   substream/subdbid` (8), `pg_stat_subscription` has `pid/subname/relid`
   (3), `pg_stat_activity.xact_start` works; TLS psql `app_owner|true|TLSv1.3`
   on both sides; baseline target wrong-CA/wrong-password/`sslmode=disable`
   probes rejected.
2. Existing `apply_replication_plan.sh --wait-sync-timeout 90
   --require-worker-healthy --max-lag-bytes 104857600` PASS
   (`logs/apply-plan.log`, `reports/apply-plan.json`): 2 slots + 1
   subscription created on pgrust TLS target, `status=synced waited_ms=264
   worker=active pid=1064 tables_total=1 tables_ready=1 pending_tables=0
   lag_bytes=0`; source slots `w240_phys_slot|false`,
   `w240_log_slot|false`, `w240_sub_slot|true`; rows=3 then streamed row id=4
   visible on pgrust target; outbound subscription connected to publisher with
   TLSv1.3 + SCRAM. Idempotent apply rerun PASS skipped=3 synced
   (`logs/apply-plan-rerun.log`, `reports/apply-plan-rerun.json`).
3. Cleanup `--check` and `--dry-run --mode all`: exit 0
   (`logs/check.log`, `logs/dryrun.log`), required `DRY_RUN` subscription + 3
   slot actions, no connection/mutation/secret; destructive `--apply` without
   `--confirm-cutover` exit 1 no mutation (`logs/neg-no-confirm.log`).
4. Fail-closed negatives (all exit 1, FAIL reports mode 0600, **no mutation/
   no termination**): active pgrust subscription with worker refused
   (`workers=1064`, `logs/neg-active-sub.log`); active publisher slot
   `w240_sub_slot` refused (`active=true active_pid=...`,
   `logs/neg-active-slot.log`); bounded `--wait-timeout 1` on active
   subscription timed out after 1s (`logs/neg-wait-timeout.log`); target wrong
   CA, target wrong password, target `PGSSLMODE=disable` and source wrong CA
   all failed at connectivity (`logs/neg-wrong-*.log`, `logs/neg-ssl*.log`).
5. Simulated cutover: publisher writes frozen via
   `ALTER DATABASE appdb SET default_transaction_read_only = on` (verified
   failing insert, `logs/cutover-freeze.log`); pgrust target
   `ALTER SUBSCRIPTION w240_sub DISABLE` (`logs/cutover-disable.log`); waited
   until pgrust worker pids=0 and publisher `w240_sub_slot|false|`.
6. Cleanup `--mode all --apply --confirm-cutover --wait-timeout 30` PASS
   (`logs/apply-all.log`, `reports/apply-all.json`): disabled subscription
   dropped; `DROP SUBSCRIPTION` auto-dropped its publisher slot via stored TLS
   conninfo; plan slots `w240_phys_slot`/`w240_log_slot` dropped; derived
   `w240_sub_slot` recheck skipped as already absent. Final pgrust target
   subscriptions=0, publisher slots=0, pgrust target rows=4 retained. Report
   PASS: `slots {planned:2,candidates:3,dropped:2,skipped:1}`,
   `subscriptions {planned:1,dropped:1,skipped:0,disabled:0}`,
   `dropped=3 skipped=1 failed=0`, subscription `was_enabled=false`,
   slot status `skipped_absent_after_subscription_drop`.
7. Idempotent rerun same command PASS (`logs/rerun.log`,
   `reports/rerun.json`): `subscriptions_skipped=1 slots_skipped=3
   dropped=0 skipped=4`, report PASS.
8. Secret sweep clean across logs/reports/fixtures (generated passwords
   absent, `password=REDACTED` only in password-redacted server logs; private
   keys/conninfo never copied). Disposable `--rm` container removed; no broad
   prune/kill.

### Offline tests / gates

- `scripts/ops/test_cleanup_replication_plan.sh`: **136 passed, 0 failed**
  (was 134; also 136 inside the live container). New cases:
  `sub-catalog-stream-char-p` (PG18/pgrust `pg_subscription.substream` char
  `'p'`) and `pgrust-disabled-auto-drop-all` (already-disabled post-cutover
  pgrust target, char substream, TLS env/argv both sides, DROP auto-drops
  publisher slot, recheck skip, disabled=0, `was_enabled=false`, no secret).
  Cleanup script unchanged.
- `bash -n`/`shellcheck` clean; `verify-all.sh` lanes `doc-paths`,
  `script-lint`, `security-ratchet` clean. `scripts/ci/verify-all.sh` and
  `.github/workflows` not edited; offline suite not wired into
  `script-dry-runs` in this worktree (manual + container runs recorded).

### Remaining gaps / non-claims

Single-container loopback small fixture only (`--network none`); explicit
operator `--confirm-cutover` guard required (tool cannot verify target
promotion/application cutover); no automatic subscriber resync/new
subscriptions, no publication/target-side slot/WAL-retention/WAL-archive/old
data-dir cleanup, no backend termination; pgrust 0.4 remains beta; no
multi-host/DNS/service-switch/production cutover certification, large scale,
x86_64, or hosted CI; DROP SUBSCRIPTION relies on target catalog conninfo
reaching the old publisher for auto slot drop (source slot phase then
rechecks/skips).

## W232 pgrust 0.4 TLS/SCRAM target/source follow-up validation (2026-12-28)

Status: **live Linux arm64 Docker validation** in disposable `postgres:18
--network none --user postgres` (PostgreSQL 18.7-1.pgdg13+5, OpenSSL 3.5.10,
pgrust 0.4-beta arm64 W199 artifact build `f1f6ea6`). Two separate
single-container loopback runs (no containers remain): ephemeral CA/server
cert CN=localhost SAN DNS:localhost/IP:127.0.0.1, `ssl=on`,
`hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM role hashes,
mode-0600 `PGPASSFILE`, `PGSSLMODE=verify-full` + `PGSSLROOTCERT`. Secrets and
private keys stayed in container `/tmp`; public cert copies only; secret
sweeps passed. Evidence root:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`
(`README.md`, `env.txt`, `scripts/`, `logs/`, `reports/`, manifests,
`object-hashes.txt`, `scripts-sha256.txt`, `sha256sums.txt`). No Rust changes;
no script behavior bug was exposed (W228 fixes were sufficient), so scripts
were unchanged; offline regression tests were added to lock env
pass-through/secret handling.

### Flow 1: pgrust 0.4 TLS/SCRAM target + outbound TLS subscription to native PG18.7 TLS/SCRAM publisher

`apply_replication_plan.sh` targeted pgrust 0.4 port 55812 over TCP with
official PG18 `psql` (`--target-psql`) and libpq TLS env, while the native
PG18.7 TLS/SCRAM publisher ran on port 55811. Both `psql` checks returned
`app_owner|true|TLSv1.3`; baseline wrong-CA/wrong-password/`sslmode=disable`
probes against the pgrust target all failed. `--check`/`--dry-run` passed
(masked `CONNECTION 'REDACTED'`, no secret). Apply #1
(`--wait-sync-timeout 90 --require-worker-healthy --max-lag-bytes 104857600`)
exit 0: 2 slots (physical + logical `test_decoding`) and 1 subscription
`appdb.w232_sub` applied on the pgrust target, `subscription_sync ...
status=synced waited_ms=297 worker=active pid=1060 tables_total=1
tables_ready=1 pending_tables=0 lag_bytes=0`; report JSON mode 0600 PASS.
Target TLS queries verified slot/subscription rows; publisher slot
`w232_sub_slot|logical|pgoutput`; publisher walsender
`appdb|w232_sub|true|TLSv1.3|app_owner` proved the pgrust subscription/outbound
apply worker connected over TLSv1.3 + SCRAM. Initial 3 rows synced and
streamed row 4 replicated over TLS. Apply #2 idempotent exit 0 skipped=3,
`status=synced`, report PASS. Six fail-closed negatives rc=1 with no
mutation: target wrong CA / wrong password / `sslmode=disable`, and
subscription conninfo wrong password / wrong CA / `sslmode=disable`; target
subscriptions remained 1, no negative target or publisher slot created.
Publisher log recorded 8 SCRAM + 8 TLSv1.3 connections; pgrust target log
recorded bad-CA=2, wrong-password=3, no-encryption rejects=3. Secret sweep
PASS; public server log copies are `password=REDACTED` because failed
`CREATE SUBSCRIPTION` statements include conninfo text under default
`log_min_error_statement=error` (same caveat as W228; restrict/redact logs or
use a target-owned `passfile=` conninfo in production). Note: the W199
artifact's bundled `psql` predates the W183 client TLS implementation (it
negotiates no TLS), so official PG18 `psql` is the TLS client; the pgrust
server TLS/SCRAM listener and pgrust outbound TLS worker work correctly.

### Flow 2: pgrust 0.4 TLS/SCRAM source encrypted basebackup/WAL + gated encrypted PITR cadence

A pgrust 0.4 TLS/SCRAM source (port 55821, `hostssl ... scram-sha-256`,
`hostnossl ... reject`, SCRAM hashes for `migrator`/`repl`,
`wal_level=logical`, `archive_mode=on`, by-reference columnar
`pgrust.pgrc_parts_in_wal=reference`/`pgrust.pgrc_archive_parts=on`/
`pgrust.pgrc_ref_min_bytes=1`, encrypted `archive_command` invoking
`wal_archive_crypt.sh push --offsite-immutable`) verified with TLSv1.3 psql
and rejected wrong CA/wrong password/`sslmode=disable`. Workload: markers
`before_backup`/`before_target`/`after_target`/`post_target`/`post_switch`,
`items` 20 rows, `pgrcolumnar` `events` batches 1-6 with `pgrc_flush`.
`basebackup_crypt.sh backup --offsite-immutable --offsite-chattr` using libpq
TLS env only (no password argv) produced a 32,778,272 B ciphertext (local
0600, offsite immutable 0444), `pgrust-basebackup-manifest-v2` +
`pgrust-basebackup-immutable-manifest-v2` with `mac_alg=hmac-sha256`/
`ciphertext_mac`, no plaintext tar/workdir; local+offsite immutable verify
passed with inherited TLS env, wrong-passphrase verify failed at ciphertext
MAC verification, and wrong-CA/wrong-password/`sslmode=disable` backups
failed closed with no published label. Encrypted WAL archive settled at 27
entries (4 WAL segments + 1 `.backup` history + 22 `.pgrc` parts, v2 MAC
manifests), local+offsite immutable verify passed with inherited TLS env and
wrong-passphrase verify failed at MAC. Gated
`pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr
--pgrust-bin /art/bin` with source TLS env inherited: no-gate exit 3;
verify-only PASS (report `experimental=true`,
`production_supported=false`, `source_flavor=pgrust`, `pgrc_parts=22`,
`mac_alg=hmac-sha256`, `authenticated=true`); T1 PASS (`2026-12-28
11:38:55.674388+00`, markers `before_backup,before_target`, items 20,
events 4000 checksum `c4f656c7b44cb47244c316e5a32f3dcd`, timeline 2, RTO 3s,
recovery 1s, pgrust target + `pg_checksums --check` PASS); T2 PASS
(`2026-12-28 11:38:57.775145+00`, markers including `after_target`, events
5000 checksum `06c0f02997ae4f777eed0bb440485268`, timeline 2, RTO 3s,
recovery 2s). Reports/markdown/history mode 0600; history 3 PASS lines with
`experimental=true`/`production_supported=false`; offsite immutable
basebackup restore fallback + `pg_verifybackup` passed with inherited TLS env;
secret sweep and plaintext cleanup passed. Full backup/PITR detail is in
`docs/production/pitr-pgrust-live-results.md` W232.

### Offline regression tests

- `scripts/ops/test_apply_replication_plan.sh`: **151 passed, 0 failed**
  (was 148; target psql inherits `PGSSLMODE`/`PGSSLROOTCERT`/`PGPASSFILE`/
  `PGUSER`, no secret in output).
- `scripts/ops/test_basebackup_crypt.sh`: **278 passed, 0 failed** (was 274;
  backup forwards inherited TLS/SCRAM libpq env to `pg_basebackup` without
  argv credentials).
- `scripts/ops/test_pitr_encrypted_cadence.sh`: **304 passed, 0 failed**
  (was 300; gated pgrust drill with inherited source TLS env, pgrust target
  process strips `PGPASSWORD`/`PGPASSFILE`, no secret in
  report/history/logs).
- `scripts/ops/test_wal_archive_crypt.sh`: 146 passed unchanged; `bash -n`,
  shellcheck, doc-paths, script-lint, security-ratchet clean.

### Remaining gaps / non-claims

Single-container loopback (`--network none`, 127.0.0.1/::1) small fixtures
only; no multi-host network/DNS/service switch, production cutover
certification, large scale, x86_64, hosted CI, external PKI/CRL/mTLS/cert
rotation. Temporary migration/cutover target and encrypted PITR restore
target remain private 0700 Unix-socket trust auth (no target TLS listener).
pgrust remains beta; gated pgrust-source encrypted PITR remains
`experimental=true`, `production_supported=false` (native PG18 remains the
production PITR path). Encryption remains passphrase-only AES-256-CBC/PBKDF2
with W226 encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM/KMS/HSM/automatic
rotation); local 0444/append-only offsite is not cloud WORM/remote transport;
timer not fired; pgrust target server logs can record failed
`CREATE SUBSCRIPTION` conninfo text under default
`log_min_error_statement=error`.
