#!/usr/bin/env bash
# sync_replication_drill.sh — disposable live synchronous-replication drill
# for a pgrust primary with two pgrust streaming standbys.
#
# Scope (all instances are disposable, trust auth on 127.0.0.1, private ports):
#   1. synchronous_standby_names syntax/range validation on the live server.
#   2. Priority mode FIRST 1 (s1, s2): s1 sync/sync_priority 1, s2 potential
#      priority 2; a paused synchronous standby blocks a commit (wait_event
#      SyncRep); killing s1 lets s2 take over and release the waiter.
#   3. Quorum mode ANY 1 (s1, s2): one paused candidate still commits through
#      the other (sync_state=quorum); ANY 2 blocks until both acknowledge.
#   4. remote_apply / on / remote_write: pg_wal_replay_pause() on s1 lets
#      synchronous_commit=on complete after WAL flush while the row is not
#      yet visible, and makes remote_apply wait for replay.
#   5. pg_cancel_backend() during a SyncRep wait emits the C warning and
#      commits locally; the row reaches the standby when it resumes.
#   6. Dead sync standby: commits with synchronous_commit=on block (no silent
#      RPO>0 success), local commits proceed; kill the primary, promote s1,
#      verify acked rows survive and timeline bumps; a promoted node with
#      synchronous_standby_names still set blocks until the GUC is cleared,
#      then wakes and commits normally.
#
# This is disposable-artifact validation of the synchronous-commit safety
# property (an acknowledged commit has been flushed/applied by the synced
# standby). It is NOT production HA/failover evidence: no fencing, no
# automatic failover, no quorum manager, no soak/high-load run. pgrust
# promotion remains gated/experimental; native PostgreSQL 18 stays the
# source of truth.
#
# Options:
#   --pg-bin DIR             Official PostgreSQL 18 bin dir containing psql,
#                            pg_basebackup, pg_verifybackup (or PG_BIN).
#   --pgrust-bin DIR         Directory with pgrust postgres and initdb.
#   --pgrust-share-dir DIR   pgrust share/ dir containing postgres.bki.
#   --primary-port PORT      Disposable primary port (default 55452; 5432 refused).
#   --replica1-port PORT     Disposable s1 port (default 55453).
#   --replica2-port PORT     Disposable s2 port (default 55454).
#   --work-dir DIR           Writable work dir for disposable clusters.
#   --report FILE            Write the JSON report to FILE (also stdout).
#   --timeout SEC            Per-wait timeout in seconds (default 30).
#   --keep                   Keep the run directory on exit.
#   --check                  Validate tools/versions/ports/work dir and print
#                            the planned scenarios; start no server, write
#                            nothing, use no temp dirs.
#   -h, --help               Show this help.
#
# Exit codes: 0 PASS, 1 failure, 2 usage/validation error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${REPL_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${REPL_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
TIMEOUT=30
PRIMARY_PORT=55452
REPLICA1_PORT=55453
REPLICA2_PORT=55454

PG_PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PG_TOOLS_VERSION=""
PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_SHARE=""
PGRUST_VERSION=""
PGRUST_INITDB_VERSION=""

RUN_DIR=""
STEPS_FILE=""
PENDING_CLIENT_PID=""
CURRENT_STEP=""
PRIMARY_VERSION_LINE=""

