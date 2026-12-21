#!/usr/bin/env bash
# native-pg18-drills.sh — run the native PostgreSQL 18 reference drills.
#
# Intended to run inside the official `postgres:18` image (or on a host with
# official PostgreSQL 18 server/client binaries). It never builds or runs
# pgrust: it provides live evidence for the native PostgreSQL 18 reference
# paths and drill tooling only. pgrust runtime behavior remains
# NEEDS-VERIFICATION.
#
# Steps:
#   P0    logical backup + restore: backup_logical.sh -> restore_drill.sh
#   P0/P1 PITR reference: pitr_drill.sh with local WAL archiving
#   P1    logical replication self-check: logical_drill.sh --target-flavor native
#   P1    physical failover self-check: physical_failover_drill.sh --replica-flavor native
#   P0    fault-injection matrix: fault_injection_drill.sh (native PG18 reference)
#
# Safety:
#   - Uses disposable clusters under a private mktemp run directory, non-default
#     ports, unix sockets only for the servers this script starts, and trust
#     auth. It never touches existing data directories.
#   - Cleanup stops only processes started by this script and removes only the
#     mktemp run directory created by this script (unless --keep).
#   - When started as root (e.g. default postgres:18 container user), re-execs
#     as the postgres user because PostgreSQL refuses to run as root.
#
# Exit codes: 0 success (or dry-run), 1 runtime/validation failure, 2 usage.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)

REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
WORK_ROOT=${NATIVE_PG18_WORK_DIR:-}
REPORT_FILE=${NATIVE_PG18_REPORT:-}
JSON_REPORT_FILE=${NATIVE_PG18_JSON_REPORT:-}
KEEP=0
DRY_RUN=0
TIMEOUT=${NATIVE_PG18_TIMEOUT:-120}
REPORT_APPEND=0

BACKUP_SOURCE_PORT=${NATIVE_PG18_BACKUP_PORT:-55430}
RESTORE_TARGET_PORT=${NATIVE_PG18_RESTORE_PORT:-55432}
PITR_SOURCE_PORT=${NATIVE_PG18_PITR_SOURCE_PORT:-55431}
PITR_TARGET_PORT=${NATIVE_PG18_PITR_TARGET_PORT:-55433}
LOGICAL_SOURCE_PORT=${NATIVE_PG18_LOGICAL_PORT:-55440}
LOGICAL_TARGET_PORT=${NATIVE_PG18_LOGICAL_TARGET_PORT:-55441}
PHYSICAL_PRIMARY_PORT=${NATIVE_PG18_PHYSICAL_PRIMARY_PORT:-55442}
PHYSICAL_REPLICA_PORT=${NATIVE_PG18_PHYSICAL_REPLICA_PORT:-55443}

PG_BIN_USE=""
POSTGRES_BIN=""
INITDB_BIN=""
PSQL_BIN=""
PG_DUMP_BIN=""
PG_RESTORE_BIN=""
PG_BASEBACKUP_BIN=""
PG_VERIFYBACKUP_BIN=""
POSTGRES_VERSION_LINE=""

RUN_DIR=""
STEP_DETAIL_FILE=""
SERVER_PID=""
STARTED_AT=""
START_EPOCH=""

STEP_NAMES=()
STEP_STATUSES=()
STEP_DETAILS=()
STEP_SECONDS=()
STEP_COUNT=0
OVERALL_FAIL=0

# When launched as root (default postgres:18 container user), re-exec as the
# postgres user. Passwords/secrets are not used by this script.
if [ "$(id -u)" -eq 0 ]; then
    if ! id postgres >/dev/null 2>&1; then
        printf '%s: error: refusing to run as root and no postgres user exists; run as a non-root user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u postgres -- bash "$0" "$@"
    elif command -v gosu >/dev/null 2>&1; then
        exec gosu postgres bash "$0" "$@"
    else
        printf '%s: error: running as root requires runuser or gosu to drop to the postgres user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi
fi

