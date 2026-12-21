#!/usr/bin/env bash
# logical_drill.sh — disposable or guarded-existing logical replication drill
# for the analytical-replica wedge: native PostgreSQL 18 source/publisher ->
# pgrust target/subscriber (or a native target only for harness self-checks).
#
# Modes:
#   logical             CREATE PUBLICATION on the native PG18 source and
#                       CREATE SUBSCRIPTION on the target; tests initial table
#                       sync, INSERT/UPDATE/DELETE, row-level checksums,
#                       sequence-state and DDL caveats (DDL is not replicated;
#                       manual DDL on the target is followed by a tagged row).
#   snapshot-fallback   Documented non-replicating fallback using official PG18
#                       pg_dump --data-only (schema DDL created identically on
#                       both sides) + psql into the target, stale-delta
#                       observation, refresh, and manual DDL + refresh.
#
# Safety:
#   - Disposable clusters are created under a private mktemp directory in
#     --work-dir with non-default ports, listen_addresses=127.0.0.1, trust
#     auth for the local postgres user, and removed on exit unless --keep.
#   - Existing instances are never modified unless the schema name starts
#     with "pgrust_drill_" (and existing databases must also start with that
#     prefix). Only objects created by this run are dropped at cleanup; the
#     script refuses if the target schema/publication/subscription already
#     exist. It never creates or drops databases.
#   - Passwords are never printed or passed in argv. For password-protected
#     publishers, pass --source-passfile/PGPASSFILE (mode 0600) and the path
#     is embedded in the subscription conninfo as passfile=...; the password
#     itself is never placed in SQL, argv, logs or the report.
#
# Output: progress/diagnostics go to stderr. A single machine-readable JSON
# report is written to stdout (and to --report FILE, and kept under --keep).
#
# Exit codes: 0 PASS, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
PREFIX="pgrust_drill_"
RUN_ID="" # set after parsing? run id is deterministic per invocation

MODE=${LOGICAL_DRILL_MODE:-logical}
TARGET_FLAVOR=${LOGICAL_TARGET_FLAVOR:-pgrust}
PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_BIN=${PGRUST_BIN:-}
PGRUST_POSTGRES=${PGRUST_POSTGRES:-}
PGRUST_INITDB=${PGRUST_INITDB:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${REPL_WORK_DIR:-${TMPDIR:-/tmp}}
KEEP=0
DRY_RUN=0
TIMEOUT=${REPL_TIMEOUT:-90}
REPORT_FILE=${REPL_REPORT_FILE:-}

SOURCE_MODE=${REPL_SOURCE_MODE:-auto}
TARGET_MODE=${REPL_TARGET_MODE:-auto}
SOURCE_HOST=${REPL_SOURCE_HOST:-}
SOURCE_PORT=${REPL_SOURCE_PORT:-}
SOURCE_USER=${REPL_SOURCE_USER:-}
SOURCE_DB=${REPL_SOURCE_DB:-}
SOURCE_PASSFILE=${REPL_SOURCE_PASSFILE:-}
TARGET_HOST=${REPL_TARGET_HOST:-}
TARGET_PORT=${REPL_TARGET_PORT:-}
TARGET_USER=${REPL_TARGET_USER:-}
TARGET_DB=${REPL_TARGET_DB:-}
TARGET_PASSFILE=${REPL_TARGET_PASSFILE:-}
SCHEMA=${LOGICAL_SCHEMA:-}

# Resolved values.
SOURCE_PORT_USE=""
TARGET_PORT_USE=""
SOURCE_HOST_USE=""
TARGET_HOST_USE=""
SOURCE_USER_USE=""
TARGET_USER_USE=""
SOURCE_DB_USE=""
TARGET_DB_USE=""
SOURCE_PASSFILE_USE=""
TARGET_PASSFILE_USE=""
PG_PSQL=""
PG_POSTGRES=""
PG_INITDB=""
PG_DUMP=""
PGRUST_POSTGRES_PATH=""
PGRUST_INITDB_PATH=""
PGRUST_SHARE_DIR=""
PUB=""
SUB=""
SLOT=""

RUN_DIR=""
SOCKET_DIR=""
SOURCE_DATA=""
SOURCE_SOCK=""
TARGET_DATA=""
TARGET_SOCK=""
SOURCE_LOG=""
TARGET_LOG=""
STARTED_SOURCE_PID=""
STARTED_TARGET_PID=""
CREATED_SOURCE_SCHEMA=0
CREATED_TARGET_SCHEMA=0
CREATED_PUBLICATION=0
CREATED_SUBSCRIPTION=0
REPORT_ENABLED=0
FINAL_STATUS="FAIL"
FINAL_EXIT=""
ERROR_MESSAGE=""
START_EPOCH=""
START_UTC=""
CLEANUP_DETAIL=""
RUN_DIR_REMOVED=0
RUN_DIR_KEPT=0
EXISTING_OBJECTS_CLEANED=1

SOURCE_VERSION_NUM=""
SOURCE_VERSION=""
SOURCE_VERSION_LINE=""
TARGET_VERSION_NUM=""
TARGET_VERSION=""
TARGET_VERSION_LINE=""
INITIAL_SOURCE_CHECKSUM=""
INITIAL_TARGET_CHECKSUM=""
DML_SOURCE_CHECKSUM=""
DML_TARGET_CHECKSUM=""
DDL_SOURCE_CHECKSUM=""
DDL_TARGET_CHECKSUM=""
FINAL_SOURCE_CHECKSUM=""
FINAL_TARGET_CHECKSUM=""
SEQ_SOURCE_STATE=""
SEQ_TARGET_STATE=""
SEQ_DIVERGED="false"
DDL_TARGET_HAD_COLUMN=""
DDL_MANUAL_APPLIED="false"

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

usage() {
    cat <<'EOF'
Usage: logical_drill.sh [options]

Logical replication drill for the analytical-replica wedge. By default it
creates a disposable official PostgreSQL 18 source (wal_level=logical),
starts a disposable pgrust target, creates the same test schema/table/sequence
on both, creates a publication on the source and a subscription on the target,
waits for initial table sync, then applies INSERT/UPDATE/DELETE on the source
and verifies row-level checksums on the target. It records sequence-state and
DDL caveats (DDL is not replicated automatically; after a manual ALTER TABLE on
the target, a tagged row is replicated and verified).

Use --mode snapshot-fallback for the documented non-replicating fallback
(official PG18 pg_dump --data-only snapshot restored into the target via psql,
stale-target delta observation, refresh, and manual DDL + refresh).

Options:
  --mode logical|snapshot-fallback
                          Drill mode (default logical).
  --target-flavor pgrust|native
                          Target server flavor (default pgrust). native is for
                          harness self-checks/reference only and is not
                          evidence for pgrust compatibility.
  --schema NAME           Test schema name. Must start with "pgrust_drill_"
                          and contain only lower-case [a-z0-9_]. Default:
                          pgrust_drill_<UTCstamp>_<pid> (lower-case).
  --source-mode auto|disposable|existing
                          Source mode (default auto: existing if source host
                          or database is provided via flags/env, else
                          disposable).
  --target-mode auto|disposable|existing
                          Target mode (default auto, same rule).
  --existing-source       Shorthand for --source-mode existing.
  --existing-target       Shorthand for --target-mode existing.

Source connection (existing mode or env REPL_SOURCE_*):
  --source-host HOST      Host or socket directory (default 127.0.0.1).
  --source-port PORT      Port (default 5432; disposable default 55440).
  --source-user USER      User (default PGUSER or postgres).
  --source-db DB          Database (REQUIRED in existing mode; name must
                          start with "pgrust_drill_"; disposable uses
                          "postgres").
  --source-passfile FILE  Password file (mode 0600, absolute path recommended)
                          used by psql as PGPASSFILE and embedded in the
                          subscription conninfo as passfile=... . The password
                          is never placed in SQL/argv/report.

Target connection (existing mode or env REPL_TARGET_*):
  --target-host HOST      Host/socket directory (default 127.0.0.1).
  --target-port PORT      Port (default 5432; disposable default 55441).
  --target-user USER      User (default PGUSER or postgres).
  --target-db DB          Database (REQUIRED in existing mode; name must
                          start with "pgrust_drill_"; disposable uses
                          "postgres").
  --target-passfile FILE  Password file for psql connections to the target.

Tools:
  --pg-bin DIR            Official PostgreSQL 18 binaries (or PG_BIN):
                          psql always; initdb+postgres for disposable source
                          or --target-flavor native; pg_dump for
                          snapshot-fallback. Must not be pgrust binaries.
  --pgrust-bin DIR        pgrust postgres+initdb directory (or
                          PGRUST_BIN_DIR); required for disposable pgrust
                          target. Alias --pgrust-postgres/--pgrust-initdb.
  --pgrust-postgres FILE  Explicit pgrust postgres binary (or PGRUST_POSTGRES
                          / PGRUST_BIN when it is a file).
  --pgrust-initdb FILE    Explicit pgrust initdb (or PGRUST_INITDB).
  --pgrust-share-dir DIR  pgrust share/ directory with postgres.bki (or
                          PGRUST_PGSHAREDIR; default searches beside binary).

Execution:
  --report FILE           Write the JSON report to FILE (in addition to
                          stdout); parent directory must exist.
  --work-dir DIR          Writable directory for the disposable run directory
                          (or REPL_WORK_DIR; default TMPDIR or /tmp).
  --timeout SECONDS       Readiness/catch-up timeout (default REPL_TIMEOUT or
                          90).
  --keep                  Keep the disposable run directory, logs, report
                          copy and short /tmp socket directory after stopping
                          servers. For existing instances, owned test objects
                          are still cleaned up to avoid orphan replication
                          slots; use --report to archive evidence.
  --dry-run, --check      Validate options, tools, versions, connectivity
                          (read-only) and object-name guards, then exit without
                          creating schemas, objects, servers or temporary dirs.
  -h, --help              Show this help.

Safety rules enforced:
  - Disposable source/target clusters use private Unix sockets, non-default
    ports (5432 is refused), listen_addresses=127.0.0.1 and trust auth.
  - Existing source/target databases and the test schema must start with
    "pgrust_drill_". The script refuses if the schema, publication or
    subscription already exists and only drops objects it created.
  - Cleanup runs on success, failure and signals; --keep only preserves the
    local temporary directory (servers are stopped).

Exit codes: 0 PASS, 1 runtime/validation error, 2 usage error.
EOF
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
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

conninfo_value() {
    local v=$1
    case "$v" in
        *[[:space:][:backslash:]\']*)
            v=$(printf '%s' "$v" | sed "s/\\\\/\\\\\\\\/g; s/'/\\\\'/g")
            printf "'%s'" "$v"
            ;;
        *)
            printf '%s' "$v"
            ;;
    esac
}

sql_literal() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)
            need_value "$1" "$#"
            MODE=$2
            shift 2
            ;;
        --mode=*)
            MODE=${1#*=}
            shift
            ;;
        --target-flavor)
            need_value "$1" "$#"
            TARGET_FLAVOR=$2
            shift 2
            ;;
        --target-flavor=*)
            TARGET_FLAVOR=${1#*=}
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
        --source-mode)
            need_value "$1" "$#"
            SOURCE_MODE=$2
            shift 2
            ;;
        --source-mode=*)
            SOURCE_MODE=${1#*=}
            shift
            ;;
        --target-mode)
            need_value "$1" "$#"
            TARGET_MODE=$2
            shift 2
            ;;
        --target-mode=*)
            TARGET_MODE=${1#*=}
            shift
            ;;
        --existing-source)
            SOURCE_MODE=existing
            shift
            ;;
        --existing-target)
            TARGET_MODE=existing
            shift
            ;;
        --source-host|--host)
            need_value "$1" "$#"
            SOURCE_HOST=$2
            shift 2
            ;;
        --source-host=*|--host=*)
            SOURCE_HOST=${1#*=}
            shift
            ;;
        --source-port)
            need_value "$1" "$#"
            SOURCE_PORT=$2
            shift 2
            ;;
        --source-port=*)
            SOURCE_PORT=${1#*=}
            shift
            ;;
        --source-user)
            need_value "$1" "$#"
            SOURCE_USER=$2
            shift 2
            ;;
        --source-user=*)
            SOURCE_USER=${1#*=}
            shift
            ;;
        --source-db)
            need_value "$1" "$#"
            SOURCE_DB=$2
            shift 2
            ;;
        --source-db=*)
            SOURCE_DB=${1#*=}
            shift
            ;;
        --source-passfile)
            need_value "$1" "$#"
            SOURCE_PASSFILE=$2
            shift 2
            ;;
        --source-passfile=*)
            SOURCE_PASSFILE=${1#*=}
            shift
            ;;
        --target-host)
            need_value "$1" "$#"
            TARGET_HOST=$2
            shift 2
            ;;
        --target-host=*)
            TARGET_HOST=${1#*=}
            shift
            ;;
        --target-port)
            need_value "$1" "$#"
            TARGET_PORT=$2
            shift 2
            ;;
        --target-port=*)
            TARGET_PORT=${1#*=}
            shift
            ;;
        --target-user)
            need_value "$1" "$#"
            TARGET_USER=$2
            shift 2
            ;;
        --target-user=*)
            TARGET_USER=${1#*=}
            shift
            ;;
        --target-db)
            need_value "$1" "$#"
            TARGET_DB=$2
            shift 2
            ;;
        --target-db=*)
            TARGET_DB=${1#*=}
            shift
            ;;
        --target-passfile)
            need_value "$1" "$#"
            TARGET_PASSFILE=$2
            shift 2
            ;;
        --target-passfile=*)
            TARGET_PASSFILE=${1#*=}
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
        --pgrust-initdb)
            need_value "$1" "$#"
            PGRUST_INITDB=$2
            shift 2
            ;;
        --pgrust-initdb=*)
            PGRUST_INITDB=${1#*=}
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

case "$MODE" in
    logical|snapshot-fallback) ;;
    *) usage_error "--mode must be logical or snapshot-fallback (got '$MODE')" ;;
