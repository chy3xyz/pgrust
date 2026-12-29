#!/usr/bin/env bash
# Reference local-filesystem provider for the W243 offsite/WORM provider
# contract (docs/production/offsite-worm-provider-contract.md).
#
# This provider implements the exact contract CLI over a local directory:
#   offsite_worm_local_provider.sh <put|stat|get|list> --config FILE ...
#
# It stores objects write-once under <root>/objects/<key> with mode 0444,
# keeps an append-only provider-journal.tsv (mode 0600), refuses overwrites,
# symlinks, and conflicting objects, and verifies object sha256/bytes on
# stat/get/list. It is a LOCAL IMMUTABLE-STYLE REFERENCE ONLY: it ALWAYS
# reports object_lock_mode="none", retain_until_utc=null, worm_proven=false.
# Local 0444/append-only storage is NOT WORM, NOT object-lock, and NOT a
# substitute for a provider with enforced retention/versioning.
#
# Config (mode 0600, non-symlink, operator-owned): key=value `root=DIR` or a
# flat JSON object {"root":"DIR"}. Credentials are not needed for this
# reference provider and are never accepted in argv or printed.
#
# Exit codes: 0 success, 1 operation/validation error (missing key, conflict,
# integrity/tamper, retention failure), 2 usage or config error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=scripts/ops/offsite_worm_lib.sh
. "$SCRIPT_DIR/offsite_worm_lib.sh"

RESULT_SCHEMA="pgrust-offsite-worm-provider-result-v1"
PROVIDER_NAME="local-fs-reference"
PROVIDER_JOURNAL_HEADER="# format=pgrust-offsite-worm-local-provider-journal-v1"
PROVIDER_JOURNAL=""
OBJ_ROOT=""
ROOT_DIR=""
PUT_TMP=""
GET_TMP=""

