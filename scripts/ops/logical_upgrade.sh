#!/usr/bin/env bash
# Safe logical upgrade driver for pgrust using official PostgreSQL 18
# pg_dump/pg_restore and pgrust initdb/postgres. Dumps one or more source
# databases in custom format with SHA-256 checksums, initializes a brand-new
# pgrust data directory on a new port (private Unix socket only), restores,
# verifies row counts/checksums/extensions/columnar tables, then stops the
# temporary server and prints manual switchover instructions.
#
# Safety:
#   - Never touches the old/source data directory or deletes --new-datadir.
#   - Requires --new-datadir and refuses a non-empty directory.
#   - Switchover is always manual; this script never changes services/DNS.
#   - Cleans up only its own run directory (logs/socket), unless --keep, and
#     its own partial dump temp files.
#   - Never prints passwords.
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
EXPECTED_PG_VERSION="18.6"
DEFAULT_NEW_PORT=55434
DEFAULT_SUPERUSER=postgres
RUST_MIN_STACK_VALUE=33554432
STACK_LIMIT_KB=65520
MAX_STACK_DEPTH_KB=60000

PG_BIN=${PG_BIN:-}
NEW_PGRUST_BIN=${NEW_PGRUST_BIN:-}
SHARE_DIR=${PGRUST_PGSHAREDIR:-}
SHARE_DIR_EXPLICIT=0
SHARE_DIR_CLI=""
EXTENSION_DIR=${UPGRADE_EXTENSION_DIR:-}
EXTENSION_DIR_EXPLICIT=0
if [ -n "$EXTENSION_DIR" ]; then
    EXTENSION_DIR_EXPLICIT=1
fi
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
PASSWORD_FILE=""
ALL_DATABASES=0
TARGET_DB=""
SOURCE_DATADIR=""
NEW_DATADIR=""
DUMP_DIR=${UPGRADE_DUMP_DIR:-}
NEW_PORT=$DEFAULT_NEW_PORT
SUPERUSER=$DEFAULT_SUPERUSER
COMPRESS=${UPGRADE_COMPRESS:-}
CHECKSUM_ROW_LIMIT=0
NO_CHECKSUMS=0
DRY_RUN=0
KEEP=0
GLOBALS=0
METADATA=0
STARTUP_TIMEOUT=60
STOP_TIMEOUT=90

DBS=()
DB_COUNT=0
TABLES=()
TABLE_COUNT=0
EXPECT_ROWS_TABLES=()
EXPECT_ROWS_COUNTS=()
EXPECT_ROWS_COUNT=0
EXPECT_CHECKSUM_TABLES=()
EXPECT_CHECKSUMS=()
EXPECT_CHECKSUM_COUNT=0
VERIFY_SQLS=()
VERIFY_SQL_COUNT=0

SRC_CONN_ARGS=()
PG_DUMP_BIN=""
PG_RESTORE_BIN=""
PG_DUMPALL_BIN=""
PSQL_BIN=""
POSTGRES_BIN=""
INITDB_BIN=""
FOUND_SHARE_DIR=""
CONTROL_FILES=""
SOURCE_VERSION_NUM=""
SOURCE_VERSION=""
SOURCE_VERSION_LINE=""

NEW_DATADIR_CANON=""
OLD_DATADIR_GUARD=""
DUMP_DIR_CANON=""
RUN_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
SERVER_PID=""
PARTIAL_FILE=""
RESTORE_SRC_DBS=()
RESTORE_TGT_DBS=()
RESTORE_DUMPS=()
RESTORE_COUNT=0
TOTAL_TABLES=0
TOTAL_CHECKSUMS=0
CHECKSUM_SKIPPED=0
TOTAL_VERIFY_SQL=0
EXT_UPGRADED=0
GLOBALS_DUMP=""
GLOBALS_SHA=""
GLOBALS_RESTORED=0

