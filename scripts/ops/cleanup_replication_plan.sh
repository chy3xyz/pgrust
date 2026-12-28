#!/usr/bin/env bash
# Safe post-cutover cleanup of stale replication plan artifacts.
#
# Reads the mode-0600 redacted plan emitted by logical_upgrade.sh or
# native_pg_migrate.sh (--slot-mode/--subscription-mode manifest
# --replication-plan FILE), validates it strictly, then (only with --apply and
# --confirm-cutover) drops plan subscriptions on the promoted target cluster
# and stale publisher replication slots on the retired source cluster. Missing
# objects are skipped idempotently. Active subscriptions/workers/transactions
# and active replication slots/wal senders are refused fail-closed (nothing is
# terminated); an optional bounded --wait-timeout polls for them to clear
# before any mutation. All mutations are preflighted before the first change.
#
# This tool does not perform cutover, does not resync subscribers, does not
# drop publications, target-side slots, WAL archives or old clusters, and does
# not accept or print subscription conninfo/passwords. Connection credentials
# use libpq env/PGPASSFILE/pgpass; psql runs with -w and never prompts.
#
# Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
PLAN_FORMAT="pgrust-migration-replication-plan-v1"
DEFAULT_PG_BIN="/usr/lib/postgresql/18/bin"

PLAN_FILE=""
PLAN_FILE_SET=0
PG_BIN=$DEFAULT_PG_BIN
PG_BIN_SET=0
TARGET_PSQL=""
TARGET_PSQL_SET=0
TARGET_HOST=""
TARGET_HOST_SET=0
TARGET_PORT=""
TARGET_PORT_SET=0
TARGET_USER=""
TARGET_USER_SET=0
TARGET_SOCKET=""
TARGET_SOCKET_SET=0
SOURCE_PSQL=""
SOURCE_PSQL_SET=0
SOURCE_HOST=""
SOURCE_HOST_SET=0
SOURCE_PORT=""
SOURCE_PORT_SET=0
SOURCE_USER=""
SOURCE_USER_SET=0
SOURCE_SOCKET=""
SOURCE_SOCKET_SET=0
DROP_SLOTS=0
DROP_SUBSCRIPTIONS=0
DROP_FLAG_SET=0
MODE_SET=0
MODE=""
APPLY=0
DRY_RUN=0
CHECK_ONLY=0
CONFIRM_CUTOVER=0
WAIT_TIMEOUT=0
WAIT_TIMEOUT_SET=0
MAX_WAIT_TIMEOUT=86400
REPORT_JSON=""
REPORT_JSON_SET=0

PLAN_FORMAT_SEEN=0
PLAN_FORMAT_VALUE=""
HDR_KEYS_SEEN="|"
HDR_SLOT_MODE=""
HDR_SUBSCRIPTION_MODE=""
HDR_SLOTS_PRESENT=""
HDR_SLOTS_COUNT=""
HDR_SUBS_PRESENT=""
HDR_SUBS_COUNT=""

SLOT_NAME=()
SLOT_TYPE=()
SLOT_DB=()
SLOT_PLUGIN=()
SLOT_COUNT=0

SUB_DB=()
SUB_NAME=()
SUB_OWNER=()
SUB_ENABLED=()
SUB_SLOTNAME=()
SUB_PUBS_CANON=()
SUB_BINARY=()
SUB_STREAM=()
SUB_COUNT=0

# Publisher slot candidates: plan slots plus subscription slot names (which
# may have been auto-created on the publisher by CREATE SUBSCRIPTION).
CAND_NAME=()
CAND_ORIGIN=()
CAND_EXPECT_TYPE=()
CAND_EXPECT_DB=()
CAND_EXPECT_PLUGIN=()
CAND_CHECK_FULL=()
CAND_COUNT=0

SUB_ACTION=()
SUB_ORIG_ENABLED=()
SUB_RESULT=()
SLOT_ACTION=()
SLOT_RESULT=()

TARGET_ARGS=()
SOURCE_ARGS=()
REPORT_READY=0
PLAN_SHA256=""
PLAN_PATH_ABS=""
SUB_DROPPED=0
SUB_SKIPPED=0
SUB_DISABLED=0
SLOT_DROPPED=0
SLOT_SKIPPED=0
DROPPED_COUNT=0
SKIPPED_COUNT=0
FAILED_COUNT=0
ERRORS=()

# Current source slot row state from refresh_source_slot().
SLOT_EXISTS=0
SLOT_LIVE_TYPE=""
SLOT_LIVE_DB=""
SLOT_LIVE_PLUGIN=""
SLOT_LIVE_ACTIVE=""
SLOT_LIVE_ACTIVE_PID=""
SLOT_LIVE_TEMP=""

# Current target subscription activity from refresh_target_active().
TGT_WORKERS=""
TGT_TXNS=""

usage() {
    cat <<'EOF'
Usage: cleanup_replication_plan.sh --plan FILE --drop-slots|--drop-subscriptions|--mode MODE [options]

Safe post-cutover cleanup of stale replication plan artifacts listed in a
redacted pgrust migration replication plan
(format=pgrust-migration-replication-plan-v1) written by logical_upgrade.sh /
native_pg_migrate.sh and applied by apply_replication_plan.sh.

Roles:
  source (publisher)        Retired old publisher cluster where stale plan
                            slots and subscription-created slots live.
  target (promoted)         New cluster where the plan subscriptions live.

Required:
  --plan FILE               Mode-0600/0400 non-symlink plan file to clean
                            (strictly parsed; never modified).
  --drop-slots              Select publisher-side slot cleanup on source:
                            every plan slot plus every subscription slotname
                            (deduplicated).
  --drop-subscriptions      Select target-side subscription cleanup.
  --mode MODE               slots|subscriptions|all (mutually exclusive with
                            --drop-slots/--drop-subscriptions).
  --confirm-cutover         Explicit guard required with --apply: confirms the
                            operator has completed cutover and that the old
                            publisher must no longer retain these artifacts.
                            Missing guard fails closed before any connection.

Destructive gate:
  --apply                   Execute cleanup. Requires both a scope selector
                            and --confirm-cutover. Without --apply the tool is
                            dry-run only (prints planned SQL, no connection,
                            no mutations, no files).
  --dry-run                 Validate and print planned SQL/actions; no source
                            or target connection, no mutations, no files.
  --check                   Validate arguments/plan only; no connection, no
                            files. Incompatible with --apply/--dry-run/
                            --report-json.

Bounded safety wait:
  --wait-timeout SECONDS    Default 0 (refuse immediately if active). With
                            1-86400, before any mutation poll (0.2s interval,
                            bounded by SECONDS per object) until plan
                            subscriptions have no active apply/tablesync worker
                            pids and no other active transaction in their
                            database, and plan/subscription publisher slots
                            are inactive (no wal sender). Timeout fails closed
                            with the last state; active workers/wal senders
                            and transactions are never terminated.

Target (promoted) connection (standard libpq env/PGHOST/PGPORT/PGUSER/
PGPASSFILE/pgpass/PGSSLMODE/PGSSLROOTCERT/PGPASSWORD also apply, including
PGSSLMODE=verify-full and PGSSLROOTCERT=CA for TLS/SCRAM; psql runs with -w
and never prompts; passwords are never accepted as arguments):
  --pg-bin DIR              PostgreSQL 18 bin dir for default psql
                            (default /usr/lib/postgresql/18/bin).
  --target-psql PATH        Explicit target psql (default: <pg-bin>/psql).
  --target-host HOST        Target TCP host (mutually exclusive with
                            --target-socket).
  --target-socket DIR       Target Unix socket directory.
  --target-port PORT        Target port (1-65535).
  --target-user USER        Target user.

Source (retired publisher) connection (inherits the same libpq env/pgpass/TLS
variables; explicit --source-* options override them for source psql):
  --source-psql PATH        Explicit source psql (default: <pg-bin>/psql).
  --source-host HOST        Source TCP host (mutually exclusive with
                            --source-socket).
  --source-socket DIR       Source Unix socket directory.
  --source-port PORT        Source port (1-65535).
  --source-user USER        Source user.

Reports:
  --report-json FILE        Apply result report written atomically mode 0600
                            (status/counts/per-object outcomes/errors; no
                            conninfo or secrets). Incompatible with --check
                            and --dry-run/no-apply runs.

Semantics and fail-closed safety:
  - Strict plan parser: same format/identifier rules as apply_replication_plan
    .sh (format first line; duplicate/unknown/malformed fields, inconsistent
    counts, non-redacted conninfo, unsafe identifiers and temporary plan slots
    are refused). Identifiers are simple 1-63 char SQL identifiers; SQL uses
    fixed statements with validated/quoted identifiers (never raw user text).
  - Subscription conninfo is never needed or read: DROP SUBSCRIPTION uses the
    target catalog. Passwords/conninfo are never accepted in argv or printed.
  - Cleanup is preflighted end-to-end before any mutation. Existing target
    subscriptions must match plan owner/slotname/publications/binary/stream
    (enabled may be true or false; enabled idle subscriptions are disabled
    before drop). Missing target databases/subscriptions and missing source
    slots are handled as follows: missing subscriptions/slots are skipped
    idempotently; missing target database for a selected subscription fails
    closed (probably wrong target).
  - Active subscriptions (any pg_stat_subscription pid) or other active
    transactions in the subscription database and active source slots
    (active=true or active_pid set) are refused with no termination. Runtime
    temporary or metadata-mismatched source slots fail closed.
  - --mode all drops target subscriptions first, then slot candidates. DROP
    SUBSCRIPTION may automatically drop its publisher slot via conninfo; the
    slot phase rechecks each slot and skips already-absent slots, then verifies
    after mutation that selected subscriptions and slots are gone.
  - Idempotent/resumable: rerunning after partial or complete cleanup skips
    missing objects and exits 0; failures leave a FAIL report and no secret.
  - Does NOT resync subscribers, drop publications, drop target-side slots or
    WAL archives, terminate backends, or perform cutover. Resync/new
    subscriptions remain explicit operator work (for example re-apply a new
    plan plus --wait-sync-timeout). No passwords/conninfo in argv/log/report.

Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

redact_text() {
    local text=$1
    text=$(printf '%s' "$text" | sed -E \
        -e "s/(password[[:space:]]*=[[:space:]]*)[^[:space:]\"'()]+/\\1REDACTED/g" \
        -e 's#(postgres(ql)?://[^:/[:space:]]+:)[^@[:space:]]+@#\1REDACTED@#g' 2>/dev/null || true)
    printf '%s' "$text"
}

die() {
    local msg
    msg=$(redact_text "$*")
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$msg" >&2
    if [ "${REPORT_READY:-0}" -eq 1 ] && [ -n "${REPORT_JSON:-}" ]; then
        REPORT_READY=0
        if [ "$FAILED_COUNT" -eq 0 ]; then
            FAILED_COUNT=1
        fi
        ERRORS[${#ERRORS[@]}]=$msg
        write_report_file FAIL || true
    fi
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
        usage_error "option $1 requires a non-empty value"
    fi
}

file_mode() {
    local p=$1 m=""
    if m=$(stat -c '%a' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    elif m=$(stat -f '%Lp' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    else
        return 1
    fi
}

validate_private_file() {
    local path=$1 label=$2 mode
    if [ -L "$path" ]; then
        die "refusing symlink $label path: $path"
    fi
    if [ ! -e "$path" ]; then
        die "$label does not exist: $path"
    fi
    if [ ! -f "$path" ]; then
        die "$label is not a regular file: $path"
    fi
    if [ ! -r "$path" ]; then
        die "$label is not readable: $path"
    fi
    mode=$(file_mode "$path") || die "cannot determine permissions of $label: $path"
    case "$mode" in
        600|400) ;;
        *) die "refusing insecure permissions $mode on $label (expected 0600 or 0400): $path" ;;
    esac
}

is_simple_ident() {
    local val=$1
    [ "${#val}" -ge 1 ] && [ "${#val}" -le 63 ] || return 1
    [[ "$val" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
}

validate_ident_or_die() {
    local val=$1 what=$2
    if ! is_simple_ident "$val"; then
        die "invalid $what identifier '$val' (expected [A-Za-z_][A-Za-z0-9_]{0,62})"
    fi
}

bool_normalize() {
    case "$1" in
        true|t|on|yes|1) printf 'true' ;;
        false|f|off|no|0) printf 'false' ;;
        *) return 1 ;;
    esac
}

stream_normalize() {
    case "$1" in
        f|false|off) printf 'off' ;;
        t|true|on) printf 'on' ;;
        p|parallel) printf 'parallel' ;;
        *) return 1 ;;
    esac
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

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        printf ''
    fi
}

