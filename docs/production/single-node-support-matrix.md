# Single-Node Support Matrix (pgrust v0.4-beta)

Status: frozen single-node deployment/support boundary for **pgrust
v0.4-beta** (W259, 2026-12-31; W265, 2027-01-01 adds the opt-in `--online`
read-only live check, corrects the `PG_VERSION` expectation to the major
marker `18`, and records one local disposable-container systemd
deployment/acceptance/backup/restart drill; W266, 2027-01-01 rebuilt all
three platform tarballs so the packaged preflight/runbooks are W265 content
and reran the same container drill without the preflight overlay; the frozen
baseline is unchanged). This document is a scope and prerequisite reference,
**not** a production certification, SLA, or evidence that a particular host
has passed data-safety/soak/upgrade drills.

pgrust `v0.4-beta` is not recommended as a production primary
(`README.md`, `docs/production/README.md`). Keep native PostgreSQL 18 as the
source of truth for data you cannot afford to lose. **Wedge 2** (single-node
primary for bounded, non-critical workloads) remains gated on G0–G4
(`docs/production/README.md`, `docs/production/GOALS.md`), especially G1
data-safety drills.

Use `scripts/ops/single_node_preflight.sh` (read-only; offline by default,
`--online` for one read-only live `SELECT` batch) to check the single-node
prerequisites described below before starting a server and after it is up.
Passing preflight means the local deployment shape/live baseline matches this
matrix; it does not replace backup/restore/PITR drills, crash/power-loss
testing, workload/soak testing, or production gates.

## 1. Supported deployment shape (frozen baseline)

