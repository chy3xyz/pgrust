#!/usr/bin/env bash
# connection_soak.sh — repeatable connection-scale and memory soak driver.
#
# Connects an existing pgrust (or PostgreSQL 18 comparison) server, holds a
# configurable number of idle and/or active read-only clients, samples server
# RSS/PSS/threads, connection/admission counters, client errors/timeouts and
# disk use, writes samples.csv, and asks soak_report.py to write summary.json
# with pass/fail against configurable thresholds.
#
# Safety:
#   * Never modifies data, server configuration, or sysctls.
#   * Only SELECT/SHOW-style read-only workload queries (--active-query is
#     validated); no DDL/DML.
#   * Cleans up only the child processes it spawned itself.
#   * The server must already be running; this script does not start/stop it.
#
# Compatible with macOS bash 3.2 and Linux bash (no associative arrays).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANALYZER="$SCRIPT_DIR/soak_report.py"

EX_USAGE=2
EX_PREREQ=3

# Defaults.
HOST="127.0.0.1"
PORT="5432"
PGUSER="postgres"
DBNAME="postgres"
IDLE_CONNS=100
ACTIVE_CONNS=0
HOLD_SECONDS=300
SAMPLE_INTERVAL=5
RAMP_STEPS=1
RAMP_INTERVAL=1
JOBS=""
ACTIVE_QUERY="SELECT 1;"
PSQL_OPT=""
PGBENCH_OPT=""
PG_BIN_OPT="${PG_BIN:-}"
SERVER_PID=""
PGREP_PATTERN=""
DATA_DIR=""
SERVER_LOG=""
OUTDIR=""
MAX_MB_PER_CONN="1.0"
MAX_SLOPE_MB_PER_HOUR="1.0"
MAX_ERRORS="0"
MAX_TIMEOUTS="0"
ALLOW_OVER_MAX_CONNS=0
DRY_RUN=0
WORKLOAD_APPNAME="connection_soak"

# Resolved/runtime state.
PSQL_BIN=""
PGBENCH_BIN=""
PYTHON_BIN=""
TARGET_CONNS=0
LOAD_START_EPOCH=0
RAMP_END_EPOCH=0
LOAD_END_EPOCH=0
START_EPOCH=0
NEXT_SAMPLE_EPOCH=0
NEXT_STEP=1
SPAWNED_IDLE=0
SPAWNED_ACTIVE=0
CSV=""
META=""
SUMMARY=""
LOGS_DIR=""
SCRIPTS_DIR=""
SAMPLER_LOG=""
PREREQ_LOG=""
IDLE_SCRIPT=""
ACTIVE_PGBENCH_SCRIPT=""
ACTIVE_PSQL_SCRIPT=""
CHILD_PIDS=()
SERVER_PIDS=()
SERVER_PIDS_STR=""
SERVER_PROC_COUNT=0
SERVER_ALIVE=1
SERVER_RSS_KB=0
SERVER_PSS_STR=""
SERVER_THREADS=0
ACTIVITY_OK=0
CONNS_TOTAL=""
CONNS_ACTIVE=""
CONNS_IDLE=""
CONNS_IDLE_TX=""
CONNS_ADMISSION_WAITING=""
ADMISSION_OK=0
ADMISSION_ACTIVE=""
ADMISSION_WAITERS=""
ADMISSION_TOTAL_WAITS=""
ADMISSION_TOTAL_WAIT_MS=""
CONNQUEUE_QUEUED=""
CONNQUEUE_TOTAL_QUEUED=""
CONNQUEUE_SERVED=""
CONNQUEUE_TIMEOUTS=""
CONNQUEUE_HANGUPS=""
ERRORS_TOTAL=0
PREV_ERRORS_TOTAL=0
TIMEOUTS_TOTAL=""
PREV_TIMEOUTS_TOTAL=""
SAMPLER_ERRORS_TOTAL=0
SERVER_ERRORS_TOTAL=""
QUERY_CANCELS_TOTAL=""
SERVER_LOG_OFFSET=0
DISK_USED_KB=""
DISK_AVAIL_KB=""
DISK_USED_PCT=""
DATA_DIR_KB=""
SERVER_VERSION=""
SERVER_GUCS=""
MAX_CONNECTIONS=""
SUPERUSER_RESERVED=""
RESERVED_CONNS=""
INITIAL_SERVER_PIDS=""
ABORT_REASON=""
RUN_PHASE="init"
START_TIME_ISO=""
SAMPLE_COUNT=0
PROGRESS_EVERY=1
CHILD_EXIT_GRACE_SECONDS=3
CHILD_FAST_STOP=0

CSV_HEADER="timestamp,epoch,elapsed_s,phase,target_idle,target_active,target_conns,server_pids,server_processes,server_alive,rss_kb,pss_kb,threads,activity_ok,conns_total,conns_active,conns_idle,conns_idle_in_tx,conns_admission_waiting,admission_stats_ok,admission_active,admission_waiters,admission_total_waits,admission_total_wait_ms,connqueue_queued,connqueue_total_queued,connqueue_served,connqueue_timeouts,connqueue_hangups,errors_delta,errors_total,timeouts_delta,timeouts_total,sampler_errors_total,server_errors_total,query_cancels_total,disk_used_kb,disk_avail_kb,disk_used_pct,data_dir_kb"

usage() {
    cat <<'EOF'
Usage:
  scripts/soak/connection_soak.sh [OPTIONS]
  scripts/soak/connection_soak.sh --dry-run [OPTIONS]
  scripts/soak/connection_soak.sh --help

Configurable connection-scale and memory soak driver. It assumes a pgrust
(or PostgreSQL 18 comparison) server is already running. It only issues
read-only queries and never edits server configuration or data.

Connection / target options:
  --host HOST              Server host or Unix socket directory (default: 127.0.0.1)
  --port PORT              Server port (default: 5432)
  --user USER              Database user (default: postgres)
  --db DB                  Database name (default: postgres)
  --idle-conns N           Target idle connections (default: 100; e.g. 100/1000/5000)
  --active-conns N         Target active read-only connections (default: 0)
  --ramp-steps N           Equal ramp steps to reach targets (default: 1)
  --ramp-interval SEC      Seconds between ramp steps (default: 1; 0 allowed)
  --jobs N                 pgbench threads per client batch (default: min(total, 8))
  --active-query SQL       Single read-only query for active clients (default: SELECT 1;)
                           Allowed starts: SELECT, WITH, VALUES, TABLE, SHOW;
                           write/DDL keywords and multiple statements are rejected.

Run length / sampling:
  --hold-seconds DUR       Hold duration after ramp completes (default: 300;
                           accepts integer seconds or suffix s/m/h, e.g. 24h, 72h)
  --sample-interval SEC    Sample interval in seconds (default: 5)
  --server-pid PID         Server PID to sample. With pgrust's crash supervisor
                           the supervisor and server child are two PIDs; pass
                           --pgrep-pattern (or omit) to sum both
  --pgrep-pattern PATTERN  pgrep -f pattern for server processes; all matches are
                           summed (use for C PostgreSQL postmaster+backends)
                           Default discovery: pgrep -x postgres
  --data-dir PATH          Optional server data dir for du/disk-use sampling
  --server-log FILE        Optional server log file to tail (read-only) for
                           server errors and "canceling statement" counts
  --output-dir DIR         Output directory (default: ./soak-out/<UTC timestamp>)

Client binaries:
  --pg-bin DIR             Directory to prefer for psql/pgbench (env: PG_BIN)
  --psql PATH              Explicit psql binary (default: prefer pgrust
                           target/release/psql, repo bin/psql, PG18 paths, PATH)
  --pgbench PATH           Explicit pgbench binary (idle connections require
                           pgbench; active falls back to psql \watch if absent)

Thresholds / reporting (pass/fail in summary.json):
  --max-mb-per-conn FLOAT  Max steady-state MB per target connection (default: 1.0)
  --max-slope-mb-per-hour FLOAT
                           Max linear RSS slope in MB/hour (default: 1.0)
  --max-errors N           Max client workload error lines (default: 0)
  --max-timeouts N         Max admission queue timeouts (default: 0)
  --allow-over-max-connections
                           Continue even if target+sampler exceeds max_connections

Other:
  --dry-run, --plan        Print the resolved plan and prerequisite/tuning notes
                           without connecting to the server or starting clients
  --help, -h               Show this help and exit

Environment:
  PG_BIN, PGPASSWORD, PGSSLMODE, PGCONNECT_TIMEOUT (default 10) and other libpq
  variables are honored by psql/pgbench. No password option is accepted.

Outputs (in --output-dir):
  samples.csv              Per-interval samples (RSS/PSS, threads, connections,
                           admission/queue counters, errors/timeouts, disk use)
  summary.json             baseline/peak/end, steady MB/conn, linear RSS slope,
                           thresholds, checks, pass/fail, embedded metadata
  run-meta.json            Configuration, tool versions, server version/GUC snapshot
  logs/                    Child workload logs (client-pgbench-*.log, client-psql-*.log)
  scripts/                 Generated read-only workload scripts (idle.sql, active.sql)

Exit codes:
  0  soak completed and all thresholds passed
  1  soak completed but one or more thresholds/checks failed
  2  usage or configuration error
  3  prerequisite/runtime error (missing tool, no server, probe failure)

Prerequisites:
  psql (prefer pgrust's or PG18's), python3 (stdlib analyzer), pgrep (unless
  --server-pid), and pgbench for idle connections. Raise client `ulimit -n`
  (and `ulimit -u` where applicable) above target connections plus headroom.

Linux 5k-connection tuning (read-only notes; the driver never changes sysctls):
  client ulimit -n >= target+256 (65536 is ample for 5k client sockets).
  pgrust server ulimit -n / LimitNOFILE is one process-wide fd table and must
  cover max_connections: ~5 setup fds/session plus a per-session cache share.
  For max_connections=6000 (~6078 sessions) allow ~>=384k fds to avoid the
  "open file limit leaves N descriptors per session" warning; use e.g.
  1048576 (65536 failed startup in W45 with AcquireExternalFD: Too many open
  files). ulimit -u / LimitNPROC >= target+256; net.core.somaxconn >= 4096;
  net.ipv4.tcp_max_syn_backlog >= 4096; net.ipv4.ip_local_port_range wide
  enough (e.g. 10000 65000); net.ipv4.tcp_tw_reuse=1 for client churn;
  fs.file-max and fs.nr_open > target; kernel.threads-max > target (one
  thread per connection); vm.max_map_count >= target*2;
  vm.overcommit_memory=0 or 1; THP madvise or never for stable RSS; low
  vm.swappiness. Server itself: ulimit -s 65520, RUST_MIN_STACK=33554432,
  max_stack_depth=60000, max_connections >= target + reserved + sampler,
  io_method=sync or worker. macOS thread ceiling is ~2048 per process: use
  Linux for 5k validation.
  See docs/production/soak-linux-results.md for Linux aarch64 short-run data.

Methodology and acceptance criteria:
  docs/production/soak-and-connection-testing.md
EOF
}