validate_report_path() {
    local path=$1 parent base
    case "$path" in
        *$'\n'*) usage_error "--report-json path must not contain newlines" ;;
    esac
    if [ -L "$path" ]; then
        die "refusing symlink --report-json path: $path"
    fi
    if [ -e "$path" ] && [ ! -f "$path" ]; then
        die "--report-json path exists and is not a regular file: $path"
    fi
    parent=$(dirname "$path")
    base=$(basename "$path")
    if [ -z "$base" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
        die "invalid --report-json file name: $path"
    fi
    if [ ! -d "$parent" ]; then
        die "--report-json parent directory does not exist: $parent"
    fi
    if [ ! -w "$parent" ]; then
        die "--report-json parent directory is not writable: $parent"
    fi
}

bool_json() {
    if [ "${1:-0}" -eq 1 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

write_report_file() {
    local status=$1 tmp
    [ -n "$REPORT_JSON" ] || return 0
    if [ "$DRY_RUN" -eq 1 ] || [ "$CHECK_ONLY" -eq 1 ] || [ "$APPLY" -eq 0 ]; then
        return 0
    fi
    if [ -L "$REPORT_JSON" ] || { [ -e "$REPORT_JSON" ] && [ ! -f "$REPORT_JSON" ]; }; then
        return 1
    fi
    tmp=$(mktemp "${REPORT_JSON}.tmp.XXXXXX") || return 1
    if ! {
        printf '{\n'
        printf '  "schema": "pgrust-replication-plan-cleanup-report-v1",\n'
        printf '  "status": "%s",\n' "$status"
        printf '  "plan_format": "%s",\n' "$(json_escape "${PLAN_FORMAT_VALUE:-$PLAN_FORMAT}")"
        printf '  "plan_sha256": "%s",\n' "$(json_escape "${PLAN_SHA256:-}")"
        printf '  "dry_run": false,\n'
        printf '  "check": false,\n'
        printf '  "apply": true,\n'
        printf '  "confirm_cutover": %s,\n' "$(bool_json "$CONFIRM_CUTOVER")"
        printf '  "mode": "%s",\n' "$(json_escape "${MODE:-}")"
        printf '  "wait_timeout_seconds": %s,\n' "$WAIT_TIMEOUT"
        printf '  "slots": {"planned": %s, "candidates": %s, "dropped": %s, "skipped": %s},\n' \
            "$SLOT_COUNT" "$CAND_COUNT" "$SLOT_DROPPED" "$SLOT_SKIPPED"
        printf '  "subscriptions": {"planned": %s, "dropped": %s, "skipped": %s, "disabled": %s},\n' \
            "$SUB_COUNT" "$SUB_DROPPED" "$SUB_SKIPPED" "$SUB_DISABLED"
        printf '  "dropped": %s,\n' "$DROPPED_COUNT"
        printf '  "skipped": %s,\n' "$SKIPPED_COUNT"
        printf '  "failed": %s,\n' "$FAILED_COUNT"
        printf '  "subscription_results": ['
        local i=0 first=1
        while [ "$i" -lt "$SUB_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n'
                first=0
            else
                printf ',\n'
            fi
            printf '    {"database": "%s", "name": "%s", "action": "%s", "status": "%s", "was_enabled": %s}' \
                "$(json_escape "${SUB_DB[i]:-}")" \
                "$(json_escape "${SUB_NAME[i]:-}")" \
                "$(json_escape "${SUB_ACTION[i]:-pending}")" \
                "$(json_escape "${SUB_RESULT[i]:-pending}")" \
                "$([ "${SUB_ORIG_ENABLED[i]:-false}" = "true" ] && printf true || printf false)"
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ],\n'
        else
            printf '],\n'
        fi
        printf '  "slot_results": ['
        i=0
        first=1
        while [ "$i" -lt "$CAND_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n'
                first=0
            else
                printf ',\n'
            fi
            printf '    {"name": "%s", "origin": "%s", "status": "%s"}' \
                "$(json_escape "${CAND_NAME[i]:-}")" \
                "$(json_escape "${CAND_ORIGIN[i]:-}")" \
                "$(json_escape "${SLOT_RESULT[i]:-pending}")"
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ],\n'
        else
            printf '],\n'
        fi
        printf '  "errors": ['
        i=0
        first=1
        while [ "$i" -lt "${#ERRORS[@]}" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n    "%s"' "$(json_escape "${ERRORS[i]}")"
                first=0
            else
                printf ',\n    "%s"' "$(json_escape "${ERRORS[i]}")"
            fi
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ]\n'
        else
            printf ']\n'
        fi
        printf '}\n'
    } > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    if ! mv -f -- "$tmp" "$REPORT_JSON"; then
        rm -f -- "$tmp"
        return 1
    fi
    chmod 600 "$REPORT_JSON" 2>/dev/null || return 1
    return 0
}

# --- Argument parsing -------------------------------------------------------

while [ "$#" -gt 0 ]; do
    case "$1" in
        --plan)
            need_value "$1" "$#" "${2:-}"
            [ "$PLAN_FILE_SET" -eq 0 ] || usage_error "duplicate --plan option"
            PLAN_FILE=$2
            PLAN_FILE_SET=1
            shift 2
            ;;
        --plan=*)
            [ "$PLAN_FILE_SET" -eq 0 ] || usage_error "duplicate --plan option"
            PLAN_FILE=${1#*=}
            [ -n "$PLAN_FILE" ] || usage_error "option --plan requires a non-empty value"
            PLAN_FILE_SET=1
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#" "${2:-}"
            [ "$PG_BIN_SET" -eq 0 ] || usage_error "duplicate --pg-bin option"
            PG_BIN=$2
            PG_BIN_SET=1
            shift 2
            ;;
        --pg-bin=*)
            [ "$PG_BIN_SET" -eq 0 ] || usage_error "duplicate --pg-bin option"
            PG_BIN=${1#*=}
            [ -n "$PG_BIN" ] || usage_error "option --pg-bin requires a non-empty value"
            PG_BIN_SET=1
            shift
            ;;
        --target-psql)
            need_value "$1" "$#" "${2:-}"
            [ "$TARGET_PSQL_SET" -eq 0 ] || usage_error "duplicate --target-psql option"
            TARGET_PSQL=$2
            TARGET_PSQL_SET=1
            shift 2
            ;;
        --target-psql=*)
            [ "$TARGET_PSQL_SET" -eq 0 ] || usage_error "duplicate --target-psql option"
            TARGET_PSQL=${1#*=}
            [ -n "$TARGET_PSQL" ] || usage_error "option --target-psql requires a non-empty value"
            TARGET_PSQL_SET=1
            shift
            ;;
        --target-host)
            need_value "$1" "$#" "${2:-}"
            [ "$TARGET_HOST_SET" -eq 0 ] || usage_error "duplicate --target-host option"
            TARGET_HOST=$2
            TARGET_HOST_SET=1
            shift 2
            ;;
        --target-host=*)
            [ "$TARGET_HOST_SET" -eq 0 ] || usage_error "duplicate --target-host option"
            TARGET_HOST=${1#*=}
            [ -n "$TARGET_HOST" ] || usage_error "option --target-host requires a non-empty value"
            TARGET_HOST_SET=1
            shift
            ;;
        --target-port)
            need_value "$1" "$#" "${2:-}"
            [ "$TARGET_PORT_SET" -eq 0 ] || usage_error "duplicate --target-port option"
            TARGET_PORT=$2
            TARGET_PORT_SET=1
            shift 2
            ;;
        --target-port=*)
            [ "$TARGET_PORT_SET" -eq 0 ] || usage_error "duplicate --target-port option"
            TARGET_PORT=${1#*=}
            [ -n "$TARGET_PORT" ] || usage_error "option --target-port requires a non-empty value"
            TARGET_PORT_SET=1
            shift
            ;;
        --target-user)
            need_value "$1" "$#" "${2:-}"
            [ "$TARGET_USER_SET" -eq 0 ] || usage_error "duplicate --target-user option"
            TARGET_USER=$2
            TARGET_USER_SET=1
            shift 2
            ;;
        --target-user=*)
            [ "$TARGET_USER_SET" -eq 0 ] || usage_error "duplicate --target-user option"
            TARGET_USER=${1#*=}
            [ -n "$TARGET_USER" ] || usage_error "option --target-user requires a non-empty value"
            TARGET_USER_SET=1
            shift
            ;;
        --target-socket)
            need_value "$1" "$#" "${2:-}"
            [ "$TARGET_SOCKET_SET" -eq 0 ] || usage_error "duplicate --target-socket option"
            TARGET_SOCKET=$2
            TARGET_SOCKET_SET=1
            shift 2
            ;;
        --target-socket=*)
            [ "$TARGET_SOCKET_SET" -eq 0 ] || usage_error "duplicate --target-socket option"
            TARGET_SOCKET=${1#*=}
            [ -n "$TARGET_SOCKET" ] || usage_error "option --target-socket requires a non-empty value"
            TARGET_SOCKET_SET=1
            shift
            ;;
        --source-psql)
            need_value "$1" "$#" "${2:-}"
            [ "$SOURCE_PSQL_SET" -eq 0 ] || usage_error "duplicate --source-psql option"
            SOURCE_PSQL=$2
            SOURCE_PSQL_SET=1
            shift 2
            ;;
        --source-psql=*)
            [ "$SOURCE_PSQL_SET" -eq 0 ] || usage_error "duplicate --source-psql option"
            SOURCE_PSQL=${1#*=}
            [ -n "$SOURCE_PSQL" ] || usage_error "option --source-psql requires a non-empty value"
            SOURCE_PSQL_SET=1
            shift
            ;;
        --source-host)
            need_value "$1" "$#" "${2:-}"
            [ "$SOURCE_HOST_SET" -eq 0 ] || usage_error "duplicate --source-host option"
            SOURCE_HOST=$2
            SOURCE_HOST_SET=1
            shift 2
            ;;
        --source-host=*)
            [ "$SOURCE_HOST_SET" -eq 0 ] || usage_error "duplicate --source-host option"
            SOURCE_HOST=${1#*=}
            [ -n "$SOURCE_HOST" ] || usage_error "option --source-host requires a non-empty value"
            SOURCE_HOST_SET=1
            shift
            ;;
        --source-port)
            need_value "$1" "$#" "${2:-}"
            [ "$SOURCE_PORT_SET" -eq 0 ] || usage_error "duplicate --source-port option"
            SOURCE_PORT=$2
            SOURCE_PORT_SET=1
            shift 2
            ;;
        --source-port=*)
            [ "$SOURCE_PORT_SET" -eq 0 ] || usage_error "duplicate --source-port option"
            SOURCE_PORT=${1#*=}
            [ -n "$SOURCE_PORT" ] || usage_error "option --source-port requires a non-empty value"
            SOURCE_PORT_SET=1
            shift
            ;;
        --source-user)
            need_value "$1" "$#" "${2:-}"
            [ "$SOURCE_USER_SET" -eq 0 ] || usage_error "duplicate --source-user option"
            SOURCE_USER=$2
            SOURCE_USER_SET=1
            shift 2
            ;;
        --source-user=*)
            [ "$SOURCE_USER_SET" -eq 0 ] || usage_error "duplicate --source-user option"
            SOURCE_USER=${1#*=}
            [ -n "$SOURCE_USER" ] || usage_error "option --source-user requires a non-empty value"
            SOURCE_USER_SET=1
            shift
            ;;
        --source-socket)
            need_value "$1" "$#" "${2:-}"
            [ "$SOURCE_SOCKET_SET" -eq 0 ] || usage_error "duplicate --source-socket option"
            SOURCE_SOCKET=$2
            SOURCE_SOCKET_SET=1
            shift 2
            ;;
        --source-socket=*)
            [ "$SOURCE_SOCKET_SET" -eq 0 ] || usage_error "duplicate --source-socket option"
            SOURCE_SOCKET=${1#*=}
            [ -n "$SOURCE_SOCKET" ] || usage_error "option --source-socket requires a non-empty value"
            SOURCE_SOCKET_SET=1
            shift
            ;;
        --drop-slots)
            [ "$MODE_SET" -eq 0 ] || usage_error "use either --mode or --drop-slots/--drop-subscriptions, not both"
            DROP_SLOTS=1
            DROP_FLAG_SET=1
            shift
            ;;
        --drop-subscriptions)
            [ "$MODE_SET" -eq 0 ] || usage_error "use either --mode or --drop-slots/--drop-subscriptions, not both"
            DROP_SUBSCRIPTIONS=1
            DROP_FLAG_SET=1
            shift
            ;;
        --mode)
            need_value "$1" "$#" "${2:-}"
            [ "$MODE_SET" -eq 0 ] || usage_error "duplicate --mode option"
            [ "$DROP_FLAG_SET" -eq 0 ] || usage_error "use either --mode or --drop-slots/--drop-subscriptions, not both"
            MODE=$2
            MODE_SET=1
            shift 2
            ;;
        --mode=*)
            [ "$MODE_SET" -eq 0 ] || usage_error "duplicate --mode option"
            [ "$DROP_FLAG_SET" -eq 0 ] || usage_error "use either --mode or --drop-slots/--drop-subscriptions, not both"
            MODE=${1#*=}
            [ -n "$MODE" ] || usage_error "option --mode requires a non-empty value"
            MODE_SET=1
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --check)
            CHECK_ONLY=1
            shift
            ;;
        --confirm-cutover)
            CONFIRM_CUTOVER=1
            shift
            ;;
        --wait-timeout)
            need_value "$1" "$#" "${2:-}"
            [ "$WAIT_TIMEOUT_SET" -eq 0 ] || usage_error "duplicate --wait-timeout option"
            WAIT_TIMEOUT=$2
            WAIT_TIMEOUT_SET=1
            shift 2
            ;;
        --wait-timeout=*)
            [ "$WAIT_TIMEOUT_SET" -eq 0 ] || usage_error "duplicate --wait-timeout option"
            WAIT_TIMEOUT=${1#*=}
            [ -n "$WAIT_TIMEOUT" ] || usage_error "option --wait-timeout requires a non-empty value"
            WAIT_TIMEOUT_SET=1
            shift
            ;;
        --report-json)
            need_value "$1" "$#" "${2:-}"
            [ "$REPORT_JSON_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=$2
            REPORT_JSON_SET=1
            shift 2
            ;;
        --report-json=*)
            [ "$REPORT_JSON_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=${1#*=}
            [ -n "$REPORT_JSON" ] || usage_error "option --report-json requires a non-empty value"
            REPORT_JSON_SET=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --password|--target-password|--source-password|--password=*|--target-password=*|--source-password=*)
            usage_error "passwords are never accepted as arguments; use libpq env/PGPASSFILE/pgpass"
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

