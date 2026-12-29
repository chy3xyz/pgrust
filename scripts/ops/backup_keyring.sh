#!/usr/bin/env bash
# shellcheck disable=SC2004,SC2034,SC2321,SC2329
# W242 keyring/key-rotation lifecycle tool for encrypted backup stores.
#
# Subcommands:
#   check          Validate a pgrust-backup-keyring-v1 keyring and its
#                  non-secret file/command references. Never executes commands
#                  or writes files.
#   status         Read-only scan/classification of logical, WAL archive and
#                  basebackup stores against the keyring (no commands run);
#                  optional atomic mode-0600 JSON report.
#   verify-all     Fail-closed read-only verification of every discovered
#                  artifact using configured active/retiring keys (invokes
#                  basebackup_crypt.sh verify, wal_archive_crypt.sh verify and
#                  backup_logical.sh --offsite-verify-immutable where a uniform
#                  immutable offsite key configuration applies, plus local
#                  read-only logical verification); optional atomic mode-0600
#                  JSON report.
#   rekey-logical  Plan/apply batch local kms-envelope logical .meta rewrap via
#                  rekey_backup_envelope.sh (old/new KMS hooks from keyring,
#                  optional independent MAC-key rotation); dry-run by default,
#                  requires --apply --confirm-rotation, refuses immutable
#                  targets, rolls back batch .meta changes on failure.
#   retire         Plan/apply safe key retirement: read-only verification of
#                  all configured stores, refuses if any artifact needs,
#                  records or verifies with the key or if verification fails;
#                  --apply --confirm-retire atomically rewrites keyring status
#                  to retired (mode 0600, fsync) and never deletes key files or
#                  commands.
#
# Keyring file format (pgrust-backup-keyring-v1):
#   First line: # format=pgrust-backup-keyring-v1
#   Comment/blank lines allowed. Data rows are exactly 11 tab-separated
#   non-empty fields; use '-' for not-applicable/empty:
#     key_id role provider_type file wrap_command unwrap_command
#     envelope_file status created_at_utc retire_after_utc notes
#   Roles: encryption-passphrase|kms-envelope|mac-key|mac-kms.
#   Provider types: file (encryption-passphrase, mac-key) or command
#   (kms-envelope: wrap+unwrap commands; mac-kms: unwrap command, optional
#   envelope_file). status: active|retiring|retired.
#   The keyring stores NON-SECRET REFERENCES ONLY: never passphrase/key bytes
#   or wrapped key material. File paths must be regular non-symlink files and
#   passphrase/raw MAC key files must be owner-only (for example 0600/0400).
#   Command strings are operator KMS/HSM hooks executed only by verify-all,
#   rekey-logical --apply and retire safety checks; check/status never execute
#   them. Command contract matches W203/W230/W241:
#     KMS wrap: raw 32-byte DEK on stdin -> wrapped bytes (1..16384) stdout,
#               env KMS_KEY_ID; exit 0.
#     KMS unwrap: wrapped bytes on stdin -> exactly 32 raw DEK bytes stdout,
#               env KMS_KEY_ID; exit 0.
#     MAC unwrap: optional envelope bytes on stdin -> raw >=32-byte key stdout,
#               env MAC_KEY_ID; exit 0.
#   stderr from hooks is captured/suppressed; key material is only stored in
#   private 0700 temp directories (0600 files) removed on exit.
#
# Encryption remains OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000) with
# W226 encrypt-then-MAC HMAC-SHA256 and optional W230 independent MAC key /
# KMS MAC hook (v2/v3 manifests); there is no AEAD/GCM and no built-in external
# KMS/HSM/cloud client. Keyring/rotation is manual/operator-driven: no
# automatic scheduler, expiry enforcement, or cloud WORM transport. Local
# 0444/append-only immutable offsite artifacts cannot be rekeyed in place;
# retain old keys until retention expires or publish new epoch stores.
#
# Exit codes: 0 success/PASS, 1 validation/verification/operation failure,
# 2 usage error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
BASEBACKUP_SCRIPT=${BACKUP_KEYRING_BASEBACKUP_SCRIPT:-"$SCRIPT_DIR/basebackup_crypt.sh"}
WAL_SCRIPT=${BACKUP_KEYRING_WAL_SCRIPT:-"$SCRIPT_DIR/wal_archive_crypt.sh"}
LOGICAL_SCRIPT=${BACKUP_KEYRING_LOGICAL_SCRIPT:-"$SCRIPT_DIR/backup_logical.sh"}
REKEY_SCRIPT=${BACKUP_KEYRING_REKEY_SCRIPT:-"$SCRIPT_DIR/rekey_backup_envelope.sh"}
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"

KEYRING_SCHEMA=pgrust-backup-keyring-v1
STATUS_SCHEMA=pgrust-backup-keyring-status-v1
VERIFY_SCHEMA=pgrust-backup-keyring-verify-v1
REKEY_SCHEMA=pgrust-backup-keyring-rekey-v1
RETIRE_SCHEMA=pgrust-backup-keyring-retire-v1
MAC_ALG=hmac-sha256
ENC_KDF_ITER=200000
ENC_KDF_DIGEST=sha256
KMS_WRAP_SCHEME=operator-command-v1

MODE=""
KEYRING_FILE=""
KEYRING_SET=0
REPORT_JSON=""
REPORT_SET=0
DRY_RUN_FLAG=0
CHECK_FLAG=0
APPLY=0
CONFIRM_ROTATION=0
CONFIRM_RETIRE=0
OFFSITE_IMMUTABLE=0
FROM_KEY_ID=""
TO_KEY_ID=""
MAC_FROM_ID=""
MAC_TO_ID=""
MAC_FROM_SET=0
MAC_TO_SET=0
RETIRE_KEY_ID=""
FROM_KEY_SET=0
TO_KEY_SET=0
RETIRE_KEY_SET=0

LOGICAL_DIRS=()
LOGICAL_DIR_COUNT=0
BASE_DIRS=()
BASE_DIR_COUNT=0
WAL_DIRS=()
WAL_DIR_COUNT=0
OFFSITE_DIRS=()
OFFSITE_DIR_COUNT=0
STORE_COUNT=0

OPENSSL_BIN=${OPENSSL_BIN:-}
WORK_TMP=""
REPORT_TMP=""
REPORT_TMP_ACTIVE=0
KEYRING_TMP=""
TMP_COUNTER=0

# Keyring arrays.
KR_COUNT=0
KR_ID=()
KR_ROLE=()
KR_PTYPE=()
KR_FILE=()
KR_WRAP=()
KR_UNWRAP=()
KR_ENV=()
KR_STATUS=()
KR_CREATED=()
KR_RETIRE=()
KR_NOTES=()
KR_RAWLINES=()

# Artifact arrays (unified discovery).
ART_COUNT=0
ART_TYPE=()
ART_STORE=()
ART_NAME=()
ART_PATH=()
ART_OBJECT=()
ART_FORMAT=()
ART_ENC=()
ART_KEY_ID=()
ART_MAC_SOURCE=()
ART_MAC_ID=()
ART_IMMUTABLE=()
ART_OFFSITE=()
ART_OBJ_NOTES=()
ART_DISC_ERR=()
ART_VERIFIED=()
ART_USED_ENC=()
ART_USED_MAC=()
ART_ERROR=()
ART_ACTION=()
ART_REF_ROLE=()

# Discovery/run-level errors.
ERR_COUNT=0
ERRORS=()
WARN_COUNT=0
WARNINGS=()