usage() {
    cat <<'EOF'
Usage: sync_replication_drill.sh [options]

Disposable live synchronous-replication drill: pgrust primary + two pgrust
standbys covering synchronous_standby_names validation, FIRST priority
takeover, ANY quorum, remote_apply vs on with replay paused, SyncRep cancel,
dead-standby blocking, promotion RPO=0 for acked commits, and clearing sync
config on the promoted node.

Options:
  --pg-bin DIR             Official PostgreSQL 18 bin dir with psql,
                           pg_basebackup, pg_verifybackup (or PG_BIN).
  --pgrust-bin DIR         Directory containing pgrust postgres and initdb.
  --pgrust-share-dir DIR   pgrust share/ directory containing postgres.bki.
  --primary-port PORT      Primary port (default 55452; 5432 is refused).
  --replica1-port PORT     First standby port (default 55453).
  --replica2-port PORT     Second standby port (default 55454).
  --work-dir DIR           Writable directory for disposable clusters.
  --report FILE            Write the JSON report to FILE (stdout gets it too).
  --timeout SEC            Wait timeout in seconds for sync/catch-up steps.
  --keep                   Keep the disposable run directory on exit.
  --check                  Validate tools/versions/ports/work dir and print
                           the planned scenarios without starting a server or
                           creating temp directories.
  -h, --help               Show this help.

Notes:
  - Official PostgreSQL 18 tools (psql, pg_basebackup, pg_verifybackup) are
    required; pgrust release tarballs do not ship them.
  - pgrust promotion is experimental/gated elsewhere; this drill exercises it
    only on disposable clusters to verify synchronous-commit RPO=0 for acked
    commits and honest sync-state reset behavior. It is not production HA
    evidence: no fencing, no automatic failover, no quorum manager, no soak.
  - Passwords are never used; disposable clusters use trust on 127.0.0.1.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s\n' "$*" >&2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

validate_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$1" -lt 1024 ] || [ "$1" -gt 65535 ]; then
        return 1
    fi
    if [ "$1" -eq 5432 ]; then
        return 2
    fi
    return 0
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
        --pgrust-bin|--pgrust-postgres)
            need_value "$1" "$#"
            PGRUST_BIN_DIR=$2
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN_DIR=${1#*=}
            shift
            ;;
        --pgrust-share-dir)
            need_value "$1" "$#"
            PGRUST_PGSHAREDIR=$2
            shift 2
            ;;
        --pgrust-share-dir=*)
            PGRUST_PGSHAREDIR=${1#*=}
            shift
            ;;
        --primary-port)
            need_value "$1" "$#"
            PRIMARY_PORT=$2
            shift 2
            ;;
        --primary-port=*)
            PRIMARY_PORT=${1#*=}
            shift
            ;;
        --replica1-port)
            need_value "$1" "$#"
            REPLICA1_PORT=$2
            shift 2
            ;;
        --replica1-port=*)
            REPLICA1_PORT=${1#*=}
            shift
            ;;
        --replica2-port)
            need_value "$1" "$#"
            REPLICA2_PORT=$2
            shift 2
            ;;
        --replica2-port=*)
            REPLICA2_PORT=${1#*=}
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
        --check)
            CHECK_ONLY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 600 ]; then
    usage_error "--timeout must be between 1 and 600 seconds"
fi

for spec in "primary:$PRIMARY_PORT" "replica1:$REPLICA1_PORT" "replica2:$REPLICA2_PORT"; do
    name=${spec%%:*}
    port=${spec#*:}
    rc=0
    validate_port "$port" || rc=$?
    if [ "$rc" -eq 2 ]; then
        usage_error "$name port 5432 is reserved; choose a private port"
    elif [ "$rc" -ne 0 ]; then
        usage_error "$name port '$port' must be an integer in 1024..65535"
    fi
done
if [ "$PRIMARY_PORT" = "$REPLICA1_PORT" ] || [ "$PRIMARY_PORT" = "$REPLICA2_PORT" ] || [ "$REPLICA1_PORT" = "$REPLICA2_PORT" ]; then
    usage_error "primary/replica1/replica2 ports must be distinct"
fi

if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    usage_error "--work-dir '$WORK_DIR' must be an existing writable directory"
fi

resolve_pg_tool() {
    local label=$1
    local tool=$2
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="$PG_BIN/$tool"
    else
        path=$(command -v "$tool" 2>/dev/null || true)
    fi
    if [ -z "$path" ] || [ ! -f "$path" ] || [ ! -x "$path" ]; then
        usage_error "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable (set --pg-bin/PG_BIN)"
    fi
    printf '%s\n' "$path"
}

PG_PSQL=$(resolve_pg_tool psql psql)
PG_BASEBACKUP=$(resolve_pg_tool pg_basebackup pg_basebackup)
PG_VERIFYBACKUP=$(resolve_pg_tool pg_verifybackup pg_verifybackup)

for tool in "$PG_PSQL" "$PG_BASEBACKUP" "$PG_VERIFYBACKUP"; do
    label=$(basename "$tool")
    version=$("$tool" --version 2>&1 || true)
    case "$version" in
        *PostgreSQL*) ;;
        *) usage_error "official PG$REQUIRED_PG_MAJOR tool '$label' version not recognized: $version" ;;
    esac
    case "$version" in
        *" 18."*|*" 18 ") ;;
        *) usage_error "official PG$REQUIRED_PG_MAJOR required; '$label' reports: $version" ;;
    esac
    if [ "$label" = "psql" ]; then PG_TOOLS_VERSION=$version; fi
done

if [ -z "$PGRUST_BIN_DIR" ]; then
    if [ -n "${PGRUST_BIN:-}" ]; then
        PGRUST_BIN_DIR=$PGRUST_BIN
    else
        usage_error "--pgrust-bin (or PGRUST_BIN_DIR) is required"
    fi
fi
PGRUST_POSTGRES="$PGRUST_BIN_DIR/postgres"
PGRUST_INITDB="$PGRUST_BIN_DIR/initdb"
if [ ! -f "$PGRUST_POSTGRES" ] || [ ! -x "$PGRUST_POSTGRES" ]; then
    usage_error "pgrust postgres binary not found or not executable: $PGRUST_POSTGRES"
fi
if [ ! -f "$PGRUST_INITDB" ] || [ ! -x "$PGRUST_INITDB" ]; then
    usage_error "pgrust initdb binary not found or not executable: $PGRUST_INITDB"
