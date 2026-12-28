#!/usr/bin/env bash
# Rewrap the data-encryption key (DEK) in a kms-envelope backup .meta file
# without rewriting the ciphertext payload. Ciphertext and .sha256 are
# unchanged; only kms_key_id and wrapped_dek are replaced atomically.
#
# Contract for operator KMS commands (executed intentionally via /bin/sh -c):
#   unwrap: wrapped key bytes on stdin  -> raw 32-byte DEK on stdout, exit 0
#   wrap:   raw 32-byte DEK on stdin   -> wrapped key bytes (1..16384) on
#           stdout, exit 0
#   Environment KMS_KEY_ID is set to the metadata key id (unwrap) or the new
#   key id (wrap). stderr is captured and never printed. DEK material is never
#   placed in argv, environment values, logs, or persistent files.
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
KMS_WRAP_SCHEME=operator-command-v1
MAC_ALG=hmac-sha256
BACKUP_FILE=""
META_FILE=""
OLD_UNWRAP_COMMAND=""
NEW_WRAP_COMMAND=""
NEW_KEY_ID=""
MAC_KEY_FILE=${BACKUP_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${BACKUP_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${BACKUP_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${BACKUP_MAC_KEY_ID:-}
MAC_KEY_ID_ARG_SET=0
NEW_MAC_KEY_FILE=""
NEW_MAC_KMS_UNWRAP_COMMAND=""
NEW_MAC_KMS_ENVELOPE_FILE=""
NEW_MAC_KEY_ID_OPT=""
NEW_MAC_ARG_SET=0
NEW_MAC_KEY_ID_ARG_SET=0
META_MAC_KEY_SOURCE=""
META_MAC_KEY_ID=""
TARGET_MAC_KEY_SOURCE=""
TARGET_MAC_KEY_ID=""
TARGET_MAC_KEY_PATH=""
FORCE_READONLY=0
DRY_RUN=0
KMS_TMP_DIR=""
TMP_META=""

usage() {
    cat <<'EOF'
Usage: rekey_backup_envelope.sh --backup FILE.dump.enc --old-unwrap-command CMD \
           --new-wrap-command CMD --new-key-id ID [options]
       rekey_backup_envelope.sh --meta FILE.dump.enc.meta --old-unwrap-command CMD \
           --new-wrap-command CMD --new-key-id ID [options]

Atomically rewrap the DEK of a local kms-envelope encrypted backup:
  1. validates .meta format/encryption fields and verifies the ciphertext
     SHA-256 (.sha256 sidecar and metadata) before touching anything;
  2. decodes wrapped_dek from .meta and runs --old-unwrap-command to recover
     the raw 32-byte DEK (stdin wrapped key, stdout DEK, env KMS_KEY_ID from
     metadata kms_key_id); wrong size/failure/command error fails closed;
  3. runs --new-wrap-command with the raw DEK on stdin and env
     KMS_KEY_ID=<new-key-id> to obtain new wrapped key bytes;
  4. validates the existing ciphertext MAC (mac_alg=hmac-sha256,
     ciphertext_mac over ciphertext + metadata) using the unwrapped DEK for
     derived MAC artifacts, or using the independent MAC key for
     mac_key_source=independent artifacts;
  5. writes a new .meta temporary file (0600) with kms_key_id, wrapped_dek,
     and the recomputed ciphertext_mac replaced, fsyncs it, atomically renames
     it over .meta, and fsyncs the directory. Ciphertext and .sha256 are
     unchanged. For independent-MAC artifacts the MAC key/mac_key_id are
     preserved unless --new-mac-key-file/--new-mac-kms-unwrap-command
     explicitly rotates the independent MAC key (derived->independent source
     conversion is refused).

Options:
  --backup FILE           Encrypted backup path (FILE.dump.enc); .meta is
                          FILE.meta. Mutually exclusive with --meta.
  --meta FILE             Metadata path (ends in .meta); backup is the same path
                          without the .meta suffix.
  --old-unwrap-command CMD
                          Operator unwrap command for the existing key id
                          (required unless --meta/--backup validation fails).
  --new-wrap-command CMD  Operator wrap command for the new key.
  --new-key-id ID         New KMS key identifier [A-Za-z0-9._:@-]+.
  --mac-key-file FILE     Independent MAC key file for artifacts with
                          mac_key_source=independent (raw >=32 bytes, regular
                          non-symlink, owner-only mode such as 0600; or
                          BACKUP_MAC_KEY_FILE). Supplying an independent key for
                          a derived artifact or omitting it for an independent
                          artifact fails closed; key bytes never enter argv/logs.
  --mac-kms-unwrap-command CMD
                          Operator KMS/HSM unwrap hook for the existing
                          independent MAC key (or BACKUP_MAC_KMS_UNWRAP_COMMAND);
                          optional envelope bytes on stdin, raw >=32-byte key on
                          stdout, env MAC_KEY_ID set, stderr suppressed; output
                          kept only in a private 0600 temp file.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes for the MAC key unwrap hook.
  --mac-key-id ID         Optional expected/recorded MAC key identifier
                          [A-Za-z0-9._:@-]+ (or BACKUP_MAC_KEY_ID); must match
                          metadata mac_key_id for independent artifacts.
  --new-mac-key-file FILE Rotate an existing independent MAC key during rekey
                          (only allowed when metadata mac_key_source=independent;
                          derived->independent source change is refused). The new
                          MAC key id is --new-mac-key-id or its fingerprint.
  --new-mac-kms-unwrap-command CMD / --new-mac-kms-envelope-file FILE
                          Rotate the independent MAC key via an operator KMS/HSM
                          unwrap hook (same contract as above).
  --new-mac-key-id ID     Optional new MAC key identifier for rotation.
  --force-readonly        Allow replacing a .meta file with no write bits.
                          By default a read-only .meta is refused. The resulting
                          .meta is still mode 0600.
  --dry-run, --check      Validate arguments, metadata, checksum, immutable
                          manifest conflict and read-only policy; do not run KMS
                          commands or modify files.
  -h, --help              Show this help.

Safety:
  - Refuses if an immutable-manifest.tsv in the same directory records this
    backup; rekey the local copy before immutable offsite publication, or
    rotate at the KMS key layer for immutable copies.
  - Does not modify offsite-manifest.tsv, immutable-manifest.tsv, .sha256 or
    the ciphertext; plaintext is never decrypted or written.
  - Refuses symlinked/missing files and any wrapped output outside 1..16384
    bytes (unwrap output must be exactly 32 bytes). Temp files are 0600 in a
    private 0700 directory and removed on failure.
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
    if [ -n "${TMP_META:-}" ] && [ -e "$TMP_META" ]; then
        rm -f -- "$TMP_META"
    fi
    if [ -n "${KMS_TMP_DIR:-}" ] && [ -d "$KMS_TMP_DIR" ]; then
        rm -rf -- "$KMS_TMP_DIR"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    exit "$status"
}

trap cleanup EXIT INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --backup)
            need_value "$1" "$#"
            BACKUP_FILE=$2
            shift 2
            ;;
        --backup=*)
            BACKUP_FILE=${1#*=}
            shift
            ;;
        --meta)
            need_value "$1" "$#"
            META_FILE=$2
            shift 2
            ;;
        --meta=*)
            META_FILE=${1#*=}
            shift
            ;;
        --old-unwrap-command)
            need_value "$1" "$#"
            OLD_UNWRAP_COMMAND=$2
            shift 2
            ;;
        --old-unwrap-command=*)
            OLD_UNWRAP_COMMAND=${1#*=}
            shift
            ;;
        --new-wrap-command)
            need_value "$1" "$#"
            NEW_WRAP_COMMAND=$2
            shift 2
            ;;
        --new-wrap-command=*)
            NEW_WRAP_COMMAND=${1#*=}
            shift
            ;;
        --new-key-id)
            need_value "$1" "$#"
            NEW_KEY_ID=$2
            shift 2
            ;;
        --new-key-id=*)
            NEW_KEY_ID=${1#*=}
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
        --new-mac-key-file)
            need_value "$1" "$#"
            NEW_MAC_KEY_FILE=$2
            NEW_MAC_ARG_SET=1
            shift 2
            ;;
        --new-mac-key-file=*)
            NEW_MAC_KEY_FILE=${1#*=}
            NEW_MAC_ARG_SET=1
            shift
            ;;
        --new-mac-kms-unwrap-command)
            need_value "$1" "$#"
            NEW_MAC_KMS_UNWRAP_COMMAND=$2
            NEW_MAC_ARG_SET=1
            shift 2
            ;;
        --new-mac-kms-unwrap-command=*)
            NEW_MAC_KMS_UNWRAP_COMMAND=${1#*=}
            NEW_MAC_ARG_SET=1
            shift
            ;;
        --new-mac-kms-envelope-file)
            need_value "$1" "$#"
            NEW_MAC_KMS_ENVELOPE_FILE=$2
            NEW_MAC_ARG_SET=1
            shift 2
            ;;
        --new-mac-kms-envelope-file=*)
            NEW_MAC_KMS_ENVELOPE_FILE=${1#*=}
            NEW_MAC_ARG_SET=1
            shift
            ;;
        --new-mac-key-id)
            need_value "$1" "$#"
            NEW_MAC_KEY_ID_OPT=$2
            NEW_MAC_KEY_ID_ARG_SET=1
            shift 2
            ;;
        --new-mac-key-id=*)
            NEW_MAC_KEY_ID_OPT=${1#*=}
            NEW_MAC_KEY_ID_ARG_SET=1
            shift
            ;;
        --force-readonly)
            FORCE_READONLY=1
            shift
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

