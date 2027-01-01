#!/usr/bin/env bash
# Repo-only W265 live single-node systemd deployment/acceptance drill.
#
# Runs INSIDE a disposable Linux container or throwaway VM booted with real
# systemd PID 1 (as root), using a pgrust release tarball and separate official
# PostgreSQL 18 tools. It installs the tarball payload under /opt/pgrust as the
# operations runbook describes, creates the postgres account/dirs, initializes
# PGDATA, installs deploy/systemd/pgrust.service + env example, starts pgrust
# through systemd, runs the offline and online read-only preflight, creates
# heap + pgrcolumnar tables, takes an official PostgreSQL 18 logical backup +
# restore drill, and measures systemd crash-restart and stop/start RTO. It
# writes logs and a JSON report.
#
# This is NOT an installer for real hosts and is NOT shipped in release
# tarballs. It refuses non-systemd hosts and, unless --allow-non-container is
# given, requires a Docker container marker (/.dockerenv). It only removes the
# fixed /opt/pgrust install path when --replace-install is explicitly passed.
#
# Exit codes: 0 all steps passed (or --plan/--help), 1 drill failure,
#             2 usage/precondition error.
#
# Limits: disposable container/VM only; small fixture, not scale/soak; the
# online preflight intentionally runs without --strict while the server is
# running because data_dir.running (postmaster.pid) is an expected WARN;
# restore_drill.sh restores the logical backup into disposable native
# PostgreSQL 18 (the supported backup path), not into pgrust; no PITR, WAL
# archiving, power-loss/fsync, active workload soak, HA/fencing, signing/
# hosted CI, or production SLA proof. pgrust remains v0.4-beta,
# production_supported=false.

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")

TARBALL=""
PG_BIN="/usr/lib/postgresql/18/bin"
PREFLIGHT_SCRIPT=""
WORK_DIR="/var/tmp/pgrust-single-node-drill"
REPORT_FILE=""
APP_DB="appdb"
REPLACE_INSTALL=0
ALLOW_NON_CONTAINER=0
PLAN=0

LOCAL_HOST="/run/pgrust"
LOCAL_PORT="5432"
LOCAL_USER="postgres"
EXPECTED_PGRUST_ITEMS=42
EXPECTED_COL_ITEMS=1000

usage() {
    cat <<'EOF'
Usage: single_node_systemd_drill.sh --tarball FILE [options]

Repo-only live single-node deployment/acceptance drill for pgrust v0.4-beta.
Must run as root inside a disposable Linux systemd-PID1 container (or VM with
--allow-non-container). Installs the release tarball to /opt/pgrust, creates
the postgres user/dirs, runs initdb, installs deploy/systemd/pgrust.service and
pgrust.env.example, starts the unit via systemd, runs offline+online preflight,
creates heap+pgrcolumnar tables, takes an official PostgreSQL 18 logical
backup, runs restore_drill.sh against native PG18, and measures
crash-restart/stop/start RTO. Writes logs and a JSON report.

Options:
  --tarball FILE           pgrust release tarball (required; regular non-symlink
                           file containing bin/, deploy/, scripts/, docs/).
  --pg-bin DIR             Official PostgreSQL 18 bin dir (default:
                           /usr/lib/postgresql/18/bin). Must provide psql,
                           pg_dump, pg_restore, initdb, postgres, pg_ctl,
                           pg_basebackup, pg_verifybackup, pg_waldump.
  --preflight-script FILE  Optional single_node_preflight.sh to overlay into
                           /opt/pgrust/scripts/ops/ (default: use the tarball's
                           bundled copy). Useful when validating an updated
                           preflight against an older W264 tarball payload.
  --work-dir DIR           Fresh output dir for logs, preflight JSON, backup and
                           report (default: /var/tmp/pgrust-single-node-drill).
                           Must not already contain a previous drill.
  --report FILE            JSON report path (default: <work-dir>/report.json).
  --app-db NAME            Application database name (default: appdb; simple
                           identifier [A-Za-z_][A-Za-z0-9_]*, not a built-in).
  --replace-install        Allow removing an existing /opt/pgrust before
                           extracting the tarball (disposable container only).
  --allow-non-container    Allow running outside Docker (requires explicit
                           opt-in; the host must still be a disposable VM).
  --plan                   Print the planned steps and exit 0 without touching
                           the host or requiring root/systemd.
  -h, --help               Show this help and exit 0.

Preconditions for a real run: root, Linux, PID 1 = systemd,
`systemctl is-system-running` usable, /.dockerenv present unless
--allow-non-container. Exit codes: 0 all steps passed, 1 drill failure,
2 usage/precondition error.

Limits: pgrust remains v0.4-beta with production_supported=false. This drill
uses a disposable container/VM and a small fixture; it does not prove backup/
restore/PITR RTO/RPO beyond the native PG18 logical restore, power-loss/fsync,
active workload soak, HA/fencing, signing, hosted CI, or production readiness.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --tarball)
            need_value "$1" "$#"
            TARBALL=$2
            shift 2
            ;;
        --tarball=*)
            TARBALL=${1#*=}
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
            shift
            ;;
        --preflight-script)
            need_value "$1" "$#"
            PREFLIGHT_SCRIPT=$2
            shift 2
            ;;
        --preflight-script=*)
            PREFLIGHT_SCRIPT=${1#*=}
            shift
            ;;
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
            shift
            ;;
        --report)
            need_value "$1" "$#"
            REPORT_FILE=$2
            shift 2
            ;;
        --report=*)
            REPORT_FILE=${1#*=}
            shift
            ;;
        --app-db)
            need_value "$1" "$#"
            APP_DB=$2
            shift 2
            ;;
        --app-db=*)
            APP_DB=${1#*=}
            shift
            ;;
        --replace-install)
            REPLACE_INSTALL=1
            shift
            ;;
        --allow-non-container)
            ALLOW_NON_CONTAINER=1
            shift
            ;;
        --plan)
            PLAN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

[ -n "$TARBALL" ] || usage_error "--tarball is required"
[ -n "$PG_BIN" ] || usage_error "--pg-bin must not be empty"
[ -n "$WORK_DIR" ] || usage_error "--work-dir must not be empty"
[ -n "$APP_DB" ] || usage_error "--app-db must not be empty"
case "$APP_DB" in
    *[!A-Za-z0-9_]*|[0-9]*)
        usage_error "--app-db must be a simple SQL identifier [A-Za-z_][A-Za-z0-9_]*"
        ;;
esac
case "$APP_DB" in
    postgres|template0|template1)
        usage_error "--app-db must not be a built-in database name: $APP_DB"
        ;;
esac
if [ -z "$REPORT_FILE" ]; then
    REPORT_FILE="$WORK_DIR/report.json"
fi

if [ "$PLAN" -eq 1 ]; then
    cat <<EOF
$SCRIPT_NAME plan (no host changes, no Docker/root/systemd required):
  0. verify root/Linux/systemd PID1 + disposable container marker, tarball,
     official PostgreSQL 18 tools, and create a fresh $WORK_DIR
  1. extract $TARBALL into /opt/pgrust (replace-install=$REPLACE_INSTALL),
     overlay preflight script: ${PREFLIGHT_SCRIPT:-<tarball bundled copy>}
  2. create postgres user/dirs, initdb UTF8/no-locale/checksums PGDATA
     /var/lib/pgrust, install pgrust.service + /etc/pgrust/pgrust.env and
     backup env metadata (ephemeral secret files, never logged)
  3. run offline preflight --strict --json (before starting the server)
  4. systemctl daemon-reload + enable + start pgrust, wait for local SQL,
     verify unit properties/kernel limits, run online preflight --online --json
  5. create database $APP_DB with heap public.items ($EXPECTED_PGRUST_ITEMS rows)
     and pgrcolumnar public.col_items ($EXPECTED_COL_ITEMS rows)
  6. official PG18 backup_logical.sh (checksum/meta/mode checks) and
     restore_drill.sh on native PG18 ($EXPECTED_PGRUST_ITEMS/$EXPECTED_COL_ITEMS rows)
  7. systemctl reload, insert one post-backup row, kill -9 MainPID and measure
     Restart=on-failure RTO/data persistence, then stop/start RTO
  8. final integrity/row checks + stop pgrust + write JSON report
