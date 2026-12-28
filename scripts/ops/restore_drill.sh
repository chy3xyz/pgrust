#!/usr/bin/env bash
# Restore a custom-format logical dump into a disposable PostgreSQL 18
# instance and verify the restore. The target is either a fresh local cluster
# created with official PostgreSQL 18 initdb/postgres binaries (--mode local)
# or a disposable official postgres:18 Docker container (--mode docker).
#
# Safety:
#   - Never restores into an existing non-empty data directory.
#   - Local mode uses its own mktemp directory, a non-default port, a private
#     unix socket directory and listen_addresses='' (no TCP exposure).
#   - Shuts the server down and removes its own temporary directory unless
#     --keep is given.
#   - Never prints passwords; the disposable cluster uses trust auth on a
#     private unix socket only.
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"
# shellcheck source=scripts/ops/mac_key_lib.sh
. "$SCRIPT_DIR/mac_key_lib.sh"
REQUIRED_PG_MAJOR=18
DEFAULT_PORT=55432

PG_BIN=${PG_BIN:-}
DUMP_FILE=""
CHECKSUM_FILE=""
REQUIRE_CHECKSUM=0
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
META_MAC_KEY_SOURCE_COUNT=0
META_MAC_KEY_ID_COUNT=0
OPENSSL_BIN=${OPENSSL_BIN:-}
IS_ENCRYPTED=0
ENCRYPTION_MODE=""
META_KMS_KEY_ID=""
META_KMS_WRAP_SCHEME=""
META_WRAPPED_DEK=""
META_MAC_ALG=""
META_CIPHERTEXT_MAC=""
META_MAC_ALG_COUNT=0
META_CIPHERTEXT_MAC_COUNT=0
EFFECTIVE_KMS_KEY_ID=""
KMS_WRAP_SCHEME=operator-command-v1
DECRYPT_DIR=""
DECRYPT_FILE=""
RESTORE_DUMP=""
MODE=${RESTORE_DRILL_MODE:-local}
DOCKER_IMAGE=${RESTORE_DRILL_IMAGE:-postgres:18}
USER_DATA_DIR=""
PORT=$DEFAULT_PORT
TARGET_DB=restore_drill
TIMEOUT=60
KEEP=0
DRY_RUN=0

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

RUN_DIR=""
DATA_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
SERVER_PID=""
CONTAINER_NAME=""
CONTAINER_CREATED=0

