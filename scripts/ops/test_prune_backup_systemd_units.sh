#!/usr/bin/env bash
# Offline tests for the W238 scheduled encrypted basebackup/WAL prune systemd
# units, env example, and scripts/ops/prune_backup_stores_systemd.sh wrapper.
# Uses synthetic local manifest/object fixtures and SHA-256 tools; no systemd,
# Docker, network, server, OpenSSL, passphrase, or MAC key required.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
WRAPPER="$SCRIPT_DIR/prune_backup_stores_systemd.sh"
PRUNE="$SCRIPT_DIR/prune_backup_stores.sh"
SERVICE="$REPO_ROOT/deploy/backup/pgrust-backup-prune.service"
TIMER="$REPO_ROOT/deploy/backup/pgrust-backup-prune.timer"
ENV_EXAMPLE="$REPO_ROOT/deploy/backup/pgrust-backup.env.example"

usage() {
    cat <<'EOF'
Usage: test_prune_backup_systemd_units.sh [--help]

Run offline static/unit/wrapper tests for the W238 scheduled encrypted
backup/WAL prune systemd units and env example (no systemd/Docker/network or
secrets required). Exit codes: 0 all passed, 1 failure, 2 usage error.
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
for f in "$WRAPPER" "$PRUNE" "$SERVICE" "$TIMER" "$ENV_EXAMPLE"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing required file: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

unset PRUNE_BASEBACKUP_DIR PRUNE_WAL_ARCHIVE_DIR PRUNE_NOW_EPOCH
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-prune-systemd-test.XXXXXX")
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

# Run wrapper with a clean environment except PATH/HOME and explicit KEY=VALs.
run_wrapper() {
    set +e
    LAST_OUT=$(env -i PATH="$PATH" HOME="$TMPROOT" LC_ALL=C "$@" bash "$WRAPPER" 2>&1)
    LAST_RC=$?
    set -e
    printf 'WRAPPER %s\n%s\nRC=%s\n' "$*" "$LAST_OUT" "$LAST_RC" >> "$ALL_LOG"
}

expect_ok() {
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$1" "expected success, rc=$LAST_RC" "$LAST_OUT"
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

assert_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in: $hay" ;;
    esac
    pass "$case_name"
}

assert_not_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) fail "$case_name" "unexpected '$needle' in: $hay" ;;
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

FAKE_PSHA=1111111111111111111111111111111111111111111111111111111111111111
FAKE_BLSHA=2222222222222222222222222222222222222222222222222222222222222222
FAKE_CMAC=3333333333333333333333333333333333333333333333333333333333333333

NOW=$(date +%s)

base_add() {
    local root=$1 label=$2 epoch=$3 body=${4:-ciphertext-$2}
    local dir="$root/$label" iso obj sha bytes
    mkdir -p "$dir"
    iso=$(iso_of_epoch "$epoch")
    obj="$dir/basebackup.tar.enc"
    printf '%s\n' "$body" > "$obj"
    chmod 600 "$obj"
    sha=$(sha256_file "$obj")
    bytes=$(wc -c < "$obj" | tr -d ' ')
    {
        printf '# format=pgrust-basebackup-manifest-v2\n'
        printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$iso" "$label" basebackup.tar.enc "$FAKE_PSHA" 123 "$FAKE_BLSHA" "$sha" "$bytes" \
            openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC"
    } > "$dir/basebackup-manifest.tsv"
    chmod 600 "$dir/basebackup-manifest.tsv"
}

wal_init() {
    local root=$1
    mkdir -p "$root"
    {
        printf '# format=pgrust-wal-archive-manifest-v2\n'
        printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
    } > "$root/wal-archive-manifest.tsv"
    chmod 600 "$root/wal-archive-manifest.tsv"
}

