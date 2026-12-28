#!/usr/bin/env bash
# Scheduled/frequent backup cadence verification and recorded restore drill.
#
# Verifies the newest logical backup set in --backup-dir and/or --offsite-dir:
#   - required dump + .sha256 + .meta sidecars, checksum format/security and
#     ownership, metadata consistency, encryption policy;
#   - offsite copy presence, byte/SHA-256 equality, sidecar equality and
#     offsite-manifest.tsv status=verified when the manifest is present;
#   - backup age/RPO against --max-age-seconds / --max-rpo-seconds (default
#     86400 s) and local/offsite retention counts against --min-keep/--max-keep;
#   - optional full restore drill (default) through scripts/ops/restore_drill.sh
#     against the offsite copy when configured (otherwise local), measuring
#     wall-clock restore RTO and recording RPO/RTO in JSON/Markdown reports and
#     an append-only JSONL history file.
#
# Exit codes: 0 PASS, 1 runtime/verification/restore failure, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
RESTORE_SCRIPT="$SCRIPT_DIR/restore_drill.sh"
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
REPORT_SCHEMA="pgrust-backup-cadence-report-v1"
MAC_ALG=hmac-sha256
HISTORY_SCHEMA="pgrust-backup-cadence-history-v1"

LOCAL_DIR=${BACKUP_DIR:-}
OFFSITE_DIR=${BACKUP_OFFSITE_DIR:-}
PASSPHRASE_FILE=${BACKUP_ENCRYPT_PASSPHRASE_FILE:-}
KMS_UNWRAP_COMMAND=${BACKUP_KMS_UNWRAP_COMMAND:-}
KMS_KEY_ID=${BACKUP_KMS_KEY_ID:-}
MAC_KEY_FILE=${BACKUP_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${BACKUP_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${BACKUP_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${BACKUP_MAC_KEY_ID:-}
MAC_KEY_ID_ARG_SET=0
META_MAC_KEY_SOURCE=""
META_MAC_KEY_ID=""
PG_BIN=${PG_BIN:-}
MODE=${RESTORE_DRILL_MODE:-local}
DOCKER_IMAGE=${RESTORE_DRILL_IMAGE:-postgres:18}
TIMEOUT=""
PORT=""
TARGET_DB=""
MAX_AGE_SECONDS=${BACKUP_CADENCE_MAX_AGE_SECONDS:-${BACKUP_CADENCE_MAX_RPO_SECONDS:-86400}}
MAX_RTO_SECONDS=${BACKUP_CADENCE_MAX_RTO_SECONDS:-}
MIN_KEEP=${BACKUP_CADENCE_MIN_KEEP:-1}
MAX_KEEP=${BACKUP_CADENCE_MAX_KEEP:-}
REQUIRE_ENCRYPTION=${BACKUP_CADENCE_REQUIRE_ENCRYPTION:-0}
REPORT_JSON=""
REPORT_MARKDOWN=""
HISTORY_FILE=${BACKUP_CADENCE_HISTORY_FILE:-}
WORK_DIR=""
KEEP_WORK=0
VERIFY_ONLY=0
DRY_RUN=0
NOW_EPOCH_OVERRIDE=${BACKUP_CADENCE_NOW_EPOCH:-}
OPENSSL_BIN=${OPENSSL_BIN:-}
TABLES=()
TABLE_COUNT=0
EXPECT_ROWS_SPECS=()
EXPECT_ROWS_COUNT=0
EXPECT_CHECKSUMS=()
EXPECT_CHECKSUM_COUNT=0
VERIFY_SQLS=()
VERIFY_SQL_COUNT=0

# Report/verification state.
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

HAS_LOCAL=0
HAS_OFFSITE=0
LOCAL_DIR_RESOLVED=""
OFFSITE_DIR_RESOLVED=""
LOCAL_EXISTS=0
OFFSITE_EXISTS=0
LOCAL_NEWEST=""
OFFSITE_NEWEST=""
PRIMARY_BASE=""
PRIMARY_SHA256=""
PRIMARY_BYTES=""
PRIMARY_ENCRYPTION=""
PRIMARY_ENCRYPTED=0
PRIMARY_MAC_KEY_SOURCE="none"
PRIMARY_MAC_KEY_ID="none"
PRIMARY_CREATED_AT=""
PRIMARY_DATABASE=""
PRIMARY_PATH=""
CREATED_EPOCH=""
AGE_SECONDS=""
STALE=0
RPO_OK=1

LOCAL_TOTAL=0
LOCAL_COMPLETE=0
LOCAL_INCOMPLETE=0
LOCAL_ORPHANS=0
LOCAL_PARTIALS=0
OFF_TOTAL=0
OFF_COMPLETE=0
OFF_INCOMPLETE=0
OFF_ORPHANS=0
OFF_PARTIALS=0
LOCAL_VERIFIED=0
OFFSITE_VERIFIED=0
LOCAL_OK=0
OFFSITE_OK=0
MANIFEST_PRESENT=0
MANIFEST_STATUS="absent"
MANIFEST_OK=1
OFFSITE_MATCH_OK=1
RETENTION_OK=1
CHECKSUM_OK=1
CHECKSUM_FORMAT_OK=1
META_OK=1
PERMISSIONS_OK=1
OWNERSHIP_OK=1
PLAINTEXT_PRESENT=0
PASS_SECRET=""

RESTORE_REQUESTED=0
RESTORE_PERFORMED=0
RESTORE_SKIPPED_REASON=""
RESTORE_SOURCE=""
RESTORE_VERIFIED=0
RESTORE_SECONDS=""
RTO_SECONDS=""
RTO_OK=1
RESTORE_DRILL_RESTORE_SECONDS=""
RESTORE_DRILL_TOTAL_SECONDS=""
RESTORE_ERROR=""
RESTORE_VERIFICATION_MODE=""
RESTORE_TEMP_CLEAN=1
GENERIC_SQL="SELECT current_setting('server_version_num')::int / 10000 = 18 AND (SELECT count(*) FROM pg_catalog.pg_class) > 0"

WORK_DIR_EXPLICIT=0
TMP_REPORT_JSON=""
TMP_REPORT_MD=""
MAC_TMP_DIR=""

usage() {
    cat <<'EOF'
Usage: backup_cadence.sh --backup-dir DIR [options]

Verify the newest logical backup set (local and/or offsite), check backup
age/RPO and retention, optionally restore it into a disposable PostgreSQL 18
target, and record JSON/Markdown/JSONL cadence results.

Backup inputs:
  --backup-dir DIR        Local backup directory (or BACKUP_DIR).
  --offsite-dir DIR       Verified offsite copy directory (or
                          BACKUP_OFFSITE_DIR). When both directories are given,
                          the offsite copy must match the newest local backup
                          and is preferred for the restore drill.
  At least one of --backup-dir / --offsite-dir is required.
  --require-encryption    Fail if the newest backup is plaintext or any
                          plaintext *.dump artifact is present in the backup
                          directories (or BACKUP_CADENCE_REQUIRE_ENCRYPTION=1).
  --passphrase-file FILE  Decryption passphrase file (first line) for encrypted
                          backups (or BACKUP_ENCRYPT_PASSPHRASE_FILE). Only the
                          path is passed to OpenSSL/restore_drill.sh; the value
                          is never printed, logged, or put in reports/argv.
  --kms-unwrap-command CMD
                          KMS/HSM unwrap command for kms-envelope backups (or
                          BACKUP_KMS_UNWRAP_COMMAND); passed to
                          restore_drill.sh (operator-provided /bin/sh -c CMD;
                          wrapped key on stdin, raw 32-byte DEK on stdout).
  --kms-key-id ID         Expected KMS key id for kms-envelope backups (or
                          BACKUP_KMS_KEY_ID); passed to restore_drill.sh and
                          must match metadata kms_key_id.
  --mac-key-file FILE     Independent MAC key file for artifacts with
                          mac_key_source=independent (raw >=32 bytes, regular
                          non-symlink, owner-only mode such as 0600; or
                          BACKUP_MAC_KEY_FILE). Mutually exclusive with
                          --mac-kms-unwrap-command. Derived-MAC artifacts fail
                          closed if an independent key is supplied. Passed to
                          restore_drill.sh; key bytes never enter logs/reports.
  --mac-kms-unwrap-command CMD
                          Operator KMS/HSM unwrap hook for the independent MAC
                          key (or BACKUP_MAC_KMS_UNWRAP_COMMAND): optional
                          envelope bytes on stdin, raw >=32-byte key on stdout,
                          env MAC_KEY_ID set, stderr suppressed, output kept
                          only in a private 0600 temp file.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes for the MAC key unwrap hook.
  --mac-key-id ID         Optional MAC key identifier
                          [A-Za-z0-9._:@-]+ (or BACKUP_MAC_KEY_ID); must match
                          metadata mac_key_id for independent artifacts.
  --max-age-seconds N     Fail if the newest backup is older than N seconds.
                          Default 86400 (or BACKUP_CADENCE_MAX_AGE_SECONDS /
                          BACKUP_CADENCE_MAX_RPO_SECONDS).
                          --max-rpo-seconds is an alias.
  --max-rpo-seconds N     Alias for --max-age-seconds.
  --min-keep N            Require at least N complete backup sets (dump +
                          .sha256 + .meta) in each configured directory.
                          Default 1; 0 disables the minimum check (or
                          BACKUP_CADENCE_MIN_KEEP).
  --max-keep N            Fail if a configured directory contains more than N
                          timestamped backup sets (or BACKUP_CADENCE_MAX_KEEP).
                          Disabled by default.
  --max-rto-seconds N     Optional fail-closed restore wall-time/RTO budget
                          (or BACKUP_CADENCE_MAX_RTO_SECONDS). Disabled by
                          default (RTO is always recorded).

Restore drill (enabled by default; uses offsite copy when configured):
  --verify-only           Verify artifacts/RPO/retention only; do not restore.
  --no-restore            Alias for --verify-only (artifact verification only).
  --pg-bin DIR            Official PostgreSQL 18 binary directory passed to
                          restore_drill.sh (local mode).
  --mode local|docker     restore_drill.sh target mode (default local or
                          RESTORE_DRILL_MODE).
  --docker-image IMAGE    Disposable Docker image for --mode docker (default
                          postgres:18 or RESTORE_DRILL_IMAGE; never pulled).
  --timeout SECONDS       Startup/readiness timeout passed to restore_drill.sh.
  --port PORT             Local disposable target port passed to restore_drill.
  --target-db NAME        Target database name passed to restore_drill.
  --table TABLE           Repeatable table to verify (passed through).
  --expect-rows T=N       Repeatable row-count assertion (implies --table T).
  --expect-checksum T=MD5 Repeatable table checksum assertion (implies
                          --table T).
  --verify-sql SQL        Repeatable truthy scalar SQL assertion (passed
                          through). With no explicit verification arguments a
                          generic PostgreSQL 18 catalog reachability assertion
                          is used and reported as verification_mode=generic.

Planning/output:
  --check, --dry-run      Validate options, artifacts, RPO/retention, and (for
                          full mode) restore_drill.sh --dry-run; do not start a
                          server, create reports/history/work dirs, or restore.
  --report-json FILE      Write the JSON report atomically (mode 0600).
  --report-markdown FILE  Write the Markdown summary atomically (mode 0600).
  --output FILE           Alias for --report-markdown.
  --history-file FILE     Append one JSON record to this append-only JSONL
                          cadence history file (created mode 0600, fsynced).
  --work-dir DIR          Empty/new directory for restore logs/temp files
                          (kept for inspection; default: private mktemp dir).
  --keep-work             Keep the auto-created work dir after the run.
  --now-epoch EPOCH       Override the current Unix time for deterministic
                          RPO/age evaluation (verification/replay/tests only;
                          default wall clock or BACKUP_CADENCE_NOW_EPOCH).
  -h, --help              Show this help.

Exit codes: 0 PASS, 1 verification/restore failure, 2 usage error.

Reports include schema pgrust-backup-cadence-report-v1 with backup identity,
SHA-256, metadata, age/RPO seconds, restore source and measured restore_seconds/
rto_seconds, verification mode/tables/checksums, retention counts, checks,
warnings, errors, and overall PASS/FAIL. History lines use
pgrust-backup-cadence-history-v1. Passphrase values never appear in logs,
reports, history, or argv; restore_drill.sh reads the key with -pass file:<path>.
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

is_valid_db_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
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
    EXPECT_CHECKSUM_COUNT=$((EXPECT_CHECKSUM_COUNT + 1))
}

add_verify_sql() {
    if [ -z "$1" ]; then
        usage_error "--verify-sql requires a non-empty SQL statement"
    fi
    VERIFY_SQLS[VERIFY_SQL_COUNT]=$1
    VERIFY_SQL_COUNT=$((VERIFY_SQL_COUNT + 1))
}

while [ $# -gt 0 ]; do
    case "$1" in
        --backup-dir)
            need_value "$1" "$#"
            LOCAL_DIR=$2
            shift 2
            ;;
        --backup-dir=*)
            LOCAL_DIR=${1#*=}
            shift
            ;;
        --offsite-dir)
            need_value "$1" "$#"
            OFFSITE_DIR=$2
            shift 2
            ;;
        --offsite-dir=*)
            OFFSITE_DIR=${1#*=}
            shift
            ;;
        --passphrase-file)
            need_value "$1" "$#"
            PASSPHRASE_FILE=$2
            shift 2
            ;;
        --passphrase-file=*)
            PASSPHRASE_FILE=${1#*=}
            shift
            ;;
        --kms-unwrap-command)
            need_value "$1" "$#"
            KMS_UNWRAP_COMMAND=$2
            shift 2
            ;;
        --kms-unwrap-command=*)
            KMS_UNWRAP_COMMAND=${1#*=}
            shift
            ;;
        --kms-key-id)
            need_value "$1" "$#"
            KMS_KEY_ID=$2
            shift 2
            ;;
        --kms-key-id=*)
            KMS_KEY_ID=${1#*=}
            shift
            ;;
        --mac-key-file)
            need_value "$1" "$#"
            MAC_KEY_FILE=$2
            shift 2
            ;;
        --mac-key-file=*)
            MAC_KEY_FILE=${1#*=}
            shift
            ;;
        --mac-kms-unwrap-command)
            need_value "$1" "$#"
            MAC_KMS_UNWRAP_COMMAND=$2
            shift 2
            ;;
        --mac-kms-unwrap-command=*)
            MAC_KMS_UNWRAP_COMMAND=${1#*=}
            shift
            ;;
        --mac-kms-envelope-file)
            need_value "$1" "$#"
            MAC_KMS_ENVELOPE_FILE=$2
            shift 2
            ;;
        --mac-kms-envelope-file=*)
            MAC_KMS_ENVELOPE_FILE=${1#*=}
            shift
            ;;
        --mac-key-id)
            need_value "$1" "$#"
            MAC_KEY_ID_OPT=$2
            MAC_KEY_ID_ARG_SET=1
            shift 2
            ;;
        --mac-key-id=*)
            MAC_KEY_ID_OPT=${1#*=}
            MAC_KEY_ID_ARG_SET=1
            shift
            ;;
        --require-encryption)
            REQUIRE_ENCRYPTION=1
            shift
            ;;
        --max-age-seconds|--max-rpo-seconds)
            need_value "$1" "$#"
            MAX_AGE_SECONDS=$2
            shift 2
            ;;
        --max-age-seconds=*|--max-rpo-seconds=*)
            MAX_AGE_SECONDS=${1#*=}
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
        --min-keep)
            need_value "$1" "$#"
            MIN_KEEP=$2
            shift 2
            ;;
        --min-keep=*)
            MIN_KEEP=${1#*=}
            shift
            ;;
        --max-keep)
            need_value "$1" "$#"
            MAX_KEEP=$2
            shift 2
            ;;
        --max-keep=*)
            MAX_KEEP=${1#*=}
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
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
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
        --docker-image)
            need_value "$1" "$#"
            DOCKER_IMAGE=$2
            shift 2
            ;;
        --docker-image=*)
            DOCKER_IMAGE=${1#*=}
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
        --port)
            need_value "$1" "$#"
            PORT=$2
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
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
        --history-file)
            need_value "$1" "$#"
            HISTORY_FILE=$2
            shift 2
            ;;
        --history-file=*)
            HISTORY_FILE=${1#*=}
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
        --keep-work)
            KEEP_WORK=1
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

