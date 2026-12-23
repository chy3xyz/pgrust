#!/usr/bin/env bash
# walgen_lifecycle_drill.sh — disposable WALGEN lifecycle, hot-standby, failover
# and recovery-negative drill for pgrust pgrcolumnar tables.
#
# Scope (all instances disposable, trust auth on 127.0.0.1, private paths and
# non-default ports; nothing on an existing cluster is touched):
#   1. Create multiple pgrcolumnar tables and publish generations with
#      pgrc_flush / pgrc_compact; verify WALGEN content matches CURRENT and
#      the TABLE_DIR_GEN generation chain.
#   2. DDL lifecycle: ALTER TABLE ADD COLUMN (fastadd metadata publish),
#      DROP COLUMN, RENAME COLUMN, insert/publish after each.
#   3. TRUNCATE relfilenumber change: old directory removed, new directory
#      stamped and reloadable; rows repopulated.
#   4. Relation rewrite/relfilenumber change: ALTER COLUMN TYPE rewrite and
#      VACUUM FULL generation renumber/freeze; WALGEN remains current.
#   5. Reclaim/generation loop: repeated insert/flush/compact and DELETE+
#      compact, asserting WALGEN stays aligned with effective CURRENT and the
#      base entry, then DROP TABLE directory removal.
#   6. Catalog reload on clean restart; crash (SIGQUIT) publish recovery with
#      the table's WALGEN removed before restart, rebuilt by
#      XLOG_SMGR_TABLE_DIR_GEN redo (this is crash recovery, NOT an fsync/
#      power-loss fault injection test).
#   7. Archive WAL and verify Storage TABLE_DIR_GEN records via pg_waldump
#      against the live table directories and WALGEN entries.
#   8. Official PG18 pg_basebackup + pg_verifybackup of the multi-table
#      primary, then a pgrust hot standby streaming WALGEN updates: multi-table
#      checksum in-sync, post-basebackup DDL/TRUNCATE/rewrite/drop/compact,
#      WALGEN files on the standby, read-only enforcement.
#   9. Pause replay + resume, then pause + kill -9 the standby while a
#      generation is un-replayed, restart and catch up.
#  10. Negative WALGEN cases on the standby: corrupt/truncated, removed,
#      stale (older than effective), and committed generation above effective
#      (missing_generation); each must fail typed on query while another table
#      still loads, and must recover after restoring WALGEN + restart.
#  11. Promotion (gated by default; --experimental-pgrust-promote required):
#      stop primary, pg_promote() the caught-up standby, verify data/checksums,
#      timeline bump and WALGEN, write/flush a post-promote row and new table,
#      and verify WALGEN persists across a clean restart.
#
# Safety / scope:
#   - Disposable clusters live under a fresh temp run directory removed on
#     exit unless --keep. Evidence logs (--evidence-dir) are kept.
#   - pgrust promotion/failover is experimental and NOT production evidence;
#     native PostgreSQL 18 remains the source of truth. Without
#     --experimental-pgrust-promote the drill stops after streaming/negative
#     verification and exits 3 (GATED); --no-promote exits 0 there.
#   - Not tested here: fsync/EIO/ENOSPC/power-loss injection, multi-node
#     network partition/fencing, automatic failover/quorum, scale soak,
#     x86_64/release builds, or scheduled CI wiring.
#
# Options:
#   --artifact-dir DIR       pgrust artifact dir (postgres, initdb, pg_waldump,
#                            psql, share/) (or ARTIFACT_DIR/ART; default /art).
#   --pg-bin DIR             Official PostgreSQL 18 bin dir with psql,
#                            pg_basebackup, pg_verifybackup (or PG_BIN; default
#                            /usr/lib/postgresql/18/bin, else dirname of psql).
#   --work-dir DIR           Existing writable parent dir for the disposable
#                            run directory (or WALGEN_WORK_DIR; default TMPDIR
#                            or /tmp).
#   --evidence-dir DIR       Keep logs/WALGEN snapshots/summary here (created
#                            at runtime; not created by --check).
#   --primary-port PORT      Disposable primary port (default 55481; 5432
#                            refused). Standby is always primary+1 unless
#                            --standby-port is given.
#   --standby-port PORT      Disposable standby port (default primary+1).
#   --iterations N           Reclaim/generation loop rounds (default 4, 1..20).
#   --timeout SEC            Readiness/catch-up/promote timeout (default 90).
#   --no-promote             Skip promotion and exit 0 after streaming and
#                            negative checks.
#   --experimental-pgrust-promote
#                            Explicit disposable-only acknowledgement to run
#                            pg_promote() and post-promote WALGEN checks.
#   --keep                   Keep the disposable run directory on exit.
#   --check, --dry-run       Validate options, tools, versions, ports and work
#                            dir; print the plan; start no server and write
#                            nothing.
#   -h, --help               Show this help.
#
# Exit codes: 0 PASS (or --check/--no-promote), 1 runtime/validation failure,
#             2 usage error, 3 promotion GATED (default pgrust behavior).
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

ARTIFACT_DIR=${ARTIFACT_DIR:-${ART:-/art}}
PG_BIN=${PG_BIN:-}
WORK_DIR=${WALGEN_WORK_DIR:-${TMPDIR:-/tmp}}
EVIDENCE_DIR=${WALGEN_EVIDENCE_DIR:-}
PRIMARY_PORT=${WALGEN_PRIMARY_PORT:-55481}
STANDBY_PORT=${WALGEN_STANDBY_PORT:-}
ITERATIONS=${WALGEN_ITERATIONS:-4}
TIMEOUT=${WALGEN_TIMEOUT:-90}
KEEP=0
NO_PROMOTE=0
EXPERIMENTAL_PGRUST_PROMOTE=0
CHECK_ONLY=0

PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_WALDUMP=""
PGRUST_VERSION=""
PG_TOOLS_VERSION=""

RUN_DIR=""
EVID=""
SRC_DATA=""
SRC_SOCK=""
STANDBY_DATA=""
STANDBY_SOCK=""
ARCHIVE=""
SRC_LOG=""
STBY_LOG=""
SRC_PID=""
STBY_PID=""

ACTIVE_TABLES=(events metrics ddl_t rewrite_t)

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
}

usage() {
    cat <<'EOF'
Usage: walgen_lifecycle_drill.sh [options]

Disposable pgrust WALGEN lifecycle + streaming hot-standby + failover drill:
multi-table publish/flush/compact; ALTER ADD/DROP/RENAME COLUMN; TRUNCATE;
ALTER TYPE rewrite + VACUUM FULL renumber; reclaim loop + DROP; clean/crash
restart; archived TABLE_DIR_GEN pg_waldump checks; official PG18
pg_basebackup + pg_verifybackup + pgrust hot standby streaming; pause/kill/
restart; corrupt/removed/stale/missing-generation WALGEN negatives; gated
promotion + post-promote WALGEN write/restart.

Options:
  --artifact-dir DIR       pgrust artifact dir (postgres, initdb, pg_waldump,
                           psql, share/) (or ARTIFACT_DIR/ART; default /art).
  --pg-bin DIR             Official PostgreSQL 18 bin dir with psql,
                           pg_basebackup, pg_verifybackup (or PG_BIN; default
                           /usr/lib/postgresql/18/bin, else dirname of psql).
  --work-dir DIR           Existing writable parent dir for the disposable
                           run directory (or WALGEN_WORK_DIR; default TMPDIR
                           or /tmp).
  --evidence-dir DIR       Keep logs/WALGEN snapshots/summary here (created
                           at runtime; not created by --check).
  --primary-port PORT      Disposable primary port (default 55481; 5432
                           refused). Standby defaults to primary+1.
  --standby-port PORT      Disposable standby port (default primary+1).
  --iterations N           Reclaim/generation loop rounds (default 4, 1..20).
  --timeout SEC            Readiness/catch-up/promote timeout (default 90).
  --no-promote             Skip promotion; exit 0 after streaming/negatives.
  --experimental-pgrust-promote
                           Explicit disposable-only acknowledgement to run
                           pg_promote() and post-promote WALGEN checks.
  --keep                   Keep the disposable run directory on exit.
  --check, --dry-run       Validate options/tools/versions/ports/work dir and
                           print the plan; start no server, write nothing.
  -h, --help               Show this help.

Scenarios:
  setup-multitable  ddl  truncate-relfilenumber  rewrite-rename  reclaim-drop
  clean-restart  crash-walgen-redo  pg-waldump-table-dir-gen  basebackup-verify
  hot-standby-stream  standby-read-only  pause-resume  kill-restart
  walgen-negatives  promote-walgen  post-promote-write-restart

Exit codes: 0 PASS (or --check/--no-promote), 1 runtime/validation failure,
            2 usage error, 3 promotion GATED (default pgrust behavior).
EOF
}

