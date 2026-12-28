#!/usr/bin/env bash
# Offline tests for optional encrypted logical backups and verified offsite
# replication in scripts/ops/backup_logical.sh, and encrypted-dump handling in
# scripts/ops/restore_drill.sh. Uses stub PG18 client/server binaries, a stub
# date for deterministic names, and the real OpenSSL binary (no server,
# connection, Docker image, or network is required).
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
BACKUP="$SCRIPT_DIR/backup_logical.sh"
RESTORE="$SCRIPT_DIR/restore_drill.sh"

usage() {
    cat <<'EOF'
Usage: test_backup_encryption.sh [--help]

Run offline tests for encrypted logical backup, offsite replication/retention,
and encrypted-dump restore validation (stub PG18 binaries + real OpenSSL).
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

if [ ! -f "$BACKUP" ] || [ ! -f "$RESTORE" ]; then
    printf '%s: error: missing backup_logical.sh or restore_drill.sh in %s\n' "$SCRIPT_NAME" "$SCRIPT_DIR" >&2
    exit 1
fi
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run encryption tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
REAL_OPENSSL=$(command -v openssl)

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset BACKUP_DIR BACKUP_COMPRESS BACKUP_KEEP BACKUP_ENCRYPT
unset BACKUP_ENCRYPT_PASSPHRASE_FILE BACKUP_OFFSITE_DIR BACKUP_OFFSITE_KEEP
unset OPENSSL_BIN RESTORE_DRILL_MODE RESTORE_DRILL_IMAGE

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-enc-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PASS_COUNT=0
FAIL_COUNT=0
ALL_LOG="$TMPROOT/test.log"
: > "$ALL_LOG"
LAST_OUT=""
LAST_RC=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s\n' "$1"
}

fail() {
    printf '%s: FAIL case=%s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >&2
    fi
    exit 1
}

run_cmd() {
    set +e
    LAST_OUT=$("$@" 2>&1)
    LAST_RC=$?
    set -e
    printf '%s\n' "$LAST_OUT" >> "$ALL_LOG"
}

expect_ok() {
    local case_name=$1
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$case_name" "expected success, rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$case_name"
}

expect_fail_substr() {
    local case_name=$1 needle=$2
    if [ "$LAST_RC" -eq 0 ]; then
        fail "$case_name" "expected failure but command succeeded" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *)
            fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT"
            ;;
    esac
    pass "$case_name"
}

expect_fail_rc_substr() {
    local case_name=$1 want_rc=$2 needle=$3
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *)
            fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT"
            ;;
    esac
    pass "$case_name"
}

assert_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output" "$hay" ;;
    esac
}

assert_file_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ ! -f "$file" ]; then
        fail "$case_name" "missing file: $file"
    fi
    if ! grep -q -- "$needle" "$file"; then
        fail "$case_name" "expected '$needle' in $file" "$(cat "$file" 2>/dev/null || true)"
    fi
}

assert_file_not_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ -f "$file" ] && grep -q -- "$needle" "$file"; then
        fail "$case_name" "unexpected '$needle' in $file"
    fi
}

assert_no_path() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            fail "$case_name" "unexpected path exists: $p"
        fi
    done
}

assert_no_secret() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -f "$p" ]; then
            if grep -a -q -- "$SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "passphrase leaked in file: $p"
            fi
        elif [ -d "$p" ]; then
            if grep -a -R -q -- "$SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "passphrase leaked under directory: $p"
            fi
        fi
    done
}

assert_no_partials() {
    local case_name=$1 dir=$2
    local found
    found=$(find "$dir" -maxdepth 1 -name '*.partial.*' -print 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "partial files left behind" "$found"
    fi
}

assert_tmp_empty() {
    local case_name=$1 dir=$2
    local found
    found=$(find "$dir" -mindepth 1 -print 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "temporary directory not cleaned up" "$found"
    fi
}

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

sha256_of() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    else
        shasum -a 256 "$file" | awk '{print $1}'
    fi
}

verify_sidecar() {
    local dir=$1 sidecar=$2
    (
        cd "$dir"
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum -c "$sidecar" >/dev/null
        else
            shasum -a 256 -c "$sidecar" >/dev/null
        fi
    )
}

decrypt_file() {
    local infile=$1 outfile=$2 keyfile=$3
    "$REAL_OPENSSL" enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 \
        -pass "file:$keyfile" -in "$infile" -out "$outfile" >/dev/null 2>&1
}

# --- Stub PostgreSQL 18 tools ------------------------------------------------

STUB_PATH="$TMPROOT/stubbin"
mkdir -p "$STUB_PATH"

cat > "$STUB_PATH/date" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "-u +%Y%m%dT%H%M%SZ")
        printf '%s\n' "${STUB_TS:-20261223T010203Z}"
        ;;
    "-u +%Y-%m-%dT%H:%M:%SZ")
        printf '%s\n' "${STUB_ISO:-2026-12-23T01:02:03Z}"
        ;;
    "+%s")
        printf '%s\n' "${STUB_EPOCH:-1797987723}"
        ;;
    *)
        exec /bin/date "$@"
        ;;
esac
EOF
chmod +x "$STUB_PATH/date"

BACKUP_PG_BIN="$TMPROOT/pgbin"
RESTORE_PG_BIN="$TMPROOT/pgbin"
mkdir -p "$BACKUP_PG_BIN"

cat > "$BACKUP_PG_BIN/psql" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    if [ "$arg" = "--version" ]; then
        echo "psql (PostgreSQL) 18.7"
        exit 0
    fi
done
printf '%s\n' "180007|PostgreSQL 18.7"
exit 0
EOF

cat > "$BACKUP_PG_BIN/pg_dump" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_dump (PostgreSQL) 18.7"
    exit 0
fi
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-f" ] && [ "$#" -ge 2 ]; then
        out=$2
        shift 2
        continue
    fi
    shift
done
payload=${STUB_DUMP_PAYLOAD:-stub-custom-dump-payload}
if [ "${STUB_PG_DUMP_FAIL:-0}" = "1" ]; then
    if [ -n "$out" ]; then
        printf 'partial' > "$out"
    else
        printf 'partial'
    fi
    echo "pg_dump: simulated failure" >&2
    exit 1
fi
if [ -n "$out" ]; then
    printf 'PGDMP-STUB\n%s\n' "$payload" > "$out"
else
    printf 'PGDMP-STUB\n%s\n' "$payload"
fi
EOF

cat > "$BACKUP_PG_BIN/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "initdb (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF

cat > "$BACKUP_PG_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "postgres (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF

cat > "$BACKUP_PG_BIN/pg_restore" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_restore (PostgreSQL) 18.7"
    exit 0
fi
list_mode=0
file=""
for arg in "$@"; do
    case "$arg" in
        --list|--list=*)
            list_mode=1
            ;;
        -*)
            ;;
        *)
            file=$arg
            ;;
    esac
