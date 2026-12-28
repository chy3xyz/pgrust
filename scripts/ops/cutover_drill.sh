#!/usr/bin/env bash
# Production cutover drill orchestrator (small-scale, experimental).
#
# Wraps the existing logical migration scripts (logical_upgrade.sh for a
# pgrust target, native_pg_migrate.sh for a native PostgreSQL 18 target);
# it never reimplements dump/restore. The drill:
#   1. validates modes/binaries/source arguments;
#   2. runs the migration script's fail-closed --dry-run preflight
#      (--extension-preflight --require-quiesced --globals --metadata
#      --update-extensions) without creating a target;
#   3. for a live run: verifies no active source writers, snapshots source
#      tables/row-counts/checksums/sequences/extensions, migrates into a new
#      target data directory, starts the target privately, independently
#      verifies target data/sequences/extensions against the frozen source
#      snapshot, proves the source is unchanged, optionally runs simulated
#      application switch writes on the target, verifies the source remains
#      serviceable/unchanged for rollback, and writes JSON + Markdown
#      evidence with RTO/RPO/downtime fields.
# Fail-closed: active source transactions, unsupported target extensions,
# verification mismatch, migration/switch failure, or source mutation keep
# the source retained and exit nonzero. The script never modifies the source
# data directory and never switches services/DNS. It is procedural evidence
# only: production_supported=false (not small-scale production certification).
#
# Exit codes: 0 success, 1 validation/migration/verification failure, 2 usage.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
LOGICAL_SCRIPT="$SCRIPT_DIR/logical_upgrade.sh"
NATIVE_SCRIPT="$SCRIPT_DIR/native_pg_migrate.sh"
REQUIRED_PG_MAJOR=18
DEFAULT_NEW_PORT=55435
DEFAULT_SUPERUSER=postgres
WAIT_SECONDS=60

SOURCE_MODE=""
TARGET_MODE=""
SOURCE_BIN=""
TARGET_BIN=""
PG_BIN=""
TARGET_SHARE=""
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
SOURCE_DATADIR=""
NEW_DATADIR=""
DUMP_DIR=""
WORK_DIR=""
EVIDENCE_DIR=""
NEW_PORT=$DEFAULT_NEW_PORT
SUPERUSER=$DEFAULT_SUPERUSER
DRY_RUN=0
KEEP=0
SIMULATE_VERIFY_FAILURE=0
CONVERT_COLUMNAR=0

DBS=()
DB_COUNT=0
SWITCH_SQLS=()
SWITCH_COUNT=0
ROLLBACK_PROBES=()
ROLLBACK_PROBE_COUNT=0

PSQL_BIN=""
SOURCE_POSTGRES_BIN=""
TARGET_POSTGRES_BIN=""
TARGET_SOCK=""
TARGET_PID=""
TARGET_STARTED=0

WORK_DIR_CREATED=0
RUN_FAILED=0
PREFLIGHT_LOG=""
MIGRATION_LOG=""
TARGET_LOG=""
SNAPSHOT_SRC_BEFORE=""
SNAPSHOT_SRC_AFTER=""
SNAPSHOT_TGT_BEFORE=""
SNAPSHOT_TGT_AFTER=""
FAILURE_REASON=""
STATUS=""

PREFLIGHT_OK=0
EXTENSIONS_VERIFIED=0
MIGRATION_OK=0
VERIFY_OK=0
SOURCE_UNCHANGED=0
SOURCE_SERVICEABLE=0
SWITCH_SIMULATED=0
WRITES_ON_TARGET_VISIBLE=0
ROLLBACK_READY=0
ACTIVE_WRITERS_FOUND=0

RTO_ACHIEVED=0
T_START=0
T_FREEZE=0
T_PREFLIGHT_START=0
T_PREFLIGHT_END=0
T_MIGRATION_START=0
T_MIGRATION_END=0
T_VERIFY_START=0
T_VERIFY_END=0
T_SWITCH_START=0
T_SWITCH_END=0
T_ROLLBACK_START=0
T_ROLLBACK_END=0

usage() {
    cat <<'EOF'
Usage: cutover_drill.sh --source-mode native|pgrust --target-mode pgrust|native \
           --source-bin DIR --target-bin DIR --pg-bin DIR \
           --db DB [--db DB...] --new-datadir DIR --dump-dir DIR \
           --work-dir DIR --evidence-dir DIR [options]

Small-scale cutover drill wrapping logical_upgrade.sh (pgrust target) or
native_pg_migrate.sh (native PostgreSQL 18 target). Performs fail-closed
preflight (including extension compatibility and quiescence), migration,
independent source/target verification, simulated application switch, and
rollback-readiness evidence. NEVER performs a real service/DNS switch and
NEVER modifies the source data directory. production_supported=false:
procedural drill evidence only, not production certification.

Required:
  --source-mode native|pgrust  Source server flavor (validated against
                              --source-bin/postgres --version).
  --target-mode pgrust|native Target flavor. Selects logical_upgrade.sh
                              (pgrust) or native_pg_migrate.sh (native).
  --source-bin DIR            Source bin directory containing postgres.
  --target-bin DIR            Target bin directory (pgrust bin or official
                              PostgreSQL 18 bin).
  --pg-bin DIR                Official PostgreSQL 18 client tools directory
                              (psql, pg_dump, pg_restore, pg_dumpall). Must
                              not be pgrust.
  --db DB                     Source database to migrate/verify (repeatable).
  --new-datadir DIR           Brand-new target data directory (never deleted;
                              migration script refuses non-empty/symlink).
  --dump-dir DIR              Dump directory for the migration (never
                              overwritten by migration).
  --work-dir DIR              Private working directory for logs/sockets
                              (created if missing; removed on success unless
                              --keep; kept on failure for inspection).
  --evidence-dir DIR          Evidence report/log directory (created on live
                              runs only; report.json + report.md + logs).

Source connection (libpq defaults when omitted):
  --host HOST --port PORT --user USER --source-datadir DIR
  TLS/SCRAM: export standard libpq env (PGSSLMODE=verify-full,
  PGSSLROOTCERT=CA, PGPASSFILE mode 0600, PGUSER, PGHOST/PGPORT); the drill,
  its wrapped migration script, and its source snapshots inherit them. No
  sslmode downgrade or credentials in argv/logs. The temporary verification
  target still listens on a private 0700 Unix socket with trust auth only.

Target/options:
  --target-share DIR          pgrust target share directory (default: beside
                              --target-bin if postgres.bki exists).
  --new-port PORT             Private target port for verification (default
                              55435; must differ from source port; never 5432).
  --superuser NAME            Target bootstrap superuser (default postgres).
  --switch-sql SQL            Repeatable SQL executed on the verified target
                              (first --db) to simulate application writes
                              after switch; target is re-snapshotted and the
                              source must remain unchanged. Never run on the
                              source.
  --rollback-probe-sql SQL    Repeatable read-only SQL executed on the source
                              (first --db) after the simulated switch to prove
                              the source is still serviceable for rollback.
  --convert-columnar-to-heap  Explicitly forward to native_pg_migrate.sh
                              (--target-mode native only): restore source
                              pgrcolumnar tables as ordinary native heap
                              tables (plain columnar tables only; reloptions/
                              partitioned columnar tables still fail closed).
                              Without it pgrcolumnar tables fail closed before
                              dump/target creation. Never valid for a pgrust
                              target (logical_upgrade.sh keeps its own columnar
                              verification and has no conversion flag).
  --simulate-verification-failure
                              TEST/DEMO ONLY: after a real migration, force a
                              verification failure before switch to exercise
                              the fail-closed rollback path (source retained,
                              exit nonzero).
  --dry-run, --check          Validate binaries/args and run the migration
                              script's fail-closed --dry-run preflight
                              (--extension-preflight --require-quiesced);
                              no target/dump/evidence/work directory created.
  --keep                      Keep --work-dir after a successful live run.
  -h, --help                  Show this help.

Verification:
  - independent source snapshot before migration: per-table row counts and
    md5 checksums (ordered row text), sequence last_value/is_called, and
    extension names/versions;
  - target snapshot after migration must match source row counts/checksums,
    sequences, and extension names (extension versions may be upgraded by
    --update-extensions and are reported separately);
  - source snapshot after migration/switch must be byte-identical to the
    pre-migration snapshot (source retained unchanged); rollback probes run
    read-only on the source;
  - report.json/report.md record status, production_supported=false,
    verification checks, rollback state, simulated switch/write visibility,
    counters, and RTO/RPO/downtime timings in whole seconds (RPO rows=0 only
    because the drill source is frozen before snapshot; production RPO
    depends on operator freeze/fencing discipline).

Prerequisites and limits:
  - Writes must be frozen before the drill (revoke writes / stop clients);
    the script verifies no open/active client transactions and passes
    --require-quiesced to the migration, but it is a check at check time,
    not fencing. Freeze writes and allow a maintenance window.
  - Does not install production config/TLS, switch DNS/services, replicate
    slots/subscriptions automatically, or delete old/new data.
  - Extension compatibility is limited to bundled target share controls:
    pgrust has no C extension ABI or dlopen path
    (docs/production/extension-support-boundary.md).
  - Small-scale local evidence only; production_supported=false.
EOF
}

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
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