[ "$PLAN_FILE_SET" -eq 1 ] || usage_error "--plan FILE is required"
[ "$CHECK_ONLY" -eq 0 ] || [ "$DRY_RUN" -eq 0 ] || usage_error "--check and --dry-run are mutually exclusive"
if [ "$APPLY" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
    usage_error "--apply and --dry-run are mutually exclusive"
fi
if [ "$APPLY" -eq 1 ] && [ "$CHECK_ONLY" -eq 1 ]; then
    usage_error "--apply and --check are mutually exclusive"
fi

if [ "$MODE_SET" -eq 1 ]; then
    case "$MODE" in
        slots) DROP_SLOTS=1 ;;
        subscriptions) DROP_SUBSCRIPTIONS=1 ;;
        all) DROP_SLOTS=1; DROP_SUBSCRIPTIONS=1 ;;
        *) usage_error "--mode must be slots, subscriptions, or all: $MODE" ;;
    esac
fi
[ "$DROP_SLOTS" -eq 1 ] || [ "$DROP_SUBSCRIPTIONS" -eq 1 ] || \
    usage_error "select cleanup scope with --drop-slots, --drop-subscriptions, or --mode slots|subscriptions|all"
if [ "$DROP_SLOTS" -eq 1 ] && [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    MODE=all
elif [ "$DROP_SLOTS" -eq 1 ]; then
    MODE=slots
else
    MODE=subscriptions
fi

# Default without --apply/--check is dry-run (no connection/mutation).
if [ "$APPLY" -eq 0 ] && [ "$CHECK_ONLY" -eq 0 ]; then
    DRY_RUN=1
fi

if [ "$REPORT_JSON_SET" -eq 1 ] && { [ "$CHECK_ONLY" -eq 1 ] || [ "$DRY_RUN" -eq 1 ] || [ "$APPLY" -eq 0 ]; }; then
    usage_error "--report-json requires --apply (not supported with --check/--dry-run/default dry-run; no files are written)"
fi
if [ "$TARGET_HOST_SET" -eq 1 ] && [ "$TARGET_SOCKET_SET" -eq 1 ]; then
    usage_error "--target-host and --target-socket are mutually exclusive"
fi
if [ "$SOURCE_HOST_SET" -eq 1 ] && [ "$SOURCE_SOCKET_SET" -eq 1 ]; then
    usage_error "--source-host and --source-socket are mutually exclusive"
fi
case "$PG_BIN" in
    *$'\n'*) usage_error "--pg-bin must not contain newlines" ;;