validate_port() {
    local label=$1 port=$2
    case "$port" in
        ''|*[!0-9]*) usage_error "$label port '$port' must be an integer in 1024..65535" ;;
    esac
    if [ "$port" -eq 5432 ]; then
        usage_error "$label port 5432 is reserved/refused; use a non-default port"
    fi
    if [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
        usage_error "$label port '$port' must be an integer in 1024..65535"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --artifact-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            ARTIFACT_DIR=$2
            shift 2
            ;;
        --artifact-dir=*)
            ARTIFACT_DIR=${1#*=}
            shift
            ;;
        --pg-bin)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
            shift
            ;;
        --work-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
            shift
            ;;
        --evidence-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            EVIDENCE_DIR=$2
            shift 2
            ;;
        --evidence-dir=*)
            EVIDENCE_DIR=${1#*=}
            shift
            ;;
        --primary-port)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            PRIMARY_PORT=$2
            shift 2
            ;;
        --primary-port=*)
            PRIMARY_PORT=${1#*=}
            shift
            ;;
        --standby-port)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            STANDBY_PORT=$2
            shift 2
            ;;
        --standby-port=*)
            STANDBY_PORT=${1#*=}
            shift
            ;;
        --iterations)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            ITERATIONS=$2
            shift 2
            ;;
        --iterations=*)
            ITERATIONS=${1#*=}
            shift
            ;;
        --timeout)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --no-promote)
            NO_PROMOTE=1
            shift
            ;;
        --experimental-pgrust-promote)
            EXPERIMENTAL_PGRUST_PROMOTE=1
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --check|--dry-run)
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

if [ "$NO_PROMOTE" -eq 1 ] && [ "$EXPERIMENTAL_PGRUST_PROMOTE" -eq 1 ]; then
    usage_error "--no-promote and --experimental-pgrust-promote are mutually exclusive"
fi
case "$ITERATIONS" in
    ''|*[!0-9]*) usage_error "--iterations must be an integer between 1 and 20" ;;
esac
if [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 20 ]; then
    usage_error "--iterations must be between 1 and 20 (got $ITERATIONS)"
fi
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer number of seconds" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 3600 ]; then
    usage_error "--timeout must be between 1 and 3600 seconds (got $TIMEOUT)"
fi
validate_port primary "$PRIMARY_PORT"
if [ -z "$STANDBY_PORT" ]; then
    STANDBY_PORT=$((PRIMARY_PORT + 1))
fi
validate_port standby "$STANDBY_PORT"
if [ "$PRIMARY_PORT" = "$STANDBY_PORT" ]; then
    usage_error "primary and standby ports must be distinct (both $PRIMARY_PORT)"
fi
if [ "$STANDBY_PORT" -gt 65535 ]; then
    usage_error "standby port must be <= 65535 (got $STANDBY_PORT)"
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    die "work directory is missing or not writable: $WORK_DIR"
fi
if [ -n "$EVIDENCE_DIR" ]; then
    if [ -e "$EVIDENCE_DIR" ] && [ ! -d "$EVIDENCE_DIR" ]; then
        usage_error "--evidence-dir exists and is not a directory: $EVIDENCE_DIR"
    fi
    ev_parent=$(dirname "$EVIDENCE_DIR")
    if [ ! -d "$ev_parent" ] || [ ! -w "$ev_parent" ]; then
        die "evidence-dir parent is missing or not writable: $ev_parent"
    fi
fi

if [ -z "$PG_BIN" ]; then
    if [ -x /usr/lib/postgresql/18/bin/psql ]; then
        PG_BIN=/usr/lib/postgresql/18/bin
    elif command -v psql >/dev/null 2>&1; then
        PG_BIN=$(dirname "$(command -v psql)")
    else
        die "official PostgreSQL 18 tools not found (set --pg-bin/PG_BIN)"
    fi
fi

check_executable() {
    local label=$1 path=$2
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        die "missing or non-executable $label: $path"
    fi
}

verify_official_tool() {
    local label=$1 path=$2 version_line major
    check_executable "$label" "$path"
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for $label"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*)
            die "$label reports pgrust, not official PostgreSQL $REQUIRED_PG_MAJOR: $version_line"
            ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ] || [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$label must be official PostgreSQL $REQUIRED_PG_MAJOR (found: $version_line)"
    fi
    printf '%s\n' "$version_line"
}

PSQL="$PG_BIN/psql"
PG_BASEBACKUP="$PG_BIN/pg_basebackup"
PG_VERIFYBACKUP="$PG_BIN/pg_verifybackup"
PG_TOOLS_VERSION=$(verify_official_tool psql "$PSQL")
verify_official_tool pg_basebackup "$PG_BASEBACKUP" >/dev/null
verify_official_tool pg_verifybackup "$PG_VERIFYBACKUP" >/dev/null

PGRUST_POSTGRES="$ARTIFACT_DIR/postgres"
PGRUST_INITDB="$ARTIFACT_DIR/initdb"
PGRUST_WALDUMP="$ARTIFACT_DIR/pg_waldump"
check_executable "pgrust postgres" "$PGRUST_POSTGRES"
check_executable "pgrust initdb" "$PGRUST_INITDB"
check_executable "pgrust pg_waldump" "$PGRUST_WALDUMP"
if [ ! -f "$ARTIFACT_DIR/share/postgres.bki" ]; then
    die "pgrust share/postgres.bki missing under $ARTIFACT_DIR/share"
fi
if ! PGRUST_VERSION=$("$PGRUST_POSTGRES" --version 2>/dev/null); then
    die "cannot run '$PGRUST_POSTGRES --version'"
fi
case "$PGRUST_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "artifact postgres does not report pgrust: $PGRUST_VERSION" ;;
esac
if ! "$PGRUST_WALDUMP" --version >/dev/null 2>&1; then
    die "cannot run '$PGRUST_WALDUMP --version'"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "check OK"
    info "artifact_dir=$ARTIFACT_DIR pgrust=$PGRUST_VERSION"
    info "pg_bin=$PG_BIN pg_tools=$PG_TOOLS_VERSION"
    info "ports: primary=$PRIMARY_PORT standby=$STANDBY_PORT"
    info "work_dir=$WORK_DIR evidence_dir=${EVIDENCE_DIR:-<none>}"
    info "iterations=$ITERATIONS timeout=$TIMEOUT"
    if [ "$NO_PROMOTE" -eq 1 ]; then
        info "promotion: skipped (--no-promote)"
    elif [ "$EXPERIMENTAL_PGRUST_PROMOTE" -eq 1 ]; then
        info "promotion: would run pg_promote(true, $TIMEOUT) (experimental disposable pgrust promotion)"
    else
        info "promotion: GATED (requires --experimental-pgrust-promote; exit 3 after streaming/negatives)"
    fi
    info "scenarios: setup-multitable ddl truncate-relfilenumber rewrite-rename reclaim-drop clean-restart crash-walgen-redo pg-waldump-table-dir-gen basebackup-verify hot-standby-stream standby-read-only pause-resume kill-restart walgen-negatives promote-walgen post-promote-write-restart"
    exit 0
fi

# --- Live run setup ---------------------------------------------------------

export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share"
if [ -d "$ARTIFACT_DIR/share/timezone" ]; then
    export PGRUST_TZDIR="$ARTIFACT_DIR/share/timezone"
fi
export PATH="$ARTIFACT_DIR:$PG_BIN:$PATH"
ulimit -s 65520 2>/dev/null || true

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-walgen-lifecycle.XXXXXX") || die "cannot create run directory under $WORK_DIR"
if [ -n "$EVIDENCE_DIR" ]; then
    EVID=$EVIDENCE_DIR
    mkdir -p "$EVID" || die "cannot create evidence dir $EVID"
else
    EVID="$RUN_DIR/evidence"
    mkdir -p "$EVID"
fi
: > "$EVID/summary.txt"
SRC_DATA="$RUN_DIR/src"
SRC_SOCK="$RUN_DIR/src-sock"
STANDBY_DATA="$RUN_DIR/standby"
STANDBY_SOCK="$RUN_DIR/standby-sock"
ARCHIVE="$RUN_DIR/archive"
SRC_LOG="$EVID/source-server.log"
STBY_LOG="$EVID/standby-server.log"
mkdir -p "$SRC_SOCK" "$STANDBY_SOCK" "$ARCHIVE"
: > "$SRC_LOG"
: > "$STBY_LOG"

log() {
    printf 'WALGEN_DRILL: %s\n' "$*"
}

pass_step() {
    local name=$1 detail=$2 line
    line="PASS $name: $detail"
    printf 'WALGEN_DRILL: %s\n' "$line"
    printf '%s\n' "$line" >> "$EVID/summary.txt"
}

stop_pid() {
    local pid=$1 sig=${2:-TERM} i=0
    [ -n "$pid" ] || return 0
    if kill -0 "$pid" 2>/dev/null; then
        kill "-$sig" "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    fi
}

