#!/usr/bin/env bash
# Scheduled PITR/WAL-archive cadence verification and recorded PITR drill.
#
# Verifies the newest plain/tar pg_basebackup set under --backup-dir and the
# WAL archive(s) under --wal-archive-dir / --archive-dir:
#   - discovers the newest basebackup set and verifies backup_manifest
#     (official pg_verifybackup when available, otherwise a built-in manifest
#     JSON/CRC32C/SHA checksum verifier);
#   - parses backup_label (START WAL LOCATION / START TIME / START TIMELINE),
#     checks backup age/RPO against --max-age-seconds, and checks manifest
#     WAL-Ranges start/end segments;
#   - validates exact 24-hex WAL segment names, allows .history/.backup files,
#     rejects .partial/temp/zero/truncated/corrupt segments (pg_waldump decode),
#     verifies timeline history completeness and segment continuity from the
#     base backup start segment;
#   - checks archive freshness/RPO against --max-rpo-seconds and records
#     counts/bytes/oldest-newest timestamps/aggregate SHA-256;
#   - optionally runs the recorded PITR drill (default full mode) by invoking
#     scripts/ops/pitr_drill.sh --offline --basebackup ... --wal-archive ...
#     into a disposable PostgreSQL 18 target on a private Unix socket, verifies
#     table/row/checksum/SQL assertions, measures wall-clock RTO, and checks
#     that the disposable target temp directory was cleaned up;
#   - writes atomic mode-0600 JSON/Markdown reports and appends one fsynced
#     JSONL history record (mode 0600, existing lines preserved).
#
# --mode pgrust is an explicitly gated, experimental self-PITR cadence
# (requires --experimental-pgrust-pitr and --pgrust-bin DIR): it validates a
# pgrust artifact, WALGEN generation stamps, pgrust archive .pgrc parts and a
# pg_basebackup taken from pgrust, then optionally runs the experimental
# pgrust-source -> pgrust-target offline self-restore via pitr_drill.sh. It is
# never production PITR evidence; --mode native (official PostgreSQL 18) stays
# the default and supported production path.
#
# Exit codes: 0 PASS, 1 verification/drill failure, 2 usage error, 3 gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PITR_SCRIPT="$SCRIPT_DIR/pitr_drill.sh"
REPORT_SCHEMA="pgrust-pitr-cadence-report-v1"
HISTORY_SCHEMA="pgrust-pitr-cadence-history-v1"

BACKUP_DIR=${PITR_CADENCE_BACKUP_DIR:-}
WAL_ARCHIVE_INPUTS=()
WAL_ARCHIVE_COUNT=0
PG_BIN=${PG_BIN:-}
MODE=${PITR_CADENCE_MODE:-native}
EXPERIMENTAL_PGRUST_PITR=0
PGRUST_BIN=${PITR_CADENCE_PGRUST_BIN:-}
PGRUST_SHAREDIR=${PITR_CADENCE_PGRUST_SHAREDIR:-}
REQUIRE_LIBRARY_EXTENSIONS=0
EXPECT_PGRC_PARTS=${PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS:-}
PGRC_EXPECT_OK=1
MAX_AGE_SECONDS=${PITR_CADENCE_MAX_AGE_SECONDS:-86400}
MAX_RPO_SECONDS=${PITR_CADENCE_MAX_RPO_SECONDS:-86400}
MAX_RTO_SECONDS=${PITR_CADENCE_MAX_RTO_SECONDS:-}
MAX_WAL_SCAN=${PITR_CADENCE_MAX_WAL_SCAN:-0}
WAL_SEGMENT_SIZE=${PITR_CADENCE_WAL_SEGMENT_SIZE:-16777216}
TARGET_TIME=""
TARGET_LSN=""
TARGET_TIMELINE=""
EXPECT_TIMELINE=""
PORT=${PITR_CADENCE_PORT:-55434}
TIMEOUT=${PITR_CADENCE_TIMEOUT:-300}
ARCHIVE_WAIT=${PITR_CADENCE_ARCHIVE_WAIT:-60}
REPORT_JSON=""
REPORT_MARKDOWN=""
HISTORY_FILE=""
WORK_DIR=""
WORK_DIR_EXPLICIT=0
KEEP_WORK=0
VERIFY_ONLY=0
DRY_RUN=0
NOW_EPOCH_OVERRIDE=${PITR_CADENCE_NOW_EPOCH:-}

TABLES=()
TABLE_COUNT=0
EXPECT_ROWS_SPECS=()
EXPECT_ROWS_TABLES=()
EXPECT_ROWS_COUNT=0
EXPECT_CHECKSUMS=()
EXPECT_CHECKSUM_TABLES=()
EXPECT_CHECKSUM_COUNT=0
VERIFY_SQLS=()
VERIFY_SQL_COUNT=0
GENERIC_SQL="SELECT current_setting('server_version_num')::int / 10000 = 18 AND (SELECT count(*) FROM pg_catalog.pg_class) > 0"
PGRUST_GENERIC_SQL="SELECT current_setting('server_version_num')::int / 10000 = 18 AND (SELECT count(*) FROM pg_catalog.pg_class) > 0 AND (SELECT version() LIKE '%pgrust%')"

NOW_EPOCH=""
NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
STATUS="FAIL"
EXIT_CODE=1
MODE_STR="full"
ERRORS=()
ERROR_COUNT=0
WARNINGS=()
WARNING_COUNT=0
CHECKS_NAME=()
CHECKS_STATUS=()
CHECKS_DETAIL=()
CHECK_COUNT=0

# Discovered base backup state.
BASE_DISCOVERED=0
BASE_DIR=""
BASE_FORMAT=""
BASE_MANIFEST=""
MANIFEST_VERIFIED_BY=""
MANIFEST_VERIFIED=0
BASE_MTIME=""
BASE_START_EPOCH=""
BASE_START_TIME=""
BASE_START_LSN=""
BASE_START_FILE=""
BASE_START_TIMELINE=""
BASE_AGE_SECONDS=""
BASE_STALE=0
BASE_FUTURE=0
BASE_AGE_OK=1
WAL_RANGES=()
WAL_RANGE_COUNT=0
BASE_TAR_FILES=()

# WAL archive state.
WAL_DIR_COUNT=0
WAL_DIR_RESOLVED=()
SEG_NAMES=()
SEG_DIRS=()
SEG_MTIMES=()
SEG_SHAS=()
SEG_COUNT=0
HIST_NAMES=()
HIST_COUNT=0
BACKUP_LABELS=()
BACKUP_LABEL_COUNT=0
WAL_BYTES=0
WAL_OLDEST_NAME=""
WAL_NEWEST_NAME=""
WAL_OLDEST_MTIME=""
WAL_NEWEST_MTIME=""
WAL_OLDEST_UTC=""
WAL_NEWEST_UTC=""
WAL_ARCHIVE_AGE=""
WAL_RPO_SECONDS=""
WAL_STALE=0
WAL_FUTURE=0
WAL_RPO_OK=1
WAL_SEGMENTS_SHA=""
WAL_SCAN_CHECKED=0
TL_IDS=()
TL_COUNTS=()
TL_FIRST=()
TL_LAST=()
TL_COUNT=0
TL_MAX=0
TIMELINES_JSON=""

# Drill state.
DRILL_REQUESTED=0
DRILL_PERFORMED=0
DRILL_SKIPPED_REASON=""
DRILL_TARGET_MODE=""
DRILL_TARGET_TIME=""
DRILL_TARGET_LSN=""
DRILL_TARGET_TIMELINE=""
DRILL_VERIFY_MODE=""
DRILL_EXIT_CODE=""
DRILL_VERIFIED=0
DRILL_RTO=""
DRILL_RECOVERY_SECONDS=""
DRILL_RTO_OK=1
DRILL_TEMP_CLEAN=1
DRILL_ERROR=""
DRILL_LOG=""
DRILL_EFFECTIVE_BASE=""
DRILL_EFFECTIVE_ARCHIVE=""
TMP_REPORT_JSON=""
TMP_REPORT_MD=""

PG_VERIFYBACKUP_BIN=""
PG_WALDUMP_BIN=""
PG_BASEBACKUP_BIN=""
PG_PSQL_BIN=""
PG_POSTGRES_BIN=""
TOOL_CHECKED=0
TOOL_OK=1

# Experimental pgrust self-PITR cadence state.
PGRUST_BIN_RESOLVED=""
PGRUST_SHAREDIR_RESOLVED=""
PGRUST_ARTIFACT_OK=0
PGRUST_ARTIFACT_VERSION=""
PGRUST_SHAREDIR_SOURCE=""
LIBRARY_EXTENSIONS_JSON="[]"
WALGEN_COUNT=0
WALGEN_MANIFEST_DIRS=0
WALGEN_STAMPED_DIRS=0
WALGEN_LEGACY_DIRS=0
WALGEN_MANIFEST_FILES=0
WALGEN_SHA=""
WALGEN_FILES_JSON="[]"
PGRC_NAMES=()
PGRC_SHAS=()
PGRC_COUNT=0
PGRC_BYTES=0
PGRC_SHA=""

usage() {
    cat <<'EOF'
Usage: pitr_cadence.sh --backup-dir DIR --wal-archive-dir DIR [options]

Verify the newest pg_basebackup set and local WAL archive(s), optionally run
a recorded PITR drill into a disposable native PostgreSQL 18 target, and emit
JSON/Markdown reports plus append-only JSONL history.

Required:
  --backup-dir DIR        Directory containing one or more pg_basebackup sets
                          (a set is a directory with backup_manifest; plain
                          format is preferred, simple tar format is supported
                          for archive-only verification/drill). May also point
                          directly at a single plain/tar pg_basebackup dir.
                          Env: PITR_CADENCE_BACKUP_DIR.
  --wal-archive-dir DIR   WAL archive directory (repeatable; or
  --archive-dir DIR       PITR_CADENCE_WAL_ARCHIVE_DIR). Read-only. At least
                          one is required. Multiple directories are validated
                          as a union and staged read-only for the drill.

Cadence thresholds:
  --max-age-seconds N     Fail if the base backup START TIME age exceeds N
                          seconds. Default 86400 (PITR_CADENCE_MAX_AGE_SECONDS).
  --max-rpo-seconds N     Fail if the newest archived WAL segment age exceeds
                          N seconds. Default 86400 (PITR_CADENCE_MAX_RPO_SECONDS).
  --max-rto-seconds N     Optional fail-closed wall-clock drill RTO budget
                          (PITR_CADENCE_MAX_RTO_SECONDS). RTO is always
                          recorded; disabled by default.
  --max-wal-scan N        Limit pg_waldump segment decode to at most N segments
                          (first N plus newest; default 0 = decode all;
                          filename/continuity/history validation always covers
                          every archive entry).
  --wal-segment-size N    WAL segment size in bytes for LSN/segment mapping.
                          Default 16777216 (PostgreSQL 18 default 16MB; or
                          PITR_CADENCE_WAL_SEGMENT_SIZE).

PITR drill (enabled by default; skipped with --verify-only):
  --verify-only           Verify base backup, manifest, WAL archive, age/RPO,
                          and continuity only; do not restore.
  --mode native|pgrust    native (default): supported official PostgreSQL 18
                          cadence path. pgrust: explicitly gated experimental
                          pgrust self-PITR cadence (requires
                          --experimental-pgrust-pitr and --pgrust-bin DIR;
                          not production PITR evidence; validates WALGEN
                          stamps, pgrust archive .pgrc parts, then optionally
                          runs the experimental pgrust -> pgrust offline
                          self-restore via pitr_drill.sh). Without
                          --experimental-pgrust-pitr, --mode pgrust exits 3.
  --experimental-pgrust-pitr
                          Explicit acknowledgement for --mode pgrust. Rejected
                          with --mode native. (--experimental-pgrust is
                          accepted as an alias.)
  --pgrust-bin DIR        pgrust artifact bin directory for --mode pgrust
                          (postgres, psql, share/postgres.bki and share/
                          timezone). Env: PITR_CADENCE_PGRUST_BIN.
  --pgrust-sharedir DIR   pgrust share tree for --mode pgrust (default:
                          <pgrust-bin>/share, or PGRUST_PGSHAREDIR).
  --require-library-extensions
                          With --mode pgrust: require pgcrypto/hstore/uuid-ossp
                          extension controls in the pgrust share tree (full-
                          feature artifact check; not a load test).
  --expect-pgrc-archive-parts N
                          With --mode pgrust: assert the WAL archive(s) hold
                          exactly N by-reference .pgrc archive parts
                          (pgrust.pgrc_archive_parts=on fixture; N=0 asserts
                          inline mode). Fail-closed exit 1 on mismatch in
                          --check/--verify-only/full modes; recorded in the
                          JSON report/history as expected/ok fields. Rejected
                          with --mode native. Env:
                          PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS.
  --target-time TIME      Recovery target timestamp (for example
                          '2026-12-24 12:00:00+00'). Mutually exclusive with
                          --target-lsn. 'now' is rejected because cadence must
                          not mutate the source. Default if neither target is
                          given: latest-archived-WAL heuristic, newest segment
                          mtime + 1s (reported as target_mode=latest).
  --target-lsn LSN        Recovery target LSN (X/Y hex). Mutually exclusive
                          with --target-time.
  --recovery-target V     Alias: accepts a hex X/Y LSN as --target-lsn,
                          otherwise treats V as --target-time.
  --recovery-target-time TIME / --recovery-target-lsn LSN
                          Aliases for --target-time / --target-lsn.
  --target-timeline T     Passed through to pitr_drill.sh (latest or N).
  --expect-timeline N     Assert promoted target runs on timeline N.
  --table TABLE           Repeatable. Verify table in recovered cluster.
  --expect-rows T=N       Repeatable. Assert TABLE has exactly N rows.
  --expect-checksum T=MD5 Repeatable. Assert TABLE checksum equals MD5.
  --verify-sql SQL        Repeatable. SQL returning truthy scalar
                          (t/true/1/ok/yes) on the recovered target.
  --pg-bin DIR            Directory with official PostgreSQL 18 binaries
                          (pg_basebackup, pg_verifybackup, pg_waldump, psql,
                          postgres) or PG_BIN. pg_verifybackup is optional when
                          python3 is available (built-in manifest verifier);
                          pg_waldump is required for fail-closed decode.
  --port PORT             Disposable target port (default 55434; 5432 refused).
  --timeout SECONDS       Startup/readiness timeout passed to pitr_drill.sh.
  --archive-wait SECONDS  Archive wait passed to pitr_drill.sh.
  --work-dir DIR          Existing empty or new private work directory for
                          drill log/tar extraction/multi-archive staging (kept
                          for inspection). Default: private mktemp dir removed
                          on exit unless --keep-work.
  --keep-work             Keep the auto-created work directory after the run.

Planning/output:
  --check, --dry-run      Validate options, artifacts, manifest, WAL archive,
                          age/RPO, and required tools; print the plan; do not
                          restore, create a work dir, or write reports/history.
  --report-json FILE      Write atomic mode-0600 JSON report
                          (schema pgrust-pitr-cadence-report-v1).
  --report-markdown FILE  Write atomic mode-0600 Markdown summary.
  --output FILE           Alias for --report-markdown.
  --history-file FILE     Append one fsynced JSONL history record
  --history FILE          (schema pgrust-pitr-cadence-history-v1; mode 0600;
                          existing lines preserved).
  --now-epoch EPOCH       Override current Unix time for deterministic
                          RPO/age evaluation (tests/replay;
                          PITR_CADENCE_NOW_EPOCH).
  -h, --help              Show this help.

Exit codes: 0 PASS, 1 verification/drill failure, 2 usage error, 3 gated.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

gate_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf '%s:        Experimental pgrust self-PITR cadence is NOT production PITR evidence; native PostgreSQL 18 (--mode native) remains the supported production path.\n' "$SCRIPT_NAME" >&2
    printf '%s:        See docs/runbooks/backup-restore-pitr.md §5.5.\n' "$SCRIPT_NAME" >&2
    exit 3
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

is_valid_table_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$'
    [[ "$1" =~ $re ]]
}

ensure_table() {
    local table=$1 i=0
    while [ "$i" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$i]}" = "$table" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    TABLES[TABLE_COUNT]=$table
    TABLE_COUNT=$((TABLE_COUNT + 1))
}

add_table() {
    if ! is_valid_table_name "$1"; then
        usage_error "invalid --table name '$1' (expected table or schema.table)"
    fi
    ensure_table "$1"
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
    if ! is_uint "$val"; then
        usage_error "--expect-rows count must be a non-negative integer: '$spec'"
    fi
    ensure_table "$key"
    EXPECT_ROWS_SPECS[EXPECT_ROWS_COUNT]=$spec
    EXPECT_ROWS_TABLES[EXPECT_ROWS_COUNT]=$key
    EXPECT_ROWS_COUNT=$((EXPECT_ROWS_COUNT + 1))
}

add_expect_checksum() {
    local spec=$1 key val re='^[0-9a-fA-F]{32}$'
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
    ensure_table "$key"
    EXPECT_CHECKSUMS[EXPECT_CHECKSUM_COUNT]=$spec
    EXPECT_CHECKSUM_TABLES[EXPECT_CHECKSUM_COUNT]=$key
    EXPECT_CHECKSUM_COUNT=$((EXPECT_CHECKSUM_COUNT + 1))
}

add_verify_sql() {
    if [ -z "$1" ]; then
        usage_error "--verify-sql requires a non-empty SQL statement"
    fi
    VERIFY_SQLS[VERIFY_SQL_COUNT]=$1
    VERIFY_SQL_COUNT=$((VERIFY_SQL_COUNT + 1))
}

add_wal_archive_dir() {
    if [ -z "$1" ]; then
        usage_error "--wal-archive-dir requires a non-empty path"
    fi
    WAL_ARCHIVE_INPUTS[WAL_ARCHIVE_COUNT]=$1
    WAL_ARCHIVE_COUNT=$((WAL_ARCHIVE_COUNT + 1))
}