usage_error() {
    echo "ERROR: $*" >&2
    echo "Run with --help for usage." >&2
    exit "$EX_USAGE"
}

fail_prereq() {
    echo "ERROR: $*" >&2
    exit "$EX_PREREQ"
}

log_msg() {
    printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2
}

is_nonneg_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

is_pos_int() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]
}

is_number() {
    [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

parse_duration() {
    local raw="$1" name="$2" num unit mult
    if [[ ! "$raw" =~ ^([0-9]+)([smhSMH])?$ ]]; then
        usage_error "invalid $name: '$raw' (expected integer seconds or suffix s/m/h)"
    fi
    num="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[2]:-}"
    case "$unit" in
        h|H) mult=3600 ;;
        m|M) mult=60 ;;
        *) mult=1 ;;
    esac
    PARSED_SECONDS=$((10#$num * mult))
}

validate_active_query() {
    local q no_trail
    q="$(printf '%s' "$ACTIVE_QUERY" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [ -z "$q" ]; then
        usage_error "--active-query must not be empty"
    fi
    no_trail="${q%;}"
    if grep -q ';' <<< "$no_trail"; then
        usage_error "--active-query must be a single statement (no ';' inside)"
    fi
    if ! grep -E -i -q '^[[:space:]]*(select|with|values|table|show)([[:space:]]|$)' <<< "$no_trail"; then
        usage_error "--active-query must start with SELECT, WITH, VALUES, TABLE or SHOW (read-only)"
    fi
    if grep -E -i -q '(^|[^a-z_])(insert|update|delete|drop|alter|create|truncate|grant|revoke|copy|vacuum|refresh|reindex|cluster|merge|call|do|lock|comment)([^a-z_]|$)' <<< "$no_trail"; then
        usage_error "--active-query contains a write/DDL keyword; only read-only queries are allowed"
    fi
    ACTIVE_QUERY="${no_trail};"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --host)
                [ "$#" -ge 2 ] || usage_error "--host requires a value"
                HOST="$2"; shift 2 ;;
            --port)
                [ "$#" -ge 2 ] || usage_error "--port requires a value"
                PORT="$2"; shift 2 ;;
            --user)
                [ "$#" -ge 2 ] || usage_error "--user requires a value"
                PGUSER="$2"; shift 2 ;;
            --db)
                [ "$#" -ge 2 ] || usage_error "--db requires a value"
                DBNAME="$2"; shift 2 ;;
            --idle-conns)
                [ "$#" -ge 2 ] || usage_error "--idle-conns requires a value"
                IDLE_CONNS="$2"; shift 2 ;;
            --active-conns)
                [ "$#" -ge 2 ] || usage_error "--active-conns requires a value"
                ACTIVE_CONNS="$2"; shift 2 ;;
            --ramp-steps)
                [ "$#" -ge 2 ] || usage_error "--ramp-steps requires a value"
                RAMP_STEPS="$2"; shift 2 ;;
            --ramp-interval)
                [ "$#" -ge 2 ] || usage_error "--ramp-interval requires a value"
                parse_duration "$2" "--ramp-interval"
                RAMP_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --jobs)
                [ "$#" -ge 2 ] || usage_error "--jobs requires a value"
                JOBS="$2"; shift 2 ;;
            --active-query)
                [ "$#" -ge 2 ] || usage_error "--active-query requires a value"
                ACTIVE_QUERY="$2"; shift 2 ;;
            --hold-seconds|--hold|--duration)
                [ "$#" -ge 2 ] || usage_error "$1 requires a value"
                parse_duration "$2" "$1"
                HOLD_SECONDS="$PARSED_SECONDS"; shift 2 ;;
            --sample-interval)
                [ "$#" -ge 2 ] || usage_error "--sample-interval requires a value"
                parse_duration "$2" "--sample-interval"
                SAMPLE_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --server-pid)
                [ "$#" -ge 2 ] || usage_error "--server-pid requires a value"
                SERVER_PID="$2"; shift 2 ;;
            --pgrep-pattern)
                [ "$#" -ge 2 ] || usage_error "--pgrep-pattern requires a value"
                PGREP_PATTERN="$2"; shift 2 ;;
            --data-dir)
                [ "$#" -ge 2 ] || usage_error "--data-dir requires a value"
                DATA_DIR="$2"; shift 2 ;;
            --server-log)
                [ "$#" -ge 2 ] || usage_error "--server-log requires a value"
                SERVER_LOG="$2"; shift 2 ;;
            --output-dir)
                [ "$#" -ge 2 ] || usage_error "--output-dir requires a value"
                OUTDIR="$2"; shift 2 ;;
            --pg-bin)
                [ "$#" -ge 2 ] || usage_error "--pg-bin requires a value"
                PG_BIN_OPT="$2"; shift 2 ;;
            --psql)
                [ "$#" -ge 2 ] || usage_error "--psql requires a value"
                PSQL_OPT="$2"; shift 2 ;;
            --pgbench)
                [ "$#" -ge 2 ] || usage_error "--pgbench requires a value"
                PGBENCH_OPT="$2"; shift 2 ;;
            --max-mb-per-conn)
                [ "$#" -ge 2 ] || usage_error "--max-mb-per-conn requires a value"
                MAX_MB_PER_CONN="$2"; shift 2 ;;
            --max-slope-mb-per-hour)
                [ "$#" -ge 2 ] || usage_error "--max-slope-mb-per-hour requires a value"
                MAX_SLOPE_MB_PER_HOUR="$2"; shift 2 ;;
            --max-errors)
                [ "$#" -ge 2 ] || usage_error "--max-errors requires a value"
                MAX_ERRORS="$2"; shift 2 ;;
            --max-timeouts)
                [ "$#" -ge 2 ] || usage_error "--max-timeouts requires a value"
                MAX_TIMEOUTS="$2"; shift 2 ;;
            --allow-over-max-connections)
                ALLOW_OVER_MAX_CONNS=1; shift ;;
            --dry-run|--plan)
                DRY_RUN=1; shift ;;
            --help|-h)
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
}

