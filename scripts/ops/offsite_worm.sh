#!/usr/bin/env bash
# Offsite/WORM provider manager (W243).
#
# Ships a validated local immutable-style offsite directory to a provider that
# implements the contract in docs/production/offsite-worm-provider-contract.md,
# and verifies remote objects/proofs read-only. The manager operates on a local
# offsite spool only; backup scripts do not gain a network/cloud transport.
#
# Subcommands:
#   ship        Plan/apply provider.put for every file in --source-dir.
#               Default is dry-run (no provider calls, no journal writes).
#               --apply performs provider puts and appends the JSONL journal.
#   verify      Read-only provider stat/get of every source object into a
#               private temp dir; verifies sha256/bytes and WORM proof.
#   status      Validate and summarize an append-only journal JSONL file.
#   list-remote Validate provider list output (optional --prefix).
#
# WORM honesty: local immutable 0444/append-only directories are NOT WORM.
# Worm proof comes only from provider result fields (object_lock_mode
# COMPLIANCE/GOVERNANCE + future retain_until_utc + stable version_id +
# worm_proven=true). --require-worm rejects worm_proven=false / mode none /
# missing or short retention / expired retention.
#
# Exit codes: 0 success/PASS/PLANNED, 1 validation/runtime/provider failure,
# 2 usage error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=scripts/ops/offsite_worm_lib.sh
. "$SCRIPT_DIR/offsite_worm_lib.sh"

JOURNAL_SCHEMA="pgrust-offsite-worm-journal-v1"
REPORT_SCHEMA="pgrust-offsite-worm-report-v1"

SUB=""
SOURCE_DIR=""
SOURCE_DIR_SET=0
SOURCE_CANON=""
PROVIDER_COMMAND=""
PROVIDER_COMMAND_SET=0
PROVIDER_ARG_COUNT=0
PROVIDER_ARGS=()
PROVIDER_CMD=()
PROVIDER_CONFIG=""
PROVIDER_CONFIG_SET=0
KEY_PREFIX=""
KEY_PREFIX_SET=0
JOURNAL=""
JOURNAL_SET=0
JOURNAL_RESOLVED=""
RETENTION_DAYS=""
RETENTION_DAYS_SET=0
OBJECT_LOCK_MODE=""
OBJECT_LOCK_MODE_SET=0
REQUESTED_MODE=""
REQUIRE_WORM=0
ALLOW_NON_WORM=0
APPLY=0
CONFIRM_SHIP=0
DRY_RUN_FLAG=0
CHECK_FLAG=0
REPORT_JSON=""
REPORT_JSON_SET=0
REPORT_JSON_RESOLVED=""
REPORT_READY=0
REPORT_WRITTEN=0
REPORT_WRITING=0
REPORT_STATUS="PLANNED"
NOW_EPOCH_OPT=""
NOW_EPOCH_SET=0
NOW_EPOCH_RESOLVED=""
NOW_UTC=""
TOLERANCE=300
TOLERANCE_SET=0
PROVIDER_TIMEOUT=300
PROVIDER_TIMEOUT_SET=0
PREFIX=""
PREFIX_SET=0

WORK_DIR=""
PROVIDER_OUT=""
PROVIDER_ERR_BYTES=0
PROVIDER_FAIL_REASON=""
PROOF_ERROR=""
PROOF_WARNING=""
CHECK_REQUESTED_MODE=""
CHECK_REQUIRE_WORM=0
CHECK_RETENTION_DAYS=0
CHECK_NOW_EPOCH=0
CHECK_TOLERANCE=300

S_COUNT=0
S_REL=()
S_SHA=()
S_BYTES=()
S_KEY=()

OBJ_COUNT=0
OBJ_KEY=()
OBJ_SOURCE=()
OBJ_STATUS=()
OBJ_VERSION=()
OBJ_SHA=()
OBJ_BYTES=()
OBJ_MODE=()
OBJ_RETAIN=()
OBJ_RETAIN_NULL=()
OBJ_WORM=()
OBJ_PROVIDER=()
OBJ_ETAG=()
OBJ_ERROR=()
COUNT_PLANNED=0
COUNT_STORED=0
COUNT_EXISTS=0
COUNT_VERIFIED=0
COUNT_FAILED=0
COUNT_SKIPPED=0
WARN_COUNT=0
WARNINGS=()
ERR_COUNT=0
ERRORS=()
LAST_ERROR=""
PROVIDER_NAME_RESULT=""

usage() {
    cat <<'EOF'
Usage: offsite_worm.sh <ship|verify|status|list-remote> [options]

Offsite/WORM provider contract manager (W243). Ships a validated local
immutable-style offsite directory to a provider via the documented CLI
contract and verifies remote objects/proofs read-only. Local 0444 immutable
storage is NOT WORM; worm_proven=true requires provider-enforced
COMPLIANCE/GOVERNANCE object-lock retention proof.

ship --source-dir DIR --provider-command PATH --provider-config FILE
     --key-prefix PREFIX --journal FILE --retention-days D
     [--object-lock-mode COMPLIANCE|GOVERNANCE] [--require-worm]
     [--allow-non-worm] [--apply [--confirm-ship]] [--dry-run|--check]
     [--provider-timeout-seconds N] [--retention-tolerance-seconds N]
     [--now-epoch EPOCH] [--report-json FILE]
  Default is dry-run: validates source/config/journal/report paths and prints
  the plan without provider calls, journal writes, or provider mutations.
  --apply performs provider put for each source file (sorted recursive paths,
  key = PREFIX + "/" + relative path). --confirm-ship is an optional extra guard
  accepted only with --apply. --require-worm rejects unproven/non-WORM proofs
  and defaults the requested object-lock mode to COMPLIANCE. --allow-non-worm
  is accepted without --require-worm (mutually exclusive) and is not required
  for a local reference provider; without --require-worm a worm_proven=false
  result is recorded with a warning.

verify --source-dir DIR --provider-command PATH --provider-config FILE
       --key-prefix PREFIX [--journal FILE] [--retention-days D]
       [--require-worm] [--allow-non-worm] [--provider-timeout-seconds N]
       [--retention-tolerance-seconds N] [--now-epoch EPOCH]
       [--report-json FILE]
  Read-only: provider stat + get into a private temp directory, verifies every
  source file sha256/bytes and proof fields. Missing/short/expired retention,
  tampered bytes, proof false with --require-worm, malformed output, or
  provider failure fail closed. --retention-days defaults to 1 (0 requires
  only future retention). Optional --journal appends verify records.

status --journal FILE [--report-json FILE]
  Validate an append-only JSONL journal (schema pgrust-offsite-worm-journal-v1)
  and print/write a pgrust-offsite-worm-status-v1 summary. No provider calls.

list-remote --provider-command PATH --provider-config FILE [--prefix PREFIX]
            [--require-worm] [--allow-non-worm]
            [--provider-timeout-seconds N] [--now-epoch EPOCH]
            [--report-json FILE]
  Validate provider list output and print/record a summary without mutation.

Provider command:
  --provider-command PATH       Executable invoked directly as
                                PATH <subcommand> --config FILE ...
  --provider-command-arg ARG    Repeatable; explicit argv list replacing
                                --provider-command (first ARG must resolve to
                                an executable). No eval/word-splitting; each
                                occurrence is one literal argv element.

Security/limits:
  - Provider config FILE must be operator-owned mode 0600, non-symlink; content
    is never read/parsed/logged by the manager. Credentials stay in provider
    standard env/credential chains and are never placed in argv, stdout,
    report JSON, or journal.
  - Provider stdout must be one JSON result object (<=64KiB); malformed JSON,
    extra stdout, missing/invalid required fields, or nonzero exit fail closed.
    Provider stderr is never emitted raw; it is bounded/discarded and only the
    byte count is recorded.
  - No deletes/overwrites: provider puts are write-once/idempotent; conflicting
    bytes fail closed. No retention rotation/expiry automation is provided.
  - Journal and report files are mode 0600, atomic/append-only, non-symlink.
  - Report JSON schema: pgrust-offsite-worm-report-v1.

Exit codes: 0 success/PASS/PLANNED, 1 validation/runtime/provider failure,
2 usage error.
EOF
}

