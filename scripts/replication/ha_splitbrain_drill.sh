#!/usr/bin/env bash
# ha_splitbrain_drill.sh — gated experimental HA split-brain / fencing
# characterization drill for a disposable native PostgreSQL 18 old primary
# and a disposable pgrust standby replica.
#
# This drill is deliberately NOT a creation of automatic failover and NOT
# production evidence. It characterizes what happens when a pgrust standby is
# promoted while the old native PostgreSQL 18 primary is still running and
# writable (no fencing/quorum/STONITH):
#   1. Build a disposable native PG18 primary with a test schema/table and a
#      small bounded insert load, take an official pg_basebackup, and start a
#      pgrust standby streaming/read-only from it.
#   2. Promote the pgrust standby with pg_promote(true, TIMEOUT) while the old
#      primary remains up and writable.
#   3. Verify and record the absence of fencing/split-brain resolution: the
#      old primary still accepts writes, both sides diverge after the branch
#      point, the promoted node moves to timeline TLI+1 while the old primary
#      stays on the old timeline, and timeline history exists only on the
#      promoted node.
#   4. Measure bounded RPO (committed old-primary rows at the failover
#      watermark missing from the promoted node) and RTO (promote request to
#      first accepted promoted write) under the small write load.
#   5. Stop the old primary and attempt a naive rejoin as a standby pointed at
#      the promoted node (expected to fail without rewind/rebuild because the
#      old data directory contains diverged WAL). Then rebuild a fresh native
#      PG18 standby via official pg_basebackup from the promoted pgrust node
#      and verify catch-up (proves rebuild requirement and promoted-node
#      basebackup/walsender source on the new timeline).
#   6. If feasible, add a cascading native PG18 standby that streams from the
#      rebuilt standby (new primary -> rebuilt standby -> cascading standby)
#      and verify both catch up after a new write on the promoted node.
#
# Safety:
#   - All servers are disposable, bind 127.0.0.1, use private Unix sockets in
#     a short /tmp directory, non-default ports (5432 refused), and trust auth
#     for local disposable access only. Never run this against existing data
#     directories or production hosts.
#   - Cleanup stops only processes started by this script and removes only
#     its own run/socket directories unless --keep. The generated load writer
#     is stopped on cleanup.
#   - Live execution requires --experimental-split-brain (disposable-only
#     acknowledgement). Without it the script exits 3 (gated) without creating
#     servers or temp directories. --check/--dry-run validates options/tools
#     and exits 0 without starting anything.
#
# Output: progress/diagnostics to stderr; one JSON report to stdout and
# --report FILE (and --keep keeps a copy in the run directory).
# Exit codes: 0 PASS, 1 error, 2 usage, 3 gated (missing experimental flag).
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
PREFIX="pgrust_drill_"
SLOT_SUFFIX="_slot"

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_BIN=${PGRUST_BIN:-}
PGRUST_POSTGRES=${PGRUST_POSTGRES:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${SB_WORK_DIR:-${TMPDIR:-/tmp}}
KEEP=0
DRY_RUN=0
TIMEOUT=${SB_TIMEOUT:-90}
REPORT_FILE=${SB_REPORT_FILE:-}
EXPERIMENTAL_SPLIT_BRAIN=0
SCHEMA=${SB_SCHEMA:-}
OLD_PRIMARY_PORT=${SB_OLD_PRIMARY_PORT:-55452}
PROMOTED_PORT=${SB_PROMOTED_PORT:-55453}
REBUILT_PORT=${SB_REBUILT_PORT:-55454}
CASCADE_PORT=${SB_CASCADE_PORT:-55455}
LOAD_BATCH=${SB_LOAD_BATCH:-20}
INJECT_REPLICATION_GAP=1

PG_PSQL=""
PG_POSTGRES=""
PG_INITDB=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PGRUST_POSTGRES_PATH=""
PGRUST_SHARE_DIR=""
OLD_VERSION_NUM=""
OLD_VERSION=""
OLD_VERSION_LINE=""
PROMOTED_VERSION_NUM=""
PROMOTED_VERSION=""
PROMOTED_VERSION_LINE=""

RUN_DIR=""
SOCKET_DIR=""
OLD_DATA=""
PROMOTED_DATA=""
REBUILT_DATA=""
CASCADE_DATA=""
OLD_LOG=""
PROMOTED_LOG=""
REBUILT_LOG=""
CASCADE_LOG=""
REJOIN_LOG=""
LOAD_STOP_FILE=""
LOAD_WRITER_PID=""
STARTED_OLD_PID=""
STARTED_PROMOTED_PID=""
STARTED_REBUILT_PID=""
STARTED_CASCADE_PID=""
STARTED_REJOIN_PID=""
REPORT_ENABLED=0
FINAL_STATUS="FAIL"
FINAL_EXIT=""
ERROR_MESSAGE=""
START_EPOCH=""
START_UTC=""
CLEANUP_DETAIL=""
RUN_DIR_REMOVED=0
RUN_DIR_KEPT=0

PRIMARY_SEED_CHECKSUM=""
PRIMARY_POST_DML_CHECKSUM=""
PROMOTED_POST_DML_CHECKSUM=""
PROMOTED_POST_PROMOTE_CHECKSUM=""
OLD_LSN_BEFORE_PROMOTE=""
PROMOTED_REPLAY_LSN_BEFORE_PROMOTE=""
PROMOTED_TARGET_LSN=""
OLD_TIMELINE_HEX=""
PROMOTED_TIMELINE_HEX=""
TIMELINE_HISTORY_PRESENT=0
OLD_PRIMARY_WRITABLE_AFTER_PROMOTE=0
OLD_PRIMARY_WRITE_ERROR=""
AUTOMATIC_FENCING=0
AUTOMATIC_SPLIT_BRAIN_RESOLUTION=0
DIVERGENCE_DETECTED=0
OLD_CHECKSUM_AFTER_DIVERGENCE=""
PROMOTED_CHECKSUM_AFTER_DIVERGENCE=""
OLD_HAS_NEW_ROW=0
PROMOTED_HAS_OLD_ROW=0
RPO_OLD_ROWS_AT_WATERMARK="0"
RPO_PROMOTED_ROWS_AT_WATERMARK="0"
RPO_ROWS_LOST="0"
RPO_LAG_BYTES_AT_PROMOTE=""
REPLICATION_GAP_INJECTED=0
REPLICATION_GAP_MARKER_ROWS=0
LOAD_BATCH_ROWS="$LOAD_BATCH"
LOAD_ROWS_TOTAL="0"
PROMOTED_MAX_WORKER_PROCESSES=""
RTO_PROMOTE_CALL_MS=""
RTO_PROMOTE_COMPLETE_MS=""
RTO_WRITE_PROBE_MS=""
PROMOTION_PERFORMED=0
NAIVE_REJOIN_ATTEMPTED=0
NAIVE_REJOIN_SUCCEEDED=0
NAIVE_REJOIN_REASON=""
REBUILD_PERFORMED=0
REBUILD_CAUGHT_UP=0
REBUILD_CHECKSUM=""
CASCADE_PERFORMED=0
CASCADE_CAUGHT_UP=0
CASCADE_CHECKSUM=""

STEP_NAMES=()
STEP_STATUSES=()
STEP_DETAILS=()
STEP_SECONDS=()
STEP_COUNT=0

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    ERROR_MESSAGE=$*
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

usage() {
    cat <<'EOF'
Usage: ha_splitbrain_drill.sh [options]

GATED experimental HA split-brain/fencing characterization (disposable only):
native PostgreSQL 18 old primary + pgrust standby. Promotes the pgrust standby
while the old primary is still running/writable, verifies the lack of automatic
fencing/split-brain resolution, measures bounded RPO/RTO under a small insert
load, records old-primary timeline divergence, tests naive rejoin (expected to
require rewind/rebuild), rebuilds a native standby from the promoted node, and
optionally adds a cascading standby. NOT production failover/quorum/fencing
evidence; native PG18 remains the production reference.

Options:
  --experimental-split-brain
                          Required acknowledgement for live execution. The
                          scenario intentionally causes split-brain/divergence
                          on disposable clusters. Without this flag a live run
                          exits 3 (GATED) without starting servers.
  --schema NAME           Test schema (must start with "pgrust_drill_",
                          lower-case [a-z0-9_], max 50 chars for slot names).
                          Default: pgrust_drill_sb_<UTCstamp>_<pid>.
  --pg-bin DIR            Official PostgreSQL 18 binaries (or PG_BIN):
                          psql, initdb, postgres, pg_basebackup,
                          pg_verifybackup. Must not be pgrust binaries.
  --pgrust-bin DIR        pgrust binaries directory (or PGRUST_BIN_DIR) with
                          postgres; share discovery beside it.
  --pgrust-postgres FILE  Explicit pgrust postgres (or PGRUST_POSTGRES /
                          PGRUST_BIN when it is a file).
  --pgrust-share-dir DIR  pgrust share/ directory with postgres.bki.
  --old-primary-port PORT Disposable old native PG18 primary port
                          (default 55452; 5432 refused).
  --promoted-port PORT    Disposable promoted pgrust port (default 55453).
  --rebuilt-port PORT     Disposable rebuilt native standby port (default
                          55454).
  --cascade-port PORT     Disposable cascading native standby port (default
                          55455).
  --load-batch N          Rows per bounded load INSERT batch (default 20).
  --no-replication-gap    Do not simulate a brief replication interruption
                          before promotion. By default the drill terminates
                          the old primary's walsender for the pgrust standby,
                          temporarily rejects replication TCP via pg_hba
                          reload, and commits one extra marker batch (plus
                          ongoing load) before promotion, so the bounded async
                          RPO measurement exercises a real gap/partition while
                          the old primary stays running/writable.
  --report FILE           Write JSON report to FILE (also printed to stdout).
  --work-dir DIR          Writable parent for the disposable run dir
                          (default TMPDIR or /tmp).
  --timeout SECONDS       Readiness/catch-up/promote timeout (default 90).
  --keep                  Keep the run dir/logs/report copy after stopping
                          servers (disposable data only).
  --dry-run, --check      Validate options, tools, versions and ports without
                          starting servers or creating temp dirs; exit 0.
  -h, --help              Show this help and exit 0.

Exit codes: 0 PASS, 1 runtime/validation error, 2 usage error,
            3 gated (live run requires --experimental-split-brain).
EOF
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
    shift 2
}

is_valid_ident() {
    case "$1" in
        ''|*[!A-Za-z0-9_]*) return 1 ;;
    esac
    case "$1" in
        [0-9]*) return 1 ;;
    esac
    return 0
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