fi
PGRUST_VERSION=$("$PGRUST_POSTGRES" --version 2>&1 || true)
PGRUST_INITDB_VERSION=$("$PGRUST_INITDB" --version 2>&1 || true)
case "$PGRUST_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) usage_error "postgres at $PGRUST_POSTGRES is not a pgrust binary (version: $PGRUST_VERSION)" ;;
esac
case "$PGRUST_INITDB_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) usage_error "initdb at $PGRUST_INITDB is not a pgrust binary (version: $PGRUST_INITDB_VERSION)" ;;
esac
if [ -z "$PGRUST_PGSHAREDIR" ]; then
    PGRUST_PGSHAREDIR="$PGRUST_BIN_DIR/share"
fi
if [ ! -d "$PGRUST_PGSHAREDIR" ] || [ ! -f "$PGRUST_PGSHAREDIR/postgres.bki" ]; then
    usage_error "pgrust share directory missing postgres.bki: $PGRUST_PGSHAREDIR (set --pgrust-share-dir)"
fi
PGRUST_SHARE=$PGRUST_PGSHAREDIR

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf 'sync_replication_drill: check OK\n'
    printf 'pg_tools: %s\n' "$PG_TOOLS_VERSION"
    printf 'pgrust: %s\n' "$PGRUST_VERSION"
    printf 'pgrust_initdb: %s\n' "$PGRUST_INITDB_VERSION"
    printf 'pgrust_share: %s\n' "$PGRUST_SHARE"
    printf 'ports: primary=%s replica1=%s replica2=%s\n' "$PRIMARY_PORT" "$REPLICA1_PORT" "$REPLICA2_PORT"
    printf 'work_dir: %s\n' "$WORK_DIR"
    printf 'scenarios: config-validation priority-first-takeover quorum-any1-any2 remote-apply-replay-pause cancel-wait dead-standby promotion-rpo0 promoted-sync-reset\n'
    exit 0
fi

# ---------------------------------------------------------------------------
# Live drill
# ---------------------------------------------------------------------------

info "sync_replication_drill: $PGRUST_VERSION / $PGRUST_INITDB_VERSION / $PG_TOOLS_VERSION"
info "ports: primary=$PRIMARY_PORT replica1=$REPLICA1_PORT replica2=$REPLICA2_PORT"

RUN_DIR=$(mktemp -d "$WORK_DIR/sync-rep-drill.XXXXXX")
STEPS_FILE="$RUN_DIR/steps.tsv"
: > "$STEPS_FILE"
PRIMARY_DATA="$RUN_DIR/primary"
R1_DATA="$RUN_DIR/r1"
R2_DATA="$RUN_DIR/r2"
SOCKET_DIR="$RUN_DIR/sock"
LOG_DIR="$RUN_DIR/logs"
mkdir -p "$PRIMARY_DATA" "$R1_DATA" "$R2_DATA" "$SOCKET_DIR" "$LOG_DIR"
PRIMARY_LOG="$LOG_DIR/primary.log"
R1_LOG="$LOG_DIR/r1.log"
R2_LOG="$LOG_DIR/r2.log"

export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
ulimit -s 65520 2>/dev/null || true

p_sql() {
    "$PG_PSQL" -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -d postgres -At "$@"
}
r1_sql() {
    "$PG_PSQL" -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$REPLICA1_PORT" -U postgres -d postgres -At "$@"
}
r2_sql() {
    "$PG_PSQL" -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$REPLICA2_PORT" -U postgres -d postgres -At "$@"
}

pids_of() {
    ps -eo pid,args | awk -v d="$1" 'index($0, d) && $0 !~ /awk/ {print $1}'
}
stop_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -STOP "$p" 2>/dev/null || true
    done
}
cont_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -CONT "$p" 2>/dev/null || true
    done
}
kill_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -9 "$p" 2>/dev/null || true
    done
}
# shellcheck disable=SC2329
term_tree() {
    local d=$1
    local p
    cont_tree "$d"
    for p in $(pids_of "$d"); do
        kill -INT "$p" 2>/dev/null || true
    done
    sleep 1
    kill_tree "$d"
}

