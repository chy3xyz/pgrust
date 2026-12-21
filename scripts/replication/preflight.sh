#!/usr/bin/env bash
# preflight.sh — read-only environment check for the pgrust replication drills.
#
# Checks the binaries, versions, share tree, writable work directory and
# local ports needed by scripts/replication/logical_drill.sh and
# scripts/replication/physical_failover_drill.sh, then prints a PASS/WARN/FAIL
# support matrix. It never starts a server, creates a cluster, copies files or
# changes an existing instance; its only filesystem write is a temporary probe
# directory under --work-dir that is removed before exit.
#
# Compatibility: bash 3.2+ (macOS) and Linux bash.
# Exit codes: 0 all required checks PASS (WARN allowed), 1 any FAIL, 2 usage.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
PROBE_DIR=""

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_POSTGRES=${PGRUST_POSTGRES:-}
PGRUST_INITDB=${PGRUST_INITDB:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
PGRUST_BIN=${PGRUST_BIN:-}

WORK_DIR=${REPL_WORK_DIR:-${TMPDIR:-/tmp}}
SCOPE=${REPL_PREFLIGHT_FOR:-all}
SOURCE_PORT=${REPL_SOURCE_PORT:-55440}
TARGET_PORT=${REPL_TARGET_PORT:-55441}
PRIMARY_PORT=${REPL_PRIMARY_PORT:-55442}
REPLICA_PORT=${REPL_REPLICA_PORT:-55443}

# Resolved tool paths (empty = missing).
PG_POSTGRES=""
PG_INITDB=""
PG_PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PG_DUMP=""
PG_RESTORE=""

PGRUST_POSTGRES_PATH=""
PGRUST_INITDB_PATH=""
PGRUST_SHARE_DIR=""

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

usage() {
    cat <<'EOF'
Usage: preflight.sh [options]

Read-only preflight for the replication drills. Checks required binaries,
versions, pgrust share tree, writable work directory and local TCP ports, then
prints a PASS/WARN/FAIL support matrix. Never starts a server or mutates an
existing database; the only write is a temporary probe directory under
--work-dir, removed before exit.

Options:
  --for SCOPE             Which drill prerequisites to require:
                            all        logical + physical (default)
                            logical    native PG18 source + pgrust subscriber
                            physical   native PG18 primary + pgrust read replica
                            reference  official PG18 reference tools only
  --pg-bin DIR            Directory containing official PostgreSQL 18 binaries
                          (or PG_BIN): postgres, initdb, psql, and for
                          physical/reference pg_basebackup/pg_verifybackup.
                          Missing tools are resolved from PATH only when
                          --pg-bin/PG_BIN is unset.
  --pgrust-bin DIR        Directory containing pgrust postgres and initdb
                          (or PGRUST_BIN_DIR). Alias: --pgrust-postgres and
                          --pgrust-initdb for explicit files.
  --pgrust-postgres FILE  Explicit pgrust postgres binary (or PGRUST_POSTGRES
                          / PGRUST_BIN when it is a file rather than a dir).
  --pgrust-initdb FILE    Explicit pgrust initdb binary (or PGRUST_INITDB;
                          default: initdb beside the pgrust postgres binary).
  --pgrust-share-dir DIR  pgrust share/ directory containing postgres.bki (or
                          PGRUST_PGSHAREDIR; default: search beside the binary).
  --work-dir DIR          Directory that must exist and be writable by the
                          drills (or REPL_WORK_DIR; default TMPDIR or /tmp).
  --source-port PORT      Disposable logical source port (default 55440 /
                          REPL_SOURCE_PORT; 5432 is refused).
  --target-port PORT      Disposable logical target port (default 55441 /
                          REPL_TARGET_PORT).
  --primary-port PORT     Disposable physical primary port (default 55442 /
                          REPL_PRIMARY_PORT).
  --replica-port PORT     Disposable physical replica port (default 55443 /
                          REPL_REPLICA_PORT).
  --check-only            Accepted for compatibility; preflight is always
                          check-only.
  -h, --help              Show this help.

Environment:
  PG_BIN, PGRUST_BIN_DIR, PGRUST_POSTGRES, PGRUST_INITDB, PGRUST_PGSHAREDIR,
  REPL_WORK_DIR, REPL_PREFLIGHT_FOR, REPL_SOURCE_PORT, REPL_TARGET_PORT,
  REPL_PRIMARY_PORT, REPL_REPLICA_PORT.

Support notes (verified from this checkout, 2026-12-22):
  - Native PostgreSQL 18 server/client tools are required for disposable
    clusters, pg_basebackup and logical snapshot fallback. pgrust release
    tarballs do not ship pg_dump/pg_restore/pg_basebackup/pg_verifybackup/
    pg_ctl/pg_rewind/pg_checksums. The repository Dockerfile removes the stock
    server-side tools but retains official PG18 client tools.
  - pgrust binaries must report themselves as pgrust (postgres --version and
    initdb --version); a stock postgres in --pgrust-bin is refused.
  - Code paths exist for physical streaming/standby recovery/promotion and
    logical replication (walsender, walreceiver, xlogrecovery, basebackup,
    logical worker/tablesync, subscriptioncmds, pgoutput), but runtime
    behavior of the drills is NEEDS-VERIFICATION until each drill is run.
  - pgrust promotion is not a production-supported failover path: the
    physical drill gates it behind --experimental-pgrust-promote and exits 3
    without that explicit acknowledgement.

Exit codes:
  0  every required check passed (WARN is allowed)
  1  one or more required checks failed
  2  usage error
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s\n' "$*"
}

pass() {
    printf '[PASS] %-32s %s\n' "$1" "$2"
    PASS_COUNT=$((PASS_COUNT + 1))
}

warn() {
    printf '[WARN] %-32s %s\n' "$1" "$2"
    WARN_COUNT=$((WARN_COUNT + 1))
}

fail() {
    printf '[FAIL] %-32s %s\n' "$1" "$2"
    FAIL_COUNT=$((FAIL_COUNT + 1))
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
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
            shift
            ;;
        --for)
            need_value "$1" "$#"
            SCOPE=$2
            shift 2
            ;;
        --for=*)
            SCOPE=${1#*=}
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
        --target-port)
            need_value "$1" "$#"
            TARGET_PORT=$2
            shift 2
            ;;
        --target-port=*)
            TARGET_PORT=${1#*=}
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
        --replica-port)
            need_value "$1" "$#"
            REPLICA_PORT=$2
            shift 2
            ;;
        --replica-port=*)
            REPLICA_PORT=${1#*=}
            shift
            ;;
        --check-only)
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

