#!/usr/bin/env bash
# Offline tests for W203 backup data safety features:
#   - immutable/WORM-style offsite mode (--offsite-immutable,
#     --offsite-verify-immutable, --offsite-chattr, immutable-manifest.tsv)
#   - KMS-envelope encryption (--encrypt kms-envelope, operator wrap/unwrap
#     command contract, wrapped_dek metadata, restore, rekey)
# Uses stub PG18 tools, a stub date, real OpenSSL, and stub KMS wrap/unwrap
# scripts (no server, Docker image, network, or external KMS required).
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
BACKUP="$SCRIPT_DIR/backup_logical.sh"
RESTORE="$SCRIPT_DIR/restore_drill.sh"
REKEY="$SCRIPT_DIR/rekey_backup_envelope.sh"
CADENCE="$SCRIPT_DIR/backup_cadence.sh"

usage() {
    cat <<'EOF'
Usage: test_backup_immutable_kms.sh [--help]

Run offline tests for immutable offsite mode, KMS-envelope encryption,
wrapped-DEK restore, and atomic DEK rekeying (stub PG18 + stub KMS + OpenSSL).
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

for f in "$BACKUP" "$RESTORE" "$REKEY"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
REAL_OPENSSL=$(command -v openssl)

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset BACKUP_DIR BACKUP_COMPRESS BACKUP_KEEP BACKUP_ENCRYPT
unset BACKUP_ENCRYPT_PASSPHRASE_FILE BACKUP_KMS_WRAP_COMMAND BACKUP_KMS_KEY_ID
unset BACKUP_KMS_UNWRAP_COMMAND BACKUP_OFFSITE_DIR BACKUP_OFFSITE_KEEP
unset BACKUP_OFFSITE_IMMUTABLE BACKUP_OFFSITE_CHATTR OPENSSL_BIN
unset RESTORE_DRILL_MODE RESTORE_DRILL_IMAGE

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-immut-kms-test.XXXXXX")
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
            fail "$case_name" "expected '$needle' in output" "$LAST_OUT"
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
    if [ -f "$file" ] && grep -a -q -- "$needle" "$file"; then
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
                fail "$case_name" "secret leaked in file: $p"
            fi
        elif [ -d "$p" ]; then
            if grep -a -R -q -- "$SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "secret leaked under directory: $p"
            fi
        fi
    done
}