if [ -z "$LOCAL_DIR" ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "at least one of --backup-dir / --offsite-dir is required"
fi
case "$MODE" in
    local|docker) ;;
    *) usage_error "--mode must be local or docker" ;;
esac
if ! is_uint "$MAX_AGE_SECONDS"; then
    usage_error "--max-age-seconds/--max-rpo-seconds must be a non-negative integer"
fi
if [ -n "$MAX_RTO_SECONDS" ] && ! is_uint "$MAX_RTO_SECONDS"; then
    usage_error "--max-rto-seconds must be a non-negative integer"
fi
if ! is_uint "$MIN_KEEP"; then
    usage_error "--min-keep must be a non-negative integer"
fi
if [ -n "$MAX_KEEP" ]; then
    if ! is_uint "$MAX_KEEP"; then
        usage_error "--max-keep must be a non-negative integer"
    fi
    if [ "$MAX_KEEP" -lt 1 ]; then
        usage_error "--max-keep must be >= 1"
    fi
    if [ "$MIN_KEEP" -gt "$MAX_KEEP" ]; then
        usage_error "--min-keep ($MIN_KEEP) cannot exceed --max-keep ($MAX_KEEP)"
    fi
fi
if [ -n "$TIMEOUT" ] && ! is_uint "$TIMEOUT"; then
    usage_error "--timeout must be a positive integer"
fi
if [ -n "$PORT" ]; then
    if ! is_uint "$PORT" || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be an integer between 1 and 65535"
    fi
    if [ "$PORT" -eq 5432 ]; then
        usage_error "--port must not be the default PostgreSQL port 5432"
    fi
fi
if [ -n "$TARGET_DB" ] && ! is_valid_db_name "$TARGET_DB"; then
    usage_error "--target-db must be a simple identifier [A-Za-z_][A-Za-z0-9_]*"
fi
case "$REQUIRE_ENCRYPTION" in
    1|true|TRUE|yes|YES|on|ON) REQUIRE_ENCRYPTION=1 ;;
    0|false|FALSE|no|NO|off|OFF|'') REQUIRE_ENCRYPTION=0 ;;
    *) usage_error "BACKUP_CADENCE_REQUIRE_ENCRYPTION must be boolean (0/1)" ;;
esac
if [ -n "$NOW_EPOCH_OVERRIDE" ] && ! is_uint "$NOW_EPOCH_OVERRIDE"; then
    usage_error "--now-epoch/BACKUP_CADENCE_NOW_EPOCH must be a non-negative integer"
fi
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi
if [ "$VERIFY_ONLY" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
    MODE_STR="verify-only-dry-run"
elif [ "$DRY_RUN" -eq 1 ]; then
    MODE_STR="dry-run"
elif [ "$VERIFY_ONLY" -eq 1 ]; then
    MODE_STR="verify-only"
else
    MODE_STR="full"
fi

# --- Helpers ----------------------------------------------------------------

add_error() {
    ERRORS[ERROR_COUNT]=$1
    ERROR_COUNT=$((ERROR_COUNT + 1))
}

add_warning() {
    WARNINGS[WARNING_COUNT]=$1
    WARNING_COUNT=$((WARNING_COUNT + 1))
}

add_check() {
    CHECKS_NAME[CHECK_COUNT]=$1
    CHECKS_STATUS[CHECK_COUNT]=$2
    CHECKS_DETAIL[CHECK_COUNT]=$3
    CHECK_COUNT=$((CHECK_COUNT + 1))
}

pass_check() {
    add_check "$1" "PASS" "$2"
}

fail_check() {
    add_check "$1" "FAIL" "$2"
    add_error "$1: $2"
}

warn_check() {
    add_check "$1" "WARN" "$2"
    add_warning "$1: $2"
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

is_mac_hex() {
    case "$1" in
        ''|*[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ]
}

verify_cadence_meta_mac() {
    local dir=$1 base=$2 label=$3 enc=$4 kms_key=$5 kms_wrapped=$6 cmac=$7 meta_source=$8 meta_id=$9
    local meta="$dir/$base.meta" data="$dir/$base"
    local key_id wrapped tmpdir rc openssl_bin dek_file wrapped_file
    if [ ! -f "$HMAC_HELPER" ] || [ ! -r "$HMAC_HELPER" ]; then
        fail_check "$label-meta-mac" "shared HMAC helper is missing or unreadable: $HMAC_HELPER"
        return 1
    fi
    if ! command -v perl >/dev/null 2>&1; then
        fail_check "$label-meta-mac" "perl is required for HMAC-SHA256 authentication (Digest::SHA core module)"
        return 1
    fi
    if ! mac_key_resolve_verify "$meta_source" "$meta_id" \
        "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT"; then
        fail_check "$label-meta-mac" "$MAC_KEY_ERROR: $meta"
        return 1
    fi
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        if [ -z "$MAC_KEY_RESOLVED_PATH" ] || [ ! -f "$MAC_KEY_RESOLVED_PATH" ] || [ ! -r "$MAC_KEY_RESOLVED_PATH" ]; then
            fail_check "$label-meta-mac" "resolved independent MAC key material is missing or unreadable: $meta"
            return 1
        fi
        if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
            | perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" \
                --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
            fail_check "$label-meta-mac" "ciphertext MAC verification failed (wrong MAC key or tampered ciphertext/metadata): $data"
            return 1
        fi
        pass_check "$label-meta-mac" "ciphertext HMAC-SHA256 verified over ciphertext + authenticated metadata (independent MAC key id=$MAC_KEY_RESOLVED_ID)"
        return 0
    fi
    case "$enc" in
        openssl-aes-256-cbc)
            if [ -z "$PASSPHRASE_FILE" ]; then
                fail_check "$label-meta-mac" "encrypted backup metadata authentication requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE: $meta"
                return 1
            fi
            if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
                | perl "$HMAC_HELPER" --key-file "$PASSPHRASE_FILE" --key-mode passphrase \
                    --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
                fail_check "$label-meta-mac" "ciphertext MAC verification failed (wrong passphrase or tampered ciphertext/metadata): $data"
                return 1
            fi
            pass_check "$label-meta-mac" "ciphertext HMAC-SHA256 verified over ciphertext + authenticated metadata"
            ;;
        kms-envelope)
            if [ -z "$KMS_UNWRAP_COMMAND" ]; then
                fail_check "$label-meta-mac" "kms-envelope backup metadata authentication requires --kms-unwrap-command CMD or BACKUP_KMS_UNWRAP_COMMAND: $meta"
                return 1
            fi
            if [ -n "$OPENSSL_BIN" ]; then
                openssl_bin=$OPENSSL_BIN
            else
                openssl_bin=$(command -v openssl 2>/dev/null || true)
            fi
            if [ -z "$openssl_bin" ] || [ ! -x "$openssl_bin" ]; then
                fail_check "$label-meta-mac" "openssl is required to decode wrapped_dek for MAC verification: $meta"
                return 1
            fi
            key_id=$(sed -n 's/^kms_key_id=//p' "$meta" | head -n 1 | tr -d '\r')
            wrapped=$(sed -n 's/^wrapped_dek=//p' "$meta" | head -n 1 | tr -d '\r')
            if [ -z "$key_id" ] || [ -z "$wrapped" ]; then
                fail_check "$label-meta-mac" "kms-envelope metadata missing kms_key_id/wrapped_dek: $meta"
                return 1
            fi
            if [ -n "$KMS_KEY_ID" ] && [ "$KMS_KEY_ID" != "$key_id" ]; then
                fail_check "$label-meta-mac" "kms key id mismatch for MAC verification: supplied '$KMS_KEY_ID' metadata '$key_id': $meta"
                return 1
            fi
            tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-cadence-mac.XXXXXX") || {
                fail_check "$label-meta-mac" "cannot create private MAC verification directory"
                return 1
            }
            MAC_TMP_DIR=$tmpdir
            wrapped_file="$tmpdir/wrapped.bin"
            dek_file="$tmpdir/dek.bin"
            if ! printf '%s' "$wrapped" | "$openssl_bin" base64 -d -A > "$wrapped_file" 2>/dev/null; then
                rm -rf -- "$tmpdir"; MAC_TMP_DIR=""
                fail_check "$label-meta-mac" "failed to decode wrapped_dek for MAC verification: $meta"
                return 1
            fi
            : > "$dek_file" || { rm -rf -- "$tmpdir"; MAC_TMP_DIR=""; fail_check "$label-meta-mac" "cannot create private DEK verification file"; return 1; }
            chmod 600 "$dek_file" 2>/dev/null || true
            set +e
            ( ulimit -f 128 2>/dev/null || true; KMS_KEY_ID="$key_id" /bin/sh -c "$KMS_UNWRAP_COMMAND" ) \
                < "$wrapped_file" > "$dek_file" 2> "$tmpdir/unwrap.log"
            rc=$?
            set -e
            rm -f -- "$wrapped_file" "$tmpdir/unwrap.log"
            if [ "$rc" -ne 0 ] || [ "$(wc -c < "$dek_file" | tr -d ' ')" != 32 ]; then
                rm -rf -- "$tmpdir"; MAC_TMP_DIR=""
                fail_check "$label-meta-mac" "kms unwrap failed or returned wrong DEK size while verifying MAC: $meta"
                return 1
            fi
            if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
                | perl "$HMAC_HELPER" --key-file "$dek_file" --key-mode raw \
                    --data "$data" --context-file - --check "$cmac" >/dev/null 2>&1; then
                rm -rf -- "$tmpdir"; MAC_TMP_DIR=""
                fail_check "$label-meta-mac" "ciphertext MAC verification failed (wrong key or tampered ciphertext/metadata): $data"
                return 1
            fi
            rm -rf -- "$tmpdir"; MAC_TMP_DIR=""
            pass_check "$label-meta-mac" "ciphertext HMAC-SHA256 verified over ciphertext + authenticated metadata (kms-envelope)"
            ;;
        *)
            fail_check "$label-meta-mac" "unsupported encryption '$enc' for MAC verification: $data"
            return 1
            ;;
    esac
    return 0
}

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

file_uid() {
    local path=$1
    if stat -c '%u' "$path" >/dev/null 2>&1; then
        stat -c '%u' "$path"
    else
        stat -f '%u' "$path"
    fi
}

iso_from_ts() {
    local ts=$1
    printf '%s-%s-%sT%s:%s:%sZ' \
        "${ts:0:4}" "${ts:4:2}" "${ts:6:2}" \
        "${ts:9:2}" "${ts:11:2}" "${ts:13:2}"
}

epoch_from_iso() {
    local iso=$1 epoch=""
    if epoch=$(date -u -d "$iso" +%s 2>/dev/null); then
        printf '%s\n' "$epoch"
        return 0
    fi
    if epoch=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null); then
        printf '%s\n' "$epoch"
        return 0
    fi
    return 1
}

