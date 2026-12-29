# KMS/HSM key rotation lifecycle for encrypted backup stores (W242)

Status: operator workflow and tooling contract for manual keyring/key-epoch
rotation of pgrust encrypted logical, WAL archive and basebackup stores. This
is a local, file-based operator contract; it is **not** an automated key
scheduler, a built-in external KMS/HSM/cloud client, an AEAD/GCM upgrade, or a
cloud WORM/object-lock/remote-transport solution.

Tool: `scripts/ops/backup_keyring.sh` (bash 3.2+/Linux compatible; Perl core
`Digest::SHA` via `scripts/ops/hmac_sha256_file.pl`; OpenSSL; optional `python3`
only for directory fsync, falling back to `sync`; no database connection, no
network, no built-in KMS/HSM SDK). Offline tests:
`scripts/ops/test_backup_keyring.sh`. Related contracts:
`docs/runbooks/backup-restore-pitr.md` and the W203/W226/W230/W241 scripts
`scripts/ops/backup_logical.sh`, `scripts/ops/wal_archive_crypt.sh`,
`scripts/ops/basebackup_crypt.sh`, `scripts/ops/rekey_backup_envelope.sh`,
`scripts/ops/mac_key_lib.sh`, and `scripts/ops/hmac_sha256_file.pl`.

## 1. What exists and what is manual

Existing encrypted paths remain unchanged:

- Logical `kms-envelope` backups wrap a random 32-byte DEK with an operator
  wrap command and store `kms_key_id`/`wrapped_dek` in `.meta`; local `.meta`
  can be rewrapped in place with `rekey_backup_envelope.sh` without changing
  ciphertext or `.sha256`.
- Logical passphrase backups (`openssl-aes-256-cbc`), WAL archives
  (`wal_archive_crypt.sh`) and basebackups (`basebackup_crypt.sh`) use
  OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000 iterations) and **do not
  record a passphrase key id** (manifests record `key_id=none`). Their key is
  matched by verifying/decrypting with configured keyring passphrase entries.
- W226 encrypt-then-MAC HMAC-SHA256 authenticates ciphertext + metadata with a
  derived MAC key (v2). W230 optionally separates the MAC key (`--mac-key-file`
  or `--mac-kms-unwrap-command`, recorded as `mac_key_source`/`mac_key_id` and
  v3 manifests for WAL/basebackup/immutable/logical metadata).
- Local immutable/offsite artifacts (`mode 0444`, append-only
  `immutable-manifest.tsv`, optional `chattr +i`) cannot be rewrapped or
  re-encrypted in place. `rekey_backup_envelope.sh` and `rekey-logical` refuse
  them. They are rotated **forward**: publish a new epoch directory/prefix under
  the new active key and retain the old key/artifacts until their retention
  window expires.

`backup_keyring.sh` adds a non-secret keyring, read-only status/verify,
batch local logical rewrap and a safe retire guard around those primitives.
There is no automatic rotation scheduler and no enforcement of
`retire_after_utc`; rotation intervals and dual-key windows are operator
policy (for example a scheduled review every 90 days / annual retirement,
adjusted to retention and compliance requirements). Actual KMS/HSM auditing,
key custody, dual control and transport remain operator responsibilities.

## 2. Keyring file contract (`pgrust-backup-keyring-v1`)

The keyring is a TSV file owned by the current user, regular non-symlink,
mode `0600` (owner-only `0400` is also accepted), one format header line, and
11 non-empty tab-separated fields per key row (`-` means not applicable/empty):

```
# format=pgrust-backup-keyring-v1
# key_id role provider_type file wrap_command unwrap_command envelope_file status created_at_utc retire_after_utc notes
kms-1	kms-envelope	command	-	bash /opt/kms/wrap.sh	bash /opt/kms/unwrap.sh	-	retiring	2026-01-01T00:00:00Z	2027-01-01T00:00:00Z	epoch1
kms-2	kms-envelope	command	-	bash /opt/kms/wrap.sh	bash /opt/kms/unwrap.sh	-	active	2026-12-01T00:00:00Z	-	epoch2
mac-1	mac-key	file	/etc/pgrust-keys/mac-1	-	-	-	retiring	2026-01-01T00:00:00Z	-	epoch1
mac-2	mac-key	file	/etc/pgrust-keys/mac-2	-	-	-	active	2026-12-01T00:00:00Z	-	epoch2
pass-1	encryption-passphrase	file	/etc/pgrust-keys/pass-1	-	-	-	retiring	2026-01-01T00:00:00Z	-	epoch1
mac-hook-1	mac-kms	command	-	-	bash /opt/kms/mac-unwrap.sh	/opt/kms/mac-1.env	retiring	2026-01-01T00:00:00Z	-	epoch1
```