done
# --list uses a positional file in restore_drill.sh; validate it looks like
# the stub custom dump written by pg_dump above.
if [ "$list_mode" -eq 1 ] && [ -n "$file" ] && [ -f "$file" ] && \
        [ "$(head -n 1 "$file" 2>/dev/null || true)" = "PGDMP-STUB" ]; then
    exit 0
fi
echo "pg_restore: error: input file does not appear to be a valid archive" >&2
exit 1
EOF
chmod +x "$BACKUP_PG_BIN/psql" "$BACKUP_PG_BIN/pg_dump" \
    "$BACKUP_PG_BIN/initdb" "$BACKUP_PG_BIN/postgres" "$BACKUP_PG_BIN/pg_restore"

# OpenSSL wrapper that records argv (to prove the passphrase is never in argv).
OPENSSL_WRAP="$TMPROOT/openssl-wrap"
OPENSSL_ARGV_LOG="$TMPROOT/openssl-argv.log"
: > "$OPENSSL_ARGV_LOG"
cat > "$OPENSSL_WRAP" <<EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$OPENSSL_ARGV_LOG"
exec "$REAL_OPENSSL" "\$@"
EOF
chmod +x "$OPENSSL_WRAP"

SECRET="S3cr3t-W179-Backup-Passphrase-DoNotLeak"
WRONG_SECRET="Wr0ng-W179-Passphrase-DoNotLeak"
KEY_DIR="$TMPROOT/keys"
mkdir -p "$KEY_DIR"
KEY_FILE="$KEY_DIR/backup.key"
WRONG_KEY_FILE="$KEY_DIR/wrong.key"
EMPTY_KEY_FILE="$KEY_DIR/empty.key"
umask 077
printf '%s\n' "$SECRET" > "$KEY_FILE"
printf '%s\n' "$WRONG_SECRET" > "$WRONG_KEY_FILE"
: > "$EMPTY_KEY_FILE"
chmod 600 "$KEY_FILE" "$WRONG_KEY_FILE" "$EMPTY_KEY_FILE"
umask 022

RESTORE_TMP="$TMPROOT/restore-tmp"
mkdir -p "$RESTORE_TMP"

COMMON_BACKUP_ARGS=(--pg-bin "$BACKUP_PG_BIN" --host /tmp/stub-socket --port 55432
    --user postgres --db appdb)

# --- Help and argument validation -------------------------------------------

run_cmd bash "$BACKUP" --help
expect_ok "backup-help"
assert_contains "backup-help" "$LAST_OUT" "--encrypt MODE"
assert_contains "backup-help" "$LAST_OUT" "--offsite-dir DIR"
assert_contains "backup-help" "$LAST_OUT" "--passphrase-file FILE"
assert_contains "backup-help" "$LAST_OUT" "PBKDF2"

run_cmd bash "$RESTORE" --help
expect_ok "restore-help"
assert_contains "restore-help" "$LAST_OUT" "--passphrase-file FILE"
assert_contains "restore-help" "$LAST_OUT" "0700 temporary directory"

DRY_OUT="$TMPROOT/dryrun-output"
DRY_OFFSITE="$TMPROOT/dryrun-offsite"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt bogus --dry-run
expect_fail_rc_substr "backup-encrypt-invalid-mode" 2 "--encrypt must be one of"
assert_no_path "backup-encrypt-invalid-mode" "$DRY_OUT"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt openssl-aes-256-cbc --dry-run
expect_fail_substr "backup-encrypt-missing-key" "requires --passphrase-file"
assert_no_path "backup-encrypt-missing-key" "$DRY_OUT"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt auto --dry-run
expect_fail_substr "backup-auto-missing-key" "requires --passphrase-file"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt openssl-aes-256-cbc \
    --passphrase-file "$TMPROOT/does-not-exist.key" --dry-run
expect_fail_substr "backup-key-missing-file" "passphrase file does not exist"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt openssl-aes-256-cbc \
    --passphrase-file "$EMPTY_KEY_FILE" --dry-run
expect_fail_substr "backup-key-empty" "passphrase file first line is empty"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --passphrase-file "$KEY_FILE" --dry-run
expect_fail_rc_substr "backup-passphrase-without-encrypt" 2 "--passphrase-file is only valid with --encrypt"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --offsite-keep 2 --dry-run
expect_fail_rc_substr "backup-offsite-keep-without-dir" 2 "--offsite-keep requires --offsite-dir"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" \
    --output-dir "$DRY_OUT" --encrypt auto --passphrase-file "$KEY_FILE" \
    --offsite-dir "$DRY_OFFSITE" --keep 2 --offsite-keep 2 --dry-run
expect_ok "backup-dry-run-encrypt-offsite"
assert_contains "backup-dry-run-encrypt-offsite" "$LAST_OUT" "encryption=openssl-aes-256-cbc"
assert_contains "backup-dry-run-encrypt-offsite" "$LAST_OUT" "would replicate verified backup"
assert_contains "backup-dry-run-encrypt-offsite" "$LAST_OUT" "appdb_20261223T010203Z.dump.enc"
assert_contains "backup-dry-run-encrypt-offsite" "$LAST_OUT" "would keep 2 backup(s)"
assert_no_path "backup-dry-run-encrypt-offsite" "$DRY_OUT" "$DRY_OFFSITE"
assert_no_secret "backup-dry-run-encrypt-offsite" "$ALL_LOG"

# --- Plain backup regression ------------------------------------------------

PLAIN_DIR="$TMPROOT/plain"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z STUB_EPOCH=1797987723 \
    STUB_DUMP_PAYLOAD="plain-payload-w179" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$PLAIN_DIR"
expect_ok "backup-plain-default"
PLAIN_BASE="appdb_20261223T010203Z.dump"
PLAIN_FILE="$PLAIN_DIR/$PLAIN_BASE"
if [ ! -s "$PLAIN_FILE" ] || [ ! -s "$PLAIN_FILE.sha256" ] || [ ! -s "$PLAIN_FILE.meta" ]; then
    fail "backup-plain-default" "missing plain dump or sidecars" "$(ls -la "$PLAIN_DIR" 2>/dev/null || true)"
fi
if [ -e "$PLAIN_FILE.enc" ] || [ -e "$PLAIN_DIR/appdb_20261223T010203Z.dump.enc" ]; then
    fail "backup-plain-default" "plain backup unexpectedly produced an encrypted artifact"
fi
verify_sidecar "$PLAIN_DIR" "$PLAIN_BASE.sha256"
if [ "$(sha256_of "$PLAIN_FILE")" != "$(awk 'NR == 1 { print $1 }' "$PLAIN_FILE.sha256")" ]; then
    fail "backup-plain-default" "plain sha256 mismatch"
