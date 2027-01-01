#!/usr/bin/env bash
# Offline tests for scripts/ops/wal_archive_crypt.sh: encrypted WAL archive
# push/fetch/verify, idempotency/conflict refusal, manifest safety, passphrase
# handling, local immutable 0444 offsite mode, offsite fallback and fail-closed
# negatives. No server, Docker, network, or external KMS required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
WAL="$SCRIPT_DIR/wal_archive_crypt.sh"

usage() {
    cat <<'EOF'
Usage: test_wal_archive_crypt.sh [--help]

Run offline tests for scripts/ops/wal_archive_crypt.sh using real OpenSSL and
synthetic WAL fixtures (no server, Docker, network, or external KMS).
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
if [ ! -f "$WAL" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$WAL" >&2
    exit 1
fi
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi

unset WAL_ARCHIVE_DIR WAL_ARCHIVE_MANIFEST_DIR WAL_ARCHIVE_PASSPHRASE_FILE
unset WAL_ARCHIVE_OFFSITE_DIR OPENSSL_BIN
unset WAL_ARCHIVE_MAC_KEY_FILE WAL_ARCHIVE_MAC_KEY_ID WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND WAL_ARCHIVE_MAC_KMS_ENVELOPE_FILE

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-wal-archive-crypt-test.XXXXXX")
cleanup_tmp() {
    set +e
    chmod -R u+rwX "$TMPROOT" 2>/dev/null || true
    rm -rf "$TMPROOT"
}
trap cleanup_tmp EXIT HUP INT TERM
umask 077

PASS_COUNT=0
FAIL_COUNT=0
ALL_LOG="$TMPROOT/test.log"
: > "$ALL_LOG"
LAST_OUT=""
LAST_RC=0
SECRET="W210-test-passphrase-do-not-print-9f3a"
PASS_FILE="$TMPROOT/passphrase.txt"
printf '%s\n' "$SECRET" > "$PASS_FILE"
chmod 600 "$PASS_FILE"
WRONG_PASS="$TMPROOT/wrong-passphrase.txt"
printf 'definitely-not-the-passphrase\n' > "$WRONG_PASS"
chmod 600 "$WRONG_PASS"

SEG1=000000010000000000000001
SEG2=000000010000000000000002
SEG3=000000010000000000000009
HIST=00000002.history
BAK=000000010000000000000001.00000028.backup
PGRC=000000010000000000000001.00802690.pgrc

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
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$1" "expected success, rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$1"
}

expect_fail_substr() {
    local case_name=$1 needle=$2
    if [ "$LAST_RC" -eq 0 ]; then
        fail "$case_name" "expected failure but command succeeded" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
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
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
    esac
    pass "$case_name"
}

assert_file() {
    if [ ! -f "$2" ]; then
        fail "$1" "missing file: $2"
    fi
    pass "$1"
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
    pass "$case_name"
}

assert_eq() {
    local case_name=$1 got=$2 want=$3
    if [ "$got" != "$want" ]; then
        fail "$case_name" "expected '$want', got '$got'"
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

assert_not_contains_file() {
    local case_name=$1 file=$2 needle=$3
    if [ -f "$file" ] && grep -a -Fq -- "$needle" "$file"; then
        fail "$case_name" "unexpected plaintext '$needle' in $file"
    fi
    pass "$case_name"
}

assert_no_secret() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -f "$p" ]; then
            if grep -a -Fq -- "$SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "secret leaked in file: $p"
            fi
        elif [ -d "$p" ]; then
            if grep -a -R -Fq -- "$SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "secret leaked under directory: $p"
            fi
        fi
    done
    pass "$case_name"
}

assert_no_partials() {
    local case_name=$1 dir=$2 found
    found=$(find "$dir" -maxdepth 1 \( -name '*.partial.*' -o -name '*.new.*' -o -name '*.restore.*' \) -print 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "partial/temp files left behind" "$found"
    fi
    pass "$case_name"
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

make_wal_fixture() {
    local path=$1 marker=$2
    {
        printf 'PGWALW210\xd1\x0e\x00\x00'
        printf '%s\n' "$marker"
        head -c 4096 /dev/urandom
    } > "$path"
}

manifest_records() {
    local manifest=$1
    awk 'NF && $0 !~ /^#/ { n++ } END { print n + 0 }' "$manifest"
}

# --- Help and usage/validation errors --------------------------------------

run_cmd bash "$WAL" --help
expect_ok "help"
case "$LAST_OUT" in
    *"Usage:"*"push"*"fetch"*"verify"*) ;;
    *) fail "help-content" "usage text missing subcommands" "$LAST_OUT" ;;
esac
pass "help-content"

run_cmd bash "$WAL"
expect_fail_rc_substr "missing-subcommand" 2 "missing subcommand"

run_cmd bash "$WAL" bogus
expect_fail_rc_substr "unknown-subcommand" 2 "unexpected positional argument"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/nowhere" --source /etc/hosts
expect_fail_rc_substr "push-missing-filename" 2 "requires --filename"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/nowhere" --filename "$SEG1"
expect_fail_rc_substr "push-missing-source" 2 "requires --source"

run_cmd bash "$WAL" push --passphrase-file "$PASS_FILE" --source /etc/hosts --filename "$SEG1"
expect_fail_rc_substr "push-missing-archive-dir" 2 "requires --archive-dir"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --source /etc/hosts --filename "$SEG1" --offsite-prune
expect_fail_rc_substr "offsite-prune-refused" 2 "--offsite-prune is not supported"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --source /etc/hosts --filename "$SEG1" --offsite-chattr
expect_fail_rc_substr "offsite-chattr-requires-immutable" 2 "--offsite-chattr requires --offsite-immutable"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --source /etc/hosts --filename "$SEG1" --offsite-immutable
expect_fail_rc_substr "offsite-immutable-requires-offsite-dir" 2 "--offsite-immutable requires --offsite-dir"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --source /etc/hosts --filename "$SEG1" --kms-wrap-command 'cat'
expect_fail_rc_substr "kms-option-refused" 2 "KMS hook options are not implemented"