usage() {
    cat <<'EOF'
Usage: native-pg18-drills.sh [options]

Run the native PostgreSQL 18 reference drills end-to-end without a pgrust
binary (intended to run inside the official postgres:18 image or on a host
with official PostgreSQL 18 server/client binaries):

  1. P0 logical backup + restore:
     disposable native PG18 source -> backup_logical.sh -> checksum/meta
     checks -> restore_drill.sh into a fresh disposable cluster with row
     count and SQL assertions.
  2. P0/P1 PITR reference:
     disposable native PG18 source with local WAL archiving -> pitr_drill.sh
     (pg_basebackup + pg_verifybackup + recovery to --target-time now) with
     table/SQL verification.
  3. P1 logical replication self-check:
     logical_drill.sh --mode logical --target-flavor native (native PG18
     source and native PG18 target; harness self-check, NOT pgrust evidence).
  4. P1 physical streaming/failover self-check:
     physical_failover_drill.sh --replica-flavor native (native PG18 primary
     and native PG18 replica, including native promotion; NOT pgrust evidence).
  5. P0 fault-injection crash/data-safety matrix (native PG18 reference):
     fault_injection_drill.sh --target-flavor native (kill9, page_corruption,
     wal_truncate, wal_corruption, checkpoint_interrupt PASS; enospc/eio/fsync
     explicit SKIP with reasons). No pgrust binary is exercised.

Scope: this job produces evidence for the official PostgreSQL 18 reference
paths and the drill scripts. No pgrust binary is built or exercised; pgrust
runtime behavior remains NEEDS-VERIFICATION.

Options:
  --pg-bin DIR            Directory with official PostgreSQL 18 binaries (or
                          PG_BIN): postgres, initdb, psql, pg_dump, pg_restore,
                          pg_basebackup, pg_verifybackup. Default: directory of
                          initdb on PATH, else /usr/lib/postgresql/18/bin.
  --work-dir DIR          Writable parent directory for this run's temporary
                          directory (or NATIVE_PG18_WORK_DIR; default TMPDIR
                          or /tmp).
  --report FILE           Markdown report path (or NATIVE_PG18_REPORT).
                          Default: $GITHUB_STEP_SUMMARY when set (appended),
                          else /tmp/pgrust-native-pg18-drills-report.md.
  --json-report FILE      JSON report path (or NATIVE_PG18_JSON_REPORT).
                          Default: sibling .json for an explicit --report,
                          else /tmp/pgrust-native-pg18-drills-report.json.
  --timeout SECONDS       Readiness/step timeout passed to the drill scripts
                          (or NATIVE_PG18_TIMEOUT; default 120).
  --keep                  Keep this run's temporary work directory (logs and
                          drill reports) after stopping servers.
  --dry-run, --check      Validate options, repository scripts, PostgreSQL 18
                          tools, script --help/--check interfaces and the
                          pitr_drill.sh pgrust gate; print the plan and a
                          report with every step marked SKIPPED. No servers
                          are started and no temporary run directory is made.
  -h, --help              Show this help.

Exit codes: 0 all executed steps passed (or dry-run), 1 any step failed,
2 usage error. SKIPPED steps are shown explicitly in the summary.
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
        --work-dir)
            need_value "$1" "$#"
            WORK_ROOT=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_ROOT=${1#*=}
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
        --json-report)
            need_value "$1" "$#"
            JSON_REPORT_FILE=$2
            shift 2
            ;;
        --json-report=*)
            JSON_REPORT_FILE=${1#*=}
            shift
            ;;
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --keep)
            KEEP=1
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

case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be >= 1"
fi

validate_port_value() {
    local label=$1 port=$2
    case "$port" in
        ''|*[!0-9]*) usage_error "$label port must be a positive integer" ;;
    esac
    if [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
        usage_error "$label port must be between 1024 and 65535"
    fi
    if [ "$port" -eq 5432 ]; then
        usage_error "$label port must not be 5432"
    fi
}

validate_port_value backup-source "$BACKUP_SOURCE_PORT"
validate_port_value restore-target "$RESTORE_TARGET_PORT"
validate_port_value pitr-source "$PITR_SOURCE_PORT"
validate_port_value pitr-target "$PITR_TARGET_PORT"
validate_port_value logical-source "$LOGICAL_SOURCE_PORT"
validate_port_value logical-target "$LOGICAL_TARGET_PORT"
validate_port_value physical-primary "$PHYSICAL_PRIMARY_PORT"
validate_port_value physical-replica "$PHYSICAL_REPLICA_PORT"

REQUIRED_REPO_SCRIPTS=(
    scripts/ops/backup_logical.sh
    scripts/ops/restore_drill.sh
    scripts/ops/pitr_drill.sh
    scripts/ops/fault_injection_drill.sh
    scripts/replication/logical_drill.sh
    scripts/replication/physical_failover_drill.sh
)

for required_script in "${REQUIRED_REPO_SCRIPTS[@]}"; do
    if [ ! -f "$ROOT_DIR/$required_script" ]; then
        die "required repository script is missing: $ROOT_DIR/$required_script"
    fi
done

resolve_pg_bin() {
    local candidate=""
    if [ -n "$PG_BIN" ]; then
        if [ ! -d "$PG_BIN" ]; then
            die "--pg-bin/PG_BIN directory does not exist: $PG_BIN"
        fi
        PG_BIN_USE=$(cd "$PG_BIN" && pwd -P) || die "cannot resolve --pg-bin directory: $PG_BIN"
        return 0
    fi
    if command -v initdb >/dev/null 2>&1; then
        candidate=$(command -v initdb)
        PG_BIN_USE=$(cd "$(dirname "$candidate")" && pwd -P) || die "cannot resolve initdb directory: $candidate"
        return 0
    fi
    if [ -d /usr/lib/postgresql/18/bin ]; then
        PG_BIN_USE=$(cd /usr/lib/postgresql/18/bin && pwd -P) || die "cannot resolve /usr/lib/postgresql/18/bin"
        return 0
    fi
    die "official PostgreSQL $REQUIRED_PG_MAJOR tools not found (set --pg-bin/PG_BIN; need initdb, postgres, psql, pg_dump, pg_restore, pg_basebackup, pg_verifybackup)"
}