EOF
    exit 0
fi

# --- Input validation (no host mutations) ------------------------------------

if [ -L "$TARBALL" ] || [ ! -f "$TARBALL" ] || [ ! -r "$TARBALL" ]; then
    usage_error "--tarball must be a readable regular non-symlink file: $TARBALL"
fi
if [ -L "$PG_BIN" ] || [ ! -d "$PG_BIN" ]; then
    usage_error "--pg-bin is not a directory: $PG_BIN"
fi
for tool in psql pg_dump pg_restore initdb postgres pg_ctl pg_basebackup pg_verifybackup pg_waldump; do
    if [ ! -x "$PG_BIN/$tool" ]; then
        usage_error "required official PostgreSQL 18 tool missing or not executable: $PG_BIN/$tool"
    fi
done
if [ -n "$PREFLIGHT_SCRIPT" ]; then
    if [ -L "$PREFLIGHT_SCRIPT" ] || [ ! -f "$PREFLIGHT_SCRIPT" ] || [ ! -r "$PREFLIGHT_SCRIPT" ]; then
        usage_error "--preflight-script must be a readable regular non-symlink file: $PREFLIGHT_SCRIPT"
    fi
fi

# --- Environment preconditions ----------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
    usage_error "must run as root"
fi
if [ "$(uname -s)" != "Linux" ]; then
    usage_error "must run on Linux (real systemd PID 1)"
fi
if [ ! -f /.dockerenv ] && [ "$ALLOW_NON_CONTAINER" -ne 1 ]; then
    usage_error "refusing outside a Docker container without --allow-non-container"
fi
if [ "$(cat /proc/1/comm 2>/dev/null || true)" != "systemd" ]; then
    usage_error "PID 1 is not systemd; this drill requires real systemd PID 1"
fi
for tool in tar sha256sum stat runuser systemctl journalctl sed awk grep find head mktemp install base64 chown chmod; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        usage_error "required host tool missing: $tool"
    fi
done

# --- Fresh output dir / report ------------------------------------------------

