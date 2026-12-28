#!/usr/bin/env bash
# Offline tests for scripts/ops/basebackup_crypt.sh: encrypted basebackup
# backup/restore/verify, manifest and offsite immutable mode, passphrase
# handling, tar traversal refusal, cleanup and fail-closed negatives. Uses
# fake pg_basebackup/pg_verifybackup stubs and real OpenSSL/tar; no server,
# Docker, network, or external KMS required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
BB="$SCRIPT_DIR/basebackup_crypt.sh"
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"

usage() {
    cat <<'EOF'
Usage: test_basebackup_crypt.sh [--help]

Run offline tests for scripts/ops/basebackup_crypt.sh using stub PostgreSQL 18
binaries, synthetic fixtures, tar, and real OpenSSL (no server/Docker/network).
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
if [ ! -f "$BB" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$BB" >&2
    exit 1
fi
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi

unset PG_BIN PGHOST PGPORT PGUSER PGPASSWORD PGPASSFILE PGDATABASE
unset BASEBACKUP_DIR BASEBACKUP_LABEL BASEBACKUP_PASSPHRASE_FILE
unset BASEBACKUP_OFFSITE_DIR BASEBACKUP_OFFSITE_IMMUTABLE BASEBACKUP_OFFSITE_CHATTR
unset BASEBACKUP_CHECKPOINT BASEBACKUP_WAL_METHOD OPENSSL_BIN
unset BASEBACKUP_MAC_KEY_FILE BASEBACKUP_MAC_KEY_ID BASEBACKUP_MAC_KMS_UNWRAP_COMMAND BASEBACKUP_MAC_KMS_ENVELOPE_FILE

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-basebackup-crypt-test.XXXXXX")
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
SECRET="W214-test-passphrase-do-not-print-7c2e"
CONN_PASSWORD="W214-conn-password-do-not-print-91bd"
MARKER="W214-plaintext-marker-secret-row"

PASS_FILE="$TMPROOT/passphrase.txt"
printf '%s\n' "$SECRET" > "$PASS_FILE"
chmod 600 "$PASS_FILE"
PASS_FILE_400="$TMPROOT/passphrase-400.txt"
printf '%s\n' "$SECRET" > "$PASS_FILE_400"
chmod 400 "$PASS_FILE_400"
WRONG_PASS="$TMPROOT/wrong-passphrase.txt"
printf 'definitely-not-the-passphrase\n' > "$WRONG_PASS"
chmod 600 "$WRONG_PASS"
EMPTY_PASS="$TMPROOT/empty-passphrase.txt"
: > "$EMPTY_PASS"
chmod 600 "$EMPTY_PASS"
BADPERM_PASS="$TMPROOT/badperm-passphrase.txt"
printf '%s\n' "$SECRET" > "$BADPERM_PASS"
chmod 644 "$BADPERM_PASS"
BADPERM_PASS2="$TMPROOT/badperm2-passphrase.txt"
printf '%s\n' "$SECRET" > "$BADPERM_PASS2"
chmod 640 "$BADPERM_PASS2"
PASSWORD_FILE="$TMPROOT/pgpass-password.txt"
printf '%s\n' "$CONN_PASSWORD" > "$PASSWORD_FILE"
chmod 600 "$PASSWORD_FILE"

mkdir -p "$TMPROOT/tmp" "$TMPROOT/fakebin"
export TMPDIR="$TMPROOT/tmp"
export PG_BIN="$TMPROOT/fakebin"
export FAKE_ARGV_LOG="$TMPROOT/fake-argv.log"
: > "$FAKE_ARGV_LOG"
export FAKE_VERIFY_LOG="$TMPROOT/fake-verify.log"
: > "$FAKE_VERIFY_LOG"
export FAKE_ENV_LOG="$TMPROOT/fake-env.log"
: > "$FAKE_ENV_LOG"
export FAKE_PLAINTEXT_MARKER="$MARKER"

cat > "$TMPROOT/fakebin/pg_basebackup" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    printf 'pg_basebackup (PostgreSQL) 18.0\n'
    exit 0
fi
if [ -n "${FAKE_ARGV_LOG:-}" ]; then
    printf '%s\n' "$*" >> "$FAKE_ARGV_LOG"
fi
if [ -n "${FAKE_ENV_LOG:-}" ]; then
    printf 'ENV PGHOST=%s PGPORT=%s PGUSER=%s PGPASSFILE=%s PGSSLMODE=%s PGSSLROOTCERT=%s\n' \
        "${PGHOST:-}" "${PGPORT:-}" "${PGUSER:-}" "${PGPASSFILE:-}" "${PGSSLMODE:-}" "${PGSSLROOTCERT:-}" >> "$FAKE_ENV_LOG"
fi
if [ "${FAKE_PG_BASEBACKUP_FAIL:-0}" = 1 ]; then
    printf 'fake pg_basebackup failure\n' >&2
    exit 1
fi
d=""
label=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -D) d=$2; shift 2 ;;
        -D*) d=${1#-D}; shift ;;
        -l) label=$2; shift 2 ;;
        -l*) label=${1#-l}; shift ;;
        *) shift ;;
    esac
done
[ -n "$d" ] || { printf 'stub: missing -D\n' >&2; exit 2; }
mkdir -p "$d/base/1" "$d/pg_tblspc" "$d/global"
printf '18\n' > "$d/PG_VERSION"
{
    printf 'START WAL LOCATION: 0/1000000 (file 000000010000000000000001)\n'
    printf 'CHECKPOINT LOCATION: 0/1000000\n'
    printf 'BACKUP METHOD: streamed\n'
    printf 'BACKUP FROM: primary\n'
    printf 'START TIME: 2026-12-28 00:00:00 UTC\n'
    printf 'LABEL: %s\n' "$label"
    printf 'START TIMELINE: 1\n'
} > "$d/backup_label"
printf '{"PostgreSQL-Backup-Manifest-Version": 1}\n' > "$d/backup_manifest"
printf '%s\n' "${FAKE_PLAINTEXT_MARKER:-plaintext-marker}" > "$d/base/1/12345"
printf 'control-bytes\n' > "$d/global/pg_control"
if [ "${FAKE_PGRUST_COLUMNAR:-0}" = 1 ]; then
    mkdir -p "$d/base/5/pgrc_16401"
    printf 'PRCM pgrust columnar manifest fixture\n' > "$d/base/5/pgrc_16401/manifest-1.pgrcm"
    printf 'PGRC2FMT pgrust columnar part fixture\n' > "$d/base/5/pgrc_16401/part-0.pgrc"
    printf 'pgrc-walgen 1\n' > "$d/base/5/pgrc_16401/WALGEN"
fi
if [ -n "${FAKE_SKIP_FILE:-}" ]; then
    rm -f -- "$d/$FAKE_SKIP_FILE"
fi
if [ "${FAKE_CREATE_SYMLINK:-0}" = 1 ]; then
    ln -s /tmp "$d/pg_tblspc/99999"
fi
exit 0
STUB

cat > "$TMPROOT/fakebin/pg_verifybackup" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    printf 'pg_verifybackup (PostgreSQL) 18.0\n'
    exit 0
fi
dir=""
for a in "$@"; do
    case "$a" in
        --no-parse-wal) ;;
        -*) ;;
        *) dir=$a ;;
    esac
done
if [ -n "${FAKE_VERIFY_LOG:-}" ]; then
    printf '%s\n' "$*" >> "$FAKE_VERIFY_LOG"
fi
if [ "${FAKE_PG_VERIFY_FAIL:-0}" = 1 ]; then
    printf 'fake pg_verifybackup failure\n' >&2
    exit 1
fi
[ -n "$dir" ] || { printf 'stub verify: no dir\n' >&2; exit 2; }
for f in PG_VERSION backup_label backup_manifest; do
    [ -f "$dir/$f" ] || { printf 'stub verify: missing %s\n' "$f" >&2; exit 1; }
done
exit 0
STUB
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMPROOT/fakebin/fail-openssl"
chmod 755 "$TMPROOT/fakebin/pg_basebackup" "$TMPROOT/fakebin/pg_verifybackup" "$TMPROOT/fakebin/fail-openssl"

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

assert_no_workdirs() {
    local case_name=$1 found
    found=$(find "$TMPDIR" -maxdepth 1 \( -name 'pgrust-basebackup-work.*' -o -name 'pgrust-basebackup-restore.*' \) -print 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "plaintext/restore temp workdir left behind" "$found"
    fi
    pass "$case_name"
}

assert_no_partials() {
    local case_name=$1 dir=$2 found
    found=$(find "$dir" -name '*.partial.*' -o -name '*.new.*' -o -name '*.restore.*' 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "partial/staging files left behind" "$found"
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

manifest_records() {
    local manifest=$1
    awk 'NF && $0 !~ /^#/ { n++ } END { print n + 0 }' "$manifest"
}

manifest_field() {
    local manifest=$1 n=$2
    awk -F '\t' -v n="$n" 'NF && $0 !~ /^#/ { print $n; exit }' "$manifest"
}

expected_backup_label() {
    local label=$1
    {
        printf 'START WAL LOCATION: 0/1000000 (file 000000010000000000000001)\n'
        printf 'CHECKPOINT LOCATION: 0/1000000\n'
        printf 'BACKUP METHOD: streamed\n'
        printf 'BACKUP FROM: primary\n'
        printf 'START TIME: 2026-12-28 00:00:00 UTC\n'
        printf 'LABEL: %s\n' "$label"
        printf 'START TIMELINE: 1\n'
    }
}

expected_backup_label_sha() {
    local label=$1 tmp
    tmp=$(mktemp "$TMPROOT/label.XXXXXX")
    expected_backup_label "$label" > "$tmp"
    sha256_of "$tmp"
    rm -f -- "$tmp"
}

write_manifest_fixture() {
    # $1 = label dir, $2 = label, $3 = plaintext sha, $4 = plaintext bytes,
    # $5 = backup_label sha, $6 = ciphertext sha, $7 = ciphertext bytes,
    # $8 = encryption, $9 = key_id, ${10} = status
    local dir=$1 label=$2 psha=$3 pbytes=$4 blsha=$5 csha=$6 cbytes=$7 enc=$8 key=$9 status=${10}
    local data="$dir/basebackup.tar.enc" mac_alg=hmac-sha256 cmac
    mkdir -p "$dir"
    cmac=$(printf 'pgrust-basebackup-mac-v2\nrecorded_at_utc=%s\nbackup_label=%s\nstored_name=%s\nplaintext_tar_sha256=%s\nplaintext_tar_bytes=%s\nbackup_label_sha256=%s\nciphertext_sha256=%s\nciphertext_bytes=%s\nencryption=%s\nkey_id=%s\nstatus=%s\nmac_alg=%s\n' \
        "2026-12-28T00:00:00Z" "$label" "basebackup.tar.enc" "$psha" "$pbytes" "$blsha" "$csha" "$cbytes" "$enc" "$key" "$status" "$mac_alg" \
        | perl "$HMAC_HELPER" --key-file "$PASS_FILE" --key-mode passphrase --data "$data" --context-file -) || exit 1
    {
        printf '# format=pgrust-basebackup-manifest-v2\n'
        printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '2026-12-28T00:00:00Z\t%s\tbasebackup.tar.enc\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$label" "$psha" "$pbytes" "$blsha" "$csha" "$cbytes" "$enc" "$key" "$status" "$mac_alg" "$cmac"
    } > "$dir/basebackup-manifest.tsv"
    chmod 600 "$dir/basebackup-manifest.tsv"
}

# --- Help and usage/validation errors --------------------------------------

run_cmd bash "$BB" --help
expect_ok "help"
case "$LAST_OUT" in
    *"Usage:"*"backup"*"restore"*"verify"*) ;;
    *) fail "help-content" "usage text missing subcommands" "$LAST_OUT" ;;
esac
case "$LAST_OUT" in
    *"PGSSLMODE=verify-full"*"PGSSLROOTCERT"*"PGPASSFILE"*) ;;
    *) fail "help-content" "help missing TLS/SCRAM libpq env note" "$LAST_OUT" ;;