die() {
    LAST_ERROR=$*
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    if [ "$ERR_COUNT" -eq 0 ] || [ "${ERRORS[$((ERR_COUNT - 1))]:-}" != "$LAST_ERROR" ]; then
        ERRORS[ERR_COUNT]=$LAST_ERROR
        ERR_COUNT=$((ERR_COUNT + 1))
    fi
    REPORT_STATUS="FAIL"
    if [ "$REPORT_READY" -eq 1 ] && [ "$REPORT_WRITTEN" -eq 0 ] && [ "$REPORT_WRITING" -eq 0 ]; then
        write_report >/dev/null 2>&1 || true
        REPORT_WRITTEN=1
    fi
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
    WARNINGS[WARN_COUNT]=$*
    WARN_COUNT=$((WARN_COUNT + 1))
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
        usage_error "option $1 requires a non-empty value"
    fi
}

cleanup() {
    set +e
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
}
trap cleanup EXIT HUP INT TERM

jstr_or_null() {
    if [ -z "$1" ]; then
        printf 'null'
    else
        printf '"%s"' "$(json_escape "$1")"
    fi
}

bool_json() {
    if [ "$1" -eq 1 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

path_under_dir() {
    # Usage: path_under_dir TARGET DIR
    local target=$1 dir=$2
    case "$target" in
        "$dir"|"$dir"/*) return 0 ;;
    esac
    return 1
}

canonical_dir() {
    local dir=$1
    if [ -L "$dir" ]; then
        ow_lib_error="directory is a symlink (refusing): $dir"
        return 1
    fi
    if [ ! -d "$dir" ]; then
        ow_lib_error="directory does not exist or is not a directory: $dir"
        return 1
    fi
    if [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
        ow_lib_error="directory is not readable/searchable: $dir"
        return 1
    fi
    (cd -- "$dir" && pwd -P)
}

validate_source_dir() {
    local rows rel sha bytes key out
    if ! SOURCE_CANON=$(canonical_dir "$SOURCE_DIR"); then
        die "invalid --source-dir: $ow_lib_error"
    fi
    if ! out=$(perl "$OW_JSON_HELPER" source "$SOURCE_CANON" 2>&1); then
        die "source validation failed: $out"
    fi
    rows=$out
    S_COUNT=0
    while IFS=$'\t' read -r rel sha bytes; do
        [ -n "$rel" ] || continue
        if ! is_valid_key "$rel"; then
            die "source validation failed: unsafe relative source path: $rel"
        fi
        if ! is_sha256_hex "$sha" || ! is_uint "$bytes"; then
            die "source validation failed: invalid source object metadata: $rel"
        fi
        key="$KEY_PREFIX/$rel"
        if ! is_valid_key "$key"; then
            die "source validation failed: unsafe object key: $key"
        fi
        S_REL[S_COUNT]=$rel
        S_SHA[S_COUNT]=$(lower_hex "$sha")
        S_BYTES[S_COUNT]=$bytes
        S_KEY[S_COUNT]=$key
        S_COUNT=$((S_COUNT + 1))
    done <<EOF
$rows
EOF
    if [ "$S_COUNT" -lt 1 ]; then
        die "source validation failed: no files found in source directory"
    fi
    return 0
}

validate_provider_command() {
    local candidate resolved first
    if [ "$PROVIDER_COMMAND_SET" -eq 1 ] && [ "$PROVIDER_ARG_COUNT" -gt 0 ]; then
        usage_error "--provider-command and --provider-command-arg are mutually exclusive"
    fi
    if [ "$PROVIDER_COMMAND_SET" -eq 0 ] && [ "$PROVIDER_ARG_COUNT" -eq 0 ]; then
        usage_error "missing --provider-command PATH (or --provider-command-arg list)"
    fi
    if [ "$PROVIDER_COMMAND_SET" -eq 1 ]; then
        PROVIDER_CMD=("$PROVIDER_COMMAND")
    else
        PROVIDER_CMD=()
        first=${PROVIDER_ARGS[0]:-}
        local idx=0
        while [ "$idx" -lt "$PROVIDER_ARG_COUNT" ]; do
            PROVIDER_CMD[idx]=${PROVIDER_ARGS[idx]}
            idx=$((idx + 1))
        done
    fi
    candidate=${PROVIDER_CMD[0]:-}
    if [ -z "$candidate" ]; then
        usage_error "provider command executable is empty"
    fi
    case "$candidate" in
        *$'\n'*|*$'\r'*) usage_error "provider command contains control characters" ;;
    esac
    if [ "${#PROVIDER_CMD[@]}" -gt 0 ]; then
        local idx=1
        while [ "$idx" -lt "${#PROVIDER_CMD[@]}" ]; do
            case "${PROVIDER_CMD[$idx]}" in
                *$'\n'*|*$'\r'*) usage_error "provider command argument contains control characters" ;;
            esac
            idx=$((idx + 1))
        done
    fi
    case "$candidate" in
        */*)
            if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
                die "provider command is not an executable regular file: $candidate"
            fi
            ;;
        *)
            if ! resolved=$(command -v "$candidate" 2>/dev/null); then
                die "provider command not found on PATH: $candidate"
            fi
            if [ ! -x "$resolved" ]; then
                die "provider command is not executable: $candidate"
            fi
            PROVIDER_CMD[0]=$resolved
            ;;
    esac
    return 0
}

validate_config_option() {
    if ! validate_config_file "$PROVIDER_CONFIG" "provider config"; then
        die "$ow_lib_error"
    fi
}

prepare_journal_path() {
    # kind: dry-run | apply | verify | status
    local kind=$1 path=$JOURNAL parent base pcanon target mode
    path=$JOURNAL
    if [ -z "$path" ]; then
        usage_error "--journal FILE is required"
    fi
    case "$path" in
        *$'\n'*|*$'\r'*) usage_error "--journal path contains control characters" ;;
        */) usage_error "--journal path must be a file path" ;;
    esac
    if [ -L "$path" ]; then
        die "refusing symlink --journal path: $path"
    fi
    parent=$(dirname -- "$path")
    base=$(basename -- "$path")
    if [ -z "$base" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
        die "invalid --journal path: $path"
    fi
    if [ ! -d "$parent" ]; then
        die "--journal parent directory is missing or not a directory: $parent"
    fi
    if [ "$kind" != "status" ] && [ ! -w "$parent" ]; then
        die "--journal parent directory is not writable: $parent"
    fi
    pcanon=$(cd -- "$parent" && pwd -P) || die "cannot resolve --journal parent directory"
    target="$pcanon/$base"
    if [ -L "$target" ]; then
        die "refusing symlink --journal path: $target"
    fi
    if [ -n "${SOURCE_CANON:-}" ] && path_under_dir "$target" "$SOURCE_CANON"; then
        die "--journal path must not be inside --source-dir: $target"
    fi
    if [ -e "$target" ]; then
        if [ ! -f "$target" ]; then
            die "--journal path exists and is not a regular file: $target"
        fi
        if [ ! -r "$target" ]; then
            die "--journal file is not readable: $target"
        fi
        if [ "$kind" != "status" ] && [ ! -w "$target" ]; then
            die "--journal file is not writable: $target"
        fi
        mode=$(file_mode "$target") || die "cannot stat --journal permissions: $target"
        if [ "$((8#$mode))" -ne "$((8#600))" ]; then
            die "--journal file must be mode 0600 (found $mode): $target"
        fi
    else
        if [ "$kind" = "status" ]; then
            die "--journal file does not exist: $target"
        fi
    fi
    JOURNAL_RESOLVED=$target
    return 0
}

prepare_report_path() {
    local path=$REPORT_JSON parent base pcanon target
    [ -n "$path" ] || return 0
    case "$path" in
        *$'\n'*|*$'\r'*) usage_error "--report-json path contains control characters" ;;
        */) usage_error "--report-json path must be a file path" ;;
    esac
    if [ -L "$path" ]; then
        die "refusing symlink --report-json path: $path"
    fi
    parent=$(dirname -- "$path")
    base=$(basename -- "$path")
    if [ -z "$base" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
        die "invalid --report-json path: $path"
    fi
    if [ ! -d "$parent" ]; then
        die "--report-json parent directory is missing or not a directory: $parent"
    fi
    if [ ! -w "$parent" ]; then
        die "--report-json parent directory is not writable: $parent"
    fi
    pcanon=$(cd -- "$parent" && pwd -P) || die "cannot resolve --report-json parent directory"
    target="$pcanon/$base"
    if [ -L "$target" ]; then
        die "refusing symlink --report-json path: $target"
    fi
    if [ -e "$target" ] && [ ! -f "$target" ]; then
        die "--report-json path exists and is not a regular file: $target"
    fi
    if [ -n "${SOURCE_CANON:-}" ] && path_under_dir "$target" "$SOURCE_CANON"; then
        die "--report-json must not be inside --source-dir: $target"
    fi
    if [ -n "${JOURNAL_RESOLVED:-}" ] && [ "$target" = "$JOURNAL_RESOLVED" ]; then
        die "--report-json path must differ from --journal: $target"
    fi
    REPORT_JSON_RESOLVED=$target
    REPORT_READY=1
    return 0
}