first_line() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

now_utc() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

now_epoch() {
    date +%s
}

is_valid_db_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
    [[ "$1" =~ $re ]]
}

is_safe_source_db_name() {
    local re='^[A-Za-z0-9_][A-Za-z0-9_.-]*$'
    [[ "$1" =~ $re ]]
}

add_db() {
    local name=$1 i=0
    if ! is_valid_db_name "$name"; then
        usage_error "invalid --db name '$name' (expected simple identifier)"
    fi
    while [ "$i" -lt "$DB_COUNT" ]; do
        if [ "${DBS[$i]}" = "$name" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    DBS[DB_COUNT]=$name
    DB_COUNT=$((DB_COUNT + 1))
}

add_switch_sql() {
    local sql=$1
    if [ -z "$(printf '%s' "$sql" | tr -d '[:space:]')" ]; then
        usage_error "--switch-sql must not be empty"
    fi
    SWITCH_SQLS[SWITCH_COUNT]=$sql
    SWITCH_COUNT=$((SWITCH_COUNT + 1))
}

add_rollback_probe() {
    local sql=$1
    if [ -z "$(printf '%s' "$sql" | tr -d '[:space:]')" ]; then
        usage_error "--rollback-probe-sql must not be empty"
    fi
    ROLLBACK_PROBES[ROLLBACK_PROBE_COUNT]=$sql
    ROLLBACK_PROBE_COUNT=$((ROLLBACK_PROBE_COUNT + 1))
}

# --- Argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --source-mode)
            need_value "$1" "$#"; SOURCE_MODE=$2; shift 2 ;;
        --source-mode=*)
            SOURCE_MODE=${1#*=}; shift ;;
        --target-mode)
            need_value "$1" "$#"; TARGET_MODE=$2; shift 2 ;;
        --target-mode=*)
            TARGET_MODE=${1#*=}; shift ;;
        --source-bin)
            need_value "$1" "$#"; SOURCE_BIN=$2; shift 2 ;;
        --source-bin=*)
            SOURCE_BIN=${1#*=}; shift ;;
        --target-bin)
            need_value "$1" "$#"; TARGET_BIN=$2; shift 2 ;;
        --target-bin=*)
            TARGET_BIN=${1#*=}; shift ;;
        --pg-bin)
            need_value "$1" "$#"; PG_BIN=$2; shift 2 ;;
        --pg-bin=*)
            PG_BIN=${1#*=}; shift ;;
        --target-share)
            need_value "$1" "$#"; TARGET_SHARE=$2; shift 2 ;;
        --target-share=*)
            TARGET_SHARE=${1#*=}; shift ;;
        --host)
            need_value "$1" "$#"; HOST=$2; shift 2 ;;
        --host=*)
            HOST=${1#*=}; shift ;;
        --port)
            need_value "$1" "$#"; PORT=$2; shift 2 ;;
        --port=*)
            PORT=${1#*=}; shift ;;
        --user)
            need_value "$1" "$#"; DBUSER=$2; shift 2 ;;
        --user=*)
            DBUSER=${1#*=}; shift ;;
        --source-datadir)
            need_value "$1" "$#"; SOURCE_DATADIR=$2; shift 2 ;;
        --source-datadir=*)
            SOURCE_DATADIR=${1#*=}; shift ;;
        --db)
            need_value "$1" "$#"; add_db "$2"; shift 2 ;;
        --db=*)
            add_db "${1#*=}"; shift ;;
        --new-datadir)
            need_value "$1" "$#"; NEW_DATADIR=$2; shift 2 ;;
        --new-datadir=*)
            NEW_DATADIR=${1#*=}; shift ;;
        --dump-dir)
            need_value "$1" "$#"; DUMP_DIR=$2; shift 2 ;;
        --dump-dir=*)
            DUMP_DIR=${1#*=}; shift ;;
        --work-dir)
            need_value "$1" "$#"; WORK_DIR=$2; shift 2 ;;
        --work-dir=*)
            WORK_DIR=${1#*=}; shift ;;
        --evidence-dir)
            need_value "$1" "$#"; EVIDENCE_DIR=$2; shift 2 ;;
        --evidence-dir=*)
            EVIDENCE_DIR=${1#*=}; shift ;;
        --new-port)
            need_value "$1" "$#"; NEW_PORT=$2; shift 2 ;;
        --new-port=*)
            NEW_PORT=${1#*=}; shift ;;
        --superuser)
            need_value "$1" "$#"; SUPERUSER=$2; shift 2 ;;
        --superuser=*)
            SUPERUSER=${1#*=}; shift ;;
        --switch-sql)
            need_value "$1" "$#"; add_switch_sql "$2"; shift 2 ;;
        --switch-sql=*)
            add_switch_sql "${1#*=}"; shift ;;
        --rollback-probe-sql)
            need_value "$1" "$#"; add_rollback_probe "$2"; shift 2 ;;
        --rollback-probe-sql=*)
            add_rollback_probe "${1#*=}"; shift ;;
        --convert-columnar-to-heap)
            CONVERT_COLUMNAR=1; shift ;;
        --simulate-verification-failure)
            SIMULATE_VERIFY_FAILURE=1; shift ;;
        --dry-run|--check)
            DRY_RUN=1; shift ;;
        --keep)
            KEEP=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        --)
            shift
            if [ $# -gt 0 ]; then
                usage_error "unexpected positional argument: $1"
            fi ;;
        -*)
            usage_error "unknown option: $1" ;;
        *)
            usage_error "unexpected positional argument: $1" ;;
    esac
