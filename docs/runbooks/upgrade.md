# pgrust Upgrade and Rollback Runbook

Status: operational runbook for pgrust `v0.4-beta` and PostgreSQL 18.6.
Covers same-format in-place binary replacement and logical dump/restore
upgrades using the tools in `scripts/ops/` and official PostgreSQL 18 client
tools. Format policy and verified constants live in
`docs/architecture/format-and-upgrade-policy.md`.

**Production posture:** pgrust v0.4-beta is not recommended as a production
primary. In the current wedge, native PostgreSQL 18 is the source of truth and
pgrust is a read-only analytical replica/query engine. Keep native PG18
backups/PITR procedures in place. Do not treat a pgrust cluster as the only
copy of data you cannot afford to lose (`docs/runbooks/backup-restore-pitr.md`).

Related documents:

- `docs/architecture/format-and-upgrade-policy.md` — format versions, upgrade
  path matrix, downgrade stance, open questions.
- `docs/production/extension-support-boundary.md` — extension support
  boundary: no C extension ABI/dlopen, bundled target `share/extension`
  controls only, fail-closed migration preflight.
- `docs/production/upgrade-live-results.md` — live validation of
  `preflight_upgrade.sh` and `logical_upgrade.sh`: W26 same-release pgrust 0.4
  round-trip, W101 marker refusal, W173 real v0.3.1 → v0.4 cross-version
  logical upgrade, columnar handling, direct-start refusal, failed-restore
  safety, and same-format swap/rollback; W174 local Linux Docker native PG18.7
  -> pgrust 0.4 and pgrust 0.4 -> native PG18.7 drills with
  `native_pg_migrate.sh`; production cutover/globals/tablespaces/large scale
  remain NEEDS-VERIFICATION.
- `docs/runbooks/backup-restore-pitr.md` — logical backup, restore drill, PITR,
  rollback decision tree and drill log template.
- `docs/runbooks/operations.md` — runtime baseline, systemd/supervisor,
  shutdown, health checks, crash artifacts.
- `README.md` — release artifacts, v0.3 columnar dump/restore notice, required
  process stack/env settings.

## 1. Prerequisites and hard rules

1. **Never run a pgrust server as root.** Run scripts as the `postgres` service
   user (or the owner of the data directory). Data directory mode is `0700`.
2. **No native `pg_upgrade`.** pgrust release tarballs carry `postgres`,
   `initdb`, `psql`, the read-only `pg_controldata` CLI (`crates/bin/pg_controldata`,
   package `pg_controldata_cli`, staged as `bin/pg_controldata`), the packaged
   offline `pg_checksums` CLI (`crates/bin/pg_checksums`, package
   `pg_checksums_cli`, staged as `bin/pg_checksums` in W117), the packaged
   offline read-only `pg_waldump` CLI (`crates/bin/pg_waldump`, package
   `pg_waldump_cli`, staged as `bin/pg_waldump` in W120), and the `share/`
   tree; they do not ship `pg_upgrade`, `pg_dump`, `pg_restore`,
   `pg_basebackup`, or `pg_ctl`. `pg_controldata` provides control-file
   CRC/WAL-segment and `PGRUST_FORMAT` inspection without modifying the data
   directory. Point `--pg-bin` / `PG_BIN` at official PostgreSQL 18 client
   tools (or the repository Docker image that retains them; verify the image
   contents), and pass `--pg-controldata FILE` / `PG_CONTROLDATA` (or
   `--pgrust-bin` containing `pg_controldata`) to `preflight_upgrade.sh`;
   `preflight_upgrade.sh` also reports packaged `pg_checksums`/`pg_waldump`
   availability and version beside `--pgrust-bin` (or explicit
   `--pg-checksums`/`--pg-waldump`; optional, never run by preflight).
   The released v0.3.1 artifact shipped only the `postgres` binary (no
   `initdb`/`psql`/`pg_dump`); preflight records a **WARN** when
   `--current-pgrust-bin` lacks `initdb` (legacy release using official PG18
   initdb) while still failing a missing target `initdb`.
3. **Do not use native `pg_upgrade` against pgrust.** Binary-upgrade
   scaffolding exists in the server, but no pgrust `pg_upgrade` or validated
   drill exists. Use in-place binary swap only when the format tuple is
   unchanged, otherwise logical dump/restore.
4. **Know the format boundary.** In-place binary replacement is allowed only
   for a patch or minor release that changes no format identifier
   (`PG_VERSION` major, `PG_CONTROL_VERSION`, `CATALOG_VERSION_NO`,
   `XLOG_PAGE_MAGIC`, `PG_DATA_CHECKSUM_VERSION`, `RM_PGRC_ID` WAL records,
   `pgrcolumnar` `FORMAT_VERSION` and auxiliary versions, and the persisted
   `PGDATA/PGRUST_FORMAT` tuple). pgrust `initdb` writes `PGRUST_FORMAT`;
   server startup, preflight, and `pg_combinebackup` refuse malformed, newer,
   older, or mismatched markers, while a missing marker is the legacy
   PostgreSQL 18.6/native/pre-marker baseline (preflight WARN, server never
   writes it). Any format change — including `v0.3` → `v0.4` columnar —
   requires a new data directory and logical dump/restore. See the policy
   document §3.1 for exact tuple fields and bump rules.
5. **UTF8 only in v0.4.** pgrust refuses non-UTF8 databases at create/connect
   time. Target databases in `logical_upgrade.sh` are created UTF8 from
   `template0`. Native PG18 non-UTF8 source databases (for example LATIN1) are
   refused by `logical_upgrade.sh` before any dump/target creation (including
   `--dry-run`) and reported as a WARN by preflight; convert them to a UTF8
   database first (for example create a UTF8 database from `template0`, load
   `pg_dump -E UTF8` output, verify data) and rerun into a fresh target.
   SQL_ASCII is never safe to transcode implicitly. `native_pg_migrate.sh`
   similarly refuses non-UTF8 source databases.
6. **Checksums on by default.** pgrust `initdb` enables data page checksums by
   default (`data_checksum_version = 1`), and `logical_upgrade.sh` initializes
   the target with `--data-checksums`. The packaged `pg_checksums` CLI
   (`bin/pg_checksums` in release tarballs; workspace `crates/bin/pg_checksums`,
   package `pg_checksums_cli`) can verify (`--check`), enable, or disable
   offline checksums on a shut-down cluster; the read-only `pg_controldata` CLI
   only reports the control-file `data_checksum_version` and CRC, it does not
   verify data pages.
7. **Runtime baseline for the new server:** `RUST_MIN_STACK=33554432`,
   `ulimit -s 65520` (systemd `LimitSTACK=65520K`), `io_method=sync`,
   `max_stack_depth=60000`, share tree beside the binary or
   `PGRUST_PGSHAREDIR`, and `share/` retained with the release.
   `logical_upgrade.sh` enforces stack/limit prerequisites and starts its
   temporary target with these settings.
8. **Never overwrite or delete the old data directory or the only backup.**
   Preserve the old data directory, old binary/share tree, WAL/archives, logs,
   dumps, and checksums through the agreed rollback window.
9. **A backup is not evidence until restored and verified.** Rehearse the
   upgrade and a restore on a disposable copy before the production window.

### 1.1 Tooling roles