usage() {
    cat <<'EOF'
Usage: offsite_worm_local_provider.sh <subcommand> --config FILE [options]

Reference local-filesystem provider for the offsite/WORM provider contract.
LOCAL REFERENCE ONLY: always reports object_lock_mode="none",
retain_until_utc=null, worm_proven=false. Local immutable 0444 storage is NOT
WORM/object-lock storage.

Subcommands:
  put  --config FILE --key KEY --file LOCAL --sha256 HEX --bytes N
       --retention-days D [--object-lock-mode COMPLIANCE|GOVERNANCE]
  stat --config FILE --key KEY
  get  --config FILE --key KEY --output FILE
       [--expected-sha256 HEX] [--expected-bytes N]
  list --config FILE [--prefix PREFIX]

Config FILE must be operator-owned mode 0600, non-symlink, containing
`root=DIR` (key=value) or {"root":"DIR"} (flat JSON). No credentials are
accepted or printed. stdout is one JSON result object
(schema pgrust-offsite-worm-provider-result-v1); stderr is bounded and never
echoes secrets.

Exit codes: 0 success, 1 operation/validation error, 2 usage/config error.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

config_error() {
    printf '%s: config error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 2
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

cleanup() {
    set +e
    if [ -n "$PUT_TMP" ] && [ -e "$PUT_TMP" ]; then
        rm -f -- "$PUT_TMP"
    fi
    if [ -n "$GET_TMP" ] && [ -e "$GET_TMP" ]; then
        rm -f -- "$GET_TMP"
    fi
}
trap cleanup EXIT HUP INT TERM

need_value() {
    if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
        usage_error "option $1 requires a non-empty value"
    fi
}

json_opt_str() {
    if [ -z "$1" ]; then
        printf 'null'
    else
        printf '"%s"' "$(json_escape "$1")"
    fi
}

print_record() {
    # op status key version sha bytes etag
    local op=$1 status=$2 key=$3 version=$4 sha=$5 bytes=$6 etag=$7
    printf '{"schema":"%s","operation":"%s","status":"%s","key":"%s","version_id":"%s","sha256":"%s","bytes":%s,"object_lock_mode":"none","retain_until_utc":null,"worm_proven":false,"provider":"%s","etag":%s}\n' \
        "$RESULT_SCHEMA" "$op" "$status" "$(json_escape "$key")" "$(json_escape "$version")" \
        "$sha" "$bytes" "$PROVIDER_NAME" "$(json_opt_str "$etag")"
}

version_for() {
    local sha=$1
    printf 'local-v1-%s' "${sha:0:16}"
}

load_config() {
    local cfg=$1
    if ! validate_config_file "$cfg" "provider config"; then
        config_error "$ow_lib_error"
    fi
    if ! load_flat_config "$cfg"; then
        config_error "$ow_lib_error"
    fi
    if ! config_has_only_keys "root"; then
        config_error "$ow_lib_error"
    fi
    ROOT_DIR=${CFG_root:-}
    if [ -z "$ROOT_DIR" ]; then
        config_error "provider config missing required key: root"
    fi
    case "$ROOT_DIR" in
        *$'\n'*|*$'\r'*) config_error "provider config root contains control characters" ;;
    esac
    if [ -L "$ROOT_DIR" ]; then
        config_error "provider root is a symlink (refusing): $ROOT_DIR"
    fi
    if [ ! -d "$ROOT_DIR" ]; then
        config_error "provider root does not exist or is not a directory: $ROOT_DIR"
    fi
    if [ ! -r "$ROOT_DIR" ] || [ ! -w "$ROOT_DIR" ] || [ ! -x "$ROOT_DIR" ]; then
        config_error "provider root is not readable/writable/searchable: $ROOT_DIR"
    fi
    ROOT_DIR=$(cd -- "$ROOT_DIR" && pwd -P) || config_error "cannot resolve provider root"
    OBJ_ROOT="$ROOT_DIR/objects"
    PROVIDER_JOURNAL="$ROOT_DIR/provider-journal.tsv"
}

validate_journal_if_present() {
    local header line_no=0 line
    [ -e "$PROVIDER_JOURNAL" ] || [ -L "$PROVIDER_JOURNAL" ] || return 0
    if [ -L "$PROVIDER_JOURNAL" ]; then
        die "provider journal is a symlink: $PROVIDER_JOURNAL"
    fi
    if [ ! -f "$PROVIDER_JOURNAL" ] || [ ! -r "$PROVIDER_JOURNAL" ]; then
        die "provider journal is missing or not readable: $PROVIDER_JOURNAL"
    fi
    local mode
    mode=$(file_mode "$PROVIDER_JOURNAL") || die "cannot stat provider journal"
    if [ "$((8#$mode))" -ne "$((8#600))" ]; then
        die "provider journal mode must be 0600 (found $mode): $PROVIDER_JOURNAL"
    fi
    IFS= read -r header < "$PROVIDER_JOURNAL" || true
    if [ "$header" != "$PROVIDER_JOURNAL_HEADER" ]; then
        die "provider journal header is invalid: $PROVIDER_JOURNAL"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        [ "$line_no" -eq 1 ] && continue
        case "$line" in
            ''|'#'*) continue ;;
        esac
        IFS=$'\t' read -r -a fields <<< "$line"
        if [ "${#fields[@]}" -ne 8 ]; then
            die "provider journal record malformed at line $line_no"
        fi
        if ! is_valid_key "${fields[1]}"; then
            die "provider journal invalid key at line $line_no"
        fi
        if ! is_sha256_hex "${fields[2]}"; then
            die "provider journal invalid sha256 at line $line_no"
        fi
        if ! is_uint "${fields[3]}"; then
            die "provider journal invalid bytes at line $line_no"
        fi
    done < "$PROVIDER_JOURNAL"
    return 0
}

ensure_journal_for_put() {
    local tmp
    if [ -e "$PROVIDER_JOURNAL" ] || [ -L "$PROVIDER_JOURNAL" ]; then
        validate_journal_if_present
        return 0
    fi
    tmp=$(mktemp "$ROOT_DIR/.provider-journal.XXXXXX") || die "cannot create provider journal temporary file"
    printf '%s\n' "$PROVIDER_JOURNAL_HEADER" > "$tmp" || { rm -f -- "$tmp"; die "cannot write provider journal header"; }
    chmod 600 "$tmp" || { rm -f -- "$tmp"; die "cannot chmod provider journal temporary file"; }
    fsync_path "$tmp" || { rm -f -- "$tmp"; die "cannot fsync provider journal temporary file"; }
    if ! ln -- "$tmp" "$PROVIDER_JOURNAL" 2>/dev/null; then
        rm -f -- "$tmp"
        if [ ! -e "$PROVIDER_JOURNAL" ] || [ -L "$PROVIDER_JOURNAL" ]; then
            die "cannot publish provider journal"
        fi
        validate_journal_if_present
        return 0
    fi
    rm -f -- "$tmp"
    fsync_path "$ROOT_DIR" || die "cannot fsync provider root after journal creation"
    return 0
}