done

# --- Validate arguments -----------------------------------------------------

case "$SOURCE_MODE" in
    native|pgrust) ;;
    '') usage_error "missing --source-mode native|pgrust" ;;
    *) usage_error "--source-mode must be native or pgrust (got '$SOURCE_MODE')" ;;
esac
case "$TARGET_MODE" in
    native|pgrust) ;;
    '') usage_error "missing --target-mode pgrust|native" ;;
    *) usage_error "--target-mode must be pgrust or native (got '$TARGET_MODE')" ;;
esac
if [ "$SOURCE_MODE" = "$TARGET_MODE" ]; then
    usage_error "cutover drill requires a cross-format migration (--source-mode and --target-mode must differ)"
fi
[ -n "$SOURCE_BIN" ] || usage_error "missing --source-bin DIR"
[ -n "$TARGET_BIN" ] || usage_error "missing --target-bin DIR"
[ -n "$PG_BIN" ] || usage_error "missing --pg-bin DIR (official PostgreSQL 18 client tools)"
[ -n "$NEW_DATADIR" ] || usage_error "missing --new-datadir DIR"
[ -n "$DUMP_DIR" ] || usage_error "missing --dump-dir DIR"
[ -n "$WORK_DIR" ] || usage_error "missing --work-dir DIR"
[ -n "$EVIDENCE_DIR" ] || usage_error "missing --evidence-dir DIR"
[ "$DB_COUNT" -gt 0 ] || usage_error "missing --db DB (repeatable)"
if ! is_valid_db_name "$SUPERUSER"; then
    usage_error "invalid --superuser name '$SUPERUSER'"
fi
case "$NEW_PORT" in
    ''|*[!0-9]*) usage_error "--new-port must be a positive integer" ;;
esac
if [ "$NEW_PORT" -lt 1 ] || [ "$NEW_PORT" -gt 65535 ]; then
    usage_error "--new-port must be between 1 and 65535"
fi
if [ "$NEW_PORT" -eq 5432 ]; then
    usage_error "--new-port must not be 5432 (temporary verification port only)"
fi
if [ -n "$PORT" ]; then
    case "$PORT" in
        *[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
    if [ "$NEW_PORT" = "$PORT" ]; then
        usage_error "--new-port ($NEW_PORT) must differ from source --port ($PORT)"
    fi
fi
if [ "$CONVERT_COLUMNAR" -eq 1 ] && [ "$TARGET_MODE" != "native" ]; then
    usage_error "--convert-columnar-to-heap is only valid with --target-mode native"
fi
if [ "$(id -u)" -eq 0 ]; then
    die "do not run as root; run as the service user (e.g. postgres)"
fi
for db_check in "${DBS[@]}"; do
    if ! is_safe_source_db_name "$db_check"; then
        usage_error "source database name '$db_check' contains unsupported characters"
    fi
done
for p in "$SOURCE_BIN" "$TARGET_BIN" "$PG_BIN"; do
    if [ -L "$p" ]; then
        usage_error "refusing symlink bin directory: $p"
    fi
    [ -d "$p" ] || die "bin directory does not exist: $p"
done
if [ -L "$EVIDENCE_DIR" ]; then
    usage_error "refusing symlink --evidence-dir: $EVIDENCE_DIR"
fi
if [ -e "$EVIDENCE_DIR" ] && [ ! -d "$EVIDENCE_DIR" ]; then
    usage_error "--evidence-dir exists but is not a directory: $EVIDENCE_DIR"
fi

# --- Resolve/validate tools and flavors -------------------------------------

require_tool() {
    local dir=$1 tool=$2
    if [ ! -x "${dir%/}/$tool" ]; then
        die "required tool '$tool' not found or not executable in $dir"
    fi
}

require_tool "$SOURCE_BIN" postgres
require_tool "$TARGET_BIN" postgres
require_tool "$TARGET_BIN" initdb
for tool in psql pg_dump pg_restore pg_dumpall; do
    require_tool "$PG_BIN" "$tool"
done
SOURCE_POSTGRES_BIN="${SOURCE_BIN%/}/postgres"
TARGET_POSTGRES_BIN="${TARGET_BIN%/}/postgres"
PSQL_BIN="${PG_BIN%/}/psql"

[ -r "$LOGICAL_SCRIPT" ] || die "logical_upgrade.sh not found beside drill: $LOGICAL_SCRIPT"
[ -r "$NATIVE_SCRIPT" ] || die "native_pg_migrate.sh not found beside drill: $NATIVE_SCRIPT"

version_of() {
    local bin=$1 out
    if ! out=$("$bin" --version 2>&1); then
        die "failed to run '$bin --version'"
    fi
    first_line "$out"
}

check_flavor() {
    local bin=$1 want=$2 label=$3 v major has_pgrust
    v=$(version_of "$bin")
    case "$v" in
        *pgrust*|*PGRUST*) has_pgrust=1 ;;
        *) has_pgrust=0 ;;
    esac
    if [ "$want" = "pgrust" ]; then
        if [ "$has_pgrust" -ne 1 ]; then
            die "$label must be pgrust: $v"
        fi
    else
        if [ "$has_pgrust" -eq 1 ]; then
            die "$label must be official PostgreSQL $REQUIRED_PG_MAJOR, not pgrust: $v"
        fi
        major=$(printf '%s\n' "$v" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
        if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
            die "$label must be official PostgreSQL $REQUIRED_PG_MAJOR (got '$v')"
        fi
    fi
}

check_flavor "$SOURCE_POSTGRES_BIN" "$SOURCE_MODE" "source postgres"
check_flavor "$TARGET_POSTGRES_BIN" "$TARGET_MODE" "target postgres"
check_flavor "$PSQL_BIN" native "official client psql"
for tool in pg_dump pg_restore pg_dumpall; do
    check_flavor "${PG_BIN%/}/$tool" native "official client $tool"
done

if [ "$TARGET_MODE" = "pgrust" ]; then
    if [ -z "$TARGET_SHARE" ]; then
        for c in "${TARGET_BIN%/}/share" "${TARGET_BIN%/}/../share" "${TARGET_BIN%/}/../share/postgresql"; do
            if [ -f "$c/postgres.bki" ]; then
                TARGET_SHARE=$c
                break
            fi
        done
    fi
    if [ -z "$TARGET_SHARE" ] || [ ! -f "${TARGET_SHARE%/}/postgres.bki" ]; then
        die "pgrust target share directory with postgres.bki not found (pass --target-share; looked beside --target-bin: $TARGET_BIN)"
    fi
    if [ ! -d "${TARGET_SHARE%/}/extension" ]; then
        die "pgrust target share has no extension directory: ${TARGET_SHARE%/}/extension"
    fi
    TARGET_SHARE="${TARGET_SHARE%/}"