| Tool | Role |
|---|---|
| `scripts/ops/preflight_upgrade.sh` | Read-only checks of binaries, data directory/control metadata and CRC (via `pg_controldata` when available, else built-in CRC32C probe with explicit WARN when the tool cross-check is skipped), extensions, columnar tables, disk, running service; PASS/WARN/FAIL; `--json`. Never mutates data. |
| `pg_controldata` (`bin/pg_controldata` in release tarballs; workspace package `pg_controldata_cli`) | Read-only control-file CRC/WAL-segment validation, PG18 `pg_controldata` fields, and `PGRUST_FORMAT` marker status. Exits 0 even on CRC mismatch with a warning on stderr, which preflight treats as `FAIL`. |
| `pg_checksums` (`bin/pg_checksums` in release tarballs; workspace package `pg_checksums_cli`) | Offline `--check` (read-only default), `--enable`, and `--disable` of PG18 data page checksums on a shut-down cluster, with `--filenode`, `--verbose`, `--progress`, and `--no-sync`; validates `global/pg_control`, scans `global/`, `base/`, and `pg_tblspc/`, validates pgrcolumnar per-table directories (`pgrc_*`) read-only through the columnar format's own CRCs/structure (CURRENT/manifest/parts/sections/sidecars/bankstats/stats runs/runrev/rowid/segext), counts/skips recognized staging or unrecognized auxiliary files without completed CRCs, explicitly refuses v0.3 `V1_MAGIC` segment main-fork files (dump/restore required), and exits nonzero on corrupt or mis-sized heap/index blocks or any bad columnar file; W144 adds read-only `--pgrc-archive=DIR` (repeatable; archived `<segment>.<off>.pgrc` parts, ignoring non-columnar archive files) and `--pgrc-spool=DIR` (repeatable; final/pending spool entries, skipping `.recv`/aux) plus automatic `PGDATA/pg_pgrc_spool` scan in `--check`, with `Columnar archive files scanned/skipped` and `Bad columnar archive files`; W147 adds read-only WAL-assisted binding via repeatable `--wal-dir=DIR` (`--check` only): scans exact `<24-hex>` WAL segments (all timelines, contiguous segment runs, clean zeroed tails; `.partial`/`.history`/`.backup` ignored) through `xlogreader`, decodes only `pgrc` `FILE_REF` records, requires/verifies matching archive parts (when `--pgrc-archive` is given) or final/pending spool entries (otherwise) by expected name, length, and masked CRC, reports missing/mismatched references and exits 1, and adds `Columnar WAL references`/`bound`/`missing` + `Bad columnar WAL references` summary lines; `--enable`/`--disable` reject archive/spool/WAL options and never mutate columnar, archived, or spooled files; W151 adds live manifest/generation binding when PGDATA pgrcolumnar table dirs are scanned with `--pgrc-archive`/`--wal-dir` (validates CURRENT commit pointer/newest manifest/part lengths+geometry+locator+DV triples and binds archived/spooled files/WAL `FILE_REF`s to live table files and the CURRENT/held manifest chain, with missing/stale/corrupt pointer and unreferenced-extra-archive errors, adding `Columnar table manifest bindings`/`Columnar archive manifest bindings`/`Bad columnar manifest bindings`; standalone behavior without PGDATA columnar dirs or without archive/WAL options unchanged; W154 adds WAL-scanned `RM_SMGR` `XLOG_SMGR_TABLE_DIR_GEN` (0x80, 12-byte locator + 32-byte `WalGen`) binding to live `dir/WALGEN` stamps and CURRENT/manifest generation chains (missing/stale/tampered/corrupt `WALGEN`, `MANIFEST_RESERVED_WALGEN`/stamped-generation checks, WAL generation ahead/behind/base/publisher/chain mismatch and missing intermediate generation errors, legacy unstamped with no stamp/records allowed, other resource managers/info skipped, malformed record errors, summary `Columnar WAL generation records`/`Columnar WAL generations bound`/`Columnar WAL generations missing`/`Bad columnar WAL generations`; scanner also handles recycled stale tail pages and resumes later initialized contiguous segments after a zero tail). Does not repair corruption, decode full column data, stream files, replay WAL, scan `.partial` segments, or infer references from WAL segments not provided. |
| `pg_waldump` (`bin/pg_waldump` in release tarballs; workspace package `pg_waldump_cli`) | Offline read-only PG18-compatible WAL record/statistics decode/display (`--path`/`-p`, `-D/--pgdata`, `--start`/`--end`/`--limit`, `--rmgr`, `--xid`, `--relation`/`--block`/`--fork`, `--fullpage`, `--bkp-details`, `--quiet`, `--timeline`, `--follow`, `--stats[=record|rmgr]`, `--save-fullpage`); supports pgrust `pgrc` WAL descriptions and stops cleanly at an all-zero WAL tail (exit 0) while still erroring on nonzero/corrupt tail bytes. Does not verify WAL consistency or replay. |
| `scripts/ops/logical_upgrade.sh` (W174/W177/W191/W205) | Logical upgrade/migration into a new pgrust data dir from pgrust 0.4 or native PG18 UTF8 source: dump source databases with official PG18 `pg_dump -Fc --no-subscriptions` + SHA-256, refuse non-UTF8 source databases, create new pgrust data dir with pgrust `initdb`, start on private socket/new port, restore with PG18 `pg_restore`, verify, stop temporary server. Optional `--globals` (`pg_dumpall --globals-only`, or `--roles-only` when tablespaces are mapped, mode 0600 secret, bootstrap superuser `CREATE/ALTER ... WITH` skipped) and `--metadata` (requires `--globals`; restores/verifies database owner/ACL/comment/settings plus schema/table/view/sequence/function owners/privileges/comments and publications). W191: repeatable `--tablespace-map OLD=NEW` + `--tablespace-dir NEW=ABS_DIR` explicitly migrates non-default source tablespaces (target tablespaces created on the fresh target, source DDL rewritten, placement/owners verified); `--slot-mode/--subscription-mode refuse|manifest` + `--replication-plan FILE` (0600, conninfo redacted, never auto-copied) records slots/subscriptions for manual recreate. Defaults remain fail-closed before dump/target writes. Without flags restore keeps `--no-owner --no-privileges --no-tablespaces` and warns what was not migrated. Never performs switchover or deletes old/new data dirs. Live-validated native PG18.7 -> pgrust 0.4 in W174/W177/W191. W205: fail-closed `--extension-preflight` (default; source `pg_extension` vs target `share/extension/*.control` or `--extension-dir`; missing extension refused before dump/target even in `--dry-run`, `--allow-missing-extension NAME` explicit unsafe override, `extensions_preflight_ok/missing` counters). W211: refusal message includes `extensions_preflight_missing=<N>`; supported `pgcrypto`/`hstore`/`uuid-ossp` live-validated. |
| `scripts/ops/native_pg_migrate.sh` (W174/W177/W191/W205) | Logical migration from pgrust 0.4 (or PostgreSQL 18 compatible source) to a brand-new official native PostgreSQL 18 target: official PG18 `pg_dump -Fc --no-subscriptions` + SHA-256, optional `--globals` (`pg_dumpall --globals-only`, or `--roles-only` when tablespaces are mapped), optional `--metadata` (requires `--globals`; database owners/ACLs/comments/settings plus object owners/privileges/comments/publications), native `initdb`/`postgres` on private socket/new port, `pg_restore` (or converted heap/mapped plain SQL), verify tables/row counts/MD5 checksums/views/sequences/indexes/constraints/extensions/LOs/roles/metadata/tablespace placement, stop target. Fails closed before dump/target writes on `pgrcolumnar` tables by default (lists them and remediation), unsupported target extensions, non-UTF8/non-PG18 source, non-empty/symlink/overlapping target dirs, unmapped non-default source tablespaces, and slots/subscriptions in default `refuse` mode. W191 `--tablespace-map`/`--tablespace-dir` and slot/subscription `manifest` modes behave as for `logical_upgrade.sh`. Never switches over or deletes old/new data dirs. W205: fail-closed `--extension-preflight` default (source extensions vs native target extension dir controls; `--allow-missing-extension NAME` unsafe override; counters in dry-run/OK lines). W211: refusal message includes `extensions_preflight_missing=<N>`. Offline tests: `scripts/ops/test_native_pg_migrate.sh` (97 cases incl. metadata/globals/tablespace-map/slot/subscription-manifest and W205 extension preflight guards; wired into `verify-all.sh --lane script-dry-runs`). |
| `scripts/ops/apply_replication_plan.sh` (W202) | Semi-automatic apply of a W191 redacted mode-0600 plan (`format=pgrust-migration-replication-plan-v1`): strictly validates plan and separate mode-0600/0400 `--conninfo-file` (`subscription=<db>.<name><TAB><conninfo>`; conninfo never in argv/logs/reports), preflights target databases/owner roles/existing object compatibility before mutations, recreates missing slots first (`pg_create_physical_replication_slot`/`pg_create_logical_replication_slot`) then subscriptions (`CREATE SUBSCRIPTION` slot_name/create_slot/enabled/binary/streaming + `ALTER SUBSCRIPTION ... OWNER TO`; `create_slot=false` if a plan slot matches slotname else true), skips compatible existing objects idempotently and fails closed on mismatches/temporary slots/missing target objects. `--check`/`--dry-run` write nothing (dry-run prints masked SQL), `--report-json` writes atomic mode-0600 status/count report. Still requires operator secrets file, target `wal_level=logical`/roles/DBs/tables, publisher-side old subscription/slot cleanup and subscriber resync; does not wait for initial sync/worker health. Live-validated native PG18.7 target+source (W202) and pgrust 0.4 target with native PG18.7 publisher (W211; slots + subscription + initial sync + streamed row + idempotent rerun), 102 offline tests. |
| `scripts/ops/cleanup_replication_plan.sh` (W233) | Safe post-cutover cleanup of the same W191 redacted mode-0600 plan (`format=pgrust-migration-replication-plan-v1`): strictly validates plan (same parser/identifier rules as apply), then only with explicit scope (`--drop-slots`, `--drop-subscriptions`, or `--mode slots|subscriptions|all`) + `--apply` + `--confirm-cutover` drops plan target subscriptions (enabled idle subscription is disabled first) and publisher slots (plan slots plus subscription `slotname`s, deduplicated; rechecks for DROP SUBSCRIPTION auto-removed slot) on explicitly selected `--source-*`/`--target-*` (or libpq env/PGPASSFILE/`PGSSLMODE=verify-full`/`PGSSLROOTCERT`; `-w`, no argv passwords/conninfo) clusters. Fail-closed preflight before mutation: existing target subscriptions must match plan attributes (enabled may be true/false), missing target DB fails closed, missing subscriptions/slots skip idempotently; active subscriptions/workers/active DB transactions or active publisher slots/wal senders are refused without termination; optional `--wait-timeout SECONDS` (0-86400) polls bounded (0.2s) before mutation; runtime temporary/mismatched slots refused. `--check`/`--dry-run` (also default without `--apply`) print no-connection/no-write validation or SQL plan; `--report-json FILE` atomic 0600 status/count/per-object/errors report (no secrets); post-mutation verification fails closed. Does **not** resync subscribers, drop publications/target slots/WAL archives, terminate backends, or perform cutover; live-validated native PG18.7 TLS/SCRAM small fixture (W233; apply -> active negatives -> simulated cutover disable -> cleanup -> idempotent rerun) and pgrust 0.4 TLS/SCRAM target with native PG18.7 TLS/SCRAM publisher (W240; same flow, pgrust catalogs/DROP auto-slot compatible, no script change) and 136 offline tests; pgrust-target cleanup closed. |
| `scripts/ops/cutover_drill.sh` (W205) | Experimental small-scale cutover drill orchestrating `logical_upgrade.sh`/`native_pg_migrate.sh` (never reimplements dump/restore): validates source/target flavors, runs migration `--dry-run --extension-preflight --require-quiesced`, verifies no active source writers, snapshots source tables/checksums/sequences/extensions, migrates, independently verifies target, proves source unchanged/serviceable, simulates app writes on target (`--switch-sql`/`--rollback-probe-sql`), writes JSON/Markdown evidence with RTO/RPO/downtime (`production_supported=false`). `--simulate-verification-failure` exercises fail-closed rollback; `--dry-run` creates no target/work/evidence. W211 adds `--convert-columnar-to-heap` forwarding to `native_pg_migrate.sh` for `--target-mode native` (usage error for pgrust target; report field `convert_columnar_to_heap`) and `extensions_preflight_missing` in refusal messages. Offline `scripts/ops/test_cutover_drill.sh` 23 cases. Live W205: native PG18.7 -> pgrust 0.4 clean cutover PASS (rto 5s, 4 tables/checksums, 1 sequence, 3 extensions, switch write visible on target, source unchanged, rollback_ready=1) plus unsupported-extension/active-writer/rollback negatives. Live W211: pgrust 0.4 -> native PG18.7 clean cutover PASS with heap+`pgrcolumnar` fixture (`--convert-columnar-to-heap`, 5 tables/checksums, events converted to heap, rto 5s, target write visible, source unchanged/rollback_ready=1) plus columnar-without-convert, active-writer and simulated-verification-failure negatives. |
| `scripts/ops/backup_logical.sh` (W3) | Daily per-database logical backup with `.sha256`/`.meta`; used for pre-upgrade backups. |
| `scripts/ops/wal_archive_crypt.sh` (W210) | Passphrase-encrypted WAL archive `push`/`fetch`/`verify` with verified local immutable 0444 offsite objects and manifests; used for encrypted PITR archives (does not replace pre-upgrade logical backups or provide KMS/key rotation/cloud WORM). |
| `scripts/ops/restore_drill.sh` (W3) | Disposable PG18 restore drill proving a custom-format dump restores and verifies. |
| `scripts/ops/pitr_drill.sh` (W3) | Native PG18 PITR drill; pgrust source path is gated/experimental and not production evidence. |
| Official PG18 `pg_dump`, `pg_restore`, `psql`, `pg_dumpall` | Dump/restore/query/globals. pgrust tarballs do not ship `pg_dump`/`pg_restore`. |

## 2. Maintenance window and downtime drivers

Open a change ticket naming the operator, reviewer/approver, rollback decision
owner, window (UTC), freeze start, rollback deadline, and communication
contacts. Choose a window long enough to complete dump + restore + verification
+ application smoke and still leave time for rollback.

There are no universal fixed timing numbers; measure them in a rehearsal on a
copy of equivalent size. The main downtime drivers are:

