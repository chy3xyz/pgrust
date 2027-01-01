# Backup, Restore, and PITR Runbook

Status: operational runbook for pgrust v0.4-beta and PostgreSQL 18. This runbook
covers the scripts in `scripts/ops/` and the supported backup, restore-drill, and
point-in-time recovery (PITR) procedures.

**Production posture:** pgrust v0.4-beta is not recommended as a production
primary. For the current analytical-replica wedge, the native PostgreSQL 18
cluster is the source of truth and pgrust is a read-only replica/query engine.
Keep native PostgreSQL 18 backups and PITR procedures in place; do not treat a
pgrust cluster as the only copy of data you cannot afford to lose.

## 1. Safety rules

These rules apply to every procedure in this runbook:

- **Never restore over a live or non-empty data directory.** Restore into a new
  disposable or staging directory, verify it, and only then cut over. The
  scripts in this runbook enforce disposable-target rules and refuse unsafe
  targets; production restore steps must preserve the same discipline.
- **Do not put passwords in argv, shell history, logs, or metadata.** Prefer
  `PGPASSFILE` with mode `0600`, a systemd credential, or the scripts'
  `--password-file` option. The scripts never print the password, and
  `backup_logical.sh` sets `umask 077` for dump files.
- **Backups contain sensitive data.** Encrypt dumps and globals before they
  leave the host or staging area. Store keys separately from backups.
- **A backup is not evidence until it has been restored and verified.** Run
  restore drills at least weekly and record the result and measured RTO.
- **Use official PostgreSQL 18 tools for backup, restore, and PITR.** pgrust
  release tarballs ship pgrust server/companion binaries (`postgres`, `initdb`,
  `psql`, `pg_controldata`, `pg_checksums`, `pg_waldump`), not the official
  PostgreSQL 18 `pg_dump`, `pg_restore`, `pg_basebackup`, `pg_verifybackup`,
  `pg_upgrade`, or `pg_ctl`. Point `PG_BIN` / `--pg-bin` at an official
  PostgreSQL 18 installation (or use a container image that actually contains
  the official client tools). The scripts fail clearly when a required binary
  is missing and enforce major version 18.
- **Keep WAL archives separate from the primary's data disk.** A WAL archive on
  the same failed volume is not a recovery archive. Replicate the archive
  offsite and monitor archive failures.
- **No destructive defaults.** Pruning is opt-in (`--keep` / `--prune`), and
  restore/PITR targets are disposable by default. Read the `--help` output and
  use `--dry-run` / `--check` before scheduling any new invocation.

## 2. Supported tool matrix

The repository has three different delivery shapes. Do not assume a tool exists
just because it exists in another shape.

| Tool / capability | pgrust release tarball | Repo `Dockerfile` fork image | Official PostgreSQL 18 install |
|---|---|---|---|
| Server | pgrust `bin/postgres` | pgrust `postgres` (`/usr/local/bin`) | `postgres` |
| Cluster initialization | pgrust `bin/initdb` (data checksums on by default) | pgrust `initdb` (`/usr/local/bin`) | `initdb` |
| `psql` | pgrust `bin/psql` | Official PG18 `psql` retained | `psql` |
| `pg_dump`, `pg_restore` | Not documented/shipped | Official PG18 client tools retained | Included |
| `pg_basebackup`, `pg_verifybackup` | Not documented/shipped | Official PG18 client tools retained | Included |
| `pg_isready` and other PG18 client tools | Not documented/shipped | Official PG18 client tools retained | Included |
| pgrust companion tools `pg_controldata`, `pg_checksums`, `pg_waldump` | Shipped as `bin/pg_controldata`, `bin/pg_checksums`, `bin/pg_waldump` (pgrust builds) | pgrust companion binaries retained as server-side binaries | Included (official PG18 versions) |
| Other official PG18 tools (`pg_upgrade`, `pg_ctl`, `pg_rewind`, `pg_resetwal`, `pg_archivecleanup`, `pg_walsummary`, `pg_createsubscriber`, `pg_test_fsync`, `pg_test_timing`, `pg_dumpall`) | Not shipped | Stock server-side binaries removed; pgrust server binaries used instead | Included |
| Share files | `share/` tree beside `bin/` | pgrust share tree staged under `/usr/local/bin/share` (`PGRUST_PGSHAREDIR`) | Included |

Details and caveats:

- The release README documents that each pgrust tarball carries pgrust's own
  `bin/postgres`, `bin/initdb`, and `bin/psql`, plus the share files they read.
  It does not document native backup, restore, upgrade, control, or checksum
  tools.
- The source tree also has maintenance/utility crates under `crates/bin/`
  (`pg_combinebackup`, `pg_walsummary`, `waldesc`, `pagemask`, `fuzzgen`,
  `xtask`). They are not a substitute for the official PG18 backup/restore/PITR
  tools and should not be assumed present in a release tarball; check the
  release `MANIFEST.txt`/tarball before relying on any of them.
- The repository `Dockerfile` builds on the official PostgreSQL 18 image,
  removes the stock server-side binaries, and installs pgrust's `postgres` and
  `initdb`. It intentionally retains the official PostgreSQL 18 client tools
  (`psql`, `pg_dump`, `pg_restore`, `pg_isready`, `pg_basebackup`,
  `pg_verifybackup`, and others) for operator access and backup/restore drills.
  The README's description of the prebuilt Docker Hub image says its only C
  PostgreSQL component is `psql`, so verify the actual image you deploy before
  assuming `pg_dump`/`pg_restore`/`pg_basebackup` are present, for example:
  `docker run --rm --entrypoint sh IMAGE -c 'command -v psql pg_dump pg_restore pg_basebackup pg_verifybackup'`.
- The published pgrust `initdb` enables data page checksums by default
  (`-k`/`--data-checksums` is the default; `--no-data-checksums` disables).
  The tarball ships the pgrust companion `bin/pg_checksums` (and
  `bin/pg_controldata`/`bin/pg_waldump`) for pgrust data directories; it does
  not replace official PG18 backup/restore tools.

### Tools required by each script

| Script | Required binaries | Where they must come from |
|---|---|---|
| `scripts/ops/backup_logical.sh` | `pg_dump`, `psql`; `openssl` when `--encrypt` is enabled | Official PostgreSQL 18 client tools via `PG_BIN`/`--pg-bin` or `PATH`; major 18 is enforced. `openssl` from `PATH` or `OPENSSL_BIN` |
| `scripts/ops/wal_archive_crypt.sh` | `bash`, `perl` (`Digest::SHA` core, shared `hmac_sha256_file.pl`), `openssl` (AES-256-CBC/PBKDF2), `sha256sum` or `shasum`; `python3` optional for fsync (falls back to `sync`); no database connection | OpenSSL from `PATH` or `OPENSSL_BIN`; no PostgreSQL client/server binaries required |
| `scripts/ops/basebackup_crypt.sh` | `backup`: `pg_basebackup`, `pg_verifybackup`, `openssl`, `tar`, `perl` (`hmac_sha256_file.pl`), `sha256sum` or `shasum`; `restore`: `pg_verifybackup`, `openssl`, `tar`, `perl`, `sha256sum`/`shasum`; `verify`: `sha256sum`/`shasum` + `perl` and `--passphrase-file` (MAC recomputation; no DB); `python3` optional for fsync/fsync-tree (falls back to `sync`) | Official PostgreSQL 18 tools via `PG_BIN`/`--pg-bin` or `PATH` (major 18 enforced); pgrust release tarballs do not ship `pg_basebackup`/`pg_verifybackup`; OpenSSL from `PATH` or `OPENSSL_BIN` |
| `scripts/ops/prune_backup_stores.sh` | `bash`, `find`, `awk`, `sed`, `date`, `stat`, `sha256sum` or `shasum`; `python3` optional for fsync/JSON validation/date fallback; no database connection, passphrase/MAC key, `openssl`, `perl`, `tar`, or PostgreSQL binaries required | POSIX utilities + SHA-256 tool; retains compatibility with bash 3.2+/macOS and Linux |
| `scripts/ops/prune_backup_stores_systemd.sh` | `bash` + sibling `prune_backup_stores.sh`; no database connection, network, passphrase/MAC key, `openssl`, `perl`, or PostgreSQL binaries required | systemd `pgrust-backup-prune.service` wrapper (W238): validates non-secret `PRUNE_*` env knobs and execs `prune_backup_stores.sh` with fixed `--apply --confirm-retention`; config errors exit 2, tool errors propagate (0/1/2) |
| `scripts/ops/backup_keyring.sh` | `bash` + sibling `mac_key_lib.sh`/`hmac_sha256_file.pl` + `backup_logical.sh`/`wal_archive_crypt.sh`/`basebackup_crypt.sh`/`rekey_backup_envelope.sh` as needed; `perl` (`Digest::SHA` core) for HMAC, `openssl` for decrypt/key checks; `python3` optional for fsync/ISO timestamps (falls back to `sync`); no database connection | POSIX utilities + SHA-256 tool + OpenSSL/Perl; KMS/HSM hooks are operator commands/key files; no built-in KMS/HSM/cloud client and no command execution in `check`/`status`/dry-run |
| `scripts/ops/pitr_encrypted_cadence.sh` | `basebackup_crypt.sh` + `wal_archive_crypt.sh` helpers (both require `perl` for HMAC-SHA256 verification); `pg_verifybackup`, `psql`, `postgres` (official PostgreSQL 18); `python3` optional for fsync/ISO timestamp parsing | Official PostgreSQL 18 tools via `--pg-bin`/`PG_BIN` or `PATH` (major 18 enforced); `basebackup_crypt.sh`/`wal_archive_crypt.sh` default beside the script or passed via `--basebackup-crypt`/`--wal-archive-crypt`; no remote/KMS tool required (passphrase file only) |
| `scripts/ops/restore_drill.sh` (`--mode local`) | `initdb`, `postgres`, `pg_restore`, `psql`; `openssl` for encrypted `.dump.enc` dumps | Official PostgreSQL 18 server+client tools via `PG_BIN`/`--pg-bin` or `PATH`; major 18 is enforced. `openssl` from `PATH` or `OPENSSL_BIN` |
| `scripts/ops/restore_drill.sh` (`--mode docker`) | Docker CLI and a locally present `postgres:18` image | The image must be pre-pulled/preloaded; the script never pulls images |
| `scripts/ops/pitr_drill.sh` | `pg_basebackup`, `pg_verifybackup`, `psql`; native target also `postgres`; pgrust target uses pgrust `postgres` (optional `psql`) and share tree via `--target-pg-bin`/`--target-pgrust-sharedir` | Official PostgreSQL 18 tools via `PG_BIN`/`--pg-bin` or `PATH` for backup/verify/client; major 18 is enforced for native and pgrust target binaries |
| `scripts/ops/pitr_cadence.sh` | `pg_verifybackup`, `pg_waldump`, `psql`, `postgres`, `pg_basebackup` (official PostgreSQL 18); `python3` only when `pg_verifybackup` is absent (built-in manifest verifier); invokes `pitr_drill.sh` for full drill | Official PostgreSQL 18 tools via `--pg-bin`/`PG_BIN` or `PATH`; major 18 enforced for `pg_verifybackup`/`pg_waldump` (and drill tools); pgrust tarballs' `pg_waldump` is accepted only for standalone archive checks, not native PITR restore |
| `scripts/ci/live-pgrust-drills.sh --modes self-pitr --experimental-pgrust-pitr` | Built pgrust `postgres`/`initdb`/`psql` + share tree; official PG18 `pg_basebackup`, `pg_verifybackup`, `psql` | Experimental repeatable self-PITR harness (W119 adds concurrent-writer-during-basebackup and `pgrcolumnar` DML/flush/compaction scenarios; W126 adds extra-database/schema/sequence+DDL-during/after-backup and `pgrcolumnar` by-reference `pgrc_archive_parts` + missing-archive-part negative; W141 adds multi-promotion timeline history 1->2->3 via `--promote-archive`/`--target-timeline`/`--expect-timeline` plus corrupted `.pgrc` part, truncated/garbage WAL segment, and missing-timeline-history negatives; W143 adds in-tree SQL-only extension `intagg` create/use, large-object `lo_*` create/put/append, long-running transaction abort/commit-before-target/commit-after-target scenarios via `--long-transaction-sql`/`--long-transaction-outcome`, and a tablespace scenario with `--relocate-tablespaces` `pg_basebackup -T` mapping); requires `--bin-dir` (artifact) and `--pg-bin`/`PG_BIN` (or PG18 tools on `PATH`); default without `--experimental-pgrust-pitr` only checks the gate and SKIPs, and missing PG18 tools SKIP the experimental step with an explicit reason |
| `scripts/replication/walgen_lifecycle_drill.sh` | pgrust artifact `postgres`/`initdb`/`pg_waldump`/`psql` + `share/postgres.bki`; official PG18 `psql`, `pg_basebackup`, `pg_verifybackup` | Disposable WALGEN lifecycle + hot-standby + failover drill (multi-table publish/DDL/TRUNCATE/rewrite/reclaim/drop, clean + SIGQUIT crash recovery, `pg_waldump` `TABLE_DIR_GEN`, hot-standby streaming, pause/SIGKILL restart, four WALGEN negatives, gated promotion). `--check` validates tools/ports/plan; `--no-promote` exits 0 after streaming/negatives; promotion requires `--experimental-pgrust-promote` (otherwise exit 3). 49 offline cases in `scripts/replication/test_replication_drills.sh` |
| `scripts/ops/walgen_fault_repair_drill.sh` | pgrust `postgres`/`initdb`/`psql` + share; pgrust `pg_checksums` with `--repair-walgen`; prebuilt Linux `walgen_fault_shim.so` | Experimental disposable WALGEN publish fault-injection (one-shot shim EIO/ENOSPC/EACCES on fsync/open/rename/write/dir fsync) + offline `--repair-walgen` positive/negative/write-fault/stale-tmp drill; 22 PASS stages, optional `--json-report` validated by `scripts/ci/experimental_report.py walgen-fault-repair`; 23 offline cases in `scripts/ops/test_walgen_fault_repair_drill.sh` |
| `scripts/ops/filesystem_fault_drill.sh` | root in a privileged Linux container with `dmsetup` (`linear`+`error`), `losetup`, `mkfs.ext4`, `mount`, `e2fsck`, `runuser`, `postgres` user; pgrust `postgres`/`initdb`/`psql` + share and `pg_checksums --repair-walgen`; disposable image `scripts/ops/filesystem_fault_drill.Dockerfile` | Experimental real loop+dm ext4 fault lab: real ENOSPC publish/repair, real block-layer EIO publish/CHECKPOINT, SIGKILL + detach/remount crash recovery; 6 PASS stages + JSON; `--work-dir` should be container-local (`/tmp`), mount artifact read-only and evidence writable; 23 offline cases; **not** true power-loss (dm-flakey absent on OrbStack kernel) |

Common prerequisites: bash (the scripts are compatible with bash 3.2+), standard
POSIX utilities (`find`, `awk`, `sed`, `mktemp`, `date`, `cp`, `rm`), and either
`sha256sum` or `shasum` for SHA-256 verification.

### Script behavior and exit codes

| Script | Purpose | Dry-run/check | Exit codes |
|---|---|---|---|
| `backup_logical.sh` | Consistent custom-format logical dump of one database, plus `.sha256` and `.meta`, optional compression, streaming OpenSSL AES-256-CBC encryption (`.dump.enc`) using passphrase or KMS-envelope operator wrap command with encrypt-then-MAC HMAC-SHA256 (`mac_alg`/`ciphertext_mac` in `.meta`), optional independent MAC key file / KMS/HSM MAC-key unwrap hook (`--mac-key-file`/`--mac-kms-unwrap-command`/`--mac-key-id`, W230 v3, `.meta` `mac_key_source`/`mac_key_id`), verified offsite directory replication/manifest, immutable offsite mode (`--offsite-immutable`, 0444 files + `immutable-manifest.tsv` v2 or v3 for independent MAC key, `--offsite-verify-immutable`, optional `--offsite-chattr`, MAC verification with passphrase or `--kms-unwrap-command` plus optional independent MAC key), and local/offsite retention pruning | `--dry-run` / `--check`: validates arguments, tools, connection, server version, and output directory; no dump or prune; `--offsite-verify-immutable --offsite-dir DIR`: standalone fail-closed verification without a database connection | `0` success, `1` runtime/validation error, `2` usage error |
| `wal_archive_crypt.sh` | PostgreSQL `archive_command`/`restore_command` helper: `push` stream-encrypts one completed WAL segment/history/backup-history file (or pgrust by-reference archived columnar part `<24hex>.<8hex>.pgrc`) with OpenSSL AES-256-CBC/PBKDF2 + encrypt-then-MAC HMAC-SHA256 into `<name>.enc`, writes fsynced `wal-archive-manifest.tsv` (format `pgrust-wal-archive-manifest-v2`, or v3 with `mac_key_source`/`mac_key_id` when an independent MAC key/KMS MAC hook is configured; `mac_alg`/`ciphertext_mac`), idempotent on identical plaintext, fails closed on differing/orphan/symlink/traversal; `fetch` verifies ciphertext hash/size and HMAC, decrypts atomically to exact `--target`, rejects wrong key/corrupt/missing, supports verified `--offsite-dir` fallback; `verify` read-only fail-closed manifest/object/offsite/MAC validation (requires `--passphrase-file`, plus optional `--mac-key-file`/`--mac-kms-unwrap-command` for independent-MAC v3 artifacts); push optionally replicates verified encrypted objects to `--offsite-dir` with mode-0444 objects and append-only `immutable-manifest.tsv` v2/v3 (`--offsite-immutable`, optional `--offsite-chattr`) | `--check` / `--dry-run`: validates arguments, tools, passphrase file, source/manifest/object state and paths without writing/encrypting/decrypting; `verify` / `--verify-archive`: read-only validation without a database connection but with `--passphrase-file` for HMAC recomputation | `0` success, `1` runtime/validation error, `2` usage error |
| `basebackup_crypt.sh` | Encrypted basebackup: `backup` runs official PG18 `pg_basebackup -w -X none -c fast\|spread` into a private temp dir, `pg_verifybackup` fail-closed, deterministic tar, stream OpenSSL AES-256-CBC/PBKDF2 + encrypt-then-MAC HMAC-SHA256 to 0600 temp, atomic no-overwrite `<label>/basebackup.tar.enc` + fsynced `basebackup-manifest.tsv` (`pgrust-basebackup-manifest-v2`, or v3 with `mac_key_source`/`mac_key_id` when an independent MAC key/KMS MAC hook is configured; `mac_alg`/`ciphertext_mac`), deletes plaintext temp dir, idempotent/conflict-refusing, optional verified `--offsite-dir` with `--offsite-immutable` 0444 + append-only `immutable-manifest.tsv` v2/v3 and `--offsite-chattr` honest fallback; `restore` verifies MAC/ciphertext and stream-decrypts through tar (safe member validation, no plaintext tar) into staging, `pg_verifybackup`, atomic target publish (failed restore leaves target absent; `--offsite-dir` verified fallback); `verify`/`--verify-backup` read-only fail-closed manifest/object/offsite/immutable/MAC validation (requires `--passphrase-file`, plus optional `--mac-key-file`/`--mac-kms-unwrap-command` for independent-MAC v3 artifacts) with optional `--list` | `--check` / `--dry-run`: validates arguments, tools, passphrase file, paths and existing manifest/object state without backup/encryption/decryption/target writes; `verify` is always read-only | `0` success, `1` runtime/validation error, `2` usage error |
| `prune_backup_stores.sh` | Local mutable encrypted basebackup/WAL retention (W236): validates all local v2/v3 basebackup/WAL manifests and ciphertext SHA-256/byte integrity before any mutation; basebackup retention by `--keep-last N` (default 1, newest protected), `--max-age-seconds S`, repeatable `--protect-label`/`--protect-labels FILE`; WAL pruning requires `--basebackup-dir` and keeps every WAL entry `received_at_utc >= oldest_retained_basebackup_recorded_at_utc - --wal-safety-margin-seconds` (default 3600; `--wal-protect-since-time` can only expand protection), always keeps `*.history` and the newest `*.backup`, keeps `*.pgrc` whose 24-hex prefix matches a kept segment, and refuses to prune all WAL entries; `--apply --confirm-retention` quarantines selected label dirs/WAL objects under the same store root, atomically rewrites the WAL manifest with kept records, then deletes quarantine (failures roll back; leftover quarantine fails closed); `--report-json` atomic mode-0600 report (`pgrust-backup-store-prune-report-v1`); refuses immutable/offsite stores, `immutable-manifest.tsv`, 0444/read-only files, symlinks, malformed manifests and `--offsite-dir`; local mutable stores only | `--check` / `--dry-run` (default report-only without `--apply`): validates arguments/stores/manifests/ciphertext hashes and prints the plan; no store mutation or database connection; report written only if explicitly requested; `--apply` requires `--confirm-retention` | `0` success, `1` validation/runtime error, `2` usage error |
| `prune_backup_stores_systemd.sh` | W238 systemd wrapper for the scheduled `pgrust-backup-prune.service`: validates non-secret `PRUNE_*` knobs from `/etc/pgrust/backup.env` (required `PRUNE_BASEBACKUP_DIR`/`PRUNE_KEEP_LAST`/`PRUNE_REPORT_JSON`; optional WAL dir, max age, safety margin, protect label/labels file; rejects `PRUNE_EXTRA_ARGS`, `PRUNE_NOW_EPOCH`, and `PRUNE_*OFFSITE*`/immutable overrides fail closed), then execs sibling `prune_backup_stores.sh` with fixed `--apply --confirm-retention` and one argv element per value (no eval/shell splitting; no secrets read/logged) | config/knob validation fails before invoking the prune tool; the tool itself is only ever called with `--apply --confirm-retention` (no dry-run/offsite/immutable modes accepted from env) | `0` prune success, `1` prune validation/runtime error, `2` wrapper config error or prune usage error |
| `offsite_worm_s3_provider.sh` | Reference AWS S3 Object Lock WORM provider adapter (W244, contract `pgrust-offsite-worm-provider-result-v1`): `put`/`stat`/`get`/`list`; bash 3.2+, Perl core `JSON::PP`/`Time::Local`/`IO::Handle` (official `postgres:18` has Perl but no python3/jq/aws), `sha256sum`/`shasum`, and configurable `aws` CLI (default `aws`); mode-0600 non-symlink JSON or key=value config (no secrets; credentials inherited only by `aws`); write-once conditional `put-object --if-none-match '*'` with Object Lock mode/retain-until + metadata, `head-object` proof (`worm_proven:true` only with valid lock/future retention/VersionId/metadata); `stat` proof report; `get` private-temp verified atomic no-overwrite download; bounded-pagination `list`; fake-AWS offline/live-stub tests only — **no real AWS S3/Object Lock validation**, operator real-bucket drill required (see `docs/production/offsite-worm-s3-provider.md`, repo-only and not in release tarballs) | No built-in dry-run: `stat`/`list` are read-only; `put`/`get` validate config/file/hash/bytes/key before AWS and verify proof/bytes; invalid config/key/file or failed proof returns nonzero (no stdout), errors fail closed | `0` success/help, `1` validation/proof/provider error, `2` usage error |

| `offsite_worm.sh` | W243 offsite/WORM provider contract manager: validates local immutable offsite source (`immutable-manifest.tsv` v2/v3 + encrypted objects/manifests, no symlinks/unsafe paths/extra files) and ships via provider contract (`put`/`stat`/`get`/`list`), validates proof fields/retention/sha256/bytes, appends mode-0600 JSONL journal (`pgrust-offsite-worm-journal-v1`) and writes mode-0600 reports (`pgrust-offsite-worm-report-v1`); `verify` is read-only stat+get+sha/bytes/proof check; `status` summarizes journal (`pgrust-offsite-worm-status-v1`); `--require-worm` rejects local 0444/non-WORM/expired/short proofs and defaults requested lock mode to `COMPLIANCE` | `ship` default/`--dry-run`/`--check`: validates source/config/provider/journal/report integrity and prints plan; no provider calls/journal/provider mutation; `--apply [--confirm-ship]` ships idempotently; verify executes read-only | `0` success/PASS/PLANNED, `1` validation/runtime/provider failure, `2` usage error |
| `offsite_worm_local_provider.sh` | W243 reference local provider implementing the offsite/WORM provider contract over a local directory (not WORM): write-once mode-0444 objects, append-only mode-0600 provider journal, refuses overwrite/conflict/symlink/traversal, verifies sha256/bytes on stat/get/list, always reports `object_lock_mode:"none"`, `retain_until_utc:null`, `worm_proven:false` | provider CLI `put`/`stat`/`get`/`list`; `--help`; config parsed only after mode-0600 non-symlink security validation | `0` success, `1` operation/validation error, `2` usage/config error |
| `restore_drill.sh` | Restore a custom-format dump (including encrypted `.dump.enc` with `--passphrase-file` for openssl-aes-256-cbc or `--kms-unwrap-command` for kms-envelope; ciphertext checksum verified before decrypting into a private 0700 temp dir) into a brand-new disposable PostgreSQL 18 cluster (local or Docker), verify integrity/counts/checksums/SQL, then clean up | `--dry-run` / `--check`: validates arguments, tools, dump/checksum, KMS metadata/command or passphrase, and target safety; no server start | `0` success, `1` runtime/validation error, `2` usage error |
| `rekey_backup_envelope.sh` | Atomically rewrap the wrapped DEK in a local kms-envelope backup `.meta` (`--old-unwrap-command`, `--new-wrap-command`, `--new-key-id`; ciphertext/.sha256 unchanged, no plaintext), refusing read-only `.meta` unless `--force-readonly` and refusing backups recorded in `immutable-manifest.tsv` | `--dry-run` / `--check`: validates arguments/options/metadata/checksum/immutability rules; no KMS command or metadata write | `0` success, `1` runtime/validation error, `2` usage error |
| `backup_keyring.sh` | Keyring/key-rotation lifecycle tool (W242): validates non-secret `pgrust-backup-keyring-v1` TSV keyring (owner-only `0600`/`0400`, non-symlink refs-only rows with `key_id`/`role`/`provider_type`/`file`/`wrap_command`/`unwrap_command`/`envelope_file`/`status`/`created_at_utc`/`retire_after_utc`/`notes`; roles `encryption-passphrase`/`kms-envelope`/`mac-key`/`mac-kms`; statuses `active`/`retiring`/`retired`), read-only `status` classification (unknown/retired refs, active/retiring counts, immutable/offsite counts), fail-closed read-only `verify-all` over mixed key epochs (tries active/retiring passphrase entries for unrecorded v2 keys, matches independent `mac_key_id`/`kms_key_id` exactly, invokes `basebackup_crypt.sh verify`, `wal_archive_crypt.sh verify`, `backup_logical.sh --offsite-verify-immutable` where uniform and read-only local logical verification, rejects missing/wrong/retired/ambiguous/tampered/v2-v3 mismatch/immutable-manifest errors), batch local logical `kms-envelope` `rekey-logical` via `rekey_backup_envelope.sh` (dry-run default; `--apply --confirm-rotation`; optional independent MAC file/KMS-hook rotation; refuses immutable/offsite; idempotent already-new; ciphertext/.sha256 unchanged; batch `.meta` rollback on failure), and `retire` (read-only plan default; refuses if any artifact references/needs/verifies with the key or verification fails; `--apply --confirm-retire` atomically rewrites keyring status to `retired` mode 0600 with fsync, never deletes key files/commands). Atomic mode-0600 JSON reports (`pgrust-backup-keyring-status-v1`/`-verify-v1`/`-rekey-v1`/`-retire-v1`) never contain secrets | `check`: schema/refs only, no commands/writes; `status`: read-only scan, no commands; `rekey-logical`: dry-run default prints plan/writes optional report, no KMS commands or mutations, `--apply` requires `--confirm-rotation`; `retire`: dry-run plan default, `--apply` requires `--confirm-retire`; no automatic scheduler/expiry enforcement | `0` success/PASS, `1` verification/operation/refusal failure, `2` usage error |
| `backup_cadence.sh` | Scheduled/frequent cadence verification: discovers newest local/offsite backup set, verifies sidecar format/security/ownership, metadata, checksum, offsite byte/SHA-256/sidecar equality and `offsite-manifest.tsv` `status=verified`, age/RPO, retention counts, plaintext/encryption policy, then optionally runs `restore_drill.sh` (offsite preferred) to measure wall-clock RTO and emits JSON/Markdown reports plus append-only JSONL history | `--dry-run` / `--check`: validates artifacts/RPO/retention and (in full mode) `restore_drill.sh --dry-run`; no server, reports, history, or work dir; `--verify-only`/`--no-restore` skips the restore | `0` PASS, `1` verification/restore failure, `2` usage error |
| `pitr_cadence.sh` | Scheduled/recorded PITR cadence: discovers newest plain/tar basebackup set, verifies `backup_manifest` (official `pg_verifybackup` or built-in JSON/checksum helper), checks backup age/RPO and manifest WAL-Ranges, validates WAL archive names/continuity/timeline history/unique segments/freshness with `pg_waldump`, then optionally runs `pitr_drill.sh --offline` to restore into a disposable PG18 target, verify assertions, measure wall-clock RTO, check temp cleanup, and emit JSON/Markdown reports plus append-only JSONL history. Gated experimental `--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR` (W190, §5.5) validates a pgrust artifact, WALGEN stamps and `.pgrc` parts, then runs the offline pgrust->pgrust self-restore; never production evidence | `--check` / `--dry-run`: validates artifacts/archive/RPO and prints the plan; no server, reports, history, or work dir; `--verify-only` skips the drill | `0` PASS, `1` verification/drill failure, `2` usage error, `3` gated (`--mode pgrust` without `--experimental-pgrust-pitr`) |
| `pitr_encrypted_cadence.sh` | Encrypted PITR cadence (W222, native default): verifies encrypted basebackup (`basebackup_crypt.sh verify`) and encrypted WAL archive (`wal_archive_crypt.sh verify`), optional separate local immutable-style basebackup/WAL offsite dirs, manifest age/RPO limits, then optionally restores the encrypted basebackup via `basebackup_crypt.sh restore` and recovers through a disposable native PostgreSQL 18 target whose `restore_command` calls `wal_archive_crypt.sh fetch` (invoked via `/bin/sh` so systemd `PrivateTmp` works even when `/tmp` is noexec); verifies table/row/checksum/SQL assertions and promoted timeline, measures wall-clock RTO, checks disposable cleanup, and writes mode-0600 JSON/Markdown reports plus append-only JSONL history (`pgrust-encrypted-pitr-cadence-report-v1` / `pgrust-encrypted-pitr-cadence-history-v1`). W235 live-fires the deployed service/timer under real systemd PID1 (native PG18 and gated pgrust-source modes). W227 adds explicitly gated experimental `--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR`: validates pgrust artifact binaries/share + `pg_checksums`, structurally validates/counts W219 pgrust `.pgrc` archive parts (`--expect-pgrc-archive-parts N`), recovers through a disposable pgrust target with `pgrust-target`/`pg-checksums` checks, and marks reports/history `experimental=true`, `production_supported=false`, `source_flavor=pgrust`, gate fields (never production evidence); native mode stays the supported PG18 encrypted path and native report/history values are preserved. W232 live-validates the gated mode from a pgrust 0.4 TLS/SCRAM source (`ssl=on`, `hostssl ... scram-sha-256`, `hostnossl ... reject`, `verify-full` + `PGPASSFILE`, W226 MAC manifests, 27 encrypted WAL entries incl. 22 `.pgrc`, verify-only + T1/T2 PASS, `experimental=true`, `production_supported=false`) | `--check` / `--dry-run`: validates arguments, encrypted artifacts/manifests/offsite, pgrust artifact when selected, age/RPO, passphrase file metadata, tools and prints plan; no restore, server, work dir, reports, or history written; `--verify-only` skips restore but records reports/history (works for native and gated pgrust inputs) | `0` PASS, `1` verification/drill failure, `2` usage error, `3` gated (`--mode pgrust` without `--experimental-pgrust-pitr`) |
| `pitr_drill.sh` | PITR drill: base backup plus archived WAL recovered to a target time or LSN in a disposable cluster, verify, then clean up. Default target is native PostgreSQL 18; experimental `--target-flavor pgrust --target-pg-bin DIR` recovers into pgrust itself | `--dry-run` / `--check`: validates arguments, tools, source connection (skipped with `--offline --basebackup`), WAL archive, basebackup directory, target flavor/binaries/share, and target settings; no base backup, source SQL, recovery, or temp dirs | `0` success, `1` runtime/validation error, `2` usage error, `3` pgrust source/target path gated |
| `walgen_lifecycle_drill.sh` | Disposable pgrcolumnar WALGEN lifecycle, hot-standby streaming, pause/SIGKILL failover and recovery-negative drill (official PG18 `pg_basebackup`/`pg_verifybackup` + pgrust standby); gated promotion via `--experimental-pgrust-promote` | `--check`/`--dry-run`: validates artifact/PG18 tools/versions/ports/work dir and prints plan; no server, writes nothing | `0` success (or `--check`/`--no-promote`), `1` runtime/validation error, `2` usage error, `3` promotion gated |
| `walgen_fault_repair_drill.sh` | Disposable pgrust WALGEN publish fault-injection + offline `--repair-walgen` drill (fault shim one-shot errors; old stamp preserved pre-rename, tmp cleanup/stale-tmp refusal, post-rename dir-fsync rerun idempotent; JSON report validated fail-closed) | `--check`/`--dry-run`: validates options/artifact/pg_checksums `--repair-walgen`/shim/ports/work dir/JSON report path and prints plan; no server, writes nothing | `0` success (or `--check`), `1` runtime/validation failure, `2` usage error |