if [ -e "$WORK_DIR" ] || [ -L "$WORK_DIR" ]; then
    if [ -L "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        usage_error "--work-dir must be a non-symlink directory path: $WORK_DIR"
    fi
    if [ -e "$WORK_DIR/logs" ] || [ -e "$WORK_DIR/backup" ] || [ -e "$WORK_DIR/drill.log" ] || [ -e "$WORK_DIR/report.json" ]; then
        usage_error "--work-dir already contains a previous drill; use a fresh --work-dir: $WORK_DIR"
    fi
fi
if [ -e "$REPORT_FILE" ] || [ -L "$REPORT_FILE" ]; then
    usage_error "--report already exists; use a fresh --report path: $REPORT_FILE"
fi
mkdir -p "$WORK_DIR/logs" "$WORK_DIR/backup"
chmod 0755 "$WORK_DIR" "$WORK_DIR/logs"
WORK_DIR=$(cd -- "$WORK_DIR" && pwd -P)
REPORT_DIR=$(dirname -- "$REPORT_FILE")
mkdir -p "$REPORT_DIR"
REPORT_FILE="$(cd -- "$REPORT_DIR" && pwd -P)/$(basename -- "$REPORT_FILE")"
LOG_FILE="$WORK_DIR/drill.log"
: > "$LOG_FILE"

STEP_COUNT=0
PASS_COUNT=0
FAIL_COUNT=0
STEP_IDS=()
STEP_STATUSES=()
STEP_DETAILS=()
FINALIZED=0
REPORT_WRITTEN=0

STARTED_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ENV_UNAME=$(uname -a)
ENV_PID1=$(cat /proc/1/comm 2>/dev/null || true)
ENV_SYSTEMD=""
ENV_OS=""

PAYLOAD_TARBALL_SHA256=""
PAYLOAD_TARBALL_BYTES=""
PAYLOAD_PGRUST_VERSION=""
PAYLOAD_PG_VERSION=""
PREFLIGHT_PATH=""
PREFLIGHT_OFFLINE_PASS=""
PREFLIGHT_OFFLINE_WARN=""
PREFLIGHT_OFFLINE_FAIL=""
PREFLIGHT_ONLINE_PASS=""
PREFLIGHT_ONLINE_WARN=""
PREFLIGHT_ONLINE_FAIL=""
PREFLIGHT_ONLINE_CHECKS_TOTAL=""
PREFLIGHT_ONLINE_CHECKS_PASS=""
PREFLIGHT_ONLINE_UNEXPECTED_WARN=""
MAINPID_START=""
START_TO_READY_MS=""
LIVE_VERSION=""
LIVE_SERVER_VERSION=""
LIVE_SERVER_VERSION_NUM=""
LIVE_SERVER_ENCODING=""
LIVE_DATA_CHECKSUMS=""
LIVE_IO_METHOD=""
LIVE_MAX_STACK_DEPTH=""
LIVE_IN_RECOVERY=""
LIVE_HA_LEASE=""
LIVE_ITEMS_BEFORE=""
LIVE_COL_ITEMS=""
BACKUP_FILE=""
BACKUP_BYTES=""
BACKUP_SHA256=""
BACKUP_MODE=""
BACKUP_MS=""
BACKUP_COMPLETED_MS=""
RESTORE_MS=""
RESTORE_OK_LINE=""
POST_BACKUP_ROWS=""
BACKUP_AGE_AT_CRASH_MS=""
CRASH_OLD_MAINPID=""
CRASH_NEW_MAINPID=""
CRASH_NRESTARTS=""
CRASH_RTO_MS=""
ITEMS_AFTER_CRASH=""
STOP_TO_INACTIVE_MS=""
RESTART_TO_READY_MS=""
FINAL_MAINPID=""
FINAL_STOP_MS=""
PG_CHECKSUMS_OUTPUT=""

note() {
    printf '%s\n' "$*" | tee -a "$LOG_FILE"
}

record() {
    local id=$1
    local status=$2
    local detail=$3
    STEP_IDS[STEP_COUNT]=$id
    STEP_STATUSES[STEP_COUNT]=$status
    STEP_DETAILS[STEP_COUNT]=$detail
    STEP_COUNT=$((STEP_COUNT + 1))
    case "$status" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    esac
    note "[$status] $id: $detail"
}

json_escape() {
    local s=$1
    s=$(printf '%s' "$s" | tr '\n\r\t' '   ' | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    printf '%s' "$s"
}

now_ms() {
    date +%s%3N
}

first_line() {
    local s=$1
    s=${s%%$'\n'*}
    s=${s%$'\r'}
    printf '%s' "$s"
}

finalize() {
    if [ "$REPORT_WRITTEN" -eq 1 ]; then
        return 0
    fi
    REPORT_WRITTEN=1
    local overall="PASS"
    local tmp
    local report_dir
    if [ "$FAIL_COUNT" -gt 0 ]; then
        overall="FAIL"
    fi
    report_dir=$(dirname -- "$REPORT_FILE")
    mkdir -p "$report_dir"
    tmp="$REPORT_FILE.tmp.$$"
    {
        printf '{\n'
        printf '  "tool": "%s",\n' "$(json_escape "$SCRIPT_NAME")"
        printf '  "schema": "pgrust-single-node-systemd-drill-v1",\n'
        printf '  "generated_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "summary": {"pass": %s, "fail": %s, "result": "%s"},\n' \
            "$PASS_COUNT" "$FAIL_COUNT" "$overall"
        printf '  "metadata": {\n'
        printf '    "tarball": "%s",\n' "$(json_escape "$TARBALL")"
        printf '    "pg_bin": "%s",\n' "$(json_escape "$PG_BIN")"
        printf '    "preflight_script_overlay": "%s",\n' "$(json_escape "$PREFLIGHT_SCRIPT")"
        printf '    "installed_preflight": "%s",\n' "$(json_escape "$PREFLIGHT_PATH")"
        printf '    "work_dir": "%s",\n' "$(json_escape "$WORK_DIR")"
        printf '    "report": "%s",\n' "$(json_escape "$REPORT_FILE")"
        printf '    "app_db": "%s",\n' "$(json_escape "$APP_DB")"
        printf '    "local_host": "%s",\n' "$(json_escape "$LOCAL_HOST")"
        printf '    "local_port": "%s",\n' "$(json_escape "$LOCAL_PORT")"
        printf '    "started_at_utc": "%s",\n' "$(json_escape "$STARTED_UTC")"
        printf '    "finished_at_utc": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '    "uname": "%s",\n' "$(json_escape "$ENV_UNAME")"
        printf '    "pid1": "%s",\n' "$(json_escape "$ENV_PID1")"
        printf '    "systemd_version": "%s",\n' "$(json_escape "$ENV_SYSTEMD")"
        printf '    "os_pretty_name": "%s"\n' "$(json_escape "$ENV_OS")"
        printf '  },\n'
        printf '  "metrics": {\n'
        printf '    "tarball_sha256": "%s",\n' "$(json_escape "$PAYLOAD_TARBALL_SHA256")"
        printf '    "tarball_bytes": "%s",\n' "$(json_escape "$PAYLOAD_TARBALL_BYTES")"
        printf '    "pgrust_version": "%s",\n' "$(json_escape "$PAYLOAD_PGRUST_VERSION")"
        printf '    "pg_tools_version": "%s",\n' "$(json_escape "$PAYLOAD_PG_VERSION")"
        printf '    "preflight_offline_pass": "%s",\n' "$(json_escape "$PREFLIGHT_OFFLINE_PASS")"
        printf '    "preflight_offline_warn": "%s",\n' "$(json_escape "$PREFLIGHT_OFFLINE_WARN")"
        printf '    "preflight_offline_fail": "%s",\n' "$(json_escape "$PREFLIGHT_OFFLINE_FAIL")"
        printf '    "preflight_online_pass": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_PASS")"
        printf '    "preflight_online_warn": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_WARN")"
        printf '    "preflight_online_fail": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_FAIL")"
        printf '    "preflight_online_checks_total": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_CHECKS_TOTAL")"
        printf '    "preflight_online_checks_pass": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_CHECKS_PASS")"
        printf '    "preflight_online_unexpected_warn": "%s",\n' "$(json_escape "$PREFLIGHT_ONLINE_UNEXPECTED_WARN")"
        printf '    "start_mainpid": "%s",\n' "$(json_escape "$MAINPID_START")"
        printf '    "start_to_ready_ms": "%s",\n' "$(json_escape "$START_TO_READY_MS")"
        printf '    "live_version": "%s",\n' "$(json_escape "$LIVE_VERSION")"
        printf '    "live_server_version": "%s",\n' "$(json_escape "$LIVE_SERVER_VERSION")"
        printf '    "live_server_version_num": "%s",\n' "$(json_escape "$LIVE_SERVER_VERSION_NUM")"
        printf '    "live_server_encoding": "%s",\n' "$(json_escape "$LIVE_SERVER_ENCODING")"
        printf '    "live_data_checksums": "%s",\n' "$(json_escape "$LIVE_DATA_CHECKSUMS")"
        printf '    "live_io_method": "%s",\n' "$(json_escape "$LIVE_IO_METHOD")"
        printf '    "live_max_stack_depth": "%s",\n' "$(json_escape "$LIVE_MAX_STACK_DEPTH")"
        printf '    "live_in_recovery": "%s",\n' "$(json_escape "$LIVE_IN_RECOVERY")"
        printf '    "live_ha_lease_file": "%s",\n' "$(json_escape "$LIVE_HA_LEASE")"
        printf '    "items_rows_at_backup": "%s",\n' "$(json_escape "$LIVE_ITEMS_BEFORE")"
        printf '    "col_items_rows": "%s",\n' "$(json_escape "$LIVE_COL_ITEMS")"
        printf '    "backup_file": "%s",\n' "$(json_escape "$BACKUP_FILE")"
        printf '    "backup_bytes": "%s",\n' "$(json_escape "$BACKUP_BYTES")"
        printf '    "backup_sha256": "%s",\n' "$(json_escape "$BACKUP_SHA256")"
        printf '    "backup_mode": "%s",\n' "$(json_escape "$BACKUP_MODE")"
        printf '    "backup_ms": "%s",\n' "$(json_escape "$BACKUP_MS")"
        printf '    "backup_completed_epoch_ms": "%s",\n' "$(json_escape "$BACKUP_COMPLETED_MS")"
        printf '    "restore_ms": "%s",\n' "$(json_escape "$RESTORE_MS")"
        printf '    "restore_ok_line": "%s",\n' "$(json_escape "$RESTORE_OK_LINE")"
        printf '    "post_backup_rows": "%s",\n' "$(json_escape "$POST_BACKUP_ROWS")"
        printf '    "backup_age_at_crash_ms": "%s",\n' "$(json_escape "$BACKUP_AGE_AT_CRASH_MS")"
        printf '    "crash_old_mainpid": "%s",\n' "$(json_escape "$CRASH_OLD_MAINPID")"
        printf '    "crash_new_mainpid": "%s",\n' "$(json_escape "$CRASH_NEW_MAINPID")"
        printf '    "crash_nrestarts": "%s",\n' "$(json_escape "$CRASH_NRESTARTS")"
        printf '    "crash_rto_ms": "%s",\n' "$(json_escape "$CRASH_RTO_MS")"
        printf '    "items_after_crash": "%s",\n' "$(json_escape "$ITEMS_AFTER_CRASH")"
        printf '    "stop_to_inactive_ms": "%s",\n' "$(json_escape "$STOP_TO_INACTIVE_MS")"
        printf '    "restart_to_ready_ms": "%s",\n' "$(json_escape "$RESTART_TO_READY_MS")"
        printf '    "final_mainpid": "%s",\n' "$(json_escape "$FINAL_MAINPID")"
        printf '    "final_stop_ms": "%s",\n' "$(json_escape "$FINAL_STOP_MS")"
        printf '    "pg_checksums_output": "%s"\n' "$(json_escape "$PG_CHECKSUMS_OUTPUT")"
        printf '  },\n'
        printf '  "steps": [\n'
        local i comma
        i=0
        while [ "$i" -lt "$STEP_COUNT" ]; do
            comma=","
            if [ "$i" -eq $((STEP_COUNT - 1)) ]; then
                comma=""
            fi
            printf '    {"id": "%s", "status": "%s", "detail": "%s"}%s\n' \
                "$(json_escape "${STEP_IDS[$i]}")" \
                "$(json_escape "${STEP_STATUSES[$i]}")" \
                "$(json_escape "${STEP_DETAILS[$i]}")" \
                "$comma"
            i=$((i + 1))
        done
        printf '  ]\n}\n'
    } > "$tmp"
    mv "$tmp" "$REPORT_FILE"
    chmod 0644 "$REPORT_FILE"
    note "WROTE_REPORT $REPORT_FILE"
    if [ "$FAIL_COUNT" -eq 0 ]; then
        note "SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS pass=$PASS_COUNT fail=0 report=$REPORT_FILE"
    else
        note "SINGLE_NODE_SYSTEMD_DRILL_RESULT=FAIL pass=$PASS_COUNT fail=$FAIL_COUNT report=$REPORT_FILE"
    fi
}

abort_step() {
    record "$1" FAIL "$2"
    FINALIZED=1
    finalize
    exit 1
}

# Invoked through `trap on_exit EXIT`; ShellCheck >= 0.10 flags the
# trap-only handler as unused (SC2329).
# shellcheck disable=SC2329
on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$FINALIZED" -eq 0 ]; then
        if [ "$rc" -ne 0 ]; then
            record "drill.aborted" FAIL "unexpected exit rc=$rc before drill completion"
        fi
        FINALIZED=1
        finalize
    fi
    exit "$rc"
}
trap on_exit EXIT

psql_as_postgres() {
    local db=$1
    shift
    runuser -u postgres -- env \
        PGHOST="$LOCAL_HOST" PGPORT="$LOCAL_PORT" PGUSER="$LOCAL_USER" \
        PGCONNECT_TIMEOUT=3 \
        "$PG_BIN/psql" -X -w -A -t -F '|' -v ON_ERROR_STOP=1 -d "$db" "$@"
}

psql_ready() {
    psql_as_postgres postgres -c "SELECT 1" >/dev/null 2>&1
}

wait_ready() {
    local timeout=$1
    local deadline
    deadline=$(( $(date +%s) + timeout ))
    while [ "$(date +%s)" -le "$deadline" ]; do
        if systemctl is-active --quiet pgrust && psql_ready; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

parse_preflight_summary() {
    local file=$1
    sed -n 's/.*"summary": {"pass": \([0-9][0-9]*\), "warn": \([0-9][0-9]*\), "fail": \([0-9][0-9]*\), "result": "\([A-Z][A-Z]*\)".*/\1 \2 \3 \4/p' "$file" | head -n 1
}

preflight_fail_detail() {
    local file=$1
    local errfile=$2
    local fails=""
    local line=""
    fails=$(grep '^    {"id": .*"status": "FAIL"' "$file" 2>/dev/null | head -n 2 | tr '\n' ';' || true)
    if [ -n "$fails" ]; then
        printf '%s' "$fails"
        return 0
    fi
    line=$(tail -n 1 "$errfile" 2>/dev/null || true)
    printf '%s' "$(first_line "$line")"
}

unit_val() {
    local file=$1
    local key=$2
    sed -n "s/^${key}=//p" "$file" | head -n 1
}

# --- 0. Environment -----------------------------------------------------------

note "== single_node_systemd_drill start: $STARTED_UTC =="
ENV_SYSTEMD=$(systemctl --version 2>/dev/null | head -n 1 || true)
ENV_OS=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n 1 | tr -d '"' || true)
{
    printf 'uname: %s\n' "$ENV_UNAME"
    printf 'pid1: %s\n' "$ENV_PID1"
    printf 'systemd: %s\n' "$ENV_SYSTEMD"
    printf 'os: %s\n' "$ENV_OS"
    printf 'init-system: '
    systemctl is-system-running 2>&1 || true
    printf 'id postgres: '
    id postgres 2>&1 || true
    printf 'psql: '
    "$PG_BIN/psql" --version 2>&1 || true
    printf 'postgres: '
    "$PG_BIN/postgres" --version 2>&1 || true
    printf 'docker-marker: '
    if [ -f /.dockerenv ]; then echo present; else echo absent; fi
} > "$WORK_DIR/environment.txt" 2>&1
cat "$WORK_DIR/environment.txt" >> "$LOG_FILE"

SYSTEM_STATE=$(systemctl is-system-running 2>/dev/null || true)
case "$SYSTEM_STATE" in
    running|degraded) ;;
    *)
        abort_step "precondition.systemd" "systemctl is-system-running returned '$SYSTEM_STATE'"
        ;;