esac
case "$TARGET_FLAVOR" in
    pgrust|native) ;;
    *) usage_error "--target-flavor must be pgrust or native (got '$TARGET_FLAVOR')" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer number of seconds" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be at least 1 second"
fi

SOURCE_MODE_INPUT=$SOURCE_MODE
TARGET_MODE_INPUT=$TARGET_MODE
case "$SOURCE_MODE" in
    auto)
        if [ -n "$SOURCE_HOST" ] || [ -n "$SOURCE_DB" ]; then
            SOURCE_MODE=existing
        else
            SOURCE_MODE=disposable
        fi
        ;;
    disposable|existing) ;;
    *) usage_error "--source-mode must be auto, disposable or existing (got '$SOURCE_MODE_INPUT')" ;;
esac
case "$TARGET_MODE" in
    auto)
        if [ -n "$TARGET_HOST" ] || [ -n "$TARGET_DB" ]; then
            TARGET_MODE=existing
        else
            TARGET_MODE=disposable
        fi
        ;;
    disposable|existing) ;;
    *) usage_error "--target-mode must be auto, disposable or existing (got '$TARGET_MODE_INPUT')" ;;
esac

RUN_ID=$(date -u +%Y%m%d%H%M%S)_$$
if [ -z "$SCHEMA" ]; then
    SCHEMA="${PREFIX}${RUN_ID}"
fi
case "$SCHEMA" in
    "${PREFIX}"*) ;;
    *) usage_error "--schema must start with '$PREFIX' (got '$SCHEMA')" ;;
esac
if ! is_valid_ident "$SCHEMA"; then
    usage_error "--schema must be a valid unquoted identifier [a-z_][a-z0-9_]* (got '$SCHEMA')"
fi
case "$SCHEMA" in
    *[!a-z0-9_]*) usage_error "--schema must be lower-case [a-z0-9_] because derived replication slot names require lower-case (got '$SCHEMA')" ;;
esac
if [ "${#SCHEMA}" -gt 55 ]; then
    usage_error "--schema is too long (max 55 chars so derived publication/subscription/slot names fit 63 bytes): ${#SCHEMA}"
fi
PUB="${SCHEMA}_pub"
SUB="${SCHEMA}_sub"
SLOT="${SCHEMA}_slot"

if [ "$SOURCE_MODE" = existing ]; then
    SOURCE_HOST_USE=${SOURCE_HOST:-127.0.0.1}
    SOURCE_PORT_USE=${SOURCE_PORT:-5432}
    SOURCE_USER_USE=${SOURCE_USER:-${PGUSER:-postgres}}
    if [ -z "$SOURCE_DB" ]; then
        usage_error "existing source requires --source-db/REPL_SOURCE_DB (name must start with '$PREFIX')"
    fi
    SOURCE_DB_USE=$SOURCE_DB
    case "$SOURCE_DB_USE" in
        "${PREFIX}"*) ;;
        *) usage_error "existing source database must start with '$PREFIX' (got '$SOURCE_DB_USE'); refusing to touch a non-test database" ;;
    esac
    if ! is_valid_ident "$SOURCE_DB_USE"; then
        usage_error "existing source database name must be a simple identifier (got '$SOURCE_DB_USE')"
    fi
    SOURCE_PASSFILE_USE=$SOURCE_PASSFILE
else
    if [ -n "$SOURCE_DB" ] && [ "$SOURCE_DB" != "postgres" ]; then
        usage_error "disposable source uses database 'postgres'; omit --source-db or use --source-mode existing"
    fi
    if [ -n "$SOURCE_USER" ] && [ "$SOURCE_USER" != "postgres" ]; then
        usage_error "disposable source uses superuser 'postgres'; omit --source-user or use --source-mode existing"
    fi
    if [ -n "$SOURCE_HOST" ] && [ "$SOURCE_HOST" != "127.0.0.1" ]; then
        usage_error "disposable source listens on 127.0.0.1 only; omit --source-host or use --source-mode existing"
    fi
    SOURCE_HOST_USE=127.0.0.1
    SOURCE_PORT_USE=${SOURCE_PORT:-55440}
    SOURCE_USER_USE=postgres
    SOURCE_DB_USE=postgres
    SOURCE_PASSFILE_USE=""
fi

if [ "$TARGET_MODE" = existing ]; then
    TARGET_HOST_USE=${TARGET_HOST:-127.0.0.1}
    TARGET_PORT_USE=${TARGET_PORT:-5432}
    TARGET_USER_USE=${TARGET_USER:-${PGUSER:-postgres}}
    if [ -z "$TARGET_DB" ]; then
        usage_error "existing target requires --target-db/REPL_TARGET_DB (name must start with '$PREFIX')"
    fi
    TARGET_DB_USE=$TARGET_DB
    case "$TARGET_DB_USE" in
        "${PREFIX}"*) ;;
        *) usage_error "existing target database must start with '$PREFIX' (got '$TARGET_DB_USE'); refusing to touch a non-test database" ;;
    esac
    if ! is_valid_ident "$TARGET_DB_USE"; then
        usage_error "existing target database name must be a simple identifier (got '$TARGET_DB_USE')"
    fi
    TARGET_PASSFILE_USE=$TARGET_PASSFILE
else
    if [ -n "$TARGET_DB" ] && [ "$TARGET_DB" != "postgres" ]; then
        usage_error "disposable target uses database 'postgres'; omit --target-db or use --target-mode existing"
    fi
    if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "postgres" ]; then
        usage_error "disposable target uses superuser 'postgres'; omit --target-user or use --target-mode existing"
    fi
    if [ -n "$TARGET_HOST" ] && [ "$TARGET_HOST" != "127.0.0.1" ]; then
        usage_error "disposable target listens on 127.0.0.1 only; omit --target-host or use --target-mode existing"
    fi
    TARGET_HOST_USE=127.0.0.1
    TARGET_PORT_USE=${TARGET_PORT:-55441}
    TARGET_USER_USE=postgres
    TARGET_DB_USE=postgres
    TARGET_PASSFILE_USE=""