check_pg_tool() {
    local label=$1 path=$2 version_line major
    if [ ! -x "$path" ]; then
        die "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable: $path"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for $label"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*)
            die "$label at $path reports pgrust, not official PostgreSQL $REQUIRED_PG_MAJOR: $version_line"
            ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ] || [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$label at $path must be official PostgreSQL $REQUIRED_PG_MAJOR (found: $version_line)"
    fi
    printf '%s\n' "$version_line"
}

resolve_pg_bin
POSTGRES_BIN="$PG_BIN_USE/postgres"
INITDB_BIN="$PG_BIN_USE/initdb"
PSQL_BIN="$PG_BIN_USE/psql"
PG_DUMP_BIN="$PG_BIN_USE/pg_dump"
PG_RESTORE_BIN="$PG_BIN_USE/pg_restore"
PG_BASEBACKUP_BIN="$PG_BIN_USE/pg_basebackup"
PG_VERIFYBACKUP_BIN="$PG_BIN_USE/pg_verifybackup"

POSTGRES_VERSION_LINE=$(check_pg_tool postgres "$POSTGRES_BIN")
check_pg_tool initdb "$INITDB_BIN" >/dev/null
check_pg_tool psql "$PSQL_BIN" >/dev/null
check_pg_tool pg_dump "$PG_DUMP_BIN" >/dev/null
check_pg_tool pg_restore "$PG_RESTORE_BIN" >/dev/null
check_pg_tool pg_basebackup "$PG_BASEBACKUP_BIN" >/dev/null
check_pg_tool pg_verifybackup "$PG_VERIFYBACKUP_BIN" >/dev/null

if [ -z "$WORK_ROOT" ]; then
    WORK_ROOT=${TMPDIR:-/tmp}
fi
if [ ! -d "$WORK_ROOT" ] || [ ! -w "$WORK_ROOT" ]; then
    die "work directory is missing or not writable: $WORK_ROOT"
fi

if [ -z "$REPORT_FILE" ]; then
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        REPORT_FILE=$GITHUB_STEP_SUMMARY
        REPORT_APPEND=1
    else
        REPORT_FILE=/tmp/pgrust-native-pg18-drills-report.md
    fi
fi
if [ -z "$JSON_REPORT_FILE" ]; then
    if [ "$REPORT_APPEND" -eq 0 ]; then
        case "$REPORT_FILE" in
            *.md) JSON_REPORT_FILE="${REPORT_FILE%.md}.json" ;;
            *) JSON_REPORT_FILE="${REPORT_FILE}.json" ;;
        esac
    else
        JSON_REPORT_FILE=/tmp/pgrust-native-pg18-drills-report.json
    fi
fi
if [ "$REPORT_FILE" = "$JSON_REPORT_FILE" ]; then
    die "--report and --json-report must be different files"
fi
for report_dir in "$(dirname "$REPORT_FILE")" "$(dirname "$JSON_REPORT_FILE")"; do
    if [ ! -d "$report_dir" ]; then
        mkdir -p -- "$report_dir" || die "cannot create report directory: $report_dir"
    fi
    if [ ! -w "$report_dir" ]; then
        die "report directory is not writable: $report_dir"
    fi
done
if [ -e "$REPORT_FILE" ] && [ ! -w "$REPORT_FILE" ]; then
    die "report file exists and is not writable: $REPORT_FILE"
fi
if [ -e "$JSON_REPORT_FILE" ] && [ ! -w "$JSON_REPORT_FILE" ]; then
    die "JSON report file exists and is not writable: $JSON_REPORT_FILE"
fi

# shellcheck disable=SC2329
run_logged() {
    local log=$1
    shift
    if ! "$@" >"$log" 2>&1; then
        printf '%s: command failed: %s\n' "$SCRIPT_NAME" "$*" >&2
        printf '%s: log tail (%s):\n' "$SCRIPT_NAME" "$log" >&2
        tail -n 80 "$log" >&2 || true
        return 1
    fi
}

# shellcheck disable=SC2329
stop_server() {
    local pid=${SERVER_PID:-}
    local i=0
    SERVER_PID=""
    if [ -z "$pid" ]; then
        return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -INT "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 75 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            i=0
            while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 25 ]; do
                sleep 0.2
                i=$((i + 1))
            done
        fi
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    fi
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_server
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            info "keeping run directory: $RUN_DIR"
        else
            rm -rf -- "$RUN_DIR"
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# shellcheck disable=SC2329
init_cluster() {
    local data=$1 log=$2
    run_logged "$log" "$INITDB_BIN" -D "$data" --no-locale --encoding=UTF8 \
        -U postgres -A trust --data-checksums
}

# shellcheck disable=SC2329
start_pg_server() {
    local data=$1 sock=$2 port=$3 log=$4
    shift 4
    "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
        -c "listen_addresses=" "$@" >>"$log" 2>&1 &
    SERVER_PID=$!
}