ensure_journal_writable() {
    local target=${JOURNAL_RESOLVED:-}
    [ -n "$target" ] || return 0
    if [ -e "$target" ] || [ -L "$target" ]; then
        if [ -L "$target" ] || [ ! -f "$target" ]; then
            die "journal path changed to a symlink/non-regular file: $target"
        fi
        return 0
    fi
    ( umask 077; : > "$target" ) || die "cannot create journal file: $target"
    chmod 600 "$target" || die "cannot chmod journal file 0600: $target"
    fsync_path "$(dirname -- "$target")" || die "cannot fsync journal parent directory"
    return 0
}

append_journal_line() {
    local line=$1
    [ -n "${JOURNAL_RESOLVED:-}" ] || return 0
    if [ -L "$JOURNAL_RESOLVED" ] || [ ! -f "$JOURNAL_RESOLVED" ]; then
        return 1
    fi
    printf '%s\n' "$line" >> "$JOURNAL_RESOLVED" || return 1
    fsync_path "$JOURNAL_RESOLVED" || return 1
    return 0
}

append_journal_object() {
    # op status key source_rel sha bytes provider version mode retain retain_null worm error
    local op=$1 status=$2 key=$3 source_rel=$4 sha=$5 bytes=$6 provider=$7 version=$8 mode=$9
    local retain=${10} retain_null=${11} worm=${12} err=${13}
    local line
    line=$(printf '{"schema":"%s","record_type":"object","operation":"%s","status":"%s","recorded_at_utc":"%s","key":"%s","key_prefix":"%s","source_file":%s,"provider":%s,"version_id":%s,"sha256":"%s","bytes":%s,"object_lock_mode":%s,"retain_until_utc":%s,"worm_proven":%s,"requested_object_lock_mode":%s,"retention_days":%s,"require_worm":%s,"error":%s}' \
        "$JOURNAL_SCHEMA" "$(json_escape "$op")" "$(json_escape "$status")" "$NOW_UTC" \
        "$(json_escape "$key")" "$(json_escape "$KEY_PREFIX")" \
        "$(jstr_or_null "$source_rel")" "$(jstr_or_null "$provider")" \
        "$(jstr_or_null "$version")" "$sha" "$bytes" \
        "$(jstr_or_null "$mode")" \
        "$(if [ "$retain_null" -eq 1 ]; then printf 'null'; else jstr_or_null "$retain"; fi)" \
        "$worm" "$(jstr_or_null "${REQUESTED_MODE:-}")" "${RETENTION_DAYS:-0}" \
        "$(bool_json "$REQUIRE_WORM")" "$(jstr_or_null "$err")")
    if ! append_journal_line "$line"; then
        die "cannot append journal object record"
    fi
    return 0
}

append_journal_run() {
    # op status objects_total failed skipped error
    local op=$1 status=$2 total=$3 failed=$4 skipped=$5 err=$6
    local provider=${PROVIDER_NAME_RESULT:-} line
    line=$(printf '{"schema":"%s","record_type":"run","operation":"%s","status":"%s","recorded_at_utc":"%s","key_prefix":"%s","provider":%s,"source_dir":%s,"provider_config":%s,"retention_days":%s,"require_worm":%s,"requested_object_lock_mode":%s,"objects_total":%s,"stored":%s,"exists":%s,"verified":%s,"failed":%s,"skipped":%s,"report_json":%s,"error":%s}' \
        "$JOURNAL_SCHEMA" "$(json_escape "$op")" "$(json_escape "$status")" "$NOW_UTC" \
        "$(json_escape "$KEY_PREFIX")" "$(jstr_or_null "$provider")" \
        "$(jstr_or_null "${SOURCE_CANON:-}")" "$(jstr_or_null "${PROVIDER_CONFIG:-}")" \
        "${RETENTION_DAYS:-0}" "$(bool_json "$REQUIRE_WORM")" \
        "$(jstr_or_null "${REQUESTED_MODE:-}")" "$total" "$COUNT_STORED" "$COUNT_EXISTS" \
        "$COUNT_VERIFIED" "$failed" "$skipped" \
        "$(jstr_or_null "${REPORT_JSON_RESOLVED:-}")" "$(jstr_or_null "$err")")
    if ! append_journal_line "$line"; then
        die "cannot append journal run record"
    fi
    return 0
}

add_report_object() {
    # key source status sha bytes version mode retain retain_null worm provider etag error
    local key=$1 source=$2 status=$3 sha=$4 bytes=$5 version=$6 mode=$7 retain=$8 retain_null=$9
    local worm=${10} provider=${11} etag=${12} err=${13}
    OBJ_KEY[OBJ_COUNT]=$key
    OBJ_SOURCE[OBJ_COUNT]=$source
    OBJ_STATUS[OBJ_COUNT]=$status
    OBJ_SHA[OBJ_COUNT]=$sha
    OBJ_BYTES[OBJ_COUNT]=$bytes
    OBJ_VERSION[OBJ_COUNT]=$version
    OBJ_MODE[OBJ_COUNT]=$mode
    OBJ_RETAIN[OBJ_COUNT]=$retain
    OBJ_RETAIN_NULL[OBJ_COUNT]=$retain_null
    OBJ_WORM[OBJ_COUNT]=$worm
    OBJ_PROVIDER[OBJ_COUNT]=$provider
    OBJ_ETAG[OBJ_COUNT]=$etag
    OBJ_ERROR[OBJ_COUNT]=$err
    OBJ_COUNT=$((OBJ_COUNT + 1))
}