esac
case "$LAST_OUT" in
    *"restore/verify are local-only and ignore inherited"*) ;;
    *) fail "help-content" "help missing restore/verify local-only env note" "$LAST_OUT" ;;
esac
pass "help-content"

run_cmd bash "$BB"
expect_fail_rc_substr "missing-subcommand" 2 "missing subcommand"

run_cmd bash "$BB" bogus
expect_fail_rc_substr "unknown-subcommand" 2 "unexpected positional argument"

run_cmd bash "$BB" backup --label x --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "backup-missing-dir" 2 "requires --backup-dir"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "backup-missing-label" 2 "requires --label"

run_cmd bash "$BB" restore --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "restore-missing-target" 2 "requires --target"

run_cmd bash "$BB" restore --backup-dir "$TMPROOT/x" --target "$TMPROOT/y" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "restore-missing-label" 2 "requires --label"

run_cmd bash "$BB" verify --label x --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "verify-missing-dir" 2 "requires --backup-dir"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --offsite-prune
expect_fail_rc_substr "offsite-prune-refused" 2 "--offsite-prune is not supported"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --prune
expect_fail_rc_substr "prune-refused" 2 "--prune is not supported"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --offsite-chattr
expect_fail_rc_substr "offsite-chattr-requires-immutable" 2 "--offsite-chattr requires --offsite-immutable"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --offsite-immutable
expect_fail_rc_substr "offsite-immutable-requires-dir" 2 "--offsite-immutable requires --offsite-dir"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --kms-wrap-command cat
expect_fail_rc_substr "kms-option-refused" 2 "KMS hook options are not implemented"

run_cmd bash "$BB" restore --backup-dir "$TMPROOT/x" --label x --target "$TMPROOT/y" --passphrase-file "$PASS_FILE" --kms-key-id k
expect_fail_rc_substr "kms-restore-option-refused" 2 "KMS hook options are not implemented"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --checkpoint slow
expect_fail_rc_substr "invalid-checkpoint" 2 "--checkpoint must be fast or spread"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --wal-method stream
expect_fail_rc_substr "wal-method-stream-refused" 2 "--wal-method must be none"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --target "$TMPROOT/y"
expect_fail_rc_substr "backup-rejects-target" 2 "--target is only valid with restore"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --list
expect_fail_rc_substr "backup-rejects-list" 2 "--list is only valid with verify"

run_cmd bash "$BB" restore --backup-dir "$TMPROOT/x" --label x --target "$TMPROOT/y" --passphrase-file "$PASS_FILE" --list
expect_fail_rc_substr "restore-rejects-list" 2 "--list is only valid with verify"

run_cmd bash "$BB" restore --backup-dir "$TMPROOT/x" --label x --target "$TMPROOT/y" --passphrase-file "$PASS_FILE" --host db
expect_fail_rc_substr "restore-rejects-connection" 2 "connection options"

run_cmd bash "$BB" verify --backup-dir "$TMPROOT/x" --host db --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "verify-rejects-connection" 2 "connection options"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/x" --label x --passphrase-file "$PASS_FILE" --port 0
expect_fail_rc_substr "invalid-port" 2 "--port must be between 1 and 65535"

# --- Invalid label/path/symlink negatives ----------------------------------

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "../evil" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-traversal-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "a/b" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-slash-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label ".hidden" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-dotprefix-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label ".." --passphrase-file "$PASS_FILE"
expect_fail_substr "label-dotdot-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "bad label" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-space-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "bad\$label" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-char-refused" "invalid backup label"

LONG_LABEL=$(printf 'a%.0s' $(seq 1 129))
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "$LONG_LABEL" --passphrase-file "$PASS_FILE"
expect_fail_substr "label-too-long-refused" "invalid backup label"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/labels-neg" --label "" --passphrase-file "$PASS_FILE"
expect_fail_rc_substr "label-empty-refused" 2 "requires --label"

assert_no_path "failed-labels-wrote-nothing" "$TMPROOT/labels-neg"

mkdir -p "$TMPROOT/real-backup-root"
ln -s "$TMPROOT/real-backup-root" "$TMPROOT/symlink-backup-root"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/symlink-backup-root" --label x --passphrase-file "$PASS_FILE"
expect_fail_substr "symlink-backup-dir-refused" "backup directory is a symlink"

printf 'not a directory\n' > "$TMPROOT/backup-file"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/backup-file" --label x --passphrase-file "$PASS_FILE"
expect_fail_substr "file-backup-dir-refused" "exists but is not a directory"

mkdir -p "$TMPROOT/root-with-symlink-label"
ln -s "$TMPROOT/elsewhere" "$TMPROOT/root-with-symlink-label/labsym"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/root-with-symlink-label" --label labsym --passphrase-file "$PASS_FILE"
expect_fail_substr "symlink-label-dir-refused" "label directory is a symlink"

# --- Passphrase handling negatives -----------------------------------------

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1
expect_fail_substr "missing-passphrase-option" "passphrase encryption is mandatory"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1 --passphrase-file "$TMPROOT/no-such-pass"
expect_fail_substr "missing-passphrase-file" "passphrase file does not exist"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1 --passphrase-file "$EMPTY_PASS"
expect_fail_substr "empty-passphrase-refused" "first line is empty"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1 --passphrase-file "$BADPERM_PASS"
expect_fail_substr "badperm-passphrase-644-refused" "must be owner-only"

run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1 --passphrase-file "$BADPERM_PASS2"
expect_fail_substr "badperm-passphrase-640-refused" "must be owner-only"

ln -s "$PASS_FILE" "$TMPROOT/symlink-pass"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/pass-neg" --label p1 --passphrase-file "$TMPROOT/symlink-pass"
expect_fail_substr "symlink-passphrase-refused" "passphrase file is a symlink"

assert_no_path "failed-passphrase-wrote-nothing" "$TMPROOT/pass-neg"

# --- Dry-run writes nothing ------------------------------------------------

DRY_B="$TMPROOT/dry-backup"
DRY_O="$TMPROOT/dry-offsite"
run_cmd bash "$BB" backup --backup-dir "$DRY_B" --label dry1 --passphrase-file "$PASS_FILE" \
    --offsite-dir "$DRY_O" --offsite-immutable --dry-run
expect_ok "backup-dry-run"
assert_no_path "backup-dry-run-writes-nothing" "$DRY_B" "$DRY_O"
assert_no_workdirs "backup-dry-run-no-workdirs"

run_cmd bash "$BB" backup --backup-dir "$DRY_B" --label dry1 --passphrase-file "$PASS_FILE" --check
expect_ok "backup-check"
assert_no_path "backup-check-writes-nothing" "$DRY_B"

run_cmd env PG_BIN="$TMPROOT/no-pg-bin" bash "$BB" backup --backup-dir "$DRY_B" --label dry1 --passphrase-file "$PASS_FILE" --dry-run
expect_fail_substr "missing-pg-tool-rejected" "required tool 'pg_basebackup' not found"

# --- Successful backup with offsite (non-immutable) ------------------------

B1="$TMPROOT/backups1"
O1="$TMPROOT/offsite1"
LABEL1=pg18-base-001
run_cmd bash "$BB" backup --backup-dir "$B1" --label "$LABEL1" --passphrase-file "$PASS_FILE" \
    --host "$TMPROOT/sock" --port 5432 --user repl --password-file "$PASSWORD_FILE" \
    --checkpoint spread --wal-method none --offsite-dir "$O1"
expect_ok "backup-basic-offsite"

OBJ1="$B1/$LABEL1/basebackup.tar.enc"
MAN1="$B1/$LABEL1/basebackup-manifest.tsv"
OOBJ1="$O1/$LABEL1/basebackup.tar.enc"
OMAN1="$O1/$LABEL1/basebackup-manifest.tsv"
assert_file "basic-object-exists" "$OBJ1"
assert_file "basic-manifest-exists" "$MAN1"
assert_file "basic-offsite-object-exists" "$OOBJ1"
assert_file "basic-offsite-manifest-exists" "$OMAN1"
assert_eq "basic-object-mode-600" "$(file_mode "$OBJ1")" "600"
assert_eq "basic-manifest-mode-600" "$(file_mode "$MAN1")" "600"
assert_eq "basic-offsite-object-mode-600" "$(file_mode "$OOBJ1")" "600"
assert_eq "basic-offsite-object-same-sha" "$(sha256_of "$OOBJ1")" "$(sha256_of "$OBJ1")"
assert_eq "basic-offsite-manifest-same" "$(sha256_of "$OMAN1")" "$(sha256_of "$MAN1")"

if cmp -s "$OBJ1" "$PASS_FILE"; then
    fail "ciphertext-not-plaintext" "ciphertext equals passphrase file"
fi
pass "ciphertext-not-passphrase"

