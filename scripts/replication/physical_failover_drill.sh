#!/usr/bin/env bash
# physical_failover_drill.sh — physical streaming + read-only + promotion drill
# for a disposable native PostgreSQL 18 primary and a disposable replica
# (pgrust by default, or native PostgreSQL 18 for the reference self-check).
#
# Flow:
#   1. Preflight/validate tools, versions, ports and privileges.
#   2. Create (or guardedly use) a native PG18 primary with a test schema/table
#      seeded with rows; optionally create a physical replication slot.
#   3. Take an official PG18 pg_basebackup (-X stream -c fast) and verify it
#      with pg_verifybackup.
#   4. Create standby.signal and start the replica with primary_conninfo
#      (and primary_slot_name if configured); wait until it is in recovery.
#   5. Apply INSERT/UPDATE/DELETE on the primary, wait for replay LSN and
#      row-level checksum catch-up, observe lag, and verify the replica
#      rejects writes (read-only hot standby).
#   6. Promotion:
#        --replica-flavor native      promotes with pg_promote(true, timeout),
#                                     verifies data and accepts a probe write.
#        --replica-flavor pgrust      streaming verification runs, then the
#                                     script exits 3 (GATED) unless
#                                     --experimental-pgrust-promote is passed.
#                                     pgrust promotion is not a supported
#                                     production failover path; native PG18
#                                     remains the source of truth and native
#                                     PG18 standbys are promoted in production.
#        --no-promote                 stop after streaming verification, exit 0.
#        --experimental-pgrust-promote
#                                     Explicit disposable-only acknowledgement
#                                     to exercise pgrust pg_promote and verify
#                                     data/write acceptance after promotion.
#        --tls-scram                   Disposable-only TLS + SCRAM option:
#                                     generate a self-signed certificate in the
#                                     run dir, require hostssl + scram-sha-256
#                                     with a mode-0600 passfile, and use
#                                     sslmode=verify-full for psql/basebackup/
#                                     primary_conninfo. Non-SSL TCP is rejected.
#
# Safety:
#   - Disposable primary/replica use private Unix sockets, listen on
#     127.0.0.1, trust auth for local postgres, non-default ports (5432 is
#     refused for disposable listeners), and are stopped and removed on exit
#     unless --keep.
#   - Existing primaries require --allow-primary-writes, a database and test
#     schema both starting with "pgrust_drill_", and a fresh schema/slot name;
#     only objects created by this run are dropped at cleanup. The primary is
#     never stopped; only a disposable replica is created/stopped.
#   - Passwords are never printed or passed in argv; use PGPASSFILE via
#     --primary-passfile and passfile=... in primary_conninfo.
#
# Output: progress/diagnostics to stderr; one JSON report to stdout and
# --report FILE (and --keep keeps a copy in the run directory).
# Exit codes: 0 PASS, 1 error, 2 usage, 3 promotion gated (pgrust default).
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
PREFIX="pgrust_drill_"

REPLICA_FLAVOR=${PHYSICAL_REPLICA_FLAVOR:-pgrust}
PRIMARY_MODE=${REPL_PRIMARY_MODE:-auto}
PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_BIN=${PGRUST_BIN:-}
PGRUST_POSTGRES=${PGRUST_POSTGRES:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${REPL_WORK_DIR:-${TMPDIR:-/tmp}}
KEEP=0
DRY_RUN=0
TIMEOUT=${REPL_TIMEOUT:-90}
REPORT_FILE=${REPL_REPORT_FILE:-}
NO_PROMOTE=0
EXPERIMENTAL_PGRUST_PROMOTE=0
ALLOW_PRIMARY_WRITES=0
TLS_SCRAM=0
TLS_ROLE=pgrust_drill_repl
TLS_CERT=""
TLS_KEY=""
TLS_PASSFILE=""
TLS_MODE=disabled
TLS_AUTH=trust
TLS_SSLMODE=""
TLS_CLIENT_VERSION=""
TLS_REPLICA_CLIENT_VERSION=""
TLS_WALSENDER_SSL=0
TLS_WALSENDER_TLS_VERSION=""
TLS_NONSSL_REJECTED=0
TLS_POST_PROMOTE_VERSION=""
OPENSSL_BIN=""

PRIMARY_HOST=${REPL_PRIMARY_HOST:-}
PRIMARY_PORT=${REPL_PRIMARY_PORT:-}
PRIMARY_USER=${REPL_PRIMARY_USER:-}
PRIMARY_DB=${REPL_PRIMARY_DB:-}
PRIMARY_PASSFILE=${REPL_PRIMARY_PASSFILE:-}
REPLICA_PORT=${REPL_REPLICA_PORT:-}
SCHEMA=${PHYSICAL_SCHEMA:-}
SLOT=${PHYSICAL_SLOT:-}

PRIMARY_HOST_USE=""
PRIMARY_PORT_USE=""
PRIMARY_USER_USE=""
PRIMARY_DB_USE=""
PRIMARY_PASSFILE_USE=""
REPLICA_PORT_USE=""
PG_PSQL=""
PG_POSTGRES=""
PG_INITDB=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PGRUST_POSTGRES_PATH=""
PGRUST_SHARE_DIR=""
PRIMARY_VERSION_NUM=""
PRIMARY_VERSION=""
PRIMARY_VERSION_LINE=""
PRIMARY_WAL_LEVEL=""
REPLICA_VERSION_NUM=""
REPLICA_VERSION=""
REPLICA_VERSION_LINE=""

RUN_DIR=""
SOCKET_DIR=""
PRIMARY_DATA=""
PRIMARY_SOCK=""
REPLICA_DATA=""
REPLICA_SOCK=""
PRIMARY_LOG=""
REPLICA_LOG=""
STARTED_PRIMARY_PID=""
STARTED_REPLICA_PID=""
CREATED_PRIMARY_SCHEMA=0
CREATED_SLOT=0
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

PRIMARY_SEED_CHECKSUM=""
PRIMARY_POST_DML_CHECKSUM=""
REPLICA_POST_DML_CHECKSUM=""
POST_PROMOTE_CHECKSUM=""
PRIMARY_TARGET_LSN=""
REPLICA_REPLAY_LSN=""
LAG_BYTES=""
READ_ONLY_ENFORCED="false"
PRIMARY_DATA_CHECKSUMS=""
REPLICA_DATA_CHECKSUMS=""
PRIMARY_TIMELINE_HEX=""
PROMOTED_TIMELINE_HEX=""
PROMOTED_WALFILE=""
TIMELINE_BUMPED="false"
PROMOTION_PERFORMED="false"
PROMOTION_GATED="false"
PROMOTION_EXPERIMENTAL="false"
if [ "$REPLICA_FLAVOR" = "native" ]; then
    PROMOTION_PRODUCTION_SUPPORTED="true"
else
    PROMOTION_PRODUCTION_SUPPORTED="false"
fi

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
Usage: physical_failover_drill.sh [options]

Physical streaming drill: disposable native PostgreSQL 18 primary + disposable
replica, official PG18 pg_basebackup + pg_verifybackup, streaming catch-up and
read-only verification, then promotion (native) or a gated promotion report
(pgrust). Native PG18 is the source of truth; pgrust is the recommended
read-only analytical replica and is NOT a supported production failover target.

Options:
  --replica-flavor pgrust|native
                          Replica server flavor (default pgrust). native runs
                          the official PostgreSQL 18 reference promotion drill.
  --schema NAME           Test schema on the primary. Must start with
                          "pgrust_drill_" and be lower-case [a-z0-9_].
                          Default: pgrust_drill_<UTCstamp>_<pid>.
  --primary-mode auto|disposable|existing
                          Primary mode (default auto: existing if primary host
                          or database is provided via flag/env, else
                          disposable).
  --existing-primary      Shorthand for --primary-mode existing.
  --primary-host HOST     Existing primary host (default 127.0.0.1;
                          REPL_PRIMARY_HOST).
  --primary-port PORT     Existing primary port (default 5432;
                          REPL_PRIMARY_PORT).
  --primary-user USER     Primary user (default PGUSER or postgres;
                          REPL_PRIMARY_USER). Needs REPLICATION or superuser
                          for pg_basebackup and privilege to create the test
                          schema/table on an existing primary.
  --primary-db DB         Primary database for SQL setup/checks (disposable:
                          postgres). REQUIRED in existing mode; name must
                          start with "pgrust_drill_" (REPL_PRIMARY_DB).
  --primary-passfile FILE Password file (mode 0600) for psql/pg_basebackup;
                          its absolute path is embedded in primary_conninfo as
                          passfile=... (never the password itself).
  --allow-primary-writes  Explicit acknowledgement required with
                          --primary-mode existing before creating the
                          pgrust_drill_* schema/table and writing test rows on
                          the existing primary. Cleanup drops only the owned
                          test schema/slot.
  --slot NAME             Physical replication slot to create/use on the
                          primary (must start with "pgrust_drill_" and be
                          lower-case). Default on disposable primary:
                          <schema>_slot. Default on existing primary: no slot
                          (override with --slot NAME or --no-slot).
  --no-slot               Do not create/use a physical replication slot.
  --replica-port PORT     Disposable replica port (default 55443;
                          REPL_REPLICA_PORT; 5432 refused).
  --promote               Accepted for clarity (native default is promote;
                          pgrust default is gated unless
                          --experimental-pgrust-promote is passed).
  --no-promote            Stop after streaming/read-only verification; exit 0
                          without attempting promotion.
  --experimental-pgrust-promote
                          Explicit acknowledgement required to run
                          pg_promote() on a disposable pgrust replica. Sets
                          "experimental": true in the report; drill-only, not
                          production evidence. Without it, a pgrust run exits
                          3 after streaming verification with a gated report.
  --tls-scram             Disposable-primary-only TLS + SCRAM drill: generate
                          a self-signed certificate (SAN IP:127.0.0.1) in the
                          disposable run dir (requires openssl), configure
                          hostssl + scram-sha-256 with hostnossl TCP rejected,
                          and use a mode-0600 passfile plus sslmode=verify-full
                          for psql, pg_basebackup and primary_conninfo. The
                          generated password is never printed, passed in argv,
                          or written to the report/logs; the cert, key and
                          passfile are removed with the run dir unless --keep.

Tools:
  --pg-bin DIR            Official PostgreSQL 18 binaries (or PG_BIN):
                          pg_basebackup, pg_verifybackup, psql always;
                          initdb+postgres for a disposable primary. Must not
                          be pgrust binaries.
  --pgrust-bin DIR        pgrust binaries directory (or PGRUST_BIN_DIR);
                          required for --replica-flavor pgrust (postgres
                          binary; initdb is not needed for the replica).
  --pgrust-postgres FILE  Explicit pgrust postgres (or PGRUST_POSTGRES /
                          PGRUST_BIN when it is a file).
  --pgrust-share-dir DIR  pgrust share/ directory with postgres.bki (or
                          PGRUST_PGSHAREDIR; default searches beside binary).

Execution:
  --report FILE           Write JSON report to FILE (also printed to stdout).
  --work-dir DIR          Writable directory for the disposable run dir (or
                          REPL_WORK_DIR; default TMPDIR or /tmp).
  --timeout SECONDS       Readiness/catch-up/promote timeout (default 90).
  --keep                  Keep the local disposable run dir, logs, report copy
                          and short /tmp socket directory after stopping
                          servers. Existing-primary owned test objects (schema
                          and any created slot) are still cleaned up to avoid
                          orphan WAL retention.
  --dry-run, --check      Validate options, tools, versions, ports and
                          existing-primary connectivity/guards without
                          basebackup, writes, server start or temp dirs.
  -h, --help              Show this help.

Gated behavior:
  - A pgrust replica run without --experimental-pgrust-promote performs the
    streaming drill and then exits 3 ("PASS_WITH_GATED_PROMOTE") stating that
    pgrust promotion/failover is not production-supported and what to run
    instead. Use --replica-flavor native for the reference promotion drill or
    --no-promote for streaming-only verification.
  - pgrust promotion code paths exist in this checkout (pg_promote in
    crates/backend/utils/adt/adt_misc/src/builtins.rs; recovery/promote in
    crates/backend/access/transam/xlogrecovery), but pgrust as a primary or
    failover target is NEEDS-VERIFICATION and outside the analytical-replica
    wedge.

Exit codes: 0 PASS, 1 runtime/validation error, 2 usage error,
            3 promotion gated (pgrust default).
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

while [ $# -gt 0 ]; do
    case "$1" in
        --replica-flavor)
            need_value "$1" "$#"
            REPLICA_FLAVOR=$2
            shift 2
            ;;
        --replica-flavor=*)
            REPLICA_FLAVOR=${1#*=}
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
        --primary-mode)
            need_value "$1" "$#"
            PRIMARY_MODE=$2
            shift 2
            ;;
        --primary-mode=*)
            PRIMARY_MODE=${1#*=}
            shift
            ;;
        --existing-primary)
            PRIMARY_MODE=existing
            shift
            ;;
        --primary-host)
            need_value "$1" "$#"
            PRIMARY_HOST=$2
            shift 2
            ;;
        --primary-host=*)
            PRIMARY_HOST=${1#*=}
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
        --primary-user)
            need_value "$1" "$#"
            PRIMARY_USER=$2
            shift 2
            ;;
        --primary-user=*)
            PRIMARY_USER=${1#*=}
            shift
            ;;
        --primary-db)
            need_value "$1" "$#"
            PRIMARY_DB=$2
            shift 2
            ;;
        --primary-db=*)
            PRIMARY_DB=${1#*=}
            shift
            ;;
        --primary-passfile)
            need_value "$1" "$#"
            PRIMARY_PASSFILE=$2
            shift 2
            ;;
        --primary-passfile=*)
            PRIMARY_PASSFILE=${1#*=}
            shift
            ;;
        --allow-primary-writes)
            ALLOW_PRIMARY_WRITES=1
            shift
            ;;
        --slot)
            need_value "$1" "$#"
            SLOT=$2
            shift 2
            ;;
        --slot=*)
            SLOT=${1#*=}
            shift
            ;;
        --no-slot)
            SLOT=""
            NO_SLOT_REQUESTED=1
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
        --promote)
            NO_PROMOTE=0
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
        --tls-scram)
            TLS_SCRAM=1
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
NO_SLOT_REQUESTED=${NO_SLOT_REQUESTED:-0}