usage() {
    cat <<'EOF'
Usage: restore_drill.sh --dump FILE [options]

Restore a pg_dump -Fc custom-format dump into a disposable, brand-new
PostgreSQL 18 instance, verify the restore exit code and optional table
row counts / checksums / SQL assertions, then shut down and clean up.

Required:
  --dump FILE             Custom-format dump file (e.g. from backup_logical.sh).

Dump integrity:
  --checksum-file FILE    SHA-256 file to verify (default: FILE.sha256 if it
                          exists). Format: "<64 hex>  <basename>".
  --require-checksum      Fail if no checksum file is found. Required
                          automatically for encrypted dumps.
  --passphrase-file FILE  Decryption passphrase (first line) for encrypted
                          dumps (<base>.dump.enc, or .meta encryption=). Also
                          reads BACKUP_ENCRYPT_PASSPHRASE_FILE. The passphrase
                          is never printed or passed in argv (OpenSSL reads
                          -pass file:<path>). The ciphertext SHA-256 and
                          encrypt-then-MAC HMAC-SHA256 (mac_alg=hmac-sha256,
                          ciphertext_mac in .meta, authenticated over
                          ciphertext + other .meta lines) are verified before
                          decryption; missing/tampered MAC fails closed. The
                          decrypted dump is written only to a private
                          0700 temporary directory that is removed on exit even
                          with --keep.
  --kms-unwrap-command CMD
                          Operator KMS/HSM unwrap command for kms-envelope
                          dumps (or BACKUP_KMS_UNWRAP_COMMAND). Executed
                          intentionally via /bin/sh -c CMD. Contract: receives
                          the wrapped key bytes from metadata on stdin, writes
                          the raw 32-byte DEK to stdout, exits 0; environment
                          KMS_KEY_ID is set to metadata kms_key_id. Output must
                          be exactly 32 bytes or restore fails closed. stderr is
                          captured and never printed; the DEK is passed to
                          OpenSSL only through a private pipe, never argv/logs.
  --kms-key-id ID         Optional expected key id (or BACKUP_KMS_KEY_ID). If
                          supplied it must match .meta kms_key_id, otherwise the
                          restore fails closed. The metadata key id is used for
                          KMS_KEY_ID when this option is omitted.
  --mac-key-file FILE     Independent MAC key file for artifacts with
                          mac_key_source=independent (raw >=32 bytes, regular
                          non-symlink, owner-only mode such as 0600; or
                          BACKUP_MAC_KEY_FILE). When omitted (or when metadata
                          says mac_key_source=derived), the W226 derived MAC key
                          is used. Supplying an independent key for a derived
                          artifact or omitting it for an independent artifact
                          fails closed. Key bytes are never printed or passed in
                          argv.
  --mac-kms-unwrap-command CMD
                          Operator KMS/HSM unwrap hook for the independent MAC
                          key (or BACKUP_MAC_KMS_UNWRAP_COMMAND), mutually
                          exclusive with --mac-key-file: command reads optional
                          envelope bytes on stdin (or EOF), writes raw >=32-byte
                          MAC key to stdout, env MAC_KEY_ID is set; output is
                          kept only in a private 0600 temp file and removed on
                          exit; stderr suppressed.
  --mac-kms-envelope-file FILE
                          Optional envelope bytes on the KMS unwrap hook's stdin
                          (or BACKUP_MAC_KMS_ENVELOPE_FILE).
  --mac-key-id ID         Optional expected/recorded MAC key identifier
                          [A-Za-z0-9._:@-]+ (or BACKUP_MAC_KEY_ID); must match
                          metadata mac_key_id when metadata uses an independent
                          key. When omitted for a file key, key id is the
                          non-secret fingerprint sha256:<first 16 hex>.

Target / mode:
  --mode local|docker     local (default): initdb + postgres on a non-default
                          port in a disposable mktemp directory. Requires
                          official PostgreSQL 18 server+client binaries in
                          --pg-bin / PG_BIN (initdb, postgres, pg_restore,
                          psql). docker: disposable official postgres:18
                          container (no published ports, --network none).
  --pg-bin DIR            Directory with official PostgreSQL 18 binaries
                          (or PG_BIN). Local mode only. pgrust tarballs do NOT
                          contain pg_restore; use official PG18 tools or
                          --mode docker.
  --docker-image IMAGE    Docker image for --mode docker (default postgres:18
                          or RESTORE_DRILL_IMAGE). The image must already exist
                          locally; the script never pulls images.
  --data-dir DIR          Optional local disposable data directory. Must not
                          exist or must be an empty directory; refuses
                          non-empty directories and PGDATA. Owned/removed
                          unless --keep. Not valid with --mode docker.
  --port PORT             Local port (default 55432; must not be 5432).
  --target-db NAME        Database created in the disposable cluster
                          (default restore_drill; simple identifier only).
  --timeout SECONDS       Startup/readiness timeout (default 60).

Verification:
  --table TABLE           Repeatable. Table (table or schema.table) to verify:
                          checks it exists and reports its row count. Use
                          --expect-rows / --expect-checksum to assert values.
  --expect-rows T=N       Repeatable. Assert TABLE has exactly N rows.
  --expect-checksum T=MD5 Repeatable. Assert TABLE's deterministic checksum
                          (md5 over sorted row md5s) equals MD5 (32 hex).
  --verify-sql SQL        Repeatable. SQL returning a single truthy scalar
                          (t/true/1/ok/yes). Nonzero psql exit or false value
                          fails the drill. Example:
                          --verify-sql "SELECT count(*) = 42 FROM public.t"

Lifecycle:
  --keep                  Leave the disposable local data dir / Docker
                          container in place after shutdown for inspection.
  --dry-run, --check      Validate arguments, tools, dump/checksum and target
                          safety rules, then exit without starting a server.
  -h, --help              Show this help.

Notes:
  - Local mode creates a checksummed cluster (initdb --data-checksums) with
    UTF8 encoding, trust auth on a private unix socket, and listen_addresses=''.
  - pg_restore runs with --exit-on-error --no-owner --no-privileges
    --no-tablespaces so a fresh cluster without source roles/tablespaces can
    be used; pre-create roles/tablespaces manually if you need exact restore.
  - The dump must be readable by the current user; it is not modified.
  - A table checksum query sorts md5(t::text) for the whole table; use small or
    bounded verification tables (or --verify-sql) on very large databases.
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

is_valid_db_name() {
    local re='^[A-Za-z_][A-Za-z0-9_]*$'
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
    case "$spec" in
        *=*) ;;
        *) usage_error "--expect-checksum expects TABLE=MD5, got '$spec'" ;;
    esac
    key=${spec%%=*}
    val=${spec#*=}
    if ! is_valid_table_name "$key"; then
        usage_error "invalid table name in --expect-checksum: '$key'"
    fi
    local re='^[0-9a-fA-F]{32}$'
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

while [ $# -gt 0 ]; do
    case "$1" in
        --dump)
            need_value "$1" "$#"
            DUMP_FILE=$2
            shift 2
            ;;
        --dump=*)
            DUMP_FILE=${1#*=}
            shift
            ;;
        --checksum-file)
            need_value "$1" "$#"
            CHECKSUM_FILE=$2
            shift 2
            ;;
        --checksum-file=*)
            CHECKSUM_FILE=${1#*=}
            shift
            ;;
        --require-checksum)
            REQUIRE_CHECKSUM=1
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
        --mode)
            need_value "$1" "$#"
            MODE=$2
            shift 2
            ;;
        --mode=*)
            MODE=${1#*=}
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
        --docker-image)
            need_value "$1" "$#"
            DOCKER_IMAGE=$2
            shift 2
            ;;
        --docker-image=*)
            DOCKER_IMAGE=${1#*=}
            shift
            ;;
        --data-dir)
            need_value "$1" "$#"
            USER_DATA_DIR=$2
            shift 2
            ;;
        --data-dir=*)
            USER_DATA_DIR=${1#*=}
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
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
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

[ -n "$DUMP_FILE" ] || usage_error "missing --dump FILE"
case "$MODE" in
    local|docker) ;;
    *) usage_error "--mode must be local or docker" ;;