run_cmd bash "$WAL" fetch --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$TMPROOT/out/$SEG1" --offsite-dir "$TMPROOT/offx" --offsite-immutable
expect_fail_rc_substr "fetch-rejects-offsite-immutable" 2 "only valid with push or verify"

run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/x" --filename "$SEG1" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "verify-rejects-filename" 2 "not valid with verify"

run_cmd bash "$WAL" push --archive-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE" \
    --source /etc/hosts --filename "$SEG1" --dry-run --target "$TMPROOT/y"
expect_fail_rc_substr "push-rejects-target" 2 "--target is only valid with fetch"

# --- Dry-run and invalid filename/path-traversal negatives -----------------

FIX="$TMPROOT/fixtures"
mkdir -p "$FIX"
make_wal_fixture "$FIX/$SEG1" "segment-one-plaintext-marker"
make_wal_fixture "$FIX/$SEG2" "segment-two-plaintext-marker"
make_wal_fixture "$FIX/$SEG3" "segment-three-plaintext-marker"
printf '1\t0/1000000\tno recovery target specified\n' > "$FIX/$HIST"
printf 'START WAL LOCATION: 0/1000000 (file 000000010000000000000001)\nSTOP WAL LOCATION: 0/2000000 (file 000000010000000000000002)\n' > "$FIX/$BAK"
printf 'PGRC2FMT\x00\x00\x00\x00pgrust-archived-columnar-part-fixture\n' > "$FIX/$PGRC"

ARCH_DRY="$TMPROOT/arch-dry"
OFF_DRY="$TMPROOT/off-dry"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --offsite-dir "$OFF_DRY" \
    --offsite-immutable --dry-run
expect_ok "push-dry-run"
assert_no_path "push-dry-run-writes-nothing" "$ARCH_DRY" "$OFF_DRY"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --check
expect_ok "push-check"
assert_no_path "push-check-writes-nothing" "$ARCH_DRY"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "../$SEG1"
expect_fail_substr "path-traversal-refused" "unsafe WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "sub/$SEG1"
expect_fail_substr "slash-filename-refused" "unsafe WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "${SEG1}.partial"
expect_fail_substr "partial-wal-refused" "partial WAL file"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "not-a-wal-name"
expect_fail_substr "non-wal-filename-refused" "invalid WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "00000001000000000000000a"
expect_fail_substr "lowercase-hex-filename-refused" "invalid WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "0000001.history"
expect_fail_substr "history-8hex-required" "invalid WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "0000000g.history"
expect_fail_substr "history-invalid-hex-refused" "invalid WAL archive filename"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$PGRC" --filename "$PGRC" --dry-run
expect_ok "pgrust-pgrc-push-dry-run-name-accepted"
assert_no_path "pgrust-pgrc-dry-run-writes-nothing" "$ARCH_DRY"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "000000010000000000000001.00802690.PGRC"
expect_fail_substr "pgrust-pgrc-uppercase-extension-refused" "invalid WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "000000010000000000000001.0080269.pgrc"
expect_fail_substr "pgrust-pgrc-8hex-required" "invalid WAL archive filename"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --source "$FIX/$SEG1" --filename "$SEG1"
expect_fail_substr "missing-passphrase-refused" "passphrase encryption is mandatory"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$TMPROOT/no-such-pass" \
    --source "$FIX/$SEG1" --filename "$SEG1"
expect_fail_substr "missing-passphrase-file-refused" "passphrase file does not exist"

EMPTY_PASS="$TMPROOT/empty-pass"
: > "$EMPTY_PASS"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$EMPTY_PASS" \
    --source "$FIX/$SEG1" --filename "$SEG1"
expect_fail_substr "empty-passphrase-refused" "first line is empty"

ln -s "$PASS_FILE" "$TMPROOT/pass-link"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$TMPROOT/pass-link" \
    --source "$FIX/$SEG1" --filename "$SEG1"
expect_fail_substr "symlink-passphrase-refused" "passphrase file is a symlink"

run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$TMPROOT/missing-source" --filename "$SEG1"
expect_fail_substr "missing-source-refused" "WAL source does not exist"

EMPTY_SRC="$TMPROOT/empty-source"
: > "$EMPTY_SRC"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$EMPTY_SRC" --filename "$SEG1"
expect_fail_substr "empty-source-refused" "WAL source is empty"

ln -s "$FIX/$SEG1" "$TMPROOT/src-link"
run_cmd bash "$WAL" push --archive-dir "$ARCH_DRY" --passphrase-file "$PASS_FILE" \
    --source "$TMPROOT/src-link" --filename "$SEG1"
expect_fail_substr "symlink-source-refused" "refusing symlink WAL source"

assert_no_path "failed-pushes-wrote-nothing" "$ARCH_DRY"

# --- Push encrypts, manifest shape, verify ---------------------------------

ARCH1="$TMPROOT/arch1"
OFF1="$TMPROOT/off1"
run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --offsite-dir "$OFF1" --offsite-immutable
expect_ok "push-encrypted-offsite-immutable"
ENC1="$ARCH1/${SEG1}.enc"
MAN1="$ARCH1/wal-archive-manifest.tsv"
assert_file "push-creates-encrypted-object" "$ENC1"
assert_file "push-creates-local-manifest" "$MAN1"
assert_file "push-creates-offsite-object" "$OFF1/${SEG1}.enc"
assert_file "push-creates-offsite-manifest" "$OFF1/wal-archive-manifest.tsv"
assert_file "push-creates-immutable-manifest" "$OFF1/immutable-manifest.tsv"