write_report() {
    local tmp parent mode i first
    [ -n "$REPORT_JSON_RESOLVED" ] || return 0
    if [ "$REPORT_WRITING" -eq 1 ]; then
        return 1
    fi
    if [ -L "$REPORT_JSON_RESOLVED" ]; then
        return 1
    fi
    REPORT_WRITING=1
    parent=$(dirname -- "$REPORT_JSON_RESOLVED")
    tmp=$(mktemp "$parent/.offsite-worm-report.XXXXXX") || { REPORT_WRITING=0; return 1; }
    chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; REPORT_WRITING=0; return 1; }
    if ! {
        printf '{\n'
        printf '  "schema": "%s",\n' "$REPORT_SCHEMA"
        printf '  "operation": "%s",\n' "$(json_escape "$SUB")"
        printf '  "mode": "%s",\n' "$(json_escape "${MODE_LABEL:-dry-run}")"
        if [ "$APPLY" -eq 1 ]; then printf '  "apply": true,\n'; else printf '  "apply": false,\n'; fi
        printf '  "status": "%s",\n' "$(json_escape "$REPORT_STATUS")"
        printf '  "recorded_at_utc": "%s",\n' "$NOW_UTC"
        printf '  "now_epoch": %s,\n' "$NOW_EPOCH_RESOLVED"
        printf '  "source_dir": %s,\n' "$(jstr_or_null "${SOURCE_CANON:-}")"
        printf '  "key_prefix": %s,\n' "$(jstr_or_null "${KEY_PREFIX:-}")"
        printf '  "provider_command": %s,\n' "$(jstr_or_null "${PROVIDER_CMD[0]:-}")"
        printf '  "provider_config": %s,\n' "$(jstr_or_null "${PROVIDER_CONFIG:-}")"
        printf '  "requested_object_lock_mode": %s,\n' "$(jstr_or_null "${REQUESTED_MODE:-}")"
        printf '  "require_worm": %s,\n' "$(bool_json "$REQUIRE_WORM")"
        printf '  "allow_non_worm": %s,\n' "$(bool_json "$ALLOW_NON_WORM")"
        printf '  "retention_days": %s,\n' "${RETENTION_DAYS:-0}"
        printf '  "retention_tolerance_seconds": %s,\n' "$TOLERANCE"
        printf '  "journal": %s,\n' "$(jstr_or_null "${JOURNAL_RESOLVED:-}")"
        printf '  "counts": {\n'
        printf '    "objects": %s,\n' "$OBJ_COUNT"
        printf '    "planned": %s,\n' "$COUNT_PLANNED"
        printf '    "stored": %s,\n' "$COUNT_STORED"
        printf '    "exists": %s,\n' "$COUNT_EXISTS"
        printf '    "verified": %s,\n' "$COUNT_VERIFIED"
        printf '    "failed": %s,\n' "$COUNT_FAILED"
        printf '    "skipped": %s\n' "$COUNT_SKIPPED"
        printf '  },\n'
        printf '  "objects": ['
        i=0
        first=1
        while [ "$i" -lt "$OBJ_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n'
                first=0
            else
                printf ',\n'
            fi
            printf '    {"key": "%s", "source_file": %s, "status": "%s", "sha256": "%s", "bytes": %s, "version_id": %s, "object_lock_mode": %s, "retain_until_utc": %s, "worm_proven": %s, "provider": %s, "etag": %s, "error": %s}' \
                "$(json_escape "${OBJ_KEY[$i]:-}")" \
                "$(jstr_or_null "${OBJ_SOURCE[$i]:-}")" \
                "$(json_escape "${OBJ_STATUS[$i]:-}")" \
                "$(json_escape "${OBJ_SHA[$i]:-}")" \
                "${OBJ_BYTES[$i]:-0}" \
                "$(jstr_or_null "${OBJ_VERSION[$i]:-}")" \
                "$(jstr_or_null "${OBJ_MODE[$i]:-}")" \
                "$([ "${OBJ_RETAIN_NULL[$i]:-1}" -eq 1 ] && printf 'null' || jstr_or_null "${OBJ_RETAIN[$i]:-}")" \
                "${OBJ_WORM[$i]:-null}" \
                "$(jstr_or_null "${OBJ_PROVIDER[$i]:-}")" \
                "$(jstr_or_null "${OBJ_ETAG[$i]:-}")" \
                "$(jstr_or_null "${OBJ_ERROR[$i]:-}")"
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ],\n'
        else
            printf '],\n'
        fi
        printf '  "warnings": ['
        i=0
        first=1
        while [ "$i" -lt "$WARN_COUNT" ]; do
            if [ "$first" -eq 1 ]; then first=0; else printf ', '; fi
            printf '"%s"' "$(json_escape "${WARNINGS[$i]:-}")"
            i=$((i + 1))
        done
        printf '],\n'
        printf '  "errors": ['
        i=0
        first=1
        while [ "$i" -lt "$ERR_COUNT" ]; do
            if [ "$first" -eq 1 ]; then first=0; else printf ', '; fi
            printf '"%s"' "$(json_escape "${ERRORS[$i]:-}")"
            i=$((i + 1))
        done
        printf ']\n'
        printf '}\n'
    } > "$tmp"; then
        rm -f -- "$tmp"
        REPORT_WRITING=0
        return 1
    fi
    fsync_path "$tmp" || { rm -f -- "$tmp"; REPORT_WRITING=0; return 1; }
    if [ -L "$REPORT_JSON_RESOLVED" ]; then
        rm -f -- "$tmp"
        REPORT_WRITING=0
        return 1
    fi
    mv -f -- "$tmp" "$REPORT_JSON_RESOLVED" || { rm -f -- "$tmp"; REPORT_WRITING=0; return 1; }
    fsync_path "$parent" || { REPORT_WRITING=0; return 1; }
    chmod 600 "$REPORT_JSON_RESOLVED" 2>/dev/null || true
    REPORT_WRITING=0
    REPORT_WRITTEN=1
    return 0
}

write_json_file() {
    local target=$1 content=$2 parent tmp
    parent=$(dirname -- "$target")
    tmp=$(mktemp "$parent/.offsite-worm-status.XXXXXX") || return 1
    chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    if ! printf '%s\n' "$content" > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    fsync_path "$tmp" || { rm -f -- "$tmp"; return 1; }
    if [ -L "$target" ]; then rm -f -- "$tmp"; return 1; fi
    mv -f -- "$tmp" "$target" || { rm -f -- "$tmp"; return 1; }
    fsync_path "$parent" || return 1
    chmod 600 "$target" 2>/dev/null || true
    return 0
}

run_provider() {
    local sub=$1
    shift
    local out="$WORK_DIR/provider.out"
    local err="$WORK_DIR/provider.err"
    local out_fifo="$WORK_DIR/provider.out.fifo"
    local err_fifo="$WORK_DIR/provider.err.fifo"
    local rc=0 out_bytes out_reader err_reader
    : > "$out"
    : > "$err"
    rm -f -- "$out_fifo" "$err_fifo"
    mkfifo "$out_fifo" "$err_fifo" || { PROVIDER_FAIL_REASON="cannot create provider output fifo"; return 1; }
    head -c 65537 > "$out" < "$out_fifo" &
    out_reader=$!
    head -c 4096 > "$err" < "$err_fifo" &
    err_reader=$!
    set +e
    timeout_exec "$PROVIDER_TIMEOUT" "${PROVIDER_CMD[@]}" "$sub" --config "$PROVIDER_CONFIG" "$@" >"$out_fifo" 2>"$err_fifo"
    rc=$?
    set -e
    wait "$out_reader" 2>/dev/null || true
    wait "$err_reader" 2>/dev/null || true
    rm -f -- "$out_fifo" "$err_fifo"
    PROVIDER_OUT=$out
    PROVIDER_ERR_BYTES=$(wc -c < "$err" | tr -d ' ')
    PROVIDER_FAIL_REASON=""
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 124 ] || [ "$rc" -eq 142 ]; then
            PROVIDER_FAIL_REASON="provider subcommand '$sub' timed out after ${PROVIDER_TIMEOUT}s (stderr suppressed, bytes=$PROVIDER_ERR_BYTES)"
        else
            PROVIDER_FAIL_REASON="provider subcommand '$sub' failed (exit=$rc; stderr suppressed, bytes=$PROVIDER_ERR_BYTES)"
        fi
        return 1
    fi
    out_bytes=$(wc -c < "$out" | tr -d ' ')
    if [ "$out_bytes" -gt 65536 ]; then
        PROVIDER_FAIL_REASON="provider subcommand '$sub' stdout too large (bytes=$out_bytes)"
        return 1
    fi
    return 0
}

