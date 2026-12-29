#!/usr/bin/env bash
# shellcheck disable=SC2004,SC2034,SC2321,SC2329
# Offline tests for scripts/ops/backup_keyring.sh (W242 keyring/rotation
# lifecycle). Uses stub PostgreSQL 18 tools, fake pg_basebackup/
# pg_verifybackup, real OpenSSL/tar/perl, and stub KMS/MAC hook commands; no
# server, Docker, network, or external KMS required.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
KEYRING="$SCRIPT_DIR/backup_keyring.sh"
BACKUP="$SCRIPT_DIR/backup_logical.sh"
WAL="$SCRIPT_DIR/wal_archive_crypt.sh"
BASE="$SCRIPT_DIR/basebackup_crypt.sh"
REKEY="$SCRIPT_DIR/rekey_backup_envelope.sh"

usage() {
    cat <<'EOF'
Usage: test_backup_keyring.sh [--help]

Run offline tests for scripts/ops/backup_keyring.sh (keyring schema/refs,
status, verify-all mixed epochs, rekey-logical, retire, negatives, secret
sweep) using stub PG18/KMS/MAC-hook commands and real OpenSSL/tar/perl.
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
for f in "$KEYRING" "$BACKUP" "$WAL" "$BASE" "$REKEY"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
if ! command -v perl >/dev/null 2>&1; then
    printf '%s: error: perl is required to run tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
REAL_OPENSSL=$(command -v openssl)

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset BACKUP_DIR BACKUP_COMPRESS BACKUP_KEEP BACKUP_ENCRYPT
unset BACKUP_ENCRYPT_PASSPHRASE_FILE BACKUP_KMS_WRAP_COMMAND BACKUP_KMS_UNWRAP_COMMAND
unset BACKUP_KMS_KEY_ID BACKUP_OFFSITE_DIR BACKUP_OFFSITE_KEEP BACKUP_OFFSITE_IMMUTABLE
unset BACKUP_OFFSITE_CHATTR BACKUP_MAC_KEY_FILE BACKUP_MAC_KEY_ID
unset BACKUP_MAC_KMS_UNWRAP_COMMAND BACKUP_MAC_KMS_ENVELOPE_FILE
unset WAL_ARCHIVE_DIR WAL_ARCHIVE_MANIFEST_DIR WAL_ARCHIVE_PASSPHRASE_FILE
unset WAL_ARCHIVE_MAC_KEY_FILE WAL_ARCHIVE_MAC_KEY_ID WAL_ARCHIVE_MAC_KMS_UNWRAP_COMMAND
unset WAL_ARCHIVE_MAC_KMS_ENVELOPE_FILE WAL_ARCHIVE_OFFSITE_DIR
unset BASEBACKUP_DIR BASEBACKUP_LABEL BASEBACKUP_PASSPHRASE_FILE BASEBACKUP_MAC_KEY_FILE
unset BASEBACKUP_MAC_KEY_ID BASEBACKUP_MAC_KMS_UNWRAP_COMMAND BASEBACKUP_MAC_KMS_ENVELOPE_FILE
unset BASEBACKUP_OFFSITE_DIR BASEBACKUP_OFFSITE_IMMUTABLE BASEBACKUP_OFFSITE_CHATTR
unset OPENSSL_BIN

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-keyring-test.XXXXXX")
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

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s\n' "$1"
}

fail() {
    printf '%s: FAIL case=%s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >&2
    fi
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT" >&2
    exit 1
}

run_cmd() {
    set +e
    LAST_OUT=$("$@" 2>&1)
    LAST_RC=$?
    set -e
    printf 'CMD %s\n%s\nRC=%s\n' "$*" "$LAST_OUT" "$LAST_RC" >> "$ALL_LOG"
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
        *) fail "$case_name" "expected '$needle' in output" "$LAST_OUT" ;;
    esac
    pass "$case_name"
}

assert_contains() {
    local case_name=$1 hay needle
    if [ "$#" -eq 2 ]; then
        hay=$LAST_OUT
        needle=$2
    else
        hay=$2
        needle=$3
    fi
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected output to contain '$needle'; got: $hay" ;;
    esac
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

assert_file_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ ! -f "$file" ]; then
        fail "$case_name" "missing file: $file"
    fi
    if ! grep -Fq -- "$needle" "$file"; then
        fail "$case_name" "expected '$needle' in $file" "$(cat "$file" 2>/dev/null || true)"
    fi
}

assert_file_not_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ -f "$file" ] && grep -a -Fq -- "$needle" "$file"; then
        fail "$case_name" "unexpected '$needle' in $file"
    fi
}

assert_no_secret() {
    local case_name=$1 secret=$2
    shift 2
    local p
    for p in "$@"; do
        if [ -f "$p" ]; then
            if grep -a -Fq -- "$secret" "$p" 2>/dev/null; then
                fail "$case_name" "secret leaked in file: $p"
            fi
        elif [ -d "$p" ]; then
            if grep -a -R -Fq -- "$secret" "$p" 2>/dev/null; then
                fail "$case_name" "secret leaked under directory: $p"
            fi
        fi
    done
}

file_mode() {
    local p=$1 m=""
    if m=$(stat -c '%a' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    elif m=$(stat -f '%Lp' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    else
        return 1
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

assert_eq() {
    local case_name=$1 got=$2 want=$3
    if [ "$got" != "$want" ]; then
        fail "$case_name" "expected '$want', got '$got'"
    fi
    pass "$case_name"
}

# --- Stub tools -------------------------------------------------------------

STUB_PATH="$TMPROOT/stubbin"
mkdir -p "$STUB_PATH"
cat > "$STUB_PATH/date" <<'STUBDATE'
#!/usr/bin/env bash
case "$*" in
    "-u +%Y%m%dT%H%M%SZ")
        printf '%s\n' "${STUB_TS:-20261229T010203Z}"
        ;;
    "-u +%Y-%m-%dT%H:%M:%SZ")
        printf '%s\n' "${STUB_ISO:-2026-12-29T01:02:03Z}"
        ;;
    "+%s")
        printf '%s\n' "${STUB_EPOCH:-1798506123}"
        ;;
    *)
        exec /bin/date "$@"
        ;;
esac
STUBDATE
chmod +x "$STUB_PATH/date"

FAKE_PG_BIN="$TMPROOT/pgbin"
mkdir -p "$FAKE_PG_BIN"
cat > "$FAKE_PG_BIN/psql" <<'STUBPSQL'
#!/usr/bin/env bash
for arg in "$@"; do
    if [ "$arg" = "--version" ]; then
        echo "psql (PostgreSQL) 18.7"
        exit 0
    fi
done
printf '%s\n' "180007|PostgreSQL 18.7"
exit 0
STUBPSQL
cat > "$FAKE_PG_BIN/pg_dump" <<'STUBDUMP'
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
payload=${STUB_DUMP_PAYLOAD:-stub-custom-dump-payload-w242}
if [ -n "$out" ]; then
    printf 'PGDMP-STUB\n%s\n' "$payload" > "$out"
else
    printf 'PGDMP-STUB\n%s\n' "$payload"
fi
STUBDUMP
cat > "$FAKE_PG_BIN/pg_basebackup" <<'STUBBASE'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    printf 'pg_basebackup (PostgreSQL) 18.0\n'
    exit 0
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
    printf 'START TIME: 2026-12-29 00:00:00 UTC\n'
    printf 'LABEL: %s\n' "$label"
    printf 'START TIMELINE: 1\n'
} > "$d/backup_label"
printf '{"PostgreSQL-Backup-Manifest-Version": 1}\n' > "$d/backup_manifest"
printf 'W242-plaintext-basebackup-marker-do-not-leak\n' > "$d/base/1/12345"
printf 'control-bytes\n' > "$d/global/pg_control"
STUBBASE
cat > "$FAKE_PG_BIN/pg_verifybackup" <<'STUBVERIFY'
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
[ -n "$dir" ] || { printf 'stub verify: no dir\n' >&2; exit 2; }
for f in PG_VERSION backup_label backup_manifest; do
    [ -f "$dir/$f" ] || { printf 'stub verify: missing %s\n' "$f" >&2; exit 1; }
done
STUBVERIFY
chmod +x "$FAKE_PG_BIN/psql" "$FAKE_PG_BIN/pg_dump" "$FAKE_PG_BIN/pg_basebackup" "$FAKE_PG_BIN/pg_verifybackup"

# --- Secrets and KMS/MAC hook stubs ----------------------------------------