esac
if ! is_valid_db_name "$TARGET_DB"; then
    usage_error "--target-db must be a simple identifier [A-Za-z_][A-Za-z0-9_]*"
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
if [ -n "$MAC_KEY_FILE" ] && [ -n "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-key-file and --mac-kms-unwrap-command are mutually exclusive"
fi
if [ -n "$MAC_KMS_ENVELOPE_FILE" ] && [ -z "$MAC_KMS_UNWRAP_COMMAND" ]; then
    usage_error "--mac-kms-envelope-file requires --mac-kms-unwrap-command"
fi
if [ "$MAC_KEY_ID_ARG_SET" -eq 1 ] || [ -n "$MAC_KEY_ID_OPT" ]; then
    mac_key_validate_key_id "$MAC_KEY_ID_OPT" || usage_error "$MAC_KEY_ERROR"
fi
if [ "$MODE" = docker ]; then
    if [ -n "$USER_DATA_DIR" ]; then
        usage_error "--data-dir is only valid with --mode local"
    fi
    if [ -n "$PG_BIN" ]; then
        warn "--pg-bin is ignored in --mode docker"
    fi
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

if [ ! -e "$DUMP_FILE" ]; then
    die "dump file does not exist: $DUMP_FILE"
fi
if [ ! -f "$DUMP_FILE" ]; then
    die "dump path is not a regular file: $DUMP_FILE"
fi
if [ ! -r "$DUMP_FILE" ]; then
    die "dump file is not readable: $DUMP_FILE"
fi
if [ ! -s "$DUMP_FILE" ]; then
    die "dump file is empty: $DUMP_FILE"
fi

# --- Helper functions -------------------------------------------------------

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

resolve_hmac_helper() {
    if [ ! -f "$HMAC_HELPER" ] || [ ! -r "$HMAC_HELPER" ]; then
        die "shared HMAC helper is missing or unreadable: $HMAC_HELPER"
    fi
    if ! command -v perl >/dev/null 2>&1; then
        die "perl is required for HMAC-SHA256 authentication (Digest::SHA core module)"
    fi
}

verify_meta_mac() {
    local meta=$1 data=$2 key_file=$3 key_mode=$4 label=$5
    resolve_hmac_helper
    if [ "$MAC_KEY_RESOLVED_SOURCE" = independent ]; then
        [ -n "$MAC_KEY_RESOLVED_PATH" ] && [ -f "$MAC_KEY_RESOLVED_PATH" ] && [ -r "$MAC_KEY_RESOLVED_PATH" ] \
            || die "resolved independent MAC key material is missing or unreadable: $label"
        if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
            | perl "$HMAC_HELPER" --mac-key-file "$MAC_KEY_RESOLVED_PATH" \
                --data "$data" --context-file - --check "$META_CIPHERTEXT_MAC" >/dev/null 2>&1; then
            die "ciphertext MAC verification failed (wrong MAC key or tampered ciphertext/metadata): $label"
        fi
        return 0
    fi
    if ! sed -e '/^mac_alg=/d' -e '/^ciphertext_mac=/d' "$meta" \
        | perl "$HMAC_HELPER" --key-file "$key_file" --key-mode "$key_mode" \
            --data "$data" --context-file - --check "$META_CIPHERTEXT_MAC" >/dev/null 2>&1; then
        die "ciphertext MAC verification failed (wrong passphrase/key or tampered ciphertext/metadata): $label"
    fi
}

verify_dump_checksum() {
    local dump=$1
    local cksum_file=${CHECKSUM_FILE:-}
    local expected actual expected_lc actual_lc
    if [ -z "$cksum_file" ]; then
        if [ -f "${dump}.sha256" ]; then
            cksum_file="${dump}.sha256"
        fi
    fi
    if [ -z "$cksum_file" ]; then
        if [ "$REQUIRE_CHECKSUM" -eq 1 ]; then
            die "checksum file required but not found: ${dump}.sha256"
        fi
        warn "no checksum file found for dump (expected ${dump}.sha256); skipping sha256 verification"
        return 0
    fi
    [ -r "$cksum_file" ] || die "checksum file is not readable: $cksum_file"
    expected=$(awk 'NR == 1 { print $1 }' "$cksum_file")
    case "$expected" in
        ''|*[!0-9a-fA-F]*) die "invalid sha256 in checksum file: $cksum_file" ;;
    esac
    if [ "${#expected}" -ne 64 ]; then
        die "sha256 in checksum file must be 64 hex characters: $cksum_file"
    fi
    if ! actual=$(sha256_file "$dump"); then
        die "neither sha256sum nor shasum is available to verify dump"
    fi
    expected_lc=$(printf '%s' "$expected" | tr 'A-F' 'a-f')
    actual_lc=$(printf '%s' "$actual" | tr 'A-F' 'a-f')
    if [ "$expected_lc" != "$actual_lc" ]; then
        die "dump checksum mismatch for $dump (expected $expected_lc, got $actual_lc)"
    fi
    info "dump checksum OK: $cksum_file"
}

escape_conf_squote() {
    printf '%s' "$1" | sed "s/'/''/g"
}

resolve_local_tool() {
    local tool=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). pgrust release tarballs do not ship pg_restore; point PG_BIN/--pg-bin at official PostgreSQL 18 server+client binaries or use --mode docker."
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 server+client binaries, set PG_BIN/--pg-bin, or use --mode docker. pgrust does not ship pg_restore."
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

check_local_target_dir() {
    local dir=$1
    local canonical pgdata_canonical
    case "$dir" in
        /) die "refusing to use / as --data-dir" ;;
    esac
    if [ -n "${HOME:-}" ] && [ "$dir" = "$HOME" ]; then
        die "refusing to use HOME as --data-dir: $dir"
    fi
    if [ -e "$dir" ]; then
        if [ ! -d "$dir" ]; then
            die "--data-dir exists and is not a directory: $dir"
        fi
        canonical=$(cd "$dir" && pwd -P) || die "cannot resolve --data-dir: $dir"
        if [ "$canonical" = "/" ]; then
            die "refusing to use / as --data-dir"
        fi
        if [ -n "${HOME:-}" ]; then
            local home_canonical
            home_canonical=$(cd "$HOME" 2>/dev/null && pwd -P || printf '%s' "$HOME")
            if [ "$canonical" = "$home_canonical" ]; then
                die "refusing to use HOME as --data-dir: $dir"
            fi
        fi
        if [ -n "${PGDATA:-}" ]; then
            pgdata_canonical=$(cd "$PGDATA" 2>/dev/null && pwd -P || printf '%s' "$PGDATA")
            if [ "$canonical" = "$pgdata_canonical" ]; then
                die "refusing --data-dir equal to PGDATA: $dir"
            fi
        fi
        if [ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
            die "refusing to restore into non-empty --data-dir: $dir"
        fi
    fi
}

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

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${DECRYPT_DIR:-}" ] && [ -d "$DECRYPT_DIR" ]; then
        rm -rf -- "$DECRYPT_DIR"
    fi
    if [ -n "${MAC_KEY_TMP_DIR:-}" ] && [ -d "$MAC_KEY_TMP_DIR" ]; then
        rm -rf -- "$MAC_KEY_TMP_DIR"
    fi
    if [ "$MODE" = local ]; then
        stop_local_server
        if [ -n "${DATA_DIR:-}" ] && [ -f "$DATA_DIR/.pgrust_restore_drill_owned" ]; then
            if [ "$KEEP" -eq 1 ]; then
                info "keeping disposable data directory: $DATA_DIR"
            else
                rm -rf -- "$DATA_DIR"
            fi
        fi
        if [ -n "${RUN_DIR:-}" ]; then
            if [ "$KEEP" -eq 1 ]; then
                info "keeping run directory/logs: $RUN_DIR"
            else
                rm -rf -- "$RUN_DIR"
            fi
        fi
    else
        if [ "$CONTAINER_CREATED" -eq 1 ] && [ -n "${CONTAINER_NAME:-}" ]; then
            if [ "$KEEP" -eq 1 ]; then
                info "keeping disposable container: $CONTAINER_NAME (remove with: docker rm -f $CONTAINER_NAME)"
            else
                docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
            fi
        fi
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Resolve tools / preflight ---------------------------------------------