| Area | In scope for single-node v0.4-beta | Outside the matrix / unsupported | Baseline / verification |
|---|---|---|---|
| Version / on-disk format | pgrust `0.4-beta`, PostgreSQL `18.6` compatibility; `PG_VERSION=18` (the major-version marker written by pgrust `initdb`; `PGRUST_FORMAT` carries `pg_compat_version=18.6`); `PGRUST_FORMAT` marker v1 (`pgrust_format_version=1`, `pg_compat_version=18.6`, `pg_control_version=1800`, `catalog_version_no=202506291`, `xlog_page_magic=0xd118`, `pgrc_format_version=1`). Legacy PG18.6 data directories without `PGRUST_FORMAT` are accepted with a preflight warning (pre-marker baseline). **W265 correction:** W259 initially documented/checked `PG_VERSION=18.6`, but pgrust `initdb` writes `18` (`PG_MAJORVERSION`, matching `scripts/ops/preflight_upgrade.sh` `EXPECTED_PG_VERSION_FILE_MAJOR=18`); the preflight check now expects major `18`. | Other pgrust versions/forks, different PG compatibility/control/catalog/format versions, in-place format upgrade (no `pg_upgrade`), downgrade, mixing binary versions against a data directory. | `postgres --version` = `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; `scripts/ops/single_node_preflight.sh`; `scripts/ops/preflight_upgrade.sh`; `docs/architecture/format-and-upgrade-policy.md`. |
| Host / service manager | Linux single host with systemd (`deploy/systemd/pgrust.service` + `/etc/pgrust/pgrust.env`) and non-systemd host using `deploy/supervisor/pgrust-supervisor.sh` (or a foreground process manager). Dedicated non-root `postgres` account; `/var/lib/pgrust` owned by it with mode `0700`. | Windows; root-run server; containers/hosts without a supervisor or process reaper; HA/multi-node topology; running the server directly as an unsupervised root process. macOS builds are development/CI only, not a supported production deployment target. Linux/arm64 and x86_64 artifact smoke/soak evidence is partial (see below). | `docs/runbooks/operations.md` §1–§4; `deploy/systemd/pgrust.service`; preflight checks unit/env baseline and PGDATA ownership/mode. |
| Server encoding / locale | **UTF8 only** (server encoding). `initdb` accepts UTF8 only; `CREATE DATABASE`/template non-UTF8 refuses. `--no-locale` is the documented initdb example. | `SQL_ASCII`, `EUC_KR`-style server encodings, non-UTF8 template databases (test-only feature flags aside). | `docs/runbooks/operations.md` §2; `crates/bin/initdb/src/app.rs`. Offline preflight does not read catalog/data files and cannot verify server encoding; W265 `--online` checks `server_encoding=UTF8` and zero non-UTF8 databases via one read-only `SELECT` through official PG18 `psql` (or use `scripts/ops/preflight_upgrade.sh`). |
| Runtime settings | `io_method=sync`; `max_stack_depth=60000`; `LimitSTACK=65520K`; `RUST_MIN_STACK=33554432`; pool idle-tail default (Linux); `RUST_MIN_STACK` forced in ExecStart; `PGRUST_BIN=/opt/pgrust/bin/postgres`; `PGRUST_PGSHAREDIR=/opt/pgrust/bin/share`; `PGDATA=/var/lib/pgrust`; socket `/run/pgrust`; logs `/var/log/pgrust`. | `io_method=worker` (experimental); smaller Rust/OS stacks; running without the required stack/GUC/env baseline; enabling `WatchdogSec=` in the unit without a validated hardware watchdog; `MemoryDenyWriteExecute=true` (JIT needs W+X mappings). | `deploy/systemd/pgrust.service`; `deploy/systemd/pgrust.env.example`; `docs/runbooks/operations.md` §1–§3; preflight baseline/unsupported checks. |
| Process model / crash handling | Single server process with a lightweight postmaster crash-supervisor parent; `restart_after_crash=on` default; systemd `Restart=on-failure`, `StartLimitIntervalSec=300`, `StartLimitBurst=10`, `OOMPolicy=continue`, `KillSignal=SIGINT`, `TimeoutStopSec=90s`; core dumps at finite size/optional systemd-coredump configuration. | Assuming a fatal signal/panic leaves only one backend dead (it terminates the whole server generation); disabling `restart_after_crash` without an external supervisor; `--no-supervisor` in production; unbounded core files. | `docs/runbooks/operations.md` §6–§8; `deploy/systemd/pgrust.service`; preflight rejects `WatchdogSec` and unsafe `MemoryDenyWriteExecute`. |
| Storage / WAL | Data checksums on by default at `initdb` (`--no-data-checksums` is an explicit opt-out); local filesystem with durable fsync semantics; single-node WAL; pgrust `pg_checksums`/`pg_waldump`/`pg_controldata` CLIs for pgrust-specific offline inspection/repair. | True power-loss/torn-write claims beyond the documented labs; network/object-storage PGDATA; unverified exotic filesystems; relying on pgrust-side PITR as production evidence. | `scripts/ops/pitr_drill.sh`; `docs/production/soak-linux-results.md`; `docs/production/verification-gaps.md`. |
| Extensions | Bundled in-tree extensions from the deployed `<pgrust>/bin/share/extension/*.control` set only (for example `plpgsql`, `pgcrypto`, `hstore`, `uuid-ossp`, `pg_stat_statements`, etc. as staged in that build; the W168/W199 arm64 artifact staged 48 controls; source tree has 50 incl. test-only modules). | **No native/C extension ABI, no `dlopen`/`.so` loading.** PostGIS, TimescaleDB, Citus, pg_partman, PL/Python, PL/Perl, PL/Tcl and any third-party C extension are unsupported; no promise of a PostgreSQL C ABI shim. | `docs/production/extension-support-boundary.md`; `docs/compatibility-matrix.md` §8; preflight checks `share/extension/` exists but does not install/probe extensions. |
| `pgrcolumnar` tables | pgrcolumnar access method for columnar storage with INSERT/UPDATE/DELETE/COPY/TRUNCATE/MERGE/ALTER ADD/DROP/ALTER TYPE/VACUUM FULL and non-unique B-tree/Hash/GiST/SP-GiST/GIN indexes, as documented in the W9 snapshot plus later live drills. | Unique/PK/exclusion constraints and FK referencing pgrcolumnar; BRIN/bloom; `ON CONFLICT DO UPDATE` (refused); CLUSTER and ALTER TABLE SET TABLESPACE (refused); partitioned-parent DDL/DML not end-to-end verified; serializable/REPEATABLE READ concurrency only overlay/unit-level; `COPY TO parquet`; production scale/soak for columnar workloads. | `docs/production/columnar-readiness.md`; `docs/production/columnar-test-plan.md`; live W152/W215/W188/W199 evidence in `docs/production/verification-gaps.md`. |
| Backup / restore / PITR | Native PostgreSQL 18 tooling is the **supported** backup/restore/PITR/drill path: official `pg_dump`, `pg_restore`, `pg_basebackup`, `pg_verifybackup`, `psql`, `pg_waldump` (major 18 enforced) plus `scripts/ops/` and `docs/runbooks/backup-restore-pitr.md`; run restore/PITR drills on a schedule and record RTO/RPO. Optional encrypted logical/basebackup/WAL archive tooling and keyring/WORM provider contracts are available. | Treating a single pgrust node as the only copy of data; pgrust PITR source path (`--experimental-pgrust-pitr`, `--mode pgrust`) is gated/experimental (`production_supported=false`) and is **not** production PITR; relying on unverified offsite/cloud WORM or KMS/HSM without live provider validation; assuming pgrust tarballs contain official PG18 backup tools. | `docs/runbooks/backup-restore-pitr.md`; `docs/production/verification-gaps.md` (G1 still not met); W179/W242/W243/W244 evidence/limits. |
| Official PG18 client/server tools | Separate official PostgreSQL 18 install (or container/image) providing major-18 `pg_dump`, `pg_restore`, `psql`, `pg_basebackup`, `pg_verifybackup`, `pg_waldump`, `initdb`, `postgres` (optional `pg_dumpall`). These outputs must not be pgrust binaries. | Using pgrust's own `psql`/`pg_waldump`/`initdb`/`postgres` as substitutes for the official PG18 backup/PITR/verification tools; missing or wrong-major tools; pointing `PG_BIN` at a pgrust tree. | `docs/runbooks/backup-restore-pitr.md` §2; preflight `tools.pg.*` and `backup_env.pg_bin` checks. |
| Bundled `psql` client | bundled `psql` supports core protocol, conninfo/URI/`PG*`/service files, TLS/`sslmode`/channel binding, `.pgpass`/`PGPASSFILE`, `-P/--pset`, CSV/CSV output, `-w`, interactive password prompts, multi-host/keepalive/timeouts and `target_session_attrs`, `load_balance_hosts=random`, `require_auth`/`requirepeer` as documented. | GSSAPI/SSPI/OAuth/pass-through SCRAM keys; unsupported input/output formats and meta-commands listed in `docs/production/psql-pset-compat.md`; byte-identical parity for every psql feature. | `docs/production/psql-pset-compat.md`; `crates/bin/psql` tests; no preflight coverage beyond tool presence/version. |
| HA / replication / fencing | **Not part of the single-node baseline.** `pgrust.ha_lease_file` must be unset; no `standby.signal`/`recovery.signal` as a normal primary; no etcd supervisor, external fencing provider, or pgrust HA lease gate. Single-node installs should keep the HA path disabled. | pgrust HA supervisor/lease/fencing (`production_supported=false`); automatic failover, split-brain safety, external STONITH/cloud fencing, multi-region/multi-AZ, consensus, hardware watchdog; treating a streaming standby as a production HA pair. | `docs/production/etcd-ha-supervisor.md`; `docs/production/ha-fencing-providers.md`; preflight rejects `pgrust.ha_lease_file`, `standby.signal`, and `WatchdogSec`, warns on `recovery.signal`. |
| Observability | `deploy/monitoring/healthcheck.sh`, optional mTLS `pgrust.instance_aux` `/metrics`/`/v1/status`, `postgres_exporter`/Prometheus rules, watcher/Alertmanager integration as documented; journald/log rotation; operator-deployed external exporter for SQL metrics. | Built-in always-on SQL exporter; unconfigured Alertmanager routing/SLA; live Grafana render; multi-host dashboards; HA supervisor/etcd metrics as shipped features. | `docs/runbooks/observability.md`; `docs/production/observability-live-results.md`; `docs/production/ha-observability-w257.md`. |
| Release artifact / packaging | `scripts/release/build_release.sh` packages six pgrust binaries (`bin/postgres`, `bin/initdb`, `bin/psql`, `bin/pg_controldata`, `bin/pg_checksums`, `bin/pg_waldump`), `bin/share/` (`postgres.bki`, `timezone/`, `extension/`), top-level docs/`BUILD_INFO`/`SHA256SUMS`, plus (W260) the operator payload `scripts/ops/`, `deploy/`, and `docs/runbooks/`; `BUILD_INFO.json` records `payload_dirs` and the extended layout; `scripts/ops/single_node_preflight.sh` run from the unpacked tarball resolves its `deploy/` by default. | **Not bundled:** official PostgreSQL 18 backup/restore/verification/client tools (separate install; not pgrust binaries), `docs/production/`, and repo-only trees (`scripts/replication`, `scripts/ci`, `crates/`); some packaged `scripts/ops` helpers/tests therefore still need a repo checkout. W261 rebuilt and live-smoked a real W260-layout macOS arm64 `dist` tarball locally from clean `32d7a0a702` (§verification-gaps W261, `docs/release/release-artifact-validation.md` §13); prebuilt W157/W160/W166 tarballs and W168 container tarballs predate W260 and still do not contain the payload. W262 also rebuilt and live-smoked real W260-layout `linux-aarch64` and `linux-x86_64` `dist` tarballs locally in Docker from clean `cacf4547c7` (with official PG18.7 preflight checks all PASS; §14 of `docs/release/release-artifact-validation.md`). Only hosted runs, uploads, and release signing/notarization remain pending. W263 audited the unpacked W262 `linux-aarch64` tarball and fixed minimal standalone blockers (packaged `bin/share` fallback in `preflight_upgrade.sh`, `mawk`-compatible `test_wal_archive_crypt.sh`, packaged-only HA unit `Documentation=`, explicit repo-only SKIP/exit 77 for source-dependent Python contract tests, explicit artifact dir in `live_observability_drill.sh`); 29/29 packaged shell test suites pass under Debian 12, but W261/W262 tarballs retain pre-W263 payloads until rebuilt (`docs/release/release-artifact-validation.md` §15); W264 added repo-only `scripts/release/check_packaged_payload.sh` (+ negative self-tests), fixed repo-only markdown links in packaged runbooks, and rebuilt all three tarballs from clean `755441d3c7` with full audit-helper pass on extracted Linux aarch64/x86_64 trees and static audit on macOS (`docs/release/release-artifact-validation.md` §16). Tarball smoke does not prove every extension control file is staged; check the deployed `share/extension/*.control`. | `scripts/release/build_release.sh`; `scripts/release/smoke_release_tarball.sh`; `scripts/release/test_build_release.sh`; `docs/release/process.md`; `docs/release/release-artifact-validation.md`; W260 tracking. |
| Production gates / support | Local bounded/non-critical single-node trials with native PG18 backups and documented drill history; preflight green; G1 data-safety gates continuously green. | Production SLA/LTS support, external security audit, signed/notarized release, hosted CI evidence, 72h G3 soak, active/OLTP workload soak, true power-loss/fsync/ENOSPC proof, multi-node HA. Current repository posture stays **v0.4-beta, not production recommended**. | `docs/production/README.md`; `docs/production/GOALS.md`; `docs/production/verification-gaps.md`; `README.md` Status. |

## 2. Read-only preflight (`scripts/ops/single_node_preflight.sh`)

`scripts/ops/single_node_preflight.sh` is a **read-only static preflight** for
the baseline above. It never starts/stops/modifies the server or PGDATA,
never writes files, never sources or executes an env file, never reads
table/WAL/catalog data-file contents, and never prints secret values or
secret-file contents.

```bash
# Minimal check of an installed release tree + official PG18 tools:
scripts/ops/single_node_preflight.sh \
  --pgrust-dir /opt/pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --deploy-dir /path/to/repo/deploy

# Full single-node check (includes backup env/secret metadata and PGDATA metadata):
scripts/ops/single_node_preflight.sh \
  --pgrust-dir /opt/pgrust \
  --pg-bin /usr/lib/postgresql/18/bin \
  --deploy-dir /path/to/repo/deploy \
  --backup-env /etc/pgrust/backup.env \
  --data-dir /var/lib/pgrust \
  --expected-owner postgres \
  --strict
```

Options and behavior:

- `--pgrust-dir` (default `/opt/pgrust`), with `--pgrust-bin` / `--share-dir`
  overrides; checks the six pgrust binaries (executable, `--version` works),
  exact `postgres --version` = `pgrust <ver> (PostgreSQL <compat> compatible)`
  (defaults `0.4-beta` / `18.6`), other tools identify `pgrust` and target
  major 18, and `share/{postgres.bki,timezone/,extension/}` plus control file
  count.
- `--pg-bin` (default `/usr/lib/postgresql/18/bin`, env `PG_BIN`); requires
  executable major-18 official tools `pg_dump`, `pg_restore`, `psql`,
  `pg_basebackup`, `pg_verifybackup`, `pg_waldump`, `initdb`, `postgres`
  (optional `pg_dumpall`: missing is WARN); outputs containing `pgrust` fail.
- `--deploy-dir` (default `<repo>/deploy` derived from script location); checks
  `systemd/pgrust.service` baseline directives plus ExecStart/ReadWritePaths
  tokens, rejects `WatchdogSec` and non-false `MemoryDenyWriteExecute`; checks
  all five `backup/` service+timer baselines (`pgrust-backup`,
  `pgrust-restore-verify`, `pgrust-pitr-verify`,
  `pgrust-pitr-encrypted-verify`, `pgrust-backup-prune`), rejects inline
  secret `Environment=` assignments and experimental `--experimental-pgrust-pitr`
  / `--mode pgrust` flags; checks `pgrust.env.example` and
  `pgrust-backup.env.example` baseline lines.
- `--backup-env FILE` (optional): parses `KEY=VALUE` line-by-line without
  sourcing/executing (comments/blank lines ignored, simple quotes stripped,
  malformed keys/`export` rejected); file must be regular, non-symlink, no
  world access and no group write, owned by root or `--expected-owner`;
  active secret **value** keys (`PGPASSWORD`, `BACKUP_ENCRYPT_PASSPHRASE`,
  `PITR_ENCRYPTED_PASSPHRASE`, `PITR_ENCRYPTED_MAC_KEY`) fail; active
  `PGPASSFILE` / `BACKUP_ENCRYPT_PASSPHRASE_FILE` /
  `PITR_ENCRYPTED_PASSPHRASE_FILE` (and optional
  `PITR_ENCRYPTED_MAC_KEY_FILE`) paths must be regular non-symlink files owned
  by `--expected-owner` (not root) with exact mode `0400` or `0600`; rejects
  experimental pgrust-source PITR variables/flags (`PITR_ENCRYPTED_PGRUST_*`,
  `--mode pgrust`, `--experimental-pgrust-pitr`), invalid `BACKUP_ENCRYPT`,
  `BACKUP_ENCRYPT=none` with `BACKUP_CADENCE_REQUIRE_ENCRYPTION=1`, and
  inconsistent offsite-immutable/keep options; warns when required secret
  pointer variables are absent or `PG_BIN` differs from `--pg-bin` (unless
  `PG_BIN` looks like a pgrust path, which fails).
- `--data-dir DIR` (optional, read-only metadata): directory non-symlink,
  mode `0700`, owner `--expected-owner` (never root); `PG_VERSION` equals
  the expected PG major marker (`18`; W265 correction — W259 wrongly expected
  the 18.6 compat string, while `PGRUST_FORMAT` carries
  `pg_compat_version=18.6`); `PGRUST_FORMAT` when present validated field-by-field
  (missing is WARN for pre-marker baseline, malformed/unsupported/duplicate/
  unknown field is FAIL, symlink refused, max 16384 bytes); `global/pg_control`
  present non-empty regular (content not read); `base/`, `pg_wal/`,
  `global/` present; `standby.signal` FAIL, `recovery.signal` WARN,
  `postmaster.pid` WARN; active `pgrust.ha_lease_file` in `postgresql.conf` or
  `postgresql.auto.conf` FAIL; does **not** read `base/`, `global/`, or WAL
  data file contents.
- `--online` (W265, opt-in): runs one read-only `SELECT` batch through the
  official PostgreSQL 18 `psql` from `--pg-bin` using `-X -w -A -t -F '|' -v
  ON_ERROR_STOP=1` (never prompts for or prints a password; libpq
  `PGPASSFILE`/`PGPASSWORD`/peer auth come from the environment) and records
  nine `online.*` checks: `connection`, `version` (`version()` contains
  `PostgreSQL 18.6` and `pgrust 0.4-beta`), `server_version` (18.6 / 180006),
  `encoding` (`server_encoding=UTF8` and zero non-UTF8 databases),
  `checksums` (`data_checksums=on`), `recovery`
  (`pg_is_in_recovery()=false`), `io_method` (`sync`), `max_stack_depth`
  (`60000`/`60000kB`), and `ha_lease` (`pgrust.ha_lease_file` unset). Default
  connection is `$PGHOST`/`/run/pgrust`, `$PGPORT`/5432, `$PGUSER`/postgres,
  `$PGDATABASE`/postgres, overridable via `--online-host/-port/-user/-db`;
  JSON metadata adds `online`, `online_host`, `online_port`, `online_user`,
  `online_db`. With the server running and `--data-dir` supplied, the only
  expected WARN is `data_dir.running` (`postmaster.pid` present), so use
  normal (non-`--strict`) exit-status interpretation for an online check.
- Omitting `--backup-env` / `--data-dir` records one WARN each; `--strict`
  makes WARN fail (exit 1). `--json` emits one JSON document
  (`tool/generated_at_utc/summary/metadata/checks`); `--help` needs no host
  environment. Exit codes: `0` no FAIL (no WARN with `--strict`), `1` FAIL or
  strict WARN, `2` usage error. Default output without `--online` remains
  offline/read-only.

**What preflight does not prove:** offline mode cannot verify server
encoding/locale (it must not read catalog/data files); `--online` verifies
only the listed live runtime baseline (version/encoding/checksums/recovery/
`io_method`/`max_stack_depth`/HA-lease-off) and still does not install or probe
extensions/tables, prove backup/restore/PITR success or RTO/RPO, live
extension/table behavior, fsync/power-loss toughness, long-running/active
soak, release signing/provenance, external audit, or HA/fencing readiness.
Passing preflight (offline or online) is necessary-but-not-sufficient for
single-node deployment.

## 3. Operational boundaries and next gates

- **Data safety (G1):** schedule backup + restore-verify + PITR-verify units
  (`deploy/backup/*.timer`), keep native PG18 tools available, and record
  restore/PITR drill RTO/RPO. W182/W185/W190/W196/W241/W242 provide local
  cadence/drill evidence but G1 exit criteria (true power-loss/fsync/EIO/ENOSPC
  maturity, active write workload soak, scheduled recorded drills) remain open.
- **Verification (G0):** W259 added `scripts/ops/test_single_node_preflight.sh`
  to `scripts/ci/verify-all.sh --lane script-dry-runs`; W265 grows it to
  **317 passed / 0 failed** (including 9 `online.*` checks and negatives) and
  adds repo-only `scripts/ci/single_node_systemd_drill.sh` +
  `scripts/ci/test_single_node_systemd_drill.sh` (**74 passed / 0 failed**)
  to the same lane; hosted Actions remain disabled, so this is local/offline
  evidence only.
- **Live single-node systemd drill (W265, local disposable container only):**
  `scripts/ci/single_node_systemd_drill.sh` (repo-only, not packaged) ran
  inside a privileged arm64 Debian 13 container with real systemd 257.13 PID1
  (`--network none`, Docker marker; `--replace-install` because the base
  image carried a W238 fixture `/opt/pgrust`) using the W264 Linux aarch64
  tarball (36,740,222 B, SHA-256 `46c968b9...dc2ac0`, `build 755441d`) plus a
  W265 preflight overlay via `--preflight-script`, with official PostgreSQL
  18.7 tools at `/usr/lib/postgresql/18/bin`: **18 PASS / 0 FAIL**. It
  installed `/opt/pgrust`, created `postgres` uid 999 and
  `/var/lib/pgrust` 0700, ran pgrust `initdb` (UTF8/no-locale/default
  checksums; `PG_VERSION=18`, `PGRUST_FORMAT pg_compat_version=18.6`),
  installed `pgrust.service`/`pgrust.env`/`backup.env` and ephemeral 0600
  secret metadata files (contents never logged), offline preflight strict
  **37 PASS / 0 FAIL**, started via systemd to SQL-ready in **222 ms**
  (`MainPID=1009`, `LimitSTACK=67092480`, `LimitNOFILE=131072`,
  `TasksMax=65536`, `OOMScoreAdjust=-500`, `Restart=on-failure`,
  `ProtectSystem=strict`), and online preflight **45 PASS / 1 expected WARN
  (`data_dir.running/postmaster.pid`) / 0 FAIL** with 9/9 `online.*` checks
  PASS (`PostgreSQL 18.6 (pgrust 0.4-beta, build 755441d)`,
  `server_version=18.6/180006`, UTF8, checksums on, `io_method=sync`,
  `max_stack_depth=60000kB`, not in recovery, HA lease unset). It created
  heap `public.items` (42 rows) and `pgrcolumnar public.col_items` (1,000
  rows), ran official PG18 `backup_logical.sh --encrypt none` (6,179 B,
  139 ms, mode 0600, sidecars verified) and `restore_drill.sh` into
  disposable native PG18 (`RESTORE_DRILL_OK`, tables=2, 3,871 ms), SIGHUP
  reload (same MainPID), `kill -9` MainPID crash restart in **5,709 ms**
  (`NRestarts=1`; post-backup row persisted `items=43|946`; backup age at
  crash 4,950 ms), `systemctl stop` 39 ms + start 224 ms to SQL-ready, final
  stop, and `pg_checksums --check` (1,257 files, 3,838 blocks, 5 columnar
  files, 0 bad checksums/columnar, checksum version 1). **Limits:** one local
  privileged aarch64 container run (not a real host/VM, not x86_64/hosted CI);
  the W264 tarball carries a pre-W265 payload and the drill supplied the W265
  preflight via overlay (so this does not claim W264 tarballs include W265
  changes); restore is native PG18 logical restore only (not into pgrust,
  no PITR/WAL archive, no RPO/RTO guarantee beyond the measured fixture);
  small fixture, not workload/scale/soak; no power-loss/fsync, HA/fencing,
  signing/notarization, external audit, or production-readiness proof.
- **Live single-node systemd drill with bundled preflight (W266, local
  disposable container only):** W266 rebuilt all three platform tarballs
  from clean commit `ebf0b68864` (`dirty: false`, `build ebf0b68`) so the
  packaged payload now contains W265's `--online` preflight,
  `PG_VERSION=18` check, 317-case test, and updated runbooks (verified
  blob-identical inside each tarball; Linux payload audits **41/0** on both
  Linux builds as non-root `tester`, macOS static **12/0**). Repo-only
  `scripts/ci/single_node_systemd_drill.sh` reran in a disposable privileged
  arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official
  PostgreSQL 18.7, `--replace-install`) against the W266 Linux aarch64
  tarball (36,748,607 B, SHA-256 `bbe24693...2cea2d6`) with **no
  `--preflight-script`** (`report.json` `preflight_script_overlay: ""`,
  `install.extract` `preflight=bundled`, installed `/opt/pgrust` preflight
  SHA-256 `7d5738e7...b71412` equal to the repo blob): **18 PASS / 0 FAIL**,
  offline preflight strict **37 PASS / 0 FAIL**, start to SQL-ready **221
  ms** (`MainPID=1008`), online preflight **45 PASS / 1 expected WARN
  (`data_dir.running`) / 0 FAIL** with 9/9 `online.*` PASS (`version()` =
  `PostgreSQL 18.6 (pgrust 0.4-beta, build ebf0b68) on
  aarch64-unknown-linux-gnu, 64-bit`), heap 42|903 + pgrcolumnar
  1000|1001000, official PG18 backup 6,179 B / 180 ms / mode 0600, native
  PG18 restore `RESTORE_DRILL_OK` 3,289 ms (tables=2), SIGHUP same MainPID,
  `kill -9` crash restart 1008→2465 in **5,671 ms** (`NRestarts=1`; backup
  age 4,364 ms; post-backup row `43|946`), stop 117 ms + start 228 ms
  (`MainPID=2569`), final `pg_checksums --check` 1,257 files / 3,838 blocks
  / 5 columnar / 0 bad / version 1. The bundled
  `/opt/pgrust/scripts/ops/test_single_node_preflight.sh` run as
  `postgres` printed **317 passed / 0 failed** (the suite must
  run non-root: preflight rejects root-owned fixtures; as root 38 fixture
  assertions fail by design). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/` and
  build evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/`;
  container removed. **Limits:** same as W264/W265 — one local privileged
  arm64 container small fixture (not a real host/VM, non-privileged systemd,
  x86_64, or hosted CI); tarballs are local builds (x86_64 emulated, seeded
  target caches, macOS linker ad-hoc) not uploaded/signed/notarized; drill
  and preflight tests are repo-only/payload scripts, not an installer; restore
  is native PG18 logical restore only (not pgrust; no PITR/WAL
  archiving/encryption/offsite, no production RPO/RTO claim); no
  power-loss/fsync, workload/soak, HA/fencing, signing, audit, or
  production-readiness proof; G0/G1/G2/G4 and 72h G3 soak gates stay open.
- **Packaging (G2/W260):** install release tarballs alongside official PG18
  tools. W260 updates `scripts/release/build_release.sh` to stage `scripts/ops/`,
  `deploy/` and `docs/runbooks/` (with `BUILD_INFO.json` `payload_dirs`/layout
  and fail-closed missing/symlink checks), and preflight invoked from an
  unpacked W260 tarball resolves `<tarball>/deploy` by default; explicit
  `--deploy-dir` still works for installed/copied trees. W260 validation was
  offline fixture packaging/assembly/lint; W261 then performed a real local
  macOS arm64 `dist` rebuild from clean `32d7a0a702`, byte-identical rerun
  packaging, packaged `smoke_release_tarball.sh` live smoke (`SMOKE_OK`), and
  a standalone extracted preflight `--json --pg-bin ...` run (22 PASS / 2 WARN /
  0 FAIL, default `<root>/deploy` resolved). W262 did the same for local Linux
  `linux-aarch64` and `linux-x86_64` `dist` tarballs from clean `cacf4547c7`
  (byte-identical reruns, SBOM + `assemble_release_assets.sh` PASS, `SMOKE_OK`
  in `postgres` containers, and extracted preflight against official
  PG18.7 tools with 22 PASS / 2 WARN / 0 FAIL including all nine `tools.pg.*`
  checks). Uploads and hosted runs are still pending; official PG18 tools are
  not bundled, so operators install them separately and supply `--pg-bin`. W263
  fixed the minimal standalone blockers in the packaged payload (preflight
  share fallback, mawk portability, HA unit docs, repo-only Python SKIP
  semantics, explicit live-drill artifact dir; 29/29 packaged shell suites
  pass) and W264 rebuilt all three local tarballs from clean `755441d3c7`
  with the new `check_packaged_payload.sh` helper (full audit 41/0 aarch64,
  41/0 x86_64, static 12/0 macOS) but some helpers/tests still
  reference repo-only paths and are not all standalone from the tarball.
- **HA/failover (W3):** pgrust HA supervisor/lease/fencing remains
  `production_supported=false`; single-node deployments must keep
  `pgrust.ha_lease_file` unset and use native PG18 backups/restore for recovery.
