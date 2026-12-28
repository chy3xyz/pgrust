# pgrust Format, Versioning, and Upgrade Policy

Status: proposed policy (2026-12-22) for pgrust `v0.4-beta` and PostgreSQL 18.6
compatibility. This document is grounded in the source tree and verified
constants listed below; items that are not provable from this checkout are
marked **Open question** rather than assumed.

Scope: on-disk layout, control file, WAL, `pgrcolumnar`, extension versions,
pgrust release versioning, supported upgrade paths, pre-upgrade checks, and
rollback. Related documents: `README.md`, `docs/production/GOALS.md`,
`docs/design/carve-ratifications.md`, `docs/runbooks/backup-restore-pitr.md`,
`docs/runbooks/operations.md`, `docs/runbooks/upgrade.md`.

## 1. Policy summary

- **Release version and storage format are separate identities.** pgrust's
  release identity is `PGRUST_VERSION = "0.4-beta"` with build id; its
  PostgreSQL compatibility identity is `PG_COMPAT_VERSION = "18.6"`. The
  on-disk format is identified by the PostgreSQL-18-compatible layout plus
  pgrust-specific format identifiers (control file, catalog version, WAL magic,
  pgrcolumnar format version, extension versions) and the persisted
  `PGDATA/PGRUST_FORMAT` marker described in §3.1.
- **The persisted pgrust format marker fails closed.** pgrust `initdb` writes
  `PGDATA/PGRUST_FORMAT` with the current format tuple. Server startup,
  `scripts/ops/preflight_upgrade.sh`, and `pg_combinebackup` validate a present
  marker and refuse malformed, unknown, newer, older, or tuple-mismatched
  markers with typed errors. A missing marker is accepted explicitly as the
  legacy PostgreSQL 18.6/native/pre-marker pgrust baseline; the server never
  writes or upgrades the marker implicitly.
- **Same-format binary replacement is allowed in place.** A patch (and a minor
  release that leaves every format identifier unchanged) may replace the
  binary/share tree on a gracefully stopped data directory. This is the only
  in-place upgrade supported today.
- **Any format change requires a new data directory and logical dump/restore**
  using official PostgreSQL 18 `pg_dump`/`pg_restore` and pgrust
  `initdb`/`postgres`, unless a future release ships and validates a dedicated
  migration tool. There is no native `pg_upgrade`.
- **`v0.3` → `v0.4` columnar data is a breaking format change.** pgrust v0.4
  refuses `v0.3.x` pgrcolumnar tables with a typed error; they must be dumped
  from the v0.3 server with official PG18 `pg_dump` and restored into a new
  v0.4 cluster. W173 live-validated this path with the real v0.3.1 artifact
  (which shipped only `postgres`, no `initdb`/`psql`/`pg_dump`): v0.4 in-place
  startup on a v0.3.1 data directory accepts ordinary tables/absent
  `PGRUST_FORMAT` as legacy, but refuses v0.3 columnar reads/DML with SQLSTATE
  `0A000` and `pg_checksums --check` refuses `V1_MAGIC` read-only; logical
  `logical_upgrade.sh --all-databases` restored ordinary + v0.3 columnar data
  into fresh v0.4 format with matching snapshots (see §2.4 and
  `docs/production/upgrade-live-results.md`).
- **Downgrade is not automatic.** Rolling back binaries in place is supported
  only while the data directory still matches the old format. After a
  format-changing upgrade, rollback means restoring the pre-upgrade stopped
  snapshot or logical dump with the old binaries.
- **Native PostgreSQL 18 compatibility is a base-layout claim with limits.**
  The base heap/catalog layout and control constants match PostgreSQL 18.6, and
  a stock PG 18 `initdb` cluster is documented to work under pgrust. pgrust-only
  storage (`pgrcolumnar`), its custom WAL resource manager, and pgrust-only
  extensions are not native PostgreSQL 18 data. Production use of
  native-PG ↔ pgrust paths should use logical dump/restore after rehearsal.

## 2. Verified facts from the code

### 2.1 Identity, versions, and compatibility strings