if cmp -s "$FIX/$SEG1" "$ENC1"; then
    fail "ciphertext-differs-from-plaintext" "encrypted object equals plaintext"
fi
pass "ciphertext-differs-from-plaintext"

if grep -a -Fq "PGWALW210" "$ENC1" || grep -a -Fq "segment-one-plaintext-marker" "$ENC1"; then
    fail "ciphertext-no-raw-wal-header" "plaintext WAL magic/marker visible in ciphertext"
fi
pass "ciphertext-no-raw-wal-header"

assert_file_contains "manifest-format-header" "$MAN1" "# format=pgrust-wal-archive-manifest-v2"
assert_file_contains "manifest-entry-filename" "$MAN1" "$SEG1"
assert_file_contains "manifest-entry-stored-name" "$MAN1" "${SEG1}.enc"
assert_file_contains "manifest-entry-encryption" "$MAN1" "openssl-aes-256-cbc"
assert_file_contains "manifest-entry-key-id" "$MAN1" "none"
assert_file_contains "manifest-entry-status" "$MAN1" "verified"
assert_file_contains "manifest-entry-mac-alg" "$MAN1" "hmac-sha256"
if ! awk -F '\t' '!/^#/ && NF { if ($11 != "hmac-sha256" || length($12) != 64 || $12 !~ /^[0-9a-f]+$/) exit 1 }' "$MAN1"; then
    fail "manifest-entry-mac" "missing/invalid mac fields in manifest" "$(cat "$MAN1")"
fi
pass "manifest-entry-mac"
assert_eq "manifest-single-record" "$(manifest_records "$MAN1")" "1"
assert_file_contains "immutable-manifest-header" "$OFF1/immutable-manifest.tsv" "# format=pgrust-wal-archive-immutable-manifest-v2"
assert_file_contains "immutable-manifest-mac" "$OFF1/immutable-manifest.tsv" "hmac-sha256"
assert_file_contains "immutable-manifest-mode" "$OFF1/immutable-manifest.tsv" "0444"
assert_eq "offsite-object-mode-0444" "$(file_mode "$OFF1/${SEG1}.enc")" "444"
assert_eq "local-object-mode-0600" "$(file_mode "$ENC1")" "600"
assert_eq "offsite-shas-match" "$(sha256_of "$OFF1/${SEG1}.enc")" "$(sha256_of "$ENC1")"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE"
expect_ok "verify-local-pass"
case "$LAST_OUT" in
    *"entries=1"*) ;;
    *) fail "verify-local-count" "expected entries=1" "$LAST_OUT" ;;
esac
pass "verify-local-count"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --manifest-dir "$ARCH1" --passphrase-file "$PASS_FILE"
expect_ok "verify-local-explicit-manifest-dir"

run_cmd bash "$WAL" --verify-archive --archive-dir "$ARCH1" --offsite-dir "$OFF1" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_ok "verify-offsite-immutable-pass"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --offsite-dir "$OFF1" --passphrase-file "$PASS_FILE"
expect_ok "verify-offsite-auto-detects-immutable"

INPUT_SHA1=$(sha256_of "$FIX/$SEG1")
run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE"
if grep -Fq "$(sha256_of "$ENC1")" <<< "$LAST_OUT"; then
    fail "verify-no-secret-leak-local" "ciphertext hash unexpectedly printed" "$LAST_OUT"
fi
pass "verify-no-secret-leak-local"

# History file push.
run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$HIST" --filename "$HIST"
expect_ok "push-timeline-history"
assert_file "history-encrypted-object" "$ARCH1/${HIST}.enc"
assert_eq "manifest-two-records" "$(manifest_records "$MAN1")" "2"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE"
expect_ok "verify-two-entries"

# PostgreSQL 18 backup history/label files (<24hex>.<8hex>.backup) are also
# passed to archive_command and must be archivable for archiving to progress.
run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$BAK" --filename "$BAK"
expect_ok "push-backup-history-file"
assert_file "backup-history-encrypted-object" "$ARCH1/${BAK}.enc"
assert_eq "manifest-three-records" "$(manifest_records "$MAN1")" "3"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE"
expect_ok "verify-three-entries"

# pgrust 0.4 by-reference columnar archive parts (<24hex>.<8hex>.pgrc) are
# also passed to archive_command/restore_command when pgrust.pgrc_archive_parts
# is on and must archive/fetch/verify as opaque encrypted objects.
run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$PGRC" --filename "$PGRC"
expect_ok "push-pgrust-pgrc-archive-part"
assert_file "pgrust-pgrc-encrypted-object" "$ARCH1/${PGRC}.enc"
assert_eq "manifest-four-records" "$(manifest_records "$MAN1")" "4"

run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE"
expect_ok "verify-four-entries"

# Separate manifest directory.
ARCH_MD="$TMPROOT/arch-manifest-separate"
MAN_MD="$TMPROOT/manifest-separate"
run_cmd bash "$WAL" push --archive-dir "$ARCH_MD" --manifest-dir "$MAN_MD" \
    --passphrase-file "$PASS_FILE" --source "$FIX/$SEG2" --filename "$SEG2"
expect_ok "push-separate-manifest-dir"
assert_file "separate-manifest-exists" "$MAN_MD/wal-archive-manifest.tsv"
assert_no_path "separate-manifest-not-in-archive-dir" "$ARCH_MD/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_MD" --manifest-dir "$MAN_MD" --passphrase-file "$PASS_FILE"
expect_ok "verify-separate-manifest-dir"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_MD" --manifest-dir "$MAN_MD" \
    --passphrase-file "$PASS_FILE" --filename "$SEG2" --target "$TMPROOT/fetch-md/$SEG2"