# shellcheck disable=SC2329
wait_pg_ready() {
    local sock=$1 port=$2 log=$3
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -n "${SERVER_PID:-}" ] && ! kill -0 "$SERVER_PID" 2>/dev/null; then
            printf '%s: error: disposable PostgreSQL exited before becoming ready; log tail:\n' "$SCRIPT_NAME" >&2
            tail -n 80 "$log" >&2 || true
            return 1
        fi
        if PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -w -h "$sock" -p "$port" \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.25
    done
    printf '%s: error: disposable PostgreSQL not ready within %ss; log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" >&2
    tail -n 80 "$log" >&2 || true
    return 1
}

# shellcheck disable=SC2329
source_psql() {
    local sock=$1 port=$2 sql=$3 log=$4
    run_logged "$log" env PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 \
        -h "$sock" -p "$port" -U postgres -d postgres -At -c "$sql"
}

# shellcheck disable=SC2329
wait_archive_segment() {
    local archive=$1
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -n "$(find "$archive" -maxdepth 1 -type f -name '0000000*' -print -quit 2>/dev/null)" ]; then
            return 0
        fi
        if [ -n "${SERVER_PID:-}" ] && ! kill -0 "$SERVER_PID" 2>/dev/null; then
            return 1
        fi
        sleep 0.25
    done
    return 1
}

# shellcheck disable=SC2329
step_backup_restore() {
    local dir="$RUN_DIR/p0-backup-restore"
    local data="$dir/data"
    local sock="$dir/socket"
    local dumps="$dir/dumps"
    local log="$dir/source.log"
    local port=$BACKUP_SOURCE_PORT
    local dump base bytes

    mkdir -p -- "$sock" "$dumps" "$dir"
    init_cluster "$data" "$dir/initdb.log"
    # Keep TCP disabled for the disposable source; all access is via its
    # private unix socket directory.
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        die "disposable PostgreSQL 18 backup source did not become ready"
    fi

    source_psql "$sock" "$port" "CREATE TABLE public.drill_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.drill_items (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30); CREATE TABLE public.drill_marker (tag text); INSERT INTO public.drill_marker (tag) VALUES ('native-pg18-backup-restore');" "$dir/seed.log"

    run_logged "$dir/backup.log" bash "$ROOT_DIR/scripts/ops/backup_logical.sh" \
        --pg-bin "$PG_BIN_USE" \
        --host "$sock" --port "$port" --user postgres --db postgres \
        --output-dir "$dumps"
    stop_server

    dump=$(find "$dumps" -maxdepth 1 -type f -name '*.dump' -print | head -n 1)
    if [ -z "$dump" ] || [ ! -s "$dump" ]; then
        die "backup_logical.sh did not create a non-empty .dump file in $dumps"
    fi
    if [ ! -s "$dump.sha256" ] || [ ! -s "$dump.meta" ]; then
        die "backup_logical.sh did not create .sha256 and .meta sidecars for $dump"
    fi
    if ! grep -q '^format=pgrust-backup-metadata-v1$' "$dump.meta"; then
        die "backup metadata format marker missing in $dump.meta"
    fi
    if ! grep -q '^server_version_num=18' "$dump.meta"; then
        die "backup metadata does not record a PostgreSQL 18 server: $dump.meta"
    fi
    base=$(basename "$dump")
    if command -v sha256sum >/dev/null 2>&1; then
        if ! ( cd "$dumps" && sha256sum -c "$base.sha256" ) >"$dir/sha256.log" 2>&1; then
            tail -n 40 "$dir/sha256.log" >&2 || true
            die "backup sha256 verification failed for $base"
        fi
    elif command -v shasum >/dev/null 2>&1; then
        if ! ( cd "$dumps" && shasum -a 256 -c "$base.sha256" ) >"$dir/sha256.log" 2>&1; then
            tail -n 40 "$dir/sha256.log" >&2 || true
            die "backup sha256 verification failed for $base"
        fi
    fi

    run_logged "$dir/restore.log" bash "$ROOT_DIR/scripts/ops/restore_drill.sh" \
        --dump "$dump" --checksum-file "$dump.sha256" --require-checksum \
        --mode local --pg-bin "$PG_BIN_USE" \
        --port "$RESTORE_TARGET_PORT" --target-db restore_drill --timeout "$TIMEOUT" \
        --table public.drill_items --expect-rows public.drill_items=3 \
        --table public.drill_marker --expect-rows public.drill_marker=1 \
        --verify-sql "SELECT count(*) = 3 FROM public.drill_items" \
        --verify-sql "SELECT count(*) = 1 FROM public.drill_marker WHERE tag = 'native-pg18-backup-restore'"

    if ! grep -q 'RESTORE_DRILL_OK' "$dir/restore.log"; then
        tail -n 60 "$dir/restore.log" >&2 || true
        die "restore_drill.sh log is missing the RESTORE_DRILL_OK marker"
    fi

    bytes=$(wc -c < "$dump" | tr -d '[:space:]')
    printf '%s\n' "backup=$base bytes=$bytes sha256 OK; restore_drill RESTORE_DRILL_OK; drill_items rows=3 and drill_marker verified" > "$STEP_DETAIL_FILE"
}