Fields and rules:

- `key_id`: unique across all roles, `[A-Za-z0-9._:@-]+`, max 256; must match
  recorded `kms_key_id` / `mac_key_id` for KMS-envelope and independent-MAC
  artifacts (passphrase entries are operator labels matched by verification).
- `role`: `encryption-passphrase` | `kms-envelope` | `mac-key` | `mac-kms`.
- `provider_type`: `file` (only for passphrase/raw MAC key) or `command`
  (`kms-envelope` requires non-empty `wrap_command` and `unwrap_command`;
  `mac-kms` requires non-empty `unwrap_command` and optional `envelope_file`,
  and must use `-` for `wrap_command`).
- `file`: provider path; no `..` traversal components, regular non-symlink,
  readable, owned by current user, owner-only permissions (`0400`/`0600`).
  Passphrase first line must be non-empty and file <= 1 MiB; raw MAC key must
  be 32..1048576 bytes. Envelope files are regular non-symlink readable files
  <= 1 MiB.
- `status`: `active` | `retiring` | `retired`. Multiple encryption and MAC
  keys may coexist (old `retiring` + new `active`). `retired` entries are
  rejected for verification and rekey and are recorded only after the retire
  guard proves no artifact needs them.
- `created_at_utc`: required `YYYY-MM-DDTHH:MM:SSZ`;
  `retire_after_utc`: `-` or the same timestamp; `notes`: `-` or free text.
- **References only:** secret key bytes, passphrases, tokens or wrapped key
  material must never be placed in the keyring. Rows with wrong field counts,
  secret-looking assignment/field patterns or PEM key headers are rejected.
  Provider commands must not embed secrets; they receive key material on
  stdin/stdout only.
- `check` validates schema/refs and **never executes commands or writes
  files**. The same is true for `status` and dry-run plans. Command strings are
  executed only by `verify-all`, `rekey-logical --apply`, and the internal
  verification performed by `retire`.

## 3. Operator KMS/HSM hook contract

Commands are executed intentionally via `/bin/sh -c` with environment:

- `kms-envelope` wrap: raw 32-byte DEK on stdin, wrapped key bytes
  (1..16384) on stdout, `KMS_KEY_ID=<key_id>`, exit 0.
- `kms-envelope` unwrap: wrapped key bytes on stdin, **exactly 32** raw DEK
  bytes on stdout, `KMS_KEY_ID=<metadata key id>`, exit 0.
- `mac-kms` unwrap: optional envelope file bytes on stdin (or `/dev/null` when
  no envelope), raw >=32-byte MAC key (<=1 MiB) on stdout,
  `MAC_KEY_ID=<mac_key_id>`, exit 0.

stderr from hook commands is captured to private temporary storage and
suppressed/removed; command failure, wrong output length, missing envelope
file or symlink fails closed. Decrypted DEK/MAC key material is held only in a
private `0700` temp directory (`0600` files) removed on exit; it is never
placed in argv, keyring, reports, logs or manifests. There is no built-in
external KMS/HSM/cloud SDK: security depends on the operator hook, key files,
OS permissions, KMS policy and audit/transport around them.

## 4. Status / verification / rekey / retire commands

All store options (`--logical-dir`, `--basebackup-dir`, `--wal-archive-dir`,
`--offsite-dir`) are repeatable; `--offsite-dir` auto-detects logical
immutable, WAL archive or basebackup layouts and `--offsite-immutable` requires
immutable-manifest validation. Configure each WAL archive epoch/MAC key in its
own archive directory because WAL archive manifests have a fixed v2/v3 format
and MAC key id; basebackup labels can coexist in one store (per-label
verification) and logical artifacts mix freely in a directory.

- `backup_keyring.sh check --keyring FILE`: schema/permissions/refs only.
- `backup_keyring.sh status --keyring FILE [stores] [--report-json FILE]`:
  read-only scan; classifies artifacts by type/encryption/format/recorded
  `kms_key_id`/`mac_key_source`/`mac_key_id`, lists unknown/retired key refs,
  counts active/retiring keys and immutable/offsite artifacts. Exit 0 when the
  scan succeeds even when unknown/retired refs are reported. Atomic mode-0600
  report schema `pgrust-backup-keyring-status-v1`; no secrets.