# shellcheck disable=SC2329
cleanup() {
    local rc=$?
    set +e
    stop_pid "${STBY_PID:-}" TERM
    stop_pid "${SRC_PID:-}" TERM
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "${KEEP:-0}" -eq 1 ]; then
            printf '%s: kept run directory: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

src_sql() {
    local db=$1
    shift
    "$PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$SRC_SOCK" -p "$PRIMARY_PORT" -U postgres -d "$db" "$@"
}

src_at() {
    local db=$1
    shift
    "$PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$SRC_SOCK" -p "$PRIMARY_PORT" -U postgres -d "$db" "$@"
}

stby_sql() {
    local db=$1
    shift
    "$PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$STANDBY_SOCK" -p "$STANDBY_PORT" -U postgres -d "$db" "$@"
}

stby_at() {
    local db=$1
    shift
    "$PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$STANDBY_SOCK" -p "$STANDBY_PORT" -U postgres -d "$db" "$@"
}

wait_ready() {
    local sock=$1 port=$2 pid=$3 logfile=$4 label=$5 deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if ! kill -0 "$pid" 2>/dev/null; then
            tail -n 80 "$logfile" >&2 || true
            die "$label exited before accepting connections"
        fi
        if [ "$("$PSQL" -X -A -t -w -h "$sock" -p "$port" -U postgres -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 100 "$logfile" >&2 || true
            die "$label not ready within ${TIMEOUT}s"
        fi
        sleep 0.2
    done
}

start_primary() {
    SRC_LOG="$EVID/source-server.log"
    "$PGRUST_POSTGRES" -D "$SRC_DATA" -k "$SRC_SOCK" -p "$PRIMARY_PORT" \
        -c "listen_addresses=127.0.0.1" -c "io_method=sync" -c "max_stack_depth=60000" \
        -c "shared_buffers=16MB" -c "wal_level=replica" -c "archive_mode=on" \
        -c "archive_command=cp %p '$ARCHIVE/%f'" -c "max_wal_senders=10" \
        -c "max_replication_slots=10" -c "hot_standby=on" -c "wal_keep_size=128MB" \
        >>"$SRC_LOG" 2>&1 &
    SRC_PID=$!
    wait_ready "$SRC_SOCK" "$PRIMARY_PORT" "$SRC_PID" "$SRC_LOG" primary
}

start_standby() {
    local logfile=$1
    STBY_LOG=$logfile
    "$PGRUST_POSTGRES" -D "$STANDBY_DATA" -c "io_method=sync" -c "max_stack_depth=60000" \
        >>"$logfile" 2>&1 &
    STBY_PID=$!
    wait_ready "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$logfile" standby
}

wait_recovery() {
    local expected=$1 label=$2 deadline value
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "${STBY_PID:-}" ] && ! kill -0 "$STBY_PID" 2>/dev/null; then
            tail -n 80 "$STBY_LOG" >&2 || true
            die "$label: standby exited while waiting for pg_is_in_recovery()=$expected"
        fi
        value=$(stby_at postgres -c "SELECT pg_is_in_recovery()" 2>/dev/null | tr -d '[:space:]' || true)
        if [ "$value" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 80 "$STBY_LOG" >&2 || true
            die "$label: pg_is_in_recovery() did not become $expected within ${TIMEOUT}s (last='$value')"
        fi
        sleep 0.2
    done
}

wait_lsn() {
    local target=$1 label=$2 deadline caught
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if ! kill -0 "$STBY_PID" 2>/dev/null; then
            tail -n 80 "$STBY_LOG" >&2 || true
            die "$label: standby exited while waiting for replay LSN $target"
        fi
        caught=$(stby_at postgres -c "SELECT pg_last_wal_replay_lsn() >= '$target'::pg_lsn" 2>/dev/null | tr -d '[:space:]' || true)
        if [ "$caught" = "t" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 80 "$STBY_LOG" >&2 || true
            die "$label: standby did not replay to $target within ${TIMEOUT}s (last='$caught')"
        fi
        sleep 0.2
    done
}

checksum() {
    local sock=$1 port=$2 table=$3
    "$PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U postgres -d walgen \
        -c "SELECT count(*)::text || ':' || coalesce(md5(string_agg(t::text, ',' ORDER BY t::text)), '') FROM $table AS t;" | tr -d '[:space:]'
}

write_checksums() {
    local sock=$1 port=$2 file=$3 t
    : > "$file"
    for t in "${ACTIVE_TABLES[@]}"; do
        printf '%s=%s\n' "$t" "$(checksum "$sock" "$port" "$t")" >> "$file"
    done
}

checksums_match_file() {
    local sock=$1 port=$2 file=$3 t exp act
    while IFS='=' read -r t exp; do
        [ -n "$t" ] || continue
        act=$(checksum "$sock" "$port" "$t" 2>/dev/null || true)
        if [ "$act" != "$exp" ]; then
            return 1
        fi
    done < "$file"
    return 0
}

wait_checksums() {
    local label=$1 sock=$2 port=$3 pid=$4 logfile=$5 file=$6 deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            tail -n 80 "$logfile" >&2 || true
            die "$label: server exited before checksum match"
        fi
        if checksums_match_file "$sock" "$port" "$file"; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 80 "$logfile" >&2 || true
            cat "$file" >&2 || true
            die "$label: table checksums did not match within ${TIMEOUT}s"
        fi
        sleep 0.25
    done
}

verify_checksums_now() {
    local sock=$1 port=$2 file=$3 label=$4
    if ! checksums_match_file "$sock" "$port" "$file"; then
        cat "$file" >&2 || true
        die "$label: table checksums differ"
    fi
}

relpath_of() {
    local sock=$1 port=$2 table=$3
    "$PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U postgres -d walgen \
        -c "SELECT pg_relation_filepath('$table');" | tr -d '[:space:]'
}

path_for_rel() {
    local root=$1 rel=$2
    printf '%s/%s/pgrc_%s\n' "$root" "$(dirname "$rel")" "${rel##*/}"
}

walgen_latest_gen() {
    awk 'NR>1 && NF==2 {g=$1} END {print g+0}' "$1/WALGEN"
}

walgen_latest_pub() {
    awk 'NR>1 && NF==2 {p=$2} END {print p+0}' "$1/WALGEN"
}

walgen_base_gen() {
    awk 'NR>1 && NF==2 {if (n==0) first=$1; n++} END {if (n==2) print first+0; else print 0}' "$1/WALGEN"
}

walgen_base_pub() {
    awk 'NR>1 && NF==2 {if (n==0) first=$2; n++} END {if (n==2) print first+0; else print 0}' "$1/WALGEN"
}

current_gen() {
    local dir=$1
    if [ -f "$dir/CURRENT" ]; then
        od -An -tu8 -N8 "$dir/CURRENT" | tr -d '[:space:]'
    else
        printf '0'
    fi
}

assert_walgen() {
    local dir=$1 label=$2 f magic n latest_gen latest_pub base_gen base_pub cur
    f="$dir/WALGEN"
    [ -f "$f" ] || die "$label: missing WALGEN at $f"
    magic=$(sed -n '1p' "$f")
    [ "$magic" = "pgrc-walgen 1" ] || die "$label: bad WALGEN magic '$magic' in $f"
    n=$(awk 'NR>1 && NF==2 {c++} END {print c+0}' "$f")
    if [ "$n" -lt 1 ] || [ "$n" -gt 2 ]; then
        die "$label: WALGEN has $n entries (expected 1 or 2) in $f"
    fi
    latest_gen=$(walgen_latest_gen "$dir")
    latest_pub=$(walgen_latest_pub "$dir")
    base_gen=$(walgen_base_gen "$dir")
    base_pub=$(walgen_base_pub "$dir")
    if [ "$latest_gen" -le 0 ] || [ "$latest_pub" -le 0 ]; then
        die "$label: WALGEN has non-positive latest generation/publisher in $f"
    fi
    if [ "$n" -eq 2 ]; then
        if [ "$base_gen" -le 0 ] || [ "$base_pub" -le 0 ] || [ "$base_gen" -ge "$latest_gen" ]; then
            die "$label: WALGEN invalid base entry in $f"
        fi
    else
        base_gen=0
        base_pub=0
    fi
    cur=$(current_gen "$dir")
    if [ "$cur" != "$latest_gen" ]; then
        die "$label: WALGEN latest generation $latest_gen != CURRENT generation $cur in $dir"
    fi
    [ -f "$dir/manifest-$latest_gen.pgrcm" ] || die "$label: manifest-$latest_gen.pgrcm missing in $dir"
    [ ! -e "$dir/WALGEN.tmp" ] || die "$label: stale WALGEN.tmp left in $dir"
}

assert_primary_walgen() {
    local table=$1 rel dir
    rel=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" "$table")
    dir=$(path_for_rel "$SRC_DATA" "$rel")
    assert_walgen "$dir" "primary/$table"
    printf '%s\n' "$dir"
}

assert_standby_walgen() {
    local table=$1 rel dir
    rel=$(relpath_of "$STANDBY_SOCK" "$STANDBY_PORT" "$table")
    dir=$(path_for_rel "$STANDBY_DATA" "$rel")
    assert_walgen "$dir" "standby/$table"
    printf '%s\n' "$dir"
}

switch_and_wait_archive() {
    local seg deadline
    seg=$(src_at postgres -c "SELECT pg_walfile_name(pg_current_wal_lsn());" | tr -d '[:space:]')
    src_sql postgres -c "SELECT pg_switch_wal();" >/dev/null
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ ! -f "$ARCHIVE/$seg" ]; do
        if ! kill -0 "$SRC_PID" 2>/dev/null; then
            die "primary exited while waiting for archive segment $seg"
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 80 "$SRC_LOG" >&2 || true
            die "archive did not receive segment $seg within ${TIMEOUT}s"
        fi
        sleep 0.1
    done
    printf '%s\n' "$seg"
}

log "artifact=$ARTIFACT_DIR pgrust='$PGRUST_VERSION' pg_tools='$PG_TOOLS_VERSION' ports=$PRIMARY_PORT/$STANDBY_PORT run_dir=$RUN_DIR"
printf 'artifact_dir=%s\npgrust_version=%s\npg_tools=%s\nprimary_port=%s\nstandby_port=%s\niterations=%s\ntimeout=%s\n' \
    "$ARTIFACT_DIR" "$PGRUST_VERSION" "$PG_TOOLS_VERSION" "$PRIMARY_PORT" "$STANDBY_PORT" "$ITERATIONS" "$TIMEOUT" > "$EVID/env.txt"

"$PGRUST_INITDB" -D "$SRC_DATA" --no-locale --encoding UTF8 -U postgres -A trust >"$EVID/initdb.log" 2>&1 \
    || { tail -n 80 "$EVID/initdb.log" >&2; die "initdb failed"; }
start_primary
pass_step "initdb-primary" "disposable pgrust cluster ready ($PGRUST_VERSION)"

src_sql postgres -c "CREATE DATABASE walgen;" >/dev/null
src_sql walgen -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
src_sql walgen -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
src_sql walgen -c "CREATE FUNCTION pgrc_compact(regclass,text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';" >/dev/null
src_sql walgen -c "CREATE TABLE events (id bigint, kind text, val bigint) USING pgrcolumnar;
CREATE TABLE metrics (id bigint, val bigint) USING pgrcolumnar;
CREATE TABLE ddl_t (id bigint, v text) USING pgrcolumnar;
CREATE TABLE rewrite_t (id bigint, v int) USING pgrcolumnar;
CREATE TABLE drop_me (id bigint, v text) USING pgrcolumnar;" >/dev/null

# --- Phase 1: multi-table publish, DDL, TRUNCATE, rewrite, reclaim ----------

src_sql walgen -c "INSERT INTO events VALUES (1,'a',10),(2,'b',20),(3,'c',30),(4,'d',40),(5,'e',50); SELECT pgrc_flush('events');
INSERT INTO events VALUES (6,'f',60); SELECT pgrc_flush('events'); SELECT pgrc_compact('events','concat');
INSERT INTO metrics VALUES (1,100),(2,200); SELECT pgrc_flush('metrics');
INSERT INTO ddl_t VALUES (1,'one'),(2,'two'); SELECT pgrc_flush('ddl_t');
INSERT INTO rewrite_t VALUES (1,7),(2,8),(3,9); SELECT pgrc_flush('rewrite_t');
INSERT INTO drop_me VALUES (1,'drop'); SELECT pgrc_flush('drop_me');" >/dev/null
for t in "${ACTIVE_TABLES[@]}"; do
    assert_primary_walgen "$t" >/dev/null
done
ACTIVE_TABLES+=(drop_me)
assert_primary_walgen drop_me >/dev/null
ACTIVE_TABLES=(events metrics ddl_t rewrite_t)
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(val) FROM events")" = "6:21:210" ] || die "events seed mismatch"
pass_step "setup-multitable" "5 tables published with WALGEN aligned to CURRENT (events=6:21:210, metrics=2, ddl_t=2, rewrite_t=3, drop_me=1)"

