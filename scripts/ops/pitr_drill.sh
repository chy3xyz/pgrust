#!/usr/bin/env bash
# PITR drill: take (or reuse) a pg_basebackup, restore it with archived WAL to
# a target time or LSN on a disposable PostgreSQL 18 or pgrust instance,
# validate, then shut down and clean up.
#
# Supported reference path: native PostgreSQL 18 primary -> official PG18
# pg_basebackup/pg_verifybackup -> disposable native PostgreSQL 18 restore
# target. pgrust does not ship pg_basebackup/pg_verifybackup/pg_ctl, and
# pgrust-specific basebackup/PITR is NOT production-validated yet; the pgrust
# source path and the pgrust restore target (pgrust self-restore) are
# explicitly gated behind --experimental-pgrust.
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error, 3 gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18
DEFAULT_PORT=55433

PG_BIN=${PG_BIN:-}
SOURCE_HOST=${PITR_SOURCE_HOST:-${PGHOST:-localhost}}
SOURCE_PORT=${PITR_SOURCE_PORT:-${PGPORT:-5432}}
SOURCE_USER=${PITR_SOURCE_USER:-${PGUSER:-postgres}}
SOURCE_DB=${PITR_SOURCE_DB:-postgres}
SOURCE_FLAVOR=native
TARGET_FLAVOR=native
TARGET_PG_BIN=""
TARGET_PGRUST_SHAREDIR=""
EXPERIMENTAL_PGRUST=0
PASSWORD_FILE=""
WAL_ARCHIVE=""
BASEBACKUP_DIR=""
TARGET_TIME=""
TARGET_LSN=""
TARGET_TIMELINE=""
EXPECT_TIMELINE=""
PROMOTE_ARCHIVE=""
PORT=$DEFAULT_PORT
TIMEOUT=300
ARCHIVE_WAIT=60
KEEP=0
DRY_RUN=0
OFFLINE=0
SWITCH_WAL=0
VERIFY_DB=""
AFTER_BACKUP_SQLS=()
AFTER_BACKUP_SQL_COUNT=0
AFTER_TARGET_SQLS=()
AFTER_TARGET_SQL_COUNT=0
AFTER_PROMOTE_SQLS=()
AFTER_PROMOTE_SQL_COUNT=0
SOURCE_GUCS=()
SOURCE_GUC_COUNT=0
SOURCE_GUC_RE='^[A-Za-z_][A-Za-z0-9_.]*=[A-Za-z0-9_.,:+-]+$'
CONCURRENT_WRITER_SQLS=()
CONCURRENT_WRITER_SQL_COUNT=0
CONCURRENT_WRITER_INTERVAL=0.02
CONCURRENT_WRITER_MAX=200
RELOCATE_TABLESPACES=0
TS_COUNT=0
TS_OIDS=()
TS_LOCS=()
LONG_TX_SQLS=()
LONG_TX_SQL_COUNT=0
LONG_TX_OUTCOME=abort
LONG_TX_OUTCOME_SET=0
LONG_TX_FIFO=""
LONG_TX_PID=""
LONG_TX_LOG=""
LONG_TX_FD_OPEN=0
LONG_TX_APPNAME=pitr_drill_long_tx
LONG_TX_READY_MARKER=pitr_drill_long_tx_ready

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
VERIFY_EXTENSIONS=()
VERIFY_EXTENSION_VERSIONS=()
VERIFY_EXTENSION_COUNT=0

RUN_DIR=""
DATA_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
SERVER_PID=""
WRITER_PID=""
WRITER_STOP_FILE=""
WRITER_STATUS_FILE=""
WRITER_COUNT_FILE=""
WRITER_LOG=""
WRITER_EXIT_STATUS=0

usage() {
    cat <<'EOF'
Usage: pitr_drill.sh [options]

Point-in-time recovery drill using official PostgreSQL 18 client/server tools.
By default this is the native PostgreSQL 18 reference drill: pg_basebackup
from a native PG18 source (or reuse an existing plain-format base backup), then
recover a disposable copy with archived WAL to a target time or LSN, verify,
and clean up.

Required:
  --wal-archive DIR       Local directory containing archived WAL segments
                          (read-only; e.g. archive_command destination).
  --target-time TIME      Recovery target timestamp (e.g. '2026-12-22
                          12:00:00+00'), or 'now' to capture the source clock
                          after --after-backup-sql. 'now' requires --switch-wal
                          and writes a harmless post-target commit transaction
                          on the source so recovery sees a record after the
                          target and stops exactly at it.
  --target-lsn LSN        Recovery target LSN (e.g. '0/16B3748'). Mutually
                          exclusive with --target-time.
  --target-timeline TIMELINE
                          Recovery target timeline (default PostgreSQL
                          `latest`): `latest` or a positive numeric timeline
                          ID. History files on the selected timeline are
                          fetched through restore_command from --wal-archive.
  --expect-timeline N     Assert the promoted target runs on numeric timeline N
                          (requires N >= 1). Also checks the recovered target's
                          timeline history file(s) in its pg_wal directory.
  --verify-sql SQL        Repeatable. SQL returning a single truthy scalar
                          (t/true/1/ok/yes) run against the recovered cluster.
  --verify-extension NAME[=VERSION]
                          Repeatable. Assert the recovered cluster has the named
                          extension installed (optionally at VERSION), e.g.
                          --verify-extension pgcrypto=1.4.
  --table TABLE           Repeatable. Table to verify in the recovered cluster
                          (with optional --expect-rows/--expect-checksum).
  --expect-rows T=N       Assert TABLE has N rows.
  --expect-checksum T=MD5 Assert TABLE checksum equals MD5 (32 hex).
  At least one --verify-sql or --table is required for an actual drill.

Source connection:
  --source-host HOST      Source host or socket dir (default PITR_SOURCE_HOST,
                          PGHOST, or localhost).
  --source-port PORT      Source port (default PITR_SOURCE_PORT, PGPORT, 5432).
  --source-user USER      Replication/superuser role (default PITR_SOURCE_USER,
                          PGUSER, or postgres). Needs REPLICATION (or superuser)
                          for pg_basebackup.
  --source-db DB          Database for source SQL checks and
                          --after-backup-sql (default PITR_SOURCE_DB or postgres).
                          Use an extra database plus --verify-db to verify it
                          after whole-cluster basebackup recovery.
  --source-guc NAME=VALUE Experimental (requires --experimental-pgrust).
                          Repeatable. Set a source session GUC via PGOPTIONS
                          for source SQL sessions (for example
                          pgrust.pgrc_parts_in_wal=reference or
                          pgrust.pgrc_archive_parts=on); whitespace is not
                          allowed. Not applied to pg_basebackup itself.
  --password-file FILE    Read password from first line of FILE into PGPASSWORD
                          (never printed). PGPASSFILE/PGPASSWORD also work.
  --source-flavor native|pgrust
                          Source server flavor (default native). pgrust is
                          gated: pgrust does not ship pg_basebackup and its
                          basebackup/PITR path is not production-validated;
                          use the native PG18 reference drill instead.
  --experimental-pgrust   Explicit acknowledgement required together with
                          --source-flavor pgrust and/or --target-flavor pgrust.
                          Uses official PG18 pg_basebackup against the source
                          and restores into the selected disposable target
                          flavor; still not evidence for production readiness.

Base backup / WAL:
  --pg-bin DIR            Directory with official PostgreSQL 18 binaries (or
                          PG_BIN): pg_basebackup, pg_verifybackup, psql, and
                          postgres for the native restore target. pgrust
                          tarballs lack all but postgres/psql.
  --basebackup DIR        Optional existing plain-format pg_basebackup directory
                          to copy into the disposable work dir and verify
                          instead of running a fresh pg_basebackup.
  --offline               Artifact-only drill: requires --basebackup DIR and
                          skips the source connection (useful when the
                          primary is unavailable). Default native PG18
                          target; with --experimental-pgrust plus
                          --source-flavor pgrust --target-flavor pgrust
                          --target-pg-bin DIR it runs the experimental
                          pgrust self-restore from the supplied base backup
                          and WAL archive (still not production evidence).
                          Rejects mixed flavors and any source-mutating/
                          querying option. Keeps max_* settings from the base
                          backup instead of pinning them from a live source.
  --after-backup-sql SQL  Repeatable. Run SQL on the source after the base
                          backup (and before recovery) to generate post-backup
                          WAL/workload. Mutates the source: use only on a test
                          or approved drill source. Not run in --dry-run.
  --concurrent-writer-sql SQL
                          Experimental (requires --experimental-pgrust; not
                          valid with --basebackup). Repeatable. Run SQL on the
                          source in a background commit loop while a fresh
                          pg_basebackup runs, then stop the loop before
                          --after-backup-sql. Fails if the loop errors or
                          commits nothing during the base backup. Mutates the
                          source: use only on a disposable drill source.
  --concurrent-writer-interval SECONDS
                          Sleep between concurrent writer iterations (default
                          0.02; fractional seconds allowed).
  --concurrent-writer-max N
                          Maximum concurrent writer iterations (default 200).
  --relocate-tablespaces  Query source user tablespaces and pass
                          pg_basebackup -T LOCATION=DIR for each, relocating
                          their data under the disposable run dir. Recovered
                          tablespace symlinks then resolve inside the run dir,
                          which is removed on cleanup. Requires a fresh
                          pg_basebackup (not --basebackup).
  --long-transaction-sql SQL
                          Experimental (requires --experimental-pgrust; not
                          valid with --basebackup). Repeatable. Open one
                          background source psql session, run BEGIN plus these
                          SQL statements before pg_basebackup, and hold the
                          transaction open across backup and target capture.
                          --long-transaction-outcome controls its fate. Fails
                          if the session does not reach idle-in-transaction.
  --long-transaction-outcome MODE
                          abort (default), commit-before-target, or
                          commit-after-target. Requires --long-transaction-sql.
                          abort rolls back after verification (uncommitted
                          changes must be absent after PITR);
                          commit-before-target commits after a fresh backup and
                          before target capture (changes present);
                          commit-after-target commits after target capture
                          (changes excluded).
  --after-target-sql SQL  Experimental (requires --experimental-pgrust).
                          Repeatable. Run SQL on the source after the recovery
                          target is captured (after --target-time now's target
                          clock and marker transaction) to generate rows that
                          must be excluded from recovery. Mutates the source:
                          use only on a disposable drill source.
  --after-promote-sql SQL Experimental (requires --experimental-pgrust).
                          Repeatable. Run SQL against the recovered disposable
                          target after promotion and before verification (for
                          example to write new-timeline rows).
  --promote-archive DIR   Experimental (requires --experimental-pgrust).
                          Existing writable directory; the promoted disposable
                          target runs with archive_mode=on and archives its
                          new timeline's history file and WAL there. After
                          --after-promote-sql, a post-promotion marker
                          transaction is written and the promoted target
                          switches/waits for WAL archiving; `promoted_lsn` is
                          reported in PITR_DRILL_OK for a chained restore.
                          This writes only to DIR (never to --wal-archive
                          unless the caller passes the same directory).
  --switch-wal            Run pg_switch_wal() on the source after post-backup
                          SQL and wait for the completed segment to appear in
                          --wal-archive.
  --archive-wait SECONDS  Timeout waiting for switched WAL to be archived
                          (default 60).
  --verify-db NAME        Database to verify in the recovered cluster (default:
                          same as --source-db).

Target:
  --target-flavor native|pgrust
                          Restore target server flavor (default native).
                          pgrust is experimental and gated: requires
                          --experimental-pgrust and --target-pg-bin DIR. The
                          disposable copy is recovered by pgrust's own
                          postgres (pgrust self-restore); still not production
                          evidence.
  --target-pg-bin DIR     Directory with pgrust target binaries for
                          --target-flavor pgrust: postgres, psql (optional;
                          falls back to --pg-bin psql), and share/ (unless
                          --target-pgrust-sharedir or PGRUST_PGSHAREDIR is
                          given). Invalid with --target-flavor native.
  --target-pgrust-sharedir DIR
                          pgrust share tree (postgres.bki, timezone/) for the
                          pgrust restore target. Default: DIR/share beside
                          --target-pg-bin, then PGRUST_PGSHAREDIR.
  --port PORT             Disposable server port (default 55433; not 5432).
  --timeout SECONDS       Recovery/promotion timeout (default 300).
  --keep                  Keep the disposable run directory/logs after
                          shutdown for inspection.
  --dry-run, --check      Validate options, tools, source connection, archive
                          directory and target settings, then exit without
                          basebackup, source SQL, recovery or temp dirs.
  -h, --help              Show this help.

Notes:
  - The disposable cluster uses a private unix socket directory,
    listen_addresses='', and trust auth for the local postgres user.
  - The WAL archive is only read. The script never modifies the source except
    for explicitly requested --after-backup-sql and --switch-wal.
  - Recovery uses recovery.signal, restore_command reading --wal-archive,
    recovery_target_time/lsn, and recovery_target_action='promote'. Readiness
    requires pg_is_in_recovery() = false.
  - Table checksums sort md5(t::text) for the whole table; prefer small tables
    or --verify-sql for very large databases.
  - A pgrust restore target is started with PGRUST_PGSHAREDIR/PGRUST_TZDIR,
    RUST_MIN_STACK=33554432 (unless already set), a 60 MB stack limit, and
    -c io_method=sync -c max_stack_depth=60000; it still uses official PG18
    pg_basebackup/pg_verifybackup and the normal recovery.signal settings.
  - --concurrent-writer-sql, --after-target-sql, --after-promote-sql,
    --promote-archive, and --source-guc are experimental and require
    --experimental-pgrust. The concurrent writer runs
    in the background while a fresh pg_basebackup runs, stops before
    --after-backup-sql, and the drill fails unless at least one iteration
    commits during pg_basebackup. --after-target-sql runs after the target
    time/LSN is captured (for 'now', after the post-target marker
    transaction) so its rows should be excluded from recovery. --source-guc
    sets the named GUC for source psql sessions only (including post-target
    marker/target clocks); it is intended for experimental pgrust session
    options such as columnar by-reference archive parts.
  - --relocate-tablespaces maps every source tablespace with a non-empty
    location to <run-dir>/tablespaces/<oid> via pg_basebackup -T. This avoids
    pg_basebackup's refusal to reuse a live tablespace directory and keeps the
    restored tablespace copy disposable; pg_tablespace_location() on the
    recovered target reports the mapped directory. The source catalogue still
    records the original location, as in stock PostgreSQL base backups.
  - --long-transaction-sql uses a background psql session connected over the
    source socket/TCP with application_name=pitr_drill_long_tx. The script
    waits for pg_stat_activity state 'idle in transaction' at a marker query
    before starting pg_basebackup, then commits/rolls back via a FIFO. Cleanup
    terminates the session if the drill fails, aborting any open transaction.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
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

add_table() {
    if ! is_valid_table_name "$1"; then
        usage_error "invalid --table name '$1' (expected table or schema.table)"
    fi
    TABLES[TABLE_COUNT]=$1
    TABLE_COUNT=$((TABLE_COUNT + 1))
}

add_expect_rows() {
    local spec=$1 key val
    case "$spec" in
        *=*) ;;
        *) usage_error "--expect-rows expects TABLE=COUNT, got '$spec'" ;;
    esac
    key=${spec%%=*}
    val=${spec#*=}
    if ! is_valid_table_name "$key"; then
        usage_error "invalid table name in --expect-rows: '$key'"
    fi
    case "$val" in
        ''|*[!0-9]*) usage_error "--expect-rows count must be a non-negative integer: '$spec'" ;;
    esac
    EXPECT_ROWS_TABLES[EXPECT_ROWS_COUNT]=$key
    EXPECT_ROWS_COUNTS[EXPECT_ROWS_COUNT]=$val
    EXPECT_ROWS_COUNT=$((EXPECT_ROWS_COUNT + 1))
}

