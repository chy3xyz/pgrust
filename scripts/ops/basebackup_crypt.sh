#!/usr/bin/env bash
# Encrypted, immutable-offsite-capable base backup for pgrust / PostgreSQL 18.
#
# Subcommands:
#   backup   Take a plain-format official PostgreSQL 18 pg_basebackup, verify
#            it with pg_verifybackup, tar it, stream-encrypt the tar into
#            <backup-dir>/<label>/basebackup.tar.enc, write a fsynced manifest,
#            and optionally replicate a verified local immutable-style copy to
#            an offsite directory.
#   restore  Verify and stream-decrypt a stored base backup through tar into a
#            staging directory, verify it with pg_verifybackup, and atomically
#            publish --target. No plaintext tar is written; a failed restore
#            never creates or modifies --target.
#   verify   Read-only fail-closed validation of manifests, ciphertext hashes/
#            sizes, no unexpected files/symlinks, and optional offsite
#            immutable-manifest state. `--verify-backup` is an alias.
#
# Encryption: OpenSSL AES-256-CBC with salted PBKDF2-HMAC-SHA256 (200000
# iterations) using an operator-supplied passphrase file (mode 0600 / no
# group/other bits). There is no KMS/HSM/AEAD hook in this round.
#
# Exit codes: 0 success, 1 runtime/validation failure, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
MANIFEST_NAME=basebackup-manifest.tsv
IMMUTABLE_MANIFEST_NAME='immutable-manifest.tsv'
OBJECT_NAME=basebackup.tar.enc
MANIFEST_FORMAT=pgrust-basebackup-manifest-v2
MANIFEST_FORMAT_V3=pgrust-basebackup-manifest-v3
IMMUTABLE_MANIFEST_FORMAT=pgrust-basebackup-immutable-manifest-v2
IMMUTABLE_MANIFEST_FORMAT_V3=pgrust-basebackup-immutable-manifest-v3
MANIFEST_FORMAT_ACTIVE=""
IMMUTABLE_MANIFEST_FORMAT_ACTIVE=""
MAC_ALG=hmac-sha256
ENC_MODE=openssl-aes-256-cbc
KEY_ID=none
ENC_KDF_ITER=200000
ENC_KDF_DIGEST=sha256
RECORD_STATUS=verified