- `backup_keyring.sh verify-all --keyring FILE [stores] [--report-json FILE]`:
  fail-closed read-only verification of every discovered artifact. It tries
  active/retiring `encryption-passphrase` entries for v2/manifest-unrecorded
  passphrase artifacts (unique match required; zero matches and ambiguous
  multiple matches fail closed), matches independent `mac_key_id` and
  `kms-envelope` ids exactly, and rejects missing/unknown/retired/wrong-role
  refs. It invokes `basebackup_crypt.sh verify` (per label),
  `wal_archive_crypt.sh verify` (per archive/manifest) and
  `backup_logical.sh --offsite-verify-immutable` where the immutable logical
  offsite key configuration is uniform, plus read-only per-artifact logical
  verification for mixed epochs/local logical dirs. Passphrase/key validation
  streams decrypt checks to `/dev/null` only (never restores to disk); it
  therefore also detects wrong passphrases for independent-MAC artifacts,
  unlike the previous verify-only limitation. Tampered manifests/metadata/
  ciphertext/MACs, missing sidecars, mixed MAC configurations in one WAL
  manifest, malformed immutable manifests/modes/accounting, and empty stores
  fail closed. Atomic mode-0600 report schema
  `pgrust-backup-keyring-verify-v1` records per-artifact `key_used`,
  `mac_key_used`, `verified`, errors and counts.
- `backup_keyring.sh rekey-logical --keyring FILE --logical-dir DIR
  --from-key-id ID --to-key-id ID [--mac-from-id ID --mac-to-id ID]
  [--report-json FILE] [--dry-run|--apply --confirm-rotation]`: dry-run by
  default (no commands, no writes). `--apply` requires `--confirm-rotation`;
  batch rewraps local logical `kms-envelope` `.meta` files via
  `rekey_backup_envelope.sh` using keyring old-unwrap/new-wrap commands,
  optionally rotates an independent MAC key (`mac-key` file or `mac-kms` hook;
  old MAC entry is resolved per artifact from keyring when no MAC rotation is
  requested). It refuses immutable-manifest/offsite targets (and read-only
  `.meta`), skips already-target artifacts idempotently, leaves ciphertext and
  `.sha256` byte-identical, post-verifies every rekeyed artifact, and rolls
  back previously modified `.meta` files atomically if any selected artifact
  fails. Report schema `pgrust-backup-keyring-rekey-v1` (mode 0600, no
  secrets). Only unambiguous selected artifacts are touched; other KMS key ids
  and non-KMS artifacts are reported as skipped.
- `backup_keyring.sh retire --keyring FILE --key-id ID [stores]
  [--report-json FILE] [--dry-run|--apply --confirm-retire]`: requires at
  least one store to prove safety. It verifies all discovered artifacts first;
  any verification failure or discovery error refuses retirement. It also
  refuses if any artifact records, needs, decrypts/MAC-verifies with, or
  references that key id (including passphrase trial matches). Dry-run is the
  default; `--apply` requires `--confirm-retire`, atomically rewrites the
  keyring status to `retired` (temp in same directory, mode 0600, fsync file +
  directory + rename), preserves comments/field order, validates the rewritten
  keyring and never deletes key material files or commands. Already-retired is
  idempotent. Report schema `pgrust-backup-keyring-retire-v1`.

Reports are written via a temp file in the target directory, chmod 0600,
fsync, atomic rename and directory fsync; target symlinks/non-regular paths
are refused. Reports contain paths, key ids, statuses and counts only — never
passphrase/raw MAC key/DEK/wrapped-key values or hook stderr.

## 5. Dual-key and manual-epoch rotation runbook

Define a rotation interval and retention/soak policy before starting (for
example rotate encryption/MAC keys on a fixed calendar or after suspected
exposure; retain retired keys until every artifact and immutable/offsite copy
under them has expired and restore drills have passed). Keep old and new
provider material available during the dual-key window.

1. **Prepare new epoch key(s).** Generate the new KMS key/hook material,
   passphrase file or raw MAC key file with owner-only permissions outside
   backup stores. Add new `active` entries to the keyring (new key id,
   passphrase file, MAC key file/hook) and change the old entries to
   `retiring` (or leave active during the transition if policy prefers; at
   least one new active entry must exist for new writes). Run
   `backup_keyring.sh check --keyring FILE`.
2. **Inspect current state.** Run `backup_keyring.sh status` across all logical,
   basebackup, WAL archive and offsite stores with `--report-json`; confirm no
   unknown/retired refs and note immutable/offsite counts and any
   `retire_after_utc` deadlines. Review whether old key material is still
   present and tested.
3. **Write new artifacts under the new active keys.** New logical backups,
   basebackups, WAL archive pushes and offsite publications use the new active
   KMS key id / passphrase / MAC key id. For WAL/basebackup/manifest formats
   with fixed MAC ids/headers, create a new epoch archive directory (and new
   basebackup labels as needed) rather than mixing conflicting MAC key ids in
   one manifest; if a shared basebackup store is used, per-label verification
   handles mixed epochs. Keep old WAL segments/basebackups/logical backups and
   their immutable/offsite copies untouched during the dual-key window.