journal_lookup() {
    # Sets JL_RECORD (tab line) and JL_FOUND=0/1. Fails on duplicate records.
    local key=$1 out rc
    JL_RECORD=""
    JL_FOUND=0
    [ -e "$PROVIDER_JOURNAL" ] || { [ -L "$PROVIDER_JOURNAL" ] && die "provider journal is a symlink"; return 0; }
    validate_journal_if_present
    set +e
    out=$(awk -F '\t' -v k="$key" '
        /^#/ || NF == 0 { next }
        $2 == k { n++; last = $0 }
        END {
            if (n > 1) { print "DUPLICATE"; exit 3 }
            if (n == 1) { print last }
        }
    ' "$PROVIDER_JOURNAL")
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        die "provider journal has duplicate records for key"
    fi
    if [ -n "$out" ]; then
        JL_RECORD=$out
        JL_FOUND=1
    fi
    return 0
}

parse_journal_record() {
    # parse JL_RECORD into JR_TS JR_KEY JR_SHA JR_BYTES JR_VERSION JR_ETAG
    local fields
    IFS=$'\t' read -r -a fields <<< "$JL_RECORD"
    if [ "${#fields[@]}" -ne 8 ]; then
        die "provider journal record malformed"
    fi
    JR_SHA=$(lower_hex "${fields[2]}")
    JR_BYTES=${fields[3]}
    JR_VERSION=${fields[4]}
    JR_ETAG=${fields[5]}
    return 0
}

ensure_objects_dir() {
    if [ -L "$OBJ_ROOT" ]; then
        die "provider objects directory is a symlink: $OBJ_ROOT"
    fi
    if [ ! -e "$OBJ_ROOT" ]; then
        mkdir -- "$OBJ_ROOT" || die "cannot create provider objects directory"
        chmod 700 "$OBJ_ROOT" 2>/dev/null || true
        fsync_path "$ROOT_DIR" || die "cannot fsync provider root after creating objects directory"
    fi
    if [ ! -d "$OBJ_ROOT" ] || [ ! -w "$OBJ_ROOT" ] || [ ! -x "$OBJ_ROOT" ]; then
        die "provider objects directory is not a writable directory: $OBJ_ROOT"
    fi
}

object_path_for_read() {
    # Read-only key path resolution; sets OBJ_PARENT and OBJ_PATH.
    local key=$1 rest=$1 seg current parent
    if [ -L "$OBJ_ROOT" ]; then
        die "provider objects directory is a symlink: $OBJ_ROOT"
    fi
    if [ ! -d "$OBJ_ROOT" ]; then
        die "provider objects directory is missing or not a directory: $OBJ_ROOT"
    fi
    current=$OBJ_ROOT
    while :; do
        case "$rest" in
            */*)
                seg=${rest%%/*}
                rest=${rest#*/}
                current="$current/$seg"
                if [ -L "$current" ]; then
                    die "refusing symlink in provider object path"
                fi
                if [ ! -d "$current" ]; then
                    die "provider object directory is missing: $key"
                fi
                ;;
            *)
                break
                ;;
        esac
    done
    parent=$current
    OBJ_PARENT=$parent
    OBJ_PATH="$parent/$rest"
    if [ -L "$OBJ_PATH" ]; then
        die "refusing symlink provider object path: $OBJ_PATH"
    fi
}

object_path_for_write() {
    # Validate/create path components for key; sets OBJ_PARENT and OBJ_PATH.
    local key=$1 rest=$1 seg current parent
    ensure_objects_dir
    current=$OBJ_ROOT
    while :; do
        case "$rest" in
            */*)
                seg=${rest%%/*}
                rest=${rest#*/}
                current="$current/$seg"
                if [ -L "$current" ]; then
                    die "refusing symlink in provider object path"
                fi
                if [ -e "$current" ] && [ ! -d "$current" ]; then
                    die "provider object path component is not a directory"
                fi
                if [ ! -e "$current" ]; then
                    mkdir -- "$current" || die "cannot create provider object directory"
                    chmod 700 "$current" 2>/dev/null || true
                    fsync_path "$(dirname -- "$current")" || die "cannot fsync provider object parent directory"
                fi
                ;;
            *)
                break
                ;;
        esac
    done
    parent=$current
    OBJ_PARENT=$parent
    OBJ_PATH="$parent/$rest"
    if [ -L "$OBJ_PATH" ]; then
        die "refusing symlink provider object path: $OBJ_PATH"
    fi
}