validate_config() {
    is_pos_int "$PORT" || usage_error "--port must be 1..65535"
    [ "$PORT" -le 65535 ] || usage_error "--port must be 1..65535"
    is_nonneg_int "$IDLE_CONNS" || usage_error "--idle-conns must be a non-negative integer"
    is_nonneg_int "$ACTIVE_CONNS" || usage_error "--active-conns must be a non-negative integer"
    TARGET_CONNS=$((IDLE_CONNS + ACTIVE_CONNS))
    [ "$TARGET_CONNS" -gt 0 ] || usage_error "at least one of --idle-conns/--active-conns must be > 0"
    is_pos_int "$RAMP_STEPS" || usage_error "--ramp-steps must be a positive integer"
    is_nonneg_int "$RAMP_INTERVAL" || usage_error "--ramp-interval must be a non-negative integer"
    is_pos_int "$HOLD_SECONDS" || usage_error "--hold-seconds must be > 0"
    is_pos_int "$SAMPLE_INTERVAL" || usage_error "--sample-interval must be > 0"
    if [ -n "$JOBS" ]; then
        is_pos_int "$JOBS" || usage_error "--jobs must be a positive integer"
    else
        if [ "$TARGET_CONNS" -lt 8 ]; then JOBS="$TARGET_CONNS"; else JOBS=8; fi
    fi
    is_number "$MAX_MB_PER_CONN" || usage_error "--max-mb-per-conn must be a non-negative number"
    is_number "$MAX_SLOPE_MB_PER_HOUR" || usage_error "--max-slope-mb-per-hour must be a non-negative number"
    is_nonneg_int "$MAX_ERRORS" || usage_error "--max-errors must be a non-negative integer"
    is_nonneg_int "$MAX_TIMEOUTS" || usage_error "--max-timeouts must be a non-negative integer"
    if [ -n "$SERVER_PID" ]; then
        is_pos_int "$SERVER_PID" || usage_error "--server-pid must be a positive integer"
    fi
    if [ -n "$PSQL_OPT" ] && [ ! -x "$PSQL_OPT" ]; then
        usage_error "--psql is not executable: $PSQL_OPT"
    fi
    if [ -n "$PGBENCH_OPT" ] && [ ! -x "$PGBENCH_OPT" ]; then
        usage_error "--pgbench is not executable: $PGBENCH_OPT"
    fi
    if [ -n "$PG_BIN_OPT" ] && [ ! -d "$PG_BIN_OPT" ]; then
        usage_error "--pg-bin/PG_BIN directory does not exist: $PG_BIN_OPT"
    fi
    validate_active_query
    if [ -z "$OUTDIR" ]; then
        OUTDIR="$PWD/soak-out/$(date -u +%Y%m%dT%H%M%SZ)"
    fi
}

resolve_tool() {
    local name="$1" explicit="$2" env_dir="$3" candidate found
    if [ -n "$explicit" ]; then
        if [ -x "$explicit" ] && [ ! -d "$explicit" ]; then
            printf '%s\n' "$explicit"
            return 0
        fi
        return 1
    fi
    if [ -n "$env_dir" ] && [ -x "$env_dir/$name" ] && [ ! -d "$env_dir/$name" ]; then
        printf '%s\n' "$env_dir/$name"
        return 0
    fi
    for candidate in \
        "$REPO_ROOT/target/release/$name" \
        "$REPO_ROOT/target/debug/$name" \
        "$REPO_ROOT/bin/$name" \
        "/usr/lib/postgresql/18/bin/$name" \
        "/usr/local/pgsql/bin/$name" \
        "/opt/homebrew/opt/postgresql@18/bin/$name" \
        "/usr/local/opt/postgresql@18/bin/$name" \
        "/usr/lib/postgresql/17/bin/$name" \
        "/opt/homebrew/opt/postgresql@17/bin/$name"
    do
        if [ -x "$candidate" ] && [ ! -d "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    if found="$(command -v "$name" 2>/dev/null || true)"; then
        if [ -n "$found" ] && [ -x "$found" ]; then
            printf '%s\n' "$found"
            return 0
        fi
    fi
    return 1
}

resolve_tools() {
    PSQL_BIN="$(resolve_tool psql "$PSQL_OPT" "$PG_BIN_OPT" || true)"
    PGBENCH_BIN="$(resolve_tool pgbench "$PGBENCH_OPT" "$PG_BIN_OPT" || true)"
    PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
}

tool_version() {
    local binary="$1"
    if [ -z "$binary" ]; then
        printf 'not found\n'
        return 0
    fi
    "$binary" --version 2>/dev/null | awk 'NR==1 {print}' || printf 'unknown\n'
}

print_tuning_notes() {
    local target="$1"
    cat <<EOF
Linux tuning checklist for ${target} connections (read-only notes; driver never changes sysctls):
  * client fds: ulimit -n >= $((target + 256))
  * pgrust server fds: one process fd table sized to max_connections
    (~5 setup fds/session + per-session cache share; ~>=384k for 6000
    sessions to avoid the per-session warning; use 1048576. LimitNOFILE=65536
    failed startup with AcquireExternalFD EMFILE in W45)
  * processes/threads: ulimit -u / LimitNPROC >= $((target + 256)); kernel.threads-max > ${target}
  * accept burst: net.core.somaxconn >= 4096; net.ipv4.tcp_max_syn_backlog >= 4096
  * ephemeral ports: net.ipv4.ip_local_port_range wide enough (e.g. 10000 65000); net.ipv4.tcp_tw_reuse=1 for churn
  * system limits: fs.file-max and fs.nr_open > $((target + 256)); vm.max_map_count >= $((target * 2))
  * memory: vm.overcommit_memory=0 or 1; THP madvise or never for stable RSS; low vm.swappiness
  * server start: ulimit -s 65520; RUST_MIN_STACK=33554432; max_stack_depth=60000
  * server config: max_connections >= target + reserved + sampler; io_method=sync or worker
  * macOS: ~2048 thread ceiling per process; 5k-connection validation must run on Linux
EOF
}

collect_server_pids() {
    local pids pid cmd out
    local matched=()
    if [ -n "$SERVER_PID" ]; then
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            printf '%s\n' "$SERVER_PID"
        fi
        return 0
    fi
    if [ -n "$PGREP_PATTERN" ]; then
        pids="$(pgrep -f "$PGREP_PATTERN" 2>/dev/null || true)"
    else
        pids="$(pgrep -x postgres 2>/dev/null || true)"
        if [ -z "$pids" ]; then
            pids="$(pgrep -f '(^|/)postgres( |$)' 2>/dev/null || true)"
        fi
    fi
    if [ -z "$pids" ]; then
        return 0
    fi
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        [ "$pid" != "$$" ] || continue
        [ "$pid" != "$PPID" ] || continue
        cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
        # A transient match (command-substitution subshell, pgrep/pgrep's
        # sibling, a wrapper that exited after the pgrep scan) has no
        # command by now; keep it out of the server process set.
        [ -n "$cmd" ] || continue
        case "$cmd" in
            *connection_soak.sh*) continue ;;
            *soak_long.sh*) continue ;;
            *linux_container_soak.sh*) continue ;;
            *--pgrep-pattern*) continue ;;
            *"/pgbench "*|"pgbench "*|*"/psql "*|"psql "*) continue ;;
            pgrep[[:space:]]*|*/pgrep[[:space:]]*|ps[[:space:]]*|*/ps[[:space:]]*) continue ;;
        esac
        matched+=("$pid")
    done <<< "$pids"
    out=""
    for pid in "${matched[@]}"; do
        if [ -z "$out" ]; then out="$pid"; else out="$out
$pid"; fi
    done
    if [ -n "$out" ]; then
        printf '%s\n' "$out"
    fi
}