assert_no_partials() {
    local case_name=$1 dir=$2
    local found
    found=$(find "$dir" -maxdepth 1 -name '*.partial.*' -o -maxdepth 1 -name '*.new.*' 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "partial/temp files left behind" "$found"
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

epoch_from_iso() {
    local iso=$1
    if date -u -d "$iso" +%s >/dev/null 2>&1; then
        date -u -d "$iso" +%s
        return 0
    fi
    date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null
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
if [ "$list_mode" -eq 1 ] && [ -n "$file" ] && [ -f "$file" ] && \
        [ "$(head -n 1 "$file" 2>/dev/null || true)" = "PGDMP-STUB" ]; then
    exit 0
fi
echo "pg_restore: error: input file does not appear to be a valid archive" >&2
exit 1
EOF
chmod +x "$BACKUP_PG_BIN/psql" "$BACKUP_PG_BIN/pg_dump" \
    "$BACKUP_PG_BIN/initdb" "$BACKUP_PG_BIN/postgres" "$BACKUP_PG_BIN/pg_restore"

# OpenSSL wrapper records argv (proves DEK/passphrase never in argv).
OPENSSL_WRAP="$TMPROOT/openssl-wrap"
OPENSSL_ARGV_LOG="$TMPROOT/openssl-argv.log"
: > "$OPENSSL_ARGV_LOG"
cat > "$OPENSSL_WRAP" <<EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$OPENSSL_ARGV_LOG"
exec "$REAL_OPENSSL" "\$@"
EOF
chmod +x "$OPENSSL_WRAP"

# --- KMS stubs ---------------------------------------------------------------

KMS_DIR="$TMPROOT/kms"
KMS_ARGV_LOG="$TMPROOT/kms-argv.log"
: > "$KMS_ARGV_LOG"
mkdir -p "$KMS_DIR"
umask 077
for kid in key1 key2 key3; do
    "$REAL_OPENSSL" rand -base64 48 > "$KMS_DIR/$kid.key"
    chmod 600 "$KMS_DIR/$kid.key"
done
SECRET="S3cr3t-W203-Passphrase-DoNotLeak"
printf '%s\n' "$SECRET" > "$KMS_DIR/passphrase.key"
chmod 600 "$KMS_DIR/passphrase.key"
umask 022

cat > "$KMS_DIR/kms_wrap.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'wrap key_id=%s argv=%s\\n' "\${KMS_KEY_ID:-}" "\$*" >> "$KMS_ARGV_LOG"
keyfile="$KMS_DIR/\${KMS_KEY_ID:?}.key"
[ -f "\$keyfile" ] || { printf 'KMS-STDERR-MARKER unknown key id\\n' >&2; exit 9; }
exec "$REAL_OPENSSL" enc -aes-256-cbc -salt -pbkdf2 -iter 1000 -md sha256 -pass "file:\$keyfile"
EOF
cat > "$KMS_DIR/kms_unwrap.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'unwrap key_id=%s argv=%s\\n' "\${KMS_KEY_ID:-}" "\$*" >> "$KMS_ARGV_LOG"
keyfile="$KMS_DIR/\${KMS_KEY_ID:?}.key"
[ -f "\$keyfile" ] || { printf 'KMS-STDERR-MARKER unknown key id\\n' >&2; exit 9; }
exec "$REAL_OPENSSL" enc -d -aes-256-cbc -pbkdf2 -iter 1000 -md sha256 -pass "file:\$keyfile"
EOF
cat > "$KMS_DIR/kms_fail.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
printf 'KMS-STDERR-MARKER-secret-stderr-do-not-print\n' >&2
exit 7
EOF
cat > "$KMS_DIR/kms_empty.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
EOF
cat > "$KMS_DIR/kms_short.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
printf 'short'
EOF
cat > "$KMS_DIR/kms_big.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
dd if=/dev/zero bs=20000 count=1 2>/dev/null
EOF
chmod +x "$KMS_DIR/kms_wrap.sh" "$KMS_DIR/kms_unwrap.sh" \
    "$KMS_DIR/kms_fail.sh" "$KMS_DIR/kms_empty.sh" "$KMS_DIR/kms_short.sh" \
    "$KMS_DIR/kms_big.sh"

KMS_WRAP_CMD="$KMS_DIR/kms_wrap.sh"
KMS_UNWRAP_CMD="$KMS_DIR/kms_unwrap.sh"
KMS_FAIL_CMD="$KMS_DIR/kms_fail.sh"
KMS_EMPTY_CMD="$KMS_DIR/kms_empty.sh"
KMS_SHORT_CMD="$KMS_DIR/kms_short.sh"
KMS_BIG_CMD="$KMS_DIR/kms_big.sh"

RUN_TMP="$TMPROOT/runtmp"
mkdir -p "$RUN_TMP"

COMMON_BACKUP_ARGS=(--pg-bin "$BACKUP_PG_BIN" --host /tmp/stub-socket --port 55432
    --user postgres --db appdb)

# --- Help / validation / dry-run --------------------------------------------

run_cmd bash "$BACKUP" --help
expect_ok "backup-help"
assert_contains "backup-help" "$LAST_OUT" "--encrypt MODE"
assert_contains "backup-help" "$LAST_OUT" "--offsite-immutable"
assert_contains "backup-help" "$LAST_OUT" "--offsite-verify-immutable"
assert_contains "backup-help" "$LAST_OUT" "--kms-wrap-command CMD"
assert_contains "backup-help" "$LAST_OUT" "--kms-key-id ID"

run_cmd bash "$RESTORE" --help
expect_ok "restore-help"
assert_contains "restore-help" "$LAST_OUT" "--kms-unwrap-command CMD"
assert_contains "restore-help" "$LAST_OUT" "--kms-key-id ID"

run_cmd bash "$REKEY" --help
expect_ok "rekey-help"
assert_contains "rekey-help" "$LAST_OUT" "--old-unwrap-command CMD"
assert_contains "rekey-help" "$LAST_OUT" "--new-wrap-command CMD"
assert_contains "rekey-help" "$LAST_OUT" "--new-key-id ID"

DRY_OUT="$TMPROOT/dry-out"
DRY_OFF="$TMPROOT/dry-off"
run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --offsite-immutable --dry-run
expect_fail_rc_substr "immutable-requires-offsite-dir" 2 "requires --offsite-dir"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --offsite-dir "$DRY_OFF" --offsite-immutable --offsite-keep 2 --dry-run
expect_fail_rc_substr "immutable-incompatible-offsite-prune" 2 "incompatible with --offsite-prune"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --offsite-chattr --dry-run
expect_fail_rc_substr "chattr-requires-immutable" 2 "requires --offsite-immutable"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --offsite-dir "$DRY_OFF" --offsite-prune --dry-run
expect_fail_rc_substr "offsite-prune-requires-keep" 2 "requires --offsite-keep"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --encrypt kms-envelope --dry-run
expect_fail_substr "kms-envelope-requires-wrap-command" "requires --kms-wrap-command"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --encrypt auto --dry-run
expect_fail_substr "auto-missing-config-regression" "requires --passphrase-file"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_WRAP_CMD" \
    --kms-key-id 'bad key id!' --dry-run
expect_fail_rc_substr "kms-invalid-key-id" 2 "--kms-key-id"

run_cmd env PATH="$STUB_PATH:$PATH" STUB_TS=20261223T010203Z \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$DRY_OUT" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_WRAP_CMD" \
    --kms-key-id key1 --offsite-dir "$DRY_OFF" --offsite-immutable \
    --offsite-chattr --dry-run
expect_ok "dry-run-kms-immutable"
assert_contains "dry-run-kms-immutable" "$LAST_OUT" "encryption=kms-envelope"
assert_contains "dry-run-kms-immutable" "$LAST_OUT" "kms_key_id=key1"
assert_contains "dry-run-kms-immutable" "$LAST_OUT" "offsite immutable mode"
assert_contains "dry-run-kms-immutable" "$LAST_OUT" "chattr +i will be attempted"
assert_no_path "dry-run-kms-immutable" "$DRY_OUT" "$DRY_OFF"
assert_no_secret "dry-run-kms-immutable" "$ALL_LOG"

run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --dry-run
expect_fail_rc_substr "verify-immutable-requires-offsite-dir" 2 "--offsite-verify-immutable requires --offsite-dir"

# --- KMS-envelope backup / metadata / secret redaction ----------------------

KMS_DIR_OUT="$TMPROOT/kms-local"
KMS_BASE="appdb_20261223T100000Z.dump.enc"
KMS_LOCAL="$KMS_DIR_OUT/$KMS_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T100000Z STUB_ISO=2026-12-23T10:00:00Z \
    STUB_EPOCH=1798020000 STUB_DUMP_PAYLOAD="kms-payload-w203" \
    OPENSSL_BIN="$OPENSSL_WRAP" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$KMS_DIR_OUT" \
    --compress gzip:6 --encrypt kms-envelope \
    --kms-wrap-command "$KMS_WRAP_CMD" --kms-key-id key1
expect_ok "kms-backup-envelope"
if [ ! -s "$KMS_LOCAL" ] || [ ! -s "$KMS_LOCAL.sha256" ] || [ ! -s "$KMS_LOCAL.meta" ]; then
    fail "kms-backup-envelope" "missing KMS backup artifacts" "$(ls -la "$KMS_DIR_OUT" 2>/dev/null || true)"
fi
assert_no_path "kms-backup-envelope" "$KMS_DIR_OUT/appdb_20261223T100000Z.dump" \
    "$KMS_DIR_OUT/appdb_20261223T100000Z.dump.meta"
if grep -a -q "PGDMP-STUB\|kms-payload-w203" "$KMS_DIR_OUT/$KMS_BASE" "$KMS_LOCAL.meta" 2>/dev/null; then
    fail "kms-backup-envelope" "plaintext content leaked into encrypted backup/meta"
fi
verify_sidecar "$KMS_DIR_OUT" "$KMS_BASE.sha256"
if [ "$(sha256_of "$KMS_LOCAL")" != "$(awk 'NR == 1 { print $1 }' "$KMS_LOCAL.sha256")" ]; then
    fail "kms-backup-envelope" "ciphertext sha256 sidecar mismatch"
fi
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "format=pgrust-backup-metadata-v1"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "encryption=kms-envelope"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "cipher=aes-256-cbc"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "kdf=pbkdf2"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "kdf_iter=200000"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "kdf_digest=sha256"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "kms_wrap_scheme=operator-command-v1"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "kms_key_id=key1"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "wrapped_dek="
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "compress=gzip:6"
assert_file_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "mac_alg=hmac-sha256"
if ! grep -Eq '^ciphertext_mac=[0-9a-f]{64}$' "$KMS_LOCAL.meta"; then
    fail "kms-backup-envelope" "kms metadata missing valid ciphertext_mac" "$(cat "$KMS_LOCAL.meta")"
fi
pass "kms-backup-mac-field"
assert_file_not_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "passphrase"
assert_file_not_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "$SECRET"
assert_file_not_contains "kms-backup-envelope" "$KMS_LOCAL.meta" "PGDMP-STUB"
if [ "$(file_mode "$KMS_LOCAL")" != "600" ] || [ "$(file_mode "$KMS_LOCAL.meta")" != "600" ]; then
    fail "kms-backup-envelope" "unexpected mode on KMS backup/meta"
fi
if [ "$(grep -c '^encryption=kms-envelope$' "$KMS_LOCAL.meta")" -ne 1 ]; then
    fail "kms-backup-envelope" "meta missing single encryption=kms-envelope line"
fi
assert_no_partials "kms-backup-envelope" "$KMS_DIR_OUT"
assert_tmp_empty "kms-backup-envelope" "$RUN_TMP"
pass "kms-backup-metadata-fields"

# Recover the raw DEK via the stub unwrap only to prove it never appears in
# metadata/logs/argv.
WRAPPED_B64=$(sed -n 's/^wrapped_dek=//p' "$KMS_LOCAL.meta" | head -n 1)
printf '%s' "$WRAPPED_B64" | "$REAL_OPENSSL" base64 -d -A > "$TMPROOT/check-wrapped.bin" 2>/dev/null \
    || fail "kms-no-dek-leak" "could not decode wrapped_dek from meta"
KMS_KEY_ID=key1 "$KMS_DIR/kms_unwrap.sh" < "$TMPROOT/check-wrapped.bin" > "$TMPROOT/check-dek.bin" \
    || fail "kms-no-dek-leak" "stub unwrap failed on meta wrapped_dek"
DEK_HEX=$(od -An -tx1 -v "$TMPROOT/check-dek.bin" | tr -d ' \n')
DEK_B64=$("$REAL_OPENSSL" base64 -A -in "$TMPROOT/check-dek.bin")
if [ "${#DEK_HEX}" -ne 64 ]; then
    fail "kms-no-dek-leak" "unwrapped DEK is not 32 bytes" "$DEK_HEX"
fi
if grep -a -q -- "$DEK_HEX" "$KMS_LOCAL.meta" "$KMS_LOCAL.sha256" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG" 2>/dev/null || \
   grep -a -q -- "$DEK_B64" "$KMS_LOCAL.meta" "$KMS_LOCAL.sha256" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG" 2>/dev/null; then
    fail "kms-no-dek-leak" "raw/hex/base64 DEK leaked into meta/logs/argv logs"
fi
if grep -a -q -- "PGDMP-STUB\|kms-payload-w203" "$KMS_LOCAL" "$KMS_LOCAL.meta" 2>/dev/null; then
    fail "kms-no-dek-leak" "plaintext found in ciphertext/meta"
fi
assert_contains "kms-openssl-argv-fd" "$(cat "$OPENSSL_ARGV_LOG")" "-pass fd:3"
if grep -a -q -- "$DEK_HEX" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG"; then
    fail "kms-no-dek-leak" "DEK appeared in argv log"
fi
pass "kms-no-dek-leak"

# Auto precedence: kms-envelope wins when wrap command is configured even if a
# passphrase file is also present.
KMS_AUTO_OUT="$TMPROOT/kms-auto"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T100500Z STUB_ISO=2026-12-23T10:05:00Z \
    STUB_EPOCH=1798020300 STUB_DUMP_PAYLOAD="kms-auto-payload" \
    BACKUP_ENCRYPT=auto BACKUP_KMS_WRAP_COMMAND="$KMS_WRAP_CMD" \
    BACKUP_KMS_KEY_ID=key2 BACKUP_ENCRYPT_PASSPHRASE_FILE="$KMS_DIR/passphrase.key" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$KMS_AUTO_OUT"
expect_ok "kms-auto-precedence"
AUTO_FILE=$(find "$KMS_AUTO_OUT" -maxdepth 1 -type f -name '*.dump.enc' | head -n 1)
if [ -z "$AUTO_FILE" ] || ! grep -q '^encryption=kms-envelope$' "$AUTO_FILE.meta" || ! grep -q '^kms_key_id=key2$' "$AUTO_FILE.meta"; then
    fail "kms-auto-precedence" "auto did not resolve to kms-envelope with key2" "$(cat "$AUTO_FILE.meta" 2>/dev/null || true)"
fi
assert_tmp_empty "kms-auto-precedence" "$RUN_TMP"
pass "kms-auto-precedence-meta"

# Wrap command failures fail closed with no published artifacts or temp leaks.
KMS_FAIL_OUT="$TMPROOT/kms-wrap-fail"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T101000Z STUB_DUMP_PAYLOAD="kms-wrap-fail" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$KMS_FAIL_OUT" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_FAIL_CMD" --kms-key-id key1
expect_fail_substr "kms-wrap-command-fails" "kms wrap command failed"
if [ -n "$(find "$KMS_FAIL_OUT" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "kms-wrap-command-fails" "artifact left after wrap failure" "$(find "$KMS_FAIL_OUT" -mindepth 1 -print)"
fi
assert_tmp_empty "kms-wrap-command-fails" "$RUN_TMP"
case "$LAST_OUT" in
    *KMS-STDERR-MARKER*) fail "kms-wrap-command-fails" "command stderr leaked into output" "$LAST_OUT" ;;
esac
pass "kms-wrap-command-stderr-suppressed"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T101500Z STUB_DUMP_PAYLOAD="kms-wrap-empty" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$KMS_FAIL_OUT" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_EMPTY_CMD" --kms-key-id key1
expect_fail_substr "kms-wrap-empty-output" "invalid wrapped-key size"
if [ -n "$(find "$KMS_FAIL_OUT" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "kms-wrap-empty-output" "artifact left after empty wrap output"
fi
assert_tmp_empty "kms-wrap-empty-output" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T102000Z STUB_DUMP_PAYLOAD="kms-wrap-big" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$KMS_FAIL_OUT" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_BIG_CMD" --kms-key-id key1
expect_fail_substr "kms-wrap-oversize-output" "invalid wrapped-key size"
assert_tmp_empty "kms-wrap-oversize-output" "$RUN_TMP"

# --- KMS restore -------------------------------------------------------------

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" \
    --kms-key-id key1 --dry-run
expect_ok "restore-kms-dry-run"
assert_contains "restore-kms-dry-run" "$LAST_OUT" "encrypted=yes"
assert_contains "restore-kms-dry-run" "$LAST_OUT" "encryption=kms-envelope"
assert_contains "restore-kms-dry-run" "$LAST_OUT" "kms_key_id=key1"
assert_tmp_empty "restore-kms-dry-run" "$RUN_TMP"
pass "restore-kms-dry-run-clean"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    BACKUP_KMS_UNWRAP_COMMAND="$KMS_UNWRAP_CMD" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" --dry-run
expect_ok "restore-kms-env-unwrap"
assert_tmp_empty "restore-kms-env-unwrap" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" --dry-run
expect_fail_substr "restore-kms-missing-unwrap" "requires --kms-unwrap-command"
assert_tmp_empty "restore-kms-missing-unwrap" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --kms-key-id key2 --dry-run
expect_fail_substr "restore-kms-key-id-mismatch" "kms key id mismatch"
assert_tmp_empty "restore-kms-key-id-mismatch" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --kms-unwrap-command "KMS_KEY_ID=key2 $KMS_DIR/kms_unwrap.sh" --dry-run
expect_fail_substr "restore-kms-wrong-key" "failed to unwrap backup data encryption key"
assert_tmp_empty "restore-kms-wrong-key" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --kms-unwrap-command "$KMS_FAIL_CMD" --dry-run
expect_fail_substr "restore-kms-unwrap-command-fails" "failed to unwrap backup data encryption key"
assert_tmp_empty "restore-kms-unwrap-command-fails" "$RUN_TMP"
case "$LAST_OUT" in
    *KMS-STDERR-MARKER*) fail "restore-kms-unwrap-command-fails" "unwrap stderr leaked" "$LAST_OUT" ;;
esac
pass "restore-kms-unwrap-stderr-suppressed"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --kms-unwrap-command "$KMS_SHORT_CMD" --dry-run
expect_fail_substr "restore-kms-unwrap-short-output" "returned 5 bytes (expected exactly 32)"
assert_tmp_empty "restore-kms-unwrap-short-output" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_LOCAL" \
    --passphrase-file "$KMS_DIR/passphrase.key" --dry-run
expect_fail_substr "restore-kms-rejects-passphrase-option" "--passphrase-file is not valid for kms-envelope"
assert_tmp_empty "restore-kms-rejects-passphrase-option" "$RUN_TMP"

KMS_NEG="$TMPROOT/kms-neg"
mkdir -p "$KMS_NEG"
cp "$KMS_LOCAL" "$KMS_NEG/tampered.dump.enc"
cp "$KMS_LOCAL.sha256" "$KMS_NEG/tampered.dump.enc.sha256"
printf 'x' >> "$KMS_NEG/tampered.dump.enc"
cp "$KMS_LOCAL.meta" "$KMS_NEG/tampered.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_NEG/tampered.dump.enc" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
expect_fail_substr "restore-kms-ciphertext-tamper" "checksum mismatch"
assert_tmp_empty "restore-kms-ciphertext-tamper" "$RUN_TMP"

cp "$KMS_LOCAL" "$KMS_NEG/badwrap.dump.enc"
cp "$KMS_LOCAL.sha256" "$KMS_NEG/badwrap.dump.enc.sha256"
sed 's/^wrapped_dek=.*/wrapped_dek=bm90LWEtd3JhcHBlZC1rZXk=/' "$KMS_LOCAL.meta" \
    > "$KMS_NEG/badwrap.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_NEG/badwrap.dump.enc" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
if [ "$LAST_RC" -eq 0 ]; then
    fail "restore-kms-bad-wrapped-dek" "expected failure"
fi
assert_tmp_empty "restore-kms-bad-wrapped-dek" "$RUN_TMP"
pass "restore-kms-bad-wrapped-dek"

# KMS-envelope authenticated MAC negatives: tampered MAC, tampered metadata,
# tampered kms_key_id fail closed with no temp leftovers.
cp "$KMS_LOCAL" "$KMS_NEG/badmac.dump.enc"
cp "$KMS_LOCAL.sha256" "$KMS_NEG/badmac.dump.enc.sha256"
sed 's/^ciphertext_mac=.*/ciphertext_mac=0000000000000000000000000000000000000000000000000000000000000000/' \
    "$KMS_LOCAL.meta" > "$KMS_NEG/badmac.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_NEG/badmac.dump.enc" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
expect_fail_substr "restore-kms-tampered-mac" "ciphertext MAC verification failed"
assert_tmp_empty "restore-kms-tampered-mac" "$RUN_TMP"

cp "$KMS_LOCAL" "$KMS_NEG/badmeta.dump.enc"
cp "$KMS_LOCAL.sha256" "$KMS_NEG/badmeta.dump.enc.sha256"
sed 's/^database=.*/database=tampered_other_db/' "$KMS_LOCAL.meta" > "$KMS_NEG/badmeta.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_NEG/badmeta.dump.enc" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
expect_fail_substr "restore-kms-tampered-meta" "ciphertext MAC verification failed"
assert_tmp_empty "restore-kms-tampered-meta" "$RUN_TMP"

cp "$KMS_LOCAL" "$KMS_NEG/badkeyid.dump.enc"
cp "$KMS_LOCAL.sha256" "$KMS_NEG/badkeyid.dump.enc.sha256"
sed 's/^kms_key_id=.*/kms_key_id=key2/' "$KMS_LOCAL.meta" > "$KMS_NEG/badkeyid.dump.enc.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$KMS_NEG/badkeyid.dump.enc" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
if [ "$LAST_RC" -eq 0 ]; then
    fail "restore-kms-tampered-key-id" "expected failure" "$LAST_OUT"
fi
assert_tmp_empty "restore-kms-tampered-key-id" "$RUN_TMP"
pass "restore-kms-tampered-key-id"

# --- Rekey -------------------------------------------------------------------

REKEY_TARGET="$TMPROOT/rekey-local"
mkdir -p "$REKEY_TARGET"
REKEY_BASE="appdb_20261223T110000Z.dump.enc"
REKEY_DUMP="$REKEY_TARGET/$REKEY_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T110000Z STUB_ISO=2026-12-23T11:00:00Z \
    STUB_EPOCH=1798023600 STUB_DUMP_PAYLOAD="rekey-payload-w203" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$REKEY_TARGET" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_WRAP_CMD" --kms-key-id key1
expect_ok "rekey-setup-key1"
REKEY_META="$REKEY_DUMP.meta"
ORIG_SHA=$(sha256_of "$REKEY_DUMP")
ORIG_SHA_SIDECAR=$(sha256_of "$REKEY_DUMP.sha256")
ORIG_META_HASH=$(sha256_of "$REKEY_META")
ORIG_WRAPPED=$(sed -n 's/^wrapped_dek=//p' "$REKEY_META" | head -n 1)

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$REKEY_META" --new-key-id key2 --dry-run
expect_ok "rekey-dry-run"
assert_contains "rekey-dry-run" "$LAST_OUT" "old_kms_key_id=key1"
assert_contains "rekey-dry-run" "$LAST_OUT" "new_kms_key_id=key2"
if [ "$(sha256_of "$REKEY_META")" != "$ORIG_META_HASH" ]; then
    fail "rekey-dry-run" "dry-run modified metadata"
fi
assert_tmp_empty "rekey-dry-run" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$REKEY_META" \
    --old-unwrap-command "KMS_KEY_ID=key2 $KMS_DIR/kms_unwrap.sh" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key2
expect_fail_substr "rekey-wrong-old-key" "old kms unwrap command failed"
if [ "$(sha256_of "$REKEY_META")" != "$ORIG_META_HASH" ]; then
    fail "rekey-wrong-old-key" "metadata changed after failed unwrap"
fi
assert_tmp_empty "rekey-wrong-old-key" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$REKEY_META" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_FAIL_CMD" --new-key-id key2
expect_fail_substr "rekey-new-wrap-fails" "new kms wrap command failed"
if [ "$(sha256_of "$REKEY_META")" != "$ORIG_META_HASH" ]; then
    fail "rekey-new-wrap-fails" "metadata changed after failed wrap"
fi
assert_no_partials "rekey-new-wrap-fails" "$REKEY_TARGET"
assert_tmp_empty "rekey-new-wrap-fails" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$REKEY_META" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key2
expect_ok "rekey-success-old-to-new"
if [ "$(sha256_of "$REKEY_DUMP")" != "$ORIG_SHA" ] || [ "$(sha256_of "$REKEY_DUMP.sha256")" != "$ORIG_SHA_SIDECAR" ]; then
    fail "rekey-success-old-to-new" "ciphertext or .sha256 changed during rekey"
fi
if [ "$(sed -n 's/^kms_key_id=//p' "$REKEY_META" | head -n 1)" != "key2" ]; then
    fail "rekey-success-old-to-new" "metadata kms_key_id not updated to key2"
fi
NEW_WRAPPED=$(sed -n 's/^wrapped_dek=//p' "$REKEY_META" | head -n 1)
if [ -z "$NEW_WRAPPED" ] || [ "$NEW_WRAPPED" = "$ORIG_WRAPPED" ]; then
    fail "rekey-success-old-to-new" "wrapped_dek not replaced"
fi
if [ "$(file_mode "$REKEY_META")" != "600" ]; then
    fail "rekey-success-old-to-new" "new metadata mode is $(file_mode "$REKEY_META"), expected 600"
fi
assert_no_partials "rekey-success-old-to-new" "$REKEY_TARGET"
assert_tmp_empty "rekey-success-old-to-new" "$RUN_TMP"
pass "rekey-meta-key-id-updated"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$REKEY_DUMP" \
    --kms-unwrap-command "KMS_KEY_ID=key1 $KMS_DIR/kms_unwrap.sh" --dry-run
expect_fail_substr "rekey-old-key-now-fails" "failed to unwrap backup data encryption key"
assert_tmp_empty "rekey-old-key-now-fails" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$REKEY_DUMP" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --kms-key-id key2 --dry-run
expect_ok "rekey-new-key-restores"
assert_tmp_empty "rekey-new-key-restores" "$RUN_TMP"

# Read-only target metadata policy.
chmod 444 "$REKEY_META"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --backup "$REKEY_DUMP" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key1
expect_fail_substr "rekey-refuses-readonly-meta" "target metadata is read-only"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --backup "$REKEY_DUMP" --force-readonly \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key1
expect_ok "rekey-force-readonly"
if [ "$(file_mode "$REKEY_META")" != "600" ]; then
    fail "rekey-force-readonly" "metadata mode not 600 after forced replace"
fi
assert_tmp_empty "rekey-force-readonly" "$RUN_TMP"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$REKEY_DUMP" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
expect_ok "rekey-key1-restores-again-after-force"
assert_tmp_empty "rekey-key1-restores-again-after-force" "$RUN_TMP"

# --- Immutable offsite mode --------------------------------------------------

IMM_LOCAL="$TMPROOT/imm-local"
IMM_OFF="$TMPROOT/imm-offsite"
IMM_BASE="appdb_20261223T120000Z.dump.enc"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T120000Z STUB_ISO=2026-12-23T12:00:00Z \
    STUB_EPOCH=1798027200 STUB_DUMP_PAYLOAD="immutable-kms-payload-w203" \
    OPENSSL_BIN="$OPENSSL_WRAP" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IMM_LOCAL" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_WRAP_CMD" --kms-key-id key1 \
    --offsite-dir "$IMM_OFF" --offsite-immutable
expect_ok "immutable-offsite-kms-backup"
IMM_OFF_DUMP="$IMM_OFF/$IMM_BASE"
for f in "$IMM_OFF_DUMP" "$IMM_OFF_DUMP.sha256" "$IMM_OFF_DUMP.meta"; do
    if [ ! -s "$f" ]; then
        fail "immutable-offsite-kms-backup" "missing offsite artifact: $f"
    fi
    if [ "$(file_mode "$f")" != "444" ]; then
        fail "immutable-offsite-kms-backup" "offsite file mode is $(file_mode "$f"), expected 444: $f"
    fi
done
if [ "$(file_mode "$IMM_LOCAL/$IMM_BASE")" != "600" ]; then
    fail "immutable-offsite-kms-backup" "local backup mode changed unexpectedly"
fi
IMM_MANIFEST="$IMM_OFF/immutable-manifest.tsv"
if [ ! -s "$IMM_MANIFEST" ]; then
    fail "immutable-offsite-kms-backup" "immutable manifest missing"
fi
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "# format=pgrust-immutable-offsite-manifest-v2"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "$IMM_BASE"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "$(sha256_of "$IMM_OFF_DUMP")"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "kms-envelope"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "key1"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_MANIFEST" "0444"
assert_file_contains "immutable-offsite-kms-backup" "$IMM_OFF/offsite-manifest.tsv" "pgrust-offsite-manifest-v1"
MANIFEST_LINE=$(awk '!/^#/ && NF { print; exit }' "$IMM_MANIFEST")
TAB=$'\t'
IFS="$TAB" read -r m_ts m_base _ _ m_enc m_key m_mode m_mac_alg m_cmac <<< "$MANIFEST_LINE"
if [ -z "$m_ts" ] || [ "$m_base" != "$IMM_BASE" ] || [ "$m_enc" != "kms-envelope" ] || [ "$m_key" != "key1" ] || [ "$m_mode" != "0444" ] || [ "$m_mac_alg" != "hmac-sha256" ] || ! grep -Eq '^[0-9a-f]{64}$' <<< "$m_cmac"; then
    fail "immutable-offsite-kms-backup" "unexpected immutable manifest fields: $MANIFEST_LINE"
fi
assert_no_partials "immutable-offsite-kms-backup" "$IMM_OFF"
assert_tmp_empty "immutable-offsite-kms-backup" "$RUN_TMP"
pass "immutable-offsite-manifest-fields"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$BACKUP" --offsite-verify-immutable --offsite-dir "$IMM_OFF" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD"
expect_ok "immutable-verify-ok"
assert_contains "immutable-verify-ok" "$LAST_OUT" "immutable verify OK: entries=1"
assert_tmp_empty "immutable-verify-ok" "$RUN_TMP"

# Tampered authenticated metadata in immutable offsite fails MAC verification.
IMM_BADMETA="$TMPROOT/imm-verify-badmeta"
cp -R "$IMM_OFF" "$IMM_BADMETA"
chmod 600 "$IMM_BADMETA/$IMM_BASE.meta"
sed 's/^database=.*/database=tampered_other_db/' "$IMM_BADMETA/$IMM_BASE.meta" > "$IMM_BADMETA/$IMM_BASE.meta.tmp"
mv "$IMM_BADMETA/$IMM_BASE.meta.tmp" "$IMM_BADMETA/$IMM_BASE.meta"
chmod 444 "$IMM_BADMETA/$IMM_BASE.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$BACKUP" --offsite-verify-immutable --offsite-dir "$IMM_BADMETA" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD"
expect_fail_substr "immutable-verify-tampered-meta-mac-failed" "ciphertext MAC verification failed"
assert_tmp_empty "immutable-verify-tampered-meta-mac-failed" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$IMM_OFF_DUMP" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" --dry-run
expect_ok "immutable-offsite-restore-from-444"
assert_tmp_empty "immutable-offsite-restore-from-444" "$RUN_TMP"

# Cadence verify-only accepts immutable 0444 KMS-envelope artifacts and
# validates kms-envelope metadata (no restore/key needed in verify-only).
CAD_EPOCH=$(epoch_from_iso "2026-12-23T12:00:00Z") || CAD_EPOCH=1798027200
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$CADENCE" --offsite-dir "$IMM_OFF" --verify-only --require-encryption \
    --kms-unwrap-command "$KMS_UNWRAP_CMD" \
    --max-age-seconds 99999999 --now-epoch "$CAD_EPOCH"
expect_ok "cadence-verify-only-immutable-444"
assert_tmp_empty "cadence-verify-only-immutable-444" "$RUN_TMP"

# Rekey refuses immutable-manifest recorded backups even with --force-readonly.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --backup "$IMM_OFF_DUMP" --force-readonly \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key2
expect_fail_substr "rekey-refuses-immutable-manifest" "immutable-manifest.tsv"
assert_tmp_empty "rekey-refuses-immutable-manifest" "$RUN_TMP"

# Append second immutable set (non-KMS plain to cover key_id=none/encryption=none).
IMM2_LOCAL="$TMPROOT/imm2-local"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T120500Z STUB_ISO=2026-12-23T12:05:00Z \
    STUB_EPOCH=1798027500 STUB_DUMP_PAYLOAD="immutable-plain-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IMM2_LOCAL" \
    --offsite-dir "$IMM_OFF" --offsite-immutable
expect_ok "immutable-append-second-record"
assert_file_contains "immutable-append-second-record" "$IMM_MANIFEST" "appdb_20261223T120500Z.dump"
assert_file_contains "immutable-append-second-record" "$IMM_MANIFEST" "none	none	0444"
if [ "$(grep -c '^[^#].*appdb_' "$IMM_MANIFEST")" -ne 2 ]; then
    fail "immutable-append-second-record" "expected 2 immutable manifest records"
fi
pass "immutable-append-second-record-count"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_OFF" \
    --kms-unwrap-command "$KMS_UNWRAP_CMD"
expect_ok "immutable-verify-two-entries"
assert_contains "immutable-verify-two-entries" "$LAST_OUT" "entries=2"

# Plain deterministic immutable backup supports idempotent republish without
# duplicate manifest records.
IDEM_LOCAL="$TMPROOT/imm-idem-local"
IDEM_OFF="$TMPROOT/imm-idem-offsite"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T121000Z STUB_ISO=2026-12-23T12:10:00Z \
    STUB_EPOCH=1798027800 STUB_DUMP_PAYLOAD="immutable-idem-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IDEM_LOCAL" \
    --offsite-dir "$IDEM_OFF" --offsite-immutable
expect_ok "immutable-idem-first"
IDEM_DUMP="$IDEM_LOCAL/appdb_20261223T121000Z.dump"
rm -f "$IDEM_DUMP" "$IDEM_DUMP.sha256" "$IDEM_DUMP.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T121000Z STUB_ISO=2026-12-23T12:10:00Z \
    STUB_EPOCH=1798027800 STUB_DUMP_PAYLOAD="immutable-idem-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$IDEM_LOCAL" \
    --offsite-dir "$IDEM_OFF" --offsite-immutable
expect_ok "immutable-idem-second"
assert_contains "immutable-idem-second" "$LAST_OUT" "already present and identical"
if [ "$(grep -c '^[^#].*appdb_' "$IDEM_OFF/immutable-manifest.tsv")" -ne 1 ]; then
    fail "immutable-idem-second" "idempotent republish appended a duplicate record"
fi
pass "immutable-idem-no-duplicate"

# Conflicting hash for an existing immutable backup name is refused before
# offsite overwrite.
CONFLICT_LOCAL="$TMPROOT/imm-conflict-local"
rm -f "$IDEM_DUMP" "$IDEM_DUMP.sha256" "$IDEM_DUMP.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T121000Z STUB_ISO=2026-12-23T12:10:00Z \
    STUB_EPOCH=1798027800 STUB_DUMP_PAYLOAD="immutable-DIFFERENT-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$CONFLICT_LOCAL" \
    --offsite-dir "$IDEM_OFF" --offsite-immutable
expect_fail_substr "immutable-conflicting-hash-refused" "conflicting immutable manifest entry"
if [ "$(grep -c '^[^#].*appdb_' "$IDEM_OFF/immutable-manifest.tsv")" -ne 1 ]; then
    fail "immutable-conflicting-hash-refused" "manifest changed after conflict refusal"
fi
assert_tmp_empty "immutable-conflicting-hash-refused" "$RUN_TMP"

# --offsite-chattr succeeds and honestly warns when unavailable/unsupported.
CHATTR_LOCAL="$TMPROOT/chattr-local"
CHATTR_OFF="$TMPROOT/chattr-offsite"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T122000Z STUB_ISO=2026-12-23T12:20:00Z \
    STUB_EPOCH=1798028400 STUB_DUMP_PAYLOAD="chattr-payload" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$CHATTR_LOCAL" \
    --offsite-dir "$CHATTR_OFF" --offsite-immutable --offsite-chattr
expect_ok "immutable-chattr-option"
case "$LAST_OUT" in
    *"chattr"*) ;;
    *) fail "immutable-chattr-option" "expected honest chattr info/warning in output" "$LAST_OUT" ;;
esac
if [ "$(file_mode "$CHATTR_OFF/appdb_20261223T122000Z.dump")" != "444" ]; then
    fail "immutable-chattr-option" "file not 444 after chattr option"
fi
pass "immutable-chattr-honest-output"

# Local prune skips read-only backup objects (and sidecars).
RO_LOCAL="$TMPROOT/readonly-prune-local"
mkdir -p "$RO_LOCAL"
RO_OLD="appdb_20261222T000000Z.dump"
printf 'old-readonly\n' > "$RO_LOCAL/$RO_OLD"
printf 'deadbeef  %s\n' "$RO_OLD" > "$RO_LOCAL/$RO_OLD.sha256"
printf 'old meta\n' > "$RO_LOCAL/$RO_OLD.meta"
chmod 444 "$RO_LOCAL/$RO_OLD" "$RO_LOCAL/$RO_OLD.sha256" "$RO_LOCAL/$RO_OLD.meta"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261223T123000Z STUB_ISO=2026-12-23T12:30:00Z \
    STUB_EPOCH=1798029000 STUB_DUMP_PAYLOAD="readonly-prune-new" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$RO_LOCAL" --keep 1
expect_ok "local-prune-skips-readonly"
assert_contains "local-prune-skips-readonly" "$LAST_OUT" "skipping read-only backup during prune"
if [ ! -f "$RO_LOCAL/$RO_OLD" ] || [ ! -f "$RO_LOCAL/$RO_OLD.sha256" ] || [ ! -f "$RO_LOCAL/$RO_OLD.meta" ]; then
    fail "local-prune-skips-readonly" "read-only backup was pruned"
fi
pass "local-prune-readonly-files-preserved"

# Immutable verify negative cases use disposable copies of the immutable dir.
neg_imm_copy() {
    local dest=$1
    rm -rf "$dest"
    cp -R "$IDEM_OFF" "$dest"
    chmod 600 "$dest/immutable-manifest.tsv" 2>/dev/null || true
}

IMM_NEG1="$TMPROOT/imm-neg-corrupt"
neg_imm_copy "$IMM_NEG1"
chmod 644 "$IMM_NEG1/appdb_20261223T121000Z.dump"
printf 'x' >> "$IMM_NEG1/appdb_20261223T121000Z.dump"
chmod 444 "$IMM_NEG1/appdb_20261223T121000Z.dump"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG1"
expect_fail_substr "immutable-verify-corrupt-hash" "immutable manifest sha256 mismatch"

IMM_NEG2="$TMPROOT/imm-neg-missing-sidecar"
neg_imm_copy "$IMM_NEG2"
chmod 644 "$IMM_NEG2/appdb_20261223T121000Z.dump.sha256"
rm -f "$IMM_NEG2/appdb_20261223T121000Z.dump.sha256"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG2"
expect_fail_substr "immutable-verify-missing-sidecar" "sidecar is missing"

IMM_NEG3="$TMPROOT/imm-neg-writable"
neg_imm_copy "$IMM_NEG3"
chmod 644 "$IMM_NEG3/appdb_20261223T121000Z.dump"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG3"
expect_fail_substr "immutable-verify-write-bits" "write bits"

IMM_NEG4="$TMPROOT/imm-neg-extra"
neg_imm_copy "$IMM_NEG4"
printf 'extra\n' > "$IMM_NEG4/appdb_20261223T121100Z.dump"
chmod 444 "$IMM_NEG4/appdb_20261223T121100Z.dump"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG4"
expect_fail_substr "immutable-verify-unaccounted-backup" "unaccounted backup file"

IMM_NEG5="$TMPROOT/imm-neg-missing-manifest"
neg_imm_copy "$IMM_NEG5"
rm -f "$IMM_NEG5/immutable-manifest.tsv"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG5"
expect_fail_substr "immutable-verify-missing-manifest" "immutable manifest not found"

IMM_NEG6="$TMPROOT/imm-neg-bad-manifest"
neg_imm_copy "$IMM_NEG6"
printf 'garbage-line\n' >> "$IMM_NEG6/immutable-manifest.tsv"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG6"
expect_fail_substr "immutable-verify-malformed-manifest" "invalid immutable manifest record"

IMM_NEG7="$TMPROOT/imm-neg-orphan-sidecar"
neg_imm_copy "$IMM_NEG7"
printf 'orphan\n' > "$IMM_NEG7/appdb_20261223T121100Z.dump.sha256"
chmod 444 "$IMM_NEG7/appdb_20261223T121100Z.dump.sha256"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" \
    --offsite-verify-immutable --offsite-dir "$IMM_NEG7"
expect_fail_substr "immutable-verify-unaccounted-sidecar" "unaccounted sidecar"

# --- W230 independent MAC key with KMS-envelope + rekey ---------------------

MAC_SECRET="W230-kms-independent-mac-key-do-not-leak-0123456789abcdef"
MAC_NEW_SECRET="W230-kms-rotated-mac-key-do-not-leak-fedcba9876543210abcdef"
MAC_KEY="$TMPROOT/w230-mac.key"
MAC_NEW_KEY="$TMPROOT/w230-mac-new.key"
MAC_WRONG_KEY="$TMPROOT/w230-mac-wrong.key"
umask 077
printf '%s' "$MAC_SECRET" > "$MAC_KEY"
printf '%s' "$MAC_NEW_SECRET" > "$MAC_NEW_KEY"
printf '%s' "W230-kms-wrong-mac-key-do-not-leak-1111222233334444" > "$MAC_WRONG_KEY"
chmod 600 "$MAC_KEY" "$MAC_NEW_KEY" "$MAC_WRONG_KEY"
umask 022

MAC_LOCAL="$TMPROOT/w230-kms-ind-local"
MAC_OFF="$TMPROOT/w230-kms-ind-off"
MAC_BASE="appdb_20261224T020000Z.dump.enc"
MAC_FILE="$MAC_LOCAL/$MAC_BASE"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    STUB_TS=20261224T020000Z STUB_ISO=2026-12-24T02:00:00Z \
    STUB_EPOCH=1798077600 STUB_DUMP_PAYLOAD="w230-kms-ind-payload" \
    OPENSSL_BIN="$OPENSSL_WRAP" \
    bash "$BACKUP" "${COMMON_BACKUP_ARGS[@]}" --output-dir "$MAC_LOCAL" \
    --encrypt kms-envelope --kms-wrap-command "$KMS_WRAP_CMD" --kms-key-id key1 \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1 \
    --offsite-dir "$MAC_OFF" --offsite-immutable
expect_ok "w230-kms-backup-independent-mac"
assert_file_contains "w230-kms-backup-independent-mac" "$MAC_FILE.meta" "mac_key_source=independent"
assert_file_contains "w230-kms-backup-independent-mac" "$MAC_FILE.meta" "mac_key_id=mac-key-1"
assert_file_contains "w230-kms-backup-immutable-v3" "$MAC_OFF/immutable-manifest.tsv" "# format=pgrust-immutable-offsite-manifest-v3"
if [ "$(awk -F '\t' '$0 !~ /^#/ && $2 == "'"$MAC_BASE"'" { print $10 "|" $11; exit }' "$MAC_OFF/immutable-manifest.tsv")" != "independent|mac-key-1" ]; then
    fail "w230-kms-backup-immutable-v3" "immutable v3 key source/id wrong"
fi
pass "w230-kms-backup-immutable-v3-fields"
assert_no_secret "w230-kms-backup-no-secret" "$ALL_LOG" "$MAC_LOCAL" "$MAC_OFF"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$MAC_LOCAL" "$MAC_OFF" 2>/dev/null; then
    fail "w230-kms-backup-no-secret" "independent MAC key leaked"
fi
pass "w230-kms-backup-mac-no-leak"

# Independent MAC verification does not need the KMS DEK unwrap command.
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_OFF" --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1
expect_ok "w230-immutable-verify-independent-no-kms-unwrap"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_OFF" --mac-key-file "$MAC_WRONG_KEY" --mac-key-id mac-key-1
expect_fail_substr "w230-immutable-verify-wrong-mac-key" "ciphertext MAC verification failed"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_OFF" --mac-key-file "$MAC_KEY" --mac-key-id wrong-id
expect_fail_substr "w230-immutable-verify-wrong-key-id" "MAC key id mismatch"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_OFF" --kms-unwrap-command "$KMS_UNWRAP_CMD"
expect_fail_substr "w230-immutable-verify-missing-mac-key" "MAC key source mismatch"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1 --dry-run
expect_ok "w230-kms-restore-independent-mac"
assert_contains "w230-kms-restore-independent-mac" "$LAST_OUT" "mac_key_source=independent"
assert_tmp_empty "w230-kms-restore-independent-mac" "$RUN_TMP"

# Rekey preserves/recomputes independent MAC and rotates independent MAC key.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$MAC_FILE.meta" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key2 \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1
expect_ok "w230-rekey-preserve-independent-mac"
assert_file_contains "w230-rekey-preserve-independent-mac" "$MAC_FILE.meta" "mac_key_source=independent"
assert_file_contains "w230-rekey-preserve-independent-mac" "$MAC_FILE.meta" "mac_key_id=mac-key-1"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" --kms-key-id key2 \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1 --dry-run
expect_ok "w230-rekey-preserve-restore"
assert_tmp_empty "w230-rekey-preserve-restore" "$RUN_TMP"

run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$MAC_FILE.meta" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key3 \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1 \
    --new-mac-key-file "$MAC_NEW_KEY" --new-mac-key-id mac-key-2
expect_ok "w230-rekey-rotate-independent-mac"
assert_file_contains "w230-rekey-rotate-independent-mac" "$MAC_FILE.meta" "mac_key_id=mac-key-2"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" --kms-key-id key3 \
    --mac-key-file "$MAC_NEW_KEY" --mac-key-id mac-key-2 --dry-run
expect_ok "w230-rekey-rotated-restore-new-key"
assert_tmp_empty "w230-rekey-rotated-restore-new-key" "$RUN_TMP"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$RESTORE" --pg-bin "$RESTORE_PG_BIN" --dump "$MAC_FILE" \
    --require-checksum --kms-unwrap-command "$KMS_UNWRAP_CMD" --kms-key-id key3 \
    --mac-key-file "$MAC_KEY" --mac-key-id mac-key-1 --dry-run
expect_fail_substr "w230-rekey-rotated-old-key-fails" "MAC key id mismatch"
assert_tmp_empty "w230-rekey-rotated-old-key-fails" "$RUN_TMP"

# Incompatible/missing rekey MAC config is refused.
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$MAC_FILE.meta" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key1
expect_fail_substr "w230-rekey-missing-independent-mac-key" "requires an independent MAC key"
assert_tmp_empty "w230-rekey-missing-independent-mac-key" "$RUN_TMP"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$RUN_TMP" \
    bash "$REKEY" --meta "$REKEY_META" \
    --old-unwrap-command "$KMS_UNWRAP_CMD" \
    --new-wrap-command "$KMS_WRAP_CMD" --new-key-id key1 \
    --new-mac-key-file "$MAC_KEY"
expect_fail_substr "w230-rekey-refuses-derived-to-independent" "refusing to change MAC key source"
assert_tmp_empty "w230-rekey-refuses-derived-to-independent" "$RUN_TMP"

# Tampered immutable metadata mac_key_id fails closed.
MAC_TAMPER="$TMPROOT/w230-imm-tamper-mac-key"
cp -R "$MAC_OFF" "$MAC_TAMPER"
chmod 600 "$MAC_TAMPER/$MAC_BASE.meta"
sed 's/^mac_key_id=.*/mac_key_id=other-id/' "$MAC_TAMPER/$MAC_BASE.meta" > "$MAC_TAMPER/$MAC_BASE.meta.tmp"
mv "$MAC_TAMPER/$MAC_BASE.meta.tmp" "$MAC_TAMPER/$MAC_BASE.meta"
chmod 444 "$MAC_TAMPER/$MAC_BASE.meta"
run_cmd env PATH="$STUB_PATH:$PATH" bash "$BACKUP" --offsite-verify-immutable \
    --offsite-dir "$MAC_TAMPER" --mac-key-file "$MAC_NEW_KEY" --mac-key-id mac-key-2
expect_fail_substr "w230-immutable-tampered-key-id" "MAC key source/id do not match"

# Final secret sweep over logs/argv/generated dirs (DEK is random per run, so
# also ensure passphrase file value never appears anywhere).
assert_no_secret "final-secret-sweep" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG" \
    "$KMS_DIR_OUT" "$KMS_AUTO_OUT" "$KMS_FAIL_OUT" "$REKEY_TARGET" \
    "$IMM_LOCAL" "$IMM_OFF" "$IMM2_LOCAL" "$IDEM_LOCAL" "$IDEM_OFF" \
    "$CONFLICT_LOCAL" "$CHATTR_LOCAL" "$CHATTR_OFF" "$RO_LOCAL" "$KMS_NEG" \
    "$MAC_LOCAL" "$MAC_OFF" "$MAC_TAMPER"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG" \
    "$MAC_LOCAL" "$MAC_OFF" "$MAC_TAMPER" 2>/dev/null; then
    fail "final-secret-sweep" "independent MAC key leaked"
fi
if grep -a -R -Fq -- "$MAC_NEW_SECRET" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG" \
    "$MAC_LOCAL" "$MAC_OFF" "$MAC_TAMPER" 2>/dev/null; then
    fail "final-secret-sweep" "rotated MAC key leaked"
fi
if grep -a -q -- "$DEK_HEX" "$ALL_LOG" "$OPENSSL_ARGV_LOG" "$KMS_ARGV_LOG"; then
    fail "final-secret-sweep" "DEK hex leaked in logs/argv"
fi

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