usage() {
    cat <<'EOF'
Usage:
  backup_keyring.sh check        --keyring FILE
  backup_keyring.sh status       --keyring FILE [stores] [--report-json FILE]
  backup_keyring.sh verify-all   --keyring FILE [stores] [--report-json FILE]
  backup_keyring.sh rekey-logical --keyring FILE --logical-dir DIR \
                                 --from-key-id ID --to-key-id ID \
                                 [--mac-from-id ID --mac-to-id ID] \
                                 [--report-json FILE] \
                                 [--dry-run|--apply --confirm-rotation]
  backup_keyring.sh retire       --keyring FILE --key-id ID [stores] \
                                 [--report-json FILE] \
                                 [--dry-run|--apply --confirm-retire]
  backup_keyring.sh --help

Stores (repeatable where noted):
  --logical-dir DIR       Logical backup directory (local or offsite
                          immutable; *.dump/*.dump.enc + .sha256/.meta).
  --basebackup-dir DIR    basebackup_crypt.sh store root (<label>/...).
  --wal-archive-dir DIR   wal_archive_crypt.sh archive directory (manifest +
                          <name>.enc). Each epoch/MAC configuration should use
                          its own archive directory/manifest.
  --offsite-dir DIR       Offsite directory (auto-detects logical immutable,
                          WAL archive or basebackup layout; repeatable).
  --offsite-immutable     Require immutable-manifest.tsv validation for
                          --offsite-dir stores (for logical offsite passes
                          --offsite-verify-immutable verification).

Keyring format (schema pgrust-backup-keyring-v1):
  First line "# format=pgrust-backup-keyring-v1"; comments/blank lines
  allowed; rows are exactly 11 tab-separated NON-EMPTY fields ('-' means not
  applicable):
    key_id role provider_type file wrap_command unwrap_command
    envelope_file status created_at_utc retire_after_utc notes
  Roles: encryption-passphrase | kms-envelope | mac-key | mac-kms.
  Provider types: file (encryption-passphrase, mac-key) or command
  (kms-envelope requires wrap_command+unwrap_command; mac-kms requires
  unwrap_command and optional envelope_file; wrap_command must be '-').
  Status: active | retiring | retired.
  Keyring file must be regular non-symlink owned by the current user with
  owner-only permissions (0600/0400). Referenced file paths must not contain
  '..', must be non-symlink regular readable owner-only files (passphrase
  first line non-empty; raw MAC key 32..1048576 bytes). Commands must be
  non-empty; they are NEVER executed by check/status or dry-run rekey/retire
  planning. Never store secret bytes or wrapped key material in the keyring.
  Multiple encryption/passphrase/KMS and independent MAC key entries may
  coexist (old retiring + new active). Key ids are unique across all roles
  and match [A-Za-z0-9._:@-]+ (max 256).

Subcommands:
  check          Validate keyring schema, permissions and references only;
                 no commands executed, no files modified.
  status         Read-only scan of configured stores; classify artifacts by
                 recorded key ids/mac_key_id/source/format, list unknown and
                 retired key references, active/retiring key counts and
                 immutable/offsite artifact counts. Never executes commands.
                 Exit 0 when scanning succeeds even if attention refs exist.
  verify-all     Verify every discovered artifact under configured
                 active/retiring keys. Passphrase v2 (no recorded key id) is
                 matched by trying active/retiring encryption-passphrase
                 entries; v3/KMS artifacts match recorded mac_key_id /
                 kms_key_id exactly; retired/unknown/ambiguous/missing keys,
                 v2/v3 key-source mismatches and tampered artifacts fail
                 closed. Never restores/decrypts to disk (passphrase key
                 material checks decrypt stream to /dev/null only). Writes
                 optional atomic mode-0600 JSON report
                 (schema pgrust-backup-keyring-verify-v1); no secrets.
  rekey-logical  Batch local logical kms-envelope rewrap using
                 rekey_backup_envelope.sh with keyring commands; optional
                 independent MAC rotation when --mac-from-id/--mac-to-id are
                 given. Dry-run by default (no commands, no mutations).
                 --apply requires --confirm-rotation; immutable-manifest
                 targets are refused; already-target artifacts are skipped
                 idempotently; ciphertext/.sha256 unchanged; batch .meta
                 rollback on any failure. Report schema
                 pgrust-backup-keyring-rekey-v1.
  retire         Read-only plan by default: verifies all configured stores and
                 refuses to retire if any artifact needs/records/verifies with
                 the key, or if any artifact fails verification or has an
                 unknown/retired key. --apply requires --confirm-retire;
                 atomically rewrites keyring status to retired (mode 0600,
                 fsync). Never deletes key material files or commands. Report
                 schema pgrust-backup-keyring-retire-v1.

Rotation lifecycle (manual operator epochs):
  1. Add a new active key entry (new key id / passphrase / MAC key / hook) and
     mark the old key retiring; keep the old provider material available.
  2. Create new backups/WAL archives/basebackups with the new active key id /
     passphrase / MAC id (new epoch directories where manifests are fixed).
  3. Optionally rekey local logical kms-envelope .meta files in place with
     rekey-logical (ciphertext/.sha256 unchanged). Immutable/offsite WORM
     artifacts cannot be rekeyed in place: retain the old key until retention
     expires or publish a new epoch directory.
  4. Run verify-all across all stores; then retire the old key after no
     artifact references/needs it (retire re-verifies and rewrites keyring).

Limits: operator-managed manual keyring/rotation, no automatic scheduler or
retire_after_utc expiry enforcement; no built-in external KMS/HSM/cloud
client (operator hook/key files only); AES-256-CBC/PBKDF2 + W226/W230 HMAC
(no AEAD/GCM); immutable/offsite WORM artifacts cannot be rekeyed in place;
no cloud WORM/transport/real HSM validation.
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

add_error() {
    ERRORS[$ERR_COUNT]=$1
    ERR_COUNT=$((ERR_COUNT + 1))
}

add_warning() {
    WARNINGS[$WARN_COUNT]=$1
    WARN_COUNT=$((WARN_COUNT + 1))
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${REPORT_TMP:-}" ] && [ -e "$REPORT_TMP" ]; then
        rm -f -- "$REPORT_TMP"
    fi
    if [ -n "${KEYRING_TMP:-}" ] && [ -e "$KEYRING_TMP" ]; then
        rm -f -- "$KEYRING_TMP"
    fi
    if [ -n "${WORK_TMP:-}" ] && [ -d "$WORK_TMP" ]; then
        chmod -R u+rwX "$WORK_TMP" 2>/dev/null || true
        rm -rf -- "$WORK_TMP"
    fi
    exit "$status"
}

trap cleanup EXIT INT TERM

ensure_work_tmp() {
    if [ -z "$WORK_TMP" ] || [ ! -d "$WORK_TMP" ]; then
        WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-keyring.XXXXXX") \
            || die "cannot create private keyring work directory"
        chmod 700 "$WORK_TMP" || die "cannot secure private keyring work directory"
    fi
}

work_path() {
    ensure_work_tmp
    TMP_COUNTER=$((TMP_COUNTER + 1))
    printf '%s/%s-%s\n' "$WORK_TMP" "$1" "$TMP_COUNTER"
}

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

file_uid() {
    local path=$1
    if stat -c '%u' "$path" >/dev/null 2>&1; then
        stat -c '%u' "$path"
    else
        stat -f '%u' "$path"
    fi
}

current_uid() {
    if id -u >/dev/null 2>&1; then
        id -u
    else
        printf '%s\n' "${UID:-0}"
    fi
}

mode_has_write_bits() {
    local mode=$1 num
    case "$mode" in ''|*[!0-7]*) return 0 ;; esac
    num=$((8#$mode))
    [ $((num & 8#222)) -ne 0 ]
}

mode_is_owner_only_keyfile() {
    local mode=$1 num
    case "$mode" in ''|*[!0-7]*) return 1 ;; esac
    num=$((8#$mode))
    # Owner read required; no group/other/execute/special bits.
    if [ $((num & 8#400)) -eq 0 ]; then
        return 1
    fi
    if [ $((num & 8#7177)) -ne 0 ]; then
        return 1
    fi
    return 0
}

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

lower_hex() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

is_mac_hex() {
    case "$1" in
        ''|*[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ]
}

is_iso_utc() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

is_valid_key_id() {
    local id=$1
    case "$id" in
        ''|.|..|*[!A-Za-z0-9._:@-]*)
            return 1
            ;;
    esac
    if [ "${#id}" -gt 256 ]; then
        return 1
    fi
    return 0
}

path_has_traversal() {
    local p=$1
    case "$p" in
        ''|*$'\n'*|*$'\r'*|*$'\t'*) return 0 ;;
    esac
    if [ "$p" = ".." ] || [ "$p" = "." ]; then
        return 0
    fi
    case "/$p/" in
        */../*) return 0 ;;
    esac
    return 1
}

field_has_secret_pattern() {
    local v=$1
    case "$v" in
        *"-----BEGIN "*) return 0 ;;
    esac
    if [[ "$v" =~ (^|[^A-Za-z0-9_])(secret|passphrase|password|private_key|key_bytes|api_key)[=:] ]]; then
        return 0
    fi
    return 1
}

json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

json_q() {
    printf '"%s"' "$(json_escape "$1")"
}

json_b() {
    if [ "${1:-0}" -eq 1 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

json_nullable_q() {
    if [ -n "${1:-}" ]; then
        json_q "$1"
    else
        printf 'null'
    fi
}

json_nullable_raw() {
    if [ -n "${1:-}" ]; then
        printf '%s' "$1"
    else
        printf 'null'
    fi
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

begin_report_json() {
    local target=$1 parent
    [ -n "$target" ] || return 0
    if [ -L "$target" ]; then
        die "--report-json must not be a symlink: $target"
    fi
    if [ -e "$target" ] && [ ! -f "$target" ]; then
        die "--report-json exists and is not a regular file: $target"
    fi
    parent=$(dirname -- "$target")
    mkdir -p -- "$parent" || die "cannot create parent directory for --report-json: $parent"
    REPORT_TMP=$(mktemp "$parent/.$(basename -- "$target").tmp.XXXXXX") \
        || die "cannot create temporary --report-json file in $parent"
    chmod 600 "$REPORT_TMP" || die "cannot secure temporary --report-json file"
    REPORT_TMP_ACTIVE=1
}

finish_report_json() {
    local target=$1 parent
    [ -n "$target" ] || return 0
    [ "$REPORT_TMP_ACTIVE" -eq 1 ] || return 0
    parent=$(dirname -- "$target")
    fsync_path "$REPORT_TMP" || die "failed to fsync --report-json temp file"
    mv -f -- "$REPORT_TMP" "$target" || die "failed to atomically publish --report-json: $target"
    REPORT_TMP=""
    REPORT_TMP_ACTIVE=0
    fsync_path "$parent" || true
}

abort_report_json() {
    if [ -n "${REPORT_TMP:-}" ] && [ -e "$REPORT_TMP" ]; then
        rm -f -- "$REPORT_TMP"
    fi
    REPORT_TMP=""
    REPORT_TMP_ACTIVE=0
}

validate_keyring_file() {
    local path=$1 mode uid cur_uid
    if [ -z "$path" ]; then
        usage_error "--keyring FILE is required"
    fi
    if [ -L "$path" ]; then
        die "keyring path is a symlink (refusing): $path"
    fi
    if [ ! -e "$path" ]; then
        die "keyring file does not exist: $path"
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        die "keyring is not a regular readable file: $path"
    fi
    mode=$(file_mode "$path") || die "cannot stat keyring permissions: $path"
    if ! mode_is_owner_only_keyfile "$mode"; then
        die "keyring permissions are $mode (must be owner-only 0600/0400): $path"
    fi
    uid=$(file_uid "$path") || die "cannot stat keyring owner: $path"
    cur_uid=$(current_uid)
    if [ "$uid" != "$cur_uid" ]; then
        die "keyring must be owned by the current user (uid $cur_uid, got $uid): $path"
    fi
}

validate_file_ref_common() {
    local kind=$1 path=$2 mode uid cur_uid bytes
    if path_has_traversal "$path"; then
        die "keyring $kind path contains traversal or unsafe characters: $path"
    fi
    if [ -L "$path" ]; then
        die "keyring $kind path is a symlink (refusing): $path"
    fi
    if [ ! -e "$path" ]; then
        die "keyring $kind path does not exist: $path"
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        die "keyring $kind path is not a regular readable file: $path"
    fi
    mode=$(file_mode "$path") || die "cannot stat keyring $kind permissions: $path"
    if ! mode_is_owner_only_keyfile "$mode"; then
        die "keyring $kind permissions are $mode (must be owner-only 0400/0600): $path"
    fi
    uid=$(file_uid "$path") || die "cannot stat keyring $kind owner: $path"
    cur_uid=$(current_uid)
    if [ "$uid" != "$cur_uid" ]; then
        die "keyring $kind must be owned by the current user (uid $cur_uid, got $uid): $path"
    fi
    bytes=$(wc -c < "$path" | tr -d ' ' || true)
    case "$bytes" in
        ''|*[!0-9]*) die "cannot determine keyring $kind size: $path" ;;
    esac
}

validate_passphrase_ref() {
    local path=$1 first_line
    validate_file_ref_common "passphrase file" "$path"
    if [ ! -s "$path" ]; then
        die "keyring passphrase file is empty: $path"
    fi
    IFS= read -r first_line < "$path" || true
    if [ -z "${first_line:-}" ]; then
        die "keyring passphrase file first line is empty: $path"
    fi
    unset first_line
    if [ "$(wc -c < "$path" | tr -d ' ')" -gt 1048576 ]; then
        die "keyring passphrase file is too large (max 1048576 bytes): $path"
    fi
}

validate_mac_key_ref() {
    local path=$1
    if ! mac_key_validate_file "$path"; then
        die "keyring MAC key file invalid: $MAC_KEY_ERROR"
    fi
    if path_has_traversal "$path"; then
        die "keyring MAC key path contains traversal or unsafe characters: $path"
    fi
}

validate_envelope_ref() {
    local path=$1 bytes
    if path_has_traversal "$path"; then
        die "keyring envelope path contains traversal or unsafe characters: $path"
    fi
    if [ -L "$path" ]; then
        die "keyring envelope path is a symlink (refusing): $path"
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        die "keyring envelope path is missing or not a regular readable file: $path"
    fi
    bytes=$(wc -c < "$path" | tr -d ' ' || true)
    case "$bytes" in
        ''|*[!0-9]*) die "cannot determine keyring envelope size: $path" ;;
    esac
    if [ "$bytes" -gt 1048576 ]; then
        die "keyring envelope file is too large (max 1048576 bytes): $path"
    fi
}

validate_command_ref() {
    local label=$1 cmd=$2
    if [ -z "$cmd" ] || [ "$cmd" = "-" ]; then
        die "keyring $label is empty"
    fi
    case "$cmd" in
        *$'\n'*|*$'\r'*|*$'\t'*)
            die "keyring $label contains control characters"
            ;;
    esac
    if [ "${#cmd}" -gt 8192 ]; then
        die "keyring $label is too long (max 8192 characters)"
            fi
    if [ "$(printf '%s' "$cmd" | tr -d '[:space:]')" = "" ]; then
        die "keyring $label is whitespace-only"
    fi
}

validate_keyring_refs() {
    local i id role ptype file wrap unwrap env status created retire notes
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        id=${KR_ID[$i]}
        role=${KR_ROLE[$i]}
        ptype=${KR_PTYPE[$i]}
        file=${KR_FILE[$i]}
        wrap=${KR_WRAP[$i]}
        unwrap=${KR_UNWRAP[$i]}
        env=${KR_ENV[$i]}
        status=${KR_STATUS[$i]}
        created=${KR_CREATED[$i]}
        retire=${KR_RETIRE[$i]}
        notes=${KR_NOTES[$i]}
        case "$role" in
            encryption-passphrase|mac-key)
                if [ "$ptype" != file ]; then
                    die "keyring key '$id' role '$role' requires provider_type=file (got '$ptype')"
                fi
                if [ "$wrap" != "-" ] || [ "$unwrap" != "-" ] || [ "$env" != "-" ]; then
                    die "keyring key '$id' file provider must use '-' for wrap/unwrap/envelope fields"
                fi
                if [ "$role" = encryption-passphrase ]; then
                    validate_passphrase_ref "$file"
                else
                    validate_mac_key_ref "$file"
                fi
                ;;
            kms-envelope)
                if [ "$ptype" != command ]; then
                    die "keyring key '$id' role kms-envelope requires provider_type=command (got '$ptype')"
                fi
                if [ "$file" != "-" ]; then
                    die "keyring key '$id' command provider must use '-' for file field"
                fi
                validate_command_ref "wrap_command for key '$id'" "$wrap"
                validate_command_ref "unwrap_command for key '$id'" "$unwrap"
                if [ "$env" != "-" ]; then
                    die "keyring key '$id' kms-envelope does not support envelope_file (use '-' only)"
                fi
                ;;
            mac-kms)
                if [ "$ptype" != command ]; then
                    die "keyring key '$id' role mac-kms requires provider_type=command (got '$ptype')"
                fi
                if [ "$file" != "-" ]; then
                    die "keyring key '$id' command provider must use '-' for file field"
                fi
                if [ "$wrap" != "-" ]; then
                    die "keyring key '$id' mac-kms requires wrap_command to be '-'"
                fi
                validate_command_ref "unwrap_command for key '$id'" "$unwrap"
                if [ "$env" != "-" ]; then
                    validate_envelope_ref "$env"
                fi
                ;;
            *)
                die "internal error: unvalidated role '$role' for key '$id'"
                ;;
        esac
        case "$status" in
            active|retiring|retired) ;;
            *) die "invalid keyring status '$status' for key '$id'" ;;
        esac
        if ! is_iso_utc "$created"; then
            die "invalid created_at_utc '$created' for key '$id' (expected YYYY-MM-DDTHH:MM:SSZ)"
        fi
        if [ "$retire" != "-" ] && ! is_iso_utc "$retire"; then
            die "invalid retire_after_utc '$retire' for key '$id' (expected YYYY-MM-DDTHH:MM:SSZ or '-')"
        fi
        if [ "$notes" != "-" ] && [ -n "$notes" ]; then
            if field_has_secret_pattern "$notes"; then
                die "keyring notes for key '$id' contain secret-looking material (refs-only keyring)"
            fi
        fi
        i=$((i + 1))
    done
}

load_keyring() {
    local path=$1 line line_no=0 f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11
    local tab=$'\t' seen_format=0 seen_ids="" field_count
    KR_COUNT=0
    KR_RAWLINES=()
    validate_keyring_file "$path"
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        KR_RAWLINES[$((line_no - 1))]=$line
        case "$line" in
            '')
                continue
                ;;
            '# format='*)
                if [ "$line" != "# format=$KEYRING_SCHEMA" ]; then
                    die "unsupported keyring schema header at line $line_no: $line"
                fi
                if [ "$KR_COUNT" -gt 0 ]; then
                    die "keyring format header must appear before data rows (line $line_no)"
                fi
                seen_format=$((seen_format + 1))
                continue
                ;;
            '#'*)
                continue
                ;;
        esac
        if [ "$seen_format" -eq 0 ]; then
            die "keyring is missing '# format=$KEYRING_SCHEMA' header before data rows (line $line_no)"
        fi
        case "$line" in
            *$'\r'*)
                die "keyring line $line_no contains CR/control characters"
                ;;
        esac
        field_count=$(awk -F "$tab" '{ print NF }' <<< "$line")
        if [ "$field_count" -ne 11 ]; then
            die "keyring line $line_no must have exactly 11 tab-separated fields (got $field_count)"
        fi
        IFS="$tab" read -r f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 <<< "$line"
        case "$f1" in ''|'-') die "keyring line $line_no has empty key_id" ;; esac
        if ! is_valid_key_id "$f1"; then
            die "invalid key_id '$f1' at keyring line $line_no (expected [A-Za-z0-9._:@-]+, not traversal)"
        fi
        if grep -Fqx -- "$f1" <<< "$seen_ids"; then
            die "duplicate key_id '$f1' at keyring line $line_no"
        fi
        seen_ids="${seen_ids}${f1}"$'\n'
        case "$f2" in
            encryption-passphrase|kms-envelope|mac-key|mac-kms) ;;
            *) die "invalid role '$f2' for key '$f1' at line $line_no" ;;
        esac
        case "$f3" in
            file|command) ;;
            *) die "invalid provider_type '$f3' for key '$f1' at line $line_no" ;;
        esac
        case "$f8" in
            active|retiring|retired) ;;
            *) die "invalid status '$f8' for key '$f1' at line $line_no" ;;
        esac
        if [ -z "$f1" ] || [ -z "$f2" ] || [ -z "$f3" ] || [ -z "$f4" ] || [ -z "$f5" ] || [ -z "$f6" ] || [ -z "$f7" ] || [ -z "$f8" ] || [ -z "$f9" ] || [ -z "$f10" ] || [ -z "$f11" ]; then
            die "keyring line $line_no has an empty field (use '-' for not-applicable fields)"
        fi
        if field_has_secret_pattern "$f5" || field_has_secret_pattern "$f6" || field_has_secret_pattern "$f11"; then
            die "keyring line $line_no contains secret-looking material (keyring is references-only)"
        fi
        KR_ID[$KR_COUNT]=$f1
        KR_ROLE[$KR_COUNT]=$f2
        KR_PTYPE[$KR_COUNT]=$f3
        KR_FILE[$KR_COUNT]=$f4
        KR_WRAP[$KR_COUNT]=$f5
        KR_UNWRAP[$KR_COUNT]=$f6
        KR_ENV[$KR_COUNT]=$f7
        KR_STATUS[$KR_COUNT]=$f8
        KR_CREATED[$KR_COUNT]=$f9
        KR_RETIRE[$KR_COUNT]=$f10
        KR_NOTES[$KR_COUNT]=$f11
        KR_COUNT=$((KR_COUNT + 1))
    done < "$path"
    if [ "$seen_format" -ne 1 ]; then
        die "keyring must contain exactly one '# format=$KEYRING_SCHEMA' header (found $seen_format): $path"
    fi
    if [ "$KR_COUNT" -lt 1 ]; then
        die "keyring has no key entries: $path"
    fi
    validate_keyring_refs
}

kr_find_by_id() {
    local id=$1 i
    KR_FIND_INDEX=-1
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        if [ "${KR_ID[$i]}" = "$id" ]; then
            KR_FIND_INDEX=$i
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

kr_status_usable() {
    case "${1:-}" in
        active|retiring) return 0 ;;
        *) return 1 ;;
    esac
}

kr_count_status_role() {
    local status=$1 role=$2 i n=0
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        if [ "${KR_STATUS[$i]}" = "$status" ] && [ "${KR_ROLE[$i]}" = "$role" ]; then
            n=$((n + 1))
        fi
        i=$((i + 1))
    done
    printf '%s\n' "$n"
}

resolve_mac_entry() {
    local id=$1 idx role
    if ! kr_find_by_id "$id"; then
        RES_ERROR="unknown MAC key id '$id' (no keyring entry)"
        return 1
    fi
    idx=$KR_FIND_INDEX
    role=${KR_ROLE[$idx]}
    case "$role" in
        mac-key|mac-kms) ;;
        *)
            RES_ERROR="key id '$id' in keyring has role '$role', expected mac-key or mac-kms"
            return 1
            ;;
    esac
    if ! kr_status_usable "${KR_STATUS[$idx]}"; then
        RES_ERROR="MAC key id '$id' is retired in keyring (not usable for verification)"
        return 1
    fi
    RES_INDEX=$idx
    RES_ID=${KR_ID[$idx]}
    RES_ROLE=$role
    RES_PTYPE=${KR_PTYPE[$idx]}
    RES_FILE=${KR_FILE[$idx]}
    RES_WRAP=${KR_WRAP[$idx]}
    RES_UNWRAP=${KR_UNWRAP[$idx]}
    RES_ENV=${KR_ENV[$idx]}
    RES_STATUS=${KR_STATUS[$idx]}
    return 0
}

resolve_kms_entry() {
    local id=$1 idx role
    if ! kr_find_by_id "$id"; then
        RES_ERROR="unknown kms-envelope key id '$id' (no keyring entry)"
        return 1
    fi
    idx=$KR_FIND_INDEX
    role=${KR_ROLE[$idx]}
    if [ "$role" != kms-envelope ]; then
        RES_ERROR="key id '$id' in keyring has role '$role', expected kms-envelope"
        return 1
    fi
    if ! kr_status_usable "${KR_STATUS[$idx]}"; then
        RES_ERROR="kms-envelope key id '$id' is retired in keyring (not usable for verification)"
        return 1
    fi
    RES_INDEX=$idx
    RES_ID=${KR_ID[$idx]}
    RES_ROLE=$role
    RES_PTYPE=${KR_PTYPE[$idx]}
    RES_FILE=${KR_FILE[$idx]}
    RES_WRAP=${KR_WRAP[$idx]}
    RES_UNWRAP=${KR_UNWRAP[$idx]}
    RES_ENV=${KR_ENV[$idx]}
    RES_STATUS=${KR_STATUS[$idx]}
    return 0
}

resolve_any_entry() {
    local id=$1
    if ! kr_find_by_id "$id"; then
        RES_ERROR="unknown key id '$id' (no keyring entry)"
        return 1
    fi
    RES_INDEX=$KR_FIND_INDEX
    RES_ID=${KR_ID[$KR_FIND_INDEX]}
    RES_ROLE=${KR_ROLE[$KR_FIND_INDEX]}
    RES_PTYPE=${KR_PTYPE[$KR_FIND_INDEX]}
    RES_FILE=${KR_FILE[$KR_FIND_INDEX]}
    RES_WRAP=${KR_WRAP[$KR_FIND_INDEX]}
    RES_UNWRAP=${KR_UNWRAP[$KR_FIND_INDEX]}
    RES_ENV=${KR_ENV[$KR_FIND_INDEX]}
    RES_STATUS=${KR_STATUS[$KR_FIND_INDEX]}
    return 0
}

# Build MAC flags for an already resolved keyring index (RES_*).
MAC_FLAGS=()
MAC_FLAG_COUNT=0
mac_flags_for_entry() {
    local idx=$1
    MAC_FLAGS=()
    MAC_FLAG_COUNT=0
    case "${KR_PTYPE[$idx]}" in
        file)
            MAC_FLAGS[0]=--mac-key-file
            MAC_FLAGS[1]=${KR_FILE[$idx]}
            MAC_FLAGS[2]=--mac-key-id
            MAC_FLAGS[3]=${KR_ID[$idx]}
            MAC_FLAG_COUNT=4
            ;;
        command)
            MAC_FLAGS[0]=--mac-kms-unwrap-command
            MAC_FLAGS[1]=${KR_UNWRAP[$idx]}
            MAC_FLAGS[2]=--mac-key-id
            MAC_FLAGS[3]=${KR_ID[$idx]}
            MAC_FLAG_COUNT=4
            if [ "${KR_ENV[$idx]}" != "-" ]; then
                MAC_FLAGS[4]=--mac-kms-envelope-file
                MAC_FLAGS[5]=${KR_ENV[$idx]}
                MAC_FLAG_COUNT=6
            fi
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# Build --new-mac-* flags for a target independent MAC keyring entry.
NEW_MAC_FLAGS=()
NEW_MAC_FLAG_COUNT=0
new_mac_flags_for_entry() {
    local idx=$1
    NEW_MAC_FLAGS=()
    NEW_MAC_FLAG_COUNT=0
    case "${KR_PTYPE[$idx]}" in
        file)
            NEW_MAC_FLAGS[0]=--new-mac-key-file
            NEW_MAC_FLAGS[1]=${KR_FILE[$idx]}
            NEW_MAC_FLAGS[2]=--new-mac-key-id
            NEW_MAC_FLAGS[3]=${KR_ID[$idx]}
            NEW_MAC_FLAG_COUNT=4
            ;;
        command)
            NEW_MAC_FLAGS[0]=--new-mac-kms-unwrap-command
            NEW_MAC_FLAGS[1]=${KR_UNWRAP[$idx]}
            NEW_MAC_FLAGS[2]=--new-mac-key-id
            NEW_MAC_FLAGS[3]=${KR_ID[$idx]}
            NEW_MAC_FLAG_COUNT=4
            if [ "${KR_ENV[$idx]}" != "-" ]; then
                NEW_MAC_FLAGS[4]=--new-mac-kms-envelope-file
                NEW_MAC_FLAGS[5]=${KR_ENV[$idx]}
                NEW_MAC_FLAG_COUNT=6
            fi
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# --- Unified artifact discovery --------------------------------------------

add_artifact() {
    # type store name path object format enc key_id mac_source mac_id
    # immutable offsite notes discerr
    local idx=$ART_COUNT
    ART_TYPE[$idx]=$1
    ART_STORE[$idx]=$2
    ART_NAME[$idx]=$3
    ART_PATH[$idx]=$4
    ART_OBJECT[$idx]=$5
    ART_FORMAT[$idx]=$6
    ART_ENC[$idx]=$7
    ART_KEY_ID[$idx]=$8
    ART_MAC_SOURCE[$idx]=$9
    ART_MAC_ID[$idx]=${10}
    ART_IMMUTABLE[$idx]=${11}
    ART_OFFSITE[$idx]=${12}
    ART_OBJ_NOTES[$idx]=${13:-}
    ART_DISC_ERR[$idx]=${14:-}
    ART_VERIFIED[$idx]=0
    ART_USED_ENC[$idx]=""
    ART_USED_MAC[$idx]=""
    ART_ERROR[$idx]=${14:-}
    ART_ACTION[$idx]=""
    ART_REF_ROLE[$idx]=""
    ART_COUNT=$((ART_COUNT + 1))
}

reset_artifacts() {
    ART_COUNT=0
    ART_TYPE=()
    ART_STORE=()
    ART_NAME=()
    ART_PATH=()
    ART_OBJECT=()
    ART_FORMAT=()
    ART_ENC=()
    ART_KEY_ID=()
    ART_MAC_SOURCE=()
    ART_MAC_ID=()
    ART_IMMUTABLE=()
    ART_OFFSITE=()
    ART_OBJ_NOTES=()
    ART_DISC_ERR=()
    ART_VERIFIED=()
    ART_USED_ENC=()
    ART_USED_MAC=()
    ART_ERROR=()
    ART_ACTION=()
    ART_REF_ROLE=()
}

reset_errors() {
    ERR_COUNT=0
    ERRORS=()
    WARN_COUNT=0
    WARNINGS=()
}

meta_field() {
    local file=$1 key=$2
    sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -n 1 | tr -d '\r' || true
}

meta_count() {
    local file=$1 key=$2
    grep -c "^${key}=" "$file" 2>/dev/null || true
}

resolve_existing_dir() {
    local path=$1 label=$2
    if [ -z "$path" ]; then
        die "$label directory is empty"
    fi
    if [ -L "$path" ]; then
        die "$label directory is a symlink (refusing): $path"
    fi
    if [ ! -d "$path" ]; then
        die "$label directory does not exist or is not a directory: $path"
    fi
    (cd "$path" && pwd -P) || die "cannot resolve $label directory: $path"
}

discover_logical_dir() {
    local dir=$1 is_offsite=$2 require_immutable=$3
    local imm="$dir/immutable-manifest.tsv" imm_bases="" imm_exists=0 offsite_marker=0
    local list path base meta src_count id_count src id enc keyid mac_alg cmac
    local fmt backup_file discerr entry_off imm_entry
    if [ -e "$imm" ] || [ -L "$imm" ]; then
        if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
            add_error "logical immutable-manifest.tsv is not a regular readable file: $imm"
        else
            imm_exists=1
            imm_bases=$(awk -F '\t' '!/^#/ && NF && $0 !~ /^[ \t]*$/ { print $2 }' "$imm" 2>/dev/null || true)
        fi
    elif [ "$require_immutable" -eq 1 ]; then
        add_error "logical offsite immutable directory is missing immutable-manifest.tsv: $dir"
    fi
    if [ -e "$dir/offsite-manifest.tsv" ]; then
        offsite_marker=1
    fi
    list=$(find "$dir" -mindepth 1 -maxdepth 1 \( -name '*.dump' -o -name '*.dump.enc' \) -print 2>/dev/null | sort) \
        || { add_error "failed to enumerate logical backups in $dir"; return 0; }
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        meta="$path.meta"
        discerr=""
        fmt=""
        enc="none"
        keyid="none"
        mac_alg="none"
        cmac="none"
        src="derived"
        id="none"
        backup_file=""
        if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
            discerr="logical backup is not a regular readable non-symlink file: $path"
        elif [ -L "$meta" ]; then
            discerr="logical metadata is a symlink: $meta"
        elif [ ! -f "$meta" ] || [ ! -r "$meta" ]; then
            discerr="logical metadata sidecar is missing or not readable: $meta"
        elif [ ! -s "$meta" ]; then
            discerr="logical metadata sidecar is empty: $meta"
        else
            fmt=$(meta_field "$meta" format)
            backup_file=$(meta_field "$meta" backup_file)
            enc=$(meta_field "$meta" encryption)
            [ -n "$enc" ] || enc="none"
            keyid=$(meta_field "$meta" kms_key_id)
            [ -n "$keyid" ] || keyid="none"
            mac_alg=$(meta_field "$meta" mac_alg)
            [ -n "$mac_alg" ] || mac_alg="none"
            cmac=$(meta_field "$meta" ciphertext_mac)
            [ -n "$cmac" ] || cmac="none"
            src_count=$(meta_count "$meta" mac_key_source)
            id_count=$(meta_count "$meta" mac_key_id)
            if [ "$enc" = none ]; then
                src="none"
                id="none"
            elif [ "$src_count" -eq 0 ] && [ "$id_count" -eq 0 ]; then
                src="derived"
                id="none"
            elif [ "$src_count" -eq 1 ] && [ "$id_count" -eq 1 ]; then
                src=$(meta_field "$meta" mac_key_source)
                id=$(meta_field "$meta" mac_key_id)
                if ! mac_key_validate_meta "$src" "$id"; then
                    discerr="invalid MAC key fields in $meta: $MAC_KEY_ERROR"
                fi
            else
                discerr="metadata must contain mac_key_source and mac_key_id together or neither: $meta"
            fi
            if [ "$fmt" != "pgrust-backup-metadata-v1" ]; then
                discerr="unsupported or missing metadata format '$fmt': $meta"
            fi
            if [ "$backup_file" != "$base" ]; then
                discerr="metadata backup_file '$backup_file' does not match '$base': $meta"
            fi
        fi
        imm_entry=0
        if [ "$imm_exists" -eq 1 ]; then
            if grep -Fqx -- "$base" <<< "$imm_bases"; then
                imm_entry=1
            elif [ -z "$discerr" ]; then
                discerr="logical backup not recorded in immutable-manifest.tsv: $base"
            fi
        fi
        entry_off=0
        if [ "$is_offsite" -eq 1 ] || [ "$offsite_marker" -eq 1 ] || [ "$imm_exists" -eq 1 ]; then
            entry_off=1
        fi
        if [ "$mac_alg" = none ] && [ "$enc" != none ]; then
            discerr="${discerr}${discerr:+; }metadata missing mac_alg/ciphertext_mac"
        elif [ "$mac_alg" != none ] && [ "$mac_alg" != "$MAC_ALG" ]; then
            discerr="${discerr}${discerr:+; }unsupported mac_alg '$mac_alg'"
        elif [ "$mac_alg" = "$MAC_ALG" ] && ! is_mac_hex "$cmac"; then
            discerr="${discerr}${discerr:+; }invalid ciphertext_mac"
        fi
        add_artifact logical "$dir" "$base" "$path" "$path" \
            "pgrust-backup-metadata-v1" "$enc" "$keyid" "$src" "$id" \
            "$imm_entry" "$entry_off" "mac_alg=$mac_alg ciphertext_mac=$cmac" "$discerr"
    done <<EOF
$list
EOF
    for entry in "$dir"/*.dump.sha256 "$dir"/*.dump.meta "$dir"/*.dump.enc.sha256 "$dir"/*.dump.enc.meta; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        base=$(basename "$entry")
        case "$base" in
            *.sha256) base=${base%.sha256} ;;
            *.meta) base=${base%.meta} ;;
        esac
        if [ ! -e "$dir/$base" ] && [ ! -L "$dir/$base" ]; then
            add_error "logical orphan sidecar without backup artifact: $entry"
        fi
    done
}

discover_basebackup_dir() {
    local dir=$1 is_offsite=$2 require_immutable=$3
    local list entry base manifest first_line data_line fields discerr
    local stored csha cbytes enc keyid mac_alg cmac src id imm_exists imm_entry entry_off
    local label_dir imm
    list=$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | sort) \
        || { add_error "failed to enumerate basebackup store: $dir"; return 0; }
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        base=$(basename "$entry")
        if [ -L "$entry" ] || [ ! -d "$entry" ]; then
            add_error "unexpected non-directory/symlink entry in basebackup store: $entry"
            continue
        fi
        if ! [[ "$base" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
            add_error "invalid basebackup label directory name '$base': $entry"
            continue
        fi
        label_dir=$entry
        manifest="$label_dir/basebackup-manifest.tsv"
        imm="$label_dir/immutable-manifest.tsv"
        imm_exists=0
        imm_entry=0
        if [ -e "$imm" ] || [ -L "$imm" ]; then
            if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
                add_error "basebackup immutable-manifest.tsv is not regular/readable: $imm"
            else
                imm_exists=1
                imm_entry=1
            fi
        elif [ "$require_immutable" -eq 1 ]; then
            add_error "basebackup label is missing immutable-manifest.tsv: $label_dir"
        fi
        entry_off=0
        if [ "$is_offsite" -eq 1 ] || [ "$imm_exists" -eq 1 ]; then
            entry_off=1
        fi
        discerr=""
        stored=basebackup.tar.enc
        enc=openssl-aes-256-cbc
        keyid=none
        mac_alg=hmac-sha256
        cmac=none
        src=derived
        id=none
        first_line=""
        if [ -L "$manifest" ]; then
            discerr="basebackup manifest is a symlink: $manifest"
        elif [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
            discerr="basebackup manifest is missing or not readable: $manifest"
        elif [ ! -s "$manifest" ]; then
            discerr="basebackup manifest is empty: $manifest"
        else
            first_line=$(head -n 1 "$manifest" 2>/dev/null | tr -d '\r')
            data_line=$(awk 'NF && $0 !~ /^#/ { print; exit }' "$manifest" 2>/dev/null || true)
            case "$first_line" in
                "# format=pgrust-basebackup-manifest-v2")
                    if [ -n "$data_line" ]; then
                        fields=$(awk -F '\t' '{ print NF }' <<< "$data_line")
                    else
                        fields=0
                    fi
                    if [ "$fields" -ne 13 ]; then
                        discerr="basebackup v2 manifest must have 13 fields per record (got $fields): $manifest"
                    else
                        IFS=$'\t' read -r _ _ stored _ _ _ csha cbytes enc keyid _ mac_alg cmac <<< "$data_line"
                    fi
                    ;;
                "# format=pgrust-basebackup-manifest-v3")
                    if [ -n "$data_line" ]; then
                        fields=$(awk -F '\t' '{ print NF }' <<< "$data_line")
                    else
                        fields=0
                    fi
                    if [ "$fields" -ne 15 ]; then
                        discerr="basebackup v3 manifest must have 15 fields per record (got $fields): $manifest"
                    else
                        IFS=$'\t' read -r _ _ stored _ _ _ csha cbytes enc keyid _ mac_alg cmac src id <<< "$data_line"
                    fi
                    ;;
                *)
                    discerr="invalid basebackup manifest header (expected v2/v3): $manifest"
                    ;;
            esac
            if [ -z "$discerr" ]; then
                if ! mac_key_validate_meta "$src" "$id"; then
                    discerr="invalid MAC key fields in basebackup manifest: $MAC_KEY_ERROR"
                fi
                if [ "$enc" != "openssl-aes-256-cbc" ]; then
                    discerr="unsupported basebackup manifest encryption '$enc': $manifest"
                fi
                if [ "$keyid" != "none" ]; then
                    discerr="unsupported basebackup manifest key_id '$keyid' (expected none): $manifest"
                fi
                if [ "$mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$cmac"; then
                    discerr="missing/invalid basebackup mac_alg or ciphertext_mac: $manifest"
                fi
            fi
        fi
        add_artifact basebackup "$dir" "$base" "$label_dir" "$label_dir" \
            "$first_line" "$enc" "$keyid" "$src" "$id" \
            "$imm_entry" "$entry_off" "stored_name=$stored" "$discerr"
        ART_OBJECT[$((ART_COUNT - 1))]="$label_dir/$stored"
    done <<EOF
$list
EOF
}

discover_wal_dir() {
    local dir=$1 is_offsite=$2 require_immutable=$3
    local manifest="$dir/wal-archive-manifest.tsv" imm="$dir/immutable-manifest.tsv"
    local imm_exists=0 imm_names="" first_line line fields fields_expected
    local version name stored csha cbytes enc keyid mac_alg cmac src id discerr
    local entry_off count=0 line_no=0
    imm_exists=0
    if [ -e "$imm" ] || [ -L "$imm" ]; then
        if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
            add_error "WAL immutable-manifest.tsv is not regular/readable: $imm"
        else
            imm_exists=1
            imm_names=$(awk -F '\t' '!/^#/ && NF && $0 !~ /^[ \t]*$/ { print $2 }' "$imm" 2>/dev/null || true)
        fi
    elif [ "$require_immutable" -eq 1 ]; then
        add_error "WAL offsite immutable directory is missing immutable-manifest.tsv: $dir"
    fi
    if [ -L "$manifest" ]; then
        add_error "WAL archive manifest is a symlink: $manifest"
        return 0
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        add_error "WAL archive manifest is missing or not readable: $manifest"
        return 0
    fi
    if [ ! -s "$manifest" ]; then
        add_error "WAL archive manifest is empty: $manifest"
        return 0
    fi
    first_line=$(head -n 1 "$manifest" 2>/dev/null | tr -d '\r')
    case "$first_line" in
        "# format=pgrust-wal-archive-manifest-v2")
            version=2
            fields_expected=12
            ;;
        "# format=pgrust-wal-archive-manifest-v3")
            version=3
            fields_expected=14
            ;;
        *)
            add_error "invalid WAL archive manifest header (expected v2/v3): $manifest"
            return 0
            ;;
    esac
    entry_off=0
    if [ "$is_offsite" -eq 1 ] || [ "$imm_exists" -eq 1 ]; then
        entry_off=1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        fields=$(awk -F '\t' '{ print NF }' <<< "$line")
        discerr=""
        name=""
        stored=""
        csha=""
        cbytes=""
        enc="openssl-aes-256-cbc"
        keyid=none
        mac_alg=hmac-sha256
        cmac=none
        src=derived
        id=none
        if [ "$fields" -ne "$fields_expected" ]; then
            discerr="WAL archive manifest line $line_no has $fields fields (expected $fields_expected): $manifest"
        else
            if [ "$version" -eq 2 ]; then
                IFS=$'\t' read -r _ name stored _ _ csha cbytes enc keyid _ mac_alg cmac <<< "$line"
                src=derived
                id=none
            else
                IFS=$'\t' read -r _ name stored _ _ csha cbytes enc keyid _ mac_alg cmac src id <<< "$line"
                if ! mac_key_validate_meta "$src" "$id"; then
                    discerr="invalid MAC key fields in WAL archive manifest line $line_no: $MAC_KEY_ERROR"
                fi
            fi
            if [ "$enc" != "openssl-aes-256-cbc" ]; then
                discerr="${discerr}${discerr:+; }unsupported WAL encryption '$enc'"
            fi
            if [ "$keyid" != "none" ]; then
                discerr="${discerr}${discerr:+; }unsupported WAL key_id '$keyid' (expected none)"
            fi
            if [ "$mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$cmac"; then
                discerr="${discerr}${discerr:+; }missing/invalid WAL mac_alg/ciphertext_mac"
            fi
        fi
        if [ "$imm_exists" -eq 1 ] && [ -n "$name" ]; then
            if ! grep -Fqx -- "$name" <<< "$imm_names"; then
                if [ -z "$discerr" ]; then
                    discerr="WAL entry '$name' not recorded in immutable-manifest.tsv"
                fi
            fi
        fi
        add_artifact wal "$dir" "$name" "$dir/$stored" "$dir/$stored" \
            "pgrust-wal-archive-manifest-v$version" "$enc" "$keyid" "$src" "$id" \
            "$imm_exists" "$entry_off" "stored_name=$stored ciphertext_sha256=$csha ciphertext_bytes=$cbytes" "$discerr"
        count=$((count + 1))
    done < "$manifest"
    if [ "$count" -lt 1 ]; then
        add_error "WAL archive manifest has no data records: $manifest"
    fi
}

discover_offsite_dir() {
    local dir=$1 require_immutable=$2
    local wal_manifest="$dir/wal-archive-manifest.tsv"
    local imm="$dir/immutable-manifest.tsv"
    local first_line="" has_base_labels=0
    if [ -e "$wal_manifest" ] || [ -L "$wal_manifest" ]; then
        discover_wal_dir "$dir" 1 "$require_immutable"
        return 0
    fi
    local found_manifest=""
    found_manifest=$(find "$dir" -mindepth 2 -maxdepth 2 -name basebackup-manifest.tsv -print -quit 2>/dev/null || true)
    if [ -n "$found_manifest" ]; then
        has_base_labels=1
    fi
    if [ "$has_base_labels" -eq 1 ]; then
        discover_basebackup_dir "$dir" 1 "$require_immutable"
        return 0
    fi
    if [ -e "$imm" ] || [ -L "$imm" ]; then
        if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
            add_error "offsite immutable-manifest.tsv is not regular/readable: $imm"
            return 0
        fi
        first_line=$(head -n 1 "$imm" 2>/dev/null | tr -d '\r')
        case "$first_line" in
            "# format=pgrust-immutable-offsite-manifest-v2"|"# format=pgrust-immutable-offsite-manifest-v3")
                discover_logical_dir "$dir" 1 "$require_immutable"
                return 0
                ;;
        esac
    fi
    found_manifest=$(find "$dir" -mindepth 1 -maxdepth 1 \( -name '*.dump' -o -name '*.dump.enc' \) -print -quit 2>/dev/null || true)
    if [ -n "$found_manifest" ]; then
        discover_logical_dir "$dir" 1 "$require_immutable"
        return 0
    fi
    if [ -e "$dir/offsite-manifest.tsv" ]; then
        discover_logical_dir "$dir" 1 "$require_immutable"
        return 0
    fi
    add_error "cannot determine offsite store layout in directory: $dir"
}

discover_all_stores() {
    local i
    reset_artifacts
    reset_errors
    i=0
    while [ "$i" -lt "$LOGICAL_DIR_COUNT" ]; do
        discover_logical_dir "${LOGICAL_DIRS[$i]}" 0 0
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$BASE_DIR_COUNT" ]; do
        discover_basebackup_dir "${BASE_DIRS[$i]}" 0 0
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$WAL_DIR_COUNT" ]; do
        discover_wal_dir "${WAL_DIRS[$i]}" 0 0
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$OFFSITE_DIR_COUNT" ]; do
        discover_offsite_dir "${OFFSITE_DIRS[$i]}" "$OFFSITE_IMMUTABLE"
        i=$((i + 1))
    done
}

# --- Verification helpers --------------------------------------------------

resolve_hmac_helper() {
    [ -f "$HMAC_HELPER" ] && [ -r "$HMAC_HELPER" ] || die "shared HMAC helper is missing or unreadable: $HMAC_HELPER"
    command -v perl >/dev/null 2>&1 || die "perl is required for HMAC-SHA256 authentication (Digest::SHA core module)"
}

require_openssl() {
    if [ -n "$OPENSSL_BIN" ]; then
        [ -x "$OPENSSL_BIN" ] || die "OPENSSL_BIN is not executable: $OPENSSL_BIN"
        return 0
    fi
    if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
        die "openssl is required for encrypted artifact verification/decryption checks"
    fi
}

PASS_IDX=()
PASS_IDX_COUNT=0
collect_usable_passphrase_entries() {
    local i
    PASS_IDX=()
    PASS_IDX_COUNT=0
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        if [ "${KR_ROLE[$i]}" = "encryption-passphrase" ] && kr_status_usable "${KR_STATUS[$i]}"; then
            PASS_IDX[$PASS_IDX_COUNT]=$i
            PASS_IDX_COUNT=$((PASS_IDX_COUNT + 1))
        fi
        i=$((i + 1))
    done
}

decrypt_check_passfile() {
    local artifact=$1 passfile=$2
    require_openssl
    "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$passfile" -in "$artifact" -out /dev/null >/dev/null 2>&1
}

decrypt_check_hex() {
    local artifact=$1 dek_hex=$2
    require_openssl
    printf '%s\n' "$dek_hex" | "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" \
        -md "$ENC_KDF_DIGEST" -pass stdin -in "$artifact" -out /dev/null >/dev/null 2>&1
}

# Identify the unique active/retiring passphrase entry that decrypts artifact.
# Sets PASS_MATCH_ERR on failure.
identify_passphrase_by_decrypt() {
    local artifact=$1 i matches=0 match_idx=-1
    PASS_MATCH_ERR=""
    PASS_MATCH_IDX=-1
    PASS_MATCH_FILE=""
    collect_usable_passphrase_entries
    if [ "$PASS_IDX_COUNT" -eq 0 ]; then
        PASS_MATCH_ERR="no active/retiring encryption-passphrase key is configured in keyring"
        return 1
    fi
    i=0
    while [ "$i" -lt "$PASS_IDX_COUNT" ]; do
        if decrypt_check_passfile "$artifact" "${KR_FILE[${PASS_IDX[$i]}]}"; then
            matches=$((matches + 1))
            match_idx=${PASS_IDX[$i]}
        fi
        i=$((i + 1))
    done
    if [ "$matches" -eq 0 ]; then
        PASS_MATCH_ERR="no configured active/retiring encryption-passphrase key decrypts artifact (wrong/missing key or tampered ciphertext)"
        return 1
    fi
    if [ "$matches" -gt 1 ]; then
        PASS_MATCH_ERR="ambiguous: $matches active/retiring encryption-passphrase keys decrypt artifact (fail closed)"
        return 1
    fi
    PASS_MATCH_IDX=$match_idx
    PASS_MATCH_FILE=${KR_FILE[$match_idx]}
    return 0
}

unwrap_kms_entry_to_file() {
    local idx=$1 wrapped_b64=$2 outfile=$3
    local cmd key_id
    cmd=${KR_UNWRAP[$idx]}
    key_id=${KR_ID[$idx]}
    local tmpdir wrapped stderr_file rc bytes
    require_openssl
    tmpdir=$(mktemp -d "$WORK_TMP/kms-unwrap.XXXXXX") || { UNWRAP_ERR="cannot create private KMS unwrap temp dir"; return 1; }
    chmod 700 "$tmpdir" || { rm -rf -- "$tmpdir"; UNWRAP_ERR="cannot secure KMS unwrap temp dir"; return 1; }
    wrapped="$tmpdir/wrapped.bin"
    stderr_file="$tmpdir/stderr.log"
    if ! printf '%s' "$wrapped_b64" | "$OPENSSL_BIN" base64 -d -A > "$wrapped" 2>/dev/null; then
        rm -rf -- "$tmpdir"
        UNWRAP_ERR="failed to decode wrapped_dek from metadata"
        return 1
    fi
    : > "$outfile" || { rm -rf -- "$tmpdir"; UNWRAP_ERR="cannot create private DEK output"; return 1; }
    chmod 600 "$outfile" 2>/dev/null || true
    set +e
    ( ulimit -f 128 2>/dev/null || true; KMS_KEY_ID="$key_id" /bin/sh -c "$cmd" ) \
        < "$wrapped" > "$outfile" 2> "$stderr_file"
    rc=$?
    set -e
    rm -rf -- "$tmpdir"
    if [ "$rc" -ne 0 ]; then
        UNWRAP_ERR="kms unwrap command failed for key id '$key_id'"
        return 1
    fi
    bytes=$(wc -c < "$outfile" | tr -d ' ' || true)
    if [ "$bytes" != 32 ]; then
        UNWRAP_ERR="kms unwrap command for key id '$key_id' returned $bytes bytes (expected exactly 32)"
        return 1
    fi
    return 0
}

# Resolve MAC key material for an artifact and run metadata HMAC check.
# Args: artifact meta key_source key_id cmac
# Uses keyring arrays directly. Sets VER_ERR on failure.
verify_independent_mac_meta() {
    local artifact=$1 meta=$2 key_id=$3 cmac=$4
    local idx tmpdir keyfile rc=1
    VER_ERR=""
    if ! resolve_mac_entry "$key_id"; then
        VER_ERR=$RES_ERROR
        return 1
    fi
    idx=$RES_INDEX
    if [ "${KR_PTYPE[$idx]}" = "file" ]; then
        if ! mac_key_validate_file "${KR_FILE[$idx]}"; then
            VER_ERR=$MAC_KEY_ERROR
            return 1
        fi
        keyfile=${KR_FILE[$idx]}
    else
        tmpdir=$(mktemp -d "$WORK_TMP/mac-unwrap.XXXXXX") || { VER_ERR="cannot create private MAC unwrap temp dir"; return 1; }
        chmod 700 "$tmpdir" || { rm -rf -- "$tmpdir"; VER_ERR="cannot secure MAC unwrap temp dir"; return 1; }
        keyfile="$tmpdir/mac-key.bin"
        if ! mac_key_run_kms_unwrap "${KR_UNWRAP[$idx]}" "${KR_ENV[$idx]}" "$keyfile" "$key_id"; then
            VER_ERR=$MAC_KEY_ERROR
            rm -rf -- "$tmpdir"
            return 1
        fi
    fi
    if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
        | perl "$HMAC_HELPER" --mac-key-file "$keyfile" --data "$artifact" --context-file - --check "$cmac" >/dev/null 2>&1; then
        VER_ERR="ciphertext MAC verification failed (wrong MAC key or tampered ciphertext/metadata)"
        rc=1
    else
        rc=0
    fi
    if [ -n "${tmpdir:-}" ] && [ -d "$tmpdir" ]; then
        rm -rf -- "$tmpdir"
    fi
    return "$rc"
}

verify_logical_artifact() {
    local idx=$1
    local path meta sha_side base discerr
    path=${ART_PATH[$idx]}
    meta="${ART_PATH[$idx]}.meta"
    sha_side="${ART_PATH[$idx]}.sha256"
    base=${ART_NAME[$idx]}
    discerr=${ART_DISC_ERR[$idx]}
    local fmt backup_file sha m_sha bytes m_bytes enc cipher kdf iter digest
    local kms_scheme kms_key wrapped mac_alg cmac src id src_count id_count
    local side_line side_sha side_name actual_sha actual_bytes meta_sha
    local keyfile tmpdir matches match_idx i dek_file dek_hex rc
    VER_ERR=""
    ART_VERIFIED[$idx]=0
    ART_ERROR[$idx]=""
    if [ -n "$discerr" ]; then
        ART_ERROR[$idx]=$discerr
        return 1
    fi
    if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
        ART_ERROR[$idx]="logical backup is missing, unreadable, or a symlink: $path"
        return 1
    fi
    if [ -L "$sha_side" ] || [ ! -f "$sha_side" ] || [ ! -r "$sha_side" ]; then
        ART_ERROR[$idx]="logical checksum sidecar is missing or not a regular readable file: $sha_side"
        return 1
    fi
    if [ -L "$meta" ] || [ ! -f "$meta" ] || [ ! -r "$meta" ]; then
        ART_ERROR[$idx]="logical metadata is missing or not a regular readable file: $meta"
        return 1
    fi
    actual_sha=$(sha256_file "$path") || { ART_ERROR[$idx]="failed to hash ciphertext: $path"; return 1; }
    actual_sha=$(lower_hex "$actual_sha")
    side_line=$(awk 'NR == 1 { print; exit }' "$sha_side")
    if [[ ! "$side_line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
        ART_ERROR[$idx]="invalid checksum sidecar format: $sha_side"
        return 1
    fi
    side_sha=$(lower_hex "${BASH_REMATCH[1]}")
    side_name=${BASH_REMATCH[2]}
    if [ "$side_name" != "$base" ] || [ "$side_sha" != "$actual_sha" ]; then
        ART_ERROR[$idx]="checksum sidecar does not match ciphertext: $sha_side"
        return 1
    fi
    fmt=$(meta_field "$meta" format)
    backup_file=$(meta_field "$meta" backup_file)
    sha=$(meta_field "$meta" sha256)
    bytes=$(meta_field "$meta" dump_bytes)
    enc=$(meta_field "$meta" encryption)
    [ -n "$enc" ] || enc="none"
    actual_bytes=$(wc -c < "$path" | tr -d ' ')
    meta_sha=$(lower_hex "$sha")
    if [ "$fmt" != "pgrust-backup-metadata-v1" ] || [ "$backup_file" != "$base" ]; then
        ART_ERROR[$idx]="metadata format/backup_file mismatch: $meta"
        return 1
    fi
    if [ "$meta_sha" != "$actual_sha" ] || [ "$bytes" != "$actual_bytes" ]; then
        ART_ERROR[$idx]="metadata sha256/dump_bytes mismatch: $meta"
        return 1
    fi
    mac_alg=$(meta_field "$meta" mac_alg)
    [ -n "$mac_alg" ] || mac_alg="none"
    cmac=$(meta_field "$meta" ciphertext_mac)
    [ -n "$cmac" ] || cmac="none"
    if [ "$enc" = none ]; then
        if [ "$mac_alg" != none ] || [ "$cmac" != none ]; then
            ART_ERROR[$idx]="unencrypted logical metadata unexpectedly has MAC fields: $meta"
            return 1
        fi
        ART_USED_ENC[$idx]="none"
        ART_USED_MAC[$idx]="none"
        ART_VERIFIED[$idx]=1
        return 0
    fi
    cipher=$(meta_field "$meta" cipher)
    kdf=$(meta_field "$meta" kdf)
    iter=$(meta_field "$meta" kdf_iter)
    digest=$(meta_field "$meta" kdf_digest)
    if [ "$cipher" != "aes-256-cbc" ] || [ "$kdf" != "pbkdf2" ] || [ "$iter" != "$ENC_KDF_ITER" ] || [ "$digest" != "$ENC_KDF_DIGEST" ]; then
        ART_ERROR[$idx]="unsupported cipher/kdf fields in metadata: $meta"
        return 1
    fi
    if [ "$mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$cmac"; then
        ART_ERROR[$idx]="missing/invalid mac_alg or ciphertext_mac in metadata: $meta"
        return 1
    fi
    cmac=$(lower_hex "$cmac")
    src_count=$(meta_count "$meta" mac_key_source)
    id_count=$(meta_count "$meta" mac_key_id)
    if [ "$src_count" -eq 0 ] && [ "$id_count" -eq 0 ]; then
        src=derived
        id=none
    elif [ "$src_count" -eq 1 ] && [ "$id_count" -eq 1 ]; then
        src=$(meta_field "$meta" mac_key_source)
        id=$(meta_field "$meta" mac_key_id)
        if ! mac_key_validate_meta "$src" "$id"; then
            ART_ERROR[$idx]="invalid MAC key fields in metadata: $MAC_KEY_ERROR"
            return 1
        fi
    else
        ART_ERROR[$idx]="metadata must contain mac_key_source and mac_key_id together or neither: $meta"
        return 1
    fi
    # Ensure exactly one mac field line each.
    if [ "$(meta_count "$meta" mac_alg)" -ne 1 ] || [ "$(meta_count "$meta" ciphertext_mac)" -ne 1 ]; then
        ART_ERROR[$idx]="metadata must contain exactly one mac_alg and ciphertext_mac line: $meta"
        return 1
    fi
    case "$enc" in
        openssl-aes-256-cbc)
            if [ "$src" = derived ]; then
                collect_usable_passphrase_entries
                if [ "$PASS_IDX_COUNT" -eq 0 ]; then
                    ART_ERROR[$idx]="no active/retiring encryption-passphrase key is configured in keyring"
                    return 1
                fi
                matches=0
                match_idx=-1
                i=0
                while [ "$i" -lt "$PASS_IDX_COUNT" ]; do
                    if sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
                        | perl "$HMAC_HELPER" --key-file "${KR_FILE[${PASS_IDX[$i]}]}" --key-mode passphrase \
                            --data "$path" --context-file - --check "$cmac" >/dev/null 2>&1; then
                        matches=$((matches + 1))
                        match_idx=${PASS_IDX[$i]}
                    fi
                    i=$((i + 1))
                done
                if [ "$matches" -eq 0 ]; then
                    ART_ERROR[$idx]="ciphertext MAC verification failed (no configured active/retiring passphrase key verifies; wrong/missing key or tampered artifact)"
                    return 1
                fi
                if [ "$matches" -gt 1 ]; then
                    ART_ERROR[$idx]="ambiguous: $matches active/retiring passphrase keys verify artifact (fail closed)"
                    return 1
                fi
                ART_USED_ENC[$idx]=${KR_ID[$match_idx]}
                ART_USED_MAC[$idx]="derived"
            else
                if ! verify_independent_mac_meta "$path" "$meta" "$id" "$cmac"; then
                    ART_ERROR[$idx]=$VER_ERR
                    return 1
                fi
                if ! identify_passphrase_by_decrypt "$path"; then
                    ART_ERROR[$idx]=$PASS_MATCH_ERR
                    return 1
                fi
                ART_USED_ENC[$idx]=${KR_ID[${PASS_MATCH_IDX}]}
                ART_USED_MAC[$idx]=$id
            fi
            ;;
        kms-envelope)
            kms_scheme=$(meta_field "$meta" kms_wrap_scheme)
            kms_key=$(meta_field "$meta" kms_key_id)
            wrapped=$(meta_field "$meta" wrapped_dek)
            if [ "$kms_scheme" != "$KMS_WRAP_SCHEME" ]; then
                ART_ERROR[$idx]="unsupported kms_wrap_scheme '$kms_scheme': $meta"
                return 1
            fi
            if ! is_valid_key_id "$kms_key" || [ -z "$wrapped" ]; then
                ART_ERROR[$idx]="missing/invalid kms_key_id or wrapped_dek: $meta"
                return 1
            fi
            case "$wrapped" in
                *[!A-Za-z0-9+/=]*) ART_ERROR[$idx]="invalid wrapped_dek encoding: $meta"; return 1 ;;
            esac
            if ! resolve_kms_entry "$kms_key"; then
                ART_ERROR[$idx]=$RES_ERROR
                return 1
            fi
            tmpdir=$(mktemp -d "$WORK_TMP/kms-verify.XXXXXX") || { ART_ERROR[$idx]="cannot create private KMS verify temp dir"; return 1; }
            chmod 700 "$tmpdir" || { rm -rf -- "$tmpdir"; ART_ERROR[$idx]="cannot secure KMS verify temp dir"; return 1; }
            dek_file="$tmpdir/dek.bin"
            if ! unwrap_kms_entry_to_file "$RES_INDEX" "$wrapped" "$dek_file"; then
                ART_ERROR[$idx]=$UNWRAP_ERR
                rm -rf -- "$tmpdir"
                return 1
            fi
            if [ "$src" = derived ]; then
                if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
                    | perl "$HMAC_HELPER" --key-file "$dek_file" --key-mode raw \
                        --data "$path" --context-file - --check "$cmac" >/dev/null 2>&1; then
                    ART_ERROR[$idx]="ciphertext MAC verification failed (wrong unwrapped DEK or tampered ciphertext/metadata)"
                    rm -rf -- "$tmpdir"
                    return 1
                fi
                ART_USED_MAC[$idx]="derived"
            else
                if ! verify_independent_mac_meta "$path" "$meta" "$id" "$cmac"; then
                    ART_ERROR[$idx]=$VER_ERR
                    rm -rf -- "$tmpdir"
                    return 1
                fi
                dek_hex=$(od -An -tx1 -v "$dek_file" | tr -d ' \n')
                if [ "${#dek_hex}" -ne 64 ] || ! decrypt_check_hex "$path" "$dek_hex"; then
                    unset dek_hex
                    ART_ERROR[$idx]="unwrapped KMS DEK did not decrypt ciphertext (wrong key or tampered artifact)"
                    rm -rf -- "$tmpdir"
                    return 1
                fi
                unset dek_hex
                ART_USED_MAC[$idx]=$id
            fi
            rm -rf -- "$tmpdir"
            ART_USED_ENC[$idx]=$kms_key
            ;;
        *)
            ART_ERROR[$idx]="unsupported encryption '$enc' in metadata: $meta"
            return 1
            ;;
    esac
    ART_VERIFIED[$idx]=1
    return 0
}

verify_basebackup_immutable_label() {
    local idx=$1 label_dir label
    label_dir=${ART_PATH[$idx]}
    label=${ART_NAME[$idx]}
    local main_manifest="$label_dir/basebackup-manifest.tsv"
    local imm="$label_dir/immutable-manifest.tsv"
    local first_line data_line fields l1 l2 l3 l4 l5 l6 l7 l8 l9 l10 l11 l12
    local m_line m1 m2 m3 m4 m5 m6 m7 m8 m9 m10 m11 m12 m13 m14 m15
    local obj mode sha bytes
    IMM_ERR=""
    if [ ! -e "$imm" ] && [ ! -L "$imm" ]; then
        IMM_ERR="basebackup immutable-manifest.tsv not found: $imm"
        return 1
    fi
    if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
        IMM_ERR="basebackup immutable-manifest.tsv is not regular/readable: $imm"
        return 1
    fi
    first_line=$(head -n 1 "$imm" | tr -d '\r')
    data_line=$(awk 'NF && $0 !~ /^#/ { print; exit }' "$imm")
    fields=0
    [ -n "$data_line" ] && fields=$(awk -F '\t' '{ print NF }' <<< "$data_line")
    if [ "$fields" -eq 0 ]; then
        IMM_ERR="basebackup immutable manifest has no records: $imm"
        return 1
    fi
    case "$first_line" in
        "# format=pgrust-basebackup-immutable-manifest-v2")
            [ "$fields" -eq 10 ] || { IMM_ERR="basebackup immutable v2 manifest must have 10 fields (got $fields): $imm"; return 1; }
            IFS=$'\t' read -r l1 l2 l3 l4 l5 l6 l7 l8 l9 l10 <<< "$data_line"
            l11=derived
            l12=none
            ;;
        "# format=pgrust-basebackup-immutable-manifest-v3")
            [ "$fields" -eq 12 ] || { IMM_ERR="basebackup immutable v3 manifest must have 12 fields (got $fields): $imm"; return 1; }
            IFS=$'\t' read -r l1 l2 l3 l4 l5 l6 l7 l8 l9 l10 l11 l12 <<< "$data_line"
            ;;
        *)
            IMM_ERR="invalid basebackup immutable manifest header: $imm"
            return 1
            ;;
    esac
    if [ "$l2" != "$label" ]; then
        IMM_ERR="basebackup immutable manifest label '$l2' does not match '$label': $imm"
        return 1
    fi
    if mode_has_write_bits "$l8"; then
        IMM_ERR="basebackup immutable manifest record has write bits for '$label': $imm"
        return 1
    fi
    m_line=$(awk 'NF && $0 !~ /^#/ { print; exit }' "$main_manifest")
    if [ -z "$m_line" ]; then
        IMM_ERR="basebackup manifest has no record: $main_manifest"
        return 1
    fi
    IFS=$'\t' read -r m1 m2 m3 m4 m5 m6 m7 m8 m9 m10 m11 m12 m13 m14 m15 <<< "$m_line"
    if [ "$l2" != "$m2" ] || [ "$l3" != "$m3" ] || [ "$(lower_hex "$l4")" != "$(lower_hex "$m7")" ] || [ "$l5" != "$m8" ] || [ "$l6" != "$m9" ] || [ "$l7" != "$m10" ] || [ "$l9" != "$m12" ] || [ "$(lower_hex "$l10")" != "$(lower_hex "$m13")" ] || [ "$l11" != "${m14:-derived}" ] || [ "$l12" != "${m15:-none}" ]; then
        IMM_ERR="basebackup immutable manifest record does not match manifest for '$label': $imm"
        return 1
    fi
    obj="$label_dir/$m3"
    if [ -L "$obj" ] || [ ! -f "$obj" ] || [ ! -r "$obj" ]; then
        IMM_ERR="basebackup immutable object is missing/unreadable/symlink: $obj"
        return 1
    fi
    mode=$(file_mode "$obj") || { IMM_ERR="cannot stat basebackup immutable object: $obj"; return 1; }
    if mode_has_write_bits "$mode"; then
        IMM_ERR="basebackup immutable object has write bits (mode $mode): $obj"
        return 1
    fi
    sha=$(lower_hex "$(sha256_file "$obj")")
    bytes=$(wc -c < "$obj" | tr -d ' ')
    if [ "$sha" != "$(lower_hex "$l4")" ] || [ "$bytes" != "$l5" ]; then
        IMM_ERR="basebackup immutable object hash/bytes mismatch: $obj"
        return 1
    fi
    local entry ent_base
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        ent_base=$(basename "$entry")
        if [ -L "$entry" ]; then
            IMM_ERR="unexpected symlink in basebackup immutable label directory: $entry"
            return 1
        fi
        case "$ent_base" in
            basebackup-manifest.tsv|immutable-manifest.tsv|"$m3") ;;
            *)
                IMM_ERR="unexpected file in basebackup immutable label directory: $entry"
                return 1
                ;;
        esac
    done <<EOF
$(find "$label_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | sort)
EOF
    return 0
}

link_or_copy() {
    local src=$1 dest=$2
    if ln "$src" "$dest" 2>/dev/null; then
        return 0
    fi
    cp -- "$src" "$dest"
}

verify_basebackup_artifact() {
    local idx=$1 dir label obj label_dir
    dir=${ART_STORE[$idx]}
    label=${ART_NAME[$idx]}
    obj=${ART_OBJECT[$idx]}
    label_dir=$dir/$label
    local out rc pass_idx pass_file keyfile mac_id shadow_root shadow_arg
    local args=()
    shadow_root=""
    shadow_arg=$dir
    VER_ERR=""
    ART_VERIFIED[$idx]=0
    ART_ERROR[$idx]=""
    if [ -n "${ART_DISC_ERR[$idx]}" ]; then
        ART_ERROR[$idx]=${ART_DISC_ERR[$idx]}
        return 1
    fi
    if [ -L "$obj" ] || [ ! -f "$obj" ] || [ ! -r "$obj" ]; then
        ART_ERROR[$idx]="basebackup object is missing/unreadable/symlink: $obj"
        return 1
    fi
    if ! identify_passphrase_by_decrypt "$obj"; then
        ART_ERROR[$idx]=$PASS_MATCH_ERR
        return 1
    fi
    pass_idx=$PASS_MATCH_IDX
    pass_file=$PASS_MATCH_FILE
    ART_USED_ENC[$idx]=${KR_ID[$pass_idx]}
    if [ "${ART_MAC_SOURCE[$idx]}" = "independent" ]; then
        mac_id=${ART_MAC_ID[$idx]}
        if ! resolve_mac_entry "$mac_id"; then
            ART_ERROR[$idx]=$RES_ERROR
            return 1
        fi
        if ! mac_flags_for_entry "$RES_INDEX"; then
            ART_ERROR[$idx]="cannot build MAC flags for key id '$mac_id'"
            return 1
        fi
        args=(verify --backup-dir "$dir" --label "$label" --passphrase-file "$pass_file")
        local fi=0
        while [ "$fi" -lt "$MAC_FLAG_COUNT" ]; do
            args[${#args[@]}]=${MAC_FLAGS[$fi]}
            fi=$((fi + 1))
        done
        ART_USED_MAC[$idx]=$mac_id
    else
        args=(verify --backup-dir "$dir" --label "$label" --passphrase-file "$pass_file")
        ART_USED_MAC[$idx]="derived"
    fi
    if [ -e "$label_dir/immutable-manifest.tsv" ] || [ -L "$label_dir/immutable-manifest.tsv" ]; then
        ensure_work_tmp
        shadow_root=$(mktemp -d "$WORK_TMP/base-shadow.XXXXXX") || { ART_ERROR[$idx]="cannot create private basebackup verify shadow dir"; return 1; }
        chmod 700 "$shadow_root" || { rm -rf -- "$shadow_root"; ART_ERROR[$idx]="cannot secure basebackup verify shadow dir"; return 1; }
        mkdir -p "$shadow_root/$label" || { rm -rf -- "$shadow_root"; ART_ERROR[$idx]="cannot create basebackup verify shadow label"; return 1; }
        for f in basebackup-manifest.tsv basebackup.tar.enc; do
            if [ -L "$label_dir/$f" ] || [ ! -f "$label_dir/$f" ]; then
                rm -rf -- "$shadow_root"
                ART_ERROR[$idx]="basebackup offsite file missing/unreadable/symlink: $label_dir/$f"
                return 1
            fi
            if ! link_or_copy "$label_dir/$f" "$shadow_root/$label/$f"; then
                rm -rf -- "$shadow_root"
                ART_ERROR[$idx]="cannot stage basebackup verify shadow file: $f"
                return 1
            fi
        done
        # Rebuild args with shadow backup dir.
        args=(verify --backup-dir "$shadow_root" --label "$label" --passphrase-file "$pass_file")
        if [ "${ART_MAC_SOURCE[$idx]}" = "independent" ]; then
            if ! resolve_mac_entry "${ART_MAC_ID[$idx]}"; then
                rm -rf -- "$shadow_root"
                ART_ERROR[$idx]=$RES_ERROR
                return 1
            fi
            if ! mac_flags_for_entry "$RES_INDEX"; then
                rm -rf -- "$shadow_root"
                ART_ERROR[$idx]="cannot build MAC flags"
                return 1
            fi
            local sfi=0
            while [ "$sfi" -lt "$MAC_FLAG_COUNT" ]; do
                args[${#args[@]}]=${MAC_FLAGS[$sfi]}
                sfi=$((sfi + 1))
            done
        fi
    fi
    out=$(work_path basebackup-verify-out)
    set +e
    bash "$BASEBACKUP_SCRIPT" "${args[@]}" > "$out" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        ART_ERROR[$idx]="basebackup_crypt.sh verify failed: $(tail -n 1 "$out" 2>/dev/null || true)"
        rm -f -- "$out"
        [ -n "$shadow_root" ] && rm -rf -- "$shadow_root"
        return 1
    fi
    rm -f -- "$out"
    [ -n "$shadow_root" ] && rm -rf -- "$shadow_root"
    if [ "${ART_IMMUTABLE[$idx]}" -eq 1 ] || { [ "${ART_OFFSITE[$idx]}" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 1 ]; }; then
        if ! verify_basebackup_immutable_label "$idx"; then
            ART_ERROR[$idx]=$IMM_ERR
            return 1
        fi
    fi
    ART_VERIFIED[$idx]=1
    return 0
}

verify_wal_immutable_dir() {
    local dir=$1 manifest="$1/wal-archive-manifest.tsv" imm="$1/immutable-manifest.tsv"
    local first_line line fields expected line_no=0 version
    local f_verified f_name f_stored f_csha f_cbytes f_enc f_key f_mode f_mac_alg f_cmac f_src f_id
    local path mode sha bytes seen_names=""
    IMM_ERR=""
    if [ -L "$imm" ] || [ ! -f "$imm" ] || [ ! -r "$imm" ]; then
        IMM_ERR="WAL immutable-manifest.tsv is missing/unreadable/symlink: $imm"
        return 1
    fi
    first_line=$(head -n 1 "$imm" | tr -d '\r')
    case "$first_line" in
        "# format=pgrust-wal-archive-immutable-manifest-v2")
            version=2
            expected=10
            ;;
        "# format=pgrust-wal-archive-immutable-manifest-v3")
            version=3
            expected=12
            ;;
        *)
            IMM_ERR="invalid WAL immutable manifest header: $imm"
            return 1
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in ''|'#'*) continue ;; esac
        fields=$(awk -F '\t' '{ print NF }' <<< "$line")
        if [ "$fields" -ne "$expected" ]; then
            IMM_ERR="WAL immutable manifest line $line_no has $fields fields (expected $expected): $imm"
            return 1
        fi
        if [ "$version" -eq 2 ]; then
            IFS=$'\t' read -r f_verified f_name f_stored f_csha f_cbytes f_enc f_key f_mode f_mac_alg f_cmac <<< "$line"
            f_src=derived
            f_id=none
        else
            IFS=$'\t' read -r f_verified f_name f_stored f_csha f_cbytes f_enc f_key f_mode f_mac_alg f_cmac f_src f_id <<< "$line"
            if ! mac_key_validate_meta "$f_src" "$f_id"; then
                IMM_ERR="invalid WAL immutable MAC key fields line $line_no: $MAC_KEY_ERROR"
                return 1
            fi
        fi
        if [ "$f_stored" != "${f_name}.enc" ] || [ "$f_enc" != "openssl-aes-256-cbc" ] || [ "$f_key" != "none" ] || [ "$f_mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$f_cmac"; then
            IMM_ERR="unsupported/invalid WAL immutable manifest record line $line_no"
            return 1
        fi
        if mode_has_write_bits "$f_mode"; then
            IMM_ERR="WAL immutable manifest record has write bits for '$f_name'"
            return 1
        fi
        if grep -Fqx -- "$f_name" <<< "$seen_names"; then
            IMM_ERR="duplicate WAL immutable manifest record for '$f_name'"
            return 1
        fi
        seen_names="${seen_names}${f_name}"$'\n'
        path="$dir/$f_stored"
        if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
            IMM_ERR="WAL immutable object missing/unreadable/symlink: $path"
            return 1
        fi
        mode=$(file_mode "$path") || { IMM_ERR="cannot stat WAL immutable object: $path"; return 1; }
        if mode_has_write_bits "$mode"; then
            IMM_ERR="WAL immutable object has write bits (mode $mode): $path"
            return 1
        fi
        sha=$(lower_hex "$(sha256_file "$path")")
        bytes=$(wc -c < "$path" | tr -d ' ')
        if [ "$sha" != "$(lower_hex "$f_csha")" ] || [ "$bytes" != "$f_cbytes" ]; then
            IMM_ERR="WAL immutable object hash/bytes mismatch: $path"
            return 1
        fi
        # Cross-check the regular WAL manifest record for this stored name.
        if ! awk -F '\t' -v s="$f_stored" -v csha="$(lower_hex "$f_csha")" -v cbytes="$f_cbytes" -v enc="$f_enc" -v key="$f_key" -v malg="$f_mac_alg" -v cmac="$(lower_hex "$f_cmac")" -v src="$f_src" -v id="$f_id" '
            !/^#/ && NF && $3 == s {
                msrc = (NF >= 14 ? $13 : "derived")
                mid = (NF >= 14 ? $14 : "none")
                if (tolower($6) != csha || $7 != cbytes || $8 != enc || $9 != key || $11 != malg || tolower($12) != cmac || msrc != src || mid != id) exit 1
                found = 1
                exit 0
            }
            END { if (found != 1) exit 1 }
        ' "$manifest"; then
            IMM_ERR="WAL immutable record '${f_name}' does not match WAL archive manifest: $manifest"
            return 1
        fi
    done < "$imm"
    if [ -z "$seen_names" ]; then
        IMM_ERR="WAL immutable manifest has no records: $imm"
        return 1
    fi
    local mname
    while IFS= read -r mname; do
        [ -n "$mname" ] || continue
        if ! grep -Fqx -- "$mname" <<< "$seen_names"; then
            IMM_ERR="WAL archive manifest record '$mname' missing from immutable-manifest.tsv: $dir"
            return 1
        fi
    done <<EOF
$(awk -F '\t' '!/^#/ && NF { print $2 }' "$manifest")
EOF
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        if [ -L "$path" ]; then
            IMM_ERR="unexpected symlink in WAL immutable directory: $path"
            return 1
        fi
        case "$base" in
            wal-archive-manifest.tsv|immutable-manifest.tsv) ;;
            *)
                if ! grep -Fqx -- "${base%.enc}" <<< "$seen_names"; then
                    IMM_ERR="unexpected file in WAL immutable directory: $path"
                    return 1
                fi
                ;;
        esac
    done <<EOF
$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | sort)
EOF
    return 0
}

WAL_IDX=()
WAL_IDX_COUNT=0
verify_wal_store_from_idx() {
    local first_idx=$1 dir
    dir=${ART_STORE[$1]}
    local i j fmt mac_source mac_id pass_idx pass_file mac_id_entry
    local args=() out rc candidate_ok matches match_idx
    local idx
    VER_ERR=""
    WAL_IDX=()
    WAL_IDX_COUNT=0
    fmt=${ART_FORMAT[$first_idx]}
    mac_source=${ART_MAC_SOURCE[$first_idx]}
    mac_id=${ART_MAC_ID[$first_idx]}
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_TYPE[$i]}" = "wal" ] && [ "${ART_STORE[$i]}" = "$dir" ]; then
            WAL_IDX[$WAL_IDX_COUNT]=$i
            WAL_IDX_COUNT=$((WAL_IDX_COUNT + 1))
            if [ "${ART_FORMAT[$i]}" != "$fmt" ] || [ "${ART_MAC_SOURCE[$i]}" != "$mac_source" ] || [ "${ART_MAC_ID[$i]}" != "$mac_id" ]; then
                VER_ERR="WAL archive store mixes manifest formats or MAC key configurations; use one epoch archive directory per MAC key: $dir"
                return 1
            fi
            if [ -n "${ART_DISC_ERR[$i]}" ]; then
                VER_ERR=${ART_DISC_ERR[$i]}
                return 1
            fi
        fi
        i=$((i + 1))
    done
    if [ "$WAL_IDX_COUNT" -eq 0 ]; then
        VER_ERR="internal error: no WAL artifacts for store $dir"
        return 1
    fi
    # Identify unique passphrase key that decrypts all archived objects.
    collect_usable_passphrase_entries
    if [ "$PASS_IDX_COUNT" -eq 0 ]; then
        VER_ERR="no active/retiring encryption-passphrase key is configured in keyring"
        return 1
    fi
    matches=0
    match_idx=-1
    i=0
    while [ "$i" -lt "$PASS_IDX_COUNT" ]; do
        candidate_ok=1
        j=0
        while [ "$j" -lt "$WAL_IDX_COUNT" ]; do
            idx=${WAL_IDX[$j]}
            if ! decrypt_check_passfile "${ART_OBJECT[$idx]}" "${KR_FILE[${PASS_IDX[$i]}]}"; then
                candidate_ok=0
                break
            fi
            j=$((j + 1))
        done
        if [ "$candidate_ok" -eq 1 ]; then
            matches=$((matches + 1))
            match_idx=${PASS_IDX[$i]}
        fi
        i=$((i + 1))
    done
    if [ "$matches" -eq 0 ]; then
        VER_ERR="no configured active/retiring encryption-passphrase key decrypts WAL archive (wrong/missing key or tampered object): $dir"
        return 1
    fi
    if [ "$matches" -gt 1 ]; then
        VER_ERR="ambiguous: $matches active/retiring encryption-passphrase keys decrypt WAL archive (fail closed): $dir"
        return 1
    fi
    pass_idx=$match_idx
    pass_file=${KR_FILE[$pass_idx]}
    args=(verify --archive-dir "$dir" --passphrase-file "$pass_file")
    if [ "$mac_source" = "independent" ]; then
        if ! resolve_mac_entry "$mac_id"; then
            VER_ERR=$RES_ERROR
            return 1
        fi
        mac_id_entry=$mac_id
        if ! mac_flags_for_entry "$RES_INDEX"; then
            VER_ERR="cannot build MAC flags for key id '$mac_id_entry'"
            return 1
        fi
        j=0
        while [ "$j" -lt "$MAC_FLAG_COUNT" ]; do
            args[${#args[@]}]=${MAC_FLAGS[$j]}
            j=$((j + 1))
        done
        ART_USED_MAC[$first_idx]=$mac_id
    else
        ART_USED_MAC[$first_idx]="derived"
    fi
    local wal_shadow=""
    if [ -e "$dir/immutable-manifest.tsv" ] || [ -L "$dir/immutable-manifest.tsv" ]; then
        ensure_work_tmp
        wal_shadow=$(mktemp -d "$WORK_TMP/wal-shadow.XXXXXX") || { VER_ERR="cannot create private WAL verify shadow dir"; return 1; }
        chmod 700 "$wal_shadow" || { rm -rf -- "$wal_shadow"; VER_ERR="cannot secure WAL verify shadow dir"; return 1; }
        if ! link_or_copy "$dir/wal-archive-manifest.tsv" "$wal_shadow/wal-archive-manifest.tsv"; then
            rm -rf -- "$wal_shadow"
            VER_ERR="cannot stage WAL manifest for offsite verify"
            return 1
        fi
        j=0
        while [ "$j" -lt "$WAL_IDX_COUNT" ]; do
            idx=${WAL_IDX[$j]}
            if [ -L "${ART_OBJECT[$idx]}" ] || [ ! -f "${ART_OBJECT[$idx]}" ]; then
                rm -rf -- "$wal_shadow"
                VER_ERR="WAL offsite object missing/unreadable/symlink: ${ART_OBJECT[$idx]}"
                return 1
            fi
            if ! link_or_copy "${ART_OBJECT[$idx]}" "$wal_shadow/$(basename -- "${ART_OBJECT[$idx]}")"; then
                rm -rf -- "$wal_shadow"
                VER_ERR="cannot stage WAL object for offsite verify"
                return 1
            fi
            j=$((j + 1))
        done
        args=(verify --archive-dir "$wal_shadow" --passphrase-file "$pass_file")
        if [ "$mac_source" = "independent" ]; then
            if ! resolve_mac_entry "$mac_id"; then
                rm -rf -- "$wal_shadow"
                VER_ERR=$RES_ERROR
                return 1
            fi
            if ! mac_flags_for_entry "$RES_INDEX"; then
                rm -rf -- "$wal_shadow"
                VER_ERR="cannot build MAC flags"
                return 1
            fi
            j=0
            while [ "$j" -lt "$MAC_FLAG_COUNT" ]; do
                args[${#args[@]}]=${MAC_FLAGS[$j]}
                j=$((j + 1))
            done
        fi
    fi
    out=$(work_path wal-verify-out)
    set +e
    bash "$WAL_SCRIPT" "${args[@]}" > "$out" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        VER_ERR="wal_archive_crypt.sh verify failed: $(tail -n 1 "$out" 2>/dev/null || true)"
        rm -f -- "$out"
        [ -n "$wal_shadow" ] && rm -rf -- "$wal_shadow"
        return 1
    fi
    rm -f -- "$out"
    [ -n "$wal_shadow" ] && rm -rf -- "$wal_shadow"
    if [ "${ART_IMMUTABLE[$first_idx]}" -eq 1 ] || { [ "${ART_OFFSITE[$first_idx]}" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 1 ]; }; then
        if ! verify_wal_immutable_dir "$dir"; then
            VER_ERR=$IMM_ERR
            return 1
        fi
    fi
    j=0
    while [ "$j" -lt "$WAL_IDX_COUNT" ]; do
        idx=${WAL_IDX[$j]}
        ART_USED_ENC[$idx]=${KR_ID[$pass_idx]}
        if [ "$mac_source" = "independent" ]; then
            ART_USED_MAC[$idx]=$mac_id
        else
            ART_USED_MAC[$idx]="derived"
        fi
        ART_VERIFIED[$idx]=1
        j=$((j + 1))
    done
    return 0
}

verify_logical_immutable_structure() {
    local dir=$1 manifest="$1/immutable-manifest.tsv"
    local first_line line line_no=0 version expected fields
    local f_base f_sha f_bytes f_enc f_key f_mode f_mac_alg f_cmac f_src f_id
    local path sha_side meta_side sf sf_mode side_line m_sha
    local m_fmt m_file m_sha_v m_bytes m_enc m_cipher m_kdf m_iter m_digest m_key m_scheme m_wrapped m_mac_alg m_cmac
    local m_src_count m_id_count m_src m_id m_cmac_lc actual_sha actual_bytes seen=""
    IMM_ERR=""
    if [ -L "$manifest" ] || [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        IMM_ERR="logical immutable-manifest.tsv is missing/unreadable/symlink: $manifest"
        return 1
    fi
    first_line=$(head -n 1 "$manifest" | tr -d '\r')
    case "$first_line" in
        "# format=pgrust-immutable-offsite-manifest-v2")
            version=2
            expected=9
            ;;
        "# format=pgrust-immutable-offsite-manifest-v3")
            version=3
            expected=11
            ;;
        *)
            IMM_ERR="invalid logical immutable manifest header: $manifest"
            return 1
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in ''|'#'*) continue ;; esac
        fields=$(awk -F '\t' '{ print NF }' <<< "$line")
        if [ "$fields" -ne "$expected" ]; then
            IMM_ERR="logical immutable manifest line $line_no has $fields fields (expected $expected): $manifest"
            return 1
        fi
        if [ "$version" -eq 2 ]; then
            # v2 has 9 fields: verified_at, base, sha, bytes, enc, key, mode, mac_alg, cmac
            IFS=$'\t' read -r _ f_base f_sha f_bytes f_enc f_key f_mode f_mac_alg f_cmac <<< "$line"
            f_src=derived
            f_id=none
        else
            IFS=$'\t' read -r _ f_base f_sha f_bytes f_enc f_key f_mode f_mac_alg f_cmac f_src f_id <<< "$line"
        fi
        case "$f_base" in ''|/*|*/*|.|..|.*)
            IMM_ERR="invalid backup_file '$f_base' in logical immutable manifest line $line_no"
            return 1
            ;;
        esac
        if [ "$f_enc" = "kms-envelope" ]; then
            [ "$f_key" != none ] || { IMM_ERR="kms-envelope immutable record has key_id=none: $f_base"; return 1; }
            is_valid_key_id "$f_key" || { IMM_ERR="invalid key_id in logical immutable manifest: $f_base"; return 1; }
        elif [ "$f_enc" = "openssl-aes-256-cbc" ] || [ "$f_enc" = "none" ]; then
            [ "$f_key" = none ] || { IMM_ERR="non-KMS immutable record must use key_id=none: $f_base"; return 1; }
        else
            IMM_ERR="unsupported encryption '$f_enc' in logical immutable manifest: $f_base"
            return 1
        fi
        case "$f_enc" in
            none)
                [ "$f_mac_alg" = none ] && [ "$f_cmac" = none ] || { IMM_ERR="unencrypted immutable record has MAC fields: $f_base"; return 1; }
                if [ "$version" -eq 3 ] && { [ "$f_src" != none ] || [ "$f_id" != none ]; }; then
                    IMM_ERR="unencrypted immutable v3 record has MAC key fields: $f_base"
                    return 1
                fi
                ;;
            openssl-aes-256-cbc|kms-envelope)
                if [ "$f_mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$f_cmac"; then
                    IMM_ERR="invalid immutable mac_alg/ciphertext_mac: $f_base"
                    return 1
                fi
                f_cmac=$(lower_hex "$f_cmac")
                if ! mac_key_validate_meta "$f_src" "$f_id"; then
                    IMM_ERR="invalid immutable MAC key fields for '$f_base': $MAC_KEY_ERROR"
                    return 1
                fi
                f_src=$MAC_KEY_META_SOURCE
                f_id=$MAC_KEY_META_ID
                ;;
        esac
        if grep -Fqx -- "$f_base" <<< "$seen"; then
            IMM_ERR="duplicate logical immutable manifest record for '$f_base'"
            return 1
        fi
        seen="${seen}${f_base}"$'\n'
        if mode_has_write_bits "$f_mode"; then
            IMM_ERR="logical immutable manifest record has write bits (mode $f_mode): $f_base"
            return 1
        fi
        path="$dir/$f_base"
        if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
            IMM_ERR="logical immutable backup missing/unreadable/symlink: $path"
            return 1
        fi
        sf_mode=$(file_mode "$path") || { IMM_ERR="cannot stat immutable backup: $path"; return 1; }
        if mode_has_write_bits "$sf_mode"; then
            IMM_ERR="logical immutable file has write bits (mode $sf_mode): $path"
            return 1
        fi
        actual_sha=$(lower_hex "$(sha256_file "$path")")
        actual_bytes=$(wc -c < "$path" | tr -d ' ')
        if [ "$actual_sha" != "$(lower_hex "$f_sha")" ] || [ "$actual_bytes" != "$f_bytes" ]; then
            IMM_ERR="logical immutable manifest sha256/bytes mismatch for '$f_base'"
            return 1
        fi
        sha_side="$path.sha256"
        meta_side="$path.meta"
        for sf in "$sha_side" "$meta_side"; do
            if [ -L "$sf" ] || [ ! -f "$sf" ] || [ ! -r "$sf" ]; then
                IMM_ERR="logical immutable sidecar missing/unreadable/symlink: $sf"
                return 1
            fi
            sf_mode=$(file_mode "$sf") || { IMM_ERR="cannot stat logical immutable sidecar: $sf"; return 1; }
            if mode_has_write_bits "$sf_mode"; then
                IMM_ERR="logical immutable sidecar has write bits (mode $sf_mode): $sf"
                return 1
            fi
        done
        side_line=$(awk 'NR == 1 { print; exit }' "$sha_side")
        if [[ ! "$side_line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
            IMM_ERR="invalid logical immutable checksum sidecar format: $sha_side"
            return 1
        fi
        if [ "${BASH_REMATCH[2]}" != "$f_base" ] || [ "$(lower_hex "${BASH_REMATCH[1]}")" != "$(lower_hex "$f_sha")" ]; then
            IMM_ERR="logical immutable checksum sidecar mismatch: $sha_side"
            return 1
        fi
        m_fmt=$(meta_field "$meta_side" format)
        m_file=$(meta_field "$meta_side" backup_file)
        m_sha_v=$(meta_field "$meta_side" sha256)
        m_bytes=$(meta_field "$meta_side" dump_bytes)
        m_enc=$(meta_field "$meta_side" encryption)
        [ -n "$m_enc" ] || m_enc="none"
        m_cipher=$(meta_field "$meta_side" cipher)
        m_kdf=$(meta_field "$meta_side" kdf)
        m_iter=$(meta_field "$meta_side" kdf_iter)
        m_digest=$(meta_field "$meta_side" kdf_digest)
        m_key=$(meta_field "$meta_side" kms_key_id)
        m_scheme=$(meta_field "$meta_side" kms_wrap_scheme)
        m_wrapped=$(meta_field "$meta_side" wrapped_dek)
        m_mac_alg=$(meta_field "$meta_side" mac_alg)
        m_cmac=$(meta_field "$meta_side" ciphertext_mac)
        if [ "$m_fmt" != "pgrust-backup-metadata-v1" ] || [ "$m_file" != "$f_base" ]; then
            IMM_ERR="logical immutable metadata format/backup_file mismatch: $meta_side"
            return 1
        fi
        if [ "$(lower_hex "$m_sha_v")" != "$(lower_hex "$f_sha")" ] || [ "$m_bytes" != "$f_bytes" ]; then
            IMM_ERR="logical immutable metadata sha256/dump_bytes mismatch: $meta_side"
            return 1
        fi
        case "$f_enc" in
            none)
                if [ -n "$m_enc" ] && [ "$m_enc" != none ]; then
                    IMM_ERR="logical immutable metadata says encrypted but manifest says none: $meta_side"
                    return 1
                fi
                ;;
            openssl-aes-256-cbc|kms-envelope)
                if [ "$m_enc" != "$f_enc" ] || [ "$m_cipher" != "aes-256-cbc" ] || [ "$m_kdf" != "pbkdf2" ] || [ "$m_iter" != "$ENC_KDF_ITER" ] || [ "$m_digest" != "$ENC_KDF_DIGEST" ]; then
                    IMM_ERR="logical immutable metadata encryption fields mismatch: $meta_side"
                    return 1
                fi
                m_src_count=$(meta_count "$meta_side" mac_key_source)
                m_id_count=$(meta_count "$meta_side" mac_key_id)
                if [ "$m_src_count" -eq 0 ] && [ "$m_id_count" -eq 0 ]; then
                    m_src=derived
                    m_id=none
                else
                    m_src=$(meta_field "$meta_side" mac_key_source)
                    m_id=$(meta_field "$meta_side" mac_key_id)
                fi
                if [ "$m_src" != "$f_src" ] || [ "$m_id" != "$f_id" ]; then
                    IMM_ERR="logical immutable metadata MAC key source/id mismatch: $meta_side"
                    return 1
                fi
                m_cmac_lc=$(lower_hex "$m_cmac")
                if [ "$m_mac_alg" != "$MAC_ALG" ] || [ "$m_cmac_lc" != "$f_cmac" ]; then
                    IMM_ERR="logical immutable metadata MAC fields mismatch: $meta_side"
                    return 1
                fi
                if [ "$f_enc" = "kms-envelope" ]; then
                    if [ "$m_key" != "$f_key" ] || [ "$m_scheme" != "$KMS_WRAP_SCHEME" ] || [ -z "$m_wrapped" ]; then
                        IMM_ERR="logical immutable metadata kms fields mismatch: $meta_side"
                        return 1
                    fi
                fi
                ;;
        esac
    done < "$manifest"
    if [ -z "$seen" ]; then
        IMM_ERR="logical immutable manifest has no records: $manifest"
        return 1
    fi
    for path in "$dir"/*.dump "$dir"/*.dump.enc; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        base=$(basename "$path")
        case "$base" in .*) continue ;; esac
        if ! grep -Fqx -- "$base" <<< "$seen"; then
            IMM_ERR="unaccounted backup file in logical immutable directory: $path"
            return 1
        fi
    done
    for path in "$dir"/*.dump.sha256 "$dir"/*.dump.meta "$dir"/*.dump.enc.sha256 "$dir"/*.dump.enc.meta; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            *.sha256) base=${base%.sha256} ;;
            *.meta) base=${base%.meta} ;;
        esac
        if ! grep -Fqx -- "$base" <<< "$seen"; then
            IMM_ERR="unaccounted sidecar in logical immutable directory: $path"
            return 1
        fi
    done
    return 0
}

maybe_run_logical_existing_verifier() {
    local dir=$1 i idx artifact pass_count=0 mac_count=0 kms_count=0
    local single_pass_idx=-1 single_mac_idx=-1 single_mac_id=""
    local kms_ids="" kms_cmds="" args=() out rc dispatch tmpdir
    # Returns 0 when it ran and passed, 1 when it ran and failed, 2 when key
    # configuration is mixed and internal per-artifact verification is used.
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_TYPE[$i]}" = "logical" ] && [ "${ART_STORE[$i]}" = "$dir" ]; then
            if [ "${ART_VERIFIED[$i]}" -ne 1 ]; then
                return 2
            fi
            if [ "${ART_MAC_SOURCE[$i]}" = "independent" ]; then
                mac_count=$((mac_count + 1))
                if [ -z "$single_mac_id" ]; then
                    single_mac_id=${ART_MAC_ID[$i]}
                elif [ "$single_mac_id" != "${ART_MAC_ID[$i]}" ]; then
                    return 2
                fi
            elif [ "${ART_MAC_SOURCE[$i]}" = "derived" ]; then
                if [ "$mac_count" -gt 0 ] || [ -n "$single_mac_id" ]; then
                    return 2
                fi
            fi
            if [ "${ART_ENC[$i]}" = "openssl-aes-256-cbc" ]; then
                pass_count=$((pass_count + 1))
            elif [ "${ART_ENC[$i]}" = "kms-envelope" ]; then
                kms_count=$((kms_count + 1))
            fi
            if [ "${ART_ENC[$i]}" = "openssl-aes-256-cbc" ]; then
                if [ "$single_pass_idx" -eq -1 ]; then
                    if ! kr_find_by_id "${ART_USED_ENC[$i]}"; then
                        return 2
                    fi
                    if [ "${KR_ROLE[$KR_FIND_INDEX]}" != "encryption-passphrase" ]; then
                        return 2
                    fi
                    single_pass_idx=$KR_FIND_INDEX
                elif [ "${KR_ID[$single_pass_idx]}" != "${ART_USED_ENC[$i]}" ]; then
                    return 2
                fi
            fi
        fi
        i=$((i + 1))
    done
    # Mixed derived + independent MAC key cannot be represented by the single
    # key configuration of backup_logical.sh --offsite-verify-immutable.
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_TYPE[$i]}" = "logical" ] && [ "${ART_STORE[$i]}" = "$dir" ] && [ "${ART_MAC_SOURCE[$i]}" = "derived" ] && [ "$mac_count" -gt 0 ]; then
            return 2
        fi
        i=$((i + 1))
    done
    args=(--offsite-verify-immutable --offsite-dir "$dir")
    if [ "$pass_count" -gt 0 ]; then
        args[${#args[@]}]=--passphrase-file
        args[${#args[@]}]=${KR_FILE[$single_pass_idx]}
    fi
    if [ "$mac_count" -gt 0 ]; then
        if ! resolve_mac_entry "$single_mac_id"; then
            return 1
        fi
        if ! mac_flags_for_entry "$RES_INDEX"; then
            return 1
        fi
        local mf=0
        while [ "$mf" -lt "$MAC_FLAG_COUNT" ]; do
            args[${#args[@]}]=${MAC_FLAGS[$mf]}
            mf=$((mf + 1))
        done
    fi
    if [ "$kms_count" -gt 0 ]; then
        tmpdir=$(mktemp -d "$WORK_TMP/logical-kms-dispatch.XXXXXX") || return 1
        chmod 700 "$tmpdir" || { rm -rf -- "$tmpdir"; return 1; }
        local map="$tmpdir/map.tsv"
        : > "$map"
        i=0
        while [ "$i" -lt "$ART_COUNT" ]; do
            if [ "${ART_TYPE[$i]}" = "logical" ] && [ "${ART_STORE[$i]}" = "$dir" ] && [ "${ART_ENC[$i]}" = "kms-envelope" ]; then
                if resolve_kms_entry "${ART_KEY_ID[$i]}"; then
                    printf '%s\t%s\n' "${KR_ID[$RES_INDEX]}" "${KR_UNWRAP[$RES_INDEX]}" >> "$map"
                fi
            fi
            i=$((i + 1))
        done
        # Deduplicate map rows by key id.
        awk -F '\t' '!seen[$1]++' "$map" > "$map.dedup"
        mv -f -- "$map.dedup" "$map"
        cat > "$tmpdir/dispatch.sh" <<'DISPATCH'
#!/bin/sh
set -eu
cmd=$(awk -F '\t' -v k="${KMS_KEY_ID:-}" '$1 == k { print $2; exit }' "$1")
[ -n "$cmd" ] || exit 9
exec /bin/sh -c "$cmd"
DISPATCH
        chmod 700 "$tmpdir/dispatch.sh"
        args[${#args[@]}]=--kms-unwrap-command
        args[${#args[@]}]=$(printf '/bin/sh %s/dispatch.sh %s' "$tmpdir" "$map")
    fi
    out=$(work_path logical-immutable-verify-out)
    set +e
    bash "$LOGICAL_SCRIPT" "${args[@]}" > "$out" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        IMM_ERR="backup_logical.sh --offsite-verify-immutable failed: $(tail -n 1 "$out" 2>/dev/null || true)"
        rm -f -- "$out"
        [ -n "${tmpdir:-}" ] && rm -rf -- "$tmpdir"
        return 1
    fi
    rm -f -- "$out"
    [ -n "${tmpdir:-}" ] && rm -rf -- "$tmpdir"
    return 0
}

verify_all_artifacts() {
    local i j dir key done_wal_dir wal_done=0
    local imm_ok imm_err imm_dirs=() imm_dir_done=() imm_dir_err=()
    local imm_dir_count=0 found_dir found_idx
    VER_FAIL_COUNT=0
    WAL_DONE_STORES=()
    WAL_DONE_OK=()
    WAL_DONE_ERR=()
    WAL_DONE_COUNT=0
    # Per-artifact verification (WAL stores handled once at first entry).
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        case "${ART_TYPE[$i]}" in
            logical)
                if verify_logical_artifact "$i"; then
                    :
                else
                    ART_VERIFIED[$i]=0
                fi
                ;;
            basebackup)
                if verify_basebackup_artifact "$i"; then
                    :
                else
                    ART_VERIFIED[$i]=0
                fi
                ;;
            wal)
                dir=${ART_STORE[$i]}
                wal_done=0
                j=0
                while [ "$j" -lt "$WAL_DONE_COUNT" ]; do
                    if [ "${WAL_DONE_STORES[$j]}" = "$dir" ]; then
                        wal_done=1
                        if [ "${WAL_DONE_OK[$j]}" -eq 0 ]; then
                            ART_VERIFIED[$i]=0
                            ART_ERROR[$i]=${WAL_DONE_ERR[$j]}
                        fi
                        break
                    fi
                    j=$((j + 1))
                done
                if [ "$wal_done" -eq 0 ]; then
                    if verify_wal_store_from_idx "$i"; then
                        WAL_DONE_STORES[$WAL_DONE_COUNT]=$dir
                        WAL_DONE_OK[$WAL_DONE_COUNT]=1
                        WAL_DONE_ERR[$WAL_DONE_COUNT]=""
                    else
                        WAL_DONE_STORES[$WAL_DONE_COUNT]=$dir
                        WAL_DONE_OK[$WAL_DONE_COUNT]=0
                        WAL_DONE_ERR[$WAL_DONE_COUNT]=$VER_ERR
                        ART_VERIFIED[$i]=0
                        ART_ERROR[$i]=$VER_ERR
                    fi
                    WAL_DONE_COUNT=$((WAL_DONE_COUNT + 1))
                fi
                ;;
        esac
        i=$((i + 1))
    done
    # Per-directory immutable logical manifest checks + optional existing
    # backup_logical.sh --offsite-verify-immutable invocation.
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_TYPE[$i]}" = "logical" ]; then
            dir=${ART_STORE[$i]}
            imm_ok=0
            imm_err=""
            found_dir=0
            j=0
            while [ "$j" -lt "$imm_dir_count" ]; do
                if [ "${imm_dirs[$j]}" = "$dir" ]; then
                    found_dir=1
                    imm_ok=${imm_dir_done[$j]}
                    imm_err=${imm_dir_err[$j]}
                    break
                fi
                j=$((j + 1))
            done
            if [ "$found_dir" -eq 0 ]; then
                imm_ok=1
                if [ -e "$dir/immutable-manifest.tsv" ] || [ -L "$dir/immutable-manifest.tsv" ] || { [ "${ART_OFFSITE[$i]}" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 1 ]; }; then
                    if verify_logical_immutable_structure "$dir"; then
                        if maybe_run_logical_existing_verifier "$dir"; then
                            :
                        else
                            maybe_rc=$?
                            if [ "$maybe_rc" -eq 1 ]; then
                                imm_ok=0
                                imm_err=$IMM_ERR
                            fi
                        fi
                    else
                        imm_ok=0
                        imm_err=$IMM_ERR
                    fi
                fi
                imm_dirs[$imm_dir_count]=$dir
                imm_dir_done[$imm_dir_count]=$imm_ok
                imm_dir_err[$imm_dir_count]=$imm_err
                imm_dir_count=$((imm_dir_count + 1))
            fi
            if [ "$imm_ok" -ne 1 ]; then
                ART_VERIFIED[$i]=0
                if [ -z "${ART_ERROR[$i]}" ]; then
                    ART_ERROR[$i]=$imm_err
                else
                    ART_ERROR[$i]="${ART_ERROR[$i]}; $imm_err"
                fi
            fi
        fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_VERIFIED[$i]}" -ne 1 ]; then
            VER_FAIL_COUNT=$((VER_FAIL_COUNT + 1))
        fi
        i=$((i + 1))
    done
    return 0
}

# --- JSON array print helper -----------------------------------------------

print_string_array() {
    local count=$1 arr_name=$2 i=0 first=1 item
    if [ "$count" -eq 0 ]; then
        printf '[]'
        return 0
    fi
    printf '['
    while [ "$i" -lt "$count" ]; do
        eval "item=\${${arr_name}[$i]:-}"
        if [ "$first" -eq 1 ]; then
            printf '"%s"' "$(json_escape "$item")"
            first=0
        else
            printf ', "%s"' "$(json_escape "$item")"
        fi
        i=$((i + 1))
    done
    printf ']'
}

REF_UNKNOWN=()
REF_UNKNOWN_COUNT=0
REF_RETIRED=()
REF_RETIRED_COUNT=0
ART_REF_CLASS=()
classify_artifact_refs() {
    local idx=$1 enc keyid src mid path role status class="ok"
    enc=${ART_ENC[$1]}
    keyid=${ART_KEY_ID[$1]}
    src=${ART_MAC_SOURCE[$1]}
    mid=${ART_MAC_ID[$1]}
    path=${ART_PATH[$1]}
    ART_REF_CLASS[$idx]="ok"
    REF_ROLE_NOTE=""
    if [ "$enc" = "kms-envelope" ]; then
        if ! kr_find_by_id "$keyid"; then
            ART_REF_CLASS[$idx]="unknown"
            REF_UNKNOWN[$REF_UNKNOWN_COUNT]="artifact=$path role=kms-envelope key_id=$keyid reason=unknown-key"
            REF_UNKNOWN_COUNT=$((REF_UNKNOWN_COUNT + 1))
        else
            role=${KR_ROLE[$KR_FIND_INDEX]}
            status=${KR_STATUS[$KR_FIND_INDEX]}
            if [ "$role" != "kms-envelope" ]; then
                ART_REF_CLASS[$idx]="unknown"
                REF_UNKNOWN[$REF_UNKNOWN_COUNT]="artifact=$path role=kms-envelope key_id=$keyid reason=role-mismatch($role)"
                REF_UNKNOWN_COUNT=$((REF_UNKNOWN_COUNT + 1))
            elif [ "$status" = "retired" ]; then
                ART_REF_CLASS[$idx]="retired"
                REF_RETIRED[$REF_RETIRED_COUNT]="artifact=$path role=kms-envelope key_id=$keyid"
                REF_RETIRED_COUNT=$((REF_RETIRED_COUNT + 1))
            fi
        fi
    elif [ "$enc" = "openssl-aes-256-cbc" ]; then
        collect_usable_passphrase_entries
        if [ "$PASS_IDX_COUNT" -eq 0 ]; then
            ART_REF_CLASS[$idx]="unknown"
            REF_UNKNOWN[$REF_UNKNOWN_COUNT]="artifact=$path role=encryption-passphrase key_id=unrecorded reason=no-usable-passphrase-entry"
            REF_UNKNOWN_COUNT=$((REF_UNKNOWN_COUNT + 1))
        fi
    fi
    if [ "$src" = "independent" ]; then
        if ! kr_find_by_id "$mid"; then
            if [ "${ART_REF_CLASS[$idx]}" = "ok" ]; then
                ART_REF_CLASS[$idx]="unknown"
            fi
            REF_UNKNOWN[$REF_UNKNOWN_COUNT]="artifact=$path role=mac-key key_id=$mid reason=unknown-key"
            REF_UNKNOWN_COUNT=$((REF_UNKNOWN_COUNT + 1))
        else
            role=${KR_ROLE[$KR_FIND_INDEX]}
            status=${KR_STATUS[$KR_FIND_INDEX]}
            if [ "$role" != "mac-key" ] && [ "$role" != "mac-kms" ]; then
                if [ "${ART_REF_CLASS[$idx]}" = "ok" ]; then
                    ART_REF_CLASS[$idx]="unknown"
                fi
                REF_UNKNOWN[$REF_UNKNOWN_COUNT]="artifact=$path role=mac-key key_id=$mid reason=role-mismatch($role)"
                REF_UNKNOWN_COUNT=$((REF_UNKNOWN_COUNT + 1))
            elif [ "$status" = "retired" ]; then
                if [ "${ART_REF_CLASS[$idx]}" != "unknown" ]; then
                    ART_REF_CLASS[$idx]="retired"
                fi
                REF_RETIRED[$REF_RETIRED_COUNT]="artifact=$path role=mac-key key_id=$mid"
                REF_RETIRED_COUNT=$((REF_RETIRED_COUNT + 1))
            fi
        fi
    fi
}

# --- status ----------------------------------------------------------------

write_status_report() {
    local target=$1 tmp=$REPORT_TMP
    local i total_by_type_logical=0 total_by_type_base=0 total_by_type_wal=0
    local enc_none=0 enc_openssl=0 enc_kms=0 imm_count=0 off_count=0
    local active_keys=0 retiring_keys=0 retired_keys=0
    local active_unrecorded=0 status="ok" total=$ART_COUNT
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        case "${KR_STATUS[$i]}" in
            active) active_keys=$((active_keys + 1)) ;;
            retiring) retiring_keys=$((retiring_keys + 1)) ;;
            retired) retired_keys=$((retired_keys + 1)) ;;
        esac
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        case "${ART_TYPE[$i]}" in
            logical) total_by_type_logical=$((total_by_type_logical + 1)) ;;
            basebackup) total_by_type_base=$((total_by_type_base + 1)) ;;
            wal) total_by_type_wal=$((total_by_type_wal + 1)) ;;
        esac
        case "${ART_ENC[$i]}" in
            none) enc_none=$((enc_none + 1)) ;;
            openssl-aes-256-cbc) enc_openssl=$((enc_openssl + 1)) ;;
            kms-envelope) enc_kms=$((enc_kms + 1)) ;;
        esac
        [ "${ART_IMMUTABLE[$i]}" -eq 1 ] && imm_count=$((imm_count + 1))
        [ "${ART_OFFSITE[$i]}" -eq 1 ] && off_count=$((off_count + 1))
        i=$((i + 1))
    done
    if [ "$REF_UNKNOWN_COUNT" -gt 0 ] || [ "$REF_RETIRED_COUNT" -gt 0 ] || [ "$ERR_COUNT" -gt 0 ]; then
        status="attention"
    fi
    {
        printf '{\n'
        printf '  "schema": "%s",\n' "$STATUS_SCHEMA"
        printf '  "generated_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "status": "%s",\n' "$status"
        printf '  "keyring": {\n'
        printf '    "path": "%s",\n' "$(json_escape "$KEYRING_FILE")"
        printf '    "schema": "%s",\n' "$KEYRING_SCHEMA"
        printf '    "total": %s,\n' "$KR_COUNT"
        printf '    "active": %s,\n' "$active_keys"
        printf '    "retiring": %s,\n' "$retiring_keys"
        printf '    "retired": %s,\n' "$retired_keys"
        printf '    "active_encryption_passphrase": %s,\n' "$(kr_count_status_role active encryption-passphrase)"
        printf '    "retiring_encryption_passphrase": %s,\n' "$(kr_count_status_role retiring encryption-passphrase)"
        printf '    "active_kms_envelope": %s,\n' "$(kr_count_status_role active kms-envelope)"
        printf '    "retiring_kms_envelope": %s,\n' "$(kr_count_status_role retiring kms-envelope)"
        printf '    "active_mac_key": %s,\n' "$(kr_count_status_role active mac-key)"
        printf '    "active_mac_kms": %s,\n' "$(kr_count_status_role active mac-kms)"
        printf '    "retiring_mac_key": %s,\n' "$(kr_count_status_role retiring mac-key)"
        printf '    "retiring_mac_kms": %s,\n' "$(kr_count_status_role retiring mac-kms)"
        printf '    "entries": [\n'
        i=0
        while [ "$i" -lt "$KR_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ',\n'; fi
            printf '      {"key_id": "%s", "role": "%s", "provider_type": "%s", "status": "%s", "created_at_utc": "%s", "retire_after_utc": %s, "retirement_due": %s}' \
                "$(json_escape "${KR_ID[$i]}")" \
                "$(json_escape "${KR_ROLE[$i]}")" \
                "$(json_escape "${KR_PTYPE[$i]}")" \
                "$(json_escape "${KR_STATUS[$i]}")" \
                "$(json_escape "${KR_CREATED[$i]}")" \
                "$([ "${KR_RETIRE[$i]}" = "-" ] && printf null || printf '"%s"' "$(json_escape "${KR_RETIRE[$i]}")")" \
                "$([ "${KR_RETIRE[$i]}" != "-" ] && [ "${KR_STATUS[$i]}" != "retired" ] && [[ "${KR_RETIRE[$i]}" < "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]] && printf true || printf false)"
            i=$((i + 1))
        done
        printf '\n    ]\n'
        printf '  },\n'
        printf '  "summary": {\n'
        printf '    "total_artifacts": %s,\n' "$total"
        printf '    "logical": %s,\n' "$total_by_type_logical"
        printf '    "basebackup": %s,\n' "$total_by_type_base"
        printf '    "wal": %s,\n' "$total_by_type_wal"
        printf '    "encryption_none": %s,\n' "$enc_none"
        printf '    "encryption_openssl_aes_256_cbc": %s,\n' "$enc_openssl"
        printf '    "encryption_kms_envelope": %s,\n' "$enc_kms"
        printf '    "immutable": %s,\n' "$imm_count"
        printf '    "offsite": %s,\n' "$off_count"
        printf '    "unknown_refs": %s,\n' "$REF_UNKNOWN_COUNT"
        printf '    "retired_refs": %s,\n' "$REF_RETIRED_COUNT"
        printf '    "errors": %s\n' "$ERR_COUNT"
        printf '  },\n'
        printf '  "stores": {\n'
        printf '    "logical_dirs": %s,\n' "$(json_int_array_from_list "$LOGICAL_DIR_COUNT" LOGICAL_DIRS)"
        printf '    "basebackup_dirs": %s,\n' "$(json_int_array_from_list "$BASE_DIR_COUNT" BASE_DIRS)"
        printf '    "wal_archive_dirs": %s,\n' "$(json_int_array_from_list "$WAL_DIR_COUNT" WAL_DIRS)"
        printf '    "offsite_dirs": %s\n' "$(json_int_array_from_list "$OFFSITE_DIR_COUNT" OFFSITE_DIRS)"
        printf '  },\n'
        printf '  "artifacts": [\n'
        i=0
        while [ "$i" -lt "$ART_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ',\n'; fi
            printf '    {"type": "%s", "store": "%s", "name": "%s", "path": "%s", "format": "%s", "encryption": "%s", "key_id": "%s", "mac_key_source": "%s", "mac_key_id": "%s", "immutable": %s, "offsite": %s, "ref_class": "%s", "error": %s}' \
                "$(json_escape "${ART_TYPE[$i]}")" \
                "$(json_escape "${ART_STORE[$i]}")" \
                "$(json_escape "${ART_NAME[$i]}")" \
                "$(json_escape "${ART_PATH[$i]}")" \
                "$(json_escape "${ART_FORMAT[$i]}")" \
                "$(json_escape "${ART_ENC[$i]}")" \
                "$(json_escape "${ART_KEY_ID[$i]}")" \
                "$(json_escape "${ART_MAC_SOURCE[$i]}")" \
                "$(json_escape "${ART_MAC_ID[$i]}")" \
                "$(json_b "${ART_IMMUTABLE[$i]}")" \
                "$(json_b "${ART_OFFSITE[$i]}")" \
                "$(json_escape "${ART_REF_CLASS[$i]}")" \
                "$(json_nullable_q "${ART_DISC_ERR[$i]}")"
            i=$((i + 1))
        done
        if [ "$i" -gt 0 ]; then printf '\n'; fi
        printf '  ],\n'
        printf '  "unknown_refs": '
        print_string_array "$REF_UNKNOWN_COUNT" REF_UNKNOWN
        printf ',\n'
        printf '  "retired_refs": '
        print_string_array "$REF_RETIRED_COUNT" REF_RETIRED
        printf ',\n'
        printf '  "warnings": '
        print_string_array "$WARN_COUNT" WARNINGS
        printf ',\n'
        printf '  "errors": '
        print_string_array "$ERR_COUNT" ERRORS
        printf '\n}\n'
    } > "$tmp"
}

json_int_array_from_list() {
    local count=$1 arr_name=$2 i item first=1
    printf '['
    i=0
    while [ "$i" -lt "$count" ]; do
        eval "item=\${${arr_name}[$i]:-}"
        if [ "$first" -eq 1 ]; then
            printf '"%s"' "$(json_escape "$item")"
            first=0
        else
            printf ', "%s"' "$(json_escape "$item")"
        fi
        i=$((i + 1))
    done
    printf ']'
}

cmd_status() {
    local i
    load_keyring "$KEYRING_FILE"
    discover_all_stores
    REF_UNKNOWN=()
    REF_UNKNOWN_COUNT=0
    REF_RETIRED=()
    REF_RETIRED_COUNT=0
    ART_REF_CLASS=()
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        classify_artifact_refs "$i"
        i=$((i + 1))
    done
    if [ -n "$REPORT_JSON" ]; then
        begin_report_json "$REPORT_JSON"
        write_status_report "$REPORT_JSON"
        finish_report_json "$REPORT_JSON"
    fi
    info "STATUS keyring_schema=$KEYRING_SCHEMA keys=$KR_COUNT active=$([ "$KR_COUNT" -ge 0 ] && printf '%s' "$(active_key_total)") retiring=$([ "$KR_COUNT" -ge 0 ] && printf '%s' "$(retiring_key_total)") retired=$([ "$KR_COUNT" -ge 0 ] && printf '%s' "$(retired_key_total)") artifacts=$ART_COUNT logical=$(count_art_type logical) basebackup=$(count_art_type basebackup) wal=$(count_art_type wal) immutable=$(count_art_immutable) offsite=$(count_art_offsite) unknown_refs=$REF_UNKNOWN_COUNT retired_refs=$REF_RETIRED_COUNT errors=$ERR_COUNT report=${REPORT_JSON:-none} (read-only; no commands executed)"
    i=0
    while [ "$i" -lt "$REF_UNKNOWN_COUNT" ]; do
        info "STATUS_UNKNOWN_REF ${REF_UNKNOWN[$i]}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$REF_RETIRED_COUNT" ]; do
        info "STATUS_RETIRED_REF ${REF_RETIRED[$i]}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$ERR_COUNT" ]; do
        info "STATUS_ERROR ${ERRORS[$i]}"
        i=$((i + 1))
    done
    return 0
}

active_key_total() {
    local i n=0
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        [ "${KR_STATUS[$i]}" = active ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

retiring_key_total() {
    local i n=0
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        [ "${KR_STATUS[$i]}" = retiring ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

retired_key_total() {
    local i n=0
    i=0
    while [ "$i" -lt "$KR_COUNT" ]; do
        [ "${KR_STATUS[$i]}" = retired ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

count_art_type() {
    local want=$1 i n=0
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        [ "${ART_TYPE[$i]}" = "$want" ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

count_art_immutable() {
    local i n=0
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        [ "${ART_IMMUTABLE[$i]}" -eq 1 ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

count_art_offsite() {
    local i n=0
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        [ "${ART_OFFSITE[$i]}" -eq 1 ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

# --- verify-all ------------------------------------------------------------

write_verify_report() {
    local target=$1 tmp=${REPORT_TMP:-$1}
    local i status exit_code total=$ART_COUNT verified=0 failed=0
    local logical_n=0 base_n=0 wal_n=0
    if [ "$ART_COUNT" -lt 1 ]; then
        add_error "no artifacts discovered in configured stores"
    fi
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_VERIFIED[$i]}" -eq 1 ]; then
            verified=$((verified + 1))
        else
            failed=$((failed + 1))
        fi
        case "${ART_TYPE[$i]}" in
            logical) logical_n=$((logical_n + 1)) ;;
            basebackup) base_n=$((base_n + 1)) ;;
            wal) wal_n=$((wal_n + 1)) ;;
        esac
        i=$((i + 1))
    done
    if [ "$failed" -eq 0 ] && [ "$ERR_COUNT" -eq 0 ] && [ "$ART_COUNT" -ge 1 ]; then
        status=PASS
        exit_code=0
    else
        status=FAIL
        exit_code=1
    fi
    VERIFY_STATUS=$status
    VERIFY_EXIT_CODE=$exit_code
    {
        printf '{\n'
        printf '  "schema": "%s",\n' "$VERIFY_SCHEMA"
        printf '  "generated_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "status": "%s",\n' "$status"
        printf '  "exit_code": %s,\n' "$exit_code"
        printf '  "keyring": {"path": "%s", "schema": "%s", "keys": %s, "active": %s, "retiring": %s, "retired": %s},\n' \
            "$(json_escape "$KEYRING_FILE")" "$KEYRING_SCHEMA" "$KR_COUNT" "$(active_key_total)" "$(retiring_key_total)" "$(retired_key_total)"
        printf '  "summary": {\n'
        printf '    "total": %s,\n' "$total"
        printf '    "verified": %s,\n' "$verified"
        printf '    "failed": %s,\n' "$failed"
        printf '    "logical": %s,\n' "$logical_n"
        printf '    "basebackup": %s,\n' "$base_n"
        printf '    "wal": %s,\n' "$wal_n"
        printf '    "errors": %s,\n' "$ERR_COUNT"
        printf '    "warnings": %s\n' "$WARN_COUNT"
        printf '  },\n'
        printf '  "artifacts": [\n'
        i=0
        while [ "$i" -lt "$ART_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ',\n'; fi
            printf '    {"type": "%s", "store": "%s", "name": "%s", "path": "%s", "format": "%s", "encryption": "%s", "key_id": "%s", "mac_key_source": "%s", "mac_key_id": "%s", "key_used": %s, "mac_key_used": %s, "immutable": %s, "offsite": %s, "verified": %s, "error": %s}' \
                "$(json_escape "${ART_TYPE[$i]}")" \
                "$(json_escape "${ART_STORE[$i]}")" \
                "$(json_escape "${ART_NAME[$i]}")" \
                "$(json_escape "${ART_PATH[$i]}")" \
                "$(json_escape "${ART_FORMAT[$i]}")" \
                "$(json_escape "${ART_ENC[$i]}")" \
                "$(json_escape "${ART_KEY_ID[$i]}")" \
                "$(json_escape "${ART_MAC_SOURCE[$i]}")" \
                "$(json_escape "${ART_MAC_ID[$i]}")" \
                "$(json_nullable_q "${ART_USED_ENC[$i]}")" \
                "$(json_nullable_q "${ART_USED_MAC[$i]}")" \
                "$(json_b "${ART_IMMUTABLE[$i]}")" \
                "$(json_b "${ART_OFFSITE[$i]}")" \
                "$(json_b "${ART_VERIFIED[$i]}")" \
                "$(json_nullable_q "${ART_ERROR[$i]}")"
            i=$((i + 1))
        done
        if [ "$i" -gt 0 ]; then printf '\n'; fi
        printf '  ],\n'
        printf '  "warnings": '
        print_string_array "$WARN_COUNT" WARNINGS
        printf ',\n'
        printf '  "errors": '
        print_string_array "$ERR_COUNT" ERRORS
        printf '\n}\n'
    } > "$tmp"
}

cmd_verify_all() {
    local i
    if [ "$STORE_COUNT" -lt 1 ]; then
        usage_error "verify-all requires at least one store (--logical-dir/--basebackup-dir/--wal-archive-dir/--offsite-dir)"
    fi
    resolve_hmac_helper
    require_openssl
    ensure_work_tmp
    load_keyring "$KEYRING_FILE"
    discover_all_stores
    verify_all_artifacts
    if [ -n "$REPORT_JSON" ]; then
        begin_report_json "$REPORT_JSON"
        write_verify_report "$REPORT_JSON"
        finish_report_json "$REPORT_JSON"
    else
        # Compute status/exit code without publishing a report file.
        write_verify_report "$(work_path verify-status-unused)"
    fi
    i=0
    if [ "$VERIFY_STATUS" = PASS ]; then
        info "VERIFY_ALL_PASS artifacts=$ART_COUNT verified=$(count_verified) failed=$(count_failed) logical=$(count_art_type logical) basebackup=$(count_art_type basebackup) wal=$(count_art_type wal) errors=$ERR_COUNT report=${REPORT_JSON:-none}"
        return 0
    fi
    while [ "$i" -lt "$ART_COUNT" ]; do
        if [ "${ART_VERIFIED[$i]}" -ne 1 ]; then
            printf '%s: error: artifact verify failed (%s %s): %s\n' "$SCRIPT_NAME" "${ART_TYPE[$i]}" "${ART_NAME[$i]}" "${ART_ERROR[$i]}" >&2
        fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$ERR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    printf '%s: VERIFY_ALL_FAIL artifacts=%s verified=%s failed=%s errors=%s report=%s\n' \
        "$SCRIPT_NAME" "$ART_COUNT" "$(count_verified)" "$(count_failed)" "$ERR_COUNT" "${REPORT_JSON:-none}" >&2
    return 1
}

count_verified() {
    local i n=0
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        [ "${ART_VERIFIED[$i]}" -eq 1 ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

count_failed() {
    local i n=0
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        [ "${ART_VERIFIED[$i]}" -ne 1 ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

# --- rekey-logical ---------------------------------------------------------

RK_COUNT=0
RK_ART_IDX=()
RK_NAME=()
RK_PATH=()
RK_KMS_ID=()
RK_MAC_SRC=()
RK_MAC_ID=()
RK_ACTION=()
RK_STATUS=()
RK_ERROR=()
RK_OLD_MAC_IDX=()
RK_NEW_MAC_IDX=()
RK_SHA_BEFORE=()
RK_SHA_AFTER=()
RK_SHAFILE_BEFORE=()
RK_SHAFILE_AFTER=()
RK_META_SHA_BEFORE=()
RK_META_SHA_AFTER=()
RK_META_MODE=()
RK_MUTATED=()
RK_SAVED=()
RK_FROM_KEY_ID=""
RK_TO_KEY_ID=""
RK_MAC_FROM=""
RK_MAC_TO=""
RK_DRY_RUN=1
RK_APPLY=0
RK_PREFLIGHT_FAIL=0
RK_SELECTED_COUNT=0
RK_ROLLBACK_COMPLETE=1
RK_FROM_IDX=-1
RK_TO_IDX=-1
RK_MAC_FROM_IDX=-1
RK_MAC_TO_IDX=-1

add_rk_plan() {
    local idx=$RK_COUNT
    RK_ART_IDX[$idx]=$1
    RK_NAME[$idx]=$2
    RK_PATH[$idx]=$3
    RK_KMS_ID[$idx]=$4
    RK_MAC_SRC[$idx]=$5
    RK_MAC_ID[$idx]=$6
    RK_ACTION[$idx]=$7
    RK_STATUS[$idx]=$8
    RK_ERROR[$idx]=${9:-}
    RK_OLD_MAC_IDX[$idx]=-1
    RK_NEW_MAC_IDX[$idx]=-1
    RK_SHA_BEFORE[$idx]=""
    RK_SHA_AFTER[$idx]=""
    RK_SHAFILE_BEFORE[$idx]=""
    RK_SHAFILE_AFTER[$idx]=""
    RK_META_SHA_BEFORE[$idx]=""
    RK_META_SHA_AFTER[$idx]=""
    RK_META_MODE[$idx]=""
    RK_MUTATED[$idx]=0
    RK_SAVED[$idx]=""
    RK_COUNT=$((RK_COUNT + 1))
}

resolve_rekey_keyring_entries() {
    local idx
    if ! kr_find_by_id "$FROM_KEY_ID"; then
        die "from key id '$FROM_KEY_ID' not found in keyring"
    fi
    RK_FROM_IDX=$KR_FIND_INDEX
    if [ "${KR_ROLE[$RK_FROM_IDX]}" != "kms-envelope" ]; then
        die "from key id '$FROM_KEY_ID' must have role kms-envelope (got ${KR_ROLE[$RK_FROM_IDX]})"
    fi
    if ! kr_status_usable "${KR_STATUS[$RK_FROM_IDX]}"; then
        die "from key id '$FROM_KEY_ID' is retired in keyring"
    fi
    if ! kr_find_by_id "$TO_KEY_ID"; then
        die "to key id '$TO_KEY_ID' not found in keyring"
    fi
    RK_TO_IDX=$KR_FIND_INDEX
    if [ "${KR_ROLE[$RK_TO_IDX]}" != "kms-envelope" ]; then
        die "to key id '$TO_KEY_ID' must have role kms-envelope (got ${KR_ROLE[$RK_TO_IDX]})"
    fi
    if [ "${KR_STATUS[$RK_TO_IDX]}" != "active" ]; then
        die "to key id '$TO_KEY_ID' must have status active (got ${KR_STATUS[$RK_TO_IDX]})"
    fi
    if [ "$FROM_KEY_ID" = "$TO_KEY_ID" ]; then
        usage_error "--from-key-id and --to-key-id must differ"
    fi
    if [ "$MAC_FROM_SET" -eq 1 ] || [ "$MAC_TO_SET" -eq 1 ]; then
        if [ "$MAC_FROM_SET" -ne 1 ] || [ "$MAC_TO_SET" -ne 1 ]; then
            usage_error "--mac-from-id and --mac-to-id must be supplied together"
        fi
        if [ "$MAC_FROM_ID" = "$MAC_TO_ID" ]; then
            usage_error "--mac-from-id and --mac-to-id must differ"
        fi
        if ! kr_find_by_id "$MAC_FROM_ID"; then
            die "MAC from key id '$MAC_FROM_ID' not found in keyring"
        fi
        RK_MAC_FROM_IDX=$KR_FIND_INDEX
        case "${KR_ROLE[$RK_MAC_FROM_IDX]}" in
            mac-key|mac-kms) ;;
            *) die "MAC from key id '$MAC_FROM_ID' must have role mac-key or mac-kms" ;;
        esac
        if ! kr_status_usable "${KR_STATUS[$RK_MAC_FROM_IDX]}"; then
            die "MAC from key id '$MAC_FROM_ID' is retired in keyring"
        fi
        if ! kr_find_by_id "$MAC_TO_ID"; then
            die "MAC to key id '$MAC_TO_ID' not found in keyring"
        fi
        RK_MAC_TO_IDX=$KR_FIND_INDEX
        case "${KR_ROLE[$RK_MAC_TO_IDX]}" in
            mac-key|mac-kms) ;;
            *) die "MAC to key id '$MAC_TO_ID' must have role mac-key or mac-kms" ;;
        esac
        if [ "${KR_STATUS[$RK_MAC_TO_IDX]}" != "active" ]; then
            die "MAC to key id '$MAC_TO_ID' must have status active (got ${KR_STATUS[$RK_MAC_TO_IDX]})"
        fi
    fi
}

rekey_preflight_artifact() {
    # Args: idx (artifact index). Sets PRE_ERR, PRE_SHA, PRE_SHAFILE, PRE_MODE.
    local idx=$1 path base meta sha_side dir fmt backup_file enc cipher kdf iter digest scheme key wrapped mac_alg cmac
    path=${ART_PATH[$1]}
    base=${ART_NAME[$1]}
    meta="${ART_PATH[$1]}.meta"
    sha_side="${ART_PATH[$1]}.sha256"
    dir=${ART_STORE[$1]}
    local side_line actual_sha meta_sha side_hash mode bytes
    PRE_ERR=""
    PRE_SHA=""
    PRE_SHAFILE=""
    PRE_MODE=""
    if [ -n "${ART_DISC_ERR[$idx]}" ]; then
        PRE_ERR=${ART_DISC_ERR[$idx]}
        return 1
    fi
    if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
        PRE_ERR="target backup is missing/unreadable/symlink: $path"
        return 1
    fi
    if [ -L "$meta" ] || [ ! -f "$meta" ] || [ ! -r "$meta" ]; then
        PRE_ERR="target metadata is missing/unreadable/symlink: $meta"
        return 1
    fi
    if [ -L "$sha_side" ] || [ ! -f "$sha_side" ] || [ ! -r "$sha_side" ]; then
        PRE_ERR="target checksum sidecar is missing/unreadable/symlink: $sha_side"
        return 1
    fi
    if [ -e "$dir/immutable-manifest.tsv" ] || [ -L "$dir/immutable-manifest.tsv" ]; then
        if [ -L "$dir/immutable-manifest.tsv" ] || [ ! -f "$dir/immutable-manifest.tsv" ]; then
            PRE_ERR="logical immutable-manifest.tsv is not a regular file: $dir/immutable-manifest.tsv"
            return 1
        fi
        if awk -F '\t' -v b="$base" '!/^#/ && NF && $2 == b { found=1 } END { exit !found }' "$dir/immutable-manifest.tsv"; then
            PRE_ERR="refusing to rekey backup recorded in immutable-manifest.tsv (immutable/offsite artifacts are never mutated): $base"
            return 1
        fi
    fi
    mode=$(file_mode "$meta") || { PRE_ERR="cannot stat target metadata: $meta"; return 1; }
    if ! mode_has_write_bits "$mode"; then
        PRE_ERR="target metadata is read-only (mode $mode): $meta"
        return 1
    fi
    if [ ! -w "$dir" ]; then
        PRE_ERR="target metadata directory is not writable: $dir"
        return 1
    fi
    fmt=$(meta_field "$meta" format)
    backup_file=$(meta_field "$meta" backup_file)
    enc=$(meta_field "$meta" encryption)
    cipher=$(meta_field "$meta" cipher)
    kdf=$(meta_field "$meta" kdf)
    iter=$(meta_field "$meta" kdf_iter)
    digest=$(meta_field "$meta" kdf_digest)
    scheme=$(meta_field "$meta" kms_wrap_scheme)
    key=$(meta_field "$meta" kms_key_id)
    wrapped=$(meta_field "$meta" wrapped_dek)
    mac_alg=$(meta_field "$meta" mac_alg)
    cmac=$(meta_field "$meta" ciphertext_mac)
    if [ "$fmt" != "pgrust-backup-metadata-v1" ] || [ "$backup_file" != "$base" ]; then
        PRE_ERR="target metadata format/backup_file mismatch: $meta"
        return 1
    fi
    if [ "$enc" != "kms-envelope" ] || [ "$cipher" != "aes-256-cbc" ] || [ "$kdf" != "pbkdf2" ] || [ "$iter" != "$ENC_KDF_ITER" ] || [ "$digest" != "$ENC_KDF_DIGEST" ]; then
        PRE_ERR="target metadata does not describe a supported kms-envelope backup: $meta"
        return 1
    fi
    if [ "$scheme" != "$KMS_WRAP_SCHEME" ]; then
        PRE_ERR="unsupported kms_wrap_scheme '$scheme': $meta"
        return 1
    fi
    if [ "$key" != "${ART_KEY_ID[$idx]}" ] || ! is_valid_key_id "$key"; then
        PRE_ERR="target metadata kms_key_id invalid or changed: $meta"
        return 1
    fi
    case "$wrapped" in
        ''|*[!A-Za-z0-9+/=]*) PRE_ERR="invalid wrapped_dek in target metadata: $meta"; return 1 ;;
    esac
    if [ "$mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$cmac"; then
        PRE_ERR="target metadata missing/invalid mac_alg or ciphertext_mac: $meta"
        return 1
    fi
    actual_sha=$(lower_hex "$(sha256_file "$path")")
    meta_sha=$(lower_hex "$(meta_field "$meta" sha256)")
    bytes=$(wc -c < "$path" | tr -d ' ')
    if [ "$meta_sha" != "$actual_sha" ] || [ "$(meta_field "$meta" dump_bytes)" != "$bytes" ]; then
        PRE_ERR="target metadata sha256/dump_bytes mismatch: $meta"
        return 1
    fi
    side_line=$(awk 'NR == 1 { print; exit }' "$sha_side")
    if [[ ! "$side_line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
        PRE_ERR="invalid target checksum sidecar format: $sha_side"
        return 1
    fi
    if [ "${BASH_REMATCH[2]}" != "$base" ] || [ "$(lower_hex "${BASH_REMATCH[1]}")" != "$actual_sha" ]; then
        PRE_ERR="target checksum sidecar does not match ciphertext: $sha_side"
        return 1
    fi
    side_hash=$(sha256_file "$sha_side") || { PRE_ERR="cannot hash target checksum sidecar: $sha_side"; return 1; }
    PRE_SHA=$actual_sha
    PRE_SHAFILE=$side_hash
    PRE_MODE=$mode
    return 0
}

write_rekey_report() {
    local target=$1 tmp=$2 status=$3 exit_code=$4
    local i planned=0 applied=0 skipped=0 already=0 failed=0
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        case "${RK_ACTION[$i]}" in
            rekey_*) planned=$((planned + 1)) ;;
        esac
        case "${RK_STATUS[$i]}" in
            applied) applied=$((applied + 1)) ;;
            skipped_*) skipped=$((skipped + 1)) ;;
            already_new) already=$((already + 1)) ;;
            failed|refused_immutable) failed=$((failed + 1)) ;;
        esac
        i=$((i + 1))
    done
    {
        printf '{\n'
        printf '  "schema": "%s",\n' "$REKEY_SCHEMA"
        printf '  "generated_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "status": "%s",\n' "$status"
        printf '  "exit_code": %s,\n' "$exit_code"
        printf '  "dry_run": %s,\n' "$(json_b "$RK_DRY_RUN")"
        printf '  "apply": %s,\n' "$(json_b "$RK_APPLY")"
        printf '  "confirm_rotation": %s,\n' "$(json_b "$CONFIRM_ROTATION")"
        printf '  "keyring": {"path": "%s", "schema": "%s"},\n' "$(json_escape "$KEYRING_FILE")" "$KEYRING_SCHEMA"
        printf '  "rotation": {\n'
        printf '    "from_key_id": "%s",\n' "$(json_escape "$RK_FROM_KEY_ID")"
        printf '    "to_key_id": "%s",\n' "$(json_escape "$RK_TO_KEY_ID")"
        printf '    "mac_from_id": %s,\n' "$(json_nullable_q "$RK_MAC_FROM")"
        printf '    "mac_to_id": %s\n' "$(json_nullable_q "$RK_MAC_TO")"
        printf '  },\n'
        printf '  "summary": {\n'
        printf '    "total": %s,\n' "$RK_COUNT"
        printf '    "selected": %s,\n' "$RK_SELECTED_COUNT"
        printf '    "planned_rekey": %s,\n' "$planned"
        printf '    "applied": %s,\n' "$applied"
        printf '    "skipped": %s,\n' "$skipped"
        printf '    "already_new": %s,\n' "$already"
        printf '    "failed": %s,\n' "$failed"
        printf '    "rollback_complete": %s\n' "$(json_b "$RK_ROLLBACK_COMPLETE")"
        printf '  },\n'
        printf '  "actions": [\n'
        i=0
        while [ "$i" -lt "$RK_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ',\n'; fi
            printf '    {"name": "%s", "path": "%s", "action": "%s", "status": "%s", "key_from": "%s", "recorded_key_id": "%s", "mac_key_source": "%s", "mac_key_id": "%s", "ciphertext_sha256_before": %s, "ciphertext_sha256_after": %s, "ciphertext_unchanged": %s, "meta_sha256_before": %s, "meta_sha256_after": %s, "error": %s}' \
                "$(json_escape "${RK_NAME[$i]}")" \
                "$(json_escape "${RK_PATH[$i]}")" \
                "$(json_escape "${RK_ACTION[$i]}")" \
                "$(json_escape "${RK_STATUS[$i]}")" \
                "$(json_escape "$RK_FROM_KEY_ID")" \
                "$(json_escape "${RK_KMS_ID[$i]}")" \
                "$(json_escape "${RK_MAC_SRC[$i]}")" \
                "$(json_escape "${RK_MAC_ID[$i]}")" \
                "$(json_nullable_q "${RK_SHA_BEFORE[$i]}")" \
                "$(json_nullable_q "${RK_SHA_AFTER[$i]}")" \
                "$([ -n "${RK_SHA_BEFORE[$i]}" ] && [ -n "${RK_SHA_AFTER[$i]}" ] && [ "${RK_SHA_BEFORE[$i]}" = "${RK_SHA_AFTER[$i]}" ] && printf true || printf false)" \
                "$(json_nullable_q "${RK_META_SHA_BEFORE[$i]:-}")" \
                "$(json_nullable_q "${RK_META_SHA_AFTER[$i]:-}")" \
                "$(json_nullable_q "${RK_ERROR[$i]}")"
            i=$((i + 1))
        done
        if [ "$i" -gt 0 ]; then printf '\n'; fi
        printf '  ],\n'
        printf '  "errors": '
        print_string_array "$ERR_COUNT" ERRORS
        printf ',\n'
        printf '  "warnings": '
        print_string_array "$WARN_COUNT" WARNINGS
        printf '\n}\n'
    } > "$tmp"
}

rollback_rekey_batch() {
    local i meta saved mode sha_before tmp dir cur_sha target_dir
    RK_ROLLBACK_COMPLETE=1
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        if [ "${RK_MUTATED[$i]}" -eq 1 ]; then
            meta="${RK_PATH[$i]}.meta"
            saved=${RK_SAVED[$i]}
            mode=${RK_META_MODE[$i]}
            sha_before=${RK_META_SHA_BEFORE[$i]}
            dir=$(dirname -- "$meta")
            target_dir=$dir
            if [ -z "$saved" ] || [ ! -f "$saved" ]; then
                RK_ROLLBACK_COMPLETE=0
                add_error "rollback failed: saved original metadata missing for ${RK_NAME[$i]}"
            else
                tmp=$(mktemp "${meta}.rollback.XXXXXX") || {
                    RK_ROLLBACK_COMPLETE=0
                    add_error "rollback failed: cannot create temp metadata for ${RK_NAME[$i]}"
                    i=$((i + 1))
                    continue
                }
                if cp -- "$saved" "$tmp" && chmod "$mode" "$tmp" 2>/dev/null || chmod 600 "$tmp"; then
                    fsync_path "$tmp" || true
                    if mv -f -- "$tmp" "$meta"; then
                        fsync_path "$target_dir" || true
                        cur_sha=$(sha256_file "$meta" || true)
                        if [ -n "$sha_before" ] && [ "$cur_sha" != "$sha_before" ]; then
                            RK_ROLLBACK_COMPLETE=0
                            add_error "rollback verification failed for ${RK_NAME[$i]}: metadata hash mismatch"
                        fi
                    else
                        rm -f -- "$tmp"
                        RK_ROLLBACK_COMPLETE=0
                        add_error "rollback failed: cannot replace metadata for ${RK_NAME[$i]}"
                    fi
                else
                    rm -f -- "$tmp"
                    RK_ROLLBACK_COMPLETE=0
                    add_error "rollback failed: cannot restore metadata copy for ${RK_NAME[$i]}"
                fi
            fi
            RK_MUTATED[$i]=0
        fi
        i=$((i + 1))
    done
}

cmd_rekey_logical() {
    local i idx base path dir meta sha_side meta_sha_before status exit_code
    local pre_ok new_action do_rotate_mac mac_from_artifact old_mac_id
    local backup_dir saved log rc cur_sha cur_side_sha old_cmd new_cmd
    local from_used to_used old_wrap target_key_id tmp
    if [ "$LOGICAL_DIR_COUNT" -lt 1 ]; then
        usage_error "rekey-logical requires --logical-dir DIR"
    fi
    if [ "$BASE_DIR_COUNT" -gt 0 ] || [ "$WAL_DIR_COUNT" -gt 0 ] || [ "$OFFSITE_DIR_COUNT" -gt 0 ]; then
        usage_error "rekey-logical only accepts --logical-dir (immutable/offsite/WAL/basebackup stores are never rekeyed by this tool)"
    fi
    resolve_hmac_helper
    require_openssl
    load_keyring "$KEYRING_FILE"
    RK_FROM_KEY_ID=$FROM_KEY_ID
    RK_TO_KEY_ID=$TO_KEY_ID
    RK_MAC_FROM=$MAC_FROM_ID
    RK_MAC_TO=$MAC_TO_ID
    ensure_work_tmp
    resolve_rekey_keyring_entries
    [[ "$TO_KEY_ID" =~ ^[A-Za-z0-9._:@-]+$ ]] || usage_error "invalid --to-key-id"
    [[ "$FROM_KEY_ID" =~ ^[A-Za-z0-9._:@-]+$ ]] || usage_error "invalid --from-key-id"
    discover_all_stores
    RK_COUNT=0
    RK_ART_IDX=()
    RK_NAME=()
    RK_PATH=()
    RK_KMS_ID=()
    RK_MAC_SRC=()
    RK_MAC_ID=()
    RK_ACTION=()
    RK_STATUS=()
    RK_ERROR=()
    RK_OLD_MAC_IDX=()
    RK_NEW_MAC_IDX=()
    RK_SHA_BEFORE=()
    RK_SHA_AFTER=()
    RK_SHAFILE_BEFORE=()
    RK_SHAFILE_AFTER=()
    RK_META_SHA_BEFORE=()
    RK_META_SHA_AFTER=()
    RK_META_MODE=()
    RK_MUTATED=()
    RK_SAVED=()
    RK_PREFLIGHT_FAIL=0
    RK_SELECTED_COUNT=0
    RK_ROLLBACK_COMPLETE=1
    if [ "$ERR_COUNT" -gt 0 ]; then
        RK_PREFLIGHT_FAIL=1
    fi
    i=0
    while [ "$i" -lt "$ART_COUNT" ]; do
        idx=$i
        base=${ART_NAME[$idx]}
        path=${ART_PATH[$idx]}
        meta="${path}.meta"
        sha_side="${path}.sha256"
        if [ "${ART_ENC[$idx]}" != "kms-envelope" ]; then
            add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" skipped_not_kms_envelope skipped "" 
            i=$((i + 1))
            continue
        fi
        if [ "${ART_KEY_ID[$idx]}" != "$FROM_KEY_ID" ] && [ "${ART_KEY_ID[$idx]}" != "$TO_KEY_ID" ]; then
            add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" skipped_other_key skipped ""
            i=$((i + 1))
            continue
        fi
        RK_SELECTED_COUNT=$((RK_SELECTED_COUNT + 1))
        if [ "${ART_IMMUTABLE[$idx]}" -eq 1 ] || { [ -e "${ART_STORE[$idx]}/immutable-manifest.tsv" ] && awk -F '\t' -v b="$base" '!/^#/ && NF && $2 == b { found=1 } END { exit !found }' "${ART_STORE[$idx]}/immutable-manifest.tsv"; }; then
            add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" refused_immutable refused_immutable "refusing to rekey immutable/offsite artifact recorded in immutable-manifest.tsv: $base"
            RK_PREFLIGHT_FAIL=1
            i=$((i + 1))
            continue
        fi
        new_action=""
        old_mac_id=${ART_MAC_ID[$idx]}
        do_rotate_mac=0
        if [ "${ART_KEY_ID[$idx]}" = "$TO_KEY_ID" ]; then
            if [ "$MAC_TO_SET" -eq 1 ] && [ "${ART_MAC_SOURCE[$idx]}" = "independent" ]; then
                if [ "$old_mac_id" = "$MAC_FROM_ID" ]; then
                    new_action="rekey_mac_only"
                    do_rotate_mac=1
                elif [ "$old_mac_id" = "$MAC_TO_ID" ]; then
                    add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" skipped_already_new already_new ""
                    i=$((i + 1))
                    continue
                else
                    add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" failed failed "artifact uses unselected independent MAC key id '$old_mac_id' (expected --mac-from-id '$MAC_FROM_ID' or --mac-to-id '$MAC_TO_ID')"
                    RK_PREFLIGHT_FAIL=1
                    i=$((i + 1))
                    continue
                fi
            else
                add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" skipped_already_new already_new ""
                i=$((i + 1))
                continue
            fi
        else
            # recorded kms key is FROM
            if [ "$MAC_TO_SET" -eq 1 ] && [ "${ART_MAC_SOURCE[$idx]}" = "independent" ]; then
                if [ "$old_mac_id" = "$MAC_FROM_ID" ]; then
                    new_action="rekey_kms_and_mac"
                    do_rotate_mac=1
                elif [ "$old_mac_id" = "$MAC_TO_ID" ]; then
                    new_action="rekey_kms_preserve_mac"
                else
                    add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" failed failed "artifact uses unselected independent MAC key id '$old_mac_id' (expected --mac-from-id '$MAC_FROM_ID' or --mac-to-id '$MAC_TO_ID')"
                    RK_PREFLIGHT_FAIL=1
                    i=$((i + 1))
                    continue
                fi
            else
                new_action="rekey_kms"
            fi
        fi
        if rekey_preflight_artifact "$idx"; then
            pre_ok=1
            sha_was=$PRE_SHA
            side_was=$PRE_SHAFILE
            mode_was=$PRE_MODE
        else
            pre_ok=0
            sha_was=""
            side_was=""
            mode_was=""
        fi
        meta_sha_before=$(sha256_file "$meta" 2>/dev/null || true)
        add_rk_plan "$idx" "$base" "$path" "${ART_KEY_ID[$idx]}" "${ART_MAC_SOURCE[$idx]}" "${ART_MAC_ID[$idx]}" "$new_action" planned ""
        RK_SHA_BEFORE[$((RK_COUNT - 1))]=$sha_was
        RK_SHAFILE_BEFORE[$((RK_COUNT - 1))]=$side_was
        RK_META_MODE[$((RK_COUNT - 1))]=$mode_was
        RK_META_SHA_BEFORE[$((RK_COUNT - 1))]=$meta_sha_before
        if [ "$pre_ok" -ne 1 ]; then
            RK_STATUS[$((RK_COUNT - 1))]=failed
            RK_ERROR[$((RK_COUNT - 1))]=$PRE_ERR
            RK_PREFLIGHT_FAIL=1
            i=$((i + 1))
            continue
        fi
        # Resolve MAC keyring entries for old/current and new.
        if [ "${ART_MAC_SOURCE[$idx]}" = "independent" ]; then
            if [ "$old_mac_id" = "$MAC_TO_ID" ]; then
                RK_OLD_MAC_IDX[$((RK_COUNT - 1))]=$RK_MAC_TO_IDX
            else
                if ! resolve_mac_entry "$old_mac_id"; then
                    RK_STATUS[$((RK_COUNT - 1))]=failed
                    RK_ERROR[$((RK_COUNT - 1))]=$RES_ERROR
                    RK_PREFLIGHT_FAIL=1
                    i=$((i + 1))
                    continue
                fi
                RK_OLD_MAC_IDX[$((RK_COUNT - 1))]=$RES_INDEX
            fi
            if [ "$do_rotate_mac" -eq 1 ]; then
                RK_NEW_MAC_IDX[$((RK_COUNT - 1))]=$RK_MAC_TO_IDX
            fi
        elif [ "${ART_MAC_SOURCE[$idx]}" != "derived" ] && [ "${ART_MAC_SOURCE[$idx]}" != "none" ]; then
            RK_STATUS[$((RK_COUNT - 1))]=failed
            RK_ERROR[$((RK_COUNT - 1))]="unsupported artifact MAC source '${ART_MAC_SOURCE[$idx]}'"
            RK_PREFLIGHT_FAIL=1
        fi
        i=$((i + 1))
    done
    if [ "$RK_SELECTED_COUNT" -eq 0 ]; then
        add_error "no kms-envelope artifacts selected for from-key-id '$FROM_KEY_ID' -> to-key-id '$TO_KEY_ID'"
        RK_PREFLIGHT_FAIL=1
    fi
    if [ "$RK_PREFLIGHT_FAIL" -ne 0 ]; then
        status=FAIL
        exit_code=1
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_rekey_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code"
            finish_report_json "$REPORT_JSON"
        fi
        local pi=0
        while [ "$pi" -lt "$RK_COUNT" ]; do
            case "${RK_STATUS[$pi]}" in
                failed|refused_immutable)
                    printf '%s: error: rekey artifact %s: %s\n' "$SCRIPT_NAME" "${RK_NAME[$pi]}" "${RK_ERROR[$pi]}" >&2
                    ;;
            esac
            pi=$((pi + 1))
        done
        printf '%s: REKEY_LOGICAL_FAIL status=FAIL selected=%s planned=%s errors=%s report=%s (no artifact modified during preflight)\n' \
            "$SCRIPT_NAME" "$RK_SELECTED_COUNT" "$RK_COUNT" "$ERR_COUNT" "${REPORT_JSON:-none}" >&2
        return 1
    fi
    # Dry-run is the default; apply requires --apply --confirm-rotation.
    if [ "$APPLY" -ne 1 ]; then
        RK_DRY_RUN=1
        RK_APPLY=0
        status=PLANNED
        exit_code=0
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_rekey_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code"
            finish_report_json "$REPORT_JSON"
        fi
        i=0
        while [ "$i" -lt "$RK_COUNT" ]; do
            case "${RK_ACTION[$i]}" in
                rekey_*)
                info "DRY_RUN would rekey name=${RK_NAME[$i]} action=${RK_ACTION[$i]} from_key_id=$FROM_KEY_ID to_key_id=$TO_KEY_ID mac_from=${MAC_FROM_ID:--} mac_to=${MAC_TO_ID:--} path=${RK_PATH[$i]} (no KMS commands run, no files modified)"
                ;;
            esac
            i=$((i + 1))
        done
        info "REKEY_LOGICAL_PLAN status=PLANNED selected=$RK_SELECTED_COUNT planned=$RK_COUNT from_key_id=$FROM_KEY_ID to_key_id=$TO_KEY_ID report=${REPORT_JSON:-none} (dry-run; pass --apply --confirm-rotation to execute)"
        return 0
    fi
    # Apply mode.
    RK_DRY_RUN=0
    RK_APPLY=1
    backup_dir=$(mktemp -d "$WORK_TMP/rekey-orig.XXXXXX") || die "cannot create private rollback directory"
    chmod 700 "$backup_dir" || die "cannot secure private rollback directory"
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        case "${RK_ACTION[$i]}" in
            rekey_*)
            saved="$backup_dir/$i.meta"
            cp -- "${RK_PATH[$i]}.meta" "$saved" || die "cannot save rollback metadata for ${RK_NAME[$i]}"
            chmod 600 "$saved" 2>/dev/null || true
            RK_SAVED[$i]=$saved
            ;;
        esac
        i=$((i + 1))
    done
    local apply_failed=0 fail_err=""
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        case "${RK_ACTION[$i]}" in
            rekey_*) ;;
            *)
                i=$((i + 1))
                continue
                ;;
        esac
        if [ "${RK_STATUS[$i]}" != planned ]; then
            i=$((i + 1))
            continue
        fi
        idx=${RK_ART_IDX[$i]}
        path=${RK_PATH[$i]}
        meta="${path}.meta"
        old_wrap=${RK_KMS_ID[$i]}
        if [ "$old_wrap" = "$FROM_KEY_ID" ]; then
            old_cmd=${KR_UNWRAP[$RK_FROM_IDX]}
        else
            old_cmd=${KR_UNWRAP[$RK_TO_IDX]}
        fi
        new_cmd=${KR_WRAP[$RK_TO_IDX]}
        CHILD_ARGS=()
        CHILD_ARGS[0]=--backup
        CHILD_ARGS[1]=$path
        CHILD_ARGS[2]=--old-unwrap-command
        CHILD_ARGS[3]=$old_cmd
        CHILD_ARGS[4]=--new-wrap-command
        CHILD_ARGS[5]=$new_cmd
        CHILD_ARGS[6]=--new-key-id
        CHILD_ARGS[7]=$TO_KEY_ID
        if [ "${RK_OLD_MAC_IDX[$i]}" -ge 0 ]; then
            if ! mac_flags_for_entry "${RK_OLD_MAC_IDX[$i]}"; then
                RK_STATUS[$i]=failed
                RK_ERROR[$i]="cannot build old MAC key flags"
                apply_failed=1
                fail_err=${RK_ERROR[$i]}
                break
            fi
            local mfi=0
            while [ "$mfi" -lt "$MAC_FLAG_COUNT" ]; do
                CHILD_ARGS[${#CHILD_ARGS[@]}]=${MAC_FLAGS[$mfi]}
                mfi=$((mfi + 1))
            done
        fi
        if [ "${RK_NEW_MAC_IDX[$i]}" -ge 0 ]; then
            if ! new_mac_flags_for_entry "${RK_NEW_MAC_IDX[$i]}"; then
                RK_STATUS[$i]=failed
                RK_ERROR[$i]="cannot build new MAC key flags"
                apply_failed=1
                fail_err=${RK_ERROR[$i]}
                break
            fi
            local nmfi=0
            while [ "$nmfi" -lt "$NEW_MAC_FLAG_COUNT" ]; do
                CHILD_ARGS[${#CHILD_ARGS[@]}]=${NEW_MAC_FLAGS[$nmfi]}
                nmfi=$((nmfi + 1))
            done
        fi
        log=$(work_path rekey-log)
        set +e
        bash "$REKEY_SCRIPT" "${CHILD_ARGS[@]}" > "$log" 2>&1
        rc=$?
        set -e
        if [ "$rc" -ne 0 ]; then
            RK_STATUS[$i]=failed
            RK_ERROR[$i]="rekey_backup_envelope.sh failed: $(tail -n 1 "$log" 2>/dev/null || true)"
            apply_failed=1
            fail_err=${RK_ERROR[$i]}
            rm -f -- "$log"
            break
        fi
        RK_MUTATED[$i]=1
        rm -f -- "$log"
        cur_sha=$(lower_hex "$(sha256_file "$path")")
        cur_side_sha=$(sha256_file "${path}.sha256" || true)
        if [ "$cur_sha" != "${RK_SHA_BEFORE[$i]}" ] || [ "$cur_side_sha" != "${RK_SHAFILE_BEFORE[$i]}" ]; then
            RK_STATUS[$i]=failed
            RK_ERROR[$i]="ciphertext or .sha256 changed unexpectedly during rekey"
            apply_failed=1
            fail_err=${RK_ERROR[$i]}
            break
        fi
        # Post-verify updated artifact using current keyring.
        if [ "${RK_NEW_MAC_IDX[$i]}" -ge 0 ]; then
            ART_MAC_SOURCE[$idx]=independent
            ART_MAC_ID[$idx]=$MAC_TO_ID
        fi
        ART_KEY_ID[$idx]=$TO_KEY_ID
        ART_DISC_ERR[$idx]=""
        ART_ERROR[$idx]=""
        if ! verify_logical_artifact "$idx"; then
            RK_STATUS[$i]=failed
            RK_ERROR[$i]="post-rekey verification failed: ${ART_ERROR[$idx]}"
            apply_failed=1
            fail_err=${RK_ERROR[$i]}
            break
        fi
        RK_SHA_AFTER[$i]=$cur_sha
        RK_META_SHA_AFTER[$i]=$(sha256_file "$meta" 2>/dev/null || true)
        RK_STATUS[$i]=applied
        i=$((i + 1))
    done
    if [ "$apply_failed" -ne 0 ]; then
        rollback_rekey_batch
        add_error "rekey batch failed: $fail_err"
        status=FAIL
        exit_code=1
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_rekey_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code"
            finish_report_json "$REPORT_JSON"
        fi
        printf '%s: REKEY_LOGICAL_FAIL status=FAIL error=%s rollback_complete=%s report=%s\n' \
            "$SCRIPT_NAME" "$fail_err" "$RK_ROLLBACK_COMPLETE" "${REPORT_JSON:-none}" >&2
        return 1
    fi
    status=PASS
    exit_code=0
    if [ -n "$REPORT_JSON" ]; then
        begin_report_json "$REPORT_JSON"
        write_rekey_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code"
        finish_report_json "$REPORT_JSON"
    fi
    info "REKEY_LOGICAL_OK status=PASS selected=$RK_SELECTED_COUNT applied=$(count_rk_applied) skipped=$(count_rk_skipped) from_key_id=$FROM_KEY_ID to_key_id=$TO_KEY_ID mac_from=${MAC_FROM_ID:--} mac_to=${MAC_TO_ID:--} report=${REPORT_JSON:-none}"
    return 0
}

count_rk_applied() {
    local i n=0
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        [ "${RK_STATUS[$i]}" = applied ] && n=$((n + 1))
        i=$((i + 1))
    done
    printf '%s' "$n"
}

count_rk_skipped() {
    local i n=0
    i=0
    while [ "$i" -lt "$RK_COUNT" ]; do
        case "${RK_STATUS[$i]}" in skipped_*|already_new) n=$((n + 1)) ;; esac
        i=$((i + 1))
    done
    printf '%s' "$n"
}

# --- retire ----------------------------------------------------------------

RETIRE_REFS=()
RETIRE_REF_COUNT=0
RETIRE_DECISION=""
RETIRE_REASON=""
write_retire_report() {
    local target=$1 tmp=$2 status=$3 exit_code=$4
    local target_idx=$5
    {
        printf '{\n'
        printf '  "schema": "%s",\n' "$RETIRE_SCHEMA"
        printf '  "generated_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "status": "%s",\n' "$status"
        printf '  "exit_code": %s,\n' "$exit_code"
        printf '  "dry_run": %s,\n' "$([ "$APPLY" -eq 1 ] && printf false || printf true)"
        printf '  "apply": %s,\n' "$(json_b "$APPLY")"
        printf '  "confirm_retire": %s,\n' "$(json_b "$CONFIRM_RETIRE")"
        printf '  "keyring": {"path": "%s", "schema": "%s"},\n' "$(json_escape "$KEYRING_FILE")" "$KEYRING_SCHEMA"
        printf '  "key": {\n'
        printf '    "key_id": "%s",\n' "$(json_escape "$RETIRE_KEY_ID")"
        printf '    "role": "%s",\n' "$(json_escape "$(if [ "$target_idx" -ge 0 ]; then printf '%s' "${KR_ROLE[$target_idx]}"; else printf unknown; fi)")"
        printf '    "status_before": "%s",\n' "$(json_escape "$(if [ "$target_idx" -ge 0 ]; then printf '%s' "${KR_STATUS[$target_idx]}"; else printf unknown; fi)")"
        printf '    "status_after": %s,\n' "$(json_nullable_q "$RETIRE_NEW_STATUS")"
        printf '    "decision": "%s",\n' "$(json_escape "$RETIRE_DECISION")"
        printf '    "reason": %s\n' "$(json_nullable_q "$RETIRE_REASON")"
        printf '  },\n'
        printf '  "verification": {\n'
        printf '    "artifacts_total": %s,\n' "$ART_COUNT"
        printf '    "artifacts_verified": %s,\n' "$(count_verified)"
        printf '    "artifacts_failed": %s,\n' "$(count_failed)"
        printf '    "errors": %s\n' "$ERR_COUNT"
        printf '  },\n'
        printf '  "refs": '
        print_string_array "$RETIRE_REF_COUNT" RETIRE_REFS
        printf ',\n'
        printf '  "errors": '
        print_string_array "$ERR_COUNT" ERRORS
        printf ',\n'
        printf '  "warnings": '
        print_string_array "$WARN_COUNT" WARNINGS
        printf '\n}\n'
    } > "$tmp"
}

cmd_retire() {
    local i idx target_idx=-1 refs=0 status exit_code target_role
    local parent tmp new_sha reload_status
    if [ "$STORE_COUNT" -lt 1 ]; then
        die "retire requires at least one store (--logical-dir/--basebackup-dir/--wal-archive-dir/--offsite-dir) to prove no artifacts reference the key"
    fi
    resolve_hmac_helper
    require_openssl
    ensure_work_tmp
    load_keyring "$KEYRING_FILE"
    if ! kr_find_by_id "$RETIRE_KEY_ID"; then
        die "retire key id '$RETIRE_KEY_ID' not found in keyring"
    fi
    target_idx=$KR_FIND_INDEX
    target_role=${KR_ROLE[$target_idx]}
    RETIRE_REFS=()
    RETIRE_REF_COUNT=0
    RETIRE_DECISION=""
    RETIRE_REASON=""
    RETIRE_NEW_STATUS=""
    discover_all_stores
    if [ "${KR_STATUS[$target_idx]}" = "retired" ]; then
        RETIRE_DECISION="already_retired"
        RETIRE_REASON="key is already marked retired in keyring"
        RETIRE_NEW_STATUS="retired"
        status=PASS
        exit_code=0
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_retire_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code" "$target_idx"
            finish_report_json "$REPORT_JSON"
        fi
        info "RETIRE status=PASS key_id=$RETIRE_KEY_ID action=already_retired (no mutation)"
        return 0
    fi
    verify_all_artifacts
    # Verification failures or discovery errors always refuse retirement.
    if [ "$ERR_COUNT" -gt 0 ] || [ "$(count_failed)" -gt 0 ]; then
        RETIRE_DECISION="refused"
        RETIRE_REASON="one or more artifacts failed verification or keyring/discovery validation; refusing retirement"
        add_error "retire refused: artifact verification failed or store/discovery errors present"
    else
        i=0
        while [ "$i" -lt "$ART_COUNT" ]; do
            idx=$i
            if [ "${ART_KEY_ID[$idx]}" = "$RETIRE_KEY_ID" ]; then
                RETIRE_REFS[$RETIRE_REF_COUNT]="artifact=${ART_PATH[$idx]} type=${ART_TYPE[$idx]} role=recorded_kms_key_id key_id=$RETIRE_KEY_ID"
                RETIRE_REF_COUNT=$((RETIRE_REF_COUNT + 1))
            fi
            if [ "${ART_USED_ENC[$idx]}" = "$RETIRE_KEY_ID" ]; then
                RETIRE_REFS[$RETIRE_REF_COUNT]="artifact=${ART_PATH[$idx]} type=${ART_TYPE[$idx]} role=verified_encryption_key key_id=$RETIRE_KEY_ID"
                RETIRE_REF_COUNT=$((RETIRE_REF_COUNT + 1))
            fi
            if [ "${ART_MAC_SOURCE[$idx]}" = "independent" ] && [ "${ART_MAC_ID[$idx]}" = "$RETIRE_KEY_ID" ]; then
                RETIRE_REFS[$RETIRE_REF_COUNT]="artifact=${ART_PATH[$idx]} type=${ART_TYPE[$idx]} role=recorded_mac_key_id key_id=$RETIRE_KEY_ID"
                RETIRE_REF_COUNT=$((RETIRE_REF_COUNT + 1))
            fi
            if [ "${ART_USED_MAC[$idx]}" = "$RETIRE_KEY_ID" ]; then
                RETIRE_REFS[$RETIRE_REF_COUNT]="artifact=${ART_PATH[$idx]} type=${ART_TYPE[$idx]} role=verified_mac_key key_id=$RETIRE_KEY_ID"
                RETIRE_REF_COUNT=$((RETIRE_REF_COUNT + 1))
            fi
            i=$((i + 1))
        done
        if [ "$RETIRE_REF_COUNT" -gt 0 ]; then
            RETIRE_DECISION="refused"
            RETIRE_REASON="key still needed/recorded/verified by $RETIRE_REF_COUNT artifact reference(s)"
            add_error "retire refused: key '$RETIRE_KEY_ID' still needed by $RETIRE_REF_COUNT artifact reference(s)"
        else
            RETIRE_DECISION="safe"
            RETIRE_REASON="no discovered artifact records, needs or verifies with this key"
        fi
    fi
    if [ "$RETIRE_DECISION" != "safe" ]; then
        status=FAIL
        exit_code=1
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_retire_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code" "$target_idx"
            finish_report_json "$REPORT_JSON"
        fi
        i=0
        while [ "$i" -lt "$RETIRE_REF_COUNT" ]; do
            printf '%s: error: retire refusal ref: %s\n' "$SCRIPT_NAME" "${RETIRE_REFS[$i]}" >&2
            i=$((i + 1))
        done
        printf '%s: RETIRE_REFUSED status=FAIL key_id=%s refs=%s errors=%s report=%s (no mutation)\n' \
            "$SCRIPT_NAME" "$RETIRE_KEY_ID" "$RETIRE_REF_COUNT" "$ERR_COUNT" "${REPORT_JSON:-none}" >&2
        return 1
    fi
    if [ "$APPLY" -ne 1 ]; then
        status=PLANNED
        exit_code=0
        if [ -n "$REPORT_JSON" ]; then
            begin_report_json "$REPORT_JSON"
            write_retire_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code" "$target_idx"
            finish_report_json "$REPORT_JSON"
        fi
        info "RETIRE_PLAN status=PLANNED key_id=$RETIRE_KEY_ID role=$target_role status_before=${KR_STATUS[$target_idx]} decision=safe artifacts=$ART_COUNT verified=$(count_verified) refs=0 report=${REPORT_JSON:-none} (dry-run; pass --apply --confirm-retire to rewrite keyring; key material files/commands are never deleted)"
        return 0
    fi
    # Apply: atomically rewrite keyring status to retired.
    if [ ! -w "$(dirname -- "$KEYRING_FILE")" ]; then
        die "keyring parent directory is not writable: $(dirname -- "$KEYRING_FILE")"
    fi
    parent=$(dirname -- "$KEYRING_FILE")
    tmp=$(mktemp "$parent/.$(basename -- "$KEYRING_FILE").retire.XXXXXX") \
        || die "cannot create temporary keyring file in $parent"
    KEYRING_TMP=$tmp
    chmod 600 "$tmp" || die "cannot secure temporary keyring file"
    awk -F '\t' -v OFS='\t' -v id="$RETIRE_KEY_ID" -v new_status="retired" '
        /^#/ || NF == 0 { print; next }
        $1 == id { $8 = new_status; matched++ }
        { print }
        END { if (matched != 1) exit 2 }
    ' "$KEYRING_FILE" > "$tmp" || die "failed to build updated keyring (target row mismatch)"
    fsync_path "$tmp" || die "failed to fsync updated keyring"
    mv -f -- "$tmp" "$KEYRING_FILE" || die "failed to atomically replace keyring: $KEYRING_FILE"
    KEYRING_TMP=""
    fsync_path "$parent" || die "failed to fsync keyring directory after rewrite"
    # Validate rewritten keyring status via a fresh read-only parse.
    reload_status=$(awk -F '\t' -v id="$RETIRE_KEY_ID" '!/^#/ && NF && $1 == id { print $8; exit }' "$KEYRING_FILE")
    if [ "$reload_status" != "retired" ]; then
        die "internal error: keyring rewrite did not set status=retired for '$RETIRE_KEY_ID'"
    fi
    RETIRE_NEW_STATUS="retired"
    RETIRE_DECISION="retired"
    RETIRE_REASON="key marked retired atomically in keyring; key material files/commands retained"
    status=PASS
    exit_code=0
    if [ -n "$REPORT_JSON" ]; then
        begin_report_json "$REPORT_JSON"
        write_retire_report "$REPORT_JSON" "$REPORT_TMP" "$status" "$exit_code" "$target_idx"
        finish_report_json "$REPORT_JSON"
    fi
    info "RETIRE_OK status=PASS key_id=$RETIRE_KEY_ID role=$target_role status_before=${KR_STATUS[$target_idx]} status_after=retired artifacts=$ART_COUNT verified=$(count_verified) refs=0 report=${REPORT_JSON:-none} (keyring rewritten mode=0600; no key material files/commands deleted)"
    return 0
}

# --- Argument parsing and main ---------------------------------------------

append_dir_opt() {
    local var=$1 val=$2
    case "$val" in ''|*$'\n'*|*$'\r'*) usage_error "directory option requires a non-empty single-line path" ;; esac
    case "$var" in
        logical)
            LOGICAL_DIRS[$LOGICAL_DIR_COUNT]=$val
            LOGICAL_DIR_COUNT=$((LOGICAL_DIR_COUNT + 1))
            ;;
        base)
            BASE_DIRS[$BASE_DIR_COUNT]=$val
            BASE_DIR_COUNT=$((BASE_DIR_COUNT + 1))
            ;;
        wal)
            WAL_DIRS[$WAL_DIR_COUNT]=$val
            WAL_DIR_COUNT=$((WAL_DIR_COUNT + 1))
            ;;
        offsite)
            OFFSITE_DIRS[$OFFSITE_DIR_COUNT]=$val
            OFFSITE_DIR_COUNT=$((OFFSITE_DIR_COUNT + 1))
            ;;
    esac
}

usage_error_for_mode() {
    usage_error "$1"
}

if [ $# -lt 1 ]; then
    usage_error "missing subcommand (try --help)"
fi
case "$1" in
    -h|--help)
        usage
        exit 0
        ;;
    check|status|verify-all|rekey-logical|retire)
        MODE=$1
        shift
        ;;
    *)
        usage_error "unknown subcommand or option: $1 (try --help)"
        ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --keyring)
            need_value "$1" "$#"
            [ "$KEYRING_SET" -eq 0 ] || usage_error "duplicate --keyring option"
            KEYRING_FILE=$2
            KEYRING_SET=1
            shift 2
            ;;
        --keyring=*)
            [ "$KEYRING_SET" -eq 0 ] || usage_error "duplicate --keyring option"
            KEYRING_FILE=${1#*=}
            [ -n "$KEYRING_FILE" ] || usage_error "--keyring requires a non-empty value"
            KEYRING_SET=1
            shift
            ;;
        --report-json)
            need_value "$1" "$#"
            [ "$REPORT_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=$2
            REPORT_SET=1
            shift 2
            ;;
        --report-json=*)
            [ "$REPORT_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=${1#*=}
            [ -n "$REPORT_JSON" ] || usage_error "--report-json requires a non-empty value"
            REPORT_SET=1
            shift
            ;;
        --logical-dir)
            need_value "$1" "$#"
            append_dir_opt logical "$2"
            shift 2
            ;;
        --logical-dir=*)
            append_dir_opt logical "${1#*=}"
            shift
            ;;
        --basebackup-dir)
            need_value "$1" "$#"
            append_dir_opt base "$2"
            shift 2
            ;;
        --basebackup-dir=*)
            append_dir_opt base "${1#*=}"
            shift
            ;;
        --wal-archive-dir)
            need_value "$1" "$#"
            append_dir_opt wal "$2"
            shift 2
            ;;
        --wal-archive-dir=*)
            append_dir_opt wal "${1#*=}"
            shift
            ;;
        --offsite-dir)
            need_value "$1" "$#"
            append_dir_opt offsite "$2"
            shift 2
            ;;
        --offsite-dir=*)
            append_dir_opt offsite "${1#*=}"
            shift
            ;;
        --offsite-immutable)
            OFFSITE_IMMUTABLE=1
            shift
            ;;
        --from-key-id)
            need_value "$1" "$#"
            [ "$FROM_KEY_SET" -eq 0 ] || usage_error "duplicate --from-key-id option"
            FROM_KEY_ID=$2
            FROM_KEY_SET=1
            shift 2
            ;;
        --from-key-id=*)
            [ "$FROM_KEY_SET" -eq 0 ] || usage_error "duplicate --from-key-id option"
            FROM_KEY_ID=${1#*=}
            FROM_KEY_SET=1
            shift
            ;;
        --to-key-id)
            need_value "$1" "$#"
            [ "$TO_KEY_SET" -eq 0 ] || usage_error "duplicate --to-key-id option"
            TO_KEY_ID=$2
            TO_KEY_SET=1
            shift 2
            ;;
        --to-key-id=*)
            [ "$TO_KEY_SET" -eq 0 ] || usage_error "duplicate --to-key-id option"
            TO_KEY_ID=${1#*=}
            TO_KEY_SET=1
            shift
            ;;
        --mac-from-id)
            need_value "$1" "$#"
            [ "$MAC_FROM_SET" -eq 0 ] || usage_error "duplicate --mac-from-id option"
            MAC_FROM_ID=$2
            MAC_FROM_SET=1
            shift 2
            ;;
        --mac-from-id=*)
            [ "$MAC_FROM_SET" -eq 0 ] || usage_error "duplicate --mac-from-id option"
            MAC_FROM_ID=${1#*=}
            MAC_FROM_SET=1
            shift
            ;;
        --mac-to-id)
            need_value "$1" "$#"
            [ "$MAC_TO_SET" -eq 0 ] || usage_error "duplicate --mac-to-id option"
            MAC_TO_ID=$2
            MAC_TO_SET=1
            shift 2
            ;;
        --mac-to-id=*)
            [ "$MAC_TO_SET" -eq 0 ] || usage_error "duplicate --mac-to-id option"
            MAC_TO_ID=${1#*=}
            MAC_TO_SET=1
            shift
            ;;
        --key-id)
            need_value "$1" "$#"
            [ "$RETIRE_KEY_SET" -eq 0 ] || usage_error "duplicate --key-id option"
            RETIRE_KEY_ID=$2
            RETIRE_KEY_SET=1
            shift 2
            ;;
        --key-id=*)
            [ "$RETIRE_KEY_SET" -eq 0 ] || usage_error "duplicate --key-id option"
            RETIRE_KEY_ID=${1#*=}
            RETIRE_KEY_SET=1
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --confirm-rotation)
            CONFIRM_ROTATION=1
            shift
            ;;
        --confirm-retire)
            CONFIRM_RETIRE=1
            shift
            ;;
        --dry-run)
            DRY_RUN_FLAG=1
            shift
            ;;
        --check)
            CHECK_FLAG=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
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

if [ "$KEYRING_SET" -ne 1 ] || [ -z "$KEYRING_FILE" ]; then
    usage_error "--keyring FILE is required"
fi
if [ "$APPLY" -eq 1 ] && [ "$DRY_RUN_FLAG" -eq 1 ]; then
    usage_error "--apply is incompatible with --dry-run"
fi
if [ "$APPLY" -eq 1 ] && [ "$CHECK_FLAG" -eq 1 ]; then
    usage_error "--apply is incompatible with --check"
fi
if [ "$DRY_RUN_FLAG" -eq 1 ] && [ "$CHECK_FLAG" -eq 1 ]; then
    usage_error "--dry-run and --check are mutually exclusive"
fi
if [ "$MODE" = "rekey-logical" ]; then
    if [ "$LOGICAL_DIR_COUNT" -lt 1 ] || [ "$FROM_KEY_SET" -ne 1 ] || [ "$TO_KEY_SET" -ne 1 ]; then
        usage_error "rekey-logical requires --logical-dir DIR, --from-key-id ID and --to-key-id ID"
    fi
    if [ -z "$FROM_KEY_ID" ] || [ -z "$TO_KEY_ID" ]; then
        usage_error "--from-key-id/--to-key-id require non-empty values"
    fi
    if ! is_valid_key_id "$FROM_KEY_ID"; then
        usage_error "invalid --from-key-id '$FROM_KEY_ID'"
    fi
    if ! is_valid_key_id "$TO_KEY_ID"; then
        usage_error "invalid --to-key-id '$TO_KEY_ID'"
    fi
    if [ "$FROM_KEY_ID" = "$TO_KEY_ID" ]; then
        usage_error "--from-key-id and --to-key-id must differ"
    fi
    if [ "$MAC_FROM_SET" -ne "$MAC_TO_SET" ]; then
        usage_error "--mac-from-id and --mac-to-id must be supplied together"
    fi
    if [ "$MAC_FROM_SET" -eq 1 ]; then
        if ! is_valid_key_id "$MAC_FROM_ID"; then usage_error "invalid --mac-from-id '$MAC_FROM_ID'"; fi
        if ! is_valid_key_id "$MAC_TO_ID"; then usage_error "invalid --mac-to-id '$MAC_TO_ID'"; fi
    fi
    if [ "$CONFIRM_RETIRE" -eq 1 ] || [ "$RETIRE_KEY_SET" -eq 1 ]; then
        usage_error "--key-id/--confirm-retire are not valid with rekey-logical"
    fi
    if [ "$APPLY" -eq 1 ] && [ "$CONFIRM_ROTATION" -ne 1 ]; then
        usage_error "--apply requires --confirm-rotation (explicit destructive guard; no mutation performed)"
    fi
    if [ "$APPLY" -ne 1 ] && [ "$CONFIRM_ROTATION" -eq 1 ]; then
        usage_error "--confirm-rotation requires --apply"
    fi
    # Reject other store types early.
    if [ "$BASE_DIR_COUNT" -gt 0 ] || [ "$WAL_DIR_COUNT" -gt 0 ] || [ "$OFFSITE_DIR_COUNT" -gt 0 ]; then
        usage_error "rekey-logical only accepts --logical-dir"
    fi
elif [ "$MODE" = "retire" ]; then
    if [ "$RETIRE_KEY_SET" -ne 1 ] || [ -z "$RETIRE_KEY_ID" ]; then
        usage_error "retire requires --key-id ID"
    fi
    if ! is_valid_key_id "$RETIRE_KEY_ID"; then
        usage_error "invalid --key-id '$RETIRE_KEY_ID'"
    fi
    if [ "$FROM_KEY_SET" -eq 1 ] || [ "$TO_KEY_SET" -eq 1 ] || [ "$MAC_FROM_SET" -eq 1 ] || [ "$MAC_TO_SET" -eq 1 ] || [ "$CONFIRM_ROTATION" -eq 1 ]; then
        usage_error "--from-key-id/--to-key-id/--mac-*/--confirm-rotation are not valid with retire"
    fi
    if [ "$APPLY" -eq 1 ] && [ "$CONFIRM_RETIRE" -ne 1 ]; then
        usage_error "--apply requires --confirm-retire (explicit destructive guard; no mutation performed)"
    fi
    if [ "$APPLY" -ne 1 ] && [ "$CONFIRM_RETIRE" -eq 1 ]; then
        usage_error "--confirm-retire requires --apply"
    fi
else
    if [ "$APPLY" -eq 1 ] || [ "$CONFIRM_ROTATION" -eq 1 ] || [ "$CONFIRM_RETIRE" -eq 1 ] || [ "$FROM_KEY_SET" -eq 1 ] || [ "$TO_KEY_SET" -eq 1 ] || [ "$MAC_FROM_SET" -eq 1 ] || [ "$MAC_TO_SET" -eq 1 ] || [ "$RETIRE_KEY_SET" -eq 1 ]; then
        usage_error "destructive/key-selection options are not valid with mode '$MODE'"
    fi
    if [ "$MODE" = "check" ] && { [ "$LOGICAL_DIR_COUNT" -gt 0 ] || [ "$BASE_DIR_COUNT" -gt 0 ] || [ "$WAL_DIR_COUNT" -gt 0 ] || [ "$OFFSITE_DIR_COUNT" -gt 0 ] || [ "$REPORT_SET" -eq 1 ]; }; then
        usage_error "check only accepts --keyring FILE"
    fi
fi
if [ "$MODE" = "verify-all" ] && { [ "$LOGICAL_DIR_COUNT" -eq 0 ] && [ "$BASE_DIR_COUNT" -eq 0 ] && [ "$WAL_DIR_COUNT" -eq 0 ] && [ "$OFFSITE_DIR_COUNT" -eq 0 ]; }; then
    usage_error "verify-all requires at least one store directory option"
fi
if [ "$MODE" = "retire" ] && [ "$APPLY" -eq 1 ] && [ "$REPORT_SET" -eq 1 ] && [ -L "$REPORT_JSON" ]; then
    usage_error "--report-json must not be a symlink: $REPORT_JSON"
fi
STORE_COUNT=$((LOGICAL_DIR_COUNT + BASE_DIR_COUNT + WAL_DIR_COUNT + OFFSITE_DIR_COUNT))

# Resolve/validate directory options before doing anything destructive.
i=0
while [ "$i" -lt "$LOGICAL_DIR_COUNT" ]; do
    LOGICAL_DIRS[$i]=$(resolve_existing_dir "${LOGICAL_DIRS[$i]}" "logical")
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$BASE_DIR_COUNT" ]; do
    BASE_DIRS[$i]=$(resolve_existing_dir "${BASE_DIRS[$i]}" "basebackup")
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$WAL_DIR_COUNT" ]; do
    WAL_DIRS[$i]=$(resolve_existing_dir "${WAL_DIRS[$i]}" "WAL archive")
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$OFFSITE_DIR_COUNT" ]; do
    OFFSITE_DIRS[$i]=$(resolve_existing_dir "${OFFSITE_DIRS[$i]}" "offsite")
    i=$((i + 1))
done

case "$MODE" in
    check)
        load_keyring "$KEYRING_FILE"
        info "CHECK_OK keyring_schema=$KEYRING_SCHEMA keyring=$KEYRING_FILE keys=$KR_COUNT active=$(active_key_total) retiring=$(retiring_key_total) retired=$(retired_key_total) (schema/refs validated; no commands executed, no files written)"
        exit 0
        ;;
    status)
        cmd_status
        exit 0
        ;;
    verify-all)
        if cmd_verify_all; then
            exit 0
        fi
        exit 1
        ;;
    rekey-logical)
        if cmd_rekey_logical; then
            exit 0
        fi
        exit 1
        ;;
    retire)
        if cmd_retire; then
            exit 0
        fi
        exit 1
        ;;
esac