MODE=""
PG_BIN=${PG_BIN:-}
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
PASSWORD_FILE=""
# Track explicit CLI connection arguments separately from inherited libpq env
# (PGHOST/PGPORT/PGUSER). backup uses both; restore/verify are local-only and
# must not fail just because the operator shell exports source connection env.
HOST_ARG_SET=0
PORT_ARG_SET=0
DBUSER_ARG_SET=0
PASSWORD_FILE_ARG_SET=0
BACKUP_DIR=${BASEBACKUP_DIR:-}
LABEL=${BASEBACKUP_LABEL:-}
PASSPHRASE_FILE=${BASEBACKUP_PASSPHRASE_FILE:-}
MAC_KEY_FILE=${BASEBACKUP_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${BASEBACKUP_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${BASEBACKUP_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${BASEBACKUP_MAC_KEY_ID:-}
MAC_KEY_ID_ARG_SET=0
OFFSITE_DIR=${BASEBACKUP_OFFSITE_DIR:-}
OFFSITE_IMMUTABLE=${BASEBACKUP_OFFSITE_IMMUTABLE:-0}
OFFSITE_CHATTR=${BASEBACKUP_OFFSITE_CHATTR:-0}
CHECKPOINT_MODE=${BASEBACKUP_CHECKPOINT:-fast}
WAL_METHOD=${BASEBACKUP_WAL_METHOD:-none}
TARGET_DIR=""
LIST_MODE=0
DRY_RUN=0
OPENSSL_BIN=${OPENSSL_BIN:-}
OFFSITE_PRUNE_ARG=0

BACKUP_CANON=""
OFFSITE_CANON=""
WORK_DIR=""
PARTIAL_FILE=""
PUBLISHED_OBJECT=""
CREATED_LABEL_DIR=""
CREATED_BASE_DIRS=""
STAGING_DIR=""
RESTORE_WORK=""
M_COUNT=0
M_RECORDED=""
M_LABEL=""
M_STORED=""
M_PSHA=""
M_PBYTES=""
M_BLSHA=""
M_CSHA=""
M_CBYTES=""
M_ENC=""
M_KEY=""
M_STATUS=""
M_MAC_ALG=""
M_CMAC=""
M_MAC_SOURCE=""
M_MAC_ID=""
I_COUNT=0
I_VERIFIED=""
I_LABEL=""
I_STORED=""
I_CSHA=""
I_CBYTES=""
I_ENC=""
I_KEY=""
I_MODE=""
I_MAC_ALG=""
I_CMAC=""
I_MAC_SOURCE=""
I_MAC_ID=""
I_RECORD_EXISTS=0
SRC_OBJ=""
SRC_PSHA=""
SRC_PBYTES=""
SRC_BLSHA=""
SRC_MAC_ALG=""
SRC_MAC_SOURCE=""
SRC_MAC_ID=""
SRC_FROM_OFFSITE=0

usage() {
    cat <<'EOF'
Usage:
  basebackup_crypt.sh backup  --backup-dir DIR --label NAME \
                              --passphrase-file FILE [connection options] \
                              [--offsite-dir DIR [--offsite-immutable [--offsite-chattr]]]
  basebackup_crypt.sh restore --backup-dir DIR --label NAME --target DIR \
                              --passphrase-file FILE \
                              [--offsite-dir DIR [--offsite-immutable]]
  basebackup_crypt.sh verify  --backup-dir DIR [--label NAME] \
                              [--offsite-dir DIR [--offsite-immutable]] [--list]
  basebackup_crypt.sh --verify-backup --backup-dir DIR ...

Common options:
  --pg-bin DIR            Directory containing official PostgreSQL 18 binaries
                          (or PG_BIN). backup requires pg_basebackup and
                          pg_verifybackup; restore requires pg_verifybackup.
                          Major version 18 is enforced. pgrust release tarballs
                          do NOT ship these tools.
  --passphrase-file FILE  File whose first non-empty line is the encryption
                          passphrase (or BASEBACKUP_PASSPHRASE_FILE). Must be a
                          regular non-symlink file with no group/other access
                          (e.g. mode 0600). Required for backup, restore and
                          verify (MAC recomputation). The value is never
                          printed, passed in argv, or stored in manifests/logs.
  --mac-key-file FILE     Optional independent MAC key file (raw >=32 bytes,
                          regular non-symlink, owner-only mode such as 0600;
                          or BASEBACKUP_MAC_KEY_FILE), mutually exclusive with
                          --mac-kms-unwrap-command. When set, manifests use v3
                          formats and append mac_key_source/mac_key_id columns
                          with the domain-separated W230 MAC; derived-MAC keeps
                          v2 compatibility. Wrong/missing key source fails
                          closed. Key bytes never enter argv/logs/manifests.
  --mac-kms-unwrap-command CMD
                          Optional operator KMS/HSM unwrap hook for the
                          independent MAC key (or
                          BASEBACKUP_MAC_KMS_UNWRAP_COMMAND): optional envelope
                          bytes on stdin, raw >=32-byte key on stdout, env
                          MAC_KEY_ID set, stderr suppressed; output kept only
                          in a private 0600 temp file.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes for the MAC key unwrap hook.
  --mac-key-id ID         Optional MAC key identifier
                          [A-Za-z0-9._:@-]+ (or BASEBACKUP_MAC_KEY_ID) recorded
                          as mac_key_id and exported as MAC_KEY_ID to the hook;
                          when omitted uses fingerprint sha256:<16 hex>.
  --offsite-dir DIR       Verified replication/fallback directory (or
                          BASEBACKUP_OFFSITE_DIR). Must differ from
                          --backup-dir and not be a symlink. Layout mirrors
                          <DIR>/<label>/... .
  --offsite-immutable     Offsite mode: publish ciphertext object mode 0444,
                          fsync, and maintain an append-only
                          <DIR>/<label>/immutable-manifest.tsv (format
                          pgrust-basebackup-immutable-manifest-v2). Existing
                          conflicting records/objects are refused; nothing is
                          ever deleted or pruned.
  --offsite-chattr        With backup --offsite-immutable: also attempt
                          `chattr +i` on the published ciphertext object.
                          Warns honestly if chattr is unavailable/unsupported
                          (the object remains mode 0444; manifests are never
                          chattr'd).
  --offsite-prune         Refused (usage error): this script never prunes or
                          deletes base backups or offsite objects.
  --check, --dry-run      Validate arguments, tools, passphrase file, paths,
                          manifests and objects without taking a backup,
                          writing files, or decrypting to a target.
  -h, --help              Show this help.

backup:
  --backup-dir DIR        Local backup root (or BASEBACKUP_DIR). The label
                          directory DIR/<label> is created if missing and is
                          never overwritten. Existing valid label state is
                          idempotent (exit 0, no new backup); conflicting or
                          orphaned state fails closed.
  --label NAME            Backup label and single-path-segment directory name
                          (or BASEBACKUP_LABEL). Must match
                          [A-Za-z0-9][A-Za-z0-9._-]{0,127}. Also passed to
                          pg_basebackup -l.
  --host HOST             Database host / socket directory (or PGHOST).
  --port PORT             Database port (or PGPORT).
  --user USER             Replication user (or PGUSER).
  --password-file FILE    Read the connection password from the first line of
                          FILE into PGPASSWORD for child processes only (or
                          prefer PGPASSFILE / a systemd credential). Never
                          printed or stored in manifests.
  --checkpoint fast|spread  pg_basebackup -c mode (default: fast; or
                          BASEBACKUP_CHECKPOINT).
  --wal-method none       Only `none` is accepted (pg_basebackup -X none):
                          WAL archiving (for example wal_archive_crypt.sh) must
                          be configured separately. Any other WAL method is
                          refused.
  --pg-bin / connection   libpq env vars (PGPASSFILE, PGHOST, PGPORT,
                          PGUSER, PGPASSWORD, PGSSLMODE, PGSSLROOTCERT, ...)
                          are honored for backup (for example
                          PGSSLMODE=verify-full PGSSLROOTCERT=/etc/ssl/ca.crt
                          with a mode-0600 PGPASSFILE for SCRAM/TLS sources).
                          restore/verify are local-only and ignore inherited
                          PGHOST/PGPORT/PGUSER/PGPASSFILE/PGSSLMODE; explicit
                          --host/--port/--user/--password-file are still
                          rejected outside backup.

  Backup contract:
    1. Streams a plain-format official PG18 pg_basebackup into a private
       temporary work directory (mode 0700): `pg_basebackup -w -X none -c
       fast|spread -l LABEL -D <temp>`.
    2. Rejects symlinks/tablespace layouts inside the backup, then runs
       `pg_verifybackup --no-parse-wal <temp>` (fail closed).
    3. Creates a tar archive of the verified backup directory (deterministic
       ordering/mtime/owner when GNU tar is available), records its SHA-256
       and byte size, and streams it through OpenSSL AES-256-CBC +
       PBKDF2-HMAC-SHA256 (200000) into a mode-0600 partial file in the label
       directory. Plaintext workdir (basebackup + tar) is deleted immediately
       after encryption on success and always on failure.
    4. Fsyncs the ciphertext, SHA-256/byte verifies it, publishes
       <backup-dir>/<label>/basebackup.tar.enc atomically without overwrite,
       fsyncs the directory, and creates <backup-dir>/<label>/
       basebackup-manifest.tsv (format pgrust-basebackup-manifest-v2;
       tab-separated recorded_at_utc, backup_label, stored_name,
       plaintext_tar_sha256, plaintext_tar_bytes, backup_label_sha256,
       ciphertext_sha256, ciphertext_bytes, encryption, key_id, status,
       mac_alg, ciphertext_mac). ciphertext_mac is HMAC-SHA256 over the
       ciphertext plus all other record fields (MAC key derived from the
       passphrase via HMAC-SHA256 domain separation) and is recomputed on
       verify/restore/fetch paths; missing/mismatched MAC fails closed. The
       manifest is fsynced. No manifest/log contains passphrase material,
       plaintext bytes, or tar member contents.
    5. With --offsite-dir: validates/prechecks conflicts, stages, fsyncs,
       SHA-256 verifies, and publishes the ciphertext object and manifest
       (same record) under <offsite-dir>/<label>/ without overwrite. With
       --offsite-immutable the object is mode 0444 and an append-only
       immutable-manifest.tsv (format
       pgrust-basebackup-immutable-manifest-v2; verified_at_utc, backup_label,
       stored_name, ciphertext_sha256, ciphertext_bytes, encryption, key_id,
       mode, mac_alg, ciphertext_mac) is validated/appended.

restore:
  --target DIR            New/empty destination data directory. Must not be a
                          symlink or non-empty; on any failure the target is
                          not created (an existing empty target is left
                          untouched until successful atomic publish).
  --offsite-dir DIR       Fallback source when the local label object is
                          absent (requires matching verified offsite manifest;
                          with --offsite-immutable or an existing
                          immutable-manifest.tsv it is validated, and offsite
                          objects must have no write bits). A present-but-
                          corrupt local object/manifest is never masked by
                          offsite fallback.

  Restore contract:
    1. Validates the local/offsite manifest record(s), ciphertext SHA-256/
       byte size and encrypt-then-MAC HMAC-SHA256 (using --passphrase-file)
       before any decryption. No plaintext tar file is ever written.
    2. Stream-decrypts through tar, first validating every tar member name
       (relative, no `..` traversal) and type (only regular files and
       directories; symlinks/hardlinks/device/fifo members are refused, so
       tablespace/linked layouts are unsupported and fail closed).
    3. Verifies decrypted plaintext-tar SHA-256/byte size against the manifest
       and verifies backup_label SHA-256, then extracts into a private staging
       directory beside --target and runs `pg_verifybackup --no-parse-wal
       <staging>`.
    4. Only after verification succeeds is staging atomically renamed to
       --target (an existing empty target directory is removed first). On
       failure staging is deleted and --target is not created/modified.
    5. The restored directory is a plain-format PG18 backup including
       backup_label, backup_manifest, and configuration; add recovery.signal
       and restore_command (for example wal_archive_crypt.sh fetch) for PITR.
       WAL is not included (--wal-method none).

verify / --verify-backup:
  --backup-dir DIR        Validate local label directory(ies). With --label,
                          validate exactly that label; without --label,
                          validate every label directory under DIR (stray
                          files/symlinks/empty sets fail closed).
  --passphrase-file FILE  Required for verify (HMAC-SHA256 recomputation over
                          ciphertext + authenticated manifest fields); missing
                          or mismatched MAC fails closed.
  --label NAME            Optional single label to validate.
  --offsite-dir DIR       Also validate offsite label manifest/object(s) and
                          cross-check record consistency with local state.
                          With --offsite-immutable (or when
                          immutable-manifest.tsv exists) validate the
                          append-only immutable manifest and require no write
                          bits on offsite objects.
  --list                  Print one verified label summary line per label.
  --check, --dry-run      Accepted for symmetry; verify is always read-only.

Environment: PG_BIN, PGHOST, PGPORT, PGUSER, PGPASSWORD, PGPASSFILE,
BASEBACKUP_DIR, BASEBACKUP_LABEL, BASEBACKUP_PASSPHRASE_FILE,
BASEBACKUP_MAC_KEY_FILE, BASEBACKUP_MAC_KMS_UNWRAP_COMMAND,
BASEBACKUP_MAC_KMS_ENVELOPE_FILE, BASEBACKUP_MAC_KEY_ID,
BASEBACKUP_OFFSITE_DIR, BASEBACKUP_OFFSITE_IMMUTABLE,
BASEBACKUP_OFFSITE_CHATTR, BASEBACKUP_CHECKPOINT, BASEBACKUP_WAL_METHOD,
OPENSSL_BIN are honored.

Limits (honest scope):
  - Passphrase-only OpenSSL AES-256-CBC + salted PBKDF2-HMAC-SHA256
    (200000 iterations) with encrypt-then-MAC HMAC-SHA256 (mac_alg and
    ciphertext_mac in manifests; default MAC key derived from the same
    passphrase file via HMAC-SHA256 domain separation, optional independent
    MAC key file or operator KMS/HSM unwrap hook via W230 v3 manifests); no
    AEAD/GCM, no built-in external KMS/HSM client, no KMS/HSM hook for the
    data-encryption key (--kms-* options are refused), and no automatic key
    rotation/re-encryption. Legacy unauthenticated manifests are refused.
    Store the passphrase and MAC key files separately; losing them makes the
    base backup unrecoverable.
  - Offsite mode is a local second directory with mode-0444 objects and
    append-only local manifests (optional `chattr +i`); it is NOT cloud
    object-lock/WORM storage or remote transport. Retention, scheduling,
    offsite shipping, and archiver monitoring remain operator-managed.
  - Tablespace symlinks and non-regular tar members are rejected; back up
    clusters without tablespaces (or use another documented mechanism).
    Cluster globals/roles are not included in a base backup; dump globals
    separately with official pg_dumpall --globals-only.
  - --wal-method none means WAL is not bundled; pair base backups with an
    external WAL archive (for example wal_archive_crypt.sh) for PITR.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${PARTIAL_FILE:-}" ] && [ -e "$PARTIAL_FILE" ]; then
        rm -f -- "$PARTIAL_FILE"
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -e "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    if [ -n "${RESTORE_WORK:-}" ] && [ -e "$RESTORE_WORK" ]; then
        rm -rf -- "$RESTORE_WORK"
    fi
    if [ -n "${STAGING_DIR:-}" ] && [ -e "$STAGING_DIR" ]; then
        rm -rf -- "$STAGING_DIR"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    if [ "$status" -ne 0 ] && [ -n "${PUBLISHED_OBJECT:-}" ] && [ -e "$PUBLISHED_OBJECT" ]; then
        rm -f -- "$PUBLISHED_OBJECT"
    fi
    if [ "$status" -ne 0 ] && [ -n "${CREATED_LABEL_DIR:-}" ] && [ -d "$CREATED_LABEL_DIR" ]; then
        rmdir -- "$CREATED_LABEL_DIR" 2>/dev/null || true
    fi
    if [ "$status" -ne 0 ] && [ -n "${CREATED_BASE_DIRS:-}" ]; then
        local d
        for d in $CREATED_BASE_DIRS; do
            rmdir -- "$d" 2>/dev/null || true
        done
    fi
    exit "$status"
}

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

mode_has_write_bits() {
    local mode=$1 num
    case "$mode" in
        ''|*[!0-7]*) return 0 ;;
    esac
    num=$((8#$mode))
    [ $((num & 8#222)) -ne 0 ]
}

lower_hex() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        die "neither sha256sum nor shasum is available"
    fi
}

sha256_stdin() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | awk '{print $1}'
    else
        die "neither sha256sum nor shasum is available"
    fi
}

resolve_hmac_helper() {
    [ -f "$HMAC_HELPER" ] && [ -r "$HMAC_HELPER" ] || die "shared HMAC helper is missing or unreadable: $HMAC_HELPER"
    command -v perl >/dev/null 2>&1 || die "perl is required for HMAC-SHA256 authentication (Digest::SHA core module)"
}

is_mac_hex() {
    case "$1" in
        ''|*[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ]
}

basebackup_mac_context() {
    local recorded=$1 label=$2 stored=$3 psha=$4 pbytes=$5 blsha=$6 csha=$7 cbytes=$8 enc=$9 key=${10} status=${11} key_source=${12:-} key_id=${13:-}
    if [ -n "$key_source" ]; then
        printf 'pgrust-basebackup-mac-v3\n'
    else
        printf 'pgrust-basebackup-mac-v2\n'
    fi
    printf 'recorded_at_utc=%s\n' "$recorded"
    printf 'backup_label=%s\n' "$label"
    printf 'stored_name=%s\n' "$stored"
    printf 'plaintext_tar_sha256=%s\n' "$(lower_hex "$psha")"
    printf 'plaintext_tar_bytes=%s\n' "$pbytes"
    printf 'backup_label_sha256=%s\n' "$(lower_hex "$blsha")"
    printf 'ciphertext_sha256=%s\n' "$(lower_hex "$csha")"
    printf 'ciphertext_bytes=%s\n' "$cbytes"
    printf 'encryption=%s\n' "$enc"
    printf 'key_id=%s\n' "$key"
    printf 'status=%s\n' "$status"
    printf 'mac_alg=%s\n' "$MAC_ALG"
    if [ -n "$key_source" ]; then
        printf 'mac_key_source=%s\n' "$key_source"
        printf 'mac_key_id=%s\n' "$key_id"
    fi
}

compute_basebackup_mac() {
    # $1=data file; context is read from stdin
    local data=$1
    resolve_hmac_helper
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        [ -n "$MAC_KEY_RESOLVED_PATH" ] && [ -f "$MAC_KEY_RESOLVED_PATH" ] && [ -r "$MAC_KEY_RESOLVED_PATH" ] \
            || die "resolved independent MAC key material is missing or unreadable"
        perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" --data "$data" --context-file -
    else
        perl "$HMAC_HELPER" --key-file "$PASSPHRASE_FILE" --key-mode passphrase --data "$data" --context-file -
    fi
}

verify_basebackup_mac() {
    # $1=data path, $2 label, rest=context fields (recorded label stored psha pbytes blsha csha cbytes enc key status mac_alg cmac source_field id_field)
    local data=$1 name=$2
    shift 2
    local recorded=$1 r_label=$2 stored=$3 psha=$4 pbytes=$5 blsha=$6 csha=$7 cbytes=$8 enc=$9 key=${10} status=${11} mac_alg=${12} cmac=${13} key_source_field=${14:-} key_id_field=${15:-}
    local rec_source rec_id
    [ "$mac_alg" = "$MAC_ALG" ] || die "missing/unsupported mac_alg for '$name' in basebackup manifest (expected $MAC_ALG)"
    is_mac_hex "$cmac" || die "missing/invalid ciphertext_mac for '$name' in basebackup manifest (expected 64 hex)"
    if [ -n "$key_source_field" ]; then
        mac_key_validate_meta "$key_source_field" "$key_id_field" || die "$MAC_KEY_ERROR for '$name'"
        rec_source=$MAC_KEY_META_SOURCE
        rec_id=$MAC_KEY_META_ID
    else
        rec_source=derived
        rec_id=none
    fi
    if [ "$rec_source" != "$MAC_KEY_RESOLVED_SOURCE" ]; then
        die "MAC key source mismatch for '$name': manifest mac_key_source=$rec_source but configured=$MAC_KEY_RESOLVED_SOURCE"
    fi
    if [ "$rec_source" = independent ] && [ "$rec_id" != "$MAC_KEY_RESOLVED_ID" ]; then
        die "MAC key id mismatch for '$name': manifest mac_key_id=$rec_id configured=$MAC_KEY_RESOLVED_ID"
    fi
    resolve_hmac_helper
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        [ -n "$MAC_KEY_RESOLVED_PATH" ] && [ -f "$MAC_KEY_RESOLVED_PATH" ] && [ -r "$MAC_KEY_RESOLVED_PATH" ] \
            || die "resolved independent MAC key material is missing or unreadable for '$name'"
        if ! basebackup_mac_context "$recorded" "$r_label" "$stored" "$psha" "$pbytes" "$blsha" "$csha" "$cbytes" "$enc" "$key" "$status" "$key_source_field" "$key_id_field" \
            | perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed for '$name' (wrong MAC key or tampered ciphertext/manifest)"
        fi
    else
        if ! basebackup_mac_context "$recorded" "$r_label" "$stored" "$psha" "$pbytes" "$blsha" "$csha" "$cbytes" "$enc" "$key" "$status" "$key_source_field" "$key_id_field" \
            | perl "$HMAC_HELPER" --key-file "$PASSPHRASE_FILE" --key-mode passphrase --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed for '$name' (wrong passphrase or tampered ciphertext/manifest)"
        fi
    fi
}

bytes_of() {
    wc -c < "$1" | tr -d ' '
}

fsync_path() {
    local path=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" <<'PY' || return 1
import os
import sys

path = sys.argv[1]
flags = os.O_RDONLY
if hasattr(os, "O_DIRECTORY") and os.path.isdir(path):
    flags |= os.O_DIRECTORY
fd = os.open(path, flags)
try:
    os.fsync(fd)
finally:
    os.close(fd)
PY
    elif command -v sync >/dev/null 2>&1; then
        sync >/dev/null 2>&1 || return 1
    fi
    return 0
}

fsync_tree() {
    local dir=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$dir" <<'PY' || return 1
import os
import sys

root = sys.argv[1]
for dirpath, _, filenames in os.walk(root):
    for name in filenames:
        p = os.path.join(dirpath, name)
        try:
            fd = os.open(p, os.O_RDONLY)
        except OSError:
            continue
        try:
            os.fsync(fd)
        except OSError:
            pass
        finally:
            os.close(fd)
    try:
        fd = os.open(dirpath, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass
PY
    else
        sync >/dev/null 2>&1 || return 1
    fi
    return 0
}

validate_label() {
    local name=$1
    if [ -z "$name" ]; then
        die "empty backup label"
    fi
    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
        die "invalid backup label '$name' (expected single path segment matching [A-Za-z0-9][A-Za-z0-9._-]{0,127})"
    fi
}

validate_timestamp() {
    local ts=$1 what=$2
    if [[ ! "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        die "invalid $what timestamp '$ts'"
    fi
}

validate_passphrase_file() {
    local file=$1 mode first_line
    if [ -z "$file" ]; then
        die "missing --passphrase-file FILE (or BASEBACKUP_PASSPHRASE_FILE); passphrase encryption is mandatory"
    fi
    if [ -L "$file" ]; then
        die "passphrase file is a symlink (refusing): $file"
    fi
    if [ ! -e "$file" ]; then
        die "passphrase file does not exist: $file"
    fi
    if [ ! -f "$file" ]; then
        die "passphrase file is not a regular file: $file"
    fi
    if [ ! -r "$file" ]; then
        die "passphrase file is not readable: $file"
    fi
    IFS= read -r first_line < "$file" || true
    if [ -z "${first_line:-}" ]; then
        die "passphrase file first line is empty: $file"
    fi
    unset first_line
    mode=$(file_mode "$file" 2>/dev/null || true)
    case "$mode" in
        ''|*[!0-7]*)
            die "cannot determine passphrase file permissions: $file"
            ;;
    esac
    if [ $((8#$mode & 8#077)) -ne 0 ]; then
        die "passphrase file permissions are $mode (must be owner-only such as 0600; group/world access refused): $file"
    fi
}

resolve_openssl() {
    if [ -n "$OPENSSL_BIN" ]; then
        if [ ! -x "$OPENSSL_BIN" ]; then
            die "OPENSSL_BIN is not executable: $OPENSSL_BIN"
        fi
    else
        if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
            die "openssl not found on PATH; install OpenSSL or set OPENSSL_BIN"
        fi
    fi
}

resolve_tool() {
    local tool=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). Point PG_BIN/--pg-bin at official PostgreSQL 18 binaries; pgrust release tarballs do not ship pg_basebackup/pg_verifybackup."
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 binaries or set PG_BIN/--pg-bin."
        fi
        printf '%s\n' "$path"
    fi
}

tool_major() {
    local tool=$1
    local version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        return 0
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    printf '%s\n' "$major"
}

check_pg_tool() {
    local tool=$1 path=$2 major line
    line=$("$path" --version 2>/dev/null) || die "failed to run '$path --version'"
    major=$(tool_major "$path")
    if [ -z "$major" ]; then
        die "could not parse PostgreSQL major version from: $line"
    fi
    if [ "$major" != 18 ]; then
        die "$tool major version $major is not supported (need PostgreSQL 18): $line"
    fi
}

resolve_existing_dir() {
    local dir=$1 what=$2 canon
    if [ -L "$dir" ]; then
        die "$what is a symlink (refusing): $dir"
    fi
    if [ ! -e "$dir" ] || [ ! -d "$dir" ]; then
        die "$what does not exist or is not a directory: $dir"
    fi
    canon=$(cd "$dir" && pwd -P) || die "cannot resolve $what: $dir"
    printf '%s\n' "$canon"
}

prepare_writable_dir() {
    local dir=$1 what=$2 canon parent
    if [ -e "$dir" ] || [ -L "$dir" ]; then
        if [ -L "$dir" ]; then
            die "$what is a symlink (refusing): $dir"
        fi
        if [ ! -d "$dir" ]; then
            die "$what exists but is not a directory: $dir"
        fi
        canon=$(cd "$dir" && pwd -P) || die "cannot resolve $what: $dir"
        if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$canon" ]; then
            die "$what is not writable: $canon"
        fi
        printf '%s\n' "$canon"
    else
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: would create $what: $dir"
            printf '%s\n' "$dir"
        else
            parent=$(dirname "$dir")
            if [ ! -d "$parent" ]; then
                mkdir -p -- "$parent" || die "cannot create parent of $what: $parent"
            fi
            mkdir -p -- "$dir" || die "cannot create $what: $dir"
            canon=$(cd "$dir" && pwd -P) || die "cannot resolve $what: $dir"
            printf '%s\n' "$canon"
        fi
    fi
}

validate_record_fields() {
    local recorded=$1 label=$2 stored=$3 psha=$4 pbytes=$5 blsha=$6 csha=$7 cbytes=$8 enc=$9 key=${10} status=${11} mac_alg=${12} cmac=${13} key_source_field=${14:-} key_id_field=${15:-}
    validate_timestamp "$recorded" "recorded_at_utc"
    validate_label "$label"
    if [ "$stored" != "$OBJECT_NAME" ]; then
        die "stored_name '$stored' does not match expected '$OBJECT_NAME'"
    fi
    if [[ ! "$psha" =~ ^[0-9a-fA-F]{64}$ ]] || [[ ! "$csha" =~ ^[0-9a-fA-F]{64}$ ]] || [[ ! "$blsha" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "invalid sha256 field in basebackup manifest for '$label'"
    fi
    case "$pbytes" in ''|*[!0-9]*) die "invalid plaintext_tar_bytes in basebackup manifest for '$label'" ;; esac
    case "$cbytes" in ''|*[!0-9]*) die "invalid ciphertext_bytes in basebackup manifest for '$label'" ;; esac
    if [ "$pbytes" -lt 1 ] || [ "$cbytes" -lt 1 ]; then
        die "zero byte count in basebackup manifest for '$label'"
    fi
    if [ "$enc" != "$ENC_MODE" ]; then
        die "unsupported encryption '$enc' in basebackup manifest for '$label' (expected $ENC_MODE)"
    fi
    if [ "$key" != "$KEY_ID" ]; then
        die "unsupported key_id '$key' in basebackup manifest for '$label' (expected $KEY_ID; passphrase-only mode)"
    fi
    if [ "$status" != "$RECORD_STATUS" ]; then
        die "invalid status '$status' in basebackup manifest for '$label' (expected $RECORD_STATUS)"
    fi
    if [ "$mac_alg" != "$MAC_ALG" ]; then
        die "missing/unsupported mac_alg '$mac_alg' in basebackup manifest for '$label' (expected $MAC_ALG)"
    fi
    if ! is_mac_hex "$cmac"; then
        die "missing/invalid ciphertext_mac in basebackup manifest for '$label' (expected 64 hex)"
    fi
    if [ -n "$key_source_field" ] || [ -n "$key_id_field" ]; then
        if [ -z "$key_source_field" ] || [ -z "$key_id_field" ]; then
            die "incomplete mac_key_source/mac_key_id fields in basebackup manifest for '$label'"
        fi
        mac_key_validate_meta "$key_source_field" "$key_id_field" || die "$MAC_KEY_ERROR in basebackup manifest for '$label'"
    fi
}

parse_manifest() {
    local manifest=$1 expected_label=${2:-}
    local tab=$'\t' re re_v3 line line_no=0 first_line
    if [ -L "$manifest" ]; then
        die "basebackup manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "basebackup manifest does not exist: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "basebackup manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$MANIFEST_FORMAT")
            MANIFEST_FORMAT_ACTIVE=$MANIFEST_FORMAT
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=$MANIFEST_FORMAT_V3")
            MANIFEST_FORMAT_ACTIVE=$MANIFEST_FORMAT_V3
            re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            die "invalid basebackup manifest header (expected '# format=$MANIFEST_FORMAT' or '# format=$MANIFEST_FORMAT_V3'): $manifest"
            ;;
    esac
    M_COUNT=0
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$MANIFEST_FORMAT_ACTIVE" = "$MANIFEST_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid basebackup manifest record at line $line_no: $manifest"
            fi
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid basebackup manifest record at line $line_no: $manifest"
            fi
        fi
        local f_recorded f_label f_stored f_psha f_pbytes f_blsha f_csha f_cbytes f_enc f_key f_status f_mac_alg f_cmac f_source f_id
        f_recorded=${BASH_REMATCH[1]}
        f_label=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_psha=$(lower_hex "${BASH_REMATCH[4]}")
        f_pbytes=${BASH_REMATCH[5]}
        f_blsha=$(lower_hex "${BASH_REMATCH[6]}")
        f_csha=$(lower_hex "${BASH_REMATCH[7]}")
        f_cbytes=${BASH_REMATCH[8]}
        f_enc=${BASH_REMATCH[9]}
        f_key=${BASH_REMATCH[10]}
        f_status=${BASH_REMATCH[11]}
        f_mac_alg=${BASH_REMATCH[12]}
        f_cmac=$(lower_hex "${BASH_REMATCH[13]}")
        if [ "$MANIFEST_FORMAT_ACTIVE" = "$MANIFEST_FORMAT_V3" ]; then
            f_source=${BASH_REMATCH[14]}
            f_id=${BASH_REMATCH[15]}
        else
            f_source=""
            f_id=""
        fi
        validate_record_fields "$f_recorded" "$f_label" "$f_stored" "$f_psha" "$f_pbytes" "$f_blsha" "$f_csha" "$f_cbytes" "$f_enc" "$f_key" "$f_status" "$f_mac_alg" "$f_cmac" "$f_source" "$f_id"
        if [ -n "$expected_label" ] && [ "$f_label" != "$expected_label" ]; then
            die "basebackup manifest record label '$f_label' does not match expected '$expected_label': $manifest"
        fi
        M_COUNT=$((M_COUNT + 1))
        if [ "$M_COUNT" -gt 1 ]; then
            die "basebackup manifest contains duplicate/extra records (expected exactly one): $manifest"
        fi
        M_RECORDED=$f_recorded
        M_LABEL=$f_label
        M_STORED=$f_stored
        M_PSHA=$f_psha
        M_PBYTES=$f_pbytes
        M_BLSHA=$f_blsha
        M_CSHA=$f_csha
        M_CBYTES=$f_cbytes
        M_ENC=$f_enc
        M_KEY=$f_key
        M_STATUS=$f_status
        M_MAC_ALG=$f_mac_alg
        M_CMAC=$f_cmac
        M_MAC_SOURCE=$f_source
        M_MAC_ID=$f_id
    done < "$manifest"
    if [ "$M_COUNT" -ne 1 ]; then
        die "basebackup manifest must contain exactly one record (found $M_COUNT): $manifest"
    fi
}

parse_immutable_manifest() {
    local dir=$1 expected_label=${2:-}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME"
    local tab=$'\t' re line line_no=0 first_line
    if [ -L "$manifest" ]; then
        die "immutable basebackup manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "immutable basebackup manifest not found: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "immutable basebackup manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$IMMUTABLE_MANIFEST_FORMAT")
            IMMUTABLE_MANIFEST_FORMAT_ACTIVE=$IMMUTABLE_MANIFEST_FORMAT
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}(0?[0-7]{3,4})${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=$IMMUTABLE_MANIFEST_FORMAT_V3")
            IMMUTABLE_MANIFEST_FORMAT_ACTIVE=$IMMUTABLE_MANIFEST_FORMAT_V3
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}(0?[0-7]{3,4})${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            die "invalid immutable basebackup manifest header (expected '# format=$IMMUTABLE_MANIFEST_FORMAT' or '# format=$IMMUTABLE_MANIFEST_FORMAT_V3'): $manifest"
            ;;
    esac
    I_COUNT=0
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [[ ! "$line" =~ $re ]]; then
            die "invalid immutable basebackup manifest record at line $line_no: $manifest"
        fi
        local f_verified f_label f_stored f_csha f_cbytes f_enc f_key f_mode f_mac_alg f_cmac f_source f_id
        f_verified=${BASH_REMATCH[1]}
        f_label=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_csha=$(lower_hex "${BASH_REMATCH[4]}")
        f_cbytes=${BASH_REMATCH[5]}
        f_enc=${BASH_REMATCH[6]}
        f_key=${BASH_REMATCH[7]}
        f_mode=${BASH_REMATCH[8]}
        f_mac_alg=${BASH_REMATCH[9]}
        f_cmac=$(lower_hex "${BASH_REMATCH[10]}")
        if [ "$IMMUTABLE_MANIFEST_FORMAT_ACTIVE" = "$IMMUTABLE_MANIFEST_FORMAT_V3" ]; then
            f_source=${BASH_REMATCH[11]}
            f_id=${BASH_REMATCH[12]}
        else
            f_source=""
            f_id=""
        fi
        validate_timestamp "$f_verified" "verified_at_utc"
        validate_label "$f_label"
        if [ -n "$expected_label" ] && [ "$f_label" != "$expected_label" ]; then
            die "immutable manifest record label '$f_label' does not match expected '$expected_label': $manifest"
        fi
        if [ "$f_stored" != "$OBJECT_NAME" ]; then
            die "immutable manifest stored_name '$f_stored' does not match expected '$OBJECT_NAME'"
        fi
        if [ "$f_enc" != "$ENC_MODE" ] || [ "$f_key" != "$KEY_ID" ]; then
            die "unsupported encryption/key_id in immutable basebackup manifest for '$f_label'"
        fi
        if [ "$f_mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$f_cmac"; then
            die "missing/invalid mac_alg or ciphertext_mac in immutable basebackup manifest for '$f_label'"
        fi
        if [ -n "$f_source" ] || [ -n "$f_id" ]; then
            mac_key_validate_meta "$f_source" "$f_id" || die "$MAC_KEY_ERROR in immutable basebackup manifest for '$f_label'"
        fi
        if mode_has_write_bits "$f_mode"; then
            die "immutable manifest record has write bits (mode $f_mode) for '$f_label'"
        fi
        I_COUNT=$((I_COUNT + 1))
        if [ "$I_COUNT" -gt 1 ]; then
            die "immutable basebackup manifest contains duplicate/extra records (expected exactly one): $manifest"
        fi
        I_VERIFIED=$f_verified
        I_LABEL=$f_label
        I_STORED=$f_stored
        I_CSHA=$f_csha
        I_CBYTES=$f_cbytes
        I_ENC=$f_enc
        I_KEY=$f_key
        I_MODE=$f_mode
        I_MAC_ALG=$f_mac_alg
        I_CMAC=$f_cmac
        I_MAC_SOURCE=$f_source
        I_MAC_ID=$f_id
    done < "$manifest"
    if [ "$I_COUNT" -ne 1 ]; then
        die "immutable basebackup manifest must contain exactly one record (found $I_COUNT): $manifest"
    fi
}

manifest_record_line() {
    if [ -n "$M_MAC_SOURCE" ] || [ -n "$M_MAC_ID" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" \
            "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_ALG" "$M_CMAC" \
            "$M_MAC_SOURCE" "$M_MAC_ID"
    else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" \
            "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_ALG" "$M_CMAC"
    fi
}

write_manifest_new() {
    local dir=$1 manifest=$2 line=$3 tmp line_fields
    if [ -L "$manifest" ]; then
        die "manifest is a symlink: $manifest"
    fi
    if [ -e "$manifest" ]; then
        die "manifest already exists (refusing to overwrite): $manifest"
    fi
    tmp=$(mktemp "$dir/.${MANIFEST_NAME}.new.XXXXXX") || die "cannot create temporary manifest in $dir"
    IFS=$'\t' read -r -a line_fields <<< "$line"
    {
        if [ "${#line_fields[@]}" -eq 15 ]; then
            printf '# format=%s\n' "$MANIFEST_FORMAT_V3"
            printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
        elif [ "${#line_fields[@]}" -eq 13 ]; then
            printf '# format=%s\n' "$MANIFEST_FORMAT"
            printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        else
            die "internal error: unexpected basebackup manifest record field count ${#line_fields[@]}"
        fi
        printf '%s\n' "$line"
    } > "$tmp" || die "cannot write temporary manifest: $tmp"
    chmod 600 "$tmp" 2>/dev/null || true
    fsync_path "$tmp" || die "failed to fsync temporary manifest: $tmp"
    if [ -e "$manifest" ] || [ -L "$manifest" ]; then
        rm -f -- "$tmp"
        die "manifest appeared concurrently; refusing to overwrite: $manifest"
    fi
    if ! ln -- "$tmp" "$manifest" 2>/dev/null; then
        rm -f -- "$tmp"
        die "cannot publish manifest atomically (exists/concurrent conflict): $manifest"
    fi
    rm -f -- "$tmp"
    fsync_path "$dir" || die "failed to fsync manifest directory: $dir"
}

validate_label_dir_entries() {
    local dir=$1 allow_immutable=$2
    local path base
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        if [ "$base" = "$MANIFEST_NAME" ] || [ "$base" = "$OBJECT_NAME" ]; then
            continue
        fi
        if [ "$allow_immutable" -eq 1 ] && [ "$base" = "$IMMUTABLE_MANIFEST_NAME" ]; then
            continue
        fi
        if [ -L "$path" ]; then
            die "unexpected symlink in basebackup label directory: $path"
        fi
        if [ ! -f "$path" ]; then
            die "unexpected non-regular entry in basebackup label directory: $path"
        fi
        die "unaccounted file in basebackup label directory: $path"
    done <<EOF
$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
}

verify_local_label() {
    local backup_root=$1 label=$2
    local label_dir="$backup_root/$label"
    local manifest="$label_dir/$MANIFEST_NAME"
    local obj actual_sha actual_bytes
    if [ -L "$label_dir" ]; then
        die "label directory is a symlink (refusing): $label_dir"
    fi
    if [ ! -d "$label_dir" ]; then
        die "label directory does not exist or is not a directory: $label_dir"
    fi
    validate_label_dir_entries "$label_dir" 0
    parse_manifest "$manifest" "$label"
    obj="$label_dir/$M_STORED"
    if [ -L "$obj" ]; then
        die "encrypted basebackup object is a symlink: $obj"
    fi
    if [ ! -f "$obj" ] || [ ! -r "$obj" ]; then
        die "encrypted basebackup object is missing or not readable: $obj"
    fi
    actual_sha=$(sha256_file "$obj") || die "failed to hash encrypted basebackup object: $obj"
    actual_sha=$(lower_hex "$actual_sha")
    if [ "$actual_sha" != "$M_CSHA" ]; then
        die "ciphertext sha256 mismatch for '$label': manifest=$M_CSHA actual=$actual_sha"
    fi
    actual_bytes=$(bytes_of "$obj")
    if [ "$actual_bytes" != "$M_CBYTES" ]; then
        die "ciphertext bytes mismatch for '$label': manifest=$M_CBYTES actual=$actual_bytes"
    fi
    verify_basebackup_mac "$obj" "$label" "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_ALG" "$M_CMAC" "$M_MAC_SOURCE" "$M_MAC_ID"
}

verify_offsite_label() {
    local off_root=$1 label=$2 require_immutable=$3
    local label_dir="$off_root/$label"
    local manifest="$label_dir/$MANIFEST_NAME"
    local obj actual_sha actual_bytes immutable_mode=0 mode
    if [ -L "$label_dir" ]; then
        die "offsite label directory is a symlink (refusing): $label_dir"
    fi
    if [ ! -d "$label_dir" ]; then
        die "offsite label directory does not exist or is not a directory: $label_dir"
    fi
    if [ "$require_immutable" -eq 1 ] || [ -e "$label_dir/$IMMUTABLE_MANIFEST_NAME" ] || [ -L "$label_dir/$IMMUTABLE_MANIFEST_NAME" ]; then
        immutable_mode=1
    fi
    validate_label_dir_entries "$label_dir" "$immutable_mode"
    parse_manifest "$manifest" "$label"
    obj="$label_dir/$M_STORED"
    if [ -L "$obj" ]; then
        die "offsite encrypted basebackup object is a symlink: $obj"
    fi
    if [ ! -f "$obj" ] || [ ! -r "$obj" ]; then
        die "offsite encrypted basebackup object is missing or not readable: $obj"
    fi
    if [ "$immutable_mode" -eq 1 ]; then
        mode=$(file_mode "$obj") || die "cannot stat offsite encrypted basebackup object: $obj"
        if mode_has_write_bits "$mode"; then
            die "immutable offsite basebackup object has write bits (mode $mode): $obj"
        fi
    fi
    actual_sha=$(sha256_file "$obj") || die "failed to hash offsite encrypted basebackup object: $obj"
    actual_sha=$(lower_hex "$actual_sha")
    if [ "$actual_sha" != "$M_CSHA" ]; then
        die "offsite ciphertext sha256 mismatch for '$label': manifest=$M_CSHA actual=$actual_sha"
    fi
    actual_bytes=$(bytes_of "$obj")
    if [ "$actual_bytes" != "$M_CBYTES" ]; then
        die "offsite ciphertext bytes mismatch for '$label': manifest=$M_CBYTES actual=$actual_bytes"
    fi
    verify_basebackup_mac "$obj" "$label" "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_ALG" "$M_CMAC" "$M_MAC_SOURCE" "$M_MAC_ID"
    if [ "$immutable_mode" -eq 1 ]; then
        parse_immutable_manifest "$label_dir" "$label"
        if [ -z "$I_VERIFIED" ]; then
            die "immutable basebackup manifest missing verified_at_utc for '$label'"
        fi
        if [ "$I_LABEL" != "$label" ] || [ "$I_STORED" != "$M_STORED" ] || [ "$I_CSHA" != "$M_CSHA" ] || [ "$I_CBYTES" != "$M_CBYTES" ] || [ "$I_ENC" != "$M_ENC" ] || [ "$I_KEY" != "$M_KEY" ] || [ "$I_MAC_ALG" != "$M_MAC_ALG" ] || [ "$I_CMAC" != "$M_CMAC" ] || [ "$I_MAC_SOURCE" != "$M_MAC_SOURCE" ] || [ "$I_MAC_ID" != "$M_MAC_ID" ]; then
            die "immutable basebackup manifest record does not match offsite manifest for '$label'"
        fi
    fi
}

immutable_precheck_conflict() {
    local label_dir=$1 label=$2 csha=$3 cbytes=$4 enc=$5 key=$6 mac_alg=${7:-} cmac=${8:-} source=${9:-} id=${10:-}
    local manifest="$label_dir/$IMMUTABLE_MANIFEST_NAME"
    local existing_source existing_id
    I_RECORD_EXISTS=0
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
        return 0
    fi
    IMMUTABLE_MANIFEST_FORMAT_ACTIVE=""
    parse_immutable_manifest "$label_dir" "$label"
    existing_source=$I_MAC_SOURCE
    existing_id=$I_MAC_ID
    if [ "$IMMUTABLE_MANIFEST_FORMAT_ACTIVE" = "$IMMUTABLE_MANIFEST_FORMAT" ]; then
        existing_source=""
        existing_id=""
    fi
    if [ "$I_CSHA" != "$csha" ] || [ "$I_CBYTES" != "$cbytes" ] || [ "$I_ENC" != "$enc" ] || [ "$I_KEY" != "$key" ] || [ "$I_MAC_ALG" != "$mac_alg" ] || [ "$I_CMAC" != "$(lower_hex "$cmac")" ] || [ "$existing_source" != "$source" ] || [ "$existing_id" != "$id" ] || mode_has_write_bits "$I_MODE"; then
        die "conflicting immutable basebackup manifest record for '$label' (stored object sha256=$I_CSHA bytes=$I_CBYTES); refusing to overwrite immutable record"
    fi
    I_RECORD_EXISTS=1
}

immutable_append_record() {
    local dir=$1 label=$2 stored=$3 csha=$4 cbytes=$5 enc=$6 key=$7 mode=$8 mac_alg=$9 cmac=${10} source=${11:-} id=${12:-}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME" verified_at existing_fmt
    if [ -L "$manifest" ]; then
        die "immutable basebackup manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        if [ -n "$source" ] || [ -n "$id" ]; then
            {
                printf '# format=%s\n' "$IMMUTABLE_MANIFEST_FORMAT_V3"
                printf '# verified_at_utc\tbackup_label\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            } > "$manifest" || die "cannot create immutable basebackup manifest: $manifest"
        else
            {
                printf '# format=%s\n' "$IMMUTABLE_MANIFEST_FORMAT"
                printf '# verified_at_utc\tbackup_label\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\n'
            } > "$manifest" || die "cannot create immutable basebackup manifest: $manifest"
        fi
        chmod 600 "$manifest" 2>/dev/null || true
    fi
    IFS= read -r existing_fmt < "$manifest" || true
    verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [ "$existing_fmt" = "# format=$IMMUTABLE_MANIFEST_FORMAT_V3" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$label" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mode" "$mac_alg" "$cmac" "$source" "$id" >> "$manifest" \
            || die "cannot append immutable basebackup manifest record: $manifest"
    elif [ "$existing_fmt" = "# format=$IMMUTABLE_MANIFEST_FORMAT" ]; then
        if [ -n "$source" ] || [ -n "$id" ]; then
            die "existing immutable basebackup manifest uses '$IMMUTABLE_MANIFEST_FORMAT' without MAC key source/id columns; cannot append independent MAC-key record: $manifest"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$label" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mode" "$mac_alg" "$cmac" >> "$manifest" \
            || die "cannot append immutable basebackup manifest record: $manifest"
    else
        die "invalid immutable basebackup manifest header: $manifest"
    fi
    fsync_path "$manifest" || die "failed to fsync immutable basebackup manifest: $manifest"
    fsync_path "$dir" || die "failed to fsync offsite directory after immutable manifest append: $dir"
}

immutable_apply_chattr() {
    local f=$1
    if ! command -v chattr >/dev/null 2>&1; then
        warn "--offsite-chattr requested but chattr is unavailable; filesystem immutable (+i) flag not set (file remains mode 0444)"
        return 0
    fi
    if chattr +i "$f" 2>/dev/null; then
        info "chattr +i applied: $f"
    else
        warn "chattr +i failed or is unsupported for $f; filesystem immutable (+i) flag not set (file remains mode 0444)"
    fi
}

ensure_readonly_file() {
    local path=$1 mode
    if [ -L "$path" ]; then
        die "refusing to mark symlink read-only: $path"
    fi
    [ -f "$path" ] || die "cannot mark missing/non-regular file read-only: $path"
    mode=$(file_mode "$path") || die "cannot stat file: $path"
    if mode_has_write_bits "$mode"; then
        chmod 0444 "$path" || die "cannot chmod 0444 immutable offsite file: $path"
    fi
    mode=$(file_mode "$path") || die "cannot stat file: $path"
    if mode_has_write_bits "$mode"; then
        die "immutable offsite file still has write bits (mode $mode): $path"
    fi
}

offsite_copy_verified() {
    local src=$1 dest=$2 expected_sha=$3 expected_bytes=$4 label=$5
    local off_dir=$6 immutable=${7:-0} tmp actual actual_bytes mode
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ -L "$dest" ]; then
            die "refusing to overwrite symlink offsite path: $dest"
        fi
        if [ ! -f "$dest" ]; then
            die "refusing to overwrite non-regular offsite path: $dest"
        fi
        actual=$(sha256_file "$dest") || die "failed to hash existing offsite $label: $dest"
        actual=$(lower_hex "$actual")
        actual_bytes=$(bytes_of "$dest")
        if [ "$actual" = "$expected_sha" ] && [ "$actual_bytes" = "$expected_bytes" ]; then
            mode=$(file_mode "$dest") || die "cannot stat existing offsite $label: $dest"
            if [ "$immutable" -eq 1 ] && mode_has_write_bits "$mode"; then
                die "immutable offsite $label already exists with write bits (mode $mode): $dest"
            fi
            info "offsite $label already present and identical; not overwriting: $dest"
            return 0
        fi
        die "refusing to overwrite existing differing offsite $label: $dest"
    fi
    tmp=$(mktemp "$off_dir/.$(basename "$dest").partial.XXXXXX") || die "cannot create temporary file in offsite directory: $off_dir"
    PARTIAL_FILE=$tmp
    cp -- "$src" "$tmp" || die "failed to stage offsite $label"
    chmod 600 "$tmp" 2>/dev/null || true
    fsync_path "$tmp" || die "failed to fsync offsite staging file for $label"
    actual=$(sha256_file "$tmp") || die "failed to hash staged offsite $label"
    actual=$(lower_hex "$actual")
    actual_bytes=$(bytes_of "$tmp")
    if [ "$actual" != "$expected_sha" ] || [ "$actual_bytes" != "$expected_bytes" ]; then
        rm -f -- "$tmp"
        PARTIAL_FILE=""
        die "offsite $label checksum mismatch while staging: expected $expected_sha/$expected_bytes got $actual/$actual_bytes"
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        rm -f -- "$tmp"
        PARTIAL_FILE=""
        die "refusing to overwrite offsite $label that appeared concurrently: $dest"
    fi
    if ! ln -- "$tmp" "$dest" 2>/dev/null; then
        rm -f -- "$tmp"
        PARTIAL_FILE=""
        die "cannot publish offsite $label atomically (exists/concurrent conflict): $dest"
    fi
    rm -f -- "$tmp"
    PARTIAL_FILE=""
    if [ "$immutable" -eq 1 ]; then
        ensure_readonly_file "$dest"
    fi
    fsync_path "$off_dir" || die "failed to fsync offsite directory after publishing $label"
    actual=$(sha256_file "$dest") || die "failed to hash offsite $label after publish"
    actual=$(lower_hex "$actual")
    if [ "$actual" != "$expected_sha" ]; then
        die "offsite $label checksum verification failed after publish: expected $expected_sha got $actual"
    fi
}

cross_check_local_offsite_record() {
    local label=$1 l_rec=$2 l_lab=$3 l_st=$4 l_ps=$5 l_pb=$6 l_bl=$7 l_cs=$8 l_cb=$9 l_en=${10} l_ke=${11} l_sta=${12} l_mac_alg=${13} l_cmac=${14} l_source=${15:-} l_id=${16:-}
    if [ "$l_lab" != "$M_LABEL" ] || [ "$l_st" != "$M_STORED" ] || [ "$l_ps" != "$M_PSHA" ] || [ "$l_pb" != "$M_PBYTES" ] || [ "$l_bl" != "$M_BLSHA" ] || [ "$l_cs" != "$M_CSHA" ] || [ "$l_cb" != "$M_CBYTES" ] || [ "$l_en" != "$M_ENC" ] || [ "$l_ke" != "$M_KEY" ] || [ "$l_sta" != "$M_STATUS" ] || [ "$l_rec" != "$M_RECORDED" ] || [ "$l_mac_alg" != "$M_MAC_ALG" ] || [ "$l_cmac" != "$M_CMAC" ] || [ "$l_source" != "$M_MAC_SOURCE" ] || [ "$l_id" != "$M_MAC_ID" ]; then
        die "local and offsite basebackup manifests disagree for label '$label'"
    fi
}

publish_offsite() {
    local label=$1 local_obj=$2 local_recorded=$3 local_label=$4 local_stored=$5 local_psha=$6 local_pbytes=$7 local_blsha=$8 local_csha=$9 local_cbytes=${10} local_enc=${11} local_key=${12} local_status=${13} local_mac_alg=${14} local_cmac=${15} local_source=${16:-} local_id=${17:-}
    local off_label_dir="$OFFSITE_CANON/$label"
    local line off_obj tmp actual mode
    line=$(manifest_record_line)
    off_label_dir="$OFFSITE_CANON/$label"

    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        if [ -e "$off_label_dir/$IMMUTABLE_MANIFEST_NAME" ] || [ -L "$off_label_dir/$IMMUTABLE_MANIFEST_NAME" ]; then
            immutable_precheck_conflict "$off_label_dir" "$label" "$local_csha" "$local_cbytes" "$local_enc" "$local_key" "$local_mac_alg" "$local_cmac" "$local_source" "$local_id"
        fi
    fi
    if [ -e "$off_label_dir/$MANIFEST_NAME" ] || [ -L "$off_label_dir/$MANIFEST_NAME" ]; then
        if [ -L "$off_label_dir/$MANIFEST_NAME" ]; then
            die "offsite manifest is a symlink: $off_label_dir/$MANIFEST_NAME"
        fi
        local expected_fmt
        if [ -n "$local_source" ] || [ -n "$local_id" ]; then expected_fmt=$MANIFEST_FORMAT_V3; else expected_fmt=$MANIFEST_FORMAT; fi
        parse_manifest "$off_label_dir/$MANIFEST_NAME" "$label"
        if [ "$MANIFEST_FORMAT_ACTIVE" != "$expected_fmt" ]; then
            die "offsite basebackup manifest format '$MANIFEST_FORMAT_ACTIVE' does not match expected '$expected_fmt' for label '$label'"
        fi
        cross_check_local_offsite_record "$label" "$local_recorded" "$local_label" "$local_stored" "$local_psha" "$local_pbytes" "$local_blsha" "$local_csha" "$local_cbytes" "$local_enc" "$local_key" "$local_status" "$local_mac_alg" "$local_cmac" "$local_source" "$local_id"
    fi
    if [ -e "$off_label_dir" ] || [ -L "$off_label_dir" ]; then
        if [ -L "$off_label_dir" ]; then
            die "offsite label directory is a symlink (refusing): $off_label_dir"
        fi
        if [ ! -d "$off_label_dir" ]; then
            die "offsite label path exists but is not a directory: $off_label_dir"
        fi
        validate_label_dir_entries "$off_label_dir" "$OFFSITE_IMMUTABLE"
    else
        mkdir -- "$off_label_dir" || die "cannot create offsite label directory: $off_label_dir"
    fi
    off_obj="$off_label_dir/$local_stored"
    offsite_copy_verified "$local_obj" "$off_obj" "$local_csha" "$local_cbytes" "basebackup object" "$off_label_dir" "$OFFSITE_IMMUTABLE"
    if [ ! -e "$off_label_dir/$MANIFEST_NAME" ] && [ ! -L "$off_label_dir/$MANIFEST_NAME" ]; then
        write_manifest_new "$off_label_dir" "$off_label_dir/$MANIFEST_NAME" "$line"
    fi
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        ensure_readonly_file "$off_obj"
        fsync_path "$off_label_dir" || die "failed to fsync offsite label directory after chmod 0444"
        if [ "${I_RECORD_EXISTS:-0}" -eq 0 ]; then
            immutable_append_record "$off_label_dir" "$label" "$local_stored" "$local_csha" "$local_cbytes" "$local_enc" "$local_key" "0444" "$local_mac_alg" "$local_cmac" "$local_source" "$local_id"
        else
            info "immutable manifest record already present for $label; not appending duplicate"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            immutable_apply_chattr "$off_obj"
        fi
        mode=$(file_mode "$off_obj")
        info "offsite immutable basebackup verified: $off_obj (mode=$mode sha256=$local_csha bytes=$local_cbytes mac_alg=$local_mac_alg manifest=$IMMUTABLE_MANIFEST_NAME)"
    else
        info "offsite basebackup verified: $off_obj (sha256=$local_csha bytes=$local_cbytes)"
    fi
}

validate_offsite_base_dir() {
    local resolved offsite_new=0
    if [ -z "$OFFSITE_DIR" ]; then
        return 0
    fi
    if [ ! -e "$OFFSITE_DIR" ] && [ ! -L "$OFFSITE_DIR" ]; then
        offsite_new=1
    fi
    resolved=$(prepare_writable_dir "$OFFSITE_DIR" "offsite directory")
    if [ "$offsite_new" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        CREATED_BASE_DIRS="${CREATED_BASE_DIRS}${resolved}"$'\n'
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ -n "$BACKUP_CANON" ] && [ "$resolved" = "$BACKUP_CANON" ]; then
        die "offsite directory must differ from backup directory: $OFFSITE_DIR"
    fi
    if [ "$DRY_RUN" -eq 1 ] && [ -n "$BACKUP_CANON" ] && [ -e "$OFFSITE_DIR" ] && [ -e "$BACKUP_DIR" ]; then
        local a o
        a=$(cd "$BACKUP_DIR" 2>/dev/null && pwd -P || printf '%s' "$BACKUP_DIR")
        o=$(cd "$OFFSITE_DIR" 2>/dev/null && pwd -P || printf '%s' "$OFFSITE_DIR")
        if [ "$a" = "$o" ]; then
            die "offsite directory must differ from backup directory: $OFFSITE_DIR"
        fi
    fi
    OFFSITE_CANON=$resolved
}

backup_mode() {
    local pg_basebackup pg_verifybackup label_dir manifest record_line
    local plain_dir tar_path tmp cipher_sha cipher_bytes cipher_mac plain_sha plain_bytes bl_sha
    local actual_sha actual_bytes

    [ -n "$LABEL" ] || usage_error "backup requires --label NAME (or BASEBACKUP_LABEL)"
    validate_label "$LABEL"
    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_openssl
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    pg_basebackup=$(resolve_tool pg_basebackup)
    check_pg_tool pg_basebackup "$pg_basebackup"
    pg_verifybackup=$(resolve_tool pg_verifybackup)
    check_pg_tool pg_verifybackup "$pg_verifybackup"

    local backup_new=0
    if [ ! -e "$BACKUP_DIR" ] && [ ! -L "$BACKUP_DIR" ]; then
        backup_new=1
    fi
    BACKUP_CANON=$(prepare_writable_dir "$BACKUP_DIR" "backup directory")
    if [ "$backup_new" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        CREATED_BASE_DIRS="${CREATED_BASE_DIRS}${BACKUP_CANON}"$'\n'
    fi
    label_dir="$BACKUP_CANON/$LABEL"
    if [ "$DRY_RUN" -eq 1 ] && [ ! -e "$BACKUP_DIR" ]; then
        BACKUP_CANON=$BACKUP_DIR
        label_dir="$BACKUP_CANON/$LABEL"
    fi
    if [ -n "$OFFSITE_DIR" ]; then
        validate_offsite_base_dir
    fi

    if [ -L "$label_dir" ]; then
        die "label directory is a symlink (refusing): $label_dir"
    fi
    if [ -e "$label_dir" ] && [ ! -d "$label_dir" ]; then
        die "label path exists but is not a directory: $label_dir"
    fi
    manifest="$label_dir/$MANIFEST_NAME"
    if [ -e "$manifest" ] || [ -L "$manifest" ]; then
        if [ "$DRY_RUN" -eq 1 ] && [ -L "$label_dir" ]; then
            die "label directory is a symlink (refusing): $label_dir"
        fi
        if [ -L "$label_dir" ]; then
            die "label directory is a symlink (refusing): $label_dir"
        fi
        if [ ! -d "$label_dir" ]; then
            die "label directory does not exist or is not a directory: $label_dir"
        fi
        verify_local_label "$BACKUP_CANON" "$LABEL"
        local id_rec=$M_RECORDED id_lab=$M_LABEL id_st=$M_STORED id_ps=$M_PSHA id_pb=$M_PBYTES id_bl=$M_BLSHA id_cs=$M_CSHA id_cb=$M_CBYTES id_en=$M_ENC id_ke=$M_KEY id_sta=$M_STATUS id_ma=$M_MAC_ALG id_cm=$M_CMAC id_msource=$M_MAC_SOURCE id_mid=$M_MAC_ID
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: validation OK (existing backup label '$LABEL' is valid and idempotent)"
            if [ -n "$OFFSITE_DIR" ]; then
                if [ -e "$OFFSITE_CANON/$LABEL" ]; then
                    if [ -L "$OFFSITE_CANON/$LABEL" ]; then
                        die "offsite label directory is a symlink (refusing): $OFFSITE_CANON/$LABEL"
                    fi
                    verify_offsite_label "$OFFSITE_CANON" "$LABEL" "$OFFSITE_IMMUTABLE"
                    cross_check_local_offsite_record "$LABEL" "$id_rec" "$id_lab" "$id_st" "$id_ps" "$id_pb" "$id_bl" "$id_cs" "$id_cb" "$id_en" "$id_ke" "$id_sta" "$id_ma" "$id_cm" "$id_msource" "$id_mid"
                else
                    info "dry-run: would replicate verified backup to offsite directory: $OFFSITE_CANON/$LABEL"
                fi
            fi
            return 0
        fi
        if [ -n "$OFFSITE_DIR" ]; then
            publish_offsite "$LABEL" "$label_dir/$id_st" "$id_rec" "$id_lab" "$id_st" "$id_ps" "$id_pb" "$id_bl" "$id_cs" "$id_cb" "$id_en" "$id_ke" "$id_sta" "$id_ma" "$id_cm" "$id_msource" "$id_mid"
        fi
        info "basebackup label '$LABEL' already present and valid; idempotent (no new backup)"
        return 0
    fi
    if [ -e "$label_dir" ] || [ -L "$label_dir" ]; then
        if [ -L "$label_dir" ]; then
            die "label directory is a symlink (refusing): $label_dir"
        fi
        if [ -n "$(find "$label_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
            die "existing label directory without manifest (orphan content; refusing overwrite): $label_dir"
        fi
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        if [ -n "$OFFSITE_DIR" ] && [ -e "$OFFSITE_CANON/$LABEL" ]; then
            if [ -L "$OFFSITE_CANON/$LABEL" ]; then
                die "offsite label directory is a symlink (refusing): $OFFSITE_CANON/$LABEL"
            fi
            if [ -n "$(find "$OFFSITE_CANON/$LABEL" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
                die "offsite label directory already has content; refusing to create a new differing backup under label '$LABEL'"
            fi
        fi
        info "dry-run: validation OK"
        info "dry-run: would take pg_basebackup label=$LABEL into temp plaintext workdir, run pg_verifybackup, tar, and encrypt -> $label_dir/$OBJECT_NAME"
        info "dry-run: encryption=$ENC_MODE cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST key_id=$KEY_ID mac_alg=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID (passphrase file configured, value not printed)"
        if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
            info "dry-run: would publish $label_dir/$MANIFEST_NAME (format=$MANIFEST_FORMAT_V3)"
        else
            info "dry-run: would publish $label_dir/$MANIFEST_NAME (format=$MANIFEST_FORMAT)"
        fi
        if [ -n "$OFFSITE_DIR" ]; then
            info "dry-run: would replicate verified encrypted basebackup to offsite label directory: $OFFSITE_CANON/$LABEL"
            if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
                info "dry-run: offsite immutable mode: object chmod 0444, directory fsync, append-only $IMMUTABLE_MANIFEST_NAME (format=$IMMUTABLE_MANIFEST_FORMAT)"
                if [ "$OFFSITE_CHATTR" -eq 1 ]; then
                    info "dry-run: --offsite-chattr requested (warns honestly if unsupported)"
                fi
            fi
        fi
        return 0
    fi

    # Refuse existing offsite content under a fresh local label (conflict).
    if [ -n "$OFFSITE_DIR" ] && [ -e "$OFFSITE_CANON/$LABEL" ]; then
        if [ -L "$OFFSITE_CANON/$LABEL" ]; then
            die "offsite label directory is a symlink (refusing): $OFFSITE_CANON/$LABEL"
        fi
        if [ ! -d "$OFFSITE_CANON/$LABEL" ]; then
            die "offsite label path exists but is not a directory: $OFFSITE_CANON/$LABEL"
        fi
        if [ -n "$(find "$OFFSITE_CANON/$LABEL" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
            die "offsite label directory already has content; refusing to create a new differing backup under label '$LABEL'"
        fi
    fi

    if [ ! -e "$label_dir" ]; then
        mkdir -- "$label_dir" || die "cannot create label directory: $label_dir"
        CREATED_LABEL_DIR=$label_dir
    fi

    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-basebackup-work.XXXXXX") || die "cannot create private temporary work directory"
    chmod 700 "$WORK_DIR" || die "cannot secure private work directory"
    plain_dir="$WORK_DIR/plain"
    tar_path="$WORK_DIR/basebackup.tar"

    local conn_args=()
    if [ -n "$HOST" ]; then
        conn_args+=(-h "$HOST")
    fi
    if [ -n "$PORT" ]; then
        conn_args+=(-p "$PORT")
    fi
    if [ -n "$DBUSER" ]; then
        conn_args+=(-U "$DBUSER")
    fi
    info "taking basebackup label=$LABEL (pg_basebackup -w -X none -c $CHECKPOINT_MODE)"
    if ! "$pg_basebackup" -w -X none -c "$CHECKPOINT_MODE" -l "$LABEL" -D "$plain_dir" ${conn_args[@]+"${conn_args[@]}"}; then
        die "pg_basebackup failed; plaintext workdir will be removed"
    fi
    if [ -L "$plain_dir" ] || [ ! -d "$plain_dir" ]; then
        die "pg_basebackup did not create a plain backup directory"
    fi
    local req
    for req in PG_VERSION backup_label backup_manifest; do
        if [ -L "$plain_dir/$req" ] || [ ! -f "$plain_dir/$req" ] || [ ! -s "$plain_dir/$req" ]; then
            die "base backup is missing expected regular non-empty file: $req"
        fi
    done
    local links
    links=$(find "$plain_dir" -type l -print 2>/dev/null | LC_ALL=C sort)
    if [ -n "$links" ]; then
        die "base backup contains symlinks (tablespace/linked layouts are unsupported; refusing): $links"
    fi
    if ! "$pg_verifybackup" --no-parse-wal "$plain_dir"; then
        die "pg_verifybackup failed on plaintext base backup (fail closed); nothing published"
    fi
    bl_sha=$(sha256_file "$plain_dir/backup_label") || die "failed to hash backup_label"
    bl_sha=$(lower_hex "$bl_sha")

    if case "$(tar --version 2>/dev/null)" in *'GNU tar'*) true ;; *) false ;; esac; then
        tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner -cf "$tar_path" -C "$plain_dir" . \
            || die "failed to create tar archive of base backup"
    else
        COPYFILE_DISABLE=1 tar -cf "$tar_path" -C "$plain_dir" . \
            || die "failed to create tar archive of base backup"
    fi
    if [ ! -f "$tar_path" ] || [ ! -s "$tar_path" ]; then
        die "base backup tar is empty or missing"
    fi
    plain_sha=$(sha256_file "$tar_path") || die "failed to hash plaintext base backup tar"
    plain_sha=$(lower_hex "$plain_sha")
    plain_bytes=$(bytes_of "$tar_path")

    tmp=$(mktemp "$label_dir/.${OBJECT_NAME}.partial.XXXXXX") || die "cannot create temporary ciphertext file in $label_dir"
    PARTIAL_FILE=$tmp
    chmod 600 "$tmp" 2>/dev/null || true
    if ! "$OPENSSL_BIN" enc -aes-256-cbc -salt -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$tar_path" -out "$tmp"; then
        die "OpenSSL encryption failed; no base backup published"
    fi
    fsync_path "$tmp" || die "failed to fsync encrypted basebackup staging file"
    cipher_sha=$(sha256_file "$tmp") || die "failed to hash encrypted basebackup staging file"
    cipher_sha=$(lower_hex "$cipher_sha")
    cipher_bytes=$(bytes_of "$tmp")
    if [ "$cipher_bytes" -lt 1 ]; then
        die "encryption produced empty ciphertext; no base backup published"
    fi
    M_RECORDED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    M_LABEL=$LABEL
    M_STORED=$OBJECT_NAME
    M_PSHA=$plain_sha
    M_PBYTES=$plain_bytes
    M_BLSHA=$bl_sha
    M_CSHA=$cipher_sha
    M_CBYTES=$cipher_bytes
    M_ENC=$ENC_MODE
    M_KEY=$KEY_ID
    M_STATUS=$RECORD_STATUS
    M_MAC_ALG=$MAC_ALG
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        M_MAC_SOURCE=independent
        M_MAC_ID=$MAC_KEY_RESOLVED_ID
    else
        M_MAC_SOURCE=""
        M_MAC_ID=""
    fi
    cipher_mac=$(basebackup_mac_context "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_SOURCE" "$M_MAC_ID" \
        | compute_basebackup_mac "$tmp") \
        || die "failed to compute ciphertext HMAC-SHA256; no base backup published"
    is_mac_hex "$cipher_mac" || die "HMAC helper returned invalid ciphertext MAC; no base backup published"
    M_CMAC=$cipher_mac

    # Delete all plaintext (backup directory + tar) immediately after encryption.
    rm -rf -- "$WORK_DIR"
    WORK_DIR=""

    if [ -e "$label_dir/$OBJECT_NAME" ] || [ -L "$label_dir/$OBJECT_NAME" ]; then
        die "refusing to overwrite existing basebackup object: $label_dir/$OBJECT_NAME"
    fi
    if ! ln -- "$tmp" "$label_dir/$OBJECT_NAME" 2>/dev/null; then
        die "cannot publish encrypted basebackup atomically (exists/concurrent conflict): $label_dir/$OBJECT_NAME"
    fi
    rm -f -- "$tmp"
    PARTIAL_FILE=""
    PUBLISHED_OBJECT="$label_dir/$OBJECT_NAME"
    fsync_path "$label_dir" || die "failed to fsync label directory after publishing basebackup object"
    actual_sha=$(sha256_file "$label_dir/$OBJECT_NAME") || die "failed to verify published basebackup object"
    actual_sha=$(lower_hex "$actual_sha")
    if [ "$actual_sha" != "$cipher_sha" ]; then
        die "encrypted basebackup checksum mismatch after publish: expected $cipher_sha got $actual_sha"
    fi
    actual_bytes=$(bytes_of "$label_dir/$OBJECT_NAME")
    if [ "$actual_bytes" != "$cipher_bytes" ]; then
        die "encrypted basebackup bytes mismatch after publish: expected $cipher_bytes got $actual_bytes"
    fi

    record_line=$(manifest_record_line)
    write_manifest_new "$label_dir" "$manifest" "$record_line"
    PUBLISHED_OBJECT=""
    CREATED_LABEL_DIR=""
    info "basebackup encrypted and published: $label_dir/$OBJECT_NAME (plaintext_tar_sha256=$plain_sha bytes=$plain_bytes ciphertext_sha256=$cipher_sha bytes=$cipher_bytes encryption=$ENC_MODE key_id=$KEY_ID mac_alg=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID)"

    if [ -n "$OFFSITE_DIR" ]; then
        publish_offsite "$LABEL" "$label_dir/$OBJECT_NAME" "$M_RECORDED" "$M_LABEL" "$M_STORED" "$M_PSHA" "$M_PBYTES" "$M_BLSHA" "$M_CSHA" "$M_CBYTES" "$M_ENC" "$M_KEY" "$M_STATUS" "$M_MAC_ALG" "$M_CMAC" "$M_MAC_SOURCE" "$M_MAC_ID"
    fi
    info "backup complete: label=$LABEL stored_name=$OBJECT_NAME"
    return 0
}

check_tar_members() {
    local names_file=$1 verbose_file=$2 line
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            /*)
                die "unsafe tar member path (absolute path refused): $line"
                ;;
            ..|../*|*/../*|*/..)
                die "unsafe tar member path (path traversal refused): $line"
                ;;
        esac
    done < "$names_file"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            -*) ;;
            d*) ;;
            *)
                die "unsafe tar member type in basebackup (symlink/hardlink/special files unsupported; refusing): $line"
                ;;
        esac
    done < "$verbose_file"
}

resolve_restore_source() {
    local label=$1
    local local_root="" label_dir manifest obj
    local have_local_record=0
    local l_rec l_lab l_st l_ps l_pb l_bl l_cs l_cb l_en l_ke l_sta l_ma l_cm l_msource l_mid
    local need_offsite=0 actual_sha actual_bytes

    if [ -e "$BACKUP_DIR" ] || [ -L "$BACKUP_DIR" ]; then
        local_root=$(resolve_existing_dir "$BACKUP_DIR" "backup directory")
        label_dir="$local_root/$label"
        if [ -L "$label_dir" ]; then
            die "label directory is a symlink (refusing): $label_dir"
        fi
        if [ -e "$label_dir" ] && [ ! -d "$label_dir" ]; then
            die "label path exists but is not a directory: $label_dir"
        fi
        if [ -d "$label_dir" ]; then
            manifest="$label_dir/$MANIFEST_NAME"
            if [ -e "$manifest" ] || [ -L "$manifest" ]; then
                validate_label_dir_entries "$label_dir" 0
                parse_manifest "$manifest" "$label"
                l_rec=$M_RECORDED
                l_lab=$M_LABEL
                l_st=$M_STORED
                l_ps=$M_PSHA
                l_pb=$M_PBYTES
                l_bl=$M_BLSHA
                l_cs=$M_CSHA
                l_cb=$M_CBYTES
                l_en=$M_ENC
                l_ke=$M_KEY
                l_sta=$M_STATUS
                l_ma=$M_MAC_ALG
                l_cm=$M_CMAC
                l_msource=$M_MAC_SOURCE
                l_mid=$M_MAC_ID
                have_local_record=1
                obj="$label_dir/$l_st"
                if [ -e "$obj" ] || [ -L "$obj" ]; then
                    if [ -L "$obj" ]; then
                        die "encrypted basebackup object is a symlink: $obj"
                    fi
                    actual_sha=$(sha256_file "$obj") || die "failed to hash local encrypted basebackup object"
                    actual_sha=$(lower_hex "$actual_sha")
                    actual_bytes=$(bytes_of "$obj")
                    if [ "$actual_sha" != "$l_cs" ] || [ "$actual_bytes" != "$l_cb" ]; then
                        die "ciphertext sha256/bytes mismatch for '$label': manifest=$l_cs/$l_cb actual=$actual_sha/$actual_bytes"
                    fi
                    verify_basebackup_mac "$obj" "$label" "$l_rec" "$l_lab" "$l_st" "$l_ps" "$l_pb" "$l_bl" "$l_cs" "$l_cb" "$l_en" "$l_ke" "$l_sta" "$l_ma" "$l_cm" "$l_msource" "$l_mid"
                    SRC_OBJ=$obj
                    SRC_PSHA=$l_ps
                    SRC_PBYTES=$l_pb
                    SRC_BLSHA=$l_bl
                    SRC_MAC_ALG=$l_ma
                    SRC_MAC_SOURCE=${l_msource:-derived}
                    SRC_MAC_ID=${l_mid:-none}
                    SRC_FROM_OFFSITE=0
                    return 0
                fi
                need_offsite=1
            else
                if [ -n "$(find "$label_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
                    die "label directory exists without manifest (refusing orphan content): $label_dir"
                fi
                need_offsite=1
            fi
        else
            need_offsite=1
        fi
    else
        need_offsite=1
    fi

    if [ -z "$OFFSITE_DIR" ]; then
        die "basebackup object/manifest not found for label '$label' locally and no --offsite-dir fallback supplied"
    fi
    if [ "$need_offsite" -eq 0 ]; then
        die "internal error: restore source resolution"
    fi
    OFFSITE_CANON=$(resolve_existing_dir "$OFFSITE_DIR" "offsite directory")
    verify_offsite_label "$OFFSITE_CANON" "$label" "$OFFSITE_IMMUTABLE"
    if [ "$have_local_record" -eq 1 ]; then
        cross_check_local_offsite_record "$label" "$l_rec" "$l_lab" "$l_st" "$l_ps" "$l_pb" "$l_bl" "$l_cs" "$l_cb" "$l_en" "$l_ke" "$l_sta" "$l_ma" "$l_cm" "$l_msource" "$l_mid"
    fi
    SRC_OBJ="$OFFSITE_CANON/$label/$M_STORED"
    SRC_PSHA=$M_PSHA
    SRC_PBYTES=$M_PBYTES
    SRC_BLSHA=$M_BLSHA
    SRC_MAC_ALG=$M_MAC_ALG
    SRC_MAC_SOURCE=${M_MAC_SOURCE:-derived}
    SRC_MAC_ID=${M_MAC_ID:-none}
    SRC_FROM_OFFSITE=1
}

restore_mode() {
    local label=$1
    local target_name parent target_final
    local pst=()
    local got_sha got_bytes
    local pg_verifybackup

    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_openssl
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    pg_verifybackup=$(resolve_tool pg_verifybackup)
    check_pg_tool pg_verifybackup "$pg_verifybackup"

    if [ -z "$TARGET_DIR" ]; then
        die "missing --target DIR"
    fi
    case "$TARGET_DIR" in
        /) die "refusing to restore directly to /" ;;
    esac
    local norm_target=$TARGET_DIR
    while [ "$norm_target" != "/" ] && [ "${norm_target%/}" != "$norm_target" ]; do
        norm_target=${norm_target%/}
    done
    target_name=$(basename "$norm_target")
    if [ -z "$target_name" ] || [ "$target_name" = . ] || [ "$target_name" = .. ] || [ "$target_name" = / ]; then
        die "invalid restore target path: $TARGET_DIR"
    fi
    local parent_raw
    parent_raw=$(dirname "$norm_target")
    if [ ! -d "$parent_raw" ]; then
        die "restore target parent directory does not exist: $parent_raw"
    fi
    local parent_canon
    parent_canon=$(cd "$parent_raw" && pwd -P) || die "cannot resolve restore target parent: $parent_raw"
    target_final="$parent_canon/$target_name"
    if [ -L "$target_final" ]; then
        die "refusing symlink restore target: $target_final"
    fi
    if [ -e "$target_final" ]; then
        if [ ! -d "$target_final" ]; then
            die "refusing to restore over existing non-directory target: $target_final"
        fi
        if [ -n "$(find "$target_final" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
            die "refusing to restore over non-empty target directory: $target_final"
        fi
        :
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$parent_canon" ]; then
        die "restore target parent directory is not writable: $parent_canon"
    fi

    resolve_restore_source "$label"
    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: validation OK"
        info "dry-run: would decrypt and restore label=$label into $target_final from $( [ "$SRC_FROM_OFFSITE" -eq 1 ] && printf 'offsite' || printf 'local' ) object ($SRC_OBJ)"
        info "dry-run: plaintext_tar_sha256=$SRC_PSHA plaintext_tar_bytes=$SRC_PBYTES encryption=$ENC_MODE key_id=$KEY_ID mac_alg=$SRC_MAC_ALG mac_key_source=$SRC_MAC_SOURCE mac_key_id=$SRC_MAC_ID (passphrase file configured, MAC verified, value not printed)"
        return 0
    fi

    RESTORE_WORK=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-basebackup-restore.XXXXXX") || die "cannot create private restore work directory"
    chmod 700 "$RESTORE_WORK" || die "cannot secure restore work directory"

    # Pass 1: decrypt stream and verify plaintext tar SHA-256 (no plaintext file).
    set +e
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SRC_OBJ" | sha256_stdin > "$RESTORE_WORK/tar.sha256"
    pst=("${PIPESTATUS[@]}")
    set -e
    if [ "${pst[0]}" -ne 0 ]; then
        die "OpenSSL decryption failed (wrong passphrase or corrupt ciphertext); target not created"
    fi
    if [ "${pst[1]}" -ne 0 ]; then
        die "failed to hash decrypted basebackup tar stream; target not created"
    fi
    got_sha=$(tr -d ' \r\n' < "$RESTORE_WORK/tar.sha256")
    got_sha=$(lower_hex "$got_sha")
    if [ "$got_sha" != "$SRC_PSHA" ]; then
        die "decrypted basebackup tar sha256 mismatch (wrong passphrase or tampered object): expected=$SRC_PSHA actual=$got_sha; target not created"
    fi

    # Pass 2: verify plaintext tar byte size.
    set +e
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SRC_OBJ" | wc -c | tr -d ' ' > "$RESTORE_WORK/tar.bytes"
    pst=("${PIPESTATUS[@]}")
    set -e
    if [ "${pst[0]}" -ne 0 ]; then
        die "OpenSSL decryption failed while checking size; target not created"
    fi
    got_bytes=$(tr -d ' \r\n' < "$RESTORE_WORK/tar.bytes")
    if [ "$got_bytes" != "$SRC_PBYTES" ]; then
        die "decrypted basebackup tar bytes mismatch: expected=$SRC_PBYTES actual=$got_bytes; target not created"
    fi

    # Pass 3: validate tar member names before any extraction.
    set +e
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SRC_OBJ" | tar -tf - > "$RESTORE_WORK/members" 2> "$RESTORE_WORK/tar.err"
    pst=("${PIPESTATUS[@]}")
    set -e
    if [ "${pst[0]}" -ne 0 ]; then
        die "OpenSSL decryption failed while listing tar members; target not created"
    fi
    if [ "${pst[1]}" -ne 0 ]; then
        die "failed to list basebackup tar members: $(cat "$RESTORE_WORK/tar.err" 2>/dev/null || true)"
    fi
    if [ ! -s "$RESTORE_WORK/members" ]; then
        die "basebackup tar contains no members; target not created"
    fi

    # Pass 4: validate tar member types (only regular files/directories).
    set +e
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SRC_OBJ" | tar -tvf - > "$RESTORE_WORK/verbose" 2> "$RESTORE_WORK/tar.err"
    pst=("${PIPESTATUS[@]}")
    set -e
    if [ "${pst[0]}" -ne 0 ]; then
        die "OpenSSL decryption failed while checking tar member types; target not created"
    fi
    if [ "${pst[1]}" -ne 0 ]; then
        die "failed to inspect basebackup tar member types: $(cat "$RESTORE_WORK/tar.err" 2>/dev/null || true)"
    fi
    check_tar_members "$RESTORE_WORK/members" "$RESTORE_WORK/verbose"

    STAGING_DIR=$(mktemp -d "$parent_canon/.${target_name}.restore.XXXXXX") || die "cannot create restore staging directory beside target"
    chmod 700 "$STAGING_DIR" || die "cannot secure restore staging directory"
    set +e
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SRC_OBJ" | tar -xf - -C "$STAGING_DIR" 2> "$RESTORE_WORK/tar.err"
    pst=("${PIPESTATUS[@]}")
    set -e
    if [ "${pst[0]}" -ne 0 ]; then
        die "OpenSSL decryption failed during extraction; target not created"
    fi
    if [ "${pst[1]}" -ne 0 ]; then
        die "tar extraction failed: $(cat "$RESTORE_WORK/tar.err" 2>/dev/null || true); target not created"
    fi

    local req
    for req in PG_VERSION backup_label backup_manifest; do
        if [ -L "$STAGING_DIR/$req" ] || [ ! -f "$STAGING_DIR/$req" ] || [ ! -s "$STAGING_DIR/$req" ]; then
            die "extracted basebackup is missing expected regular non-empty file: $req; target not created"
        fi
    done
    local staged_links staged_special
    staged_links=$(find "$STAGING_DIR" -type l -print 2>/dev/null | LC_ALL=C sort)
    if [ -n "$staged_links" ]; then
        die "extracted basebackup contains symlinks (unsupported); target not created: $staged_links"
    fi
    staged_special=$(find "$STAGING_DIR" ! -type f ! -type d -print 2>/dev/null | LC_ALL=C sort)
    if [ -n "$staged_special" ]; then
        die "extracted basebackup contains special files (unsupported); target not created: $staged_special"
    fi
    local staged_bl_sha
    staged_bl_sha=$(sha256_file "$STAGING_DIR/backup_label") || die "failed to hash extracted backup_label"
    staged_bl_sha=$(lower_hex "$staged_bl_sha")
    if [ "$staged_bl_sha" != "$SRC_BLSHA" ]; then
        die "extracted backup_label sha256 mismatch: expected=$SRC_BLSHA actual=$staged_bl_sha; target not created"
    fi
    if ! "$pg_verifybackup" --no-parse-wal "$STAGING_DIR"; then
        die "pg_verifybackup failed on restored base backup; target not created"
    fi

    fsync_tree "$STAGING_DIR" || die "failed to fsync restored staging directory"
    if [ -L "$target_final" ]; then
        die "refusing symlink restore target appeared: $target_final"
    fi
    if [ -e "$target_final" ]; then
        if [ ! -d "$target_final" ]; then
            die "restore target changed to non-directory during restore: $target_final"
        fi
        if [ -n "$(find "$target_final" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
            die "restore target became non-empty during restore: $target_final"
        fi
        rmdir -- "$target_final" || die "cannot remove existing empty target directory before publish: $target_final"
    fi
    if ! mv -- "$STAGING_DIR" "$target_final"; then
        die "cannot atomically publish restored basebackup to target: $target_final"
    fi
    STAGING_DIR=""
    fsync_path "$parent_canon" || die "failed to fsync restore target parent directory"
    info "basebackup restored: label=$label target=$target_final source=$( [ "$SRC_FROM_OFFSITE" -eq 1 ] && printf 'offsite' || printf 'local' ) (plaintext_tar_sha256=$SRC_PSHA bytes=$SRC_PBYTES mac_alg=$SRC_MAC_ALG mac_key_source=$SRC_MAC_SOURCE mac_key_id=$SRC_MAC_ID)"
    return 0
}

verify_mode() {
    local backup_root off_root entry base count=0
    local l_rec l_lab l_st l_ps l_pb l_bl l_cs l_cb l_en l_ke l_sta l_ma l_cm l_msource l_mid
    local labels="" off_labels=""

    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    backup_root=$(resolve_existing_dir "$BACKUP_DIR" "backup directory")
    if [ -n "$OFFSITE_DIR" ]; then
        off_root=$(resolve_existing_dir "$OFFSITE_DIR" "offsite directory")
        if [ "$off_root" = "$backup_root" ]; then
            die "offsite directory must differ from backup directory: $OFFSITE_DIR"
        fi
    fi

    if [ -n "$LABEL" ]; then
        validate_label "$LABEL"
        verify_local_label "$backup_root" "$LABEL"
        l_rec=$M_RECORDED
        l_lab=$M_LABEL
        l_st=$M_STORED
        l_ps=$M_PSHA
        l_pb=$M_PBYTES
        l_bl=$M_BLSHA
        l_cs=$M_CSHA
        l_cb=$M_CBYTES
        l_en=$M_ENC
        l_ke=$M_KEY
        l_sta=$M_STATUS
        l_ma=$M_MAC_ALG
        l_cm=$M_CMAC
        l_msource=$M_MAC_SOURCE
        l_mid=$M_MAC_ID
        if [ -n "$OFFSITE_DIR" ]; then
            verify_offsite_label "$off_root" "$LABEL" "$OFFSITE_IMMUTABLE"
            cross_check_local_offsite_record "$LABEL" "$l_rec" "$l_lab" "$l_st" "$l_ps" "$l_pb" "$l_bl" "$l_cs" "$l_cb" "$l_en" "$l_ke" "$l_sta" "$l_ma" "$l_cm" "$l_msource" "$l_mid"
        fi
        if [ "$LIST_MODE" -eq 1 ]; then
            printf 'verified label=%s stored_name=%s ciphertext_bytes=%s\n' "$LABEL" "$OBJECT_NAME" "$l_cb"
        fi
        info "basebackup verify OK: label=$LABEL dir=$backup_root"
        return 0
    fi

    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        base=$(basename "$entry")
        if [ -L "$entry" ]; then
            die "unexpected symlink in backup directory: $entry"
        fi
        if [ ! -d "$entry" ]; then
            die "unexpected non-directory entry in backup directory: $entry"
        fi
        validate_label "$base"
        verify_local_label "$backup_root" "$base"
        if [ -n "$OFFSITE_DIR" ]; then
            l_rec=$M_RECORDED
            l_lab=$M_LABEL
            l_st=$M_STORED
            l_ps=$M_PSHA
            l_pb=$M_PBYTES
            l_bl=$M_BLSHA
            l_cs=$M_CSHA
            l_cb=$M_CBYTES
            l_en=$M_ENC
            l_ke=$M_KEY
            l_sta=$M_STATUS
            l_ma=$M_MAC_ALG
            l_cm=$M_CMAC
            l_msource=$M_MAC_SOURCE
            l_mid=$M_MAC_ID
            verify_offsite_label "$off_root" "$base" "$OFFSITE_IMMUTABLE"
            cross_check_local_offsite_record "$base" "$l_rec" "$l_lab" "$l_st" "$l_ps" "$l_pb" "$l_bl" "$l_cs" "$l_cb" "$l_en" "$l_ke" "$l_sta" "$l_ma" "$l_cm" "$l_msource" "$l_mid"
        fi
        labels="${labels}${base}"$'\n'
        if [ "$LIST_MODE" -eq 1 ]; then
            printf 'verified label=%s stored_name=%s\n' "$base" "$OBJECT_NAME"
        fi
        count=$((count + 1))
    done <<EOF
$(find "$backup_root" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
    if [ "$count" -lt 1 ]; then
        die "no basebackup label directories found in: $backup_root"
    fi

    if [ -n "$OFFSITE_DIR" ]; then
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            base=$(basename "$entry")
            if [ -L "$entry" ]; then
                die "unexpected symlink in offsite directory: $entry"
            fi
            if [ ! -d "$entry" ]; then
                die "unexpected non-directory entry in offsite directory: $entry"
            fi
            validate_label "$base"
            if ! grep -Fqx -- "$base" <<< "$labels"; then
                die "offsite label directory not present in local backup directory: $base"
            fi
            off_labels="${off_labels}${base}"$'\n'
        done <<EOF
$(find "$off_root" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
        while IFS= read -r base; do
            [ -n "$base" ] || continue
            if ! grep -Fqx -- "$base" <<< "$off_labels"; then
                die "local label missing from offsite directory: $base"
            fi
        done <<EOF
$labels
EOF
    fi
    info "basebackup verify OK: labels=$count dir=$backup_root"
    return 0
}

# --- Parse arguments --------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        backup|restore|verify)
            if [ -n "$MODE" ]; then
                usage_error "multiple subcommands specified: $MODE and $1"
            fi
            MODE=$1
            shift
            ;;
        --verify-backup)
            if [ -n "$MODE" ] && [ "$MODE" != verify ]; then
                usage_error "--verify-backup conflicts with subcommand '$MODE'"
            fi
            MODE=verify
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
            shift
            ;;
        --host)
            need_value "$1" "$#"
            HOST=$2
            HOST_ARG_SET=1
            shift 2
            ;;
        --host=*)
            HOST=${1#*=}
            HOST_ARG_SET=1
            shift
            ;;
        --port)
            need_value "$1" "$#"
            PORT=$2
            PORT_ARG_SET=1
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
            PORT_ARG_SET=1
            shift
            ;;
        --user)
            need_value "$1" "$#"
            DBUSER=$2
            DBUSER_ARG_SET=1
            shift 2
            ;;
        --user=*)
            DBUSER=${1#*=}
            DBUSER_ARG_SET=1
            shift
            ;;
        --password-file)
            need_value "$1" "$#"
            PASSWORD_FILE=$2
            PASSWORD_FILE_ARG_SET=1
            shift 2
            ;;
        --password-file=*)
            PASSWORD_FILE=${1#*=}
            PASSWORD_FILE_ARG_SET=1
            shift
            ;;
        --backup-dir)
            need_value "$1" "$#"
            BACKUP_DIR=$2
            shift 2
            ;;
        --backup-dir=*)
            BACKUP_DIR=${1#*=}
            shift
            ;;
        --label)
            need_value "$1" "$#"
            LABEL=$2
            shift 2
            ;;
        --label=*)
            LABEL=${1#*=}
            shift
            ;;
        --passphrase-file)
            need_value "$1" "$#"
            PASSPHRASE_FILE=$2
            shift 2
            ;;
        --passphrase-file=*)
            PASSPHRASE_FILE=${1#*=}
            shift
            ;;
        --mac-key-file)
            need_value "$1" "$#"
            MAC_KEY_FILE=$2
            shift 2
            ;;
        --mac-key-file=*)
            MAC_KEY_FILE=${1#*=}
            shift
            ;;
        --mac-kms-unwrap-command)
            need_value "$1" "$#"
            MAC_KMS_UNWRAP_COMMAND=$2
            shift 2
            ;;
        --mac-kms-unwrap-command=*)
            MAC_KMS_UNWRAP_COMMAND=${1#*=}
            shift
            ;;
        --mac-kms-envelope-file)
            need_value "$1" "$#"
            MAC_KMS_ENVELOPE_FILE=$2
            shift 2
            ;;
        --mac-kms-envelope-file=*)
            MAC_KMS_ENVELOPE_FILE=${1#*=}
            shift
            ;;
        --mac-key-id)
            need_value "$1" "$#"
            MAC_KEY_ID_OPT=$2
            MAC_KEY_ID_ARG_SET=1
            shift 2
            ;;
        --mac-key-id=*)
            MAC_KEY_ID_OPT=${1#*=}
            MAC_KEY_ID_ARG_SET=1
            shift
            ;;
        --offsite-dir)
            need_value "$1" "$#"
            OFFSITE_DIR=$2
            shift 2
            ;;
        --offsite-dir=*)
            OFFSITE_DIR=${1#*=}
            shift
            ;;
        --offsite-immutable)
            OFFSITE_IMMUTABLE=1
            shift
            ;;
        --offsite-chattr)
            OFFSITE_CHATTR=1
            shift
            ;;
        --offsite-prune)
            OFFSITE_PRUNE_ARG=1
            usage_error "--offsite-prune is not supported: base backups and immutable offsite objects are never deleted by this script"
            ;;
        --checkpoint)
            need_value "$1" "$#"
            CHECKPOINT_MODE=$2
            shift 2
            ;;
        --checkpoint=*)
            CHECKPOINT_MODE=${1#*=}
            shift
            ;;
        --wal-method)
            need_value "$1" "$#"
            WAL_METHOD=$2
            shift 2
            ;;
        --wal-method=*)
            WAL_METHOD=${1#*=}
            shift
            ;;
        --target)
            need_value "$1" "$#"
            TARGET_DIR=$2
            shift 2
            ;;
        --target=*)
            TARGET_DIR=${1#*=}
            shift
            ;;
        --list)
            LIST_MODE=1
            shift
            ;;
        --kms-wrap-command|--kms-wrap-command=*|--kms-unwrap-command|--kms-unwrap-command=*|--kms-key-id|--kms-key-id=*)
            usage_error "KMS hook options are not implemented for basebackup_crypt.sh; supply --passphrase-file (passphrase-only AES-256-CBC)"
            ;;
        --prune)
            usage_error "--prune is not supported: base backups are never deleted by this script"
            ;;
        --dry-run|--check)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ $# -gt 0 ]; then
                usage_error "unexpected positional argument: $1"
            fi
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected positional argument: $1"
            ;;
    esac