usage() {
    cat <<'EOF'
Usage: logical_upgrade.sh --new-datadir DIR --dump-dir DIR \
           --new-pgrust-bin DIR --db DB [options]

Safe logical upgrade for pgrust (and native PostgreSQL 18 sources) using
official PostgreSQL 18 pg_dump/pg_restore and pgrust initdb/postgres. The
source is dumped in custom format with SHA-256 checksums; a brand-new pgrust
data directory is initialized, started on a private Unix socket and --new-port,
restored, and verified. The temporary server is then stopped. Switchover is
never performed by this script.

Required:
  --new-datadir DIR         Brand-new target data directory. Must not exist or
                            must be an empty directory; a non-empty directory
                            is refused. The script never deletes it, even on
                            failure (inspect/remove manually).
  --dump-dir DIR            Directory for custom-format dumps + .sha256/.meta
                            files (or UPGRADE_DUMP_DIR). Created if missing.
                            Existing dumps are never deleted/overwritten.
  --new-pgrust-bin DIR      New pgrust bin directory containing postgres and
                            initdb (or NEW_PGRUST_BIN). Must report pgrust with
                            PostgreSQL 18.6 compatibility.
  --db DB                   Source database to dump (repeatable), or PGDATABASE.
                            Or use --all-databases.

Source connection (libpq defaults apply when omitted):
  --host HOST               Source host or Unix socket directory (or PGHOST).
  --port PORT               Source port (or PGPORT).
  --user USER               Source user (or PGUSER).
  --all-databases           Dump/restore every connectable non-template
                            database (requires connecting to source database
                            postgres). Mutually exclusive with --db/PGDATABASE.
  --password-file FILE      Read password from first line of FILE into
                            PGPASSWORD for child processes; never printed.
  --source-datadir DIR      Optional path to the old/source data directory as a
                            safety guard (also checks PGDATA if set); refuses
                            if --new-datadir equals/overlaps it. Not modified.
  --target-db NAME          Only valid with a single --db: restore into NAME
                            instead of the source database name.

Tools:
  --pg-bin DIR              Official PostgreSQL 18 client tools directory (or
                            PG_BIN): pg_dump, pg_restore, psql (major 18
                            enforced). pgrust tarballs do NOT ship these.
  --share-dir DIR           pgrust share directory containing postgres.bki and
                            extension/*.control (or PGRUST_PGSHAREDIR). Found
                            beside --new-pgrust-bin if omitted.
  --extension-dir DIR       Directory of extension *.control files for
                            verifying target default versions.

Target cluster / output:
  --new-port PORT           Temporary target port (default 55434; must differ
                            from source port and must not be 5432). The new
                            server listens on a private Unix socket only.
  --superuser NAME          Superuser name for the new cluster (default
                            postgres). Target uses temporary trust auth on the
                            private socket; install production pg_hba.conf and
                            postgresql.conf before cutover.
  --globals                 Dump roles/globals with official PG18
                            pg_dumpall --globals-only into --dump-dir and
                            restore them into the new pgrust target before any
                            database restore (skips only the target bootstrap
                            superuser's CREATE/ALTER ROLE ... WITH statements;
                            other roles, role settings/comments and memberships
                            are restored and verified). Globals SQL contains
                            role password hashes: written mode 0600, never
                            printed/logged; treat it as a secret. Requires
                            pg_dumpall in --pg-bin/PATH. Without --globals
                            roles/globals are NOT migrated and a warning is
                            printed.
  --metadata                Migrate and verify per-database/object metadata:
                            database owner, ACL, comment and database-level
                            settings (ALTER DATABASE SET), plus schema/table/
                            view/sequence/function owners, privileges, table/
                            schema/column comments and publications. Runs
                            pg_restore without --no-owner/--no-privileges after
                            --globals has restored roles. Requires --globals.
                            Without --metadata restore keeps --no-owner
                            --no-privileges and a warning says database-level
                            owners/ACLs/comments/settings were not migrated.
  --compress SPEC           Passed to pg_dump --compress (e.g. gzip:6, zstd:3).
  --checksum-row-limit N    Skip table checksums above N rows (default 0 = all
                            tables). Row counts are always verified.
  --no-checksums            Skip automatic table checksum comparison (row
                            counts/table lists/extensions/custom checks remain).
  --table TABLE             Repeatable. Target table (table or schema.table) to
                            check existence/count; add --expect-rows/checksum.
  --expect-rows T=N         Repeatable. Assert TABLE has exactly N rows on the
                            target (requires --table T).
  --expect-checksum T=MD5   Repeatable. Assert target TABLE deterministic MD5
                            checksum matches MD5 (requires --table T).
  --verify-sql SQL          Repeatable. Target SQL returning a single truthy
                            scalar (t/true/1/ok/yes/y). Applied to each upgraded
                            database; intended for single-database runs.
  --startup-timeout SEC     Server readiness timeout (default 60).
  --stop-timeout SEC        Graceful stop timeout (default 90).
  --keep                    Keep the temporary run directory/logs/socket after
                            exit for inspection (new datadir and dumps are
                            always preserved).
  --dry-run, --check        Validate arguments, tools, target safety, stack
                            limit, and source connection/version; no dump,
                            initdb, or server start. No files are created.
  -h, --help                Show this help.

Prerequisites and gaps (read before production use):
  - No native pgrust pg_upgrade exists. This tool is a logical dump/restore.
  - Source must be PostgreSQL 18 compatible (pgrust 0.3.x/0.4 or native
    PG18); target is pgrust 18.6. pgrust v0.3.1 shipped only the server binary
    (no initdb/psql/pg_dump): run this script against the live v0.3 server
    with official PG18 pg_dump/pg_restore and it dumps/restores ordinary data
    and v0.3 pgrcolumnar tables into the new v0.4 target (verified W173).
    In-place v0.4 startup on a v0.3 columnar data directory still refuses
    queries/DML with SQLSTATE 0A000; use logical dump/restore, not binary swap.
  - pgrust v0.4 accepts UTF8 databases only. Target databases are created as
    UTF8 from template0. Non-UTF8 source databases (e.g. LATIN1) are refused
    before any dump/target creation (including in --dry-run) because automatic
    table checksums hash server-encoding bytes; convert them to UTF8 first
    (for example into a UTF8 source database using pg_dump -E UTF8 and verify)
    and rerun into a fresh target. SQL_ASCII is never safe to transcode
    implicitly.
  - Non-default source tablespaces (pg_tablespace.oid >= 16384), replication
    slots (pg_replication_slots) and subscriptions (pg_subscription) are
    detected before any dump/target creation and refused with remediation
    (never silently dropped). Publications are included by pg_dump and
    verified with --metadata. Cross-database snapshot consistency is not
    provided; quiesce writes or take a maintenance window.
  - Default restore runs with --exit-on-error --no-owner --no-privileges
    --no-tablespaces. Database-level owners/ACLs/comments/settings are NOT
    migrated unless --metadata (requires --globals) is passed. Without
    --globals roles/globals are NOT migrated (dump/restore with official PG18
    pg_dumpall --globals-only separately). User tablespaces/slots/subscriptions
    remain manual even with --globals/--metadata.
  - Extensions are created at the target release's default_version. Version
    differences are verified against target extension control files; no
    extension downgrade is attempted.
  - Automatic table checksums use md5(string_agg(md5(t::text), ...)); use
    --no-checksums or --checksum-row-limit for very large or unsupported
    tables, and rely on row counts plus --verify-sql.
  - The temporary new server uses trust auth on a private Unix socket and is
    stopped before exit. It does NOT switch over traffic, copy production
    pg_hba.conf/postgresql.conf, stop the old server, or delete old data.
  - New data directory is preserved on failure for inspection (initdb is run
    with -n/--no-clean); only the script's own run directory and partial dump
    temp files are cleaned unless --keep.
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

sanitize_sql_log() {
    local file=$1
    if [ -r "$file" ]; then
        sed -E "s/PASSWORD[[:space:]]+'[^']*'/PASSWORD '<redacted>'/g" "$file" 2>/dev/null | tail -n 40 >&2 || true
    fi
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

first_line() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

is_valid_table_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$'
    [[ "$1" =~ $re ]]
}

is_valid_db_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
    [[ "$1" =~ $re ]]
}

is_safe_source_db_name() {
    local re='^[A-Za-z0-9_][A-Za-z0-9_.-]*$'
    [[ "$1" =~ $re ]]
}

quote_table_sql() {
    local table=$1
    case "$table" in
        *.*)
            printf '"%s"."%s"' "${table%%.*}" "${table#*.}"
            ;;
        *)
            printf '"%s"' "$table"
            ;;
    esac
}

add_db() {
    local name=$1 i=0
    if [ "$ALL_DATABASES" -eq 1 ]; then
        usage_error "--db cannot be combined with --all-databases"
    fi
    if ! is_valid_db_name "$name"; then
        usage_error "invalid --db name '$name' (expected simple identifier; use --all-databases for arbitrary names)"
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

add_table() {
    if ! is_valid_table_name "$1"; then
        usage_error "invalid --table name '$1' (expected table or schema.table)"
    fi
    TABLES[TABLE_COUNT]=$1
    TABLE_COUNT=$((TABLE_COUNT + 1))
}

add_expect_rows() {
    local spec=$1 table val
    case "$spec" in
        *=*) ;;
        *) usage_error "--expect-rows expects TABLE=N" ;;
    esac
    table=${spec%%=*}
    val=${spec#*=}
    if ! is_valid_table_name "$table"; then
        usage_error "invalid table in --expect-rows: '$table'"
    fi
    case "$val" in
        ''|*[!0-9]*) usage_error "--expect-rows N must be a non-negative integer: '$spec'" ;;
    esac
    EXPECT_ROWS_TABLES[EXPECT_ROWS_COUNT]=$table
    EXPECT_ROWS_COUNTS[EXPECT_ROWS_COUNT]=$val
    EXPECT_ROWS_COUNT=$((EXPECT_ROWS_COUNT + 1))
}

add_expect_checksum() {
    local spec=$1 table val
    case "$spec" in
        *=*) ;;
        *) usage_error "--expect-checksum expects TABLE=MD5" ;;
    esac
    table=${spec%%=*}
    val=${spec#*=}
    if ! is_valid_table_name "$table"; then
        usage_error "invalid table in --expect-checksum: '$table'"
    fi
    case "$val" in
        *[!0-9a-fA-F]*|'') usage_error "--expect-checksum must be 32 hex characters: '$spec'" ;;
    esac
    if [ "${#val}" -ne 32 ]; then
        usage_error "--expect-checksum must be 32 hex characters: '$spec'"
    fi
    EXPECT_CHECKSUM_TABLES[EXPECT_CHECKSUM_COUNT]=$table
    EXPECT_CHECKSUMS[EXPECT_CHECKSUM_COUNT]=$(printf '%s' "$val" | tr 'A-F' 'a-f')
    EXPECT_CHECKSUM_COUNT=$((EXPECT_CHECKSUM_COUNT + 1))
}

add_verify_sql() {
    VERIFY_SQLS[VERIFY_SQL_COUNT]=$1
    VERIFY_SQL_COUNT=$((VERIFY_SQL_COUNT + 1))
}

# --- Argument parsing -------------------------------------------------------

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
        --new-pgrust-bin|--pgrust-bin)
            need_value "$1" "$#"
            NEW_PGRUST_BIN=$2
            shift 2
            ;;
        --new-pgrust-bin=*|--pgrust-bin=*)
            NEW_PGRUST_BIN=${1#*=}
            shift
            ;;
        --share-dir)
            need_value "$1" "$#"
            SHARE_DIR=$2
            SHARE_DIR_CLI=$2
            SHARE_DIR_EXPLICIT=1
            shift 2
            ;;
        --share-dir=*)
            SHARE_DIR=${1#*=}
            SHARE_DIR_CLI=${1#*=}
            SHARE_DIR_EXPLICIT=1
            shift
            ;;
        --extension-dir)
            need_value "$1" "$#"
            EXTENSION_DIR=$2
            EXTENSION_DIR_EXPLICIT=1
            shift 2
            ;;
        --extension-dir=*)
            EXTENSION_DIR=${1#*=}
            EXTENSION_DIR_EXPLICIT=1
            shift
            ;;
        --host)
            need_value "$1" "$#"
            HOST=$2
            shift 2
            ;;
        --host=*)
            HOST=${1#*=}
            shift
            ;;
        --port)
            need_value "$1" "$#"
            PORT=$2
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
            shift
            ;;
        --user)
            need_value "$1" "$#"
            DBUSER=$2
            shift 2
            ;;
        --user=*)
            DBUSER=${1#*=}
            shift
            ;;
        --db)
            need_value "$1" "$#"
            add_db "$2"
            shift 2
            ;;
        --db=*)
            add_db "${1#*=}"
            shift
            ;;
        --all-databases)
            if [ "$DB_COUNT" -gt 0 ]; then
                usage_error "--all-databases cannot be combined with --db/PGDATABASE"
            fi
            ALL_DATABASES=1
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
        --password-file)
            need_value "$1" "$#"
            PASSWORD_FILE=$2
            shift 2
            ;;
        --password-file=*)
            PASSWORD_FILE=${1#*=}
            shift
            ;;
        --source-datadir)
            need_value "$1" "$#"
            SOURCE_DATADIR=$2
            shift 2
            ;;
        --source-datadir=*)
            SOURCE_DATADIR=${1#*=}
            shift
            ;;
        --new-datadir)
            need_value "$1" "$#"
            NEW_DATADIR=$2
            shift 2
            ;;
        --new-datadir=*)
            NEW_DATADIR=${1#*=}
            shift
            ;;
        --dump-dir)
            need_value "$1" "$#"
            DUMP_DIR=$2
            shift 2
            ;;
        --dump-dir=*)
            DUMP_DIR=${1#*=}
            shift
            ;;
        --new-port)
            need_value "$1" "$#"
            NEW_PORT=$2
            shift 2
            ;;
        --new-port=*)
            NEW_PORT=${1#*=}
            shift
            ;;
        --superuser)
            need_value "$1" "$#"
            SUPERUSER=$2
            shift 2
            ;;
        --superuser=*)
            SUPERUSER=${1#*=}
            shift
            ;;
        --globals)
            GLOBALS=1
            shift
            ;;
        --metadata)
            METADATA=1
            shift
            ;;
        --compress)
            need_value "$1" "$#"
            COMPRESS=$2
            shift 2
            ;;
        --compress=*)
            COMPRESS=${1#*=}
            shift
            ;;
        --checksum-row-limit)
            need_value "$1" "$#"
            CHECKSUM_ROW_LIMIT=$2
            shift 2
            ;;
        --checksum-row-limit=*)
            CHECKSUM_ROW_LIMIT=${1#*=}
            shift
            ;;
        --no-checksums)
            NO_CHECKSUMS=1
            shift
            ;;
        --table)
            need_value "$1" "$#"
            add_table "$2"
            shift 2
            ;;
        --table=*)
            add_table "${1#*=}"
            shift
            ;;
        --expect-rows)
            need_value "$1" "$#"
            add_expect_rows "$2"
            shift 2
            ;;
        --expect-rows=*)
            add_expect_rows "${1#*=}"
            shift
            ;;
        --expect-checksum)
            need_value "$1" "$#"
            add_expect_checksum "$2"
            shift 2
            ;;
        --expect-checksum=*)
            add_expect_checksum "${1#*=}"
            shift
            ;;
        --verify-sql)
            need_value "$1" "$#"
            add_verify_sql "$2"
            shift 2
            ;;
        --verify-sql=*)
            add_verify_sql "${1#*=}"
            shift
            ;;
        --startup-timeout)
            need_value "$1" "$#"
            STARTUP_TIMEOUT=$2
            shift 2
            ;;
        --startup-timeout=*)
            STARTUP_TIMEOUT=${1#*=}
            shift
            ;;
        --stop-timeout)
            need_value "$1" "$#"
            STOP_TIMEOUT=$2
            shift 2
            ;;
        --stop-timeout=*)
            STOP_TIMEOUT=${1#*=}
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

# --- Validate arguments -----------------------------------------------------

if [ "$ALL_DATABASES" -eq 0 ] && [ "$DB_COUNT" -eq 0 ] && [ -n "${PGDATABASE:-}" ]; then
    add_db "$PGDATABASE"
fi
if [ "$ALL_DATABASES" -eq 0 ] && [ "$DB_COUNT" -eq 0 ]; then
    usage_error "missing --db DB (repeatable) or --all-databases (or PGDATABASE)"
fi
[ -n "$NEW_DATADIR" ] || usage_error "missing --new-datadir DIR"
[ -n "$DUMP_DIR" ] || usage_error "missing --dump-dir DIR (or UPGRADE_DUMP_DIR)"
[ -n "$NEW_PGRUST_BIN" ] || usage_error "missing --new-pgrust-bin DIR (or NEW_PGRUST_BIN)"
if [ -n "$TARGET_DB" ]; then
    if [ "$ALL_DATABASES" -eq 1 ] || [ "$DB_COUNT" -ne 1 ]; then
        usage_error "--target-db is only valid with a single --db"
    fi
    if ! is_valid_db_name "$TARGET_DB"; then
        usage_error "invalid --target-db name '$TARGET_DB' (expected simple identifier)"
    fi
fi
if ! is_valid_db_name "$SUPERUSER"; then
    usage_error "invalid --superuser name '$SUPERUSER' (expected simple identifier)"
fi
if [ -n "$PORT" ]; then
    case "$PORT" in
        ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
fi
case "$NEW_PORT" in
    ''|*[!0-9]*) usage_error "--new-port must be a positive integer" ;;
esac
if [ "$NEW_PORT" -lt 1 ] || [ "$NEW_PORT" -gt 65535 ]; then
    usage_error "--new-port must be between 1 and 65535"
fi
if [ "$NEW_PORT" -eq 5432 ]; then
    usage_error "--new-port must not be 5432 (choose a temporary port; the new server is not started on the production port)"
fi
if [ -n "$PORT" ] && [ "$NEW_PORT" = "$PORT" ]; then
    usage_error "--new-port ($NEW_PORT) must differ from source --port ($PORT)"
fi
case "$CHECKSUM_ROW_LIMIT" in
    ''|*[!0-9]*) usage_error "--checksum-row-limit must be a non-negative integer" ;;
esac
case "$STARTUP_TIMEOUT" in
    ''|*[!0-9]*) usage_error "--startup-timeout must be a positive integer" ;;
esac
if [ "$STARTUP_TIMEOUT" -lt 1 ]; then
    usage_error "--startup-timeout must be >= 1"
fi
case "$STOP_TIMEOUT" in
    ''|*[!0-9]*) usage_error "--stop-timeout must be a positive integer" ;;
esac
if [ "$STOP_TIMEOUT" -lt 1 ]; then
    usage_error "--stop-timeout must be >= 1"
fi
if [ -n "$COMPRESS" ]; then
    case "$COMPRESS" in
        *[!A-Za-z0-9:._-]*) usage_error "--compress value contains unsupported characters" ;;
        -*) usage_error "--compress value must not start with '-'" ;;
    esac
fi
i=0
while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
    if [ "$TABLE_COUNT" -eq 0 ]; then
        usage_error "--expect-rows requires matching --table"
    fi
    found=0
    j=0
    while [ "$j" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$j]}" = "${EXPECT_ROWS_TABLES[$i]}" ]; then
            found=1
            break
        fi
        j=$((j + 1))
    done
    if [ "$found" -ne 1 ]; then
        usage_error "--expect-rows references table not listed with --table: ${EXPECT_ROWS_TABLES[$i]}"
    fi
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
    if [ "$TABLE_COUNT" -eq 0 ]; then
        usage_error "--expect-checksum requires matching --table"
    fi
    found=0
    j=0
    while [ "$j" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$j]}" = "${EXPECT_CHECKSUM_TABLES[$i]}" ]; then
            found=1
            break
        fi
        j=$((j + 1))
    done
    if [ "$found" -ne 1 ]; then
        usage_error "--expect-checksum references table not listed with --table: ${EXPECT_CHECKSUM_TABLES[$i]}"
    fi
    i=$((i + 1))
done
if [ -n "$PASSWORD_FILE" ]; then
    [ -r "$PASSWORD_FILE" ] || die "password file is not readable: $PASSWORD_FILE"
    [ -f "$PASSWORD_FILE" ] || die "password file is not a regular file: $PASSWORD_FILE"
    IFS= read -r PGPASSWORD < "$PASSWORD_FILE" || true
    if [ -z "${PGPASSWORD:-}" ]; then
        die "password file first line is empty: $PASSWORD_FILE"
    fi
    export PGPASSWORD
fi
if [ "$METADATA" -eq 1 ] && [ "$GLOBALS" -eq 0 ]; then
    usage_error "--metadata requires --globals (roles must be restored before database/object owners and ACLs)"
fi

if [ "$(id -u)" -eq 0 ]; then
    die "do not run as root; pgrust refuses to run as root and data files must be owned by the service user (e.g. postgres)"
fi

# --- Resolve tools and versions --------------------------------------------

resolve_pg_tool() {
    local tool=$1 path
    if [ -n "$PG_BIN" ]; then
        if [ ! -d "$PG_BIN" ]; then
            die "--pg-bin directory does not exist: $PG_BIN"
        fi
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). pgrust release tarballs ship postgres, initdb and psql but NOT pg_dump/pg_restore; point PG_BIN/--pg-bin at official PostgreSQL 18 client tools."
        fi
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 client tools or set PG_BIN/--pg-bin. pgrust does not ship pg_dump/pg_restore."
        fi
    fi
    printf '%s\n' "$path"
}

tool_major() {
    local tool=$1 version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        return 0
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    printf '%s\n' "$major"
}

require_pg_tool() {
    local tool=$1 path version_line major
    path=$(resolve_pg_tool "$tool")
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "failed to run '$path --version'"
    fi
    major=$(tool_major "$path")
    if [ -z "$major" ]; then
        die "could not parse PostgreSQL major version from '$tool --version': $version_line"
    fi
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$tool major version $major is not supported (need PostgreSQL $REQUIRED_PG_MAJOR): $version_line"
    fi
    printf '%s\n' "$path"
}

PG_DUMP_BIN=$(require_pg_tool pg_dump)
PG_RESTORE_BIN=$(require_pg_tool pg_restore)
PSQL_BIN=$(require_pg_tool psql)
if [ "$GLOBALS" -eq 1 ]; then
    PG_DUMPALL_BIN=$(require_pg_tool pg_dumpall)
fi

if [ ! -d "$NEW_PGRUST_BIN" ]; then
    die "--new-pgrust-bin directory does not exist: $NEW_PGRUST_BIN"
fi
POSTGRES_BIN="${NEW_PGRUST_BIN%/}/postgres"
INITDB_BIN="${NEW_PGRUST_BIN%/}/initdb"
[ -x "$POSTGRES_BIN" ] || die "missing executable pgrust postgres: $POSTGRES_BIN"
[ -x "$INITDB_BIN" ] || die "missing executable pgrust initdb: $INITDB_BIN"

if ! postgres_version=$("$POSTGRES_BIN" --version 2>&1); then
    die "failed to run '$POSTGRES_BIN --version': $(first_line "$postgres_version")"
fi
postgres_version=$(first_line "$postgres_version")
case "$postgres_version" in
    *pgrust*"PostgreSQL $EXPECTED_PG_VERSION"*"compatible"*)
        ;;
    *)
        die "target postgres is not pgrust compatible with PostgreSQL $EXPECTED_PG_VERSION: $postgres_version"
        ;;
esac
if ! postgres_v=$("$POSTGRES_BIN" -V 2>&1); then
    die "failed to run '$POSTGRES_BIN -V': $(first_line "$postgres_v")"
fi
postgres_v=$(first_line "$postgres_v")
case "$postgres_v" in
    *"PostgreSQL) $EXPECTED_PG_VERSION"*)
        ;;
    *)
        die "target postgres -V does not report PostgreSQL $EXPECTED_PG_VERSION: $postgres_v"
        ;;
esac
if ! initdb_version=$("$INITDB_BIN" --version 2>&1); then
    die "failed to run '$INITDB_BIN --version': $(first_line "$initdb_version")"
fi
initdb_version=$(first_line "$initdb_version")
case "$initdb_version" in
    *pgrust*"$EXPECTED_PG_VERSION"*)
        ;;
    *)
        die "target initdb is not pgrust $EXPECTED_PG_VERSION: $initdb_version"
        ;;
esac

find_share_dir() {
    local bin_dir=$1 c
    if [ "$SHARE_DIR_EXPLICIT" -eq 1 ]; then
        if [ -n "$SHARE_DIR_CLI" ] && [ -f "${SHARE_DIR_CLI%/}/postgres.bki" ]; then
            (cd "${SHARE_DIR_CLI%/}" && pwd -P)
            return 0
        fi
        return 1
    fi
    for c in "${bin_dir%/}/share" "${bin_dir%/}/../share" "${bin_dir%/}/../share/postgresql"; do
        if [ -f "$c/postgres.bki" ]; then
            (cd "$c" && pwd -P)
            return 0
        fi
    done
    if [ -n "$SHARE_DIR" ] && [ -f "${SHARE_DIR%/}/postgres.bki" ]; then
        (cd "${SHARE_DIR%/}" && pwd -P)
        return 0
    fi
    return 1
}

if ! FOUND_SHARE_DIR=$(find_share_dir "$NEW_PGRUST_BIN"); then
    if [ "$SHARE_DIR_EXPLICIT" -eq 1 ]; then
        die "--share-dir does not contain postgres.bki: $SHARE_DIR_CLI"
    else
        die "share/postgres.bki not found beside $NEW_PGRUST_BIN (looked in <bin>/share, <bin>/../share, <bin>/../share/postgresql); set --share-dir or PGRUST_PGSHAREDIR"
    fi
fi
export PGRUST_PGSHAREDIR=$FOUND_SHARE_DIR

load_control_files() {
    local f
    CONTROL_FILES=""
    if [ "$EXTENSION_DIR_EXPLICIT" -eq 1 ]; then
        if [ ! -d "$EXTENSION_DIR" ]; then
            die "--extension-dir does not exist: $EXTENSION_DIR"
        fi
        CONTROL_FILES=$(find "$EXTENSION_DIR" -maxdepth 1 -type f -name '*.control' 2>/dev/null | LC_ALL=C sort)
    elif [ -d "$FOUND_SHARE_DIR/extension" ]; then
        CONTROL_FILES=$(find "$FOUND_SHARE_DIR/extension" -maxdepth 1 -type f -name '*.control' 2>/dev/null | LC_ALL=C sort)
    fi
    return 0
}
load_control_files

control_default_version() {
    local ext=$1 f base val
    [ -n "$CONTROL_FILES" ] || return 1
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        base=$(basename "$f")
        [ "$base" = "$ext.control" ] || continue
        val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$f" | head -n 1)
        if [ -z "$val" ]; then
            val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" "$f" | head -n 1)
        fi
        if [ -n "$val" ]; then
            printf '%s\n' "$val"
            return 0
        fi
    done <<EOF
$CONTROL_FILES
EOF
    return 1
}

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    die "neither sha256sum nor shasum is available"
fi

if ! ( ulimit -s "$STACK_LIMIT_KB" ) 2>/dev/null; then
    die "cannot raise stack limit to ${STACK_LIMIT_KB} KiB (ulimit -s). pgrust requires ulimit -s ${STACK_LIMIT_KB} and max_stack_depth=${MAX_STACK_DEPTH_KB}; raise the hard stack limit before running (see docs/runbooks/operations.md)"
fi

# --- Target path safety -----------------------------------------------------

resolve_dir_allow_missing() {
    local p=$1 parent base
    while [ "${p%/}" != "$p" ] && [ "$p" != "/" ]; do
        p=${p%/}
    done
    case "$p" in
        /*) ;;
        *) p="$(pwd -P)/$p" ;;
    esac
    if [ -L "$p" ]; then
        return 2
    fi
    if [ -e "$p" ]; then
        if [ ! -d "$p" ]; then
            return 2
        fi
        (cd "$p" && pwd -P)
        return 0
    fi
    parent=$(dirname "$p")
    base=$(basename "$p")
    if [ ! -d "$parent" ]; then
        return 1
    fi
    if [ -z "$base" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
        return 2
    fi
    if [ ! -w "$parent" ]; then
        return 3
    fi
    printf '%s/%s\n' "$(cd "$parent" && pwd -P)" "$base"
    return 0
}

if NEW_TMP=$(resolve_dir_allow_missing "$NEW_DATADIR" 2>/dev/null); then
    NEW_DATADIR_CANON=$NEW_TMP
else
    rc=$?
    case "$rc" in
        1) die "--new-datadir parent directory does not exist (create the parent first): $NEW_DATADIR" ;;
        3) die "--new-datadir parent directory is not writable by current user: $(dirname "$NEW_DATADIR")" ;;
        *) die "--new-datadir is not a directory or is a symlink: $NEW_DATADIR" ;;
    esac
fi
if [ "$NEW_DATADIR_CANON" = "/" ] || { [ -n "${HOME:-}" ] && [ "$NEW_DATADIR_CANON" = "$HOME" ]; }; then
    die "refusing dangerous --new-datadir: $NEW_DATADIR_CANON"
fi
if [ -e "$NEW_DATADIR_CANON" ] || [ -L "$NEW_DATADIR_CANON" ]; then
    if [ -L "$NEW_DATADIR_CANON" ] || [ ! -d "$NEW_DATADIR_CANON" ]; then
        die "--new-datadir is not a directory or is a symlink: $NEW_DATADIR_CANON"
    fi
    if [ -n "$(ls -A -- "$NEW_DATADIR_CANON" 2>/dev/null)" ]; then
        die "refusing non-empty --new-datadir: $NEW_DATADIR_CANON (choose a new or empty directory)"
    fi
    if [ ! -w "$NEW_DATADIR_CANON" ]; then
        die "--new-datadir is not writable by current user: $NEW_DATADIR_CANON"
    fi
fi

# Old data-directory guard: explicit --source-datadir and/or PGDATA.
if [ -n "$SOURCE_DATADIR" ]; then
    if [ ! -d "$SOURCE_DATADIR" ]; then
        die "--source-datadir does not exist or is not a directory: $SOURCE_DATADIR"
    fi
    OLD_DATADIR_GUARD=$(cd "$SOURCE_DATADIR" && pwd -P)
elif [ -n "${PGDATA:-}" ] && [ -d "${PGDATA:-}" ]; then
    OLD_DATADIR_GUARD=$(cd "$PGDATA" && pwd -P)
fi
if [ -n "$OLD_DATADIR_GUARD" ]; then
    case "$NEW_DATADIR_CANON/" in
        "$OLD_DATADIR_GUARD/"*)
            die "refusing: --new-datadir ($NEW_DATADIR_CANON) is the same as or inside the old/source data directory ($OLD_DATADIR_GUARD)"
            ;;
    esac
    case "$OLD_DATADIR_GUARD/" in
        "$NEW_DATADIR_CANON/"*)
            die "refusing: old/source data directory ($OLD_DATADIR_GUARD) is inside --new-datadir ($NEW_DATADIR_CANON)"
            ;;
    esac
fi

if DUMP_TMP=$(resolve_dir_allow_missing "$DUMP_DIR" 2>/dev/null); then
    DUMP_DIR_CANON=$DUMP_TMP
else
    rc=$?
    case "$rc" in
        1) die "--dump-dir parent directory does not exist: $DUMP_DIR" ;;
        3) die "--dump-dir parent directory is not writable by current user: $(dirname "$DUMP_DIR")" ;;
        *) die "--dump-dir is not a directory or is a symlink: $DUMP_DIR" ;;
    esac
fi
if [ -e "$DUMP_DIR_CANON" ] && [ ! -d "$DUMP_DIR_CANON" ]; then
    die "--dump-dir exists but is not a directory: $DUMP_DIR_CANON"
fi
if [ -d "$DUMP_DIR_CANON" ] && [ ! -w "$DUMP_DIR_CANON" ]; then
    die "--dump-dir is not writable: $DUMP_DIR_CANON"
fi

# --- Source connection and database resolution -----------------------------

if [ -n "$HOST" ]; then
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-h
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$HOST
fi
if [ -n "$PORT" ]; then
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-p
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$PORT
fi
if [ -n "$DBUSER" ]; then
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=-U
    SRC_CONN_ARGS[${#SRC_CONN_ARGS[@]}]=$DBUSER
fi

source_psql() {
    local db=$1
    shift
    PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At \
        ${SRC_CONN_ARGS[@]+"${SRC_CONN_ARGS[@]}"} -d "$db" "$@"
}

if [ "$ALL_DATABASES" -eq 1 ]; then
    if ! db_list=$(source_psql postgres -c "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1" 2>/dev/null); then
        die "cannot connect to source database 'postgres' for --all-databases (check host/port/user and PGPASSWORD/PGPASSFILE/--password-file; --all-databases requires a connection to database postgres)"
    fi
    while IFS= read -r dbname; do
        [ -n "$dbname" ] || continue
        if ! is_safe_source_db_name "$dbname"; then
            die "source database name '$dbname' contains unsupported characters (script supports [A-Za-z0-9_.-] database names)"
        fi
        DBS[DB_COUNT]=$dbname
        DB_COUNT=$((DB_COUNT + 1))
    done <<EOF
$db_list
EOF
    if [ "$DB_COUNT" -eq 0 ]; then
        die "no connectable non-template databases found on source"
    fi
fi

if ! SERVER_META=$(source_psql "${DBS[0]}" -c "SELECT current_setting('server_version_num'), current_setting('server_version')" 2>&1); then
    die "cannot connect to source database '${DBS[0]}' with psql (check host/port/user/db and PGPASSWORD/PGPASSFILE/--password-file): $(first_line "$SERVER_META")"
fi
SERVER_META=$(printf '%s' "$SERVER_META" | tr '\n' ' ')
SOURCE_VERSION_NUM=${SERVER_META%%|*}
rest=${SERVER_META#*|}
SOURCE_VERSION=${rest%% *}
case "$SOURCE_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *)
        die "connected source is not PostgreSQL 18 compatible (server_version_num='$SOURCE_VERSION_NUM', server_version='$SOURCE_VERSION')"
        ;;
esac
SOURCE_VERSION_LINE="$SOURCE_VERSION (server_version_num=$SOURCE_VERSION_NUM)"

NON_UTF8_SOURCE_LIST=""
i=0
while [ "$i" -lt "$DB_COUNT" ]; do
    db=${DBS[$i]}
    if ! is_safe_source_db_name "$db"; then
        die "source database name '$db' contains unsupported characters"
    fi
    if ! source_psql "$db" -c "SELECT 1" >/dev/null 2>&1; then
        die "cannot connect to source database '$db' (check permissions/credentials)"
    fi
    if ! db_enc=$(source_psql "$db" -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = current_database()" 2>&1); then
        die "could not query source database encoding for '$db': $(first_line "$db_enc")"
    fi
    db_enc=$(printf '%s' "$db_enc" | tr -d '[:space:]')
    case "$db_enc" in
        UTF8) ;;
        '') die "could not determine source database encoding for '$db'" ;;
        *) NON_UTF8_SOURCE_LIST="$NON_UTF8_SOURCE_LIST $db=$db_enc" ;;
    esac
    i=$((i + 1))
done
if [ -n "$NON_UTF8_SOURCE_LIST" ]; then
    die "refusing non-UTF8 source database(s):$NON_UTF8_SOURCE_LIST; pgrust v0.4 target accepts UTF8 only and automatic table checksums compare server-encoding bytes (pg_dump also emits source-encoding COPY data). Convert each source database to UTF8 first (e.g. create a UTF8 database from template0, load pg_dump -E UTF8 output, verify) and rerun into a fresh --new-datadir; no dump or target was created by this run"
fi

# Fail closed before any dump/target creation on source features that a
# per-database logical dump cannot faithfully carry.
if ! tablespaces_out=$(source_psql "${DBS[0]}" -c "SELECT spcname FROM pg_tablespace WHERE oid >= 16384 ORDER BY 1" 2>&1); then
    die "could not check source tablespaces for database '${DBS[0]}': $(first_line "$tablespaces_out")"
fi
tablespaces_out=$(printf '%s\n' "$tablespaces_out" | sed '/^[[:space:]]*$/d')
if [ -n "$tablespaces_out" ]; then
    die "refusing migration: source uses non-default tablespace(s): $(printf '%s' "$tablespaces_out" | tr '\n' ' '); per-database dumps use --no-tablespaces and would silently lose tablespace placement. Move objects to pg_default or migrate tablespace placement manually with matching target paths, then rerun; no dump or target was created"
fi
if ! slots_out=$(source_psql "${DBS[0]}" -c "SELECT slot_name || '|' || slot_type || '|' || coalesce(database, '') FROM pg_replication_slots ORDER BY 1" 2>&1); then
    die "could not check source replication slots for database '${DBS[0]}': $(first_line "$slots_out")"
fi
slots_out=$(printf '%s\n' "$slots_out" | sed '/^[[:space:]]*$/d')
if [ -n "$slots_out" ]; then
    die "refusing migration: source has replication slot(s): $(printf '%s' "$slots_out" | tr '\n' ' '); slots are cluster-global and not included in per-database dumps. Recreate them manually after cutover (or drop obsolete slots), then rerun; no dump or target was created"
fi
sub_idx=0
while [ "$sub_idx" -lt "$DB_COUNT" ]; do
    sub_db=${DBS[$sub_idx]}
    if ! subs_out=$(source_psql "$sub_db" -c "SELECT subname FROM pg_subscription ORDER BY 1" 2>&1); then
        die "could not check source subscriptions in database '$sub_db': $(first_line "$subs_out")"
    fi
    subs_out=$(printf '%s\n' "$subs_out" | sed '/^[[:space:]]*$/d')
    if [ -n "$subs_out" ]; then
        die "refusing migration: source database '$sub_db' has subscription(s): $(printf '%s' "$subs_out" | tr '\n' ' '); subscriptions (and their credentials) are not included in per-database dumps. Recreate them manually after cutover, then rerun; no dump or target was created"
    fi
    sub_idx=$((sub_idx + 1))
done

if src_data_dir=$(source_psql "${DBS[0]}" -c "SHOW data_directory" 2>/dev/null); then
    src_data_dir=$(printf '%s' "$src_data_dir" | tr -d '\r\n')
    if [ -n "$src_data_dir" ] && [ -d "$src_data_dir" ]; then
        src_data_dir_canon=$(cd "$src_data_dir" && pwd -P)
        case "$NEW_DATADIR_CANON/" in
            "$src_data_dir_canon/"*)
                die "refusing: --new-datadir ($NEW_DATADIR_CANON) overlaps the connected source server's data_directory ($src_data_dir_canon)"
                ;;
        esac
    elif [ "$src_data_dir" = "$NEW_DATADIR_CANON" ]; then
        die "refusing: --new-datadir is the connected source server's data_directory: $src_data_dir"
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK"
    info "dry-run: pg_bin=$PG_BIN pg_dump=$PG_DUMP_BIN pg_restore=$PG_RESTORE_BIN"
    info "dry-run: target pgrust postgres: $postgres_version; initdb: $initdb_version"
    info "dry-run: target share=$FOUND_SHARE_DIR new_port=$NEW_PORT superuser=$SUPERUSER"
    info "dry-run: source host=${HOST:-<libpq-default>} port=${PORT:-<libpq-default>} user=${DBUSER:-<libpq-default>} version=$SOURCE_VERSION_LINE"
    info "dry-run: databases ($DB_COUNT): $(printf '%s ' "${DBS[@]}")"
    info "dry-run: new_datadir=$NEW_DATADIR_CANON dump_dir=$DUMP_DIR_CANON"
    if [ "$GLOBALS" -eq 1 ]; then
        info "dry-run: globals=enabled (pg_dumpall --globals-only into dump_dir mode 0600; bootstrap superuser '$SUPERUSER' CREATE/ALTER ... WITH skipped)"
    else
        info "dry-run: globals=disabled (roles/globals will NOT be migrated; pass --globals or restore pg_dumpall --globals-only manually)"
    fi
    if [ "$METADATA" -eq 1 ]; then
        info "dry-run: metadata=enabled (database owner/ACL/comment/settings + object owners/privileges/comments/publications restored and verified)"
    else
        info "dry-run: metadata=disabled (per-database owners/ACLs/comments/settings will NOT be migrated; pass --globals --metadata to include them)"
    fi
    info "dry-run: source-feature guards: non-default tablespaces, replication slots/subscriptions refused; publications preserved/verified with --metadata"
    if [ "$NO_CHECKSUMS" -eq 1 ]; then
        info "dry-run: automatic table checksums disabled (--no-checksums)"
    elif [ "$CHECKSUM_ROW_LIMIT" -eq 0 ]; then
        info "dry-run: automatic table checksums enabled for all tables"
    else
        info "dry-run: automatic table checksums enabled for tables up to $CHECKSUM_ROW_LIMIT rows"
    fi
    if [ -n "$COMPRESS" ]; then
        info "dry-run: compression=$COMPRESS"
    fi
    if [ "$TABLE_COUNT" -gt 0 ] || [ "$VERIFY_SQL_COUNT" -gt 0 ]; then
        info "dry-run: custom checks: tables=$TABLE_COUNT expect_rows=$EXPECT_ROWS_COUNT expect_checksum=$EXPECT_CHECKSUM_COUNT verify_sql=$VERIFY_SQL_COUNT"
    fi
    info "dry-run: would dump custom-format archives to $DUMP_DIR_CANON, initdb a checksummed UTF8 cluster at $NEW_DATADIR_CANON, start pgrust on port $NEW_PORT (private Unix socket), restore, verify, then stop the temporary server (no switchover)"
    exit 0
fi

# --- Cleanup / server helpers ----------------------------------------------

stop_target_server() {
    local i=0
    if [ -n "${SERVER_PID:-}" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -INT "$SERVER_PID" 2>/dev/null || true
        while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt "$STOP_TIMEOUT" ]; do
            sleep 1
            i=$((i + 1))
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -TERM "$SERVER_PID" 2>/dev/null || true
            sleep 2
        fi
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -KILL "$SERVER_PID" 2>/dev/null || true
        fi
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    SERVER_PID=""
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_target_server
    if [ -n "${PARTIAL_FILE:-}" ] && [ -e "$PARTIAL_FILE" ]; then
        rm -f -- "$PARTIAL_FILE"
    fi
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            printf '%s: keeping run directory/logs: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        else
            rm -rf -- "$RUN_DIR"
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

target_psql() {
    local db=$1
    shift
    PGCONNECT_TIMEOUT=5 env -u PGPASSWORD "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At \
        -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d "$db" "$@"
}

wait_target_ready() {
    local i=0
    while [ "$i" -lt "$STARTUP_TIMEOUT" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            wait "$SERVER_PID" 2>/dev/null || true
            SERVER_PID=""
            return 1
        fi
        if target_psql postgres -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# --- Dump phase -------------------------------------------------------------

if [ ! -d "$DUMP_DIR_CANON" ]; then
    mkdir -p -- "$DUMP_DIR_CANON" || die "cannot create --dump-dir: $DUMP_DIR_CANON"
fi

RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-upg.XXXXXX") || die "cannot create temporary run directory"
SOCKET_DIR="$RUN_DIR/s"
mkdir -p -- "$SOCKET_DIR" || die "cannot create temporary socket directory"
chmod 700 "$RUN_DIR" "$SOCKET_DIR" 2>/dev/null || true
SERVER_LOG="$RUN_DIR/postgres.log"

TS=$(date -u +%Y%m%dT%H%M%SZ)
idx=0
while [ "$idx" -lt "$DB_COUNT" ]; do
    db=${DBS[$idx]}
    safe_db=$(printf '%s' "$db" | tr -c 'A-Za-z0-9_.-' '_')
    if [ -z "$safe_db" ]; then
        safe_db=db
    fi
    base="${safe_db}_${TS}.dump"
    n=1
    while [ -e "$DUMP_DIR_CANON/$base" ] || [ -e "$DUMP_DIR_CANON/$base.sha256" ] || [ -e "$DUMP_DIR_CANON/$base.meta" ]; do
        base="${safe_db}_${TS}_${n}.dump"
        n=$((n + 1))
    done
    dump_path="$DUMP_DIR_CANON/$base"
    start_epoch=$(date +%s)
    started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if ! PARTIAL_FILE=$(mktemp "$DUMP_DIR_CANON/.${base}.partial.XXXXXX"); then
        die "cannot create temporary dump file in $DUMP_DIR_CANON"
    fi
    partial_path=$PARTIAL_FILE
    info "dumping source database '$db' to $dump_path"
    dump_log="$RUN_DIR/pg_dump_${idx}.log"
    set -- -Fc -w -f "$partial_path"
    if [ -n "$COMPRESS" ]; then
        set -- "$@" "--compress=$COMPRESS"
    fi
    set -- "$@" ${SRC_CONN_ARGS[@]+"${SRC_CONN_ARGS[@]}"} -d "$db"
    if ! "$PG_DUMP_BIN" "$@" >"$dump_log" 2>&1; then
        tail -n 80 "$dump_log" >&2 || true
        die "pg_dump failed for database '$db'"
    fi
    if [ ! -s "$partial_path" ]; then
        die "pg_dump produced an empty dump for database '$db'"
    fi
    if ! sha=$(sha256_file "$partial_path"); then
        die "failed to compute sha256 of dump for database '$db'"
    fi
    if ! sha_verify=$(sha256_file "$partial_path"); then
        die "failed to re-verify sha256 of dump for database '$db'"
    fi
    if [ -z "$sha" ] || [ "$sha" != "$sha_verify" ]; then
        die "sha256 self-check failed for dump of database '$db'"
    fi
    dump_bytes=$(wc -c < "$partial_path" | tr -d ' ')
    mv -- "$partial_path" "$dump_path" || die "cannot move dump into place: $dump_path"
    PARTIAL_FILE=""
    printf '%s  %s\n' "$sha" "$base" > "$dump_path.sha256" || die "cannot write checksum file for $dump_path"
    if [ "$(sha256_file "$dump_path")" != "$sha" ]; then
        die "checksum verification failed after moving dump into place: $dump_path"
    fi
    end_epoch=$(date +%s)
    duration=$((end_epoch - start_epoch))
    finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    {
        printf 'format=pgrust-logical-upgrade-metadata-v1\n'
        printf 'dump_file=%s\n' "$base"
        printf 'dump_path=%s\n' "$dump_path"
        printf 'database=%s\n' "$db"
        printf 'source_host=%s\n' "${HOST:-<libpq-default>}"
        printf 'source_port=%s\n' "${PORT:-<libpq-default>}"
        printf 'source_user=%s\n' "${DBUSER:-<libpq-default>}"
        printf 'source_server_version=%s\n' "$SOURCE_VERSION"
        printf 'source_server_version_num=%s\n' "$SOURCE_VERSION_NUM"
        printf 'created_at_utc=%s\n' "$finished_at"
        printf 'started_at_utc=%s\n' "$started_at"
        printf 'finished_at_utc=%s\n' "$finished_at"
        printf 'duration_seconds=%s\n' "$duration"
        printf 'pg_dump_version=%s\n' "$("$PG_DUMP_BIN" --version 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        printf 'compress=%s\n' "${COMPRESS:-default}"
        printf 'dump_bytes=%s\n' "$dump_bytes"
        printf 'sha256=%s\n' "$sha"
    } > "$dump_path.meta" || die "cannot write metadata file for $dump_path"
    RESTORE_SRC_DBS[RESTORE_COUNT]=$db
    RESTORE_DUMPS[RESTORE_COUNT]=$dump_path
    RESTORE_COUNT=$((RESTORE_COUNT + 1))
    info "dump complete: $dump_path (sha256=$sha bytes=$dump_bytes duration=${duration}s)"
    idx=$((idx + 1))
done

# --- Optional globals dump --------------------------------------------------

if [ "$GLOBALS" -eq 1 ]; then
    globals_base="globals_${TS}.sql"
    n=1
    while [ -e "$DUMP_DIR_CANON/$globals_base" ] || [ -e "$DUMP_DIR_CANON/$globals_base.sha256" ] || [ -e "$DUMP_DIR_CANON/$globals_base.meta" ]; do
        globals_base="globals_${TS}_${n}.sql"
        n=$((n + 1))
    done
    GLOBALS_DUMP="$DUMP_DIR_CANON/$globals_base"
    if ! PARTIAL_FILE=$(mktemp "$DUMP_DIR_CANON/.${globals_base}.partial.XXXXXX"); then
        die "cannot create temporary globals file in $DUMP_DIR_CANON"
    fi
    partial_path=$PARTIAL_FILE
    info "dumping source globals/roles to $GLOBALS_DUMP"
    globals_log="$RUN_DIR/pg_dumpall_globals.log"
    if ! "$PG_DUMPALL_BIN" -w --globals-only ${SRC_CONN_ARGS[@]+"${SRC_CONN_ARGS[@]}"} -f "$partial_path" >"$globals_log" 2>&1; then
        sanitize_sql_log "$globals_log"
        die "pg_dumpall --globals-only failed"
    fi
    if [ ! -s "$partial_path" ]; then
        die "pg_dumpall --globals-only produced an empty file"
    fi
    if ! GLOBALS_SHA=$(sha256_file "$partial_path"); then
        die "failed to compute sha256 of globals dump"
    fi
    chmod 600 "$partial_path" 2>/dev/null || true
    mv -- "$partial_path" "$GLOBALS_DUMP" || die "cannot move globals dump into place: $GLOBALS_DUMP"
    chmod 600 "$GLOBALS_DUMP" 2>/dev/null || true
    PARTIAL_FILE=""
    printf '%s  %s\n' "$GLOBALS_SHA" "$globals_base" > "$GLOBALS_DUMP.sha256" || die "cannot write globals checksum file"
    chmod 600 "$GLOBALS_DUMP.sha256" 2>/dev/null || true
    {
        printf 'format=pgrust-logical-upgrade-globals-v1\n'
        printf 'globals_file=%s\n' "$globals_base"
        printf 'globals_path=%s\n' "$GLOBALS_DUMP"
        printf 'source_server_version=%s\n' "$SOURCE_VERSION"
        printf 'source_server_version_num=%s\n' "$SOURCE_VERSION_NUM"
        printf 'created_at_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'pg_dumpall_version=%s\n' "$("$PG_DUMPALL_BIN" --version 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        printf 'sha256=%s\n' "$GLOBALS_SHA"
        printf 'contains_password_hashes=yes-file-mode-0600-never-logged\n'
    } > "$GLOBALS_DUMP.meta" || die "cannot write globals metadata file"
    chmod 600 "$GLOBALS_DUMP.meta" 2>/dev/null || true
    info "globals dump complete: $GLOBALS_DUMP (sha256=$GLOBALS_SHA; mode 0600, contents never printed)"
else
    warn "globals/roles are NOT migrated without --globals; dump/recreate roles with official PG18 pg_dumpall --globals-only separately"
fi

# --- Initialize and start new pgrust cluster --------------------------------

info "initializing new pgrust cluster at $NEW_DATADIR_CANON (UTF8, data checksums, temporary trust auth)"
INITDB_LOG="$RUN_DIR/initdb.log"
if ! "$INITDB_BIN" -n -D "$NEW_DATADIR_CANON" --no-locale --encoding=UTF8 -U "$SUPERUSER" \
        -A trust --data-checksums --no-instructions >"$INITDB_LOG" 2>&1; then
    tail -n 80 "$INITDB_LOG" >&2 || true
    die "pgrust initdb failed (new data directory left in place for inspection: $NEW_DATADIR_CANON)"
fi

info "starting new pgrust server on port $NEW_PORT (private Unix socket only)"
(
    ulimit -s "$STACK_LIMIT_KB" || exit 1
    export RUST_MIN_STACK="$RUST_MIN_STACK_VALUE"
    export PGRUST_PGSHAREDIR="$FOUND_SHARE_DIR"
    exec "$POSTGRES_BIN" -D "$NEW_DATADIR_CANON" \
        -k "$SOCKET_DIR" -p "$NEW_PORT" \
        -c listen_addresses= \
        -c io_method=sync \
        -c max_stack_depth="$MAX_STACK_DEPTH_KB"
) >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

if ! wait_target_ready; then
    tail -n 80 "$SERVER_LOG" >&2 || true
    if [ -n "${SERVER_PID:-}" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        stop_target_server
    fi
    if [ "$KEEP" -eq 1 ]; then
        warn "new data directory left in place: $NEW_DATADIR_CANON"
    fi
    die "new pgrust server failed to become ready within ${STARTUP_TIMEOUT}s"
fi

if ! target_version=$(target_psql postgres -c "SELECT current_setting('server_version_num'), current_setting('server_version'), version()" 2>&1); then
    die "could not query new target server version: $(first_line "$target_version")"
fi
target_version=$(printf '%s' "$target_version" | tr '\n' ' ')
tv_num=${target_version%%|*}
tv_rest=${target_version#*|}
tv_ver=${tv_rest%%|*}
tv_banner=${tv_rest#*|}
case "$tv_banner" in
    *pgrust*) ;;
    *) die "new target server does not report pgrust in version(): $(first_line "$tv_banner")" ;;
esac
if [ "$tv_ver" != "$EXPECTED_PG_VERSION" ]; then
    die "new target server reports server_version=$tv_ver, expected $EXPECTED_PG_VERSION"
fi
case "$tv_num" in
    18[0-9][0-9][0-9][0-9]) ;;
    *) die "new target server reports unexpected server_version_num=$tv_num" ;;
esac
if ! dc_out=$(target_psql postgres -c "SHOW data_checksums" 2>&1); then
    die "could not query SHOW data_checksums on new target server: $(first_line "$dc_out")"
fi
dc_out=$(printf '%s' "$dc_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
if [ "$dc_out" != "on" ]; then
    die "new target cluster does not have data checksums enabled (SHOW data_checksums=$dc_out)"
fi
if target_dd=$(target_psql postgres -c "SHOW data_directory" 2>/dev/null); then
    target_dd=$(printf '%s' "$target_dd" | tr -d '\r\n')
    if [ -n "$target_dd" ]; then
        if [ -d "$target_dd" ]; then
            target_dd_canon=$(cd "$target_dd" && pwd -P)
        else
            target_dd_canon=$target_dd
        fi
        if [ "$target_dd_canon" != "$NEW_DATADIR_CANON" ]; then
            die "new target server data_directory is '$target_dd_canon', expected '$NEW_DATADIR_CANON'"
        fi
    fi
fi
info "target server ready: version=$tv_ver ($tv_banner), data_checksums=$dc_out"

# --- Restore globals (optional) ---------------------------------------------

if [ "$GLOBALS" -eq 1 ]; then
    if [ ! -r "$GLOBALS_DUMP" ]; then
        die "globals dump is not readable: $GLOBALS_DUMP"
    fi
    filtered_globals="$RUN_DIR/globals_filtered.sql"
    awk -v su="$SUPERUSER" '
        $0 == "CREATE ROLE " su ";" { next }
        $0 ~ ("^CREATE ROLE " su " WITH .*;$") { next }
        index($0, "ALTER ROLE " su " WITH ") == 1 { next }
        { print }
    ' "$GLOBALS_DUMP" > "$filtered_globals" || die "failed to filter globals SQL"
    chmod 600 "$filtered_globals" 2>/dev/null || true
    globals_restore_log="$RUN_DIR/globals_restore.log"
    info "restoring globals/roles into native target (bootstrap superuser '$SUPERUSER' CREATE/ALTER ... WITH skipped)"
    if ! env -u PGPASSWORD "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 \
            -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d postgres \
            -f "$filtered_globals" >"$globals_restore_log" 2>&1; then
        sanitize_sql_log "$globals_restore_log"
        die "restoring globals into new native target failed (filtered SQL kept only in run dir; use --keep to inspect; error log redacted)"
    fi
    GLOBALS_RESTORED=1
    info "globals restore exit code 0 (roles/role settings restored)"
fi

# --- Per-database metadata capture/apply/verify (--metadata) ----------------

DB_OWNER_SQL="SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()"
DB_COMMENT_SQL="SELECT coalesce(shobj_description(oid, 'pg_database'), '<null>') FROM pg_database WHERE datname = current_database()"
DB_SETTINGS_SQL="SELECT coalesce(string_agg(cfg, E'\n' ORDER BY cfg), '') FROM pg_db_role_setting s, LATERAL unnest(coalesce(s.setconfig, ARRAY[]::text[])) AS cfg WHERE s.setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.setrole = 0"
DB_ACL_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || '|' || a.privilege_type || '|' || a.is_grantable::text AS x FROM pg_database d, LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a WHERE d.datname = current_database()) s"
DB_OWNER_META_APPLY_SQL="SELECT format('ALTER DATABASE __PGRUST_TARGET_DB__ OWNER TO %I;', pg_get_userbyid(datdba)) FROM pg_database WHERE datname = current_database()"
DB_COMMENT_META_APPLY_SQL="SELECT format('COMMENT ON DATABASE __PGRUST_TARGET_DB__ IS %L;', shobj_description(oid, 'pg_database')) FROM pg_database WHERE datname = current_database()"
DB_BAD_SETTINGS_SQL="SELECT count(*) FROM pg_db_role_setting s, LATERAL unnest(coalesce(s.setconfig, ARRAY[]::text[])) AS cfg WHERE s.setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.setrole = 0 AND split_part(cfg, '=', 1) !~ '^[A-Za-z_][A-Za-z0-9_.]*$'"
DB_SETTINGS_META_APPLY_SQL="SELECT format('ALTER DATABASE __PGRUST_TARGET_DB__ SET %s = %L;', split_part(cfg, '=', 1), substr(cfg, strpos(cfg, '=') + 1)) FROM pg_db_role_setting s, LATERAL unnest(coalesce(s.setconfig, ARRAY[]::text[])) AS cfg WHERE s.setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database()) AND s.setrole = 0 AND split_part(cfg, '=', 1) ~ '^[A-Za-z_][A-Za-z0-9_.]*$' ORDER BY 1"
DB_ACL_REVOKE_PUBLIC_META_SQL="SELECT format('REVOKE ALL ON DATABASE __PGRUST_TARGET_DB__ FROM PUBLIC;') FROM pg_database WHERE datname = current_database() AND datacl IS NOT NULL"
DB_ACL_REVOKE_META_SQL="SELECT DISTINCT format('REVOKE ALL ON DATABASE __PGRUST_TARGET_DB__ FROM %s;', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(a.grantee)) END) FROM pg_database d, LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a WHERE d.datname = current_database() AND d.datacl IS NOT NULL ORDER BY 1"
DB_ACL_GRANT_META_SQL="SELECT format('GRANT %s ON DATABASE __PGRUST_TARGET_DB__ TO %s%s;', a.privilege_type, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(a.grantee)) END, CASE WHEN a.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END) FROM pg_database d, LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a WHERE d.datname = current_database() AND d.datacl IS NOT NULL ORDER BY a.grantee, a.privilege_type"
SCHEMA_META_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT n.nspname || '|' || pg_get_userbyid(n.nspowner) || '|' || coalesce(obj_description(n.oid, 'pg_namespace'), '') || '|' || coalesce((SELECT string_agg(y, ',' ORDER BY y) FROM (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ':' || a.privilege_type || CASE WHEN a.is_grantable THEN '!' ELSE '' END AS y FROM aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a) s2), '') AS x FROM pg_namespace n WHERE n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema' AND n.nspname <> 'public') s"
PUBLIC_SCHEMA_META_SQL="SELECT 'public|' || pg_get_userbyid(n.nspowner) || '|' || coalesce(obj_description(n.oid, 'pg_namespace'), '') || '|' || coalesce((SELECT string_agg(y, ',' ORDER BY y) FROM (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ':' || a.privilege_type || CASE WHEN a.is_grantable THEN '!' ELSE '' END AS y FROM aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a) s2), '') FROM pg_namespace n WHERE n.nspname = 'public' AND EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'public')"
REL_META_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT n.nspname || '.' || c.relname || '|' || c.relkind::text || '|' || pg_get_userbyid(c.relowner) || '|' || coalesce(obj_description(c.oid, 'pg_class'), '') || '|' || coalesce((SELECT string_agg(y, ',' ORDER BY y) FROM (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ':' || a.privilege_type || CASE WHEN a.is_grantable THEN '!' ELSE '' END AS y FROM aclexplode(coalesce(c.relacl, acldefault((CASE WHEN c.relkind = 'S' THEN 's' ELSE 'r' END)::\"char\", c.relowner))) a) s2), '') AS x FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r','p','v','m','S','f') AND n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema' AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')) s"
COL_COMMENT_META_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT n.nspname || '.' || c.relname || '.' || att.attnum || '|' || coalesce(col_description(c.oid, att.attnum), '') AS x FROM pg_attribute att JOIN pg_class c ON c.oid = att.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE att.attnum > 0 AND NOT att.attisdropped AND c.relkind IN ('r','p','v','m','f') AND n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema' AND col_description(c.oid, att.attnum) IS NOT NULL) s"
FUNC_META_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')|' || pg_get_userbyid(p.proowner) || '|' || coalesce(obj_description(p.oid, 'pg_proc'), '') || '|' || coalesce((SELECT string_agg(y, ',' ORDER BY y) FROM (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ':' || a.privilege_type || CASE WHEN a.is_grantable THEN '!' ELSE '' END AS y FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a) s2), '') AS x FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema' AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')) s"
PUBLICATIONS_SQL="SELECT coalesce(string_agg(x, E'\n' ORDER BY x), '') FROM (SELECT p.pubname || '|' || pg_get_userbyid(p.pubowner) || '|' || p.puballtables::text || '|' || coalesce((SELECT string_agg(schemaname || '.' || tablename, ',' ORDER BY schemaname, tablename) FROM pg_publication_tables pt WHERE pt.pubname = p.pubname), '') AS x FROM pg_publication p) s"

capture_db_metadata_sql() {
    local src_db=$1 out=$2 q outval
    : > "$out" || die "cannot create metadata SQL file: $out"
    chmod 600 "$out" 2>/dev/null || true
    if ! bad_settings=$(source_psql "$src_db" -c "$DB_BAD_SETTINGS_SQL" 2>&1); then
        die "could not validate source database settings for '$src_db': $(first_line "$bad_settings")"
    fi
    bad_settings=$(printf '%s' "$bad_settings" | tr -d '[:space:]')
    if [ "$bad_settings" != "0" ]; then
        die "refusing metadata migration: source database '$src_db' has an unsupported database-level setting name"
    fi
    for q in "$DB_OWNER_META_APPLY_SQL" "$DB_COMMENT_META_APPLY_SQL" "$DB_SETTINGS_META_APPLY_SQL" "$DB_ACL_REVOKE_PUBLIC_META_SQL" "$DB_ACL_REVOKE_META_SQL" "$DB_ACL_GRANT_META_SQL"; do
        if ! outval=$(source_psql "$src_db" -c "$q" 2>&1); then
            die "could not read source database metadata for '$src_db': $(first_line "$outval")"
        fi
        if [ -n "$outval" ]; then
            printf '%s\n' "$outval" >> "$out"
        fi
    done
    if [ ! -s "$out" ]; then
        die "internal error: captured empty metadata SQL for database '$src_db'"
    fi
}

apply_db_metadata() {
    local src_db=$1 tgt_db=$2 idx=$3
    local meta_raw="$RUN_DIR/dbmeta_raw_${idx}.sql"
    local meta_applied="$RUN_DIR/dbmeta_apply_${idx}.sql"
    local meta_log="$RUN_DIR/dbmeta_apply_${idx}.log"
    capture_db_metadata_sql "$src_db" "$meta_raw"
    sed "s/__PGRUST_TARGET_DB__/\"${tgt_db}\"/g" "$meta_raw" > "$meta_applied" || die "failed to render metadata SQL for '$tgt_db'"
    chmod 600 "$meta_applied" 2>/dev/null || true
    if ! env -u PGPASSWORD "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 \
            -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d postgres \
            -f "$meta_applied" >"$meta_log" 2>&1; then
        tail -n 80 "$meta_log" >&2 || true
        die "applying per-database metadata failed for '$src_db' -> '$tgt_db'"
    fi
    info "applied per-database metadata (owner/ACL/comment/settings) for '$src_db' -> '$tgt_db'"
}

compare_meta_query() {
    local label=$1 src_db=$2 tgt_db=$3 sql=$4
    local src_val tgt_val
    if ! src_val=$(source_psql "$src_db" -c "$sql" 2>&1); then
        die "could not read source $label for '$src_db': $(first_line "$src_val")"
    fi
    if ! tgt_val=$(target_psql "$tgt_db" -c "$sql" 2>&1); then
        die "could not read target $label for '$tgt_db': $(first_line "$tgt_val")"
    fi
    if [ "$src_val" != "$tgt_val" ]; then
        show_list_diff "$label" "$src_val" "$tgt_val"
        die "metadata mismatch ($label) for database '$src_db' -> '$tgt_db'"
    fi
}

verify_db_metadata() {
    local src_db=$1 tgt_db=$2
    compare_meta_query "database owner" "$src_db" "$tgt_db" "$DB_OWNER_SQL"
    compare_meta_query "database comment" "$src_db" "$tgt_db" "$DB_COMMENT_SQL"
    compare_meta_query "database settings" "$src_db" "$tgt_db" "$DB_SETTINGS_SQL"
    compare_meta_query "database ACL" "$src_db" "$tgt_db" "$DB_ACL_SQL"
    compare_meta_query "schema owner/comment/ACL" "$src_db" "$tgt_db" "$SCHEMA_META_SQL"
    compare_meta_query "public schema owner/comment/ACL" "$src_db" "$tgt_db" "$PUBLIC_SCHEMA_META_SQL"
    compare_meta_query "relation owner/comment/ACL" "$src_db" "$tgt_db" "$REL_META_SQL"
    compare_meta_query "column comments" "$src_db" "$tgt_db" "$COL_COMMENT_META_SQL"
    compare_meta_query "function owner/comment/ACL" "$src_db" "$tgt_db" "$FUNC_META_SQL"
    compare_meta_query "publications" "$src_db" "$tgt_db" "$PUBLICATIONS_SQL"
}

# --- Restore phase ----------------------------------------------------------

restore_idx=0
while [ "$restore_idx" -lt "$RESTORE_COUNT" ]; do
    src_db=${RESTORE_SRC_DBS[$restore_idx]}
    dump_path=${RESTORE_DUMPS[$restore_idx]}
    if [ -n "$TARGET_DB" ]; then
        target_db=$TARGET_DB
    else
        target_db=$src_db
    fi

    if [ ! -r "$dump_path" ]; then
        die "dump file is not readable: $dump_path"
    fi
    if [ ! -r "${dump_path}.sha256" ]; then
        die "checksum file missing for dump: ${dump_path}.sha256"
    fi
    expected_sha=$(awk 'NR == 1 { print $1 }' "${dump_path}.sha256")
    case "$expected_sha" in
        ''|*[!0-9a-fA-F]*) die "invalid sha256 file: ${dump_path}.sha256" ;;
    esac
    if [ "${#expected_sha}" -ne 64 ]; then
        die "sha256 in checksum file must be 64 hex characters: ${dump_path}.sha256"
    fi
    if ! actual_sha=$(sha256_file "$dump_path"); then
        die "neither sha256sum nor shasum is available to verify dump"
    fi
    if [ "$actual_sha" != "$expected_sha" ]; then
        die "dump checksum mismatch for $dump_path (expected $expected_sha, got $actual_sha)"
    fi
    if ! "$PG_RESTORE_BIN" --list "$dump_path" >/dev/null 2>&1; then
        die "dump is not a readable custom-format archive: $dump_path"
    fi

    if exists_out=$(target_psql postgres -c "SELECT 1 FROM pg_database WHERE datname = '$target_db'" 2>&1); then
        :
    else
        die "could not query target databases: $(first_line "$exists_out")"
    fi
    exists_out=$(printf '%s' "$exists_out" | tr -d '[:space:]')
    if [ "$exists_out" = "1" ]; then
        if [ "$target_db" != "postgres" ] || [ "$src_db" != "postgres" ]; then
            die "target database '$target_db' already exists in the new cluster (only the fresh cluster's built-in postgres database may be reused when the source database is also postgres)"
        fi
        info "using existing fresh-cluster database 'postgres' for source database 'postgres'"
    else
        info "creating target database '$target_db' (UTF8, template0)"
        if ! target_psql postgres -c "CREATE DATABASE \"$target_db\" TEMPLATE template0 ENCODING 'UTF8'" >"$RUN_DIR/create_db_${restore_idx}.log" 2>&1; then
            tail -n 80 "$RUN_DIR/create_db_${restore_idx}.log" >&2 || true
            die "failed to create target database '$target_db'"
        fi
    fi

    restore_start=$(date +%s)
    info "restoring $dump_path into database '$target_db'"
    restore_log="$RUN_DIR/pg_restore_${restore_idx}.log"
    restore_args=(--exit-on-error --no-tablespaces -w -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d "$target_db" "$dump_path")
    if [ "$METADATA" -eq 0 ]; then
        restore_args=(--no-owner --no-privileges "${restore_args[@]}")
    fi
    if ! env -u PGPASSWORD "$PG_RESTORE_BIN" "${restore_args[@]}" >"$restore_log" 2>&1; then
        tail -n 80 "$restore_log" >&2 || true
        die "pg_restore failed for source database '$src_db' -> target '$target_db'"
    fi
    if [ "$METADATA" -eq 1 ]; then
        apply_db_metadata "$src_db" "$target_db" "$restore_idx"
    fi
    restore_end=$(date +%s)
    restore_seconds=$((restore_end - restore_start))
    info "pg_restore exit code 0 for '$src_db' -> '$target_db' (${restore_seconds}s)"
    RESTORE_TGT_DBS[restore_idx]=$target_db
    restore_idx=$((restore_idx + 1))
done

# --- Verification phase -----------------------------------------------------

TABLES_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r','p') AND NOT c.relispartition AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
ROLES_SQL="SELECT rolname || '|' || rolcanlogin::text || '|' || rolsuper::text || '|' || coalesce(array_to_string(rolconfig, ';'), '') FROM pg_roles WHERE rolname NOT LIKE 'pg_%' ORDER BY 1"
COLUMNAR_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_am am ON am.oid = c.relam WHERE c.relkind IN ('r','p') AND am.amname = 'pgrcolumnar' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
EXT_SQL="SELECT extname || '|' || extversion FROM pg_extension ORDER BY extname"

find_expect_rows() {
    local table=$1 i=0
    while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
        if [ "${EXPECT_ROWS_TABLES[$i]}" = "$table" ]; then
            printf '%s\n' "${EXPECT_ROWS_COUNTS[$i]}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

find_expect_checksum() {
    local table=$1 i=0
    while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
        if [ "${EXPECT_CHECKSUM_TABLES[$i]}" = "$table" ]; then
            printf '%s\n' "${EXPECT_CHECKSUMS[$i]}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

show_list_diff() {
    local label=$1 a=$2 b=$3
    if command -v diff >/dev/null 2>&1 && [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
        printf '%s\n' "$a" > "$RUN_DIR/diff_a.txt"
        printf '%s\n' "$b" > "$RUN_DIR/diff_b.txt"
        diff -u "$RUN_DIR/diff_a.txt" "$RUN_DIR/diff_b.txt" >&2 || true
    fi
    printf '%s\n' "$SCRIPT_NAME: $label mismatch (left/source vs right/target)" >&2
}

verify_idx=0
while [ "$verify_idx" -lt "$RESTORE_COUNT" ]; do
    src_db=${RESTORE_SRC_DBS[$verify_idx]}
    tgt_db=${RESTORE_TGT_DBS[$verify_idx]}

    if ! tgt_enc=$(target_psql "$tgt_db" -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = current_database()" 2>&1); then
        die "could not query target database encoding for '$tgt_db': $(first_line "$tgt_enc")"
    fi
    tgt_enc=$(printf '%s' "$tgt_enc" | tr -d '[:space:]')
    if [ "$tgt_enc" != "UTF8" ]; then
        die "target database '$tgt_db' encoding is '$tgt_enc', expected UTF8"
    fi

    if ! src_tables=$(source_psql "$src_db" -c "$TABLES_SQL" 2>&1); then
        die "failed to list source tables in database '$src_db': $(first_line "$src_tables")"
    fi
    if ! tgt_tables=$(target_psql "$tgt_db" -c "$TABLES_SQL" 2>&1); then
        die "failed to list target tables in database '$tgt_db': $(first_line "$tgt_tables")"
    fi
    if [ "$src_tables" != "$tgt_tables" ]; then
        show_list_diff "table list" "$src_tables" "$tgt_tables"
        die "table list mismatch for database '$src_db' -> '$tgt_db'"
    fi

    if ! src_col=$(source_psql "$src_db" -c "$COLUMNAR_SQL" 2>&1); then
        die "failed to list source pgrcolumnar tables in database '$src_db': $(first_line "$src_col")"
    fi
    if ! tgt_col=$(target_psql "$tgt_db" -c "$COLUMNAR_SQL" 2>&1); then
        die "failed to list target pgrcolumnar tables in database '$tgt_db': $(first_line "$tgt_col")"
    fi
    if [ "$src_col" != "$tgt_col" ]; then
        show_list_diff "pgrcolumnar table list" "$src_col" "$tgt_col"
        die "pgrcolumnar table list mismatch for database '$src_db' -> '$tgt_db'"
    fi

    db_tables=0
    db_checksums=0
    db_skipped=0
    if [ -n "$src_tables" ]; then
        while IFS= read -r table; do
            [ -n "$table" ] || continue
            if ! src_count=$(source_psql "$src_db" -c "SELECT count(*) FROM $table" 2>&1); then
                die "row count query failed on source database '$src_db', table $table: $(first_line "$src_count")"
            fi
            if ! tgt_count=$(target_psql "$tgt_db" -c "SELECT count(*) FROM $table" 2>&1); then
                die "row count query failed on target database '$tgt_db', table $table: $(first_line "$tgt_count")"
            fi
            src_count=$(printf '%s' "$src_count" | tr -d '[:space:]')
            tgt_count=$(printf '%s' "$tgt_count" | tr -d '[:space:]')
            case "$src_count" in
                ''|*[!0-9]*) die "unexpected source row count for table $table in database '$src_db': '$src_count'" ;;
            esac
            case "$tgt_count" in
                ''|*[!0-9]*) die "unexpected target row count for table $table in database '$tgt_db': '$tgt_count'" ;;
            esac
            if [ "$src_count" != "$tgt_count" ]; then
                die "row count mismatch for database '$src_db' -> '$tgt_db', table $table: source=$src_count target=$tgt_count"
            fi
            db_tables=$((db_tables + 1))
            TOTAL_TABLES=$((TOTAL_TABLES + 1))

            if [ "$NO_CHECKSUMS" -eq 0 ]; then
                if [ "$CHECKSUM_ROW_LIMIT" -eq 0 ] || [ "$src_count" -le "$CHECKSUM_ROW_LIMIT" ]; then
                    checksum_sql="SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), '')) FROM $table AS t"
                    if ! src_sum=$(source_psql "$src_db" -c "$checksum_sql" 2>&1); then
                        die "checksum query failed on source database '$src_db', table $table: $(first_line "$src_sum") (use --no-checksums or --checksum-row-limit after row-count verification)"
                    fi
                    if ! tgt_sum=$(target_psql "$tgt_db" -c "$checksum_sql" 2>&1); then
                        die "checksum query failed on target database '$tgt_db', table $table: $(first_line "$tgt_sum") (use --no-checksums or --checksum-row-limit after row-count verification)"
                    fi
                    src_sum=$(printf '%s' "$src_sum" | tr -d '[:space:]' | tr 'A-F' 'a-f')
                    tgt_sum=$(printf '%s' "$tgt_sum" | tr -d '[:space:]' | tr 'A-F' 'a-f')
                    if [ -z "$src_sum" ] || [ -z "$tgt_sum" ]; then
                        die "empty checksum output for table $table in database '$src_db' -> '$tgt_db'"
                    fi
                    if [ "$src_sum" != "$tgt_sum" ]; then
                        die "checksum mismatch for database '$src_db' -> '$tgt_db', table $table: source=$src_sum target=$tgt_sum"
                    fi
                    db_checksums=$((db_checksums + 1))
                    TOTAL_CHECKSUMS=$((TOTAL_CHECKSUMS + 1))
                else
                    db_skipped=$((db_skipped + 1))
                    CHECKSUM_SKIPPED=$((CHECKSUM_SKIPPED + 1))
                fi
            fi
        done <<EOF
$src_tables
EOF
    fi

    # Extension names and versions.
    src_ext_file="$RUN_DIR/ext_src_${verify_idx}.txt"
    tgt_ext_file="$RUN_DIR/ext_tgt_${verify_idx}.txt"
    if ! source_psql "$src_db" -c "$EXT_SQL" >"$src_ext_file" 2>"$RUN_DIR/ext_src_err.txt"; then
        die "extension query failed on source database '$src_db': $(first_line "$(cat "$RUN_DIR/ext_src_err.txt" 2>/dev/null)")"
    fi
    if ! target_psql "$tgt_db" -c "$EXT_SQL" >"$tgt_ext_file" 2>"$RUN_DIR/ext_tgt_err.txt"; then
        die "extension query failed on target database '$tgt_db': $(first_line "$(cat "$RUN_DIR/ext_tgt_err.txt" 2>/dev/null)")"
    fi
    LC_ALL=C sed '/^$/d' "$src_ext_file" > "$RUN_DIR/ext_src_clean_${verify_idx}.txt"
    LC_ALL=C sed '/^$/d' "$tgt_ext_file" > "$RUN_DIR/ext_tgt_clean_${verify_idx}.txt"
    src_names="$RUN_DIR/ext_src_names_${verify_idx}.txt"
    tgt_names="$RUN_DIR/ext_tgt_names_${verify_idx}.txt"
    awk -F'|' '{ print $1 }' "$RUN_DIR/ext_src_clean_${verify_idx}.txt" | LC_ALL=C sort > "$src_names"
    awk -F'|' '{ print $1 }' "$RUN_DIR/ext_tgt_clean_${verify_idx}.txt" | LC_ALL=C sort > "$tgt_names"
    if ! cmp -s "$src_names" "$tgt_names"; then
        diff -u "$src_names" "$tgt_names" >&2 || true
        die "extension list mismatch for database '$src_db' -> '$tgt_db'"
    fi
    while IFS='|' read -r extname extver; do
        [ -n "$extname" ] || continue
        tgt_ver=$(awk -F'|' -v e="$extname" '$1 == e { print $2; exit }' "$RUN_DIR/ext_tgt_clean_${verify_idx}.txt")
        if [ -z "$tgt_ver" ]; then
            die "extension '$extname' missing in target database '$tgt_db'"
        fi
        if [ "$extver" != "$tgt_ver" ]; then
            if defver=$(control_default_version "$extname"); then
                if [ "$tgt_ver" = "$defver" ]; then
                    EXT_UPGRADED=$((EXT_UPGRADED + 1))
                    info "extension '$extname' version changed $extver -> $tgt_ver in database '$tgt_db' (target default_version; verify application compatibility)"
                else
                    die "extension version mismatch in database '$tgt_db': '$extname' source=$extver target=$tgt_ver target_default=$defver"
                fi
            else
                die "extension version mismatch in database '$tgt_db': '$extname' source=$extver target=$tgt_ver (no target control file found to verify default_version; pass --extension-dir/--share-dir)"
            fi
        fi
    done < "$RUN_DIR/ext_src_clean_${verify_idx}.txt"

    # Explicit --table / --expect-rows / --expect-checksum checks on target.
    t=0
    while [ "$t" -lt "$TABLE_COUNT" ]; do
        table=${TABLES[$t]}
        qt=$(quote_table_sql "$table")
        if ! count_out=$(target_psql "$tgt_db" -c "SELECT count(*) FROM $qt" 2>&1); then
            die "table verification failed: cannot query table '$table' in database '$tgt_db': $(first_line "$count_out")"
        fi
        count_out=$(printf '%s' "$count_out" | tr -d '[:space:]')
        case "$count_out" in
            ''|*[!0-9]*) die "unexpected row count output for table '$table': '$count_out'" ;;
        esac
        if expected_rows=$(find_expect_rows "$table"); then
            if [ "$count_out" != "$expected_rows" ]; then
                die "row count mismatch for table '$table' in database '$tgt_db': expected $expected_rows, restored $count_out"
            fi
            info "table $table ($tgt_db): rows=$count_out (expected OK)"
        fi
        if expected_checksum=$(find_expect_checksum "$table"); then
            checksum_sql="SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), '')) FROM $qt AS t"
            if ! checksum_out=$(target_psql "$tgt_db" -c "$checksum_sql" 2>&1); then
                die "checksum verification failed: cannot query table '$table' in database '$tgt_db': $(first_line "$checksum_out")"
            fi
            checksum_out=$(printf '%s' "$checksum_out" | tr -d '[:space:]' | tr 'A-F' 'a-f')
            if [ "$checksum_out" != "$expected_checksum" ]; then
                die "checksum mismatch for table '$table' in database '$tgt_db': expected $expected_checksum, restored $checksum_out"
            fi
            info "table $table ($tgt_db): checksum=$checksum_out (expected OK)"
        fi
        t=$((t + 1))
    done

    # Explicit --verify-sql assertions on target.
    v=0
    while [ "$v" -lt "$VERIFY_SQL_COUNT" ]; do
        sql=${VERIFY_SQLS[$v]}
        if ! sql_out=$(target_psql "$tgt_db" -c "$sql" 2>&1); then
            die "--verify-sql #$((v + 1)) failed to execute on database '$tgt_db': $(first_line "$sql_out")"
        fi
        sql_trim=$(printf '%s' "$sql_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        case "$sql_trim" in
            t|true|1|ok|yes|y)
                TOTAL_VERIFY_SQL=$((TOTAL_VERIFY_SQL + 1))
                ;;
            *)
                die "--verify-sql #$((v + 1)) returned non-truthy value '$sql_trim' on database '$tgt_db'"
                ;;
        esac
        v=$((v + 1))
    done

    if [ "$METADATA" -eq 1 ]; then
        verify_db_metadata "$src_db" "$tgt_db"
    fi
    info "verified database '$src_db' -> '$tgt_db': tables=$db_tables checksums=$db_checksums checksum_skipped=$db_skipped columnar=$(printf '%s\n' "$src_col" | awk 'NF { n++ } END { print n + 0 }') metadata=$METADATA"
    verify_idx=$((verify_idx + 1))
done

if [ "$GLOBALS_RESTORED" -eq 1 ]; then
    if ! src_roles=$(source_psql postgres -c "$ROLES_SQL" 2>&1); then
        die "failed to list source roles for verification: $(first_line "$src_roles")"
    fi
    if ! tgt_roles=$(target_psql postgres -c "$ROLES_SQL" 2>&1); then
        die "failed to list target roles for verification: $(first_line "$tgt_roles")"
    fi
    if [ "$src_roles" != "$tgt_roles" ]; then
        show_list_diff "role list/attributes/settings" "$src_roles" "$tgt_roles"
        die "restored globals role list mismatch between source and pgrust target"
    fi
    info "verified globals/roles: source and target role names/attributes/settings match"
fi

info "verification OK: databases=$RESTORE_COUNT tables=$TOTAL_TABLES checksums=$TOTAL_CHECKSUMS checksum_skipped=$CHECKSUM_SKIPPED extensions_upgraded=$EXT_UPGRADED verify_sql=$TOTAL_VERIFY_SQL globals=$GLOBALS_RESTORED metadata=$METADATA"

# --- Stop temporary server and print manual cutover instructions ------------

info "stopping temporary new pgrust server"
stop_target_server
if [ -f "$RUN_DIR/postgres.log" ] && [ -s "$RUN_DIR/postgres.log" ]; then
    log_problems=$(grep -E '(^|[[:space:]])(ERROR|FATAL|PANIC):' "$RUN_DIR/postgres.log" 2>/dev/null \
        | grep -vE 'FATAL:[[:space:]]+terminating connection due to administrator command' || true)
    if [ -n "$log_problems" ]; then
        warn "temporary server log contains ERROR/FATAL/PANIC lines; inspect $RUN_DIR/postgres.log (use --keep to preserve logs):"
        printf '%s\n' "$log_problems" | tail -n 10 >&2 || true
    fi
fi

if [ "$GLOBALS" -eq 0 ]; then
    warn "roles/globals were NOT migrated (no --globals); dump/recreate roles with official PG18 pg_dumpall --globals-only separately"
fi
if [ "$METADATA" -eq 0 ]; then
    warn "not migrated by per-database dumps: database-level owners/ACLs/comments/settings and object owners/privileges (default --no-owner --no-privileges); pass --globals --metadata to migrate them. User tablespaces, replication slots/subscriptions and cross-database snapshot consistency always remain manual. Install production postgresql.conf/pg_hba.conf before cutover."
else
    warn "not migrated by per-database dumps: user tablespaces, replication slots/subscriptions and cross-database snapshot consistency; recreate those manually. Install production postgresql.conf/pg_hba.conf before cutover."
fi

printf '\n'
info "LOGICAL_UPGRADE_OK new_datadir=$NEW_DATADIR_CANON new_port=$NEW_PORT dump_dir=$DUMP_DIR_CANON databases=$RESTORE_COUNT tables=$TOTAL_TABLES checksums=$TOTAL_CHECKSUMS checksum_skipped=$CHECKSUM_SKIPPED extensions_upgraded=$EXT_UPGRADED verify_sql=$TOTAL_VERIFY_SQL globals=$GLOBALS_RESTORED metadata=$METADATA"
info "switchover was NOT performed; the source data directory and any old binaries were not modified."
printf '%s: next manual steps (cutover):\n' "$SCRIPT_NAME"
printf '  1. Freeze writes on the source and stop old clients/jobs; if writes occurred after the dump snapshot,\n'
printf '     take a final dump and re-run this script into a fresh --new-datadir (or accept the measured RPO).\n'
printf '  2. Stop the old server gracefully (SIGINT/SIGTERM or service manager). Preserve the old data directory\n'
printf '     and old binary/share tree; never delete or overwrite them during the rollback window.\n'
printf '  3. Install production postgresql.conf and pg_hba.conf in %s\n' "$NEW_DATADIR_CANON"
printf '     (the temporary trust auth used on the private socket was only for verification).\n'
printf '  4. Start the new pgrust binary on %s with production port/listen/socket settings\n' "$NEW_DATADIR_CANON"
printf '     (RUST_MIN_STACK=33554432, stack limit 65520 KiB, io_method=sync, max_stack_depth=60000).\n'
printf '  5. Run application smoke checks, redirect clients/DNS/service config, monitor logs, and take a fresh backup.\n'
printf '  6. Keep old data dir, old binaries, dumps (%s), and verification output until the rollback window closes.\n' "$DUMP_DIR_CANON"
printf 'Rollback before cutover: old server/data dir remain untouched; simply keep serving from the old binary/dir.\n'
printf 'Rollback after cutover: stop new server, restore old service config to old data dir/old binary, verify, and\n'
printf 'redirect clients; if old data dir was modified, restore the pre-upgrade backup per docs/runbooks/upgrade.md.\n'
