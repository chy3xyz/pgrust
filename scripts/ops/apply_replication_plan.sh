#!/usr/bin/env bash
# Semi-automatic apply of a pgrust migration replication plan.
#
# Reads the mode-0600 redacted plan emitted by logical_upgrade.sh or
# native_pg_migrate.sh (--slot-mode/--subscription-mode manifest
# --replication-plan FILE), validates it strictly, preflights the target
# cluster, then recreates missing replication slots and subscriptions
# idempotently. Existing compatible objects are skipped; mismatches fail
# closed before any mutation. Subscription source connection strings are read
# only from a mode-0600/0400 --conninfo-file and are sent to psql through stdin,
# never argv, and never printed/logged/put in reports.
#
# Ordering: slots first (cluster-global), then subscriptions per database.
# Subscription create_slot policy: if the plan contains a slot whose name
# equals the subscription's slotname, create_slot=false; otherwise
# create_slot=true (the post-cutover/resync case where the publisher slot is
# created by CREATE SUBSCRIPTION, or already created manually on the
# publisher).
#
# This tool does not perform cutover, drop old slots/subscriptions on the
# publisher, configure wal_level, invent missing roles/databases/tables, or
# store credentials. Temporary (session-scoped) slots in a plan are refused
# because they cannot be recreated persistently.
#
# Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
PLAN_FORMAT="pgrust-migration-replication-plan-v1"
DEFAULT_PG_BIN="/usr/lib/postgresql/18/bin"

PLAN_FILE=""
PLAN_FILE_SET=0
CONNINFO_FILE=""
CONNINFO_FILE_SET=0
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
DRY_RUN=0
CHECK_ONLY=0
REPORT_JSON=""
REPORT_JSON_SET=0
WAIT_SYNC_TIMEOUT=0
WAIT_SYNC_TIMEOUT_SET=0
REQUIRE_WORKER_HEALTHY=0
REQUIRE_WORKER_HEALTHY_SET=0
MAX_LAG_BYTES=""
MAX_LAG_BYTES_SET=0
MAX_WAIT_SYNC_TIMEOUT=86400
MAX_LAG_BYTES_LIMIT=999999999999999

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
SLOT_TEMPORARY=()
SLOT_ACTION=()
SLOT_COUNT=0

SUB_DB=()
SUB_NAME=()
SUB_OWNER=()
SUB_ENABLED=()
SUB_SLOTNAME=()
SUB_PUBS=()
SUB_PUBS_CANON=()
SUB_BINARY=()
SUB_STREAM=()
SUB_ACTION=()
SUB_COUNT=0

CI_KEYS=()
CI_VALUES=()
CI_COUNT=0

EX_SLOT_NAME=()
EX_SLOT_TYPE=()
EX_SLOT_DB=()
EX_SLOT_PLUGIN=()
EX_SLOT_TEMP=()
EX_SLOT_COUNT=0

PSQL_BIN=""
TARGET_ARGS=()
REPORT_READY=0
PLAN_SHA256=""
SLOT_APPLIED=0
SLOT_SKIPPED=0
SUB_APPLIED=0
SUB_SKIPPED=0
APPLIED_COUNT=0
SKIPPED_COUNT=0
FAILED_COUNT=0
ERRORS=()
PLAN_PATH_ABS=""

# Per-subscription sync/health results (indexed like SUB_* arrays).
SYNC_STATUS=()
SYNC_WAITED_MS=()
SYNC_WORKER=()
SYNC_TABLES_TOTAL=()
SYNC_TABLES_READY=()
SYNC_LAG_BYTES=()
SYNC_PID=()
SYNC_RECEIVED_LSN=()
SYNC_LATEST_END_LSN=()
HEALTH_WORKER=""
HEALTH_PID=""
HEALTH_TABLES_TOTAL=""
HEALTH_TABLES_READY=""
HEALTH_LAG_BYTES=""
HEALTH_RECEIVED_LSN=""
HEALTH_LATEST_END_LSN=""
HEALTH_ERROR=""