if [ -z "$BACKUP_FILE" ] && [ -z "$META_FILE" ]; then
    usage_error "one of --backup FILE.dump.enc or --meta FILE.dump.enc.meta is required"
fi
if [ -n "$BACKUP_FILE" ] && [ -n "$META_FILE" ]; then
    usage_error "--backup and --meta are mutually exclusive"
fi
if [ -n "$META_FILE" ]; then
    case "$META_FILE" in
        *.meta) ;;
        *) usage_error "--meta path must end in .meta: $META_FILE" ;;
    esac
    BACKUP_FILE=${META_FILE%.meta}
    META_FILE="${BACKUP_FILE}.meta"
else
    case "$BACKUP_FILE" in
        *.dump.enc) ;;
        *) usage_error "--backup path must end in .dump.enc: $BACKUP_FILE" ;;
    esac
    META_FILE="${BACKUP_FILE}.meta"
fi
if [ -z "$OLD_UNWRAP_COMMAND" ] && [ "$DRY_RUN" -eq 0 ]; then
    usage_error "--old-unwrap-command CMD is required"
fi
if [ -z "$NEW_WRAP_COMMAND" ] && [ "$DRY_RUN" -eq 0 ]; then
    usage_error "--new-wrap-command CMD is required"
fi
if [ -z "$NEW_KEY_ID" ] && [ "$DRY_RUN" -eq 0 ]; then
    usage_error "--new-key-id ID is required"