esac
PAYLOAD_TARBALL_SHA256=$(sha256sum "$TARBALL" | awk '{print $1}')
PAYLOAD_TARBALL_BYTES=$(stat -c '%s' "$TARBALL")
PAYLOAD_PG_VERSION=$("$PG_BIN/postgres" --version 2>&1 | head -n 1)
case "$PAYLOAD_PG_VERSION" in
    *PostgreSQL*18*) ;;
    *) abort_step "precondition.pg_tools" "official PostgreSQL 18 tools missing/wrong: $PAYLOAD_PG_VERSION" ;;
esac
record "precondition.environment" PASS "Linux/systemd PID1; systemd=$ENV_SYSTEMD; tarball $PAYLOAD_TARBALL_BYTES bytes sha256 $PAYLOAD_TARBALL_SHA256; official tools: $PAYLOAD_PG_VERSION"

# --- 1. Extract release tarball into /opt/pgrust ------------------------------

EXTRACT_TMP=$(mktemp -d "$WORK_DIR/extract.XXXXXX")
if ! tar -xzf "$TARBALL" -C "$EXTRACT_TMP" > "$WORK_DIR/logs/extract.log" 2>&1; then
    abort_step "install.extract" "tar -xzf failed: $(first_line "$(tail -n 3 "$WORK_DIR/logs/extract.log")")"
fi
TOP_DIRS=$(find "$EXTRACT_TMP" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
TOP_ENTRIES=$(find "$EXTRACT_TMP" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
if [ "$TOP_DIRS" != "1" ] || [ "$TOP_ENTRIES" != "1" ]; then
    abort_step "install.extract" "tarball must contain exactly one top-level directory (dirs=$TOP_DIRS entries=$TOP_ENTRIES)"
fi
TOP_DIR=$(find "$EXTRACT_TMP" -mindepth 1 -maxdepth 1 -type d | head -n 1)
for rel in bin/postgres bin/initdb deploy/systemd/pgrust.service scripts/ops/single_node_preflight.sh scripts/ops/backup_logical.sh scripts/ops/restore_drill.sh; do
    if [ ! -f "$TOP_DIR/$rel" ]; then
        abort_step "install.extract" "tarball payload missing $rel"
    fi
done
if [ -e /opt/pgrust ] || [ -L /opt/pgrust ]; then
    if [ "$REPLACE_INSTALL" -eq 1 ]; then
        rm -rf /opt/pgrust
    else
        abort_step "install.extract" "/opt/pgrust already exists (pass --replace-install in a disposable container)"
    fi
fi
mkdir -p /opt
if ! mv "$TOP_DIR" /opt/pgrust; then
    abort_step "install.extract" "could not move extracted tree to /opt/pgrust"
fi
rmdir "$EXTRACT_TMP"
chown -R root:root /opt/pgrust
chmod -R a+rX /opt/pgrust
PREFLIGHT_PATH=/opt/pgrust/scripts/ops/single_node_preflight.sh
if [ -n "$PREFLIGHT_SCRIPT" ]; then
    install -m 0755 "$PREFLIGHT_SCRIPT" "$PREFLIGHT_PATH"
fi
PAYLOAD_PGRUST_VERSION=$(/opt/pgrust/bin/postgres --version 2>&1 | head -n 1)
case "$PAYLOAD_PGRUST_VERSION" in
    *pgrust*PostgreSQL*) ;;
    *) abort_step "install.extract" "unexpected postgres --version: $PAYLOAD_PGRUST_VERSION" ;;
esac
if [ -f /opt/pgrust/BUILD_INFO.json ]; then
    cp /opt/pgrust/BUILD_INFO.json "$WORK_DIR/BUILD_INFO.json"
fi
record "install.extract" PASS "installed /opt/pgrust from single top-level dir; $PAYLOAD_PGRUST_VERSION; preflight=${PREFLIGHT_SCRIPT:-bundled}"

# --- 2. postgres user / directories / initdb ---------------------------------

if ! id postgres >/dev/null 2>&1; then
    if ! getent group postgres >/dev/null 2>&1; then
        groupadd --system postgres
    fi
    useradd --system --home-dir /var/lib/pgrust --shell /usr/sbin/nologin postgres
fi
POSTGRES_UID=$(id -u postgres)
if [ "$POSTGRES_UID" = "0" ]; then
    abort_step "install.user_dirs" "postgres account has uid 0"
fi
if [ -L /var/lib/pgrust ] || { [ -e /var/lib/pgrust ] && [ ! -d /var/lib/pgrust ]; }; then
    abort_step "install.user_dirs" "/var/lib/pgrust must be a non-symlink directory"
fi
if [ -d /var/lib/pgrust ] && [ -n "$(find /var/lib/pgrust -mindepth 1 -maxdepth 1 2>/dev/null | head -n 1)" ]; then
    abort_step "install.user_dirs" "/var/lib/pgrust exists and is non-empty (refusing to overwrite)"
fi
install -d -m 0700 -o postgres -g postgres /var/lib/pgrust
install -d -m 0750 -o postgres -g postgres /var/log/pgrust
install -d -m 0755 -o postgres -g postgres /run/pgrust
install -d -m 0755 /etc/pgrust
record "install.user_dirs" PASS "postgres uid=$POSTGRES_UID; /var/lib/pgrust 0700, /var/log/pgrust 0750, /run/pgrust 0755"