# shellcheck disable=SC2329
json_escape() {
    printf '%s' "$1" | tr '\n\t' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

now_ms() {
    date +%s
}

record_step() {
    local name=$1
    local status=$2
    local detail=$3
    local secs=$4
    printf '%s\t%s\t%s\t%s\n' "$status" "$name" "$detail" "$secs" >> "$STEPS_FILE"
    info "[$status] $name ($secs s): $detail"
}

die() {
    record_step "${CURRENT_STEP:-drill}" "FAIL" "$1" 0
    exit 1
}

# shellcheck disable=SC2329
write_report() {
    local rc=$1
    local status="FAIL"
    local first=1
    if [ "$rc" -eq 0 ]; then status="PASS"; fi
    {
        printf '{\n'
        printf '  "drill": "sync_replication",\n'
        printf '  "status": "%s",\n' "$status"
        printf '  "exit_code": %s,\n' "$rc"
        printf '  "pg_tools_version": "%s",\n' "$(json_escape "$PG_TOOLS_VERSION")"
        printf '  "pgrust_version": "%s",\n' "$(json_escape "$PGRUST_VERSION")"
        printf '  "primary_version_line": "%s",\n' "$(json_escape "${PRIMARY_VERSION_LINE:-}")"
        printf '  "ports": {"primary": %s, "replica1": %s, "replica2": %s},\n' "$PRIMARY_PORT" "$REPLICA1_PORT" "$REPLICA2_PORT"
        printf '  "steps": [\n'
        if [ -f "$STEPS_FILE" ]; then
            while IFS='	' read -r s_status s_name s_detail s_secs; do
                if [ "$first" -eq 0 ]; then printf ',\n'; fi
                first=0
                printf '    {"name": "%s", "status": "%s", "detail": "%s", "seconds": %s}' \
                    "$(json_escape "$s_name")" "$(json_escape "$s_status")" \
                    "$(json_escape "$s_detail")" "${s_secs:-0}"
            done < "$STEPS_FILE"
        fi
        printf '\n  ]\n}\n'
    }
}

# shellcheck disable=SC2329
cleanup() {
    local rc=$?
    set +e
    if [ -n "$PENDING_CLIENT_PID" ]; then
        kill "$PENDING_CLIENT_PID" 2>/dev/null || true
        wait "$PENDING_CLIENT_PID" 2>/dev/null || true
    fi
    if [ -n "$RUN_DIR" ]; then
        cont_tree "$R1_DATA" 2>/dev/null || true
        cont_tree "$R2_DATA" 2>/dev/null || true
        cont_tree "$PRIMARY_DATA" 2>/dev/null || true
        term_tree "$R2_DATA" 2>/dev/null || true
        term_tree "$R1_DATA" 2>/dev/null || true
        term_tree "$PRIMARY_DATA" 2>/dev/null || true
        write_report "$rc" > "$RUN_DIR/report.json" 2>/dev/null || true
        if [ -n "$REPORT_FILE" ]; then
            write_report "$rc" > "$REPORT_FILE" 2>/dev/null || true
        fi
        write_report "$rc" || true
        if [ "$KEEP" -eq 1 ]; then
            info "kept run directory: $RUN_DIR"
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT

wait_for_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(p_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_for_r1_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(r1_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_ready_port() {
    local port=$1
    local desc=$2
    local log=$3
    local data=$4
    local end=$(( $(date +%s) + TIMEOUT * 2 ))
    while :; do
        if "$PG_PSQL" -X -h 127.0.0.1 -p "$port" -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        if [ -n "$data" ] && [ -z "$(pids_of "$data")" ]; then
            tail -n 40 "$log" >&2 || true
            die "$desc exited before becoming ready"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            tail -n 40 "$log" >&2 || true
            die "$desc did not become ready within timeout"
        fi
        sleep 0.25
    done
}

start_background_commit() {
    local out=$1
    local sql=$2
    "$PG_PSQL" -X -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -d postgres -At \
        -c "$sql" >"$out" 2>&1 &
    PENDING_CLIENT_PID=$!
}

client_alive() {
    [ -n "$PENDING_CLIENT_PID" ] && kill -0 "$PENDING_CLIENT_PID" 2>/dev/null
}

wait_client_complete() {
    local desc=$1
    local timeout=$2
    local pid=$PENDING_CLIENT_PID
    local end=$(( $(date +%s) + timeout ))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$end" ]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            PENDING_CLIENT_PID=""
            die "timed out waiting for $desc"
        fi
        sleep 0.1
    done
    local rc=0
    if wait "$pid"; then rc=0; else rc=$?; fi
    PENDING_CLIENT_PID=""
    if [ "$rc" -ne 0 ]; then
        die "$desc exited with status $rc"
    fi
}

wait_sync_state() {
    local desc=$1
    local app=$2
    local priority=$3
    local state=$4
    wait_for_sql "$desc" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = '$app' AND sync_priority = $priority AND sync_state = '$state') = 1" \
        "t"
}

reload_sync_names() {
    local value=$1
    p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '$value';" >/dev/null || die "ALTER SYSTEM synchronous_standby_names='$value' failed"
    p_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf failed"
}

start_replica_process() {
    local data=$1
    local log=$2
    local port=$3
    (
        cd "$RUN_DIR"
        exec "$PGRUST_POSTGRES" -D "$data" -k "$SOCKET_DIR" -p "$port" \
            -c listen_addresses=127.0.0.1 -c io_method=sync -c max_stack_depth=60000
    ) >>"$log" 2>&1 &
}

# --- Step 1: create disposable primary + basebackup ------------------------

CURRENT_STEP="prepare_clusters"
t0=$(now_ms)
"$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
    -U postgres -A trust --data-checksums >"$LOG_DIR/primary-initdb.log" 2>&1 \
    || die "pgrust initdb failed (see $LOG_DIR/primary-initdb.log)"
cat >> "$PRIMARY_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCKET_DIR'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
hot_standby = on
wal_receiver_status_interval = 1
log_min_messages = debug1
EOF
cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
(
    cd "$RUN_DIR"
    exec "$PGRUST_POSTGRES" -D "$PRIMARY_DATA" -k "$SOCKET_DIR" -p "$PRIMARY_PORT" \
        -c listen_addresses=127.0.0.1 -c io_method=sync -c max_stack_depth=60000
) >"$PRIMARY_LOG" 2>&1 &
wait_ready_port "$PRIMARY_PORT" "primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
PRIMARY_VERSION_LINE=$(p_sql -c "SELECT version()" 2>/dev/null || true)
case "$PRIMARY_VERSION_LINE" in
    *pgrust*) ;;
    *) die "primary does not report pgrust: $PRIMARY_VERSION_LINE" ;;
esac
p_sql -c "CREATE TABLE sync_drill_items (id int PRIMARY KEY, note text); INSERT INTO sync_drill_items VALUES (0, 'seed');" >/dev/null \
    || die "failed to create/seed sync_drill_items"
record_step "start_primary" "PASS" "$PRIMARY_VERSION_LINE" "$(( $(now_ms) - t0 ))"

CURRENT_STEP="basebackup_and_standbys"
t0=$(now_ms)
"$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$R1_DATA" \
    -X stream -c fast -w >"$LOG_DIR/r1-basebackup.log" 2>&1 \
    || die "pg_basebackup for s1 failed"
"$PG_VERIFYBACKUP" "$R1_DATA" >"$LOG_DIR/r1-verifybackup.log" 2>&1 \
    || die "pg_verifybackup for s1 failed"
"$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$R2_DATA" \
    -X stream -c fast -w >"$LOG_DIR/r2-basebackup.log" 2>&1 \
    || die "pg_basebackup for s2 failed"
"$PG_VERIFYBACKUP" "$R2_DATA" >"$LOG_DIR/r2-verifybackup.log" 2>&1 \
    || die "pg_verifybackup for s2 failed"

# s1 copies synchronous_standby_names='s1' into its persistent config, like a
# standby cloned from a primary that had the setting in postgresql.conf. This
# lets the promoted-node step prove a promoted server still configured as a
# sync primary blocks until the GUC is cleared (no automatic reset).
cat > "$R1_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
cat >> "$R1_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $REPLICA1_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
wal_receiver_status_interval = 1
synchronous_standby_names = 's1'
log_min_messages = debug1
primary_conninfo = 'host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=s1 connect_timeout=10'
EOF
: > "$R1_DATA/standby.signal"
cat > "$R2_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
cat >> "$R2_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $REPLICA2_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
wal_receiver_status_interval = 1
log_min_messages = debug1
primary_conninfo = 'host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=s2 connect_timeout=10'
EOF
: > "$R2_DATA/standby.signal"
start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT"
start_replica_process "$R2_DATA" "$R2_LOG" "$REPLICA2_PORT"
wait_ready_port "$REPLICA1_PORT" "replica s1" "$R1_LOG" "$R1_DATA"
wait_ready_port "$REPLICA2_PORT" "replica s2" "$R2_LOG" "$R2_DATA"
r1_in_recovery=$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
r2_in_recovery=$(r2_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
if [ "$r1_in_recovery" != "t" ] || [ "$r2_in_recovery" != "t" ]; then
    die "standbys not in recovery (s1='$r1_in_recovery' s2='$r2_in_recovery')"
fi
wait_for_sql "two streaming standbys" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming') = 2" "t"
record_step "basebackup_and_standbys" "PASS" "official pg_basebackup + pg_verifybackup for s1,s2; both in recovery and streaming" "$(( $(now_ms) - t0 ))"

# --- Step 2: synchronous_standby_names validation --------------------------

CURRENT_STEP="config_validation"
t0=$(now_ms)
initial_names=$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$initial_names" ]; then
    die "expected empty initial synchronous_standby_names, got '$initial_names'"
fi
if p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '2 (';" >"$LOG_DIR/bad-syntax.out" 2>&1; then
    die "invalid synchronous_standby_names syntax was accepted"
fi
if ! grep -q "syntax error" "$LOG_DIR/bad-syntax.out"; then
    die "invalid syntax error did not mention syntax error: $(cat "$LOG_DIR/bad-syntax.out")"
fi
if p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '0 (s1)';" >"$LOG_DIR/bad-range.out" 2>&1; then
    die "synchronous_standby_names num_sync=0 was accepted"
fi
if ! grep -q "must be greater than zero" "$LOG_DIR/bad-range.out"; then
    die "num_sync=0 error missing expected message: $(cat "$LOG_DIR/bad-range.out")"
fi
after_invalid=$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$after_invalid" ]; then
    die "invalid setting changed synchronous_standby_names to '$after_invalid'"
fi
record_step "config_validation" "PASS" "invalid syntax and num_sync=0 rejected; prior empty setting preserved" "$(( $(now_ms) - t0 ))"

# --- Step 3: priority FIRST 1 takeover -------------------------------------

CURRENT_STEP="priority_takeover"
t0=$(now_ms)
reload_sync_names "FIRST 1 (s1, s2)"
wait_sync_state "s1 sync priority 1" "s1" 1 "sync"
wait_sync_state "s2 potential priority 2" "s2" 2 "potential"
stop_tree "$R1_DATA"
sleep 0.4
PRIO_OUT="$RUN_DIR/prio_commit.out"
start_background_commit "$PRIO_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (100, 'priority_takeover');"
sleep 1.5
if ! client_alive; then
    die "commit did not block while priority sync standby s1 was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE 'SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (100%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "paused priority commit wait_event='$wait_event' (expected SyncRep)"
fi
kill_tree "$R1_DATA"
sleep 0.5
wait_client_complete "priority takeover commit" "$TIMEOUT"
if ! grep -q "INSERT 0 1" "$PRIO_OUT"; then
    die "priority takeover commit output unexpected: $(cat "$PRIO_OUT")"
fi
wait_sync_state "s2 sync takeover priority 2" "s2" 2 "sync"
sleep 0.3
if [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 100" 2>/dev/null || true)" != "1" ]; then
    die "s2 did not apply priority takeover row 100"
fi
# Restart s1 so the quorum and remote_apply steps have two standbys again.
start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT"
wait_ready_port "$REPLICA1_PORT" "restarted s1" "$R1_LOG" "$R1_DATA"
wait_for_sql "s1 reconnects streaming" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming') = 1" "t"
record_step "priority_takeover" "PASS" "FIRST 1: s1 sync/priority1,s2 potential/priority2; paused s1 blocked commit (wait_event SyncRep); killing s1 let s2 takeover priority2/release and apply row 100; s1 restarted" "$(( $(now_ms) - t0 ))"

# --- Step 4: quorum ANY 1 / ANY 2 ------------------------------------------

CURRENT_STEP="quorum"
t0=$(now_ms)
reload_sync_names "ANY 1 (s1, s2)"
wait_for_sql "two quorum candidates" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE sync_priority = 1 AND sync_state = 'quorum') = 2" "t"
stop_tree "$R1_DATA"
sleep 0.4
start_background_commit "$RUN_DIR/any1_commit.out" "INSERT INTO sync_drill_items VALUES (200, 'quorum_any1');"
wait_client_complete "ANY 1 commit with s1 paused" 5
if ! grep -q "INSERT 0 1" "$RUN_DIR/any1_commit.out"; then
    die "ANY 1 commit failed: $(cat "$RUN_DIR/any1_commit.out")"
fi
if [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 200" 2>/dev/null || true)" != "1" ]; then
    die "ANY 1 commit row 200 not applied on s2"
fi
cont_tree "$R1_DATA"
sleep 1
reload_sync_names "ANY 2 (s1, s2)"
wait_for_sql "two quorum candidates ANY 2" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE sync_priority = 1 AND sync_state = 'quorum') = 2" "t"
stop_tree "$R1_DATA"
sleep 0.4
AN2_OUT="$RUN_DIR/any2_commit.out"
start_background_commit "$AN2_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (201, 'quorum_any2');"
sleep 1.5
if ! client_alive; then
    die "ANY 2 commit completed while s1 was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE 'SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (201%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "ANY 2 paused commit wait_event='$wait_event' (expected SyncRep)"