assert_not_contains_file "ciphertext-no-plaintext-marker" "$OBJ1" "$MARKER"
assert_not_contains_file "ciphertext-no-backup-label" "$OBJ1" "START WAL LOCATION"
assert_not_contains_file "ciphertext-no-pg-version-name" "$OBJ1" "PG_VERSION"
assert_not_contains_file "ciphertext-no-json-manifest" "$OBJ1" "PostgreSQL-Backup-Manifest"
assert_not_contains_file "ciphertext-no-passphrase" "$OBJ1" "$SECRET"
assert_not_contains_file "ciphertext-no-conn-password" "$OBJ1" "$CONN_PASSWORD"

assert_file_contains "manifest-format-header" "$MAN1" "# format=pgrust-basebackup-manifest-v2"
assert_eq "manifest-one-record" "$(manifest_records "$MAN1")" "1"
assert_eq "manifest-field-label" "$(manifest_field "$MAN1" 2)" "$LABEL1"
assert_eq "manifest-field-stored" "$(manifest_field "$MAN1" 3)" "basebackup.tar.enc"
assert_eq "manifest-field-plaintext-bytes-positive" "$([ "$(manifest_field "$MAN1" 5)" -gt 0 ] && echo yes)" "yes"
assert_eq "manifest-field-backup-label-sha" "$(manifest_field "$MAN1" 6)" "$(expected_backup_label_sha "$LABEL1")"
assert_eq "manifest-field-cipher-sha" "$(manifest_field "$MAN1" 7)" "$(sha256_of "$OBJ1")"
assert_eq "manifest-field-cipher-bytes" "$(manifest_field "$MAN1" 8)" "$(wc -c < "$OBJ1" | tr -d ' ')"
assert_eq "manifest-field-encryption" "$(manifest_field "$MAN1" 9)" "openssl-aes-256-cbc"
assert_eq "manifest-field-key-id" "$(manifest_field "$MAN1" 10)" "none"
assert_eq "manifest-field-status" "$(manifest_field "$MAN1" 11)" "verified"
assert_eq "manifest-field-mac-alg" "$(manifest_field "$MAN1" 12)" "hmac-sha256"
if ! grep -Eq '^[0-9a-f]{64}$' <<< "$(manifest_field "$MAN1" 13)"; then
    fail "manifest-field-mac" "invalid ciphertext_mac field" "$(manifest_field "$MAN1" 13)"
fi
pass "manifest-field-mac"
assert_eq "manifest-field-recorded-format" "$(printf '%s' "$(manifest_field "$MAN1" 1)" | grep -Ec '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' || true)" "1"
assert_eq "manifest-fields-13" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print NF; exit }' "$MAN1")" "13"
assert_eq "manifest-no-secret" "$(grep -a -Fq -- "$SECRET" "$MAN1" && echo leaked || echo clean)" "clean"

# Verify that pg_basebackup received bounded non-secret args and password was
# only via environment/file, never argv.
if ! grep -Fq -- "-X none -c spread -l $LABEL1" "$FAKE_ARGV_LOG"; then
    fail "pg-basebackup-args" "stub did not receive expected bounded args" "$(cat "$FAKE_ARGV_LOG")"
fi
pass "pg-basebackup-args"
assert_not_contains_file "argv-no-passphrase" "$FAKE_ARGV_LOG" "$SECRET"
assert_not_contains_file "argv-no-conn-password" "$FAKE_ARGV_LOG" "$CONN_PASSWORD"
assert_no_workdirs "backup-success-no-workdirs"
if [ -n "$(find "$B1" "$O1" \( -name '*.tar' -o -name '*.partial.*' -o -name '*.new.*' \) -print 2>/dev/null)" ]; then
    fail "backup-no-plaintext-tar-or-partials" "unexpected tar/partial in backup/offsite"
fi
pass "backup-no-plaintext-tar-or-partials"

run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --passphrase-file "$PASS_FILE"
expect_ok "verify-basic-local"
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$O1" --passphrase-file "$PASS_FILE"
expect_ok "verify-basic-offsite"
run_cmd bash "$BB" --verify-backup --backup-dir "$B1" --list --passphrase-file "$PASS_FILE"
expect_ok "verify-backup-alias-list"
case "$LAST_OUT" in
    *"verified label=$LABEL1 stored_name=basebackup.tar.enc"*) ;;
    *) fail "verify-list-content" "missing verified label line" "$LAST_OUT" ;;
esac
pass "verify-list-content"
run_cmd bash "$BB" verify --backup-dir "$B1" --offsite-dir "$O1" --passphrase-file "$PASS_FILE"
expect_ok "verify-all-labels-and-offsite"
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --dry-run --passphrase-file "$PASS_FILE"
expect_ok "verify-dry-run"

# Read-only verify must not modify object/manifest.
assert_eq "verify-readonly-object-sha" "$(sha256_of "$OBJ1")" "$(manifest_field "$MAN1" 7)"

# Inherited libpq/TLS source env (PGHOST/PGPORT/PGUSER/PGPASSWORD/PGPASSFILE/
# PGSSLMODE/PGSSLROOTCERT) must not break local verify/restore or leak into
# argv; explicit CLI connection options are still rejected outside backup.
run_cmd env PGHOST=localhost PGPORT=bad-port PGUSER=repl PGPASSWORD="$CONN_PASSWORD" \
    PGPASSFILE="$PASSWORD_FILE" PGSSLMODE=verify-full PGSSLROOTCERT=/nonexistent/ca.crt \
    bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$O1" --passphrase-file "$PASS_FILE"
expect_ok "verify-ignores-inherited-libpq-tls-env"
assert_not_contains_file "verify-ignores-env-no-secret" "$LAST_OUT" "$CONN_PASSWORD"
R_ENV="$TMPROOT/restored-libpq-env"
run_cmd env PGHOST=localhost PGPORT=bad-port PGUSER=repl PGPASSWORD="$CONN_PASSWORD" \
    PGPASSFILE="$PASSWORD_FILE" PGSSLMODE=verify-full PGSSLROOTCERT=/nonexistent/ca.crt \
    bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_ENV" --passphrase-file "$PASS_FILE"
expect_ok "restore-ignores-inherited-libpq-tls-env"
assert_file "restore-libpq-env-pg-version" "$R_ENV/PG_VERSION"
assert_not_contains_file "restore-ignores-env-no-secret" "$LAST_OUT" "$CONN_PASSWORD"
run_cmd env PGHOST=localhost PGPORT=5432 PGUSER=repl PGPASSFILE="$PASSWORD_FILE" \
    PGSSLMODE=verify-full PGSSLROOTCERT=/nonexistent/ca.crt \
    bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$TMPROOT/restored-env-hostarg" \
    --passphrase-file "$PASS_FILE" --host db
expect_fail_rc_substr "restore-inherited-env-still-rejects-explicit-host" 2 "connection options"
run_cmd env PGHOST=localhost PGPORT=0 PGUSER=repl \
    bash "$BB" backup --backup-dir "$TMPROOT/backup-env-badport" --label badport \
    --passphrase-file "$PASS_FILE" --dry-run
expect_fail_rc_substr "backup-env-invalid-port-rejected" 2 "--port must be between 1 and 65535"

# Inherited TLS/SCRAM libpq env must reach pg_basebackup for a TLS source
# (pgrust 0.4 SSL/SCRAM source) without moving credentials into argv.
B_TLS="$TMPROOT/backup-tls-env"
mkdir -p "$B_TLS"
TLS_CA="$TMPROOT/ca.crt"
run_cmd env PGHOST=localhost PGPORT=5432 PGUSER=repl PGPASSFILE="$PASSWORD_FILE" \
    PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
    bash "$BB" backup --backup-dir "$B_TLS" --label tls-env --passphrase-file "$PASS_FILE" \
    --checkpoint fast --wal-method none
expect_ok "backup-passes-inherited-tls-env"
assert_file_contains "backup-tls-env-forwarded" "$FAKE_ENV_LOG" \
    "ENV PGHOST=localhost PGPORT=5432 PGUSER=repl PGPASSFILE=$PASSWORD_FILE PGSSLMODE=verify-full PGSSLROOTCERT=$TLS_CA"
assert_not_contains_file "backup-tls-env-argv-no-conn-pw" "$FAKE_ARGV_LOG" "$CONN_PASSWORD"
assert_file "backup-tls-env-manifest" "$B_TLS/tls-env/basebackup-manifest.tsv"

# --- Backup failure cleanup -------------------------------------------------

B_FAIL="$TMPROOT/backup-fail-root"
run_cmd env FAKE_PG_BASEBACKUP_FAIL=1 bash "$BB" backup --backup-dir "$B_FAIL" --label fail1 --passphrase-file "$PASS_FILE"
expect_fail_substr "pg-basebackup-failure" "pg_basebackup failed"
assert_no_path "pg-basebackup-failure-no-publish" "$B_FAIL"
assert_no_workdirs "pg-basebackup-failure-no-workdirs"

run_cmd env FAKE_PG_VERIFY_FAIL=1 bash "$BB" backup --backup-dir "$B_FAIL" --label fail2 --passphrase-file "$PASS_FILE"
expect_fail_substr "pg-verifybackup-failure" "pg_verifybackup failed"
assert_no_path "pg-verifybackup-failure-no-publish" "$B_FAIL"
assert_no_workdirs "pg-verifybackup-failure-no-workdirs"

run_cmd env FAKE_CREATE_SYMLINK=1 bash "$BB" backup --backup-dir "$B_FAIL" --label fail3 --passphrase-file "$PASS_FILE"
expect_fail_substr "symlink-in-backup-refused" "contains symlinks"
assert_no_path "symlink-in-backup-no-publish" "$B_FAIL"
assert_no_workdirs "symlink-in-backup-no-workdirs"

run_cmd env FAKE_SKIP_FILE=backup_manifest bash "$BB" backup --backup-dir "$B_FAIL" --label fail4 --passphrase-file "$PASS_FILE"
expect_fail_substr "missing-backup-manifest-refused" "missing expected regular non-empty file: backup_manifest"
assert_no_path "missing-backup-manifest-no-publish" "$B_FAIL"
assert_no_workdirs "missing-backup-manifest-no-workdirs"

run_cmd env OPENSSL_BIN="$TMPROOT/fakebin/fail-openssl" bash "$BB" backup --backup-dir "$B_FAIL" --label fail5 --passphrase-file "$PASS_FILE"
expect_fail_substr "openssl-failure-refused" "OpenSSL encryption failed"
assert_no_path "openssl-failure-no-publish" "$B_FAIL"
assert_no_workdirs "openssl-failure-no-workdirs"