fi

# Build migration argument arrays. Bash 3.2 + set -u: expand via ${ARR[@]+...}.
MIG_ARGS=()
if [ -n "$HOST" ]; then MIG_ARGS[${#MIG_ARGS[@]}]=--host; MIG_ARGS[${#MIG_ARGS[@]}]=$HOST; fi
if [ -n "$PORT" ]; then MIG_ARGS[${#MIG_ARGS[@]}]=--port; MIG_ARGS[${#MIG_ARGS[@]}]=$PORT; fi
if [ -n "$DBUSER" ]; then MIG_ARGS[${#MIG_ARGS[@]}]=--user; MIG_ARGS[${#MIG_ARGS[@]}]=$DBUSER; fi
for db in "${DBS[@]}"; do
    MIG_ARGS[${#MIG_ARGS[@]}]=--db
    MIG_ARGS[${#MIG_ARGS[@]}]=$db
done
if [ -n "$SOURCE_DATADIR" ]; then
    MIG_ARGS[${#MIG_ARGS[@]}]=--source-datadir
    MIG_ARGS[${#MIG_ARGS[@]}]=$SOURCE_DATADIR
fi
MIG_ARGS[${#MIG_ARGS[@]}]=--new-datadir
MIG_ARGS[${#MIG_ARGS[@]}]=$NEW_DATADIR
MIG_ARGS[${#MIG_ARGS[@]}]=--dump-dir
MIG_ARGS[${#MIG_ARGS[@]}]=$DUMP_DIR
MIG_ARGS[${#MIG_ARGS[@]}]=--new-port
MIG_ARGS[${#MIG_ARGS[@]}]=$NEW_PORT
MIG_ARGS[${#MIG_ARGS[@]}]=--superuser
MIG_ARGS[${#MIG_ARGS[@]}]=$SUPERUSER
MIG_ARGS[${#MIG_ARGS[@]}]=--globals
MIG_ARGS[${#MIG_ARGS[@]}]=--metadata
MIG_ARGS[${#MIG_ARGS[@]}]=--update-extensions
MIG_ARGS[${#MIG_ARGS[@]}]=--extension-preflight
MIG_ARGS[${#MIG_ARGS[@]}]=--require-quiesced

if [ "$TARGET_MODE" = "pgrust" ]; then
    MIG_SCRIPT="$LOGICAL_SCRIPT"
    MIG_TARGET_ARGS=(--pg-bin "$PG_BIN" --new-pgrust-bin "$TARGET_BIN" --share-dir "$TARGET_SHARE")
else
    MIG_SCRIPT="$NATIVE_SCRIPT"
    MIG_TARGET_ARGS=(--new-pg-bin "$TARGET_BIN")
    if [ "$CONVERT_COLUMNAR" -eq 1 ]; then
        MIG_ARGS[${#MIG_ARGS[@]}]=--convert-columnar-to-heap
    fi
fi

run_migration() { # mode: dry-run|live logfile
    local mode=$1 logfile=$2
    local -a args
    args=("${MIG_TARGET_ARGS[@]}")
    args+=("${MIG_ARGS[@]}")
    if [ "$mode" = "dry-run" ]; then
        args+=(--dry-run)
    fi
    if [ -n "$logfile" ]; then
        bash "$MIG_SCRIPT" "${args[@]}" >"$logfile" 2>&1
    else
        bash "$MIG_SCRIPT" "${args[@]}"
    fi
}

# Source/target psql helpers (official PG18 psql).
SRC_CONN_ARGS=()
if [ -n "$HOST" ]; then SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-h; SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$HOST; fi
if [ -n "$PORT" ]; then SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-p; SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$PORT; fi
if [ -n "$DBUSER" ]; then SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-U; SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$DBUSER; fi

source_psql() { # db sql...
    local db=$1; shift
    "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At \
        ${SRC_CONN_ARGS[@]+"${SRC_CONN_ARGS[@]}"} -d "$db" "$@"
}

target_psql() { # db sql...
    local db=$1; shift
    "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At \
        -h "$TARGET_SOCK" -p "$NEW_PORT" -U "$SUPERUSER" -d "$db" "$@"
}

cleanup() {
    local rc=$?
    if [ "$TARGET_STARTED" -eq 1 ] && [ -n "$TARGET_PID" ]; then
        stop_target_server >/dev/null 2>&1 || true
    fi
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && [ "$WORK_DIR_CREATED" -eq 1 ] && [ "$KEEP" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ "$RUN_FAILED" -eq 0 ]; then
        rm -rf -- "$WORK_DIR"
    fi
    exit "$rc"
}
trap cleanup EXIT HUP INT TERM

stop_target_server() {
    local i
    if [ "$TARGET_STARTED" -ne 1 ]; then return 0; fi
    TARGET_STARTED=0
    if [ -n "$TARGET_PID" ]; then
        kill "$TARGET_PID" 2>/dev/null || true
        i=0
        while [ "$i" -lt "$WAIT_SECONDS" ] && kill -0 "$TARGET_PID" 2>/dev/null; do
            sleep 1
            i=$((i + 1))
        done
        if kill -0 "$TARGET_PID" 2>/dev/null; then
            kill -9 "$TARGET_PID" 2>/dev/null || true
        fi
        wait "$TARGET_PID" 2>/dev/null || true
        TARGET_PID=""
    fi
}

start_target_server() { # logfile
    local log=$1 i
    TARGET_SOCK="${WORK_DIR%/}/target-sock"
    mkdir -p "$TARGET_SOCK"
    chmod 700 "$TARGET_SOCK" 2>/dev/null || true
    if [ "$TARGET_MODE" = "pgrust" ]; then
        (
            ulimit -s 65520 || exit 1
            export RUST_MIN_STACK=33554432
            export PGRUST_PGSHAREDIR="$TARGET_SHARE"
            exec env -u PGPASSWORD -u PGPASSFILE "$TARGET_POSTGRES_BIN" -D "$NEW_DATADIR" -k "$TARGET_SOCK" -p "$NEW_PORT" \
                -c listen_addresses= -c io_method=sync -c max_stack_depth=60000
        ) >"$log" 2>&1 &
    else
        env -u PGPASSWORD -u PGPASSFILE "$TARGET_POSTGRES_BIN" -D "$NEW_DATADIR" -k "$TARGET_SOCK" -p "$NEW_PORT" \
            -c listen_addresses= >"$log" 2>&1 &
    fi
    TARGET_PID=$!
    TARGET_STARTED=1
    i=0
    while [ "$i" -lt "$WAIT_SECONDS" ]; do
        if target_psql postgres -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        if ! kill -0 "$TARGET_PID" 2>/dev/null; then
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# --- Evidence/report writers ------------------------------------------------

json_escape() {
    printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

json_db_array() {
    local i=0 out="" sep="" esc
    while [ "$i" -lt "$DB_COUNT" ]; do
        esc=$(json_escape "${DBS[$i]}")
        out="${out}${sep}\"${esc}\""
        sep=", "
        i=$((i + 1))
    done
    printf '%s' "$out"
}

timings_values() {
    local end now
    now=$(now_epoch)
    end=${T_SWITCH_END:-0}
    if [ "$end" -eq 0 ]; then end=$now; fi
    DOWNTIME_SECONDS=$((end - T_FREEZE))
    if [ "$DOWNTIME_SECONDS" -lt 0 ]; then DOWNTIME_SECONDS=0; fi
    if [ "${STATUS:-}" = "passed" ]; then
        RTO_SECONDS=$DOWNTIME_SECONDS
        RTO_ACHIEVED=1
    else
        RTO_SECONDS=0
        RTO_ACHIEVED=0
    fi
    PREFLIGHT_SECONDS=$((T_PREFLIGHT_END - T_PREFLIGHT_START))
    if [ "$PREFLIGHT_SECONDS" -lt 0 ]; then PREFLIGHT_SECONDS=0; fi
    MIGRATION_SECONDS=$((T_MIGRATION_END - T_MIGRATION_START))
    if [ "$MIGRATION_SECONDS" -lt 0 ]; then MIGRATION_SECONDS=0; fi
    VERIFY_SECONDS=$((T_VERIFY_END - T_VERIFY_START))
    if [ "$VERIFY_SECONDS" -lt 0 ]; then VERIFY_SECONDS=0; fi
    SWITCH_SECONDS=$((T_SWITCH_END - T_SWITCH_START))
    if [ "$SWITCH_SECONDS" -lt 0 ]; then SWITCH_SECONDS=0; fi
    ROLLBACK_SECONDS=$((T_ROLLBACK_END - T_ROLLBACK_START))
    if [ "$ROLLBACK_SECONDS" -lt 0 ]; then ROLLBACK_SECONDS=0; fi
    TOTAL_SECONDS=$((now - T_START))
    if [ "$TOTAL_SECONDS" -lt 0 ]; then TOTAL_SECONDS=0; fi
    RPO_ROWS=0
    RPO_SECONDS=0
}

write_report() { # status
    local status=$1 ts esc_reason esc_status preflight_state
    STATUS=$status
    timings_values
    if [ "$PREFLIGHT_OK" -eq 1 ]; then preflight_state="pass"; else preflight_state="failed"; fi
    T_SWITCH_END=${T_SWITCH_END:-0}
    ts=$(now_utc)
    esc_reason=$(json_escape "$FAILURE_REASON")
    esc_status=$(json_escape "$status")
    if [ -z "$SNAPSHOT_SRC_BEFORE" ] || [ ! -f "$SNAPSHOT_SRC_BEFORE" ]; then SNAPSHOT_SRC_BEFORE=/dev/null; fi
    if [ -z "$SNAPSHOT_TGT_BEFORE" ] || [ ! -f "$SNAPSHOT_TGT_BEFORE" ]; then SNAPSHOT_TGT_BEFORE=/dev/null; fi
    local table_count checksum_count sequence_count ext_count
    table_count=$(grep -c '^table|' "$SNAPSHOT_SRC_BEFORE" 2>/dev/null || true)
    checksum_count=$table_count
    sequence_count=$(grep -c '^sequence|' "$SNAPSHOT_SRC_BEFORE" 2>/dev/null || true)
    ext_count=$(grep -c '^extension|' "$SNAPSHOT_SRC_BEFORE" 2>/dev/null || true)
    table_count=${table_count:-0}; checksum_count=${checksum_count:-0}
    sequence_count=${sequence_count:-0}; ext_count=${ext_count:-0}

    mkdir -p "$EVIDENCE_DIR"
    chmod 700 "$EVIDENCE_DIR" 2>/dev/null || true
    local jf="$EVIDENCE_DIR/cutover-drill-report.json"
    local mf="$EVIDENCE_DIR/cutover-drill-report.md"
    if [ -L "$jf" ] || [ -L "$mf" ]; then
        die "refusing symlink evidence report path in $EVIDENCE_DIR"
    fi
    cat > "$jf" <<EOF
{
  "tool": "cutover_drill.sh",
  "report_version": 1,
  "timestamp_utc": "${ts}",
  "status": "${esc_status}",
  "production_supported": false,
  "experimental": true,
  "scope": "small-scale local cutover drill; procedural evidence only; not production certification",
  "source_mode": "${SOURCE_MODE}",
  "target_mode": "${TARGET_MODE}",
  "convert_columnar_to_heap": ${CONVERT_COLUMNAR},
  "databases": [$(json_db_array)],
  "checks": {
    "preflight_ok": ${PREFLIGHT_OK},
    "extension_preflight": "${preflight_state}",
    "require_quiesced": "${preflight_state}",
    "source_active_writers": ${ACTIVE_WRITERS_FOUND},
    "migration_ok": ${MIGRATION_OK},
    "verification_ok": ${VERIFY_OK},
    "source_unchanged": ${SOURCE_UNCHANGED},
    "source_serviceable": ${SOURCE_SERVICEABLE},
    "rollback_ready": ${ROLLBACK_READY},
    "switch_simulated": ${SWITCH_SIMULATED},
    "writes_visible_on_target": ${WRITES_ON_TARGET_VISIBLE}
  },
  "rollback": {
    "source_retained": true,
    "source_unchanged": ${SOURCE_UNCHANGED},
    "source_serviceable": ${SOURCE_SERVICEABLE},
    "ready": ${ROLLBACK_READY}
  },
  "extensions": {
    "verified_for_target": ${EXTENSIONS_VERIFIED}
  },
  "timings_seconds": {
    "preflight": ${PREFLIGHT_SECONDS},
    "migration": ${MIGRATION_SECONDS},
    "verify": ${VERIFY_SECONDS},
    "switch": ${SWITCH_SECONDS},
    "rollback_check": ${ROLLBACK_SECONDS},
    "downtime": ${DOWNTIME_SECONDS},
    "rto": ${RTO_SECONDS},
    "rto_achieved": ${RTO_ACHIEVED},
    "rpo_seconds": ${RPO_SECONDS},
    "total": ${TOTAL_SECONDS}
  },
  "rpo": {
    "rows": ${RPO_ROWS},
    "seconds": ${RPO_SECONDS},
    "note": "drill source frozen before snapshot; 0 only for frozen drill; production RPO depends on operator freeze/fencing"
  },
  "counters": {
    "databases": ${DB_COUNT},
    "tables": ${table_count},
    "checksums": ${checksum_count},
    "sequences": ${sequence_count},
    "extensions": ${ext_count},
    "switch_statements": ${SWITCH_COUNT},
    "rollback_probes": ${ROLLBACK_PROBE_COUNT}
  },
  "failure_reason": "${esc_reason}"
}
EOF
    cat > "$mf" <<EOF
# Cutover drill report

- Status: **${status}**
- Timestamp (UTC): ${ts}
- Source mode: \`${SOURCE_MODE}\`; target mode: \`${TARGET_MODE}\`
- Databases: $(printf '%s ' "${DBS[@]}")
- **production_supported=false** (small-scale local procedural drill evidence; not production certification)

## Checks

| Check | Result |
|---|---|
| Preflight (incl. extension preflight + require-quiesced) | ${PREFLIGHT_OK} |
| Source active writers found | ${ACTIVE_WRITERS_FOUND} |
| Migration | ${MIGRATION_OK} |
| Independent verification | ${VERIFY_OK} |
| Source unchanged | ${SOURCE_UNCHANGED} |
| Source serviceable (rollback) | ${SOURCE_SERVICEABLE} |
| Rollback ready | ${ROLLBACK_READY} |
| Simulated switch | ${SWITCH_SIMULATED} |
| Writes visible on target | ${WRITES_ON_TARGET_VISIBLE} |

## Timing (whole seconds)

- Preflight: ${PREFLIGHT_SECONDS}s
- Migration (dump/restore/verify inside migration tool): ${MIGRATION_SECONDS}s
- Independent verification: ${VERIFY_SECONDS}s
- Simulated switch: ${SWITCH_SECONDS}s
- Rollback probe: ${ROLLBACK_SECONDS}s
- Freeze-to-switch downtime: ${DOWNTIME_SECONDS}s
- RTO (freeze to verified switch; 0 when cutover did not complete): ${RTO_SECONDS}s (achieved=${RTO_ACHIEVED})
- RPO: ${RPO_ROWS} rows / ${RPO_SECONDS}s (drill source frozen; production depends on freeze/fencing)
- Total drill: ${TOTAL_SECONDS}s

## Counters

- Databases: ${DB_COUNT}; tables: ${table_count}; checksums: ${checksum_count}; sequences: ${sequence_count}; extensions: ${ext_count}
- Simulated switch statements: ${SWITCH_COUNT}; rollback probes: ${ROLLBACK_PROBE_COUNT}
- Extensions verified against target: ${EXTENSIONS_VERIFIED}

## Failure

${FAILURE_REASON:-none}
EOF
    cp -f "$SNAPSHOT_SRC_BEFORE" "$EVIDENCE_DIR/snapshot-source-before.txt" 2>/dev/null || true
    if [ -f "${SNAPSHOT_SRC_AFTER:-}" ]; then cp -f "$SNAPSHOT_SRC_AFTER" "$EVIDENCE_DIR/snapshot-source-after.txt" 2>/dev/null || true; fi
    if [ -f "$SNAPSHOT_TGT_BEFORE" ]; then cp -f "$SNAPSHOT_TGT_BEFORE" "$EVIDENCE_DIR/snapshot-target.txt" 2>/dev/null || true; fi
    if [ -f "${SNAPSHOT_TGT_AFTER:-}" ]; then cp -f "$SNAPSHOT_TGT_AFTER" "$EVIDENCE_DIR/snapshot-target-after-switch.txt" 2>/dev/null || true; fi
}

fail_rollback() { # reason status
    local reason=$1 status=$2
    FAILURE_REASON=$reason
    STATUS=$status
    RUN_FAILED=1
    warn "$reason"
    if [ "$DRY_RUN" -eq 0 ] && [ -n "$EVIDENCE_DIR" ]; then
        mkdir -p "$EVIDENCE_DIR" 2>/dev/null || true
        # Prove the source was retained/serviceable after a failure when a
        # pre-migration snapshot exists (read-only; never mutates source).
        if [ -n "$SNAPSHOT_SRC_BEFORE" ] && [ -s "$SNAPSHOT_SRC_BEFORE" ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
            if snapshot_all "$SNAPSHOT_SRC_AFTER" source 2>/dev/null; then
                if cmp -s "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER"; then
                    SOURCE_UNCHANGED=1
                else
                    SOURCE_UNCHANGED=0
                fi
            fi
            if source_psql "${DBS[0]}" -c "SELECT 1" >/dev/null 2>&1; then
                SOURCE_SERVICEABLE=1
                if [ "$SOURCE_UNCHANGED" -eq 1 ]; then
                    ROLLBACK_READY=1
                fi
            fi
        fi
        if [ -f "${MIGRATION_LOG:-}" ]; then cp -f "$MIGRATION_LOG" "$EVIDENCE_DIR/migration.log" 2>/dev/null || true; fi
        if [ -f "${PREFLIGHT_LOG:-}" ]; then cp -f "$PREFLIGHT_LOG" "$EVIDENCE_DIR/preflight.log" 2>/dev/null || true; fi
        if [ -f "${TARGET_LOG:-}" ]; then cp -f "$TARGET_LOG" "$EVIDENCE_DIR/target-server.log" 2>/dev/null || true; fi
        write_report "$status"
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        info "CUTOVER_DRILL_FAIL status=$status production_supported=false rollback_source_retained=1 reason=$(printf '%s' "$reason" | tr '\n' ' ')"
    else
        info "CUTOVER_DRILL_DRY_RUN_FAIL status=$status production_supported=false reason=$(printf '%s' "$reason" | tr '\n' ' ')"
    fi
    exit 1
}

# --- Preflight (dry-run path; no files/target created) ----------------------

T_START=$(now_epoch)
T_FREEZE=$T_START
T_PREFLIGHT_START=$T_START

if [ "$DRY_RUN" -eq 1 ]; then
    preflight_out=""
    preflight_rc=0
    set +e
    preflight_out=$(run_migration dry-run "" 2>&1)
    preflight_rc=$?
    set -e
    if [ "$preflight_rc" -ne 0 ]; then
        printf '%s\n' "$preflight_out" >&2
        fail_rollback "migration preflight (--dry-run --extension-preflight --require-quiesced) failed" "failed_preflight"
    fi
    case "$preflight_out" in
        *"dry-run: validation OK"*) ;;
        *) printf '%s\n' "$preflight_out" >&2; fail_rollback "migration preflight did not report validation OK" "failed_preflight" ;;
    esac
    T_PREFLIGHT_END=$(now_epoch)
    printf '%s\n' "$preflight_out"
    info "CUTOVER_DRILL_DRY_RUN_OK source_mode=$SOURCE_MODE target_mode=$TARGET_MODE databases=$DB_COUNT extension_preflight=ok require_quiesced=ok production_supported=false target_created=0"
    info "dry-run: would snapshot source (tables/checksums/sequences/extensions), migrate via $(basename "$MIG_SCRIPT"), independently verify target, simulate switch/rollback probes, and write JSON/Markdown evidence to $EVIDENCE_DIR"
    exit 0
fi

# --- Live run: prepare private work/evidence dirs ---------------------------

if [ -e "$WORK_DIR" ]; then
    if [ ! -d "$WORK_DIR" ] || [ -L "$WORK_DIR" ]; then
        die "refusing non-directory/symlink --work-dir: $WORK_DIR"
    fi
    if [ -n "$(ls -A -- "$WORK_DIR" 2>/dev/null)" ]; then
        die "refusing non-empty --work-dir: $WORK_DIR (choose a new/empty directory)"
    fi
else
    mkdir -p "$WORK_DIR"
    WORK_DIR_CREATED=1
fi
if [ ! -w "$WORK_DIR" ]; then
    die "--work-dir is not writable: $WORK_DIR"
fi
mkdir -p "$EVIDENCE_DIR"
if [ ! -w "$EVIDENCE_DIR" ]; then
    die "--evidence-dir is not writable: $EVIDENCE_DIR"
fi
PREFLIGHT_LOG="$EVIDENCE_DIR/preflight.log"
MIGRATION_LOG="$EVIDENCE_DIR/migration.log"
TARGET_LOG="$WORK_DIR/target-server.log"
SNAPSHOT_SRC_BEFORE="$EVIDENCE_DIR/snapshot-source-before.txt"
SNAPSHOT_SRC_AFTER="$WORK_DIR/snapshot-source-after.txt"
SNAPSHOT_TGT_BEFORE="$EVIDENCE_DIR/snapshot-target.txt"
SNAPSHOT_TGT_AFTER="$WORK_DIR/snapshot-target-after-switch.txt"

# 1. Migration preflight dry-run (fail-closed; no target created).
if ! run_migration dry-run "$PREFLIGHT_LOG"; then
    tail -n 20 "$PREFLIGHT_LOG" >&2 || true
    fail_rollback "migration preflight (--dry-run --extension-preflight --require-quiesced) failed" "failed_preflight"
fi
if ! grep -q "dry-run: validation OK" "$PREFLIGHT_LOG"; then
    tail -n 20 "$PREFLIGHT_LOG" >&2 || true
    fail_rollback "migration preflight did not report validation OK" "failed_preflight"
fi
PREFLIGHT_OK=1
# Count source extensions reported by the migration preflight (verified ok).
EXTENSIONS_VERIFIED=$(sed -n 's/.*preflight_ok=\([0-9][0-9]*\).*/\1/p' "$PREFLIGHT_LOG" | head -n 1)
EXTENSIONS_VERIFIED=${EXTENSIONS_VERIFIED:-0}
T_PREFLIGHT_END=$(now_epoch)

# 2. Cutover-level active-writer check before snapshotting/migrating.
QUIESCE_SQL="SELECT (SELECT count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND xact_start IS NOT NULL) || '|' || (SELECT count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND state = 'active')"
for db in "${DBS[@]}"; do
    if ! qraw=$(source_psql "$db" -c "$QUIESCE_SQL" 2>&1); then
        fail_rollback "could not check source active writers in database '$db': $(first_line "$qraw")" "failed_preflight"
    fi
    qraw=$(printf '%s' "$qraw" | tr -d '\r' | sed -n '1p')
    q_open=${qraw%%|*}
    q_active=${qraw#*|}
    case "$q_open" in ''|*[!0-9]*) fail_rollback "unexpected source open-transaction count '$q_open' in database '$db'" "failed_preflight" ;; esac
    case "$q_active" in ''|*[!0-9]*) fail_rollback "unexpected source active-backend count '$q_active' in database '$db'" "failed_preflight" ;; esac
    if [ "$q_open" -ne 0 ] || [ "$q_active" -ne 0 ]; then
        ACTIVE_WRITERS_FOUND=$((ACTIVE_WRITERS_FOUND + q_open + q_active))
    fi
done
if [ "$ACTIVE_WRITERS_FOUND" -ne 0 ]; then
    fail_rollback "source is not quiesced: active writers/open transactions detected (count=$ACTIVE_WRITERS_FOUND); revoke writes/stop clients and rerun --require-quiesced" "failed_preflight"
fi
info "cutover: source quiesced (no other open transactions or active client backends detected)"

# Snapshot helper: writes deterministic lines for each --db.
TABLES_LIST_SQL="SELECT quote_ident(schemaname) || '.' || quote_ident(tablename) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema','pg_toast') ORDER BY 1"
SEQS_LIST_SQL="SELECT quote_ident(schemaname) || '.' || quote_ident(sequencename) FROM pg_sequences WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1"
snapshot_db() { # db file psql_kind
    local db=$1 file=$2 kind=$3 tables tbl seqs seq q out
    printf '== database=%s ==\n' "$db" >> "$file"
    if ! tables=$(source_or_target_psql "$kind" "$db" -c "$TABLES_LIST_SQL" 2>&1); then
        return 1
    fi
    while IFS= read -r tbl; do
        [ -n "$tbl" ] || continue
        if ! q=$(source_or_target_psql "$kind" "$db" -c "SELECT count(*) || '|' || coalesce(md5(string_agg(t::text, E'\\n' ORDER BY t::text)), 'empty') FROM ${tbl} t" 2>&1); then
            printf '%s\n' "$q" >&2
            return 1
        fi
        printf 'table|%s|%s|%s\n' "$db" "$tbl" "$q" >> "$file"
    done <<EOF
$tables
EOF
    if ! seqs=$(source_or_target_psql "$kind" "$db" -c "$SEQS_LIST_SQL" 2>&1); then
        return 1
    fi
    while IFS= read -r seq; do
        [ -n "$seq" ] || continue
        if ! q=$(source_or_target_psql "$kind" "$db" -c "SELECT last_value || '|' || is_called FROM ${seq}" 2>&1); then
            printf '%s\n' "$q" >&2
            return 1
        fi
        printf 'sequence|%s|%s|%s\n' "$db" "$seq" "$q" >> "$file"
    done <<EOF
$seqs
EOF
    if ! out=$(source_or_target_psql "$kind" "$db" -c "SELECT 'extension|' || extname || '|' || extversion FROM pg_extension ORDER BY 1" 2>&1); then
        return 1
    fi
    if [ -n "$out" ]; then
        printf '%s\n' "$out" | sed "s/^extension|/extension|${db}|/" >> "$file"
    fi
    return 0
}

source_or_target_psql() { # kind db args...
    local kind=$1 db=$2; shift 2
    if [ "$kind" = "source" ]; then
        source_psql "$db" "$@"
    else
        target_psql "$db" "$@"
    fi
}

snapshot_all() { # file kind
    local file=$1 kind=$2 db
    : > "$file"
    for db in "${DBS[@]}"; do
        if ! snapshot_db "$db" "$file" "$kind"; then
            return 1
        fi
    done
    return 0
}

# 3. Source snapshot before migration.
if ! snapshot_all "$SNAPSHOT_SRC_BEFORE" source; then
    fail_rollback "failed to snapshot source before migration" "failed_preflight"
fi

# 4. Live migration (wrapped; source never modified).
T_MIGRATION_START=$(now_epoch)
if ! run_migration live "$MIGRATION_LOG"; then
    T_MIGRATION_END=$(now_epoch)
    tail -n 20 "$MIGRATION_LOG" >&2 || true
    fail_rollback "migration failed (source retained unchanged; see migration.log)" "failed_migration_rollback_source_retained"
fi
T_MIGRATION_END=$(now_epoch)
MIGRATION_OK=1
if ! grep -qE '(LOGICAL_UPGRADE_OK|NATIVE_PG_MIGRATE_OK)' "$MIGRATION_LOG"; then
    fail_rollback "migration exited 0 without its OK summary line" "failed_migration_rollback_source_retained"
fi
info "cutover: migration completed in $((T_MIGRATION_END - T_MIGRATION_START))s"

# 5. Independent target verification against source snapshot.
T_VERIFY_START=$(now_epoch)
if ! start_target_server "$TARGET_LOG"; then
    tail -n 20 "$TARGET_LOG" >&2 || true
    fail_rollback "failed to start migrated target privately for verification" "failed_verification_rollback_source_retained"
fi
if ! snapshot_all "$SNAPSHOT_TGT_BEFORE" target; then
    fail_rollback "failed to snapshot migrated target" "failed_verification_rollback_source_retained"
fi
if ! snapshot_all "$SNAPSHOT_SRC_AFTER" source; then
    fail_rollback "failed to re-snapshot source after migration" "failed_verification_rollback_source_retained"
fi
if ! cmp -s "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER"; then
    diff -u "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER" >&2 || true
    fail_rollback "source changed during migration (freeze/fencing failure); source retained but not unchanged" "failed_source_mutated"
fi
SOURCE_UNCHANGED=1

grep -E '^(table|sequence)\|' "$SNAPSHOT_SRC_BEFORE" > "$WORK_DIR/cmp-src-data.txt" || true
grep -E '^(table|sequence)\|' "$SNAPSHOT_TGT_BEFORE" > "$WORK_DIR/cmp-tgt-data.txt" || true
if ! cmp -s "$WORK_DIR/cmp-src-data.txt" "$WORK_DIR/cmp-tgt-data.txt"; then
    diff -u "$WORK_DIR/cmp-src-data.txt" "$WORK_DIR/cmp-tgt-data.txt" >&2 || true
    fail_rollback "target verification failed: table row counts/checksums or sequence values differ from source" "failed_verification_rollback_source_retained"
fi
sed -n 's/^extension|\([^|]*\)|\([^|]*\)|.*/\1|\2/p' "$SNAPSHOT_SRC_BEFORE" | sort > "$WORK_DIR/cmp-src-ext.txt"
sed -n 's/^extension|\([^|]*\)|\([^|]*\)|.*/\1|\2/p' "$SNAPSHOT_TGT_BEFORE" | sort > "$WORK_DIR/cmp-tgt-ext.txt"
if ! cmp -s "$WORK_DIR/cmp-src-ext.txt" "$WORK_DIR/cmp-tgt-ext.txt"; then
    diff -u "$WORK_DIR/cmp-src-ext.txt" "$WORK_DIR/cmp-tgt-ext.txt" >&2 || true
    fail_rollback "target verification failed: extension names differ from source" "failed_verification_rollback_source_retained"
fi
if [ "$SIMULATE_VERIFY_FAILURE" -eq 1 ]; then
    fail_rollback "simulated verification failure (--simulate-verification-failure): rollback path exercised; source retained unchanged" "failed_verification_rollback_source_retained"
fi
VERIFY_OK=1
T_VERIFY_END=$(now_epoch)
info "cutover: independent target verification passed (tables/checksums/sequences/extensions); source unchanged"

# 6. Simulated application switch: writes go to verified target only.
T_SWITCH_START=$(now_epoch)
if [ "$SWITCH_COUNT" -gt 0 ]; then
    si=0
    while [ "$si" -lt "$SWITCH_COUNT" ]; do
        sql=${SWITCH_SQLS[$si]}
        if ! out=$(target_psql "${DBS[0]}" -c "$sql" 2>&1); then
            T_SWITCH_END=$(now_epoch)
            fail_rollback "simulated application switch SQL failed on target: $(first_line "$out")" "failed_switch_rollback_source_retained"
        fi
        si=$((si + 1))
    done
    SWITCH_SIMULATED=1
    if ! snapshot_all "$SNAPSHOT_TGT_AFTER" target; then
        fail_rollback "failed to snapshot target after simulated switch" "failed_switch_rollback_source_retained"
    fi
    if ! cmp -s "$SNAPSHOT_TGT_BEFORE" "$SNAPSHOT_TGT_AFTER"; then
        WRITES_ON_TARGET_VISIBLE=1
    fi
    T_SWITCH_END=$(now_epoch)
fi

# 7. Rollback path probes: source still serviceable and unchanged.
T_ROLLBACK_START=$(now_epoch)
if ! snapshot_all "$SNAPSHOT_SRC_AFTER" source; then
    fail_rollback "failed to re-snapshot source after simulated switch" "failed_rollback_check"
fi
if ! cmp -s "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER"; then
    diff -u "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER" >&2 || true
    fail_rollback "source changed after simulated switch (rollback source no longer unchanged)" "failed_rollback_check"
fi
SOURCE_UNCHANGED=1
if ! source_psql "${DBS[0]}" -c "SELECT 1" >/dev/null 2>&1; then
    fail_rollback "source is not serviceable after cutover simulation" "failed_rollback_check"
fi
if [ "$ROLLBACK_PROBE_COUNT" -gt 0 ]; then
    ri=0
    while [ "$ri" -lt "$ROLLBACK_PROBE_COUNT" ]; do
        sql=${ROLLBACK_PROBES[$ri]}
        if ! out=$(source_psql "${DBS[0]}" -c "$sql" 2>&1); then
            fail_rollback "rollback probe failed on source: $(first_line "$out")" "failed_rollback_check"
        fi
        ri=$((ri + 1))
    done
fi
if ! snapshot_all "$SNAPSHOT_SRC_AFTER" source; then
    fail_rollback "failed to re-snapshot source after rollback probes" "failed_rollback_check"
fi
if ! cmp -s "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER"; then
    diff -u "$SNAPSHOT_SRC_BEFORE" "$SNAPSHOT_SRC_AFTER" >&2 || true
    fail_rollback "rollback probes mutated source (probes must be read-only)" "failed_rollback_check"
fi
SOURCE_SERVICEABLE=1
ROLLBACK_READY=1
T_ROLLBACK_END=$(now_epoch)
if [ "$T_SWITCH_END" -eq 0 ]; then T_SWITCH_END=$(now_epoch); fi

stop_target_server

STATUS="passed"
FAILURE_REASON=""
cp -f "$PREFLIGHT_LOG" "$EVIDENCE_DIR/preflight.log" 2>/dev/null || true
cp -f "$MIGRATION_LOG" "$EVIDENCE_DIR/migration.log" 2>/dev/null || true
cp -f "$TARGET_LOG" "$EVIDENCE_DIR/target-server.log" 2>/dev/null || true
write_report "$STATUS"
info "CUTOVER_DRILL_OK status=passed production_supported=false source_mode=$SOURCE_MODE target_mode=$TARGET_MODE databases=$DB_COUNT rto_seconds=$RTO_SECONDS downtime_seconds=$DOWNTIME_SECONDS rpo_rows=$RPO_ROWS switch_simulated=$SWITCH_SIMULATED writes_visible_on_target=$WRITES_ON_TARGET_VISIBLE rollback_ready=$ROLLBACK_READY evidence=$EVIDENCE_DIR"
