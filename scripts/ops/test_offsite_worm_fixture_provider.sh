#!/usr/bin/env bash
# W243 TEST FIXTURE provider for the offsite/WORM provider contract.
# NOT a real WORM/cloud provider: it is a local directory stub used by
# scripts/ops/test_offsite_worm.sh and the W243 live validation to simulate a
# provider that reports enforced COMPLIANCE/GOVERNANCE object-lock retention
# and version IDs. It is explicitly a local fake/stub, not cloud WORM.
#
# Implements the exact contract CLI:
#   test_offsite_worm_fixture_provider.sh <put|stat|get|list> --config FILE ...
#
# Config (mode 0600, non-symlink, operator-owned): key=value or flat JSON with:
#   root=DIR                 required storage root
#   provider_name=NAME       optional result provider identifier
#                            (default fake-worm-stub)
#   behavior=NAME            optional fault-injection behavior (default normal)
#   default_mode=MODE        COMPLIANCE|GOVERNANCE|none (default COMPLIANCE)
#   fail_on_key=SUBSTRING    optional put failure when key contains substring
#
# Test-only env overrides (inherited from manager, never logged by manager):
#   OW_FIXTURE_BEHAVIOR      overrides config behavior
#   OW_FIXTURE_FAIL_KEY      overrides fail_on_key
#   OW_FIXTURE_SECRET        secret text written to stderr for secret-sweep
#                            behaviors (never written to stdout/argv/journal)
#   OW_FIXTURE_ARGV_LOG      optional file to append provider argv lines
#
# Behaviors: normal, mode_none, false_proof, short_retention, expired,
# worm_true_null_retention, malformed_json, extra_stdout, missing_field,
# nonzero, secret_stderr_ok, corrupt_get.
#
# Exit codes: 0 success, 1 operation/validation error, 2 usage/config error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=scripts/ops/offsite_worm_lib.sh
. "$SCRIPT_DIR/offsite_worm_lib.sh"

RESULT_SCHEMA="pgrust-offsite-worm-provider-result-v1"
PROVIDER_NAME="fake-worm-stub"
PROVIDER_JOURNAL_HEADER="# format=pgrust-offsite-worm-fixture-provider-journal-v1"
PROVIDER_JOURNAL=""
OBJ_ROOT=""
ROOT_DIR=""
CFG_BEHAVIOR=""
CFG_DEFAULT_MODE=""
CFG_FAIL_ON_KEY=""
BEHAVIOR="normal"
DEFAULT_MODE="COMPLIANCE"
FAIL_ON_KEY=""
PUT_TMP=""
GET_TMP=""

usage() {
    cat <<'EOF'
Usage: test_offsite_worm_fixture_provider.sh <subcommand> --config FILE [options]

TEST FIXTURE ONLY simulated WORM provider for the offsite/WORM provider
contract. It stores objects under a local directory and reports configured
object-lock mode/retention/version proof fields to exercise the manager's
--require-worm path. It is NOT cloud WORM/object-lock and provides no real
immutability.

Subcommands:
  put  --config FILE --key KEY --file LOCAL --sha256 HEX --bytes N
       --retention-days D [--object-lock-mode COMPLIANCE|GOVERNANCE]
  stat --config FILE --key KEY
  get  --config FILE --key KEY --output FILE
       [--expected-sha256 HEX] [--expected-bytes N]
  list --config FILE [--prefix PREFIX]

Config FILE must be mode 0600 non-symlink, key=value or flat JSON:
root=DIR, optional provider_name, behavior, default_mode, fail_on_key.
Test-only env knobs override behavior/fail key/secret output (see script).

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

fixture_secret_value() {
    printf '%s' "${OW_FIXTURE_SECRET:-fixture-secret-token-123}"
}

load_config() {
    local cfg=$1
    if ! validate_config_file "$cfg" "provider config"; then
        config_error "$ow_lib_error"
    fi
    if ! load_flat_config "$cfg"; then
        config_error "$ow_lib_error"
    fi
    if ! config_has_only_keys $'root\nprovider_name\nbehavior\ndefault_mode\nfail_on_key'; then
        config_error "$ow_lib_error"
    fi
    ROOT_DIR=${CFG_root:-}
    if [ -z "$ROOT_DIR" ]; then
        config_error "provider config missing required key: root"
    fi
    PROVIDER_NAME=${CFG_provider_name:-fake-worm-stub}
    if [[ ! "$PROVIDER_NAME" =~ ^[A-Za-z0-9._-]{1,128}$ ]]; then
        config_error "provider_name must match [A-Za-z0-9._-]{1,128}"
    fi
    CFG_BEHAVIOR=${CFG_behavior:-normal}
    CFG_DEFAULT_MODE=${CFG_default_mode:-COMPLIANCE}
    CFG_FAIL_ON_KEY=${CFG_fail_on_key:-}
    BEHAVIOR=${OW_FIXTURE_BEHAVIOR:-$CFG_BEHAVIOR}
    case "$BEHAVIOR" in
        normal|mode_none|false_proof|short_retention|expired|worm_true_null_retention|malformed_json|extra_stdout|missing_field|nonzero|secret_stderr_ok|corrupt_get) ;;
        *) config_error "unsupported test fixture behavior: $BEHAVIOR" ;;
    esac
    DEFAULT_MODE=$CFG_DEFAULT_MODE
    case "$DEFAULT_MODE" in
        COMPLIANCE|GOVERNANCE|none) ;;
        *) config_error "default_mode must be COMPLIANCE, GOVERNANCE, or none" ;;
    esac
    FAIL_ON_KEY=${OW_FIXTURE_FAIL_KEY:-$CFG_FAIL_ON_KEY}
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