usage() {
    cat <<'EOF'
Usage: apply_replication_plan.sh --plan FILE [options]

Semi-automatic apply of a redacted pgrust migration replication plan
(format=pgrust-migration-replication-plan-v1) written by
logical_upgrade.sh / native_pg_migrate.sh. Slots are applied first, then
subscriptions. Existing compatible target slots/subscriptions are skipped
(idempotent); mismatches or missing target databases/roles fail closed before
any mutation.

Required:
  --plan FILE               Mode-0600/0400 non-symlink plan file to apply or
                            validate (never modified).

Subscription credentials:
  --conninfo-file FILE      Mode-0600/0400 non-symlink file containing one
                            tab-separated line per subscription:
                              subscription=<database>.<name><TAB><conninfo>
                            '#' comments and blank lines are allowed. Every
                            plan subscription needs an entry (and extra entries
                            are rejected). Required when the plan contains
                            subscriptions. Conninfo is never accepted in the
                            plan (must be REDACTED) and is never passed in
                            argv or printed/logged/reported. The conninfo value
                            is passed unchanged to CREATE SUBSCRIPTION; for a
                            TLS/SCRAM publisher include standard libpq keywords
                            (for example host=... port=... user=... password=...
                            sslmode=verify-full sslrootcert=/path/ca.crt; spaces
                            separate keywords and the file is tab-delimited).
                            This script never rewrites or downgrades sslmode.

Target connection (standard libpq env/PGHOST/PGPORT/PGUSER/PGPASSFILE/pgpass
also apply, including PGSSLMODE=verify-full and PGSSLROOTCERT=CA for TLS/SCRAM;
psql runs with -w so it never prompts and only env/PGPASSFILE credentials are
accepted; passwords are never accepted as arguments):
  --pg-bin DIR              Target PostgreSQL 18 bin dir containing psql
                            (default /usr/lib/postgresql/18/bin).
  --target-psql PATH        Explicit psql binary (mutually exclusive with
                            --pg-bin).
  --target-host HOST        Target TCP host (mutually exclusive with
                            --target-socket).
  --target-socket DIR       Target Unix socket directory.
  --target-port PORT        Target port (1-65535).
  --target-user USER        Target user.

Modes:
  --dry-run                 Validate files/identifiers and print the planned
                            actions with masked SQL (CONNECTION 'REDACTED')
                            and validated sync-wait settings. No target
                            connection, no mutations, no files written
                            (incompatible with --report-json).
  --check                   Validate arguments/plan/conninfo files only; no
                            target connection, no files written (incompatible
                            with --dry-run and --report-json).
  --report-json FILE        Apply result report (written atomically mode
                            0600; status/counts plus sync/wait details, no
                            secrets).

Subscription health / initial sync wait (opt-in; default preserves legacy
apply behavior with no waiting):
  --wait-sync-timeout SECONDS
                            Default 0 (disabled). With 1-86400, after
                            creating OR skipping each plan subscription poll
                            the target (0.2s interval, bounded by SECONDS)
                            until an enabled subscription's leader apply
                            worker is active (pg_stat_subscription pid
                            non-empty, relid IS NULL), all initial table
                            sync states are ready (pg_subscription_rel
                            srsubstate='r'; zero tables/empty publication
                            passes once the worker is active), and, when
                            --max-lag-bytes is set, lag is within the bound.
                            Timeout or missing/unsupported health catalogs
                            fail closed (exit 1) with last snapshot and a
                            FAIL report; per-subscription results are
                            reported as subscription_sync lines/JSON.
                            Disabled plan subscriptions (enabled=false) are
                            reported status=disabled and never waited.
  --require-worker-healthy  Requires --wait-sync-timeout > 0. Makes plan
                            subscription enabled=false a validation error
                            (fail closed before target connection/mutation)
                            and requires the full active/ready/lag health
                            condition for every plan subscription.
  --max-lag-bytes N         Requires --wait-sync-timeout > 0 (N integer
                            0-999999999999999). Bounds target-side receive
                            lag: greatest(0, pg_wal_lsn_diff(
                            pg_current_wal_lsn(), coalesce(latest_end_lsn,
                            received_lsn))) <= N. Best-effort target metric,
                            not publisher-side retained WAL/commit lag; if
                            unavailable the wait times out fail-closed.

Semantics:
  - Strict plan parser: format must match pgrust-migration-replication-plan-v1
    and be the first line; duplicate/unknown/malformed header fields or
    entries, unexpected fields, inconsistent counts, non-redacted conninfo,
    unsafe identifiers and temporary slots are refused.
  - Identifiers (slot/subscription/database/owner/plugin and each publication)
    must be simple 1-63 character SQL identifiers [A-Za-z_][A-Za-z0-9_]*.
  - Slots: physical via pg_create_physical_replication_slot(name); logical via
    pg_create_logical_replication_slot(name, plugin) in the slot database
    (wal_level=logical required on target). Existing target slot must match
    type/database/plugin and be non-temporary, else fail closed.
  - Subscriptions: target database and owner must exist; existing subscription
    in that database must match owner/slotname/publications/enabled/binary/
    stream (conninfo is not compared and never selected) or fail closed.
    CREATE SUBSCRIPTION uses WITH (slot_name, create_slot, enabled, binary,
    streaming); owner is applied with ALTER SUBSCRIPTION ... OWNER TO.
    create_slot=false when a plan slot has the same name as slotname, else
    create_slot=true. Publications live on the remote publisher; CREATE
    SUBSCRIPTION connects and fails closed if they/connectivity are invalid.
  - Temporary slots (temporary=true) are refused: they are session-scoped and
    cannot be recreated persistently.
  - Apply is idempotent and resumable; a failure after a mutation leaves
    already-applied compatible objects discoverable/skippable on rerun.

Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

redact_text() {
    local text=$1 i=0 v
    while [ "$i" -lt "${CI_COUNT:-0}" ]; do
        v=${CI_VALUES[i]:-}
        if [ "${#v}" -ge 4 ]; then
            text=${text//"$v"/REDACTED}
        fi
        i=$((i + 1))
    done
    text=$(printf '%s' "$text" | sed -E \
        -e "s/(password[[:space:]]*=[[:space:]]*)[^[:space:]\"'()]+/\\1REDACTED/g" \
        -e 's#(postgres(ql)?://[^:/[:space:]]+:)[^@[:space:]]+@#\1REDACTED@#g' 2>/dev/null || true)
    printf '%s' "$text"
}

die() {
    local msg
    msg=$(redact_text "$*")
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$msg" >&2
    if [ "${REPORT_READY:-0}" -eq 1 ] && [ -n "$REPORT_JSON" ]; then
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

json_num_or_null() {
    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "$1"
    else
        printf 'null'
    fi
}

json_str_or_null() {
    if [ -n "${1:-}" ]; then
        printf '"%s"' "$(json_escape "$1")"
    else
        printf 'null'
    fi
}

write_report_file() {
    local status=$1 tmp
    [ -n "$REPORT_JSON" ] || return 0
    if [ "$DRY_RUN" -eq 1 ] || [ "$CHECK_ONLY" -eq 1 ]; then
        return 0
    fi
    if [ -L "$REPORT_JSON" ] || { [ -e "$REPORT_JSON" ] && [ ! -f "$REPORT_JSON" ]; }; then
        return 1
    fi
    tmp=$(mktemp "${REPORT_JSON}.tmp.XXXXXX") || return 1
    if ! {
        printf '{\n'
        printf '  "schema": "pgrust-replication-plan-apply-report-v1",\n'
        printf '  "status": "%s",\n' "$status"
        printf '  "plan_format": "%s",\n' "$(json_escape "${PLAN_FORMAT_VALUE:-$PLAN_FORMAT}")"
        printf '  "plan_sha256": "%s",\n' "$(json_escape "${PLAN_SHA256:-}")"
        printf '  "dry_run": %s,\n' "$([ "$DRY_RUN" -eq 1 ] && printf true || printf false)"
        printf '  "check": %s,\n' "$([ "$CHECK_ONLY" -eq 1 ] && printf true || printf false)"
        printf '  "slots": {"planned": %s, "applied": %s, "skipped": %s},\n' "$SLOT_COUNT" "$SLOT_APPLIED" "$SLOT_SKIPPED"
        printf '  "subscriptions": {"planned": %s, "applied": %s, "skipped": %s},\n' "$SUB_COUNT" "$SUB_APPLIED" "$SUB_SKIPPED"
        local sync_waited_total=0 sync_synced=0 sync_disabled=0 sync_not_requested=0 sync_other=0
        local si=0 sstatus sw
        while [ "$si" -lt "${#SYNC_STATUS[@]}" ]; do
            sw=${SYNC_WAITED_MS[si]:-0}
            [[ "$sw" =~ ^[0-9]+$ ]] || sw=0
            sync_waited_total=$((sync_waited_total + sw))
            sstatus=${SYNC_STATUS[si]:-}
            case "$sstatus" in
                synced) sync_synced=$((sync_synced + 1)) ;;
                disabled) sync_disabled=$((sync_disabled + 1)) ;;
                not_requested) sync_not_requested=$((sync_not_requested + 1)) ;;
                *) sync_other=$((sync_other + 1)) ;;
            esac
            si=$((si + 1))
        done
        printf '  "sync": {"wait_sync_timeout_seconds": %s, "require_worker_healthy": %s, "max_lag_bytes": %s, "waited_ms_total": %s, "synced": %s, "disabled": %s, "not_requested": %s, "other": %s},\n' \
            "$WAIT_SYNC_TIMEOUT" \
            "$([ "$REQUIRE_WORKER_HEALTHY" -eq 1 ] && printf true || printf false)" \
            "$(json_num_or_null "$MAX_LAG_BYTES")" \
            "$sync_waited_total" "$sync_synced" "$sync_disabled" "$sync_not_requested" "$sync_other"
        printf '  "subscription_sync": ['
        si=0
        while [ "$si" -lt "${#SYNC_STATUS[@]}" ]; do
            local stotal=${SYNC_TABLES_TOTAL[si]:-} sready=${SYNC_TABLES_READY[si]:-} spend=null
            if [[ "$stotal" =~ ^[0-9]+$ ]] && [[ "$sready" =~ ^[0-9]+$ ]]; then
                spend=$((stotal - sready))
            fi
            if [ "$si" -eq 0 ]; then
                printf '\n'
            else
                printf ',\n'
            fi
            printf '    {"database": "%s", "name": "%s", "status": "%s", "waited_ms": %s, "worker": "%s", "tables_total": %s, "tables_ready": %s, "pending_tables": %s, "lag_bytes": %s, "pid": %s, "received_lsn": %s, "latest_end_lsn": %s}' \
                "$(json_escape "${SUB_DB[si]:-}")" \
                "$(json_escape "${SUB_NAME[si]:-}")" \
                "$(json_escape "${SYNC_STATUS[si]:-unknown}")" \
                "$(json_num_or_null "${SYNC_WAITED_MS[si]:-0}")" \
                "$(json_escape "${SYNC_WORKER[si]:-unchecked}")" \
                "$(json_num_or_null "$stotal")" \
                "$(json_num_or_null "$sready")" \
                "$spend" \
                "$(json_num_or_null "${SYNC_LAG_BYTES[si]:-}")" \
                "$(json_num_or_null "${SYNC_PID[si]:-}")" \
                "$(json_str_or_null "${SYNC_RECEIVED_LSN[si]:-}")" \
                "$(json_str_or_null "${SYNC_LATEST_END_LSN[si]:-}")"
            si=$((si + 1))
        done
        if [ "${#SYNC_STATUS[@]}" -gt 0 ]; then
            printf '\n  ],\n'
        else
            printf '],\n'
        fi
        printf '  "applied": %s,\n' "$APPLIED_COUNT"
        printf '  "skipped": %s,\n' "$SKIPPED_COUNT"
        printf '  "failed": %s,\n' "$FAILED_COUNT"
        printf '  "errors": ['
        local i=0 first=1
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
        --conninfo-file)
            need_value "$1" "$#" "${2:-}"
            [ "$CONNINFO_FILE_SET" -eq 0 ] || usage_error "duplicate --conninfo-file option"
            CONNINFO_FILE=$2
            CONNINFO_FILE_SET=1
            shift 2
            ;;
        --conninfo-file=*)
            [ "$CONNINFO_FILE_SET" -eq 0 ] || usage_error "duplicate --conninfo-file option"
            CONNINFO_FILE=${1#*=}
            [ -n "$CONNINFO_FILE" ] || usage_error "option --conninfo-file requires a non-empty value"
            CONNINFO_FILE_SET=1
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
        --wait-sync-timeout)
            need_value "$1" "$#" "${2:-}"
            [ "$WAIT_SYNC_TIMEOUT_SET" -eq 0 ] || usage_error "duplicate --wait-sync-timeout option"
            WAIT_SYNC_TIMEOUT=$2
            WAIT_SYNC_TIMEOUT_SET=1
            shift 2
            ;;
        --wait-sync-timeout=*)
            [ "$WAIT_SYNC_TIMEOUT_SET" -eq 0 ] || usage_error "duplicate --wait-sync-timeout option"
            WAIT_SYNC_TIMEOUT=${1#*=}
            [ -n "$WAIT_SYNC_TIMEOUT" ] || usage_error "option --wait-sync-timeout requires a non-empty value"
            WAIT_SYNC_TIMEOUT_SET=1
            shift
            ;;
        --require-worker-healthy)
            [ "$REQUIRE_WORKER_HEALTHY_SET" -eq 0 ] || usage_error "duplicate --require-worker-healthy option"
            REQUIRE_WORKER_HEALTHY=1
            REQUIRE_WORKER_HEALTHY_SET=1
            shift
            ;;
        --max-lag-bytes)
            need_value "$1" "$#" "${2:-}"
            [ "$MAX_LAG_BYTES_SET" -eq 0 ] || usage_error "duplicate --max-lag-bytes option"
            MAX_LAG_BYTES=$2
            MAX_LAG_BYTES_SET=1
            shift 2
            ;;
        --max-lag-bytes=*)
            [ "$MAX_LAG_BYTES_SET" -eq 0 ] || usage_error "duplicate --max-lag-bytes option"
            MAX_LAG_BYTES=${1#*=}
            [ -n "$MAX_LAG_BYTES" ] || usage_error "option --max-lag-bytes requires a non-empty value"
            MAX_LAG_BYTES_SET=1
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
        -h|--help)
            usage
            exit 0
            ;;
        --password|--target-password|--target-password=*|--password=*)
            usage_error "passwords are never accepted as arguments; use libpq env/PGPASSFILE/pgpass"
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