add_expect_checksum() {
    local spec=$1 key val
    local re='^[0-9a-fA-F]{32}$'
    case "$spec" in
        *=*) ;;
        *) usage_error "--expect-checksum expects TABLE=MD5, got '$spec'" ;;
    esac
    key=${spec%%=*}
    val=${spec#*=}
    if ! is_valid_table_name "$key"; then
        usage_error "invalid table name in --expect-checksum: '$key'"
    fi
    if [[ ! "$val" =~ $re ]]; then
        usage_error "--expect-checksum value must be 32 hex characters: '$spec'"
    fi
    EXPECT_CHECKSUM_TABLES[EXPECT_CHECKSUM_COUNT]=$key
    EXPECT_CHECKSUMS[EXPECT_CHECKSUM_COUNT]=$val
    EXPECT_CHECKSUM_COUNT=$((EXPECT_CHECKSUM_COUNT + 1))
}

add_verify_sql() {
    if [ -z "$1" ]; then
        usage_error "--verify-sql requires a non-empty SQL statement"
    fi
    VERIFY_SQLS[VERIFY_SQL_COUNT]=$1
    VERIFY_SQL_COUNT=$((VERIFY_SQL_COUNT + 1))
}

add_verify_extension() {
    local spec=$1 name version
    if [ -z "$spec" ]; then
        usage_error "--verify-extension requires a non-empty extension name"
    fi
    case "$spec" in
        *=*)
            name=${spec%%=*}
            version=${spec#*=}
            if [ -z "$version" ]; then
                usage_error "invalid --verify-extension version: empty version in '$spec'"
            fi
            ;;
        *)
            name=$spec
            version=""
            ;;
    esac
    if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
        usage_error "invalid --verify-extension name '$name' (expected extension name, optional =VERSION)"
    fi
    if [ -n "$version" ] && [[ ! "$version" =~ ^[A-Za-z0-9._-]+$ ]]; then
        usage_error "invalid --verify-extension version '$version' for '$name'"
    fi
    VERIFY_EXTENSIONS[VERIFY_EXTENSION_COUNT]=$name
    VERIFY_EXTENSION_VERSIONS[VERIFY_EXTENSION_COUNT]=$version
    VERIFY_EXTENSION_COUNT=$((VERIFY_EXTENSION_COUNT + 1))
}

add_after_backup_sql() {
    if [ -z "$1" ]; then
        usage_error "--after-backup-sql requires a non-empty SQL statement"
    fi
    AFTER_BACKUP_SQLS[AFTER_BACKUP_SQL_COUNT]=$1
    AFTER_BACKUP_SQL_COUNT=$((AFTER_BACKUP_SQL_COUNT + 1))
}

add_after_target_sql() {
    if [ -z "$1" ]; then
        usage_error "--after-target-sql requires a non-empty SQL statement"
    fi
    AFTER_TARGET_SQLS[AFTER_TARGET_SQL_COUNT]=$1
    AFTER_TARGET_SQL_COUNT=$((AFTER_TARGET_SQL_COUNT + 1))
}

add_after_promote_sql() {
    if [ -z "$1" ]; then
        usage_error "--after-promote-sql requires a non-empty SQL statement"
    fi
    AFTER_PROMOTE_SQLS[AFTER_PROMOTE_SQL_COUNT]=$1
    AFTER_PROMOTE_SQL_COUNT=$((AFTER_PROMOTE_SQL_COUNT + 1))
}

add_concurrent_writer_sql() {
    if [ -z "$1" ]; then
        usage_error "--concurrent-writer-sql requires a non-empty SQL statement"
    fi
    CONCURRENT_WRITER_SQLS[CONCURRENT_WRITER_SQL_COUNT]=$1
    CONCURRENT_WRITER_SQL_COUNT=$((CONCURRENT_WRITER_SQL_COUNT + 1))
}

add_long_transaction_sql() {
    if [ -z "$1" ]; then
        usage_error "--long-transaction-sql requires a non-empty SQL statement"
    fi
    LONG_TX_SQLS[LONG_TX_SQL_COUNT]=$1
    LONG_TX_SQL_COUNT=$((LONG_TX_SQL_COUNT + 1))
}

add_source_guc() {
    if [[ ! "$1" =~ $SOURCE_GUC_RE ]]; then
        usage_error "--source-guc expects NAME=VALUE without whitespace (got '$1')"
    fi
    SOURCE_GUCS[SOURCE_GUC_COUNT]=$1
    SOURCE_GUC_COUNT=$((SOURCE_GUC_COUNT + 1))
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
        --source-host)
            need_value "$1" "$#"
            SOURCE_HOST=$2
            shift 2
            ;;
        --source-host=*)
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
        --source-guc)
            need_value "$1" "$#"
            add_source_guc "$2"
            shift 2
            ;;
        --source-guc=*)
            add_source_guc "${1#*=}"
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
        --source-flavor)
            need_value "$1" "$#"
            SOURCE_FLAVOR=$2
            shift 2
            ;;
        --source-flavor=*)
            SOURCE_FLAVOR=${1#*=}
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
        --target-pg-bin)
            need_value "$1" "$#"
            TARGET_PG_BIN=$2
            shift 2
            ;;
        --target-pg-bin=*)
            TARGET_PG_BIN=${1#*=}
            shift
            ;;
        --target-pgrust-sharedir)
            need_value "$1" "$#"
            TARGET_PGRUST_SHAREDIR=$2
            shift 2
            ;;
        --target-pgrust-sharedir=*)
            TARGET_PGRUST_SHAREDIR=${1#*=}
            shift
            ;;
        --experimental-pgrust)
            EXPERIMENTAL_PGRUST=1
            shift
            ;;
        --wal-archive)
            need_value "$1" "$#"
            WAL_ARCHIVE=$2
            shift 2
            ;;
        --wal-archive=*)
            WAL_ARCHIVE=${1#*=}
            shift
            ;;
        --basebackup)
            need_value "$1" "$#"
            BASEBACKUP_DIR=$2
            shift 2
            ;;
        --basebackup=*)
            BASEBACKUP_DIR=${1#*=}
            shift
            ;;
        --target-time)
            need_value "$1" "$#"
            TARGET_TIME=$2
            shift 2
            ;;
        --target-time=*)
            TARGET_TIME=${1#*=}
            shift
            ;;
        --target-lsn)
            need_value "$1" "$#"
            TARGET_LSN=$2
            shift 2
            ;;
        --target-lsn=*)
            TARGET_LSN=${1#*=}
            shift
            ;;
        --target-timeline)
            need_value "$1" "$#"
            TARGET_TIMELINE=$2
            shift 2
            ;;
        --target-timeline=*)
            TARGET_TIMELINE=${1#*=}
            shift
            ;;
        --expect-timeline)
            need_value "$1" "$#"
            EXPECT_TIMELINE=$2
            shift 2
            ;;
        --expect-timeline=*)
            EXPECT_TIMELINE=${1#*=}
            shift
            ;;
        --after-promote-sql)
            need_value "$1" "$#"
            add_after_promote_sql "$2"
            shift 2
            ;;
        --after-promote-sql=*)
            add_after_promote_sql "${1#*=}"
            shift
            ;;
        --promote-archive)
            need_value "$1" "$#"
            PROMOTE_ARCHIVE=$2
            shift 2
            ;;
        --promote-archive=*)
            PROMOTE_ARCHIVE=${1#*=}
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
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --archive-wait)
            need_value "$1" "$#"
            ARCHIVE_WAIT=$2
            shift 2
            ;;
        --archive-wait=*)
            ARCHIVE_WAIT=${1#*=}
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
        --offline)
            OFFLINE=1
            shift
            ;;
        --switch-wal)
            SWITCH_WAL=1
            shift
            ;;
        --verify-db)
            need_value "$1" "$#"
            VERIFY_DB=$2
            shift 2
            ;;
        --verify-db=*)
            VERIFY_DB=${1#*=}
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
        --verify-extension)
            need_value "$1" "$#"
            add_verify_extension "$2"
            shift 2
            ;;
        --verify-extension=*)
            add_verify_extension "${1#*=}"
            shift
            ;;
        --after-backup-sql)
            need_value "$1" "$#"
            add_after_backup_sql "$2"
            shift 2
            ;;
        --after-backup-sql=*)
            add_after_backup_sql "${1#*=}"
            shift
            ;;
        --after-target-sql)
            need_value "$1" "$#"
            add_after_target_sql "$2"
            shift 2
            ;;
        --after-target-sql=*)
            add_after_target_sql "${1#*=}"
            shift
            ;;
        --concurrent-writer-sql)
            need_value "$1" "$#"
            add_concurrent_writer_sql "$2"
            shift 2
            ;;
        --concurrent-writer-sql=*)
            add_concurrent_writer_sql "${1#*=}"
            shift
            ;;
        --relocate-tablespaces)
            RELOCATE_TABLESPACES=1
            shift
            ;;
        --long-transaction-sql)
            need_value "$1" "$#"
            add_long_transaction_sql "$2"
            shift 2
            ;;
        --long-transaction-sql=*)
            add_long_transaction_sql "${1#*=}"
            shift
            ;;
        --long-transaction-outcome)
            need_value "$1" "$#"
            LONG_TX_OUTCOME=$2
            LONG_TX_OUTCOME_SET=1
            shift 2
            ;;
        --long-transaction-outcome=*)
            LONG_TX_OUTCOME=${1#*=}
            LONG_TX_OUTCOME_SET=1
            shift
            ;;
        --concurrent-writer-interval)
            need_value "$1" "$#"
            CONCURRENT_WRITER_INTERVAL=$2
            shift 2
            ;;
        --concurrent-writer-interval=*)
            CONCURRENT_WRITER_INTERVAL=${1#*=}
            shift
            ;;
        --concurrent-writer-max)
            need_value "$1" "$#"
            CONCURRENT_WRITER_MAX=$2
            shift 2
            ;;
        --concurrent-writer-max=*)
            CONCURRENT_WRITER_MAX=${1#*=}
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

[ -n "$WAL_ARCHIVE" ] || usage_error "missing --wal-archive DIR"
if [ -z "$TARGET_TIME" ] && [ -z "$TARGET_LSN" ]; then
    usage_error "one of --target-time TIME or --target-lsn LSN is required"
fi
if [ -n "$TARGET_TIME" ] && [ -n "$TARGET_LSN" ]; then
    usage_error "--target-time and --target-lsn are mutually exclusive"
fi
if [ "$TARGET_TIME" = now ] && [ "$SWITCH_WAL" -ne 1 ]; then
    usage_error "--target-time now requires --switch-wal (to archive the WAL record written after the captured target time)"
fi

case "$SOURCE_FLAVOR" in
    native|pgrust) ;;
    *) usage_error "--source-flavor must be native or pgrust" ;;