fi

# Validate ports for disposable listeners (existing ports need not be free).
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
if [ "$SOURCE_MODE" = disposable ]; then
    validate_disposable_port source "$SOURCE_PORT_USE"
fi
if [ "$TARGET_MODE" = disposable ]; then
    validate_disposable_port target "$TARGET_PORT_USE"
fi
if [ "$SOURCE_MODE" = disposable ] && [ "$TARGET_MODE" = disposable ] && [ "$SOURCE_PORT_USE" = "$TARGET_PORT_USE" ]; then
    usage_error "disposable source and target ports must differ (both $SOURCE_PORT_USE)"
fi
if [ "$SOURCE_MODE" = existing ] && [ "$TARGET_MODE" = existing ]; then
    if [ "$SOURCE_HOST_USE" = "$TARGET_HOST_USE" ] && [ "$SOURCE_PORT_USE" = "$TARGET_PORT_USE" ] && [ "$SOURCE_DB_USE" = "$TARGET_DB_USE" ]; then
        usage_error "source and target resolve to the same existing instance/database; refusing"
    fi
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
    local label=$1 path=$2 required=$3 version_line major
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        if [ "$required" -eq 1 ]; then
            die "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable (set --pg-bin/PG_BIN; pgrust tarballs do not ship PostgreSQL backup/dump tools)"
        fi
        return 1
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
    return 0
}

resolve_pgrust_tools() {
    local pgdir
    if [ -n "$PGRUST_BIN_DIR" ]; then
        if [ -z "$PGRUST_POSTGRES" ] && [ -z "$PGRUST_BIN" ]; then
            PGRUST_POSTGRES="$PGRUST_BIN_DIR/postgres"
        fi
        if [ -z "$PGRUST_INITDB" ]; then
            PGRUST_INITDB="$PGRUST_BIN_DIR/initdb"
        fi
    fi
    if [ -z "$PGRUST_POSTGRES" ] && [ -n "$PGRUST_BIN" ]; then
        if [ -d "$PGRUST_BIN" ]; then
            PGRUST_POSTGRES="$PGRUST_BIN/postgres"
            if [ -z "$PGRUST_INITDB" ]; then
                PGRUST_INITDB="$PGRUST_BIN/initdb"
            fi
        else
            PGRUST_POSTGRES=$PGRUST_BIN
        fi
    fi
    if [ -z "$PGRUST_POSTGRES" ] && command -v pgrust-postgres >/dev/null 2>&1; then
        PGRUST_POSTGRES=$(command -v pgrust-postgres)
    fi
    if [ -n "$PGRUST_POSTGRES" ] && [ -x "$PGRUST_POSTGRES" ]; then
        PGRUST_POSTGRES_PATH=$PGRUST_POSTGRES
        pgdir=$(dirname "$PGRUST_POSTGRES_PATH")
        if [ -z "$PGRUST_INITDB" ] && [ -x "$pgdir/initdb" ]; then
            PGRUST_INITDB="$pgdir/initdb"
        fi
    fi
    if [ -n "$PGRUST_INITDB" ] && [ -x "$PGRUST_INITDB" ]; then
        PGRUST_INITDB_PATH=$PGRUST_INITDB
    fi
    if [ -n "$PGRUST_PGSHAREDIR" ]; then
        if [ -f "$PGRUST_PGSHAREDIR/postgres.bki" ]; then
            PGRUST_SHARE_DIR=$PGRUST_PGSHAREDIR
        fi
    elif [ -n "$PGRUST_POSTGRES_PATH" ]; then
        pgdir=$(dirname "$PGRUST_POSTGRES_PATH")
        if [ -f "$pgdir/share/postgres.bki" ]; then
            PGRUST_SHARE_DIR="$pgdir/share"
        elif [ -f "$pgdir/../share/postgresql/postgres.bki" ]; then
            PGRUST_SHARE_DIR="$pgdir/../share/postgresql"
        fi
    fi
}