expect_fail_substr "fetch-separate-manifest-target-parent-missing" "target directory does not exist"
mkdir -p "$TMPROOT/fetch-md"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_MD" --manifest-dir "$MAN_MD" \
    --passphrase-file "$PASS_FILE" --filename "$SEG2" --target "$TMPROOT/fetch-md/$SEG2"
expect_ok "fetch-separate-manifest-dir"

# --- Idempotency and conflict refusal --------------------------------------

ENC1_SHA_BEFORE=$(sha256_of "$ENC1")
run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --offsite-dir "$OFF1" --offsite-immutable
expect_ok "idempotent-repush-local-and-offsite"
assert_eq "idempotent-no-duplicate-manifest" "$(manifest_records "$MAN1")" "4"
assert_eq "idempotent-no-duplicate-offsite-manifest" "$(manifest_records "$OFF1/wal-archive-manifest.tsv")" "1"
assert_eq "idempotent-no-duplicate-immutable-manifest" "$(manifest_records "$OFF1/immutable-manifest.tsv")" "1"
assert_eq "idempotent-same-ciphertext-object" "$(sha256_of "$ENC1")" "$ENC1_SHA_BEFORE"

run_cmd bash "$WAL" push --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG2" --filename "$SEG1"
expect_fail_substr "differing-existing-content-refused" "conflicting existing archive content"

CONFLICT_DIR="$TMPROOT/arch-conflict"
mkdir -p "$CONFLICT_DIR"
printf 'orphan ciphertext bytes\n' > "$CONFLICT_DIR/${SEG1}.enc"
chmod 600 "$CONFLICT_DIR/${SEG1}.enc"
run_cmd bash "$WAL" push --archive-dir "$CONFLICT_DIR" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1"
expect_fail_substr "existing-object-without-manifest-refused" "existing encrypted object without manifest record"

# Offsite conflict: existing differing offsite object with no manifest.
OFF_CONFLICT="$TMPROOT/off-conflict"
mkdir -p "$OFF_CONFLICT"
printf 'different offsite bytes\n' > "$OFF_CONFLICT/${SEG1}.enc"
chmod 444 "$OFF_CONFLICT/${SEG1}.enc"
ARCH_CONFLICT2="$TMPROOT/arch-conflict2"
run_cmd bash "$WAL" push --archive-dir "$ARCH_CONFLICT2" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --offsite-dir "$OFF_CONFLICT" --offsite-immutable
if [ "$LAST_RC" -eq 0 ]; then
    fail "offsite-existing-differing-object-refused" "expected failure" "$LAST_OUT"
fi
case "$LAST_OUT" in
    *"refusing to overwrite existing differing offsite"*|*"conflicting offsite WAL archive manifest"*) ;;
    *) fail "offsite-existing-differing-object-refused" "unexpected error: $LAST_OUT" ;;
esac
pass "offsite-existing-differing-object-refused"

# --- Fetch semantics and negatives -----------------------------------------

OUT1="$TMPROOT/fetch1"
mkdir -p "$OUT1"
run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --manifest-dir "$ARCH1" --offsite-dir "$TMPROOT/off1-does-not-exist" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-offsite-dir-refused" "does not exist or is not a directory"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/$SEG1" --dry-run
expect_ok "fetch-dry-run"
assert_no_path "fetch-dry-run-writes-nothing" "$OUT1/$SEG1"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/$SEG1"
expect_ok "fetch-local-decrypt"
assert_eq "fetch-sha256-matches-original" "$(sha256_of "$OUT1/$SEG1")" "$INPUT_SHA1"
assert_eq "fetch-target-mode-0600" "$(file_mode "$OUT1/$SEG1")" "600"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$HIST" --target "$OUT1/$HIST"
expect_ok "fetch-history"
if ! cmp -s "$FIX/$HIST" "$OUT1/$HIST"; then
    fail "fetch-history-bytes" "history content mismatch"
fi
pass "fetch-history-bytes"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$PGRC" --target "$OUT1/$PGRC"
expect_ok "fetch-pgrust-pgrc-archive-part"
if ! cmp -s "$FIX/$PGRC" "$OUT1/$PGRC"; then
    fail "fetch-pgrust-pgrc-bytes" "pgrust .pgrc archive part content mismatch"
fi
pass "fetch-pgrust-pgrc-bytes"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/$SEG1"
expect_ok "fetch-existing-identical-target-idempotent"

printf 'tampered target bytes\n' > "$OUT1/$SEG3"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/$SEG3"
expect_fail_substr "fetch-existing-differing-target-refused" "refusing to overwrite existing differing target"

ln -s "$OUT1/$SEG1" "$OUT1/target-link"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/target-link"
expect_fail_substr "fetch-symlink-target-refused" "refusing symlink target path"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$WRONG_PASS" \
    --filename "$SEG1" --target "$OUT1/wrong-pass-$SEG1"
expect_fail_substr "fetch-wrong-passphrase-refused" "ciphertext MAC verification failed"
assert_no_path "fetch-wrong-pass-no-target" "$OUT1/wrong-pass-$SEG1"

run_cmd bash "$WAL" fetch --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --filename "$SEG3" --target "$OUT1/$SEG3"
expect_fail_substr "fetch-missing-record-refused" "manifest record not found"

missing_tmp=$(mktemp -d "$TMPROOT/fetch-missing.XXXXXX")
run_cmd bash "$WAL" fetch --archive-dir "$missing_tmp" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/$SEG1"
expect_fail_substr "fetch-missing-archive-dir-manifest-refused" "manifest record not found"