case "$SCOPE" in
    all|logical|physical|reference) ;;
    *) usage_error "--for must be all, logical, physical or reference (got '$SCOPE')" ;;
esac

if [ -n "$PGRUST_BIN_DIR" ]; then
    # A directory was given; it wins only where an explicit file was not set.
    if [ -z "$PGRUST_POSTGRES" ] && [ -z "$PGRUST_BIN" ]; then
        PGRUST_POSTGRES="$PGRUST_BIN_DIR/postgres"
    fi
    if [ -z "$PGRUST_INITDB" ]; then
        PGRUST_INITDB="$PGRUST_BIN_DIR/initdb"
    fi
elif [ -n "$PGRUST_BIN" ]; then
    # Deploy convention: PGRUST_BIN is the path to the postgres binary.
    if [ -d "$PGRUST_BIN" ]; then
        if [ -z "$PGRUST_POSTGRES" ]; then
            PGRUST_POSTGRES="$PGRUST_BIN/postgres"
        fi
        if [ -z "$PGRUST_INITDB" ]; then
            PGRUST_INITDB="$PGRUST_BIN/initdb"
        fi
    elif [ -z "$PGRUST_POSTGRES" ]; then
        PGRUST_POSTGRES=$PGRUST_BIN
    fi
fi

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    if [ -n "$PROBE_DIR" ] && [ -d "$PROBE_DIR" ]; then
        rm -rf -- "$PROBE_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