validate_proof() {
    local key=$1 sha=$2 bytes=$3 mode=$4 retain=$5 retain_null=$6 worm=$7
    local retain_epoch need_epoch min_epoch
    PROOF_ERROR=""
    PROOF_WARNING=""
    if [ "$OWR_KEY" != "$key" ]; then
        PROOF_ERROR="provider result key mismatch"
        return 1
    fi
    if [ "$OWR_SHA256" != "$sha" ]; then
        PROOF_ERROR="provider result sha256 mismatch"
        return 1
    fi
    if [ "$OWR_BYTES" != "$bytes" ]; then
        PROOF_ERROR="provider result bytes mismatch"
        return 1
    fi
    if [ -z "$OWR_VERSION_ID" ]; then
        PROOF_ERROR="provider result missing version_id"
        return 1
    fi
    if [ -z "$OWR_PROVIDER" ]; then
        PROOF_ERROR="provider result missing provider"
        return 1
    fi
    if [ "$CHECK_REQUIRE_WORM" -eq 1 ]; then
        if [ "$worm" != "true" ]; then
            PROOF_ERROR="worm_proven=false rejected by --require-worm"
            return 1
        fi
        if [ "$mode" != "COMPLIANCE" ] && [ "$mode" != "GOVERNANCE" ]; then
            PROOF_ERROR="object_lock_mode='$mode' rejected by --require-worm"
            return 1
        fi
        if [ "$retain_null" -eq 1 ] || [ -z "$retain" ]; then
            PROOF_ERROR="missing retain_until_utc rejected by --require-worm"
            return 1
        fi
    fi
    if [ -n "$CHECK_REQUESTED_MODE" ] && [ "$mode" != "$CHECK_REQUESTED_MODE" ]; then
        PROOF_ERROR="provider object_lock_mode '$mode' does not match requested '$CHECK_REQUESTED_MODE'"
        return 1
    fi
    if [ "$mode" = "none" ]; then
        if [ "$worm" != "false" ] || [ "$retain_null" -ne 1 ]; then
            PROOF_ERROR="inconsistent provider proof: object_lock_mode=none requires worm_proven=false and retain_until_utc=null"
            return 1
        fi
    elif [ "$mode" = "COMPLIANCE" ] || [ "$mode" = "GOVERNANCE" ]; then
        if [ "$worm" = "true" ]; then
            if [ "$retain_null" -eq 1 ] || [ -z "$retain" ]; then
                PROOF_ERROR="worm_proven=true requires retain_until_utc"
                return 1
            fi
            if ! retain_epoch=$(utc_to_epoch "$retain"); then
                PROOF_ERROR="invalid retain_until_utc proof timestamp"
                return 1
            fi
            if [ "$retain_epoch" -le "$CHECK_NOW_EPOCH" ]; then
                PROOF_ERROR="retention expired (retain_until_utc=$retain)"
                return 1
            fi
            need_epoch=$((CHECK_NOW_EPOCH + CHECK_RETENTION_DAYS * 86400))
            min_epoch=$((need_epoch - CHECK_TOLERANCE))
            if [ "$retain_epoch" -lt "$min_epoch" ]; then
                PROOF_ERROR="retention too short: retain_until_utc=$retain < required retention ${CHECK_RETENTION_DAYS}d (tolerance ${CHECK_TOLERANCE}s)"
                return 1
            fi
        else
            if [ "$CHECK_REQUIRE_WORM" -eq 1 ] || [ -n "$CHECK_REQUESTED_MODE" ]; then
                PROOF_ERROR="worm_proven=false with object_lock_mode=$mode"
                return 1
            fi
            PROOF_WARNING="provider returned object_lock_mode=$mode but worm_proven=false; not counted as WORM"
        fi
    else
        PROOF_ERROR="invalid object_lock_mode in provider result"
        return 1
    fi
    if [ "$worm" = "false" ] && [ "$mode" = "none" ]; then
        PROOF_WARNING="provider did not prove WORM (worm_proven=false, object_lock_mode=none); local immutable 0444/append-only storage is NOT WORM"
    fi
    return 0
}

copy_proof_globals() {
    P_VERSION=$OWR_VERSION_ID
    P_MODE=$OWR_OBJECT_LOCK_MODE
    P_RETAIN=$OWR_RETAIN_UNTIL_UTC
    P_RETAIN_NULL=$OWR_RETAIN_IS_NULL
    P_WORM=$OWR_WORM_PROVEN
    P_PROVIDER=$OWR_PROVIDER
    P_ETAG=$OWR_ETAG
    P_ETAG_NULL=$OWR_ETAG_IS_NULL
}

parse_resolved_now() {
    if [ "$NOW_EPOCH_SET" -eq 1 ]; then
        is_uint "$NOW_EPOCH_OPT" || usage_error "--now-epoch must be a non-negative integer"
        NOW_EPOCH_RESOLVED=$NOW_EPOCH_OPT
    else
        NOW_EPOCH_RESOLVED=$(now_epoch) || die "cannot determine current epoch"
    fi
    NOW_UTC=$(epoch_to_utc "$NOW_EPOCH_RESOLVED") || die "cannot format current UTC timestamp"
    CHECK_NOW_EPOCH=$NOW_EPOCH_RESOLVED
}

normalize_options() {
    case "$OBJECT_LOCK_MODE" in
        ''|COMPLIANCE|GOVERNANCE) ;;
        *) usage_error "invalid --object-lock-mode '$OBJECT_LOCK_MODE' (expected COMPLIANCE or GOVERNANCE)" ;;
    esac
    if [ "$REQUIRE_WORM" -eq 1 ] && [ "$ALLOW_NON_WORM" -eq 1 ]; then
        usage_error "--require-worm and --allow-non-worm are mutually exclusive"
    fi
    if [ "$TOLERANCE_SET" -eq 0 ]; then TOLERANCE=300; fi
    is_uint "$TOLERANCE" || usage_error "--retention-tolerance-seconds must be a non-negative integer"
    [ "$TOLERANCE" -le 604800 ] || usage_error "--retention-tolerance-seconds must be <= 604800"
    if [ "$PROVIDER_TIMEOUT_SET" -eq 0 ]; then PROVIDER_TIMEOUT=300; fi
    is_uint "$PROVIDER_TIMEOUT" || usage_error "--provider-timeout-seconds must be a positive integer"
    [ "$PROVIDER_TIMEOUT" -ge 1 ] && [ "$PROVIDER_TIMEOUT" -le 86400 ] || usage_error "--provider-timeout-seconds must be between 1 and 86400"
    if [ "$SUB" = "ship" ] || [ "$SUB" = "verify" ]; then
        if [ "$KEY_PREFIX_SET" -eq 0 ] || [ -z "$KEY_PREFIX" ]; then
            usage_error "--key-prefix PREFIX is required"
        fi
        if ! is_valid_prefix "$KEY_PREFIX"; then
            usage_error "invalid --key-prefix (safe relative key segments, no leading/trailing slash or dot segments)"
        fi
    fi
    if [ "$SUB" = "ship" ]; then
        if [ "$OBJECT_LOCK_MODE_SET" -eq 1 ]; then
            REQUESTED_MODE=$OBJECT_LOCK_MODE
        elif [ "$REQUIRE_WORM" -eq 1 ]; then
            REQUESTED_MODE=COMPLIANCE
        else
            REQUESTED_MODE=""
        fi
    else
        if [ "$OBJECT_LOCK_MODE_SET" -eq 1 ]; then
            usage_error "--object-lock-mode is only valid with ship"
        fi
        REQUESTED_MODE=""
    fi
    if [ "$SUB" = "ship" ]; then
        if [ "$RETENTION_DAYS_SET" -ne 1 ]; then
            usage_error "ship requires --retention-days D"
        fi
        if ! is_uint "$RETENTION_DAYS" || [ "$RETENTION_DAYS" -lt 1 ]; then
            usage_error "--retention-days must be an integer >= 1"
        fi
        if [ "$APPLY" -eq 1 ]; then
            if [ "$DRY_RUN_FLAG" -eq 1 ] || [ "$CHECK_FLAG" -eq 1 ]; then
                usage_error "--apply cannot be combined with --dry-run/--check"
            fi
            MODE_LABEL=apply
        else
            if [ "$CONFIRM_SHIP" -eq 1 ]; then
                usage_error "--confirm-ship requires --apply"
            fi
            MODE_LABEL=dry-run
        fi
    elif [ "$SUB" = "verify" ]; then
        if [ "$APPLY" -eq 1 ] || [ "$CONFIRM_SHIP" -eq 1 ] || [ "$DRY_RUN_FLAG" -eq 1 ] || [ "$CHECK_FLAG" -eq 1 ]; then
            usage_error "verify is read-only and does not accept --apply/--confirm-ship/--dry-run/--check"
        fi
        if [ "$RETENTION_DAYS_SET" -eq 0 ]; then
            RETENTION_DAYS=1
        fi
        if ! is_uint "$RETENTION_DAYS"; then
            usage_error "--retention-days must be a non-negative integer"
        fi
        MODE_LABEL=verify
    elif [ "$SUB" = "status" ]; then
        if [ "$SOURCE_DIR_SET" -eq 1 ] || [ "$PROVIDER_COMMAND_SET" -eq 1 ] || [ "$PROVIDER_ARG_COUNT" -gt 0 ] || [ "$PROVIDER_CONFIG_SET" -eq 1 ] || [ "$KEY_PREFIX_SET" -eq 1 ] || [ "$RETENTION_DAYS_SET" -eq 1 ] || [ "$OBJECT_LOCK_MODE_SET" -eq 1 ] || [ "$REQUIRE_WORM" -eq 1 ] || [ "$ALLOW_NON_WORM" -eq 1 ] || [ "$APPLY" -eq 1 ] || [ "$PREFIX_SET" -eq 1 ]; then
            usage_error "status accepts only --journal FILE and optional --report-json FILE"
        fi
        if [ "$JOURNAL_SET" -ne 1 ]; then
            usage_error "status requires --journal FILE"
        fi
        MODE_LABEL=status
    elif [ "$SUB" = "list-remote" ]; then
        if [ "$SOURCE_DIR_SET" -eq 1 ] || [ "$JOURNAL_SET" -eq 1 ] || [ "$APPLY" -eq 1 ] || [ "$CONFIRM_SHIP" -eq 1 ] || [ "$DRY_RUN_FLAG" -eq 1 ] || [ "$CHECK_FLAG" -eq 1 ] || [ "$RETENTION_DAYS_SET" -eq 1 ] || [ "$OBJECT_LOCK_MODE_SET" -eq 1 ] || [ "$KEY_PREFIX_SET" -eq 1 ]; then
            usage_error "list-remote does not accept source/journal/apply/retention/object-lock options"
        fi
        if [ "$PREFIX_SET" -eq 1 ] && ! is_valid_list_prefix "$PREFIX"; then
            usage_error "invalid --prefix (safe relative key prefix)"
        fi
        MODE_LABEL=list-remote
    fi
    if [ "$SUB" = "ship" ] || [ "$SUB" = "verify" ] || [ "$SUB" = "list-remote" ]; then
        if [ "$SOURCE_DIR_SET" -ne 1 ] && [ "$SUB" != "list-remote" ]; then
            usage_error "$SUB requires --source-dir DIR"
        fi
        if [ "$PROVIDER_CONFIG_SET" -ne 1 ]; then
            usage_error "$SUB requires --provider-config FILE"
        fi
    fi
    return 0
}