# --- Idempotency and conflict refusal --------------------------------------

OBJ1_SHA_BEFORE=$(sha256_of "$OBJ1")
ARGV_LINES_BEFORE=$(wc -l < "$FAKE_ARGV_LOG" | tr -d ' ')
run_cmd env FAKE_PG_BASEBACKUP_FAIL=1 bash "$BB" backup --backup-dir "$B1" --label "$LABEL1" --passphrase-file "$PASS_FILE" \
    --offsite-dir "$O1"
expect_ok "backup-idempotent-existing-label"
case "$LAST_OUT" in
    *"idempotent"*) ;;
    *) fail "backup-idempotent-message" "expected idempotent output" "$LAST_OUT" ;;
esac
pass "backup-idempotent-message"
assert_eq "idempotent-object-sha-unchanged" "$(sha256_of "$OBJ1")" "$OBJ1_SHA_BEFORE"
assert_eq "idempotent-conflict-manifest-count" "$(manifest_records "$MAN1")" "1"
assert_eq "idempotent-offsite-manifest-count" "$(manifest_records "$OMAN1")" "1"
assert_eq "idempotent-did-not-run-pg-basebackup" "$(wc -l < "$FAKE_ARGV_LOG" | tr -d ' ')" "$ARGV_LINES_BEFORE"

run_cmd bash "$BB" backup --backup-dir "$B1" --label "$LABEL1" --passphrase-file "$PASS_FILE" --offsite-dir "$O1" --dry-run
expect_ok "backup-idempotent-dry-run"
assert_no_path "idempotent-dry-run-no-temp" "$B1/.tmp"

# Orphan object without manifest refused.
B_ORPHAN="$TMPROOT/backup-orphan"
mkdir -p "$B_ORPHAN/orphan1"
printf 'orphan bytes\n' > "$B_ORPHAN/orphan1/basebackup.tar.enc"
chmod 600 "$B_ORPHAN/orphan1/basebackup.tar.enc"
run_cmd bash "$BB" backup --backup-dir "$B_ORPHAN" --label orphan1 --passphrase-file "$PASS_FILE"
expect_fail_substr "orphan-label-object-refused" "without manifest (orphan content"

# Corrupt existing manifest/object refused on re-backup.
B_CONFLICT="$TMPROOT/backup-conflict"
cp -R "$B1" "$B_CONFLICT"
chmod 600 "$B_CONFLICT/$LABEL1/basebackup.tar.enc"
printf 'X' | dd of="$B_CONFLICT/$LABEL1/basebackup.tar.enc" bs=1 seek=12 conv=notrunc 2>/dev/null
run_cmd bash "$BB" backup --backup-dir "$B_CONFLICT" --label "$LABEL1" --passphrase-file "$PASS_FILE"
expect_fail_substr "existing-corrupt-label-refused" "ciphertext sha256 mismatch"

# Offsite label with pre-existing content refused for a fresh label.
B_OFF_CONFLICT="$TMPROOT/backup-off-conflict"
O_OFF_CONFLICT="$TMPROOT/offsite-off-conflict"
mkdir -p "$O_OFF_CONFLICT/fresh1"
printf 'existing offsite content\n' > "$O_OFF_CONFLICT/fresh1/other"
run_cmd bash "$BB" backup --backup-dir "$B_OFF_CONFLICT" --label fresh1 --passphrase-file "$PASS_FILE" \
    --offsite-dir "$O_OFF_CONFLICT"
expect_fail_substr "offsite-existing-content-refused" "already has content"
assert_no_path "offsite-conflict-no-local-publish" "$B_OFF_CONFLICT/fresh1"

# Offsite differing object refused on idempotent local backup.
O_CONFLICT_OBJ="$TMPROOT/offsite-conflict-obj"
cp -R "$O1" "$O_CONFLICT_OBJ"
chmod 600 "$O_CONFLICT_OBJ/$LABEL1/basebackup.tar.enc"
printf 'different offsite bytes\n' > "$O_CONFLICT_OBJ/$LABEL1/basebackup.tar.enc"
chmod 600 "$O_CONFLICT_OBJ/$LABEL1/basebackup.tar.enc"
# Keep offsite manifest unchanged so hash mismatch is reported.
run_cmd bash "$BB" backup --backup-dir "$B1" --label "$LABEL1" --passphrase-file "$PASS_FILE" --offsite-dir "$O_CONFLICT_OBJ"
expect_fail_substr "offsite-differing-object-refused" "refusing to overwrite existing differing offsite basebackup object"

# Local/offsite manifest mismatch refused.
O_CONFLICT_MAN="$TMPROOT/offsite-conflict-man"
cp -R "$O1" "$O_CONFLICT_MAN"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $4="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } { print }' \
    "$OMAN1" > "$O_CONFLICT_MAN/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$O_CONFLICT_MAN" --passphrase-file "$PASS_FILE"
expect_fail_substr "local-offsite-manifest-mismatch" "ciphertext MAC verification failed"

# --- Immutable offsite mode ------------------------------------------------

B2="$TMPROOT/backups2"
O2="$TMPROOT/offsite2-immutable"
LABEL2=pg18-imm-002
run_cmd bash "$BB" backup --backup-dir "$B2" --label "$LABEL2" --passphrase-file "$PASS_FILE_400" \
    --offsite-dir "$O2" --offsite-immutable --offsite-chattr
expect_ok "backup-offsite-immutable-chattr"
OBJ2="$B2/$LABEL2/basebackup.tar.enc"
MAN2="$B2/$LABEL2/basebackup-manifest.tsv"
OOBJ2="$O2/$LABEL2/basebackup.tar.enc"
OMAN2="$O2/$LABEL2/basebackup-manifest.tsv"
IMM2="$O2/$LABEL2/immutable-manifest.tsv"
assert_file "immutable-local-object" "$OBJ2"
assert_file "immutable-local-manifest" "$MAN2"
assert_file "immutable-offsite-object" "$OOBJ2"
assert_file "immutable-offsite-manifest" "$OMAN2"
assert_file "immutable-offsite-manifest-file" "$IMM2"
assert_eq "immutable-offsite-object-mode-0444" "$(file_mode "$OOBJ2")" "444"
assert_eq "immutable-local-object-mode-600" "$(file_mode "$OBJ2")" "600"
assert_file_contains "immutable-manifest-header" "$IMM2" "# format=pgrust-basebackup-immutable-manifest-v2"
assert_eq "immutable-manifest-one-record" "$(manifest_records "$IMM2")" "1"
assert_eq "immutable-manifest-fields-10" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print NF; exit }' "$IMM2")" "10"
assert_eq "immutable-manifest-mac-alg" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $9; exit }' "$IMM2")" "hmac-sha256"
assert_eq "immutable-manifest-cmac" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $10; exit }' "$IMM2")" "$(manifest_field "$MAN2" 13)"
assert_eq "immutable-manifest-label" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $2; exit }' "$IMM2")" "$LABEL2"
assert_eq "immutable-manifest-stored" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $3; exit }' "$IMM2")" "basebackup.tar.enc"
assert_eq "immutable-manifest-csha" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $4; exit }' "$IMM2")" "$(sha256_of "$OOBJ2")"
assert_eq "immutable-manifest-mode-0444" "$(awk -F '\t' 'NF && $0 !~ /^#/ { print $8; exit }' "$IMM2")" "0444"
assert_eq "immutable-offsite-manifest-same" "$(sha256_of "$OMAN2")" "$(sha256_of "$MAN2")"

run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$O2" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_ok "verify-immutable-offsite"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$O2" --passphrase-file "$PASS_FILE"
expect_ok "verify-immutable-auto-detect"
run_cmd bash "$BB" verify --backup-dir "$B2" --offsite-dir "$O2" --offsite-immutable --list --passphrase-file "$PASS_FILE"
expect_ok "verify-immutable-all-list"

# Immutable conflict refusal (existing immutable record with different hash).
O_IMM_CONFLICT="$TMPROOT/offsite-imm-conflict"
cp -R "$O2" "$O_IMM_CONFLICT"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $4="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } { print }' \
    "$IMM2" > "$O_IMM_CONFLICT/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" backup --backup-dir "$B2" --label "$LABEL2" --passphrase-file "$PASS_FILE" \
    --offsite-dir "$O_IMM_CONFLICT" --offsite-immutable
expect_fail_substr "immutable-conflicting-record-refused" "conflicting immutable basebackup manifest record"

# Offsite immutable object made writable refused on idempotent publish/verify.
O_WRITABLE="$TMPROOT/offsite-writable"
cp -R "$O2" "$O_WRITABLE"
chmod 644 "$O_WRITABLE/$LABEL2/basebackup.tar.enc"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$O_WRITABLE" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "immutable-writable-verify-refused" "has write bits"
run_cmd bash "$BB" backup --backup-dir "$B2" --label "$LABEL2" --passphrase-file "$PASS_FILE" \
    --offsite-dir "$O_WRITABLE" --offsite-immutable
expect_fail_substr "immutable-writable-publish-refused" "write bits"

# Offsite immutable missing immutable manifest refused when requested.
O_NOIMM="$TMPROOT/offsite-noimm"
cp -R "$O2" "$O_NOIMM"
chmod 600 "$O_NOIMM/$LABEL2/immutable-manifest.tsv"
rm -f "$O_NOIMM/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$O_NOIMM" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "missing-immutable-manifest-refused" "immutable basebackup manifest not found"

# --- Restore success and negatives -----------------------------------------

R1="$TMPROOT/restored1"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R1" --passphrase-file "$PASS_FILE"
expect_ok "restore-basic"
assert_file "restore-pg-version" "$R1/PG_VERSION"
assert_file "restore-backup-label" "$R1/backup_label"
assert_file "restore-backup-manifest" "$R1/backup_manifest"
assert_file "restore-payload" "$R1/base/1/12345"
assert_file_contains "restore-payload-content" "$R1/base/1/12345" "$MARKER"
assert_eq "restore-backup-label-sha" "$(sha256_of "$R1/backup_label")" "$(manifest_field "$MAN1" 6)"
assert_eq "restore-backup-label-content" "$(cat "$R1/backup_label")" "$(expected_backup_label "$LABEL1")"
assert_no_workdirs "restore-success-no-workdirs"
if [ -n "$(find "$R1" -type l -print 2>/dev/null)" ]; then
    fail "restore-no-symlinks" "restored target contains symlinks"