sample_server_procs() {
    local pids_str pid rss pss thr
    local pss_available=1
    pids_str="$(collect_server_pids)"
    SERVER_PIDS=()
    if [ -n "$pids_str" ]; then
        while IFS= read -r pid; do
            [ -n "$pid" ] && SERVER_PIDS+=("$pid")
        done <<< "$pids_str"
    fi
    if [ "${#SERVER_PIDS[@]}" -eq 0 ]; then
        SERVER_ALIVE=0
        SERVER_RSS_KB=0
        SERVER_PSS_STR=""
        SERVER_THREADS=0
        SERVER_PROC_COUNT=0
        SERVER_PIDS_STR=""
        return 0
    fi
    SERVER_ALIVE=1
    SERVER_RSS_KB=0
    SERVER_PSS_STR=""
    SERVER_THREADS=0
    SERVER_PROC_COUNT=0
    pss_available=1
    for pid in "${SERVER_PIDS[@]}"; do
        rss=0
        thr=0
        if [ -r "/proc/$pid/status" ]; then
            rss="$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)"
            thr="$(awk '/^Threads:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)"
            [ -n "$rss" ] || rss=0
            [ -n "$thr" ] || thr=0
            pss=""
            if [ -r "/proc/$pid/smaps_rollup" ]; then
                pss="$(awk '/^Pss:/ {print $2}' "/proc/$pid/smaps_rollup" 2>/dev/null || true)"
            fi
            if [ -n "$pss" ]; then
                SERVER_PSS_STR="${SERVER_PSS_STR:-0}"
                SERVER_PSS_STR=$((SERVER_PSS_STR + pss))
            else
                pss_available=0
            fi
        else
            rss="$(ps -o rss= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
            [ -n "$rss" ] || rss=0
            thr="$(ps -M -p "$pid" 2>/dev/null | tail -n +2 | wc -l | tr -d '[:space:]' || true)"
            [ -n "$thr" ] || thr=0
            pss_available=0
        fi
        SERVER_RSS_KB=$((SERVER_RSS_KB + rss))
        SERVER_THREADS=$((SERVER_THREADS + thr))
        SERVER_PROC_COUNT=$((SERVER_PROC_COUNT + 1))
    done
    if [ "$pss_available" != "1" ]; then
        SERVER_PSS_STR=""
    fi
    SERVER_PIDS_STR=""
    for pid in "${SERVER_PIDS[@]}"; do
        if [ -z "$SERVER_PIDS_STR" ]; then
            SERVER_PIDS_STR="$pid"
        else
            SERVER_PIDS_STR="$SERVER_PIDS_STR;$pid"
        fi
    done
}

run_psql() {
    "$PSQL_BIN" -X -q -At -F '|' -h "$HOST" -p "$PORT" -U "$PGUSER" -d "$DBNAME" \
        -v ON_ERROR_STOP=1 "$@"
}

sample_activity() {
    local out
    ACTIVITY_OK=0
    CONNS_TOTAL=""
    CONNS_ACTIVE=""
    CONNS_IDLE=""
    CONNS_IDLE_TX=""
    CONNS_ADMISSION_WAITING=""
    if out="$(run_psql -c "SELECT count(*), count(*) FILTER (WHERE state = 'active'), count(*) FILTER (WHERE state = 'idle'), count(*) FILTER (WHERE state = 'idle in transaction'), count(*) FILTER (WHERE wait_event_type = 'Extension' AND wait_event = 'MaxActiveQueries') FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND backend_type = 'client backend';" 2>>"$SAMPLER_LOG")"; then
        :
    elif out="$(run_psql -c "SELECT count(*), count(*) FILTER (WHERE state = 'active'), count(*) FILTER (WHERE state = 'idle'), count(*) FILTER (WHERE state = 'idle in transaction'), count(*) FILTER (WHERE wait_event_type = 'Extension' AND wait_event = 'MaxActiveQueries') FROM pg_stat_activity WHERE pid <> pg_backend_pid();" 2>>"$SAMPLER_LOG")"; then
        :
    else
        SAMPLER_ERRORS_TOTAL=$((SAMPLER_ERRORS_TOTAL + 1))
        return 0
    fi
    out="$(printf '%s\n' "$out" | awk 'NR==1 {print}')"
    IFS='|' read -r CONNS_TOTAL CONNS_ACTIVE CONNS_IDLE CONNS_IDLE_TX CONNS_ADMISSION_WAITING <<< "$out" || true
    if [ -z "$CONNS_TOTAL" ] || ! is_nonneg_int "$CONNS_TOTAL"; then
        ACTIVITY_OK=0
        CONNS_TOTAL=""
        CONNS_ACTIVE=""
        CONNS_IDLE=""
        CONNS_IDLE_TX=""
        CONNS_ADMISSION_WAITING=""
        SAMPLER_ERRORS_TOTAL=$((SAMPLER_ERRORS_TOTAL + 1))
        return 0
    fi
    ACTIVITY_OK=1
}

sample_admission() {
    local raw parsed
    ADMISSION_OK=0
    ADMISSION_ACTIVE=""
    ADMISSION_WAITERS=""
    ADMISSION_TOTAL_WAITS=""
    ADMISSION_TOTAL_WAIT_MS=""
    CONNQUEUE_QUEUED=""
    CONNQUEUE_TOTAL_QUEUED=""
    CONNQUEUE_SERVED=""
    CONNQUEUE_TIMEOUTS=""
    CONNQUEUE_HANGUPS=""
    if ! raw="$(run_psql -c "pgrust: admission stats" 2>&1)"; then
        return 0
    fi
    parsed="$(printf '%s\n' "$raw" | sed -nE 's/.*admission stats: max_active_queries active=([0-9]+) waiters=([0-9]+) total_waits=([0-9]+) total_wait_ms=([0-9]+) \| connection_queue queued=([0-9]+) total_queued=([0-9]+) served=([0-9]+) timeouts=([0-9]+) hangups=([0-9]+).*/\1|\2|\3|\4|\5|\6|\7|\8|\9/p' | awk 'NR==1 {print}')"
    if [ -z "$parsed" ]; then
        return 0
    fi
    IFS='|' read -r ADMISSION_ACTIVE ADMISSION_WAITERS ADMISSION_TOTAL_WAITS ADMISSION_TOTAL_WAIT_MS CONNQUEUE_QUEUED CONNQUEUE_TOTAL_QUEUED CONNQUEUE_SERVED CONNQUEUE_TIMEOUTS CONNQUEUE_HANGUPS <<< "$parsed" || true
    ADMISSION_OK=1
}

sample_server_log() {
    local size chunk errs cancels
    if [ -z "$SERVER_LOG" ]; then
        return 0
    fi
    if [ ! -r "$SERVER_LOG" ]; then
        return 0
    fi
    size="$(wc -c < "$SERVER_LOG" 2>/dev/null | tr -d '[:space:]' || true)"
    [ -n "$size" ] || size=0
    if [ "$size" -lt "$SERVER_LOG_OFFSET" ]; then
        SERVER_LOG_OFFSET=0
    fi
    if [ "$size" -gt "$SERVER_LOG_OFFSET" ]; then
        chunk="$(tail -c +$((SERVER_LOG_OFFSET + 1)) "$SERVER_LOG" 2>/dev/null | head -c $((size - SERVER_LOG_OFFSET)) || true)"
        SERVER_LOG_OFFSET="$size"
        errs="$(printf '%s\n' "$chunk" | grep -E -c 'ERROR:|FATAL:|PANIC:|out of memory|terminating connection' 2>/dev/null || true)"
        cancels="$(printf '%s\n' "$chunk" | grep -E -c 'canceling statement' 2>/dev/null || true)"
        [ -n "$errs" ] || errs=0
        [ -n "$cancels" ] || cancels=0
        SERVER_ERRORS_TOTAL=$((SERVER_ERRORS_TOTAL + errs))
        QUERY_CANCELS_TOTAL=$((QUERY_CANCELS_TOTAL + cancels))
    fi
}