if [ "$MODE" = local ]; then
    INITDB_BIN=$(resolve_local_tool initdb)
    POSTGRES_BIN=$(resolve_local_tool postgres)
    PG_RESTORE_BIN=$(resolve_local_tool pg_restore)
    PSQL_BIN=$(resolve_local_tool psql)
    check_pg_major initdb "$INITDB_BIN"
    check_pg_major postgres "$POSTGRES_BIN"
    check_pg_major pg_restore "$PG_RESTORE_BIN"
    check_pg_major psql "$PSQL_BIN"
else
    if ! command -v docker >/dev/null 2>&1; then
        die "--mode docker requires the docker CLI on PATH"
    fi
    if ! docker image inspect "$DOCKER_IMAGE" >/dev/null 2>&1; then
        die "Docker image '$DOCKER_IMAGE' is not available locally; pull it first (docker pull $DOCKER_IMAGE) or pass --docker-image. The script never pulls images automatically."
    fi
fi

# --- Detect and decrypt encrypted dumps ------------------------------------

META_FILE="${DUMP_FILE}.meta"
META_ENCRYPTION=""
if [ -e "$META_FILE" ]; then
    [ -f "$META_FILE" ] || die "dump metadata path is not a regular file: $META_FILE"
    [ -r "$META_FILE" ] || die "dump metadata file is not readable: $META_FILE"
    META_ENCRYPTION=$(sed -n 's/^encryption=//p' "$META_FILE" | head -n 1 | tr -d '\r')
fi
case "$DUMP_FILE" in
    *.enc) IS_ENCRYPTED=1 ;;
esac
if [ -n "$META_ENCRYPTION" ]; then
    case "$META_ENCRYPTION" in
        none)
            if [ "$IS_ENCRYPTED" -eq 1 ]; then
                die "dump filename ends in .enc but metadata says encryption=none: $META_FILE"
            fi
            ;;
        openssl-aes-256-cbc)
            IS_ENCRYPTED=1
            ENCRYPTION_MODE=openssl-aes-256-cbc
            ;;
        kms-envelope)
            IS_ENCRYPTED=1
            ENCRYPTION_MODE=kms-envelope
            ;;
        *)
            die "unsupported dump encryption '$META_ENCRYPTION' in $META_FILE"
            ;;
    esac
fi
if [ "$IS_ENCRYPTED" -eq 1 ] && [ -z "$ENCRYPTION_MODE" ]; then
    ENCRYPTION_MODE=openssl-aes-256-cbc
