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

PARTIAL_FILE=""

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
                          timestamped .dump names, plus their .sha256/.meta
                          sidecars. Nothing outside --output-dir is touched.
  --dry-run               Validate tools, arguments, connection and output
                          directory, then exit without dumping or pruning.
  -h, --help              Show this help.

Environment:
  PG_BIN, PGHOST, PGPORT, PGUSER, PGDATABASE, PGPASSWORD, PGPASSFILE,
  BACKUP_DIR, BACKUP_COMPRESS, BACKUP_KEEP are honored.
  The connection password is never printed. Set PGPASSFILE (mode 0600) or
  PGPASSWORD, or use --password-file.

Notes:
  - Requires PostgreSQL 18 pg_dump (major version mismatch is refused).
  - Dumps one database; cluster roles/globals are not included. Use official
    PostgreSQL 18 pg_dumpall --globals-only separately if needed.
  - Dump files contain sensitive data; umask 077 makes new files 0600.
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
BASE="${SAFE_DB}_${TS}.dump"
n=1
while [ -e "$OUT_DIR/$BASE" ] || [ -e "$OUT_DIR/$BASE.sha256" ] || [ -e "$OUT_DIR/$BASE.meta" ]; do
    BASE="${SAFE_DB}_${TS}_${n}.dump"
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
    if [ "$PRUNE" -eq 1 ]; then
        info "dry-run: would keep $KEEP backup(s) for database prefix '$SAFE_DB' in $OUT_DIR and prune older ones"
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
} > "$DUMP_PATH.meta" || die "cannot write metadata file"

info "backup complete: $DUMP_PATH"
info "sha256=$SHA256 bytes=$DUMP_BYTES duration=${DURATION}s"

# --- Optional retention pruning --------------------------------------------

if [ "$PRUNE" -eq 1 ]; then
    [ -n "$KEEP" ] || die "internal error: prune enabled without keep"
    LIST=$(find "$OUT_DIR" -maxdepth 1 -type f -name "${SAFE_DB}_*.dump" -print | LC_ALL=C sort -r) || die "failed to enumerate backups for pruning"
    COUNT=0
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        base=$(basename "$candidate")
        MATCH=0
        case "$base" in
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump)
                MATCH=1
                ;;
        esac
        case "$base" in
            "${SAFE_DB}_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z_[0-9]*.dump)
                MATCH=1
                ;;
        esac
        if [ "$MATCH" -ne 1 ]; then
            continue
        fi
        COUNT=$((COUNT + 1))
        if [ "$COUNT" -gt "$KEEP" ]; then
            candidate_dir=$(cd "$(dirname "$candidate")" && pwd -P) || die "cannot resolve candidate directory for $candidate"
            if [ "$candidate_dir" != "$OUT_DIR" ]; then
                die "refusing to prune file outside backup directory: $candidate"
            fi
            rm -f -- "$candidate" "${candidate}.sha256" "${candidate}.meta" || die "failed to prune $candidate"
            info "pruned $base"
        fi
    done <<EOF
$LIST
EOF
fi

exit 0