esac
validate_port_opt() {
    local name=$1 val=$2 set=$3 num
    if [ "$set" -eq 1 ]; then
        [[ "$val" =~ ^[0-9]{1,5}$ ]] || usage_error "$name must be an integer 1-65535: $val"
        num=$((10#$val))
        [ "$num" -ge 1 ] && [ "$num" -le 65535 ] || usage_error "$name must be an integer 1-65535: $val"
    fi
}
validate_port_opt "--target-port" "$TARGET_PORT" "$TARGET_PORT_SET"
validate_port_opt "--source-port" "$SOURCE_PORT" "$SOURCE_PORT_SET"
if [ "$TARGET_USER_SET" -eq 1 ]; then
    is_simple_ident "$TARGET_USER" || usage_error "invalid --target-user identifier: $TARGET_USER"
fi
if [ "$SOURCE_USER_SET" -eq 1 ]; then
    is_simple_ident "$SOURCE_USER" || usage_error "invalid --source-user identifier: $SOURCE_USER"
fi
check_control_opt() {
    local name=$1 val=$2 set=$3
    if [ "$set" -eq 1 ]; then
        case "$val" in
            *$'\n'*|*$'\r'*) usage_error "$name must not contain control characters" ;;
        esac
    fi
}
check_control_opt "--target-host" "$TARGET_HOST" "$TARGET_HOST_SET"
check_control_opt "--target-socket" "$TARGET_SOCKET" "$TARGET_SOCKET_SET"
check_control_opt "--source-host" "$SOURCE_HOST" "$SOURCE_HOST_SET"
check_control_opt "--source-socket" "$SOURCE_SOCKET" "$SOURCE_SOCKET_SET"
if [ "$WAIT_TIMEOUT_SET" -eq 1 ]; then
    [[ "$WAIT_TIMEOUT" =~ ^[0-9]{1,6}$ ]] || usage_error "--wait-timeout must be an integer 0-${MAX_WAIT_TIMEOUT}: $WAIT_TIMEOUT"
    wait_num=$((10#$WAIT_TIMEOUT))
    [ "$wait_num" -ge 0 ] && [ "$wait_num" -le "$MAX_WAIT_TIMEOUT" ] || usage_error "--wait-timeout must be an integer 0-${MAX_WAIT_TIMEOUT}: $WAIT_TIMEOUT"
    WAIT_TIMEOUT=$wait_num
fi

if [ "$REPORT_JSON_SET" -eq 1 ]; then
    validate_report_path "$REPORT_JSON"
fi
if [ "$APPLY" -eq 1 ]; then
    REPORT_READY=1
    if [ "$CONFIRM_CUTOVER" -ne 1 ]; then
        die "refusing destructive cleanup --apply without --confirm-cutover (no connection/mutation attempted)"
    fi
fi

# --- Plan path validation and strict parsing --------------------------------

validate_private_file "$PLAN_FILE" "--plan"
case "$PLAN_FILE" in
    /*) PLAN_PATH_ABS=$PLAN_FILE ;;
    *) PLAN_PATH_ABS="$(pwd -P)/$PLAN_FILE" ;;
esac
PLAN_SHA256=$(sha256_file "$PLAN_PATH_ABS")

parse_header() {
    local key=$1 val=$2 line_no=$3
    case "$HDR_KEYS_SEEN" in
        *"|$key|"*) die "plan line $line_no: duplicate header field '$key'" ;;
    esac
    HDR_KEYS_SEEN="${HDR_KEYS_SEEN}${key}|"
    case "$key" in
        format)
            [ "$val" = "$PLAN_FORMAT" ] || die "plan line $line_no: unsupported format '$val' (expected $PLAN_FORMAT)"
            PLAN_FORMAT_VALUE=$val
            PLAN_FORMAT_SEEN=1
            ;;
        script)
            [ -n "$val" ] || die "plan line $line_no: empty script field"
            [[ "$val" =~ ^[A-Za-z0-9._-]+$ ]] || die "plan line $line_no: invalid script value '$val'"
            ;;
        generated_at_utc)
            [ -n "$val" ] || die "plan line $line_no: empty generated_at_utc field"
            [[ "$val" =~ ^[A-Za-z0-9:._-]+$ ]] || die "plan line $line_no: invalid generated_at_utc value '$val'"
            ;;
        source_server_version)
            [ -n "$val" ] || die "plan line $line_no: empty source_server_version field"
            [[ "$val" =~ ^[A-Za-z0-9._-]+$ ]] || die "plan line $line_no: invalid source_server_version value '$val'"
            ;;
        source_server_version_num)
            [[ "$val" =~ ^[0-9]+$ ]] || die "plan line $line_no: source_server_version_num must be numeric"
            ;;
        slot_mode)
            case "$val" in
                refuse|manifest) ;;
                *) die "plan line $line_no: slot_mode must be refuse or manifest" ;;
            esac
            HDR_SLOT_MODE=$val
            ;;
        subscription_mode)
            case "$val" in
                refuse|manifest) ;;
                *) die "plan line $line_no: subscription_mode must be refuse or manifest" ;;
            esac
            HDR_SUBSCRIPTION_MODE=$val
            ;;
        slots_source_present)
            case "$val" in
                yes|no) ;;
                *) die "plan line $line_no: slots_source_present must be yes or no" ;;
            esac
            HDR_SLOTS_PRESENT=$val
            ;;
        slots_source_count)
            [[ "$val" =~ ^[0-9]+$ ]] || die "plan line $line_no: slots_source_count must be numeric"
            HDR_SLOTS_COUNT=$val
            ;;
        subscriptions_source_present)
            case "$val" in
                yes|no) ;;
                *) die "plan line $line_no: subscriptions_source_present must be yes or no" ;;
            esac
            HDR_SUBS_PRESENT=$val
            ;;
        subscriptions_source_count)
            [[ "$val" =~ ^[0-9]+$ ]] || die "plan line $line_no: subscriptions_source_count must be numeric"
            HDR_SUBS_COUNT=$val
            ;;
        *)
            die "plan line $line_no: unexpected header field '$key'"
            ;;
    esac
}

parse_slot_line() {
    local rest=$1 line_no=$2
    local -a parts=()
    local i=0 field val key
    local expected_names=(name type database plugin temporary active restart_lsn confirmed_flush_lsn migrated manual_recreate)
    local vals=()
    IFS=';' read -r -a parts <<< "$rest"
    if [ "${#parts[@]}" -ne 10 ]; then
        die "plan line $line_no: malformed slot entry (expected 10 semicolon-separated fields, got ${#parts[@]})"
    fi
    while [ "$i" -lt 10 ]; do
        field=${parts[i]}
        key=${expected_names[i]}
        case "$field" in
            "$key"=*) vals[i]=${field#*=} ;;
            *) die "plan line $line_no: unexpected slot field at position $((i + 1)) (expected '$key=...')" ;;
        esac
        i=$((i + 1))
    done
    local name=${vals[0]} stype=${vals[1]} sdb=${vals[2]} plugin=${vals[3]}
    local temporary=${vals[4]} active=${vals[5]} restart_lsn=${vals[6]} conf_lsn=${vals[7]}
    local migrated=${vals[8]} manual=${vals[9]}
    validate_ident_or_die "$name" "slot name"
    case "$stype" in
        physical|logical) ;;
        *) die "plan line $line_no: invalid slot type '$stype' for slot '$name'" ;;
    esac
    case "$temporary" in
        true) die "plan line $line_no: temporary slot '$name' cannot be recreated persistently (session-scoped slots are refused; drop/omit temporary slots before applying)" ;;
        false) ;;
        *) die "plan line $line_no: invalid temporary value '$temporary' for slot '$name'" ;;
    esac
    case "$active" in
        true|false) ;;
        *) die "plan line $line_no: invalid active value '$active' for slot '$name'" ;;
    esac
    [ "$migrated" = "false" ] || die "plan line $line_no: slot '$name' must have migrated=false"
    [ "$manual" = "required" ] || die "plan line $line_no: slot '$name' must have manual_recreate=required"
    if [ "$stype" = "logical" ]; then
        validate_ident_or_die "$sdb" "slot database"
        validate_ident_or_die "$plugin" "slot plugin"
    else
        [ -z "$sdb" ] || die "plan line $line_no: physical slot '$name' must have an empty database field"
        [ -z "$plugin" ] || die "plan line $line_no: physical slot '$name' must have an empty plugin field"
    fi
    if [ -n "$restart_lsn" ]; then
        [[ "$restart_lsn" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]] || die "plan line $line_no: invalid restart_lsn '$restart_lsn' for slot '$name'"
    fi
    if [ -n "$conf_lsn" ]; then
        [[ "$conf_lsn" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]] || die "plan line $line_no: invalid confirmed_flush_lsn '$conf_lsn' for slot '$name'"
    fi
    local j=0
    while [ "$j" -lt "$SLOT_COUNT" ]; do
        if [ "${SLOT_NAME[j]}" = "$name" ]; then
            die "plan line $line_no: duplicate slot entry '$name'"
        fi
        j=$((j + 1))
    done
    SLOT_NAME[SLOT_COUNT]=$name
    SLOT_TYPE[SLOT_COUNT]=$stype
    SLOT_DB[SLOT_COUNT]=$sdb
    SLOT_PLUGIN[SLOT_COUNT]=$plugin
    SLOT_COUNT=$((SLOT_COUNT + 1))
}

parse_subscription_line() {
    local rest=$1 line_no=$2
    local -a parts=()
    local i=0 field val key
    local expected_names=(database name owner enabled active slotname publications binary stream conninfo migrated manual_recreate)
    local vals=()
    IFS=';' read -r -a parts <<< "$rest"
    if [ "${#parts[@]}" -ne 12 ]; then
        die "plan line $line_no: malformed subscription entry (expected 12 semicolon-separated fields, got ${#parts[@]})"
    fi
    while [ "$i" -lt 12 ]; do
        field=${parts[i]}
        key=${expected_names[i]}
        case "$field" in
            "$key"=*) vals[i]=${field#*=} ;;
            *) die "plan line $line_no: unexpected subscription field at position $((i + 1)) (expected '$key=...')" ;;
        esac
        i=$((i + 1))
    done
    local database=${vals[0]} name=${vals[1]} owner=${vals[2]} enabled=${vals[3]} active=${vals[4]}
    local slotname=${vals[5]} publications=${vals[6]} binary=${vals[7]} stream=${vals[8]}
    local conninfo=${vals[9]} migrated=${vals[10]} manual=${vals[11]}
    validate_ident_or_die "$database" "subscription database"
    validate_ident_or_die "$name" "subscription name"
    validate_ident_or_die "$owner" "subscription owner"
    case "$enabled" in
        true|false) ;;
        *) die "plan line $line_no: invalid enabled value '$enabled' for subscription '$name'" ;;
    esac
    case "$active" in
        true|false) ;;
        *) die "plan line $line_no: invalid active value '$active' for subscription '$name'" ;;
    esac
    if [ -n "$slotname" ]; then
        validate_ident_or_die "$slotname" "subscription slotname"
    fi
    [ -n "$publications" ] || die "plan line $line_no: subscription '$name' has no publications"
    local -a pub_items=()
    local IFS=','
    read -r -a pub_items <<< "$publications"
    if [ "${#pub_items[@]}" -eq 0 ]; then
        die "plan line $line_no: subscription '$name' has no publications"
    fi
    i=0
    while [ "$i" -lt "${#pub_items[@]}" ]; do
        local pub=${pub_items[i]}
        validate_ident_or_die "$pub" "publication"
        local k=0
        while [ "$k" -lt "$i" ]; do
            if [ "${pub_items[k]}" = "$pub" ]; then
                die "plan line $line_no: duplicate publication '$pub' for subscription '$name'"
            fi
            k=$((k + 1))
        done
        i=$((i + 1))
    done
    case "$binary" in
        true|false) ;;
        *) die "plan line $line_no: invalid binary value '$binary' for subscription '$name'" ;;
    esac
    local norm_stream
    if ! norm_stream=$(stream_normalize "$stream"); then
        die "plan line $line_no: invalid stream value '$stream' for subscription '$name' (expected off/on/parallel or f/t/p)"
    fi
    if [ "$conninfo" != "REDACTED" ]; then
        die "plan line $line_no: subscription '$name' conninfo must be REDACTED (credentials never accepted in plan files)"
    fi
    [ "$migrated" = "false" ] || die "plan line $line_no: subscription '$name' must have migrated=false"
    [ "$manual" = "required" ] || die "plan line $line_no: subscription '$name' must have manual_recreate=required"
    local j=0
    while [ "$j" -lt "$SUB_COUNT" ]; do
        if [ "${SUB_DB[j]}" = "$database" ] && [ "${SUB_NAME[j]}" = "$name" ]; then
            die "plan line $line_no: duplicate subscription '$database.$name'"
        fi
        if [ -n "$slotname" ] && [ "${SUB_SLOTNAME[j]}" = "$slotname" ]; then
            die "plan line $line_no: duplicate subscription slotname '$slotname'"
        fi
        j=$((j + 1))
    done
    SUB_DB[SUB_COUNT]=$database
    SUB_NAME[SUB_COUNT]=$name
    SUB_OWNER[SUB_COUNT]=$owner
    SUB_ENABLED[SUB_COUNT]=$enabled
    SUB_SLOTNAME[SUB_COUNT]=$slotname
    SUB_PUBS_CANON[SUB_COUNT]=$(printf '%s' "$publications" | tr ',' '\n' | LC_ALL=C sort | awk 'BEGIN { first=1 } { printf "%s%s", (first ? "" : ","), $0; first=0 }')
    SUB_BINARY[SUB_COUNT]=$binary
    SUB_STREAM[SUB_COUNT]=$norm_stream
    SUB_COUNT=$((SUB_COUNT + 1))
}

LINE_NO=0
while IFS= read -r line || [ -n "$line" ]; do
    LINE_NO=$((LINE_NO + 1))
    if [ "$LINE_NO" -eq 1 ]; then
        if [ "$line" != "format=$PLAN_FORMAT" ]; then
            if [[ "$line" == format=* ]]; then
                die "plan line 1: unsupported format '${line#format=}' (expected $PLAN_FORMAT)"
            fi
            die "plan line 1: missing required format=$PLAN_FORMAT header"
        fi
    fi
    case "$line" in
        *$'\r'*) die "plan line $LINE_NO: CR characters are not allowed" ;;
    esac
    case "$line" in
        "")
            die "plan line $LINE_NO: blank lines are not allowed"
            ;;
        \#*)
            continue
            ;;
        slot=*)
            parse_slot_line "${line#slot=}" "$LINE_NO"
            ;;
        subscription=*)
            parse_subscription_line "${line#subscription=}" "$LINE_NO"
            ;;
        *=*)
            key=${line%%=*}
            val=${line#*=}
            if [ "$LINE_NO" -eq 1 ]; then
                if [ "$key" = "format" ] && [ "$val" = "$PLAN_FORMAT" ]; then
                    parse_header format "$val" "$LINE_NO"
                else
                    die "plan line 1: missing required format=$PLAN_FORMAT header"
                fi
            else
                parse_header "$key" "$val" "$LINE_NO"
            fi
            ;;
        *)
            die "plan line $LINE_NO: malformed or unknown plan line"
            ;;
    esac
done < "$PLAN_FILE"

[ "$PLAN_FORMAT_SEEN" -eq 1 ] && [ "$PLAN_FORMAT_VALUE" = "$PLAN_FORMAT" ] || die "plan missing format=$PLAN_FORMAT header"

if [ -n "$HDR_SLOTS_COUNT" ] && [ "$HDR_SLOTS_COUNT" -ne "$SLOT_COUNT" ]; then
    die "plan header slots_source_count=$HDR_SLOTS_COUNT does not match $SLOT_COUNT slot entry/entries"
fi
if [ -n "$HDR_SUBS_COUNT" ] && [ "$HDR_SUBS_COUNT" -ne "$SUB_COUNT" ]; then
    die "plan header subscriptions_source_count=$HDR_SUBS_COUNT does not match $SUB_COUNT subscription entry/entries"
fi
if [ -n "$HDR_SLOTS_PRESENT" ]; then
    if [ "$HDR_SLOTS_PRESENT" = "no" ] && [ "$SLOT_COUNT" -gt 0 ]; then
        die "plan header slots_source_present=no contradicts slot entries"
    fi
    if [ "$HDR_SLOTS_PRESENT" = "yes" ] && [ "$SLOT_COUNT" -eq 0 ]; then
        die "plan header slots_source_present=yes contradicts empty slot list"
    fi
fi
if [ -n "$HDR_SUBS_PRESENT" ]; then
    if [ "$HDR_SUBS_PRESENT" = "no" ] && [ "$SUB_COUNT" -gt 0 ]; then
        die "plan header subscriptions_source_present=no contradicts subscription entries"
    fi
    if [ "$HDR_SUBS_PRESENT" = "yes" ] && [ "$SUB_COUNT" -eq 0 ]; then
        die "plan header subscriptions_source_present=yes contradicts empty subscription list"
    fi
fi
if [ -n "$HDR_SLOT_MODE" ] && [ "$SLOT_COUNT" -gt 0 ] && [ "$HDR_SLOT_MODE" != "manifest" ]; then
    die "plan header slot_mode=$HDR_SLOT_MODE contradicts slot entries (manifest required)"
fi
if [ -n "$HDR_SUBSCRIPTION_MODE" ] && [ "$SUB_COUNT" -gt 0 ] && [ "$HDR_SUBSCRIPTION_MODE" != "manifest" ]; then
    die "plan header subscription_mode=$HDR_SUBSCRIPTION_MODE contradicts subscription entries (manifest required)"
fi

# --- Build publisher slot candidate list ------------------------------------

candidate_index_of() {
    local want=$1 i=0
    while [ "$i" -lt "$CAND_COUNT" ]; do
        if [ "${CAND_NAME[i]}" = "$want" ]; then
            printf '%s' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

slot_i=0
while [ "$slot_i" -lt "$SLOT_COUNT" ]; do
    CAND_NAME[CAND_COUNT]=${SLOT_NAME[slot_i]}
    CAND_ORIGIN[CAND_COUNT]=plan
    CAND_EXPECT_TYPE[CAND_COUNT]=${SLOT_TYPE[slot_i]}
    CAND_EXPECT_DB[CAND_COUNT]=${SLOT_DB[slot_i]}
    CAND_EXPECT_PLUGIN[CAND_COUNT]=${SLOT_PLUGIN[slot_i]}
    CAND_CHECK_FULL[CAND_COUNT]=1
    CAND_COUNT=$((CAND_COUNT + 1))
    slot_i=$((slot_i + 1))
done
sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    sslot=${SUB_SLOTNAME[sub_i]}
    if [ -n "$sslot" ] && ! candidate_index_of "$sslot" >/dev/null 2>&1; then
        CAND_NAME[CAND_COUNT]=$sslot
        CAND_ORIGIN[CAND_COUNT]=subscription
        CAND_EXPECT_TYPE[CAND_COUNT]=logical
        CAND_EXPECT_DB[CAND_COUNT]=""
        CAND_EXPECT_PLUGIN[CAND_COUNT]=""
        CAND_CHECK_FULL[CAND_COUNT]=0
        CAND_COUNT=$((CAND_COUNT + 1))
    fi
    sub_i=$((sub_i + 1))
done

sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    SUB_ACTION[sub_i]=pending
    SUB_ORIG_ENABLED[sub_i]=${SUB_ENABLED[sub_i]}
    SUB_RESULT[sub_i]=pending
    sub_i=$((sub_i + 1))
done
cand_i=0
while [ "$cand_i" -lt "$CAND_COUNT" ]; do
    SLOT_ACTION[cand_i]=pending
    SLOT_RESULT[cand_i]=pending
    cand_i=$((cand_i + 1))
done

# --- Check mode -------------------------------------------------------------

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "CHECK_OK plan=$PLAN_PATH_ABS format=$PLAN_FORMAT slots=$SLOT_COUNT subscriptions=$SUB_COUNT publisher_slots=$CAND_COUNT mode=$MODE apply=0 confirm_cutover=$CONFIRM_CUTOVER wait_timeout=$WAIT_TIMEOUT (no connection, no mutations, no files written)"
    exit 0
fi

# --- Dry-run mode (default without --apply; no connection, no writes) -------

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validated plan=$PLAN_PATH_ABS format=$PLAN_FORMAT slots=$SLOT_COUNT subscriptions=$SUB_COUNT publisher_slots=$CAND_COUNT mode=$MODE confirm_cutover=$CONFIRM_CUTOVER wait_timeout=$WAIT_TIMEOUT (no source/target connection, no mutations, no files written; pass --apply --confirm-cutover to execute)"
    if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
        sub_i=0
        while [ "$sub_i" -lt "$SUB_COUNT" ]; do
            info "DRY_RUN subscription database=${SUB_DB[sub_i]} name=${SUB_NAME[sub_i]} action=disable_if_enabled sql=ALTER SUBSCRIPTION \"${SUB_NAME[sub_i]}\" DISABLE;"
            info "DRY_RUN subscription database=${SUB_DB[sub_i]} name=${SUB_NAME[sub_i]} action=drop sql=DROP SUBSCRIPTION \"${SUB_NAME[sub_i]}\";"
            sub_i=$((sub_i + 1))
        done
    fi
    if [ "$DROP_SLOTS" -eq 1 ]; then
        cand_i=0
        while [ "$cand_i" -lt "$CAND_COUNT" ]; do
            info "DRY_RUN slot name=${CAND_NAME[cand_i]} origin=${CAND_ORIGIN[cand_i]} action=drop sql=SELECT pg_drop_replication_slot('${CAND_NAME[cand_i]}');"
            cand_i=$((cand_i + 1))
        done
    fi
    info "dry-run: runtime skips missing objects; active subscriptions/workers/transactions and active slots are refused (no termination)"
    exit 0
fi

# --- psql setup / helpers ---------------------------------------------------

if [ "$TARGET_PSQL_SET" -eq 1 ]; then
    TARGET_PSQL_BIN=$TARGET_PSQL
else
    TARGET_PSQL_BIN="${PG_BIN%/}/psql"
fi
if [ "$SOURCE_PSQL_SET" -eq 1 ]; then
    SOURCE_PSQL_BIN=$SOURCE_PSQL
else
    SOURCE_PSQL_BIN="${PG_BIN%/}/psql"
fi
if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    if [ ! -f "$TARGET_PSQL_BIN" ] || [ ! -x "$TARGET_PSQL_BIN" ]; then
        die "target psql is missing or not executable: $TARGET_PSQL_BIN"
    fi
fi
if [ "$DROP_SLOTS" -eq 1 ]; then
    if [ ! -f "$SOURCE_PSQL_BIN" ] || [ ! -x "$SOURCE_PSQL_BIN" ]; then
        die "source psql is missing or not executable: $SOURCE_PSQL_BIN"
    fi
fi
TARGET_ARGS=(-X -q -w -A -t -v ON_ERROR_STOP=1)
if [ "$TARGET_SOCKET_SET" -eq 1 ]; then
    TARGET_ARGS+=(-h "$TARGET_SOCKET")
elif [ "$TARGET_HOST_SET" -eq 1 ]; then
    TARGET_ARGS+=(-h "$TARGET_HOST")
fi
if [ "$TARGET_PORT_SET" -eq 1 ]; then
    TARGET_ARGS+=(-p "$TARGET_PORT")
fi
if [ "$TARGET_USER_SET" -eq 1 ]; then
    TARGET_ARGS+=(-U "$TARGET_USER")
fi
SOURCE_ARGS=(-X -q -w -A -t -v ON_ERROR_STOP=1)
if [ "$SOURCE_SOCKET_SET" -eq 1 ]; then
    SOURCE_ARGS+=(-h "$SOURCE_SOCKET")
elif [ "$SOURCE_HOST_SET" -eq 1 ]; then
    SOURCE_ARGS+=(-h "$SOURCE_HOST")
fi
if [ "$SOURCE_PORT_SET" -eq 1 ]; then
    SOURCE_ARGS+=(-p "$SOURCE_PORT")
fi
if [ "$SOURCE_USER_SET" -eq 1 ]; then
    SOURCE_ARGS+=(-U "$SOURCE_USER")
fi

psql_run_side() {
    local side=$1 db=$2 sql=$3 out rc=0
    if [ "$side" = "target" ]; then
        out=$(printf '%s\n' "$sql" | "$TARGET_PSQL_BIN" "${TARGET_ARGS[@]}" -d "$db" 2>&1) || rc=$?
    else
        out=$(printf '%s\n' "$sql" | "$SOURCE_PSQL_BIN" "${SOURCE_ARGS[@]}" -d "$db" 2>&1) || rc=$?
    fi
    PSQL_OUT=$out
    return "$rc"
}

clean_error() {
    redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
}

psql_exec_fail() {
    local what=$1 side=$2 db=$3 sql=$4
    if ! psql_run_side "$side" "$db" "$sql"; then
        die "$what failed: $(clean_error)"
    fi
}

now_ms() {
    local ns
    if ns=$(date +%s%3N 2>/dev/null) && [[ "$ns" =~ ^[0-9]+$ ]]; then
        printf '%s' "$ns"
    else
        printf '%s000' "$(date +%s)"
    fi
}

refresh_target_active() {
    local db=$1 sname=$2 raw pids pid norm
    if ! psql_run_side target "$db" "SELECT coalesce(string_agg(coalesce(pid::text, ''), ',' ORDER BY pid), '') FROM pg_stat_subscription WHERE subname = '${sname}'"; then
        die "failed to query target workers for subscription '$db.$sname' (target must expose compatible pg_stat_subscription(pid,subname)): $(clean_error)"
    fi
    raw=$(printf '%s' "$PSQL_OUT" | tr -d '\r\n')
    norm=""
    IFS=',' read -r -a pids <<< "$raw"
    local i=0
    while [ "$i" -lt "${#pids[@]}" ]; do
        pid=${pids[i]}
        if [ -n "$pid" ]; then
            [[ "$pid" =~ ^[0-9]+$ ]] || die "target returned malformed worker pid for subscription '$db.$sname'"
            if [ -z "$norm" ]; then norm=$pid; else norm="${norm},${pid}"; fi
        fi
        i=$((i + 1))
    done
    TGT_WORKERS=$norm
    if ! psql_run_side target "$db" "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid() AND xact_start IS NOT NULL"; then
        die "failed to query active transactions in target database '$db': $(clean_error)"
    fi
    TGT_TXNS=$(printf '%s' "$PSQL_OUT" | tr -d '[:space:]')
    [[ "$TGT_TXNS" =~ ^[0-9]+$ ]] || die "target returned malformed active transaction count for database '$db'"
}

wait_target_clear() {
    local db=$1 sname=$2 start deadline now
    start=$(now_ms)
    deadline=$((start + WAIT_TIMEOUT * 1000))
    while :; do
        refresh_target_active "$db" "$sname"
        if [ -z "$TGT_WORKERS" ] && [ "$TGT_TXNS" -eq 0 ]; then
            return 0
        fi
        if [ "$WAIT_TIMEOUT" -eq 0 ]; then
            die "refusing to drop active/busy subscription '$db.$sname': workers=${TGT_WORKERS:-none} active_transactions=${TGT_TXNS} (no termination attempted; stop the worker/transactions or use --wait-timeout)"
        fi
        now=$(now_ms)
        if [ "$now" -ge "$deadline" ]; then
            die "timed out after ${WAIT_TIMEOUT}s waiting for subscription '$db.$sname' to become idle: workers=${TGT_WORKERS:-none} active_transactions=${TGT_TXNS} (no termination attempted)"
        fi
        sleep 0.2
    done
}

refresh_source_slot() {
    local sname=$1 row
    SLOT_EXISTS=0
    SLOT_LIVE_TYPE=""
    SLOT_LIVE_DB=""
    SLOT_LIVE_PLUGIN=""
    SLOT_LIVE_ACTIVE=""
    SLOT_LIVE_ACTIVE_PID=""
    SLOT_LIVE_TEMP=""
    if ! psql_run_side source postgres "SELECT slot_name || '|' || slot_type || '|' || coalesce(database, '') || '|' || coalesce(plugin, '') || '|' || active::text || '|' || coalesce(active_pid::text, '') || '|' || temporary::text FROM pg_replication_slots WHERE slot_name = '${sname}'"; then
        die "failed to inspect source replication slot '$sname': $(clean_error)"
    fi
    row=$(printf '%s' "$PSQL_OUT" | tr -d '\r' | sed '/^[[:space:]]*$/d')
    if [ -z "$row" ]; then
        return 0
    fi
    if [ "$(printf '%s\n' "$row" | awk 'NF { n++ } END { print n + 0 }')" -ne 1 ]; then
        die "source returned multiple replication slot rows for '$sname'"
    fi
    if [ "$(printf '%s\n' "$row" | awk -F'|' '{ print NF }')" -ne 7 ]; then
        die "source returned malformed replication slot row for '$sname'"
    fi
    IFS='|' read -r slot_row_name SLOT_LIVE_TYPE SLOT_LIVE_DB SLOT_LIVE_PLUGIN SLOT_LIVE_ACTIVE SLOT_LIVE_ACTIVE_PID SLOT_LIVE_TEMP <<< "$row"
    [ "$slot_row_name" = "$sname" ] || die "source returned unexpected replication slot row for '$sname'"
    SLOT_EXISTS=1
}

validate_source_slot_metadata() {
    local i=$1 sname=${CAND_NAME[$1]}
    local active_norm temp_norm
    active_norm=$(bool_normalize "$SLOT_LIVE_ACTIVE" 2>/dev/null || printf 'invalid')
    temp_norm=$(bool_normalize "$SLOT_LIVE_TEMP" 2>/dev/null || printf 'invalid')
    [ "$temp_norm" = "false" ] || die "refusing to drop temporary source replication slot '$sname' (session-scoped; not a plan artifact)"
    if [ "${CAND_CHECK_FULL[i]}" -eq 1 ]; then
        if [ "$SLOT_LIVE_TYPE" != "${CAND_EXPECT_TYPE[i]}" ] || \
           [ "$SLOT_LIVE_DB" != "${CAND_EXPECT_DB[i]}" ] || \
           [ "$SLOT_LIVE_PLUGIN" != "${CAND_EXPECT_PLUGIN[i]}" ]; then
            die "existing source replication slot '$sname' mismatches plan (existing type=$SLOT_LIVE_TYPE database=$SLOT_LIVE_DB plugin=$SLOT_LIVE_PLUGIN; plan type=${CAND_EXPECT_TYPE[i]} database=${CAND_EXPECT_DB[i]} plugin=${CAND_EXPECT_PLUGIN[i]})"
        fi
    else
        if [ "$SLOT_LIVE_TYPE" != "logical" ]; then
            die "existing source subscription slot '$sname' is type '$SLOT_LIVE_TYPE' (expected logical); refusing to drop"
        fi
    fi
    if [ "$active_norm" != "true" ] && [ "$active_norm" != "false" ]; then
        die "source returned malformed active value for replication slot '$sname'"
    fi
}

wait_source_slot_inactive() {
    local i=$1 sname=${CAND_NAME[$1]} start deadline now
    start=$(now_ms)
    deadline=$((start + WAIT_TIMEOUT * 1000))
    while :; do
        refresh_source_slot "$sname"
        if [ "$SLOT_EXISTS" -eq 0 ]; then
            return 0
        fi
        validate_source_slot_metadata "$i"
        if [ "$SLOT_LIVE_ACTIVE" != "true" ] && [ -z "$SLOT_LIVE_ACTIVE_PID" ]; then
            return 0
        fi
        if [ "$WAIT_TIMEOUT" -eq 0 ]; then
            die "refusing to drop active source replication slot '$sname' (active=${SLOT_LIVE_ACTIVE} active_pid=${SLOT_LIVE_ACTIVE_PID:-none}; wal sender not terminated; stop the subscriber/worker or use --wait-timeout)"
        fi
        now=$(now_ms)
        if [ "$now" -ge "$deadline" ]; then
            die "timed out after ${WAIT_TIMEOUT}s waiting for source replication slot '$sname' to become inactive: active=${SLOT_LIVE_ACTIVE} active_pid=${SLOT_LIVE_ACTIVE_PID:-none} (wal sender not terminated)"
        fi
        sleep 0.2
    done
}

# --- Connectivity checks ----------------------------------------------------

if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    if ! psql_run_side target postgres "SELECT 1"; then
        die "cannot connect to target cluster: $(clean_error)"
    fi
    case "$PSQL_OUT" in
        *1*) ;;
        *) die "target connectivity check did not return 1" ;;
    esac
fi
if [ "$DROP_SLOTS" -eq 1 ]; then
    if ! psql_run_side source postgres "SELECT 1"; then
        die "cannot connect to source publisher cluster: $(clean_error)"
    fi
    case "$PSQL_OUT" in
        *1*) ;;
        *) die "source publisher connectivity check did not return 1" ;;
    esac
fi

# --- Preflight all subscriptions before any mutation ------------------------

if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    sub_i=0
    while [ "$sub_i" -lt "$SUB_COUNT" ]; do
        sdb=${SUB_DB[sub_i]}
        sname=${SUB_NAME[sub_i]}
        sowner=${SUB_OWNER[sub_i]}
        if ! psql_run_side target postgres "SELECT 1 FROM pg_database WHERE datname = '${sdb}'"; then
            die "failed to check target database '$sdb' for subscription '$sname': $(clean_error)"
        fi
        case "$PSQL_OUT" in
            *1*) ;;
            *) die "target database '$sdb' does not exist for subscription '$sname' (wrong target cluster?)" ;;
        esac
        sub_query="SELECT subname || '|' || pg_get_userbyid(subowner) || '|' || subenabled::text || '|' || coalesce(subslotname, '') || '|' || array_to_string(ARRAY(SELECT unnest(subpublications) ORDER BY 1), ',') || '|' || subbinary::text || '|' || substream::text FROM pg_subscription s WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.subname = '${sname}'"
        if ! psql_run_side target "$sdb" "$sub_query"; then
            die "failed to inspect existing subscription '$sdb.$sname': $(clean_error)"
        fi
        sub_existing=$(printf '%s' "$PSQL_OUT" | tr -d '\r' | sed '/^[[:space:]]*$/d')
        if [ -z "$sub_existing" ]; then
            SUB_ACTION[sub_i]=skip
            SUB_RESULT[sub_i]=skipped_missing
        else
            if [ "$(printf '%s\n' "$sub_existing" | awk 'NF { n++ } END { print n + 0 }')" -ne 1 ]; then
                die "target returned multiple subscription rows for '$sdb.$sname'"
            fi
            IFS='|' read -r ex_sub_name ex_owner ex_enabled ex_slot ex_pubs ex_binary ex_stream <<< "$sub_existing"
            ex_enabled_norm=$(bool_normalize "$ex_enabled" 2>/dev/null || printf 'invalid')
            ex_binary_norm=$(bool_normalize "$ex_binary" 2>/dev/null || printf 'invalid')
            ex_stream_norm=$(stream_normalize "$ex_stream" 2>/dev/null || printf 'invalid')
            ex_pubs_norm=$(printf '%s' "$ex_pubs" | tr ',' '\n' | LC_ALL=C sort | awk 'BEGIN { first=1 } { printf "%s%s", (first ? "" : ","), $0; first=0 }')
            mismatch=""
            [ "$ex_sub_name" = "$sname" ] || mismatch="${mismatch} name"
            [ "$ex_owner" = "$sowner" ] || mismatch="${mismatch} owner"
            [ "$ex_slot" = "${SUB_SLOTNAME[sub_i]}" ] || mismatch="${mismatch} slotname"
            [ "$ex_pubs_norm" = "${SUB_PUBS_CANON[sub_i]}" ] || mismatch="${mismatch} publications"
            [ "$ex_binary_norm" = "${SUB_BINARY[sub_i]}" ] || mismatch="${mismatch} binary"
            [ "$ex_stream_norm" = "${SUB_STREAM[sub_i]}" ] || mismatch="${mismatch} stream"
            if [ "$ex_enabled_norm" != "true" ] && [ "$ex_enabled_norm" != "false" ]; then
                mismatch="${mismatch} enabled(malformed)"
            fi
            if [ -n "$mismatch" ]; then
                die "existing target subscription '$sdb.$sname' mismatches plan attributes:$mismatch"
            fi
            SUB_ORIG_ENABLED[sub_i]=$ex_enabled_norm
            SUB_ACTION[sub_i]=drop
            wait_target_clear "$sdb" "$sname"
        fi
        sub_i=$((sub_i + 1))
    done
fi

# --- Preflight all publisher slot candidates before any mutation ------------

if [ "$DROP_SLOTS" -eq 1 ]; then
    cand_i=0
    while [ "$cand_i" -lt "$CAND_COUNT" ]; do
        sname=${CAND_NAME[cand_i]}
        refresh_source_slot "$sname"
        if [ "$SLOT_EXISTS" -eq 0 ]; then
            SLOT_ACTION[cand_i]=skip
            SLOT_RESULT[cand_i]=skipped_missing
        else
            SLOT_ACTION[cand_i]=drop
            wait_source_slot_inactive "$cand_i"
            if [ "$SLOT_EXISTS" -eq 0 ]; then
                SLOT_ACTION[cand_i]=skip
                SLOT_RESULT[cand_i]=skipped_missing
            fi
        fi
        cand_i=$((cand_i + 1))
    done
fi

# --- Apply subscriptions first (if selected) --------------------------------

if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    sub_i=0
    while [ "$sub_i" -lt "$SUB_COUNT" ]; do
        sdb=${SUB_DB[sub_i]}
        sname=${SUB_NAME[sub_i]}
        if [ "${SUB_ACTION[sub_i]}" = "skip" ]; then
            SUB_SKIPPED=$((SUB_SKIPPED + 1))
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            SUB_RESULT[sub_i]=skipped_missing
            info "skipped subscription database=$sdb name=$sname (missing on target; idempotent)"
        else
            if [ "${SUB_ORIG_ENABLED[sub_i]}" = "true" ]; then
                psql_exec_fail "disable subscription '$sdb.$sname'" target "$sdb" "ALTER SUBSCRIPTION \"${sname}\" DISABLE;"
                SUB_DISABLED=$((SUB_DISABLED + 1))
                info "disabled subscription database=$sdb name=$sname"
                wait_target_clear "$sdb" "$sname"
            fi
            psql_exec_fail "drop subscription '$sdb.$sname'" target "$sdb" "DROP SUBSCRIPTION \"${sname}\";"
            SUB_DROPPED=$((SUB_DROPPED + 1))
            DROPPED_COUNT=$((DROPPED_COUNT + 1))
            SUB_RESULT[sub_i]=dropped
            info "dropped subscription database=$sdb name=$sname action=drop"
        fi
        sub_i=$((sub_i + 1))
    done
fi

# --- Apply publisher slots second (if selected) -----------------------------

if [ "$DROP_SLOTS" -eq 1 ]; then
    cand_i=0
    while [ "$cand_i" -lt "$CAND_COUNT" ]; do
        sname=${CAND_NAME[cand_i]}
        if [ "${SLOT_ACTION[cand_i]}" = "skip" ]; then
            SLOT_SKIPPED=$((SLOT_SKIPPED + 1))
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            SLOT_RESULT[cand_i]=skipped_missing
            info "skipped slot name=$sname origin=${CAND_ORIGIN[cand_i]} (missing on source publisher; idempotent)"
        else
            # Subscription DROP may have already removed its publisher slot
            # through conninfo; recheck immediately before dropping.
            refresh_source_slot "$sname"
            if [ "$SLOT_EXISTS" -eq 0 ]; then
                SLOT_SKIPPED=$((SLOT_SKIPPED + 1))
                SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
                SLOT_RESULT[cand_i]=skipped_absent_after_subscription_drop
                info "skipped slot name=$sname origin=${CAND_ORIGIN[cand_i]} (already absent after subscription drop; idempotent)"
            else
                wait_source_slot_inactive "$cand_i"
                if [ "$SLOT_EXISTS" -eq 0 ]; then
                    SLOT_SKIPPED=$((SLOT_SKIPPED + 1))
                    SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
                    SLOT_RESULT[cand_i]=skipped_absent_after_subscription_drop
                    info "skipped slot name=$sname origin=${CAND_ORIGIN[cand_i]} (absent before drop; idempotent)"
                else
                    psql_exec_fail "drop replication slot '$sname'" source postgres "SELECT pg_drop_replication_slot('${sname}');"
                    SLOT_DROPPED=$((SLOT_DROPPED + 1))
                    DROPPED_COUNT=$((DROPPED_COUNT + 1))
                    SLOT_RESULT[cand_i]=dropped
                    info "dropped slot name=$sname origin=${CAND_ORIGIN[cand_i]} action=drop"
                fi
            fi
        fi
        cand_i=$((cand_i + 1))
    done
fi

# --- Post-mutation verification ---------------------------------------------

if [ "$DROP_SUBSCRIPTIONS" -eq 1 ]; then
    sub_i=0
    while [ "$sub_i" -lt "$SUB_COUNT" ]; do
        sdb=${SUB_DB[sub_i]}
        sname=${SUB_NAME[sub_i]}
        verify_sql="SELECT subname FROM pg_subscription s WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.subname = '${sname}'"
        if ! psql_run_side target "$sdb" "$verify_sql"; then
            die "verification query failed for subscription '$sdb.$sname': $(clean_error)"
        fi
        if [ -n "$(printf '%s' "$PSQL_OUT" | tr -d '[:space:]')" ]; then
            die "verification failed: target subscription '$sdb.$sname' still exists after cleanup"
        fi
        sub_i=$((sub_i + 1))
    done
fi
if [ "$DROP_SLOTS" -eq 1 ]; then
    cand_i=0
    while [ "$cand_i" -lt "$CAND_COUNT" ]; do
        sname=${CAND_NAME[cand_i]}
        refresh_source_slot "$sname"
        if [ "$SLOT_EXISTS" -ne 0 ]; then
            die "verification failed: source replication slot '$sname' still exists after cleanup"
        fi
        cand_i=$((cand_i + 1))
    done
fi

if [ -n "$REPORT_JSON" ]; then
    if ! write_report_file PASS; then
        die "failed to write --report-json report: $REPORT_JSON"
    fi
fi
REPORT_READY=0
info "CLEANUP_REPLICATION_PLAN_OK plan=$PLAN_PATH_ABS mode=$MODE slots_planned=$SLOT_COUNT slots_candidates=$CAND_COUNT slots_dropped=$SLOT_DROPPED slots_skipped=$SLOT_SKIPPED subscriptions_planned=$SUB_COUNT subscriptions_dropped=$SUB_DROPPED subscriptions_skipped=$SUB_SKIPPED subscriptions_disabled=$SUB_DISABLED dropped=$DROPPED_COUNT skipped=$SKIPPED_COUNT wait_timeout=$WAIT_TIMEOUT report=${REPORT_JSON:-none}"
exit 0