fi
if [ -n "$NEW_KEY_ID" ]; then
    case "$NEW_KEY_ID" in
        ''|*[!A-Za-z0-9._:@-]*)
            usage_error "--new-key-id must be a non-empty identifier [A-Za-z0-9._:@-]+"
            ;;
    esac
    if [ "${#NEW_KEY_ID}" -gt 256 ]; then
        usage_error "--new-key-id is too long (max 256 characters)"
    fi
fi
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi
if [ -n "$NEW_MAC_KEY_FILE" ] && [ -n "$NEW_MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--new-mac-key-file and --new-mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$NEW_MAC_KMS_ENVELOPE_FILE" ] && [ -z "$NEW_MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--new-mac-kms-envelope-file requires --new-mac-kms-unwrap-command"
fi
if [ "$NEW_MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$NEW_MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$NEW_MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
    if [ "$NEW_MAC_ARG_SET" -ne 1 ]; then
        usage_error "--new-mac-key-id requires --new-mac-key-file or --new-mac-kms-unwrap-command"
    fi
fi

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
    case "$mode" in ''|*[!0-7]*) return 0 ;; esac
    num=$((8#$mode))
    [ $((num & 8#222)) -ne 0 ]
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

run_kms_command() {
    local label=$1 cmd=$2 key_id=$3 infile=$4 outfile=$5 stderr_file rc
    stderr_file="$KMS_TMP_DIR/${label}.stderr"
    : > "$outfile" || return 1
    chmod 600 "$outfile" 2>/dev/null || true
    set +e
    ( ulimit -f 128 2>/dev/null || true; KMS_KEY_ID="$key_id" /bin/sh -c "$cmd" ) \
        < "$infile" > "$outfile" 2> "$stderr_file"
    rc=$?
    set -e
    rm -f -- "$stderr_file"
    return "$rc"
}

if [ -L "$BACKUP_FILE" ]; then
    die "backup path is a symlink: $BACKUP_FILE"
fi
if [ ! -f "$BACKUP_FILE" ] || [ ! -r "$BACKUP_FILE" ] || [ ! -s "$BACKUP_FILE" ]; then
    die "backup file is missing, empty, or not readable: $BACKUP_FILE"
fi
if [ -L "$META_FILE" ]; then
    die "metadata path is a symlink: $META_FILE"
fi
if [ ! -f "$META_FILE" ] || [ ! -r "$META_FILE" ]; then
    die "metadata file is missing or not readable: $META_FILE"
fi
if [ ! -s "$META_FILE" ]; then
    die "metadata file is empty: $META_FILE"
fi
META_DIR=$(cd "$(dirname "$META_FILE")" && pwd -P) || die "cannot resolve metadata directory"
BACKUP_BASENAME=$(basename "$BACKUP_FILE")

if [ -e "$META_DIR/immutable-manifest.tsv" ] || [ -L "$META_DIR/immutable-manifest.tsv" ]; then
    IMMUTABLE_MANIFEST="$META_DIR/immutable-manifest.tsv"
    if [ -L "$IMMUTABLE_MANIFEST" ] || [ ! -f "$IMMUTABLE_MANIFEST" ]; then
        die "immutable-manifest.tsv is not a regular file: $IMMUTABLE_MANIFEST"
    fi
    if awk -F '\t' -v b="$BACKUP_BASENAME" '!/^#/ && $2 == b { found=1 } END { exit !found }' "$IMMUTABLE_MANIFEST"; then
        die "refusing to rekey backup recorded in immutable-manifest.tsv; rotate the local copy before immutable offsite publication: $BACKUP_BASENAME"
    fi
fi

META_MODE=$(file_mode "$META_FILE") || die "cannot stat metadata file: $META_FILE"
if ! mode_has_write_bits "$META_MODE" && [ "$FORCE_READONLY" -ne 1 ]; then
    die "target metadata is read-only (mode $META_MODE): $META_FILE; pass --force-readonly to replace it"
fi
if [ ! -w "$META_DIR" ]; then
    die "metadata directory is not writable: $META_DIR"
fi

# Validate metadata fields and ciphertext integrity.
META_FMT=$(sed -n 's/^format=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_BACKUP=$(sed -n 's/^backup_file=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_ENC=$(sed -n 's/^encryption=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_CIPHER=$(sed -n 's/^cipher=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_KDF=$(sed -n 's/^kdf=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_ITER=$(sed -n 's/^kdf_iter=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_DIGEST=$(sed -n 's/^kdf_digest=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_SCHEME=$(sed -n 's/^kms_wrap_scheme=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_KEY_ID=$(sed -n 's/^kms_key_id=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_WRAPPED=$(sed -n 's/^wrapped_dek=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_SHA=$(sed -n 's/^sha256=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_BYTES=$(sed -n 's/^dump_bytes=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_MAC_ALG=$(sed -n 's/^mac_alg=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_CIPHERTEXT_MAC=$(sed -n 's/^ciphertext_mac=//p' "$META_FILE" | head -n 1 | tr -d '\r')
META_MAC_KEY_SOURCE_COUNT=$(grep -c '^mac_key_source=' "$META_FILE" || true)
META_MAC_KEY_ID_COUNT=$(grep -c '^mac_key_id=' "$META_FILE" || true)
if [ "$META_MAC_KEY_SOURCE_COUNT" -eq 0 ] && [ "$META_MAC_KEY_ID_COUNT" -eq 0 ]; then
    META_MAC_KEY_SOURCE=derived
    META_MAC_KEY_ID=none
elif [ "$META_MAC_KEY_SOURCE_COUNT" -eq 1 ] && [ "$META_MAC_KEY_ID_COUNT" -eq 1 ]; then
    META_MAC_KEY_SOURCE=$(sed -n 's/^mac_key_source=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_MAC_KEY_ID=$(sed -n 's/^mac_key_id=//p' "$META_FILE" | head -n 1 | tr -d '\r')
else
    die "metadata must contain mac_key_source and mac_key_id together or neither (source=$META_MAC_KEY_SOURCE_COUNT id=$META_MAC_KEY_ID_COUNT): $META_FILE"
fi
mac_key_validate_meta "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID" || die "$MAC_KEY_ERROR: $META_FILE"
META_MAC_KEY_SOURCE=$MAC_KEY_META_SOURCE
META_MAC_KEY_ID=$MAC_KEY_META_ID

if [ "$META_FMT" != "pgrust-backup-metadata-v1" ]; then
    die "unsupported metadata format '$META_FMT' in $META_FILE"
fi
if [ "$META_BACKUP" != "$BACKUP_BASENAME" ]; then
    die "metadata backup_file '$META_BACKUP' does not match backup '$BACKUP_BASENAME'"
fi
if [ "$META_ENC" != "kms-envelope" ]; then
    die "metadata encryption is '$META_ENC' (expected kms-envelope); only kms-envelope backups can be rekeyed: $META_FILE"
fi
if [ "$META_CIPHER" != "aes-256-cbc" ] || [ "$META_KDF" != "pbkdf2" ] || [ "$META_ITER" != "200000" ] || [ "$META_DIGEST" != "sha256" ]; then
    die "unsupported cipher/kdf fields in metadata: $META_FILE"
fi
if [ "$META_SCHEME" != "$KMS_WRAP_SCHEME" ]; then
    die "unsupported kms_wrap_scheme '$META_SCHEME' in $META_FILE (expected $KMS_WRAP_SCHEME)"
fi
case "$META_KEY_ID" in
    ''|*[!A-Za-z0-9._:@-]*)
        die "missing or invalid kms_key_id in metadata: $META_FILE"
        ;;
esac
case "$META_WRAPPED" in
    ''|*[!A-Za-z0-9+/=]*)
        die "missing or invalid wrapped_dek in metadata: $META_FILE"
        ;;
esac
if [ "${#META_WRAPPED}" -gt 32768 ]; then
    die "wrapped_dek in metadata is too large: $META_FILE"
fi
for field in kms_key_id wrapped_dek mac_alg ciphertext_mac; do
    field_count=$(grep -c "^${field}=" "$META_FILE" || true)
    if [ "$field_count" -ne 1 ]; then
        die "metadata must contain exactly one ${field}= line (found $field_count): $META_FILE"
    fi
done
if [ "$META_MAC_ALG" != "$MAC_ALG" ]; then
    die "unsupported or missing mac_alg '$META_MAC_ALG' in metadata (expected $MAC_ALG): $META_FILE"
fi
if ! is_mac_hex "$META_CIPHERTEXT_MAC"; then
    die "missing or invalid ciphertext_mac in metadata (expected 64 hex): $META_FILE"
fi
META_CIPHERTEXT_MAC=$(printf '%s' "$META_CIPHERTEXT_MAC" | tr 'A-F' 'a-f')
BACKUP_SHA=$(sha256_file "$BACKUP_FILE") || die "failed to hash backup file"
BACKUP_SHA=$(printf '%s' "$BACKUP_SHA" | tr 'A-F' 'a-f')
META_SHA_LC=$(printf '%s' "$META_SHA" | tr 'A-F' 'a-f')
if [ "$META_SHA_LC" != "$BACKUP_SHA" ]; then
    die "metadata sha256 does not match ciphertext: $META_FILE"
fi
BACKUP_BYTES=$(wc -c < "$BACKUP_FILE" | tr -d ' ')
if [ "$META_BYTES" != "$BACKUP_BYTES" ]; then
    die "metadata dump_bytes ($META_BYTES) does not match ciphertext size ($BACKUP_BYTES)"
fi
SHA_SIDECAR="${BACKUP_FILE}.sha256"
if [ -L "$SHA_SIDECAR" ] || [ ! -f "$SHA_SIDECAR" ] || [ ! -r "$SHA_SIDECAR" ]; then
    die "checksum sidecar is missing or not a regular readable file: $SHA_SIDECAR"
fi
SIDE_LINE=$(awk 'NR == 1 { print; exit }' "$SHA_SIDECAR")
if [[ ! "$SIDE_LINE" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
    die "invalid checksum sidecar format: $SHA_SIDECAR"
fi
SIDE_SHA=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f')
if [ "${BASH_REMATCH[2]}" != "$BACKUP_BASENAME" ] || [ "$SIDE_SHA" != "$BACKUP_SHA" ]; then
    die "checksum sidecar does not match ciphertext: $SHA_SIDECAR"
fi

if [ "$NEW_MAC_ARG_SET" -eq 1 ] && [ "$META_MAC_KEY_SOURCE" != independent ]; then
    die "refusing to change MAC key source during rekey (metadata mac_key_source=$META_MAC_KEY_SOURCE -> independent); create a new authenticated backup or re-encrypt explicitly: $META_FILE"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$META_MAC_KEY_SOURCE" = independent ]; then
        if [ -n "$MAC_KEY_FILE" ]; then
            mac_key_resolve_verify "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID" \
                "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
                || die "$MAC_KEY_ERROR: $META_FILE"
        elif [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            if [ -n "$MAC_KEY_ID_OPT" ] && [ "$MAC_KEY_ID_OPT" != "$META_MAC_KEY_ID" ]; then
                die "MAC key id mismatch: supplied '$MAC_KEY_ID_OPT' does not match metadata mac_key_id '$META_MAC_KEY_ID': $META_FILE"
            fi
        else
            die "artifact requires an independent MAC key (mac_key_source=independent, mac_key_id=$META_MAC_KEY_ID) but no MAC key is configured (--mac-key-file FILE or --mac-kms-unwrap-command CMD): $META_FILE"
        fi
    else
        mac_key_resolve_verify "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID" \
            "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
            || die "$MAC_KEY_ERROR: $META_FILE"
    fi
    TARGET_MAC_KEY_SOURCE=$META_MAC_KEY_SOURCE
    TARGET_MAC_KEY_ID=$META_MAC_KEY_ID
    if [ "$NEW_MAC_ARG_SET" -eq 1 ]; then
        if [ -n "$NEW_MAC_KEY_FILE" ]; then
            mac_key_resolve_create "$NEW_MAC_KEY_FILE" "" "" "$NEW_MAC_KEY_ID_OPT" \
                || die "$MAC_KEY_ERROR: $NEW_MAC_KEY_FILE"
            TARGET_MAC_KEY_ID=$MAC_KEY_RESOLVED_ID
        elif [ -n "$NEW_MAC_KEY_ID_OPT" ]; then
            TARGET_MAC_KEY_ID=$NEW_MAC_KEY_ID_OPT
        else
            TARGET_MAC_KEY_ID="<computed-on-unwrap>"
        fi
    fi
    info "dry-run: validation OK backup=$BACKUP_FILE old_kms_key_id=$META_KEY_ID new_kms_key_id=${NEW_KEY_ID:-<unchanged>} ciphertext_sha256=$BACKUP_SHA mac_alg=$META_MAC_ALG mac_key_source=$META_MAC_KEY_SOURCE mac_key_id=$META_MAC_KEY_ID target_mac_key_source=$TARGET_MAC_KEY_SOURCE target_mac_key_id=$TARGET_MAC_KEY_ID (no KMS command run, no files modified)"
    exit 0
fi

if ! command -v openssl >/dev/null 2>&1; then
    die "openssl is required for base64 decoding/encoding"
fi
OPENSSL_BIN=${OPENSSL_BIN:-$(command -v openssl)}

KMS_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-rekey-kms.XXXXXX") \
    || die "cannot create private KMS temporary directory"
chmod 700 "$KMS_TMP_DIR" || die "cannot secure private KMS temporary directory"

WRAPPED_OLD="$KMS_TMP_DIR/wrapped-old.bin"
DEK_FILE="$KMS_TMP_DIR/dek.bin"
WRAPPED_NEW="$KMS_TMP_DIR/wrapped-new.bin"
if ! printf '%s' "$META_WRAPPED" | "$OPENSSL_BIN" base64 -d -A > "$WRAPPED_OLD" 2>/dev/null; then
    die "failed to decode wrapped_dek from metadata: $META_FILE"
fi
chmod 600 "$WRAPPED_OLD" 2>/dev/null || true
OLD_WRAPPED_BYTES=$(wc -c < "$WRAPPED_OLD" | tr -d ' ')
if [ -z "$OLD_WRAPPED_BYTES" ] || [ "$OLD_WRAPPED_BYTES" -lt 1 ] || [ "$OLD_WRAPPED_BYTES" -gt 16384 ]; then
    die "invalid wrapped_dek size '$OLD_WRAPPED_BYTES' in metadata: $META_FILE"
fi
if ! run_kms_command unwrap "$OLD_UNWRAP_COMMAND" "$META_KEY_ID" "$WRAPPED_OLD" "$DEK_FILE"; then
    die "old kms unwrap command failed (key_id=$META_KEY_ID); metadata unchanged"
fi
DEK_BYTES=$(wc -c < "$DEK_FILE" | tr -d ' ')
if [ "$DEK_BYTES" != 32 ]; then
    die "old kms unwrap command returned $DEK_BYTES bytes (expected exactly 32); metadata unchanged"
fi
resolve_hmac_helper
mac_key_resolve_verify "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID" \
    "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
    || die "$MAC_KEY_ERROR: $META_FILE; metadata unchanged"
OLD_MAC_SOURCE=$MAC_KEY_RESOLVED_SOURCE
OLD_MAC_ID=$MAC_KEY_RESOLVED_ID
OLD_MAC_PATH=$MAC_KEY_RESOLVED_PATH
if [ "$OLD_MAC_SOURCE" = independent ]; then
    if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$META_FILE" \
        | perl "$HMAC_HELPER" --mac-key-file "$OLD_MAC_PATH" \
            --data "$BACKUP_FILE" --context-file - --check "$META_CIPHERTEXT_MAC" >/dev/null 2>&1; then
        die "ciphertext MAC verification failed (wrong MAC key or tampered ciphertext/metadata); metadata unchanged"
    fi
else
    if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$META_FILE" \
        | perl "$HMAC_HELPER" --key-file "$DEK_FILE" --key-mode raw \
            --data "$BACKUP_FILE" --context-file - --check "$META_CIPHERTEXT_MAC" >/dev/null 2>&1; then
        die "ciphertext MAC verification failed (wrong unwrap key or tampered ciphertext/metadata); metadata unchanged"
    fi
fi
TARGET_MAC_KEY_SOURCE=$OLD_MAC_SOURCE
TARGET_MAC_KEY_ID=$OLD_MAC_ID
TARGET_MAC_KEY_PATH=$OLD_MAC_PATH
if [ "$NEW_MAC_ARG_SET" -eq 1 ]; then
    mac_key_resolve_create "$NEW_MAC_KEY_FILE" "$NEW_MAC_KMS_UNWRAP_COMMAND" \
        "$NEW_MAC_KMS_ENVELOPE_FILE" "$NEW_MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR; metadata unchanged"
    TARGET_MAC_KEY_SOURCE=$MAC_KEY_RESOLVED_SOURCE
    TARGET_MAC_KEY_ID=$MAC_KEY_RESOLVED_ID
    TARGET_MAC_KEY_PATH=$MAC_KEY_RESOLVED_PATH
fi
if ! run_kms_command wrap "$NEW_WRAP_COMMAND" "$NEW_KEY_ID" "$DEK_FILE" "$WRAPPED_NEW"; then
    die "new kms wrap command failed (key_id=$NEW_KEY_ID); metadata unchanged"
fi
NEW_WRAPPED_BYTES=$(wc -c < "$WRAPPED_NEW" | tr -d ' ')
if [ -z "$NEW_WRAPPED_BYTES" ] || [ "$NEW_WRAPPED_BYTES" -lt 1 ] || [ "$NEW_WRAPPED_BYTES" -gt 16384 ]; then
    die "new kms wrap command returned invalid wrapped-key size '$NEW_WRAPPED_BYTES' bytes (expected 1..16384); metadata unchanged"
fi
NEW_WRAPPED_B64=$("$OPENSSL_BIN" base64 -A -in "$WRAPPED_NEW" 2>/dev/null) \
    || die "failed to base64-encode new wrapped key; metadata unchanged"
case "$NEW_WRAPPED_B64" in
    ''|*[!A-Za-z0-9+/=]*) die "new wrapped key base64 encoding failed; metadata unchanged" ;;
esac

rekeyed_meta_body() {
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            kms_key_id=*)
                printf 'kms_key_id=%s\n' "$NEW_KEY_ID"
                ;;
            wrapped_dek=*)
                printf 'wrapped_dek=%s\n' "$NEW_WRAPPED_B64"
                ;;
            mac_alg=*|ciphertext_mac=*)
                ;;
            mac_key_source=*)
                printf 'mac_key_source=%s\n' "$TARGET_MAC_KEY_SOURCE"
                ;;
            mac_key_id=*)
                printf 'mac_key_id=%s\n' "$TARGET_MAC_KEY_ID"
                ;;
            *)
                printf '%s\n' "$line"
                ;;
        esac
    done < "$META_FILE"
}
if [ "$TARGET_MAC_KEY_SOURCE" = independent ]; then
    NEW_MAC=$(rekeyed_meta_body | perl "$HMAC_HELPER" --mac-key-file "$TARGET_MAC_KEY_PATH" \
        --data "$BACKUP_FILE" --context-file -) \
        || die "failed to recompute ciphertext MAC for rekeyed metadata; metadata unchanged"
else
    NEW_MAC=$(rekeyed_meta_body | perl "$HMAC_HELPER" --key-file "$DEK_FILE" --key-mode raw \
        --data "$BACKUP_FILE" --context-file -) \
        || die "failed to recompute ciphertext MAC for rekeyed metadata; metadata unchanged"
fi
if ! is_mac_hex "$NEW_MAC"; then
    die "invalid recomputed ciphertext MAC for rekeyed metadata; metadata unchanged"
fi
TMP_META=$(mktemp "${META_FILE}.new.XXXXXX") || die "cannot create temporary metadata file in $META_DIR"
chmod 600 "$TMP_META" || die "cannot secure temporary metadata file"
: > "$TMP_META" || die "cannot write temporary metadata file"
{
    rekeyed_meta_body
    printf 'mac_alg=%s\n' "$MAC_ALG"
    printf 'ciphertext_mac=%s\n' "$NEW_MAC"
} > "$TMP_META" || die "failed to write new metadata contents"
NEW_META_KEY=$(sed -n 's/^kms_key_id=//p' "$TMP_META" | head -n 1 | tr -d '\r')
if [ "$NEW_META_KEY" != "$NEW_KEY_ID" ]; then
    die "internal error: new metadata kms_key_id verification failed"
fi
fsync_path "$TMP_META" || die "failed to fsync new metadata file"
if ! mv -f -- "$TMP_META" "$META_FILE"; then
    die "failed to atomically replace metadata file: $META_FILE"
fi
TMP_META=""
fsync_path "$META_DIR" || die "failed to fsync metadata directory after rename"

AFTER_SHA=$(sha256_file "$BACKUP_FILE") || die "failed to re-hash ciphertext after rekey"
if [ "$AFTER_SHA" != "$BACKUP_SHA" ]; then
    die "ciphertext changed unexpectedly during rekey: $BACKUP_FILE"
fi
if [ -n "${KMS_TMP_DIR:-}" ] && [ -d "$KMS_TMP_DIR" ]; then
    rm -rf -- "$KMS_TMP_DIR"
fi
KMS_TMP_DIR=""
info "rekey OK backup=$BACKUP_FILE old_kms_key_id=$META_KEY_ID new_kms_key_id=$NEW_KEY_ID ciphertext_unchanged=yes sha256=$BACKUP_SHA mac_alg=$MAC_ALG mac_key_source=$TARGET_MAC_KEY_SOURCE mac_key_id=$TARGET_MAC_KEY_ID"
exit 0
