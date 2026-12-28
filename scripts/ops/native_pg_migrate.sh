#!/usr/bin/env bash
# Safe logical migration from pgrust v0.4 (PostgreSQL 18 compatible) to a
# native PostgreSQL 18 target using official PostgreSQL 18 tools.
#
# Dumps source databases in custom format with SHA-256 checksums using
# official PG18 pg_dump, initializes a brand-new native PG18 data directory on
# a private Unix socket/new port, restores, verifies data/objects, then stops
# the temporary target and prints manual cutover instructions.
#
# Safety:
#   - Never touches the source data directory or deletes --new-datadir.
#   - Requires --new-datadir and refuses a non-empty directory/symlink.
#   - Fails closed before any dump/target write when the source has
#     pgrcolumnar tables (unless --convert-columnar-to-heap is given), when a
#     source extension is unavailable on the native target, or when a source
#     database is not UTF8/PostgreSQL 18 compatible.
#   - --convert-columnar-to-heap explicitly rewrites the generated plain SQL
#     restore script to create ordinary native heap tables; pgrcolumnar data
#     is never silently dropped. Unsupported columnar reloptions/partitioned
#     columnar tables are refused.
#   - Switchover is always manual; never changes services/DNS.
#   - Cleans up only its own run directory (logs/socket), unless --keep, and
#     its own partial dump temp files.
#   - Never prints passwords or globals SQL contents.
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
DEFAULT_NEW_PORT=55435
DEFAULT_SUPERUSER=postgres
STARTUP_TIMEOUT=60
STOP_TIMEOUT=90

NEW_PG_BIN=${NEW_PG_BIN:-}
EXTENSION_DIR=${NATIVE_MIGRATE_EXTENSION_DIR:-}
EXTENSION_DIR_EXPLICIT=0
if [ -n "$EXTENSION_DIR" ]; then
    EXTENSION_DIR_EXPLICIT=1
fi
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
PASSWORD_FILE=""
ALL_DATABASES=0
SOURCE_DATADIR=""
NEW_DATADIR=""
DUMP_DIR=${NATIVE_MIGRATE_DUMP_DIR:-}
NEW_PORT=$DEFAULT_NEW_PORT
SUPERUSER=$DEFAULT_SUPERUSER
COMPRESS=${NATIVE_MIGRATE_COMPRESS:-}
CHECKSUM_ROW_LIMIT=0
NO_CHECKSUMS=0
GLOBALS=0
METADATA=0
UPDATE_EXTENSIONS=0
PRE_DUMP_CHECK=0
REQUIRE_QUIESCED=0
TEST_ROLE_LOGIN_USERS=()
TEST_ROLE_LOGIN_FILES=()
TEST_ROLE_LOGIN_COUNT=0
ROLE_LOGINS_TESTED=0
EXT_UPDATE_RAN=0
EXT_DEFAULT_MISMATCH=""
EXT_DEFAULT_MISMATCH_COUNT=0
PRE_DUMP_SNAPSHOT_KEYS=""
PRE_DUMP_WARN_MISMATCH=0
QUIESCED_VIOLATIONS=""
CONVERT_COLUMNAR=0
SLOT_MODE=refuse
SUBSCRIPTION_MODE=refuse
REPLICATION_PLAN=""
REPLICATION_PLAN_CANON=""
TABLESPACE_MAP_OLD=()
TABLESPACE_MAP_NEW=()
TABLESPACE_MAP_COUNT=0
TABLESPACE_DIR_NEW=()
TABLESPACE_DIR_PATH=()
TABLESPACE_DIR_COUNT=0
SRC_TS_NAME=()
SRC_TS_TOKEN=()
SRC_TS_OWNER=()
SRC_TS_OWNER_TOKEN=()
SRC_TS_COUNT=0
TS_DIR_CANON=()
TS_DIR_EXISTS=()
SRC_DATA_DIR_CANON=""
SLOTS_PRESENT=0
SLOTS_COUNT=0
SLOTS_META=""
SUBS_PRESENT=0
SUBS_COUNT=0
SUBS_MANIFEST_LINES=""
DRY_RUN=0
KEEP=0

DBS=()
DB_COUNT=0
DB_HAS_COLUMNAR=()
COLUMNAR_TABLES_LIST=""
COLUMNAR_TABLE_COUNT=0
CONVERSION_PROBLEMS=""
UNSUPPORTED_EXT_LIST=""
EXT_TOTAL=0
EXT_PREFLIGHT_OK=0
EXT_PREFLIGHT_MISSING=0
EXT_PREFLIGHT_ALLOWED_MISSING=0
EXT_PREFLIGHT_MODE=1
ALLOW_MISSING_EXT_NAMES=()
ALLOW_MISSING_EXT_COUNT=0

SRC_CONN_ARGS=()
PG_DUMP_BIN=""
PG_RESTORE_BIN=""
PSQL_BIN=""
PG_DUMPALL_BIN=""
POSTGRES_BIN=""
INITDB_BIN=""
TARGET_POSTGRES_VERSION=""
TARGET_INITDB_VERSION=""
TARGET_EXTENSION_DIR=""
FOUND_EXTENSION_DIR=0

NEW_DATADIR_CANON=""
OLD_DATADIR_GUARD=""
DUMP_DIR_CANON=""
RUN_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
SERVER_PID=""
PARTIAL_FILE=""
PLAN_PARTIAL=""
RESTORE_SRC_DBS=()
RESTORE_TGT_DBS=()
RESTORE_DUMPS=()
RESTORE_CONVERT=()
RESTORE_COUNT=0
GLOBALS_DUMP=""
GLOBALS_SHA=""
GLOBALS_RESTORED=0
TOTAL_TABLES=0
TOTAL_CHECKSUMS=0
CHECKSUM_SKIPPED=0
TOTAL_VIEWS=0
TOTAL_SEQUENCES=0
TOTAL_INDEXES=0
TOTAL_CONSTRAINTS=0
TOTAL_LOS=0
COLUMNAR_CONVERTED_TOTAL=0
EXT_UPGRADED=0

SOURCE_VERSION_NUM=""
SOURCE_VERSION=""
SOURCE_VERSION_BANNER=""
SOURCE_FLAVOR=""

usage() {
    cat <<'EOF'
Usage: native_pg_migrate.sh --new-datadir DIR --dump-dir DIR \
           --new-pg-bin DIR --db DB [options]

Safe logical migration from pgrust v0.4 (PostgreSQL 18 compatible) to a
native PostgreSQL 18 target using official PostgreSQL 18 pg_dump/pg_restore/
psql/initdb/postgres. Source databases are dumped in custom format with
SHA-256 checksums; a brand-new native PostgreSQL 18 data directory is
initialized, started on a private Unix socket and --new-port, restored, and
verified. The temporary native server is then stopped. Switchover is never
performed by this script.

Required:
  --new-datadir DIR         Brand-new native PostgreSQL 18 target data
                            directory. Must not exist or must be an empty
                            directory; non-empty directories and symlinks are
                            refused. Never deleted, even on failure.
  --dump-dir DIR            Directory for custom-format dumps + .sha256/.meta
                            files (or NATIVE_MIGRATE_DUMP_DIR). Created if
                            missing. Existing dumps are never overwritten.
  --new-pg-bin DIR          Official PostgreSQL 18 bin directory containing
                            postgres, initdb, pg_dump, pg_restore and psql
                            (or NEW_PG_BIN). Must be official PostgreSQL 18,
                            not pgrust. pg_dumpall is also required with
                            --globals.
  --db DB                   Source database to dump (repeatable), or
                            PGDATABASE. Or use --all-databases.

Source connection (libpq defaults apply when omitted):
  --host HOST               Source host or Unix socket directory (or PGHOST).
  --port PORT               Source port (or PGPORT).
  --user USER               Source user (or PGUSER).
  --all-databases           Dump/restore every connectable non-template
                            database (requires connecting to source database
                            postgres). Mutually exclusive with --db/PGDATABASE.
  --password-file FILE      Read password from first line of FILE into
                            PGPASSWORD for source child processes; never
                            printed. Target connections use trust auth on a
                            private socket and do not receive the password.
  TLS/SCRAM source          Use libpq env (PGSSLMODE=verify-full,
                            PGSSLROOTCERT=CA, PGPASSFILE mode 0600, PGUSER,
                            PGHOST/PGPORT). Source psql/pg_dump/pg_dumpall
                            inherit these; no sslmode downgrade and no
                            credentials in argv/logs/dumps. Source connects
                            over TCP TLS for a TCP --host; a Unix --host uses
                            the local socket. The temporary target still uses
                            temporary trust auth on a private 0700 Unix socket
                            only (no target TLS); the target server process is
                            started with PGPASSWORD/PGPASSFILE unset.
  --source-datadir DIR      Optional old/source data directory safety guard
                            (also checks PGDATA if set and the connected
                            source server's data_directory); refuses if
                            --new-datadir equals/overlaps it. Not modified.

Target cluster / output:
  --new-port PORT           Temporary native target port (default 55435; must
                            differ from source port and must not be 5432). The
                            new server listens on a private Unix socket only.
  --superuser NAME          Superuser name for the new cluster (default
                            postgres). Target uses temporary trust auth on the
                            private socket; install production
                            pg_hba.conf/postgresql.conf before cutover.
  --globals                 Dump roles/globals with official PG18
                            pg_dumpall --globals-only into --dump-dir and
                            restore them into the native target before any
                            database restore (skips only the target bootstrap
                            superuser's CREATE/ALTER ROLE ... WITH statements;
                            other roles, role settings/comments and memberships
                            are restored and verified). Globals SQL contains
                            role password hashes: it is written mode 0600 and
                            never printed/logged; treat it as a secret. Without
                            --globals roles/globals are NOT migrated and a
                            warning is printed.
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
  --test-role-login USER:PASSFILE
                            Repeatable. After --globals restore, verify this
                            non-bootstrap-superuser role has the same password
                            hash (pg_authid.rolpassword, never printed) on
                            source and target, then log in live via psql with
                            PGPASSWORD taken from the first line of PASSFILE
                            (env only, never argv/logged), prove a wrong
                            password is rejected under a temporary
                            scram-sha-256 pg_hba rule, and restore the original
                            target pg_hba.conf. Requires --globals; PASSFILE
                            must be a readable regular file with a non-empty
                            first line. Duplicate users and the bootstrap
                            superuser are refused.
  --extension-preflight     Explicitly enable target extension compatibility
                            preflight (default: enabled; fails closed before
                            any dump/target write when a source extension is
                            not bundled in the target share/extension
                            controls; --dry-run performs the same check).
  --allow-missing-extension NAME
                            Repeatable UNSAFE override for extension preflight:
                            permit source extension NAME to be absent from the
                            target, with a warning. Objects/functions from that
                            extension will fail after restore; use only for a
                            deliberate manual export/remediation. Never
                            silences version/default_version mismatch checks.
  --update-extensions       After restore, for each restored extension whose
                            installed version differs from the target control
                            default_version, run ALTER EXTENSION <name> UPDATE
                            (deterministic name order, fail-closed on error)
                            and re-check the version. Extensions already at
                            the target default (the usual pg_restore result)
                            are reported and skipped. Preflight always warns
                            when a source extension version differs from the
                            target default_version.
  --pre-dump-check          Before dumping, record per-database
                            pg_current_xact_id, snapshot xmin, other
                            client backends with open transactions and active
                            backends, and warn when recorded xids differ
                            across databases. Sequential per-database
                            recording only: NOT an atomic cross-database
                            snapshot guarantee.
  --require-quiesced        Implies --pre-dump-check and fails closed before
                            any dump/target write when another client backend
                            has an open transaction or is active on any source
                            database. Freeze writes/stop clients first; this
                            proves quiescence at check time, not during dumps.
  --convert-columnar-to-heap
                            Explicitly allow source pgrcolumnar tables to be
                            migrated as ordinary native heap tables. The
                            generated plain SQL restore script is rewritten to
                            drop CREATE ACCESS METHOD pgrcolumnar and restore
                            tables with the heap access method. Columnar
                            tables with storage parameters (reloptions) or
                            partitioned columnar tables are refused; use a
                            manual export for those. Without this option any
                            pgrcolumnar table fails closed before dump/target
                            creation with the table list and remediation.
  --extension-dir DIR       Native target extension *.control directory (or
                            NATIVE_MIGRATE_EXTENSION_DIR). Default: derived
                            from --new-pg-bin/pg_config --sharedir or common
                            prefix/share/postgresql/18/extension layouts.
  --tablespace-map OLD=NEW  Repeatable. Explicitly map a source non-default
                            tablespace (pg_tablespace.oid >= 16384) to a NEW
                            target tablespace name; every source non-default
                            tablespace must be mapped exactly once with a unique
                            target name (duplicates/unknown/conflicting maps
                            are refused). Requires --tablespace-dir NEW=DIR for
                            each target. Without any --tablespace-map, source
                            non-default tablespaces remain refused before any
                            dump/target write. With mappings, source DDL is
                            rewritten to target tablespace names, target
                            tablespaces are created on the fresh target and
                            relation/index/partition/database placement and
                            tablespace owners are verified.
  --tablespace-dir NEW=DIR  Repeatable. Absolute canonical directory for
                            creating target tablespace NEW on the fresh target
                            cluster. DIR must not contain symlink components,
                            must be owned by the current user, must have no
                            group/other write permission (owner rwx required),
                            and must be empty or not yet exist (script creates
                            it mode 0700); non-empty/unsafe dirs and overlaps
                            with source/target data directories are refused
                            before dump/target writes. With --globals the
                            globals dump uses pg_dumpall --roles-only and
                            target tablespaces are created by this script (source
                            tablespace paths are never reused).
  --slot-mode refuse|manifest
                            Handling for source replication slots (default
                            refuse: fail closed before writes with names and
                            remediation). manifest records full non-secret slot
                            metadata (name, type, database, plugin, temporary,
                            active, restart_lsn, confirmed_flush_lsn) into
                            --replication-plan (mode 0600) and proceeds; slots
                            are NOT copied to the target and must be recreated
                            manually after cutover (LSN state resets; active
                            slots/subscribers must stop and resync).
  --subscription-mode refuse|manifest
                            Handling for source subscriptions (default refuse).
                            manifest records subscription name/database/owner/
                            enabled/active/slotname/publications/binary/stream
                            into --replication-plan with conninfo REDACTED
                            (never stored/logged); subscriptions are NOT copied
                            to the target and must be recreated manually with
                            credentials from a secure source after cutover.
  --replication-plan FILE   Required when either manifest mode is selected;
                            must be a new (never overwritten), non-symlink file
                            whose parent exists (or is --dump-dir, created with
                            the dump). Written atomically mode 0600; contains no
                            passwords/conninfo. Not created during --dry-run.
  --compress SPEC           Passed to pg_dump --compress (e.g. gzip:6, zstd:3).
  --checksum-row-limit N    Skip table checksums above N rows (default 0 = all
                            tables). Row counts are always verified.
  --no-checksums            Skip automatic table checksum comparison (row
                            counts/table lists/objects/extensions still run).
  --startup-timeout SEC     Target readiness timeout (default 60).
  --stop-timeout SEC        Graceful target stop timeout (default 90).
  --keep                    Keep the temporary run directory/logs/socket after
                            exit for inspection (new datadir and dumps always
                            preserved).
  --dry-run, --check        Validate arguments, official target tools, target
                            safety, source connection/version/encoding,
                            columnar/extensions policy; no dump, initdb, or
                            server start. No files are created.
  -h, --help                Show this help.

Verification performed after restore:
  - target database encoding UTF8; target has no pgrcolumnar tables or
    pgrcolumnar access method (converted tables must use native heap);
  - table lists, source vs target row counts, deterministic MD5 table
    checksums (unless disabled/limited), view lists + view row counts,
    sequence lists + last_value/is_called, index and constraint (PK/unique/FK/
    check/exclusion) lists, extension names/versions, large-object content
    hashes, restored globals role list/attributes/settings when --globals is
    used, and (with --metadata) database owner/ACL/comment/settings plus
    schema/table/view/sequence/function owners, privileges, comments and
    publications.

Prerequisites and gaps (read before production use):
  - Target must be official native PostgreSQL 18; pgrust binaries are refused
    as --new-pg-bin. No native pg_upgrade is used or supported.
  - Source must be PostgreSQL 18 compatible and all migrated databases must be
    UTF8 (pgrust v0.4 accepts UTF8 only); non-UTF8/other-major sources are
    refused before any dump/target creation.
  - Native PostgreSQL 18 has no pgrust pgrcolumnar access method. pgrcolumnar
    tables are refused by default; --convert-columnar-to-heap explicitly
    converts them to heap tables (data is never silently dropped). Conversion
    uses the official pg_dump archive rendered to plain SQL with pgrcolumnar
    access-method DDL removed; review application semantics and table/index
    availability after conversion.
  - Extensions must be bundled/available on the native target control/share
    directory (for example pgcrypto, hstore, uuid-ossp from the official
    image/contrib); unsupported extensions fail closed before dump/target
    creation (no C extension ABI/loading is assumed). See
    docs/production/extension-support-boundary.md. Version
    differences are allowed only when the target version equals the target
    extension control default_version (reported as an extension upgrade).
  - Non-default source tablespaces (pg_tablespace.oid >= 16384), replication
    slots (pg_replication_slots) and subscriptions (pg_subscription) are
    detected before any dump/target creation. By default they are refused with
    remediation (never silently dropped). Tablespaces can be explicitly mapped
    with --tablespace-map/--tablespace-dir; slots/subscriptions can be recorded
    into a mode-0600 non-secret manual recreate plan with
    --slot-mode/--subscription-mode manifest + --replication-plan (they are
    never auto-copied; slot LSN state resets and subscribers must resync).
    Publications are included by pg_dump and verified with --metadata.
    Cross-database snapshot consistency is not provided (per-database dumps use
    separate snapshots); --pre-dump-check records per-database
    current_xid/oldest xmin/open-transaction counts and warns on differing
    xids (sequential recording only, not atomicity), and --require-quiesced
    fails closed when other client transactions are open at check time;
    freeze writes/final dump or take a maintenance window regardless.
  - Default restore runs with --no-owner --no-privileges --no-tablespaces;
    database-level owners/ACLs/comments/settings are NOT migrated unless
    --metadata (requires --globals) is passed. Without --metadata roles/globals
    require --globals or separate pg_dumpall handling. With explicit tablespace
    mappings restore uses plain-SQL tablespace rewrite (never --no-tablespaces)
    and verifies placement/owners; slots/subscriptions are never auto-copied
    (only optional manual-recreate plan via manifest modes). Cross-database
    snapshot consistency remains manual.
  - The temporary target uses trust auth on a private Unix socket and is
    stopped before exit. It does NOT switch over traffic, install production
    config, stop the old server, or delete old data. New data directory and
    dumps are preserved on failure for inspection (initdb uses -n).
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

is_valid_db_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
    [[ "$1" =~ $re ]]
}

add_test_role_login() {
    local spec=$1 user file i=0
    case "$spec" in
        *:* ) ;;
        *) usage_error "--test-role-login expects USER:PASSFILE: '$spec'" ;;
    esac
    user=${spec%%:*}
    file=${spec#*:}
    if ! is_valid_db_name "$user"; then
        usage_error "invalid --test-role-login user '$user' (expected simple identifier)"
    fi
    if [ -z "$file" ]; then
        usage_error "--test-role-login passfile must not be empty: '$spec'"
    fi
    i=0
    while [ "$i" -lt "$TEST_ROLE_LOGIN_COUNT" ]; do
        if [ "${TEST_ROLE_LOGIN_USERS[$i]}" = "$user" ]; then
            usage_error "duplicate --test-role-login user '$user'"
        fi
        i=$((i + 1))
    done
    TEST_ROLE_LOGIN_USERS[TEST_ROLE_LOGIN_COUNT]=$user
    TEST_ROLE_LOGIN_FILES[TEST_ROLE_LOGIN_COUNT]=$file
    TEST_ROLE_LOGIN_COUNT=$((TEST_ROLE_LOGIN_COUNT + 1))
}