now_monotonic() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import time; print("%.3f" % time.time())'
        return 0
    fi
    local ns
    if ns=$(date +%s%N 2>/dev/null) && is_uint "$ns" && [ "${#ns}" -ge 16 ]; then
        awk -v n="$ns" 'BEGIN { printf "%.3f", n / 1000000000 }'
    else
        date +%s
    fi
}

elapsed_seconds() {
    awk -v s="$1" -v e="$2" 'BEGIN { d = e - s; if (d < 0) d = 0; printf "%.3f", d }'
}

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

md_escape() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/|/\\|/g'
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
    if [ -n "${MAC_TMP_DIR:-}" ] && [ -d "$MAC_TMP_DIR" ]; then
        rm -rf -- "$MAC_TMP_DIR"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        if [ "$WORK_DIR_EXPLICIT" -eq 0 ] && [ "$KEEP_WORK" -eq 0 ]; then
            rm -rf -- "$WORK_DIR"
        fi
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Resolve / validate directories and key ---------------------------------

if [ -n "$LOCAL_DIR" ]; then
    HAS_LOCAL=1
    if [ ! -e "$LOCAL_DIR" ]; then
        fail_check "local-dir-exists" "backup directory does not exist: $LOCAL_DIR"
    elif [ ! -d "$LOCAL_DIR" ]; then
        fail_check "local-dir-exists" "backup path is not a directory: $LOCAL_DIR"
    elif [ ! -r "$LOCAL_DIR" ]; then
        fail_check "local-dir-readable" "backup directory is not readable: $LOCAL_DIR"
    else
        LOCAL_EXISTS=1
        LOCAL_DIR_RESOLVED=$(cd "$LOCAL_DIR" && pwd -P) || fail_check "local-dir-resolve" "cannot resolve backup directory: $LOCAL_DIR"
    fi
fi
if [ -n "$OFFSITE_DIR" ]; then
    HAS_OFFSITE=1
    if [ ! -e "$OFFSITE_DIR" ]; then
        fail_check "offsite-dir-exists" "offsite directory does not exist: $OFFSITE_DIR"
    elif [ ! -d "$OFFSITE_DIR" ]; then
        fail_check "offsite-dir-exists" "offsite path is not a directory: $OFFSITE_DIR"
    elif [ ! -r "$OFFSITE_DIR" ]; then
        fail_check "offsite-dir-readable" "offsite directory is not readable: $OFFSITE_DIR"
    else
        OFFSITE_EXISTS=1
        OFFSITE_DIR_RESOLVED=$(cd "$OFFSITE_DIR" && pwd -P) || fail_check "offsite-dir-resolve" "cannot resolve offsite directory: $OFFSITE_DIR"
    fi
fi
if [ -n "$LOCAL_DIR_RESOLVED" ] && [ -n "$OFFSITE_DIR_RESOLVED" ] && [ "$LOCAL_DIR_RESOLVED" = "$OFFSITE_DIR_RESOLVED" ]; then
    fail_check "offsite-dir-distinct" "offsite directory must differ from local backup directory: $OFFSITE_DIR_RESOLVED"
    OFFSITE_MATCH_OK=0
fi