esac
case "$TARGET_FLAVOR" in
    native|pgrust) ;;
    *) usage_error "--target-flavor must be native or pgrust" ;;
esac
if [ "$TARGET_FLAVOR" = pgrust ] && [ -z "$TARGET_PG_BIN" ]; then
    usage_error "--target-flavor pgrust requires --target-pg-bin DIR"
fi
if [ "$TARGET_FLAVOR" = native ] && [ -n "$TARGET_PG_BIN" ]; then
    usage_error "--target-pg-bin requires --target-flavor pgrust (native uses --pg-bin)"
fi
if [ "$TARGET_FLAVOR" = native ] && [ -n "$TARGET_PGRUST_SHAREDIR" ]; then
    usage_error "--target-pgrust-sharedir requires --target-flavor pgrust"
fi
if [ "$SOURCE_FLAVOR" = pgrust ] || [ "$TARGET_FLAVOR" = pgrust ]; then
    if [ "$EXPERIMENTAL_PGRUST" -ne 1 ]; then
        if [ "$TARGET_FLAVOR" = pgrust ]; then
            printf '%s: error: pgrust restore target is gated: pgrust self-restore PITR is experimental, pgrust release tarballs do not ship pg_basebackup/pg_verifybackup/pg_ctl, and pgrust basebackup/recovery is not production-validated yet.\n' "$SCRIPT_NAME" >&2
            printf '%s:        Use the native PostgreSQL 18 reference drill (--target-flavor native, default), or pass --target-flavor pgrust --target-pg-bin DIR --experimental-pgrust to run the experimental pgrust self-restore drill.\n' "$SCRIPT_NAME" >&2
            printf '%s:        See docs/runbooks/backup-restore-pitr.md.\n' "$SCRIPT_NAME" >&2
        else
            printf '%s: error: pgrust-specific basebackup/PITR is gated: pgrust release tarballs do not ship pg_basebackup/pg_verifybackup/pg_ctl, and pgrust basebackup/recovery is not production-validated yet.\n' "$SCRIPT_NAME" >&2
            printf '%s:        Use the native PostgreSQL 18 reference drill (--source-flavor native, default), or pass --source-flavor pgrust --experimental-pgrust to run the experimental cross-check against a native PG18 disposable target.\n' "$SCRIPT_NAME" >&2
            printf '%s:        See docs/runbooks/backup-restore-pitr.md.\n' "$SCRIPT_NAME" >&2
        fi
        exit 3
    fi
elif [ "$EXPERIMENTAL_PGRUST" -eq 1 ]; then
    usage_error "--experimental-pgrust requires --source-flavor pgrust and/or --target-flavor pgrust"
fi

if [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ] || [ "$AFTER_TARGET_SQL_COUNT" -gt 0 ] || [ "$AFTER_PROMOTE_SQL_COUNT" -gt 0 ] || [ -n "$PROMOTE_ARCHIVE" ] || [ "$SOURCE_GUC_COUNT" -gt 0 ] || [ "$LONG_TX_SQL_COUNT" -gt 0 ] || [ "$LONG_TX_OUTCOME_SET" -eq 1 ]; then
    if [ "$EXPERIMENTAL_PGRUST" -ne 1 ]; then
        usage_error "--concurrent-writer-sql/--after-target-sql/--after-promote-sql/--promote-archive/--source-guc/--long-transaction-sql/--long-transaction-outcome are experimental and require --experimental-pgrust with a pgrust source/target"
    fi
fi
if [ "$OFFLINE" -eq 1 ]; then
    if [ -z "$BASEBACKUP_DIR" ]; then
        usage_error "--offline requires --basebackup DIR"
    fi
    if [ "$SOURCE_FLAVOR" = pgrust ] || [ "$TARGET_FLAVOR" = pgrust ]; then
        if [ "$SOURCE_FLAVOR" != pgrust ] || [ "$TARGET_FLAVOR" != pgrust ]; then
            usage_error "--offline requires matching source/target flavors: native/native or experimental pgrust/pgrust"
        fi
        if [ "$EXPERIMENTAL_PGRUST" -ne 1 ]; then
            usage_error "--offline pgrust self-restore requires --experimental-pgrust"
        fi
    elif [ "$EXPERIMENTAL_PGRUST" -eq 1 ]; then
        usage_error "--offline cannot be combined with --experimental-pgrust"
    fi
    if [ "$AFTER_BACKUP_SQL_COUNT" -gt 0 ] || [ "$AFTER_TARGET_SQL_COUNT" -gt 0 ] || [ "$AFTER_PROMOTE_SQL_COUNT" -gt 0 ] || [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ] || [ "$LONG_TX_SQL_COUNT" -gt 0 ] || [ "$SOURCE_GUC_COUNT" -gt 0 ] || [ "$RELOCATE_TABLESPACES" -eq 1 ] || [ -n "$PROMOTE_ARCHIVE" ] || [ "$SWITCH_WAL" -eq 1 ]; then
        usage_error "--offline cannot be combined with source-querying or source-mutating options (--after-backup-sql/--after-target-sql/--after-promote-sql/--concurrent-writer-sql/--long-transaction-sql/--source-guc/--relocate-tablespaces/--promote-archive/--switch-wal)"
    fi
fi
if [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ] && [ -n "$BASEBACKUP_DIR" ]; then
    usage_error "--concurrent-writer-sql requires a fresh pg_basebackup and cannot be combined with --basebackup"
fi
if [ "$RELOCATE_TABLESPACES" -eq 1 ] && [ -n "$BASEBACKUP_DIR" ]; then
    usage_error "--relocate-tablespaces requires a fresh pg_basebackup and cannot be combined with --basebackup"
fi
case "$LONG_TX_OUTCOME" in
    abort|commit-before-target|commit-after-target) ;;
    *) usage_error "--long-transaction-outcome must be abort, commit-before-target, or commit-after-target, got '$LONG_TX_OUTCOME'" ;;
esac
if [ "$LONG_TX_OUTCOME_SET" -eq 1 ] && [ "$LONG_TX_SQL_COUNT" -eq 0 ]; then
    usage_error "--long-transaction-outcome requires --long-transaction-sql"
fi
if [ "$LONG_TX_SQL_COUNT" -gt 0 ] && [ -n "$BASEBACKUP_DIR" ]; then
    usage_error "--long-transaction-sql requires a fresh pg_basebackup and cannot be combined with --basebackup"
fi
interval_re='^[0-9]+(\.[0-9]+)?$'
if [[ ! "$CONCURRENT_WRITER_INTERVAL" =~ $interval_re ]]; then
    usage_error "--concurrent-writer-interval must be a non-negative number of seconds, got '$CONCURRENT_WRITER_INTERVAL'"
fi
case "$CONCURRENT_WRITER_MAX" in
    ''|*[!0-9]*) usage_error "--concurrent-writer-max must be a positive integer, got '$CONCURRENT_WRITER_MAX'" ;;
esac
if [ "$CONCURRENT_WRITER_MAX" -lt 1 ]; then
    usage_error "--concurrent-writer-max must be >= 1"
fi

case "$SOURCE_PORT" in
    ''|*[!0-9]*) usage_error "--source-port must be a positive integer" ;;
esac
if [ "$SOURCE_PORT" -lt 1 ] || [ "$SOURCE_PORT" -gt 65535 ]; then
    usage_error "--source-port must be between 1 and 65535"
fi
case "$PORT" in
    ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
esac
if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    usage_error "--port must be between 1 and 65535"
fi
if [ "$PORT" -eq 5432 ]; then
    usage_error "--port must not be the default PostgreSQL port 5432"
fi
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be >= 1"
fi
case "$ARCHIVE_WAIT" in
    ''|*[!0-9]*) usage_error "--archive-wait must be a positive integer" ;;
esac
if [ "$ARCHIVE_WAIT" -lt 1 ]; then
    usage_error "--archive-wait must be >= 1"
fi

if [ -n "$TARGET_LSN" ]; then
    lsn_re='^[0-9A-Fa-f]+/[0-9A-Fa-f]+$'
    if [[ ! "$TARGET_LSN" =~ $lsn_re ]]; then
        usage_error "--target-lsn must look like X/Y (hex LSN), got '$TARGET_LSN'"
    fi