fi
if [ "$IS_ENCRYPTED" -eq 1 ] && [ -e "$META_FILE" ]; then
    META_CIPHER=$(sed -n 's/^cipher=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_KDF=$(sed -n 's/^kdf=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_KDF_ITER=$(sed -n 's/^kdf_iter=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_KDF_DIGEST=$(sed -n 's/^kdf_digest=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    if [ -n "$META_CIPHER" ] && [ "$META_CIPHER" != aes-256-cbc ]; then
        die "unsupported dump cipher '$META_CIPHER' in $META_FILE"
    fi
    if [ -n "$META_KDF" ] && [ "$META_KDF" != pbkdf2 ]; then
        die "unsupported dump kdf '$META_KDF' in $META_FILE"
    fi
    if [ -n "$META_KDF_ITER" ] && [ "$META_KDF_ITER" != 200000 ]; then
        die "unsupported dump kdf_iter '$META_KDF_ITER' in $META_FILE (expected 200000)"
    fi
    if [ -n "$META_KDF_DIGEST" ] && [ "$META_KDF_DIGEST" != sha256 ]; then
        die "unsupported dump kdf_digest '$META_KDF_DIGEST' in $META_FILE (expected sha256)"
    fi
    META_MAC_ALG=$(sed -n 's/^mac_alg=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_CIPHERTEXT_MAC=$(sed -n 's/^ciphertext_mac=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    META_MAC_ALG_COUNT=$(grep -c '^mac_alg=' "$META_FILE" || true)
    META_CIPHERTEXT_MAC_COUNT=$(grep -c '^ciphertext_mac=' "$META_FILE" || true)
    META_MAC_KEY_SOURCE_COUNT=$(grep -c '^mac_key_source=' "$META_FILE" || true)
    META_MAC_KEY_ID_COUNT=$(grep -c '^mac_key_id=' "$META_FILE" || true)
    if [ "$META_MAC_KEY_SOURCE_COUNT" -eq 0 ] && [ "$META_MAC_KEY_ID_COUNT" -eq 0 ]; then
        META_MAC_KEY_SOURCE=derived
        META_MAC_KEY_ID=none
    elif [ "$META_MAC_KEY_SOURCE_COUNT" -eq 1 ] && [ "$META_MAC_KEY_ID_COUNT" -eq 1 ]; then
        META_MAC_KEY_SOURCE=$(sed -n 's/^mac_key_source=//p' "$META_FILE" | head -n 1 | tr -d '\r')
        META_MAC_KEY_ID=$(sed -n 's/^mac_key_id=//p' "$META_FILE" | head -n 1 | tr -d '\r')
    else
        die "encrypted dump metadata must contain mac_key_source and mac_key_id together or neither (source=$META_MAC_KEY_SOURCE_COUNT id=$META_MAC_KEY_ID_COUNT): $META_FILE"
    fi
    if ! mac_key_validate_meta "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID"; then
        die "$MAC_KEY_ERROR: $META_FILE"
    fi
    META_MAC_KEY_SOURCE=$MAC_KEY_META_SOURCE
    META_MAC_KEY_ID=$MAC_KEY_META_ID
    if [ "$ENCRYPTION_MODE" = kms-envelope ]; then
        META_KMS_KEY_ID=$(sed -n 's/^kms_key_id=//p' "$META_FILE" | head -n 1 | tr -d '\r')
        META_KMS_WRAP_SCHEME=$(sed -n 's/^kms_wrap_scheme=//p' "$META_FILE" | head -n 1 | tr -d '\r')
        META_WRAPPED_DEK=$(sed -n 's/^wrapped_dek=//p' "$META_FILE" | head -n 1 | tr -d '\r')
        case "$META_KMS_KEY_ID" in
            ''|*[!A-Za-z0-9._:@-]*)
                die "missing or invalid kms_key_id in metadata: $META_FILE"
                ;;
        esac
        if [ "$META_KMS_WRAP_SCHEME" != "$KMS_WRAP_SCHEME" ]; then
            die "unsupported kms_wrap_scheme '$META_KMS_WRAP_SCHEME' in $META_FILE (expected $KMS_WRAP_SCHEME)"
        fi
        case "$META_WRAPPED_DEK" in
            ''|*[!A-Za-z0-9+/=]*)
                die "missing or invalid wrapped_dek in metadata: $META_FILE"
                ;;
        esac
        if [ "${#META_WRAPPED_DEK}" -gt 32768 ]; then
            die "wrapped_dek in metadata is too large: $META_FILE"
        fi
    fi
fi

if [ "$IS_ENCRYPTED" -eq 1 ]; then
    if [ ! -e "$META_FILE" ] || [ ! -f "$META_FILE" ]; then
        die "encrypted dump requires metadata with mac_alg=hmac-sha256 and ciphertext_mac: $DUMP_FILE"
    fi
    if [ "$META_MAC_ALG_COUNT" -ne 1 ] || [ "$META_CIPHERTEXT_MAC_COUNT" -ne 1 ]; then
        die "encrypted dump metadata must contain exactly one mac_alg and ciphertext_mac line: $META_FILE"
    fi
    if [ "$META_MAC_ALG" != "hmac-sha256" ]; then
        die "unsupported or missing mac_alg '$META_MAC_ALG' in metadata (expected hmac-sha256): $META_FILE"
    fi
    case "$META_CIPHERTEXT_MAC" in
        ''|*[!0-9a-fA-F]*) die "missing or invalid ciphertext_mac in metadata (expected 64 hex): $META_FILE" ;;
    esac
    if [ "${#META_CIPHERTEXT_MAC}" -ne 64 ]; then
        die "ciphertext_mac in metadata must be 64 hex characters: $META_FILE"
    fi
    META_CIPHERTEXT_MAC=$(printf '%s' "$META_CIPHERTEXT_MAC" | tr 'A-F' 'a-f')
    if [ "$ENCRYPTION_MODE" = kms-envelope ]; then
        if [ -n "$PASSPHRASE_FILE" ]; then
            die "--passphrase-file is not valid for kms-envelope dump; use --kms-unwrap-command CMD or BACKUP_KMS_UNWRAP_COMMAND: $DUMP_FILE"
        fi
        if [ -z "$KMS_UNWRAP_COMMAND" ]; then
            die "kms-envelope dump requires --kms-unwrap-command CMD or BACKUP_KMS_UNWRAP_COMMAND: $DUMP_FILE"
        fi
        if [ -n "$KMS_KEY_ID" ] && [ "$KMS_KEY_ID" != "$META_KMS_KEY_ID" ]; then
            die "kms key id mismatch: supplied '$KMS_KEY_ID' does not match metadata kms_key_id '$META_KMS_KEY_ID': $DUMP_FILE"
        fi
        EFFECTIVE_KMS_KEY_ID=$META_KMS_KEY_ID
    else
        if [ -z "$PASSPHRASE_FILE" ]; then
            die "encrypted dump requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE: $DUMP_FILE"
        fi
        [ -e "$PASSPHRASE_FILE" ] || die "passphrase file does not exist: $PASSPHRASE_FILE"
        [ -f "$PASSPHRASE_FILE" ] || die "passphrase file is not a regular file: $PASSPHRASE_FILE"
        [ -r "$PASSPHRASE_FILE" ] || die "passphrase file is not readable: $PASSPHRASE_FILE"
        IFS= read -r PASSPHRASE_FIRST_LINE < "$PASSPHRASE_FILE" || true
        if [ -z "${PASSPHRASE_FIRST_LINE:-}" ]; then
            die "passphrase file first line is empty: $PASSPHRASE_FILE"
        fi
        unset PASSPHRASE_FIRST_LINE
    fi
    if [ -n "$OPENSSL_BIN" ]; then
        [ -x "$OPENSSL_BIN" ] || die "OPENSSL_BIN is not executable: $OPENSSL_BIN"
    else
        if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
            die "openssl not found on PATH; install OpenSSL or set OPENSSL_BIN to restore an encrypted dump"
        fi
    fi
    if ! mac_key_resolve_verify "$META_MAC_KEY_SOURCE" "$META_MAC_KEY_ID" \
        "$MAC_KEY_FILE" "$MAC_KMS_UNWRAP_COMMAND" "$MAC_KMS_ENVELOPE_FILE" "$MAC_KEY_ID_OPT"; then
        die "$MAC_KEY_ERROR: $DUMP_FILE"
    fi
    REQUIRE_CHECKSUM=1
