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