umask 077
KEYDIR="$TMPROOT/keys"
mkdir -p "$KEYDIR"
SEC_PASS1="W242-pass-1-secret-do-not-leak-0123456789"
SEC_PASS2="W242-pass-2-secret-do-not-leak-fedcba9876"
SEC_WRONG="W242-wrong-pass-secret-do-not-leak-11112222"
SEC_MAC1="W242-mac-1-key-secret-do-not-leak-0123456789abcdef"
SEC_MAC2="W242-mac-2-key-secret-do-not-leak-fedcba9876543210"
SEC_MAC_HOOK1="W242-mac-hook-1-secret-do-not-leak-aaaaaaaaaaaaaaaa"
SEC_MAC_HOOK2="W242-mac-hook-2-secret-do-not-leak-bbbbbbbbbbbbbbbb"
SEC_MAC_WRONG="W242-mac-wrong-key-secret-do-not-leak-cccccccccccc"
PASS1="$KEYDIR/pass1"
PASS2="$KEYDIR/pass2"
PASS_WRONG="$KEYDIR/pass-wrong"
PASS_EMPTY="$KEYDIR/pass-empty"
PASS_DUP="$KEYDIR/pass1-dup"
MAC1="$KEYDIR/mac1"
MAC2="$KEYDIR/mac2"
MAC_WRONG="$KEYDIR/mac-wrong"
MAC_SHORT="$KEYDIR/mac-short"
printf '%s\n' "$SEC_PASS1" > "$PASS1"
printf '%s\n' "$SEC_PASS2" > "$PASS2"
printf '%s\n' "$SEC_WRONG" > "$PASS_WRONG"
printf '%s\n' "$SEC_PASS1" > "$PASS_DUP"
: > "$PASS_EMPTY"
printf '%s' "$SEC_MAC1" > "$MAC1"
printf '%s' "$SEC_MAC2" > "$MAC2"
printf '%s' "$SEC_MAC_WRONG" > "$MAC_WRONG"
printf 'too-short' > "$MAC_SHORT"
chmod 600 "$PASS1" "$PASS2" "$PASS_WRONG" "$PASS_EMPTY" "$PASS_DUP" "$MAC1" "$MAC2" "$MAC_WRONG" "$MAC_SHORT"

KMS_DIR="$KEYDIR/kms"
MAC_HOOK_DIR="$KEYDIR/mac-hooks"
mkdir -p "$KMS_DIR" "$MAC_HOOK_DIR"
KMS_ARGV_LOG="$TMPROOT/kms-argv.log"
MAC_HOOK_LOG="$TMPROOT/mac-hook.log"
: > "$KMS_ARGV_LOG"
: > "$MAC_HOOK_LOG"
for kid in kms-1 kms-2; do
    "$REAL_OPENSSL" rand -base64 48 > "$KMS_DIR/$kid.key"
    chmod 600 "$KMS_DIR/$kid.key"
done
printf '%s' "$SEC_MAC_HOOK1" > "$MAC_HOOK_DIR/mac-hook-1.key"
printf '%s' "$SEC_MAC_HOOK2" > "$MAC_HOOK_DIR/mac-hook-2.key"
chmod 600 "$MAC_HOOK_DIR/mac-hook-1.key" "$MAC_HOOK_DIR/mac-hook-2.key"
printf 'w242-nonsecret-mac-envelope-1' > "$KEYDIR/env1"
printf 'w242-nonsecret-mac-envelope-2' > "$KEYDIR/env2"
chmod 600 "$KEYDIR/env1" "$KEYDIR/env2"

cat > "$KMS_DIR/kms_wrap.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'wrap key_id=%s\\n' "\${KMS_KEY_ID:-}" >> "$KMS_ARGV_LOG"
keyfile="$KMS_DIR/\${KMS_KEY_ID:?}.key"
[ -f "\$keyfile" ] || { printf 'KMS-STDERR-MARKER unknown key id\\n' >&2; exit 9; }
exec "$REAL_OPENSSL" enc -aes-256-cbc -salt -pbkdf2 -iter 1000 -md sha256 -pass "file:\$keyfile"
EOF
cat > "$KMS_DIR/kms_unwrap.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'unwrap key_id=%s\\n' "\${KMS_KEY_ID:-}" >> "$KMS_ARGV_LOG"
keyfile="$KMS_DIR/\${KMS_KEY_ID:?}.key"
[ -f "\$keyfile" ] || { printf 'KMS-STDERR-MARKER unknown key id\\n' >&2; exit 9; }
exec "$REAL_OPENSSL" enc -d -aes-256-cbc -pbkdf2 -iter 1000 -md sha256 -pass "file:\$keyfile"
EOF
cat > "$KMS_DIR/kms_fail.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null || true
printf 'KMS-STDERR-MARKER-do-not-print\n' >&2
exit 7
EOF
cat > "$MAC_HOOK_DIR/mac_hook.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'mac_unwrap key_id=%s\\n' "\${MAC_KEY_ID:-}" >> "$MAC_HOOK_LOG"
cat >/dev/null || true
keyfile="$MAC_HOOK_DIR/\${MAC_KEY_ID:?}.key"
[ -f "\$keyfile" ] || { printf 'MAC-HOOK-STDERR-MARKER\\n' >&2; exit 9; }
cat "\$keyfile"
EOF
chmod +x "$KMS_DIR/kms_wrap.sh" "$KMS_DIR/kms_unwrap.sh" "$KMS_DIR/kms_fail.sh" "$MAC_HOOK_DIR/mac_hook.sh"
KMS_WRAP_CMD="bash $KMS_DIR/kms_wrap.sh"
KMS_UNWRAP_CMD="bash $KMS_DIR/kms_unwrap.sh"
MAC_HOOK_CMD="bash $MAC_HOOK_DIR/mac_hook.sh"
ENV1="$KEYDIR/env1"
ENV2="$KEYDIR/env2"

# Stateful wrap command: succeeds once then fails (for batch rollback test).
WRAP_STATE="$TMPROOT/wrap-state.txt"
cat > "$KMS_DIR/kms_wrap_once_then_fail.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
count=0
[ -f "$WRAP_STATE" ] && count=\$(cat "$WRAP_STATE" | tr -d ' ')
count=\$((count + 1))
printf '%s\n' "\$count" > "$WRAP_STATE"
if [ "\$count" -ge 2 ]; then
    printf 'W242-simulated-second-wrap-failure\\n' >&2
    exit 8
fi
printf 'wrap key_id=%s\\n' "\${KMS_KEY_ID:-}" >> "$KMS_ARGV_LOG"
keyfile="$KMS_DIR/\${KMS_KEY_ID:?}.key"
exec "$REAL_OPENSSL" enc -aes-256-cbc -salt -pbkdf2 -iter 1000 -md sha256 -pass "file:\$keyfile"
EOF
chmod +x "$KMS_DIR/kms_wrap_once_then_fail.sh"

# Command-referenced keyring hook that must never run during check/status.
NOEXEC_MARKER="$TMPROOT/noexec-marker"
cat > "$KMS_DIR/noexec.sh" <<EOF
#!/usr/bin/env bash
printf 'executed' > "$NOEXEC_MARKER"
cat >/dev/null
head -c 32 /dev/zero
EOF
chmod +x "$KMS_DIR/noexec.sh"
KMS_NOEXEC_CMD="bash $KMS_DIR/noexec.sh"
umask 022

# --- Keyring construction helpers ------------------------------------------

make_keyring_base() {
    local target=$1
    {
        printf '# format=pgrust-backup-keyring-v1\n'
        printf '# key_id\trole\tprovider_type\tfile\twrap_command\tunwrap_command\tenvelope_file\tstatus\tcreated_at_utc\tretire_after_utc\tnotes\n'
        printf 'pass-1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tretiring\t2026-12-01T00:00:00Z\t-\tepoch1 passphrase\n' "$PASS1"
        printf 'pass-2\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-20T00:00:00Z\t-\tepoch2 passphrase\n' "$PASS2"
        printf 'kms-1\tkms-envelope\tcommand\t-\t%s\t%s\t-\tretiring\t2026-12-01T00:00:00Z\t-\tepoch1 kms\n' "$KMS_WRAP_CMD" "$KMS_UNWRAP_CMD"
        printf 'kms-2\tkms-envelope\tcommand\t-\t%s\t%s\t-\tactive\t2026-12-20T00:00:00Z\t-\tepoch2 kms\n' "$KMS_WRAP_CMD" "$KMS_UNWRAP_CMD"
        printf 'mac-1\tmac-key\tfile\t%s\t-\t-\t-\tretiring\t2026-12-01T00:00:00Z\t-\tepoch1 mac file\n' "$MAC1"
        printf 'mac-2\tmac-key\tfile\t%s\t-\t-\t-\tactive\t2026-12-20T00:00:00Z\t-\tepoch2 mac file\n' "$MAC2"
        printf 'mac-hook-1\tmac-kms\tcommand\t-\t-\t%s\t%s\tretiring\t2026-12-01T00:00:00Z\t-\tepoch1 mac hook\n' "$MAC_HOOK_CMD" "$ENV1"
        printf 'mac-hook-2\tmac-kms\tcommand\t-\t-\t%s\t%s\tactive\t2026-12-20T00:00:00Z\t-\tepoch2 mac hook\n' "$MAC_HOOK_CMD" "$ENV2"
    } > "$target"
    chmod 600 "$target"
}

make_keyring_copy() {
    local src=$1 dest=$2
    cp -- "$src" "$dest"
    chmod 600 "$dest"
}

BASE_KEYRING="$TMPROOT/keyring.tsv"
make_keyring_base "$BASE_KEYRING"

# --- Keyring schema / permissions / check / status dry-run ------------------

run_cmd bash "$KEYRING" --help
expect_ok "help"
assert_contains "help" "--keyring FILE"
assert_contains "help" "pgrust-backup-keyring-v1"
assert_contains "help" "verify-all"
assert_contains "help" "rekey-logical"
assert_contains "help" "retire"

run_cmd bash "$KEYRING"
expect_fail_rc_substr "missing-subcommand" 2 "missing subcommand"
run_cmd bash "$KEYRING" bogus
expect_fail_rc_substr "unknown-subcommand" 2 "unknown subcommand"
run_cmd bash "$KEYRING" check
expect_fail_rc_substr "check-missing-keyring" 2 "--keyring"
run_cmd bash "$KEYRING" check --keyring "$BASE_KEYRING"
expect_ok "check-base-keyring"
assert_contains "check-base-keyring" "CHECK_OK"
assert_contains "check-base-keyring" "keys=8"