if ! runuser -u postgres -- env RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
    /bin/bash -c 'ulimit -s 65520 || exit 1; exec /opt/pgrust/bin/initdb -D /var/lib/pgrust --no-locale --encoding UTF8 -U postgres' \
    > "$WORK_DIR/logs/initdb.log" 2>&1; then
    abort_step "install.initdb" "initdb failed: $(first_line "$(tail -n 5 "$WORK_DIR/logs/initdb.log")")"
fi
if [ ! -f /var/lib/pgrust/PG_VERSION ] || [ "$(cat /var/lib/pgrust/PG_VERSION)" != "18" ]; then
    abort_step "install.initdb" "PG_VERSION missing or not 18"
fi
if [ ! -f /var/lib/pgrust/PGRUST_FORMAT ]; then
    abort_step "install.initdb" "PGRUST_FORMAT marker missing"
fi
if ! grep -qx 'pg_compat_version=18\.6' /var/lib/pgrust/PGRUST_FORMAT; then
    abort_step "install.initdb" "PGRUST_FORMAT missing pg_compat_version=18.6"
fi
INITDB_MODE=$(stat -c '%a %U:%G' /var/lib/pgrust)
record "install.initdb" PASS "initdb UTF8/no-locale/checksums; PG_VERSION=18; PGRUST_FORMAT pg_compat_version=18.6 present ($INITDB_MODE)"

# Install unit, env example, and ephemeral secret metadata (never logged).
install -m 0644 -o root -g root /opt/pgrust/deploy/systemd/pgrust.service /etc/systemd/system/pgrust.service
install -m 0640 -o root -g postgres /opt/pgrust/deploy/systemd/pgrust.env.example /etc/pgrust/pgrust.env
BE_TMP=$(mktemp "$WORK_DIR/backup-env.XXXXXX")
awk -v b="$PG_BIN" '
    BEGIN { done = 0 }
    /^PG_BIN=/ { print "PG_BIN=" b; done = 1; next }
    { print }
    END { if (!done) print "PG_BIN=" b }
' /opt/pgrust/deploy/backup/pgrust-backup.env.example > "$BE_TMP"
install -m 0640 -o root -g postgres "$BE_TMP" /etc/pgrust/backup.env
rm -f "$BE_TMP"
install -d -m 0700 -o postgres -g postgres /etc/pgrust-backup
for secret_name in pgpass backup-passphrase pitr-encrypted-passphrase; do
    secret_path="/etc/pgrust-backup/$secret_name"
    install -m 0600 -o postgres -g postgres /dev/null "$secret_path"
    head -c 32 /dev/urandom | base64 | tr -d '\n' > "$secret_path"
    printf '\n' >> "$secret_path"
    chown postgres:postgres "$secret_path"
    chmod 0600 "$secret_path"
done
if ! systemd-analyze verify /etc/systemd/system/pgrust.service > "$WORK_DIR/logs/systemd-analyze-verify.log" 2>&1; then
    abort_step "install.unit" "systemd-analyze verify failed: $(first_line "$(tail -n 5 "$WORK_DIR/logs/systemd-analyze-verify.log")")"
fi
record "install.unit" PASS "installed pgrust.service + /etc/pgrust/pgrust.env + backup.env; systemd-analyze verify OK; ephemeral 0600 secret metadata files (contents never logged)"

# --- 3. Offline preflight before start ---------------------------------------

if ! runuser -u postgres -- env TMPDIR=/var/tmp "$PREFLIGHT_PATH" \
    --pgrust-dir /opt/pgrust --pg-bin "$PG_BIN" --deploy-dir /opt/pgrust/deploy \
    --backup-env /etc/pgrust/backup.env --data-dir /var/lib/pgrust \
    --expected-owner postgres --strict --json \
    > "$WORK_DIR/preflight-offline.json" 2> "$WORK_DIR/preflight-offline.err"; then
    abort_step "preflight.offline" "offline preflight failed: $(preflight_fail_detail "$WORK_DIR/preflight-offline.json" "$WORK_DIR/preflight-offline.err")"
fi
OFFLINE_SUMMARY=$(parse_preflight_summary "$WORK_DIR/preflight-offline.json")
IFS=' ' read -r PREFLIGHT_OFFLINE_PASS PREFLIGHT_OFFLINE_WARN PREFLIGHT_OFFLINE_FAIL OFFLINE_RESULT <<EOF
$OFFLINE_SUMMARY
EOF
if [ "${PREFLIGHT_OFFLINE_FAIL:-x}" != "0" ] || [ "${PREFLIGHT_OFFLINE_WARN:-x}" != "0" ] || [ "${OFFLINE_RESULT:-x}" != "PASS" ]; then
    abort_step "preflight.offline" "offline preflight summary not strict PASS: '$OFFLINE_SUMMARY'"
fi
record "preflight.offline" PASS "offline preflight strict PASS: pass=$PREFLIGHT_OFFLINE_PASS warn=$PREFLIGHT_OFFLINE_WARN fail=$PREFLIGHT_OFFLINE_FAIL"

# --- 4. systemd start + unit properties + online preflight ------------------

systemctl daemon-reload
systemctl enable pgrust > "$WORK_DIR/logs/systemctl-enable.log" 2>&1
START_T0_MS=$(now_ms)
if ! systemctl start pgrust > "$WORK_DIR/logs/systemctl-start.log" 2>&1; then
    abort_step "systemd.start" "systemctl start failed: $(first_line "$(tail -n 5 "$WORK_DIR/logs/systemctl-start.log")")"
fi
if ! wait_ready 90; then
    systemctl status pgrust --no-pager > "$WORK_DIR/logs/systemd-status-failed.log" 2>&1 || true
    journalctl -u pgrust --no-pager -n 60 > "$WORK_DIR/logs/journal-failed.log" 2>&1 || true
    abort_step "systemd.start" "pgrust did not become SQL-ready within 90s"
fi
START_T1_MS=$(now_ms)
START_TO_READY_MS=$((START_T1_MS - START_T0_MS))
MAINPID_START=$(systemctl show -p MainPID --value pgrust)
if [ -z "$MAINPID_START" ] || [ "$MAINPID_START" = "0" ]; then
    abort_step "systemd.start" "MainPID is not set"
fi
record "systemd.start" PASS "pgrust active and SQL-ready in ${START_TO_READY_MS} ms; MainPID=$MAINPID_START"

systemctl show pgrust \
    -p MainPID,ActiveState,SubState,User,Group,LimitSTACK,LimitNOFILE,TasksMax,OOMScoreAdjust,Restart,RestartSec,StartLimitIntervalSec,StartLimitBurst,KillSignal,TimeoutStopSec,ProtectSystem,ProtectHome,PrivateTmp,NoNewPrivileges,MemoryDenyWriteExecute,StateDirectory,StateDirectoryMode,LogsDirectory,RuntimeDirectory,ExecMainStatus,NRestarts \
    > "$WORK_DIR/systemctl-show-running.txt"
{
    printf '== /proc/%s/limits ==\n' "$MAINPID_START"
    grep -E 'Max stack size|Max open files|Max core file size' "/proc/$MAINPID_START/limits" || true
    printf '== /proc/%s/status ==\n' "$MAINPID_START"
    grep -E '^(Uid|Gid|Umask|NoNewPrivs|Cap|Seccomp|Threads)' "/proc/$MAINPID_START/status" || true
    printf 'oom_score_adj=%s\n' "$(cat "/proc/$MAINPID_START/oom_score_adj" 2>/dev/null || echo unknown)"
    printf 'cgroup=%s\n' "$(head -n 1 "/proc/$MAINPID_START/cgroup" 2>/dev/null || echo unknown)"
} > "$WORK_DIR/mainpid-proc.txt" 2>&1