fi
cont_tree "$R1_DATA"
sleep 0.3
wait_client_complete "ANY 2 commit after s1 resume" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 201" 2>/dev/null || true)" != "1" ] || \
   [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 201" 2>/dev/null || true)" != "1" ]; then
    die "ANY 2 row 201 missing on a standby"
fi
record_step "quorum" "PASS" "ANY 1: both quorum/priority1, paused s1 still committed via s2 (row 200); ANY 2: paused s1 blocked (wait_event SyncRep), resume released (row 201 on s1+s2)" "$(( $(now_ms) - t0 ))"

# --- Step 5: remote_apply vs on with replay paused -------------------------

CURRENT_STEP="remote_apply"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync priority 1" "s1" 1 "sync"
wait_for_sql "s2 async priority 0" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's2' AND sync_priority = 0 AND sync_state = 'async') = 1" "t"
r1_sql -c "SELECT pg_wal_replay_pause()" >/dev/null || die "pg_wal_replay_pause failed on s1"
sleep 0.5
paused_state=$(r1_sql -c "SELECT pg_is_wal_replay_paused()" 2>/dev/null || true)
if [ "$paused_state" != "t" ]; then
    die "s1 did not report pg_is_wal_replay_paused()=t (got '$paused_state')"
fi
start_background_commit "$RUN_DIR/on_commit.out" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (300, 'on_paused_replay');"
wait_client_complete "synchronous_commit=on with replay paused" 5
primary_lsn=$(p_sql -c "SELECT pg_current_wal_lsn()" 2>/dev/null || true)
sleep 1.2
pgrust_visible_300=$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 300" 2>/dev/null || true)
if [ "$pgrust_visible_300" != "0" ]; then
    die "row 300 unexpectedly visible on s1 while replay paused"