# DDL: ADD COLUMN fastadd publish, insert, DROP COLUMN, RENAME COLUMN.
DDL_DIR=$(assert_primary_walgen ddl_t)
GEN_BEFORE=$(walgen_latest_gen "$DDL_DIR")
src_sql walgen -c "ALTER TABLE ddl_t ADD COLUMN extra text;" >/dev/null
assert_primary_walgen ddl_t >/dev/null
GEN_AFTER=$(walgen_latest_gen "$DDL_DIR")
[ "$GEN_AFTER" -gt "$GEN_BEFORE" ] || die "ALTER ADD COLUMN did not publish a new stamped generation"
cp "$DDL_DIR/WALGEN" "$EVID/WALGEN-ddl-add.txt"
src_sql walgen -c "INSERT INTO ddl_t VALUES (3,'three','x'); SELECT pgrc_flush('ddl_t');" >/dev/null
[ "$(src_at walgen -c "SELECT count(*) FROM ddl_t WHERE extra='x'")" = "1" ] || die "ddl_t added-column row missing"
DDL_DIR=$(assert_primary_walgen ddl_t)
GEN_BEFORE=$(walgen_latest_gen "$DDL_DIR")
src_sql walgen -c "ALTER TABLE ddl_t DROP COLUMN extra;" >/dev/null
assert_primary_walgen ddl_t >/dev/null
GEN_AFTER=$(walgen_latest_gen "$DDL_DIR")
[ "$GEN_AFTER" -gt "$GEN_BEFORE" ] || die "ALTER DROP COLUMN did not publish a new stamped generation"
src_sql walgen -c "INSERT INTO ddl_t VALUES (4,'four'); SELECT pgrc_flush('ddl_t');" >/dev/null
src_sql walgen -c "ALTER TABLE ddl_t RENAME COLUMN v TO label;" >/dev/null
assert_primary_walgen ddl_t >/dev/null
src_sql walgen -c "INSERT INTO ddl_t VALUES (5,'five'); SELECT pgrc_flush('ddl_t');" >/dev/null
DDL_DIR=$(assert_primary_walgen ddl_t)
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id)||':'||count(*) FILTER (WHERE label='five') FROM ddl_t")" = "5:15:1" ] || die "ddl_t post-DDL rows mismatch"
cp "$DDL_DIR/WALGEN" "$EVID/WALGEN-ddl-final.txt"
pass_step "ddl" "ALTER ADD/DROP/RENAME COLUMN publish stamped generations; ddl_t=5:15 label='five' (WALGEN $(tr '\n' '|' < "$DDL_DIR/WALGEN"))"

# TRUNCATE: new relfilenumber/dir, old dir removed, new stamped dir reloadable.
METRICS_OLD_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" metrics)
METRICS_OLD_DIR=$(path_for_rel "$SRC_DATA" "$METRICS_OLD_REL")
src_sql walgen -c "TRUNCATE metrics;" >/dev/null
METRICS_NEW_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" metrics)
[ "$METRICS_OLD_REL" != "$METRICS_NEW_REL" ] || die "TRUNCATE did not change metrics relfilenumber ($METRICS_OLD_REL)"
[ ! -d "$METRICS_OLD_DIR" ] || die "TRUNCATE left old metrics directory $METRICS_OLD_DIR"
METRICS_DIR=$(path_for_rel "$SRC_DATA" "$METRICS_NEW_REL")
assert_walgen "$METRICS_DIR" "primary/metrics-truncated"
[ "$(src_at walgen -c "SELECT count(*) FROM metrics")" = "0" ] || die "metrics not empty after TRUNCATE"
src_sql walgen -c "INSERT INTO metrics VALUES (10,1000),(11,1100); SELECT pgrc_flush('metrics');" >/dev/null
assert_primary_walgen metrics >/dev/null
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(val) FROM metrics")" = "2:21:2100" ] || die "metrics rows after TRUNCATE repopulate mismatch"
METRICS_OLD_STREAM_REL=$METRICS_NEW_REL
pass_step "truncate-relfilenumber" "metrics $METRICS_OLD_REL -> $METRICS_NEW_REL; old dir removed; new WALGEN $(tr '\n' '|' < "$METRICS_DIR/WALGEN")"