if [ -n "$PASSPHRASE_FILE" ]; then
    if [ ! -e "$PASSPHRASE_FILE" ]; then
        fail_check "passphrase-file" "passphrase file does not exist: $PASSPHRASE_FILE"
    elif [ -L "$PASSPHRASE_FILE" ] || [ ! -f "$PASSPHRASE_FILE" ]; then
        fail_check "passphrase-file" "passphrase file is not a regular file: $PASSPHRASE_FILE"
    elif [ ! -r "$PASSPHRASE_FILE" ]; then
        fail_check "passphrase-file" "passphrase file is not readable: $PASSPHRASE_FILE"
    else
        key_mode=$(file_mode "$PASSPHRASE_FILE")
        key_mode_num=$((8#$key_mode))
        if [ $((key_mode_num & 8#077)) -ne 0 ]; then
            fail_check "passphrase-file-perms" "passphrase file permissions are too open ($key_mode); expected no group/other access (0600/0400)"
        else
            pass_check "passphrase-file-perms" "passphrase file mode $key_mode and readable (value not logged)"
        fi
        if IFS= read -r PASS_SECRET < "$PASSPHRASE_FILE" || true; then
            :
        fi
        if [ -z "$PASS_SECRET" ]; then
            fail_check "passphrase-file-content" "passphrase file first line is empty: $PASSPHRASE_FILE"
        fi
    fi
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$VERIFY_ONLY" -eq 0 ]; then
    RESTORE_REQUESTED=1
fi

if [ "$RESTORE_REQUESTED" -eq 1 ] || { [ "$DRY_RUN" -eq 1 ] && [ "$VERIFY_ONLY" -eq 0 ]; }; then
    if [ ! -f "$RESTORE_SCRIPT" ] || [ ! -r "$RESTORE_SCRIPT" ]; then
        fail_check "restore-script" "restore drill script is missing or unreadable: $RESTORE_SCRIPT"
    fi
fi

# --- Directory scan / discovery helpers -------------------------------------

# Scan a directory for timestamped dump artifacts and sidecar counts. Sets
# SCAN_TOTAL/SCAN_COMPLETE/SCAN_INCOMPLETE/SCAN_ORPHANS/SCAN_PARTIALS.
scan_dir() {
    local dir=$1 label=$2
    local list path base found
    SCAN_TOTAL=0
    SCAN_COMPLETE=0
    SCAN_INCOMPLETE=0
    SCAN_ORPHANS=0
    SCAN_PARTIALS=0
    if [ ! -d "$dir" ]; then
        return 0
    fi
    list=$(find "$dir" -maxdepth 1 -type f \
        \( -name '*.dump' -o -name '*.dump.enc' \) \
        -print 2>/dev/null | LC_ALL=C sort) || {
        fail_check "$label-scan" "failed to enumerate backups in $dir"
        return 0
    }
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            .*) continue ;;
        esac
        if [[ ! "$base" =~ ^.+_[0-9]{8}T[0-9]{6}Z(_[0-9]+)?\.dump(\.enc)?$ ]]; then
            continue
        fi
        SCAN_TOTAL=$((SCAN_TOTAL + 1))
        if [ -f "$dir/$base.sha256" ] && [ ! -L "$dir/$base.sha256" ] && \
           [ -f "$dir/$base.meta" ] && [ ! -L "$dir/$base.meta" ]; then
            SCAN_COMPLETE=$((SCAN_COMPLETE + 1))
        else
            SCAN_INCOMPLETE=$((SCAN_INCOMPLETE + 1))
        fi
    done <<EOF
$list
EOF

    partials=$(find "$dir" -maxdepth 1 -type f -name '.*.partial.*' -print 2>/dev/null | wc -l | tr -d ' ')
    SCAN_PARTIALS=${partials:-0}

    # Orphan .sha256/.meta sidecars without a corresponding dump artifact.
    list=$(find "$dir" -maxdepth 1 -type f \
        \( -name '*.dump.sha256' -o -name '*.dump.meta' \
           -o -name '*.dump.enc.sha256' -o -name '*.dump.enc.meta' \) \
        -print 2>/dev/null | LC_ALL=C sort) || list=""
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            *.sha256) base=${base%.sha256} ;;
            *.meta) base=${base%.meta} ;;
        esac
        if [ ! -e "$dir/$base" ]; then
            SCAN_ORPHANS=$((SCAN_ORPHANS + 1))
        fi
    done <<EOF
$list
EOF
}

# Pick newest timestamped backup basename in a directory (empty if none).
# Ordering compares the UTC timestamp then the numeric collision suffix
# (_2 is newer than _1, which is newer than no suffix), independent of locale.
find_newest() {
    local dir=$1
    local list path base ts suf key best=""
    local candidates=""
    if [ ! -d "$dir" ]; then
        return 0
    fi
    list=$(find "$dir" -maxdepth 1 -type f \
        \( -name '*.dump' -o -name '*.dump.enc' \) \
        -print 2>/dev/null | LC_ALL=C sort) || list=""
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        base=$(basename "$path")
        case "$base" in
            .*) continue ;;
        esac
        if [[ ! "$base" =~ ^.+_([0-9]{8}T[0-9]{6}Z)(_([0-9]+))?\.dump(\.enc)?$ ]]; then
            continue
        fi
        ts=${BASH_REMATCH[1]}
        suf=${BASH_REMATCH[3]:-0}
        candidates="${candidates}${ts}|$(printf '%010d' "$suf")|${base}
"
    done <<EOF
$list
EOF
    if [ -n "$candidates" ]; then
        key=$(printf '%s' "$candidates" | LC_ALL=C sort | tail -n 1)
        best=${key#*|*|}
    fi
    printf '%s\n' "$best"
}

# Check file security (regular, non-symlink, readable, mode/ownership). Adds
# a FAIL check and returns 1 on violation. strict_mode=1 forbids any group/other
# permission bits; strict_mode=0 forbids group/other write bits (read allowed).
check_file_security() {
    local path=$1 check_name=$2 strict_mode=$3
    local dir mode mode_num uid dir_uid euid
    if [ -L "$path" ]; then
        fail_check "$check_name" "refusing symlink: $path"
        PERMISSIONS_OK=0
        return 1
    fi
    if [ ! -e "$path" ]; then
        fail_check "$check_name" "missing: $path"
        return 1
    fi
    if [ ! -f "$path" ]; then
        fail_check "$check_name" "not a regular file: $path"
        PERMISSIONS_OK=0
        return 1
    fi
    if [ ! -r "$path" ]; then
        fail_check "$check_name" "not readable: $path"
        PERMISSIONS_OK=0
        return 1
    fi
    dir=$(dirname "$path")
    mode=$(file_mode "$path")
    case "$mode" in
        ''|*[!0-7]*) fail_check "$check_name" "cannot parse mode '$mode' for $path"; PERMISSIONS_OK=0; return 1 ;;
    esac
    mode_num=$((8#$mode))
    if [ "$strict_mode" -eq 1 ]; then
        if [ $((mode_num & 8#077)) -ne 0 ] && [ "$mode" != "444" ] && [ "$mode" != "0444" ]; then
            fail_check "$check_name" "insecure permissions $mode for $path (expected no group/other access; mode 0600/0400/0444)"
            PERMISSIONS_OK=0
            return 1
        fi
    else
        if [ $((mode_num & 8#022)) -ne 0 ]; then
            fail_check "$check_name" "insecure permissions $mode for $path (group/other writable)"
            PERMISSIONS_OK=0
            return 1
        fi
    fi
    uid=$(file_uid "$path")
    dir_uid=$(file_uid "$dir")
    euid=$(id -u)
    if [ "$uid" != "$euid" ] && [ "$uid" != "$dir_uid" ]; then
        fail_check "$check_name" "unexpected owner uid $uid for $path (expected current uid $euid or directory owner $dir_uid)"
        OWNERSHIP_OK=0
        return 1
    fi
    return 0
}

# Verify dump checksum sidecar format (single line, "<64hex>  <basename>"),
# security, and value. Sets SIDECAR_SHA.
verify_sidecar() {
    local dir=$1 base=$2 label=$3
    local path="$dir/$base.sha256"
    local count line actual
    SIDECAR_SHA=""
    if [ -L "$path" ]; then
        fail_check "$label-sidecar" "checksum sidecar is a symlink: $path"
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    if [ ! -e "$path" ]; then
        fail_check "$label-sidecar" "missing checksum sidecar: $path"
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    if ! check_file_security "$path" "$label-sidecar-perms" 1; then
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    count=$(awk 'NF { n++ } END { print n + 0 }' "$path")
    line=$(awk 'NR == 1 { print; exit }' "$path")
    if [ "$count" -ne 1 ]; then
        fail_check "$label-sidecar-format" "checksum sidecar must contain exactly one non-empty line: $path"
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    if [[ ! "$line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
        fail_check "$label-sidecar-format" "checksum sidecar format must be '<64 hex>  <basename>': $path"
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    SIDECAR_SHA=${BASH_REMATCH[1]}
    actual=${BASH_REMATCH[2]}
    if [ "$actual" != "$base" ]; then
        fail_check "$label-sidecar-format" "checksum sidecar names '$actual', expected '$base': $path"
        CHECKSUM_OK=0
        CHECKSUM_FORMAT_OK=0
        return 1
    fi
    pass_check "$label-sidecar-format" "checksum sidecar format OK ($base)"
    return 0
}

# Parse metadata and verify required fields. Sets META_* globals.
verify_meta() {
    local dir=$1 base=$2 label=$3 expected_sha=$4 expected_bytes=$5
    local path="$dir/$base.meta"
    local fmt file bytes sha enc cipher kdf kdf_iter kdf_digest created db meta_set_ok sha_lc
    local kms_scheme kms_key kms_wrapped
    local mac_alg mac_alg_count cmac cmac_count
    local mac_key_source mac_key_id mac_source_count mac_id_count
    meta_set_ok=1
    META_SET_OK=1
    META_ENCRYPTION=""
    META_CREATED_AT=""
    META_DATABASE=""
    META_MAC_KEY_SOURCE="none"
    META_MAC_KEY_ID="none"
    if [ -L "$path" ]; then
        fail_check "$label-meta" "metadata file is a symlink: $path"
        META_OK=0
        META_SET_OK=0
        return 1
    fi
    if [ ! -e "$path" ]; then
        fail_check "$label-meta" "missing metadata sidecar: $path"
        META_OK=0
        META_SET_OK=0
        return 1
    fi
    if ! check_file_security "$path" "$label-meta-perms" 1; then
        meta_set_ok=0
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        META_OK=0
        META_SET_OK=0
        return 1
    fi
    if [ ! -s "$path" ]; then
        fail_check "$label-meta" "metadata sidecar is empty: $path"
        META_OK=0
        META_SET_OK=0
        return 1
    fi
    fmt=$(sed -n 's/^format=//p' "$path" | head -n 1 | tr -d '\r')
    file=$(sed -n 's/^backup_file=//p' "$path" | head -n 1 | tr -d '\r')
    bytes=$(sed -n 's/^dump_bytes=//p' "$path" | head -n 1 | tr -d '\r')
    sha=$(sed -n 's/^sha256=//p' "$path" | head -n 1 | tr -d '\r')
    enc=$(sed -n 's/^encryption=//p' "$path" | head -n 1 | tr -d '\r')
    cipher=$(sed -n 's/^cipher=//p' "$path" | head -n 1 | tr -d '\r')
    kdf=$(sed -n 's/^kdf=//p' "$path" | head -n 1 | tr -d '\r')
    kdf_iter=$(sed -n 's/^kdf_iter=//p' "$path" | head -n 1 | tr -d '\r')
    kdf_digest=$(sed -n 's/^kdf_digest=//p' "$path" | head -n 1 | tr -d '\r')
    created=$(sed -n 's/^created_at_utc=//p' "$path" | head -n 1 | tr -d '\r')
    db=$(sed -n 's/^database=//p' "$path" | head -n 1 | tr -d '\r')
    kms_scheme=$(sed -n 's/^kms_wrap_scheme=//p' "$path" | head -n 1 | tr -d '\r')
    kms_key=$(sed -n 's/^kms_key_id=//p' "$path" | head -n 1 | tr -d '\r')
    kms_wrapped=$(sed -n 's/^wrapped_dek=//p' "$path" | head -n 1 | tr -d '\r')
    mac_alg=$(sed -n 's/^mac_alg=//p' "$path" | head -n 1 | tr -d '\r')
    cmac=$(sed -n 's/^ciphertext_mac=//p' "$path" | head -n 1 | tr -d '\r')
    mac_alg_count=$(grep -c '^mac_alg=' "$path" || true)
    cmac_count=$(grep -c '^ciphertext_mac=' "$path" || true)
    mac_key_source=$(sed -n 's/^mac_key_source=//p' "$path" | head -n 1 | tr -d '\r')
    mac_key_id=$(sed -n 's/^mac_key_id=//p' "$path" | head -n 1 | tr -d '\r')
    mac_source_count=$(grep -c '^mac_key_source=' "$path" || true)
    mac_id_count=$(grep -c '^mac_key_id=' "$path" || true)
    META_ENCRYPTION=$enc
    META_CREATED_AT=$created
    META_DATABASE=$db

    if [ "$fmt" != "pgrust-backup-metadata-v1" ]; then
        fail_check "$label-meta-format" "unsupported or missing metadata format '$fmt' (expected pgrust-backup-metadata-v1): $path"
        meta_set_ok=0
    fi
    if [ "$file" != "$base" ]; then
        fail_check "$label-meta-file" "metadata backup_file '$file' does not match '$base': $path"
        meta_set_ok=0
    fi
    if ! is_uint "$bytes"; then
        fail_check "$label-meta-bytes" "metadata dump_bytes is missing/invalid ('$bytes'): $path"
        meta_set_ok=0
    elif [ "$bytes" != "$expected_bytes" ]; then
        fail_check "$label-meta-bytes" "metadata dump_bytes=$bytes does not match actual $expected_bytes bytes: $path"
        meta_set_ok=0
    fi
    case "$sha" in
        ''|*[!0-9a-fA-F]*)
            fail_check "$label-meta-sha256" "metadata sha256 is missing/invalid: $path"
            meta_set_ok=0
            ;;
        *)
            if [ "${#sha}" -ne 64 ]; then
                fail_check "$label-meta-sha256" "metadata sha256 must be 64 hex characters: $path"
                meta_set_ok=0
            else
                sha_lc=$(printf '%s' "$sha" | tr 'A-F' 'a-f')
                if [ "$sha_lc" != "$expected_sha" ]; then
                    fail_check "$label-meta-sha256" "metadata sha256 does not match actual dump SHA-256: $path"
                    meta_set_ok=0
                fi
            fi
            ;;
    esac
    if [ -z "$created" ]; then
        fail_check "$label-meta-created" "metadata created_at_utc is missing: $path"
        meta_set_ok=0
    fi
    case "$base" in
        *.dump.enc)
            case "$enc" in
                openssl-aes-256-cbc)
                    ;;
                kms-envelope)
                    if [ "$kms_scheme" != "operator-command-v1" ]; then
                        fail_check "$label-meta-kms-scheme" "kms-envelope metadata has kms_wrap_scheme='$kms_scheme' (expected operator-command-v1): $path"
                        meta_set_ok=0
                    fi
                    case "$kms_key" in
                        ''|*[!A-Za-z0-9._:@-]*)
                            fail_check "$label-meta-kms-key" "kms-envelope metadata has missing/invalid kms_key_id: $path"
                            meta_set_ok=0
                            ;;
                    esac
                    case "$kms_wrapped" in
                        ''|*[!A-Za-z0-9+/=]*)
                            fail_check "$label-meta-kms-wrapped" "kms-envelope metadata has missing/invalid wrapped_dek: $path"
                            meta_set_ok=0
                            ;;
                    esac
                    ;;
                *)
                    fail_check "$label-meta-encryption" "encrypted dump metadata has encryption='$enc' (expected openssl-aes-256-cbc or kms-envelope): $path"
                    meta_set_ok=0
                    ;;
            esac
            if [ "$cipher" != "aes-256-cbc" ]; then
                fail_check "$label-meta-cipher" "encrypted dump metadata has cipher='$cipher' (expected aes-256-cbc): $path"
                meta_set_ok=0
            fi
            if [ "$kdf" != "pbkdf2" ]; then
                fail_check "$label-meta-kdf" "encrypted dump metadata has kdf='$kdf' (expected pbkdf2): $path"
                meta_set_ok=0
            fi
            if [ "$kdf_iter" != "200000" ]; then
                fail_check "$label-meta-kdf-iter" "encrypted dump metadata has kdf_iter='$kdf_iter' (expected 200000): $path"
                meta_set_ok=0
            fi
            if [ "$kdf_digest" != "sha256" ]; then
                fail_check "$label-meta-kdf-digest" "encrypted dump metadata has kdf_digest='$kdf_digest' (expected sha256): $path"
                meta_set_ok=0
            fi
            if [ "$mac_source_count" -eq 0 ] && [ "$mac_id_count" -eq 0 ]; then
                mac_key_source=derived
                mac_key_id=none
            elif [ "$mac_source_count" -eq 1 ] && [ "$mac_id_count" -eq 1 ]; then
                :
            else
                fail_check "$label-meta-mac-key" "encrypted dump metadata must contain mac_key_source and mac_key_id together or neither (source=$mac_source_count id=$mac_id_count): $path"
                meta_set_ok=0
                mac_key_source=""
                mac_key_id=""
            fi
            if [ -n "$mac_key_source" ]; then
                if ! mac_key_validate_meta "$mac_key_source" "$mac_key_id"; then
                    fail_check "$label-meta-mac-key" "encrypted dump metadata has invalid MAC key fields: $MAC_KEY_ERROR: $path"
                    meta_set_ok=0
                else
                    mac_key_source=$MAC_KEY_META_SOURCE
                    mac_key_id=$MAC_KEY_META_ID
                    META_MAC_KEY_SOURCE=$mac_key_source
                    META_MAC_KEY_ID=$mac_key_id
                fi
            fi
            if [ "$mac_alg_count" -ne 1 ] || [ "$cmac_count" -ne 1 ]; then
                fail_check "$label-meta-mac" "encrypted dump metadata must contain exactly one mac_alg and ciphertext_mac line: $path"
                meta_set_ok=0
            elif [ "$mac_alg" != "$MAC_ALG" ]; then
                fail_check "$label-meta-mac" "encrypted dump metadata has unsupported mac_alg='$mac_alg' (expected $MAC_ALG): $path"
                meta_set_ok=0
            elif ! is_mac_hex "$cmac"; then
                fail_check "$label-meta-mac" "encrypted dump metadata has missing/invalid ciphertext_mac (expected 64 hex): $path"
                meta_set_ok=0
            else
                cmac=$(printf '%s' "$cmac" | tr 'A-F' 'a-f')
                if [ "$meta_set_ok" -eq 1 ]; then
                    if ! verify_cadence_meta_mac "$dir" "$base" "$label" "$enc" "$kms_key" "$kms_wrapped" "$cmac" "$mac_key_source" "$mac_key_id"; then
                        meta_set_ok=0
                    fi
                fi
            fi
            ;;
        *.dump)
            if [ -n "$enc" ] && [ "$enc" != "none" ]; then
                fail_check "$label-meta-encryption" "plaintext dump metadata declares encryption='$enc': $path"
                meta_set_ok=0
            fi
            if [ -n "$mac_alg" ] || [ -n "$cmac" ]; then
                fail_check "$label-meta-mac" "plaintext dump metadata unexpectedly declares MAC fields: $path"
                meta_set_ok=0
            fi
            if [ "$mac_source_count" -ne 0 ] || [ "$mac_id_count" -ne 0 ]; then
                fail_check "$label-meta-mac-key" "plaintext dump metadata unexpectedly declares mac_key_source/mac_key_id fields: $path"
                meta_set_ok=0
            fi
            ;;
    esac
    if [ -n "$PASS_SECRET" ] && grep -Fq -- "$PASS_SECRET" "$path" 2>/dev/null; then
        fail_check "$label-meta-secret-leak" "passphrase value leaked into backup metadata: $path"
        meta_set_ok=0
    fi
    if [ "$meta_set_ok" -eq 1 ]; then
        META_SET_OK=1
        pass_check "$label-meta" "metadata format, backup_file, sha256, bytes and encryption fields OK"
    else
        META_SET_OK=0
        META_OK=0
        META_CREATED_AT=""
        META_DATABASE=""
    fi
    return 0
}

# Verify one backup set. Sets SET_OK and SET_* details; adds checks/errors.
verify_backup_set() {
    local dir=$1 base=$2 label=$3
    local dump="$dir/$base"
    local actual_sha actual_bytes expected_sha expected_bytes
    SET_OK=1
    SET_SHA256=""
    SET_BYTES=""
    SET_ENCRYPTION="none"
    SET_ENCRYPTED=0
    SET_MAC_KEY_SOURCE="none"
    SET_MAC_KEY_ID="none"
    SET_CREATED_AT=""
    SET_DATABASE=""
    case "$base" in
        *.dump.enc) SET_ENCRYPTED=1; SET_ENCRYPTION="openssl-aes-256-cbc" ;;
        *.dump) SET_ENCRYPTED=0; SET_ENCRYPTION="none" ;;
        *) fail_check "$label-dump" "unrecognized backup file suffix: $base"; SET_OK=0; return 1 ;;
    esac
    if [ -L "$dump" ]; then
        fail_check "$label-dump" "backup dump is a symlink: $dump"
        PERMISSIONS_OK=0
        SET_OK=0
        return 1
    fi
    if [ ! -e "$dump" ]; then
        fail_check "$label-dump" "backup dump is missing: $dump"
        SET_OK=0
        return 1
    fi
    if ! check_file_security "$dump" "$label-dump-perms" 1; then
        SET_OK=0
    fi
    if [ ! -s "$dump" ]; then
        fail_check "$label-dump" "backup dump is empty: $dump"
        SET_OK=0
        return 1
    fi

    if ! actual_sha=$(sha256_file "$dump"); then
        fail_check "$label-sha256" "neither sha256sum nor shasum is available"
        SET_OK=0
        return 1
    fi
    actual_sha=$(printf '%s' "$actual_sha" | tr 'A-F' 'a-f')
    actual_bytes=$(wc -c < "$dump" | tr -d ' ')
    SET_SHA256=$actual_sha
    SET_BYTES=$actual_bytes

    expected_sha=""
    expected_bytes=$actual_bytes
    if verify_sidecar "$dir" "$base" "$label"; then
        expected_sha=$(printf '%s' "$SIDECAR_SHA" | tr 'A-F' 'a-f')
        if [ "$expected_sha" != "$actual_sha" ]; then
            fail_check "$label-checksum" "dump checksum mismatch (SHA-256): sidecar=$expected_sha actual=$actual_sha"
            CHECKSUM_OK=0
            SET_OK=0
        else
            pass_check "$label-checksum" "dump SHA-256 matches sidecar ($actual_sha)"
        fi
    else
        SET_OK=0
    fi
    verify_meta "$dir" "$base" "$label" "$actual_sha" "$actual_bytes" || true
    if [ "$META_SET_OK" -ne 1 ]; then
        SET_OK=0
    else
        SET_CREATED_AT=$META_CREATED_AT
        SET_DATABASE=$META_DATABASE
        SET_MAC_KEY_SOURCE=$META_MAC_KEY_SOURCE
        SET_MAC_KEY_ID=$META_MAC_KEY_ID
    fi
    if [ -n "$META_ENCRYPTION" ] && [ "$META_ENCRYPTION" != "none" ]; then
        SET_ENCRYPTED=1
        SET_ENCRYPTION=$META_ENCRYPTION
    fi
    return 0
}

# --- Scan/discover backup sets ----------------------------------------------