fi
flush_lsn=$(p_sql -c "SELECT coalesce(flush_lsn::text, '') FROM pg_stat_replication WHERE application_name = 's1'" 2>/dev/null || true)
if [ -z "$flush_lsn" ] || [ "$flush_lsn" = "0/0" ]; then
    die "s1 flush_lsn missing from pg_stat_replication: '$flush_lsn'"
fi
start_background_commit "$RUN_DIR/apply_commit.out" "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (301, 'remote_apply_paused_replay');"
sleep 1.5
if ! client_alive; then
    die "remote_apply commit did not block while s1 replay was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%remote_apply_paused_replay%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "remote_apply paused commit wait_event='$wait_event' (expected SyncRep)"
fi
r1_sql -c "SELECT pg_wal_replay_resume()" >/dev/null || die "pg_wal_replay_resume failed on s1"
wait_client_complete "remote_apply after replay resume" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 301" 2>/dev/null || true)" != "1" ]; then
    die "row 301 not visible on s1 after remote_apply commit returned"
fi
start_background_commit "$RUN_DIR/write_commit.out" "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (302, 'remote_write');"
wait_client_complete "remote_write commit" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 302" 2>/dev/null || true)" != "1" ]; then
    die "row 302 not applied on s1 after remote_write"
fi
record_step "remote_apply" "PASS" "s1 sync/priority1 s2 async/priority0; replay paused: on commit completed with flush_lsn=$flush_lsn primary_lsn=$primary_lsn while s1 row 300 not visible; remote_apply blocked (wait_event SyncRep) until pg_wal_replay_resume then row 301 visible; remote_write row 302 acked" "$(( $(now_ms) - t0 ))"