| Driver | Why it takes time / how to bound it |
|---|---|
| Write freeze / session drain | Long transactions, DDL migrations, cron/background workers must stop. Wait for open transactions; freeze writes before the final dump so post-dump changes cannot be lost at cutover. |
| Logical dump | One official `pg_dump -Fc` per database, single process; reads all rows (including `pgrcolumnar` tables) over the wire. Bound by source size, table/column count, I/O, CPU for compression, and network path. Dumps of multiple databases are separate snapshots and not cross-database atomic. |
| Restore | `pg_restore --exit-on-error` re-creates schema, data, indexes, extensions; target `pgrcolumnar` tables ingest/compact; bounded by target disk speed, WAL/fsync, index builds, and single-process restore. Allocate ample free space on the target. |
| Automatic verification | Row counts for every user table on source and target; deterministic MD5 checksums (`md5(string_agg(md5(t::text), ...))` sorts all rows) for every table by default. This can dominate large databases. Use `--checksum-row-limit N` or `--no-checksums` plus bounded `--verify-sql`/`--expect-*` assertions if the full checksum exceeds the window (row counts still run). |
| Temporary new server start/stop | pgrust startup, catalog/columnar prewarm, graceful shutdown (`--stop-timeout`, default 90s). Watch logs for errors. |
| Configuration/auth/globals | `logical_upgrade.sh` defaults to restore with `--no-owner --no-privileges --no-tablespaces` and temporary trust auth; pass `--globals --metadata` to restore/verify roles, database owners/ACLs/comments/settings and object owners/privileges/comments/publications (W177). W191: pass `--tablespace-map OLD=NEW --tablespace-dir NEW=ABS_DIR` (repeated) to explicitly migrate non-default tablespaces, or `--slot-mode/--subscription-mode manifest --replication-plan FILE` to record slots/subscriptions (0600, conninfo redacted) for manual recreate; otherwise they fail closed before dump/target writes. Production `pg_hba.conf`, `postgresql.conf`, target TLS files, tablespace paths, slot/subscription credentials, and role password policy/rotation remain manual cutover work; source-side TLS/SCRAM (`PGSSLMODE=verify-full`/`PGSSLROOTCERT`/`PGPASSFILE`) migration, cutover drill, and apply-plan validation are covered by W228 small-scale loopback evidence; W232 closes the W228 follow-ups for a pgrust 0.4 TLS/SCRAM apply target (outbound TLS subscription to a native PG18.7 TLS/SCRAM publisher) and a pgrust 0.4 TLS/SCRAM encrypted-backup/PITR source, while target temporary server remains private-socket trust auth. |
| Cutover and clients | Stop new/old appropriately, swap service config/data dir/port/DNS/connection strings/poolers, restart clients, warm caches, run smoke tests. |
| Rollback window | Keep old data dir, old binary/share, dumps, and verification output until the application has run cleanly for the agreed observation period. |

## 3. Pre-upgrade record and backup

### 3.1 Record baseline

As the service user (or with credentials), record in the change ticket:

```sql
SELECT version();
SHOW server_version_num;
SHOW data_checksums;
SELECT extname, extversion FROM pg_extension ORDER BY 1;
SELECT c.relnamespace::regnamespace AS schema, c.relname, am.amname
FROM pg_class c JOIN pg_am am ON am.oid = c.relam
WHERE c.relkind IN ('r','p') AND am.amname = 'pgrcolumnar'
ORDER BY 1, 2;
SELECT datname, pg_encoding_to_char(encoding) FROM pg_database ORDER BY 1;
SELECT count(*) AS non_builtin_roles FROM pg_roles WHERE oid >= 16384;
SELECT count(*) AS user_tablespaces FROM pg_tablespace WHERE oid >= 16384;
SELECT count(*) AS replication_slots FROM pg_replication_slots;
SELECT count(*) AS subscriptions FROM pg_subscription;
SELECT count(*) AS publications FROM pg_publication;
```

Also record:

- `postgres --version`, `postgres -V`, `initdb --version` (old binaries), binary
  paths/checksums, share tree path and tree checksum;
- `postgresql.conf`, `postgresql.auto.conf`, `pg_hba.conf`, `pg_ident.conf`,
  external extension/config files (paths and digests);
- service manager/supervisor configuration, port/listen/socket settings, jobs,
  cron/pg_cron schedules, external consumers;
- old/new binary paths (`--current-pgrust-bin`, `--new-pgrust-bin`) and
  rollback artifact locations.

### 3.2 Take and verify backups

1. Quiesce writes where possible; schedule the final backup close to freeze.
2. Dump every database with official PG18 client tools. For example per
   database using W3 `backup_logical.sh`:

   ```bash
   export PG_BIN=/usr/lib/postgresql/18/bin
   export PGHOST=db-primary.example.internal PGPORT=5432 PGUSER=pgrust_backup
   export PGPASSFILE=/etc/pgrust-backup/pgpass   # mode 0600
   scripts/ops/backup_logical.sh \
     --pg-bin "$PG_BIN" --db appdb \
     --output-dir /var/backups/pgrust/logical \
     --compress gzip:6 --keep 14
   ```

   Or let `logical_upgrade.sh` create its own per-DB custom dumps in
   `--dump-dir` (see Section 5). Either way, verify `.sha256` files and copy
   the encrypted set offsite.
3. Dump globals/roles separately (not included in per-database dumps):

   ```bash
   umask 077
   "$PG_BIN/pg_dumpall" -w -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" \
     --globals-only -f "/var/backups/pgrust/globals_$(date -u +%Y%m%dT%H%M%SZ).sql"
   ```

   Protect/encrypt globals like dumps; never put passwords in argv or tickets.
   `logical_upgrade.sh`/`native_pg_migrate.sh` can also produce this file
   with `--globals` (mode 0600, never printed; W177); treat any globals SQL as
   secret material in tickets/evidence.
4. For rollback safety, take a **stopped** data-directory copy when practical:
   stop the server gracefully (`SIGINT`/`SIGTERM` or service manager; pgrust has
   no `pg_ctl`), copy the entire data directory plus configuration to a new
   path, record checksums, and keep the old binary/share tree with it. Do not
   rely on a live snapshot being crash-consistent.
5. Verify the backup with a restore drill into a disposable PG18 target
   (`scripts/ops/restore_drill.sh --dump FILE --require-checksum --table ...
   --expect-rows ... --verify-sql ...`). Record measured restore RTO and any
   failed assertions. For pgrust/columnar data, also rehearse the target
   restore path (`logical_upgrade.sh --dry-run`, then a disposable full run).
6. For `v0.3` → `v0.4` columnar data: pgrust v0.3.1 shipped only `postgres`
   (no `initdb`/`psql`/`pg_dump`). Start the v0.3.1 server on an official PG18
   initdb cluster/share and use official PG18 `pg_dump`/`pg_restore` via
   `logical_upgrade.sh` (or per-database equivalents). W173 live-validated this
   path for ordinary data and a v0.3 `pgrcolumnar` table into a fresh v0.4
   target (new v0.4 `pgrc_*` columnar layout; counts/checksums/sequences/
   views matched). Do **not** start v0.4 in place on a v0.3 columnar data
   directory: it starts and reads ordinary tables, but v0.3 columnar
   reads/INSERT/UPDATE/DELETE are refused with SQLSTATE `0A000` (`V1_MAGIC`)
   and `pg_checksums --check` refuses the old file read-only. Keep the v0.3.1
   binary and a clean stopped snapshot for rollback and rehearse every
   columnar table.

## 4. Preflight gate

Run the read-only preflight tool before any upgrade/rehearsal. It never mutates
the data directory or database. Example:

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export NEW_PGRUST_BIN=/opt/pgrust-new/bin
export OLD_PGRUST_BIN=/opt/pgrust/bin
export PGDATA=/var/lib/pgrust
export PGHOST=db-primary.example.internal PGPORT=5432 PGUSER=pgrust_backup
export PGPASSFILE=/etc/pgrust-backup/pgpass

mkdir -p /var/backups/pgrust/preflight
scripts/ops/preflight_upgrade.sh \
  --data-dir "$PGDATA" \
  --pgrust-bin "$NEW_PGRUST_BIN" \
  --current-pgrust-bin "$OLD_PGRUST_BIN" \
  --pg-bin "$PG_BIN" \
  --pg-controldata "$NEW_PGRUST_BIN/pg_controldata" \
  --target-dir /var/lib \
  --target-dir /var/backups/pgrust/upgrade \
  --host "$PGHOST" --port "$PGPORT" --user "$PGUSER" --db postgres \
  --scan-v03-columnar \
  --json > "/var/backups/pgrust/preflight/$(date -u +%Y%m%dT%H%M%SZ).json"