add_allow_missing_extension() {
    local name=$1 i=0
    local re='^[A-Za-z0-9_][A-Za-z0-9_-]*$'
    if ! [[ "$name" =~ $re ]]; then
        usage_error "invalid --allow-missing-extension name '$name' (expected extension identifier)"
    fi
    while [ "$i" -lt "$ALLOW_MISSING_EXT_COUNT" ]; do
        if [ "${ALLOW_MISSING_EXT_NAMES[$i]}" = "$name" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    ALLOW_MISSING_EXT_NAMES[ALLOW_MISSING_EXT_COUNT]=$name
    ALLOW_MISSING_EXT_COUNT=$((ALLOW_MISSING_EXT_COUNT + 1))
}

extension_missing_allowed() {
    local name=$1 i=0
    while [ "$i" -lt "$ALLOW_MISSING_EXT_COUNT" ]; do
        if [ "${ALLOW_MISSING_EXT_NAMES[$i]}" = "$name" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

is_valid_ext_metadata_name() {
    local re='^[A-Za-z0-9_][A-Za-z0-9_-]*$'
    [[ "$1" =~ $re ]]
}

is_valid_ext_version() {
    local re='^[A-Za-z0-9._+~-]+$'
    [[ "$1" =~ $re ]]
}

is_safe_source_db_name() {
    local re='^[A-Za-z0-9_][A-Za-z0-9_.-]*$'
    [[ "$1" =~ $re ]]
}

is_valid_table_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$'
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


is_valid_tablespace_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
    [[ "$1" =~ $re ]] || return 1
    [ "$1" != "pg_default" ] && [ "$1" != "pg_global" ]
}

add_tablespace_map() {
    local spec=$1 old new i=0
    case "$spec" in
        *=*) ;;
        *) usage_error "--tablespace-map expects OLD=NEW: '$spec'" ;;
    esac
    old=${spec%%=*}
    new=${spec#*=}
    case "$new" in
        *=*) usage_error "--tablespace-map expects exactly one '=' (OLD=NEW): '$spec'" ;;
    esac
    if ! is_valid_tablespace_name "$old"; then
        usage_error "invalid --tablespace-map source tablespace name '$old' (expected simple identifier, not pg_default/pg_global)"
    fi
    if ! is_valid_tablespace_name "$new"; then
        usage_error "invalid --tablespace-map target tablespace name '$new' (expected simple identifier, not pg_default/pg_global)"
    fi
    i=0
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        if [ "${TABLESPACE_MAP_OLD[$i]}" = "$old" ]; then
            usage_error "duplicate --tablespace-map source tablespace '$old' (conflicting/ambiguous mapping)"
        fi
        if [ "${TABLESPACE_MAP_NEW[$i]}" = "$new" ]; then
            usage_error "duplicate --tablespace-map target tablespace '$new' (conflicting/ambiguous mapping)"
        fi
        i=$((i + 1))
    done
    TABLESPACE_MAP_OLD[TABLESPACE_MAP_COUNT]=$old
    TABLESPACE_MAP_NEW[TABLESPACE_MAP_COUNT]=$new
    TABLESPACE_MAP_COUNT=$((TABLESPACE_MAP_COUNT + 1))
}

add_tablespace_dir() {
    local spec=$1 new dir i=0
    case "$spec" in
        *=*) ;;
        *) usage_error "--tablespace-dir expects NEW=ABSOLUTE_DIR: '$spec'" ;;
    esac
    new=${spec%%=*}
    dir=${spec#*=}
    if ! is_valid_tablespace_name "$new"; then
        usage_error "invalid --tablespace-dir target tablespace name '$new' (expected simple identifier, not pg_default/pg_global)"
    fi
    if [ -z "$dir" ]; then
        usage_error "--tablespace-dir target directory must not be empty: '$spec'"
    fi
    case "$dir" in
        /*) ;;
        *) usage_error "--tablespace-dir path must be an absolute path: '$dir'" ;;
    esac
    i=0
    while [ "$i" -lt "$TABLESPACE_DIR_COUNT" ]; do
        if [ "${TABLESPACE_DIR_NEW[$i]}" = "$new" ]; then
            usage_error "duplicate --tablespace-dir for target tablespace '$new'"
        fi
        if [ "${TABLESPACE_DIR_PATH[$i]}" = "$dir" ]; then
            usage_error "duplicate --tablespace-dir path '$dir'"
        fi
        i=$((i + 1))
    done
    TABLESPACE_DIR_NEW[TABLESPACE_DIR_COUNT]=$new
    TABLESPACE_DIR_PATH[TABLESPACE_DIR_COUNT]=$dir
    TABLESPACE_DIR_COUNT=$((TABLESPACE_DIR_COUNT + 1))
}

has_symlink_component() {
    local p=$1 rest prefix="" part
    case "$p" in
        /*) ;;
        *) return 1 ;;
    esac
    rest=${p#/}
    while [ -n "$rest" ]; do
        part=${rest%%/*}
        if [ "$part" = "$rest" ]; then
            rest=""
        else
            rest=${rest#*/}
        fi
        [ -n "$part" ] || continue
        prefix="$prefix/$part"
        if [ -L "$prefix" ]; then
            return 0
        fi
    done
    return 1
}

path_mode() {
    local p=$1
    stat -c '%a' "$p" 2>/dev/null || stat -f '%Lp' "$p" 2>/dev/null
}

paths_overlap() {
    local a=${1%/} b=${2%/}
    [ -n "$a" ] && [ -n "$b" ] || return 1
    case "$a/" in
        "$b/"*) return 0 ;;
    esac
    case "$b/" in
        "$a/"*) return 0 ;;
    esac
    return 1
}

map_tablespace_name() {
    local name=$1 i=0
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        if [ "${TABLESPACE_MAP_OLD[$i]}" = "$name" ]; then
            printf '%s\n' "${TABLESPACE_MAP_NEW[$i]}"
            return 0
        fi
        i=$((i + 1))
    done
    printf '%s\n' "$name"
    return 0
}

find_tablespace_dir_index() {
    local new=$1 i=0
    while [ "$i" -lt "$TABLESPACE_DIR_COUNT" ]; do
        if [ "${TABLESPACE_DIR_NEW[$i]}" = "$new" ]; then
            printf '%s\n' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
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
    DB_HAS_COLUMNAR[DB_COUNT]=0
    DB_COUNT=$((DB_COUNT + 1))
}

# --- Argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --new-pg-bin|--pg-bin)
            need_value "$1" "$#"
            NEW_PG_BIN=$2
            shift 2
            ;;
        --new-pg-bin=*|--pg-bin=*)
            NEW_PG_BIN=${1#*=}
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
        --test-role-login)
            need_value "$1" "$#"
            add_test_role_login "$2"
            shift 2
            ;;
        --test-role-login=*)
            add_test_role_login "${1#*=}"
            shift
            ;;
        --extension-preflight)
            EXT_PREFLIGHT_MODE=1
            shift
            ;;
        --allow-missing-extension)
            need_value "$1" "$#"
            add_allow_missing_extension "$2"
            shift 2
            ;;
        --allow-missing-extension=*)
            add_allow_missing_extension "${1#*=}"
            shift
            ;;
        --update-extensions)
            UPDATE_EXTENSIONS=1
            shift
            ;;
        --pre-dump-check)
            PRE_DUMP_CHECK=1
            shift
            ;;
        --require-quiesced)
            REQUIRE_QUIESCED=1
            PRE_DUMP_CHECK=1
            shift
            ;;
        --tablespace-map)
            need_value "$1" "$#"
            add_tablespace_map "$2"
            shift 2
            ;;
        --tablespace-map=*)
            add_tablespace_map "${1#*=}"
            shift
            ;;
        --tablespace-dir)
            need_value "$1" "$#"
            add_tablespace_dir "$2"
            shift 2
            ;;
        --tablespace-dir=*)
            add_tablespace_dir "${1#*=}"
            shift
            ;;
        --slot-mode)
            need_value "$1" "$#"
            SLOT_MODE=$2
            shift 2
            ;;
        --slot-mode=*)
            SLOT_MODE=${1#*=}
            shift
            ;;
        --subscription-mode)
            need_value "$1" "$#"
            SUBSCRIPTION_MODE=$2
            shift 2
            ;;
        --subscription-mode=*)
            SUBSCRIPTION_MODE=${1#*=}
            shift
            ;;
        --replication-plan)
            need_value "$1" "$#"
            REPLICATION_PLAN=$2
            shift 2
            ;;
        --replication-plan=*)
            REPLICATION_PLAN=${1#*=}
            shift
            ;;
        --convert-columnar-to-heap)
            CONVERT_COLUMNAR=1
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
[ -n "$DUMP_DIR" ] || usage_error "missing --dump-dir DIR (or NATIVE_MIGRATE_DUMP_DIR)"
[ -n "$NEW_PG_BIN" ] || usage_error "missing --new-pg-bin DIR (or NEW_PG_BIN)"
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
if [ "$TEST_ROLE_LOGIN_COUNT" -gt 0 ] && [ "$GLOBALS" -eq 0 ]; then
    usage_error "--test-role-login requires --globals (roles/password hashes must be restored before login verification)"
fi
if [ "$REQUIRE_QUIESCED" -eq 1 ]; then
    PRE_DUMP_CHECK=1
fi
if [ "$TEST_ROLE_LOGIN_COUNT" -gt 0 ]; then
    i=0
    while [ "$i" -lt "$TEST_ROLE_LOGIN_COUNT" ]; do
        if [ "${TEST_ROLE_LOGIN_USERS[$i]}" = "$SUPERUSER" ]; then
            usage_error "--test-role-login user '${TEST_ROLE_LOGIN_USERS[$i]}' is the bootstrap superuser; its CREATE/ALTER ROLE password is skipped during globals restore, so password login for it cannot be verified this way"
        fi
        tfile=${TEST_ROLE_LOGIN_FILES[$i]}
        [ -f "$tfile" ] || die "--test-role-login passfile is not a regular file: $tfile"
        [ -r "$tfile" ] || die "--test-role-login passfile is not readable: $tfile"
        IFS= read -r tpass_first < "$tfile" || true
        if [ -z "${tpass_first:-}" ]; then
            die "--test-role-login passfile first line is empty: $tfile"
        fi
        unset tpass_first
        i=$((i + 1))
    done
fi
case "$SLOT_MODE" in
    refuse|manifest) ;;
    *) usage_error "--slot-mode must be refuse or manifest (got '$SLOT_MODE')" ;;
esac
case "$SUBSCRIPTION_MODE" in
    refuse|manifest) ;;
    *) usage_error "--subscription-mode must be refuse or manifest (got '$SUBSCRIPTION_MODE')" ;;
esac
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    [ -n "$REPLICATION_PLAN" ] || usage_error "--slot-mode manifest/--subscription-mode manifest requires --replication-plan FILE"
else
    if [ -n "$REPLICATION_PLAN" ]; then
        usage_error "--replication-plan requires --slot-mode manifest or --subscription-mode manifest"
    fi
fi
if [ "$TABLESPACE_DIR_COUNT" -gt 0 ] && [ "$TABLESPACE_MAP_COUNT" -eq 0 ]; then
    usage_error "--tablespace-dir requires --tablespace-map OLD=NEW"
fi
if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
    i=0
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        if ! find_tablespace_dir_index "${TABLESPACE_MAP_NEW[$i]}" >/dev/null 2>&1; then
            usage_error "--tablespace-map target '${TABLESPACE_MAP_NEW[$i]}' requires --tablespace-dir ${TABLESPACE_MAP_NEW[$i]}=ABSOLUTE_DIR (create target tablespace on the fresh target cluster)"
        fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$TABLESPACE_DIR_COUNT" ]; do
        found=0
        j=0
        while [ "$j" -lt "$TABLESPACE_MAP_COUNT" ]; do
            if [ "${TABLESPACE_MAP_NEW[$j]}" = "${TABLESPACE_DIR_NEW[$i]}" ]; then
                found=1
            fi
            j=$((j + 1))
        done
        if [ "$found" -ne 1 ]; then
            usage_error "--tablespace-dir target '${TABLESPACE_DIR_NEW[$i]}' is not referenced by any --tablespace-map OLD=NEW"
        fi
        i=$((i + 1))
    done
fi

if [ "$(id -u)" -eq 0 ]; then
    die "do not run as root; native PostgreSQL refuses to run as root and data files must be owned by the service user (e.g. postgres)"
fi

# --- Resolve official PostgreSQL 18 tools -----------------------------------

RESOLVED_TOOL=""
require_official_tool() {
    local tool=$1 path version_line major
    if [ ! -d "$NEW_PG_BIN" ]; then
        die "--new-pg-bin directory does not exist: $NEW_PG_BIN"
    fi
    path="${NEW_PG_BIN%/}/$tool"
    if [ ! -x "$path" ]; then
        die "required official PostgreSQL 18 tool '$tool' not found or not executable at '$path' (--new-pg-bin/NEW_PG_BIN)"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "failed to run '$path --version'"
    fi
    version_line=$(first_line "$version_line")
    case "$version_line" in
        *pgrust*|*PGRUST*)
            die "required '$tool' must be official PostgreSQL 18, not pgrust: $version_line"
            ;;
    esac
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        die "could not parse PostgreSQL major version from '$tool --version': $version_line"
    fi
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$tool major version $major is not supported (need official PostgreSQL $REQUIRED_PG_MAJOR): $version_line"
    fi
    RESOLVED_TOOL=$path
}

require_official_tool postgres
POSTGRES_BIN=$RESOLVED_TOOL
require_official_tool initdb
INITDB_BIN=$RESOLVED_TOOL
require_official_tool pg_dump
PG_DUMP_BIN=$RESOLVED_TOOL
require_official_tool pg_restore
PG_RESTORE_BIN=$RESOLVED_TOOL
require_official_tool psql
PSQL_BIN=$RESOLVED_TOOL

