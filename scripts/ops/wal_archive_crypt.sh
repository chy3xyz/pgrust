#!/usr/bin/env bash
# Encrypted, immutable-offsite-capable WAL archive for pgrust / PostgreSQL 18.
#
# Subcommands:
#   push    PostgreSQL archive_command: stream-encrypt one completed WAL segment
#           or timeline history file into an archive directory (and optionally
#           a verified, local-immutable offsite directory).
#   fetch   PostgreSQL restore_command: verify and stream-decrypt one archived
#           object to the exact target path expected by recovery.
#   verify  Read-only fail-closed validation of manifests, hashes, sizes,
#           encryption metadata and (optionally) immutable offsite artifacts.
#
# Encryption: OpenSSL AES-256-CBC with salted PBKDF2-HMAC-SHA256 (200000
# iterations) using an operator-supplied passphrase file. A passphrase file is
# mandatory; there is no KMS/HSM hook in this round.
#
# Exit codes: 0 success, 1 runtime/validation failure, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
MANIFEST_NAME=wal-archive-manifest.tsv
IMMUTABLE_MANIFEST_NAME='immutable-manifest.tsv'
MANIFEST_FORMAT=pgrust-wal-archive-manifest-v2
MANIFEST_FORMAT_V3=pgrust-wal-archive-manifest-v3
IMMUTABLE_MANIFEST_FORMAT=pgrust-wal-archive-immutable-manifest-v2
IMMUTABLE_MANIFEST_FORMAT_V3=pgrust-wal-archive-immutable-manifest-v3
MANIFEST_FORMAT_ACTIVE=""
IMMUTABLE_MANIFEST_FORMAT_ACTIVE=""
MAC_ALG=hmac-sha256
ENC_SUFFIX=.enc
ENC_MODE=openssl-aes-256-cbc
KEY_ID=none
ENC_KDF_ITER=200000
ENC_KDF_DIGEST=sha256
RECORD_STATUS=verified