# Permissions and symlink checks.
cp "$BASE_KEYRING" "$TMPROOT/keyring-0644.tsv"
chmod 644 "$TMPROOT/keyring-0644.tsv"
run_cmd bash "$KEYRING" check --keyring "$TMPROOT/keyring-0644.tsv"
expect_fail_substr "keyring-mode-0644" "owner-only"
cp "$BASE_KEYRING" "$TMPROOT/keyring-0400.tsv"
chmod 400 "$TMPROOT/keyring-0400.tsv"
run_cmd bash "$KEYRING" check --keyring "$TMPROOT/keyring-0400.tsv"
expect_ok "keyring-mode-0400"
ln -s "$BASE_KEYRING" "$TMPROOT/keyring-link.tsv"
run_cmd bash "$KEYRING" check --keyring "$TMPROOT/keyring-link.tsv"
expect_fail_substr "keyring-symlink" "symlink"

make_bad_keyring() {
    local name=$1
    local p="$TMPROOT/bad-$name.tsv"
    rm -f "$p"
    printf '%s' "$p"
}

# Missing format header.
BAD=$(make_bad_keyring noheader)
printf 'pass-1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-no-header" "missing '# format=pgrust-backup-keyring-v1'"

# Wrong schema header.
BAD=$(make_bad_keyring schema2)
printf '# format=pgrust-backup-keyring-v2\n' > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-bad-schema" "unsupported keyring schema"

# Wrong field count.
BAD=$(make_bad_keyring fields)
{
    printf '# format=pgrust-backup-keyring-v1\n'
    printf 'pass-1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\n' "$PASS1"
} > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-field-count" "exactly 11 tab-separated fields"

# Invalid key id / traversal key id / duplicate key id.
BAD=$(make_bad_keyring badid)
printf '# format=pgrust-backup-keyring-v1\nbad key!\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-invalid-key-id" "invalid key_id"

BAD=$(make_bad_keyring traversal-id)
printf '# format=pgrust-backup-keyring-v1\n../etc\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-traversal-key-id" "invalid key_id"

BAD=$(make_bad_keyring dup)
{
    printf '# format=pgrust-backup-keyring-v1\n'
    printf 'pass-1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote1\n' "$PASS1"
    printf 'pass-1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote2\n' "$PASS2"
} > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-duplicate-key-id" "duplicate key_id"

# Invalid role/provider/status/timestamp.
BAD=$(make_bad_keyring badrole)
printf '# format=pgrust-backup-keyring-v1\nk1\tbogus-role\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-bad-role" "invalid role"

BAD=$(make_bad_keyring badptype)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tcommand\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-bad-provider-type" "provider_type=file"

BAD=$(make_bad_keyring badstatus)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tstale\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-bad-status" "invalid status"

BAD=$(make_bad_keyring badts)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\tnot-a-timestamp\t-\tnote\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-bad-timestamp" "invalid created_at_utc"

# Provider cross-field rules.
BAD=$(make_bad_keyring filecmd)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t%s\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" "$KMS_WRAP_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-file-provider-command-field" "file provider must use '-'"

BAD=$(make_bad_keyring kmsfile)
printf '# format=pgrust-backup-keyring-v1\nk1\tkms-envelope\tcommand\t%s\t%s\t%s\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS1" "$KMS_WRAP_CMD" "$KMS_UNWRAP_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-command-provider-file-field" "command provider must use '-'"

BAD=$(make_bad_keyring kmswrap)
printf '# format=pgrust-backup-keyring-v1\nk1\tkms-envelope\tcommand\t-\t-\t%s\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KMS_UNWRAP_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-kms-missing-wrap" "wrap_command"

BAD=$(make_bad_keyring kmsunwrap)
printf '# format=pgrust-backup-keyring-v1\nk1\tkms-envelope\tcommand\t-\t%s\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KMS_WRAP_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-kms-missing-unwrap" "unwrap_command"

BAD=$(make_bad_keyring macwrap)
printf '# format=pgrust-backup-keyring-v1\nk1\tmac-kms\tcommand\t-\t%s\t%s\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KMS_WRAP_CMD" "$MAC_HOOK_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-mac-kms-wrap" "wrap_command to be '-'"

BAD=$(make_bad_keyring kmsenv)
printf '# format=pgrust-backup-keyring-v1\nk1\tkms-envelope\tcommand\t-\t%s\t%s\t%s\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KMS_WRAP_CMD" "$KMS_UNWRAP_CMD" "$ENV1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-kms-envelope-file" "does not support envelope_file"

# Secret-looking fields rejected.
BAD=$(make_bad_keyring secretnote)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tpassphrase=abc123\n' "$PASS1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-secret-note" "secret-looking"

BAD=$(make_bad_keyring secretcmd)
printf '# format=pgrust-backup-keyring-v1\nk1\tkms-envelope\tcommand\t-\tsecret=abc %s\t%s\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KMS_WRAP_CMD" "$KMS_UNWRAP_CMD" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-secret-command" "secret-looking"

# Referenced file refs: missing, symlink, loose permissions, traversal, empty/short.
BAD=$(make_bad_keyring missingfile)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$TMPROOT/does-not-exist" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-missing-file-ref" "does not exist"

ln -s "$PASS1" "$TMPROOT/pass-link"
BAD=$(make_bad_keyring symlinkfile)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$TMPROOT/pass-link" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-symlink-file-ref" "symlink"

cp "$PASS1" "$TMPROOT/pass-0644"
chmod 644 "$TMPROOT/pass-0644"
BAD=$(make_bad_keyring loosefile)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$TMPROOT/pass-0644" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-loose-file-ref" "owner-only"

BAD=$(make_bad_keyring traversalref)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$KEYDIR/../keys/pass1" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-traversal-file-ref" "traversal"

BAD=$(make_bad_keyring emptypass)
printf '# format=pgrust-backup-keyring-v1\nk1\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$PASS_EMPTY" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-empty-passphrase" "empty"

BAD=$(make_bad_keyring shortmac)
printf '# format=pgrust-backup-keyring-v1\nk1\tmac-key\tfile\t%s\t-\t-\t-\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$MAC_SHORT" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-short-mac-key" "at least 32"

ln -s "$ENV1" "$TMPROOT/env-link"
BAD=$(make_bad_keyring envsymlink)
printf '# format=pgrust-backup-keyring-v1\nk1\tmac-kms\tcommand\t-\t-\t%s\t%s\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$MAC_HOOK_CMD" "$TMPROOT/env-link" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-envelope-symlink" "envelope path is a symlink"

BAD=$(make_bad_keyring envmissing)
printf '# format=pgrust-backup-keyring-v1\nk1\tmac-kms\tcommand\t-\t-\t%s\t%s\tactive\t2026-12-01T00:00:00Z\t-\tnote\n' "$MAC_HOOK_CMD" "$TMPROOT/missing-env" > "$BAD"
chmod 600 "$BAD"
run_cmd bash "$KEYRING" check --keyring "$BAD"
expect_fail_substr "keyring-envelope-missing" "envelope path is missing"