```

Notes and interpretation:

- `--share-dir` is optional if `share/` is beside the binary (`bin/share` or
  `bin/../share` depending on layout); `--extension-dir` overrides extension
  control discovery. Pass `--password-file` instead of putting a password in
  argv if needed. As the service user you may omit online connection options
  and use a local Unix socket. The example `--target-dir` values check free
  space on the parent/new-datadir filesystem and the dump-destination
  filesystem; adjust them to your host layout.
- Exit codes: `0` no `FAIL` (warnings allowed unless `--strict`), `1` at least
  one `FAIL` (or warnings with `--strict`), `2` usage error. The report has
  `PASS`/`WARN`/`FAIL` lines (human) or one JSON document with `summary`,
  `metadata`, and `checks`.
- Checks include: pgrust `postgres --version`/`-V`/`initdb --version` and
  PostgreSQL 18.6 compatibility; official PG18 `pg_dump`/`pg_restore`/`psql`
  major versions (`pg_dumpall` optional warning); `PG_VERSION` major 18;
  `global/pg_control` fields (`pg_control_version=1800`,
  `catalog_version_no=202506291`, geometry, WAL segment size,
  `data_checksum_version=1`/warning if 0) and read-only CRC validation
  (`datadir.control_crc` PASS/FAIL via `--pg-controldata`/`PG_CONTROLDATA`,
  auto-detected beside `--pgrust-bin`/`--current-pgrust-bin`/`--pg-bin`, or
  the built-in CRC32C probe; `datadir.controldata_tool` is PASS when the tool
  runs cleanly, WARN when no tool was found and the built-in probe was used,
  or FAIL for an explicit missing/incompatible tool or tool warnings);
  `PGRUST_FORMAT` marker validation
  (`datadir.pgrust_format`: PASS for the current tuple, FAIL for
  malformed/newer/older/mismatched markers, WARN for the legacy absent-marker
  baseline); data directory layout/permissions;
  running/stale `postmaster.pid` warning; disk free space on data dir and
  `--target-dir`s; optional `--scan-v03-columnar` read-only main-fork magic
  scan; and when psql is reachable: server version/flavor, data_directory
  identity, recovery state, checksums, database encodings, roles/tablespaces/
  slots, non-UTF8 databases, installed extension versions vs target share
  `default_version`, and `pgrcolumnar` tables across connectable databases.
- **Gate:** resolve every `FAIL` before proceeding. Review each `WARN` and
  record why it is acceptable or remediate it. Typical accepted warnings:
  `--current-pgrust-bin`/target not provided in an offline check, data dir
  mode not `0700` during a read-only inspection, no server reachable for
  online checks, non-builtin roles/tablespaces/slots that must be recreated
  manually, non-UTF8 databases needing conversion rehearsal, extension
  versions differing from target defaults, running service that must be
  stopped before cutover/in-place swap, `v0.3` columnar segments requiring
  dump/restore, free space below the default 1024 MiB threshold (increase
  space or choose another target filesystem), or `datadir.controldata_tool`
  WARN when no `pg_controldata` binary is available and the built-in CRC32C
  probe was used (prefer passing `--pg-controldata`/`--pgrust-bin` with the
  shipped tool so the WAL-segment/marker cross-check also runs; `--strict`
  fails on this WARN). A control-file CRC mismatch is always FAIL.
- Known limits: `pg_waldump` (`bin/pg_waldump` in release tarballs since
  W120; WAL inspection is read-only) works on pgrust WAL with bounded reads
  (`--limit`/`--end`) and, since W124, stops cleanly (exit 0) on an unbounded
  to-end read when the remaining requested range is the all-zero WAL tail left
  by clean shutdown; nonzero trailing bytes or corrupt records still exit 1
  with the PG18 error. Official PostgreSQL 18.7 `pg_waldump` exits 1 at a
  stock cluster's zeroed tail, so this clean-tail exit is a pgrust difference
  (bounded reads remain byte-compatible); a pgrust/native WAL cross-check drill
  is still open. The packaged `pg_checksums` CLI (`bin/pg_checksums` in release
  tarballs) can verify or toggle data page checksums offline on a shut-down
  cluster; it is reported by preflight for availability/version only (not run
  by preflight/upgrade scripts). Live Linux pgrust validation (W124) passed
  `pg_checksums --check` on a fresh `initdb` cluster (950 files/2875 blocks/
  0 bad/checksum version 1) and on a heap + index + `pgrcolumnar` table cluster
  after DML/`pgrc_flush`/clean shutdown (960 files/2884 blocks/0 bad), with
  `--verbose` showing no `pgrc_*` paths and a disable/enable round-trip on a
  copy leaving all 10 `pgrc_*` files SHA-256-identical. W135 extended
  `pg_checksums --check` to validate pgrcolumnar directories read-only
  (CURRENT/manifest/part/sections/sidecar/bankstats/stats-run/runrev/rowid/
  segext CRCs and structure via `pgrc_format`), report `Columnar files
  scanned` / `Columnar files skipped` / `Bad columnar files`, skip only
  recognized staging or unrecognized auxiliary files without completed CRCs,
  and refuse v0.3 `V1_MAGIC` main-fork files explicitly (v0.3 requires
  dump/restore); `--enable`/`--disable` still leave columnar files untouched.
  W135 live validation on the W128 Linux arm64 artifact passed fresh (950
  files/2875 blocks/0 bad) and a heap+index+`pgrcolumnar`
  DML/update/delete/`pgrc_flush`x2/`pgrc_compact('concat')` + by-reference
  archive-table cluster (982 files/2903 blocks, 34 columnar files scanned,
  0 skipped, 0 bad pages, 0 bad columnar; verbose 34 verified, progress
  22/22 MB); corrupting one part byte or one manifest byte on copies exited 1
  with the file path and `failed integrity check` (`Bad columnar files: 1`);
  a v0.3 `V1_MAGIC` copy exited 1 with the explicit v0.3 message; a
  disable/enable copy round-trip rewrote 0 blocks with all 34 `pgrc_*` files
  SHA-256-identical. W144 added `--pgrc-archive=DIR` / `--pgrc-spool=DIR`
  (repeatable, `--check` only) plus automatic `PGDATA/pg_pgrc_spool` scanning;
  live validation on the W128 Linux arm64 artifact with a `sorted_by`/
  `sort_runs=on` table (16 parts + `pgrc_compact(...,'runpass')`, test knob
  `PGRUST_PGRC_TEST_RUN=target=100`) and by-reference archive table produced
  91 columnar files (including `srun-47-0.pgrcr`, `runrev-49.pgrcv`, stats
  sidecars; no `sections-*.pgrcx` emitted live), 7 archived `.pgrc` parts and
  7 live spool entries: default `--check` PASS (994 files/2915 blocks/91
  columnar/0 bad), `--check --verbose --pgrc-archive` PASS (7 archive files
  verified), `--check --progress --pgrc-archive` 22/22 MB, live spool copy
  7/7 verified; corrupt/truncated archive part and corrupt spool entry each
  exited 1 with path + error (`Bad columnar archive files: 1`); enable/disable
  with `--pgrc-archive` rejected; disable/enable copy left 91 `pgrc_*` and
  archive files SHA-256-identical. Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w144-pgchecksums/`. Remaining:
  no repair, no full column decode, no streaming, no standalone archive→manifest
  binding, no missing-entry inference without WAL scan. `--offline`
  skips all SQL checks; the v0.3 magic scan is opt-in, reads `base/*` only
  (default tablespace) and can be slow on large clusters. Archive the JSON
  report with the change ticket. The preflight `--pg-controldata` integration
  and built-in CRC32C probe are locally tested on synthetic fixtures; W120
  also ran preflight on a live Linux pgrust data directory with packaged
  `pg_checksums`/`pg_waldump` auto-detected as PASS availability/version
  (exit 0, warnings only; the W109 artifact lacked `pg_controldata`, so the
  built-in probe recorded its WARN). The hosted release-tag workflow remains
  unexecuted.
- Live validation: a disposable pgrust 0.4-beta run on macOS confirmed online
  and offline PASS/WARN/FAIL plus JSON output, and an offline preflight left
  the stopped data directory byte-, size-, and mtime-identical; see
  `docs/production/upgrade-live-results.md` for exact commands and results.
  W174 extended this live to a native PostgreSQL 18.7 data directory/cluster
  on Linux arm64 Docker: online preflight `PASS 36 / WARN 7 / FAIL 0`
  (`online.flavor` native-or-unknown PASS, missing `PGRUST_FORMAT` marker
  WARN, server version 18.7 vs 18.6 baseline WARN, LATIN1 DB and roles WARN),
  offline `PASS 30 / WARN 3 / FAIL 0` with the stopped data directory
  path/size/mode/mtime/SHA-256 manifest byte-identical before/after runs and
  metadata `pgrust_format_status=legacy-absent`.

## 5. Choose the upgrade path

- **In-place binary swap (format tuple unchanged):** go to Section 6. This is
  valid only for same-format patch/minor releases (or a rebuild), verified by
  release notes + preflight constants. It is **not** valid for `v0.3` → `v0.4`
  columnar or any catalog/control/WAL/columnar format bump. W173 live-validated
  same-format swap between two v0.4 builds (commits `f1f6ea6c2e` and
  `43a5936828`, build IDs `f1f6ea6`/`43a5936`): identical 162-byte
  `PGRUST_FORMAT`, ordinary + v0.4 columnar data and a B-written row survived
  A→B→A.
- **Logical dump/restore:** go to Section 7. Required for any format change,
  `v0.3` → `v0.4` columnar (v0.3.1 server + official PG18 `pg_dump`, verified
  W173), native PG18 ↔ pgrust migration in production, or whenever format
  compatibility is uncertain.
- **Never** run native `pg_upgrade`.

## 6. In-place binary swap (same format only)

Use only after Section 3 backups and Section 4 preflight, and only when the
release notes and preflight show all format identifiers unchanged.

1. Drain/stop clients and jobs; freeze writes.
2. Stop the old server gracefully:
   `sudo systemctl stop pgrust` (or `kill -INT <postmaster pid>`). Verify
   process/socket are gone; do not `kill -9` and do not start a second server on
   the same data dir/port (`docs/runbooks/operations.md` §8).
3. Preserve the stopped data directory copy and the old binary/share tree
   (for example `/opt/pgrust-old` plus a data-dir copy with checksums).
4. Install the new release tree alongside/at `/opt/pgrust`; keep the old tree
   for rollback. Verify `new/bin/postgres --version`, `postgres -V`,
   `initdb --version`, and `share/` presence before starting.
5. Review release notes for new/removed GUCs or extension `default_version`
   changes; reconcile `postgresql.conf`/`postgresql.auto.conf`.
6. Start the new binary under systemd/supervisor with baseline settings
   (`RUST_MIN_STACK=33554432`, stack limit 65520 KiB, `io_method=sync`,
   `max_stack_depth=60000`). Watch logs and run Section 10 post-upgrade checks.
7. On failure before writing new-format state, roll back per Section 9.1
   (stop new, restore old binary/share, start old on same data dir). If there
   is any doubt about new-format state, restore the pre-upgrade snapshot into
   a new directory instead.

## 7. Logical dump/restore upgrade

### 7.1 Prepare and rehearse

1. Run the full procedure on a disposable copy/test instance first with the
   same release binaries and tools. Measure dump, restore, verification, and
   cutover times and free-space needs; record actual RTO/RPO in the ticket.
2. Ensure the target filesystem has space for dumps + a full restored cluster
   + WAL + verification overhead. Pre-create the parent directory of
   `--new-datadir` and `--dump-dir` owned by the service user (mode `0700`).
   `--new-datadir` must not exist or must be an empty directory (a non-empty
   directory is refused). The script never deletes it.
3. Pick a free `--new-port` that is not `5432` and not the source port (default
   `55434`). The temporary target listens on a private Unix socket only
   (`listen_addresses=''`).
4. Prepare production configuration/auth files for cutover
   (`postgresql.conf`, `pg_hba.conf`, TLS/auth material) and the globals SQL
   file. The script does **not** install these.
5. Confirm formats/versions:
   - source server must be PostgreSQL 18 compatible (pgrust 0.4 or native
     PG18; `logical_upgrade.sh` checks `server_version_num` and refuses other
     majors);
   - official PG18 `pg_dump`, `pg_restore`, `psql`;
   - target pgrust `postgres`/`initdb` with PostgreSQL 18.6 compatibility and
     `share/` tree; the script targets pgrust only and rejects native PG18
     binaries as `--new-pgrust-bin` (native PG18 as a restore target requires a
     separate manual path/columnar decision and is not handled by
     `logical_upgrade.sh`);
   - for pgrust `pgrcolumnar` tables: rehearse that official PG18 `pg_dump`
     can dump the source columnar tables and `pg_restore` restores them into
     the target pgrust (`CREATE ACCESS METHOD pgrcolumnar` is user-defined and
     dumped by PG18 `pg_dump`; target pgrust recognizes it by name). If any
     object is unsupported, follow the release export path/documented gap
     before the window;
   - for `v0.3` columnar tables: run `logical_upgrade.sh` against the live
     v0.3.1 server with official PG18 `pg_dump`/`pg_restore` (v0.3.1 shipped
     only `postgres`, no `pg_dump`). W173 verified v0.3 `pgrcolumnar` tables
     restore into the new v0.4 format (row counts/checksums/values); in-place
     v0.4 reads/DML on v0.3 columnar files are refused `0A000`, so never
     binary-swap a columnar-bearing v0.3 data directory.
   - for native PG18 non-UTF8 databases: pgrust accepts UTF8 only; target
     databases are created UTF8 from `template0`. `logical_upgrade.sh`
     refuses non-UTF8 source databases before dumping or writing the target
     (also in `--dry-run`); convert them to UTF8 first (for example
     `CREATE DATABASE ... TEMPLATE template0 ENCODING 'UTF8'` and load
     `pg_dump -E UTF8` output, then verify) and rerun into a fresh target.
     Do not rely on implicit pg_dump transcoding (W174 showed checksum
     verification compares server-encoding bytes and catches the mismatch
     only after expensive work).