done

trap cleanup EXIT INT TERM

case "$OFFSITE_IMMUTABLE" in
    1|true|TRUE|yes|YES|on|ON) OFFSITE_IMMUTABLE=1 ;;
    0|false|FALSE|no|NO|off|OFF|'') OFFSITE_IMMUTABLE=0 ;;
    *) usage_error "BASEBACKUP_OFFSITE_IMMUTABLE must be boolean (0/1)" ;;
esac
case "$OFFSITE_CHATTR" in
    1|true|TRUE|yes|YES|on|ON) OFFSITE_CHATTR=1 ;;
    0|false|FALSE|no|NO|off|OFF|'') OFFSITE_CHATTR=0 ;;
    *) usage_error "BASEBACKUP_OFFSITE_CHATTR must be boolean (0/1)" ;;
esac

[ -n "$MODE" ] || usage_error "missing subcommand (backup, restore, verify, or --verify-backup)"
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi
if [ "$OFFSITE_PRUNE_ARG" -eq 1 ]; then
    usage_error "--offsite-prune is not supported"
fi
if [ "$OFFSITE_CHATTR" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 0 ]; then
    usage_error "--offsite-chattr requires --offsite-immutable"
fi
if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "--offsite-immutable requires --offsite-dir DIR"
fi
if [ -n "$PORT" ] && { [ "$PORT_ARG_SET" -eq 1 ] || [ "$MODE" = "backup" ]; }; then
    case "$PORT" in
        ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
