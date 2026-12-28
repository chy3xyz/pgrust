#!/usr/bin/env bash
# Safe logical backup for pgrust / PostgreSQL 18 using official PostgreSQL 18
# client tools. pgrust does not ship pg_dump; point --pg-bin / PG_BIN at the
# official PostgreSQL 18 binaries (or use the pgrust Docker image, which keeps
# the stock PostgreSQL 18 client tools).
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
DB=${PGDATABASE:-}
OUTPUT_DIR=${BACKUP_DIR:-}
COMPRESS=${BACKUP_COMPRESS:-}
KEEP=${BACKUP_KEEP:-}
PRUNE=0
DRY_RUN=0
PASSWORD_FILE=""
ENCRYPT_MODE=${BACKUP_ENCRYPT:-none}
PASSPHRASE_FILE=${BACKUP_ENCRYPT_PASSPHRASE_FILE:-}
OFFSITE_DIR=${BACKUP_OFFSITE_DIR:-}
OFFSITE_KEEP=${BACKUP_OFFSITE_KEEP:-}
OFFSITE_PRUNE=0
OFFSITE_OUT_DIR=""
OFFSITE_IMMUTABLE=${BACKUP_OFFSITE_IMMUTABLE:-0}
OFFSITE_CHATTR=${BACKUP_OFFSITE_CHATTR:-0}
VERIFY_IMMUTABLE=0
RESOLVED_ENCRYPT=none
OPENSSL_BIN=${OPENSSL_BIN:-}
ENC_KDF_ITER=200000
ENC_KDF_DIGEST=sha256
ENCRYPT_ARG_SET=0
PASSPHRASE_ARG_SET=0
KMS_WRAP_COMMAND=${BACKUP_KMS_WRAP_COMMAND:-}
KMS_UNWRAP_COMMAND=${BACKUP_KMS_UNWRAP_COMMAND:-}
KMS_KEY_ID=${BACKUP_KMS_KEY_ID:-default}
KMS_WRAP_ARG_SET=0
KMS_KEY_ARG_SET=0
KMS_UNWRAP_ARG_SET=0
KMS_WRAP_SCHEME=operator-command-v1
KMS_TMP_DIR=""
MAC_TMP_DIR=""
IMMUTABLE_FORMAT=pgrust-immutable-offsite-manifest-v2
IMMUTABLE_FORMAT_V3=pgrust-immutable-offsite-manifest-v3
IMMUTABLE_FORMAT_ACTIVE=""
MAC_ALG=hmac-sha256
MAC_KEY_FILE=${BACKUP_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${BACKUP_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${BACKUP_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${BACKUP_MAC_KEY_ID:-}
MAC_KEY_ARG_SET=0
MAC_KMS_ARG_SET=0
MAC_ENVELOPE_ARG_SET=0
MAC_KEY_ID_ARG_SET=0
META_MAC_KEY_SOURCE=""
META_MAC_KEY_ID=""
IMMUTABLE_MANIFEST_NAME=immutable-manifest.tsv
IMMUTABLE_RECORD_EXISTS=0
IMMUTABLE_ENTRY_COUNT=0
IMMUTABLE_SEEN_BASES=""
KEY_ID_IMMUTABLE=none

PARTIAL_FILE=""
OFFSITE_PARTIAL_FILE=""

usage() {
    cat <<'EOF'
Usage: backup_logical.sh [options]

Take a consistent, custom-format (pg_dump -Fc) logical backup of one database,
write a timestamped dump plus .sha256 and .meta files, and optionally prune old
backups created by this script.

Required:
  --db DB                 Database to dump (or PGDATABASE).
  --output-dir DIR        Backup directory (or BACKUP_DIR). Created if missing.

Connection (libpq defaults apply when omitted):
  --host HOST             Server host or unix-socket directory (or PGHOST).
  --port PORT             Server port (or PGPORT).
  --user USER             Database user (or PGUSER).
  --password-file FILE    Read the password from the first line of FILE into
                          PGPASSWORD for child processes. The password is never
                          printed or written to metadata. Prefer PGPASSFILE or
                          a systemd credential over putting secrets in argv.

Tools:
  --pg-bin DIR            Directory containing official PostgreSQL 18 client
                          binaries (or PG_BIN). Must provide pg_dump and psql.
                          pgrust release tarballs do NOT contain pg_dump.

Backup options:
  --compress SPEC         Passed to pg_dump --compress (e.g. gzip:6, zstd:3,
                          lz4:1, 0..9). Omit for pg_dump's default.
  --keep N                Keep the N newest backups for this database in the
                          output directory and prune older ones after a
                          successful backup (or BACKUP_KEEP). N must be >= 1.
                          Supplying --keep enables pruning.
  --prune                 Explicitly enable pruning; requires --keep N (or
                          BACKUP_KEEP). Pruning only considers files directly
                          inside --output-dir matching this database's
                          timestamped .dump or .dump.enc names, plus their
                          .sha256/.meta sidecars. Nothing outside --output-dir
                          is touched.
  --dry-run               Validate tools, arguments, connection and output
                          directory, then exit without dumping or pruning.
  -h, --help              Show this help.

Encryption (optional; plain backups remain the default):
  --encrypt MODE          none (default), openssl-aes-256-cbc,
                          kms-envelope, or auto. auto resolves to kms-envelope
                          when --kms-wrap-command (or BACKUP_KMS_WRAP_COMMAND)
                          is configured (KMS takes precedence), otherwise to
                          openssl-aes-256-cbc when --passphrase-file (or
                          BACKUP_ENCRYPT_PASSPHRASE_FILE) is configured, and
                          fails if neither is configured. openssl-aes-256-cbc
                          streams pg_dump -Fc through OpenSSL AES-256-CBC with
                          salted PBKDF2-HMAC-SHA256 (200000 iterations) into
                          <base>.dump.enc; no unencrypted dump is written to
                          disk. The .sha256 and .meta sidecars cover the
                          ciphertext. Both encrypted modes add encrypt-then-MAC
                          authentication: .meta records mac_alg=hmac-sha256 and
                          ciphertext_mac=<64 hex> over the ciphertext plus all
                          other .meta lines (MAC key derived from the passphrase
                          or raw DEK via HMAC-SHA256 domain separation). kms-envelope
                          generates a random 32-byte DEK from /dev/urandom, wraps
                          it with an operator KMS command, encrypts the dump with
                          OpenSSL AES-256-CBC (PBKDF2-HMAC-SHA256, 200000
                          iterations; DEK passed only via a private pipe, never
                          argv/logs/meta), and stores wrapped_dek (base64) plus
                          kms_key_id in .meta.
  --passphrase-file FILE  Read the encryption passphrase (first line) from
                          FILE (or BACKUP_ENCRYPT_PASSPHRASE_FILE). Required
                          for openssl-aes-256-cbc. The passphrase is never
                          placed in argv, logs, or .meta; keep the file mode
                          0600 and store it separately from backups. OpenSSL
                          reads it via -pass file:<path> (only the path is in
                          argv). OPENSSL_BIN selects the openssl binary.
  --kms-wrap-command CMD  Operator KMS/HSM wrap command for kms-envelope (or
                          BACKUP_KMS_WRAP_COMMAND). Executed intentionally via
                          /bin/sh -c CMD. Contract: receives the raw 32-byte
                          DEK on stdin, writes wrapped key bytes (1..16384) to
                          stdout, exits 0; environment KMS_KEY_ID is set to
                          --kms-key-id. stdin/stderr are never logged; stderr
                          is captured and suppressed. Do not put secrets in
                          CMD; the DEK is never in argv or env.
  --kms-key-id ID         Key identifier exported as KMS_KEY_ID to the KMS
                          wrap command and recorded in .meta (or
                          BACKUP_KMS_KEY_ID; default: default). Must be a safe
                          identifier [A-Za-z0-9._:@-]+.
  --kms-unwrap-command CMD
                          Optional operator KMS/HSM unwrap command used only by
                          --offsite-verify-immutable to unwrap a kms-envelope
                          DEK from .meta and verify ciphertext_mac (or
                          BACKUP_KMS_UNWRAP_COMMAND). Same command contract as
                          restore_drill.sh: wrapped bytes on stdin, raw 32-byte
                          DEK on stdout; stderr suppressed.
  --mac-key-file FILE     Optional independent MAC key file (raw >=32 bytes,
                          regular non-symlink, owner-only mode such as 0600;
                          or BACKUP_MAC_KEY_FILE). When set, encrypt-then-MAC
                          uses the W230 independent-key construction (v3) and
                          .meta records mac_key_source=independent and
                          mac_key_id=<id>; otherwise the W226 derived MAC key
                          (v2) is used. The key value is never placed in argv,
                          logs, .meta, or reports. Recommended on its own
                          storage/device.
  --mac-kms-unwrap-command CMD
                          Optional operator KMS/HSM unwrap hook for the
                          independent MAC key (or
                          BACKUP_MAC_KMS_UNWRAP_COMMAND), mutual exclusive with
                          --mac-key-file. Executed via /bin/sh -c CMD with env
                          MAC_KEY_ID (--mac-key-id or default) and optional
                          envelope bytes on stdin (--mac-kms-envelope-file);
                          writes raw MAC key (>=32 bytes) to stdout; output is
                          captured to a private 0600 temp file and removed on
                          exit; stderr suppressed. No build-in KMS/HSM/cloud
                          client is provided.
  --mac-kms-envelope-file FILE
                          Optional key-envelope bytes piped to
                          --mac-kms-unwrap-command stdin (or
                          BACKUP_MAC_KMS_ENVELOPE_FILE).
  --mac-key-id ID         Optional MAC key identifier [A-Za-z0-9._:@-]+
                          recorded as mac_key_id and exported as MAC_KEY_ID to
                          the KMS unwrap hook (or BACKUP_MAC_KEY_ID). When
                          omitted, mac_key_id is a non-secret fingerprint
                          sha256:<first 16 hex of SHA-256(key)>.

Offsite copy (optional):
  --offsite-dir DIR       Copy the published dump and its .sha256/.meta
                          sidecars into DIR (or BACKUP_OFFSITE_DIR). Each file
                          is staged in DIR, fsynced, SHA-256 verified, then
                          atomically renamed; an existing differing file is
                          never overwritten. A verified replication record is
                          appended to DIR/offsite-manifest.tsv. The offsite
                          directory must differ from --output-dir.
  --offsite-keep N        Keep the N newest backups for this database in
                          --offsite-dir and prune older ones after a
                          successful verified replication (or
                          BACKUP_OFFSITE_KEEP). Requires --offsite-dir.
  --offsite-prune         Explicitly enable offsite pruning (requires
                          --offsite-keep N). Incompatible with
                          --offsite-immutable (fails closed).
  --offsite-immutable     WORM/immutable-style offsite mode (or
                          BACKUP_OFFSITE_IMMUTABLE=1). Requires --offsite-dir;
                          incompatible with --offsite-prune/--offsite-keep.
                          After verified publication of backup + .sha256 +
                          .meta, chmods all three 0444, fsyncs the directory,
                          and appends a record to immutable-manifest.tsv
                          (format pgrust-immutable-offsite-manifest-v2;
                          verified_at_utc, backup_file, sha256, bytes,
                          encryption, key_id, mode, mac_alg, ciphertext_mac).
                          Existing lines are validated and conflicting hashes
                          are refused; files are never deleted.
  --offsite-chattr        With --offsite-immutable, also attempt chattr +i on
                          the published backup and sidecars. Warns honestly if
                          chattr is unavailable/unsupported (files still 0444);
                          never applied to the append-only manifest.
  --offsite-verify-immutable
                          Standalone verification of DIR/immutable-manifest.tsv:
                          requires --offsite-dir; checks manifest format/entries,
                          file existence, no write bits, SHA-256/sidecar/meta
                          consistency, and that all backup sets and sidecars are
                          accounted for. For encrypted artifacts, requires
                          --passphrase-file (openssl-aes-256-cbc) or
                          --kms-unwrap-command (kms-envelope) and recomputes the
                          ciphertext HMAC-SHA256 over the authenticated
                          metadata + ciphertext; missing/mismatched MAC fails
                          closed. No database connection.

Environment:
  PG_BIN, PGHOST, PGPORT, PGUSER, PGDATABASE, PGPASSWORD, PGPASSFILE,
  BACKUP_DIR, BACKUP_COMPRESS, BACKUP_KEEP, BACKUP_ENCRYPT,
  BACKUP_ENCRYPT_PASSPHRASE_FILE, BACKUP_KMS_WRAP_COMMAND,
  BACKUP_KMS_UNWRAP_COMMAND, BACKUP_KMS_KEY_ID, BACKUP_MAC_KEY_FILE,
  BACKUP_MAC_KMS_UNWRAP_COMMAND, BACKUP_MAC_KMS_ENVELOPE_FILE,
  BACKUP_MAC_KEY_ID, BACKUP_OFFSITE_DIR, BACKUP_OFFSITE_KEEP,
  BACKUP_OFFSITE_IMMUTABLE, BACKUP_OFFSITE_CHATTR, OPENSSL_BIN are honored.
  The connection password and encryption passphrase are never printed. Set
  PGPASSFILE (mode 0600) or PGPASSWORD, or use --password-file.

Notes:
  - Requires PostgreSQL 18 pg_dump (major version mismatch is refused).
  - Dumps one database; cluster roles/globals are not included. Use official
    PostgreSQL 18 pg_dumpall --globals-only separately if needed.
  - Dump files contain sensitive data; umask 077 makes new files 0600.
  - Passphrase encryption uses OpenSSL AES-256-CBC/PBKDF2 with a key file;
    kms-envelope delegates wrapping to an operator-supplied KMS/HSM command
    (no built-in KMS/HSM/cloud client). Both encrypted modes add
    encrypt-then-MAC HMAC-SHA256 (mac_alg/ciphertext_mac in .meta) over the
    ciphertext and all other .meta lines. By default the MAC key is derived
    from the same passphrase or DEK (W226 v2); --mac-key-file or
    --mac-kms-unwrap-command enables an independent MAC key with domain
    separation (W230 v3, mac_key_source=independent/mac_key_id=<id>, immutable
    manifest v3), while legacy derived v2 artifacts remain accepted. There is
    no AEAD/GCM, no built-in external KMS/HSM client, and no automatic key
    rotation; legacy encrypted artifacts without a MAC are refused. None of
    this is a substitute for external key management, separate key storage, or
    cloud/object-lock offsite transport. Local 0444/chattr immutability is not
    a remote WORM guarantee.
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
    if [ -n "${KMS_TMP_DIR:-}" ] && [ -d "$KMS_TMP_DIR" ]; then
        rm -rf -- "$KMS_TMP_DIR"
    fi
    if [ -n "${MAC_TMP_DIR:-}" ] && [ -d "$MAC_TMP_DIR" ]; then
        rm -rf -- "$MAC_TMP_DIR"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    exit "$status"
}

need_value() {
    # $1 = option name, $2 = remaining argument count
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

normalize_bool() {
    # $1 = value, $2 = option/env name. Prints 0 or 1; returns 1 on invalid.
    case "$1" in
        1|true|TRUE|yes|YES|on|ON) printf '1\n' ;;
        0|false|FALSE|no|NO|off|OFF|'') printf '0\n' ;;
        *) return 1 ;;
    esac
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

parse_meta_mac_key_fields() {
    local meta=$1 label=$2
    local src src_count id id_count
    src_count=$(grep -c '^mac_key_source=' "$meta" 2>/dev/null || true)
    id_count=$(grep -c '^mac_key_id=' "$meta" 2>/dev/null || true)
    if [ "$src_count" -eq 0 ] && [ "$id_count" -eq 0 ]; then
        src=derived
        id=none
    elif [ "$src_count" -eq 1 ] && [ "$id_count" -eq 1 ]; then
        src=$(sed -n 's/^mac_key_source=//p' "$meta" | head -n 1 | tr -d '\r')
        id=$(sed -n 's/^mac_key_id=//p' "$meta" | head -n 1 | tr -d '\r')
    else
        die "metadata must contain mac_key_source and mac_key_id together or neither (source=$src_count id=$id_count): $meta ($label)"
    fi
    if ! mac_key_validate_meta "$src" "$id"; then
        die "$MAC_KEY_ERROR: $meta ($label)"
    fi
    META_MAC_KEY_SOURCE=$MAC_KEY_META_SOURCE
    META_MAC_KEY_ID=$MAC_KEY_META_ID
}

validate_meta_mac_fields() {
    local meta=$1 label=$2
    local count mac_alg cmac
    count=$(grep -c '^mac_alg=' "$meta" 2>/dev/null || true)
    [ "$count" -eq 1 ] || die "encrypted artifact is missing or has duplicate mac_alg in metadata (${count}): $meta ($label)"
    count=$(grep -c '^ciphertext_mac=' "$meta" 2>/dev/null || true)
    [ "$count" -eq 1 ] || die "encrypted artifact is missing or has duplicate ciphertext_mac in metadata (${count}): $meta ($label)"
    mac_alg=$(sed -n 's/^mac_alg=//p' "$meta" | head -n 1 | tr -d '\r')
    cmac=$(sed -n 's/^ciphertext_mac=//p' "$meta" | head -n 1 | tr -d '\r')
    [ "$mac_alg" = "$MAC_ALG" ] || die "unsupported mac_alg '$mac_alg' in metadata (expected $MAC_ALG): $meta ($label)"
    is_mac_hex "$cmac" || die "invalid ciphertext_mac in metadata (expected 64 hex): $meta ($label)"
    cmac=$(printf '%s' "$cmac" | tr 'A-F' 'a-f')
    printf '%s\n' "$cmac"
}

compute_backup_mac_from_context() {
    local key_file=$1 key_mode=$2 data_file=$3 label=$4
    local mac
    resolve_hmac_helper
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        [ -n "$MAC_KEY_RESOLVED_PATH" ] && [ -f "$MAC_KEY_RESOLVED_PATH" ] && [ -r "$MAC_KEY_RESOLVED_PATH" ] \
            || die "resolved independent MAC key material is missing or unreadable; no backup published"
        mac=$(perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" \
            --data "$data_file" --context-file -) \
            || die "failed to compute ciphertext HMAC-SHA256 for $label (no artifact published)"
    else
        mac=$(perl "$HMAC_HELPER" --key-file "$key_file" --key-mode "$key_mode" --data "$data_file" --context-file -) \
            || die "failed to compute ciphertext HMAC-SHA256 for $label (no artifact published)"
    fi
    is_mac_hex "$mac" || die "HMAC helper returned invalid ciphertext MAC for $label"
    printf '%s\n' "$mac"
}

verify_backup_artifact_mac() {
    local meta=$1 cipher=$2 label=$3
    local enc cmac mac_alg count key_file key_mode key_id wrapped tmpdir rc
    enc=$(sed -n 's/^encryption=//p' "$meta" | head -n 1 | tr -d '\r')
    if [ -z "$enc" ] || [ "$enc" = none ]; then
        return 0
    fi
    resolve_hmac_helper
    parse_meta_mac_key_fields "$meta" "$label"
    cmac=$(validate_meta_mac_fields "$meta" "$label") || exit 1
    if [ "$META_MAC_KEY_SOURCE" != "$MAC_KEY_RESOLVED_SOURCE" ]; then
        die "MAC key source mismatch for $label: metadata mac_key_source=$META_MAC_KEY_SOURCE but configured=$MAC_KEY_RESOLVED_SOURCE"
    fi
    if [ "$META_MAC_KEY_SOURCE" = independent ]; then
        if [ "$META_MAC_KEY_ID" != "$MAC_KEY_RESOLVED_ID" ]; then
            die "MAC key id mismatch for $label: metadata mac_key_id=$META_MAC_KEY_ID configured=$MAC_KEY_RESOLVED_ID"
        fi
        if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
            | perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" \
                --data "$cipher" --context-file - --check "$cmac" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed for $label (wrong MAC key or tampered ciphertext/metadata)"
        fi
        return 0
    fi
    case "$enc" in
        openssl-aes-256-cbc)
            [ -n "$PASSPHRASE_FILE" ] || die "encrypted artifact requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE to verify ciphertext MAC: $label"
            if [ -L "$PASSPHRASE_FILE" ] || [ ! -f "$PASSPHRASE_FILE" ] || [ ! -r "$PASSPHRASE_FILE" ]; then
                die "passphrase file is missing, unreadable, or a symlink: $PASSPHRASE_FILE"
            fi
            IFS= read -r first_line < "$PASSPHRASE_FILE" || true
            [ -n "${first_line:-}" ] || die "passphrase file first line is empty: $PASSPHRASE_FILE"
            unset first_line
            key_file=$PASSPHRASE_FILE
            key_mode=passphrase
            ;;
        kms-envelope)
            [ -n "$KMS_UNWRAP_COMMAND" ] || die "kms-envelope artifact requires --kms-unwrap-command CMD or BACKUP_KMS_UNWRAP_COMMAND to verify ciphertext MAC: $label"
            [ -n "$OPENSSL_BIN" ] || {
                if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
                    die "openssl not found on PATH; cannot decode wrapped_dek for MAC verification"
                fi
            }
            key_id=$(sed -n 's/^kms_key_id=//p' "$meta" | head -n 1 | tr -d '\r')
            wrapped=$(sed -n 's/^wrapped_dek=//p' "$meta" | head -n 1 | tr -d '\r')
            [ -n "$key_id" ] && [ -n "$wrapped" ] || die "kms-envelope metadata missing kms_key_id/wrapped_dek: $meta ($label)"
            tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-mac.XXXXXX") || die "cannot create private MAC verification directory"
            chmod 700 "$tmpdir" || die "cannot secure private MAC verification directory"
            MAC_TMP_DIR=$tmpdir
            if ! printf '%s' "$wrapped" | "$OPENSSL_BIN" base64 -d -A > "$tmpdir/wrapped.bin" 2>/dev/null; then
                die "failed to decode wrapped_dek for MAC verification: $meta ($label)"
            fi
            : > "$tmpdir/dek.bin" || die "cannot create private DEK verification file"
            chmod 600 "$tmpdir/dek.bin" 2>/dev/null || true
            set +e
            ( ulimit -f 128 2>/dev/null || true; KMS_KEY_ID="$key_id" /bin/sh -c "$KMS_UNWRAP_COMMAND" ) \
                < "$tmpdir/wrapped.bin" > "$tmpdir/dek.bin" 2> "$tmpdir/unwrap.log"
            rc=$?
            set -e
            rm -f -- "$tmpdir/wrapped.bin" "$tmpdir/unwrap.log"
            if [ "$rc" -ne 0 ]; then
                rm -rf -- "$tmpdir"
                MAC_TMP_DIR=""
                die "kms unwrap command failed while verifying ciphertext MAC (key_id=$key_id): $label"
            fi
            [ "$(wc -c < "$tmpdir/dek.bin" | tr -d ' ')" = 32 ] || {
                rm -rf -- "$tmpdir"
                MAC_TMP_DIR=""
                die "kms unwrap command returned wrong DEK size while verifying MAC: $label"
            }
            key_file="$tmpdir/dek.bin"
            key_mode=raw
            ;;
        *)
            die "unsupported encryption '$enc' in metadata: $meta ($label)"
            ;;
    esac
    if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
        | perl "$HMAC_HELPER" --key-file "$key_file" --key-mode "$key_mode" \
            --data "$cipher" --context-file - --check "$cmac" >/dev/null 2>&1; then
        if [ -n "${tmpdir:-}" ] && [ -d "$tmpdir" ]; then
            rm -rf -- "$tmpdir"
            MAC_TMP_DIR=""
        fi
        die "ciphertext MAC verification failed for $label (wrong passphrase/key or tampered ciphertext/metadata)"
    fi
    if [ -n "${tmpdir:-}" ] && [ -d "$tmpdir" ]; then
        rm -rf -- "$tmpdir"
        MAC_TMP_DIR=""
    fi
    return 0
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

ensure_readonly_file() {
    local path=$1 mode
    if [ -L "$path" ]; then
        die "refusing to mark symlink read-only: $path"
    fi
    [ -f "$path" ] || die "cannot mark missing/non-regular file read-only: $path"
    mode=$(file_mode "$path") || die "cannot stat file: $path"
    case "$mode" in
        444|0444) ;;
        *)
            if mode_has_write_bits "$mode"; then
                chmod 0444 "$path" || die "cannot chmod 0444 immutable offsite file: $path"
            else
                # Already read-only (for example 0400) but normalize immutable
                # offsite artifacts to exactly 0444 when permitted.
                chmod 0444 "$path" 2>/dev/null || true
            fi
            ;;
    esac
    mode=$(file_mode "$path") || die "cannot stat file: $path"
    if mode_has_write_bits "$mode"; then
        die "immutable offsite file still has write bits (mode $mode): $path"
    fi
}