sample_disk() {
    local target df_line du_kb
    target="$OUTDIR"
    if [ -n "$DATA_DIR" ]; then
        target="$DATA_DIR"
    fi
    DISK_USED_KB=""
    DISK_AVAIL_KB=""
    DISK_USED_PCT=""
    DATA_DIR_KB=""
    df_line="$(df -Pk "$target" 2>/dev/null | awk 'NR==2 {print $3"|"$4"|"$5}' || true)"
    if [ -n "$df_line" ]; then
        IFS='|' read -r DISK_USED_KB DISK_AVAIL_KB DISK_USED_PCT <<< "$df_line" || true
        DISK_USED_PCT="${DISK_USED_PCT%\%}"
    fi
    if [ -n "$DATA_DIR" ] && [ -d "$DATA_DIR" ]; then
        du_kb="$(du -sk "$DATA_DIR" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
        if [ -n "$du_kb" ]; then
            DATA_DIR_KB="$du_kb"
        fi
    fi
}

count_client_log_errors() {
    local total=0 file count
    if [ -d "$LOGS_DIR" ]; then
        for file in "$LOGS_DIR"/client-*.log; do
            [ -f "$file" ] || continue
            count="$(grep -E -i -c 'ERROR:|FATAL:|PANIC:|timeout expired|too many clients|could not connect|connection to server.*failed|server closed the connection|out of memory' "$file" 2>/dev/null || true)"
            [ -n "$count" ] || count=0
            total=$((total + count))
        done
    fi
    printf '%s\n' "$total"
}

take_sample() {
    local phase="$1" now_epoch elapsed now_iso client_errors errors_delta timeouts_delta
    now_epoch="$(date +%s)"
    elapsed=$((now_epoch - START_EPOCH))
    if [ "$elapsed" -lt 0 ]; then
        elapsed=0
    fi
    now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    sample_server_procs
    sample_activity
    sample_admission
    sample_server_log
    sample_disk
    client_errors="$(count_client_log_errors)"
    ERRORS_TOTAL="$client_errors"
    if [ "$ERRORS_TOTAL" -ge "$PREV_ERRORS_TOTAL" ]; then
        errors_delta=$((ERRORS_TOTAL - PREV_ERRORS_TOTAL))
    else
        errors_delta="$ERRORS_TOTAL"
    fi
    PREV_ERRORS_TOTAL="$ERRORS_TOTAL"
    timeouts_delta=""
    if [ "$ADMISSION_OK" = "1" ] && [ -n "$CONNQUEUE_TIMEOUTS" ]; then
        TIMEOUTS_TOTAL="$CONNQUEUE_TIMEOUTS"
        if [ -n "$PREV_TIMEOUTS_TOTAL" ]; then
            if [ "$TIMEOUTS_TOTAL" -ge "$PREV_TIMEOUTS_TOTAL" ]; then
                timeouts_delta=$((TIMEOUTS_TOTAL - PREV_TIMEOUTS_TOTAL))
            else
                timeouts_delta="$TIMEOUTS_TOTAL"
            fi
        else
            timeouts_delta="$TIMEOUTS_TOTAL"
        fi
        PREV_TIMEOUTS_TOTAL="$TIMEOUTS_TOTAL"
    else
        TIMEOUTS_TOTAL=""
        timeouts_delta=""
    fi
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$now_iso" "$now_epoch" "$elapsed" "$phase" "$IDLE_CONNS" "$ACTIVE_CONNS" "$TARGET_CONNS" \
        "$SERVER_PIDS_STR" "$SERVER_PROC_COUNT" "$SERVER_ALIVE" "$SERVER_RSS_KB" "$SERVER_PSS_STR" "$SERVER_THREADS" \
        "$ACTIVITY_OK" "$CONNS_TOTAL" "$CONNS_ACTIVE" "$CONNS_IDLE" "$CONNS_IDLE_TX" "$CONNS_ADMISSION_WAITING" \
        "$ADMISSION_OK" "$ADMISSION_ACTIVE" "$ADMISSION_WAITERS" "$ADMISSION_TOTAL_WAITS" "$ADMISSION_TOTAL_WAIT_MS" \
        "$CONNQUEUE_QUEUED" "$CONNQUEUE_TOTAL_QUEUED" "$CONNQUEUE_SERVED" "$CONNQUEUE_TIMEOUTS" "$CONNQUEUE_HANGUPS" \
        "$errors_delta" "$ERRORS_TOTAL" "$timeouts_delta" "$TIMEOUTS_TOTAL" "$SAMPLER_ERRORS_TOTAL" \
        "$SERVER_ERRORS_TOTAL" "$QUERY_CANCELS_TOTAL" \
        "$DISK_USED_KB" "$DISK_AVAIL_KB" "$DISK_USED_PCT" "$DATA_DIR_KB" >> "$CSV"
    SAMPLE_COUNT=$((SAMPLE_COUNT + 1))
    if [ "$SAMPLE_COUNT" -eq 1 ] || [ $((SAMPLE_COUNT % PROGRESS_EVERY)) -eq 0 ]; then
        log_msg "sample phase=${phase} elapsed=${elapsed}s rss_kb=${SERVER_RSS_KB} threads=${SERVER_THREADS} conns=${CONNS_TOTAL:-na} alive=${SERVER_ALIVE}"
    fi
}

spawn_pgbench() {
    local label="$1" count="$2" duration="$3" script="$4" jobs log pid
    jobs="$JOBS"
    if [ "$jobs" -gt "$count" ]; then jobs="$count"; fi
    if [ "$jobs" -lt 1 ]; then jobs=1; fi
    log="$LOGS_DIR/client-pgbench-${label}.log"
    PGAPPNAME="${WORKLOAD_APPNAME:-connection_soak}" "$PGBENCH_BIN" -h "$HOST" -p "$PORT" -U "$PGUSER" -d "$DBNAME" -n \
        -c "$count" -j "$jobs" -T "$duration" -f "$script" --verbose-errors \
        >"$log" 2>&1 &
    pid=$!
    CHILD_PIDS+=("$pid")
    log_msg "started pgbench ${label}: clients=${count} jobs=${jobs} duration=${duration}s pid=${pid}"
}

spawn_psql_active() {
    local label="$1" count="$2" log i pid
    log="$LOGS_DIR/client-psql-${label}.log"
    : > "$log"
    i=1
    while [ "$i" -le "$count" ]; do
        PGAPPNAME="${WORKLOAD_APPNAME:-connection_soak}" "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U "$PGUSER" -d "$DBNAME" \
            -f "$ACTIVE_PSQL_SCRIPT" >>"$log" 2>&1 &
        pid=$!
        CHILD_PIDS+=("$pid")
        i=$((i + 1))
    done
    log_msg "started ${count} psql active worker(s) (${label})"
}

spawn_ramp_step() {
    local step="$1" idle_target active_target idle_delta active_delta remaining now
    idle_target=$((IDLE_CONNS * step / RAMP_STEPS))
    active_target=$((ACTIVE_CONNS * step / RAMP_STEPS))
    idle_delta=$((idle_target - SPAWNED_IDLE))
    active_delta=$((active_target - SPAWNED_ACTIVE))
    now="$(date +%s)"
    remaining=$((LOAD_END_EPOCH - now))
    if [ "$remaining" -lt 1 ]; then remaining=1; fi
    if [ "$idle_delta" -gt 0 ]; then
        if [ -n "$PGBENCH_BIN" ]; then
            spawn_pgbench "idle-s${step}" "$idle_delta" "$remaining" "$IDLE_SCRIPT"
        fi
        SPAWNED_IDLE=$((SPAWNED_IDLE + idle_delta))
    fi
    if [ "$active_delta" -gt 0 ]; then
        if [ -n "$PGBENCH_BIN" ]; then
            spawn_pgbench "active-s${step}" "$active_delta" "$remaining" "$ACTIVE_PGBENCH_SCRIPT"
        else
            spawn_psql_active "active-s${step}" "$active_delta"
        fi
        SPAWNED_ACTIVE=$((SPAWNED_ACTIVE + active_delta))
    fi
}