if [ "$LOCAL_EXISTS" -eq 1 ]; then
    scan_dir "$LOCAL_DIR_RESOLVED" local
    LOCAL_TOTAL=$SCAN_TOTAL
    LOCAL_COMPLETE=$SCAN_COMPLETE
    LOCAL_INCOMPLETE=$SCAN_INCOMPLETE
    LOCAL_ORPHANS=$SCAN_ORPHANS
    LOCAL_PARTIALS=$SCAN_PARTIALS
    LOCAL_NEWEST=$(find_newest "$LOCAL_DIR_RESOLVED")
    if [ -z "$LOCAL_NEWEST" ]; then
        fail_check "local-backup-present" "no timestamped backup sets found in local directory: $LOCAL_DIR_RESOLVED"
    fi
fi
if [ "$OFFSITE_EXISTS" -eq 1 ]; then
    scan_dir "$OFFSITE_DIR_RESOLVED" offsite
    OFF_TOTAL=$SCAN_TOTAL
    OFF_COMPLETE=$SCAN_COMPLETE
    OFF_INCOMPLETE=$SCAN_INCOMPLETE
    OFF_ORPHANS=$SCAN_ORPHANS
    OFF_PARTIALS=$SCAN_PARTIALS
    OFFSITE_NEWEST=$(find_newest "$OFFSITE_DIR_RESOLVED")
    if [ -z "$OFFSITE_NEWEST" ]; then
        fail_check "offsite-backup-present" "no timestamped backup sets found in offsite directory: $OFFSITE_DIR_RESOLVED"
    fi
fi

if [ -n "$LOCAL_NEWEST" ]; then
    PRIMARY_BASE=$LOCAL_NEWEST
    PRIMARY_PATH="$LOCAL_DIR_RESOLVED/$PRIMARY_BASE"
elif [ -n "$OFFSITE_NEWEST" ]; then
    PRIMARY_BASE=$OFFSITE_NEWEST
    PRIMARY_PATH="$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE"
fi

# --- Verify selected backup set(s) ------------------------------------------

if [ -n "$PRIMARY_BASE" ]; then
    if [ "$HAS_LOCAL" -eq 1 ] && [ -n "$LOCAL_NEWEST" ]; then
        verify_backup_set "$LOCAL_DIR_RESOLVED" "$PRIMARY_BASE" "local" || true
        if [ "$SET_OK" -eq 1 ]; then
            LOCAL_OK=1
        fi
        LOCAL_VERIFIED=$LOCAL_OK
        if [ -n "$SET_SHA256" ]; then
            PRIMARY_SHA256=$SET_SHA256
        fi
        if [ -n "$SET_BYTES" ]; then
            PRIMARY_BYTES=$SET_BYTES
        fi
        if [ -n "$SET_CREATED_AT" ]; then
            PRIMARY_CREATED_AT=$SET_CREATED_AT
        fi
        if [ -n "$SET_DATABASE" ]; then
            PRIMARY_DATABASE=$SET_DATABASE
        fi
        PRIMARY_ENCRYPTION=$SET_ENCRYPTION
        PRIMARY_ENCRYPTED=$SET_ENCRYPTED
        PRIMARY_MAC_KEY_SOURCE=$SET_MAC_KEY_SOURCE
        PRIMARY_MAC_KEY_ID=$SET_MAC_KEY_ID
        PRIMARY_PATH="$LOCAL_DIR_RESOLVED/$PRIMARY_BASE"
    fi

    if [ "$HAS_OFFSITE" -eq 1 ] && [ "$OFFSITE_EXISTS" -eq 1 ]; then
        if [ "$HAS_LOCAL" -eq 1 ] && [ "$LOCAL_EXISTS" -eq 1 ] && [ -n "$LOCAL_NEWEST" ] && [ -n "$OFFSITE_NEWEST" ] && [ "$LOCAL_NEWEST" != "$OFFSITE_NEWEST" ]; then
            fail_check "offsite-newest-matches-local" "offsite newest '$OFFSITE_NEWEST' does not match local newest '$LOCAL_NEWEST'"
            OFFSITE_MATCH_OK=0
        fi
        if [ ! -e "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE" ]; then
            fail_check "offsite-copy-present" "offsite copy is missing for newest backup '$PRIMARY_BASE': $OFFSITE_DIR_RESOLVED/$PRIMARY_BASE"
            OFFSITE_MATCH_OK=0
        else
            verify_backup_set "$OFFSITE_DIR_RESOLVED" "$PRIMARY_BASE" "offsite" || true
            if [ "$SET_OK" -eq 1 ]; then
                OFFSITE_OK=1
            fi
            OFFSITE_VERIFIED=$OFFSITE_OK
            if [ "$HAS_LOCAL" -eq 0 ]; then
                if [ -n "$SET_SHA256" ]; then
                    PRIMARY_SHA256=$SET_SHA256
                fi
                if [ -n "$SET_BYTES" ]; then
                    PRIMARY_BYTES=$SET_BYTES
                fi
                if [ -n "$SET_CREATED_AT" ]; then
                    PRIMARY_CREATED_AT=$SET_CREATED_AT
                fi
                if [ -n "$SET_DATABASE" ]; then
                    PRIMARY_DATABASE=$SET_DATABASE
                fi
                PRIMARY_ENCRYPTION=$SET_ENCRYPTION
                PRIMARY_ENCRYPTED=$SET_ENCRYPTED
                PRIMARY_MAC_KEY_SOURCE=$SET_MAC_KEY_SOURCE
                PRIMARY_MAC_KEY_ID=$SET_MAC_KEY_ID
                PRIMARY_PATH="$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE"
            fi
            # Compare offsite bytes/sidecars with local copy and primary hash.
            if [ -n "$PRIMARY_SHA256" ] && [ "$SET_SHA256" != "$PRIMARY_SHA256" ]; then
                fail_check "offsite-sha256-equals-local" "offsite dump SHA-256 ($SET_SHA256) differs from local ($PRIMARY_SHA256)"
                OFFSITE_MATCH_OK=0
            elif [ -n "$PRIMARY_SHA256" ] && [ "$SET_SHA256" = "$PRIMARY_SHA256" ]; then
                pass_check "offsite-sha256-equals-local" "offsite dump SHA-256 equals primary/local ($SET_SHA256)"
            fi
            if [ "$HAS_LOCAL" -eq 1 ] && [ "$LOCAL_EXISTS" -eq 1 ] && \
               [ -f "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE" ] && [ -f "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE" ]; then
                if ! cmp -s "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE" "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE"; then
                    fail_check "offsite-bytes-equal-local" "offsite dump bytes differ from local copy: $PRIMARY_BASE"
                    OFFSITE_MATCH_OK=0
                fi
                if [ -f "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE.sha256" ] && [ -f "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.sha256" ] && \
                   ! cmp -s "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE.sha256" "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.sha256"; then
                    fail_check "offsite-sha256-sidecar-equal-local" "offsite .sha256 sidecar differs from local sidecar: $PRIMARY_BASE"
                    OFFSITE_MATCH_OK=0
                fi
                if [ -f "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE.meta" ] && [ -f "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.meta" ] && \
                   ! cmp -s "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE.meta" "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.meta"; then
                    fail_check "offsite-meta-equal-local" "offsite .meta sidecar differs from local sidecar: $PRIMARY_BASE"
                    OFFSITE_MATCH_OK=0
                fi
            fi
            # Manifest status=verified when present.
            manifest="$OFFSITE_DIR_RESOLVED/offsite-manifest.tsv"
            if [ -e "$manifest" ] || [ -L "$manifest" ]; then
                MANIFEST_PRESENT=1
                if [ -L "$manifest" ] || [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
                    fail_check "offsite-manifest-readable" "offsite manifest is not a regular readable file: $manifest"
                    MANIFEST_OK=0
                    MANIFEST_STATUS="invalid"
                else
                    if ! check_file_security "$manifest" "offsite-manifest-perms" 0; then
                        MANIFEST_OK=0
                    fi
                    found=0
                    last_status=""
                    last_sha=""
                    last_enc=""
                    while IFS=$'\t' read -r m_ts m_base m_sha m_bytes m_enc m_status m_src; do
                        case "$m_ts" in
                            ''|'#'*) continue ;;
                        esac
                        : "$m_bytes" "$m_src"
                        if [ "$m_base" = "$PRIMARY_BASE" ]; then
                            found=1
                            last_status=$m_status
                            last_sha=$m_sha
                            last_enc=$m_enc
                        fi
                    done < "$manifest"
                    if [ "$found" -ne 1 ]; then
                        fail_check "offsite-manifest-row" "offsite manifest has no row for '$PRIMARY_BASE'"
                        MANIFEST_OK=0
                        MANIFEST_STATUS="missing"
                    elif [ "$last_status" != "verified" ]; then
                        fail_check "offsite-manifest-status" "offsite manifest status for '$PRIMARY_BASE' is '$last_status' (expected verified)"
                        MANIFEST_OK=0
                        MANIFEST_STATUS="unverified"
                    elif [ -n "$PRIMARY_SHA256" ] && [ "$last_sha" != "$PRIMARY_SHA256" ]; then
                        fail_check "offsite-manifest-sha256" "offsite manifest sha256 for '$PRIMARY_BASE' does not match dump SHA-256"
                        MANIFEST_OK=0
                        MANIFEST_STATUS="sha256-mismatch"
                    elif [ -n "$PRIMARY_ENCRYPTION" ] && [ "$last_enc" != "$PRIMARY_ENCRYPTION" ]; then
                        fail_check "offsite-manifest-encryption" "offsite manifest encryption '$last_enc' for '$PRIMARY_BASE' does not match '$PRIMARY_ENCRYPTION'"
                        MANIFEST_OK=0
                        MANIFEST_STATUS="encryption-mismatch"
                    else
                        pass_check "offsite-manifest" "offsite manifest records status=verified and matching sha256/encryption for $PRIMARY_BASE"
                        MANIFEST_STATUS="verified"
                    fi
                fi
            else
                MANIFEST_PRESENT=0
                MANIFEST_STATUS="absent"
                warn_check "offsite-manifest-absent" "offsite-manifest.tsv not present in offsite directory (manifest verification skipped)"
            fi
            if [ -n "$PASS_SECRET" ] && [ -f "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.meta" ] && \
               grep -Fq -- "$PASS_SECRET" "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.meta" 2>/dev/null; then
                fail_check "offsite-meta-secret-leak" "passphrase value leaked into offsite metadata: $OFFSITE_DIR_RESOLVED/$PRIMARY_BASE.meta"
                META_OK=0
                OFFSITE_OK=0
                OFFSITE_VERIFIED=0
            fi
        fi
    fi
fi

# Plaintext/encryption policy and partial/orphan/incomplete warnings.
if [ "$REQUIRE_ENCRYPTION" -eq 1 ]; then
    plaintext_hits=0
    if [ "$HAS_LOCAL" -eq 1 ] && [ "$LOCAL_EXISTS" -eq 1 ]; then
        plist=$(find "$LOCAL_DIR_RESOLVED" -maxdepth 1 -type f -name '*.dump' -print 2>/dev/null | LC_ALL=C sort) || plist=""
        while IFS= read -r pfile; do
            [ -n "$pfile" ] || continue
            pbase=$(basename "$pfile")
            case "$pbase" in .*) continue ;; esac
            plaintext_hits=$((plaintext_hits + 1))
            fail_check "local-encryption-policy" "plaintext backup present while encryption is required: $pbase"
        done <<EOF
$plist
EOF
    fi
    if [ "$HAS_OFFSITE" -eq 1 ] && [ "$OFFSITE_EXISTS" -eq 1 ]; then
        plist=$(find "$OFFSITE_DIR_RESOLVED" -maxdepth 1 -type f -name '*.dump' -print 2>/dev/null | LC_ALL=C sort) || plist=""
        while IFS= read -r pfile; do
            [ -n "$pfile" ] || continue
            pbase=$(basename "$pfile")
            case "$pbase" in .*) continue ;; esac
            plaintext_hits=$((plaintext_hits + 1))
            fail_check "offsite-encryption-policy" "plaintext backup present while encryption is required: $pbase"
        done <<EOF
$plist
EOF
    fi
    if [ "$plaintext_hits" -gt 0 ]; then
        PLAINTEXT_PRESENT=1
    fi
    if [ -n "$PRIMARY_BASE" ] && [ "$PRIMARY_ENCRYPTED" -eq 0 ]; then
        if [ "$plaintext_hits" -eq 0 ]; then
            fail_check "encryption-policy" "newest backup is plaintext while encryption is required: $PRIMARY_BASE"
        fi
        PLAINTEXT_PRESENT=1
    elif [ -n "$PRIMARY_BASE" ] && [ "$PRIMARY_ENCRYPTED" -eq 1 ] && [ "$plaintext_hits" -eq 0 ]; then
        pass_check "encryption-policy" "encryption required and newest backup/artifacts are encrypted ($PRIMARY_ENCRYPTION)"
    fi
else
    if [ -n "$PRIMARY_BASE" ] && [ "$PRIMARY_ENCRYPTED" -eq 0 ]; then
        warn_check "encryption-policy" "newest backup is plaintext (pass --require-encryption to enforce encryption)"
    fi
fi