# --- Step 6: cancel a SyncRep wait -----------------------------------------

CURRENT_STEP="cancel_wait"
t0=$(now_ms)
stop_tree "$R1_DATA"
sleep 0.4
CANCEL_OUT="$RUN_DIR/cancel_commit.out"
start_background_commit "$CANCEL_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (320, 'cancel_me');"
sleep 1.2
if ! client_alive; then
    die "cancel-wait commit did not block while s1 paused"
fi
victim_pid=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%cancel_me%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$victim_pid" ]; then
    die "could not find victim backend for cancel test"
fi
cancel_ok=$(p_sql -c "SELECT pg_cancel_backend($victim_pid)" 2>/dev/null || true)
if [ "$cancel_ok" != "t" ]; then
    die "pg_cancel_backend($victim_pid) returned '$cancel_ok'"
fi
wait_client_complete "canceled SyncRep commit" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$CANCEL_OUT"; then
    die "canceled commit missing C warning: $(cat "$CANCEL_OUT")"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 320" 2>/dev/null || true)" != "1" ]; then
    die "canceled commit row 320 not committed locally"
fi
cont_tree "$R1_DATA"
sleep 0.8
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 320" 2>/dev/null || true)" != "1" ]; then
    die "canceled commit row 320 did not reach s1 after resume"
fi
record_step "cancel_wait" "PASS" "paused s1: commit waited on SyncRep; pg_cancel_backend emitted C warning, committed locally, row 320 reached s1 after resume" "$(( $(now_ms) - t0 ))"

# --- Step 7: dead standby, promotion RPO=0, promoted sync reset ------------

CURRENT_STEP="promotion_rpo0"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync before promotion" "s1" 1 "sync"
p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (400, 'acked_on');" >/dev/null || die "acked on commit failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (401, 'acked_apply');" >/dev/null || die "acked apply commit failed"
p_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (402, 'acked_write');" >/dev/null || die "acked write commit failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (403, 'acked_marker');" >/dev/null || die "acked marker commit failed"
acked_ids=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400" 2>/dev/null || true)
r1_ids=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400" 2>/dev/null || true)
if [ "$acked_ids" != "$r1_ids" ]; then
    die "acked rows differ before promotion: primary='$acked_ids' s1='$r1_ids'"
fi
primary_tli=$(p_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
case "$primary_tli" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
    *) die "unexpected primary timeline hex '$primary_tli'" ;;
esac
# Dead sync standby: switch to s2 (the sync standby), kill it, and verify a
# synchronous_commit=on commit blocks (no silent RPO>0 success) while a local
# commit still completes.
reload_sync_names "s2"
wait_sync_state "s2 sync before kill" "s2" 1 "sync"
kill_tree "$R2_DATA"
sleep 1.5
DEAD_OUT="$RUN_DIR/dead_standby.out"
start_background_commit "$DEAD_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (410, 'dead_standby_blocks');"
sleep 1.5
if ! client_alive; then
    die "commit completed with sync standby s2 dead while synchronous_standby_names='s2'"