elif [ -n "$PASSPHRASE_FILE" ]; then
    warn "passphrase file supplied but dump is not encrypted; ignoring"
fi
if [ "$IS_ENCRYPTED" -ne 1 ]; then
    if [ -e "$META_FILE" ] && { [ "$(grep -c '^mac_key_source=' "$META_FILE" || true)" -ne 0 ] || [ "$(grep -c '^mac_key_id=' "$META_FILE" || true)" -ne 0 ]; }; then
        die "plaintext dump metadata unexpectedly declares mac_key_source/mac_key_id fields: $META_FILE"
    fi
    if [ -n "$MAC_KEY_FILE" ] || [ -n "$MAC_KMS_UNWRAP_COMMAND" ] || [ -n "$MAC_KMS_ENVELOPE_FILE" ] || [ -n "$MAC_KEY_ID_OPT" ]; then
        warn "independent MAC key configuration supplied but dump is not encrypted; ignoring"
    fi
fi

verify_dump_checksum "$DUMP_FILE"

if [ "$IS_ENCRYPTED" -eq 1 ] && [ "$ENCRYPTION_MODE" != kms-envelope ]; then
    verify_meta_mac "$META_FILE" "$DUMP_FILE" "$PASSPHRASE_FILE" passphrase "$DUMP_FILE"
fi

if [ "$IS_ENCRYPTED" -eq 1 ]; then
    DECRYPT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-restore-decrypt.XXXXXX") || die "cannot create temporary decryption directory"
    chmod 700 "$DECRYPT_DIR" || die "cannot secure temporary decryption directory"
    DECRYPT_FILE="$DECRYPT_DIR/decrypted.dump"
    if [ "$ENCRYPTION_MODE" = kms-envelope ]; then
        WRAPPED_FILE="$DECRYPT_DIR/wrapped_dek.bin"
        UNWRAPPED_FILE="$DECRYPT_DIR/dek.bin"
        if ! printf '%s' "$META_WRAPPED_DEK" | "$OPENSSL_BIN" base64 -d -A > "$WRAPPED_FILE" 2>"$DECRYPT_DIR/base64.log"; then
            die "failed to decode wrapped_dek from metadata: $META_FILE"
        fi
        chmod 600 "$WRAPPED_FILE" 2>/dev/null || true
        WRAPPED_BYTES=$(wc -c < "$WRAPPED_FILE" | tr -d ' ')
        if [ -z "$WRAPPED_BYTES" ] || [ "$WRAPPED_BYTES" -lt 1 ] || [ "$WRAPPED_BYTES" -gt 16384 ]; then
            die "invalid wrapped_dek size '$WRAPPED_BYTES' in metadata: $META_FILE"
        fi
        : > "$UNWRAPPED_FILE" || die "cannot create private unwrap output file"
        chmod 600 "$UNWRAPPED_FILE" 2>/dev/null || true
        set +e
        ( ulimit -f 128 2>/dev/null || true; KMS_KEY_ID="$EFFECTIVE_KMS_KEY_ID" /bin/sh -c "$KMS_UNWRAP_COMMAND" ) \
            < "$WRAPPED_FILE" > "$UNWRAPPED_FILE" 2> "$DECRYPT_DIR/kms-unwrap.log"
        UNWRAP_RC=$?
        set -e
        rm -f -- "$DECRYPT_DIR/kms-unwrap.log" "$WRAPPED_FILE"
        if [ "$UNWRAP_RC" -ne 0 ]; then
            die "failed to unwrap backup data encryption key (kms unwrap command failed; wrong key or key_id): $DUMP_FILE"
        fi
        UNWRAPPED_BYTES=$(wc -c < "$UNWRAPPED_FILE" | tr -d ' ')
        if [ "$UNWRAPPED_BYTES" != 32 ]; then
            die "kms unwrap command returned $UNWRAPPED_BYTES bytes (expected exactly 32): $DUMP_FILE"
        fi
        verify_meta_mac "$META_FILE" "$DUMP_FILE" "$UNWRAPPED_FILE" raw "$DUMP_FILE"
        DEK_HEX=$(od -An -tx1 -v "$UNWRAPPED_FILE" | tr -d ' \n')
        rm -f -- "$UNWRAPPED_FILE"
        case "$DEK_HEX" in
            ''|*[!0-9a-f]*) die "failed to encode unwrapped DEK" ;;
        esac
        if [ "${#DEK_HEX}" -ne 64 ]; then
            die "unwrapped DEK encoding has unexpected length ${#DEK_HEX}"
        fi
        set +e
        "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 \
            -pass fd:3 -in "$DUMP_FILE" -out "$DECRYPT_FILE" \
            >/dev/null 2>"$DECRYPT_DIR/openssl.log" \
            3< <(printf '%s\n' "$DEK_HEX")
        DECRYPT_RC=$?
        set -e
        unset DEK_HEX
        if [ "$DECRYPT_RC" -ne 0 ]; then
            die "failed to decrypt backup (wrong key or corrupt ciphertext): $DUMP_FILE"
        fi
    else
        if ! "$OPENSSL_BIN" enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 \
                -pass "file:$PASSPHRASE_FILE" -in "$DUMP_FILE" -out "$DECRYPT_FILE" \
                >/dev/null 2>"$DECRYPT_DIR/openssl.log"; then
            die "failed to decrypt backup (wrong passphrase or corrupt ciphertext): $DUMP_FILE"
        fi
    fi
    chmod 600 "$DECRYPT_FILE" 2>/dev/null || true
    if [ ! -s "$DECRYPT_FILE" ]; then
        die "decrypted dump is empty: $DUMP_FILE"
    fi
    RESTORE_DUMP=$DECRYPT_FILE
    info "decrypted encrypted dump in private temporary directory (ciphertext checksum + HMAC-SHA256 MAC OK; authenticated metadata+ciphertext)"