stop_children() {
    local pid any deadline
    if [ "${#CHILD_PIDS[@]}" -eq 0 ]; then
        return 0
    fi
    # At normal run end, give clients a short grace period to finish the
    # in-flight transaction and flush their summaries/error logs naturally
    # before terminating them. Signal traps set CHILD_FAST_STOP=1 to skip it.
    if [ "$CHILD_FAST_STOP" != "1" ]; then
        deadline=$(( $(date +%s) + CHILD_EXIT_GRACE_SECONDS ))
        while true; do
            any=0
            for pid in "${CHILD_PIDS[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    any=1
                    break
                fi
            done
            if [ "$any" = "0" ] || [ "$(date +%s)" -ge "$deadline" ]; then
                break
            fi
            sleep 1
        done
    fi
    any=0
    for pid in "${CHILD_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            any=1
        fi
    done
    if [ "$any" = "1" ]; then
        sleep 1
    fi
    for pid in "${CHILD_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    for pid in "${CHILD_PIDS[@]}"; do
        wait "$pid" 2>/dev/null || true
    done
    CHILD_PIDS=()
}

# Invoked indirectly from the EXIT trap in run_soak.
# shellcheck disable=SC2329
cleanup_on_exit() {
    local status=$?
    trap - EXIT
    stop_children
    exit "$status"
}

prereq_checks() {
    local failures=0 fd_limit proc_limit uname_s
    if [ -z "$PSQL_BIN" ]; then
        echo "ERROR: psql not found (set --psql, --pg-bin or PG_BIN)" >&2
        failures=$((failures + 1))
    fi
    if [ -z "$PYTHON_BIN" ]; then
        echo "ERROR: python3 not found (required for soak_report.py analysis)" >&2
        failures=$((failures + 1))
    fi
    if [ ! -f "$ANALYZER" ]; then
        echo "ERROR: analyzer missing: $ANALYZER" >&2
        failures=$((failures + 1))
    fi
    if [ "$IDLE_CONNS" -gt 0 ] && [ -z "$PGBENCH_BIN" ]; then
        echo "ERROR: pgbench is required for idle connections (install PG18 client tools or set --pgbench)" >&2
        failures=$((failures + 1))
    fi
    if [ "$ACTIVE_CONNS" -gt 0 ] && [ -z "$PGBENCH_BIN" ] && [ -z "$PSQL_BIN" ]; then
        echo "ERROR: active workload needs pgbench or psql" >&2
        failures=$((failures + 1))
    fi
    if [ "$ACTIVE_CONNS" -gt 0 ] && [ -z "$PGBENCH_BIN" ] && [ -n "$PSQL_BIN" ]; then
        echo "WARNING: pgbench not found; active workload will use psql \\watch workers" >&2
    fi
    if [ -z "$SERVER_PID" ] && ! command -v pgrep >/dev/null 2>&1; then
        echo "ERROR: pgrep not found; pass --server-pid" >&2
        failures=$((failures + 1))
    fi
    fd_limit="$(ulimit -n 2>/dev/null || true)"
    if is_nonneg_int "$fd_limit" && [ "$fd_limit" -lt $((TARGET_CONNS + 256)) ]; then
        echo "ERROR: ulimit -n ($fd_limit) too low for ${TARGET_CONNS} connections; need >= $((TARGET_CONNS + 256)) (raise ulimit -n or systemd LimitNOFILE)" >&2
        failures=$((failures + 1))
    fi
    proc_limit="$(ulimit -u 2>/dev/null || true)"
    if is_nonneg_int "$proc_limit" && [ "$proc_limit" -gt 0 ] && [ "$proc_limit" -lt $((TARGET_CONNS + 256)) ]; then
        echo "ERROR: ulimit -u ($proc_limit) too low for ${TARGET_CONNS} connections; need >= $((TARGET_CONNS + 256)) (raise ulimit -u / LimitNPROC / kernel.threads-max)" >&2
        failures=$((failures + 1))
    fi
    uname_s="$(uname -s 2>/dev/null || true)"
    if [ "$uname_s" = "Darwin" ] && [ "$TARGET_CONNS" -gt 2000 ]; then
        echo "WARNING: macOS per-process thread ceiling is ~2048; use Linux for ${TARGET_CONNS}-connection validation" >&2
    fi
    if [ -n "$SERVER_LOG" ] && [ ! -r "$SERVER_LOG" ]; then
        echo "ERROR: --server-log is not readable: $SERVER_LOG" >&2
        failures=$((failures + 1))
    fi
    if [ -n "$DATA_DIR" ] && [ ! -d "$DATA_DIR" ]; then
        echo "ERROR: --data-dir is not a directory: $DATA_DIR" >&2
        failures=$((failures + 1))
    fi
    if [ "$failures" -gt 0 ]; then
        return 1
    fi
    return 0
}

print_linux_sysctl_warnings() {
    local uname_s target="$TARGET_CONNS" v
    uname_s="$(uname -s 2>/dev/null || true)"
    if [ "$uname_s" != "Linux" ]; then
        return 0
    fi
    if [ "$target" -ge 1000 ]; then
        v="$(cat /proc/sys/net/core/somaxconn 2>/dev/null || true)"
        if is_nonneg_int "$v" && [ "$v" -lt 4096 ]; then
            echo "WARNING: net.core.somaxconn=$v is below 4096 recommended for ${target} connections" >&2
        fi
        v="$(cat /proc/sys/net/ipv4/tcp_max_syn_backlog 2>/dev/null || true)"
        if is_nonneg_int "$v" && [ "$v" -lt 4096 ]; then
            echo "WARNING: net.ipv4.tcp_max_syn_backlog=$v is below 4096 recommended for ${target} connections" >&2
        fi
    fi
    v="$(cat /proc/sys/vm/max_map_count 2>/dev/null || true)"
    if is_nonneg_int "$v" && [ "$v" -lt $((target * 2)) ]; then
        echo "WARNING: vm.max_map_count=$v is below $((target * 2)) recommended for ${target} threads" >&2
    fi
    v="$(cat /proc/sys/kernel/threads-max 2>/dev/null || true)"
    if is_nonneg_int "$v" && [ "$v" -lt "$target" ]; then
        echo "WARNING: kernel.threads-max=$v is below ${target} (one thread per connection)" >&2
    fi
    if [ -r /sys/kernel/mm/transparent_hugepage/enabled ]; then
        v="$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true)"
        case "$v" in
            *"[always]"*) echo "WARNING: THP is [always]; RSS/PSS readings may be inflated; prefer madvise or never" >&2 ;;
        esac
    fi
}

probe_server() {
    local initial pids pid count out
    initial="$(collect_server_pids)"
    if [ -z "$initial" ]; then
        fail_prereq "could not find server process (use --server-pid PID or --pgrep-pattern PATTERN; default discovery is pgrep -x postgres)"
    fi
    INITIAL_SERVER_PIDS=""
    count=0
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        if [ -z "$INITIAL_SERVER_PIDS" ]; then
            INITIAL_SERVER_PIDS="$pid"
        else
            INITIAL_SERVER_PIDS="$INITIAL_SERVER_PIDS;$pid"
        fi
        count=$((count + 1))
    done <<< "$initial"
    if [ "$count" -gt 1 ] && [ -z "$SERVER_PID" ] && [ -z "$PGREP_PATTERN" ]; then
        echo "WARNING: auto-discovery matched ${count} postgres processes (${INITIAL_SERVER_PIDS}); pass --server-pid or --pgrep-pattern to select precisely" >&2
    fi
    if ! run_psql -c "SELECT 1;" >/dev/null 2>>"$PREREQ_LOG"; then
        fail_prereq "cannot connect to ${PGUSER}@${HOST}:${PORT}/${DBNAME} with ${PSQL_BIN}; see ${PREREQ_LOG}"
    fi
    SERVER_VERSION="$(run_psql -c "SELECT version();" 2>/dev/null | awk 'NR==1 {print}' || true)"
    SERVER_GUCS="$(run_psql -c "SELECT name || '=' || setting || COALESCE(' ' || unit, '') FROM pg_settings WHERE name IN ('max_connections','superuser_reserved_connections','reserved_connections','max_active_queries','connection_queue_size','connection_queue_timeout','idle_passivate_timeout','idle_passivate_stack','catcache_size_limit','relcache_size_limit','shared_catalog_cache','io_method','shared_buffers','work_mem','max_stack_depth','pgrust.memory_cancel_threshold','pgrust.memory_watchdog_limit','pgrust.memory_target','pgrust.memory_governor_threshold','pgrust.statement_mem_limit','pgrust.memory_release_threshold') ORDER BY name;" 2>/dev/null || true)"
    out="$SERVER_GUCS"
    MAX_CONNECTIONS="$(printf '%s\n' "$out" | awk -F= '$1=="max_connections" {split($2,a," "); print a[1]; exit}')"
    SUPERUSER_RESERVED="$(printf '%s\n' "$out" | awk -F= '$1=="superuser_reserved_connections" {split($2,a," "); print a[1]; exit}')"
    RESERVED_CONNS="$(printf '%s\n' "$out" | awk -F= '$1=="reserved_connections" {split($2,a," "); print a[1]; exit}')"
    if is_pos_int "$MAX_CONNECTIONS"; then
        if [ $((TARGET_CONNS + 1)) -gt "$MAX_CONNECTIONS" ]; then
            if [ "$ALLOW_OVER_MAX_CONNS" = "1" ]; then
                echo "WARNING: target ${TARGET_CONNS} + sampler 1 exceeds max_connections=${MAX_CONNECTIONS}; continuing due to --allow-over-max-connections" >&2
            else
                fail_prereq "target connections (${TARGET_CONNS}) + 1 sampler exceeds server max_connections=${MAX_CONNECTIONS}; raise max_connections (driver never changes server config) or pass --allow-over-max-connections"
            fi
        elif is_nonneg_int "$SUPERUSER_RESERVED" && is_nonneg_int "$RESERVED_CONNS"; then
            if [ $((TARGET_CONNS + 1)) -gt $((MAX_CONNECTIONS - SUPERUSER_RESERVED - RESERVED_CONNS)) ]; then
                echo "WARNING: target ${TARGET_CONNS} + sampler 1 exceeds ordinary connection ceiling $((MAX_CONNECTIONS - SUPERUSER_RESERVED - RESERVED_CONNS)) (max_connections minus reserved band); superuser/claim connections may still connect" >&2
            fi
        fi
    fi
}