fi
pass "restore-no-symlinks"
if [ -n "$(find "$TMPROOT" -maxdepth 1 -name '.*.restore.*' -print 2>/dev/null)" ]; then
    fail "restore-no-staging-siblings" "staging dir left beside target"
fi
pass "restore-no-staging-siblings"
assert_no_secret "restored-files-no-secret" "$R1"

# pgrust 0.4-flavored source fixture: nested pgrcolumnar files in the base
# backup are encrypted/tarred/verified/restored intact with the same
# backup_label shape (streamed primary backup).
B_PG="$TMPROOT/backups-pgrust"
O_PG="$TMPROOT/offsite-pgrust"
LABEL_PG=pgrust-flavor-001
R_PG="$TMPROOT/restored-pgrust"
run_cmd env FAKE_PGRUST_COLUMNAR=1 bash "$BB" backup --backup-dir "$B_PG" --label "$LABEL_PG" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O_PG" --offsite-immutable
expect_ok "pgrust-flavor-backup-offsite-immutable"
assert_file "pgrust-flavor-object" "$B_PG/$LABEL_PG/basebackup.tar.enc"
assert_eq "pgrust-flavor-offsite-mode-444" "$(file_mode "$O_PG/$LABEL_PG/basebackup.tar.enc")" "444"
assert_eq "pgrust-flavor-backup-label-sha" "$(manifest_field "$B_PG/$LABEL_PG/basebackup-manifest.tsv" 6)" "$(expected_backup_label_sha "$LABEL_PG")"
run_cmd bash "$BB" verify --backup-dir "$B_PG" --label "$LABEL_PG" \
    --offsite-dir "$O_PG" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_ok "pgrust-flavor-verify"
run_cmd bash "$BB" restore --backup-dir "$B_PG" --label "$LABEL_PG" --target "$R_PG" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O_PG" --offsite-immutable
expect_ok "pgrust-flavor-restore"
assert_file_contains "pgrust-flavor-manifest-restored" "$R_PG/base/5/pgrc_16401/manifest-1.pgrcm" "PRCM pgrust columnar manifest fixture"
assert_file_contains "pgrust-flavor-part-restored" "$R_PG/base/5/pgrc_16401/part-0.pgrc" "PGRC2FMT pgrust columnar part fixture"
assert_file_contains "pgrust-flavor-walgen-restored" "$R_PG/base/5/pgrc_16401/WALGEN" "pgrc-walgen 1"
assert_eq "pgrust-flavor-restore-backup-label" "$(cat "$R_PG/backup_label")" "$(expected_backup_label "$LABEL_PG")"
assert_no_secret "pgrust-flavor-no-secret" "$B_PG" "$O_PG" "$R_PG"

# Restore dry-run writes nothing.
R_DRY="$TMPROOT/restored-dry"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_DRY" \
    --passphrase-file "$PASS_FILE" --dry-run
expect_ok "restore-dry-run"
assert_no_path "restore-dry-run-no-target" "$R_DRY"
assert_no_workdirs "restore-dry-run-no-workdirs"

# Restore to existing empty directory succeeds.
R_EMPTY="$TMPROOT/restored-empty"
mkdir -p "$R_EMPTY"
chmod 700 "$R_EMPTY"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_EMPTY" --passphrase-file "$PASS_FILE"
expect_ok "restore-empty-target"
assert_file "restore-empty-target-pg-version" "$R_EMPTY/PG_VERSION"

# Restore target safety refusals.
R_NONEMPTY="$TMPROOT/restored-nonempty"
mkdir -p "$R_NONEMPTY"
printf 'keep me\n' > "$R_NONEMPTY/keep.txt"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_NONEMPTY" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-nonempty-target-refused" "non-empty target directory"
assert_eq "restore-nonempty-target-untouched" "$(cat "$R_NONEMPTY/keep.txt")" "keep me"

ln -s "$R1" "$TMPROOT/restored-symlink-target"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$TMPROOT/restored-symlink-target" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-symlink-target-refused" "symlink restore target"

printf 'target file\n' > "$TMPROOT/restored-file-target"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$TMPROOT/restored-file-target" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-file-target-refused" "non-directory target"

run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$TMPROOT/no-parent/restore" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-missing-parent-refused" "parent directory does not exist"

# Wrong passphrase fails closed and leaves target absent.
R_WRONG="$TMPROOT/restored-wrong"
run_cmd bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_WRONG" --passphrase-file "$WRONG_PASS"
expect_fail_substr "restore-wrong-passphrase-refused" "ciphertext MAC verification failed"
assert_no_path "restore-wrong-passphrase-no-target" "$R_WRONG"
assert_no_workdirs "restore-wrong-passphrase-no-workdirs"

# Restore pg_verifybackup failure leaves target absent and staging removed.
R_VERIFYFAIL="$TMPROOT/restored-verifyfail"
run_cmd env FAKE_PG_VERIFY_FAIL=1 bash "$BB" restore --backup-dir "$B1" --label "$LABEL1" --target "$R_VERIFYFAIL" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-verifybackup-failure-refused" "pg_verifybackup failed"
assert_no_path "restore-verifybackup-failure-no-target" "$R_VERIFYFAIL"
assert_no_workdirs "restore-verifybackup-failure-no-workdirs"
assert_no_partials "restore-verifybackup-failure-no-staging" "$TMPROOT"

# Corrupt local object refused; target absent.
B1_CORRUPT="$TMPROOT/backups1-corrupt"
cp -R "$B1" "$B1_CORRUPT"
chmod 600 "$B1_CORRUPT/$LABEL1/basebackup.tar.enc"
printf 'Z' | dd of="$B1_CORRUPT/$LABEL1/basebackup.tar.enc" bs=1 seek=20 conv=notrunc 2>/dev/null
run_cmd bash "$BB" restore --backup-dir "$B1_CORRUPT" --label "$LABEL1" --target "$TMPROOT/restored-corrupt" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-corrupt-object-refused" "ciphertext sha256/bytes mismatch"
assert_no_path "restore-corrupt-no-target" "$TMPROOT/restored-corrupt"

# Missing local object refused without offsite; absent target.
B1_MISSING="$TMPROOT/backups1-missing"
cp -R "$B1" "$B1_MISSING"
rm -f "$B1_MISSING/$LABEL1/basebackup.tar.enc"
run_cmd bash "$BB" restore --backup-dir "$B1_MISSING" --label "$LABEL1" --target "$TMPROOT/restored-missing" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-missing-object-refused" "not found for label"
assert_no_path "restore-missing-no-target" "$TMPROOT/restored-missing"

# Missing manifest refused.
B1_NOMAN="$TMPROOT/backups1-noman"
cp -R "$B1" "$B1_NOMAN"
rm -f "$B1_NOMAN/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" restore --backup-dir "$B1_NOMAN" --label "$LABEL1" --target "$TMPROOT/restored-noman" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-missing-manifest-refused" "without manifest"
assert_no_path "restore-noman-no-target" "$TMPROOT/restored-noman"

# Tampered manifest (bad ciphertext bytes) refused.
B1_TAMPER="$TMPROOT/backups1-tamper"
cp -R "$B1" "$B1_TAMPER"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $8=$8+1 } { print }' "$MAN1" > "$B1_TAMPER/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" restore --backup-dir "$B1_TAMPER" --label "$LABEL1" --target "$TMPROOT/restored-tamper" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-tampered-ciphertext-bytes-refused" "ciphertext sha256/bytes mismatch"
assert_no_path "restore-tamper-no-target" "$TMPROOT/restored-tamper"

# Tampered backup_label_sha survives extraction hash check? Should fail after
# extraction and leave target absent.
B1_BADSHA="$TMPROOT/backups1-badsha"
cp -R "$B1" "$B1_BADSHA"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $6="cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" } { print }' "$MAN1" > "$B1_BADSHA/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" restore --backup-dir "$B1_BADSHA" --label "$LABEL1" --target "$TMPROOT/restored-badsha" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-backup-label-sha-mismatch-refused" "ciphertext MAC verification failed"
assert_no_path "restore-badsha-no-target" "$TMPROOT/restored-badsha"
assert_no_partials "restore-badsha-no-staging" "$TMPROOT"

# --- Offsite fallback restore semantics ------------------------------------

# Local manifest present, local object missing: verified offsite fallback works.
R_OFF_FALLBACK="$TMPROOT/restored-offsite-fallback"
run_cmd bash "$BB" restore --backup-dir "$B1_MISSING" --label "$LABEL1" --target "$R_OFF_FALLBACK" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O1"
expect_ok "restore-offsite-fallback-local-object-missing"
assert_file "restore-offsite-fallback-pg-version" "$R_OFF_FALLBACK/PG_VERSION"

# Absent local backup dir + offsite works.
R_OFF_ONLY="$TMPROOT/restored-offsite-only"
run_cmd bash "$BB" restore --backup-dir "$TMPROOT/absent-backup-dir" --label "$LABEL1" --target "$R_OFF_ONLY" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O1"
expect_ok "restore-offsite-only"
assert_file "restore-offsite-only-pg-version" "$R_OFF_ONLY/PG_VERSION"

# Present-but-corrupt local object is not masked by offsite fallback.
R_CORRUPT_MASK="$TMPROOT/restored-corrupt-mask"
run_cmd bash "$BB" restore --backup-dir "$B1_CORRUPT" --label "$LABEL1" --target "$R_CORRUPT_MASK" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O1"
expect_fail_substr "restore-corrupt-local-not-masked" "ciphertext sha256/bytes mismatch"
assert_no_path "restore-corrupt-mask-no-target" "$R_CORRUPT_MASK"

# Immutable offsite fallback restore (read-only 0444 object).
B2_MISSING="$TMPROOT/backups2-missing"
cp -R "$B2" "$B2_MISSING"
rm -f "$B2_MISSING/$LABEL2/basebackup.tar.enc"
R_IMM_FALLBACK="$TMPROOT/restored-immutable-fallback"
run_cmd bash "$BB" restore --backup-dir "$B2_MISSING" --label "$LABEL2" --target "$R_IMM_FALLBACK" \
    --passphrase-file "$PASS_FILE_400" --offsite-dir "$O2" --offsite-immutable
expect_ok "restore-immutable-offsite-fallback"
assert_file "restore-immutable-fallback-pg-version" "$R_IMM_FALLBACK/PG_VERSION"