parse_subcommand() {
    [ "$#" -ge 1 ] || usage_error "missing subcommand"
    SUB=$1
    shift
    case "$SUB" in
        -h|--help)
            usage
            exit 0
            ;;
        ship|verify|status|list-remote) ;;
        *) usage_error "unknown subcommand: $SUB" ;;
    esac
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --source-dir)
                need_value "$1" "$#" "${2:-}"
                SOURCE_DIR=$2; SOURCE_DIR_SET=1; shift 2 ;;
            --source-dir=*)
                SOURCE_DIR=${1#*=}; [ -n "$SOURCE_DIR" ] || usage_error "option --source-dir requires a non-empty value"
                SOURCE_DIR_SET=1; shift ;;
            --provider-command)
                need_value "$1" "$#" "${2:-}"
                [ "$PROVIDER_COMMAND_SET" -eq 0 ] || usage_error "duplicate --provider-command option"
                PROVIDER_COMMAND=$2; PROVIDER_COMMAND_SET=1; shift 2 ;;
            --provider-command=*)
                PROVIDER_COMMAND=${1#*=}; [ -n "$PROVIDER_COMMAND" ] || usage_error "option --provider-command requires a non-empty value"
                [ "$PROVIDER_COMMAND_SET" -eq 0 ] || usage_error "duplicate --provider-command option"
                PROVIDER_COMMAND_SET=1; shift ;;
            --provider-command-arg)
                need_value "$1" "$#" "${2:-}"
                PROVIDER_ARGS[PROVIDER_ARG_COUNT]=$2
                PROVIDER_ARG_COUNT=$((PROVIDER_ARG_COUNT + 1))
                shift 2 ;;
            --provider-command-arg=*)
                val=${1#*=}
                [ -n "$val" ] || usage_error "option --provider-command-arg requires a non-empty value"
                PROVIDER_ARGS[PROVIDER_ARG_COUNT]=$val
                PROVIDER_ARG_COUNT=$((PROVIDER_ARG_COUNT + 1))
                shift ;;
            --provider-config)
                need_value "$1" "$#" "${2:-}"
                PROVIDER_CONFIG=$2; PROVIDER_CONFIG_SET=1; shift 2 ;;
            --provider-config=*)
                PROVIDER_CONFIG=${1#*=}; [ -n "$PROVIDER_CONFIG" ] || usage_error "option --provider-config requires a non-empty value"
                PROVIDER_CONFIG_SET=1; shift ;;
            --key-prefix)
                need_value "$1" "$#" "${2:-}"
                KEY_PREFIX=$2; KEY_PREFIX_SET=1; shift 2 ;;
            --key-prefix=*)
                KEY_PREFIX=${1#*=}; KEY_PREFIX_SET=1; shift ;;
            --journal)
                need_value "$1" "$#" "${2:-}"
                JOURNAL=$2; JOURNAL_SET=1; shift 2 ;;
            --journal=*)
                JOURNAL=${1#*=}; [ -n "$JOURNAL" ] || usage_error "option --journal requires a non-empty value"
                JOURNAL_SET=1; shift ;;
            --retention-days)
                need_value "$1" "$#" "${2:-}"
                RETENTION_DAYS=$2; RETENTION_DAYS_SET=1; shift 2 ;;
            --retention-days=*)
                RETENTION_DAYS=${1#*=}; RETENTION_DAYS_SET=1; shift ;;
            --object-lock-mode)
                need_value "$1" "$#" "${2:-}"
                OBJECT_LOCK_MODE=$2; OBJECT_LOCK_MODE_SET=1; shift 2 ;;
            --object-lock-mode=*)
                OBJECT_LOCK_MODE=${1#*=}; OBJECT_LOCK_MODE_SET=1; shift ;;
            --require-worm)
                REQUIRE_WORM=1; shift ;;
            --allow-non-worm)
                ALLOW_NON_WORM=1; shift ;;
            --apply)
                APPLY=1; shift ;;
            --confirm-ship)
                CONFIRM_SHIP=1; shift ;;
            --dry-run)
                DRY_RUN_FLAG=1; shift ;;
            --check)
                CHECK_FLAG=1; shift ;;
            --report-json)
                need_value "$1" "$#" "${2:-}"
                REPORT_JSON=$2; REPORT_JSON_SET=1; shift 2 ;;
            --report-json=*)
                REPORT_JSON=${1#*=}; [ -n "$REPORT_JSON" ] || usage_error "option --report-json requires a non-empty value"
                REPORT_JSON_SET=1; shift ;;
            --now-epoch)
                need_value "$1" "$#" "${2:-}"
                NOW_EPOCH_OPT=$2; NOW_EPOCH_SET=1; shift 2 ;;
            --now-epoch=*)
                NOW_EPOCH_OPT=${1#*=}; NOW_EPOCH_SET=1; shift ;;
            --retention-tolerance-seconds)
                need_value "$1" "$#" "${2:-}"
                TOLERANCE=$2; TOLERANCE_SET=1; shift 2 ;;
            --retention-tolerance-seconds=*)
                TOLERANCE=${1#*=}; TOLERANCE_SET=1; shift ;;
            --provider-timeout-seconds)
                need_value "$1" "$#" "${2:-}"
                PROVIDER_TIMEOUT=$2; PROVIDER_TIMEOUT_SET=1; shift 2 ;;
            --provider-timeout-seconds=*)
                PROVIDER_TIMEOUT=${1#*=}; PROVIDER_TIMEOUT_SET=1; shift ;;
            --prefix)
                need_value "$1" "$#" "${2:-}"
                PREFIX=$2; PREFIX_SET=1; shift 2 ;;
            --prefix=*)
                PREFIX=${1#*=}; PREFIX_SET=1; shift ;;
            -h|--help)
                usage; exit 0 ;;
            --)
                shift
                if [ "$#" -gt 0 ]; then
                    usage_error "unexpected positional argument: $1"
                fi
                ;;
            -*)
                usage_error "unknown option: $1" ;;
            *)
                usage_error "unexpected positional argument: $1" ;;
        esac
    done
    normalize_options
    return 0
}

create_work_dir() {
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-offsite-worm-work.XXXXXX") || die "cannot create private temporary work directory"
    chmod 700 "$WORK_DIR" || die "cannot secure private temporary work directory"
    return 0
}