validate_disposable_port() {
    local label=$1 port=$2 rc=0
    validate_port "$port" || rc=$?
    if [ "$rc" -eq 2 ]; then
        usage_error "$label port $port is refused (5432 is reserved); use a non-default port"
    fi
    if [ "$rc" -ne 0 ]; then
        usage_error "invalid $label port '$port' (need integer 1024-65535, not 5432)"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --experimental-split-brain)
            EXPERIMENTAL_SPLIT_BRAIN=1
            shift
            ;;
        --schema)
            need_value "$1" "$#"
            SCHEMA=$2
            shift 2
            ;;
        --schema=*)
            SCHEMA=${1#*=}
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
        --pgrust-bin)
            need_value "$1" "$#"
            PGRUST_BIN_DIR=$2
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN_DIR=${1#*=}
            shift
            ;;
        --pgrust-postgres)
            need_value "$1" "$#"
            PGRUST_POSTGRES=$2
            shift 2
            ;;
        --pgrust-postgres=*)
            PGRUST_POSTGRES=${1#*=}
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
        --old-primary-port)
            need_value "$1" "$#"
            OLD_PRIMARY_PORT=$2
            shift 2
            ;;
        --old-primary-port=*)
            OLD_PRIMARY_PORT=${1#*=}
            shift
            ;;
        --promoted-port)
            need_value "$1" "$#"
            PROMOTED_PORT=$2
            shift 2
            ;;
        --promoted-port=*)
            PROMOTED_PORT=${1#*=}
            shift
            ;;
        --rebuilt-port)
            need_value "$1" "$#"
            REBUILT_PORT=$2
            shift 2
            ;;
        --rebuilt-port=*)
            REBUILT_PORT=${1#*=}
            shift
            ;;
        --cascade-port)
            need_value "$1" "$#"
            CASCADE_PORT=$2
            shift 2
            ;;
        --cascade-port=*)
            CASCADE_PORT=${1#*=}
            shift
            ;;
        --load-batch)
            need_value "$1" "$#"
            LOAD_BATCH=$2
            shift 2
            ;;
        --load-batch=*)
            LOAD_BATCH=${1#*=}
            shift
            ;;
        --no-replication-gap)
            INJECT_REPLICATION_GAP=0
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
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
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
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer number of seconds" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be at least 1 second"
fi
case "$LOAD_BATCH" in
    ''|*[!0-9]*) usage_error "--load-batch must be a positive integer" ;;
esac
if [ "$LOAD_BATCH" -lt 1 ] || [ "$LOAD_BATCH" -gt 1000 ]; then
    usage_error "--load-batch must be between 1 and 1000"
fi
LOAD_BATCH_ROWS=$LOAD_BATCH

validate_disposable_port "old-primary" "$OLD_PRIMARY_PORT"
validate_disposable_port "promoted" "$PROMOTED_PORT"
validate_disposable_port "rebuilt" "$REBUILT_PORT"
validate_disposable_port "cascade" "$CASCADE_PORT"
if [ "$OLD_PRIMARY_PORT" = "$PROMOTED_PORT" ] || [ "$OLD_PRIMARY_PORT" = "$REBUILT_PORT" ] || [ "$OLD_PRIMARY_PORT" = "$CASCADE_PORT" ] || \
   [ "$PROMOTED_PORT" = "$REBUILT_PORT" ] || [ "$PROMOTED_PORT" = "$CASCADE_PORT" ] || [ "$REBUILT_PORT" = "$CASCADE_PORT" ]; then
    usage_error "old-primary, promoted, rebuilt and cascade ports must all differ"
fi

RUN_ID=$(date -u +%Y%m%d%H%M%S)_$$
if [ -z "$SCHEMA" ]; then
    SCHEMA="${PREFIX}sb_${RUN_ID}"
fi
case "$SCHEMA" in
    "${PREFIX}"*) ;;
    *) usage_error "--schema must start with '$PREFIX' (got '$SCHEMA')" ;;
esac
if ! is_valid_ident "$SCHEMA"; then
    usage_error "--schema must be a valid unquoted identifier [a-z_][a-z0-9_]* (got '$SCHEMA')"
fi
case "$SCHEMA" in
    *[!a-z0-9_]*) usage_error "--schema must be lower-case [a-z0-9_] (got '$SCHEMA')" ;;
esac
if [ "${#SCHEMA}" -gt 50 ]; then
    usage_error "--schema is too long (max 50 chars so derived slot name fits 63 bytes): ${#SCHEMA}"
fi
SLOT="${SCHEMA}${SLOT_SUFFIX}"

if [ -n "$REPORT_FILE" ]; then
    report_parent=$(dirname "$REPORT_FILE")
    if [ ! -d "$report_parent" ]; then
        usage_error "--report parent directory does not exist: $report_parent"
    fi
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    die "work directory is missing or not writable: $WORK_DIR"
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$EXPERIMENTAL_SPLIT_BRAIN" -ne 1 ]; then
    info "GATED: HA split-brain/fencing characterization is experimental and disposable-only."
    info "Re-run with --experimental-split-brain to intentionally create split-brain/divergence, or use --check for validation."
    exit 3
fi

# --- Tool resolution --------------------------------------------------------

resolve_official_tool() {
    local name=$1
    if [ -n "$PG_BIN" ]; then
        printf '%s\n' "$PG_BIN/$name"
        return 0
    fi
    if command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
        return 0
    fi
    printf '%s\n' ""
}

verify_official_tool() {
    local label=$1 path=$2 version_line major
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        die "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable (set --pg-bin/PG_BIN; pgrust tarballs do not ship pg_basebackup/pg_verifybackup)"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for required $label"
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
}

check_pgrust_postgres() {
    local path=$1 version_line major
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        die "pgrust postgres binary not found or not executable (set --pgrust-bin/PGRUST_BIN_DIR or --pgrust-postgres)"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for pgrust postgres"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*) ;;
        *) die "pgrust postgres at $path does not identify as pgrust: $version_line" ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        major=$(printf '%s\n' "$version_line" | sed -n 's/.*pgrust[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    fi
    if [ -n "$major" ] && [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "pgrust postgres must be PostgreSQL $REQUIRED_PG_MAJOR-compatible (got: $version_line)"
    fi
}

PG_PSQL=$(resolve_official_tool psql)
PG_POSTGRES=$(resolve_official_tool postgres)
PG_INITDB=$(resolve_official_tool initdb)
PG_BASEBACKUP=$(resolve_official_tool pg_basebackup)
PG_VERIFYBACKUP=$(resolve_official_tool pg_verifybackup)
verify_official_tool psql "$PG_PSQL"
verify_official_tool postgres "$PG_POSTGRES"
verify_official_tool initdb "$PG_INITDB"
verify_official_tool pg_basebackup "$PG_BASEBACKUP"
verify_official_tool pg_verifybackup "$PG_VERIFYBACKUP"

if [ -n "$PGRUST_BIN_DIR" ]; then
    if [ -z "$PGRUST_POSTGRES" ] && [ -z "$PGRUST_BIN" ]; then
        PGRUST_POSTGRES="$PGRUST_BIN_DIR/postgres"
    fi
fi
if [ -z "$PGRUST_POSTGRES" ] && [ -n "$PGRUST_BIN" ]; then
    if [ -d "$PGRUST_BIN" ]; then
        PGRUST_POSTGRES="$PGRUST_BIN/postgres"
    else
        PGRUST_POSTGRES=$PGRUST_BIN
    fi
fi
if [ -z "$PGRUST_POSTGRES" ] && command -v pgrust-postgres >/dev/null 2>&1; then
    PGRUST_POSTGRES=$(command -v pgrust-postgres)
fi
if [ -n "$PGRUST_POSTGRES" ] && [ -x "$PGRUST_POSTGRES" ]; then
    PGRUST_POSTGRES_PATH=$PGRUST_POSTGRES
fi
check_pgrust_postgres "$PGRUST_POSTGRES_PATH"
if [ -n "$PGRUST_PGSHAREDIR" ]; then
    if [ -f "$PGRUST_PGSHAREDIR/postgres.bki" ]; then
        PGRUST_SHARE_DIR=$PGRUST_PGSHAREDIR
    else
        die "pgrust share dir does not contain postgres.bki: $PGRUST_PGSHAREDIR"
    fi
elif [ -n "$PGRUST_POSTGRES_PATH" ]; then
    pgdir=$(dirname "$PGRUST_POSTGRES_PATH")
    if [ -f "$pgdir/share/postgres.bki" ]; then
        PGRUST_SHARE_DIR="$pgdir/share"
    elif [ -f "$pgdir/../share/postgresql/postgres.bki" ]; then
        PGRUST_SHARE_DIR="$pgdir/../share/postgresql"
    else
        die "cannot locate pgrust share/postgres.bki beside $PGRUST_POSTGRES_PATH (set --pgrust-share-dir/PGRUST_PGSHAREDIR)"
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "check OK"
    info "experimental_split_brain=$EXPERIMENTAL_SPLIT_BRAIN (live requires --experimental-split-brain)"
    info "schema=$SCHEMA slot=$SLOT"
    info "old-primary=127.0.0.1:$OLD_PRIMARY_PORT promoted=127.0.0.1:$PROMOTED_PORT rebuilt=127.0.0.1:$REBUILT_PORT cascade=127.0.0.1:$CASCADE_PORT"
    exit 0
fi

# --- Reporting/cleanup helpers ---------------------------------------------

# shellcheck disable=SC2329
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

# shellcheck disable=SC2329
json_bool() {
    if [ "$1" -eq 1 ] 2>/dev/null; then
        printf 'true'
    else
        printf 'false'
    fi
}

record_step() {
    local name=$1 status=$2 detail=$3 seconds=$4
    STEP_NAMES[STEP_COUNT]=$name
    STEP_STATUSES[STEP_COUNT]=$status
    STEP_DETAILS[STEP_COUNT]=$detail
    STEP_SECONDS[STEP_COUNT]=$seconds
    STEP_COUNT=$((STEP_COUNT + 1))
}

# shellcheck disable=SC2329
stop_process() {
    local pid=$1
    local i=0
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

now_ms() {
    local t
    t=$(date +%s%N 2>/dev/null || true)
    case "$t" in
        ''|*N) printf '%s000' "$(date +%s)" ;;
        *) printf '%s' "$(( t / 1000000 ))" ;;
    esac
}