write_metadata() {
    local meta_path="$OUTDIR/run-meta.json"
    "$PYTHON_BIN" - "$meta_path" \
        "script=scripts/soak/connection_soak.sh" \
        "run_phase=$RUN_PHASE" \
        "abort_reason=$ABORT_REASON" \
        "host=$HOST" \
        "port=$PORT" \
        "user=$PGUSER" \
        "db=$DBNAME" \
        "idle_conns=$IDLE_CONNS" \
        "active_conns=$ACTIVE_CONNS" \
        "target_conns=$TARGET_CONNS" \
        "ramp_steps=$RAMP_STEPS" \
        "ramp_interval_s=$RAMP_INTERVAL" \
        "hold_seconds=$HOLD_SECONDS" \
        "sample_interval_s=$SAMPLE_INTERVAL" \
        "jobs=$JOBS" \
        "active_query=$ACTIVE_QUERY" \
        "workload_application_name=$WORKLOAD_APPNAME" \
        "psql=$PSQL_BIN" \
        "psql_version=$(tool_version "$PSQL_BIN")" \
        "pgbench=$PGBENCH_BIN" \
        "pgbench_version=$(tool_version "$PGBENCH_BIN")" \
        "server_pid_arg=$SERVER_PID" \
        "pgrep_pattern=$PGREP_PATTERN" \
        "initial_server_pids=$INITIAL_SERVER_PIDS" \
        "server_version=$SERVER_VERSION" \
        "server_gucs=$SERVER_GUCS" \
        "data_dir=$DATA_DIR" \
        "server_log=$SERVER_LOG" \
        "output_dir=$OUTDIR" \
        "uname=$(uname -a 2>/dev/null || true)" \
        "ulimit_n=$(ulimit -n 2>/dev/null || true)" \
        "ulimit_u=$(ulimit -u 2>/dev/null || true)" \
        "max_mb_per_conn=$MAX_MB_PER_CONN" \
        "max_slope_mb_per_hour=$MAX_SLOPE_MB_PER_HOUR" \
        "max_errors=$MAX_ERRORS" \
        "max_timeouts=$MAX_TIMEOUTS" \
        "started_at=$START_TIME_ISO" \
        "finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "samples=$SAMPLE_COUNT" <<'PY'
import json
import sys

out = sys.argv[1]
data = {}
for item in sys.argv[2:]:
    key, sep, value = item.partition("=")
    if sep:
        data[key] = value
with open(out, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

prepare_workload_scripts() {
    SCRIPTS_DIR="$OUTDIR/scripts"
    LOGS_DIR="$OUTDIR/logs"
    mkdir -p "$SCRIPTS_DIR" "$LOGS_DIR"
    IDLE_SCRIPT="$SCRIPTS_DIR/idle.sql"
    ACTIVE_PGBENCH_SCRIPT="$SCRIPTS_DIR/active.sql"
    ACTIVE_PSQL_SCRIPT="$SCRIPTS_DIR/active_psql.sql"
    cat > "$IDLE_SCRIPT" <<'EOF'
-- connection_soak.sh idle hold: trivial read, then sleep so the session is idle.
SELECT 1;
\sleep 5
EOF
    printf '%s\n' "$ACTIVE_QUERY" > "$ACTIVE_PGBENCH_SCRIPT"
    {
        printf '%s\n' "$ACTIVE_QUERY"
        printf '%s\n' '\watch 1'
    } > "$ACTIVE_PSQL_SCRIPT"
}

dry_run_plan() {
    local total_seconds ramp_duration warnings=0 fd_limit proc_limit uname_s
    ramp_duration=$((RAMP_INTERVAL * (RAMP_STEPS - 1)))
    total_seconds=$((ramp_duration + HOLD_SECONDS))
    echo "connection_soak.sh plan (dry-run: no server connection, no clients started)"
    echo "  target: host=${HOST} port=${PORT} user=${PGUSER} db=${DBNAME}"
    echo "  connections: idle=${IDLE_CONNS} active=${ACTIVE_CONNS} total=${TARGET_CONNS}"
    echo "  ramp: steps=${RAMP_STEPS} interval=${RAMP_INTERVAL}s (ramp duration ${ramp_duration}s)"
    echo "  hold=${HOLD_SECONDS}s sample_interval=${SAMPLE_INTERVAL}s total=${total_seconds}s"
    echo "  jobs=${JOBS}"
    echo "  active_query=${ACTIVE_QUERY}"
    echo "  workload application_name=${WORKLOAD_APPNAME} (sampler keeps psql default so it can bypass a full queue)"
    echo "  psql=${PSQL_BIN:-NOT FOUND} ($(tool_version "$PSQL_BIN"))"
    echo "  pgbench=${PGBENCH_BIN:-NOT FOUND} ($(tool_version "$PGBENCH_BIN"))"
    echo "  python3=${PYTHON_BIN:-NOT FOUND}"
    if [ -n "$SERVER_PID" ]; then
        echo "  server discovery: --server-pid ${SERVER_PID}"
    elif [ -n "$PGREP_PATTERN" ]; then
        echo "  server discovery: pgrep -f '${PGREP_PATTERN}' (all matching PIDs summed)"
    else
        echo "  server discovery: pgrep -x postgres (or --server-pid / --pgrep-pattern)"
    fi
    echo "  output_dir=${OUTDIR}"
    echo "  files: ${OUTDIR}/samples.csv ${OUTDIR}/summary.json ${OUTDIR}/run-meta.json"
    echo "  logs: ${OUTDIR}/logs/ scripts: ${OUTDIR}/scripts/"
    echo "  thresholds: max_mb_per_conn=${MAX_MB_PER_CONN} max_slope_mb_per_hour=${MAX_SLOPE_MB_PER_HOUR} max_errors=${MAX_ERRORS} max_timeouts=${MAX_TIMEOUTS}"
    echo "  sampling: RSS/PSS (Linux smaps_rollup; PSS unavailable on macOS), threads,"
    echo "            pg_stat_activity counts, pgrust admission stats, client log errors,"
    echo "            admission queue timeouts, disk use; optional server log tail."
    echo "  cleanup: traps TERM/KILL only the PIDs spawned by this invocation."
    echo
    echo "Prerequisite warnings:"
    if [ -z "$PSQL_BIN" ]; then echo "  - psql not found"; warnings=$((warnings + 1)); fi
    if [ -z "$PYTHON_BIN" ]; then echo "  - python3 not found"; warnings=$((warnings + 1)); fi
    if [ "$IDLE_CONNS" -gt 0 ] && [ -z "$PGBENCH_BIN" ]; then echo "  - pgbench not found (required for idle connections)"; warnings=$((warnings + 1)); fi
    if [ "$ACTIVE_CONNS" -gt 0 ] && [ -z "$PGBENCH_BIN" ]; then echo "  - pgbench not found (active will fall back to psql \\watch)"; warnings=$((warnings + 1)); fi
    fd_limit="$(ulimit -n 2>/dev/null || true)"
    if is_nonneg_int "$fd_limit" && [ "$fd_limit" -lt $((TARGET_CONNS + 256)) ]; then
        echo "  - ulimit -n=${fd_limit} < $((TARGET_CONNS + 256)) required for ${TARGET_CONNS} connections"
        warnings=$((warnings + 1))
    fi
    proc_limit="$(ulimit -u 2>/dev/null || true)"
    if is_nonneg_int "$proc_limit" && [ "$proc_limit" -gt 0 ] && [ "$proc_limit" -lt $((TARGET_CONNS + 256)) ]; then
        echo "  - ulimit -u=${proc_limit} < $((TARGET_CONNS + 256)) required for ${TARGET_CONNS} connections"
        warnings=$((warnings + 1))
    fi
    uname_s="$(uname -s 2>/dev/null || true)"
    if [ "$uname_s" = "Darwin" ] && [ "$TARGET_CONNS" -gt 2000 ]; then
        echo "  - macOS per-process thread ceiling is ~2048; use Linux for ${TARGET_CONNS}-connection validation"
        warnings=$((warnings + 1))
    fi
    if [ -n "$SERVER_LOG" ] && [ ! -r "$SERVER_LOG" ]; then
        echo "  - --server-log is not readable: ${SERVER_LOG}"
        warnings=$((warnings + 1))
    fi
    if [ -n "$DATA_DIR" ] && [ ! -d "$DATA_DIR" ]; then
        echo "  - --data-dir is not a directory: ${DATA_DIR}"
        warnings=$((warnings + 1))
    fi
    if [ "$warnings" -eq 0 ]; then
        echo "  (none)"
    fi
    echo
    print_tuning_notes "$TARGET_CONNS"
    echo
    echo "Methodology and acceptance criteria: docs/production/soak-and-connection-testing.md"
}

run_soak() {
    local now phase analyzer_rc=0
    RUN_PHASE="running"
    if [ -e "$OUTDIR" ]; then
        if [ ! -d "$OUTDIR" ]; then
            fail_prereq "output path exists and is not a directory: ${OUTDIR}"
        fi
        if [ -n "$(ls -A "$OUTDIR" 2>/dev/null || true)" ]; then
            fail_prereq "refusing to reuse non-empty output directory ${OUTDIR}; choose a fresh --output-dir"
        fi
    fi
    mkdir -p "$OUTDIR" "$OUTDIR/logs" "$OUTDIR/scripts"
    CSV="$OUTDIR/samples.csv"
    SUMMARY="$OUTDIR/summary.json"
    META="$OUTDIR/run-meta.json"
    LOGS_DIR="$OUTDIR/logs"
    SCRIPTS_DIR="$OUTDIR/scripts"
    SAMPLER_LOG="$OUTDIR/sampler.log"
    PREREQ_LOG="$OUTDIR/prereq.log"
    printf '%s\n' "$CSV_HEADER" > "$CSV"
    : > "$SAMPLER_LOG"
    : > "$PREREQ_LOG"
    if [ -n "$SERVER_LOG" ]; then
        SERVER_ERRORS_TOTAL=0
        QUERY_CANCELS_TOTAL=0
        if [ -r "$SERVER_LOG" ]; then
            SERVER_LOG_OFFSET="$(wc -c < "$SERVER_LOG" 2>/dev/null | tr -d '[:space:]' || true)"
            if ! is_nonneg_int "$SERVER_LOG_OFFSET"; then
                SERVER_LOG_OFFSET=0
            fi
        fi
    fi
    prepare_workload_scripts
    trap cleanup_on_exit EXIT
    trap 'CHILD_FAST_STOP=1; exit 130' INT
    trap 'CHILD_FAST_STOP=1; exit 143' TERM
    trap 'CHILD_FAST_STOP=1; exit 129' HUP

    if ! prereq_checks; then
        fail_prereq "prerequisite checks failed"
    fi
    probe_server
    print_linux_sysctl_warnings

    START_EPOCH="$(date +%s)"
    START_TIME_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    write_metadata
    log_msg "starting soak: target=${TARGET_CONNS} (idle=${IDLE_CONNS} active=${ACTIVE_CONNS}) ramp=${RAMP_STEPS}x${RAMP_INTERVAL}s hold=${HOLD_SECONDS}s sample=${SAMPLE_INTERVAL}s out=${OUTDIR}"

    take_sample "baseline"
    LOAD_START_EPOCH="$(date +%s)"
    RAMP_END_EPOCH=$((LOAD_START_EPOCH + RAMP_INTERVAL * (RAMP_STEPS - 1)))
    LOAD_END_EPOCH=$((RAMP_END_EPOCH + HOLD_SECONDS))
    NEXT_SAMPLE_EPOCH="$LOAD_START_EPOCH"
    NEXT_STEP=1
    SPAWNED_IDLE=0
    SPAWNED_ACTIVE=0
    PROGRESS_EVERY=$((60 / SAMPLE_INTERVAL))
    if [ "$PROGRESS_EVERY" -lt 1 ]; then PROGRESS_EVERY=1; fi

    while true; do
        now="$(date +%s)"
        if [ "$now" -ge "$LOAD_END_EPOCH" ]; then
            break
        fi
        while [ "$NEXT_STEP" -le "$RAMP_STEPS" ]; do
            if [ "$now" -ge $((LOAD_START_EPOCH + (NEXT_STEP - 1) * RAMP_INTERVAL)) ]; then
                spawn_ramp_step "$NEXT_STEP"
                NEXT_STEP=$((NEXT_STEP + 1))
            else
                break
            fi
        done
        if [ "$now" -ge "$NEXT_SAMPLE_EPOCH" ]; then
            if [ "$now" -lt "$RAMP_END_EPOCH" ]; then
                phase="ramp"
            else
                phase="hold"
            fi
            take_sample "$phase"
            if [ "$SERVER_ALIVE" = "0" ]; then
                ABORT_REASON="server process exited during soak"
                log_msg "ABORT: ${ABORT_REASON}"
                break
            fi
            while [ "$NEXT_SAMPLE_EPOCH" -le "$now" ]; do
                NEXT_SAMPLE_EPOCH=$((NEXT_SAMPLE_EPOCH + SAMPLE_INTERVAL))
            done
        fi
        sleep 1
    done

    if [ -z "$ABORT_REASON" ]; then
        take_sample "hold"
    fi
    stop_children
    sleep 1
    take_sample "post"
    RUN_PHASE="completed"
    if [ -n "$ABORT_REASON" ]; then
        RUN_PHASE="aborted"
    fi
    write_metadata
    log_msg "sampling complete: samples=${SAMPLE_COUNT} csv=${CSV}"

    set +e
    "$PYTHON_BIN" "$ANALYZER" --csv "$CSV" --summary-json "$SUMMARY" --metadata "$META" \
        --target-conns "$TARGET_CONNS" \
        --max-mb-per-conn "$MAX_MB_PER_CONN" \
        --max-slope-mb-per-hour "$MAX_SLOPE_MB_PER_HOUR" \
        --max-errors "$MAX_ERRORS" \
        --max-timeouts "$MAX_TIMEOUTS"
    analyzer_rc=$?
    set -e
    if [ "$analyzer_rc" -eq 0 ]; then
        log_msg "result: PASS; summary=${SUMMARY}"
        exit 0
    elif [ "$analyzer_rc" -eq 1 ]; then
        log_msg "result: FAIL; summary=${SUMMARY}"
        exit 1
    else
        log_msg "analyzer error (exit ${analyzer_rc}); csv=${CSV}"
        exit "$EX_PREREQ"
    fi
}

main() {
    parse_args "$@"
    validate_config
    resolve_tools
    export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}"
    if [ "$DRY_RUN" = "1" ]; then
        dry_run_plan
        exit 0
    fi
    run_soak
}

main "$@"