immutable_manifest_validate_entries() {
    local dir=$1 verify_mac=${2:-0}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME"
    local first_line line line_no=0 tab=$'\t' re fmt_version
    local f_base f_sha f_bytes f_enc f_key f_mode f_mac_alg f_cmac f_source f_id
    local f_sha_lc f_mode_num path actual_mode actual_sha actual_bytes
    local sha_side meta_side sf sf_mode count side_line m_fmt m_file m_sha m_bytes m_enc m_cipher m_kdf m_iter m_digest m_key m_scheme m_wrapped m_sha_lc m_mac_alg m_cmac meta_cmac
    IMMUTABLE_ENTRY_COUNT=0
    IMMUTABLE_SEEN_BASES=""
    if [ -L "$manifest" ]; then
        die "immutable manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "immutable manifest does not exist: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "immutable manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$IMMUTABLE_FORMAT")
            fmt_version=2
            IMMUTABLE_FORMAT_ACTIVE=$IMMUTABLE_FORMAT
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}(none|openssl-aes-256-cbc|kms-envelope)${tab}([^${tab}]+)${tab}(0?[0-7]{4})${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=$IMMUTABLE_FORMAT_V3")
            fmt_version=3
            IMMUTABLE_FORMAT_ACTIVE=$IMMUTABLE_FORMAT_V3
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}(none|openssl-aes-256-cbc|kms-envelope)${tab}([^${tab}]+)${tab}(0?[0-7]{4})${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            die "invalid immutable manifest header (expected '# format=$IMMUTABLE_FORMAT' or '# format=$IMMUTABLE_FORMAT_V3'): $manifest"
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [[ ! "$line" =~ $re ]]; then
            die "invalid immutable manifest record at line $line_no: $manifest"
        fi
        f_base=${BASH_REMATCH[2]}
        f_sha=${BASH_REMATCH[3]}
        f_bytes=${BASH_REMATCH[4]}
        f_enc=${BASH_REMATCH[5]}
        f_key=${BASH_REMATCH[6]}
        f_mode=${BASH_REMATCH[7]}
        f_mac_alg=${BASH_REMATCH[8]}
        f_cmac=${BASH_REMATCH[9]}
        if [ "$fmt_version" -eq 3 ]; then
            f_source=${BASH_REMATCH[10]}
            f_id=${BASH_REMATCH[11]}
        else
            f_source=derived
            f_id=none
        fi
        case "$f_base" in
            /*|*/*|.|..|.*)
                die "invalid backup_file '$f_base' in immutable manifest line $line_no: $manifest"
                ;;
            *.dump|*.dump.enc) ;;
            *)
                die "unsupported backup_file '$f_base' in immutable manifest line $line_no: $manifest"
                ;;
        esac
        case "$f_key" in
            ''|*[!A-Za-z0-9._:@-]*)
                die "invalid key_id '$f_key' in immutable manifest line $line_no: $manifest"
                ;;
        esac
        if [ "$f_enc" = kms-envelope ]; then
            if [ "$f_key" = none ]; then
                die "kms-envelope immutable record must have a non-'none' key_id: $f_base"
            fi
        elif [ "$f_key" != none ]; then
            die "non-KMS immutable record must use key_id=none: $f_base"
        fi
        case "$f_enc" in
            none)
                if [ "$f_mac_alg" != none ] || [ "$f_cmac" != none ]; then
                    die "unencrypted immutable record must use mac_alg=none ciphertext_mac=none: $f_base"
                fi
                if [ "$fmt_version" -eq 3 ] && { [ "$f_source" != none ] || [ "$f_id" != none ]; }; then
                    die "unencrypted immutable v3 record must use mac_key_source=none mac_key_id=none: $f_base"
                fi
                ;;
            openssl-aes-256-cbc|kms-envelope)
                if [ "$f_mac_alg" != "$MAC_ALG" ] || ! is_mac_hex "$f_cmac"; then
                    die "encrypted immutable record has missing/invalid mac_alg or ciphertext_mac: $f_base"
                fi
                f_cmac=$(printf '%s' "$f_cmac" | tr 'A-F' 'a-f')
                mac_key_validate_meta "$f_source" "$f_id" || die "invalid immutable manifest MAC key fields for '$f_base': $MAC_KEY_ERROR"
                f_source=$MAC_KEY_META_SOURCE
                f_id=$MAC_KEY_META_ID
                ;;
        esac
        if grep -Fqx -- "$f_base" <<< "$IMMUTABLE_SEEN_BASES"; then
            die "duplicate immutable manifest record for '$f_base': $manifest"
        fi
        IMMUTABLE_SEEN_BASES="${IMMUTABLE_SEEN_BASES}${f_base}"$'\n'
        f_sha_lc=$(printf '%s' "$f_sha" | tr 'A-F' 'a-f')
        f_mode_num=$((8#$f_mode))
        if [ $((f_mode_num & 8#222)) -ne 0 ]; then
            die "immutable manifest record has write bits (mode $f_mode) for '$f_base': $manifest"
        fi
        path="$dir/$f_base"
        if [ -L "$path" ]; then
            die "immutable manifest entry is a symlink: $path"
        fi
        if [ ! -f "$path" ] || [ ! -r "$path" ]; then
            die "immutable manifest entry file is missing or not readable: $path"
        fi
        actual_mode=$(file_mode "$path") || die "cannot stat immutable file: $path"
        if mode_has_write_bits "$actual_mode"; then
            die "immutable file has write bits (mode $actual_mode): $path"
        fi
        actual_sha=$(sha256_file "$path") || die "failed to hash immutable file: $path"
        actual_sha=$(printf '%s' "$actual_sha" | tr 'A-F' 'a-f')
        if [ "$actual_sha" != "$f_sha_lc" ]; then
            die "immutable manifest sha256 mismatch for '$f_base': manifest=$f_sha_lc actual=$actual_sha"
        fi
        actual_bytes=$(wc -c < "$path" | tr -d ' ')
        if [ "$actual_bytes" != "$f_bytes" ]; then
            die "immutable manifest bytes mismatch for '$f_base': manifest=$f_bytes actual=$actual_bytes"
        fi
        sha_side="$path.sha256"
        meta_side="$path.meta"
        for sf in "$sha_side" "$meta_side"; do
            if [ -L "$sf" ]; then
                die "immutable sidecar is a symlink: $sf"
            fi
            if [ ! -f "$sf" ] || [ ! -r "$sf" ]; then
                die "immutable sidecar is missing or not readable: $sf"
            fi
            sf_mode=$(file_mode "$sf") || die "cannot stat immutable sidecar: $sf"
            if mode_has_write_bits "$sf_mode"; then
                die "immutable sidecar has write bits (mode $sf_mode): $sf"
            fi
        done
        count=$(awk 'NF { n++ } END { print n + 0 }' "$sha_side")
        if [ "$count" -ne 1 ]; then
            die "immutable checksum sidecar must contain exactly one non-empty line: $sha_side"
        fi
        side_line=$(awk 'NR == 1 { print; exit }' "$sha_side")
        if [[ ! "$side_line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
            die "invalid immutable checksum sidecar format: $sha_side"
        fi
        m_sha_lc=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f')
        if [ "${BASH_REMATCH[2]}" != "$f_base" ] || [ "$m_sha_lc" != "$f_sha_lc" ]; then
            die "immutable checksum sidecar does not match manifest entry for '$f_base': $sha_side"
        fi
        m_fmt=$(sed -n 's/^format=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_file=$(sed -n 's/^backup_file=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_sha=$(sed -n 's/^sha256=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_bytes=$(sed -n 's/^dump_bytes=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_enc=$(sed -n 's/^encryption=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_cipher=$(sed -n 's/^cipher=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_kdf=$(sed -n 's/^kdf=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_iter=$(sed -n 's/^kdf_iter=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_digest=$(sed -n 's/^kdf_digest=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_key=$(sed -n 's/^kms_key_id=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_scheme=$(sed -n 's/^kms_wrap_scheme=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_wrapped=$(sed -n 's/^wrapped_dek=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_mac_alg=$(sed -n 's/^mac_alg=//p' "$meta_side" | head -n 1 | tr -d '\r')
        m_cmac=$(sed -n 's/^ciphertext_mac=//p' "$meta_side" | head -n 1 | tr -d '\r')
        if [ "$m_fmt" != pgrust-backup-metadata-v1 ] || [ "$m_file" != "$f_base" ]; then
            die "immutable metadata sidecar format/backup_file mismatch: $meta_side"
        fi
        m_sha_lc=$(printf '%s' "$m_sha" | tr 'A-F' 'a-f')
        if [ "$m_sha_lc" != "$f_sha_lc" ] || [ "$m_bytes" != "$f_bytes" ]; then
            die "immutable metadata sidecar sha256/dump_bytes mismatch: $meta_side"
        fi
        case "$f_enc" in
            none)
                if [ -n "$m_enc" ] && [ "$m_enc" != none ]; then
                    die "immutable metadata declares encryption='$m_enc' but manifest says none: $meta_side"
                fi
                if [ -n "$m_mac_alg" ] || [ -n "$m_cmac" ]; then
                    die "unencrypted immutable metadata unexpectedly declares MAC fields: $meta_side"
                fi
                ;;
            openssl-aes-256-cbc)
                if [ "$m_enc" != "$f_enc" ] || [ "$m_cipher" != aes-256-cbc ] || [ "$m_kdf" != pbkdf2 ] || [ "$m_iter" != 200000 ] || [ "$m_digest" != sha256 ]; then
                    die "immutable metadata encryption fields do not match manifest: $meta_side"
                fi
                parse_meta_mac_key_fields "$meta_side" "$f_base"
                if [ "$META_MAC_KEY_SOURCE" != "$f_source" ] || [ "$META_MAC_KEY_ID" != "$f_id" ]; then
                    die "immutable metadata MAC key source/id do not match immutable manifest for '$f_base': $meta_side"
                fi
                meta_cmac=$(validate_meta_mac_fields "$meta_side" "$f_base") || exit 1
                if [ "$m_mac_alg" != "$MAC_ALG" ] || [ "$meta_cmac" != "$f_cmac" ]; then
                    die "immutable metadata MAC fields do not match immutable manifest for '$f_base': $meta_side"
                fi
                ;;
            kms-envelope)
                if [ "$m_enc" != "$f_enc" ] || [ "$m_cipher" != aes-256-cbc ] || [ "$m_kdf" != pbkdf2 ] || [ "$m_iter" != 200000 ] || [ "$m_digest" != sha256 ]; then
                    die "immutable metadata kms-envelope fields do not match manifest: $meta_side"
                fi
                if [ "$m_key" != "$f_key" ]; then
                    die "immutable metadata kms_key_id '$m_key' does not match manifest key_id '$f_key': $meta_side"
                fi
                if [ "$m_scheme" != "$KMS_WRAP_SCHEME" ] || [ -z "$m_wrapped" ]; then
                    die "immutable metadata kms_wrap_scheme/wrapped_dek invalid: $meta_side"
                fi
                parse_meta_mac_key_fields "$meta_side" "$f_base"
                if [ "$META_MAC_KEY_SOURCE" != "$f_source" ] || [ "$META_MAC_KEY_ID" != "$f_id" ]; then
                    die "immutable metadata MAC key source/id do not match immutable manifest for '$f_base': $meta_side"
                fi
                meta_cmac=$(validate_meta_mac_fields "$meta_side" "$f_base") || exit 1
                if [ "$m_mac_alg" != "$MAC_ALG" ] || [ "$meta_cmac" != "$f_cmac" ]; then
                    die "immutable metadata MAC fields do not match immutable manifest for '$f_base': $meta_side"
                fi
                ;;
        esac
        if [ "$verify_mac" -eq 1 ] && [ "$f_enc" != none ]; then
            verify_backup_artifact_mac "$meta_side" "$path" "$f_base"
        fi
        IMMUTABLE_ENTRY_COUNT=$((IMMUTABLE_ENTRY_COUNT + 1))
    done < "$manifest"
    if [ "$IMMUTABLE_ENTRY_COUNT" -lt 1 ]; then
        die "immutable manifest has no records: $manifest"
    fi
}

immutable_precheck_conflict() {
    local dir=$1 base=$2 sha=$3 bytes=$4 enc=$5 key_id=$6 mac_alg=${7:-none} cmac=${8:-none} source=${9:-derived} id=${10:-none}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME"
    local existing e_sha e_bytes e_enc e_key e_mac_alg e_cmac e_source e_id e_sha_lc sha_lc cmac_lc
    IMMUTABLE_RECORD_EXISTS=0
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
        return 0
    fi
    IMMUTABLE_FORMAT_ACTIVE=""
    immutable_manifest_validate_entries "$dir" 0
    existing=$(awk -F '\t' -v b="$base" '!/^#/ && $2 == b { print; exit }' "$manifest")
    if [ -n "$existing" ]; then
        e_source=""
        e_id=""
        IFS=$'\t' read -r _ _ e_sha e_bytes e_enc e_key _ e_mac_alg e_cmac e_source e_id <<< "$existing"
        if [ "$IMMUTABLE_FORMAT_ACTIVE" = "$IMMUTABLE_FORMAT" ]; then
            e_source=derived
            e_id=none
        fi
        e_sha_lc=$(printf '%s' "$e_sha" | tr 'A-F' 'a-f')
        sha_lc=$(printf '%s' "$sha" | tr 'A-F' 'a-f')
        e_cmac=$(printf '%s' "$e_cmac" | tr 'A-F' 'a-f')
        cmac_lc=$(printf '%s' "$cmac" | tr 'A-F' 'a-f')
        if [ "$e_sha_lc" != "$sha_lc" ] || [ "$e_bytes" != "$bytes" ] || [ "$e_enc" != "$enc" ] || [ "$e_key" != "$key_id" ] || [ "$e_mac_alg" != "$mac_alg" ] || [ "$e_cmac" != "$cmac_lc" ] \
            || { [ "$enc" != none ] && { [ "$e_source" != "$source" ] || [ "$e_id" != "$id" ]; }; }; then
            die "conflicting immutable manifest entry for '$base' (manifest sha256=$e_sha_lc bytes=$e_bytes encryption=$e_enc key_id=$e_key mac_alg=$e_mac_alg ciphertext_mac=$e_cmac mac_key_source=$e_source mac_key_id=$e_id; new sha256=$sha_lc bytes=$bytes encryption=$enc key_id=$key_id mac_alg=$mac_alg ciphertext_mac=$cmac_lc mac_key_source=$source mac_key_id=$id); refusing to overwrite immutable record"
        fi
        IMMUTABLE_RECORD_EXISTS=1
    elif [ "$IMMUTABLE_FORMAT_ACTIVE" = "$IMMUTABLE_FORMAT" ] && [ "$source" = independent ]; then
        die "existing immutable manifest uses '$IMMUTABLE_FORMAT' without MAC key source/id columns; cannot append independent MAC-key record (use a new offsite directory or migrate): $manifest"
    fi
}

immutable_append_record() {
    local dir=$1 base=$2 sha=$3 bytes=$4 enc=$5 key_id=$6 mode=$7 mac_alg=$8 cmac=$9 source=${10:-derived} id=${11:-none}
    local manifest="$dir/$IMMUTABLE_MANIFEST_NAME" verified_at existing_fmt
    if [ -L "$manifest" ]; then
        die "immutable manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        if [ "$source" = independent ]; then
            {
                printf '# format=%s\n' "$IMMUTABLE_FORMAT_V3"
                printf '# verified_at_utc\tbackup_file\tsha256\tbytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            } > "$manifest" || die "cannot create immutable manifest: $manifest"
        else
            printf '# format=%s\n' "$IMMUTABLE_FORMAT" > "$manifest" || die "cannot create immutable manifest: $manifest"
        fi
        chmod 600 "$manifest" 2>/dev/null || true
    fi
    IFS= read -r existing_fmt < "$manifest" || true
    if [ "$existing_fmt" = "# format=$IMMUTABLE_FORMAT_V3" ]; then
        verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$base" "$sha" "$bytes" "$enc" "$key_id" "$mode" "$mac_alg" "$cmac" "$source" "$id" >> "$manifest" \
            || die "cannot append immutable manifest record: $manifest"
    elif [ "$existing_fmt" = "# format=$IMMUTABLE_FORMAT" ]; then
        if [ "$source" = independent ]; then
            die "existing immutable manifest uses '$IMMUTABLE_FORMAT' without MAC key source/id columns; cannot append independent MAC-key record: $manifest"
        fi
        verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$verified_at" "$base" "$sha" "$bytes" "$enc" "$key_id" "$mode" "$mac_alg" "$cmac" >> "$manifest" \
            || die "cannot append immutable manifest record: $manifest"
    else
        die "invalid immutable manifest header: $manifest"
    fi
    fsync_path "$manifest" || die "failed to fsync immutable manifest: $manifest"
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

run_kms_command() {
    # $1=label $2=command string $3=key_id $4=stdin file $5=stdout file
    # Returns 0 on exit 0; output size is checked by callers. stderr is
    # captured to a private temp file and never printed (may be sensitive).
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

verify_immutable_directory() {
    local dir=$1 manifest="$1/$IMMUTABLE_MANIFEST_NAME"
    local list path base
    if [ -L "$dir" ]; then
        die "immutable offsite directory is a symlink: $dir"
    fi
    if [ ! -d "$dir" ]; then
        die "immutable offsite directory does not exist or is not a directory: $dir"
    fi
    if [ -L "$manifest" ]; then
        die "immutable manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "immutable manifest not found: $manifest"
    fi
    immutable_manifest_validate_entries "$dir" 1
    list=$(find "$dir" -maxdepth 1 \( -name '*.dump' -o -name '*.dump.enc' \) -print 2>/dev/null | LC_ALL=C sort) || die "failed to enumerate immutable backups in $dir"
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            .*) continue ;;
        esac
        if ! grep -Fqx -- "$base" <<< "$IMMUTABLE_SEEN_BASES"; then
            die "unaccounted backup file in immutable directory (not in immutable-manifest.tsv): $path"
        fi
    done <<EOF
$list
EOF
    list=$(find "$dir" -maxdepth 1 \( -name '*.dump.sha256' -o -name '*.dump.meta' -o -name '*.dump.enc.sha256' -o -name '*.dump.enc.meta' \) -print 2>/dev/null | LC_ALL=C sort) || die "failed to enumerate immutable sidecars in $dir"
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            *.sha256) base=${base%.sha256} ;;
            *.meta) base=${base%.meta} ;;
        esac
        if ! grep -Fqx -- "$base" <<< "$IMMUTABLE_SEEN_BASES"; then
            die "unaccounted sidecar in immutable directory (not in immutable-manifest.tsv): $path"
        fi
    done <<EOF
$list
EOF
    info "immutable verify OK: entries=$IMMUTABLE_ENTRY_COUNT dir=$dir"
}

while [ $# -gt 0 ]; do
    case "$1" in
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
            shift 2
            ;;
        --host=*)
            HOST=${1#*=}
            shift
            ;;
        --port)
            need_value "$1" "$#"
            PORT=$2
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
            shift
            ;;
        --user)
            need_value "$1" "$#"
            DBUSER=$2
            shift 2
            ;;
        --user=*)
            DBUSER=${1#*=}
            shift
            ;;
        --db)
            need_value "$1" "$#"
            DB=$2
            shift 2
            ;;
        --db=*)
            DB=${1#*=}
            shift
            ;;
        --output-dir)
            need_value "$1" "$#"
            OUTPUT_DIR=$2
            shift 2
            ;;
        --output-dir=*)
            OUTPUT_DIR=${1#*=}
            shift
            ;;
        --compress)
            need_value "$1" "$#"
            COMPRESS=$2
            shift 2
            ;;
        --compress=*)
            COMPRESS=${1#*=}
            shift
            ;;
        --keep)
            need_value "$1" "$#"
            KEEP=$2
            PRUNE=1
            shift 2
            ;;
        --keep=*)
            KEEP=${1#*=}
            PRUNE=1
            shift
            ;;
        --prune)
            PRUNE=1
            shift
            ;;
        --encrypt)
            need_value "$1" "$#"
            ENCRYPT_MODE=$2
            ENCRYPT_ARG_SET=1
            shift 2
            ;;
        --encrypt=*)
            ENCRYPT_MODE=${1#*=}
            ENCRYPT_ARG_SET=1
            shift
            ;;
        --passphrase-file)
            need_value "$1" "$#"
            PASSPHRASE_FILE=$2
            PASSPHRASE_ARG_SET=1
            shift 2
            ;;
        --passphrase-file=*)
            PASSPHRASE_FILE=${1#*=}
            PASSPHRASE_ARG_SET=1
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
        --offsite-keep)
            need_value "$1" "$#"
            OFFSITE_KEEP=$2
            OFFSITE_PRUNE=1
            shift 2
            ;;
        --offsite-keep=*)
            OFFSITE_KEEP=${1#*=}
            OFFSITE_PRUNE=1
            shift
            ;;
        --offsite-prune)
            OFFSITE_PRUNE=1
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
        --offsite-verify-immutable)
            VERIFY_IMMUTABLE=1
            shift
            ;;
        --kms-wrap-command)
            need_value "$1" "$#"
            KMS_WRAP_COMMAND=$2
            KMS_WRAP_ARG_SET=1
            shift 2
            ;;
        --kms-wrap-command=*)
            KMS_WRAP_COMMAND=${1#*=}
            KMS_WRAP_ARG_SET=1
            shift
            ;;
        --kms-key-id)
            need_value "$1" "$#"
            KMS_KEY_ID=$2
            KMS_KEY_ARG_SET=1
            shift 2
            ;;
        --kms-key-id=*)
            KMS_KEY_ID=${1#*=}
            KMS_KEY_ARG_SET=1
            shift
            ;;
        --kms-unwrap-command)
            need_value "$1" "$#"
            KMS_UNWRAP_COMMAND=$2
            KMS_UNWRAP_ARG_SET=1
            shift 2
            ;;
        --kms-unwrap-command=*)
            KMS_UNWRAP_COMMAND=${1#*=}
            KMS_UNWRAP_ARG_SET=1
            shift
            ;;
        --mac-key-file)
            need_value "$1" "$#"
            MAC_KEY_FILE=$2
            MAC_KEY_ARG_SET=1
            shift 2
            ;;
        --mac-key-file=*)
            MAC_KEY_FILE=${1#*=}
            MAC_KEY_ARG_SET=1
            shift
            ;;
        --mac-kms-unwrap-command)
            need_value "$1" "$#"
            MAC_KMS_UNWRAP_COMMAND=$2
            MAC_KMS_ARG_SET=1
            shift 2
            ;;
        --mac-kms-unwrap-command=*)
            MAC_KMS_UNWRAP_COMMAND=${1#*=}
            MAC_KMS_ARG_SET=1
            shift
            ;;
        --mac-kms-envelope-file)
            need_value "$1" "$#"
            MAC_KMS_ENVELOPE_FILE=$2
            MAC_ENVELOPE_ARG_SET=1
            shift 2
            ;;
        --mac-kms-envelope-file=*)
            MAC_KMS_ENVELOPE_FILE=${1#*=}
            MAC_ENVELOPE_ARG_SET=1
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
        --dry-run|--check)
            DRY_RUN=1
            shift
            ;;
        --password-file)
            need_value "$1" "$#"
            PASSWORD_FILE=$2
            shift 2
            ;;
        --password-file=*)
            PASSWORD_FILE=${1#*=}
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

# --- Validate arguments -----------------------------------------------------

if ! OFFSITE_IMMUTABLE=$(normalize_bool "$OFFSITE_IMMUTABLE" BACKUP_OFFSITE_IMMUTABLE 2>/dev/null) || [ -z "$OFFSITE_IMMUTABLE" ]; then
    usage_error "BACKUP_OFFSITE_IMMUTABLE must be boolean (0/1)"
fi
if ! OFFSITE_CHATTR=$(normalize_bool "$OFFSITE_CHATTR" BACKUP_OFFSITE_CHATTR 2>/dev/null) || [ -z "$OFFSITE_CHATTR" ]; then
    usage_error "BACKUP_OFFSITE_CHATTR must be boolean (0/1)"
fi

if [ "$KMS_UNWRAP_ARG_SET" -eq 1 ] && [ "$VERIFY_IMMUTABLE" -ne 1 ]; then
    usage_error "--kms-unwrap-command is only valid with --offsite-verify-immutable"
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

if [ "$VERIFY_IMMUTABLE" -eq 1 ]; then
    [ -n "$OFFSITE_DIR" ] || usage_error "--offsite-verify-immutable requires --offsite-dir DIR (or BACKUP_OFFSITE_DIR)"
    if [ "$PRUNE" -eq 1 ] || [ "$OFFSITE_PRUNE" -eq 1 ]; then
        usage_error "--offsite-verify-immutable cannot be combined with prune options"
    fi
    if [ ! -e "$OFFSITE_DIR" ] || [ ! -d "$OFFSITE_DIR" ]; then
        die "offsite directory does not exist or is not a directory: $OFFSITE_DIR"
    fi
    if ! mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT"; then
        die "$MAC_KEY_ERROR"
    fi
    VERIFY_DIR=$(cd "$OFFSITE_DIR" && pwd -P) || die "cannot resolve offsite directory: $OFFSITE_DIR"
    verify_immutable_directory "$VERIFY_DIR"
    exit 0
fi

[ -n "$DB" ] || usage_error "missing --db DB (or PGDATABASE)"
[ -n "$OUTPUT_DIR" ] || usage_error "missing --output-dir DIR (or BACKUP_DIR)"

if [ -n "$PORT" ]; then
    case "$PORT" in
        ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
fi

if [ -n "$KEEP" ]; then
    case "$KEEP" in
        ''|*[!0-9]*) usage_error "--keep must be a positive integer" ;;
    esac
    if [ "$KEEP" -lt 1 ]; then
        usage_error "--keep must be >= 1"
    fi