# Corrupt local ciphertext.
ARCH_CORRUPT="$TMPROOT/arch-corrupt"
cp -R "$ARCH1" "$ARCH_CORRUPT"
chmod 600 "$ARCH_CORRUPT/${SEG1}.enc"
printf 'X' | dd of="$ARCH_CORRUPT/${SEG1}.enc" bs=1 seek=10 conv=notrunc 2>/dev/null
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_CORRUPT" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/corrupt-$SEG1"
expect_fail_substr "fetch-corrupt-ciphertext-refused" "ciphertext sha256 mismatch"
assert_no_path "fetch-corrupt-no-target" "$OUT1/corrupt-$SEG1"

# --- Verify fail-closed negatives ------------------------------------------

ARCH_V="$TMPROOT/arch-verify-neg"
OFF_V="$TMPROOT/off-verify-neg"

make_verified_pair() {
    local a=$1 o=$2
    rm -rf "$a" "$o"
    run_cmd bash "$WAL" push --archive-dir "$a" --passphrase-file "$PASS_FILE" \
        --source "$FIX/$SEG1" --filename "$SEG1" --offsite-dir "$o" --offsite-immutable
    expect_ok "setup-verified-pair"
}

make_verified_pair "$ARCH_V" "$OFF_V"

run_cmd bash "$WAL" verify --archive-dir "$ARCH_V"
expect_fail_substr "verify-missing-passphrase-refused" "passphrase encryption is mandatory"

# Corrupt local object.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-corrupt"
chmod 600 "$TMPROOT/arch-neg-corrupt/${SEG1}.enc"
printf 'Z' | dd of="$TMPROOT/arch-neg-corrupt/${SEG1}.enc" bs=1 seek=12 conv=notrunc 2>/dev/null
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-corrupt" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-corrupt-object-failed" "ciphertext sha256 mismatch"

# Missing local object.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-missing"
rm -f "$TMPROOT/arch-neg-missing/${SEG1}.enc"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-missing" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-object-failed" "missing or not a regular readable file"

# Extra local file.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-extra"
printf 'extra\n' > "$TMPROOT/arch-neg-extra/unexpected.bin"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-extra" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-extra-file-failed" "unaccounted file"

# Symlink local object.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-symlink"
mv "$TMPROOT/arch-neg-symlink/${SEG1}.enc" "$TMPROOT/arch-neg-symlink/real.enc"
ln -s real.enc "$TMPROOT/arch-neg-symlink/${SEG1}.enc"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-symlink" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-symlink-object-failed" "is a symlink"

# Tampered local manifest (format header).
cp -R "$ARCH_V" "$TMPROOT/arch-neg-manifest-hdr"
sed '1s/pgrust-wal-archive-manifest-v2/bogus-format-v9/' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-manifest-hdr/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-manifest-hdr" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-manifest-header-failed" "invalid manifest header"

# Tampered local manifest (record hash).
cp -R "$ARCH_V" "$TMPROOT/arch-neg-manifest-hash"
sed 's/openssl-aes-256-cbc/openssl-aes-128-cbc/' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-manifest-hash/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-manifest-hash" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-manifest-record-failed" "unsupported encryption"

# Tampered ciphertext with manifest sha256/bytes updated (no MAC recompute):
# MAC verification must fail closed.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-mac-cipher"
chmod 600 "$TMPROOT/arch-neg-mac-cipher/${SEG1}.enc"
printf 'K' | dd of="$TMPROOT/arch-neg-mac-cipher/${SEG1}.enc" bs=1 seek=14 conv=notrunc 2>/dev/null
new_csha=$(sha256_of "$TMPROOT/arch-neg-mac-cipher/${SEG1}.enc")
new_cbytes=$(wc -c < "$TMPROOT/arch-neg-mac-cipher/${SEG1}.enc" | tr -d ' ')
awk -F '\t' -v OFS='\t' -v sha="$new_csha" -v bytes="$new_cbytes" '!/^#/ && NF { $6=sha; $7=bytes } { print }' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-mac-cipher/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-mac-cipher" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-ciphertext-updated-sha-mac-failed" "ciphertext MAC verification failed"
run_cmd bash "$WAL" fetch --archive-dir "$TMPROOT/arch-neg-mac-cipher" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$OUT1/mac-cipher-$SEG1"
expect_fail_substr "fetch-tampered-ciphertext-updated-sha-mac-failed" "ciphertext MAC verification failed"
assert_no_path "fetch-mac-cipher-no-target" "$OUT1/mac-cipher-$SEG1"

# Tampered stored ciphertext_mac fails closed.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-mac-field"
sed 's/\t[0-9a-f]\{64\}$/\t0000000000000000000000000000000000000000000000000000000000000000/' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-mac-field/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-mac-field" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-mac-field-failed" "ciphertext MAC verification failed"

# Tampered authenticated manifest field (plaintext_sha256) fails MAC closed.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-mac-meta"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $4="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } { print }' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-mac-meta/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-mac-meta" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-meta-field-mac-failed" "ciphertext MAC verification failed"

# Legacy v1 manifest is refused (fail closed, no unauthenticated acceptance).
cp -R "$ARCH_V" "$TMPROOT/arch-neg-legacy-v1"
sed '1s/pgrust-wal-archive-manifest-v2/pgrust-wal-archive-manifest-v1/' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-legacy-v1/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-legacy-v1" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-legacy-v1-manifest-refused" "invalid manifest header"

# Missing ciphertext_mac field in v2 manifest fails closed.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-missing-mac"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $12="none" } { print }' \
    "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-missing-mac/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-missing-mac" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-mac-field-failed" "missing/invalid ciphertext_mac"