# Retention checks (complete sets for minimum, all timestamped sets for max).
if [ "$LOCAL_EXISTS" -eq 1 ]; then
    if [ "$LOCAL_COMPLETE" -lt "$MIN_KEEP" ]; then
        fail_check "local-retention-min" "local retention violation: $LOCAL_COMPLETE complete set(s) < min_keep=$MIN_KEEP in $LOCAL_DIR_RESOLVED"
        RETENTION_OK=0
    fi
    if [ -n "$MAX_KEEP" ] && [ "$LOCAL_TOTAL" -gt "$MAX_KEEP" ]; then
        fail_check "local-retention-max" "local retention violation: $LOCAL_TOTAL set(s) > max_keep=$MAX_KEEP in $LOCAL_DIR_RESOLVED"
        RETENTION_OK=0
    fi
    if [ "$LOCAL_INCOMPLETE" -gt 0 ]; then
        warn_check "local-incomplete-sets" "$LOCAL_INCOMPLETE incomplete backup set(s) (missing sidecars) in $LOCAL_DIR_RESOLVED (ignored for discovery except newest)"
    fi
    if [ "$LOCAL_PARTIALS" -gt 0 ]; then
        warn_check "local-partial-files" "$LOCAL_PARTIALS partial staging file(s) present in $LOCAL_DIR_RESOLVED"
    fi
    if [ "$LOCAL_ORPHANS" -gt 0 ]; then
        warn_check "local-orphan-sidecars" "$LOCAL_ORPHANS orphan sidecar(s) without dump in $LOCAL_DIR_RESOLVED"
    fi
    if [ "$LOCAL_COMPLETE" -ge "$MIN_KEEP" ] && { [ -z "$MAX_KEEP" ] || [ "$LOCAL_TOTAL" -le "$MAX_KEEP" ]; }; then
        pass_check "local-retention" "local complete_sets=$LOCAL_COMPLETE total_sets=$LOCAL_TOTAL min_keep=$MIN_KEEP max_keep=${MAX_KEEP:-none}"
    fi
fi
if [ "$OFFSITE_EXISTS" -eq 1 ]; then
    if [ "$OFF_COMPLETE" -lt "$MIN_KEEP" ]; then
        fail_check "offsite-retention-min" "offsite retention violation: $OFF_COMPLETE complete set(s) < min_keep=$MIN_KEEP in $OFFSITE_DIR_RESOLVED"
        RETENTION_OK=0
    fi
    if [ -n "$MAX_KEEP" ] && [ "$OFF_TOTAL" -gt "$MAX_KEEP" ]; then
        fail_check "offsite-retention-max" "offsite retention violation: $OFF_TOTAL set(s) > max_keep=$MAX_KEEP in $OFFSITE_DIR_RESOLVED"
        RETENTION_OK=0
    fi
    if [ "$OFF_INCOMPLETE" -gt 0 ]; then
        warn_check "offsite-incomplete-sets" "$OFF_INCOMPLETE incomplete backup set(s) (missing sidecars) in $OFFSITE_DIR_RESOLVED (ignored for discovery except newest)"
    fi
    if [ "$OFF_PARTIALS" -gt 0 ]; then
        warn_check "offsite-partial-files" "$OFF_PARTIALS partial staging file(s) present in $OFFSITE_DIR_RESOLVED"
    fi
    if [ "$OFF_ORPHANS" -gt 0 ]; then
        warn_check "offsite-orphan-sidecars" "$OFF_ORPHANS orphan sidecar(s) without dump in $OFFSITE_DIR_RESOLVED"
    fi
    if [ "$OFF_COMPLETE" -ge "$MIN_KEEP" ] && { [ -z "$MAX_KEEP" ] || [ "$OFF_TOTAL" -le "$MAX_KEEP" ]; }; then
        pass_check "offsite-retention" "offsite complete_sets=$OFF_COMPLETE total_sets=$OFF_TOTAL min_keep=$MIN_KEEP max_keep=${MAX_KEEP:-none}"
    fi
fi

# Age / RPO check on the newest selected backup timestamp.
if [ -n "$PRIMARY_BASE" ]; then
    if [[ "$PRIMARY_BASE" =~ _([0-9]{8}T[0-9]{6}Z)(_[0-9]+)?\.dump(\.enc)?$ ]]; then
        PRIMARY_TS=${BASH_REMATCH[1]}
        PRIMARY_TS_ISO=$(iso_from_ts "$PRIMARY_TS")
        if CREATED_EPOCH=$(epoch_from_iso "$PRIMARY_TS_ISO"); then
            if [ -n "$NOW_EPOCH_OVERRIDE" ]; then
                NOW_EPOCH=$NOW_EPOCH_OVERRIDE
            else
                NOW_EPOCH=$(date -u +%s)
            fi
            AGE_SECONDS=$((NOW_EPOCH - CREATED_EPOCH))
            if [ "$AGE_SECONDS" -lt 0 ]; then
                fail_check "backup-age" "newest backup timestamp is in the future (age=${AGE_SECONDS}s, base=$PRIMARY_BASE); check clocks"
                RPO_OK=0
            elif [ "$AGE_SECONDS" -gt "$MAX_AGE_SECONDS" ]; then
                fail_check "backup-age" "newest backup is stale: age=${AGE_SECONDS}s exceeds max_age_seconds=$MAX_AGE_SECONDS (base=$PRIMARY_BASE)"
                STALE=1
                RPO_OK=0
            else
                pass_check "backup-age" "newest backup age=${AGE_SECONDS}s <= max_age_seconds=$MAX_AGE_SECONDS (RPO OK)"
            fi
        else
            fail_check "backup-timestamp" "cannot parse backup timestamp '$PRIMARY_TS_ISO' from $PRIMARY_BASE"
            RPO_OK=0
        fi
    else
        fail_check "backup-timestamp" "cannot extract timestamp from backup basename: $PRIMARY_BASE"
        RPO_OK=0
    fi
fi

# Determine primary encryption/restore source details from selected copy.
if [ -n "$PRIMARY_BASE" ]; then
    if [ "$HAS_OFFSITE" -eq 1 ] && [ "$OFFSITE_VERIFIED" -eq 1 ]; then
        RESTORE_SOURCE="offsite"
    elif [ "$HAS_LOCAL" -eq 1 ] && [ "$LOCAL_VERIFIED" -eq 1 ]; then
        RESTORE_SOURCE="local"
    fi
fi

# Encrypted backup requires passphrase (OpenSSL) or KMS unwrap command
# (kms-envelope) for full restore and dry-run checks; verify-only can validate
# ciphertext integrity without the key.
if [ -n "$PRIMARY_BASE" ] && [ "$PRIMARY_ENCRYPTED" -eq 1 ]; then
    if [ "$PRIMARY_ENCRYPTION" = "kms-envelope" ]; then
        if [ -z "$KMS_UNWRAP_COMMAND" ]; then
            if [ "$VERIFY_ONLY" -eq 1 ]; then
                warn_check "kms-unwrap-not-required" "kms-envelope backup selected; --verify-only validates ciphertext metadata/checksum without unwrapping"
            else
                fail_check "kms-unwrap-required" "kms-envelope backup requires --kms-unwrap-command CMD or BACKUP_KMS_UNWRAP_COMMAND"
            fi
        fi
    elif [ -z "$PASSPHRASE_FILE" ]; then
        if [ "$VERIFY_ONLY" -eq 1 ]; then
            warn_check "passphrase-not-required" "encrypted backup selected; --verify-only validates ciphertext metadata/checksum without decrypting"
        else
            fail_check "passphrase-required" "encrypted backup requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE"
        fi
    fi
fi

# --- Build restore_drill.sh arguments ---------------------------------------