fi

if [ "$PRUNE" -eq 1 ] && [ -z "$KEEP" ]; then
    usage_error "--prune requires --keep N (or BACKUP_KEEP)"
fi

if [ -n "$OFFSITE_KEEP" ]; then
    OFFSITE_PRUNE=1
    case "$OFFSITE_KEEP" in
        ''|*[!0-9]*) usage_error "--offsite-keep must be a positive integer" ;;
    esac
    if [ "$OFFSITE_KEEP" -lt 1 ]; then
        usage_error "--offsite-keep must be >= 1"
    fi
fi

if [ "$OFFSITE_PRUNE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "--offsite-prune/--offsite-keep requires --offsite-dir DIR (or BACKUP_OFFSITE_DIR)"
fi

if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "--offsite-immutable requires --offsite-dir DIR (or BACKUP_OFFSITE_DIR)"
fi
if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ "$OFFSITE_PRUNE" -eq 1 ]; then
    usage_error "--offsite-immutable is incompatible with --offsite-prune/--offsite-keep (immutable offsite objects are never deleted)"
fi
if [ "$OFFSITE_CHATTR" -eq 1 ] && [ "$OFFSITE_IMMUTABLE" -eq 0 ]; then
    usage_error "--offsite-chattr requires --offsite-immutable"