Run `scripts/ops/<script>.sh --help` for the complete option list.

W158 note: `scripts/ops/walgen_fault_repair_drill.sh` validates offline
`pg_checksums --repair-walgen` write-fault behavior (old `WALGEN` preserved
until durable rename, tmp cleaned, stale `WALGEN.tmp` refused, loud post-rename
dir-fsync failure with idempotent rerun) using `scripts/ops/walgen_fault_shim.c`.
Its 23 offline cases run in `scripts/ci/verify-all.sh --lane script-dry-runs`;
the live drill and W152 lifecycle `--no-promote` regression run in the gated
`walgen` job of `.github/workflows/experimental-live-drills.yml` (local Linux
Docker equivalent 22 + 16 PASS stages recorded under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w158-walgen-ci/`; hosted Actions
remain disabled, so no hosted run is claimed). The repair mode is an explicit
offline operator action on a stopped cluster, not automatic startup recovery.

W161 note: `scripts/ops/filesystem_fault_drill.sh` adds real loopback-ext4 +
`dm-linear`/`dm-error` fault scenarios in privileged Docker (real ENOSPC
during publish/`--repair-walgen`, real block-layer EIO during publish and
CHECKPOINT with offline `e2fsck -fy`/remount, SIGKILL of the pgrust process
group with uncommitted publish flush + loop/dm detach/remount). It exposed
and fixed recovery cleanup leaving `WALGEN` naming an aborted generation
above effective `CURRENT`; after recovery `WALGEN/CURRENT` agree. True
power-loss/dropped/torn writes are not simulated: `dmsetup targets` on this
host lacks `dm-flakey`/`dm-delay`; evidence is under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w161-powerloss/`.

W165 note: offline `pg_checksums --check --wal-dir` / `--repair-walgen`
now uses the stopped primary's `pg_xact` CLOG plus shutdown `pg_control`
`nextXid` to classify publisher transactions conservatively. Ahead-of-effective
`TABLE_DIR_GEN` records whose publisher is provably aborted (CLOG `ABORTED`,
or clean-primary `DB_SHUTDOWNED` crash-implicit in-progress with no prepared
transaction state) are ignored and counted (`Columnar WAL aborted generation
records ignored`); repair plans safely around them (valid stamp no-op,
missing/corrupt stamp rebuilt from the effective chain). Committed ahead
records still fail `missing_generation` (`publisher fxid ... status
committed`); in-progress in a recovery/standby image (`DB_SHUTDOWNED_IN_RECOVERY`),
prepared transactions, subcommitted/unknown/epoch-aliased/missing or
truncated `pg_xact`, malformed/conflicting records, and `WALGEN`/CURRENT
stamp mismatches still fail closed with no writes on repair refusal. Live
validation on a real crash-killed pgrust PGDATA (`postgres:18 --network
none`, W161 artifact + fresh `pg_checksums`): check PASS read-only with 3
aborted ignored, repair no-op exit 0 ignored 3, committed/prepared/unknown
copies exit 1, committed retry check PASS; tests 60/61 CLI + 17 unit;
evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w165-walgen-offline/`.

## 3. Daily logical backup

### 3.1 What is covered

`backup_logical.sh` runs official PostgreSQL 18 `pg_dump -Fc` (custom format) for
one database. It writes:

- `<safe_db>_<YYYYMMDDTHHMMSSZ>[_n].dump` — the custom-format dump, mode `0600`
  under the script's `umask 077`; with `--encrypt openssl-aes-256-cbc` (or
  `auto` with a passphrase file) the artifact is named `...dump.enc` and is
  the AES-256-CBC ciphertext produced by streaming `pg_dump` through OpenSSL
  (no unencrypted dump is written to disk);
- `<dump>.sha256` — standard `<64-hex>  <basename>` checksum over the published
  artifact (ciphertext for encrypted backups);
- `<dump>.meta` — key/value metadata (backup file/path, UTC timestamps, duration,
  database, host/port/user, server version, `pg_dump` version/path, compression,
  byte count, SHA-256; encrypted backups also record `encryption=`,
  `cipher=aes-256-cbc`, `kdf=pbkdf2`, `kdf_iter=200000`,
  `kdf_digest=sha256`, `salted=yes`, `plaintext_format=pg_dump-custom`;
  `kms-envelope` additionally records `kms_wrap_scheme=operator-command-v1`,
  `kms_key_id`, and `wrapped_dek=<base64>`). It never contains a password, the
  encryption passphrase, plaintext dump bytes, or the raw DEK.

The dump is written to a temporary partial file in the output directory, its
SHA-256 is computed and self-checked, and only then is it moved into place. A
failed dump does not publish a partial `.dump` file. The script validates the
connection with `psql` and checks that the server reports PostgreSQL 18
compatibility and that `pg_dump` is major version 18 before dumping.

**Not included:** cluster roles/globals, tablespace definitions, or WAL. Dump
globals separately with official PostgreSQL 18 `pg_dumpall --globals-only` (see
below). Logical dumps support a recovery point at the dump snapshot; for
point-in-time recovery also configure WAL archiving and base backups (Section 5).

### 3.2 Credentials and connection

Use a dedicated backup role with read access to the databases it dumps (and
`REPLICATION` only if you separately use `pg_basebackup`). Connection settings
come from options or standard libpq environment variables: `PGHOST`, `PGPORT`,
`PGUSER`, `PGPASSWORD`, `PGPASSFILE`, and `PGDATABASE` (or `--db`).

Prefer `PGPASSFILE` (mode `0600`) or `--password-file` (first line read into
`PGPASSWORD` for child processes only) over `PGPASSWORD` in a shell. Do not use
`set -x` in cron/systemd wrappers around these commands, and do not pass
passwords on the command line. For TLS/SCRAM sources, export standard libpq
TLS settings alongside `PGPASSFILE` (for example `PGSSLMODE=verify-full`,
`PGSSLROOTCERT=/etc/pgrust/ssl/source-ca.crt`, `PGHOST`, `PGPORT`, `PGUSER`);
the backup/PITR helpers pass these through and never force `sslmode=disable`.

### 3.3 Procedure

Set `PG_BIN` to the official PostgreSQL 18 binary directory (examples:
`/usr/lib/postgresql/18/bin` on Debian/Ubuntu, `/opt/homebrew/opt/postgresql@18/bin`
on macOS Homebrew, or the path inside a container image that retains the PG18
client tools). Adjust paths for your environment.

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export PGHOST=db-primary.example.internal
export PGPORT=5432
export PGUSER=pgrust_backup
export PGPASSFILE=/etc/pgrust-backup/pgpass        # mode 0600, owned by backup user
export BACKUP_DIR=/var/backups/pgrust/logical

# Validate first (connects and checks tools/server/output dir; does not dump or prune)
scripts/ops/backup_logical.sh \
  --pg-bin "$PG_BIN" \
  --db appdb \
  --output-dir "$BACKUP_DIR" \
  --dry-run

# Daily backup, custom-format, compressed, keeping 14 local copies for this database
scripts/ops/backup_logical.sh \
  --pg-bin "$PG_BIN" \
  --db appdb \
  --output-dir "$BACKUP_DIR" \
  --compress gzip:6 \
  --keep 14
```

Equivalent environment-driven form (useful in a scheduler):

```bash
PGDATABASE=appdb BACKUP_DIR=/var/backups/pgrust/logical BACKUP_COMPRESS=zstd:3 \
BACKUP_KEEP=14 scripts/ops/backup_logical.sh --pg-bin "$PG_BIN"
```

Notes on options and retention:

- `--db` (or `PGDATABASE`) and `--output-dir` (or `BACKUP_DIR`) are required.
- `--compress SPEC` is passed to `pg_dump --compress` (for example `gzip:6`,
  `zstd:3`, `lz4:1`, or a level `0`–`9`), subject to support in the `pg_dump`
  build. Omit it for the default.
- `--keep N` (or `BACKUP_KEEP=N`) keeps the `N` newest timestamped backups for
  that database prefix in the output directory and prunes older ones **after a
  successful backup**. Supplying `--keep` enables pruning.
- `--prune` enables pruning explicitly and requires `--keep N` (or
  `BACKUP_KEEP`). There is no prune-only mode.
- Pruning only considers files directly inside the resolved output directory
  whose names match this database's timestamped dump pattern
  (`<safe_db>_YYYYMMDDTHHMMSSZ.dump` or with a `_N` collision suffix), plus
  their `.sha256`/`.meta` sidecars. It refuses candidates outside the resolved
  output directory and does not touch unrelated files or subdirectories.
- Run one invocation per database. For example, a scheduler loop over database
  names should call the script once per database with its own output directory
  or retention policy; do not concatenate multiple databases into one dump.
- `--encrypt none|openssl-aes-256-cbc|kms-envelope|auto` (or
  `BACKUP_ENCRYPT`) selects encryption; the default is `none`, preserving plain
  backups. `auto` resolves to `kms-envelope` when `--kms-wrap-command` (or
  `BACKUP_KMS_WRAP_COMMAND`) is configured (KMS takes precedence), otherwise to
  `openssl-aes-256-cbc` when a passphrase file is configured, and fails if
  neither is. `--passphrase-file FILE` (or
  `BACKUP_ENCRYPT_PASSPHRASE_FILE`) is required for `openssl-aes-256-cbc`; only
  the first line is used. OpenSSL reads the file via `-pass file:<path>`, so
  the passphrase never appears in argv, logs, or metadata. Keep the key file
  mode `0600`, outside backup/output directories, and store it separately from
  the backups (the script warns if group/other permission bits are set).
- `kms-envelope` generates a random 32-byte DEK from `/dev/urandom` (fail
  closed) and delegates wrapping to an operator command:
  `--kms-wrap-command CMD` / `BACKUP_KMS_WRAP_COMMAND CMD`, executed
  intentionally via `/bin/sh -c CMD` (never interpolate secrets into CMD). The
  command receives the raw 32-byte DEK on **stdin**, writes wrapped-key bytes
  (1..16384) to stdout, exits 0, and gets `KMS_KEY_ID=<id>` in its environment
  from `--kms-key-id` / `BACKUP_KMS_KEY_ID` (default `default`, identifier
  `[A-Za-z0-9._:@-]+`). The DEK is never in argv, logs, or `.meta`; OpenSSL
  receives a hex DEK only via a private pipe (`-pass fd:3`) and the wrapped DEK
  is stored base64 in `.meta` (`kms_wrap_scheme=operator-command-v1`). stderr is
  captured and suppressed; bad exit/empty/oversize output fails closed with no
  published artifacts; private temp files are 0600 and cleaned on failure.
  There is no built-in KMS/HSM client — the hook is only as good as the
  operator-supplied command/key policy.
- **Encrypt-then-MAC authentication (W226):** every encrypted logical backup
  adds `mac_alg=hmac-sha256` and `ciphertext_mac=<64 lowercase hex>` to `.meta`.
  The shared helper `scripts/ops/hmac_sha256_file.pl` (Perl core `Digest::SHA`,
  streaming 1 MiB chunks) derives `mac_key = HMAC-SHA256(key=passphrase first
  line, msg="pgrust-encrypt-then-mac-v1")` (or, for `kms-envelope`, uses the
  unwrapped 32-byte DEK as raw key material) and computes
  `HMAC-SHA256(mac_key, "pgrust-etm-v2" || 0x00 || uint64_be(len(context)) ||
  context || ciphertext_bytes)`. `context` is the exact `.meta` contents
  excluding the `mac_alg=` and `ciphertext_mac=` lines, so any tamper of
  `sha256`, `dump_bytes`, encryption/KDF fields, `kms_key_id`/`wrapped_dek`,
  database/other metadata lines, or the ciphertext invalidates the MAC.
  `restore_drill.sh`, `backup_cadence.sh`, `backup_logical.sh
  --offsite-verify-immutable` (using `--passphrase-file` for
  `openssl-aes-256-cbc` or `--kms-unwrap-command` /
  `BACKUP_KMS_UNWRAP_COMMAND` for `kms-envelope`), and
  `rekey_backup_envelope.sh` (recomputes the MAC after rewrapping) verify the
  tag in constant time before decrypting or accepting an artifact. Encrypted
  artifacts without MAC fields are refused fail-closed; no MAC/passphrase value
  is printed or placed in argv/metadata. The helper path is the only path
  argument; the passphrase/key stays in the key file/private temp file.
- **Independent MAC key / KMS/HSM MAC-key hook (W230):** all three encrypting
  paths (logical `.meta`, WAL archive, basebackup) accept an optional separate
  MAC key so the MAC key no longer has to share storage/derivation with the
  encryption passphrase/DEK. CLI options are consistent across
  `backup_logical.sh`, `restore_drill.sh`, `rekey_backup_envelope.sh`,
  `backup_cadence.sh`, `wal_archive_crypt.sh`, `basebackup_crypt.sh`, and
  `pitr_encrypted_cadence.sh`: `--mac-key-file FILE` (raw key bytes, >=32
  bytes and <=1 MiB, regular non-symlink file with owner-only permissions such
  as 0600/0400; empty/short/0644/symlink refused), or
  `--mac-kms-unwrap-command CMD` (+ optional `--mac-kms-envelope-file FILE`;
  operator command executed via `/bin/sh -c`, optional envelope bytes on stdin,
  raw >=32-byte key on stdout, `MAC_KEY_ID` env = `--mac-key-id` or `default`,
  stderr captured/suppressed) which writes the key only to a private 0600 temp
  file removed on exit; optional `--mac-key-id ID` (`[A-Za-z0-9._:@-]+`) is
  recorded as `mac_key_id` and passed to the hook. When `--mac-key-id` is
  omitted the non-secret fingerprint `sha256:<first 16 hex of SHA-256(key)>` is
  recorded. Env equivalents: `BACKUP_MAC_KEY_FILE`,
  `BACKUP_MAC_KMS_UNWRAP_COMMAND`, `BACKUP_MAC_KMS_ENVELOPE_FILE`,
  `BACKUP_MAC_KEY_ID`; `WAL_ARCHIVE_MAC_KEY_FILE`,
  `WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND`, `WAL_ARCHIVE_MAC_KMS_ENVELOPE_FILE`,
  `WAL_ARCHIVE_MAC_KEY_ID`; `BASEBACKUP_MAC_KEY_FILE`,
  `BASEBACKUP_MAC_KMS_UNWRAP_COMMAND`, `BASEBACKUP_MAC_KMS_ENVELOPE_FILE`,
  `BASEBACKUP_MAC_KEY_ID`; `PITR_ENCRYPTED_MAC_KEY_FILE`,
  `PITR_ENCRYPTED_MAC_KMS_UNWRAP_COMMAND`,
  `PITR_ENCRYPTED_MAC_KMS_ENVELOPE_FILE`, `PITR_ENCRYPTED_MAC_KEY_ID`.
  Key material is never placed in argv, logs, `.meta`, manifests, or reports
  (the key path is allowed); there is no built-in external KMS/HSM/cloud
  client, only the operator hook/command contract. With an independent MAC
  key, `verify`/`--verify-only` authenticates ciphertext with the independent
  key and does not decrypt, so a wrong passphrase is not detected by
  verify-only; wrong passphrase fails closed at restore/fetch and at the full
  cadence drill restore step (W241 live-validated, offline regression tests).
  **Construction:** when no separate key is configured the W226 derived-v2
  construction above is unchanged. With an independent key the helper uses a
  domain-separated v3 construction:
  `mac_key = HMAC-SHA256(key=independent_mac_key_bytes,
  msg="pgrust-encrypt-then-mac-key-v2")`,
  `tag = HMAC-SHA256(mac_key, "pgrust-etm-v3" || 0x00 ||
  uint64_be(len(context)) || context || ciphertext_bytes)`.
  Logical `.meta` records `mac_key_source=derived|independent` and
  `mac_key_id=none|<id>` inside the authenticated context (historical W226
  `.meta` without these fields is interpreted as derived/none). Derived
  manifests/immutable manifests stay v2 unchanged; independent WAL/basebackup
  records use explicit v3 formats with appended `mac_key_source`/`mac_key_id`
  columns (WAL manifest v3 14 fields/immutable v3 12 fields; basebackup
  manifest v3 15 fields/immutable v3 12 fields; logical immutable v3 11
  fields) and v3 MAC context includes the two lines. Verification fails closed
  on missing/wrong key, wrong/tampered `mac_key_source` or `mac_key_id` (id
  mismatch or MAC failure), tampered ciphertext/metadata/manifest, and
  supplying an independent key for a derived artifact (or vice versa). A v2
  manifest cannot append an independent v3 record; use a new archive/offsite
  directory. `rekey_backup_envelope.sh` preserves/recomputes the independent
  MAC source/id when rewrapping the encryption KMS key and can rotate an
  existing independent MAC key with `--new-mac-key-file`/`--new-mac-key-id`
  (derived->independent source conversion refused); there is no automatic
  rotation. `pitr_encrypted_cadence.sh` passes MAC key options to
  basebackup/WAL verify/restore/fetch and reports `encryption.mac_key_source`,
  `encryption.mac_key_id`, `encryption.authenticated`, `encryption.mac_alg`,
  JSONL `mac_alg`/`mac_key_source`/`mac_key_id`/`authenticated`.
- `--offsite-dir DIR` (or `BACKUP_OFFSITE_DIR`) copies the published dump and
  its `.sha256`/`.meta` sidecars into a second directory after the local
  artifact is complete: each file is staged in `DIR`, fsynced, SHA-256
  verified, then atomically renamed; an existing differing file is never
  overwritten (identical retries are accepted). A `status=verified` record is
  appended to `DIR/offsite-manifest.tsv`. `DIR` must differ from
  `--output-dir`. Offsite copy/verification failure exits nonzero before any
  pruning.
- `--offsite-keep N` (or `BACKUP_OFFSITE_KEEP`) keeps the `N` newest timestamped
  backups for this database prefix in `--offsite-dir` (plain and encrypted
  names plus sidecars) and prunes older ones after successful verified
  replication. It requires `--offsite-dir`. Local and offsite pruning both
  count `.dump` and `.dump.enc` backups and remove the matching sidecars;
  unrelated files are untouched. `--offsite-prune` explicitly enables offsite
  pruning and requires `--offsite-keep N`; pruning skips read-only backup sets
  (for example a mode-0444 dump or sidecar) instead of deleting immutable
  objects.
- `--offsite-immutable` (or `BACKUP_OFFSITE_IMMUTABLE=1`) enables local
  WORM-style offsite mode. It requires `--offsite-dir` and is incompatible with
  `--offsite-prune`/`--offsite-keep` (fails closed; immutable objects are never
  deleted). After the backup, `.sha256`, and `.meta` are published and
  verified, the three offsite files are `chmod 0444`, the directory is fsynced,
  and a record is appended to `DIR/immutable-manifest.tsv` with format
  `pgrust-immutable-offsite-manifest-v2` and fields `verified_at_utc`,
  `backup_file`, `sha256`, `bytes`, `encryption`, `key_id` (`none` for non-KMS),
  `mode` (`0444`), `mac_alg`, and `ciphertext_mac` (`none`/`none` for plain
  artifacts, `hmac-sha256`/<64 hex> for encrypted artifacts); with an
  independent MAC key (W230) the manifest uses
  `pgrust-immutable-offsite-manifest-v3` and appends `mac_key_source` and
  `mac_key_id` fields (11 fields); the manifest and directory are fsynced. Existing manifest lines are validated before append; a
  conflicting hash/record for an existing backup name fails closed, while
  identical idempotent republish does not duplicate a record.
  `--offsite-chattr` additionally attempts `chattr +i` on the three files (only
  when explicitly requested; warns honestly if chattr is unavailable or
  unsupported, leaving files 0444; never applied to the append-only manifest).
- `--offsite-verify-immutable --offsite-dir DIR` runs standalone verification
  without a database connection: validates the manifest header/records,
  existence and non-write mode of each backup and sidecar, SHA-256/bytes/meta
  consistency, immutable-vs-meta MAC field consistency, and that every
  `*.dump`/`*.dump.enc` and sidecar in DIR is accounted for in
  `immutable-manifest.tsv`. For encrypted entries it recomputes the
  HMAC-SHA256 over authenticated metadata + ciphertext, requiring
  `--passphrase-file` (`openssl-aes-256-cbc`) or `--kms-unwrap-command`
  (`kms-envelope`); missing/mismatched MAC exits 1. This is local filesystem
  immutability (0444 plus optional `chattr +i`), not cloud object-lock/WORM
  storage.

Encrypted backup with verified offsite copy and retention:

```bash
umask 077
scripts/ops/backup_logical.sh \
  --pg-bin "$PG_BIN" \
  --db appdb \
  --output-dir "$BACKUP_DIR" \
  --encrypt openssl-aes-256-cbc \
  --passphrase-file /etc/pgrust-backup/backup-passphrase \
  --offsite-dir /var/backups/pgrust/offsite-staging \
  --compress gzip:6 \
  --keep 14 --offsite-keep 14
```

Equivalent environment-driven form (or set `BACKUP_ENCRYPT=auto` with
`BACKUP_ENCRYPT_PASSPHRASE_FILE` and `BACKUP_OFFSITE_DIR`):

```bash
PGDATABASE=appdb BACKUP_DIR=/var/backups/pgrust/logical \
BACKUP_ENCRYPT=openssl-aes-256-cbc \
BACKUP_ENCRYPT_PASSPHRASE_FILE=/etc/pgrust-backup/backup-passphrase \
BACKUP_OFFSITE_DIR=/var/backups/pgrust/offsite-staging \
BACKUP_KEEP=14 BACKUP_OFFSITE_KEEP=14 \
scripts/ops/backup_logical.sh --pg-bin "$PG_BIN"
```

Immutable offsite copy with KMS-envelope encryption, standalone verification,
restore, and DEK rotation (W203):

```bash
# Backup with operator KMS wrap command; immutable 0444 offsite copy + manifest.
umask 077
scripts/ops/backup_logical.sh \
  --pg-bin "$PG_BIN" --db appdb \
  --output-dir /var/backups/pgrust/logical \
  --offsite-dir /var/backups/pgrust/offsite-immutable \
  --encrypt kms-envelope \
  --kms-wrap-command '/usr/local/libexec/pgrust-kms-wrap --key-env KMS_KEY_ID' \
  --kms-key-id prod-key-1 \
  --offsite-immutable --compress gzip:6

# Verify immutable offsite directory (no DB connection; KMS entries need unwrap
# to recompute MAC; use --passphrase-file for openssl-aes-256-cbc backups)
scripts/ops/backup_logical.sh --offsite-verify-immutable \
  --offsite-dir /var/backups/pgrust/offsite-immutable \
  --kms-unwrap-command /usr/local/libexec/pgrust-kms-unwrap

# Restore from the readonly offsite copy; unwrap command receives wrapped DEK
# on stdin, writes raw 32-byte DEK to stdout, gets KMS_KEY_ID from metadata.
scripts/ops/restore_drill.sh \
  --dump /var/backups/pgrust/offsite-immutable/appdb_20261223T120000Z.dump.enc \
  --kms-unwrap-command /usr/local/libexec/pgrust-kms-unwrap \
  --kms-key-id prod-key-1 --require-checksum \
  --table public.my_table --expect-rows public.my_table=42

# Rewrap DEK of a local backup .meta (ciphertext/.sha256 unchanged) before
# immutable publication; refuses targets recorded in immutable-manifest.tsv.
scripts/ops/rekey_backup_envelope.sh \
  --backup /var/backups/pgrust/logical/appdb_20261223T120000Z.dump.enc \
  --old-unwrap-command /usr/local/libexec/pgrust-kms-unwrap \
  --new-wrap-command /usr/local/libexec/pgrust-kms-wrap \
  --new-key-id prod-key-2
```

KMS unwrap contract: wrapped key bytes on stdin, exactly 32 DEK bytes on
stdout, exit 0, `KMS_KEY_ID` from `.meta` (`--kms-key-id` on restore, if given,
must match metadata); wrong/short command output, wrong key id, missing
command, tampered wrapped DEK/ciphertext, or checksum mismatch fail closed.
`--dry-run` prints the planned encryption/offsite/prune/immutable actions
without creating directories, dumping, or pruning. `--offsite-dir` is a
verified second directory (typically a separate volume/host staging point),
**not** an upload client: external replication to versioned/object-lock
storage, external HSM/KMS key policy, and WAL archive encryption/offsite remain
operator responsibilities (see §3.4).

Verify the published files before copying them offsite:

```bash
# From the backup directory; the .sha256 file names the dump basename
(cd "$BACKUP_DIR" && sha256sum -c appdb_20261222T020000Z.dump.sha256)
# macOS without coreutils:
# (cd "$BACKUP_DIR" && shasum -a 256 -c appdb_20261222T020000Z.dump.sha256)

cat "$BACKUP_DIR"/appdb_20261222T020000Z.dump.meta
```

Dump cluster globals (roles and role configuration) separately with the
official PostgreSQL 18 `pg_dumpall`; it is not part of `backup_logical.sh`:

```bash
umask 077
"$PG_BIN/pg_dumpall" -w -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" \
  --globals-only \
  -f "$BACKUP_DIR/globals_$(date -u +%Y%m%dT%H%M%SZ).sql"
```

Globals can contain role password hashes and role settings. Protect and encrypt
them like dumps, and include them in the same offsite retention policy.

### 3.4 Offsite, encryption, and retention policy

`backup_logical.sh` can encrypt dumps locally while streaming `pg_dump` through
OpenSSL AES-256-CBC with salted PBKDF2-HMAC-SHA256 (200000 iterations), using
either a passphrase file or a randomly generated 32-byte DEK wrapped by an
operator KMS command (`kms-envelope`), plus W226 encrypt-then-MAC HMAC-SHA256
(`mac_alg`/`ciphertext_mac` in `.meta` over ciphertext + authenticated
metadata; no AEAD/GCM; by default the MAC key is derived from the same
passphrase/DEK, and W230 adds an optional independent MAC key file or operator
KMS/HSM MAC-key unwrap hook with v3 manifests/key source/id fields), so no
plaintext dump is written to the backup/offsite output directories. It can also copy the dump plus
`.sha256`/`.meta` to `--offsite-dir` with fsync, hash verification, atomic
rename, no-overwrite protection, a replication manifest
(`offsite-manifest.tsv`, `status=verified`), matching `--offsite-keep`
retention, and local immutable/WORM-style mode (`--offsite-immutable`: chmod
0444 files, append-only `immutable-manifest.tsv`, standalone
`--offsite-verify-immutable`, optional `chattr +i`). `rekey_backup_envelope.sh`
can atomically rewrap the DEK in a local kms-envelope backup `.meta` without
rewriting ciphertext and refuses immutable-manifest targets. The scripts still
do **not** upload to remote object storage or provide cloud object-lock/WORM
retention, an external KMS/HSM client (the wrap/unwrap command is an operator
hook for data-encryption keys; the optional W230 MAC-key hook is still an
operator command, not a built-in KMS/HSM client), AEAD/GCM encryption (W226
adds encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated metadata for
encrypted logical/WAL/basebackup artifacts, default keyed from the same
passphrase/DEK; W230 optionally separates the MAC key via key file/operator
hook but it is not AEAD and has no automatic rotation), or WAL archive
encryption/offsite beyond the W210/W214 helpers; operators must add those
layers. A
recommended baseline policy (adjust to business/regulatory requirements and
record the approved values):

- **3-2-1 copies:** keep at least three copies (production data plus at least
  two backups), on two media/locations, with at least one offsite and
  preferably versioned/immutable (object lock or append-only storage). Use
  `--offsite-dir` to produce a verified offsite staging copy, then sync it with
  a versioned/immutable remote store and verify remote checksums before relying
  on it.
- **Local retention:** keep enough recent local backups for fast restores;
  example: 14 daily logical backups per database (`--keep 14`). Local backups
  are a cache, not the disaster-recovery copy.
- **Offsite retention:** example grandfather-father-son policy: daily copies for
  14 days, weekly copies for 8 weeks, monthly copies for 12 months. Retain at
  least one verified restore point for every required recovery window.
  `--offsite-keep N` mirrors the local count-based window in `--offsite-dir`.
- **PITR retention:** retain every WAL segment needed by the oldest base backup
  you keep, plus the agreed PITR window. Never prune WAL that covers a retained
  base backup; keep an offsite copy of the WAL archive. `pitr_drill.sh` reads a
  local `--wal-archive` read-only and does not encrypt or replicate WAL.
- **Encryption and key handling:** use `--encrypt kms-envelope` with an
  operator wrap/unwrap command and `--kms-key-id` for envelope separation, or
  `--encrypt openssl-aes-256-cbc` with
  `--passphrase-file`/`BACKUP_ENCRYPT_PASSPHRASE_FILE` (or an external tool such
  as `age`/`gpg` with authenticated encryption). Keep passphrases/keys in a
  secret manager/KMS or an offline-protected file with mode `0600`/`0400`,
  separate from backup storage. Never put passphrases or DEKs in argv, shell
  history, environment visible to other users, logs, or `.meta`; the
  built-in KMS hook passes the DEK on stdin/private pipe only and stores only
  the wrapped DEK in `.meta`. Prefer systemd credentials or a
  root/backup-user-only key file. For kms-envelope rotation, rekey the local
  `.meta` with `rekey_backup_envelope.sh` before immutable publication, or
  rotate the KMS key material behind a stable key id for already-published
  immutable copies (the script refuses to rewrite backups recorded in
  `immutable-manifest.tsv`); verify old and new keys during restore drills.
  Neither built-in mode is AEAD: a wrong key or tampered ciphertext is caught
  by unwrap/decrypt/archive validation and the ciphertext SHA-256 sidecar, so
  retain and verify `.sha256` and use `restore_drill.sh --require-checksum`.
  Test decryption during restore drills.

Manual `age` example (alternative to built-in OpenSSL mode; replace
recipients/paths and never print the identity):

```bash
umask 077
DUMP=/var/backups/pgrust/logical/appdb_20261222T020000Z.dump
AGE_RECIPIENT=age1examplepublickeyreplace
STAGE=/var/backups/pgrust/offsite-staging

age -r "$AGE_RECIPIENT" -o "$STAGE/$(basename "$DUMP").age" "$DUMP"
sha256sum "$STAGE/$(basename "$DUMP").age" > "$STAGE/$(basename "$DUMP").age.sha256"
cp "$DUMP.sha256" "$DUMP.meta" "$STAGE/"
# Upload the .age, .age.sha256, .sha256, and .meta files with your object-store
# client (versioning/object lock enabled), then verify remote checksums.
```

Decrypt into a scratch directory and verify the original dump checksum before
restoring:

```bash
age -d -i "$AGE_IDENTITY" -o "$SCRATCH/appdb.dump" "$STAGE/appdb_20261222T020000Z.dump.age"
# The .sha256 file contains the basename; verify in the directory containing the dump
(cd "$SCRATCH" && sha256sum -c appdb_20261222T020000Z.dump.sha256)
```

For `gpg`, use `gpg --batch --encrypt --recipient ... --output ...` and decrypt
with `gpg --batch --decrypt --output ...`; use key files/agents rather than
putting passphrases on the command line. If using a tool other than
`age`/`gpg`/built-in OpenSSL, preserve authenticated encryption, key
separation, and checksum verification of both the encrypted object and the
decrypted dump.

Because `backup_logical.sh` prunes at the end of the same successful backup run
(after offsite copy/verification when `--offsite-dir` is used), ensure remote
replication runs frequently enough that the local/offsite staging `--keep`
window exceeds the worst-case replication/upload delay, or keep a larger window
and let a separate archival process apply the longer retention. Never let local
or offsite-staging pruning delete the only copy of a backup; confirm external
offsite checksum verification and retention before relying on pruning.

**Encrypted basebackup/WAL local retention (W236).** For the local mutable
encrypted basebackup (`basebackup_crypt.sh`) and WAL archive
(`wal_archive_crypt.sh`) stores, use `scripts/ops/prune_backup_stores.sh`
instead of ad-hoc `rm`: it validates every manifest and ciphertext SHA-256/
byte size first, protects the newest `--keep-last N` basebackups plus
`--protect-label`/`--protect-labels` entries and `--max-age-seconds` guards,
and derives the safe WAL boundary from the oldest retained basebackup
(`received_at_utc >= oldest_retained_recorded_at - --wal-safety-margin-seconds`,
default 1 hour safety margin). ALWAYS dry-run first, keep the safety margin at
least as large as your longest basebackup + WAL-archive latency, and remember
that this tool only touches local mutable stores: immutable offsite copies
(`immutable-manifest.tsv`, 0444/chattr objects, cloud object-lock/WORM,
remote transports) are refused/untouched and remain operator/cloud-lifecycle
managed. It does not verify HMAC MACs (run `basebackup_crypt.sh verify` /
`wal_archive_crypt.sh verify` with the passphrase/MAC key separately) and does
not schedule itself directly; the optional hardened `deploy/backup/pgrust-backup-prune.service` + `.timer` (W238, §5.1.4) schedule it with fixed `--apply --confirm-retention` using only non-secret `PRUNE_*` env knobs. Always dry-run manually and keep the safety margin at least as large as your longest basebackup + WAL-archive latency.

**Offsite/WORM provider contract and manager (W243).** Local immutable
offsite directories (`--offsite-immutable`: mode `0444`/append-only/chattr) are
**not** WORM and do **not** provide cloud object-lock retention. The W243
manager `scripts/ops/offsite_worm.sh` ships a validated local immutable-style
offsite directory to an external provider executable implementing
`docs/production/offsite-worm-provider-contract.md`, and verifies remote
objects/proofs read-only. The backup scripts themselves still have no remote
transport and never read cloud credentials; the manager passes only a
mode-`0600` operator-owned provider config path (provider-specific non-secret
settings plus credential references; standard provider credential chains/
environment are inherited and never logged/copied).

- **Local reference provider** (`scripts/ops/offsite_worm_local_provider.sh`)
  stores write-once `0444` objects under a local root and always reports
  `object_lock_mode:"none"`, `retain_until_utc:null`, `worm_proven:false`.
  Use it for local reference/staging tests only; it is never WORM.
- **WORM-capable provider** must return `object_lock_mode:"COMPLIANCE"` (or
  `"GOVERNANCE"`), a future `retain_until_utc` covering at least the requested
  retention, a stable `version_id`, and `worm_proven:true`. `--require-worm`
  fails closed on `worm_proven:false`, `mode:none`, missing/expired/short
  retention, missing version ID, malformed JSON, or provider failure. A local
  fake/stub WORM fixture exists only for offline/live testing
  (`scripts/ops/test_offsite_worm_fixture_provider.sh`); it is not cloud WORM.
  A real AWS S3 Object Lock adapter (W244/owner credentials) and real cloud
  live validation are not part of W243; no cloud WORM certification is
  claimed. Without `--require-worm`, a non-WORM result is accepted only if no
  object-lock mode was requested, and is recorded with a warning and
  `worm_proven:false`. Never label local `0444` directories as cloud WORM.
- **Ship (dry-run default):**

```bash
scripts/ops/offsite_worm.sh ship \
  --source-dir /var/backups/pgrust/offsite-immutable \
  --provider-command /opt/pgrust/backup/provider \
  --provider-config /etc/pgrust/offsite-provider.conf \
  --key-prefix siteA/2026-12-29 \
  --journal /var/backups/pgrust/offsite-ship.jsonl \
  --retention-days 30 --require-worm \
  --report-json /var/backups/pgrust/offsite-ship-report.json
# Review the dry-run plan; then add --apply (and optionally --confirm-ship).
```

  Dry-run validates the source immutable manifest/objects, provider config
  file security, provider executable, journal/report paths, and prints the
  sorted key plan without invoking the provider or writing the journal. The
  journal (`pgrust-offsite-worm-journal-v1`) is append-only JSONL mode `0600`
  preserving preexisting lines; partial provider failure records the failure
  and run `FAIL`, leaves the report `FAIL`, and exits nonzero. Providers must
  implement write-once/no-overwrite/idempotent `put`; a conflicting remote
  object fails closed without overwriting. Keys are
  `--key-prefix` + `/` + relative source path (source directories must contain
  valid W210/W214/W230 `immutable-manifest.tsv` v2/v3 plus encrypted objects/
  manifests, no symlinks/unsafe paths/extra files).
- **Verify (read-only):**

```bash
scripts/ops/offsite_worm.sh verify \
  --source-dir /var/backups/pgrust/offsite-immutable \
  --provider-command /opt/pgrust/backup/provider \
  --provider-config /etc/pgrust/offsite-provider.conf \
  --key-prefix siteA/2026-12-29 --retention-days 30 --require-worm \
  --report-json /var/backups/pgrust/offsite-verify-report.json
```

  Verify calls provider `stat` + `get` per source object into a private temp
  directory, validates proof fields and stat/get agreement, verifies fetched
  sha256/bytes (and private file mode), removes temp files, and fails closed on
  missing/tampered/changed objects or weak proof. `status --journal FILE`
  validates and summarizes a journal. Optional `--journal FILE` on verify
  appends verification records.
- **Retention/rotation boundaries:** the manager never deletes, expires,
  rotates, or overwrites remote objects. Provider object-lock retention is
  enforced by the provider; revocation/legal-hold/lifecycle/rotation and
  credential management are operator/provider responsibilities with provider
  audit logs. Re-encryption/key rotation requires new artifacts/keys under new
  keys/prefixes; existing immutable objects/manifests are not rewritten.
  Local/offsite mutable pruning (W236/W238) and the W203/W210/W214 immutable
  offsite directories are unchanged and still never pruned by the local prune
  tool.

**KMS/HSM keyring rotation lifecycle (W242).** Use
`scripts/ops/backup_keyring.sh` with a non-secret owner-only `0600`
`pgrust-backup-keyring-v1` keyring to manage manual dual-key epochs across
logical, WAL archive and basebackup stores (full contract, schema, operator
hook contract and company/retention checklist:
`docs/production/kms-hsm-key-rotation.md`). Typical rotation:
`check --keyring FILE`; `status --keyring FILE --logical-dir ... --basebackup-dir ... --wal-archive-dir ... --offsite-dir ... [--offsite-immutable] --report-json ...`;
create new artifacts under new active keys (use a new WAL archive directory per
MAC-key epoch); optionally
`rekey-logical --keyring FILE --logical-dir DIR --from-key-id OLD --to-key-id NEW [--mac-from-id OLD --mac-to-id NEW]` dry-run then `--apply --confirm-rotation`
to rewrap local logical `kms-envelope` `.meta` files only (immutable/offsite
`immutable-manifest.tsv` targets are refused); verify all old+new stores with
`verify-all` (mixed epochs, fail-closed on missing/wrong/retired/ambiguous/
tampered/v2-v3 mismatch); after retention/restore checks run
`retire --keyring FILE --key-id OLD <stores>` dry-run then
`--apply --confirm-retire` only when no artifact references/needs the key (it
atomically marks keyring status `retired`; it never deletes key material files
or commands). Immutable/WORM offsite copies cannot be rekeyed in place: retain
old keys until retention expires or publish a new epoch directory. This is
manual operator tooling: no automatic rotation timer/scheduler, no
`retire_after_utc` enforcement, no built-in external KMS/HSM/cloud client, no
AEAD/GCM, and no cloud WORM/transport validation. Keep old and new key files
outside backup stores and retain old keys until every old artifact and offsite
copy is retired and verified restorable; losing all active/retiring key
material makes encrypted backups unrecoverable.

### 3.5 Failure handling

- A nonzero exit means no new dump was published; temporary partial files are
  removed by the cleanup trap. Fix the connection, tool, permission, or disk
  error and rerun.
- If encryption or `pg_dump` streaming fails, the partial ciphertext is removed
  and no `.dump.enc`/sidecars are published. No unencrypted dump is left in the
  output directory.
- If offsite copy/verification fails (target missing/not a directory/unwritable,
  checksum mismatch, refused overwrite of a differing existing file), the
  command exits nonzero and records no verified manifest row; local pruning
  and offsite pruning are skipped so existing good backups are not removed.
- Pruning runs only after a successful backup (and verified offsite copy when
  configured), so a failed backup does not remove older good backups.
- Alert on backup failure, missing backup for the expected interval, checksum
  mismatch, and low disk space. Investigate before the next retention window.

## 4. Weekly restore drill

### 4.1 Purpose and schedule

Run `restore_drill.sh` at least weekly against a recent production backup, and
after any change to backup configuration, PostgreSQL/pgrust version, or restore
tooling. The drill must verify data, not just `pg_restore`'s exit code, and must
record measured RTO. Prefer restoring a copy pulled from offsite storage on a
regular cadence to prove the offsite copy and decryption path work.

### 4.2 Prepare expectations

Before the drill, choose a small/bounded set of tables and assertions from the
source or an approved reference snapshot:

- expected row counts (`--expect-rows TABLE=N`);
- deterministic table checksums (`--expect-checksum TABLE=MD5`), computed with
  the same query the script uses:
  ```sql
  SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), ''))
  FROM public.my_table AS t;
  ```
  This sorts `md5(t::text)` over the entire table. It is intended for small or
  bounded verification tables; for large tables use a bounded `--verify-sql`
  assertion instead.
- SQL assertions (`--verify-sql SQL`) that return a single truthy scalar:
  `t`, `true`, `1`, `ok`, `yes`, or `y` (case-insensitive, surrounding
  whitespace ignored). A nonzero `psql` exit or any other value fails the drill.
  Example: `--verify-sql "SELECT count(*) = 42 FROM public.my_table"`.
- extension checks (`--verify-extension NAME[=VERSION]`, repeatable) assert the
  recovered target's `pg_extension` catalog has the extension installed,
  optionally at the exact version (for example
  `--verify-extension pgcrypto=1.4`). `--dry-run` lists each planned check and
  `PITR_DRILL_OK` reports `extensions=N`; pair with a table or SQL assertion as
  above.

`--expect-rows` and `--expect-checksum` must reference a table listed with
`--table`. Every `--table` is checked for existence and row count; add
`--expect-rows` / `--expect-checksum` to assert exact values.

### 4.3 Local drill (default)

Local mode uses official PostgreSQL 18 `initdb`, `postgres`, `pg_restore`, and
`psql` to create a brand-new disposable cluster in a `mktemp` directory. It uses
UTF-8 encoding, data page checksums (`initdb --data-checksums`), trust
authentication only on a private Unix socket directory, `listen_addresses=''`
(no TCP exposure), and a non-default port (default `55432`; port `5432` is
refused). It restores with `pg_restore --exit-on-error --no-owner
--no-privileges --no-tablespaces`, then runs the requested checks. On exit it
stops its server and removes its own run/data directory unless `--keep` is
given.

```bash
export PG_BIN=/usr/lib/postgresql/18/bin

# Validate tools, dump readability, checksum, and target safety without starting a server
scripts/ops/restore_drill.sh \
  --pg-bin "$PG_BIN" \
  --dump /var/backups/pgrust/logical/appdb_20261222T020000Z.dump \
  --require-checksum \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --expect-checksum public.my_table=0123456789abcdef0123456789abcdef \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table" \
  --dry-run

# Actual weekly drill
scripts/ops/restore_drill.sh \
  --pg-bin "$PG_BIN" \
  --dump /var/backups/pgrust/logical/appdb_20261222T020000Z.dump \
  --require-checksum \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --expect-checksum public.my_table=0123456789abcdef0123456789abcdef \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"

# Encrypted weekly drill from the verified offsite copy (ciphertext checksum
# verified, decrypted in a private temp dir, temp removed on exit)
scripts/ops/restore_drill.sh \
  --pg-bin "$PG_BIN" \
  --dump /var/backups/pgrust/offsite-staging/appdb_20261222T020000Z.dump.enc \
  --require-checksum \
  --passphrase-file /etc/pgrust-backup/backup-passphrase \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --expect-checksum public.my_table=0123456789abcdef0123456789abcdef \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"
```

Details and safety behavior:

- `--dump FILE` must be a non-empty readable custom-format archive. The script
  validates it with `pg_restore --list` in local mode.
- Dump integrity: by default the script verifies `<dump>.sha256` if present.
  `--checksum-file FILE` selects an explicit SHA-256 file; `--require-checksum`
  fails if no checksum file is found. The checksum file must start with a
  64-hex-character SHA-256. Use `--require-checksum` in scheduled drills.
- Encrypted dumps (`*.dump.enc`, or `.meta` with
  `encryption=openssl-aes-256-cbc`) require `--passphrase-file FILE` or
  `BACKUP_ENCRYPT_PASSPHRASE_FILE` and a checksum sidecar (the script enforces
  `--require-checksum`). The ciphertext SHA-256 is verified **before**
  decryption; OpenSSL decrypts via `-pass file:<path>` into a private `0700`
  temporary directory (file mode `0600`), which is removed on exit even with
  `--keep`. A wrong passphrase, truncated/corrupt ciphertext, or checksum
  mismatch fails closed before any server starts. For `kms-envelope` dumps
  (`.meta` `encryption=kms-envelope`), pass `--kms-unwrap-command CMD` or
  `BACKUP_KMS_UNWRAP_COMMAND` instead of a passphrase; the command receives
  `wrapped_dek` on stdin, must output exactly 32 raw DEK bytes, and gets
  `KMS_KEY_ID` from metadata (an optional `--kms-key-id` must match metadata or
  fails closed). Wrong/short unwrap output, missing command, tampered wrapped
  DEK/ciphertext, or checksum mismatch fails closed; temp DEK/wrapped/decrypted
  files stay inside the private `0700` decrypt dir and are removed on exit.
  `.meta` is checked for a
  conflicting/unsupported `encryption=`, `cipher=`, `kdf=`, `kdf_iter=`, or
  `kdf_digest=`; the passphrase is never printed or logged. Plain dumps keep
  the existing behavior.
- `--target-db NAME` (default `restore_drill`) is created in the disposable
  cluster. `--timeout SECONDS` bounds startup/readiness (default 60).
- `--data-dir DIR` is local-mode only. It must not exist or must be an empty
  directory. The script refuses `/`, `$HOME`, `PGDATA`, non-directories, and
  non-empty directories. It marks the directory it initialized and removes it
  on cleanup unless `--keep`; if the directory already existed empty and was
  used, it is still owned/removed by cleanup unless `--keep`.
- `--keep` leaves the disposable local data directory and run directory/logs in
  place after shutdown for inspection. Use it when investigating a failed drill,
  because without `--keep` cleanup removes the run directory and logs.
- Verification failures (row count mismatch, checksum mismatch, failed SQL
  assertion, restore error) exit nonzero. The script does not print passwords or
  dump contents.

### 4.4 Docker drill

`--mode docker` starts a disposable container from a **locally present**
`postgres:18` image (or `--docker-image IMAGE`), with `--network none` and no
published ports, trust auth inside the disposable container, and restores via
`docker exec pg_restore` / `psql`. It copies the dump into the container,
verifies it the same way, and removes the container on exit unless `--keep` is
given. The script never pulls images; pre-pull or preload the image yourself
(`docker pull postgres:18`) and verify it contains the official PG18 client
tools if you rely on this mode.

```bash
scripts/ops/restore_drill.sh \
  --mode docker \
  --docker-image postgres:18 \
  --dump /var/backups/pgrust/logical/appdb_20261222T020000Z.dump \
  --require-checksum \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"
```

`--data-dir` is invalid with `--mode docker`; `--pg-bin` is ignored with a
warning because the tools come from the image. With `--keep`, the disposable
container is left in place and the script prints the `docker rm -f <name>`
command to remove it. Without `--keep`, the script removes its own container on
exit.

### 4.5 Recording results and investigating failures

A successful run prints a machine-readable summary line, for example:

```text
restore_drill.sh: RESTORE_DRILL_OK mode=local dump=appdb_20261222T020000Z.dump target_db=restore_drill tables=1 verify_sql=1 restore_seconds=12 total_seconds=31
```

Record the drill result, backup artifact/checksum, verification assertions, and
measured RTO in the drill log template in Section 7. Encrypted restores also log
`decrypted encrypted dump in private temporary directory (ciphertext checksum
OK)` and `encrypted_backup=yes`. For scheduled/automated verification and
recorded RTO/RPO history use `backup_cadence.sh` (Section 4.6), which wraps
`restore_drill.sh` and writes JSON/Markdown/JSONL cadence records. If the drill
fails:

1. Re-run with `--keep` (and a fresh empty `--data-dir` or default temp dir) to
   preserve logs and the disposable data directory.
2. Check whether the failure is checksum/integrity, `pg_restore` (for example
   unsupported pgrust-specific objects in a stock PG18 target), or verification
   expectation mismatch. Do not weaken assertions to make a drill pass; fix the
   backup or restore procedure.
3. Treat a failed scheduled restore drill as a backup incident: alert, preserve
   the failing artifact, try the next newest verified backup, and record the
   incident and recovery-point gap.

### 4.6 Scheduled cadence verification and recorded RTO/RPO history

`scripts/ops/backup_cadence.sh` turns the manual backup/restore drill into a
schedulable, fail-closed cadence check. It is intentionally read-only with
respect to backup artifacts and disposable for restore targets. Typical runs:

- **Daily backup + verification** (`--verify-only`): after
  `backup_logical.sh` finishes, verify the newest local and offsite set
  (sidecars, metadata, SHA-256, offsite equality, manifest, encryption policy,
  RPO age, retention counts) and append a PASS/FAIL record. This is what
  `deploy/backup/pgrust-backup.service` runs after the dump.
- **Weekly recorded restore drill** (default full mode): restore the newest set
  from the verified offsite copy when `--offsite-dir` is configured (otherwise
  the local copy) into a disposable official PostgreSQL 18 target using
  `restore_drill.sh`, verify rows/checksums/SQL, measure restore wall time/RTO,
  and append the result. This is what
  `deploy/backup/pgrust-restore-verify.service` runs.

Core options (run `scripts/ops/backup_cadence.sh --help` for the full list):

| Option | Meaning |
|---|---|
| `--backup-dir DIR` / `--offsite-dir DIR` | Local and/or offsite directory (`BACKUP_DIR` / `BACKUP_OFFSITE_DIR` env). At least one is required; when both are given the offsite copy must match the newest local set and is preferred for restore. |
| `--passphrase-file FILE` | Decryption key file pointer (`BACKUP_ENCRYPT_PASSPHRASE_FILE` env); first line read by OpenSSL/`restore_drill.sh` via `-pass file:<path>`. The file must be mode `0600`/`0400`; the value is never placed in argv, logs, reports, or history. |
| `--kms-unwrap-command CMD`, `--kms-key-id ID` | For `kms-envelope` backups (`BACKUP_KMS_UNWRAP_COMMAND` / `BACKUP_KMS_KEY_ID`); passed to `restore_drill.sh` with the metadata key id; unwrap output must be exactly 32 DEK bytes and optional key id must match `.meta`. |
| `--require-encryption` | Fail if the newest set is plaintext or any plaintext `*.dump` artifact exists in the configured backup directories (`BACKUP_CADENCE_REQUIRE_ENCRYPTION=1`). |
| `--max-age-seconds N` / `--max-rpo-seconds N` | Fail if newest backup age exceeds `N` seconds (default `86400`). `age.rpo_seconds` is recorded in reports/history. |
| `--min-keep N` / `--max-keep N` | Retention verification: require at least `N` complete sets (dump + `.sha256` + `.meta`; default `1`, `0` disables) and optionally fail if a directory has more than `N` timestamped sets. |
| `--pg-bin DIR`, `--mode local|docker`, `--docker-image IMAGE`, `--timeout`, `--port`, `--target-db` | Passed to `restore_drill.sh` (see §4.3–§4.4). `--mode docker` never pulls images. |
| `--table`, `--expect-rows`, `--expect-checksum`, `--verify-sql` | Repeatable restore assertions passed to `restore_drill.sh`. `--expect-rows`/`--expect-checksum` imply `--table`. If none are supplied, `restore.verification_mode=generic` records restore exit status plus a PostgreSQL 18 catalog/SQL reachability check; production schedules should supply explicit table/checksum/SQL assertions. |
| `--verify-only` / `--no-restore` | Verify artifacts/RPO/retention only; report `restore.performed=false` and `restore.skipped_reason=verify-only`. Encrypted ciphertext metadata/checksum is verified without decrypting (no key required). |
| `--dry-run` / `--check` | Validate options, artifacts, RPO/retention, and (in full mode) run `restore_drill.sh --dry-run` (checksum/decrypt/tool validation), then exit without starting a server, creating a work dir, or writing reports/history. |
| `--report-json FILE`, `--report-markdown FILE` (`--output` alias), `--history-file FILE` | Atomic mode-`0600` JSON/Markdown reports and append-only JSONL cadence history (existing lines are never rewritten; a single record is appended and fsynced). |
| `--work-dir DIR`, `--keep-work` | Private work dir for restore logs/isolated `TMPDIR`; explicit `--work-dir` must be empty/new and is kept, auto-created temp dirs are removed unless `--keep-work`. Restore decrypt/temp leftovers fail the run. |
| `--max-rto-seconds N` | Optional fail-closed restore wall-time/RTO budget (RTO is always recorded). |
| `--now-epoch E` | Verification/replay/test override for current Unix time (`BACKUP_CADENCE_NOW_EPOCH` env); defaults to wall clock. |

What fails closed (exit `1`): missing local/offsite directory or backup set,
missing `.sha256`/`.meta`, malformed checksum sidecar (must be one line
`<64 hex>  <basename>`), SHA-256 mismatch between dump/sidecar/meta, metadata
format/backup_file/dump_bytes/encryption/KDF mismatch, symlinked/non-regular
artifacts, group/other-accessible dump/sidecar/meta (mode `0444` is accepted for
immutable offsite artifacts; mode `0600`/`0400` otherwise) or group/world-writable
manifest, unexpected file ownership, missing offsite copy, local/offsite newest
or byte/sidecar mismatch, `offsite-manifest.tsv` row not `status=verified` or
SHA-256/encryption mismatch, plaintext when encryption is required, missing
passphrase for a full encrypted restore, stale backup beyond `--max-age-seconds`
or future timestamp, retention min/max violation, missing
`--kms-unwrap-command` for full kms-envelope restore, restore failure/wrong
key, row/checksum/SQL assertion mismatch, RTO budget violation, temp/decrypt
leftovers, or passphrase value detected in metadata/logs/reports/history.
Older incomplete sets, orphan sidecars, stray partial staging files, and an
absent offsite manifest are reported as warnings (the newest set must still be
complete/valid).

Reports are deterministic JSON (`schema:
pgrust-backup-cadence-report-v1`) with sections: `backup` (base, path,
sha256, bytes, encryption, created_at/database, restore_source), `age`
(`backup_age_seconds`, `rpo_seconds`, `max_age_seconds`, `max_rpo_seconds`,
`stale`, `rpo_ok`), `local`/`offsite` (configured/dir/exists/newest/set counts/
complete/incomplete/orphans/partials/verified; offsite adds `matches_local`,
`manifest_present`, `manifest_status`, `manifest_ok`), `integrity`
(checksum/format/metadata/permissions/ownership/plaintext/require_encryption/
manifest/offsite_match/evidenced), `retention` (`ok`, `min_keep`, `max_keep`,
local/offsite set counts), `restore` (`requested`, `performed`,
`skipped_reason`, `source`, `verified`, `restore_seconds`, `rto_seconds`,
`rto_ok`, `max_rto_seconds`, `verification_mode`, `tables`, `expect_rows`,
`expect_checksums`, `verify_sql_count`, `restore_drill_restore_seconds`,
`restore_drill_total_seconds`, `temp_clean`, `error`), `checks`, `warnings`,
`errors`, and `reports`. `restore_seconds`/`rto_seconds` are the measured
wall-clock duration of the whole `restore_drill.sh` invocation (decrypt +
disposable target init + `pg_restore` + verification); the internal
`restore_drill_restore_seconds` and `restore_drill_total_seconds` fields are
also preserved. The Markdown summary mirrors status, RPO, RTO, retention, and
each check/error. History lines use `pgrust-backup-cadence-history-v1` with the
same status/backup/RPO/RTO/retention summary and are appended even for FAIL
runs so cadence gaps are auditable. Reports/history should be shipped to
central logging/alerting; a non-zero exit and stale/failed cadence record should
alert.

Example commands:

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export BACKUP_DIR=/var/backups/pgrust/logical
export BACKUP_OFFSITE_DIR=/var/backups/pgrust/offsite
export BACKUP_ENCRYPT_PASSPHRASE_FILE=/etc/pgrust-backup/backup-passphrase

# Validate plan/artifacts/key without restoring or writing reports
scripts/ops/backup_cadence.sh --backup-dir "$BACKUP_DIR" --offsite-dir "$BACKUP_OFFSITE_DIR" \
  --require-encryption --passphrase-file "$BACKUP_ENCRYPT_PASSPHRASE_FILE" \
  --pg-bin "$PG_BIN" --verify-sql "SELECT count(*) = 42 FROM public.items" --dry-run

# Daily post-backup cadence check (no restore)
scripts/ops/backup_cadence.sh --backup-dir "$BACKUP_DIR" --offsite-dir "$BACKUP_OFFSITE_DIR" \
  --require-encryption --verify-only --max-age-seconds 90000 --min-keep 14 \
  --report-json /var/lib/pgrust-backup/cadence-latest.json \
  --report-markdown /var/lib/pgrust-backup/cadence-latest.md \
  --history-file /var/lib/pgrust-backup/cadence-history.jsonl

# Weekly recorded restore drill from the offsite copy (explicit verification)
scripts/ops/backup_cadence.sh --backup-dir "$BACKUP_DIR" --offsite-dir "$BACKUP_OFFSITE_DIR" \
  --require-encryption --passphrase-file "$BACKUP_ENCRYPT_PASSPHRASE_FILE" \
  --pg-bin "$PG_BIN" --max-age-seconds 90000 --min-keep 14 \
  --table public.items --expect-rows public.items=42 \
  --expect-checksum public.items=0123456789abcdef0123456789abcdef \
  --verify-sql "SELECT count(*) = 42 FROM public.items" \
  --report-json /var/lib/pgrust-backup/restore-latest.json \
  --report-markdown /var/lib/pgrust-backup/restore-latest.md \
  --history-file /var/lib/pgrust-backup/cadence-history.jsonl
```

**Retention verification procedure.** Run `backup_logical.sh --keep N
--offsite-keep N` as usual, then run `backup_cadence.sh --verify-only
--min-keep N` (and optionally `--max-keep N`) after a retention/prune run. It
counts complete sets in both directories, verifies the newest surviving set's
checksum/meta/offsite copy, and flags incomplete sets/orphan sidecars/partial
staging files. The live W182 drill ran three encrypted backups with
`--keep 2 --offsite-keep 2` and confirmed both directories went from 2 to 2
sets (oldest pruned, newest + sidecars intact, manifest retained) before the
cadence PASS.

**Scheduled operation (systemd).** Example hardened units live under
`deploy/backup/`: `pgrust-backup.service` + `pgrust-backup.timer` (daily
`OnCalendar=*-*-* 02:15:00`, `Persistent=true`, runs `backup_logical.sh` then
`backup_cadence.sh --verify-only`), and `pgrust-restore-verify.service` +
`pgrust-restore-verify.timer` (weekly `OnCalendar=Sun *-*-* 04:30:00`,
`Persistent=true`, runs the full recorded offsite restore drill). Both use
`User=postgres`, `ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true`,
`NoNewPrivileges=true`, an empty capability set, `UMask=0077`, and non-secret
`EnvironmentFile=-/etc/pgrust/backup.env` (see
`deploy/backup/pgrust-backup.env.example`) plus separate `0400`/`0600` key and
pgpass files pointed to by path only — never secret values in units. Update
`ReadWritePaths`/`RequiresMountsFor` if relocating backup directories, and set
explicit assertions through `CADENCE_RESTORE_ARGS` in `/etc/pgrust/backup.env`.
Install/enable them with `systemctl daemon-reload && systemctl enable --now
pgrust-backup.timer pgrust-restore-verify.timer` after creating the key/pgpass
files and directories as documented in the env example. W182 statically
validated the units with `systemd-analyze verify` in a disposable Debian
bookworm container (no warnings); the units were not installed/enabled on a
host and timer firing was not waited on.

**Cron example (if systemd timers are not used).** Use a root-owned wrapper
or `crontab -u postgres` with `umask 077`, no `set -x`, and key/credential
pointers via environment file (never passphrase/DB password in the crontab or
argv). Example crontab entries for the `postgres` user:

```cron
SHELL=/bin/bash
PATH=/usr/lib/postgresql/18/bin:/usr/local/bin:/usr/bin:/bin
BACKUP_DIR=/var/backups/pgrust/logical
BACKUP_OFFSITE_DIR=/var/backups/pgrust/offsite
BACKUP_ENCRYPT=openssl-aes-256-cbc
BACKUP_ENCRYPT_PASSPHRASE_FILE=/etc/pgrust-backup/backup-passphrase
PGPASSFILE=/etc/pgrust-backup/pgpass
PGDATABASE=appdb
# Daily 02:15 backup + verify-only cadence record
15 2 * * * umask 077; /opt/pgrust/scripts/ops/backup_logical.sh >>/var/lib/pgrust-backup/backup.log 2>&1 && /opt/pgrust/scripts/ops/backup_cadence.sh --verify-only --require-encryption --report-json /var/lib/pgrust-backup/cadence-latest.json --report-markdown /var/lib/pgrust-backup/cadence-latest.md --history-file /var/lib/pgrust-backup/cadence-history.jsonl >>/var/lib/pgrust-backup/cadence.log 2>&1
# Weekly Sunday 04:30 full restore drill from offsite copy
30 4 * * 0 umask 077; /opt/pgrust/scripts/ops/backup_cadence.sh --require-encryption --pg-bin /usr/lib/postgresql/18/bin --table public.items --expect-rows public.items=42 --verify-sql "SELECT count(*) = 42 FROM public.items" --report-json /var/lib/pgrust-backup/restore-latest.json --report-markdown /var/lib/pgrust-backup/restore-latest.md --history-file /var/lib/pgrust-backup/cadence-history.jsonl >>/var/lib/pgrust-backup/restore.log 2>&1
```

Notes/limitations: `backup_cadence.sh` verifies logical backup sets and
offsite staging directories only (including mode-0444 files from
`backup_logical.sh --offsite-immutable` and `kms-envelope` metadata); it does
not provide external immutable/object-lock transport, an external KMS/HSM
client or key policy, or WAL archive/PITR cadence recording
(see §5.5 for PITR/WAL-archive cadence and §9). It measures RTO/RPO for the logical dump snapshot (not full-service PITR)
and its `--now-epoch` override is for replay/tests; production runs use wall
clock. History append uses O_APPEND plus fsync on a single local file — schedule
one writer per history file or ship records to central storage rather than
relying on cross-host locking. Hosted/systemd timer execution is not installed
or claimed by this repository; see `docs/production/verification-gaps.md` for
the exact local validation scope.

## 5. PITR procedure and drills

### 5.1 Continuous archiving prerequisites (native PostgreSQL 18)

PITR requires a base backup plus all WAL from that backup through the recovery
target. Configure the native PostgreSQL 18 source of truth with:

- `wal_level = replica` (or `logical`) — required by `pg_basebackup` and PITR;
- `archive_mode = on` (requires a restart when changed);
- an `archive_command` that atomically copies completed WAL segments to a
  durable archive directory that is not on the same disk as the primary's data;
- `archive_timeout` (for example `60s`) to bound the WAL switch interval on an
  idle server, which helps bound RPO;
- a schedule for plain-format `pg_basebackup` runs, plus verification with
  `pg_verifybackup`;
- monitoring for `pg_stat_archiver` failures, archive backlog/lag, archive disk
  space, and base-backup success;
- offsite replication of both base backups and WAL archive, with retention that
  keeps all WAL required by the oldest retained base backup.

Example configuration (adapt paths/permissions; the archive directory must be
owned by the PostgreSQL OS user or reachable by the archive command):

```conf
wal_level = replica
archive_mode = on
archive_command = 'tmp=/srv/pgwal/%f.tmp; test ! -f /srv/pgwal/%f && cp %p "$tmp" && mv "$tmp" /srv/pgwal/%f'
archive_timeout = 60s
```

The archive command must be idempotent for already-archived segments (PostgreSQL
retries on failure and may re-archive after a crash), must not overwrite a
completed segment with different content, and must return nonzero on any
failure so PostgreSQL retries. A shared/NFS archive should use appropriate
durability and locking semantics; verify it survives a restore test. Keep WAL
archives off the primary data volume and replicate them offsite.

Take a plain-format base backup with the official PostgreSQL 18
`pg_basebackup` (the `--basebackup` option of `pitr_drill.sh` requires
`PG_VERSION`, `backup_label`, and `backup_manifest`; plain format with manifest
is expected). Example:

```bash
umask 077
BASE=/srv/basebackups/pg18-$(date -u +%Y%m%dT%H%M%SZ)
"$PG_BIN/pg_basebackup" -w -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" \
  -D "$BASE" -X stream -c fast
"$PG_BIN/pg_verifybackup" "$BASE"
```

The replication role needs `REPLICATION` (or superuser), and `pg_hba.conf` must
permit replication connections. `pg_basebackup` and `pg_verifybackup` are
official PG18 tools; pgrust tarballs do not ship them.

Retention rule: a base backup is usable only while every WAL segment from its
backup start/end through the PITR target is present in the archive. Retain WAL
from the oldest retained base backup onward, plus an offsite copy. Do not delete
WAL merely because a newer base backup exists until the older base backup is
also retired. `pitr_drill.sh` reads a local `--wal-archive` read-only (unencrypted
plain segments); W210 adds an encrypted/immutable-offsite WAL archive helper
`wal_archive_crypt.sh` and W214 adds an encrypted/immutable-offsite basebackup
helper `basebackup_crypt.sh`, both described below. Archive/basebackup
retention, offsite transport and scheduling remain operator-managed; cluster
globals still require a separate official `pg_dumpall --globals-only` (and
encryption/protection of that dump).

#### 5.1.1 Encrypted WAL archive + immutable offsite (`wal_archive_crypt.sh`, W210)

`scripts/ops/wal_archive_crypt.sh` is a self-contained `archive_command` /
`restore_command` helper (no WAL format changes, no database connection for
push/fetch/verify):

- `push --archive-dir DIR --passphrase-file FILE --source PATH --filename NAME
  [--manifest-dir DIR] [--offsite-dir DIR [--offsite-immutable
  [--offsite-chattr]]]` is the `archive_command`. Accepted `%f` names are
  completed WAL segments `[0-9A-F]{24}`, timeline history
  `[0-9A-F]{8}.history`, PostgreSQL backup history/label files
  `[0-9A-F]{24}.[0-9A-F]{8}.backup` (PostgreSQL 18 invokes `archive_command`
  for these too; refusing them stalls archiving), and pgrust 0.4 by-reference
  archived columnar parts `[0-9A-F]{24}.[0-9A-F]{8}.pgrc` (when
  `pgrust.pgrc_archive_parts=on`, pgrust passes these to
  `archive_command`/`restore_command`). `.partial` and non-WAL names fail
  closed. Plaintext is streamed directly from `--source` through OpenSSL
  AES-256-CBC with salted PBKDF2-HMAC-SHA256 (200000 iterations) into a
  mode-0600 temp in `--archive-dir` (never a plaintext temp); ciphertext is
  fsynced, SHA-256 verified, HMAC-SHA256 computed over the authenticated record
  fields + ciphertext (W226), atomically linked into `<filename>.enc` without
  overwrite, and the directory fsynced. `wal-archive-manifest.tsv` (format
  `pgrust-wal-archive-manifest-v2`; tab-separated `received_at_utc, filename,
  stored_name, plaintext_sha256, plaintext_bytes, ciphertext_sha256,
  ciphertext_bytes, encryption, key_id, status, mac_alg, ciphertext_mac`) is
  created/append-only with fsync. Re-pushing the same filename with identical
  plaintext SHA-256/bytes is idempotent after MAC verification (exit 0, no
  re-encryption, no duplicate record); differing existing content, an existing
  object without a manifest record, symlinks, unsafe/traversal filenames, or a
  missing/empty/symlink passphrase file fail closed. The passphrase file should
  be mode 0600 and stored separately; its value is never printed, passed in
  argv, or written to manifests.
- With `--offsite-dir DIR` the encrypted object is staged, fsynced, SHA-256
  verified and published without overwrite into the offsite directory, then
  recorded in `DIR/wal-archive-manifest.tsv`. With `--offsite-immutable` the
  object is mode 0444 (no write bits), the directory fsynced, and an append-only
  `DIR/immutable-manifest.tsv` (format
  `pgrust-wal-archive-immutable-manifest-v2`; verified_at_utc, filename,
  stored_name, ciphertext_sha256, ciphertext_bytes, encryption, key_id, mode,
  mac_alg, ciphertext_mac) is validated/appended; conflicting records/objects
  fail closed and nothing is
  pruned (`--offsite-prune` is explicitly a usage error). Optional
  `--offsite-chattr` attempts `chattr +i` on objects and warns honestly when
  unsupported (objects remain 0444). `push` returns 0 only after all requested
  local and offsite objects/manifests are durable.
- `fetch --archive-dir DIR --passphrase-file FILE --filename NAME --target PATH
  [--manifest-dir DIR] [--offsite-dir DIR]` is the `restore_command`. It
  validates the manifest record and encrypted object SHA-256/bytes and
  recomputes/verifies ciphertext HMAC-SHA256 before decrypting, decrypts to
  a mode-0600 temp in the target directory, verifies decrypted plaintext
  SHA-256/bytes against the manifest, fsyncs, and atomically publishes the exact
  `--target` path (`%p/%f`). An existing identical target is idempotent after
  decryption verification; differing/symlink targets are refused. Wrong
  passphrase, corrupt/missing object, or hash mismatch fails closed without
  publishing the target. If the local object is absent, `--offsite-dir` is used
  only after its manifest record and hash/size verify (read-only 0444 objects are
  accepted); a present-but-corrupt local object is never masked by offsite.
- `verify` (or `--verify-archive`) is read-only fail-closed validation of the
  manifest header/records/duplicates, every encrypted object (regular file, no
  symlink, ciphertext hash/size, encryption/key/MAC metadata, recomputed
  HMAC-SHA256 with `--passphrase-file`), and no unexpected
  files/symlinks; with `--offsite-dir` it validates the offsite manifest/objects
  and, when immutable (or `--offsite-immutable`), the append-only immutable
  manifest, cross-entry consistency, and absence of write bits on all offsite
  objects. Run `verify` while the archiver is quiescent: an in-flight `push`
  temporarily creates a `.<name>.enc.partial.*` file that verify intentionally
  rejects as unexpected. `--check`/`--dry-run` validate arguments/tools/files
  without writing or decrypting.

Example `postgresql.conf` on a native PostgreSQL 18 source (adapt paths; the
Postgres OS user must own/access the archive/offsite directories and read the
separate mode-0600 passphrase file):

```conf
wal_level = replica
archive_mode = on
archive_timeout = 60s
# %p/%f are quoted so paths with unusual characters stay one argv entry.
archive_command = '/opt/pgrust/scripts/ops/wal_archive_crypt.sh push --archive-dir /srv/pgwal-crypt --offsite-dir /srv/pgwal-offsite --offsite-immutable --passphrase-file /etc/pgrust/wal-archive.pass --source "%p" --filename "%f"'
```

Recovery target example (`restore_command` may use `%r` too; `%f`/`%p` shown):

```conf
restore_command = '/opt/pgrust/scripts/ops/wal_archive_crypt.sh fetch --archive-dir /srv/pgwal-crypt --offsite-dir /srv/pgwal-offsite --passphrase-file /etc/pgrust/wal-archive.pass --filename "%f" --target "%p"'
recovery_target_time = '2026-12-28 12:00:00+00'
recovery_target_action = 'promote'
```

Key handling and honest limits: encryption is passphrase-only (AES-256-CBC +
PBKDF2, salted, with W226 encrypt-then-MAC HMAC-SHA256 over ciphertext +
authenticated manifest fields; no AEAD/GCM; W230 adds optional independent MAC
key file or operator KMS/HSM MAC-key unwrap hook with v3 manifests, but no
built-in external KMS/HSM client or automatic WAL-archive key rotation;
`--kms-*` data-encryption-key hook options are still rejected with usage
error). Offsite mode is a local second directory with
mode-0444 files and
append-only local manifests (plus optional `chattr +i`), **not** cloud
object-lock/WORM or remote transport; replication/transport, retention
(including keeping all WAL needed by the oldest base backup), monitoring of
`pg_stat_archiver` failures, and scheduled PITR drills remain operator-managed.
The passphrase and its backups must be stored separately from the archive;
losing it makes all archived objects unrecoverable.

#### 5.1.2 Encrypted basebackup + immutable offsite + encrypted WAL PITR (`basebackup_crypt.sh`, W214)

`scripts/ops/basebackup_crypt.sh` provides encrypted, verified base backups
designed to pair with `wal_archive_crypt.sh` (§5.1.1) for end-to-end encrypted
PITR. It is a self-contained helper using official PG18 `pg_basebackup` /
`pg_verifybackup` and OpenSSL; no plaintext basebackup tar is written by
`restore`, and the plaintext temporary backup/tar is deleted after `backup`
encryption and on every failure path.

- `backup --backup-dir DIR --label NAME --passphrase-file FILE [--offsite-dir
  DIR [--offsite-immutable [--offsite-chattr]]]` supports libpq env/pgpass or
  `--host/--port/--user`/`--password-file` (connection password never in
  argv/manifests; W228 validates `PGSSLMODE=verify-full` + `PGSSLROOTCERT` +
  mode-0600 `PGPASSFILE` SCRAM against a TLS native PG18.7 source with the
  replication role, including fail-closed wrong-CA/wrong-password/`sslmode=disable`
  negatives; inherited libpq connection/TLS env is ignored by local
  `restore`/`verify`, while explicit CLI connection options outside `backup`
  are still rejected), bounded options `--checkpoint fast|spread` (default fast)
  and `--wal-method none` (only `none` accepted; WAL is archived separately),
  and `--pg-bin DIR` / `PG_BIN`. It runs `pg_basebackup -w -X none -c
  fast|spread -l LABEL -D <temp>`, rejects symlinks/tablespace layouts in the
  backup, runs `pg_verifybackup --no-parse-wal` fail-closed, creates a
  deterministic tar (GNU tar sorted/mtime/owner) with recorded SHA-256/bytes,
  streams it through OpenSSL AES-256-CBC + salted PBKDF2-HMAC-SHA256 (200000
  iterations) into a mode-0600 partial file, fsyncs, SHA-256/byte verifies,
  computes encrypt-then-MAC HMAC-SHA256 over authenticated record fields +
  ciphertext (W226), and atomically publishes
  `<backup-dir>/<label>/basebackup.tar.enc` without overwrite. It writes
  fsynced `<label>/basebackup-manifest.tsv` (format
  `pgrust-basebackup-manifest-v2`; tab-separated `recorded_at_utc,
  backup_label, stored_name, plaintext_tar_sha256, plaintext_tar_bytes,
  backup_label_sha256, ciphertext_sha256, ciphertext_bytes, encryption,
  key_id, status, mac_alg, ciphertext_mac`). The passphrase file is mandatory,
  non-symlink, non-empty,
  and must be owner-only (e.g. mode 0600; group/world bits are refused); its
  value is never printed, passed in argv, or stored in manifests/logs. An
  existing valid label is idempotent (exit 0, no new `pg_basebackup`, no
  duplicate manifest record); orphan/corrupt/conflicting label state fails
  closed. `--offsite-dir` publishes a verified copy of the ciphertext and
  identical manifest record under `<offsite-dir>/<label>/` (staged, fsynced,
  SHA-256 verified, atomic no-overwrite); `--offsite-immutable` makes the
  offsite object mode 0444, fsyncs, and validates/appends
  `<label>/immutable-manifest.tsv` (format
  `pgrust-basebackup-immutable-manifest-v2`; `verified_at_utc, backup_label,
  stored_name, ciphertext_sha256, ciphertext_bytes, encryption, key_id, mode,
  mac_alg, ciphertext_mac`), refusing conflicts/write bits and never pruning
  (`--offsite-prune`/`--prune`
  are usage errors rc2). Optional `--offsite-chattr` attempts `chattr +i` on
  the ciphertext object and warns honestly when unsupported (object remains
  0444; manifests are never chattr'd). KMS options are not implemented and are
  refused (rc2).
- `restore --backup-dir DIR --label NAME --target DIR --passphrase-file FILE
  [--offsite-dir DIR [--offsite-immutable]]` validates the manifest/ciphertext
  hash/size and recomputes/verifies ciphertext HMAC-SHA256 before decrypting,
  stream-decrypts through tar with no plaintext tar file, first
  validating tar member names (no absolute paths or `..` traversal) and types
  (only regular files/directories; symlink/hardlink/special members refused, so
  tablespace symlink layouts are unsupported and fail closed), checks
  decrypted plaintext-tar SHA-256/bytes and `backup_label` SHA-256, extracts
  into a private staging directory beside `--target`, and runs
  `pg_verifybackup --no-parse-wal` on staging. Only after verification does it
  atomically rename staging to `--target` (an existing empty directory is
  replaced; non-empty/non-directory/symlink targets are refused). Any failure
  removes staging/workdirs and leaves `--target` absent or unmodified. If the
  local object is absent, `--offsite-dir` is used only after matching manifest
  and ciphertext/immutable validation; a present-but-corrupt local object is
  never masked by offsite bytes.
- `verify` (or `--verify-backup`) is read-only fail-closed validation of
  manifest header/records/duplicates, ciphertext hash/size, HMAC-SHA256
  (requires `--passphrase-file`), regular non-symlink files, no unexpected
  files/symlinks in label directories, optional offsite
  manifest record cross-check, immutable manifest consistency and offsite
  no-write-bits, and missing/extra offsite labels. `--list` prints verified
  label summaries. `--check`/`--dry-run` validate arguments/tools/passphrase/
  paths/existing state without taking a backup, decrypting, or writing targets.

Example encrypted basebackup + immutable offsite + encrypted WAL PITR:

```bash
# 1. Encrypted basebackup with verified local immutable offsite copy.
# For TLS/SCRAM, export libpq env (mode-0600 PGPASSFILE, PGSSLMODE=verify-full,
# PGSSLROOTCERT=CA, PGHOST/PGPORT/PGUSER); local verify/restore below ignore
# inherited connection env.
umask 077
scripts/ops/basebackup_crypt.sh backup \
  --pg-bin "$PG_BIN" \
  --backup-dir /var/backups/pgrust/basebackup \
  --label "pg18-$(date -u +%Y%m%dT%H%M%SZ)" \
  --host "$PGHOST" --port "$PGPORT" --user "$PGUSER" \
  --passphrase-file /etc/pgrust/basebackup.pass \
  --checkpoint fast --wal-method none \
  --offsite-dir /var/backups/pgrust/basebackup-offsite \
  --offsite-immutable

# 2. Read-only verification (no DB connection; passphrase required for W226 MAC).
scripts/ops/basebackup_crypt.sh verify \
  --backup-dir /var/backups/pgrust/basebackup --label "$LABEL" \
  --offsite-dir /var/backups/pgrust/basebackup-offsite \
  --offsite-immutable --passphrase-file /etc/pgrust/basebackup.pass --list

# 3. Restore encrypted basebackup into a fresh, non-existent target directory
#    (verified by pg_verifybackup before atomic publish; offsite fallback
#     works if the local object is missing; never overwrites a live PGDATA).
scripts/ops/basebackup_crypt.sh restore \
  --backup-dir /var/backups/pgrust/basebackup --label "$LABEL" \
  --offsite-dir /var/backups/pgrust/basebackup-offsite \
  --offsite-immutable --passphrase-file /etc/pgrust/basebackup.pass \
  --target /var/lib/postgresql/18/pitr-restore

# 4. Point recovery at the restored basebackup and the W210 encrypted WAL archive.
cat >> /var/lib/postgresql/18/pitr-restore/postgresql.auto.conf <<'CONF'
restore_command = '/opt/pgrust/scripts/ops/wal_archive_crypt.sh fetch --archive-dir /srv/pgwal-crypt --offsite-dir /srv/pgwal-offsite --passphrase-file /etc/pgrust/wal-archive.pass --filename "%f" --target "%p"'
recovery_target_time = '2026-12-28 12:00:00+00'
recovery_target_inclusive = on
recovery_target_action = 'promote'
archive_mode = off
CONF
touch /var/lib/postgresql/18/pitr-restore/recovery.signal
# Start the restored cluster (original source must be fenced/stopped or use a
# distinct port/socket); verify pg_is_in_recovery()=f, timeline, and data.
```

Validation: `scripts/ops/test_basebackup_crypt.sh` has 278 offline cases
(W226 adds MAC/tamper/legacy-refusal cases; W228 adds inherited libpq/TLS
env pass-through on local restore/verify; W232 adds backup TLS env
forwarding to `pg_basebackup` without argv credentials; stub PG18 binaries, real
OpenSSL/tar, malicious tar traversal/symlink fixtures, manifest/offsite/
immutable negatives, restore failure/no-target checks, secret sweep). A
disposable `postgres:18 --network none` non-root arm64
live run (PG 18.7, OpenSSL 3.5.10) validated encrypted 24.66 MB basebackup +
0444 immutable offsite + honest `--offsite-chattr` warning, no plaintext
basebackup/tar remaining, verify PASS, restore + explicit `pg_verifybackup`
PASS, W210 encrypted WAL archive_command and PITR restore_command for two
target times (local basebackup and immutable offsite fallback, marker
inclusion/exclusion, promoted timeline 2, post-promote CHECKPOINT), and
fail-closed negatives (wrong passphrase, corrupt/missing/tampered basebackup,
tampered/writable immutable offsite; every failed restore left target absent).

Limits: passphrase-only AES-256-CBC + PBKDF2-HMAC-SHA256 with W226
encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated manifest fields
(W230 adds optional independent MAC key file/operator KMS/HSM MAC-key hook
with v3 manifests; no AEAD/GCM, no built-in external KMS/HSM client, no
automatic key rotation; default MAC key derives from the same passphrase file;
legacy unauthenticated v1 manifests are refused). Offsite
immutable mode is local 0444 + append-only local manifests + optional
`chattr +i`, not cloud object-lock/WORM or remote transport; retention,
basebackup scheduling, offsite shipping, and archiver monitoring remain
operator-managed. Tablespace/symlink layouts are rejected (no tablespace
relocation mapping); cluster globals are not included (use official
`pg_dumpall --globals-only` and protect/encrypt separately). `--wal-method none`
requires the separate encrypted WAL archive for PITR; `pitr_drill.sh` /
`pitr_cadence.sh` / `backup_cadence.sh` were not modified to invoke the
encrypted helpers in this round (W222 adds the separate
`pitr_encrypted_cadence.sh` wrapper, §5.1.3).

pgrust 0.4 source compatibility (W219 live validation): official PG18
`pg_basebackup`/`pg_verifybackup` work against a pgrust 0.4-beta source
(PostgreSQL 18.6-compatible) and produce backups that verify/restore with
`basebackup_crypt.sh`; pgrust itself restores the encrypted-backup target and
replays WAL fetched by `wal_archive_crypt.sh` using its `restore_command`
(`recovery_target_time`/`promote`). The W219 disposable `postgres:18
--network none` arm64 run used a pgrust source with `archive_mode=on`,
`wal_level=logical`, by-reference columnar parts
(`pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`,
`pgrust.pgrc_ref_min_bytes=1`), `wal_archive_crypt.sh push --offsite-immutable`,
`basebackup_crypt.sh backup --offsite-immutable --offsite-chattr`, ordinary
markers + `items` 20 rows + `pgrcolumnar` `events` batches/`pgrc_flush` +
`CHECKPOINT`/`pg_switch_wal`; 27 encrypted WAL/offsite entries (4 WAL segments,
1 `.backup` history file, 22 `.pgrc` by-reference parts) archived, verify
PASS, local + immutable-offsite restore verified by explicit
`pg_verifybackup`, PITR at T1/T2 recovered expected markers and 4000/5000
columnar rows with matching MD5, promoted timeline 2 (`pg_is_in_recovery()=f`,
post-promote CHECKPOINT timeline 2), and `pg_checksums --check` PASS on both
stopped pgrust restored targets. All 18 fail-closed negatives failed as
expected: wrong basebackup passphrase, corrupt/missing/tampered local
basebackup object/manifest, writable/tampered immutable offsite basebackup,
wrong WAL passphrase (fetch and real pgrust recovery startup with no
promotion), corrupt/missing/tampered WAL archive, and writable immutable
offsite WAL object; failed restores left targets absent. `wal_archive_crypt.sh`
now accepts pgrust `<24hex>.<8hex>.pgrc` archive parts (W210's filename
allowlist would otherwise have stalled pgrust by-reference archiving); offline
tests are 134 (`test_wal_archive_crypt.sh`) and 254
(`test_basebackup_crypt.sh`). This is small-scale arm64 experimental evidence
with local 0444 offsite directories and passphrase AES-CBC/PBKDF2 (no
AEAD/KMS/HSM/automatic key rotation); pgrust self-PITR cadence/drill gating
(`production_supported=false`) and native-PG18 production PITR scope are
unchanged; W222's separate `pitr_encrypted_cadence.sh` accepts `.pgrc`
archive-part records in verify-only mode (`wal_archive.pgrc_part_count`) and
W227 adds an explicitly gated experimental `--mode pgrust
--experimental-pgrust-pitr` full pgrust-source encrypted cadence/drill
(§5.1.3, still `production_supported=false` and never production evidence);
x86_64/hosted CI, cloud WORM/remote transport, key rotation, large-scale
RTO/RPO, and `pg_checksums --check --wal-dir` against a promoted PITR target
(source archive contains later columnar generations) remain open/out of scope.

TLS/SCRAM source compatibility (W228 live validation): in a disposable
`postgres:18 --network none` non-root arm64 container with a native PG18.7
source configured `ssl=on` (ephemeral CA/server cert CN=localhost SAN
DNS:localhost/IP:127.0.0.1), `hostssl ... scram-sha-256`, `hostnossl ...
reject`, SCRAM role hashes, and mode-0600 `PGPASSFILE`,
`basebackup_crypt.sh backup --offsite-immutable --offsite-chattr` using libpq
env (`PGHOST/PGPORT/PGUSER=repl/PGPASSFILE/PGSSLMODE=verify-full/
PGSSLROOTCERT`) produced a 32,655,392 B encrypted basebackup (local 0600,
offsite immutable 0444, manifests verified, no plaintext tar/workdir), with
source `log_connections` proving SCRAM + TLSv1.3 pg_basebackup auth; wrong CA,
wrong password, and `sslmode=disable` backups failed closed with no published
label. A real encrypted WAL archive (`wal_archive_crypt.sh push --offsite-immutable`)
settled at 5 objects, `pitr_encrypted_cadence.sh` full drill PASSed with the
source TLS env inherited (timeline 2, T1 markers `before_backup,before_target`,
`items=20` + MD5, RTO 2s/recovery 1s, JSON/Markdown/history reports PASS), and
`basebackup_crypt.sh restore` from immutable offsite fallback + direct
`restore_command` W210 fetch recovered T2 (`after_target,before_backup,
before_target`, items 20, timeline 2); secret sweep found no DB passwords or
encryption passphrase in logs/reports/manifests/objects. This closes the
prior inherited-libpq-env bug where local `basebackup_crypt.sh
restore`/`verify` rejected `PGHOST`/`PGPORT`/`PGUSER` from the shell as if they
were CLI arguments, and adds `-w`/no-prompt to apply target psql plus target
server `PGPASSWORD`/`PGPASSFILE` env unsetting. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w228-tls-scram-migration/`.
Remaining gaps: single-container loopback only; restore target is a private
0700 Unix socket with trust auth from the backed-up source HBA; production
DNS/PKI rotation/cross-host transport are not separately validated.

pgrust 0.4 TLS/SCRAM source compatibility (W232 live validation): a pgrust
0.4-beta source configured with `ssl=on` (same ephemeral CA/server cert
CN=localhost SAN DNS:localhost/IP:127.0.0.1), `hostssl ... scram-sha-256`,
`hostnossl ... reject`, SCRAM hashes for `migrator`/`repl`, and
`archive_command` invoking `wal_archive_crypt.sh push --offsite-immutable` was
backed up/verified from libpq TLS env (`PGHOST/PGPORT/PGUSER=repl/PGPASSFILE/
PGSSLMODE=verify-full/PGSSLROOTCERT`): encrypted 32,778,272 B basebackup
(local 0600, offsite immutable 0444, `pgrust-basebackup-manifest-v2` +
`pgrust-basebackup-immutable-manifest-v2` with `mac_alg=hmac-sha256`/
`ciphertext_mac`, no plaintext tar/workdir, local+offsite verify with
inherited TLS env and wrong-passphrase MAC refusal); 27 encrypted WAL entries
(4 segments + 1 `.backup` history + 22 pgrust `.pgrc` by-reference parts) in
`pgrust-wal-archive-manifest-v2`/immutable v2 with HMAC-SHA256, local+offsite
verify PASS and wrong-passphrase MAC refusal; wrong CA/wrong password/
`sslmode=disable` basebackup negatives rc=1 with no published label. Gated
`pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` with
source TLS env inherited: no-gate exit 3; verify-only PASS
(`experimental=true`, `production_supported=false`, `source_flavor=pgrust`,
`pgrc_parts=22`, `mac_alg=hmac-sha256`, `authenticated=true`); T1/T2 PASS
(markers `before_backup,before_target` / `+after_target`, items=20,
`pgrcolumnar` events 4000/5000 with matching checksums, timeline 2, pgrust
target checksum/`pg_checksums --check` PASS, RTO 3s); report/markdown/history
mode 0600, history 3 PASS lines with `experimental=true`/
`production_supported=false`; immutable offsite basebackup restore fallback +
`pg_verifybackup` PASS with inherited TLS env; secret sweep PASS. This closes
the W228 pgrust-source TLS backup/PITR gap for small loopback fixtures;
pgrust remains beta and the gated PITR path remains experimental
(`production_supported=false`), restore targets remain private Unix-socket
trust auth, no multi-host/DNS/PKI rotation/cross-host transport, no
AEAD/KMS/cloud WORM. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`.

W241 independent MAC key + pgrust TLS/SCRAM integration (live validation): a
pgrust 0.4 TLS/SCRAM source (`ssl=on`, `hostssl replication`/`hostssl all`
`scram-sha-256`, `hostnossl reject`, SCRAM roles, by-reference columnar
`pgrc_parts_in_wal=reference`/`pgrc_archive_parts=on`/`pgrc_ref_min_bytes=1`)
with a random 64-byte raw independent MAC key file (0600, `--mac-key-id
w241-independent-mac-1`) produced W230 v3 basebackup manifests (`v3` 15
fields + immutable 12 fields) and WAL manifests (`v3` 14 fields + immutable 12
fields, 22 `.pgrc` parts) authenticated with `mac_key_source=independent`;
`basebackup_crypt.sh`/`wal_archive_crypt.sh` verify/restore/fetch accepted the
independent key via CLI and `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env; a
KMS MAC-unwrap hook (key on stdout -> private temp, envelope on stdin,
`MAC_KEY_ID` env) worked for basebackup backup/verify/restore and cadence
verify-only (`mac_kms_hook=true`), adding a second basebackup `*.backup`
history/segments so the final WAL manifest had 30 entries (6 segments + 2
`.backup` + 22 `.pgrc`). Gated `pitr_encrypted_cadence.sh --mode
pgrust --experimental-pgrust-pitr --pgrust-bin /art/bin` verify-only + T1/T2
PASS with `encryption.mac_key_source=independent`, `mac_key_id`,
`authenticated=true`, `mac_alg=hmac-sha256`, reports/history mode 0600 (T1
RTO 3s/recovery 2s, T2 RTO 4s/recovery 3s); wrong
passphrase fails closed at restore/fetch/full cadence drill (independent-MAC
verify-only does not decrypt); 58 fail-closed negatives covered wrong/missing/
short/0644 MAC key, tampered source/id/ciphertext/metadata/v3 header/immutable
manifest, KMS hook fail/short output, wrong CA/password/`sslmode=disable`
basebackup, wrong passphrase restore/fetch/full drill, and no-gate rc3; no
target/partial publish; secret sweep clean (MAC key/passphrase never
argv/logs/reports). Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`.
Honest limits unchanged: small arm64 single-container experimental gated
pgrust (`production_supported=false`; native PG18 remains production PITR
path); passphrase-only AES-256-CBC/PBKDF2 + W230 independent MAC/KMS hook (no
AEAD/GCM, built-in external KMS/HSM, cloud WORM, or automatic rotation);
temporary restore target private Unix-socket trust; no multi-host/DNS/x86_64/
hosted CI/scale SLA.

#### 5.1.3 Encrypted PITR cadence (`pitr_encrypted_cadence.sh`, W222)

`scripts/ops/pitr_encrypted_cadence.sh` is the scheduled/recorded cadence
wrapper for the W210 + W214 encrypted path. It leaves the existing
`pitr_cadence.sh` / `pitr_drill.sh` contracts untouched and composes the
helpers directly. W228 verified the full drill also runs with source
`PGHOST`/`PGPORT`/`PGUSER`/`PGPASSFILE`/`PGSSLMODE`/`PGSSLROOTCERT` env
exported; W232 verified the gated experimental pgrust mode likewise runs
verify-only/T1/T2 with inherited pgrust-source TLS env (`experimental=true`,
`production_supported=false`, `source_flavor=pgrust`, 27 encrypted WAL entries
incl. 22 `.pgrc`, W226 MAC); W241 verified the same gated pgrust mode with
W230 independent MAC key file + KMS MAC-unwrap hook via CLI and
`PITR_ENCRYPTED_MAC_*` env (verify-only/T1/T2 full drill, restore_command and
restore/fetch MAC arg propagation, v3 manifests, reports/history MAC fields,
key/tamper negatives; independent-MAC verify-only does not decrypt so wrong
passphrase fails closed at restore/fetch/full drill); the restored local target connects only over its
private socket and starts postgres with `PGPASSWORD`/`PGPASSFILE` unset:

1. `basebackup_crypt.sh verify --backup-dir DIR --label LABEL
   --passphrase-file FILE [--offsite-dir DIR [--offsite-immutable]]` (read-only,
   fail closed; W226 MAC verification) and `wal_archive_crypt.sh verify
   --archive-dir DIR --passphrase-file FILE [--manifest-dir DIR]
   [--offsite-dir DIR [--offsite-immutable]]` (read-only, fail closed; W226 MAC
   verification).
2. Manifest age/RPO checks: basebackup `recorded_at_utc` age vs
   `--max-age-seconds` (default 86400) and newest WAL archive manifest
   `received_at_utc` age vs `--max-rpo-seconds` (default 86400); future
   timestamps fail closed; the wrapper requires at least one 24-hex WAL segment
   record and records entry/segment/`.pgrc` counts. Passphrase file metadata
   is validated (regular non-symlink owner-only mode, non-empty first line) but
   the passphrase value is never read into argv/logs/reports/history.
3. Full drill (default; skipped by `--verify-only`):
   `basebackup_crypt.sh restore` decrypts/verifies through tar into a private
   disposable target; the wrapper writes `recovery.signal` and a private
   `restore_command` script that invokes `wal_archive_crypt.sh fetch` with the
   encrypted archive/optional WAL offsite/passphrase-file path, then starts an
   official PostgreSQL 18 target on a private Unix socket (`listen_addresses=''`,
   default port 55435, 5432 refused), waits for promotion, checks
   `--expect-timeline` (and timeline history file presence), runs
   `--table`/`--expect-rows`/`--expect-checksum`/`--verify-sql` assertions
   (generic PG18 catalog reachability SQL if none are supplied), measures
   wall-clock RTO (and recovery seconds), enforces `--max-rto-seconds` when
   set, stops the target, and removes auto-created work directories unless
   `--keep-work`/explicit `--work-dir` is given. `--target-time` and
   `--target-lsn` are mutually exclusive; `--target-time now` is rejected;
   with neither target it uses the latest WAL manifest timestamp + 1s heuristic
   (`target_mode=latest`).
4. `--check` / `--dry-run` performs the read-only verify/manifest/age/RPO/tool
   checks and prints the plan (including whether the full drill would run)
   without creating a work dir, starting a server, or writing reports/history.

Encrypted offsite layout is two separate option/env groups because the helper
layouts cannot share one root: `--offsite-dir DIR` (alias
`--basebackup-offsite-dir`; env `PITR_ENCRYPTED_OFFSITE_DIR` /
`PITR_ENCRYPTED_BASEBACKUP_OFFSITE_DIR`) is the basebackup offsite root
(`DIR/<label>/...`), and `--wal-offsite-dir DIR` (env
`PITR_ENCRYPTED_WAL_OFFSITE_DIR`) is the WAL archive offsite root
(`DIR/wal-archive-manifest.tsv` + objects). `--offsite-immutable` requires at
least one offsite dir and enforces mode-0444 objects plus append-only
`immutable-manifest.tsv` for each configured offsite root; supplying the same
path for both fails closed.

Required inputs are `--backup-dir DIR`, `--label/--basebackup-label LABEL`,
`--wal-archive-dir DIR`, and `--passphrase-file FILE` (or
`PITR_ENCRYPTED_*` env equivalents); optional `--wal-manifest-dir`,
`--pg-bin DIR`, `--basebackup-crypt PATH`, `--wal-archive-crypt PATH`,
`--work-dir DIR`, `--keep-work`, `--port`, `--timeout`, `--now-epoch`, and
`--report-json FILE` / `--report-markdown FILE` (`--output`) /
`--history-file FILE` (`--history`). Reports are atomic mode-0600 files with
schema `pgrust-encrypted-pitr-cadence-report-v1` (`status`, `mode`,
`verify_only`, `experimental=false`, `production_supported=true` for the
native PG18 scope, `scope=native-pg18-encrypted-pitr-cadence`, `encryption`
with `aead=false`/`kms=false`/`key_id=none`, `offsite` with
`basebackup_dir`/`wal_dir`/`immutable`/`local_only=true`/`worm=false`,
`basebackup`, `wal_archive`, `drill`, `limitations`, `checks`, `warnings`,
`errors`, `reports`). History is an fsynced append-only JSONL file (mode 0600,
existing lines preserved) with schema
`pgrust-encrypted-pitr-cadence-history-v1` and the same RTO/RPO/drill status
fields. Reports/history include an explicit `limitations` list and are local
files unless shipped to central alerting.

**Gated experimental pgrust-source mode (W227).** `--mode native` is the
default and explicit `--mode native` is accepted; the gate flag, `--pgrust-bin`,
`--pgrust-sharedir` and `--expect-pgrc-archive-parts` are rejected with native
mode (usage error). `--mode pgrust` is **gated**: without
`--experimental-pgrust-pitr` it exits **3** with an explicit gated/not
production message; with the gate flag it requires `--pgrust-bin DIR` (pgrust
postgres/psql reporting pgrust + PostgreSQL 18-compatible, share tree with
`postgres.bki`/`timezone` or `--pgrust-sharedir`/`PGRUST_PGSHAREDIR`, and
pgrust `pg_checksums` or official PG18 fallback), while official PG18
`pg_verifybackup` remains required for the encrypted basebackup helpers.
W219/W210 pgrust by-reference `.pgrc` archive part records
(`<24hex>.<8hex>.pgrc`) are always structurally validated and reported
(`wal_archive.pgrc_part_count`/`pgrc_part_bytes`/`pgrc_part_files`,
`pgrust.pgrc_archive_parts`/`pgrc_archive_bytes`); malformed `.pgrc` names fail
closed, and `--expect-pgrc-archive-parts N` asserts exact count. Full drill
restores via `basebackup_crypt.sh restore`, recovers with the pgrust target
(`PGRUST_PGSHAREDIR`/`PGRUST_TZDIR`, `restore_command` fetching encrypted WAL
via `wal_archive_crypt.sh`), asserts pgrust identity + `pgrcolumnar` access
method + table/row/checksum/SQL/timeline markers (time or LSN targets), then
stops the server and runs `pg_checksums -D <pgdata> --check` before cleanup.
Reports and history carry `experimental=true`, `production_supported=false`,
`scope=experimental-pgrust-source-encrypted-pitr-cadence`,
`source_flavor=pgrust`, `target_flavor=pgrust`, a `gate` object
(`required_flag=--experimental-pgrust-pitr`, `acknowledged=true`), and a
`pgrust` details object (`artifact_bin`, `sharedir`, `checksums_kind`,
`checksum_verified`, `.pgrc` counts/bytes); `--verify-only`/`--check` work for
gated pgrust basebackup/WAL inputs (check writes no files). Native mode keeps
`experimental=false`, `production_supported=true` and adds only additive
fields (`source_flavor=native`, `gate.required_flag=null`, `pgrust.enabled=false`,
`wal_archive.pgrc_part_bytes/files`, `drill.target_flavor=native`). The
deploy units take pgrust mode only through an explicit
`PITR_ENCRYPTED_ARGS` opt-in (`--mode pgrust --experimental-pgrust-pitr
--pgrust-bin DIR`) plus optional `PITR_ENCRYPTED_PGRUST_BIN`/
`PITR_ENCRYPTED_PGRUST_SHAREDIR`; pgrust mode is experimental/small-scale
arm64 evidence only and `production_supported=false` (native PG18 remains the
production PITR path); offline tests do not install/fire systemd (W235 real-systemd container live-fire is recorded in §5.1.3 below).

Example:

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export PITR_ENCRYPTED_BACKUP_DIR=/var/backups/pgrust/basebackup
export PITR_ENCRYPTED_BACKUP_LABEL=daily-20261228T030000Z
export PITR_ENCRYPTED_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive-crypt
export PITR_ENCRYPTED_OFFSITE_DIR=/var/backups/pgrust/encrypted-offsite-basebackup
export PITR_ENCRYPTED_WAL_OFFSITE_DIR=/var/backups/pgrust/encrypted-offsite-wal
export PITR_ENCRYPTED_PASSPHRASE_FILE=/etc/pgrust-backup/pitr-encrypted-passphrase

# Read-only plan / verify-only cadence record (no restore)
scripts/ops/pitr_encrypted_cadence.sh --offsite-immutable --check --verify-only
scripts/ops/pitr_encrypted_cadence.sh --offsite-immutable --verify-only \
  --report-json /var/lib/pgrust-backup/pitr-encrypted-verify-only.json \
  --history-file /var/lib/pgrust-backup/pitr-encrypted-cadence-history.jsonl

# Recorded encrypted PITR drill with explicit marker assertions and RTO budget
scripts/ops/pitr_encrypted_cadence.sh --offsite-immutable \
  --target-time "2026-12-28 12:00:00+00" --expect-timeline 2 \
  --table public.marker --expect-rows public.marker=2 \
  --verify-sql "SELECT count(*) = 1 FROM public.marker WHERE note = 'before_target'" \
  --max-rto-seconds 3600 \
  --report-json /var/lib/pgrust-backup/pitr-encrypted-latest.json \
  --report-markdown /var/lib/pgrust-backup/pitr-encrypted-latest.md \
  --history-file /var/lib/pgrust-backup/pitr-encrypted-cadence-history.jsonl
```

Gated experimental pgrust-source invocation (arm64 artifact + pgrust target):

```bash
scripts/ops/pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr \
  --pgrust-bin /opt/pgrust/pgrust/bin --pg-bin /usr/lib/postgresql/18/bin \
  --backup-dir /var/backups/pgrust/basebackup \
  --label daily-20261228T030000Z \
  --wal-archive-dir /var/backups/pgrust/wal-archive-crypt \
  --passphrase-file /etc/pgrust-backup/pitr-encrypted-passphrase \
  --offsite-dir /var/backups/pgrust/encrypted-offsite-basebackup \
  --wal-offsite-dir /var/backups/pgrust/encrypted-offsite-wal \
  --offsite-immutable --expect-pgrc-archive-parts 22 \
  --target-time "2026-12-28 12:00:00+00" --expect-timeline 2 \
  --table public.markers --expect-rows public.markers=2 \
  --table public.events --expect-rows public.events=4000 \
  --verify-sql "SELECT count(*) = 1 FROM pg_am WHERE amname = 'pgrcolumnar'" \
  --report-json /var/lib/pgrust-backup/pitr-encrypted-pgrust.json \
  --history-file /var/lib/pgrust-backup/pitr-encrypted-cadence-history.jsonl
```

Without `--experimental-pgrust-pitr` the same command exits 3. Reports/history
mark `experimental=true`/`production_supported=false`; do not treat this as
production PITR evidence.

**Scheduled operation (systemd).** Hardened examples
`deploy/backup/pgrust-pitr-encrypted-verify.service` + `.timer` run daily at
`OnCalendar=*-*-* 04:10:00` with `Persistent=true`, `User=postgres`,
`Group=postgres`, `ProtectSystem=strict`, `ProtectHome=true`,
`PrivateTmp=true`, `PrivateDevices=true`, `NoNewPrivileges=true`, empty
capability sets, `UMask=0077`, `StateDirectory=pgrust-backup`, and
`ReadWritePaths=/var/lib/pgrust-backup` (encrypted backup/WAL/offsite inputs and
the passphrase file are read-only). `EnvironmentFile=-/etc/pgrust/backup.env`
supplies non-secret pointers/options:
`PITR_ENCRYPTED_BACKUP_DIR`, `PITR_ENCRYPTED_BACKUP_LABEL`,
`PITR_ENCRYPTED_WAL_ARCHIVE_DIR`, optional `PITR_ENCRYPTED_WAL_MANIFEST_DIR`,
`PITR_ENCRYPTED_OFFSITE_DIR`, `PITR_ENCRYPTED_WAL_OFFSITE_DIR`,
`PITR_ENCRYPTED_OFFSITE_IMMUTABLE`,
`PITR_ENCRYPTED_PASSPHRASE_FILE` (file path only; create the passphrase file
separately mode 0600), `PITR_ENCRYPTED_MAX_AGE_SECONDS`,
`PITR_ENCRYPTED_MAX_RPO_SECONDS`, optional `PITR_ENCRYPTED_MAX_RTO_SECONDS`,
`PITR_ENCRYPTED_PORT`, `PITR_ENCRYPTED_TIMEOUT`, and `PITR_ENCRYPTED_ARGS`.
Install:

```bash
install -m 0644 deploy/backup/pgrust-pitr-encrypted-verify.service /etc/systemd/system/
install -m 0644 deploy/backup/pgrust-pitr-encrypted-verify.timer /etc/systemd/system/
install -m 0640 -o root -g postgres deploy/backup/pgrust-backup.env.example /etc/pgrust/backup.env
# create the owner-only passphrase file separately, populate out-of-band, then:
systemctl daemon-reload
systemctl enable --now pgrust-pitr-encrypted-verify.timer
```

`systemd-analyze verify --man=false` passed with no warnings in a disposable
`postgres:18` container. **W235 live-fired the installed units** under real
systemd 257 PID1 in a disposable privileged arm64 `postgres:18` container
(`--privileged --cgroupns=host --network none --tmpfs /run --tmpfs /run/lock
--tmpfs /tmp` noexec, `seccomp/apparmor=unconfined`, `/sbin/init`; systemd
`is-system-running=running`, 0 failed units). Fixture: native PG18.7 source
with encrypted `archive_command` (`wal_archive_crypt.sh push --offsite-immutable`)
and encrypted basebackup (`basebackup_crypt.sh backup --offsite-immutable`;
24,657,952 B local 0600 / offsite 0444), separate immutable offsite dirs,
passphrase/env mode 0600 (ephemeral random passphrases only in container,
never logged/copied), repo service+timer installed in `/etc/systemd/system`
and env from `deploy/backup/pgrust-backup.env.example` at `/etc/pgrust/backup.env`
with `PITR_ENCRYPTED_BACKUP_LABEL`/`PITR_ENCRYPTED_ARGS` assertions. A
container-only timer drop-in (`OnCalendar=` reset, `OnActiveSec=2s`,
`OnUnitActiveSec=15s`) rapid-fired the unchanged static timer (default
`OnCalendar=*-*-* 04:10:00`, `Persistent=true`, `AccuracySec=1m`,
`RandomizedDelaySec=10m` inspected before the drop-in). `systemctl enable --now
pgrust-pitr-encrypted-verify.timer` triggered a full PASS run #1 (history line
1, report/history mode 0600, `drill.performed/verified=true`, target-time
assertions `public.marker=2`, `public.items=20`+MD5, timeline 2, RTO 1s,
recovery 1s, age 11s, RPO 3s; `TriggeredBy=...timer`), automatic timer rerun
PASS #2 (15s later, RTO 2s/recovery 1s), and manual `systemctl start` PASS #3
(RTO 1s/recovery 0s); history 3 PASS lines with native
`experimental=false`/`production_supported=true`/`scope=native-pg18-encrypted-pitr-cadence`.
Failure paths: wrong-passphrase env pointer fired by timer exited 1 with FAIL
report/history (`basebackup_crypt.sh verify failed: ciphertext MAC verification
failed`, drill not performed), timer stayed `active/waiting`, NextElapse set
and auto-retried #5 FAIL; corrupt local `basebackup.tar.enc` byte fired by
timer exited 1 with FAIL report/history (`ciphertext sha256 mismatch`, drill not
performed); fixture hashes unchanged by failed runs, no leftover postgres/work
dirs, secret sweep found no passphrase (correct or wrong) in journal or
evidence. Gated pgrust-source env (`PITR_ENCRYPTED_ARGS=--mode pgrust
--experimental-pgrust-pitr --pgrust-bin /opt/pgrust-art/bin`, W199 pgrust
0.4-beta arm64 artifact mounted read-only, pgrust by-reference columnar source
with 22 `.pgrc` archive parts) also fired timer-triggered PASS #1 and auto
rerun PASS #2 (`experimental=true`, `production_supported=false`,
`source_flavor/target_flavor=pgrust`, `gate_acknowledged=true`, events=4000
checksum match, marker/items assertions, timeline 2, stopped pgrust
`pg_checksums --check` PASS, RTO 4s/recovery 2s, report/history mode 0600,
secret sweep clean). Live fire exposed a noexec-`/tmp` bug under
`PrivateTmp=true`: executing `restore_wal.sh` directly failed `Permission
denied`; `write_recovery_config` now invokes `/bin/sh <script>` and offline
`test_pitr_encrypted_cadence.sh` is **325/325** (2 new cases). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`.
Scope/limits: disposable privileged arm64 container/systemd, not a real
host/VM; rapid-fire timer drop-in only in container; single-host fixture; no
multi-host/x86_64/hosted CI. The unit/timer/env comments document that
`--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR` (plus optional
`--pgrust-sharedir`/`--expect-pgrc-archive-parts`) is experimental/gated
(`production_supported=false`, exit 3 without the gate flag) and must be
explicitly opted into via `PITR_ENCRYPTED_ARGS`/`PITR_ENCRYPTED_PGRUST_BIN`/
`PITR_ENCRYPTED_PGRUST_SHAREDIR`; the default timer runs the native PG18 path.
A cron invocation can use the same env variables and report/
history paths with `umask 077` (never put the passphrase value in argv/cron).

**W222 validation and scope.** `scripts/ops/test_pitr_encrypted_cadence.sh`
passes **209/209** offline cases (bash 3.2 + shellcheck 0.12.0 clean): help/
usage validation, check/dry-run no-write/no-restore guarantees, passphrase
mode/symlink/empty refusals, missing tools/scripts, verify-only success and
report/history/0600/preexisting-line preservation, secret sweep, age/RPO
stale/future limits, encrypted manifest tamper/missing/segment-count
negatives, `.pgrc` verify-only compatibility (`pgrc_part_count`), full drill
stub orchestration (restore config/restore_command script, offsite args,
explicit/generic/LSN/latest targets, cleanup/server stop), restore failure,
row/checksum/SQL/timeline/history negatives, timeout, RTO budget, non-empty
work-dir refusal, and static unit/env markers. Live validation in disposable
`postgres:18 --network none` as non-root `postgres` (PostgreSQL 18.7, OpenSSL
3.5.10, arm64): native PG18 source with W210 encrypted `archive_command` +
immutable WAL offsite and W214 encrypted basebackup (24,657,952 B local/
offsite, offsite mode 0444) + immutable basebackup offsite; 5 encrypted WAL
entries (4 segments + `.backup`); verify-only PASS (age 8s, RPO 3s);
full T1/T2 PITR PASS with marker assertions (`before_backup`/`before_target`
only at T1; `after_target` included at T2; `post_target`/`post_switch`
excluded), timeline 2, `items=20`, RTO 2s each (recovery 1s each); JSON/Markdown
reports + mode-0600 history (6 lines: 3 PASS, 3 FAIL) preserved; 10
fail-closed negative invocations (wrong passphrase, corrupt/missing/tampered
basebackup object/manifest/offsite inputs, corrupt/missing/tampered WAL
archive/manifest, missing marker assertion, stale age/RPO, timeout recovery
with fetch-hang shim) all exited 1 and cleaned up disposable work dirs/servers;
secret sweep clean; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`.
The live marker set uses one basebackup plus archived segments; it is a tiny
single-host observation, not a production RTO/RPO SLA.