fi
if [ -n "$TARGET_TIMELINE" ]; then
    case "$TARGET_TIMELINE" in
        latest) ;;
        *)
            case "$TARGET_TIMELINE" in
                ''|*[!0-9]*) usage_error "--target-timeline must be latest or a positive integer, got '$TARGET_TIMELINE'" ;;
            esac
            if [ "$TARGET_TIMELINE" -lt 1 ]; then
                usage_error "--target-timeline must be latest or a positive integer, got '$TARGET_TIMELINE'"
            fi
            ;;
    esac
fi
if [ -n "$EXPECT_TIMELINE" ]; then
    case "$EXPECT_TIMELINE" in
        ''|*[!0-9]*) usage_error "--expect-timeline must be a positive integer, got '$EXPECT_TIMELINE'" ;;
    esac
    if [ "$EXPECT_TIMELINE" -lt 1 ]; then
        usage_error "--expect-timeline must be a positive integer, got '$EXPECT_TIMELINE'"
    fi
fi
if [ -n "$TARGET_TIME" ] && [ "$TARGET_TIME" != now ]; then
    case "$TARGET_TIME" in
        *$'\n'*) usage_error "--target-time must not contain newlines" ;;
    esac
fi

if [ "$TABLE_COUNT" -eq 0 ] && [ "$VERIFY_SQL_COUNT" -eq 0 ]; then
    usage_error "at least one --verify-sql or --table is required to validate the PITR drill"
fi

if [ -z "$VERIFY_DB" ]; then
    VERIFY_DB=$SOURCE_DB
fi

table_in_list() {
    local needle=$1 i=0
    while [ "$i" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$i]}" = "$needle" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

i=0
while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
    if ! table_in_list "${EXPECT_ROWS_TABLES[$i]}"; then
        usage_error "--expect-rows references table '${EXPECT_ROWS_TABLES[$i]}' that is not listed with --table"
    fi
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
    if ! table_in_list "${EXPECT_CHECKSUM_TABLES[$i]}"; then
        usage_error "--expect-checksum references table '${EXPECT_CHECKSUM_TABLES[$i]}' that is not listed with --table"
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

if [ ! -d "$WAL_ARCHIVE" ]; then
    die "WAL archive directory does not exist: $WAL_ARCHIVE"
fi
if [ ! -r "$WAL_ARCHIVE" ]; then
    die "WAL archive directory is not readable: $WAL_ARCHIVE"
fi
if [ -z "$(find "$WAL_ARCHIVE" -maxdepth 1 -type f -name '0000000*' -print -quit 2>/dev/null)" ]; then
    die "no archived WAL segment files (0000000*) found in: $WAL_ARCHIVE"
fi
WAL_ARCHIVE_CANON=$(cd "$WAL_ARCHIVE" && pwd -P) || die "cannot resolve WAL archive directory"
WAL_ARCHIVE=$WAL_ARCHIVE_CANON

if [ -n "$PROMOTE_ARCHIVE" ]; then
    if [ ! -d "$PROMOTE_ARCHIVE" ]; then
        die "--promote-archive directory does not exist: $PROMOTE_ARCHIVE"
    fi
    if [ ! -w "$PROMOTE_ARCHIVE" ]; then
        die "--promote-archive directory is not writable: $PROMOTE_ARCHIVE"
    fi
    PROMOTE_ARCHIVE_CANON=$(cd "$PROMOTE_ARCHIVE" && pwd -P) || die "cannot resolve --promote-archive directory"
    PROMOTE_ARCHIVE=$PROMOTE_ARCHIVE_CANON
fi

if [ -n "$BASEBACKUP_DIR" ]; then
    if [ ! -d "$BASEBACKUP_DIR" ]; then
        die "--basebackup directory does not exist: $BASEBACKUP_DIR"
    fi
    if [ ! -r "$BASEBACKUP_DIR" ]; then
        die "--basebackup directory is not readable: $BASEBACKUP_DIR"
    fi
    for required in PG_VERSION backup_label backup_manifest; do
        if [ ! -e "$BASEBACKUP_DIR/$required" ]; then
            die "--basebackup directory is missing $required (need a plain-format pg_basebackup with manifest): $BASEBACKUP_DIR"
        fi
    done
    BASEBACKUP_CANON=$(cd "$BASEBACKUP_DIR" && pwd -P) || die "cannot resolve --basebackup directory"
    BASEBACKUP_DIR=$BASEBACKUP_CANON
fi

# --- Resolve and validate tools --------------------------------------------

resolve_tool() {
    local tool=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). pgrust release tarballs do not ship pg_basebackup or pg_verifybackup; point PG_BIN/--pg-bin at official PostgreSQL 18 server+client binaries."
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 server+client binaries or set PG_BIN/--pg-bin. pgrust does not ship pg_basebackup/pg_verifybackup."
        fi
        printf '%s\n' "$path"
    fi
}

check_pg_major() {
    local label=$1
    local tool=$2
    local version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        die "failed to run '$tool --version' for $label"
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        die "could not parse PostgreSQL major version for $label: $version_line"
    fi
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$label must be PostgreSQL $REQUIRED_PG_MAJOR (found major $major: $version_line)"
    fi
}

PG_BASEBACKUP_BIN=""
if [ "$OFFLINE" -eq 0 ]; then
    PG_BASEBACKUP_BIN=$(resolve_tool pg_basebackup)
    check_pg_major pg_basebackup "$PG_BASEBACKUP_BIN"
fi
PG_VERIFYBACKUP_BIN=$(resolve_tool pg_verifybackup)
PSQL_BIN=$(resolve_tool psql)
check_pg_major pg_verifybackup "$PG_VERIFYBACKUP_BIN"
check_pg_major psql "$PSQL_BIN"

TARGET_POSTGRES_BIN=""
TARGET_PSQL_BIN=""
TARGET_PGRUST_TZDIR=""
if [ "$TARGET_FLAVOR" = native ]; then
    POSTGRES_BIN=$(resolve_tool postgres)
    check_pg_major postgres "$POSTGRES_BIN"
    TARGET_POSTGRES_BIN=$POSTGRES_BIN
    TARGET_PSQL_BIN=$PSQL_BIN
else
    if [ ! -d "$TARGET_PG_BIN" ]; then
        die "--target-pg-bin directory does not exist: $TARGET_PG_BIN"
    fi
    TARGET_PG_BIN=$(cd "$TARGET_PG_BIN" && pwd -P) || die "cannot resolve --target-pg-bin directory"
    TARGET_POSTGRES_BIN="${TARGET_PG_BIN%/}/postgres"
    if [ ! -x "$TARGET_POSTGRES_BIN" ]; then
        die "--target-flavor pgrust requires an executable postgres binary at: $TARGET_POSTGRES_BIN"
    fi
    check_pg_major "pgrust target postgres" "$TARGET_POSTGRES_BIN"
    if ! TARGET_VERSION_LINE=$("$TARGET_POSTGRES_BIN" --version 2>/dev/null); then
        die "failed to run '$TARGET_POSTGRES_BIN --version' for pgrust target postgres"
    fi
    case "$TARGET_VERSION_LINE" in
        *pgrust*|*PGRUST*) ;;
        *)
            die "--target-flavor pgrust requires the target postgres binary to report pgrust, got: $TARGET_VERSION_LINE"
            ;;
    esac
    if [ -x "${TARGET_PG_BIN%/}/psql" ]; then
        TARGET_PSQL_BIN="${TARGET_PG_BIN%/}/psql"
        check_pg_major "pgrust target psql" "$TARGET_PSQL_BIN"
    else
        TARGET_PSQL_BIN=$PSQL_BIN
    fi
    if [ -n "$TARGET_PGRUST_SHAREDIR" ]; then
        if [ ! -d "$TARGET_PGRUST_SHAREDIR" ]; then
            die "--target-pgrust-sharedir directory does not exist: $TARGET_PGRUST_SHAREDIR"
        fi
        TARGET_PGRUST_SHAREDIR=$(cd "$TARGET_PGRUST_SHAREDIR" && pwd -P) || die "cannot resolve --target-pgrust-sharedir directory"
    elif [ -n "${PGRUST_PGSHAREDIR:-}" ]; then
        if [ ! -d "$PGRUST_PGSHAREDIR" ]; then
            die "PGRUST_PGSHAREDIR directory does not exist: $PGRUST_PGSHAREDIR"
        fi
        TARGET_PGRUST_SHAREDIR=$(cd "$PGRUST_PGSHAREDIR" && pwd -P) || die "cannot resolve PGRUST_PGSHAREDIR directory"
    elif [ -f "${TARGET_PG_BIN%/}/share/postgres.bki" ]; then
        TARGET_PGRUST_SHAREDIR=$(cd "${TARGET_PG_BIN%/}/share" && pwd -P) || die "cannot resolve pgrust target share directory"
    else
        die "--target-flavor pgrust requires a pgrust share tree: pass --target-pgrust-sharedir DIR, set PGRUST_PGSHAREDIR, or place share/postgres.bki beside --target-pg-bin"
    fi
    if [ ! -f "$TARGET_PGRUST_SHAREDIR/postgres.bki" ]; then
        die "pgrust target share directory is missing postgres.bki: $TARGET_PGRUST_SHAREDIR"
    fi
    if [ -n "${PGRUST_TZDIR:-}" ]; then
        if [ ! -d "$PGRUST_TZDIR" ]; then
            die "PGRUST_TZDIR directory does not exist: $PGRUST_TZDIR"
        fi
        TARGET_PGRUST_TZDIR=$(cd "$PGRUST_TZDIR" && pwd -P) || die "cannot resolve PGRUST_TZDIR directory"
    elif [ -d "$TARGET_PGRUST_SHAREDIR/timezone" ]; then
        TARGET_PGRUST_TZDIR="$TARGET_PGRUST_SHAREDIR/timezone"
    else
        die "pgrust target share directory is missing timezone/ (set PGRUST_TZDIR to a timezone data directory): $TARGET_PGRUST_SHAREDIR"
    fi
fi

# --- Validate source connection --------------------------------------------

SOURCE_CONN_ARGS=(-h "$SOURCE_HOST" -p "$SOURCE_PORT" -U "$SOURCE_USER")

source_psql() {
    local psql_opts="${PGOPTIONS:-}" i=0
    while [ "$i" -lt "$SOURCE_GUC_COUNT" ]; do
        if [ -n "$psql_opts" ]; then
            psql_opts="$psql_opts -c ${SOURCE_GUCS[$i]}"
        else
            psql_opts="-c ${SOURCE_GUCS[$i]}"
        fi
        i=$((i + 1))
    done
    if [ -n "$psql_opts" ]; then
        PGOPTIONS="$psql_opts" "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 ${SOURCE_CONN_ARGS[@]+"${SOURCE_CONN_ARGS[@]}"} -d "$SOURCE_DB" "$@"
    else
        "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 ${SOURCE_CONN_ARGS[@]+"${SOURCE_CONN_ARGS[@]}"} -d "$SOURCE_DB" "$@"
    fi
}

if [ "$OFFLINE" -eq 1 ]; then
    SOURCE_VERSION_NUM="offline"
    SOURCE_VERSION="offline-artifact-drill"
    SOURCE_WAL_LEVEL="offline"
    SOURCE_ARCHIVE_MODE="offline"
    if [ "$SOURCE_FLAVOR" = pgrust ] || [ "$TARGET_FLAVOR" = pgrust ]; then
        warn "experimental pgrust offline self-restore enabled: pgrust basebackup/PITR and pgrust self-restore are not production-validated"
    fi
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        warn "experimental pgrust restore target enabled: pgrust self-restore PITR with '$TARGET_POSTGRES_BIN' is not production-validated and is not evidence of production PITR readiness"
    fi