# shellcheck disable=SC2329
step_pitr() {
    local dir="$RUN_DIR/p0-p1-pitr"
    local data="$dir/data"
    local sock="$dir/socket"
    local archive="$dir/wal-archive"
    local log="$dir/source.log"
    local port=$PITR_SOURCE_PORT

    mkdir -p -- "$sock" "$archive" "$dir"
    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log" \
        -c wal_level=logical \
        -c archive_mode=on \
        -c "archive_command=cp %p '$archive/%f'" \
        -c max_wal_senders=10 \
        -c max_replication_slots=10
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        die "disposable PostgreSQL 18 PITR source did not become ready"
    fi

    source_psql "$sock" "$port" "CREATE TABLE public.pitr_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.pitr_items (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30);" "$dir/seed.log"
    # pitr_drill.sh requires at least one archived WAL segment in --wal-archive
    # before it starts; switch once and wait for archive_command to copy it.
    source_psql "$sock" "$port" "SELECT pg_switch_wal();" "$dir/archive-seed.log"
    if ! wait_archive_segment "$archive"; then
        tail -n 60 "$log" >&2 || true
        die "disposable source did not archive an initial WAL segment within ${TIMEOUT}s"
    fi

    run_logged "$dir/pitr.log" bash "$ROOT_DIR/scripts/ops/pitr_drill.sh" \
        --pg-bin "$PG_BIN_USE" \
        --source-host "$sock" --source-port "$port" \
        --source-user postgres --source-db postgres \
        --source-flavor native \
        --wal-archive "$archive" \
        --after-backup-sql "INSERT INTO public.pitr_items (id, note, val) VALUES (4, 'after-backup', 40);" \
        --switch-wal --archive-wait "$TIMEOUT" \
        --target-time now \
        --port "$PITR_TARGET_PORT" --timeout "$TIMEOUT" \
        --table public.pitr_items --expect-rows public.pitr_items=4 \
        --verify-sql "SELECT count(*) = 4 FROM public.pitr_items" \
        --verify-sql "SELECT count(*) = 1 FROM public.pitr_items WHERE id = 4"
    stop_server

    if ! grep -q 'PITR_DRILL_OK' "$dir/pitr.log"; then
        tail -n 60 "$dir/pitr.log" >&2 || true
        die "pitr_drill.sh log is missing the PITR_DRILL_OK marker"
    fi
    printf '%s\n' "pitr_drill native PG18 reference basebackup+verify+recovery PITR_DRILL_OK; pitr_items rows=4 incl id=4 after-backup" > "$STEP_DETAIL_FILE"
}

# shellcheck disable=SC2329
step_fault_injection() {
    local dir="$RUN_DIR/p0-fault-injection"
    local log="$dir/fault.log"
    local report="$dir/fault-report.md"
    local json="$dir/fault-report.json"
    local pass_count skip_count fail_count mode_count

    mkdir -p -- "$dir"
    run_logged "$log" bash "$ROOT_DIR/scripts/ops/fault_injection_drill.sh" \
        --pg-bin "$PG_BIN_USE" \
        --target-flavor native \
        --work-dir "$dir" --timeout "$TIMEOUT" \
        --report "$report" --json-report "$json"

    if [ ! -s "$json" ]; then
        die "fault_injection_drill.sh did not write a JSON report: $json"
    fi
    if ! grep -q '"kind": "fault-injection-drill"' "$json" || \
       ! grep -q '"target_flavor": "native"' "$json"; then
        tail -n 80 "$json" >&2 || true
        die "fault_injection_drill.sh report has unexpected kind or target flavor"
    fi
    if grep -q '"status": "FAIL"' "$json"; then
        tail -n 80 "$json" >&2 || true
        die "fault_injection_drill.sh reported a FAIL mode"
    fi
    if ! grep -q '"status": "PASS_WITH_SKIPS"' "$json" && \
       ! grep -q '"status": "PASS"' "$json"; then
        tail -n 80 "$json" >&2 || true
        die "fault_injection_drill.sh report status is not PASS/PASS_WITH_SKIPS"
    fi
    mode_count=$(grep -c '"name": "' "$json" || true)
    pass_count=$(grep '"name": "' "$json" | grep -c '"status": "PASS"' || true)
    skip_count=$(grep '"name": "' "$json" | grep -c '"status": "SKIP"' || true)
    fail_count=$(grep '"name": "' "$json" | grep -c '"status": "FAIL"' || true)
    if [ "$mode_count" -lt 8 ] || [ "$pass_count" -lt 5 ] || [ "$skip_count" -lt 3 ] || [ "$fail_count" -ne 0 ]; then
        tail -n 80 "$json" >&2 || true
        die "fault_injection_drill.sh report has unexpected mode counts (modes=$mode_count pass=$pass_count skip=$skip_count fail=$fail_count)"
    fi
    printf '%s\n' "fault_injection_drill native PG18 reference PASS_WITH_SKIPS: $pass_count PASS (kill9/page_corruption/wal_truncate/wal_corruption/checkpoint_interrupt), $skip_count SKIP (enospc/eio/fsync: no reliable unprivileged fault mount), 0 FAIL; pgrust fault path NEEDS-VERIFICATION" > "$STEP_DETAIL_FILE"
}

