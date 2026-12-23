#!/usr/bin/env bash
# Safe logical backup for pgrust / PostgreSQL 18 using official PostgreSQL 18
# client tools. pgrust does not ship pg_dump; point --pg-bin / PG_BIN at the
# official PostgreSQL 18 binaries (or use the pgrust Docker image, which keeps
# the stock PostgreSQL 18 client tools).
#
# Exit codes: 0 success, 1 runtime/validation error, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
DB=${PGDATABASE:-}
OUTPUT_DIR=${BACKUP_DIR:-}
COMPRESS=${BACKUP_COMPRESS:-}
KEEP=${BACKUP_KEEP:-}
PRUNE=0
DRY_RUN=0
PASSWORD_FILE=""
ENCRYPT_MODE=${BACKUP_ENCRYPT:-none}
PASSPHRASE_FILE=${BACKUP_ENCRYPT_PASSPHRASE_FILE:-}
OFFSITE_DIR=${BACKUP_OFFSITE_DIR:-}
OFFSITE_KEEP=${BACKUP_OFFSITE_KEEP:-}
OFFSITE_PRUNE=0
OFFSITE_OUT_DIR=""
RESOLVED_ENCRYPT=none
OPENSSL_BIN=${OPENSSL_BIN:-}
ENC_KDF_ITER=200000
ENC_KDF_DIGEST=sha256
ENCRYPT_ARG_SET=0
PASSPHRASE_ARG_SET=0

PARTIAL_FILE=""
OFFSITE_PARTIAL_FILE=""

usage() {
    cat <<'EOF'
Usage: backup_logical.sh [options]

Take a consistent, custom-format (pg_dump -Fc) logical backup of one database,
write a timestamped dump plus .sha256 and .meta files, and optionally prune old
backups created by this script.

Required:
  --db DB                 Database to dump (or PGDATABASE).
  --output-dir DIR        Backup directory (or BACKUP_DIR). Created if missing.

Connection (libpq defaults apply when omitted):
  --host HOST             Server host or unix-socket directory (or PGHOST).
  --port PORT             Server port (or PGPORT).
  --user USER             Database user (or PGUSER).
  --password-file FILE    Read the password from the first line of FILE into
                          PGPASSWORD for child processes. The password is never
                          printed or written to metadata. Prefer PGPASSFILE or
                          a systemd credential over putting secrets in argv.

Tools:
  --pg-bin DIR            Directory containing official PostgreSQL 18 client
                          binaries (or PG_BIN). Must provide pg_dump and psql.
                          pgrust release tarballs do NOT contain pg_dump.

Backup options:
  --compress SPEC         Passed to pg_dump --compress (e.g. gzip:6, zstd:3,
                          lz4:1, 0..9). Omit for pg_dump's default.
  --keep N                Keep the N newest backups for this database in the
                          output directory and prune older ones after a
                          successful backup (or BACKUP_KEEP). N must be >= 1.
                          Supplying --keep enables pruning.
  --prune                 Explicitly enable pruning; requires --keep N (or
                          BACKUP_KEEP). Pruning only considers files directly
                          inside --output-dir matching this database's
                          timestamped .dump or .dump.enc names, plus their
                          .sha256/.meta sidecars. Nothing outside --output-dir
                          is touched.
  --dry-run               Validate tools, arguments, connection and output
                          directory, then exit without dumping or pruning.
  -h, --help              Show this help.

Encryption (optional; plain backups remain the default):
  --encrypt MODE          none (default), openssl-aes-256-cbc, or auto.
                          auto resolves to openssl-aes-256-cbc when a
                          passphrase file is configured and fails if none is.
                          openssl-aes-256-cbc streams pg_dump -Fc through
                          OpenSSL AES-256-CBC with salted PBKDF2-HMAC-SHA256
                          (200000 iterations) into <base>.dump.enc; no
                          unencrypted dump is written to disk. The .sha256 and
                          .meta sidecars cover the ciphertext.
  --passphrase-file FILE  Read the encryption passphrase (first line) from
                          FILE (or BACKUP_ENCRYPT_PASSPHRASE_FILE). Required
                          when encryption is enabled. The passphrase is never
                          placed in argv, logs, or .meta; keep the file mode
                          0600 and store it separately from backups. OpenSSL
                          reads it via -pass file:<path> (only the path is in
                          argv). OPENSSL_BIN selects the openssl binary.

Offsite copy (optional):
  --offsite-dir DIR       Copy the published dump and its .sha256/.meta
                          sidecars into DIR (or BACKUP_OFFSITE_DIR). Each file
                          is staged in DIR, fsynced, SHA-256 verified, then
                          atomically renamed; an existing differing file is
                          never overwritten. A verified replication record is
                          appended to DIR/offsite-manifest.tsv. The offsite
                          directory must differ from --output-dir.
  --offsite-keep N        Keep the N newest backups for this database in
                          --offsite-dir and prune older ones after a
                          successful verified replication (or
                          BACKUP_OFFSITE_KEEP). Requires --offsite-dir.

Environment:
  PG_BIN, PGHOST, PGPORT, PGUSER, PGDATABASE, PGPASSWORD, PGPASSFILE,
  BACKUP_DIR, BACKUP_COMPRESS, BACKUP_KEEP, BACKUP_ENCRYPT,
  BACKUP_ENCRYPT_PASSPHRASE_FILE, BACKUP_OFFSITE_DIR, BACKUP_OFFSITE_KEEP,
  OPENSSL_BIN are honored.
  The connection password and encryption passphrase are never printed. Set
  PGPASSFILE (mode 0600) or PGPASSWORD, or use --password-file.

Notes:
  - Requires PostgreSQL 18 pg_dump (major version mismatch is refused).
  - Dumps one database; cluster roles/globals are not included. Use official
    PostgreSQL 18 pg_dumpall --globals-only separately if needed.
  - Dump files contain sensitive data; umask 077 makes new files 0600.
  - Encryption is passphrase-based (OpenSSL pbkdf2); it is not a substitute
    for key management, separate key storage, or offsite transport tooling.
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

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${PARTIAL_FILE:-}" ] && [ -e "$PARTIAL_FILE" ]; then
        rm -f -- "$PARTIAL_FILE"
    fi
    if [ -n "${OFFSITE_PARTIAL_FILE:-}" ] && [ -e "$OFFSITE_PARTIAL_FILE" ]; then
        rm -f -- "$OFFSITE_PARTIAL_FILE"
    fi
    exit "$status"
}