resolve_pg_tool() {
    local name=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="$PG_BIN/$name"
        if [ ! -x "$path" ]; then
            printf '%s\n' ""
            return 0
        fi
        printf '%s\n' "$path"
        return 0
    fi
    if command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
        return 0
    fi
    printf '%s\n' ""
}

check_official_tool() {
    local name=$1
    local path=$2
    local version_line major
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        fail "pg18.$name" "not found or not executable (set --pg-bin/PG_BIN to official PostgreSQL 18 binaries; pgrust tarballs do not ship $name)"
        return 1
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        fail "pg18.$name" "cannot run --version: $path"
        return 1
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*)
            fail "pg18.$name" "reports pgrust, not official PostgreSQL 18: $version_line"
            return 1
            ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        fail "pg18.$name" "cannot parse PostgreSQL major version from: $version_line"
        return 1
    fi
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        fail "pg18.$name" "requires PostgreSQL $REQUIRED_PG_MAJOR, found major $major: $version_line"
        return 1
    fi
    pass "pg18.$name" "$version_line"
    return 0
}

resolve_pgrust() {
    local pgdir
    if [ -z "$PGRUST_POSTGRES" ]; then
        if command -v pgrust-postgres >/dev/null 2>&1; then
            PGRUST_POSTGRES=$(command -v pgrust-postgres)
        fi
    fi
    if [ -n "$PGRUST_POSTGRES" ] && [ -x "$PGRUST_POSTGRES" ]; then
        PGRUST_POSTGRES_PATH=$PGRUST_POSTGRES
    fi
    if [ -n "$PGRUST_INITDB" ]; then
        if [ -x "$PGRUST_INITDB" ]; then
            PGRUST_INITDB_PATH=$PGRUST_INITDB
        fi
    elif [ -n "$PGRUST_POSTGRES_PATH" ]; then
        pgdir=$(dirname "$PGRUST_POSTGRES_PATH")
        if [ -x "$pgdir/initdb" ]; then
            PGRUST_INITDB_PATH="$pgdir/initdb"
        fi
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

check_pgrust_version() {
    local label=$1
    local path=$2
    local version_line major
    if ! version_line=$("$path" --version 2>/dev/null); then
        fail "$label" "cannot run --version: $path"
        return 1
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*) ;;
        *)
            fail "$label" "does not identify as pgrust (got: $version_line); point --pgrust-bin at pgrust binaries, not stock PostgreSQL"
            return 1
            ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        major=$(printf '%s\n' "$version_line" | sed -n 's/.*pgrust[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    fi
    if [ -n "$major" ] && [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        fail "$label" "requires a PostgreSQL $REQUIRED_PG_MAJOR-compatible pgrust build, found major $major: $version_line"
        return 1
    fi
    if [ -z "$major" ]; then
        warn "$label" "could not parse PostgreSQL compatibility major from: $version_line"
    else
        pass "$label" "$version_line"
    fi
    return 0
}

port_in_use() {
    # Returns 0 if port is in use on 127.0.0.1, 1 if bind succeeded, 2 if
    # neither probe helper is available.
    local port=$1
    if command -v python3 >/dev/null 2>&1; then
        if python3 - "$port" <<'PY' >/dev/null 2>&1
import socket, sys
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
except OSError:
    sys.exit(0)
finally:
    s.close()
sys.exit(1)
PY
        then
            return 0
        fi
        return 1
    fi
    if command -v lsof >/dev/null 2>&1; then
        if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi
    return 2
}

check_port() {
    local label=$1
    local port=$2
    local rc=0
    validate_port "$port" || rc=$?
    if [ "$rc" -eq 2 ]; then
        fail "port.$label" "port $port is refused (5432 is reserved for the operator's main PostgreSQL instance)"
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        fail "port.$label" "invalid port '$port' (need integer 1024-65535, not 5432)"
        return 0
    fi
    rc=0
    port_in_use "$port" || rc=$?
    if [ "$rc" -eq 0 ]; then
        fail "port.$label" "port $port is already in use on 127.0.0.1"
    elif [ "$rc" -eq 1 ]; then
        pass "port.$label" "port $port is free on 127.0.0.1"
    else
        warn "port.$label" "port $port not probed (python3/lsof unavailable); choose a non-default port"
    fi
}

info "pgrust replication preflight (scope: $SCOPE)"
info "work-dir: $WORK_DIR"
info ""

# --- Environment prerequisites ---------------------------------------------

for tool in mktemp sed awk grep date; do
    if command -v "$tool" >/dev/null 2>&1; then
        pass "env.$tool" "$(command -v "$tool")"
    else
        fail "env.$tool" "required POSIX utility not found"
    fi
done

if [ ! -d "$WORK_DIR" ]; then
    fail "work_dir" "does not exist or is not a directory: $WORK_DIR"
elif [ ! -w "$WORK_DIR" ]; then
    fail "work_dir" "not writable: $WORK_DIR"
else
    if PROBE_DIR=$(mktemp -d "$WORK_DIR/pgrust-repl-preflight.XXXXXX" 2>/dev/null); then
        if [ -w "$PROBE_DIR" ] && printf 'probe\n' >"$PROBE_DIR/probe.txt" 2>/dev/null; then
            pass "work_dir" "$WORK_DIR writable (temporary probe removed)"
        else
            fail "work_dir" "created probe directory but could not write inside: $WORK_DIR"
        fi
        rmdir "$PROBE_DIR" >/dev/null 2>&1 || true
        rm -f -- "$PROBE_DIR/probe.txt" 2>/dev/null || true
        rm -rf -- "$PROBE_DIR" 2>/dev/null || true
        PROBE_DIR=""
    else
        fail "work_dir" "cannot create a temporary directory under: $WORK_DIR"
    fi
fi

# --- Official PostgreSQL 18 tools ------------------------------------------

NEED_OFFICIAL_SERVER=1
NEED_BACKUP_TOOLS=0
NEED_PG_DUMP_OPTIONAL=0
NEED_PGRUST=1
NEED_PGRUST_PHYSICAL=0

case "$SCOPE" in
    all)
        NEED_BACKUP_TOOLS=1
        NEED_PG_DUMP_OPTIONAL=1
        NEED_PGRUST_PHYSICAL=1
        ;;
    logical)
        NEED_PG_DUMP_OPTIONAL=1
        ;;
    physical)
        NEED_BACKUP_TOOLS=1
        NEED_PGRUST_PHYSICAL=1
        ;;
    reference)
        NEED_OFFICIAL_SERVER=1
        NEED_BACKUP_TOOLS=1
        NEED_PGRUST=0
        ;;