verify_object_integrity() {
    # Usage: verify_object_integrity KEY EXPECTED_SHA EXPECTED_BYTES
    local key=$1 exp_sha=$2 exp_bytes=$3 actual_sha actual_bytes
    object_path_for_read "$key"
    if [ ! -e "$OBJ_PATH" ]; then
        die "provider object missing from store: $key"
    fi
    if [ ! -f "$OBJ_PATH" ] || [ ! -r "$OBJ_PATH" ]; then
        die "provider object is not a regular readable file: $key"
    fi
    actual_sha=$(sha256_file "$OBJ_PATH") || die "cannot hash provider object"
    actual_sha=$(lower_hex "$actual_sha")
    actual_bytes=$(bytes_of "$OBJ_PATH") || die "cannot stat provider object bytes"
    if [ "$actual_sha" != "$exp_sha" ] || [ "$actual_bytes" != "$exp_bytes" ]; then
        die "provider object content mismatch (tampered or corrupt): $key"
    fi
}

validate_object_lock_mode_arg() {
    case "$1" in
        ''|COMPLIANCE|GOVERNANCE) return 0 ;;
        *) usage_error "invalid --object-lock-mode '$1' (expected COMPLIANCE or GOVERNANCE)" ;;
    esac
}

do_put() {
    local config="" key="" file="" want_sha="" want_bytes="" retention="" lock_mode=""
    local src_sha src_bytes actual_sha actual_bytes version etag
    local dest tmp filedir lock_mode_field
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config) need_value "$1" "$#" "${2:-}"; config=$2; shift 2 ;;
            --config=*) config=${1#*=}; [ -n "$config" ] || usage_error "option --config requires a non-empty value"; shift ;;
            --key) need_value "$1" "$#" "${2:-}"; key=$2; shift 2 ;;
            --key=*) key=${1#*=}; shift ;;
            --file) need_value "$1" "$#" "${2:-}"; file=$2; shift 2 ;;
            --file=*) file=${1#*=}; shift ;;
            --sha256) need_value "$1" "$#" "${2:-}"; want_sha=$2; shift 2 ;;
            --sha256=*) want_sha=${1#*=}; shift ;;
            --bytes) need_value "$1" "$#" "${2:-}"; want_bytes=$2; shift 2 ;;
            --bytes=*) want_bytes=${1#*=}; shift ;;
            --retention-days) need_value "$1" "$#" "${2:-}"; retention=$2; shift 2 ;;
            --retention-days=*) retention=${1#*=}; shift ;;
            --object-lock-mode) need_value "$1" "$#" "${2:-}"; lock_mode=$2; shift 2 ;;
            --object-lock-mode=*) lock_mode=${1#*=}; shift ;;
            -h|--help) usage; exit 0 ;;
            *) usage_error "unknown put option: $1" ;;
        esac
    done
    [ -n "$config" ] || usage_error "put requires --config FILE"
    [ -n "$key" ] || usage_error "put requires --key KEY"
    is_valid_key "$key" || usage_error "invalid --key (must be a safe relative key)"
    [ -n "$file" ] || usage_error "put requires --file LOCAL"
    [ -n "$want_sha" ] || usage_error "put requires --sha256 HEX"
    is_sha256_hex "$want_sha" || usage_error "invalid --sha256 (expected 64 hex characters)"
    want_sha=$(lower_hex "$want_sha")
    [ -n "$want_bytes" ] || usage_error "put requires --bytes N"
    is_uint "$want_bytes" || usage_error "invalid --bytes (expected non-negative integer)"
    [ -n "$retention" ] || usage_error "put requires --retention-days D"
    is_uint "$retention" || usage_error "invalid --retention-days (expected integer >= 1)"
    [ "$retention" -ge 1 ] || usage_error "invalid --retention-days (expected >= 1)"
    if [ -n "$lock_mode" ]; then
        validate_object_lock_mode_arg "$lock_mode"
    fi

    load_config "$config"
    validate_journal_if_present

    case "$file" in
        *$'\n'*|*$'\r'*) die "source file path contains control characters" ;;
    esac
    if [ -L "$file" ]; then
        die "refusing symlink source file: $file"
    fi
    if [ ! -e "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
        die "source file is missing or not a regular readable file: $file"
    fi
    src_sha=$(sha256_file "$file") || die "cannot hash source file"
    src_sha=$(lower_hex "$src_sha")
    src_bytes=$(bytes_of "$file") || die "cannot stat source file bytes"
    if [ "$src_sha" != "$want_sha" ] || [ "$src_bytes" != "$want_bytes" ]; then
        die "source file does not match --sha256/--bytes (expected $want_sha/$want_bytes got $src_sha/$src_bytes)"
    fi

    journal_lookup "$key"
    if [ "$JL_FOUND" -eq 1 ]; then
        parse_journal_record
        if [ "$JR_SHA" != "$want_sha" ] || [ "$JR_BYTES" != "$want_bytes" ]; then
            die "conflicting existing provider object for key (refusing overwrite): $key"
        fi
        verify_object_integrity "$key" "$JR_SHA" "$JR_BYTES"
        print_record put exists "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG"
        return 0
    fi

    object_path_for_write "$key"
    if [ -e "$OBJ_PATH" ]; then
        die "provider object exists without journal record (orphan/conflict; refusing overwrite): $key"
    fi
    ensure_journal_for_put

    dest=$OBJ_PATH
    filedir=$OBJ_PARENT
    tmp=$(mktemp "$filedir/.put.XXXXXX") || die "cannot create provider staging file"
    PUT_TMP=$tmp
    chmod 600 "$tmp" 2>/dev/null || true
    cp -- "$file" "$tmp" || die "cannot stage provider object"
    chmod 600 "$tmp" 2>/dev/null || true
    actual_sha=$(sha256_file "$tmp") || die "cannot hash staged provider object"
    actual_sha=$(lower_hex "$actual_sha")
    actual_bytes=$(bytes_of "$tmp") || die "cannot stat staged provider object bytes"
    if [ "$actual_sha" != "$want_sha" ] || [ "$actual_bytes" != "$want_bytes" ]; then
        die "staged provider object mismatch (expected $want_sha/$want_bytes got $actual_sha/$actual_bytes)"
    fi
    fsync_path "$tmp" || die "cannot fsync staged provider object"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        die "provider object appeared concurrently (refusing overwrite): $key"
    fi
    if ! ln -- "$tmp" "$dest" 2>/dev/null; then
        die "cannot publish provider object atomically (exists/concurrent conflict): $key"
    fi
    rm -f -- "$tmp"
    PUT_TMP=""
    chmod 0444 "$dest" || die "cannot set provider object mode 0444"
    fsync_path "$filedir" || die "cannot fsync provider object directory"

    version=$(version_for "$want_sha")
    etag=$want_sha
    lock_mode_field=${lock_mode:-none}
    if ! printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$(now_utc)" "$key" "$want_sha" "$want_bytes" "$version" "$etag" \
            "$retention" "$lock_mode_field" >> "$PROVIDER_JOURNAL"; then
        rm -f -- "$dest"
        fsync_path "$filedir" >/dev/null 2>&1 || true
        die "cannot append provider journal record for key"
    fi
    if ! fsync_path "$PROVIDER_JOURNAL"; then
        die "cannot fsync provider journal after append"
    fi
    fsync_path "$ROOT_DIR" || die "cannot fsync provider root after put"
    print_record put stored "$key" "$version" "$want_sha" "$want_bytes" "$etag"
}