need_value() {
    # $1 = option name, $2 = remaining argument count
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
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
            DB=$2
            shift 2
            ;;
        --db=*)
            DB=${1#*=}
            shift
            ;;
        --output-dir)
            need_value "$1" "$#"
            OUTPUT_DIR=$2
            shift 2
            ;;
        --output-dir=*)
            OUTPUT_DIR=${1#*=}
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
        --keep)
            need_value "$1" "$#"
            KEEP=$2
            PRUNE=1
            shift 2
            ;;
        --keep=*)
            KEEP=${1#*=}
            PRUNE=1
            shift
            ;;
        --prune)
            PRUNE=1
            shift
            ;;
        --encrypt)
            need_value "$1" "$#"
            ENCRYPT_MODE=$2
            ENCRYPT_ARG_SET=1
            shift 2
            ;;
        --encrypt=*)
            ENCRYPT_MODE=${1#*=}
            ENCRYPT_ARG_SET=1
            shift
            ;;
        --passphrase-file)
            need_value "$1" "$#"
            PASSPHRASE_FILE=$2
            PASSPHRASE_ARG_SET=1
            shift 2
            ;;
        --passphrase-file=*)
            PASSPHRASE_FILE=${1#*=}
            PASSPHRASE_ARG_SET=1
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
        --offsite-keep)
            need_value "$1" "$#"
            OFFSITE_KEEP=$2
            OFFSITE_PRUNE=1
            shift 2
            ;;
        --offsite-keep=*)
            OFFSITE_KEEP=${1#*=}
            OFFSITE_PRUNE=1
            shift
            ;;
        --dry-run|--check)
            DRY_RUN=1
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

trap cleanup EXIT INT TERM

# --- Validate arguments -----------------------------------------------------

[ -n "$DB" ] || usage_error "missing --db DB (or PGDATABASE)"
[ -n "$OUTPUT_DIR" ] || usage_error "missing --output-dir DIR (or BACKUP_DIR)"