case "$REPLICA_FLAVOR" in
    pgrust|native) ;;
    *) usage_error "--replica-flavor must be pgrust or native (got '$REPLICA_FLAVOR')" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer number of seconds" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be at least 1 second"
fi
if [ "$EXPERIMENTAL_PGRUST_PROMOTE" -eq 1 ] && [ "$REPLICA_FLAVOR" != "pgrust" ]; then
    usage_error "--experimental-pgrust-promote only applies to --replica-flavor pgrust (native promotion is already the reference path)"
fi

PRIMARY_MODE_INPUT=$PRIMARY_MODE
case "$PRIMARY_MODE" in
    auto)
        if [ -n "$PRIMARY_HOST" ] || [ -n "$PRIMARY_DB" ]; then
            PRIMARY_MODE=existing
        else
            PRIMARY_MODE=disposable
        fi
        ;;
    disposable|existing) ;;
    *) usage_error "--primary-mode must be auto, disposable or existing (got '$PRIMARY_MODE_INPUT')" ;;
esac

if [ "$TLS_SCRAM" -eq 1 ] && [ "$PRIMARY_MODE" != "disposable" ]; then
    usage_error "--tls-scram requires a disposable primary (--primary-mode disposable); configure TLS/SCRAM on existing primary roles externally"
fi
if [ "$TLS_SCRAM" -eq 1 ]; then
    TLS_MODE="self-signed-disposable"
    TLS_AUTH="scram-sha-256"
    TLS_SSLMODE="verify-full"
fi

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
    *[!a-z0-9_]*) usage_error "--schema must be lower-case [a-z0-9_] (got '$SCHEMA')" ;;
esac
if [ "${#SCHEMA}" -gt 55 ]; then
    usage_error "--schema is too long (max 55 chars so derived slot names fit 63 bytes): ${#SCHEMA}"
fi

if [ "$PRIMARY_MODE" = existing ]; then
    PRIMARY_HOST_USE=${PRIMARY_HOST:-127.0.0.1}
    PRIMARY_PORT_USE=${PRIMARY_PORT:-5432}
    PRIMARY_USER_USE=${PRIMARY_USER:-${PGUSER:-postgres}}
    if [ -z "$PRIMARY_DB" ]; then
        usage_error "existing primary requires --primary-db/REPL_PRIMARY_DB (name must start with '$PREFIX')"
    fi
    PRIMARY_DB_USE=$PRIMARY_DB
    case "$PRIMARY_DB_USE" in
        "${PREFIX}"*) ;;
        *) usage_error "existing primary database must start with '$PREFIX' (got '$PRIMARY_DB_USE'); refusing to touch a non-test database" ;;
    esac
    if ! is_valid_ident "$PRIMARY_DB_USE"; then
        usage_error "existing primary database name must be a simple identifier (got '$PRIMARY_DB_USE')"
    fi
    if [ "$ALLOW_PRIMARY_WRITES" -ne 1 ]; then
        usage_error "existing primary mode requires --allow-primary-writes (creates the $SCHEMA test schema/table and writes rows on the existing primary)"
    fi
    PRIMARY_PASSFILE_USE=$PRIMARY_PASSFILE
    if [ -z "$SLOT" ] && [ "$NO_SLOT_REQUESTED" -eq 0 ]; then
        # Existing primary default: no slot.
        SLOT=""
    fi
else
    if [ -n "$PRIMARY_DB" ] && [ "$PRIMARY_DB" != "postgres" ]; then
        usage_error "disposable primary uses database 'postgres'; omit --primary-db or use --primary-mode existing"
    fi
    if [ -n "$PRIMARY_USER" ] && [ "$PRIMARY_USER" != "postgres" ]; then
        usage_error "disposable primary uses superuser 'postgres'; omit --primary-user or use --primary-mode existing"
    fi
    if [ -n "$PRIMARY_HOST" ] && [ "$PRIMARY_HOST" != "127.0.0.1" ]; then
        usage_error "disposable primary binds 127.0.0.1 only; omit --primary-host or use --primary-mode existing"
    fi
    PRIMARY_HOST_USE=127.0.0.1
    PRIMARY_PORT_USE=${PRIMARY_PORT:-55442}
    PRIMARY_USER_USE=postgres
    PRIMARY_DB_USE=postgres
    PRIMARY_PASSFILE_USE=""
    if [ -z "$SLOT" ] && [ "$NO_SLOT_REQUESTED" -eq 0 ]; then
        SLOT="${SCHEMA}_slot"
    fi
    validate_disposable_port primary "$PRIMARY_PORT_USE"
fi

