#!/usr/bin/env bash
# Offline tests for the W243 offsite/WORM provider contract manager
# (scripts/ops/offsite_worm.sh), reference local provider
# (scripts/ops/offsite_worm_local_provider.sh), and the reusable fake WORM
# fixture provider (scripts/ops/test_offsite_worm_fixture_provider.sh).
#
# Uses synthetic local immutable-style source directories and temp dirs only;
# no server, Docker, network, cloud credentials, OpenSSL, or secrets required.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
MGR="$SCRIPT_DIR/offsite_worm.sh"
LOCAL_PROVIDER="$SCRIPT_DIR/offsite_worm_local_provider.sh"
FIXTURE_PROVIDER="$SCRIPT_DIR/test_offsite_worm_fixture_provider.sh"

usage() {
    cat <<'EOF'
Usage: test_offsite_worm.sh [--help]

Run offline tests for the W243 offsite/WORM provider contract manager, local
reference provider, and fake WORM fixture provider (synthetic fixtures, temp
dirs only; no Docker/network/server/secrets). Exit codes: 0 all passed,
1 failure, 2 usage error.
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
for f in "$MGR" "$LOCAL_PROVIDER" "$FIXTURE_PROVIDER" "$SCRIPT_DIR/offsite_worm_lib.sh" "$SCRIPT_DIR/offsite_worm_json.pl"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing required file: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

unset OW_FIXTURE_BEHAVIOR OW_FIXTURE_FAIL_KEY OW_FIXTURE_SECRET OW_FIXTURE_ARGV_LOG OW_FIXTURE_RETENTION_SECONDS OW_FIXTURE_SKIP_RETENTION_CONFLICT OW_NOW_EPOCH
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-offsite-worm-test.XXXXXX")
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

expect_fail() {
    local case_name=$1
    if [ "$LAST_RC" -eq 0 ]; then
        fail "$case_name" "expected failure but command succeeded" "$LAST_OUT"
    fi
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

expect_rc() {
    local case_name=$1 want_rc=$2
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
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
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

bytes_of() {
    wc -c < "$1" | tr -d ' '
}

hex64() {
    local ch=$1
    printf '%064d' 0 | tr '0' "$ch"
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

assert_mode() {
    local case_name=$1 path=$2 want=$3 got
    got=$(file_mode "$path") || fail "$case_name" "cannot stat $path"
    if [ "$got" != "$want" ]; then
        fail "$case_name" "mode of $path is $got, expected $want"
    fi
    pass "$case_name"
}

json_get() {
    # Usage: json_get FILE dotted.path
    perl -MJSON::PP -e '
        my ($f, $path) = @ARGV;
        open my $h, "<:raw", $f or exit 2;
        local $/;
        my $j = eval { JSON::PP->new->utf8->decode(<$h>) };
        exit 2 if $@ || !defined $j;
        my $v = $j;
        for my $k (split /\./, $path) {
            if (ref($v) eq "ARRAY") {
                exit 3 if $k !~ /^\d+$/ || !exists $v->[$k];
                $v = $v->[$k];
            } elsif (ref($v) eq "HASH") {
                exit 3 if !exists $v->{$k};
                $v = $v->{$k};
            } else {
                exit 3;
            }
        }
        if (!defined $v) { print "null\n"; }
        elsif (JSON::PP::is_bool($v)) { print($v ? "true\n" : "false\n"); }
        elsif (ref($v)) { exit 4; }
        else { print "$v\n"; }
    ' "$1" "$2"
}

assert_json_valid() {
    local case_name=$1 file=$2
    if ! perl -MJSON::PP -e 'local $/; open my $h, "<:raw", $ARGV[0] or exit 1; my $j = eval { JSON::PP->new->utf8->decode(<$h>) }; exit($@ || ref($j) ne "HASH" ? 1 : 0);' "$file" >/dev/null 2>&1; then
        fail "$case_name" "invalid JSON: $file"
    fi
    pass "$case_name"
}

assert_json_eq() {
    local case_name=$1 file=$2 path=$3 want=$4 got
    got=$(json_get "$file" "$path" 2>/dev/null) || fail "$case_name" "cannot read JSON $file path=$path"
    if [ "$got" != "$want" ]; then
        fail "$case_name" "JSON $path=$got, expected $want ($file)"
    fi
    pass "$case_name"
}

assert_file_no_secret() {
    local case_name=$1 file=$2 secret=$3
    if [ -e "$file" ] && grep -Fq -- "$secret" "$file"; then
        fail "$case_name" "secret leaked into $file"
    fi
    pass "$case_name"
}

make_logical_source() {
    local dir=$1 payload=${2:-ciphertext-payload-123}
    local base="appdb_20261229T000000Z.dump.enc"
    local sha bytes cmac
    if [ -e "$dir" ]; then
        chmod -R u+w "$dir" 2>/dev/null || true
        rm -rf "$dir"
    fi
    mkdir -p "$dir"
    printf '%s\n' "$payload" > "$dir/$base"
    sha=$(sha256_of "$dir/$base")
    bytes=$(bytes_of "$dir/$base")
    cmac=$(hex64 a)
    printf '%s  %s\n' "$sha" "$base" > "$dir/$base.sha256"
    {
        printf 'format=pgrust-backup-metadata-v1\n'
        printf 'backup_file=%s\n' "$base"
        printf 'sha256=%s\n' "$sha"
        printf 'dump_bytes=%s\n' "$bytes"
        printf 'encryption=openssl-aes-256-cbc\n'
        printf 'cipher=aes-256-cbc\n'
        printf 'kdf=pbkdf2\n'
        printf 'kdf_iter=200000\n'
        printf 'kdf_digest=sha256\n'
        printf 'mac_alg=hmac-sha256\n'
        printf 'ciphertext_mac=%s\n' "$cmac"
    } > "$dir/$base.meta"
    {
        printf '# format=pgrust-immutable-offsite-manifest-v2\n'
        printf '2026-12-29T00:00:00Z\t%s\t%s\t%s\topenssl-aes-256-cbc\tnone\t0444\thmac-sha256\t%s\n' "$base" "$sha" "$bytes" "$cmac"
    } > "$dir/immutable-manifest.tsv"
    chmod 444 "$dir/$base" "$dir/$base.sha256" "$dir/$base.meta"
    chmod 600 "$dir/immutable-manifest.tsv"
}

make_wal_source() {
    local dir=$1
    local name="000000010000000000000001"
    local stored="${name}.enc"
    local sha bytes cmac
    if [ -e "$dir" ]; then
        chmod -R u+w "$dir" 2>/dev/null || true
        rm -rf "$dir"
    fi
    mkdir -p "$dir"
    printf 'wal-ciphertext-payload\n' > "$dir/$stored"
    sha=$(sha256_of "$dir/$stored")
    bytes=$(bytes_of "$dir/$stored")
    cmac=$(hex64 a)
    {
        printf '# format=pgrust-wal-archive-manifest-v2\n'
        printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '2026-12-29T00:00:00Z\t%s\t%s\t%s\t16\t%s\t%s\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' "$name" "$stored" "$(hex64 b)" "$sha" "$bytes" "$cmac"
    } > "$dir/wal-archive-manifest.tsv"
    {
        printf '# format=pgrust-wal-archive-immutable-manifest-v2\n'
        printf '# verified_at_utc\tfilename\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\n'
        printf '2026-12-29T00:00:00Z\t%s\t%s\t%s\t%s\topenssl-aes-256-cbc\tnone\t0444\thmac-sha256\t%s\n' "$name" "$stored" "$sha" "$bytes" "$cmac"
    } > "$dir/immutable-manifest.tsv"
    chmod 444 "$dir/$stored"
    chmod 600 "$dir/wal-archive-manifest.tsv" "$dir/immutable-manifest.tsv"
}

make_base_source() {
    local root=$1
    local dir="$root/b1"
    local stored="basebackup.tar.enc"
    local sha bytes cmac
    if [ -e "$root" ]; then
        chmod -R u+w "$root" 2>/dev/null || true
        rm -rf "$root"
    fi
    mkdir -p "$dir"
    printf 'basebackup-ciphertext-payload\n' > "$dir/$stored"
    sha=$(sha256_of "$dir/$stored")
    bytes=$(bytes_of "$dir/$stored")
    cmac=$(hex64 a)
    {
        printf '# format=pgrust-basebackup-manifest-v2\n'
        printf '# recorded_at_utc\tbackup_label\tstored_name\tplaintext_tar_sha256\tplaintext_tar_bytes\tbackup_label_sha256\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
        printf '2026-12-29T00:00:00Z\tb1\t%s\t%s\t32\t%s\t%s\t%s\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' "$stored" "$(hex64 b)" "$(hex64 c)" "$sha" "$bytes" "$cmac"
    } > "$dir/basebackup-manifest.tsv"
    {
        printf '# format=pgrust-basebackup-immutable-manifest-v2\n'
        printf '# verified_at_utc\tbackup_label\tstored_name\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tmode\tmac_alg\tciphertext_mac\n'
        printf '2026-12-29T00:00:00Z\tb1\t%s\t%s\t%s\topenssl-aes-256-cbc\tnone\t0444\thmac-sha256\t%s\n' "$stored" "$sha" "$bytes" "$cmac"
    } > "$dir/immutable-manifest.tsv"
    chmod 444 "$dir/$stored"
    chmod 600 "$dir/basebackup-manifest.tsv" "$dir/immutable-manifest.tsv"
}

setup_local_root() {
    local base=$1
    mkdir -p "$base/root"
    printf 'root=%s\n' "$base/root" > "$base/config"
    chmod 600 "$base/config"
}

setup_fixture_root() {
    local base=$1 extra=${2:-}
    mkdir -p "$base/root"
    {
        printf 'root=%s\n' "$base/root"
        printf 'provider_name=fake-worm-stub\n'
        if [ -n "$extra" ]; then printf '%s\n' "$extra"; fi
    } > "$base/config"
    chmod 600 "$base/config"
}

source_files_sorted() {
    local src=$1
    ( cd "$src" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort )
}

tree_fingerprint() {
    local dir=$1 rel
    ( cd "$dir" && find . \( -type f -o -type d \) -print | LC_ALL=C sort ) | while IFS= read -r rel; do
        if [ -f "$dir/$rel" ]; then
            printf '%s %s %s %s\n' "$(file_mode "$dir/$rel")" "$(bytes_of "$dir/$rel")" "$(sha256_of "$dir/$rel")" "$rel"
        else
            printf 'dir %s\n' "$rel"
        fi
    done
}

seed_fixture_source() {
    local src=$1 prefix=$2 base=$3 behavior=$4
    local rel file sha bytes
    setup_fixture_root "$base"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        file="$src/$rel"
        sha=$(sha256_of "$file")
        bytes=$(bytes_of "$file")
        env OW_FIXTURE_BEHAVIOR="$behavior" bash "$FIXTURE_PROVIDER" put \
            --config "$base/config" --key "$prefix/$rel" --file "$file" \
            --sha256 "$sha" --bytes "$bytes" --retention-days 30 \
            --object-lock-mode COMPLIANCE >/dev/null
    done < <(source_files_sorted "$src")
}

RUNTMP="$TMPROOT/runtmp"
mkdir -p "$RUNTMP"

# --- Help / usage -----------------------------------------------------------
run_cmd bash "$MGR" --help
expect_ok "manager-help"
assert_contains "manager-help-subs" "$LAST_OUT" "ship|verify|status|list-remote"
run_cmd bash "$MGR" ship --help
expect_ok "manager-ship-help"
run_cmd bash "$LOCAL_PROVIDER" --help
expect_ok "local-provider-help"
assert_contains "local-provider-help-not-worm" "$LAST_OUT" "NOT"
run_cmd bash "$FIXTURE_PROVIDER" --help
expect_ok "fixture-provider-help"
assert_contains "fixture-provider-help-fixture" "$LAST_OUT" "TEST FIXTURE"
run_cmd bash "$SCRIPT_DIR/offsite_worm_lib.sh" --help
expect_ok "lib-help"
run_cmd bash "$MGR" nonsense
expect_fail_rc_substr "manager-unknown-subcommand" 2 "unknown subcommand"
run_cmd bash "$MGR" ship --bogus
expect_fail_rc_substr "manager-unknown-option" 2 "unknown option"

# --- Fixtures / dry-run no provider calls or writes -------------------------
SRC_LOG="$TMPROOT/src-log"
make_logical_source "$SRC_LOG" "payload-one"
BASE_DRY="$TMPROOT/dry"
setup_fixture_root "$BASE_DRY"
DRY_ARGV="$TMPROOT/dry.argv"
DRY_REPORT="$TMPROOT/dry-report.json"
SRC_BEFORE=$(tree_fingerprint "$SRC_LOG")
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_ARGV_LOG="$DRY_ARGV" bash "$MGR" ship \
    --source-dir "$SRC_LOG" --provider-command "$FIXTURE_PROVIDER" \
    --provider-config "$BASE_DRY/config" --key-prefix site/logical \
    --journal "$TMPROOT/dry-journal.jsonl" --retention-days 30 \
    --report-json "$DRY_REPORT"
expect_ok "dry-run-default"
assert_contains "dry-run-planned" "$LAST_OUT" "ship PLANNED"
assert_no_path "dry-run-no-provider-call" "$DRY_ARGV"
assert_no_path "dry-run-no-journal" "$TMPROOT/dry-journal.jsonl" "$BASE_DRY/root/objects" "$BASE_DRY/root/provider-journal.tsv"
assert_json_valid "dry-run-report-json" "$DRY_REPORT"
assert_json_eq "dry-run-report-status" "$DRY_REPORT" "status" "PLANNED"
assert_json_eq "dry-run-report-mode" "$DRY_REPORT" "mode" "dry-run"
assert_json_eq "dry-run-report-planned" "$DRY_REPORT" "counts.planned" "4"
assert_mode "dry-run-report-mode-600" "$DRY_REPORT" "600"
if [ "$SRC_BEFORE" != "$(tree_fingerprint "$SRC_LOG")" ]; then
    fail "dry-run-source-unchanged" "source dir changed"
fi
pass "dry-run-source-unchanged"
if [ -n "$(find "$RUNTMP" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "dry-run-temp-clean" "temp files left behind"
fi
pass "dry-run-temp-clean"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_ARGV_LOG="$DRY_ARGV" bash "$MGR" ship \
    --source-dir "$SRC_LOG" --provider-command "$FIXTURE_PROVIDER" \
    --provider-config "$BASE_DRY/config" --key-prefix site/logical \
    --journal "$TMPROOT/dry-journal.jsonl" --retention-days 30 --check
expect_ok "dry-run-check"
assert_no_path "dry-run-check-no-provider-call" "$DRY_ARGV"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix site/logical --journal "$TMPROOT/dry-journal.jsonl" \
    --retention-days 30 --apply --dry-run
expect_fail_rc_substr "ship-apply-conflicts-dry-run" 2 "--apply cannot be combined"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix site/logical --journal "$TMPROOT/dry-journal.jsonl" \
    --retention-days 30 --confirm-ship
expect_fail_rc_substr "ship-confirm-requires-apply" 2 "--confirm-ship requires --apply"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix site/logical --journal "$TMPROOT/dry-journal.jsonl" \
    --retention-days 30 --require-worm --allow-non-worm
expect_fail_rc_substr "ship-require-allow-mutex" 2 "mutually exclusive"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix site/logical --journal "$TMPROOT/dry-journal.jsonl"
expect_fail_rc_substr "ship-requires-retention-days" 2 "requires --retention-days"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix "../bad" --journal "$TMPROOT/dry-journal.jsonl" --retention-days 30
expect_fail_rc_substr "ship-invalid-prefix" 2 "invalid --key-prefix"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix "site/logical" --journal "$TMPROOT/dry-journal.jsonl" \
    --retention-days 30 --provider-command-arg /bin/bash
expect_fail_rc_substr "provider-command-mutex" 2 "mutually exclusive"

# --- Source validation ------------------------------------------------------
SRC_BAD="$TMPROOT/src-bad"
run_cmd bash "$MGR" ship --source-dir "$TMPROOT/no-such-source" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" \
    --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-missing-dir" 1 "invalid --source-dir"

make_logical_source "$SRC_BAD"; rm -f "$SRC_BAD/immutable-manifest.tsv"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-missing-immutable-manifest" 1 "missing immutable-manifest.tsv"

make_logical_source "$SRC_BAD"; rm -f "$SRC_BAD/appdb_20261229T000000Z.dump.enc"; ln -s /etc/hosts "$SRC_BAD/appdb_20261229T000000Z.dump.enc"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-symlink-refused" 1 "symlink in source directory"

make_logical_source "$SRC_BAD"
printf 'x\n' > "$SRC_BAD/extra-unreferenced.txt"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-extra-file-refused" 1 "unexpected extra file"

make_logical_source "$SRC_BAD"
printf 'garbage-line\n' >> "$SRC_BAD/immutable-manifest.tsv"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-malformed-manifest-refused" 1 "malformed immutable manifest record"

make_logical_source "$SRC_BAD"
printf '# format=pgrust-immutable-offsite-manifest-v2\n2026-12-29T00:00:00Z\t../evil.dump.enc\t%s\t%s\topenssl-aes-256-cbc\tnone\t0444\thmac-sha256\t%s\n' "$(sha256_of "$SRC_BAD/appdb_20261229T000000Z.dump.enc")" "$(bytes_of "$SRC_BAD/appdb_20261229T000000Z.dump.enc")" "$(hex64 a)" > "$SRC_BAD/immutable-manifest.tsv"
chmod 600 "$SRC_BAD/immutable-manifest.tsv"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-path-traversal-refused" 1 "invalid immutable logical backup_file"

make_logical_source "$SRC_BAD"
chmod 644 "$SRC_BAD/appdb_20261229T000000Z.dump.enc"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-writable-object-refused" 1 "write bits"

make_logical_source "$SRC_BAD"
rm -f "$SRC_BAD/appdb_20261229T000000Z.dump.enc.meta"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_fail_rc_substr "source-missing-sidecar" 1 "missing logical sidecar"

make_logical_source "$SRC_BAD"
chmod 444 "$SRC_BAD/immutable-manifest.tsv"
run_cmd bash "$MGR" ship --source-dir "$SRC_BAD" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/x --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_ok "source-readonly-valid"

SRC_WAL="$TMPROOT/src-wal"; make_wal_source "$SRC_WAL"
run_cmd bash "$MGR" ship --source-dir "$SRC_WAL" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/wal --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_ok "source-wal-v2-valid"
assert_contains "source-wal-key-plan" "$LAST_OUT" "site/wal/000000010000000000000001.enc"
SRC_BASE="$TMPROOT/src-base"; make_base_source "$SRC_BASE"
run_cmd bash "$MGR" ship --source-dir "$SRC_BASE" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/base --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_ok "source-basebackup-nested-valid"
assert_contains "source-basebackup-nested-key" "$LAST_OUT" "site/base/b1/basebackup.tar.enc"

# Multiple WAL immutable records sharing one companion manifest must validate.
SRC_WAL2="$TMPROOT/src-wal-multi"; make_wal_source "$SRC_WAL2"
printf 'wal-ciphertext-payload-2\n' > "$SRC_WAL2/000000010000000000000002.enc"
W2_SHA=$(sha256_of "$SRC_WAL2/000000010000000000000002.enc")
W2_BYTES=$(bytes_of "$SRC_WAL2/000000010000000000000002.enc")
W2_CMAC=$(hex64 a)
chmod 600 "$SRC_WAL2/wal-archive-manifest.tsv" "$SRC_WAL2/immutable-manifest.tsv"
printf '2026-12-29T00:00:01Z\t%s\t%s\t%s\t16\t%s\t%s\topenssl-aes-256-cbc\tnone\tverified\thmac-sha256\t%s\n' "000000010000000000000002" "000000010000000000000002.enc" "$(hex64 b)" "$W2_SHA" "$W2_BYTES" "$W2_CMAC" >> "$SRC_WAL2/wal-archive-manifest.tsv"
printf '2026-12-29T00:00:01Z\t%s\t%s\t%s\t%s\topenssl-aes-256-cbc\tnone\t0444\thmac-sha256\t%s\n' "000000010000000000000002" "000000010000000000000002.enc" "$W2_SHA" "$W2_BYTES" "$W2_CMAC" >> "$SRC_WAL2/immutable-manifest.tsv"
chmod 444 "$SRC_WAL2/000000010000000000000002.enc"
chmod 600 "$SRC_WAL2/wal-archive-manifest.tsv" "$SRC_WAL2/immutable-manifest.tsv"
run_cmd bash "$MGR" ship --source-dir "$SRC_WAL2" --provider-command "$LOCAL_PROVIDER" --provider-config "$BASE_DRY/config" --key-prefix site/wal2 --journal "$TMPROOT/vj.jsonl" --retention-days 30
expect_ok "source-wal-multi-record-valid"
assert_contains "source-wal-multi-record-plan" "$LAST_OUT" "site/wal2/000000010000000000000002.enc"

# --- Config / provider command / journal / report security ------------------
CFG_DIR="$TMPROOT/cfg-sec"; mkdir -p "$CFG_DIR"
printf 'root=%s\n' "$TMPROOT/dry/root" > "$CFG_DIR/cfg644"; chmod 644 "$CFG_DIR/cfg644"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg644" --key-prefix site/x --journal "$TMPROOT/cfgj.jsonl" --retention-days 30
expect_fail_rc_substr "config-loose-mode-refused" 1 "mode 0600"
printf 'root=%s\n' "$TMPROOT/dry/root" > "$CFG_DIR/cfg600"; chmod 600 "$CFG_DIR/cfg600"
ln -s "$CFG_DIR/cfg600" "$CFG_DIR/cfg-link"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg-link" --key-prefix site/x --journal "$TMPROOT/cfgj.jsonl" --retention-days 30
expect_fail_rc_substr "config-symlink-refused" 1 "symlink"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/missing" --key-prefix site/x --journal "$TMPROOT/cfgj.jsonl" --retention-days 30
expect_fail_rc_substr "config-missing-refused" 1 "does not exist"
: > "$CFG_DIR/empty"; chmod 600 "$CFG_DIR/empty"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/empty" --key-prefix site/x --journal "$TMPROOT/cfgj.jsonl" --retention-days 30
expect_fail_rc_substr "config-empty-refused" 1 "empty"
printf '#!/bin/sh\nexit 0\n' > "$CFG_DIR/nonexec"; chmod 600 "$CFG_DIR/nonexec"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$CFG_DIR/nonexec" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$TMPROOT/cfgj.jsonl" --retention-days 30
expect_fail_rc_substr "provider-command-non-executable" 1 "not an executable regular file"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$SRC_LOG/journal.jsonl" --retention-days 30
expect_fail_rc_substr "journal-inside-source-refused" 1 "must not be inside --source-dir"
: > "$TMPROOT/j644.jsonl"; chmod 644 "$TMPROOT/j644.jsonl"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$TMPROOT/j644.jsonl" --retention-days 30
expect_fail_rc_substr "journal-loose-mode-refused" 1 "mode 0600"
ln -s "$TMPROOT/j644.jsonl" "$TMPROOT/jlink.jsonl"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$TMPROOT/jlink.jsonl" --retention-days 30
expect_fail_rc_substr "journal-symlink-refused" 1 "symlink"
ln -s "$TMPROOT/dry-dr.json" "$TMPROOT/report-link.json"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$TMPROOT/dr.jsonl" --retention-days 30 --report-json "$TMPROOT/report-link.json"
expect_fail_rc_substr "report-symlink-refused" 1 "symlink"
run_cmd bash "$MGR" ship --source-dir "$SRC_LOG" --provider-command "$LOCAL_PROVIDER" --provider-config "$CFG_DIR/cfg600" --key-prefix site/x --journal "$TMPROOT/dr.jsonl" --retention-days 30 --report-json "$SRC_LOG/report.json"
expect_fail_rc_substr "report-inside-source-refused" 1 "must not be inside --source-dir"

# --- Local reference provider direct contract -------------------------------
LOCAL_BASE="$TMPROOT/local-direct"; setup_local_root "$LOCAL_BASE"
LR_CFG="$LOCAL_BASE/config"
DIRECT_FILE="$TMPROOT/direct-file.bin"
printf 'direct-provider-data\n' > "$DIRECT_FILE"
D_SHA=$(sha256_of "$DIRECT_FILE"); D_BYTES=$(bytes_of "$DIRECT_FILE")
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "ns/direct.bin" --file "$DIRECT_FILE" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7
expect_ok "local-provider-put"
assert_contains "local-provider-put-stored" "$LAST_OUT" '"status":"stored"'
assert_contains "local-provider-put-worm-false" "$LAST_OUT" '"worm_proven":false'
assert_contains "local-provider-put-mode-none" "$LAST_OUT" '"object_lock_mode":"none"'
assert_mode "local-provider-object-0444" "$LOCAL_BASE/root/objects/ns/direct.bin" "444"
assert_mode "local-provider-journal-0600" "$LOCAL_BASE/root/provider-journal.tsv" "600"
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "ns/direct.bin" --file "$DIRECT_FILE" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7
expect_ok "local-provider-put-idempotent"
assert_contains "local-provider-put-exists" "$LAST_OUT" '"status":"exists"'
printf 'different-data\n' > "$TMPROOT/direct-other.bin"
O_SHA=$(sha256_of "$TMPROOT/direct-other.bin"); O_BYTES=$(bytes_of "$TMPROOT/direct-other.bin")
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "ns/direct.bin" --file "$TMPROOT/direct-other.bin" --sha256 "$O_SHA" --bytes "$O_BYTES" --retention-days 7
expect_fail_rc_substr "local-provider-conflict-refused" 1 "conflicting existing"
if [ "$(sha256_of "$LOCAL_BASE/root/objects/ns/direct.bin")" != "$D_SHA" ]; then
    fail "local-provider-conflict-no-overwrite" "object changed"
fi
pass "local-provider-conflict-no-overwrite"
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "ns/badsha" --file "$DIRECT_FILE" --sha256 "$(hex64 0)" --bytes "$D_BYTES" --retention-days 7
expect_fail_rc_substr "local-provider-put-sha-mismatch" 1 "does not match"
ln -s "$DIRECT_FILE" "$TMPROOT/direct-link.bin"
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "ns/link" --file "$TMPROOT/direct-link.bin" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7
expect_fail_rc_substr "local-provider-put-symlink-refused" 1 "symlink"
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "../escape" --file "$DIRECT_FILE" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7
expect_fail_rc_substr "local-provider-key-traversal" 2 "invalid --key"
run_cmd bash "$LOCAL_PROVIDER" stat --config "$LR_CFG" --key "ns/missing.bin"
expect_fail_rc_substr "local-provider-stat-missing" 1 "object not found"
run_cmd bash "$LOCAL_PROVIDER" stat --config "$LR_CFG" --key "ns/direct.bin"
expect_ok "local-provider-stat"
assert_contains "local-provider-stat-present" "$LAST_OUT" '"status":"present"'
run_cmd bash "$LOCAL_PROVIDER" get --config "$LR_CFG" --key "ns/direct.bin" --output "$TMPROOT/get-out.bin" --expected-sha256 "$D_SHA" --expected-bytes "$D_BYTES"
expect_ok "local-provider-get"
assert_mode "local-provider-get-mode-600" "$TMPROOT/get-out.bin" "600"
if [ "$(sha256_of "$TMPROOT/get-out.bin")" != "$D_SHA" ]; then
    fail "local-provider-get-content" "downloaded content mismatch"
fi
pass "local-provider-get-content"
run_cmd bash "$LOCAL_PROVIDER" get --config "$LR_CFG" --key "ns/direct.bin" --output "$TMPROOT/get-out.bin"
expect_ok "local-provider-get-idempotent-same"
run_cmd bash "$LOCAL_PROVIDER" get --config "$LR_CFG" --key "ns/direct.bin" --output "$TMPROOT/direct-other.bin"
expect_fail_rc_substr "local-provider-get-differing-output-refused" 1 "differing existing output"
ln -s "$TMPROOT/get-out.bin" "$TMPROOT/get-link.bin"
run_cmd bash "$LOCAL_PROVIDER" get --config "$LR_CFG" --key "ns/direct.bin" --output "$TMPROOT/get-link.bin"
expect_fail_rc_substr "local-provider-get-symlink-output-refused" 1 "symlink output"
run_cmd bash "$LOCAL_PROVIDER" get --config "$LR_CFG" --key "ns/direct.bin" --output "$TMPROOT/get-badsha.bin" --expected-sha256 "$(hex64 0)"
expect_fail_rc_substr "local-provider-get-expected-sha-mismatch" 1 "does not match --expected-sha256"
run_cmd bash "$LOCAL_PROVIDER" put --config "$LR_CFG" --key "other/item.bin" --file "$DIRECT_FILE" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7
expect_ok "local-provider-put-second"
run_cmd bash "$LOCAL_PROVIDER" list --config "$LR_CFG" --prefix "ns/"
expect_ok "local-provider-list-prefix"
assert_contains "local-provider-list-prefix-key" "$LAST_OUT" '"key":"ns/direct.bin"'
assert_not_contains "local-provider-list-prefix-excludes" "$LAST_OUT" '"key":"other/item.bin"'
run_cmd bash "$LOCAL_PROVIDER" list --config "$LR_CFG"
expect_ok "local-provider-list-all"
assert_contains "local-provider-list-all-key" "$LAST_OUT" '"key":"other/item.bin"'

# JSON config for local provider + unknown config key rejection.
JSON_CFG="$TMPROOT/local-json-config"
printf '{"root":"%s"}\n' "$LOCAL_BASE/root" > "$JSON_CFG"; chmod 600 "$JSON_CFG"
run_cmd bash "$LOCAL_PROVIDER" stat --config "$JSON_CFG" --key "ns/direct.bin"
expect_ok "local-provider-json-config"
printf 'root=%s\nbogus_key=1\n' "$LOCAL_BASE/root" > "$TMPROOT/local-bad-key-config"; chmod 600 "$TMPROOT/local-bad-key-config"
run_cmd bash "$LOCAL_PROVIDER" list --config "$TMPROOT/local-bad-key-config"
expect_fail_rc_substr "local-provider-unknown-config-key" 2 "unsupported provider config key"

# Tamper detection on local provider store.
TAMPER_BASE="$TMPROOT/local-tamper"; setup_local_root "$TAMPER_BASE"
env TMPDIR="$RUNTMP" bash "$LOCAL_PROVIDER" put --config "$TAMPER_BASE/config" --key "t/obj" --file "$DIRECT_FILE" --sha256 "$D_SHA" --bytes "$D_BYTES" --retention-days 7 >/dev/null
chmod u+w "$TAMPER_BASE/root/objects/t/obj"
printf 'X' >> "$TAMPER_BASE/root/objects/t/obj"
run_cmd bash "$LOCAL_PROVIDER" stat --config "$TAMPER_BASE/config" --key "t/obj"
expect_fail_rc_substr "local-provider-tamper-stat" 1 "tampered or corrupt"
run_cmd bash "$LOCAL_PROVIDER" get --config "$TAMPER_BASE/config" --key "t/obj" --output "$TMPROOT/tamper-get.bin"
expect_fail_rc_substr "local-provider-tamper-get" 1 "tampered or corrupt"

# --- Manager ship/verify with local reference provider ----------------------
SRC_LOCAL="$TMPROOT/src-local"; make_logical_source "$SRC_LOCAL" "local-manager-payload"
LB="$TMPROOT/mgr-local"; setup_local_root "$LB"
LJ="$TMPROOT/local-journal.jsonl"
printf '{"schema":"pgrust-offsite-worm-journal-v1","record_type":"run","operation":"ship","status":"PASS","recorded_at_utc":"2026-12-28T00:00:00Z","key_prefix":"pre","retention_days":1,"require_worm":false}\n' > "$LJ"
chmod 600 "$LJ"
LJ_FIRST=$(head -n 1 "$LJ")
LR="$TMPROOT/local-report.json"
LV="$TMPROOT/local-verify-report.json"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" \
    --key-prefix site/logical --journal "$LJ" --retention-days 30 \
    --apply --report-json "$LR"
expect_ok "manager-local-ship-apply"
assert_contains "manager-local-ship-warning-not-worm" "$LAST_OUT" "NOT WORM"
assert_contains "manager-local-ship-pass" "$LAST_OUT" "ship PASS"
assert_json_valid "manager-local-ship-report-valid" "$LR"
assert_json_eq "manager-local-ship-report-schema" "$LR" "schema" "pgrust-offsite-worm-report-v1"
assert_json_eq "manager-local-ship-report-status" "$LR" "status" "PASS"
assert_json_eq "manager-local-ship-report-mode" "$LR" "mode" "apply"
assert_json_eq "manager-local-ship-report-apply" "$LR" "apply" "true"
assert_json_eq "manager-local-ship-report-stored" "$LR" "counts.stored" "4"
assert_json_eq "manager-local-ship-report-worm" "$LR" "objects.0.worm_proven" "false"
assert_json_eq "manager-local-ship-report-lockmode" "$LR" "objects.0.object_lock_mode" "none"
assert_json_eq "manager-local-ship-report-retain" "$LR" "objects.0.retain_until_utc" "null"
assert_mode "manager-local-report-mode-600" "$LR" "600"
assert_mode "manager-local-journal-mode-600" "$LJ" "600"
if [ "$(head -n 1 "$LJ")" != "$LJ_FIRST" ]; then
    fail "manager-local-journal-preserves-preexisting" "first journal line changed"
fi
pass "manager-local-journal-preserves-preexisting"
if ! grep -Fq '"record_type":"run"' "$LJ" || ! grep -Fq '"status":"PASS"' "$LJ"; then
    fail "manager-local-journal-run-record" "missing run PASS record"
fi
pass "manager-local-journal-run-record"
assert_contains "manager-local-journal-worm-false" "$(cat "$LJ")" '"worm_proven":false'
LOCAL_FP_BEFORE=$(tree_fingerprint "$LB/root")
SRC_FP_BEFORE=$(tree_fingerprint "$SRC_LOCAL")
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" \
    --key-prefix site/logical --journal "$LJ" --retention-days 30 --apply
expect_ok "manager-local-reship-idempotent"
assert_contains "manager-local-reship-exists" "$LAST_OUT" "exists=4"
# provider journal changes on nothing for exists; objects unchanged
if [ "$(tree_fingerprint "$SRC_LOCAL")" != "$SRC_FP_BEFORE" ]; then
    fail "manager-local-source-unchanged" "source dir changed"
fi
pass "manager-local-source-unchanged"

run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" \
    --key-prefix site/logical --journal "$LJ" --retention-days 30 \
    --report-json "$LV"
expect_ok "manager-local-verify"
assert_contains "manager-local-verify-pass" "$LAST_OUT" "verify PASS"
assert_json_eq "manager-local-verify-status" "$LV" "status" "PASS"
assert_json_eq "manager-local-verify-verified" "$LV" "counts.verified" "4"
assert_json_eq "manager-local-verify-worm" "$LV" "objects.0.worm_proven" "false"
assert_mode "manager-local-verify-report-mode-600" "$LV" "600"
if [ "$(tree_fingerprint "$LB/root")" != "$LOCAL_FP_BEFORE" ]; then
    fail "manager-local-verify-no-provider-mutation" "provider root changed during verify"
fi
pass "manager-local-verify-no-provider-mutation"
if [ -n "$(find "$RUNTMP" -mindepth 1 -print 2>/dev/null)" ]; then
    fail "manager-local-verify-temp-clean" "temp files left behind"
fi
pass "manager-local-verify-temp-clean"

run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" \
    --key-prefix site/logical --require-worm --report-json "$TMPROOT/local-vfail.json"
expect_fail_rc_substr "manager-local-require-worm-rejected" 1 "worm_proven=false rejected by --require-worm"
assert_json_eq "manager-local-require-worm-report-fail" "$TMPROOT/local-vfail.json" "status" "FAIL"
LB_NEG="$TMPROOT/mgr-local-neg"; setup_local_root "$LB_NEG"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB_NEG/config" \
    --key-prefix site/local2 --journal "$TMPROOT/local2.jsonl" --retention-days 30 \
    --object-lock-mode COMPLIANCE --apply
expect_fail_rc_substr "manager-local-object-lock-mismatch" 1 "does not match requested"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB_NEG/config" \
    --key-prefix site/local3 --journal "$TMPROOT/local3.jsonl" --retention-days 30 \
    --require-worm --apply
expect_fail_rc_substr "manager-local-ship-require-worm-rejected" 1 "worm_proven=false rejected by --require-worm"
LB_ALLOW="$TMPROOT/mgr-local-allow"; setup_local_root "$LB_ALLOW"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB_ALLOW/config" \
    --key-prefix site/local4 --journal "$TMPROOT/local4.jsonl" --retention-days 30 \
    --allow-non-worm --apply
expect_ok "manager-local-allow-non-worm"

# manager ship with --provider-command-arg argv list
ARG_BASE="$TMPROOT/arg-local"; setup_local_root "$ARG_BASE"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command-arg /bin/bash --provider-command-arg "$LOCAL_PROVIDER" \
    --provider-config "$ARG_BASE/config" --key-prefix arg/local \
    --journal "$TMPROOT/arg-journal.jsonl" --retention-days 30 --apply
expect_ok "manager-provider-command-arg-list"

# status journal summary
STATUS_OUT="$TMPROOT/status.json"
run_cmd bash "$MGR" status --journal "$LJ" --report-json "$STATUS_OUT"
expect_ok "status-valid-journal"
assert_json_valid "status-report-json-valid" "$STATUS_OUT"
assert_json_eq "status-report-schema" "$STATUS_OUT" "schema" "pgrust-offsite-worm-status-v1"
assert_mode "status-report-mode-600" "$STATUS_OUT" "600"
assert_contains "status-stdout-schema" "$LAST_OUT" "pgrust-offsite-worm-status-v1"
STATUS_BAD="$TMPROOT/bad-journal.jsonl"
printf '%s\nnot-json\n' "$LJ_FIRST" > "$STATUS_BAD"; chmod 600 "$STATUS_BAD"
run_cmd bash "$MGR" status --journal "$STATUS_BAD"
expect_fail_rc_substr "status-malformed-journal" 1 "malformed journal JSON"
run_cmd bash "$MGR" status --journal "$TMPROOT/j644.jsonl"
expect_fail_rc_substr "status-loose-journal-mode" 1 "mode 0600"

# --- Manager list-remote with local provider --------------------------------
LIST_REPORT="$TMPROOT/list-local.json"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" list-remote \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" \
    --report-json "$LIST_REPORT"
expect_ok "manager-local-list-remote"
assert_json_eq "manager-local-list-remote-status" "$LIST_REPORT" "status" "PASS"
assert_json_eq "manager-local-list-remote-count" "$LIST_REPORT" "counts.objects" "4"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" list-remote \
    --provider-command "$LOCAL_PROVIDER" --provider-config "$LB/config" --require-worm
expect_fail_rc_substr "manager-local-list-remote-require-worm" 1 "worm_proven=false rejected by --require-worm"

# --- Fake WORM fixture provider: positive COMPLIANCE/GOVERNANCE paths ------
FIX_BASE="$TMPROOT/fix-compliance"; setup_fixture_root "$FIX_BASE"
FJ="$TMPROOT/fix-journal.jsonl"
FR="$TMPROOT/fix-report.json"
FV="$TMPROOT/fix-verify.json"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_BASE/config" \
    --key-prefix site/worm --journal "$FJ" --retention-days 30 \
    --require-worm --apply --report-json "$FR"
expect_ok "fixture-worm-ship-require-worm"
assert_json_eq "fixture-worm-ship-report-status" "$FR" "status" "PASS"
assert_json_eq "fixture-worm-ship-report-stored" "$FR" "counts.stored" "4"
assert_json_eq "fixture-worm-ship-mode" "$FR" "objects.0.object_lock_mode" "COMPLIANCE"
assert_json_eq "fixture-worm-ship-requested-mode" "$FR" "requested_object_lock_mode" "COMPLIANCE"
assert_json_eq "fixture-worm-ship-worm-true" "$FR" "objects.0.worm_proven" "true"
assert_json_eq "fixture-worm-ship-require-true" "$FR" "require_worm" "true"
if [ "$(json_get "$FR" "objects.0.retain_until_utc")" = "null" ]; then
    fail "fixture-worm-ship-retain-present" "retain_until_utc null"
fi
pass "fixture-worm-ship-retain-present"
if [ -z "$(json_get "$FR" "objects.0.version_id")" ]; then
    fail "fixture-worm-ship-version-id" "version_id empty"
fi
pass "fixture-worm-ship-version-id"
assert_contains "fixture-worm-journal-proof" "$(cat "$FJ")" '"worm_proven":true'
assert_contains "fixture-worm-journal-mode" "$(cat "$FJ")" '"object_lock_mode":"COMPLIANCE"'
assert_mode "fixture-worm-journal-mode-600" "$FJ" "600"
assert_mode "fixture-worm-report-mode-600" "$FR" "600"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_BASE/config" \
    --key-prefix site/worm --journal "$FJ" --retention-days 30 \
    --require-worm --report-json "$FV"
expect_ok "fixture-worm-verify-require-worm"
assert_json_eq "fixture-worm-verify-status" "$FV" "status" "PASS"
assert_json_eq "fixture-worm-verify-verified" "$FV" "counts.verified" "4"
assert_json_eq "fixture-worm-verify-worm" "$FV" "objects.0.worm_proven" "true"
# Reship idempotent returns exists with matching proof.
FIX_FP_BEFORE=$(tree_fingerprint "$FIX_BASE/root")
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_BASE/config" \
    --key-prefix site/worm --journal "$FJ" --retention-days 30 \
    --require-worm --apply --report-json "$TMPROOT/fix-reship.json"
expect_ok "fixture-worm-reship-idempotent"
assert_contains "fixture-worm-reship-exists" "$LAST_OUT" "exists=4"
assert_json_eq "fixture-worm-reship-report-exists" "$TMPROOT/fix-reship.json" "counts.exists" "4"
if [ "$(tree_fingerprint "$FIX_BASE/root")" != "$FIX_FP_BEFORE" ]; then
    fail "fixture-worm-reship-no-provider-mutation" "provider root changed on exists"
fi
pass "fixture-worm-reship-no-provider-mutation"
# Verify with retention longer than stored retention must fail.
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_BASE/config" \
    --key-prefix site/worm --retention-days 365 --require-worm \
    --report-json "$TMPROOT/fix-vshort.json"
expect_fail_rc_substr "fixture-worm-verify-short-retention" 1 "retention too short"
assert_json_eq "fixture-worm-verify-short-report-fail" "$TMPROOT/fix-vshort.json" "status" "FAIL"

# Explicit GOVERNANCE mode.
FIX_GOV="$TMPROOT/fix-governance"; setup_fixture_root "$FIX_GOV"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_GOV/config" \
    --key-prefix site/gov --journal "$TMPROOT/gov-journal.jsonl" \
    --retention-days 30 --object-lock-mode GOVERNANCE --require-worm --apply \
    --report-json "$TMPROOT/gov-report.json"
expect_ok "fixture-governance-ship"
assert_json_eq "fixture-governance-report-mode" "$TMPROOT/gov-report.json" "objects.0.object_lock_mode" "GOVERNANCE"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_GOV/config" \
    --key-prefix site/gov --require-worm
expect_ok "fixture-governance-verify"

# Ship without --require-worm / no explicit mode still accepts WORM proof and
# records worm_proven=true without warning.
FIX_DEF="$TMPROOT/fix-default"; setup_fixture_root "$FIX_DEF"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_DEF/config" \
    --key-prefix site/def --journal "$TMPROOT/def-journal.jsonl" \
    --retention-days 30 --apply --report-json "$TMPROOT/def-report.json"
expect_ok "fixture-default-mode-ship"
assert_json_eq "fixture-default-mode-worm" "$TMPROOT/def-report.json" "objects.0.worm_proven" "true"
assert_json_eq "fixture-default-mode-mode" "$TMPROOT/def-report.json" "objects.0.object_lock_mode" "COMPLIANCE"

# --- Fake WORM fixture provider: negative proofs / failures -----------------
neg_fixture_case() {
    local case_name=$1 behavior=$2 needle=$3
    local base="$TMPROOT/neg-$case_name"
    setup_fixture_root "$base"
    local journal="$TMPROOT/neg-$case_name.jsonl"
    local report="$TMPROOT/neg-$case_name-report.json"
    run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="$behavior" OW_FIXTURE_SECRET="SECRET-$case_name-9988" \
        bash "$MGR" ship --source-dir "$SRC_LOCAL" \
        --provider-command "$FIXTURE_PROVIDER" --provider-config "$base/config" \
        --key-prefix "neg/$case_name" --journal "$journal" --retention-days 30 \
        --require-worm --apply --report-json "$report"
    expect_fail_rc_substr "neg-$case_name" 1 "$needle"
    assert_json_eq "neg-$case_name-report-fail" "$report" "status" "FAIL"
    assert_not_contains "neg-$case_name-secret-out" "$LAST_OUT" "SECRET-$case_name-9988"
    assert_file_no_secret "neg-$case_name-secret-report" "$report" "SECRET-$case_name-9988"
    if [ -e "$journal" ]; then
        assert_file_no_secret "neg-$case_name-secret-journal" "$journal" "SECRET-$case_name-9988"
        if grep -Fq '"record_type":"object","operation":"ship","status":"stored"' "$journal" || grep -Fq '"record_type":"object","operation":"ship","status":"exists"' "$journal"; then
            fail "neg-$case_name-journal-no-success" "journal recorded success"
        fi
        pass "neg-$case_name-journal-no-success"
        if grep -Fq '"record_type":"run","operation":"ship","status":"PASS"' "$journal"; then
            fail "neg-$case_name-journal-run-not-pass" "journal recorded run PASS"
        fi
        pass "neg-$case_name-journal-run-not-pass"
    fi
}

neg_fixture_case "short-retention" "short_retention" "retention too short"
neg_fixture_case "expired" "expired" "retention expired"
neg_fixture_case "false-proof" "false_proof" "worm_proven=false rejected by --require-worm"
neg_fixture_case "mode-none" "mode_none" "worm_proven=false rejected by --require-worm"
neg_fixture_case "worm-true-null-retention" "worm_true_null_retention" "missing retain_until_utc"
neg_fixture_case "malformed-json" "malformed_json" "malformed/invalid JSON"
neg_fixture_case "extra-stdout" "extra_stdout" "malformed/invalid JSON"
neg_fixture_case "missing-field" "missing_field" "malformed/invalid JSON"
neg_fixture_case "nonzero" "nonzero" "provider subcommand 'put' failed"

# Worm true with null retention rejected even without --require-worm.
FIX_NULL="$TMPROOT/fix-nullret"; setup_fixture_root "$FIX_NULL"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="worm_true_null_retention" \
    bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_NULL/config" \
    --key-prefix neg/null --journal "$TMPROOT/neg-null.jsonl" --retention-days 30 --apply
expect_fail_rc_substr "neg-worm-true-null-retention-no-require" 1 "worm_proven=true requires retain_until_utc"

# mode_none without --require-worm/no mode request is accepted as non-WORM with warning.
FIX_MN="$TMPROOT/fix-mode-none-ok"; setup_fixture_root "$FIX_MN"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="mode_none" \
    bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_MN/config" \
    --key-prefix nonworm/mode --journal "$TMPROOT/mode-none-ok.jsonl" --retention-days 30 --apply \
    --report-json "$TMPROOT/mode-none-ok.json"
expect_ok "fixture-mode-none-non-require-accepted"
assert_contains "fixture-mode-none-warning" "$LAST_OUT" "NOT WORM"
assert_json_eq "fixture-mode-none-report-false" "$TMPROOT/mode-none-ok.json" "objects.0.worm_proven" "false"

# false_proof without --require-worm and no explicit mode accepted as non-WORM with warning.
FIX_FP="$TMPROOT/fix-false-ok"; setup_fixture_root "$FIX_FP"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="false_proof" \
    bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_FP/config" \
    --key-prefix nonworm/fp --journal "$TMPROOT/fp-ok.jsonl" --retention-days 30 --apply
expect_ok "fixture-false-proof-non-require-accepted"
assert_contains "fixture-false-proof-warning" "$LAST_OUT" "worm_proven=false"

# --- Secret handling: stderr suppressed, argv/env not logged ----------------
SECRET_VAL="SUPERSECRET-W243-TOKEN-7788"
SEC_BASE="$TMPROOT/fix-secret"; setup_fixture_root "$SEC_BASE"
SEC_ARGV="$TMPROOT/fix-secret.argv"
SEC_REPORT="$TMPROOT/fix-secret-report.json"
SEC_JOURNAL="$TMPROOT/fix-secret-journal.jsonl"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="secret_stderr_ok" \
    OW_FIXTURE_SECRET="$SECRET_VAL" OW_FIXTURE_ARGV_LOG="$SEC_ARGV" \
    OW_FAKE_CREDENTIAL="$SECRET_VAL" \
    bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$SEC_BASE/config" \
    --key-prefix sec/worm --journal "$SEC_JOURNAL" --retention-days 30 \
    --require-worm --apply --report-json "$SEC_REPORT"
expect_ok "secret-stderr-suppressed-success"
assert_not_contains "secret-not-in-manager-output" "$LAST_OUT" "$SECRET_VAL"
assert_file_no_secret "secret-not-in-report" "$SEC_REPORT" "$SECRET_VAL"
assert_file_no_secret "secret-not-in-journal" "$SEC_JOURNAL" "$SECRET_VAL"
assert_file_no_secret "secret-not-in-provider-argv-log" "$SEC_ARGV" "$SECRET_VAL"
if [ -e "$SEC_ARGV" ] && [ ! -s "$SEC_ARGV" ]; then
    fail "secret-provider-argv-log-written" "argv log empty"
fi
pass "secret-provider-argv-log-written"

# --- Partial failure --------------------------------------------------------
PART_BASE="$TMPROOT/fix-partial"; setup_fixture_root "$PART_BASE"
PART_J="$TMPROOT/partial-journal.jsonl"
PART_R="$TMPROOT/partial-report.json"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_FAIL_KEY=".meta" \
    bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$PART_BASE/config" \
    --key-prefix part/worm --journal "$PART_J" --retention-days 30 \
    --require-worm --apply --report-json "$PART_R"
expect_fail_rc_substr "partial-failure" 1 "provider subcommand 'put' failed"
assert_json_eq "partial-failure-report-status" "$PART_R" "status" "FAIL"
assert_json_eq "partial-failure-report-stored" "$PART_R" "counts.stored" "1"
assert_json_eq "partial-failure-report-failed" "$PART_R" "counts.failed" "1"
assert_json_eq "partial-failure-report-skipped" "$PART_R" "counts.skipped" "2"
if ! grep -Fq '"record_type":"object","operation":"ship","status":"stored"' "$PART_J"; then
    fail "partial-failure-first-object-journaled" "first object not stored in journal"
fi
pass "partial-failure-first-object-journaled"
if ! grep -Fq '"record_type":"object","operation":"ship","status":"failed"' "$PART_J"; then
    fail "partial-failure-failed-object-journaled" "failed object not journaled"
fi
pass "partial-failure-failed-object-journaled"
if ! grep -Fq '"record_type":"run","operation":"ship","status":"FAIL"' "$PART_J"; then
    fail "partial-failure-run-fail-journaled" "run FAIL not journaled"
fi
pass "partial-failure-run-fail-journaled"
if grep -Fq '"record_type":"run","operation":"ship","status":"PASS"' "$PART_J"; then
    fail "partial-failure-no-run-pass" "run PASS recorded on partial failure"
fi
pass "partial-failure-no-run-pass"
run_cmd bash "$MGR" status --journal "$PART_J"
expect_ok "partial-failure-journal-status-valid"

# --- Conflict / overwrite refusal -------------------------------------------
CONF_BASE="$TMPROOT/fix-conflict"; setup_fixture_root "$CONF_BASE"
SRC_C1="$TMPROOT/src-conflict-1"; make_logical_source "$SRC_C1" "conflict-payload-one"
SRC_C2="$TMPROOT/src-conflict-2"; make_logical_source "$SRC_C2" "conflict-payload-two"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_C1" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$CONF_BASE/config" \
    --key-prefix conf/site --journal "$TMPROOT/conf1.jsonl" --retention-days 30 \
    --require-worm --apply
expect_ok "conflict-first-ship"
CONF_SHA1=$(sha256_of "$CONF_BASE/root/objects/conf/site/appdb_20261229T000000Z.dump.enc")
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_C2" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$CONF_BASE/config" \
    --key-prefix conf/site --journal "$TMPROOT/conf2.jsonl" --retention-days 30 \
    --require-worm --apply --report-json "$TMPROOT/conf2-report.json"
expect_fail_rc_substr "conflict-second-ship-refused" 1 "provider subcommand 'put' failed"
assert_json_eq "conflict-report-fail" "$TMPROOT/conf2-report.json" "status" "FAIL"
if grep -Fq '"record_type":"object","operation":"ship","status":"stored"' "$TMPROOT/conf2.jsonl" || grep -Fq '"record_type":"object","operation":"ship","status":"exists"' "$TMPROOT/conf2.jsonl"; then
    fail "conflict-journal-no-success" "conflict journal recorded success"
fi
pass "conflict-journal-no-success"
if [ "$(sha256_of "$CONF_BASE/root/objects/conf/site/appdb_20261229T000000Z.dump.enc")" != "$CONF_SHA1" ]; then
    fail "conflict-remote-not-overwritten" "remote object overwritten"
fi
pass "conflict-remote-not-overwritten"

# Direct provider overwrite refusal with different bytes on same key.
CONF_OTHER="$TMPROOT/conflict-other.bin"; printf 'other-bytes\n' > "$CONF_OTHER"
run_cmd bash "$FIXTURE_PROVIDER" put --config "$CONF_BASE/config" --key "conf/key" --file "$SRC_C1/appdb_20261229T000000Z.dump.enc" --sha256 "$(sha256_of "$SRC_C1/appdb_20261229T000000Z.dump.enc")" --bytes "$(bytes_of "$SRC_C1/appdb_20261229T000000Z.dump.enc")" --retention-days 30 --object-lock-mode COMPLIANCE
expect_ok "fixture-direct-put"
run_cmd bash "$FIXTURE_PROVIDER" put --config "$CONF_BASE/config" --key "conf/key" --file "$CONF_OTHER" --sha256 "$(sha256_of "$CONF_OTHER")" --bytes "$(bytes_of "$CONF_OTHER")" --retention-days 30 --object-lock-mode COMPLIANCE
expect_fail_rc_substr "fixture-direct-overwrite-refused" 1 "conflicting existing"

# --- Verify negatives: tamper, missing, expired/short/false proofs, bad get -
tamper_verify_case() {
    local case_name=$1 action=$2 needle=$3
    local base="$TMPROOT/vneg-$case_name"
    setup_fixture_root "$base"
    env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
        --provider-command "$FIXTURE_PROVIDER" --provider-config "$base/config" \
        --key-prefix "vneg/$case_name" --journal "$TMPROOT/vneg-$case_name-j.jsonl" \
        --retention-days 30 --require-worm --apply >/dev/null 2>&1 || fail "vneg-$case_name-setup" "ship failed"
    local obj="$base/root/objects/vneg/$case_name/appdb_20261229T000000Z.dump.enc"
    case "$action" in
        tamper)
            chmod u+w "$obj"
            printf 'TAMPER' >> "$obj"
            ;;
        missing)
            rm -f -- "$obj"
            ;;
    esac
    run_cmd env TMPDIR="$RUNTMP" bash "$MGR" verify --source-dir "$SRC_LOCAL" \
        --provider-command "$FIXTURE_PROVIDER" --provider-config "$base/config" \
        --key-prefix "vneg/$case_name" --require-worm --retention-days 30 \
        --report-json "$TMPROOT/vneg-$case_name-report.json"
    expect_fail_rc_substr "verify-$case_name" 1 "$needle"
    assert_json_eq "verify-$case_name-report-fail" "$TMPROOT/vneg-$case_name-report.json" "status" "FAIL"
}
tamper_verify_case "tampered" tamper "provider subcommand 'stat' failed"
tamper_verify_case "missing" missing "provider subcommand 'stat' failed"

# Seed provider directly with weak proofs then verify --require-worm fails.
verify_seed_case() {
    local case_name=$1 seed_behavior=$2 verify_behavior=$3 needle=$4
    local base="$TMPROOT/vseed-$case_name"
    seed_fixture_source "$SRC_LOCAL" "vseed/$case_name" "$base" "$seed_behavior"
    run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="$verify_behavior" OW_FIXTURE_SECRET="VSEED-$case_name-3344" \
        bash "$MGR" verify --source-dir "$SRC_LOCAL" \
        --provider-command "$FIXTURE_PROVIDER" --provider-config "$base/config" \
        --key-prefix "vseed/$case_name" --require-worm --retention-days 30 \
        --report-json "$TMPROOT/vseed-$case_name-report.json"
    expect_fail_rc_substr "verify-seed-$case_name" 1 "$needle"
    assert_json_eq "verify-seed-$case_name-report-fail" "$TMPROOT/vseed-$case_name-report.json" "status" "FAIL"
    assert_not_contains "verify-seed-$case_name-secret-out" "$LAST_OUT" "VSEED-$case_name-3344"
    assert_file_no_secret "verify-seed-$case_name-secret-report" "$TMPROOT/vseed-$case_name-report.json" "VSEED-$case_name-3344"
}
verify_seed_case "short-retention" "short_retention" "normal" "retention too short"
verify_seed_case "expired" "expired" "normal" "retention expired"
verify_seed_case "false-proof" "false_proof" "normal" "worm_proven=false rejected by --require-worm"
verify_seed_case "mode-none" "mode_none" "normal" "worm_proven=false rejected by --require-worm"
verify_seed_case "malformed" "normal" "malformed_json" "malformed/invalid JSON"
verify_seed_case "extra-stdout" "normal" "extra_stdout" "malformed/invalid JSON"
verify_seed_case "missing-field" "normal" "missing_field" "malformed/invalid JSON"
verify_seed_case "nonzero" "normal" "nonzero" "provider subcommand 'stat' failed"

# Provider returns valid record but get writes corrupted bytes.
CG_BASE="$TMPROOT/vseed-corrupt-get"
seed_fixture_source "$SRC_LOCAL" "vseed/corrupt-get" "$CG_BASE" "normal"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="corrupt_get" bash "$MGR" verify \
    --source-dir "$SRC_LOCAL" --provider-command "$FIXTURE_PROVIDER" \
    --provider-config "$CG_BASE/config" --key-prefix "vseed/corrupt-get" \
    --require-worm --retention-days 30 --report-json "$TMPROOT/vseed-corrupt-get-report.json"
expect_fail_rc_substr "verify-corrupt-get-output" 1 "fetched object sha256/bytes mismatch"
assert_json_eq "verify-corrupt-get-report-fail" "$TMPROOT/vseed-corrupt-get-report.json" "status" "FAIL"

# --- list-remote fixture positive/negative ---------------------------------
FIX_LIST_BASE="$TMPROOT/fix-list"; setup_fixture_root "$FIX_LIST_BASE"
env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_LIST_BASE/config" \
    --key-prefix "list/site" --journal "$TMPROOT/fix-list-journal.jsonl" \
    --retention-days 30 --require-worm --apply >/dev/null 2>&1
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" list-remote \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_LIST_BASE/config" \
    --require-worm --report-json "$TMPROOT/fix-list-report.json"
expect_ok "fixture-list-remote-require-worm"
assert_json_eq "fixture-list-remote-report-status" "$TMPROOT/fix-list-report.json" "status" "PASS"
assert_json_eq "fixture-list-remote-report-count" "$TMPROOT/fix-list-report.json" "counts.objects" "4"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" list-remote \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_LIST_BASE/config" \
    --prefix "list/site/appdb"
expect_ok "fixture-list-remote-prefix"
assert_contains "fixture-list-remote-prefix-count" "$LAST_OUT" "objects=3"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="malformed_json" bash "$MGR" list-remote \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_LIST_BASE/config"
expect_fail_rc_substr "fixture-list-remote-malformed" 1 "malformed/invalid JSON"
run_cmd env TMPDIR="$RUNTMP" OW_FIXTURE_BEHAVIOR="extra_stdout" bash "$MGR" list-remote \
    --provider-command "$FIXTURE_PROVIDER" --provider-config "$FIX_LIST_BASE/config"
expect_fail_rc_substr "fixture-list-remote-extra-stdout" 1 "malformed/invalid JSON"

# --- Provider timeout -------------------------------------------------------
SLOW_PROVIDER="$TMPROOT/slow-provider.sh"
cat > "$SLOW_PROVIDER" <<'EOF'
#!/usr/bin/env bash
sleep 5
printf '{}\n'
EOF
chmod 700 "$SLOW_PROVIDER"
TO_BASE="$TMPROOT/fix-timeout"; setup_fixture_root "$TO_BASE"
run_cmd env TMPDIR="$RUNTMP" bash "$MGR" ship --source-dir "$SRC_LOCAL" \
    --provider-command "$SLOW_PROVIDER" --provider-config "$TO_BASE/config" \
    --key-prefix to/x --journal "$TMPROOT/to-journal.jsonl" --retention-days 30 \
    --apply --provider-timeout-seconds 1 --report-json "$TMPROOT/to-report.json"
expect_fail_rc_substr "provider-timeout-fail-closed" 1 "timed out"
assert_json_eq "provider-timeout-report-fail" "$TMPROOT/to-report.json" "status" "FAIL"

printf '%s: %d passed, 0 failed\n' "$SCRIPT_NAME" "$PASS_COUNT"