# Relation rewrite: ALTER COLUMN TYPE (new relfilenumber) + VACUUM FULL renumber.
REWRITE_OLD_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" rewrite_t)
REWRITE_OLD_DIR=$(path_for_rel "$SRC_DATA" "$REWRITE_OLD_REL")
src_sql walgen -c "ALTER TABLE rewrite_t ALTER COLUMN v TYPE bigint;" >/dev/null
REWRITE_NEW_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" rewrite_t)
[ "$REWRITE_OLD_REL" != "$REWRITE_NEW_REL" ] || die "ALTER TYPE did not rewrite/change rewrite_t relfilenumber"
[ ! -d "$REWRITE_OLD_DIR" ] || die "ALTER TYPE left old rewrite_t directory $REWRITE_OLD_DIR"
REWRITE_DIR=$(path_for_rel "$SRC_DATA" "$REWRITE_NEW_REL")
assert_walgen "$REWRITE_DIR" "primary/rewrite_t-after-alter-type"
src_sql walgen -c "INSERT INTO rewrite_t VALUES (4,55); SELECT pgrc_flush('rewrite_t');" >/dev/null
assert_primary_walgen rewrite_t >/dev/null
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(v) FROM rewrite_t")" = "4:10:79" ] || die "rewrite_t rows after ALTER TYPE mismatch"
GEN_BEFORE=$(walgen_latest_gen "$REWRITE_DIR")
src_sql walgen -c "VACUUM FULL rewrite_t;" >/dev/null
assert_primary_walgen rewrite_t >/dev/null
GEN_AFTER=$(walgen_latest_gen "$REWRITE_DIR")
[ "$GEN_AFTER" -ge "$GEN_BEFORE" ] || die "VACUUM FULL regressed rewrite_t WALGEN generation"
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(v) FROM rewrite_t")" = "4:10:79" ] || die "rewrite_t rows after VACUUM FULL mismatch"
cp "$REWRITE_DIR/WALGEN" "$EVID/WALGEN-rewrite-vacuumfull.txt"
pass_step "rewrite-rename" "ALTER TYPE rewrite_t $REWRITE_OLD_REL -> $REWRITE_NEW_REL; VACUUM FULL gen $GEN_BEFORE -> $GEN_AFTER; WALGEN $(tr '\n' '|' < "$REWRITE_DIR/WALGEN")"

# Reclaim/generation loop: DELETE+compact, then repeated insert/flush/compact.
src_sql walgen -c "DELETE FROM events WHERE id=1; SELECT pgrc_compact('events','concat');" >/dev/null
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id) FROM events")" = "5:20" ] || die "events after DELETE+compact mismatch"
EVENTS_DIR=$(assert_primary_walgen events)
prev_gen=$(walgen_latest_gen "$EVENTS_DIR")
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    base_id=$((1000 + i * 10))
    src_sql walgen -c "INSERT INTO events SELECT $base_id + g, 'r$i', g FROM generate_series(1,4) g; SELECT pgrc_flush('events'); SELECT pgrc_compact('events','concat');" >/dev/null
    assert_primary_walgen events >/dev/null
    cur=$(walgen_latest_gen "$EVENTS_DIR")
    [ "$cur" -gt "$prev_gen" ] || die "events reclaim loop iteration $i did not advance WALGEN generation"
    prev_gen=$cur
    i=$((i + 1))
done
EXPECTED_EVENTS=$((5 + 4 * ITERATIONS))
[ "$(src_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS" ] || die "events count after reclaim loop mismatch"
cp "$EVENTS_DIR/WALGEN" "$EVID/WALGEN-events-reclaim-final.txt"
pass_step "reclaim-drop" "$ITERATIONS insert/flush/compact rounds; events=$EXPECTED_EVENTS WALGEN $(tr '\n' '|' < "$EVENTS_DIR/WALGEN"); base/latest generation aligned with CURRENT"

# DROP TABLE: directory removed.
DROP_ME_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" drop_me)
DROP_ME_DIR=$(path_for_rel "$SRC_DATA" "$DROP_ME_REL")
src_sql walgen -c "DROP TABLE drop_me;" >/dev/null
[ ! -d "$DROP_ME_DIR" ] || die "DROP TABLE left directory $DROP_ME_DIR"
[ "$(src_at walgen -c "SELECT count(*) FROM pg_class WHERE relname='drop_me'")" = "0" ] || die "DROP TABLE catalog row still present"
pass_step "drop-table" "drop_me directory $DROP_ME_REL removed after DROP TABLE"

# --- Phase 2: clean restart and crash recovery ------------------------------

write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-pre-restart-checksums.txt"
stop_pid "$SRC_PID" TERM
SRC_PID=""
# Clean stop normally removes the PID/socket lock files; clear stale socket locks if any.
rm -f "$SRC_SOCK/.s.PGSQL.$PRIMARY_PORT" "$SRC_SOCK/.s.PGSQL.$PRIMARY_PORT.lock"
start_primary
for t in "${ACTIVE_TABLES[@]}"; do
    assert_primary_walgen "$t" >/dev/null
done
verify_checksums_now "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-pre-restart-checksums.txt" "clean restart"
pass_step "clean-restart" "catalog reloaded from disk; WALGEN aligned and table checksums match across clean restart"

# Crash recovery: publish a stamped generation, stop immediately, remove the
# table's WALGEN file before restart (redo of TABLE_DIR_GEN must rebuild it).
src_sql walgen -c "INSERT INTO ddl_t VALUES (6,'six'); SELECT pgrc_flush('ddl_t');" >/dev/null
DDL_DIR=$(assert_primary_walgen ddl_t)
cp "$DDL_DIR/WALGEN" "$EVID/WALGEN-ddl-before-crash.txt"
stop_pid "$SRC_PID" QUIT
SRC_PID=""
rm -f "$SRC_SOCK/.s.PGSQL.$PRIMARY_PORT" "$SRC_SOCK/.s.PGSQL.$PRIMARY_PORT.lock"
[ -f "$DDL_DIR/WALGEN" ] || die "ddl_t WALGEN missing before crash-recovery removal"
rm -f "$DDL_DIR/WALGEN"
[ ! -f "$DDL_DIR/WALGEN" ] || die "failed to remove ddl_t WALGEN before crash restart"
start_primary
assert_walgen "$DDL_DIR" "primary/ddl_t-after-crash-redo"
[ "$(src_at walgen -c "SELECT count(*)||':'||sum(id) FROM ddl_t")" = "6:21" ] || die "ddl_t rows after crash recovery mismatch"
if grep -q 'WALGEN is corrupt\|missing_generation\|could not be loaded at server start' "$SRC_LOG"; then
    die "unexpected WALGEN load refusal after crash recovery (see $SRC_LOG)"
fi
pass_step "crash-walgen-redo" "SIGQUIT crash after publish; removed ddl_t WALGEN rebuilt by TABLE_DIR_GEN redo (WALGEN $(tr '\n' '|' < "$DDL_DIR/WALGEN")); ddl_t=6:21"

# --- Phase 3: archive WAL and pg_waldump TABLE_DIR_GEN verification ---------

ADMIN_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" events)
EVENTS_REL=$ADMIN_REL
SEG=$(switch_and_wait_archive)
: > "$EVID/pg_waldump.log"
: > "$EVID/pg_waldump.err"
for segpath in "$ARCHIVE"/*; do
    [ -f "$segpath" ] || continue
    seg=${segpath##*/}
    [ "${#seg}" -eq 24 ] || continue
    case "$seg" in
        *[!0-9A-F]*) continue ;;
    esac
    "$PGRUST_WALDUMP" -p "$ARCHIVE" "$seg" >>"$EVID/pg_waldump.log" 2>>"$EVID/pg_waldump.err" || true