esac

PG_POSTGRES=$(resolve_pg_tool postgres)
PG_INITDB=$(resolve_pg_tool initdb)
PG_PSQL=$(resolve_pg_tool psql)
PG_BASEBACKUP=$(resolve_pg_tool pg_basebackup)
PG_VERIFYBACKUP=$(resolve_pg_tool pg_verifybackup)
PG_DUMP=$(resolve_pg_tool pg_dump)
PG_RESTORE=$(resolve_pg_tool pg_restore)

if [ "$NEED_OFFICIAL_SERVER" -eq 1 ]; then
    check_official_tool postgres "$PG_POSTGRES" || true
    check_official_tool initdb "$PG_INITDB" || true
fi
check_official_tool psql "$PG_PSQL" || true

if [ "$NEED_BACKUP_TOOLS" -eq 1 ]; then
    check_official_tool pg_basebackup "$PG_BASEBACKUP" || true
    check_official_tool pg_verifybackup "$PG_VERIFYBACKUP" || true
fi

if [ "$NEED_PG_DUMP_OPTIONAL" -eq 1 ]; then
    if [ -n "$PG_DUMP" ] && [ -x "$PG_DUMP" ]; then
        check_official_tool pg_dump "$PG_DUMP" || true
    else
        warn "pg18.pg_dump" "optional snapshot fallback unavailable (pg_dump not found; logical mode is unaffected)"
    fi
    if [ -n "$PG_RESTORE" ] && [ -x "$PG_RESTORE" ]; then
        pass "pg18.pg_restore" "found (not required by the drills; static snapshot uses psql)"
    else
        warn "pg18.pg_restore" "not found (not required; no native pgrust pg_restore anyway)"
    fi
