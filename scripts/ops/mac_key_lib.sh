#!/usr/bin/env bash
# shellcheck disable=SC2034
# Shared independent MAC-key resolution/validation helpers (W230).
# Sourced by scripts/ops/{backup_logical,restore_drill,rekey_backup_envelope,
# backup_cadence,wal_archive_crypt,basebackup_crypt,pitr_encrypted_cadence}.sh.
#
# Policy:
#   - An independent MAC key is raw file/pipe material of at least 32 bytes
#     (1..1048576 bytes accepted; no line stripping, no passphrase derivation).
#   - A raw key file must be a regular non-symlink file with owner-only
#     permissions (no group/other bits; for example 0600/0400). 0644/0640,
#     symlinks, empty or short files are refused.
#   - A KMS/HSM unwrap hook is an operator command executed via /bin/sh -c
#     with env MAC_KEY_ID (--mac-key-id or "default"), optional envelope bytes
#     on stdin (--mac-kms-envelope-file), raw key bytes (>=32) on stdout and
#     exit 0. stderr is captured to a private temp file and suppressed/removed;
#     key bytes are only ever written to a 0600 temp file inside a private 0700
#     directory, never argv/logs/meta/report.
#   - The key id recorded in metadata/manifests is --mac-key-id when supplied,
#     otherwise a non-secret fingerprint "sha256:<first 16 hex of SHA-256(key)>".
#   - No independent key configured => derived MAC key path (W226 v2 compatible).
#
# This file defines functions only and relies on caller-provided error
# reporting; all functions return 1 and set MAC_KEY_ERROR on failure.

MAC_KEY_TMP_DIR=""
MAC_KEY_RESOLVED_SOURCE=""
MAC_KEY_RESOLVED_PATH=""
MAC_KEY_RESOLVED_ID=""
MAC_KEY_META_SOURCE=""
MAC_KEY_META_ID=""
MAC_KEY_ERROR=""

mac_key_error() {
    MAC_KEY_ERROR=$1
    return 1
}

mac_key_file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

mac_key_sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

mac_key_validate_key_id() {
    local id=$1
    case "$id" in
        ''|*[!A-Za-z0-9._:@-]*)
            mac_key_error "invalid MAC key id '$id' (expected non-empty [A-Za-z0-9._:@-]+)"
            return 1
            ;;
    esac
    if [ "${#id}" -gt 256 ]; then
        mac_key_error "MAC key id is too long (max 256 characters)"
        return 1
    fi
    return 0
}