done
[ -s "$EVID/pg_waldump.log" ] || { tail -n 40 "$EVID/pg_waldump.err" >&2 || true; die "pg_waldump produced no output"; }
grep -q 'rmgr: Storage.*TABLE_DIR_GEN' "$EVID/pg_waldump.log" || {
    tail -n 40 "$EVID/pg_waldump.log" >&2 || true
    cat "$EVID/pg_waldump.err" >&2 || true
    die "pg_waldump did not show Storage TABLE_DIR_GEN records"
}
grep 'TABLE_DIR_GEN' "$EVID/pg_waldump.log" > "$EVID/pg_waldump-table-dir-gen.txt"
TDG_COUNT=$(wc -l < "$EVID/pg_waldump-table-dir-gen.txt" | tr -d ' ')
[ "$TDG_COUNT" -ge 10 ] || die "expected >=10 TABLE_DIR_GEN records, saw $TDG_COUNT"
TDG_DIRS=$(awk '{for (i=1;i<=NF;i++) if ($i=="TABLE_DIR_GEN") {print $(i+1); break}}' "$EVID/pg_waldump-table-dir-gen.txt" | sort -u | wc -l | tr -d ' ')
[ "$TDG_DIRS" -ge 3 ] || die "expected TABLE_DIR_GEN records for >=3 table directories, saw $TDG_DIRS"
# The last TABLE_DIR_GEN record for events must agree with its WALGEN entries.
EVENTS_REL_DIRREL="$(dirname "$EVENTS_REL")/pgrc_${EVENTS_REL##*/}"
EVENTS_DIR=$(assert_primary_walgen events)
EVENTS_ENTRY_GEN=$(walgen_latest_gen "$EVENTS_DIR")
EVENTS_ENTRY_PUB=$(walgen_latest_pub "$EVENTS_DIR")
EVENTS_BASE_GEN=$(walgen_base_gen "$EVENTS_DIR")
EVENTS_BASE_PUB=$(walgen_base_pub "$EVENTS_DIR")
EVENTS_TDG=$(grep -F "TABLE_DIR_GEN $EVENTS_REL_DIRREL " "$EVID/pg_waldump-table-dir-gen.txt" | tail -n 1 || true)
[ -n "$EVENTS_TDG" ] || die "no TABLE_DIR_GEN record found for events directory $EVENTS_REL_DIRREL"
EVENTS_TDG_GEN=$(printf '%s\n' "$EVENTS_TDG" | sed -n 's/.* gen \([0-9][0-9]*\) publisher .*/\1/p')
EVENTS_TDG_PUB=$(printf '%s\n' "$EVENTS_TDG" | sed -n 's/.* publisher \([0-9][0-9]*\) base .*/\1/p')
EVENTS_TDG_BASE=$(printf '%s\n' "$EVENTS_TDG" | sed -n 's/.* base \([0-9][0-9]*\) base publisher.*/\1/p')
EVENTS_TDG_BASEPUB=$(printf '%s\n' "$EVENTS_TDG" | sed -n 's/.* base publisher \([0-9][0-9]*\).*/\1/p')
if [ "$EVENTS_TDG_GEN" != "$EVENTS_ENTRY_GEN" ] || [ "$EVENTS_TDG_PUB" != "$EVENTS_ENTRY_PUB" ] || [ "$EVENTS_TDG_BASE" != "$EVENTS_BASE_GEN" ] || [ "$EVENTS_TDG_BASEPUB" != "$EVENTS_BASE_PUB" ]; then
    die "events WALGEN ($EVENTS_BASE_GEN/$EVENTS_BASE_PUB -> $EVENTS_ENTRY_GEN/$EVENTS_ENTRY_PUB) != last TABLE_DIR_GEN ($EVENTS_TDG)"
fi
pass_step "pg-waldump-table-dir-gen" "$TDG_COUNT TABLE_DIR_GEN Storage records across $TDG_DIRS table dirs in archived segment $SEG; events latest gen=$EVENTS_TDG_GEN publisher=$EVENTS_TDG_PUB base=$EVENTS_TDG_BASE matches WALGEN"

# --- Phase 4: basebackup, pg_verifybackup, hot standby streaming ------------

src_sql postgres -c "CHECKPOINT;" >/dev/null
write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-prebackup-checksums.txt"
"$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$STANDBY_DATA" -X stream -c fast -v \
    >"$EVID/basebackup.log" 2>&1 || { tail -n 80 "$EVID/basebackup.log" >&2; die "pg_basebackup failed"; }
"$PG_VERIFYBACKUP" "$STANDBY_DATA" >"$EVID/verifybackup.log" 2>&1 || { cat "$EVID/verifybackup.log" >&2; die "pg_verifybackup failed"; }
for t in "${ACTIVE_TABLES[@]}"; do
    rel=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" "$t")
    src_dir=$(path_for_rel "$SRC_DATA" "$rel")
    stby_dir=$(path_for_rel "$STANDBY_DATA" "$rel")
    assert_walgen "$src_dir" "primary/$t"
    assert_walgen "$stby_dir" "backup/$t"
    if ! cmp -s "$src_dir/WALGEN" "$stby_dir/WALGEN"; then
        die "basebackup WALGEN mismatch for $t"
    fi
    cp "$stby_dir/WALGEN" "$EVID/WALGEN-backup-$t.txt"
done
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$DROP_ME_REL")" ] || die "basebackup carried dropped drop_me directory"
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$METRICS_OLD_REL")" ] || die "basebackup carried old truncated metrics directory"
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$REWRITE_OLD_REL")" ] || die "basebackup carried old rewritten rewrite_t directory"
pass_step "basebackup-verify" "official pg_basebackup -X stream -c fast + pg_verifybackup OK with ${#ACTIVE_TABLES[@]} active tables, matching WALGEN, no dropped/old dirs"

: > "$STANDBY_DATA/standby.signal"
cat >> "$STANDBY_DATA/postgresql.conf" <<EOF
port = $STANDBY_PORT
listen_addresses = '127.0.0.1'
unix_socket_directories = '$STANDBY_SOCK'
primary_conninfo = 'host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=walgen_standby connect_timeout=10'
hot_standby = on
io_method = sync
max_stack_depth = 60000
EOF
start_standby "$STBY_LOG"
wait_recovery t "standby initial recovery"
wait_checksums "standby basebackup" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-prebackup-checksums.txt"
# Read-only enforcement.
ro_rc=0
ro_out=$(stby_sql walgen -c "INSERT INTO events VALUES (99999,'readonly',1);" 2>&1) || ro_rc=$?
if [ "$ro_rc" -eq 0 ]; then
    die "standby accepted a write during recovery: $ro_out"
fi
case "$ro_out" in
    *[Rr]ead-only*|*[Rr]ecovery*|*[Hh]ot\ standby*|*cannot\ execute*) ;;
    *) die "standby write rejected with unexpected error: $ro_out" ;;
esac
verify_checksums_now "$STANDBY_SOCK" "$STANDBY_PORT" "$EVID/primary-prebackup-checksums.txt" "standby read-only probe"
pass_step "hot-standby-stream" "pg_basebackup verified; pgrust hot standby in recovery, checksums match all ${#ACTIVE_TABLES[@]} tables; writes rejected read-only"

# Stream post-basebackup workloads: DML, DDL, TRUNCATE, rewrite, create/drop, VACUUM FULL.
src_sql walgen -c "INSERT INTO events VALUES (1000,'s1',1),(1001,'s2',2); SELECT pgrc_flush('events');" >/dev/null
src_sql walgen -c "INSERT INTO metrics VALUES (20,2000); SELECT pgrc_flush('metrics');
TRUNCATE metrics;
INSERT INTO metrics VALUES (30,3000),(31,3100); SELECT pgrc_flush('metrics');" >/dev/null
METRICS_STREAM_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" metrics)
[ "$METRICS_STREAM_REL" != "$METRICS_OLD_STREAM_REL" ] || die "streamed TRUNCATE did not change metrics relfilenumber"
src_sql walgen -c "ALTER TABLE ddl_t ADD COLUMN note text;
INSERT INTO ddl_t VALUES (7,'seven','n7'); SELECT pgrc_flush('ddl_t');" >/dev/null
src_sql walgen -c "CREATE TABLE stream_t (id bigint, v text) USING pgrcolumnar;
INSERT INTO stream_t VALUES (1,'st1'),(2,'st2'),(3,'st3'); SELECT pgrc_flush('stream_t'); SELECT pgrc_compact('stream_t','concat');" >/dev/null
src_sql walgen -c "CREATE TABLE stream_rw (id bigint, v int) USING pgrcolumnar;
INSERT INTO stream_rw VALUES (1,1),(2,2); SELECT pgrc_flush('stream_rw');" >/dev/null
STREAM_RW_OLD_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" stream_rw)
src_sql walgen -c "ALTER TABLE stream_rw ALTER COLUMN v TYPE bigint;
INSERT INTO stream_rw VALUES (3,3); SELECT pgrc_flush('stream_rw');" >/dev/null
STREAM_RW_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" stream_rw)
[ "$STREAM_RW_REL" != "$STREAM_RW_OLD_REL" ] || die "streamed ALTER TYPE did not change stream_rw relfilenumber"
src_sql walgen -c "CREATE TABLE drop_stream (id bigint, v text) USING pgrcolumnar;
INSERT INTO drop_stream VALUES (1,'gone'); SELECT pgrc_flush('drop_stream');" >/dev/null
DROP_STREAM_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" drop_stream)
src_sql walgen -c "DROP TABLE drop_stream;" >/dev/null
[ ! -d "$(path_for_rel "$SRC_DATA" "$DROP_STREAM_REL")" ] || die "streamed DROP TABLE left directory"
src_sql walgen -c "DELETE FROM events WHERE kind='s1'; SELECT pgrc_compact('events','concat');" >/dev/null
src_sql walgen -c "VACUUM FULL rewrite_t;" >/dev/null
src_sql walgen -c "INSERT INTO rewrite_t VALUES (5,55); SELECT pgrc_flush('rewrite_t');" >/dev/null
ACTIVE_TABLES+=(stream_t stream_rw)
EXPECTED_EVENTS_STREAM=$((EXPECTED_EVENTS + 1))
[ "$(src_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "events count after streamed delete mismatch"
TARGET_LSN=$(src_at postgres -c "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-stream-checksums.txt"
wait_lsn "$TARGET_LSN" "standby streaming catch-up"
wait_checksums "standby streaming" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-stream-checksums.txt"
[ "$(stby_at walgen -c "SELECT count(*)||':'||sum(val) FROM metrics")" = "2:6100" ] || die "standby metrics after streamed TRUNCATE mismatch"
[ "$(stby_at walgen -c "SELECT count(*) FROM ddl_t WHERE label='seven' AND note='n7'")" = "1" ] || die "standby ddl_t added column/row missing"
[ "$(stby_at walgen -c "SELECT count(*)||':'||sum(id) FROM stream_t")" = "3:6" ] || die "standby stream_t rows mismatch"
[ "$(stby_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(v) FROM stream_rw")" = "3:6:6" ] || die "standby stream_rw rows mismatch"
[ "$(stby_at walgen -c "SELECT count(*)||':'||sum(id) FROM rewrite_t")" = "5:15" ] || die "standby rewrite_t rows mismatch"
for t in "${ACTIVE_TABLES[@]}"; do
    stby_dir=$(assert_standby_walgen "$t")
    src_rel=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" "$t")
    src_dir=$(path_for_rel "$SRC_DATA" "$src_rel")
    if ! cmp -s "$src_dir/WALGEN" "$stby_dir/WALGEN"; then
        die "standby WALGEN differs from primary for $t"
    fi
    cp "$stby_dir/WALGEN" "$EVID/WALGEN-stream-$t.txt"
done
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$METRICS_OLD_STREAM_REL")" ] || die "standby kept old truncated metrics directory $METRICS_OLD_STREAM_REL"
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$STREAM_RW_OLD_REL")" ] || die "standby kept old rewritten stream_rw directory $STREAM_RW_OLD_REL"
[ ! -d "$(path_for_rel "$STANDBY_DATA" "$DROP_STREAM_REL")" ] || die "standby kept dropped drop_stream directory $DROP_STREAM_REL"
if grep -q 'gravity: columnar catalog:' "$STBY_LOG"; then
    grep 'gravity: columnar catalog:' "$STBY_LOG" >&2 || true
    die "standby logged a columnar catalog load refusal during streaming"