wal_add() {
    local root=$1 name=$2 epoch=$3 body=${4:-walcipher-$2}
    local iso obj sha bytes
    iso=$(iso_of_epoch "$epoch")
    obj="$root/${name}.enc"
    printf '%s\n' "$body" > "$obj"
    chmod 600 "$obj"
    sha=$(sha256_file "$obj")
    bytes=$(wc -c < "$obj" | tr -d ' ')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$iso" "$name" "${name}.enc" "$FAKE_PSHA" 123 "$sha" "$bytes" \
        openssl-aes-256-cbc none verified hmac-sha256 "$FAKE_CMAC" >> "$root/wal-archive-manifest.tsv"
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

new_case() {
    CASE="$TMPROOT/$1"
    mkdir -p "$CASE"
}

make_three_base() {
    local root=$1
    base_add "$root" b1 $((NOW - 10800))
    base_add "$root" b2 $((NOW - 7200))
    base_add "$root" b3 $((NOW - 3600))
}

make_wal_pair() {
    local root=$1
    wal_init "$root"
    wal_add "$root" 000000010000000000000001 $((NOW - 10000))
    wal_add "$root" 000000010000000000000002 $((NOW - 3000))
}

# Active (non-comment, non-blank) lines of a file.
active_lines() {
    grep -v '^[[:space:]]*#' "$1" | grep -v '^[[:space:]]*$' || true
}

unit_key() {
    local file=$1 section=$2 key=$3
    awk -v sec="$section" -v k="$key" '
        /^\[/ { cur=$0; next }
        cur == "[" sec "]" && index($0, k "=") == 1 {
            sub(/^[^=]*=/, "", $0);
            print;
            exit;
        }
    ' "$file"
}

unit_key_count() {
    local file=$1 section=$2 key=$3
    awk -v sec="$section" -v k="$key" '
        /^\[/ { cur=$0; next }
        cur == "[" sec "]" && index($0, k "=") == 1 { n++ }
        END { print n + 0 }
    ' "$file"
}

service_env_default() {
    local key=$1
    awk -v k="$key" '
        /^\[/ { cur=$0; next }
        cur == "[Service]" && index($0, "Environment=" k "=") == 1 {
            sub(/^Environment=[^=]*=/, "", $0);
            print;
            exit;
        }
    ' "$SERVICE"
}

# --- Static unit file checks -------------------------------------------------

assert_file "service-file" "$SERVICE"
assert_file "timer-file" "$TIMER"
assert_file "wrapper-file" "$WRAPPER"
assert_file "env-example-file" "$ENV_EXAMPLE"

run_cmd bash -n "$WRAPPER"
expect_ok "wrapper-bash-n"
run_cmd bash -n "$SCRIPT_DIR/test_prune_backup_systemd_units.sh"
expect_ok "test-script-bash-n"
run_cmd env -i PATH="$PATH" HOME="$TMPROOT" LC_ALL=C bash "$WRAPPER" --help
expect_ok "wrapper-help"
assert_contains "wrapper-help-usage" "$LAST_OUT" "Usage: prune_backup_stores_systemd.sh"
run_cmd env -i PATH="$PATH" HOME="$TMPROOT" LC_ALL=C bash "$WRAPPER" --bogus
expect_fail_rc_substr "wrapper-unexpected-arg" 2 "unexpected argument: --bogus"

if command -v shellcheck >/dev/null 2>&1; then
    run_cmd shellcheck "$WRAPPER"
    expect_ok "wrapper-shellcheck"
else
    printf 'SKIP shellcheck not installed\n'
fi

assert_eq "service-no-bom-crlf" "$(grep -c $'\r' "$SERVICE" || true)" "0"
assert_eq "timer-no-bom-crlf" "$(grep -c $'\r' "$TIMER" || true)" "0"
assert_contains "service-unit-section" "$(active_lines "$SERVICE")" "[Unit]"
assert_contains "service-has-service-section" "$(active_lines "$SERVICE")" "[Service]"
assert_contains "service-has-install-section" "$(active_lines "$SERVICE")" "[Install]"

assert_eq "service-type" "$(unit_key "$SERVICE" Service Type)" "oneshot"
assert_eq "service-user" "$(unit_key "$SERVICE" Service User)" "postgres"
assert_eq "service-group" "$(unit_key "$SERVICE" Service Group)" "postgres"
assert_eq "service-envfile" "$(unit_key "$SERVICE" Service EnvironmentFile)" "-/etc/pgrust/backup.env"
assert_eq "service-statedir" "$(unit_key "$SERVICE" Service StateDirectory)" "pgrust-backup"
assert_eq "service-statedirmode" "$(unit_key "$SERVICE" Service StateDirectoryMode)" "0700"
assert_eq "service-workingdir" "$(unit_key "$SERVICE" Service WorkingDirectory)" "/var/lib/pgrust-backup"
assert_eq "service-umask" "$(unit_key "$SERVICE" Service UMask)" "0077"
assert_eq "service-exec-count" "$(unit_key_count "$SERVICE" Service ExecStart)" "1"
assert_eq "service-exec" "$(unit_key "$SERVICE" Service ExecStart)" "/opt/pgrust/scripts/ops/prune_backup_stores_systemd.sh"
assert_eq "service-timeout" "$(unit_key "$SERVICE" Service TimeoutStartSec)" "2h"
assert_eq "service-syslog" "$(unit_key "$SERVICE" Service SyslogIdentifier)" "pgrust-backup-prune"
assert_eq "service-wantedby" "$(unit_key "$SERVICE" Install WantedBy)" "multi-user.target"
assert_contains "service-mounts" "$(unit_key "$SERVICE" Unit RequiresMountsFor)" "/var/backups/pgrust"
assert_contains "service-mounts-report" "$(unit_key "$SERVICE" Unit RequiresMountsFor)" "/var/lib/pgrust-backup"

for pair in \
    "PRUNE_BASEBACKUP_DIR=/var/backups/pgrust/basebackup" \
    "PRUNE_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive-crypt" \
    "PRUNE_KEEP_LAST=14" \
    "PRUNE_MAX_AGE_SECONDS=1209600" \
    "PRUNE_WAL_SAFETY_MARGIN_SECONDS=3600" \
    "PRUNE_PROTECT_LABEL=" \
    "PRUNE_PROTECT_LABELS=" \
    "PRUNE_REPORT_JSON=/var/lib/pgrust-backup/prune-latest.json"
do
    k=${pair%%=*}
    v=${pair#*=}
    assert_eq "service-env-default-$k" "$(service_env_default "$k")" "$v"
done

svc_active=$(active_lines "$SERVICE")
assert_not_contains "service-exec-no-shell" "$svc_active" "bash -c"
assert_not_contains "service-exec-no-sh-c" "$svc_active" "sh -c"
assert_not_contains "service-exec-no-eval" "$svc_active" "eval "
assert_not_contains "service-exec-no-offsite-arg" "$svc_active" "--offsite"
assert_not_contains "service-exec-no-dryrun-flag" "$svc_active" "--dry-run"
assert_not_contains "service-exec-no-confirm-env-bypass" "$svc_active" "PRUNE_EXTRA_ARGS="
assert_not_contains "service-no-secret-env" "$svc_active" "PASSPHRASE"
assert_not_contains "service-no-secret-key-env" "$svc_active" "SECRET"
assert_not_contains "service-no-pitr-offsite" "$svc_active" "PITR_ENCRYPTED_OFFSITE"

for pair in \
    "ProtectSystem=strict" \
    "ProtectHome=true" \
    "PrivateTmp=true" \
    "PrivateDevices=true" \
    "NoNewPrivileges=true" \
    "CapabilityBoundingSet=" \
    "AmbientCapabilities=" \
    "RestrictSUIDSGID=true" \
    "RestrictRealtime=true" \
    "LockPersonality=true" \
    "ProtectKernelTunables=true" \
    "ProtectKernelModules=true" \
    "ProtectKernelLogs=true" \
    "ProtectControlGroups=true" \
    "ProtectClock=true" \
    "ProtectHostname=true" \
    "SystemCallArchitectures=native" \
    "RestrictAddressFamilies=AF_UNIX"
do
    k=${pair%%=*}
    v=${pair#*=}
    assert_eq "service-harden-$k" "$(unit_key "$SERVICE" Service "$k")" "$v"
done

assert_eq "service-rwpaths" "$(unit_key "$SERVICE" Service ReadWritePaths)" \
    "/var/backups/pgrust/basebackup /var/backups/pgrust/wal-archive-crypt /var/lib/pgrust-backup"
rw=$(unit_key "$SERVICE" Service ReadWritePaths)
case " $rw " in
    *" /var/backups/pgrust "*|*" / "*|*" /var "*)
        fail "service-rwpaths-not-broad" "ReadWritePaths too broad: $rw"
        ;;
esac
pass "service-rwpaths-not-broad"

# Timer static checks.
assert_contains "timer-unit-section" "$(active_lines "$TIMER")" "[Unit]"
assert_contains "timer-has-timer-section" "$(active_lines "$TIMER")" "[Timer]"
assert_eq "timer-oncalendar" "$(unit_key "$TIMER" Timer OnCalendar)" "Sun *-*-* 05:15:00"
assert_eq "timer-randomized" "$(unit_key "$TIMER" Timer RandomizedDelaySec)" "15m"
assert_eq "timer-accuracy" "$(unit_key "$TIMER" Timer AccuracySec)" "1m"
assert_eq "timer-persistent" "$(unit_key "$TIMER" Timer Persistent)" "true"
assert_eq "timer-unit" "$(unit_key "$TIMER" Timer Unit)" "pgrust-backup-prune.service"
assert_eq "timer-wantedby" "$(unit_key "$TIMER" Install WantedBy)" "timers.target"
assert_eq "timer-no-rapid-fire-active" "$(awk '/^(OnActiveSec|OnUnitActiveSec)=/ { n++ } END { print n + 0 }' "$TIMER")" "0"
assert_not_contains "timer-no-secret" "$(active_lines "$TIMER")" "PASSPHRASE"

# --- Env example checks ------------------------------------------------------

env_active=$(active_lines "$ENV_EXAMPLE")
bad_env_lines=$(printf '%s\n' "$env_active" | grep -Ev '^[A-Za-z_][A-Za-z0-9_]*=' || true)
assert_eq "env-example-format" "$bad_env_lines" ""
assert_eq "env-example-no-export" "$(printf '%s\n' "$env_active" | grep -c '^export ' || true)" "0"
assert_contains "env-example-base" "$env_active" "PRUNE_BASEBACKUP_DIR=/var/backups/pgrust/basebackup"
assert_contains "env-example-wal" "$env_active" "PRUNE_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive-crypt"
assert_contains "env-example-keep" "$env_active" "PRUNE_KEEP_LAST=14"
assert_contains "env-example-maxage" "$env_active" "PRUNE_MAX_AGE_SECONDS=1209600"
assert_contains "env-example-margin" "$env_active" "PRUNE_WAL_SAFETY_MARGIN_SECONDS=3600"
assert_contains "env-example-protect-label" "$env_active" "PRUNE_PROTECT_LABEL="
assert_contains "env-example-protect-labels" "$env_active" "PRUNE_PROTECT_LABELS="
assert_contains "env-example-report" "$env_active" "PRUNE_REPORT_JSON=/var/lib/pgrust-backup/prune-latest.json"
assert_eq "env-example-no-extra-args" "$(printf '%s\n' "$env_active" | grep -c '^PRUNE_EXTRA_ARGS=' || true)" "0"
assert_eq "env-example-no-now-epoch" "$(printf '%s\n' "$env_active" | grep -c '^PRUNE_NOW_EPOCH=' || true)" "0"
assert_eq "env-example-no-offsite-prune" "$(printf '%s\n' "$env_active" | grep -c '^PRUNE_.*OFFSITE' || true)" "0"
assert_eq "env-example-no-immutable-prune" "$(printf '%s\n' "$env_active" | grep -c '^PRUNE_.*IMMUTABLE' || true)" "0"
assert_not_contains "env-example-no-prune-secret" "$(printf '%s\n' "$env_active" | grep '^PRUNE_' || true)" "SECRET"
assert_not_contains "env-example-no-prune-passphrase" "$(printf '%s\n' "$env_active" | grep '^PRUNE_' || true)" "PASSPHRASE"
assert_eq "env-example-existing-prune-path-not-offsite" \
    "$(printf '%s\n' "$env_active" | grep '^PRUNE_BASEBACKUP_DIR=')" \
    "PRUNE_BASEBACKUP_DIR=/var/backups/pgrust/basebackup"
assert_eq "env-example-existing-prune-wal-not-offsite" \
    "$(printf '%s\n' "$env_active" | grep '^PRUNE_WAL_ARCHIVE_DIR=')" \
    "PRUNE_WAL_ARCHIVE_DIR=/var/backups/pgrust/wal-archive-crypt"

# --- Wrapper static safety checks -------------------------------------------

wrapper_active=$(active_lines "$WRAPPER")
assert_not_contains "wrapper-no-eval" "$wrapper_active" "eval "
assert_not_contains "wrapper-no-sh-c" "$wrapper_active" "sh -c"
assert_not_contains "wrapper-no-source" "$wrapper_active" "source "
assert_contains "wrapper-fixed-apply" "$wrapper_active" "--apply"
assert_contains "wrapper-fixed-confirm" "$wrapper_active" "--confirm-retention"
assert_contains "wrapper-uses-sibling-prune" "$wrapper_active" "prune_backup_stores.sh"
assert_not_contains "wrapper-no-passphrase-read" "$wrapper_active" "PASSPHRASE_FILE"

# --- Wrapper positive mapping tests ----------------------------------------

new_case positive-prune
BASE="$CASE/base"; WAL="$CASE/wal"; REPORT="$CASE/report.json"
make_three_base "$BASE"
make_wal_pair "$WAL"
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_WAL_ARCHIVE_DIR="$WAL" \
    PRUNE_KEEP_LAST=2 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_WAL_SAFETY_MARGIN_SECONDS=60 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-apply-ok"
assert_contains "wrapper-apply-summary" "$LAST_OUT" "keep_last=2"
assert_contains "wrapper-apply-summary-margin" "$LAST_OUT" "wal_safety_margin_seconds=60"
assert_contains "wrapper-apply-tool-output" "$LAST_OUT" "PRUNE_APPLIED"
assert_contains "wrapper-apply-tool-output-base" "$LAST_OUT" "basebackup_pruned=1"
assert_contains "wrapper-apply-tool-output-wal" "$LAST_OUT" "wal_pruned=1"
assert_no_path "wrapper-apply-pruned-old-base" "$BASE/b1"
assert_file "wrapper-apply-kept-b2" "$BASE/b2/basebackup.tar.enc"
assert_file "wrapper-apply-kept-b3" "$BASE/b3/basebackup.tar.enc"
assert_no_path "wrapper-apply-pruned-old-wal" "$WAL/000000010000000000000001.enc"
assert_file "wrapper-apply-kept-new-wal" "$WAL/000000010000000000000002.enc"
assert_no_path "wrapper-apply-no-quarantine" "$BASE/.prune-quarantine.test"
assert_file "wrapper-apply-report" "$REPORT"
assert_eq "wrapper-apply-report-mode" "$(file_mode "$REPORT")" "600"
report_text=$(cat "$REPORT")
assert_contains "wrapper-report-schema" "$report_text" '"schema": "pgrust-backup-store-prune-report-v1"'
assert_contains "wrapper-report-mode" "$report_text" '"mode": "apply"'
assert_contains "wrapper-report-status" "$report_text" '"status": "applied"'
assert_contains "wrapper-report-pruned" "$report_text" '"pruned": 1'

# Basebackup-only when WAL dir is unset/empty.
new_case positive-base-only
BASE="$CASE/base"; REPORT="$CASE/report.json"
make_three_base "$BASE"
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=2 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-base-only-ok"
assert_no_path "wrapper-base-only-pruned-b1" "$BASE/b1"
assert_file "wrapper-base-only-kept-b2" "$BASE/b2/basebackup.tar.enc"
assert_contains "wrapper-base-only-none-wal" "$LAST_OUT" "wal_archive_dir=<none>"

# Protect label overrides keep-last.
new_case positive-protect-label
BASE="$CASE/base"; REPORT="$CASE/report.json"
make_three_base "$BASE"
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_PROTECT_LABEL=b1 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-protect-label-ok"
assert_file "wrapper-protect-label-b1-kept" "$BASE/b1/basebackup.tar.enc"
assert_file "wrapper-protect-label-b3-kept" "$BASE/b3/basebackup.tar.enc"
assert_contains "wrapper-protect-label-report" "$(cat "$REPORT")" '"b1"'

# Protect labels file overrides keep-last.
new_case positive-protect-labels-file
BASE="$CASE/base"; REPORT="$CASE/report.json"; LABELS="$CASE/labels.txt"
make_three_base "$BASE"
printf '# protected\nb1\n\nb2\n' > "$LABELS"
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_PROTECT_LABELS="$LABELS" \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-protect-labels-file-ok"
assert_file "wrapper-protect-labels-b1-kept" "$BASE/b1/basebackup.tar.enc"
assert_file "wrapper-protect-labels-b2-kept" "$BASE/b2/basebackup.tar.enc"
assert_file "wrapper-protect-labels-b3-kept" "$BASE/b3/basebackup.tar.enc"
assert_contains "wrapper-protect-labels-summary" "$LAST_OUT" "protect_labels_file=$LABELS"

# Max-age guard blocks pruning within window and allows beyond it.
new_case positive-max-age
BASE="$CASE/base"; REPORT="$CASE/report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=86400 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-max-age-guard-ok"
assert_file "wrapper-max-age-guard-b1-kept" "$BASE/b1/basebackup.tar.enc"
assert_file "wrapper-max-age-guard-b2-kept" "$BASE/b2/basebackup.tar.enc"
assert_contains "wrapper-max-age-guard-report" "$(cat "$REPORT")" '"pruned": 0'

new_case positive-max-age-expired
BASE="$CASE/base"; REPORT="$CASE/report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=3600 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-max-age-expired-ok"
assert_no_path "wrapper-max-age-expired-b1-pruned" "$BASE/b1"
assert_file "wrapper-max-age-expired-b2-kept" "$BASE/b2/basebackup.tar.enc"

# Paths with spaces/semicolon are passed as single arguments (no eval/split).
new_case positive-path-metachars
BASE="$CASE/base with space;echo"; REPORT="$CASE/report report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_REPORT_JSON="$REPORT"
expect_ok "wrapper-path-metachars-ok"
assert_no_path "wrapper-path-metachars-pruned" "$BASE/b1"
assert_file "wrapper-path-metachars-kept" "$BASE/b2/basebackup.tar.enc"
assert_file "wrapper-path-metachars-report" "$REPORT"

# Secret/arbitrary non-prune env values are never printed/logged/reported.
new_case secret-sweep
BASE="$CASE/base"; REPORT="$CASE/report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
SECRET_MARKER="W238_SECRET_MARKER_DO_NOT_LOG_918273"
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_REPORT_JSON="$REPORT" \
    BACKUP_ENCRYPT_PASSPHRASE="$SECRET_MARKER" \
    PITR_ENCRYPTED_PASSPHRASE_FILE="$TMPROOT/does-not-exist-passphrase-path" \
    PRUNE_UNRELATED_TOKEN="$SECRET_MARKER"
expect_ok "wrapper-secret-env-ignored-ok"
assert_not_contains "wrapper-secret-not-output" "$LAST_OUT" "$SECRET_MARKER"
assert_not_contains "wrapper-secret-not-report" "$(cat "$REPORT")" "$SECRET_MARKER"
assert_not_contains "wrapper-passphrase-path-not-output" "$LAST_OUT" "does-not-exist-passphrase-path"

# --- Wrapper validation negatives -------------------------------------------

new_case neg-missing-base
run_wrapper
expect_fail_rc_substr "neg-missing-base" 2 "PRUNE_BASEBACKUP_DIR is required"

new_case neg-empty-base
run_wrapper PRUNE_BASEBACKUP_DIR= PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-empty-base" 2 "PRUNE_BASEBACKUP_DIR is required"

new_case neg-relative-base
run_wrapper PRUNE_BASEBACKUP_DIR=relative/base PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-relative-base" 2 "must be an absolute path"

new_case neg-newline-base
newline_path="/tmp/w238-newline"$'\n'"bad"
run_wrapper PRUNE_BASEBACKUP_DIR="$newline_path" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-newline-base" 2 "control characters"

new_case neg-relative-wal
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_WAL_ARCHIVE_DIR=wal PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-relative-wal" 2 "PRUNE_WAL_ARCHIVE_DIR must be an absolute path"

new_case neg-same-dirs
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/same" PRUNE_WAL_ARCHIVE_DIR="$CASE/same" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-same-dirs" 2 "must differ"

new_case neg-keep-missing
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-missing" 2 "PRUNE_KEEP_LAST is required"

new_case neg-keep-empty
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST= PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-empty" 2 "PRUNE_KEEP_LAST is required"

new_case neg-keep-nonint
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=abc PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-nonint" 2 "PRUNE_KEEP_LAST must be a non-negative integer"

new_case neg-keep-zero
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=0 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-zero" 2 "PRUNE_KEEP_LAST must be >= 1"

new_case neg-keep-negative
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=-2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-negative" 2 "PRUNE_KEEP_LAST must be a non-negative integer"

new_case neg-keep-huge
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=99999999999999 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-keep-huge" 2 "PRUNE_KEEP_LAST is too large"

new_case neg-maxage-nonint
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_MAX_AGE_SECONDS=abc PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-maxage-nonint" 2 "PRUNE_MAX_AGE_SECONDS must be a non-negative integer"

new_case neg-maxage-negative
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_MAX_AGE_SECONDS=-1 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-maxage-negative" 2 "PRUNE_MAX_AGE_SECONDS must be a non-negative integer"

new_case neg-margin-nonint
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_WAL_SAFETY_MARGIN_SECONDS=abc PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-margin-nonint" 2 "PRUNE_WAL_SAFETY_MARGIN_SECONDS must be a non-negative integer"

new_case neg-margin-negative
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_WAL_SAFETY_MARGIN_SECONDS=-1 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-margin-negative" 2 "PRUNE_WAL_SAFETY_MARGIN_SECONDS must be a non-negative integer"

new_case neg-protect-label-invalid
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_PROTECT_LABEL='../bad' PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-protect-label-invalid" 2 "PRUNE_PROTECT_LABEL is not a valid backup label"

new_case neg-protect-labels-relative
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_PROTECT_LABELS=labels.txt PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-protect-labels-relative" 2 "PRUNE_PROTECT_LABELS must be an absolute path"

new_case neg-report-missing
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2
expect_fail_rc_substr "neg-report-missing" 2 "PRUNE_REPORT_JSON is required"

new_case neg-report-empty
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON=
expect_fail_rc_substr "neg-report-empty" 2 "PRUNE_REPORT_JSON is required"

new_case neg-report-relative
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON=report.json
expect_fail_rc_substr "neg-report-relative" 2 "PRUNE_REPORT_JSON must be an absolute path"

new_case neg-report-dir-slash
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/report/"
expect_fail_rc_substr "neg-report-dir-slash" 2 "must name a file, not a directory"

new_case neg-extra-args-dryrun
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_EXTRA_ARGS=--dry-run
expect_fail_rc_substr "neg-extra-args-dryrun" 2 "PRUNE_EXTRA_ARGS is not supported"

new_case neg-extra-args-offsite
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_EXTRA_ARGS="--offsite-dir /tmp/offsite"
expect_fail_rc_substr "neg-extra-args-offsite" 2 "PRUNE_EXTRA_ARGS is not supported"

new_case neg-now-epoch
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_NOW_EPOCH=123
expect_fail_rc_substr "neg-now-epoch" 2 "PRUNE_NOW_EPOCH is not supported"

new_case neg-offsite-dir-env
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_OFFSITE_DIR="$CASE/offsite"
expect_fail_rc_substr "neg-offsite-dir-env" 2 "PRUNE_OFFSITE_DIR is not supported"

new_case neg-offsite-immutable-env
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_OFFSITE_IMMUTABLE=1
expect_fail_rc_substr "neg-offsite-immutable-env" 2 "PRUNE_OFFSITE_IMMUTABLE is not supported"

new_case neg-wal-offsite-env
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json" PRUNE_WAL_OFFSITE_DIR="$CASE/wal-off"
expect_fail_rc_substr "neg-wal-offsite-env" 2 "PRUNE_WAL_OFFSITE_DIR is not supported"

# Shared backup.env logical/offsite vars are ignored (not rejected).
new_case positive-shared-env-ignored
BASE="$CASE/base"; REPORT="$CASE/report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
run_wrapper \
    PRUNE_BASEBACKUP_DIR="$BASE" \
    PRUNE_KEEP_LAST=1 \
    PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_REPORT_JSON="$REPORT" \
    BACKUP_OFFSITE_DIR=/var/backups/pgrust/offsite \
    PITR_ENCRYPTED_OFFSITE_DIR=/var/backups/pgrust/encrypted-offsite-basebackup
expect_ok "positive-shared-env-ignored"

# --- Wrapper/prune negative safety cases ------------------------------------

new_case neg-missing-store
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/missing" PRUNE_KEEP_LAST=2 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-missing-store" 1 "does not exist or is not a directory"
assert_no_path "neg-missing-store-no-report" "$CASE/r.json"

new_case neg-report-parent-missing
BASE="$CASE/base"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
before=$(dir_hash "$BASE")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 PRUNE_REPORT_JSON="$CASE/no-parent/r.json"
expect_fail_rc_substr "neg-report-parent-missing" 1 "parent directory is missing"
assert_eq "neg-report-parent-missing-no-mutation" "$(dir_hash "$BASE")" "$before"

new_case neg-report-inside-store
BASE="$CASE/base"; REPORT="$BASE/report.json"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 PRUNE_REPORT_JSON="$REPORT"
expect_fail_rc_substr "neg-report-inside-store" 1 "must be outside the basebackup store"
assert_no_path "neg-report-inside-store-no-report" "$REPORT"
assert_file "neg-report-inside-store-b1-kept" "$BASE/b1/basebackup.tar.enc"

new_case neg-missing-protect-labels-file
BASE="$CASE/base"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
before=$(dir_hash "$BASE")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 \
    PRUNE_PROTECT_LABELS="$CASE/missing-labels.txt" PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-missing-protect-labels-file" 1 "protect-labels"
assert_eq "neg-missing-protect-labels-file-no-mutation" "$(dir_hash "$BASE")" "$before"

new_case neg-empty-store
mkdir -p "$CASE/base"
run_wrapper PRUNE_BASEBACKUP_DIR="$CASE/base" PRUNE_KEEP_LAST=1 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-empty-store" 1 "no basebackup labels found"

new_case neg-immutable-store
BASE="$CASE/base"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
printf 'pgrust-immutable-offsite-manifest-v1\n' > "$BASE/immutable-manifest.tsv"
before=$(dir_hash "$BASE")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-immutable-store" 1 "immutable/offsite manifest found"
assert_eq "neg-immutable-store-no-mutation" "$(dir_hash "$BASE")" "$before"
assert_file "neg-immutable-store-old-b1-kept" "$BASE/b1/basebackup.tar.enc"
assert_file "neg-immutable-store-report" "$CASE/r.json"
assert_eq "neg-immutable-store-report-mode" "$(file_mode "$CASE/r.json")" "600"
assert_contains "neg-immutable-store-report-status" "$(cat "$CASE/r.json")" '"status": "error"'

new_case neg-readonly-object
BASE="$CASE/base"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
chmod 444 "$BASE/b1/basebackup.tar.enc"
before=$(dir_hash "$BASE")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-readonly-object" 1 "refusing immutable/read-only"
assert_eq "neg-readonly-object-no-mutation" "$(dir_hash "$BASE")" "$before"
assert_file "neg-readonly-object-b1-kept" "$BASE/b1/basebackup.tar.enc"

new_case neg-tampered-object
BASE="$CASE/base"
base_add "$BASE" b1 $((NOW - 7200))
base_add "$BASE" b2 $((NOW - 120))
printf 'tamper' >> "$BASE/b1/basebackup.tar.enc"
before=$(dir_hash "$BASE")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_KEEP_LAST=1 PRUNE_MAX_AGE_SECONDS=0 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-tampered-object" 1 "ciphertext sha256 mismatch for basebackup"
assert_eq "neg-tampered-object-no-mutation" "$(dir_hash "$BASE")" "$before"

new_case neg-wal-immutable-store
BASE="$CASE/base"; WAL="$CASE/wal"
make_three_base "$BASE"
make_wal_pair "$WAL"
printf 'immutable\n' > "$WAL/immutable-manifest.tsv"
before_base=$(dir_hash "$BASE")
before_wal=$(dir_hash "$WAL")
run_wrapper PRUNE_BASEBACKUP_DIR="$BASE" PRUNE_WAL_ARCHIVE_DIR="$WAL" PRUNE_KEEP_LAST=2 \
    PRUNE_MAX_AGE_SECONDS=0 PRUNE_WAL_SAFETY_MARGIN_SECONDS=60 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-wal-immutable-store" 1 "immutable/offsite manifest found in WAL archive store"
assert_eq "neg-wal-immutable-store-base-no-mutation" "$(dir_hash "$BASE")" "$before_base"
assert_eq "neg-wal-immutable-store-wal-no-mutation" "$(dir_hash "$WAL")" "$before_wal"
assert_file "neg-wal-immutable-store-old-b1-kept" "$BASE/b1/basebackup.tar.enc"
assert_file "neg-wal-immutable-store-old-wal-kept" "$WAL/000000010000000000000001.enc"

# Shell metacharacters in a nonexistent path must not execute (no eval).
new_case neg-metachar-injection
PWN="$CASE/pwned"
run_wrapper "PRUNE_BASEBACKUP_DIR=$CASE/missing;\$(touch $PWN)" PRUNE_KEEP_LAST=1 PRUNE_REPORT_JSON="$CASE/r.json"
expect_fail_rc_substr "neg-metachar-injection" 1 "does not exist or is not a directory"
assert_no_path "neg-metachar-injection-no-pwn" "$PWN"

run_cmd bash -n "$PRUNE"
expect_ok "prune-script-bash-n"

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
    exit 1
fi