if [ -n "$PORT" ]; then
    case "$PORT" in
        ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
fi

if [ -n "$KEEP" ]; then
    case "$KEEP" in
        ''|*[!0-9]*) usage_error "--keep must be a positive integer" ;;
    esac
    if [ "$KEEP" -lt 1 ]; then
        usage_error "--keep must be >= 1"
    fi
fi

if [ "$PRUNE" -eq 1 ] && [ -z "$KEEP" ]; then
    usage_error "--prune requires --keep N (or BACKUP_KEEP)"
fi

if [ -n "$OFFSITE_KEEP" ]; then
    OFFSITE_PRUNE=1
    case "$OFFSITE_KEEP" in
        ''|*[!0-9]*) usage_error "--offsite-keep must be a positive integer" ;;
    esac
    if [ "$OFFSITE_KEEP" -lt 1 ]; then
        usage_error "--offsite-keep must be >= 1"
    fi
fi

if [ "$OFFSITE_PRUNE" -eq 1 ] && [ -z "$OFFSITE_DIR" ]; then
    usage_error "--offsite-keep requires --offsite-dir DIR (or BACKUP_OFFSITE_DIR)"
fi

case "$ENCRYPT_MODE" in
    none)
        if [ "$PASSPHRASE_ARG_SET" -eq 1 ]; then
            usage_error "--passphrase-file is only valid with --encrypt openssl-aes-256-cbc or auto"
        fi
        if [ -n "$PASSPHRASE_FILE" ] && [ "$ENCRYPT_ARG_SET" -eq 0 ]; then
            usage_error "BACKUP_ENCRYPT_PASSPHRASE_FILE is set but encryption is disabled; set --encrypt openssl-aes-256-cbc or auto (or BACKUP_ENCRYPT)"
        fi
        RESOLVED_ENCRYPT=none
        ;;
    auto)
        if [ -z "$PASSPHRASE_FILE" ]; then
            die "--encrypt auto requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE"
        fi
        RESOLVED_ENCRYPT=openssl-aes-256-cbc
        ;;
    openssl-aes-256-cbc)
        if [ -z "$PASSPHRASE_FILE" ]; then
            die "--encrypt openssl-aes-256-cbc requires --passphrase-file FILE or BACKUP_ENCRYPT_PASSPHRASE_FILE"
        fi
        RESOLVED_ENCRYPT=openssl-aes-256-cbc
        ;;
    *)
        usage_error "--encrypt must be one of: none, auto, openssl-aes-256-cbc"
        ;;
esac

if [ "$RESOLVED_ENCRYPT" != none ]; then
    [ -e "$PASSPHRASE_FILE" ] || die "passphrase file does not exist: $PASSPHRASE_FILE"
    [ -f "$PASSPHRASE_FILE" ] || die "passphrase file is not a regular file: $PASSPHRASE_FILE"
    [ -r "$PASSPHRASE_FILE" ] || die "passphrase file is not readable: $PASSPHRASE_FILE"
    IFS= read -r PASSPHRASE_FIRST_LINE < "$PASSPHRASE_FILE" || true
    if [ -z "${PASSPHRASE_FIRST_LINE:-}" ]; then
        die "passphrase file first line is empty: $PASSPHRASE_FILE"
    fi
    unset PASSPHRASE_FIRST_LINE
    KEY_MODE=""
    if stat -c '%a' "$PASSPHRASE_FILE" >/dev/null 2>&1; then
        KEY_MODE=$(stat -c '%a' "$PASSPHRASE_FILE" 2>/dev/null || true)
    elif stat -f '%Lp' "$PASSPHRASE_FILE" >/dev/null 2>&1; then
        KEY_MODE=$(stat -f '%Lp' "$PASSPHRASE_FILE" 2>/dev/null || true)
    fi
    if [ -n "$KEY_MODE" ]; then
        case "$KEY_MODE" in
            *00) ;;
            *)
                printf '%s: warning: passphrase file permissions are %s (recommended 0600): %s\n' \
                    "$SCRIPT_NAME" "$KEY_MODE" "$PASSPHRASE_FILE" >&2
                ;;
        esac
    fi
fi