REPLICA_PORT_USE=${REPLICA_PORT:-55443}
validate_disposable_port replica "$REPLICA_PORT_USE"
if [ "$PRIMARY_MODE" = disposable ] && [ "$PRIMARY_PORT_USE" = "$REPLICA_PORT_USE" ]; then
    usage_error "disposable primary and replica ports must differ (both $PRIMARY_PORT_USE)"
fi

if [ -n "$SLOT" ]; then
    case "$SLOT" in
        "${PREFIX}"*) ;;
        *) usage_error "--slot must start with '$PREFIX' (got '$SLOT'); refusing to create/drop a non-test slot" ;;
    esac
    if ! is_valid_ident "$SLOT"; then
        usage_error "--slot must be a valid unquoted lower-case identifier [a-z_][a-z0-9_]* (got '$SLOT')"
    fi
    case "$SLOT" in
        *[!a-z0-9_]*) usage_error "--slot must be lower-case [a-z0-9_] (got '$SLOT')" ;;
    esac
    if [ "${#SLOT}" -gt 63 ]; then
        usage_error "--slot is too long (max 63 bytes): ${#SLOT}"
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
            die "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable (set --pg-bin/PG_BIN; pgrust tarballs do not ship pg_basebackup/pg_verifybackup)"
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

if [ "$TLS_SCRAM" -eq 1 ]; then
    if command -v openssl >/dev/null 2>&1; then
        OPENSSL_BIN=$(command -v openssl)
    else
        die "--tls-scram requires openssl to generate a disposable self-signed certificate/key"
    fi
fi

PG_PSQL=$(resolve_official_tool psql)
PG_BASEBACKUP=$(resolve_official_tool pg_basebackup)
PG_VERIFYBACKUP=$(resolve_official_tool pg_verifybackup)
verify_official_tool psql "$PG_PSQL" 1 || true
verify_official_tool pg_basebackup "$PG_BASEBACKUP" 1 || true
verify_official_tool pg_verifybackup "$PG_VERIFYBACKUP" 1 || true

if [ "$PRIMARY_MODE" = disposable ]; then
    PG_POSTGRES=$(resolve_official_tool postgres)
    PG_INITDB=$(resolve_official_tool initdb)
    verify_official_tool postgres "$PG_POSTGRES" 1 || true
    verify_official_tool initdb "$PG_INITDB" 1 || true
fi

if [ "$REPLICA_FLAVOR" = native ]; then
    if [ -z "$PG_POSTGRES" ]; then
        PG_POSTGRES=$(resolve_official_tool postgres)
    fi
    verify_official_tool postgres "$PG_POSTGRES" 1 || true
elif [ "$REPLICA_FLAVOR" = pgrust ]; then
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
        fi
    elif [ -n "$PGRUST_POSTGRES_PATH" ]; then
        pgdir=$(dirname "$PGRUST_POSTGRES_PATH")
        if [ -f "$pgdir/share/postgres.bki" ]; then
            PGRUST_SHARE_DIR="$pgdir/share"
        elif [ -f "$pgdir/../share/postgresql/postgres.bki" ]; then
            PGRUST_SHARE_DIR="$pgdir/../share/postgresql"
        fi
    fi
fi

# --- Connection helpers -----------------------------------------------------

psql_cmd() {
    local host=$1 port=$2 user=$3 db=$4 passfile=$5
    shift 5
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if [ -n "$passfile" ]; then
            PGPASSFILE="$passfile" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CERT" PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
        else
            PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CERT" PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
        fi
    elif [ -n "$passfile" ]; then
        PGPASSFILE="$passfile" PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
    else
        PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$host" -p "$port" -U "$user" -d "$db" "$@"
    fi
}

primary_psql() {
    psql_cmd "$PRIMARY_HOST_USE" "$PRIMARY_PORT_USE" "$PRIMARY_USER_USE" "$PRIMARY_DB_USE" "$PRIMARY_PASSFILE_USE" "$@"
}

replica_psql() {
    if [ "$TLS_SCRAM" -eq 1 ]; then
        psql_cmd "$REPLICA_SOCK" "$REPLICA_PORT_USE" "postgres" "$PRIMARY_DB_USE" "" "$@"
    else
        psql_cmd "127.0.0.1" "$REPLICA_PORT_USE" "postgres" "$PRIMARY_DB_USE" "" "$@"
    fi
}

primary_sql() {
    printf '%s\n' "$1" | primary_psql -q >/dev/null
}

# --- Existing-primary checks (read-only) ------------------------------------