# Tampered manifest duplicate record.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-manifest-dup"
grep -v '^#' "$ARCH_V/wal-archive-manifest.tsv" >> "$TMPROOT/arch-neg-manifest-dup/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-manifest-dup" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-duplicate-record-failed" "duplicate WAL archive manifest record"

# Empty manifest (only header) fails closed.
cp -R "$ARCH_V" "$TMPROOT/arch-neg-empty"
grep '^#' "$ARCH_V/wal-archive-manifest.tsv" > "$TMPROOT/arch-neg-empty/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-neg-empty" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-empty-manifest-failed" "has no records"

# Offsite immutable negatives.
cp -R "$OFF_V" "$TMPROOT/off-neg-writable"
chmod 644 "$TMPROOT/off-neg-writable/${SEG1}.enc"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-writable" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-writable-object-failed" "has write bits"

cp -R "$OFF_V" "$TMPROOT/off-neg-missing-imm"
rm -f "$TMPROOT/off-neg-missing-imm/immutable-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-missing-imm" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-missing-immutable-manifest-failed" "immutable WAL archive manifest not found"

cp -R "$OFF_V" "$TMPROOT/off-neg-missing-obj"
chmod 700 "$TMPROOT/off-neg-missing-obj"
chmod 600 "$TMPROOT/off-neg-missing-obj/${SEG1}.enc"
rm -f "$TMPROOT/off-neg-missing-obj/${SEG1}.enc"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-missing-obj" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-missing-object-failed" "missing or not a regular readable file"

cp -R "$OFF_V" "$TMPROOT/off-neg-extra"
printf 'extra offsite\n' > "$TMPROOT/off-neg-extra/extra.bin"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-extra" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-extra-file-failed" "unaccounted file"

cp -R "$OFF_V" "$TMPROOT/off-neg-bad-manifest"
printf 'garbage-line\n' >> "$TMPROOT/off-neg-bad-manifest/immutable-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-bad-manifest" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-tampered-immutable-manifest-failed" "invalid immutable WAL archive manifest record"

cp -R "$OFF_V" "$TMPROOT/off-neg-mismatch"
awk '{ gsub(/openssl-aes-256-cbc/, "openssl-aes-128-cbc"); print }' \
    "$OFF_V/immutable-manifest.tsv" > "$TMPROOT/off-neg-mismatch/immutable-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-mismatch" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-mismatched-immutable-manifest-failed" "unsupported encryption/key_id"

# Tampered immutable mac field must mismatch offsite manifest (fail closed).
cp -R "$OFF_V" "$TMPROOT/off-neg-imm-mac"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $10="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } { print }' \
    "$OFF_V/immutable-manifest.tsv" > "$TMPROOT/off-neg-imm-mac/immutable-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_V" --offsite-dir "$TMPROOT/off-neg-imm-mac" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-immutable-mac-mismatch-failed" "immutable WAL archive manifest does not match offsite manifest"

# Offsite immutable conflict: same filename with different plaintext after
# removing local archive (simulate a different archive dir pushing to same
# immutable offsite).
ARCH_OFF_CONFLICT="$TMPROOT/arch-off-conflict"
run_cmd bash "$WAL" push --archive-dir "$ARCH_OFF_CONFLICT" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG2" --filename "$SEG1" --offsite-dir "$OFF_V" --offsite-immutable
expect_fail_substr "offsite-immutable-conflicting-content-refused" "conflicting immutable WAL archive manifest record"

# --- Offsite fallback fetch ------------------------------------------------

OUT_OFF="$TMPROOT/fetch-offsite"
mkdir -p "$OUT_OFF"
run_cmd bash "$WAL" fetch --archive-dir "$TMPROOT/absent-local" --offsite-dir "$OFF_V" \
    --passphrase-file "$PASS_FILE" --filename "$SEG1" --target "$OUT_OFF/$SEG1"
expect_ok "fetch-offsite-fallback-from-0444"
assert_eq "fetch-offsite-sha256-matches" "$(sha256_of "$OUT_OFF/$SEG1")" "$INPUT_SHA1"

# Local present but corrupt must not silently fall back to offsite.
ARCH_LOCAL_CORRUPT="$TMPROOT/arch-local-corrupt-fallback"
mkdir -p "$ARCH_LOCAL_CORRUPT"
cp "$ARCH_V/wal-archive-manifest.tsv" "$ARCH_LOCAL_CORRUPT/wal-archive-manifest.tsv"
printf 'bad local ciphertext\n' > "$ARCH_LOCAL_CORRUPT/${SEG1}.enc"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_LOCAL_CORRUPT" --offsite-dir "$OFF_V" \
    --passphrase-file "$PASS_FILE" --filename "$SEG1" --target "$OUT_OFF/local-corrupt-$SEG1"
expect_fail_substr "fetch-corrupt-local-not-masked-by-offsite" "ciphertext sha256 mismatch"

# Local manifest record present but local object missing: offsite fallback works.
ARCH_LOCAL_GONE="$TMPROOT/arch-local-gone"
mkdir -p "$ARCH_LOCAL_GONE"
cp "$ARCH_V/wal-archive-manifest.tsv" "$ARCH_LOCAL_GONE/wal-archive-manifest.tsv"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_LOCAL_GONE" --offsite-dir "$OFF_V" \
    --passphrase-file "$PASS_FILE" --filename "$SEG1" --target "$OUT_OFF/local-gone-$SEG1"
expect_ok "fetch-offsite-fallback-local-object-missing"
assert_eq "fetch-offsite-fallback-sha" "$(sha256_of "$OUT_OFF/local-gone-$SEG1")" "$INPUT_SHA1"

# --- W230 independent MAC key / KMS hook / v3 manifests --------------------