UNIT_ACTIVE=$(unit_val "$WORK_DIR/systemctl-show-running.txt" ActiveState)
UNIT_USER=$(unit_val "$WORK_DIR/systemctl-show-running.txt" User)
UNIT_RESTART=$(unit_val "$WORK_DIR/systemctl-show-running.txt" Restart)
UNIT_OOM=$(unit_val "$WORK_DIR/systemctl-show-running.txt" OOMScoreAdjust)
UNIT_STACK=$(unit_val "$WORK_DIR/systemctl-show-running.txt" LimitSTACK)
UNIT_NOFILE=$(unit_val "$WORK_DIR/systemctl-show-running.txt" LimitNOFILE)
UNIT_TASKS=$(unit_val "$WORK_DIR/systemctl-show-running.txt" TasksMax)
UNIT_MDE=$(unit_val "$WORK_DIR/systemctl-show-running.txt" MemoryDenyWriteExecute)
UNIT_PROTECT=$(unit_val "$WORK_DIR/systemctl-show-running.txt" ProtectSystem)
PROC_OOM=$(cat "/proc/$MAINPID_START/oom_score_adj" 2>/dev/null || echo unknown)
if [ "$UNIT_ACTIVE" = "active" ] && [ "$UNIT_USER" = "postgres" ] && \
    [ "$UNIT_RESTART" = "on-failure" ] && [ "$UNIT_OOM" = "-500" ] && \
    [ "$UNIT_STACK" = "67092480" ] && [ "$UNIT_NOFILE" = "131072" ] && \
    [ "$UNIT_TASKS" = "65536" ] && [ "$UNIT_MDE" = "no" ] && \
    [ "$UNIT_PROTECT" = "strict" ] && [ "$PROC_OOM" = "-500" ]; then
    record "systemd.unit_properties" PASS "ActiveState=active User=postgres Restart=on-failure OOMScoreAdjust=-500 LimitSTACK=$UNIT_STACK LimitNOFILE=$UNIT_NOFILE TasksMax=$UNIT_TASKS MemoryDenyWriteExecute=$UNIT_MDE ProtectSystem=$UNIT_PROTECT proc_oom_score_adj=$PROC_OOM"
else
    abort_step "systemd.unit_properties" "unit/proc property mismatch: active=$UNIT_ACTIVE user=$UNIT_USER restart=$UNIT_RESTART oom=$UNIT_OOM stack=$UNIT_STACK nofile=$UNIT_NOFILE tasks=$UNIT_TASKS mde=$UNIT_MDE protect=$UNIT_PROTECT proc_oom=$PROC_OOM"
fi

if ! runuser -u postgres -- env TMPDIR=/var/tmp "$PREFLIGHT_PATH" \
    --pgrust-dir /opt/pgrust --pg-bin "$PG_BIN" --deploy-dir /opt/pgrust/deploy \
    --backup-env /etc/pgrust/backup.env --data-dir /var/lib/pgrust \
    --expected-owner postgres --online --online-host "$LOCAL_HOST" --online-port "$LOCAL_PORT" \
    --online-user "$LOCAL_USER" --online-db postgres --json \
    > "$WORK_DIR/preflight-online.json" 2> "$WORK_DIR/preflight-online.err"; then
    abort_step "preflight.online" "online preflight failed: $(preflight_fail_detail "$WORK_DIR/preflight-online.json" "$WORK_DIR/preflight-online.err")"
fi
ONLINE_SUMMARY=$(parse_preflight_summary "$WORK_DIR/preflight-online.json")
IFS=' ' read -r PREFLIGHT_ONLINE_PASS PREFLIGHT_ONLINE_WARN PREFLIGHT_ONLINE_FAIL ONLINE_RESULT <<EOF
$ONLINE_SUMMARY
EOF
PREFLIGHT_ONLINE_CHECKS_TOTAL=$(grep -c '"id": "online\.' "$WORK_DIR/preflight-online.json" || true)
PREFLIGHT_ONLINE_CHECKS_PASS=$(grep '"id": "online\.' "$WORK_DIR/preflight-online.json" | grep -c '"status": "PASS"' || true)
PREFLIGHT_ONLINE_UNEXPECTED_WARN=$(grep -v '"id": "data_dir.running"' "$WORK_DIR/preflight-online.json" | grep -c '"status": "WARN"' || true)
if [ "${PREFLIGHT_ONLINE_FAIL:-x}" != "0" ] || [ "${ONLINE_RESULT:-x}" != "WARN" ] || \
    [ "${PREFLIGHT_ONLINE_CHECKS_TOTAL:-0}" != "9" ] || \
    [ "${PREFLIGHT_ONLINE_CHECKS_PASS:-0}" != "9" ] || [ "${PREFLIGHT_ONLINE_UNEXPECTED_WARN:-x}" != "0" ] || \
    ! grep -q '"id": "data_dir.running", "status": "WARN"' "$WORK_DIR/preflight-online.json"; then
    abort_step "preflight.online" "online preflight unexpected result: summary='$ONLINE_SUMMARY' online_checks=${PREFLIGHT_ONLINE_CHECKS_TOTAL:-0}/${PREFLIGHT_ONLINE_CHECKS_PASS:-0} pass unexpected_warn=${PREFLIGHT_ONLINE_UNEXPECTED_WARN:-?} (expected fail=0, result=WARN only from data_dir.running, 9 online PASS)"
fi
record "preflight.online" PASS "online preflight pass=$PREFLIGHT_ONLINE_PASS warn=$PREFLIGHT_ONLINE_WARN (only expected data_dir.running/postmaster.pid) fail=$PREFLIGHT_ONLINE_FAIL; online checks $PREFLIGHT_ONLINE_CHECKS_PASS/$PREFLIGHT_ONLINE_CHECKS_TOTAL PASS (version/encoding/checksums/recovery/io_method/max_stack_depth/HA-off)"

# --- 5. SQL baseline + workload ----------------------------------------------

LIVE_ROW=$(psql_as_postgres postgres -c "SELECT current_setting('server_version'), current_setting('server_version_num'), current_setting('server_encoding'), current_setting('data_checksums'), pg_is_in_recovery(), current_setting('io_method'), current_setting('max_stack_depth'), coalesce(current_setting('pgrust.ha_lease_file', true), '')")
IFS='|' read -r LIVE_SERVER_VERSION LIVE_SERVER_VERSION_NUM LIVE_SERVER_ENCODING LIVE_DATA_CHECKSUMS LIVE_IN_RECOVERY LIVE_IO_METHOD LIVE_MAX_STACK_DEPTH LIVE_HA_LEASE <<EOF
$LIVE_ROW
EOF
LIVE_VERSION=$(psql_as_postgres postgres -c "SELECT version()")
STACK_NORM=$(printf '%s' "$LIVE_MAX_STACK_DEPTH" | tr -d '[:space:]')
STACK_OK=0
case "$STACK_NORM" in
    60000|60000kB) STACK_OK=1 ;;
esac
if [ "$LIVE_SERVER_VERSION" != "18.6" ] || [ "$LIVE_SERVER_VERSION_NUM" != "180006" ] || \
    [ "$LIVE_SERVER_ENCODING" != "UTF8" ] || [ "$LIVE_DATA_CHECKSUMS" != "on" ] || \
    [ "$LIVE_IN_RECOVERY" != "f" ] || [ "$LIVE_IO_METHOD" != "sync" ] || \
    [ "$STACK_OK" -ne 1 ] || [ -n "$LIVE_HA_LEASE" ]; then
    abort_step "sql.baseline" "live SQL baseline mismatch: ver=$LIVE_SERVER_VERSION/$LIVE_SERVER_VERSION_NUM enc=$LIVE_SERVER_ENCODING checksums=$LIVE_DATA_CHECKSUMS recovery=$LIVE_IN_RECOVERY io=$LIVE_IO_METHOD stack=$LIVE_MAX_STACK_DEPTH lease='$LIVE_HA_LEASE'"
fi
case "$LIVE_VERSION" in
    *"PostgreSQL 18.6"*pgrust*) ;;
    *) abort_step "sql.baseline" "unexpected version(): $LIVE_VERSION" ;;