if [ "$PRIMARY_MODE" = existing ]; then
    if [ -n "$PRIMARY_PASSFILE_USE" ]; then
        if [ ! -f "$PRIMARY_PASSFILE_USE" ] || [ ! -r "$PRIMARY_PASSFILE_USE" ]; then
            die "--primary-passfile is not readable: $PRIMARY_PASSFILE_USE"
        fi
    fi
    if ! PRIMARY_META=$(primary_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), current_setting('wal_level'), version()" 2>&1); then
        die "cannot connect to existing primary $PRIMARY_HOST_USE:$PRIMARY_PORT_USE/$PRIMARY_DB_USE as $PRIMARY_USER_USE: $PRIMARY_META"
    fi
    PRIMARY_META=$(printf '%s' "$PRIMARY_META" | tr '\n' ' ')
    PRIMARY_VERSION_NUM=${PRIMARY_META%%|*}
    PRIMARY_META_REST=${PRIMARY_META#*|}
    PRIMARY_VERSION=${PRIMARY_META_REST%%|*}
    PRIMARY_META_REST=${PRIMARY_META_REST#*|}
    PRIMARY_WAL_LEVEL=${PRIMARY_META_REST%%|*}
    PRIMARY_VERSION_LINE=${PRIMARY_META_REST#*|}
    case "$PRIMARY_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "existing primary is not PostgreSQL 18 compatible (server_version_num='$PRIMARY_VERSION_NUM')" ;;
    esac
    case "$PRIMARY_VERSION_LINE" in
        *pgrust*|*PGRUST*) die "existing primary reports pgrust, not native PostgreSQL 18; pgrust is not an approved source of truth/primary: $PRIMARY_VERSION_LINE" ;;
    esac
    case "$PRIMARY_WAL_LEVEL" in
        replica|logical) ;;
        *) die "existing primary wal_level is '$PRIMARY_WAL_LEVEL'; physical streaming requires replica or logical" ;;
    esac
    PRIMARY_CAN_REPL=$(primary_psql -At -c "SELECT CASE WHEN rolsuper OR rolreplication THEN 'yes' ELSE 'no' END FROM pg_roles WHERE rolname = current_user" 2>&1) || die "cannot inspect replication privilege on existing primary: $PRIMARY_CAN_REPL"
    if [ "$PRIMARY_CAN_REPL" != "yes" ]; then
        die "existing primary role '$PRIMARY_USER_USE' needs REPLICATION (or superuser) for pg_basebackup"
    fi
    n=$(primary_psql -At -c "SELECT count(*) FROM pg_namespace WHERE nspname = '$SCHEMA'" 2>&1) || die "cannot inspect existing primary schema: $n"
    if [ "$n" != "0" ]; then
        die "schema '$SCHEMA' already exists on existing primary; choose a fresh schema under '$PREFIX' (refusing to touch existing objects)"
    fi
    if [ -n "$SLOT" ]; then
        n=$(primary_psql -At -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>&1) || die "cannot inspect existing primary slots: $n"
        if [ "$n" != "0" ]; then
            die "replication slot '$SLOT' already exists on existing primary; choose a fresh slot under '$PREFIX' (refusing)"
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
    info "replica_flavor=$REPLICA_FLAVOR primary_mode=$PRIMARY_MODE schema=$SCHEMA slot=${SLOT:-<none>}"
    info "primary=$PRIMARY_HOST_USE:$PRIMARY_PORT_USE/$PRIMARY_DB_USE replica=127.0.0.1:$REPLICA_PORT_USE"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        info "tls: enabled mode=$TLS_MODE auth=$TLS_AUTH sslmode=$TLS_SSLMODE (self-signed cert + generated passfile in disposable run dir; secret not printed)"
    else
        info "tls: disabled (localhost trust)"
    fi
    if [ "$NO_PROMOTE" -eq 1 ]; then
        info "promotion: skipped (--no-promote)"
    elif [ "$REPLICA_FLAVOR" = "pgrust" ] && [ "$EXPERIMENTAL_PGRUST_PROMOTE" -ne 1 ]; then
        info "promotion: GATED (pgrust requires --experimental-pgrust-promote; exit 3 after streaming verification)"
    else
        info "promotion: would run pg_promote(true, $TIMEOUT)"
    fi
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
        printf '  "drill": "physical_failover",\n'
        printf '  "status": %s,\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": %s,\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": %s,\n' "$(json_escape "$now_utc")"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "replica_flavor": %s,\n' "$(json_escape "$REPLICA_FLAVOR")"
        printf '  "schema": %s,\n' "$(json_escape "$SCHEMA")"
        printf '  "slot": %s,\n' "$(json_escape "$SLOT")"
        printf '  "primary": {"mode": %s, "host": %s, "port": %s, "database": %s, "user": %s, "server_version_num": %s, "server_version": %s, "wal_level": %s, "version": %s},\n' \
            "$(json_escape "$PRIMARY_MODE")" "$(json_escape "$PRIMARY_HOST_USE")" "$PRIMARY_PORT_USE" \
            "$(json_escape "$PRIMARY_DB_USE")" "$(json_escape "$PRIMARY_USER_USE")" \
            "$(json_escape "$PRIMARY_VERSION_NUM")" "$(json_escape "$PRIMARY_VERSION")" \
            "$(json_escape "$PRIMARY_WAL_LEVEL")" "$(json_escape "$PRIMARY_VERSION_LINE")"
        printf '  "replica": {"flavor": %s, "host": "127.0.0.1", "port": %s, "server_version_num": %s, "server_version": %s, "version": %s},\n' \
            "$(json_escape "$REPLICA_FLAVOR")" "$REPLICA_PORT_USE" "$(json_escape "$REPLICA_VERSION_NUM")" \
            "$(json_escape "$REPLICA_VERSION")" "$(json_escape "$REPLICA_VERSION_LINE")"
        printf '  "promotion": {"performed": %s, "gated": %s, "experimental_pgrust_promote": %s, "production_supported": %s, "primary_lsn": %s, "replica_replay_lsn": %s, "lag_bytes": %s, "read_only_enforced": %s, "timeline_bumped": %s, "primary_timeline": %s, "promoted_timeline": %s},\n' \
            "$PROMOTION_PERFORMED" "$PROMOTION_GATED" "$(json_bool "$EXPERIMENTAL_PGRUST_PROMOTE")" \
            "$PROMOTION_PRODUCTION_SUPPORTED" "$(json_escape "$PRIMARY_TARGET_LSN")" \
            "$(json_escape "$REPLICA_REPLAY_LSN")" "$(json_escape "$LAG_BYTES")" "$READ_ONLY_ENFORCED" \
            "$TIMELINE_BUMPED" "$(json_escape "$PRIMARY_TIMELINE_HEX")" "$(json_escape "$PROMOTED_TIMELINE_HEX")"
        printf '  "tls": {"enabled": %s, "mode": %s, "auth": %s, "sslmode": %s, "nonssl_rejected": %s, "client_ssl_version": %s, "replica_client_ssl_version": %s, "walsender_ssl": %s, "walsender_tls_version": %s, "post_promote_ssl_version": %s},\n' \
            "$(json_bool "$TLS_SCRAM")" "$(json_escape "$TLS_MODE")" "$(json_escape "$TLS_AUTH")" \
            "$(json_escape "$TLS_SSLMODE")" "$(json_bool "$TLS_NONSSL_REJECTED")" \
            "$(json_escape "$TLS_CLIENT_VERSION")" "$(json_escape "$TLS_REPLICA_CLIENT_VERSION")" \
            "$(json_bool "$TLS_WALSENDER_SSL")" "$(json_escape "$TLS_WALSENDER_TLS_VERSION")" \
            "$(json_escape "$TLS_POST_PROMOTE_VERSION")"
        printf '  "steps": [%s],\n' "$steps_json"
        printf '  "checks": {"primary_seed_checksum": %s, "primary_post_dml_checksum": %s, "replica_post_dml_checksum": %s, "post_promote_checksum": %s, "primary_data_checksums": %s, "replica_data_checksums": %s},\n' \
            "$(json_escape "$PRIMARY_SEED_CHECKSUM")" "$(json_escape "$PRIMARY_POST_DML_CHECKSUM")" \
            "$(json_escape "$REPLICA_POST_DML_CHECKSUM")" "$(json_escape "$POST_PROMOTE_CHECKSUM")" \
            "$(json_escape "$PRIMARY_DATA_CHECKSUMS")" "$(json_escape "$REPLICA_DATA_CHECKSUMS")"
        printf '  "cleanup": {"run_dir_kept": %s, "run_dir_removed": %s, "existing_objects_cleaned": %s, "detail": %s}\n' \
            "$(json_bool "$RUN_DIR_KEPT")" "$(json_bool "$RUN_DIR_REMOVED")" \
            "$(json_bool "$EXISTING_OBJECTS_CLEANED")" "$(json_escape "$CLEANUP_DETAIL")"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-physical-report.XXXXXX") || {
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
cleanup_existing_objects() {
    local n slot_exists attempt
    set +e
    if [ "$PRIMARY_MODE" = existing ] && [ "$CREATED_PRIMARY_SCHEMA" -eq 1 ]; then
        if [ -n "$SLOT" ] && [ "$CREATED_SLOT" -eq 1 ]; then
            slot_exists=$(primary_psql -At -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>/dev/null)
            if [ "$slot_exists" = "1" ]; then
                attempt=0
                while [ "$attempt" -lt 25 ]; do
                    if primary_psql -q -c "SELECT pg_drop_replication_slot('$SLOT');" >>"${RUN_DIR:-/tmp}/cleanup.log" 2>&1; then
                        break
                    fi
                    sleep 0.2
                    attempt=$((attempt + 1))
                done
                slot_exists=$(primary_psql -At -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>/dev/null)
                if [ "$slot_exists" = "1" ]; then
                    EXISTING_OBJECTS_CLEANED=0
                    CLEANUP_DETAIL="${CLEANUP_DETAIL}Physical replication slot $SLOT remains on existing primary; "
                fi
            fi
        fi
        if ! primary_sql "DROP SCHEMA IF EXISTS \"$SCHEMA\" CASCADE;" >>"${RUN_DIR:-/tmp}/cleanup.log" 2>&1; then
            EXISTING_OBJECTS_CLEANED=0
            CLEANUP_DETAIL="${CLEANUP_DETAIL}Cannot drop schema $SCHEMA on existing primary; "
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
        # Stop the disposable replica first so it releases the physical slot
        # and no WAL sender remains active before dropping primary objects.
        if [ -n "$STARTED_REPLICA_PID" ]; then
            stop_process "$STARTED_REPLICA_PID"
            STARTED_REPLICA_PID=""
        fi
        cleanup_existing_objects
        if [ -n "$STARTED_PRIMARY_PID" ]; then
            stop_process "$STARTED_PRIMARY_PID"
            STARTED_PRIMARY_PID=""
        fi
        if [ "$EXISTING_OBJECTS_CLEANED" -eq 0 ]; then
            if [ "$FINAL_STATUS" != "FAIL" ]; then
                FINAL_STATUS=FAIL
                FINAL_EXIT=1
            fi
            if [ -z "$ERROR_MESSAGE" ]; then
                ERROR_MESSAGE="cleanup left objects on an existing primary: $CLEANUP_DETAIL"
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

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-physical-drill.XXXXXX") || die "cannot create temporary run directory under $WORK_DIR"
# Unix socket paths have a ~104-byte limit (macOS); keep them in a short
# private directory under /tmp rather than under a long TMPDIR.
SOCKET_DIR=$(mktemp -d "/tmp/pgrust-repl-sock.XXXXXX") || die "cannot create short socket directory under /tmp"
PRIMARY_DATA="$RUN_DIR/primary-data"
PRIMARY_SOCK="$SOCKET_DIR"
REPLICA_DATA="$RUN_DIR/replica-data"
REPLICA_SOCK="$SOCKET_DIR"
PRIMARY_LOG="$RUN_DIR/primary.log"
REPLICA_LOG="$RUN_DIR/replica.log"
info "run directory: $RUN_DIR"
info "socket directory: $SOCKET_DIR"

# --- Start disposable primary ----------------------------------------------

LAST_STARTED_PID=""

start_primary_bg() {
    local bin=$1 data=$2 sock=$3 port=$4 log=$5
    if [ "$TLS_SCRAM" -eq 1 ]; then
        "$bin" -D "$data" -k "$sock" -p "$port" \
            -c listen_addresses=127.0.0.1 \
            -c wal_level=replica \
            -c max_wal_senders=10 \
            -c max_replication_slots=10 \
            -c ssl=on \
            -c "ssl_cert_file=$TLS_CERT" \
            -c "ssl_key_file=$TLS_KEY" \
            -c password_encryption=scram-sha-256 \
            >>"$log" 2>&1 &
    else
        "$bin" -D "$data" -k "$sock" -p "$port" \
            -c listen_addresses=127.0.0.1 \
            -c wal_level=replica \
            -c max_wal_senders=10 \
            -c max_replication_slots=10 \
            >>"$log" 2>&1 &
    fi
    LAST_STARTED_PID=$!
}

wait_for_psql_ready() {
    local label=$1 host=$2 port=$3 user=$4 db=$5 passfile=$6 pid=$7 log=$8
    local deadline out
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            printf '%s: error: %s server exited before becoming ready; log tail:\n' "$SCRIPT_NAME" "$label" >&2
            tail -n 40 "$log" >&2 || true
            return 1
        fi
        out=$(psql_cmd "$host" "$port" "$user" "$db" "$passfile" -At -c "SELECT 1" 2>/dev/null || true)
        if [ "$out" = "1" ]; then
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

table_checksum_on() {
    local side=$1
    local sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;"
    if [ "$side" = primary ]; then
        primary_psql -At -c "$sql"
    else
        replica_psql -At -c "$sql"
    fi
}

if [ "$PRIMARY_MODE" = disposable ]; then
    info "initializing disposable native PostgreSQL 18 primary"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        mkdir -p "$RUN_DIR/tls" || die "cannot create TLS run subdirectory"
        TLS_CERT="$RUN_DIR/tls/server.crt"
        TLS_KEY="$RUN_DIR/tls/server.key"
        TLS_PASSFILE="$RUN_DIR/tls/pgpass"
        info "generating disposable self-signed TLS certificate (SAN IP:127.0.0.1)"
        if ! "$OPENSSL_BIN" req -new -x509 -days 1 -nodes -newkey rsa:2048 \
            -keyout "$TLS_KEY" -out "$TLS_CERT" -subj "/CN=127.0.0.1" \
            -addext "subjectAltName=IP:127.0.0.1" \
            -addext "basicConstraints=critical,CA:TRUE" \
            >"$RUN_DIR/tls/openssl.log" 2>&1; then
            tail -n 40 "$RUN_DIR/tls/openssl.log" >&2 || true
            die "openssl failed to generate disposable TLS certificate"
        fi
        chmod 600 "$TLS_KEY"
        chmod 644 "$TLS_CERT"
        TLS_PASSWORD=$("$OPENSSL_BIN" rand -hex 16) || die "cannot generate disposable TLS/SCRAM password"
        umask 077
        printf '127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n' \
            "$PRIMARY_PORT_USE" "$TLS_ROLE" "$TLS_PASSWORD" \
            "$REPLICA_PORT_USE" "$TLS_ROLE" "$TLS_PASSWORD" >"$TLS_PASSFILE" || die "cannot write disposable passfile"
        chmod 600 "$TLS_PASSFILE"
        PRIMARY_USER_USE=$TLS_ROLE
        PRIMARY_PASSFILE_USE=$TLS_PASSFILE
        if ! "$PG_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 -U postgres \
            --auth-local=trust --auth-host=scram-sha-256 --data-checksums >"$RUN_DIR/primary-initdb.log" 2>&1; then
            tail -n 40 "$RUN_DIR/primary-initdb.log" >&2 || true
            die "native PostgreSQL 18 initdb failed for disposable primary"
        fi
        cat >"$PRIMARY_DATA/pg_hba.conf" <<'EOF'
local   all             all                                     trust
hostssl replication     all             127.0.0.1/32            scram-sha-256
hostssl all             all             127.0.0.1/32            scram-sha-256
hostnossl all           all             127.0.0.1/32            reject
hostnossl replication   all             127.0.0.1/32            reject
EOF
    else
        if ! "$PG_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 -U postgres -A trust --data-checksums >"$RUN_DIR/primary-initdb.log" 2>&1; then
            tail -n 40 "$RUN_DIR/primary-initdb.log" >&2 || true
            die "native PostgreSQL 18 initdb failed for disposable primary"
        fi
    fi
    start_primary_bg "$PG_POSTGRES" "$PRIMARY_DATA" "$PRIMARY_SOCK" "$PRIMARY_PORT_USE" "$PRIMARY_LOG"
    STARTED_PRIMARY_PID=$LAST_STARTED_PID
    PRIMARY_WAIT_HOST=$PRIMARY_HOST_USE
    PRIMARY_WAIT_USER=$PRIMARY_USER_USE
    if [ "$TLS_SCRAM" -eq 1 ]; then
        PRIMARY_WAIT_HOST=$PRIMARY_SOCK
        PRIMARY_WAIT_USER=postgres
    fi
    if ! wait_for_psql_ready "primary" "$PRIMARY_WAIT_HOST" "$PRIMARY_PORT_USE" "$PRIMARY_WAIT_USER" "$PRIMARY_DB_USE" "" "$STARTED_PRIMARY_PID" "$PRIMARY_LOG"; then
        die "disposable primary failed to become ready"
    fi
    if [ "$TLS_SCRAM" -eq 1 ]; then
        info "creating disposable replication role $TLS_ROLE with scram-sha-256 password (not printed)"
        if ! printf 'CREATE ROLE %s LOGIN REPLICATION PASSWORD %s;\nGRANT CREATE ON DATABASE postgres TO %s;\nGRANT pg_read_all_settings, pg_read_all_stats TO %s;\n' \
            "$TLS_ROLE" "'$TLS_PASSWORD'" "$TLS_ROLE" "$TLS_ROLE" | \
            psql_cmd "$PRIMARY_SOCK" "$PRIMARY_PORT_USE" "postgres" "$PRIMARY_DB_USE" "" -q >"$RUN_DIR/tls/role-setup.log" 2>&1; then
            tail -n 40 "$RUN_DIR/tls/role-setup.log" >&2 || true
            die "failed to create disposable TLS/SCRAM role on primary"
        fi
    fi
    if ! PRIMARY_META=$(primary_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), current_setting('wal_level'), version()" 2>&1); then
        die "cannot query disposable primary metadata: $PRIMARY_META"
    fi
    PRIMARY_META=$(printf '%s' "$PRIMARY_META" | tr '\n' ' ')
    PRIMARY_VERSION_NUM=${PRIMARY_META%%|*}
    PRIMARY_META_REST=${PRIMARY_META#*|}
    PRIMARY_VERSION=${PRIMARY_META_REST%%|*}
    PRIMARY_META_REST=${PRIMARY_META_REST#*|}
    PRIMARY_WAL_LEVEL=${PRIMARY_META_REST%%|*}
    PRIMARY_VERSION_LINE=${PRIMARY_META_REST#*|}
    case "$PRIMARY_VERSION_NUM" in
        18[0-9][0-9][0-9][0-9]) ;;
        *) die "disposable primary is not PostgreSQL 18 (server_version_num='$PRIMARY_VERSION_NUM')" ;;
    esac
    case "$PRIMARY_VERSION_LINE" in
        *pgrust*|*PGRUST*) die "disposable primary unexpectedly reports pgrust: $PRIMARY_VERSION_LINE" ;;
    esac
fi
info "primary: $PRIMARY_VERSION_LINE (wal_level=$PRIMARY_WAL_LEVEL)"

# --- Prepare test schema/data on primary and replication slot ----------------

t0=$(date +%s)
if ! primary_sql "CREATE SCHEMA \"$SCHEMA\";"; then
    die "failed to create test schema on primary"
fi
CREATED_PRIMARY_SCHEMA=1
if ! primary_sql "CREATE TABLE \"$SCHEMA\".\"items\" (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30);"; then
    die "failed to create/seed test table on primary"
fi
PRIMARY_SEED_CHECKSUM=$(table_checksum_on primary) || die "cannot compute primary seed checksum"
record_step "primary_test_schema" "PASS" "schema=$SCHEMA table=items seeded with 3 rows on primary ($PRIMARY_MODE); checksum=$PRIMARY_SEED_CHECKSUM" "$(( $(date +%s) - t0 ))"

if [ -n "$SLOT" ]; then
    t0=$(date +%s)
    if ! primary_sql "SELECT pg_create_physical_replication_slot('$SLOT');"; then
        die "failed to create physical replication slot $SLOT on primary"
    fi
    CREATED_SLOT=1
    record_step "create_physical_slot" "PASS" "slot=$SLOT on primary" "$(( $(date +%s) - t0 ))"
else
    record_step "create_physical_slot" "SKIP" "no physical slot requested; streaming relies on primary WAL retention (use --slot in production)" "0"
fi

# --- Basebackup with official pg_basebackup + verify ------------------------

t0=$(date +%s)
BASEBACKUP_LOG="$RUN_DIR/basebackup.log"
if [ -n "$PRIMARY_PASSFILE_USE" ] && [ "$TLS_SCRAM" -eq 1 ]; then
    if ! PGPASSFILE="$PRIMARY_PASSFILE_USE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CERT" "$PG_BASEBACKUP" -h "$PRIMARY_HOST_USE" -p "$PRIMARY_PORT_USE" -U "$PRIMARY_USER_USE" -D "$REPLICA_DATA" -X stream -c fast -w >"$BASEBACKUP_LOG" 2>&1; then
        tail -n 40 "$BASEBACKUP_LOG" >&2 || true
        die "pg_basebackup failed"
    fi
elif [ -n "$PRIMARY_PASSFILE_USE" ]; then
    if ! PGPASSFILE="$PRIMARY_PASSFILE_USE" "$PG_BASEBACKUP" -h "$PRIMARY_HOST_USE" -p "$PRIMARY_PORT_USE" -U "$PRIMARY_USER_USE" -D "$REPLICA_DATA" -X stream -c fast -w >"$BASEBACKUP_LOG" 2>&1; then
        tail -n 40 "$BASEBACKUP_LOG" >&2 || true
        die "pg_basebackup failed"
    fi
else
    if ! "$PG_BASEBACKUP" -h "$PRIMARY_HOST_USE" -p "$PRIMARY_PORT_USE" -U "$PRIMARY_USER_USE" -D "$REPLICA_DATA" -X stream -c fast -w >"$BASEBACKUP_LOG" 2>&1; then
        tail -n 40 "$BASEBACKUP_LOG" >&2 || true
        die "pg_basebackup failed"
    fi
fi
for required in PG_VERSION global/pg_control backup_manifest; do
    if [ ! -e "$REPLICA_DATA/$required" ]; then
        die "pg_basebackup completed but replica data is missing $required"
    fi
done
record_step "pg_basebackup" "PASS" "official PG18 pg_basebackup -X stream -c fast into disposable replica data dir" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
VERIFY_LOG="$RUN_DIR/verifybackup.log"
if ! "$PG_VERIFYBACKUP" "$REPLICA_DATA" >"$VERIFY_LOG" 2>&1; then
    tail -n 40 "$VERIFY_LOG" >&2 || true
    die "pg_verifybackup failed on basebackup"
fi
record_step "pg_verifybackup" "PASS" "pg_verifybackup verified backup_manifest" "$(( $(date +%s) - t0 ))"

# --- Configure and start disposable replica ---------------------------------

t0=$(date +%s)
: >"$REPLICA_DATA/standby.signal" || die "failed to create standby.signal in replica data dir"

PRIMARY_CONNINFO="host=$(conninfo_value "$PRIMARY_HOST_USE") port=$PRIMARY_PORT_USE user=$(conninfo_value "$PRIMARY_USER_USE") application_name=pgrust_drill_replica connect_timeout=10"
if [ -n "$PRIMARY_PASSFILE_USE" ]; then
    PASSFILE_ABS=$PRIMARY_PASSFILE_USE
    case "$PASSFILE_ABS" in
        /*) ;;
        *) PASSFILE_ABS=$(cd "$(dirname "$PASSFILE_ABS")" && pwd -P)/$(basename "$PASSFILE_ABS") ;;
    esac
    PRIMARY_CONNINFO="$PRIMARY_CONNINFO passfile=$(conninfo_value "$PASSFILE_ABS")"
fi
if [ "$TLS_SCRAM" -eq 1 ]; then
    PRIMARY_CONNINFO="$PRIMARY_CONNINFO sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CERT")"
fi

REPLICA_CMD=()
if [ "$REPLICA_FLAVOR" = "pgrust" ]; then
    REPLICA_CMD=("$PGRUST_POSTGRES_PATH" -D "$REPLICA_DATA" -k "$REPLICA_SOCK" -p "$REPLICA_PORT_USE" \
        -c listen_addresses=127.0.0.1 \
        -c io_method=sync \
        -c max_stack_depth=60000 \
        -c hot_standby=on \
        -c "primary_conninfo=$PRIMARY_CONNINFO")
else
    REPLICA_CMD=("$PG_POSTGRES" -D "$REPLICA_DATA" -k "$REPLICA_SOCK" -p "$REPLICA_PORT_USE" \
        -c listen_addresses=127.0.0.1 \
        -c hot_standby=on \
        -c "primary_conninfo=$PRIMARY_CONNINFO")
fi
if [ -n "$SLOT" ]; then
    REPLICA_CMD+=(-c "primary_slot_name=$SLOT")
fi
if [ "$TLS_SCRAM" -eq 1 ]; then
    REPLICA_CMD+=(-c ssl=on -c "ssl_cert_file=$TLS_CERT" -c "ssl_key_file=$TLS_KEY")
fi
if [ "$REPLICA_FLAVOR" = "pgrust" ]; then
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$PGRUST_SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$PGRUST_SHARE_DIR"
        fi
        exec "${REPLICA_CMD[@]}"
    ) >>"$REPLICA_LOG" 2>&1 &
    STARTED_REPLICA_PID=$!
else
    "${REPLICA_CMD[@]}" >>"$REPLICA_LOG" 2>&1 &
    STARTED_REPLICA_PID=$!
fi

REPLICA_WAIT_HOST=127.0.0.1
if [ "$TLS_SCRAM" -eq 1 ]; then
    REPLICA_WAIT_HOST=$REPLICA_SOCK
fi
if ! wait_for_psql_ready "replica" "$REPLICA_WAIT_HOST" "$REPLICA_PORT_USE" "postgres" "$PRIMARY_DB_USE" "" "$STARTED_REPLICA_PID" "$REPLICA_LOG"; then
    die "disposable replica failed to become ready"
fi

# Wait until the replica reports recovery mode.
deadline=$(( $(date +%s) + TIMEOUT ))
REPLICA_IN_RECOVERY=$(replica_psql -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
while [ "$REPLICA_IN_RECOVERY" != "t" ] && [ "$REPLICA_IN_RECOVERY" != "true" ]; do
    if ! kill -0 "$STARTED_REPLICA_PID" 2>/dev/null; then
        printf '%s: error: replica exited while waiting for recovery mode; log tail:\n' "$SCRIPT_NAME" >&2
        tail -n 50 "$REPLICA_LOG" >&2 || true
        die "replica exited before entering recovery"
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        printf '%s: error: replica did not report pg_is_in_recovery()=true within %ss; log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" >&2
        tail -n 50 "$REPLICA_LOG" >&2 || true
        die "replica did not enter recovery mode"
    fi
    sleep 0.25
    REPLICA_IN_RECOVERY=$(replica_psql -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
done
REPLICA_META=$(replica_psql -At -F '|' -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()" 2>/dev/null || true)
REPLICA_META=$(printf '%s' "$REPLICA_META" | tr '\n' ' ')
REPLICA_VERSION_NUM=${REPLICA_META%%|*}
REPLICA_META_REST=${REPLICA_META#*|}
REPLICA_VERSION=${REPLICA_META_REST%%|*}
REPLICA_VERSION_LINE=${REPLICA_META_REST#*|}
case "$REPLICA_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *) die "replica does not report PostgreSQL 18 compatibility (server_version_num='$REPLICA_VERSION_NUM')" ;;
esac
if [ "$REPLICA_FLAVOR" = "pgrust" ]; then
    case "$REPLICA_VERSION_LINE" in
        *pgrust*|*PGRUST*) ;;
        *) die "pgrust replica does not report pgrust: $REPLICA_VERSION_LINE" ;;
    esac
else
    case "$REPLICA_VERSION_LINE" in
        *pgrust*|*PGRUST*) die "native replica reports pgrust: $REPLICA_VERSION_LINE" ;;
    esac
fi
record_step "start_replica" "PASS" "replica flavor=$REPLICA_FLAVOR in recovery (pg_is_in_recovery=true); $REPLICA_VERSION_LINE" "$(( $(date +%s) - t0 ))"
info "replica: $REPLICA_VERSION_LINE (in recovery)"

# Data checksums must be enabled on both sides and preserved by basebackup.
t0=$(date +%s)
PRIMARY_DATA_CHECKSUMS=$(primary_psql -At -c "SHOW data_checksums" 2>/dev/null | tr -d '\n' || true)
REPLICA_DATA_CHECKSUMS=$(replica_psql -At -c "SHOW data_checksums" 2>/dev/null | tr -d '\n' || true)
if [ "$PRIMARY_DATA_CHECKSUMS" = "on" ] && [ "$REPLICA_DATA_CHECKSUMS" = "on" ]; then
    record_step "data_checksums" "PASS" "primary data_checksums=on replica data_checksums=on (data checksums preserved by pg_basebackup)" "$(( $(date +%s) - t0 ))"
else
    record_step "data_checksums" "FAIL" "primary data_checksums='${PRIMARY_DATA_CHECKSUMS:-?}' replica data_checksums='${REPLICA_DATA_CHECKSUMS:-?}' (both must be on)" "$(( $(date +%s) - t0 ))"
    die "data checksums are not enabled on both primary and replica"
fi

# --- TLS / SCRAM verification -----------------------------------------------

if [ "$TLS_SCRAM" -eq 1 ]; then
    t0=$(date +%s)
    if PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=disable "$PG_PSQL" -X -w \
        -h 127.0.0.1 -p "$PRIMARY_PORT_USE" -U "$TLS_ROLE" -d "$PRIMARY_DB_USE" \
        -At -c "SELECT 1" >"$RUN_DIR/tls/nonssl-client.log" 2>&1; then
        record_step "tls_scram_auth" "FAIL" "non-SSL TCP connection unexpectedly succeeded with --tls-scram" "$(( $(date +%s) - t0 ))"
        die "hostnossl rule did not reject a non-SSL TCP connection"
    fi
    TLS_NONSSL_REJECTED=1
    TLS_CLIENT_ROW=$(primary_psql -At -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect primary client TLS state: $TLS_CLIENT_ROW"
    TLS_CLIENT_SSL=${TLS_CLIENT_ROW%%|*}
    TLS_CLIENT_VERSION=${TLS_CLIENT_ROW#*|}
    if [ "$TLS_CLIENT_SSL" != "t" ] || [ -z "$TLS_CLIENT_VERSION" ]; then
        record_step "tls_scram_auth" "FAIL" "primary client TLS not active: $TLS_CLIENT_ROW" "$(( $(date +%s) - t0 ))"
        die "primary client connection is not using TLS (got '$TLS_CLIENT_ROW')"
    fi
    TLS_REPLICA_ROW=$(psql_cmd "127.0.0.1" "$REPLICA_PORT_USE" "$TLS_ROLE" "$PRIMARY_DB_USE" "$TLS_PASSFILE" -At -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect replica client TLS state: $TLS_REPLICA_ROW"
    TLS_REPLICA_SSL=${TLS_REPLICA_ROW%%|*}
    TLS_REPLICA_CLIENT_VERSION=${TLS_REPLICA_ROW#*|}
    if [ "$TLS_REPLICA_SSL" != "t" ] || [ -z "$TLS_REPLICA_CLIENT_VERSION" ]; then
        record_step "tls_scram_auth" "FAIL" "replica client TLS not active: $TLS_REPLICA_ROW" "$(( $(date +%s) - t0 ))"
        die "replica client connection is not using TLS (got '$TLS_REPLICA_ROW')"
    fi
    record_step "tls_scram_auth" "PASS" "non-SSL TCP rejected by hostnossl; scram-sha-256 + mode-0600 passfile; sslmode=verify-full; primary client ssl=t ($TLS_CLIENT_VERSION); replica client ssl=t ($TLS_REPLICA_CLIENT_VERSION); self-signed disposable cert SAN IP:127.0.0.1" "$(( $(date +%s) - t0 ))"
fi

# --- Post-basebackup workload and catch-up ----------------------------------

t0=$(date +%s)
if ! primary_sql "BEGIN; INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (4, 'delta', 40); UPDATE \"$SCHEMA\".\"items\" SET note = 'beta2', val = 21 WHERE id = 2; DELETE FROM \"$SCHEMA\".\"items\" WHERE id = 3; COMMIT;"; then
    die "failed to apply post-basebackup DML on primary"
fi
PRIMARY_TARGET_LSN=$(primary_psql -At -c "SELECT pg_current_wal_lsn()" 2>&1) || die "cannot read primary WAL LSN: $PRIMARY_TARGET_LSN"
PRIMARY_POST_DML_CHECKSUM=$(table_checksum_on primary) || die "cannot compute primary post-DML checksum"
deadline=$(( $(date +%s) + TIMEOUT ))
REPLICA_REPLAY_LSN=""
REPLICA_POST_DML_CHECKSUM=""
while :; do
    if ! kill -0 "$STARTED_REPLICA_PID" 2>/dev/null; then
        printf '%s: error: replica exited while catching up; log tail:\n' "$SCRIPT_NAME" >&2
        tail -n 50 "$REPLICA_LOG" >&2 || true
        die "replica exited during catch-up"
    fi
    REPLICA_REPLAY_LSN=$(replica_psql -At -c "SELECT pg_last_wal_replay_lsn()" 2>/dev/null || true)
    REPLICA_CATCHED=$(replica_psql -At -c "SELECT (pg_last_wal_replay_lsn() >= '$PRIMARY_TARGET_LSN'::pg_lsn)" 2>/dev/null || true)
    REPLICA_POST_DML_CHECKSUM=$(replica_psql -At -c "SELECT count(*)::text || ':' || md5(coalesce(string_agg(t.id::text || ':' || md5(t::text), ',' ORDER BY t.id), '')) FROM \"$SCHEMA\".\"items\" AS t;" 2>/dev/null || true)
    if [ "$REPLICA_CATCHED" = "t" ] || [ "$REPLICA_CATCHED" = "true" ]; then
        if [ "$REPLICA_POST_DML_CHECKSUM" = "$PRIMARY_POST_DML_CHECKSUM" ]; then
            break
        fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        printf '%s: error: replica did not catch up to primary LSN %s within %ss (replica replay=%s, checksum=%s expected=%s)\n' "$SCRIPT_NAME" "$PRIMARY_TARGET_LSN" "$TIMEOUT" "${REPLICA_REPLAY_LSN:-?}" "${REPLICA_POST_DML_CHECKSUM:-?}" "$PRIMARY_POST_DML_CHECKSUM" >&2
        printf '%s: replica log tail:\n' "$SCRIPT_NAME" >&2
        tail -n 50 "$REPLICA_LOG" >&2 || true
        printf '%s: pg_stat_wal_receiver (replica):\n' "$SCRIPT_NAME" >&2
        replica_psql -At -F '|' -c "SELECT status, receive_start_lsn, written_lsn, flushed_lsn, latest_end_lsn FROM pg_stat_wal_receiver" >&2 || true
        die "replica did not catch up to primary LSN"
    fi
    sleep 0.25
done
record_step "streaming_catchup" "PASS" "primary LSN=$PRIMARY_TARGET_LSN replayed on replica (replica replay_lsn=$REPLICA_REPLAY_LSN); checksum=$REPLICA_POST_DML_CHECKSUM after INSERT/UPDATE/DELETE" "$(( $(date +%s) - t0 ))"
info "streaming catch-up verified: primary LSN=$PRIMARY_TARGET_LSN replica replay=$REPLICA_REPLAY_LSN checksum=$REPLICA_POST_DML_CHECKSUM"

if [ "$TLS_SCRAM" -eq 1 ]; then
    t0=$(date +%s)
    TLS_WALSENDER_ROW=$(primary_psql -At -F '|' -c "SELECT a.state, s.ssl, s.version FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name = 'pgrust_drill_replica' LIMIT 1" 2>/dev/null || true)
    TLS_WALSENDER_STATE=$(printf '%s' "$TLS_WALSENDER_ROW" | cut -d'|' -f1)
    TLS_WALSENDER_SSL_RAW=$(printf '%s' "$TLS_WALSENDER_ROW" | cut -d'|' -f2)
    TLS_WALSENDER_TLS_VERSION=$(printf '%s' "$TLS_WALSENDER_ROW" | cut -d'|' -f3)
    if [ "$TLS_WALSENDER_SSL_RAW" = "t" ]; then
        TLS_WALSENDER_SSL=1
    fi
    if [ "$TLS_WALSENDER_SSL" -ne 1 ] || [ -z "$TLS_WALSENDER_TLS_VERSION" ]; then
        record_step "tls_replication_channel" "FAIL" "replication walsender is not TLS: row='$TLS_WALSENDER_ROW'" "$(( $(date +%s) - t0 ))"
        die "replication walsender connection is not using TLS (pg_stat_replication/pg_stat_ssl row: '$TLS_WALSENDER_ROW')"
    fi
    case "$TLS_WALSENDER_TLS_VERSION" in
        TLSv1.2*|TLSv1.3*) ;;
        *) record_step "tls_replication_channel" "FAIL" "unexpected walsender TLS version '$TLS_WALSENDER_TLS_VERSION' (row='$TLS_WALSENDER_ROW')" "$(( $(date +%s) - t0 ))"
           die "unexpected walsender TLS version '$TLS_WALSENDER_TLS_VERSION'" ;;
    esac
    record_step "tls_replication_channel" "PASS" "primary walsender state=$TLS_WALSENDER_STATE ssl=t version=$TLS_WALSENDER_TLS_VERSION over sslmode=verify-full + scram-sha-256 passfile" "$(( $(date +%s) - t0 ))"
fi

# Record the primary timeline before promotion; the promotion check below
# requires the promoted node to start a new timeline (TLI + 1).
PRIMARY_TIMELINE_HEX=$(primary_psql -At -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>&1) || die "cannot read primary timeline: $PRIMARY_TIMELINE_HEX"
PRIMARY_TIMELINE_HEX=$(printf '%s' "$PRIMARY_TIMELINE_HEX" | tr 'a-f' 'A-F')
case "$PRIMARY_TIMELINE_HEX" in
    [0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;;
    *) die "unexpected primary timeline value '$PRIMARY_TIMELINE_HEX'" ;;
esac

# Observe lag (informational; query can be unavailable on a given build).
t0=$(date +%s)
LAG_RAW=$(primary_psql -At -c "SELECT COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), -1)::text FROM pg_stat_replication WHERE application_name = 'pgrust_drill_replica' LIMIT 1" 2>/dev/null || true)
if [ -n "$LAG_RAW" ] && [ "$LAG_RAW" != "-1" ] && [ "$LAG_RAW" != "" ]; then
    LAG_BYTES=$LAG_RAW
else
    LAG_BYTES=""
fi
SLOT_RAW=""
if [ -n "$SLOT" ]; then
    SLOT_RAW=$(primary_psql -At -F '|' -c "SELECT active, restart_lsn, confirmed_flush_lsn FROM pg_replication_slots WHERE slot_name = '$SLOT'" 2>/dev/null || true)
fi
WALRCV_RAW=$(replica_psql -At -F '|' -c "SELECT status, sender_host, sender_port, slot_name, receive_start_lsn, written_lsn, flushed_lsn, latest_end_lsn FROM pg_stat_wal_receiver LIMIT 1" 2>/dev/null || true)
if [ -n "$LAG_BYTES" ]; then
    record_step "lag_observation" "OBSERVED" "primary current_lsn=$PRIMARY_TARGET_LSN replica replay_lsn=$REPLICA_REPLAY_LSN pg_stat_replication replay lag=${LAG_BYTES}B slot=${SLOT_RAW:-<none>} replica wal_receiver=${WALRCV_RAW:-<unavailable>}" "$(( $(date +%s) - t0 ))"
else
    record_step "lag_observation" "OBSERVED" "catch-up verified by LSN+checksum; primary pg_stat_replication lag query unavailable/empty (replica replay_lsn=$REPLICA_REPLAY_LSN slot=${SLOT_RAW:-<none>} replica wal_receiver=${WALRCV_RAW:-<unavailable>})" "$(( $(date +%s) - t0 ))"
fi

# Read-only check: replica must reject writes while in recovery.
t0=$(date +%s)
RO_OUT=$(replica_psql -At -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (999, 'readonly-probe', 0)" 2>&1) && RO_RC=0 || RO_RC=$?
if [ "$RO_RC" -eq 0 ]; then
    record_step "replica_read_only" "FAIL" "replica accepted a write while in recovery: $RO_OUT" "$(( $(date +%s) - t0 ))"
    die "replica accepted a write during recovery (read-only enforcement failed)"
fi
case "$RO_OUT" in
    *[Rr]ead-only*|*[Rr]ecovery*|*[Hh]ot\ standby*|*cannot\ execute*)
        READ_ONLY_ENFORCED="true"
        record_step "replica_read_only" "PASS" "write rejected during recovery (read-only hot standby): $(printf '%s' "$RO_OUT" | tr '\n' ' ')" "$(( $(date +%s) - t0 ))"
        ;;
    *)
        READ_ONLY_ENFORCED="false"
        record_step "replica_read_only" "FAIL" "write failed but error was not a read-only/recovery rejection: $(printf '%s' "$RO_OUT" | tr '\n' ' ')" "$(( $(date +%s) - t0 ))"
        die "replica rejected write with unexpected error"
        ;;
esac
# Ensure rejected write left data unchanged.
AFTER_RO_CHECKSUM=$(table_checksum_on replica) || die "cannot recompute replica checksum after read-only probe"
if [ "$AFTER_RO_CHECKSUM" != "$PRIMARY_POST_DML_CHECKSUM" ]; then
    die "replica data changed after rejected write attempt"
fi

# --- Promotion decision and execution ---------------------------------------

if [ "$NO_PROMOTE" -eq 1 ]; then
    record_step "promote" "SKIP" "promotion skipped by --no-promote; streaming/read-only drill passed" "0"
    FINAL_STATUS="PASS"
    FINAL_EXIT=0
    info "physical streaming drill PASS (promotion skipped by --no-promote)"
    exit 0
fi

if [ "$REPLICA_FLAVOR" = "pgrust" ] && [ "$EXPERIMENTAL_PGRUST_PROMOTE" -ne 1 ]; then
    PROMOTION_GATED="true"
    PROMOTION_PERFORMED="false"
    PROMOTION_PRODUCTION_SUPPORTED="false"
    record_step "promote" "GATED" "pgrust promotion/failover is not a production-supported path; streaming/read-only checks passed. Use --replica-flavor native for the official PG18 reference promotion drill, --no-promote for streaming-only verification, or --experimental-pgrust-promote on a disposable cluster to exercise pg_promote()." "0"
    FINAL_STATUS="PASS_WITH_GATED_PROMOTE"
    FINAL_EXIT=3
    info "GATED: pgrust streaming/read-only checks passed, but pgrust promotion is not production-supported."
    info "Re-run with --no-promote for a passing streaming-only check, --replica-flavor native for the reference promotion drill, or --experimental-pgrust-promote on a disposable cluster to test pg_promote()."
    exit 3
fi

t0=$(date +%s)
if [ "$REPLICA_FLAVOR" = "pgrust" ] && [ "$EXPERIMENTAL_PGRUST_PROMOTE" -eq 1 ]; then
    PROMOTION_EXPERIMENTAL="true"
    PROMOTION_PRODUCTION_SUPPORTED="false"
    warn "experimental pgrust promotion enabled: disposable drill only; pgrust is not a supported production failover target"
else
    PROMOTION_EXPERIMENTAL="false"
    PROMOTION_PRODUCTION_SUPPORTED="true"
fi

PROMOTE_OUT=$(replica_psql -At -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1) || die "pg_promote() call failed on replica: $PROMOTE_OUT"
PROMOTED="false"
deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
    IN_REC=$(replica_psql -At -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
    if [ "$IN_REC" = "f" ] || [ "$IN_REC" = "false" ]; then
        PROMOTED="true"
        break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        printf '%s: error: replica did not leave recovery within %ss after pg_promote() (result=%s); replica log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" "$PROMOTE_OUT" >&2
        tail -n 50 "$REPLICA_LOG" >&2 || true
        die "replica did not promote within timeout"
    fi
    sleep 0.25
done
if [ "$PROMOTED" != "true" ]; then
    die "replica failed to promote"
fi
PROMOTION_PERFORMED="true"
if [ "$PROMOTION_EXPERIMENTAL" = "true" ]; then
    record_step "promote" "PASS" "EXPERIMENTAL disposable pgrust promotion via pg_promote(true, $TIMEOUT) (result=$PROMOTE_OUT); pg_is_in_recovery()=false; NOT production evidence" "$(( $(date +%s) - t0 ))"
else
    record_step "promote" "PASS" "native PG18 reference promotion via pg_promote(true, $TIMEOUT) (result=$PROMOTE_OUT); pg_is_in_recovery()=false" "$(( $(date +%s) - t0 ))"
fi
info "promotion completed: pg_is_in_recovery()=false (flavor=$REPLICA_FLAVOR experimental=$PROMOTION_EXPERIMENTAL)"

t0=$(date +%s)
POST_PROMOTE_CHECKSUM=$(table_checksum_on replica) || die "cannot compute checksum on promoted replica"
if [ "$POST_PROMOTE_CHECKSUM" != "$PRIMARY_POST_DML_CHECKSUM" ]; then
    record_step "post_promote_data_verify" "FAIL" "checksum mismatch promoted=$POST_PROMOTE_CHECKSUM expected=$PRIMARY_POST_DML_CHECKSUM" "$(( $(date +%s) - t0 ))"
    die "promoted replica data checksum mismatch"
fi
record_step "post_promote_data_verify" "PASS" "promoted replica checksum=$POST_PROMOTE_CHECKSUM matches pre-promotion primary checksum=$PRIMARY_POST_DML_CHECKSUM" "$(( $(date +%s) - t0 ))"

t0=$(date +%s)
if ! replica_psql -q -c "INSERT INTO \"$SCHEMA\".\"items\" (id, note, val) VALUES (900, 'post-promote-probe', 90);" >"$RUN_DIR/post-promote-write.log" 2>&1; then
    cat "$RUN_DIR/post-promote-write.log" >&2 || true
    record_step "post_promote_write_probe" "FAIL" "promoted replica did not accept a write" "$(( $(date +%s) - t0 ))"
    die "promoted replica did not accept a write"
fi
PROBE_ROW=$(replica_psql -At -c "SELECT count(*) FROM \"$SCHEMA\".\"items\" WHERE id = 900" 2>&1) || die "cannot verify post-promote probe row: $PROBE_ROW"
if [ "$PROBE_ROW" != "1" ]; then
    record_step "post_promote_write_probe" "FAIL" "post-promote probe row count=$PROBE_ROW (expected 1)" "$(( $(date +%s) - t0 ))"
    die "post-promote probe row missing"
fi
record_step "post_promote_write_probe" "PASS" "promoted replica accepted probe INSERT id=900 and read it back" "$(( $(date +%s) - t0 ))"

if [ "$TLS_SCRAM" -eq 1 ]; then
    t0=$(date +%s)
    TLS_POST_PROMOTE_ROW=$(psql_cmd "127.0.0.1" "$REPLICA_PORT_USE" "$TLS_ROLE" "$PRIMARY_DB_USE" "$TLS_PASSFILE" -At -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect promoted replica client TLS state: $TLS_POST_PROMOTE_ROW"
    TLS_POST_SSL=${TLS_POST_PROMOTE_ROW%%|*}
    TLS_POST_PROMOTE_VERSION=${TLS_POST_PROMOTE_ROW#*|}
    if [ "$TLS_POST_SSL" != "t" ] || [ -z "$TLS_POST_PROMOTE_VERSION" ]; then
        record_step "tls_post_promote" "FAIL" "promoted replica TLS not active: $TLS_POST_PROMOTE_ROW" "$(( $(date +%s) - t0 ))"
        die "promoted replica connection is not using TLS (got '$TLS_POST_PROMOTE_ROW')"
    fi
    record_step "tls_post_promote" "PASS" "promoted replica accepted TLS verify-full + SCRAM client connection ssl=t ($TLS_POST_PROMOTE_VERSION)" "$(( $(date +%s) - t0 ))"
fi

t0=$(date +%s)
PROMOTED_WALFILE=$(replica_psql -At -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>&1) || die "cannot read promoted WAL file name: $PROMOTED_WALFILE"
PROMOTED_TIMELINE_HEX=$(printf '%s' "$PROMOTED_WALFILE" | cut -c1-8 | tr 'a-f' 'A-F')
TIMELINE_EXPECTED_HEX=$(printf '%08X' $((16#$PRIMARY_TIMELINE_HEX + 1)) 2>/dev/null || true)
if [ -z "$PROMOTED_TIMELINE_HEX" ] || [ "$PROMOTED_TIMELINE_HEX" = "$PRIMARY_TIMELINE_HEX" ]; then
    record_step "promotion_timeline_bump" "FAIL" "primary timeline=$PRIMARY_TIMELINE_HEX promoted timeline='${PROMOTED_TIMELINE_HEX:-?}' (WAL file=${PROMOTED_WALFILE:-?}; timeline did not advance)" "$(( $(date +%s) - t0 ))"
    die "promoted replica did not switch to a new timeline"
fi
if [ -n "$TIMELINE_EXPECTED_HEX" ] && [ "$PROMOTED_TIMELINE_HEX" != "$TIMELINE_EXPECTED_HEX" ]; then
    record_step "promotion_timeline_bump" "FAIL" "primary timeline=$PRIMARY_TIMELINE_HEX promoted timeline=$PROMOTED_TIMELINE_HEX expected=$TIMELINE_EXPECTED_HEX (WAL file=${PROMOTED_WALFILE:-?})" "$(( $(date +%s) - t0 ))"
    die "promoted replica timeline mismatch: expected $TIMELINE_EXPECTED_HEX, got $PROMOTED_TIMELINE_HEX"
fi
TIMELINE_BUMPED="true"
record_step "promotion_timeline_bump" "PASS" "primary timeline=$PRIMARY_TIMELINE_HEX -> promoted timeline=$PROMOTED_TIMELINE_HEX (post-promote WAL file=$PROMOTED_WALFILE)" "$(( $(date +%s) - t0 ))"
info "promotion timeline bump verified: $PRIMARY_TIMELINE_HEX -> $PROMOTED_TIMELINE_HEX (WAL file=$PROMOTED_WALFILE)"

FINAL_STATUS="PASS"
FINAL_EXIT=0
if [ "$PROMOTION_EXPERIMENTAL" = "true" ]; then
    info "physical drill PASS (EXPERIMENTAL disposable pgrust promotion; not production evidence)"
else
    info "physical drill PASS (native PG18 reference promotion)"
fi
exit 0