**Honest limits.** This wrapper is the native PostgreSQL 18 encrypted PITR
path; passphrase-only OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 with W226
encrypt-then-MAC HMAC-SHA256 (reported as `encryption.mac_alg=hmac-sha256`,
`authenticated=true`, and JSONL `mac=hmac-sha256`; W230 adds optional
independent MAC key file/operator KMS/HSM MAC-key hook and reports
`encryption.mac_key_source`/`mac_key_id` plus JSONL fields; no AEAD/GCM,
built-in external KMS/HSM client, or automatic key rotation) and separate local
mode-0444/append-only immutable offsite dirs (not cloud object-lock/WORM or
remote transport) remain. Both basebackup and WAL use the same passphrase file
(the helpers do not implement separate key rotation); losing it makes backups
unrecoverable. W219 pgrust-source `.pgrc` archive records are accepted; full pgrust-source
encrypted PITR cadence is available only through the W227 gated experimental
`--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR` path (pgrust
remains beta and native PG18 remains production); existing
`pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` remain unchanged. Reports/history are local files; W235 live-fired the systemd timer in a
disposable privileged arm64 container/systemd (native + gated pgrust modes),
not on a real host/VM or non-privileged systemd/AppArmor/SELinux host.

**W227 gated pgrust-source validation.** `scripts/ops/test_pitr_encrypted_cadence.sh`
passes **341/341** offline cases after merging W226/W228/W230/W232, W235's
`/bin/sh` restore-wrapper cases, and W241's independent-MAC CLI/env/restore-
command/full-drill + v3 immutable-manifest cases (bash -n + shellcheck 0.12.0
clean): existing native cases preserved plus gate exit-3/rejection cases, explicit
`--mode native`, pgrust artifact/share/checksum validation negatives,
gated dry-run/check no-write plans, pgrust verify-only report/history fields
(`experimental=true`, `production_supported=false`, `source_flavor=pgrust`,
gate, `pgrc_archive_parts`/bytes/files, `checksum_verified`), `.pgrc`
expectation mismatch/malformed-name negatives, full stub pgrust target drill
with `pgrust-target`/`pg-checksums`/`pg_checksums --check` and cleanup, LSN +
generic target, checksum/row failures, deploy unit/env pgrust markers, and
W232 inherited-TLS-env gated pgrust drill checks (pgrust target process strips
`PGPASSWORD`/`PGPASSFILE`, no secret in output/report/history).
Live validation in disposable `postgres:18 --network none --user postgres`
arm64 (W199 pgrust 0.4-beta artifact, official PG18.7 `pg_basebackup`/
`pg_verifybackup`, OpenSSL 3.5.10) on a pgrust source with `archive_mode=on`
+ by-reference columnar (`pgrc_parts_in_wal=reference`,
`pgrc_archive_parts=on`, `pgrc_ref_min_bytes=1`) + shared passphrase file:
27 encrypted WAL/offsite entries (4 segments + 1 `.backup` + 22 `.pgrc`
parts, `pgrust-pgrc-parts` PASS), encrypted 24,852,512 B basebackup with
local/offsite-0444 immutable copies; `verify-only` PASS (age 12s/RPO 4s);
full T1/T2 PASS (markers `before_backup`/`before_target` only at T1 = 2,
T2 = 3; pgrcolumnar events 4000 with checksum
`c4f656c7b44cb47244c316e5a32f3dcd` at T1 and 5000 with
`06c0f02997ae4f777eed0bb440485268` at T2; items=20; promoted timeline 2;
stopped pgrust `pg_checksums --check` PASS; RTO 2s/2s, recovery 1s/2s);
reports/markdown/history mode 0600; history 10 lines (3 PASS/7 FAIL); failures
clean up (`temp_clean=true`). Negatives: no-gate exit 3; wrong passphrase;
corrupt/missing/tampered basebackup; tampered WAL manifest; missing marker;
timeout recovery — all rc1 except gated rc3. Secret sweep clean; no plaintext
basebackup/workdir. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`.

**Honest limits.** Native mode remains the supported PostgreSQL 18 encrypted
PITR path; gated `--mode pgrust` is small-scale arm64 single-container
experimental evidence only (`production_supported=false`, pgrust remains beta;
native PG18 remains production PITR path). Passphrase-only OpenSSL
AES-256-CBC + PBKDF2-HMAC-SHA256 with W226 encrypt-then-MAC HMAC-SHA256
authentication (W230 adds optional independent MAC key file/operator KMS/HSM
MAC-key hook and v3 manifests; no AEAD/GCM, no built-in external KMS/HSM
client, no automatic key rotation) and separate local mode-0444/append-only
immutable offsite dirs (not cloud object-lock/WORM or remote transport) remain. Both basebackup and
WAL use the same passphrase file (the helpers do not implement separate key
rotation); losing it makes backups unrecoverable. Reports/history are local
files; W235 live-fired the gated pgrust timer path in a disposable privileged
arm64 systemd container (not a real host/VM); no x86_64/hosted CI/large-scale
RTO-RPO SLA;
existing `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` remain
unchanged.


**W226 authenticated artifacts / W230 independent MAC key.** All three
encrypting paths now store `mac_alg`/`ciphertext_mac` (encrypt-then-MAC
HMAC-SHA256) and every verify/restore/fetch path recomputes it: logical `.meta`
(`restore_drill.sh`, `backup_cadence.sh`, `backup_logical.sh
--offsite-verify-immutable`, `rekey_backup_envelope.sh`), WAL archive
manifest/immutable (v2 derived; W230 v3 with `mac_key_source`/`mac_key_id`
for independent MAC keys), basebackup manifest/immutable (same), and this
cadence wrapper. With no separate MAC key the W226 derived-v2 construction is
unchanged; optional `--mac-key-file`/`--mac-kms-unwrap-command` (+
`--mac-kms-envelope-file`/`--mac-key-id`) selects the domain-separated W230 v3
construction, records/authenticates `mac_key_source`/`mac_key_id`, verifies
fail-closed on key/key-source/id mismatch, and is threaded through
`backup_cadence.sh`/`pitr_encrypted_cadence.sh` reports and history
(`mac_key_source`, `mac_key_id`, `authenticated`, `mac_alg`). Offline suites at
W230/W241: 70 `test_backup_encryption.sh`, 89 `test_backup_immutable_kms.sh`,
182 `test_wal_archive_crypt.sh` (W241 independent-MAC wrong-passphrase
fetch/verify + tampered v3 immutable manifest), 317 merged
`test_basebackup_crypt.sh` (W241 independent-MAC restore/fetch wrong
passphrase + env + tampered v3 immutable manifest), 341 merged
`test_pitr_encrypted_cadence.sh` (W241 env MAC verify-only/full drill +
restore_command propagation), 61 `test_backup_cadence.sh` (all PASS;
`bash -n`/`shellcheck` clean). Live validation in disposable
`postgres:18 --network none` arm64 (PG18.7/OpenSSL 3.5.10/Perl 5.40.1):
logical backup/restore/immutable verify + KMS MAC hook, WAL push/fetch/verify +
immutable v3 offsite, basebackup verify/restore, cadence verify-only with
`mac_key_source=independent`/`mac_key_id`/`authenticated=true` report/history,
20 fail-closed negatives and secret sweep PASS; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`.
Still AES-256-CBC/PBKDF2 (no AEAD/GCM), operator-supplied MAC key/KMS hook (no
built-in external KMS/HSM client), no automatic key rotation, local 0444 not
cloud WORM; prior gaps unchanged. Live validation
in disposable `postgres:18 --network none` (PG18.7/OpenSSL 3.5.10/Perl 5.40.1):
encrypted logical backup + immutable offsite verify + restore PASS; encrypted
WAL archive push/fetch + immutable offsite PASS; encrypted basebackup
verify/restore PASS; encrypted PITR to T1 (`before_backup,before_target`,
timeline 2) PASS; `pitr_encrypted_cadence.sh --verify-only` PASS with MAC
reported and tampered-MAC FAIL; 24 fail-closed negatives (flipped ciphertext
with updated sha256, tampered stored MAC, manifest sha256/key_id/encryption/
metadata, wrong passphrase, tampered immutable metadata) all rc1 with targets
absent; secret sweep PASS (evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`).

#### 5.1.4 Local encrypted basebackup/WAL retention pruning (`prune_backup_stores.sh`, W236)

`scripts/ops/prune_backup_stores.sh` safely prunes **local mutable** stores
created by `basebackup_crypt.sh` (label dirs with `basebackup.tar.enc` +
`basebackup-manifest.tsv` v2/v3) and `wal_archive_crypt.sh`
(`wal-archive-manifest.tsv` v2/v3 + `<name>.enc` objects). It makes no
database connection and accepts no passphrase/MAC key; it parses the strict
manifest schemas/fields and verifies every ciphertext SHA-256/byte size before
any mutation (run `basebackup_crypt.sh verify` and `wal_archive_crypt.sh
verify` with the passphrase/MAC key separately to authenticate HMAC MACs).

Always report-only first, then apply with the explicit destructive guard:

```bash
# Validate stores/manifests/ciphertext integrity and print the retention plan
# (default without --apply is dry-run/report-only; no stores are modified)
scripts/ops/prune_backup_stores.sh \
  --basebackup-dir /var/backups/pgrust/basebackups-enc \
  --wal-archive-dir /var/backups/pgrust/wal-archive-enc \
  --keep-last 14 --max-age-seconds 1209600 \
  --protect-label 20261225T020000Z \
  --wal-safety-margin-seconds 3600 \
  --dry-run --report-json /var/lib/pgrust-backup/prune-plan.json

# Explicit destructive apply (requires --confirm-retention; no guard = fail closed)
scripts/ops/prune_backup_stores.sh \
  --basebackup-dir /var/backups/pgrust/basebackups-enc \
  --wal-archive-dir /var/backups/pgrust/wal-archive-enc \
  --keep-last 14 --max-age-seconds 1209600 \
  --protect-labels /etc/pgrust/protected-backup-labels.txt \
  --apply --confirm-retention \
  --report-json /var/lib/pgrust-backup/prune-apply.json

# Authenticate MACs separately with the operator-held key material
scripts/ops/basebackup_crypt.sh verify --backup-dir /var/backups/pgrust/basebackups-enc --passphrase-file "$PASSPHRASE_FILE"
scripts/ops/wal_archive_crypt.sh verify --archive-dir /var/backups/pgrust/wal-archive-enc --passphrase-file "$PASSPHRASE_FILE"
```

Retention and restore-window rule:

- **Basebackups:** protect the newest `--keep-last N` labels by manifest
  `recorded_at_utc` (default 1; must be >= 1), plus every label named by
  repeatable `--protect-label LABEL` or `--protect-labels FILE` (one label per
  line, `#` comments/blank lines ignored). Labels outside the protected set
  are prune candidates; `--max-age-seconds S` additionally requires candidate
  age strictly greater than `S` (labels within `S` or future-dated are kept).
  The newest label is always protected.
- **WAL archive:** WAL pruning requires `--basebackup-dir` and at least one
  retained basebackup (WAL-only pruning is refused because no recovery window
  can be derived). Boundary =
  `min(oldest_retained_basebackup_recorded_at_utc - margin, --wal-protect-since-time)`,
  with `margin = --wal-safety-margin-seconds` (default 3600; must cover the
  longest basebackup duration plus archive latency; `0` is allowed only for
  controlled tests). WAL entries with
  `received_at_utc >= boundary` are kept. Timeline `*.history` files are
  always kept; the newest `*.backup` backup-history file (by
  `received_at_utc`) is always kept; a `*.pgrc` entry older than the boundary
  is kept when its 24-hex prefix names a kept WAL segment. Refuses to prune
  every WAL entry (fail closed instead of publishing an empty archive
  manifest).
- **Fail closed:** malformed/duplicate/unknown manifest records or fields,
  missing/extra/symlink entries, ciphertext SHA-256/byte mismatches, label
  directories not matching manifest labels, path traversal/invalid labels,
  leftover `.prune-quarantine.*`/temporary files, and reads of immutable
  stores abort before any mutation. Immutable/offsite manifests
  (`immutable-manifest.tsv`), mode-0444/read-only files, `--offsite-dir`,
  and `--offsite-prune`/`--offsite-immutable` are explicitly refused; local
  immutable/cloud WORM/object-store lifecycle/remote transport retention is
  operator-managed and never touched.
- **Apply ordering:** all validation happens first. Selected basebackup label
  directories and WAL objects are renamed atomically into a private
  `.prune-quarantine.XXXXXX` directory under the same store root, the WAL
  manifest is atomically replaced with kept records (preserving its v2/v3
  format), the store roots are fsynced, and only then is the quarantine
  deleted. Failures before commit roll back; failed quarantine deletion leaves
  a quarantine directory that fails closed on the next run for operator
  inspection.
- **Report and idempotency:** `--report-json FILE` is written atomically with
  mode 0600, schema `pgrust-backup-store-prune-report-v1`, mode/status,
  policy, per-item actions/reasons, counts, bytes, warnings and errors; it
  contains no secrets and must be outside the backup stores. Rerunning apply
  after a successful prune is idempotent (0 pruned, no manifest rewrite). A
  `--now-epoch`/`PRUNE_NOW_EPOCH` override is supported for deterministic
  automation/tests.

W236 validation (small disposable arm64 `postgres:18 --network none`,
PostgreSQL 18.7/OpenSSL 3.5.10/Perl 5.40.1): offline
`scripts/ops/test_prune_backup_stores.sh` **121 passed, 0 failed** (host and
container, `bash -n`/shellcheck clean). Live: 3 real encrypted basebackups
(b1/b2/b3; b1 also published to local immutable 0444 offsite with
`immutable-manifest.tsv`) plus real encrypted WAL archive (10 entries
offsite-immutable, local backup history/segments via `archive_command`,
offsite immutable companion): dry-run planned keep b2/b3 + keep 6 WAL/ prune 4
older-than-boundary entries; apply pruned b1 and 4 old WAL entries
(manifest rewritten to 6 entries, no quarantine/temp leftovers); retained
basebackup `verify` PASS, local+offsite immutable WAL `verify` PASS (offsite
hashes unchanged), restore of retained b2 + PITR through `wal_archive_crypt.sh
fetch` from the pruned local archive replayed to promoted timeline 2 with all
markers (`before_backup`..`after_b3`), explicit kept-WAL fetch/plaintext hash
PASS, secret sweep PASS; negatives (immutable offsite refusal, `--offsite-dir`,
WAL-only, tampered basebackup object/manifest, tampered WAL object/manifest,
no mutation) all failed closed. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`.

**Honest limits (W236):** no cloud WORM/object-store lifecycle/remote
transport, no automatic periodic schedule/timer firing (W238 adds the local
systemd timer below), no MAC-HMAC recomputation without key material
(structural + ciphertext integrity only; use the verify tools with keys), no
logical dump pruning here (`backup_logical.sh` owns local/offsite logical
retention), no immutable offsite retention/deletion, no x86_64/hosted CI or
multi-host validation; single-host arm64 live fixture only and prior gaps
unchanged.

**Scheduled operation (systemd, W238).** Hardened examples
`deploy/backup/pgrust-backup-prune.service` + `.timer` schedule local mutable
encrypted store pruning weekly (`OnCalendar=Sun *-*-* 05:15:00`,
`RandomizedDelaySec=15m`, `AccuracySec=1m`, `Persistent=true`), running
`scripts/ops/prune_backup_stores_systemd.sh` as `User=postgres` with
`ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true`,
`PrivateDevices=true`, `NoNewPrivileges=true`, empty capability sets,
`RestrictAddressFamilies=AF_UNIX` (no network), `UMask=0077`,
`StateDirectory=pgrust-backup` (`/var/lib/pgrust-backup`, mode 0700),
`EnvironmentFile=-/etc/pgrust/backup.env`, `TimeoutStartSec=2h`, and
`ReadWritePaths=/var/backups/pgrust/basebackup
/var/backups/pgrust/wal-archive-crypt /var/lib/pgrust-backup` (keep
`ReadWritePaths`/`RequiresMountsFor` aligned if stores are relocated). The
wrapper validates non-secret `PRUNE_*` env knobs and always execs
`prune_backup_stores.sh` with fixed `--apply --confirm-retention`; it uses no
eval/shell splitting and accepts no passphrase/MAC key/DB password.

Env contract (`/etc/pgrust/backup.env`, values are non-secret paths/options):

| Variable | Policy |
|---|---|
| `PRUNE_BASEBACKUP_DIR` | Required absolute path; empty/relative/control-char values fail closed (exit 2). Must be a local mutable encrypted basebackup store. |
| `PRUNE_WAL_ARCHIVE_DIR` | Optional absolute path; empty skips WAL pruning (basebackup-only), must differ from basebackup dir. |
| `PRUNE_KEEP_LAST` | Required integer >= 1; newest N basebackups always protected (unit/env example default 14). |
| `PRUNE_MAX_AGE_SECONDS` | Optional integer >= 0 age guard on prune candidates; empty = no age guard (example 1209600 = 14 days). |
| `PRUNE_WAL_SAFETY_MARGIN_SECONDS` | Optional integer >= 0 (wrapper default 3600; example 3600); keep >= longest basebackup+archive latency. |
| `PRUNE_PROTECT_LABEL` | Optional single valid backup label (`[A-Za-z0-9][A-Za-z0-9._-]{0,127}`). |
| `PRUNE_PROTECT_LABELS` | Optional absolute path to protected-labels file (one label per line, blank/# ignored). |
| `PRUNE_REPORT_JSON` | Required absolute file path outside the stores; atomic mode-0600 report (`pgrust-backup-store-prune-report-v1`). |
| `PRUNE_EXTRA_ARGS`, `PRUNE_NOW_EPOCH`, `PRUNE_OFFSITE_*`, `PRUNE_WAL_OFFSITE_*` | Unsupported; any non-empty value fails closed so a scheduled run can never bypass `--apply --confirm-retention`, change the clock, or pass immutable/offsite paths. Shared `BACKUP_OFFSITE_DIR`/`PITR_ENCRYPTED_OFFSITE_*` keys for other units are ignored. |

Failure policy: wrapper config errors exit 2 before invoking the prune tool;
prune validation/runtime errors (missing dir, immutable/offsite manifest,
0444/read-only object, tampered manifest/ciphertext, leftover quarantine,
WAL-only/unsafe policy) exit 1. With `Type=oneshot`, systemd marks the service
`ActiveState=failed`, `Result=exit-code`, `ExecMainStatus=2` or `1`; the timer
stays `ActiveState=active`, `SubState=waiting` and reschedules. No store
mutation occurs on any preflight failure; if the report path validated before
an immutable/tamper failure, `prune_backup_stores.sh` writes a mode-0600
`status=error` report. Investigate with `systemctl status
pgrust-backup-prune.service`, `journalctl -u pgrust-backup-prune.service -u
pgrust-backup-prune.timer`, fix env/store, then `systemctl reset-failed
pgrust-backup-prune.service` and rerun.

Manual dry-run first (never passes `--apply`; no server/mutation; report only
to explicit path):

```bash
# Use the same paths/policy configured in /etc/pgrust/backup.env.
runuser -u postgres -- /opt/pgrust/scripts/ops/prune_backup_stores.sh \
  --basebackup-dir /var/backups/pgrust/basebackup \
  --wal-archive-dir /var/backups/pgrust/wal-archive-crypt \
  --keep-last 14 --max-age-seconds 1209600 \
  --wal-safety-margin-seconds 3600 \
  --dry-run --report-json /var/lib/pgrust-backup/prune-plan.json
# Review the printed keep/prune plan and report before enabling/starting the timer.
```

Install / enable / inspect / rollback:

```bash
install -m 0644 deploy/backup/pgrust-backup-prune.service /etc/systemd/system/
install -m 0644 deploy/backup/pgrust-backup-prune.timer /etc/systemd/system/
install -m 0755 scripts/ops/prune_backup_stores_systemd.sh /opt/pgrust/scripts/ops/
install -m 0755 scripts/ops/prune_backup_stores.sh /opt/pgrust/scripts/ops/
install -d -m 0750 -o root -g postgres /etc/pgrust
install -m 0640 -o root -g postgres deploy/backup/pgrust-backup.env.example /etc/pgrust/backup.env
$EDITOR /etc/pgrust/backup.env   # set PRUNE_* policy and confirm store/report paths
systemd-analyze verify --man=false /etc/systemd/system/pgrust-backup-prune.service /etc/systemd/system/pgrust-backup-prune.timer
systemctl daemon-reload
systemctl enable --now pgrust-backup-prune.timer
systemctl list-timers pgrust-backup-prune.timer
systemctl show pgrust-backup-prune.timer -p ActiveState,SubState,NextElapseUSecRealtime,TimersCalendar,Persistent
# Optional manual apply now (same fixed flags as the timer unit):
systemctl start pgrust-backup-prune.service
journalctl -u pgrust-backup-prune.service -u pgrust-backup-prune.timer
# Rollback: stop future runs and remove/disable units. Disabling does not
# restore already-pruned local data; restore from immutable/offsite copies.
systemctl disable --now pgrust-backup-prune.timer
systemctl reset-failed pgrust-backup-prune.service
rm -f /etc/systemd/system/pgrust-backup-prune.service /etc/systemd/system/pgrust-backup-prune.timer
systemctl daemon-reload
```

Offline validation: `scripts/ops/test_prune_backup_systemd_units.sh` covers
unit syntax/required fields/hardening/ExecStart/env mapping, env-example
parsing, wrapper validation and fixed-flag/no-eval/no-secret behavior, positive
wrapper knob mapping on synthetic fixtures, and fail-closed negatives (unset/
relative/invalid knobs, unsupported extra args/offsite/immutable/now-epoch,
immutable/read-only/tampered stores with no mutation, report 0600/status
`error`). Host and container results: **206 passed (host, with shellcheck) /
205 passed (container, shellcheck skipped), 0 failed**; W236 suite still 121
passed. `bash -n`/shellcheck clean.

W238 live validation (disposable privileged arm64 `postgres:18` container
with real systemd 257 PID1, `is-system-running=running`, 0 failed units;
`/opt/pgrust/scripts/ops` + repo units verbatim, env example with only
container fixture retention policy overrides `PRUNE_KEEP_LAST=2`,
`PRUNE_MAX_AGE_SECONDS=0`, `PRUNE_WAL_SAFETY_MARGIN_SECONDS=5`; rapid-fire
container-only timer drop-in `OnActiveSec=2s`/`OnUnitActiveSec=15s`):
`systemd-analyze verify --man=false` PASS and `systemd-analyze calendar` OK;
3 real encrypted basebackups + 10 encrypted WAL entries with immutable 0444
offsite copies. Timer-triggered failure paths all failed closed with timer
staying `active/waiting`: unset `PRUNE_BASEBACKUP_DIR` (`ExecMainStatus=2`,
config error journal, no mutation/report), invalid `PRUNE_KEEP_LAST=abc`
(`ExecMainStatus=2`, no mutation/report), and immutable offsite basebackup
target (`ExecMainStatus=1`, `immutable/offsite manifest found` journal,
mode-0600 `status=error` report, local+offsite hashes unchanged). Valid
timer-triggered pass #1 exited 0 (`TriggeredBy=pgrust-backup-prune.timer`,
report mode 0600 `status=applied`, pruned b1 + 4 old WAL entries, no
quarantine/temp leftovers); automatic rerun #2 exited 0 idempotent
(`pruned=0`, report 0600); retained basebackups b2/b3 verify PASS, local +
immutable offsite WAL verify PASS, offsite hashes unchanged, restore retained
b2 + encrypted-WAL PITR through pruned archive to timeline 2 with all 4
markers PASS, kept-WAL fetch/plaintext SHA PASS, secret sweep PASS (host
evidence + service/timer journal 0 matches). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`.
**Honest limits (W238):** disposable privileged arm64 container/systemd 257
only, not a real host/VM or non-privileged systemd/AppArmor/SELinux host,
rapid-fire drop-in used only in the container; local mutable stores only (no
cloud WORM/object-store lifecycle/remote transport/immutable offsite retention
or automatic key rotation); timer schedules apply only, still requires
separate MAC verification with operator key material and existing
verify/cadence timers; single-host arm64 small fixture, no x86_64/hosted CI or
multi-host validation; no Rust/Cargo changes.

**W265 single-node systemd backup/restore + crash/restart drill (local
disposable container):** repo-only `scripts/ci/single_node_systemd_drill.sh`
installed the W264 Linux aarch64 tarball (`build 755441d`) with a W265
preflight overlay in a privileged arm64 Debian 13 container with real systemd
257.13 PID1 (`--network none`) and official PG18.7 tools, created heap (42
rows) + pgrcolumnar (1,000 rows) tables, took an unencrypted logical backup
with official PG18 `backup_logical.sh --encrypt none` (6,179 B, mode 0600,
sidecars verified), ran `restore_drill.sh --mode local` into disposable native
PG18 (`RESTORE_DRILL_OK`, tables=2, 3,871 ms), then measured systemd
`kill -9` crash restart (5,709 ms, `NRestarts=1`; post-backup row persisted)
and stop/start (39 ms + 224 ms to SQL-ready) before final stop and
`pg_checksums --check` (0 bad checksums/columnar). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`.
**Limits:** one local disposable container run only — the W264 tarball is a
pre-W265 payload (preflight was overlaid), restore targets native PG18
logical restore (not pgrust, no PITR/WAL archiving/encryption/offsite,
no cloud WORM/KMS, no production RPO/RTO claim), small synthetic fixture,
no power-loss/fsync, workload/soak, x86_64/hosted CI, or production-readiness
proof; keep native PG18 as source of truth.

### 5.2 Reference PITR drill (`pitr_drill.sh`)

`pitr_drill.sh` implements the **native PostgreSQL 18 reference drill** by
default (`--source-flavor native`). It either runs a fresh official PG18
`pg_basebackup -X stream -c fast` from the source, or copies an existing
plain-format base backup given with `--basebackup DIR`. It verifies the base
backup with `pg_verifybackup`, writes recovery settings (`recovery.signal`,
`restore_command` reading the local `--wal-archive` read-only,
`recovery_target_time` or `recovery_target_lsn`, `recovery_target_inclusive=on`,
`recovery_target_action='promote'`), starts a disposable PostgreSQL 18 server on
a private Unix socket (`listen_addresses=''`, default port `55433`, port `5432`
refused, trust auth for the local `postgres` user), waits for promotion
(`pg_is_in_recovery() = false`), verifies the requested tables/SQL, then stops
the server and removes its `mktemp` run directory unless `--keep` is given.

Required options:

- `--wal-archive DIR` — local directory containing archived WAL segments
  (read-only; must contain at least one `0000000*` file);
- exactly one of `--target-time TIME` or `--target-lsn LSN`;
- at least one `--verify-sql SQL` or `--table TABLE` (with optional
  `--expect-rows` / `--expect-checksum`).

Source connection options default to `--source-host localhost`,
`--source-port 5432`, `--source-user postgres`, `--source-db postgres` (also
honoring `PITR_SOURCE_HOST`, `PITR_SOURCE_PORT`, `PITR_SOURCE_USER`,
`PITR_SOURCE_DB`, and `PGHOST`/`PGPORT`/`PGUSER` where applicable). Use
`PGPASSFILE`, `PGPASSWORD`, or `--password-file` for credentials; the password
is never printed. `--verify-db NAME` selects the database verified in the
recovered cluster (default: same as `--source-db`). `--pg-bin DIR` / `PG_BIN`
must point at official PostgreSQL 18 tools (`pg_basebackup`, `pg_verifybackup`,
`psql`, and `postgres` for the native target).

Target flavor options:

- `--target-flavor native` (default) recovers into the official PostgreSQL 18
  disposable cluster; `postgres` and `psql` come from `--pg-bin`/`PG_BIN`.
- `--target-flavor pgrust --target-pg-bin DIR` is the experimental pgrust
  self-restore path. `DIR` must contain a pgrust `postgres` (its `--version`
  must report `pgrust` and PostgreSQL 18), optionally pgrust `psql` (otherwise
  `--pg-bin`'s `psql` is used), and a pgrust share tree at `DIR/share`
  (`postgres.bki` and `timezone/`) or via `--target-pgrust-sharedir DIR`,
  `PGRUST_PGSHAREDIR`, and `PGRUST_TZDIR`. This path requires
  `--experimental-pgrust` (otherwise exit 3) and prints a warning that it is
  not production evidence. The harness starts pgrust with
  `PGRUST_PGSHAREDIR`/`PGRUST_TZDIR`, `RUST_MIN_STACK=33554432` (unless already
  set), a 60 MB stack limit, and `-c io_method=sync -c max_stack_depth=60000`;
  it still uses official PostgreSQL 18 `pg_basebackup`/`pg_verifybackup` and
  the same `recovery.signal`/`restore_command`/target settings.

- `--offline` (W185 native, W190 experimental pgrust) requires
  `--basebackup DIR` and matching source/target flavors (native/native, or
  pgrust/pgrust only with `--experimental-pgrust` + `--target-pg-bin DIR`),
  and rejects source-querying/mutating options (`--after-backup-sql`,
  `--after-target-sql`, `--after-promote-sql`, `--concurrent-writer-sql`,
  `--long-transaction-sql`, `--source-guc`, `--relocate-tablespaces`,
  `--promote-archive`, `--switch-wal`). It skips the
  source connection entirely (useful when the primary is stopped/unavailable),
  keeps `max_*` settings from the base backup, and uses `pg_verifybackup -n`
  so base backups taken with `pg_basebackup -X none` can be restored from an
  external WAL archive. WAL archive integrity is validated by the caller
  (`pitr_cadence.sh`) and by recovery itself. The pgrust offline mode still
  needs official PG18 `pg_verifybackup`/`psql` (`--pg-bin`) for verification;
  `pg_basebackup` is not required in offline mode.

Dry-run and explicit-target drill examples:

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export PGPASSFILE=/etc/pgrust-backup/pgpass

scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" \
  --source-host db-primary.example.internal \
  --source-port 5432 \
  --source-user pgrust_backup \
  --source-db postgres \
  --wal-archive /srv/pgwal \
  --target-time '2026-12-22 12:00:00+00' \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table" \
  --dry-run

scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" \
  --source-host db-primary.example.internal \
  --source-port 5432 \
  --source-user pgrust_backup \
  --source-db postgres \
  --wal-archive /srv/pgwal \
  --target-time '2026-12-22 12:00:00+00' \
  --table public.my_table \
  --expect-rows public.my_table=42 \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"

# Reuse an existing verified plain-format base backup and target by LSN
scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" \
  --source-host db-primary.example.internal \
  --source-user pgrust_backup \
  --wal-archive /srv/pgwal \
  --basebackup /srv/basebackups/pg18-20261222T020000Z \
  --target-lsn 0/16B3748 \
  --verify-sql "SELECT count(*) = 42 FROM public.my_table"

# Experimental pgrust self-restore (pgrust source -> disposable pgrust target;
# official PG18 tools for pg_basebackup/pg_verifybackup, pgrust postgres for
# recovery). Not production evidence; requires --experimental-pgrust.
scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" \
  --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
  --target-pg-bin /opt/pgrust/bin \
  --source-host 127.0.0.1 --source-port 55453 \
  --source-user postgres --source-db postgres \
  --wal-archive /tmp/pgrust-pitr/wal \
  --after-backup-sql "INSERT INTO public.my_table VALUES (2, 'after-backup')" \
  --switch-wal --target-time now \
  --table public.my_table --expect-rows public.my_table=2 \
  --verify-sql "SELECT count(*) = 2 FROM public.my_table" \
  --port 55433
```

Target-time/target-LSN semantics and source mutations:

- `--target-time TIME` is an explicit timestamp understood by PostgreSQL
  recovery (for example `'2026-12-22 12:00:00+00'`). Recovery stops at the
  inclusive target; commits after it are not replayed. For a time target, the
  WAL archive must contain WAL past the target (or another record after it) so
  recovery can detect the stop point; for an LSN target, the archive must
  contain WAL through the target. Ensure archived WAL covers the target (use
  `--switch-wal` on an approved drill source after ensuring a post-target WAL
  record exists). `--target-lsn LSN` is a hexadecimal WAL LSN such as
  `0/16B3748`, mutually exclusive with `--target-time`.
- `--after-backup-sql SQL` (repeatable) runs SQL on the **source** after the
  base backup and before recovery to generate post-backup workload/WAL. It
  mutates the source and is skipped in `--dry-run`; use only on a test or
  explicitly approved drill source. Multi-statement SQL (for example
  `ALTER TABLE`/`CREATE TABLE` plus inserts) is allowed; `--source-db` selects
  the database that source SQL runs against and `--verify-db` selects a
  different database to verify in the recovered whole-cluster copy.
- `--source-guc NAME=VALUE` (repeatable; experimental, requires
  `--experimental-pgrust`) sets a source session GUC via `PGOPTIONS` for source
  `psql` sessions only (metadata, post-backup/post-target SQL, target clock
  and marker transaction; not `pg_basebackup`). Whitespace is rejected. Use
  it for experimental pgrust options such as
  `pgrust.pgrc_parts_in_wal=reference`, `pgrust.pgrc_archive_parts=on`, and
  `pgrust.pgrc_ref_min_bytes=1` to exercise columnar by-reference WAL/archive
  parts. `--dry-run` reports each setting and `PITR_DRILL_OK` includes
  `source_gucs=N`.
- `--relocate-tablespaces` queries source user tablespaces with a non-empty
  location and passes `pg_basebackup -T LOCATION=<run-dir>/tablespaces/<oid>`
  for each on a fresh base backup (rejected with `--basebackup`). This avoids
  stock `pg_basebackup` refusing an existing non-empty tablespace directory and
  keeps the restored tablespace copy under the disposable run directory, which
  cleanup removes. On the recovered target the `pg_tblspc/<oid>` symlink
  resolves to the mapped directory (`pg_tablespace_location()` reports it),
  while the `pg_tablespace` catalog still records the source location as in
  stock PostgreSQL base backups. `--dry-run` lists each mapping and
  `PITR_DRILL_OK` reports `tablespaces=N`.
- `--long-transaction-sql SQL` (repeatable; experimental, requires
  `--experimental-pgrust` and a fresh base backup, not `--basebackup`) opens a
  background source `psql` session over a FIFO with
  `application_name=pitr_drill_long_tx`, runs `BEGIN` plus the SQL statements
  before `pg_basebackup`, and waits for `pg_stat_activity` state
  `idle in transaction` at a marker query before starting the backup.
  `--long-transaction-outcome MODE` selects `abort` (default; roll back after
  verification so uncommitted rows/DDL must be absent after PITR),
  `commit-before-target` (commit after a fresh base backup/verify and before
  post-backup SQL/target capture, so changes must be present), or
  `commit-after-target` (commit after target capture, so changes must be
  excluded). Cleanup terminates the session and aborts any open transaction if
  the drill fails. `--dry-run` reports the planned statements/outcome and
  `PITR_DRILL_OK` reports `long_transaction_sql=N` and
  `long_transaction_outcome=MODE`.
- `--concurrent-writer-sql SQL` (repeatable; experimental, requires
  `--experimental-pgrust` and a fresh base backup, not `--basebackup`) runs SQL
  on the source in a background commit loop while `pg_basebackup` runs, then
  stops before `--after-backup-sql`. `--concurrent-writer-interval SECONDS`
  (default `0.02`) and `--concurrent-writer-max N` (default `200`) bound the
  loop. The drill fails if the writer errors or commits no iteration during
  the base backup. `--after-target-sql SQL` (repeatable; also experimental)
  runs after the recovery target is captured (for `--target-time now`, after
  the post-target marker transaction) so its rows must be excluded by recovery.
  Both mutate the source and are skipped in `--dry-run`.
- `--switch-wal` calls `pg_switch_wal()` on the source after the post-backup
  SQL and waits up to `--archive-wait SECONDS` (default 60) for the completed
  segment to appear in `--wal-archive`. It mutates the source (WAL switch).
- `--target-time now` captures the source clock after `--after-backup-sql`,
  requires `--switch-wal`, and writes a harmless post-target marker transaction
  (`BEGIN; SELECT txid_current(); COMMIT;`) on the source so recovery sees a
  record after the captured time and promotes at the target. This is convenient
  for an end-to-end test on a disposable source, but it also mutates the
  source; do not run it against a production primary without approval.
- `--target-timeline TIMELINE` (default PostgreSQL `latest`) sets
  `recovery_target_timeline` to `latest` or a positive numeric timeline ID;
  timeline history files are fetched from `--wal-archive` through
  `restore_command`. `--expect-timeline N` asserts that the promoted target
  reports numeric timeline N (`pg_walfile_name(pg_current_wal_lsn())`), checks
  the recovered `pg_wal/N.history` (and parent history for N > 2), and adds
  `timeline=N` to `PITR_DRILL_OK`.
- `--after-promote-sql SQL` (repeatable; experimental, requires
  `--experimental-pgrust`) runs SQL on the recovered disposable target after
  promotion and before verification (for writing new-timeline rows).
  `--promote-archive DIR` (experimental, requires `--experimental-pgrust`)
  requires an existing writable directory; the promoted disposable target runs
  with `archive_mode=on` and archives its timeline history file and new-timeline
  WAL into DIR. After `--after-promote-sql`, the drill captures `promoted_lsn`,
  writes a post-promotion marker transaction, switches WAL, waits for the
  promoted history file/segment(s), logs `captured promote target lsn as X/Y
  (promoted timeline N)`, and reports `promoted_lsn=X/Y` in `PITR_DRILL_OK`.
  `--wal-archive` stays read-only unless the caller explicitly passes the same
  directory as `--promote-archive`.

Example fresh-basebackup drill on a test/approved source with post-backup
workload and `--target-time now`:

```bash
scripts/ops/pitr_drill.sh \
  --pg-bin "$PG_BIN" \
  --source-host test-pg18.example.internal \
  --source-user pgrust_drill \
  --source-db postgres \
  --wal-archive /srv/pgwal-test \
  --after-backup-sql "INSERT INTO public.my_table VALUES (1, 'after-backup')" \
  --switch-wal \
  --target-time now \
  --table public.my_table \
  --expect-rows public.my_table=1 \
  --verify-sql "SELECT count(*) = 1 FROM public.my_table"
```

Use `--keep` to preserve the disposable PITR run directory and PostgreSQL logs
after shutdown for failure analysis. Without `--keep`, cleanup stops the
disposable server and removes its own `mktemp` directory. The WAL archive is
only read; the script never modifies it.

#### Repeatable experimental self-PITR harness (`self-pitr` mode)

`scripts/ci/live-pgrust-drills.sh` provides an explicit, repeatable harness mode
for the experimental pgrust-source -> pgrust-target path:

```bash
scripts/ci/live-pgrust-drills.sh \
  --bin-dir /path/to/pgrust/bin \
  --pg-bin /usr/lib/postgresql/18/bin \
  --modes self-pitr --experimental-pgrust-pitr \
  --timeout 60 \
  --report /tmp/pgrust-self-pitr-report.md \
  --json-report /tmp/pgrust-self-pitr-report.json
```

Gating and SKIP behavior:

- Without `--experimental-pgrust-pitr`, the mode invokes `pitr_drill.sh
  --source-flavor pgrust --target-flavor pgrust --target-pg-bin <bin-dir>`
  without the experimental flag, asserts the target gate exits `3`, and records
  an explicit `SKIP` (never PASS for the drill).
- With `--experimental-pgrust-pitr`, it requires official PG18 `pg_basebackup`,
  `pg_verifybackup`, and `psql` (from `--pg-bin`/`PG_BIN` or `initdb` on
  `PATH`). If those tools are unavailable, the step records `SKIP` with the
  exact reason rather than PASS. It uses the built artifact's
  `postgres`/`initdb`/`psql` and share tree for the disposable source and
  pgrust restore target.
- When available, the mode runs: (1) fresh basebackup + `--target-time now`
  with post-backup insert and verification; (2) reused basebackup +
  `--target-lsn`; (3) concurrent-writer-during-basebackup on a fresh basebackup
  (bounded writer loop inserts committed rows during `pg_basebackup`, then
  post-backup and post-target rows are checked for inclusion/exclusion); (4)
  a `pgrcolumnar` table with insert/update/delete, `pgrc_flush`,
  `pgrc_compact(..., 'concat')`, post-backup/post-target rows and PITR row/AM
  assertions; (5) a second database with schema/sequence, concurrent DDL
  during `pg_basebackup` and post-backup DDL/data (`CREATE TABLE`/`ALTER TABLE
  ADD COLUMN`/post-target exclusion); (6) `pgrcolumnar` by-reference
  `pgrc_archive_parts` PITR (`--source-guc` reference/on/min-bytes, post-backup
  insert+`pgrc_flush`, archived `.pgrc` parts fetched by `restore_command`,
  post-target row excluded); (7) a multi-promotion timeline-history scenario
  (`self_pitr_timeline`: base backup on timeline 1, recover and promote to
  timeline 2 with `--expect-timeline 2`, `--after-promote-sql`, and
  `--promote-archive` writing `00000002.history` + timeline-2 WAL, then restore
  from the same base backup + merged archive to `--target-lsn <promoted_lsn>`
  with `--target-timeline latest --expect-timeline 3`, verifying rows at both
  stages and parent/current history files); (8) an in-tree SQL-only extension
  scenario (`CREATE EXTENSION intagg`, aggregate/enum view, table data/DDL
  before and after backup, post-target row excluded, extension version and
  functions usable after restore); this default fast-profile build stages
  `intagg` without `module_pathname`/`LANGUAGE C`, while library-backed
  extensions such as `pgcrypto`, `hstore`, and `uuid-ossp` fail with
  `could not access file` because contrib runtime builtins are only compiled
  under the `full` feature build; (8b) a library-backed extension scenario
  (`CREATE EXTENSION pgcrypto/hstore/"uuid-ossp"`, table with `hstore`/`uuid`/
  `bytea` columns, custom SQL wrapper function, btree + GIN `hstore` indexes,
  post-backup row/index/table, post-target exclusion, recovered extension
  versions via `--verify-extension`, digest/hmac/AES decrypt/hstore operators/
  `uuid_generate_v5` checks). On a non-full artifact this scenario records an
  explicit SKIP detail with the exact `could not access file` error; pass
  `--require-library-extensions` (requires `--experimental-pgrust-pitr`) to
  make missing contrib runtime a hard FAIL (W153 wires the experimental
  workflow's artifact to `--features main_main/full` and passes this flag);
  (9) a large-object scenario
  (`lo_create`/`lo_put`/`lo_get`/`lo_from_bytea`, multi-page pre-backup bytes,
  post-backup append and new LO, post-target LO excluded, references table and
  `pg_largeobject_metadata` verified); (10) long-running transaction scenarios:
  uncommitted insert + DDL held open across `pg_basebackup`, target capture and
  recovery, rolled back after verification (uncommitted row/column/table
  absent); committed long transaction before target present (row + added
  column); committed long transaction after target excluded (row + created
  table); (11) a tablespace scenario (`CREATE TABLESPACE ... LOCATION` under
  the run dir, table and index in that tablespace, fresh `pg_basebackup` with
  `--relocate-tablespaces` mapping via `-T`, recovered rows and
  `pg_tblspc/<oid>` table/index filepaths, mapped `pg_tablespace_location`,
  post-target row excluded); (12) a missing-segment negative (removes the
  target WAL segment from a copied archive; recovery must fail, exit 1); (13)
  an early-target negative (`--target-time '2000-01-01 00:00:00+00'`; promotion
  alone is not success, so the strict row assertion must fail, exit 1); (14) a
  failing-archive negative (`archive_command=false`, `--archive-wait 2`; wait
  timeout exits 1); (15) a missing-archive-part negative (removes `.pgrc`
  parts from a copied archive; recovery must exit 1 with the fail-loud
  `FILE_REF ... is not available` error); (16) a corrupted-archive-part
  negative (garbage bytes in archived `.pgrc` parts; exit 1 with `does not
  hold the referenced bytes`); (17) truncated and garbage archived WAL segment
  negatives (exit 1 with wrong-size or invalid magic/FATAL); and (18) a
  missing-timeline-history negative (explicit `--target-timeline 2` without
  `00000002.history`; exit 1 with `recovery target timeline 2 does not exist`).
  Any unexpected success or wrong exit code is a FAIL.
- The mode is **experimental and not production evidence**. It is intentionally
  not wired into the weekly `live-smoke` workflow or PR mandatory gates (the
  `ubuntu-24.04` job does not install official PG18 tools); run it locally or
  in an explicit `postgres:18` container with a built artifact. Offline
  `scripts/ops/test_pitr_drill.sh` covers 79 option/validation/stub-failure
  cases including missing/empty archive validation, concurrent-writer,
  after-promote/promote-archive and source-GUC gating/validation, timeline
  validation/dry-run, extra-database/verify-db and post-backup DDL dry-run
  cases, `--relocate-tablespaces` conflict/dry-run mapping, long-transaction
  gating/outcome/conflict/dry-run validation, `--verify-extension`
  validation/dry-run cases, and unsupported flags. W116, W119, W126, W141,
  W143, W146, W149 and W153 live results are recorded in
  `docs/production/pitr-pgrust-live-results.md`.

### 5.3 pgrust-specific PITR path is gated

pgrust does not ship `pg_basebackup`, `pg_verifybackup`, or `pg_ctl`, and
pgrust-specific basebackup/PITR/self-restore is **not production-validated**.
Both the pgrust source and pgrust target paths are gated:

- `--source-flavor pgrust` without `--experimental-pgrust` exits with status
  `3` and explains the gate.
- `--target-flavor pgrust` without `--experimental-pgrust` also exits with
  status `3`; it additionally requires `--target-pg-bin DIR`.
- `--source-flavor pgrust --experimental-pgrust` is an explicit experimental
  acknowledgement. It uses official PostgreSQL 18 `pg_basebackup`,
  `pg_verifybackup`, and `psql` against the source; unless
  `--target-flavor pgrust` is also selected, it restores into a disposable
  **native PostgreSQL 18** target and warns that the path is not production
  evidence.
- `--target-flavor pgrust --experimental-pgrust --target-pg-bin DIR` runs the
  experimental pgrust self-restore: pgrust's own `postgres` recovers the
  disposable copy using the archived WAL. W111 passed one Linux arm64
  fast-profile artifact drill with a small table to `--target-time now` and
  `--target-lsn` (fresh and reused base backup), plus a corrupted-archive
  negative test; W116 added the repeatable `live-pgrust-drills.sh --modes
  self-pitr --experimental-pgrust-pitr` harness mode and passed it live on
  another Linux arm64 fast-profile artifact (W109), including `--target-time
  now`, reused-basebackup `--target-lsn`, and archive-failure/missing-segment/
  early-target negatives (exit 1 as expected); W119 added concurrent-writer
  during fresh `pg_basebackup` and `pgrcolumnar` DML/flush/concat-compaction
  PITR scenarios and passed them live on the same W109 artifact; W126 added
  extra-database/schema/sequence + concurrent/post-backup DDL and
  `pgrcolumnar` by-reference `pgrc_archive_parts` PITR with a missing-archive-
  part negative, live-passing on the same artifact; W141 added multi-promotion
  timeline history (timeline 1 -> 2 -> 3 with archived `00000002.history` and
  timeline-2 WAL recovered from the timeline-1 base backup) plus corrupted
  `.pgrc` archive-part, truncated/garbage WAL-segment, and missing-timeline-
  history negatives, live-passing on the same artifact (no pgrust Rust change
  needed); W143 added in-tree SQL-only extension `intagg` create/use, large
  objects (`lo_*`), long-running transactions (abort/commit-before-target/
  commit-after-target via `--long-transaction-sql`/`--long-transaction-outcome`),
  and tablespace relocation via `--relocate-tablespaces`, live-passing on a
  fresh W143 fast-profile artifact (again no pgrust Rust change needed); W146
  added library-backed extension PITR (`pgcrypto` 1.4, `hstore` 1.8,
  `uuid-ossp` 1.1) with `--verify-extension` and
  `--require-library-extensions`, live-passing on a fresh
  `--features main_main/full` fast-profile artifact (79 offline cases; no
  pgrust Rust fix needed). W146 also found the documented WALGEN
  missing-generation check unwired at that time; W149 wired the publish
  producer (`XLOG_SMGR_TABLE_DIR_GEN` + `WALGEN`) and catalog loader, and
  live-validated preserve/rebuild plus removed/truncated/missing-generation/
  removed-part negatives on a fresh fast-profile artifact; W152 added the
  repeatable `scripts/replication/walgen_lifecycle_drill.sh` and live-validated
  WALGEN across multi-table DDL/TRUNCATE/rewrite/reclaim/drop, clean+SIGQUIT
  crash recovery, hot-standby streaming/failover, and four WALGEN recovery
  negatives; W153 reran the full-feature library-extension self-PITR with
  `--require-library-extensions` on a fresh current `main_main/full` artifact
  built from W149+ code (WALGEN stamps present in source/basebackups and
  columnar PITR recovered them) and wired the experimental workflow to
  build/use that full-feature artifact with the fail-closed flag (still
  experimental, not production PITR; W152 fsync/power-loss fault injection
  remains open). See
  `docs/production/pitr-pgrust-live-results.md`. These are experimental
  small-scale results, not production PITR evidence.
- If the source reports a pgrust server version while `--source-flavor native`
  is selected, the script refuses to proceed. Point at a native PostgreSQL 18
  source for the reference drill, or use the explicitly gated experimental
  mode for a compatibility cross-check.
- The reference drill checks that the source reports PostgreSQL 18 compatibility
  and `wal_level` is `replica` or `logical`; if `archive_mode` is not `on` or
  `always`, it warns but still requires the supplied `--wal-archive` to contain
  WAL segments.

For the current wedge (pgrust as read-only analytical replica/query engine with
native PostgreSQL 18 as source of truth), run PITR drills against the native
PostgreSQL 18 primary. Do not claim production pgrust PITR or self-restore
capability based on the experimental cross-check/self-restore drills; larger
scale, other/`shared_preload_libraries` extensions (for example `pg_cron`/
`pg_stat_statements`), high-volume/MVCC/columnar workloads, WALGEN
hot-standby/streaming-failover/multi-table/DDL/power-loss/scale validation,
fsync/power loss, offsite/encryption, archive retention/backlog monitoring,
supported native tooling, and hosted CI execution (Actions disabled; local
workflow validation only) remain open. The `self-pitr` harness mode
covers small-table heap time/LSN, a small concurrent-writer window, a small
`pgrcolumnar` DML/flush/compaction table, a small extra database with
schema/sequence and DDL during/after backup, a small `pgrcolumnar` by-reference
`pgrc_archive_parts` table, a small two-promotion timeline-history chain
(timeline 1 -> 2 -> 3), a small SQL-only extension (`intagg`), library-backed
extensions (`pgcrypto`/`hstore`/`uuid-ossp` on full-feature builds; skipped
explicitly or failed with `--require-library-extensions` otherwise), large
objects, three bounded long-running-transaction outcomes, a single relocated
tablespace, and the archive-failure/missing-segment/early-target/
missing-archive-part/corrupted-archive-part/truncated-segment/garbage-segment/
missing-timeline-history negatives.

### 5.4 Production PITR recovery outline

`pitr_drill.sh` restores into a disposable cluster and is not a production
failover tool. For a real production recovery, use the same principles with
change approval and a new target data directory; never overwrite the failed
primary's data directory or the only copy of a backup:

1. **Contain and preserve:** stop/fence writes to the failed primary if it is
   still reachable; do not delete its data directory, WAL, or logs. Record the
   incident time, last known good time/LSN, and the recovery decision owner.
2. **Choose the target:** pick a timestamp or LSN before the logical error (for
   example before a bad migration/DELETE) or the latest recoverable point for
   storage loss. Use logs/audit records to bound the bad transaction; remember
   recovery target is inclusive, so choose a target strictly before the
   unwanted transaction unless you intend to include it.
3. **Restore a base backup:** copy the newest verified base backup (and confirm
   `pg_verifybackup` on the copy) into a new data directory owned by the
   PostgreSQL OS user with mode `0700`. Keep the original base backup
   unchanged.
4. **Configure recovery:** create `recovery.signal`; set `restore_command` to
   read from the WAL archive (read-only copy), set `recovery_target_time` or
   `recovery_target_lsn`, set `recovery_target_action = 'promote'` (or `pause`
   if you need to inspect before promotion), and set `archive_mode = off` or
   point `archive_command` at a new archive so the recovered instance cannot
   overwrite the original archive. Ensure `listen_addresses`/port/socket settings
   do not conflict with the failed or existing server.
5. **Recover and verify:** start the official PostgreSQL 18 server, monitor logs
   until recovery reaches the target and promotes (`pg_is_in_recovery() = false`
   if using `promote`; if using `pause`, call `pg_wal_replay_resume()` only after
   review), then run table counts, checksums, `--verify-sql`-style assertions,
   application smoke tests, and timeline/WAL checks. Validate before redirecting
   clients.
6. **Cut over and re-establish backups:** redirect clients only after
   verification passes; take a fresh base backup and confirm WAL archiving works
   on the new timeline before retiring the old failed instance. Record actual
   RPO/RTO and preserve evidence.

If the incident is confined to the pgrust analytical replica while native
PostgreSQL 18 remains healthy, do not promote pgrust to primary: continue
serving from the native PostgreSQL 18 source of truth, preserve pgrust
logs/data for diagnosis, and rebuild the pgrust replica from a validated backup
or base backup after the fault is understood.

### 5.5 Scheduled PITR/WAL-archive cadence (`pitr_cadence.sh`, W185)

`scripts/ops/pitr_cadence.sh` turns the manual PITR drill into a schedulable,
fail-closed WAL-archive/basebackup cadence check with recorded RTO/RPO. It is
read-only with respect to source, basebackup, and WAL archive inputs, and runs
the disposable restore using `pitr_drill.sh --offline` (no source connection).
Typical runs:

- **Daily/weekly verify-only** (`--verify-only`): discover and verify the
  newest basebackup set, verify its manifest/label/WAL-Ranges and age, validate
  WAL archive naming/continuity/timeline/segments/freshness, and append a
  JSONL record without restoring.
- **Scheduled full recorded PITR drill** (default): verify as above, then
  restore the newest basebackup + WAL archive into a disposable official
  PostgreSQL 18 target on a private Unix socket (`--port` default 55434,
  `listen_addresses=''`), verify explicit assertions, measure wall-clock RTO,
  verify the disposable temp directory was removed, and append reports/
  history.

Core options (`scripts/ops/pitr_cadence.sh --help` has the full list):

| Option | Meaning |
|---|---|
| `--backup-dir DIR` | Directory containing one or more `pg_basebackup` sets (a set is a directory with `backup_manifest`, selected by newest manifest mtime; plain-format dirs preferred; simple tar format `base.tar[.gz]`/`pg_wal.tar` supported; tar sets with tablespace tars are rejected closed). May point directly at one set. Also `PITR_CADENCE_BACKUP_DIR`. |
| `--wal-archive-dir DIR` / `--archive-dir DIR` | Required, repeatable (or `PITR_CADENCE_WAL_ARCHIVE_DIR`). Each directory must exist/readable; multiple directories are validated as a union and read-only staged into the private work dir for the drill. Duplicate conflicting segments fail; identical duplicates warn. |
| `--max-age-seconds N`, `--max-rpo-seconds N` | Fail-closed basebackup age (from `backup_label` `START TIME`, or manifest mtime for tar sets) and archive freshness (newest WAL segment mtime) thresholds; default `86400` seconds each. Future timestamps fail closed. |
| `--max-rto-seconds N` | Optional fail-closed wall-clock drill RTO budget (RTO is always recorded). |
| `--verify-only`, `--check`/`--dry-run` | Skip the restore; validate options/artifacts/archive/tools only, print the plan, and write no work dir/reports/history. |
| `--target-time TIME`, `--target-lsn LSN`, `--recovery-target V`, `--recovery-target-time`, `--recovery-target-lsn` | Passed to `pitr_drill.sh` (mutually exclusive time/LSN). `--target-time now` is rejected because cadence must not mutate the source. If neither target is given, the default is the latest-archived-WAL heuristic: newest archived segment mtime + 1s (capped at now), reported as `target_mode=latest`; supply an explicit marker-bounded target time for deterministic RPO/state checks. |
| `--target-timeline T`, `--expect-timeline N` | Passed through to `pitr_drill.sh` (recovery target timeline and promoted timeline assertion). |
| `--table`, `--expect-rows T=N`, `--expect-checksum T=MD5`, `--verify-sql SQL` | Repeatable assertions on the recovered target. `--expect-rows`/`--expect-checksum` imply the table; if none are given `verification_mode=generic` runs a PG18 catalog reachability check (production schedules should supply explicit SQL/row assertions). |
| `--pg-bin DIR` | Official PostgreSQL 18 tool directory (`pg_verifybackup`, `pg_waldump`, `pg_basebackup`, `psql`, `postgres`), or `PG_BIN`/`PATH`; major 18 enforced. |
| `--port`, `--timeout`, `--archive-wait` | Disposable target port (default 55434; 5432 refused), readiness timeout, archive wait. |
| `--max-wal-scan N`, `--wal-segment-size N` | Optional bounded `pg_waldump` decode sample (default `0` = decode all; newest always decoded; filename/continuity/history always checked for every entry); WAL segment size for LSN mapping (default 16777216, must divide 4GB). |
| `--work-dir DIR`, `--keep-work` | Explicit empty/new work dir (kept for inspection) or auto-created private temp dir removed unless `--keep-work`; holds drill log, tar extraction, and multi-archive staging. Disposable target temp lives under `<work>/tmp` and must be empty after the drill (`drill.temp_clean`). |
| `--report-json FILE`, `--report-markdown FILE`/`--output FILE`, `--history-file FILE`/`--history FILE` | Atomic mode-0600 JSON report, Markdown summary, and append-only fsynced JSONL history (created mode 0600; existing lines preserved, missing trailing newline tolerated; PASS and FAIL records both appended). |
| `--now-epoch E` | Deterministic verification/replay/test clock override (`PITR_CADENCE_NOW_EPOCH`). |
| `--mode native` (default) / `--mode pgrust` | `native`: supported official PostgreSQL 18 cadence. `pgrust` (W190): gated experimental self-PITR cadence; requires `--experimental-pgrust-pitr` (otherwise exit 3) and `--pgrust-bin DIR`; never production evidence. The gate flag, `--pgrust-bin`, `--pgrust-sharedir` and `--require-library-extensions` are rejected with `--mode native` (usage error). |

**Basebackup validation rules (fail closed).** Newest set discovery requires a
readable regular `backup_manifest` and a supported format (plain
`PG_VERSION`+`backup_label`, or simple tar `base.tar[.gz]`). Manifest is
verified with official `pg_verifybackup -n -m backup_manifest DIR` (with `-F t`
for tar), or, when `pg_verifybackup` is unavailable and `python3` exists, by a
built-in helper that verifies `Manifest-Checksum` (SHA-256 over the manifest
prefix before the checksum field), every `Files` entry path/size/CRC32C or
SHA-224/256/384/512 checksum, rejects missing/unlisted extra plain files and
symlinks, and verifies tar member sizes/checksums. Plain `backup_label` must
provide parseable `START WAL LOCATION` (LSN + 24-hex file), `START TIME`
(backup age anchor), and `START TIMELINE`; `backup_manifest` `WAL-Ranges`
entries must parse and their start/end segments must be present in the archive.
Tampered/missing basebackup files, bad manifest checksum/JSON, missing
WAL-Ranges, stale/future backup age, and missing archive start segment fail.

**WAL archive validation rules (fail closed).** Allowed archive entries are
exact uppercase 24-hex segment names (`TTTTTTTTLLLLLLLLSSSSSSSS`),
`<8-hex>.history` (timeline >= 2, non-empty tab-separated lines with valid
parent timeline < current timeline and switch LSN), and
`<24-hex>[.<8-hex>].backup` labels; an `archive_status/` directory is ignored.
Symlinks, `.partial`/temp files, zero-length segments, unrecognized files,
unreadable entries, and conflicting duplicate segments across archive dirs
fail. Every segment (or first `--max-wal-scan` plus newest when bounded) is
decoded with official `pg_waldump -p <dir> -q <segment>`; corrupt/truncated/
bad-magic segments fail. Segments must be contiguous (no missing segment gap)
per timeline; every timeline `2..max_timeline` seen in segments/history needs
its `<8-hex>.history` file (missing/malformed timeline history fails closed).
Newest segment mtime (freshness/RPO) older than `--max-rpo-seconds` or in the
future fails. Reports record segment count/bytes, oldest/newest segment names
and mtimes, per-timeline first/last/count, history/backup-label lists, aggregate
SHA-256 of sorted `name sha256` lines (`segments_sha256`), and scan counts.

**Recorded drill.** Full mode requires `pitr_drill.sh` and the PG18 drill
tools, creates a private work dir, extracts a tar set (rejecting tablespace
tars) and stages a union archive if multiple archive dirs were given, then
invokes `pitr_drill.sh --offline --basebackup ... --wal-archive ... --port ...
--timeout ... [--target-time|--target-lsn] [--target-timeline] [...assertions]`
with `TMPDIR=<work>/tmp`. Source is not needed and never modified. `pitr_drill`
copies the basebackup into its own disposable run dir, verifies it
(`pg_verifybackup -n` in offline mode), recovers to the target on a private
Unix socket (`listen_addresses=''`, trust auth local `postgres`), asserts
tables/rows/checksums/SQL, promotes, reports `PITR_DRILL_OK`/timeline/
`recovery_seconds`, and removes its run dir. Cadence requires exit 0 **and**
the `PITR_DRILL_OK` marker, measures wall-clock `drill.rto_seconds` around the
whole invocation (and preserves `drill.recovery_seconds`), requires
`drill.temp_clean=true` (no leftover under `<work>/tmp`), and enforces
`--max-rto-seconds` when set. In the W185 live drill the restored marker table
had exactly the rows committed before the target time (`before_backup`,
`before_target`) and excluded rows committed after it (`after_target`,
`post_switch_1`, `post_switch_2`); an earlier target time restored only
`before_backup`.

**Report/history schemas.** JSON reports use
`schema: "pgrust-pitr-cadence-report-v1"` with `generated_at_utc/epoch`,
`status`, `exit_code`, `mode` (`full|verify-only|dry-run`), `verify_only`,
`basebackup` (`discovered`, `dir`, `format`, `manifest_path`,
`manifest_verified`, `manifest_verified_by`, `age_seconds`, `max_age_seconds`,
`stale`, `future`, `age_ok`, `start_time_utc/epoch`, `start_wal_lsn`,
`start_wal_file`, `start_timeline`, `wal_range_count`, `wal_ranges`),
`wal_archive` (`dirs`, `segment_count`, `segment_bytes`, `oldest_segment`,
`newest_segment`, `oldest/newest_mtime_utc/epoch`, `archive_age_seconds`,
`rpo_seconds`, `max_rpo_seconds`, `stale`, `future`, `rpo_ok`,
`history_files`, `backup_label_files`, `timelines`, `segments_sha256`,
`wal_scan`), `drill` (`requested`, `performed`, `skipped_reason`,
`target_mode`, `target_time`, `target_lsn`, `target_timeline`,
`expect_timeline`, `verification_mode`, `tables`, `verify_sql_count`,
`exit_code`, `verified`, `rto_seconds`, `recovery_seconds`,
`max_rto_seconds`, `rto_ok`, `temp_clean`, `error`, `log`), `checks`,
`warnings`, `errors`, and `reports`. History lines use
`schema: "pgrust-pitr-cadence-history-v1"` with recorded-at, status/exit,
mode, basebackup dir/format/manifest verifier/age, RPO/archive age/counts/
bytes/oldest/newest, scan count, drill requested/performed/verified/target
mode/RTO/recovery/RTO budget/temp clean, and warning/error counts. No secrets
or passwords are accepted, logged, or written (native offline drill needs no
DB credentials). Reports/history are local files; ship them to central
logging/alerting and alert on non-zero exit or stale/failed records.

**Scheduled operation (systemd).** New hardened examples
`deploy/backup/pgrust-pitr-verify.service` + `.timer` run daily
`OnCalendar=*-*-* 03:40:00` with `Persistent=true`, `User=postgres`,
`Group=postgres`, `ProtectSystem=strict`, `ProtectHome=true`,
`PrivateTmp=true`, `PrivateDevices=true`, `NoNewPrivileges=true`, empty
capability sets, `UMask=0077`, `ReadWritePaths=/var/lib/pgrust-backup` (backup
and WAL archive inputs remain read-only), and
`EnvironmentFile=-/etc/pgrust/backup.env` with non-secret
`PITR_CADENCE_BACKUP_DIR`/`PITR_CADENCE_WAL_ARCHIVE_DIR` pointers and optional
`PITR_CADENCE_ARGS` assertions. `systemd-analyze verify` passed with no
warnings in a disposable Debian bookworm container (systemd 252.39) alongside
the W182 units; units were not installed/enabled and timer firing was not
waited on. See `deploy/backup/pgrust-backup.env.example` for variables
(`PITR_CADENCE_MAX_AGE_SECONDS`, `PITR_CADENCE_MAX_RPO_SECONDS`,
`PITR_CADENCE_MAX_RTO_SECONDS`, `PITR_CADENCE_PORT`, `PITR_CADENCE_ARGS`).
The encrypted companion `deploy/backup/pgrust-pitr-encrypted-verify.service` +
`.timer` (`PITR_ENCRYPTED_*`, §5.1.3) runs the same cadence pattern over the
W210/W214 encrypted artifacts and offsites.

**Cron example (if systemd timers are not used).** As the `postgres` user,
with backup/archive paths and non-secret assertions in environment or wrapper
(never credentials in argv; native offline drill needs none):

```cron
# Daily 03:40 PITR basebackup/WAL-archive cadence + recorded offline PITR drill
40 3 * * * umask 077; PITR_CADENCE_BACKUP_DIR=/var/backups/pgrust/basebackups PITR_CADENCE_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive /opt/pgrust/scripts/ops/pitr_cadence.sh --pg-bin /usr/lib/postgresql/18/bin --table public.marker --expect-rows public.marker=2 --verify-sql "SELECT count(*) = 2 FROM public.marker" --report-json /var/lib/pgrust-backup/pitr-latest.json --report-markdown /var/lib/pgrust-backup/pitr-latest.md --history-file /var/lib/pgrust-backup/pitr-cadence-history.jsonl >>/var/lib/pgrust-backup/pitr-cadence.log 2>&1
```

**Retention and failure handling.** WAL archive retention (local and offsite)
is an operator responsibility: the archive must retain every segment from the
newest basebackup's `START WAL LOCATION` through the recovery target/latest
archived WAL; pruning an older required segment makes cadence fail closed, and
retention/offsite copying of basebackups/WAL is not automated here. For local
mutable encrypted basebackup/WAL stores, W236 `prune_backup_stores.sh` provides
a validated `--dry-run`/`--check` + `--apply --confirm-retention` prune with
the restore-window rule in §5.1.4 and explicit refusal of immutable/offsite
stores; W238 adds the hardened `pgrust-backup-prune.service`/`.timer`
(`scripts/ops/prune_backup_stores_systemd.sh`, `PRUNE_*` env knobs) to
schedule that local-mutable prune weekly with fixed destructive flags and
fail-closed config/offsite guards (see §5.1.4). Immutable offsite retention,
cloud WORM lifecycle, and remote transport remain operator-managed/open. Keep
basebackups + archive on separate storage from the primary, copy them offsite
with integrity verification, and encrypt at rest/in transit separately. A
non-zero cadence exit means the newest backup/archive chain is not currently
proven recoverable; alert and investigate the `errors`/`checks` detail before
relying on it.

Example commands:

```bash
export PG_BIN=/usr/lib/postgresql/18/bin
export PITR_CADENCE_BACKUP_DIR=/var/backups/pgrust/basebackups
export PITR_CADENCE_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive

# Plan/verify artifacts and archive without restoring or writing reports
scripts/ops/pitr_cadence.sh --verify-only --check

# Verify-only cadence record (no restore)
scripts/ops/pitr_cadence.sh --verify-only --max-age-seconds 90000   --max-rpo-seconds 90000 --table public.marker --expect-rows public.marker=2   --report-json /var/lib/pgrust-backup/pitr-verify-only.json   --report-markdown /var/lib/pgrust-backup/pitr-verify-only.md   --history-file /var/lib/pgrust-backup/pitr-cadence-history.jsonl

# Recorded full PITR drill to an explicit marker-bounded target time
scripts/ops/pitr_cadence.sh   --pg-bin "$PG_BIN" --target-time "2026-12-24 12:00:00+00"   --table public.marker --expect-rows public.marker=2   --verify-sql "SELECT count(*) = 1 FROM public.marker WHERE note = 'before_target'"   --verify-sql "SELECT count(*) = 0 FROM public.marker WHERE note = 'after_target'"   --max-rto-seconds 3600   --report-json /var/lib/pgrust-backup/pitr-latest.json   --report-markdown /var/lib/pgrust-backup/pitr-latest.md   --history-file /var/lib/pgrust-backup/pitr-cadence-history.jsonl
```

**W185 validation scope and limitations.** Offline
`scripts/ops/test_pitr_cadence.sh` passed 100/100 cases (bash 3.2/shellcheck
clean; wired into `verify-all.sh --lane script-dry-runs`): args/dry-run,
discovery/tar/plain, official-stub and built-in manifest checksum/tamper/
missing/extra/malformed negatives, stale/future ages, WAL zero/corrupt/
truncated/partial/unrecognized/symlink/gap/missing-start/range/multi-dir/
duplicate/timeline-history/missing-tool negatives, full drill orchestration
(tar, latest/LSN target, table/checksum/SQL assertions, failures, RTO budget,
temp leak, work-dir cleanup), and report/history schema/append/0600
preservation. Live validation in disposable `postgres:18 --network none`
(non-root `postgres`, official PG18.7) with a real `pg_basebackup -X none`
and `archive_command` WAL archive from a stopped source: 6 segments/96 MB
archive plus `.backup` label, verify-only PASS, full PITR drill PASS with
explicit marker table assertions (RTO 2 s, recovery 2 s), early-target PITR
PASS (RTO 2 s/recovery 2 s, only `before_backup` row present), and 15/15
fail-closed negatives (tampered/missing basebackup file, missing manifest,
missing/zero/truncated/corrupt/partial/unexpected/conflicting archive
entries, missing timeline history, missing archive dir, unreachable future
target, wrong early-target assertion, usage error); history preserved a
pre-existing line plus PASS/FAIL records at mode 0600. These are tiny
single-host observation numbers, not production RTO/RPO SLAs. Native PG18
only for the W185 scope above; no external
immutable offsite/object-lock transport, HSM/KMS archive/basebackup
encryption, production-scale/large-archive timing, multi-host/hosted CI, or
timer firing validation is claimed.

**Gated experimental pgrust self-PITR cadence (W190).**
`pitr_cadence.sh --mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR`
adds an explicitly gated self-PITR cadence on top of the native path; it is
**experimental and never production PITR evidence** (reports/history carry
`experimental=true`, `production_supported=false`, `flavor`/`cadence_mode`/
`requested_mode=pgrust`, and a `gate` object; `--mode pgrust` without the
flag exits 3 with refusal guidance, and the gate/`--pgrust-bin`/
`--pgrust-sharedir`/`--require-library-extensions` options are usage errors
with `--mode native`). In pgrust mode the artifact is validated fail-closed
(executable `postgres`/`psql` reporting pgrust + PostgreSQL 18, share tree
with `postgres.bki`/`timezone/` from `--pgrust-sharedir`,
`PGRUST_PGSHAREDIR`, or `<pgrust-bin>/share`; `--require-library-extensions`
additionally requires `pgcrypto`/`hstore`/`uuid-ossp` controls, recorded in
`pgrust.library_extensions` — a share check, not a runtime load test). The
basebackup must be plain-format; WALGEN stamps are scanned in every
`pgrc_*` directory (`manifest-<gen>.pgrcm` PRCM header gen/format/stamped
bit vs filename, `WALGEN.tmp`/symlink refusal, `pgrc-walgen 1` stamp =
1-2 positive `<gen> <publisher>` entries with base < latest, latest entry
matching a manifest header, stamped dir missing its stamp refused) and at
least one stamp is required. Archived `.pgrc` by-reference parts
(`<24hex>.<8hex>.pgrc`) are structurally validated (`PGRC2FMT`/`PRC2`
96-byte footer bounds), hashed, deduplicated across archive dirs, and their
segment prefix must be archived; zero parts (inline mode) is a recorded
pass. `pgrust.*` report/history fields record artifact/share/version,
WALGEN counts/files/SHA-256 and `.pgrc` counts/bytes/SHA-256. Full drills
invoke `pitr_drill.sh --offline --experimental-pgrust --source-flavor pgrust
--target-flavor pgrust --target-pg-bin <pgrust-bin> --target-pgrust-sharedir
<share>` and require the `PITR_DRILL_OK ... offline=1` marker plus no
WALGEN loader refusal (`missing_generation`/corrupt/stale/mismatch) in the
drill log; official PG18 `pg_verifybackup`/`psql`/`pg_waldump` are still
required (native `pg_basebackup`/`postgres` are not). Example:

```bash
scripts/ops/pitr_cadence.sh --mode pgrust --experimental-pgrust-pitr \
  --pgrust-bin /artifacts/pgrust/bin --pg-bin /usr/lib/postgresql/18/bin \
  --backup-dir /var/backups/pgrust/basebackups \
  --wal-archive-dir /var/backups/pgrust/wal-archive \
  --require-library-extensions --target-time "2026-12-24 12:00:00+00" \
  --table public.marker --expect-rows public.marker=2 \
  --report-json /var/lib/pgrust-backup/pitr-pgrust.json \
  --history-file /var/lib/pgrust-backup/pitr-cadence-history.jsonl
```

W190 validation: offline `test_pitr_cadence.sh` 130 cases and
`test_pitr_drill.sh` 89 cases pass (bash/shellcheck clean), covering the
gate (exit 3), artifact/share/library-extension mismatches, WALGEN
missing/corrupt/mismatch/tmp/manifest-magic negatives, `.pgrc`
badmagic/truncated/missing-segment negatives, tar-basebackup rejection,
and stubbed full offline self-restore (time + LSN targets, wrong-assertion
FAIL report/history). Live validation in disposable `postgres:18
--network none` (non-root `postgres`, official PG18.7 + W168 arm64
`main_main/full` pgrust artifact) used a pgrust source with ordinary
`public.marker` and `pgrcolumnar` `public.events` (+`pgrc_flush`), official
`pg_basebackup -X none` (one WALGEN stamp `2 756 / 3 756` in
`base/5/pgrc_16393`, `manifest-1..3.pgrcm`), and a 5-segment archive:
gated `--check` and `--verify-only --require-library-extensions` PASS
(RPO 1 s), full target-time drill PASS (`marker=2`, `events=3`,
before-target present/after-target absent, `pg_am=pgrcolumnar`;
RTO 2 s/recovery 2 s, RPO 1 s), early-target drill PASS (RTO 3 s),
history pre-existing line preserved (mode 0600, PASS+FAIL pgrust records),
and 5/5 negatives fail closed (missing gate exit 3; corrupt WAL via
`pg_waldump` rejection; missing segment; WALGEN publisher mismatch;
wrong assertion). Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w190-self-pitr-cadence/`.
This fixture used inline WAL `.pgrc` parts (0 by-reference archive parts);
by-reference live cadence, production-scale timing, offsite/encryption,
x86_64/hosted CI and scheduled pgrust-mode timer firing remain open.

W196 closes the by-reference gap (2026-12-24): a real by-reference source
(`pgrc_parts_in_wal=reference`, `pgrc_archive_parts=on`,
`pgrc_ref_min_bytes=1`) archives `.pgrc` parts plus `PRCS` sidecars and
`PRCB` bankstats, so `validate_pgrc_part` now accepts all three
structural kinds (not just `PGRC2FMT`/`PRC2` parts). Add
`--expect-pgrc-archive-parts N` (`--mode pgrust` only, env
`PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS`) to fail closed on a part-count
mismatch in check/verify-only/full modes. Live validation: 26 archived
parts, gated `--verify-only --expect-pgrc-archive-parts 26` PASS (RPO
1 s), full drill PASS (RTO 2 s/recovery 2 s), restored
`pg_checksums --check --pgrc-archive --wal-dir` PASS, 8 negatives fail
closed (missing gate, corrupt/removed part, typed `FILE_REF` drill
failure, WALGEN mismatch, checksums corrupt/missing archive); offline
`test_pitr_cadence.sh` 141 cases pass. Still gated experimental and not
production PITR; scale timing, immutable offsite/encryption, retention,
x86_64/hosted CI and scheduled pgrust-mode timer firing remain open.

## 6. RPO/RTO definitions and recording

- **RPO (Recovery Point Objective):** maximum acceptable amount of data loss
  measured in time, and for a drill/incident the **measured** recovery-point gap
  — the interval between the last recoverable point (successful logical dump
  snapshot or last archived WAL/recovery target) and the failure/incident time.
  Daily logical backups alone leave an RPO up to the backup interval (for
  example up to 24 hours for a daily schedule, plus awareness of changes after
  the dump snapshot). PITR with continuous WAL archiving can reduce RPO to the
  unarchived-WAL window, bounded by archive command latency/durability,
  `archive_timeout`, and archive failures; a lost WAL archive or failed
  `archive_command` increases actual RPO.
- **RTO (Recovery Time Objective):** maximum acceptable time to restore and
  verify service, and the **measured** elapsed time from recovery decision/start
  to a verified, usable restored database. `restore_drill.sh` reports
  `restore_seconds` and `total_seconds`; `pitr_drill.sh` reports
  `recovery_seconds` and `total_seconds`; `backup_cadence.sh` records
  `restore.restore_seconds`/`restore.rto_seconds` as the measured wall-clock
  duration of the full `restore_drill.sh` invocation (decrypt + disposable
  target init + `pg_restore` + verification) and preserves the internal
  `restore_drill_restore_seconds`/`restore_drill_total_seconds` fields. Use the
  total end-to-end drill time (including locating/decrypting the backup and
  verifying assertions) when assessing RTO, and record it for every drill.
- **Cadence RPO/RTO record:** `backup_cadence.sh` records
  `age.backup_age_seconds`/`age.rpo_seconds` (seconds between the newest
  selected backup timestamp and verification time; compare with
  `max_age_seconds`/`max_rpo_seconds`, default 86400) and the restore
  `restore_seconds`/`rto_seconds` in `pgrust-backup-cadence-report-v1`
  JSON/Markdown plus append-only `pgrust-backup-cadence-history-v1` JSONL.
  A logical backup's RPO is bounded by its backup interval plus the measured
  age. `pitr_cadence.sh` records PITR/basebackup RPO/RTO separately in
  `pgrust-pitr-cadence-report-v1`/`pgrust-pitr-cadence-history-v1`:
  `basebackup.age_seconds` (vs `max_age_seconds` default 86400),
  `wal_archive.archive_age_seconds`/`wal_archive.rpo_seconds` from the newest
  archived WAL segment mtime (vs `max_rpo_seconds` default 86400), and
  `drill.rto_seconds` as wall-clock duration of the full disposable PITR
  restore/verify invocation plus `drill.recovery_seconds` parsed from
  `pitr_drill.sh`. Alert on stale/failed PITR records as well as logical
  cadence records.

Agree explicit RPO/RTO targets with the service owner and record them alongside
measured values; do not claim a target is met without a recent passing drill.
Suggested baseline cadence: daily logical backups with post-backup verify-only
cadence verification, weekly full restore drills from the offsite copy (both
schedulable via `deploy/backup/` systemd units or the cron example in §4.6),
daily (or at least weekly) PITR/WAL-archive cadence verification and recorded
PITR drills via `pitr_cadence.sh` / `pgrust-pitr-verify.timer` (or cron in
§5.5), and an immediate PITR drill whenever WAL archiving, base-backup tooling,
or retention settings change.

### Drill log template

Copy this table into the operations log (or ticket) for every drill:

| Field | Value |
|---|---|
| Drill ID / date (UTC) | |
| Operator / reviewer | |
| Drill type | logical restore / PITR / pre-upgrade snapshot restore |
| Source system, version, and role | e.g. native PostgreSQL 18 primary; include `SELECT version()` output |
| Backup artifact and SHA-256 | path/object key, dump filename, `.sha256` value, checksum verified? |
| Globals artifact (if applicable) | path/object key, SHA-256, encryption key reference (not key material) |
| Base backup / WAL archive (PITR) | basebackup path/ID, `pg_verifybackup` result, archive location, timeline |
| Recovery target | target time (with timezone) or LSN; inclusive semantics noted |
| Target mode / environment | local official PG18 / Docker `postgres:18` / staging; host/container ID |
| Command / script version | script path and relevant options (never include passwords) |
| Start / end time (UTC) | |
| RTO measured (seconds) | restore/recovery seconds and total seconds |
| RPO estimate (minutes/hours) | last recoverable point vs incident/reference time; basis |
| Verification performed | tables, row counts, checksums, `--verify-sql` assertions and results |
| Result | PASS / FAIL; failed assertion or error summary |
| Follow-up / ticket | corrective action, owner, due date |

Example entry (illustrative values only):

| Field | Value |
|---|---|
| Drill ID / date (UTC) | `RD-2026-12-22` / 2026-12-22T03:00Z |
| Operator / reviewer | backup-oncall / db-lead |
| Drill type | logical restore |
| Source system, version, and role | native PostgreSQL 18 primary, 18.6; `appdb` |
| Backup artifact and SHA-256 | `appdb_20261222T020000Z.dump`, SHA-256 verified with `--require-checksum` |
| Globals artifact (if applicable) | `globals_20261222T020500Z.sql`, encrypted offsite; not restored in this drill |
| Base backup / WAL archive (PITR) | n/a |
| Recovery target | latest dump snapshot (2026-12-22T02:00Z) |
| Target mode / environment | local official PG18 disposable cluster |
| Command / script version | `scripts/ops/restore_drill.sh --require-checksum --table public.my_table --expect-rows public.my_table=42 --verify-sql ...` |
| Start / end time (UTC) | 03:00:05Z / 03:00:41Z |
| RTO measured (seconds) | restore=12s, total=36s |
| RPO estimate (minutes/hours) | ~1h to dump snapshot (daily backup cadence); accepted for this drill |
| Verification performed | row count 42 OK; `SELECT count(*) = 42` truthy OK |
| Result | PASS |
| Follow-up / ticket | none; next scheduled drill 2026-12-29 |

## 7. Pre-upgrade snapshot

Before upgrading pgrust (or changing on-disk/columnar formats), take a fresh
recoverable snapshot and prove it can be restored. pgrust has no native
`pg_upgrade`, `pg_basebackup`, or `pg_ctl`; plan for logical export/import
and/or a stopped data-directory copy, plus offsite retention. The pgrust
`pg_checksums --check` companion can verify a stopped copy.

Checklist:

- [ ] Record the current version/build and configuration:
  `SELECT version(); SHOW server_version_num;`, the pgrust release/build ID,
  extensions (`SELECT extname, extversion FROM pg_extension;`), roles,
  tablespaces, access methods, and columnar tables:
  ```sql
  SELECT c.relnamespace::regnamespace AS schema,
         c.relname,
         am.amname
  FROM pg_class c
  JOIN pg_am am ON am.oid = c.relam
  WHERE c.relkind = 'r' AND am.amname = 'pgrcolumnar';
  ```
  Also record `pg_hba.conf`, `postgresql.conf`, `postgresql.auto.conf`, and any
  external extension/configuration files.
- [ ] Quiesce writes or schedule a maintenance window; ensure no schema
  migration or long-running DDL is in flight.
- [ ] Take a fresh logical dump of **every** database using official
  PostgreSQL 18 `pg_dump`/`backup_logical.sh` (one invocation per database),
  plus official `pg_dumpall --globals-only` for roles/globals. Verify every
  `.sha256` and copy the encrypted set offsite.
- [ ] For a pgrust data directory, also take a stopped copy if practical: stop
  the server gracefully (Ctrl-C or `kill -INT <pid>`; pgrust has no `pg_ctl`),
  copy the entire data directory and configuration to a new path, record
  checksums, and keep the old binaries and `share/` tree with the copy. Do not
  rely on a live filesystem snapshot being crash-consistent unless your storage
  guarantees it; a stopped copy is the safer rollback artifact.
- [ ] For pgrust v0.3 → v0.4 columnar migration: per the README, columnar tables
  in the v0.3.x format are refused by v0.4-beta; dump them with the v0.3 tooling
  (`pg_dump` as documented for v0.3) and restore them into v0.4-beta. Do not
  expect an in-place open of v0.3 columnar tables to work. UTF-8 is the only
  server encoding in v0.4-beta. Rehearse the dump/restore in a disposable
  instance and verify table row counts/checksums before touching production.
- [ ] Rehearse restoring the snapshot into a disposable target with
  `restore_drill.sh` (for custom-format dumps that target official PostgreSQL
  18) or the documented restore procedure for pgrust/columnar data. Verify
  representative table row counts, checksums, and application-level SQL
  assertions; record RTO.
- [ ] Keep the pre-upgrade snapshot (logical and/or stopped data-directory
  copy), old binaries, and old `share/` tree until the upgrade has been
  validated in production for the agreed rollback window. Record the snapshot
  location, SHA-256, and owner in the change ticket.

If a dump from pgrust is not accepted by official PG18 `pg_dump`/`pg_restore`
(for example due to pgrust-specific access methods, extensions, or table
options), do not assume compatibility: preserve the stopped data-directory copy,
use the release's documented export path, and test the restore into the target
version before the upgrade window.

## 8. Rollback and recovery decision tree

Use this tree when a failure or failed upgrade is detected. Always preserve the
failed node's data directory, WAL archive, logs, and binaries before making
changes, and restore into a new path rather than overwriting the only copy.

```text
Failure detected
|
+-- Is the native PostgreSQL 18 source of truth healthy?
|   |
|   +-- YES (pgrust replica/query engine failed or failed to upgrade)
|   |     -> Keep serving from native PG18 source of truth.
|   |     -> Preserve pgrust data dir/logs; do NOT promote pgrust to primary.
|   |     -> If upgrade failed: stop new binary, roll back to old binary +
|   |        pre-upgrade stopped snapshot, or restore pre-upgrade logical
|   |        dump into old version; for v0.3->v0.4 columnar use v0.3 dump.
|   |     -> Verify row counts/checksums/application SQL, then reopen.
|   |     -> Rebuild pgrust replica from validated PG18 backup/basebackup
|   |        after root cause is fixed.
|   |
|   +-- NO (native PG18 primary lost/corrupted/needs rollback)
|         -> Fence writes; preserve failed node, WAL archive, logs.
|         -> Identify failure type:
|            |
|            +-- Logical error (bad migration/DELETE/UPDATE) with known time:
|            |     -> PITR to new instance at target time/LSN strictly before
|            |        the bad transaction (Section 5.4); verify; cut over.
|            |     -> If WAL archive/base backup unavailable: restore latest
|            |        logical dump before the error; accept measured RPO.
|            |
|            +-- Storage/hardware loss:
|            |     -> PITR from verified base backup + WAL archive to new
|            |        instance if archive is complete; otherwise restore
|            |        latest verified logical dump; verify; cut over.
|            |
|            +-- Backup artifact corrupt/checksum mismatch:
|            |     -> Quarantine artifact; try next newest verified backup;
|            |        never delete suspected-good copies; investigate.
|            |
|            +-- Unknown / pgrust-specific corruption:
|                  -> Do not attempt undocumented repair; use logical dumps,
|                     stopped snapshots, or native PG18 source of truth;
|                     escalate; record RPO/RTO.
|
+-- Restore drill or PITR drill failed?
      -> Block promotion/cutover; preserve logs with --keep; fix and rerun;
         record failed drill and incident; do not weaken assertions.
```

Rules for every branch:

- **Do not overwrite the failed primary's data directory or the only backup.**
  Restore to a new directory/instance, verify, then change DNS/connection
  routing or promote during an approved change window.
- **Choose the recovery path with the least data loss that can be verified.**
  If both PITR and logical restore are possible, prefer PITR when the archive
  and base backup verify and the target is known; otherwise fall back to the
  newest verified logical dump and explicitly record the larger RPO.
- **Verify before cutover:** restore exit status, `pg_verifybackup` (for base
  backups), `pg_is_in_recovery() = false`, table counts/checksums, and
  application-level SQL/health checks.
- **Re-establish protection after recovery:** configure WAL archiving and take a
  fresh base backup on the recovered/new timeline; confirm backups succeed
  before closing the incident.
- **Escalate when uncertain:** data-safety incidents, suspected pgrust-specific
  format corruption, or a failed restore drill require owner review; preserve
  evidence and do not guess.

## 9. Known limitations and caveats

- **No native pgrust backup/restore/PITR tools.** pgrust release tarballs ship
  pgrust server/companion binaries (`postgres`, `initdb`, `psql`,
  `pg_controldata`, `pg_checksums`, `pg_waldump`) but not native `pg_dump`,
  `pg_restore`, `pg_basebackup`, `pg_verifybackup`, `pg_upgrade`, `pg_ctl`, or
  `pg_rewind`. Use official PostgreSQL 18 tools via `PG_BIN`/`--pg-bin` or a
  container image that actually retains them. The scripts fail with a clear
  error when a required tool is missing; they never install tools or pull
  images.
- **Docker image contents differ by build.** The repository `Dockerfile` fork
  image retains official PG18 client tools, but the README's description of the
  prebuilt Docker Hub image says only `psql` remains as a C PostgreSQL
  component. Verify the image you use before depending on `pg_dump`,
  `pg_restore`, `pg_basebackup`, or `pg_verifybackup` inside it.
- **pgrust basebackup/PITR and self-restore are experimental and gated.**
  `pitr_drill.sh` defaults to a native PostgreSQL 18 source and restore
  target. `--source-flavor pgrust` and/or `--target-flavor pgrust` require
  `--experimental-pgrust` (otherwise exit 3); the pgrust target additionally
  requires `--target-pg-bin DIR` and a pgrust share tree. W111 passed a
  small-table Linux arm64 pgrust-source -> pgrust-target `--target-time now`
  and `--target-lsn` drill; W116 added a repeatable experimental
  `live-pgrust-drills.sh --modes self-pitr` harness mode and passed it live on
  a W109 Linux arm64 artifact, including archive-failure, missing-segment, and
  target-before-backup negatives; W119 extended `pitr_drill.sh` with
  experimental `--concurrent-writer-sql`/`--after-target-sql` options and added
  concurrent-writer-during-basebackup and small `pgrcolumnar`
  DML/flush/compaction PITR scenarios, live-passing on the same artifact; W126
  added `--source-guc` plus extra-database/schema/sequence + DDL
  during/after-backup and `pgrcolumnar` by-reference `pgrc_archive_parts`
  scenarios with a missing-archive-part negative; W141 added multi-promotion
  timeline history (timeline 1 -> 2 -> 3) and corrupted archive-part,
  truncated/garbage WAL-segment, and missing-timeline-history negatives, also
  live-passing on the same artifact; W143 added in-tree SQL-only extension
  `intagg`, large objects, long-running transactions, and a relocated
  tablespace scenario, live-passing on a fresh W143 fast-profile artifact; W146
  added library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`) with
  `--verify-extension`/`--require-library-extensions`, live-passing on a fresh
  `main_main/full` fast-profile artifact; W153 reran it with
  `--require-library-extensions` on a fresh current W149+ (WALGEN) full-feature
  artifact and wired the experimental workflow to build/use that full-feature
  artifact with the fail-closed flag
  (`docs/production/pitr-pgrust-live-results.md`). Those remain experimental
  small-scale runs, not production PITR readiness or scale/other-extension/
  high-volume-MVCC/WALGEN-hot-standby-or-scale/fsync/offsite validation, and
  hosted CI execution remains blocked/pending (Actions disabled).
  pgrust v0.4-beta is not recommended as a production primary; keep native
  PostgreSQL 18 as source of truth for data you cannot afford to lose.
- **Logical dump/restore compatibility caveats.** `restore_drill.sh` targets a
  fresh official PostgreSQL 18 cluster and runs `pg_restore --exit-on-error
  --no-owner --no-privileges --no-tablespaces`. Source roles, ownership, and
  tablespaces are not recreated; pre-create roles/tablespaces if you need an
  exact restore outside the drill. Dumps containing pgrust-specific features
  (for example the `pgrcolumnar` access method or pgrust-specific extensions/
  table options) may fail or behave differently when restored into stock
  PostgreSQL 18; validate with a disposable drill and use the appropriate
  pgrust restore path for pgrust-specific data.
- **Columnar v0.3 → v0.4 requires dump and restore.** pgrust v0.4-beta refuses
  v0.3.x-format columnar tables. Per the README, dump them with the v0.3 tooling
  (`pg_dump`) and restore into v0.4-beta before upgrading; UTF-8 is the only
  server encoding. This is not an in-place upgrade; pgrust has no native
  `pg_upgrade`. Rehearse and verify the dump/restore before cutover.
- **Data checksums are on by default in pgrust `initdb`.** pgrust's `initdb`
  enables data page checksums by default (`-k`/`--data-checksums` is the
  default; `--no-data-checksums` disables). `restore_drill.sh` explicitly passes
  `--data-checksums` to official PG18 `initdb`. The pgrust release tarball
  includes `bin/pg_checksums` (`--check`/`--enable`/`--disable` plus
  pgrust-specific offline checks) for pgrust data directories; official PG18
  tools remain required for backup, restore, and PITR. Checksums are not a
  substitute for backups, WAL archiving, or restore drills.
- **Logical backups are per-database and do not include globals/WAL.**
  `backup_logical.sh` dumps one database; use `pg_dumpall --globals-only`
  separately and configure WAL archiving + base backups for PITR. Logical
  backups have an RPO up to the backup interval and do not capture changes
  after the dump snapshot.
- **Encryption, offsite replication, immutability, and key management are
  operator responsibilities.** `backup_logical.sh` can stream-encrypt dumps
  (passphrase or operator-command `kms-envelope`), replicate a verified copy
  into a second local `--offsite-dir` with a manifest, and mark that offsite
  copy immutable-style (`--offsite-immutable`, 0444 + append-only
  `immutable-manifest.tsv`, optional `chattr +i`); `rekey_backup_envelope.sh`
  rewraps local wrapped DEKs; and `backup_cadence.sh` verifies the staging copy
  (including readonly 0444 immutable artifacts and kms-envelope metadata) plus
  RPO/RTO and retention cadence. W210 adds `wal_archive_crypt.sh`: streamed
  passphrase AES-256-CBC/PBKDF2 encryption of WAL segments/timeline
  history/backup-history files with verified manifest, atomic `restore_command`
  decryption (offsite fallback supported), read-only `verify`, and optional
  local mode-0444 append-only immutable offsite delivery (W226: manifest format
  `pgrust-wal-archive-manifest-v2` / `pgrust-immutable-manifest-v2` with
  encrypt-then-MAC HMAC-SHA256 `mac_alg`/`ciphertext_mac`, optional
  `chattr +i`). W214 adds `basebackup_crypt.sh`: encrypted basebackup
  (`pg_basebackup` + `pg_verifybackup` + deterministic tar streamed through
  OpenSSL AES-256-CBC/PBKDF2, fsynced `pgrust-basebackup-manifest-v2` with W226
  HMAC-SHA256 `mac_alg`/`ciphertext_mac`, plaintext temp deleted) with optional
  verified local `--offsite-dir`, `--offsite-immutable` 0444 + append-only
  `pgrust-basebackup-immutable-manifest-v2` (W226 MAC fields),
  read-only `verify`/`--verify-backup`, and stream-decrypting `restore` into a
  fresh target with protocol-safe tar validation and `pg_verifybackup` (failed
  restore leaves target absent; verified offsite fallback; tablespace symlink
  layouts rejected), pairing with `wal_archive_crypt.sh` for encrypted WAL PITR
  (261 offline cases + disposable `postgres:18 --network none` live run with
  two PITR target times and fail-closed negatives; W219 adds pgrust 0.4 source
  encrypted WAL+basebackup PITR live evidence including by-reference `.pgrc`
  archive-part support, 134/254 offline cases, and 18 negatives, still
  small-scale experimental; W228 adds native PG18.7 TLS/SCRAM source
  `verify-full` basebackup + encrypted WAL + full encrypted PITR cadence T1/T2
  live evidence with wrong CA/password/`sslmode=disable` negatives and fixes
  local restore/verify ignoring inherited libpq env; W232 adds pgrust 0.4
  TLS/SCRAM source `verify-full` encrypted basebackup/WAL incl. 22 `.pgrc`
  parts + gated experimental pgrust PITR T1/T2 with W226 MAC verification and
  wrong-passphrase/CA/password/`sslmode=disable` negatives, still
  single-container loopback only). However the scripts do not
  upload to remote object storage, enforce cloud object-lock/WORM retention,
  implement an external KMS/HSM client or key policy, use AEAD/GCM (W226 adds
  encrypt-then-MAC HMAC-SHA256 default keyed from the same passphrase/DEK, not
  AEAD; W230 adds an optional independent MAC key file/operator KMS/HSM
  MAC-key hook with v3 manifests, still no built-in external KMS/HSM client),
  or encrypt/replicate cluster globals. Basebackup and WAL-archive encryption
  have no data-encryption-key KMS hook, no automatic key rotation, and no
  scheduled offsite transport/immutable-retention management (W238 only adds
  a local-mutable systemd prune timer, §5.1.4); add an external
  versioned/immutable offsite transport and key-rotation/HSM policy before relying on a backup for
  disaster recovery; `backup_cadence.sh`/`pitr_cadence.sh` reports/history are
  local files unless shipped to central alerting/logging, and they were not
  modified to consume `basebackup_crypt.sh`/`wal_archive_crypt.sh` in this
  round. W222 adds a separate scheduled wrapper `pitr_encrypted_cadence.sh`
  and `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` for the
  native PG18 encrypted path (passphrase-only + W226 encrypt-then-MAC
  HMAC-SHA256, separate local immutable-style offsites, local reports/history);
  existing `pitr_cadence.sh` and scheduled native units are unchanged.
- **PITR/WAL-archive cadence limits (`pitr_cadence.sh`).** Native PostgreSQL 18
  only; pgrust self-PITR remains gated/experimental (`--mode pgrust` rejected;
  see §5.3). It validates the archive directory contents and manifest as found
  at run time; it does not configure/verify off-host archive copying,
  immutable/object-lock retention, WAL/basebackup encryption or HSM/KMS key
  management, archive backlog/latency alerting, or production-scale timing.
  `pg_waldump` decode cost grows with archive size unless `--max-wal-scan` is
  set (sampling leaves later segments un-decoded; continuity/names/history are
  still checked for every entry). Built-in manifest verification requires
  `python3`; official `pg_verifybackup` path does not. Tar-format basebackups
  with tablespace tars are rejected; use plain format for such clusters.
  Default target time when neither target is given is the newest archived WAL
  segment mtime + 1s heuristic; supply an explicit marker-bounded
  `--target-time`/`--target-lsn` for deterministic state/RPO checks. The
  scheduled systemd units were statically validated (`systemd-analyze verify`)
  in a disposable container, not installed/enabled or timer-fired on a host;
  reports/history are local files unless shipped to central logging/alerting.
- **Local pruning is irreversible.** `--keep N` (which enables pruning) or
  `--prune --keep N` deletes older matching dumps and sidecars in the output
  directory after a successful backup. Ensure offsite copies and checksums are
  verified before the local retention window expires. Pruning never touches
  files outside the resolved output directory or files not matching the
  database's timestamped naming pattern.
- **Encrypted basebackup/WAL local retention (`prune_backup_stores.sh`,
  W236; scheduled units W238).** Pruning is irreversible after the quarantine
  commit: `--apply` requires `--confirm-retention`, validates
  manifests/ciphertext SHA-256/byte sizes before mutation, protects
  `--keep-last`/`--protect-label(s)`/`--max-age-seconds`, and protects WAL
  from the oldest retained basebackup `recorded_at_utc` minus
  `--wal-safety-margin-seconds` (default 3600; keep it larger than backup
  duration + archive latency). It never modifies immutable offsite/manifest
  (`immutable-manifest.tsv`, 0444/chattr) or cloud WORM/remote object storage.
  W238 adds `deploy/backup/pgrust-backup-prune.service`/`.timer` +
  `prune_backup_stores_systemd.sh` for schedule/local-mutable apply only
  (weekly `OnCalendar=Sun *-*-* 05:15:00`, `Persistent=true`, fixed
  `--apply --confirm-retention`, `PRUNE_*` non-secret env only, fail-closed on
  unset/invalid/offsite/extra args); live-fired under real systemd 257 PID1
  in a disposable privileged arm64 container only (not a real host/VM;
  container-only rapid-fire timer drop-in; single-host arm64 small fixture;
  no x86_64/hosted CI). MAC HMAC verification still requires running
  `basebackup_crypt.sh verify` / `wal_archive_crypt.sh verify` with the
  passphrase/MAC key; logical dump retention stays in `backup_logical.sh`.
- **Cloud WORM provider adapter (`offsite_worm_s3_provider.sh`, W244).**
  Provides the reference AWS S3 Object Lock provider contract
  (`put`/`stat`/`get`/`list`, JSON result schema
  `pgrust-offsite-worm-provider-result-v1`) with write-once conditional
  `put-object --if-none-match '*'`, COMPLIANCE/GOVERNANCE mode + retention
  proof via `head-object`, verified atomic no-overwrite `get`, and bounded
  `list`. It is tested **only** with a local fake `aws` CLI/store (272 offline
  cases on host and `postgres:18 --network none`; live stub with a real
  OpenSSL-encrypted fixture); **no real AWS S3/Object Lock bucket, IAM/KMS,
  or network validation has been performed**. Operators must create a
  versioned Object-Lock-enabled bucket, least-privilege IAM role, optional
  SSE-KMS key, mode-0600 non-secret config, and run the real-bucket drill in
  `docs/production/offsite-worm-s3-provider.md` (repo-only, not in release
  tarballs)
  before claiming cloud WORM. Credentials are inherited only through the
  standard `aws` CLI chain (never config/argv/logs); no credential provisioning/
  rotation/CRL, lifecycle/deletion, retention monitoring, multipart upload,
  retries, clock override, or W243 manager live wiring is provided; the adapter
  does not upload backups automatically (manager/operator invokes it), and
  local immutable 0444/chattr copies remain distinct from cloud Object Lock.
- **Drills are disposable-target tools, not production failover.** Neither
  `restore_drill.sh` nor `pitr_drill.sh` modifies production data by design
  (except explicitly requested `--after-backup-sql`, `--after-target-sql`,
  `--concurrent-writer-sql`, `--source-guc`, `--long-transaction-sql`,
  `--switch-wal`, and `--target-time now` on the source in `pitr_drill.sh`).
  Follow the production recovery outline in Section 5.4 with change approval
  for real incidents.
- **Tooling environment.** The scripts require bash 3.2+ and either
  `sha256sum` or `shasum`; official PostgreSQL 18 binary major version is
  enforced. `restore_drill.sh --mode docker` requires a local Docker daemon and
  a locally present `postgres:18` image; it never pulls images and isolates the
  container with `--network none` and no published ports.


**W242 keyring/key rotation (manual):** `scripts/ops/backup_keyring.sh`
provides a non-secret `pgrust-backup-keyring-v1` keyring, read-only `status`
and fail-closed `verify-all`, batch local logical `kms-envelope` `rekey-logical`
(ciphertext unchanged + optional independent MAC rotation), and safe `retire`
(refuses while refs remain; atomic keyring status rewrite only). It does not
add automatic rotation scheduling or `retire_after_utc` enforcement, a built-in
external KMS/HSM/cloud client (operator hooks/key files only), AEAD/GCM, or
cloud WORM/remote transport, and cannot rekey immutable/offsite WORM artifacts
in place (rotate forward with new epoch stores and retain old keys until
retention expires). Basebackup/WAL encryption remains passphrase-based and
manifests require separate epoch directories when MAC key ids differ. Reports
and keyring are local mode-0600 files with no secrets; keyring integrity and
hook/HSM key custody/audit remain operator responsibilities. See
`docs/production/kms-hsm-key-rotation.md` and
`docs/production/verification-gaps.md` W242.