early_behavior() {
    case "$BEHAVIOR" in
        nonzero)
            printf 'fixture provider simulated failure %s\n' "$(fixture_secret_value)" >&2
            exit 1
            ;;
        malformed_json)
            printf 'this-is-not-json\n'
            exit 0
            ;;
        secret_stderr_ok)
            printf 'unexpected provider detail token=%s\n' "$(fixture_secret_value)" >&2
            ;;
    esac
}

json_record_line() {
    # op status key version sha bytes etag mode retain worm_proven
    local op=$1 status=$2 key=$3 version=$4 sha=$5 bytes=$6 etag=$7 mode=$8 retain=$9 worm=${10}
    local version_field
    if [ "$BEHAVIOR" = "missing_field" ]; then
        version_field=""
    else
        version_field=",\"version_id\":\"$(json_escape "$version")\""
    fi
    printf '{"schema":"%s","operation":"%s","status":"%s","key":"%s"%s,"sha256":"%s","bytes":%s,"object_lock_mode":"%s","retain_until_utc":%s,"worm_proven":%s,"provider":"%s","etag":%s}\n' \
        "$RESULT_SCHEMA" "$op" "$status" "$(json_escape "$key")" "$version_field" \
        "$sha" "$bytes" "$mode" "$(json_opt_str "$retain")" "$worm" "$PROVIDER_NAME" "$(json_opt_str "$etag")"
    if [ "$BEHAVIOR" = "extra_stdout" ]; then
        printf 'EXTRA_STDOUT_LINE\n'
    fi
}

version_for() {
    printf 'fake-v1-%s' "${1:0:16}"
}

validate_journal_if_present() {
    local header line_no=0 line fields mode
    [ -e "$PROVIDER_JOURNAL" ] || [ -L "$PROVIDER_JOURNAL" ] || return 0
    if [ -L "$PROVIDER_JOURNAL" ]; then
        die "provider journal is a symlink: $PROVIDER_JOURNAL"
    fi
    if [ ! -f "$PROVIDER_JOURNAL" ] || [ ! -r "$PROVIDER_JOURNAL" ]; then
        die "provider journal is missing or not readable: $PROVIDER_JOURNAL"
    fi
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
        if [ "${#fields[@]}" -ne 11 ]; then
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
        case "${fields[6]}" in
            COMPLIANCE|GOVERNANCE|none) ;;
            *) die "provider journal invalid object_lock_mode at line $line_no" ;;
        esac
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
    local fields
    IFS=$'\t' read -r -a fields <<< "$JL_RECORD"
    if [ "${#fields[@]}" -ne 11 ]; then
        die "provider journal record malformed"
    fi
    JR_SHA=$(lower_hex "${fields[2]}")
    JR_BYTES=${fields[3]}
    JR_VERSION=${fields[4]}
    JR_ETAG=${fields[5]}
    JR_MODE=${fields[6]}
    JR_RETAIN=${fields[7]}
    [ "$JR_RETAIN" = "-" ] && JR_RETAIN=""
    JR_WORM=${fields[8]}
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