mac_key_validate_file() {
    local file=$1 mode bytes
    if [ -z "$file" ]; then
        mac_key_error "MAC key file path is empty"
        return 1
    fi
    if [ -L "$file" ]; then
        mac_key_error "MAC key file is a symlink (refusing): $file"
        return 1
    fi
    if [ ! -e "$file" ]; then
        mac_key_error "MAC key file does not exist: $file"
        return 1
    fi
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        mac_key_error "MAC key file is not a regular readable file: $file"
        return 1
    fi
    if ! mode=$(mac_key_file_mode "$file" 2>/dev/null); then
        mac_key_error "cannot stat MAC key file permissions: $file"
        return 1
    fi
    case "$mode" in
        ''|*[!0-7]*)
            mac_key_error "cannot parse MAC key file permissions '$mode': $file"
            return 1
            ;;
    esac
    if [ $((8#$mode & 8#7177)) -ne 0 ] || [ $((8#$mode & 8#400)) -eq 0 ]; then
        mac_key_error "MAC key file permissions are $mode (must be owner-only 0400/0600; group/other/execute/special bits refused): $file"
        return 1
    fi
    if ! bytes=$(wc -c < "$file" 2>/dev/null | tr -d ' '); then
        mac_key_error "failed to read MAC key file size: $file"
        return 1
    fi
    case "$bytes" in
        ''|*[!0-9]*)
            mac_key_error "cannot determine MAC key file size: $file"
            return 1
            ;;
    esac
    if [ "$bytes" -lt 32 ]; then
        mac_key_error "MAC key file is too short ($bytes bytes; independent MAC key must be at least 32 raw bytes): $file"
        return 1
    fi
    if [ "$bytes" -gt 1048576 ]; then
        mac_key_error "MAC key file is too large ($bytes bytes; max 1048576): $file"
        return 1
    fi
    return 0
}

mac_key_compute_id() {
    local file=$1 explicit=$2 sha
    if [ -n "$explicit" ]; then
        mac_key_validate_key_id "$explicit" || return 1
        printf '%s\n' "$explicit"
        return 0
    fi
    if ! sha=$(mac_key_sha256_file "$file"); then
        mac_key_error "failed to hash MAC key file for key id"
        return 1
    fi
    printf 'sha256:%s\n' "${sha:0:16}"
}

mac_key_run_kms_unwrap() {
    local cmd=$1 envelope=$2 out=$3 key_id_env=$4 stderr_file rc bytes
    if [ -n "$envelope" ]; then
        if [ -L "$envelope" ]; then
            mac_key_error "MAC KMS envelope file is a symlink (refusing): $envelope"
            return 1
        fi
        if [ ! -f "$envelope" ] || [ ! -r "$envelope" ]; then
            mac_key_error "MAC KMS envelope file is missing or not a regular readable file: $envelope"
            return 1
        fi
        bytes=$(wc -c < "$envelope" 2>/dev/null | tr -d ' ' || true)
        case "$bytes" in
            ''|*[!0-9]*)
                mac_key_error "cannot determine MAC KMS envelope file size: $envelope"
                return 1
                ;;
        esac
        if [ "$bytes" -gt 1048576 ]; then
            mac_key_error "MAC KMS envelope file is too large (max 1048576 bytes): $envelope"
            return 1
        fi
    fi
    : > "$out" || { mac_key_error "cannot create private MAC key output file"; return 1; }
    chmod 600 "$out" 2>/dev/null || true
    stderr_file="${out}.stderr"
    set +e
    if [ -n "$envelope" ]; then
        ( ulimit -f 2048 2>/dev/null || true; MAC_KEY_ID="$key_id_env" /bin/sh -c "$cmd" ) \
            < "$envelope" > "$out" 2> "$stderr_file"
    else
        ( ulimit -f 2048 2>/dev/null || true; MAC_KEY_ID="$key_id_env" /bin/sh -c "$cmd" ) \
            < /dev/null > "$out" 2> "$stderr_file"
    fi
    rc=$?
    set -e
    rm -f -- "$stderr_file"
    if [ "$rc" -ne 0 ]; then
        mac_key_error "MAC KMS unwrap command failed (key_id=$key_id_env)"
        return 1
    fi
    bytes=$(wc -c < "$out" 2>/dev/null | tr -d ' ' || true)
    case "$bytes" in
        ''|*[!0-9]*)
            mac_key_error "cannot determine MAC KMS unwrap output size"
            return 1
            ;;
    esac
    if [ "$bytes" -lt 32 ]; then
        mac_key_error "MAC KMS unwrap command returned $bytes bytes (expected at least 32 raw bytes)"
        return 1
    fi
    if [ "$bytes" -gt 1048576 ]; then
        mac_key_error "MAC KMS unwrap command returned too many bytes ($bytes; max 1048576)"
        return 1
    fi
    return 0
}

# Resolve independent MAC key for backup creation/push (or validate config).
# Args: KEY_FILE KMS_CMD ENVELOPE_FILE EXPLICIT_KEY_ID
# Sets MAC_KEY_RESOLVED_SOURCE/PATH/ID (derived/""/none if none configured).
mac_key_resolve_create() {
    local key_file=$1 kms_cmd=$2 envelope=$3 explicit=$4 out key_id_env id
    MAC_KEY_RESOLVED_SOURCE=""
    MAC_KEY_RESOLVED_PATH=""
    MAC_KEY_RESOLVED_ID=""
    if [ -n "$key_file" ] && [ -n "$kms_cmd" ]; then
        mac_key_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
        return 1
    fi
    if [ -n "$envelope" ] && [ -z "$kms_cmd" ]; then
        mac_key_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
        return 1
    fi
    if [ -n "$kms_cmd" ] && [ -n "$key_file" ]; then
        mac_key_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
        return 1
    fi
    if [ -n "$key_file" ]; then
        mac_key_validate_file "$key_file" || return 1
        if ! id=$(mac_key_compute_id "$key_file" "$explicit"); then
            return 1
        fi
        MAC_KEY_RESOLVED_SOURCE=independent
        MAC_KEY_RESOLVED_PATH=$key_file
        MAC_KEY_RESOLVED_ID=$id
        return 0
    fi
    if [ -n "$kms_cmd" ]; then
        if [ -n "$explicit" ]; then
            mac_key_validate_key_id "$explicit" || return 1
            key_id_env=$explicit
        else
            key_id_env=default
        fi
        if [ -z "$MAC_KEY_TMP_DIR" ]; then
            if ! MAC_KEY_TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-mac-key.XXXXXX"); then
                mac_key_error "cannot create private temporary directory for MAC key"
                MAC_KEY_TMP_DIR=""
                return 1
            fi
            chmod 700 "$MAC_KEY_TMP_DIR" 2>/dev/null || {
                rm -rf -- "$MAC_KEY_TMP_DIR"
                MAC_KEY_TMP_DIR=""
                mac_key_error "cannot secure private MAC key temporary directory"
                return 1
            }
        fi
        out="$MAC_KEY_TMP_DIR/mac-key.bin"
        mac_key_run_kms_unwrap "$kms_cmd" "$envelope" "$out" "$key_id_env" || return 1
        if ! mac_key_validate_file "$out"; then
            return 1
        fi
        if ! id=$(mac_key_compute_id "$out" "$explicit"); then
            return 1
        fi
        MAC_KEY_RESOLVED_SOURCE=independent
        MAC_KEY_RESOLVED_PATH=$out
        MAC_KEY_RESOLVED_ID=$id
        return 0
    fi
    if [ -n "$explicit" ]; then
        mac_key_error "--mac-key-id requires --mac-key-file or --mac-kms-unwrap-command"
        return 1
    fi
    MAC_KEY_RESOLVED_SOURCE=derived
    MAC_KEY_RESOLVED_PATH=""
    MAC_KEY_RESOLVED_ID=none
    return 0
}