| Fact | Value / behavior | Evidence |
|---|---|---|
| pgrust release version | `PGRUST_VERSION = "0.4-beta"` | `crates/backend/utils/misc/guc_tables/src/consts.rs:188` |
| PostgreSQL compatibility version | `PG_COMPAT_VERSION = "18.6"` | `crates/backend/utils/misc/guc_tables/src/consts.rs:189` |
| `server_version` / `server_version_num` | `"18.6"` / `180006` | `crates/backend/utils/misc/guc_tables/src/consts.rs:170`, `crates/backend/utils/misc/guc_tables/src/tables.rs:2126,2310` |
| FMGR-side `PG_VERSION_NUM` | `types_core::fmgr::PG_VERSION_NUM = 180006` (18.6; matches the canonical constant) | `crates/_support/types/types_core/src/fmgr.rs:12,18`; used as `version = PG_VERSION_NUM / 100` (1800) at `:44`; compile-time drift guard in `crates/backend/utils/init/miscinit/src/lib.rs:54` |
| Build id | `PGRUST_BUILD_ID` at build, installed once at process start; `version()`/startup banner prints `build <id>` when present | `crates/backend/main/main_main/src/lib.rs:24,219`; `consts.rs:190-221` |
| `version()` banner | default `PostgreSQL 18.6 (pgrust 0.4-beta, build <id>) on <triple>, 64-bit`; GUC `pgrust.version_string_style` can switch to pgrust-first | `crates/backend/utils/adt/adt_misc/src/introspect.rs:9-48`; `crates/backend/utils/misc/guc_tables/src/tables.rs:2468` |
| `postgres --version` | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` | `crates/backend/main/main_main/src/lib.rs:442-449` |
| `postgres -V` | `postgres (PostgreSQL) 18.6` (kept for `initdb`/`pg_ctl`/`pg_upgrade` executable probing) | `crates/backend/main/main_main/src/lib.rs:320-323`; `README.md:350-352` |
| `initdb --version` | `initdb (pgrust) 18.6` | `crates/bin/initdb/src/app.rs:28-29,275-277` |

**Constant drift (resolved):** `types_core::fmgr::PG_VERSION_NUM` and
`guc_tables::consts::PG_VERSION_NUM` are both `180006` (PostgreSQL 18.6), and
`PG_COMPAT_VERSION` is `"18.6"` (upstream `configure.ac` computes
`18 * 10000 + 6 = 180006`). The FMGR ABI version `PG_VERSION_NUM / 100` stays
`1800`, and auth-oauth's validator `sversion` now receives `180006` as C does.
`miscinit` compiles a const assertion between the two constants and its test
suite checks the string/numeric agreement.

### 2.2 Data directory, `PG_VERSION`, and control file

- A pgrust data directory uses the PostgreSQL 18 layout. `PG_VERSION` is
  written with the major version (`18\n`) by `initdb`
  (`crates/bin/initdb/src/app.rs:1060-1068`). Startup validates that the
  leading integer of `PG_VERSION` matches the leading integer of
  `PG_COMPAT_VERSION` ("18.6") and otherwise fails with "database files are
  incompatible with server" (`crates/backend/utils/init/miscinit/src/process.rs:258-326`).
  Because only major 18 is compared here, `PG_VERSION` alone does **not**
  detect pgrust-specific format changes; the control file and columnar headers
  carry the finer checks, and the explicit `PGRUST_FORMAT` marker below pins
  the pgrust tuple.
- pgrust `initdb` writes `PGDATA/PGRUST_FORMAT` (mode 0600/0640 with the data
  directory permissions) before running `postgres --check`/bootstrap. Its exact
  current content is:
  ```text
  marker_version=1
  pgrust_format_version=1
  pg_compat_version=18.6
  pg_control_version=1800
  catalog_version_no=202506291
  xlog_page_magic=0xD118
  pgrc_format_version=1
  ```
  The authoritative constants, renderer, strict parser, and bump rules live in
  `crates/backend/utils/init/miscinit/src/pgrust_format.rs`
  (`FORMAT_FILE_NAME`, `MARKER_VERSION`, `PGRUST_FORMAT_VERSION`,
  `PG_COMPAT_VERSION`, `PG_CONTROL_VERSION`, `CATALOG_VERSION_NO`,
  `XLOG_PAGE_MAGIC`, `PGRC_FORMAT_VERSION`); initdb and pg_combinebackup include
  that same dependency-free source file. A missing marker is the legacy
  PG18.6/native/pre-marker pgrust baseline (accepted by the server; reported as
  a WARN by preflight); a present marker is parsed strictly with comments/blank
  lines allowed, required fields enforced, unknown/duplicate fields rejected,
  and the tuple compared exactly. Startup validation runs in `checkDataDir()`
  via `ValidatePgrustFormat()` after `ValidatePgVersion()`, covering postmaster,
  bootstrap/`--boot`, `--single`, and `--check` startup paths.
- Stock PostgreSQL 18 `initdb` data directories are documented as compatible:
  "A data directory made by stock PostgreSQL 18 `initdb` still works too (same
  on-disk format)" (`README.md:371-372`; also
  `docs/design/carve-ratifications.md:49-50`, `crates/README.md:12,34`). This
  claim is scoped by other rulings: `UTF8` is the only accepted server encoding
  in v0.4 (`docs/design/carve-ratifications.md:362-393`), and pgrust-specific
  storage does not exist in native PostgreSQL.
- Control file path: `global/pg_control`
  (`crates/common/controldata_utils/src/lib.rs:19`). Constants in pgrust:
  - `PG_CONTROL_VERSION = 1800`
  - `CATALOG_VERSION_NO = 202506291`
  - `PG_CONTROL_FILE_SIZE = 8192`
  - struct size `SIZEOF_CONTROL_FILE_DATA = 296`, `SIZEOF_CHECKPOINT = 88`
  (`crates/common/controldata_utils/src/lib.rs:14-19,93-95`).
  These match the vendored PostgreSQL 18.6 reference:
  `crates/postgres-18.6-reference/src/include/catalog/pg_control.h:25,256`,
  `crates/postgres-18.6-reference/src/include/catalog/catversion.h:60`.
- The control file layout is pinned by compile-time offset assertions
  (`crates/common/controldata_utils/src/lib.rs:97-155`). Key offsets used by
  the read-only preflight script: `system_identifier` @0 (u64),
  `pg_control_version` @8, `catalog_version_no` @12, `state` @16,
  `wal_level` @172, `maxAlign` @204, `blcksz` @216, `xlog_seg_size` @228,
  `float8ByVal` @248, `data_checksum_version` @252, CRC @292.
- On startup `ReadControlFile()` rejects mismatched `PG_CONTROL_VERSION`,
  bad control-file CRC, mismatched `CATALOG_VERSION_NO`, `MAXALIGN` (expects 8),
  float format, `BLCKSZ` (8192), `RELSEG_SIZE`, `XLOG_BLCKSZ`,
  `NAMEDATALEN`, `INDEX_MAX_KEYS`, `TOAST_MAX_CHUNK_SIZE`, `LOBLKSIZE`, and
  `float8ByVal`; it also requires WAL segment size to be a power of two between
  1 MB and 1 GB and rejects incompatible values with a FATAL "database files
  are incompatible with server" (`crates/backend/access/transam/transam_xlog/src/control_file.rs:69-254`).
  `ControlFileData` state values are `0..6` (starting up, shut down, shut down
  in recovery, shutting down, crash recovery, archive recovery, in production;
  `crates/common/controldata_utils/src/lib.rs:21-28`).
- There is SQL access to control metadata through `pg_control_system()`,
  `pg_control_checkpoint()`, `pg_control_recovery()`, and `pg_control_init()`
  (`crates/backend/utils/misc/pg_controldata/src/lib.rs:181-212`), and a
  standalone read-only `pg_controldata` CLI
  (`crates/bin/pg_controldata`; package `pg_controldata_cli`). It reads
  `global/pg_control` through `controldata_utils::get_controlfile`, validates
  its CRC and WAL segment size, prints the PG18 `pg_controldata` field output,
  and reports a present `PGDATA/PGRUST_FORMAT` marker read-only (an invalid
  marker warns; a missing marker is the legacy baseline and adds no output).
  It does not write control or marker files and is staged in the release
  tarball as `bin/pg_controldata` (W108; `scripts/release/build_release.sh`,
  `.github/workflows/release.yml`, `assemble_release_assets.sh`).
  `scripts/ops/preflight_upgrade.sh` invokes it (or an explicitly supplied
  `--pg-controldata`/`PG_CONTROLDATA` or a binary beside
  `--pgrust-bin`/`--pg-bin`) and parses its CRC warning as FAIL; when no
  binary is available it verifies the same CRC-32C over bytes 0..291 with a
  built-in read-only probe and records an explicit WARN that the tool
  cross-check was skipped.
- **Data checksums are enabled by default in `initdb`.** pgrust `initdb`
  initializes `data_checksums: true` (`crates/bin/initdb/src/app.rs:139,256`),
  documents `-k, --data-checksums` as default and `--no-data-checksums` as the
  opt-out (`:216-217`), and passes bootstrap `-k` when enabled (`:913-915`).
  The checksum algorithm version is `PG_DATA_CHECKSUM_VERSION = 1`
  (`crates/backend/access/transam/transam_xlog/src/bootstrap.rs:26`); the
  control field is `data_checksum_version`, and `DataChecksumsEnabled()` is
  `data_checksum_version > 0`
  (`crates/backend/access/transam/transam_xlog/src/control_file.rs:286-288`).
  The runtime-computed SQL GUC is `data_checksums`
  (`crates/backend/utils/misc/guc_tables/src/tables.rs:1843`). Native
  PostgreSQL 18 `initdb` also defaults checksums on
  (`crates/postgres-18.6-reference/src/bin/initdb/initdb.c:167`). pgrust
  provides a `pg_checksums` CLI (`crates/bin/pg_checksums`; package
  `pg_checksums_cli`, built with `cargo build --locked -p pg_checksums_cli`)
  for offline `--check`/`--enable`/`--disable`; it is staged as
  `bin/pg_checksums` in release tarballs (W117; see §6 item 10). Live W120
  validation on a Linux pgrust `initdb` cluster passed `--check`, but on a
  cluster containing a `pgrcolumnar` table it failed on non-8 KiB
  `base/.../pgrc_<oid>/*` files (`read 16 of 8192`). W124 fixed this by
  skipping pgrcolumnar per-table directories (`pgrc_<relfilenumber>` and
  temporary `pgrc_t<procno>_<relfilenumber>`) while retaining heap/index page
  validation; W124 live validation on the same Linux artifact passed both the
  fresh cluster (950 files/2875 blocks/0 bad) and a heap + index +
  `pgrcolumnar` DML/`pgrc_flush` clean-shutdown cluster (960 files/2884
  blocks/0 bad); W135 then extended `--check` to validate pgrcolumnar format
  CRCs/structure (manifests, parts, sections, sidecars, bankstats, stats
  runs, run reverses, rowid/segext) and reject v0.3 `V1_MAGIC` files; W144
  added read-only validation of archived `.pgrc` parts
  (`--pgrc-archive=DIR`, repeatable) and the `pg_pgrc_spool` directory
  (`--pgrc-spool=DIR`, repeatable; `PGDATA/pg_pgrc_spool` is also scanned
  automatically when present) with the same decoders/CRC chains and
  `Columnar archive files scanned/skipped` + `Bad columnar archive files`
  reporting; W147 adds optional read-only WAL-assisted binding
  (`--wal-dir=DIR`, repeatable) that scans `FILE_REF` records to require and
  verify every referenced archive/spool entry by name, length, and masked CRC
  and to report missing referenced entries; W151 adds live manifest/generation
  binding when a PGDATA pgrcolumnar table directory is scanned with
  `--pgrc-archive`/`--wal-dir` (`CURRENT`/manifest/part/sidecar binding,
  archive/spool-to-live-file binding, stale/missing/corrupt pointer and
  unreferenced-extra-archive errors); W154 extends `--wal-dir` with WAL
  `XLOG_SMGR_TABLE_DIR_GEN` / live `WALGEN` generation-stamp binding
  (generation chain/base/publisher/manifest stamped-bit checks and missing/
  stale/tampered/corrupt stamp errors); see §6 item 10.
- UTF8 is the only accepted server encoding in v0.4; non-UTF8 databases are
  refused at `CREATE DATABASE` and connect time
  (`docs/design/carve-ratifications.md:362-393`). A stock PG 18 data directory
  containing non-UTF8 databases can boot but refuses connections to those
  databases.

### 2.3 WAL

- WAL directory is `pg_wal` and WAL page magic is `XLOG_PAGE_MAGIC = 0xD118`
  (`crates/backend/access/transam/transam_xlog/src/lib.rs:66-67`), matching
  PostgreSQL 18.6 (`crates/postgres-18.6-reference/src/include/access/xlog_internal.h:34`).
- Default WAL segment size in pgrust `initdb` is 16 MB; the actual size is
  stored in `pg_control.xlog_seg_size` and validated on startup
  (`crates/bin/initdb/src/app.rs` (`wal_segsize_mb: 16`);
  `crates/backend/access/transam/transam_xlog/src/control_file.rs:191-233`).
- The standard resource managers follow PostgreSQL's numeric IDs
  (`crates/_support/types/types_core/src/primitive.rs:31-58`). pgrust adds a
  pgrust-only resource manager `RM_PGRC_ID = 150`
  (`crates/_support/types/types_core/src/primitive.rs:60`) for pgrcolumnar WAL
  records (`XLOG_PGRC_*` info values in
  `crates/backend/access/pgrcolumnar/pgrc_format/src/wal.rs:12-38`; record
  insertion at `crates/backend/access/pgrcolumnar/pgrc_wal/src/insert.rs:44`).
  PostgreSQL 18.6's `rmgrlist.h` defines only the standard resource managers
  and no ID 150
  (`crates/postgres-18.6-reference/src/include/access/rmgrlist.h:30-51`).
  Therefore pgrust WAL containing pgrcolumnar records is not replayable by
  native PostgreSQL 18.
- Release tarballs ship the read-only `pg_waldump` CLI (`crates/bin/pg_waldump`;
  package `pg_waldump_cli`, staged as `bin/pg_waldump` in W120), matching PG18
  WAL listing/formatting and options (see §6 item 10). No pgrust release
  tarball ships `pg_walsummary` (as a release tool) or `pg_resetwal`; source
  crates `crates/bin/pg_walsummary`, `waldesc`, and `pagemask` remain
  maintenance/utility code not documented release tools
  (`docs/runbooks/backup-restore-pitr.md:65-69`).

**Open question (full WAL compatibility):** the repository claims the same
on-disk format and crash-recovery semantics as PostgreSQL 18.6
(`crates/README.md:12,34`), and `XLOG_PAGE_MAGIC` matches. This checkout has no
wired cross-server gate proving that native PG18 can replay arbitrary pgrust
WAL or vice versa; the pgrust-only resource manager `RM_PGRC_ID = 150` is a
known divergence. Treat WAL compatibility as base-PG18-only until a drill
proves more.

### 2.4 `pgrcolumnar` format and versions

- Current v0.4 on-disk format version:
  `pgrc_format::FORMAT_VERSION = 1` ("Bumped only by A-lane PRs") and codec/meta
  ABI `ABI_VERSION = 1`
  (`crates/backend/access/pgrcolumnar/pgrc_format/src/lib.rs:102-107`).
- Format version is checked on independent structures:
  - manifest header `magic = "PRCM"`, `format_version` checked against
    `FORMAT_VERSION`
    (`crates/backend/access/pgrcolumnar/pgrc_format/src/manifest.rs:26,88,1317-1325`);
  - part/footer headers carry `format_version` and reject mismatches
    (`crates/backend/access/pgrcolumnar/pgrc_format/src/part.rs:204,267-271,430-434`);
  - sidecar envelope `magic = "PRCS"` checks `version == FORMAT_VERSION`
    (`crates/backend/access/pgrcolumnar/pgrc_format/src/sidecar.rs:19,215-222`);
  - auxiliary formats have their own versions: `SECTIONS_VERSION = 2`
    (`sections.rs:30`), `FACTS_VERSION = 2` (`facts.rs:37`),
    `STATS_PAYLOAD_VERSION = 1` (`sidecar.rs:270-272`),
    `RUNS_VERSION = 1` (`sortrun.rs:25`), `rowmap::VERSION = 1`
    (`rowmap.rs:53`).
- `pgrcolumnar` is a table access method registered by name
  `pgrcolumnar`: a user-minted `CREATE ACCESS METHOD pgrcolumnar TYPE TABLE
  HANDLER heap_tableam_handler` row is recognized by `pg_am.amname ==
  "pgrcolumnar"` (`crates/backend/access/pgrcolumnar/pgrc_am/src/lib.rs:12-18`;
  `crates/backend/utils/cache/relcache/src/build.rs:56-61`; README
  registration instructions `README.md:215-224`). It must exist in each
  database that has columnar tables. Official PG18 `pg_dump` dumps user-defined
  access methods (`crates/postgres-18.6-reference/src/bin/pg_dump/pg_dump.c:14231-14276,6408-6460`);
  this is a code-reading fact, not yet an exercised upgrade drill.
- Table data lives in a per-table directory sibling of the main-fork path; the
  main fork is a normal empty smgr file
  (`crates/backend/access/pgrcolumnar/pgrc_am/src/lib.rs:20-28`).
- **Known breaking change v0.3.x → v0.4:** a v0.3.x columnar table is detected
  as a main-fork segment file whose first 8 bytes equal `V1_MAGIC`
  (`0x6362_7374_6f72_6531` stored little-endian;
  `crates/backend/access/pgrcolumnar/pgrc_am/src/dirpath.rs:188-203`).
  `refuse_v1_format()` refuses it with SQLSTATE `0A000` and message
  `pgrcolumnar: table "<name>" is in the v0.3.x columnar format, which this
  server does not read`, hint `Dump pgrcolumnar tables with the v0.3.x binary
  before upgrading, and restore them after.`
  (`crates/backend/access/pgrcolumnar/pgrc_am/src/lib.rs:152-166`). The
  comment notes DROP TABLE still works (`:152`). README confirms the breaking
  requirement (`README.md:141-144,248-250,416`). No in-place reader or
  migration code for v0.3 columnar data exists in this tree.

**Resolved (W173 live v0.3.1 → v0.4 evidence):** real commit `1bc8065fa9`
(`v0.3.1`) shipped only the `postgres` binary (no `initdb`, `psql`, or
`pg_dump`); its README used official PostgreSQL 18 `initdb`/`psql`. Starting
v0.3.1 on an official PG18.7 initdb cluster (`PG_VERSION=18`,
`catalog_version_no=202506291`, no `PGRUST_FORMAT` marker) and using official
PG18.7 `pg_dump -Fc`/`pg_restore` via `logical_upgrade.sh` successfully
restored ordinary tables/constraints/indexes/views/sequences/jsonb/UTF-8 and
a v0.3 `pgrcolumnar` table into a fresh v0.4 cluster (`PGRUST_FORMAT` valid,
new per-table `pgrc_*` layout; source/target snapshots matched). Direct v0.4
startup on a copy of the columnar-bearing v0.3.1 dir read ordinary tables and
refused columnar SELECT/INSERT/UPDATE/DELETE with SQLSTATE `0A000` (`V1_MAGIC`
hint); `pg_checksums --check` refused the old file read-only. Old v0.3.1
`UPDATE`/`DELETE` on columnar were unsupported (`XX000 pgrcolumnar does not
support system columns`) and no `pgrc_flush` SQL helper existed. Evidence:
`docs/production/upgrade-live-results.md` (W173), artifact root
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/`.

**Open question (format spec availability):** source comments cite
`docs/design/pgrc-format.md`, `docs/design/pgrcolumnar-v2.md`,
`docs/design/pgrcolumnar-impl.md`, and `docs/design/lanev3-m3-chunks.md`, but
those files are not present under `docs/design/` in this checkout. Publish the
format spec and the version-bump procedure for `FORMAT_VERSION` and the
auxiliary versions before relying on the freeze contract.

### 2.5 Extensions

- pgrust does not load C shared objects (`dlopen` is carved out;
  `docs/design/carve-ratifications.md` §2). Extensions are in-tree Rust ports
  installed via `CREATE EXTENSION` from vendored SQL/control files. Replacements
  are installed by upstream extension version, not pgrust version:
  `default_version` in control files, with update scripts for
  `ALTER EXTENSION UPDATE` (`crates/backend/commands/extension/src/alter.rs`,
  `.../script.rs`).
- Extension control files are searched in a staged `share/extension` beside the
  binary and in `PGRUST_PGSHAREDIR/extension` / `extension_control_path`
  (`crates/backend/commands/extension/src/control.rs:61-118`;
  `crates/backend/utils/misc/guc_tables/src/tables.rs:2293`). The repository
  has 50 `*.control` files under `crates/contrib/*/extension` and
  `crates/pl/*/extension`; shipped builds stage the feature-enabled subset
  (`README.md:326-340`).
- Verified default versions (examples; source of truth is each control file):
  `pg_cron` 1.6, `vector` (pgvector) 0.8.5, `pg_stat_statements` 1.12,
  `pg_trgm` 1.6, `hstore` 1.8, `pgcrypto` 1.4, `postgres_fdw` 1.2,
  `plpgsql` 1.0, `amcheck` 1.5, `pageinspect` 1.13 (`crates/contrib/*/extension/*.control`,
  `crates/pl/plpgsql/extension/plpgsql.control`). `pg_cron` 1.6 inclusion is
  called out in `README.md:415`.
- **Extension upgrade semantics:** logical restore issues `CREATE EXTENSION`
  using the target release's `default_version`; it does not preserve an older
  installed `extversion` unless an update path is used. A pgrust upgrade can
  therefore change extension versions independently of the pgrust binary
  format. Verify installed vs target `default_version` with the preflight tool
  and rehearse before cutover.

### 2.6 Upgrade tooling present and absent

- Release tarballs ship `bin/postgres`, `bin/initdb`, `bin/psql`,
  `bin/pg_controldata`, `bin/pg_checksums`, `bin/pg_waldump`, and `share/`
  (W108/W117/W120 packaging contract in `docs/release/process.md`,
  `scripts/release/build_release.sh`, and `RELEASE_CHECKLIST.md`; the root
  `README.md` tool list was updated in W117/W120). The repository Docker image retains official
  PG18 client tools for operators (`README.md:148-156`), while the Docker Hub
  image description says only `psql` remains as a C component (verify the
  image; `docs/runbooks/backup-restore-pitr.md:70-81`).
- There is **no pgrust `pg_upgrade`**, `pg_ctl`, `pg_basebackup`,
  `pg_verifybackup`, `pg_rewind`, `pg_dump`, or `pg_restore` in the release
  artifacts. Logical migration tooling uses official PG18 client tools:
  `scripts/ops/logical_upgrade.sh` (source pgrust 0.4 or native PG18 UTF8 ->
  new pgrust target; refuses non-UTF8 source databases before dump/target
  creation; optional `--globals` via `pg_dumpall --globals-only` (or
  `--roles-only` when tablespaces are mapped) and
  `--metadata` requiring `--globals` for database owners/ACLs/comments/
  settings plus object owners/privileges/comments/publications; W191
  `--tablespace-map OLD=NEW --tablespace-dir NEW=ABS_DIR` explicitly migrates
  non-default tablespaces (target tablespaces created fresh, DDL rewritten,
  placement/owners verified; unmapped refused) and
  `--slot-mode/--subscription-mode manifest --replication-plan FILE` records
  slots/subscriptions into a mode-0600 redacted plan for manual recreate
  (defaults refuse; never auto-copied, `pg_dump --no-subscriptions`); default
  warns when metadata/roles are not migrated; live-validated native PG18.7
  -> pgrust 0.4 in W174/W177/W191) and `scripts/ops/native_pg_migrate.sh`
  (pgrust 0.4 / PostgreSQL 18 source -> brand-new native PG18 target, official
  `pg_dump`/`pg_restore`/`initdb`/`psql`, optional `--globals` via
  `pg_dumpall` and `--metadata` requiring `--globals`, fail-closed
  `pgrcolumnar` refusal by default with explicit `--convert-columnar-to-heap`
  plain-SQL heap conversion, unsupported-extension refusal, W191
  tablespace-map / slot+subscription-manifest handling as above,
  verification including row counts/checksums/
  sequences/views/indexes/constraints/extensions/LOs/roles, metadata and
  tablespace placement;
  offline tests `scripts/ops/test_native_pg_migrate.sh` 68 cases,
  live-validated in W174/W177/W191 both directions). `pg_checksums` (`crates/bin/pg_checksums`; package
  `pg_checksums_cli`) was added to the release tarball (W117),
  `pg_controldata` was added in W108 (integrated into `preflight_upgrade.sh`),
  and `pg_waldump` (`crates/bin/pg_waldump`; package `pg_waldump_cli`) was
  added in W120 (preflight reports its availability/version only).
  `docs/production/GOALS.md:40-45` and
  `docs/runbooks/backup-restore-pitr.md:49-57` still list the pre-W108
  tool set where they pin it by hand.
- Binary-upgrade scaffolding exists in the server: postmaster/standalone `-b`
  sets `IsBinaryUpgrade` (`crates/backend/postmaster/postmaster/src/main_entry.rs:365`,
  `crates/backend/tcop/postgres/src/switches.rs:220-225`), a
  `pg_upgrade_support` crate implements `binary_upgrade_*` setters and OID /
  relfilenumber overrides (`crates/backend/utils/adt/pg_upgrade_support/src/lib.rs`),
  and `postgres -V` keeps the PostgreSQL version string for tool probing. The
  vendored C reference tree contains `src/bin/pg_upgrade` only as read-only
  context (`crates/README.md:20`). **This scaffolding is not a supported
  operator upgrade path**: no pgrust `pg_upgrade` executable, `pg_ctl`, or
  end-to-end drill exists, and pgrust-specific catalog/storage objects are not
  handled by native `pg_upgrade`.

## 3. Versioning policy proposal

### 3.1 Separate version domains

1. **pgrust release version (SemVer 2.0.0):** normalize `PGRUST_VERSION` to
   `MAJOR.MINOR.PATCH[-prerelease][+build]` (for example `0.4.0-beta.1`), with
   the build id carried separately. `0.x` is pre-1.0: minor releases may contain
   breaking user-visible changes, but they must still follow §3.3 format rules
   and publish an upgrade path.
2. **PostgreSQL compatibility version:** `PG_COMPAT_VERSION` (currently
   `18.6`), exposed as `server_version = 18.6` and `server_version_num = 180006`.
   Changing the PostgreSQL major/minor compatibility target is a release-level
   event and requires a compatibility matrix + logical dump/restore path; it is
   not an in-place format change.
3. **Data/WAL format identity:** the tuple of:
   - `PG_VERSION` major (`18`),
   - `PG_CONTROL_VERSION` (`1800`),
   - `CATALOG_VERSION_NO` (`202506291`),
   - `XLOG_PAGE_MAGIC` (`0xD118`),
   - `PG_DATA_CHECKSUM_VERSION` (`1`),
   - pgrust WAL resource-manager extension set (`RM_PGRC_ID = 150` and record
     info values),
   - `pgrcolumnar` `FORMAT_VERSION` (`1`) plus auxiliary persistent format
     versions,
   - the explicit persisted `PGRUST_FORMAT` marker tuple
     (`marker_version=1`, `pgrust_format_version=1`, `pg_compat_version=18.6`,
     `pg_control_version=1800`, `catalog_version_no=202506291`,
     `xlog_page_magic=0xD118`, `pgrc_format_version=1`),
   - installed extension default versions (separate extension lifecycle; not
     part of the pgrust binary format tuple but part of a release's logical
     compatibility).
4. **Build id:** commit/build provenance only; never a format identifier.

**Explicit persisted format marker (implemented):** `PGDATA/PGRUST_FORMAT` is
written by pgrust `initdb` and checked by the server, preflight, and
`pg_combinebackup`:

- **Current tuple:** the seven LF-terminated `key=value` fields shown in §2.2.
  `marker_version` versions the marker file schema itself;
  `pgrust_format_version` is the pgrust-specific persisted data format version;
  the remaining fields pin PostgreSQL compatibility, control/catalog/WAL magic,
  and the pgrcolumnar format version. All are defined once in
  `crates/backend/utils/init/miscinit/src/pgrust_format.rs`; `miscinit` tests
  assert `pg_compat_version` matches `guc_tables::consts::PG_COMPAT_VERSION`.
- **Check paths:** `initdb` writes the marker before `test_config_settings`
  (`postgres --check`) and bootstrap, so a freshly initialized directory passes
  its own startup checks. `ValidatePgrustFormat()` is called from
  `checkDataDir()` for postmaster, bootstrap/`--boot`, `--single`, and
  `--check`. `preflight_upgrade.sh` reports `datadir.pgrust_format` and JSON
  metadata `pgrust_format_status`/`pgrust_format_detail` without mutating the
  directory. `pg_combinebackup` validates every input backup directory before
  combining (the marker file is copied with the rest of the data directory).
  Logical dump/restore tools copy user databases, not the source data
  directory; `logical_upgrade.sh` creates a fresh target directory with the
  target `initdb`, which writes the target marker.
- **Compatibility/rejection semantics:** a missing marker is accepted as the
  legacy PostgreSQL 18.6/native/pre-marker pgrust baseline (preflight emits a
  WARN so the weaker guarantee is explicit; server startup stays silent and
  never writes the marker). A present marker with invalid UTF-8, oversize
  content, malformed lines, unknown/duplicate/missing fields, or invalid values
  is refused with a typed non-panicking "data directory format marker is
  invalid" FATAL (preflight FAIL). A well-formed marker with an unsupported
  `marker_version`, newer/older `pgrust_format_version`, or mismatched tuple
  field is refused with "database files are incompatible with server" and a
  dump/restore/matching-binary hint (preflight FAIL). Unknown keys are rejected
  fail-closed.
- **Bump rules:** bump `MARKER_VERSION` only for a marker-file schema/syntax
  change; bump `PGRUST_FORMAT_VERSION` (monotonic, never reused) for any
  pgrust-specific persisted format change not captured by the PostgreSQL tuple;
  when an authoritative server constant changes (`PG_COMPAT_VERSION`,
  `PG_CONTROL_VERSION`, `CATALOG_VERSION_NO`, `XLOG_PAGE_MAGIC`, or
  `pgrc_format::FORMAT_VERSION`), update and release-note the marker tuple in
  the same change. Because pre-marker pgrust binaries do not read
  `PGRUST_FORMAT`, any release that bumps the marker for an incompatible
  on-disk change must ALSO bump a legacy-checked member (for example
  `CATALOG_VERSION_NO` or `pgrc_format::FORMAT_VERSION`) so pre-marker binaries
  also fail cleanly; marker-aware binaries reject new/unknown markers directly.
- **Remaining marker limits:** the marker is not exposed through SQL
  `pg_control_*` functions and no cross-version marker-bump drill has been run
  yet; the logical upgrade runbook still relies on preflight as the source
  compatibility gate.
- **D3150 `WALGEN` generation stamp (additive, no format-version bump):**
  `ManifestHeader::reserved` bit 1 (`MANIFEST_RESERVED_WALGEN`, currently
  written by logged publishers; older binaries ignore the reserved field) marks
  a generation whose publish emitted `XLOG_SMGR_TABLE_DIR_GEN` and wrote
  `dir/WALGEN`. The loader requires and validates `WALGEN` (shape, committed
  generations present against manifests/parts, publisher/base chain, stale
  stamp) for any directory whose manifests carry that bit; a missing/corrupt/
  mismatched stamp is a typed `ERRCODE_DATA_CORRUPTED` load refusal. Legacy
  pre-D3150 directories (bit clear, including unlogged/no-WAL publishes) keep
  `WALGEN` optional so existing v0.4 data directories remain readable without
  a migration. Removing `WALGEN` from a stamped directory is detected; the bit
  is inherited by later publishes. No persisted format tuple member changes
  (reserved field was already on the wire), so no `PGRUST_FORMAT` bump is
  required; a future change to the bit's semantics or stamp encoding would
  need the normal format-version review.

### 3.2 What patch / minor / major may change

| Release kind | May change | Must not change | Upgrade / downgrade stance |
|---|---|---|---|
| Patch (`x.y.Z`) | Bug fixes, docs, tests, performance; non-format code; GUC defaults only if compatible with existing configs | Any format tuple member, catalog layout, WAL magic/rmgr IDs, columnar format versions, existing extension SQL/version meaning | In-place binary swap on stopped data dir allowed. Rolling back to the previous patch binary is allowed as long as the newer binary wrote no new persisted format state. |
| Minor (`x.Y.0`, format unchanged) | Features that do not alter persisted layout, new optional GUCs/views/functions, new additive extension versions with update scripts, new optional WAL record types only if old readers can cleanly reject/ignore per documented rule | Silent changes to existing on-disk/catalog/columnar layout; changes that make old binaries misread existing files | In-place binary swap allowed **only if** every format-tuple member is unchanged and release notes/`preflight_upgrade.sh` confirm it. Rollback to old binary is allowed until a feature writes new persisted state; otherwise restore the pre-upgrade snapshot. |
| Minor or major with format change | Bumps at least one format-tuple member (catalog version, control version, WAL magic, columnar format version, or an added explicit format version) | Reusing a format version number; silently reading an older/newer incompatible version | New data directory + logical dump/restore (or a future validated migration tool) required. Old binaries must fail cleanly on the new format (current behavior for control/catalog/columnar version checks). Rollback = restore pre-upgrade snapshot/dump. |
| Major (`X.0.0`) or PostgreSQL-major rebase | Any format/control/catalog/WAL change; PostgreSQL compatibility version change | — | Logical dump/restore only; no in-place upgrade; publish new format matrix and rehearsal drill. |

Additional rules:

- **Format version numbers are monotonic and never reused.** Readers must
  continue to reject unknown values with typed, non-panicking errors (current
  `pgrc_format` behavior, `PGRUST_FORMAT` validation, and control-file FATAL
  checks).
- **Every format change updates the `PGRUST_FORMAT` tuple** (see §3.1 bump
  rules): `PGRUST_FORMAT_VERSION`/`MARKER_VERSION` as appropriate plus any
  changed PostgreSQL/pgrc tuple field, and a legacy-checked member
  (`CATALOG_VERSION_NO` or `pgrc_format::FORMAT_VERSION`) when pre-marker
  binaries must also refuse the new data.
- **Derived/rebuildable files** (e.g. relcache init file, planner/statistics
  caches, logical snapbuild spill files) are not part of the stable user-data
  format guarantee; they may change in any release and are rebuilt, but if a
  release persists new user-visible state in a derived-looking file, it must be
  treated as format.
- **Extensions version independently.** A pgrust release may advance an
  in-tree extension's `default_version` if its update scripts exist and the
  extension can be upgraded by `ALTER EXTENSION UPDATE`; release notes must
  list changed default versions. Restore installs the target release's default
  version; no automatic extension downgrade is promised.

### 3.3 Upgrade path matrix

| From → To | Supported? | Method | Constraints / notes | Rollback |
|---|---|---|---|---|
| Same pgrust version, restart | Yes | Stop (`SIGINT`/`SIGTERM`) and start same binary/data dir | Normal crash/restart path; take backup first for risky maintenance | n/a |
| pgrust patch/hotfix, format tuple unchanged | Yes | In-place binary + `share/` swap on gracefully stopped data dir | Verify `--version`, `initdb --version`, share tree, format tuple; release notes must state format unchanged | Stop, restore old binary tree + share, restart same data dir (if no new format state written) |
| pgrust minor, format tuple unchanged | Yes (conditional) | In-place binary + `share/` swap | Only when preflight/release notes show all format identifiers unchanged; test new release on disposable copy first | Old binary rollback until a new-format feature is used; otherwise pre-upgrade snapshot |
| pgrust N → N+1 with any format change (including v0.3 → v0.4 columnar) | Via logical dump/restore only | New data dir with target `initdb`/`postgres`; official PG18 `pg_dump -Fc` from source server (W173 verified v0.3.1); verify checksums; manual cutover (`scripts/ops/logical_upgrade.sh`) | No native `pg_upgrade`; W173 verified v0.3.1 source (only `postgres` shipped; official PG18 initdb/psql/pg_dump) restores ordinary + v0.3 `pgrcolumnar` into fresh v0.4; in-place v0.4 refuses v0.3 columnar (`0A000`); target UTF8; globals/roles/tablespaces not covered by per-DB script | Old data dir and old binary retained untouched; W173 rollback restarted v0.3.1 on clean snapshot with data/columnar/role intact; restore snapshot/dump if old dir was modified |
| Native PostgreSQL 18 → pgrust 0.4-beta | Yes for UTF8 logical migration (W174/W177 live-validated on PG18.7 source -> pgrust 0.4); base format claim/possible in-place copy start remains unvalidated for production | Recommended: read-only `scripts/ops/preflight_upgrade.sh` (native flavor handled; missing `PGRUST_FORMAT` WARN; offline read-only manifest verified) then official PG18 `pg_dump -Fc`/`pg_restore` into new pgrust `initdb` cluster via `scripts/ops/logical_upgrade.sh --dry-run` then real run; optional `--globals --metadata` for roles/metadata | Only UTF8 databases connect; non-UTF8 source DBs are WARNed by preflight and refused by `logical_upgrade.sh` before dump/target creation (convert to UTF8 first); pgrust extensions are in-tree replacements (native C extensions unavailable); without `--globals --metadata` roles/database owners/ACLs/comments/settings are not migrated and scripts warn; with `--globals --metadata` W177 live-validated roles/role settings, DB owner/ACL/comment/settings, schema/table/view/sequence/function owners/grants/comments, publications, LOs/extensions; W191 live-validated explicit `--tablespace-map/--tablespace-dir` migration (placement/owners preserved, unmapped refused) and slot/subscription manifest plans (0600, conninfo redacted, manual recreate; default refuse) before dump/target writes; W174 verified types/enum/domain/JSONB/arrays/bytea/FKs/views/sequences/indexes/comments/LOs/pgcrypto+hstore+uuid-ossp | Keep native data dir/server untouched; pgrust is replica/query engine in current wedge; native PG18 remains source of truth; stop temp pgrust target and apply manual cutover/rollback per runbook |
| pgrust 0.4-beta → native PostgreSQL 18 | Yes for logical migration (W174/W177/W191 live-validated to native PG18.7 target) | `scripts/ops/native_pg_migrate.sh` official PG18 `pg_dump -Fc`/`pg_restore` into new native `initdb` cluster (private socket/new port), optional `--globals` via `pg_dumpall --globals-only` and `--metadata` requiring `--globals`, `--dry-run`/`--check`; verify counts/checksums/sequences/views/indexes/constraints/extensions/LOs/roles/metadata | `pgrcolumnar` tables fail closed by default before any dump/target write; `--convert-columnar-to-heap` explicitly converts plain columnar tables to native heap plain SQL (refuses columnar reloptions/partitioned columnar; manual export remains for those), never silently dropped, and preserves owners/grants when `--metadata`; unsupported pgrust-only extensions fail closed (pgcrypto/hstore/uuid-ossp supported when target extension files exist); without `--globals --metadata` database owners/ACLs/comments/settings and roles are not migrated and warn; with `--globals --metadata` W177 live-validated roles/role settings, DB owner/ACL/comment/settings, schema/table/view/sequence owners/grants/comments, publications; W191 live-validated mapped tablespaces (placement preserved) and slot/subscription manifest plans (default refuse, never auto-copied); no knowledge of `RM_PGRC_ID = 150` WAL; never hand a pgrust data dir with pgrust objects to native PG18 | Keep pgrust data dir/old binaries untouched and exported dumps; stop temp native target; rollback by returning to pgrust copy or restoring pre-upgrade backup |
| Any → any via logical dump/restore fallback | Yes, with caveats | Official PG18 `pg_dump -Fc --no-subscriptions` per database + `pg_restore` into a new target cluster (`scripts/ops/logical_upgrade.sh` for pgrust target; `scripts/ops/native_pg_migrate.sh` for native target); optional `--globals --metadata` on both scripts; W191 optional `--tablespace-map/--tablespace-dir` and slot/subscription `manifest`+`--replication-plan`; verify counts/checksums/objects/metadata/tablespace placement | RPO = dump snapshot per database; default restore uses `--no-owner --no-privileges --no-tablespaces` and warns; `--metadata` requires `--globals` and restores/verifies database owner/ACL/comment/settings and object owners/privileges/comments/publications; unmapped non-default tablespaces and default-mode replication slots/subscriptions are refused before any dump/target write (mapped tablespaces migrated; slots/subscriptions recorded in a 0600 redacted plan for manual recreate, never auto-copied); password hashes live only in mode-0600 globals SQL artifacts; pgrust-specific columnar/extensions require policy above; maintenance window/quiesce writes for final cutover | Old data directory/binaries remain; always keep pre-upgrade snapshot and dumps until rollback window closes |

**Native PostgreSQL 18 baseline details:**

- Both trees use `PG_CONTROL_VERSION = 1800`,
  `CATALOG_VERSION_NO = 202506291`, `XLOG_PAGE_MAGIC = 0xD118`,
  `blcksz = 8192`, and checksum version 1
  (`crates/common/controldata_utils/src/lib.rs:14-19`,
  `crates/backend/access/transam/transam_xlog/src/lib.rs:66`,
  `crates/backend/access/transam/transam_xlog/src/bootstrap.rs:26`;
  reference files cited in §2.2–§2.3).
- A native PG18 initdb cluster starts under pgrust per README/carve docs, but
  any non-UTF8 database is refused, and native C extensions cannot load in
  pgrust. Test on a disposable copy and prefer logical restore for production
  cutovers. W174 live-validated the logical path in both directions on a
  Linux arm64 Docker `postgres:18` fixture (native PG18.7 UTF8 source ->
  pgrust 0.4; pgrust 0.4 ordinary+columnar -> native PG18.7 with default
  columnar refusal and explicit heap conversion), including preflight
  native flavor/offline read-only manifest, roles via `--globals`, LO/UTF8/
  extensions and non-UTF8 refusal; W177 added/validated `--globals
  --metadata` metadata fidelity and tablespace/slot/subscription fail-closed
  guards; W191 adds explicit tablespace mapping and redacted slot/subscription
  manifest plans on both scripts (fail-closed defaults retained), live-validated
  both directions on arm64 Docker; see `docs/production/upgrade-live-results.md`
  W174/W177/W191. Production
  cutover, scale/timing, x86_64/hosted CI, and non-UTF8 conversion remain
  open.
- Do **not** use native `pg_upgrade` against pgrust data directories. Although
  pgrust has binary-upgrade scaffolding and mimics `postgres -V`, no `pg_upgrade`
  binary is shipped and no drill validates cross-version handling of pgrust
  catalogs, columnar store, or WAL.

## 4. Pre-upgrade checklist

Run `scripts/ops/preflight_upgrade.sh` (read-only) and archive its human/JSON
output before every upgrade; fix all `FAIL` items and review every `WARN`.
The checklist below covers decisions the tool cannot make:

- [ ] Change ticket approved: owner, reviewer, maintenance window, freeze
      start/end, rollback decision point and timeout, communication plan.
- [ ] Record current deployment: `postgres --version`, `postgres -V`,
      `initdb --version`, binary paths/checksums, `share/` tree, service unit /
      supervisor, `SELECT version()`, `SHOW server_version_num`, current
      format tuple, installed extensions and versions, columnar tables
      (`pg_am.amname = 'pgrcolumnar'`), roles/tablespaces/replication slots.
- [ ] Run preflight against the stopped/live data directory with
      `--data-dir`, `--pgrust-bin` (target), `--current-pgrust-bin`, `--pg-bin`
      (official PG18 tools), `--target-dir` (new datadir/dump/target parent),
      and online connection options if the source is reachable. Archive the
      `--json` report. Expected ranges: `PG_VERSION` 18,
      `pg_control_version = 1800`, `catalog_version_no = 202506291`,
      `data_checksum_version = 1` (WARN if 0), valid WAL segment size, UTF8
      databases, target release compatibility 18.6. `datadir.control_crc`
      must be PASS (CRC32C verified via `pg_controldata` when supplied/found or
      the built-in read-only probe; a CRC mismatch is FAIL).
      `datadir.controldata_tool` is PASS with the tool, WARN if only the
      built-in probe ran (review or supply `--pg-controldata`/`PG_CONTROLDATA`),
      FAIL for an explicit missing/incompatible tool or tool warnings.
      `datadir.pgrust_format`
      must be PASS (`PGRUST_FORMAT` present and matching the current tuple) or
      an explicitly reviewed WARN for the legacy/native/pre-marker absent-marker
      baseline; malformed, newer, older, or mismatched markers are FAIL.
- [ ] Determine whether the release changes any format identifier. If yes,
      plan logical dump/restore; do not perform an in-place binary swap.
- [ ] Take a fresh verified backup: logical dump of **every** database
      (`scripts/ops/backup_logical.sh` or target-release
      `logical_upgrade.sh` dump), `pg_dumpall --globals-only` for roles/globals,
      `.sha256` verification, offsite copy. For in-place or rollback safety,
      also take a stopped data-directory copy (with the old binary/share tree)
      and checksum it.
- [ ] Run a restore drill (`scripts/ops/restore_drill.sh`) on the disposable
      target / new release copy; measure RTO/RPO; verify representative table
      counts, checksums, extension upgrades, columnar tables, and application
      SQL. Do not use production data dir as the drill target.
- [ ] Check resources: free space on `PGDATA`, new datadir/dump destination
      (logical dumps + restored cluster can exceed source size), WAL/archive
      volumes, inodes, memory/thread limits (`RUST_MIN_STACK=33554432`,
      stack limit `65520` KiB, `io_method=sync`, `max_stack_depth=60000`).
- [ ] Quiesce writes and long DDL/transactions before the final dump/cutover;
      record known active sessions/jobs; confirm no schema migration in flight.
- [ ] For v0.3 → v0.4 columnar: stop/avoid in-place open; confirm v0.3 dump
      tooling is available; rehearse dump/restore into a disposable v0.4
      cluster; verify all columnar tables and row counts/checksums.
- [ ] Record rollback artifacts and procedure: old data dir path (never
      overwrite/delete), old binary/share tree, pre-upgrade snapshot location
      and SHA-256, verified dumps, rollback owner and decision criteria.
- [ ] Confirm target release notes state: format tuple unchanged (for in-place)
      or required dump/restore; extension default version changes; changed
      GUCs; known issues.

## 5. Rollback strategy

General rules:

1. **Preserve evidence first.** Stop the new server gracefully; never delete or
   overwrite the old or new data directory, WAL, logs, or dumps. Do not delete
   WAL/data files to "repair" startup.
2. **In-place binary-swap rollback (format unchanged):** stop new server, stop
   new service/supervisor, restore the previous `/opt/pgrust` binary + `share/`
   tree (or point service back to it), start on the same data directory, verify
   `version()`, health checks, table counts/checksums. Only valid if the new
   binary did not write a newer format. If it may have, restore the pre-upgrade
   stopped snapshot to a **new** directory and start the old binary there.
3. **Logical-upgrade rollback:** the old data directory and old binary were
   never modified by `logical_upgrade.sh`; stop the new server (if cut over),
   point service/config back to the old binary and old data dir, start, verify,
   and redirect clients. If online writes occurred between the dump snapshot
   and freeze, they exist only in the old data dir; freeze writes before the
   dump or repeat the final dump to avoid divergence. Keep the new data dir
   and verification logs for diagnosis.
4. **Format-change / corruption rollback:** restore the verified pre-upgrade
   stopped snapshot or latest logical dump (`pg_dumpall --globals-only` +
   per-DB dumps) into a fresh directory using the old binaries; never run an
   old binary against a newer-format directory. For native PG18 source-of-truth
   recovery, follow `docs/runbooks/backup-restore-pitr.md` §5/§8 (PITR/restore
   to new instance, then cut over).
5. **Extensions:** rollback to the old binary restores the old extension code,
   but extension catalog objects/versions may already have been updated by
   `ALTER EXTENSION UPDATE`/target default; restore the pre-upgrade snapshot if
   extension schemas are incompatible. No automatic extension downgrade is
   promised.

## 6. Explicit TODO / open questions

1. **Explicit format marker (implemented; remaining follow-ups):**
   `PGDATA/PGRUST_FORMAT` is written by `initdb`, validated by server
   `checkDataDir()` (`miscinit`) at startup, reported by
   `preflight_upgrade.sh`, and validated by `pg_combinebackup`; the
   authoritative tuple/parser/bump rules live in
   `crates/backend/utils/init/miscinit/src/pgrust_format.rs` and §3.1.
   Unit tests cover initdb rendering/writing, strict parsing, newer/older/
   malformed/mismatched rejection, valid/legacy acceptance, and combinebackup
   validation; `scripts/ops/test_preflight_upgrade.sh` covers offline
   preflight PASS/WARN/FAIL cases. Remaining: live re-run of preflight on a
   newly initialized pgrust cluster plus a two-version marker-bump/old-binary
   refusal drill; marker is not exposed in SQL `pg_control_*` output.
2. **Constant drift (resolved):** `types_core::fmgr::PG_VERSION_NUM` now equals
   `guc_tables::consts::PG_VERSION_NUM = 180006` and `PG_COMPAT_VERSION = "18.6"`;
   `miscinit`'s compile-time guard and test prevent recurrence.
3. **Wired compatibility gates:** scripts referenced for native initdb/boot
   verification (`scripts/native-initdb-e2e.sh`, `scripts/native-boot-e2e.sh`)
   are absent from this checkout (`docs/production/verification-gaps.md:60-65`);
   add CI/drill coverage for pgrust ↔ native PG18.6 base data-dir compatibility
   and WAL behavior.
4. **Native PG18 ↔ pgrust scope:** W174 resolved the logical-interop
   question for UTF8 databases in both directions (official PG18
   `pg_dump`/`pg_restore` via `logical_upgrade.sh` / `native_pg_migrate.sh`,
   with non-UTF8 refusal, columnar fail-closed/default and explicit heap
   conversion, `--globals --metadata` roles/database/object metadata
   fidelity on both tools, and tablespace/slot/subscription fail-closed
   guards in W177); see `docs/production/upgrade-live-results.md` W174/W177.
   Still open: cross-reading
   data dirs/WAL in production, custom `RM_PGRC_ID = 150` WAL and
   pgrcolumnar data remain pgrust-only; decide whether
   `pg_basebackup`/physical replication between native PG18 and pgrust is
   ever supported (current wedge says native PG18 is source of truth;
   pgrust basebackup/PITR is experimental and gated).
5. **v0.3 → v0.4 tooling (resolved W173; remaining coverage):** v0.3.1
   shipped only `postgres`; use official PG18 `initdb`/`psql`/`pg_dump` with
   the v0.3.1 server and restore into a fresh v0.4 cluster (W173 verified
   ordinary data and a v0.3 `pgrcolumnar` int/text/date table; counts,
   checksums, sequences and views matched). Still rehearse additional
   columnar reloptions/type combinations and large/multi-segment tables.
6. **Logical upgrade drill:** official PG18 `pg_dump`/`pg_restore` with
   pgrust source and target including `CREATE ACCESS METHOD pgrcolumnar`,
   columnar data/indexes/`sorted_by` reloptions, extensions and
   `pg_extension_update_paths` is partly covered: W26 same-release pgrust 0.4
   round-trip; W173 real v0.3.1 → v0.4 `--all-databases` run (ordinary + v0.3
   columnar table/access method, checksum verification, dump list, failed
   partial restore, rollback); W174 native PG18.7 ↔ pgrust 0.4 UTF8 logical
   migration live (preflight read-only manifest, multiple DBs, types/JSONB/
   arrays/FKs/views/sequences/indexes/comments/LOs/pgcrypto/hstore/uuid-ossp,
   roles/DB/object metadata via `--globals --metadata` on both targets
   (W177 live-validated both directions, tablespace/slot/subscription
   refusal), non-UTF8 LATIN1 refusal, columnar default refusal and explicit
   `--convert-columnar-to-heap` conversion verified as heap AM). Still open:
   extension version-difference
   `ALTER EXTENSION UPDATE` drill, `sorted_by`/reloption/partitioned columnar
   conversion or manual export drill, large-scale/timing/cutover, and hosted
   CI wiring.
7. **Binary upgrade decision:** pgrust has `-b`/`IsBinaryUpgrade` and
   `pg_upgrade_support` but no supported `pg_upgrade`; decide under GOAL G4
   whether to build/validate native or in-tree upgrade tooling, or explicitly
   document/fence binary-upgrade mode as unsupported for operators.
8. **Columnar format documentation:** add the missing `pgrc-format.md` /
   `pgrcolumnar-v2.md` design docs to the repo; document `FORMAT_VERSION` and
   auxiliary version (`SECTIONS_VERSION`, `FACTS_VERSION`,
   `STATS_PAYLOAD_VERSION`, `RUNS_VERSION`, `rowmap::VERSION`) bump/compat
   policy and reader behavior for unknown versions.
9. **Extension lifecycle:** publish a release compatibility table of in-tree
   extension `default_version`s (full vs minimal build feature gates), update
   paths, and downgrade stance; validate `pg_dump` restore when source and
   target default versions differ.
10. **Offline verification tools (pg_controldata, pg_checksums, and pg_waldump packaged):**
    pgrust provides the read-only `pg_controldata` CLI
    (`crates/bin/pg_controldata`; package `pg_controldata_cli`), which
    validates control-file CRC and WAL segment size, prints PG18
    `pg_controldata` fields, and reports a present `PGDATA/PGRUST_FORMAT`
    marker without modifying the data directory. W108 stages it as
    `bin/pg_controldata` in release tarballs (build script, release workflow
    build/verify/smoke steps, `assemble_release_assets.sh` manifest/validation,
    checklist/process docs) and
    `scripts/ops/preflight_upgrade.sh` now verifies the control-file CRC
    read-only: it invokes `pg_controldata` when supplied
    (`--pg-controldata`/`PG_CONTROLDATA`) or found beside
    `--pgrust-bin`/`--current-pgrust-bin`/`--pg-bin`, treats its CRC warning
    (exit code 0 in PG) as FAIL, and otherwise runs a built-in bash/od CRC-32C
    probe (recording a WARN that the tool cross-check was skipped). This was
    validated locally with synthetic fixtures, offline script tests, and a
    fixture packaging run; a hosted release-tag run and a live preflight run
    against a real pgrust data directory with the packaged binary have not
    been executed here.
    The `pg_checksums` CLI (`crates/bin/pg_checksums`; package
    `pg_checksums_cli`, built with `cargo build --locked -p pg_checksums_cli`)
    implements PG18-compatible offline `--check` (default, read-only),
    `--enable`, `--disable`, `-D/--pgdata` or positional DATADIR/`PGDATA`,
    `-f/--filenode`, `-N/--no-sync`, `-P/--progress`, `-v/--verbose`,
    `--sync-method` (`fsync` only; `syncfs` is rejected explicitly), `-V/--version`,
    and `-?/--help`. It is staged as `bin/pg_checksums` in release tarballs
    (W117; `scripts/release/build_release.sh`, `.github/workflows/release.yml`,
    `assemble_release_assets.sh`), with a fresh-cluster `pg_checksums --check`
    smoke step added to the Linux/macOS build jobs (workflow config and
    synthetic fixtures locally validated only). It validates
    `global/pg_control` through
    `controldata_utils::get_controlfile` (CRC, version, block size, shutdown
    state, checksum-version rules), scans `global/`, `base/` and `pg_tblspc/`
    with PG18 skip/segment/segment-boundary rules, verifies or rewrites pages
    with the PG18 checksum algorithm, reports corrupt blocks/files with
    nonzero exit, and for `--enable`/`--disable` fsyncs the data directory and
    updates the control file through `controldata_utils::update_controlfile`.
    It is pure safe Rust (no unsafe/libc FFI) and, like C `pg_checksums`, does
    not create a lock file: it requires the shut-down cluster state recorded in
    `pg_control`. It was validated with synthetic fixtures
    (`crates/bin/pg_checksums/tests/cli.rs`), a fresh stock PostgreSQL 18.7
    cluster, and direct output/page/control comparison against PG18.7
    `pg_checksums` (help text follows the 18.6 reference; 18.7 adds a
    `--sync-method` help line). W120 ran the packaged CLI on a live Linux
    pgrust data directory: a fresh `initdb` cluster passed `--check` (950
    files, 2875 blocks, 0 bad, data checksum version 1), while a cluster
    containing a `pgrcolumnar` table failed with `could not read block 0 in
    file ".../base/5/pgrc_<oid>/rowid": read 16 of 8192` because `base/`
    contains non-8 KiB pgrcolumnar part/sidecar files that the PG heap-page
    scanner treated as relation blocks. W124 fixed that by skipping
    pgrcolumnar per-table directories (`pgrc_<relfilenumber>` and temporary
    `pgrc_t<procno>_<relfilenumber>`, matching
    `pgrc_format::dirlayout::parse_table_dir_name`) during `global/`, `base/`,
    and `pg_tblspc/` traversal: `--check` no longer reads columnar manifests/
    parts/sidecars as heap pages, `--enable` never rewrites them, and heap/
    index relation files retain the exact 8 KiB block-size and checksum
    validation. W135 replaced that skip with read-only validation of each
    completed columnar format file through `pgrc_format` decoders/CRCs:
    `CURRENT` (commit-pointer magic/version/CRC plus manifest length/CRC
    binding), `manifest-<gen>.pgrcm` (whole-file CRC, magic/version, record/
    geometry/extension invariants), `part-<n>.pgrc` (header/footer/tail CRC
    and geometry, section-table CRC, bounds/non-overlap and per-section CRCs,
    StreamDir extent tables and extent CRCs), sidecars (`SidecarFileHeader`
    envelope CRC plus DV/rowmap/stats payload checks), `sections-<gen>.pgrcx`
    (table + every section CRC and manifest binding), `srun-*.pgrcr` (section
    CRCs, structural parse and manifest `EXT_STATS` `RunRef` length/CRC/parts
    binding when present), `runrev-*.pgrcv` (page-0 header + every 4 KiB page
    CRC), `rowid` (`decode_rowid_file`), `segext` (`decode_segext`), and
    `bankstats-*.pgrcbs` (meta CRC + every column payload CRC/shape).
    Recognized staging/unrecognized auxiliary files with no completed CRC
    (`tmp-*.pgrct`, `CURRENT.tmp`, `srun-*.pgrcr.tmp`,
    `bankstats-*.pgrcbs.tmp`, other unknown names) are counted/skipped (shown
    under `--verbose`); columnar tables report `Columnar files scanned`,
    `Columnar files skipped`, and `Bad columnar files`, and any corrupt
    columnar file logs its path + typed error and exits nonzero. v0.3
    columnar segment main-fork files are explicitly detected by their actual
    8-byte `V1_MAGIC` and refused with a clear error requiring dump/restore
    (never silently accepted; `--enable` refuses too without updating the
    control file). `--enable`/`--disable` still never mutate columnar files.
    W144 added read-only archive/spool validation: repeatable
    `--pgrc-archive=DIR` scans archive directories (recursively) for
    `<24-hex-segment>.<8-hex-offset>.pgrc` archive-part names and ignores
    non-columnar files (WAL segments, history/backup files, arbitrary
    files); repeatable `--pgrc-spool=DIR` scans final `<16-hex-LSN>` links
    and `pending-<spc>-<db>-<rel>-<file>` links, skips in-progress
    `<16-hex>.recv` staging and unrecognized auxiliary files, and
    `PGDATA/pg_pgrc_spool` is scanned automatically in `--check` when that
    directory exists. Archived/spooled bytes are recognized by the format's
    own headers (part/manifest/sidecar/bankstats/sections/stats-run/runrev/
    rowid/segext/commit-pointer) and validated through the same
    `pgrc_format` decoders/CRC chains (archived part headers/footers may
    carry pre-publish `part_no = 0`); corrupt, truncated, or unrecognized
    referenced bytes report the file path + typed error and exit 1, while
    non-columnar archive-directory files are ignored. `--enable`/`--disable`
    reject these options (exit 1) and never mutate archived/spooled files.
    Not covered: full column-space decode, full structural validation of
    every derived sidecar payload beyond its CRC/envelope (stats/rowmap/DV
    are also structurally checked), repair, and streaming validation (each
    columnar file is read whole into memory); archived/spooled files are
    validated standalone (an archive `.pgrc` name carries no table/part
    identity, so it is not bound to a live manifest or table directory, and
    a missing archive/spool entry cannot be inferred without WAL scan).
    W147 added optional WAL-assisted binding to `pg_checksums --check`:
    repeatable `--wal-dir=DIR` (read-only, `--check` only; `--enable`/
    `--disable` reject it) scans every exact `<24-hex>` WAL segment file
    directly in the given directories (ignoring `.history`, `.backup`,
    `.partial`, `archive_status` and arbitrary files), groups segments by
    timeline and scans contiguous segment-number runs through the shared
    `xlogreader` (handling multi-segment records and clean zeroed tails; all
    timelines present are scanned). Only `pgrc` records (`RM_PGRC_ID = 150`)
    whose masked info byte is `XLOG_PGRC_FILE_REF` (`0xA0`) are decoded with
    `pgrc_format::wal::FileRefRec::decode`; all other PostgreSQL/`pgrc`
    record kinds are skipped without decoding payloads. For each reference
    the expected archive part name is
    `archive_name(segment_file_name(timeline, lsn), lsn, seg_size)` and the
    expected spool name is the 16-hex LSN; matching archive parts (recursive,
    basename) and final/pending spool entries are verified against the
    record's `(spc, db, relnumber, file)`, exact length, and masked CRC
    (`pgrc_format::spool::checked_masked_crc` with the record's publish-time
    patch masks). With one or more `--pgrc-archive` directories, every
    referenced archive part must exist and match in those directories (a
    present spool entry is still verified but optional because spool entries
    are transient/cleaned after shutdown); without `--pgrc-archive`, every
    reference must have a matching final or pending spool entry. Any present
    candidate that fails length/masked-CRC identity is an error; unreferenced
    extra archive/spool files are still standalone-validated/skipped as
    before and do not fail binding. Dirty/malformed WAL, duplicate conflicting
    `FILE_REF` records, or missing WAL segments produce clear errors and exit
    1. Summary adds `Columnar WAL references`, `Columnar WAL references
    bound`, `Columnar WAL references missing`, and `Bad columnar WAL
    references`; errors report LSN, timeline, table locator/file, length,
    masked CRC, and expected archive/spool names. Limits: WAL-assisted
    binding verifies referenced file identity/availability, not full WAL
    replay or that archive contents match a live table manifest; it does not
    deduce `FILE_REF` records whose WAL segments are not provided, validate
    WAL record semantic consistency, or scan `.partial` segments. W147 live
    validation on the W128 Linux arm64 artifact (release `pg_checksums`):
    by-reference `pgrc_archive_parts` cluster (`reference`/`on`/
    `min_bytes=1`) archived 7 `.pgrc` parts (all referenced by 7 `FILE_REF`
    records in archived WAL segment `000000010000000000000001`) and left 7
    live spool entries; clean `--check --pgrc-archive --wal-dir` bound 7/7
    (archive `Bad columnar archive files: 0`, `Bad columnar WAL references:
    0`), verbose logged all 7 LSN bindings, shutdown `pg_wal` scan exited 0
    with 0 references (zeroed tail handled), an unreferenced extra valid
    `.pgrc` was standalone-validated without failing (7 refs bound), removing
    one referenced `.pgrc` exited 1 (`missing: 1`, `Bad columnar WAL
    references: 1`), swapping two valid archived parts exited 1 with
    length/masked-CRC mismatch, corrupting a referenced part byte exited 1
    with both standalone and WAL binding failures, live spool+WAL binding
    without `--pgrc-archive` bound 7/7, and `--enable`/`--disable` with
    `--wal-dir` exited 1 with archive hashes unchanged. Evidence:
    `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w147-pgchecksums-wal/`.
    W151 added live manifest/generation binding to `pg_checksums --check`
    without new options: when a PGDATA pgrcolumnar table directory is scanned
    together with `--pgrc-archive` or `--wal-dir`, `--check` validates that
    table directory's `CURRENT` commit pointer, manifest generation chain and
    part/sidecar references read-only: `CURRENT` must exist/decode and name
    the newest `manifest-<gen>.pgrcm` present (missing, stale or corrupted
    commit pointer/manifest errors); every manifest present must reference
    existing `part-<n>.pgrc` files whose length, footer offset, rows,
    granule/band geometry, grain, schema fingerprint and `(spc, db,
    relfilenumber)` agree with the part header/footer; manifest DV
    `(dv_gen, dv_len, dv_crc)` triples must match the DV sidecar payload;
    every live part must be referenced by a manifest present; bankstats,
    sections, stats runs and run reverses must tie to a manifest/generation
    or its extension references. Every archived/spooled columnar file that
    validates must then bind to a live table file and the manifest chain:
    parts bind by identity/geometry plus publish-patch-aware content
    comparison (allowing pre-publish `part_no = 0` header/footer images, i.e.
    archive rename/publish patch consistency), other files bind by exact
    content plus filename/manifest reference, and unreferenced/extra columnar
    archive/spool files (for example a valid part for a table with no live
    directory) are errors (non-columnar archive files stay ignored; a
    duplicate copy of a referenced live file binds as redundant). With
    `--wal-dir`, each `FILE_REF` is also bound to a live file in the table
    directory named by its `(spc, db, relnumber)` using the record's
    publish-time masks, and that live file must be referenced by the manifest
    chain. Summary adds `Columnar table manifest bindings`, `Columnar archive
    manifest bindings`, and `Bad columnar manifest bindings` when binding is
    active; any binding error logs a clear per-table/per-file error and exits
    1. Without PGDATA pgrcolumnar table directories (or without
    `--pgrc-archive`/`--wal-dir`) W144/W147 standalone behavior is unchanged.
    Archived `.partial` WAL segments remain ignored by `--wal-dir` (not
    scanned; a directory containing only `.partial`/non-segment files is
    cleanly rejected as having no WAL segment). W151 live validation on the
    W128 Linux arm64 artifact (release `pg_checksums`): clean reference-table
    cluster with 7 archived `.pgrc` files + 7 `FILE_REF` records PASSed with
    `table manifest bindings: 1`, `archive manifest bindings: 7`, WAL
    `7/7` bound and 0 bad (verbose logged all 7 archive and 7 WAL bindings),
    live spool+WAL without archive PASSed with `7/7` archive/WAL bindings,
    missing CURRENT, corrupt CURRENT, stale CURRENT (newer `manifest-7`),
    missing `manifest-6`, swapped `manifest-5`/`manifest-6`, swapped live
    `part-0`/`part-1`, and a valid unreferenced extra archive part for a
    nonexistent table (rel 999999) each exited 1 with clear errors
    (`Bad columnar manifest bindings`/`Bad columnar WAL references`), ignored
    `.partial`/`.history`/`.backup` files did not affect the clean pass, and
    `--enable`/`--disable` with `--wal-dir` still exited 1 with archive
    SHA-256 unchanged. Evidence:
    `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w151-pgchecksums-manifest/`.
    Limits: no repair, full column decode, streaming validation, WAL replay,
    or `.partial` segment scanning; archive/spool files for dropped/retired
    tables or no-longer-held generations fail the live manifest binding by
    design; `--wal-dir` still ignores segments not provided.
    W154 extends `pg_checksums --check --wal-dir` with live WAL generation
    binding for columnar table directories: the WAL scanner additionally
    decodes `RM_SMGR_ID` records whose masked info byte is
    `XLOG_SMGR_TABLE_DIR_GEN` (`0x80`: 12-byte native-endian relation locator
    plus 32-byte little-endian `WalGen` payload; other resource managers and
    other `smgr` info bytes are skipped without decoding). Malformed/short
    or structurally invalid payloads (`WalGen` shape/publisher/base rules)
    are reported as malformed records. Each live table locator's decoded
    records must form a consistent base/publisher chain (conflicting
    duplicate generations, base-publisher disagreement with the base record
    or held manifest, and a referenced base generation missing inside the
    observed WAL range are `missing_generation` errors; a base older than the
    oldest provided WAL segment is allowed because older WAL segments can be
    recycled/reclaimed). The newest WAL generation must equal the live
    effective (CURRENT) manifest generation (ahead = published files missing,
    behind = supplied WAL does not cover the newest publish), agree with the
    manifest's publisher and `prev_gen`, and a held manifest carrying WAL
    evidence must carry `MANIFEST_RESERVED_WALGEN` (`1`). The live
    `dir/WALGEN` text (validated standalone by `columnar.rs` too) must decode
    (`WalGen::decode_entries`/`check_entries`), its entries must agree with
    the matching held manifests, a stamped directory (any manifest with
    `MANIFEST_RESERVED_WALGEN`) must have `WALGEN`, a stamp naming a
    generation above the effective one is `missing_generation`, a stamp below
    it is stale (for stamped/WAL-backed tables), its base generation must
    match the effective manifest's `prev_gen`/base publisher, and its entries
    must equal the newest WAL record's `WalGen` exactly. Legacy unstamped
    directories with neither `WALGEN` nor generation records remain legal
    (W149 legacy policy). Records for locators without a live columnar table
    directory are ignored (dropped tables can leave older records in retained
    WAL). Summary adds `Columnar WAL generation records`, `Columnar WAL
    generations bound`, `Columnar WAL generations missing`, and `Bad columnar
    WAL generations` when generation binding is active; clear per-table
    errors exit 1. The WAL scanner's clean zero-tail handling now accepts a
    zero record boundary within the current page followed by untouched
    recycled stale pages (a valid WAL page header for another absolute page
    address) and resumes at later contiguous initialized segments after a
    zero tail, while still rejecting nonzero bytes in the current page;
    necessary for real archived + `pg_wal` WAL sets produced across shutdown
    checkpoints/segment switches. W154 live validation on the W149 Linux arm64
    artifact: 14 `TABLE_DIR_GEN` records (gen 1..14) bound to live `WALGEN`
    gen14/base13 and CURRENT `manifest-14`, PGDATA unchanged; removing
    `WALGEN`, a stale genA stamp, tampered publisher, corrupt stamp text,
    WAL generations ahead of live PGDATA, and WAL generations behind live
    PGDATA each exited 1 with clear errors and nonzero
    missing/bad counters; `--enable`/`--disable --wal-dir` still rejected
    with files unchanged. Evidence:
    `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w154-pgchecksums-walgen/`.
    Limits: no WAL replay, commit-status inference across all publishers,
    repair, full column decode, or `.partial` segment scanning; base links
    older than provided WAL and records for absent locators stay ignored;
    summary counts are generation records, not tables.
    W124 live validation on the W109 Linux
    arm64 artifact with rebuilt tools: fresh `initdb` `pg_checksums --check`
    PASS (950 files, 2875 blocks, 0 bad, checksum version 1); after starting
    the server, creating heap table/index and a `pgrcolumnar` table, inserting
    rows, running `pgrc_flush`, and clean shutdown, `pg_checksums --check`
    PASS (960 files, 2884 blocks, 0 bad; verbose output mentions no `pgrc_`
    path); on a copy, `--disable` then `--enable --no-sync --verbose` rewrote 0
    blocks, left all 10 `pgrc_*` files SHA-256-identical, and a follow-up
    `--check` PASSed. W135 live validation on the W128 Linux arm64 artifact:
    fresh cluster PASS (950 files/2875 blocks/0 bad); heap + index +
    `pgrcolumnar` DML/update/delete/`pgrc_flush` x2/`pgrc_compact('concat')` +
    by-reference archive table clean shutdown: 982 files/2903 blocks, 34
    columnar files scanned, 0 skipped, 0 bad pages, 0 bad columnar; verbose
    reported 34 verified (CURRENT/manifest/part/sidecar/bankstats/rowid/
    segext), progress 22/22 MB; copying and corrupting one part byte or one
    manifest byte exited 1 with path + `failed integrity check` and `Bad
    columnar files: 1`; a copy with a v0.3 `V1_MAGIC` main-fork file exited 1
    with the explicit v0.3 message; disable/enable on a copy rewrote 0 blocks
    and left all 34 `pgrc_*` files SHA-256-identical (7 archived `.pgrc` parts
    were created in the WAL archive, outside the PGDATA scan). W144 live
    validation on the W128 Linux arm64 artifact (release `pg_checksums`,
    current branch): cluster with heap+index, `pgrcolumnar` DML/flush/concat
    compaction, by-reference `pgrc_archive_parts` table
    (`reference`/`on`/`min_bytes=1`), and a `sorted_by`/`sort_runs=on` table
    (16 parts + `pgrc_compact(...,'runpass')`, test knob
    `PGRUST_PGRC_TEST_RUN=target=100`) produced 91 columnar files including
    `srun-47-0.pgrcr`, `runrev-49.pgrcv`, and `part-*-stats-1.pgrcs` sidecars
    (no `sections-*.pgrcx` is emitted by the current server; synthetic tests
    cover it), 7 archived `.pgrc` parts (part/bankstats/sidecar images) and 7
    live `pg_pgrc_spool` entries (cleaned by the shutdown checkpoint). Checks
    PASSed: default `--check` (994 files/2915 blocks/91 columnar/0 bad);
    `--check --verbose --pgrc-archive` (7 archive files verified, all 91
    columnar files verified including stats run/run reverse); `--check
    --progress --pgrc-archive` (22/22 MB); live spool entries replayed into a
    copy verified 7/7. Corrupting or truncating an archived part and
    corrupting a live spool entry each exited 1 with the path + error and
    `Bad columnar archive files: 1`; `--enable`/`--disable` with
    `--pgrc-archive` exited 1; disable/enable on a copy rewrote 0 blocks and
    left all 91 `pgrc_*` files and archive files SHA-256-identical. Evidence:
    `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w144-pgchecksums/`.
    The release workflow includes a fresh-cluster `pg_checksums --check` smoke
    on the packaged binary, but the hosted workflow has not run yet.
    The packaged `pg_waldump` CLI (`crates/bin/pg_waldump`; package
    `pg_waldump_cli`, built with `cargo build --locked -p pg_waldump_cli`)
    provides PG18-compatible WAL decoding/display over the landed
    `xlogreader` + `rmgr`/`rmgrdesc` tables: `-p/--path` and positional
    STARTSEG/ENDSEG (plus cwd/`PGDATA/pg_wal` discovery), `-s/--start`,
    `-e/--end`, `-n/--limit`, `-r/--rmgr` (`list`, builtin names, `custom###`),
    `-x/--xid`, `-R/--relation`, `-B/--block`, `-F/--fork`, `-w/--fullpage`,
    `-b/--bkp-details`, `-q/--quiet`, `-t/--timeline`, `-f/--follow`,
    `-z/--stats[=record|rmgr]`, `--save-fullpage=DIR`, `-V/--version`, and
    `-?/--help`. pgrust extensions: `-D/--pgdata=DIR` (alias for `--path DIR`)
    and `--stats-only` (alias for `--stats`); `--rmgr=list` appends the
    compiled-in `pgrc` resource manager and records from `RM_PGRC_ID = 150`
    decode through `rmgrdesc::pgrcdesc` (native PG18 prints `custom150`).
    Record-line formatting and the frontend `timestamptz_to_str` callback are
    shared with `waldesc` (`crates/bin/waldesc` now exposes a library; the
    `waldesc` oracle binary remains). Validated with synthetic 1 MB-segment
    fixtures (`crates/bin/pg_waldump/tests/cli.rs`) and direct comparison
    against official PG18.7 `pg_waldump` on synthetic segments and a stock
    cluster (record lines, statistics, and common help text byte-identical
    except the declared pgrust options/`pgrc` entry, the version string, and
    platform-dependent getopt quote style). It is read-only (no lock or data
    directory writes). W120 stages it as `bin/pg_waldump` in release tarballs
    (`build_release.sh`, `release.yml` build/verify/glibc/smoke steps,
    `assemble_release_assets.sh` binaries/layout validation, negative
    fixtures, docs), and `preflight_upgrade.sh` reports packaged
    `pg_checksums`/`pg_waldump` availability/version (optional; not run).
    W120 ran the packaged CLI on a live Linux pgrust `initdb`/server data
    directory: `--limit 1` listed the first `CHECKPOINT_SHUTDOWN` record and
    `--stats --limit 25` succeeded (records include pgrust `pgrc`), but the
    unbounded to-end `--stats` read reported `invalid record length ... got 0`
    at the zeroed WAL tail and exited 1. W124 added an explicit pgrust
    end-of-WAL extension: when a decode stops after the last record because
    every remaining byte from `EndRecPtr` through the requested range end
    (explicit `--end`/positional segment end, or end of the current segment)
    is zero, the scan ends cleanly with exit 0 after printing all records/
    statistics. Nonzero trailing bytes, missing/truncated segments, corrupt
    headers/CRCs, and other decode errors still produce the PostgreSQL 18
    error and exit 1; `--follow` still waits. Official PostgreSQL 18.7
    `pg_waldump` instead reports `invalid record length ... got 0` and exits 1
    on a stock cluster's zeroed tail, so this is a declared pgrust difference
    (and `--end`/`--limit` bounded runs remain byte-compatible). Synthetic
    tests cover clean zero-tail listing/stats/positional/unbounded runs and
    reject a nonzero byte after the tail. W124 live validation on the W109
    Linux arm64 artifact with rebuilt tools: fresh cluster `--limit 1`, `--stats
    --limit 10`, unbounded `--stats`, and unbounded record listing all exited 0
    with empty stderr (fresh unbounded 24,833 records; after heap/index +
    `pgrcolumnar` DML/`pgrc_flush`/clean shutdown, 25,235 records including 13
    `pgrc` records); `--rmgr=list` still includes `pgrc`; preflight reported
    packaged `pg_checksums`/`pg_waldump` availability/version PASS. Remaining:
    add a pgrust/native WAL cross-verification or replay drill and columnar
    data-integrity verification beyond the format CRCs.
11. **Cluster-wide logical upgrade:** per-database `pg_dump`/`pg_restore` does
    not by itself restore roles/globals, tablespaces, database-level
    owners/ACLs/settings, replication slots/subscriptions, or cross-database
    snapshot consistency. The drivers now offer explicit opt-ins: `--globals`
    (roles incl. password hashes, verified live by W197 `--test-role-login`),
    `--metadata`, `--tablespace-map/--tablespace-dir` (W191), slot/subscription
    manifest plans (W191, manual recreate), extension default-mismatch
    preflight warnings + `--update-extensions` (W197; `pg_restore` normally
    creates extensions at the target default), and W197
    `--pre-dump-check`/`--require-quiesced` per-database snapshot recording /
    quiescence gate (still not atomic). Decide whether to build a
    cluster-level driver or keep these manual.
12. **Production auth/config during upgrade:** the logical upgrade tool starts
    the new cluster with temporary trust auth on a private Unix socket and does
    not copy production `pg_hba.conf`/`postgresql.conf`; document/automate a
    safe config handoff step before cutover.

## 7. References

- `README.md` (version banner, quickstart, columnar registration, v0.3 warning,
  tarball tools, building/share tree).
- `docs/production/GOALS.md` (G1 format/upgrade goal, G4 ecosystem/upgrades,
  current blockers).
- `docs/design/carve-ratifications.md` (§1 native initdb/on-disk compatibility,
  §2 no-C-extension, §5 io_method, §11 UTF-8-only).
- `docs/runbooks/backup-restore-pitr.md` (backup/restore/PITR, pre-upgrade
  snapshot, tool matrix, rollback tree).
- `docs/runbooks/operations.md` (runtime stack/env baseline, shutdown, binary
  update, rollback pointer).
- `docs/production/verification-gaps.md` (missing scripts, 18.3 vs 18.6 open
  decision).
- Source constants cited inline above, especially:
  `crates/backend/utils/misc/guc_tables/src/consts.rs`,
  `crates/common/controldata_utils/src/lib.rs`,
  `crates/backend/utils/init/miscinit/src/pgrust_format.rs`,
  `crates/backend/utils/init/miscinit/src/{process.rs,datadir.rs}`,
  `crates/backend/access/transam/transam_xlog/src/{lib.rs,control_file.rs,bootstrap.rs}`,
  `crates/bin/initdb/src/app.rs`,
  `crates/bin/pg_combinebackup/src/app.rs`,
  `scripts/ops/preflight_upgrade.sh`,
  `scripts/ops/test_preflight_upgrade.sh`,
  `crates/backend/access/pgrcolumnar/pgrc_format/src/lib.rs`,
  `crates/backend/access/pgrcolumnar/pgrc_am/src/{lib.rs,dirpath.rs}`,
  `crates/_support/types/types_core/src/{primitive.rs,fmgr.rs}`.