fi
if [ "$OFFSITE_PRUNE" -eq 1 ] && [ -z "$OFFSITE_KEEP" ] && [ "$OFFSITE_IMMUTABLE" -eq 0 ]; then
    usage_error "--offsite-prune requires --offsite-keep N (or BACKUP_OFFSITE_KEEP)"
fi

case "$ENCRYPT_MODE" in
    none)
        if [ "$PASSPHRASE_ARG_SET" -eq 1 ]; then
            usage_error "--passphrase-file is only valid with --encrypt openssl-aes-256-cbc or auto"
        fi
        if [ "$KMS_WRAP_ARG_SET" -eq 1 ]; then
            usage_error "--kms-wrap-command is only valid with --encrypt kms-envelope or auto"
        fi
        if [ "$KMS_KEY_ARG_SET" -eq 1 ]; then
            usage_error "--kms-key-id is only valid with --encrypt kms-envelope or auto"
        fi
        if [ -n "$PASSPHRASE_FILE" ] && [ "$ENCRYPT_ARG_SET" -eq 0 ]; then
            usage_error "BACKUP_ENCRYPT_PASSPHRASE_FILE is set but encryption is disabled; set --encrypt openssl-aes-256-cbc or auto (or BACKUP_ENCRYPT)"
        fi
        if [ -n "$KMS_WRAP_COMMAND" ] && [ "$ENCRYPT_ARG_SET" -eq 0 ]; then
            usage_error "BACKUP_KMS_WRAP_COMMAND is set but encryption is disabled; set --encrypt kms-envelope or auto (or BACKUP_ENCRYPT)"
        fi
        if [ -n "$MAC_KEY_FILE" ] || [ -n "$MAC_KMS_UNWRAP_COMMAND" ] || [ -n "$MAC_KMS_ENVELOPE_FILE" ] || [ -n "$MAC_KEY_ID_OPT" ] \
            || [ "$MAC_KEY_ARG_SET" -eq 1 ] || [ "$MAC_KMS_ARG_SET" -eq 1 ] || [ "$MAC_ENVELOPE_ARG_SET" -eq 1 ] || [ "$MAC_KEY_ID_ARG_SET" -eq 1 ]; then
            usage_error "independent MAC key options (--mac-key-file/--mac-kms-unwrap-command/--mac-key-id) require encryption to be enabled"
        fi
        RESOLVED_ENCRYPT=none
        ;;
    auto)
        if [ -n "$KMS_WRAP_COMMAND" ]; then
            RESOLVED_ENCRYPT=kms-envelope
        elif [ -n "$PASSPHRASE_FILE" ]; then
            RESOLVED_ENCRYPT=openssl-aes-256-cbc
        else
            die "--encrypt auto requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE (or --kms-wrap-command CMD / BACKUP_KMS_WRAP_COMMAND for kms-envelope)"
        fi
        ;;
    openssl-aes-256-cbc)
        if [ -z "$PASSPHRASE_FILE" ]; then
            die "--encrypt openssl-aes-256-cbc requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE"
        fi
        RESOLVED_ENCRYPT=openssl-aes-256-cbc
        ;;
    kms-envelope)
        if [ -z "$KMS_WRAP_COMMAND" ]; then
            die "--encrypt kms-envelope requires --kms-wrap-command CMD or BACKUP_KMS_WRAP_COMMAND"
        fi
        RESOLVED_ENCRYPT=kms-envelope
        ;;
    *)
        usage_error "--encrypt must be one of: none, auto, openssl-aes-256-cbc, kms-envelope"
        ;;