MAC_SECRET="W230-wal-independent-mac-key-do-not-leak-0123456789abcdef"
MAC_WRONG_SECRET="W230-wal-wrong-mac-key-do-not-leak-fedcba9876543210abcdef"
MAC_KEY="$TMPROOT/wal-mac.key"
MAC_WRONG="$TMPROOT/wal-mac-wrong.key"
MAC_SHORT="$TMPROOT/wal-mac-short.key"
MAC_BADPERM="$TMPROOT/wal-mac-badperm.key"
MAC_LINK="$TMPROOT/wal-mac-link.key"
umask 077
printf '%s' "$MAC_SECRET" > "$MAC_KEY"
printf '%s' "$MAC_WRONG_SECRET" > "$MAC_WRONG"
printf 'short-wal-mac' > "$MAC_SHORT"
chmod 600 "$MAC_KEY" "$MAC_WRONG" "$MAC_SHORT"
printf '%s' "$MAC_SECRET" > "$MAC_BADPERM"
chmod 644 "$MAC_BADPERM"
ln -s "$MAC_KEY" "$MAC_LINK"
umask 022
MAC_KMS_CMD="$TMPROOT/wal-mac-unwrap.sh"
MAC_KMS_LOG="$TMPROOT/wal-mac-kms.log"
: > "$MAC_KMS_LOG"
cat > "$MAC_KMS_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'wal-mac-unwrap key_id=%s argv=%s\\n' "\${MAC_KEY_ID:-}" "\$*" >> "$MAC_KMS_LOG"
cat >/dev/null || true
printf '%s' "$MAC_SECRET"
EOF
chmod 700 "$MAC_KMS_CMD"
MAC_ENV="$TMPROOT/wal-mac-envelope.bin"
printf 'wal-mac-envelope-token' > "$MAC_ENV"
chmod 600 "$MAC_ENV"

ARCH_M="$TMPROOT/arch-mac"
OFF_M="$TMPROOT/off-mac"
run_cmd bash "$WAL" push --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --mac-key-file "$MAC_KEY" \
    --mac-key-id wal-mac-1 --offsite-dir "$OFF_M" --offsite-immutable
expect_ok "w230-push-independent-mac"
MAN_M="$ARCH_M/wal-archive-manifest.tsv"
assert_file_contains "w230-manifest-v3-header" "$MAN_M" "# format=pgrust-wal-archive-manifest-v3"
assert_eq "w230-manifest-v3-fields" "$(awk -F '\t' '!/^#/ && NF { print NF "|" $13 "|" $14; exit }' "$MAN_M")" "14|independent|wal-mac-1"
assert_file_contains "w230-immutable-v3-header" "$OFF_M/immutable-manifest.tsv" "# format=pgrust-wal-archive-immutable-manifest-v3"
assert_eq "w230-immutable-v3-fields" "$(awk -F '\t' '!/^#/ && NF { print NF "|" $11 "|" $12; exit }' "$OFF_M/immutable-manifest.tsv")" "12|independent|wal-mac-1"
assert_no_secret "w230-wal-mac-no-secret" "$ALL_LOG" "$ARCH_M" "$OFF_M"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$ARCH_M" "$OFF_M" 2>/dev/null; then
    fail "w230-wal-mac-no-secret" "WAL MAC key leaked"
fi
pass "w230-wal-mac-no-leak"

run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --offsite-dir "$OFF_M" \
    --offsite-immutable --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_ok "w230-verify-independent-mac-offsite-immutable"
mkdir -p "$TMPROOT/out-mac"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$TMPROOT/out-mac/$SEG1" \
    --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_ok "w230-fetch-independent-mac"
assert_eq "w230-fetch-independent-sha" "$(sha256_of "$TMPROOT/out-mac/$SEG1")" "$INPUT_SHA1"

# Negatives: missing/wrong/mismatched key source/id, tampered manifest/key.
run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE"
expect_fail_substr "w230-verify-missing-independent-key" "MAC key source mismatch"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_WRONG" --mac-key-id wal-mac-1
expect_fail_substr "w230-verify-wrong-independent-key" "ciphertext MAC verification failed"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id wrong-id
expect_fail_substr "w230-verify-wrong-key-id" "MAC key id mismatch"
run_cmd bash "$WAL" verify --archive-dir "$ARCH1" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY"
expect_fail_substr "w230-verify-derived-with-independent-key" "MAC key source mismatch"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$TMPROOT/out-mac/wrong-$SEG1" \
    --mac-key-file "$MAC_WRONG" --mac-key-id wal-mac-1
expect_fail_substr "w230-fetch-wrong-independent-key" "ciphertext MAC verification failed"
assert_no_path "w230-fetch-wrong-no-target" "$TMPROOT/out-mac/wrong-$SEG1"

# W241: independent MAC key authenticates ciphertext independently of the
# passphrase; verify does not decrypt, while fetch fails closed at decryption.
run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --passphrase-file "$WRONG_PASS" \
    --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_ok "w241-wal-verify-wrong-passphrase-independent-mac-no-decrypt"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_M" --passphrase-file "$WRONG_PASS" \
    --filename "$SEG1" --target "$TMPROOT/out-mac/wrong-pass-$SEG1" \
    --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_fail_substr "w241-wal-fetch-wrong-passphrase-independent-mac" "OpenSSL decryption failed"
assert_no_path "w241-wal-fetch-wrong-passphrase-no-target" "$TMPROOT/out-mac/wrong-pass-$SEG1"
run_cmd bash "$WAL" fetch --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --filename "$SEG1" --target "$TMPROOT/out-mac/missing-key-$SEG1"
expect_fail_substr "w241-wal-fetch-missing-independent-key" "MAC key source mismatch"
assert_no_path "w241-wal-fetch-missing-key-no-target" "$TMPROOT/out-mac/missing-key-$SEG1"