if [ -n "$COMPRESS" ]; then
    case "$COMPRESS" in
        *[!A-Za-z0-9:._-]*)
            usage_error "--compress value contains unsupported characters"
            ;;
        -*)
            usage_error "--compress value must not start with '-'"
            ;;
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

# --- Resolve and validate tools --------------------------------------------

resolve_tool() {
    local tool=$1
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            die "required tool '$tool' not found or not executable at '$path' (PG_BIN/--pg-bin). pgrust release tarballs ship postgres, initdb and psql but NOT pg_dump; point PG_BIN/--pg-bin at official PostgreSQL 18 client tools, or use the pgrust Docker image which retains them."
        fi
        printf '%s\n' "$path"
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            die "required tool '$tool' not found on PATH. Install official PostgreSQL 18 client tools or set PG_BIN/--pg-bin. pgrust does not ship pg_dump."
        fi
        printf '%s\n' "$path"
    fi
}

PG_DUMP=$(resolve_tool pg_dump)
PSQL=$(resolve_tool psql)

tool_major() {
    local tool=$1
    local version_line major
    if ! version_line=$("$tool" --version 2>/dev/null); then
        return 0
    fi
    major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    printf '%s\n' "$major"
}

PG_DUMP_VERSION_LINE=$("$PG_DUMP" --version 2>/dev/null) || die "failed to run '$PG_DUMP --version'"
PG_DUMP_MAJOR=$(tool_major "$PG_DUMP")
if [ -z "$PG_DUMP_MAJOR" ]; then
    die "could not parse PostgreSQL major version from: $PG_DUMP_VERSION_LINE"
fi
if [ "$PG_DUMP_MAJOR" != "$REQUIRED_PG_MAJOR" ]; then
    die "pg_dump major version $PG_DUMP_MAJOR is not supported (need PostgreSQL $REQUIRED_PG_MAJOR): $PG_DUMP_VERSION_LINE"
fi

PSQL_VERSION_LINE=$("$PSQL" --version 2>/dev/null) || die "failed to run '$PSQL --version'"
PSQL_MAJOR=$(tool_major "$PSQL")
if [ -n "$PSQL_MAJOR" ] && [ "$PSQL_MAJOR" != "$REQUIRED_PG_MAJOR" ]; then
    die "psql major version $PSQL_MAJOR does not match PostgreSQL $REQUIRED_PG_MAJOR: $PSQL_VERSION_LINE"
fi

if [ "$RESOLVED_ENCRYPT" != none ]; then
    if [ -n "$OPENSSL_BIN" ]; then
        [ -x "$OPENSSL_BIN" ] || die "OPENSSL_BIN is not executable: $OPENSSL_BIN"
    else
        if ! OPENSSL_BIN=$(command -v openssl 2>/dev/null) || [ -z "$OPENSSL_BIN" ]; then
            die "openssl not found on PATH; install OpenSSL or set OPENSSL_BIN, or use --encrypt none"
        fi
    fi
fi

# --- Prepare output directory ----------------------------------------------

if [ -e "$OUTPUT_DIR" ] && [ ! -d "$OUTPUT_DIR" ]; then
    die "output path exists but is not a directory: $OUTPUT_DIR"
fi