esac

if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
    if [ "$PASSPHRASE_ARG_SET" -eq 1 ]; then
        usage_error "--passphrase-file is not valid with --encrypt kms-envelope (use --kms-wrap-command)"
    fi
    case "$KMS_KEY_ID" in
        ''|*[!A-Za-z0-9._:@-]*)
            usage_error "--kms-key-id/BACKUP_KMS_KEY_ID must be a non-empty identifier [A-Za-z0-9._:@-]+"
            ;;
    esac
    if [ "${#KMS_KEY_ID}" -gt 256 ]; then
        usage_error "--kms-key-id/BACKUP_KMS_KEY_ID is too long (max 256 characters)"
    fi
    KEY_ID_IMMUTABLE=$KMS_KEY_ID
elif [ "$RESOLVED_ENCRYPT" = openssl-aes-256-cbc ]; then
    [ -e "$PASSPHRASE_FILE" ] || die "passphrase file does not exist: $PASSPHRASE_FILE"
    [ -f "$PASSPHRASE_FILE" ] || die "passphrase file is not a regular file: $PASSPHRASE_FILE"
    [ -r "$PASSPHRASE_FILE" ] || die "passphrase file is not readable: $PASSPHRASE_FILE"
    IFS= read -r PASSPHRASE_FIRST_LINE < "$PASSPHRASE_FILE" || true
    if [ -z "${PASSPHRASE_FIRST_LINE:-}" ]; then
        die "passphrase file first line is empty: $PASSPHRASE_FILE"
    fi
    unset PASSPHRASE_FIRST_LINE
    KEY_MODE=$(file_mode "$PASSPHRASE_FILE" 2>/dev/null || true)
    if [ -n "$KEY_MODE" ]; then
        case "$KEY_MODE" in
            *00) ;;
            *)
                printf '%s: warning: passphrase file permissions are %s (recommended 0600): %s\n' \
                    "$SCRIPT_NAME" "$KEY_MODE" "$PASSPHRASE_FILE" >&2
                ;;
        esac
    fi
    KEY_ID_IMMUTABLE=none