6. Credentials and TLS/SCRAM source auth: prefer `PGPASSFILE` (mode `0600`)
   or `--password-file` over `PGPASSWORD` in shell history/wrappers. Never pass
   passwords on the command line that is logged or stored in the ticket; the
   script never prints them. For a TLS/SCRAM source, export standard libpq
   environment for the source tools (and the script invocations below):

   ```bash
   export PGPASSFILE=/etc/pgrust-backup/pgpass      # mode 0600
   export PGSSLMODE=verify-full
   export PGSSLROOTCERT=/etc/pgrust/ssl/source-ca.crt
   export PGUSER=pgrust_upgrade
   export PGHOST=db-primary.internal PGPORT=5432
   ```

   `logical_upgrade.sh`, `native_pg_migrate.sh`, and `cutover_drill.sh` pass
   `PGSSLMODE`/`PGSSLROOTCERT`/`PGPASSFILE` through to official `psql`,
   `pg_dump`, and `pg_dumpall`; they never force `sslmode` or place passwords
   in argv/logs/dumps. W228 live-validated native PG18.7 TLS/SCRAM source ->
   pgrust 0.4 and pgrust 0.4 TLS/SCRAM source -> native PG18.7 targets (both
   direct scripts and `cutover_drill.sh`) with `verify-full`, TLSv1.3, SCRAM
   password hashes, `--globals --metadata --test-role-login`, and fail-closed
   wrong-CA/wrong-password/`sslmode=disable` negatives. The temporary target
   server is still trust auth on a private `0700` Unix socket only (not a TLS
   listener); the temporary target server process is started with
   `PGPASSWORD`/`PGPASSFILE` unset. W228 live evidence used a single
   `--network none` loopback container; production target `pg_hba.conf`/TLS
   installation, DNS/service switch, multi-host networking, large scale,
   x86_64, and hosted CI remain manual/unverified. W232 additionally
   live-validated pgrust 0.4 as a TLS/SCRAM source for `basebackup_crypt.sh`,
   `wal_archive_crypt.sh`, and gated experimental `pitr_encrypted_cadence.sh`
   over loopback `verify-full` (see `docs/runbooks/backup-restore-pitr.md`
   §5.1.2/§5.1.3); restored targets remain private-socket trust auth.

### 7.2 Dry run

Set paths and run `--dry-run` first. It validates arguments, tools, target
safety (empty/non-overlapping new dir), stack limit, source connection/version,
and database access; it creates no files, dumps, or servers.

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export NEW_PGRUST_BIN=/opt/pgrust-new/bin
export PGPASSFILE=/etc/pgrust-backup/pgpass
TS=$(date -u +%Y%m%dT%H%M%SZ)
NEW_DATADIR=/var/lib/pgrust-new
DUMP_DIR=/var/backups/pgrust/upgrade/$TS

scripts/ops/logical_upgrade.sh \
  --pg-bin "$PG_BIN" \
  --new-pgrust-bin "$NEW_PGRUST_BIN" \
  --host db-primary.example.internal --port 5432 --user pgrust_upgrade \
  --db appdb \
  --source-datadir /var/lib/pgrust \
  --new-datadir "$NEW_DATADIR" \
  --dump-dir "$DUMP_DIR" \
  --new-port 55434 \
  --checksum-row-limit 0 \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --expect-checksum public.my_table=0123456789abcdef0123456789abcdef \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table" \
  --dry-run
```

Notes:

- `--share-dir` is optional if `share/` is found beside
  `--new-pgrust-bin`; otherwise pass it (or `PGRUST_PGSHAREDIR`).
- Use `--db appdb --db otherdb` (repeatable) or `--all-databases` for multiple
  databases. `--all-databases` requires a connection to source database
  `postgres` and dumps every connectable non-template database. Each database
  is dumped in its own snapshot; cross-database consistency is not atomic.
- `--target-db NAME` is only valid with a single `--db`; by default target
  databases use the source names. A source database named `postgres` is
  restored into the fresh cluster's existing `postgres` database.
- `--expect-rows`, `--expect-checksum`, and `--verify-sql` apply to each
  upgraded database; they are intended for single-database runs.
- Use `--no-checksums` or `--checksum-row-limit N` only when full checksums
  exceed the window or fail on unsupported table types; row counts, table
  lists, pgrcolumnar lists, extension checks, and custom assertions still run.
  Record why checksums were limited.

### 7.3 Execute

Run the same command without `--dry-run` (add `--compress gzip:6`/`zstd:3` if
desired and supported by PG18 `pg_dump`; add `--keep` to retain temporary run
logs/socket for inspection). The script performs:

1. **Dump source:** one `pg_dump -Fc` per database into `--dump-dir` as
   `<db>_<UTC>.dump` (mode `0600` under `umask 077`) via a partial temp file,
   computes/self-verifies SHA-256, moves into place, writes `.sha256`
   (`<hex>  <basename>`) and `.meta` (source db/version, pg_dump version,
   timestamps, size, SHA-256; no password). Existing dumps are never
   overwritten or deleted; partial temp files are cleaned on failure.
2. **Initialize new cluster:** pgrust `initdb -n -D <new-datadir> --no-locale
   --encoding=UTF8 -U <superuser> -A trust --data-checksums
   --no-instructions`. Checksums and UTF8 are enforced; temporary trust auth
   is for the private socket only. `-n` leaves the target in place on failure
   for inspection.
3. **Start temporary target:** pgrust `postgres` on the new data directory,
   private Unix socket directory under its temp run dir, `--new-port`,
   `listen_addresses=''`, `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
   `io_method=sync`, `max_stack_depth=60000`. Verifies `version()` reports
   pgrust 18.6, `data_checksums=on`, and `data_directory` matches the new dir.
4. **Restore:** creates each target database as UTF8 from `template0`
   (except reusing fresh `postgres` for source `postgres`), re-verifies dump
   checksum and archive readability, runs `pg_restore --exit-on-error
   --no-owner --no-privileges --no-tablespaces` against the private socket.
5. **Verify:** per database checks target encoding is UTF8; compares table
   lists and all ordinary/partitioned table row counts source vs target;
   compares deterministic MD5 checksums (`SELECT md5(coalesce(string_agg(
   md5(t::text), '' ORDER BY md5(t::text)), '')) FROM <table> AS t`) for each
   table within the row limit; compares `pgrcolumnar` table lists; compares
   extension names and versions (allowing a target version change only when
   it equals the target share `default_version`, reported as an extension
   upgrade); runs `--table`/`--expect-*`/`--verify-sql` assertions.
6. **Stop and retain:** stops the temporary server gracefully; scans its log
   for genuine `ERROR:`/`FATAL:`/`PANIC:` severity lines (excluding the normal
   shutdown `terminating connection due to administrator command`) and warns if
   found (use `--keep` to preserve logs for inspection); prints
   `LOGICAL_UPGRADE_OK ...`, the new data directory, dump directory, and
   manual cutover instructions. It **never** switches over traffic and never
   deletes the old or new data directory. Unless `--keep`, it removes only its
   own temp run directory/logs/socket. Dumps, `.sha256`, `.meta`, and the new
   data directory remain.

Failure behavior: non-zero exit means the upgrade is incomplete. The old data
directory and old binaries are untouched; dumps already written remain; the
new data directory is left for inspection; temporary server is stopped and
the script's own temp files are cleaned (use `--keep` on retry for logs). Do
not delete the old data dir. Fix the cause, then rerun into a fresh empty
`--new-datadir` (or inspect/clean the failed target manually after preserving
logs), keeping old dumps if useful. Tail of `pg_restore`/server logs is printed
on failure.

### 7.4 Restore globals and metadata

`logical_upgrade.sh` and `native_pg_migrate.sh` can migrate roles/globals and
per-database metadata automatically (W177 live-validated):

- `--globals` dumps official PG18 `pg_dumpall --globals-only` to
  `--dump-dir/globals_<UTC>.sql` (plus `.sha256`/`.meta`, mode `0600`), restores
  it into the fresh target before databases, and skips only the target
  bootstrap superuser's `CREATE/ALTER ROLE ... WITH` statements. Roles, role
  settings (e.g. `statement_timeout`), comments and memberships are verified.
  Never print/cat globals SQL (it contains role password hashes); review role
  attributes/password policy/rotation separately and encrypt the dump file.
- `--metadata` (requires `--globals`) restores without `--no-owner
  --no-privileges`, then applies and verifies database owner/ACL/comment/
  database-level settings (`ALTER DATABASE SET` from `pg_db_role_setting`) and
  verifies schema/table/view/sequence/function owners, privileges, table/
  column/schema comments and publications. Without `--metadata` restore keeps
  `--no-owner --no-privileges` and prints an explicit warning that those
  items were not migrated.

If a source/preflight shows items outside this support, handle them manually:

- W191 explicit handling (both scripts, fail-closed defaults): non-default
  source tablespaces are refused before any dump/target write unless every
  one is mapped with `--tablespace-map OLD=NEW --tablespace-dir NEW=ABS_DIR`
  (repeatable; every map needs a dir and vice versa; duplicate/unknown maps,
  relative/symlink/non-empty/unsafe/overlapping dirs are refused before
  writes). Mapped runs create target tablespaces on the fresh target (owner
  from source; non-bootstrap owners require `--globals`), rewrite source DDL
  to target names, never replay source tablespace paths (`pg_dumpall
  --roles-only`), and verify database-default plus every relation/index/
  partition placement and tablespace owner. Replication slots/subscriptions
  are refused by default; `--slot-mode manifest` /
  `--subscription-mode manifest` with `--replication-plan FILE` writes a new
  mode-`0600` non-secret manual-recreate plan (conninfo `REDACTED`, never
  selected/logged; plan never overwritten, not created on `--dry-run`) and
  proceeds — slots/subscriptions are never auto-copied (`pg_dump
  --no-subscriptions`; target verified slots/subscriptions = 0), slot LSN
  state resets and subscribers must resync/recreate manually after cutover
  (subscriptions carry credentials that dumps omit);
- W202/W224 semi-automatic plan apply (after target is started and reachable):
  `scripts/ops/apply_replication_plan.sh --plan FILE --conninfo-file FILE`
  (plus target connection/user and `--pg-bin`/`--target-psql`; passwords via
  libpq env/PGPASSFILE/pgpass, never argv; the target connection honors
  `PGSSLMODE=verify-full`/`PGSSLROOTCERT=CA` and `psql` runs with `-w` so it
  never prompts; W228 live-validated TLS/SCRAM target + TLS/SCRAM publisher
  where the operator conninfo file uses ordinary libpq keywords such as
  `host=localhost port=... user=... password=... sslmode=verify-full
  sslrootcert=/path/ca.crt` separated by spaces in the tab-delimited file,
  with slots/subscription created/synced, idempotent rerun, and wrong
  CA/password/`sslmode=disable` fail-closed negatives; conninfo is passed
  unchanged and never downgraded/printed/logged/reported; note that PostgreSQL
  itself logs a failed `CREATE SUBSCRIPTION` statement under default
  `log_min_error_statement=error`, including the conninfo text, so restrict/
  redact target server logs or use a libpq `passfile=...` conninfo option
  owned by the target server user instead of an inline `password=...` for
  production; W232 live-validated a pgrust 0.4 TLS/SCRAM target with the
  pgrust subscription/outbound apply worker connecting over TLSv1.3 + SCRAM to
  a native PG18.7 TLS/SCRAM publisher, synced with wait/health/lag, streamed
  row, idempotent rerun, 6 fail-closed negatives and no mutations; the W199
  bundled pgrust `psql` predates the W183 client TLS implementation, so
  official PG18 `psql` is used as `--target-psql` over TLS while pgrust `psql`
  is used on local sockets only) validates the plan and mode-0600
  conninfo file, preflights target databases/owner roles/existing objects,
  then recreates planned slots first and subscriptions second idempotently
  (compatible existing objects skipped; mismatches/missing target objects
  fail closed; temporary slots refused). `--check`/`--dry-run` validate and
  print masked SQL/sync settings without writes; `--report-json FILE` writes
  mode-0600 counts/status plus `sync`/`subscription_sync` details
  (`status`, `waited_ms`, worker, table-sync counts, `lag_bytes`) with no
  secrets. W224 adds opt-in health/sync handling, default off for backward
  compatibility: `--wait-sync-timeout SECONDS` (1-86400, 0 default) polls
  each created or idempotently skipped enabled subscription every 0.2s until
  the leader apply worker has a non-empty `pg_stat_subscription.pid` (relid
  IS NULL), all `pg_subscription_rel` states are `r` (zero rows/empty
  publication passes once worker is active), and optional
  `--max-lag-bytes N` target-side receive lag is bounded; timeout or
  missing/unsupported health catalogs/SQL fails closed (exit 1, FAIL report,
  no busy-spin). `--require-worker-healthy` requires `--wait-sync-timeout>0`
  and rejects any plan subscription with `enabled=false` before connecting/
  mutating; without it, disabled plan subscriptions are reported
  `status=disabled` and not waited. `lag_bytes` is best-effort target-side
  `greatest(0, pg_wal_lsn_diff(pg_current_wal_lsn(), coalesce(latest_end_lsn,
  received_lsn)))`, not publisher-side retained WAL/commit lag. This is
  **semi-automatic**: the operator still supplies subscription source
  conninfo in the separate mode-0600/0400 file (never stored in the plan),
  ensures target `wal_level=logical` and existing roles/databases/tables,
  stops/removes old subscriber/slots on the publisher where needed and
  resyncs subscribers (LSN state resets); `--wait-sync-timeout` checks
  readiness/lag at apply time only and is not continuous monitoring.
  Live-validated native PG18.7 and pgrust 0.4 targets arm64 Docker; not
  production cutover certification;