fi

# --- pgrust binaries --------------------------------------------------------

if [ "$NEED_PGRUST" -eq 1 ]; then
    resolve_pgrust
    if [ -z "$PGRUST_POSTGRES_PATH" ]; then
        fail "pgrust.postgres" "not found (use --pgrust-bin DIR, --pgrust-postgres FILE, PGRUST_BIN_DIR or PGRUST_BIN; pgrust is not on PATH as 'postgres' because that may be stock PostgreSQL)"
    else
        if [ -x "$PGRUST_POSTGRES_PATH" ]; then
            check_pgrust_version "pgrust.postgres" "$PGRUST_POSTGRES_PATH" || true
        else
            fail "pgrust.postgres" "not executable: $PGRUST_POSTGRES_PATH"
        fi
    fi
    if [ -z "$PGRUST_INITDB_PATH" ]; then
        fail "pgrust.initdb" "not found (expected beside the pgrust postgres binary, or set --pgrust-initdb/PGRUST_INITDB)"
    else
        if [ -x "$PGRUST_INITDB_PATH" ]; then
            check_pgrust_version "pgrust.initdb" "$PGRUST_INITDB_PATH" || true
        else
            fail "pgrust.initdb" "not executable: $PGRUST_INITDB_PATH"
        fi
    fi
    if [ -n "$PGRUST_SHARE_DIR" ]; then
        pass "pgrust.share_tree" "$PGRUST_SHARE_DIR (postgres.bki present)"
    elif [ -n "$PGRUST_PGSHAREDIR" ]; then
        fail "pgrust.share_tree" "PGRUST_PGSHAREDIR/--pgrust-share-dir set but postgres.bki is missing under: $PGRUST_PGSHAREDIR"
    else
        warn "pgrust.share_tree" "postgres.bki not found beside the binary; set --pgrust-share-dir/PGRUST_PGSHAREDIR if server startup cannot find share/"
    fi
fi

# --- Ports ------------------------------------------------------------------

PORT_LABELS=()
PORT_VALUES=()
case "$SCOPE" in
    all)
        PORT_LABELS=(source target primary replica)
        PORT_VALUES=("$SOURCE_PORT" "$TARGET_PORT" "$PRIMARY_PORT" "$REPLICA_PORT")
        ;;
    logical)
        PORT_LABELS=(source target)
        PORT_VALUES=("$SOURCE_PORT" "$TARGET_PORT")
        ;;
    physical|reference)
        PORT_LABELS=(primary replica)
        PORT_VALUES=("$PRIMARY_PORT" "$REPLICA_PORT")
        ;;
esac

i=0
port_validation_ok=1
while [ "$i" -lt "${#PORT_LABELS[@]}" ]; do
    label=${PORT_LABELS[$i]}
    port=${PORT_VALUES[$i]}
    check_port "$label" "$port"
    i=$((i + 1))
done

# Duplicate port check.
i=0
while [ "$i" -lt "${#PORT_LABELS[@]}" ]; do
    j=$((i + 1))
    while [ "$j" -lt "${#PORT_LABELS[@]}" ]; do
        if [ "${PORT_VALUES[$i]}" = "${PORT_VALUES[$j]}" ]; then
            fail "port.unique" "ports for ${PORT_LABELS[$i]} and ${PORT_LABELS[$j]} are both ${PORT_VALUES[$i]}"
            port_validation_ok=0
        fi
        j=$((j + 1))
    done
    i=$((i + 1))