ship_dry_run() {
    local i
    COUNT_PLANNED=0
    info "dry-run: source=$SOURCE_CANON objects=$S_COUNT prefix=$KEY_PREFIX retention_days=$RETENTION_DAYS object_lock_mode=${REQUESTED_MODE:-none} require_worm=$(bool_json "$REQUIRE_WORM") provider_command=${PROVIDER_CMD[0]} provider_config=$PROVIDER_CONFIG journal=$JOURNAL_RESOLVED"
    i=0
    while [ "$i" -lt "$S_COUNT" ]; do
        info "dry-run: would put key=${S_KEY[$i]} source=${S_REL[$i]} sha256=${S_SHA[$i]} bytes=${S_BYTES[$i]}"
        add_report_object "${S_KEY[$i]}" "${S_REL[$i]}" "planned" "${S_SHA[$i]}" "${S_BYTES[$i]}" "" "" "" 1 "null" "" "" ""
        COUNT_PLANNED=$((COUNT_PLANNED + 1))
        i=$((i + 1))
    done
    REPORT_STATUS="PLANNED"
    if [ "$REPORT_JSON_SET" -eq 1 ]; then
        if ! write_report; then
            REPORT_READY=0
            die "cannot write report JSON: $REPORT_JSON_RESOLVED"
        fi
    fi
    info "ship PLANNED (dry-run; no provider calls, no journal writes): objects=$S_COUNT"
    return 0
}

fail_object() {
    # key source sha bytes error op
    local key=$1 source=$2 sha=$3 bytes=$4 err=$5 op=$6
    COUNT_FAILED=$((COUNT_FAILED + 1))
    add_report_object "$key" "$source" "failed" "$sha" "$bytes" "" "" "" 1 "false" "" "" "$err"
    if [ -n "${JOURNAL_RESOLVED:-}" ]; then
        append_journal_object "$op" "failed" "$key" "$source" "$sha" "$bytes" "" "" "" "" 1 "false" "$err"
    fi
    return 0
}

ship_abort() {
    # i key rel sha bytes error
    local i=$1 key=$2 rel=$3 sha=$4 bytes=$5 err=$6 skipped
    skipped=$((S_COUNT - i - 1))
    COUNT_SKIPPED=$skipped
    REPORT_STATUS="FAIL"
    fail_object "$key" "$rel" "$sha" "$bytes" "$err" ship
    if [ "$JOURNAL_SET" -eq 1 ]; then
        append_journal_run ship "FAIL" "$S_COUNT" "$COUNT_FAILED" "$skipped" "$err"
    fi
    die "$err (key=$key)"
}

verify_abort() {
    # i key rel sha bytes error
    local i=$1 key=$2 rel=$3 sha=$4 bytes=$5 err=$6 skipped
    skipped=$((S_COUNT - i - 1))
    COUNT_SKIPPED=$skipped
    REPORT_STATUS="FAIL"
    fail_object "$key" "$rel" "$sha" "$bytes" "$err" verify
    if [ "$JOURNAL_SET" -eq 1 ]; then
        append_journal_run verify "FAIL" "$S_COUNT" "$COUNT_FAILED" "$skipped" "$err"
    fi
    die "$err (key=$key)"
}

cmd_ship() {
    local i key rel sha bytes file status worm etag
    validate_source_dir
    validate_provider_command
    validate_config_option
    prepare_journal_path "$([ "$APPLY" -eq 1 ] && printf apply || printf dry-run)"
    prepare_report_path
    parse_resolved_now
    if [ "$APPLY" -eq 0 ]; then
        ship_dry_run
        return 0
    fi
    create_work_dir
    if [ "$JOURNAL_SET" -eq 1 ]; then
        ensure_journal_writable
    fi
    i=0
    while [ "$i" -lt "$S_COUNT" ]; do
        rel=${S_REL[$i]}
        sha=${S_SHA[$i]}
        bytes=${S_BYTES[$i]}
        key=${S_KEY[$i]}
        file="$SOURCE_CANON/$rel"
        if [ -n "$REQUESTED_MODE" ]; then
            if ! run_provider put --key "$key" --file "$file" --sha256 "$sha" --bytes "$bytes" --retention-days "$RETENTION_DAYS" --object-lock-mode "$REQUESTED_MODE"; then
                ship_abort "$i" "$key" "$rel" "$sha" "$bytes" "$PROVIDER_FAIL_REASON"
            fi
        else
            if ! run_provider put --key "$key" --file "$file" --sha256 "$sha" --bytes "$bytes" --retention-days "$RETENTION_DAYS"; then
                ship_abort "$i" "$key" "$rel" "$sha" "$bytes" "$PROVIDER_FAIL_REASON"
            fi
        fi
        if ! json_parse_provider_record put "$PROVIDER_OUT"; then
            ship_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider put returned malformed/invalid JSON result"
        fi
        if [ "$OWR_STATUS" != "stored" ] && [ "$OWR_STATUS" != "exists" ]; then
            ship_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider put returned invalid status"
        fi
        CHECK_REQUESTED_MODE=$REQUESTED_MODE
        CHECK_REQUIRE_WORM=$REQUIRE_WORM
        CHECK_RETENTION_DAYS=$RETENTION_DAYS
        CHECK_NOW_EPOCH=$NOW_EPOCH_RESOLVED
        CHECK_TOLERANCE=$TOLERANCE
        if ! validate_proof "$key" "$sha" "$bytes" "$OWR_OBJECT_LOCK_MODE" "$OWR_RETAIN_UNTIL_UTC" "$OWR_RETAIN_IS_NULL" "$OWR_WORM_PROVEN"; then
            ship_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider proof validation failed: $PROOF_ERROR"
        fi
        if [ -n "$PROOF_WARNING" ]; then
            warn "$PROOF_WARNING (key=$key)"
        fi
        copy_proof_globals
        status=$OWR_STATUS
        worm=$OWR_WORM_PROVEN
        etag=""
        if [ "$P_ETAG_NULL" -eq 0 ]; then etag=$P_ETAG; fi
        PROVIDER_NAME_RESULT=$P_PROVIDER
        if [ "$status" = "stored" ]; then
            COUNT_STORED=$((COUNT_STORED + 1))
        else
            COUNT_EXISTS=$((COUNT_EXISTS + 1))
        fi
        add_report_object "$key" "$rel" "$status" "$sha" "$bytes" "$P_VERSION" "$P_MODE" "$P_RETAIN" "$P_RETAIN_NULL" "$worm" "$P_PROVIDER" "$etag" ""
        append_journal_object ship "$status" "$key" "$rel" "$sha" "$bytes" "$P_PROVIDER" "$P_VERSION" "$P_MODE" "$P_RETAIN" "$P_RETAIN_NULL" "$worm" ""
        i=$((i + 1))
    done
    REPORT_STATUS="PASS"
    if [ "$JOURNAL_SET" -eq 1 ]; then
        append_journal_run ship "PASS" "$S_COUNT" "0" "0" ""
    fi
    if [ "$REPORT_JSON_SET" -eq 1 ]; then
        if ! write_report; then
            REPORT_READY=0
            die "cannot write report JSON: $REPORT_JSON_RESOLVED"
        fi
    fi
    info "ship PASS: objects=$S_COUNT stored=$COUNT_STORED exists=$COUNT_EXISTS worm_required=$REQUIRE_WORM"
    return 0
}