- W233 post-cutover cleanup (after target is promoted/standalone and old
  publisher is being retired; never before cutover):
  `scripts/ops/cleanup_replication_plan.sh --plan FILE --mode all
  --apply --confirm-cutover --wait-timeout 30` with explicit `--target-host/
  --target-port/--target-user` and `--source-host/--source-port/--source-user`
  (same `--pg-bin`/`--*-psql`/socket options; libpq env/`PGPASSFILE`/
  `PGSSLMODE=verify-full`/`PGSSLROOTCERT` apply to both, `psql -w`, no
  argv passwords). Requires explicit `--confirm-cutover`; without `--apply`
  it only prints the masked/no-connection plan (`--check` validates only).
  Preflights all target plan subscriptions (owner/slotname/publications/
  binary/stream must match; enabled idle subscriptions are disabled before
  drop) and publisher slot candidates (plan slots + subscription slotnames)
  before any mutation; refuses active workers/transactions or active
  slots/wal senders unless `--wait-timeout` sees them clear (no termination),
  skips missing objects idempotently, handles `DROP SUBSCRIPTION` auto-dropping
  its publisher slot, verifies deletion, and writes atomic mode-0600
  `--report-json` without conninfo/secrets. Cleanup does not resync
  subscribers, drop publications or target-side slots/WAL archives, or
  delete old data dirs; recreate/resync new subscribers explicitly (for
  example apply a fresh plan with `--wait-sync-timeout`). Note the cleanup
  never reads the apply conninfo file; `DROP SUBSCRIPTION` uses the target
  catalog's stored conninfo to drop its publisher slot when reachable.
  W240 live-validated this cleanup against a pgrust 0.4 TLS/SCRAM target
  (official PG18 `psql` as TLS client, pgrust `pg_subscription`/
  `pg_stat_subscription`/`ALTER SUBSCRIPTION DISABLE`/`DROP SUBSCRIPTION`
  auto-slot drop compatible; no cleanup script change; 136 offline tests).
- restore database-level owners/ACLs/settings/comments from
  `pg_dumpall --globals-only` + manual queries only if `--metadata` was not
  used;
- verify extension versions and run `ALTER EXTENSION UPDATE` only if the
  application/release notes require it and the target default version differs;
- reconfigure `pg_cron`/background worker settings (`pg_cron` 1.6 requires its
  documented preload/config if used; review extension docs).

### 7.5 pgrust 0.4 -> native PostgreSQL 18 (`native_pg_migrate.sh`)

Use `scripts/ops/native_pg_migrate.sh` when exporting a pgrust v0.4 cluster
(ordinary tables, sequences, views, constraints, indexes, FKs, JSON/UTF8,
large objects, compatible extensions) into a brand-new official native
PostgreSQL 18 data directory. It is a logical dump/restore (no native
`pg_upgrade`, no hand-off of a pgrust data directory). Live-validated in
W174/W177 on Linux arm64 Docker `postgres:18` (`18.7` tools/target) with a
W168 pgrust 0.4 arm64 artifact; see
`docs/production/upgrade-live-results.md` W174/W177.

Before the window:

- install official PG18 binaries containing `postgres`, `initdb`, `pg_dump`,
  `pg_restore`, `psql` (and `pg_dumpall` for `--globals`); pgrust tarballs do
  NOT satisfy `--new-pg-bin` and are refused;
- install native extension control/library files for every source extension
  (`pgcrypto`, `hstore`, `uuid-ossp`, ...); unsupported pgrust-only extensions
  fail closed before dump/target creation;
- decide columnar handling (see below), globals (`--globals`), and
  metadata (`--metadata`, requires `--globals`; database owner/ACL/comment/
  settings plus object owners/privileges/comments/publications), and decide
  tablespace/slot/subscription handling (W191): either confirm none exist, map
  every non-default tablespace with `--tablespace-map/--tablespace-dir`, or
  record slots/subscriptions with `--slot-mode/--subscription-mode manifest
  --replication-plan FILE` (defaults refuse them before dump/target writes);
- choose a new/empty `--new-datadir` outside the source data dir and a free
  `--new-port` not 5432 and not the source port; private Unix socket only.

Dry run, then real migration (same arguments without `--dry-run`):

```bash
export NEW_PG_BIN=/usr/lib/postgresql/18/bin
export PGPASSFILE=/etc/pgrust-backup/pgpass
TS=$(date -u +%Y%m%dT%H%M%SZ)

scripts/ops/native_pg_migrate.sh \
  --new-pg-bin "$NEW_PG_BIN" \
  --host db-primary.example.internal --port 5432 --user pgrust_upgrade \
  --db appdb --db analytics \
  --source-datadir /var/lib/pgrust \
  --new-datadir /var/lib/postgresql/18/main-new \
  --dump-dir "/var/backups/pgrust/native-$TS" \
  --new-port 55435 --globals --metadata --dry-run

scripts/ops/native_pg_migrate.sh \
  --new-pg-bin "$NEW_PG_BIN" \
  --host db-primary.example.internal --port 5432 --user pgrust_upgrade \
  --db appdb --db analytics \
  --source-datadir /var/lib/pgrust \
  --new-datadir /var/lib/postgresql/18/main-new \
  --dump-dir "/var/backups/pgrust/native-$TS" \
  --new-port 55435 --globals --metadata --keep
```

Behavior and verification:

1. **Preflight/fail-closed checks (before dump/target writes):** official
   PG18 tool versions and non-pgrust target; target path safety/non-empty/
   symlink/overlap with `--source-datadir`, `PGDATA`, and the connected
   source `data_directory`; source PostgreSQL 18 compatible + UTF8 database
   encodings; source extension availability in the native extension dir;
   `pgrcolumnar` policy; `--globals` requires `pg_dumpall`; `--metadata`
   requires `--globals` (bootstrap target has no source roles yet);
   non-default source tablespaces (`pg_tablespace.oid >= 16384`) must be fully
   mapped (`--tablespace-map/--tablespace-dir`, validated before writes) or
   are refused with names/remediation; replication slots
   (`pg_replication_slots`) and subscriptions (`pg_subscription`, filtered by
   `subdbid = current database`) are refused by default, or recorded into a
   mode-`0600` `--replication-plan` with `--slot-mode/--subscription-mode
   manifest` (conninfo redacted, never auto-copied).
2. **Dump:** one official `pg_dump -Fc` per database into `--dump-dir`
   (`<db>_<UTC>.dump`, mode `0600`) with SHA-256 self-check, `.sha256`,
   `.meta`; existing dumps never overwritten. With `--globals`, official
   `pg_dumpall --globals-only` writes `globals_<UTC>.sql`/`.sha256`/`.meta`
   (mode `0600`; contents/hashes never printed). Without `--globals` a
   warning says roles/globals are not migrated.
3. **Target init/start/restore:** official native `initdb -n ... --no-locale
   --encoding=UTF8 -A trust --data-checksums --no-instructions`, start native
   `postgres` on private Unix socket + `--new-port`, verify official
   version/UTF8/checksums/data_directory. With `--globals`, restore filtered
   globals (skip only bootstrap superuser `CREATE/ALTER ROLE ... WITH`;
   restore role settings/memberships) before database restore. Restore
   `pg_restore --exit-on-error --no-tablespaces` plus `--no-owner
   --no-privileges` by default, or with owners/privileges when `--metadata`.
   With `--metadata`, apply database owner/ACL/comment/settings after restore
   (from `pg_database.datacl`, `shobj_description`, `pg_db_role_setting`).
4. **`pgrcolumnar` handling (never silently dropped):** default **fail
   closed** before any dump/target write if selected databases contain
   `pgrcolumnar` tables; the error lists the tables and remediation. The
   columnar AM does not exist on native PG18. For plain columnar tables
   (no storage parameters/reloptions, not partitioned) pass
   **`--convert-columnar-to-heap`**: the tool renders the custom archive to
   plain SQL with `pg_restore --no-tablespaces` (plus `--no-owner
   --no-privileges` unless `--metadata`), removes `CREATE ACCESS METHOD
   pgrcolumnar` / pgrcolumnar `default_table_access_method` DDL, restores as
   ordinary native heap (including owners/privileges when `--metadata`), and
   verifies every converted table's target AM is `heap`, no `pgrcolumnar`
   access method remains, and row counts/checksums match. Columnar tables
   with reloptions (e.g., `sorted_by`), partitioned columnar tables, or
   unsupported objects are refused; export those manually
   (`COPY`/`CREATE TABLE AS` into native heap) and rehearse separately.
5. **Verify:** target UTF8 and no `pgrcolumnar` AM/tables; table lists and
   access-method lists (source `pgrcolumnar` expected as target `heap`);
   row counts for every user table; deterministic MD5 table checksums
   (`--no-checksums`/`--checksum-row-limit N` to limit); view names + view row
   counts; sequence names + `last_value::text || '|' || is_called::text`;
   index and constraint (PK/unique/FK/check/exclusion) lists; extension
   names/versions (version change allowed only to target control
   `default_version`); large-object content hash multiset; restored globals
   role names/attributes/settings when `--globals` is used; and with
   `--metadata`, database owner/ACL/comment/settings plus schema/table/view/
   sequence/function owner, privilege, identifier ACL (`aclexplode`/
   `acldefault`), table/schema/column comments and publication/table lists.
6. **Stop and retain:** stop the temporary native server gracefully; scan its
   log for ERROR/FATAL/PANIC severity lines (excluding normal shutdown
   `terminating connection due to administrator command`) and warn; print
   `NATIVE_PG_MIGRATE_OK ...` and manual cutover steps. The target data dir
   and dumps remain; old pgrust data dir/binaries are untouched. Failure
   leaves the new target for inspection (do not delete old data); fix and
   rerun into a fresh empty `--new-datadir`.