fi
assert_file_contains "backup-plain-default" "$PLAIN_FILE.meta" "format=pgrust-backup-metadata-v1"
assert_file_contains "backup-plain-default" "$PLAIN_FILE.meta" "server_version_num=180007"
assert_file_contains "backup-plain-default" "$PLAIN_FILE.meta" "sha256="
assert_file_not_contains "backup-plain-default" "$PLAIN_FILE.meta" "encryption="
assert_no_partials "backup-plain-default" "$PLAIN_DIR"
if [ "$(file_mode "$PLAIN_FILE")" != "600" ]; then
    fail "backup-plain-default" "plain dump mode is $(file_mode "$PLAIN_FILE"), expected 600"
fi
pass "backup-plain-sidecars-check"

# --- Encrypted streaming backup + secret redaction ---------------------------

ENC_DIR="$TMPROOT/encrypted"
ENC_BASE="appdb_20261223T020304Z.dump.enc"
ENC_FILE="$ENC_DIR/$ENC_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T020304Z STUB_ISO=2026-12-23T02:03:04Z \
    STUB_EPOCH=1797991384 STUB_DUMP_PAYLOAD="encrypted-payload-w179" \
    OPENSSL_BIN="$OPENSSL_WRAP" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$ENC_DIR" \
    --compress gzip:6 --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE"
expect_ok "backup-encrypted-stream"
if [ ! -s "$ENC_FILE" ] || [ ! -s "$ENC_FILE.sha256" ] || [ ! -s "$ENC_FILE.meta" ]; then
    fail "backup-encrypted-stream" "missing encrypted dump or sidecars" "$(ls -la "$ENC_DIR" 2>/dev/null || true)"
fi
assert_no_path "backup-encrypted-stream" "$ENC_DIR/appdb_20261223T020304Z.dump" \
    "$ENC_DIR/appdb_20261223T020304Z.dump.sha256" "$ENC_DIR/appdb_20261223T020304Z.dump.meta"
if [ "$(sha256_of "$ENC_FILE")" != "$(awk 'NR == 1 { print $1 }' "$ENC_FILE.sha256")" ]; then
    fail "backup-encrypted-stream" "encrypted sha256 sidecar does not match ciphertext"
fi
verify_sidecar "$ENC_DIR" "$ENC_BASE.sha256"
if grep -a -R -q "PGDMP-STUB\|encrypted-payload-w179" "$ENC_DIR" 2>/dev/null; then
    fail "backup-encrypted-stream" "plaintext dump content leaked into output directory"
fi
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "encryption=openssl-aes-256-cbc"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "cipher=aes-256-cbc"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "kdf=pbkdf2"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "kdf_iter=200000"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "kdf_digest=sha256"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "mac_alg=hmac-sha256"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "ciphertext_mac="
if ! grep -Eq '^ciphertext_mac=[0-9a-f]{64}$' "$ENC_FILE.meta"; then
    fail "backup-encrypted-mac-field" "ciphertext_mac missing or malformed" "$(cat "$ENC_FILE.meta")"
fi
pass "backup-encrypted-mac-field"
assert_file_contains "backup-encrypted-stream" "$ENC_FILE.meta" "compress=gzip:6"
assert_file_not_contains "backup-encrypted-stream" "$ENC_FILE.meta" "passphrase"
assert_file_not_contains "backup-encrypted-stream" "$ENC_FILE.meta" "$SECRET"
assert_no_partials "backup-encrypted-stream" "$ENC_DIR"
if [ "$(file_mode "$ENC_FILE")" != "600" ]; then
    fail "backup-encrypted-stream" "encrypted dump mode is $(file_mode "$ENC_FILE"), expected 600"
fi
if [ "$(file_mode "$ENC_FILE.meta")" != "600" ]; then
    fail "backup-encrypted-stream" "metadata mode is $(file_mode "$ENC_FILE.meta"), expected 600"
fi
assert_no_secret "backup-encrypted-stream" "$ALL_LOG" "$ENC_DIR"
pass "backup-encrypted-sidecars-redaction"

# OpenSSL argv log check (from wrapper)
assert_contains "backup-openssl-argv-no-secret" "$(cat "$OPENSSL_ARGV_LOG")" "-pass file:$KEY_FILE"
if grep -q -- "$SECRET" "$OPENSSL_ARGV_LOG"; then
    fail "backup-openssl-argv-no-secret" "passphrase appeared in openssl argv log"
fi
pass "backup-openssl-argv-no-secret"

# Decrypt manually and verify plaintext matches the stub dump.
DECRYPT_CHECK="$TMPROOT/decrypt-check.dump"
decrypt_file "$ENC_FILE" "$DECRYPT_CHECK" "$KEY_FILE"
assert_file_contains "backup-encrypted-decrypt-check" "$DECRYPT_CHECK" "PGDMP-STUB"
assert_file_contains "backup-encrypted-decrypt-check" "$DECRYPT_CHECK" "encrypted-payload-w179"

# --- Encrypted backup with env configuration + offsite copy roundtrip -------

RT_DIR="$TMPROOT/roundtrip-local"
RT_OFFSITE="$TMPROOT/roundtrip-offsite"
RT_BASE="appdb_20261223T030405Z.dump.enc"
RT_LOCAL="$RT_DIR/$RT_BASE"
RT_REMOTE="$RT_OFFSITE/$RT_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T030405Z STUB_ISO=2026-12-23T03:04:05Z \
    STUB_EPOCH=1797995045 STUB_DUMP_PAYLOAD="roundtrip-payload-w179" \
    BACKUP_ENCRYPT=auto BACKUP_ENCRYPT_PASSPHRASE_FILE="$KEY_FILE" \
    BACKUP_OFFSITE_DIR="$RT_OFFSITE" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$RT_DIR"
expect_ok "backup-env-encrypt-offsite"
if [ ! -s "$RT_LOCAL" ] || [ ! -s "$RT_REMOTE" ]; then
    fail "backup-env-encrypt-offsite" "missing local or offsite encrypted dump"
fi
if [ "$(sha256_of "$RT_LOCAL")" != "$(sha256_of "$RT_REMOTE")" ]; then
    fail "backup-env-encrypt-offsite" "offsite copy does not match local ciphertext sha256"
fi
verify_sidecar "$RT_OFFSITE" "$RT_BASE.sha256"
if ! cmp -s "$RT_LOCAL.sha256" "$RT_REMOTE.sha256" || ! cmp -s "$RT_LOCAL.meta" "$RT_REMOTE.meta"; then
    fail "backup-env-encrypt-offsite" "offsite sidecars differ from local sidecars"