else
SOURCE_META=""
if ! SOURCE_META=$(source_psql -At -F '|' \
        -c "SELECT current_setting('server_version_num'), current_setting('wal_level'), current_setting('archive_mode'), current_setting('max_connections'), current_setting('max_worker_processes'), current_setting('max_wal_senders'), current_setting('max_prepared_transactions'), current_setting('max_locks_per_transaction'), version()" 2>/dev/null); then
    die "cannot connect to source database '$SOURCE_DB' at $SOURCE_HOST:$SOURCE_PORT as '$SOURCE_USER' (check connection and PGPASSWORD/PGPASSFILE/--password-file). Connection test failed."
fi
SOURCE_VERSION_NUM=${SOURCE_META%%|*}
SOURCE_REST=${SOURCE_META#*|}
SOURCE_WAL_LEVEL=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_ARCHIVE_MODE=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_MAX_CONNECTIONS=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_MAX_WORKER_PROCESSES=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_MAX_WAL_SENDERS=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_MAX_PREPARED_TRANSACTIONS=${SOURCE_REST%%|*}
SOURCE_REST=${SOURCE_REST#*|}
SOURCE_MAX_LOCKS_PER_TRANSACTION=${SOURCE_REST%%|*}
SOURCE_VERSION=${SOURCE_REST#*|}
SOURCE_VERSION=$(printf '%s' "$SOURCE_VERSION" | tr '\n' ' ')

source_require_nonneg_int() {
    local name=$1 value=$2
    case "$value" in
        ''|*[!0-9]*) die "source returned non-numeric $name: '$value'" ;;
    esac
}
source_require_nonneg_int max_connections "$SOURCE_MAX_CONNECTIONS"
source_require_nonneg_int max_worker_processes "$SOURCE_MAX_WORKER_PROCESSES"
source_require_nonneg_int max_wal_senders "$SOURCE_MAX_WAL_SENDERS"
source_require_nonneg_int max_prepared_transactions "$SOURCE_MAX_PREPARED_TRANSACTIONS"
source_require_nonneg_int max_locks_per_transaction "$SOURCE_MAX_LOCKS_PER_TRANSACTION"

case "$SOURCE_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *)
        die "source server is not PostgreSQL 18 compatible (server_version_num='$SOURCE_VERSION_NUM')"
        ;;
esac
case "$SOURCE_WAL_LEVEL" in
    replica|logical) ;;
    *) die "source wal_level is '$SOURCE_WAL_LEVEL'; pg_basebackup/PITR requires wal_level=replica or logical" ;;
esac
case "$SOURCE_ARCHIVE_MODE" in
    on|always) ;;
    *) warn "source archive_mode is '$SOURCE_ARCHIVE_MODE'; --wal-archive must still be populated by some mechanism for PITR" ;;
esac

case "$SOURCE_VERSION" in
    *pgrust*|*PGRUST*)
        if [ "$SOURCE_FLAVOR" = native ]; then
            die "source reports a pgrust server version but --source-flavor is native; use --source-flavor pgrust --experimental-pgrust to run the explicitly gated experimental cross-check, or point at a native PostgreSQL 18 source"
        fi
        ;;
    *)
        if [ "$SOURCE_FLAVOR" = pgrust ]; then
            warn "source does not appear to be pgrust (version: $SOURCE_VERSION); continuing with --source-flavor pgrust --experimental-pgrust"
        fi
        ;;
esac
if [ "$SOURCE_FLAVOR" = pgrust ]; then
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        warn "experimental pgrust source and target path enabled: pgrust basebackup/PITR and pgrust self-restore are not production-validated"
    else
        warn "experimental pgrust source path enabled: pgrust basebackup/PITR is not production-validated; restore target is a native PostgreSQL 18 disposable cluster"
    fi
fi
if [ "$TARGET_FLAVOR" = pgrust ]; then
    warn "experimental pgrust restore target enabled: pgrust self-restore PITR with '$TARGET_POSTGRES_BIN' is not production-validated and is not evidence of production PITR readiness"
fi
fi