# Offsite fallback corrupt/writable fails closed.
O2_CORRUPT="$TMPROOT/offsite2-corrupt"
cp -R "$O2" "$O2_CORRUPT"
chmod 600 "$O2_CORRUPT/$LABEL2/basebackup.tar.enc"
printf 'Y' | dd of="$O2_CORRUPT/$LABEL2/basebackup.tar.enc" bs=1 seek=20 conv=notrunc 2>/dev/null
chmod 444 "$O2_CORRUPT/$LABEL2/basebackup.tar.enc"
run_cmd bash "$BB" restore --backup-dir "$B2_MISSING" --label "$LABEL2" --target "$TMPROOT/restored-imm-corrupt" \
    --passphrase-file "$PASS_FILE_400" --offsite-dir "$O2_CORRUPT" --offsite-immutable
expect_fail_substr "restore-offsite-corrupt-refused" "ciphertext sha256 mismatch"
assert_no_path "restore-offsite-corrupt-no-target" "$TMPROOT/restored-imm-corrupt"

# Local and offsite manifest disagree during fallback refused.
B1_MISS_O="$TMPROOT/backups1-missing-offsite-mismatch"
cp -R "$B1_MISSING" "$B1_MISS_O"
run_cmd bash "$BB" restore --backup-dir "$B1_MISS_O" --label "$LABEL1" --target "$TMPROOT/restored-off-mismatch" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$O_CONFLICT_MAN"
expect_fail_substr "restore-fallback-manifest-mismatch" "ciphertext MAC verification failed"
assert_no_path "restore-fallback-mismatch-no-target" "$TMPROOT/restored-off-mismatch"

# --- Verify fail-closed negatives ------------------------------------------

# Corrupt/missing/extra/symlink object.
B_V="$TMPROOT/backups-verify-neg"
cp -R "$B1" "$B_V"
cp -R "$B_V" "$TMPROOT/verify-corrupt"
chmod 600 "$TMPROOT/verify-corrupt/$LABEL1/basebackup.tar.enc"
printf 'Q' | dd of="$TMPROOT/verify-corrupt/$LABEL1/basebackup.tar.enc" bs=1 seek=15 conv=notrunc 2>/dev/null
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-corrupt" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-corrupt-object-failed" "ciphertext sha256 mismatch"

cp -R "$B1" "$TMPROOT/verify-missing"
rm -f "$TMPROOT/verify-missing/$LABEL1/basebackup.tar.enc"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-missing" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-object-failed" "missing or not readable"

cp -R "$B1" "$TMPROOT/verify-extra"
printf 'extra\n' > "$TMPROOT/verify-extra/$LABEL1/unexpected.bin"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-extra" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-extra-label-file-failed" "unaccounted file"

cp -R "$B1" "$TMPROOT/verify-extra-root"
printf 'stray\n' > "$TMPROOT/verify-extra-root/stray.txt"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-extra-root" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-extra-root-file-failed" "unexpected non-directory entry"

cp -R "$B1" "$TMPROOT/verify-symlink-obj"
chmod 600 "$TMPROOT/verify-symlink-obj/$LABEL1/basebackup.tar.enc"
mv "$TMPROOT/verify-symlink-obj/$LABEL1/basebackup.tar.enc" "$TMPROOT/outside-real.enc"
ln -s "$TMPROOT/outside-real.enc" "$TMPROOT/verify-symlink-obj/$LABEL1/basebackup.tar.enc"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-symlink-obj" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-symlink-object-failed" "is a symlink"

mkdir -p "$TMPROOT/verify-symlink-label-root/real"
ln -s "$TMPROOT/verify-symlink-label-root/real" "$TMPROOT/verify-symlink-label-root/labsym"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-symlink-label-root" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-symlink-label-failed" "unexpected symlink"

mkdir -p "$TMPROOT/verify-empty-root"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-empty-root" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-empty-root-failed" "no basebackup label directories"

run_cmd bash "$BB" verify --backup-dir "$TMPROOT/no-such-verify-root" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-root-failed" "does not exist or is not a directory"

# Tampered manifests.
cp -R "$B1" "$TMPROOT/verify-bad-header"
sed '1s/pgrust-basebackup-manifest-v2/bogus-format-v9/' "$MAN1" > "$TMPROOT/verify-bad-header/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-header" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-header-failed" "invalid basebackup manifest header"

cp -R "$B1" "$TMPROOT/verify-bad-enc"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $9="openssl-aes-128-cbc" } { print }' "$MAN1" > "$TMPROOT/verify-bad-enc/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-enc" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-encryption-failed" "unsupported encryption"

cp -R "$B1" "$TMPROOT/verify-bad-key"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $10="kms-key" } { print }' "$MAN1" > "$TMPROOT/verify-bad-key/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-key" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-key-id-failed" "unsupported key_id"

# Missing passphrase refuses verify (MAC cannot be recomputed).
run_cmd bash "$BB" verify --backup-dir "$B1"
expect_fail_substr "verify-missing-passphrase-refused" "passphrase encryption is mandatory"

# Tampered ciphertext with manifest sha256/bytes updated fails MAC closed.
cp -R "$B1" "$TMPROOT/verify-mac-cipher"
chmod 600 "$TMPROOT/verify-mac-cipher/$LABEL1/basebackup.tar.enc"
printf 'W' | dd of="$TMPROOT/verify-mac-cipher/$LABEL1/basebackup.tar.enc" bs=1 seek=18 conv=notrunc 2>/dev/null
ncsha=$(sha256_of "$TMPROOT/verify-mac-cipher/$LABEL1/basebackup.tar.enc")
nbytes=$(wc -c < "$TMPROOT/verify-mac-cipher/$LABEL1/basebackup.tar.enc" | tr -d ' ')
awk -F '\t' -v OFS='\t' -v sha="$ncsha" -v bytes="$nbytes" '!/^#/ && NF { $7=sha; $8=bytes } { print }' \
    "$MAN1" > "$TMPROOT/verify-mac-cipher/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-mac-cipher" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-ciphertext-updated-sha-mac-failed" "ciphertext MAC verification failed"
run_cmd bash "$BB" restore --backup-dir "$TMPROOT/verify-mac-cipher" --label "$LABEL1" --target "$TMPROOT/restored-mac-cipher" --passphrase-file "$PASS_FILE"
expect_fail_substr "restore-tampered-ciphertext-updated-sha-mac-failed" "ciphertext MAC verification failed"
assert_no_path "restore-mac-cipher-no-target" "$TMPROOT/restored-mac-cipher"

# Tampered stored ciphertext_mac fails closed.
cp -R "$B1" "$TMPROOT/verify-mac-field"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $13="0000000000000000000000000000000000000000000000000000000000000000" } { print }' \
    "$MAN1" > "$TMPROOT/verify-mac-field/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-mac-field" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-mac-field-failed" "ciphertext MAC verification failed"

# Tampered authenticated metadata (plaintext sha field) fails MAC closed.
cp -R "$B1" "$TMPROOT/verify-mac-meta"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $4="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } { print }' \
    "$MAN1" > "$TMPROOT/verify-mac-meta/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-mac-meta" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-meta-field-mac-failed" "ciphertext MAC verification failed"

# Legacy v1 manifest refused (fail closed, no unauthenticated acceptance).
cp -R "$B1" "$TMPROOT/verify-legacy-v1"
sed '1s/pgrust-basebackup-manifest-v2/pgrust-basebackup-manifest-v1/' "$MAN1" > "$TMPROOT/verify-legacy-v1/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-legacy-v1" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-legacy-v1-refused" "invalid basebackup manifest header"

# Missing/invalid MAC field fails closed.
cp -R "$B1" "$TMPROOT/verify-missing-mac"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $13="none" } { print }' \
    "$MAN1" > "$TMPROOT/verify-missing-mac/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-missing-mac" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-mac-field-failed" "missing/invalid ciphertext_mac"

cp -R "$B1" "$TMPROOT/verify-bad-status"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $11="unverified" } { print }' "$MAN1" > "$TMPROOT/verify-bad-status/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-status" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-status-failed" "invalid status"

cp -R "$B1" "$TMPROOT/verify-bad-stored"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $3="../escape.enc" } { print }' "$MAN1" > "$TMPROOT/verify-bad-stored/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-stored" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-tampered-stored-name-failed" "does not match expected"

cp -R "$B1" "$TMPROOT/verify-zero-bytes"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $5="0" } { print }' "$MAN1" > "$TMPROOT/verify-zero-bytes/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-zero-bytes" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-zero-bytes-failed" "zero byte count"

cp -R "$B1" "$TMPROOT/verify-dup"
grep -v '^#' "$MAN1" >> "$TMPROOT/verify-dup/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-dup" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-duplicate-record-failed" "duplicate/extra records"

cp -R "$B1" "$TMPROOT/verify-empty-manifest"
grep '^#' "$MAN1" > "$TMPROOT/verify-empty-manifest/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-empty-manifest" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-empty-manifest-failed" "exactly one record (found 0)"

cp -R "$B1" "$TMPROOT/verify-bad-label-record"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $2="other-label" } { print }' "$MAN1" > "$TMPROOT/verify-bad-label-record/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-bad-label-record" --label "$LABEL1" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-label-mismatch-failed" "does not match expected"

cp -R "$B1" "$TMPROOT/verify-symlink-manifest"
mv "$TMPROOT/verify-symlink-manifest/$LABEL1/basebackup-manifest.tsv" "$TMPROOT/outside-real-manifest"
ln -s "$TMPROOT/outside-real-manifest" "$TMPROOT/verify-symlink-manifest/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/verify-symlink-manifest" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-symlink-manifest-failed" "is a symlink"

# Offsite verify negatives.
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$TMPROOT/no-such-offsite" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-missing-offsite-dir" "does not exist or is not a directory"

cp -R "$O1" "$TMPROOT/verify-off-extra"
printf 'extra offsite\n' > "$TMPROOT/verify-off-extra/$LABEL1/extra.bin"
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$TMPROOT/verify-off-extra" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-extra-file" "unaccounted file"

cp -R "$O1" "$TMPROOT/verify-off-corrupt"
chmod 600 "$TMPROOT/verify-off-corrupt/$LABEL1/basebackup.tar.enc"
printf 'C' | dd of="$TMPROOT/verify-off-corrupt/$LABEL1/basebackup.tar.enc" bs=1 seek=16 conv=notrunc 2>/dev/null
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$TMPROOT/verify-off-corrupt" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-corrupt-object" "offsite ciphertext sha256 mismatch"