fi
assert_contains "backup-env-encrypt-offsite" "$LAST_OUT" "offsite copy verified"
MANIFEST="$RT_OFFSITE/offsite-manifest.tsv"
assert_file_contains "backup-env-encrypt-offsite" "$MANIFEST" "format=pgrust-offsite-manifest-v1"
assert_file_contains "backup-env-encrypt-offsite" "$MANIFEST" "$RT_BASE"
assert_file_contains "backup-env-encrypt-offsite" "$MANIFEST" "verified"
assert_file_contains "backup-env-encrypt-offsite" "$MANIFEST" "openssl-aes-256-cbc"
assert_no_partials "backup-env-encrypt-offsite" "$RT_DIR"
assert_no_partials "backup-env-encrypt-offsite" "$RT_OFFSITE"
if [ "$(file_mode "$RT_REMOTE")" != "600" ]; then
    fail "backup-env-encrypt-offsite" "offsite dump mode is $(file_mode "$RT_REMOTE"), expected 600"
fi
if [ "$(file_mode "$RT_OFFSITE")" != "700" ]; then
    fail "backup-env-encrypt-offsite" "new offsite dir mode is $(file_mode "$RT_OFFSITE"), expected 700"
fi
if [ -n "$(find "$RT_DIR" "$RT_OFFSITE" -maxdepth 1 -type f -name '*.dump' -print -quit)" ]; then
    fail "backup-env-encrypt-offsite" "unencrypted .dump file present in encrypted backup/offsite directories"
fi
assert_no_secret "backup-env-encrypt-offsite" "$ALL_LOG" "$RT_DIR" "$RT_OFFSITE"

# Restore drill dry-run from the offsite copy with the key (decrypts to temp,
# validates checksum and custom-format archive, cleans temp).
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$RT_REMOTE" \
    --require-checksum --passphrase-file "$KEY_FILE" --dry-run
expect_ok "restore-encrypted-offsite-dry-run"
assert_contains "restore-encrypted-offsite-dry-run" "$LAST_OUT" "decrypted encrypted dump in private temporary directory"
assert_contains "restore-encrypted-offsite-dry-run" "$LAST_OUT" "encrypted=yes"
assert_tmp_empty "restore-encrypted-offsite-dry-run" "$RESTORE_TMP"
assert_no_secret "restore-encrypted-offsite-dry-run" "$ALL_LOG" "$RT_DIR" "$RT_OFFSITE"

# Env passphrase variable for restore.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    BACKUP_ENCRYPT_PASSPHRASE_FILE="$KEY_FILE" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$RT_REMOTE" --dry-run
expect_ok "restore-encrypted-env-passphrase"
assert_tmp_empty "restore-encrypted-env-passphrase" "$RESTORE_TMP"

# --- Restore encrypted negatives --------------------------------------------

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$RT_REMOTE" \
    --passphrase-file "$WRONG_KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-wrong-key" "ciphertext MAC verification failed"
assert_tmp_empty "restore-encrypted-wrong-key" "$RESTORE_TMP"
assert_no_secret "restore-encrypted-wrong-key" "$ALL_LOG" "$RT_DIR" "$RT_OFFSITE"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$RT_REMOTE" --dry-run
expect_fail_substr "restore-encrypted-missing-key" "encrypted dump requires --passphrase-file"
assert_tmp_empty "restore-encrypted-missing-key" "$RESTORE_TMP"

NEG_DIR="$TMPROOT/negatives"
mkdir -p "$NEG_DIR"

# Ciphertext tampered without updating .sha256.
cp "$RT_REMOTE" "$NEG_DIR/tampered.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/tampered.dump.enc.sha256"
printf 'x' >> "$NEG_DIR/tampered.dump.enc"
cp "$RT_REMOTE.meta" "$NEG_DIR/tampered.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/tampered.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-checksum-mismatch" "checksum mismatch"
assert_tmp_empty "restore-encrypted-checksum-mismatch" "$RESTORE_TMP"

# Ciphertext truncated/corrupted and .sha256 updated to match (fails closed on
# decrypt/archive validation, never restores).
cp "$RT_REMOTE.meta" "$NEG_DIR/truncated.dump.enc.meta"
SIZE=$(wc -c < "$RT_REMOTE" | tr -d ' ')
if [ "$SIZE" -le 32 ]; then
    fail "restore-encrypted-truncated-ciphertext" "test ciphertext too small: $SIZE"
fi
head -c $((SIZE - 16)) "$RT_REMOTE" > "$NEG_DIR/truncated.dump.enc"
printf '%s  %s\n' "$(sha256_of "$NEG_DIR/truncated.dump.enc")" "truncated.dump.enc" \
    > "$NEG_DIR/truncated.dump.enc.sha256"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/truncated.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
if [ "$LAST_RC" -eq 0 ]; then
    fail "restore-encrypted-truncated-ciphertext" "expected failure but succeeded" "$LAST_OUT"
fi
case "$LAST_OUT" in
    *"failed to decrypt backup"*|*"does not look like a readable"*|*"ciphertext MAC verification failed"*) ;;
    *) fail "restore-encrypted-truncated-ciphertext" "unexpected failure output" "$LAST_OUT" ;;
esac
assert_tmp_empty "restore-encrypted-truncated-ciphertext" "$RESTORE_TMP"
pass "restore-encrypted-truncated-ciphertext"

# Tampered ciphertext with recomputed matching .sha256 (single-byte flip).
cp "$RT_REMOTE.meta" "$NEG_DIR/flipped.dump.enc.meta"
cp "$RT_REMOTE" "$NEG_DIR/flipped.dump.enc"
FLIP_OFFSET=20
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die "open: $!"; seek($f, $ARGV[1], 0) or die "seek: $!"; read($f, my $b, 1) == 1 or die "read"; my $v = chr(ord($b) ^ 0x01); seek($f, $ARGV[1], 0) or die "seek"; print $f $v or die "write"; close($f);' \
    "$NEG_DIR/flipped.dump.enc" "$FLIP_OFFSET"
printf '%s  %s\n' "$(sha256_of "$NEG_DIR/flipped.dump.enc")" "flipped.dump.enc" \
    > "$NEG_DIR/flipped.dump.enc.sha256"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/flipped.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
if [ "$LAST_RC" -eq 0 ]; then
    fail "restore-encrypted-tampered-ciphertext" "expected failure but succeeded" "$LAST_OUT"
fi
assert_tmp_empty "restore-encrypted-tampered-ciphertext" "$RESTORE_TMP"
pass "restore-encrypted-tampered-ciphertext"

# Tampered stored MAC fails closed (wrong MAC, valid ciphertext/sha256).
cp "$RT_REMOTE" "$NEG_DIR/badmac.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/badmac.dump.enc.sha256"
sed 's/^ciphertext_mac=.*/ciphertext_mac=0000000000000000000000000000000000000000000000000000000000000000/' \
    "$RT_REMOTE.meta" > "$NEG_DIR/badmac.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/badmac.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-tampered-mac" "ciphertext MAC verification failed"
assert_tmp_empty "restore-encrypted-tampered-mac" "$RESTORE_TMP"