else
    RESTORE_DUMP=$DUMP_FILE
fi

if [ "$MODE" = local ]; then
    if ! "$PG_RESTORE_BIN" --list "$RESTORE_DUMP" >/dev/null 2>&1; then
        die "dump does not look like a readable pg_dump custom-format archive: $DUMP_FILE"
    fi
    if [ -n "$USER_DATA_DIR" ]; then
        check_local_target_dir "$USER_DATA_DIR"
    fi
fi

if [ "$TABLE_COUNT" -eq 0 ] && [ "$VERIFY_SQL_COUNT" -eq 0 ]; then
    warn "no --table or --verify-sql verification supplied; only the restore exit code will be verified"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK (mode=$MODE, dump=$DUMP_FILE, target_db=$TARGET_DB, tables=$TABLE_COUNT, verify_sql=$VERIFY_SQL_COUNT)"
    if [ "$IS_ENCRYPTED" -eq 1 ]; then
        if [ "$ENCRYPTION_MODE" = kms-envelope ]; then
            info "dry-run: encrypted=yes encryption=kms-envelope kms_key_id=$META_KMS_KEY_ID mac=hmac-sha256 mac_key_source=$META_MAC_KEY_SOURCE mac_key_id=$META_MAC_KEY_ID (ciphertext sha256 + MAC verified before unwrap/decryption)"
        else
            info "dry-run: encrypted=yes mac=hmac-sha256 mac_key_source=$META_MAC_KEY_SOURCE mac_key_id=$META_MAC_KEY_ID (ciphertext sha256 + MAC verified before decryption)"
        fi
    fi
    if [ "$MODE" = local ]; then
        info "dry-run: would initdb a checksummed UTF8 cluster on port $PORT and restore into disposable target"
    else
        info "dry-run: would start disposable container from $DOCKER_IMAGE (no published ports) and restore into target"
    fi
    exit 0
fi

# --- Connection helpers -----------------------------------------------------

psql_postgres() {
    if [ "$MODE" = docker ]; then
        docker exec -i "$CONTAINER_NAME" psql -X -w -v ON_ERROR_STOP=1 \
            -h 127.0.0.1 -p 5432 -U postgres -d postgres "$@"
    else
        "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 \
            -h "$SOCKET_DIR" -p "$PORT" -U postgres -d postgres "$@"
    fi
}

psql_target() {
    if [ "$MODE" = docker ]; then
        docker exec -i "$CONTAINER_NAME" psql -X -w -v ON_ERROR_STOP=1 \
            -h 127.0.0.1 -p 5432 -U postgres -d "$TARGET_DB" "$@"
    else
        "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 \
            -h "$SOCKET_DIR" -p "$PORT" -U postgres -d "$TARGET_DB" "$@"
    fi
}