cp -R "$O1" "$TMPROOT/verify-off-missing-man"
rm -f "$TMPROOT/verify-off-missing-man/$LABEL1/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B1" --label "$LABEL1" --offsite-dir "$TMPROOT/verify-off-missing-man" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-missing-manifest" "manifest does not exist"

cp -R "$O1" "$TMPROOT/verify-off-extra-label"
mkdir -p "$TMPROOT/verify-off-extra-label/extra-label"
run_cmd bash "$BB" verify --backup-dir "$B1" --offsite-dir "$TMPROOT/verify-off-extra-label" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-extra-label" "not present in local backup directory"

cp -R "$O1" "$TMPROOT/verify-off-missing-label"
rm -rf "$TMPROOT/verify-off-missing-label/$LABEL1"
run_cmd bash "$BB" verify --backup-dir "$B1" --offsite-dir "$TMPROOT/verify-off-missing-label" --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-offsite-missing-label" "offsite label directory does not exist"

# Immutable negative variants.
cp -R "$O2" "$TMPROOT/verify-imm-bad-header"
sed '1s/pgrust-basebackup-immutable-manifest-v2/bogus/' "$IMM2" > "$TMPROOT/verify-imm-bad-header/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-bad-header" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-bad-header" "invalid immutable basebackup manifest header"

cp -R "$O2" "$TMPROOT/verify-imm-bad-record"
printf 'garbage\n' >> "$TMPROOT/verify-imm-bad-record/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-bad-record" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-bad-record" "invalid immutable basebackup manifest record"

cp -R "$O2" "$TMPROOT/verify-imm-mismatch"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $4="dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd" } { print }' \
    "$IMM2" > "$TMPROOT/verify-imm-mismatch/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-mismatch" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-record-mismatch" "immutable basebackup manifest record does not match"

cp -R "$O2" "$TMPROOT/verify-imm-mac-mismatch"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $10="cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" } { print }' \
    "$IMM2" > "$TMPROOT/verify-imm-mac-mismatch/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-mac-mismatch" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-mac-mismatch" "immutable basebackup manifest record does not match"

cp -R "$O2" "$TMPROOT/verify-imm-writebits"
awk -F '\t' 'BEGIN{OFS="\t"} !/^#/ { $8="0644" } { print }' "$IMM2" > "$TMPROOT/verify-imm-writebits/$LABEL2/immutable-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-writebits" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-record-write-bits" "has write bits"

cp -R "$O2" "$TMPROOT/verify-imm-symlink-obj"
chmod 600 "$TMPROOT/verify-imm-symlink-obj/$LABEL2/basebackup.tar.enc"
mv "$TMPROOT/verify-imm-symlink-obj/$LABEL2/basebackup.tar.enc" "$TMPROOT/outside-imm-real.enc"
ln -s "$TMPROOT/outside-imm-real.enc" "$TMPROOT/verify-imm-symlink-obj/$LABEL2/basebackup.tar.enc"
run_cmd bash "$BB" verify --backup-dir "$B2" --label "$LABEL2" --offsite-dir "$TMPROOT/verify-imm-symlink-obj" --offsite-immutable --passphrase-file "$PASS_FILE"
expect_fail_substr "verify-immutable-symlink-object" "is a symlink"

# --- Tar traversal / symlink member fixtures rejected ----------------------

if command -v python3 >/dev/null 2>&1; then
    make_evil_backup() {
        local case_name=$1 label=$2 kind=$3 dir="$TMPROOT/evil-$1" tarfile="$TMPROOT/evil-$1.tar" encfile
        mkdir -p "$dir/$label"
        python3 - "$tarfile" "$kind" <<'PY'
import io
import sys
import tarfile

path = sys.argv[1]
kind = sys.argv[2]
with tarfile.open(path, "w") as tf:
    if kind == "traversal":
        data = b"escape fixture\n"
        ti = tarfile.TarInfo("../escape")
        ti.size = len(data)
        ti.mode = 0o600
        tf.addfile(ti, io.BytesIO(data))
    elif kind == "symlink":
        ti = tarfile.TarInfo("symlink")
        ti.type = tarfile.SYMTYPE
        ti.linkname = "/etc/passwd"
        ti.mode = 0o777
        tf.addfile(ti)
    elif kind == "absolute":
        data = b"abs fixture\n"
        ti = tarfile.TarInfo("/tmp/evil-abs")
        ti.size = len(data)
        ti.mode = 0o600
        tf.addfile(ti, io.BytesIO(data))
PY
        encfile="$dir/$label/basebackup.tar.enc"
        openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000 -md sha256 \
            -pass "file:$PASS_FILE" -in "$tarfile" -out "$encfile" 2>/dev/null
        chmod 600 "$encfile"
        local psha pbytes csha cbytes blsha
        psha=$(sha256_of "$tarfile")
        pbytes=$(wc -c < "$tarfile" | tr -d ' ')
        csha=$(sha256_of "$encfile")
        cbytes=$(wc -c < "$encfile" | tr -d ' ')
        blsha=$(printf '0%.0s' $(seq 1 64))
        write_manifest_fixture "$dir/$label" "$label" "$psha" "$pbytes" "$blsha" "$csha" "$cbytes" \
            "openssl-aes-256-cbc" "none" "verified"
        rm -f -- "$tarfile"
    }
    make_evil_backup traversal evil-traversal traversal
    run_cmd bash "$BB" restore --backup-dir "$TMPROOT/evil-traversal" --label evil-traversal \
        --target "$TMPROOT/restored-evil-traversal" --passphrase-file "$PASS_FILE"
    expect_fail_substr "restore-tar-traversal-refused" "path traversal refused"
    assert_no_path "restore-tar-traversal-no-target" "$TMPROOT/restored-evil-traversal" "$TMPROOT/escape" "$TMPROOT/tmp/escape"
    assert_no_partials "restore-tar-traversal-no-staging" "$TMPROOT"

    make_evil_backup symlink evil-symlink symlink
    run_cmd bash "$BB" restore --backup-dir "$TMPROOT/evil-symlink" --label evil-symlink \
        --target "$TMPROOT/restored-evil-symlink" --passphrase-file "$PASS_FILE"
    expect_fail_substr "restore-tar-symlink-refused" "unsafe tar member type"
    assert_no_path "restore-tar-symlink-no-target" "$TMPROOT/restored-evil-symlink"
    assert_no_partials "restore-tar-symlink-no-staging" "$TMPROOT"

    make_evil_backup absolute evil-absolute absolute
    run_cmd bash "$BB" restore --backup-dir "$TMPROOT/evil-absolute" --label evil-absolute \
        --target "$TMPROOT/restored-evil-absolute" --passphrase-file "$PASS_FILE"
    expect_fail_substr "restore-tar-absolute-refused" "absolute path refused"
    assert_no_path "restore-tar-absolute-no-target" "$TMPROOT/restored-evil-absolute"
else
    printf 'SKIP tar traversal fixtures (python3 unavailable)\n'
fi

# --- W230 independent MAC key / KMS hook / v3 manifests --------------------

MAC_SECRET="W230-bb-independent-mac-key-do-not-leak-0123456789abcdef"
MAC_WRONG_SECRET="W230-bb-wrong-mac-key-do-not-leak-fedcba9876543210abcdef"
MAC_KEY="$TMPROOT/bb-mac.key"
MAC_WRONG="$TMPROOT/bb-mac-wrong.key"
MAC_SHORT="$TMPROOT/bb-mac-short.key"
MAC_BADPERM="$TMPROOT/bb-mac-badperm.key"
MAC_LINK="$TMPROOT/bb-mac-link.key"
umask 077
printf '%s' "$MAC_SECRET" > "$MAC_KEY"
printf '%s' "$MAC_WRONG_SECRET" > "$MAC_WRONG"
printf 'short-bb-mac' > "$MAC_SHORT"
chmod 600 "$MAC_KEY" "$MAC_WRONG" "$MAC_SHORT"
printf '%s' "$MAC_SECRET" > "$MAC_BADPERM"
chmod 644 "$MAC_BADPERM"
ln -s "$MAC_KEY" "$MAC_LINK"
umask 022
MAC_KMS_CMD="$TMPROOT/bb-mac-unwrap.sh"
MAC_KMS_LOG="$TMPROOT/bb-mac-kms.log"
: > "$MAC_KMS_LOG"
cat > "$MAC_KMS_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'bb-mac-unwrap key_id=%s argv=%s\\n' "\${MAC_KEY_ID:-}" "\$*" >> "$MAC_KMS_LOG"
cat >/dev/null || true
printf '%s' "$MAC_SECRET"
EOF
chmod 700 "$MAC_KMS_CMD"

MAC_BACKUP="$TMPROOT/bb-mac-backup"
MAC_OFFSITE="$TMPROOT/bb-mac-offsite"
MAC_LABEL="w230-mac-001"
run_cmd bash "$BB" backup --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --pg-bin "$PG_BIN" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1 \
    --offsite-dir "$MAC_OFFSITE" --offsite-immutable
expect_ok "w230-bb-backup-independent-mac"
MAC_MAN="$MAC_BACKUP/$MAC_LABEL/basebackup-manifest.tsv"
assert_file_contains "w230-bb-manifest-v3-header" "$MAC_MAN" "# format=pgrust-basebackup-manifest-v3"
assert_eq "w230-bb-manifest-v3-fields" "$(awk -F '\t' '!/^#/ && NF { print NF "|" $14 "|" $15; exit }' "$MAC_MAN")" "15|independent|bb-mac-1"
assert_file_contains "w230-bb-immutable-v3-header" "$MAC_OFFSITE/$MAC_LABEL/immutable-manifest.tsv" "# format=pgrust-basebackup-immutable-manifest-v3"
assert_eq "w230-bb-immutable-v3-fields" "$(awk -F '\t' '!/^#/ && NF { print NF "|" $11 "|" $12; exit }' "$MAC_OFFSITE/$MAC_LABEL/immutable-manifest.tsv")" "12|independent|bb-mac-1"
assert_not_contains_file "w230-bb-mac-not-in-manifest" "$MAC_MAN" "$MAC_SECRET"
assert_no_secret "w230-bb-mac-no-secret" "$ALL_LOG" "$MAC_BACKUP" "$MAC_OFFSITE"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$MAC_BACKUP" "$MAC_OFFSITE" 2>/dev/null; then
    fail "w230-bb-mac-no-secret" "basebackup MAC key leaked"