cmd_verify() {
    local i key rel sha bytes j output stat_ver stat_mode stat_retain stat_retain_null stat_worm stat_provider
    local get_ver get_mode get_retain get_retain_null get_worm get_provider
    local actual_sha actual_bytes mode
    validate_source_dir
    validate_provider_command
    validate_config_option
    if [ "$JOURNAL_SET" -eq 1 ]; then
        prepare_journal_path verify
    fi
    prepare_report_path
    parse_resolved_now
    create_work_dir
    mkdir -p -- "$WORK_DIR/get" || die "cannot create verify fetch directory"
    chmod 700 "$WORK_DIR/get" || die "cannot secure verify fetch directory"
    if [ "$JOURNAL_SET" -eq 1 ]; then
        ensure_journal_writable
    fi
    i=0
    while [ "$i" -lt "$S_COUNT" ]; do
        rel=${S_REL[$i]}
        sha=${S_SHA[$i]}
        bytes=${S_BYTES[$i]}
        key=${S_KEY[$i]}
        if ! run_provider stat --key "$key"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "$PROVIDER_FAIL_REASON"
        fi
        if ! json_parse_provider_record stat "$PROVIDER_OUT"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider stat returned malformed/invalid JSON result"
        fi
        CHECK_REQUESTED_MODE=""
        CHECK_REQUIRE_WORM=$REQUIRE_WORM
        CHECK_RETENTION_DAYS=$RETENTION_DAYS
        CHECK_NOW_EPOCH=$NOW_EPOCH_RESOLVED
        CHECK_TOLERANCE=$TOLERANCE
        if ! validate_proof "$key" "$sha" "$bytes" "$OWR_OBJECT_LOCK_MODE" "$OWR_RETAIN_UNTIL_UTC" "$OWR_RETAIN_IS_NULL" "$OWR_WORM_PROVEN"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "stat proof failed: $PROOF_ERROR"
        fi
        if [ -n "$PROOF_WARNING" ]; then
            warn "$PROOF_WARNING (key=$key)"
        fi
        copy_proof_globals
        stat_ver=$P_VERSION; stat_mode=$P_MODE; stat_retain=$P_RETAIN; stat_retain_null=$P_RETAIN_NULL
        stat_worm=$P_WORM; stat_provider=$P_PROVIDER
        PROVIDER_NAME_RESULT=$P_PROVIDER
        output="$WORK_DIR/get/object.$$.${i}.bin"
        j=0
        while [ -e "$output" ] || [ -L "$output" ]; do
            j=$((j + 1))
            output="$WORK_DIR/get/object.$$.${i}.${j}.bin"
        done
        if ! run_provider get --key "$key" --output "$output" --expected-sha256 "$sha" --expected-bytes "$bytes"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "$PROVIDER_FAIL_REASON"
        fi
        if ! json_parse_provider_record get "$PROVIDER_OUT"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider get returned malformed/invalid JSON result"
        fi
        if ! validate_proof "$key" "$sha" "$bytes" "$OWR_OBJECT_LOCK_MODE" "$OWR_RETAIN_UNTIL_UTC" "$OWR_RETAIN_IS_NULL" "$OWR_WORM_PROVEN"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "get proof failed: $PROOF_ERROR"
        fi
        copy_proof_globals
        get_ver=$P_VERSION; get_mode=$P_MODE; get_retain=$P_RETAIN; get_retain_null=$P_RETAIN_NULL
        get_worm=$P_WORM; get_provider=$P_PROVIDER
        if [ "$get_ver" != "$stat_ver" ] || [ "$get_mode" != "$stat_mode" ] || [ "$get_retain_null" != "$stat_retain_null" ] || [ "$get_retain" != "$stat_retain" ] || [ "$get_worm" != "$stat_worm" ] || [ "$get_provider" != "$stat_provider" ]; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "stat/get proof fields disagree"
        fi
        if [ -L "$output" ] || [ ! -f "$output" ] || [ ! -r "$output" ]; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider get did not write a regular output file"
        fi
        mode=$(file_mode "$output") || mode=""
        if ! mode_is_private "$mode"; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "provider get output is not private (mode $mode)"
        fi
        actual_sha=$(sha256_file "$output") || die "cannot hash fetched object"
        actual_sha=$(lower_hex "$actual_sha")
        actual_bytes=$(bytes_of "$output") || die "cannot stat fetched object bytes"
        if [ "$actual_sha" != "$sha" ] || [ "$actual_bytes" != "$bytes" ]; then
            verify_abort "$i" "$key" "$rel" "$sha" "$bytes" "fetched object sha256/bytes mismatch"
        fi
        rm -f -- "$output"
        COUNT_VERIFIED=$((COUNT_VERIFIED + 1))
        etag=""
        if [ "$P_ETAG_NULL" -eq 0 ]; then etag=$P_ETAG; fi
        add_report_object "$key" "$rel" "verified" "$sha" "$bytes" "$get_ver" "$get_mode" "$get_retain" "$get_retain_null" "$get_worm" "$get_provider" "$etag" ""
        if [ "$JOURNAL_SET" -eq 1 ]; then
            append_journal_object verify "verified" "$key" "$rel" "$sha" "$bytes" "$get_provider" "$get_ver" "$get_mode" "$get_retain" "$get_retain_null" "$get_worm" ""
        fi
        i=$((i + 1))
    done
    REPORT_STATUS="PASS"
    if [ "$JOURNAL_SET" -eq 1 ]; then
        append_journal_run verify "PASS" "$S_COUNT" "0" "0" ""
    fi
    if [ "$REPORT_JSON_SET" -eq 1 ]; then
        if ! write_report; then
            REPORT_READY=0
            die "cannot write report JSON: $REPORT_JSON_RESOLVED"
        fi
    fi
    info "verify PASS: objects=$S_COUNT verified=$COUNT_VERIFIED worm_required=$REQUIRE_WORM"
    return 0
}

cmd_status() {
    local status_json
    prepare_journal_path status
    prepare_report_path
    NOW_EPOCH_RESOLVED=$(now_epoch) || die "cannot determine current epoch"
    NOW_UTC=$(epoch_to_utc "$NOW_EPOCH_RESOLVED") || die "cannot format current UTC timestamp"
    if ! status_json=$(perl "$OW_JSON_HELPER" status "$JOURNAL_RESOLVED" "$NOW_UTC" 2>&1); then
        die "journal validation failed: $status_json"
    fi
    printf '%s\n' "$status_json"
    if [ "$REPORT_JSON_SET" -eq 1 ]; then
        if ! write_json_file "$REPORT_JSON_RESOLVED" "$status_json"; then
            die "cannot write report JSON: $REPORT_JSON_RESOLVED"
        fi
    fi
    return 0
}

cmd_list_remote() {
    local provider_name line key bytes sha version mode retain worm etag rows_file
    local count=0 first=1
    validate_provider_command
    validate_config_option
    prepare_report_path
    parse_resolved_now
    create_work_dir
    if [ "$PREFIX_SET" -eq 1 ]; then
        if ! run_provider list --prefix "$PREFIX"; then
            die "$PROVIDER_FAIL_REASON"
        fi
    else
        if ! run_provider list; then
            die "$PROVIDER_FAIL_REASON"
        fi
    fi
    rows_file="$WORK_DIR/list.tsv"
    if ! perl "$OW_JSON_HELPER" list "$PROVIDER_OUT" > "$rows_file" 2>/dev/null; then
        die "provider list returned malformed/invalid JSON result"
    fi
    IFS=$'\t' read -r provider_name < <(awk 'NR == 1 { sub(/^#provider\t/, ""); print; exit }' "$rows_file")
    PROVIDER_NAME_RESULT=$provider_name
    while IFS=$'\t' read -r key bytes sha version mode retain worm etag; do
        [ -n "$key" ] || continue
        if [ "$retain" = "-" ]; then retain=""; fi
        if [ "$etag" = "-" ]; then etag=""; fi
        if ! is_valid_key "$key"; then
            die "provider list returned invalid key"
        fi
        CHECK_REQUESTED_MODE=""
        CHECK_REQUIRE_WORM=$REQUIRE_WORM
        CHECK_RETENTION_DAYS=0
        CHECK_NOW_EPOCH=$NOW_EPOCH_RESOLVED
        CHECK_TOLERANCE=$TOLERANCE
        OWR_KEY=$key
        OWR_SHA256=$sha
        OWR_BYTES=$bytes
        OWR_VERSION_ID=$version
        OWR_PROVIDER=$provider_name
        if ! validate_proof "$key" "$sha" "$bytes" "$mode" "$retain" "$([ -z "$retain" ] && printf 1 || printf 0)" "$worm"; then
            die "provider list proof validation failed: $PROOF_ERROR (key=$key)"
        fi
        if [ -n "$PROOF_WARNING" ]; then
            warn "$PROOF_WARNING (key=$key)"
        fi
        if [ "$first" -eq 1 ]; then first=0; else :; fi
        add_report_object "$key" "" "listed" "$sha" "$bytes" "$version" "$mode" "$retain" "$([ -z "$retain" ] && printf 1 || printf 0)" "$worm" "$provider_name" "$etag" ""
        count=$((count + 1))
    done < <(awk 'NR > 1' "$rows_file")
    REPORT_STATUS="PASS"
    if [ "$REPORT_JSON_SET" -eq 1 ]; then
        if ! write_report; then
            REPORT_READY=0
            die "cannot write report JSON: $REPORT_JSON_RESOLVED"
        fi
    fi
    info "list-remote PASS: provider=$provider_name objects=$count prefix=${PREFIX:-<none>}"
    return 0
}

main() {
    parse_subcommand "$@"
    case "$SUB" in
        ship) cmd_ship ;;
        verify) cmd_verify ;;
        status) cmd_status ;;
        list-remote) cmd_list_remote ;;
        *) usage_error "unknown subcommand: $SUB" ;;
    esac
}

main "$@"