while [ $# -gt 0 ]; do
    case "$1" in
        --backup-dir)
            need_value "$1" "$#"
            BACKUP_DIR=$2
            shift 2
            ;;
        --backup-dir=*)
            BACKUP_DIR=${1#*=}
            shift
            ;;
        --wal-archive-dir|--archive-dir)
            need_value "$1" "$#"
            add_wal_archive_dir "$2"
            shift 2
            ;;
        --wal-archive-dir=*|--archive-dir=*)
            add_wal_archive_dir "${1#*=}"
            shift
            ;;
        --max-age-seconds)
            need_value "$1" "$#"
            MAX_AGE_SECONDS=$2
            shift 2
            ;;
        --max-age-seconds=*)
            MAX_AGE_SECONDS=${1#*=}
            shift
            ;;
        --max-rpo-seconds)
            need_value "$1" "$#"
            MAX_RPO_SECONDS=$2
            shift 2
            ;;
        --max-rpo-seconds=*)
            MAX_RPO_SECONDS=${1#*=}
            shift
            ;;
        --max-rto-seconds)
            need_value "$1" "$#"
            MAX_RTO_SECONDS=$2
            shift 2
            ;;
        --max-rto-seconds=*)
            MAX_RTO_SECONDS=${1#*=}
            shift
            ;;
        --max-wal-scan)
            need_value "$1" "$#"
            MAX_WAL_SCAN=$2
            shift 2
            ;;
        --max-wal-scan=*)
            MAX_WAL_SCAN=${1#*=}
            shift
            ;;
        --wal-segment-size)
            need_value "$1" "$#"
            WAL_SEGMENT_SIZE=$2
            shift 2
            ;;
        --wal-segment-size=*)
            WAL_SEGMENT_SIZE=${1#*=}
            shift
            ;;
        --verify-only|--no-restore)
            VERIFY_ONLY=1
            shift
            ;;
        --check|--dry-run)
            DRY_RUN=1
            shift
            ;;
        --mode)
            need_value "$1" "$#"
            MODE=$2
            shift 2
            ;;
        --mode=*)
            MODE=${1#*=}
            shift
            ;;
        --experimental-pgrust-pitr|--experimental-pgrust)
            EXPERIMENTAL_PGRUST_PITR=1
            shift
            ;;
        --pgrust-bin|--target-pg-bin)
            need_value "$1" "$#"
            PGRUST_BIN=$2
            shift 2
            ;;
        --pgrust-bin=*|--target-pg-bin=*)
            PGRUST_BIN=${1#*=}
            shift
            ;;
        --pgrust-sharedir|--target-pgrust-sharedir)
            need_value "$1" "$#"
            PGRUST_SHAREDIR=$2
            shift 2
            ;;
        --pgrust-sharedir=*|--target-pgrust-sharedir=*)
            PGRUST_SHAREDIR=${1#*=}
            shift
            ;;
        --require-library-extensions)
            REQUIRE_LIBRARY_EXTENSIONS=1
            shift
            ;;
        --expect-pgrc-archive-parts)
            need_value "$1" "$#"
            EXPECT_PGRC_PARTS=$2
            shift 2
            ;;
        --expect-pgrc-archive-parts=*)
            EXPECT_PGRC_PARTS=${1#*=}
            shift
            ;;
        --target-time|--recovery-target-time)
            need_value "$1" "$#"
            TARGET_TIME=$2
            shift 2
            ;;
        --target-time=*|--recovery-target-time=*)
            TARGET_TIME=${1#*=}
            shift
            ;;
        --target-lsn|--recovery-target-lsn)
            need_value "$1" "$#"
            TARGET_LSN=$2
            shift 2
            ;;
        --target-lsn=*|--recovery-target-lsn=*)
            TARGET_LSN=${1#*=}
            shift
            ;;
        --recovery-target)
            need_value "$1" "$#"
            if [[ "$2" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
                TARGET_LSN=$2
            else
                TARGET_TIME=$2
            fi
            shift 2
            ;;
        --recovery-target=*)
            _rt=${1#*=}
            if [[ "$_rt" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
                TARGET_LSN=$_rt
            else
                TARGET_TIME=$_rt
            fi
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
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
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
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR=$2
            WORK_DIR_EXPLICIT=1
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
            WORK_DIR_EXPLICIT=1
            shift
            ;;
        --keep-work)
            KEEP_WORK=1
            shift
            ;;
        --report-json)
            need_value "$1" "$#"
            REPORT_JSON=$2
            shift 2
            ;;
        --report-json=*)
            REPORT_JSON=${1#*=}
            shift
            ;;
        --report-markdown|--output)
            need_value "$1" "$#"
            REPORT_MARKDOWN=$2
            shift 2
            ;;
        --report-markdown=*|--output=*)
            REPORT_MARKDOWN=${1#*=}
            shift
            ;;
        --history-file|--history)
            need_value "$1" "$#"
            HISTORY_FILE=$2
            shift 2
            ;;
        --history-file=*|--history=*)
            HISTORY_FILE=${1#*=}
            shift
            ;;
        --now-epoch)
            need_value "$1" "$#"
            NOW_EPOCH_OVERRIDE=$2
            shift 2
            ;;
        --now-epoch=*)
            NOW_EPOCH_OVERRIDE=${1#*=}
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

[ -n "$BACKUP_DIR" ] || usage_error "missing --backup-dir DIR"
[ "$WAL_ARCHIVE_COUNT" -gt 0 ] || usage_error "missing --wal-archive-dir DIR (or --archive-dir DIR)"

case "$MODE" in
    native)
        if [ "$EXPERIMENTAL_PGRUST_PITR" -eq 1 ]; then
            usage_error "--experimental-pgrust-pitr requires --mode pgrust (native PG18 cadence needs no experimental acknowledgement)"
        fi
        if [ "$REQUIRE_LIBRARY_EXTENSIONS" -eq 1 ]; then
            usage_error "--require-library-extensions requires --mode pgrust"
        fi
        if [ -n "$PGRUST_BIN" ]; then
            usage_error "--pgrust-bin requires --mode pgrust"
        fi
        if [ -n "$PGRUST_SHAREDIR" ]; then
            usage_error "--pgrust-sharedir requires --mode pgrust"
        fi
        if [ -n "$EXPECT_PGRC_PARTS" ]; then
            usage_error "--expect-pgrc-archive-parts requires --mode pgrust"
        fi
        ;;
    pgrust)
        if [ "$EXPERIMENTAL_PGRUST_PITR" -ne 1 ]; then
            gate_error "--mode pgrust is gated/experimental: pgrust self-PITR is not production-validated; pass --mode pgrust --experimental-pgrust-pitr and --pgrust-bin DIR to run the experimental self-PITR cadence"
        fi
        if [ -z "$PGRUST_BIN" ]; then
            usage_error "--mode pgrust requires --pgrust-bin DIR (pgrust artifact bin directory)"
        fi
        ;;
    *) usage_error "--mode must be native or pgrust, got '$MODE'" ;;
esac

if ! is_uint "$MAX_AGE_SECONDS"; then
    usage_error "--max-age-seconds must be a non-negative integer, got '$MAX_AGE_SECONDS'"
fi
if ! is_uint "$MAX_RPO_SECONDS"; then
    usage_error "--max-rpo-seconds must be a non-negative integer, got '$MAX_RPO_SECONDS'"
fi
if [ -n "$MAX_RTO_SECONDS" ] && ! is_uint "$MAX_RTO_SECONDS"; then
    usage_error "--max-rto-seconds must be a non-negative integer, got '$MAX_RTO_SECONDS'"
fi
if ! is_uint "$MAX_WAL_SCAN"; then
    usage_error "--max-wal-scan must be a non-negative integer, got '$MAX_WAL_SCAN'"
fi
if [ -n "$EXPECT_PGRC_PARTS" ] && ! is_uint "$EXPECT_PGRC_PARTS"; then
    usage_error "--expect-pgrc-archive-parts must be a non-negative integer, got '$EXPECT_PGRC_PARTS'"
fi
if ! is_uint "$WAL_SEGMENT_SIZE" || [ "$WAL_SEGMENT_SIZE" -lt 1024 ]; then
    usage_error "--wal-segment-size must be an integer >= 1024, got '$WAL_SEGMENT_SIZE'"
fi
if [ $((4294967296 % WAL_SEGMENT_SIZE)) -ne 0 ]; then
    usage_error "--wal-segment-size must divide 4GB evenly, got '$WAL_SEGMENT_SIZE'"
fi
if ! is_uint "$PORT"; then
    usage_error "--port must be a positive integer"
fi
if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    usage_error "--port must be between 1 and 65535"
fi
if [ "$PORT" -eq 5432 ]; then
    usage_error "--port must not be the default PostgreSQL port 5432"
fi
if ! is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be a positive integer"
fi
if ! is_uint "$ARCHIVE_WAIT" || [ "$ARCHIVE_WAIT" -lt 1 ]; then
    usage_error "--archive-wait must be a positive integer"
fi
if [ -n "$NOW_EPOCH_OVERRIDE" ] && ! is_uint "$NOW_EPOCH_OVERRIDE"; then
    usage_error "--now-epoch must be a non-negative integer, got '$NOW_EPOCH_OVERRIDE'"
fi
NOW_EPOCH=${NOW_EPOCH_OVERRIDE:-$(date +%s)}
NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)

if [ -n "$TARGET_TIME" ] && [ -n "$TARGET_LSN" ]; then
    usage_error "--target-time and --target-lsn are mutually exclusive"
fi
if [ -n "$TARGET_TIME" ]; then
    case "$TARGET_TIME" in
        now)
            usage_error "--target-time now is not allowed in cadence (it requires mutating source WAL state); use an explicit timestamp"
            ;;
        *$'\n'*)
            usage_error "--target-time must not contain newlines"
            ;;
    esac
fi
if [ -n "$TARGET_LSN" ]; then
    if [[ ! "$TARGET_LSN" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
        usage_error "--target-lsn must look like X/Y (hex LSN), got '$TARGET_LSN'"
    fi
fi
if [ -n "$TARGET_TIMELINE" ]; then
    case "$TARGET_TIMELINE" in
        latest) ;;
        *)
            if ! is_uint "$TARGET_TIMELINE" || [ "$TARGET_TIMELINE" -lt 1 ]; then
                usage_error "--target-timeline must be latest or a positive integer, got '$TARGET_TIMELINE'"
            fi
            ;;
    esac
fi
if [ -n "$EXPECT_TIMELINE" ]; then
    if ! is_uint "$EXPECT_TIMELINE" || [ "$EXPECT_TIMELINE" -lt 1 ]; then
        usage_error "--expect-timeline must be a positive integer, got '$EXPECT_TIMELINE'"
    fi
fi

i=0
while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
    _t=${EXPECT_ROWS_TABLES[$i]}
    _found=0
    j=0
    while [ "$j" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$j]}" = "$_t" ]; then
            _found=1
            break
        fi
        j=$((j + 1))
    done
    if [ "$_found" -ne 1 ]; then
        usage_error "--expect-rows references table '$_t' that is not listed with --table"
    fi
    i=$((i + 1))
done
i=0
while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
    _t=${EXPECT_CHECKSUM_TABLES[$i]}
    _found=0
    j=0
    while [ "$j" -lt "$TABLE_COUNT" ]; do
        if [ "${TABLES[$j]}" = "$_t" ]; then
            _found=1
            break
        fi
        j=$((j + 1))
    done
    if [ "$_found" -ne 1 ]; then
        usage_error "--expect-checksum references table '$_t' that is not listed with --table"
    fi
    i=$((i + 1))
done

if [ "$DRY_RUN" -eq 1 ]; then
    MODE_STR="dry-run"
elif [ "$VERIFY_ONLY" -eq 1 ]; then
    MODE_STR="verify-only"
else
    MODE_STR="full"
fi
if [ "$VERIFY_ONLY" -eq 0 ]; then
    DRILL_REQUESTED=1
fi

# --- Small helpers ----------------------------------------------------------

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

sha256_stdin() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | awk '{print $1}'
    else
        return 1
    fi
}