if ! POSTGRES_V_LINE=$("$POSTGRES_BIN" -V 2>&1); then
    die "failed to run '$POSTGRES_BIN -V': $(first_line "$POSTGRES_V_LINE")"
fi
POSTGRES_V_LINE=$(first_line "$POSTGRES_V_LINE")
case "$POSTGRES_V_LINE" in
    *pgrust*|*PGRUST*) die "target postgres must be official PostgreSQL 18, not pgrust: $POSTGRES_V_LINE" ;;
esac
case "$POSTGRES_V_LINE" in
    *"PostgreSQL) $REQUIRED_PG_MAJOR"*) ;;
    *) die "target postgres -V does not report PostgreSQL $REQUIRED_PG_MAJOR: $POSTGRES_V_LINE" ;;
esac
if ! TARGET_POSTGRES_VERSION=$("$POSTGRES_BIN" --version 2>&1); then
    die "failed to run '$POSTGRES_BIN --version': $(first_line "$TARGET_POSTGRES_VERSION")"
fi
TARGET_POSTGRES_VERSION=$(first_line "$TARGET_POSTGRES_VERSION")
case "$TARGET_POSTGRES_VERSION" in
    *pgrust*|*PGRUST*) die "target postgres must be official PostgreSQL 18, not pgrust: $TARGET_POSTGRES_VERSION" ;;
esac
if ! TARGET_INITDB_VERSION=$("$INITDB_BIN" --version 2>&1); then
    die "failed to run '$INITDB_BIN --version': $(first_line "$TARGET_INITDB_VERSION")"
fi
TARGET_INITDB_VERSION=$(first_line "$TARGET_INITDB_VERSION")
case "$TARGET_INITDB_VERSION" in
    *pgrust*|*PGRUST*) die "target initdb must be official PostgreSQL 18, not pgrust: $TARGET_INITDB_VERSION" ;;
esac
if [ "$GLOBALS" -eq 1 ]; then
    require_official_tool pg_dumpall
    PG_DUMPALL_BIN=$RESOLVED_TOOL
else
    if [ -x "${NEW_PG_BIN%/}/pg_dumpall" ]; then
        PG_DUMPALL_BIN="${NEW_PG_BIN%/}/pg_dumpall"
    fi
fi

resolve_extension_dir() {
    local c sharedir pg_config_bin
    if [ "$EXTENSION_DIR_EXPLICIT" -eq 1 ]; then
        if [ ! -d "$EXTENSION_DIR" ]; then
            die "--extension-dir does not exist: $EXTENSION_DIR"
        fi
        (cd "$EXTENSION_DIR" && pwd -P)
        return 0
    fi
    pg_config_bin="${NEW_PG_BIN%/}/pg_config"
    if [ -x "$pg_config_bin" ]; then
        if sharedir=$("$pg_config_bin" --sharedir 2>/dev/null) && [ -n "$sharedir" ] && [ -d "$sharedir/extension" ]; then
            (cd "$sharedir/extension" && pwd -P)
            return 0
        fi
    fi
    for c in \
        "${NEW_PG_BIN%/}/../share/postgresql/$REQUIRED_PG_MAJOR/extension" \
        "${NEW_PG_BIN%/}/../share/postgresql/extension" \
        "${NEW_PG_BIN%/}/../share/extension" \
        "${NEW_PG_BIN%/}/share/extension"; do
        if [ -d "$c" ] && [ -f "$c/plpgsql.control" ]; then
            (cd "$c" && pwd -P)
            return 0
        fi
    done
    return 1
}
if TARGET_EXTENSION_DIR=$(resolve_extension_dir); then
    FOUND_EXTENSION_DIR=1
fi

target_control_default_version() {
    local ext=$1 f val
    [ -n "$TARGET_EXTENSION_DIR" ] || return 1
    f="${TARGET_EXTENSION_DIR}/${ext}.control"
    [ -f "$f" ] || return 1
    val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$f" | head -n 1)
    if [ -z "$val" ]; then
        val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" "$f" | head -n 1)
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
        return 0
    fi
    return 1
}

if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    die "neither sha256sum nor shasum is available"
fi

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

# Source data-directory guard: explicit --source-datadir and/or PGDATA.
if [ -n "$SOURCE_DATADIR" ]; then
    if [ ! -d "$SOURCE_DATADIR" ]; then
        die "--source-datadir does not exist or is not a directory: $SOURCE_DATADIR"
    fi
    OLD_DATADIR_GUARD=$(cd "$SOURCE_DATADIR" && pwd -P)
elif [ -n "${PGDATA:-}" ] && [ -d "${PGDATA:-}" ]; then
    OLD_DATADIR_GUARD=$(cd "${PGDATA:-}" && pwd -P)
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

if [ -n "$REPLICATION_PLAN" ]; then
    plan_raw=$REPLICATION_PLAN
    case "$plan_raw" in
        /*) ;;
        *) plan_raw="$(pwd -P)/$plan_raw" ;;
    esac
    case "/$plan_raw/" in
        *"/../"*|*"/./"*) die "--replication-plan path must not contain '.' or '..' components: $REPLICATION_PLAN" ;;
    esac
    case "$plan_raw" in
        *"//"*) die "--replication-plan path must not contain empty '//' components: $REPLICATION_PLAN" ;;
        */) die "--replication-plan must be a file path, not a directory: $REPLICATION_PLAN" ;;
    esac
    plan_parent=$(dirname "$plan_raw")
    plan_base=$(basename "$plan_raw")
    if [ -z "$plan_base" ] || [ "$plan_base" = "." ] || [ "$plan_base" = ".." ]; then
        die "invalid --replication-plan file name: $REPLICATION_PLAN"
    fi
    if [ -L "$plan_raw" ]; then
        die "refusing symlink --replication-plan path: $plan_raw"
    fi
    if [ -e "$plan_raw" ]; then
        die "refusing existing --replication-plan path (never overwrite): $plan_raw"
    fi
    if has_symlink_component "$plan_parent"; then
        die "--replication-plan parent path contains a symlink component: $plan_parent"
    fi
    if [ -d "$plan_parent" ]; then
        if [ ! -w "$plan_parent" ]; then
            die "--replication-plan parent directory is not writable: $plan_parent"
        fi
        plan_parent_canon=$(cd "$plan_parent" && pwd -P)
    else
        if ! plan_parent_missing_canon=$(resolve_dir_allow_missing "$plan_parent" 2>/dev/null); then
            die "--replication-plan parent directory does not exist: $plan_parent (create it first)"
        fi
        if [ "$plan_parent_missing_canon" != "$DUMP_DIR_CANON" ]; then
            die "--replication-plan parent directory does not exist: $plan_parent (only --dump-dir may be created with the plan)"
        fi
        plan_parent_canon=$plan_parent_missing_canon
    fi
    REPLICATION_PLAN_CANON="${plan_parent_canon%/}/$plan_base"
    if [ -L "$REPLICATION_PLAN_CANON" ] || [ -e "$REPLICATION_PLAN_CANON" ]; then
        die "refusing existing or symlink --replication-plan path (never overwrite): $REPLICATION_PLAN_CANON"
    fi
    case "$REPLICATION_PLAN_CANON/" in
        "$NEW_DATADIR_CANON/"*) die "--replication-plan path must not be inside --new-datadir: $REPLICATION_PLAN_CANON" ;;
    esac
fi


validate_target_tablespace_directories() {
    local i=0 k=0 new j dir parent base canon exists mode last3 m overlap_path
    TS_DIR_CANON=()
    TS_DIR_EXISTS=()
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        new=${TABLESPACE_MAP_NEW[$i]}
        if ! j=$(find_tablespace_dir_index "$new"); then
            die "missing --tablespace-dir for mapped target tablespace '$new'"
        fi
        dir=${TABLESPACE_DIR_PATH[$j]}
        case "$dir" in
            */) die "--tablespace-dir path must not end with '/': $dir" ;;
        esac
        case "/$dir/" in
            *"/../"*|*"/./"*) die "--tablespace-dir path must not contain '.' or '..' components: $dir" ;;
        esac
        case "$dir" in
            *"//"*) die "--tablespace-dir path must not contain empty '//' components: $dir" ;;
            *"'"*|*"\\"*) die "--tablespace-dir path contains unsupported quote/backslash characters: $dir" ;;
        esac
        if [ "$dir" = "/" ]; then
            die "refusing dangerous --tablespace-dir path: /"
        fi
        if has_symlink_component "$dir"; then
            die "refusing --tablespace-dir path with a symlink component: $dir (pass a canonical real path)"
        fi
        if [ -e "$dir" ]; then
            [ -d "$dir" ] || die "--tablespace-dir exists but is not a directory: $dir"
            if [ ! -O "$dir" ]; then
                die "--tablespace-dir is not owned by the current user (service account): $dir"
            fi
            if ! mode=$(path_mode "$dir") || [ -z "$mode" ]; then
                die "cannot determine permissions of --tablespace-dir: $dir"
            fi
            case "$mode" in
                *[!0-7]*) die "unexpected permission mode '$mode' for --tablespace-dir: $dir" ;;
            esac
            last3=${mode: -3}
            m=$((10#$last3))
            if [ $(( (m / 100) % 10 & 7 )) -ne 7 ]; then
                die "unsafe permissions on --tablespace-dir (owner rwx required, mode=$last3): $dir"
            fi
            if [ $(( (m / 10) % 10 & 2 )) -ne 0 ] || [ $(( m % 10 & 2 )) -ne 0 ]; then
                die "unsafe permissions on --tablespace-dir (group/other writable, mode=$last3): $dir"
            fi
            if [ -n "$(ls -A -- "$dir" 2>/dev/null)" ]; then
                die "refusing non-empty target tablespace directory: $dir"
            fi
            canon=$(cd "$dir" && pwd -P)
            exists=1
        else
            parent=$(dirname "$dir")
            base=$(basename "$dir")
            if [ -z "$base" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
                die "invalid --tablespace-dir path: $dir"
            fi
            if [ ! -d "$parent" ]; then
                die "--tablespace-dir parent directory does not exist (create it first): $parent"
            fi
            if [ "$parent" != "/" ] && has_symlink_component "$parent"; then
                die "--tablespace-dir parent path contains a symlink component: $parent"
            fi
            if [ ! -w "$parent" ]; then
                die "--tablespace-dir parent directory is not writable: $parent"
            fi
            canon="$(cd "$parent" && pwd -P)/$base"
            exists=0
        fi
        if [ "$canon" = "/" ] || { [ -n "${HOME:-}" ] && [ "$canon" = "$HOME" ]; }; then
            die "refusing dangerous target tablespace directory: $canon"
        fi
        overlap_path=$canon
        if paths_overlap "$overlap_path" "$NEW_DATADIR_CANON"; then
            die "refusing --tablespace-dir $canon: overlaps --new-datadir $NEW_DATADIR_CANON"
        fi
        if [ -n "${OLD_DATADIR_GUARD:-}" ] && paths_overlap "$overlap_path" "$OLD_DATADIR_GUARD"; then
            die "refusing --tablespace-dir $canon: overlaps old/source data directory $OLD_DATADIR_GUARD"
        fi
        if [ -n "${SRC_DATA_DIR_CANON:-}" ] && paths_overlap "$overlap_path" "$SRC_DATA_DIR_CANON"; then
            die "refusing --tablespace-dir $canon: overlaps connected source data_directory $SRC_DATA_DIR_CANON"
        fi
        k=0
        while [ "$k" -lt "$i" ]; do
            if paths_overlap "$canon" "${TS_DIR_CANON[$k]}"; then
                die "refusing --tablespace-dir $canon: overlaps another target tablespace directory ${TS_DIR_CANON[$k]}"
            fi
            k=$((k + 1))
        done
        TS_DIR_CANON[i]=$canon
        TS_DIR_EXISTS[i]=$exists
        i=$((i + 1))
    done
}

# --- Source connection and validation ---------------------------------------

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
        DB_HAS_COLUMNAR[DB_COUNT]=0
        DB_COUNT=$((DB_COUNT + 1))
    done <<EOF
$db_list
EOF
    if [ "$DB_COUNT" -eq 0 ]; then
        die "no connectable non-template databases found on source"
    fi
fi

if ! SOURCE_VERSION_NUM=$(source_psql "${DBS[0]}" -c "SELECT current_setting('server_version_num')" 2>&1); then
    die "cannot connect to source database '${DBS[0]}' with psql (check host/port/user/db and PGPASSWORD/PGPASSFILE/--password-file): $(first_line "$SOURCE_VERSION_NUM")"
fi
SOURCE_VERSION_NUM=$(printf '%s' "$SOURCE_VERSION_NUM" | tr -d '[:space:]')
case "$SOURCE_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *)
        die "connected source is not PostgreSQL 18 compatible (server_version_num='$SOURCE_VERSION_NUM')"
        ;;
esac
if ! SOURCE_VERSION=$(source_psql "${DBS[0]}" -c "SELECT current_setting('server_version')" 2>&1); then
    die "could not query source server_version: $(first_line "$SOURCE_VERSION")"
fi
SOURCE_VERSION=$(printf '%s' "$SOURCE_VERSION" | tr -d '[:space:]')
if ! SOURCE_VERSION_BANNER=$(source_psql "${DBS[0]}" -c "SELECT version()" 2>&1); then
    die "could not query source version(): $(first_line "$SOURCE_VERSION_BANNER")"
fi
SOURCE_VERSION_BANNER=$(first_line "$SOURCE_VERSION_BANNER")
case "$SOURCE_VERSION_BANNER" in
    *pgrust*) SOURCE_FLAVOR="pgrust" ;;
    *) SOURCE_FLAVOR="native-or-unknown" ;;
esac
if [ "$SOURCE_FLAVOR" != "pgrust" ]; then
    warn "source version() does not identify as pgrust (flavor=$SOURCE_FLAVOR): $SOURCE_VERSION_BANNER; proceeding for PostgreSQL 18 compatible source"
fi

# --- Connected source data_directory guard + tablespace/slot policy --------

SRC_DATA_DIR_CANON=""
if src_data_dir=$(source_psql "${DBS[0]}" -c "SHOW data_directory" 2>/dev/null); then
    src_data_dir=$(printf '%s' "$src_data_dir" | tr -d '\r\n')
    if [ -n "$src_data_dir" ] && [ -d "$src_data_dir" ]; then
        SRC_DATA_DIR_CANON=$(cd "$src_data_dir" && pwd -P)
        case "$NEW_DATADIR_CANON/" in
            "$SRC_DATA_DIR_CANON/"*)
                die "refusing: --new-datadir ($NEW_DATADIR_CANON) overlaps the connected source server's data_directory ($SRC_DATA_DIR_CANON)"
                ;;
        esac
    elif [ "$src_data_dir" = "$NEW_DATADIR_CANON" ]; then
        die "refusing: --new-datadir is the connected source server's data_directory: $src_data_dir"
    fi
fi

# Fail closed before any dump/target creation on source features that a
# per-database logical dump cannot faithfully carry.
if ! tablespaces_raw=$(source_psql "${DBS[0]}" -c "SELECT spcname || '|' || quote_ident(spcname) || '|' || pg_get_userbyid(spcowner) || '|' || quote_ident(pg_get_userbyid(spcowner)) FROM pg_tablespace WHERE oid >= 16384 ORDER BY 1" 2>&1); then
    die "could not check source tablespaces for database '${DBS[0]}': $(first_line "$tablespaces_raw")"
fi
tablespaces_raw=$(printf '%s\n' "$tablespaces_raw" | sed '/^[[:space:]]*$/d')
tablespace_names=$(printf '%s\n' "$tablespaces_raw" | awk -F'|' 'NF { printf "%s%s", (n++ ? " " : ""), $1 }')
if [ "$TABLESPACE_MAP_COUNT" -eq 0 ]; then
    if [ -n "$tablespace_names" ]; then
        die "refusing migration: source uses non-default tablespace(s): $tablespace_names; per-database dumps use --no-tablespaces and would silently lose tablespace placement. Move objects to pg_default, or rerun with --tablespace-map OLD=NEW --tablespace-dir NEW=/absolute/empty/dir for every source tablespace (target tablespaces are created on the fresh target and placement is verified); no dump or target was created"
    fi
else
    if [ -z "$tablespace_names" ]; then
        die "refusing migration: --tablespace-map/--tablespace-dir were supplied but source has no non-default tablespaces (pg_tablespace.oid >= 16384); remove those options; no dump or target was created"
    fi
    SRC_TS_COUNT=0
    SRC_TS_NAME=()
    SRC_TS_TOKEN=()
    SRC_TS_OWNER=()
    SRC_TS_OWNER_TOKEN=()
    while IFS= read -r ts_row; do
        [ -n "$ts_row" ] || continue
        IFS='|' read -r ts_name ts_token ts_owner ts_owner_token <<EOF