else
    KEY_ID_IMMUTABLE=none
fi

if [ "$RESOLVED_ENCRYPT" != none ]; then
    if [ "$DRY_RUN" -eq 1 ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
        if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
            if [ -L "$MAC_KMS_ENVELOPE_FILE" ]; then
                die "MAC KMS envelope file is a symlink (refusing): $MAC_KMS_ENVELOPE_FILE"
            fi
            if [ ! -f "$MAC_KMS_ENVELOPE_FILE" ] || [ ! -r "$MAC_KMS_ENVELOPE_FILE" ]; then
                die "MAC KMS envelope file is missing or not a regular readable file: $MAC_KMS_ENVELOPE_FILE"
            fi
        fi
        MAC_KEY_RESOLVED_SOURCE=independent
        MAC_KEY_RESOLVED_PATH="<kms-unwrap-not-run-in-dry-run>"
        MAC_KEY_RESOLVED_ID=${MAC_KEY_ID_OPT:-"<computed-on-unwrap>"}
    else
        if ! mac_key_resolve_create "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT"; then
            die "$MAC_KEY_ERROR"
        fi
    fi
fi

if [ -n "$COMPRESS" ]; then
    case "$COMPRESS" in
        *[!A-Za-z0-9:._-]*)
            usage_error "--compress value contains unsupported characters"
            ;;
        -*)
            usage_error "--compress value must not start with '-'"
            ;;
    esac
fi

if [ -n "$PASSWORD_FILE" ]; then
    [ -r "$PASSWORD_FILE" ] || die "password file is not readable: $PASSWORD_FILE"
    [ -f "$PASSWORD_FILE" ] || die "password file is not a regular file: $PASSWORD_FILE"
    IFS= read -r PGPASSWORD < "$PASSWORD_FILE" || true
    if [ -z "${PGPASSWORD:-}" ]; then
        die "password file first line is empty: $PASSWORD_FILE"
    fi
    export PGPASSWORD
fi

# --- Resolve and validate tools --------------------------------------------

resolve_tool() {
    local tool=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). pgrust release tarballs ship postgres, initdb and psql but NOT pg_dump; point PG_BIN/--pg-bin at official PostgreSQL 18 client tools, or use the pgrust Docker image which retains them."
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 client tools or set PG_BIN/--pg-bin. pgrust does not ship pg_dump."
        fi
        printf '%s\n' "$path"
    fi
}

PG_DUMP=$(resolve_tool pg_dump)
PSQL=$(resolve_tool psql)

tool_major() {
    local tool=$1
    local version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        return 0
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    printf '%s\n' "$major"
}

PG_DUMP_VERSION_LINE=$("$PG_DUMP" --version 2>/dev/null) || die "failed to run '$PG_DUMP --version'"
PG_DUMP_MAJOR=$(tool_major "$PG_DUMP")
if [ -z "$PG_DUMP_MAJOR" ]; then
    die "could not parse PostgreSQL major version from: $PG_DUMP_VERSION_LINE"
fi
if [ "$PG_DUMP_MAJOR" != "$REQUIRED_PG_MAJOR" ]; then
    die "pg_dump major version $PG_DUMP_MAJOR is not supported (need PostgreSQL $REQUIRED_PG_MAJOR): $PG_DUMP_VERSION_LINE"
fi

PSQL_VERSION_LINE=$("$PSQL" --version 2>/dev/null) || die "failed to run '$PSQL --version'"
PSQL_MAJOR=$(tool_major "$PSQL")
if [ -n "$PSQL_MAJOR" ] && [ "$PSQL_MAJOR" != "$REQUIRED_PG_MAJOR" ]; then
    die "psql major version $PSQL_MAJOR does not match PostgreSQL $REQUIRED_PG_MAJOR: $PSQL_VERSION_LINE"
fi

if [ "$RESOLVED_ENCRYPT" != none ]; then
    if [ -n "$OPENSSL_BIN" ]; then
        [ -x "$OPENSSL_BIN" ] || die "OPENSSL_BIN is not executable: $OPENSSL_BIN"
    else
        if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
            die "openssl not found on PATH; install OpenSSL or set OPENSSL_BIN, or use --encrypt none"
        fi
    fi
fi

# --- Prepare output directory ----------------------------------------------

if [ -e "$OUTPUT_DIR" ] && [ ! -d "$OUTPUT_DIR" ]; then
    die "output path exists but is not a directory: $OUTPUT_DIR"
fi

