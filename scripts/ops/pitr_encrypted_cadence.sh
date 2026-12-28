#!/usr/bin/env bash
# Encrypted PITR cadence verification and recorded PITR drill.
#
# Wraps scripts/ops/basebackup_crypt.sh (W214) and
# scripts/ops/wal_archive_crypt.sh (W210) to verify encrypted basebackup and
# WAL archive artifacts (and optional local immutable-style offsite copies),
# check backup age / WAL RPO, then optionally restore the encrypted basebackup
# with basebackup_crypt.sh and recover it through an official PostgreSQL 18
# target whose restore_command calls wal_archive_crypt.sh fetch. Assertions
# (tables/rows/checksums/SQL) run on the promoted target, wall-clock RTO is
# recorded, disposable state is cleaned up, and atomic mode-0600 JSON/Markdown
# reports plus an append-only JSONL history record are written.
#
# Scope: native PostgreSQL 18 encrypted path is the default/supported path
# with passphrase-only AES-256-CBC/PBKDF2 and local mode-0444/append-only
# offsite directories (not AEAD/KMS/cloud WORM). An explicitly gated
# experimental pgrust-source path (--mode pgrust --experimental-pgrust-pitr
# --pgrust-bin DIR) validates a pgrust artifact/share tree and W219/W210
# pgrust by-reference .pgrc archive parts, then restores/recovers into a
# disposable pgrust target with checksum verification; it remains
# production_supported=false and native PostgreSQL 18 stays the production
# path.
#
# Exit codes: 0 PASS, 1 verification/drill failure, 2 usage error, 3 gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
REPORT_SCHEMA="pgrust-encrypted-pitr-cadence-report-v1"
HISTORY_SCHEMA="pgrust-encrypted-pitr-cadence-history-v1"
REQUIRED_PG_MAJOR=18

MODE="native"
EXPERIMENTAL_PGRUST_PITR=0
PGRUST_BIN=${PITR_ENCRYPTED_PGRUST_BIN:-}
PGRUST_SHAREDIR=${PITR_ENCRYPTED_PGRUST_SHAREDIR:-}
EXPECT_PGRC_PARTS=""
BACKUP_DIR=${PITR_ENCRYPTED_BACKUP_DIR:-}
LABEL=${PITR_ENCRYPTED_BACKUP_LABEL:-}
WAL_ARCHIVE_DIR=${PITR_ENCRYPTED_WAL_ARCHIVE_DIR:-}
WAL_MANIFEST_DIR=${PITR_ENCRYPTED_WAL_MANIFEST_DIR:-}
PASSPHRASE_FILE=${PITR_ENCRYPTED_PASSPHRASE_FILE:-}
MAC_KEY_FILE=${PITR_ENCRYPTED_MAC_KEY_FILE:-}
MAC_KMS_UNWRAP_COMMAND=${PITR_ENCRYPTED_MAC_KMS_UNWRAP_COMMAND:-}
MAC_KMS_ENVELOPE_FILE=${PITR_ENCRYPTED_MAC_KMS_ENVELOPE_FILE:-}
MAC_KEY_ID_OPT=${PITR_ENCRYPTED_MAC_KEY_ID:-}
MAC_KEY_ID_ARG_SET=0
BASE_OFFSITE_DIR=${PITR_ENCRYPTED_OFFSITE_DIR:-${PITR_ENCRYPTED_BASEBACKUP_OFFSITE_DIR:-}}
WAL_OFFSITE_DIR=${PITR_ENCRYPTED_WAL_OFFSITE_DIR:-}
OFFSITE_IMMUTABLE=${PITR_ENCRYPTED_OFFSITE_IMMUTABLE:-0}
PG_BIN=${PG_BIN:-}
BASEBACKUP_CRYPT=${PITR_ENCRYPTED_BASEBACKUP_CRYPT:-$SCRIPT_DIR/basebackup_crypt.sh}
WAL_CRYPT=${PITR_ENCRYPTED_WAL_ARCHIVE_CRYPT:-$SCRIPT_DIR/wal_archive_crypt.sh}
MAX_AGE_SECONDS=${PITR_ENCRYPTED_MAX_AGE_SECONDS:-86400}
MAX_RPO_SECONDS=${PITR_ENCRYPTED_MAX_RPO_SECONDS:-86400}
MAX_RTO_SECONDS=${PITR_ENCRYPTED_MAX_RTO_SECONDS:-}
TARGET_TIME=""
TARGET_LSN=""
TARGET_TIMELINE=""
EXPECT_TIMELINE=""
PORT=${PITR_ENCRYPTED_PORT:-55435}
TIMEOUT=${PITR_ENCRYPTED_TIMEOUT:-300}
REPORT_JSON=""
REPORT_MARKDOWN=""
HISTORY_FILE=""
WORK_DIR=""
WORK_DIR_EXPLICIT=0
WORK_DIR_AUTO=0
KEEP_WORK=0
VERIFY_ONLY=0
DRY_RUN=0
NOW_EPOCH_OVERRIDE=${PITR_ENCRYPTED_NOW_EPOCH:-}

TABLES=()
TABLE_COUNT=0
EXPECT_ROWS_TABLES=()
EXPECT_ROWS_COUNTS=()
EXPECT_ROWS_COUNT=0
EXPECT_CHECKSUMS=()
EXPECT_CHECKSUM_TABLES=()
EXPECT_CHECKSUM_COUNT=0
VERIFY_SQLS=()
VERIFY_SQL_COUNT=0
GENERIC_SQL="SELECT current_setting('server_version_num')::int / 10000 = 18 AND (SELECT count(*) FROM pg_catalog.pg_class) > 0"
PGRUST_GENERIC_SQL="SELECT current_setting('server_version_num')::int / 10000 = 18 AND (SELECT count(*) FROM pg_catalog.pg_class) > 0 AND (SELECT version() LIKE '%pgrust%') AND (SELECT count(*) FROM pg_am WHERE amname = 'pgrcolumnar') = 1"

NOW_EPOCH=""
NOW_ISO=""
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
TOOL_OK=1

BACKUP_DIR_RESOLVED=""
WAL_ARCHIVE_DIR_RESOLVED=""
WAL_MANIFEST_DIR_RESOLVED=""
WAL_MANIFEST_FILE=""
BASE_OFFSITE_DIR_RESOLVED=""
WAL_OFFSITE_DIR_RESOLVED=""
BASE_MANIFEST=""
BASE_VERIFY_OK=0
BASE_VERIFY_DETAIL=""
BASE_MAC_SOURCE=""
BASE_MAC_ID=""
WAL_MAC_SOURCE=""
WAL_MAC_ID=""
BASE_RECORDED_AT=""
BASE_RECORDED_EPOCH=""
BASE_AGE_SECONDS=""
BASE_STALE=0
BASE_FUTURE=0
BASE_AGE_OK=0

WAL_VERIFY_OK=0
WAL_VERIFY_DETAIL=""
WAL_ENTRY_COUNT=0
WAL_SEGMENT_COUNT=0
WAL_PGRC_COUNT=0
WAL_PGRC_BYTES=0
WAL_PGRC_NAMES=()
WAL_NEWEST_ENTRY=""
WAL_NEWEST_RECEIVED_AT=""
WAL_NEWEST_EPOCH=""
WAL_RPO_SECONDS=""
WAL_STALE=0
WAL_FUTURE=0
WAL_RPO_OK=0

PG_VERIFYBACKUP_BIN=""
PG_PSQL_BIN=""
PG_POSTGRES_BIN=""
TARGET_POSTGRES_BIN=""
TARGET_PSQL_BIN=""
PG_CHECKSUMS_BIN=""
PG_CHECKSUMS_KIND=""
PGRUST_BIN_RESOLVED=""
PGRUST_SHAREDIR_RESOLVED=""
PGRUST_SHAREDIR_SOURCE=""
PGRUST_ARTIFACT_OK=0
PGRUST_ARTIFACT_VERSION=""
PGRUST_POSTGRES_BIN=""
PGRUST_PSQL_BIN=""
PGRUST_TZDIR_RESOLVED=""
DRILL_CHECKSUM_VERIFIED=0

DRILL_REQUESTED=0
DRILL_PERFORMED=0
DRILL_SKIPPED_REASON=""
DRILL_TARGET_MODE=""
DRILL_TARGET_TIME=""
DRILL_TARGET_LSN=""
DRILL_TARGET_TIMELINE=""
DRILL_TARGET_ARG_VALUE=""
DRILL_VERIFY_MODE=""
DRILL_VERIFIED=0
DRILL_TIMELINE=""
DRILL_RTO=""
DRILL_RECOVERY_SECONDS=""
DRILL_MAX_RTO_OK=1
DRILL_TEMP_CLEAN=1
DRILL_ERROR=""
DRILL_LOG=""
DRILL_ERROR_DETAIL=""
DRILL_START_EPOCH=""
DRILL_RECOVERY_START_EPOCH=""
SELECT_TARGET_ERROR=""
PARSE_ERROR=""
SERVER_PID=""
DATA_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
RESTORE_LOG=""
WAL_FETCH_LOG=""
RESTORE_WAL_SCRIPT=""
TMP_REPORT_JSON=""
TMP_REPORT_MD=""

usage() {
    cat <<'EOF'
Usage: pitr_encrypted_cadence.sh --backup-dir DIR --label LABEL \
           --wal-archive-dir DIR --passphrase-file FILE [options]

Verify encrypted basebackup + encrypted WAL archive artifacts (W214
basebackup_crypt.sh + W210 wal_archive_crypt.sh), check age/RPO, optionally
run a recorded PITR drill into a disposable native PostgreSQL 18 target (or an
experimental gated pgrust target with --mode pgrust) using basebackup_crypt.sh
restore and a restore_command backed by wal_archive_crypt.sh fetch, verify
assertions, measure RTO, write atomic mode-0600 JSON/Markdown reports, and
append an fsynced JSONL history record.

Required inputs:
  --backup-dir DIR        Encrypted basebackup root containing <label>/ with
                          basebackup.tar.enc + basebackup-manifest.tsv
                          (basebackup_crypt.sh backup output).
                          Env: PITR_ENCRYPTED_BACKUP_DIR.
  --label NAME / --basebackup-label NAME
                          Backup label (single path segment
                          [A-Za-z0-9][A-Za-z0-9._-]{0,127}).
                          Env: PITR_ENCRYPTED_BACKUP_LABEL.
  --wal-archive-dir DIR   Encrypted WAL archive directory (wal_archive_crypt.sh
                          push/fetch/verify). Env: PITR_ENCRYPTED_WAL_ARCHIVE_DIR.
  --wal-manifest-dir DIR  Optional separate directory holding
                          wal-archive-manifest.tsv (default: archive dir).
                          Env: PITR_ENCRYPTED_WAL_MANIFEST_DIR.
  --passphrase-file FILE  Owner-only (for example 0600) regular non-symlink
                          file whose first line is the shared encryption
                          passphrase for basebackup and WAL archive. Its value
                          is never read into argv, logged, or written to
                          reports/history/manifests. Env:
                          PITR_ENCRYPTED_PASSPHRASE_FILE.
  --mac-key-file FILE     Independent MAC key file for artifacts with
                          mac_key_source=independent (raw >=32 bytes, regular
                          non-symlink, owner-only mode such as 0600; or
                          PITR_ENCRYPTED_MAC_KEY_FILE), passed to
                          basebackup_crypt.sh/wal_archive_crypt.sh verify,
                          restore and fetch. Derived-MAC artifacts fail closed
                          if an independent key is supplied. Key bytes never
                          enter argv/logs/reports/manifests.
  --mac-kms-unwrap-command CMD
                          Operator KMS/HSM unwrap hook for the independent MAC
                          key (or PITR_ENCRYPTED_MAC_KMS_UNWRAP_COMMAND):
                          optional envelope bytes on stdin, raw >=32-byte key on
                          stdout, env MAC_KEY_ID set, stderr suppressed; output
                          kept only in a private 0600 temp file.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes for the MAC key unwrap hook.
  --mac-key-id ID         Optional MAC key identifier
                          [A-Za-z0-9._:@-]+ (or PITR_ENCRYPTED_MAC_KEY_ID); must
                          match manifest mac_key_id for independent artifacts.
  --offsite-dir DIR / --basebackup-offsite-dir DIR
                          Verified local immutable-style offsite root for the
                          encrypted basebackup (basebackup data lives under
                          DIR/<label>/). Env: PITR_ENCRYPTED_OFFSITE_DIR (or
                          PITR_ENCRYPTED_BASEBACKUP_OFFSITE_DIR).
  --wal-offsite-dir DIR   Verified local immutable-style offsite root for the
                          encrypted WAL archive (wal-archive-manifest.tsv and
                          objects at DIR root). Must differ from the
                          basebackup offsite dir when both are supplied (the
                          two helper layouts cannot share one root). Env:
                          PITR_ENCRYPTED_WAL_OFFSITE_DIR.
  --offsite-immutable     Require immutable offsite validation (mode-0444
                          objects + append-only immutable-manifest.tsv) for
                          every configured offsite dir. Env:
                          PITR_ENCRYPTED_OFFSITE_IMMUTABLE=1.

Tools:
  --pg-bin DIR            Directory with official PostgreSQL 18 binaries:
                          pg_verifybackup, postgres, psql (or PG_BIN / PATH;
                          major 18 enforced; native target uses postgres/psql,
                          pgrust target uses official pg_verifybackup plus
                          pgrust binaries; pgrust release tarballs do not ship
                          official pg_verifybackup/pg_basebackup).
  --basebackup-crypt PATH Path to basebackup_crypt.sh (default beside this
                          script; env PITR_ENCRYPTED_BASEBACKUP_CRYPT).
  --wal-archive-crypt PATH Path to wal_archive_crypt.sh (default beside this
                          script; env PITR_ENCRYPTED_WAL_ARCHIVE_CRYPT).

Mode / gated experimental pgrust-source options:
  --mode native|pgrust    native (default): supported official PostgreSQL 18
                          encrypted PITR cadence; the restore target is
                          official PG18. pgrust: explicitly gated experimental
                          pgrust-source encrypted PITR cadence; requires
                          --experimental-pgrust-pitr and --pgrust-bin DIR and
                          recovers into a disposable pgrust target (never
                          production evidence). --mode pgrust without
                          --experimental-pgrust-pitr exits 3.
  --experimental-pgrust-pitr
                          Explicit gate acknowledgement for --mode pgrust.
                          Rejected with --mode native (usage error).
  --pgrust-bin DIR        pgrust artifact bin directory for --mode pgrust:
                          must contain executable pgrust postgres, psql and
                          share/postgres.bki + share/timezone (or
                          --pgrust-sharedir / PGRUST_PGSHAREDIR); pgrust
                          PG18-compatible version enforced; pg_checksums from
                          the pgrust bin (or official PG18 fallback) is
                          required for the recovered target. Env:
                          PITR_ENCRYPTED_PGRUST_BIN.
  --pgrust-sharedir DIR   pgrust share tree for --mode pgrust (default:
                          <pgrust-bin>/share, then PGRUST_PGSHAREDIR). Env:
                          PITR_ENCRYPTED_PGRUST_SHAREDIR.
  --expect-pgrc-archive-parts N
                          --mode pgrust only: assert the WAL archive manifest
                          contains exactly N pgrust by-reference .pgrc archive
                          part records (<24hex>.<8hex>.pgrc); count, bytes and
                          names are always structurally validated/reported.

Cadence thresholds:
  --max-age-seconds N     Fail if basebackup manifest recorded_at_utc age
                          exceeds N seconds. Default 86400
                          (PITR_ENCRYPTED_MAX_AGE_SECONDS).
  --max-rpo-seconds N     Fail if the newest WAL archive manifest received_at_utc
                          age exceeds N seconds. Default 86400
                          (PITR_ENCRYPTED_MAX_RPO_SECONDS).
  --max-rto-seconds N     Optional fail-closed drill RTO budget in seconds
                          (PITR_ENCRYPTED_MAX_RTO_SECONDS). RTO is always
                          recorded.
  --now-epoch EPOCH       Override current Unix time for deterministic age/RPO
                          evaluation (tests/replay; env
                          PITR_ENCRYPTED_NOW_EPOCH).

Encrypted PITR drill (enabled by default; skipped with --verify-only):
  --verify-only           Verify encrypted basebackup, WAL archive, optional
                          immutable offsite, and age/RPO only; do not restore
                          or start a target. Reports/history are still written.
  --target-time TIME      Recovery target timestamp (for example
                          '2026-12-28 12:00:00+00'). Mutually exclusive with
                          --target-lsn. 'now' is rejected (offline cadence must
                          not mutate a source). Default when neither is given:
                          latest-archived-WAL heuristic (newest WAL manifest
                          entry received time + 1s, capped at now), reported as
                          target_mode=latest.
  --target-lsn LSN        Recovery target LSN (X/Y hex). Mutually exclusive
                          with --target-time.
  --recovery-target V     Alias: hex X/Y LSN as --target-lsn, otherwise
                          --target-time.
  --recovery-target-time TIME / --recovery-target-lsn LSN
                          Aliases for --target-time / --target-lsn.
  --target-timeline T     Recovery target timeline: latest (default) or N.
  --expect-timeline N     Assert promoted target runs on numeric timeline N
                          (and check timeline history file presence).
  --table TABLE           Repeatable table assertion target (schema.table or
                          table); records row count.
  --expect-rows T=N       Repeatable exact row-count assertion (implies table).
  --expect-checksum T=MD5 Repeatable MD5 table checksum assertion (implies
                          table; same md5(t::text) aggregate as pitr_drill.sh).
  --verify-sql SQL        Repeatable SQL returning truthy scalar
                          (t/true/1/ok/yes) on the recovered target.
  --port PORT             Disposable target port (default 55435; 5432 refused;
                          target listens on a private Unix socket only).
  --timeout SECONDS       Recovery/promotion readiness timeout (default 300).
  --work-dir DIR          Existing empty or new private work directory (kept
                          for inspection). Default: private mktemp dir removed
                          on exit unless --keep-work.
  --keep-work             Keep the auto-created work directory after the run.

Planning/output:
  --check, --dry-run      Validate options, encrypted artifacts/manifests,
                          age/RPO, passphrase file metadata, and tools; print
                          the plan; do not restore, start a server, create a
                          work dir, or write reports/history.
  --report-json FILE      Write atomic mode-0600 JSON report
                          (schema pgrust-encrypted-pitr-cadence-report-v1).
  --report-markdown FILE  Write atomic mode-0600 Markdown summary.
  --output FILE           Alias for --report-markdown.
  --history-file FILE     Append one fsynced JSONL history record
  --history FILE          (schema pgrust-encrypted-pitr-cadence-history-v1;
                          mode 0600; existing lines preserved).
  -h, --help              Show this help.

Environment: PITR_ENCRYPTED_* variables above (including
PITR_ENCRYPTED_MAC_KEY_FILE, PITR_ENCRYPTED_MAC_KMS_UNWRAP_COMMAND,
PITR_ENCRYPTED_MAC_KMS_ENVELOPE_FILE, PITR_ENCRYPTED_MAC_KEY_ID), PG_BIN,
OPENSSL_BIN, TMPDIR.
The local restore target uses a private 0700 Unix socket and starts postgres
with PGPASSWORD/PGPASSFILE unset; inherited source PGHOST/PGPORT/PGUSER/PGSSLMODE
env (for example from a TLS/SCRAM backup source) does not affect the local
psql checks or restore. The encrypted basebackup may have been captured from a
TLS/SCRAM source via basebackup_crypt.sh libpq env (PGSSLMODE=verify-full,
PGSSLROOTCERT, PGPASSFILE); verification/restore itself connects to no server.

Limits (honest scope):
  - Passphrase encryption is OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000
    iterations) with encrypt-then-MAC HMAC-SHA256 authentication (mac_alg and
    ciphertext_mac in W214/W210 manifests; default MAC key derived from the
    same passphrase file via HMAC-SHA256 domain separation; optional
    independent MAC key file or operator KMS/HSM unwrap hook via W230 v3
    manifests); no AEAD/GCM, no built-in external KMS/HSM client, and no
    automatic key rotation. Legacy unauthenticated manifests are refused.
    Offsite immutable mode is a local mode-0444 directory with append-only
    local manifests (optional chattr +i), not cloud object-lock/WORM or
    remote transport.
  - Native mode (default) is the supported PostgreSQL 18 encrypted PITR path.
    Gated --mode pgrust is experimental/small-scale pgrust-source evidence
    only: production_supported=false, pgrust remains beta, and native
    PostgreSQL 18 remains the production PITR path. Official PG18
    pg_basebackup/pg_verifybackup are still required for the encrypted
    basebackup artifacts created from a pgrust source.
  - Reports/history are local files unless shipped to central logging/alerting;
    the systemd timer is a provided unit, not fired by this script.