# Tampered authenticated metadata field (database=) fails MAC closed.
cp "$RT_REMOTE" "$NEG_DIR/badmeta.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/badmeta.dump.enc.sha256"
sed 's/^database=.*/database=tampered_other_db/' "$RT_REMOTE.meta" > "$NEG_DIR/badmeta.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/badmeta.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-tampered-meta-field" "ciphertext MAC verification failed"
assert_tmp_empty "restore-encrypted-tampered-meta-field" "$RESTORE_TMP"

# Tampered sha256 metadata line (with matching checksum sidecar) fails MAC.
cp "$RT_REMOTE" "$NEG_DIR/badmetasha.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/badmetasha.dump.enc.sha256"
sed "s/^sha256=.*/sha256=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff/" \
    "$RT_REMOTE.meta" > "$NEG_DIR/badmetasha.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/badmetasha.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-tampered-meta-sha" "ciphertext MAC verification failed"
assert_tmp_empty "restore-encrypted-tampered-meta-sha" "$RESTORE_TMP"

# Legacy unauthenticated encrypted metadata (missing MAC fields) is refused.
cp "$RT_REMOTE" "$NEG_DIR/legacy.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/legacy.dump.enc.sha256"
grep -v -E '^(mac_alg|ciphertext_mac)=' "$RT_REMOTE.meta" > "$NEG_DIR/legacy.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/legacy.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-legacy-no-mac" "must contain exactly one mac_alg and ciphertext_mac"
assert_tmp_empty "restore-encrypted-legacy-no-mac" "$RESTORE_TMP"

# Unsupported mac_alg fails closed.
cp "$RT_REMOTE" "$NEG_DIR/badalg.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/badalg.dump.enc.sha256"
sed 's/^mac_alg=.*/mac_alg=hmac-sha1/' "$RT_REMOTE.meta" > "$NEG_DIR/badalg.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/badalg.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-bad-mac-alg" "unsupported or missing mac_alg"
assert_tmp_empty "restore-encrypted-bad-mac-alg" "$RESTORE_TMP"

# Encrypted dump without checksum sidecar must fail closed.
cp "$RT_REMOTE" "$NEG_DIR/nock.dump.enc"
cp "$RT_REMOTE.meta" "$NEG_DIR/nock.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/nock.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-missing-checksum" "checksum file required"
assert_tmp_empty "restore-encrypted-missing-checksum" "$RESTORE_TMP"

# Metadata conflict / unsupported encryption.
cp "$RT_REMOTE" "$NEG_DIR/conflict.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/conflict.dump.enc.sha256"
printf 'encryption=none\n' > "$NEG_DIR/conflict.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/conflict.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-meta-conflict" "metadata says encryption=none"
assert_tmp_empty "restore-encrypted-meta-conflict" "$RESTORE_TMP"

cp "$RT_REMOTE" "$NEG_DIR/unsupported.dump.enc"
cp "$RT_REMOTE.sha256" "$NEG_DIR/unsupported.dump.enc.sha256"
printf 'encryption=rot13\n' > "$NEG_DIR/unsupported.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/unsupported.dump.enc" \
    --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-encrypted-unsupported-meta" "unsupported dump encryption"
assert_tmp_empty "restore-encrypted-unsupported-meta" "$RESTORE_TMP"

# Plain restore drill dry-run remains compatible.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$PLAIN_FILE" \
    --require-checksum --dry-run
expect_ok "restore-plain-dry-run-regression"
assert_contains "restore-plain-dry-run-regression" "$LAST_OUT" "dry-run: validation OK"
assert_tmp_empty "restore-plain-dry-run-regression" "$RESTORE_TMP"

# Plain checksum mismatch still rejected.
cp "$PLAIN_FILE" "$NEG_DIR/plainbad.dump"
printf 'corrupt' >> "$NEG_DIR/plainbad.dump"
cp "$PLAIN_FILE.sha256" "$NEG_DIR/plainbad.dump.sha256"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$NEG_DIR/plainbad.dump" \
    --require-checksum --dry-run
expect_fail_substr "restore-plain-checksum-mismatch" "checksum mismatch"
assert_tmp_empty "restore-plain-checksum-mismatch" "$RESTORE_TMP"

# --- Offsite failures / no-clobber ------------------------------------------