# shellcheck disable=SC2329
write_report_to() {
    local out=$1
    local now_utc now_epoch duration i steps_json error_json
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    now_epoch=$(date +%s)
    duration=$((now_epoch - START_EPOCH))
    steps_json=""
    i=0
    while [ "$i" -lt "$STEP_COUNT" ]; do
        if [ "$i" -gt 0 ]; then
            steps_json="${steps_json},"
        fi
        steps_json="${steps_json}{\"name\":$(json_escape "${STEP_NAMES[$i]}"),\"status\":$(json_escape "${STEP_STATUSES[$i]}"),\"seconds\":${STEP_SECONDS[$i]},\"detail\":$(json_escape "${STEP_DETAILS[$i]}")}"
        i=$((i + 1))
    done
    error_json="null"
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json=$(json_escape "$ERROR_MESSAGE")
    fi
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "ha_splitbrain_fencing",\n'
        printf '  "status": %s,\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": %s,\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": %s,\n' "$(json_escape "$now_utc")"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "experimental_split_brain": true,\n'
        printf '  "production_supported": false,\n'
        printf '  "schema": %s,\n' "$(json_escape "$SCHEMA")"
        printf '  "slot": %s,\n' "$(json_escape "$SLOT")"
        printf '  "old_primary": {"flavor": "native", "host": "127.0.0.1", "port": %s, "server_version_num": %s, "server_version": %s, "version": %s, "timeline": %s},\n' \
            "$OLD_PRIMARY_PORT" "$(json_escape "$OLD_VERSION_NUM")" "$(json_escape "$OLD_VERSION")" \
            "$(json_escape "$OLD_VERSION_LINE")" "$(json_escape "$OLD_TIMELINE_HEX")"
        printf '  "promoted": {"flavor": "pgrust", "host": "127.0.0.1", "port": %s, "server_version_num": %s, "server_version": %s, "version": %s, "promoted": %s, "timeline": %s, "target_lsn": %s},\n' \
            "$PROMOTED_PORT" "$(json_escape "$PROMOTED_VERSION_NUM")" "$(json_escape "$PROMOTED_VERSION")" \
            "$(json_escape "$PROMOTED_VERSION_LINE")" "$(json_bool "$PROMOTION_PERFORMED")" \
            "$(json_escape "$PROMOTED_TIMELINE_HEX")" "$(json_escape "$PROMOTED_TARGET_LSN")"
        printf '  "split_brain": {"old_primary_writable_after_promote": %s, "old_primary_write_error": %s, "automatic_fencing": %s, "automatic_split_brain_resolution": %s, "divergence_detected": %s, "old_primary_timeline": %s, "promoted_timeline": %s, "timeline_history_present": %s, "old_primary_checksum_after_divergence": %s, "promoted_checksum_after_divergence": %s, "old_primary_has_new_row": %s, "promoted_has_old_row": %s},\n' \
            "$(json_bool "$OLD_PRIMARY_WRITABLE_AFTER_PROMOTE")" "$(json_escape "$OLD_PRIMARY_WRITE_ERROR")" \
            "$(json_bool "$AUTOMATIC_FENCING")" "$(json_bool "$AUTOMATIC_SPLIT_BRAIN_RESOLUTION")" \
            "$(json_bool "$DIVERGENCE_DETECTED")" "$(json_escape "$OLD_TIMELINE_HEX")" "$(json_escape "$PROMOTED_TIMELINE_HEX")" \
            "$(json_bool "$TIMELINE_HISTORY_PRESENT")" "$(json_escape "$OLD_CHECKSUM_AFTER_DIVERGENCE")" \
            "$(json_escape "$PROMOTED_CHECKSUM_AFTER_DIVERGENCE")" "$(json_bool "$OLD_HAS_NEW_ROW")" "$(json_bool "$PROMOTED_HAS_OLD_ROW")"
        printf '  "rpo_rto": {"load_batch_rows": %s, "load_rows_total": %s, "replication_gap_injected": %s, "replication_gap_marker_rows": %s, "old_primary_rows_at_watermark": %s, "promoted_rows_at_watermark": %s, "rows_lost_observed": %s, "old_primary_lsn_before_promote": %s, "promoted_replay_lsn_before_promote": %s, "lag_bytes_at_promote": %s, "rto_promote_call_ms": %s, "rto_promote_complete_ms": %s, "rto_write_probe_ms": %s},\n' \
            "$LOAD_BATCH_ROWS" "$(json_escape "$LOAD_ROWS_TOTAL")" "$(json_bool "$REPLICATION_GAP_INJECTED")" \
            "$REPLICATION_GAP_MARKER_ROWS" "$(json_escape "$RPO_OLD_ROWS_AT_WATERMARK")" \
            "$(json_escape "$RPO_PROMOTED_ROWS_AT_WATERMARK")" "$(json_escape "$RPO_ROWS_LOST")" \
            "$(json_escape "$OLD_LSN_BEFORE_PROMOTE")" "$(json_escape "$PROMOTED_REPLAY_LSN_BEFORE_PROMOTE")" \
            "$(json_escape "$RPO_LAG_BYTES_AT_PROMOTE")" "$(json_escape "$RTO_PROMOTE_CALL_MS")" \
            "$(json_escape "$RTO_PROMOTE_COMPLETE_MS")" "$(json_escape "$RTO_WRITE_PROBE_MS")"
        printf '  "rejoin": {"naive_rejoin_attempted": %s, "naive_rejoin_succeeded": %s, "naive_rejoin_reason": %s, "rebuild_performed": %s, "rebuild_caught_up": %s, "rebuild_checksum": %s},\n' \
            "$(json_bool "$NAIVE_REJOIN_ATTEMPTED")" "$(json_bool "$NAIVE_REJOIN_SUCCEEDED")" \
            "$(json_escape "$NAIVE_REJOIN_REASON")" "$(json_bool "$REBUILD_PERFORMED")" \
            "$(json_bool "$REBUILD_CAUGHT_UP")" "$(json_escape "$REBUILD_CHECKSUM")"
        printf '  "cascading": {"performed": %s, "caught_up": %s, "checksum": %s, "topology": "promoted_pgrust -> rebuilt_native_standby -> cascading_native_standby"},\n' \
            "$(json_bool "$CASCADE_PERFORMED")" "$(json_bool "$CASCADE_CAUGHT_UP")" "$(json_escape "$CASCADE_CHECKSUM")"
        printf '  "steps": [%s],\n' "$steps_json"
        printf '  "checks": {"primary_seed_checksum": %s, "primary_post_dml_checksum": %s, "promoted_post_dml_checksum": %s, "promoted_post_promote_checksum": %s},\n' \
            "$(json_escape "$PRIMARY_SEED_CHECKSUM")" "$(json_escape "$PRIMARY_POST_DML_CHECKSUM")" \
            "$(json_escape "$PROMOTED_POST_DML_CHECKSUM")" "$(json_escape "$PROMOTED_POST_PROMOTE_CHECKSUM")"
        printf '  "cleanup": {"run_dir_kept": %s, "run_dir_removed": %s, "detail": %s}\n' \
            "$(json_bool "$RUN_DIR_KEPT")" "$(json_bool "$RUN_DIR_REMOVED")" "$(json_escape "$CLEANUP_DETAIL")"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-splitbrain-report.XXXXXX") || {
        printf '%s: warning: could not create temporary report file\n' "$SCRIPT_NAME" >&2
        return 1
    }
    if ! write_report_to "$tmp"; then
        rm -f -- "$tmp"
        printf '%s: warning: failed to build JSON report\n' "$SCRIPT_NAME" >&2
        return 1
    fi
    cat "$tmp"
    if [ -n "$REPORT_FILE" ]; then
        if ! cp "$tmp" "$REPORT_FILE"; then
            printf '%s: error: failed to write report to %s\n' "$SCRIPT_NAME" "$REPORT_FILE" >&2
            FINAL_STATUS=FAIL
            if [ -z "$FINAL_EXIT" ] || [ "$FINAL_EXIT" -eq 0 ]; then
                FINAL_EXIT=1
            fi
        fi
    fi
    if [ "$KEEP" -eq 1 ] && [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
        cp "$tmp" "$RUN_DIR/report.json" 2>/dev/null || true
    fi
    rm -f -- "$tmp"
    return 0
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    local saved_exit
    trap - EXIT INT TERM
    if [ -z "$FINAL_EXIT" ]; then
        if [ "$status" -ne 0 ]; then
            FINAL_EXIT=$status
            FINAL_STATUS=FAIL
        else
            FINAL_EXIT=0
        fi
    fi
    if [ "$FINAL_STATUS" = "FAIL" ] && [ -z "$ERROR_MESSAGE" ] && [ "${FINAL_EXIT:-0}" -ne 0 ]; then
        ERROR_MESSAGE="command failed with exit status $FINAL_EXIT"
    fi
    set +e
    if [ "$REPORT_ENABLED" -eq 1 ]; then
        if [ -n "$LOAD_WRITER_PID" ]; then
            if [ -n "$LOAD_STOP_FILE" ]; then
                : >"$LOAD_STOP_FILE" 2>/dev/null || true
            fi
            stop_process "$LOAD_WRITER_PID"
            LOAD_WRITER_PID=""
        fi
        if [ -n "$STARTED_CASCADE_PID" ]; then
            stop_process "$STARTED_CASCADE_PID"
            STARTED_CASCADE_PID=""
        fi
        if [ -n "$STARTED_REBUILT_PID" ]; then
            stop_process "$STARTED_REBUILT_PID"
            STARTED_REBUILT_PID=""
        fi
        if [ -n "$STARTED_REJOIN_PID" ]; then
            stop_process "$STARTED_REJOIN_PID"
            STARTED_REJOIN_PID=""
        fi
        if [ -n "$STARTED_PROMOTED_PID" ]; then
            stop_process "$STARTED_PROMOTED_PID"
            STARTED_PROMOTED_PID=""
        fi
        if [ -n "$STARTED_OLD_PID" ]; then
            stop_process "$STARTED_OLD_PID"
            STARTED_OLD_PID=""
        fi
        if [ -n "$SOCKET_DIR" ] && [ -d "$SOCKET_DIR" ] && [ "$KEEP" -eq 0 ]; then
            rm -rf -- "$SOCKET_DIR" 2>/dev/null || true
        fi
        if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
            if [ "$KEEP" -eq 1 ]; then
                RUN_DIR_KEPT=1
                info "kept disposable run directory: $RUN_DIR"
            else
                if rm -rf -- "$RUN_DIR"; then
                    RUN_DIR_REMOVED=1
                else
                    CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot remove run directory $RUN_DIR; "
                    if [ "$FINAL_STATUS" != "FAIL" ]; then
                        FINAL_STATUS=FAIL
                        FINAL_EXIT=1
                    fi
                fi
            fi
        fi
        if ! emit_report; then
            if [ "$FINAL_STATUS" != "FAIL" ]; then
                FINAL_STATUS=FAIL
                FINAL_EXIT=1
            fi
        fi
    fi
    set -e
    saved_exit=$FINAL_EXIT
    exit "$saved_exit"
}
trap cleanup EXIT
trap 'ERROR_MESSAGE="interrupted by signal"; FINAL_STATUS=FAIL; FINAL_EXIT=130; exit 130' INT
trap 'ERROR_MESSAGE="terminated by signal"; FINAL_STATUS=FAIL; FINAL_EXIT=143; exit 143' TERM