esac
record "sql.baseline" PASS "version=[$LIVE_VERSION]; encoding=$LIVE_SERVER_ENCODING checksums=$LIVE_DATA_CHECKSUMS io_method=$LIVE_IO_METHOD max_stack_depth=$LIVE_MAX_STACK_DEPTH in_recovery=$LIVE_IN_RECOVERY ha_lease_file=unset"

WORKLOAD_LOG="$WORK_DIR/logs/sql-workload.log"
if ! {
    psql_as_postgres postgres -c "CREATE DATABASE $APP_DB;"
    psql_as_postgres "$APP_DB" -c "CREATE TABLE public.items(id int PRIMARY KEY, payload text);"
    psql_as_postgres "$APP_DB" -c "INSERT INTO public.items SELECT g, 'item' FROM generate_series(1, $EXPECTED_PGRUST_ITEMS) AS g;"
    psql_as_postgres "$APP_DB" -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;"
    psql_as_postgres "$APP_DB" -c "CREATE TABLE public.col_items(id int, v int) USING pgrcolumnar;"
    psql_as_postgres "$APP_DB" -c "INSERT INTO public.col_items SELECT g, g * 2 FROM generate_series(1, $EXPECTED_COL_ITEMS) AS g;"
} > "$WORKLOAD_LOG" 2>&1; then
    abort_step "sql.workload" "workload SQL failed: $(first_line "$(tail -n 5 "$WORKLOAD_LOG")")"
fi
LIVE_ITEMS_BEFORE=$(psql_as_postgres "$APP_DB" -c "SELECT count(*) || '|' || sum(id) FROM public.items")
LIVE_COL_ITEMS=$(psql_as_postgres "$APP_DB" -c "SELECT count(*) || '|' || sum(v) FROM public.col_items")
if [ "$LIVE_ITEMS_BEFORE" != "$EXPECTED_PGRUST_ITEMS|903" ]; then
    abort_step "sql.workload" "unexpected items count/sum: '$LIVE_ITEMS_BEFORE'"
fi
if [ "$LIVE_COL_ITEMS" != "$EXPECTED_COL_ITEMS|1001000" ]; then
    abort_step "sql.workload" "unexpected col_items count/sum: '$LIVE_COL_ITEMS'"
fi
record "sql.workload" PASS "database $APP_DB: heap public.items count|sum=$LIVE_ITEMS_BEFORE; pgrcolumnar public.col_items count|sum=$LIVE_COL_ITEMS"

# --- 6. Official PG18 logical backup + restore drill -------------------------

chown postgres:postgres "$WORK_DIR/backup"
chmod 0700 "$WORK_DIR/backup"
BACKUP_LOG="$WORK_DIR/logs/backup.log"
BACKUP_T0_MS=$(now_ms)
if ! runuser -u postgres -- env TMPDIR=/var/tmp /opt/pgrust/scripts/ops/backup_logical.sh \
    --pg-bin "$PG_BIN" --host "$LOCAL_HOST" --port "$LOCAL_PORT" --user postgres \
    --db "$APP_DB" --encrypt none --output-dir "$WORK_DIR/backup" > "$BACKUP_LOG" 2>&1; then
    abort_step "backup.logical" "backup_logical.sh failed: $(first_line "$(tail -n 5 "$BACKUP_LOG")")"
fi
BACKUP_T1_MS=$(now_ms)
BACKUP_MS=$((BACKUP_T1_MS - BACKUP_T0_MS))
BACKUP_COMPLETED_MS=$BACKUP_T1_MS
BACKUP_FILE=$(find "$WORK_DIR/backup" -maxdepth 1 -type f -name '*.dump' | LC_ALL=C sort | tail -n 1)
if [ -z "$BACKUP_FILE" ] || [ ! -f "$BACKUP_FILE" ]; then
    abort_step "backup.logical" "no .dump file found in $WORK_DIR/backup"
fi
if [ ! -f "$BACKUP_FILE.sha256" ] || [ ! -f "$BACKUP_FILE.meta" ]; then
    abort_step "backup.logical" "backup sidecars .sha256/.meta missing for $BACKUP_FILE"
fi
BACKUP_MODE=$(stat -c '%a' "$BACKUP_FILE")
if [ "$BACKUP_MODE" != "600" ] && [ "$BACKUP_MODE" != "400" ]; then
    abort_step "backup.logical" "unexpected backup dump mode: $BACKUP_MODE"
fi
if ! (cd "$WORK_DIR/backup" && sha256sum -c "$(basename "$BACKUP_FILE").sha256") > "$WORK_DIR/logs/backup-checksum.log" 2>&1; then
    abort_step "backup.logical" "dump checksum verification failed"
fi
BACKUP_BYTES=$(stat -c '%s' "$BACKUP_FILE")
BACKUP_SHA256=$(sha256sum "$BACKUP_FILE" | awk '{print $1}')
BACKUP_FILE="$WORK_DIR/backup/$(basename "$BACKUP_FILE")"
record "backup.logical" PASS "backup_logical.sh OK in ${BACKUP_MS} ms: $(basename "$BACKUP_FILE") bytes=$BACKUP_BYTES sha256=$BACKUP_SHA256 mode=$BACKUP_MODE sidecars sha256+meta verified"

RESTORE_LOG="$WORK_DIR/logs/restore.log"
RESTORE_T0_MS=$(now_ms)
if ! runuser -u postgres -- env TMPDIR=/var/tmp /opt/pgrust/scripts/ops/restore_drill.sh \
    --pg-bin "$PG_BIN" --dump "$BACKUP_FILE" --require-checksum \
    --table public.items --expect-rows "public.items=$EXPECTED_PGRUST_ITEMS" \
    --table public.col_items --expect-rows "public.col_items=$EXPECTED_COL_ITEMS" \
    --verify-sql "SELECT count(*) = $EXPECTED_PGRUST_ITEMS FROM public.items" \
    --verify-sql "SELECT count(*) = $EXPECTED_COL_ITEMS FROM public.col_items" \
    --timeout 120 > "$RESTORE_LOG" 2>&1; then
    abort_step "restore.drill" "restore_drill.sh failed: $(first_line "$(tail -n 5 "$RESTORE_LOG")")"
fi
RESTORE_T1_MS=$(now_ms)
RESTORE_MS=$((RESTORE_T1_MS - RESTORE_T0_MS))
RESTORE_OK_LINE=$(grep 'RESTORE_DRILL_OK' "$RESTORE_LOG" | tail -n 1 || true)
if [ -z "$RESTORE_OK_LINE" ]; then
    abort_step "restore.drill" "restore_drill.sh did not print RESTORE_DRILL_OK"
fi
record "restore.drill" PASS "restore_drill.sh native PG18 OK in ${RESTORE_MS} ms: $RESTORE_OK_LINE"

# --- 7. Reload + crash-restart RTO + stop/start RTO --------------------------

RELOAD_OLD_MID=$(systemctl show -p MainPID --value pgrust)
systemctl reload pgrust > "$WORK_DIR/logs/systemctl-reload.log" 2>&1
sleep 1
RELOAD_NEW_MID=$(systemctl show -p MainPID --value pgrust)
if [ "$RELOAD_NEW_MID" != "$RELOAD_OLD_MID" ] || ! systemctl is-active --quiet pgrust || ! psql_ready; then
    abort_step "systemd.reload" "reload failed or MainPID changed old=$RELOAD_OLD_MID new=$RELOAD_NEW_MID"
fi
record "systemd.reload" PASS "SIGHUP reload kept MainPID=$RELOAD_NEW_MID and SQL ready"

if ! psql_as_postgres "$APP_DB" -c "INSERT INTO public.items VALUES ($((EXPECTED_PGRUST_ITEMS + 1)), 'after-backup-crash-probe');" > "$WORK_DIR/logs/post-backup-row.log" 2>&1; then
    abort_step "lifecycle.crash_restart" "post-backup row insert failed"
fi
POST_BACKUP_ROWS=1
PRE_CRASH_ITEMS=$(psql_as_postgres "$APP_DB" -c "SELECT count(*) || '|' || sum(id) FROM public.items")
if [ "$PRE_CRASH_ITEMS" != "$((EXPECTED_PGRUST_ITEMS + 1))|946" ]; then
    abort_step "lifecycle.crash_restart" "post-backup row not visible: '$PRE_CRASH_ITEMS'"