fi
case "$CHECKPOINT_MODE" in
    fast|spread) ;;
    *) usage_error "--checkpoint must be fast or spread" ;;
esac
case "$WAL_METHOD" in
    none) ;;
    *) usage_error "--wal-method must be none (WAL archiving is configured separately)" ;;
esac

case "$MODE" in
    backup)
        [ -n "$BACKUP_DIR" ] || usage_error "backup requires --backup-dir DIR (or BASEBACKUP_DIR)"
        [ -n "$LABEL" ] || usage_error "backup requires --label NAME (or BASEBACKUP_LABEL)"
        if [ -n "$TARGET_DIR" ]; then
            usage_error "--target is only valid with restore"
        fi
        if [ "$LIST_MODE" -eq 1 ]; then
            usage_error "--list is only valid with verify"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
            usage_error "--offsite-chattr requires --offsite-dir"
        fi
        if [ -n "$PASSWORD_FILE" ]; then
            if [ -L "$PASSWORD_FILE" ]; then
                die "password file is a symlink (refusing): $PASSWORD_FILE"
            fi
            [ -f "$PASSWORD_FILE" ] || die "password file is not a regular file: $PASSWORD_FILE"
            [ -r "$PASSWORD_FILE" ] || die "password file is not readable: $PASSWORD_FILE"
            IFS= read -r PGPASSWORD < "$PASSWORD_FILE" || true
            if [ -z "${PGPASSWORD:-}" ]; then
                die "password file first line is empty: $PASSWORD_FILE"
            fi
            export PGPASSWORD
        fi
        backup_mode
        ;;
    restore)
        [ -n "$BACKUP_DIR" ] || usage_error "restore requires --backup-dir DIR (or BASEBACKUP_DIR)"
        [ -n "$LABEL" ] || usage_error "restore requires --label NAME (or BASEBACKUP_LABEL)"
        [ -n "$TARGET_DIR" ] || usage_error "restore requires --target DIR"
        if [ "$LIST_MODE" -eq 1 ]; then
            usage_error "--list is only valid with verify"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            usage_error "--offsite-chattr is only valid with backup"
        fi
        if [ "$HOST_ARG_SET" -eq 1 ] || [ "$PORT_ARG_SET" -eq 1 ] || [ "$DBUSER_ARG_SET" -eq 1 ] || [ "$PASSWORD_FILE_ARG_SET" -eq 1 ]; then
            usage_error "connection options (--host/--port/--user/--password-file) are only valid with backup"
        fi
        if [ "$CHECKPOINT_MODE" != fast ] || [ "$WAL_METHOD" != none ]; then
            usage_error "--checkpoint/--wal-method are only valid with backup"
        fi
        restore_mode "$LABEL"
        ;;
    verify)
        [ -n "$BACKUP_DIR" ] || usage_error "verify requires --backup-dir DIR (or BASEBACKUP_DIR)"
        if [ -n "$TARGET_DIR" ]; then
            usage_error "--target is only valid with restore"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            usage_error "--offsite-chattr is only valid with backup"
        fi
        if [ "$HOST_ARG_SET" -eq 1 ] || [ "$PORT_ARG_SET" -eq 1 ] || [ "$DBUSER_ARG_SET" -eq 1 ] || [ "$PASSWORD_FILE_ARG_SET" -eq 1 ]; then
            usage_error "connection options (--host/--port/--user/--password-file) are only valid with backup"
        fi
        if [ "$CHECKPOINT_MODE" != fast ] || [ "$WAL_METHOD" != none ]; then
            usage_error "--checkpoint/--wal-method are only valid with backup"
        fi
        verify_mode
        ;;
esac