wait_local_ready() {
    local i=0
    while [ "$i" -lt "$TIMEOUT" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            wait "$SERVER_PID" 2>/dev/null || true
            SERVER_PID=""
            return 1
        fi
        if "$PSQL_BIN" -X -w -h "$SOCKET_DIR" -p "$PORT" -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

start_local_server() {
    RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-restore-drill.XXXXXX") || die "cannot create temporary directory"
    SOCKET_DIR="$RUN_DIR/socket"
    SERVER_LOG="$RUN_DIR/postgres.log"
    mkdir -p -- "$SOCKET_DIR" || die "cannot create socket directory"

    if [ -n "$USER_DATA_DIR" ]; then
        if [ -d "$USER_DATA_DIR" ]; then
            DATA_DIR=$(cd "$USER_DATA_DIR" && pwd -P) || die "cannot resolve --data-dir"
        else
            mkdir -p -- "$USER_DATA_DIR" || die "cannot create --data-dir: $USER_DATA_DIR"
            DATA_DIR=$(cd "$USER_DATA_DIR" && pwd -P) || die "cannot resolve --data-dir"
        fi
        check_local_target_dir "$DATA_DIR"
    else
        DATA_DIR="$RUN_DIR/data"
        mkdir -p -- "$DATA_DIR" || die "cannot create temporary data directory"
    fi

    info "initializing disposable PostgreSQL 18 cluster (checksums on, UTF8)"
    if ! "$INITDB_BIN" -D "$DATA_DIR" --no-locale --encoding=UTF8 -U postgres \
            -A trust --data-checksums >"$RUN_DIR/initdb.log" 2>&1; then
        tail -n 60 "$RUN_DIR/initdb.log" >&2 || true
        die "initdb failed"
    fi
    : > "$DATA_DIR/.pgrust_restore_drill_owned"

    {
        printf '\n# --- restore_drill.sh disposable target ---\n'
        printf 'port = %s\n' "$PORT"
        printf "listen_addresses = ''\n"
        printf "unix_socket_directories = '%s'\n" "$(escape_conf_squote "$SOCKET_DIR")"
    } >> "$DATA_DIR/postgresql.conf"

    info "starting disposable PostgreSQL 18 on port $PORT (unix socket only)"
    "$POSTGRES_BIN" -D "$DATA_DIR" >"$SERVER_LOG" 2>&1 &
    SERVER_PID=$!

    if ! wait_local_ready; then
        tail -n 60 "$SERVER_LOG" >&2 || true
        die "disposable PostgreSQL server failed to become ready within ${TIMEOUT}s"
    fi
}

start_docker_container() {
    local i=0 cname
    cname="pgrust-restore-drill-$$-$(date +%s)"
    info "starting disposable container from $DOCKER_IMAGE (no published ports)"
    if ! docker run -d --name "$cname" --network none \
            -e POSTGRES_HOST_AUTH_METHOD=trust \
            -e POSTGRES_USER=postgres \
            -e POSTGRES_DB=postgres \
            "$DOCKER_IMAGE" >/dev/null; then
        die "failed to start disposable container from $DOCKER_IMAGE"
    fi
    CONTAINER_NAME=$cname
    CONTAINER_CREATED=1

    while [ "$i" -lt "$TIMEOUT" ]; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" != "true" ]; then
            docker logs "$CONTAINER_NAME" >&2 || true
            die "disposable container exited during startup"
        fi
        if docker exec "$CONTAINER_NAME" psql -X -w -h 127.0.0.1 -p 5432 \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    docker logs "$CONTAINER_NAME" >&2 || true
    die "timed out waiting for disposable container PostgreSQL to accept connections"
}

# --- Start disposable target -----------------------------------------------

if [ "$MODE" = local ]; then
    start_local_server
else
    start_docker_container
fi

# --- Create target database and restore ------------------------------------

if ! psql_postgres -At -c "CREATE DATABASE \"$TARGET_DB\" OWNER postgres" >/dev/null; then
    die "failed to create target database '$TARGET_DB'"
fi

if ! SERVER_VERSION=$(psql_target -At -c "SELECT version()" 2>/dev/null); then
    die "failed to query target server version"
fi
SERVER_VERSION=$(printf '%s' "$SERVER_VERSION" | tr '\n' ' ')

RESTORE_START=$(date +%s)
info "restoring $DUMP_FILE into database '$TARGET_DB'"
if [ "$MODE" = local ]; then
    RESTORE_LOG="$RUN_DIR/pg_restore.log"
    if ! "$PG_RESTORE_BIN" --exit-on-error --no-owner --no-privileges --no-tablespaces \
            -w -h "$SOCKET_DIR" -p "$PORT" -U postgres -d "$TARGET_DB" \
            "$RESTORE_DUMP" >"$RESTORE_LOG" 2>&1; then
        tail -n 80 "$RESTORE_LOG" >&2 || true
        die "pg_restore failed"
    fi
else
    if ! docker cp "$RESTORE_DUMP" "$CONTAINER_NAME:/tmp/restore-drill.dump" >/dev/null; then
        die "failed to copy dump into disposable container"
    fi
    if ! docker exec "$CONTAINER_NAME" pg_restore --exit-on-error --no-owner \
            --no-privileges --no-tablespaces -w -h 127.0.0.1 -p 5432 \
            -U postgres -d "$TARGET_DB" /tmp/restore-drill.dump >/dev/null; then
        docker exec "$CONTAINER_NAME" rm -f /tmp/restore-drill.dump >/dev/null 2>&1 || true
        die "pg_restore failed in disposable container"
    fi
    docker exec "$CONTAINER_NAME" rm -f /tmp/restore-drill.dump >/dev/null 2>&1 || true
fi
RESTORE_END=$(date +%s)
RESTORE_SECONDS=$((RESTORE_END - RESTORE_START))
info "pg_restore exit code 0 (${RESTORE_SECONDS}s)"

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
    if ! count_out=$(psql_target -At -c "$count_sql"); then
        die "table verification failed: cannot query table '$table'"
    fi
    count_out=$(printf '%s' "$count_out" | tr -d '[:space:]')
    case "$count_out" in
        ''|*[!0-9]*) die "unexpected row count output for table '$table': '$count_out'" ;;
    esac
    if expected_rows=$(find_expect_rows "$table"); then
        if [ "$count_out" != "$expected_rows" ]; then
            die "row count mismatch for table '$table': expected $expected_rows, restored $count_out"
        fi
        info "table $table: rows=$count_out (expected OK)"
    else
        info "table $table: rows=$count_out (no --expect-rows assertion)"
    fi
    if expected_checksum=$(find_expect_checksum "$table"); then
        checksum_sql="SELECT md5(coalesce(string_agg(md5(t::text), '' ORDER BY md5(t::text)), '')) FROM $qt AS t"
        if ! checksum_out=$(psql_target -At -c "$checksum_sql"); then
            die "checksum verification failed: cannot query table '$table'"
        fi
        checksum_out=$(printf '%s' "$checksum_out" | tr -d '[:space:]' | tr 'A-F' 'a-f')
        expected_checksum=$(printf '%s' "$expected_checksum" | tr 'A-F' 'a-f')
        if [ "$checksum_out" != "$expected_checksum" ]; then
            die "checksum mismatch for table '$table': expected $expected_checksum, restored $checksum_out"
        fi
        info "table $table: checksum=$checksum_out (expected OK)"
    fi
    i=$((i + 1))
done

i=0
while [ "$i" -lt "$VERIFY_SQL_COUNT" ]; do
    sql=${VERIFY_SQLS[$i]}
    if ! sql_out=$(psql_target -At -c "$sql"); then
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

DRILL_END=$(date +%s)
DRILL_SECONDS=$((DRILL_END - RESTORE_START))
info "target_server=$SERVER_VERSION"
if [ "$IS_ENCRYPTED" -eq 1 ]; then
    info "encrypted_backup=yes mac=hmac-sha256 (ciphertext checksum + authenticated MAC verified; plaintext temp removed on exit)"
fi
info "RESTORE_DRILL_OK mode=$MODE dump=$(basename "$DUMP_FILE") target_db=$TARGET_DB tables=$TABLE_COUNT verify_sql=$VERIFY_SQL_COUNT restore_seconds=$RESTORE_SECONDS total_seconds=$DRILL_SECONDS"

exit 0