fi
CRASH_OLD_MAINPID=$(systemctl show -p MainPID --value pgrust)
CRASH_T0_MS=$(now_ms)
BACKUP_AGE_AT_CRASH_MS=$((CRASH_T0_MS - BACKUP_COMPLETED_MS))
kill -9 "$CRASH_OLD_MAINPID"
CRASH_DEADLINE=$(( $(date +%s) + 90 ))
CRASH_NEW_MAINPID=""
while [ "$(date +%s)" -le "$CRASH_DEADLINE" ]; do
    STATE=$(systemctl show -p ActiveState --value pgrust 2>/dev/null || echo unknown)
    MID=$(systemctl show -p MainPID --value pgrust 2>/dev/null || echo 0)
    if [ "$STATE" = "active" ] && [ -n "$MID" ] && [ "$MID" != "0" ] && [ "$MID" != "$CRASH_OLD_MAINPID" ] && psql_ready; then
        CRASH_NEW_MAINPID=$MID
        break
    fi
    sleep 0.2
done
CRASH_T1_MS=$(now_ms)
if [ -z "$CRASH_NEW_MAINPID" ]; then
    systemctl status pgrust --no-pager > "$WORK_DIR/logs/systemd-status-crash-failed.log" 2>&1 || true
    journalctl -u pgrust --no-pager -n 60 > "$WORK_DIR/logs/journal-crash-failed.log" 2>&1 || true
    abort_step "lifecycle.crash_restart" "systemd did not restart pgrust within 90s after kill -9 $CRASH_OLD_MAINPID"
fi
CRASH_RTO_MS=$((CRASH_T1_MS - CRASH_T0_MS))
CRASH_NRESTARTS=$(systemctl show -p NRestarts --value pgrust)
ITEMS_AFTER_CRASH=$(psql_as_postgres "$APP_DB" -c "SELECT count(*) || '|' || sum(id) FROM public.items")
MARKER_AFTER_CRASH=$(psql_as_postgres "$APP_DB" -c "SELECT payload FROM public.items WHERE id=$((EXPECTED_PGRUST_ITEMS + 1))")
systemctl show pgrust > "$WORK_DIR/systemctl-show-after-crash.txt"
journalctl -u pgrust --no-pager -n 100 > "$WORK_DIR/logs/journal-after-crash.log" 2>&1 || true
if [ "$ITEMS_AFTER_CRASH" != "43|946" ] || [ "$MARKER_AFTER_CRASH" != "after-backup-crash-probe" ]; then
    abort_step "lifecycle.crash_restart" "committed data lost after crash restart: items='$ITEMS_AFTER_CRASH' marker='$MARKER_AFTER_CRASH'"
fi
record "lifecycle.crash_restart" PASS "kill -9 MainPID $CRASH_OLD_MAINPID -> new MainPID $CRASH_NEW_MAINPID in ${CRASH_RTO_MS} ms (NRestarts=$CRASH_NRESTARTS); 1 post-backup row persisted (items=$ITEMS_AFTER_CRASH; backup age ${BACKUP_AGE_AT_CRASH_MS} ms at crash; restore point remains backup rows=$EXPECTED_PGRUST_ITEMS)"

STOP_T0_MS=$(now_ms)
if ! systemctl stop pgrust > "$WORK_DIR/logs/systemctl-stop.log" 2>&1; then
    abort_step "lifecycle.stop_start" "systemctl stop failed"
fi
if systemctl is-active --quiet pgrust; then
    abort_step "lifecycle.stop_start" "pgrust still active after systemctl stop"
fi
STOP_T1_MS=$(now_ms)
STOP_TO_INACTIVE_MS=$((STOP_T1_MS - STOP_T0_MS))
if [ -e /var/lib/pgrust/postmaster.pid ]; then
    abort_step "lifecycle.stop_start" "postmaster.pid left behind after clean stop"
fi
RESTART_T0_MS=$(now_ms)
if ! systemctl start pgrust > "$WORK_DIR/logs/systemctl-restart.log" 2>&1; then
    abort_step "lifecycle.stop_start" "systemctl start failed after stop"
fi
if ! wait_ready 90; then
    systemctl status pgrust --no-pager > "$WORK_DIR/logs/systemd-status-restart-failed.log" 2>&1 || true
    journalctl -u pgrust --no-pager -n 60 > "$WORK_DIR/logs/journal-restart-failed.log" 2>&1 || true
    abort_step "lifecycle.stop_start" "pgrust did not become SQL-ready within 90s after stop/start"
fi
RESTART_T1_MS=$(now_ms)
RESTART_TO_READY_MS=$((RESTART_T1_MS - RESTART_T0_MS))
FINAL_MAINPID=$(systemctl show -p MainPID --value pgrust)
RESTART_ITEMS=$(psql_as_postgres "$APP_DB" -c "SELECT count(*) || '|' || sum(id) FROM public.items")
if [ "$RESTART_ITEMS" != "43|946" ] || [ -z "$FINAL_MAINPID" ] || [ "$FINAL_MAINPID" = "0" ] || [ "$FINAL_MAINPID" = "$CRASH_NEW_MAINPID" ]; then
    abort_step "lifecycle.stop_start" "stop/start data or MainPID mismatch: items='$RESTART_ITEMS' mid=$FINAL_MAINPID old=$CRASH_NEW_MAINPID"
fi
record "lifecycle.stop_start" PASS "stop to inactive in ${STOP_TO_INACTIVE_MS} ms (postmaster.pid removed); start to SQL-ready in ${RESTART_TO_READY_MS} ms MainPID=$FINAL_MAINPID; rows persisted ($RESTART_ITEMS)"

# --- 8. Final stop, pg_checksums, journal, report ----------------------------

if ! systemctl stop pgrust > "$WORK_DIR/logs/systemctl-final-stop.log" 2>&1; then
    abort_step "final.stop" "final systemctl stop failed"
fi
if systemctl is-active --quiet pgrust; then
    abort_step "final.stop" "pgrust still active after final stop"
fi
FINAL_STOP_MS=$(now_ms)
if ! runuser -u postgres -- env RUST_MIN_STACK=33554432 /opt/pgrust/bin/pg_checksums \
    --check -D /var/lib/pgrust > "$WORK_DIR/logs/pg_checksums.log" 2>&1; then
    abort_step "final.pg_checksums" "pg_checksums --check failed: $(first_line "$(tail -n 5 "$WORK_DIR/logs/pg_checksums.log")")"
fi
BAD_CHECKSUMS=$(sed -n 's/^Bad checksums:  *//p' "$WORK_DIR/logs/pg_checksums.log" | head -n 1)
if [ "$BAD_CHECKSUMS" != "0" ]; then
    abort_step "final.pg_checksums" "pg_checksums reported unexpected bad checksum count: '$BAD_CHECKSUMS'"
fi
if grep -Eq '^Bad [A-Za-z ]+: [1-9]' "$WORK_DIR/logs/pg_checksums.log"; then
    abort_step "final.pg_checksums" "pg_checksums reported non-zero bad columnar/WAL counters: $(first_line "$(grep -E '^Bad [A-Za-z ]+: [1-9]' "$WORK_DIR/logs/pg_checksums.log" | head -n 1)")"
fi
PG_CHECKSUMS_OUTPUT=$(tr '\n' ' ' < "$WORK_DIR/logs/pg_checksums.log" | sed -e 's/[[:space:]]\+/ /g' -e 's/^ //' -e 's/ $//')
record "final.pg_checksums" PASS "pg_checksums --check after workload/crash/stop OK: $PG_CHECKSUMS_OUTPUT"

journalctl -u pgrust --no-pager -n 300 > "$WORK_DIR/journal-pgrust.log" 2>&1 || true
systemctl show pgrust > "$WORK_DIR/systemctl-show-final.txt"
record "final.report" PASS "evidence logs under $WORK_DIR; JSON report $REPORT_FILE"

FINALIZED=1
finalize
exit 0