if [ "$RELOCATE_TABLESPACES" -eq 1 ]; then
    if ! TS_LIST_OUT=$(source_psql -At -F '|' \
            -c "SELECT oid, pg_tablespace_location(oid) FROM pg_tablespace WHERE pg_tablespace_location(oid) <> '' ORDER BY oid" 2>/dev/null); then
        die "failed to query source tablespaces for --relocate-tablespaces"
    fi
    if [ -n "$TS_LIST_OUT" ]; then
        while IFS='|' read -r ts_oid ts_loc; do
            [ -n "$ts_oid" ] || continue
            case "$ts_oid" in
                ''|*[!0-9]*) die "source returned non-numeric tablespace oid: '$ts_oid'" ;;
            esac
            [ -n "$ts_loc" ] || continue
            case "$ts_loc" in
                /*) ;;
                *) die "source tablespace $ts_oid location is not absolute: '$ts_loc'" ;;
            esac
            TS_OIDS[TS_COUNT]=$ts_oid
            TS_LOCS[TS_COUNT]=$ts_loc
            TS_COUNT=$((TS_COUNT + 1))
        done <<EOF
$TS_LIST_OUT
EOF
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK"
    if [ "$OFFLINE" -eq 1 ]; then
        info "dry-run: source=offline basebackup=$BASEBACKUP_DIR wal_level=n/a archive_mode=n/a source_flavor=$SOURCE_FLAVOR target_flavor=$TARGET_FLAVOR"
    else
        info "dry-run: source=$SOURCE_FLAVOR $SOURCE_HOST:$SOURCE_PORT/$SOURCE_DB user=$SOURCE_USER wal_level=$SOURCE_WAL_LEVEL archive_mode=$SOURCE_ARCHIVE_MODE"
    fi
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        info "dry-run: target_flavor=pgrust target_bin=$TARGET_POSTGRES_BIN target_psql=$TARGET_PSQL_BIN target_sharedir=$TARGET_PGRUST_SHAREDIR target_tzdir=$TARGET_PGRUST_TZDIR"
    fi
    if [ -n "$BASEBACKUP_DIR" ] && [ "$OFFLINE" -eq 1 ] && [ "$TARGET_FLAVOR" = pgrust ]; then
        info "dry-run: would reuse existing basebackup and run experimental pgrust self-restore (no source connection): $BASEBACKUP_DIR"
    elif [ -n "$BASEBACKUP_DIR" ]; then
        info "dry-run: would reuse and pg_verifybackup existing basebackup: $BASEBACKUP_DIR"
    else
        info "dry-run: would run pg_basebackup -X stream into a disposable data dir"
    fi
    info "dry-run: wal_archive=$WAL_ARCHIVE"
    if [ -n "$TARGET_TIME" ]; then
        info "dry-run: target_time=$TARGET_TIME"
    else
        info "dry-run: target_lsn=$TARGET_LSN"
    fi
    if [ -n "$TARGET_TIMELINE" ]; then
        info "dry-run: target_timeline=$TARGET_TIMELINE"
    fi
    if [ -n "$EXPECT_TIMELINE" ]; then
        info "dry-run: would expect promoted timeline=$EXPECT_TIMELINE"
    fi
    if [ "$SOURCE_GUC_COUNT" -gt 0 ]; then
        i=0
        while [ "$i" -lt "$SOURCE_GUC_COUNT" ]; do
            info "dry-run: would set source session GUC ${SOURCE_GUCS[$i]}"
            i=$((i + 1))
        done
    fi
    if [ "$VERIFY_EXTENSION_COUNT" -gt 0 ]; then
        i=0
        while [ "$i" -lt "$VERIFY_EXTENSION_COUNT" ]; do
            if [ -n "${VERIFY_EXTENSION_VERSIONS[$i]}" ]; then
                info "dry-run: would verify extension ${VERIFY_EXTENSIONS[$i]}=${VERIFY_EXTENSION_VERSIONS[$i]}"
            else
                info "dry-run: would verify extension ${VERIFY_EXTENSIONS[$i]}"
            fi
            i=$((i + 1))
        done
    fi
    if [ "$AFTER_BACKUP_SQL_COUNT" -gt 0 ]; then
        info "dry-run: would run $AFTER_BACKUP_SQL_COUNT --after-backup-sql statement(s) on source (not run in dry-run)"
    fi
    if [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ]; then
        info "dry-run: would run $CONCURRENT_WRITER_SQL_COUNT concurrent writer SQL statement(s) in a loop during fresh pg_basebackup (interval=${CONCURRENT_WRITER_INTERVAL}s max=${CONCURRENT_WRITER_MAX}; not run in dry-run)"
    fi
    if [ "$AFTER_TARGET_SQL_COUNT" -gt 0 ]; then
        info "dry-run: would run $AFTER_TARGET_SQL_COUNT --after-target-sql statement(s) on source after target capture (not run in dry-run)"
    fi
    if [ "$RELOCATE_TABLESPACES" -eq 1 ]; then
        info "dry-run: would relocate $TS_COUNT source tablespace(s) under the disposable run dir via pg_basebackup -T"
        i=0
        while [ "$i" -lt "$TS_COUNT" ]; do
            info "dry-run: tablespace ${TS_OIDS[$i]} ${TS_LOCS[$i]} -> <run-dir>/tablespaces/${TS_OIDS[$i]}"
            i=$((i + 1))
        done
    fi
    if [ "$LONG_TX_SQL_COUNT" -gt 0 ]; then
        info "dry-run: would hold $LONG_TX_SQL_COUNT long-running transaction SQL statement(s) in a background source session across pg_basebackup (outcome=$LONG_TX_OUTCOME; not run in dry-run)"
    fi
    if [ "$AFTER_PROMOTE_SQL_COUNT" -gt 0 ]; then
        info "dry-run: would run $AFTER_PROMOTE_SQL_COUNT --after-promote-sql statement(s) on the recovered target after promotion (not run in dry-run)"
    fi
    if [ -n "$PROMOTE_ARCHIVE" ]; then
        info "dry-run: would archive promoted target timeline history/WAL into $PROMOTE_ARCHIVE and report promoted_lsn"
    fi
    if [ "$SWITCH_WAL" -eq 1 ]; then
        info "dry-run: would call pg_switch_wal() and wait up to ${ARCHIVE_WAIT}s for archiving"
    fi
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        info "dry-run: would start disposable pgrust recovery target on port $PORT, recover, verify in database '$VERIFY_DB', then clean up"
    else
        info "dry-run: would start disposable PostgreSQL 18 on port $PORT, recover, verify in database '$VERIFY_DB', then clean up"
    fi
    exit 0
fi

# --- Cleanup ----------------------------------------------------------------

# shellcheck disable=SC2329
stop_local_server() {
    local i=0
    if [ -n "${SERVER_PID:-}" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -INT "$SERVER_PID" 2>/dev/null || true
        while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -TERM "$SERVER_PID" 2>/dev/null || true
            sleep 1
        fi
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -KILL "$SERVER_PID" 2>/dev/null || true
        fi
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    SERVER_PID=""
}

stop_concurrent_writer() {
    local i=0 rc=0
    if [ -n "${WRITER_PID:-}" ]; then
        if [ -n "${WRITER_STOP_FILE:-}" ]; then
            : > "$WRITER_STOP_FILE" 2>/dev/null || true
        fi
        while kill -0 "$WRITER_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$WRITER_PID" 2>/dev/null; then
            kill -TERM "$WRITER_PID" 2>/dev/null || true
            sleep 0.2
        fi
        if kill -0 "$WRITER_PID" 2>/dev/null; then
            kill -KILL "$WRITER_PID" 2>/dev/null || true
        fi
        wait "$WRITER_PID" 2>/dev/null || rc=$?
        WRITER_EXIT_STATUS=$rc
        WRITER_PID=""
    fi
}

# shellcheck disable=SC2329
stop_long_transaction() {
    local i=0
    if [ "${LONG_TX_FD_OPEN:-0}" -eq 1 ]; then
        exec 9>&- 2>/dev/null || true
        LONG_TX_FD_OPEN=0
    fi
    if [ -n "${LONG_TX_PID:-}" ]; then
        while kill -0 "$LONG_TX_PID" 2>/dev/null && [ "$i" -lt 20 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$LONG_TX_PID" 2>/dev/null; then
            kill -TERM "$LONG_TX_PID" 2>/dev/null || true
            sleep 0.2
        fi
        if kill -0 "$LONG_TX_PID" 2>/dev/null; then
            kill -KILL "$LONG_TX_PID" 2>/dev/null || true
        fi
        wait "$LONG_TX_PID" 2>/dev/null || true
        LONG_TX_PID=""
    fi
}

wait_long_tx_state() {
    local expect=$1 desc=$2 i=0 state max
    max=$((TIMEOUT * 5))
    while [ "$i" -lt "$max" ]; do
        if ! kill -0 "$LONG_TX_PID" 2>/dev/null; then
            tail -n 40 "$LONG_TX_LOG" >&2 || true
            die "long-running transaction session exited before $desc"
        fi
        state=$(source_psql -At -c "SELECT coalesce(state, '') || '|' || coalesce(query, '') FROM pg_stat_activity WHERE application_name = '$LONG_TX_APPNAME' ORDER BY pid LIMIT 1" 2>/dev/null || true)
        case "$state" in
            *"$expect"*)
                return 0
                ;;
        esac
        sleep 0.2
        i=$((i + 1))
    done
    tail -n 40 "$LONG_TX_LOG" >&2 || true
    die "timed out waiting for long-running transaction session to reach: $desc"
}

start_long_transaction() {
    local fifo="$RUN_DIR/long-transaction.fifo" log="$RUN_DIR/long-transaction.log" i=0
    LONG_TX_FIFO=$fifo
    LONG_TX_LOG=$log
    rm -f -- "$LONG_TX_FIFO"
    if ! mkfifo -- "$LONG_TX_FIFO"; then
        die "cannot create long-running transaction fifo: $LONG_TX_FIFO"
    fi
    (
        PGAPPNAME="$LONG_TX_APPNAME" source_psql -X -A -t -v ON_ERROR_STOP=1 -f - <"$LONG_TX_FIFO"
    ) >"$LONG_TX_LOG" 2>&1 &
    LONG_TX_PID=$!
    if ! exec 9>"$LONG_TX_FIFO"; then
        die "cannot open long-running transaction fifo for writing: $LONG_TX_FIFO"
    fi
    LONG_TX_FD_OPEN=1
    printf 'BEGIN;\n' >&9
    while [ "$i" -lt "$LONG_TX_SQL_COUNT" ]; do
        printf '%s\n' "${LONG_TX_SQLS[$i]}" >&9
        i=$((i + 1))
    done
    printf "SELECT '%s';\n" "$LONG_TX_READY_MARKER" >&9
    wait_long_tx_state "idle in transaction|SELECT '$LONG_TX_READY_MARKER'" "idle in transaction after running $LONG_TX_SQL_COUNT SQL statement(s)"
    info "holding uncommitted long-running transaction open on source ($LONG_TX_SQL_COUNT SQL statement(s), outcome=$LONG_TX_OUTCOME)"
}

send_long_transaction_command() {
    local cmd=$1 desc=$2
    printf '%s;\n' "$cmd" >&9
    wait_long_tx_state "idle|$cmd" "$desc"
}

close_long_transaction() {
    local i=0
    if [ "${LONG_TX_FD_OPEN:-0}" -eq 1 ]; then
        printf '\\q\n' >&9 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
        LONG_TX_FD_OPEN=0
    fi
    if [ -n "${LONG_TX_PID:-}" ]; then
        while kill -0 "$LONG_TX_PID" 2>/dev/null && [ "$i" -lt 30 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$LONG_TX_PID" 2>/dev/null; then
            kill -TERM "$LONG_TX_PID" 2>/dev/null || true
            sleep 0.2
        fi
        if kill -0 "$LONG_TX_PID" 2>/dev/null; then
            kill -KILL "$LONG_TX_PID" 2>/dev/null || true
        fi
        wait "$LONG_TX_PID" 2>/dev/null || true
        LONG_TX_PID=""
    fi
}

start_concurrent_writer() {
    local interval=$1
    WRITER_STOP_FILE="$RUN_DIR/concurrent-writer.stop"
    WRITER_STATUS_FILE="$RUN_DIR/concurrent-writer.status"
    WRITER_COUNT_FILE="$RUN_DIR/concurrent-writer.count"
    WRITER_LOG="$RUN_DIR/concurrent-writer.log"
    rm -f -- "$WRITER_STOP_FILE" "$WRITER_STATUS_FILE" "$WRITER_COUNT_FILE.tmp" "$WRITER_COUNT_FILE"
    printf '0\n' > "$WRITER_COUNT_FILE"
    WRITER_EXIT_STATUS=0
    (
        iter=0
        while [ ! -e "$WRITER_STOP_FILE" ] && [ "$iter" -lt "$CONCURRENT_WRITER_MAX" ]; do
            j=0
            while [ "$j" -lt "$CONCURRENT_WRITER_SQL_COUNT" ]; do
                if ! source_psql -At -c "${CONCURRENT_WRITER_SQLS[$j]}" >/dev/null; then
                    printf 'failed sql #%s\n' "$((j + 1))" > "$WRITER_STATUS_FILE.tmp"
                    mv -- "$WRITER_STATUS_FILE.tmp" "$WRITER_STATUS_FILE"
                    exit 1
                fi
                j=$((j + 1))
            done
            iter=$((iter + 1))
            printf '%s\n' "$iter" > "$WRITER_COUNT_FILE.tmp"
            mv -- "$WRITER_COUNT_FILE.tmp" "$WRITER_COUNT_FILE"
            sleep "$interval"
        done
        printf 'ok\n' > "$WRITER_STATUS_FILE.tmp"
        mv -- "$WRITER_STATUS_FILE.tmp" "$WRITER_STATUS_FILE"
    ) >"$WRITER_LOG" 2>&1 &
    WRITER_PID=$!
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_concurrent_writer
    stop_long_transaction
    stop_local_server
    if [ -n "${RUN_DIR:-}" ]; then
        if [ "$KEEP" -eq 1 ]; then
            info "keeping disposable PITR run directory/logs: $RUN_DIR"
        else
            rm -rf -- "$RUN_DIR"
        fi
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Prepare disposable work dir and base backup ---------------------------

RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-drill.XXXXXX") || die "cannot create temporary directory"
DATA_DIR="$RUN_DIR/data"
SOCKET_DIR="$RUN_DIR/socket"
SERVER_LOG="$RUN_DIR/postgres.log"
mkdir -p -- "$SOCKET_DIR" || die "cannot create socket directory"

if [ "$LONG_TX_SQL_COUNT" -gt 0 ]; then
    info "starting background long-running transaction on source ($LONG_TX_SQL_COUNT SQL statement(s), outcome=$LONG_TX_OUTCOME)"
    start_long_transaction
fi

if [ -n "$BASEBACKUP_DIR" ]; then
    info "copying existing base backup into disposable work dir"
    mkdir -p -- "$DATA_DIR" || die "cannot create data directory"
    if ! cp -a "$BASEBACKUP_DIR/." "$DATA_DIR/"; then
        die "failed to copy base backup from $BASEBACKUP_DIR"
    fi
else
    BASEBACKUP_START=$(date +%s)
    WRITER_COUNT_BEFORE=0
    if [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ]; then
        info "starting concurrent writer loop on source (${CONCURRENT_WRITER_SQL_COUNT} SQL statement(s), interval=${CONCURRENT_WRITER_INTERVAL}s, max=${CONCURRENT_WRITER_MAX})"
        start_concurrent_writer "$CONCURRENT_WRITER_INTERVAL"
        wait_i=0
        while [ "$wait_i" -lt 1000 ]; do
            if [ -f "$WRITER_STATUS_FILE" ]; then
                writer_status=$(cat "$WRITER_STATUS_FILE" 2>/dev/null || true)
                if [ "$writer_status" != ok ]; then
                    stop_concurrent_writer
                    tail -n 40 "$WRITER_LOG" >&2 || true
                    die "concurrent writer failed before pg_basebackup ($writer_status)"
                fi
            fi
            writer_count_now=$(cat "$WRITER_COUNT_FILE" 2>/dev/null || printf '0')
            case "$writer_count_now" in
                ''|*[!0-9]*) writer_count_now=0 ;;
            esac
            if [ "$writer_count_now" -ge 1 ]; then
                break
            fi
            sleep 0.01
            wait_i=$((wait_i + 1))
        done
        if [ "$writer_count_now" -lt 1 ]; then
            stop_concurrent_writer
            tail -n 40 "$WRITER_LOG" >&2 || true
            die "concurrent writer did not commit any row before pg_basebackup"
        fi
        WRITER_COUNT_BEFORE=$writer_count_now
        info "concurrent writer committed $WRITER_COUNT_BEFORE iteration(s) before pg_basebackup started"
    fi
    BASEBACKUP_CMD=("$PG_BASEBACKUP_BIN" -h "$SOURCE_HOST" -p "$SOURCE_PORT" -U "$SOURCE_USER" \
        -w -D "$DATA_DIR" -X stream -c fast)
    if [ "$TS_COUNT" -gt 0 ]; then
        mkdir -p -- "$RUN_DIR/tablespaces" || die "cannot create disposable tablespace directory"
        ts_i=0
        while [ "$ts_i" -lt "$TS_COUNT" ]; do
            BASEBACKUP_CMD+=(-T "${TS_LOCS[$ts_i]}=$RUN_DIR/tablespaces/${TS_OIDS[$ts_i]}")
            info "tablespace map: source=${TS_LOCS[$ts_i]} target=$RUN_DIR/tablespaces/${TS_OIDS[$ts_i]}"
            ts_i=$((ts_i + 1))
        done
    fi
    info "running pg_basebackup from $SOURCE_HOST:$SOURCE_PORT (streaming WAL)"
    if ! "${BASEBACKUP_CMD[@]}"; then
        die "pg_basebackup failed"
    fi
    BASEBACKUP_END=$(date +%s)
    if [ "$CONCURRENT_WRITER_SQL_COUNT" -gt 0 ]; then
        stop_concurrent_writer
        writer_status=$(cat "$WRITER_STATUS_FILE" 2>/dev/null || true)
        if [ "${WRITER_EXIT_STATUS:-0}" -ne 0 ] || [ "$writer_status" != ok ]; then
            tail -n 40 "$WRITER_LOG" >&2 || true
            die "concurrent writer failed during pg_basebackup (exit=${WRITER_EXIT_STATUS:-0} status='${writer_status:-missing}')"
        fi
        WRITER_COUNT_AFTER=$(cat "$WRITER_COUNT_FILE" 2>/dev/null || printf '0')
        case "$WRITER_COUNT_AFTER" in
            ''|*[!0-9]*) WRITER_COUNT_AFTER=0 ;;
        esac
        if [ "$WRITER_COUNT_AFTER" -le "$WRITER_COUNT_BEFORE" ]; then
            die "concurrent writer made no committed progress during pg_basebackup (before=$WRITER_COUNT_BEFORE after=$WRITER_COUNT_AFTER); cannot claim concurrent-write coverage"
        fi
        info "concurrent writer committed $((WRITER_COUNT_AFTER - WRITER_COUNT_BEFORE)) iteration(s) during pg_basebackup (total=$WRITER_COUNT_AFTER)"
    fi
    info "pg_basebackup complete in $((BASEBACKUP_END - BASEBACKUP_START))s"
fi
chmod 700 "$DATA_DIR" || true

info "verifying base backup with pg_verifybackup"
if [ "$OFFLINE" -eq 1 ]; then
    # Offline artifact-only drills restore from an external WAL archive and
    # the base backup may have been taken with pg_basebackup -X none (no WAL
    # segments inside pg_wal). Skip WAL parsing here; the archive/WAL segments
    # are validated by the caller and by recovery itself.
    if ! "$PG_VERIFYBACKUP_BIN" -n "$DATA_DIR" >"$RUN_DIR/verifybackup.log" 2>&1; then
        tail -n 60 "$RUN_DIR/verifybackup.log" >&2 || true
        die "pg_verifybackup failed"
    fi
else
    if ! "$PG_VERIFYBACKUP_BIN" "$DATA_DIR" >"$RUN_DIR/verifybackup.log" 2>&1; then
        tail -n 60 "$RUN_DIR/verifybackup.log" >&2 || true
        die "pg_verifybackup failed"
    fi
fi
info "pg_verifybackup OK"

if [ "$LONG_TX_SQL_COUNT" -gt 0 ] && [ "$LONG_TX_OUTCOME" = commit-before-target ]; then
    send_long_transaction_command COMMIT "idle after COMMIT"
    info "committed long-running transaction on source before target capture"
    close_long_transaction
fi

# --- Post-backup source workload / WAL switch ------------------------------

i=0
while [ "$i" -lt "$AFTER_BACKUP_SQL_COUNT" ]; do
    sql=${AFTER_BACKUP_SQLS[$i]}
    if ! source_psql -At -c "$sql" >/dev/null; then
        die "--after-backup-sql #$((i + 1)) failed on source"
    fi
    info "executed --after-backup-sql #$((i + 1)) on source"
    i=$((i + 1))
done

if [ "$TARGET_TIME" = now ]; then
    if ! TARGET_TIME=$(source_psql -At -c "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'"); then
        die "failed to capture source clock for --target-time now"
    fi
    TARGET_TIME=$(printf '%s' "$TARGET_TIME" | tr -d '\r\n')
    info "captured --target-time now as $TARGET_TIME (source clock)"
    if ! source_psql -At -c "BEGIN; SELECT txid_current(); COMMIT;" >/dev/null; then
        die "failed to write post-target marker transaction on source for --target-time now"
    fi
    info "wrote post-target marker transaction on source so recovery can stop at captured time"
fi

i=0
while [ "$i" -lt "$AFTER_TARGET_SQL_COUNT" ]; do
    sql=${AFTER_TARGET_SQLS[$i]}
    if ! source_psql -At -c "$sql" >/dev/null; then
        die "--after-target-sql #$((i + 1)) failed on source"
    fi
    info "executed --after-target-sql #$((i + 1)) on source"
    i=$((i + 1))
done

if [ "$LONG_TX_SQL_COUNT" -gt 0 ] && [ "$LONG_TX_OUTCOME" = commit-after-target ]; then
    send_long_transaction_command COMMIT "idle after COMMIT"
    info "committed long-running transaction on source after target capture (must be excluded by recovery)"
    close_long_transaction
fi

if [ "$SWITCH_WAL" -eq 1 ]; then
    if ! OLD_WAL=$(source_psql -At -c "SELECT pg_walfile_name(pg_current_wal_lsn())"); then
        die "failed to determine current WAL segment on source"
    fi
    OLD_WAL=$(printf '%s' "$OLD_WAL" | tr -d '[:space:]')
    if [ -z "$OLD_WAL" ]; then
        die "source returned empty WAL segment name"
    fi
    if ! source_psql -At -c "SELECT pg_switch_wal()" >/dev/null; then
        die "pg_switch_wal() failed on source"
    fi
    j=0
    while [ "$j" -lt "$ARCHIVE_WAIT" ]; do
        if [ -f "$WAL_ARCHIVE/$OLD_WAL" ]; then
            info "archived WAL segment $OLD_WAL is present in $WAL_ARCHIVE"
            break
        fi
        sleep 1
        j=$((j + 1))
    done
    if [ "$j" -ge "$ARCHIVE_WAIT" ]; then
        die "timed out after ${ARCHIVE_WAIT}s waiting for $OLD_WAL in $WAL_ARCHIVE (check source archive_command/archive_mode)"
    fi
fi

# --- Write recovery configuration ------------------------------------------

shell_squote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

escape_conf_squote() {
    printf '%s' "$1" | sed "s/'/''/g"
}

RESTORE_CMD_SCRIPT="$RUN_DIR/restore_wal.sh"
ARCHIVE_SH_QUOTED=$(shell_squote "$WAL_ARCHIVE")
{
    printf '#!/bin/sh\n'
    cat <<EOF
src=${ARCHIVE_SH_QUOTED}/"\$1"
[ -f "\$src" ] || exit 1
exec cp -- "\$src" "\$2"
EOF
} > "$RESTORE_CMD_SCRIPT"
chmod 700 "$RESTORE_CMD_SCRIPT"

RESTORE_CMD_SHELL="$(shell_squote "$RESTORE_CMD_SCRIPT") %f %p"
RESTORE_CMD_CONF=$(escape_conf_squote "$RESTORE_CMD_SHELL")
SOCKET_CONF=$(escape_conf_squote "$SOCKET_DIR")

PROMOTE_ARCHIVE_CMD_CONF=""
if [ -n "$PROMOTE_ARCHIVE" ]; then
    PROMOTE_ARCHIVE_SCRIPT="$RUN_DIR/archive_wal.sh"
    PROMOTE_ARCHIVE_SH_QUOTED=$(shell_squote "$PROMOTE_ARCHIVE")
    {
        printf '#!/bin/sh\n'
        cat <<EOF
dest=${PROMOTE_ARCHIVE_SH_QUOTED}/"\$2"
if [ -f "\$dest" ]; then exit 0; fi
tmp="\$dest.tmp.\$\$"
cp -- "\$1" "\$tmp" && mv -- "\$tmp" "\$dest"
EOF
    } > "$PROMOTE_ARCHIVE_SCRIPT"
    chmod 700 "$PROMOTE_ARCHIVE_SCRIPT"
    PROMOTE_ARCHIVE_CMD_SHELL="$(shell_squote "$PROMOTE_ARCHIVE_SCRIPT") %p %f"
    PROMOTE_ARCHIVE_CMD_CONF=$(escape_conf_squote "$PROMOTE_ARCHIVE_CMD_SHELL")
fi

rm -f -- "$DATA_DIR/standby.signal" "$DATA_DIR/postmaster.pid"
: > "$DATA_DIR/recovery.signal"

{
    printf '\n# --- pitr_drill.sh recovery settings (disposable copy) ---\n'
    printf 'port = %s\n' "$PORT"
    printf "listen_addresses = ''\n"
    printf "unix_socket_directories = '%s'\n" "$SOCKET_CONF"
    printf "restore_command = '%s'\n" "$RESTORE_CMD_CONF"
    if [ -n "$TARGET_LSN" ]; then
        printf "recovery_target_lsn = '%s'\n" "$TARGET_LSN"
    else
        printf "recovery_target_time = '%s'\n" "$(escape_conf_squote "$TARGET_TIME")"
    fi
    if [ -n "$TARGET_TIMELINE" ]; then
        printf "recovery_target_timeline = '%s'\n" "$TARGET_TIMELINE"
    fi
    printf "recovery_target_action = 'promote'\n"
    printf 'recovery_target_inclusive = on\n'
    if [ -n "$PROMOTE_ARCHIVE" ]; then
        printf 'archive_mode = on\n'
        printf "archive_command = '%s'\n" "$PROMOTE_ARCHIVE_CMD_CONF"
    else
        printf 'archive_mode = off\n'
    fi
    # PostgreSQL recovery aborts if the target's max_connections,
    # max_worker_processes, max_wal_senders, max_prepared_transactions, or
    # max_locks_per_transaction is below the value recorded by the primary.
    # The copied postgresql.conf may rely on flavor/build defaults (for
    # example pgrust defaults max_worker_processes=16 while native PG18
    # defaults to 8), so pin these to the source's values on the disposable
    # target after any copied settings.
    if [ "$OFFLINE" -eq 0 ]; then
        printf 'max_connections = %s\n' "$SOURCE_MAX_CONNECTIONS"
        printf 'max_worker_processes = %s\n' "$SOURCE_MAX_WORKER_PROCESSES"
        printf 'max_wal_senders = %s\n' "$SOURCE_MAX_WAL_SENDERS"
        printf 'max_prepared_transactions = %s\n' "$SOURCE_MAX_PREPARED_TRANSACTIONS"
        printf 'max_locks_per_transaction = %s\n' "$SOURCE_MAX_LOCKS_PER_TRANSACTION"
    fi
} >> "$DATA_DIR/postgresql.conf"

# --- Start recovery and wait for promotion ---------------------------------

psql_recovered() {
    "$TARGET_PSQL_BIN" -X -w -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$PORT" \
        -U postgres -d "$VERIFY_DB" "$@"
}

wait_recovery_complete() {
    local i=0 out
    while [ "$i" -lt "$TIMEOUT" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            wait "$SERVER_PID" 2>/dev/null || true
            SERVER_PID=""
            return 1
        fi
        if out=$("$TARGET_PSQL_BIN" -X -w -h "$SOCKET_DIR" -p "$PORT" \
                -U postgres -d postgres -At -c "SELECT pg_is_in_recovery()" 2>/dev/null); then
            out=$(printf '%s' "$out" | tr -d '[:space:]')
            if [ "$out" = "f" ]; then
                return 0
            fi
            if [ "$out" = "t" ]; then
                sleep 1
                i=$((i + 1))
                continue
            fi
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

RECOVERY_START=$(date +%s)
if [ "$TARGET_FLAVOR" = pgrust ]; then
    info "starting disposable pgrust recovery target on port $PORT (unix socket only)"
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK="${RUST_MIN_STACK:-33554432}"
        export PGRUST_PGSHAREDIR="$TARGET_PGRUST_SHAREDIR"
        export PGRUST_TZDIR="$TARGET_PGRUST_TZDIR"
        exec "$TARGET_POSTGRES_BIN" -D "$DATA_DIR" \
            -c io_method=sync -c max_stack_depth=60000
    ) >"$SERVER_LOG" 2>&1 &
else
    info "starting disposable PostgreSQL 18 recovery on port $PORT (unix socket only)"
    "$TARGET_POSTGRES_BIN" -D "$DATA_DIR" >"$SERVER_LOG" 2>&1 &
fi
SERVER_PID=$!

if ! wait_recovery_complete; then
    tail -n 100 "$SERVER_LOG" >&2 || true
    die "disposable recovery failed or did not reach target within ${TIMEOUT}s (see PostgreSQL log above)"
fi
RECOVERY_END=$(date +%s)
RECOVERY_SECONDS=$((RECOVERY_END - RECOVERY_START))
info "recovery promoted after ${RECOVERY_SECONDS}s (pg_is_in_recovery=false)"

if ! RECOVERED_VERSION=$(psql_recovered -At -c "SELECT version()" 2>/dev/null); then
    die "recovered server is not accepting connections to verify database '$VERIFY_DB'"
fi
RECOVERED_VERSION=$(printf '%s' "$RECOVERED_VERSION" | tr '\n' ' ')

if ! ACTUAL_WALFILE=$(psql_recovered -At -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>/dev/null); then
    die "recovered server did not report pg_walfile_name(pg_current_wal_lsn())"
fi
ACTUAL_WALFILE=$(printf '%s' "$ACTUAL_WALFILE" | tr -d '[:space:]')
ACTUAL_TIMELINE_HEX=${ACTUAL_WALFILE:0:8}
if ! [[ "$ACTUAL_TIMELINE_HEX" =~ ^[0-9A-Fa-f]{8}$ ]]; then
    die "unexpected pg_walfile_name output on recovered target: '$ACTUAL_WALFILE'"
fi
ACTUAL_TIMELINE=$((16#$ACTUAL_TIMELINE_HEX))
info "recovered target timeline: $ACTUAL_TIMELINE (wal file $ACTUAL_WALFILE)"
if [ -n "$EXPECT_TIMELINE" ] && [ "$ACTUAL_TIMELINE" -ne "$EXPECT_TIMELINE" ]; then
    die "recovered target timeline mismatch: expected $EXPECT_TIMELINE, got $ACTUAL_TIMELINE"
fi
if [ -n "$EXPECT_TIMELINE" ]; then
    if [ "$ACTUAL_TIMELINE" -gt 1 ]; then
        HIST_NAME=$(printf '%08X.history' "$ACTUAL_TIMELINE")
        if [ ! -f "$DATA_DIR/pg_wal/$HIST_NAME" ]; then
            die "recovered target is missing timeline history file pg_wal/$HIST_NAME"
        fi
        info "timeline history file $HIST_NAME present in recovered pg_wal"
        if [ "$ACTUAL_TIMELINE" -gt 2 ]; then
            PREV_HIST_NAME=$(printf '%08X.history' "$((ACTUAL_TIMELINE - 1))")
            if [ ! -f "$DATA_DIR/pg_wal/$PREV_HIST_NAME" ]; then
                die "recovered target is missing parent timeline history file pg_wal/$PREV_HIST_NAME"
            fi
            info "parent timeline history file $PREV_HIST_NAME present in recovered pg_wal"
        fi
    fi
    info "timeline $ACTUAL_TIMELINE matches --expect-timeline"
fi

PROMOTED_LSN=""
i=0
while [ "$i" -lt "$AFTER_PROMOTE_SQL_COUNT" ]; do
    sql=${AFTER_PROMOTE_SQLS[$i]}
    if ! psql_recovered -At -c "$sql" >/dev/null; then
        tail -n 40 "$SERVER_LOG" >&2 || true
        die "--after-promote-sql #$((i + 1)) failed on recovered target"
    fi
    info "executed --after-promote-sql #$((i + 1)) on recovered target"
    i=$((i + 1))
done

if [ -n "$PROMOTE_ARCHIVE" ]; then
    if ! PROMOTED_LSN=$(psql_recovered -At -c "SELECT pg_current_wal_lsn()" 2>/dev/null); then
        die "failed to capture promoted target WAL LSN"
    fi
    PROMOTED_LSN=$(printf '%s' "$PROMOTED_LSN" | tr -d '[:space:]')
    if [ -z "$PROMOTED_LSN" ]; then
        die "promoted target returned empty WAL LSN"
    fi
    if ! PROMOTE_LSN_WAL=$(psql_recovered -At -c "SELECT pg_walfile_name('$PROMOTED_LSN')" 2>/dev/null); then
        die "failed to determine promoted target WAL segment for $PROMOTED_LSN"
    fi
    PROMOTE_LSN_WAL=$(printf '%s' "$PROMOTE_LSN_WAL" | tr -d '[:space:]')
    if ! psql_recovered -At -c "BEGIN; SELECT txid_current(); COMMIT;" >/dev/null; then
        die "failed to write post-promotion marker transaction on recovered target"
    fi
    info "wrote post-promotion marker transaction on recovered target for promoted_lsn=$PROMOTED_LSN"
    if ! PROMOTE_MARKER_WAL=$(psql_recovered -At -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>/dev/null); then
        die "failed to determine promoted target WAL segment after marker transaction"
    fi
    PROMOTE_MARKER_WAL=$(printf '%s' "$PROMOTE_MARKER_WAL" | tr -d '[:space:]')
    if ! psql_recovered -At -c "SELECT pg_switch_wal()" >/dev/null; then
        die "pg_switch_wal() failed on recovered target"
    fi
    HIST_NAME=$(printf '%08X.history' "$ACTUAL_TIMELINE")
    HIST_WAIT=0
    while [ "$HIST_WAIT" -lt "$ARCHIVE_WAIT" ]; do
        if [ -f "$PROMOTE_ARCHIVE/$HIST_NAME" ]; then
            break
        fi
        sleep 1
        HIST_WAIT=$((HIST_WAIT + 1))
    done
    if [ "$HIST_WAIT" -ge "$ARCHIVE_WAIT" ]; then
        tail -n 60 "$SERVER_LOG" >&2 || true
        die "timed out after ${ARCHIVE_WAIT}s waiting for promoted timeline history file $HIST_NAME in $PROMOTE_ARCHIVE"
    fi
    info "promoted timeline history file $HIST_NAME is present in $PROMOTE_ARCHIVE"
    PROMOTE_SEEN=""
    for PROMOTE_SEG in "$PROMOTE_LSN_WAL" "$PROMOTE_MARKER_WAL"; do
        if [ "$PROMOTE_SEG" = "$PROMOTE_SEEN" ]; then
            continue
        fi
        PROMOTE_SEEN=$PROMOTE_SEG
        SEG_WAIT=0
        while [ "$SEG_WAIT" -lt "$ARCHIVE_WAIT" ]; do
            if [ -f "$PROMOTE_ARCHIVE/$PROMOTE_SEG" ]; then
                break
            fi
            sleep 1
            SEG_WAIT=$((SEG_WAIT + 1))
        done
        if [ "$SEG_WAIT" -ge "$ARCHIVE_WAIT" ]; then
            tail -n 60 "$SERVER_LOG" >&2 || true
            die "timed out after ${ARCHIVE_WAIT}s waiting for promoted WAL segment $PROMOTE_SEG in $PROMOTE_ARCHIVE"
        fi
        info "promoted WAL segment $PROMOTE_SEG is present in $PROMOTE_ARCHIVE"
    done
    info "captured promote target lsn as $PROMOTED_LSN (promoted timeline $ACTUAL_TIMELINE)"
fi

# --- Verification -----------------------------------------------------------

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

i=0
while [ "$i" -lt "$TABLE_COUNT" ]; do
    table=${TABLES[$i]}
    qt=$(quote_table_sql "$table")
    count_sql="SELECT count(*) FROM $qt"
    if ! count_out=$(psql_recovered -At -c "$count_sql"); then
        die "table verification failed: cannot query table '$table'"
    fi
    count_out=$(printf '%s' "$count_out" | tr -d '[:space:]')
    case "$count_out" in
        ''|*[!0-9]*) die "unexpected row count output for table '$table': '$count_out'" ;;
    esac
    if expected_rows=$(find_expect_rows "$table"); then
        if [ "$count_out" != "$expected_rows" ]; then
            die "row count mismatch for table '$table': expected $expected_rows, recovered $count_out"
        fi
        info "table $table: rows=$count_out (expected OK)"
    else
        info "table $table: rows=$count_out (no --expect-rows assertion)"
    fi
    if expected_checksum=$(find_expect_checksum "$table"); then
        checksum_sql="SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), '')) FROM $qt AS t"
        if ! checksum_out=$(psql_recovered -At -c "$checksum_sql"); then
            die "checksum verification failed: cannot query table '$table'"
        fi
        checksum_out=$(printf '%s' "$checksum_out" | tr -d '[:space:]' | tr 'A-F' 'a-f')
        expected_checksum=$(printf '%s' "$expected_checksum" | tr 'A-F' 'a-f')
        if [ "$checksum_out" != "$expected_checksum" ]; then
            die "checksum mismatch for table '$table': expected $expected_checksum, recovered $checksum_out"
        fi
        info "table $table: checksum=$checksum_out (expected OK)"
    fi
    i=$((i + 1))
done

i=0
while [ "$i" -lt "$VERIFY_SQL_COUNT" ]; do
    sql=${VERIFY_SQLS[$i]}
    if ! sql_out=$(psql_recovered -At -c "$sql"); then
        die "--verify-sql #$((i + 1)) failed to execute"
    fi
    sql_trim=$(printf '%s' "$sql_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$sql_trim" in
        t|true|1|ok|yes|y)
            info "--verify-sql #$((i + 1)): OK"
            ;;
        *)
            die "--verify-sql #$((i + 1)) returned non-truthy value: '$sql_out' (expected t/true/1/ok/yes)"
            ;;
    esac
    i=$((i + 1))
done

i=0
while [ "$i" -lt "$VERIFY_EXTENSION_COUNT" ]; do
    ext=${VERIFY_EXTENSIONS[$i]}
    want_version=${VERIFY_EXTENSION_VERSIONS[$i]}
    if ! ext_out=$(psql_recovered -At -c "SELECT extversion FROM pg_extension WHERE extname = '$ext'" 2>/dev/null); then
        die "extension verification failed: cannot query pg_extension for '$ext'"
    fi
    ext_out=$(printf '%s' "$ext_out" | tr -d '[:space:]')
    if [ -z "$ext_out" ]; then
        die "extension '$ext' is not installed on recovered target"
    fi
    if [ -n "$want_version" ] && [ "$ext_out" != "$want_version" ]; then
        die "extension '$ext' version mismatch: expected $want_version, recovered $ext_out"
    fi
    if [ -n "$want_version" ]; then
        info "extension $ext: version $ext_out (expected OK)"
    else
        info "extension $ext: version $ext_out"
    fi
    i=$((i + 1))
done

if [ "$LONG_TX_SQL_COUNT" -gt 0 ] && [ "$LONG_TX_OUTCOME" = abort ]; then
    send_long_transaction_command ROLLBACK "idle after ROLLBACK"
    info "rolled back uncommitted long-running transaction on source after verification"
    close_long_transaction
fi

DRILL_END=$(date +%s)
DRILL_SECONDS=$((DRILL_END - RECOVERY_START))
if [ -n "$TARGET_LSN" ]; then
    TARGET_DESC="lsn:$TARGET_LSN"
else
    TARGET_DESC="time:$TARGET_TIME"
fi
info "recovered_server=$RECOVERED_VERSION"
PITR_EXTRA="timeline=$ACTUAL_TIMELINE offline=$OFFLINE after_promote_sql=$AFTER_PROMOTE_SQL_COUNT extensions=$VERIFY_EXTENSION_COUNT tablespaces=$TS_COUNT long_transaction_sql=$LONG_TX_SQL_COUNT"
if [ "$LONG_TX_SQL_COUNT" -gt 0 ]; then
    PITR_EXTRA="$PITR_EXTRA long_transaction_outcome=$LONG_TX_OUTCOME"
fi
if [ -n "$TARGET_TIMELINE" ]; then
    PITR_EXTRA="$PITR_EXTRA target_timeline=$TARGET_TIMELINE"
fi
if [ -n "$PROMOTE_ARCHIVE" ]; then
    PITR_EXTRA="$PITR_EXTRA promoted_lsn=$PROMOTED_LSN"
fi
info "PITR_DRILL_OK source_flavor=$SOURCE_FLAVOR target_flavor=$TARGET_FLAVOR source=$SOURCE_HOST:$SOURCE_PORT/$SOURCE_DB basebackup=$(if [ -n "$BASEBACKUP_DIR" ]; then printf existing; else printf fresh; fi) target=$TARGET_DESC verify_db=$VERIFY_DB tables=$TABLE_COUNT verify_sql=$VERIFY_SQL_COUNT concurrent_writer=$CONCURRENT_WRITER_SQL_COUNT after_target_sql=$AFTER_TARGET_SQL_COUNT source_gucs=$SOURCE_GUC_COUNT $PITR_EXTRA recovery_seconds=$RECOVERY_SECONDS total_seconds=$DRILL_SECONDS"

exit 0