compute_proof() {
    # Inputs: mode, retention_days, now_epoch. Sets PROOF_MODE PROOF_RETAIN PROOF_WORM.
    local mode=$1 days=$2 now=$3 retain_epoch=""
    PROOF_MODE=$mode
    PROOF_RETAIN=""
    PROOF_WORM=false
    if [ "$BEHAVIOR" = "mode_none" ]; then
        PROOF_MODE=none
        PROOF_RETAIN=""
        PROOF_WORM=false
        return 0
    fi
    if [ "$mode" = "none" ]; then
        PROOF_MODE=none
        PROOF_RETAIN=""
        PROOF_WORM=false
        return 0
    fi
    PROOF_MODE=$mode
    case "$BEHAVIOR" in
        short_retention) retain_epoch=$((now + 60)) ;;
        expired) retain_epoch=$((now - 3600)) ;;
        worm_true_null_retention) retain_epoch="" ;;
        *)
            if [ -n "${OW_FIXTURE_RETENTION_SECONDS:-}" ] && is_uint "$OW_FIXTURE_RETENTION_SECONDS"; then
                retain_epoch=$((now + OW_FIXTURE_RETENTION_SECONDS))
            else
                retain_epoch=$((now + days * 86400))
            fi
            ;;
    esac
    if [ -n "$retain_epoch" ]; then
        PROOF_RETAIN=$(epoch_to_utc "$retain_epoch") || die "cannot format retention time"
    fi
    case "$BEHAVIOR" in
        false_proof) PROOF_WORM=false ;;
        *) PROOF_WORM=true ;;
    esac
    return 0
}

do_put() {
    local config="" key="" file="" want_sha="" want_bytes="" retention="" lock_mode=""
    local src_sha src_bytes actual_sha actual_bytes version etag dest tmp filedir
    local req_mode mode_field now_epoch proof_retain_norm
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
    case "$lock_mode" in
        ''|COMPLIANCE|GOVERNANCE) ;;
        *) usage_error "invalid --object-lock-mode '$lock_mode' (expected COMPLIANCE or GOVERNANCE)" ;;
    esac

    load_config "$config"
    early_behavior
    if [ -n "$FAIL_ON_KEY" ]; then
        case "$key" in
            *"$FAIL_ON_KEY"*)
                printf 'fixture provider simulated failure for key %s\n' "$key" >&2
                exit 1
                ;;
        esac
    fi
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
        if [ -n "$lock_mode" ] && [ "$JR_MODE" != "$lock_mode" ]; then
            die "conflicting existing object_lock_mode for key (refusing overwrite): $key"
        fi
        verify_object_integrity "$key" "$JR_SHA" "$JR_BYTES"
        if [ -z "${OW_FIXTURE_SKIP_RETENTION_CONFLICT:-}" ]; then
            if [ -n "$JR_RETAIN" ]; then
                local ex_epoch now_e need_e
                ex_epoch=$(utc_to_epoch "$JR_RETAIN") || die "stored retain_until_utc is invalid"
                now_e=${OW_NOW_EPOCH:-$(now_epoch)}
                need_e=$((now_e + retention * 86400))
                if [ "$ex_epoch" -lt $((need_e - 300)) ]; then
                    die "conflicting shorter existing retention for key (refusing overwrite): $key"
                fi
            elif [ "$JR_MODE" != "none" ] && [ "$BEHAVIOR" != "worm_true_null_retention" ] && [ "$BEHAVIOR" != "false_proof" ]; then
                die "conflicting existing object without retention for key: $key"
            fi
        fi
        json_record_line put exists "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG" "$JR_MODE" "$JR_RETAIN" "$JR_WORM"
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

    now_epoch=${OW_NOW_EPOCH:-$(now_epoch)}
    mode_field=${lock_mode:-$DEFAULT_MODE}
    compute_proof "$mode_field" "$retention" "$now_epoch"
    version=$(version_for "$want_sha")
    etag=$want_sha
    proof_retain_norm=${PROOF_RETAIN:--}
    req_mode=${lock_mode:--}
    if ! printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$(now_utc)" "$key" "$want_sha" "$want_bytes" "$version" "$etag" \
            "$PROOF_MODE" "$proof_retain_norm" "$PROOF_WORM" "$retention" "$req_mode" >> "$PROVIDER_JOURNAL"; then
        rm -f -- "$dest"
        fsync_path "$filedir" >/dev/null 2>&1 || true
        die "cannot append provider journal record for key"
    fi
    if ! fsync_path "$PROVIDER_JOURNAL"; then
        die "cannot fsync provider journal after append"
    fi
    fsync_path "$ROOT_DIR" || die "cannot fsync provider root after put"
    json_record_line put stored "$key" "$version" "$want_sha" "$want_bytes" "$etag" "$PROOF_MODE" "$PROOF_RETAIN" "$PROOF_WORM"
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
    early_behavior
    journal_lookup "$key"
    if [ "$JL_FOUND" -ne 1 ]; then
        die "object not found: $key"
    fi
    parse_journal_record
    verify_object_integrity "$key" "$JR_SHA" "$JR_BYTES"
    json_record_line stat present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG" "$JR_MODE" "$JR_RETAIN" "$JR_WORM"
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
    early_behavior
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
        json_record_line get present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG" "$JR_MODE" "$JR_RETAIN" "$JR_WORM"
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
    if [ "$BEHAVIOR" = "corrupt_get" ]; then
        printf 'X' >> "$tmp" || die "cannot corrupt staged provider object"
    else
        actual_sha=$(sha256_file "$tmp") || die "cannot hash staged provider object"
        actual_sha=$(lower_hex "$actual_sha")
        actual_bytes=$(bytes_of "$tmp") || die "cannot stat staged provider object bytes"
        if [ "$actual_sha" != "$JR_SHA" ] || [ "$actual_bytes" != "$JR_BYTES" ]; then
            die "staged provider object mismatch (expected $JR_SHA/$JR_BYTES got $actual_sha/$actual_bytes)"
        fi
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
    json_record_line get present "$key" "$JR_VERSION" "$JR_SHA" "$JR_BYTES" "$JR_ETAG" "$JR_MODE" "$JR_RETAIN" "$JR_WORM"
}