# check/status never execute commands and status writes nothing without report.
NOEXEC_KEYRING="$TMPROOT/keyring-noexec.tsv"
{
    printf '# format=pgrust-backup-keyring-v1\n'
    printf 'noexec-kms\tkms-envelope\tcommand\t-\t%s\t%s\t-\tactive\t2026-12-01T00:00:00Z\t-\tmust-not-run\n' "$KMS_NOEXEC_CMD" "$KMS_NOEXEC_CMD"
} > "$NOEXEC_KEYRING"
chmod 600 "$NOEXEC_KEYRING"
NOEXEC_EMPTY="$TMPROOT/noexec-empty"
mkdir -p "$NOEXEC_EMPTY"
run_cmd bash "$KEYRING" check --keyring "$NOEXEC_KEYRING"
expect_ok "check-noexec-ok"
assert_no_path "check-noexec-no-command" "$NOEXEC_MARKER"
run_cmd bash "$KEYRING" status --keyring "$NOEXEC_KEYRING" --logical-dir "$NOEXEC_EMPTY"
expect_ok "status-noexec-ok"
assert_no_path "status-noexec-no-command" "$NOEXEC_MARKER"
if [ -n "$(find "$NOEXEC_EMPTY" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "status-no-writes" "status created files in store dir"
fi
pass "status-no-writes"
run_cmd bash "$KEYRING" status --keyring "$NOEXEC_KEYRING" --logical-dir "$NOEXEC_EMPTY" --dry-run
expect_ok "status-dry-run"
assert_no_path "status-dry-run-no-command" "$NOEXEC_MARKER"

# --- Fixtures: mixed key epochs ---------------------------------------------

run_kms_backup() {
    local out=$1 ts=$2 iso=$3 epoch=$4 keyid=$5 mac_mode=$6 mac_arg=$7 mac_id=$8
    shift 8
    local base_args=(env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp"
        STUB_TS="$ts" STUB_ISO="$iso" STUB_EPOCH="$epoch"
        STUB_DUMP_PAYLOAD="w242-payload-$ts"
        bash "$BACKUP" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket --port 55432
        --user postgres --db appdb --output-dir "$out" --encrypt kms-envelope
        --kms-wrap-command "$KMS_WRAP_CMD" --kms-key-id "$keyid" --compress gzip:6)
    if [ "$mac_mode" = file ]; then
        base_args+=(--mac-key-file "$mac_arg" --mac-key-id "$mac_id")
    elif [ "$mac_mode" = hook ]; then
        base_args+=(--mac-kms-unwrap-command "$MAC_HOOK_CMD" --mac-kms-envelope-file "$mac_arg" --mac-key-id "$mac_id")
    fi
    if [ "$#" -gt 0 ]; then
        base_args+=("$@")
    fi
    run_cmd "${base_args[@]}"
}

mkdir -p "$TMPROOT/tmp"
LOGICAL_KMS_OLD="$TMPROOT/logical-kms-old"
run_kms_backup "$LOGICAL_KMS_OLD" 20261229T010000Z 2026-12-29T01:00:00Z 1798506000 kms-1 file "$MAC1" mac-1
expect_ok "fixture-logical-kms-old"

LOGICAL_KMS_NEW="$TMPROOT/logical-kms-new"
run_kms_backup "$LOGICAL_KMS_NEW" 20261229T010100Z 2026-12-29T01:01:00Z 1798506060 kms-2 hook "$ENV2" mac-hook-2
expect_ok "fixture-logical-kms-new"

REKEY_HOOK_DIR="$TMPROOT/rekey-hook-dir"
run_kms_backup "$REKEY_HOOK_DIR" 20261229T010200Z 2026-12-29T01:02:00Z 1798506120 kms-1 hook "$ENV1" mac-hook-1
expect_ok "fixture-rekey-hook-old"

REKEY_FILE_DIR="$TMPROOT/rekey-file-dir"
run_kms_backup "$REKEY_FILE_DIR" 20261229T010300Z 2026-12-29T01:03:00Z 1798506180 kms-1 file "$MAC1" mac-1
expect_ok "fixture-rekey-file-old"

LOGICAL_IMM_LOCAL="$TMPROOT/logical-imm-local"
LOGICAL_IMM_OFF="$TMPROOT/logical-imm-off"
run_kms_backup "$LOGICAL_IMM_LOCAL" 20261229T010400Z 2026-12-29T01:04:00Z 1798506240 kms-1 hook "$ENV1" mac-hook-1 \
    --offsite-dir "$LOGICAL_IMM_OFF" --offsite-immutable
expect_ok "fixture-logical-immutable"

LOGICAL_PASS="$TMPROOT/logical-pass"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    STUB_TS=20261229T010500Z STUB_ISO=2026-12-29T01:05:00Z STUB_EPOCH=1798506300 \
    STUB_DUMP_PAYLOAD="logical-pass-old" \
    bash "$BACKUP" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket --port 55432 \
    --user postgres --db appdb --output-dir "$LOGICAL_PASS" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$PASS1"
expect_ok "fixture-logical-pass-old"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    STUB_TS=20261229T010600Z STUB_ISO=2026-12-29T01:06:00Z STUB_EPOCH=1798506360 \
    STUB_DUMP_PAYLOAD="logical-pass-new" \
    bash "$BACKUP" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket --port 55432 \
    --user postgres --db appdb --output-dir "$LOGICAL_PASS" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$PASS2"
expect_ok "fixture-logical-pass-new"

LOGICAL_V3="$TMPROOT/logical-v3"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    STUB_TS=20261229T010700Z STUB_ISO=2026-12-29T01:07:00Z STUB_EPOCH=1798506420 \
    STUB_DUMP_PAYLOAD="logical-v3-old" \
    bash "$BACKUP" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket --port 55432 \
    --user postgres --db appdb --output-dir "$LOGICAL_V3" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$PASS1" \
    --mac-key-file "$MAC1" --mac-key-id mac-1
expect_ok "fixture-logical-v3-old"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    STUB_TS=20261229T010800Z STUB_ISO=2026-12-29T01:08:00Z STUB_EPOCH=1798506480 \
    STUB_DUMP_PAYLOAD="logical-v3-new" \
    bash "$BACKUP" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket --port 55432 \
    --user postgres --db appdb --output-dir "$LOGICAL_V3" \
    --encrypt openssl-aes-256-cbc --passphrase-file "$PASS2" \
    --mac-key-file "$MAC2" --mac-key-id mac-2
expect_ok "fixture-logical-v3-new"

LOGICAL_SAFE_NEW="$TMPROOT/logical-safe-new"
run_kms_backup "$LOGICAL_SAFE_NEW" 20261229T010900Z 2026-12-29T01:09:00Z 1798506540 kms-2 file "$MAC2" mac-2
expect_ok "fixture-logical-safe-new"

REKEY_DRY_DIR="$TMPROOT/rekey-dry-dir"
run_kms_backup "$REKEY_DRY_DIR" 20261229T011000Z 2026-12-29T01:10:00Z 1798506600 kms-1 file "$MAC1" mac-1
expect_ok "fixture-rekey-dry"

REKEY_FAIL_DIR="$TMPROOT/rekey-fail-dir"
run_kms_backup "$REKEY_FAIL_DIR" 20261229T011100Z 2026-12-29T01:11:00Z 1798506660 kms-1 file "$MAC1" mac-1
expect_ok "fixture-rekey-fail-1"
run_kms_backup "$REKEY_FAIL_DIR" 20261229T011200Z 2026-12-29T01:12:00Z 1798506720 kms-1 file "$MAC1" mac-1
expect_ok "fixture-rekey-fail-2"

# WAL fixtures.
WAL_SRC_DIR="$TMPROOT/wal-src"
mkdir -p "$WAL_SRC_DIR"
WAL_SEG1=000000010000000000000001
WAL_SEG2=000000010000000000000002
WAL_SEG3=000000010000000000000003
WAL_SEG4=000000010000000000000004
for n in 1 2 3 4 5 6; do
    printf 'W242-wal-plaintext-segment-%s\n' "$n" > "$WAL_SRC_DIR/seg$n"
done

WAL_V2_OLD="$TMPROOT/wal-v2-old"
run_cmd bash "$WAL" push --archive-dir "$WAL_V2_OLD" --passphrase-file "$PASS1" \
    --source "$WAL_SRC_DIR/seg1" --filename "$WAL_SEG1"
expect_ok "fixture-wal-v2-old"
WAL_V2_NEW="$TMPROOT/wal-v2-new"
run_cmd bash "$WAL" push --archive-dir "$WAL_V2_NEW" --passphrase-file "$PASS2" \
    --source "$WAL_SRC_DIR/seg2" --filename "$WAL_SEG2"
expect_ok "fixture-wal-v2-new"

WAL_V3_OLD="$TMPROOT/wal-v3-old"
WAL_V3_OFF="$TMPROOT/wal-v3-off"
run_cmd bash "$WAL" push --archive-dir "$WAL_V3_OLD" --offsite-dir "$WAL_V3_OFF" \
    --offsite-immutable --passphrase-file "$PASS1" --mac-key-file "$MAC1" \
    --mac-key-id mac-1 --source "$WAL_SRC_DIR/seg3" --filename "$WAL_SEG3"
expect_ok "fixture-wal-v3-old-immutable"

WAL_V3_NEW="$TMPROOT/wal-v3-new"
run_cmd bash "$WAL" push --archive-dir "$WAL_V3_NEW" --passphrase-file "$PASS2" \
    --mac-kms-unwrap-command "$MAC_HOOK_CMD" --mac-kms-envelope-file "$ENV2" \
    --mac-key-id mac-hook-2 --source "$WAL_SRC_DIR/seg4" --filename "$WAL_SEG4"
expect_ok "fixture-wal-v3-new-hook"

# Basebackup fixtures.
BASE_STORE="$TMPROOT/base-store"
BASE_OFF="$TMPROOT/base-off"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    bash "$BASE" backup --backup-dir "$BASE_STORE" --label b-old \
    --passphrase-file "$PASS1" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket \
    --port 55432 --user postgres --mac-key-file "$MAC1" --mac-key-id mac-1 \
    --offsite-dir "$BASE_OFF" --offsite-immutable
expect_ok "fixture-base-old-immutable"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    bash "$BASE" backup --backup-dir "$BASE_STORE" --label b-new \
    --passphrase-file "$PASS2" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket \
    --port 55432 --user postgres --mac-kms-unwrap-command "$MAC_HOOK_CMD" \
    --mac-kms-envelope-file "$ENV2" --mac-key-id mac-hook-2
expect_ok "fixture-base-new-hook"
run_cmd env PATH="$STUB_PATH:$PATH" TMPDIR="$TMPROOT/tmp" \
    bash "$BASE" backup --backup-dir "$BASE_STORE" --label b-v2 \
    --passphrase-file "$PASS1" --pg-bin "$FAKE_PG_BIN" --host /tmp/stub-socket \
    --port 55432 --user postgres
expect_ok "fixture-base-v2-old"

# --- status -----------------------------------------------------------------

REPORT_DIR="$TMPROOT/reports"
mkdir -p "$REPORT_DIR"
STATUS_JSON="$REPORT_DIR/status.json"
run_cmd bash "$KEYRING" status --keyring "$BASE_KEYRING" \
    --logical-dir "$LOGICAL_KMS_OLD" --logical-dir "$LOGICAL_PASS" \
    --basebackup-dir "$BASE_STORE" --wal-archive-dir "$WAL_V3_OLD" \
    --offsite-dir "$LOGICAL_IMM_OFF" --offsite-dir "$WAL_V3_OFF" --offsite-dir "$BASE_OFF" \
    --offsite-immutable --report-json "$STATUS_JSON"
expect_ok "status-mixed"
assert_contains "status-mixed" "STATUS keyring_schema=pgrust-backup-keyring-v1"
assert_file "status-report-exists" "$STATUS_JSON"
assert_eq "status-report-mode" "$(file_mode "$STATUS_JSON")" "600"
assert_file_contains "status-schema" "$STATUS_JSON" '"schema": "pgrust-backup-keyring-status-v1"'
assert_file_contains "status-total" "$STATUS_JSON" '"total_artifacts": 10'
assert_file_contains "status-immutable-count" "$STATUS_JSON" '"immutable": 3'
assert_file_contains "status-offsite-count" "$STATUS_JSON" '"offsite": 3'
assert_file_contains "status-active-count" "$STATUS_JSON" '"active": 4'
assert_file_contains "status-retiring-count" "$STATUS_JSON" '"retiring": 4'
assert_file_contains "status-v3-format" "$STATUS_JSON" 'pgrust-wal-archive-manifest-v3'
assert_file_contains "status-kms-key" "$STATUS_JSON" '"key_id": "kms-1"'
for secret in "$SEC_PASS1" "$SEC_PASS2" "$SEC_MAC1" "$SEC_MAC2" "$SEC_MAC_HOOK1" "$SEC_MAC_HOOK2" "$KMS_DIR/kms-1.key"; do :; done
assert_no_secret "status-no-pass1-secret" "$SEC_PASS1" "$STATUS_JSON"
assert_no_secret "status-no-mac1-secret" "$SEC_MAC1" "$STATUS_JSON"
assert_no_secret "status-no-machook-secret" "$SEC_MAC_HOOK1" "$STATUS_JSON"

# Status flags unknown and retired key references without executing commands.
KEYRING_UNKNOWN="$TMPROOT/keyring-unknown.tsv"
awk -F '\t' '$1 != "kms-1"' "$BASE_KEYRING" > "$KEYRING_UNKNOWN"
chmod 600 "$KEYRING_UNKNOWN"
STATUS_UNKNOWN="$REPORT_DIR/status-unknown.json"
run_cmd bash "$KEYRING" status --keyring "$KEYRING_UNKNOWN" \
    --logical-dir "$LOGICAL_KMS_OLD" --report-json "$STATUS_UNKNOWN"
expect_ok "status-unknown-refs"
assert_contains "status-unknown-refs" "STATUS_UNKNOWN_REF"
assert_file_contains "status-unknown-report" "$STATUS_UNKNOWN" '"unknown_refs": 1'
assert_file_contains "status-unknown-reason" "$STATUS_UNKNOWN" 'unknown-key'

KEYRING_RETIRED_REF="$TMPROOT/keyring-retired-ref.tsv"
awk -F '\t' -v OFS='\t' '$1 == "kms-1" { $8 = "retired" } { print }' "$BASE_KEYRING" > "$KEYRING_RETIRED_REF"
chmod 600 "$KEYRING_RETIRED_REF"
STATUS_RETIRED="$REPORT_DIR/status-retired.json"
run_cmd bash "$KEYRING" status --keyring "$KEYRING_RETIRED_REF" \
    --logical-dir "$LOGICAL_KMS_OLD" --report-json "$STATUS_RETIRED"
expect_ok "status-retired-refs"
assert_contains "status-retired-refs" "STATUS_RETIRED_REF"
assert_file_contains "status-retired-report" "$STATUS_RETIRED" '"retired_refs": 1'

# --- verify-all positive mixed epochs ---------------------------------------

VERIFY_OK_JSON="$REPORT_DIR/verify-ok.json"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --logical-dir "$LOGICAL_KMS_OLD" --logical-dir "$LOGICAL_KMS_NEW" \
    --logical-dir "$LOGICAL_PASS" --logical-dir "$LOGICAL_V3" \
    --basebackup-dir "$BASE_STORE" \
    --wal-archive-dir "$WAL_V2_OLD" --wal-archive-dir "$WAL_V2_NEW" \
    --wal-archive-dir "$WAL_V3_OLD" --wal-archive-dir "$WAL_V3_NEW" \
    --offsite-dir "$LOGICAL_IMM_OFF" --offsite-dir "$WAL_V3_OFF" --offsite-dir "$BASE_OFF" \
    --offsite-immutable --report-json "$VERIFY_OK_JSON"
expect_ok "verify-all-mixed-epochs"
assert_contains "verify-all-mixed-epochs" "VERIFY_ALL_PASS artifacts=16"
assert_file "verify-report-exists" "$VERIFY_OK_JSON"
assert_eq "verify-report-mode" "$(file_mode "$VERIFY_OK_JSON")" "600"
assert_file_contains "verify-report-schema" "$VERIFY_OK_JSON" '"schema": "pgrust-backup-keyring-verify-v1"'
assert_file_contains "verify-report-status" "$VERIFY_OK_JSON" '"status": "PASS"'
assert_file_contains "verify-report-total" "$VERIFY_OK_JSON" '"total": 16'
assert_file_contains "verify-report-verified" "$VERIFY_OK_JSON" '"verified": 16'
assert_file_contains "verify-report-kms1-used" "$VERIFY_OK_JSON" '"key_used": "kms-1"'
assert_file_contains "verify-report-kms2-used" "$VERIFY_OK_JSON" '"key_used": "kms-2"'
assert_file_contains "verify-report-pass1-used" "$VERIFY_OK_JSON" '"key_used": "pass-1"'
assert_file_contains "verify-report-pass2-used" "$VERIFY_OK_JSON" '"key_used": "pass-2"'
assert_file_contains "verify-report-mac1-used" "$VERIFY_OK_JSON" '"mac_key_used": "mac-1"'
assert_file_contains "verify-report-mac2-used" "$VERIFY_OK_JSON" '"mac_key_used": "mac-2"'
assert_file_contains "verify-report-hook2-used" "$VERIFY_OK_JSON" '"mac_key_used": "mac-hook-2"'
assert_file_contains "verify-report-derived" "$VERIFY_OK_JSON" '"mac_key_used": "derived"'
assert_no_secret "verify-no-pass1-secret" "$SEC_PASS1" "$VERIFY_OK_JSON"
assert_no_secret "verify-no-pass2-secret" "$SEC_PASS2" "$VERIFY_OK_JSON"
assert_no_secret "verify-no-mac1-secret" "$SEC_MAC1" "$VERIFY_OK_JSON"
assert_no_secret "verify-no-mac2-secret" "$SEC_MAC2" "$VERIFY_OK_JSON"
assert_no_secret "verify-no-machook1-secret" "$SEC_MAC_HOOK1" "$VERIFY_OK_JSON"
assert_no_secret "verify-no-machook2-secret" "$SEC_MAC_HOOK2" "$VERIFY_OK_JSON"
if grep -Fq -- "KMS-STDERR-MARKER" "$VERIFY_OK_JSON"; then
    fail "verify-no-kms-stderr" "KMS stderr leaked into report"
fi

# --- verify-all negatives ---------------------------------------------------

KEYRING_NO_MAC1="$TMPROOT/keyring-no-mac1.tsv"
awk -F '\t' '$1 != "mac-1"' "$BASE_KEYRING" > "$KEYRING_NO_MAC1"
chmod 600 "$KEYRING_NO_MAC1"
VERIFY_NEG_JSON="$REPORT_DIR/verify-missing-key.json"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_NO_MAC1" \
    --logical-dir "$LOGICAL_KMS_OLD" --report-json "$VERIFY_NEG_JSON"
expect_fail_substr "verify-missing-mac-key" "unknown MAC key id 'mac-1'"
assert_file_contains "verify-missing-key-report-status" "$VERIFY_NEG_JSON" '"status": "FAIL"'
assert_file_contains "verify-missing-key-report-verified-false" "$VERIFY_NEG_JSON" '"verified": false'
assert_eq "verify-missing-key-report-mode" "$(file_mode "$VERIFY_NEG_JSON")" "600"

run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_UNKNOWN" \
    --logical-dir "$LOGICAL_KMS_OLD"
expect_fail_substr "verify-missing-kms-key" "unknown kms-envelope key id 'kms-1'"

run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_RETIRED_REF" \
    --logical-dir "$LOGICAL_KMS_OLD"
expect_fail_substr "verify-retired-key-refused" "retired"

KEYRING_WRONG_MAC="$TMPROOT/keyring-wrong-mac.tsv"
sed "s#$MAC1#$MAC_WRONG#g" "$BASE_KEYRING" > "$KEYRING_WRONG_MAC"
chmod 600 "$KEYRING_WRONG_MAC"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_WRONG_MAC" \
    --logical-dir "$LOGICAL_KMS_OLD"
expect_fail_substr "verify-wrong-mac-key" "MAC verification failed"

KEYRING_WRONG_PASS="$TMPROOT/keyring-wrong-pass.tsv"
sed "s#$PASS1#$PASS_WRONG#g" "$BASE_KEYRING" > "$KEYRING_WRONG_PASS"
chmod 600 "$KEYRING_WRONG_PASS"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_WRONG_PASS" \
    --wal-archive-dir "$WAL_V2_OLD"
expect_fail_substr "verify-wrong-v2-passphrase" "no configured active/retiring encryption-passphrase key decrypts"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_WRONG_PASS" \
    --logical-dir "$LOGICAL_V3"
expect_fail_substr "verify-wrong-passphrase-independent-mac-logical" "decrypts artifact"

KEYRING_AMBIG="$TMPROOT/keyring-ambiguous.tsv"
make_keyring_copy "$BASE_KEYRING" "$KEYRING_AMBIG"
printf 'pass-1-dup\tencryption-passphrase\tfile\t%s\t-\t-\t-\tactive\t2026-12-21T00:00:00Z\t-\tduplicate content\n' "$PASS_DUP" >> "$KEYRING_AMBIG"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_AMBIG" \
    --logical-dir "$LOGICAL_PASS"
expect_fail_substr "verify-ambiguous-passphrase-logical" "ambiguous"
run_cmd bash "$KEYRING" verify-all --keyring "$KEYRING_AMBIG" \
    --wal-archive-dir "$WAL_V2_OLD"
expect_fail_substr "verify-ambiguous-passphrase-wal" "ambiguous"

# Empty/missing store fails closed.
EMPTY_DIR="$TMPROOT/empty-dir"
mkdir -p "$EMPTY_DIR"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" --logical-dir "$EMPTY_DIR"
expect_fail_substr "verify-all-no-artifacts-fail" "no artifacts discovered"

# Tampered logical metadata (MAC failure).
TAMPER_LOGICAL="$TMPROOT/tamper-logical"
mkdir -p "$TAMPER_LOGICAL"
LOLD_BASE=$(find "$LOGICAL_KMS_OLD" -maxdepth 1 -name '*.dump.enc' -type f | head -n 1)
LOLD_NAME=$(basename "$LOLD_BASE")
cp "$LOLD_BASE" "$TAMPER_LOGICAL/$LOLD_NAME"
cp "$LOLD_BASE.sha256" "$TAMPER_LOGICAL/$LOLD_NAME.sha256"
sed 's/^database=.*/database=tampered_db/' "$LOLD_BASE.meta" > "$TAMPER_LOGICAL/$LOLD_NAME.meta"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --logical-dir "$TAMPER_LOGICAL"
expect_fail_substr "verify-tampered-logical-meta" "MAC verification failed"

# Tampered logical ciphertext (checksum sidecar mismatch).
TAMPER_LOGICAL2="$TMPROOT/tamper-logical2"
mkdir -p "$TAMPER_LOGICAL2"
cp "$LOLD_BASE" "$TAMPER_LOGICAL2/$LOLD_NAME"
cp "$LOLD_BASE.sha256" "$TAMPER_LOGICAL2/$LOLD_NAME.sha256"
cp "$LOLD_BASE.meta" "$TAMPER_LOGICAL2/$LOLD_NAME.meta"
chmod u+w "$TAMPER_LOGICAL2/$LOLD_NAME"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die $!; seek($f, 30, 0); read($f, my $b, 1) == 1 or die; seek($f,30,0); print $f chr(ord($b)^1); close($f);' "$TAMPER_LOGICAL2/$LOLD_NAME"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --logical-dir "$TAMPER_LOGICAL2"
expect_fail_substr "verify-tampered-logical-ciphertext" "checksum sidecar does not match"

# Missing sidecar / orphan sidecar.
MISSING_META="$TMPROOT/missing-meta"
mkdir -p "$MISSING_META"
cp "$LOLD_BASE" "$MISSING_META/$LOLD_NAME"
cp "$LOLD_BASE.sha256" "$MISSING_META/$LOLD_NAME.sha256"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --logical-dir "$MISSING_META"
expect_fail_substr "verify-logical-missing-meta" "metadata sidecar is missing"

TAMPER_WAL="$TMPROOT/tamper-wal"
cp -R "$WAL_V3_NEW" "$TAMPER_WAL"
chmod u+w "$TAMPER_WAL/$WAL_SEG4.enc"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die $!; seek($f, 20, 0); read($f, my $b, 1) == 1 or die; seek($f,20,0); print $f chr(ord($b)^1); close($f);' "$TAMPER_WAL/$WAL_SEG4.enc"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --wal-archive-dir "$TAMPER_WAL"
expect_fail_substr "verify-tampered-wal" "sha256 mismatch"

TAMPER_BASE="$TMPROOT/tamper-base"
cp -R "$BASE_STORE/b-v2" "$TMPROOT/tamper-base-b-v2"
mkdir -p "$TAMPER_BASE"
mv "$TMPROOT/tamper-base-b-v2" "$TAMPER_BASE/b-v2"
chmod u+w "$TAMPER_BASE/b-v2/basebackup.tar.enc"
perl -e 'open(my $f, "+<:raw", $ARGV[0]) or die $!; seek($f, 20, 0); read($f, my $b, 1) == 1 or die; seek($f,20,0); print $f chr(ord($b)^1); close($f);' "$TAMPER_BASE/b-v2/basebackup.tar.enc"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --basebackup-dir "$TAMPER_BASE"
expect_fail_substr "verify-tampered-basebackup" "ciphertext sha256 mismatch"

# v3 manifest key-source mismatch (tampered independent -> derived).
TAMPER_BASE_SRC="$TMPROOT/tamper-base-src"
mkdir -p "$TAMPER_BASE_SRC"
cp -R "$BASE_STORE/b-old" "$TAMPER_BASE_SRC/b-old"
chmod u+w "$TAMPER_BASE_SRC/b-old/basebackup-manifest.tsv"
sed -e 's/\tindependent\tmac-1$/\tderived\tnone/' "$BASE_STORE/b-old/basebackup-manifest.tsv" > "$TAMPER_BASE_SRC/b-old/basebackup-manifest.tsv"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --basebackup-dir "$TAMPER_BASE_SRC"
expect_fail_substr "verify-basebackup-v3-source-mismatch" "MAC"

# Tampered immutable manifest in logical offsite.
TAMPER_IMM="$TMPROOT/tamper-logical-imm"
cp -R "$LOGICAL_IMM_OFF" "$TAMPER_IMM"
chmod u+w "$TAMPER_IMM/immutable-manifest.tsv"
printf 'garbage-line\n' >> "$TAMPER_IMM/immutable-manifest.tsv"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --offsite-dir "$TAMPER_IMM" --offsite-immutable
expect_fail_substr "verify-tampered-logical-immutable-manifest" "FAIL"

# Immutable offsite require flag without manifest fails.
TAMPER_IMM_NOMAN="$TMPROOT/tamper-imm-noman"
cp -R "$LOGICAL_IMM_OFF" "$TAMPER_IMM_NOMAN"
chmod u+w "$TAMPER_IMM_NOMAN/immutable-manifest.tsv"
rm -f "$TAMPER_IMM_NOMAN/immutable-manifest.tsv"
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --offsite-dir "$TAMPER_IMM_NOMAN" --offsite-immutable
expect_fail_substr "verify-immutable-requires-manifest" "FAIL"

# --- rekey-logical ----------------------------------------------------------

# Dry-run is default: no mutation, no KMS/MAC hook commands.
RD_META=$(find "$REKEY_DRY_DIR" -maxdepth 1 -name '*.dump.enc.meta' | head -n 1)
RD_META_HASH=$(sha256_of "$RD_META")
RD_KMS_LINES=$(wc -l < "$KMS_ARGV_LOG" | tr -d ' ')
RD_HOOK_LINES=$(wc -l < "$MAC_HOOK_LOG" | tr -d ' ')
REKEY_DRY_JSON="$REPORT_DIR/rekey-dry.json"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_DRY_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-1 --mac-to-id mac-2 --report-json "$REKEY_DRY_JSON"
expect_ok "rekey-dry-run"
assert_contains "rekey-dry-run" "REKEY_LOGICAL_PLAN status=PLANNED"
assert_eq "rekey-dry-run-meta-unchanged" "$(sha256_of "$RD_META")" "$RD_META_HASH"
assert_eq "rekey-dry-run-no-kms-commands" "$(wc -l < "$KMS_ARGV_LOG" | tr -d ' ')" "$RD_KMS_LINES"
assert_eq "rekey-dry-run-no-hook-commands" "$(wc -l < "$MAC_HOOK_LOG" | tr -d ' ')" "$RD_HOOK_LINES"
assert_eq "rekey-dry-run-report-mode" "$(file_mode "$REKEY_DRY_JSON")" "600"
assert_file_contains "rekey-dry-run-schema" "$REKEY_DRY_JSON" '"schema": "pgrust-backup-keyring-rekey-v1"'
assert_file_contains "rekey-dry-run-status" "$REKEY_DRY_JSON" '"status": "PLANNED"'
assert_file_contains "rekey-dry-run-no-secrets" "$REKEY_DRY_JSON" 'rekey_kms_and_mac'

# Apply DEK + MAC rotation via KMS and MAC-hook commands.
RH_DUMP=$(find "$REKEY_HOOK_DIR" -maxdepth 1 -name '*.dump.enc' | head -n 1)
RH_META="$RH_DUMP.meta"
RH_SHA_BEFORE=$(sha256_of "$RH_DUMP")
RH_SIDE_BEFORE=$(sha256_of "$RH_DUMP.sha256")
RH_WRAPPED_BEFORE=$(sed -n 's/^wrapped_dek=//p' "$RH_META" | head -n 1)
REKEY_HOOK_JSON="$REPORT_DIR/rekey-hook.json"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_HOOK_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-hook-1 --mac-to-id mac-hook-2 \
    --apply --confirm-rotation --report-json "$REKEY_HOOK_JSON"
expect_ok "rekey-apply-kms-and-mac-hook"
assert_contains "rekey-apply-kms-and-mac-hook" "REKEY_LOGICAL_OK status=PASS"
assert_file_contains "rekey-hook-meta-kms" "$RH_META" "kms_key_id=kms-2"
assert_file_contains "rekey-hook-meta-mac" "$RH_META" "mac_key_id=mac-hook-2"
assert_file_contains "rekey-hook-meta-mac-source" "$RH_META" "mac_key_source=independent"
assert_eq "rekey-hook-ciphertext-unchanged" "$(sha256_of "$RH_DUMP")" "$RH_SHA_BEFORE"
assert_eq "rekey-hook-sidecar-unchanged" "$(sha256_of "$RH_DUMP.sha256")" "$RH_SIDE_BEFORE"
RH_WRAPPED_AFTER=$(sed -n 's/^wrapped_dek=//p' "$RH_META" | head -n 1)
if [ -z "$RH_WRAPPED_AFTER" ] || [ "$RH_WRAPPED_AFTER" = "$RH_WRAPPED_BEFORE" ]; then
    fail "rekey-hook-wrapped-dek-changed" "wrapped_dek was not rotated"
fi
pass "rekey-hook-wrapped-dek-changed"
assert_eq "rekey-hook-meta-mode" "$(file_mode "$RH_META")" "600"
assert_eq "rekey-hook-report-mode" "$(file_mode "$REKEY_HOOK_JSON")" "600"
assert_file_contains "rekey-hook-report-status" "$REKEY_HOOK_JSON" '"status": "PASS"'
assert_file_contains "rekey-hook-report-applied" "$REKEY_HOOK_JSON" '"applied": 1'
assert_contains "rekey-hook-kms-unwrap1" "$(cat "$KMS_ARGV_LOG")" "unwrap key_id=kms-1"
assert_contains "rekey-hook-kms-wrap2" "$(cat "$KMS_ARGV_LOG")" "wrap key_id=kms-2"
assert_contains "rekey-hook-mac-hook2" "$(cat "$MAC_HOOK_LOG")" "mac_unwrap key_id=mac-hook-2"
assert_no_secret "rekey-hook-no-pass-secret" "$SEC_PASS1" "$REKEY_HOOK_JSON" "$RH_META"
assert_no_secret "rekey-hook-no-mac-secret" "$SEC_MAC_HOOK1" "$REKEY_HOOK_JSON" "$RH_META"
assert_no_path "rekey-hook-no-temps" "$REKEY_HOOK_DIR"/*.new.* "$REKEY_HOOK_DIR"/*.rollback.*

# Verify-all after rekey passes using new active keys only.
run_cmd bash "$KEYRING" verify-all --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_HOOK_DIR"
expect_ok "verify-all-after-rekey-hook"

# Apply file-based MAC rotation too.
RF_DUMP=$(find "$REKEY_FILE_DIR" -maxdepth 1 -name '*.dump.enc' | head -n 1)
RF_META="$RF_DUMP.meta"
RF_SHA_BEFORE=$(sha256_of "$RF_DUMP")
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_FILE_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-1 --mac-to-id mac-2 --apply --confirm-rotation
expect_ok "rekey-apply-kms-and-mac-file"
assert_file_contains "rekey-file-meta-kms" "$RF_META" "kms_key_id=kms-2"
assert_file_contains "rekey-file-meta-mac" "$RF_META" "mac_key_id=mac-2"
assert_eq "rekey-file-ciphertext-unchanged" "$(sha256_of "$RF_DUMP")" "$RF_SHA_BEFORE"

# Idempotent already-new is skipped with no commands/mutations.
RH_META_HASH2=$(sha256_of "$RH_META")
RH_KMS_LINES=$(wc -l < "$KMS_ARGV_LOG" | tr -d ' ')
RH_HOOK_LINES=$(wc -l < "$MAC_HOOK_LOG" | tr -d ' ')
REKEY_IDEM_JSON="$REPORT_DIR/rekey-idem.json"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_HOOK_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-hook-1 --mac-to-id mac-hook-2 \
    --apply --confirm-rotation --report-json "$REKEY_IDEM_JSON"
expect_ok "rekey-idempotent-already-new"
assert_contains "rekey-idempotent-already-new" "REKEY_LOGICAL_OK status=PASS"
assert_eq "rekey-idempotent-meta-unchanged" "$(sha256_of "$RH_META")" "$RH_META_HASH2"
assert_eq "rekey-idempotent-no-kms-commands" "$(wc -l < "$KMS_ARGV_LOG" | tr -d ' ')" "$RH_KMS_LINES"
assert_eq "rekey-idempotent-no-hook-commands" "$(wc -l < "$MAC_HOOK_LOG" | tr -d ' ')" "$RH_HOOK_LINES"
assert_file_contains "rekey-idempotent-report" "$REKEY_IDEM_JSON" '"already_new": 1'

# Immutable offsite logical artifacts are refused untouched.
IMM_FILES_BEFORE=""
for f in "$LOGICAL_IMM_OFF"/*; do
    [ -e "$f" ] || continue
    IMM_FILES_BEFORE="${IMM_FILES_BEFORE}$(basename "$f")=$(sha256_of "$f");$(file_mode "$f")
"
done
REKEY_IMM_JSON="$REPORT_DIR/rekey-immutable.json"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$LOGICAL_IMM_OFF" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-hook-1 --mac-to-id mac-hook-2 \
    --apply --confirm-rotation --report-json "$REKEY_IMM_JSON"
expect_fail_substr "rekey-immutable-refused" "immutable-manifest.tsv"
assert_file_contains "rekey-immutable-report-fail" "$REKEY_IMM_JSON" '"status": "FAIL"'
IMM_FILES_AFTER=""
for f in "$LOGICAL_IMM_OFF"/*; do
    [ -e "$f" ] || continue
    IMM_FILES_AFTER="${IMM_FILES_AFTER}$(basename "$f")=$(sha256_of "$f");$(file_mode "$f")
"
done
assert_eq "rekey-immutable-unchanged" "$IMM_FILES_AFTER" "$IMM_FILES_BEFORE"

# Batch apply failure rolls back previously modified .meta files atomically.
RFAIL_METAS=$(find "$REKEY_FAIL_DIR" -maxdepth 1 -name '*.dump.enc.meta' | sort)
RFAIL_META1=$(printf '%s\n' "$RFAIL_METAS" | sed -n '1p')
RFAIL_META2=$(printf '%s\n' "$RFAIL_METAS" | sed -n '2p')
RFAIL_M1=$(sha256_of "$RFAIL_META1")
RFAIL_M2=$(sha256_of "$RFAIL_META2")
RFAIL_DUMP1="${RFAIL_META1%.meta}"
RFAIL_DUMP2="${RFAIL_META2%.meta}"
RFAIL_D1=$(sha256_of "$RFAIL_DUMP1")
RFAIL_D2=$(sha256_of "$RFAIL_DUMP2")
KEYRING_WRAP_FAIL="$TMPROOT/keyring-wrap-fail.tsv"
awk -F '\t' -v OFS='\t' -v cmd="bash $KMS_DIR/kms_wrap_once_then_fail.sh" \
    '$1 == "kms-2" { $5 = cmd } { print }' "$BASE_KEYRING" > "$KEYRING_WRAP_FAIL"
chmod 600 "$KEYRING_WRAP_FAIL"
rm -f "$WRAP_STATE"
REKEY_FAIL_JSON="$REPORT_DIR/rekey-fail.json"
run_cmd bash "$KEYRING" rekey-logical --keyring "$KEYRING_WRAP_FAIL" \
    --logical-dir "$REKEY_FAIL_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-1 --mac-to-id mac-2 \
    --apply --confirm-rotation --report-json "$REKEY_FAIL_JSON"
expect_fail_substr "rekey-batch-failure-fails-closed" "REKEY_LOGICAL_FAIL status=FAIL"
assert_file_contains "rekey-batch-failure-rollback-report" "$REKEY_FAIL_JSON" '"rollback_complete": true'
assert_eq "rekey-batch-failure-meta1-restored" "$(sha256_of "$RFAIL_META1")" "$RFAIL_M1"
assert_eq "rekey-batch-failure-meta2-restored" "$(sha256_of "$RFAIL_META2")" "$RFAIL_M2"
assert_eq "rekey-batch-failure-dump1-unchanged" "$(sha256_of "$RFAIL_DUMP1")" "$RFAIL_D1"
assert_eq "rekey-batch-failure-dump2-unchanged" "$(sha256_of "$RFAIL_DUMP2")" "$RFAIL_D2"
assert_file_contains "rekey-batch-failure-meta1-key1" "$RFAIL_META1" "kms_key_id=kms-1"
REFKEY_TEMP=$(find "$REKEY_FAIL_DIR" -maxdepth 1 \( -name '*.new.*' -o -name '*.rollback.*' \) -print 2>/dev/null || true)
if [ -n "$REFKEY_TEMP" ]; then
    fail "rekey-batch-failure-no-partials" "temporary metadata left behind" "$REFKEY_TEMP"
fi
pass "rekey-batch-failure-no-partials"

# Usage guards.
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_DRY_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --apply
expect_fail_rc_substr "rekey-apply-needs-confirm" 2 "--confirm-rotation"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_DRY_DIR" --from-key-id kms-1 --to-key-id kms-2 \
    --mac-from-id mac-1
expect_fail_rc_substr "rekey-mac-pair-required" 2 "must be supplied together"
run_cmd bash "$KEYRING" rekey-logical --keyring "$BASE_KEYRING" \
    --logical-dir "$REKEY_DRY_DIR" --from-key-id kms-1 --to-key-id kms-1
expect_fail_rc_substr "rekey-from-to-differ" 2 "must differ"

# --- retire -----------------------------------------------------------------

BASE_KEYRING_HASH=$(sha256_of "$BASE_KEYRING")
RETIRE_REF_JSON="$REPORT_DIR/retire-refused.json"
run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1 \
    --logical-dir "$LOGICAL_KMS_OLD" --wal-archive-dir "$WAL_V3_OLD" \
    --basebackup-dir "$BASE_STORE" --report-json "$RETIRE_REF_JSON"
expect_fail_substr "retire-refused-while-refs-remain" "RETIRE_REFUSED"
assert_eq "retire-refused-keyring-unchanged" "$(sha256_of "$BASE_KEYRING")" "$BASE_KEYRING_HASH"
assert_eq "retire-refused-report-mode" "$(file_mode "$RETIRE_REF_JSON")" "600"
assert_file_contains "retire-refused-schema" "$RETIRE_REF_JSON" '"schema": "pgrust-backup-keyring-retire-v1"'
assert_file_contains "retire-refused-status" "$RETIRE_REF_JSON" '"status": "FAIL"'
assert_file_contains "retire-refused-decision" "$RETIRE_REF_JSON" '"decision": "refused"'
assert_file_contains "retire-refused-refs" "$RETIRE_REF_JSON" 'role=recorded_kms_key_id'

run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1 \
    --logical-dir "$LOGICAL_KMS_OLD" --wal-archive-dir "$WAL_V3_OLD" \
    --basebackup-dir "$BASE_STORE" --apply --confirm-retire
expect_fail_substr "retire-apply-refused-while-refs-remain" "RETIRE_REFUSED"
assert_eq "retire-apply-refused-keyring-unchanged" "$(sha256_of "$BASE_KEYRING")" "$BASE_KEYRING_HASH"

run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id pass-1 \
    --logical-dir "$LOGICAL_PASS"
expect_fail_substr "retire-passphrase-key-refused" "RETIRE_REFUSED"

run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id mac-hook-1 \
    --logical-dir "$LOGICAL_IMM_OFF" --offsite-immutable
expect_fail_substr "retire-mac-hook-key-refused" "RETIRE_REFUSED"

# Any verification failure blocks retirement even of an unreferenced key.
run_cmd bash "$KEYRING" retire --keyring "$KEYRING_NO_MAC1" --key-id kms-2 \
    --logical-dir "$LOGICAL_KMS_OLD"
expect_fail_substr "retire-refused-on-verification-failure" "RETIRE_REFUSED"

run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1 \
    --logical-dir "$LOGICAL_KMS_OLD" --apply
expect_fail_rc_substr "retire-apply-needs-confirm" 2 "--confirm-retire"
run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1 \
    --logical-dir "$LOGICAL_KMS_OLD" --confirm-retire
expect_fail_rc_substr "retire-confirm-needs-apply" 2 "requires --apply"
run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1
expect_fail_substr "retire-requires-store" "requires at least one store"
run_cmd bash "$KEYRING" retire --keyring "$BASE_KEYRING" --key-id kms-1 \
    --logical-dir "$EMPTY_DIR"
expect_ok "retire-empty-store-safe"
assert_contains "retire-empty-store-safe" "RETIRE_PLAN status=PLANNED"

# Safe retire after rekey: old kms-1/mac-hook-1 are unreferenced by the
# rekeyed artifact (which now uses kms-2/mac-hook-2 active).
RETIRE_KEYRING="$TMPROOT/keyring-retire.tsv"
make_keyring_copy "$BASE_KEYRING" "$RETIRE_KEYRING"
RETIRE_SAFE_JSON="$REPORT_DIR/retire-safe-plan.json"
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id kms-1 \
    --logical-dir "$REKEY_HOOK_DIR" --report-json "$RETIRE_SAFE_JSON"
expect_ok "retire-safe-plan"
assert_contains "retire-safe-plan" "RETIRE_PLAN status=PLANNED"
assert_file_contains "retire-safe-plan-status" "$RETIRE_SAFE_JSON" '"status": "PLANNED"'
assert_file_contains "retire-safe-plan-decision" "$RETIRE_SAFE_JSON" '"decision": "safe"'
assert_eq "retire-safe-plan-no-mutation" "$(sha256_of "$RETIRE_KEYRING")" "$BASE_KEYRING_HASH"

RETIRE_APPLY_JSON="$REPORT_DIR/retire-safe-apply.json"
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id kms-1 \
    --logical-dir "$REKEY_HOOK_DIR" --apply --confirm-retire \
    --report-json "$RETIRE_APPLY_JSON"
expect_ok "retire-safe-apply"
assert_contains "retire-safe-apply" "RETIRE_OK status=PASS"
assert_eq "retire-safe-keyring-mode" "$(file_mode "$RETIRE_KEYRING")" "600"
assert_eq "retire-safe-keyring-kms1-status" "$(awk -F '\t' '$1 == "kms-1" { print $8 }' "$RETIRE_KEYRING")" "retired"
assert_file "retire-safe-key-material-retained" "$KMS_DIR/kms-1.key"
assert_file_contains "retire-keyring-header-preserved" "$RETIRE_KEYRING" "# format=pgrust-backup-keyring-v1"
assert_file_contains "retire-keyring-comments-preserved" "$RETIRE_KEYRING" "# key_id"
assert_file_contains "retire-apply-report-status" "$RETIRE_APPLY_JSON" '"status": "PASS"'
assert_file_contains "retire-apply-report-new-status" "$RETIRE_APPLY_JSON" '"status_after": "retired"'
assert_eq "retire-apply-report-mode" "$(file_mode "$RETIRE_APPLY_JSON")" "600"
assert_no_secret "retire-report-no-pass-secret" "$SEC_PASS1" "$RETIRE_APPLY_JSON" "$RETIRE_KEYRING"
assert_no_secret "retire-report-no-mac-secret" "$SEC_MAC_HOOK1" "$RETIRE_APPLY_JSON" "$RETIRE_KEYRING"

# Idempotent already-retired, and keyring remains valid/checkable.
run_cmd bash "$KEYRING" check --keyring "$RETIRE_KEYRING"
expect_ok "check-after-retire"
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id kms-1 \
    --logical-dir "$REKEY_HOOK_DIR"
expect_ok "retire-already-retired-idempotent"
assert_contains "retire-already-retired-idempotent" "action=already_retired"

# Retire the rotated-out MAC hook key too (unreferenced after rekey).
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id mac-hook-1 \
    --logical-dir "$REKEY_HOOK_DIR" --apply --confirm-retire
expect_ok "retire-mac-hook-after-rekey"
assert_eq "retire-mac-hook-status" "$(awk -F '\t' '$1 == "mac-hook-1" { print $8 }' "$RETIRE_KEYRING")" "retired"
assert_file "retire-mac-hook-key-material-retained" "$MAC_HOOK_DIR/mac-hook-1.key"

# Retiring the last/active key still used by artifacts is refused.
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id kms-2 \
    --logical-dir "$REKEY_HOOK_DIR"
expect_fail_substr "retire-last-active-used-key-refused" "RETIRE_REFUSED"
run_cmd bash "$KEYRING" retire --keyring "$RETIRE_KEYRING" --key-id mac-hook-2 \
    --logical-dir "$REKEY_HOOK_DIR"
expect_fail_substr "retire-last-active-mac-refused" "RETIRE_REFUSED"

# Verify-all still passes with retired old keys in keyring (unused by rekeyed
# artifact and safe new-epoch artifact).
run_cmd bash "$KEYRING" verify-all --keyring "$RETIRE_KEYRING" \
    --logical-dir "$REKEY_HOOK_DIR" --logical-dir "$LOGICAL_SAFE_NEW"
expect_ok "verify-all-with-retired-unused-keys"

# Report mode/no secrets across all JSON reports.
for r in "$REPORT_DIR"/*.json; do
    [ -f "$r" ] || continue
    m=$(file_mode "$r")
    if [ "$m" != "600" ]; then
        fail "reports-mode-600" "report $r has mode $m"
    fi
done
pass "reports-mode-600"
assert_no_secret "sweep-pass1-secret" "$SEC_PASS1" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING" \
    "$LOGICAL_KMS_OLD" "$LOGICAL_KMS_NEW" "$REKEY_HOOK_DIR" "$REKEY_FILE_DIR" "$LOGICAL_PASS" "$LOGICAL_V3"
assert_no_secret "sweep-pass2-secret" "$SEC_PASS2" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING" \
    "$LOGICAL_KMS_OLD" "$LOGICAL_KMS_NEW" "$REKEY_HOOK_DIR" "$REKEY_FILE_DIR" "$LOGICAL_PASS" "$LOGICAL_V3"
assert_no_secret "sweep-mac1-secret" "$SEC_MAC1" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING" \
    "$LOGICAL_KMS_OLD" "$REKEY_FILE_DIR"
assert_no_secret "sweep-mac2-secret" "$SEC_MAC2" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING" \
    "$LOGICAL_SAFE_NEW"
assert_no_secret "sweep-machook1-secret" "$SEC_MAC_HOOK1" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING"
assert_no_secret "sweep-machook2-secret" "$SEC_MAC_HOOK2" "$ALL_LOG" "$REPORT_DIR" "$BASE_KEYRING" "$RETIRE_KEYRING"
assert_no_secret "sweep-wrong-pass" "$SEC_WRONG" "$ALL_LOG" "$REPORT_DIR"
assert_no_secret "sweep-wrong-mac" "$SEC_MAC_WRONG" "$ALL_LOG" "$REPORT_DIR"

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
exit 0