done
if [ "$port_validation_ok" -eq 1 ]; then
    pass "port.unique" "all configured ports are distinct"
fi

# --- Support matrix summary ------------------------------------------------

info ""
info "== Support matrix =="

pg_ready=1
for tool_path in "$PG_PSQL" "$PG_POSTGRES" "$PG_INITDB"; do
    if [ "$tool_path" = "" ] || [ ! -x "$tool_path" ]; then
        pg_ready=0
    fi
done
if [ "$SCOPE" = "physical" ] || [ "$SCOPE" = "reference" ] || [ "$SCOPE" = "all" ]; then
    for tool_path in "$PG_BASEBACKUP" "$PG_VERIFYBACKUP"; do
        if [ "$tool_path" = "" ] || [ ! -x "$tool_path" ]; then
            pg_ready=0
        fi
    done
fi
pgrust_ready=0
if [ -n "$PGRUST_POSTGRES_PATH" ] && [ -x "$PGRUST_POSTGRES_PATH" ] && [ -n "$PGRUST_INITDB_PATH" ] && [ -x "$PGRUST_INITDB_PATH" ]; then
    pgrust_ready=1
fi

if [ "$SCOPE" = "reference" ]; then
    if [ "$pg_ready" -eq 1 ]; then
        pass "native_pg18_reference" "official PG18 server/client tools available for native-to-native reference drills"
    else
        fail "native_pg18_reference" "official PG18 tools incomplete; set --pg-bin/PG_BIN"
    fi
else
    if [ "$SCOPE" = "logical" ] || [ "$SCOPE" = "all" ]; then
        if [ "$pg_ready" -eq 1 ] && [ "$pgrust_ready" -eq 1 ]; then
            pass "logical_drill_ready" "native PG18 source + pgrust subscriber prerequisites present; runtime behavior NEEDS-VERIFICATION (run scripts/replication/logical_drill.sh)"
        else
            fail "logical_drill_ready" "needs official PG18 psql/initdb/postgres and pgrust postgres/initdb (see rows above)"
        fi
        if [ "$pgrust_ready" -eq 1 ] && [ -n "$PG_DUMP" ] && [ -x "$PG_DUMP" ]; then
            pass "logical_snapshot_fallback" "pg_dump + pgrust target available (non-replicating snapshot fallback)"
        else
            warn "logical_snapshot_fallback" "unavailable without official pg_dump and pgrust binaries (logical replication mode does not require pg_dump)"
        fi
    fi
    if [ "$SCOPE" = "physical" ] || [ "$SCOPE" = "all" ]; then
        if [ "$pg_ready" -eq 1 ] && [ "$pgrust_ready" -eq 1 ]; then
            pass "physical_drill_ready" "official PG18 basebackup/verify tools + pgrust replica binaries present; runtime behavior NEEDS-VERIFICATION (run scripts/replication/physical_failover_drill.sh --no-promote first)"
        else
            fail "physical_drill_ready" "needs official PG18 initdb/postgres/psql/pg_basebackup/pg_verifybackup and pgrust postgres/initdb"
        fi
        warn "pgrust_promotion" "GATED: pgrust promotion is not production-validated; physical_failover_drill.sh exits 3 unless --experimental-pgrust-promote is passed on a disposable cluster. Keep native PG18 as source of truth and promote native PG18 standbys for failover."
    fi
    if [ "$NEED_PGRUST_PHYSICAL" -eq 1 ]; then
        : # informational only; the physical_drill_ready row carries the result
    fi
fi

info ""
info "Summary: PASS=$PASS_COUNT WARN=$WARN_COUNT FAIL=$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    info "Preflight result: FAIL"
    exit 1
fi
info "Preflight result: PASS"
exit 0