do_stat() {
    local config="" key=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config) need_value "$1" "$#" "${2:-}"; config=$2; shift 2 ;;
            --config=*) config=${1#*=}; [ -n "$config" ] || usage_error "option --config requires a non-empty value"; shift ;;
            --key) need_value "$1" "$#" "${2:-}"; key=$2; shift 2 ;;
            --key=*) key=${1#*=}; shift ;;
            -h|--help) usage; exit 0 ;;
            *) usage_error "unknown stat option: $1" ;;
        esac
    done
    [ -n "$config" ] || usage_error "stat requires --config FILE"
    [ -n "$key" ] || usage_error "stat requires --key KEY"
    is_valid_key "$key" || usage_error "invalid --key (must be a safe relative key)"
    load_config "$config"
    journal_lookup "$key"
    if [ "$JL_FOUND" -ne 1 ]; then
        die "object not found: $key"
    fi
    parse_journal_record
    verify_object_integrity "$key" "$JR_SHA" "$JR_BYTES"
    print_record stat present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG"
}

do_get() {
    local config="" key="" output="" exp_sha="" exp_bytes=""
    local parent tmp dest actual_sha actual_bytes mode
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config) need_value "$1" "$#" "${2:-}"; config=$2; shift 2 ;;
            --config=*) config=${1#*=}; [ -n "$config" ] || usage_error "option --config requires a non-empty value"; shift ;;
            --key) need_value "$1" "$#" "${2:-}"; key=$2; shift 2 ;;
            --key=*) key=${1#*=}; shift ;;
            --output) need_value "$1" "$#" "${2:-}"; output=$2; shift 2 ;;
            --output=*) output=${1#*=}; shift ;;
            --expected-sha256) need_value "$1" "$#" "${2:-}"; exp_sha=$2; shift 2 ;;
            --expected-sha256=*) exp_sha=${1#*=}; shift ;;
            --expected-bytes) need_value "$1" "$#" "${2:-}"; exp_bytes=$2; shift 2 ;;
            --expected-bytes=*) exp_bytes=${1#*=}; shift ;;
            -h|--help) usage; exit 0 ;;
            *) usage_error "unknown get option: $1" ;;
        esac
    done
    [ -n "$config" ] || usage_error "get requires --config FILE"
    [ -n "$key" ] || usage_error "get requires --key KEY"
    is_valid_key "$key" || usage_error "invalid --key (must be a safe relative key)"
    [ -n "$output" ] || usage_error "get requires --output FILE"
    case "$output" in
        *$'\n'*|*$'\r'*) usage_error "invalid --output path" ;;
    esac
    if [ -n "$exp_sha" ]; then
        is_sha256_hex "$exp_sha" || usage_error "invalid --expected-sha256"
        exp_sha=$(lower_hex "$exp_sha")
    fi
    if [ -n "$exp_bytes" ]; then
        is_uint "$exp_bytes" || usage_error "invalid --expected-bytes"
    fi
    load_config "$config"
    journal_lookup "$key"
    if [ "$JL_FOUND" -ne 1 ]; then
        die "object not found: $key"
    fi
    parse_journal_record
    if [ -n "$exp_sha" ] && [ "$JR_SHA" != "$exp_sha" ]; then
        die "stored object sha256 does not match --expected-sha256"
    fi
    if [ -n "$exp_bytes" ] && [ "$JR_BYTES" != "$exp_bytes" ]; then
        die "stored object bytes do not match --expected-bytes"
    fi
    verify_object_integrity "$key" "$JR_SHA" "$JR_BYTES"

    if [ -L "$output" ]; then
        die "refusing symlink output path: $output"
    fi
    if [ -e "$output" ]; then
        if [ ! -f "$output" ] || [ ! -r "$output" ]; then
            die "refusing non-regular output path: $output"
        fi
        actual_sha=$(sha256_file "$output") || die "cannot hash existing output file"
        actual_sha=$(lower_hex "$actual_sha")
        actual_bytes=$(bytes_of "$output") || die "cannot stat existing output file bytes"
        if [ "$actual_sha" != "$JR_SHA" ] || [ "$actual_bytes" != "$JR_BYTES" ]; then
            die "refusing to overwrite differing existing output file: $output"
        fi
        print_record get present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG"
        return 0
    fi
    parent=$(dirname -- "$output")
    if [ -L "$parent" ]; then
        die "refusing symlink output parent directory: $parent"
    fi
    if [ ! -d "$parent" ]; then
        die "output parent directory is missing or not a directory: $parent"
    fi
    tmp=$(mktemp "$parent/.offsite-worm-get.XXXXXX") || die "cannot create output staging file"
    GET_TMP=$tmp
    chmod 600 "$tmp" 2>/dev/null || true
    cp -- "$OBJ_PATH" "$tmp" || die "cannot copy provider object to staging file"
    chmod 600 "$tmp" 2>/dev/null || true
    actual_sha=$(sha256_file "$tmp") || die "cannot hash staged provider object"
    actual_sha=$(lower_hex "$actual_sha")
    actual_bytes=$(bytes_of "$tmp") || die "cannot stat staged provider object bytes"
    if [ "$actual_sha" != "$JR_SHA" ] || [ "$actual_bytes" != "$JR_BYTES" ]; then
        die "staged provider object mismatch (expected $JR_SHA/$JR_BYTES got $actual_sha/$actual_bytes)"
    fi
    fsync_path "$tmp" || die "cannot fsync staged provider object"
    if [ -e "$output" ] || [ -L "$output" ]; then
        die "refusing to overwrite output path that appeared concurrently: $output"
    fi
    if ! ln -- "$tmp" "$output" 2>/dev/null; then
        die "cannot publish output atomically (exists/concurrent conflict): $output"
    fi
    rm -f -- "$tmp"
    GET_TMP=""
    fsync_path "$parent" || die "cannot fsync output parent directory"
    mode=$(file_mode "$output") || mode=""
    if ! mode_is_private "$mode"; then
        die "published output file is not private (mode $mode)"
    fi
    print_record get present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG"
}