# shellcheck disable=SC2329
step_logical_native() {
    local dir="$RUN_DIR/p1-logical-native"
    local log="$dir/logical.log"
    local report="$dir/logical-report.json"
    local schema final_checksum

    mkdir -p -- "$dir"
    run_logged "$log" bash "$ROOT_DIR/scripts/replication/logical_drill.sh" \
        --pg-bin "$PG_BIN_USE" \
        --mode logical --target-flavor native \
        --source-port "$LOGICAL_SOURCE_PORT" \
        --target-port "$LOGICAL_TARGET_PORT" \
        --work-dir "$dir" --timeout "$TIMEOUT" \
        --report "$report"

    if [ ! -s "$report" ]; then
        die "logical_drill.sh did not write a JSON report: $report"
    fi
    if ! grep -q '"drill": "logical"' "$report" || \
       ! grep -q '"status": "PASS"' "$report" || \
       ! grep -q '"exit_code": 0' "$report" || \
       ! grep -q '"flavor": "native"' "$report"; then
        tail -n 80 "$report" >&2 || true
        die "logical_drill.sh report did not record a native PASS"
    fi
    schema=$(sed -n 's/.*"schema": "\([^"]*\)".*/\1/p' "$report" | head -n 1)
    final_checksum=$(sed -n 's/.*"final_target_checksum": "\([^"]*\)".*/\1/p' "$report" | head -n 1)
    printf '%s\n' "logical_drill native PG18 source + native PG18 target self-check PASS; schema=${schema:-?} final_checksum=${final_checksum:-?} (NOT pgrust evidence)" > "$STEP_DETAIL_FILE"
}

# shellcheck disable=SC2329
step_physical_native() {
    local dir="$RUN_DIR/p1-physical-native"
    local log="$dir/physical.log"
    local report="$dir/physical-report.json"
    local schema checksum

    mkdir -p -- "$dir"
    run_logged "$log" bash "$ROOT_DIR/scripts/replication/physical_failover_drill.sh" \
        --pg-bin "$PG_BIN_USE" \
        --replica-flavor native \
        --primary-port "$PHYSICAL_PRIMARY_PORT" \
        --replica-port "$PHYSICAL_REPLICA_PORT" \
        --work-dir "$dir" --timeout "$TIMEOUT" \
        --report "$report"

    if [ ! -s "$report" ]; then
        die "physical_failover_drill.sh did not write a JSON report: $report"
    fi
    if ! grep -q '"drill": "physical_failover"' "$report" || \
       ! grep -q '"status": "PASS"' "$report" || \
       ! grep -q '"exit_code": 0' "$report" || \
       ! grep -q '"replica_flavor": "native"' "$report" || \
       ! grep -q '"performed": true' "$report" || \
       ! grep -q '"production_supported": true' "$report"; then
        tail -n 80 "$report" >&2 || true
        die "physical_failover_drill.sh report did not record a native promotion PASS"
    fi
    schema=$(sed -n 's/.*"schema": "\([^"]*\)".*/\1/p' "$report" | head -n 1)
    checksum=$(sed -n 's/.*"post_promote_checksum": "\([^"]*\)".*/\1/p' "$report" | head -n 1)
    printf '%s\n' "physical_failover_drill native PG18 primary+replica streaming/read-only/native promotion PASS; schema=${schema:-?} post_promote_checksum=${checksum:-?} (NOT pgrust evidence)" > "$STEP_DETAIL_FILE"
}

record_step() {
    local name=$1 status=$2 detail=$3 seconds=$4
    STEP_NAMES[STEP_COUNT]=$name
    STEP_STATUSES[STEP_COUNT]=$status
    STEP_DETAILS[STEP_COUNT]=$detail
    STEP_SECONDS[STEP_COUNT]=$seconds
    STEP_COUNT=$((STEP_COUNT + 1))
    printf '%s: [%s] %s (%ss) - %s\n' "$SCRIPT_NAME" "$status" "$name" "$seconds" "$detail"
}