if [ ! -d "$OUTPUT_DIR" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: would create output directory: $OUTPUT_DIR"
        OUT_DIR=$OUTPUT_DIR
    else
        mkdir -p -- "$OUTPUT_DIR" || die "cannot create output directory: $OUTPUT_DIR"
        OUT_DIR=$(cd "$OUTPUT_DIR" && pwd -P) || die "cannot resolve output directory: $OUTPUT_DIR"
    fi
else
    OUT_DIR=$(cd "$OUTPUT_DIR" && pwd -P) || die "cannot resolve output directory: $OUTPUT_DIR"
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OUT_DIR" ]; then
        die "output directory is not writable: $OUT_DIR"
    fi
fi

if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OUT_DIR" ]; then
    die "output directory is not writable: $OUT_DIR"
fi

if [ -n "$OFFSITE_DIR" ]; then
    if [ -e "$OFFSITE_DIR" ] && [ ! -d "$OFFSITE_DIR" ]; then
        die "offsite path exists but is not a directory: $OFFSITE_DIR"
    fi
    if [ ! -d "$OFFSITE_DIR" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: would create offsite directory: $OFFSITE_DIR"
            OFFSITE_OUT_DIR=$OFFSITE_DIR
        else
            mkdir -p -- "$OFFSITE_DIR" || die "cannot create offsite directory: $OFFSITE_DIR"
            OFFSITE_OUT_DIR=$(cd "$OFFSITE_DIR" && pwd -P) || die "cannot resolve offsite directory: $OFFSITE_DIR"
        fi
    else
        OFFSITE_OUT_DIR=$(cd "$OFFSITE_DIR" && pwd -P) || die "cannot resolve offsite directory: $OFFSITE_DIR"
        if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OFFSITE_OUT_DIR" ]; then
            die "offsite directory is not writable: $OFFSITE_OUT_DIR"
        fi
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OFFSITE_OUT_DIR" ]; then
        die "offsite directory is not writable: $OFFSITE_OUT_DIR"
    fi
    if [ "$OFFSITE_OUT_DIR" = "$OUT_DIR" ]; then
        die "offsite directory must differ from output directory: $OFFSITE_DIR"
    fi
fi

if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    if [ -e "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ] || [ -L "$OFFSITE_OUT_DIR/$IMMUTABLE_MANIFEST_NAME" ]; then
        # Validate existing append-only manifest and fail on conflicting record
        # before any offsite file is modified.
        immutable_manifest_validate_entries "$OFFSITE_OUT_DIR"
    fi
fi

# --- Build connection arguments --------------------------------------------

CONN_ARGS=()
if [ -n "$HOST" ]; then
    CONN_ARGS+=(-h "$HOST")
fi
if [ -n "$PORT" ]; then
    CONN_ARGS+=(-p "$PORT")
fi
if [ -n "$DBUSER" ]; then
    CONN_ARGS+=(-U "$DBUSER")
fi

# --- Validate connection ----------------------------------------------------

CONN_META=""
if ! CONN_META=$("$PSQL" -X -v ON_ERROR_STOP=1 -w -At -F '|' \
        ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB" \
        -c "SELECT current_setting('server_version_num'), current_setting('server_version')" 2>/dev/null); then
    die "cannot connect to database '$DB' with '$PSQL' (check host/port/user/db and PGPASSWORD/PGPASSFILE/--password-file). Connection test failed."
fi

SERVER_VERSION_NUM=${CONN_META%%|*}
SERVER_VERSION=${CONN_META#*|}
SERVER_VERSION=$(printf '%s' "$SERVER_VERSION" | tr '\n' ' ')
case "$SERVER_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *)
        die "connected server is not PostgreSQL 18 compatible (server_version_num='$SERVER_VERSION_NUM', server_version='$SERVER_VERSION')"
        ;;
esac

# --- Build backup paths -----------------------------------------------------

SAFE_DB=$(printf '%s' "$DB" | tr -c 'A-Za-z0-9_.-' '_')
if [ -z "$SAFE_DB" ]; then
    SAFE_DB=db
fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
DUMP_SUFFIX=".dump"
if [ "$RESOLVED_ENCRYPT" != none ]; then
    DUMP_SUFFIX=".dump.enc"
fi
BASE="${SAFE_DB}_${TS}${DUMP_SUFFIX}"
n=1
while [ -e "$OUT_DIR/$BASE" ] || [ -e "$OUT_DIR/$BASE.sha256" ] || [ -e "$OUT_DIR/$BASE.meta" ]; do
    BASE="${SAFE_DB}_${TS}_${n}${DUMP_SUFFIX}"
    n=$((n + 1))
done
DUMP_PATH="$OUT_DIR/$BASE"

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK"
    info "dry-run: would dump database '$DB' from host=${HOST:-<libpq-default>} port=${PORT:-<libpq-default>} user=${DBUSER:-<libpq-default>} server_version=$SERVER_VERSION"
    info "dry-run: output would be $DUMP_PATH (+ .sha256, .meta)"
    if [ -n "$COMPRESS" ]; then
        info "dry-run: compression=$COMPRESS"
    fi
    if [ "$RESOLVED_ENCRYPT" = openssl-aes-256-cbc ]; then
        info "dry-run: encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST mac=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID (streamed to ciphertext; passphrase file configured, value not printed)"
    elif [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
        info "dry-run: encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST kms_key_id=$KMS_KEY_ID kms_wrap_scheme=$KMS_WRAP_SCHEME mac=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID (random 32-byte DEK wrapped by configured operator command; command not printed)"
    fi
    if [ -n "$OFFSITE_DIR" ]; then
        info "dry-run: would replicate verified backup ($BASE + .sha256, .meta) to offsite directory: $OFFSITE_OUT_DIR"
        if [ "$RESOLVED_ENCRYPT" = none ]; then
            info "dry-run: warning: offsite copy would be unencrypted (use --encrypt openssl-aes-256-cbc or kms-envelope)"
        fi
        if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
            info "dry-run: offsite immutable mode: verified backup, .sha256 and .meta will be chmod 0444, directory fsynced, and record appended to $IMMUTABLE_MANIFEST_NAME (format=$IMMUTABLE_FORMAT)"
            if [ "$OFFSITE_CHATTR" -eq 1 ]; then
                info "dry-run: --offsite-chattr requested: chattr +i will be attempted on immutable files (warns honestly if unsupported)"
            fi
        fi
    fi
    if [ "$PRUNE" -eq 1 ]; then
        info "dry-run: would keep $KEEP backup(s) for database prefix '$SAFE_DB' in $OUT_DIR and prune older ones"
    fi
    if [ "$OFFSITE_PRUNE" -eq 1 ]; then
        info "dry-run: would keep $OFFSITE_KEEP backup(s) for database prefix '$SAFE_DB' in $OFFSITE_OUT_DIR and prune older ones"
    fi
    exit 0
fi

# --- Take the backup --------------------------------------------------------

START_EPOCH=$(date +%s)
STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

PARTIAL_FILE=$(mktemp "$OUT_DIR/.${BASE}.partial.XXXXXX") || die "cannot create temporary file in $OUT_DIR"

if [ "$RESOLVED_ENCRYPT" = none ]; then
    DUMP_ARGS=(-Fc -w -f "$PARTIAL_FILE" ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB")
    if [ -n "$COMPRESS" ]; then
        DUMP_ARGS=(--compress="$COMPRESS" "${DUMP_ARGS[@]}")
    fi
    info "dumping database '$DB' to $DUMP_PATH"
    if ! "$PG_DUMP" "${DUMP_ARGS[@]}"; then
        die "pg_dump failed; partial dump removed"
    fi
    if [ ! -s "$PARTIAL_FILE" ]; then
        die "pg_dump produced an empty dump; aborting"
    fi
else
    DUMP_ARGS=(-Fc -w ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB")
    if [ -n "$COMPRESS" ]; then
        DUMP_ARGS=(--compress="$COMPRESS" "${DUMP_ARGS[@]}")
    fi
    if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
        KMS_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-kms.XXXXXX") \
            || die "cannot create private KMS temporary directory"
        chmod 700 "$KMS_TMP_DIR" || die "cannot secure private KMS temporary directory"
        KMS_DEK_FILE="$KMS_TMP_DIR/dek.bin"
        dd if=/dev/urandom of="$KMS_DEK_FILE" bs=32 count=1 2>/dev/null \
            || die "failed to generate random 32-byte DEK from /dev/urandom"
        chmod 600 "$KMS_DEK_FILE" || die "cannot secure KMS DEK temporary file"
        KMS_DEK_BYTES=$(wc -c < "$KMS_DEK_FILE" | tr -d ' ')
        if [ "$KMS_DEK_BYTES" != 32 ]; then
            die "random DEK generation failed (expected 32 bytes, got $KMS_DEK_BYTES)"
        fi
        DEK_HEX=$(od -An -tx1 -v "$KMS_DEK_FILE" | tr -d ' \n')
        case "$DEK_HEX" in
            ''|*[!0-9a-f]*) die "failed to encode DEK as hex" ;;
        esac
        if [ "${#DEK_HEX}" -ne 64 ]; then
            die "DEK hex encoding has unexpected length ${#DEK_HEX}"
        fi
        KMS_WRAPPED_FILE="$KMS_TMP_DIR/wrapped.bin"
        if ! run_kms_command wrap "$KMS_WRAP_COMMAND" "$KMS_KEY_ID" "$KMS_DEK_FILE" "$KMS_WRAPPED_FILE"; then
            die "kms wrap command failed (key_id=$KMS_KEY_ID); no backup published"
        fi
        WRAPPED_BYTES=$(wc -c < "$KMS_WRAPPED_FILE" | tr -d ' ')
        if [ -z "$WRAPPED_BYTES" ] || [ "$WRAPPED_BYTES" -lt 1 ] || [ "$WRAPPED_BYTES" -gt 16384 ]; then
            die "kms wrap command returned invalid wrapped-key size '$WRAPPED_BYTES' bytes (expected 1..16384); no backup published"
        fi
        WRAPPED_DEK_B64=$("$OPENSSL_BIN" base64 -A -in "$KMS_WRAPPED_FILE" 2>/dev/null) \
            || die "failed to base64-encode wrapped DEK"
        case "$WRAPPED_DEK_B64" in
            ''|*[!A-Za-z0-9+/=]*) die "wrapped DEK base64 encoding failed" ;;
        esac
        info "dumping database '$DB' to $DUMP_PATH (encrypted: $RESOLVED_ENCRYPT key_id=$KMS_KEY_ID)"
        set +e
        "$PG_DUMP" "${DUMP_ARGS[@]}" | "$OPENSSL_BIN" enc -aes-256-cbc -salt \
            -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
            -pass fd:3 -out "$PARTIAL_FILE" \
            3< <(printf '%s\n' "$DEK_HEX")
        pipe_status=("${PIPESTATUS[@]}")
        set -e
        unset DEK_HEX
        if [ "${pipe_status[0]}" -ne 0 ]; then
            die "pg_dump failed; partial encrypted dump removed"
        fi
        if [ "${pipe_status[1]}" -ne 0 ]; then
            die "encryption failed; partial encrypted dump removed"
        fi
        if [ ! -s "$PARTIAL_FILE" ]; then
            die "encryption produced an empty encrypted dump; aborting"
        fi
    else
        info "dumping database '$DB' to $DUMP_PATH (encrypted: $RESOLVED_ENCRYPT)"
        set +e
        "$PG_DUMP" "${DUMP_ARGS[@]}" | "$OPENSSL_BIN" enc -aes-256-cbc -salt \
            -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
            -pass "file:$PASSPHRASE_FILE" -out "$PARTIAL_FILE"
        pipe_status=("${PIPESTATUS[@]}")
        set -e
        if [ "${pipe_status[0]}" -ne 0 ]; then
            die "pg_dump failed; partial encrypted dump removed"
        fi
        if [ "${pipe_status[1]}" -ne 0 ]; then
            die "encryption failed; partial encrypted dump removed"
        fi
        if [ ! -s "$PARTIAL_FILE" ]; then
            die "encryption produced an empty encrypted dump; aborting"
        fi
    fi
fi

SHA256=$(sha256_file "$PARTIAL_FILE") || die "failed to compute sha256 of dump"
SHA256_VERIFY=$(sha256_file "$PARTIAL_FILE") || die "failed to re-verify sha256 of dump"
if [ "$SHA256" != "$SHA256_VERIFY" ] || [ -z "$SHA256" ]; then
    die "sha256 self-check failed for dump"
fi

DUMP_BYTES=$(wc -c < "$PARTIAL_FILE" | tr -d ' ')
FINISHED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
END_EPOCH=$(date +%s)
DURATION=$((END_EPOCH - START_EPOCH))

write_backup_meta_body() {
    printf 'format=pgrust-backup-metadata-v1\n'
    printf 'backup_file=%s\n' "$BASE"
    printf 'backup_path=%s\n' "$DUMP_PATH"
    printf 'created_at_utc=%s\n' "$FINISHED_AT"
    printf 'started_at_utc=%s\n' "$STARTED_AT"
    printf 'finished_at_utc=%s\n' "$FINISHED_AT"
    printf 'duration_seconds=%s\n' "$DURATION"
    printf 'database=%s\n' "$DB"
    printf 'host=%s\n' "${HOST:-<libpq-default>}"
    printf 'port=%s\n' "${PORT:-<libpq-default>}"
    printf 'user=%s\n' "${DBUSER:-<libpq-default>}"
    printf 'server_version_num=%s\n' "$SERVER_VERSION_NUM"
    printf 'server_version=%s\n' "$SERVER_VERSION"
    printf 'pg_dump_version=%s\n' "$PG_DUMP_VERSION_LINE"
    printf 'pg_dump_path=%s\n' "$PG_DUMP"
    printf 'compress=%s\n' "${COMPRESS:-default}"
    printf 'dump_bytes=%s\n' "$DUMP_BYTES"
    printf 'sha256=%s\n' "$SHA256"
    if [ "$RESOLVED_ENCRYPT" != none ]; then
        printf 'encryption=%s\n' "$RESOLVED_ENCRYPT"
        printf 'cipher=aes-256-cbc\n'
        printf 'kdf=pbkdf2\n'
        printf 'kdf_iter=%s\n' "$ENC_KDF_ITER"
        printf 'kdf_digest=%s\n' "$ENC_KDF_DIGEST"
        printf 'salted=yes\n'
        printf 'plaintext_format=pg_dump-custom\n'
        if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
            printf 'kms_wrap_scheme=%s\n' "$KMS_WRAP_SCHEME"
            printf 'kms_key_id=%s\n' "$KMS_KEY_ID"
            printf 'wrapped_dek=%s\n' "$WRAPPED_DEK_B64"
        fi
        printf 'mac_key_source=%s\n' "$MAC_KEY_RESOLVED_SOURCE"
        printf 'mac_key_id=%s\n' "$MAC_KEY_RESOLVED_ID"
    fi
}

CIPHERTEXT_MAC=""
ARTIFACT_MAC_ALG=none
ARTIFACT_MAC=none
ARTIFACT_MAC_KEY_SOURCE=none
ARTIFACT_MAC_KEY_ID=none
if [ "$RESOLVED_ENCRYPT" != none ]; then
    resolve_hmac_helper
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        [ -f "$MAC_KEY_RESOLVED_PATH" ] && [ -r "$MAC_KEY_RESOLVED_PATH" ] || die "independent MAC key material is missing or unreadable; no backup published"
        if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
            HMAC_KEY_FILE=$KMS_DEK_FILE
            HMAC_KEY_MODE=raw
        else
            HMAC_KEY_FILE=$PASSPHRASE_FILE
            HMAC_KEY_MODE=passphrase
        fi
    elif [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
        HMAC_KEY_FILE=$KMS_DEK_FILE
        HMAC_KEY_MODE=raw
    else
        HMAC_KEY_FILE=$PASSPHRASE_FILE
        HMAC_KEY_MODE=passphrase
    fi
    [ "$MAC_KEY_RESOLVED_SOURCE" = independent ] || { [ -f "$HMAC_KEY_FILE" ] && [ -r "$HMAC_KEY_FILE" ]; } || die "MAC key material is missing or unreadable; no backup published"
    CIPHERTEXT_MAC=$(write_backup_meta_body | compute_backup_mac_from_context "$HMAC_KEY_FILE" "$HMAC_KEY_MODE" "$PARTIAL_FILE" "$BASE")
    is_mac_hex "$CIPHERTEXT_MAC" || die "ciphertext MAC computation failed; no backup published"
    ARTIFACT_MAC_ALG=$MAC_ALG
    ARTIFACT_MAC=$CIPHERTEXT_MAC
    ARTIFACT_MAC_KEY_SOURCE=$MAC_KEY_RESOLVED_SOURCE
    ARTIFACT_MAC_KEY_ID=$MAC_KEY_RESOLVED_ID
fi

mv -- "$PARTIAL_FILE" "$DUMP_PATH" || die "cannot move dump into place: $DUMP_PATH"
PARTIAL_FILE=""

printf '%s  %s\n' "$SHA256" "$BASE" > "$DUMP_PATH.sha256" || die "cannot write checksum file"
if [ "$(sha256_file "$DUMP_PATH")" != "$SHA256" ]; then
    die "checksum verification failed after moving dump into place"
fi

{
    write_backup_meta_body
    if [ "$RESOLVED_ENCRYPT" != none ]; then
        printf 'mac_alg=%s\n' "$MAC_ALG"
        printf 'ciphertext_mac=%s\n' "$CIPHERTEXT_MAC"
    fi
} > "$DUMP_PATH.meta" || die "cannot write metadata file"

if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
    unset WRAPPED_DEK_B64
    if [ -n "${KMS_TMP_DIR:-}" ] && [ -d "$KMS_TMP_DIR" ]; then
        rm -rf -- "$KMS_TMP_DIR"
    fi
    KMS_TMP_DIR=""
fi

info "backup complete: $DUMP_PATH"
if [ "$RESOLVED_ENCRYPT" = kms-envelope ]; then
    info "encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST kms_key_id=$KMS_KEY_ID kms_wrap_scheme=$KMS_WRAP_SCHEME mac=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID (sha256+hmac over ciphertext+metadata; DEK not logged)"
elif [ "$RESOLVED_ENCRYPT" != none ]; then
    info "encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST mac=$MAC_ALG mac_key_source=$MAC_KEY_RESOLVED_SOURCE mac_key_id=$MAC_KEY_RESOLVED_ID (sha256+hmac over ciphertext+metadata)"
fi
info "sha256=$SHA256 bytes=$DUMP_BYTES duration=${DURATION}s"

# --- Optional verified offsite replication ---------------------------------

offsite_copy_verified() {
    local src=$1 dest=$2 expected_sha=$3 label=$4 tmp actual
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ ! -f "$dest" ] || [ -L "$dest" ]; then
            die "refusing to overwrite non-regular offsite path: $dest"
        fi
        if cmp -s "$src" "$dest"; then
            info "offsite $label already present and identical; not overwriting: $dest"
            return 0
        fi
        die "refusing to overwrite existing differing offsite file: $dest"
    fi
    tmp=$(mktemp "$OFFSITE_OUT_DIR/.$(basename "$dest").partial.XXXXXX") || die "cannot create temporary file in offsite directory: $OFFSITE_OUT_DIR"
    OFFSITE_PARTIAL_FILE=$tmp
    cp -- "$src" "$tmp" || die "failed to copy $label to offsite staging file"
    fsync_path "$tmp" || die "failed to fsync offsite staging file for $label"
    if ! actual=$(sha256_file "$tmp"); then
        die "failed to compute sha256 of staged offsite $label"
    fi
    if [ "$actual" != "$expected_sha" ]; then
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "offsite $label checksum mismatch while staging: expected $expected_sha, got $actual"
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
            rm -f -- "$tmp"
            OFFSITE_PARTIAL_FILE=""
            info "offsite $label already present and identical; not overwriting: $dest"
            return 0
        fi
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "refusing to overwrite existing differing offsite file: $dest"
    fi
    mv -- "$tmp" "$dest" || {
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "failed to publish offsite $label: $dest"
    }
    OFFSITE_PARTIAL_FILE=""
    if ! actual=$(sha256_file "$dest"); then
        die "failed to compute sha256 of offsite $label after publish"
    fi
    if [ "$actual" != "$expected_sha" ]; then
        rm -f -- "$dest"
        die "offsite $label checksum verification failed after publish: expected $expected_sha, got $actual"
    fi
    fsync_path "$(dirname "$dest")" || die "failed to fsync offsite directory after publishing $label"
}

if [ -n "$OFFSITE_DIR" ]; then
    if [ "$RESOLVED_ENCRYPT" = none ]; then
        printf '%s: warning: offsite copy is unencrypted; consider --encrypt openssl-aes-256-cbc or kms-envelope\n' "$SCRIPT_NAME" >&2
    fi
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        immutable_precheck_conflict "$OFFSITE_OUT_DIR" "$BASE" "$SHA256" "$DUMP_BYTES" "$RESOLVED_ENCRYPT" "$KEY_ID_IMMUTABLE" "$ARTIFACT_MAC_ALG" "$ARTIFACT_MAC" "$ARTIFACT_MAC_KEY_SOURCE" "$ARTIFACT_MAC_KEY_ID"
    fi
    info "replicating backup to offsite directory: $OFFSITE_OUT_DIR"
    SHA_SIDECAR_SHA=$(sha256_file "$DUMP_PATH.sha256") || die "failed to compute sha256 of checksum sidecar"
    META_SIDECAR_SHA=$(sha256_file "$DUMP_PATH.meta") || die "failed to compute sha256 of metadata sidecar"
    offsite_copy_verified "$DUMP_PATH" "$OFFSITE_OUT_DIR/$BASE" "$SHA256" "backup file"
    offsite_copy_verified "$DUMP_PATH.sha256" "$OFFSITE_OUT_DIR/$BASE.sha256" "$SHA_SIDECAR_SHA" "checksum sidecar"
    offsite_copy_verified "$DUMP_PATH.meta" "$OFFSITE_OUT_DIR/$BASE.meta" "$META_SIDECAR_SHA" "metadata sidecar"
    if [ "$(sha256_file "$OFFSITE_OUT_DIR/$BASE")" != "$SHA256" ]; then
        die "offsite backup checksum verification failed: $OFFSITE_OUT_DIR/$BASE"
    fi
    VERIFIED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    MANIFEST="$OFFSITE_OUT_DIR/offsite-manifest.tsv"
    if [ ! -e "$MANIFEST" ]; then
        {
            printf '# format=pgrust-offsite-manifest-v1\n'
            printf '# verified_at_utc\tbackup_file\tsha256\tbytes\tencryption\tstatus\tsource_dir\n'
        } > "$MANIFEST" || die "cannot create offsite manifest: $MANIFEST"
    fi
    printf '%s\t%s\t%s\t%s\t%s\tverified\t%s\n' \
        "$VERIFIED_AT" "$BASE" "$SHA256" "$DUMP_BYTES" "$RESOLVED_ENCRYPT" "$OUT_DIR" >> "$MANIFEST" \
        || die "cannot record offsite replication status in manifest: $MANIFEST"
    fsync_path "$MANIFEST" || die "failed to fsync offsite manifest: $MANIFEST"
    if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
        ensure_readonly_file "$OFFSITE_OUT_DIR/$BASE"
        ensure_readonly_file "$OFFSITE_OUT_DIR/$BASE.sha256"
        ensure_readonly_file "$OFFSITE_OUT_DIR/$BASE.meta"
        fsync_path "$OFFSITE_OUT_DIR" || die "failed to fsync offsite directory after chmod 0444"
        if [ "$IMMUTABLE_RECORD_EXISTS" -eq 0 ]; then
            immutable_append_record "$OFFSITE_OUT_DIR" "$BASE" "$SHA256" "$DUMP_BYTES" "$RESOLVED_ENCRYPT" "$KEY_ID_IMMUTABLE" "0444" "$ARTIFACT_MAC_ALG" "$ARTIFACT_MAC" "$ARTIFACT_MAC_KEY_SOURCE" "$ARTIFACT_MAC_KEY_ID"
        else
            info "immutable manifest record already present for $BASE; not appending duplicate"
        fi
        if [ "$OFFSITE_CHATTR" -eq 1 ]; then
            immutable_apply_chattr "$OFFSITE_OUT_DIR/$BASE" "$OFFSITE_OUT_DIR/$BASE.sha256" "$OFFSITE_OUT_DIR/$BASE.meta"
        fi
        info "offsite immutable copy recorded: $OFFSITE_OUT_DIR/$BASE (mode=0444 sha256=$SHA256 bytes=$DUMP_BYTES encryption=$RESOLVED_ENCRYPT key_id=$KEY_ID_IMMUTABLE manifest=$IMMUTABLE_MANIFEST_NAME)"
    fi
    info "offsite copy verified: $OFFSITE_OUT_DIR/$BASE (sha256=$SHA256 bytes=$DUMP_BYTES encryption=$RESOLVED_ENCRYPT status=verified)"
fi

# --- Optional retention pruning --------------------------------------------

prune_backups() {
    local dir=$1 keep=$2 label=$3
    local list candidate base candidate_dir count=0 readonly_set=0 pf pmode
    list=$(find "$dir" -maxdepth 1 -type f \
        \( -name "${SAFE_DB}_*.dump" -o -name "${SAFE_DB}_*.dump.enc" \) \
        -print | LC_ALL=C sort -r) || die "failed to enumerate backups for pruning in $dir"
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        base=$(basename "$candidate")
        MATCH=0
        case "$base" in
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z_[0-9]*.dump)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump.enc)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z_[0-9]*.dump.enc)
                MATCH=1
                ;;
        esac
        if [ "$MATCH" -ne 1 ]; then
            continue
        fi
        count=$((count + 1))
        if [ "$count" -gt "$keep" ]; then
            candidate_dir=$(cd "$(dirname "$candidate")" && pwd -P) || die "cannot resolve candidate directory for $candidate"
            if [ "$candidate_dir" != "$dir" ]; then
                die "refusing to prune file outside backup directory: $candidate"
            fi
            readonly_set=0
            for pf in "$candidate" "${candidate}.sha256" "${candidate}.meta"; do
                if [ -L "$pf" ]; then
                    readonly_set=1
                    continue
                fi
                if [ -e "$pf" ]; then
                    pmode=$(file_mode "$pf") || die "cannot stat candidate for pruning: $pf"
                    if ! mode_has_write_bits "$pmode"; then
                        readonly_set=1
                    fi
                fi
            done
            if [ "$readonly_set" -eq 1 ]; then
                if [ "$label" = local ]; then
                    info "skipping read-only backup during prune: $base"
                else
                    info "skipping read-only $label backup during prune: $base"
                fi
                continue
            fi
            rm -f -- "$candidate" "${candidate}.sha256" "${candidate}.meta" || die "failed to prune $candidate"
            if [ "$label" = local ]; then
                info "pruned $base"
            else
                info "pruned $label $base"
            fi
        fi
    done <<EOF
$list
EOF
}

if [ "$PRUNE" -eq 1 ]; then
    [ -n "$KEEP" ] || die "internal error: prune enabled without keep"
    prune_backups "$OUT_DIR" "$KEEP" local
fi

if [ "$OFFSITE_PRUNE" -eq 1 ]; then
    [ -n "$OFFSITE_KEEP" ] || die "internal error: offsite prune enabled without offsite keep"
    prune_backups "$OFFSITE_OUT_DIR" "$OFFSITE_KEEP" offsite
fi

exit 0