[ "$PLAN_FILE_SET" -eq 1 ] || usage_error "--plan FILE is required"
[ "$CHECK_ONLY" -eq 0 ] || [ "$DRY_RUN" -eq 0 ] || usage_error "--check and --dry-run are mutually exclusive"
if [ "$REPORT_JSON_SET" -eq 1 ] && { [ "$CHECK_ONLY" -eq 1 ] || [ "$DRY_RUN" -eq 1 ]; }; then
    usage_error "--report-json is not supported with --check or --dry-run (no files are written)"
fi
if [ "$TARGET_HOST_SET" -eq 1 ] && [ "$TARGET_SOCKET_SET" -eq 1 ]; then
    usage_error "--target-host and --target-socket are mutually exclusive"
fi
if [ "$PG_BIN_SET" -eq 1 ] && [ "$TARGET_PSQL_SET" -eq 1 ]; then
    usage_error "use either --pg-bin or --target-psql, not both"
fi
case "$PG_BIN" in
    *$'\n'*) usage_error "--pg-bin must not contain newlines" ;;
esac
if [ "$TARGET_PORT_SET" -eq 1 ]; then
    [[ "$TARGET_PORT" =~ ^[0-9]{1,5}$ ]] || usage_error "--target-port must be an integer 1-65535: $TARGET_PORT"
    port_num=$((10#$TARGET_PORT))
    [ "$port_num" -ge 1 ] && [ "$port_num" -le 65535 ] || usage_error "--target-port must be an integer 1-65535: $TARGET_PORT"
fi
if [ "$TARGET_USER_SET" -eq 1 ]; then
    is_simple_ident "$TARGET_USER" || usage_error "invalid --target-user identifier: $TARGET_USER"
fi
if [ "$TARGET_HOST_SET" -eq 1 ]; then
    case "$TARGET_HOST" in
        *$'\n'*|*$'\r'*) usage_error "--target-host must not contain control characters" ;;
    esac
fi
if [ "$TARGET_SOCKET_SET" -eq 1 ]; then
    case "$TARGET_SOCKET" in
        *$'\n'*|*$'\r'*) usage_error "--target-socket must not contain control characters" ;;
    esac