run_step() {
    local name=$1 fn=$2
    local start end rc seconds detail
    start=$(date +%s)
    : > "$STEP_DETAIL_FILE"
    set +e
    (
        set -e
# shellcheck disable=SC2329
                cleanup_step() {
            local status=$?
            trap - EXIT INT TERM
            set +e
            stop_server
            exit "$status"
        }
        trap cleanup_step EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        "$fn"
    )
    rc=$?
    set -e
    end=$(date +%s)
    seconds=$((end - start))
    detail=$(head -n 1 "$STEP_DETAIL_FILE" 2>/dev/null || true)
    if [ "$rc" -eq 0 ]; then
        if [ -z "$detail" ]; then
            detail="completed"
        fi
        record_step "$name" "PASS" "$detail" "$seconds"
    elif [ "$rc" -eq 99 ]; then
        if [ -z "$detail" ]; then
            detail="skipped"
        fi
        record_step "$name" "SKIP" "$detail" "$seconds"
    else
        OVERALL_FAIL=1
        if [ -z "$detail" ]; then
            detail="failed with exit status $rc (re-run with --keep for logs)"
        else
            detail="failed with exit status $rc after: $detail (re-run with --keep for logs)"
        fi
        record_step "$name" "FAIL" "$detail" "$seconds"
    fi
}

json_escape() {
    printf '%s' "$1" | awk '
    BEGIN { ORS = ""; print "\"" }
    {
        if (NR > 1) print "\\n"
        gsub(/\\/, "\\\\")
        gsub(/"/, "\\\"")
        gsub(/\t/, "\\t")
        gsub(/\r/, "\\r")
        print
    }
    END { print "\"" }'
}

overall_status() {
    local pass_count=0 skip_count=0 fail_count=0 i=0
    while [ "$i" -lt "$STEP_COUNT" ]; do
        case "${STEP_STATUSES[$i]}" in
            PASS) pass_count=$((pass_count + 1)) ;;
            SKIP) skip_count=$((skip_count + 1)) ;;
            *) fail_count=$((fail_count + 1)) ;;
        esac
        i=$((i + 1))
    done
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY_RUN\n'
    elif [ "$fail_count" -gt 0 ] || [ "$OVERALL_FAIL" -ne 0 ]; then
        printf 'FAIL\n'
    elif [ "$skip_count" -gt 0 ]; then
        printf 'PASS_WITH_SKIPS\n'
    else
        printf 'PASS\n'
    fi
}

emit_markdown() {
    local overall=$1 finished_utc=$2 total_seconds=$3
    local pass_count=0 skip_count=0 fail_count=0 i=0 detail
    while [ "$i" -lt "$STEP_COUNT" ]; do
        case "${STEP_STATUSES[$i]}" in
            PASS) pass_count=$((pass_count + 1)) ;;
            SKIP) skip_count=$((skip_count + 1)) ;;
            *) fail_count=$((fail_count + 1)) ;;
        esac
        i=$((i + 1))
    done
    printf '### Native PostgreSQL 18 reference drills (postgres:18)\n\n'
    printf -- '- Overall: **%s** (%s pass, %s fail, %s skip)\n' "$overall" "$pass_count" "$fail_count" "$skip_count"
    printf -- '- Started: %s\n' "$STARTED_AT"
    printf -- '- Finished: %s\n' "$finished_utc"
    printf -- '- Duration: %ss\n' "$total_seconds"
    printf -- '- PostgreSQL tools: %s (%s)\n' "$PG_BIN_USE" "$POSTGRES_VERSION_LINE"
    printf -- '- Scope: native PostgreSQL 18 reference/self-check drills only; no pgrust binary or pgrust runtime behavior was exercised. pgrust compatibility remains NEEDS-VERIFICATION.\n'
    if [ "$DRY_RUN" -eq 1 ]; then
        printf -- '- Mode: dry-run (no servers started, no temporary run directory created)\n'
    fi
    printf '\n| Step | Status | Seconds | Detail |\n|---|---|---|---|\n'
    i=0
    while [ "$i" -lt "$STEP_COUNT" ]; do
        detail=$(printf '%s' "${STEP_DETAILS[$i]}" | tr '\n|' '  ')
        printf '| %s | %s | %s | %s |\n' \
            "${STEP_NAMES[$i]}" "${STEP_STATUSES[$i]}" "${STEP_SECONDS[$i]}" "$detail"
        i=$((i + 1))
    done
    printf '\n'
}

emit_json() {
    local overall=$1 finished_utc=$2 total_seconds=$3
    local i=0 sep
    printf '{\n'
    printf '  "schema_version": 1,\n'
    printf '  "kind": "native-pg18-drills",\n'
    printf '  "status": %s,\n' "$(json_escape "$overall")"
    printf '  "started_at_utc": %s,\n' "$(json_escape "$STARTED_AT")"
    printf '  "finished_at_utc": %s,\n' "$(json_escape "$finished_utc")"
    printf '  "duration_seconds": %s,\n' "$total_seconds"
    printf '  "dry_run": %s,\n' "$(if [ "$DRY_RUN" -eq 1 ]; then printf true; else printf false; fi)"
    printf '  "pg_bin": %s,\n' "$(json_escape "$PG_BIN_USE")"
    printf '  "postgres_version": %s,\n' "$(json_escape "$POSTGRES_VERSION_LINE")"
    printf '  "scope": %s,\n' "$(json_escape "native PostgreSQL 18 reference/self-check drills only; no pgrust binary or pgrust runtime behavior exercised; pgrust compatibility remains NEEDS-VERIFICATION")"
    printf '  "steps": [\n'
    while [ "$i" -lt "$STEP_COUNT" ]; do
        sep=","
        if [ "$i" -eq $((STEP_COUNT - 1)) ]; then
            sep=""
        fi
        printf '    {"name": %s, "status": %s, "seconds": %s, "detail": %s}%s\n' \
            "$(json_escape "${STEP_NAMES[$i]}")" \
            "$(json_escape "${STEP_STATUSES[$i]}")" \
            "${STEP_SECONDS[$i]}" \
            "$(json_escape "${STEP_DETAILS[$i]}")" "$sep"
        i=$((i + 1))
    done
    printf '  ]\n'
    printf '}\n'
}