do_list() {
    local config="" prefix="" prefix_set=0
    local line fields key version sha bytes etag first=1 out_file
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config) need_value "$1" "$#" "${2:-}"; config=$2; shift 2 ;;
            --config=*) config=${1#*=}; [ -n "$config" ] || usage_error "option --config requires a non-empty value"; shift ;;
            --prefix) need_value "$1" "$#" "${2:-}"; prefix=$2; prefix_set=1; shift 2 ;;
            --prefix=*) prefix=${1#*=}; prefix_set=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) usage_error "unknown list option: $1" ;;
        esac
    done
    [ -n "$config" ] || usage_error "list requires --config FILE"
    if [ "$prefix_set" -eq 1 ]; then
        is_valid_list_prefix "$prefix" || usage_error "invalid --prefix (must be a safe relative key prefix)"
    fi
    load_config "$config"
    validate_journal_if_present
    out_file=$(mktemp "${TMPDIR:-/tmp}/pgrust-ow-list.XXXXXX") || die "cannot create list temporary file"
    # Pick up cleanup via GET_TMP only if unset; use a dedicated trap-safe path.
    GET_TMP=$out_file
    printf '{"schema":"%s","operation":"list","provider":"%s","objects":[' "$RESULT_SCHEMA" "$PROVIDER_NAME" > "$out_file" || die "cannot build list result"
    if [ -e "$PROVIDER_JOURNAL" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            IFS=$'\t' read -r -a fields <<< "$line"
            key=${fields[1]}
            if [ "$prefix_set" -eq 1 ]; then
                case "$key" in
                    "$prefix"*) ;;
                    *) continue ;;
                esac
            fi
            sha=$(lower_hex "${fields[2]}")
            bytes=${fields[3]}
            version=${fields[4]}
            etag=${fields[5]}
            verify_object_integrity "$key" "$sha" "$bytes"
            if [ "$first" -eq 1 ]; then
                first=0
            else
                printf ',' >> "$out_file"
            fi
            printf '{"key":"%s","bytes":%s,"sha256":"%s","version_id":"%s","object_lock_mode":"none","retain_until_utc":null,"worm_proven":false,"etag":%s}' \
                "$(json_escape "$key")" "$bytes" "$sha" "$(json_escape "$version")" "$(json_opt_str "$etag")" >> "$out_file" \
                || die "cannot build list result"
        done <<EOF
$(awk -F '\t' '/^#/ || NF == 0 { next } NF != 8 { print "MALFORMED"; exit 2 } { print $2 "\t" $0 }' "$PROVIDER_JOURNAL" 2>/dev/null | LC_ALL=C sort | cut -f2-)
EOF
    fi
    printf ']}\n' >> "$out_file" || die "cannot finish list result"
    cat -- "$out_file"
    rm -f -- "$out_file"
    GET_TMP=""
}

main() {
    local sub=${1:-}
    case "$sub" in
        -h|--help|'')
            if [ -z "$sub" ]; then
                usage_error "missing subcommand"
            fi
            usage
            exit 0
            ;;
        put|stat|get|list)
            shift
            "do_$sub" "$@"
            ;;
        *)
            usage_error "unknown subcommand: $sub"
            ;;
    esac
}

main "$@"