fi
if [ "$WAIT_SYNC_TIMEOUT_SET" -eq 1 ]; then
    [[ "$WAIT_SYNC_TIMEOUT" =~ ^[0-9]{1,6}$ ]] || usage_error "--wait-sync-timeout must be an integer 0-${MAX_WAIT_SYNC_TIMEOUT}: $WAIT_SYNC_TIMEOUT"
    wait_num=$((10#$WAIT_SYNC_TIMEOUT))
    [ "$wait_num" -ge 0 ] && [ "$wait_num" -le "$MAX_WAIT_SYNC_TIMEOUT" ] || usage_error "--wait-sync-timeout must be an integer 0-${MAX_WAIT_SYNC_TIMEOUT}: $WAIT_SYNC_TIMEOUT"
    WAIT_SYNC_TIMEOUT=$wait_num
fi
if [ "$MAX_LAG_BYTES_SET" -eq 1 ]; then
    [[ "$MAX_LAG_BYTES" =~ ^[0-9]{1,15}$ ]] || usage_error "--max-lag-bytes must be an integer 0-${MAX_LAG_BYTES_LIMIT}: $MAX_LAG_BYTES"
    max_lag_num=$((10#$MAX_LAG_BYTES))
    [ "$max_lag_num" -ge 0 ] && [ "$max_lag_num" -le "$MAX_LAG_BYTES_LIMIT" ] || usage_error "--max-lag-bytes must be an integer 0-${MAX_LAG_BYTES_LIMIT}: $MAX_LAG_BYTES"
    MAX_LAG_BYTES=$max_lag_num
fi
if [ "$WAIT_SYNC_TIMEOUT" -eq 0 ]; then
    if [ "$REQUIRE_WORKER_HEALTHY" -eq 1 ]; then
        usage_error "--require-worker-healthy requires --wait-sync-timeout greater than 0"
    fi
    if [ "$MAX_LAG_BYTES_SET" -eq 1 ]; then
        usage_error "--max-lag-bytes requires --wait-sync-timeout greater than 0"
    fi
fi

if [ "$REPORT_JSON_SET" -eq 1 ]; then
    validate_report_path "$REPORT_JSON"
fi
# From here on validation/apply failures in non-check/non-dry-run mode update
# the report if requested.
if [ "$CHECK_ONLY" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
    REPORT_READY=1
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
    SLOT_TEMPORARY[SLOT_COUNT]=$temporary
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
    SUB_PUBS[SUB_COUNT]=$publications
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

# --- Conninfo file parsing --------------------------------------------------

if [ "$SUB_COUNT" -gt 0 ] && [ "$CONNINFO_FILE_SET" -eq 0 ]; then
    die "plan contains $SUB_COUNT subscription(s) but --conninfo-file FILE was not provided"
fi

if [ "$CONNINFO_FILE_SET" -eq 1 ]; then
    validate_private_file "$CONNINFO_FILE" "--conninfo-file"
    ci_line_no=0
    while IFS= read -r ci_line || [ -n "$ci_line" ]; do
        ci_line_no=$((ci_line_no + 1))
        case "$ci_line" in
            *$'\r'*) die "conninfo-file line $ci_line_no: CR characters are not allowed" ;;
            "") continue ;;
            \#*) continue ;;
        esac
        case "$ci_line" in
            *$'\t'*) ;;
            *) die "conninfo-file line $ci_line_no: malformed line (expected subscription=<database>.<name><TAB><conninfo>)" ;;
        esac
        ci_key=${ci_line%%$'\t'*}
        ci_val=${ci_line#*$'\t'}
        case "$ci_key" in
            subscription=*) ;;
            *) die "conninfo-file line $ci_line_no: malformed key (expected subscription=<database>.<name>)" ;;
        esac
        ci_key=${ci_key#subscription=}
        case "$ci_key" in
            *.*) ;;
            *) die "conninfo-file line $ci_line_no: malformed subscription key (expected <database>.<name>)" ;;
        esac
        ci_db=${ci_key%%.*}
        ci_name=${ci_key#*.}
        if ! is_simple_ident "$ci_db" || ! is_simple_ident "$ci_name"; then
            die "conninfo-file line $ci_line_no: invalid database/subscription identifier in key"
        fi
        if [ -z "$ci_val" ]; then
            die "conninfo-file line $ci_line_no: empty conninfo for subscription '$ci_db.$ci_name'"
        fi
        case "$ci_val" in
            *[[:cntrl:]]*) die "conninfo-file line $ci_line_no: conninfo contains control characters" ;;
        esac
        ci_i=0
        while [ "$ci_i" -lt "$CI_COUNT" ]; do
            if [ "${CI_KEYS[ci_i]}" = "$ci_db.$ci_name" ]; then
                die "conninfo-file line $ci_line_no: duplicate entry for subscription '$ci_db.$ci_name'"
            fi
            ci_i=$((ci_i + 1))
        done
        CI_KEYS[CI_COUNT]="$ci_db.$ci_name"
        CI_VALUES[CI_COUNT]=$ci_val
        CI_COUNT=$((CI_COUNT + 1))
    done < "$CONNINFO_FILE"
fi

# Every plan subscription must have exactly one conninfo entry; extra entries
# are rejected fail-closed as stale/typo-prone input.
sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    found=0
    ci_i=0
    while [ "$ci_i" -lt "$CI_COUNT" ]; do
        if [ "${CI_KEYS[ci_i]}" = "${SUB_DB[sub_i]}.${SUB_NAME[sub_i]}" ]; then
            found=1
            break
        fi
        ci_i=$((ci_i + 1))
    done
    if [ "$found" -ne 1 ]; then
        die "missing conninfo entry for subscription '${SUB_DB[sub_i]}.${SUB_NAME[sub_i]}'"
    fi
    sub_i=$((sub_i + 1))
done
ci_i=0
while [ "$ci_i" -lt "$CI_COUNT" ]; do
    found=0
    sub_i=0
    while [ "$sub_i" -lt "$SUB_COUNT" ]; do
        if [ "${CI_KEYS[ci_i]}" = "${SUB_DB[sub_i]}.${SUB_NAME[sub_i]}" ]; then
            found=1
            break
        fi
        sub_i=$((sub_i + 1))
    done
    if [ "$found" -ne 1 ]; then
        die "conninfo-file contains unexpected entry '${CI_KEYS[ci_i]}' not present in plan"
    fi
    ci_i=$((ci_i + 1))
done

# --- Initialize per-subscription sync/health state --------------------------

sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    if [ "${SUB_ENABLED[sub_i]}" = "false" ]; then
        SYNC_STATUS[sub_i]=disabled
        SYNC_WORKER[sub_i]=not_required
    elif [ "$WAIT_SYNC_TIMEOUT" -eq 0 ]; then
        SYNC_STATUS[sub_i]=not_requested
        SYNC_WORKER[sub_i]=unchecked
    else
        SYNC_STATUS[sub_i]=pending
        SYNC_WORKER[sub_i]=unchecked
    fi
    SYNC_WAITED_MS[sub_i]=0
    SYNC_TABLES_TOTAL[sub_i]=""
    SYNC_TABLES_READY[sub_i]=""
        SYNC_LAG_BYTES[sub_i]=""
    SYNC_PID[sub_i]=""
    SYNC_RECEIVED_LSN[sub_i]=""
    SYNC_LATEST_END_LSN[sub_i]=""
    sub_i=$((sub_i + 1))
done

if [ "$REQUIRE_WORKER_HEALTHY" -eq 1 ]; then
    sub_i=0
    while [ "$sub_i" -lt "$SUB_COUNT" ]; do
        if [ "${SUB_ENABLED[sub_i]}" = "false" ]; then
            die "refusing --require-worker-healthy: plan subscription '${SUB_DB[sub_i]}.${SUB_NAME[sub_i]}' has enabled=false (no apply worker can be healthy); enable it or drop --require-worker-healthy"
        fi
        sub_i=$((sub_i + 1))
    done
fi

# --- Helpers for plan decisions / SQL ---------------------------------------