RESTORE_ARGS=()
build_restore_args() {
    local i
    RESTORE_ARGS=()
    if [ -n "$PRIMARY_BASE" ]; then
        if [ "$HAS_OFFSITE" -eq 1 ] && [ "$RESTORE_SOURCE" = "offsite" ]; then
            RESTORE_ARGS+=(--dump "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE")
        elif [ "$LOCAL_EXISTS" -eq 1 ]; then
            RESTORE_ARGS+=(--dump "$LOCAL_DIR_RESOLVED/$PRIMARY_BASE")
        elif [ "$OFFSITE_EXISTS" -eq 1 ]; then
            RESTORE_ARGS+=(--dump "$OFFSITE_DIR_RESOLVED/$PRIMARY_BASE")
        fi
    fi
    RESTORE_ARGS+=(--require-checksum)
    if [ "$PRIMARY_ENCRYPTION" = "kms-envelope" ]; then
        if [ -n "$KMS_UNWRAP_COMMAND" ]; then
            RESTORE_ARGS+=(--kms-unwrap-command "$KMS_UNWRAP_COMMAND")
        fi
        if [ -n "$KMS_KEY_ID" ]; then
            RESTORE_ARGS+=(--kms-key-id "$KMS_KEY_ID")
        fi
    elif [ -n "$PASSPHRASE_FILE" ]; then
        RESTORE_ARGS+=(--passphrase-file "$PASSPHRASE_FILE")
    fi
    if [ -n "$MAC_KEY_FILE" ]; then
        RESTORE_ARGS+=(--mac-key-file "$MAC_KEY_FILE")
    fi
    if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
        RESTORE_ARGS+=(--mac-kms-unwrap-command "$MAC_KMS_UNWRAP_COMMAND")
    fi
    if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
        RESTORE_ARGS+=(--mac-kms-envelope-file "$MAC_KMS_ENVELOPE_FILE")
    fi
    if [ -n "$MAC_KEY_ID_OPT" ]; then
        RESTORE_ARGS+=(--mac-key-id "$MAC_KEY_ID_OPT")
    fi
    RESTORE_ARGS+=(--mode "$MODE")
    if [ "$MODE" = local ] && [ -n "$PG_BIN" ]; then
        RESTORE_ARGS+=(--pg-bin "$PG_BIN")
    fi
    if [ "$MODE" = docker ] && [ -n "$DOCKER_IMAGE" ]; then
        RESTORE_ARGS+=(--docker-image "$DOCKER_IMAGE")
    fi
    if [ -n "$TIMEOUT" ]; then
        RESTORE_ARGS+=(--timeout "$TIMEOUT")
    fi
    if [ -n "$PORT" ]; then
        RESTORE_ARGS+=(--port "$PORT")
    fi
    if [ -n "$TARGET_DB" ]; then
        RESTORE_ARGS+=(--target-db "$TARGET_DB")
    fi
    i=0
    while [ "$i" -lt "$TABLE_COUNT" ]; do
        RESTORE_ARGS+=(--table "${TABLES[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
        RESTORE_ARGS+=(--expect-rows "${EXPECT_ROWS_SPECS[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
        RESTORE_ARGS+=(--expect-checksum "${EXPECT_CHECKSUMS[$i]}")
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$VERIFY_SQL_COUNT" ]; do
        RESTORE_ARGS+=(--verify-sql "${VERIFY_SQLS[$i]}")
        i=$((i + 1))
    done
    if [ "$TABLE_COUNT" -eq 0 ] && [ "$VERIFY_SQL_COUNT" -eq 0 ]; then
        RESTORE_ARGS+=(--verify-sql "$GENERIC_SQL")
    fi
}

if [ "$TABLE_COUNT" -gt 0 ] || [ "$VERIFY_SQL_COUNT" -gt 0 ]; then
    RESTORE_VERIFICATION_MODE="explicit"
else
    RESTORE_VERIFICATION_MODE="generic"
fi
build_restore_args

# --- Dry-run: validate artifacts/plan without side effects ------------------

if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$ERROR_COUNT" -eq 0 ] && [ "$VERIFY_ONLY" -eq 0 ] && [ "$RESTORE_REQUESTED" -eq 0 ]; then
        dry_log=$(mktemp "${TMPDIR:-/tmp}/pgrust-backup-cadence-dryrun.XXXXXX") || die "cannot create temporary dry-run log"
        set +e
        bash "$RESTORE_SCRIPT" ${RESTORE_ARGS[@]+"${RESTORE_ARGS[@]}"} --dry-run >"$dry_log" 2>&1
        dry_rc=$?
        set -e
        if [ "$dry_rc" -ne 0 ]; then
            dry_err=$(grep -E 'error:' "$dry_log" | tail -n 1 | sed 's/.*error: //' || true)
            if [ -z "$dry_err" ]; then
                dry_err="restore_drill.sh --dry-run failed (exit $dry_rc)"
            fi
            fail_check "restore-dry-run" "$dry_err"
        else
            pass_check "restore-dry-run" "restore_drill.sh --dry-run validation OK"
            info "dry-run: restore_drill.sh --dry-run validation OK"
        fi
        rm -f -- "$dry_log"
    fi
    if [ "$VERIFY_ONLY" -eq 1 ]; then
        pass_check "dry-run-plan" "artifact/RPO/retention verification only; no restore, reports, history, or work directory written"
    else
        pass_check "dry-run-plan" "artifact verification + restore_drill.sh --dry-run; no restore, reports, history, or work directory written"
    fi
    if [ "$ERROR_COUNT" -eq 0 ]; then
        STATUS="PASS"
        EXIT_CODE=0
        info "dry-run: validation OK (mode=$MODE_STR backup=${PRIMARY_BASE:-none} age_seconds=${AGE_SECONDS:-unknown} restore_source=${RESTORE_SOURCE:-none})"
        exit 0
    fi
    i=0
    while [ "$i" -lt "$ERROR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    info "dry-run: validation FAILED (errors=$ERROR_COUNT backup=${PRIMARY_BASE:-none})"
    exit 1
fi

# --- Full restore drill -----------------------------------------------------

if [ "$VERIFY_ONLY" -eq 1 ]; then
    RESTORE_SKIPPED_REASON="verify-only"
elif [ "$ERROR_COUNT" -gt 0 ]; then
    RESTORE_SKIPPED_REASON="precheck-failed"
elif [ -z "$PRIMARY_BASE" ]; then
    RESTORE_SKIPPED_REASON="no-backup"
elif [ "$HAS_OFFSITE" -eq 1 ] && [ "$RESTORE_SOURCE" != "offsite" ]; then
    RESTORE_SKIPPED_REASON="offsite-not-verified"
else
    # Prepare private work directory for restore log + isolated TMPDIR.
    if [ -n "$WORK_DIR" ]; then
        WORK_DIR_EXPLICIT=1
        if [ -e "$WORK_DIR" ] && [ ! -d "$WORK_DIR" ]; then
            fail_check "work-dir" "work directory path is not a directory: $WORK_DIR"
            RESTORE_SKIPPED_REASON="invalid-work-dir"
        elif [ -d "$WORK_DIR" ] && [ -n "$(find "$WORK_DIR" -mindepth 1 -print -quit 2>/dev/null)" ]; then
            fail_check "work-dir" "work directory must be empty or nonexistent: $WORK_DIR"
            RESTORE_SKIPPED_REASON="work-dir-not-empty"
        else
            mkdir -p -- "$WORK_DIR" || fail_check "work-dir" "cannot create work directory: $WORK_DIR"
            chmod 700 "$WORK_DIR" 2>/dev/null || true
        fi
    else
        if ! WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-cadence.XXXXXX"); then
            fail_check "work-dir" "cannot create private work directory"
            RESTORE_SKIPPED_REASON="work-dir-failed"
        else
            chmod 700 "$WORK_DIR" || true
        fi
    fi

    if [ "$RESTORE_SKIPPED_REASON" = "" ] && [ "$ERROR_COUNT" -eq 0 ]; then
        if ! mkdir -p -- "$WORK_DIR/tmp" || ! chmod 700 "$WORK_DIR/tmp"; then
            fail_check "work-dir" "cannot create isolated TMPDIR under work directory"
            RESTORE_SKIPPED_REASON="work-dir-failed"
        fi
    fi

    if [ "$RESTORE_SKIPPED_REASON" = "" ] && [ "$ERROR_COUNT" -eq 0 ]; then
        RESTORE_REQUESTED=1
        if [ "$HAS_OFFSITE" -eq 1 ]; then
            RESTORE_SOURCE="offsite"
        else
            RESTORE_SOURCE="local"
        fi
        build_restore_args
        restore_log="$WORK_DIR/restore_drill.log"
        rto_start=$(now_monotonic)
        set +e
        TMPDIR="$WORK_DIR/tmp" bash "$RESTORE_SCRIPT" ${RESTORE_ARGS[@]+"${RESTORE_ARGS[@]}"} >"$restore_log" 2>&1
        restore_rc=$?
        set -e
        rto_end=$(now_monotonic)
        RESTORE_PERFORMED=1
        RESTORE_SECONDS=$(elapsed_seconds "$rto_start" "$rto_end")
        RTO_SECONDS=$RESTORE_SECONDS
        if [ -n "$MAX_RTO_SECONDS" ]; then
            rto_over=$(awk -v r="$RESTORE_SECONDS" -v m="$MAX_RTO_SECONDS" 'BEGIN { print (r + 0 > m + 0) ? 1 : 0 }')
            if [ "$rto_over" -eq 1 ]; then
                RTO_OK=0
            fi
        fi

        if [ -n "$PASS_SECRET" ] && grep -Fq -- "$PASS_SECRET" "$restore_log" 2>/dev/null; then
            fail_check "restore-secret-leak" "passphrase value leaked into restore drill log"
            RESTORE_ERROR="passphrase leaked into restore log"
        fi

        if [ "$restore_rc" -ne 0 ]; then
            restore_err=$(grep -E 'error:' "$restore_log" | tail -n 1 | sed 's/^[^:]*: error: //' || true)
            if [ -z "$restore_err" ]; then
                restore_err="restore_drill.sh failed (exit $restore_rc)"
            fi
            RESTORE_ERROR=$restore_err
            fail_check "restore-drill" "restore_drill.sh failed (exit $restore_rc): $restore_err"
        else
            ok_line=$(grep 'RESTORE_DRILL_OK ' "$restore_log" | tail -n 1 || true)
            if [ -z "$ok_line" ]; then
                RESTORE_ERROR="restore_drill.sh exited 0 without RESTORE_DRILL_OK"
                fail_check "restore-drill" "$RESTORE_ERROR"
            else
                for tok in $ok_line; do
                    case "$tok" in
                        restore_seconds=*) RESTORE_DRILL_RESTORE_SECONDS=${tok#*=} ;;
                        total_seconds=*) RESTORE_DRILL_TOTAL_SECONDS=${tok#*=} ;;
                    esac
                done
                if [ -z "$RESTORE_DRILL_RESTORE_SECONDS" ] || ! is_uint "$RESTORE_DRILL_RESTORE_SECONDS"; then
                    RESTORE_ERROR="restore_drill.sh did not report a valid restore_seconds"
                    fail_check "restore-drill" "$RESTORE_ERROR"
                else
                    RESTORE_VERIFIED=1
                    pass_check "restore-drill" "restore_drill.sh restored and verified from $RESTORE_SOURCE (wall=${RESTORE_SECONDS}s, pg_restore=${RESTORE_DRILL_RESTORE_SECONDS}s, verification_mode=$RESTORE_VERIFICATION_MODE)"
                fi
            fi
        fi

        if [ -n "$(find "$WORK_DIR/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]; then
            RESTORE_TEMP_CLEAN=0
            if [ "$RESTORE_VERIFIED" -eq 1 ]; then
                fail_check "restore-temp-cleanup" "restore_drill.sh left temporary files in TMPDIR: $WORK_DIR/tmp"
                RESTORE_VERIFIED=0
            else
                add_error "restore-temp-cleanup: restore_drill.sh left temporary files in TMPDIR: $WORK_DIR/tmp"
            fi
        else
            pass_check "restore-temp-cleanup" "restore temp/decrypt directories cleaned up"
        fi
        if [ "$RTO_OK" -eq 0 ]; then
            fail_check "restore-rto-budget" "restore wall time ${RESTORE_SECONDS}s exceeds max_rto_seconds=$MAX_RTO_SECONDS"
        elif [ "$RESTORE_PERFORMED" -eq 1 ] && [ -n "$MAX_RTO_SECONDS" ]; then
            pass_check "restore-rto-budget" "restore wall time ${RESTORE_SECONDS}s <= max_rto_seconds=$MAX_RTO_SECONDS"
        fi
    fi
fi
if [ "$RESTORE_REQUESTED" -eq 0 ] && [ -z "$RESTORE_SKIPPED_REASON" ] && [ "$VERIFY_ONLY" -eq 0 ]; then
    RESTORE_SKIPPED_REASON="precheck-failed"
fi

if [ "$ERROR_COUNT" -eq 0 ]; then
    STATUS="PASS"
    EXIT_CODE=0
else
    STATUS="FAIL"
    EXIT_CODE=1
fi

# --- Report rendering -------------------------------------------------------

write_json_report() {
    local target=$1 temp i
    temp=$(mktemp "$(dirname -- "$target")/.$(basename -- "$target").tmp.XXXXXX") || return 1
    TMP_REPORT_JSON=$temp
    {
        printf '{\n'
        printf '  "schema": %s,\n' "$(json_q "$REPORT_SCHEMA")"
        printf '  "generated_at_utc": %s,\n' "$(json_q "$NOW_ISO")"
        printf '  "generated_at_epoch": %s,\n' "$(json_nullable_num "${NOW_EPOCH:-}")"
        printf '  "status": %s,\n' "$(json_q "$STATUS")"
        printf '  "exit_code": %s,\n' "$EXIT_CODE"
        printf '  "mode": %s,\n' "$(json_q "$MODE_STR")"
        printf '  "dry_run": %s,\n' "$(json_b "$DRY_RUN")"
        printf '  "verify_only": %s,\n' "$(json_b "$VERIFY_ONLY")"
        printf '  "backup": {\n'
        printf '    "base": %s,\n' "$(json_nullable_q "$PRIMARY_BASE")"
        printf '    "path": %s,\n' "$(json_nullable_q "$PRIMARY_PATH")"
        printf '    "sha256": %s,\n' "$(json_nullable_q "$PRIMARY_SHA256")"
        printf '    "bytes": %s,\n' "$(json_nullable_num "$PRIMARY_BYTES")"
        printf '    "encryption": %s,\n' "$(json_nullable_q "$PRIMARY_ENCRYPTION")"
        printf '    "encrypted": %s,\n' "$(json_b "$PRIMARY_ENCRYPTED")"
        printf '    "mac_alg": %s,\n' "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$MAC_ALG" || true)")"
        printf '    "mac_key_source": %s,\n' "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$PRIMARY_MAC_KEY_SOURCE" || true)")"
        printf '    "mac_key_id": %s,\n' "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$PRIMARY_MAC_KEY_ID" || true)")"
        printf '    "authenticated": %s,\n' "$(json_b "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf 1 || printf 0)")"
        printf '    "created_at_utc": %s,\n' "$(json_nullable_q "$PRIMARY_CREATED_AT")"
        printf '    "database": %s,\n' "$(json_nullable_q "$PRIMARY_DATABASE")"
        printf '    "restore_source": %s\n' "$(json_nullable_q "$RESTORE_SOURCE")"
        printf '  },\n'
        printf '  "age": {\n'
        printf '    "backup_age_seconds": %s,\n' "$(json_nullable_num "$AGE_SECONDS")"
        printf '    "rpo_seconds": %s,\n' "$(json_nullable_num "$AGE_SECONDS")"
        printf '    "max_age_seconds": %s,\n' "$MAX_AGE_SECONDS"
        printf '    "max_rpo_seconds": %s,\n' "$MAX_AGE_SECONDS"
        printf '    "stale": %s,\n' "$(json_b "$STALE")"
        printf '    "rpo_ok": %s\n' "$(json_b "$RPO_OK")"
        printf '  },\n'
        printf '  "local": {\n'
        printf '    "configured": %s,\n' "$(json_b "$HAS_LOCAL")"
        printf '    "dir": %s,\n' "$(json_nullable_q "$LOCAL_DIR_RESOLVED")"
        printf '    "exists": %s,\n' "$(json_b "$LOCAL_EXISTS")"
        printf '    "newest": %s,\n' "$(json_nullable_q "$LOCAL_NEWEST")"
        printf '    "set_count": %s,\n' "$LOCAL_TOTAL"
        printf '    "complete_sets": %s,\n' "$LOCAL_COMPLETE"
        printf '    "incomplete_sets": %s,\n' "$LOCAL_INCOMPLETE"
        printf '    "orphan_sidecars": %s,\n' "$LOCAL_ORPHANS"
        printf '    "partial_files": %s,\n' "$LOCAL_PARTIALS"
        printf '    "verified": %s\n' "$(json_b "$LOCAL_VERIFIED")"
        printf '  },\n'
        printf '  "offsite": {\n'
        printf '    "configured": %s,\n' "$(json_b "$HAS_OFFSITE")"
        printf '    "dir": %s,\n' "$(json_nullable_q "$OFFSITE_DIR_RESOLVED")"
        printf '    "exists": %s,\n' "$(json_b "$OFFSITE_EXISTS")"
        printf '    "newest": %s,\n' "$(json_nullable_q "$OFFSITE_NEWEST")"
        printf '    "set_count": %s,\n' "$OFF_TOTAL"
        printf '    "complete_sets": %s,\n' "$OFF_COMPLETE"
        printf '    "incomplete_sets": %s,\n' "$OFF_INCOMPLETE"
        printf '    "orphan_sidecars": %s,\n' "$OFF_ORPHANS"
        printf '    "partial_files": %s,\n' "$OFF_PARTIALS"
        printf '    "verified": %s,\n' "$(json_b "$OFFSITE_VERIFIED")"
        printf '    "matches_local": %s,\n' "$(json_b "$OFFSITE_MATCH_OK")"
        printf '    "manifest_present": %s,\n' "$(json_b "$MANIFEST_PRESENT")"
        printf '    "manifest_status": %s,\n' "$(json_q "$MANIFEST_STATUS")"
        printf '    "manifest_ok": %s\n' "$(json_b "$MANIFEST_OK")"
        printf '  },\n'
        printf '  "integrity": {\n'
        printf '    "checksum_ok": %s,\n' "$(json_b "$CHECKSUM_OK")"
        printf '    "checksum_format_ok": %s,\n' "$(json_b "$CHECKSUM_FORMAT_OK")"
        printf '    "metadata_ok": %s,\n' "$(json_b "$META_OK")"
        printf '    "permissions_ok": %s,\n' "$(json_b "$PERMISSIONS_OK")"
        printf '    "ownership_ok": %s,\n' "$(json_b "$OWNERSHIP_OK")"
        printf '    "plaintext_present": %s,\n' "$(json_b "$PLAINTEXT_PRESENT")"
        printf '    "require_encryption": %s,\n' "$(json_b "$REQUIRE_ENCRYPTION")"
        printf '    "offsite_manifest_ok": %s,\n' "$(json_b "$MANIFEST_OK")"
        printf '    "offsite_match_ok": %s,\n' "$(json_b "$OFFSITE_MATCH_OK")"
        printf '    "evidenced": %s\n' "$(json_b "$([ "$ERROR_COUNT" -eq 0 ] && printf 1 || printf 0)")"
        printf '  },\n'
        printf '  "retention": {\n'
        printf '    "ok": %s,\n' "$(json_b "$RETENTION_OK")"
        printf '    "min_keep": %s,\n' "$MIN_KEEP"
        printf '    "max_keep": %s,\n' "$(json_nullable_num "$MAX_KEEP")"
        printf '    "local_sets": %s,\n' "$LOCAL_TOTAL"
        printf '    "local_complete_sets": %s,\n' "$LOCAL_COMPLETE"
        printf '    "offsite_sets": %s,\n' "$OFF_TOTAL"
        printf '    "offsite_complete_sets": %s\n' "$OFF_COMPLETE"
        printf '  },\n'
        printf '  "restore": {\n'
        printf '    "requested": %s,\n' "$(json_b "$RESTORE_REQUESTED")"
        printf '    "performed": %s,\n' "$(json_b "$RESTORE_PERFORMED")"
        printf '    "skipped_reason": %s,\n' "$(json_nullable_q "$RESTORE_SKIPPED_REASON")"
        printf '    "source": %s,\n' "$(json_nullable_q "$RESTORE_SOURCE")"
        printf '    "verified": %s,\n' "$(json_b "$RESTORE_VERIFIED")"
        printf '    "restore_seconds": %s,\n' "$(json_nullable_num "$RESTORE_SECONDS")"
        printf '    "rto_seconds": %s,\n' "$(json_nullable_num "$RTO_SECONDS")"
        printf '    "rto_ok": %s,\n' "$(json_b "$RTO_OK")"
        printf '    "max_rto_seconds": %s,\n' "$(json_nullable_num "$MAX_RTO_SECONDS")"
        printf '    "verification_mode": %s,\n' "$(json_nullable_q "$RESTORE_VERIFICATION_MODE")"
        printf '    "tables": ['
        i=0
        while [ "$i" -lt "$TABLE_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ', '; fi
            json_q "${TABLES[$i]}"
            i=$((i + 1))
        done
        printf '],\n'
        printf '    "expect_rows": ['
        i=0
        while [ "$i" -lt "$EXPECT_ROWS_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ', '; fi
            json_q "${EXPECT_ROWS_SPECS[$i]}"
            i=$((i + 1))
        done
        printf '],\n'
        printf '    "expect_checksums": ['
        i=0
        while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ', '; fi
            json_q "${EXPECT_CHECKSUMS[$i]}"
            i=$((i + 1))
        done
        printf '],\n'
        printf '    "verify_sql_count": %s,\n' "$VERIFY_SQL_COUNT"
        printf '    "restore_drill_restore_seconds": %s,\n' "$(json_nullable_num "$RESTORE_DRILL_RESTORE_SECONDS")"
        printf '    "restore_drill_total_seconds": %s,\n' "$(json_nullable_num "$RESTORE_DRILL_TOTAL_SECONDS")"
        printf '    "temp_clean": %s,\n' "$(json_b "$RESTORE_TEMP_CLEAN")"
        printf '    "error": %s\n' "$(json_nullable_q "$RESTORE_ERROR")"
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
    if [ -n "$PASS_SECRET" ] && grep -Fq -- "$PASS_SECRET" "$temp" 2>/dev/null; then
        rm -f -- "$temp"
        TMP_REPORT_JSON=""
        return 2
    fi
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
        printf '# Backup cadence verification report\n\n'
        printf -- '- **Status:** %s\n' "$STATUS"
        printf -- '- **Generated (UTC):** %s\n' "$NOW_ISO"
        printf -- '- **Mode:** %s\n' "$MODE_STR"
        printf -- '- **Exit code:** %s\n' "$EXIT_CODE"
        printf -- "- **Backup file:** \`%s\`\n" "${PRIMARY_BASE:-none}"
        printf -- "- **SHA-256:** \`%s\`\n" "${PRIMARY_SHA256:-unknown}"
        printf -- '- **Encryption:** %s (mac_alg=hmac-sha256 mac_key_source=%s mac_key_id=%s)\n' "${PRIMARY_ENCRYPTION:-unknown}" "${PRIMARY_MAC_KEY_SOURCE:-none}" "${PRIMARY_MAC_KEY_ID:-none}"
        printf -- '- **Restore source:** %s\n' "${RESTORE_SOURCE:-none}"
        if [ -n "$AGE_SECONDS" ]; then md_age="${AGE_SECONDS}"; else md_age="unknown"; fi
        if [ -n "$RESTORE_SECONDS" ]; then md_wall="${RESTORE_SECONDS}s"; else md_wall="n/a"; fi
        if [ "$RPO_OK" -eq 1 ]; then md_rpo_ok="true"; else md_rpo_ok="false"; fi
        if [ "$RTO_OK" -eq 1 ]; then md_rto_ok="true"; else md_rto_ok="false"; fi
        printf -- '- **Backup age / RPO:** %ss (max %ss, rpo_ok=%s)\n' "$md_age" "$MAX_AGE_SECONDS" "$md_rpo_ok"
        printf -- '- **Restore wall time / RTO:** %s (performed=%s, verified=%s, rto_ok=%s)\n' "$md_wall" "$RESTORE_PERFORMED" "$RESTORE_VERIFIED" "$md_rto_ok"
        printf -- '- **Verification mode:** %s\n\n' "${RESTORE_VERIFICATION_MODE:-none}"
        printf '## Retention\n\n'
        printf '| Scope | Sets | Complete | Incomplete | Orphans | Partials | Verified |\n'
        printf '| --- | ---: | ---: | ---: | ---: | ---: | --- |\n'
        printf '| Local | %s | %s | %s | %s | %s | %s |\n' \
            "$LOCAL_TOTAL" "$LOCAL_COMPLETE" "$LOCAL_INCOMPLETE" "$LOCAL_ORPHANS" "$LOCAL_PARTIALS" "$LOCAL_VERIFIED"
        printf '| Offsite | %s | %s | %s | %s | %s | %s |\n' \
            "$OFF_TOTAL" "$OFF_COMPLETE" "$OFF_INCOMPLETE" "$OFF_ORPHANS" "$OFF_PARTIALS" "$OFFSITE_VERIFIED"
        printf '\nMin keep: %s; max keep: %s; retention_ok=%s; offsite manifest: %s (%s)\n\n' \
            "$MIN_KEEP" "${MAX_KEEP:-none}" "$RETENTION_OK" "$MANIFEST_STATUS" "$MANIFEST_PRESENT"
        printf '## Restore drill\n\n'
        printf '| Field | Value |\n| --- | --- |\n'
        printf '| Requested | %s |\n' "$RESTORE_REQUESTED"
        printf '| Performed | %s |\n' "$RESTORE_PERFORMED"
        printf '| Skipped reason | %s |\n' "$(md_escape "${RESTORE_SKIPPED_REASON:-none}")"
        printf '| Verified | %s |\n' "$RESTORE_VERIFIED"
        printf '| Source | %s |\n' "${RESTORE_SOURCE:-none}"
        printf '| restore_seconds / rto_seconds | %s |\n' "${RESTORE_SECONDS:-null}"
        printf '| restore_drill pg_restore / total seconds | %s / %s |\n' "${RESTORE_DRILL_RESTORE_SECONDS:-null}" "${RESTORE_DRILL_TOTAL_SECONDS:-null}"
        printf '| Temp clean | %s |\n' "$RESTORE_TEMP_CLEAN"
        printf '| Error | %s |\n\n' "$(md_escape "${RESTORE_ERROR:-none}")"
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
    if [ -n "$PASS_SECRET" ] && grep -Fq -- "$PASS_SECRET" "$temp" 2>/dev/null; then
        rm -f -- "$temp"
        TMP_REPORT_MD=""
        return 2
    fi
    chmod 600 "$temp" 2>/dev/null || true
    mv -- "$temp" "$target" || return 1
    TMP_REPORT_MD=""
    fsync_path "$(dirname -- "$target")" || true
    return 0
}

write_history_record() {
    local target=$1 line temp_dir
    temp_dir=$(dirname -- "$target")
    mkdir -p -- "$temp_dir" || return 1
    line=$(printf '{"schema":%s,"recorded_at_utc":%s,"status":%s,"exit_code":%s,"mode":%s,"backup_base":%s,"backup_sha256":%s,"backup_encryption":%s,"mac_alg":%s,"mac_key_source":%s,"mac_key_id":%s,"authenticated":%s,"backup_age_seconds":%s,"rpo_seconds":%s,"max_age_seconds":%s,"rpo_ok":%s,"restore_requested":%s,"restore_performed":%s,"restore_verified":%s,"restore_source":%s,"restore_seconds":%s,"rto_seconds":%s,"restore_verification_mode":%s,"restore_temp_clean":%s,"local_complete_sets":%s,"offsite_complete_sets":%s,"warnings":%s,"errors":%s}' \
        "$(json_q "$HISTORY_SCHEMA")" \
        "$(json_q "$NOW_ISO")" \
        "$(json_q "$STATUS")" \
        "$EXIT_CODE" \
        "$(json_q "$MODE_STR")" \
        "$(json_nullable_q "$PRIMARY_BASE")" \
        "$(json_nullable_q "$PRIMARY_SHA256")" \
        "$(json_nullable_q "$PRIMARY_ENCRYPTION")" \
        "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$MAC_ALG" || true)")" \
        "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$PRIMARY_MAC_KEY_SOURCE" || true)")" \
        "$(json_nullable_q "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf '%s' "$PRIMARY_MAC_KEY_ID" || true)")" \
        "$(json_b "$([ "$PRIMARY_ENCRYPTED" -eq 1 ] && printf 1 || printf 0)")" \
        "$(json_nullable_num "$AGE_SECONDS")" \
        "$(json_nullable_num "$AGE_SECONDS")" \
        "$MAX_AGE_SECONDS" \
        "$(json_b "$RPO_OK")" \
        "$(json_b "$RESTORE_REQUESTED")" \
        "$(json_b "$RESTORE_PERFORMED")" \
        "$(json_b "$RESTORE_VERIFIED")" \
        "$(json_nullable_q "$RESTORE_SOURCE")" \
        "$(json_nullable_num "$RESTORE_SECONDS")" \
        "$(json_nullable_num "$RTO_SECONDS")" \
        "$(json_nullable_q "$RESTORE_VERIFICATION_MODE")" \
        "$(json_b "$RESTORE_TEMP_CLEAN")" \
        "$LOCAL_COMPLETE" \
        "$OFF_COMPLETE" \
        "$WARNING_COUNT" \
        "$ERROR_COUNT")
    if [ -n "$PASS_SECRET" ] && grep -Fq -- "$PASS_SECRET" <<< "$line" 2>/dev/null; then
        return 2
    fi
    printf '%s\n' "$line" >> "$target" || return 1
    chmod 600 "$target" 2>/dev/null || true
    fsync_path "$target" || return 1
    return 0
}