fi
pass "w230-bb-mac-no-leak"

run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --offsite-dir "$MAC_OFFSITE" \
    --offsite-immutable --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_ok "w230-bb-verify-independent-mac-offsite-immutable"
run_cmd bash "$BB" restore --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --target "$TMPROOT/bb-mac-restored" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_ok "w230-bb-restore-independent-mac"
assert_file "w230-bb-restore-target" "$TMPROOT/bb-mac-restored/PG_VERSION"

# W241: independent MAC key separates ciphertext authentication from the
# passphrase; verify does not decrypt, so verify still authenticates ciphertext
# with a wrong passphrase, while restore fails closed at decryption.
run_cmd env BASEBACKUP_MAC_KEY_FILE="$MAC_KEY" BASEBACKUP_MAC_KEY_ID=bb-mac-1 \
    bash "$BB" verify --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --passphrase-file "$PASS_FILE" --offsite-dir "$MAC_OFFSITE" --offsite-immutable
expect_ok "w241-bb-verify-independent-mac-env"
run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --passphrase-file "$WRONG_PASS" --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1 \
    --offsite-dir "$MAC_OFFSITE" --offsite-immutable
expect_ok "w241-bb-verify-wrong-pass-independent-mac-no-decrypt"
run_cmd bash "$BB" restore --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --target "$TMPROOT/bb-mac-wrong-pass-restored" --passphrase-file "$WRONG_PASS" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_fail_substr "w241-bb-restore-wrong-passphrase-independent-mac" "OpenSSL decryption failed"
assert_no_path "w241-bb-restore-wrong-passphrase-no-target" "$TMPROOT/bb-mac-wrong-pass-restored"
assert_no_workdirs "w241-bb-restore-wrong-passphrase-no-workdirs"
run_cmd bash "$BB" restore --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --target "$TMPROOT/bb-mac-missing-key-restored" --passphrase-file "$PASS_FILE"
expect_fail_substr "w241-bb-restore-missing-independent-key" "MAC key source mismatch"
assert_no_path "w241-bb-restore-missing-key-no-target" "$TMPROOT/bb-mac-missing-key-restored"

run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --passphrase-file "$PASS_FILE"
expect_fail_substr "w230-bb-verify-missing-int-key" "MAC key source mismatch"
run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_WRONG" --mac-key-id bb-mac-1
expect_fail_substr "w230-bb-verify-wrong-int-key" "ciphertext MAC verification failed"
run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id wrong-id
expect_fail_substr "w230-bb-verify-wrong-key-id" "MAC key id mismatch"
run_cmd bash "$BB" verify --backup-dir "$B1" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY"
expect_fail_substr "w230-bb-verify-derived-with-int-key" "MAC key source mismatch"
run_cmd bash "$BB" restore --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --target "$TMPROOT/bb-mac-wrong-restored" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_WRONG" --mac-key-id bb-mac-1
expect_fail_substr "w230-bb-restore-wrong-int-key" "ciphertext MAC verification failed"
assert_no_path "w230-bb-restore-wrong-no-target" "$TMPROOT/bb-mac-wrong-restored"

cp -R "$MAC_BACKUP" "$TMPROOT/bb-mac-tamper-id"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $15="other-id" } { print }' "$MAC_MAN" > "$TMPROOT/bb-mac-tamper-id/$MAC_LABEL/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/bb-mac-tamper-id" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_fail_substr "w230-bb-tampered-key-id" "MAC key id mismatch"
cp -R "$MAC_BACKUP" "$TMPROOT/bb-mac-tamper-src"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $14="derived"; $15="none" } { print }' "$MAC_MAN" > "$TMPROOT/bb-mac-tamper-src/$MAC_LABEL/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/bb-mac-tamper-src" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_fail_substr "w230-bb-tampered-source" "MAC key source mismatch"
cp -R "$MAC_BACKUP" "$TMPROOT/bb-mac-tamper-cipher"
chmod 600 "$TMPROOT/bb-mac-tamper-cipher/$MAC_LABEL/basebackup.tar.enc"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die "open"; seek($f, 16, 0); read($f, my $b, 1) == 1 or die "read"; seek($f, 16, 0); print $f chr(ord($b) ^ 1); close($f);' \
    "$TMPROOT/bb-mac-tamper-cipher/$MAC_LABEL/basebackup.tar.enc"
nsha=$(sha256_of "$TMPROOT/bb-mac-tamper-cipher/$MAC_LABEL/basebackup.tar.enc")
nbytes=$(wc -c < "$TMPROOT/bb-mac-tamper-cipher/$MAC_LABEL/basebackup.tar.enc" | tr -d ' ')
awk -F '\t' -v OFS='\t' -v sha="$nsha" -v bytes="$nbytes" '!/^#/ && NF { $7=sha; $8=bytes } { print }' \
    "$MAC_MAN" > "$TMPROOT/bb-mac-tamper-cipher/$MAC_LABEL/basebackup-manifest.tsv"
run_cmd bash "$BB" verify --backup-dir "$TMPROOT/bb-mac-tamper-cipher" --passphrase-file "$PASS_FILE" \
    --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1
expect_fail_substr "w230-bb-tampered-ciphertext" "ciphertext MAC verification failed"

# W241: tampered immutable v3 manifest fails cross-check while preserving 0444.
cp -a "$MAC_OFFSITE" "$TMPROOT/bb-mac-tamper-imm"
chmod u+w "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/immutable-manifest.tsv"
awk -F '\t' -v OFS='\t' '!/^#/ && NF { $11="derived"; $12="none" } { print }' \
    "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/immutable-manifest.tsv" > "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/immutable-manifest.tsv.tmp"
mv "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/immutable-manifest.tsv.tmp" \
    "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/immutable-manifest.tsv"
assert_eq "w241-bb-tamper-imm-object-mode" "$(file_mode "$TMPROOT/bb-mac-tamper-imm/$MAC_LABEL/basebackup.tar.enc")" "444"
run_cmd bash "$BB" verify --backup-dir "$MAC_BACKUP" --label "$MAC_LABEL" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_KEY" --mac-key-id bb-mac-1 \
    --offsite-dir "$TMPROOT/bb-mac-tamper-imm" --offsite-immutable
expect_fail_substr "w241-bb-tampered-immutable-v3-manifest" "does not match offsite manifest"

# Key-file policy validation.
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/bb-mac-badperm" --label p --pg-bin "$PG_BIN" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_BADPERM" --dry-run
expect_fail_substr "w230-bb-mac-key-0644-refused" "permissions are 644"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/bb-mac-link" --label p --pg-bin "$PG_BIN" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_LINK" --dry-run
expect_fail_substr "w230-bb-mac-key-symlink-refused" "is a symlink"
run_cmd bash "$BB" backup --backup-dir "$TMPROOT/bb-mac-short" --label p --pg-bin "$PG_BIN" \
    --passphrase-file "$PASS_FILE" --mac-key-file "$MAC_SHORT" --dry-run
expect_fail_substr "w230-bb-mac-key-short-refused" "too short"

# KMS/HSM MAC-key unwrap hook.
MAC_KMS_BACKUP="$TMPROOT/bb-mac-kms-backup"
MAC_KMS_LABEL="w230-mac-kms-001"
run_cmd bash "$BB" backup --backup-dir "$MAC_KMS_BACKUP" --label "$MAC_KMS_LABEL" \
    --pg-bin "$PG_BIN" --passphrase-file "$PASS_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-key-id kms-bb-mac-1
expect_ok "w230-bb-backup-kms-mac-hook"
assert_file_contains "w230-bb-backup-kms-mac-hook-manifest" "$MAC_KMS_BACKUP/$MAC_KMS_LABEL/basebackup-manifest.tsv" "kms-bb-mac-1"
run_cmd bash "$BB" verify --backup-dir "$MAC_KMS_BACKUP" --passphrase-file "$PASS_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-key-id kms-bb-mac-1
expect_ok "w230-bb-verify-kms-mac-hook"
run_cmd bash "$BB" verify --backup-dir "$MAC_KMS_BACKUP" --passphrase-file "$PASS_FILE" \
    --mac-kms-unwrap-command "$MAC_KMS_CMD" --mac-key-id wrong-id
expect_fail_substr "w230-bb-verify-kms-wrong-id" "MAC key id mismatch"
if grep -a -R -Fq -- "$MAC_SECRET" "$ALL_LOG" "$MAC_KMS_LOG" "$MAC_BACKUP" "$MAC_OFFSITE" "$MAC_KMS_BACKUP" 2>/dev/null; then
    fail "w230-bb-mac-kms-no-leak" "basebackup MAC key leaked in KMS hook artifacts/logs"
fi
pass "w230-bb-mac-kms-no-leak"

# --- Secret sweep, cleanup and summary -------------------------------------

assert_no_workdirs "final-no-workdirs"
assert_no_partials "final-no-partials-tmp" "$TMPROOT"
assert_no_partials "final-no-partials-b1" "$B1/$LABEL1"
assert_no_partials "final-no-partials-o1" "$O1/$LABEL1"
assert_no_partials "final-no-partials-b2" "$B2/$LABEL2"
assert_no_partials "final-no-partials-o2" "$O2/$LABEL2"
assert_no_partials "w230-no-partials-mac" "$MAC_BACKUP/$MAC_LABEL"
assert_no_partials "w230-no-partials-mac-off" "$MAC_OFFSITE/$MAC_LABEL"
assert_no_secret "secret-not-in-logs" "$ALL_LOG" "$FAKE_ARGV_LOG" "$FAKE_VERIFY_LOG"
assert_no_secret "secret-not-in-artifacts" "$B1" "$O1" "$B2" "$O2" "$R1" "$R_EMPTY" "$R_ENV" "$R_OFF_FALLBACK" "$R_OFF_ONLY" "$R_IMM_FALLBACK" \
    "$MAC_BACKUP" "$MAC_OFFSITE" "$MAC_KMS_BACKUP"
assert_not_contains_file "conn-password-not-in-argv-log" "$FAKE_ARGV_LOG" "$CONN_PASSWORD"
assert_not_contains_file "passphrase-not-in-argv-log" "$FAKE_ARGV_LOG" "$SECRET"
assert_not_contains_file "passphrase-not-in-verify-log" "$FAKE_VERIFY_LOG" "$SECRET"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
