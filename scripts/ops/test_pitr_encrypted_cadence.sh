#!/usr/bin/env bash
# Offline tests for scripts/ops/pitr_encrypted_cadence.sh. Uses stub
# basebackup_crypt/wal_archive_crypt/PostgreSQL 18 tools and synthetic
# manifests in temp dirs; exercises CLI/usage validation, check/dry-run
# no-write behavior, verify-only success and failure modes, age/RPO limits,
# encrypted manifest validation, full PITR drill orchestration, cleanup/RTO
# limits, history/report schema and permissions, secret sweeps, and static
# systemd/env markers. No Docker, network, or real PostgreSQL server required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
CADENCE="$SCRIPT_DIR/pitr_encrypted_cadence.sh"
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)

usage() {
    cat <<'EOF'
Usage: test_pitr_encrypted_cadence.sh [--help]

Run offline tests for scripts/ops/pitr_encrypted_cadence.sh (stub tools and
synthetic encrypted manifests; no server, Docker, or network).
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2
    usage >&2
    exit 2
fi
if [ ! -f "$CADENCE" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$CADENCE" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: error: python3 is required to build fixtures and validate JSON\n' "$SCRIPT_NAME" >&2
    exit 1
fi

unset PITR_ENCRYPTED_BACKUP_DIR PITR_ENCRYPTED_BACKUP_LABEL
unset PITR_ENCRYPTED_PGRUST_BIN PITR_ENCRYPTED_PGRUST_SHAREDIR
unset PITR_ENCRYPTED_WAL_ARCHIVE_DIR PITR_ENCRYPTED_WAL_MANIFEST_DIR
unset PITR_ENCRYPTED_PASSPHRASE_FILE PITR_ENCRYPTED_OFFSITE_DIR
unset PITR_ENCRYPTED_MAC_KEY_FILE PITR_ENCRYPTED_MAC_KMS_UNWRAP_COMMAND
unset PITR_ENCRYPTED_MAC_KMS_ENVELOPE_FILE PITR_ENCRYPTED_MAC_KEY_ID
unset PITR_ENCRYPTED_OFFSITE_IMMUTABLE PITR_ENCRYPTED_BASEBACKUP_CRYPT
unset PITR_ENCRYPTED_WAL_ARCHIVE_CRYPT PITR_ENCRYPTED_MAX_AGE_SECONDS
unset PITR_ENCRYPTED_MAX_RPO_SECONDS PITR_ENCRYPTED_MAX_RTO_SECONDS
unset PITR_ENCRYPTED_PORT PITR_ENCRYPTED_TIMEOUT PITR_ENCRYPTED_NOW_EPOCH
unset PG_BIN OPENSSL_BIN
unset STUB_BB_VERIFY_FAIL STUB_BB_RESTORE_FAIL STUB_WAL_VERIFY_FAIL
unset STUB_NEVER_PROMOTE STUB_PROMOTE_DELAY STUB_PROMOTE_SLEEP STUB_TIMELINE
unset STUB_ROWS STUB_CHECKSUM STUB_SQL_FALSE STUB_TABLE_QUERY_FAIL
unset STUB_PSQL_FAIL_WALFILE STUB_NO_HISTORY STUB_GENERIC_FALSE
unset STUB_PG_CHECKSUMS_FAIL

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-encrypted-test.XXXXXX")
TMPROOT=$(cd -- "$TMPROOT" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM
umask 077

PASS_COUNT=0
FAIL_COUNT=0
ALL_LOG="$TMPROOT/test.log"
: > "$ALL_LOG"
LAST_OUT=""
LAST_RC=0

FIXED_EPOCH=1798027200
LABEL="w222-test-001"
SECRET="W222-encrypted-passphrase-do-not-print-7f4b2c"
MARKER_CHECKSUM="0123456789abcdef0123456789abcdef"

TS_BASE=$(python3 - "$FIXED_EPOCH" <<'PY'
import datetime, sys
e = int(sys.argv[1]) - 60
print(datetime.datetime.fromtimestamp(e, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
TS_WAL=$(python3 - "$FIXED_EPOCH" <<'PY'
import datetime, sys
e = int(sys.argv[1]) - 30
print(datetime.datetime.fromtimestamp(e, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
TS_NEWER_BASE=$(python3 - "$FIXED_EPOCH" <<'PY'
import datetime, sys
e = int(sys.argv[1]) + 120
print(datetime.datetime.fromtimestamp(e, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
TS_NEWER_WAL=$(python3 - "$FIXED_EPOCH" <<'PY'
import datetime, sys
e = int(sys.argv[1]) + 120
print(datetime.datetime.fromtimestamp(e, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)

H64A=$(printf 'a%.0s' $(seq 1 64))
H64B=$(printf 'b%.0s' $(seq 1 64))
H64C=$(printf 'c%.0s' $(seq 1 64))

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '%s: FAIL case=%s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >&2
    fi
    exit 1
}

expect_ok() {
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$1" "expected exit 0, got rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$1"
}

expect_fail_rc_substr() {
    local case_name=$1 want_rc=$2 needle=$3
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
    esac
    pass "$case_name"
}

expect_substr() {
    local case_name=$1 needle=$2
    case "$LAST_OUT" in
        *"$needle"*) pass "$case_name" ;;
        *) fail "$case_name" "expected '$needle' in output" "$LAST_OUT" ;;
    esac
}

assert_file_exists() {
    local case_name=$1 file=$2
    if [ ! -e "$file" ]; then
        fail "$case_name" "missing file: $file"
    fi
    pass "$case_name"
}

assert_file_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ ! -f "$file" ]; then
        fail "$case_name" "missing file: $file"
    fi
    if ! grep -Fq -- "$needle" "$file"; then
        fail "$case_name" "expected '$needle' in $file" "$(cat "$file" 2>/dev/null || true)"
    fi
    pass "$case_name"
}

assert_file_not_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ -f "$file" ] && grep -Fq -- "$needle" "$file"; then
        fail "$case_name" "unexpected '$needle' in $file" "$(cat "$file" 2>/dev/null || true)"
    fi
    pass "$case_name"
}

assert_no_path() {
    local case_name=$1 p
    shift
    for p in "$@"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            fail "$case_name" "unexpected path exists: $p"
        fi
    done
    pass "$case_name"
}

assert_mode() {
    local case_name=$1 file=$2 want=$3 mode
    mode=$(python3 - "$file" <<'PY'
import os, sys
print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))
PY
)
    if [ "$mode" != "$want" ]; then
        fail "$case_name" "expected mode $want for $file, got $mode"
    fi
    pass "$case_name"
}

json_check() {
    local case_name=$1 report=$2 expr=$3
    if ! python3 - "$report" "$expr" <<'PY' >/dev/null 2>&1
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
expr = sys.argv[2]
if not eval(expr, {"__builtins__": {"len": len, "any": any, "all": all, "int": int, "str": str, "isinstance": isinstance}, "d": data}, {}):  # noqa: S307 - test assertion
    raise SystemExit(1)
PY
    then
        fail "$case_name" "JSON assertion failed: $expr" "$(cat "$report" 2>/dev/null || true)"
    fi
    pass "$case_name"
}

history_check() {
    local case_name=$1 history=$2 expr=$3
    if ! python3 - "$history" "$expr" <<'PY' >/dev/null 2>&1
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    lines = [line for line in handle.read().splitlines() if line]
if not lines:
    raise SystemExit(1)
data = json.loads(lines[-1])
expr = sys.argv[2]
if not eval(expr, {"__builtins__": {"len": len, "any": any, "all": all, "int": int, "str": str, "isinstance": isinstance}, "d": data}, {}):  # noqa: S307 - test assertion
    raise SystemExit(1)
PY
    then
        fail "$case_name" "history assertion failed: $expr" "$(cat "$history" 2>/dev/null || true)"
    fi
    pass "$case_name"
}

assert_no_secret() {
    local case_name=$1 file=$2
    if [ -f "$file" ] && grep -Fq -- "$SECRET" "$file"; then
        fail "$case_name" "secret leaked into $file"
    fi
    pass "$case_name"
}

assert_no_stub_server() {
    local case_name=$1 pidf="$STUB_STATE_DIR/postgres.pid" pid
    if [ -f "$pidf" ]; then
        pid=$(cat "$pidf" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            fail "$case_name" "stub postgres process still running (pid=$pid)"
        fi
    fi
    pass "$case_name"
}

# --- Environment, stubs, fixtures ------------------------------------------

mkdir -p "$TMPROOT/tmp" "$TMPROOT/secrets" "$TMPROOT/stubs" "$TMPROOT/fakebin"
mkdir -p "$TMPROOT/out" "$TMPROOT/state" "$TMPROOT/fixtures"
export TMPDIR="$TMPROOT/tmp"
STUB_ARGV_LOG="$TMPROOT/stub-argv.log"
STUB_STATE_DIR="$TMPROOT/state"
export STUB_ARGV_LOG STUB_STATE_DIR
: > "$STUB_ARGV_LOG"

PASS_FILE="$TMPROOT/secrets/passphrase.txt"
printf '%s\n' "$SECRET" > "$PASS_FILE"
chmod 600 "$PASS_FILE"
BADPERM_PASS="$TMPROOT/secrets/badperm.txt"
printf '%s\n' "$SECRET" > "$BADPERM_PASS"
chmod 644 "$BADPERM_PASS"
EMPTY_PASS="$TMPROOT/secrets/empty.txt"
: > "$EMPTY_PASS"
chmod 600 "$EMPTY_PASS"
LINK_PASS="$TMPROOT/secrets/link.txt"
ln -s "$PASS_FILE" "$LINK_PASS"

STUB_BB="$TMPROOT/stubs/basebackup_crypt.sh"
STUB_WAL="$TMPROOT/stubs/wal_archive_crypt.sh"
cat > "$STUB_BB" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--help" ]; then
    echo "stub basebackup_crypt.sh"
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'basebackup_crypt %s\n' "$*" >> "$STUB_ARGV_LOG"
sub=${1:-}
case "$sub" in
    verify)
        if [ "${STUB_BB_VERIFY_FAIL:-0}" = 1 ]; then
            echo "stub basebackup verify failure: tampered ciphertext" >&2
            exit 1
        fi
        echo "basebackup verify OK: stub"
        exit 0
        ;;
    restore)
        if [ "${STUB_BB_RESTORE_FAIL:-0}" = 1 ]; then
            echo "OpenSSL decryption failed (wrong passphrase or corrupt ciphertext); target not created" >&2
            exit 1
        fi
        target=""
        backup=""
        label=""
        passfile=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --target) target=$2; shift 2 ;;
                --backup-dir) backup=$2; shift 2 ;;
                --label) label=$2; shift 2 ;;
                --passphrase-file) passfile=$2; shift 2 ;;
                *) shift ;;
            esac
        done
        [ -n "$target" ] || { echo "stub restore: missing target" >&2; exit 2; }
        [ -n "$backup" ] && [ -n "$label" ] || { echo "stub restore: missing backup/label" >&2; exit 2; }
        [ -f "$passfile" ] || { echo "stub restore: missing passphrase file" >&2; exit 1; }
        mkdir -p "$target/base/1" "$target/global" "$target/pg_wal"
        printf '18\n' > "$target/PG_VERSION"
        printf '# stub postgresql.conf\n' > "$target/postgresql.conf"
        printf 'stub backup_label\n' > "$target/backup_label"
        printf 'stub manifest\n' > "$target/backup_manifest"
        printf 'stub control\n' > "$target/global/pg_control"
        printf 'stub index\n' > "$target/base/1/12345"
        if [ "${STUB_NO_HISTORY:-0}" != 1 ]; then
            printf '1\t0/1000000\tno recovery target specified\n' > "$target/pg_wal/00000002.history"
        fi
        echo "basebackup restored: label=$label target=$target source=local"
        exit 0
        ;;
    *)
        echo "stub basebackup_crypt: unsupported subcommand $sub" >&2
        exit 2
        ;;
esac
STUB
cat > "$STUB_WAL" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--help" ]; then
    echo "stub wal_archive_crypt.sh"
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'wal_archive_crypt %s\n' "$*" >> "$STUB_ARGV_LOG"
sub=${1:-}
case "$sub" in
    verify)
        if [ "${STUB_WAL_VERIFY_FAIL:-0}" = 1 ]; then
            echo "stub WAL verify failure: manifest/object mismatch" >&2
            exit 1
        fi
        echo "local WAL archive verify OK: entries=3 dir=stub"
        exit 0
        ;;
    fetch)
        target=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --target) target=$2; shift 2 ;;
                *) shift ;;
            esac
        done
        [ -n "$target" ] || { echo "stub fetch: missing target" >&2; exit 2; }
        printf 'stub-wal-bytes\n' > "$target"
        exit 0
        ;;
    *)
        echo "stub wal_archive_crypt: unsupported subcommand $sub" >&2
        exit 2
        ;;
esac
STUB
chmod +x "$STUB_BB" "$STUB_WAL"

cat > "$TMPROOT/fakebin/pg_verifybackup" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_verifybackup (PostgreSQL) 18.0"
    exit 0
fi
echo "pg_verifybackup stub OK: $*"
exit 0
STUB
cat > "$TMPROOT/fakebin/psql" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    case "$0" in
        *pgrust*) echo "psql (PostgreSQL) 18.0 (pgrust)" ;;
        *) echo "psql (PostgreSQL) 18.0" ;;
    esac
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'psql %s\n' "$*" >> "$STUB_ARGV_LOG"
sql=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-c" ]; then
        sql=$arg
    fi
    prev=$arg