4. **Optionally rekey local logical `kms-envelope` metadata.** Run
   `rekey-logical` dry-run first and prove the plan (counts/actions, no
   immutable targets). Then run with `--apply --confirm-rotation` (with
   `--mac-from-id/--mac-to-id` to rotate the independent MAC key too). Verify
   ciphertext and `.sha256` remain unchanged and the report is PASS. This only
   rewraps a local `.meta` DEK; it does not re-encrypt ciphertext, does not
   change passphrase-encrypted artifacts, and cannot touch immutable/offsite
   `.meta` files. For those artifacts rotate forward (new epoch directory) and
   retain the old key until retention expires.
5. **Verify mixed epochs.** Run `backup_keyring.sh verify-all` over old and new
   epoch stores with `--offsite-dir ... --offsite-immutable` where applicable.
   It must report PASS with old artifacts mapped to retiring keys and new
   artifacts to active keys, no unknown/retired refs, no ambiguous matches and
   no failed artifacts. Run a restore drill for at least one old-epoch and one
   new-epoch artifact; `verify-all` can authenticate keys/MACs but does not
   replace a full restore/data drill.
6. **Retention, immutable/WORM and prune ordering.** Do not prune old WAL or
   basebackups while they are the only restore path; after pruning scope
   permits, use `scripts/ops/prune_backup_stores.sh` for local mutable stores
   (never immutable/offsite). Immutable/offsite artifacts cannot be modified or
   rekeyed in place; keep the old key available until their retention/soak
   window expires or their replacement epoch is verified and old copies are
   retired by the operator/cloud lifecycle. Holding a retiring key does not
   weaken ciphertext; keep provider access audited and restricted.
7. **Retire old key(s).** Run `backup_keyring.sh retire --keyring FILE
   --key-id OLD [all stores] --report-json ...` as a plan. It must report safe
   with zero refs and all artifacts verified. Only then run with `--apply
   --confirm-retire`. Keep the physical key files/commands/HSM key material for
   the documented soak/retention period; `retire` changes only keyring status
   and never deletes key material. Re-run `check` and `verify-all` after
   retirement: unused retired entries are accepted, while any remaining
   artifact reference to a retired key fails verify-all closed.
8. **Audit and record.** Archive keyring snapshots (they contain references
   only), status/verify/rekey/retire reports (mode 0600, no secrets), hook/KMS
   audit logs, operator approval and restore-drill results. Test restoring an
   old artifact before retiring its key and after rekeying local metadata.

Never retire a key that any discovered artifact still references or needs;
never edit an immutable/offsite manifest to force a rekey; never rely on
`retire_after_utc` alone as an enforcement mechanism (it is informational).
Losing all active/retiring key material makes encrypted backups unrecoverable
even if ciphertext and manifests remain intact.

## 6. Tamper, failure and honest limitations

- Encryption remains OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000
  iterations) with W226/W230 encrypt-then-MAC HMAC-SHA256; there is **no
  AEAD/GCM**. Wrong keys, tampered metadata/ciphertext/manifests/MACs, wrong
  key source/id and legacy unauthenticated artifacts fail closed in the
  underlying scripts and in `verify-all`.
- The keyring file itself is a local protected file, not an authenticated or
  HSM-backed secret store. Its integrity depends on filesystem permissions,
  ownership, OS/host security and operator change control; report/keyring
  tamper by a privileged user is not cryptographically prevented. Keyring
  status changes are not signed or externally logged.
- The keyring/rotation workflow is manual: no automatic scheduler/timer, no
  expiry enforcement, no automatic rewrap on write, no cloud KMS/HSM client,
  no cloud object-lock/WORM or remote offsite transport, and no built-in
  multi-party approval/dual-control. Operator hooks and key files are the
  trust boundary; command correctness, key custody and external audit remain
  operator responsibilities.
- Local immutable/offsite `0444` + append-only `immutable-manifest.tsv` (+
  optional `chattr +i`) is not cloud WORM/object-lock or protection from a
  privileged filesystem owner, and cannot be rekeyed in place.
- `verify-all` is read-only and does not restore databases (`restore_drill.sh`
  / cadence drills remain the full restore verification); passphrase key
  matching for independent-MAC artifacts uses read-only decrypt-to-`/dev/null`
  checks and is still not a decrypt-and-validate-restore drill. WAL archives
  mixing incompatible MAC key ids/configurations in one manifest are refused;
  use one epoch archive directory per MAC key. Basebackup/WAL formats remain
  passphrase-only (no KMS-envelope encryption for those stores yet).
- Prior W203/W210/W214/W226/W227/W230/W236/W241 limitations are unchanged
  (no x86_64/hosted CI/real HSM/cloud WORM validation; local small-fixture live
  evidence only).