if [ ! -d "$OUTPUT_DIR" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: would create output directory: $OUTPUT_DIR"
        OUT_DIR=$OUTPUT_DIR
    else
        mkdir -p -- "$OUTPUT_DIR" || die "cannot create output directory: $OUTPUT_DIR"
        OUT_DIR=$(cd "$OUTPUT_DIR" && pwd -P) || die "cannot resolve output directory: $OUTPUT_DIR"
    fi
else
    OUT_DIR=$(cd "$OUTPUT_DIR" && pwd -P) || die "cannot resolve output directory: $OUTPUT_DIR"
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OUT_DIR" ]; then
        die "output directory is not writable: $OUT_DIR"
    fi
fi

if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OUT_DIR" ]; then
    die "output directory is not writable: $OUT_DIR"
fi

if [ -n "$OFFSITE_DIR" ]; then
    if [ -e "$OFFSITE_DIR" ] && [ ! -d "$OFFSITE_DIR" ]; then
        die "offsite path exists but is not a directory: $OFFSITE_DIR"
    fi
    if [ ! -d "$OFFSITE_DIR" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: would create offsite directory: $OFFSITE_DIR"
            OFFSITE_OUT_DIR=$OFFSITE_DIR
        else
            mkdir -p -- "$OFFSITE_DIR" || die "cannot create offsite directory: $OFFSITE_DIR"
            OFFSITE_OUT_DIR=$(cd "$OFFSITE_DIR" && pwd -P) || die "cannot resolve offsite directory: $OFFSITE_DIR"
        fi
    else
        OFFSITE_OUT_DIR=$(cd "$OFFSITE_DIR" && pwd -P) || die "cannot resolve offsite directory: $OFFSITE_DIR"
        if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OFFSITE_OUT_DIR" ]; then
            die "offsite directory is not writable: $OFFSITE_OUT_DIR"
        fi
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -w "$OFFSITE_OUT_DIR" ]; then
        die "offsite directory is not writable: $OFFSITE_OUT_DIR"
    fi
    if [ "$OFFSITE_OUT_DIR" = "$OUT_DIR" ]; then
        die "offsite directory must differ from output directory: $OFFSITE_DIR"
    fi
fi

# --- Build connection arguments --------------------------------------------

CONN_ARGS=()
if [ -n "$HOST" ]; then
    CONN_ARGS+=(-h "$HOST")
fi
if [ -n "$PORT" ]; then
    CONN_ARGS+=(-p "$PORT")
fi
if [ -n "$DBUSER" ]; then
    CONN_ARGS+=(-U "$DBUSER")
fi

# --- Validate connection ----------------------------------------------------

CONN_META=""
if ! CONN_META=$("$PSQL" -X -v ON_ERROR_STOP=1 -w -At -F '|' \
        ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB" \
        -c "SELECT current_setting('server_version_num'), current_setting('server_version')" 2>/dev/null); then
    die "cannot connect to database '$DB' with '$PSQL' (check host/port/user/db and PGPASSWORD/PGPASSFILE/--password-file). Connection test failed."
fi

SERVER_VERSION_NUM=${CONN_META%%|*}
SERVER_VERSION=${CONN_META#*|}
SERVER_VERSION=$(printf '%s' "$SERVER_VERSION" | tr '\n' ' ')
case "$SERVER_VERSION_NUM" in
    18[0-9][0-9][0-9][0-9]) ;;
    *)
        die "connected server is not PostgreSQL 18 compatible (server_version_num='$SERVER_VERSION_NUM', server_version='$SERVER_VERSION')"
        ;;
esac

# --- Build backup paths -----------------------------------------------------

SAFE_DB=$(printf '%s' "$DB" | tr -c 'A-Za-z0-9_.-' '_')
if [ -z "$SAFE_DB" ]; then
    SAFE_DB=db
fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
DUMP_SUFFIX=".dump"
if [ "$RESOLVED_ENCRYPT" != none ]; then
    DUMP_SUFFIX=".dump.enc"
fi
BASE="${SAFE_DB}_${TS}${DUMP_SUFFIX}"
n=1
while [ -e "$OUT_DIR/$BASE" ] || [ -e "$OUT_DIR/$BASE.sha256" ] || [ -e "$OUT_DIR/$BASE.meta" ]; do
    BASE="${SAFE_DB}_${TS}_${n}${DUMP_SUFFIX}"
    n=$((n + 1))
done
DUMP_PATH="$OUT_DIR/$BASE"

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: validation OK"
    info "dry-run: would dump database '$DB' from host=${HOST:-<libpq-default>} port=${PORT:-<libpq-default>} user=${DBUSER:-<libpq-default>} server_version=$SERVER_VERSION"
    info "dry-run: output would be $DUMP_PATH (+ .sha256, .meta)"
    if [ -n "$COMPRESS" ]; then
        info "dry-run: compression=$COMPRESS"
    fi
    if [ "$RESOLVED_ENCRYPT" != none ]; then
        info "dry-run: encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST (streamed to ciphertext; passphrase file configured, value not printed)"
    fi
    if [ -n "$OFFSITE_DIR" ]; then
        info "dry-run: would replicate verified backup ($BASE + .sha256, .meta) to offsite directory: $OFFSITE_OUT_DIR"
        if [ "$RESOLVED_ENCRYPT" = none ]; then
            info "dry-run: warning: offsite copy would be unencrypted (use --encrypt openssl-aes-256-cbc)"
        fi
    fi
    if [ "$PRUNE" -eq 1 ]; then
        info "dry-run: would keep $KEEP backup(s) for database prefix '$SAFE_DB' in $OUT_DIR and prune older ones"
    fi
    if [ "$OFFSITE_PRUNE" -eq 1 ]; then
        info "dry-run: would keep $OFFSITE_KEEP backup(s) for database prefix '$SAFE_DB' in $OFFSITE_OUT_DIR and prune older ones"
    fi
    exit 0
fi

# --- Take the backup --------------------------------------------------------

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        die "neither sha256sum nor shasum is available"
    fi
}