do_list() {
    local config="" prefix="" prefix_set=0
    local line fields key version sha bytes etag mode retain worm first=1 key_list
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
    early_behavior
    validate_journal_if_present
    key_list=$(mktemp "${TMPDIR:-/tmp}/pgrust-ow-fixture-keys.XXXXXX") || die "cannot create list temporary file"
    GET_TMP=$key_list
    if [ -e "$PROVIDER_JOURNAL" ]; then
        awk -F '\t' '/^#/ || NF == 0 { next } NF != 11 { exit 2 } { print $2 }' "$PROVIDER_JOURNAL" | LC_ALL=C sort > "$key_list" || die "cannot read provider journal keys"
    fi
    printf '{"schema":"%s","operation":"list","provider":"%s","objects":[' "$RESULT_SCHEMA" "$PROVIDER_NAME"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        key=$line
        if [ "$prefix_set" -eq 1 ]; then
            case "$key" in
                "$prefix"*) ;;
                *) continue ;;
            esac
        fi
        journal_lookup "$key"
        [ "$JL_FOUND" -eq 1 ] || die "provider journal lookup failed during list"
        parse_journal_record
        sha=$JR_SHA
        bytes=$JR_BYTES
        version=$JR_VERSION
        etag=$JR_ETAG
        mode=$JR_MODE
        retain=$JR_RETAIN
        worm=$JR_WORM
        verify_object_integrity "$key" "$sha" "$bytes"
        if [ "$first" -eq 1 ]; then
            first=0
        else
            printf ','
        fi
        if [ "$BEHAVIOR" = "missing_field" ]; then
            printf '{"key":"%s","bytes":%s,"sha256":"%s","object_lock_mode":"%s","retain_until_utc":%s,"worm_proven":%s,"etag":%s}' \
                "$(json_escape "$key")" "$bytes" "$sha" "$mode" "$(json_opt_str "$retain")" "$worm" "$(json_opt_str "$etag")"
        else
            printf '{"key":"%s","bytes":%s,"sha256":"%s","version_id":"%s","object_lock_mode":"%s","retain_until_utc":%s,"worm_proven":%s,"etag":%s}' \
                "$(json_escape "$key")" "$bytes" "$sha" "$(json_escape "$version")" "$mode" "$(json_opt_str "$retain")" "$worm" "$(json_opt_str "$etag")"
        fi
    done < "$key_list"
    printf ']}\n'
    rm -f -- "$key_list"
    GET_TMP=""
    if [ "$BEHAVIOR" = "extra_stdout" ]; then
        printf 'EXTRA_STDOUT_LINE\n'
    fi
}

main() {
    local sub=${1:-}
    if [ -n "${OW_FIXTURE_ARGV_LOG:-}" ]; then
        printf 'sub=%s argc=%s %s\n' "$sub" "$#" "$*" >> "$OW_FIXTURE_ARGV_LOG" 2>/dev/null || true
    fi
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