plan_has_slot_name() {
    local want=$1 i=0
    while [ "$i" -lt "$SLOT_COUNT" ]; do
        if [ "${SLOT_NAME[i]}" = "$want" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

conninfo_value_for() {
    local key=$1 i=0
    while [ "$i" -lt "$CI_COUNT" ]; do
        if [ "${CI_KEYS[i]}" = "$key" ]; then
            printf '%s' "${CI_VALUES[i]}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

sql_escape_literal() {
    local s=$1 out="" ch i=0 n
    n=${#s}
    while [ "$i" -lt "$n" ]; do
        ch=${s:$i:1}
        if [ "$ch" = "'" ]; then
            out="${out}''"
        else
            out="${out}${ch}"
        fi
        i=$((i + 1))
    done
    printf '%s' "$out"
}

slot_create_sql() {
    local i=$1
    if [ "${SLOT_TYPE[i]}" = "physical" ]; then
        printf "SELECT pg_create_physical_replication_slot('%s');" "${SLOT_NAME[i]}"
    else
        printf "SELECT pg_create_logical_replication_slot('%s', '%s');" "${SLOT_NAME[i]}" "${SLOT_PLUGIN[i]}"
    fi
}

# build_subscription_create_sql <index> <conninfo-or-REDACTED>
build_subscription_create_sql() {
    local i=$1 conninfo=$2 slotname=${SUB_SLOTNAME[$1]}
    local create_slot=true p
    if [ -n "$slotname" ] && plan_has_slot_name "$slotname"; then
        create_slot=false
    fi
    local conn_lit
    conn_lit=$(sql_escape_literal "$conninfo")
    local sql="CREATE SUBSCRIPTION \"${SUB_NAME[i]}\" CONNECTION '${conn_lit}' PUBLICATION "
    local pub_csv=${SUB_PUBS[i]} first=1
    local -a pub_names=()
    local IFS=','
    read -r -a pub_names <<< "$pub_csv"
    for p in "${pub_names[@]}"; do
        if [ "$first" -eq 1 ]; then
            sql="${sql}\"${p}\""
            first=0
        else
            sql="${sql}, \"${p}\""
        fi
    done
    sql="${sql} WITH ("
    if [ -n "$slotname" ]; then
        sql="${sql}slot_name = '${slotname}', "
    fi
    sql="${sql}create_slot = ${create_slot}, enabled = ${SUB_ENABLED[i]}, binary = ${SUB_BINARY[i]}, streaming = ${SUB_STREAM[i]});"
    printf '%s' "$sql"
}

build_subscription_owner_sql() {
    local i=$1
    printf 'ALTER SUBSCRIPTION "%s" OWNER TO "%s";' "${SUB_NAME[i]}" "${SUB_OWNER[i]}"
}

# --- Validate mode ----------------------------------------------------------

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "CHECK_OK plan=$PLAN_PATH_ABS format=$PLAN_FORMAT slots=$SLOT_COUNT subscriptions=$SUB_COUNT wait_sync_timeout=$WAIT_SYNC_TIMEOUT require_worker_healthy=$REQUIRE_WORKER_HEALTHY max_lag_bytes=${MAX_LAG_BYTES:-none} (no connection, no files written)"
    exit 0
fi

# --- Dry-run mode (no connection, no writes) --------------------------------

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validated plan=$PLAN_PATH_ABS format=$PLAN_FORMAT slots=$SLOT_COUNT subscriptions=$SUB_COUNT wait_sync_timeout=$WAIT_SYNC_TIMEOUT require_worker_healthy=$REQUIRE_WORKER_HEALTHY max_lag_bytes=${MAX_LAG_BYTES:-none} (no target connection, no files written)"
    i=0
    while [ "$i" -lt "$SLOT_COUNT" ]; do
        info "DRY_RUN slot action=create name=${SLOT_NAME[i]} type=${SLOT_TYPE[i]} database=${SLOT_DB[i]} plugin=${SLOT_PLUGIN[i]} temporary=${SLOT_TEMPORARY[i]} sql=$(slot_create_sql "$i")"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$SUB_COUNT" ]; do
        masked_sql=$(build_subscription_create_sql "$i" "REDACTED")
        masked_owner_sql=$(build_subscription_owner_sql "$i")
        info "DRY_RUN subscription action=create database=${SUB_DB[i]} name=${SUB_NAME[i]} owner=${SUB_OWNER[i]} slotname=${SUB_SLOTNAME[i]} publications=${SUB_PUBS[i]} enabled=${SUB_ENABLED[i]} binary=${SUB_BINARY[i]} stream=${SUB_STREAM[i]} sql=$masked_sql $masked_owner_sql"
        i=$((i + 1))
    done
    exit 0
fi

# --- Target binary and connection arguments ---------------------------------

if [ "$TARGET_PSQL_SET" -eq 1 ]; then
    PSQL_BIN=$TARGET_PSQL
else
    PSQL_BIN="${PG_BIN%/}/psql"
fi
if [ ! -f "$PSQL_BIN" ] || [ ! -x "$PSQL_BIN" ]; then
    die "target psql is missing or not executable: $PSQL_BIN"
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

psql_run_sql() {
    local db=$1 sql=$2 out rc=0
    out=$(printf '%s\n' "$sql" | "$PSQL_BIN" "${TARGET_ARGS[@]}" -d "$db" 2>&1) || rc=$?
    PSQL_OUT=$out
    return "$rc"
}

psql_exec_fail() {
    local what=$1 db=$2 sql=$3 rc=0 out
    out=$(printf '%s\n' "$sql" | "$PSQL_BIN" "${TARGET_ARGS[@]}" -d "$db" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        local clean
        clean=$(redact_text "$(printf '%s' "$out" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")
        die "$what failed: ${clean:-psql exit $rc}"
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

subscription_worker_lag_sql() {
    local sname=$1
    printf "SELECT 'row|' || coalesce(pid::text, '') || '|' || coalesce(received_lsn::text, '') || '|' || coalesce(latest_end_lsn::text, '') || '|' || coalesce(greatest(0, pg_wal_lsn_diff(pg_current_wal_lsn(), coalesce(latest_end_lsn, received_lsn)))::bigint::text, '') FROM pg_stat_subscription WHERE subname = '%s' AND relid IS NULL ORDER BY pid LIMIT 1" "$sname"
}

subscription_rel_counts_sql() {
    local sname=$1
    printf "SELECT count(*) || '|' || coalesce(sum(CASE WHEN pr.srsubstate::text = 'r' THEN 1 ELSE 0 END), 0) FROM pg_subscription_rel pr JOIN pg_subscription s ON s.oid = pr.srsubid WHERE s.subname = '%s' AND s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())" "$sname"
}

refresh_subscription_health() {
    local sdb=$1 sname=$2 row_sql counts_sql row_out counts_out
    local w_pid w_recv w_latest w_lag
    HEALTH_WORKER=""
    HEALTH_PID=""
    HEALTH_TABLES_TOTAL=""
    HEALTH_TABLES_READY=""
    HEALTH_LAG_BYTES=""
    HEALTH_RECEIVED_LSN=""
    HEALTH_LATEST_END_LSN=""
    HEALTH_ERROR=""
    row_sql=$(subscription_worker_lag_sql "$sname")
    if ! psql_run_sql "$sdb" "$row_sql"; then
        HEALTH_ERROR=$(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")
        return 1
    fi
    row_out=$(printf '%s' "$PSQL_OUT" | tr -d '\r' | sed '/^[[:space:]]*$/d')
    if [ -n "$row_out" ]; then
        case "$row_out" in
            *$'\n'*)
                HEALTH_ERROR="multiple worker rows: $(redact_text "$(printf '%s' "$row_out" | tr '\n' ' ')")"
                return 2
                ;;
            "row|"*) ;;
            *)
                HEALTH_ERROR="unexpected worker output: $(redact_text "$row_out")"
                return 2
                ;;
        esac
        row_out=${row_out#row|}
        IFS='|' read -r w_pid w_recv w_latest w_lag <<< "$row_out"
        if [ -n "$w_pid" ] && ! [[ "$w_pid" =~ ^[0-9]+$ ]]; then
            HEALTH_ERROR="invalid worker pid: $(redact_text "$w_pid")"
            return 2
        fi
        if [ -n "$w_recv" ] && ! [[ "$w_recv" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
            HEALTH_ERROR="invalid received_lsn: $(redact_text "$w_recv")"
            return 2
        fi
        if [ -n "$w_latest" ] && ! [[ "$w_latest" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
            HEALTH_ERROR="invalid latest_end_lsn: $(redact_text "$w_latest")"
            return 2
        fi
        if [ -n "$w_lag" ] && ! [[ "$w_lag" =~ ^[0-9]+$ ]]; then
            HEALTH_ERROR="invalid lag bytes: $(redact_text "$w_lag")"
            return 2
        fi
        HEALTH_PID=$w_pid
        HEALTH_RECEIVED_LSN=$w_recv
        HEALTH_LATEST_END_LSN=$w_latest
        HEALTH_LAG_BYTES=$w_lag
        if [ -n "$w_pid" ]; then
            HEALTH_WORKER="active"
        else
            HEALTH_WORKER="inactive"
        fi
    else
        HEALTH_WORKER="missing"
    fi
    counts_sql=$(subscription_rel_counts_sql "$sname")
    if ! psql_run_sql "$sdb" "$counts_sql"; then
        HEALTH_ERROR=$(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")
        return 1
    fi
    counts_out=$(printf '%s' "$PSQL_OUT" | tr -d '\r' | sed '/^[[:space:]]*$/d')
    if ! [[ "$counts_out" =~ ^[0-9]+\|[0-9]+$ ]]; then
        HEALTH_ERROR="unexpected table sync counts output: $(redact_text "$counts_out")"
        return 2
    fi
    IFS='|' read -r HEALTH_TABLES_TOTAL HEALTH_TABLES_READY <<< "$counts_out"
    if [ "$HEALTH_TABLES_READY" -gt "$HEALTH_TABLES_TOTAL" ]; then
        HEALTH_ERROR="tables_ready exceeds tables_total: $counts_out"
        return 2
    fi
    return 0
}

record_health_snapshot() {
    local i=$1
    SYNC_WORKER[i]=$HEALTH_WORKER
    SYNC_TABLES_TOTAL[i]=$HEALTH_TABLES_TOTAL
    SYNC_TABLES_READY[i]=$HEALTH_TABLES_READY
        SYNC_LAG_BYTES[i]=$HEALTH_LAG_BYTES
    SYNC_PID[i]=$HEALTH_PID
    SYNC_RECEIVED_LSN[i]=$HEALTH_RECEIVED_LSN
    SYNC_LATEST_END_LSN[i]=$HEALTH_LATEST_END_LSN
}

wait_for_subscription_sync() {
    local i=$1 sdb=${SUB_DB[$1]} sname=${SUB_NAME[$1]}
    local start deadline now waited pend health_ok health_rc
    if [ "${SUB_ENABLED[$i]}" = "false" ]; then
        SYNC_STATUS[i]="disabled"
        SYNC_WORKER[i]="not_required"
        SYNC_WAITED_MS[i]=0
        info "subscription_sync database=$sdb name=$sname status=disabled waited_ms=0 worker=not_required tables_total=unavailable tables_ready=unavailable pending_tables=unavailable lag_bytes=unavailable (enabled=false; health not required)"
        return 0
    fi
    if [ "$WAIT_SYNC_TIMEOUT" -eq 0 ]; then
        return 0
    fi
    start=$(now_ms)
    deadline=$((start + WAIT_SYNC_TIMEOUT * 1000))
    while :; do
        health_rc=0
        refresh_subscription_health "$sdb" "$sname" || health_rc=$?
        if [ "$health_rc" -ne 0 ]; then
            now=$(now_ms)
            waited=$((now - start))
            [ "$waited" -ge 0 ] || waited=0
            SYNC_STATUS[i]="error"
            SYNC_WAITED_MS[i]=$waited
            if [ "$health_rc" -eq 2 ]; then
                SYNC_WORKER[i]="malformed"
                die "subscription health query for '$sdb.$sname' returned unexpected/malformed output (incompatible target stats catalogs): ${HEALTH_ERROR:-unknown output}"
            fi
            SYNC_WORKER[i]="query_failed"
            die "subscription health query failed for '$sdb.$sname' (target must expose compatible pg_stat_subscription(pid,relid), pg_subscription_rel(srsubstate) and pg_wal_lsn_diff): ${HEALTH_ERROR:-psql error}"
        fi
        record_health_snapshot "$i"
        now=$(now_ms)
        pend=$((10#$HEALTH_TABLES_TOTAL - 10#$HEALTH_TABLES_READY))
        health_ok=0
        if [ "$HEALTH_WORKER" = "active" ] && [ "$pend" -eq 0 ]; then
            if [ -z "$MAX_LAG_BYTES" ]; then
                health_ok=1
            elif [ -n "$HEALTH_LAG_BYTES" ] && [ "$HEALTH_LAG_BYTES" -le "$MAX_LAG_BYTES" ]; then
                health_ok=1
            fi
        fi
        if [ "$health_ok" -eq 1 ]; then
            waited=$((now - start))
            [ "$waited" -ge 0 ] || waited=0
            SYNC_STATUS[i]="synced"
            SYNC_WAITED_MS[i]=$waited
            info "subscription_sync database=$sdb name=$sname status=synced waited_ms=$waited worker=$HEALTH_WORKER pid=${HEALTH_PID:-none} tables_total=$HEALTH_TABLES_TOTAL tables_ready=$HEALTH_TABLES_READY pending_tables=$pend lag_bytes=${HEALTH_LAG_BYTES:-unavailable} max_lag_bytes=${MAX_LAG_BYTES:-none} received_lsn=${HEALTH_RECEIVED_LSN:-none} latest_end_lsn=${HEALTH_LATEST_END_LSN:-none}"
            return 0
        fi
        if [ "$now" -ge "$deadline" ]; then
            waited=$((now - start))
            [ "$waited" -ge 0 ] || waited=0
            SYNC_STATUS[i]="timeout"
            SYNC_WAITED_MS[i]=$waited
            die "timed out after ${WAIT_SYNC_TIMEOUT}s waiting for subscription '$sdb.$sname' initial sync/worker health: status=${SYNC_STATUS[$i]} waited_ms=$waited worker=$HEALTH_WORKER pid=${HEALTH_PID:-none} tables_total=$HEALTH_TABLES_TOTAL tables_ready=$HEALTH_TABLES_READY pending_tables=$pend lag_bytes=${HEALTH_LAG_BYTES:-unavailable} max_lag_bytes=${MAX_LAG_BYTES:-none}"
        fi
        sleep 0.2
    done
}

# --- Connectivity check -----------------------------------------------------

if ! psql_run_sql postgres "SELECT 1"; then
    die "cannot connect to target cluster: $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
fi
case "$PSQL_OUT" in
    *1*) ;;
    *) die "target connectivity check did not return 1" ;;
esac

# Query existing target slots once.
if ! psql_run_sql postgres "SELECT slot_name || '|' || slot_type || '|' || coalesce(database, '') || '|' || coalesce(plugin, '') || '|' || temporary::text FROM pg_replication_slots ORDER BY slot_name"; then
    die "failed to list target replication slots: $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
fi
existing_slots_raw=$PSQL_OUT
EX_SLOT_COUNT=0
if [ -n "$existing_slots_raw" ]; then
    while IFS= read -r row; do
        [ -n "$row" ] || continue
        IFS='|' read -r ex_name ex_type ex_db ex_plugin ex_temp <<< "$row"
        [ -n "$ex_name" ] || die "target returned malformed replication slot row"
        EX_SLOT_NAME[EX_SLOT_COUNT]=$ex_name
        EX_SLOT_TYPE[EX_SLOT_COUNT]=$ex_type
        EX_SLOT_DB[EX_SLOT_COUNT]=$ex_db
        EX_SLOT_PLUGIN[EX_SLOT_COUNT]=$ex_plugin
        EX_SLOT_TEMP[EX_SLOT_COUNT]=$ex_temp
        EX_SLOT_COUNT=$((EX_SLOT_COUNT + 1))
    done <<< "$existing_slots_raw"
fi

# --- Preflight all slots before any mutation --------------------------------

slot_i=0
while [ "$slot_i" -lt "$SLOT_COUNT" ]; do
    sname=${SLOT_NAME[slot_i]}
    if [ "${SLOT_TYPE[slot_i]}" = "logical" ]; then
        if ! psql_run_sql postgres "SELECT 1 FROM pg_database WHERE datname = '${SLOT_DB[slot_i]}'"; then
            die "failed to check target database '${SLOT_DB[slot_i]}' for slot '$sname': $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
        fi
        case "$PSQL_OUT" in
            *1*) ;;
            *) die "target database '${SLOT_DB[slot_i]}' does not exist for logical slot '$sname'" ;;
        esac
    fi
    ex_i=0
    ex_found=-1
    while [ "$ex_i" -lt "$EX_SLOT_COUNT" ]; do
        if [ "${EX_SLOT_NAME[ex_i]}" = "$sname" ]; then
            ex_found=$ex_i
            break
        fi
        ex_i=$((ex_i + 1))
    done
    if [ "$ex_found" -ge 0 ]; then
        ex_temp_norm=$(bool_normalize "${EX_SLOT_TEMP[ex_found]}" 2>/dev/null || printf 'invalid')
        compatible=1
        [ "${EX_SLOT_TYPE[ex_found]}" = "${SLOT_TYPE[slot_i]}" ] || compatible=0
        [ "${EX_SLOT_DB[ex_found]}" = "${SLOT_DB[slot_i]}" ] || compatible=0
        [ "${EX_SLOT_PLUGIN[ex_found]}" = "${SLOT_PLUGIN[slot_i]}" ] || compatible=0
        [ "$ex_temp_norm" = "false" ] || compatible=0
        if [ "$compatible" -ne 1 ]; then
            die "existing target replication slot '$sname' mismatches plan (existing type=${EX_SLOT_TYPE[ex_found]} database=${EX_SLOT_DB[ex_found]} plugin=${EX_SLOT_PLUGIN[ex_found]} temporary=${EX_SLOT_TEMP[ex_found]}; plan type=${SLOT_TYPE[slot_i]} database=${SLOT_DB[slot_i]} plugin=${SLOT_PLUGIN[slot_i]})"
        fi
        SLOT_ACTION[slot_i]=skip
    else
        SLOT_ACTION[slot_i]=create
    fi
    slot_i=$((slot_i + 1))
done

# --- Preflight all subscriptions before any mutation ------------------------

sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    sdb=${SUB_DB[sub_i]}
    sname=${SUB_NAME[sub_i]}
    sowner=${SUB_OWNER[sub_i]}
    if ! psql_run_sql postgres "SELECT 1 FROM pg_database WHERE datname = '${sdb}'"; then
        die "failed to check target database '$sdb' for subscription '$sname': $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
    fi
    case "$PSQL_OUT" in
        *1*) ;;
        *) die "target database '$sdb' does not exist for subscription '$sname'" ;;
    esac
    if ! psql_run_sql postgres "SELECT 1 FROM pg_roles WHERE rolname = '${sowner}'"; then
        die "failed to check target owner role '$sowner' for subscription '$sname': $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
    fi
    case "$PSQL_OUT" in
        *1*) ;;
        *) die "target owner role '$sowner' does not exist for subscription '$sdb.$sname'" ;;
    esac
    sub_query="SELECT subname || '|' || pg_get_userbyid(subowner) || '|' || subenabled::text || '|' || coalesce(subslotname, '') || '|' || array_to_string(ARRAY(SELECT unnest(subpublications) ORDER BY 1), ',') || '|' || subbinary::text || '|' || substream::text FROM pg_subscription s WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.subname = '${sname}'"
    if ! psql_run_sql "$sdb" "$sub_query"; then
        die "failed to inspect existing subscription '$sdb.$sname': $(redact_text "$(printf '%s' "$PSQL_OUT" | tr '\n' ' ' | sed 's/[[:space:]]*$//')")"
    fi
    sub_existing=$(printf '%s' "$PSQL_OUT" | tr -d '\r' | sed '/^[[:space:]]*$/d')
    if [ -z "$sub_existing" ]; then
        SUB_ACTION[sub_i]=create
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
        [ "$ex_enabled_norm" = "${SUB_ENABLED[sub_i]}" ] || mismatch="${mismatch} enabled"
        [ "$ex_slot" = "${SUB_SLOTNAME[sub_i]}" ] || mismatch="${mismatch} slotname"
        [ "$ex_pubs_norm" = "${SUB_PUBS_CANON[sub_i]}" ] || mismatch="${mismatch} publications"
        [ "$ex_binary_norm" = "${SUB_BINARY[sub_i]}" ] || mismatch="${mismatch} binary"
        [ "$ex_stream_norm" = "${SUB_STREAM[sub_i]}" ] || mismatch="${mismatch} stream"
        if [ -n "$mismatch" ]; then
            die "existing target subscription '$sdb.$sname' mismatches plan attributes:$mismatch"
        fi
        SUB_ACTION[sub_i]=skip
    fi
    sub_i=$((sub_i + 1))
done

# --- Apply slots first ------------------------------------------------------

slot_i=0
while [ "$slot_i" -lt "$SLOT_COUNT" ]; do
    sname=${SLOT_NAME[slot_i]}
    if [ "${SLOT_ACTION[slot_i]}" = "skip" ]; then
        SLOT_SKIPPED=$((SLOT_SKIPPED + 1))
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
        info "skipped slot name=$sname (already exists with compatible type/database/plugin)"
    else
        sql=$(slot_create_sql "$slot_i")
        db=postgres
        if [ "${SLOT_TYPE[slot_i]}" = "logical" ]; then
            db=${SLOT_DB[slot_i]}
        fi
        psql_exec_fail "create replication slot '$sname'" "$db" "$sql"
        SLOT_APPLIED=$((SLOT_APPLIED + 1))
        APPLIED_COUNT=$((APPLIED_COUNT + 1))
        info "applied slot name=$sname type=${SLOT_TYPE[slot_i]} database=${SLOT_DB[slot_i]} plugin=${SLOT_PLUGIN[slot_i]}"
    fi
    slot_i=$((slot_i + 1))
done

# --- Apply subscriptions ----------------------------------------------------

sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    sdb=${SUB_DB[sub_i]}
    sname=${SUB_NAME[sub_i]}
    if [ "${SUB_ACTION[sub_i]}" = "skip" ]; then
        SUB_SKIPPED=$((SUB_SKIPPED + 1))
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
        info "skipped subscription database=$sdb name=$sname (already matches plan attributes)"
    else
        key="${sdb}.${sname}"
        conninfo=$(conninfo_value_for "$key") || die "missing conninfo entry for subscription '$key'"
        # Actual conninfo-containing SQL is passed to psql via stdin only,
        # one statement per psql invocation (CREATE SUBSCRIPTION cannot share
        # a multi-statement implicit transaction with ALTER SUBSCRIPTION).
        sql=$(build_subscription_create_sql "$sub_i" "$conninfo")
        psql_exec_fail "create subscription '$sdb.$sname'" "$sdb" "$sql"
        owner_sql=$(build_subscription_owner_sql "$sub_i")
        psql_exec_fail "set owner for subscription '$sdb.$sname'" "$sdb" "$owner_sql"
        SUB_APPLIED=$((SUB_APPLIED + 1))
        APPLIED_COUNT=$((APPLIED_COUNT + 1))
        info "applied subscription database=$sdb name=$sname owner=${SUB_OWNER[sub_i]} slotname=${SUB_SLOTNAME[sub_i]} publications=${SUB_PUBS[sub_i]} enabled=${SUB_ENABLED[sub_i]} binary=${SUB_BINARY[sub_i]} stream=${SUB_STREAM[sub_i]}"
    fi
    if [ "$WAIT_SYNC_TIMEOUT" -gt 0 ]; then
        wait_for_subscription_sync "$sub_i"
    fi
    sub_i=$((sub_i + 1))
done

if [ -n "$REPORT_JSON" ]; then
    if ! write_report_file PASS; then
        die "failed to write --report-json report: $REPORT_JSON"
    fi
fi
REPORT_READY=0
sync_synced=0 sync_disabled=0 sync_waited_total=0
sub_i=0
while [ "$sub_i" -lt "$SUB_COUNT" ]; do
    case "${SYNC_STATUS[sub_i]:-unknown}" in
        synced) sync_synced=$((sync_synced + 1)) ;;
        disabled) sync_disabled=$((sync_disabled + 1)) ;;
    esac
    w=${SYNC_WAITED_MS[sub_i]:-0}
    [[ "$w" =~ ^[0-9]+$ ]] || w=0
    sync_waited_total=$((sync_waited_total + w))
    sub_i=$((sub_i + 1))
done
info "APPLY_REPLICATION_PLAN_OK plan=$PLAN_PATH_ABS slots_planned=$SLOT_COUNT slots_applied=$SLOT_APPLIED slots_skipped=$SLOT_SKIPPED subscriptions_planned=$SUB_COUNT subscriptions_applied=$SUB_APPLIED subscriptions_skipped=$SUB_SKIPPED wait_sync_timeout=$WAIT_SYNC_TIMEOUT sync_synced=$sync_synced sync_disabled=$sync_disabled sync_waited_ms_total=$sync_waited_total report=${REPORT_JSON:-none}"
exit 0