write_reports() {
    local overall finished_utc total_seconds
    overall=$(overall_status)
    finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    total_seconds=$(( $(date +%s) - START_EPOCH ))
    if [ "$REPORT_APPEND" -eq 1 ]; then
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >>"$REPORT_FILE" || return 1
    else
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >"$REPORT_FILE" || return 1
        chmod 0644 "$REPORT_FILE" 2>/dev/null || true
    fi
    emit_json "$overall" "$finished_utc" "$total_seconds" >"$JSON_REPORT_FILE" || return 1
    chmod 0644 "$JSON_REPORT_FILE" 2>/dev/null || true
    info "report: $REPORT_FILE"
    info "JSON report: $JSON_REPORT_FILE"
}

STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_EPOCH=$(date +%s)

if [ "$DRY_RUN" -eq 1 ]; then
    for required_script in "${REQUIRED_REPO_SCRIPTS[@]}"; do
        bash "$ROOT_DIR/$required_script" --help >/dev/null
    done
    # Validate the replication drill check paths and flags without starting
    # servers or creating temporary run directories.
    bash "$ROOT_DIR/scripts/replication/logical_drill.sh" \
        --check --mode logical --target-flavor native \
        --pg-bin "$PG_BIN_USE" --work-dir "$WORK_ROOT" --timeout "$TIMEOUT" >/dev/null
    bash "$ROOT_DIR/scripts/replication/physical_failover_drill.sh" \
        --check --replica-flavor native \
        --pg-bin "$PG_BIN_USE" --work-dir "$WORK_ROOT" --timeout "$TIMEOUT" >/dev/null
    # Verify the documented pgrust PITR gate refuses without the explicit
    # experimental acknowledgement (exit 3), without starting any server.
    pitr_gate_rc=0
    bash "$ROOT_DIR/scripts/ops/pitr_drill.sh" \
        --source-flavor pgrust --wal-archive "$WORK_ROOT" \
        --target-time now --switch-wal >/dev/null 2>&1 || pitr_gate_rc=$?
    if [ "$pitr_gate_rc" -ne 3 ]; then
        die "pitr_drill.sh pgrust gate expected exit 3, got $pitr_gate_rc"
    fi
    # Verify the documented pgrust fault-injection gate refuses without the
    # explicit experimental acknowledgement (exit 3), without starting any
    # server or writing a report.
    fault_gate_rc=0
    bash "$ROOT_DIR/scripts/ops/fault_injection_drill.sh" \
        --target-flavor pgrust --dry-run >/dev/null 2>&1 || fault_gate_rc=$?
    if [ "$fault_gate_rc" -ne 3 ]; then
        die "fault_injection_drill.sh pgrust gate expected exit 3, got $fault_gate_rc"
    fi

    record_step "P0 logical backup + restore" "SKIP" "dry-run: backup_logical.sh/restore_drill.sh --help validated; not executed (no server started)" "0"
    record_step "P0/P1 PITR reference" "SKIP" "dry-run: pitr_drill.sh --help + pgrust gate (exit 3) validated; not executed (no server started)" "0"
    record_step "P0 fault-injection matrix (native reference)" "SKIP" "dry-run: fault_injection_drill.sh --help + pgrust gate (exit 3) validated; not executed (no server started)" "0"
    record_step "P1 logical replication (native self-check)" "SKIP" "dry-run: logical_drill.sh --help + --check --target-flavor native validated; not executed (no server started)" "0"
    record_step "P1 physical failover (native self-check)" "SKIP" "dry-run: physical_failover_drill.sh --help + --check --replica-flavor native validated; not executed (no server started)" "0"
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 0
fi

RUN_DIR=$(mktemp -d "${WORK_ROOT%/}/pgrust-native-pg18-drills.XXXXXX") || die "cannot create temporary run directory under $WORK_ROOT"
STEP_DETAIL_FILE="$RUN_DIR/step-detail.txt"
info "run directory: $RUN_DIR"

run_step "P0 logical backup + restore" step_backup_restore
run_step "P0/P1 PITR reference" step_pitr
run_step "P0 fault-injection matrix (native reference)" step_fault_injection
run_step "P1 logical replication (native self-check)" step_logical_native
run_step "P1 physical failover (native self-check)" step_physical_native

if ! write_reports; then
    die "failed to write reports"
fi

if [ "$(overall_status)" = "FAIL" ]; then
    exit 1
fi
exit 0