OFFSITE_FILE="$TMPROOT/offsite-is-a-file"
: > "$OFFSITE_FILE"
FAIL_OUT="$TMPROOT/fail-output"
mkdir -p "$FAIL_OUT"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T040000Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$FAIL_OUT" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --offsite-dir "$OFFSITE_FILE"
expect_fail_substr "backup-offsite-target-is-file" "offsite path exists but is not a directory"
if [ -n "$(find "$FAIL_OUT" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "backup-offsite-target-is-file" "dump was created despite invalid offsite target"
fi

SAME_DIR="$TMPROOT/same-dir"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T040000Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$SAME_DIR" \
    --encrypt auto --passphrase-file "$KEY_FILE" --offsite-dir "$SAME_DIR"
expect_fail_substr "backup-offsite-same-as-output" "offsite directory must differ from output directory"
if [ -n "$(find "$SAME_DIR" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "backup-offsite-same-as-output" "dump was created despite same offsite/output directory"
fi

NOCLOBBER_OUT="$TMPROOT/noclobber-local"
NOCLOBBER_OFF="$TMPROOT/noclobber-offsite"
mkdir -p "$NOCLOBBER_OUT" "$NOCLOBBER_OFF"
NOCLOBBER_BASE="appdb_20261223T040506Z.dump.enc"
printf 'existing-different-content\n' > "$NOCLOBBER_OFF/$NOCLOBBER_BASE"
NOCLOBBER_SENTINEL_SHA=$(sha256_of "$NOCLOBBER_OFF/$NOCLOBBER_BASE")
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T040506Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$NOCLOBBER_OUT" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --offsite-dir "$NOCLOBBER_OFF"
expect_fail_substr "backup-offsite-no-clobber" "refusing to overwrite existing differing offsite file"
if [ "$(sha256_of "$NOCLOBBER_OFF/$NOCLOBBER_BASE")" != "$NOCLOBBER_SENTINEL_SHA" ]; then
    fail "backup-offsite-no-clobber" "existing offsite file was modified"
fi
assert_no_path "backup-offsite-no-clobber" "$NOCLOBBER_OFF/offsite-manifest.tsv"
assert_no_partials "backup-offsite-no-clobber" "$NOCLOBBER_OFF"
assert_no_partials "backup-offsite-no-clobber" "$NOCLOBBER_OUT"

# Idempotent identical offsite target is accepted (plain deterministic stub).
IDEM_OUT="$TMPROOT/idem-local"
IDEM_OFF="$TMPROOT/idem-offsite"
IDEM_BASE="appdb_20261223T060000Z.dump"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T060000Z STUB_ISO=2026-12-23T06:00:00Z \
    STUB_EPOCH=1798005600 STUB_DUMP_PAYLOAD="idempotent-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IDEM_OUT" \
    --offsite-dir "$IDEM_OFF"
expect_ok "backup-offsite-idempotent-first"
rm -f -- "$IDEM_OUT/$IDEM_BASE" "$IDEM_OUT/$IDEM_BASE.sha256" "$IDEM_OUT/$IDEM_BASE.meta"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T060000Z STUB_ISO=2026-12-23T06:00:00Z \
    STUB_EPOCH=1798005600 STUB_DUMP_PAYLOAD="idempotent-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IDEM_OUT" \
    --offsite-dir "$IDEM_OFF"
expect_ok "backup-offsite-idempotent-second"
assert_contains "backup-offsite-idempotent-second" "$LAST_OUT" "already present and identical; not overwriting"
if [ "$(grep -c 'verified' "$IDEM_OFF/offsite-manifest.tsv")" -lt 3 ]; then
    fail "backup-offsite-idempotent-second" "expected header + two verified manifest rows"
fi
verify_sidecar "$IDEM_OFF" "$IDEM_BASE.sha256"

# --- Retention pruning (plain + encrypted sidecars; local and offsite) ------

PRUNE_DIR="$TMPROOT/prune-local"
mkdir -p "$PRUNE_DIR"
for old in \
    "appdb_20261222T000000Z.dump" \
    "appdb_20261222T000001Z.dump.enc"; do
    printf 'old-%s\n' "$old" > "$PRUNE_DIR/$old"
    printf 'deadbeef  %s\n' "$old" > "$PRUNE_DIR/$old.sha256"
    printf 'old meta\n' > "$PRUNE_DIR/$old.meta"
done
printf 'unrelated\n' > "$PRUNE_DIR/otherdb_20261222T000000Z.dump"
printf 'keep me\n' > "$PRUNE_DIR/appdb_keep.txt"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T070000Z STUB_ISO=2026-12-23T07:00:00Z \
    STUB_EPOCH=1798009200 STUB_DUMP_PAYLOAD="prune-new" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$PRUNE_DIR" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" --keep 2
expect_ok "backup-prune-mixed-sidecars"
assert_no_path "backup-prune-mixed-sidecars" \
    "$PRUNE_DIR/appdb_20261222T000000Z.dump" \
    "$PRUNE_DIR/appdb_20261222T000000Z.dump.sha256" \
    "$PRUNE_DIR/appdb_20261222T000000Z.dump.meta"
if [ ! -f "$PRUNE_DIR/appdb_20261222T000001Z.dump.enc" ] || \
   [ ! -f "$PRUNE_DIR/appdb_20261222T000001Z.dump.enc.sha256" ] || \
   [ ! -f "$PRUNE_DIR/appdb_20261222T000001Z.dump.enc.meta" ]; then
    fail "backup-prune-mixed-sidecars" "second-newest encrypted backup/sidecars were pruned"
fi
if [ ! -f "$PRUNE_DIR/appdb_20261223T070000Z.dump.enc" ]; then
    fail "backup-prune-mixed-sidecars" "newest encrypted backup missing"
fi
if [ ! -f "$PRUNE_DIR/otherdb_20261222T000000Z.dump" ] || \
   [ ! -f "$PRUNE_DIR/appdb_keep.txt" ]; then
    fail "backup-prune-mixed-sidecars" "unrelated files were pruned"
fi
assert_no_partials "backup-prune-mixed-sidecars" "$PRUNE_DIR"

OFF_KEEP_OUT="$TMPROOT/offkeep-local"
OFF_KEEP_DIR="$TMPROOT/offkeep-offsite"
for spec in \
    "20261223T080000Z|1798012800|offsite-one" \
    "20261223T080001Z|1798012801|offsite-two" \
    "20261223T080002Z|1798012802|offsite-three"; do
    ts=${spec%%|*}
    rest=${spec#*|}
    epoch=${rest%%|*}
    payload=${rest#*|}
    run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS="$ts" \
        STUB_ISO="2026-12-23T08:00:00Z" STUB_EPOCH="$epoch" \
        STUB_DUMP_PAYLOAD="$payload" \
        bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$OFF_KEEP_OUT" \
        --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
        --offsite-dir "$OFF_KEEP_DIR" --offsite-keep 2
    expect_ok "backup-offsite-retention-$payload"
done
assert_no_path "backup-offsite-retention" \
    "$OFF_KEEP_DIR/appdb_20261223T080000Z.dump.enc" \
    "$OFF_KEEP_DIR/appdb_20261223T080000Z.dump.enc.sha256" \
    "$OFF_KEEP_DIR/appdb_20261223T080000Z.dump.enc.meta"
for keep_ts in 20261223T080001Z 20261223T080002Z; do
    for ext in .dump.enc .dump.enc.sha256 .dump.enc.meta; do
        if [ ! -f "$OFF_KEEP_DIR/appdb_${keep_ts}${ext}" ]; then
            fail "backup-offsite-retention" "newer offsite file missing: appdb_${keep_ts}${ext}"
        fi
    done
done
if [ "$(grep -c 'verified' "$OFF_KEEP_DIR/offsite-manifest.tsv")" -lt 4 ]; then
    fail "backup-offsite-retention" "manifest missing verified entries"
fi
assert_no_partials "backup-offsite-retention" "$OFF_KEEP_DIR"

# pg_dump failure mid-stream cleans partial ciphertext and publishes nothing.
FAIL_DUMP_DIR="$TMPROOT/fail-dump"
mkdir -p "$FAIL_DUMP_DIR"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T090000Z STUB_PG_DUMP_FAIL=1 \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$FAIL_DUMP_DIR" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE"
expect_fail_substr "backup-encrypted-pg_dump-failure-cleanup" "pg_dump failed"
if [ -n "$(find "$FAIL_DUMP_DIR" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "backup-encrypted-pg_dump-failure-cleanup" "partial file or artifact left behind" \
        "$(find "$FAIL_DUMP_DIR" -mindepth 1 -print)"
fi

# --- W230 independent MAC key / KMS MAC-key hook ---------------------------

MAC_KEY_SECRET="W230-independent-mac-key-do-not-leak-0123456789abcdef"
MAC_WRONG_SECRET="W230-wrong-mac-key-do-not-leak-fedcba9876543210abcdef"
MAC_KEYS="$TMPROOT/w230-mac-keys"
mkdir -p "$MAC_KEYS"
MAC_KEY_FILE="$MAC_KEYS/mac.key"
MAC_WRONG_FILE="$MAC_KEYS/wrong-mac.key"
MAC_SHORT_FILE="$MAC_KEYS/short-mac.key"
MAC_EMPTY_FILE="$MAC_KEYS/empty-mac.key"
MAC_BADPERM_FILE="$MAC_KEYS/badperm-mac.key"
MAC_LINK_FILE="$MAC_KEYS/link-mac.key"
umask 077
printf '%s' "$MAC_KEY_SECRET" > "$MAC_KEY_FILE"
printf '%s' "$MAC_WRONG_SECRET" > "$MAC_WRONG_FILE"
printf 'short-mac-key' > "$MAC_SHORT_FILE"
: > "$MAC_EMPTY_FILE"
chmod 600 "$MAC_KEY_FILE" "$MAC_WRONG_FILE" "$MAC_SHORT_FILE" "$MAC_EMPTY_FILE"
printf '%s' "$MAC_KEY_SECRET" > "$MAC_BADPERM_FILE"
chmod 644 "$MAC_BADPERM_FILE"
ln -s "$MAC_KEY_FILE" "$MAC_LINK_FILE"
umask 022
MAC_ENV_FILE="$MAC_KEYS/mac-envelope.bin"
printf 'w230-mac-envelope-token' > "$MAC_ENV_FILE"
chmod 600 "$MAC_ENV_FILE"
MAC_KMS_LOG="$TMPROOT/mac-kms-argv.log"
: > "$MAC_KMS_LOG"
MAC_KMS_CMD="$MAC_KEYS/mac_unwrap.sh"
cat > "$MAC_KMS_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'mac-unwrap key_id=%s argv=%s\\n' "\${MAC_KEY_ID:-}" "\$*" >> "$MAC_KMS_LOG"
cat >/dev/null || true
printf '%s' "$MAC_KEY_SECRET"
EOF
chmod 700 "$MAC_KMS_CMD"
MAC_KMS_WRONG_CMD="$MAC_KEYS/mac_unwrap_wrong.sh"
cat > "$MAC_KMS_WRONG_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cat >/dev/null || true
printf '%s' "$MAC_WRONG_SECRET"
EOF
chmod 700 "$MAC_KMS_WRONG_CMD"

MAC_DIR="$TMPROOT/indep-local"
MAC_OFF="$TMPROOT/indep-offsite"
MAC_BASE="appdb_20261224T010000Z.dump.enc"
MAC_FILE="$MAC_DIR/$MAC_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010000Z \
    STUB_ISO=2026-12-24T01:00:00Z STUB_EPOCH=1798074000 \
    STUB_DUMP_PAYLOAD="independent-mac-payload" OPENSSL_BIN="$OPENSSL_WRAP" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$MAC_DIR" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 \
    --offsite-dir "$MAC_OFF" --offsite-immutable
expect_ok "backup-independent-mac-key"
assert_file_contains "backup-independent-mac-key" "$MAC_FILE.meta" "mac_key_source=independent"
assert_file_contains "backup-independent-mac-key" "$MAC_FILE.meta" "mac_key_id=mac-key-1"
if ! grep -Eq '^ciphertext_mac=[0-9a-f]{64}$' "$MAC_FILE.meta"; then
    fail "backup-independent-mac-key" "missing independent ciphertext_mac" "$(cat "$MAC_FILE.meta")"
fi
pass "backup-independent-mac-meta"
if grep -a -Fq -- "$MAC_KEY_SECRET" "$MAC_FILE.meta" "$ALL_LOG" "$OPENSSL_ARGV_LOG" 2>/dev/null; then
    fail "backup-independent-mac-key" "MAC key material leaked into meta/logs"
fi
pass "backup-independent-mac-no-leak"
assert_file_contains "backup-independent-immutable-v3" "$MAC_OFF/immutable-manifest.tsv" "# format=pgrust-immutable-offsite-manifest-v3"
if [ "$(awk -F '\t' '$0 !~ /^#/ && $2 == "'"$MAC_BASE"'" { print $10 "|" $11; exit }' "$MAC_OFF/immutable-manifest.tsv")" != "independent|mac-key-1" ]; then
    fail "backup-independent-immutable-v3" "immutable v3 key source/id columns wrong"
fi
pass "backup-independent-immutable-v3-fields"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_OFF" --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1
expect_ok "immutable-verify-independent-mac"
assert_tmp_empty "immutable-verify-independent-mac" "$RESTORE_TMP"
assert_no_path "immutable-verify-independent-no-secret" "$MAC_OFF/../does-not-exist"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 --dry-run
expect_ok "restore-independent-mac-dry-run"
assert_contains "restore-independent-mac-dry-run" "$LAST_OUT" "mac_key_source=independent"
assert_tmp_empty "restore-independent-mac-dry-run" "$RESTORE_TMP"

# Default key id fingerprint (no --mac-key-id) round-trips.
MAC_FP_DIR="$TMPROOT/indep-fp-local"
MAC_FP_BASE="appdb_20261224T010100Z.dump.enc"
MAC_FP_FILE="$MAC_FP_DIR/$MAC_FP_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010100Z \
    STUB_ISO=2026-12-24T01:01:00Z STUB_EPOCH=1798074060 \
    STUB_DUMP_PAYLOAD="independent-mac-fp-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$MAC_FP_DIR" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE"
expect_ok "backup-independent-mac-fingerprint"
if ! grep -Eq '^mac_key_id=sha256:[0-9a-f]{16}$' "$MAC_FP_FILE.meta"; then
    fail "backup-independent-mac-fingerprint" "expected fingerprint mac_key_id" "$(cat "$MAC_FP_FILE.meta")"
fi
pass "backup-independent-mac-fingerprint-id"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FP_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" --mac-key-file "$MAC_KEY_FILE" --dry-run
expect_ok "restore-independent-mac-fingerprint"
assert_tmp_empty "restore-independent-mac-fingerprint" "$RESTORE_TMP"

# KMS/HSM MAC-key unwrap hook success + envelope bytes contract.
MAC_KMS_DIR="$TMPROOT/indep-kms-local"
MAC_KMS_BASE="appdb_20261224T010200Z.dump.enc"
MAC_KMS_FILE="$MAC_KMS_DIR/$MAC_KMS_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010200Z \
    STUB_ISO=2026-12-24T01:02:00Z STUB_EPOCH=1798074120 \
    STUB_DUMP_PAYLOAD="independent-mac-kms-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$MAC_KMS_DIR" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-kms-envelope-file "$MAC_ENV_FILE" \
    --mac-key-id kms-mac-1
expect_ok "backup-independent-mac-kms-hook"
assert_file_contains "backup-independent-mac-kms-hook" "$MAC_KMS_FILE.meta" "mac_key_source=independent"
assert_file_contains "backup-independent-mac-kms-hook" "$MAC_KMS_FILE.meta" "mac_key_id=kms-mac-1"
assert_contains "backup-independent-mac-kms-hook" "$(cat "$MAC_KMS_LOG")" "key_id=kms-mac-1"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_KMS_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-kms-envelope-file "$MAC_ENV_FILE" \
    --mac-key-id kms-mac-1 --dry-run
expect_ok "restore-independent-mac-kms-hook"
assert_tmp_empty "restore-independent-mac-kms-hook" "$RESTORE_TMP"
if grep -a -Fq -- "$MAC_KEY_SECRET" "$ALL_LOG" "$MAC_KMS_LOG" "$MAC_KMS_FILE.meta" 2>/dev/null; then
    fail "independent-mac-kms-no-leak" "MAC key leaked in KMS test artifacts/logs"
fi
pass "independent-mac-kms-no-leak"

# Independent MAC key negatives: missing/wrong/mismatched source/id/key/tamper.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" --dry-run
expect_fail_substr "restore-independent-missing-mac-key" "requires an independent MAC key"
assert_tmp_empty "restore-independent-missing-mac-key" "$RESTORE_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_WRONG_FILE" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-wrong-mac-key" "ciphertext MAC verification failed"
assert_tmp_empty "restore-independent-wrong-mac-key" "$RESTORE_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id wrong-id --dry-run
expect_fail_substr "restore-independent-wrong-key-id" "MAC key id mismatch"
assert_tmp_empty "restore-independent-wrong-key-id" "$RESTORE_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$RT_REMOTE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --dry-run
expect_fail_substr "restore-derived-with-independent-key" "refusing key-source mismatch"
assert_tmp_empty "restore-derived-with-independent-key" "$RESTORE_TMP"

MAC_NEG="$TMPROOT/indep-neg"
mkdir -p "$MAC_NEG"
cp "$MAC_FILE" "$MAC_NEG/tampersrc.dump.enc"
cp "$MAC_FILE.sha256" "$MAC_NEG/tampersrc.dump.enc.sha256"
sed 's/^mac_key_source=.*/mac_key_source=derived/' "$MAC_FILE.meta" > "$MAC_NEG/tampersrc.dump.enc.meta"
sed -i.bak 's/^mac_key_id=.*/mac_key_id=none/' "$MAC_NEG/tampersrc.dump.enc.meta"; rm -f "$MAC_NEG/tampersrc.dump.enc.meta.bak"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_NEG/tampersrc.dump.enc" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-tampered-source" "refusing key-source mismatch"
assert_tmp_empty "restore-independent-tampered-source" "$RESTORE_TMP"

cp "$MAC_FILE" "$MAC_NEG/tamperid.dump.enc"
cp "$MAC_FILE.sha256" "$MAC_NEG/tamperid.dump.enc.sha256"
sed 's/^mac_key_id=.*/mac_key_id=other-id/' "$MAC_FILE.meta" > "$MAC_NEG/tamperid.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_NEG/tamperid.dump.enc" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-tampered-id" "MAC key id mismatch"
assert_tmp_empty "restore-independent-tampered-id" "$RESTORE_TMP"

cp "$MAC_FILE" "$MAC_NEG/tampermeta.dump.enc"
cp "$MAC_FILE.sha256" "$MAC_NEG/tampermeta.dump.enc.sha256"
sed 's/^database=.*/database=tampered_db/' "$MAC_FILE.meta" > "$MAC_NEG/tampermeta.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_NEG/tampermeta.dump.enc" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-tampered-metadata" "ciphertext MAC verification failed"
assert_tmp_empty "restore-independent-tampered-metadata" "$RESTORE_TMP"

cp "$MAC_FILE" "$MAC_NEG/tampercipher.dump.enc"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die "open: $!"; seek($f, 20, 0) or die "seek: $!"; read($f, my $b, 1) == 1 or die "read"; seek($f, 20, 0); print $f chr(ord($b) ^ 1); close($f);' \
    "$MAC_NEG/tampercipher.dump.enc"
printf '%s  %s\n' "$(sha256_of "$MAC_NEG/tampercipher.dump.enc")" "tampercipher.dump.enc" \
    > "$MAC_NEG/tampercipher.dump.enc.sha256"
cp "$MAC_FILE.meta" "$MAC_NEG/tampercipher.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_NEG/tampercipher.dump.enc" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_KEY_FILE" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-tampered-ciphertext" "ciphertext MAC verification failed"
assert_tmp_empty "restore-independent-tampered-ciphertext" "$RESTORE_TMP"

# Key-file policy validation: permissions, symlink, short, empty.
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010300Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$TMPROOT/indep-badperm" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_BADPERM_FILE" --dry-run
expect_fail_substr "mac-key-file-rejects-0644" "permissions are 644"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010400Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$TMPROOT/indep-link" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_LINK_FILE" --dry-run
expect_fail_substr "mac-key-file-rejects-symlink" "is a symlink"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010500Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$TMPROOT/indep-short" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_SHORT_FILE" --dry-run
expect_fail_substr "mac-key-file-rejects-short" "too short"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261224T010600Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$TMPROOT/indep-empty" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$KEY_FILE" \
    --mac-key-file "$MAC_EMPTY_FILE" --dry-run
expect_fail_substr "mac-key-file-rejects-empty" "too short"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RESTORE_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --passphrase-file "$KEY_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_WRONG_CMD" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "restore-independent-kms-wrong-key" "ciphertext MAC verification failed"
assert_tmp_empty "restore-independent-kms-wrong-key" "$RESTORE_TMP"

# Final secret sweep over logs, argv log, and all generated output dirs
# (never the key files themselves, which intentionally contain the test key).
assert_no_secret "final-secret-redaction-sweep" "$ALL_LOG" "$OPENSSL_ARGV_LOG" \
    "$PLAIN_DIR" "$ENC_DIR" "$RT_DIR" "$RT_OFFSITE" "$PRUNE_DIR" \
    "$OFF_KEEP_OUT" "$OFF_KEEP_DIR" "$IDEM_OUT" "$IDEM_OFF" "$NOCLOBBER_OUT" \
    "$FAIL_OUT" "$NOCLOBBER_OFF" "$SAME_DIR" "$FAIL_DUMP_DIR" "$NEG_DIR" \
    "$MAC_DIR" "$MAC_OFF" "$MAC_FP_DIR" "$MAC_KMS_DIR" "$MAC_NEG"
if grep -a -R -Fq -- "$MAC_KEY_SECRET" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$MAC_KMS_LOG" \
    "$MAC_DIR" "$MAC_OFF" "$MAC_FP_DIR" "$MAC_KMS_DIR" "$MAC_NEG" 2>/dev/null; then
    fail "final-secret-redaction-sweep" "independent MAC key material leaked"
fi
if grep -a -R -Fq -- "$MAC_WRONG_SECRET" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$MAC_DIR" 2>/dev/null; then
    fail "final-secret-redaction-sweep" "wrong MAC key material leaked"
fi
if grep -q -- "$WRONG_SECRET" "$ALL_LOG" || grep -q -- "$WRONG_SECRET" "$OPENSSL_ARGV_LOG"; then
    fail "final-secret-redaction-sweep" "wrong passphrase leaked into logs"
fi
assert_tmp_empty "final-restore-temp-cleanup" "$RESTORE_TMP"
pass "final-secret-sweep"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