cp -R "$ARCH_M" "$TMPROOT/arch-mac-tamper-id"
sed 's/\twal-mac-1$/\tother-id/' "$ARCH_M/wal-archive-manifest.tsv" > "$TMPROOT/arch-mac-tamper-id/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-mac-tamper-id" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_fail_substr "w230-verify-tampered-key-id" "MAC key id mismatch"
cp -R "$ARCH_M" "$TMPROOT/arch-mac-tamper-source"
sed 's/\tindependent\twal-mac-1$/\tderived\tnone/' "$ARCH_M/wal-archive-manifest.tsv" > "$TMPROOT/arch-mac-tamper-source/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-mac-tamper-source" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_fail_substr "w230-verify-tampered-source" "MAC key source mismatch"
cp -R "$ARCH_M" "$TMPROOT/arch-mac-tamper-mac"
chmod 600 "$TMPROOT/arch-mac-tamper-mac/${SEG1}.enc"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die "open"; seek($f, 20, 0); read($f, my $b, 1) == 1 or die "read"; seek($f, 20, 0); print $f chr(ord($b) ^ 1); close($f);' \
    "$TMPROOT/arch-mac-tamper-mac/${SEG1}.enc"
ncsha=$(sha256_of "$TMPROOT/arch-mac-tamper-mac/${SEG1}.enc")
awk -F '\t' -v OFS='\t' -v sha="$ncsha" '!/^#/ && NF { $6=sha } { print }' \
    "$ARCH_M/wal-archive-manifest.tsv" > "$TMPROOT/arch-mac-tamper-mac/wal-archive-manifest.tsv"
run_cmd bash "$WAL" verify --archive-dir "$TMPROOT/arch-mac-tamper-mac" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1
expect_fail_substr "w230-verify-tampered-ciphertext" "ciphertext MAC verification failed"

# W241: tampered immutable v3 offsite manifest fails cross-check while 0444
# object modes are preserved.
cp -a "$OFF_M" "$TMPROOT/off-mac-tamper-imm"
chmod u+w "$TMPROOT/off-mac-tamper-imm/immutable-manifest.tsv"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $11="derived"; $12="none" } { print }' \
    "$TMPROOT/off-mac-tamper-imm/immutable-manifest.tsv" > "$TMPROOT/off-mac-tamper-imm/immutable-manifest.tsv.tmp"
mv "$TMPROOT/off-mac-tamper-imm/immutable-manifest.tsv.tmp" "$TMPROOT/off-mac-tamper-imm/immutable-manifest.tsv"
assert_eq "w241-wal-tamper-imm-object-mode" "$(file_mode "$TMPROOT/off-mac-tamper-imm/$SEG1.enc")" "444"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_M" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id wal-mac-1 \
    --offsite-dir "$TMPROOT/off-mac-tamper-imm" --offsite-immutable
expect_fail_substr "w241-wal-tampered-immutable-v3-manifest" "does not match offsite manifest"

# Key-file policy validation.
run_cmd bash "$WAL" push --archive-dir "$TMPROOT/arch-mac-badperm" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --mac-key-file "$MAC_BADPERM" --dry-run
expect_fail_substr "w230-mac-key-0644-refused" "permissions are 644"
run_cmd bash "$WAL" push --archive-dir "$TMPROOT/arch-mac-link" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --mac-key-file "$MAC_LINK" --dry-run
expect_fail_substr "w230-mac-key-symlink-refused" "is a symlink"
run_cmd bash "$WAL" push --archive-dir "$TMPROOT/arch-mac-short" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" --mac-key-file "$MAC_SHORT" --dry-run
expect_fail_substr "w230-mac-key-short-refused" "too short"

# KMS/HSM MAC-key unwrap hook.
ARCH_KMS="$TMPROOT/arch-mac-kms"
run_cmd bash "$WAL" push --archive-dir "$ARCH_KMS" --passphrase-file "$PASS_FILE" \
    --source "$FIX/$SEG1" --filename "$SEG1" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-kms-envelope-file "$MAC_ENV" \
    --mac-key-id kms-wal-mac-1
expect_ok "w230-push-kms-mac-hook"
assert_file_contains "w230-push-kms-mac-hook-manifest" "$ARCH_KMS/wal-archive-manifest.tsv" "kms-wal-mac-1"
assert_file_contains "w230-push-kms-mac-hook-id" "$MAC_KMS_LOG" "key_id=kms-wal-mac-1"
run_cmd bash "$WAL" verify --archive-dir "$ARCH_KMS" --passphrase-file "$PASS_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-kms-envelope-file "$MAC_ENV" \
    --mac-key-id kms-wal-mac-1
expect_ok "w230-verify-kms-mac-hook"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$MAC_KMS_LOG" "$ARCH_KMS" "$ARCH_M" "$OFF_M" 2>/dev/null; then
    fail "w230-wal-mac-kms-no-leak" "MAC key leaked in KMS hook artifacts/logs"
fi
pass "w230-wal-mac-kms-no-leak"

# --- No temp/partial leftovers and secret sweep ----------------------------

assert_no_partials "no-partials-arch1" "$ARCH1"
assert_no_partials "no-partials-off1" "$OFF1"
assert_no_partials "no-partials-out1" "$OUT1"
assert_no_partials "w230-no-partials-arch-mac" "$ARCH_M"
assert_no_partials "w230-no-partials-off-mac" "$OFF_M"
assert_no_secret "secret-not-in-logs" "$ALL_LOG"
assert_no_secret "secret-not-in-archives" "$ARCH1" "$OFF1" "$ARCH_MD" "$MAN_MD" "$OUT1" "$OUT_OFF" "$ARCH_M" "$OFF_M" "$ARCH_KMS"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