$ts_row
EOF
        ts_token=${ts_token:-$ts_name}
        ts_owner=${ts_owner:-$SUPERUSER}
        ts_owner_token=${ts_owner_token:-$ts_owner}
        if ! is_valid_tablespace_name "$ts_name"; then
            die "refusing migration: source tablespace name '$ts_name' is not a simple SQL identifier ([A-Za-z_][A-Za-z0-9_]*) and cannot be mapped/rewritten safely; rename the tablespace or move objects to pg_default; no dump or target was created"
        fi
        SRC_TS_NAME[SRC_TS_COUNT]=$ts_name
        SRC_TS_TOKEN[SRC_TS_COUNT]=$ts_token
        SRC_TS_OWNER[SRC_TS_COUNT]=$ts_owner
        SRC_TS_OWNER_TOKEN[SRC_TS_COUNT]=$ts_owner_token
        SRC_TS_COUNT=$((SRC_TS_COUNT + 1))
    done <<EOF
$tablespaces_raw
EOF
    i=0
    while [ "$i" -lt "$SRC_TS_COUNT" ]; do
        src_ts=${SRC_TS_NAME[$i]}
        found=0
        j=0
        while [ "$j" -lt "$TABLESPACE_MAP_COUNT" ]; do
            if [ "${TABLESPACE_MAP_OLD[$j]}" = "$src_ts" ]; then
                found=1
            fi
            j=$((j + 1))
        done
        if [ "$found" -ne 1 ]; then
            die "refusing migration: source non-default tablespace '$src_ts' is not mapped; pass --tablespace-map $src_ts=NEW --tablespace-dir NEW=/absolute/empty/dir (source tablespaces: $tablespace_names); no dump or target was created"
        fi
        i=$((i + 1))
    done
    j=0
    while [ "$j" -lt "$TABLESPACE_MAP_COUNT" ]; do
        old_ts=${TABLESPACE_MAP_OLD[$j]}
        found=0
        i=0
        while [ "$i" -lt "$SRC_TS_COUNT" ]; do
            if [ "${SRC_TS_NAME[$i]}" = "$old_ts" ]; then
                found=1
            fi
            i=$((i + 1))
        done
        if [ "$found" -ne 1 ]; then
            die "refusing migration: --tablespace-map source tablespace '$old_ts' does not exist on source (source non-default tablespaces: $tablespace_names); no dump or target was created"
        fi
        j=$((j + 1))
    done
    if [ "$GLOBALS" -eq 0 ]; then
        i=0
        while [ "$i" -lt "$SRC_TS_COUNT" ]; do
            if [ "${SRC_TS_OWNER[$i]}" != "$SUPERUSER" ]; then
                die "refusing migration: source tablespace '${SRC_TS_NAME[$i]}' is owned by role '${SRC_TS_OWNER[$i]}' but --globals was not given so target bootstrap superuser '$SUPERUSER' cannot own it without changing ownership; rerun with --globals (restores roles) or transfer tablespace ownership before migration; no dump or target was created"
            fi
            i=$((i + 1))
        done
    fi
    validate_target_tablespace_directories
fi
SLOT_META_SQL="SELECT slot_name || '|' || slot_type || '|' || coalesce(database, '') || '|' || coalesce(plugin, '') || '|' || temporary::text || '|' || active::text || '|' || coalesce(restart_lsn::text, '') || '|' || coalesce(confirmed_flush_lsn::text, '') FROM pg_replication_slots ORDER BY 1"
if ! slots_meta_raw=$(source_psql "${DBS[0]}" -c "$SLOT_META_SQL" 2>&1); then
    die "could not check source replication slots for database '${DBS[0]}': $(first_line "$slots_meta_raw")"
fi
SLOTS_META=$(printf '%s\n' "$slots_meta_raw" | sed '/^[[:space:]]*$/d')
SLOTS_PRESENT=0
SLOTS_COUNT=0
if [ -n "$SLOTS_META" ]; then
    slots_summary=$(printf '%s\n' "$SLOTS_META" | awk -F'|' '{ printf "%s%s", (n++ ? " " : ""), $1 "|" $2 "|" $3 }')
    if [ "$SLOT_MODE" = "refuse" ]; then
        die "refusing migration: source has replication slot(s): $slots_summary; slots are cluster-global and not included in per-database dumps. Recreate them manually after cutover (or drop obsolete slots), then rerun, or pass --slot-mode manifest --replication-plan FILE to write a mode-0600 manual recreate plan (slot LSN state resets and subscribers must resync); no dump or target was created"
    fi
    SLOTS_PRESENT=1
    SLOTS_COUNT=$(printf '%s\n' "$SLOTS_META" | awk 'NF { n++ } END { print n + 0 }')
fi
SUBS_META_SQL="SELECT s.subname || '|' || pg_get_userbyid(s.subowner) || '|' || s.subenabled::text || '|' || coalesce((SELECT bool_or(ps.pid IS NOT NULL)::text FROM pg_stat_subscription ps WHERE ps.subname = s.subname), 'false') || '|' || coalesce(s.subslotname, '') || '|' || coalesce(array_to_string(s.subpublications, ','), '') || '|' || s.subbinary::text || '|' || s.substream::text || '|' || 'REDACTED' FROM pg_subscription s WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) ORDER BY 1"

TABLES_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r','p') AND NOT c.relispartition AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
TABLES_AM_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) || '|' || am.amname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_am am ON am.oid = c.relam WHERE c.relkind IN ('r','p') AND NOT c.relispartition AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
COLUMNAR_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) || '|' || coalesce(array_to_string(c.reloptions, ','), '') || '|' || c.relkind::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_am am ON am.oid = c.relam WHERE c.relkind IN ('r','p') AND am.amname = 'pgrcolumnar' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
COLUMNAR_NAMES_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_am am ON am.oid = c.relam WHERE c.relkind IN ('r','p') AND am.amname = 'pgrcolumnar' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
EXT_SQL="SELECT extname || '|' || extversion FROM pg_extension ORDER BY extname"
PRE_DUMP_SQL="SELECT pg_current_xact_id()::text || '|' || pg_snapshot_xmin(pg_current_snapshot())::text || '|' || (SELECT count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND xact_start IS NOT NULL) || '|' || (SELECT count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND state = 'active')"
PLACEMENTS_SQL="SELECT n.nspname || '.' || c.relname || '|' || c.relkind::text || '|' || CASE WHEN c.reltablespace = 0 THEN (SELECT t.spcname FROM pg_database d JOIN pg_tablespace t ON t.oid = d.dattablespace WHERE d.datname = current_database()) ELSE (SELECT spcname FROM pg_tablespace WHERE oid = c.reltablespace) END FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema' AND c.relkind IN ('r','p','v','m','S','f','i','I','c') ORDER BY 1"
TARGET_TABLESPACES_SQL="SELECT spcname || '|' || pg_get_userbyid(spcowner) FROM pg_tablespace WHERE oid >= 16384 ORDER BY 1"
VIEWS_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'v' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
SEQUENCES_SQL="SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'S' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1"
INDEXES_SQL="SELECT schemaname || '.' || indexname || '|' || tablename FROM pg_indexes WHERE schemaname NOT IN ('pg_catalog','information_schema','pg_toast') ORDER BY 1"
CONSTRAINTS_SQL="SELECT rn.nspname || '.' || rc.relname || '|' || c.conname || '|' || c.contype::text || '|' || coalesce(fn.nspname || '.' || fc.relname, '') FROM pg_constraint c JOIN pg_class rc ON rc.oid = c.conrelid JOIN pg_namespace rn ON rn.oid = rc.relnamespace LEFT JOIN pg_class fc ON fc.oid = c.confrelid LEFT JOIN pg_namespace fn ON fn.oid = fc.relnamespace WHERE rn.nspname NOT IN ('pg_catalog','information_schema') AND c.contype IN ('p','u','f','c','x') ORDER BY 1"
LO_SQL="SELECT md5(lo_get(oid)) FROM pg_largeobject_metadata ORDER BY 1"
ROLES_SQL="SELECT rolname || '|' || rolcanlogin::text || '|' || rolsuper::text || '|' || coalesce(array_to_string(rolconfig, ';'), '') FROM pg_roles WHERE rolname NOT LIKE 'pg_%' ORDER BY 1"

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
    if [ "$db_enc" != "UTF8" ]; then
        die "refusing non-UTF8 source database '$db' (encoding='${db_enc:-unknown}'); native target is initialized UTF8 and pgrust v0.4 accepts UTF8 only; convert the source to UTF8 first"
    fi
    if ! subs_raw=$(source_psql "$db" -c "$SUBS_META_SQL" 2>&1); then
        die "could not check source subscriptions in database '$db': $(first_line "$subs_raw")"
    fi
    subs_raw=$(printf '%s\n' "$subs_raw" | sed '/^[[:space:]]*$/d')
    if [ -n "$subs_raw" ]; then
        subs_names=$(printf '%s\n' "$subs_raw" | awk -F'|' '{ printf "%s%s", (n++ ? " " : ""), $1 }')
        if [ "$SUBSCRIPTION_MODE" = "refuse" ]; then
            die "refusing migration: source database '$db' has subscription(s): $subs_names; subscriptions (and their credentials) are not included in per-database dumps. Recreate them manually after cutover, then rerun, or pass --subscription-mode manifest --replication-plan FILE to write a mode-0600 manual recreate plan (conninfo redacted; subscriptions are not auto-created); no dump or target was created"
        fi
        SUBS_PRESENT=1
        subs_db_count=$(printf '%s\n' "$subs_raw" | awk 'NF { n++ } END { print n + 0 }')
        SUBS_COUNT=$((SUBS_COUNT + subs_db_count))
        while IFS= read -r sub_row; do
            [ -n "$sub_row" ] || continue
            if [ -n "$SUBS_MANIFEST_LINES" ]; then
                SUBS_MANIFEST_LINES="${SUBS_MANIFEST_LINES}
${db}|${sub_row}"
            else
                SUBS_MANIFEST_LINES="${db}|${sub_row}"
            fi
        done <<EOF
$subs_raw
EOF
    fi

    if ! col_out=$(source_psql "$db" -c "$COLUMNAR_SQL" 2>&1); then
        die "failed to list source pgrcolumnar tables in database '$db': $(first_line "$col_out")"
    fi
    while IFS= read -r colrow; do
        [ -n "$colrow" ] || continue
        col_table=${colrow%%|*}
        col_rest=${colrow#*|}
        col_options=${col_rest%%|*}
        col_kind=${col_rest#*|}
        if [ "$col_kind" = "$col_rest" ]; then
            col_kind=""
        fi
        DB_HAS_COLUMNAR[i]=1
        COLUMNAR_TABLE_COUNT=$((COLUMNAR_TABLE_COUNT + 1))
        if [ "$COLUMNAR_TABLE_COUNT" -le 20 ]; then
            COLUMNAR_TABLES_LIST="$COLUMNAR_TABLES_LIST $db:$col_table"
        fi
        if [ "$CONVERT_COLUMNAR" -eq 1 ]; then
            if [ -n "$col_options" ]; then
                CONVERSION_PROBLEMS="$CONVERSION_PROBLEMS $db:$col_table(reloptions=$col_options)"
            fi
            if [ "$col_kind" != "r" ]; then
                CONVERSION_PROBLEMS="$CONVERSION_PROBLEMS $db:$col_table(relkind=${col_kind:-unknown})"
            fi
        fi
    done <<EOF
$col_out
EOF

    if ! ext_out=$(source_psql "$db" -c "$EXT_SQL" 2>&1); then
        die "failed to list source extensions in database '$db': $(first_line "$ext_out")"
    fi
    while IFS= read -r extrow; do
        [ -n "$extrow" ] || continue
        extrow=$(printf '%s' "$extrow" | tr -d '\r')
        extname=${extrow%%|*}
        extver=${extrow#*|}
        [ -n "$extname" ] || continue
        if ! is_valid_ext_metadata_name "$extname" || ! is_valid_ext_version "$extver"; then
            die "extension preflight: refusing unexpected source extension metadata in database '$db' (expected name|version with safe characters)"
        fi
        EXT_TOTAL=$((EXT_TOTAL + 1))
        if [ "$extname" = "plpgsql" ]; then
            EXT_PREFLIGHT_OK=$((EXT_PREFLIGHT_OK + 1))
            continue
        fi
        if [ "$FOUND_EXTENSION_DIR" -ne 1 ]; then
            if extension_missing_allowed "$extname"; then
                EXT_PREFLIGHT_ALLOWED_MISSING=$((EXT_PREFLIGHT_ALLOWED_MISSING + 1))
                warn "extension preflight: source extension '$extname' in database '$db' is missing on target (no extension dir) but allowed by unsafe --allow-missing-extension; restore/application may fail"
            else
                EXT_PREFLIGHT_MISSING=$((EXT_PREFLIGHT_MISSING + 1))
                UNSUPPORTED_EXT_LIST="$UNSUPPORTED_EXT_LIST $db:$extname=$extver(no-target-extension-dir)"
            fi
        elif [ ! -f "${TARGET_EXTENSION_DIR}/${extname}.control" ]; then
            if extension_missing_allowed "$extname"; then
                EXT_PREFLIGHT_ALLOWED_MISSING=$((EXT_PREFLIGHT_ALLOWED_MISSING + 1))
                warn "extension preflight: source extension '$extname' in database '$db' is missing on target but allowed by unsafe --allow-missing-extension; restore/application may fail"
            else
                EXT_PREFLIGHT_MISSING=$((EXT_PREFLIGHT_MISSING + 1))
                UNSUPPORTED_EXT_LIST="$UNSUPPORTED_EXT_LIST $db:$extname=$extver"
            fi
        elif defver=$(target_control_default_version "$extname"); then
            EXT_PREFLIGHT_OK=$((EXT_PREFLIGHT_OK + 1))
            if [ "$defver" != "$extver" ]; then
                EXT_DEFAULT_MISMATCH_COUNT=$((EXT_DEFAULT_MISMATCH_COUNT + 1))
                EXT_DEFAULT_MISMATCH="$EXT_DEFAULT_MISMATCH $db:$extname source=$extver target_default=$defver"
            fi
        else
            # Control exists but could not be parsed for default_version: fail closed.
            EXT_PREFLIGHT_MISSING=$((EXT_PREFLIGHT_MISSING + 1))
            UNSUPPORTED_EXT_LIST="$UNSUPPORTED_EXT_LIST $db:$extname=$extver(control-without-default_version)"
        fi
    done <<EOF
$ext_out
EOF
    i=$((i + 1))
done

if [ "$COLUMNAR_TABLE_COUNT" -gt 0 ] && [ "$CONVERT_COLUMNAR" -eq 0 ]; then
    die "refusing migration: source contains pgrcolumnar table(s) that native PostgreSQL 18 cannot represent:$COLUMNAR_TABLES_LIST. Native PG18 has no pgrcolumnar access method; no dump or target was created. Rerun with --convert-columnar-to-heap to explicitly restore them as ordinary native heap tables, or export the columnar tables manually (SQL/COPY or CREATE TABLE AS) and migrate the rest separately. pgrcolumnar data is never silently dropped."
fi
if [ "$CONVERT_COLUMNAR" -eq 1 ] && [ -n "$CONVERSION_PROBLEMS" ]; then
    die "cannot safely convert pgrcolumnar table(s) with --convert-columnar-to-heap:$CONVERSION_PROBLEMS (only plain columnar tables without storage parameters/partitioning are supported); no dump or target was created; export those tables manually"
fi
if [ -n "$UNSUPPORTED_EXT_LIST" ]; then
    die "refusing migration: source extension(s) are not available in the native PostgreSQL 18 target (extension dir: ${TARGET_EXTENSION_DIR:-<not found>}):$UNSUPPORTED_EXT_LIST; extensions_preflight_missing=$EXT_PREFLIGHT_MISSING; extension preflight is fail-closed (no C ABI/dlopen; bundled target controls only); install matching target extension controls or export those objects manually; no dump or target was created"
fi
if [ "$EXT_DEFAULT_MISMATCH_COUNT" -gt 0 ]; then
    warn "extension default_version mismatch (preflight):$EXT_DEFAULT_MISMATCH; restored extensions are created at the target default_version by pg_restore; pass --update-extensions to explicitly ALTER EXTENSION UPDATE any restored extension not at the target default (fail-closed)"
fi

# --- Pre-dump snapshot/quiescence check (--pre-dump-check/--require-quiesced) ---
if [ "$PRE_DUMP_CHECK" -eq 1 ]; then
    pd_idx=0
    while [ "$pd_idx" -lt "$DB_COUNT" ]; do
        pd_db=${DBS[$pd_idx]}
        if ! pd_raw=$(source_psql "$pd_db" -c "$PRE_DUMP_SQL" 2>&1); then
            die "pre-dump check query failed for database '$pd_db': $(first_line "$pd_raw")"
        fi
        pd_raw=$(printf '%s' "$pd_raw" | tr -d '\r' | sed -n '1p')
        IFS='|' read -r pd_xid pd_xmin pd_open pd_active <<EOF
$pd_raw
EOF
        case "$pd_xid" in
            ''|*[!0-9]*) die "pre-dump check returned unexpected current_xid '$pd_xid' for database '$pd_db'" ;;
        esac
        case "$pd_open" in
            ''|*[!0-9]*) die "pre-dump check returned unexpected open-transaction count '$pd_open' for database '$pd_db'" ;;
        esac
        case "$pd_active" in
            ''|*[!0-9]*) die "pre-dump check returned unexpected active-backend count '$pd_active' for database '$pd_db'" ;;
        esac
        if [ -z "${pd_xmin:-}" ]; then
            pd_xmin=none
        fi
        info "pre-dump-check: database '$pd_db' current_xid=$pd_xid snapshot_xmin=$pd_xmin other_open_txns=$pd_open other_active_backends=$pd_active (sequential per-database record; not an atomic cross-database snapshot)"
        if [ -n "$PRE_DUMP_SNAPSHOT_KEYS" ]; then
            PRE_DUMP_SNAPSHOT_KEYS="$PRE_DUMP_SNAPSHOT_KEYS $pd_xid"
        else
            PRE_DUMP_SNAPSHOT_KEYS="$pd_xid"
        fi
        if [ "$REQUIRE_QUIESCED" -eq 1 ]; then
            if [ "$pd_open" -ne 0 ] || [ "$pd_active" -ne 0 ]; then
                QUIESCED_VIOLATIONS="$QUIESCED_VIOLATIONS $pd_db(open_txns=$pd_open,active=$pd_active)"
            fi
        fi
        pd_idx=$((pd_idx + 1))
    done
    if [ "$DB_COUNT" -gt 1 ]; then
        pd_distinct=$(printf '%s\n' "$PRE_DUMP_SNAPSHOT_KEYS" | tr ' ' '\n' | sort -u | awk 'NF { n++ } END { print n + 0 }')
        if [ "$pd_distinct" -gt 1 ]; then
            PRE_DUMP_WARN_MISMATCH=1
            warn "pre-dump-check: recorded current_xid differs across databases ($PRE_DUMP_SNAPSHOT_KEYS); checks are sequential per-database queries and xids differ naturally, so this neither proves nor disproves consistency - it is NOT an atomic cross-database snapshot. Freeze writes and take a final dump (or use --require-quiesced in a maintenance window) for a quiesced migration."
        fi
    fi
    if [ "$REQUIRE_QUIESCED" -eq 1 ] && [ -n "$QUIESCED_VIOLATIONS" ]; then
        die "refusing migration: --require-quiesced found open/active client transaction(s) on source:$QUIESCED_VIOLATIONS; freeze writes/stop clients and rerun; no dump or target was created"
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK"
    info "dry-run: target pg_bin=$NEW_PG_BIN postgres=$TARGET_POSTGRES_VERSION initdb=$TARGET_INITDB_VERSION"
    info "dry-run: source host=${HOST:-<libpq-default>} port=${PORT:-<libpq-default>} user=${DBUSER:-<libpq-default>} version=$SOURCE_VERSION ($SOURCE_VERSION_NUM) flavor=$SOURCE_FLAVOR"
    info "dry-run: databases ($DB_COUNT): $(printf '%s ' "${DBS[@]}")"
    info "dry-run: new_datadir=$NEW_DATADIR_CANON dump_dir=$DUMP_DIR_CANON new_port=$NEW_PORT superuser=$SUPERUSER"
    if [ "$COLUMNAR_TABLE_COUNT" -gt 0 ]; then
        info "dry-run: columnar=convert-to-heap ($COLUMNAR_TABLE_COUNT table(s):$COLUMNAR_TABLES_LIST; explicit conversion removes pgrcolumnar access method)"
    else
        info "dry-run: columnar=none"
    fi
    if [ "$FOUND_EXTENSION_DIR" -eq 1 ]; then
        info "dry-run: extensions=verified available in $TARGET_EXTENSION_DIR ($EXT_TOTAL installed row(s) across $DB_COUNT database(s); preflight_ok=$EXT_PREFLIGHT_OK preflight_missing=$EXT_PREFLIGHT_MISSING preflight_allowed_missing=$EXT_PREFLIGHT_ALLOWED_MISSING)"
    else
        info "dry-run: extensions=no target extension directory found; only plpgsql installed (preflight_ok=$EXT_PREFLIGHT_OK preflight_missing=$EXT_PREFLIGHT_MISSING preflight_allowed_missing=$EXT_PREFLIGHT_ALLOWED_MISSING)"
    fi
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
    info "dry-run: extension-preflight=enabled fail-closed=$EXT_PREFLIGHT_MODE allow_missing=$ALLOW_MISSING_EXT_COUNT preflight_ok=$EXT_PREFLIGHT_OK preflight_missing=$EXT_PREFLIGHT_MISSING preflight_allowed_missing=$EXT_PREFLIGHT_ALLOWED_MISSING"
    if [ "$UPDATE_EXTENSIONS" -eq 1 ]; then
        info "dry-run: update-extensions=enabled (ALTER EXTENSION UPDATE any restored extension not at target default; fail-closed; preflight mismatches=$EXT_DEFAULT_MISMATCH_COUNT)"
    else
        info "dry-run: update-extensions=disabled (extensions restored at target default_version are reported during verification; preflight mismatches=$EXT_DEFAULT_MISMATCH_COUNT)"
    fi
    if [ "$TEST_ROLE_LOGIN_COUNT" -gt 0 ]; then
        info "dry-run: test-role-login=enabled roles=$(printf '%s ' "${TEST_ROLE_LOGIN_USERS[@]}") (passfiles validated; passwords never printed; live hash-equality + scram login + wrong-password rejection after globals restore)"
    else
        info "dry-run: test-role-login=disabled"
    fi
    if [ "$PRE_DUMP_CHECK" -eq 1 ]; then
        info "dry-run: pre-dump-check=enabled require-quiesced=$REQUIRE_QUIESCED snapshot_mismatch_warn=$PRE_DUMP_WARN_MISMATCH (sequential per-database record; not atomic)"
    else
        info "dry-run: pre-dump-check=disabled require-quiesced=0"
    fi
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        info "dry-run: tablespace-map=enabled maps=$TABLESPACE_MAP_COUNT (target tablespaces created from --tablespace-dir; placement/owner verified)"
    else
        info "dry-run: tablespace-map=disabled (non-default source tablespaces refused)"
    fi
    if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
        info "dry-run: replication-plan=$REPLICATION_PLAN_CANON (mode 0600, not created in dry-run) slot-mode=$SLOT_MODE subscription-mode=$SUBSCRIPTION_MODE source_slots_present=$SLOTS_PRESENT source_subscriptions_present=$SUBS_PRESENT"
    else
        info "dry-run: slot-mode=$SLOT_MODE subscription-mode=$SUBSCRIPTION_MODE (slots/subscriptions refused; no plan file)"
    fi
    info "dry-run: source-feature guards: tablespaces mapped-or-refused, replication slots/subscriptions $SLOT_MODE/$SUBSCRIPTION_MODE, publications preserved/verified with --metadata"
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
    info "dry-run: would dump custom-format archives to $DUMP_DIR_CANON, initdb a checksummed UTF8 native PG18 cluster at $NEW_DATADIR_CANON, start native postgres on port $NEW_PORT (private Unix socket), restore, verify, then stop the temporary server (no switchover)"
    exit 0