Limitations: without `--globals`/`--metadata` the script prints an explicit
warning that roles, database/object owners, ACLs, database comments/settings
were not migrated. With `--globals --metadata` W177 live-validated roles/role
settings (`statement_timeout`), database owner/ACL/comment/settings, schema/
table/view/sequence/function owners and grants, table/column comments,
publications, large objects, extensions and converted columnar heap tables
with owners/grants preserved. W191 live-validated (arm64 Docker, both
directions): mapped tablespaces preserve database-default and
relation/index/partition placement plus owners, role
`default_tablespace` settings are remapped, and slot/subscription manifest
plans (0600, redacted conninfo, incl. `active=true` recording) are written
with target slots/subscriptions verified 0. Still not migrated automatically
(manual recreate or refused before dump by default): unmapped user
tablespaces (refused), replication slots/subscriptions (refused unless the
explicit manifest mode is chosen; LSN state resets, subscribers resync),
cross-database snapshot consistency (per-database dumps use separate
snapshots; `--pre-dump-check` records per-database
`pg_current_xact_id`/snapshot xmin/open-transaction counts and warns on
differing xids, and `--require-quiesced` fails closed when other client
transactions are open at check time — recording/quiescence-gate only, not
atomicity; freeze writes and take a final dump),
pgrust-specific columnar reloptions/partitioning (refused), unsupported
extensions (refused; preflight warns on source-vs-target-default version
mismatches and `--update-extensions` ALTERs any restored extension below
the target default, fail-closed — note `pg_restore` normally creates
extensions directly at the target default),
production service config/TLS/auth installation, and role password
management/rotation (globals SQL is mode `0600`, never print; treat artifacts
as secrets; verify application password login with
`--test-role-login USER:PASSFILE` (requires `--globals`; hash-equality +
live SCRAM login + wrong-password rejection, password env-only from the
passfile, temporary target `pg_hba.conf` rule restored after the test)).
Source-side TLS/SCRAM (`PGSSLMODE=verify-full`, `PGSSLROOTCERT=CA`,
`PGPASSFILE` 0600) for `logical_upgrade.sh`/`native_pg_migrate.sh` is
live-validated in W228 small-scale single-container loopback, including
pgrust 0.4 TLS/SCRAM source -> native target; no sslmode downgrade or
credentials in argv/logs, and target server processes do not inherit
`PGPASSWORD`/`PGPASSFILE`. The temporary target still uses trust auth on a
private socket and no target TLS listener; install production config/auth and
perform the Section 8 cutover manually. Rollback before cutover: keep serving
from the old pgrust server/data dir; after cutover: stop the native server,
point config back to the old pgrust data dir/binary, verify, and redirect
clients (or restore the pre-upgrade backup).

### 7.6 Extension compatibility preflight and cutover drill (W205)

The product boundary is in `docs/production/extension-support-boundary.md`:
pgrust has **no C extension ABI or dlopen path**; only in-tree bundled
extensions whose `*.control` files are staged in the target share
(`share/extension/*.control`). `logical_upgrade.sh` and
`native_pg_migrate.sh` always run fail-closed extension preflight before any
dump/target write (including `--dry-run`): source `pg_extension` entries must
be provided by a target control file (`plpgsql` is always present). Missing
extensions fail with the `db:ext=version` list and no target created;
`--allow-missing-extension NAME` is an explicit unsafe override for manual
remediation and never hides version mismatches. Version/default_version
mismatches stay warnings and are handled by `--update-extensions` +
post-restore verification.

`scripts/ops/cutover_drill.sh` is an experimental **small-scale** drill
orchestrator over those migration scripts (not production certification,
`production_supported=false`). It wraps the migration preflight
(`--extension-preflight --require-quiesced`), verifies no active source
writers, snapshots source row counts/checksums/sequences/extensions, migrates
into a new data dir, independently verifies target data, proves source
unchanged/serviceable, simulates application writes on the target
(`--switch-sql`) and rollback probes on the source (`--rollback-probe-sql`),
and records JSON/Markdown evidence including RTO/RPO/downtime fields. Example
rehearsal (writes must already be frozen/revoked; default `--globals
--metadata --update-extensions` are passed through):

```bash
scripts/ops/cutover_drill.sh \
  --source-mode native --target-mode pgrust \
  --source-bin /usr/lib/postgresql/18/bin \
  --target-bin /opt/pgrust/bin --pg-bin /usr/lib/postgresql/18/bin \
  --target-share /opt/pgrust/share \
  --host /run/postgresql --port 5432 --user postgres --db appdb \
  --source-datadir /var/lib/postgresql/18/main \
  --new-datadir /var/lib/pgrust/drill-new \
  --dump-dir /var/backups/pgrust/drill-dumps \
  --work-dir /var/tmp/w205-cutover-work \
  --evidence-dir /var/backups/pgrust/cutover-evidence \
  --new-port 55435 \
  --switch-sql "INSERT INTO cutover_probe VALUES (100, 'switched')" \
  --rollback-probe-sql "SELECT count(*) FROM accounts"
```

If cutover verification fails or is interrupted, keep serving from the
untouched source; the migration writes only to the new data dir/dump dir and
the drill reports `rollback` state (`source_retained`, `source_unchanged`,
`source_serviceable`, `ready`). Use `--dry-run` to exercise the preflight
without creating target/work/evidence paths; `--simulate-verification-failure`
is a test/demo hook proving the fail-closed rollback path.

W211 live validation covered **both small-scale directions**: native PG18.7 ->
pgrust 0.4 (W205) and pgrust 0.4 -> native PG18.7 (W211: heap + `pgrcolumnar`
fixture, `--convert-columnar-to-heap` required when columnar tables exist;
clean PASS plus columnar-without-convert, active-writer and rollback-failure
negatives). Apply-plan live validation now covers native PG18.7 and pgrust
0.4 targets with a native PG18.7 publisher. Extension preflight refusal now
prints `extensions_preflight_missing=<N>`; this pgrust artifact bundles all
46 stock postgres:18 extension controls (plus `pg_cron`/`vector`), so W211
used the clearly labelled synthetic SQL-only fixture
`scripts/ops/fixtures/w211-test-share/extension/w211_fixture_ext.control`
(not real PostGIS/contrib), while `pgcrypto`/`hstore`/`uuid-ossp` passed
preflight live (and a live supported migration). W228 adds native PG18.7
TLS/SCRAM source -> pgrust and pgrust TLS/SCRAM source -> native PG18.7
`cutover_drill.sh`/migration validation over `verify-full` TLSv1.3 + SCRAM
with `PGPASSFILE`, including fail-closed wrong CA/password/no-SSL negatives
and apply-plan TLS/SCRAM target+publisher validation over loopback. W232 adds
pgrust 0.4 TLS/SCRAM apply-target/outbound-TLS-subscription and pgrust 0.4
TLS/SCRAM source encrypted backup/gated PITR validation over the same
loopback topology. W240 closes the W233 pgrust-target cleanup gap by
live-validating `cleanup_replication_plan.sh` against a pgrust 0.4 TLS/SCRAM
target with a native PG18.7 TLS/SCRAM publisher (no script change; 136
offline tests). These remain local arm64-Docker procedural drills
(`production_supported=false`), not production cutover certification:
DNS/service switching, multi-host networks, target TLS configuration
installation, large scale, x86_64 and hosted CI remain open.

## 8. Cutover (explicit manual step)

`logical_upgrade.sh` stops after verification and never changes services,
routing, or data. Perform cutover only after all gates pass:

1. **Freeze writes and final delta check:** stop/fence client writes, jobs,
   cron/pg_cron, and long transactions. If any writes occurred after the dump
   snapshot used by the script, either accept the measured RPO or take a final
   dump and re-run into a fresh empty `--new-datadir` (the script refuses a
   non-empty target). Do not silently discard the gap.
2. **Stop old server gracefully:** service manager or `SIGINT`/`SIGTERM`;
   verify process/socket gone. Preserve its data directory and old binary/share
   tree untouched.
3. **Install production config in new data dir:** copy/adapt
   `postgresql.conf`, `postgresql.auto.conf`, `pg_hba.conf`, `pg_ident.conf`,
   TLS/cert files, `pg_logical`/extension configs; remove/replace the temporary
   trust-only auth (migration/cutover tools validated source TLS/SCRAM only
   and leave the temporary target on a private Unix socket with trust auth;
   they do not install or test the production target TLS listener); set
   production `port`, `listen_addresses`,
   `unix_socket_directories`, `io_method=sync`, `max_stack_depth=60000`;
   ensure ownership `postgres:postgres` and data dir mode `0700`.
4. **Start new pgrust:** launch the new binary on the new data directory under
   systemd/supervisor with `RUST_MIN_STACK=33554432`, stack limit
   `65520K`/`ulimit -s 65520`, and share tree beside binary/`PGRUST_PGSHAREDIR`.
   Watch startup/ready logs and verify `SELECT version()` is the new release on
   the expected port/socket/data_directory.
5. **Redirect traffic:** update connection strings, poolers, service
   configuration (`PGDATA`, binary path), DNS/load-balancer targets, and
   dependent services. Re-enable jobs/workers.
6. **Verify and re-protect:** run application smoke/health checks (Section 10),
   confirm no error/FATAL/PANIC log lines, take fresh backups and
   `pg_dumpall --globals-only` on the new instance, confirm monitoring/alerting
   and backup schedules, and retain the old data directory, old binary/share,
   dumps, checksums, and preflight/verification output through the rollback
   window.

## 9. Rollback

Triggers include failed preflight gate, failed restore/verification, cutover
startup failure, crash loop/unclean recovery, or application/data correctness
failure discovered after cutover. Decide promptly against the rollback
deadline and record the decision.

General rules: preserve the failed state (stop servers gracefully; do not
delete old or new data dirs, WAL, logs, or dumps; never run destructive repair
or `pg_resetwal`); never run an old binary against a newer-format data dir;
never overwrite the only backup.

### 9.1 In-place binary-swap rollback (format unchanged)

1. Stop the new server/service gracefully.
2. Restore the previous `/opt/pgrust` binary + `share/` tree (or point service
   back to the old tree).
3. Start the old binary on the same data directory; watch logs and run health
   checks/verification SQL.
4. This is safe only if the new binary wrote no newer format state. If a new
   feature/format may have been written, stop and restore the pre-upgrade
   stopped snapshot (or verified logical dump) into a new directory with the
   old binary instead.

### 9.2 Logical-upgrade rollback

Before cutover, the old server/data dir were never modified: keep serving from
the old binary/dir; preserve the new data dir/dumps/logs for diagnosis.

After cutover:

1. Stop the new server gracefully; preserve the new data directory, logs,
   dumps, and verification output (do not delete).
2. Point service configuration back to the old binary and old data directory;
   start the old server; watch logs.
3. Run health checks and table counts/checksums/application smoke on the old
   instance.
4. Redirect clients/poolers/DNS back to the old instance and re-enable jobs.
5. Note the data-loss boundary: writes accepted between the dump snapshot and
   write freeze exist only in the old data directory if they occurred before
   the old server was stopped; if the old server was online during the dump,
   rollback retains those writes (the new cluster lacks them). Record the
   actual RPO/RTO. If the old data directory was modified or corrupted after
   cutover, restore the pre-upgrade stopped snapshot or verified logical dump
   into a fresh directory using the old binaries.
6. If the source of truth is native PostgreSQL 18 and it is healthy, keep
   serving from it and rebuild/retry the pgrust replica after root cause is
   understood; do not promote pgrust to primary.