# Validate/normalize metadata mac_key_source/mac_key_id fields.
# Args: META_SOURCE META_ID (empty allowed => derived/none for W226 v2 compat)
# Sets MAC_KEY_META_SOURCE/META_ID.
mac_key_validate_meta() {
    local source=${1:-} id=${2:-}
    [ -n "$source" ] || source=derived
    [ -n "$id" ] || id=none
    case "$source" in
        derived)
            if [ "$id" != none ]; then
                mac_key_error "metadata mac_key_source=derived requires mac_key_id=none, got '$id'"
                return 1
            fi
            ;;
        independent)
            if [ "$id" = none ]; then
                mac_key_error "metadata mac_key_source=independent requires a non-empty mac_key_id"
                return 1
            fi
            mac_key_validate_key_id "$id" || return 1
            ;;
        *)
            mac_key_error "unsupported metadata mac_key_source '$source' (expected derived or independent)"
            return 1
            ;;
    esac
    MAC_KEY_META_SOURCE=$source
    MAC_KEY_META_ID=$id
    return 0
}

# Resolve/validate key configuration against artifact metadata for verify/restore.
# Args: META_SOURCE META_ID KEY_FILE KMS_CMD ENVELOPE_FILE EXPLICIT_KEY_ID
# Sets MAC_KEY_RESOLVED_SOURCE/PATH/ID.
mac_key_resolve_verify() {
    local meta_source=$1 meta_id=$2 key_file=$3 kms_cmd=$4 envelope=$5 explicit=$6
    MAC_KEY_RESOLVED_SOURCE=""
    MAC_KEY_RESOLVED_PATH=""
    MAC_KEY_RESOLVED_ID=""
    mac_key_validate_meta "$meta_source" "$meta_id" || return 1
    if [ "$MAC_KEY_META_SOURCE" = derived ]; then
        if [ -n "$key_file" ] || [ -n "$kms_cmd" ] || [ -n "$envelope" ] || [ -n "$explicit" ]; then
            mac_key_error "artifact uses derived MAC key (mac_key_source=derived) but an independent MAC key was configured; refusing key-source mismatch"
            return 1
        fi
        MAC_KEY_RESOLVED_SOURCE=derived
        MAC_KEY_RESOLVED_PATH=""
        MAC_KEY_RESOLVED_ID=none
        return 0
    fi
    if [ -z "$key_file" ] && [ -z "$kms_cmd" ]; then
        mac_key_error "artifact requires an independent MAC key (mac_key_source=independent, mac_key_id=${MAC_KEY_META_ID}) but no MAC key is configured (--mac-key-file FILE or --mac-kms-unwrap-command CMD)"
        return 1
    fi
    mac_key_resolve_create "$key_file" "$kms_cmd" "$envelope" "$explicit" || return 1
    if [ "$MAC_KEY_RESOLVED_SOURCE" != independent ]; then
        mac_key_error "internal error: independent MAC key resolution returned '$MAC_KEY_RESOLVED_SOURCE'"
        return 1
    fi
    if [ "$MAC_KEY_RESOLVED_ID" != "$MAC_KEY_META_ID" ]; then
        mac_key_error "MAC key id mismatch: configured/resolved key id '$MAC_KEY_RESOLVED_ID' does not match artifact mac_key_id '$MAC_KEY_META_ID'"
        return 1
    fi
    return 0
}