fi


write_replication_plan() {
    local tmp row
    local f1 f2 f3 f4 f5 f6 f7 f8 f9 f10
    if [ -e "$REPLICATION_PLAN_CANON" ] || [ -L "$REPLICATION_PLAN_CANON" ]; then
        die "refusing to overwrite existing or symlink --replication-plan path: $REPLICATION_PLAN_CANON"
    fi
    tmp=$(mktemp "${REPLICATION_PLAN_CANON}.partial.XXXXXX") || die "cannot create temporary replication plan in $(dirname "$REPLICATION_PLAN_CANON")"
    PLAN_PARTIAL=$tmp
    if ! {
        printf 'format=pgrust-migration-replication-plan-v1\n'
        printf 'script=%s\n' "$SCRIPT_NAME"
        printf 'generated_at_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'source_server_version=%s\n' "$SOURCE_VERSION"
        printf 'source_server_version_num=%s\n' "$SOURCE_VERSION_NUM"
        printf 'slot_mode=%s\n' "$SLOT_MODE"
        printf 'subscription_mode=%s\n' "$SUBSCRIPTION_MODE"
        printf 'slots_source_present=%s\n' "$([ "$SLOTS_PRESENT" -eq 1 ] && printf yes || printf no)"
        printf 'slots_source_count=%s\n' "$SLOTS_COUNT"
        printf 'subscriptions_source_present=%s\n' "$([ "$SUBS_PRESENT" -eq 1 ] && printf yes || printf no)"
        printf 'subscriptions_source_count=%s\n' "$SUBS_COUNT"
        printf '# manual recreate required: logical dump/restore does not copy replication slots or subscriptions.\n'
        printf '# slots carry WAL positions that cannot move to a new cluster; LSN state resets and subscribers must resync.\n'
        printf '# subscriptions require manual recreation with credentials from a secure source; conninfo is REDACTED and never logged.\n'
        if [ -n "$SLOTS_META" ]; then
            while IFS= read -r row; do
                [ -n "$row" ] || continue
                IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 f8 <<EOF
$row
EOF
                if [ "$(printf '%s' "$row" | awk -F'|' '{ print NF }')" -lt 8 ]; then
                    die "internal error: unexpected replication slot metadata field count"
                fi
                printf 'slot=name=%s;type=%s;database=%s;plugin=%s;temporary=%s;active=%s;restart_lsn=%s;confirmed_flush_lsn=%s;migrated=false;manual_recreate=required\n' "$f1" "$f2" "$f3" "$f4" "$f5" "$f6" "$f7" "$f8"
            done <<EOF
$SLOTS_META
EOF
        fi
        if [ -n "$SUBS_MANIFEST_LINES" ]; then
            while IFS= read -r row; do
                [ -n "$row" ] || continue
                IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 <<EOF
$row
EOF
                if [ "$(printf '%s' "$row" | awk -F'|' '{ print NF }')" -lt 10 ]; then
                    die "internal error: unexpected subscription metadata field count"
                fi
                printf 'subscription=database=%s;name=%s;owner=%s;enabled=%s;active=%s;slotname=%s;publications=%s;binary=%s;stream=%s;conninfo=%s;migrated=false;manual_recreate=required\n' "$f1" "$f2" "$f3" "$f4" "$f5" "$f6" "$f7" "$f8" "$f9" "$f10"
            done <<EOF
$SUBS_MANIFEST_LINES
EOF
        fi
    } > "$tmp"; then
        rm -f -- "$tmp"
        die "failed to write replication plan: $REPLICATION_PLAN_CANON"
    fi
    chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; PLAN_PARTIAL=""; die "cannot chmod 0600 replication plan: $tmp"; }
    if [ -e "$REPLICATION_PLAN_CANON" ] || [ -L "$REPLICATION_PLAN_CANON" ]; then
        rm -f -- "$tmp"
        die "refusing to overwrite existing or symlink --replication-plan path: $REPLICATION_PLAN_CANON"
    fi
    mv -- "$tmp" "$REPLICATION_PLAN_CANON" || { rm -f -- "$tmp"; PLAN_PARTIAL=""; die "cannot move replication plan into place: $REPLICATION_PLAN_CANON"; }
    PLAN_PARTIAL=""
    chmod 600 "$REPLICATION_PLAN_CANON" 2>/dev/null || die "cannot chmod 0600 replication plan: $REPLICATION_PLAN_CANON"
    info "wrote replication plan (mode 0600, conninfo redacted, manual recreate required): $REPLICATION_PLAN_CANON slots=$SLOTS_COUNT subscriptions=$SUBS_COUNT"
}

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
    if [ -n "${PLAN_PARTIAL:-}" ] && [ -e "$PLAN_PARTIAL" ]; then
        rm -f -- "$PLAN_PARTIAL"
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