done
case "$sql" in
    *"pg_is_in_recovery"*)
        if [ "${STUB_NEVER_PROMOTE:-0}" = 1 ]; then
            echo t
            exit 0
        fi
        delay=${STUB_PROMOTE_DELAY:-0}
        countf="${STUB_STATE_DIR:-/tmp}/recovery_count"
        count=0
        [ -f "$countf" ] && count=$(cat "$countf" 2>/dev/null || echo 0)
        if [ "$count" -lt "$delay" ]; then
            if [ "${STUB_PROMOTE_SLEEP:-0}" != 0 ]; then
                sleep "$STUB_PROMOTE_SLEEP"
            fi
            echo $((count + 1)) > "$countf"
            echo t
            exit 0
        fi
        echo f
        exit 0
        ;;
    "SELECT version()"*)
        case "$0" in
            *pgrust*) echo "pgrust 0.4-beta (PostgreSQL 18.0 compatible)" ;;
            *) echo "PostgreSQL 18.0 (stub) on stub" ;;
        esac
        exit 0
        ;;
    *"pg_walfile_name"*)
        if [ "${STUB_PSQL_FAIL_WALFILE:-0}" = 1 ]; then
            exit 1
        fi
        tl=${STUB_TIMELINE:-2}
        printf '%08X000000000000000001\n' "$tl"
        exit 0
        ;;
    *'string_agg(md5(t::text)'*)
        echo "${STUB_CHECKSUM:-0123456789abcdef0123456789abcdef}"
        exit 0
        ;;
    'SELECT count(*) FROM "public"."marker"'*)
        if [ "${STUB_TABLE_QUERY_FAIL:-0}" = 1 ]; then
            exit 1
        fi
        echo "${STUB_ROWS:-2}"
        exit 0
        ;;
    *"FROM pg_am WHERE amname"*)
        echo 1
        exit 0
        ;;
    *"current_setting('server_version_num')"*)
        if [ "${STUB_GENERIC_FALSE:-0}" = 1 ]; then
            echo f
        else
            echo t
        fi
        exit 0
        ;;
    *"count(*) = 2"*)
        if [ "${STUB_SQL_FALSE:-0}" = 1 ]; then
            echo f
        else
            echo t
        fi
        exit 0
        ;;
    *)
        echo 1
        exit 0
        ;;
esac
STUB
cat > "$TMPROOT/fakebin/postgres" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    echo "postgres (PostgreSQL) 18.0"
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'postgres %s\n' "$*" >> "$STUB_ARGV_LOG"
if [ -n "${PGPASSWORD+set}" ] || [ -n "${PGPASSFILE+set}" ]; then
    [ -n "${STUB_ARGV_LOG:-}" ] && printf 'postgres-env-secret-leak\n' >> "$STUB_ARGV_LOG"
fi
if [ -n "${STUB_STATE_DIR:-}" ]; then
    mkdir -p "$STUB_STATE_DIR"
    printf '%s\n' "$$" > "$STUB_STATE_DIR/postgres.pid"
fi
cleanup_stub() {
    rm -f "${STUB_STATE_DIR:-/tmp}/postgres.pid" 2>/dev/null || true
    exit 0
}
trap cleanup_stub TERM INT
while :; do
    sleep 0.2
done
STUB
chmod +x "$TMPROOT/fakebin/pg_verifybackup" "$TMPROOT/fakebin/psql" "$TMPROOT/fakebin/postgres"
FAKE_PG_BIN="$TMPROOT/fakebin"

PGRUST_FAKE_BIN="$TMPROOT/pgrust-fake"
mkdir -p "$PGRUST_FAKE_BIN/share/timezone"
: > "$PGRUST_FAKE_BIN/share/postgres.bki"
cp "$TMPROOT/fakebin/psql" "$PGRUST_FAKE_BIN/psql"
cat > "$PGRUST_FAKE_BIN/postgres" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    echo "pgrust 0.4-beta (PostgreSQL 18.0 compatible)"
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'pgrust-postgres %s\n' "$*" >> "$STUB_ARGV_LOG"
if [ -n "${STUB_STATE_DIR:-}" ]; then
    mkdir -p "$STUB_STATE_DIR"
    printf '%s\n' "$$" > "$STUB_STATE_DIR/postgres.pid"
fi
cleanup_stub() {
    rm -f "${STUB_STATE_DIR:-/tmp}/postgres.pid" 2>/dev/null || true
    exit 0
}
trap cleanup_stub TERM INT
while :; do
    sleep 0.2
done
STUB
cat > "$PGRUST_FAKE_BIN/pg_checksums" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    echo "pg_checksums (PostgreSQL) 18.0 (pgrust)"
    exit 0
fi
[ -n "${STUB_ARGV_LOG:-}" ] && printf 'pg_checksums %s\n' "$*" >> "$STUB_ARGV_LOG"
if [ "${STUB_PG_CHECKSUMS_FAIL:-0}" = 1 ]; then
    echo "pg_checksums: error: checksum failure in block 1" >&2
    exit 1
fi
echo "Checksum operation completed"
echo "Files scanned: 2"
echo "Blocks scanned: 1"
echo "Bad checksums: 0"
exit 0
STUB
chmod +x "$PGRUST_FAKE_BIN/postgres" "$PGRUST_FAKE_BIN/psql" "$PGRUST_FAKE_BIN/pg_checksums"

PGRUST_NOSHARE_BIN="$TMPROOT/pgrust-noshare"
mkdir -p "$PGRUST_NOSHARE_BIN"
cp "$PGRUST_FAKE_BIN/postgres" "$PGRUST_FAKE_BIN/psql" "$PGRUST_FAKE_BIN/pg_checksums" "$PGRUST_NOSHARE_BIN/"

make_fixture() {
    local root=$1 bts=$2 wts=$3
    rm -rf "$root"
    mkdir -p "$root/backup/$LABEL" "$root/wal"
    {
        printf '# format=pgrust-basebackup-manifest-v2\n'
        printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '%s\t%s\tbasebackup.tar.enc\t%s\t1234\t%s\t%s\t1234\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
            "$bts" "$LABEL" "$H64A" "$H64B" "$H64C" "$H64C"
    } > "$root/backup/$LABEL/basebackup-manifest.tsv"
    printf 'ciphertext-placeholder\n' > "$root/backup/$LABEL/basebackup.tar.enc"
    {
        printf '# format=pgrust-wal-archive-manifest-v2\n'
        printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '%s\t000000010000000000000001\t000000010000000000000001.enc\t%s\t1024\t%s\t1024\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C"
        printf '%s\t000000010000000000000002\t000000010000000000000002.enc\t%s\t1024\t%s\t1024\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C"
        printf '%s\t000000010000000000000001.00000028.backup\t000000010000000000000001.00000028.backup.enc\t%s\t256\t%s\t256\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C"
    } > "$root/wal/wal-archive-manifest.tsv"
    printf 'wal-ciphertext-placeholder\n' > "$root/wal/000000010000000000000001.enc"
}

FIX_VALID="$TMPROOT/fixtures/valid"
make_fixture "$FIX_VALID" "$TS_BASE" "$TS_WAL"
BACKUP_DIR="$FIX_VALID/backup"
WAL_DIR="$FIX_VALID/wal"
OFFSITE_DIR="$TMPROOT/offsite-base"
WAL_OFFSITE_DIR="$TMPROOT/offsite-wal"
mkdir -p "$OFFSITE_DIR" "$WAL_OFFSITE_DIR"