MODE=""
ARCHIVE_DIR=${WAL_ARCHIVE_DIR:-}
MANIFEST_DIR=${WAL_ARCHIVE_MANIFEST_DIR:-}
PASSPHRASE_FILE=${WAL_ARCHIVE_PASSPHRASE_FILE:-}
MAC_KEY_FILE=${WAL_ARCHIVE_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${WAL_ARCHIVE_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${WAL_ARCHIVE_MAC_KEY_ID:-}
MAC_KEY_ID_ARG_SET=0
SOURCE_PATH=""
FILENAME=""
TARGET_PATH=""
OFFSITE_DIR=${WAL_ARCHIVE_OFFSITE_DIR:-}
OFFSITE_IMMUTABLE=0
OFFSITE_CHATTR=0
DRY_RUN=0
OPENSSL_BIN=${OPENSSL_BIN:-}

OUT_DIR=""
MANIFEST_DIR_CANON=""
OFFSITE_OUT_DIR=""
PARTIAL_FILE=""
OFFSITE_PARTIAL_FILE=""
FETCH_PARTIAL_FILE=""
MANIFEST_SEEN_NAMES=""
MANIFEST_COUNT=0
MATCH_FOUND=0
MATCH_STORED=""
MATCH_PSHA=""
MATCH_PBYTES=""
MATCH_CSHA=""
MATCH_CBYTES=""
MATCH_ENC=""
MATCH_KEY=""
MATCH_MAC_ALG=""
MATCH_CMAC=""
MATCH_SOURCE=""
MATCH_MAC_ID=""
MATCH_RECEIVED=""

usage() {
    cat <<'EOF'
Usage:
  wal_archive_crypt.sh push   --archive-dir DIR --passphrase-file FILE \
                              --source PATH --filename NAME \
                              [--manifest-dir DIR] \
                              [--offsite-dir DIR [--offsite-immutable [--offsite-chattr]]]
  wal_archive_crypt.sh fetch  --archive-dir DIR --passphrase-file FILE \
                              --filename NAME --target PATH \
                              [--manifest-dir DIR] [--offsite-dir DIR]
  wal_archive_crypt.sh verify --archive-dir DIR [--manifest-dir DIR] \
                              [--offsite-dir DIR [--offsite-immutable]]
  wal_archive_crypt.sh --verify-archive --archive-dir DIR ...

Common options:
  --check, --dry-run      Validate arguments, tools, manifests, hashes and
                          paths without writing/decrypting.
  -h, --help              Show this help.

push (PostgreSQL archive_command):
  --archive-dir DIR       Durable local WAL archive directory (created if
                          missing, except in --dry-run/--check; must not be a
                          symlink).
  --passphrase-file FILE  File whose first non-empty line is the encryption
                          passphrase (or WAL_ARCHIVE_PASSPHRASE_FILE). Never
                          printed or stored in argv/logs/manifests. Preferred
                          mode 0600 (warns if not).
  --mac-key-file FILE     Optional independent MAC key file (raw >=32 bytes,
                          regular non-symlink, owner-only mode such as 0600;
                          or WAL_ARCHIVE_MAC_KEY_FILE), mutually exclusive with
                          --mac-kms-unwrap-command. When set, manifests use
                          format pgrust-wal-archive-manifest-v3 and append
                          mac_key_source/mac_key_id; default derived-MAC keeps
                          v2 compatibility. Key bytes never enter argv/logs/
                          manifests. Supplying an independent key for a derived
                          manifest record (or vice versa) fails closed.
  --mac-kms-unwrap-command CMD
                          Optional operator KMS/HSM unwrap hook for the
                          independent MAC key (or
                          WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND): optional envelope
                          bytes on stdin, raw >=32-byte key on stdout, env
                          MAC_KEY_ID set, stderr suppressed; output kept only
                          in a private 0600 temp file.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes for the MAC key unwrap hook.
  --mac-key-id ID         Optional MAC key identifier
                          [A-Za-z0-9._:@-]+ (or WAL_ARCHIVE_MAC_KEY_ID) recorded
                          as mac_key_id and exported as MAC_KEY_ID to the hook;
                          when omitted uses fingerprint sha256:<16 hex>.
  --source PATH           WAL file passed by PostgreSQL as %p. Must be a
                          regular, non-empty, non-symlink file. Read directly
                          by OpenSSL; no plaintext temporary file is written.
  --filename NAME         WAL name passed by PostgreSQL as %f. Accepted:
                          completed WAL segment [0-9A-F]{24}, timeline
                          history [0-9A-F]{8}.history, PostgreSQL backup
                          history/label file [0-9A-F]{24}.[0-9A-F]{8}.backup
                          (which PostgreSQL 18 archive_command also invokes for
                          backup history), or pgrust by-reference archived
                          columnar part [0-9A-F]{24}.[0-9A-F]{8}.pgrc (pgrust
                          0.4 archive_command with pgrust.pgrc_archive_parts=on
                          also passes these to archive_command/restore_command).
                          `.partial` and all other names are refused
                          (PostgreSQL retries on failure; partial WAL files are
                          not archived by archive_command).
  --manifest-dir DIR      Directory holding wal-archive-manifest.tsv (default:
                          --archive-dir).
  --offsite-dir DIR       Optional verified replication target directory (must
                          differ from --archive-dir and not be a symlink).
                          Encrypted object is staged, fsynced, SHA-256
                          verified, published without overwrite, and recorded
                          in DIR/wal-archive-manifest.tsv.
  --offsite-immutable     Local immutable-style offsite mode: published object
                          is chmod 0444, directory fsynced, and an append-only
                          DIR/immutable-manifest.tsv (format
                          pgrust-wal-archive-immutable-manifest-v2) is
                          validated/appended; conflicting records and existing
                          differing objects are refused. Never deletes or
                          prunes objects.
  --offsite-chattr        With --offsite-immutable, also attempt `chattr +i`
                          on the published object. Warns honestly if chattr is
                          unavailable/unsupported (object remains mode 0444;
                          manifest stays append-only and is never chattr'd).
  --offsite-prune         Refused (usage error): this script never deletes WAL
                          archive objects.

  Published object name: <filename>.enc. Manifest format:
  `# format=pgrust-wal-archive-manifest-v2` then tab-separated rows:
  received_at_utc, filename, stored_name, plaintext_sha256, plaintext_bytes,
  ciphertext_sha256, ciphertext_bytes, encryption, key_id, status, mac_alg,
  ciphertext_mac. Encrypt-then-MAC HMAC-SHA256 authenticates the ciphertext
  bytes and all other record fields; by default the MAC key is derived from the
  passphrase via HMAC-SHA256 domain separation (v2). With an independent MAC
  key, format pgrust-wal-archive-manifest-v3 and immutable v3 append
  mac_key_source and mac_key_id columns to each record and authenticate them
  with the domain-separated v3 construction. Missing/mismatched MAC/key source
  fails closed.
  Re-pushing the same filename with the same plaintext SHA-256/bytes is
  idempotent (exit 0, no duplicate manifest record or re-encryption); a
  differing existing object/content, symlink, or orphaned object without a
  manifest record fails closed. Returns 0 only after local (and requested
  offsite) artifacts and manifests are fsynced.

fetch (PostgreSQL restore_command):
  --archive-dir DIR       Local WAL archive directory (may be absent when
                          --offsite-dir is supplied).
  --passphrase-file FILE  Decryption passphrase file (or
                          WAL_ARCHIVE_PASSPHRASE_FILE). Wrong passphrase fails
                          closed without publishing the target.
  --filename NAME         Archived WAL filename to fetch.
  --target PATH           Exact output path expected by recovery (e.g.
                          %p/%f). Decrypted bytes are staged in the target
                          directory with mode 0600, fsynced, plaintext SHA-256/
                          bytes checked against the manifest, then atomically
                          published. An existing differing or symlink target
                          is refused; an identical existing target is
                          idempotent after decryption verification.
  --manifest-dir DIR      Directory holding wal-archive-manifest.tsv (default:
                          --archive-dir).
  --offsite-dir DIR       Fallback source if the local object is absent. The
                          offsite manifest entry and encrypted object hash/size
                          are verified before decrypting; mode 0444 objects are
                          accepted read-only. A present-but-corrupt local object
                          is never silently replaced by offsite bytes.

verify / --verify-archive (read-only, no database connection):
  --archive-dir DIR       Validate wal-archive-manifest.tsv format/records,
                          every listed encrypted object (regular file, no
                          symlink, hash/size, encryption/key/MAC metadata,
                          recomputed ciphertext HMAC-SHA256 using
                          --passphrase-file), no duplicate records, and no
                          unexpected files or symlinks in the directory.
  --passphrase-file FILE  Required for verify/--verify-archive (MAC
                          recomputation) as well as push/fetch; value is never
                          printed, logged, or stored in argv/manifests.
  --manifest-dir DIR      Optional manifest directory (default: --archive-dir).
  --offsite-dir DIR       Also validate the offsite manifest and all offsite
                          objects (hash/size/no unexpected files). If
                          --offsite-immutable is given (or
                          immutable-manifest.tsv exists), also validate the
                          append-only immutable manifest, cross-check entries,
                          require every offsite object to have no write bits,
                          and refuse unaccounted files.
  --offsite-immutable     Require immutable-manifest.tsv validation for
                          --offsite-dir.
  --check, --dry-run      Same read-only validation (accepted for symmetry).

Environment: WAL_ARCHIVE_DIR, WAL_ARCHIVE_MANIFEST_DIR,
WAL_ARCHIVE_PASSPHRASE_FILE, WAL_ARCHIVE_MAC_KEY_FILE,
WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND, WAL_ARCHIVE_MAC_KMS_ENVELOPE_FILE,
WAL_ARCHIVE_MAC_KEY_ID, WAL_ARCHIVE_OFFSITE_DIR, OPENSSL_BIN are honored.

Limits (honest scope):
  - Passphrase encryption is AES-256-CBC + PBKDF2 with encrypt-then-MAC
    HMAC-SHA256 (mac_alg/ciphertext_mac in manifest; default MAC key derived
    from the same passphrase file; optional independent MAC key file or
    operator KMS/HSM unwrap hook via W230 v3); no AEAD/GCM, no built-in
    external KMS/HSM client, and no automatic key rotation. Legacy
    unauthenticated manifests are refused. Store passphrase/MAC key files
    separately (mode 0600).
  - Offsite mode is a local directory with mode-0444 files and append-only
    local manifests, optionally `chattr +i`; it is NOT cloud object-lock/WORM
    or remote transport. Push/retention/transport scheduling remain operator
    managed.
  - No WAL format changes; any standard PostgreSQL 18 WAL segment, timeline
    history file, backup-history file, or pgrust by-reference archived
    columnar part (<24hex>.<8hex>.pgrc) can be archived, and restore returns
    exact original bytes.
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
    if [ -n "${OFFSITE_PARTIAL_FILE:-}" ] && [ -e "$OFFSITE_PARTIAL_FILE" ]; then
        rm -f -- "$OFFSITE_PARTIAL_FILE"
    fi
    if [ -n "${FETCH_PARTIAL_FILE:-}" ] && [ -e "$FETCH_PARTIAL_FILE" ]; then
        rm -f -- "$FETCH_PARTIAL_FILE"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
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

wal_mac_context() {
    local received=$1 name=$2 stored=$3 psha=$4 pbytes=$5 csha=$6 cbytes=$7 enc=$8 key=$9 status=${10} key_source=${11:-} key_id=${12:-}
    if [ -n "$key_source" ]; then
        printf 'pgrust-wal-archive-mac-v3\n'
    else
        printf 'pgrust-wal-archive-mac-v2\n'
    fi
    printf 'received_at_utc=%s\n' "$received"
    printf 'filename=%s\n' "$name"
    printf 'stored_name=%s\n' "$stored"
    printf 'plaintext_sha256=%s\n' "$(lower_hex "$psha")"
    printf 'plaintext_bytes=%s\n' "$pbytes"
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

compute_wal_mac() {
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

verify_wal_mac() {
    # $1=data path, $2 name, rest=context fields (received name stored psha pbytes csha cbytes enc key status mac_alg cmac key_source_field key_id_field)
    local data=$1 name=$2
    shift 2
    local received=$1 fname=$2 stored=$3 psha=$4 pbytes=$5 csha=$6 cbytes=$7 enc=$8 key=$9 status=${10} mac_alg=${11} cmac=${12} key_source_field=${13:-} key_id_field=${14:-}
    local rec_source rec_id
    [ "$mac_alg" = "$MAC_ALG" ] || die "missing/unsupported mac_alg for '$name' in WAL archive manifest (expected $MAC_ALG)"
    is_mac_hex "$cmac" || die "missing/invalid ciphertext_mac for '$name' in WAL archive manifest (expected 64 hex)"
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
        if ! wal_mac_context "$received" "$fname" "$stored" "$psha" "$pbytes" "$csha" "$cbytes" "$enc" "$key" "$status" "$key_source_field" "$key_id_field" \
            | perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed for '$name' (wrong MAC key or tampered ciphertext/manifest)"
        fi
    else
        if ! wal_mac_context "$received" "$fname" "$stored" "$psha" "$pbytes" "$csha" "$cbytes" "$enc" "$key" "$status" "$key_source_field" "$key_id_field" \
            | perl "$HMAC_HELPER" --key-file "$PASSPHRASE_FILE" --key-mode passphrase --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed for '$name' (wrong passphrase or tampered ciphertext/manifest)"
        fi
    fi
}

lower_hex() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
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

is_valid_wal_name() {
    local name=$1
    if [[ "$name" =~ ^[0-9A-F]{24}$ ]]; then
        return 0
    fi
    if [[ "$name" =~ ^[0-9A-F]{8}\.history$ ]]; then
        return 0
    fi
    if [[ "$name" =~ ^[0-9A-F]{24}\.[0-9A-F]{8}\.backup$ ]]; then
        return 0
    fi
    # pgrust 0.4 by-reference columnar archive parts (pgrust.pgrc_archive_parts=on)
    # are passed to archive_command/restore_command as <24hex>.<8hex>.pgrc.
    if [[ "$name" =~ ^[0-9A-F]{24}\.[0-9A-F]{8}\.pgrc$ ]]; then
        return 0
    fi
    return 1
}

validate_filename() {
    local name=$1
    if [ -z "$name" ]; then
        die "empty WAL archive filename"
    fi
    case "$name" in
        */*|*$'\t'*|*$'\n'*|.*)
            die "unsafe WAL archive filename (path traversal or control characters): $name"
            ;;
    esac
    case "$name" in
        *.partial)
            die "refusing to archive PostgreSQL partial WAL file ('.partial' names are not archived): $name"
            ;;
    esac
    if ! is_valid_wal_name "$name"; then
        die "invalid WAL archive filename '$name' (expected 24 uppercase hex WAL segment, 8 uppercase hex .history, <24hex>.<8hex>.backup backup-history file, or <24hex>.<8hex>.pgrc pgrust archived columnar part)"
    fi
}

validate_key_id_field() {
    local key=$1
    if [ "$key" != "$KEY_ID" ]; then
        die "unsupported key_id '$key' in WAL archive manifest (expected '$KEY_ID'; passphrase-only mode)"
    fi
}

validate_record_name_and_metadata() {
    local received=$1 name=$2 stored=$3 psha=$4 pbytes=$5 csha=$6 cbytes=$7 enc=$8 key=$9 status=${10} mac_alg=${11} cmac=${12} key_source_field=${13:-} key_id_field=${14:-}
    if [[ ! "$received" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        die "invalid received_at_utc '$received' in WAL archive manifest"
    fi
    if ! is_valid_wal_name "$name"; then
        die "invalid filename '$name' in WAL archive manifest"
    fi
    if [ "$stored" != "${name}${ENC_SUFFIX}" ]; then
        die "stored_name '$stored' does not match expected '${name}${ENC_SUFFIX}'"
    fi
    case "$stored" in
        */*|.*) die "unsafe stored_name '$stored' in WAL archive manifest" ;;
    esac
    if [[ ! "$psha" =~ ^[0-9a-fA-F]{64}$ ]] || [[ ! "$csha" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "invalid sha256 field in WAL archive manifest for '$name'"
    fi
    case "$pbytes" in ''|*[!0-9]*) die "invalid plaintext_bytes in WAL archive manifest for '$name'" ;; esac
    case "$cbytes" in ''|*[!0-9]*) die "invalid ciphertext_bytes in WAL archive manifest for '$name'" ;; esac
    if [ "$pbytes" -lt 1 ] || [ "$cbytes" -lt 1 ]; then
        die "zero byte count in WAL archive manifest for '$name'"
    fi
    if [ "$enc" != "$ENC_MODE" ]; then
        die "unsupported encryption '$enc' in WAL archive manifest for '$name' (expected $ENC_MODE)"
    fi
    validate_key_id_field "$key"
    if [ "$status" != "$RECORD_STATUS" ]; then
        die "invalid status '$status' in WAL archive manifest for '$name' (expected $RECORD_STATUS)"
    fi
    if [ "$mac_alg" != "$MAC_ALG" ]; then
        die "missing/unsupported mac_alg '$mac_alg' in WAL archive manifest for '$name' (expected $MAC_ALG)"
    fi
    if ! is_mac_hex "$cmac"; then
        die "missing/invalid ciphertext_mac in WAL archive manifest for '$name' (expected 64 hex)"
    fi
    if [ -n "$key_source_field" ] || [ -n "$key_id_field" ]; then
        if [ -z "$key_source_field" ] || [ -z "$key_id_field" ]; then
            die "incomplete mac_key_source/mac_key_id fields in WAL archive manifest for '$name'"
        fi
        mac_key_validate_meta "$key_source_field" "$key_id_field" || die "$MAC_KEY_ERROR in WAL archive manifest for '$name'"
    fi
}

manifest_check_header() {
    local manifest=$1 expected=$2 expected_v3=${3:-} first_line
    if [ -L "$manifest" ]; then
        die "manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "manifest does not exist: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    if [ "$first_line" = "# format=$expected" ]; then
        MANIFEST_FORMAT_ACTIVE=$expected
        return 0
    fi
    if [ -n "$expected_v3" ] && [ "$first_line" = "# format=$expected_v3" ]; then
        MANIFEST_FORMAT_ACTIVE=$expected_v3
        return 0
    fi
    if [ -n "$expected_v3" ]; then
        die "invalid manifest header (expected '# format=$expected' or '# format=$expected_v3'): $manifest"
    fi
    die "invalid manifest header (expected '# format=$expected'): $manifest"
}

manifest_validate_structure() {
    local manifest=$1 want_name=${2:-}
    local tab=$'\t' re re_v3 line line_no=0
    MANIFEST_COUNT=0
    MANIFEST_SEEN_NAMES=""
    MATCH_FOUND=0
    MATCH_SOURCE=""
    MATCH_MAC_ID=""
    manifest_check_header "$manifest" "$MANIFEST_FORMAT" "$MANIFEST_FORMAT_V3"
    re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$MANIFEST_FORMAT_ACTIVE" = "$MANIFEST_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=${BASH_REMATCH[13]}
            f_id=${BASH_REMATCH[14]}
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=""
            f_id=""
        fi
        f_received=${BASH_REMATCH[1]}
        f_name=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_psha=${BASH_REMATCH[4]}
        f_pbytes=${BASH_REMATCH[5]}
        f_csha=${BASH_REMATCH[6]}
        f_cbytes=${BASH_REMATCH[7]}
        f_enc=${BASH_REMATCH[8]}
        f_key=${BASH_REMATCH[9]}
        f_status=${BASH_REMATCH[10]}
        f_mac_alg=${BASH_REMATCH[11]}
        f_cmac=$(lower_hex "${BASH_REMATCH[12]}")
        validate_record_name_and_metadata "$f_received" "$f_name" "$f_stored" "$f_psha" "$f_pbytes" "$f_csha" "$f_cbytes" "$f_enc" "$f_key" "$f_status" "$f_mac_alg" "$f_cmac" "$f_source" "$f_id"
        if [ -n "$MANIFEST_SEEN_NAMES" ] && grep -Fqx -- "$f_name" <<< "$MANIFEST_SEEN_NAMES"; then
            die "duplicate WAL archive manifest record for '$f_name': $manifest"
        fi
        MANIFEST_SEEN_NAMES="${MANIFEST_SEEN_NAMES}${f_name}"$'\n'
        if [ -n "$want_name" ] && [ "$f_name" = "$want_name" ]; then
            MATCH_FOUND=1
            MATCH_STORED=$f_stored
            MATCH_PSHA=$(lower_hex "$f_psha")
            MATCH_PBYTES=$f_pbytes
            MATCH_CSHA=$(lower_hex "$f_csha")
            MATCH_CBYTES=$f_cbytes
            MATCH_ENC=$f_enc
            MATCH_KEY=$f_key
            MATCH_MAC_ALG=$f_mac_alg
            MATCH_CMAC=$f_cmac
            MATCH_SOURCE=$f_source
            MATCH_MAC_ID=$f_id
            MATCH_RECEIVED=$f_received
        fi
        MANIFEST_COUNT=$((MANIFEST_COUNT + 1))
    done < "$manifest"
}

manifest_validate_full() {
    local dir=$1 manifest=$2 immutable_mode=${3:-0}
    local tab=$'\t' re re_v3 line line_no=0
    local f_received f_name f_stored f_psha f_pbytes f_csha f_cbytes f_enc f_key f_status f_mac_alg f_cmac f_source f_id
    local path actual_mode actual_sha actual_bytes stored_names
    MANIFEST_COUNT=0
    stored_names=""
    manifest_check_header "$manifest" "$MANIFEST_FORMAT" "$MANIFEST_FORMAT_V3"
    re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$MANIFEST_FORMAT_ACTIVE" = "$MANIFEST_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=${BASH_REMATCH[13]}
            f_id=${BASH_REMATCH[14]}
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=""
            f_id=""
        fi
        f_received=${BASH_REMATCH[1]}
        f_name=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_psha=$(lower_hex "${BASH_REMATCH[4]}")
        f_pbytes=${BASH_REMATCH[5]}
        f_csha=$(lower_hex "${BASH_REMATCH[6]}")
        f_cbytes=${BASH_REMATCH[7]}
        f_enc=${BASH_REMATCH[8]}
        f_key=${BASH_REMATCH[9]}
        f_status=${BASH_REMATCH[10]}
        f_mac_alg=${BASH_REMATCH[11]}
        f_cmac=$(lower_hex "${BASH_REMATCH[12]}")
        validate_record_name_and_metadata "$f_received" "$f_name" "$f_stored" "$f_psha" "$f_pbytes" "$f_csha" "$f_cbytes" "$f_enc" "$f_key" "$f_status" "$f_mac_alg" "$f_cmac" "$f_source" "$f_id"
        if [ -n "$stored_names" ] && grep -Fqx -- "$f_stored" <<< "$stored_names"; then
            die "duplicate WAL archive manifest record for '$f_name': $manifest"
        fi
        stored_names="${stored_names}${f_stored}"$'\n'
        path="$dir/$f_stored"
        if [ -L "$path" ]; then
            die "archived WAL object is a symlink: $path"
        fi
        if [ ! -f "$path" ] || [ ! -r "$path" ]; then
            die "archived WAL object is missing or not a regular readable file: $path"
        fi
        actual_mode=$(file_mode "$path") || die "cannot stat archived WAL object: $path"
        if [ "$immutable_mode" -eq 1 ] && mode_has_write_bits "$actual_mode"; then
            die "immutable offsite WAL object has write bits (mode $actual_mode): $path"
        fi
        actual_sha=$(sha256_file "$path") || die "failed to hash archived WAL object: $path"
        actual_sha=$(lower_hex "$actual_sha")
        if [ "$actual_sha" != "$f_csha" ]; then
            die "ciphertext sha256 mismatch for '$f_stored': manifest=$f_csha actual=$actual_sha"
        fi
        actual_bytes=$(bytes_of "$path")
        if [ "$actual_bytes" != "$f_cbytes" ]; then
            die "ciphertext bytes mismatch for '$f_stored': manifest=$f_cbytes actual=$actual_bytes"
        fi
        verify_wal_mac "$path" "$f_name" "$f_received" "$f_name" "$f_stored" "$f_psha" "$f_pbytes" "$f_csha" "$f_cbytes" "$f_enc" "$f_key" "$f_status" "$f_mac_alg" "$f_cmac" "$f_source" "$f_id"
        MANIFEST_COUNT=$((MANIFEST_COUNT + 1))
    done < "$manifest"
    if [ "$MANIFEST_COUNT" -lt 1 ]; then
        die "WAL archive manifest has no records: $manifest"
    fi
    MANIFEST_SEEN_NAMES=$stored_names
    manifest_check_unexpected_files "$dir" "$manifest" "$immutable_mode"
}

manifest_check_unexpected_files() {
    local dir=$1 manifest=$2 immutable_mode=$3
    local path base manifest_real manifest_base
    manifest_real=$(cd "$(dirname "$manifest")" && pwd -P)/$(basename "$manifest") || die "cannot resolve manifest path"
    manifest_base=$(basename "$manifest")
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        if [ "$path" = "$manifest_real" ] && [ "$base" = "$manifest_base" ]; then
            continue
        fi
        if [ "$immutable_mode" -eq 1 ] && [ "$base" = "$IMMUTABLE_MANIFEST_NAME" ]; then
            local pdir
            pdir=$(cd "$(dirname "$path")" && pwd -P)
            if [ "$pdir" = "$dir" ]; then
                continue
            fi
        fi
        if [ -L "$path" ]; then
            die "unexpected symlink in WAL archive directory: $path"
        fi
        if [ ! -f "$path" ]; then
            die "unexpected non-regular entry in WAL archive directory: $path"
        fi
        if ! grep -Fqx -- "$base" <<< "$MANIFEST_SEEN_NAMES"; then
            die "unaccounted file in WAL archive directory (not in $manifest_base): $path"
        fi
    done <<EOF
$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
}

immutable_manifest_validate() {
    local dir=$1 full=${2:-1}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME"
    local tab=$'\t' re re_v3 line line_no=0 first_line
    local f_verified f_name f_stored f_csha f_cbytes f_enc f_key f_mode f_mac_alg f_cmac f_source f_id
    local seen_names="" path actual_mode actual_sha actual_bytes
    IMMUTABLE_ENTRY_COUNT=0
    IMMUTABLE_SEEN_STORED=""
    if [ -L "$manifest" ]; then
        die "immutable WAL archive manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "immutable WAL archive manifest does not exist: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "immutable WAL archive manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$IMMUTABLE_MANIFEST_FORMAT")
            IMMUTABLE_MANIFEST_FORMAT_ACTIVE=$IMMUTABLE_MANIFEST_FORMAT
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}(0?[0-7]{3,4})${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=$IMMUTABLE_MANIFEST_FORMAT_V3")
            IMMUTABLE_MANIFEST_FORMAT_ACTIVE=$IMMUTABLE_MANIFEST_FORMAT_V3
            re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}(0?[0-7]{3,4})${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            die "invalid immutable WAL archive manifest header (expected '# format=$IMMUTABLE_MANIFEST_FORMAT' or '# format=$IMMUTABLE_MANIFEST_FORMAT_V3'): $manifest"
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$IMMUTABLE_MANIFEST_FORMAT_ACTIVE" = "$IMMUTABLE_MANIFEST_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid immutable WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=${BASH_REMATCH[11]}
            f_id=${BASH_REMATCH[12]}
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid immutable WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=""
            f_id=""
        fi
        f_verified=${BASH_REMATCH[1]}
        f_name=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_csha=$(lower_hex "${BASH_REMATCH[4]}")
        f_cbytes=${BASH_REMATCH[5]}
        f_enc=${BASH_REMATCH[6]}
        f_key=${BASH_REMATCH[7]}
        f_mode=${BASH_REMATCH[8]}
        f_mac_alg=${BASH_REMATCH[9]}
        f_cmac=$(lower_hex "${BASH_REMATCH[10]}")
        if [[ ! "$f_verified" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            die "invalid verified_at_utc in immutable WAL archive manifest line $line_no: $manifest"
        fi
        if ! is_valid_wal_name "$f_name"; then
            die "invalid filename '$f_name' in immutable WAL archive manifest line $line_no: $manifest"
        fi
        if [ "$f_stored" != "${f_name}${ENC_SUFFIX}" ]; then
            die "stored_name '$f_stored' does not match expected for immutable WAL archive manifest line $line_no"
        fi
        if [ "$f_enc" != "$ENC_MODE" ] || [ "$f_key" != "$KEY_ID" ]; then
            die "unsupported encryption/key_id in immutable WAL archive manifest for '$f_name'"
        fi
        if [ "$f_mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$f_cmac"; then
            die "missing/invalid mac_alg or ciphertext_mac in immutable WAL archive manifest for '$f_name'"
        fi
        if [ -n "$f_source" ] || [ -n "$f_id" ]; then
            mac_key_validate_meta "$f_source" "$f_id" || die "$MAC_KEY_ERROR in immutable WAL archive manifest for '$f_name'"
        fi
        if mode_has_write_bits "$f_mode"; then
            die "immutable WAL archive manifest record has write bits (mode $f_mode) for '$f_name'"
        fi
        if [ -n "$seen_names" ] && grep -Fqx -- "$f_name" <<< "$seen_names"; then
            die "duplicate immutable WAL archive manifest record for '$f_name': $manifest"
        fi
        seen_names="${seen_names}${f_name}"$'\n'
        IMMUTABLE_SEEN_STORED="${IMMUTABLE_SEEN_STORED}${f_stored}"$'\n'
        if [ "$full" -eq 1 ]; then
            path="$dir/$f_stored"
            if [ -L "$path" ]; then
                die "immutable offsite WAL object is a symlink: $path"
            fi
            if [ ! -f "$path" ] || [ ! -r "$path" ]; then
                die "immutable offsite WAL object is missing or not readable: $path"
            fi
            actual_mode=$(file_mode "$path") || die "cannot stat immutable offsite WAL object: $path"
            if mode_has_write_bits "$actual_mode"; then
                die "immutable offsite WAL object has write bits (mode $actual_mode): $path"
            fi
            actual_sha=$(sha256_file "$path") || die "failed to hash immutable offsite WAL object: $path"
            actual_sha=$(lower_hex "$actual_sha")
            if [ "$actual_sha" != "$f_csha" ]; then
                die "immutable offsite ciphertext sha256 mismatch for '$f_stored': manifest=$f_csha actual=$actual_sha"
            fi
            actual_bytes=$(bytes_of "$path")
            if [ "$actual_bytes" != "$f_cbytes" ]; then
                die "immutable offsite ciphertext bytes mismatch for '$f_stored': manifest=$f_cbytes actual=$actual_bytes"
            fi
        fi
        IMMUTABLE_ENTRY_COUNT=$((IMMUTABLE_ENTRY_COUNT + 1))
    done < "$manifest"
    if [ "$IMMUTABLE_ENTRY_COUNT" -lt 1 ]; then
        die "immutable WAL archive manifest has no records: $manifest"
    fi
}

immutable_precheck_conflict() {
    local dir=$1 name=$2 stored=$3 csha=$4 cbytes=$5 enc=$6 key=$7 mac_alg=${8:-} cmac=${9:-} source=${10:-derived} id=${11:-none}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME"
    local existing e_name e_stored e_csha e_cbytes e_enc e_key e_mode e_mac_alg e_cmac e_source e_id csha_lc cmac_lc
    IMMUTABLE_RECORD_EXISTS=0
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
        return 0
    fi
    IMMUTABLE_MANIFEST_FORMAT_ACTIVE=""
    immutable_manifest_validate "$dir" 0
    existing=$(awk -F '\t' -v s="$stored" '!/^#/ && NF && $3 == s { print; exit }' "$manifest")
    if [ -n "$existing" ]; then
        e_source=""
        e_id=""
        IFS=$'\t' read -r _ e_name e_stored e_csha e_cbytes e_enc e_key e_mode e_mac_alg e_cmac e_source e_id <<< "$existing"
        if [ "$IMMUTABLE_MANIFEST_FORMAT_ACTIVE" = "$IMMUTABLE_MANIFEST_FORMAT" ]; then
            e_source=derived
            e_id=none
        fi
        csha_lc=$(lower_hex "$csha")
        e_csha=$(lower_hex "$e_csha")
        cmac_lc=$(lower_hex "$cmac")
        e_cmac=$(lower_hex "$e_cmac")
        if [ "$e_name" != "$name" ] || [ "$e_stored" != "$stored" ] || [ "$e_csha" != "$csha_lc" ] || [ "$e_cbytes" != "$cbytes" ] || [ "$e_enc" != "$enc" ] || [ "$e_key" != "$key" ] || [ "$e_mac_alg" != "$mac_alg" ] || [ "$e_cmac" != "$cmac_lc" ] || [ "$e_source" != "$source" ] || [ "$e_id" != "$id" ] || mode_has_write_bits "$e_mode"; then
            die "conflicting immutable WAL archive manifest record for '$name' (stored=$stored sha256=$csha_lc bytes=$cbytes); refusing to overwrite immutable record"
        fi
        IMMUTABLE_RECORD_EXISTS=1
    elif [ "$IMMUTABLE_MANIFEST_FORMAT_ACTIVE" = "$IMMUTABLE_MANIFEST_FORMAT" ] && [ "$source" = independent ]; then
        die "existing immutable WAL archive manifest uses '$IMMUTABLE_MANIFEST_FORMAT' without MAC key source/id columns; cannot append independent MAC-key record: $manifest"
    fi
}

immutable_append_record() {
    local dir=$1 name=$2 stored=$3 csha=$4 cbytes=$5 enc=$6 key=$7 mode=$8 mac_alg=$9 cmac=${10} source=${11:-derived} id=${12:-none}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME" verified_at existing_fmt
    if [ -L "$manifest" ]; then
        die "immutable WAL archive manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        if [ "$source" = independent ]; then
            {
                printf '# format=%s\n' "$IMMUTABLE_MANIFEST_FORMAT_V3"
                printf '# verified_at_utc\tfilename\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            } > "$manifest" || die "cannot create immutable WAL archive manifest: $manifest"
        else
            {
                printf '# format=%s\n' "$IMMUTABLE_MANIFEST_FORMAT"
                printf '# verified_at_utc\tfilename\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\n'
            } > "$manifest" || die "cannot create immutable WAL archive manifest: $manifest"
        fi
        chmod 600 "$manifest" 2>/dev/null || true
    fi
    IFS= read -r existing_fmt < "$manifest" || true
    verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [ "$existing_fmt" = "# format=$IMMUTABLE_MANIFEST_FORMAT_V3" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$name" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mode" "$mac_alg" "$cmac" "$source" "$id" >> "$manifest" \
            || die "cannot append immutable WAL archive manifest record: $manifest"
    elif [ "$existing_fmt" = "# format=$IMMUTABLE_MANIFEST_FORMAT" ]; then
        if [ "$source" = independent ]; then
            die "existing immutable WAL archive manifest uses '$IMMUTABLE_MANIFEST_FORMAT' without MAC key source/id columns; cannot append independent MAC-key record: $manifest"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$name" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mode" "$mac_alg" "$cmac" >> "$manifest" \
            || die "cannot append immutable WAL archive manifest record: $manifest"
    else
        die "invalid immutable WAL archive manifest header: $manifest"
    fi
    fsync_path "$manifest" || die "failed to fsync immutable WAL archive manifest: $manifest"
    fsync_path "$dir" || die "failed to fsync offsite directory after immutable manifest append: $dir"
}

immutable_apply_chattr() {
    local f
    if ! command -v chattr >/dev/null 2>&1; then
        warn "--offsite-chattr requested but chattr is unavailable; filesystem immutable (+i) flag not set (files remain mode 0444)"
        return 0
    fi
    for f in "$@"; do
        if chattr +i "$f" 2>/dev/null; then
            info "chattr +i applied: $f"
        else
            warn "chattr +i failed or is unsupported for $f; filesystem immutable (+i) flag not set (file remains mode 0444)"
        fi
    done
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

append_manifest_record() {
    local dir=$1 manifest=$2 line=$3
    local tmp line_fields field_count format
    if [ -L "$manifest" ]; then
        die "manifest is a symlink: $manifest"
    fi
    IFS=$'\t' read -r -a line_fields <<< "$line"
    field_count=${#line_fields[@]}
    if [ "$field_count" -eq 14 ]; then
        format=$MANIFEST_FORMAT_V3
    elif [ "$field_count" -eq 12 ]; then
        format=$MANIFEST_FORMAT
    else
        die "internal error: unexpected WAL manifest record field count $field_count"
    fi
    if [ ! -e "$manifest" ]; then
        tmp=$(mktemp "$dir/.${MANIFEST_NAME}.new.XXXXXX") || die "cannot create temporary manifest in $dir"
        {
            printf '# format=%s\n' "$format"
            if [ "$format" = "$MANIFEST_FORMAT_V3" ]; then
                printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            else
                printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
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
        return 0
    fi
    local existing_hdr
    IFS= read -r existing_hdr < "$manifest" || true
    if [ "$existing_hdr" = "# format=$MANIFEST_FORMAT_V3" ] && [ "$field_count" -ne 14 ]; then
        die "existing WAL archive manifest is $MANIFEST_FORMAT_V3 and requires 14 fields per record (got $field_count): $manifest"
    fi
    if [ "$existing_hdr" = "# format=$MANIFEST_FORMAT" ] && [ "$field_count" -ne 12 ]; then
        die "existing WAL archive manifest is $MANIFEST_FORMAT without MAC key source/id columns; cannot append independent MAC-key record (use a new archive directory): $manifest"
    fi
    printf '%s\n' "$line" >> "$manifest" || die "cannot append WAL archive manifest: $manifest"
    fsync_path "$manifest" || die "failed to fsync WAL archive manifest: $manifest"
    fsync_path "$dir" || die "failed to fsync manifest directory: $dir"
}

validate_passphrase_file() {
    local file=$1 mode first_line
    if [ -z "$file" ]; then
        die "missing --passphrase-file FILE (or WAL_ARCHIVE_PASSPHRASE_FILE); passphrase encryption is mandatory"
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
    if [ -n "$mode" ]; then
        case "$mode" in
            *00) ;;
            *)
                warn "passphrase file permissions are $mode (recommended 0600): $file"
                ;;
        esac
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

resolve_existing_dir() {
    local dir=$1 label=$2 canon
    if [ -L "$dir" ]; then
        die "$label is a symlink (refusing): $dir"
    fi
    if [ ! -e "$dir" ] || [ ! -d "$dir" ]; then
        die "$label does not exist or is not a directory: $dir"
    fi
    canon=$(cd "$dir" && pwd -P) || die "cannot resolve $label: $dir"
    printf '%s\n' "$canon"
}

prepare_writable_dir() {
    local dir=$1 label=$2 canon
    if [ -e "$dir" ] || [ -L "$dir" ]; then
        if [ -L "$dir" ]; then
            die "$label is a symlink (refusing): $dir"
        fi
        if [ ! -d "$dir" ]; then
            die "$label exists but is not a directory: $dir"
        fi
        canon=$(cd "$dir" && pwd -P) || die "cannot resolve $label: $dir"
        if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$canon" ]; then
            die "$label is not writable: $canon"
        fi
        printf '%s\n' "$canon"
    else
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: would create $label: $dir"
            printf '%s\n' "$dir"
        else
            mkdir -p -- "$dir" || die "cannot create $label: $dir"
            canon=$(cd "$dir" && pwd -P) || die "cannot resolve $label: $dir"
            printf '%s\n' "$canon"
        fi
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
    OFFSITE_PARTIAL_FILE=$tmp
    cp -- "$src" "$tmp" || die "failed to stage offsite $label"
    chmod 600 "$tmp" 2>/dev/null || true
    fsync_path "$tmp" || die "failed to fsync offsite staging file for $label"
    actual=$(sha256_file "$tmp") || die "failed to hash staged offsite $label"
    actual=$(lower_hex "$actual")
    actual_bytes=$(bytes_of "$tmp")
    if [ "$actual" != "$expected_sha" ] || [ "$actual_bytes" != "$expected_bytes" ]; then
        die "offsite $label checksum mismatch while staging: expected $expected_sha/$expected_bytes got $actual/$actual_bytes"
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        die "refusing to overwrite offsite $label that appeared concurrently: $dest"
    fi
    if ! ln -- "$tmp" "$dest" 2>/dev/null; then
        die "cannot publish offsite $label atomically (exists/concurrent conflict): $dest"
    fi
    rm -f -- "$tmp"
    OFFSITE_PARTIAL_FILE=""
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

append_offsite_manifest() {
    local off_dir=$1 line=$2 name=$3 stored=$4 csha=$5 cbytes=$6 enc=$7 key=$8 mac_alg=$9 cmac=${10} source=${11:-} id=${12:-}
    local manifest="$off_dir/$MANIFEST_NAME"
    if [ -e "$manifest" ] || [ -L "$manifest" ]; then
        manifest_validate_structure "$manifest" "$name"
        if [ "$MATCH_FOUND" -eq 1 ]; then
            if [ "$MATCH_STORED" != "$stored" ] || [ "$MATCH_CSHA" != "$csha" ] || [ "$MATCH_CBYTES" != "$cbytes" ] || [ "$MATCH_ENC" != "$enc" ] || [ "$MATCH_KEY" != "$key" ] || [ "$MATCH_MAC_ALG" != "$mac_alg" ] || [ "$MATCH_CMAC" != "$(lower_hex "$cmac")" ] || [ "$MATCH_SOURCE" != "$source" ] || [ "$MATCH_MAC_ID" != "$id" ]; then
                die "conflicting offsite WAL archive manifest record for '$name': refusing to overwrite"
            fi
            info "offsite manifest record already present for $name; not appending duplicate"
            return 0
        fi
    fi
    append_manifest_record "$off_dir" "$manifest" "$line"
}

publish_offsite() {
    local src=$1 name=$2 stored=$3 psha=$4 pbytes=$5 csha=$6 cbytes=$7 enc=$8 key=$9 line=${10} mac_alg=${11} cmac=${12} source=${13:-} id=${14:-}
    local dest="$OFFSITE_OUT_DIR/$stored"
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        immutable_precheck_conflict "$OFFSITE_OUT_DIR" "$name" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mac_alg" "$cmac" "$source" "$id"
    fi
    offsite_copy_verified "$src" "$dest" "$csha" "$cbytes" "WAL object" "$OFFSITE_OUT_DIR" "$OFFSITE_IMMUTABLE"
    append_offsite_manifest "$OFFSITE_OUT_DIR" "$line" "$name" "$stored" "$csha" "$cbytes" "$enc" "$key" "$mac_alg" "$cmac" "$source" "$id"
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        ensure_readonly_file "$dest"
        fsync_path "$OFFSITE_OUT_DIR" || die "failed to fsync offsite directory after chmod 0444"
        if [ "${IMMUTABLE_RECORD_EXISTS:-0}" -eq 0 ]; then
            immutable_append_record "$OFFSITE_OUT_DIR" "$name" "$stored" "$csha" "$cbytes" "$enc" "$key" "0444" "$mac_alg" "$cmac" "$source" "$id"
        else
            info "immutable manifest record already present for $name; not appending duplicate"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            immutable_apply_chattr "$dest"
        fi
        info "offsite immutable WAL object verified: $dest (mode=0444 sha256=$csha bytes=$cbytes mac_alg=$mac_alg manifest=$IMMUTABLE_MANIFEST_NAME)"
    fi
    info "offsite WAL object verified: $dest (sha256=$csha bytes=$cbytes mac_alg=$mac_alg)"
}

push_mode() {
    local name=$FILENAME stored plain_sha plain_bytes tmp cipher_sha cipher_bytes cipher_mac line received
    local dest manifest_path
    local rec_source_field="" rec_id_field="" manifest_format=$MANIFEST_FORMAT existing_manifest_format=""
    validate_filename "$name"
    stored="${name}${ENC_SUFFIX}"
    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_openssl
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        rec_source_field=independent
        rec_id_field=$MAC_KEY_RESOLVED_ID
        manifest_format=$MANIFEST_FORMAT_V3
    fi
    if [ -L "$SOURCE_PATH" ]; then
        die "refusing symlink WAL source: $SOURCE_PATH"
    fi
    if [ ! -e "$SOURCE_PATH" ] || [ ! -f "$SOURCE_PATH" ]; then
        die "WAL source does not exist or is not a regular file: $SOURCE_PATH"
    fi
    if [ ! -r "$SOURCE_PATH" ]; then
        die "WAL source is not readable: $SOURCE_PATH"
    fi
    plain_sha=$(sha256_file "$SOURCE_PATH") || die "failed to hash WAL source"
    plain_sha=$(lower_hex "$plain_sha")
    plain_bytes=$(bytes_of "$SOURCE_PATH")
    if [ "$plain_bytes" -lt 1 ]; then
        die "WAL source is empty (refusing to archive): $SOURCE_PATH"
    fi

    OUT_DIR=$(prepare_writable_dir "$ARCHIVE_DIR" "archive directory")
    if [ -n "$MANIFEST_DIR" ]; then
        MANIFEST_DIR_CANON=$(prepare_writable_dir "$MANIFEST_DIR" "manifest directory")
    else
        MANIFEST_DIR_CANON=$OUT_DIR
    fi
    manifest_path="$MANIFEST_DIR_CANON/$MANIFEST_NAME"
    dest="$OUT_DIR/$stored"

    if [ -n "$OFFSITE_DIR" ]; then
        OFFSITE_OUT_DIR=$(prepare_writable_dir "$OFFSITE_DIR" "offsite directory")
        if [ "$DRY_RUN" -eq 0 ] && [ "$OFFSITE_OUT_DIR" = "$OUT_DIR" ]; then
            die "offsite directory must differ from archive directory: $OFFSITE_DIR"
        fi
        if [ "$DRY_RUN" -eq 1 ] && [ -e "$OFFSITE_DIR" ] && [ -e "$ARCHIVE_DIR" ]; then
            local a o
            a=$(cd "$ARCHIVE_DIR" 2>/dev/null && pwd -P || printf '%s' "$ARCHIVE_DIR")
            o=$(cd "$OFFSITE_DIR" 2>/dev/null && pwd -P || printf '%s' "$OFFSITE_DIR")
            if [ "$a" = "$o" ]; then
                die "offsite directory must differ from archive directory: $OFFSITE_DIR"
            fi
        fi
        if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
            if [ -L "$OFFSITE_OUT_DIR/$MANIFEST_NAME" ]; then
                die "offsite manifest is a symlink: $OFFSITE_OUT_DIR/$MANIFEST_NAME"
            fi
            if [ -e "$OFFSITE_OUT_DIR/$MANIFEST_NAME" ]; then
                manifest_validate_structure "$OFFSITE_OUT_DIR/$MANIFEST_NAME" "$name"
            fi
            if [ -e "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ] || [ -L "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ]; then
                immutable_manifest_validate "$OFFSITE_OUT_DIR" 0
            fi
        fi
    fi

    if [ -L "$dest" ]; then
        die "refusing symlink archive destination: $dest"
    fi
    if [ -e "$manifest_path" ] || [ -L "$manifest_path" ]; then
        manifest_validate_structure "$manifest_path" "$name"
        existing_manifest_format=$MANIFEST_FORMAT_ACTIVE
        if [ "$existing_manifest_format" = "$MANIFEST_FORMAT" ] && [ "$manifest_format" = "$MANIFEST_FORMAT_V3" ]; then
            die "existing WAL archive manifest is $MANIFEST_FORMAT without MAC key source/id columns; cannot record independent MAC key (use a new archive directory): $manifest_path"
        fi
        if [ "$existing_manifest_format" = "$MANIFEST_FORMAT_V3" ] && [ "$manifest_format" = "$MANIFEST_FORMAT" ]; then
            die "existing WAL archive manifest is $MANIFEST_FORMAT_V3 and requires independent MAC key fields; refusing derived-MAC record: $manifest_path"
        fi
        if [ "$MATCH_FOUND" -eq 1 ]; then
            local rec_norm_source=${MATCH_SOURCE:-derived}
            local rec_norm_id=${MATCH_MAC_ID:-none}
            if [ "$rec_norm_source" != "$MAC_KEY_RESOLVED_SOURCE" ]; then
                die "existing archive manifest MAC key source mismatch for '$name' (manifest=$rec_norm_source configured=$MAC_KEY_RESOLVED_SOURCE)"
            fi
            if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ] && [ "$rec_norm_id" != "$MAC_KEY_RESOLVED_ID" ]; then
                die "existing archive manifest MAC key id mismatch for '$name' (manifest=$rec_norm_id configured=$MAC_KEY_RESOLVED_ID)"
            fi
            if [ "$MATCH_PSHA" != "$plain_sha" ] || [ "$MATCH_PBYTES" != "$plain_bytes" ]; then
                die "conflicting existing archive content for '$name' (manifest plaintext sha256=$MATCH_PSHA bytes=$MATCH_PBYTES; source sha256=$plain_sha bytes=$plain_bytes); refusing overwrite"
            fi
            if [ "$MATCH_ENC" != "$ENC_MODE" ] || [ "$MATCH_KEY" != "$KEY_ID" ]; then
                die "existing archive manifest encryption metadata is incompatible for '$name'"
            fi
            if [ -L "$dest" ]; then
                die "archived WAL object is a symlink: $dest"
            fi
            if [ ! -f "$dest" ] || [ ! -r "$dest" ]; then
                die "archive manifest lists '$name' but encrypted object is missing/unreadable: $dest"
            fi
            local actual_sha actual_bytes
            actual_sha=$(sha256_file "$dest") || die "failed to hash existing encrypted object"
            actual_sha=$(lower_hex "$actual_sha")
            actual_bytes=$(bytes_of "$dest")
            if [ "$actual_sha" != "$MATCH_CSHA" ] || [ "$actual_bytes" != "$MATCH_CBYTES" ]; then
                die "existing encrypted object for '$name' does not match manifest (sha256/bytes mismatch); refusing overwrite"
            fi
            if [ -e "$manifest_path" ]; then
                line=$(awk -F '\t' -v n="$name" '!/^#/ && NF && $2 == n { print; exit }' "$manifest_path")
            else
                line=""
            fi
            verify_wal_mac "$dest" "$name" "${MATCH_RECEIVED:-}" "$name" "$MATCH_STORED" "$MATCH_PSHA" "$MATCH_PBYTES" "$MATCH_CSHA" "$MATCH_CBYTES" "$MATCH_ENC" "$MATCH_KEY" "verified" "$MATCH_MAC_ALG" "$MATCH_CMAC" "$MATCH_SOURCE" "$MATCH_MAC_ID"
            if [ "$DRY_RUN" -eq 1 ]; then
                info "dry-run: '$name' already archived with identical plaintext sha256=$plain_sha bytes=$plain_bytes (idempotent)"
            else
                info "WAL object '$name' already archived with identical content; skipping"
            fi
            if [ -n "$OFFSITE_DIR" ]; then
                if [ "$DRY_RUN" -eq 1 ]; then
                    info "dry-run: would verify/replicate existing encrypted object to offsite directory: $OFFSITE_OUT_DIR"
                    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
                        info "dry-run: offsite immutable mode would chmod 0444 and append immutable manifest if absent"
                    fi
                else
                    publish_offsite "$dest" "$name" "$stored" "$plain_sha" "$plain_bytes" "$MATCH_CSHA" "$MATCH_CBYTES" "$MATCH_ENC" "$MATCH_KEY" "$line" "$MATCH_MAC_ALG" "$MATCH_CMAC" "$MATCH_SOURCE" "$MATCH_MAC_ID"
                fi
            fi
            if [ "$DRY_RUN" -eq 1 ]; then
                info "dry-run: validation OK"
            fi
            return 0
        fi
    fi

    if [ -e "$dest" ] || [ -L "$dest" ]; then
        die "existing encrypted object without manifest record for '$name' (refusing overwrite): $dest"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: validation OK"
        info "dry-run: would encrypt WAL file '$name' (plaintext sha256=$plain_sha bytes=$plain_bytes) -> $dest"
        info "dry-run: encryption=$ENC_MODE cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST key_id=$KEY_ID mac_alg=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID format=$manifest_format (passphrase file configured, value not printed)"
        info "dry-run: would append manifest record to $manifest_path"
        if [ -n "$OFFSITE_DIR" ]; then
            info "dry-run: would replicate verified encrypted object to offsite directory: $OFFSITE_OUT_DIR"
            if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
                info "dry-run: offsite immutable mode: object chmod 0444, directory fsync, append-only $IMMUTABLE_MANIFEST_NAME (format=$IMMUTABLE_MANIFEST_FORMAT)"
                if [ "$OFFSITE_CHATTR" -eq 1 ]; then
                    info "dry-run: --offsite-chattr requested (warns honestly if unsupported)"
                fi
            fi
        fi
        return 0
    fi

    tmp=$(mktemp "$OUT_DIR/.${stored}.partial.XXXXXX") || die "cannot create temporary file in archive directory: $OUT_DIR"
    PARTIAL_FILE=$tmp
    chmod 600 "$tmp" 2>/dev/null || true
    if ! "$OPENSSL_BIN" enc -aes-256-cbc -salt -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$SOURCE_PATH" -out "$tmp"; then
        die "OpenSSL encryption failed; no WAL object published"
    fi
    fsync_path "$tmp" || die "failed to fsync encrypted WAL staging file"
    cipher_sha=$(sha256_file "$tmp") || die "failed to hash encrypted WAL staging file"
    cipher_sha=$(lower_hex "$cipher_sha")
    cipher_bytes=$(bytes_of "$tmp")
    if [ "$cipher_bytes" -lt 1 ]; then
        die "encryption produced empty ciphertext; no WAL object published"
    fi
    received=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    cipher_mac=$(wal_mac_context "$received" "$name" "$stored" "$plain_sha" "$plain_bytes" "$cipher_sha" "$cipher_bytes" "$ENC_MODE" "$KEY_ID" "$RECORD_STATUS" "$rec_source_field" "$rec_id_field" \
        | compute_wal_mac "$tmp") \
        || die "failed to compute ciphertext HMAC-SHA256; no WAL object published"
    is_mac_hex "$cipher_mac" || die "HMAC helper returned invalid ciphertext MAC; no WAL object published"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        die "refusing to overwrite archive destination that appeared concurrently: $dest"
    fi
    if ! ln -- "$tmp" "$dest" 2>/dev/null; then
        die "cannot publish encrypted WAL object atomically (exists/concurrent conflict): $dest"
    fi
    rm -f -- "$tmp"
    PARTIAL_FILE=""
    fsync_path "$OUT_DIR" || die "failed to fsync archive directory after publishing WAL object"
    local published_sha
    published_sha=$(sha256_file "$dest") || die "failed to verify published encrypted WAL object"
    published_sha=$(lower_hex "$published_sha")
    if [ "$published_sha" != "$cipher_sha" ]; then
        die "encrypted WAL object checksum mismatch after publish: expected $cipher_sha got $published_sha"
    fi

    if [ "$manifest_format" = "$MANIFEST_FORMAT_V3" ]; then
        line=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$received" "$name" "$stored" "$plain_sha" "$plain_bytes" "$cipher_sha" "$cipher_bytes" \
            "$ENC_MODE" "$KEY_ID" "$RECORD_STATUS" "$MAC_ALG" "$cipher_mac" "$rec_source_field" "$rec_id_field")
    else
        line=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$received" "$name" "$stored" "$plain_sha" "$plain_bytes" "$cipher_sha" "$cipher_bytes" \
            "$ENC_MODE" "$KEY_ID" "$RECORD_STATUS" "$MAC_ALG" "$cipher_mac")
    fi
    append_manifest_record "$MANIFEST_DIR_CANON" "$manifest_path" "$line"
    info "WAL archived: $dest (sha256=$plain_sha bytes=$plain_bytes ciphertext_sha256=$cipher_sha ciphertext_bytes=$cipher_bytes encryption=$ENC_MODE key_id=$KEY_ID mac_alg=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID)"

    if [ -n "$OFFSITE_DIR" ]; then
        publish_offsite "$dest" "$name" "$stored" "$plain_sha" "$plain_bytes" "$cipher_sha" "$cipher_bytes" "$ENC_MODE" "$KEY_ID" "$line" "$MAC_ALG" "$cipher_mac" "$rec_source_field" "$rec_id_field"
    fi
    info "push complete: filename=$name stored_name=$stored"
    return 0
}

fetch_mode() {
    local name=$FILENAME use_offsite=0 source_obj="" local_obj=""
    local dest_dir target_base plain_sha plain_bytes csha cbytes
    local actual_sha actual_bytes tmp out_sha out_bytes existing_sha
    local mac_alg="" cmac="" received="" source_field="" id_field=""
    validate_filename "$name"
    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_openssl
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    if [ -z "$TARGET_PATH" ]; then
        die "missing --target PATH"
    fi
    case "$TARGET_PATH" in
        */) die "target path must name a file, not a directory: $TARGET_PATH" ;;
    esac
    if [ -L "$TARGET_PATH" ]; then
        die "refusing symlink target path: $TARGET_PATH"
    fi
    if [ -d "$TARGET_PATH" ]; then
        die "target path is a directory: $TARGET_PATH"
    fi
    dest_dir=$(dirname "$TARGET_PATH")
    if [ ! -d "$dest_dir" ]; then
        die "target directory does not exist: $dest_dir"
    fi
    dest_dir=$(cd "$dest_dir" && pwd -P) || die "cannot resolve target directory"
    target_base=$(basename "$TARGET_PATH")
    if [ -z "$target_base" ] || [ "$target_base" = . ] || [ "$target_base" = .. ]; then
        die "invalid target path: $TARGET_PATH"
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$dest_dir" ]; then
        die "target directory is not writable: $dest_dir"
    fi

    if [ -n "$MANIFEST_DIR" ]; then
        if [ -e "$MANIFEST_DIR" ] || [ -L "$MANIFEST_DIR" ]; then
            MANIFEST_DIR_CANON=$(resolve_existing_dir "$MANIFEST_DIR" "manifest directory")
        fi
    fi
    local mdir=${MANIFEST_DIR_CANON:-}
    if [ -z "$mdir" ] && [ -n "$ARCHIVE_DIR" ] && [ -e "$ARCHIVE_DIR" ]; then
        if [ -L "$ARCHIVE_DIR" ]; then
            die "archive directory is a symlink (refusing): $ARCHIVE_DIR"
        fi
        mdir=$(cd "$ARCHIVE_DIR" && pwd -P) || die "cannot resolve archive directory"
    fi

    if [ -n "$mdir" ] && [ -e "$mdir/$MANIFEST_NAME" ]; then
        manifest_validate_structure "$mdir/$MANIFEST_NAME" "$name"
        if [ "$MATCH_FOUND" -eq 1 ]; then
            local local_dir
            local_dir=$(resolve_existing_dir "$ARCHIVE_DIR" "archive directory")
            local_obj="$local_dir/$MATCH_STORED"
            if [ -L "$local_obj" ]; then
                die "archived WAL object is a symlink: $local_obj"
            fi
            if [ -e "$local_obj" ]; then
                source_obj=$local_obj
                plain_sha=$MATCH_PSHA
                plain_bytes=$MATCH_PBYTES
                csha=$MATCH_CSHA
                cbytes=$MATCH_CBYTES
                mac_alg=$MATCH_MAC_ALG
                cmac=$MATCH_CMAC
                source_field=$MATCH_SOURCE
                id_field=$MATCH_MAC_ID
                received=$MATCH_RECEIVED
            else
                if [ -z "$OFFSITE_DIR" ]; then
                    die "archived WAL object missing locally and no --offsite-dir fallback supplied: $local_obj"
                fi
            fi
        fi
    elif [ -n "$mdir" ] && [ -L "$mdir/$MANIFEST_NAME" ]; then
        die "manifest is a symlink: $mdir/$MANIFEST_NAME"
    fi

    if [ -z "$source_obj" ]; then
        if [ -n "$ARCHIVE_DIR" ] && [ -d "$ARCHIVE_DIR" ]; then
            local local_dir2
            local_dir2=$(resolve_existing_dir "$ARCHIVE_DIR" "archive directory")
            if [ -e "$local_dir2/${name}${ENC_SUFFIX}" ] || [ -L "$local_dir2/${name}${ENC_SUFFIX}" ]; then
                die "encrypted WAL object exists without manifest record (refusing): $local_dir2/${name}${ENC_SUFFIX}"
            fi
        fi
        if [ -z "$OFFSITE_DIR" ]; then
            die "WAL archive manifest record not found for '$name'"
        fi
        OFFSITE_OUT_DIR=$(resolve_existing_dir "$OFFSITE_DIR" "offsite directory")
        local off_manifest="$OFFSITE_OUT_DIR/$MANIFEST_NAME"
        if [ ! -e "$off_manifest" ] && [ ! -L "$off_manifest" ]; then
            die "offsite WAL archive manifest not found: $off_manifest"
        fi
        manifest_validate_structure "$off_manifest" "$name"
        if [ "$MATCH_FOUND" -ne 1 ]; then
            die "WAL archive manifest record not found for '$name' (local or offsite)"
        fi
        source_obj="$OFFSITE_OUT_DIR/$MATCH_STORED"
        plain_sha=$MATCH_PSHA
        plain_bytes=$MATCH_PBYTES
        csha=$MATCH_CSHA
        cbytes=$MATCH_CBYTES
        mac_alg=$MATCH_MAC_ALG
        cmac=$MATCH_CMAC
        source_field=$MATCH_SOURCE
        id_field=$MATCH_MAC_ID
        received=$MATCH_RECEIVED
        use_offsite=1
        if [ -L "$source_obj" ]; then
            die "offsite archived WAL object is a symlink: $source_obj"
        fi
        if [ ! -f "$source_obj" ] || [ ! -r "$source_obj" ]; then
            die "offsite archived WAL object is missing or not readable: $source_obj"
        fi
    fi

    if [ -L "$source_obj" ]; then
        die "archived WAL object is a symlink: $source_obj"
    fi
    if [ ! -f "$source_obj" ] || [ ! -r "$source_obj" ]; then
        die "archived WAL object is missing or not readable: $source_obj"
    fi
    actual_sha=$(sha256_file "$source_obj") || die "failed to hash archived WAL object"
    actual_sha=$(lower_hex "$actual_sha")
    if [ "$actual_sha" != "$csha" ]; then
        die "ciphertext sha256 mismatch for '$name': manifest=$csha actual=$actual_sha"
    fi
    actual_bytes=$(bytes_of "$source_obj")
    if [ "$actual_bytes" != "$cbytes" ]; then
        die "ciphertext bytes mismatch for '$name': manifest=$cbytes actual=$actual_bytes"
    fi
    verify_wal_mac "$source_obj" "$name" "$received" "$name" "$name.enc" "$plain_sha" "$plain_bytes" "$csha" "$cbytes" "$ENC_MODE" "$KEY_ID" "$RECORD_STATUS" "$mac_alg" "$cmac" "$source_field" "$id_field"
    if [ -e "$TARGET_PATH" ] || [ -L "$TARGET_PATH" ]; then
        if [ -L "$TARGET_PATH" ]; then
            die "refusing symlink target path: $TARGET_PATH"
        fi
        if [ ! -f "$TARGET_PATH" ]; then
            die "refusing to overwrite non-regular target path: $TARGET_PATH"
        fi
        existing_sha=$(sha256_file "$TARGET_PATH") || die "failed to hash existing target"
        existing_sha=$(lower_hex "$existing_sha")
        if [ "$existing_sha" != "$plain_sha" ] || [ "$(bytes_of "$TARGET_PATH")" != "$plain_bytes" ]; then
            die "refusing to overwrite existing differing target: $TARGET_PATH"
        fi
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: validation OK"
        info "dry-run: would decrypt $source_obj ($( [ "$use_offsite" -eq 1 ] && printf 'offsite' || printf 'local' )) -> $TARGET_PATH (plaintext sha256=$plain_sha bytes=$plain_bytes)"
        info "dry-run: encryption=$ENC_MODE key_id=$KEY_ID mac_alg=$MAC_ALG mac_key_source=${source_field:-derived} mac_key_id=${id_field:-none} (passphrase file configured, MAC verified, value not printed)"
        return 0
    fi

    tmp=$(mktemp "$dest_dir/.${target_base}.restore.XXXXXX") || die "cannot create temporary restore file in $dest_dir"
    FETCH_PARTIAL_FILE=$tmp
    chmod 600 "$tmp" 2>/dev/null || true
    if ! "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -in "$source_obj" -out "$tmp"; then
        die "OpenSSL decryption failed (wrong passphrase or corrupt ciphertext); target not published"
    fi
    out_sha=$(sha256_file "$tmp") || die "failed to hash decrypted WAL object"
    out_sha=$(lower_hex "$out_sha")
    out_bytes=$(bytes_of "$tmp")
    if [ "$out_sha" != "$plain_sha" ] || [ "$out_bytes" != "$plain_bytes" ]; then
        die "decrypted WAL plaintext mismatch for '$name' (wrong passphrase or tampered archive): expected sha256=$plain_sha/$plain_bytes got $out_sha/$out_bytes; target not published"
    fi
    fsync_path "$tmp" || die "failed to fsync decrypted WAL staging file"
    if [ -e "$TARGET_PATH" ] || [ -L "$TARGET_PATH" ]; then
        if [ -L "$TARGET_PATH" ]; then
            die "refusing to overwrite symlink target: $TARGET_PATH"
        fi
        existing_sha=$(sha256_file "$TARGET_PATH") || die "failed to hash existing target"
        existing_sha=$(lower_hex "$existing_sha")
        if [ "$existing_sha" = "$plain_sha" ] && [ "$(bytes_of "$TARGET_PATH")" = "$plain_bytes" ]; then
            rm -f -- "$tmp"
            FETCH_PARTIAL_FILE=""
            info "target WAL file already present and identical: $TARGET_PATH"
            return 0
        fi
        die "refusing to overwrite existing differing target: $TARGET_PATH"
    fi
    if ! ln -- "$tmp" "$TARGET_PATH" 2>/dev/null; then
        die "cannot publish decrypted WAL target atomically (exists/concurrent conflict): $TARGET_PATH"
    fi
    rm -f -- "$tmp"
    FETCH_PARTIAL_FILE=""
    fsync_path "$dest_dir" || die "failed to fsync target directory after publishing WAL file"
    info "WAL fetched: filename=$name target=$TARGET_PATH sha256=$plain_sha bytes=$plain_bytes mac_alg=$MAC_ALG source=$( [ "$use_offsite" -eq 1 ] && printf 'offsite' || printf 'local' )"
    return 0
}

verify_mode() {
    local archive_dir manifest off_manifest imm_manifest off_imm=0
    validate_passphrase_file "$PASSPHRASE_FILE"
    resolve_hmac_helper
    mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT" \
        || die "$MAC_KEY_ERROR"
    archive_dir=$(resolve_existing_dir "$ARCHIVE_DIR" "archive directory")
    if [ -n "$MANIFEST_DIR" ]; then
        MANIFEST_DIR_CANON=$(resolve_existing_dir "$MANIFEST_DIR" "manifest directory")
    else
        MANIFEST_DIR_CANON=$archive_dir
    fi
    manifest="$MANIFEST_DIR_CANON/$MANIFEST_NAME"
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
        die "WAL archive manifest not found: $manifest"
    fi
    manifest_validate_full "$archive_dir" "$manifest" 0
    info "local WAL archive verify OK: entries=$MANIFEST_COUNT dir=$archive_dir manifest=$manifest"
    if [ -n "$OFFSITE_DIR" ]; then
        OFFSITE_OUT_DIR=$(resolve_existing_dir "$OFFSITE_DIR" "offsite directory")
        if [ "$OFFSITE_OUT_DIR" = "$archive_dir" ] && [ "$MANIFEST_DIR_CANON" = "$archive_dir" ]; then
            die "offsite directory must differ from archive directory: $OFFSITE_DIR"
        fi
        off_manifest="$OFFSITE_OUT_DIR/$MANIFEST_NAME"
        if [ ! -e "$off_manifest" ] && [ ! -L "$off_manifest" ]; then
            die "offsite WAL archive manifest not found: $off_manifest"
        fi
        if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
            off_imm=1
        elif [ -e "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ] || [ -L "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ]; then
            off_imm=1
        fi
        manifest_validate_full "$OFFSITE_OUT_DIR" "$off_manifest" "$off_imm"
        info "offsite WAL archive verify OK: entries=$MANIFEST_COUNT dir=$OFFSITE_OUT_DIR"
        if [ "$off_imm" -eq 1 ]; then
            imm_manifest="$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME"
            if [ ! -e "$imm_manifest" ] && [ ! -L "$imm_manifest" ]; then
                die "immutable WAL archive manifest not found: $imm_manifest"
            fi
            immutable_manifest_validate "$OFFSITE_OUT_DIR" 1
            awk -F '\t' '
                FNR == NR {
                    if ($0 ~ /^#/ || NF == 0) next
                    wm[$2] = $3 SUBSEP tolower($6) SUBSEP $7 SUBSEP $8 SUBSEP $9 SUBSEP $11 SUBSEP tolower($12) SUBSEP $13 SUBSEP $14
                    next
                }
                $0 ~ /^#/ || NF == 0 { next }
                {
                    src = (NF >= 12 ? $11 : "")
                    kid = (NF >= 12 ? $12 : "")
                    val = $3 SUBSEP tolower($4) SUBSEP $5 SUBSEP $6 SUBSEP $7 SUBSEP $9 SUBSEP tolower($10) SUBSEP src SUBSEP kid
                    if (!($2 in wm)) {
                        printf "immutable manifest record for %s missing from offsite wal archive manifest\n", $2 > "/dev/stderr"
                        exit 1
                    }
                    if (wm[$2] != val) {
                        printf "immutable manifest record mismatch for %s\n", $2 > "/dev/stderr"
                        exit 1
                    }
                    seen[$2] = 1
                }
                END {
                    for (n in wm) {
                        if (!(n in seen)) {
                            printf "offsite wal archive manifest record for %s missing from immutable manifest\n", n > "/dev/stderr"
                            exit 1
                        }
                    }
                }
            ' "$off_manifest" "$imm_manifest" || die "immutable WAL archive manifest does not match offsite manifest: $imm_manifest"
            info "immutable offsite WAL archive verify OK: entries=$IMMUTABLE_ENTRY_COUNT dir=$OFFSITE_OUT_DIR manifest=$imm_manifest (all objects non-writable, append-only manifest)"
        fi
        # Cross-check overlapping local/offsite records for same filename.
        if [ -e "$MANIFEST_DIR_CANON/$MANIFEST_NAME" ] && [ -e "$off_manifest" ]; then
            awk -F '\t' '
                FNR == NR {
                    if ($0 ~ /^#/ || NF == 0) next
                    lm[$2] = $3 SUBSEP tolower($4) SUBSEP $5 SUBSEP tolower($6) SUBSEP $7 SUBSEP $8 SUBSEP $9 SUBSEP $11 SUBSEP tolower($12) SUBSEP $13 SUBSEP $14
                    next
                }
                $0 ~ /^#/ || NF == 0 { next }
                ($2 in lm) {
                    val = $3 SUBSEP tolower($4) SUBSEP $5 SUBSEP tolower($6) SUBSEP $7 SUBSEP $8 SUBSEP $9 SUBSEP $11 SUBSEP tolower($12) SUBSEP $13 SUBSEP $14
                    if (lm[$2] != val) {
                        printf "local/offsite manifest mismatch for %s\n", $2 > "/dev/stderr"
                        exit 1
                    }
                }
            ' "$MANIFEST_DIR_CANON/$MANIFEST_NAME" "$off_manifest" || die "local and offsite WAL archive manifests disagree for common filename"
        fi
    fi
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
        die "--offsite-immutable requires --offsite-dir"
    fi
    info "verify complete: local_entries=$MANIFEST_COUNT local_dir=$archive_dir"
    return 0
}

# --- Parse arguments --------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        push|fetch|verify)
            if [ -n "$MODE" ]; then
                usage_error "multiple subcommands specified: $MODE and $1"
            fi
            MODE=$1
            shift
            ;;
        --verify-archive)
            if [ -n "$MODE" ] && [ "$MODE" != verify ]; then
                usage_error "--verify-archive conflicts with subcommand '$MODE'"
            fi
            MODE=verify
            shift
            ;;
        --archive-dir)
            need_value "$1" "$#"
            ARCHIVE_DIR=$2
            shift 2
            ;;
        --archive-dir=*)
            ARCHIVE_DIR=${1#*=}
            shift
            ;;
        --manifest-dir)
            need_value "$1" "$#"
            MANIFEST_DIR=$2
            shift 2
            ;;
        --manifest-dir=*)
            MANIFEST_DIR=${1#*=}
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
        --source)
            need_value "$1" "$#"
            SOURCE_PATH=$2
            shift 2
            ;;
        --source=*)
            SOURCE_PATH=${1#*=}
            shift
            ;;
        --filename)
            need_value "$1" "$#"
            FILENAME=$2
            shift 2
            ;;
        --filename=*)
            FILENAME=${1#*=}
            shift
            ;;
        --target)
            need_value "$1" "$#"
            TARGET_PATH=$2
            shift 2
            ;;
        --target=*)
            TARGET_PATH=${1#*=}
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
            usage_error "--offsite-prune is not supported: WAL archive objects (including immutable offsite objects) are never deleted by this script"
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
        --kms-wrap-command|--kms-wrap-command=*|--kms-unwrap-command|--kms-unwrap-command=*|--kms-key-id|--kms-key-id=*)
            usage_error "KMS hook options are not implemented for wal_archive_crypt.sh; supply --passphrase-file (passphrase-only AES-256-CBC)"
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

[ -n "$MODE" ] || usage_error "missing subcommand (push, fetch, verify, or --verify-archive)"
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi
if [ "$OFFSITE_CHATTR" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 0 ]; then
    usage_error "--offsite-chattr requires --offsite-immutable"
fi
if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "--offsite-immutable requires --offsite-dir DIR"
fi

case "$MODE" in
    push)
        [ -n "$ARCHIVE_DIR" ] || usage_error "push requires --archive-dir DIR (or WAL_ARCHIVE_DIR)"
        [ -n "$SOURCE_PATH" ] || usage_error "push requires --source PATH"
        [ -n "$FILENAME" ] || usage_error "push requires --filename NAME"
        if [ -n "$TARGET_PATH" ]; then
            usage_error "--target is only valid with fetch"
        fi
        push_mode
        ;;
    fetch)
        [ -n "$ARCHIVE_DIR" ] || usage_error "fetch requires --archive-dir DIR (or WAL_ARCHIVE_DIR)"
        [ -n "$FILENAME" ] || usage_error "fetch requires --filename NAME"
        [ -n "$TARGET_PATH" ] || usage_error "fetch requires --target PATH"
        if [ -n "$SOURCE_PATH" ]; then
            usage_error "--source is only valid with push"
        fi
        if [ "$OFFSITE_IMMUTABLE" -eq 1 ] || [ "$OFFSITE_CHATTR" -eq 1 ]; then
            usage_error "--offsite-immutable/--offsite-chattr are only valid with push or verify"
        fi
        fetch_mode
        ;;
    verify)
        [ -n "$ARCHIVE_DIR" ] || usage_error "verify requires --archive-dir DIR (or WAL_ARCHIVE_DIR)"
        if [ -n "$SOURCE_PATH" ]; then
            usage_error "--source is not valid with verify"
        fi
        if [ -n "$FILENAME" ]; then
            usage_error "--filename is not valid with verify"
        fi
        if [ -n "$TARGET_PATH" ]; then
            usage_error "--target is not valid with verify"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            usage_error "--offsite-chattr is only valid with push"
        fi
        verify_mode
        ;;
esac