# --- Connection helpers -----------------------------------------------------

psql_cmd() {
    local host=$1 port=$2 user=$3 db=$4 passfile=$5
    shift 5
    if [ -n "$passfile" ]; then
        PGPASSFILE="$passfile" PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
    else
        PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
    fi
}

old_psql() {
    psql_cmd "127.0.0.1" "$OLD_PRIMARY_PORT" "postgres" "postgres" "" "$@"
}

promoted_psql() {
    psql_cmd "127.0.0.1" "$PROMOTED_PORT" "postgres" "postgres" "" "$@"
}

rebuilt_psql() {
    psql_cmd "127.0.0.1" "$REBUILT_PORT" "postgres" "postgres" "" "$@"
}

cascade_psql() {
    psql_cmd "127.0.0.1" "$CASCADE_PORT" "postgres" "postgres" "" "$@"
}

table_checksum_old() {
    old_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
}

table_checksum_promoted() {
    promoted_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
}

table_checksum_rebuilt() {
    rebuilt_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
}

table_checksum_cascade() {
    cascade_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
}

wait_for_psql_ready() {
    local label=$1 host=$2 port=$3 user=$4 db=$5 pid=$6 log=$7
    local deadline out
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            printf '%s: error: %s server exited before becoming ready; log tail:\n' "$SCRIPT_NAME" "$label" >&2
            tail -n 50 "$log" >&2 || true
            return 1
        fi
        out=$(psql_cmd "$host" "$port" "$user" "$db" "" -At -c "SELECT 1" 2>/dev/null || true)
        if [ "$out" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: %s server not ready within %ss; log tail:\n' "$SCRIPT_NAME" "$label" "$TIMEOUT" >&2
            tail -n 50 "$log" >&2 || true
            return 1
        fi
        sleep 0.2
    done
}

wait_for_recovery_ready() {
    local label=$1 psql_func=$2 pid=$3 log=$4
    local deadline in_rec
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if ! kill -0 "$pid" 2>/dev/null; then
            printf '%s: error: %s exited while waiting for recovery mode; log tail:\n' "$SCRIPT_NAME" "$label" >&2
            tail -n 60 "$log" >&2 || true
            return 1
        fi
        in_rec=$("$psql_func" -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
        if [ "$in_rec" = "t" ] || [ "$in_rec" = "true" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: %s did not enter recovery within %ss; log tail:\n' "$SCRIPT_NAME" "$label" "$TIMEOUT" >&2
            tail -n 60 "$log" >&2 || true
            return 1
        fi
        sleep 0.25
    done
}

wait_checksum_match() {
    local label=$1 psql_func=$2 expected=$3 pid=$4 log=$5
    local deadline got
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            printf '%s: error: %s exited while catching up; log tail:\n' "$SCRIPT_NAME" "$label" >&2
            tail -n 60 "$log" >&2 || true
            return 1
        fi
        got=$("$psql_func" -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;" 2>/dev/null || true)
        if [ "$got" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: %s did not catch up within %ss (got=%s expected=%s); log tail:\n' "$SCRIPT_NAME" "$label" "$TIMEOUT" "${got:-?}" "$expected" >&2
            tail -n 60 "$log" >&2 || true
            return 1
        fi
        sleep 0.25
    done
}

# --- Run setup --------------------------------------------------------------

REPORT_ENABLED=1
START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-ha-splitbrain.XXXXXX") || die "cannot create temporary run directory under $WORK_DIR"
SOCKET_DIR=$(mktemp -d "/tmp/pgrust-sb-sock.XXXXXX") || die "cannot create short socket directory under /tmp"
OLD_DATA="$RUN_DIR/old-primary-data"
PROMOTED_DATA="$RUN_DIR/promoted-data"
REBUILT_DATA="$RUN_DIR/rebuilt-data"
CASCADE_DATA="$RUN_DIR/cascade-data"
OLD_LOG="$RUN_DIR/old-primary.log"
PROMOTED_LOG="$RUN_DIR/promoted.log"
REBUILT_LOG="$RUN_DIR/rebuilt.log"
CASCADE_LOG="$RUN_DIR/cascade.log"
REJOIN_LOG="$RUN_DIR/rejoin-attempt.log"
LOAD_STOP_FILE="$RUN_DIR/load.stop"
info "run directory: $RUN_DIR"
info "socket directory: $SOCKET_DIR"

# --- 1. Disposable native PG18 old primary ----------------------------------

t0=$(date +%s)
info "initializing disposable native PostgreSQL 18 old primary"
if ! "$PG_INITDB" -D "$OLD_DATA" --no-locale --encoding=UTF8 -U postgres -A trust --data-checksums >"$RUN_DIR/old-primary-initdb.log" 2>&1; then
    tail -n 40 "$RUN_DIR/old-primary-initdb.log" >&2 || true
    die "native PostgreSQL 18 initdb failed for old primary"
fi
"$PG_POSTGRES" -D "$OLD_DATA" -k "$SOCKET_DIR" -p "$OLD_PRIMARY_PORT" \
    -c listen_addresses=127.0.0.1 \
    -c wal_level=replica \
    -c max_wal_senders=10 \
    -c max_replication_slots=10 \
    -c hot_standby=on \
    >>"$OLD_LOG" 2>&1 &
STARTED_OLD_PID=$!
if ! wait_for_psql_ready "old-primary" "127.0.0.1" "$OLD_PRIMARY_PORT" "postgres" "postgres" "$STARTED_OLD_PID" "$OLD_LOG"; then
    die "old primary failed to become ready"
fi
OLD_META=$(old_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), current_setting('wal_level'), version()" 2>&1) || die "cannot query old primary metadata: $OLD_META"
OLD_META=$(printf '%s' "$OLD_META" | tr '\n' ' ')
OLD_VERSION_NUM=${OLD_META%%|*}
OLD_META_REST=${OLD_META#*|}
OLD_VERSION=${OLD_META_REST%%|*}
OLD_META_REST=${OLD_META_REST#*|}
OLD_WAL_LEVEL=${OLD_META_REST%%|*}
OLD_VERSION_LINE=${OLD_META_REST#*|}
case "$OLD_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *) die "old primary is not PostgreSQL 18 (server_version_num='$OLD_VERSION_NUM')" ;;
esac
case "$OLD_VERSION_LINE" in
    *pgrust*|*PGRUST*) die "old primary unexpectedly reports pgrust: $OLD_VERSION_LINE" ;;
esac
case "$OLD_WAL_LEVEL" in
    replica|logical) ;;
    *) die "old primary wal_level='$OLD_WAL_LEVEL' (need replica or logical)" ;;
esac
oldecho=$(old_psql -At -c "SHOW data_checksums" 2>/dev/null | tr -d '\n' || true)
if [ "$oldecho" != "on" ]; then
    die "old primary data checksums are not on (got '${oldecho:-?}')"
fi
info "old primary: $OLD_VERSION_LINE (wal_level=$OLD_WAL_LEVEL)"
record_step "old_primary_start" "PASS" "$OLD_VERSION_LINE (wal_level=$OLD_WAL_LEVEL, data_checksums=on)" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
if ! old_psql -q -c "CREATE SCHEMA \"$SCHEMA\"; CREATE TABLE \"$SCHEMA\".\"items\" (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30); CREATE TABLE \"$SCHEMA\".\"load\" (id bigserial PRIMARY KEY, note text NOT NULL, created_at timestamptz NOT NULL DEFAULT clock_timestamp());" >"$RUN_DIR/schema-setup.log" 2>&1; then
    cat "$RUN_DIR/schema-setup.log" >&2 || true
    die "failed to create/seed test schema on old primary"
fi
PRIMARY_SEED_CHECKSUM=$(table_checksum_old) || die "cannot compute old primary seed checksum"
OLD_TIMELINE_HEX=$(old_psql -At -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>&1) || die "cannot read old primary timeline: $OLD_TIMELINE_HEX"
OLD_TIMELINE_HEX=$(printf '%s' "$OLD_TIMELINE_HEX" | tr 'a-f' 'A-F')
record_step "old_primary_schema" "PASS" "schema=$SCHEMA items seeded with 3 rows; load table created; timeline=$OLD_TIMELINE_HEX; checksum=$PRIMARY_SEED_CHECKSUM" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
if ! old_psql -q -c "SELECT pg_create_physical_replication_slot('$SLOT');" >"$RUN_DIR/slot-setup.log" 2>&1; then
    cat "$RUN_DIR/slot-setup.log" >&2 || true
    die "failed to create physical replication slot $SLOT on old primary"
fi
record_step "create_physical_slot" "PASS" "slot=$SLOT on old native primary" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
BASEBACKUP_LOG="$RUN_DIR/basebackup-to-pgrust.log"
if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$OLD_PRIMARY_PORT" -U postgres -D "$PROMOTED_DATA" -X stream -c fast -w >"$BASEBACKUP_LOG" 2>&1; then
    tail -n 40 "$BASEBACKUP_LOG" >&2 || true
    die "pg_basebackup for promoted pgrust standby failed"
fi
if ! "$PG_VERIFYBACKUP" "$PROMOTED_DATA" >"$RUN_DIR/verifybackup-to-pgrust.log" 2>&1; then
    tail -n 40 "$RUN_DIR/verifybackup-to-pgrust.log" >&2 || true
    die "pg_verifybackup failed on pgrust standby basebackup"
fi
record_step "pg_basebackup_pgrust_standby" "PASS" "official PG18 pg_basebackup -X stream -c fast + pg_verifybackup into disposable pgrust standby" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
: >"$PROMOTED_DATA/standby.signal" || die "failed to create standby.signal in pgrust standby data dir"
PROMOTED_CONNINFO="host=127.0.0.1 port=$OLD_PRIMARY_PORT user=postgres application_name=pgrust_sb_replica connect_timeout=10"
(
    ulimit -s 65520 2>/dev/null || true
    export RUST_MIN_STACK=33554432
    if [ -n "$PGRUST_SHARE_DIR" ]; then
        export PGRUST_PGSHAREDIR="$PGRUST_SHARE_DIR"
    fi
    exec "$PGRUST_POSTGRES_PATH" -D "$PROMOTED_DATA" -k "$SOCKET_DIR" -p "$PROMOTED_PORT" \
        -c listen_addresses=127.0.0.1 \
        -c io_method=sync \
        -c max_stack_depth=60000 \
        -c hot_standby=on \
        -c max_wal_senders=10 \
        -c max_replication_slots=10 \
        -c "primary_conninfo=$PROMOTED_CONNINFO" \
        -c "primary_slot_name=$SLOT"
) >>"$PROMOTED_LOG" 2>&1 &
STARTED_PROMOTED_PID=$!
if ! wait_for_psql_ready "promoted" "127.0.0.1" "$PROMOTED_PORT" "postgres" "postgres" "$STARTED_PROMOTED_PID" "$PROMOTED_LOG"; then
    die "pgrust standby failed to become ready"
fi
if ! wait_for_recovery_ready "pgrust standby" promoted_psql "$STARTED_PROMOTED_PID" "$PROMOTED_LOG"; then
    die "pgrust standby did not enter recovery mode"
fi
PROMOTED_META=$(promoted_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()" 2>&1) || die "cannot query pgrust standby metadata: $PROMOTED_META"
PROMOTED_META=$(printf '%s' "$PROMOTED_META" | tr '\n' ' ')
PROMOTED_VERSION_NUM=${PROMOTED_META%%|*}
PROMOTED_META_REST=${PROMOTED_META#*|}
PROMOTED_VERSION=${PROMOTED_META_REST%%|*}
PROMOTED_VERSION_LINE=${PROMOTED_META_REST#*|}
case "$PROMOTED_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *) die "pgrust standby does not report PostgreSQL 18 compatibility (server_version_num='$PROMOTED_VERSION_NUM')" ;;
esac
case "$PROMOTED_VERSION_LINE" in
    *pgrust*|*PGRUST*) ;;
    *) die "pgrust standby does not report pgrust: $PROMOTED_VERSION_LINE" ;;
esac
record_step "pgrust_standby_start" "PASS" "pgrust standby in recovery (pg_is_in_recovery=true); $PROMOTED_VERSION_LINE" "$(( $(date +%s) - t0 ))"
info "promoted candidate: $PROMOTED_VERSION_LINE (in recovery)"

t0=$(date +%s)
if ! old_psql -q -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (4, 'delta', 40); UPDATE \"$SCHEMA\".\"items\" SET note = 'beta2', val = 21 WHERE id = 2; DELETE FROM \"$SCHEMA\".\"items\" WHERE id = 3;" >"$RUN_DIR/post-backup-dml.log" 2>&1; then
    cat "$RUN_DIR/post-backup-dml.log" >&2 || true
    die "failed to apply post-basebackup DML on old primary"
fi
PRIMARY_POST_DML_CHECKSUM=$(table_checksum_old) || die "cannot compute old primary post-DML checksum"
if ! wait_checksum_match "pgrust standby" promoted_psql "$PRIMARY_POST_DML_CHECKSUM" "$STARTED_PROMOTED_PID" "$PROMOTED_LOG"; then
    die "pgrust standby did not catch up to old primary DML checksum"
fi
PROMOTED_POST_DML_CHECKSUM=$(table_checksum_promoted) || die "cannot compute pgrust standby post-DML checksum"
record_step "streaming_catchup" "PASS" "old primary -> pgrust standby catch-up checksum=$PROMOTED_POST_DML_CHECKSUM after INSERT/UPDATE/DELETE" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
RO_OUT=$(promoted_psql -At -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (999, 'readonly-probe', 0)" 2>&1) && RO_RC=0 || RO_RC=$?
if [ "$RO_RC" -eq 0 ]; then
    die "pgrust standby accepted a write while in recovery: $RO_OUT"
fi
case "$RO_OUT" in
    *[Rr]ead-only*|*[Rr]ecovery*|*[Hh]ot\ standby*|*cannot\ execute*) ;;
    *) die "pgrust standby rejected write with unexpected error: $RO_OUT" ;;
esac
record_step "standby_read_only" "PASS" "pgrust standby rejected write during recovery: $(printf '%s' "$RO_OUT" | tr '\n' ' ')" "$(( $(date +%s) - t0 ))"

# --- 2. Small bounded write load on old primary ------------------------------

t0=$(date +%s)
info "starting bounded write load on old primary (batch=$LOAD_BATCH rows)"
(
    while [ ! -f "$LOAD_STOP_FILE" ]; do
        old_psql -q -c "INSERT INTO \"$SCHEMA\".\"load\" (note) SELECT 'load' FROM generate_series(1, $LOAD_BATCH);" >/dev/null 2>&1 || true
        sleep 0.05
    done
) >>"$RUN_DIR/load-writer.log" 2>&1 &
LOAD_WRITER_PID=$!
load_deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
    if ! kill -0 "$STARTED_PROMOTED_PID" 2>/dev/null; then
        tail -n 60 "$PROMOTED_LOG" >&2 || true
        die "pgrust standby exited during bounded load warm-up"
    fi
    old_load_rows=$(old_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"load\"" 2>/dev/null || echo 0)
    promoted_load_rows=$(promoted_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"load\"" 2>/dev/null || echo 0)
    if [ "${old_load_rows:-0}" -ge "$LOAD_BATCH" ] && [ "${promoted_load_rows:-0}" -ge "$LOAD_BATCH" ]; then
        break
    fi
    if [ "$(date +%s)" -ge "$load_deadline" ]; then
        printf '%s: error: bounded write load did not replicate enough rows within %ss (old=%s promoted=%s); log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" "${old_load_rows:-?}" "${promoted_load_rows:-?}" >&2
        tail -n 60 "$PROMOTED_LOG" >&2 || true
        die "bounded write load warm-up timeout"
    fi
    sleep 0.1
done
record_step "bounded_load_started" "PASS" "old primary background insert loop active (batch=$LOAD_BATCH rows); observed old_rows=$old_load_rows promoted_rows=$promoted_load_rows before promotion" "$(( $(date +%s) - t0 ))"

if [ "$INJECT_REPLICATION_GAP" -eq 1 ]; then
    t0=$(date +%s)
    cp "$OLD_DATA/pg_hba.conf" "$RUN_DIR/pg_hba.conf.pre-gap" || die "cannot back up old-primary pg_hba.conf"
    {
        printf 'host replication all 127.0.0.1/32 reject\n'
        cat "$RUN_DIR/pg_hba.conf.pre-gap"
    } >"$OLD_DATA/pg_hba.conf" || die "cannot install temporary replication-reject pg_hba rule on old primary"
    if ! old_psql -q -c "SELECT pg_reload_conf();" >"$RUN_DIR/pg-hba-reload.log" 2>&1; then
        cat "$RUN_DIR/pg-hba-reload.log" >&2 || true
        die "failed to reload old-primary pg_hba.conf for replication gap"
    fi
    sleep 0.2
    KILLED_WALSENDERS=$(old_psql -At -c "SELECT count(*) FROM (SELECT pg_terminate_backend(pid) FROM pg_stat_replication WHERE application_name = 'pgrust_sb_replica') AS q" 2>&1) || die "cannot terminate pgrust standby walsender to inject replication gap: $KILLED_WALSENDERS"
    KILLED_WALSENDERS=$(printf '%s' "$KILLED_WALSENDERS" | tr -d '\n')
    if [ "${KILLED_WALSENDERS:-0}" -lt 1 ]; then
        warn "could not find active pgrust standby walsender to inject replication gap (count='${KILLED_WALSENDERS:-0}')"
    else
        gap_wait=0
        while [ "$gap_wait" -lt 50 ]; do
            active_walsenders=$(old_psql -At -c "SELECT count(*) FROM pg_stat_replication WHERE application_name = 'pgrust_sb_replica'" 2>/dev/null | tr -d '\n' || echo 0)
            if [ "${active_walsenders:-0}" = "0" ]; then
                break
            fi
            sleep 0.1
            gap_wait=$((gap_wait + 1))
        done
        if ! old_psql -q -c "INSERT INTO \"$SCHEMA\".\"load\" (note) SELECT 'rpo-gap' FROM generate_series(1, $LOAD_BATCH);" >"$RUN_DIR/rpo-gap-insert.log" 2>&1; then
            cat "$RUN_DIR/rpo-gap-insert.log" >&2 || true
            die "failed to commit replication-gap marker batch on old primary"
        fi
        active_after_gap=$(old_psql -At -c "SELECT count(*) FROM pg_stat_replication WHERE application_name = 'pgrust_sb_replica'" 2>/dev/null | tr -d '\n' || echo 0)
        REPLICATION_GAP_INJECTED=1
        REPLICATION_GAP_MARKER_ROWS=$LOAD_BATCH
        record_step "replication_gap_injected" "PASS" "EXPERIMENTAL simulated partition: added old-primary pg_hba reject for replication from 127.0.0.1, reloaded config, terminated $KILLED_WALSENDERS old-primary walsender(s) for pgrust_sb_replica, committed $LOAD_BATCH marker load rows before promotion; old primary remains running/writable; active_walsenders_after_gap=${active_after_gap:-?}" "$(( $(date +%s) - t0 ))"
    fi
fi

# Capture a consistent failover watermark on the old primary immediately
# before promotion. Rows committed at/below this watermark that are missing on
# the promoted node measure observed row-level RPO for this async drill.
WATERMARK_ROW=$(old_psql -At -F '|' -c "SELECT count(*), COALESCE(max(id), 0), pg_current_wal_lsn() FROM \"$SCHEMA\".\"load\"" 2>&1) || die "cannot capture old primary failover watermark: $WATERMARK_ROW"
RPO_OLD_ROWS_AT_WATERMARK=$(printf '%s' "$WATERMARK_ROW" | cut -d'|' -f1)
RPO_OLD_MAX_ID_AT_WATERMARK=$(printf '%s' "$WATERMARK_ROW" | cut -d'|' -f2)
OLD_LSN_BEFORE_PROMOTE=$(printf '%s' "$WATERMARK_ROW" | cut -d'|' -f3)
if [ -z "$RPO_OLD_ROWS_AT_WATERMARK" ] || [ -z "$RPO_OLD_MAX_ID_AT_WATERMARK" ] || [ -z "$OLD_LSN_BEFORE_PROMOTE" ]; then
    die "incomplete old primary watermark row: '$WATERMARK_ROW'"
fi
PROMOTED_REPLAY_LSN_BEFORE_PROMOTE=$(promoted_psql -At -c "SELECT pg_last_wal_replay_lsn()" 2>&1) || die "cannot read promoted replay LSN before promotion: $PROMOTED_REPLAY_LSN_BEFORE_PROMOTE"
PROMOTED_REPLAY_LSN_BEFORE_PROMOTE=$(printf '%s' "$PROMOTED_REPLAY_LSN_BEFORE_PROMOTE" | tr -d '\n')
RPO_LAG_BYTES_AT_PROMOTE=$(old_psql -At -c "SELECT pg_wal_lsn_diff('$OLD_LSN_BEFORE_PROMOTE'::pg_lsn, '$PROMOTED_REPLAY_LSN_BEFORE_PROMOTE'::pg_lsn)" 2>/dev/null || true)
RPO_LAG_BYTES_AT_PROMOTE=$(printf '%s' "$RPO_LAG_BYTES_AT_PROMOTE" | tr -d '\n')

# --- 3. Promote pgrust standby while old primary is still running/writable ----

info "promoting pgrust standby while old native primary remains running/writable (unfenced)"
promote_start_ms=$(now_ms)
PROMOTE_OUT=$(promoted_psql -At -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1) || die "pg_promote() call failed on pgrust standby: $PROMOTE_OUT"
RTO_PROMOTE_CALL_MS=$(( $(now_ms) - promote_start_ms ))
PROMOTED="false"
promote_deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
    IN_REC=$(promoted_psql -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
    if [ "$IN_REC" = "f" ] || [ "$IN_REC" = "false" ]; then
        PROMOTED="true"
        break
    fi
    if ! kill -0 "$STARTED_PROMOTED_PID" 2>/dev/null; then
        tail -n 60 "$PROMOTED_LOG" >&2 || true
        die "pgrust standby exited while promoting"
    fi
    if [ "$(date +%s)" -ge "$promote_deadline" ]; then
        printf '%s: error: pgrust standby did not leave recovery within %ss after pg_promote() (result=%s); log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" "$PROMOTE_OUT" >&2
        tail -n 60 "$PROMOTED_LOG" >&2 || true
        die "pgrust standby did not promote within timeout"
    fi
    sleep 0.25
done
if [ "$PROMOTED" != "true" ]; then
    die "pgrust standby failed to promote"
fi
PROMOTION_PERFORMED=1
RTO_PROMOTE_COMPLETE_MS=$(( $(now_ms) - promote_start_ms ))

PROBE_WRITE_OUT=$(promoted_psql -At -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (2001, 'new-primary-post-promote', 2001)" 2>&1) || die "promoted pgrust node did not accept post-promote write: $PROBE_WRITE_OUT"
PROBE_ROW=$(promoted_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\" WHERE id = 2001" 2>&1) || die "cannot verify promoted probe row: $PROBE_ROW"
if [ "$PROBE_ROW" != "1" ]; then
    die "promoted probe write id=2001 not found (count=$PROBE_ROW)"
fi
RTO_WRITE_PROBE_MS=$(( $(now_ms) - promote_start_ms ))
PROMOTED_POST_PROMOTE_CHECKSUM=$(table_checksum_promoted) || die "cannot compute promoted checksum"
PROMOTED_TARGET_LSN=$(promoted_psql -At -c "SELECT pg_current_wal_lsn()" 2>&1) || die "cannot read promoted current WAL LSN: $PROMOTED_TARGET_LSN"
info "pgrust promotion completed: pg_is_in_recovery()=false; promote_call=${RTO_PROMOTE_COMPLETE_MS}ms write_probe=${RTO_WRITE_PROBE_MS}ms"
record_step "promote_experimental" "PASS" "EXPERIMENTAL pgrust pg_promote(true, $TIMEOUT)=$PROMOTE_OUT while old native primary still running; pg_is_in_recovery=false; probe INSERT id=2001 accepted; NOT production failover evidence" "$(( RTO_WRITE_PROBE_MS / 1000 ))"

# Stop the bounded load writer now that promotion/failover RTO is complete.
if [ -n "$LOAD_WRITER_PID" ]; then
    : >"$LOAD_STOP_FILE" 2>/dev/null || true
    wait "$LOAD_WRITER_PID" 2>/dev/null || true
    LOAD_WRITER_PID=""
fi
LOAD_ROWS_TOTAL=$(old_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"load\"" 2>/dev/null | tr -d '\n' || true)
RPO_PROMOTED_ROWS_AT_WATERMARK=$(promoted_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"load\" WHERE id <= $RPO_OLD_MAX_ID_AT_WATERMARK" 2>&1) || die "cannot count promoted load rows at watermark: $RPO_PROMOTED_ROWS_AT_WATERMARK"
if [ "$RPO_PROMOTED_ROWS_AT_WATERMARK" -gt "$RPO_OLD_ROWS_AT_WATERMARK" ]; then
    RPO_PROMOTED_ROWS_AT_WATERMARK=$RPO_OLD_ROWS_AT_WATERMARK
fi
RPO_ROWS_LOST=$(( RPO_OLD_ROWS_AT_WATERMARK - RPO_PROMOTED_ROWS_AT_WATERMARK ))
if [ "$RPO_ROWS_LOST" -lt 0 ]; then
    RPO_ROWS_LOST=0
fi
record_step "rpo_rto_bounded_load" "OBSERVED" "bounded load batch=$LOAD_BATCH; old rows at watermark=$RPO_OLD_ROWS_AT_WATERMARK (max id=$RPO_OLD_MAX_ID_AT_WATERMARK); promoted rows <= watermark=$RPO_PROMOTED_ROWS_AT_WATERMARK; rows_lost_observed=$RPO_ROWS_LOST; old_lsn_before_promote=$OLD_LSN_BEFORE_PROMOTE promoted_replay_lsn_before_promote=$PROMOTED_REPLAY_LSN_BEFORE_PROMOTE lag_bytes_at_promote=${RPO_LAG_BYTES_AT_PROMOTE:-?}; RTO promote_call=${RTO_PROMOTE_COMPLETE_MS}ms write_probe=${RTO_WRITE_PROBE_MS}ms" "$(( RTO_WRITE_PROBE_MS / 1000 ))"

# --- 4. Split-brain / fencing behavior on still-running old primary ----------

t0=$(date +%s)
OLD_POST_WRITE_OUT=$(old_psql -At -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (1001, 'old-primary-diverged', 1001)" 2>&1) && OLD_POST_WRITE_RC=0 || OLD_POST_WRITE_RC=$?
if [ "$OLD_POST_WRITE_RC" -eq 0 ]; then
    OLD_PRIMARY_WRITABLE_AFTER_PROMOTE=1
    OLD_PRIMARY_WRITE_ERROR=""
else
    OLD_PRIMARY_WRITABLE_AFTER_PROMOTE=0
    OLD_PRIMARY_WRITE_ERROR=$(printf '%s' "$OLD_POST_WRITE_OUT" | tr '\n' ' ')
fi
# No fencing/quorum mechanism is configured or implemented by this harness or
# pgrust; record that explicitly rather than claiming a fencing guarantee.
AUTOMATIC_FENCING=0
AUTOMATIC_SPLIT_BRAIN_RESOLUTION=0
OLD_TIMELINE_AFTER=$(old_psql -At -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null | tr 'a-f' 'A-F' || true)
PROMOTED_TIMELINE_HEX=$(promoted_psql -At -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>&1) || die "cannot read promoted timeline: $PROMOTED_TIMELINE_HEX"
PROMOTED_TIMELINE_HEX=$(printf '%s' "$PROMOTED_TIMELINE_HEX" | tr 'a-f' 'A-F')
TIMELINE_EXPECTED_HEX=$(printf '%08X' $((16#$OLD_TIMELINE_HEX + 1)) 2>/dev/null || true)
if [ -z "$PROMOTED_TIMELINE_HEX" ] || [ "$PROMOTED_TIMELINE_HEX" = "$OLD_TIMELINE_HEX" ]; then
    record_step "timeline_bump" "FAIL" "old primary timeline=$OLD_TIMELINE_HEX promoted timeline='${PROMOTED_TIMELINE_HEX:-?}' (timeline did not advance)" "$(( $(date +%s) - t0 ))"
    die "promoted pgrust node did not advance to a new timeline"
fi
if [ -n "$TIMELINE_EXPECTED_HEX" ] && [ "$PROMOTED_TIMELINE_HEX" != "$TIMELINE_EXPECTED_HEX" ]; then
    die "promoted pgrust timeline mismatch: expected $TIMELINE_EXPECTED_HEX got $PROMOTED_TIMELINE_HEX"
fi
if [ -f "$PROMOTED_DATA/pg_wal/${PROMOTED_TIMELINE_HEX}.history" ]; then
    TIMELINE_HISTORY_PRESENT=1
fi
if [ "$OLD_TIMELINE_AFTER" != "$OLD_TIMELINE_HEX" ]; then
    die "old primary timeline changed unexpectedly from $OLD_TIMELINE_HEX to ${OLD_TIMELINE_AFTER:-?}"
fi
record_step "timeline_divergence" "PASS" "old primary remains on timeline=$OLD_TIMELINE_AFTER; promoted pgrust advanced to timeline=$PROMOTED_TIMELINE_HEX; promoted timeline history file present=$TIMELINE_HISTORY_PRESENT (old primary has no new-timeline history)" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
OLD_CHECKSUM_AFTER_DIVERGENCE=$(table_checksum_old) || die "cannot compute old primary checksum after divergence"
PROMOTED_CHECKSUM_AFTER_DIVERGENCE=$(table_checksum_promoted) || die "cannot compute promoted checksum after divergence"
PROMOTED_HAS_OLD_ROW=$(promoted_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\" WHERE id = 1001" 2>/dev/null | tr -d '\n' || echo 0)
OLD_HAS_NEW_ROW=$(old_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\" WHERE id = 2001" 2>/dev/null | tr -d '\n' || echo 0)
if [ "$OLD_PRIMARY_WRITABLE_AFTER_PROMOTE" -eq 1 ]; then
    if [ "$PROMOTED_HAS_OLD_ROW" = "0" ] && [ "$OLD_HAS_NEW_ROW" = "0" ] && [ "$OLD_CHECKSUM_AFTER_DIVERGENCE" != "$PROMOTED_CHECKSUM_AFTER_DIVERGENCE" ]; then
        DIVERGENCE_DETECTED=1
    fi
    record_step "split_brain_unfenced" "OBSERVED" "old primary accepted write id=1001 after promotion (no automatic fencing/split-brain resolution); old_timeline=$OLD_TIMELINE_AFTER promoted_timeline=$PROMOTED_TIMELINE_HEX; old has new row 2001=$OLD_HAS_NEW_ROW; promoted has old row 1001=$PROMOTED_HAS_OLD_ROW; checksums old=$OLD_CHECKSUM_AFTER_DIVERGENCE promoted=$PROMOTED_CHECKSUM_AFTER_DIVERGENCE divergence=$DIVERGENCE_DETECTED" "$(( $(date +%s) - t0 ))"
else
    record_step "split_brain_unfenced" "OBSERVED" "old primary rejected write after promotion (unexpected without fencing): $OLD_PRIMARY_WRITE_ERROR; old_timeline=$OLD_TIMELINE_AFTER promoted_timeline=$PROMOTED_TIMELINE_HEX" "$(( $(date +%s) - t0 ))"
fi

# --- 5. Old-primary naive rejoin attempt (expect timeline divergence) ---------

t0=$(date +%s)
info "stopping old primary for naive rejoin attempt"
stop_process "$STARTED_OLD_PID"
STARTED_OLD_PID=""
: >"$OLD_DATA/standby.signal" || die "failed to create standby.signal for old-primary rejoin attempt"
REJOIN_TIMEOUT=$TIMEOUT
if [ "$REJOIN_TIMEOUT" -gt 20 ]; then
    REJOIN_TIMEOUT=20
fi
"$PG_POSTGRES" -D "$OLD_DATA" -k "$SOCKET_DIR" -p "$OLD_PRIMARY_PORT" \
    -c listen_addresses=127.0.0.1 \
    -c hot_standby=on \
    -c "primary_conninfo=host=127.0.0.1 port=$PROMOTED_PORT user=postgres application_name=old_primary_rejoin_probe connect_timeout=5" \
    >>"$REJOIN_LOG" 2>&1 &
STARTED_REJOIN_PID=$!
NAIVE_REJOIN_ATTEMPTED=1
rejoin_deadline=$(( $(date +%s) + REJOIN_TIMEOUT ))
rejoin_result="timeout"
while :; do
    if ! kill -0 "$STARTED_REJOIN_PID" 2>/dev/null; then
        rejoin_result="exited"
        break
    fi
    rejoin_in_rec=$(psql_cmd "127.0.0.1" "$OLD_PRIMARY_PORT" "postgres" "postgres" "" -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
    if [ "$rejoin_in_rec" = "t" ] || [ "$rejoin_in_rec" = "true" ]; then
        rejoin_has_new=$(psql_cmd "127.0.0.1" "$OLD_PRIMARY_PORT" "postgres" "postgres" "" -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\" WHERE id = 2001" 2>/dev/null || true)
        if [ "$rejoin_has_new" = "1" ]; then
            rejoin_result="caught_up"
            break
        fi
    fi
    if [ "$(date +%s)" -ge "$rejoin_deadline" ]; then
        rejoin_result="timeout"
        break
    fi
    sleep 0.25
done
if [ "$rejoin_result" = "caught_up" ]; then
    NAIVE_REJOIN_SUCCEEDED=1
    NAIVE_REJOIN_REASON="old primary unexpectedly caught up as standby without rewind/rebuild"
else
    NAIVE_REJOIN_SUCCEEDED=0
    NAIVE_REJOIN_REASON=$(grep -E "FATAL:|ERROR:|DETAIL:|waiting for WAL|new timeline|restarted WAL" "$REJOIN_LOG" 2>/dev/null | tail -n 5 | tr '\n' ' ' || true)
    if [ -z "$NAIVE_REJOIN_REASON" ]; then
        NAIVE_REJOIN_REASON="naive rejoin did not catch up within ${REJOIN_TIMEOUT}s (result=$rejoin_result)"
    fi
fi
stop_process "$STARTED_REJOIN_PID"
STARTED_REJOIN_PID=""
NAIVE_REJOIN_REASON=$(printf '%s' "$NAIVE_REJOIN_REASON" | cut -c1-500)
if [ "$NAIVE_REJOIN_SUCCEEDED" -eq 1 ]; then
    record_step "old_primary_naive_rejoin" "OBSERVED" "naive rejoin unexpectedly succeeded: $NAIVE_REJOIN_REASON" "$(( $(date +%s) - t0 ))"
else
    record_step "old_primary_naive_rejoin" "PASS" "naive rejoin of diverged old primary as standby pointed at promoted timeline $PROMOTED_TIMELINE_HEX failed as expected (rewind/rebuild required): $NAIVE_REJOIN_REASON" "$(( $(date +%s) - t0 ))"
fi

# --- 6. Rebuild fresh native PG18 standby from promoted pgrust node ----------

t0=$(date +%s)
info "rebuilding fresh native PG18 standby via pg_basebackup from promoted pgrust node (timeline $PROMOTED_TIMELINE_HEX)"
REBUILD_BASEBACKUP_LOG="$RUN_DIR/basebackup-from-promoted.log"
if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PROMOTED_PORT" -U postgres -D "$REBUILT_DATA" -X stream -c fast -w >"$REBUILD_BASEBACKUP_LOG" 2>&1; then
    tail -n 60 "$REBUILD_BASEBACKUP_LOG" >&2 || true
    record_step "rebuild_basebackup" "FAIL" "official pg_basebackup from promoted pgrust node failed; see log" "$(( $(date +%s) - t0 ))"
    die "pg_basebackup from promoted pgrust node failed"
fi
if ! "$PG_VERIFYBACKUP" "$REBUILT_DATA" >"$RUN_DIR/verifybackup-rebuilt.log" 2>&1; then
    tail -n 60 "$RUN_DIR/verifybackup-rebuilt.log" >&2 || true
    record_step "rebuild_basebackup" "FAIL" "pg_verifybackup failed on rebuilt standby basebackup" "$(( $(date +%s) - t0 ))"
    die "pg_verifybackup failed on rebuilt standby basebackup"
fi
record_step "rebuild_basebackup" "PASS" "official PG18 pg_basebackup + pg_verifybackup from promoted pgrust node (new timeline $PROMOTED_TIMELINE_HEX); old primary rebuilt as fresh native standby" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
: >"$REBUILT_DATA/standby.signal" || die "failed to create standby.signal in rebuilt data dir"
PROMOTED_MAX_WORKER_PROCESSES=$(promoted_psql -At -c "SHOW max_worker_processes" 2>&1) || die "cannot read promoted max_worker_processes: $PROMOTED_MAX_WORKER_PROCESSES"
PROMOTED_MAX_WORKER_PROCESSES=$(printf '%s' "$PROMOTED_MAX_WORKER_PROCESSES" | tr -d '\n')
case "$PROMOTED_MAX_WORKER_PROCESSES" in
    ''|*[!0-9]*) die "unexpected promoted max_worker_processes value '$PROMOTED_MAX_WORKER_PROCESSES'" ;;
esac
# pgrust defaults max_worker_processes=16 while native PG18 defaults to 8;
# a native standby rebuilt from a pgrust primary must match the primary's
# shared-memory/control-file parameter or recovery refuses to start.
(
    exec "$PG_POSTGRES" -D "$REBUILT_DATA" -k "$SOCKET_DIR" -p "$REBUILT_PORT" \
        -c listen_addresses=127.0.0.1 \
        -c hot_standby=on \
        -c max_wal_senders=10 \
        -c max_replication_slots=10 \
        -c max_worker_processes="$PROMOTED_MAX_WORKER_PROCESSES" \
        -c "primary_conninfo=host=127.0.0.1 port=$PROMOTED_PORT user=postgres application_name=rebuilt_standby connect_timeout=10"
) >>"$REBUILT_LOG" 2>&1 &
STARTED_REBUILT_PID=$!
if ! wait_for_psql_ready "rebuilt" "127.0.0.1" "$REBUILT_PORT" "postgres" "postgres" "$STARTED_REBUILT_PID" "$REBUILT_LOG"; then
    die "rebuilt native standby failed to become ready"
fi
if ! wait_for_recovery_ready "rebuilt" rebuilt_psql "$STARTED_REBUILT_PID" "$REBUILT_LOG"; then
    die "rebuilt native standby did not enter recovery mode"
fi
if ! wait_checksum_match "rebuilt" rebuilt_psql "$PROMOTED_POST_PROMOTE_CHECKSUM" "$STARTED_REBUILT_PID" "$REBUILT_LOG"; then
    die "rebuilt native standby did not catch up to promoted node checksum"
fi
REBUILD_CHECKSUM=$(table_checksum_rebuilt) || die "cannot compute rebuilt checksum"
REBUILD_PERFORMED=1
REBUILD_CAUGHT_UP=1
record_step "rebuild_standby" "PASS" "fresh native PG18 standby streaming from promoted pgrust node on timeline $PROMOTED_TIMELINE_HEX; started with max_worker_processes=$PROMOTED_MAX_WORKER_PROCESSES to match promoted pgrust primary (pgrust default 16 vs native PG18 default 8); checksum=$REBUILD_CHECKSUM matches promoted $PROMOTED_POST_PROMOTE_CHECKSUM" "$(( $(date +%s) - t0 ))"
info "rebuilt native standby caught up: checksum=$REBUILD_CHECKSUM"

# --- 7. Cascading native standby (promoted pgrust -> rebuilt -> cascade) -----

t0=$(date +%s)
info "attempting cascading native PG18 standby streaming from rebuilt standby"
CASCADE_BASEBACKUP_LOG="$RUN_DIR/basebackup-cascade.log"
if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$REBUILT_PORT" -U postgres -D "$CASCADE_DATA" -X stream -c fast -w >"$CASCADE_BASEBACKUP_LOG" 2>&1; then
    tail -n 60 "$CASCADE_BASEBACKUP_LOG" >&2 || true
    record_step "cascading_standby" "FAIL" "pg_basebackup from rebuilt standby failed" "$(( $(date +%s) - t0 ))"
    die "pg_basebackup from rebuilt standby (cascade) failed"
fi
if ! "$PG_VERIFYBACKUP" "$CASCADE_DATA" >"$RUN_DIR/verifybackup-cascade.log" 2>&1; then
    tail -n 60 "$RUN_DIR/verifybackup-cascade.log" >&2 || true
    die "pg_verifybackup failed on cascading standby basebackup"
fi
: >"$CASCADE_DATA/standby.signal" || die "failed to create standby.signal in cascade data dir"
"$PG_POSTGRES" -D "$CASCADE_DATA" -k "$SOCKET_DIR" -p "$CASCADE_PORT" \
    -c listen_addresses=127.0.0.1 \
    -c hot_standby=on \
    -c max_worker_processes="$PROMOTED_MAX_WORKER_PROCESSES" \
    -c "primary_conninfo=host=127.0.0.1 port=$REBUILT_PORT user=postgres application_name=cascade_standby connect_timeout=10" \
    >>"$CASCADE_LOG" 2>&1 &
STARTED_CASCADE_PID=$!
if ! wait_for_psql_ready "cascade" "127.0.0.1" "$CASCADE_PORT" "postgres" "postgres" "$STARTED_CASCADE_PID" "$CASCADE_LOG"; then
    die "cascading native standby failed to become ready"
fi
if ! wait_for_recovery_ready "cascade" cascade_psql "$STARTED_CASCADE_PID" "$CASCADE_LOG"; then
    die "cascading native standby did not enter recovery mode"
fi
if ! wait_checksum_match "cascade" cascade_psql "$PROMOTED_POST_PROMOTE_CHECKSUM" "$STARTED_CASCADE_PID" "$CASCADE_LOG"; then
    die "cascading native standby did not catch up to initial promoted checksum"
fi
CASCADE_PERFORMED=1
# New write on promoted pgrust node must flow through rebuilt standby to cascade.
if ! promoted_psql -q -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (2002, 'cascade-probe', 2002);" >"$RUN_DIR/cascade-probe-write.log" 2>&1; then
    cat "$RUN_DIR/cascade-probe-write.log" >&2 || true
    die "promoted node rejected cascade probe write"
fi
PROMOTED_CASCADE_CHECKSUM=$(table_checksum_promoted) || die "cannot compute promoted checksum after cascade probe"
if ! wait_checksum_match "rebuilt after cascade probe" rebuilt_psql "$PROMOTED_CASCADE_CHECKSUM" "$STARTED_REBUILT_PID" "$REBUILT_LOG"; then
    die "rebuilt standby did not apply cascade probe write"
fi
if ! wait_checksum_match "cascade after probe" cascade_psql "$PROMOTED_CASCADE_CHECKSUM" "$STARTED_CASCADE_PID" "$CASCADE_LOG"; then
    die "cascading standby did not apply cascade probe write"
fi
CASCADE_CHECKSUM=$(table_checksum_cascade) || die "cannot compute cascade checksum"
CASCADE_CAUGHT_UP=1
record_step "cascading_standby" "PASS" "promoted pgrust -> rebuilt native standby (port $REBUILT_PORT) -> cascading native standby (port $CASCADE_PORT); both applied promoted write id=2002; checksum=$CASCADE_CHECKSUM matches promoted $PROMOTED_CASCADE_CHECKSUM" "$(( $(date +%s) - t0 ))"
info "cascading standby caught up: checksum=$CASCADE_CHECKSUM"

FINAL_STATUS="PASS"
FINAL_EXIT=0
info "HA split-brain/fencing characterization PASS (EXPERIMENTAL; unfenced split-brain observed as expected; NOT production failover evidence)"
exit 0