fi
pass_step "standby-stream-ddl-truncate-rewrite" "post-basebackup DDL/TRUNCATE/ALTER TYPE/VACUUM FULL/create+drop streamed; standby LSN=$TARGET_LSN matched checksums, WALGEN files match primary, old/dropped dirs absent, read-only enforced"

# --- Phase 5: pause/resume and pause/kill/restart ---------------------------

stby_sql postgres -c "SELECT pg_wal_replay_pause();" >/dev/null
[ "$(stby_at postgres -c "SELECT pg_is_wal_replay_paused();")" = "t" ] || die "standby replay did not pause"
src_sql walgen -c "INSERT INTO events VALUES (2000,'paused',9); SELECT pgrc_flush('events');" >/dev/null
TARGET_LSN=$(src_at postgres -c "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
sleep 1
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "standby saw row while replay was paused"
stby_sql postgres -c "SELECT pg_wal_replay_resume();" >/dev/null
EXPECTED_EVENTS_STREAM=$((EXPECTED_EVENTS_STREAM + 1))
write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-pause-resume-checksums.txt"
wait_lsn "$TARGET_LSN" "standby resume catch-up"
wait_checksums "standby resume" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-pause-resume-checksums.txt"
pass_step "pause-resume" "pg_wal_replay_pause held back generation (LSN $TARGET_LSN); resume caught up and matched checksums/WALGEN"

stby_sql postgres -c "SELECT pg_wal_replay_pause();" >/dev/null
[ "$(stby_at postgres -c "SELECT pg_is_wal_replay_paused();")" = "t" ] || die "standby replay did not pause before kill"
src_sql walgen -c "INSERT INTO events VALUES (2001,'killed',10); SELECT pgrc_flush('events');" >/dev/null
TARGET_LSN=$(src_at postgres -c "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
sleep 0.5
EXPECTED_EVENTS_STREAM=$((EXPECTED_EVENTS_STREAM + 1))
kill -KILL "$STBY_PID" 2>/dev/null || true
wait "$STBY_PID" 2>/dev/null || true
STBY_PID=""
sleep 0.5
rm -f "$STANDBY_DATA/postmaster.pid" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"
start_standby "$STBY_LOG"
wait_recovery t "standby after kill -9"
write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-kill-restart-checksums.txt"
wait_lsn "$TARGET_LSN" "standby restart catch-up"
wait_checksums "standby restart" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-kill-restart-checksums.txt"
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "standby events count after kill/restart mismatch"
for t in "${ACTIVE_TABLES[@]}"; do
    assert_standby_walgen "$t" >/dev/null
done
pass_step "kill-restart" "standby killed with SIGKILL while replay paused at LSN $TARGET_LSN; restarted, caught up and WALGEN/checksums match"

# --- Phase 6: WALGEN negatives on a stopped-primary recovery standby --------
# The streaming standby restarted after kill -9 replays WAL from its
# pre-streaming checkpoint; that redo would rewrite a mutated WALGEN from the
# TABLE_DIR_GEN records (WAL is authoritative). To exercise the catalog loader
# refusal deterministically, capture final state, stop the streaming standby,
# take a fresh basebackup after CHECKPOINT, then stop the primary before any
# recovery standby starts so no newer TABLE_DIR_GEN WAL can be streamed or
# replayed over the mutated stamp. The primary is already stopped for the
# later failover promotion.

FINAL_LSN=$(src_at postgres -c "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
PRIMARY_TLI=$(src_at postgres -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()),1,8);" | tr -d '[:space:]')
wait_lsn "$FINAL_LSN" "standby final sync"
write_checksums "$SRC_SOCK" "$PRIMARY_PORT" "$EVID/primary-final-checksums.txt"
wait_checksums "standby final" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-final-checksums.txt"
cp "$EVID/primary-final-checksums.txt" "$EVID/primary-negatives-checksums.txt"
EVENTS_REL=$(relpath_of "$SRC_SOCK" "$PRIMARY_PORT" events)
stop_pid "$STBY_PID" TERM
STBY_PID=""
rm -f "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"
src_sql postgres -c "CHECKPOINT;" >/dev/null
MAIN_STANDBY_DATA=$STANDBY_DATA
STANDBY_DATA="$RUN_DIR/neg-standby"
"$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$STANDBY_DATA" -X stream -c fast -v \
    >"$EVID/negative-basebackup.log" 2>&1 || { tail -n 80 "$EVID/negative-basebackup.log" >&2; die "negative recovery pg_basebackup failed"; }
"$PG_VERIFYBACKUP" "$STANDBY_DATA" >"$EVID/negative-verifybackup.log" 2>&1 || { cat "$EVID/negative-verifybackup.log" >&2; die "negative recovery pg_verifybackup failed"; }
EVENTS_STBY_DIR=$(path_for_rel "$STANDBY_DATA" "$EVENTS_REL")
[ -f "$EVENTS_STBY_DIR/WALGEN" ] || die "negative recovery basebackup has no events WALGEN"
cp "$EVENTS_STBY_DIR/WALGEN" "$RUN_DIR/WALGEN.good"
cp "$EVENTS_STBY_DIR/WALGEN" "$EVID/WALGEN-standby-good.txt"
[ "$(awk 'NR>1 && NF==2 {c++} END {print c+0}' "$RUN_DIR/WALGEN.good")" -eq 2 ] || die "events WALGEN expected 2 entries before negatives"
: > "$STANDBY_DATA/standby.signal"
cat >> "$STANDBY_DATA/postgresql.conf" <<EOF
port = $STANDBY_PORT
listen_addresses = '127.0.0.1'
unix_socket_directories = '$STANDBY_SOCK'
primary_conninfo = 'host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=walgen_neg_standby connect_timeout=10'
hot_standby = on
io_method = sync
max_stack_depth = 60000
EOF
# Primary is stopped for both the recovery negatives and the failover promotion.
stop_pid "$SRC_PID" TERM
SRC_PID=""
start_standby "$EVID/negative-base-server.log"
wait_recovery t "negative recovery standby"
wait_checksums "negative recovery standby" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$EVID/negative-base-server.log" "$EVID/primary-negatives-checksums.txt"
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "negative recovery standby events count mismatch"
stop_pid "$STBY_PID" TERM
STBY_PID=""
rm -f "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"

restore_good_walgen() {
    cp "$RUN_DIR/WALGEN.good" "$EVENTS_STBY_DIR/WALGEN"
}

run_negative() {
    local name=$1 mutation=$2 expect_a=$3 expect_b=${4:-}
    restore_good_walgen
    case "$mutation" in
        trunc)
            printf 'pgrc-walgen 1\n123' > "$EVENTS_STBY_DIR/WALGEN"
            ;;
        rm)
            rm -f "$EVENTS_STBY_DIR/WALGEN"
            ;;
        stale)
            awk 'NR==1 {print; next} NF==2 {print; exit}' "$RUN_DIR/WALGEN.good" > "$EVENTS_STBY_DIR/WALGEN"
            ;;
        missinggen)
            local g p
            g=$(walgen_latest_gen "$EVENTS_STBY_DIR")
            p=$(walgen_latest_pub "$EVENTS_STBY_DIR")
            printf 'pgrc-walgen 1\n%s %s\n%s %s\n' "$g" "$p" "$((g + 1))" "$p" > "$EVENTS_STBY_DIR/WALGEN"
            ;;
        *)
            die "unknown negative mutation $mutation"
            ;;
    esac
    local logfile="$EVID/negative-$name-server.log"
    : > "$logfile"
    start_standby "$logfile"
    local rc=0 out other
    out=$(stby_at walgen -c "SELECT count(*) FROM events" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then
        die "negative $name unexpectedly read events successfully: $out"
    fi
    case "$out" in
        *"$expect_a"*) ;;
        *) die "negative $name missing expected '$expect_a': $out" ;;
    esac
    if [ -n "$expect_b" ]; then
        case "$out" in
            *"$expect_b"*) ;;
            *) die "negative $name missing expected '$expect_b': $out" ;;
        esac
    fi
    other=$(stby_at walgen -c "SELECT count(*)||':'||sum(val) FROM metrics" 2>/dev/null || true)
    if [ "$other" != "2:6100" ]; then
        die "negative $name: unaffected metrics table should still load (got '$other')"
    fi
    local mutated_walgen="MISSING"
    if [ -f "$EVENTS_STBY_DIR/WALGEN" ]; then
        mutated_walgen=$(tr '\n' '|' < "$EVENTS_STBY_DIR/WALGEN" 2>/dev/null || true)
    fi
    {
        printf 'NEGATIVE %s mutation=%s rc=%s\n' "$name" "$mutation" "$rc"
        printf 'events_error=%s\n' "$out"
        printf 'metrics_query=%s\n' "$other"
        printf 'WALGEN=%s\n' "$mutated_walgen"
        grep -E 'gravity: columnar catalog:|ERROR:' "$logfile" | tail -n 6 || true
    } > "$EVID/negative-$name.txt"
    stop_pid "$STBY_PID" TERM
    STBY_PID=""
    rm -f "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"
    restore_good_walgen
    info "negative $name: rc=$rc matched '$expect_a'$([ -n "$expect_b" ] && printf " + '%s'" "$expect_b")"
}