Exit codes: 0 PASS, 1 verification/drill failure, 2 usage error, 3 gated.
EOF
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

gate_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf '%s:        Experimental pgrust-source encrypted PITR cadence is NOT production PITR evidence; native PostgreSQL 18 (--mode native) remains the supported production path.\n' "$SCRIPT_NAME" >&2
    printf '%s:        See docs/runbooks/backup-restore-pitr.md section 5.1.3.\n' "$SCRIPT_NAME" >&2
    exit 3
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
    EXPECT_ROWS_TABLES[EXPECT_ROWS_COUNT]=$key
    EXPECT_ROWS_COUNTS[EXPECT_ROWS_COUNT]=$val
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
    if [ "${#VERIFY_SQLS[@]}" -ge 100 ]; then
        usage_error "too many --verify-sql statements (maximum 100)"
    fi
    VERIFY_SQLS[VERIFY_SQL_COUNT]=$1
    VERIFY_SQL_COUNT=$((VERIFY_SQL_COUNT + 1))
}

set_recovery_target() {
    local val=$1
    if [ -z "$val" ]; then
        usage_error "--recovery-target requires a value"
    fi
    if [[ "$val" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
        if [ -n "$TARGET_TIME" ]; then
            usage_error "--recovery-target LSN conflicts with --target-time"
        fi
        TARGET_LSN=$val
    else
        if [ -n "$TARGET_LSN" ]; then
            usage_error "--recovery-target time conflicts with --target-lsn"
        fi
        TARGET_TIME=$val
    fi
}

# --- Parse arguments --------------------------------------------------------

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
        --experimental-pgrust-pitr|--experimental-pgrust)
            EXPERIMENTAL_PGRUST_PITR=1
            shift
            ;;
        --pgrust-bin)
            need_value "$1" "$#"
            PGRUST_BIN=$2
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN=${1#*=}
            shift
            ;;
        --pgrust-sharedir)
            need_value "$1" "$#"
            PGRUST_SHAREDIR=$2
            shift 2
            ;;
        --pgrust-sharedir=*)
            PGRUST_SHAREDIR=${1#*=}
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
        --backup-dir)
            need_value "$1" "$#"
            BACKUP_DIR=$2
            shift 2
            ;;
        --backup-dir=*)
            BACKUP_DIR=${1#*=}
            shift
            ;;
        --label|--basebackup-label)
            need_value "$1" "$#"
            LABEL=$2
            shift 2
            ;;
        --label=*|--basebackup-label=*)
            LABEL=${1#*=}
            shift
            ;;
        --wal-archive-dir|--archive-dir)
            need_value "$1" "$#"
            WAL_ARCHIVE_DIR=$2
            shift 2
            ;;
        --wal-archive-dir=*|--archive-dir=*)
            WAL_ARCHIVE_DIR=${1#*=}
            shift
            ;;
        --wal-manifest-dir)
            need_value "$1" "$#"
            WAL_MANIFEST_DIR=$2
            shift 2
            ;;
        --wal-manifest-dir=*)
            WAL_MANIFEST_DIR=${1#*=}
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
        --offsite-dir|--basebackup-offsite-dir)
            need_value "$1" "$#"
            BASE_OFFSITE_DIR=$2
            shift 2
            ;;
        --offsite-dir=*|--basebackup-offsite-dir=*)
            BASE_OFFSITE_DIR=${1#*=}
            shift
            ;;
        --wal-offsite-dir)
            need_value "$1" "$#"
            WAL_OFFSITE_DIR=$2
            shift 2
            ;;
        --wal-offsite-dir=*)
            WAL_OFFSITE_DIR=${1#*=}
            shift
            ;;
        --offsite-immutable)
            OFFSITE_IMMUTABLE=1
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
        --basebackup-crypt)
            need_value "$1" "$#"
            BASEBACKUP_CRYPT=$2
            shift 2
            ;;
        --basebackup-crypt=*)
            BASEBACKUP_CRYPT=${1#*=}
            shift
            ;;
        --wal-archive-crypt|--wal-crypt)
            need_value "$1" "$#"
            WAL_CRYPT=$2
            shift 2
            ;;
        --wal-archive-crypt=*|--wal-crypt=*)
            WAL_CRYPT=${1#*=}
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
            set_recovery_target "$2"
            shift 2
            ;;
        --recovery-target=*)
            set_recovery_target "${1#*=}"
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
        --verify-only)
            VERIFY_ONLY=1
            shift
            ;;
        --check|--dry-run)
            DRY_RUN=1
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

# --- Validate options -------------------------------------------------------

case "$MODE" in
    native)
        if [ "$EXPERIMENTAL_PGRUST_PITR" -eq 1 ]; then
            usage_error "--experimental-pgrust-pitr requires --mode pgrust (native PG18 encrypted PITR cadence needs no experimental acknowledgement)"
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
            gate_error "--mode pgrust is gated/experimental: pgrust-source encrypted PITR cadence is not production-validated; pass --mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR to run the experimental pgrust-source encrypted PITR cadence"
        fi
        if [ -z "$PGRUST_BIN" ]; then
            usage_error "--mode pgrust requires --pgrust-bin DIR (pgrust artifact bin directory)"
        fi
        ;;
    *) usage_error "--mode must be native or pgrust, got '$MODE'" ;;
esac

if [ -n "$EXPECT_PGRC_PARTS" ] && ! is_uint "$EXPECT_PGRC_PARTS"; then
    usage_error "--expect-pgrc-archive-parts must be a non-negative integer, got '$EXPECT_PGRC_PARTS'"
fi

case "$OFFSITE_IMMUTABLE" in
    1|true|TRUE|yes|YES|on|ON) OFFSITE_IMMUTABLE=1 ;;
    0|false|FALSE|no|NO|off|OFF|'') OFFSITE_IMMUTABLE=0 ;;
    *) usage_error "PITR_ENCRYPTED_OFFSITE_IMMUTABLE must be boolean (0/1)" ;;
esac
if [ "$OFFSITE_IMMUTABLE" -eq 1 ] && [ -z "$BASE_OFFSITE_DIR" ] && [ -z "$WAL_OFFSITE_DIR" ]; then
    usage_error "--offsite-immutable requires --offsite-dir/--basebackup-offsite-dir or --wal-offsite-dir DIR"
fi

[ -n "$BACKUP_DIR" ] || usage_error "missing --backup-dir DIR (or PITR_ENCRYPTED_BACKUP_DIR)"
[ -n "$LABEL" ] || usage_error "missing --label/--basebackup-label NAME (or PITR_ENCRYPTED_BACKUP_LABEL)"
[ -n "$WAL_ARCHIVE_DIR" ] || usage_error "missing --wal-archive-dir DIR (or PITR_ENCRYPTED_WAL_ARCHIVE_DIR)"
[ -n "$PASSPHRASE_FILE" ] || usage_error "missing --passphrase-file FILE (or PITR_ENCRYPTED_PASSPHRASE_FILE)"
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi

if [[ ! "$LABEL" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    usage_error "invalid --label '$LABEL' (expected single path segment matching [A-Za-z0-9][A-Za-z0-9._-]{0,127})"
fi

if ! is_uint "$MAX_AGE_SECONDS"; then
    usage_error "--max-age-seconds must be a non-negative integer, got '$MAX_AGE_SECONDS'"
fi
if ! is_uint "$MAX_RPO_SECONDS"; then
    usage_error "--max-rpo-seconds must be a non-negative integer, got '$MAX_RPO_SECONDS'"
fi
if [ -n "$MAX_RTO_SECONDS" ] && ! is_uint "$MAX_RTO_SECONDS"; then
    usage_error "--max-rto-seconds must be a non-negative integer, got '$MAX_RTO_SECONDS'"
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
if [ -n "$NOW_EPOCH_OVERRIDE" ] && ! is_uint "$NOW_EPOCH_OVERRIDE"; then
    usage_error "--now-epoch must be a non-negative integer, got '$NOW_EPOCH_OVERRIDE'"
fi
NOW_EPOCH=${NOW_EPOCH_OVERRIDE:-$(date +%s)}

if [ -n "$TARGET_TIME" ] && [ -n "$TARGET_LSN" ]; then
    usage_error "--target-time and --target-lsn are mutually exclusive"
fi
if [ -n "$TARGET_TIME" ]; then
    case "$TARGET_TIME" in
        now)
            usage_error "--target-time now is not allowed in cadence (offline restore must not mutate source state); use an explicit timestamp"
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

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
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

NOW_ISO=$(iso_utc_now "$NOW_EPOCH" 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)

parse_iso_epoch() {
    local ts=$1 out
    if out=$(date -u -d "$ts" +%s 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        if out=$(python3 - "$ts" <<'PY' 2>/dev/null
import datetime
import sys

s = sys.argv[1].strip()
try:
    dt = datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")
except ValueError:
    raise SystemExit(1)
dt = dt.replace(tzinfo=datetime.timezone.utc)
print(int(dt.timestamp()))
PY
        ); then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${SERVER_PID:-}" ]; then
        stop_server
    fi
    if [ -n "${TMP_REPORT_JSON:-}" ] && [ -e "$TMP_REPORT_JSON" ]; then
        rm -f -- "$TMP_REPORT_JSON"
    fi
    if [ -n "${TMP_REPORT_MD:-}" ] && [ -e "$TMP_REPORT_MD" ]; then
        rm -f -- "$TMP_REPORT_MD"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    if [ "$WORK_DIR_AUTO" -eq 1 ] && [ "$KEEP_WORK" -eq 0 ] && [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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

oneline() {
    printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/  */ /g' | cut -c1-400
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

# --- Runtime validation and read-only verification --------------------------

resolve_existing_dir() {
    local dir=$1 what=$2 canon
    if [ -L "$dir" ]; then
        printf 'error: %s is a symlink: %s\n' "$what" "$dir"
        return 1
    fi
    if [ ! -d "$dir" ]; then
        printf 'error: %s does not exist or is not a directory: %s\n' "$what" "$dir"
        return 1
    fi
    if [ ! -r "$dir" ]; then
        printf 'error: %s is not readable: %s\n' "$what" "$dir"
        return 1
    fi
    canon=$(cd "$dir" && pwd -P) || {
        printf 'error: cannot resolve %s: %s\n' "$what" "$dir"
        return 1
    }
    printf '%s\n' "$canon"
}

validate_passphrase_file() {
    local file=$1 mode first_line
    if [ -L "$file" ]; then
        printf 'passphrase file is a symlink (refusing): %s\n' "$file"
        return 1
    fi
    if [ ! -e "$file" ]; then
        printf 'passphrase file does not exist: %s\n' "$file"
        return 1
    fi
    if [ ! -f "$file" ]; then
        printf 'passphrase file is not a regular file: %s\n' "$file"
        return 1
    fi
    if [ ! -r "$file" ]; then
        printf 'passphrase file is not readable: %s\n' "$file"
        return 1
    fi
    IFS= read -r first_line < "$file" || true
    if [ -z "${first_line:-}" ]; then
        unset first_line
        printf 'passphrase file first line is empty: %s\n' "$file"
        return 1
    fi
    unset first_line
    mode=$(file_mode "$file" 2>/dev/null || true)
    case "$mode" in
        ''|*[!0-7]*)
            printf 'cannot determine passphrase file permissions: %s\n' "$file"
            return 1
            ;;
    esac
    if [ $((8#$mode & 8#077)) -ne 0 ]; then
        printf 'passphrase file permissions are %s (must be owner-only such as 0600; group/world access refused): %s\n' "$mode" "$file"
        return 1
    fi
    return 0
}

try_resolve_tool() {
    local tool=$1 path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            printf 'required tool %s not found or not executable at %s (use --pg-bin/PG_BIN with official PostgreSQL 18 binaries; pgrust release tarballs do not ship these tools)\n' "$tool" "$path"
            return 1
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            printf 'required tool %s not found on PATH (install official PostgreSQL 18 binaries or set --pg-bin/PG_BIN)\n' "$tool"
            return 1
        fi
        printf '%s\n' "$path"
    fi
}

check_tool_major18() {
    local label=$1 tool=$2 version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        printf 'failed to run %s --version for %s\n' "$tool" "$label"
        return 1
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -z "$major" ]; then
        printf 'cannot parse PostgreSQL major version for %s: %s\n' "$label" "$version_line"
        return 1
    fi
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        printf '%s must be PostgreSQL %s (found major %s: %s)\n' "$label" "$REQUIRED_PG_MAJOR" "$major" "$version_line"
        return 1
    fi
    return 0
}

ns_dir() {
    local dir=$1 what=$2 resolved
    if ! resolved=$(resolve_existing_dir "$dir" "$what"); then
        fail_check "$what" "$resolved"
        return 1
    fi
    printf '%s\n' "$resolved"
    return 0
}

resolve_pgrust_artifact() {
    [ "$MODE" = pgrust ] || return 0
    PGRUST_ARTIFACT_OK=0
    if [ ! -d "$PGRUST_BIN" ]; then
        fail_check "pgrust-bin" "pgrust artifact directory does not exist: $PGRUST_BIN"
        TOOL_OK=0
        return 0
    fi
    PGRUST_BIN_RESOLVED=$(cd "$PGRUST_BIN" && pwd -P) || {
        fail_check "pgrust-bin" "cannot resolve pgrust artifact directory: $PGRUST_BIN"
        TOOL_OK=0
        return 0
    }
    local ppostgres="$PGRUST_BIN_RESOLVED/postgres" ppsql="$PGRUST_BIN_RESOLVED/psql"
    local pver="" ppsqlver="" pmajor="" ppsqlmajor="" share=""
    if [ ! -x "$ppostgres" ]; then
        fail_check "pgrust-bin" "pgrust artifact is missing executable postgres: $ppostgres"
        TOOL_OK=0
        return 0
    fi
    if [ ! -x "$ppsql" ]; then
        fail_check "pgrust-bin" "pgrust artifact is missing executable psql: $ppsql"
        TOOL_OK=0
        return 0
    fi
    if ! pver=$("$ppostgres" --version 2>/dev/null); then
        fail_check "pgrust-bin" "failed to run pgrust postgres --version: $ppostgres"
        TOOL_OK=0
        return 0
    fi
    case "$pver" in
        *pgrust*|*PGRUST*) ;;
        *)
            fail_check "pgrust-bin" "artifact mismatch: pgrust postgres must report pgrust, got: $pver"
            TOOL_OK=0
            return 0
            ;;
    esac
    pmajor=$(printf '%s\n' "$pver" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$pmajor" != "$REQUIRED_PG_MAJOR" ]; then
        fail_check "pgrust-bin" "artifact mismatch: pgrust postgres must be PostgreSQL 18 compatible (major 18), got: $pver"
        TOOL_OK=0
        return 0
    fi
    if ! ppsqlver=$("$ppsql" --version 2>/dev/null); then
        fail_check "pgrust-bin" "failed to run pgrust psql --version: $ppsql"
        TOOL_OK=0
        return 0
    fi
    case "$ppsqlver" in
        *pgrust*|*PGRUST*) ;;
        *)
            fail_check "pgrust-bin" "artifact mismatch: pgrust psql must report pgrust, got: $ppsqlver"
            TOOL_OK=0
            return 0
            ;;
    esac
    ppsqlmajor=$(printf '%s\n' "$ppsqlver" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$ppsqlmajor" != "$REQUIRED_PG_MAJOR" ]; then
        fail_check "pgrust-bin" "artifact mismatch: pgrust psql must be PostgreSQL 18 compatible (major 18), got: $ppsqlver"
        TOOL_OK=0
        return 0
    fi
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
        TOOL_OK=0
        return 0
    fi
    PGRUST_SHAREDIR_RESOLVED=$(cd "$share" && pwd -P) || {
        fail_check "pgrust-sharedir" "cannot resolve pgrust share tree: $share"
        TOOL_OK=0
        return 0
    }
    if [ ! -f "$PGRUST_SHAREDIR_RESOLVED/postgres.bki" ]; then
        fail_check "pgrust-sharedir" "pgrust share tree is missing postgres.bki: $PGRUST_SHAREDIR_RESOLVED"
        TOOL_OK=0
        return 0
    fi
    if [ ! -d "$PGRUST_SHAREDIR_RESOLVED/timezone" ]; then
        fail_check "pgrust-sharedir" "pgrust share tree is missing timezone/: $PGRUST_SHAREDIR_RESOLVED"
        TOOL_OK=0
        return 0
    fi
    PGRUST_POSTGRES_BIN=$ppostgres
    PGRUST_PSQL_BIN=$ppsql
    TARGET_POSTGRES_BIN=$PGRUST_POSTGRES_BIN
    TARGET_PSQL_BIN=$PGRUST_PSQL_BIN
    PGRUST_TZDIR_RESOLVED="$PGRUST_SHAREDIR_RESOLVED/timezone"
    PGRUST_ARTIFACT_VERSION=$pver
    PGRUST_ARTIFACT_OK=1
    pass_check "pgrust-bin" "pgrust artifact validated: $pver (psql: $ppsqlver; share: $PGRUST_SHAREDIR_RESOLVED via $PGRUST_SHAREDIR_SOURCE)"
    PG_CHECKSUMS_BIN=""
    PG_CHECKSUMS_KIND=""
    if [ -x "$PGRUST_BIN_RESOLVED/pg_checksums" ]; then
        PG_CHECKSUMS_BIN="$PGRUST_BIN_RESOLVED/pg_checksums"
        PG_CHECKSUMS_KIND="pgrust"
    elif [ -n "$PG_BIN" ] && [ -x "${PG_BIN%/}/pg_checksums" ]; then
        PG_CHECKSUMS_BIN="${PG_BIN%/}/pg_checksums"
        PG_CHECKSUMS_KIND="official"
    elif command -v pg_checksums >/dev/null 2>&1; then
        PG_CHECKSUMS_BIN=$(command -v pg_checksums)
        PG_CHECKSUMS_KIND="official"
    else
        if [ "$VERIFY_ONLY" -eq 1 ]; then
            pass_check "pg-checksums" "pg_checksums not resolved for --verify-only (no restore/checksum run); full pgrust drill requires pgrust or official PG18 pg_checksums"
            return 0
        fi
        fail_check "pg-checksums" "required pg_checksums not found in pgrust artifact ($PGRUST_BIN_RESOLVED/pg_checksums) or official PG18 --pg-bin/PATH"
        TOOL_OK=0
        return 0
    fi
    if ! check_tool_major18 pg_checksums "$PG_CHECKSUMS_BIN"; then
        local cver=""
        cver=$("$PG_CHECKSUMS_BIN" --version 2>/dev/null || true)
        fail_check "pg-checksums" "pg_checksums must be PostgreSQL 18 (kind=$PG_CHECKSUMS_KIND: $cver)"
        TOOL_OK=0
        return 0
    fi
    pass_check "pg-checksums" "pg_checksums resolved for recovered pgrust target: $PG_CHECKSUMS_BIN (kind=$PG_CHECKSUMS_KIND)"
    return 0
}

validate_inputs_and_verify() {
    local out errmsg
    info "verifying encrypted basebackup and WAL archive inputs (read-only)"

    if [ -n "$PG_BIN" ] && [ ! -d "$PG_BIN" ]; then
        fail_check "pg-bin" "--pg-bin directory does not exist: $PG_BIN"
        TOOL_OK=0
    else
        if out=$(try_resolve_tool pg_verifybackup); then
            PG_VERIFYBACKUP_BIN=$out
        else
            fail_check "pg-verifybackup" "$out"
            TOOL_OK=0
        fi
        if [ -n "$PG_VERIFYBACKUP_BIN" ] && [ "$TOOL_OK" -eq 1 ]; then
            if ! errmsg=$(check_tool_major18 pg_verifybackup "$PG_VERIFYBACKUP_BIN"); then
                fail_check "pg-verifybackup" "$errmsg"
                TOOL_OK=0
            fi
        fi
        if [ "$MODE" = native ]; then
            if out=$(try_resolve_tool psql); then
                PG_PSQL_BIN=$out
            else
                fail_check "psql" "$out"
                TOOL_OK=0
            fi
            if [ -n "$PG_PSQL_BIN" ] && [ "$TOOL_OK" -eq 1 ]; then
                if ! errmsg=$(check_tool_major18 psql "$PG_PSQL_BIN"); then
                    fail_check "psql" "$errmsg"
                    TOOL_OK=0
                fi
            fi
            if out=$(try_resolve_tool postgres); then
                PG_POSTGRES_BIN=$out
            else
                fail_check "postgres" "$out"
                TOOL_OK=0
            fi
            if [ -n "$PG_POSTGRES_BIN" ] && [ "$TOOL_OK" -eq 1 ]; then
                if ! errmsg=$(check_tool_major18 postgres "$PG_POSTGRES_BIN"); then
                    fail_check "postgres" "$errmsg"
                    TOOL_OK=0
                fi
            fi
        fi
    fi
    if [ "$TOOL_OK" -eq 1 ]; then
        if [ "$MODE" = pgrust ]; then
            pass_check "pg-tools" "official PostgreSQL 18 pg_verifybackup resolved: pg_verifybackup=$PG_VERIFYBACKUP_BIN (pgrust target uses pgrust artifact binaries)"
        else
            pass_check "pg-tools" "official PostgreSQL 18 tools resolved: pg_verifybackup=$PG_VERIFYBACKUP_BIN psql=$PG_PSQL_BIN postgres=$PG_POSTGRES_BIN"
        fi
    fi
    if [ "$MODE" = native ]; then
        TARGET_POSTGRES_BIN=$PG_POSTGRES_BIN
        TARGET_PSQL_BIN=$PG_PSQL_BIN
    else
        resolve_pgrust_artifact
    fi

    if [ ! -f "$BASEBACKUP_CRYPT" ] || [ ! -r "$BASEBACKUP_CRYPT" ]; then
        fail_check "basebackup-crypt-script" "basebackup_crypt.sh is missing or unreadable: $BASEBACKUP_CRYPT"
        TOOL_OK=0
    fi
    if [ ! -f "$WAL_CRYPT" ] || [ ! -r "$WAL_CRYPT" ]; then
        fail_check "wal-archive-crypt-script" "wal_archive_crypt.sh is missing or unreadable: $WAL_CRYPT"
        TOOL_OK=0
    fi

    if errmsg=$(validate_passphrase_file "$PASSPHRASE_FILE"); then
        pass_check "passphrase-file" "passphrase file configured (owner-only, mode/type validated; value not read into logs/argv)"
    else
        fail_check "passphrase-file" "$errmsg"
    fi
    if [ -n "$MAC_KEY_FILE" ]; then
        if mac_key_validate_file "$MAC_KEY_FILE"; then
            pass_check "mac-key-file" "independent MAC key file validated (owner-only, >=32 raw bytes; value not read into logs/argv)"
        else
            fail_check "mac-key-file" "$MAC_KEY_ERROR"
        fi
    elif [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
        if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
            if [ -L "$MAC_KMS_ENVELOPE_FILE" ] || [ ! -f "$MAC_KMS_ENVELOPE_FILE" ] || [ ! -r "$MAC_KMS_ENVELOPE_FILE" ]; then
                fail_check "mac-kms-envelope-file" "MAC KMS envelope file is missing, unreadable, or a symlink: $MAC_KMS_ENVELOPE_FILE"
            else
                pass_check "mac-kms-config" "independent MAC KMS/HSM unwrap hook configured (envelope file validated; command value not logged)"
            fi
        else
            pass_check "mac-kms-config" "independent MAC KMS/HSM unwrap hook configured (key bytes never logged)"
        fi
    fi

    if out=$(ns_dir "$BACKUP_DIR" "backup-dir"); then
        BACKUP_DIR_RESOLVED=$out
    fi
    if out=$(ns_dir "$WAL_ARCHIVE_DIR" "wal-archive-dir"); then
        WAL_ARCHIVE_DIR_RESOLVED=$out
    fi
    if [ -n "$WAL_MANIFEST_DIR" ]; then
        if out=$(ns_dir "$WAL_MANIFEST_DIR" "wal-manifest-dir"); then
            WAL_MANIFEST_DIR_RESOLVED=$out
        fi
    fi
    if [ -n "$BASE_OFFSITE_DIR" ]; then
        if out=$(ns_dir "$BASE_OFFSITE_DIR" "basebackup-offsite-dir"); then
            BASE_OFFSITE_DIR_RESOLVED=$out
        fi
    fi
    if [ -n "$WAL_OFFSITE_DIR" ]; then
        if out=$(ns_dir "$WAL_OFFSITE_DIR" "wal-offsite-dir"); then
            WAL_OFFSITE_DIR_RESOLVED=$out
        fi
    fi
    if [ -n "$BASE_OFFSITE_DIR_RESOLVED" ] && [ -n "$WAL_OFFSITE_DIR_RESOLVED" ] && [ "$BASE_OFFSITE_DIR_RESOLVED" = "$WAL_OFFSITE_DIR_RESOLVED" ]; then
        fail_check "offsite-dir" "basebackup offsite dir and WAL offsite dir must differ (helper layouts cannot share one root): $BASE_OFFSITE_DIR_RESOLVED"
    fi

    if [ -n "$BACKUP_DIR_RESOLVED" ] && [ -n "$LABEL" ]; then
        BASE_MANIFEST="$BACKUP_DIR_RESOLVED/$LABEL/basebackup-manifest.tsv"
    fi
    if [ -n "$WAL_MANIFEST_DIR_RESOLVED" ]; then
        WAL_MANIFEST_FILE="$WAL_MANIFEST_DIR_RESOLVED/wal-archive-manifest.tsv"
    elif [ -n "$WAL_ARCHIVE_DIR_RESOLVED" ]; then
        WAL_MANIFEST_FILE="$WAL_ARCHIVE_DIR_RESOLVED/wal-archive-manifest.tsv"
    fi

    # 1. basebackup_crypt.sh verify (fail closed, read-only)
    if [ -n "$BACKUP_DIR_RESOLVED" ] && [ -f "$BASEBACKUP_CRYPT" ] && [ -r "$BASEBACKUP_CRYPT" ]; then
        local bargs=(verify --backup-dir "$BACKUP_DIR_RESOLVED" --label "$LABEL" --passphrase-file "$PASSPHRASE_FILE")
        if [ -n "$MAC_KEY_FILE" ]; then
            bargs+=(--mac-key-file "$MAC_KEY_FILE")
        fi
        if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            bargs+=(--mac-kms-unwrap-command "$MAC_KMS_UNWRAP_COMMAND")
        fi
        if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
            bargs+=(--mac-kms-envelope-file "$MAC_KMS_ENVELOPE_FILE")
        fi
        if [ -n "$MAC_KEY_ID_OPT" ]; then
            bargs+=(--mac-key-id "$MAC_KEY_ID_OPT")
        fi
        if [ -n "$BASE_OFFSITE_DIR_RESOLVED" ]; then
            bargs+=(--offsite-dir "$BASE_OFFSITE_DIR_RESOLVED")
            if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
                bargs+=(--offsite-immutable)
            fi
        fi
        if out=$("$BASEBACKUP_CRYPT" "${bargs[@]}" 2>&1); then
            BASE_VERIFY_OK=1
            BASE_VERIFY_DETAIL=$(oneline "$out")
            pass_check "basebackup-verify" "basebackup_crypt.sh verify OK: $(oneline "$(printf '%s\n' "$out" | tail -n 1)")"
        else
            BASE_VERIFY_DETAIL=$(oneline "$out")
            fail_check "basebackup-verify" "basebackup_crypt.sh verify failed: $BASE_VERIFY_DETAIL"
        fi
    fi

    # 2. wal_archive_crypt.sh verify (fail closed, read-only)
    if [ -n "$WAL_ARCHIVE_DIR_RESOLVED" ] && [ -f "$WAL_CRYPT" ] && [ -r "$WAL_CRYPT" ]; then
        local wargs=(verify --archive-dir "$WAL_ARCHIVE_DIR_RESOLVED" --passphrase-file "$PASSPHRASE_FILE")
        if [ -n "$MAC_KEY_FILE" ]; then
            wargs+=(--mac-key-file "$MAC_KEY_FILE")
        fi
        if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            wargs+=(--mac-kms-unwrap-command "$MAC_KMS_UNWRAP_COMMAND")
        fi
        if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
            wargs+=(--mac-kms-envelope-file "$MAC_KMS_ENVELOPE_FILE")
        fi
        if [ -n "$MAC_KEY_ID_OPT" ]; then
            wargs+=(--mac-key-id "$MAC_KEY_ID_OPT")
        fi
        if [ -n "$WAL_MANIFEST_DIR_RESOLVED" ]; then
            wargs+=(--manifest-dir "$WAL_MANIFEST_DIR_RESOLVED")
        fi
        if [ -n "$WAL_OFFSITE_DIR_RESOLVED" ]; then
            wargs+=(--offsite-dir "$WAL_OFFSITE_DIR_RESOLVED")
            if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
                wargs+=(--offsite-immutable)
            fi
        fi
        if out=$("$WAL_CRYPT" "${wargs[@]}" 2>&1); then
            WAL_VERIFY_OK=1
            WAL_VERIFY_DETAIL=$(oneline "$out")
            pass_check "wal-archive-verify" "wal_archive_crypt.sh verify OK: $(oneline "$(printf '%s\n' "$out" | tail -n 1)")"
        else
            WAL_VERIFY_DETAIL=$(oneline "$out")
            fail_check "wal-archive-verify" "wal_archive_crypt.sh verify failed: $WAL_VERIFY_DETAIL"
        fi
    fi

    # 3. Parse manifests and enforce age / RPO thresholds.
    if [ -n "$BASE_MANIFEST" ] && [ -f "$BASE_MANIFEST" ] && [ -r "$BASE_MANIFEST" ]; then
        if parse_basebackup_manifest "$BASE_MANIFEST"; then
            local age_epoch
            if ! age_epoch=$(parse_iso_epoch "$BASE_RECORDED_AT"); then
                fail_check "basebackup-age" "cannot parse basebackup manifest recorded_at_utc '$BASE_RECORDED_AT'"
            else
                BASE_RECORDED_EPOCH=$age_epoch
                BASE_AGE_SECONDS=$((NOW_EPOCH - BASE_RECORDED_EPOCH))
                BASE_STALE=0
                BASE_FUTURE=0
                BASE_AGE_OK=0
                if [ "$BASE_AGE_SECONDS" -lt 0 ]; then
                    BASE_FUTURE=1
                    fail_check "basebackup-age" "basebackup recorded_at_utc is in the future (epoch=$BASE_RECORDED_EPOCH now=$NOW_EPOCH)"
                elif [ "$BASE_AGE_SECONDS" -gt "$MAX_AGE_SECONDS" ]; then
                    BASE_STALE=1
                    fail_check "basebackup-age" "basebackup age ${BASE_AGE_SECONDS}s exceeds max_age_seconds=${MAX_AGE_SECONDS}s (recorded_at_utc=$BASE_RECORDED_AT)"
                else
                    BASE_AGE_OK=1
                    pass_check "basebackup-age" "basebackup age ${BASE_AGE_SECONDS}s <= max_age_seconds=${MAX_AGE_SECONDS}s (recorded_at_utc=$BASE_RECORDED_AT)"
                fi
            fi
        else
            fail_check "basebackup-manifest" "$PARSE_ERROR"
        fi
    else
        fail_check "basebackup-manifest" "basebackup manifest unavailable: ${BASE_MANIFEST:-unknown}"
    fi

    if [ -n "$WAL_MANIFEST_FILE" ] && [ -f "$WAL_MANIFEST_FILE" ] && [ -r "$WAL_MANIFEST_FILE" ]; then
        if parse_wal_manifest "$WAL_MANIFEST_FILE"; then
            if [ "$WAL_SEGMENT_COUNT" -lt 1 ]; then
                fail_check "wal-rpo" "WAL archive manifest has no completed 24-hex WAL segment records: $WAL_MANIFEST_FILE"
            elif [ -z "$WAL_NEWEST_EPOCH" ]; then
                fail_check "wal-rpo" "cannot determine newest WAL archive manifest timestamp: $WAL_MANIFEST_FILE"
            else
                WAL_RPO_SECONDS=$((NOW_EPOCH - WAL_NEWEST_EPOCH))
                WAL_STALE=0
                WAL_FUTURE=0
                WAL_RPO_OK=0
                if [ "$WAL_RPO_SECONDS" -lt 0 ]; then
                    WAL_FUTURE=1
                    fail_check "wal-rpo" "newest WAL archive manifest entry is in the future (entry=$WAL_NEWEST_ENTRY epoch=$WAL_NEWEST_EPOCH now=$NOW_EPOCH)"
                elif [ "$WAL_RPO_SECONDS" -gt "$MAX_RPO_SECONDS" ]; then
                    WAL_STALE=1
                    fail_check "wal-rpo" "WAL archive RPO ${WAL_RPO_SECONDS}s exceeds max_rpo_seconds=${MAX_RPO_SECONDS}s (newest=$WAL_NEWEST_ENTRY received_at_utc=$WAL_NEWEST_RECEIVED_AT)"
                else
                    WAL_RPO_OK=1
                    pass_check "wal-rpo" "WAL archive RPO ${WAL_RPO_SECONDS}s <= max_rpo_seconds=${MAX_RPO_SECONDS}s (entries=$WAL_ENTRY_COUNT segments=$WAL_SEGMENT_COUNT newest=$WAL_NEWEST_ENTRY received_at_utc=$WAL_NEWEST_RECEIVED_AT)"
                fi
            fi
            if [ "$MODE" = pgrust ]; then
                pass_check "pgrust-pgrc-parts" "pgrust-source WAL archive .pgrc parts structurally validated: count=$WAL_PGRC_COUNT bytes=$WAL_PGRC_BYTES"
                if [ -n "$EXPECT_PGRC_PARTS" ]; then
                    if [ "$WAL_PGRC_COUNT" -ne "$EXPECT_PGRC_PARTS" ]; then
                        fail_check "pgrust-pgrc-parts-expected" "by-reference .pgrc archive part count mismatch: expected=$EXPECT_PGRC_PARTS found=$WAL_PGRC_COUNT"
                    else
                        pass_check "pgrust-pgrc-parts-expected" "pgrust-source WAL archive .pgrc part count matches --expect-pgrc-archive-parts=$EXPECT_PGRC_PARTS (bytes=$WAL_PGRC_BYTES)"
                    fi
                fi
            fi
        else
            fail_check "wal-manifest" "$PARSE_ERROR"
        fi
    else
        fail_check "wal-manifest" "WAL archive manifest unavailable: ${WAL_MANIFEST_FILE:-unknown}"
    fi

    # 4. Enforce MAC key source/id consistency across artifacts and config.
    if [ -n "$BASE_MAC_SOURCE" ] && [ -n "$WAL_MAC_SOURCE" ]; then
        if [ "$BASE_MAC_SOURCE" != "$WAL_MAC_SOURCE" ] || [ "$BASE_MAC_ID" != "$WAL_MAC_ID" ]; then
            fail_check "mac-key-consistency" "basebackup MAC key (source=$BASE_MAC_SOURCE id=$BASE_MAC_ID) and WAL archive MAC key (source=$WAL_MAC_SOURCE id=$WAL_MAC_ID) do not match"
        else
            pass_check "mac-key-consistency" "basebackup and WAL archive MAC metadata agree (mac_key_source=$BASE_MAC_SOURCE mac_key_id=$BASE_MAC_ID)"
        fi
        local configured_source=derived configured_id=""
        if [ -n "$MAC_KEY_FILE" ] || [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            configured_source=independent
        fi
        if [ -n "$MAC_KEY_FILE" ] && [ -f "$MAC_KEY_FILE" ] && [ -r "$MAC_KEY_FILE" ]; then
            if configured_id=$(mac_key_compute_id "$MAC_KEY_FILE" "$MAC_KEY_ID_OPT"); then
                :
            else
                configured_id=""
                fail_check "mac-key-file" "$MAC_KEY_ERROR"
            fi
        elif [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            configured_id=$MAC_KEY_ID_OPT
        fi
        if [ "$BASE_MAC_SOURCE" = independent ]; then
            if [ "$configured_source" != independent ]; then
                fail_check "mac-key-source" "artifacts require an independent MAC key (mac_key_id=$BASE_MAC_ID) but no --mac-key-file/--mac-kms-unwrap-command is configured"
            elif [ -n "$configured_id" ] && [ "$configured_id" != "$BASE_MAC_ID" ]; then
                fail_check "mac-key-id" "MAC key id mismatch: configured/resolved '$configured_id' does not match manifest mac_key_id '$BASE_MAC_ID'"
            else
                pass_check "mac-key-auth" "encrypt-then-MAC authenticated with independent MAC key (mac_alg=hmac-sha256 mac_key_source=independent mac_key_id=$BASE_MAC_ID)"
            fi
        else
            if [ "$configured_source" = independent ]; then
                fail_check "mac-key-source" "artifacts use derived MAC key (mac_key_source=derived) but an independent MAC key was configured; refusing key-source mismatch"
            else
                pass_check "mac-key-auth" "encrypt-then-MAC authenticated with derived MAC key (mac_alg=hmac-sha256 mac_key_source=derived mac_key_id=none)"
            fi
        fi
    fi

    if [ "$VERIFY_ONLY" -eq 0 ] && [ "$ERROR_COUNT" -eq 0 ]; then
        if ! select_recovery_target; then
            fail_check "drill-target" "$SELECT_TARGET_ERROR"
        fi
    fi
}

parse_basebackup_manifest() {
    local manifest=$1 first_line line rec label stored enc key state mac_alg cmac mac_source mac_id
    local tab=$'\t' count=0 re re_v3 fmt_version
    BASE_MAC_SOURCE=""
    BASE_MAC_ID=""
    if [ -L "$manifest" ]; then
        PARSE_ERROR="basebackup manifest is a symlink: $manifest"
        return 1
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        PARSE_ERROR="basebackup manifest is not a readable regular file: $manifest"
        return 1
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=pgrust-basebackup-manifest-v2")
            fmt_version=2
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=pgrust-basebackup-manifest-v3")
            fmt_version=3
            re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            PARSE_ERROR="invalid basebackup manifest header (expected # format=pgrust-basebackup-manifest-v2 or v3): $manifest"
            return 1
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$fmt_version" -eq 3 ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                PARSE_ERROR="invalid basebackup manifest record in $manifest"
                return 1
            fi
        elif [[ ! "$line" =~ $re ]]; then
            PARSE_ERROR="invalid basebackup manifest record in $manifest"
            return 1
        fi
        rec=${BASH_REMATCH[1]}
        label=${BASH_REMATCH[2]}
        stored=${BASH_REMATCH[3]}
        enc=${BASH_REMATCH[9]}
        key=${BASH_REMATCH[10]}
        state=${BASH_REMATCH[11]}
        mac_alg=${BASH_REMATCH[12]}
        cmac=${BASH_REMATCH[13]}
        if [ "$fmt_version" -eq 3 ]; then
            mac_source=${BASH_REMATCH[14]}
            mac_id=${BASH_REMATCH[15]}
            if ! mac_key_validate_meta "$mac_source" "$mac_id"; then
                PARSE_ERROR="$MAC_KEY_ERROR in basebackup manifest $manifest"
                return 1
            fi
            mac_source=$MAC_KEY_META_SOURCE
            mac_id=$MAC_KEY_META_ID
        else
            mac_source=derived
            mac_id=none
        fi
        BASE_MAC_SOURCE=$mac_source
        BASE_MAC_ID=$mac_id
        count=$((count + 1))
        if [ "$count" -gt 1 ]; then
            PARSE_ERROR="basebackup manifest must contain exactly one record: $manifest"
            return 1
        fi
        if [ "$label" != "$LABEL" ]; then
            PARSE_ERROR="basebackup manifest label $label does not match expected $LABEL"
            return 1
        fi
        if [ "$stored" != "basebackup.tar.enc" ]; then
            PARSE_ERROR="unexpected stored_name in basebackup manifest: $stored"
            return 1
        fi
        if [ "$enc" != "openssl-aes-256-cbc" ] || [ "$key" != "none" ] || [ "$state" != "verified" ]; then
            PARSE_ERROR="unsupported encryption/key/status in basebackup manifest (expected openssl-aes-256-cbc/none/verified)"
            return 1
        fi
        if [ "$mac_alg" != "hmac-sha256" ] || [[ ! "$cmac" =~ ^[0-9a-fA-F]{64}$ ]]; then
            PARSE_ERROR="missing/unsupported mac_alg or ciphertext_mac in basebackup manifest"
            return 1
        fi
        if [[ ! "$rec" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            PARSE_ERROR="invalid recorded_at_utc in basebackup manifest: $rec"
            return 1
        fi
        BASE_RECORDED_AT=$rec
    done < "$manifest"
    if [ "$count" -ne 1 ]; then
        PARSE_ERROR="basebackup manifest must contain exactly one record (found $count): $manifest"
        return 1
    fi
    return 0
}

parse_wal_manifest() {
    local manifest=$1 first_line line tab=$'\t' re re_v3 fmt_version
    local received name stored enc key state mac_alg cmac mac_source mac_id
    local count=0 segs=0 pgrc=0
    local plain_bytes pgrc_bytes=0
    local epoch newest_epoch="" newest_name="" newest_received=""
    WAL_ENTRY_COUNT=0
    WAL_SEGMENT_COUNT=0
    WAL_PGRC_COUNT=0
    WAL_PGRC_BYTES=0
    WAL_PGRC_NAMES=()
    WAL_MAC_SOURCE=""
    WAL_MAC_ID=""
    if [ -L "$manifest" ]; then
        PARSE_ERROR="WAL archive manifest is a symlink: $manifest"
        return 1
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        PARSE_ERROR="WAL archive manifest is not a readable regular file: $manifest"
        return 1
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=pgrust-wal-archive-manifest-v2")
            fmt_version=2
            re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        "# format=pgrust-wal-archive-manifest-v3")
            fmt_version=3
            re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
            ;;
        *)
            PARSE_ERROR="invalid WAL archive manifest header (expected # format=pgrust-wal-archive-manifest-v2 or v3): $manifest"
            return 1
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$fmt_version" -eq 3 ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                PARSE_ERROR="invalid WAL archive manifest record in $manifest"
                return 1
            fi
        elif [[ ! "$line" =~ $re ]]; then
            PARSE_ERROR="invalid WAL archive manifest record in $manifest"
            return 1
        fi
        received=${BASH_REMATCH[1]}
        name=${BASH_REMATCH[2]}
        stored=${BASH_REMATCH[3]}
        plain_bytes=${BASH_REMATCH[5]}
        enc=${BASH_REMATCH[8]}
        key=${BASH_REMATCH[9]}
        state=${BASH_REMATCH[10]}
        mac_alg=${BASH_REMATCH[11]}
        cmac=${BASH_REMATCH[12]}
        if [ "$fmt_version" -eq 3 ]; then
            mac_source=${BASH_REMATCH[13]}
            mac_id=${BASH_REMATCH[14]}
            if ! mac_key_validate_meta "$mac_source" "$mac_id"; then
                PARSE_ERROR="$MAC_KEY_ERROR in WAL archive manifest for $name"
                return 1
            fi
            mac_source=$MAC_KEY_META_SOURCE
            mac_id=$MAC_KEY_META_ID
        else
            mac_source=derived
            mac_id=none
        fi
        if [ -z "$WAL_MAC_SOURCE" ]; then
            WAL_MAC_SOURCE=$mac_source
            WAL_MAC_ID=$mac_id
        elif [ "$WAL_MAC_SOURCE" != "$mac_source" ] || [ "$WAL_MAC_ID" != "$mac_id" ]; then
            PARSE_ERROR="mixed MAC key source/id records in WAL archive manifest for $name"
            return 1
        fi
        if [[ ! "$received" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            PARSE_ERROR="invalid received_at_utc in WAL archive manifest: $received"
            return 1
        fi
        if [ "$stored" != "${name}.enc" ] || [ "$enc" != "openssl-aes-256-cbc" ] || [ "$key" != "none" ] || [ "$state" != "verified" ]; then
            PARSE_ERROR="unsupported record metadata in WAL archive manifest for $name"
            return 1
        fi
        if [ "$mac_alg" != "hmac-sha256" ] || [[ ! "$cmac" =~ ^[0-9a-fA-F]{64}$ ]]; then
            PARSE_ERROR="missing/unsupported mac_alg or ciphertext_mac in WAL archive manifest for $name"
            return 1
        fi
        if ! epoch=$(parse_iso_epoch "$received"); then
            PARSE_ERROR="cannot parse received_at_utc in WAL archive manifest: $received"
            return 1
        fi
        count=$((count + 1))
        if [[ "$name" =~ ^[0-9A-F]{24}$ ]]; then
            segs=$((segs + 1))
        elif [[ "$name" =~ ^[0-9A-F]{24}\.[0-9A-F]{8}\.pgrc$ ]]; then
            pgrc=$((pgrc + 1))
            WAL_PGRC_NAMES[pgrc - 1]=$name
            pgrc_bytes=$((pgrc_bytes + plain_bytes))
        elif [[ "$name" == *pgrc* ]]; then
            PARSE_ERROR="malformed pgrust .pgrc archive part name in WAL archive manifest: $name"
            return 1
        fi
        if [ -z "$newest_epoch" ] || [ "$epoch" -gt "$newest_epoch" ]; then
            newest_epoch=$epoch
            newest_name=$name
            newest_received=$received
        fi
    done < "$manifest"
    if [ "$count" -lt 1 ]; then
        PARSE_ERROR="WAL archive manifest has no records: $manifest"
        return 1
    fi
    WAL_ENTRY_COUNT=$count
    WAL_SEGMENT_COUNT=$segs
    WAL_PGRC_COUNT=$pgrc
    WAL_PGRC_BYTES=$pgrc_bytes
    WAL_NEWEST_ENTRY=$newest_name
    WAL_NEWEST_RECEIVED_AT=$newest_received
    WAL_NEWEST_EPOCH=$newest_epoch
    return 0
}

select_recovery_target() {
    SELECT_TARGET_ERROR=""
    DRILL_TARGET_TIMELINE=$TARGET_TIMELINE
    if [ -n "$TARGET_TIME" ]; then
        DRILL_TARGET_MODE="time"
        DRILL_TARGET_TIME=$TARGET_TIME
        DRILL_TARGET_LSN=""
        DRILL_TARGET_ARG_VALUE=$TARGET_TIME
    elif [ -n "$TARGET_LSN" ]; then
        DRILL_TARGET_MODE="lsn"
        DRILL_TARGET_LSN=$TARGET_LSN
        DRILL_TARGET_TIME=""
        DRILL_TARGET_ARG_VALUE=$TARGET_LSN
    else
        DRILL_TARGET_MODE="latest"
        if [ -z "$WAL_NEWEST_EPOCH" ]; then
            SELECT_TARGET_ERROR="cannot derive latest recovery target without WAL archive manifest timestamp"
            return 1
        fi
        local target_epoch=$((WAL_NEWEST_EPOCH + 1))
        if [ "$target_epoch" -gt "$NOW_EPOCH" ]; then
            target_epoch=$NOW_EPOCH
        fi
        DRILL_TARGET_TIME=$(utc_datetime "$target_epoch" 2>/dev/null || true)
        if [ -z "$DRILL_TARGET_TIME" ]; then
            SELECT_TARGET_ERROR="cannot format default latest recovery target timestamp"
            return 1
        fi
        DRILL_TARGET_LSN=""
        DRILL_TARGET_ARG_VALUE=$DRILL_TARGET_TIME
    fi
    return 0
}

# Run read-only validation/verification.
if ! validate_inputs_and_verify; then
    true
fi

# --- Planning / dry-run -----------------------------------------------------

if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$ERROR_COUNT" -eq 0 ] && [ "$TOOL_OK" -eq 1 ]; then
        if [ "$DRILL_REQUESTED" -eq 1 ]; then
            if [ "$MODE" = pgrust ]; then
                pass_check "dry-run-plan" "experimental pgrust-source encrypted artifact/archive/RPO verification plus gated pgrust target restore + encrypted WAL PITR recovery with pg_checksums (not started in --dry-run; NOT production evidence)"
                info "dry-run: experimental pgrust-source encrypted PITR cadence (gate acknowledged; production_supported=false); target pgrust-bin=$PGRUST_BIN_RESOLVED sharedir=$PGRUST_SHAREDIR_RESOLVED postgres=$PGRUST_POSTGRES_BIN checksums=$PG_CHECKSUMS_BIN"
                info "dry-run: would run basebackup_crypt.sh restore --backup-dir $BACKUP_DIR_RESOLVED --label $LABEL --target <work>/pgdata --passphrase-file <file> and recover with the pgrust target (restore_command invoking wal_archive_crypt.sh fetch) then pgrust pg_checksums --check; target=${DRILL_TARGET_MODE}:${DRILL_TARGET_ARG_VALUE} timeline=${TARGET_TIMELINE:-latest}"
            else
                pass_check "dry-run-plan" "artifact/archive/RPO verification plus encrypted basebackup restore + encrypted WAL PITR recovery (not started in --dry-run)"
                info "dry-run: would run basebackup_crypt.sh restore --backup-dir $BACKUP_DIR_RESOLVED --label $LABEL --target <work>/pgdata --passphrase-file <file> and start PostgreSQL 18 with restore_command invoking wal_archive_crypt.sh fetch; target=${DRILL_TARGET_MODE}:${DRILL_TARGET_ARG_VALUE} timeline=${TARGET_TIMELINE:-latest}"
            fi
        else
            if [ "$MODE" = pgrust ]; then
                pass_check "dry-run-plan" "experimental pgrust-source encrypted artifact/archive/RPO verification only (--verify-only; production_supported=false); no restore, reports, history, or work directory written"
            else
                pass_check "dry-run-plan" "encrypted artifact/archive/RPO verification only (--verify-only); no restore, reports, history, or work directory written"
            fi
        fi
        if [ "$MODE" = pgrust ]; then
            printf '%s: PITR_ENCRYPTED_CADENCE_PLAN_OK mode=%s flavor=pgrust experimental=true production_supported=false verify_only=%s pgrust_bin=%s basebackup=%s label=%s wal_entries=%s wal_segments=%s pgrc_parts=%s pgrc_parts_expected=%s base_age_seconds=%s rpo_seconds=%s offsite=%s offsite_immutable=%s\n' \
                "$SCRIPT_NAME" "$MODE_STR" "$(json_b "$VERIFY_ONLY")" "${PGRUST_BIN_RESOLVED:-none}" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
                "$WAL_ENTRY_COUNT" "$WAL_SEGMENT_COUNT" "$WAL_PGRC_COUNT" "${EXPECT_PGRC_PARTS:-none}" "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" \
                "${BASE_OFFSITE_DIR_RESOLVED:-none}/${WAL_OFFSITE_DIR_RESOLVED:-none}" "$(json_b "$OFFSITE_IMMUTABLE")"
        else
            printf '%s: PITR_ENCRYPTED_CADENCE_PLAN_OK mode=%s verify_only=%s basebackup=%s label=%s wal_entries=%s wal_segments=%s base_age_seconds=%s rpo_seconds=%s offsite=%s offsite_immutable=%s\n' \
                "$SCRIPT_NAME" "$MODE_STR" "$(json_b "$VERIFY_ONLY")" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
                "$WAL_ENTRY_COUNT" "$WAL_SEGMENT_COUNT" "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" \
                "${BASE_OFFSITE_DIR_RESOLVED:-none}/${WAL_OFFSITE_DIR_RESOLVED:-none}" "$(json_b "$OFFSITE_IMMUTABLE")"
        fi
        exit 0
    fi
    i=0
    while [ "$i" -lt "$ERROR_COUNT" ]; do
        printf '%s: error: %s\n' "$SCRIPT_NAME" "${ERRORS[$i]}" >&2
        i=$((i + 1))
    done
    printf '%s: PITR_ENCRYPTED_CADENCE_FAIL mode=%s errors=%s warnings=%s\n' "$SCRIPT_NAME" "$MODE_STR" "$ERROR_COUNT" "$WARNING_COUNT"
    exit 1
fi

# --- Drill helpers ----------------------------------------------------------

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

shell_squote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

escape_conf_squote() {
    printf '%s' "$1" | sed "s/'/''/g"
}

psql_recovered() {
    "$TARGET_PSQL_BIN" -X -w -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$PORT" \
        -U postgres -d postgres -At "$@"
}

stop_server() {
    local i=0
    if [ -z "${SERVER_PID:-}" ]; then
        return 0
    fi
    if kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -INT "$SERVER_PID" 2>/dev/null || true
            i=0
            while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
                sleep 0.2
                i=$((i + 1))
            done
        fi
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -KILL "$SERVER_PID" 2>/dev/null || true
        fi
    fi
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
    return 0
}

setup_work_dir() {
    if [ "$WORK_DIR_EXPLICIT" -eq 1 ]; then
        if [ -L "$WORK_DIR" ]; then
            DRILL_ERROR_DETAIL="explicit --work-dir is a symlink: $WORK_DIR"
            return 1
        fi
        if [ -e "$WORK_DIR" ] && [ ! -d "$WORK_DIR" ]; then
            DRILL_ERROR_DETAIL="explicit --work-dir path is not a directory: $WORK_DIR"
            return 1
        fi
        if [ -d "$WORK_DIR" ]; then
            if [ -n "$(find "$WORK_DIR" -mindepth 1 -maxdepth 1 -print 2>/dev/null | head -n 1)" ]; then
                DRILL_ERROR_DETAIL="explicit --work-dir must be empty: $WORK_DIR"
                return 1
            fi
        else
            if ! mkdir -p -- "$WORK_DIR"; then
                DRILL_ERROR_DETAIL="cannot create work directory: $WORK_DIR"
                return 1
            fi
        fi
        WORK_DIR=$(cd "$WORK_DIR" && pwd -P) || {
            DRILL_ERROR_DETAIL="cannot resolve work directory: $WORK_DIR"
            return 1
        }
        WORK_DIR_AUTO=0
    else
        if ! WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-encrypted.XXXXXX"); then
            DRILL_ERROR_DETAIL="cannot create temporary work directory"
            return 1
        fi
        WORK_DIR_AUTO=1
    fi
    chmod 700 "$WORK_DIR" 2>/dev/null || true
    DATA_DIR="$WORK_DIR/pgdata"
    SOCKET_DIR="$WORK_DIR/socket"
    SERVER_LOG="$WORK_DIR/postgres.log"
    RESTORE_LOG="$WORK_DIR/basebackup-restore.log"
    WAL_FETCH_LOG="$WORK_DIR/wal-fetch.log"
    RESTORE_WAL_SCRIPT="$WORK_DIR/restore_wal.sh"
    if ! mkdir -p -- "$SOCKET_DIR"; then
        DRILL_ERROR_DETAIL="cannot create private socket directory under work dir"
        return 1
    fi
    chmod 700 "$SOCKET_DIR" 2>/dev/null || true
    DRILL_LOG="$WORK_DIR/drill.log"
    : > "$DRILL_LOG" 2>/dev/null || true
    return 0
}

write_recovery_config() {
    local restore_cmd_shell restore_cmd_conf socket_conf
    {
        printf '#!/bin/sh\n'
        printf 'exec %s fetch --archive-dir %s' \
            "$(shell_squote "$WAL_CRYPT")" "$(shell_squote "$WAL_ARCHIVE_DIR_RESOLVED")"
        if [ -n "$WAL_MANIFEST_DIR_RESOLVED" ]; then
            printf ' --manifest-dir %s' "$(shell_squote "$WAL_MANIFEST_DIR_RESOLVED")"
        fi
        if [ -n "$WAL_OFFSITE_DIR_RESOLVED" ]; then
            printf ' --offsite-dir %s' "$(shell_squote "$WAL_OFFSITE_DIR_RESOLVED")"
        fi
        if [ -n "$MAC_KEY_FILE" ]; then
            printf ' --mac-key-file %s' "$(shell_squote "$MAC_KEY_FILE")"
        fi
        if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
            printf ' --mac-kms-unwrap-command %s' "$(shell_squote "$MAC_KMS_UNWRAP_COMMAND")"
        fi
        if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
            printf ' --mac-kms-envelope-file %s' "$(shell_squote "$MAC_KMS_ENVELOPE_FILE")"
        fi
        if [ -n "$MAC_KEY_ID_OPT" ]; then
            printf ' --mac-key-id %s' "$(shell_squote "$MAC_KEY_ID_OPT")"
        fi
        # shellcheck disable=SC2016
        printf ' --passphrase-file %s --filename "$1" --target "$2" >> %s 2>&1\n' \
            "$(shell_squote "$PASSPHRASE_FILE")" "$(shell_squote "$WAL_FETCH_LOG")"
    } > "$RESTORE_WAL_SCRIPT" || {
        DRILL_ERROR_DETAIL="cannot write restore_command script"
        return 1
    }
    chmod 700 "$RESTORE_WAL_SCRIPT" || {
        DRILL_ERROR_DETAIL="cannot secure restore_command script"
        return 1
    }
    # Invoke via /bin/sh so the wrapper remains usable when /tmp (including
    # systemd PrivateTmp backed by a noexec /tmp mount) is mounted noexec.
    restore_cmd_shell="/bin/sh $(shell_squote "$RESTORE_WAL_SCRIPT") %f %p"
    restore_cmd_conf=$(escape_conf_squote "$restore_cmd_shell")
    socket_conf=$(escape_conf_squote "$SOCKET_DIR")
    rm -f -- "$DATA_DIR/standby.signal" "$DATA_DIR/postmaster.pid"
    : > "$DATA_DIR/recovery.signal" || {
        DRILL_ERROR_DETAIL="cannot create recovery.signal"
        return 1
    }
    {
        printf '\n# --- pitr_encrypted_cadence.sh recovery settings (disposable copy) ---\n'
        printf 'port = %s\n' "$PORT"
        printf "listen_addresses = ''\n"
        printf "unix_socket_directories = '%s'\n" "$socket_conf"
        printf "logging_collector = off\n"
        printf "restore_command = '%s'\n" "$restore_cmd_conf"
        if [ -n "$DRILL_TARGET_LSN" ]; then
            printf "recovery_target_lsn = '%s'\n" "$DRILL_TARGET_LSN"
        else
            printf "recovery_target_time = '%s'\n" "$(escape_conf_squote "$DRILL_TARGET_TIME")"
        fi
        if [ -n "$TARGET_TIMELINE" ]; then
            printf "recovery_target_timeline = '%s'\n" "$TARGET_TIMELINE"
        fi
        printf "recovery_target_action = 'promote'\n"
        printf 'recovery_target_inclusive = on\n'
        printf 'archive_mode = off\n'
        printf "archive_command = ''\n"
    } >> "$DATA_DIR/postgresql.conf" || {
        DRILL_ERROR_DETAIL="cannot append recovery settings to postgresql.conf"
        return 1
    }
    return 0
}

wait_for_promotion() {
    local i=0 max=$((TIMEOUT * 5)) out
    while [ "$i" -lt "$max" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            return 1
        fi
        if out=$(psql_recovered -c "SELECT pg_is_in_recovery()" 2>/dev/null); then
            out=$(printf '%s' "$out" | tr -d '[:space:]')
            if [ "$out" = "f" ]; then
                return 0
            fi
        fi
        sleep 0.2
        i=$((i + 1))
    done
    return 1
}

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
    local table=$1 spec i=0
    while [ "$i" -lt "$EXPECT_CHECKSUM_COUNT" ]; do
        if [ "${EXPECT_CHECKSUM_TABLES[$i]}" = "$table" ]; then
            spec=${EXPECT_CHECKSUMS[$i]}
            printf '%s\n' "${spec#*=}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

run_drill() {
    local out count_out expected_rows checksum_out expected_checksum checksum_sql
    local sql_out sql_trim table qt count_sql wal_hex timeline_val timeline_hex hist_name prev_hist_name generic_sql
    DRILL_TARGET_MODE=${DRILL_TARGET_MODE:-latest}
    DRILL_TARGET_TIMELINE=${TARGET_TIMELINE:-}
    if [ "$VERIFY_SQL_COUNT" -eq 0 ] && [ "$TABLE_COUNT" -eq 0 ]; then
        DRILL_VERIFY_MODE="generic"
    else
        DRILL_VERIFY_MODE="explicit"
    fi
    if ! setup_work_dir; then
        DRILL_PERFORMED=0
        DRILL_SKIPPED_REASON="work-dir"
        DRILL_ERROR="$DRILL_ERROR_DETAIL"
        fail_check "drill-workdir" "$DRILL_ERROR"
        return 1
    fi
    DRILL_PERFORMED=1
    DRILL_ERROR_DETAIL=""
    DRILL_RECOVERY_START_EPOCH=""
    DRILL_CHECKSUM_VERIFIED=0
    generic_sql=$GENERIC_SQL
    if [ "$MODE" = pgrust ]; then
        generic_sql=$PGRUST_GENERIC_SQL
    fi

    info "restoring encrypted basebackup label=$LABEL into disposable target $DATA_DIR"
    local restore_args=(restore --backup-dir "$BACKUP_DIR_RESOLVED" --label "$LABEL" --target "$DATA_DIR" --passphrase-file "$PASSPHRASE_FILE")
    if [ -n "$MAC_KEY_FILE" ]; then
        restore_args+=(--mac-key-file "$MAC_KEY_FILE")
    fi
    if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
        restore_args+=(--mac-kms-unwrap-command "$MAC_KMS_UNWRAP_COMMAND")
    fi
    if [ -n "$MAC_KMS_ENVELOPE_FILE" ]; then
        restore_args+=(--mac-kms-envelope-file "$MAC_KMS_ENVELOPE_FILE")
    fi
    if [ -n "$MAC_KEY_ID_OPT" ]; then
        restore_args+=(--mac-key-id "$MAC_KEY_ID_OPT")
    fi
    if [ -n "$PG_BIN" ]; then
        restore_args+=(--pg-bin "$PG_BIN")
    fi
    if [ -n "$BASE_OFFSITE_DIR_RESOLVED" ]; then
        restore_args+=(--offsite-dir "$BASE_OFFSITE_DIR_RESOLVED")
        if [ "$OFFSITE_IMMUTABLE" -eq 1 ]; then
            restore_args+=(--offsite-immutable)
        fi
    fi
    local restore_rc=0
    if "$BASEBACKUP_CRYPT" "${restore_args[@]}" > "$RESTORE_LOG" 2>&1; then
        restore_rc=0
    else
        restore_rc=$?
    fi
    if [ "$restore_rc" -ne 0 ]; then
        DRILL_ERROR="encrypted basebackup restore failed (rc=$restore_rc): $(oneline "$(tail -n 3 "$RESTORE_LOG" 2>/dev/null || true)")"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "basebackup-restore" "$DRILL_ERROR"
        return 1
    fi
    if [ ! -d "$DATA_DIR" ] || [ ! -f "$DATA_DIR/postgresql.conf" ]; then
        DRILL_ERROR="basebackup restore did not produce expected PGDATA (postgresql.conf missing)"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "basebackup-restore" "$DRILL_ERROR"
        return 1
    fi
    pass_check "basebackup-restore" "basebackup_crypt.sh restore decrypted and verified label=$LABEL into disposable target"

    if ! write_recovery_config; then
        DRILL_ERROR=$DRILL_ERROR_DETAIL
        fail_check "recovery-config" "$DRILL_ERROR"
        return 1
    fi
    pass_check "recovery-config" "restore_command invokes wal_archive_crypt.sh fetch; target=${DRILL_TARGET_MODE}:${DRILL_TARGET_ARG_VALUE} timeline=${TARGET_TIMELINE:-latest}"

    if [ "$MODE" = pgrust ]; then
        info "starting disposable experimental pgrust target on port $PORT (unix socket only; production_supported=false)"
        DRILL_RECOVERY_START_EPOCH=$(date +%s)
        (
            ulimit -s 65520 2>/dev/null || true
            export RUST_MIN_STACK="${RUST_MIN_STACK:-33554432}"
            export PGRUST_PGSHAREDIR="$PGRUST_SHAREDIR_RESOLVED"
            export PGRUST_TZDIR="$PGRUST_TZDIR_RESOLVED"
            exec env -u PGPASSWORD -u PGPASSFILE "$TARGET_POSTGRES_BIN" -D "$DATA_DIR" \
                -c io_method=sync -c max_stack_depth=60000 >> "$SERVER_LOG" 2>&1
        ) &
        SERVER_PID=$!
    else
        info "starting disposable PostgreSQL 18 target on port $PORT (unix socket only)"
        DRILL_RECOVERY_START_EPOCH=$(date +%s)
        env -u PGPASSWORD -u PGPASSFILE "$PG_POSTGRES_BIN" -D "$DATA_DIR" > "$SERVER_LOG" 2>&1 &
        SERVER_PID=$!
    fi
    if ! wait_for_promotion; then
        DRILL_ERROR="encrypted PITR recovery failed or did not promote within ${TIMEOUT}s"
        if [ -s "$SERVER_LOG" ]; then
            DRILL_ERROR="$DRILL_ERROR (postgres log tail: $(oneline "$(tail -n 6 "$SERVER_LOG" 2>/dev/null || true)"))"
        fi
        if [ -s "$WAL_FETCH_LOG" ]; then
            DRILL_ERROR="$DRILL_ERROR (wal fetch tail: $(oneline "$(tail -n 4 "$WAL_FETCH_LOG" 2>/dev/null || true)"))"
        fi
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "recovery-promote" "$DRILL_ERROR"
        return 1
    fi
    DRILL_RECOVERY_SECONDS=$(( $(date +%s) - DRILL_RECOVERY_START_EPOCH ))
    if [ "$DRILL_RECOVERY_SECONDS" -lt 0 ]; then
        DRILL_RECOVERY_SECONDS=0
    fi
    if [ "$MODE" = pgrust ]; then
        pass_check "recovery-promote" "recovery promoted on experimental pgrust target within ${DRILL_RECOVERY_SECONDS}s (pg_is_in_recovery=false; production_supported=false)"
    else
        pass_check "recovery-promote" "recovery promoted on native PostgreSQL 18 within ${DRILL_RECOVERY_SECONDS}s (pg_is_in_recovery=false)"
    fi

    if ! out=$(psql_recovered -c "SELECT version()" 2>/dev/null); then
        DRILL_ERROR="promoted target is not accepting connections"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "recovered-identity" "$DRILL_ERROR"
        return 1
    fi
    out=$(printf '%s' "$out" | tr '\n' ' ')
    if [ "$MODE" = pgrust ]; then
        pass_check "recovered-identity" "promoted experimental pgrust target (validated pgrust artifact) reports: $(oneline "$out")"
        if ! sql_out=$(psql_recovered -c "SELECT count(*) FROM pg_am WHERE amname = 'pgrcolumnar'" 2>/dev/null); then
            DRILL_ERROR="promoted pgrust target did not report pg_am/pgrcolumnar"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "pgrust-target" "$DRILL_ERROR"
            return 1
        fi
        sql_trim=$(printf '%s' "$sql_out" | tr -d '[:space:]')
        if [ "$sql_trim" != "1" ]; then
            DRILL_ERROR="promoted pgrust target pgrcolumnar access method count=$sql_trim (expected 1)"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "pgrust-target" "$DRILL_ERROR"
            return 1
        fi
        pass_check "pgrust-target" "promoted pgrust target exposes pgrust identity and pgrcolumnar access method (am_count=$sql_trim)"
    else
        pass_check "recovered-identity" "promoted target reports: $(oneline "$out")"
    fi

    if ! wal_hex=$(psql_recovered -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>/dev/null); then
        DRILL_ERROR="promoted target did not report pg_walfile_name(pg_current_wal_lsn())"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "timeline" "$DRILL_ERROR"
        return 1
    fi
    wal_hex=$(printf '%s' "$wal_hex" | tr -d '[:space:]')
    timeline_hex=${wal_hex:0:8}
    if [[ ! "$timeline_hex" =~ ^[0-9A-Fa-f]{8}$ ]]; then
        DRILL_ERROR="unexpected pg_walfile_name output on promoted target: '$wal_hex'"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "timeline" "$DRILL_ERROR"
        return 1
    fi
    timeline_val=$((16#$timeline_hex))
    DRILL_TIMELINE=$timeline_val
    if [ -n "$EXPECT_TIMELINE" ] && [ "$timeline_val" -ne "$EXPECT_TIMELINE" ]; then
        DRILL_ERROR="recovered target timeline mismatch: expected $EXPECT_TIMELINE, got $timeline_val"
        DRILL_ERROR_DETAIL=$DRILL_ERROR
        fail_check "timeline" "$DRILL_ERROR"
        return 1
    fi
    if [ -n "$EXPECT_TIMELINE" ]; then
        if [ "$timeline_val" -gt 1 ]; then
            hist_name=$(printf '%08X.history' "$timeline_val")
            if [ ! -f "$DATA_DIR/pg_wal/$hist_name" ]; then
                DRILL_ERROR="recovered target is missing timeline history file pg_wal/$hist_name"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "timeline" "$DRILL_ERROR"
                return 1
            fi
            if [ "$timeline_val" -gt 2 ]; then
                prev_hist_name=$(printf '%08X.history' "$((timeline_val - 1))")
                if [ ! -f "$DATA_DIR/pg_wal/$prev_hist_name" ]; then
                    DRILL_ERROR="recovered target is missing parent timeline history file pg_wal/$prev_hist_name"
                    DRILL_ERROR_DETAIL=$DRILL_ERROR
                    fail_check "timeline" "$DRILL_ERROR"
                    return 1
                fi
            fi
        fi
        pass_check "timeline" "recovered target timeline $timeline_val matches --expect-timeline (wal file $wal_hex)"
    else
        pass_check "timeline" "recovered target timeline $timeline_val (wal file $wal_hex)"
    fi

    # Explicit/generic assertions.
    local i=0
    while [ "$i" -lt "$TABLE_COUNT" ]; do
        table=${TABLES[$i]}
        qt=$(quote_table_sql "$table")
        count_sql="SELECT count(*) FROM $qt"
        if ! count_out=$(psql_recovered -c "$count_sql" 2>/dev/null); then
            DRILL_ERROR="table verification failed: cannot query table '$table'"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "drill-assertions" "$DRILL_ERROR"
            return 1
        fi
        count_out=$(printf '%s' "$count_out" | tr -d '[:space:]')
        case "$count_out" in
            ''|*[!0-9]*)
                DRILL_ERROR="unexpected row count output for table '$table': '$count_out'"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
                ;;
        esac
        if expected_rows=$(find_expect_rows "$table"); then
            if [ "$count_out" != "$expected_rows" ]; then
                DRILL_ERROR="row count mismatch for table '$table': expected $expected_rows, recovered $count_out"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
            fi
            info "table $table: rows=$count_out (expected OK)"
        else
            info "table $table: rows=$count_out (no --expect-rows assertion)"
        fi
        if expected_checksum=$(find_expect_checksum "$table"); then
            checksum_sql="SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), '')) FROM $qt AS t"
            if ! checksum_out=$(psql_recovered -c "$checksum_sql" 2>/dev/null); then
                DRILL_ERROR="checksum verification failed: cannot query table '$table'"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
            fi
            checksum_out=$(printf '%s' "$checksum_out" | tr -d '[:space:]' | tr 'A-F' 'a-f')
            expected_checksum=$(printf '%s' "$expected_checksum" | tr 'A-F' 'a-f')
            if [ "$checksum_out" != "$expected_checksum" ]; then
                DRILL_ERROR="checksum mismatch for table '$table': expected $expected_checksum, recovered $checksum_out"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
            fi
            info "table $table: checksum=$checksum_out (expected OK)"
        fi
        i=$((i + 1))
    done

    i=0
    while [ "$i" -lt "$VERIFY_SQL_COUNT" ]; do
        local sql=${VERIFY_SQLS[$i]}
        if ! sql_out=$(psql_recovered -c "$sql" 2>/dev/null); then
            DRILL_ERROR="--verify-sql #$((i + 1)) failed to execute on recovered target"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "drill-assertions" "$DRILL_ERROR"
            return 1
        fi
        sql_trim=$(printf '%s' "$sql_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        case "$sql_trim" in
            t|true|1|ok|yes|y) ;;
            *)
                DRILL_ERROR="--verify-sql #$((i + 1)) returned non-truthy value: '$sql_out' (expected t/true/1/ok/yes)"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
                ;;
        esac
        info "--verify-sql #$((i + 1)): OK"
        i=$((i + 1))
    done

    if [ "$DRILL_VERIFY_MODE" = "generic" ]; then
        if ! sql_out=$(psql_recovered -c "$generic_sql" 2>/dev/null); then
            DRILL_ERROR="generic PG18 catalog reachability SQL failed on recovered target"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "drill-assertions" "$DRILL_ERROR"
            return 1
        fi
        sql_trim=$(printf '%s' "$sql_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        case "$sql_trim" in
            t|true|1|ok|yes|y) ;;
            *)
                DRILL_ERROR="generic PG18 catalog reachability SQL returned non-truthy value: '$sql_out'"
                DRILL_ERROR_DETAIL=$DRILL_ERROR
                fail_check "drill-assertions" "$DRILL_ERROR"
                return 1
                ;;
        esac
    fi
    pass_check "drill-assertions" "recovered target assertions passed (verification_mode=$DRILL_VERIFY_MODE tables=$TABLE_COUNT verify_sql=$VERIFY_SQL_COUNT)"
    if [ "$MODE" = pgrust ]; then
        stop_server
        if ! sql_out=$("$PG_CHECKSUMS_BIN" -D "$DATA_DIR" --check 2>&1); then
            DRILL_ERROR="pg_checksums --check failed on stopped recovered pgrust target: $(oneline "$sql_out")"
            DRILL_ERROR_DETAIL=$DRILL_ERROR
            fail_check "pg-checksums" "$DRILL_ERROR"
            return 1
        fi
        DRILL_CHECKSUM_VERIFIED=1
        pass_check "pg-checksums" "stopped recovered pgrust target checksum verification passed (kind=$PG_CHECKSUMS_KIND bin=$PG_CHECKSUMS_BIN): $(oneline "$(printf '%s\n' "$sql_out" | tail -n 1)")"
    fi
    return 0
}

cleanup_drill_target() {
    stop_server
    if [ "$WORK_DIR_AUTO" -eq 1 ] && [ "$KEEP_WORK" -eq 0 ]; then
        if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
            if rm -rf -- "$WORK_DIR"; then
                :
            fi
        fi
        if [ -n "$WORK_DIR" ] && [ -e "$WORK_DIR" ]; then
            DRILL_TEMP_CLEAN=0
            fail_check "drill-temp-clean" "failed to remove disposable encrypted PITR work directory: $WORK_DIR"
        else
            DRILL_TEMP_CLEAN=1
            pass_check "drill-temp-clean" "disposable encrypted PITR work directory removed and target server stopped"
        fi
        DRILL_LOG=""
    else
        DRILL_TEMP_CLEAN=1
        pass_check "drill-temp-clean" "disposable target server stopped; work directory kept for inspection: $WORK_DIR"
    fi
    WORK_DIR=""
}

if [ "$DRILL_REQUESTED" -eq 0 ]; then
    DRILL_SKIPPED_REASON="verify-only"
    pass_check "drill-skipped" "--verify-only: encrypted PITR restore drill skipped; artifact/archive/offsite/age/RPO checks only"
else
    if [ "$ERROR_COUNT" -eq 0 ] && [ "$TOOL_OK" -eq 1 ]; then
        DRILL_START_EPOCH=$(date +%s)
        set +e
        run_drill
        drill_rc=$?
        set -e
        DRILL_END_EPOCH=$(date +%s)
        DRILL_RTO=$((DRILL_END_EPOCH - DRILL_START_EPOCH))
        if [ "$DRILL_RTO" -lt 0 ]; then
            DRILL_RTO=0
        fi
        if [ "$drill_rc" -eq 0 ]; then
            DRILL_VERIFIED=1
            pass_check "drill-pitr" "encrypted basebackup restore + encrypted WAL PITR verified ($DRILL_TARGET_MODE=$DRILL_TARGET_ARG_VALUE) in ${DRILL_RTO}s"
        else
            DRILL_VERIFIED=0
            if [ -z "$DRILL_ERROR" ]; then
                DRILL_ERROR="encrypted PITR drill failed"
            fi
            if [ -z "$DRILL_ERROR_DETAIL" ]; then
                fail_check "drill-pitr" "$DRILL_ERROR"
            fi
            DRILL_ERROR=$DRILL_ERROR_DETAIL
        fi
        if [ "$DRILL_PERFORMED" -eq 1 ] || [ -n "$SERVER_PID" ]; then
            cleanup_drill_target
        fi
        if [ -n "$MAX_RTO_SECONDS" ] && [ "$DRILL_PERFORMED" -eq 1 ]; then
            if [ -n "$DRILL_RTO" ] && [ "$DRILL_RTO" -gt "$MAX_RTO_SECONDS" ]; then
                DRILL_MAX_RTO_OK=0
                fail_check "drill-rto-budget" "encrypted PITR drill RTO ${DRILL_RTO}s > max_rto_seconds=${MAX_RTO_SECONDS}s"
            else
                pass_check "drill-rto-budget" "encrypted PITR drill RTO ${DRILL_RTO}s <= max_rto_seconds=${MAX_RTO_SECONDS}s"
            fi
        fi
    else
        DRILL_SKIPPED_REASON="precheck-failed"
        if [ "$DRILL_PERFORMED" -eq 0 ]; then
            pass_check "drill-skipped" "encrypted PITR drill not run because precheck/validation failed"
        fi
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
        printf '  "source_flavor": %s,\n' "$(json_q "$MODE")"
        printf '  "target_flavor": %s,\n' "$(json_q "$MODE")"
        printf '  "verify_only": %s,\n' "$(json_b "$VERIFY_ONLY")"
        printf '  "dry_run": false,\n'
        if [ "$MODE" = pgrust ]; then
            printf '  "experimental": true,\n'
            printf '  "production_supported": false,\n'
            printf '  "scope": %s,\n' "$(json_q "experimental-pgrust-source-encrypted-pitr-cadence")"
            printf '  "production_supported_note": %s,\n' "$(json_q "experimental gated pgrust-source encrypted PITR cadence (small-scale arm64 evidence only, NOT production evidence); passphrase-only AES-256-CBC/PBKDF2 with encrypt-then-MAC HMAC-SHA256 and local immutable-style offsite; native PostgreSQL 18 remains the production PITR path")"
            printf '  "gate": {\n'
            printf '    "required_flag": %s,\n' "$(json_q "--experimental-pgrust-pitr")"
            printf '    "acknowledged": true,\n'
            printf '    "reason": %s,\n' "$(json_q "pgrust-source encrypted PITR cadence is experimental and not production-validated; native PostgreSQL 18 remains the supported production PITR path")"
            printf '    "requirements": [%s, %s]\n' "$(json_q "--mode pgrust")" "$(json_q "--pgrust-bin DIR (pgrust artifact bins + share tree; official PG18 pg_verifybackup + pgrust/official pg_checksums)")"
            printf '  },\n'
        else
            printf '  "experimental": false,\n'
            printf '  "production_supported": true,\n'
            printf '  "scope": %s,\n' "$(json_q "native-pg18-encrypted-pitr-cadence")"
            printf '  "production_supported_note": %s,\n' "$(json_q "native PostgreSQL 18 encrypted PITR path with passphrase-only AES-256-CBC/PBKDF2 + encrypt-then-MAC HMAC-SHA256 and local immutable-style offsite; pgrust-source encrypted PITR cadence remains gated/experimental and pgrust remains beta")"
            printf '  "gate": {\n'
            printf '    "required_flag": null,\n'
            printf '    "acknowledged": true,\n'
            printf '    "reason": %s,\n' "$(json_q "native PostgreSQL 18 encrypted PITR cadence is the supported production path")"
            printf '    "requirements": []\n'
            printf '  },\n'
        fi
        local report_mac_source report_mac_id report_mac_scope report_kms_hook
        report_mac_source=${BASE_MAC_SOURCE:-derived}
        report_mac_id=${BASE_MAC_ID:-none}
        if [ "$report_mac_source" = independent ]; then
            report_mac_scope="ciphertext + authenticated manifest fields (encrypt-then-MAC v3; independent MAC key, MAC key = HMAC-SHA256(independent key, pgrust-encrypt-then-mac-key-v2))"
        else
            report_mac_scope="ciphertext + authenticated manifest fields (encrypt-then-MAC; MAC key = HMAC-SHA256(passphrase, pgrust-encrypt-then-mac-v1))"
        fi
        if [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then report_kms_hook=true; else report_kms_hook=false; fi
        printf '  "encryption": {\n'
        printf '    "scheme": "openssl-aes-256-cbc",\n'
        printf '    "kdf": "pbkdf2-hmac-sha256",\n'
        printf '    "kdf_iterations": 200000,\n'
        printf '    "aead": false,\n'
        printf '    "mac_alg": "hmac-sha256",\n'
        printf '    "mac_key_source": %s,\n' "$(json_q "$report_mac_source")"
        printf '    "mac_key_id": %s,\n' "$(json_q "$report_mac_id")"
        printf '    "authenticated": true,\n'
        printf '    "mac_scope": %s,\n' "$(json_q "$report_mac_scope")"
        printf '    "kms": false,\n'
        printf '    "mac_kms_hook": %s,\n' "$report_kms_hook"
        printf '    "key_id": "none",\n'
        printf '    "passphrase_file_configured": true\n'
        printf '  },\n'
        printf '  "offsite": {\n'
        printf '    "configured": %s,\n' "$(json_b "$([ -n "$BASE_OFFSITE_DIR_RESOLVED" ] || [ -n "$WAL_OFFSITE_DIR_RESOLVED" ] && printf 1 || printf 0)")"
        printf '    "basebackup_dir": %s,\n' "$(json_nullable_q "$BASE_OFFSITE_DIR_RESOLVED")"
        printf '    "wal_dir": %s,\n' "$(json_nullable_q "$WAL_OFFSITE_DIR_RESOLVED")"
        printf '    "immutable": %s,\n' "$(json_b "$OFFSITE_IMMUTABLE")"
        printf '    "local_only": true,\n'
        printf '    "worm": false\n'
        printf '  },\n'
        printf '  "basebackup": {\n'
        printf '    "dir": %s,\n' "$(json_nullable_q "$BACKUP_DIR_RESOLVED")"
        printf '    "label": %s,\n' "$(json_q "$LABEL")"
        printf '    "manifest_path": %s,\n' "$(json_nullable_q "$BASE_MANIFEST")"
        printf '    "verified": %s,\n' "$(json_b "$BASE_VERIFY_OK")"
        printf '    "recorded_at_utc": %s,\n' "$(json_nullable_q "$BASE_RECORDED_AT")"
        printf '    "recorded_at_epoch": %s,\n' "$(json_nullable_num "$BASE_RECORDED_EPOCH")"
        printf '    "age_seconds": %s,\n' "$(json_nullable_num "$BASE_AGE_SECONDS")"
        printf '    "max_age_seconds": %s,\n' "$MAX_AGE_SECONDS"
        printf '    "stale": %s,\n' "$(json_b "$BASE_STALE")"
        printf '    "future": %s,\n' "$(json_b "$BASE_FUTURE")"
        printf '    "age_ok": %s\n' "$(json_b "$BASE_AGE_OK")"
        printf '  },\n'
        printf '  "wal_archive": {\n'
        printf '    "dir": %s,\n' "$(json_nullable_q "$WAL_ARCHIVE_DIR_RESOLVED")"
        printf '    "manifest_dir": %s,\n' "$(json_nullable_q "$WAL_MANIFEST_DIR_RESOLVED")"
        printf '    "manifest_path": %s,\n' "$(json_nullable_q "$WAL_MANIFEST_FILE")"
        printf '    "verified": %s,\n' "$(json_b "$WAL_VERIFY_OK")"
        printf '    "entry_count": %s,\n' "$WAL_ENTRY_COUNT"
        printf '    "segment_count": %s,\n' "$WAL_SEGMENT_COUNT"
        printf '    "pgrc_part_count": %s,\n' "$WAL_PGRC_COUNT"
        printf '    "pgrc_part_bytes": %s,\n' "$WAL_PGRC_BYTES"
        printf '    "pgrc_part_files": %s,\n' "$(json_string_array ${WAL_PGRC_NAMES[@]+"${WAL_PGRC_NAMES[@]}"})"
        printf '    "newest_entry": %s,\n' "$(json_nullable_q "$WAL_NEWEST_ENTRY")"
        printf '    "newest_received_at_utc": %s,\n' "$(json_nullable_q "$WAL_NEWEST_RECEIVED_AT")"
        printf '    "newest_received_at_epoch": %s,\n' "$(json_nullable_num "$WAL_NEWEST_EPOCH")"
        printf '    "rpo_seconds": %s,\n' "$(json_nullable_num "$WAL_RPO_SECONDS")"
        printf '    "max_rpo_seconds": %s,\n' "$MAX_RPO_SECONDS"
        printf '    "stale": %s,\n' "$(json_b "$WAL_STALE")"
        printf '    "future": %s,\n' "$(json_b "$WAL_FUTURE")"
        printf '    "rpo_ok": %s\n' "$(json_b "$WAL_RPO_OK")"
        printf '  },\n'
        printf '  "pgrust": {\n'
        if [ "$MODE" = pgrust ]; then
            printf '    "mode": "pgrust",\n'
            printf '    "enabled": true,\n'
            printf '    "experimental": true,\n'
            printf '    "production_supported": false,\n'
            printf '    "artifact_bin": %s,\n' "$(json_nullable_q "$PGRUST_BIN_RESOLVED")"
            printf '    "sharedir": %s,\n' "$(json_nullable_q "$PGRUST_SHAREDIR_RESOLVED")"
            printf '    "sharedir_source": %s,\n' "$(json_nullable_q "$PGRUST_SHAREDIR_SOURCE")"
            printf '    "artifact_version": %s,\n' "$(json_nullable_q "$PGRUST_ARTIFACT_VERSION")"
            printf '    "artifact_valid": %s,\n' "$(json_b "$PGRUST_ARTIFACT_OK")"
            printf '    "target_postgres": %s,\n' "$(json_nullable_q "$PGRUST_POSTGRES_BIN")"
            printf '    "target_psql": %s,\n' "$(json_nullable_q "$PGRUST_PSQL_BIN")"
            printf '    "checksums_bin": %s,\n' "$(json_nullable_q "$PG_CHECKSUMS_BIN")"
            printf '    "checksums_kind": %s,\n' "$(json_nullable_q "$PG_CHECKSUMS_KIND")"
            printf '    "pgrc_archive_parts": %s,\n' "$WAL_PGRC_COUNT"
            printf '    "pgrc_archive_bytes": %s,\n' "$WAL_PGRC_BYTES"
            printf '    "pgrc_archive_parts_expected": %s,\n' "$(json_nullable_num "$EXPECT_PGRC_PARTS")"
            printf '    "pgrc_archive_parts_ok": %s,\n' "$(json_b "$([ -z "$EXPECT_PGRC_PARTS" ] || [ "$WAL_PGRC_COUNT" -eq "$EXPECT_PGRC_PARTS" ] && printf 1 || printf 0)")"
            printf '    "checksum_verified": %s\n' "$(json_b "$DRILL_CHECKSUM_VERIFIED")"
        else
            printf '    "mode": "native",\n'
            printf '    "enabled": false,\n'
            printf '    "experimental": false,\n'
            printf '    "production_supported": true,\n'
            printf '    "artifact_bin": null,\n'
            printf '    "sharedir": null,\n'
            printf '    "sharedir_source": null,\n'
            printf '    "artifact_version": null,\n'
            printf '    "artifact_valid": false,\n'
            printf '    "target_postgres": null,\n'
            printf '    "target_psql": null,\n'
            printf '    "checksums_bin": null,\n'
            printf '    "checksums_kind": null,\n'
            printf '    "pgrc_archive_parts": %s,\n' "$WAL_PGRC_COUNT"
            printf '    "pgrc_archive_bytes": %s,\n' "$WAL_PGRC_BYTES"
            printf '    "pgrc_archive_parts_expected": null,\n'
            printf '    "pgrc_archive_parts_ok": true,\n'
            printf '    "checksum_verified": false\n'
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
        printf '    "target_flavor": %s,\n' "$(json_q "$MODE")"
        printf '    "verified": %s,\n' "$(json_b "$DRILL_VERIFIED")"
        printf '    "timeline": %s,\n' "$(json_nullable_num "$DRILL_TIMELINE")"
        printf '    "rto_seconds": %s,\n' "$(json_nullable_num "$DRILL_RTO")"
        printf '    "recovery_seconds": %s,\n' "$(json_nullable_num "$DRILL_RECOVERY_SECONDS")"
        printf '    "max_rto_seconds": %s,\n' "$(json_nullable_num "$MAX_RTO_SECONDS")"
        printf '    "rto_ok": %s,\n' "$(json_b "$DRILL_MAX_RTO_OK")"
        printf '    "temp_clean": %s,\n' "$(json_b "$DRILL_TEMP_CLEAN")"
        printf '    "error": %s,\n' "$(json_nullable_q "$DRILL_ERROR")"
        printf '    "log": %s\n' "$(json_nullable_q "$DRILL_LOG")"
        printf '  },\n'
        printf '  "limitations": [\n'
        printf '    %s,\n' "$(json_q "passphrase-only OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000 iterations) with encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated manifest fields; optional independent MAC key file or operator KMS/HSM unwrap hook (no built-in external KMS/HSM client), no AEAD/GCM, no automatic key rotation")"
        printf '    %s,\n' "$(json_q "offsite immutable mode is a local mode-0444 directory with append-only local manifests (optional chattr +i); not cloud object-lock/WORM or remote transport")"
        if [ "$MODE" = pgrust ]; then
            printf '    %s,\n' "$(json_q "experimental small-scale arm64 pgrust-source encrypted PITR cadence (production_supported=false); native PostgreSQL 18 remains the production PITR path")"
            printf '    %s,\n' "$(json_q "pgrust target checksum/recovery evidence is disposable-container/local only; no x86_64, hosted CI, scale or RTO/RPO SLA")"
        else
            printf '    %s,\n' "$(json_q "native PostgreSQL 18 encrypted PITR path only; pgrust-source encrypted PITR cadence remains gated/experimental and pgrust remains beta")"
        fi
        printf '    %s\n' "$(json_q "reports/history are local files unless shipped to central logging/alerting; systemd timer firing is not exercised by this script")"
        printf '  ],\n'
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
            printf '\n    %s' "$(json_q "${WARNINGS[$i]}")"
            i=$((i + 1))
        done
        if [ "$WARNING_COUNT" -gt 0 ]; then printf '\n  '; fi
        printf '],\n'
        printf '  "errors": ['
        i=0
        while [ "$i" -lt "$ERROR_COUNT" ]; do
            if [ "$i" -gt 0 ]; then printf ','; fi
            printf '\n    %s' "$(json_q "${ERRORS[$i]}")"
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
        printf '# Encrypted PITR cadence verification report\n\n'
        printf -- '- **Status:** %s\n' "$STATUS"
        printf -- '- **Generated (UTC):** %s\n' "$NOW_ISO"
        printf -- '- **Mode:** %s\n' "$MODE_STR"
        if [ "$MODE" = pgrust ]; then
            printf -- '- **Flavor / source / target:** pgrust / pgrust / pgrust (experimental gated)\n'
            printf -- "- **Scope:** experimental pgrust-source encrypted PITR cadence (passphrase-only AES-256-CBC/PBKDF2 + encrypt-then-MAC HMAC-SHA256; local immutable-style offsite; no AEAD/GCM/KMS/cloud WORM)\n"
            printf -- '- **Experimental / production supported:** true / false (experimental pgrust-source encrypted PITR cadence; NOT production PITR evidence; native PG18 is the supported path)\n'
            printf -- "- **Gate:** \`--experimental-pgrust-pitr\` acknowledged=true; --pgrust-bin \`%s\`\n" "${PGRUST_BIN_RESOLVED:-none}"
        else
            printf -- '- **Scope:** native PostgreSQL 18 encrypted PITR cadence (passphrase-only AES-256-CBC/PBKDF2 + encrypt-then-MAC HMAC-SHA256 with mac_key_source=%s mac_key_id=%s; local immutable-style offsite; no AEAD/GCM/built-in external KMS/cloud WORM)\n' "${BASE_MAC_SOURCE:-derived}" "${BASE_MAC_ID:-none}"
            printf -- '- **Experimental / production supported:** false / true (native PG18 path only; pgrust-source encrypted PITR cadence remains gated/experimental)\n'
        fi
        printf -- '- **Exit code:** %s\n' "$EXIT_CODE"
        printf -- "- **Authentication:** mac_alg=%s authenticated=true mac_key_source=%s mac_key_id=%s\n" hmac-sha256 "${BASE_MAC_SOURCE:-derived}" "${BASE_MAC_ID:-none}"
        printf -- "- **Basebackup:** \`%s\` label \`%s\` verified=%s\n" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" "$BASE_VERIFY_OK"
        printf -- '- **Basebackup age / max age:** %ss / %ss (stale=%s, future=%s, age_ok=%s)\n' "${BASE_AGE_SECONDS:-unknown}" "$MAX_AGE_SECONDS" "$BASE_STALE" "$BASE_FUTURE" "$BASE_AGE_OK"
        printf -- "- **WAL archive:** \`%s\` verified=%s entries=%s segments=%s\n" "${WAL_ARCHIVE_DIR_RESOLVED:-none}" "$WAL_VERIFY_OK" "$WAL_ENTRY_COUNT" "$WAL_SEGMENT_COUNT"
        printf -- '- **WAL newest / RPO / max RPO:** %s (%s) / %ss / %ss (stale=%s, future=%s, rpo_ok=%s)\n' "${WAL_NEWEST_ENTRY:-none}" "${WAL_NEWEST_RECEIVED_AT:-unknown}" "${WAL_RPO_SECONDS:-unknown}" "$MAX_RPO_SECONDS" "$WAL_STALE" "$WAL_FUTURE" "$WAL_RPO_OK"
        printf -- "- **Offsite:** basebackup=%s wal=%s immutable=%s (local directories only; not cloud WORM)\n\n" "${BASE_OFFSITE_DIR_RESOLVED:-none}" "${WAL_OFFSITE_DIR_RESOLVED:-none}" "$OFFSITE_IMMUTABLE"
        if [ "$MODE" = pgrust ]; then
            printf '## Experimental pgrust-source encrypted PITR checks\n\n'
            printf "Experimental and **not production PITR evidence**. Requires \`--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR\`; native PostgreSQL 18 remains the supported production path.\n\n"
            printf '| Field | Value |\n| --- | --- |\n'
            printf '| pgrust artifact | %s |\n' "$(md_escape "${PGRUST_BIN_RESOLVED:-none}")"
            printf '| pgrust share | %s |\n' "$(md_escape "${PGRUST_SHAREDIR_RESOLVED:-none}")"
            printf '| pgrust version | %s |\n' "$(md_escape "${PGRUST_ARTIFACT_VERSION:-unknown}")"
            printf '| pgrust target postgres / psql | %s / %s |\n' "$(md_escape "${PGRUST_POSTGRES_BIN:-none}")" "$(md_escape "${PGRUST_PSQL_BIN:-none}")"
            printf '| pg_checksums | %s (kind=%s verified=%s) |\n' "$(md_escape "${PG_CHECKSUMS_BIN:-none}")" "${PG_CHECKSUMS_KIND:-none}" "$DRILL_CHECKSUM_VERIFIED"
            printf '| .pgrc archive parts / bytes | %s / %s |\n' "$WAL_PGRC_COUNT" "$WAL_PGRC_BYTES"
            printf '| .pgrc parts expected / ok | %s / %s |\n\n' "${EXPECT_PGRC_PARTS:-none}" "$([ -z "$EXPECT_PGRC_PARTS" ] || [ "$WAL_PGRC_COUNT" -eq "$EXPECT_PGRC_PARTS" ] && printf true || printf false)"
        fi
        printf '## Encrypted PITR drill\n\n'
        printf '| Field | Value |\n| --- | --- |\n'
        printf '| Requested / performed | %s / %s |\n' "$DRILL_REQUESTED" "$DRILL_PERFORMED"
        printf '| Skipped reason | %s |\n' "$(md_escape "${DRILL_SKIPPED_REASON:-none}")"
        printf '| Target | mode=%s time=%s lsn=%s timeline=%s |\n' "${DRILL_TARGET_MODE:-none}" "${DRILL_TARGET_TIME:-none}" "${DRILL_TARGET_LSN:-none}" "${DRILL_TARGET_TIMELINE:-none}"
        printf '| Verification | mode=%s tables=%s verify_sql=%s timeline=%s |\n' "${DRILL_VERIFY_MODE:-none}" "$TABLE_COUNT" "$VERIFY_SQL_COUNT" "${DRILL_TIMELINE:-none}"
        printf '| Verified | %s |\n' "$DRILL_VERIFIED"
        printf '| RTO / recovery seconds | %s / %s |\n' "${DRILL_RTO:-null}" "${DRILL_RECOVERY_SECONDS:-null}"
        printf '| RTO budget | max=%s rto_ok=%s |\n' "${MAX_RTO_SECONDS:-none}" "$DRILL_MAX_RTO_OK"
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
        printf '\n## Limits\n\n'
        printf -- '- Passphrase-only AES-256-CBC/PBKDF2 with encrypt-then-MAC HMAC-SHA256 (optional independent MAC key file or operator KMS/HSM unwrap hook; no built-in external KMS/HSM client, no AEAD/GCM, no automatic key rotation).\n'
        printf -- '- Local mode-0444/append-only offsite is not cloud object-lock/WORM or remote transport.\n'
        if [ "$MODE" = pgrust ]; then
            printf -- '- Experimental small-scale arm64 pgrust-source encrypted PITR cadence (production_supported=false); native PostgreSQL 18 remains the production PITR path; no x86_64/hosted CI/scale SLA.\n'
        else
            printf -- '- Native PostgreSQL 18 encrypted PITR cadence only; pgrust-source encrypted PITR cadence remains gated/experimental.\n'
        fi
    } > "$temp" || return 1
    chmod 600 "$temp" 2>/dev/null || true
    mv -- "$temp" "$target" || return 1
    TMP_REPORT_MD=""
    fsync_path "$(dirname -- "$target")" || true
    return 0
}

write_history_record() {
    local target=$1 line parent_dir need_newline=0
    local pgrc_ok_json scope_json experimental_json production_json
    parent_dir=$(dirname -- "$target")
    mkdir -p -- "$parent_dir" || return 1
    if [ -f "$target" ] && [ -s "$target" ]; then
        if [ -n "$(tail -c 1 "$target" 2>/dev/null || true)" ]; then
            need_newline=1
        fi
    fi
    if [ "$MODE" = pgrust ]; then
        experimental_json="true"
        production_json="false"
        scope_json=$(json_q "experimental-pgrust-source-encrypted-pitr-cadence")
    else
        experimental_json="false"
        production_json="true"
        scope_json=$(json_q "native-pg18-encrypted-pitr-cadence")
    fi
    if [ -z "$EXPECT_PGRC_PARTS" ] || [ "$WAL_PGRC_COUNT" -eq "$EXPECT_PGRC_PARTS" ]; then
        pgrc_ok_json="true"
    else
        pgrc_ok_json="false"
    fi
    local hist_mac_source hist_mac_id
    hist_mac_source=${BASE_MAC_SOURCE:-derived}
    hist_mac_id=${BASE_MAC_ID:-none}
    line=$(printf '{"schema":%s,"recorded_at_utc":%s,"recorded_at_epoch":%s,"status":%s,"exit_code":%s,"mode":%s,"verify_only":%s,"experimental":%s,"production_supported":%s,"scope":%s,"encryption":%s,"mac":%s,"mac_alg":%s,"mac_key_source":%s,"mac_key_id":%s,"authenticated":%s,"key_id":%s,"offsite":%s,"offsite_immutable":%s,"basebackup_dir":%s,"basebackup_label":%s,"basebackup_manifest":%s,"basebackup_age_seconds":%s,"rpo_seconds":%s,"max_age_seconds":%s,"max_rpo_seconds":%s,"age_ok":%s,"rpo_ok":%s,"wal_entry_count":%s,"wal_segment_count":%s,"wal_pgrc_part_count":%s,"wal_newest_entry":%s,"drill_requested":%s,"drill_performed":%s,"drill_verified":%s,"target_mode":%s,"target_time":%s,"target_lsn":%s,"timeline":%s,"rto_seconds":%s,"recovery_seconds":%s,"rto_ok":%s,"max_rto_seconds":%s,"temp_clean":%s,"source_flavor":%s,"target_flavor":%s,"gate_acknowledged":%s,"pgrust_bin":%s,"pgrust_sharedir":%s,"pgrc_archive_parts":%s,"pgrc_archive_bytes":%s,"pgrc_archive_parts_expected":%s,"pgrc_archive_parts_ok":%s,"pg_checksums_verified":%s,"warnings":%s,"errors":%s}' \
        "$(json_q "$HISTORY_SCHEMA")" \
        "$(json_q "$NOW_ISO")" \
        "$(json_nullable_num "$NOW_EPOCH")" \
        "$(json_q "$STATUS")" \
        "$EXIT_CODE" \
        "$(json_q "$MODE_STR")" \
        "$(json_b "$VERIFY_ONLY")" \
        "$experimental_json" \
        "$production_json" \
        "$scope_json" \
        "$(json_q "openssl-aes-256-cbc")" \
        "$(json_q "hmac-sha256")" \
        "$(json_q "hmac-sha256")" \
        "$(json_q "$hist_mac_source")" \
        "$(json_q "$hist_mac_id")" \
        "true" \
        "$(json_q "none")" \
        "$(json_b "$([ -n "$BASE_OFFSITE_DIR_RESOLVED" ] || [ -n "$WAL_OFFSITE_DIR_RESOLVED" ] && printf 1 || printf 0)")" \
        "$(json_b "$OFFSITE_IMMUTABLE")" \
        "$(json_nullable_q "$BACKUP_DIR_RESOLVED")" \
        "$(json_q "$LABEL")" \
        "$(json_nullable_q "$BASE_MANIFEST")" \
        "$(json_nullable_num "$BASE_AGE_SECONDS")" \
        "$(json_nullable_num "$WAL_RPO_SECONDS")" \
        "$MAX_AGE_SECONDS" \
        "$MAX_RPO_SECONDS" \
        "$(json_b "$BASE_AGE_OK")" \
        "$(json_b "$WAL_RPO_OK")" \
        "$WAL_ENTRY_COUNT" \
        "$WAL_SEGMENT_COUNT" \
        "$WAL_PGRC_COUNT" \
        "$(json_nullable_q "$WAL_NEWEST_ENTRY")" \
        "$(json_b "$DRILL_REQUESTED")" \
        "$(json_b "$DRILL_PERFORMED")" \
        "$(json_b "$DRILL_VERIFIED")" \
        "$(json_nullable_q "$DRILL_TARGET_MODE")" \
        "$(json_nullable_q "$DRILL_TARGET_TIME")" \
        "$(json_nullable_q "$DRILL_TARGET_LSN")" \
        "$(json_nullable_num "$DRILL_TIMELINE")" \
        "$(json_nullable_num "$DRILL_RTO")" \
        "$(json_nullable_num "$DRILL_RECOVERY_SECONDS")" \
        "$(json_b "$DRILL_MAX_RTO_OK")" \
        "$(json_nullable_num "$MAX_RTO_SECONDS")" \
        "$(json_b "$DRILL_TEMP_CLEAN")" \
        "$(json_q "$MODE")" \
        "$(json_q "$MODE")" \
        "true" \
        "$(json_nullable_q "$PGRUST_BIN_RESOLVED")" \
        "$(json_nullable_q "$PGRUST_SHAREDIR_RESOLVED")" \
        "$WAL_PGRC_COUNT" \
        "$WAL_PGRC_BYTES" \
        "$(json_nullable_num "$EXPECT_PGRC_PARTS")" \
        "$pgrc_ok_json" \
        "$(json_b "$DRILL_CHECKSUM_VERIFIED")" \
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
    write_history_record "$HISTORY_FILE" || fail_check "history-write" "failed to append encrypted PITR cadence history: $HISTORY_FILE"
fi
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
    if [ "$MODE" = pgrust ]; then
        printf '%s: PITR_ENCRYPTED_CADENCE_FAIL status=%s mode=%s flavor=pgrust experimental=true production_supported=false source_flavor=pgrust pgrust_bin=%s pgrc_parts=%s basebackup=%s label=%s base_age=%s rpo=%s drill_performed=%s rto=%s errors=%s warnings=%s\n' \
            "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${PGRUST_BIN_RESOLVED:-none}" "$WAL_PGRC_COUNT" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
            "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" "$DRILL_PERFORMED" \
            "${DRILL_RTO:-n/a}" "$ERROR_COUNT" "$WARNING_COUNT"
    else
        printf '%s: PITR_ENCRYPTED_CADENCE_FAIL status=%s mode=%s experimental=false production_supported=true basebackup=%s label=%s base_age=%s rpo=%s drill_performed=%s rto=%s errors=%s warnings=%s\n' \
            "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
            "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" "$DRILL_PERFORMED" \
            "${DRILL_RTO:-n/a}" "$ERROR_COUNT" "$WARNING_COUNT"
    fi
    exit 1
fi
if [ "$MODE" = pgrust ]; then
    printf '%s: PITR_ENCRYPTED_CADENCE_OK status=%s mode=%s flavor=pgrust experimental=true production_supported=false source_flavor=pgrust target_flavor=pgrust pgrust_bin=%s pgrc_parts=%s basebackup=%s label=%s base_age_seconds=%s rpo_seconds=%s wal_entries=%s wal_segments=%s drill_performed=%s rto_seconds=%s recovery_seconds=%s pg_checksums_verified=%s offsite=%s offsite_immutable=%s warnings=%s\n' \
        "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${PGRUST_BIN_RESOLVED:-none}" "$WAL_PGRC_COUNT" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
        "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" "$WAL_ENTRY_COUNT" "$WAL_SEGMENT_COUNT" \
        "$DRILL_PERFORMED" "${DRILL_RTO:-n/a}" "${DRILL_RECOVERY_SECONDS:-n/a}" "$DRILL_CHECKSUM_VERIFIED" \
        "base:${BASE_OFFSITE_DIR_RESOLVED:-none},wal:${WAL_OFFSITE_DIR_RESOLVED:-none}" "$OFFSITE_IMMUTABLE" "$WARNING_COUNT"
else
    printf '%s: PITR_ENCRYPTED_CADENCE_OK status=%s mode=%s experimental=false production_supported=true basebackup=%s label=%s base_age_seconds=%s rpo_seconds=%s wal_entries=%s wal_segments=%s drill_performed=%s rto_seconds=%s recovery_seconds=%s offsite=%s offsite_immutable=%s warnings=%s\n' \
        "$SCRIPT_NAME" "$STATUS" "$MODE_STR" "${BACKUP_DIR_RESOLVED:-none}" "$LABEL" \
        "${BASE_AGE_SECONDS:-unknown}" "${WAL_RPO_SECONDS:-unknown}" "$WAL_ENTRY_COUNT" "$WAL_SEGMENT_COUNT" \
        "$DRILL_PERFORMED" "${DRILL_RTO:-n/a}" "${DRILL_RECOVERY_SECONDS:-n/a}" \
        "base:${BASE_OFFSITE_DIR_RESOLVED:-none},wal:${WAL_OFFSITE_DIR_RESOLVED:-none}" "$OFFSITE_IMMUTABLE" "$WARNING_COUNT"
fi
exit 0