show_list_diff() {
    local label=$1 a=$2 b=$3
    if command -v diff >/dev/null 2>&1 && [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
        printf '%s\n' "$a" > "$RUN_DIR/diff_a.txt"
        printf '%s\n' "$b" > "$RUN_DIR/diff_b.txt"
        diff -u "$RUN_DIR/diff_a.txt" "$RUN_DIR/diff_b.txt" >&2 || true
    fi
    printf '%s\n' "$SCRIPT_NAME: $label mismatch (left/source vs right/target)" >&2
}

control_default_version() {
    local ext=$1 f val
    [ -n "$TARGET_EXTENSION_DIR" ] || return 1
    f="${TARGET_EXTENSION_DIR}/${ext}.control"
    [ -f "$f" ] || return 1
    val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$f" | head -n 1)
    if [ -z "$val" ]; then
        val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" "$f" | head -n 1)
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
        return 0
    fi
    return 1
}


create_target_tablespaces() {
    local i=0 j=0 new old dir owner owner_token owner_lit owner_exists
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        old=${TABLESPACE_MAP_OLD[$i]}
        new=${TABLESPACE_MAP_NEW[$i]}
        dir=${TS_DIR_CANON[$i]}
        owner=""
        owner_token=""
        j=0
        while [ "$j" -lt "$SRC_TS_COUNT" ]; do
            if [ "${SRC_TS_NAME[$j]}" = "$old" ]; then
                owner=${SRC_TS_OWNER[$j]}
                owner_token=${SRC_TS_OWNER_TOKEN[$j]}
            fi
            j=$((j + 1))
        done
        if [ -z "$owner" ] || [ -z "$owner_token" ]; then
            die "internal error: no source owner recorded for tablespace '$old'"
        fi
        if [ "${TS_DIR_EXISTS[$i]}" -ne 1 ]; then
            if [ -e "$dir" ] || [ -L "$dir" ]; then
                die "target tablespace directory appeared during migration: $dir"
            fi
            mkdir -- "$dir" || die "cannot create target tablespace directory: $dir"
            chmod 700 "$dir" || die "cannot chmod 700 target tablespace directory: $dir"
        fi
        if [ -L "$dir" ] || [ ! -d "$dir" ]; then
            die "target tablespace directory is not a real directory: $dir"
        fi
        if [ ! -O "$dir" ]; then
            die "target tablespace directory is not owned by the current user: $dir"
        fi
        if [ -n "$(ls -A -- "$dir" 2>/dev/null)" ]; then
            die "refusing non-empty target tablespace directory: $dir"
        fi
        owner_lit=$(printf '%s' "$owner" | sed "s/'/''/g")
        if ! owner_exists=$(target_psql postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$owner_lit'" 2>&1); then
            die "could not check target role for tablespace '$new': $(first_line "$owner_exists")"
        fi
        owner_exists=$(printf '%s' "$owner_exists" | tr -d '[:space:]')
        if [ "$owner_exists" != "1" ]; then
            die "cannot create target tablespace '$new': owner role '$owner' is missing on target (pass --globals to restore roles); no tablespace or database restore was attempted"
        fi
        if ! target_psql postgres -c "CREATE TABLESPACE \"$new\" OWNER $owner_token LOCATION '$dir'" >"$RUN_DIR/create_tablespace_${i}.log" 2>&1; then
            tail -n 80 "$RUN_DIR/create_tablespace_${i}.log" >&2 || true
            die "failed to create target tablespace '$new' at $dir (mapped from source '$old')"
        fi
        info "created target tablespace '$new' at $dir (mapped from source '$old', owner=$owner)"
        i=$((i + 1))
    done
}

normalize_roles_tablespaces() {
    local data=$1 i=0 old new
    while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
        old=${TABLESPACE_MAP_OLD[$i]}
        new=${TABLESPACE_MAP_NEW[$i]}
        data=$(printf '%s\n' "$data" | sed -e "s/default_tablespace=$old;/default_tablespace=$new;/g" -e "s/default_tablespace=$old\$/default_tablespace=$new/g")
        i=$((i + 1))
    done
    printf '%s\n' "$data"
}


write_tablespace_rewrite_map() {
    local out=$1 i=0 j=0 old new
    : > "$out" || die "cannot create tablespace rewrite map: $out"
    chmod 600 "$out" 2>/dev/null || true
    while [ "$i" -lt "$SRC_TS_COUNT" ]; do
        old=${SRC_TS_NAME[$i]}
        j=0
        while [ "$j" -lt "$TABLESPACE_MAP_COUNT" ]; do
            if [ "${TABLESPACE_MAP_OLD[$j]}" = "$old" ]; then
                new=${TABLESPACE_MAP_NEW[$j]}
                printf '%s\t"%s"\t%s\t%s\n' "${SRC_TS_TOKEN[$i]}" "$new" "$old" "$new" >> "$out" || die "cannot write tablespace rewrite map: $out"
            fi
            j=$((j + 1))
        done
        i=$((i + 1))
    done
}

rewrite_tablespace_sql() {
    local in_file=$1 out_file=$2 map_file=$3
    awk -v mapfile="$map_file" -F'\t' '
        function replace_pat(line, pat, repl,    out, pos, before, after, c, prev, ok) {
            out = ""
            while ((pos = index(line, pat)) > 0) {
                before = substr(line, 1, pos - 1)
                after = substr(line, pos + length(pat))
                prev = (before == "") ? "" : substr(before, length(before), 1)
                c = substr(after, 1, 1)
                ok = 1
                if (prev != "" && prev ~ /[A-Za-z0-9_$]/) ok = 0
                if (after != "" && c != ";" && c != " " && c != "\t" && c != "\r" && c != ")" && c != "'\''") ok = 0
                if (ok) {
                    out = out before repl
                    line = after
                } else {
                    out = out substr(line, 1, pos - 1 + length(pat))
                    line = after
                }
            }
            return out line
        }
        BEGIN {
            n = 0
            while ((getline mline < mapfile) > 0) {
                if (mline == "") continue
                split(mline, a, "\t")
                n++
                oldtok[n] = a[1]
                newtok[n] = a[2]
                oldname[n] = a[3]
                newname[n] = a[4]
            }
            close(mapfile)
            in_copy = 0
        }
        /^COPY .* FROM stdin;$/ { in_copy = 1; print; next }
        in_copy {
            if ($0 == "\\.") in_copy = 0
            print
            next
        }
        /^--/ { print; next }
        /^COMMENT ON / { print; next }
        {
            line = $0
            for (i = 1; i <= n; i++) {
                line = replace_pat(line, "TABLESPACE " oldtok[i], "TABLESPACE " newtok[i])
                line = replace_pat(line, "default_tablespace = '\''" oldname[i] "'\''", "default_tablespace = '\''" newname[i] "'\''")
                line = replace_pat(line, "default_tablespace TO '\''" oldname[i] "'\''", "default_tablespace TO '\''" newname[i] "'\''")
                line = replace_pat(line, "default_tablespace = " oldtok[i], "default_tablespace = " newtok[i])
                line = replace_pat(line, "default_tablespace TO " oldtok[i], "default_tablespace TO " newtok[i])
            }
            print line
        }
    ' "$in_file" > "$out_file" || die "tablespace SQL rewrite failed for $in_file"
}

check_tablespace_sql_rewritten() {
    local in_file=$1 map_file=$2
    awk -v mapfile="$map_file" -F'\t' '
        function has_pat(line, pat,    pos, before, after, c, prev, ok) {
            while ((pos = index(line, pat)) > 0) {
                before = substr(line, 1, pos - 1)
                after = substr(line, pos + length(pat))
                prev = (before == "") ? "" : substr(before, length(before), 1)
                c = substr(after, 1, 1)
                ok = 1
                if (prev != "" && prev ~ /[A-Za-z0-9_$]/) ok = 0
                if (after != "" && c != ";" && c != " " && c != "\t" && c != "\r" && c != ")" && c != "'\''") ok = 0
                if (ok) return 1
                line = after
            }
            return 0
        }
        BEGIN {
            n = 0
            while ((getline mline < mapfile) > 0) {
                if (mline == "") continue
                split(mline, a, "\t")
                n++
                oldtok[n] = a[1]
                oldname[n] = a[3]
            }
            close(mapfile)
            in_copy = 0
            bad = 0
        }
        /^COPY .* FROM stdin;$/ { in_copy = 1; next }
        in_copy {
            if ($0 == "\\.") in_copy = 0
            next
        }
        /^--/ { next }
        /^COMMENT ON / { next }
        {
            for (i = 1; i <= n; i++) {
                if (has_pat($0, "TABLESPACE " oldtok[i]) || has_pat($0, "default_tablespace = '\''" oldname[i] "'\''") || has_pat($0, "default_tablespace TO '\''" oldname[i] "'\''") || has_pat($0, "default_tablespace = " oldtok[i]) || has_pat($0, "default_tablespace TO " oldtok[i])) {
                    print $0
                    bad = 1
                }
            }
        }
        END { exit bad ? 1 : 0 }
    ' "$in_file"
}

if [ ! -d "$DUMP_DIR_CANON" ]; then
    mkdir -p -- "$DUMP_DIR_CANON" || die "cannot create --dump-dir: $DUMP_DIR_CANON"
fi
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    write_replication_plan
fi

RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-native-pg.XXXXXX") || die "cannot create temporary run directory"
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
    set -- -Fc -w --no-subscriptions -f "$partial_path"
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
        printf 'format=pgrust-native-pg-migrate-metadata-v1\n'
        printf 'dump_file=%s\n' "$base"
        printf 'dump_path=%s\n' "$dump_path"
        printf 'database=%s\n' "$db"
        printf 'source_host=%s\n' "${HOST:-<libpq-default>}"
        printf 'source_port=%s\n' "${PORT:-<libpq-default>}"
        printf 'source_user=%s\n' "${DBUSER:-<libpq-default>}"
        printf 'source_server_version=%s\n' "$SOURCE_VERSION"
        printf 'source_server_version_num=%s\n' "$SOURCE_VERSION_NUM"
        printf 'source_flavor=%s\n' "$SOURCE_FLAVOR"
        printf 'convert_columnar_to_heap=%s\n' "$([ "${DB_HAS_COLUMNAR[$idx]}" -eq 1 ] && printf yes || printf no)"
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
    RESTORE_CONVERT[RESTORE_COUNT]=${DB_HAS_COLUMNAR[$idx]}
    if [ "${DB_HAS_COLUMNAR[$idx]}" -eq 1 ]; then
        COLUMNAR_CONVERTED_TOTAL=$((COLUMNAR_CONVERTED_TOTAL + 1))
    fi
    RESTORE_COUNT=$((RESTORE_COUNT + 1))
    info "dump complete: $dump_path (sha256=$sha bytes=$dump_bytes duration=${duration}s)"
    idx=$((idx + 1))
done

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
    globals_flag=--globals-only
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        globals_flag=--roles-only
    fi
    if ! "$PG_DUMPALL_BIN" -w "$globals_flag" ${SRC_CONN_ARGS[@]+"${SRC_CONN_ARGS[@]}"} -f "$partial_path" >"$globals_log" 2>&1; then
        sanitize_sql_log "$globals_log"
        die "pg_dumpall $globals_flag failed"
    fi
    if [ ! -s "$partial_path" ]; then
        die "pg_dumpall $globals_flag produced an empty file"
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
        printf 'format=pgrust-native-pg-migrate-globals-v1\n'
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

# --- Initialize and start new native PG18 cluster ---------------------------

info "initializing new native PostgreSQL 18 cluster at $NEW_DATADIR_CANON (UTF8, data checksums, temporary trust auth)"
INITDB_LOG="$RUN_DIR/initdb.log"
if ! "$INITDB_BIN" -n -D "$NEW_DATADIR_CANON" --no-locale --encoding=UTF8 -U "$SUPERUSER" \
        -A trust --data-checksums --no-instructions >"$INITDB_LOG" 2>&1; then
    tail -n 80 "$INITDB_LOG" >&2 || true
    die "native initdb failed (new data directory left in place for inspection: $NEW_DATADIR_CANON)"
fi

info "starting new native PostgreSQL 18 server on port $NEW_PORT (private Unix socket only)"
env -u PGPASSWORD -u PGPASSFILE "$POSTGRES_BIN" -D "$NEW_DATADIR_CANON" \
    -k "$SOCKET_DIR" -p "$NEW_PORT" \
    -c listen_addresses= >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

if ! wait_target_ready; then
    tail -n 80 "$SERVER_LOG" >&2 || true
    if [ -n "${SERVER_PID:-}" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        stop_target_server
    fi
    warn "new data directory left in place: $NEW_DATADIR_CANON"
    die "new native target server failed to become ready within ${STARTUP_TIMEOUT}s"
fi

if ! target_version_num=$(target_psql postgres -c "SELECT current_setting('server_version_num')" 2>&1); then
    die "could not query new target server version: $(first_line "$target_version_num")"
fi
target_version_num=$(printf '%s' "$target_version_num" | tr -d '[:space:]')
case "$target_version_num" in
    18[0-9][0-9][0-9][0-9]) ;;
    *) die "new target server reports unexpected server_version_num=$target_version_num" ;;
esac
if ! target_version_banner=$(target_psql postgres -c "SELECT version()" 2>&1); then
    die "could not query new target version(): $(first_line "$target_version_banner")"
fi
target_version_banner=$(first_line "$target_version_banner")
case "$target_version_banner" in
    *pgrust*) die "new target server reports pgrust in version(): $target_version_banner" ;;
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
info "target server ready: version=$target_version_num ($target_version_banner), data_checksums=$dc_out"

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
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        i=0
        while [ "$i" -lt "$TABLESPACE_MAP_COUNT" ]; do
            old_ts=${TABLESPACE_MAP_OLD[$i]}
            new_ts=${TABLESPACE_MAP_NEW[$i]}
            filtered_ts="$RUN_DIR/globals_filtered_ts.sql"
            sed "s/default_tablespace = '$old_ts'/default_tablespace = '$new_ts'/g; s/default_tablespace TO '$old_ts'/default_tablespace TO '$new_ts'/g; s/default_tablespace='$old_ts'/default_tablespace='$new_ts'/g" "$filtered_globals" > "$filtered_ts" || die "failed to rewrite tablespace names in globals SQL"
            chmod 600 "$filtered_ts" 2>/dev/null || true
            mv -- "$filtered_ts" "$filtered_globals" || die "failed to replace rewritten globals SQL"
            i=$((i + 1))
        done
    fi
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
if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
    create_target_tablespaces
fi
fi

# --- Role password login verification (--test-role-login, optional) ----------
if [ "$TEST_ROLE_LOGIN_COUNT" -gt 0 ]; then
    hba_file="$NEW_DATADIR_CANON/pg_hba.conf"
    [ -f "$hba_file" ] || die "--test-role-login: target pg_hba.conf not found: $hba_file"
    hba_backup="$RUN_DIR/pg_hba.before-role-login-test.conf"
    cp -- "$hba_file" "$hba_backup" || die "--test-role-login: cannot back up target pg_hba.conf"
    role_login_restore_hba() {
        cp -- "$hba_backup" "$hba_file" 2>/dev/null || true
        target_psql postgres -c "SELECT pg_reload_conf()" >/dev/null 2>&1 || true
    }
    t=0
    while [ "$t" -lt "$TEST_ROLE_LOGIN_COUNT" ]; do
        tuser=${TEST_ROLE_LOGIN_USERS[$t]}
        if ! src_hash=$(source_psql postgres -c "SELECT coalesce(rolpassword, '') FROM pg_authid WHERE rolname = '$tuser'" 2>&1); then
            die "--test-role-login: cannot read source password hash for role '$tuser' (source superuser required): $(first_line "$src_hash")"
        fi
        src_hash=$(printf '%s' "$src_hash" | tr -d '[:space:]')
        if ! tgt_hash=$(target_psql postgres -c "SELECT coalesce(rolpassword, '') FROM pg_authid WHERE rolname = '$tuser'" 2>&1); then
            die "--test-role-login: cannot read target password hash for role '$tuser': $(first_line "$tgt_hash")"
        fi
        tgt_hash=$(printf '%s' "$tgt_hash" | tr -d '[:space:]')
        if [ -z "$src_hash" ]; then
            die "--test-role-login: role '$tuser' has no password on the source; refusing to claim password-login verification"
        fi
        if [ -z "$tgt_hash" ]; then
            die "--test-role-login: role '$tuser' has no password hash on the target after globals restore; password was not preserved"
        fi
        if [ "$src_hash" != "$tgt_hash" ]; then
            die "--test-role-login: password hash mismatch source vs target for role '$tuser' (globals restore did not preserve the credential; hashes never printed)"
        fi
        if ! tgt_login=$(target_psql postgres -c "SELECT rolcanlogin::text FROM pg_authid WHERE rolname = '$tuser'" 2>&1); then
            die "--test-role-login: cannot read rolcanlogin for role '$tuser': $(first_line "$tgt_login")"
        fi
        tgt_login=$(printf '%s' "$tgt_login" | tr -d '[:space:]')
        if [ "$tgt_login" != "true" ] && [ "$tgt_login" != "t" ]; then
            die "--test-role-login: role '$tuser' has rolcanlogin=$tgt_login on the target; login verification requires a login role"
        fi
        info "role-login-test: role '$tuser' password hash preserved source->target and rolcanlogin=true (hash never printed)"
        t=$((t + 1))
    done
    role_hba_tmp="$RUN_DIR/pg_hba.role-login-test.conf"
    {
        printf '# temporary role-login verification rules (original pg_hba.conf restored after test)\n'
        printf 'local all %s trust\n' "$SUPERUSER"
        t=0
        while [ "$t" -lt "$TEST_ROLE_LOGIN_COUNT" ]; do
            printf 'local all %s scram-sha-256\n' "${TEST_ROLE_LOGIN_USERS[$t]}"
            t=$((t + 1))
        done
        cat "$hba_backup"
    } > "$role_hba_tmp" || die "--test-role-login: cannot build temporary pg_hba.conf"
    cp -- "$role_hba_tmp" "$hba_file" || die "--test-role-login: cannot install temporary pg_hba.conf"
    if ! target_psql postgres -c "SELECT pg_reload_conf()" >/dev/null 2>&1; then
        role_login_restore_hba
        die "--test-role-login: failed to reload target pg_hba.conf with temporary scram rule"
    fi
    t=0
    while [ "$t" -lt "$TEST_ROLE_LOGIN_COUNT" ]; do
        tuser=${TEST_ROLE_LOGIN_USERS[$t]}
        tfile=${TEST_ROLE_LOGIN_FILES[$t]}
        IFS= read -r tpass < "$tfile" || true
        if [ -z "${tpass:-}" ]; then
            role_login_restore_hba
            die "--test-role-login: passfile first line is empty: $tfile"
        fi
        if ! login_out=$(PGPASSWORD="$tpass" "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$tuser" -d postgres -c "SELECT current_user" 2>&1); then
            unset tpass
            role_login_restore_hba
            die "--test-role-login: password login failed for role '$tuser' on the target (supplied password rejected after globals restore; password never printed)"
        fi
        unset tpass
        login_out=$(printf '%s' "$login_out" | tr -d '[:space:]')
        if [ "$login_out" != "$tuser" ]; then
            role_login_restore_hba
            die "--test-role-login: login for role '$tuser' returned current_user='$login_out'"
        fi
        if PGPASSWORD="w197-wrong-password-not-the-real-one" "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 -At -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$tuser" -d postgres -c "SELECT 1" >/dev/null 2>&1; then
            role_login_restore_hba
            die "--test-role-login: wrong password was ACCEPTED for role '$tuser' (scram-sha-256 not enforced on target; refusing to claim verification)"
        fi
        ROLE_LOGINS_TESTED=$((ROLE_LOGINS_TESTED + 1))
        info "role-login-test: role '$tuser' logged in with supplied password (scram enforced; wrong password rejected; password never printed/logged)"
        t=$((t + 1))
    done
    role_login_restore_hba
    info "role-login verification complete: roles_tested=$ROLE_LOGINS_TESTED (target pg_hba.conf restored and reloaded; install production pg_hba.conf before cutover)"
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

if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
    write_tablespace_rewrite_map "$RUN_DIR/tablespace_rewrite_map.tsv"