fi
dead_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%dead_standby_blocks%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$dead_wait" != "SyncRep" ]; then
    die "dead-standby commit wait_event='$dead_wait' (expected SyncRep)"
fi
dead_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%dead_standby_blocks%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$dead_victim" ]; then
    die "could not find dead-standby victim backend"
fi
p_sql -c "SELECT pg_cancel_backend($dead_victim)" >/dev/null 2>&1 || die "pg_cancel_backend on dead-standby waiter failed"
wait_client_complete "dead-standby canceled commit" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$DEAD_OUT"; then
    die "dead-standby canceled commit missing C warning: $(cat "$DEAD_OUT")"
fi
local_sql_rc=0
p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (411, 'local_during_dead');" >/dev/null 2>&1 || local_sql_rc=$?
if [ "$local_sql_rc" -ne 0 ]; then
    die "synchronous_commit=local failed while sync standby dead"
fi
# Switch back to live s1 as the sync standby, then kill the primary and
# promote s1 (still running; its postgresql.conf copied 's1').
reload_sync_names "s1"
wait_sync_state "s1 sync before promotion kill" "s1" 1 "sync"
kill_tree "$PRIMARY_DATA"
sleep 1
# Promote s1.
promote_out=$(r1_sql -c "SELECT pg_promote(true, 60)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on s1 failed: $promote_out"
fi
wait_for_r1_sql "s1 out of recovery" "$TIMEOUT" "SELECT NOT pg_is_in_recovery()" "t"
promoted_tli=$(r1_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
case "$promoted_tli" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
    *) die "unexpected promoted timeline hex '$promoted_tli'" ;;
esac
tl_primary=$((16#$primary_tli))
tl_promoted=$((16#$promoted_tli))
if [ "$tl_promoted" -ne $((tl_primary + 1)) ]; then
    die "promotion timeline did not bump: primary=$primary_tli promoted=$promoted_tli"
fi
promoted_ids=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400 AND id <= 403" 2>/dev/null || true)
if [ "$promoted_ids" != "$acked_ids" ]; then
    die "acked rows lost on promotion: expected '$acked_ids' got '$promoted_ids'"
fi
promoted_repl=$(r1_sql -c "SELECT count(*) FROM pg_stat_replication" 2>/dev/null || true)
if [ "$promoted_repl" != "0" ]; then
    die "promoted pg_stat_replication not empty (count=$promoted_repl)"
fi
promoted_sync=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ "$promoted_sync" != "s1" ]; then
    die "promoted node did not retain copied synchronous_standby_names='s1' (got '$promoted_sync')"
fi
# A promoted node that still has synchronous_standby_names set must block
# new synchronous commits (documented PG behavior), and clearing the GUC
# must wake the waiter rather than hanging forever.
PROM_OUT="$RUN_DIR/promoted_still_sync.out"
( "$PG_PSQL" -X -h 127.0.0.1 -p "$REPLICA1_PORT" -U postgres -d postgres -At \
    -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (420, 'promoted_still_sync');" >"$PROM_OUT" 2>&1 ) &
PENDING_CLIENT_PID=$!
sleep 1.2
if ! client_alive; then
    die "promoted node commit with synchronous_standby_names still set did not block"
fi
prom_wait=$(r1_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%promoted_still_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$prom_wait" != "SyncRep" ]; then
    die "promoted sync wait_event='$prom_wait' (expected SyncRep)"
fi
r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null || die "ALTER SYSTEM clear sync names on promoted node failed"
r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on promoted node failed"
wait_client_complete "promoted commit after clearing sync names" "$TIMEOUT"
if ! grep -q "INSERT 0 1" "$PROM_OUT"; then
    die "promoted commit output unexpected: $(cat "$PROM_OUT")"
fi
cleared_sync=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$cleared_sync" ]; then
    die "promoted synchronous_standby_names not cleared: '$cleared_sync'"
fi
if ! "$PG_PSQL" -X -h 127.0.0.1 -p "$REPLICA1_PORT" -U postgres -d postgres -At \
    -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (421, 'promoted_cleared');" >/dev/null 2>&1; then
    die "promoted commit after clearing sync names failed"
fi
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 421" 2>/dev/null || true)" != "1" ]; then
    die "row 421 missing on promoted node"
fi
record_step "promotion_rpo0" "PASS" "dead sync standby s2 blocked on commit (wait_event SyncRep) until canceled; local commit succeeded; promoted s1 with acked rows=[$promoted_ids], timeline $primary_tli->$promoted_tli, pg_stat_replication empty; copied sync names still set blocked row 420 until cleared, then waking commit + row 421 succeeded" "$(( $(now_ms) - t0 ))"

CURRENT_STEP="drill_complete"
exit 0