### 9.3 Full restore

Use the pre-upgrade stopped snapshot or the latest verified logical dump +
globals, restored into a new directory/instance with the old binaries;
`docs/runbooks/backup-restore-pitr.md` §4/§5/§8 covers `restore_drill.sh`,
`pitr_drill.sh`, and the native PG18 recovery decision tree. Restore to a new
path, verify, then cut over. Record measured RPO/RTO and incident evidence.

## 10. Post-upgrade validation

Run after cutover (and on the rehearsal target before cutover):

1. **Process/service health:** systemd/service active, supervisor logs, PID
   and process count, socket present, no crash artifacts (`crashes.jsonl`),
   no repeated internal restart lines, no OOM/ENOSPC, clean journal/log scan
   (`docs/runbooks/operations.md` §9-§11).
2. **Version and identity:** `SELECT version()`, `SHOW server_version_num`
   (expect `180006` for pgrust 0.4-beta), `postgres --version`/`-V`,
   `initdb --version`, confirm connected server is the intended new pgrust
   (not old server or stock PG on the same port).
3. **Configuration/checksums:** `SHOW data_checksums` is `on`,
   `SHOW data_directory` is the new directory, `SHOW wal_segment_size`,
   critical GUCs match operations baseline; production auth rejects
   unauthorized connections (temporary trust auth is gone).
4. **Data verification:** run table counts/checksums (`logical_upgrade.sh`
   output plus spot checks/application queries), extension list/versions and
   update paths, `pgrcolumnar` table list and sample analytical queries,
   sequences/serial values, large objects, indexes/constraints, views/triggers,
   and application smoke tests. Compare against pre-upgrade baseline.
5. **Write/transaction smoke:** after approval, run an application write +
   read transaction (or synthetic transaction on a disposable schema/table)
   and verify visibility/rollback; watch logs for errors.
6. **Resources:** disk free/inodes on PGDATA/WAL/log volumes; memory budget,
   connections, fd/thread counts, background/columnar compaction workers, WAL
   generation; adjust alerts.
7. **Backups and recovery:** take a fresh logical backup +
   `pg_dumpall --globals-only`; verify checksums; confirm WAL archiving/base
   backup schedule if applicable; schedule a restore drill soon after the
   upgrade and record RTO/RPO. For native PG18 source-of-truth clusters, keep
   native PITR procedures active.
8. **Cleanup and closure:** keep old data directory/old binaries/dumps through
   the agreed rollback window; only then archive/retire per retention policy
   (never delete the only backup). Update CMDB/inventory/runbook/asset notes,
   record actual downtime, RTO/RPO, verification results, and close the change
   with a post-implementation review.

## 11. Communication checklist

- [ ] **T-48h/T-24h:** announce window (UTC start/end), affected service,
      write freeze, expected impact/downtime estimate, contact/on-call, rollback
      plan; confirm application owner availability.
- [ ] **T-1h:** confirm preflight/backup/drill ready, release binaries/digests
      staged, rollback artifacts verified, disk space checked, final go/no-go
      with approver.
- [ ] **Start:** notify window start and freeze; confirm jobs/clients drained.
- [ ] **Milestones:** report backup complete (with checksum verification),
      preflight result, dump complete, restore complete, verification result,
      and cutover start/complete with timestamps (UTC) in the ticket/chat.
- [ ] **Incident/rollback:** announce rollback decision promptly with reason,
      current service state, expected restoration time, and data-loss/RPO
      statement; keep stakeholders updated until service is verified.
- [ ] **Completion:** announce service restored/upgraded, verification summary,
      post-upgrade monitoring period, and next restore-drill date; open
      follow-up tickets for warnings/gaps (never paste passwords or secret
      material into tickets/chat).
- [ ] **Post-window:** record actual downtime, measured RTO/RPO, artifacts kept
      for rollback, and lessons learned; update runbook/format policy if a new
      limitation or gap was found.

## 12. What is not automated

The scripts deliberately do **not** do the following; plan and assign owners:

- native `pg_upgrade` or binary in-place format migration (not supported);
- `v0.3` columnar dump/restore: verified in W173 with the v0.3.1 server plus
  official PG18 `pg_dump`/`pg_restore` (v0.3.1 shipped no `pg_dump`); roles/
  globals can use `--globals --metadata` (W177), tablespaces can be explicitly
  mapped with `--tablespace-map/--tablespace-dir` (W191; otherwise refused),
  and in-place v0.4 startup refuses v0.3 columnar data (`0A000`) —
  logical dump/restore is required;
- role password policy/rotation (login *verification* is automated by
  W197 `--test-role-login USER:PASSFILE` under `--globals`: preserved-hash
  equality plus live SCRAM login/wrong-password rejection; rotation itself
  stays manual), replication
  slots/subscriptions/logical-decoding state, and cross-database
  snapshot consistency (W177 can migrate roles/role settings, database-level
  owners/ACLs/comments/settings and object owners/privileges/comments/
  publications with `--globals --metadata`; W191 can migrate explicitly-mapped
  tablespace placement and records slots/subscriptions into a redacted 0600
  manifest plan — never auto-copied; W202 can semi-automatically apply that
  plan from a separate operator-supplied mode-0600 conninfo file,
  idempotently/fail-closed, optionally waiting for worker health/initial
  sync/bounded target-side lag (W224); W233 adds explicit post-cutover
  subscription/publisher-slot cleanup with `--confirm-cutover` and bounded
  active checks, still requiring subscriber resync and ongoing monitoring
  (W240 live-validated cleanup against a pgrust 0.4 TLS/SCRAM target);
  unmapped tablespaces and default-mode
  slots/subscriptions are refused before dump/target writes; W197
  `--pre-dump-check`/`--require-quiesced` record per-database
  xid/snapshot-xmin/open-transaction state and can fail closed on open
  writer transactions at check time, but do not make per-database dumps
  atomic);
- final delta capture between dump snapshot and write freeze (freeze before the
  final dump or rerun; cross-database snapshots are not atomic);
- production `postgresql.conf`/`pg_hba.conf`/TLS/extension config installation,
  removing temporary trust auth, and role/extension update decisions
  (source-side TLS/SCRAM auth for migration/apply/backup tools is validated
  small-scale in W228 and W232 over libpq env/`PGPASSFILE` and operator
  conninfo, including pgrust 0.4 as TLS apply target/outbound TLS subscription
  worker and pgrust 0.4 TLS encrypted-backup/PITR source; temporary
  migration/cutover/restore targets remain private-socket trust auth;
  installing/validating the production target TLS listener and HBA is still
  manual cutover work);
- service stop/start, systemd/supervisor changes, port/socket/DNS/connection
  pool cutover, client restarts, and application smoke tests;
- offline data page checksum verification/toggling is available via the
  packaged `pg_checksums` CLI (`bin/pg_checksums` in release tarballs;
  workspace `crates/bin/pg_checksums`, package `pg_checksums_cli`), not wired
  into these scripts; fresh heap-only and heap + `pgrcolumnar` clusters pass
  `--check` (columnar format CRCs validated, v0.3 `V1_MAGIC` refused; W144
  adds read-only `--pgrc-archive`/`--pgrc-spool` archive/spool validation,
  W147 adds `--wal-dir=DIR` WAL-assisted `FILE_REF` archive/spool binding and
  missing-reference detection, W151 binds those archive/spool files and
  `FILE_REF`s to PGDATA's CURRENT/manifest/part generation chain when a
  columnar table dir is scanned with archive/WAL options, detecting
  missing/stale/corrupt commit pointers/manifests and unreferenced extra
  archive parts, and W154 binds WAL `XLOG_SMGR_TABLE_DIR_GEN` records to live
  `WALGEN` stamps/manifest generations detecting missing/stale/tampered/
  corrupt stamps and WAL generation ahead/behind/missing-chain divergence);
  read-only
  WAL record inspection is available via the packaged
  `pg_waldump` CLI (`bin/pg_waldump` in release tarballs; workspace
  `crates/bin/pg_waldump`, package `pg_waldump_cli`; decodes/filters/stats
  but does not verify WAL consistency; use bounded `--limit`/`--end` on
  current pgrust WAL);
  read-only control-file CRC and `PGRUST_FORMAT` inspection is available via
  `pg_controldata` (shipped as `bin/pg_controldata` in release tarballs and
  integrated into `preflight_upgrade.sh`, with a built-in CRC32C fallback if
  the tool is not available; server startup also checks CRC), but WAL
  archiving/base backup/PITR remain manual;
- extension downgrade or automatic compatibility decisions when target
  `default_version` changes;
- deleting old data directories, old binaries, or old dumps (manual after the
  rollback window, per retention policy);
- multi-database cross-consistency, large-object/encoding application
  validation, and monitoring/alert rule updates.

## Appendix A: Command quick reference

```bash
# Preflight (read-only), JSON archived
scripts/ops/preflight_upgrade.sh \
  --data-dir "$PGDATA" --pgrust-bin "$NEW_PGRUST_BIN" \
  --current-pgrust-bin "$OLD_PGRUST_BIN" --pg-bin "$PG_BIN" \
  --pg-controldata "$NEW_PGRUST_BIN/pg_controldata" \
  --target-dir /var/lib --target-dir /var/backups/pgrust/upgrade \
  --scan-v03-columnar --json > /var/backups/pgrust/preflight.json

# Logical upgrade dry-run, then real run (omit --dry-run; add --keep for logs)
scripts/ops/logical_upgrade.sh \
  --pg-bin "$PG_BIN" --new-pgrust-bin "$NEW_PGRUST_BIN" \
  --host "$PGHOST" --port "$PGPORT" --user "$PGUSER" \
  --db appdb --source-datadir "$PGDATA" \
  --new-datadir /var/lib/pgrust-new \
  --dump-dir /var/backups/pgrust/upgrade/$(date -u +%Y%m%dT%H%M%SZ) \
  --new-port 55434 --dry-run

# Multiple databases (one snapshot per database; source postgres DB reachable)
scripts/ops/logical_upgrade.sh ... --all-databases --new-datadir /var/lib/pgrust-new

# Pre-upgrade backup + restore drill (W3 tools)
scripts/ops/backup_logical.sh --pg-bin "$PG_BIN" --db appdb \
  --output-dir /var/backups/pgrust/logical --keep 14
scripts/ops/restore_drill.sh --pg-bin "$PG_BIN" --dump /var/backups/pgrust/logical/<dump> \
  --require-checksum --table public.my_table --expect-rows public.my_table=42 \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"

# Graceful stop/start and health checks (no pg_ctl)
sudo systemctl stop pgrust           # or kill -INT <postmaster pid>
sudo systemctl start pgrust          # systemd/supervisor baseline
psql -h /run/pgrust -p 5432 -U postgres -d postgres -Atc 'SELECT version()'
```

## Appendix B: Change/drill log fields

Record in the change ticket or operations log: change/drill ID; UTC
start/end; operator/reviewer/approver; source/target versions,
`server_version_num`, build id, binary paths/digests; old/new data dirs; dump
paths + SHA-256; preflight JSON path/result; restore/verification results
(table counts, checksums, extension versions, columnar tables, custom SQL);
measured dump/restore/verification/cutover seconds and actual downtime;
RPO/RTO; rollback decision point/owner; artifacts retained and expiry;
communication timestamps; follow-ups. See also the drill log template in
`docs/runbooks/backup-restore-pitr.md` §6.