fi
restore_idx=0
while [ "$restore_idx" -lt "$RESTORE_COUNT" ]; do
    src_db=${RESTORE_SRC_DBS[$restore_idx]}
    dump_path=${RESTORE_DUMPS[$restore_idx]}
    target_db=$src_db
    convert_flag=${RESTORE_CONVERT[$restore_idx]}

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
    db_target_ts=""
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        if ! db_default_ts=$(source_psql "$src_db" -c "SELECT t.spcname FROM pg_database d JOIN pg_tablespace t ON t.oid = d.dattablespace WHERE d.datname = current_database()" 2>&1); then
            die "could not query source database default tablespace for '$src_db': $(first_line "$db_default_ts")"
        fi
        db_default_ts=$(printf '%s' "$db_default_ts" | tr -d '[:space:]')
        case "$db_default_ts" in
            ''|pg_default|pg_global) ;;
            *)
                db_target_ts=$(map_tablespace_name "$db_default_ts")
                if [ "$db_target_ts" = "$db_default_ts" ]; then
                    die "internal error: source database '$src_db' default tablespace '$db_default_ts' has no mapping"
                fi
                ;;
        esac
    fi
    exists_out=$(printf '%s' "$exists_out" | tr -d '[:space:]')
    if [ "$exists_out" = "1" ]; then
        if [ "$target_db" != "postgres" ] || [ "$src_db" != "postgres" ]; then
            die "target database '$target_db' already exists in the new cluster (only the fresh cluster's built-in postgres database may be reused when the source database is also postgres)"
        fi
        info "using existing fresh-cluster database 'postgres' for source database 'postgres'"
        if [ -n "$db_target_ts" ]; then
            info "setting default tablespace of reused target database 'postgres' to mapped '$db_target_ts' (source '$db_default_ts')"
            if ! target_psql postgres -c "ALTER DATABASE \"$target_db\" SET TABLESPACE \"$db_target_ts\"" >"$RUN_DIR/alter_db_ts_${restore_idx}.log" 2>&1; then
                tail -n 80 "$RUN_DIR/alter_db_ts_${restore_idx}.log" >&2 || true
                die "failed to set mapped default tablespace '$db_target_ts' on reused target database '$target_db'"
            fi
        fi
    else
        create_db_sql="CREATE DATABASE \"$target_db\" TEMPLATE template0 ENCODING 'UTF8'"
        if [ -n "$db_target_ts" ]; then
            create_db_sql="$create_db_sql TABLESPACE \"$db_target_ts\""
            info "creating target database '$target_db' (UTF8, template0, mapped tablespace '$db_target_ts')"
        else
            info "creating target database '$target_db' (UTF8, template0)"
        fi
        if ! target_psql postgres -c "$create_db_sql" >"$RUN_DIR/create_db_${restore_idx}.log" 2>&1; then
            tail -n 80 "$RUN_DIR/create_db_${restore_idx}.log" >&2 || true
            die "failed to create target database '$target_db'"
        fi
    fi

    restore_start=$(date +%s)
    restore_log="$RUN_DIR/restore_${restore_idx}.log"
    if [ "$convert_flag" -eq 1 ]; then
        raw_sql="$RUN_DIR/plain_${restore_idx}.sql"
        converted_sql="$RUN_DIR/converted_${restore_idx}.sql"
        final_sql="$converted_sql"
        info "converting columnar archive for '$src_db' to native heap plain SQL (pgrcolumnar access method removed)"
        if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
            convert_render_args=(-f "$raw_sql" "$dump_path")
        else
            convert_render_args=(--no-tablespaces -f "$raw_sql" "$dump_path")
        fi
        if [ "$METADATA" -eq 0 ]; then
            convert_render_args=(--no-owner --no-privileges "${convert_render_args[@]}")
        fi
        if ! "$PG_RESTORE_BIN" "${convert_render_args[@]}" >"$restore_log" 2>&1; then
            tail -n 80 "$restore_log" >&2 || true
            die "pg_restore plain-SQL render failed for columnar database '$src_db'"
        fi
        chmod 600 "$raw_sql" 2>/dev/null || true
        awk '
            /^CREATE ACCESS METHOD pgrcolumnar / { next }
            /^DROP ACCESS METHOD( IF EXISTS)? pgrcolumnar;/ { next }
            /^COMMENT ON ACCESS METHOD pgrcolumnar / { next }
            /^SET default_table_access_method = pgrcolumnar;/ { print "SET default_table_access_method = heap;"; next }
            { print }
        ' "$raw_sql" > "$converted_sql" || die "columnar SQL conversion failed for database '$src_db'"
        chmod 600 "$converted_sql" 2>/dev/null || true
        rm -f -- "$raw_sql"
        if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
            mapped_sql="$RUN_DIR/mapped_${restore_idx}.sql"
            rewrite_tablespace_sql "$converted_sql" "$mapped_sql" "$RUN_DIR/tablespace_rewrite_map.tsv"
            chmod 600 "$mapped_sql" 2>/dev/null || true
            rm -f -- "$converted_sql"
            final_sql="$mapped_sql"
            if ! leftover_ts=$(check_tablespace_sql_rewritten "$mapped_sql" "$RUN_DIR/tablespace_rewrite_map.tsv" 2>&1); then
                printf '%s\n' "$leftover_ts" | head -n 20 >&2 || true
                die "tablespace mapping rewrite left unmapped source tablespace reference(s) for database '$src_db'; restore not attempted"
            fi
        fi
        if ! awk '
            /^COPY .* FROM stdin;$/ { in_copy=1; next }
            in_copy && $0 == "\\." { in_copy=0; next }
            !in_copy && /^(CREATE|ALTER|DROP|COMMENT|SET)[[:space:]].*pgrcolumnar/ { print; bad=1 }
            END { exit bad ? 1 : 0 }
        ' "$final_sql" >"$RUN_DIR/columnar_leftover_${restore_idx}.txt"; then
            {
                printf '%s: converted SQL still contains pgrcolumnar DDL for database %s:\n' "$SCRIPT_NAME" "$src_db" >&2
                cat "$RUN_DIR/columnar_leftover_${restore_idx}.txt" >&2 || true
            }
            die "columnar conversion left unsupported pgrcolumnar DDL for database '$src_db'"
        fi
        conv_sha=$(sha256_file "$final_sql")
        info "restoring converted heap SQL for '$src_db' into database '$target_db' (sha256=$conv_sha)"
        if ! env -u PGPASSWORD "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 \
                -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d "$target_db" \
                -f "$final_sql" >"$restore_log" 2>&1; then
            tail -n 80 "$restore_log" >&2 || true
            die "converted psql restore failed for source database '$src_db' -> target '$target_db'"
        fi
    elif [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        raw_sql="$RUN_DIR/plain_${restore_idx}.sql"
        mapped_sql="$RUN_DIR/mapped_${restore_idx}.sql"
        info "rendering archive for '$src_db' to plain SQL with tablespace mapping enforced"
        render_args=(-f "$raw_sql" "$dump_path")
        if [ "$METADATA" -eq 0 ]; then
            render_args=(--no-owner --no-privileges "${render_args[@]}")
        fi
        if ! "$PG_RESTORE_BIN" "${render_args[@]}" >"$restore_log" 2>&1; then
            tail -n 80 "$restore_log" >&2 || true
            die "pg_restore plain-SQL render failed for source database '$src_db'"
        fi
        chmod 600 "$raw_sql" 2>/dev/null || true
        rewrite_tablespace_sql "$raw_sql" "$mapped_sql" "$RUN_DIR/tablespace_rewrite_map.tsv"
        chmod 600 "$mapped_sql" 2>/dev/null || true
        rm -f -- "$raw_sql"
        if ! leftover_ts=$(check_tablespace_sql_rewritten "$mapped_sql" "$RUN_DIR/tablespace_rewrite_map.tsv" 2>&1); then
            printf '%s\n' "$leftover_ts" | head -n 20 >&2 || true
            die "tablespace mapping rewrite left unmapped source tablespace reference(s) for database '$src_db'; restore not attempted"
        fi
        info "restoring tablespace-mapped plain SQL for '$src_db' into database '$target_db'"
        if ! env -u PGPASSWORD "$PSQL_BIN" -X -q -w -v ON_ERROR_STOP=1 \
                -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d "$target_db" \
                -f "$mapped_sql" >"$restore_log" 2>&1; then
            tail -n 80 "$restore_log" >&2 || true
            die "tablespace-mapped restore failed for source database '$src_db' -> target '$target_db'"
        fi
    else
        info "restoring $dump_path into database '$target_db'"
        restore_args=(--exit-on-error --no-tablespaces -w -h "$SOCKET_DIR" -p "$NEW_PORT" -U "$SUPERUSER" -d "$target_db" "$dump_path")
        if [ "$METADATA" -eq 0 ]; then
            restore_args=(--no-owner --no-privileges "${restore_args[@]}")
        fi
        if ! env -u PGPASSWORD "$PG_RESTORE_BIN" "${restore_args[@]}" >"$restore_log" 2>&1; then
            tail -n 80 "$restore_log" >&2 || true
            die "pg_restore failed for source database '$src_db' -> target '$target_db'"
        fi
    fi
    if [ "$METADATA" -eq 1 ]; then
        apply_db_metadata "$src_db" "$target_db" "$restore_idx"
    fi
    restore_end=$(date +%s)
    restore_seconds=$((restore_end - restore_start))
    info "restore exit code 0 for '$src_db' -> '$target_db' (${restore_seconds}s)"
    RESTORE_TGT_DBS[restore_idx]=$target_db
    restore_idx=$((restore_idx + 1))
done


# --- Extension updates (--update-extensions, optional) ------------------------
if [ "$UPDATE_EXTENSIONS" -eq 1 ]; then
    upd_idx=0
    while [ "$upd_idx" -lt "$RESTORE_COUNT" ]; do
        upd_db=${RESTORE_TGT_DBS[$upd_idx]}
        if ! upd_exts=$(target_psql "$upd_db" -c "$EXT_SQL" 2>&1); then
            die "--update-extensions: failed to list target extensions in database '$upd_db': $(first_line "$upd_exts")"
        fi
        while IFS='|' read -r upd_ext upd_ver; do
            [ -n "$upd_ext" ] || continue
            if [ "$upd_ext" = "plpgsql" ]; then
                continue
            fi
            case "$upd_ext" in
                ''|*[!A-Za-z0-9_-]*) die "--update-extensions: refusing ALTER EXTENSION UPDATE for extension with unsupported name '$upd_ext' in database '$upd_db'" ;;
            esac
            if ! upd_def=$(control_default_version "$upd_ext"); then
                die "--update-extensions: no target control file/default_version for extension '$upd_ext' in database '$upd_db'; cannot update safely"
            fi
            if [ "$upd_ver" = "$upd_def" ]; then
                info "extension '$upd_ext' in database '$upd_db' already at target default_version $upd_def (ALTER EXTENSION UPDATE not needed)"
                continue
            fi
            info "updating extension '$upd_ext' in database '$upd_db' from $upd_ver to target default $upd_def (ALTER EXTENSION UPDATE)"
            if ! upd_out=$(target_psql "$upd_db" -c "ALTER EXTENSION \"$upd_ext\" UPDATE" 2>&1); then
                die "--update-extensions: ALTER EXTENSION '$upd_ext' UPDATE failed in database '$upd_db': $(first_line "$upd_out")"
            fi
            if ! new_ver=$(target_psql "$upd_db" -c "SELECT extversion FROM pg_extension WHERE extname = '$upd_ext'" 2>&1); then
                die "--update-extensions: cannot re-read extension '$upd_ext' version in database '$upd_db' after UPDATE: $(first_line "$new_ver")"
            fi
            new_ver=$(printf '%s' "$new_ver" | tr -d '[:space:]')
            if [ "$new_ver" != "$upd_def" ]; then
                die "--update-extensions: extension '$upd_ext' in database '$upd_db' is still at version $new_ver after ALTER EXTENSION UPDATE (expected target default $upd_def)"
            fi
            EXT_UPDATE_RAN=$((EXT_UPDATE_RAN + 1))
            info "extension '$upd_ext' updated in database '$upd_db': $upd_ver -> $new_ver"
        done <<EOF
$upd_exts
EOF
        upd_idx=$((upd_idx + 1))
    done
    info "extension updates complete: alterations_run=$EXT_UPDATE_RAN (extensions already at target default are reported per-extension above; source->target version changes are counted as extensions_upgraded during verification)"
fi

# --- Verification phase -----------------------------------------------------