START_EPOCH=$(date +%s)
STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

PARTIAL_FILE=$(mktemp "$OUT_DIR/.${BASE}.partial.XXXXXX") || die "cannot create temporary file in $OUT_DIR"

if [ "$RESOLVED_ENCRYPT" = none ]; then
    DUMP_ARGS=(-Fc -w -f "$PARTIAL_FILE" ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB")
    if [ -n "$COMPRESS" ]; then
        DUMP_ARGS=(--compress="$COMPRESS" "${DUMP_ARGS[@]}")
    fi
    info "dumping database '$DB' to $DUMP_PATH"
    if ! "$PG_DUMP" "${DUMP_ARGS[@]}"; then
        die "pg_dump failed; partial dump removed"
    fi
    if [ ! -s "$PARTIAL_FILE" ]; then
        die "pg_dump produced an empty dump; aborting"
    fi
else
    DUMP_ARGS=(-Fc -w ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$DB")
    if [ -n "$COMPRESS" ]; then
        DUMP_ARGS=(--compress="$COMPRESS" "${DUMP_ARGS[@]}")
    fi
    info "dumping database '$DB' to $DUMP_PATH (encrypted: $RESOLVED_ENCRYPT)"
    set +e
    "$PG_DUMP" "${DUMP_ARGS[@]}" | "$OPENSSL_BIN" enc -aes-256-cbc -salt \
        -pbkdf2 -iter "$ENC_KDF_ITER" -md "$ENC_KDF_DIGEST" \
        -pass "file:$PASSPHRASE_FILE" -out "$PARTIAL_FILE"
    pipe_status=("${PIPESTATUS[@]}")
    set -e
    if [ "${pipe_status[0]}" -ne 0 ]; then
        die "pg_dump failed; partial encrypted dump removed"
    fi
    if [ "${pipe_status[1]}" -ne 0 ]; then
        die "encryption failed; partial encrypted dump removed"
    fi
    if [ ! -s "$PARTIAL_FILE" ]; then
        die "encryption produced an empty encrypted dump; aborting"
    fi
fi

SHA256=$(sha256_file "$PARTIAL_FILE") || die "failed to compute sha256 of dump"
SHA256_VERIFY=$(sha256_file "$PARTIAL_FILE") || die "failed to re-verify sha256 of dump"
if [ "$SHA256" != "$SHA256_VERIFY" ] || [ -z "$SHA256" ]; then
    die "sha256 self-check failed for dump"
fi

DUMP_BYTES=$(wc -c < "$PARTIAL_FILE" | tr -d ' ')

mv -- "$PARTIAL_FILE" "$DUMP_PATH" || die "cannot move dump into place: $DUMP_PATH"
PARTIAL_FILE=""

printf '%s  %s\n' "$SHA256" "$BASE" > "$DUMP_PATH.sha256" || die "cannot write checksum file"
if [ "$(sha256_file "$DUMP_PATH")" != "$SHA256" ]; then
    die "checksum verification failed after moving dump into place"
fi

FINISHED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
END_EPOCH=$(date +%s)
DURATION=$((END_EPOCH - START_EPOCH))

{
    printf 'format=pgrust-backup-metadata-v1\n'
    printf 'backup_file=%s\n' "$BASE"
    printf 'backup_path=%s\n' "$DUMP_PATH"
    printf 'created_at_utc=%s\n' "$FINISHED_AT"
    printf 'started_at_utc=%s\n' "$STARTED_AT"
    printf 'finished_at_utc=%s\n' "$FINISHED_AT"
    printf 'duration_seconds=%s\n' "$DURATION"
    printf 'database=%s\n' "$DB"
    printf 'host=%s\n' "${HOST:-<libpq-default>}"
    printf 'port=%s\n' "${PORT:-<libpq-default>}"
    printf 'user=%s\n' "${DBUSER:-<libpq-default>}"
    printf 'server_version_num=%s\n' "$SERVER_VERSION_NUM"
    printf 'server_version=%s\n' "$SERVER_VERSION"
    printf 'pg_dump_version=%s\n' "$PG_DUMP_VERSION_LINE"
    printf 'pg_dump_path=%s\n' "$PG_DUMP"
    printf 'compress=%s\n' "${COMPRESS:-default}"
    printf 'dump_bytes=%s\n' "$DUMP_BYTES"
    printf 'sha256=%s\n' "$SHA256"
    if [ "$RESOLVED_ENCRYPT" != none ]; then
        printf 'encryption=%s\n' "$RESOLVED_ENCRYPT"
        printf 'cipher=aes-256-cbc\n'
        printf 'kdf=pbkdf2\n'
        printf 'kdf_iter=%s\n' "$ENC_KDF_ITER"
        printf 'kdf_digest=%s\n' "$ENC_KDF_DIGEST"
        printf 'salted=yes\n'
        printf 'plaintext_format=pg_dump-custom\n'
    fi
} > "$DUMP_PATH.meta" || die "cannot write metadata file"

info "backup complete: $DUMP_PATH"
if [ "$RESOLVED_ENCRYPT" != none ]; then
    info "encryption=$RESOLVED_ENCRYPT cipher=aes-256-cbc kdf=pbkdf2 kdf_iter=$ENC_KDF_ITER kdf_digest=$ENC_KDF_DIGEST (sha256 over ciphertext)"
fi
info "sha256=$SHA256 bytes=$DUMP_BYTES duration=${DURATION}s"

# --- Optional verified offsite replication ---------------------------------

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

offsite_copy_verified() {
    local src=$1 dest=$2 expected_sha=$3 label=$4 tmp actual
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ ! -f "$dest" ] || [ -L "$dest" ]; then
            die "refusing to overwrite non-regular offsite path: $dest"
        fi
        if cmp -s "$src" "$dest"; then
            info "offsite $label already present and identical; not overwriting: $dest"
            return 0
        fi
        die "refusing to overwrite existing differing offsite file: $dest"
    fi
    tmp=$(mktemp "$OFFSITE_OUT_DIR/.$(basename "$dest").partial.XXXXXX") || die "cannot create temporary file in offsite directory: $OFFSITE_OUT_DIR"
    OFFSITE_PARTIAL_FILE=$tmp
    cp -- "$src" "$tmp" || die "failed to copy $label to offsite staging file"
    fsync_path "$tmp" || die "failed to fsync offsite staging file for $label"
    if ! actual=$(sha256_file "$tmp"); then
        die "failed to compute sha256 of staged offsite $label"
    fi
    if [ "$actual" != "$expected_sha" ]; then
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "offsite $label checksum mismatch while staging: expected $expected_sha, got $actual"
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
            rm -f -- "$tmp"
            OFFSITE_PARTIAL_FILE=""
            info "offsite $label already present and identical; not overwriting: $dest"
            return 0
        fi
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "refusing to overwrite existing differing offsite file: $dest"
    fi
    mv -- "$tmp" "$dest" || {
        rm -f -- "$tmp"
        OFFSITE_PARTIAL_FILE=""
        die "failed to publish offsite $label: $dest"
    }
    OFFSITE_PARTIAL_FILE=""
    if ! actual=$(sha256_file "$dest"); then
        die "failed to compute sha256 of offsite $label after publish"
    fi
    if [ "$actual" != "$expected_sha" ]; then
        rm -f -- "$dest"
        die "offsite $label checksum verification failed after publish: expected $expected_sha, got $actual"
    fi
    fsync_path "$(dirname "$dest")" || die "failed to fsync offsite directory after publishing $label"
}

if [ -n "$OFFSITE_DIR" ]; then
    if [ "$RESOLVED_ENCRYPT" = none ]; then
        printf '%s: warning: offsite copy is unencrypted; consider --encrypt openssl-aes-256-cbc\n' "$SCRIPT_NAME" >&2
    fi
    info "replicating backup to offsite directory: $OFFSITE_OUT_DIR"
    SHA_SIDECAR_SHA=$(sha256_file "$DUMP_PATH.sha256") || die "failed to compute sha256 of checksum sidecar"
    META_SIDECAR_SHA=$(sha256_file "$DUMP_PATH.meta") || die "failed to compute sha256 of metadata sidecar"
    offsite_copy_verified "$DUMP_PATH" "$OFFSITE_OUT_DIR/$BASE" "$SHA256" "backup file"
    offsite_copy_verified "$DUMP_PATH.sha256" "$OFFSITE_OUT_DIR/$BASE.sha256" "$SHA_SIDECAR_SHA" "checksum sidecar"
    offsite_copy_verified "$DUMP_PATH.meta" "$OFFSITE_OUT_DIR/$BASE.meta" "$META_SIDECAR_SHA" "metadata sidecar"
    if [ "$(sha256_file "$OFFSITE_OUT_DIR/$BASE")" != "$SHA256" ]; then
        die "offsite backup checksum verification failed: $OFFSITE_OUT_DIR/$BASE"
    fi
    VERIFIED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    MANIFEST="$OFFSITE_OUT_DIR/offsite-manifest.tsv"
    if [ ! -e "$MANIFEST" ]; then
        {
            printf '# format=pgrust-offsite-manifest-v1\n'
            printf '# verified_at_utc\tbackup_file\tsha256\tbytes\tencryption\tstatus\tsource_dir\n'
        } > "$MANIFEST" || die "cannot create offsite manifest: $MANIFEST"
    fi
    printf '%s\t%s\t%s\t%s\t%s\tverified\t%s\n' \
        "$VERIFIED_AT" "$BASE" "$SHA256" "$DUMP_BYTES" "$RESOLVED_ENCRYPT" "$OUT_DIR" >> "$MANIFEST" \
        || die "cannot record offsite replication status in manifest: $MANIFEST"
    fsync_path "$MANIFEST" || die "failed to fsync offsite manifest: $MANIFEST"
    info "offsite copy verified: $OFFSITE_OUT_DIR/$BASE (sha256=$SHA256 bytes=$DUMP_BYTES encryption=$RESOLVED_ENCRYPT status=verified)"
fi

# --- Optional retention pruning --------------------------------------------

prune_backups() {
    local dir=$1 keep=$2 label=$3
    local list candidate base candidate_dir count=0
    list=$(find "$dir" -maxdepth 1 -type f \
        \( -name "${SAFE_DB}_*.dump" -o -name "${SAFE_DB}_*.dump.enc" \) \
        -print | LC_ALL=C sort -r) || die "failed to enumerate backups for pruning in $dir"
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        base=$(basename "$candidate")
        MATCH=0
        case "$base" in
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z_[0-9]*.dump)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump.enc)
                MATCH=1
                ;;
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z_[0-9]*.dump.enc)
                MATCH=1
                ;;
        esac
        if [ "$MATCH" -ne 1 ]; then
            continue
        fi
        count=$((count + 1))
        if [ "$count" -gt "$keep" ]; then
            candidate_dir=$(cd "$(dirname "$candidate")" && pwd -P) || die "cannot resolve candidate directory for $candidate"
            if [ "$candidate_dir" != "$dir" ]; then
                die "refusing to prune file outside backup directory: $candidate"
            fi
            rm -f -- "$candidate" "${candidate}.sha256" "${candidate}.meta" || die "failed to prune $candidate"
            if [ "$label" = local ]; then
                info "pruned $base"
            else
                info "pruned $label $base"
            fi
        fi
    done <<EOF
$list
EOF
}

if [ "$PRUNE" -eq 1 ]; then
    [ -n "$KEEP" ] || die "internal error: prune enabled without keep"
    prune_backups "$OUT_DIR" "$KEEP" local
fi

if [ "$OFFSITE_PRUNE" -eq 1 ]; then
    [ -n "$OFFSITE_KEEP" ] || die "internal error: offsite prune enabled without offsite keep"
    prune_backups "$OFFSITE_OUT_DIR" "$OFFSITE_KEEP" offsite
fi

exit 0