RUN_ENV=()
run_cadence_inner() {
    local envs=(
        PITR_ENCRYPTED_NOW_EPOCH="$FIXED_EPOCH"
        PITR_ENCRYPTED_BASEBACKUP_CRYPT="$STUB_BB"
        PITR_ENCRYPTED_WAL_ARCHIVE_CRYPT="$STUB_WAL"
        PG_BIN="$FAKE_PG_BIN"
        TMPDIR="$TMPROOT/tmp"
        STUB_ARGV_LOG="$STUB_ARGV_LOG"
        STUB_STATE_DIR="$STUB_STATE_DIR"
    )
    local i=0
    while [ "$i" -lt "${#RUN_ENV[@]}" ]; do
        envs[${#envs[@]}]=${RUN_ENV[$i]}
        i=$((i + 1))
    done
    set +e
    LAST_OUT=$(env "${envs[@]}" "$CADENCE" "$@" 2>&1)
    LAST_RC=$?
    set -e
    printf '%s\n' "$LAST_OUT" >> "$ALL_LOG"
}

run_cadence() {
    RUN_ENV=()
    run_cadence_inner "$@"
}

run_cadence_env() {
    RUN_ENV=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        RUN_ENV[${#RUN_ENV[@]}]=$1
        shift
    done
    if [ "${1:-}" = "--" ]; then
        shift
    fi
    run_cadence_inner "$@"
}

clear_state() {
    : > "$STUB_ARGV_LOG"
    rm -f "$STUB_STATE_DIR/recovery_count" "$STUB_STATE_DIR/postgres.pid"
    rm -rf "$TMPROOT/tmp"
    mkdir -p "$TMPROOT/tmp"
}

# --- Help / usage / option validation --------------------------------------

run_cadence --help
expect_ok "help"
expect_substr "help-schema" "pgrust-encrypted-pitr-cadence-report-v1"
expect_substr "help-history-schema" "pgrust-encrypted-pitr-cadence-history-v1"
expect_substr "help-verify-only" "--verify-only"
expect_substr "help-offsite-immutable" "--offsite-immutable"

run_cadence --unknown-option
expect_fail_rc_substr "usage-unknown-option" 2 "unknown option"

run_cadence --backup-dir
expect_fail_rc_substr "usage-missing-value" 2 "requires a value"

run_cadence --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "usage-missing-backup-dir" 2 "missing --backup-dir"

run_cadence --backup-dir "$BACKUP_DIR" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "usage-missing-label" 2 "missing --label"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "usage-missing-wal-dir" 2 "missing --wal-archive-dir"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR"
expect_fail_rc_substr "usage-missing-passphrase" 2 "missing --passphrase-file"

run_cadence --backup-dir "$BACKUP_DIR" --label "../evil" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "usage-invalid-label" 2 "invalid --label"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --max-age-seconds abc
expect_fail_rc_substr "usage-invalid-max-age" 2 "max-age-seconds"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --max-rpo-seconds xyz
expect_fail_rc_substr "usage-invalid-max-rpo" 2 "max-rpo-seconds"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --max-rto-seconds -1
expect_fail_rc_substr "usage-invalid-max-rto" 2 "max-rto-seconds"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --port 5432
expect_fail_rc_substr "usage-port-5432" 2 "must not be the default PostgreSQL port 5432"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --target-time "2026-12-28 12:00:00+00" --target-lsn "0/1000000"
expect_fail_rc_substr "usage-target-both" 2 "mutually exclusive"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --target-time now
expect_fail_rc_substr "usage-target-now" 2 "now is not allowed"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --target-lsn bogus
expect_fail_rc_substr "usage-invalid-target-lsn" 2 "target-lsn"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --expect-rows marker=abc
expect_fail_rc_substr "usage-invalid-expect-rows" 2 "expect-rows count"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --expect-checksum marker=xyz
expect_fail_rc_substr "usage-invalid-expect-checksum" 2 "expect-checksum value"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-sql ""
expect_fail_rc_substr "usage-empty-verify-sql" 2 "non-empty SQL"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --offsite-immutable
expect_fail_rc_substr "usage-offsite-immutable-without-dir" 2 "requires --offsite-dir"

run_cadence_env PITR_ENCRYPTED_OFFSITE_IMMUTABLE=maybe -- --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "usage-invalid-offsite-boolean" 2 "must be boolean"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" positional-extra
expect_fail_rc_substr "usage-positional" 2 "unexpected positional argument"

clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --offsite-dir "$OFFSITE_DIR" --wal-offsite-dir "$OFFSITE_DIR" --verify-only
expect_fail_rc_substr "runtime-offsite-dirs-must-differ" 1 "must differ"

# Runtime validation failures (rc 1, reports still written in verify-only mode).
clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$BADPERM_PASS" --verify-only --report-json "$TMPROOT/out/badperm.json"
expect_fail_rc_substr "runtime-passphrase-permissions" 1 "permissions are 644"
assert_file_exists "runtime-passphrase-permissions-report" "$TMPROOT/out/badperm.json"
json_check "runtime-passphrase-permissions-json" "$TMPROOT/out/badperm.json" 'd["status"] == "FAIL" and d["exit_code"] == 1 and any("permissions are 644" in e for e in d["errors"])'

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$LINK_PASS" --verify-only
expect_fail_rc_substr "runtime-passphrase-symlink" 1 "symlink"

run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$EMPTY_PASS" --verify-only
expect_fail_rc_substr "runtime-passphrase-empty" 1 "first line is empty"

EMPTY_PG_BIN="$TMPROOT/emptybin"
mkdir -p "$EMPTY_PG_BIN"
clear_state
run_cadence_env PG_BIN="$EMPTY_PG_BIN" -- --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --report-json "$TMPROOT/out/missing-tools.json"
expect_fail_rc_substr "runtime-missing-pg-tools" 1 "required tool pg_verifybackup"
json_check "runtime-missing-pg-tools-json" "$TMPROOT/out/missing-tools.json" 'd["status"] == "FAIL" and any("pg_verifybackup" in e for e in d["errors"])'

clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --basebackup-crypt "$TMPROOT/stubs/missing.sh" --verify-only --report-json "$TMPROOT/out/missing-bb-script.json"
expect_fail_rc_substr "runtime-missing-basebackup-script" 1 "basebackup_crypt.sh is missing"
json_check "runtime-missing-basebackup-script-json" "$TMPROOT/out/missing-bb-script.json" 'd["status"] == "FAIL"'

# --- check / dry-run: validation and no writes -----------------------------

clear_state
CHK_DIR="$TMPROOT/check-should-not-exist"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --offsite-dir "$OFFSITE_DIR" --wal-offsite-dir "$WAL_OFFSITE_DIR" --offsite-immutable --check --verify-only --report-json "$CHK_DIR/report.json" --report-markdown "$CHK_DIR/report.md" --history-file "$CHK_DIR/history.jsonl" --work-dir "$CHK_DIR/work"
expect_ok "check-verify-only-ok"
expect_substr "check-verify-only-plan" "PITR_ENCRYPTED_CADENCE_PLAN_OK mode=dry-run verify_only=true"
expect_substr "check-verify-only-rpo" "rpo_seconds=30"
expect_substr "check-verify-only-offsite" "offsite_immutable=true"
assert_no_path "check-verify-only-no-writes" "$CHK_DIR" "$TMPROOT/tmp/pgrust-pitr-encrypted"
if grep -Eq '^(basebackup_crypt restore|basebackup_crypt verify.*--label.*|wal_archive_crypt verify|postgres )' "$STUB_ARGV_LOG"; then
    if grep -Eq '^(basebackup_crypt restore|postgres )' "$STUB_ARGV_LOG"; then
        fail "check-verify-only-no-restore" "unexpected restore/server invocation" "$(cat "$STUB_ARGV_LOG")"
    fi
fi
if ! grep -Fq "basebackup_crypt verify --backup-dir $BACKUP_DIR --label $LABEL --passphrase-file $PASS_FILE --offsite-dir $OFFSITE_DIR --offsite-immutable" "$STUB_ARGV_LOG"; then
    fail "check-verify-only-verify-args" "expected basebackup verify offsite args" "$(cat "$STUB_ARGV_LOG")"
fi
pass "check-verify-only-verify-args"
if ! grep -Fq "wal_archive_crypt verify --archive-dir $WAL_DIR --passphrase-file $PASS_FILE --offsite-dir $WAL_OFFSITE_DIR --offsite-immutable" "$STUB_ARGV_LOG"; then
    fail "check-verify-only-wal-args" "expected WAL verify offsite args" "$(cat "$STUB_ARGV_LOG")"
fi
pass "check-verify-only-wal-args"

clear_state
CHK2="$TMPROOT/check-full-should-not-exist"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --target-time "2026-12-28 12:00:00+00" --table public.marker --expect-rows public.marker=2 --dry-run --report-json "$CHK2/report.json" --history-file "$CHK2/history.jsonl" --work-dir "$CHK2/work"
expect_ok "dry-run-full-ok"
expect_substr "dry-run-full-plan" "PITR_ENCRYPTED_CADENCE_PLAN_OK mode=dry-run verify_only=false"
expect_substr "dry-run-full-target" "target=time:2026-12-28 12:00:00+00"
assert_no_path "dry-run-full-no-writes" "$CHK2"
if grep -Eq '^(basebackup_crypt restore|postgres )' "$STUB_ARGV_LOG"; then
    fail "dry-run-full-no-restore" "unexpected restore/postgres invocation" "$(cat "$STUB_ARGV_LOG")"
fi
pass "dry-run-full-no-restore"

clear_state
run_cadence_env STUB_BB_VERIFY_FAIL=1 -- --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --check --verify-only --report-json "$CHK_DIR/report.json"
expect_fail_rc_substr "check-verify-fail-closed" 1 "basebackup_crypt.sh verify failed"
expect_substr "check-verify-fail-plan-fail" "PITR_ENCRYPTED_CADENCE_FAIL mode=dry-run"
assert_no_path "check-verify-fail-no-report" "$CHK_DIR"
assert_no_secret "check-no-secret-output" "$ALL_LOG"

# --- verify-only reports/history -------------------------------------------

clear_state
OUT1="$TMPROOT/out/verify-only"
mkdir -p "$OUT1"
HIST1="$OUT1/history.jsonl"
printf '{"preexisting":true}' > "$HIST1"
chmod 600 "$HIST1"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --offsite-dir "$OFFSITE_DIR" --wal-offsite-dir "$WAL_OFFSITE_DIR" --offsite-immutable --table public.marker --expect-rows public.marker=2 --verify-only --report-json "$OUT1/report.json" --report-markdown "$OUT1/report.md" --history-file "$HIST1"
expect_ok "verify-only-ok"
expect_substr "verify-only-output" "PITR_ENCRYPTED_CADENCE_OK status=PASS mode=verify-only"
json_check "verify-only-report-core" "$OUT1/report.json" 'd["schema"] == "pgrust-encrypted-pitr-cadence-report-v1" and d["status"] == "PASS" and d["exit_code"] == 0 and d["mode"] == "verify-only" and d["verify_only"] is True and d["dry_run"] is False'
json_check "verify-only-report-scope" "$OUT1/report.json" 'd["experimental"] is False and d["production_supported"] is True and d["encryption"]["scheme"] == "openssl-aes-256-cbc" and d["encryption"]["aead"] is False and d["encryption"]["mac_alg"] == "hmac-sha256" and d["encryption"]["authenticated"] is True and d["encryption"]["kms"] is False and d["offsite"]["configured"] is True and d["offsite"]["basebackup_dir"] == "'"$OFFSITE_DIR"'" and d["offsite"]["wal_dir"] == "'"$WAL_OFFSITE_DIR"'" and d["offsite"]["immutable"] is True and d["offsite"]["local_only"] is True and d["offsite"]["worm"] is False'
json_check "verify-only-report-basebackup" "$OUT1/report.json" 'd["basebackup"]["label"] == "w222-test-001" and d["basebackup"]["verified"] is True and d["basebackup"]["age_seconds"] == 60 and d["basebackup"]["max_age_seconds"] == 86400 and d["basebackup"]["age_ok"] is True and d["basebackup"]["stale"] is False and d["basebackup"]["recorded_at_utc"] == "'"$TS_BASE"'"'
json_check "verify-only-report-wal" "$OUT1/report.json" 'd["wal_archive"]["verified"] is True and d["wal_archive"]["entry_count"] == 3 and d["wal_archive"]["segment_count"] == 2 and d["wal_archive"]["newest_entry"] == "000000010000000000000001" and d["wal_archive"]["rpo_seconds"] == 30 and d["wal_archive"]["max_rpo_seconds"] == 86400 and d["wal_archive"]["rpo_ok"] is True'
json_check "verify-only-report-drill" "$OUT1/report.json" 'd["drill"]["requested"] is False and d["drill"]["performed"] is False and d["drill"]["skipped_reason"] == "verify-only" and d["drill"]["verified"] is False'
json_check "verify-only-report-checks" "$OUT1/report.json" 'any(c["name"] == "basebackup-verify" and c["status"] == "PASS" for c in d["checks"]) and any(c["name"] == "wal-archive-verify" and c["status"] == "PASS" for c in d["checks"]) and any(c["name"] == "drill-skipped" and c["status"] == "PASS" for c in d["checks"]) and d["errors"] == []'
json_check "verify-only-report-limits" "$OUT1/report.json" 'len(d["limitations"]) == 4 and any("no AEAD" in x for x in d["limitations"]) and any("WORM" in x for x in d["limitations"])'
assert_file_contains "verify-only-markdown-title" "$OUT1/report.md" "# Encrypted PITR cadence verification report"
assert_file_contains "verify-only-markdown-status" "$OUT1/report.md" "- **Status:** PASS"
assert_file_contains "verify-only-markdown-scope" "$OUT1/report.md" "passphrase-only AES-256-CBC/PBKDF2"
assert_mode "verify-only-report-mode" "$OUT1/report.json" 600
assert_mode "verify-only-markdown-mode" "$OUT1/report.md" 600
assert_mode "verify-only-history-mode" "$HIST1" 600
HIST1_LINES=$(wc -l < "$HIST1" | tr -d ' ')
if [ "$HIST1_LINES" != "2" ]; then
    fail "verify-only-history-preserve" "expected 2 lines (preserved + appended), got $HIST1_LINES" "$(cat "$HIST1")"
fi
pass "verify-only-history-preserve"
if [ "$(head -n 1 "$HIST1")" != '{"preexisting":true}' ]; then
    fail "verify-only-history-first-line" "preexisting line changed" "$(cat "$HIST1")"
fi
pass "verify-only-history-first-line"
history_check "verify-only-history-schema" "$HIST1" 'd["schema"] == "pgrust-encrypted-pitr-cadence-history-v1" and d["status"] == "PASS" and d["exit_code"] == 0 and d["mode"] == "verify-only" and d["experimental"] is False and d["production_supported"] is True and d["basebackup_age_seconds"] == 60 and d["rpo_seconds"] == 30 and d["drill_requested"] is False and d["drill_performed"] is False and d["errors"] == 0'
assert_no_secret "verify-only-no-secret-output" "$ALL_LOG"
assert_no_secret "verify-only-no-secret-report" "$OUT1/report.json"
assert_no_secret "verify-only-no-secret-markdown" "$OUT1/report.md"
assert_no_secret "verify-only-no-secret-history" "$HIST1"
if grep -Fq -- "$SECRET" "$STUB_ARGV_LOG"; then
    fail "verify-only-no-secret-stub-argv" "secret found in stub argv log"
fi
pass "verify-only-no-secret-stub-argv"
if grep -Eq '^(basebackup_crypt restore|postgres |psql )' "$STUB_ARGV_LOG"; then
    fail "verify-only-no-drill-calls" "unexpected drill invocation in verify-only" "$(cat "$STUB_ARGV_LOG")"
fi
pass "verify-only-no-drill-calls"

# Append a second history record and check preservation/append.
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --history-file "$HIST1"
expect_ok "verify-only-history-second-append"
HIST1_LINES=$(wc -l < "$HIST1" | tr -d ' ')
if [ "$HIST1_LINES" != "3" ]; then
    fail "verify-only-history-second-count" "expected 3 lines, got $HIST1_LINES"
fi
pass "verify-only-history-second-count"

# Verify-only failures fail closed and still record FAIL history/report.
clear_state
OUT2="$TMPROOT/out/stale-base"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --max-age-seconds 10 --verify-only --report-json "$OUT2/report.json" --history-file "$OUT2/history.jsonl"
expect_fail_rc_substr "verify-only-stale-base" 1 "basebackup age 60s exceeds max_age_seconds=10s"
json_check "stale-base-report" "$OUT2/report.json" 'd["status"] == "FAIL" and d["basebackup"]["stale"] is True and d["basebackup"]["age_ok"] is False and d["basebackup"]["age_seconds"] == 60 and len(d["errors"]) >= 1'
history_check "stale-base-history" "$OUT2/history.jsonl" 'd["status"] == "FAIL" and d["exit_code"] == 1 and d["age_ok"] is False and d["errors"] >= 1'

clear_state
OUT3="$TMPROOT/out/future-base"
FIX_FUT_BASE="$TMPROOT/fixtures/future-base"
make_fixture "$FIX_FUT_BASE" "$TS_NEWER_BASE" "$TS_WAL"
run_cadence --backup-dir "$FIX_FUT_BASE/backup" --label "$LABEL" --wal-archive-dir "$FIX_FUT_BASE/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT3/report.json"
expect_fail_rc_substr "verify-only-future-base" 1 "future"
json_check "future-base-report" "$OUT3/report.json" 'd["status"] == "FAIL" and d["basebackup"]["future"] is True and d["basebackup"]["age_ok"] is False'

clear_state
OUT4="$TMPROOT/out/stale-rpo"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --max-rpo-seconds 10 --verify-only --report-json "$OUT4/report.json" --history-file "$OUT4/history.jsonl"
expect_fail_rc_substr "verify-only-stale-rpo" 1 "WAL archive RPO 30s exceeds max_rpo_seconds=10s"
json_check "stale-rpo-report" "$OUT4/report.json" 'd["status"] == "FAIL" and d["wal_archive"]["stale"] is True and d["wal_archive"]["rpo_ok"] is False and d["wal_archive"]["rpo_seconds"] == 30'
history_check "stale-rpo-history" "$OUT4/history.jsonl" 'd["status"] == "FAIL" and d["rpo_ok"] is False'

clear_state
OUT5="$TMPROOT/out/future-wal"
FIX_FUT_WAL="$TMPROOT/fixtures/future-wal"
make_fixture "$FIX_FUT_WAL" "$TS_BASE" "$TS_NEWER_WAL"
run_cadence --backup-dir "$FIX_FUT_WAL/backup" --label "$LABEL" --wal-archive-dir "$FIX_FUT_WAL/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT5/report.json"
expect_fail_rc_substr "verify-only-future-wal" 1 "future"
json_check "future-wal-report" "$OUT5/report.json" 'd["status"] == "FAIL" and d["wal_archive"]["future"] is True and d["wal_archive"]["rpo_ok"] is False'

clear_state
OUT6="$TMPROOT/out/bb-verify-fail"
run_cadence_env STUB_BB_VERIFY_FAIL=1 -- --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT6/report.json"
expect_fail_rc_substr "verify-only-bb-verify-fail" 1 "basebackup_crypt.sh verify failed"
json_check "bb-verify-fail-report" "$OUT6/report.json" 'd["status"] == "FAIL" and d["basebackup"]["verified"] is False and any("basebackup_crypt.sh verify failed" in e for e in d["errors"])'

clear_state
OUT7="$TMPROOT/out/wal-verify-fail"
run_cadence_env STUB_WAL_VERIFY_FAIL=1 -- --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT7/report.json"
expect_fail_rc_substr "verify-only-wal-verify-fail" 1 "wal_archive_crypt.sh verify failed"
json_check "wal-verify-fail-report" "$OUT7/report.json" 'd["status"] == "FAIL" and d["wal_archive"]["verified"] is False and any("wal_archive_crypt.sh verify failed" in e for e in d["errors"])'

clear_state
FIX_BAD_BASE="$TMPROOT/fixtures/bad-base-manifest"
make_fixture "$FIX_BAD_BASE" "$TS_BASE" "$TS_WAL"
printf 'not-a-valid-header\n' > "$FIX_BAD_BASE/backup/$LABEL/basebackup-manifest.tsv"
OUT8="$TMPROOT/out/bad-base-manifest"
run_cadence --backup-dir "$FIX_BAD_BASE/backup" --label "$LABEL" --wal-archive-dir "$FIX_BAD_BASE/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT8/report.json"
expect_fail_rc_substr "verify-only-bad-base-manifest" 1 "invalid basebackup manifest header"
json_check "bad-base-manifest-report" "$OUT8/report.json" 'd["status"] == "FAIL" and any("basebackup manifest" in e for e in d["errors"])'

clear_state
FIX_BAD_WAL="$TMPROOT/fixtures/bad-wal-manifest"
make_fixture "$FIX_BAD_WAL" "$TS_BASE" "$TS_WAL"
printf 'not-a-valid-header\n' > "$FIX_BAD_WAL/wal/wal-archive-manifest.tsv"
OUT9="$TMPROOT/out/bad-wal-manifest"
run_cadence --backup-dir "$FIX_BAD_WAL/backup" --label "$LABEL" --wal-archive-dir "$FIX_BAD_WAL/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT9/report.json"
expect_fail_rc_substr "verify-only-bad-wal-manifest" 1 "invalid WAL archive manifest header"
json_check "bad-wal-manifest-report" "$OUT9/report.json" 'd["status"] == "FAIL" and any("WAL archive manifest" in e for e in d["errors"])'

clear_state
FIX_NO_SEG="$TMPROOT/fixtures/no-wal-segments"
make_fixture "$FIX_NO_SEG" "$TS_BASE" "$TS_WAL"
python3 - "$FIX_NO_SEG/wal/wal-archive-manifest.tsv" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines()
out = [l for l in lines if l.startswith("#") or ".backup" in l]
open(p, "w").write("\n".join(out) + "\n")
PY
OUT10="$TMPROOT/out/no-wal-segments"
run_cadence --backup-dir "$FIX_NO_SEG/backup" --label "$LABEL" --wal-archive-dir "$FIX_NO_SEG/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT10/report.json"
expect_fail_rc_substr "verify-only-no-wal-segments" 1 "no completed 24-hex WAL segment records"
json_check "no-wal-segments-report" "$OUT10/report.json" 'd["status"] == "FAIL" and d["wal_archive"]["segment_count"] == 0'

clear_state
FIX_MISSING_MAN="$TMPROOT/fixtures/missing-manifest"
make_fixture "$FIX_MISSING_MAN" "$TS_BASE" "$TS_WAL"
rm -f "$FIX_MISSING_MAN/backup/$LABEL/basebackup-manifest.tsv"
OUT11="$TMPROOT/out/missing-manifest"
run_cadence --backup-dir "$FIX_MISSING_MAN/backup" --label "$LABEL" --wal-archive-dir "$FIX_MISSING_MAN/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT11/report.json"
expect_fail_rc_substr "verify-only-missing-manifest" 1 "basebackup manifest unavailable"

# Environment-driven required inputs.
clear_state
OUT_ENV="$TMPROOT/out/env-config"
run_cadence_env PITR_ENCRYPTED_BACKUP_DIR="$BACKUP_DIR" PITR_ENCRYPTED_BACKUP_LABEL="$LABEL" PITR_ENCRYPTED_WAL_ARCHIVE_DIR="$WAL_DIR" PITR_ENCRYPTED_PASSPHRASE_FILE="$PASS_FILE" -- --verify-only --report-json "$OUT_ENV/report.json"
expect_ok "env-config-ok"
json_check "env-config-report" "$OUT_ENV/report.json" 'd["status"] == "PASS" and d["basebackup"]["label"] == "w222-test-001"'

# W219 pgrust-source compatibility: .pgrc archive-part records are accepted as
# opaque encrypted WAL entries (verify-only) alongside 24-hex segment records.
clear_state
FIX_PGRC="$TMPROOT/fixtures/pgrc"
make_fixture "$FIX_PGRC" "$TS_BASE" "$TS_WAL"
printf '%s\t000000010000000000000001.00802690.pgrc\t000000010000000000000001.00802690.pgrc.enc\t%s\t512\t%s\t512\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
    "$TS_WAL" "$H64A" "$H64B" "$H64C" >> "$FIX_PGRC/wal/wal-archive-manifest.tsv"
OUT_PGRC="$TMPROOT/out/pgrc-compat"
run_cadence --backup-dir "$FIX_PGRC/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRC/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$OUT_PGRC/report.json"
expect_ok "pgrc-verify-only-ok"
json_check "pgrc-verify-only-report" "$OUT_PGRC/report.json" 'd["status"] == "PASS" and d["wal_archive"]["entry_count"] == 4 and d["wal_archive"]["segment_count"] == 2 and d["wal_archive"]["pgrc_part_count"] == 1 and d["wal_archive"]["rpo_ok"] is True'

# W227 pgrust-source fixture: two by-reference .pgrc archive parts alongside
# WAL segments and a .backup history file.
clear_state
FIX_PGRUST="$TMPROOT/fixtures/pgrust"
make_fixture "$FIX_PGRUST" "$TS_BASE" "$TS_WAL"
printf '%s\t000000010000000000000001.00802690.pgrc\t000000010000000000000001.00802690.pgrc.enc\t%s\t512\t%s\t512\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
    "$TS_WAL" "$H64A" "$H64B" "$H64C" >> "$FIX_PGRUST/wal/wal-archive-manifest.tsv"
printf '%s\t000000010000000000000002.00802691.pgrc\t000000010000000000000002.00802691.pgrc.enc\t%s\t384\t%s\t384\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
    "$TS_WAL" "$H64A" "$H64B" "$H64C" >> "$FIX_PGRUST/wal/wal-archive-manifest.tsv"

# --- Full drill orchestration ----------------------------------------------

FULL_COMMON=(
    --backup-dir "$BACKUP_DIR"
    --label "$LABEL"
    --wal-archive-dir "$WAL_DIR"
    --passphrase-file "$PASS_FILE"
    --offsite-dir "$OFFSITE_DIR"
    --wal-offsite-dir "$WAL_OFFSITE_DIR"
    --offsite-immutable
    --target-time "2026-12-28 12:00:00+00"
    --expect-timeline 2
    --table public.marker
    --expect-rows public.marker=2
    --expect-checksum "public.marker=$MARKER_CHECKSUM"
    --verify-sql "SELECT count(*) = 2 FROM public.marker"
)

clear_state
OUTF="$TMPROOT/out/full-auto"
run_cadence "${FULL_COMMON[@]}" --report-json "$OUTF/report.json" --report-markdown "$OUTF/report.md" --history-file "$OUTF/history.jsonl" --max-rto-seconds 60
expect_ok "full-auto-ok"
expect_substr "full-auto-output" "PITR_ENCRYPTED_CADENCE_OK status=PASS mode=full"
json_check "full-auto-report" "$OUTF/report.json" 'd["status"] == "PASS" and d["exit_code"] == 0 and d["mode"] == "full" and d["verify_only"] is False and d["drill"]["requested"] is True and d["drill"]["performed"] is True and d["drill"]["verified"] is True and d["drill"]["target_mode"] == "time" and d["drill"]["target_time"] == "2026-12-28 12:00:00+00" and d["drill"]["verification_mode"] == "explicit" and d["drill"]["tables"] == ["public.marker"] and d["drill"]["verify_sql_count"] == 1 and d["drill"]["timeline"] == 2 and isinstance(d["drill"]["rto_seconds"], int) and d["drill"]["rto_ok"] is True and d["drill"]["temp_clean"] is True and d["drill"]["error"] is None and d["drill"]["log"] is None'
json_check "full-auto-report-checks" "$OUTF/report.json" 'all(any(c["name"] == n and c["status"] == "PASS" for c in d["checks"]) for n in ["basebackup-restore","recovery-config","recovery-promote","recovered-identity","timeline","drill-assertions","drill-pitr","drill-temp-clean","drill-rto-budget"])'
json_check "full-auto-report-errors" "$OUTF/report.json" 'd["errors"] == []'
assert_mode "full-auto-report-mode" "$OUTF/report.json" 600
assert_mode "full-auto-history-mode" "$OUTF/history.jsonl" 600
history_check "full-auto-history" "$OUTF/history.jsonl" 'd["status"] == "PASS" and d["mode"] == "full" and d["drill_requested"] is True and d["drill_performed"] is True and d["drill_verified"] is True and d["target_mode"] == "time" and d["timeline"] == 2 and d["rto_ok"] is True and d["temp_clean"] is True and d["errors"] == 0'
if ! grep -Fq "basebackup_crypt restore --backup-dir $BACKUP_DIR --label $LABEL --target " "$STUB_ARGV_LOG" || ! grep -Fq -- "--passphrase-file $PASS_FILE --pg-bin $FAKE_PG_BIN --offsite-dir $OFFSITE_DIR --offsite-immutable" "$STUB_ARGV_LOG"; then
    fail "full-auto-restore-args" "expected restore invocation with offsite immutable args" "$(cat "$STUB_ARGV_LOG")"
fi
pass "full-auto-restore-args"
if ! grep -Fq "postgres -D $TMPROOT/tmp/pgrust-pitr-encrypted" "$STUB_ARGV_LOG"; then
    fail "full-auto-postgres-invoked" "expected stub postgres invocation under TMPDIR" "$(cat "$STUB_ARGV_LOG")"
fi
pass "full-auto-postgres-invoked"
if [ -n "$(find "$TMPROOT/tmp" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
    fail "full-auto-temp-clean" "auto workdir left under TMPDIR" "$(find "$TMPROOT/tmp" -mindepth 1 -maxdepth 1 -print)"
fi
pass "full-auto-temp-clean"
assert_no_stub_server "full-auto-server-stopped"
assert_no_secret "full-auto-no-secret-report" "$OUTF/report.json"
assert_no_secret "full-auto-no-secret-history" "$OUTF/history.jsonl"

# Inherited source TLS/libpq env must not break the local encrypted PITR drill
# and must not reach the restored postgres server process env.
clear_state
OUTF_ENV="$TMPROOT/out/full-inherited-tls-env"
INHERITED_SECRET="w228-inherited-source-password-marker"
run_cadence_env PGHOST=localhost PGPORT=1 PGUSER=sourceuser PGPASSWORD="$INHERITED_SECRET" \
    PGPASSFILE="$TMPROOT/source.pgpass" PGSSLMODE=verify-full PGSSLROOTCERT="$TMPROOT/ca.crt" -- \
    "${FULL_COMMON[@]}" --report-json "$OUTF_ENV/report.json" --history-file "$OUTF_ENV/history.jsonl"
expect_ok "full-inherited-tls-env-ok"
json_check "full-inherited-tls-env-report" "$OUTF_ENV/report.json" 'd["status"] == "PASS" and d["drill"]["performed"] is True and d["drill"]["verified"] is True'
if grep -Fq "postgres-env-secret-leak" "$STUB_ARGV_LOG"; then
    fail "full-inherited-tls-env-cleared" "restored postgres inherited PGPASSWORD/PGPASSFILE" "$(cat "$STUB_ARGV_LOG")"
fi
if grep -Fq -- "$INHERITED_SECRET" "$STUB_ARGV_LOG" "$ALL_LOG" "$OUTF_ENV/report.json" "$OUTF_ENV/history.jsonl"; then
    fail "full-inherited-tls-env-secret" "inherited source password leaked into output/logs"
fi
pass "full-inherited-tls-env-postgres-env-cleared"

# Explicit work-dir is kept, recovery files inspectable, restore_command script works.
clear_state
WORK1="$TMPROOT/work-explicit"
run_cadence "${FULL_COMMON[@]}" --work-dir "$WORK1" --report-json "$TMPROOT/out/full-work.json"
expect_ok "full-explicit-workdir-ok"
assert_file_exists "full-explicit-workdir-kept" "$WORK1"
assert_file_exists "full-explicit-restore-script" "$WORK1/restore_wal.sh"
assert_mode "full-explicit-restore-script-mode" "$WORK1/restore_wal.sh" 700
assert_file_contains "full-explicit-restore-script-wal" "$WORK1/restore_wal.sh" "$STUB_WAL"
assert_file_contains "full-explicit-restore-script-archive" "$WORK1/restore_wal.sh" "$WAL_DIR"
assert_file_contains "full-explicit-restore-script-offsite" "$WORK1/restore_wal.sh" "$WAL_OFFSITE_DIR"
assert_file_contains "full-explicit-restore-script-passfile" "$WORK1/restore_wal.sh" "$PASS_FILE"
# shellcheck disable=SC2016
assert_file_contains "full-explicit-restore-script-placeholders" "$WORK1/restore_wal.sh" '--filename "$1" --target "$2"'
assert_file_not_contains "full-explicit-restore-script-no-secret" "$WORK1/restore_wal.sh" "$SECRET"
assert_file_contains "full-explicit-conf-restore" "$WORK1/pgdata/postgresql.conf" "restore_command = '"
assert_file_contains "full-explicit-conf-restore-shell" "$WORK1/pgdata/postgresql.conf" "restore_command = '/bin/sh ''"
assert_file_contains "full-explicit-conf-time" "$WORK1/pgdata/postgresql.conf" "recovery_target_time = '2026-12-28 12:00:00+00'"
assert_file_contains "full-explicit-conf-promote" "$WORK1/pgdata/postgresql.conf" "recovery_target_action = 'promote'"
assert_file_contains "full-explicit-conf-listen" "$WORK1/pgdata/postgresql.conf" "listen_addresses = ''"
assert_file_contains "full-explicit-conf-port" "$WORK1/pgdata/postgresql.conf" "port = 55435"
assert_file_contains "full-explicit-conf-archive-off" "$WORK1/pgdata/postgresql.conf" "archive_mode = off"
json_check "full-explicit-report-log" "$TMPROOT/out/full-work.json" 'd["status"] == "PASS" and d["drill"]["log"] == "'"$WORK1/drill.log"'" and d["drill"]["temp_clean"] is True'
"$WORK1/restore_wal.sh" 000000010000000000000001 "$TMPROOT/fetched.wal"
FETCH_RC=$?
if [ "$FETCH_RC" -ne 0 ] || [ ! -f "$TMPROOT/fetched.wal" ]; then
    fail "full-explicit-restore-script-invoke" "restore_wal.sh fetch stub failed" "$(cat "$WORK1/wal-fetch.log" 2>/dev/null || true)"
fi
pass "full-explicit-restore-script-invoke"
if ! /bin/sh "$WORK1/restore_wal.sh" 000000010000000000000002 "$TMPROOT/fetched-sh.wal" || [ ! -f "$TMPROOT/fetched-sh.wal" ]; then
    fail "full-explicit-restore-script-sh-invoke" "restore_wal.sh fetch stub via /bin/sh failed" "$(cat "$WORK1/wal-fetch.log" 2>/dev/null || true)"
fi
pass "full-explicit-restore-script-sh-invoke"
if ! grep -Fq "wal_archive_crypt fetch --archive-dir $WAL_DIR --offsite-dir $WAL_OFFSITE_DIR --passphrase-file $PASS_FILE --filename 000000010000000000000001 --target $TMPROOT/fetched.wal" "$STUB_ARGV_LOG"; then
    fail "full-explicit-fetch-argv" "expected fetch args from restore_wal.sh" "$(cat "$STUB_ARGV_LOG")"
fi
pass "full-explicit-fetch-argv"
assert_no_secret "full-explicit-fetch-no-secret" "$WORK1/restore_wal.sh"

# Default latest-WAL target heuristic.
clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --table public.marker --expect-rows public.marker=2 --report-json "$TMPROOT/out/latest.json"
expect_ok "full-latest-target-ok"
json_check "full-latest-target-report" "$TMPROOT/out/latest.json" 'd["status"] == "PASS" and d["drill"]["target_mode"] == "latest" and isinstance(d["drill"]["target_time"], str) and d["drill"]["target_time"].endswith("+00") and d["drill"]["verified"] is True'

# LSN target.
clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --target-lsn "0/1000000" --table public.marker --expect-rows public.marker=2 --report-json "$TMPROOT/out/lsn.json"
expect_ok "full-lsn-target-ok"
json_check "full-lsn-target-report" "$TMPROOT/out/lsn.json" 'd["status"] == "PASS" and d["drill"]["target_mode"] == "lsn" and d["drill"]["target_lsn"] == "0/1000000" and d["drill"]["target_time"] is None and d["drill"]["verified"] is True'

# Generic verification mode when no explicit assertions.
clear_state
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --report-json "$TMPROOT/out/generic.json"
expect_ok "full-generic-ok"
json_check "full-generic-report" "$TMPROOT/out/generic.json" 'd["status"] == "PASS" and d["drill"]["verification_mode"] == "generic" and d["drill"]["verified"] is True'

# Full-drill negatives.
clear_state
OUTF_FAIL="$TMPROOT/out/full-restore-fail"
run_cadence_env STUB_BB_RESTORE_FAIL=1 -- "${FULL_COMMON[@]}" --report-json "$OUTF_FAIL/report.json" --history-file "$OUTF_FAIL/history.jsonl"
expect_fail_rc_substr "full-restore-fail" 1 "encrypted basebackup restore failed"
json_check "full-restore-fail-report" "$OUTF_FAIL/report.json" 'd["status"] == "FAIL" and d["drill"]["performed"] is True and d["drill"]["verified"] is False and d["drill"]["temp_clean"] is True and "restore failed" in (d["drill"]["error"] or "") and any(c["name"] == "basebackup-restore" and c["status"] == "FAIL" for c in d["checks"])'
history_check "full-restore-fail-history" "$OUTF_FAIL/history.jsonl" 'd["status"] == "FAIL" and d["drill_verified"] is False and d["errors"] >= 1'
if grep -Eq '^postgres ' "$STUB_ARGV_LOG"; then
    fail "full-restore-fail-no-server" "postgres should not start after restore failure" "$(cat "$STUB_ARGV_LOG")"
fi
pass "full-restore-fail-no-server"
assert_no_secret "full-restore-fail-no-secret-output" "$ALL_LOG"

clear_state
OUTF_ROWS="$TMPROOT/out/full-rows-mismatch"
run_cadence_env STUB_ROWS=1 -- "${FULL_COMMON[@]}" --report-json "$OUTF_ROWS/report.json" --history-file "$OUTF_ROWS/history.jsonl"
expect_fail_rc_substr "full-marker-rows-fail" 1 "row count mismatch for table 'public.marker': expected 2, recovered 1"
json_check "full-marker-rows-report" "$OUTF_ROWS/report.json" 'd["status"] == "FAIL" and d["drill"]["performed"] is True and d["drill"]["verified"] is False and d["drill"]["temp_clean"] is True and any(c["name"] == "drill-assertions" and c["status"] == "FAIL" for c in d["checks"])'
assert_no_stub_server "full-marker-rows-server-stopped"

clear_state
OUTF_SQL="$TMPROOT/out/full-sql-false"
run_cadence_env STUB_SQL_FALSE=1 -- "${FULL_COMMON[@]}" --report-json "$OUTF_SQL/report.json"
expect_fail_rc_substr "full-verify-sql-fail" 1 "non-truthy value"
assert_no_stub_server "full-verify-sql-server-stopped"

clear_state
OUTF_CHK="$TMPROOT/out/full-checksum-fail"
run_cadence_env STUB_CHECKSUM=fedcba9876543210fedcba9876543210 -- "${FULL_COMMON[@]}" --report-json "$OUTF_CHK/report.json"
expect_fail_rc_substr "full-checksum-fail" 1 "checksum mismatch for table 'public.marker'"
assert_no_stub_server "full-checksum-server-stopped"

clear_state
OUTF_TL="$TMPROOT/out/full-timeline-fail"
run_cadence_env STUB_TIMELINE=3 -- "${FULL_COMMON[@]}" --report-json "$OUTF_TL/report.json"
expect_fail_rc_substr "full-timeline-mismatch" 1 "timeline mismatch: expected 2, got 3"
json_check "full-timeline-report" "$OUTF_TL/report.json" 'd["status"] == "FAIL" and d["drill"]["verified"] is False and any(c["name"] == "timeline" and c["status"] == "FAIL" for c in d["checks"])'
assert_no_stub_server "full-timeline-server-stopped"

clear_state
OUTF_HIST="$TMPROOT/out/full-history-fail"
run_cadence_env STUB_NO_HISTORY=1 -- "${FULL_COMMON[@]}" --report-json "$OUTF_HIST/report.json"
expect_fail_rc_substr "full-missing-timeline-history" 1 "missing timeline history file"
assert_no_stub_server "full-missing-history-server-stopped"

clear_state
OUTF_TIMEOUT="$TMPROOT/out/full-timeout"
run_cadence_env STUB_NEVER_PROMOTE=1 -- "${FULL_COMMON[@]}" --timeout 1 --report-json "$OUTF_TIMEOUT/report.json"
expect_fail_rc_substr "full-timeout-fail" 1 "did not promote within 1s"
json_check "full-timeout-report" "$OUTF_TIMEOUT/report.json" 'd["status"] == "FAIL" and d["drill"]["performed"] is True and d["drill"]["verified"] is False and d["drill"]["temp_clean"] is True and "did not promote" in (d["drill"]["error"] or "")'
assert_no_stub_server "full-timeout-server-stopped"

clear_state
OUTF_RTO="$TMPROOT/out/full-rto-fail"
run_cadence_env STUB_PROMOTE_DELAY=2 STUB_PROMOTE_SLEEP=1 -- "${FULL_COMMON[@]}" --max-rto-seconds 1 --report-json "$OUTF_RTO/report.json" --history-file "$OUTF_RTO/history.jsonl"
expect_fail_rc_substr "full-max-rto-fail" 1 "RTO"
json_check "full-max-rto-report" "$OUTF_RTO/report.json" 'd["status"] == "FAIL" and d["drill"]["verified"] is True and d["drill"]["rto_ok"] is False and d["drill"]["rto_seconds"] > 1 and any(c["name"] == "drill-rto-budget" and c["status"] == "FAIL" for c in d["checks"])'
history_check "full-max-rto-history" "$OUTF_RTO/history.jsonl" 'd["status"] == "FAIL" and d["drill_verified"] is True and d["rto_ok"] is False and d["errors"] >= 1'
assert_no_stub_server "full-max-rto-server-stopped"

clear_state
WORK_BAD="$TMPROOT/work-nonempty"
mkdir -p "$WORK_BAD"
printf 'keep-me\n' > "$WORK_BAD/existing.txt"
OUTF_WORK="$TMPROOT/out/full-workdir-fail"
run_cadence "${FULL_COMMON[@]}" --work-dir "$WORK_BAD" --report-json "$OUTF_WORK/report.json"
expect_fail_rc_substr "full-workdir-nonempty" 1 "explicit --work-dir must be empty"
json_check "full-workdir-report" "$OUTF_WORK/report.json" 'd["status"] == "FAIL" and d["drill"]["performed"] is False and d["drill"]["skipped_reason"] == "work-dir" and any("explicit --work-dir must be empty" in e for e in d["errors"])'
assert_file_contains "full-workdir-preserved" "$WORK_BAD/existing.txt" "keep-me"
assert_no_stub_server "full-workdir-server-stopped"

# --- Gated experimental pgrust-source encrypted PITR cadence ---------------

clear_state
run_cadence --mode pgrust --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-mode-without-gate" 3 "gated/experimental"
expect_substr "pgrust-gate-not-production" "NOT production PITR evidence"

clear_state
run_cadence --experimental-pgrust-pitr
expect_fail_rc_substr "pgrust-gate-flag-native-rejected" 2 "requires --mode pgrust"

clear_state
run_cadence --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-bin-native-rejected" 2 "--pgrust-bin requires --mode pgrust"

clear_state
run_cadence --pgrust-sharedir "$PGRUST_FAKE_BIN/share" --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-sharedir-native-rejected" 2 "--pgrust-sharedir requires --mode pgrust"

clear_state
run_cadence --expect-pgrc-archive-parts 1 --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-expect-pgrc-native-rejected" 2 "--expect-pgrc-archive-parts requires --mode pgrust"

clear_state
run_cadence --mode bogus --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-mode-invalid" 2 "--mode must be native or pgrust"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-mode-requires-bin" 2 "--mode pgrust requires --pgrust-bin"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --expect-pgrc-archive-parts nope --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "pgrust-expect-pgrc-nonint" 2 "--expect-pgrc-archive-parts must be a non-negative integer"

# Explicit --mode native remains allowed and keeps native report scope.
clear_state
NATIVE_EXPLICIT_JSON="$TMPROOT/out/native-explicit.json"
run_cadence --mode native --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --report-json "$NATIVE_EXPLICIT_JSON"
expect_ok "native-explicit-mode-ok"
json_check "native-explicit-mode-fields" "$NATIVE_EXPLICIT_JSON" 'd["status"] == "PASS" and d["experimental"] is False and d["production_supported"] is True and d["flavor"] == "native" and d["source_flavor"] == "native" and d["scope"] == "native-pg18-encrypted-pitr-cadence" and d["gate"]["required_flag"] is None and d["pgrust"]["enabled"] is False and d["pgrust"]["artifact_valid"] is False and d["wal_archive"]["pgrc_part_count"] == 0'

# Pgrust artifact validation.
clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$TMPROOT/no-such-pgrust" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only
expect_fail_rc_substr "pgrust-artifact-missing" 1 "pgrust artifact directory does not exist"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$FAKE_PG_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only
expect_fail_rc_substr "pgrust-artifact-native-mismatch" 1 "must report pgrust"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_NOSHARE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only
expect_fail_rc_substr "pgrust-artifact-share-missing" 1 "pgrust share tree does not exist"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --pgrust-sharedir "$TMPROOT/no-such-share" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only
expect_fail_rc_substr "pgrust-artifact-sharedir-missing" 1 "pgrust share tree does not exist"

# Pgrust dry-run/check writes nothing and prints the gated experimental plan.
clear_state
PG_CHK="$TMPROOT/pgrust-should-not-exist"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --expect-pgrc-archive-parts 2 --check --verify-only --report-json "$PG_CHK/report.json" --report-markdown "$PG_CHK/report.md" --history-file "$PG_CHK/history.jsonl" --work-dir "$PG_CHK/work"
expect_ok "pgrust-check-verify-only-ok"
expect_substr "pgrust-check-plan" "PITR_ENCRYPTED_CADENCE_PLAN_OK mode=dry-run flavor=pgrust experimental=true production_supported=false verify_only=true"
expect_substr "pgrust-check-plan-pgrc" "pgrc_parts=2 pgrc_parts_expected=2"
assert_no_path "pgrust-check-no-writes" "$PG_CHK" "$TMPROOT/tmp/pgrust-pitr-encrypted"
if grep -Eq '^(basebackup_crypt restore|pgrust-postgres |pg_checksums |psql )' "$STUB_ARGV_LOG"; then
    fail "pgrust-check-no-drill-calls" "unexpected drill invocation in pgrust check" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-check-no-drill-calls"

clear_state
PG_CHK2="$TMPROOT/pgrust-full-should-not-exist"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --target-time "2026-12-28 12:00:00+00" --table public.marker --expect-rows public.marker=2 --dry-run --report-json "$PG_CHK2/report.json" --history-file "$PG_CHK2/history.jsonl" --work-dir "$PG_CHK2/work"
expect_ok "pgrust-dry-run-full-ok"
expect_substr "pgrust-dry-run-plan" "PITR_ENCRYPTED_CADENCE_PLAN_OK mode=dry-run flavor=pgrust experimental=true production_supported=false verify_only=false"
expect_substr "pgrust-dry-run-target-info" "experimental pgrust-source encrypted PITR cadence"
assert_no_path "pgrust-dry-run-no-writes" "$PG_CHK2"
if grep -Eq '^(basebackup_crypt restore|pgrust-postgres |pg_checksums |psql )' "$STUB_ARGV_LOG"; then
    fail "pgrust-dry-run-no-drill-calls" "unexpected drill invocation in pgrust full dry-run" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-dry-run-no-drill-calls"

# Pgrust verify-only report/history schema, .pgrc structural fields, modes.
clear_state
PGV_OUT="$TMPROOT/out/pgrust-verify"
mkdir -p "$PGV_OUT"
PGV_JSON="$PGV_OUT/report.json"
PGV_MD="$PGV_OUT/report.md"
PGV_HIST="$PGV_OUT/history.jsonl"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --expect-pgrc-archive-parts 2 --verify-only --report-json "$PGV_JSON" --report-markdown "$PGV_MD" --history-file "$PGV_HIST"
expect_ok "pgrust-verify-only-ok"
expect_substr "pgrust-verify-only-output" "PITR_ENCRYPTED_CADENCE_OK status=PASS mode=verify-only flavor=pgrust experimental=true production_supported=false source_flavor=pgrust"
json_check "pgrust-verify-report-core" "$PGV_JSON" 'd["schema"] == "pgrust-encrypted-pitr-cadence-report-v1" and d["status"] == "PASS" and d["exit_code"] == 0 and d["mode"] == "verify-only" and d["experimental"] is True and d["production_supported"] is False and d["scope"] == "experimental-pgrust-source-encrypted-pitr-cadence" and d["flavor"] == "pgrust" and d["source_flavor"] == "pgrust" and d["target_flavor"] == "pgrust" and d["verify_only"] is True'
json_check "pgrust-verify-report-gate" "$PGV_JSON" 'd["gate"]["required_flag"] == "--experimental-pgrust-pitr" and d["gate"]["acknowledged"] is True and d["gate"]["requirements"] and d["pgrust"]["mode"] == "pgrust" and d["pgrust"]["enabled"] is True and d["pgrust"]["experimental"] is True and d["pgrust"]["production_supported"] is False and d["pgrust"]["artifact_valid"] is True and d["pgrust"]["artifact_bin"] == "'"$PGRUST_FAKE_BIN"'" and d["pgrust"]["sharedir"] == "'"$PGRUST_FAKE_BIN/share"'" and d["pgrust"]["checksums_kind"] == "pgrust" and d["pgrust"]["pgrc_archive_parts"] == 2 and d["pgrust"]["pgrc_archive_bytes"] == 896 and d["pgrust"]["pgrc_archive_parts_expected"] == 2 and d["pgrust"]["pgrc_archive_parts_ok"] is True and d["pgrust"]["checksum_verified"] is False'
json_check "pgrust-verify-report-pgrc" "$PGV_JSON" 'd["wal_archive"]["verified"] is True and d["wal_archive"]["pgrc_part_count"] == 2 and d["wal_archive"]["pgrc_part_bytes"] == 896 and d["wal_archive"]["pgrc_part_files"] == ["000000010000000000000001.00802690.pgrc", "000000010000000000000002.00802691.pgrc"] and d["wal_archive"]["rpo_seconds"] == 30 and d["wal_archive"]["rpo_ok"] is True and d["drill"]["performed"] is False and d["drill"]["target_flavor"] == "pgrust" and any(c["name"] == "pgrust-pgrc-parts" and c["status"] == "PASS" for c in d["checks"]) and any(c["name"] == "pgrust-pgrc-parts-expected" and c["status"] == "PASS" for c in d["checks"]) and any(c["name"] == "pg-checksums" and c["status"] == "PASS" for c in d["checks"])'
json_check "pgrust-verify-report-limits" "$PGV_JSON" 'len(d["limitations"]) == 5 and any("production_supported=false" in x for x in d["limitations"]) and any("no AEAD" in x for x in d["limitations"])'
history_check "pgrust-verify-history" "$PGV_HIST" 'd["schema"] == "pgrust-encrypted-pitr-cadence-history-v1" and d["status"] == "PASS" and d["exit_code"] == 0 and d["experimental"] is True and d["production_supported"] is False and d["scope"] == "experimental-pgrust-source-encrypted-pitr-cadence" and d["source_flavor"] == "pgrust" and d["target_flavor"] == "pgrust" and d["gate_acknowledged"] is True and d["pgrust_bin"] == "'"$PGRUST_FAKE_BIN"'" and d["pgrust_sharedir"] == "'"$PGRUST_FAKE_BIN/share"'" and d["wal_pgrc_part_count"] == 2 and d["pgrc_archive_parts"] == 2 and d["pgrc_archive_bytes"] == 896 and d["pgrc_archive_parts_expected"] == 2 and d["pgrc_archive_parts_ok"] is True and d["pg_checksums_verified"] is False and d["drill_performed"] is False'
assert_file_contains "pgrust-verify-md-experimental" "$PGV_MD" "**Experimental / production supported:** true / false"
assert_file_contains "pgrust-verify-md-not-production" "$PGV_MD" "Experimental and **not production PITR evidence**"
assert_file_contains "pgrust-verify-md-pgrc" "$PGV_MD" ".pgrc archive parts / bytes | 2 / 896"
assert_file_contains "pgrust-verify-md-gate" "$PGV_MD" "Gate:"
assert_mode "pgrust-verify-report-mode" "$PGV_JSON" 600
assert_mode "pgrust-verify-md-mode" "$PGV_MD" 600
assert_mode "pgrust-verify-history-mode" "$PGV_HIST" 600
if grep -Eq '^(basebackup_crypt restore|pgrust-postgres |pg_checksums |psql )' "$STUB_ARGV_LOG"; then
    fail "pgrust-verify-only-no-drill-calls" "unexpected drill invocation in pgrust verify-only" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-verify-only-no-drill-calls"
assert_no_secret "pgrust-verify-no-secret-report" "$PGV_JSON"
assert_no_secret "pgrust-verify-no-secret-history" "$PGV_HIST"

# .pgrc expectation/count and structural negatives.
clear_state
PGV_EXPECT_JSON="$PGV_OUT/expect-mismatch.json"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only --expect-pgrc-archive-parts 1 --report-json "$PGV_EXPECT_JSON"
expect_fail_rc_substr "pgrust-expect-pgrc-too-high" 1 "by-reference .pgrc archive part count mismatch: expected=1 found=2"
json_check "pgrust-expect-pgrc-mismatch-report" "$PGV_EXPECT_JSON" 'd["status"] == "FAIL" and d["pgrust"]["pgrc_archive_parts"] == 2 and d["pgrust"]["pgrc_archive_parts_expected"] == 1 and d["pgrust"]["pgrc_archive_parts_ok"] is False and any(c["name"] == "pgrust-pgrc-parts-expected" and c["status"] == "FAIL" for c in d["checks"])'

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --verify-only --expect-pgrc-archive-parts 0
expect_fail_rc_substr "pgrust-expect-pgrc-zero-mismatch" 1 "by-reference .pgrc archive part count mismatch: expected=0 found=2"

clear_state
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" --passphrase-file "$PASS_FILE" --verify-only --expect-pgrc-archive-parts 0
expect_ok "pgrust-expect-pgrc-zero-no-parts-ok"

clear_state
FIX_BAD_PGRC="$TMPROOT/fixtures/bad-pgrc-name"
make_fixture "$FIX_BAD_PGRC" "$TS_BASE" "$TS_WAL"
printf '%s\t000000010000000000000001.0080269Z.pgrc\t000000010000000000000001.0080269Z.pgrc.enc\t%s\t512\t%s\t512\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' \
    "$TS_WAL" "$H64A" "$H64B" "$H64C" >> "$FIX_BAD_PGRC/wal/wal-archive-manifest.tsv"
PGV_BAD_JSON="$PGV_OUT/bad-pgrc.json"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_BAD_PGRC/backup" --label "$LABEL" --wal-archive-dir "$FIX_BAD_PGRC/wal" --passphrase-file "$PASS_FILE" --verify-only --report-json "$PGV_BAD_JSON"
expect_fail_rc_substr "pgrust-malformed-pgrc-name" 1 "malformed pgrust .pgrc archive part name in WAL archive manifest"
json_check "pgrust-malformed-pgrc-report" "$PGV_BAD_JSON" 'd["status"] == "FAIL" and any("malformed pgrust .pgrc" in e for e in d["errors"])'

# Full gated pgrust-source encrypted PITR drill (stub pgrust target + checksums).
clear_state
PGF_OUT="$TMPROOT/out/pgrust-full"
mkdir -p "$PGF_OUT"
PGRUST_FULL_COMMON=(
    --mode pgrust
    --experimental-pgrust-pitr
    --pgrust-bin "$PGRUST_FAKE_BIN"
    --backup-dir "$FIX_PGRUST/backup"
    --label "$LABEL"
    --wal-archive-dir "$FIX_PGRUST/wal"
    --passphrase-file "$PASS_FILE"
    --offsite-dir "$OFFSITE_DIR"
    --wal-offsite-dir "$WAL_OFFSITE_DIR"
    --offsite-immutable
    --expect-pgrc-archive-parts 2
    --target-time "2026-12-28 12:00:00+00"
    --expect-timeline 2
    --table public.marker
    --expect-rows public.marker=2
    --expect-checksum "public.marker=$MARKER_CHECKSUM"
    --verify-sql "SELECT count(*) = 2 FROM public.marker"
    --max-rto-seconds 60
)
PGF_JSON="$PGF_OUT/report.json"
PGF_MD="$PGF_OUT/report.md"
PGF_HIST="$PGF_OUT/history.jsonl"
run_cadence "${PGRUST_FULL_COMMON[@]}" --report-json "$PGF_JSON" --report-markdown "$PGF_MD" --history-file "$PGF_HIST"
expect_ok "pgrust-full-drill-ok"
expect_substr "pgrust-full-drill-output" "PITR_ENCRYPTED_CADENCE_OK status=PASS mode=full flavor=pgrust experimental=true production_supported=false source_flavor=pgrust"
json_check "pgrust-full-report" "$PGF_JSON" 'd["status"] == "PASS" and d["mode"] == "full" and d["experimental"] is True and d["production_supported"] is False and d["source_flavor"] == "pgrust" and d["gate"]["acknowledged"] is True and d["pgrust"]["checksum_verified"] is True and d["pgrust"]["pgrc_archive_parts_ok"] is True and d["wal_archive"]["pgrc_part_count"] == 2 and d["drill"]["requested"] is True and d["drill"]["performed"] is True and d["drill"]["verified"] is True and d["drill"]["target_flavor"] == "pgrust" and d["drill"]["target_mode"] == "time" and d["drill"]["target_time"] == "2026-12-28 12:00:00+00" and d["drill"]["verification_mode"] == "explicit" and d["drill"]["timeline"] == 2 and isinstance(d["drill"]["rto_seconds"], int) and d["drill"]["rto_ok"] is True and d["drill"]["temp_clean"] is True and d["drill"]["error"] is None and d["drill"]["log"] is None'
json_check "pgrust-full-report-checks" "$PGF_JSON" 'all(any(c["name"] == n and c["status"] == "PASS" for c in d["checks"]) for n in ["basebackup-restore","recovery-config","recovery-promote","recovered-identity","pgrust-target","timeline","drill-assertions","pg-checksums","drill-pitr","drill-temp-clean","drill-rto-budget"]) and d["errors"] == []'
history_check "pgrust-full-history" "$PGF_HIST" 'd["status"] == "PASS" and d["experimental"] is True and d["production_supported"] is False and d["source_flavor"] == "pgrust" and d["target_flavor"] == "pgrust" and d["gate_acknowledged"] is True and d["pgrc_archive_parts"] == 2 and d["pgrc_archive_bytes"] == 896 and d["pgrc_archive_parts_ok"] is True and d["pg_checksums_verified"] is True and d["drill_verified"] is True and d["timeline"] == 2 and d["rto_ok"] is True and d["temp_clean"] is True and d["errors"] == 0'
assert_file_contains "pgrust-full-md-experimental" "$PGF_MD" "**Experimental / production supported:** true / false"
assert_file_contains "pgrust-full-md-checksums" "$PGF_MD" "pg_checksums"
if ! grep -Fq "basebackup_crypt restore --backup-dir $FIX_PGRUST/backup --label $LABEL --target " "$STUB_ARGV_LOG" || ! grep -Fq -- "--passphrase-file $PASS_FILE --pg-bin $FAKE_PG_BIN --offsite-dir $OFFSITE_DIR --offsite-immutable" "$STUB_ARGV_LOG"; then
    fail "pgrust-full-restore-args" "expected pgrust restore invocation with offsite immutable args" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-full-restore-args"
if ! grep -Fq "pgrust-postgres -D $TMPROOT/tmp/pgrust-pitr-encrypted" "$STUB_ARGV_LOG" || ! grep -Fq -- "-c io_method=sync -c max_stack_depth=60000" "$STUB_ARGV_LOG"; then
    fail "pgrust-full-pgrust-postgres-invoked" "expected pgrust target postgres invocation" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-full-pgrust-postgres-invoked"
if ! grep -Eq '^pg_checksums -D .*/pgdata --check$' "$STUB_ARGV_LOG"; then
    fail "pgrust-full-checksums-invoked" "expected pgrust pg_checksums --check on stopped target" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-full-checksums-invoked"
if [ -n "$(find "$TMPROOT/tmp" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" ]; then
    fail "pgrust-full-temp-clean" "auto workdir left under TMPDIR" "$(find "$TMPROOT/tmp" -mindepth 1 -maxdepth 1 -print)"
fi
pass "pgrust-full-temp-clean"
assert_no_stub_server "pgrust-full-server-stopped"
assert_mode "pgrust-full-report-mode" "$PGF_JSON" 600
assert_mode "pgrust-full-md-mode" "$PGF_MD" 600
assert_mode "pgrust-full-history-mode" "$PGF_HIST" 600
assert_no_secret "pgrust-full-no-secret-report" "$PGF_JSON"
assert_no_secret "pgrust-full-no-secret-history" "$PGF_HIST"

# Gated experimental pgrust-source mode must likewise tolerate inherited
# source TLS/libpq env without leaking PGPASSWORD/PGPASSFILE into the
# disposable pgrust target process or output artifacts.
clear_state
OUTF_PG_ENV="$TMPROOT/out/full-pgrust-inherited-tls-env"
mkdir -p "$OUTF_PG_ENV"
run_cadence_env PGHOST=localhost PGPORT=1 PGUSER=sourceuser PGPASSWORD="$INHERITED_SECRET" \
    PGPASSFILE="$TMPROOT/source.pgpass" PGSSLMODE=verify-full PGSSLROOTCERT="$TMPROOT/ca.crt" -- \
    "${PGRUST_FULL_COMMON[@]}" --report-json "$OUTF_PG_ENV/report.json" \
    --report-markdown "$OUTF_PG_ENV/report.md" --history-file "$OUTF_PG_ENV/history.jsonl"
expect_ok "pgrust-full-inherited-tls-env-ok"
json_check "pgrust-full-inherited-tls-env-report" "$OUTF_PG_ENV/report.json" 'd["status"] == "PASS" and d["experimental"] is True and d["production_supported"] is False and d["source_flavor"] == "pgrust" and d["drill"]["performed"] is True and d["drill"]["verified"] is True and d["pgrust"]["checksum_verified"] is True'
if grep -Fq "postgres-env-secret-leak" "$STUB_ARGV_LOG"; then
    fail "pgrust-full-inherited-tls-env-cleared" "pgrust target postgres inherited PGPASSWORD/PGPASSFILE" "$(cat "$STUB_ARGV_LOG")"
fi
pass "pgrust-full-inherited-tls-env-postgres-env-cleared"
if grep -Fq -- "$INHERITED_SECRET" "$STUB_ARGV_LOG" "$ALL_LOG" "$OUTF_PG_ENV/report.json" "$OUTF_PG_ENV/history.jsonl"; then
    fail "pgrust-full-inherited-tls-env-secret" "inherited source password leaked into pgrust output/logs"
fi
pass "pgrust-full-inherited-tls-env-no-secret"

# Pgrust LSN target + generic verification mode.
clear_state
PGF_LSN_JSON="$PGF_OUT/lsn-generic.json"
run_cadence --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" --backup-dir "$FIX_PGRUST/backup" --label "$LABEL" --wal-archive-dir "$FIX_PGRUST/wal" --passphrase-file "$PASS_FILE" --target-lsn "0/1000000" --report-json "$PGF_LSN_JSON"
expect_ok "pgrust-lsn-generic-ok"
json_check "pgrust-lsn-generic-report" "$PGF_LSN_JSON" 'd["status"] == "PASS" and d["drill"]["target_mode"] == "lsn" and d["drill"]["target_lsn"] == "0/1000000" and d["drill"]["target_time"] is None and d["drill"]["verification_mode"] == "generic" and d["drill"]["verified"] is True and d["pgrust"]["checksum_verified"] is True'
assert_no_stub_server "pgrust-lsn-server-stopped"

# Pgrust full-drill negatives: checksum failure and assertion/row mismatch.
clear_state
PGF_CRC_JSON="$PGF_OUT/checksum-fail.json"
PGF_CRC_HIST="$PGF_OUT/checksum-fail-history.jsonl"
run_cadence_env STUB_PG_CHECKSUMS_FAIL=1 -- "${PGRUST_FULL_COMMON[@]}" --report-json "$PGF_CRC_JSON" --history-file "$PGF_CRC_HIST"
expect_fail_rc_substr "pgrust-checksum-fail" 1 "pg_checksums --check failed"
json_check "pgrust-checksum-fail-report" "$PGF_CRC_JSON" 'd["status"] == "FAIL" and d["exit_code"] == 1 and d["experimental"] is True and d["production_supported"] is False and d["pgrust"]["checksum_verified"] is False and d["drill"]["performed"] is True and d["drill"]["verified"] is False and d["drill"]["temp_clean"] is True and any(c["name"] == "pg-checksums" and c["status"] == "FAIL" for c in d["checks"]) and "pg_checksums --check failed" in (d["drill"]["error"] or "")'
history_check "pgrust-checksum-fail-history" "$PGF_CRC_HIST" 'd["status"] == "FAIL" and d["experimental"] is True and d["production_supported"] is False and d["pg_checksums_verified"] is False and d["drill_verified"] is False and d["temp_clean"] is True and d["errors"] >= 1'
assert_no_stub_server "pgrust-checksum-fail-server-stopped"

clear_state
PGF_ROWS_JSON="$PGF_OUT/rows-mismatch.json"
run_cadence_env STUB_ROWS=1 -- "${PGRUST_FULL_COMMON[@]}" --report-json "$PGF_ROWS_JSON"
expect_fail_rc_substr "pgrust-row-mismatch-fail" 1 "row count mismatch for table 'public.marker': expected 2, recovered 1"
json_check "pgrust-row-mismatch-report" "$PGF_ROWS_JSON" 'd["status"] == "FAIL" and d["drill"]["verified"] is False and d["drill"]["temp_clean"] is True and any(c["name"] == "drill-assertions" and c["status"] == "FAIL" for c in d["checks"])'
assert_no_stub_server "pgrust-row-mismatch-server-stopped"

# --- W230 independent MAC key manifests / reports / negatives --------------

PITR_MAC_SECRET="W230-pitr-independent-mac-key-do-not-leak-0123456789abcdef"
PITR_MAC_WRONG="W230-pitr-wrong-mac-key-do-not-leak-fedcba9876543210abcdef"
PITR_MAC_KEY="$TMPROOT/secrets/pitr-mac.key"
PITR_MAC_WRONG_KEY="$TMPROOT/secrets/pitr-mac-wrong.key"
PITR_MAC_BADPERM="$TMPROOT/secrets/pitr-mac-badperm.key"
umask 077
printf '%s' "$PITR_MAC_SECRET" > "$PITR_MAC_KEY"
printf '%s' "$PITR_MAC_WRONG" > "$PITR_MAC_WRONG_KEY"
chmod 600 "$PITR_MAC_KEY" "$PITR_MAC_WRONG_KEY"
printf '%s' "$PITR_MAC_SECRET" > "$PITR_MAC_BADPERM"
chmod 644 "$PITR_MAC_BADPERM"
umask 022
PITR_MAC_KMS_CMD="$TMPROOT/secrets/pitr-mac-unwrap.sh"
PITR_MAC_KMS_LOG="$TMPROOT/state/pitr-mac-kms.log"
: > "$PITR_MAC_KMS_LOG"
cat > "$PITR_MAC_KMS_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'pitr-mac-unwrap key_id=%s argv=%s\\n' "\${MAC_KEY_ID:-}" "\$*" >> "$PITR_MAC_KMS_LOG"
cat >/dev/null || true
printf '%s' "$PITR_MAC_SECRET"
EOF
chmod 700 "$PITR_MAC_KMS_CMD"

make_fixture_v3() {
    local root=$1 bts=$2 wts=$3 macid=$4
    rm -rf "$root"
    mkdir -p "$root/backup/$LABEL" "$root/wal"
    {
        printf '# format=pgrust-basebackup-manifest-v3\n'
        printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
        printf '%s\t%s\tbasebackup.tar.enc\t%s\t1234\t%s\t%s\t1234\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\tindependent\t%s\n' \
            "$bts" "$LABEL" "$H64A" "$H64B" "$H64C" "$H64C" "$macid"
    } > "$root/backup/$LABEL/basebackup-manifest.tsv"
    printf 'ciphertext-placeholder\n' > "$root/backup/$LABEL/basebackup.tar.enc"
    {
        printf '# format=pgrust-wal-archive-manifest-v3\n'
        printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
        printf '%s\t000000010000000000000001\t000000010000000000000001.enc\t%s\t1024\t%s\t1024\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\tindependent\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C" "$macid"
        printf '%s\t000000010000000000000002\t000000010000000000000002.enc\t%s\t1024\t%s\t1024\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\tindependent\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C" "$macid"
        printf '%s\t000000010000000000000001.00000028.backup\t000000010000000000000001.00000028.backup.enc\t%s\t256\t%s\t256\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\tindependent\t%s\n' \
            "$wts" "$H64A" "$H64B" "$H64C" "$macid"
    } > "$root/wal/wal-archive-manifest.tsv"
    printf 'wal-ciphertext-placeholder\n' > "$root/wal/000000010000000000000001.enc"
}

FIX_V3="$TMPROOT/fixtures/v3"
make_fixture_v3 "$FIX_V3" "$TS_BASE" "$TS_WAL" "pitr-mac-1"
V3_BACKUP="$FIX_V3/backup"
V3_WAL="$FIX_V3/wal"
V3_OFF="$TMPROOT/offsite-base-v3"
V3_OFF_WAL="$TMPROOT/offsite-wal-v3"
mkdir -p "$V3_OFF/$LABEL" "$V3_OFF_WAL"
cp "$V3_BACKUP/$LABEL/basebackup-manifest.tsv" "$V3_OFF/$LABEL/basebackup-manifest.tsv"
cp "$V3_BACKUP/$LABEL/basebackup.tar.enc" "$V3_OFF/$LABEL/basebackup.tar.enc"
cp "$V3_WAL/wal-archive-manifest.tsv" "$V3_OFF_WAL/wal-archive-manifest.tsv"
cp "$V3_WAL/000000010000000000000001.enc" "$V3_OFF_WAL/000000010000000000000001.enc"

V3_OUT="$TMPROOT/out/v3"
mkdir -p "$V3_OUT"
V3_HIST="$V3_OUT/history.jsonl"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$V3_OFF" --wal-offsite-dir "$V3_OFF_WAL" \
    --mac-key-file "$PITR_MAC_KEY" --mac-key-id pitr-mac-1 \
    --table public.marker --expect-rows public.marker=2 --verify-only \
    --report-json "$V3_OUT/report.json" --report-markdown "$V3_OUT/report.md" \
    --history-file "$V3_HIST"
expect_ok "w230-pitr-v3-verify-only-with-independent-mac"
json_check "w230-pitr-v3-report-encryption" "$V3_OUT/report.json" \
    'd["status"]=="PASS" and d["encryption"]["mac_alg"]=="hmac-sha256" and d["encryption"]["mac_key_source"]=="independent" and d["encryption"]["mac_key_id"]=="pitr-mac-1" and d["encryption"]["authenticated"] is True and any(c["name"]=="mac-key-auth" and c["status"]=="PASS" for c in d["checks"])'
history_check "w230-pitr-v3-history-mac" "$V3_HIST" \
    'd["schema"]=="pgrust-encrypted-pitr-cadence-history-v1" and d["mac_alg"]=="hmac-sha256" and d["mac_key_source"]=="independent" and d["mac_key_id"]=="pitr-mac-1" and d["authenticated"] is True'
assert_file_contains "w230-pitr-v3-markdown-mac" "$V3_OUT/report.md" "mac_key_source=independent mac_key_id=pitr-mac-1"
assert_no_secret "w230-pitr-v3-no-secret" "$ALL_LOG" "$V3_OUT/report.json" "$V3_OUT/report.md" "$V3_HIST"
if grep -a -R -Fq -- "$PITR_MAC_SECRET" "$ALL_LOG" "$V3_OUT" "$V3_BACKUP" "$V3_WAL" "$V3_OFF" "$V3_OFF_WAL" 2>/dev/null; then
    fail "w230-pitr-v3-no-secret" "PITR MAC key leaked"
fi
pass "w230-pitr-v3-mac-no-leak"

# KMS/HSM MAC-key unwrap hook verify-only.
V3_KMS_OUT="$TMPROOT/out/v3-kms"
mkdir -p "$V3_KMS_OUT"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --mac-kms-unwrap-command "$PITR_MAC_KMS_CMD" \
    --mac-key-id pitr-mac-1 --verify-only --report-json "$V3_KMS_OUT/report.json"
expect_ok "w230-pitr-v3-kms-mac-hook"
json_check "w230-pitr-v3-kms-report" "$V3_KMS_OUT/report.json" \
    'd["status"]=="PASS" and d["encryption"]["mac_kms_hook"] is True and d["encryption"]["mac_key_id"]=="pitr-mac-1"'
assert_file_contains "w230-pitr-v3-kms-hook-id" "$STUB_ARGV_LOG" "--mac-kms-unwrap-command"
assert_file_contains "w230-pitr-v3-kms-hook-key-id" "$STUB_ARGV_LOG" "pitr-mac-1"

# W241: PITR_ENCRYPTED_MAC_* env propagation for verify-only and full drill.
clear_state
V3_ENV_OUT="$TMPROOT/out/v3-env"
mkdir -p "$V3_ENV_OUT"
run_cadence_env PITR_ENCRYPTED_MAC_KEY_FILE="$PITR_MAC_KEY" PITR_ENCRYPTED_MAC_KEY_ID=pitr-mac-1 -- \
    --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --verify-only \
    --report-json "$V3_ENV_OUT/report.json" --history-file "$V3_ENV_OUT/history.jsonl"
expect_ok "w241-pitr-v3-env-mac-verify-only"
json_check "w241-pitr-v3-env-report" "$V3_ENV_OUT/report.json" \
    'd["status"]=="PASS" and d["encryption"]["mac_alg"]=="hmac-sha256" and d["encryption"]["mac_key_source"]=="independent" and d["encryption"]["mac_key_id"]=="pitr-mac-1" and d["encryption"]["authenticated"] is True and d["encryption"]["mac_kms_hook"] is False and any(c["name"]=="mac-key-auth" and c["status"]=="PASS" for c in d["checks"])'
history_check "w241-pitr-v3-env-history" "$V3_ENV_OUT/history.jsonl" \
    'd["status"]=="PASS" and d["mac_key_source"]=="independent" and d["mac_key_id"]=="pitr-mac-1" and d["authenticated"] is True'
assert_file_contains "w241-pitr-v3-env-base-verify-args" "$STUB_ARGV_LOG" \
    "basebackup_crypt verify --backup-dir $V3_BACKUP --label $LABEL --passphrase-file $PASS_FILE --mac-key-file $PITR_MAC_KEY --mac-key-id pitr-mac-1"
assert_file_contains "w241-pitr-v3-env-wal-verify-args" "$STUB_ARGV_LOG" \
    "wal_archive_crypt verify --archive-dir $V3_WAL --passphrase-file $PASS_FILE --mac-key-file $PITR_MAC_KEY --mac-key-id pitr-mac-1"
assert_mode "w241-pitr-v3-env-report-mode" "$V3_ENV_OUT/report.json" 600
assert_mode "w241-pitr-v3-env-history-mode" "$V3_ENV_OUT/history.jsonl" 600
assert_no_secret "w241-pitr-v3-env-no-secret" "$ALL_LOG" "$V3_ENV_OUT"

# Full gated pgrust drill with env independent MAC through restore + fetch.
clear_state
V3_FULL_OUT="$TMPROOT/out/v3-env-full"
mkdir -p "$V3_FULL_OUT"
run_cadence_env PITR_ENCRYPTED_MAC_KEY_FILE="$PITR_MAC_KEY" PITR_ENCRYPTED_MAC_KEY_ID=pitr-mac-1 -- \
    --mode pgrust --experimental-pgrust-pitr --pgrust-bin "$PGRUST_FAKE_BIN" \
    --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" \
    --target-time "2026-12-28 12:00:00+00" --expect-timeline 2 \
    --table public.marker --expect-rows public.marker=2 \
    --expect-checksum "public.marker=$MARKER_CHECKSUM" \
    --report-json "$V3_FULL_OUT/report.json" --history-file "$V3_FULL_OUT/history.jsonl" \
    --work-dir "$V3_FULL_OUT/work"
expect_ok "w241-pitr-v3-env-mac-full-drill"
json_check "w241-pitr-v3-env-full-report" "$V3_FULL_OUT/report.json" \
    'd["status"]=="PASS" and d["experimental"] is True and d["production_supported"] is False and d["source_flavor"]=="pgrust" and d["encryption"]["mac_key_source"]=="independent" and d["encryption"]["mac_key_id"]=="pitr-mac-1" and d["encryption"]["authenticated"] is True and d["encryption"]["mac_kms_hook"] is False and d["drill"]["performed"] is True and d["drill"]["verified"] is True and d["pgrust"]["checksum_verified"] is True and any(c["name"]=="mac-key-auth" and c["status"]=="PASS" for c in d["checks"])'
history_check "w241-pitr-v3-env-full-history" "$V3_FULL_OUT/history.jsonl" \
    'd["status"]=="PASS" and d["experimental"] is True and d["production_supported"] is False and d["source_flavor"]=="pgrust" and d["target_flavor"]=="pgrust" and d["mac_key_source"]=="independent" and d["mac_key_id"]=="pitr-mac-1" and d["authenticated"] is True and d["drill_verified"] is True and d["pg_checksums_verified"] is True'
assert_file_contains "w241-pitr-v3-env-full-restore-args" "$STUB_ARGV_LOG" "--mac-key-file $PITR_MAC_KEY --mac-key-id pitr-mac-1"
assert_file_contains "w241-pitr-v3-env-full-fetch-script" "$V3_FULL_OUT/work/restore_wal.sh" \
    "--mac-key-file '$PITR_MAC_KEY'"
assert_file_contains "w241-pitr-v3-env-full-fetch-script-id" "$V3_FULL_OUT/work/restore_wal.sh" \
    "--mac-key-id 'pitr-mac-1'"
assert_file_contains "w241-pitr-v3-env-full-fetch-script-no-secret" "$V3_FULL_OUT/work/restore_wal.sh" \
    "--passphrase-file '$PASS_FILE'"
if grep -a -R -Fq -- "$PITR_MAC_SECRET" "$ALL_LOG" "$V3_FULL_OUT" 2>/dev/null; then
    fail "w241-pitr-v3-env-full-no-secret" "PITR MAC key leaked in full-drill outputs"
fi
pass "w241-pitr-v3-env-full-no-secret"

# Missing/wrong/mismatched key source/id and tampered manifest metadata fail.
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --verify-only
expect_fail_rc_substr "w230-pitr-v3-missing-mac-key" 1 "require an independent MAC key"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$PITR_MAC_WRONG_KEY" --verify-only
expect_fail_rc_substr "w230-pitr-v3-wrong-mac-key" 1 "MAC key id mismatch"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$PITR_MAC_KEY" \
    --mac-key-id wrong-id --verify-only
expect_fail_rc_substr "w230-pitr-v3-wrong-key-id" 1 "MAC key id mismatch"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$PITR_MAC_KEY" --verify-only
expect_fail_rc_substr "w230-pitr-v3-default-id-mismatch" 1 "MAC key id mismatch"
run_cadence --backup-dir "$BACKUP_DIR" --label "$LABEL" --wal-archive-dir "$WAL_DIR" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$PITR_MAC_KEY" --verify-only
expect_fail_rc_substr "w230-pitr-v2-derived-with-independent-key" 1 "refusing key-source mismatch"
run_cadence --backup-dir "$V3_BACKUP" --label "$LABEL" --wal-archive-dir "$V3_WAL" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$PITR_MAC_BADPERM" --verify-only
expect_fail_rc_substr "w230-pitr-v3-badperm-key" 1 "permissions are 644"

# Inconsistent basebackup vs WAL source fails closed.
FIX_V3_MIX="$TMPROOT/fixtures/v3-mixed"
make_fixture_v3 "$FIX_V3_MIX" "$TS_BASE" "$TS_WAL" "pitr-mac-1"
sed 's/\tindependent\tpitr-mac-1$/\tderived\tnone/' "$FIX_V3_MIX/wal/wal-archive-manifest.tsv" \
    > "$FIX_V3_MIX/wal/wal-archive-manifest.tsv.tmp"
mv "$FIX_V3_MIX/wal/wal-archive-manifest.tsv.tmp" "$FIX_V3_MIX/wal/wal-archive-manifest.tsv"
run_cadence --backup-dir "$FIX_V3_MIX/backup" --label "$LABEL" \
    --wal-archive-dir "$FIX_V3_MIX/wal" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$PITR_MAC_KEY" --mac-key-id pitr-mac-1 --verify-only
expect_fail_rc_substr "w230-pitr-v3-mixed-key-source" 1 "do not match"

# --- Static deploy unit / env markers --------------------------------------

SERVICE="$REPO_ROOT/deploy/backup/pgrust-pitr-encrypted-verify.service"
TIMER="$REPO_ROOT/deploy/backup/pgrust-pitr-encrypted-verify.timer"
ENVFILE="$REPO_ROOT/deploy/backup/pgrust-backup.env.example"
assert_file_exists "deploy-service-exists" "$SERVICE"
assert_file_exists "deploy-timer-exists" "$TIMER"
assert_file_exists "deploy-env-exists" "$ENVFILE"
for needle in \
    "User=postgres" \
    "Group=postgres" \
    "EnvironmentFile=-/etc/pgrust/backup.env" \
    "StateDirectory=pgrust-backup" \
    "UMask=0077" \
    "ExecStart=/opt/pgrust/scripts/ops/pitr_encrypted_cadence.sh" \
    "PITR_ENCRYPTED_ARGS" \
    "ProtectSystem=strict" \
    "ProtectHome=true" \
    "PrivateTmp=true" \
    "NoNewPrivileges=true" \
    "CapabilityBoundingSet=" \
    "ReadWritePaths=/var/lib/pgrust-backup" \
    "PITR_ENCRYPTED_PASSPHRASE_FILE=/etc/pgrust-backup/pitr-encrypted-passphrase"
do
    assert_file_contains "service-$needle" "$SERVICE" "$needle"
done
for needle in \
    "[Timer]" \
    "OnCalendar=" \
    "Persistent=true" \
    "Unit=pgrust-pitr-encrypted-verify.service" \
    "WantedBy=timers.target"
do
    assert_file_contains "timer-$needle" "$TIMER" "$needle"
done
for needle in \
    "PITR_ENCRYPTED_BACKUP_DIR=" \
    "PITR_ENCRYPTED_BACKUP_LABEL=" \
    "PITR_ENCRYPTED_WAL_ARCHIVE_DIR=" \
    "PITR_ENCRYPTED_WAL_MANIFEST_DIR=" \
    "PITR_ENCRYPTED_PASSPHRASE_FILE=" \
    "PITR_ENCRYPTED_MAC_KEY_FILE=" \
    "PITR_ENCRYPTED_MAC_KEY_ID=" \
    "PITR_ENCRYPTED_OFFSITE_DIR=" \
    "PITR_ENCRYPTED_WAL_OFFSITE_DIR=" \
    "PITR_ENCRYPTED_OFFSITE_IMMUTABLE=" \
    "PITR_ENCRYPTED_MAX_AGE_SECONDS=" \
    "PITR_ENCRYPTED_MAX_RPO_SECONDS=" \
    "PITR_ENCRYPTED_MAX_RTO_SECONDS=" \
    "PITR_ENCRYPTED_PORT=" \
    "PITR_ENCRYPTED_TIMEOUT=" \
    "PITR_ENCRYPTED_ARGS=" \
    "PITR_ENCRYPTED_PGRUST_BIN=" \
    "PITR_ENCRYPTED_PGRUST_SHAREDIR="
do
    assert_file_contains "env-$needle" "$ENVFILE" "$needle"
done
for needle in \
    "--mode pgrust" \
    "--experimental-pgrust-pitr" \
    "--pgrust-bin DIR" \
    "production_supported=false"
do
    assert_file_contains "service-pgrust-$needle" "$SERVICE" "$needle"
done
for needle in \
    "--mode pgrust" \
    "--experimental-pgrust-pitr" \
    "production_supported=false"
do
    assert_file_contains "timer-pgrust-$needle" "$TIMER" "$needle"
done
for needle in \
    "--mode pgrust" \
    "--experimental-pgrust-pitr" \
    "PITR_ENCRYPTED_PGRUST_BIN=" \
    "production_supported=false"
do
    assert_file_contains "env-pgrust-$needle" "$ENVFILE" "$needle"
done
if grep -Fq -- "$SECRET" "$SERVICE" "$TIMER" "$ENVFILE" "$CADENCE"; then
    fail "static-no-secret" "secret literal found in deploy/script files"
fi
pass "static-no-secret"
if grep -Eq '^(ExecStartPre|ExecStartPost)=.*passphrase' "$SERVICE"; then
    fail "static-no-passphrase-exec" "unexpected passphrase in ExecStart*"
fi
pass "static-no-passphrase-exec"

# Final secret sweep over everything except the secrets directory.
if find "$TMPROOT" -path "$TMPROOT/secrets" -prune -o -type f -print0 | xargs -0 grep -Fq -- "$SECRET" 2>/dev/null; then
    # xargs grep prints file names on failure; rerun for diagnostics.
    find "$TMPROOT" -path "$TMPROOT/secrets" -prune -o -type f -print0 | xargs -0 grep -Fl -- "$SECRET" 2>/dev/null >&2 || true
    fail "final-secret-sweep" "secret found outside secrets directory"
fi
pass "final-secret-sweep"

printf 'SUMMARY: passed=%s failed=%s total=%s\n' "$PASS_COUNT" "$FAIL_COUNT" "$((PASS_COUNT + FAIL_COUNT))"
exit 0