verify_idx=0
while [ "$verify_idx" -lt "$RESTORE_COUNT" ]; do
    src_db=${RESTORE_SRC_DBS[$verify_idx]}
    tgt_db=${RESTORE_TGT_DBS[$verify_idx]}
    convert_flag=${RESTORE_CONVERT[$verify_idx]}

    if ! tgt_enc=$(target_psql "$tgt_db" -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = current_database()" 2>&1); then
        die "could not query target database encoding for '$tgt_db': $(first_line "$tgt_enc")"
    fi
    tgt_enc=$(printf '%s' "$tgt_enc" | tr -d '[:space:]')
    if [ "$tgt_enc" != "UTF8" ]; then
        die "target database '$tgt_db' encoding is '$tgt_enc', expected UTF8"
    fi
    src_default_ts=$(source_psql "$src_db" -c "SELECT t.spcname FROM pg_database d JOIN pg_tablespace t ON t.oid = d.dattablespace WHERE d.datname = current_database()" 2>&1) || die "could not query source database default tablespace for '$src_db': $(first_line "$src_default_ts")"
    tgt_default_ts=$(target_psql "$tgt_db" -c "SELECT t.spcname FROM pg_database d JOIN pg_tablespace t ON t.oid = d.dattablespace WHERE d.datname = current_database()" 2>&1) || die "could not query target database default tablespace for '$tgt_db': $(first_line "$tgt_default_ts")"
    src_default_ts=$(printf '%s' "$src_default_ts" | tr -d '[:space:]')
    tgt_default_ts=$(printf '%s' "$tgt_default_ts" | tr -d '[:space:]')
    expected_default_ts=$(map_tablespace_name "$src_default_ts")
    if [ "$expected_default_ts" != "$tgt_default_ts" ]; then
        die "database default tablespace mismatch for '$src_db' -> '$tgt_db': source='$src_default_ts' expected_target='$expected_default_ts' actual_target='$tgt_default_ts'"
    fi
    if ! src_placements=$(source_psql "$src_db" -c "$PLACEMENTS_SQL" 2>&1); then
        die "failed to list source tablespace placements in database '$src_db': $(first_line "$src_placements")"
    fi
    if ! tgt_placements=$(target_psql "$tgt_db" -c "$PLACEMENTS_SQL" 2>&1); then
        die "failed to list target tablespace placements in database '$tgt_db': $(first_line "$tgt_placements")"
    fi
    expected_placements=$src_placements
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ] && [ -n "$src_placements" ]; then
        expected_placements=""
        while IFS= read -r prow; do
            [ -n "$prow" ] || continue
            relpart=${prow%|*}
            spname=${prow##*|}
            mapped_sp=$(map_tablespace_name "$spname")
            if [ -n "$expected_placements" ]; then
                expected_placements="${expected_placements}
${relpart}|${mapped_sp}"
            else
                expected_placements="${relpart}|${mapped_sp}"
            fi
        done <<EOF
$src_placements
EOF
    fi
    if [ "$expected_placements" != "$tgt_placements" ]; then
        show_list_diff "tablespace placement" "$expected_placements" "$tgt_placements"
        die "tablespace placement mismatch for database '$src_db' -> '$tgt_db' (expected target tablespace names after mapping; no relation/index/partition may silently fall back to the default tablespace)"
    fi

    if ! target_pgrust_am=$(target_psql "$tgt_db" -c "SELECT count(*) FROM pg_am WHERE amname = 'pgrcolumnar'" 2>&1); then
        die "could not query pg_am on target database '$tgt_db': $(first_line "$target_pgrust_am")"
    fi
    target_pgrust_am=$(printf '%s' "$target_pgrust_am" | tr -d '[:space:]')
    if [ "$target_pgrust_am" != "0" ]; then
        die "target database '$tgt_db' still contains a pgrcolumnar access method row (count=$target_pgrust_am)"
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

    if ! src_tables_am=$(source_psql "$src_db" -c "$TABLES_AM_SQL" 2>&1); then
        die "failed to list source table access methods in database '$src_db': $(first_line "$src_tables_am")"
    fi
    if ! tgt_tables_am=$(target_psql "$tgt_db" -c "$TABLES_AM_SQL" 2>&1); then
        die "failed to list target table access methods in database '$tgt_db': $(first_line "$tgt_tables_am")"
    fi
    expected_tables_am=$(printf '%s\n' "$src_tables_am" | sed 's/|pgrcolumnar$/|heap/')
    expected_tables_am=$(printf '%s' "$expected_tables_am" | sed '/^$/d')
    if [ "$expected_tables_am" != "$tgt_tables_am" ]; then
        show_list_diff "table access method" "$expected_tables_am" "$tgt_tables_am"
        die "table access method mismatch for database '$src_db' -> '$tgt_db' (target must use native heap for converted pgrcolumnar tables)"
    fi

    if ! src_col_names=$(source_psql "$src_db" -c "$COLUMNAR_NAMES_SQL" 2>&1); then
        die "failed to list source pgrcolumnar tables in database '$src_db': $(first_line "$src_col_names")"
    fi
    if ! tgt_col_names=$(target_psql "$tgt_db" -c "$COLUMNAR_NAMES_SQL" 2>&1); then
        die "failed to list target pgrcolumnar tables in database '$tgt_db': $(first_line "$tgt_col_names")"
    fi
    if [ -n "$tgt_col_names" ]; then
        die "target database '$tgt_db' contains pgrcolumnar table(s): $(first_line "$tgt_col_names")"
    fi
    src_col_count=$(printf '%s\n' "$src_col_names" | awk 'NF { n++ } END { print n + 0 }')
    if [ "$convert_flag" -eq 1 ] && [ "$src_col_count" -eq 0 ]; then
        die "internal error: columnar conversion requested for database '$src_db' but source lists none"
    fi
    if [ "$convert_flag" -eq 0 ] && [ "$src_col_count" -gt 0 ]; then
        die "source database '$src_db' has pgrcolumnar tables but conversion was not enabled"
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

    # Views: list and row counts.
    if ! src_views=$(source_psql "$src_db" -c "$VIEWS_SQL" 2>&1); then
        die "failed to list source views in database '$src_db': $(first_line "$src_views")"
    fi
    if ! tgt_views=$(target_psql "$tgt_db" -c "$VIEWS_SQL" 2>&1); then
        die "failed to list target views in database '$tgt_db': $(first_line "$tgt_views")"
    fi
    if [ "$src_views" != "$tgt_views" ]; then
        show_list_diff "view list" "$src_views" "$tgt_views"
        die "view list mismatch for database '$src_db' -> '$tgt_db'"
    fi
    if [ -n "$src_views" ]; then
        while IFS= read -r view; do
            [ -n "$view" ] || continue
            if ! src_vcount=$(source_psql "$src_db" -c "SELECT count(*) FROM $view" 2>&1); then
                die "view query failed on source database '$src_db', view $view: $(first_line "$src_vcount")"
            fi
            if ! tgt_vcount=$(target_psql "$tgt_db" -c "SELECT count(*) FROM $view" 2>&1); then
                die "view query failed on target database '$tgt_db', view $view: $(first_line "$tgt_vcount")"
            fi
            src_vcount=$(printf '%s' "$src_vcount" | tr -d '[:space:]')
            tgt_vcount=$(printf '%s' "$tgt_vcount" | tr -d '[:space:]')
            if [ "$src_vcount" != "$tgt_vcount" ]; then
                die "view row count mismatch for database '$src_db' -> '$tgt_db', view $view: source=$src_vcount target=$tgt_vcount"
            fi
            TOTAL_VIEWS=$((TOTAL_VIEWS + 1))
        done <<EOF
$src_views
EOF
    fi

    # Sequences: list and last_value/is_called.
    if ! src_seqs=$(source_psql "$src_db" -c "$SEQUENCES_SQL" 2>&1); then
        die "failed to list source sequences in database '$src_db': $(first_line "$src_seqs")"
    fi
    if ! tgt_seqs=$(target_psql "$tgt_db" -c "$SEQUENCES_SQL" 2>&1); then
        die "failed to list target sequences in database '$tgt_db': $(first_line "$tgt_seqs")"
    fi
    if [ "$src_seqs" != "$tgt_seqs" ]; then
        show_list_diff "sequence list" "$src_seqs" "$tgt_seqs"
        die "sequence list mismatch for database '$src_db' -> '$tgt_db'"
    fi
    if [ -n "$src_seqs" ]; then
        while IFS= read -r seq; do
            [ -n "$seq" ] || continue
            if ! src_seq_state=$(source_psql "$src_db" -c "SELECT last_value::text || '|' || is_called::text FROM $seq" 2>&1); then
                die "sequence query failed on source database '$src_db', sequence $seq: $(first_line "$src_seq_state")"
            fi
            if ! tgt_seq_state=$(target_psql "$tgt_db" -c "SELECT last_value::text || '|' || is_called::text FROM $seq" 2>&1); then
                die "sequence query failed on target database '$tgt_db', sequence $seq: $(first_line "$tgt_seq_state")"
            fi
            src_seq_state=$(printf '%s' "$src_seq_state" | tr -d '[:space:]')
            tgt_seq_state=$(printf '%s' "$tgt_seq_state" | tr -d '[:space:]')
            if [ "$src_seq_state" != "$tgt_seq_state" ]; then
                die "sequence state mismatch for database '$src_db' -> '$tgt_db', sequence $seq: source=$src_seq_state target=$tgt_seq_state"
            fi
            TOTAL_SEQUENCES=$((TOTAL_SEQUENCES + 1))
        done <<EOF
$src_seqs
EOF
    fi

    # Indexes and constraints: list comparison.
    if ! src_indexes=$(source_psql "$src_db" -c "$INDEXES_SQL" 2>&1); then
        die "failed to list source indexes in database '$src_db': $(first_line "$src_indexes")"
    fi
    if ! tgt_indexes=$(target_psql "$tgt_db" -c "$INDEXES_SQL" 2>&1); then
        die "failed to list target indexes in database '$tgt_db': $(first_line "$tgt_indexes")"
    fi
    if [ "$src_indexes" != "$tgt_indexes" ]; then
        show_list_diff "index list" "$src_indexes" "$tgt_indexes"
        die "index list mismatch for database '$src_db' -> '$tgt_db'"
    fi
    TOTAL_INDEXES=$((TOTAL_INDEXES + $(printf '%s\n' "$src_indexes" | awk 'NF { n++ } END { print n + 0 }')))

    if ! src_constraints=$(source_psql "$src_db" -c "$CONSTRAINTS_SQL" 2>&1); then
        die "failed to list source constraints in database '$src_db': $(first_line "$src_constraints")"
    fi
    if ! tgt_constraints=$(target_psql "$tgt_db" -c "$CONSTRAINTS_SQL" 2>&1); then
        die "failed to list target constraints in database '$tgt_db': $(first_line "$tgt_constraints")"
    fi
    if [ "$src_constraints" != "$tgt_constraints" ]; then
        show_list_diff "constraint list" "$src_constraints" "$tgt_constraints"
        die "constraint list mismatch for database '$src_db' -> '$tgt_db'"
    fi
    TOTAL_CONSTRAINTS=$((TOTAL_CONSTRAINTS + $(printf '%s\n' "$src_constraints" | awk 'NF { n++ } END { print n + 0 }')))

    # Extensions: names and versions.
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
    src_ext_names="$RUN_DIR/ext_src_names_${verify_idx}.txt"
    tgt_ext_names="$RUN_DIR/ext_tgt_names_${verify_idx}.txt"
    awk -F'|' '{ print $1 }' "$RUN_DIR/ext_src_clean_${verify_idx}.txt" | LC_ALL=C sort > "$src_ext_names"
    awk -F'|' '{ print $1 }' "$RUN_DIR/ext_tgt_clean_${verify_idx}.txt" | LC_ALL=C sort > "$tgt_ext_names"
    if ! cmp -s "$src_ext_names" "$tgt_ext_names"; then
        diff -u "$src_ext_names" "$tgt_ext_names" >&2 || true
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
                die "extension version mismatch in database '$tgt_db': '$extname' source=$extver target=$tgt_ver (no target control file found to verify default_version)"
            fi
        fi
    done < "$RUN_DIR/ext_src_clean_${verify_idx}.txt"

    # Large objects: compare content hash multiset.
    if ! src_los=$(source_psql "$src_db" -c "$LO_SQL" 2>&1); then
        die "large-object query failed on source database '$src_db': $(first_line "$src_los")"
    fi
    if ! tgt_los=$(target_psql "$tgt_db" -c "$LO_SQL" 2>&1); then
        die "large-object query failed on target database '$tgt_db': $(first_line "$tgt_los")"
    fi
    if [ "$src_los" != "$tgt_los" ]; then
        show_list_diff "large-object hash" "$src_los" "$tgt_los"
        die "large-object content mismatch for database '$src_db' -> '$tgt_db'"
    fi
    TOTAL_LOS=$((TOTAL_LOS + $(printf '%s\n' "$src_los" | awk 'NF { n++ } END { print n + 0 }')))

    if [ "$METADATA" -eq 1 ]; then
        verify_db_metadata "$src_db" "$tgt_db"
    fi
    db_col_converted=0
    if [ "$convert_flag" -eq 1 ]; then
        db_col_converted=$src_col_count
    fi
    info "verified database '$src_db' -> '$tgt_db': tables=$db_tables checksums=$db_checksums checksum_skipped=$db_skipped columnar_converted=$db_col_converted metadata=$METADATA"
    verify_idx=$((verify_idx + 1))
done

if [ "$GLOBALS_RESTORED" -eq 1 ]; then
    if ! src_roles=$(source_psql postgres -c "$ROLES_SQL" 2>&1); then
        die "failed to list source roles for verification: $(first_line "$src_roles")"
    fi
    if ! tgt_roles=$(target_psql postgres -c "$ROLES_SQL" 2>&1); then
        die "failed to list target roles for verification: $(first_line "$tgt_roles")"
    fi
    if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
        src_roles=$(normalize_roles_tablespaces "$src_roles")
    fi
    if [ "$src_roles" != "$tgt_roles" ]; then
        show_list_diff "role list/attributes/settings" "$src_roles" "$tgt_roles"
        die "restored globals role list mismatch between source and native target"
    fi
    info "verified globals/roles: source and native target role names/attributes/settings match"
fi

info "verification OK: databases=$RESTORE_COUNT tables=$TOTAL_TABLES checksums=$TOTAL_CHECKSUMS checksum_skipped=$CHECKSUM_SKIPPED views=$TOTAL_VIEWS sequences=$TOTAL_SEQUENCES indexes=$TOTAL_INDEXES constraints=$TOTAL_CONSTRAINTS large_objects=$TOTAL_LOS extensions_upgraded=$EXT_UPGRADED extensions_updated=$EXT_UPDATE_RAN extensions_preflight_ok=$EXT_PREFLIGHT_OK extensions_preflight_missing=$EXT_PREFLIGHT_MISSING extensions_preflight_allowed_missing=$EXT_PREFLIGHT_ALLOWED_MISSING role_logins_tested=$ROLE_LOGINS_TESTED pre_dump_check=$PRE_DUMP_CHECK require_quiesced=$REQUIRE_QUIESCED pre_dump_snapshot_mismatch_warn=$PRE_DUMP_WARN_MISMATCH columnar_converted=$COLUMNAR_CONVERTED_TOTAL globals=$GLOBALS_RESTORED metadata=$METADATA"

expected_ts_list=""
i=0
while [ "$i" -lt "$SRC_TS_COUNT" ]; do
    mapped_ts=$(map_tablespace_name "${SRC_TS_NAME[$i]}")
    if [ -n "$expected_ts_list" ]; then
        expected_ts_list="${expected_ts_list}
${mapped_ts}|${SRC_TS_OWNER[$i]}"
    else
        expected_ts_list="${mapped_ts}|${SRC_TS_OWNER[$i]}"
    fi
    i=$((i + 1))
done
if [ -n "$expected_ts_list" ]; then
    expected_ts_list=$(printf '%s\n' "$expected_ts_list" | LC_ALL=C sort)
fi
if ! tgt_ts_list=$(target_psql postgres -c "$TARGET_TABLESPACES_SQL" 2>&1); then
    die "could not list target user tablespaces: $(first_line "$tgt_ts_list")"
fi
if [ -n "$tgt_ts_list" ]; then
    tgt_ts_list=$(printf '%s\n' "$tgt_ts_list" | LC_ALL=C sort)
fi
if [ "$expected_ts_list" != "$tgt_ts_list" ]; then
    show_list_diff "target user tablespace owner/list" "$expected_ts_list" "$tgt_ts_list"
    die "target user tablespace list/owner mismatch after migration"
fi
if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
    info "verified mapped target tablespaces/owners: $(printf '%s' "$tgt_ts_list" | tr '\n' ' ')"
fi
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    if ! tgt_slot_count=$(target_psql postgres -c "SELECT count(*) FROM pg_replication_slots" 2>&1); then
        die "could not verify target replication slots: $(first_line "$tgt_slot_count")"
    fi
    tgt_slot_count=$(printf '%s' "$tgt_slot_count" | tr -d '[:space:]')
    if [ "$tgt_slot_count" != "0" ]; then
        die "target unexpectedly contains replication slot(s) (count=$tgt_slot_count); slots must be recreated manually from the plan"
    fi
    tgt_sub_count=0
    r=0
    while [ "$r" -lt "$RESTORE_COUNT" ]; do
        tdb=${RESTORE_TGT_DBS[$r]}
        if ! sub_cnt=$(target_psql "$tdb" -c "SELECT count(*) FROM pg_subscription WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())" 2>&1); then
            die "could not verify target subscriptions in database '$tdb': $(first_line "$sub_cnt")"
        fi
        sub_cnt=$(printf '%s' "$sub_cnt" | tr -d '[:space:]')
        case "$sub_cnt" in
            ''|*[!0-9]*) die "unexpected target subscription count in database '$tdb': '$sub_cnt'" ;;
        esac
        tgt_sub_count=$((tgt_sub_count + sub_cnt))
        r=$((r + 1))
    done
    if [ "$tgt_sub_count" -ne 0 ]; then
        die "target unexpectedly contains subscription(s) (count=$tgt_sub_count); subscriptions must be recreated manually from the plan"
    fi
    info "verified replication plan: target slots=0 subscriptions=0; source slots=$SLOTS_COUNT subscriptions=$SUBS_COUNT were NOT migrated; manual recreate required (plan=$REPLICATION_PLAN_CANON)"
fi

# --- Stop temporary server and print manual cutover instructions ------------

info "stopping temporary new native PostgreSQL 18 server"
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
plan_report=none
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    plan_report=$REPLICATION_PLAN_CANON
fi
if [ "$TABLESPACE_MAP_COUNT" -gt 0 ]; then
    ts_summary="user tablespaces: $TABLESPACE_MAP_COUNT mapped/created/verified (preserve target tablespace directories across restarts/backups)"
else
    ts_summary="user tablespaces: none on source or refused/manual without --tablespace-map/--tablespace-dir"
fi
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    rep_summary="replication slots/subscriptions: NOT migrated (source slots=$SLOTS_COUNT subscriptions=$SUBS_COUNT); manual recreate required from plan $REPLICATION_PLAN_CANON (slot LSN state resets; subscribers must resync; conninfo redacted)"
else
    rep_summary="replication slots/subscriptions: refused/manual and none migrated (use --slot-mode/--subscription-mode manifest --replication-plan FILE to emit a manual recreate plan)"
fi
if [ "$METADATA" -eq 0 ]; then
    warn "not migrated by per-database dumps: database-level owners/ACLs/comments/settings and object owners/privileges (default --no-owner --no-privileges); pass --globals --metadata to migrate them. $ts_summary. $rep_summary. Cross-database snapshot consistency remains manual (per-database dumps use separate snapshots). Install production postgresql.conf/pg_hba.conf before cutover."
else
    warn "not migrated by per-database dumps: $ts_summary. $rep_summary. Cross-database snapshot consistency remains manual (per-database dumps use separate snapshots). Install production postgresql.conf/pg_hba.conf before cutover."
fi
if [ "$SLOT_MODE" = "manifest" ] || [ "$SUBSCRIPTION_MODE" = "manifest" ]; then
    warn "replication slots/subscriptions were NOT migrated; plans are informational only and target slots/subscriptions are absent. Recreate them manually after cutover from $REPLICATION_PLAN_CANON; slot LSN state resets and subscribers must resync (conninfo is redacted and never logged)."
fi

printf '\n'
info "NATIVE_PG_MIGRATE_OK new_datadir=$NEW_DATADIR_CANON new_port=$NEW_PORT dump_dir=$DUMP_DIR_CANON databases=$RESTORE_COUNT tables=$TOTAL_TABLES checksums=$TOTAL_CHECKSUMS checksum_skipped=$CHECKSUM_SKIPPED views=$TOTAL_VIEWS sequences=$TOTAL_SEQUENCES indexes=$TOTAL_INDEXES constraints=$TOTAL_CONSTRAINTS large_objects=$TOTAL_LOS extensions_upgraded=$EXT_UPGRADED extensions_updated=$EXT_UPDATE_RAN extensions_preflight_ok=$EXT_PREFLIGHT_OK extensions_preflight_missing=$EXT_PREFLIGHT_MISSING extensions_preflight_allowed_missing=$EXT_PREFLIGHT_ALLOWED_MISSING role_logins_tested=$ROLE_LOGINS_TESTED pre_dump_check=$PRE_DUMP_CHECK require_quiesced=$REQUIRE_QUIESCED pre_dump_snapshot_mismatch_warn=$PRE_DUMP_WARN_MISMATCH columnar_converted=$COLUMNAR_CONVERTED_TOTAL globals=$GLOBALS_RESTORED metadata=$METADATA tablespaces_mapped=$TABLESPACE_MAP_COUNT replication_plan=$plan_report replication_source_slots=$SLOTS_COUNT replication_source_subscriptions=$SUBS_COUNT"
info "switchover was NOT performed; the source data directory and binaries were not modified."
printf '%s: next manual steps (cutover):\n' "$SCRIPT_NAME"
printf '  1. Freeze writes on the source and stop old clients/jobs; if writes occurred after the dump snapshot,\n'
printf '     take a final dump and re-run this script into a fresh --new-datadir (or accept the measured RPO).\n'
printf '  2. Stop the old pgrust server gracefully. Preserve the old data directory and old binary/share tree;\n'
printf '     never delete or overwrite them during the rollback window.\n'
printf '  3. Install production postgresql.conf and pg_hba.conf in %s\n' "$NEW_DATADIR_CANON"
printf '     (the temporary trust auth used on the private socket was only for verification).\n'
printf '  4. Start the native PostgreSQL 18 binary on %s with production port/listen/socket settings.\n' "$NEW_DATADIR_CANON"
printf '  5. Run application smoke checks, redirect clients/DNS/service config, monitor logs, and take a fresh native backup.\n'
printf '  6. Keep old data dir, old binaries, dumps (%s), and verification output until the rollback window closes.\n' "$DUMP_DIR_CANON"
printf 'Rollback before cutover: old pgrust server/data dir remain untouched; simply keep serving from the old binary/dir.\n'
printf 'Rollback after cutover: stop new native server, restore old service config to old pgrust data dir/binary, verify,\n'
printf 'and redirect clients; if old data dir was modified, restore the pre-upgrade backup per docs/runbooks/upgrade.md.\n'