check_pgrust_binary() {
    local label=$1 path=$2 version_line major
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        die "pgrust $label binary not found or not executable (set --pgrust-bin/PGRUST_BIN_DIR or --pgrust-postgres/--pgrust-initdb)"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for pgrust $label"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*) ;;
        *) die "pgrust $label at $path does not identify as pgrust: $version_line" ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        major=$(printf '%s\n' "$version_line" | sed -n 's/.*pgrust[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    fi
    if [ -n "$major" ] && [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "pgrust $label must be PostgreSQL $REQUIRED_PG_MAJOR-compatible (got: $version_line)"
    fi
}

PG_PSQL=$(resolve_official_tool psql)
verify_official_tool psql "$PG_PSQL" 1 || true

if [ "$SOURCE_MODE" = disposable ]; then
    PG_POSTGRES=$(resolve_official_tool postgres)
    PG_INITDB=$(resolve_official_tool initdb)
    verify_official_tool postgres "$PG_POSTGRES" 1 || true
    verify_official_tool initdb "$PG_INITDB" 1 || true
fi
if [ "$TARGET_MODE" = disposable ] && [ "$TARGET_FLAVOR" = native ]; then
    if [ -z "$PG_POSTGRES" ]; then
        PG_POSTGRES=$(resolve_official_tool postgres)
        PG_INITDB=$(resolve_official_tool initdb)
    fi
    verify_official_tool postgres "$PG_POSTGRES" 1 || true
    verify_official_tool initdb "$PG_INITDB" 1 || true
fi
if [ "$MODE" = snapshot-fallback ]; then
    PG_DUMP=$(resolve_official_tool pg_dump)
    verify_official_tool pg_dump "$PG_DUMP" 1 || true
fi

PGRUST_NEEDED=0
if [ "$TARGET_MODE" = disposable ] && [ "$TARGET_FLAVOR" = pgrust ]; then
    PGRUST_NEEDED=1
fi
if [ "$PGRUST_NEEDED" -eq 1 ]; then
    resolve_pgrust_tools
    check_pgrust_binary postgres "$PGRUST_POSTGRES_PATH"
    check_pgrust_binary initdb "$PGRUST_INITDB_PATH"
fi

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

source_psql() {
    psql_cmd "$SOURCE_HOST_USE" "$SOURCE_PORT_USE" "$SOURCE_USER_USE" "$SOURCE_DB_USE" "$SOURCE_PASSFILE_USE" "$@"
}

target_psql() {
    psql_cmd "$TARGET_HOST_USE" "$TARGET_PORT_USE" "$TARGET_USER_USE" "$TARGET_DB_USE" "$TARGET_PASSFILE_USE" "$@"
}

source_sql() {
    printf '%s\n' "$1" | source_psql -q >/dev/null
}

target_sql() {
    printf '%s\n' "$1" | target_psql -q >/dev/null
}

# --- Validation against live existing servers -------------------------------


if [ "$SOURCE_MODE" = existing ]; then
    if [ -n "$SOURCE_PASSFILE_USE" ]; then
        if [ ! -f "$SOURCE_PASSFILE_USE" ] || [ ! -r "$SOURCE_PASSFILE_USE" ]; then
            die "--source-passfile is not readable: $SOURCE_PASSFILE_USE"
        fi
    fi
    if ! SOURCE_META=$(source_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()" 2>&1); then
        die "cannot connect to existing source $SOURCE_HOST_USE:$SOURCE_PORT_USE/$SOURCE_DB_USE as $SOURCE_USER_USE: $SOURCE_META"
    fi
    SOURCE_META=$(printf '%s' "$SOURCE_META" | tr '\n' ' ')
    SOURCE_VERSION_NUM=${SOURCE_META%%|*}
    SOURCE_META_REST=${SOURCE_META#*|}
    SOURCE_VERSION=${SOURCE_META_REST%%|*}
    SOURCE_VERSION_LINE=${SOURCE_META_REST#*|}
    case "$SOURCE_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "existing source is not PostgreSQL 18 compatible (server_version_num='$SOURCE_VERSION_NUM')" ;;
    esac
    case "$SOURCE_VERSION_LINE" in
        *pgrust*|*PGRUST*) die "existing source reports pgrust, not native PostgreSQL 18; pgrust is not an approved source of truth for this drill: $SOURCE_VERSION_LINE" ;;
    esac
    if [ "$MODE" = logical ]; then
        SOURCE_WAL_LEVEL=$(source_psql -At -c "SHOW wal_level" 2>&1) || die "cannot read wal_level on existing source: $SOURCE_WAL_LEVEL"
        if [ "$SOURCE_WAL_LEVEL" != "logical" ]; then
            die "existing source wal_level is '$SOURCE_WAL_LEVEL'; logical replication requires wal_level=logical (restart required)"
        fi
        SOURCE_CAN_REPL=$(source_psql -At -c "SELECT CASE WHEN rolsuper OR rolreplication THEN 'yes' ELSE 'no' END FROM pg_roles WHERE rolname = current_user" 2>&1) || die "cannot inspect replication privilege on existing source: $SOURCE_CAN_REPL"
        if [ "$SOURCE_CAN_REPL" != "yes" ]; then
            die "existing source role '$SOURCE_USER_USE' needs REPLICATION (or superuser) to create the subscription slot"
        fi
    fi
fi

if [ "$TARGET_MODE" = existing ]; then
    if [ -n "$TARGET_PASSFILE_USE" ]; then
        if [ ! -f "$TARGET_PASSFILE_USE" ] || [ ! -r "$TARGET_PASSFILE_USE" ]; then
            die "--target-passfile is not readable: $TARGET_PASSFILE_USE"
        fi
    fi
    if ! TARGET_META=$(target_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()" 2>&1); then
        die "cannot connect to existing target $TARGET_HOST_USE:$TARGET_PORT_USE/$TARGET_DB_USE as $TARGET_USER_USE: $TARGET_META"
    fi
    TARGET_META=$(printf '%s' "$TARGET_META" | tr '\n' ' ')
    TARGET_VERSION_NUM=${TARGET_META%%|*}
    TARGET_META_REST=${TARGET_META#*|}
    TARGET_VERSION=${TARGET_META_REST%%|*}
    TARGET_VERSION_LINE=${TARGET_META_REST#*|}
    case "$TARGET_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "existing target is not PostgreSQL 18 compatible (server_version_num='$TARGET_VERSION_NUM')" ;;
    esac
    case "$TARGET_FLAVOR" in
        pgrust)
            case "$TARGET_VERSION_LINE" in
                *pgrust*|*PGRUST*) ;;
                *) die "--target-flavor pgrust requested but existing target does not report pgrust: $TARGET_VERSION_LINE" ;;
            esac
            ;;
        native)
            case "$TARGET_VERSION_LINE" in
                *pgrust*|*PGRUST*) die "--target-flavor native requested but existing target reports pgrust: $TARGET_VERSION_LINE" ;;
            esac
            ;;
    esac
fi

# Check name guards on existing instances (read-only).
if [ "$SOURCE_MODE" = existing ]; then
    n=$(source_psql -At -c "SELECT count(*) FROM pg_namespace WHERE nspname = '$SCHEMA'" 2>&1) || die "cannot inspect existing source schema: $n"
    if [ "$n" != "0" ]; then
        die "schema '$SCHEMA' already exists on existing source; choose a fresh schema under '$PREFIX' (refusing to touch existing objects)"
    fi
    if [ "$MODE" = logical ]; then
        n=$(source_psql -At -c "SELECT count(*) FROM pg_publication WHERE pubname = '$PUB'" 2>&1) || die "cannot inspect existing source publications: $n"
        if [ "$n" != "0" ]; then
            die "publication '$PUB' already exists on existing source; refusing"
        fi
    fi
fi
if [ "$TARGET_MODE" = existing ]; then
    n=$(target_psql -At -c "SELECT count(*) FROM pg_namespace WHERE nspname = '$SCHEMA'" 2>&1) || die "cannot inspect existing target schema: $n"
    if [ "$n" != "0" ]; then
        die "schema '$SCHEMA' already exists on existing target; choose a fresh schema under '$PREFIX' (refusing to touch existing objects)"
    fi
    if [ "$MODE" = logical ]; then
        n=$(target_psql -At -c "SELECT count(*) FROM pg_subscription WHERE subname = '$SUB'" 2>&1) || die "cannot inspect existing target subscriptions: $n"
        if [ "$n" != "0" ]; then
            die "subscription '$SUB' already exists on existing target; refusing"
        fi
    fi
fi

if [ -n "$REPORT_FILE" ]; then
    report_parent=$(dirname "$REPORT_FILE")
    if [ ! -d "$report_parent" ]; then
        usage_error "--report parent directory does not exist: $report_parent"
    fi
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    die "work directory is missing or not writable: $WORK_DIR"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "check OK"
    info "mode=$MODE target_flavor=$TARGET_FLAVOR schema=$SCHEMA"
    info "source_mode=$SOURCE_MODE source=$SOURCE_HOST_USE:$SOURCE_PORT_USE/$SOURCE_DB_USE"
    info "target_mode=$TARGET_MODE target=$TARGET_HOST_USE:$TARGET_PORT_USE/$TARGET_DB_USE"
    if [ "$MODE" = logical ]; then
        info "would create publication=$PUB subscription=$SUB slot=$SLOT"
    else
        info "would use pg_dump=$PG_DUMP snapshot restore into target"
    fi
    exit 0
fi

# --- Reporting and cleanup --------------------------------------------------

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

# Writes the JSON report to $1 (a file); caller prints it to stdout.
# shellcheck disable=SC2329
write_report_to() {
    local out=$1
    local now_utc now_epoch duration
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    now_epoch=$(date +%s)
    duration=$((now_epoch - START_EPOCH))
    local i=0 steps_json=""
    while [ "$i" -lt "$STEP_COUNT" ]; do
        if [ "$i" -gt 0 ]; then
            steps_json="${steps_json},"
        fi
        steps_json="${steps_json}{\"name\":$(json_escape "${STEP_NAMES[$i]}"),\"status\":$(json_escape "${STEP_STATUSES[$i]}"),\"seconds\":${STEP_SECONDS[$i]},\"detail\":$(json_escape "${STEP_DETAILS[$i]}")}"
        i=$((i + 1))
    done
    local error_json="null"
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json=$(json_escape "$ERROR_MESSAGE")
    fi
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "logical",\n'
        printf '  "mode": %s,\n' "$(json_escape "$MODE")"
        printf '  "status": %s,\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": %s,\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": %s,\n' "$(json_escape "$now_utc")"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "schema": %s,\n' "$(json_escape "$SCHEMA")"
        printf '  "source": {"mode": %s, "flavor": "native_pg18", "host": %s, "port": %s, "database": %s, "user": %s, "server_version_num": %s, "server_version": %s, "version": %s},\n' \
            "$(json_escape "$SOURCE_MODE")" "$(json_escape "$SOURCE_HOST_USE")" "${SOURCE_PORT_USE:-0}" \
            "$(json_escape "$SOURCE_DB_USE")" "$(json_escape "$SOURCE_USER_USE")" \
            "$(json_escape "$SOURCE_VERSION_NUM")" "$(json_escape "$SOURCE_VERSION")" "$(json_escape "$SOURCE_VERSION_LINE")"
        printf '  "target": {"mode": %s, "flavor": %s, "host": %s, "port": %s, "database": %s, "user": %s, "server_version_num": %s, "server_version": %s, "version": %s},\n' \
            "$(json_escape "$TARGET_MODE")" "$(json_escape "$TARGET_FLAVOR")" "$(json_escape "$TARGET_HOST_USE")" "${TARGET_PORT_USE:-0}" \
            "$(json_escape "$TARGET_DB_USE")" "$(json_escape "$TARGET_USER_USE")" \
            "$(json_escape "$TARGET_VERSION_NUM")" "$(json_escape "$TARGET_VERSION")" "$(json_escape "$TARGET_VERSION_LINE")"
        if [ "$MODE" = logical ]; then
            printf '  "logical_objects": {"publication": %s, "subscription": %s, "slot": %s},\n' \
                "$(json_escape "$PUB")" "$(json_escape "$SUB")" "$(json_escape "$SLOT")"
        else
            printf '  "logical_objects": null,\n'
        fi
        printf '  "steps": [%s],\n' "$steps_json"
        printf '  "checks": {\n'
        printf '    "initial_source_checksum": %s,\n' "$(json_escape "$INITIAL_SOURCE_CHECKSUM")"
        printf '    "initial_target_checksum": %s,\n' "$(json_escape "$INITIAL_TARGET_CHECKSUM")"
        printf '    "dml_source_checksum": %s,\n' "$(json_escape "$DML_SOURCE_CHECKSUM")"
        printf '    "dml_target_checksum": %s,\n' "$(json_escape "$DML_TARGET_CHECKSUM")"
        printf '    "ddl_source_checksum": %s,\n' "$(json_escape "$DDL_SOURCE_CHECKSUM")"
        printf '    "ddl_target_checksum": %s,\n' "$(json_escape "$DDL_TARGET_CHECKSUM")"
        printf '    "final_source_checksum": %s,\n' "$(json_escape "$FINAL_SOURCE_CHECKSUM")"
        printf '    "final_target_checksum": %s\n' "$(json_escape "$FINAL_TARGET_CHECKSUM")"
        printf '  },\n'
        printf '  "caveats": {\n'
        printf '    "sequence": {"source_state": %s, "target_state": %s, "diverged": %s, "note": %s},\n' \
            "$(json_escape "$SEQ_SOURCE_STATE")" "$(json_escape "$SEQ_TARGET_STATE")" "$SEQ_DIVERGED" \
            "$(json_escape "Replication and snapshot refresh do not continuously replicate sequence state; verify sequence handling separately (pg_dump data-only may carry setval only when called).")"
        printf '    "ddl": {"target_had_column_after_source_alter": %s, "manual_ddl_applied": %s, "note": %s}\n' \
            "$(json_escape "$DDL_TARGET_HAD_COLUMN")" "$DDL_MANUAL_APPLIED" \
            "$(json_escape "DDL is not replicated by logical replication or data-only snapshot refresh; schema changes must be applied to the target manually before dependent rows are replicated or refreshed.")"
        printf '  },\n'
        printf '  "cleanup": {"run_dir_kept": %s, "run_dir_removed": %s, "existing_objects_cleaned": %s, "detail": %s}\n' \
            "$(json_bool "$RUN_DIR_KEPT")" "$(json_bool "$RUN_DIR_REMOVED")" \
            "$(json_bool "$EXISTING_OBJECTS_CLEANED")" "$(json_escape "$CLEANUP_DETAIL")"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-logical-report.XXXXXX") || {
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

# Drops only objects owned by this run on existing instances.
# shellcheck disable=SC2329
cleanup_existing_objects() {
    local n slot_exists
    set +e
    if [ "$MODE" = logical ] && [ "$TARGET_MODE" = existing ] && [ "$CREATED_TARGET_SCHEMA" -eq 1 ]; then
        if [ "$CREATED_SUBSCRIPTION" -eq 1 ] || [ "$CREATED_TARGET_SCHEMA" -eq 1 ]; then
        n=$(target_psql -At -c "SELECT count(*) FROM pg_subscription WHERE subname = '$SUB'" 2>/dev/null)
        if [ "$n" = "1" ]; then
            target_psql -q -c "ALTER SUBSCRIPTION \"$SUB\" DISABLE;" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1
            if ! target_psql -q -c "DROP SUBSCRIPTION \"$SUB\";" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
                target_psql -q -c "ALTER SUBSCRIPTION \"$SUB\" SET (slot_name = NONE);" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1
                if ! target_psql -q -c "DROP SUBSCRIPTION \"$SUB\";" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
                    EXISTING_OBJECTS_CLEANED=0
                    CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot drop subscription $SUB on existing target; "
                fi
            fi
        fi
        fi
    fi
    if [ "$SOURCE_MODE" = existing ] && [ "$CREATED_SOURCE_SCHEMA" -eq 1 ]; then
        if [ "$MODE" = logical ]; then
            slot_exists=$(source_psql -At -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>/dev/null)
            if [ "$slot_exists" = "1" ]; then
                local attempt=0
                while [ "$attempt" -lt 10 ]; do
                    if source_psql -q -c "SELECT pg_drop_replication_slot('$SLOT');" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
                        break
                    fi
                    sleep 0.2
                    attempt=$((attempt + 1))
                done
                slot_exists=$(source_psql -At -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>/dev/null)
                if [ "$slot_exists" = "1" ]; then
                    EXISTING_OBJECTS_CLEANED=0
                    CLEANUP_DETAIL="${CLEANUP_DETAIL}Replication slot $SLOT remains on existing source; "
                fi
            fi
            if [ "$CREATED_PUBLICATION" -eq 1 ] || [ "$CREATED_SOURCE_SCHEMA" -eq 1 ]; then
            n=$(source_psql -At -c "SELECT count(*) FROM pg_publication WHERE pubname = '$PUB'" 2>/dev/null)
            if [ "$n" = "1" ]; then
                if ! source_psql -q -c "DROP PUBLICATION \"$PUB\";" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
                    EXISTING_OBJECTS_CLEANED=0
                    CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot drop publication $PUB on existing source; "
                fi
            fi
            fi
        fi
        if ! source_sql "DROP SCHEMA IF EXISTS \"$SCHEMA\" CASCADE;" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
            EXISTING_OBJECTS_CLEANED=0
            CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot drop schema $SCHEMA on existing source; "
        fi
    fi
    if [ "$TARGET_MODE" = existing ] && [ "$CREATED_TARGET_SCHEMA" -eq 1 ]; then
        if ! target_sql "DROP SCHEMA IF EXISTS \"$SCHEMA\" CASCADE;" >>"${RUN_DIR:-/dev/null}/cleanup.log" 2>&1; then
            EXISTING_OBJECTS_CLEANED=0
            CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot drop schema $SCHEMA on existing target; "
        fi
    fi
    set -e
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
        # Stop disposable servers before dropping source objects so an orphan
        # apply worker cannot hold a replication slot active.
        if [ -n "$STARTED_TARGET_PID" ]; then
            if [ "$TARGET_MODE" = disposable ]; then
                stop_process "$STARTED_TARGET_PID"
                STARTED_TARGET_PID=""
            fi
        fi
        cleanup_existing_objects
        if [ -n "$STARTED_SOURCE_PID" ]; then
            if [ "$SOURCE_MODE" = disposable ]; then
                stop_process "$STARTED_SOURCE_PID"
                STARTED_SOURCE_PID=""
            fi
        fi
        if [ "$EXISTING_OBJECTS_CLEANED" -eq 0 ]; then
            if [ "$FINAL_STATUS" != "FAIL" ]; then
                FINAL_STATUS=FAIL
                FINAL_EXIT=1
            fi
            if [ -z "$ERROR_MESSAGE" ]; then
                ERROR_MESSAGE="cleanup left objects on an existing instance: $CLEANUP_DETAIL"
            else
                ERROR_MESSAGE="${ERROR_MESSAGE}; cleanup: ${CLEANUP_DETAIL}"
            fi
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

# --- Run setup --------------------------------------------------------------

REPORT_ENABLED=1
START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-logical-drill.XXXXXX") || die "cannot create temporary run directory under $WORK_DIR"
# Unix socket paths have a ~104-byte limit (macOS); keep them in a short
# private directory under /tmp rather than under a long TMPDIR.
SOCKET_DIR=$(mktemp -d "/tmp/pgrust-repl-sock.XXXXXX") || die "cannot create short socket directory under /tmp"
SOURCE_DATA="$RUN_DIR/source-data"
SOURCE_SOCK="$SOCKET_DIR"
TARGET_DATA="$RUN_DIR/target-data"
TARGET_SOCK="$SOCKET_DIR"
SOURCE_LOG="$RUN_DIR/source.log"
TARGET_LOG="$RUN_DIR/target.log"

info "run directory: $RUN_DIR"
info "socket directory: $SOCKET_DIR"

# --- Server startup helpers -------------------------------------------------

LAST_STARTED_PID=""

start_server_bg() {
    local flavor=$1 bin=$2 data=$3 sock=$4 port=$5 log=$6
    shift 6
    if [ "$flavor" = "pgrust" ]; then
        (
            ulimit -s 65520 2>/dev/null || true
            export RUST_MIN_STACK=33554432
            if [ -n "$PGRUST_SHARE_DIR" ]; then
                export PGRUST_PGSHAREDIR="$PGRUST_SHARE_DIR"
            fi
            exec "$bin" -D "$data" -k "$sock" -p "$port" \
                -c listen_addresses=127.0.0.1 \
                -c io_method=sync \
                -c max_stack_depth=60000 \
                "$@"
        ) >>"$log" 2>&1 &
    else
        "$bin" -D "$data" -k "$sock" -p "$port" \
            -c listen_addresses=127.0.0.1 \
            "$@" >>"$log" 2>&1 &
    fi
    LAST_STARTED_PID=$!
}

wait_for_ready() {
    local label=$1 host=$2 port=$3 user=$4 db=$5 passfile=$6 pid=$7 log=$8
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            printf '%s: error: %s server exited before becoming ready; log tail:\n' "$SCRIPT_NAME" "$label" >&2
            tail -n 40 "$log" >&2 || true
            return 1
        fi
        if [ "$(psql_cmd "$host" "$port" "$user" "$db" "$passfile" -At -c "SELECT 1" 2>/dev/null || true)" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: %s server not ready within %ss; log tail:\n' "$SCRIPT_NAME" "$label" "$TIMEOUT" >&2
            tail -n 40 "$log" >&2 || true
            return 1
        fi
        sleep 0.2
    done
}

fetch_meta() {
    local host=$1 port=$2 user=$3 db=$4 passfile=$5 raw
    if ! raw=$(psql_cmd "$host" "$port" "$user" "$db" "$passfile" -At -F '|' \
        -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()"); then
        return 1
    fi
    printf '%s\n' "$raw" | tr '\n' ' '
    printf '\n'
}

table_checksum() {
    local side=$1
    local sql
    sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
    if [ "$side" = source ]; then
        source_psql -At -c "$sql"
    else
        target_psql -At -c "$sql"
    fi
}

sql_state_on() {
    local side=$1
    local sql="SELECT last_value::text || ':' || is_called::text FROM \"$SCHEMA\".\"item_seq\";"
    if [ "$side" = source ]; then
        source_psql -At -c "$sql" 2>&1
    else
        target_psql -At -c "$sql" 2>&1
    fi
}

column_count_on_target() {
    local sql
    sql="SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = '$SCHEMA' AND c.relname = 'items' AND a.attname = 'tag' AND a.attnum > 0 AND NOT a.attisdropped;"
    target_psql -At -c "$sql" 2>&1
}

# --- Start disposable instances / verify existing metadata ------------------

if [ "$SOURCE_MODE" = disposable ]; then
    info "initializing disposable native PostgreSQL 18 source"
    if ! "$PG_INITDB" -D "$SOURCE_DATA" --no-locale --encoding UTF8 -U postgres -A trust >"$RUN_DIR/source-initdb.log" 2>&1; then
        tail -n 40 "$RUN_DIR/source-initdb.log" >&2 || true
        die "native PostgreSQL 18 initdb failed for disposable source"
    fi
    start_server_bg native "$PG_POSTGRES" "$SOURCE_DATA" "$SOURCE_SOCK" "$SOURCE_PORT_USE" "$SOURCE_LOG" \
        -c wal_level=logical \
        -c max_wal_senders=10 \
        -c max_replication_slots=10
    STARTED_SOURCE_PID=$LAST_STARTED_PID
    if ! wait_for_ready "source" "$SOURCE_HOST_USE" "$SOURCE_PORT_USE" "$SOURCE_USER_USE" "$SOURCE_DB_USE" "" "$STARTED_SOURCE_PID" "$SOURCE_LOG"; then
        die "disposable source failed to become ready"
    fi
fi

if [ "$TARGET_MODE" = disposable ]; then
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        info "initializing disposable pgrust target"
        INITDB_ARGS=( -D "$TARGET_DATA" --no-locale --encoding UTF8 -U postgres -A trust )
        if [ -n "$PGRUST_SHARE_DIR" ]; then
            INITDB_ARGS=( -D "$TARGET_DATA" --no-locale --encoding UTF8 -U postgres -A trust -L "$PGRUST_SHARE_DIR" )
        fi
        if ! "$PGRUST_INITDB_PATH" "${INITDB_ARGS[@]}" >"$RUN_DIR/target-initdb.log" 2>&1; then
            tail -n 40 "$RUN_DIR/target-initdb.log" >&2 || true
            die "pgrust initdb failed for disposable target"
        fi
        start_server_bg pgrust "$PGRUST_POSTGRES_PATH" "$TARGET_DATA" "$TARGET_SOCK" "$TARGET_PORT_USE" "$TARGET_LOG" \
            -c wal_level=replica \
            -c max_logical_replication_workers=4 \
            -c max_sync_workers_per_subscription=2 \
            -c max_parallel_apply_workers_per_subscription=2 \
            -c max_active_replication_origins=10 \
            -c max_wal_senders=10 \
            -c max_replication_slots=10
    else
        info "initializing disposable native PostgreSQL 18 target (self-check; not pgrust)"
        if ! "$PG_INITDB" -D "$TARGET_DATA" --no-locale --encoding UTF8 -U postgres -A trust --data-checksums >"$RUN_DIR/target-initdb.log" 2>&1; then
            tail -n 40 "$RUN_DIR/target-initdb.log" >&2 || true
            die "native PostgreSQL 18 initdb failed for disposable target"
        fi
        start_server_bg native "$PG_POSTGRES" "$TARGET_DATA" "$TARGET_SOCK" "$TARGET_PORT_USE" "$TARGET_LOG" \
            -c wal_level=replica \
            -c max_logical_replication_workers=4 \
            -c max_sync_workers_per_subscription=2 \
            -c max_parallel_apply_workers_per_subscription=2 \
            -c max_active_replication_origins=10 \
            -c max_wal_senders=10 \
            -c max_replication_slots=10
    fi
    STARTED_TARGET_PID=$LAST_STARTED_PID
    if ! wait_for_ready "target" "$TARGET_HOST_USE" "$TARGET_PORT_USE" "$TARGET_USER_USE" "$TARGET_DB_USE" "" "$STARTED_TARGET_PID" "$TARGET_LOG"; then
        die "disposable target failed to become ready"
    fi
fi

# Fetch and verify live server versions/flavors for disposable (existing ones
# were already checked above).
if [ "$SOURCE_MODE" = disposable ]; then
    if ! SOURCE_META=$(fetch_meta "$SOURCE_HOST_USE" "$SOURCE_PORT_USE" "$SOURCE_USER_USE" "$SOURCE_DB_USE" "" 2>&1); then
        die "cannot query disposable source metadata: $SOURCE_META"
    fi
    SOURCE_VERSION_NUM=${SOURCE_META%%|*}
    SOURCE_META_REST=${SOURCE_META#*|}
    SOURCE_VERSION=${SOURCE_META_REST%%|*}
    SOURCE_VERSION_LINE=${SOURCE_META_REST#*|}
    case "$SOURCE_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "disposable source is not PostgreSQL 18 (server_version_num='$SOURCE_VERSION_NUM')" ;;
    esac
    case "$SOURCE_VERSION_LINE" in
        *pgrust*|*PGRUST*) die "disposable source unexpectedly reports pgrust: $SOURCE_VERSION_LINE" ;;
    esac
fi
if [ "$TARGET_MODE" = disposable ]; then
    if ! TARGET_META=$(fetch_meta "$TARGET_HOST_USE" "$TARGET_PORT_USE" "$TARGET_USER_USE" "$TARGET_DB_USE" "" 2>&1); then
        die "cannot query disposable target metadata: $TARGET_META"
    fi
    TARGET_VERSION_NUM=${TARGET_META%%|*}
    TARGET_META_REST=${TARGET_META#*|}
    TARGET_VERSION=${TARGET_META_REST%%|*}
    TARGET_VERSION_LINE=${TARGET_META_REST#*|}
    case "$TARGET_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "disposable target is not PostgreSQL 18 compatible (server_version_num='$TARGET_VERSION_NUM')" ;;
    esac
    case "$TARGET_FLAVOR" in
        pgrust)
            case "$TARGET_VERSION_LINE" in
                *pgrust*|*PGRUST*) ;;
                *) die "disposable pgrust target does not report pgrust: $TARGET_VERSION_LINE" ;;
            esac
            ;;
        native)
            case "$TARGET_VERSION_LINE" in
                *pgrust*|*PGRUST*) die "disposable native target reports pgrust: $TARGET_VERSION_LINE" ;;
            esac
            ;;
    esac
fi
info "source: $SOURCE_VERSION_LINE"
info "target: $TARGET_VERSION_LINE"

# --- Create test schema/table/sequence on both sides ------------------------

t0=$(date +%s)
if ! source_sql "CREATE SCHEMA \"$SCHEMA\";"; then
    die "failed to create test schema on source"
fi
CREATED_SOURCE_SCHEMA=1
if ! source_sql "CREATE TABLE \"$SCHEMA\".\"items\" (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); CREATE SEQUENCE \"$SCHEMA\".\"item_seq\" START WITH 100;"; then
    die "failed to create test table/sequence on source"
fi
if ! source_sql "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30);"; then
    die "failed to insert initial rows on source"
fi
if ! target_sql "CREATE SCHEMA \"$SCHEMA\";"; then
    die "failed to create test schema on target"
fi
CREATED_TARGET_SCHEMA=1
if ! target_sql "CREATE TABLE \"$SCHEMA\".\"items\" (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); CREATE SEQUENCE \"$SCHEMA\".\"item_seq\" START WITH 100;"; then
    die "failed to create test table/sequence on target"
fi
record_step "create_test_schema" "PASS" "schema=$SCHEMA table=items sequence=item_seq; source seeded with 3 rows, target table empty" "$(( $(date +%s) - t0 ))"

# --- Wait helpers -----------------------------------------------------------

wait_checksum_match() {
    local expected=$1 label=$2
    local deadline actual state
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        actual=$(target_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;" 2>/dev/null || true)
        if [ -n "$actual" ] && [ "$actual" = "$expected" ]; then
            return 0
        fi
        if [ "$MODE" = logical ]; then
            state=$(target_psql -At -c "SELECT subenabled FROM pg_subscription WHERE subname = '$SUB'" 2>/dev/null || true)
            if [ "$state" = "f" ] || [ "$state" = "false" ]; then
                printf '%s: error: subscription %s became disabled while waiting for %s\n' "$SCRIPT_NAME" "$SUB" "$label" >&2
                return 1
            fi
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: timed out after %ss waiting for %s (target checksum=%s, expected=%s)\n' "$SCRIPT_NAME" "$TIMEOUT" "$label" "${actual:-<none>}" "$expected" >&2
            printf '%s: target log tail:\n' "$SCRIPT_NAME" >&2
            tail -n 40 "$TARGET_LOG" 2>/dev/null >&2 || true
            if [ "$MODE" = logical ]; then
                printf '%s: pg_subscription_rel rows (target):\n' "$SCRIPT_NAME" >&2
                target_psql -At -F '|' -c "SELECT srsubstate, srsubid, srrelid FROM pg_subscription_rel" >&2 || true
                printf '%s: pg_stat_subscription (target):\n' "$SCRIPT_NAME" >&2
                target_psql -At -F '|' -c "SELECT subname, pid, relid, received_lsn, latest_end_lsn FROM pg_stat_subscription" >&2 || true
            fi
            return 1
        fi
        sleep 0.25
    done
}

wait_logical_initial_ready() {
    local expected=$1
    local deadline actual ready_count state_count
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        actual=$(target_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;" 2>/dev/null || true)
        ready_count=$(target_psql -At -c "SELECT count(*) FROM pg_subscription_rel WHERE srsubstate = 'r' AND srsubid = (SELECT oid FROM pg_subscription WHERE subname = '$SUB')" 2>/dev/null || true)
        if [ -n "$actual" ] && [ "$actual" = "$expected" ] && [ "$ready_count" = "1" ]; then
            return 0
        fi
        state_count=$(target_psql -At -c "SELECT count(*) FROM pg_subscription_rel WHERE srsubid = (SELECT oid FROM pg_subscription WHERE subname = '$SUB')" 2>/dev/null || true)
        if [ "$state_count" = "0" ] && [ "$(date +%s)" -ge "$deadline" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '%s: error: timed out after %ss waiting for initial logical sync (target checksum=%s, expected=%s, ready_relations=%s, subscription_relations=%s)\n' "$SCRIPT_NAME" "$TIMEOUT" "${actual:-<none>}" "$expected" "${ready_count:-?}" "${state_count:-?}" >&2
            printf '%s: target log tail:\n' "$SCRIPT_NAME" >&2
            tail -n 40 "$TARGET_LOG" 2>/dev/null >&2 || true
            printf '%s: pg_subscription_rel rows (target):\n' "$SCRIPT_NAME" >&2
            target_psql -At -F '|' -c "SELECT srsubstate, srsubid, srrelid FROM pg_subscription_rel" >&2 || true
            printf '%s: pg_stat_subscription (target):\n' "$SCRIPT_NAME" >&2
            target_psql -At -F '|' -c "SELECT subname, pid, relid, received_lsn, latest_end_lsn FROM pg_stat_subscription" >&2 || true
            return 1
        fi
        sleep 0.25
    done
    return 1
}

# Verify initial checksum from source before any replication.
INITIAL_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute initial source checksum"
INITIAL_TARGET_CHECKSUM=$(table_checksum target 2>/dev/null || true)

# --- Mode: logical ----------------------------------------------------------

if [ "$MODE" = logical ]; then
    t0=$(date +%s)
    if ! source_sql "CREATE PUBLICATION \"$PUB\" FOR TABLE \"$SCHEMA\".\"items\";"; then
        die "failed to create publication $PUB on source"
    fi
    CREATED_PUBLICATION=1
    record_step "create_publication" "PASS" "publication=$PUB table=$SCHEMA.items on native PG18 source" "$(( $(date +%s) - t0 ))"

    CONNINFO="host=$(conninfo_value "$SOURCE_HOST_USE") port=$SOURCE_PORT_USE user=$(conninfo_value "$SOURCE_USER_USE") dbname=$(conninfo_value "$SOURCE_DB_USE") application_name=pgrust_logical_drill connect_timeout=10"
    if [ -n "$SOURCE_PASSFILE_USE" ]; then
        SOURCE_PASSFILE_ABS=$SOURCE_PASSFILE_USE
        case "$SOURCE_PASSFILE_ABS" in
            /*) ;;
            *) SOURCE_PASSFILE_ABS=$(cd "$(dirname "$SOURCE_PASSFILE_ABS")" && pwd -P)/$(basename "$SOURCE_PASSFILE_ABS") ;;
        esac
        CONNINFO="$CONNINFO passfile=$(conninfo_value "$SOURCE_PASSFILE_ABS")"
    fi

    t0=$(date +%s)
    SUB_SQL="CREATE SUBSCRIPTION \"$SUB\" CONNECTION $(sql_literal "$CONNINFO") PUBLICATION \"$PUB\" WITH (slot_name = '$SLOT', create_slot = true, enabled = true, copy_data = true, connect = true);"
    if ! printf '%s\n' "$SUB_SQL" | target_psql -q >"$RUN_DIR/target-subscribe.out" 2>"$RUN_DIR/target-subscribe.err"; then
        cat "$RUN_DIR/target-subscribe.err" >&2 || true
        die "CREATE SUBSCRIPTION failed on target"
    fi
    CREATED_SUBSCRIPTION=1
    record_step "create_subscription" "PASS" "subscription=$SUB slot=$SLOT publication=$PUB copy_data=true on target ($TARGET_FLAVOR)" "$(( $(date +%s) - t0 ))"

    t0=$(date +%s)
    if ! wait_logical_initial_ready "$INITIAL_SOURCE_CHECKSUM"; then
        record_step "initial_table_sync" "FAIL" "initial checksum did not reach target within ${TIMEOUT}s" "$(( $(date +%s) - t0 ))"
        die "initial logical table sync did not complete"
    fi
    INITIAL_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute initial target checksum after sync"
    if [ "$INITIAL_TARGET_CHECKSUM" != "$INITIAL_SOURCE_CHECKSUM" ]; then
        record_step "initial_table_sync" "FAIL" "checksum mismatch source=$INITIAL_SOURCE_CHECKSUM target=$INITIAL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "initial target checksum mismatch"
    fi
    record_step "initial_table_sync" "PASS" "initial copy checksum=$INITIAL_TARGET_CHECKSUM (row count + per-row md5s); subscription_rel state=r" "$(( $(date +%s) - t0 ))"
    info "initial logical sync verified: $INITIAL_TARGET_CHECKSUM"

    # Post-sync DML: insert, update, delete.
    t0=$(date +%s)
    if ! source_sql "BEGIN; INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (4, 'delta', 40); UPDATE \"$SCHEMA\".\"items\" SET note = 'beta2', val = 21 WHERE id = 2; DELETE FROM \"$SCHEMA\".\"items\" WHERE id = 3; COMMIT;"; then
        die "failed to apply DML on source"
    fi
    DML_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute source checksum after DML"
    if ! wait_checksum_match "$DML_SOURCE_CHECKSUM" "INSERT/UPDATE/DELETE replication"; then
        record_step "dml_insert_update_delete" "FAIL" "target did not match source checksum after DML" "$(( $(date +%s) - t0 ))"
        die "DML replication did not catch up"
    fi
    DML_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after DML"
    DML_TARGET_COUNT=$(target_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\"" 2>&1) || die "cannot count target rows: $DML_TARGET_COUNT"
    DML_SOURCE_COUNT=$(source_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\"" 2>&1) || die "cannot count source rows: $DML_SOURCE_COUNT"
    if [ "$DML_SOURCE_CHECKSUM" != "$DML_TARGET_CHECKSUM" ] || [ "$DML_SOURCE_COUNT" != "$DML_TARGET_COUNT" ]; then
        record_step "dml_insert_update_delete" "FAIL" "source checksum/count=$DML_SOURCE_CHECKSUM/$DML_SOURCE_COUNT target=$DML_TARGET_CHECKSUM/$DML_TARGET_COUNT" "$(( $(date +%s) - t0 ))"
        die "DML checksum/count mismatch after catch-up"
    fi
    record_step "dml_insert_update_delete" "PASS" "checksum=$DML_TARGET_CHECKSUM rows=$DML_TARGET_COUNT after INSERT(id=4), UPDATE(id=2), DELETE(id=3)" "$(( $(date +%s) - t0 ))"
    info "DML replication verified: $DML_TARGET_COUNT rows, checksum=$DML_TARGET_CHECKSUM"

    # Sequence caveat: nextval-generated row replicates, sequence state does not.
    t0=$(date +%s)
    if ! source_sql "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (nextval('\"$SCHEMA\".\"item_seq\"'), 'seq-row', 100);"; then
        die "failed to insert sequence-generated row on source"
    fi
    SEQ_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute source checksum after sequence row"
    if ! wait_checksum_match "$SEQ_SOURCE_CHECKSUM" "sequence-generated row replication"; then
        record_step "sequence_row_replication" "FAIL" "sequence-generated row did not replicate" "$(( $(date +%s) - t0 ))"
        die "sequence-generated row did not replicate"
    fi
    SEQ_SOURCE_STATE=$(sql_state_on source || true)
    SEQ_TARGET_STATE=$(sql_state_on target || true)
    if [ "$SEQ_SOURCE_STATE" != "$SEQ_TARGET_STATE" ] && [ -n "$SEQ_SOURCE_STATE" ] && [ -n "$SEQ_TARGET_STATE" ]; then
        SEQ_DIVERGED="true"
        SEQ_NOTE="sequence state diverged as expected (source=$SEQ_SOURCE_STATE target=$SEQ_TARGET_STATE); the row itself replicated by value"
    else
        SEQ_DIVERGED="false"
        SEQ_NOTE="sequence state observed equal or query failed (source=$SEQ_SOURCE_STATE target=$SEQ_TARGET_STATE); verify sequence handling manually"
    fi
    record_step "sequence_caveat" "OBSERVED" "$SEQ_NOTE" "$(( $(date +%s) - t0 ))"
    info "sequence caveat: $SEQ_NOTE"

    # DDL caveat: ALTER TABLE on source is not replicated; apply manually on
    # target, then confirm a new tagged row replicates with the new column.
    t0=$(date +%s)
    if ! source_sql "ALTER TABLE \"$SCHEMA\".\"items\" ADD COLUMN tag text;"; then
        die "failed to ALTER TABLE on source"
    fi
    DDL_TARGET_HAD_COLUMN=$(column_count_on_target) || die "cannot inspect target column after source ALTER TABLE: $DDL_TARGET_HAD_COLUMN"
    if [ "$DDL_TARGET_HAD_COLUMN" != "0" ]; then
        record_step "ddl_not_replicated" "FAIL" "target unexpectedly had column 'tag' after source-only ALTER TABLE (count=$DDL_TARGET_HAD_COLUMN)" "$(( $(date +%s) - t0 ))"
        die "unexpected DDL replication: target has column tag after source-only ALTER TABLE"
    fi
    record_step "ddl_not_replicated" "PASS" "source ALTER TABLE ADD COLUMN tag is not replicated; target column count=0 (expected)" "$(( $(date +%s) - t0 ))"

    t0=$(date +%s)
    if ! target_sql "ALTER TABLE \"$SCHEMA\".\"items\" ADD COLUMN tag text;"; then
        die "failed to apply manual ALTER TABLE on target"
    fi
    DDL_MANUAL_APPLIED="true"
    if ! source_sql "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val, tag) VALUES (nextval('\"$SCHEMA\".\"item_seq\"'), 'tagged', 101, 'v2');"; then
        die "failed to insert tagged row on source after manual DDL"
    fi
    DDL_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute source checksum after tagged row"
    if ! wait_checksum_match "$DDL_SOURCE_CHECKSUM" "tagged-row replication after manual DDL"; then
        record_step "manual_ddl_apply_and_replicate" "FAIL" "tagged row did not replicate after manual target DDL" "$(( $(date +%s) - t0 ))"
        die "post-DDL tagged row did not replicate"
    fi
    DDL_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after tagged row"
    if [ "$DDL_SOURCE_CHECKSUM" != "$DDL_TARGET_CHECKSUM" ]; then
        record_step "manual_ddl_apply_and_replicate" "FAIL" "checksum mismatch source=$DDL_SOURCE_CHECKSUM target=$DDL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "post-DDL checksum mismatch"
    fi
    record_step "manual_ddl_apply_and_replicate" "PASS" "manual target ALTER TABLE applied; new tagged row replicated; checksum=$DDL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
    FINAL_SOURCE_CHECKSUM=$DDL_SOURCE_CHECKSUM
    FINAL_TARGET_CHECKSUM=$DDL_TARGET_CHECKSUM
    info "manual DDL + tagged row verified: $FINAL_TARGET_CHECKSUM"

    # Final subscription readiness check.
    t0=$(date +%s)
    FINAL_SUB_ENABLED=$(target_psql -At -c "SELECT subenabled FROM pg_subscription WHERE subname = '$SUB'" 2>&1) || die "cannot inspect final subscription state: $FINAL_SUB_ENABLED"
    FINAL_REL_READY=$(target_psql -At -c "SELECT count(*) FROM pg_subscription_rel WHERE srsubstate = 'r' AND srsubid = (SELECT oid FROM pg_subscription WHERE subname = '$SUB')" 2>&1) || die "cannot inspect final subscription relation state: $FINAL_REL_READY"
    if [ "$FINAL_REL_READY" != "1" ]; then
        record_step "final_subscription_check" "FAIL" "subscription=$SUB enabled=$FINAL_SUB_ENABLED ready_relations=$FINAL_REL_READY" "$(( $(date +%s) - t0 ))"
        die "subscription relation is not in READY state at final check"
    fi
    record_step "final_subscription_check" "PASS" "subscription=$SUB enabled=$FINAL_SUB_ENABLED ready_relations=$FINAL_REL_READY checksum=$FINAL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
fi

# --- Mode: snapshot-fallback ------------------------------------------------

if [ "$MODE" = snapshot-fallback ]; then
    t0=$(date +%s)
    SNAPSHOT1="$RUN_DIR/snapshot-1.sql"
    if [ -n "$SOURCE_PASSFILE_USE" ]; then
        DUMP1_OUT=$(PGPASSFILE="$SOURCE_PASSFILE_USE" "$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT1" 2>&1) || die "pg_dump initial snapshot failed: $DUMP1_OUT"
    else
        DUMP1_OUT=$("$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT1" 2>&1) || die "pg_dump initial snapshot failed: $DUMP1_OUT"
    fi
    if ! target_psql -q -f "$SNAPSHOT1" >"$RUN_DIR/snapshot-restore-1.out" 2>"$RUN_DIR/snapshot-restore-1.err"; then
        cat "$RUN_DIR/snapshot-restore-1.err" >&2 || true
        die "restoring initial snapshot into target failed"
    fi
    if ! wait_checksum_match "$INITIAL_SOURCE_CHECKSUM" "initial snapshot restore"; then
        record_step "initial_snapshot_restore" "FAIL" "target checksum did not match source snapshot" "$(( $(date +%s) - t0 ))"
        die "initial snapshot checksum mismatch"
    fi
    INITIAL_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after snapshot"
    if [ "$INITIAL_TARGET_CHECKSUM" != "$INITIAL_SOURCE_CHECKSUM" ]; then
        record_step "initial_snapshot_restore" "FAIL" "source=$INITIAL_SOURCE_CHECKSUM target=$INITIAL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "initial snapshot checksum mismatch"
    fi
    record_step "initial_snapshot_restore" "PASS" "pg_dump --data-only --schema=$SCHEMA restored via psql; checksum=$INITIAL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
    info "initial snapshot verified: $INITIAL_TARGET_CHECKSUM"

    t0=$(date +%s)
    if ! source_sql "BEGIN; INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (4, 'delta', 40); UPDATE \"$SCHEMA\".\"items\" SET note = 'beta2', val = 21 WHERE id = 2; DELETE FROM \"$SCHEMA\".\"items\" WHERE id = 3; COMMIT;"; then
        die "failed to apply delta DML on source"
    fi
    DML_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute source checksum after DML"
    DML_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after DML"
    if [ "$DML_TARGET_CHECKSUM" != "$INITIAL_TARGET_CHECKSUM" ] || [ "$DML_SOURCE_CHECKSUM" = "$DML_TARGET_CHECKSUM" ]; then
        record_step "delta_not_auto_applied" "FAIL" "expected target to remain at snapshot checksum $INITIAL_TARGET_CHECKSUM while source moved to $DML_SOURCE_CHECKSUM; target=$DML_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "snapshot target unexpectedly changed without a refresh"
    fi
    record_step "delta_not_auto_applied" "PASS" "target stayed at snapshot checksum $INITIAL_TARGET_CHECKSUM while source moved to $DML_SOURCE_CHECKSUM (snapshot has no continuous replication; RPO is the refresh interval)" "$(( $(date +%s) - t0 ))"

    t0=$(date +%s)
    SNAPSHOT2="$RUN_DIR/snapshot-2.sql"
    if ! target_sql "TRUNCATE TABLE \"$SCHEMA\".\"items\";"; then
        die "failed to truncate target test table before snapshot refresh"
    fi
    if [ -n "$SOURCE_PASSFILE_USE" ]; then
        DUMP2_OUT=$(PGPASSFILE="$SOURCE_PASSFILE_USE" "$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT2" 2>&1) || die "pg_dump refresh snapshot failed: $DUMP2_OUT"
    else
        DUMP2_OUT=$("$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT2" 2>&1) || die "pg_dump refresh snapshot failed: $DUMP2_OUT"
    fi
    if ! target_psql -q -f "$SNAPSHOT2" >"$RUN_DIR/snapshot-restore-2.out" 2>"$RUN_DIR/snapshot-restore-2.err"; then
        cat "$RUN_DIR/snapshot-restore-2.err" >&2 || true
        die "restoring refreshed snapshot into target failed"
    fi
    if ! wait_checksum_match "$DML_SOURCE_CHECKSUM" "refreshed snapshot restore"; then
        record_step "snapshot_refresh" "FAIL" "target did not match source after refresh" "$(( $(date +%s) - t0 ))"
        die "refreshed snapshot checksum mismatch"
    fi
    DML_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after refresh"
    if [ "$DML_SOURCE_CHECKSUM" != "$DML_TARGET_CHECKSUM" ]; then
        record_step "snapshot_refresh" "FAIL" "source=$DML_SOURCE_CHECKSUM target=$DML_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "refresh checksum mismatch"
    fi
    record_step "snapshot_refresh" "PASS" "TRUNCATE test table + fresh pg_dump --data-only restored; checksum=$DML_TARGET_CHECKSUM (delta applied via refresh)" "$(( $(date +%s) - t0 ))"
    info "snapshot refresh verified: $DML_TARGET_CHECKSUM"

    # Sequence state observation in snapshot mode.
    t0=$(date +%s)
    SEQ_SOURCE_STATE=$(sql_state_on source || true)
    SEQ_TARGET_STATE=$(sql_state_on target || true)
    if [ "$SEQ_SOURCE_STATE" = "$SEQ_TARGET_STATE" ]; then
        SEQ_DIVERGED="false"
        SEQ_NOTE="sequence state matched after snapshot refresh (source=$SEQ_SOURCE_STATE target=$SEQ_TARGET_STATE); pg_dump data-only may carry setval when the sequence was called"
    else
        SEQ_DIVERGED="true"
        SEQ_NOTE="sequence state differed after snapshot refresh (source=$SEQ_SOURCE_STATE target=$SEQ_TARGET_STATE)"
    fi
    record_step "sequence_caveat" "OBSERVED" "$SEQ_NOTE" "$(( $(date +%s) - t0 ))"

    t0=$(date +%s)
    if ! source_sql "ALTER TABLE \"$SCHEMA\".\"items\" ADD COLUMN tag text;"; then
        die "failed to ALTER TABLE on source"
    fi
    DDL_TARGET_HAD_COLUMN=$(column_count_on_target) || die "cannot inspect target column after source ALTER TABLE: $DDL_TARGET_HAD_COLUMN"
    if [ "$DDL_TARGET_HAD_COLUMN" != "0" ]; then
        record_step "ddl_not_replicated" "FAIL" "target unexpectedly had column 'tag' after source-only ALTER TABLE" "$(( $(date +%s) - t0 ))"
        die "unexpected target column after source-only ALTER TABLE"
    fi
    record_step "ddl_not_replicated" "PASS" "source ALTER TABLE ADD COLUMN tag is not reflected on target; target column count=0 (expected)" "$(( $(date +%s) - t0 ))"

    t0=$(date +%s)
    if ! target_sql "ALTER TABLE \"$SCHEMA\".\"items\" ADD COLUMN tag text;"; then
        die "failed to apply manual ALTER TABLE on target"
    fi
    DDL_MANUAL_APPLIED="true"
    if ! source_sql "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val, tag) VALUES (5, 'tagged', 101, 'v2');"; then
        die "failed to insert tagged row on source after manual DDL"
    fi
    DDL_SOURCE_CHECKSUM=$(table_checksum source) || die "cannot compute source checksum after tagged row"
    SNAPSHOT3="$RUN_DIR/snapshot-3.sql"
    if ! target_sql "TRUNCATE TABLE \"$SCHEMA\".\"items\";"; then
        die "failed to truncate target test table before DDL refresh"
    fi
    if [ -n "$SOURCE_PASSFILE_USE" ]; then
        DUMP3_OUT=$(PGPASSFILE="$SOURCE_PASSFILE_USE" "$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT3" 2>&1) || die "pg_dump DDL refresh failed: $DUMP3_OUT"
    else
        DUMP3_OUT=$("$PG_DUMP" -w -h "$SOURCE_HOST_USE" -p "$SOURCE_PORT_USE" -U "$SOURCE_USER_USE" -d "$SOURCE_DB_USE" --data-only --no-owner --no-privileges --schema="$SCHEMA" -f "$SNAPSHOT3" 2>&1) || die "pg_dump DDL refresh failed: $DUMP3_OUT"
    fi
    if ! target_psql -q -f "$SNAPSHOT3" >"$RUN_DIR/snapshot-restore-3.out" 2>"$RUN_DIR/snapshot-restore-3.err"; then
        cat "$RUN_DIR/snapshot-restore-3.err" >&2 || true
        die "restoring DDL refresh snapshot into target failed"
    fi
    if ! wait_checksum_match "$DDL_SOURCE_CHECKSUM" "DDL refresh snapshot restore"; then
        record_step "manual_ddl_apply_and_refresh" "FAIL" "target did not match source after manual DDL + refresh" "$(( $(date +%s) - t0 ))"
        die "DDL refresh checksum mismatch"
    fi
    DDL_TARGET_CHECKSUM=$(table_checksum target) || die "cannot compute target checksum after DDL refresh"
    if [ "$DDL_SOURCE_CHECKSUM" != "$DDL_TARGET_CHECKSUM" ]; then
        record_step "manual_ddl_apply_and_refresh" "FAIL" "source=$DDL_SOURCE_CHECKSUM target=$DDL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
        die "DDL refresh checksum mismatch"
    fi
    record_step "manual_ddl_apply_and_refresh" "PASS" "manual target ALTER TABLE applied; fresh snapshot restored; tagged row present; checksum=$DDL_TARGET_CHECKSUM" "$(( $(date +%s) - t0 ))"
    FINAL_SOURCE_CHECKSUM=$DDL_SOURCE_CHECKSUM
    FINAL_TARGET_CHECKSUM=$DDL_TARGET_CHECKSUM
    info "manual DDL + snapshot refresh verified: $FINAL_TARGET_CHECKSUM"
fi

# Final report status.
FINAL_STATUS="PASS"
FINAL_EXIT=0
info "logical drill PASS ($MODE, target_flavor=$TARGET_FLAVOR, schema=$SCHEMA)"
exit 0