run_negative "corrupt-truncated" trunc "WALGEN is corrupt or truncated"
run_negative "removed" rm "missing_generation" "has no WALGEN stamp"
run_negative "stale" stale "WALGEN is stale"
run_negative "missing-generation" missinggen "missing_generation" "names committed generation"

restore_good_walgen
start_standby "$EVID/negative-restored-server.log"
wait_recovery t "recovery standby after negatives restored"
wait_checksums "recovery standby after negatives restored" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$EVID/negative-restored-server.log" "$EVID/primary-negatives-checksums.txt"
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "recovery standby events count after restoring WALGEN mismatch"
for t in "${ACTIVE_TABLES[@]}"; do
    assert_standby_walgen "$t" >/dev/null
done
stop_pid "$STBY_PID" TERM
STBY_PID=""
rm -f "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"
# Restart the original streaming standby (unchanged, caught up before CHECKPOINT)
# for the promotion phase.
STANDBY_DATA=$MAIN_STANDBY_DATA
start_standby "$STBY_LOG"
wait_recovery t "standby after negatives"
wait_checksums "standby after negatives" "$STANDBY_SOCK" "$STANDBY_PORT" "$STBY_PID" "$STBY_LOG" "$EVID/primary-negatives-checksums.txt"
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$EXPECTED_EVENTS_STREAM" ] || die "standby events count after negatives mismatch"
pass_step "walgen-negatives" "fresh post-CHECKPOINT recovery basebackup with primary stopped refused corrupt-truncated, removed (no WALGEN stamp), stale, missing-generation with typed errors while metrics stayed readable; restoring WALGEN recovered and original standby restarted cleanly"

# --- Phase 7: promotion (gated) and post-promote WALGEN lifecycle -----------

if [ "$NO_PROMOTE" -eq 1 ]; then
    printf 'WALGEN_DRILL_RESULT: PASS (promotion skipped by --no-promote)\n' >> "$EVID/summary.txt"
    log "PASS (promotion skipped by --no-promote)"
    exit 0
fi
if [ "$EXPERIMENTAL_PGRUST_PROMOTE" -ne 1 ]; then
    printf 'GATED promote: pgrust promotion/failover is experimental and not production-supported; re-run with --experimental-pgrust-promote on a disposable cluster or use --no-promote for streaming/negative verification\n' >> "$EVID/summary.txt"
    printf 'WALGEN_DRILL_RESULT: PASS_WITH_GATED_PROMOTE\n' >> "$EVID/summary.txt"
    info "GATED: WALGEN streaming/negative checks passed; promotion requires --experimental-pgrust-promote"
    exit 3
fi

if [ "$(stby_at postgres -c "SELECT pg_is_in_recovery();")" != "t" ]; then
    die "standby left recovery before promotion"
fi
promote_out=$(stby_at postgres -c "SELECT pg_promote(true, $TIMEOUT);" 2>&1) || die "pg_promote failed: $promote_out"
wait_recovery f "promoted standby"
PROMOTED_TLI=$(stby_at postgres -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()),1,8);" | tr -d '[:space:]')
[ "$PROMOTED_TLI" != "$PRIMARY_TLI" ] || die "promoted timeline did not advance from $PRIMARY_TLI"
verify_checksums_now "$STANDBY_SOCK" "$STANDBY_PORT" "$EVID/primary-final-checksums.txt" "promoted standby"
for t in "${ACTIVE_TABLES[@]}"; do
    assert_standby_walgen "$t" >/dev/null
done
pass_step "promote-walgen" "pg_promote(true, $TIMEOUT) result=$promote_out; timeline $PRIMARY_TLI -> $PROMOTED_TLI; checksums and WALGEN valid on promoted node"

# Post-promote WALGEN writes: existing table publish + new table, then restart.
EVENTS_PROMOTED_DIR=$(path_for_rel "$STANDBY_DATA" "$EVENTS_REL")
PRE_EVENTS_SUM=$(stby_at walgen -c "SELECT sum(id) FROM events")
PRE_EVENTS_GEN=$(walgen_latest_gen "$EVENTS_PROMOTED_DIR")
stby_sql walgen -c "INSERT INTO events VALUES (3000,'promoted',11); SELECT pgrc_flush('events');" >/dev/null
stby_sql walgen -c "CREATE TABLE promoted_t (id bigint, v bigint) USING pgrcolumnar;
INSERT INTO promoted_t VALUES (1,55),(2,55); SELECT pgrc_flush('promoted_t');" >/dev/null
EVENTS_PROMOTED_DIR=$(assert_standby_walgen events)
PROMOTED_T_DIR=$(assert_standby_walgen promoted_t)
cp "$EVENTS_PROMOTED_DIR/WALGEN" "$EVID/WALGEN-promoted-events.txt"
cp "$PROMOTED_T_DIR/WALGEN" "$EVID/WALGEN-promoted-t.txt"
[ "$(stby_at walgen -c "SELECT count(*) FROM events")" = "$((EXPECTED_EVENTS_STREAM + 1))" ] || die "promoted events count mismatch"
[ "$(stby_at walgen -c "SELECT sum(id) FROM events")" = "$((PRE_EVENTS_SUM + 3000))" ] || die "promoted events sum mismatch"
[ "$(walgen_latest_gen "$EVENTS_PROMOTED_DIR")" -gt "$PRE_EVENTS_GEN" ] || die "promoted events publish did not advance WALGEN"
[ "$(stby_at walgen -c "SELECT count(*)||':'||sum(id)||':'||sum(v) FROM promoted_t")" = "2:3:110" ] || die "promoted_t rows mismatch"
ACTIVE_TABLES+=(promoted_t)
write_checksums "$STANDBY_SOCK" "$STANDBY_PORT" "$EVID/promoted-prerestart-checksums.txt"
stop_pid "$STBY_PID" TERM
STBY_PID=""
rm -f "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT" "$STANDBY_SOCK/.s.PGSQL.$STANDBY_PORT.lock"
start_standby "$EVID/promoted-server.log"
wait_recovery f "promoted node after restart"
verify_checksums_now "$STANDBY_SOCK" "$STANDBY_PORT" "$EVID/promoted-prerestart-checksums.txt" "promoted restart"
for t in "${ACTIVE_TABLES[@]}"; do
    assert_standby_walgen "$t" >/dev/null
done
pass_step "post-promote-write-restart" "promoted node published events gen $(walgen_latest_gen "$EVENTS_PROMOTED_DIR") and promoted_t WALGEN; clean restart preserved rows/checksums/WALGEN"

printf 'WALGEN_DRILL_RESULT: PASS\n' >> "$EVID/summary.txt"
log "ALL WALGEN LIFECYCLE CHECKS PASSED"
exit 0
