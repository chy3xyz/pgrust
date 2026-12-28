#!/usr/bin/env bash
# Offline tests for scripts/ops/prune_backup_stores.sh.
# Uses synthetic manifest/object fixtures and real SHA-256 tools; no server,
# Docker, network, OpenSSL, or passphrase/MAC key required.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PRUNE="$SCRIPT_DIR/prune_backup_stores.sh"

usage() {
    cat <<'EOF'
Usage: test_prune_backup_stores.sh [--help]

Run offline tests for scripts/ops/prune_backup_stores.sh using synthetic
basebackup/WAL manifest fixtures (no server, Docker, network, or secrets).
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
if [ ! -f "$PRUNE" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$PRUNE" >&2
    exit 1
fi

unset PRUNE_BASEBACKUP_DIR PRUNE_WAL_ARCHIVE_DIR PRUNE_NOW_EPOCH

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-prune-stores-test.XXXXXX")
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
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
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

assert_stays() {
    local case_name=$1 hay needle
    if [ "$#" -eq 2 ]; then
        hay=$LAST_OUT
        needle=$2
    else
        hay=$2
        needle=$3
    fi
    case "$hay" in
        *"$needle"*) fail "$case_name" "unexpected '$needle' in output: $hay" ;;
    esac
    pass "$case_name"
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

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        printf 'no-sha256-tool\n'
        return 1
    fi
}

iso_of_epoch() {
    local epoch=$1 out=""
    if out=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    python3 - "$epoch" <<'PY'
import datetime
import sys
print(datetime.datetime.fromtimestamp(int(sys.argv[1]), tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
}

epoch_of_iso() {
    local iso=$1 out=""
    if out=$(date -u -d "$iso" +%s 2>/dev/null) && [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null) && [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    python3 - "$iso" <<'PY'
import datetime
import sys
print(int(datetime.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()))
PY
}

# Fixed synthetic values for non-integrity-checked manifest fields.
FAKE_PSHA=1111111111111111111111111111111111111111111111111111111111111111
FAKE_BLSHA=2222222222222222222222222222222222222222222222222222222222222222
FAKE_CMAC=3333333333333333333333333333333333333333333333333333333333333333

T0=$(epoch_of_iso "2026-12-28T00:00:00Z")
T_ONE_HOUR=$((T0 + 3600))
T_TWO_HOURS=$((T0 + 7200))
T_THREE_HOURS=$((T0 + 10800))
T_FOUR_HOURS=$((T0 + 14400))
T_TEN_HOURS=$((T0 + 36000))

base_add() {
    local root=$1 label=$2 epoch=$3 version=${4:-v2} body=${5:-ciphertext-$2}
    local dir="$root/$label" iso obj sha bytes
    mkdir -p "$dir"
    iso=$(iso_of_epoch "$epoch")
    obj="$dir/basebackup.tar.enc"
    printf '%s\n' "$body" > "$obj"
    chmod 600 "$obj"
    sha=$(sha256_file "$obj")
    bytes=$(wc -c < "$obj" | tr -d ' ')
    if [ "$version" = v3 ]; then
        {
            printf '# format=pgrust-basebackup-manifest-v3\n'
            printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$iso" "$label" basebackup.tar.enc "$FAKE_PSHA" 123 "$FAKE_BLSHA" "$sha" "$bytes" \
                openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC" independent kid:w236
        } > "$dir/basebackup-manifest.tsv"
    else
        {
            printf '# format=pgrust-basebackup-manifest-v2\n'
            printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$iso" "$label" basebackup.tar.enc "$FAKE_PSHA" 123 "$FAKE_BLSHA" "$sha" "$bytes" \
                openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC"
        } > "$dir/basebackup-manifest.tsv"
    fi
    chmod 600 "$dir/basebackup-manifest.tsv"
}

wal_init() {
    local root=$1 version=${2:-v2}
    mkdir -p "$root"
    if [ "$version" = v3 ]; then
        {
            printf '# format=pgrust-wal-archive-manifest-v3\n'
            printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
        } > "$root/wal-archive-manifest.tsv"
    else
        {
            printf '# format=pgrust-wal-archive-manifest-v2\n'
            printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        } > "$root/wal-archive-manifest.tsv"
    fi
    chmod 600 "$root/wal-archive-manifest.tsv"
}

wal_add() {
    local root=$1 name=$2 epoch=$3 version=${4:-v2} body=${5:-walcipher-$2}
    local iso obj sha bytes
    iso=$(iso_of_epoch "$epoch")
    obj="$root/${name}.enc"
    printf '%s\n' "$body" > "$obj"
    chmod 600 "$obj"
    sha=$(sha256_file "$obj")
    bytes=$(wc -c < "$obj" | tr -d ' ')
    if [ "$version" = v3 ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$iso" "$name" "${name}.enc" "$FAKE_PSHA" 123 "$sha" "$bytes" \
            openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC" independent kid:w236 >> "$root/wal-archive-manifest.tsv"
    else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$iso" "$name" "${name}.enc" "$FAKE_PSHA" 123 "$sha" "$bytes" \
            openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC" >> "$root/wal-archive-manifest.tsv"
    fi
}

new_case() {
    CASE="$TMPROOT/$1"
    mkdir -p "$CASE"
}

dir_hash() {
    local dir=$1
    (
        cd "$dir" || exit 1
        find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do
            printf '%s ' "$f"
            sha256_file "$f"
        done
    )
}

# --- Help / usage / destructive guard ---------------------------------------

run_cmd bash "$PRUNE" --help
expect_ok "help"
assert_contains "help" "$LAST_OUT" "--basebackup-dir DIR"
assert_contains "help" "$LAST_OUT" "--wal-archive-dir DIR"
assert_contains "help" "$LAST_OUT" "--confirm-retention"
assert_contains "help" "$LAST_OUT" "LOCAL MUTABLE"
assert_contains "help" "$LAST_OUT" "Immutable/offsite"
pass "help-content"

run_cmd bash "$PRUNE"
expect_fail_rc_substr "no-args-usage" 2 "at least one of --basebackup-dir or --wal-archive-dir"
run_cmd bash "$PRUNE" --bogus-option
expect_fail_rc_substr "unknown-option" 2 "unknown option"

new_case guard-base
BASE="$CASE/base"
base_add "$BASE" b1 "$T0"
base_add "$BASE" b2 "$T_ONE_HOUR"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --apply
expect_fail_rc_substr "apply-without-confirm" 2 "--apply requires --confirm-retention"
assert_file "apply-without-confirm-no-mutation" "$BASE/b1/basebackup.tar.enc"
assert_file "apply-without-confirm-no-mutation" "$BASE/b2/basebackup.tar.enc"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --confirm-retention
expect_fail_rc_substr "confirm-without-apply" 2 "--confirm-retention requires --apply"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --apply --confirm-retention --check
expect_fail_rc_substr "apply-check-conflict" 2 "incompatible with --check"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --apply --confirm-retention --dry-run
expect_fail_rc_substr "apply-dryrun-conflict" 2 "incompatible with --dry-run"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --check --dry-run
expect_fail_rc_substr "check-dryrun-conflict" 2 "mutually exclusive"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 0
expect_fail_rc_substr "keep-last-zero" 2 "--keep-last must be >= 1"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last abc
expect_fail_rc_substr "keep-last-noninteger" 2 "--keep-last must be a non-negative integer"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --max-age-seconds -5
expect_fail_rc_substr "max-age-negative" 2 "--max-age-seconds must be a non-negative integer"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --now-epoch nope
expect_fail_rc_substr "now-epoch-invalid" 2 "--now-epoch must be a non-negative integer"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --now-epoch 123 --now-epoch 456
expect_fail_rc_substr "now-epoch-duplicate" 2 "duplicate --now-epoch"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-protect-since-time 2026-12-28
expect_fail_rc_substr "protect-since-invalid" 2 "--wal-protect-since-time must be a UTC timestamp"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --basebackup-dir "$BASE"
expect_fail_rc_substr "duplicate-base-dir" 2 "duplicate --basebackup-dir"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --offsite-dir "$CASE/offsite"
expect_fail_rc_substr "offsite-dir-refused" 2 "operator-managed"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --offsite-prune
expect_fail_rc_substr "offsite-prune-refused" 2 "operator-managed"

# WAL-only prune refused with clear error; no mutation.
new_case wal-only
WALONLY="$CASE/wal"
wal_init "$WALONLY"
wal_add "$WALONLY" 000000010000000000000001 "$T0"
before=$(dir_hash "$WALONLY")
run_cmd bash "$PRUNE" --wal-archive-dir "$WALONLY"
expect_fail_substr "wal-only-refused" "WAL archive pruning requires --basebackup-dir"
run_cmd bash "$PRUNE" --wal-archive-dir "$WALONLY" --apply --confirm-retention
expect_fail_substr "wal-only-apply-refused" "WAL archive pruning requires --basebackup-dir"
after=$(dir_hash "$WALONLY")
if [ "$before" != "$after" ]; then
    fail "wal-only-unchanged" "WAL archive changed on refused run"
fi
pass "wal-only-unchanged"

run_cmd bash "$PRUNE" --basebackup-dir "$TMPROOT/does-not-exist"
expect_fail_substr "missing-base-root" "does not exist or is not a directory"
new_case symlink-root-target
mkdir -p "$CASE/real"
base_add "$CASE/real" b1 "$T0"
ln -s "$CASE/real" "$CASE/link"
run_cmd bash "$PRUNE" --basebackup-dir "$CASE/link"
expect_fail_substr "symlink-base-root" "basebackup directory is a symlink"

# --- Dry-run / check / report ---------------------------------------------

new_case dry
BASE="$CASE/base"
base_add "$BASE" t0 "$T0"
base_add "$BASE" t1 "$T_ONE_HOUR"
base_add "$BASE" t2 "$T_TWO_HOURS"
base_add "$BASE" t3 "$T_THREE_HOURS" v3
before=$(dir_hash "$BASE")
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --now-epoch "$T_THREE_HOURS"
expect_ok "dry-run-default"
assert_contains "dry-run-default" "$LAST_OUT" "basebackup label=t0"
assert_contains "dry-run-default" "action=prune"
assert_contains "dry-run-default" "DRY_RUN"
assert_contains "dry-run-default" "local mutable"
assert_contains "dry-run-default" "t3"
after=$(dir_hash "$BASE")
if [ "$before" != "$after" ]; then
    fail "dry-run-no-writes" "store changed during dry-run"
fi
pass "dry-run-no-writes"
assert_no_path "dry-run-no-quarantine" "$BASE/.prune-quarantine.test"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --check --now-epoch "$T_THREE_HOURS"
expect_ok "check-mode"
assert_contains "check-mode" "$LAST_OUT" "CHECK_OK"
after=$(dir_hash "$BASE")
if [ "$before" != "$after" ]; then
    fail "check-no-writes" "store changed during --check"
fi
pass "check-no-writes"

REPORT="$CASE/report.json"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --dry-run --now-epoch "$T_THREE_HOURS" --report-json "$REPORT"
expect_ok "dry-run-report"
assert_file "dry-run-report" "$REPORT"
mode=$(file_mode "$REPORT")
if [ "$mode" != "600" ]; then
    fail "dry-run-report-mode" "expected 0600, got $mode"
fi
pass "dry-run-report-mode"
report_text=$(cat "$REPORT")
assert_contains "dry-run-report" "$report_text" '"schema": "pgrust-backup-store-prune-report-v1"'
assert_contains "dry-run-report" "$report_text" '"status": "planned"'
assert_contains "dry-run-report" "$report_text" '"mode": "dry-run"'
assert_contains "dry-run-report" "$report_text" '"label": "t0"'
assert_contains "dry-run-report" "$report_text" '"result": "planned"'
assert_contains "dry-run-report" "$report_text" '"result": "retained"'
assert_contains "dry-run-report" "$report_text" '"bytes_prune":'
assert_contains "dry-run-report" "$report_text" '"offsite_or_immutable_modified": false'
age=$(find "$CASE" -maxdepth 1 -name 'report.json.tmp.*' -print)
if [ -n "$age" ]; then
    fail "dry-run-report-no-temp" "report temp file left behind: $age"
fi
pass "dry-run-report-no-temp"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --report-json "$BASE/report-inside.json"
expect_fail_substr "report-inside-store-refused" "must be outside the basebackup store"
assert_no_path "report-inside-not-created" "$BASE/report-inside.json"

ln -s "$CASE/real-report.json" "$CASE/link-report.json"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --report-json "$CASE/link-report.json"
expect_fail_substr "report-symlink-refused" "refusing symlink --report-json"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --report-json "$CASE/no-such-dir/report.json"
expect_fail_substr "report-parent-missing" "parent directory is missing"

# --- Basebackup retention policy -------------------------------------------

new_case policy
BASE="$CASE/base"
base_add "$BASE" t0 "$T0"
base_add "$BASE" t1 "$T_ONE_HOUR"
base_add "$BASE" t2 "$T_TWO_HOURS"
base_add "$BASE" t3 "$T_THREE_HOURS" v3
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --now-epoch "$T_THREE_HOURS"
expect_ok "policy-keep-last"
assert_contains "policy-keep-last" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z" 
assert_contains "policy-keep-last" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z bytes=14 action=prune reason=beyond-keep-last"
assert_contains "policy-keep-last" "basebackup label=t1 recorded_at=2026-12-28T01:00:00Z bytes=14 action=prune"
assert_contains "policy-keep-last" "basebackup label=t2 recorded_at=2026-12-28T02:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "policy-keep-last" "basebackup label=t3 recorded_at=2026-12-28T03:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "policy-keep-last" "basebackup_prune=2"
assert_contains "policy-keep-last" "basebackup_keep=2"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --max-age-seconds 3600 --now-epoch "$T_THREE_HOURS"
expect_ok "policy-max-age"
assert_contains "policy-max-age" "basebackup label=t3 recorded_at=2026-12-28T03:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "policy-max-age" "basebackup label=t2 recorded_at=2026-12-28T02:00:00Z bytes=14 action=keep reason=within-max-age"
assert_contains "policy-max-age" "basebackup label=t1 recorded_at=2026-12-28T01:00:00Z bytes=14 action=prune reason=older-than-max-age"
assert_contains "policy-max-age" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z bytes=14 action=prune reason=older-than-max-age"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --protect-label t1 --now-epoch "$T_THREE_HOURS"
expect_ok "policy-protect-label"
assert_contains "policy-protect-label" "basebackup label=t3 recorded_at=2026-12-28T03:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "policy-protect-label" "basebackup label=t1 recorded_at=2026-12-28T01:00:00Z bytes=14 action=keep reason=protect-label"
assert_contains "policy-protect-label" "basebackup label=t2 recorded_at=2026-12-28T02:00:00Z bytes=14 action=prune"
assert_contains "policy-protect-label" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z bytes=14 action=prune"

PLIST="$CASE/protect.txt"
{
    printf '# protected labels\n'
    printf '\n'
    printf 't0\n'
    printf 't1\n'
} > "$PLIST"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --protect-labels "$PLIST" --now-epoch "$T_THREE_HOURS"
expect_ok "policy-protect-labels-file"
assert_contains "policy-protect-labels-file" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z bytes=14 action=keep reason=protect-label"
assert_contains "policy-protect-labels-file" "basebackup label=t1 recorded_at=2026-12-28T01:00:00Z bytes=14 action=keep reason=protect-label"
assert_contains "policy-protect-labels-file" "basebackup label=t2 recorded_at=2026-12-28T02:00:00Z bytes=14 action=prune"
assert_contains "policy-protect-labels-file" "basebackup_keep=3"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 4 --protect-label not-there --now-epoch "$T_THREE_HOURS"
expect_ok "policy-unknown-protect-warns"
assert_contains "policy-unknown-protect-warns" "protected label 'not-there' is not present"
assert_contains "policy-unknown-protect-warns" "basebackup_prune=0"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --max-age-seconds 0 --now-epoch "$T_TEN_HOURS"
expect_ok "policy-newest-always-kept"
assert_contains "policy-newest-always-kept" "basebackup label=t3 recorded_at=2026-12-28T03:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "policy-newest-always-kept" "basebackup_prune=3"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --protect-labels "$CASE/missing.txt"
expect_fail_substr "protect-file-missing" "not a regular readable file"
printf 't1\nbad label!!\n' > "$CASE/bad-protect.txt"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --protect-labels "$CASE/bad-protect.txt"
expect_fail_substr "protect-file-invalid-label" "invalid label 'bad label!!'"
ln -s "$PLIST" "$CASE/link-protect.txt"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --protect-labels "$CASE/link-protect.txt"
expect_fail_substr "protect-file-symlink" "file is a symlink"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --protect-label "bad/label"
expect_fail_rc_substr "protect-label-invalid" 2 "invalid --protect-label"

# Environment now override and flag precedence.
run_cmd env PRUNE_NOW_EPOCH=$((T0 + 7200)) bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --max-age-seconds 3600
expect_ok "now-env"
assert_contains "now-env" "basebackup label=t3 recorded_at=2026-12-28T03:00:00Z bytes=14 action=keep reason=keep-last"
assert_contains "now-env" "basebackup label=t2 recorded_at=2026-12-28T02:00:00Z bytes=14 action=keep reason=within-max-age"
assert_contains "now-env" "basebackup label=t1 recorded_at=2026-12-28T01:00:00Z bytes=14 action=keep reason=within-max-age"
assert_contains "now-env" "basebackup label=t0 recorded_at=2026-12-28T00:00:00Z bytes=14 action=prune reason=older-than-max-age"
assert_contains "now-env" "basebackup_prune=1"
run_cmd env PRUNE_NOW_EPOCH=not-a-number bash "$PRUNE" --basebackup-dir "$BASE"
expect_fail_rc_substr "now-env-invalid" 2 "PRUNE_NOW_EPOCH must be a non-negative integer"
run_cmd env PRUNE_NOW_EPOCH=$((T0 + 7200)) bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --max-age-seconds 0 --now-epoch "$T_TEN_HOURS"
expect_ok "now-flag-overrides-env"
assert_contains "now-flag-overrides-env" "basebackup_prune=3"

# --- Apply + idempotency + quarantine cleanup ------------------------------

new_case apply
BASE="$CASE/base"
base_add "$BASE" a0 "$T0"
base_add "$BASE" a1 "$T_ONE_HOUR"
base_add "$BASE" a2 "$T_TWO_HOURS" v3
base_add "$BASE" a3 "$T_THREE_HOURS"
REPORT="$CASE/apply-report.json"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --apply --confirm-retention --now-epoch "$T_THREE_HOURS" --report-json "$REPORT"
expect_ok "apply-base"
assert_no_path "apply-base-removed" "$BASE/a0" "$BASE/a1"
assert_file "apply-base-kept-a2" "$BASE/a2/basebackup.tar.enc"
assert_file "apply-base-kept-a3" "$BASE/a3/basebackup.tar.enc"
assert_no_path "apply-base-no-quarantine" "$BASE/.prune-quarantine.leftover"
leftover=$(find "$BASE" -maxdepth 1 -name '.prune-quarantine.*' -print)
if [ -n "$leftover" ]; then
    fail "apply-base-quarantine-cleaned" "quarantine leftover: $leftover"
fi
pass "apply-base-quarantine-cleaned"
report_text=$(cat "$REPORT")
assert_contains "apply-report" "$report_text" '"status": "applied"'
assert_contains "apply-report" "$report_text" '"mode": "apply"'
assert_contains "apply-report" "$report_text" '"pruned": 2'
assert_contains "apply-report" "$report_text" '"label": "a0"'
assert_contains "apply-report" "$report_text" '"result": "pruned"'
assert_contains "apply-report" "$report_text" '"result": "retained"'
mode=$(file_mode "$REPORT")
if [ "$mode" != "600" ]; then
    fail "apply-report-mode" "expected 0600, got $mode"
fi
pass "apply-report-mode"
assert_contains "apply-summary" "$LAST_OUT" "PRUNE_APPLIED"
assert_contains "apply-summary" "$LAST_OUT" "basebackup_pruned=2"

snapshot=$(dir_hash "$BASE")
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 2 --apply --confirm-retention --now-epoch "$T_THREE_HOURS"
expect_ok "apply-idempotent-rerun"
assert_contains "apply-idempotent-rerun" "basebackup_prune=0"
assert_contains "apply-idempotent-rerun" "basebackup_pruned=0"
after=$(dir_hash "$BASE")
if [ "$snapshot" != "$after" ]; then
    fail "apply-idempotent-unchanged" "store changed on idempotent rerun"
fi
pass "apply-idempotent-unchanged"

# --- WAL restore-window boundary -------------------------------------------

SEG_OLD=000000010000000000000001
SEG_BOUND=000000010000000000000002
SEG_NEW=000000010000000000000003
SEG_BK=000000010000000000000004
HIST=00000002.history
BAK_OLD=${SEG_OLD}.00000028.backup
BAK_LATEST=${SEG_BK}.00000028.backup
PGRC_KEPT=${SEG_BOUND}.00802690.pgrc
PGRC_OLD=${SEG_OLD}.00802690.pgrc

make_wal_fixture() {
    local root=$1 version=${2:-v2}
    wal_init "$root" "$version"
    wal_add "$root" "$SEG_OLD" "$((T_THREE_HOURS - 1))" v2
    wal_add "$root" "$SEG_BOUND" "$T_THREE_HOURS" v2
    wal_add "$root" "$SEG_NEW" "$((T_THREE_HOURS + 200))" v2
    wal_add "$root" "$HIST" "$((T0 + 100))" v2
    wal_add "$root" "$BAK_OLD" "$((T0 + 200))" v2
    wal_add "$root" "$BAK_LATEST" "$((T0 + 300))" v2
    wal_add "$root" "$PGRC_KEPT" "$((T0 + 400))" v2
    wal_add "$root" "$PGRC_OLD" "$((T0 + 500))" v2
}

new_case wal-boundary
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_TWO_HOURS"
base_add "$BASE" b2 "$T_FOUR_HOURS"
WAL="$CASE/wal"
make_wal_fixture "$WAL"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --now-epoch "$T_FOUR_HOURS"
expect_ok "wal-boundary-plan"
assert_contains "wal-boundary-plan" "basebackup label=b2 recorded_at=2026-12-28T04:00:00Z bytes=14 action=keep"
assert_contains "wal-boundary-plan" "basebackup label=b1 recorded_at=2026-12-28T02:00:00Z bytes=14 action=prune"
assert_contains "wal-boundary-plan" "wal-boundary epoch=$T_THREE_HOURS utc=2026-12-28T03:00:00Z oldest_retained_label=b2 oldest_retained_recorded_at=2026-12-28T04:00:00Z safety_margin_seconds=3600"
assert_contains "wal-boundary-plan" "wal filename=$SEG_OLD received_at=2026-12-28T02:59:59Z bytes=35 action=prune reason=older-than-restore-boundary"
assert_contains "wal-boundary-plan" "wal filename=$SEG_BOUND received_at=2026-12-28T03:00:00Z bytes=35 action=keep reason=within-restore-window"
assert_contains "wal-boundary-plan" "wal filename=$SEG_NEW received_at=2026-12-28T03:03:20Z bytes=35 action=keep reason=within-restore-window"
assert_contains "wal-boundary-plan" "wal filename=$HIST received_at=2026-12-28T00:01:40Z bytes=27 action=keep reason=timeline-history-protected"
assert_contains "wal-boundary-plan" "wal filename=$BAK_OLD received_at=2026-12-28T00:03:20Z bytes=51 action=prune reason=older-than-restore-boundary"
assert_contains "wal-boundary-plan" "wal filename=$BAK_LATEST received_at=2026-12-28T00:05:00Z bytes=51 action=keep reason=latest-backup-history-protected"
assert_contains "wal-boundary-plan" "wal filename=$PGRC_KEPT received_at=2026-12-28T00:06:40Z bytes=49 action=keep reason=pgrc-for-kept-segment"
assert_contains "wal-boundary-plan" "wal filename=$PGRC_OLD received_at=2026-12-28T00:08:20Z bytes=49 action=prune reason=older-than-restore-boundary"
assert_contains "wal-boundary-plan" "wal_entries=8 wal_keep=5 wal_prune=3"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --wal-protect-since-time 2026-12-28T02:30:00Z --now-epoch "$T_FOUR_HOURS"
expect_ok "wal-protect-since-expands"
assert_contains "wal-protect-since-expands" "wal-boundary epoch=$((T0 + 9000)) utc=2026-12-28T02:30:00Z"
assert_contains "wal-protect-since-expands" "wal filename=$SEG_OLD received_at=2026-12-28T02:59:59Z bytes=35 action=keep reason=within-restore-window"
assert_contains "wal-protect-since-expands" "wal_prune=1"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --wal-protect-since-time 2026-12-28T03:30:00Z --now-epoch "$T_FOUR_HOURS"
expect_ok "wal-protect-since-never-shrinks"
assert_contains "wal-protect-since-never-shrinks" "wal-boundary epoch=$T_THREE_HOURS utc=2026-12-28T03:00:00Z"

run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --wal-safety-margin-seconds 0 --now-epoch "$T_FOUR_HOURS"
expect_ok "wal-safety-margin-zero"
assert_contains "wal-safety-margin-zero" "wal-boundary epoch=$T_FOUR_HOURS utc=2026-12-28T04:00:00Z"
assert_contains "wal-safety-margin-zero" "wal filename=$SEG_BOUND received_at=2026-12-28T03:00:00Z bytes=35 action=prune"
assert_contains "wal-safety-margin-zero" "wal filename=$SEG_NEW received_at=2026-12-28T03:03:20Z bytes=35 action=prune"
assert_contains "wal-safety-margin-zero" "wal_prune=6"

# V3 WAL manifest accepted.
new_case wal-v3
BASE="$CASE/base"
base_add "$BASE" b2 "$T_FOUR_HOURS"
WAL="$CASE/wal"
wal_init "$WAL" v3
wal_add "$WAL" 000000010000000000000003 "$((T_THREE_HOURS + 200))" v3
wal_add "$WAL" 000000010000000000000001 "$((T_THREE_HOURS - 1))" v3
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --now-epoch "$T_FOUR_HOURS"
expect_ok "wal-v3-accepted"
assert_contains "wal-v3-accepted" "action=prune"
assert_contains "wal-v3-accepted" "wal_prune=1"

# All-WAL-prune refused.
new_case wal-all
BASE="$CASE/base"
base_add "$BASE" bnew "$T_TEN_HOURS"
WAL="$CASE/wal"
wal_init "$WAL"
wal_add "$WAL" 000000010000000000000001 "$T0"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --now-epoch "$T_TEN_HOURS"
expect_fail_substr "wal-prune-all-refused" "refusing to prune all WAL archive entries"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --now-epoch "$T_TEN_HOURS" --apply --confirm-retention
expect_fail_substr "wal-prune-all-apply-refused" "refusing to prune all WAL archive entries"
assert_file "wal-prune-all-unchanged" "$WAL/000000010000000000000001.enc"

# --- Apply WAL + manifest rewrite + idempotency ----------------------------

new_case wal-apply
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_TWO_HOURS"
base_add "$BASE" b2 "$T_FOUR_HOURS"
WAL="$CASE/wal"
make_wal_fixture "$WAL"
REPORT="$CASE/wal-apply-report.json"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS" --report-json "$REPORT"
expect_ok "apply-wal"
assert_no_path "apply-wal-removed-base" "$BASE/b0" "$BASE/b1"
assert_file "apply-wal-kept-base" "$BASE/b2/basebackup.tar.enc"
assert_no_path "apply-wal-removed-objs" "$WAL/${SEG_OLD}.enc" "$WAL/${BAK_OLD}.enc" "$WAL/${PGRC_OLD}.enc"
assert_file "apply-wal-kept-objs" "$WAL/${SEG_BOUND}.enc" "$WAL/${SEG_NEW}.enc" "$WAL/${HIST}.enc" "$WAL/${BAK_LATEST}.enc" "$WAL/${PGRC_KEPT}.enc"
assert_file "apply-wal-manifest" "$WAL/wal-archive-manifest.tsv"
assert_no_path "apply-wal-no-temp" "$WAL/.wal-archive-manifest.tsv.prune.tmp"
leftover=$(find "$WAL" "$BASE" -maxdepth 1 -name '.prune-quarantine.*' -print)
if [ -n "$leftover" ]; then
    fail "apply-wal-quarantine-cleaned" "quarantine leftover: $leftover"
fi
pass "apply-wal-quarantine-cleaned"
remaining_tmp=$(find "$WAL" -maxdepth 1 -name '.wal-archive-manifest.tsv.prune.*' -print)
if [ -n "$remaining_tmp" ]; then
    fail "apply-wal-temp-cleaned" "manifest temp leftover: $remaining_tmp"
fi
pass "apply-wal-temp-cleaned"
manifest=$(cat "$WAL/wal-archive-manifest.tsv")
assert_contains "apply-wal-manifest-content" "$manifest" "# format=pgrust-wal-archive-manifest-v2"
assert_contains "apply-wal-manifest-content" "$SEG_BOUND"
assert_contains "apply-wal-manifest-content" "$SEG_NEW"
assert_contains "apply-wal-manifest-content" "$HIST"
assert_contains "apply-wal-manifest-content" "$BAK_LATEST"
assert_contains "apply-wal-manifest-content" "$PGRC_KEPT"
assert_stays "apply-wal-manifest-pruned-lines" "$manifest" "$SEG_OLD"
assert_stays "apply-wal-manifest-pruned-lines" "$manifest" "$PGRC_OLD"
assert_stays "apply-wal-manifest-pruned-lines" "$manifest" "$BAK_OLD"
assert_contains "apply-wal-summary" "$LAST_OUT" "wal_pruned=3"
assert_contains "apply-wal-summary" "$LAST_OUT" "PRUNE_APPLIED"
report_text=$(cat "$REPORT")
assert_contains "apply-wal-report" "$report_text" '"wal_boundary_epoch": '$T_THREE_HOURS''
assert_contains "apply-wal-report" "$report_text" '"pruned": 3'
assert_contains "apply-wal-report" "$report_text" '"filename": "000000010000000000000001"'

manifest_snapshot=$(sha256_file "$WAL/wal-archive-manifest.tsv")
objects_snapshot=$(dir_hash "$WAL")
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_ok "apply-wal-idempotent"
assert_contains "apply-wal-idempotent" "wal_prune=0"
assert_contains "apply-wal-idempotent" "wal_pruned=0"
assert_contains "apply-wal-idempotent" "basebackup_prune=0"
if [ "$manifest_snapshot" != "$(sha256_file "$WAL/wal-archive-manifest.tsv")" ]; then
    fail "apply-wal-idempotent-manifest" "manifest changed on idempotent rerun"
fi
pass "apply-wal-idempotent-manifest"
if [ "$objects_snapshot" != "$(dir_hash "$WAL")" ]; then
    fail "apply-wal-idempotent-objects" "objects changed on idempotent rerun"
fi
pass "apply-wal-idempotent-objects"

# --- Fail-closed negatives ---------------------------------------------------

fresh_pair() {
    local c=$1
    mkdir -p "$c"
    BASE="$c/base"
    WAL="$c/wal"
    base_add "$BASE" b0 "$T0"
    base_add "$BASE" b1 "$T_FOUR_HOURS"
    make_wal_fixture "$WAL"
}

new_case neg-base-tamper
fresh_pair "$CASE"
printf 'tampered\n' >> "$BASE/b0/basebackup.tar.enc"
before=$(dir_hash "$CASE")
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_fail_substr "neg-base-sha-apply" "ciphertext sha256 mismatch for basebackup 'b0'"
after=$(dir_hash "$CASE")
if [ "$before" != "$after" ]; then
    fail "neg-base-sha-no-mutation" "store changed after failed preflight"
fi
pass "neg-base-sha-no-mutation"

new_case neg-base-manifest-header
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
printf '# format=pgrust-basebackup-manifest-v1\n' > "$BASE/b0/basebackup-manifest.tsv"
chmod 600 "$BASE/b0/basebackup-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --apply --confirm-retention
expect_fail_substr "neg-base-header" "invalid basebackup manifest header"
assert_file "neg-base-header-untouched" "$BASE/b0/basebackup.tar.enc"

new_case neg-base-malformed
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
printf 'garbage\n' >> "$BASE/b0/basebackup-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-record" "invalid basebackup manifest record"

new_case neg-base-bad-mac
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
sed 's/3333333333333333333333333333333333333333333333333333333333333333/nothex/' "$BASE/b0/basebackup-manifest.tsv" > "$BASE/b0/new.tsv"
mv "$BASE/b0/new.tsv" "$BASE/b0/basebackup-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-mac-field" "missing/invalid ciphertext_mac"

new_case neg-base-label-mismatch
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
sed 's/^\([^\t]*\)\tb0\t/\1\tb9\t/' "$BASE/b0/basebackup-manifest.tsv" > "$BASE/b0/new.tsv"
mv "$BASE/b0/new.tsv" "$BASE/b0/basebackup-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-label-dir" "does not match directory 'b0'"

new_case neg-base-bad-label-dir
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
mkdir -p "$BASE/bad label"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-label-name" "invalid basebackup label directory name"

new_case neg-base-extra
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
printf 'x\n' > "$BASE/b0/extra"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-unaccounted" "unaccounted file in basebackup label directory"

new_case neg-base-symlink-label
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
mkdir -p "$CASE/elsewhere"
ln -s "$CASE/elsewhere" "$BASE/blink"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-symlink-entry" "unexpected symlink in basebackup store"

new_case neg-base-immutable-marker
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
printf '# immutable\n' > "$BASE/b0/immutable-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --apply --confirm-retention
expect_fail_substr "neg-base-immutable-marker" "immutable/offsite manifest found"
assert_file "neg-base-immutable-untouched" "$BASE/b0/basebackup.tar.enc"
assert_file "neg-base-immutable-b1" "$BASE/b1/basebackup.tar.enc"

new_case neg-base-root-immutable
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
printf 'x\n' > "$BASE/immutable-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-root-immutable" "immutable/offsite manifest found in basebackup store"

new_case neg-base-readonly
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
chmod 444 "$BASE/b0/basebackup.tar.enc"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1 --apply --confirm-retention
expect_fail_substr "neg-base-readonly-object" "refusing immutable/read-only basebackup ciphertext object"
assert_file "neg-base-readonly-untouched" "$BASE/b0/basebackup.tar.enc"

new_case neg-base-leftover-quarantine
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
mkdir -p "$BASE/.prune-quarantine.leftover"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-leftover-q" "leftover prune quarantine directory"

new_case neg-base-bytes-mismatch
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
base_add "$BASE" b1 "$T_ONE_HOUR"
# Rewrite manifest ciphertext_bytes to a valid but wrong value.
awk -F '\t' 'BEGIN{OFS="\t"} /^#/ {print; next} {$8=$8+1; print}' "$BASE/b0/basebackup-manifest.tsv" > "$BASE/b0/new.tsv"
mv "$BASE/b0/new.tsv" "$BASE/b0/basebackup-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --keep-last 1
expect_fail_substr "neg-base-bytes" "ciphertext bytes mismatch for basebackup 'b0'"

# WAL negatives.
new_case neg-wal-sha
fresh_pair "$CASE"
printf 'corrupt' >> "$WAL/${SEG_OLD}.enc"
before=$(dir_hash "$CASE")
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_fail_substr "neg-wal-sha" "ciphertext sha256 mismatch for WAL entry"
after=$(dir_hash "$CASE")
if [ "$before" != "$after" ]; then
    fail "neg-wal-sha-no-mutation" "store changed after failed WAL preflight"
fi
pass "neg-wal-sha-no-mutation"
assert_file "neg-wal-sha-base-old-kept" "$BASE/b0/basebackup.tar.enc"

new_case neg-wal-manifest
fresh_pair "$CASE"
printf 'garbage\n' >> "$WAL/wal-archive-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_fail_substr "neg-wal-manifest" "invalid WAL archive manifest record"
assert_file "neg-wal-manifest-old-base" "$BASE/b0/basebackup.tar.enc"
assert_file "neg-wal-manifest-old-obj" "$WAL/${SEG_OLD}.enc"

new_case neg-wal-header
fresh_pair "$CASE"
printf '# format=bad\n' > "$WAL/wal-archive-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1
expect_fail_substr "neg-wal-header" "invalid WAL archive manifest header"

new_case neg-wal-immutable
fresh_pair "$CASE"
printf 'immutable\n' > "$WAL/immutable-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_fail_substr "neg-wal-immutable" "immutable/offsite manifest found in WAL archive store"
assert_file "neg-wal-immutable-old-base" "$BASE/b0/basebackup.tar.enc"
assert_file "neg-wal-immutable-old-obj" "$WAL/${SEG_OLD}.enc"

new_case neg-wal-readonly
fresh_pair "$CASE"
chmod 444 "$WAL/${SEG_OLD}.enc"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1 --apply --confirm-retention --now-epoch "$T_FOUR_HOURS"
expect_fail_substr "neg-wal-readonly" "refusing immutable/read-only WAL archive ciphertext object"
assert_file "neg-wal-readonly-base" "$BASE/b0/basebackup.tar.enc"

new_case neg-wal-symlink
fresh_pair "$CASE"
rm "$WAL/${SEG_OLD}.enc"
ln -s "$WAL/${SEG_NEW}.enc" "$WAL/${SEG_OLD}.enc"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1
expect_fail_substr "neg-wal-symlink-object" "unexpected symlink in WAL archive directory"

new_case neg-wal-unaccounted
fresh_pair "$CASE"
printf 'stray\n' > "$WAL/stray.enc"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1
expect_fail_substr "neg-wal-unaccounted" "unaccounted file in WAL archive directory"

new_case neg-wal-leftover-q
fresh_pair "$CASE"
mkdir -p "$WAL/.prune-quarantine.leftover"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1
expect_fail_substr "neg-wal-leftover-q" "leftover prune quarantine directory"

new_case neg-wal-duplicate
fresh_pair "$CASE"
dup_line=$(grep -F "$SEG_OLD" "$WAL/wal-archive-manifest.tsv" | head -n 1)
printf '%s\n' "$dup_line" >> "$WAL/wal-archive-manifest.tsv"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$WAL" --keep-last 1
expect_fail_substr "neg-wal-duplicate" "duplicate WAL archive manifest record"

new_case neg-same-dir
BASE="$CASE/same"
base_add "$BASE" b0 "$T0"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$BASE" --keep-last 1
expect_fail_substr "neg-same-dir" "must differ"

new_case neg-nested-dir
BASE="$CASE/base"
base_add "$BASE" b0 "$T0"
mkdir -p "$BASE/wal"
run_cmd bash "$PRUNE" --basebackup-dir "$BASE" --wal-archive-dir "$BASE/wal" --keep-last 1
expect_fail_substr "neg-nested-dir" "must not be nested"

# Empty basebackup store fails closed.
new_case neg-empty-base
mkdir -p "$CASE/base"
run_cmd bash "$PRUNE" --basebackup-dir "$CASE/base"
expect_fail_substr "neg-empty-base" "no basebackup labels found"

# Bash syntax check on the operational script.
run_cmd bash -n "$PRUNE"
expect_ok "bash-n-syntax"

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
    exit 1
fi