file_mtime() {
    local file=$1 out
    if out=$(stat -c %Y "$file" 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(stat -f %m "$file" 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

file_size() {
    local file=$1
    wc -c < "$file" | tr -d ' '
}

iso_utc_now() {
    local epoch=$1
    date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || \
        date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
}

utc_datetime() {
    local epoch=$1
    date -u -d "@$epoch" +"%Y-%m-%d %H:%M:%S+00" 2>/dev/null || \
        date -u -r "$epoch" +"%Y-%m-%d %H:%M:%S+00" 2>/dev/null
}

parse_time_epoch() {
    local str=$1 out
    if out=$(date -u -d "$str" +%s 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        if out=$(python3 - "$str" <<'PY' 2>/dev/null
import datetime, sys
s = sys.argv[1].strip()
for fmt in ("%Y-%m-%d %H:%M:%S %Z", "%Y-%m-%d %H:%M:%S%z", "%Y-%m-%d %H:%M:%S.%f %Z",
            "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S%z"):
    try:
        dt = datetime.datetime.strptime(s, fmt)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        print(int(dt.timestamp()))
        raise SystemExit(0)
    except ValueError:
        pass
raise SystemExit(1)
PY
        ); then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

NOW_ISO=$(iso_utc_now "$NOW_EPOCH" 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)

fsync_path() {
    local path=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" <<'PY' || return 1
import os
import sys

path = sys.argv[1]
flags = os.O_RDONLY
if hasattr(os, "O_DIRECTORY") and os.path.isdir(path):
    flags |= os.O_DIRECTORY
fd = os.open(path, flags)
try:
    os.fsync(fd)
finally:
    os.close(fd)
PY
    elif command -v sync >/dev/null 2>&1; then
        sync >/dev/null 2>&1 || return 1
    fi
    return 0
}

json_escape() {
    printf '%s' "$1" | awk '
        BEGIN { ORS = "" }
        NR > 1 { printf "\\n" }
        {
            gsub(/\\/, "\\\\")
            gsub(/"/, "\\\"")
            gsub(/\t/, "\\t")
            gsub(/\r/, "\\r")
            printf "%s", $0
        }
    '
}

json_q() {
    printf '"%s"' "$(json_escape "$1")"
}

json_nullable_q() {
    if [ -n "$1" ]; then
        json_q "$1"
    else
        printf 'null'
    fi
}

json_b() {
    if [ "$1" -eq 1 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

json_nullable_num() {
    if [ -n "$1" ]; then
        printf '%s' "$1"
    else
        printf 'null'
    fi
}

json_string_array() {
    local first=1 out="[" val
    for val in "$@"; do
        if [ "$first" -eq 0 ]; then
            out="$out, "
        fi
        out="$out$(json_q "$val")"
        first=0
    done
    printf '%s]' "$out"
}

md_escape() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/|/\\|/g'
}

pass_check() {
    CHECKS_NAME[CHECK_COUNT]=$1
    CHECKS_STATUS[CHECK_COUNT]="PASS"
    CHECKS_DETAIL[CHECK_COUNT]=$2
    CHECK_COUNT=$((CHECK_COUNT + 1))
}

fail_check() {
    local name=$1 detail=$2
    CHECKS_NAME[CHECK_COUNT]=$name
    CHECKS_STATUS[CHECK_COUNT]="FAIL"
    CHECKS_DETAIL[CHECK_COUNT]=$detail
    CHECK_COUNT=$((CHECK_COUNT + 1))
    ERRORS[ERROR_COUNT]=$detail
    ERROR_COUNT=$((ERROR_COUNT + 1))
}

warn_check() {
    local msg=$1
    WARNINGS[WARNING_COUNT]=$msg
    WARNING_COUNT=$((WARNING_COUNT + 1))
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${TMP_REPORT_JSON:-}" ] && [ -e "$TMP_REPORT_JSON" ]; then
        rm -f -- "$TMP_REPORT_JSON"
    fi
    if [ -n "${TMP_REPORT_MD:-}" ] && [ -e "$TMP_REPORT_MD" ]; then
        rm -f -- "$TMP_REPORT_MD"
    fi
    if [ "$WORK_DIR_EXPLICIT" -eq 0 ] && [ "$KEEP_WORK" -eq 0 ] && [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Resolve directories and tools ------------------------------------------

BACKUP_DIR_RESOLVED=""
WAL_DIR_RESOLVED=()

if [ ! -e "$BACKUP_DIR" ]; then
    fail_check "backup-dir" "backup directory does not exist: $BACKUP_DIR"
elif [ ! -d "$BACKUP_DIR" ]; then
    fail_check "backup-dir" "backup path is not a directory: $BACKUP_DIR"
elif [ ! -r "$BACKUP_DIR" ]; then
    fail_check "backup-dir" "backup directory is not readable: $BACKUP_DIR"
else
    BACKUP_DIR_RESOLVED=$(cd "$BACKUP_DIR" && pwd -P) || fail_check "backup-dir" "cannot resolve backup directory: $BACKUP_DIR"
fi

i=0
while [ "$i" -lt "$WAL_ARCHIVE_COUNT" ]; do
    _dir=${WAL_ARCHIVE_INPUTS[$i]}
    if [ ! -e "$_dir" ]; then
        fail_check "wal-archive-dir" "WAL archive directory does not exist: $_dir"
    elif [ ! -d "$_dir" ]; then
        fail_check "wal-archive-dir" "WAL archive path is not a directory: $_dir"
    elif [ ! -r "$_dir" ]; then
        fail_check "wal-archive-dir" "WAL archive directory is not readable: $_dir"
    else
        _resolved=$(cd "$_dir" && pwd -P) || _resolved=""
        if [ -z "$_resolved" ]; then
            fail_check "wal-archive-dir" "cannot resolve WAL archive directory: $_dir"
        else
            _dup=0
            j=0
            while [ "$j" -lt "$WAL_DIR_COUNT" ]; do
                if [ "${WAL_DIR_RESOLVED[$j]}" = "$_resolved" ]; then
                    _dup=1
                    break
                fi
                j=$((j + 1))
            done
            if [ "$_dup" -eq 1 ]; then
                warn_check "duplicate WAL archive directory ignored: $_resolved"
            else
                WAL_DIR_RESOLVED[WAL_DIR_COUNT]=$_resolved
                WAL_DIR_COUNT=$((WAL_DIR_COUNT + 1))
            fi
        fi
    fi
    i=$((i + 1))
done

if [ "$WAL_DIR_COUNT" -eq 0 ]; then
    fail_check "wal-archive-dir" "no usable WAL archive directory configured"
else
    pass_check "wal-archive-dir" "$WAL_DIR_COUNT readable WAL archive directory(ies)"
fi

resolve_pg_tool() {
    local tool=$1 path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ -x "$path" ]; then
            printf '%s\n' "$path"
            return 0
        fi
        return 1
    fi
    path=$(command -v "$tool" 2>/dev/null || true)
    if [ -n "$path" ] && [ -x "$path" ]; then
        printf '%s\n' "$path"
        return 0
    fi
    return 1
}

check_tool_major18() {
    local label=$1 tool=$2 version major
    if ! version=$("$tool" --version 2>/dev/null); then
        fail_check "tool-version" "failed to run '$tool --version' for $label"
        return 1
    fi
    major=$(printf '%s\n' "$version" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        fail_check "tool-version" "cannot parse PostgreSQL major version for $label: $version"
        return 1
    fi
    if [ "$major" != "18" ]; then
        fail_check "tool-version" "$label must be PostgreSQL 18 (found major $major: $version)"
        return 1
    fi
    return 0
}

resolve_pgrust_artifact() {
    [ "$MODE" = pgrust ] || return 0
    PGRUST_ARTIFACT_OK=0
    if [ ! -d "$PGRUST_BIN" ]; then
        fail_check "pgrust-bin" "pgrust artifact directory does not exist: $PGRUST_BIN"
        return 0
    fi
    PGRUST_BIN_RESOLVED=$(cd "$PGRUST_BIN" && pwd -P) || {
        fail_check "pgrust-bin" "cannot resolve pgrust artifact directory: $PGRUST_BIN"
        return 0
    }
    local ppostgres="$PGRUST_BIN_RESOLVED/postgres" ppsql="$PGRUST_BIN_RESOLVED/psql"
    local pver="" ppsqlver="" pmajor="" ppsqlmajor=""
    if [ ! -x "$ppostgres" ]; then
        fail_check "pgrust-bin" "pgrust artifact is missing executable postgres: $ppostgres"
        return 0
    fi
    if [ ! -x "$ppsql" ]; then
        fail_check "pgrust-bin" "pgrust artifact is missing executable psql: $ppsql"
        return 0
    fi
    if ! pver=$("$ppostgres" --version 2>/dev/null); then
        fail_check "pgrust-bin" "failed to run pgrust postgres --version: $ppostgres"
        return 0
    fi
    case "$pver" in
        *pgrust*|*PGRUST*) ;;
        *)
            fail_check "pgrust-bin" "artifact mismatch: pgrust postgres must report pgrust, got: $pver"
            return 0
            ;;
    esac
    pmajor=$(printf '%s\n' "$pver" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$pmajor" != "18" ]; then
        fail_check "pgrust-bin" "artifact mismatch: pgrust postgres must be PostgreSQL 18 compatible (major 18), got: $pver"
        return 0
    fi
    if ! ppsqlver=$("$ppsql" --version 2>/dev/null); then
        fail_check "pgrust-bin" "failed to run pgrust psql --version: $ppsql"
        return 0
    fi
    case "$ppsqlver" in
        *pgrust*|*PGRUST*) ;;
        *)
            fail_check "pgrust-bin" "artifact mismatch: pgrust psql must report pgrust, got: $ppsqlver"
            return 0
            ;;
    esac
    ppsqlmajor=$(printf '%s\n' "$ppsqlver" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$ppsqlmajor" != "18" ]; then
        fail_check "pgrust-bin" "artifact mismatch: pgrust psql must be PostgreSQL 18 compatible (major 18), got: $ppsqlver"
        return 0
    fi
    local share=""
    PGRUST_SHAREDIR_SOURCE=""
    if [ -n "$PGRUST_SHAREDIR" ]; then
        share=$PGRUST_SHAREDIR
        PGRUST_SHAREDIR_SOURCE="--pgrust-sharedir"
    elif [ -n "${PGRUST_PGSHAREDIR:-}" ]; then
        share=$PGRUST_PGSHAREDIR
        PGRUST_SHAREDIR_SOURCE="PGRUST_PGSHAREDIR"
    else
        share="$PGRUST_BIN_RESOLVED/share"
        PGRUST_SHAREDIR_SOURCE="bin/share"
    fi
    if [ ! -d "$share" ]; then
        fail_check "pgrust-sharedir" "pgrust share tree does not exist: $share (set --pgrust-sharedir or place share beside --pgrust-bin)"
        return 0
    fi
    PGRUST_SHAREDIR_RESOLVED=$(cd "$share" && pwd -P) || {
        fail_check "pgrust-sharedir" "cannot resolve pgrust share tree: $share"
        return 0
    }
    if [ ! -f "$PGRUST_SHAREDIR_RESOLVED/postgres.bki" ]; then
        fail_check "pgrust-sharedir" "pgrust share tree is missing postgres.bki: $PGRUST_SHAREDIR_RESOLVED"
        return 0
    fi
    if [ ! -d "$PGRUST_SHAREDIR_RESOLVED/timezone" ]; then
        fail_check "pgrust-sharedir" "pgrust share tree is missing timezone/: $PGRUST_SHAREDIR_RESOLVED"
        return 0
    fi
    if [ "$REQUIRE_LIBRARY_EXTENSIONS" -eq 1 ]; then
        local ext ext_ok=1 ext_json=""
        local ext_checked=()
        for ext in pgcrypto hstore uuid-ossp; do
            if [ ! -r "$PGRUST_SHAREDIR_RESOLVED/extension/$ext.control" ] || [ ! -s "$PGRUST_SHAREDIR_RESOLVED/extension/$ext.control" ]; then
                fail_check "pgrust-library-extensions" "required library-backed extension control missing/empty in pgrust share: extension/$ext.control"
                ext_ok=0
            else
                ext_checked[${#ext_checked[@]}]=$ext
            fi
        done
        local ei=0
        ext_json="["
        while [ "$ei" -lt "${#ext_checked[@]}" ]; do
            if [ "$ei" -gt 0 ]; then ext_json="$ext_json, "; fi
            ext_json="$ext_json$(json_q "${ext_checked[$ei]}")"
            ei=$((ei + 1))
        done
        ext_json="$ext_json]"
        LIBRARY_EXTENSIONS_JSON=$ext_json
        if [ "$ext_ok" -eq 1 ]; then
            pass_check "pgrust-library-extensions" "full-feature pgrust share contains pgcrypto/hstore/uuid-ossp extension controls (not a runtime load test)"
        fi
    fi
    PGRUST_ARTIFACT_VERSION=$pver
    PGRUST_ARTIFACT_OK=1
    pass_check "pgrust-bin" "pgrust artifact validated: $pver (psql: $ppsqlver; share: $PGRUST_SHAREDIR_RESOLVED via $PGRUST_SHAREDIR_SOURCE)"
    return 0
}

resolve_tools() {
    [ "$TOOL_CHECKED" -eq 1 ] && return 0
    TOOL_CHECKED=1
    TOOL_OK=1
    if [ -n "$PG_BIN" ]; then
        if [ ! -d "$PG_BIN" ]; then
            fail_check "pg-bin" "--pg-bin directory does not exist: $PG_BIN"
            TOOL_OK=0
            return 0
        fi
        PG_BIN=$(cd "$PG_BIN" && pwd -P) || PG_BIN=""
    fi
    if PG_VERIFYBACKUP_BIN=$(resolve_pg_tool pg_verifybackup); then
        if ! check_tool_major18 pg_verifybackup "$PG_VERIFYBACKUP_BIN"; then
            PG_VERIFYBACKUP_BIN=""
            TOOL_OK=0
        fi
    fi
    if PG_WALDUMP_BIN=$(resolve_pg_tool pg_waldump); then
        if ! check_tool_major18 pg_waldump "$PG_WALDUMP_BIN"; then
            PG_WALDUMP_BIN=""
            TOOL_OK=0
        fi
    else
        fail_check "pg-waldump" "required pg_waldump (PostgreSQL 18) not found; set --pg-bin/PG_BIN or PATH"
        TOOL_OK=0
    fi
    if [ "$DRILL_REQUESTED" -eq 1 ]; then
        if [ "$MODE" = pgrust ]; then
            if [ -z "$PG_VERIFYBACKUP_BIN" ]; then
                fail_check "pg-verifybackup" "required official PostgreSQL 18 pg_verifybackup not found for pgrust self-restore drill; set --pg-bin/PG_BIN or PATH"
                TOOL_OK=0
            fi
            if PG_PSQL_BIN=$(resolve_pg_tool psql); then
                check_tool_major18 psql "$PG_PSQL_BIN" || { TOOL_OK=0; PG_PSQL_BIN=""; }
            else
                fail_check "psql" "required official PostgreSQL 18 psql not found; set --pg-bin/PG_BIN or PATH"
                TOOL_OK=0
            fi
        else
            if PG_BASEBACKUP_BIN=$(resolve_pg_tool pg_basebackup); then
                check_tool_major18 pg_basebackup "$PG_BASEBACKUP_BIN" || { TOOL_OK=0; PG_BASEBACKUP_BIN=""; }
            else
                fail_check "pg-basebackup" "required pg_basebackup (PostgreSQL 18) not found; set --pg-bin/PG_BIN or PATH"
                TOOL_OK=0
            fi
            if PG_PSQL_BIN=$(resolve_pg_tool psql); then
                check_tool_major18 psql "$PG_PSQL_BIN" || { TOOL_OK=0; PG_PSQL_BIN=""; }
            else
                fail_check "psql" "required psql (PostgreSQL 18) not found; set --pg-bin/PG_BIN or PATH"
                TOOL_OK=0
            fi
            if PG_POSTGRES_BIN=$(resolve_pg_tool postgres); then
                check_tool_major18 postgres "$PG_POSTGRES_BIN" || { TOOL_OK=0; PG_POSTGRES_BIN=""; }
            else
                fail_check "postgres" "required postgres (PostgreSQL 18) not found; set --pg-bin/PG_BIN or PATH"
                TOOL_OK=0
            fi
        fi
        if [ ! -f "$PITR_SCRIPT" ] || [ ! -r "$PITR_SCRIPT" ]; then
            fail_check "pitr-script" "PITR drill script is missing or unreadable: $PITR_SCRIPT"
            TOOL_OK=0
        fi
    fi
    if [ "$TOOL_OK" -eq 1 ]; then
        if [ "$MODE" = pgrust ]; then
            pass_check "pg-tools" "official PostgreSQL 18 tools resolved for pgrust cadence (pg_waldump${PG_VERIFYBACKUP_BIN:+ pg_verifybackup}${PG_PSQL_BIN:+ psql}; official pg_basebackup/native postgres not required for offline self-restore)"
        else
            pass_check "pg-tools" "PostgreSQL 18 tools resolved (pg_waldump${PG_VERIFYBACKUP_BIN:+ pg_verifybackup}${PG_BASEBACKUP_BIN:+ pg_basebackup psql postgres})"
        fi
    fi
    return 0
}

# --- Discover and validate base backup --------------------------------------

discover_basebackup() {
    local root=$1 d m best="" best_mtime="" cand_count=0
    if [ -f "$root/backup_manifest" ]; then
        BASE_DIR=$root
        return 0
    fi
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ -f "$d/backup_manifest" ] || continue
        m=$(file_mtime "$d/backup_manifest") || continue
        cand_count=$((cand_count + 1))
        if [ -z "$best" ] || [ "$m" -gt "$best_mtime" ] || { [ "$m" -eq "$best_mtime" ] && [[ "$d" > "$best" ]]; }; then
            best=$d
            best_mtime=$m
        fi
    done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | LC_ALL=C sort)
    if [ -z "$best" ]; then
        return 1
    fi
    BASE_DIR=$best
    BASE_MTIME=$best_mtime
    return 0
}

manifest_verify_builtin() {
    local manifest=$1 root=$2 format=$3
    if ! command -v python3 >/dev/null 2>&1; then
        printf 'python3 is required for the built-in manifest verifier when pg_verifybackup is unavailable\n'
        return 1
    fi
    python3 - "$manifest" "$root" "$format" <<'PY'
import hashlib
import json
import os
import sys

manifest_path, root, fmt = sys.argv[1], sys.argv[2], sys.argv[3]

# CRC32C (Castagnoli) reflected implementation matching PostgreSQL.
_CRC_TABLE = []
for _i in range(256):
    _c = _i
    for _ in range(8):
        _c = (_c >> 1) ^ (0x82F63B78 if (_c & 1) else 0)
    _CRC_TABLE.append(_c)


def crc32c_update(crc, data):
    crc ^= 0xFFFFFFFF
    for b in data:
        crc = _CRC_TABLE[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


def fail(msg):
    sys.stderr.write("manifest verification failed: %s\n" % msg)
    raise SystemExit(1)


try:
    raw = open(manifest_path, "rb").read()
except OSError as exc:
    fail("cannot read backup_manifest: %s" % exc)
try:
    doc = json.loads(raw.decode("utf-8"))
except Exception as exc:
    fail("backup_manifest is not valid JSON: %s" % exc)
if not isinstance(doc, dict):
    fail("backup_manifest root is not a JSON object")
files = doc.get("Files")
if not isinstance(files, list) or not files:
    fail("backup_manifest has no Files entries")
manifest_checksum = doc.get("Manifest-Checksum")
if not isinstance(manifest_checksum, str) or len(manifest_checksum) != 64:
    fail("backup_manifest missing 64-hex Manifest-Checksum")
key_pos = raw.find(b'"Manifest-Checksum"')
if key_pos < 0:
    fail("backup_manifest missing Manifest-Checksum field")
computed_manifest = hashlib.sha256(raw[:key_pos]).hexdigest()
if computed_manifest.lower() != manifest_checksum.lower():
    fail("Manifest-Checksum mismatch: expected %s computed %s" % (manifest_checksum, computed_manifest))

tar_Members = {}

def open_tars():
    import tarfile
    for name in sorted(os.listdir(root)):
        if name in ("backup_manifest",):
            continue
        if name == "base.tar" or name == "pg_wal.tar" or name.endswith(".tar") or name.endswith(".tar.gz"):
            path = os.path.join(root, name)
            if not os.path.isfile(path) or os.path.islink(path):
                fail("unexpected non-regular tar member: %s" % name)
            try:
                tf = tarfile.open(path, "r:*")
            except Exception as exc:
                fail("cannot open tar member %s: %s" % (name, exc))
            for member in tf:
                if not member.isfile():
                    continue
                mname = member.name
                while mname.startswith("./"):
                    mname = mname[2:]
                mname = mname.rstrip("/")
                if mname in tar_Members:
                    fail("duplicate tar member: %s" % mname)
                tar_Members[mname] = (tf, member)

def checksum_bytes(data, algo):
    algo_u = algo.upper()
    if algo_u == "CRC32C":
        return "%08x" % crc32c_update(0, data)
    if algo_u in ("SHA224", "SHA256", "SHA384", "SHA512"):
        return hashlib.new(algo_u.lower(), data).hexdigest()
    fail("unsupported manifest checksum algorithm: %s" % algo)

if fmt != "plain":
    open_tars()

listed = set()
for entry in files:
    if not isinstance(entry, dict):
        fail("non-object entry in Files")
    path = entry.get("Path")
    if not isinstance(path, str) or not path or path.startswith("/") or ".." in path.split("/"):
        fail("invalid manifest file path: %r" % (path,))
    if path in listed:
        fail("duplicate manifest file path: %s" % path)
    listed.add(path)
    size = entry.get("Size")
    if not isinstance(size, int) or size < 0:
        fail("invalid Size for %s" % path)
    algo = entry.get("Checksum-Algorithm")
    want = entry.get("Checksum")
    if not isinstance(algo, str) or not isinstance(want, str):
        fail("missing checksum metadata for %s" % path)
    if fmt == "plain":
        full = os.path.join(root, path)
        if not os.path.lexists(full):
            fail("missing file from manifest: %s" % path)
        if os.path.islink(full) or not os.path.isfile(full):
            fail("manifest entry is not a regular file: %s" % path)
        st = os.stat(full)
        if st.st_size != size:
            fail("size mismatch for %s: manifest %d actual %d" % (path, size, st.st_size))
        h = 0
        hasher = None
        algo_u = algo.upper()
        if algo_u == "CRC32C":
            h = 0
        elif algo_u in ("SHA224", "SHA256", "SHA384", "SHA512"):
            hasher = hashlib.new(algo_u.lower())
        else:
            fail("unsupported manifest checksum algorithm: %s" % algo)
        try:
            with open(full, "rb") as fh:
                while True:
                    chunk = fh.read(1024 * 1024)
                    if not chunk:
                        break
                    if hasher is not None:
                        hasher.update(chunk)
                    else:
                        h = crc32c_update(h, chunk)
        except OSError as exc:
            fail("cannot read %s: %s" % (path, exc))
        got = ("%08x" % h) if hasher is None else hasher.hexdigest()
    else:
        if path not in tar_Members:
            fail("missing tar member from manifest: %s" % path)
        tf, member = tar_Members[path]
        if member.size != size:
            fail("size mismatch for tar member %s: manifest %d actual %d" % (path, size, member.size))
        tricky = tf.extractfile(member)
        if tricky is None:
            fail("cannot read tar member: %s" % path)
        h = 0
        hasher = None
        algo_u = algo.upper()
        if algo_u == "CRC32C":
            h = 0
        elif algo_u in ("SHA224", "SHA256", "SHA384", "SHA512"):
            hasher = hashlib.new(algo_u.lower())
        else:
            fail("unsupported manifest checksum algorithm: %s" % algo)
        while True:
            chunk = tricky.read(1024 * 1024)
            if not chunk:
                break
            if hasher is not None:
                hasher.update(chunk)
            else:
                h = crc32c_update(h, chunk)
        got = ("%08x" % h) if hasher is None else hasher.hexdigest()
    if got.lower() != want.lower():
        fail("checksum mismatch for %s: manifest %s actual %s" % (path, want, got))

if fmt == "plain":
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root)
            if rel == "backup_manifest":
                continue
            if os.path.islink(full):
                fail("unexpected symlink in backup: %s" % rel)
            if rel not in listed:
                fail("unexpected extra file not in manifest: %s" % rel)
    if "backup_label" not in listed:
        fail("backup_manifest does not list backup_label")
print("builtin manifest verified: files=%d manifest_checksum=self" % len(listed))
PY
}

validate_basebackup() {
    local root=$BASE_DIR
    BASE_MANIFEST="$root/backup_manifest"
    if [ ! -f "$BASE_MANIFEST" ]; then
        fail_check "basebackup-manifest" "basebackup directory is missing backup_manifest: $root"
        return 0
    fi
    if [ -L "$BASE_MANIFEST" ] || [ ! -r "$BASE_MANIFEST" ]; then
        fail_check "basebackup-manifest" "backup_manifest is not a readable regular file: $BASE_MANIFEST"
        return 0
    fi
    if [ -f "$root/PG_VERSION" ] && [ -f "$root/backup_label" ]; then
        BASE_FORMAT="plain"
        if [ -L "$root/PG_VERSION" ] || [ -L "$root/backup_label" ]; then
            fail_check "basebackup-format" "plain basebackup contains symlinked PG_VERSION/backup_label: $root"
            return 0
        fi
        pass_check "basebackup-format" "plain-format pg_basebackup set: $root"
    elif [ -f "$root/base.tar" ] || [ -f "$root/base.tar.gz" ]; then
        BASE_FORMAT="tar"
        local t base
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            base=$(basename "$t")
            if [ "$base" = "backup_manifest" ]; then
                continue
            fi
            if [ -L "$t" ] || [ ! -f "$t" ]; then
                fail_check "basebackup-format" "tar basebackup contains non-regular file: $t"
                return 0
            fi
            case "$base" in
                base.tar|base.tar.gz|pg_wal.tar|pg_wal.tar.gz) BASE_TAR_FILES[${#BASE_TAR_FILES[@]}]=$t ;;
                *.tar|*.tar.gz) 
                    fail_check "basebackup-tablespaces" "tar basebackup with tablespace tar '$base' is not supported by the disposable single-dir drill; use plain format or extract/relocate manually"
                    return 0
                    ;;
            esac
        done < <(find "$root" -mindepth 1 -maxdepth 1 -type f -print 2>/dev/null | LC_ALL=C sort)
        pass_check "basebackup-format" "tar-format pg_basebackup set: $root"
    else
        fail_check "basebackup-format" "basebackup set is neither plain (PG_VERSION+backup_label) nor tar (base.tar[.gz]): $root"
        return 0
    fi

    if [ "$BASE_MTIME" = "" ]; then
        BASE_MTIME=$(file_mtime "$BASE_MANIFEST" 2>/dev/null || printf '%s' "$NOW_EPOCH")
    fi

    # Verify manifest with official pg_verifybackup when available; otherwise
    # fall back to the built-in JSON/checksum verifier (requires python3).
    if [ -n "$PG_VERIFYBACKUP_BIN" ]; then
        local vout log_file rc
        log_file="$(mktemp "${TMPDIR:-/tmp}/pgrust-pitr-verify.XXXXXX" 2>/dev/null)" || log_file=""
        if [ -n "$BASE_FORMAT" ] && [ "$BASE_FORMAT" = "tar" ]; then
            set +e
            "$PG_VERIFYBACKUP_BIN" -n -F t -m "$BASE_MANIFEST" "$root" >"${log_file:-/dev/null}" 2>&1
            rc=$?
            set -e
        else
            set +e
            "$PG_VERIFYBACKUP_BIN" -n -m "$BASE_MANIFEST" "$root" >"${log_file:-/dev/null}" 2>&1
            rc=$?
            set -e
        fi
        if [ "$rc" -eq 0 ]; then
            MANIFEST_VERIFIED=1
            MANIFEST_VERIFIED_BY="pg_verifybackup"
            pass_check "basebackup-manifest" "pg_verifybackup -n verified backup_manifest and files"
        else
            vout=$(tail -n 5 "${log_file:-/dev/null}" 2>/dev/null | tr '\n' ' ')
            fail_check "basebackup-manifest" "pg_verifybackup failed (rc=$rc): $vout"
        fi
        if [ -n "$log_file" ]; then rm -f -- "$log_file"; fi
    else
        local bout brc
        set +e
        bout=$(manifest_verify_builtin "$BASE_MANIFEST" "$root" "$BASE_FORMAT" 2>&1)
        brc=$?
        set -e
        if [ "$brc" -eq 0 ]; then
            MANIFEST_VERIFIED=1
            MANIFEST_VERIFIED_BY="builtin-manifest-json"
            pass_check "basebackup-manifest" "$bout"
        else
            fail_check "basebackup-manifest" "built-in manifest verification failed: $(printf '%s' "$bout" | tr '\n' ' ')"
        fi
    fi

    if [ "$BASE_FORMAT" != "plain" ]; then
        if [ "$BASE_MTIME" != "" ] && is_uint "$BASE_MTIME"; then
            BASE_START_EPOCH=$BASE_MTIME
            BASE_START_TIME=$(iso_utc_now "$BASE_START_EPOCH" 2>/dev/null || printf 'unknown')
            pass_check "basebackup-start" "tar-format backup age anchored to backup_manifest mtime"
        else
            fail_check "basebackup-start" "cannot determine backup age/timestamp from tar manifest mtime"
        fi
        return 0
    fi

    # Parse backup_label.
    local line start_line start_time_line start_tli_line
    start_line=$(grep -m 1 '^START WAL LOCATION:' "$root/backup_label" 2>/dev/null || true)
    start_time_line=$(grep -m 1 '^START TIME:' "$root/backup_label" 2>/dev/null || true)
    start_tli_line=$(grep -m 1 '^START TIMELINE:' "$root/backup_label" 2>/dev/null || true)
    if [ -z "$start_line" ]; then
        fail_check "basebackup-label" "backup_label is missing START WAL LOCATION"
    else
        BASE_START_LSN=$(printf '%s' "$start_line" | sed -n 's/^START WAL LOCATION:[[:space:]]*\([0-9A-Fa-f]*\/[0-9A-Fa-f]*\).*/\1/p')
        BASE_START_FILE=$(printf '%s' "$start_line" | sed -n 's/.*(file \([0-9A-F]\{24\}\)).*/\1/p')
        if [ -z "$BASE_START_LSN" ] || [ -z "$BASE_START_FILE" ]; then
            fail_check "basebackup-label" "cannot parse START WAL LOCATION from backup_label: $start_line"
        elif [[ ! "$BASE_START_LSN" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
            fail_check "basebackup-label" "invalid START WAL LOCATION LSN in backup_label: $BASE_START_LSN"
        else
            pass_check "basebackup-label" "START WAL LOCATION=$BASE_START_LSN file=$BASE_START_FILE"
        fi
    fi
    if [ -n "$start_tli_line" ]; then
        BASE_START_TIMELINE=$(printf '%s' "$start_tli_line" | sed -n 's/^START TIMELINE:[[:space:]]*\([0-9][0-9]*\).*/\1/p')
    fi
    if [ -z "$BASE_START_TIMELINE" ] && [ -n "$BASE_START_FILE" ]; then
        BASE_START_TIMELINE=$((16#${BASE_START_FILE:0:8}))
    fi
    if [ -n "$BASE_START_TIMELINE" ]; then
        pass_check "basebackup-timeline" "START TIMELINE=$BASE_START_TIMELINE"
    else
        fail_check "basebackup-timeline" "cannot determine START TIMELINE from backup_label"
    fi
    if [ -z "$start_time_line" ]; then
        fail_check "basebackup-label" "backup_label is missing START TIME"
    else
        BASE_START_TIME=$(printf '%s' "$start_time_line" | sed -n 's/^START TIME:[[:space:]]*//p')
        if [ -z "$BASE_START_TIME" ]; then
            fail_check "basebackup-label" "backup_label START TIME is empty"
        elif ! BASE_START_EPOCH=$(parse_time_epoch "$BASE_START_TIME"); then
            fail_check "basebackup-label" "cannot parse backup_label START TIME '$BASE_START_TIME'"
            BASE_START_EPOCH=""
        else
            pass_check "basebackup-start" "START TIME=$BASE_START_TIME epoch=$BASE_START_EPOCH"
        fi
    fi

    # Parse manifest WAL-Ranges without requiring Python (works in minimal images).
    local ranges
    ranges=$(awk '
        /"Start-LSN"/ {
            line = $0
            re = "\"Timeline\"[[:space:]]*:[[:space:]]*[0-9]+[^}]*\"Start-LSN\"[[:space:]]*:[[:space:]]*\"[^\"]+\"[^}]*\"End-LSN\"[[:space:]]*:[[:space:]]*\"[^\"]+\""
            while (match(line, re)) {
                s = substr(line, RSTART, RLENGTH)
                line = substr(line, RSTART + RLENGTH)
                t = s; sub(/.*"Timeline"[[:space:]]*:[[:space:]]*/, "", t); sub(/[^0-9].*/, "", t)
                st = s; sub(/.*"Start-LSN"[[:space:]]*:[[:space:]]*"/, "", st); sub(/".*/, "", st)
                en = s; sub(/.*"End-LSN"[[:space:]]*:[[:space:]]*"/, "", en); sub(/".*/, "", en)
                print t "\t" st "\t" en
            }
        }' "$BASE_MANIFEST" 2>/dev/null || true)
    if [ -n "$ranges" ]; then
        while IFS=$'\t' read -r rt st en; do
            [ -n "$rt" ] || continue
            WAL_RANGES[WAL_RANGE_COUNT]="$rt:$st-$en"
            WAL_RANGE_COUNT=$((WAL_RANGE_COUNT + 1))
        done <<EOF
$ranges
EOF
        pass_check "basebackup-wal-ranges" "parsed $WAL_RANGE_COUNT WAL-Ranges entry(ies) from backup_manifest"
    else
        fail_check "basebackup-wal-ranges" "backup_manifest has no parseable WAL-Ranges entries"
    fi
}

# --- Experimental pgrust WALGEN/stamp validation ----------------------------

manifest_header_info() {
    local file=$1 size
    size=$(file_size "$file" 2>/dev/null) || return 1
    [ "$size" -ge 72 ] || return 1
    od -An -v -tu1 -N 72 "$file" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 72) { print "0 0 0 0 0 0"; exit }
            magic = (b[40]==80 && b[41]==82 && b[42]==67 && b[43]==77)
            printf "%d %d %d %.0f %.0f %.0f\n", magic, u32(44), u32(68), u64(0), u64(8), u64(16)
        }'
}

walgen_parse_file() {
    local file=$1 size
    size=$(file_size "$file" 2>/dev/null) || return 1
    [ "$size" -gt 0 ] && [ "$size" -le 65536 ] || return 1
    awk '
        BEGIN { ok = 1; n = 0 }
        { if ($0 ~ /\r$/) ok = 0 }
        NR == 1 { if ($0 != "pgrc-walgen 1") ok = 0; next }
        {
            if ($0 == "" || NF != 2 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) { ok = 0; next }
            n++
            g[n] = $1 + 0; x[n] = $2 + 0
        }
        END {
            if (n < 1 || n > 2) ok = 0
            if (n >= 1 && (g[1] == 0 || x[1] == 0)) ok = 0
            if (n == 2 && (g[2] == 0 || x[2] == 0 || g[2] <= g[1])) ok = 0
            if (n == 2) printf "%d %.0f %.0f %.0f %.0f %.0f\n", ok, g[2], x[2], n, g[1], x[1]
            else if (n == 1) printf "%d %.0f %.0f %.0f 0 0\n", ok, g[1], x[1], n
            else printf "0 0 0 0 0 0\n"
        }' "$file"
}

validate_pgrc_part() {
    # Archived spool entries are not only Part files: a by-reference flush also
    # archives its sidecars (PRCS magic at offset 32, payload_len at 24) and
    # the bankstats plane (PRCB magic, version 1, meta_len at 32). Structural
    # checks per kind (pgrc_format::{part,bankstats,sidecar}); byte-level
    # CRC/content binding remains pg_checksums'/the loader's job.
    local file=$1 size rec magic off len head8 ver meta payload kind
    size=$(file_size "$file" 2>/dev/null) || return 1
    head8=$(head -c 8 "$file" 2>/dev/null || true)
    if [ "$head8" = "PGRC2FMT" ]; then
        [ "$size" -ge 176 ] || return 1
        if [ "$(tail -c 4 "$file" 2>/dev/null || true)" != "PRC2" ]; then
            return 1
        fi
        rec=$(od -An -v -tu1 -j $((size - 16)) -N 16 "$file" 2>/dev/null | awk '
            { for (i = 1; i <= NF; i++) b[n++] = $i }
            function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
            function u64(o) { return u32(o) + u32(o+4)*4294967296 }
            END {
                if (n < 16) { print "0 0 0"; exit }
                magic = (b[12]==80 && b[13]==82 && b[14]==67 && b[15]==50)
                printf "%d %.0f %.0f\n", magic, u64(0), u32(8)
            }')
        magic=${rec%% *}
        rec=${rec#* }
        off=${rec%% *}
        len=${rec#* }
        [ "$magic" = "1" ] || return 1
        [ "$len" = "96" ] || return 1
        [ "$((off + 96 + 16))" -le "$size" ] || return 1
        return 0
    fi
    if [ "${head8:0:4}" = "PRCB" ]; then
        [ "$size" -ge 48 ] || return 1
        rec=$(od -An -v -tu1 -j 4 -N 36 "$file" 2>/dev/null | awk '
            { for (i = 1; i <= NF; i++) b[n++] = $i }
            function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
            function u64(o) { return u32(o) + u32(o+4)*4294967296 }
            END {
                if (n < 36) { print "0 0"; exit }
                printf "%d %.0f\n", u32(0), u64(28)
            }')
        ver=${rec%% *}
        meta=${rec#* }
        [ "$ver" = "1" ] || return 1
        [ "$meta" -ge 48 ] 2>/dev/null || return 1
        [ "$meta" -le "$size" ] || return 1
        return 0
    fi
    [ "$size" -ge 52 ] || return 1
    rec=$(od -An -v -tu1 -j 24 -N 24 "$file" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 24) { print "0 0 0 0"; exit }
            magic = (b[8]==80 && b[9]==82 && b[10]==67 && b[11]==83)
            printf "%d %.0f %d %d\n", magic, u64(0), b[12] + b[13]*256, u32(16)
        }')
    magic=${rec%% *}
    rec=${rec#* }
    payload=${rec%% *}
    rec=${rec#* }
    kind=${rec%% *}
    ver=${rec#* }
    [ "$magic" = "1" ] || return 1
    [ "$ver" = "1" ] || return 1
    [ "$kind" -ge 1 ] 2>/dev/null || return 1
    [ "$kind" -le 8 ] || return 1
    [ "$((48 + payload + 4))" -eq "$size" ] || return 1
    return 0
}

scan_pgrust_walgen() {
    local root=$BASE_DIR tmp dir rel m base mrec mmagic mfmt mres mgen mpub
    local walgen_path stamped any_m
    local manifest_pairs="" gen_file
    local wrec wok lgen lpub wcount bgen bpub
    local sha_lines="" json_list="" first_json=1 stamp_rel stamp_sha
    local dirs
    if [ "$BASE_FORMAT" != "plain" ]; then
        fail_check "pgrust-walgen" "pgrust cadence requires a plain-format basebackup for WALGEN/columnar inspection (found $BASE_FORMAT); extract the tar set or use a plain basebackup"
        return 0
    fi
    tmp=$(find "$root" -name 'WALGEN.tmp' -print 2>/dev/null | LC_ALL=C sort)
    if [ -n "$tmp" ]; then
        fail_check "pgrust-walgen" "leftover WALGEN.tmp temp stamp present in basebackup: $(printf '%s' "$tmp" | head -n 1)"
    fi
    tmp=$(find "$root" -name 'WALGEN' -type l -print 2>/dev/null | head -n 1)
    if [ -n "$tmp" ]; then
        fail_check "pgrust-walgen" "symlinked WALGEN stamp not allowed in basebackup: $tmp"
    fi
    dirs=$(find "$root" -type f \( -name 'WALGEN' -o -name 'manifest-*.pgrcm' \) -print 2>/dev/null | sed 's#/[^/]*$##' | LC_ALL=C sort -u)
    while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        rel=${dir#"$root"/}
        stamped=0
        any_m=0
        manifest_pairs=""
        while IFS= read -r m; do
            [ -n "$m" ] || continue
            any_m=1
            base=$(basename "$m")
            case "$base" in
                manifest-*.pgrcm) ;;
                *) fail_check "pgrust-walgen" "unexpected pgrc manifest filename in basebackup: $m"; continue ;;
            esac
            gen_file=${base#manifest-}; gen_file=${gen_file%.pgrcm}
            if ! is_uint "$gen_file"; then
                fail_check "pgrust-walgen" "invalid pgrc manifest filename: $m"
                continue
            fi
            if ! mrec=$(manifest_header_info "$m"); then
                fail_check "pgrust-walgen" "pgrc manifest is truncated or unreadable: $m"
                continue
            fi
            read -r mmagic mfmt mres mgen _ mpub <<EOF
$mrec
EOF
            if [ "$mmagic" != "1" ]; then
                fail_check "pgrust-walgen" "pgrc manifest magic is not PRCM: $m"
                continue
            fi
            if [ "$mfmt" != "1" ]; then
                fail_check "pgrust-walgen" "pgrc manifest format_version is not 1: $m"
                continue
            fi
            if [ "$mgen" != "$gen_file" ]; then
                fail_check "pgrust-walgen" "pgrc manifest filename generation ($gen_file) does not match header gen ($mgen): $m"
            fi
            if [ $((mres & 1)) -ne 0 ]; then
                stamped=1
            fi
            manifest_pairs="$manifest_pairs $mgen:$mpub"
            WALGEN_MANIFEST_FILES=$((WALGEN_MANIFEST_FILES + 1))
        done <<EOF2
$(find "$dir" -maxdepth 1 -type f -name 'manifest-*.pgrcm' -print 2>/dev/null | LC_ALL=C sort)
EOF2
        if [ "$any_m" -eq 1 ]; then
            WALGEN_MANIFEST_DIRS=$((WALGEN_MANIFEST_DIRS + 1))
            if [ "$stamped" -eq 1 ]; then
                WALGEN_STAMPED_DIRS=$((WALGEN_STAMPED_DIRS + 1))
            else
                WALGEN_LEGACY_DIRS=$((WALGEN_LEGACY_DIRS + 1))
            fi
        fi
        walgen_path="$dir/WALGEN"
        if [ -e "$walgen_path" ] || [ -L "$walgen_path" ]; then
            if [ -L "$walgen_path" ] || [ ! -f "$walgen_path" ] || [ ! -r "$walgen_path" ]; then
                fail_check "pgrust-walgen" "WALGEN stamp is not a readable regular file: $walgen_path"
                continue
            fi
            if ! wrec=$(walgen_parse_file "$walgen_path"); then
                fail_check "pgrust-walgen" "WALGEN stamp is empty, oversized, or unreadable: $walgen_path"
                continue
            fi
            read -r wok lgen lpub wcount bgen bpub <<EOF2
$wrec
EOF2
            if [ "$wok" != "1" ]; then
                fail_check "pgrust-walgen" "WALGEN stamp is corrupt/truncated or structurally invalid ($walgen_path): expected 'pgrc-walgen 1' plus 1-2 positive '<gen> <publisher>' entries with base < gen"
                continue
            fi
            if [ "$any_m" -ne 1 ]; then
                fail_check "pgrust-walgen" "WALGEN stamp exists without any pgrc manifest in directory: $walgen_path"
                continue
            fi
            case " $manifest_pairs " in
                *" $lgen:$lpub "*) ;;
                *)
                    fail_check "pgrust-walgen" "WALGEN latest entry ($lgen $lpub) does not match any pgrc manifest header in $rel (manifest gen:publisher:$manifest_pairs)"
                    continue
                    ;;
            esac
            if ! stamp_sha=$(sha256_file "$walgen_path"); then
                fail_check "pgrust-walgen" "cannot hash WALGEN stamp: $walgen_path"
                continue
            fi
            WALGEN_COUNT=$((WALGEN_COUNT + 1))
            sha_lines="$sha_lines$(printf '%s/WALGEN %s\n' "$rel" "$stamp_sha")"
            if [ -n "$bgen" ] && [ "$bgen" != "0" ]; then
                stamp_rel="$rel/WALGEN:gen=$lgen,publisher=$lpub,entries=$wcount,base_gen=$bgen,base_publisher=$bpub"
            else
                stamp_rel="$rel/WALGEN:gen=$lgen,publisher=$lpub,entries=$wcount"
            fi
            if [ "$first_json" -eq 0 ]; then json_list="$json_list, "; fi
            json_list="$json_list$(json_q "$stamp_rel")"
            first_json=0
        elif [ "$stamped" -eq 1 ]; then
            fail_check "pgrust-walgen" "stamped pgrc manifest directory is missing WALGEN generation stamp (loader refusal): $rel"
        fi
    done <<EOF3
$dirs
EOF3
    if [ "$WALGEN_COUNT" -eq 0 ]; then
        fail_check "pgrust-walgen" "no WALGEN generation stamps found in basebackup (pgrust cadence requires at least one stamped pgrcolumnar directory)"
        return 0
    fi
    WALGEN_FILES_JSON="[$json_list]"
    WALGEN_SHA=$(printf '%s' "$sha_lines" | LC_ALL=C sort | sha256_stdin) || WALGEN_SHA=""
    pass_check "pgrust-walgen" "validated $WALGEN_COUNT WALGEN stamp(s) in $WALGEN_STAMPED_DIRS stamped/$WALGEN_LEGACY_DIRS legacy manifest dir(s); latest entries match manifest headers (structural/loader consistency; full drill exercises pgrust loader acceptance)"
}

# --- WAL archive validation -------------------------------------------------

SEGS_PER_LOG=$((4294967296 / WAL_SEGMENT_SIZE))

tl_index() {
    local tli=$1 i=0
    while [ "$i" -lt "$TL_COUNT" ]; do
        if [ "${TL_IDS[$i]}" -eq "$tli" ]; then
            printf '%s\n' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

seg_index_of() {
    local name=$1 i=0
    while [ "$i" -lt "$SEG_COUNT" ]; do
        if [ "${SEG_NAMES[$i]}" = "$name" ]; then
            printf '%s\n' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

hist_exists() {
    local name=$1 i=0
    while [ "$i" -lt "$HIST_COUNT" ]; do
        if [ "${HIST_NAMES[$i]}" = "$name" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

hex_to_dec() {
    local h=$1 val=0 i c d len
    h=$(printf '%s' "$h" | tr 'a-f' 'A-F')
    len=${#h}
    i=0
    while [ "$i" -lt "$len" ]; do
        c=${h:$i:1}
        case "$c" in
            [0-9]) d=$((10#$c)) ;;
            A) d=10 ;; B) d=11 ;; C) d=12 ;; D) d=13 ;; E) d=14 ;; F) d=15 ;;
            *) return 1 ;;
        esac
        val=$((val * 16 + d))
        i=$((i + 1))
    done
    printf '%s\n' "$val"
}

lsn_to_seg() {
    local lsn=$1 tli=$2 hi lo hi_dec lo_dec segno log_id seg_id
    hi=${lsn%%/*}
    lo=${lsn#*/}
    if ! hi_dec=$(hex_to_dec "$hi") || ! lo_dec=$(hex_to_dec "$lo"); then
        return 1
    fi
    if [ "$hi_dec" -gt 65535 ] || [ "$lo_dec" -gt 4294967295 ]; then
        return 1
    fi
    segno=$(( hi_dec * 4294967296 / WAL_SEGMENT_SIZE + lo_dec / WAL_SEGMENT_SIZE ))
    log_id=$((segno / SEGS_PER_LOG))
    seg_id=$((segno % SEGS_PER_LOG))
    printf '%08X%08X%08X\n' "$tli" "$log_id" "$seg_id"
}

validate_history_file() {
    local path=$1 base=$2 tli=$3 line parent lsn want_hist
    # Filename TLI.
    want_hist=$(printf '%08X.history' "$tli")
    if [ "$base" != "$want_hist" ]; then
        fail_check "wal-archive-history" "timeline history filename does not match its timeline: $base"
        return 1
    fi
    local n=0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        n=$((n + 1))
        parent=${line%%$'\t'*}
        if [ "$parent" = "$line" ]; then
            fail_check "wal-archive-history" "malformed timeline history line in $base: $line"
            return 1
        fi
        rest=${line#*$'\t'}
        lsn=${rest%%$'\t'*}
        if [ "$lsn" = "$rest" ]; then
            fail_check "wal-archive-history" "malformed timeline history line in $base: $line"
            return 1
        fi
        if ! is_uint "$parent" || [ "$parent" -lt 1 ] || [ "$parent" -ge "$tli" ]; then
            fail_check "wal-archive-history" "invalid parent timeline in $base: '$parent'"
            return 1
        fi
        if [[ ! "$lsn" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
            fail_check "wal-archive-history" "invalid switch LSN in $base: '$lsn'"
            return 1
        fi
    done < "$path"
    if [ "$n" -lt 1 ]; then
        fail_check "wal-archive-history" "timeline history file is empty: $base"
        return 1
    fi
    return 0
}

validate_wal_archive() {
    local dir_idx=0 files entry base path mtime size sha existing
    local tf_re='^[0-9A-F]{24}$'
    local hist_re='^[0-9A-F]{8}\.history$'
    local backup_re='^[0-9A-F]{24}(\.[0-9A-F]{8})?\.backup$'
    local pgrc_re='^[0-9A-F]{24}\.[0-9A-F]{8}\.pgrc$'
    if [ "$WAL_DIR_COUNT" -eq 0 ]; then
        return 0
    fi
    while [ "$dir_idx" -lt "$WAL_DIR_COUNT" ]; do
        local dir=${WAL_DIR_RESOLVED[$dir_idx]}
        files=$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            base=$(basename "$entry")
            if [ -d "$entry" ] && [ ! -L "$entry" ]; then
                case "$base" in
                    archive_status) continue ;;
                    *) fail_check "wal-archive-files" "unexpected directory in WAL archive: $entry" ;;
                esac
                continue
            fi
            case "$base" in
                *.partial|*.partial.*|*.tmp|*.tmp.*)
                    fail_check "wal-archive-partial" "partial/temp WAL archive file present: $entry"
                    continue
                    ;;
            esac
            if [ -L "$entry" ]; then
                fail_check "wal-archive-files" "symlink not allowed in WAL archive: $entry"
                continue
            fi
            if [ ! -f "$entry" ]; then
                fail_check "wal-archive-files" "non-regular entry in WAL archive: $entry"
                continue
            fi
            case "$base" in
                *.partial|*.partial.*)
                    fail_check "wal-archive-partial" "partial WAL archive file present: $entry"
                    continue
                    ;;
            esac
            if [[ "$base" =~ $tf_re ]]; then
                if [ ! -r "$entry" ]; then
                    fail_check "wal-archive-files" "WAL segment is not readable: $entry"
                    continue
                fi
                size=$(file_size "$entry") || size=0
                if [ "$size" -le 0 ]; then
                    fail_check "wal-archive-segment-zero" "zero-length WAL segment: $entry"
                    continue
                fi
                if ! mtime=$(file_mtime "$entry"); then
                    fail_check "wal-archive-files" "cannot stat WAL segment mtime: $entry"
                    continue
                fi
                if existing=$(seg_index_of "$base"); then
                    # Duplicate across archive dirs: allow only identical bytes.
                    if ! sha=$(sha256_file "$entry"); then
                        fail_check "wal-archive-files" "cannot hash WAL segment: $entry"
                        continue
                    fi
                    if [ "${SEG_SHAS[$existing]}" != "$sha" ]; then
                        fail_check "wal-archive-conflict" "duplicate WAL segment '$base' differs between archive directories"
                    else
                        warn_check "duplicate identical WAL segment ignored across archives: $base"
                    fi
                    continue
                fi
                if ! sha=$(sha256_file "$entry"); then
                    fail_check "wal-archive-files" "cannot hash WAL segment: $entry"
                    continue
                fi
                SEG_NAMES[SEG_COUNT]=$base
                SEG_DIRS[SEG_COUNT]=$dir
                SEG_MTIMES[SEG_COUNT]=$mtime
                SEG_SHAS[SEG_COUNT]=$sha
                SEG_COUNT=$((SEG_COUNT + 1))
                WAL_BYTES=$((WAL_BYTES + size))
                continue
            fi
            if [[ "$base" =~ $hist_re ]]; then
                tli_hex=${base%.history}
                tli=$((16#$tli_hex))
                if [ "$tli" -lt 2 ]; then
                    fail_check "wal-archive-history" "invalid timeline history filename (timeline < 2): $base"
                    continue
                fi
                if ! validate_history_file "$entry" "$base" "$tli"; then
                    continue
                fi
                local dup=0 hi=0
                while [ "$hi" -lt "$HIST_COUNT" ]; do
                    if [ "${HIST_NAMES[$hi]}" = "$base" ]; then dup=1; break; fi
                    hi=$((hi + 1))
                done
                if [ "$dup" -eq 0 ]; then
                    HIST_NAMES[HIST_COUNT]=$base
                    HIST_COUNT=$((HIST_COUNT + 1))
                fi
                continue
            fi
            if [[ "$base" =~ $backup_re ]]; then
                if [ ! -r "$entry" ] || [ "$(file_size "$entry")" -le 0 ]; then
                    fail_check "wal-archive-files" "empty/unreadable WAL backup label: $entry"
                    continue
                fi
                BACKUP_LABELS[BACKUP_LABEL_COUNT]=$base
                BACKUP_LABEL_COUNT=$((BACKUP_LABEL_COUNT + 1))
                continue
            fi
            if [ "$MODE" = pgrust ] && [[ "$base" =~ $pgrc_re ]]; then
                if [ ! -r "$entry" ]; then
                    fail_check "wal-archive-pgrc" "pgrust .pgrc archive part is not readable: $entry"
                    continue
                fi
                size=$(file_size "$entry") || size=0
                if [ "$size" -le 0 ]; then
                    fail_check "wal-archive-pgrc" "zero-length pgrust .pgrc archive part: $entry"
                    continue
                fi
                if ! validate_pgrc_part "$entry"; then
                    fail_check "wal-archive-pgrc" "pgrust .pgrc archive part is corrupt/truncated (expected PGRC2FMT/PRC2 part, PRCB bankstats, or PRCS sidecar structure): $entry"
                    continue
                fi
                if ! mtime=$(file_mtime "$entry"); then
                    fail_check "wal-archive-pgrc" "cannot stat pgrust .pgrc archive part mtime: $entry"
                    continue
                fi
                if ! sha=$(sha256_file "$entry"); then
                    fail_check "wal-archive-pgrc" "cannot hash pgrust .pgrc archive part: $entry"
                    continue
                fi
                local pi=0 pexists=-1
                while [ "$pi" -lt "$PGRC_COUNT" ]; do
                    if [ "${PGRC_NAMES[$pi]}" = "$base" ]; then pexists=$pi; break; fi
                    pi=$((pi + 1))
                done
                if [ "$pexists" -ge 0 ]; then
                    if [ "${PGRC_SHAS[$pexists]}" != "$sha" ]; then
                        fail_check "wal-archive-pgrc-conflict" "duplicate pgrust .pgrc archive part '$base' differs between archive directories"
                    else
                        warn_check "duplicate identical pgrust .pgrc part ignored across archives: $base"
                    fi
                    continue
                fi
                PGRC_NAMES[PGRC_COUNT]=$base
                PGRC_SHAS[PGRC_COUNT]=$sha
                PGRC_COUNT=$((PGRC_COUNT + 1))
                PGRC_BYTES=$((PGRC_BYTES + size))
                continue
            fi
            fail_check "wal-archive-files" "unrecognized file in WAL archive (expected 24-hex segment, .history, .backup, or pgrust <24hex>.<8hex>.pgrc part in pgrust mode): $entry"
        done <<EOF
$files
EOF
        dir_idx=$((dir_idx + 1))
    done
    if [ "$SEG_COUNT" -eq 0 ]; then
        fail_check "wal-archive-segments" "no archived WAL segment files found in configured archive directory(ies)"
    else
        pass_check "wal-archive-files" "validated $SEG_COUNT unique WAL segment(s), $HIST_COUNT history file(s), $BACKUP_LABEL_COUNT backup label(s)"
    fi

    # Timeline/segment stats + continuity.
    if [ "$SEG_COUNT" -gt 0 ]; then
        local sorted_names name idx_i tli_hex log_hex seg_hex tli segno ti prev_idx prev_log prev_seg
        sorted_names=$(printf '%s\n' "${SEG_NAMES[@]}" | LC_ALL=C sort)
        local first=1
        prev_idx=-1
        prev_tli=-1
        local glob_first="" glob_last="" glob_min_mtime="" glob_max_mtime=""
        local err_before_continuity=$ERROR_COUNT
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            idx_i=$(seg_index_of "$name") || continue
            tli_hex=${name:0:8}
            log_hex=${name:8:8}
            seg_hex=${name:16:8}
            tli=$((16#$tli_hex))
            log_id=$((16#$log_hex))
            seg_id=$((16#$seg_hex))
            segno=$((log_id * SEGS_PER_LOG + seg_id))
            if [ "$tli" -gt "$TL_MAX" ]; then TL_MAX=$tli; fi
            if ti=$(tl_index "$tli"); then
                TL_COUNTS[ti]=$(( TL_COUNTS[ti] + 1 ))
                if [[ "$name" < "${TL_FIRST[ti]}" ]]; then TL_FIRST[ti]=$name; fi
                if [[ "$name" > "${TL_LAST[ti]}" ]]; then TL_LAST[ti]=$name; fi
            else
                ti=$TL_COUNT
                TL_IDS[ti]=$tli
                TL_COUNTS[ti]=1
                TL_FIRST[ti]=$name
                TL_LAST[ti]=$name
                TL_COUNT=$((TL_COUNT + 1))
            fi
            if [ "$tli" = "$prev_tli" ] && [ "$segno" -ne $((prev_idx + 1)) ]; then
                fail_check "wal-archive-continuity" "missing WAL segment gap on timeline $tli between ${prev_log:+$prev_seg} and $name (index $prev_idx -> $segno)"
            fi
            prev_tli=$tli
            prev_idx=$segno
            prev_log=$log_hex
            prev_seg=$name
            # Overall oldest/newest by lexicographic filename (same as chronological for fixed-width names).
            if [ -z "$glob_first" ] || [[ "$name" < "$glob_first" ]]; then glob_first=$name; fi
            if [ -z "$glob_last" ] || [[ "$name" > "$glob_last" ]]; then glob_last=$name; fi
            mtime=${SEG_MTIMES[$idx_i]}
            if [ -z "$glob_min_mtime" ] || [ "$mtime" -lt "$glob_min_mtime" ]; then glob_min_mtime=$mtime; fi
            if [ -z "$glob_max_mtime" ] || [ "$mtime" -gt "$glob_max_mtime" ]; then glob_max_mtime=$mtime; fi
        done <<EOF
$sorted_names
EOF
        WAL_OLDEST_NAME=$glob_first
        WAL_NEWEST_NAME=$glob_last
        WAL_OLDEST_MTIME=$glob_min_mtime
        WAL_NEWEST_MTIME=$glob_max_mtime
        WAL_OLDEST_UTC=$(iso_utc_now "$WAL_OLDEST_MTIME" 2>/dev/null || printf 'unknown')
        WAL_NEWEST_UTC=$(iso_utc_now "$WAL_NEWEST_MTIME" 2>/dev/null || printf 'unknown')
        if [ "$ERROR_COUNT" -eq "$err_before_continuity" ]; then
            pass_check "wal-archive-continuity" "WAL segments are contiguous per timeline ($WAL_OLDEST_NAME .. $WAL_NEWEST_NAME)"
        fi

        # Build timelines JSON array.
        local tli_json="" first_tli=1
        i=0
        while [ "$i" -lt "$TL_COUNT" ]; do
            if [ "$first_tli" -eq 0 ]; then tli_json="$tli_json, "; fi
            tli_json="$tli_json{\"timeline\": ${TL_IDS[$i]}, \"segments\": ${TL_COUNTS[$i]}, \"first_segment\": $(json_q "${TL_FIRST[$i]}"), \"last_segment\": $(json_q "${TL_LAST[$i]}")}"
            first_tli=0
            i=$((i + 1))
        done
        TIMELINES_JSON="[$tli_json]"

        # Aggregate SHA-256 over sorted segment names+hashes.
        local sha_lines=""
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            idx_i=$(seg_index_of "$name") || continue
            sha_lines="$sha_lines$(printf '%s %s\n' "$name" "${SEG_SHAS[$idx_i]}")"
        done <<EOF
$sorted_names
EOF
        WAL_SEGMENTS_SHA=$(printf '%s' "$sha_lines" | sha256_stdin) || fail_check "wal-archive-checksum" "cannot compute aggregate WAL archive checksum"

        # Timeline history completeness: each timeline >=2 seen needs its own
        # history file and parents 2..T-1.
        local ht=2
        while [ "$ht" -le "$TL_MAX" ]; do
            local hname
            hname=$(printf '%08X.history' "$ht")
            if ! hist_exists "$hname"; then
                fail_check "wal-archive-history" "missing timeline history file '$hname' required for timeline $ht (archive max timeline $TL_MAX)"
            fi
            ht=$((ht + 1))
        done
        if [ "$TL_MAX" -ge 2 ]; then
            local missing_hist=0
            ht=2
            while [ "$ht" -le "$TL_MAX" ]; do
                hist_exists "$(printf '%08X.history' "$ht")" || missing_hist=1
                ht=$((ht + 1))
            done
            if [ "$missing_hist" -eq 0 ]; then
                pass_check "wal-archive-history" "timeline history files present for timelines 2..$TL_MAX"
            fi
        else
            pass_check "wal-archive-history" "timeline 1 archive requires no history file"
        fi

        # pgrust by-reference columnar archive parts: validate naming/tail/header
        # and that the WAL segment named by each part prefix is archived.
        if [ "$MODE" = pgrust ] && [ "$PGRC_COUNT" -gt 0 ]; then
            local pgrc_sha_lines="" pi=0 pname pprefix
            while IFS= read -r pname; do
                [ -n "$pname" ] || continue
                pi=0
                while [ "$pi" -lt "$PGRC_COUNT" ]; do
                    if [ "${PGRC_NAMES[$pi]}" = "$pname" ]; then
                        pgrc_sha_lines="$pgrc_sha_lines$(printf '%s %s\n' "$pname" "${PGRC_SHAS[$pi]}")"
                        break
                    fi
                    pi=$((pi + 1))
                done
                pprefix=${pname%%.*}
                if ! seg_index_of "$pprefix" >/dev/null; then
                    fail_check "wal-archive-pgrc-segment" "pgrust .pgrc part '$pname' references WAL segment '$pprefix' missing from archive"
                fi
            done <<EOF_PGRC
$(printf '%s\n' "${PGRC_NAMES[@]}" | LC_ALL=C sort)
EOF_PGRC
            PGRC_SHA=$(printf '%s' "$pgrc_sha_lines" | sha256_stdin 2>/dev/null || true)
            if [ "$ERROR_COUNT" -eq 0 ]; then
                pass_check "wal-archive-pgrc" "validated $PGRC_COUNT pgrust .pgrc archive part(s) ($PGRC_BYTES bytes) with PGRC2FMT/PRC2 part, PRCB bankstats, or PRCS sidecar structure and archived segment prefixes"
            fi
        elif [ "$MODE" = pgrust ]; then
            pass_check "wal-archive-pgrc" "no pgrust .pgrc by-reference archive parts present (inline WAL parts mode or heap-only basebackup)"
        fi

        # Basebackup start/end segment and manifest WAL ranges.
        if [ -n "$BASE_START_FILE" ]; then
            if ! seg_index_of "$BASE_START_FILE" >/dev/null; then
                fail_check "wal-archive-start-segment" "basebackup START WAL LOCATION segment is missing from archive: $BASE_START_FILE"
            else
                pass_check "wal-archive-start-segment" "basebackup start segment present in archive: $BASE_START_FILE"
            fi
        fi
        local ri=0
        while [ "$ri" -lt "$WAL_RANGE_COUNT" ]; do
            local rspec=${WAL_RANGES[$ri]} rt span s_lsn e_lsn s_seg e_seg
            rt=${rspec%%:*}
            span=${rspec#*:}
            s_lsn=${span%%-*}
            e_lsn=${span#*-}
            if ! s_seg=$(lsn_to_seg "$s_lsn" "$rt"); then
                fail_check "wal-archive-range" "cannot map WAL-Ranges start LSN '$s_lsn' (timeline $rt) to a segment"
            else
                if ! seg_index_of "$s_seg" >/dev/null; then
                    fail_check "wal-archive-range" "manifest WAL-Ranges start segment missing from archive: $s_seg (timeline $rt LSN $s_lsn)"
                fi
            fi
            if [ "$e_lsn" != "$s_lsn" ] || [ "$s_lsn" != "" ]; then
                if ! e_seg=$(lsn_to_seg "$e_lsn" "$rt"); then
                    fail_check "wal-archive-range" "cannot map WAL-Ranges end LSN '$e_lsn' (timeline $rt) to a segment"
                elif ! seg_index_of "$e_seg" >/dev/null; then
                    fail_check "wal-archive-range" "manifest WAL-Ranges end segment missing from archive: $e_seg (timeline $rt LSN $e_lsn)"
                fi
            fi
            ri=$((ri + 1))
        done
        if [ "$WAL_RANGE_COUNT" -gt 0 ] && [ "$ERROR_COUNT" -eq 0 ]; then
            pass_check "wal-archive-range" "manifest WAL-Ranges start/end segments are present in archive"
        fi

        # pg_waldump validation (all segments by default; bounded first N + newest).
        local scan_count=0 sname sidx m
        while IFS= read -r sname; do
            [ -n "$sname" ] || continue
            if [ "$MAX_WAL_SCAN" -gt 0 ] && [ "$scan_count" -ge "$MAX_WAL_SCAN" ] && [ "$sname" != "$WAL_NEWEST_NAME" ]; then
                continue
            fi
            sidx=$(seg_index_of "$sname") || continue
            local wout wrc
            set +e
            wout=$("$PG_WALDUMP_BIN" --path="${SEG_DIRS[$sidx]}" --quiet "$sname" 2>&1)
            wrc=$?
            set -e
            scan_count=$((scan_count + 1))
            WAL_SCAN_CHECKED=$scan_count
            if [ "$wrc" -ne 0 ]; then
                local werr
                werr=$(printf '%s' "$wout" | head -n 2 | tr '\n' ' ')
                fail_check "wal-archive-decode" "pg_waldump rejected WAL segment $sname (rc=$wrc): $werr"
            fi
        done <<EOF
$sorted_names
EOF
        if [ "$ERROR_COUNT" -eq 0 ]; then
            if [ "$MAX_WAL_SCAN" -gt 0 ] && [ "$SEG_COUNT" -gt "$WAL_SCAN_CHECKED" ]; then
                pass_check "wal-archive-decode" "pg_waldump decoded $WAL_SCAN_CHECKED/$SEG_COUNT segments (sample limit $MAX_WAL_SCAN; newest always checked)"
                warn_check "WAL segment decode sampled $WAL_SCAN_CHECKED of $SEG_COUNT segments (--max-wal-scan=$MAX_WAL_SCAN)"
            else
                pass_check "wal-archive-decode" "pg_waldump decoded all $WAL_SCAN_CHECKED WAL segment(s)"
            fi
        fi
    fi

    # Age/RPO.
    if [ -n "$WAL_NEWEST_MTIME" ]; then
        WAL_ARCHIVE_AGE=$((NOW_EPOCH - WAL_NEWEST_MTIME))
        WAL_RPO_SECONDS=$WAL_ARCHIVE_AGE
        if [ "$WAL_ARCHIVE_AGE" -lt 0 ]; then
            WAL_FUTURE=1
            WAL_RPO_OK=0
            fail_check "wal-archive-freshness" "newest archived WAL segment mtime is in the future (age=${WAL_ARCHIVE_AGE}s): $WAL_NEWEST_UTC"
        elif [ "$WAL_ARCHIVE_AGE" -gt "$MAX_RPO_SECONDS" ]; then
            WAL_STALE=1
            WAL_RPO_OK=0
            fail_check "wal-archive-freshness" "newest archived WAL segment is stale: age=${WAL_ARCHIVE_AGE}s > max_rpo_seconds=${MAX_RPO_SECONDS}s"
        else
            pass_check "wal-archive-freshness" "newest archived WAL segment age=${WAL_ARCHIVE_AGE}s <= max_rpo_seconds=${MAX_RPO_SECONDS}s"
        fi
    fi
}

validate_base_age() {
    if [ -z "$BASE_START_EPOCH" ]; then
        BASE_AGE_OK=0
        return 0
    fi
    BASE_AGE_SECONDS=$((NOW_EPOCH - BASE_START_EPOCH))
    if [ "$BASE_AGE_SECONDS" -lt 0 ]; then
        BASE_FUTURE=1
        BASE_AGE_OK=0
        fail_check "basebackup-freshness" "base backup START TIME is in the future (age=${BASE_AGE_SECONDS}s)"
    elif [ "$BASE_AGE_SECONDS" -gt "$MAX_AGE_SECONDS" ]; then
        BASE_STALE=1
        BASE_AGE_OK=0
        fail_check "basebackup-freshness" "base backup is stale: age=${BASE_AGE_SECONDS}s > max_age_seconds=${MAX_AGE_SECONDS}s"
    else
        pass_check "basebackup-freshness" "base backup age=${BASE_AGE_SECONDS}s <= max_age_seconds=${MAX_AGE_SECONDS}s"
    fi
}

# --- Discover/validate artifacts --------------------------------------------

resolve_tools
resolve_pgrust_artifact

if [ -n "$BACKUP_DIR_RESOLVED" ]; then
    if discover_basebackup "$BACKUP_DIR_RESOLVED"; then
        BASE_DISCOVERED=1
        pass_check "basebackup-discover" "newest base backup set: $BASE_DIR (manifest mtime=${BASE_MTIME:-computed})"
        validate_basebackup
        if [ "$MODE" = pgrust ] && [ "$BASE_DISCOVERED" -eq 1 ]; then
            scan_pgrust_walgen
        fi
        if [ "$BASE_DISCOVERED" -eq 1 ]; then
            validate_base_age
        fi
    else
        fail_check "basebackup-discover" "no pg_basebackup set (directory with backup_manifest) found under: $BACKUP_DIR_RESOLVED"
    fi
fi

validate_wal_archive

# By-reference .pgrc archive-part count assertion (W196): exact match required
# when --expect-pgrc-archive-parts is given, so a missing archived part (or an
# inline-mode fixture mistaken for by-reference) fails closed in every mode.
if [ -n "$EXPECT_PGRC_PARTS" ]; then
    if [ "$PGRC_COUNT" -eq "$EXPECT_PGRC_PARTS" ]; then
        PGRC_EXPECT_OK=1
        pass_check "pgrust-pgrc-archive-parts" "by-reference .pgrc archive parts match expectation: expected=$EXPECT_PGRC_PARTS found=$PGRC_COUNT"
    else
        PGRC_EXPECT_OK=0
        fail_check "pgrust-pgrc-archive-parts" "by-reference .pgrc archive part count mismatch: expected=$EXPECT_PGRC_PARTS found=$PGRC_COUNT (missing/corrupt archived part or wrong fixture mode; refuse cadence)"
    fi
fi

# Cross-check backup timeline history even if archive has no segments on T>1.
if [ -n "$BASE_START_TIMELINE" ] && [ "$BASE_START_TIMELINE" -ge 2 ]; then
    ht=2
    while [ "$ht" -le "$BASE_START_TIMELINE" ]; do
        hname=$(printf '%08X.history' "$ht")
        if ! hist_exists "$hname"; then
            fail_check "wal-archive-history" "base backup START TIMELINE=$BASE_START_TIMELINE requires history file '$hname' in archive"
        fi
        ht=$((ht + 1))
    done
fi

# --- Work directory and drill -----------------------------------------------

setup_work_dir() {
    if [ "$WORK_DIR_EXPLICIT" -eq 1 ]; then
        if [ -e "$WORK_DIR" ] && [ ! -d "$WORK_DIR" ]; then
            fail_check "work-dir" "work path is not a directory: $WORK_DIR"
            return 1
        fi
        if [ -d "$WORK_DIR" ]; then
            if [ -n "$(find "$WORK_DIR" -mindepth 1 -maxdepth 1 -print 2>/dev/null | head -n 1)" ]; then
                fail_check "work-dir" "explicit --work-dir must be empty: $WORK_DIR"
                return 1
            fi
        else
            if ! mkdir -p -- "$WORK_DIR"; then
                fail_check "work-dir" "cannot create work directory: $WORK_DIR"
                return 1
            fi
        fi
        WORK_DIR=$(cd "$WORK_DIR" && pwd -P) || return 1
    else
        WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-cadence.XXXXXX") || {
            fail_check "work-dir" "cannot create temporary work directory"
            return 1
        }
    fi
    chmod 700 "$WORK_DIR" 2>/dev/null || true
    return 0
}

prepare_effective_basebackup() {
    local root=$BASE_DIR
    if [ "$BASE_FORMAT" = "plain" ]; then
        DRILL_EFFECTIVE_BASE=$root
        return 0
    fi
    local dest="$WORK_DIR/basebackup-plain"
    mkdir -p -- "$dest" || return 1
    local t
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        if ! tar -xf "$t" -C "$dest"; then
            return 1
        fi
    done < <(find "$root" -maxdepth 1 -type f \( -name 'base.tar' -o -name 'base.tar.gz' -o -name 'pg_wal.tar' -o -name 'pg_wal.tar.gz' \) -print 2>/dev/null | LC_ALL=C sort)
    if [ ! -f "$dest/PG_VERSION" ] || [ ! -f "$dest/backup_label" ]; then
        return 1
    fi
    cp -- "$BASE_MANIFEST" "$dest/backup_manifest" || return 1
    DRILL_EFFECTIVE_BASE=$dest
    return 0
}

prepare_effective_archive() {
    if [ "$WAL_DIR_COUNT" -eq 1 ]; then
        DRILL_EFFECTIVE_ARCHIVE=${WAL_DIR_RESOLVED[0]}
        return 0
    fi
    local union="$WORK_DIR/wal-archive-union"
    mkdir -p -- "$union" || return 1
    local di=0 dir entry base
    while [ "$di" -lt "$WAL_DIR_COUNT" ]; do
        dir=${WAL_DIR_RESOLVED[$di]}
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            [ -f "$entry" ] || continue
            [ -L "$entry" ] && continue
            base=$(basename "$entry")
            if [ -e "$union/$base" ]; then
                continue
            fi
            if ! ln -- "$entry" "$union/$base" 2>/dev/null; then
                cp -p -- "$entry" "$union/$base" || return 1
            fi
        done <<EOF
$(find "$dir" -mindepth 1 -maxdepth 1 -type f -print 2>/dev/null | LC_ALL=C sort)
EOF
        di=$((di + 1))
    done
    DRILL_EFFECTIVE_ARCHIVE=$union
    return 0
}

run_drill() {
    local target_arg_name target_arg_value
    if [ -n "$TARGET_TIME" ]; then
        DRILL_TARGET_MODE="time"
        DRILL_TARGET_TIME=$TARGET_TIME
        target_arg_name="--target-time"
        target_arg_value=$TARGET_TIME
    elif [ -n "$TARGET_LSN" ]; then
        DRILL_TARGET_MODE="lsn"
        DRILL_TARGET_LSN=$TARGET_LSN
        target_arg_name="--target-lsn"
        target_arg_value=$TARGET_LSN
    else
        DRILL_TARGET_MODE="latest"
        if [ -z "$WAL_NEWEST_MTIME" ]; then
            fail_check "drill-plan" "cannot derive latest recovery target without archived WAL timestamp"
            DRILL_ERROR="missing archived WAL timestamp for default target"
            return 0
        fi
        local target_epoch=$((WAL_NEWEST_MTIME + 1))
        if [ "$target_epoch" -gt "$NOW_EPOCH" ]; then
            target_epoch=$NOW_EPOCH
        fi
        DRILL_TARGET_TIME=$(utc_datetime "$target_epoch" 2>/dev/null || true)
        if [ -z "$DRILL_TARGET_TIME" ]; then
            fail_check "drill-plan" "cannot format default target timestamp"
            DRILL_ERROR="cannot format default target time"
            return 0
        fi
        target_arg_name="--target-time"
        target_arg_value=$DRILL_TARGET_TIME
    fi
    DRILL_TARGET_TIMELINE=$TARGET_TIMELINE

    if ! setup_work_dir; then
        DRILL_REQUESTED=0
        DRILL_SKIPPED_REASON="work-dir"
        return 0
    fi
    mkdir -p -- "$WORK_DIR/tmp" || {
        fail_check "drill-work" "cannot create private tmp inside work dir"
        return 0
    }
    if ! prepare_effective_basebackup; then
        fail_check "drill-basebackup" "failed to prepare plain disposable basebackup copy from $BASE_FORMAT set"
        DRILL_ERROR="failed to prepare basebackup"
        return 0
    fi
    if ! prepare_effective_archive; then
        fail_check "drill-archive" "failed to stage union WAL archive in work directory"
        DRILL_ERROR="failed to stage WAL archive"
        return 0
    fi
    if [ "$VERIFY_SQL_COUNT" -eq 0 ] && [ "$TABLE_COUNT" -eq 0 ]; then
        DRILL_VERIFY_MODE="generic"
    else
        DRILL_VERIFY_MODE="explicit"
    fi
    local drill_args=()
    if [ "$MODE" = pgrust ]; then
        drill_args=(--offline --experimental-pgrust --source-flavor pgrust --target-flavor pgrust \
            --target-pg-bin "$PGRUST_BIN_RESOLVED" --target-pgrust-sharedir "$PGRUST_SHAREDIR_RESOLVED" \
            --basebackup "$DRILL_EFFECTIVE_BASE" --wal-archive "$DRILL_EFFECTIVE_ARCHIVE" \
            "$target_arg_name" "$target_arg_value" --port "$PORT" --timeout "$TIMEOUT" --archive-wait "$ARCHIVE_WAIT")
    else
        drill_args=(--offline --basebackup "$DRILL_EFFECTIVE_BASE" --wal-archive "$DRILL_EFFECTIVE_ARCHIVE" \
            "$target_arg_name" "$target_arg_value" --port "$PORT" --timeout "$TIMEOUT" --archive-wait "$ARCHIVE_WAIT")
    fi
    if [ -n "$PG_BIN" ]; then
        drill_args+=(--pg-bin "$PG_BIN")
    fi
    if [ -n "$TARGET_TIMELINE" ]; then
        drill_args+=(--target-timeline "$TARGET_TIMELINE")
    fi
    if [ -n "$EXPECT_TIMELINE" ]; then
        drill_args+=(--expect-timeline "$EXPECT_TIMELINE")
    fi
    local i=0
    while [ "$i" -lt "$TABLE_COUNT" ]; do
        drill_args+=(--table "${TABLES[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
        drill_args+=(--expect-rows "${EXPECT_ROWS_SPECS[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
        drill_args+=(--expect-checksum "${EXPECT_CHECKSUMS[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$VERIFY_SQL_COUNT" ]; do
        drill_args+=(--verify-sql "${VERIFY_SQLS[$i]}")
        i=$((i + 1))
    done
    if [ "$DRILL_VERIFY_MODE" = "generic" ]; then
        if [ "$MODE" = pgrust ]; then
            drill_args+=(--verify-sql "$PGRUST_GENERIC_SQL")
        else
            drill_args+=(--verify-sql "$GENERIC_SQL")
        fi
    fi

    DRILL_LOG="$WORK_DIR/pitr_drill.log"
    local start_epoch end_epoch rc=0
    start_epoch=$(date +%s)
    set +e
    TMPDIR="$WORK_DIR/tmp" "$PITR_SCRIPT" "${drill_args[@]}" >"$DRILL_LOG" 2>&1
    rc=$?
    set -e
    end_epoch=$(date +%s)
    DRILL_PERFORMED=1
    DRILL_EXIT_CODE=$rc
    DRILL_RTO=$((end_epoch - start_epoch))
    if [ "$DRILL_RTO" -lt 0 ]; then DRILL_RTO=0; fi
    local drill_marker_ok=0
    if [ "$MODE" = pgrust ]; then
        if grep -q '^.*PITR_DRILL_OK .*source_flavor=pgrust .*target_flavor=pgrust' "$DRILL_LOG" 2>/dev/null && grep -q 'offline=1' "$DRILL_LOG" 2>/dev/null; then
            drill_marker_ok=1
        fi
    else
        if grep -q '^.*PITR_DRILL_OK ' "$DRILL_LOG" 2>/dev/null; then
            drill_marker_ok=1
        fi
    fi
    if [ "$drill_marker_ok" -ne 1 ]; then
        if [ "$MODE" = pgrust ]; then
            fail_check "drill-pitr" "pitr_drill.sh exited rc=$rc without PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust offline=1 marker (see log)"
            DRILL_ERROR="pitr_drill.sh rc=$rc without PITR_DRILL_OK pgrust offline self-restore marker"
        else
            fail_check "drill-pitr" "pitr_drill.sh exited rc=$rc without PITR_DRILL_OK marker (see log)"
            DRILL_ERROR="pitr_drill.sh rc=$rc without PITR_DRILL_OK marker"
        fi
    elif [ "$rc" -ne 0 ]; then
        fail_check "drill-pitr" "pitr_drill.sh failed (rc=$rc)"
        DRILL_ERROR="pitr_drill.sh rc=$rc"
    else
        DRILL_VERIFIED=1
        if [ "$MODE" = pgrust ]; then
            pass_check "drill-pitr" "experimental pgrust self-restore PITR drill recovered and verified target ($DRILL_TARGET_MODE=$target_arg_value) in ${DRILL_RTO}s (not production evidence)"
            if grep -Eq 'missing_generation|WALGEN is corrupt|WALGEN stamp is stale|disagrees with manifest' "$DRILL_LOG" 2>/dev/null; then
                DRILL_VERIFIED=0
                fail_check "pgrust-walgen-loader" "pgrust restored target log contains a WALGEN loader refusal/error; self-restore not accepted"
            else
                pass_check "pgrust-walgen-loader" "pgrust self-restore completed with no WALGEN missing/corrupt/stale/mismatch refusal in drill log (loader acceptance)"
            fi
        else
            pass_check "drill-pitr" "PITR drill recovered and verified target ($DRILL_TARGET_MODE=$target_arg_value) in ${DRILL_RTO}s"
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        local tail_log
        tail_log=$(tail -n 8 "$DRILL_LOG" 2>/dev/null | tr '\n' ' ')
        if [ -n "$tail_log" ]; then
            DRILL_ERROR="$DRILL_ERROR (log tail: $tail_log)"
        fi
    fi
    local rec_sec
    rec_sec=$(sed -n 's/.*recovery_seconds=\([0-9][0-9]*\).*/\1/p' "$DRILL_LOG" 2>/dev/null | tail -n 1)
    if [ -n "$rec_sec" ]; then
        DRILL_RECOVERY_SECONDS=$rec_sec
    fi
    if [ -n "$(find "$WORK_DIR/tmp" -mindepth 1 -maxdepth 1 -print 2>/dev/null | head -n 1)" ]; then
        DRILL_TEMP_CLEAN=0
        fail_check "drill-temp-clean" "pitr_drill.sh left disposable target temp files under $WORK_DIR/tmp"
    elif [ "$DRILL_PERFORMED" -eq 1 ]; then
        DRILL_TEMP_CLEAN=1
        pass_check "drill-temp-clean" "disposable PITR target temp directory cleaned"
    fi
    if [ -n "$MAX_RTO_SECONDS" ] && [ "$DRILL_PERFORMED" -eq 1 ]; then
        if [ "$DRILL_RTO" -gt "$MAX_RTO_SECONDS" ]; then
            DRILL_RTO_OK=0
            fail_check "drill-rto-budget" "PITR drill RTO ${DRILL_RTO}s > max_rto_seconds=${MAX_RTO_SECONDS}s"
        else
            pass_check "drill-rto-budget" "PITR drill RTO ${DRILL_RTO}s <= max_rto_seconds=${MAX_RTO_SECONDS}s"
        fi
    fi
    if [ "$DRILL_PERFORMED" -eq 1 ] && [ "$KEEP_WORK" -eq 0 ] && [ "$WORK_DIR_EXPLICIT" -eq 0 ]; then
        # Work dir itself is removed by cleanup; log path in report would be stale.
        DRILL_LOG=""
    fi
    return 0
}

if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$DRILL_REQUESTED" -eq 1 ]; then
        if [ "$ERROR_COUNT" -eq 0 ]; then
            if [ "$MODE" = pgrust ]; then
                pass_check "dry-run-plan" "experimental pgrust artifact/WALGEN/archive/RPO verification plus gated pitr_drill.sh offline pgrust self-restore drill (not started in --dry-run; NOT production evidence)"
                info "dry-run: experimental pgrust self-PITR cadence (gate acknowledged; production_supported=false); target pgrust-bin=$PGRUST_BIN_RESOLVED sharedir=$PGRUST_SHAREDIR_RESOLVED"
                info "dry-run: would run pitr_drill.sh --offline --experimental-pgrust --source-flavor pgrust --target-flavor pgrust --basebackup $BASE_DIR --wal-archive ${WAL_DIR_RESOLVED[0]:-none} target=${TARGET_TIME:-${TARGET_LSN:-latest-archived-WAL-heuristic}}"
            else
                pass_check "dry-run-plan" "artifact/archive/RPO verification plus pitr_drill.sh full PITR drill (not started in --dry-run)"
                info "dry-run: would run pitr_drill.sh --offline --basebackup $BASE_DIR --wal-archive ${WAL_DIR_RESOLVED[0]:-none} target=${TARGET_TIME:-${TARGET_LSN:-latest-archived-WAL-heuristic}}"
            fi
        fi
    else
        if [ "$ERROR_COUNT" -eq 0 ]; then
            pass_check "dry-run-plan" "artifact/archive/RPO verification only (--verify-only); no restore, reports, history, or work directory written"
        fi
    fi
    if [ "$ERROR_COUNT" -eq 0 ] && [ "$TOOL_OK" -eq 1 ]; then
        if [ "$MODE" = pgrust ]; then
            printf '%s: PITR_CADENCE_PLAN_OK mode=%s flavor=pgrust experimental=true production_supported=false basebackup=%s wal_segments=%s walgen_stamps=%s pgrc_parts=%s pgrc_parts_expected=%s base_age_seconds=%s archive_age_seconds=%s\n' \
                "$SCRIPT_NAME" "$MODE_STR" "${BASE_DIR:-none}" "$SEG_COUNT" "$WALGEN_COUNT" "$PGRC_COUNT" "${EXPECT_PGRC_PARTS:-none}" "${BASE_AGE_SECONDS:-unknown}" "${WAL_ARCHIVE_AGE:-unknown}"
        else
            printf '%s: PITR_CADENCE_PLAN_OK mode=%s basebackup=%s wal_segments=%s base_age_seconds=%s archive_age_seconds=%s\n' \
                "$SCRIPT_NAME" "$MODE_STR" "${BASE_DIR:-none}" "$SEG_COUNT" "${BASE_AGE_SECONDS:-unknown}" "${WAL_ARCHIVE_AGE:-unknown}"
        fi
        exit 0
    fi
    i=0
    while [ "$i" -lt "$ERROR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    printf '%s: PITR_CADENCE_FAIL mode=%s errors=%s warnings=%s\n' "$SCRIPT_NAME" "$MODE_STR" "$ERROR_COUNT" "$WARNING_COUNT"
    exit 1
fi

if [ "$DRILL_REQUESTED" -eq 0 ]; then
    DRILL_SKIPPED_REASON="verify-only"
    pass_check "drill-skipped" "--verify-only: PITR restore drill skipped; artifact/archive checks only"
else
    if [ "$ERROR_COUNT" -eq 0 ] && [ "$TOOL_OK" -eq 1 ]; then
        run_drill
    else
        DRILL_SKIPPED_REASON="precheck-failed"
        fail_check "drill-pitr" "PITR drill not run because precheck/validation failed"
        DRILL_ERROR="precheck-failed"
    fi
fi

if [ "$ERROR_COUNT" -eq 0 ]; then
    STATUS="PASS"
    EXIT_CODE=0
else
    STATUS="FAIL"
    EXIT_CODE=1
fi

# --- Reports and history ----------------------------------------------------

write_json_report() {
    local target=$1 temp i
    temp=$(mktemp "$(dirname -- "$target")/.$(basename -- "$target").tmp.XXXXXX") || return 1
    TMP_REPORT_JSON=$temp
    {
        printf '{\n'
        printf '  "schema": %s,\n' "$(json_q "$REPORT_SCHEMA")"
        printf '  "generated_at_utc": %s,\n' "$(json_q "$NOW_ISO")"
        printf '  "generated_at_epoch": %s,\n' "$(json_nullable_num "$NOW_EPOCH")"
        printf '  "status": %s,\n' "$(json_q "$STATUS")"
        printf '  "exit_code": %s,\n' "$EXIT_CODE"
        printf '  "mode": %s,\n' "$(json_q "$MODE_STR")"
        printf '  "flavor": %s,\n' "$(json_q "$MODE")"
        printf '  "cadence_mode": %s,\n' "$(json_q "$MODE")"
        printf '  "requested_mode": %s,\n' "$(json_q "$MODE")"
        if [ "$MODE" = pgrust ]; then
            printf '  "experimental": true,\n'
            printf '  "production_supported": false,\n'
            printf '  "gate": {\n'
            printf '    "required_flag": %s,\n' "$(json_q "--experimental-pgrust-pitr")"
            printf '    "acknowledged": true,\n'
            printf '    "reason": %s,\n' "$(json_q "pgrust self-PITR cadence is experimental and not production-validated; native PostgreSQL 18 remains the supported production PITR path")"
            printf '    "requirements": [%s]\n' "$(printf '"%s"' "pgrust artifact bin directory (--pgrust-bin) with postgres, psql, share/postgres.bki and share/timezone"; [ "$REQUIRE_LIBRARY_EXTENSIONS" -eq 1 ] && printf ', "%s"' 'library-backed extension controls pgcrypto/hstore/uuid-ossp')"
            printf '  },\n'
        else
            printf '  "experimental": false,\n'
            printf '  "production_supported": true,\n'
            printf '  "gate": {\n'
            printf '    "required_flag": null,\n'
            printf '    "acknowledged": true,\n'
            printf '    "reason": %s,\n' "$(json_q "native PostgreSQL 18 cadence is the supported production PITR path")"
            printf '    "requirements": []\n'
            printf '  },\n'
        fi
        printf '  "dry_run": false,\n'
        printf '  "verify_only": %s,\n' "$(json_b "$VERIFY_ONLY")"
        printf '  "basebackup": {\n'
        printf '    "discovered": %s,\n' "$(json_b "$BASE_DISCOVERED")"
        printf '    "dir": %s,\n' "$(json_nullable_q "$BASE_DIR")"
        printf '    "format": %s,\n' "$(json_nullable_q "$BASE_FORMAT")"
        printf '    "manifest_path": %s,\n' "$(json_nullable_q "$BASE_MANIFEST")"
        printf '    "manifest_verified": %s,\n' "$(json_b "$MANIFEST_VERIFIED")"
        printf '    "manifest_verified_by": %s,\n' "$(json_nullable_q "$MANIFEST_VERIFIED_BY")"
        printf '    "age_seconds": %s,\n' "$(json_nullable_num "$BASE_AGE_SECONDS")"
        printf '    "max_age_seconds": %s,\n' "$MAX_AGE_SECONDS"
        printf '    "stale": %s,\n' "$(json_b "$BASE_STALE")"
        printf '    "future": %s,\n' "$(json_b "$BASE_FUTURE")"
        printf '    "age_ok": %s,\n' "$(json_b "$BASE_AGE_OK")"
        printf '    "start_time_utc": %s,\n' "$(json_nullable_q "$BASE_START_TIME")"
        printf '    "start_time_epoch": %s,\n' "$(json_nullable_num "$BASE_START_EPOCH")"
        printf '    "start_wal_lsn": %s,\n' "$(json_nullable_q "$BASE_START_LSN")"
        printf '    "start_wal_file": %s,\n' "$(json_nullable_q "$BASE_START_FILE")"
        printf '    "start_timeline": %s,\n' "$(json_nullable_num "$BASE_START_TIMELINE")"
        printf '    "wal_range_count": %s,\n' "$WAL_RANGE_COUNT"
        printf '    "wal_ranges": %s\n' "$(json_string_array ${WAL_RANGES[@]+"${WAL_RANGES[@]}"})"
        printf '  },\n'
        printf '  "wal_archive": {\n'
        printf '    "dirs": %s,\n' "$(json_string_array ${WAL_DIR_RESOLVED[@]+"${WAL_DIR_RESOLVED[@]}"})"
        printf '    "segment_count": %s,\n' "$SEG_COUNT"
        printf '    "segment_bytes": %s,\n' "$WAL_BYTES"
        printf '    "oldest_segment": %s,\n' "$(json_nullable_q "$WAL_OLDEST_NAME")"
        printf '    "newest_segment": %s,\n' "$(json_nullable_q "$WAL_NEWEST_NAME")"
        printf '    "oldest_mtime_utc": %s,\n' "$(json_nullable_q "$WAL_OLDEST_UTC")"
        printf '    "newest_mtime_utc": %s,\n' "$(json_nullable_q "$WAL_NEWEST_UTC")"
        printf '    "oldest_mtime_epoch": %s,\n' "$(json_nullable_num "$WAL_OLDEST_MTIME")"
        printf '    "newest_mtime_epoch": %s,\n' "$(json_nullable_num "$WAL_NEWEST_MTIME")"
        printf '    "archive_age_seconds": %s,\n' "$(json_nullable_num "$WAL_ARCHIVE_AGE")"
        printf '    "rpo_seconds": %s,\n' "$(json_nullable_num "$WAL_RPO_SECONDS")"
        printf '    "max_rpo_seconds": %s,\n' "$MAX_RPO_SECONDS"
        printf '    "stale": %s,\n' "$(json_b "$WAL_STALE")"
        printf '    "future": %s,\n' "$(json_b "$WAL_FUTURE")"
        printf '    "rpo_ok": %s,\n' "$(json_b "$WAL_RPO_OK")"
        printf '    "history_files": %s,\n' "$(json_string_array ${HIST_NAMES[@]+"${HIST_NAMES[@]}"})"
        printf '    "backup_label_files": %s,\n' "$(json_string_array ${BACKUP_LABELS[@]+"${BACKUP_LABELS[@]}"})"
        printf '    "pgrc_part_count": %s,\n' "$PGRC_COUNT"
        printf '    "pgrc_part_bytes": %s,\n' "$PGRC_BYTES"
        printf '    "pgrc_part_files": %s,\n' "$(json_string_array ${PGRC_NAMES[@]+"${PGRC_NAMES[@]}"})"
        printf '    "pgrc_parts_sha256": %s,\n' "$(json_nullable_q "$PGRC_SHA")"
        if [ -n "$TIMELINES_JSON" ]; then
            printf '    "timelines": %s,\n' "$TIMELINES_JSON"
        else
            printf '    "timelines": [],\n'
        fi
        printf '    "segments_sha256": %s,\n' "$(json_nullable_q "$WAL_SEGMENTS_SHA")"
        printf '    "wal_scan": {\n'
        printf '      "checked": %s,\n' "$WAL_SCAN_CHECKED"
        printf '      "limit": %s,\n' "$MAX_WAL_SCAN"
        printf '      "tool": %s\n' "$(json_nullable_q "$PG_WALDUMP_BIN")"
        printf '    }\n'
        printf '  },\n'
        printf '  "pgrust": {\n'
        if [ "$MODE" = pgrust ]; then
            printf '    "mode": "pgrust",\n'
            printf '    "enabled": true,\n'
            printf '    "experimental": true,\n'
            printf '    "production_supported": false,\n'
            printf '    "artifact_bin": %s,\n' "$(json_nullable_q "$PGRUST_BIN_RESOLVED")"
            printf '    "sharedir": %s,\n' "$(json_nullable_q "$PGRUST_SHAREDIR_RESOLVED")"
            printf '    "artifact_version": %s,\n' "$(json_nullable_q "$PGRUST_ARTIFACT_VERSION")"
            printf '    "artifact_valid": %s,\n' "$(json_b "$PGRUST_ARTIFACT_OK")"
            printf '    "require_library_extensions": %s,\n' "$(json_b "$REQUIRE_LIBRARY_EXTENSIONS")"
            printf '    "library_extensions": %s,\n' "$LIBRARY_EXTENSIONS_JSON"
            printf '    "walgen_required": true,\n'
            printf '    "walgen_stamps": %s,\n' "$WALGEN_COUNT"
            printf '    "walgen_manifest_files": %s,\n' "$WALGEN_MANIFEST_FILES"
            printf '    "walgen_manifest_dirs": %s,\n' "$WALGEN_MANIFEST_DIRS"
            printf '    "walgen_stamped_dirs": %s,\n' "$WALGEN_STAMPED_DIRS"
            printf '    "walgen_legacy_dirs": %s,\n' "$WALGEN_LEGACY_DIRS"
            printf '    "walgen_files": %s,\n' "$WALGEN_FILES_JSON"
            printf '    "walgen_sha256": %s,\n' "$(json_nullable_q "$WALGEN_SHA")"
            printf '    "pgrc_archive_parts": %s,\n' "$PGRC_COUNT"
            printf '    "pgrc_archive_bytes": %s,\n' "$PGRC_BYTES"
            printf '    "pgrc_parts_sha256": %s,\n' "$(json_nullable_q "$PGRC_SHA")"
            printf '    "pgrc_archive_parts_expected": %s,\n' "$(json_nullable_num "$EXPECT_PGRC_PARTS")"
            printf '    "pgrc_archive_parts_ok": %s\n' "$(json_b "$PGRC_EXPECT_OK")"
        else
            printf '    "mode": "native",\n'
            printf '    "enabled": false,\n'
            printf '    "experimental": false,\n'
            printf '    "production_supported": true,\n'
            printf '    "artifact_bin": null,\n'
            printf '    "sharedir": null,\n'
            printf '    "artifact_version": null,\n'
            printf '    "artifact_valid": false,\n'
            printf '    "require_library_extensions": false,\n'
            printf '    "library_extensions": [],\n'
            printf '    "walgen_required": false,\n'
            printf '    "walgen_stamps": 0,\n'
            printf '    "walgen_manifest_files": 0,\n'
            printf '    "walgen_manifest_dirs": 0,\n'
            printf '    "walgen_stamped_dirs": 0,\n'
            printf '    "walgen_legacy_dirs": 0,\n'
            printf '    "walgen_files": [],\n'
            printf '    "walgen_sha256": null,\n'
            printf '    "pgrc_archive_parts": 0,\n'
            printf '    "pgrc_archive_bytes": 0,\n'
            printf '    "pgrc_parts_sha256": null,\n'
            printf '    "pgrc_archive_parts_expected": null,\n'
            printf '    "pgrc_archive_parts_ok": true\n'
        fi
        printf '  },\n'
        printf '  "drill": {\n'
        printf '    "requested": %s,\n' "$(json_b "$DRILL_REQUESTED")"
        printf '    "performed": %s,\n' "$(json_b "$DRILL_PERFORMED")"
        printf '    "skipped_reason": %s,\n' "$(json_nullable_q "$DRILL_SKIPPED_REASON")"
        printf '    "target_mode": %s,\n' "$(json_nullable_q "$DRILL_TARGET_MODE")"
        printf '    "target_time": %s,\n' "$(json_nullable_q "$DRILL_TARGET_TIME")"
        printf '    "target_lsn": %s,\n' "$(json_nullable_q "$DRILL_TARGET_LSN")"
        printf '    "target_timeline": %s,\n' "$(json_nullable_q "$DRILL_TARGET_TIMELINE")"
        printf '    "expect_timeline": %s,\n' "$(json_nullable_num "$EXPECT_TIMELINE")"
        printf '    "verification_mode": %s,\n' "$(json_nullable_q "$DRILL_VERIFY_MODE")"
        printf '    "tables": %s,\n' "$(json_string_array ${TABLES[@]+"${TABLES[@]}"})"
        printf '    "verify_sql_count": %s,\n' "$VERIFY_SQL_COUNT"
        printf '    "exit_code": %s,\n' "$(json_nullable_num "$DRILL_EXIT_CODE")"
        printf '    "verified": %s,\n' "$(json_b "$DRILL_VERIFIED")"
        printf '    "rto_seconds": %s,\n' "$(json_nullable_num "$DRILL_RTO")"
        printf '    "recovery_seconds": %s,\n' "$(json_nullable_num "$DRILL_RECOVERY_SECONDS")"
        printf '    "max_rto_seconds": %s,\n' "$(json_nullable_num "$MAX_RTO_SECONDS")"
        printf '    "rto_ok": %s,\n' "$(json_b "$DRILL_RTO_OK")"
        printf '    "temp_clean": %s,\n' "$(json_b "$DRILL_TEMP_CLEAN")"
        printf '    "error": %s,\n' "$(json_nullable_q "$DRILL_ERROR")"
        printf '    "log": %s\n' "$(json_nullable_q "$DRILL_LOG")"
        printf '  },\n'
        printf '  "checks": ['
        i=0
        while [ "$i" -lt "$CHECK_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ','; fi
            printf '\n    {"name": %s, "status": %s, "detail": %s}' \
                "$(json_q "${CHECKS_NAME[$i]}")" \
                "$(json_q "${CHECKS_STATUS[$i]}")" \
                "$(json_q "${CHECKS_DETAIL[$i]}")"
            i=$((i + 1))
        done
        if [ "$CHECK_COUNT" -gt 0 ]; then printf '\n  '; fi
        printf '],\n'
        printf '  "warnings": ['
        i=0
        while [ "$i" -lt "$WARNING_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ','; fi
            printf '\n    '
            json_q "${WARNINGS[$i]}"
            i=$((i + 1))
        done
        if [ "$WARNING_COUNT" -gt 0 ]; then printf '\n  '; fi
        printf '],\n'
        printf '  "errors": ['
        i=0
        while [ "$i" -lt "$ERROR_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ','; fi
            printf '\n    '
            json_q "${ERRORS[$i]}"
            i=$((i + 1))
        done
        if [ "$ERROR_COUNT" -gt 0 ]; then printf '\n  '; fi
        printf '],\n'
        printf '  "reports": {\n'
        printf '    "json": %s,\n' "$(json_nullable_q "$REPORT_JSON")"
        printf '    "markdown": %s,\n' "$(json_nullable_q "$REPORT_MARKDOWN")"
        printf '    "history_file": %s\n' "$(json_nullable_q "$HISTORY_FILE")"
        printf '  }\n'
        printf '}\n'
    } > "$temp" || return 1
    chmod 600 "$temp" 2>/dev/null || true
    mv -- "$temp" "$target" || return 1
    TMP_REPORT_JSON=""
    fsync_path "$(dirname -- "$target")" || true
    return 0
}

write_markdown_report() {
    local target=$1 temp i
    temp=$(mktemp "$(dirname -- "$target")/.$(basename -- "$target").tmp.XXXXXX") || return 1
    TMP_REPORT_MD=$temp
    {
        printf '# PITR cadence verification report\n\n'
        printf -- '- **Status:** %s\n' "$STATUS"
        printf -- '- **Generated (UTC):** %s\n' "$NOW_ISO"
        printf -- '- **Mode:** %s\n' "$MODE_STR"
        printf -- '- **Flavor / cadence mode:** %s\n' "$MODE"
        if [ "$MODE" = pgrust ]; then
            printf -- '- **Experimental:** true\n'
            printf -- '- **Production supported:** false (experimental pgrust self-PITR cadence; NOT production PITR evidence; native PG18 is the supported path)\n'
            printf -- "- **Gate:** \`--experimental-pgrust-pitr\` acknowledged=true\n"
        else
            printf -- '- **Experimental:** false\n'
            printf -- '- **Production supported:** true\n'
        fi
        printf -- '- **Exit code:** %s\n' "$EXIT_CODE"
        printf -- "- **Base backup:** \`%s\` (%s)\n" "${BASE_DIR:-none}" "${BASE_FORMAT:-none}"
        printf -- "- **Manifest:** verified=%s by=%s\n" "$MANIFEST_VERIFIED" "${MANIFEST_VERIFIED_BY:-none}"
        printf -- '- **Base backup age / max age:** %ss / %ss (stale=%s, age_ok=%s)\n' "${BASE_AGE_SECONDS:-unknown}" "$MAX_AGE_SECONDS" "$BASE_STALE" "$BASE_AGE_OK"
        printf -- '- **START WAL LOCATION:** %s (file %s, timeline %s)\n' "${BASE_START_LSN:-unknown}" "${BASE_START_FILE:-unknown}" "${BASE_START_TIMELINE:-unknown}"
        printf -- '- **WAL archive dirs:** %s\n' "$(json_string_array ${WAL_DIR_RESOLVED[@]+"${WAL_DIR_RESOLVED[@]}"})"
        printf -- '- **WAL segments / bytes:** %s / %s\n' "$SEG_COUNT" "$WAL_BYTES"
        printf -- '- **WAL range:** %s .. %s (%s .. %s)\n' "${WAL_OLDEST_NAME:-none}" "${WAL_NEWEST_NAME:-none}" "${WAL_OLDEST_UTC:-unknown}" "${WAL_NEWEST_UTC:-unknown}"
        printf -- '- **Archive age / RPO:** %ss (max %ss, rpo_ok=%s, stale=%s)\n' "${WAL_ARCHIVE_AGE:-unknown}" "$MAX_RPO_SECONDS" "$WAL_RPO_OK" "$WAL_STALE"
        printf -- '- **WAL history files:** %s\n' "$(json_string_array ${HIST_NAMES[@]+"${HIST_NAMES[@]}"})"
        printf -- '- **WAL decode checked:** %s (limit %s)\n' "$WAL_SCAN_CHECKED" "$MAX_WAL_SCAN"
        printf -- "- **Segments SHA-256:** \`%s\`\n\n" "${WAL_SEGMENTS_SHA:-unknown}"
        if [ "$MODE" = pgrust ]; then
            printf '## Experimental pgrust self-PITR checks\n\n'
            printf "Experimental and **not production PITR evidence**. Requires \`--experimental-pgrust-pitr\` and \`--pgrust-bin DIR\`; native PostgreSQL 18 remains the supported production path.\n\n"
            printf '| Field | Value |\n| --- | --- |\n'
            printf '| pgrust artifact | %s |\n' "$(md_escape "${PGRUST_BIN_RESOLVED:-none}")"
            printf '| pgrust share | %s |\n' "$(md_escape "${PGRUST_SHAREDIR_RESOLVED:-none}")"
            printf '| pgrust version | %s |\n' "$(md_escape "${PGRUST_ARTIFACT_VERSION:-unknown}")"
            printf '| Require library extensions | %s (%s) |\n' "$REQUIRE_LIBRARY_EXTENSIONS" "$(md_escape "$LIBRARY_EXTENSIONS_JSON")"
            printf '| WALGEN stamps / manifest dirs / stamped / legacy | %s / %s / %s / %s |\n' "$WALGEN_COUNT" "$WALGEN_MANIFEST_DIRS" "$WALGEN_STAMPED_DIRS" "$WALGEN_LEGACY_DIRS"
            printf "| WALGEN SHA-256 | \`%s\` |\n" "${WALGEN_SHA:-unknown}"
            printf "| .pgrc archive parts / bytes / SHA-256 | %s / %s / \`%s\` |\n" "$PGRC_COUNT" "$PGRC_BYTES" "${PGRC_SHA:-none}"
            printf "| .pgrc archive parts expected / ok | %s / %s |\n\n" "${EXPECT_PGRC_PARTS:-none}" "$PGRC_EXPECT_OK"
        fi
        printf '## PITR drill\n\n'
        printf '| Field | Value |\n| --- | --- |\n'
        printf '| Requested / performed | %s / %s |\n' "$DRILL_REQUESTED" "$DRILL_PERFORMED"
        printf '| Skipped reason | %s |\n' "$(md_escape "${DRILL_SKIPPED_REASON:-none}")"
        printf '| Target | mode=%s time=%s lsn=%s timeline=%s |\n' "${DRILL_TARGET_MODE:-none}" "${DRILL_TARGET_TIME:-none}" "${DRILL_TARGET_LSN:-none}" "${DRILL_TARGET_TIMELINE:-none}"
        printf '| Verification | mode=%s tables=%s verify_sql=%s |\n' "${DRILL_VERIFY_MODE:-none}" "$TABLE_COUNT" "$VERIFY_SQL_COUNT"
        printf '| Exit / verified | %s / %s |\n' "${DRILL_EXIT_CODE:-none}" "$DRILL_VERIFIED"
        printf '| RTO / recovery seconds | %s / %s |\n' "${DRILL_RTO:-null}" "${DRILL_RECOVERY_SECONDS:-null}"
        printf '| RTO budget | max=%s rto_ok=%s |\n' "${MAX_RTO_SECONDS:-none}" "$DRILL_RTO_OK"
        printf '| Temp clean | %s |\n' "$DRILL_TEMP_CLEAN"
        printf '| Error | %s |\n\n' "$(md_escape "${DRILL_ERROR:-none}")"
        printf '## Checks\n\n| Check | Status | Detail |\n| --- | --- | --- |\n'
        i=0
        while [ "$i" -lt "$CHECK_COUNT" ]; do
            printf '| %s | %s | %s |\n' \
                "$(md_escape "${CHECKS_NAME[$i]}")" \
                "$(md_escape "${CHECKS_STATUS[$i]}")" \
                "$(md_escape "${CHECKS_DETAIL[$i]}")"
            i=$((i + 1))
        done
        printf '\n## Warnings\n\n'
        if [ "$WARNING_COUNT" -eq 0 ]; then
            printf 'None.\n'
        else
            i=0
            while [ "$i" -lt "$WARNING_COUNT" ]; do
                printf -- '- %s\n' "$(md_escape "${WARNINGS[$i]}")"
                i=$((i + 1))
            done
        fi
        printf '\n## Errors\n\n'
        if [ "$ERROR_COUNT" -eq 0 ]; then
            printf 'None.\n'
        else
            i=0
            while [ "$i" -lt "$ERROR_COUNT" ]; do
                printf -- '- %s\n' "$(md_escape "${ERRORS[$i]}")"
                i=$((i + 1))
            done
        fi
    } > "$temp" || return 1
    chmod 600 "$temp" 2>/dev/null || true
    mv -- "$temp" "$target" || return 1
    TMP_REPORT_MD=""
    fsync_path "$(dirname -- "$target")" || true
    return 0
}

write_history_record() {
    local target=$1 line parent_dir
    parent_dir=$(dirname -- "$target")
    mkdir -p -- "$parent_dir" || return 1
    local need_newline=0
    if [ -f "$target" ] && [ -s "$target" ]; then
        if [ -n "$(tail -c 1 "$target" 2>/dev/null || true)" ]; then
            need_newline=1
        fi
    fi
    line=$(printf '{"schema":%s,"recorded_at_utc":%s,"recorded_at_epoch":%s,"status":%s,"exit_code":%s,"mode":%s,"flavor":%s,"cadence_mode":%s,"requested_mode":%s,"experimental":%s,"production_supported":%s,"gate_acknowledged":%s,"pgrust_bin":%s,"walgen_stamps":%s,"walgen_manifest_dirs":%s,"walgen_stamped_dirs":%s,"pgrc_archive_parts":%s,"pgrc_archive_bytes":%s,"pgrc_archive_parts_expected":%s,"pgrc_archive_parts_ok":%s,"require_library_extensions":%s,"basebackup_dir":%s,"basebackup_format":%s,"manifest_verified_by":%s,"basebackup_age_seconds":%s,"rpo_seconds":%s,"max_age_seconds":%s,"max_rpo_seconds":%s,"age_ok":%s,"rpo_ok":%s,"wal_segment_count":%s,"wal_segment_bytes":%s,"wal_oldest_segment":%s,"wal_newest_segment":%s,"archive_age_seconds":%s,"wal_scan_checked":%s,"drill_requested":%s,"drill_performed":%s,"drill_verified":%s,"target_mode":%s,"rto_seconds":%s,"recovery_seconds":%s,"rto_ok":%s,"max_rto_seconds":%s,"temp_clean":%s,"warnings":%s,"errors":%s}' \
        "$(json_q "$HISTORY_SCHEMA")" \
        "$(json_q "$NOW_ISO")" \
        "$(json_nullable_num "$NOW_EPOCH")" \
        "$(json_q "$STATUS")" \
        "$EXIT_CODE" \
        "$(json_q "$MODE_STR")" \
        "$(json_q "$MODE")" \
        "$(json_q "$MODE")" \
        "$(json_q "$MODE")" \
        "$(if [ "$MODE" = pgrust ]; then printf true; else printf false; fi)" \
        "$(if [ "$MODE" = pgrust ]; then printf false; else printf true; fi)" \
        "$(if [ "$MODE" = pgrust ]; then printf true; else printf true; fi)" \
        "$(json_nullable_q "${PGRUST_BIN_RESOLVED:-}")" \
        "$WALGEN_COUNT" \
        "$WALGEN_MANIFEST_DIRS" \
        "$WALGEN_STAMPED_DIRS" \
        "$PGRC_COUNT" \
        "$PGRC_BYTES" \
        "$(json_nullable_num "$EXPECT_PGRC_PARTS")" \
        "$(json_b "$PGRC_EXPECT_OK")" \
        "$(json_b "$REQUIRE_LIBRARY_EXTENSIONS")" \
        "$(json_nullable_q "$BASE_DIR")" \
        "$(json_nullable_q "$BASE_FORMAT")" \
        "$(json_nullable_q "$MANIFEST_VERIFIED_BY")" \
        "$(json_nullable_num "$BASE_AGE_SECONDS")" \
        "$(json_nullable_num "$WAL_RPO_SECONDS")" \
        "$MAX_AGE_SECONDS" \
        "$MAX_RPO_SECONDS" \
        "$(json_b "$BASE_AGE_OK")" \
        "$(json_b "$WAL_RPO_OK")" \
        "$SEG_COUNT" \
        "$WAL_BYTES" \
        "$(json_nullable_q "$WAL_OLDEST_NAME")" \
        "$(json_nullable_q "$WAL_NEWEST_NAME")" \
        "$(json_nullable_num "$WAL_ARCHIVE_AGE")" \
        "$WAL_SCAN_CHECKED" \
        "$(json_b "$DRILL_REQUESTED")" \
        "$(json_b "$DRILL_PERFORMED")" \
        "$(json_b "$DRILL_VERIFIED")" \
        "$(json_nullable_q "$DRILL_TARGET_MODE")" \
        "$(json_nullable_num "$DRILL_RTO")" \
        "$(json_nullable_num "$DRILL_RECOVERY_SECONDS")" \
        "$(json_b "$DRILL_RTO_OK")" \
        "$(json_nullable_num "$MAX_RTO_SECONDS")" \
        "$(json_b "$DRILL_TEMP_CLEAN")" \
        "$WARNING_COUNT" \
        "$ERROR_COUNT")
    if [ "$need_newline" -eq 1 ]; then
        printf '\n' >> "$target" || return 1
    fi
    printf '%s\n' "$line" >> "$target" || return 1
    chmod 600 "$target" 2>/dev/null || true
    fsync_path "$target" || return 1
    return 0
}

if [ -n "$REPORT_JSON" ]; then
    mkdir -p -- "$(dirname -- "$REPORT_JSON")" || fail_check "report-json-write" "cannot create parent directory for JSON report: $REPORT_JSON"
    write_json_report "$REPORT_JSON" || fail_check "report-json-write" "failed to write JSON report atomically: $REPORT_JSON"
fi
if [ -n "$REPORT_MARKDOWN" ]; then
    mkdir -p -- "$(dirname -- "$REPORT_MARKDOWN")" || fail_check "report-markdown-write" "cannot create parent directory for Markdown report: $REPORT_MARKDOWN"
    write_markdown_report "$REPORT_MARKDOWN" || fail_check "report-markdown-write" "failed to write Markdown report atomically: $REPORT_MARKDOWN"
fi
if [ -n "$HISTORY_FILE" ]; then
    write_history_record "$HISTORY_FILE" || fail_check "history-write" "failed to append PITR cadence history: $HISTORY_FILE"
fi

# Recompute final status after any report/history write failures and rewrite
# the JSON report best-effort so its embedded status matches exit status.
if [ "$ERROR_COUNT" -gt 0 ]; then
    STATUS="FAIL"
    EXIT_CODE=1
else
    STATUS="PASS"
    EXIT_CODE=0
fi
if [ -n "$REPORT_JSON" ] && [ "$EXIT_CODE" -eq 1 ] && [ -e "$REPORT_JSON" ]; then
    write_json_report "$REPORT_JSON" >/dev/null 2>&1 || true
fi

if [ "$EXIT_CODE" -ne 0 ]; then
    i=0
    while [ "$i" -lt "$ERROR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    printf '%s: PITR_CADENCE_FAIL status=%s mode=%s flavor=%s experimental=%s production_supported=%s basebackup=%s wal_segments=%s walgen_stamps=%s pgrc_parts=%s base_age=%s archive_age=%s drill_performed=%s rto=%s errors=%s warnings=%s\n' \
        "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "$MODE" "$([ "$MODE" = pgrust ] && printf true || printf false)" "$([ "$MODE" = pgrust ] && printf false || printf true)" \
        "${BASE_DIR:-none}" "$SEG_COUNT" "$WALGEN_COUNT" "$PGRC_COUNT" \
        "${BASE_AGE_SECONDS:-unknown}" "${WAL_ARCHIVE_AGE:-unknown}" "$DRILL_PERFORMED" \
        "${DRILL_RTO:-n/a}" "$ERROR_COUNT" "$WARNING_COUNT"
    exit 1
fi
printf '%s: PITR_CADENCE_OK status=%s mode=%s flavor=%s experimental=%s production_supported=%s basebackup=%s wal_segments=%s wal_bytes=%s walgen_stamps=%s pgrc_parts=%s base_age_seconds=%s archive_age_seconds=%s rpo_seconds=%s rto_seconds=%s recovery_seconds=%s drill_performed=%s warnings=%s\n' \
    "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "$MODE" "$([ "$MODE" = pgrust ] && printf true || printf false)" "$([ "$MODE" = pgrust ] && printf false || printf true)" \
    "${BASE_DIR:-none}" "$SEG_COUNT" "$WAL_BYTES" "$WALGEN_COUNT" "$PGRC_COUNT" \
    "${BASE_AGE_SECONDS:-unknown}" "${WAL_ARCHIVE_AGE:-unknown}" "${WAL_RPO_SECONDS:-unknown}" \
    "${DRILL_RTO:-n/a}" "${DRILL_RECOVERY_SECONDS:-n/a}" \
    "$([ "$DRILL_PERFORMED" -eq 1 ] && printf 'true' || printf 'false')" "$WARNING_COUNT"
exit 0