if [ -n "$REPORT_JSON" ]; then
    mkdir -p -- "$(dirname -- "$REPORT_JSON")" || {
        fail_check "report-json-write" "cannot create parent directory for JSON report: $REPORT_JSON"
        STATUS="FAIL"
        EXIT_CODE=1
    }
    write_json_report "$REPORT_JSON"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        fail_check "report-json-secret-leak" "passphrase value detected in generated JSON report; report not written"
        STATUS="FAIL"
        EXIT_CODE=1
    elif [ "$rc" -ne 0 ]; then
        fail_check "report-json-write" "failed to write JSON report atomically: $REPORT_JSON"
        STATUS="FAIL"
        EXIT_CODE=1
    fi
fi
if [ -n "$REPORT_MARKDOWN" ]; then
    mkdir -p -- "$(dirname -- "$REPORT_MARKDOWN")" || {
        fail_check "report-markdown-write" "cannot create parent directory for Markdown report: $REPORT_MARKDOWN"
        STATUS="FAIL"
        EXIT_CODE=1
    }
    write_markdown_report "$REPORT_MARKDOWN"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        fail_check "report-markdown-secret-leak" "passphrase value detected in generated Markdown report; report not written"
        STATUS="FAIL"
        EXIT_CODE=1
    elif [ "$rc" -ne 0 ]; then
        fail_check "report-markdown-write" "failed to write Markdown report atomically: $REPORT_MARKDOWN"
        STATUS="FAIL"
        EXIT_CODE=1
    fi
fi
if [ -n "$HISTORY_FILE" ]; then
    write_history_record "$HISTORY_FILE"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        fail_check "history-secret-leak" "passphrase value detected in history record; history not appended"
        STATUS="FAIL"
        EXIT_CODE=1
    elif [ "$rc" -ne 0 ]; then
        fail_check "history-write" "failed to append cadence history: $HISTORY_FILE"
        STATUS="FAIL"
        EXIT_CODE=1
    fi
fi
# If a report/history-write check changed status to FAIL, rewrite the JSON
# report so its embedded status/errors reflect the final outcome (best effort).
if [ -n "$REPORT_JSON" ] && [ "$ERROR_COUNT" -gt 0 ] && [ "$EXIT_CODE" -eq 1 ] && [ "$STATUS" = "FAIL" ]; then
    if [ -e "$REPORT_JSON" ]; then
        if ! write_json_report "$REPORT_JSON"; then
            printf '%s: error: failed to rewrite final FAIL JSON report: %s\n' "$SCRIPT_NAME" "$REPORT_JSON" >&2
        fi
    fi
fi

if [ "$EXIT_CODE" -ne 0 ]; then
    i=0
    while [ "$i" -lt "$ERROR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    printf '%s: BACKUP_CADENCE_FAIL status=%s mode=%s backup=%s errors=%s warnings=%s\n' \
        "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${PRIMARY_BASE:-none}" "$ERROR_COUNT" "$WARNING_COUNT"
    exit 1
fi
printf '%s: BACKUP_CADENCE_OK status=%s mode=%s backup=%s age_seconds=%s restore_source=%s restore_seconds=%s rto_seconds=%s tables=%s verify_sql=%s warnings=%s\n' \
    "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${PRIMARY_BASE:-none}" "${AGE_SECONDS:-unknown}" \
    "${RESTORE_SOURCE:-none}" "${RESTORE_SECONDS:-n/a}" "${RTO_SECONDS:-n/a}" \
    "$TABLE_COUNT" "$VERIFY_SQL_COUNT" "$WARNING_COUNT"
exit 0
