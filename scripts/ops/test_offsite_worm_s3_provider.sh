#!/usr/bin/env bash
# Offline tests for scripts/ops/offsite_worm_s3_provider.sh (W244).
# Uses scripts/ops/fixtures/fake_aws_s3api.pl (local fake WORM store + argv
# log; no AWS credentials, network, Docker, or real cloud calls). Compatible
# with macOS bash 3.2 and Linux bash 5.x; requires bash, Perl core modules,
# and sha256sum or shasum (all present in official postgres:18, which has no
# python3/jq/aws CLI).
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PROVIDER="$SCRIPT_DIR/offsite_worm_s3_provider.sh"
FAKE_AWS="$SCRIPT_DIR/fixtures/fake_aws_s3api.pl"

usage() {
    cat <<'EOF'
Usage: test_offsite_worm_s3_provider.sh [--help]

Run offline tests for scripts/ops/offsite_worm_s3_provider.sh using the local
fake aws CLI fixture and temp store. No AWS credentials, network, or Docker.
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
if [ ! -f "$PROVIDER" ]; then
    printf '%s: error: missing provider: %s\n' "$SCRIPT_NAME" "$PROVIDER" >&2
    exit 1
fi
if [ ! -f "$FAKE_AWS" ]; then
    printf '%s: error: missing fake aws: %s\n' "$SCRIPT_NAME" "$FAKE_AWS" >&2
    exit 1
fi
if [ ! -x "$FAKE_AWS" ]; then
    printf '%s: error: fake aws is not executable: %s\n' "$SCRIPT_NAME" "$FAKE_AWS" >&2
    exit 1
fi

# Never inherit real cloud credentials/knobs from caller; only canary values
# are inherited by the provider/fake aws to prove the provider never reads,
# copies, logs, or places them in argv.
unset FAKE_AWS_STORE FAKE_AWS_LOG
unset FAKE_AWS_FAIL_PUT FAKE_AWS_PRECONDITION_FAIL FAKE_AWS_UNSUPPORTED_CONDITIONAL
unset FAKE_AWS_BAD_DIGEST FAKE_AWS_NO_LOCK_ON_PUT FAKE_AWS_EXPIRED_RETENTION_ON_PUT
unset FAKE_AWS_SHORT_RETENTION_ON_PUT FAKE_AWS_WRONG_METADATA_ON_PUT
unset FAKE_AWS_HEAD_NO_LOCK FAKE_AWS_HEAD_EXPIRED FAKE_AWS_HEAD_NO_META
unset FAKE_AWS_HEAD_NO_VERSION FAKE_AWS_HEAD_BAD_JSON FAKE_AWS_HEAD_ERROR
unset FAKE_AWS_GET_CORRUPT FAKE_AWS_GET_ERROR FAKE_AWS_VERSION_MISMATCH
unset FAKE_AWS_LIST_PAGE_SIZE FAKE_AWS_LIST_LOOP FAKE_AWS_LIST_MISSING_TOKEN
unset FAKE_AWS_LIST_BAD_JSON FAKE_AWS_LIST_ERROR FAKE_AWS_NO_BUCKET FAKE_AWS_BUCKET_NO_OBJECT_LOCK

CANARY_SECRET="pgrust-worm-secret-canary-W244-DO-NOT-LEAK"
CANARY_TOKEN="pgrust-worm-session-token-canary-W244-DO-NOT-LEAK"
CANARY_KEY_ID="AKIAW244CANARYNOTREAL"
export AWS_SECRET_ACCESS_KEY="$CANARY_SECRET"
export AWS_SESSION_TOKEN="$CANARY_TOKEN"
export AWS_ACCESS_KEY_ID="$CANARY_KEY_ID"

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-worm-s3-test.XXXXXX")
cleanup_tmp() {
    set +e
    rm -rf -- "$TMPROOT"
}
trap cleanup_tmp EXIT HUP INT TERM
umask 077

STORE="$TMPROOT/store"
AWS_LOG="$TMPROOT/fake-aws.log"
ALL_LOG="$TMPROOT/test.log"
OUT_DIR="$TMPROOT/out"
mkdir -p "$STORE" "$OUT_DIR"
: > "$AWS_LOG"
: > "$ALL_LOG"

export FAKE_AWS_STORE="$STORE"
export FAKE_AWS_LOG="$AWS_LOG"

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUT=""
LAST_ERR=""
LAST_RC=0
LOG_MARK=0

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
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT" >&2
    exit 1
}

run_cmd() {
    local out="$TMPROOT/cmd.out" err="$TMPROOT/cmd.err"
    : > "$out"
    : > "$err"
    set +e
    "$@" > "$out" 2> "$err"
    LAST_RC=$?
    set -e
    LAST_OUT=$(cat "$out")
    LAST_ERR=$(cat "$err")
    {
        printf 'CMD'
        printf ' %s' "$@"
        printf '\n--- STDOUT ---\n%s\n--- STDERR ---\n%s\nRC=%s\n' \
            "$LAST_OUT" "$LAST_ERR" "$LAST_RC"
    } >> "$ALL_LOG"
}

expect_ok() {
    local c=$1
    [ "$LAST_RC" -eq 0 ] || fail "$c" "expected rc=0, got rc=$LAST_RC" "$LAST_ERR"
    [ -z "$LAST_ERR" ] || fail "$c" "unexpected stderr on success" "$LAST_ERR"
    pass "$c"
}

expect_usage_error() {
    local c=$1
    [ "$LAST_RC" -eq 2 ] || fail "$c" "expected usage rc=2, got rc=$LAST_RC" "$LAST_ERR"
    [ ! -s "$TMPROOT/cmd.out" ] || fail "$c" "usage error wrote stdout" "$LAST_OUT"
    pass "$c"
}

expect_fail() {
    local c=$1 needle=${2:-}
    [ "$LAST_RC" -ne 0 ] || fail "$c" "expected failure but rc=0" "$LAST_OUT"
    [ ! -s "$TMPROOT/cmd.out" ] || fail "$c" "error path wrote stdout" "$LAST_OUT"
    if [ -n "$needle" ]; then
        case "$LAST_ERR" in
            *"$needle"*) ;;
            *) fail "$c" "stderr missing '$needle' (rc=$LAST_RC)" "$LAST_ERR" ;;
        esac
    fi
    pass "$c"
}

expect_stdout_contains() {
    local c=$1 needle=$2
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *) fail "$c" "stdout missing '$needle'" "$LAST_OUT" ;;
    esac
    pass "$c"
}

expect_single_json_line() {
    local c=$1 lines
    [ -s "$TMPROOT/cmd.out" ] || fail "$c" "empty JSON stdout"
    lines=$(wc -l < "$TMPROOT/cmd.out" | tr -d '[:space:]')
    [ "$lines" -eq 1 ] || fail "$c" "expected single stdout line, got $lines" "$LAST_OUT"
    pass "$c"
}

json_field() {
    local path=$1
    perl -MJSON::PP -e '
        local $/;
        my $raw = <STDIN>;
        my $j = eval { JSON::PP->new->decode($raw) };
        exit 2 if $@ || ref($j) ne "HASH";
        my @p = split /\./, shift;
        my $v = $j;
        for my $t (@p) {
            if (ref($v) eq "ARRAY" && $t =~ /^\d+$/) {
                $v = $v->[$t];
            } elsif (ref($v) eq "HASH") {
                $v = $v->{$t};
            } else {
                $v = undef;
                last;
            }
        }
        if (!defined $v) {
            print "null\n";
        } elsif (ref($v) eq "JSON::PP::Boolean") {
            print(($v ? "true" : "false"), "\n");
        } elsif (ref($v) eq "ARRAY") {
            print scalar(@$v), "\n";
        } elsif (ref($v)) {
            print "ref\n";
        } else {
            print "$v\n";
        }
    ' "$path" < "$TMPROOT/cmd.out"
}

expect_json_field() {
    local c=$1 path=$2 want=$3 got
    [ -s "$TMPROOT/cmd.out" ] || fail "$c" "empty stdout"
    got=$(json_field "$path") || fail "$c" "invalid JSON stdout" "$LAST_OUT"
    if [ "$want" = "__nonnull__" ]; then
        [ "$got" != "null" ] || fail "$c" "field $path is null" "$LAST_OUT"
    else
        [ "$got" = "$want" ] || fail "$c" "field $path expected '$want' got '$got'" "$LAST_OUT"
    fi
    pass "$c"
}

log_mark() {
    LOG_MARK=$(wc -l < "$AWS_LOG" | tr -d '[:space:]')
}

log_new_lines() {
    tail -n +$((LOG_MARK + 1)) "$AWS_LOG"
}

expect_log_new_has() {
    local c=$1 needle=$2
    if log_new_lines | grep -F -- "$needle" >/dev/null 2>&1; then
        pass "$c"
    else
        fail "$c" "new aws argv missing '$needle'" "$(log_new_lines)"
    fi
}

expect_log_new_lacks() {
    local c=$1 needle=$2
    if log_new_lines | grep -F -- "$needle" >/dev/null 2>&1; then
        fail "$c" "new aws argv unexpectedly contains '$needle'" "$(log_new_lines)"
    else
        pass "$c"
    fi
}

expect_log_new_count() {
    local c=$1 needle=$2 want=$3 got
    got=$(log_new_lines | grep -F -c -- "$needle" || true)
    [ "$got" = "$want" ] || fail "$c" "expected $want new aws calls matching '$needle', got $got" "$(log_new_lines)"
    pass "$c"
}

expect_no_new_aws_calls() {
    local c=$1 got
    got=$(log_new_lines | grep -F -c -- '"s3api"' || true)
    [ "$got" = "0" ] || fail "$c" "expected no aws calls, got $got" "$(log_new_lines)"
    pass "$c"
}

sha256_of() {
    local file=$1 out
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum -- "$file")
    else
        out=$(shasum -a 256 -- "$file")
    fi
    out=${out%% *}
    printf '%s\n' "$out"
}

bytes_of() {
    wc -c < "$1" | tr -d '[:space:]'
}

file_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
        stat -c '%a' "$1"
    else
        stat -f '%Lp' "$1"
    fi
}

iso_to_epoch() {
    local iso=$1 out
    if out=$(date -u -d "$iso" +%s 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null); then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

write_cfg() {
    local path=$1 content=$2
    printf '%s' "$content" > "$path"
    chmod 600 "$path"
}

count_dir_entries() {
    find "$1" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d '[:space:]'
}

# --- fixtures ---------------------------------------------------------------

ART_PRIMARY="$TMPROOT/artifact-primary.bin"
ART_OTHER="$TMPROOT/artifact-other.bin"
DIFF_FILE="$TMPROOT/diff.bin"
{
    printf 'pgrust W244 reference S3 Object Lock provider fixture\n'
    printf 'synthetic encrypted-artifact placeholder bytes 0123456789\n'
} > "$ART_PRIMARY"
printf 'pgrust W244 differing content for overwrite-refusal tests\n' > "$ART_OTHER"
printf 'different existing target content\n' > "$DIFF_FILE"
SHA_PRIMARY=$(sha256_of "$ART_PRIMARY")
BYTES_PRIMARY=$(bytes_of "$ART_PRIMARY")
SHA_OTHER=$(sha256_of "$ART_OTHER")
BYTES_OTHER=$(bytes_of "$ART_OTHER")

CFG_MAIN="$TMPROOT/cfg-main.json"
FAKE_JSON_ESCAPED=${FAKE_AWS//\\/\\\\}
write_cfg "$CFG_MAIN" "{\"bucket\":\"pgrust-worm-test\",\"prefix\":\"pgrust-backups\",\"region\":\"us-east-1\",\"endpoint_url\":\"http://127.0.0.1:9000\",\"object_lock_mode\":\"COMPLIANCE\",\"retention_days\":7,\"kms_key_id\":\"alias/pgrust-worm-test\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\",\"storage_class\":\"STANDARD_IA\"}
"

CFG_SIMPLE="$TMPROOT/cfg-simple.kv"
write_cfg "$CFG_SIMPLE" "bucket=pgrust-worm-simple
retention_days=3
aws_cli=$FAKE_AWS
"

CFG_GOV="$TMPROOT/cfg-gov.json"
write_cfg "$CFG_GOV" "{\"bucket\":\"pgrust-worm-gov\",\"prefix\":\"gov\",\"object_lock_mode\":\"GOVERNANCE\",\"retention_days\":2,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}
"

CFG_LIST="$TMPROOT/cfg-list.json"
write_cfg "$CFG_LIST" "{\"bucket\":\"pgrust-worm-list\",\"prefix\":\"list-test\",\"retention_days\":5,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}
"

# --- static/help/usage tests ------------------------------------------------

run_cmd bash -n "$PROVIDER"
expect_ok "provider_bash_n"
run_cmd bash -n "$0"
expect_ok "test_bash_n"

run_cmd "$PROVIDER" --help
expect_ok "help_exit_zero"
expect_stdout_contains "help_mentions_schema" "pgrust-offsite-worm-provider-result-v1"

run_cmd "$PROVIDER"
expect_usage_error "missing_subcommand_usage"

run_cmd "$PROVIDER" bogus
expect_usage_error "unknown_subcommand_usage"

run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "x"
expect_usage_error "put_missing_required_usage"

# --- config validation ------------------------------------------------------

BAD_DIR="$TMPROOT/bad-cfg"
mkdir -p "$BAD_DIR"

run_cmd "$PROVIDER" stat --config "$TMPROOT/missing-config.json" --key "k"
expect_fail "config_missing_file" "not found"

ln -s "$CFG_MAIN" "$BAD_DIR/symlink.json"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/symlink.json" --key "k"
expect_fail "config_symlink_rejected" "symlink"

cp "$CFG_MAIN" "$BAD_DIR/mode644.json"
chmod 644 "$BAD_DIR/mode644.json"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/mode644.json" --key "k"
expect_fail "config_mode_0644_rejected" "0600"

cp "$CFG_MAIN" "$BAD_DIR/mode400.json"
chmod 400 "$BAD_DIR/mode400.json"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/mode400.json" --key "k"
expect_fail "config_mode_0400_rejected" "0600"

write_cfg "$BAD_DIR/unknown.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"aws_cli\":\"$FAKE_JSON_ESCAPED\",\"mystery\":\"x\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/unknown.json" --key "k"
expect_fail "config_unknown_json_field" "unknown config field"

write_cfg "$BAD_DIR/invalid.json" "{this is not json"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/invalid.json" --key "k"
expect_fail "config_invalid_json" "invalid config"

write_cfg "$BAD_DIR/kv-unknown" "bucket=pgrust-worm-test
retention_days=7
aws_cli=$FAKE_AWS
extra=1
"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/kv-unknown" --key "k"
expect_fail "config_unknown_kv_field" "invalid config"

write_cfg "$BAD_DIR/kv-dup" "bucket=pgrust-worm-test
bucket=pgrust-worm-test
retention_days=7
aws_cli=$FAKE_AWS
"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/kv-dup" --key "k"
expect_fail "config_duplicate_kv_field" "invalid config"

write_cfg "$BAD_DIR/no-bucket.json" "{\"retention_days\":7,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/no-bucket.json" --key "k"
expect_fail "config_missing_bucket" "bucket"

write_cfg "$BAD_DIR/no-retention.json" "{\"bucket\":\"pgrust-worm-test\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/no-retention.json" --key "k"
expect_fail "config_missing_retention_days" "retention_days"

write_cfg "$BAD_DIR/bad-bucket.json" "{\"bucket\":\"Bad_Bucket\",\"retention_days\":7,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-bucket.json" --key "k"
expect_fail "config_bad_bucket" "bucket"

write_cfg "$BAD_DIR/zero-retention.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":0,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/zero-retention.json" --key "k"
expect_fail "config_zero_retention" "retention_days"

write_cfg "$BAD_DIR/alpha-retention.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":\"abc\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/alpha-retention.json" --key "k"
expect_fail "config_alpha_retention" "invalid config"

write_cfg "$BAD_DIR/bad-mode.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"object_lock_mode\":\"WORM\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-mode.json" --key "k"
expect_fail "config_bad_mode" "COMPLIANCE or GOVERNANCE"

write_cfg "$BAD_DIR/bad-prefix.json" "{\"bucket\":\"pgrust-worm-test\",\"prefix\":\"../escape\",\"retention_days\":7,\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-prefix.json" --key "k"
expect_fail "config_traversal_prefix" "traversal"

write_cfg "$BAD_DIR/bad-endpoint.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"endpoint_url\":\"ftp://example.invalid\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-endpoint.json" --key "k"
expect_fail "config_bad_endpoint_url" "endpoint_url"

write_cfg "$BAD_DIR/bad-kms.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"kms_key_id\":\"-badkey\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-kms.json" --key "k"
expect_fail "config_bad_kms_key" "kms_key_id"

write_cfg "$BAD_DIR/bad-storage.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"storage_class\":\"standard\",\"aws_cli\":\"$FAKE_JSON_ESCAPED\"}"
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-storage.json" --key "k"
expect_fail "config_bad_storage_class" "storage_class"

write_cfg "$BAD_DIR/bad-aws.json" "{\"bucket\":\"pgrust-worm-test\",\"retention_days\":7,\"aws_cli\":\"$TMPROOT/no-such-aws\"}"
log_mark
run_cmd "$PROVIDER" stat --config "$BAD_DIR/bad-aws.json" --key "k"
expect_fail "config_bad_aws_cli" "aws_cli"
expect_no_new_aws_calls "config_bad_aws_cli_no_aws_invocation"

# --- key validation (before any aws call) ----------------------------------

for bad_key in "../escape" "/absolute/key" "a//b" "a/" "." "a/./b" "has space"; do
    log_mark
    run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "$bad_key"
    expect_fail "key_rejected_$(printf '%s' "$bad_key" | tr './ ' '___')" ""
    expect_no_new_aws_calls "key_rejected_no_aws_$(printf '%s' "$bad_key" | tr './ ' '___')"
done

# --- put validation before aws ----------------------------------------------

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" \
    --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_wrong_sha_rejected" "SHA-256"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$((BYTES_PRIMARY + 1))" --retention-days 7
expect_fail "put_wrong_bytes_rejected" "size"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "not-a-sha" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_malformed_sha_rejected" "SHA-256"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "abc" --retention-days 7
expect_fail "put_malformed_bytes_rejected" "integer"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 0
expect_fail "put_zero_retention_rejected" "retention-days"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7 \
    --object-lock-mode INVALID
expect_fail "put_bad_mode_rejected" "COMPLIANCE or GOVERNANCE"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$TMPROOT/no-such-file" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_missing_local_file_rejected" "not found"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$TMPROOT" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_directory_local_file_rejected" "regular file"

ln -s "$ART_PRIMARY" "$TMPROOT/artifact-symlink.bin"
log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --file "$TMPROOT/artifact-symlink.bin" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_symlink_local_file_rejected" "symlink"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "validation/obj" \
    --config "$CFG_MAIN" --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_fail "put_duplicate_config_usage" ""

log_mark
expect_no_new_aws_calls "validation_failures_no_aws_calls"

# --- put success / write-once / proof --------------------------------------

KEY1="basebackups/20261229T000000Z/basebackup.tar.enc"
FULL_KEY1="pgrust-backups/$KEY1"

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "$KEY1" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_ok "put_main_success"
expect_single_json_line "put_main_single_json_line"
expect_json_field "put_main_schema" "schema" "pgrust-offsite-worm-provider-result-v1"
expect_json_field "put_main_operation" "operation" "put"
expect_json_field "put_main_status_stored" "status" "stored"
expect_json_field "put_main_key_prefixed" "key" "$FULL_KEY1"
expect_json_field "put_main_version" "version_id" "__nonnull__"
expect_json_field "put_main_etag" "etag" "__nonnull__"
expect_json_field "put_main_sha" "sha256" "$SHA_PRIMARY"
expect_json_field "put_main_bytes" "bytes" "$BYTES_PRIMARY"
expect_json_field "put_main_mode" "object_lock_mode" "COMPLIANCE"
expect_json_field "put_main_worm_proven" "worm_proven" "true"
expect_json_field "put_main_provider" "provider" "aws-s3-object-lock"
RETAIN1=$(json_field "retain_until_utc")
VERSION1=$(json_field "version_id")
case "$RETAIN1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;;
    *) fail "put_main_retain_iso" "unexpected retain_until_utc '$RETAIN1'" "$LAST_OUT" ;;
esac
RETAIN1_EPOCH=$(iso_to_epoch "$RETAIN1") ||
    fail "put_main_retain_parse" "cannot parse retain_until_utc '$RETAIN1'"
NOW_EPOCH=$(date +%s)
MIN_RETAIN=$((NOW_EPOCH + 7 * 86400 - 300))
MAX_RETAIN=$((NOW_EPOCH + 7 * 86400 + 300))
if [ "$RETAIN1_EPOCH" -ge "$MIN_RETAIN" ] && [ "$RETAIN1_EPOCH" -le "$MAX_RETAIN" ]; then
    pass "put_main_retain_future_window"
else
    fail "put_main_retain_future_window" "retain $RETAIN1 outside requested 7-day window"
fi

expect_log_new_has "put_log_head_before_put" '"s3api","head-object"'
expect_log_new_has "put_log_operation" '"s3api","put-object"'
expect_log_new_has "put_log_bucket" '"--bucket","pgrust-worm-test"'
expect_log_new_has "put_log_key" '"--key","'"$FULL_KEY1"'"'
expect_log_new_has "put_log_body" '"--body","'"$ART_PRIMARY"'"'
expect_log_new_has "put_log_if_none_match" '"--if-none-match","*"'
expect_log_new_has "put_log_mode" '"--object-lock-mode","COMPLIANCE"'
expect_log_new_has "put_log_retain" '"--object-lock-retain-until-date","'"$RETAIN1"'"'
expect_log_new_has "put_log_checksum_algorithm" '"--checksum-algorithm","SHA256"'
expect_log_new_has "put_log_metadata_sha" "pgrust-sha256=$SHA_PRIMARY"
expect_log_new_has "put_log_metadata_bytes" "pgrust-bytes=$BYTES_PRIMARY"
expect_log_new_has "put_log_metadata_schema" "pgrust-schema=pgrust-offsite-worm-object-v1"
expect_log_new_has "put_log_kms_sse" '"--server-side-encryption","aws:kms"'
expect_log_new_has "put_log_kms_key" '"--ssekms-key-id","alias/pgrust-worm-test"'
expect_log_new_has "put_log_storage_class" '"--storage-class","STANDARD_IA"'
expect_log_new_has "put_log_region" '"--region","us-east-1"'
expect_log_new_has "put_log_endpoint" '"--endpoint-url","http://127.0.0.1:9000"'
expect_log_new_count "put_log_one_put_call" '"s3api","put-object"' "1"
expect_log_new_count "put_log_two_head_calls" '"s3api","head-object"' "2"

# Idempotent rerun with identical bytes/retention returns exists, no put.
log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "$KEY1" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
expect_ok "put_idempotent_success"
expect_single_json_line "put_idempotent_single_json_line"
expect_json_field "put_idempotent_status_exists" "status" "exists"
expect_json_field "put_idempotent_version_same" "version_id" "$VERSION1"
expect_json_field "put_idempotent_retain_same" "retain_until_utc" "$RETAIN1"
expect_json_field "put_idempotent_worm_proven" "worm_proven" "true"
expect_log_new_count "put_idempotent_no_put_call" '"s3api","put-object"' "0"
expect_log_new_count "put_idempotent_one_head_call" '"s3api","head-object"' "1"

# Differing bytes for existing key refused without put/overwrite.
log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "$KEY1" \
    --file "$ART_OTHER" --sha256 "$SHA_OTHER" --bytes "$BYTES_OTHER" --retention-days 7
expect_fail "put_existing_different_bytes_refused" "refusing to overwrite"
expect_log_new_count "put_existing_different_no_put_call" '"s3api","put-object"' "0"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "put_existing_still_original_stat"
expect_json_field "put_existing_still_original_sha" "sha256" "$SHA_PRIMARY"

# Same bytes but longer retention required than existing lock -> refused.
log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "$KEY1" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 30
expect_fail "put_existing_short_retention_refused" "shorter than requested"
expect_log_new_count "put_existing_short_retention_no_put_call" '"s3api","put-object"' "0"

# Same bytes but different lock mode -> refused.
log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "$KEY1" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7 \
    --object-lock-mode GOVERNANCE
expect_fail "put_existing_mode_mismatch_refused" "lock mode differs"
expect_log_new_count "put_existing_mode_mismatch_no_put_call" '"s3api","put-object"' "0"

# --- conditional create / failure modes -------------------------------------

run_named_put() {
    local key=$1
    shift
    run_cmd env "$@" "$PROVIDER" put --config "$CFG_MAIN" --key "$key" \
        --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7
}

log_mark
run_named_put "conflict/precondition" FAKE_AWS_PRECONDITION_FAIL=1
expect_fail "put_precondition_conflict_refused" "conditional put-object failed"
expect_log_new_count "put_precondition_no_ok" '"s3api","put-object"' "1"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "conflict/precondition"
expect_fail "put_precondition_no_object" "not found"

log_mark
run_named_put "conflict/unsupported" FAKE_AWS_UNSUPPORTED_CONDITIONAL=1
expect_fail "put_unsupported_conditional_refused" "not supported"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "conflict/unsupported"
expect_fail "put_unsupported_conditional_no_object" "not found"

log_mark
run_named_put "conflict/no-object-lock" FAKE_AWS_BUCKET_NO_OBJECT_LOCK=1
expect_fail "put_bucket_without_object_lock_refused" "Object Lock is not enabled"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "conflict/no-object-lock"
expect_fail "put_bucket_without_object_lock_no_object" "not found"

log_mark
run_named_put "conflict/baddigest" FAKE_AWS_BAD_DIGEST=1
expect_fail "put_bad_digest_refused" "BadDigest"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "conflict/baddigest"
expect_fail "put_bad_digest_no_object" "not found"

log_mark
run_named_put "conflict/generic" FAKE_AWS_FAIL_PUT=1
expect_fail "put_generic_failure_refused" "injected put failure"

log_mark
run_named_put "verify/nolock" FAKE_AWS_NO_LOCK_ON_PUT=1
expect_fail "put_missing_lock_proof_refused" "worm_proven=false"
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "verify/nolock"
expect_ok "put_missing_lock_object_exists_unlocked_stat"
expect_json_field "stat_unlocked_mode_none" "object_lock_mode" "none"
expect_json_field "stat_unlocked_retain_null" "retain_until_utc" "null"
expect_json_field "stat_unlocked_worm_false" "worm_proven" "false"

log_mark
run_named_put "verify/short-retention" FAKE_AWS_SHORT_RETENTION_ON_PUT=1
expect_fail "put_short_retention_proof_refused" "shorter than requested"

log_mark
run_named_put "verify/expired-retention" FAKE_AWS_EXPIRED_RETENTION_ON_PUT=1
expect_fail "put_expired_retention_proof_refused" "not in the future"

log_mark
run_named_put "verify/wrong-metadata" FAKE_AWS_WRONG_METADATA_ON_PUT=1
expect_fail "put_wrong_metadata_proof_refused" "pgrust-sha256"

log_mark
run_named_put "verify/no-version" FAKE_AWS_HEAD_NO_VERSION=1
expect_fail "put_missing_version_proof_refused" "VersionId"

log_mark
run_named_put "verify/head-no-lock" FAKE_AWS_HEAD_NO_LOCK=1
expect_fail "put_head_missing_lock_proof_refused" "ObjectLockMode"

log_mark
run_named_put "verify/head-error" FAKE_AWS_HEAD_ERROR=1
expect_fail "put_head_error_not_treated_as_absent" "AccessDenied"
expect_log_new_count "put_head_error_no_put_call" '"s3api","put-object"' "0"

# --- GOVERNANCE and config variants ----------------------------------------

log_mark
run_cmd "$PROVIDER" put --config "$CFG_GOV" --key "governance/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 2
expect_ok "put_governance_config_success"
expect_json_field "put_governance_key" "key" "gov/governance/obj"
expect_json_field "put_governance_mode" "object_lock_mode" "GOVERNANCE"
expect_json_field "put_governance_worm_proven" "worm_proven" "true"
expect_log_new_has "put_governance_log_mode" '"--object-lock-mode","GOVERNANCE"'

log_mark
run_cmd "$PROVIDER" put --config "$CFG_MAIN" --key "override/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 7 \
    --object-lock-mode GOVERNANCE
expect_ok "put_cli_mode_override_success"
expect_json_field "put_cli_mode_override_value" "object_lock_mode" "GOVERNANCE"
expect_log_new_has "put_cli_mode_override_log" '"--object-lock-mode","GOVERNANCE"'

log_mark
run_cmd "$PROVIDER" put --config "$CFG_SIMPLE" --key "simple/obj" \
    --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 3
expect_ok "put_key_value_config_success"
expect_json_field "put_key_value_config_key" "key" "simple/obj"
expect_json_field "put_key_value_config_mode_default" "object_lock_mode" "COMPLIANCE"
expect_log_new_has "put_key_value_config_head_call" '"s3api","head-object"'
expect_log_new_lacks "put_key_value_config_no_region" '"--region"'
expect_log_new_lacks "put_key_value_config_no_endpoint" '"--endpoint-url"'

# --- stat -------------------------------------------------------------------

log_mark
run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "stat_main_success"
expect_single_json_line "stat_main_single_json_line"
expect_json_field "stat_main_schema" "schema" "pgrust-offsite-worm-provider-result-v1"
expect_json_field "stat_main_operation" "operation" "stat"
expect_json_field "stat_main_status_present" "status" "present"
expect_json_field "stat_main_key" "key" "$FULL_KEY1"
expect_json_field "stat_main_version" "version_id" "$VERSION1"
expect_json_field "stat_main_etag" "etag" "__nonnull__"
expect_json_field "stat_main_sha" "sha256" "$SHA_PRIMARY"
expect_json_field "stat_main_bytes" "bytes" "$BYTES_PRIMARY"
expect_json_field "stat_main_mode" "object_lock_mode" "COMPLIANCE"
expect_json_field "stat_main_retain" "retain_until_utc" "$RETAIN1"
expect_json_field "stat_main_worm_proven" "worm_proven" "true"
expect_json_field "stat_main_provider" "provider" "aws-s3-object-lock"
expect_log_new_count "stat_main_one_head_call" '"s3api","head-object"' "1"

run_cmd "$PROVIDER" stat --config "$CFG_MAIN" --key "missing/object"
expect_fail "stat_missing_object" "not found"

run_cmd env FAKE_AWS_HEAD_EXPIRED=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "stat_expired_retention_present"
expect_json_field "stat_expired_retention_worm_false" "worm_proven" "false"
expect_json_field "stat_expired_retention_date" "retain_until_utc" "2020-01-01T00:00:00Z"
expect_json_field "stat_expired_retention_mode" "object_lock_mode" "COMPLIANCE"

run_cmd env FAKE_AWS_HEAD_NO_META=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "stat_missing_metadata_present"
expect_json_field "stat_missing_metadata_worm_false" "worm_proven" "false"
expect_json_field "stat_missing_metadata_sha_null" "sha256" "null"
expect_json_field "stat_missing_metadata_bytes" "bytes" "$BYTES_PRIMARY"

run_cmd env FAKE_AWS_HEAD_NO_VERSION=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "stat_missing_version_present"
expect_json_field "stat_missing_version_worm_false" "worm_proven" "false"
expect_json_field "stat_missing_version_null" "version_id" "null"

run_cmd env FAKE_AWS_HEAD_NO_LOCK=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_ok "stat_missing_lock_present"
expect_json_field "stat_missing_lock_worm_false" "worm_proven" "false"
expect_json_field "stat_missing_lock_mode_none" "object_lock_mode" "none"
expect_json_field "stat_missing_lock_retain_null" "retain_until_utc" "null"

run_cmd env FAKE_AWS_HEAD_ERROR=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_fail "stat_head_error_fails" "AccessDenied"

run_cmd env FAKE_AWS_HEAD_BAD_JSON=1 "$PROVIDER" stat --config "$CFG_MAIN" --key "$KEY1"
expect_fail "stat_malformed_response_fails" "invalid head-object response"

# --- get --------------------------------------------------------------------

GET_DIR="$TMPROOT/get-out"
mkdir -p "$GET_DIR" "$TMPROOT/get-out2" "$TMPROOT/get-mismatch" "$TMPROOT/get-diff" \
    "$TMPROOT/get-symlink" "$TMPROOT/get-corrupt" "$TMPROOT/get-missing" \
    "$TMPROOT/get-error" "$TMPROOT/get-version" "$TMPROOT/get-unlocked"
GET_OUT="$GET_DIR/got.bin"

log_mark
run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$GET_OUT" \
    --expected-sha256 "$SHA_PRIMARY" --expected-bytes "$BYTES_PRIMARY"
expect_ok "get_main_success"
expect_single_json_line "get_main_single_json_line"
expect_json_field "get_main_schema" "schema" "pgrust-offsite-worm-provider-result-v1"
expect_json_field "get_main_operation" "operation" "get"
expect_json_field "get_main_status_downloaded" "status" "downloaded"
expect_json_field "get_main_key" "key" "$FULL_KEY1"
expect_json_field "get_main_version" "version_id" "$VERSION1"
expect_json_field "get_main_etag" "etag" "__nonnull__"
expect_json_field "get_main_sha" "sha256" "$SHA_PRIMARY"
expect_json_field "get_main_bytes" "bytes" "$BYTES_PRIMARY"
expect_json_field "get_main_mode" "object_lock_mode" "COMPLIANCE"
expect_json_field "get_main_retain" "retain_until_utc" "$RETAIN1"
expect_json_field "get_main_worm_proven" "worm_proven" "true"
expect_json_field "get_main_provider" "provider" "aws-s3-object-lock"
cmp -s "$ART_PRIMARY" "$GET_OUT" || fail "get_main_content_matches" "downloaded content differs"
pass "get_main_content_matches"
[ "$(file_mode "$GET_OUT")" = "600" ] || fail "get_main_mode_0600" "output mode is $(file_mode "$GET_OUT")"
pass "get_main_mode_0600"
[ "$(count_dir_entries "$GET_DIR")" = "1" ] || fail "get_main_no_temp_leftovers" "unexpected files: $(ls -A "$GET_DIR")"
pass "get_main_no_temp_leftovers"
expect_log_new_has "get_log_uses_version_id" '"--version-id","'"$VERSION1"'"'
expect_log_new_has "get_log_operation" '"s3api","get-object"'
expect_log_new_lacks "get_log_no_secret_arg" "AWS_SECRET_ACCESS_KEY"

log_mark
run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$GET_OUT" \
    --expected-sha256 "$SHA_PRIMARY" --expected-bytes "$BYTES_PRIMARY"
expect_ok "get_identical_existing_success"
expect_json_field "get_identical_existing_status" "status" "exists"
expect_json_field "get_identical_existing_version" "version_id" "$VERSION1"
cmp -s "$ART_PRIMARY" "$GET_OUT" || fail "get_identical_existing_content" "content changed"
pass "get_identical_existing_content"
[ "$(count_dir_entries "$GET_DIR")" = "1" ] || fail "get_identical_existing_no_temp" "unexpected files"
pass "get_identical_existing_no_temp"

GET_OUT2="$TMPROOT/get-out2/plain.bin"
run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$GET_OUT2"
expect_ok "get_without_expected_success"
expect_json_field "get_without_expected_sha" "sha256" "$SHA_PRIMARY"
cmp -s "$ART_PRIMARY" "$GET_OUT2" || fail "get_without_expected_content" "content differs"
pass "get_without_expected_content"

GET_DIFF="$TMPROOT/get-diff/existing.bin"
cp "$DIFF_FILE" "$GET_DIFF"
run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$GET_DIFF"
expect_fail "get_differing_target_refused" "refusing to overwrite"
cmp -s "$DIFF_FILE" "$GET_DIFF" || fail "get_differing_target_unchanged" "existing target was modified"
pass "get_differing_target_unchanged"
[ "$(count_dir_entries "$TMPROOT/get-diff")" = "1" ] || fail "get_differing_no_temp" "unexpected files"
pass "get_differing_no_temp"

SYMLINK_TARGET="$TMPROOT/get-symlink/target.bin"
SYMLINK_PATH="$TMPROOT/get-symlink/link.bin"
printf 'do-not-touch-symlink-target\n' > "$SYMLINK_TARGET"
ln -s "$SYMLINK_TARGET" "$SYMLINK_PATH"
run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$SYMLINK_PATH"
expect_fail "get_symlink_target_refused" "symlink"
[ -L "$SYMLINK_PATH" ] || fail "get_symlink_target_preserved" "symlink was replaced"
pass "get_symlink_target_preserved"
[ "$(cat "$SYMLINK_TARGET")" = "do-not-touch-symlink-target" ] ||
    fail "get_symlink_target_content_preserved" "symlink target modified"
pass "get_symlink_target_content_preserved"
[ "$(count_dir_entries "$TMPROOT/get-symlink")" = "2" ] || fail "get_symlink_no_temp" "unexpected files"
pass "get_symlink_no_temp"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$TMPROOT/no-such-dir/out.bin"
expect_fail "get_missing_parent_rejected" "parent"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" --output "$GET_DIR"
expect_fail "get_directory_target_rejected" "not a regular file"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" \
    --output "$TMPROOT/get-mismatch/out.bin" --expected-sha256 "0000000000000000000000000000000000000000000000000000000000000000"
expect_fail "get_expected_sha_mismatch_refused" "expected-sha256"
[ ! -e "$TMPROOT/get-mismatch/out.bin" ] || fail "get_expected_sha_no_output" "output was published"
pass "get_expected_sha_no_output"
[ "$(count_dir_entries "$TMPROOT/get-mismatch")" = "0" ] || fail "get_expected_sha_no_temp" "temp leftover"
pass "get_expected_sha_no_temp"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" \
    --output "$TMPROOT/get-mismatch/out2.bin" --expected-bytes "$((BYTES_PRIMARY + 1))"
expect_fail "get_expected_bytes_mismatch_refused" "expected-bytes"
[ ! -e "$TMPROOT/get-mismatch/out2.bin" ] || fail "get_expected_bytes_no_output" "output was published"
pass "get_expected_bytes_no_output"
[ "$(count_dir_entries "$TMPROOT/get-mismatch")" = "0" ] || fail "get_expected_bytes_no_temp" "temp leftover"
pass "get_expected_bytes_no_temp"

run_cmd env FAKE_AWS_GET_CORRUPT=1 "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" \
    --output "$TMPROOT/get-corrupt/out.bin" --expected-sha256 "$SHA_PRIMARY"
expect_fail "get_corrupted_download_refused" "SHA-256"
[ ! -e "$TMPROOT/get-corrupt/out.bin" ] || fail "get_corrupt_no_output" "output was published"
pass "get_corrupt_no_output"
[ "$(count_dir_entries "$TMPROOT/get-corrupt")" = "0" ] || fail "get_corrupt_no_temp" "temp leftover"
pass "get_corrupt_no_temp"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "missing/object" --output "$TMPROOT/get-missing/out.bin"
expect_fail "get_missing_object" "not found"
[ "$(count_dir_entries "$TMPROOT/get-missing")" = "0" ] || fail "get_missing_no_output" "unexpected files"
pass "get_missing_no_output"

run_cmd env FAKE_AWS_GET_ERROR=1 "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" \
    --output "$TMPROOT/get-error/out.bin"
expect_fail "get_aws_error_fails" "AccessDenied"
[ "$(count_dir_entries "$TMPROOT/get-error")" = "0" ] || fail "get_error_no_temp" "temp leftover"
pass "get_error_no_temp"

run_cmd env FAKE_AWS_VERSION_MISMATCH=1 "$PROVIDER" get --config "$CFG_MAIN" --key "$KEY1" \
    --output "$TMPROOT/get-version/out.bin"
expect_fail "get_version_mismatch_fails" "VersionId"
[ "$(count_dir_entries "$TMPROOT/get-version")" = "0" ] || fail "get_version_no_temp" "temp leftover"
pass "get_version_no_temp"

run_cmd "$PROVIDER" get --config "$CFG_MAIN" --key "verify/nolock" \
    --output "$TMPROOT/get-unlocked/out.bin" --expected-sha256 "$SHA_PRIMARY" --expected-bytes "$BYTES_PRIMARY"
expect_ok "get_unlocked_object_still_downloads"
expect_json_field "get_unlocked_worm_false" "worm_proven" "false"
expect_json_field "get_unlocked_mode_none" "object_lock_mode" "none"
expect_json_field "get_unlocked_retain_null" "retain_until_utc" "null"
cmp -s "$ART_PRIMARY" "$TMPROOT/get-unlocked/out.bin" || fail "get_unlocked_content" "content differs"
pass "get_unlocked_content"

# --- list -------------------------------------------------------------------

LIST_KEYS="a/one b/two c/three"
LIST_IDX=0
for list_key in $LIST_KEYS; do
    run_cmd "$PROVIDER" put --config "$CFG_LIST" --key "$list_key" \
        --file "$ART_PRIMARY" --sha256 "$SHA_PRIMARY" --bytes "$BYTES_PRIMARY" --retention-days 5
    expect_ok "list_fixture_put_$LIST_IDX"
    LIST_IDX=$((LIST_IDX + 1))
done

log_mark
run_cmd "$PROVIDER" list --config "$CFG_LIST"
expect_ok "list_all_success"
expect_single_json_line "list_all_single_json_line"
expect_json_field "list_all_schema" "schema" "pgrust-offsite-worm-provider-result-v1"
expect_json_field "list_all_operation" "operation" "list"
expect_json_field "list_all_provider" "provider" "aws-s3-object-lock"
expect_json_field "list_all_count" "objects" "3"
expect_json_field "list_all_key0" "objects.0.key" "list-test/a/one"
expect_json_field "list_all_key1" "objects.1.key" "list-test/b/two"
expect_json_field "list_all_key2" "objects.2.key" "list-test/c/three"
expect_json_field "list_all_bytes" "objects.0.bytes" "$BYTES_PRIMARY"
expect_json_field "list_all_etag_nonnull" "objects.0.etag" "__nonnull__"
LIST_LM=$(json_field "objects.0.last_modified_utc")
case "$LIST_LM" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;;
    *) fail "list_all_last_modified_format" "unexpected last_modified_utc '$LIST_LM'" "$LAST_OUT" ;;
esac
LIST_LM_EPOCH=$(iso_to_epoch "$LIST_LM") || fail "list_all_last_modified_parse" "cannot parse '$LIST_LM'"
if [ "$LIST_LM_EPOCH" -le "$(date +%s)" ] && [ "$LIST_LM_EPOCH" -ge $(( $(date +%s) - 600 )) ]; then
    pass "list_all_last_modified_format"
else
    fail "list_all_last_modified_format" "last_modified_utc '$LIST_LM' not recent"
fi
expect_json_field "list_all_sha_null" "objects.0.sha256" "null"
expect_json_field "list_all_version_null" "objects.0.version_id" "null"
expect_json_field "list_all_lock_null" "objects.0.object_lock_mode" "null"
expect_json_field "list_all_retain_null" "objects.0.retain_until_utc" "null"
expect_json_field "list_all_worm_false" "objects.0.worm_proven" "false"
expect_log_new_has "list_all_prefix_arg" '"--prefix","list-test/"'
expect_log_new_has "list_all_bucket_arg" '"--bucket","pgrust-worm-list"'

log_mark
run_cmd "$PROVIDER" list --config "$CFG_LIST" --prefix "b/"
expect_ok "list_subprefix_success"
expect_json_field "list_subprefix_count" "objects" "1"
expect_json_field "list_subprefix_key" "objects.0.key" "list-test/b/two"
expect_log_new_has "list_subprefix_log_prefix" '"--prefix","list-test/b/"'

log_mark
run_cmd env FAKE_AWS_LIST_PAGE_SIZE=1 "$PROVIDER" list --config "$CFG_LIST"
expect_ok "list_pagination_success"
expect_json_field "list_pagination_count" "objects" "3"
expect_json_field "list_pagination_key0" "objects.0.key" "list-test/a/one"
expect_json_field "list_pagination_key1" "objects.1.key" "list-test/b/two"
expect_json_field "list_pagination_key2" "objects.2.key" "list-test/c/three"
expect_log_new_count "list_pagination_three_pages" '"s3api","list-objects-v2"' "3"
expect_log_new_has "list_pagination_second_token" '"--continuation-token","tok-1"'
expect_log_new_has "list_pagination_third_token" '"--continuation-token","tok-2"'

log_mark
run_cmd env FAKE_AWS_LIST_LOOP=1 "$PROVIDER" list --config "$CFG_LIST"
expect_fail "list_pagination_loop_refused" "repeated continuation token"

log_mark
run_cmd env FAKE_AWS_LIST_MISSING_TOKEN=1 "$PROVIDER" list --config "$CFG_LIST"
expect_fail "list_truncated_missing_token_refused" "missing NextContinuationToken"

run_cmd env FAKE_AWS_LIST_BAD_JSON=1 "$PROVIDER" list --config "$CFG_LIST"
expect_fail "list_malformed_response_refused" "invalid list-objects-v2 response"

run_cmd env FAKE_AWS_LIST_ERROR=1 "$PROVIDER" list --config "$CFG_LIST"
expect_fail "list_aws_error_refused" "AccessDenied"

log_mark
run_cmd "$PROVIDER" list --config "$CFG_LIST" --prefix "../bad"
expect_fail "list_bad_prefix_refused" "traversal"
expect_no_new_aws_calls "list_bad_prefix_no_aws_calls"

run_cmd "$PROVIDER" list --config "$CFG_LIST" --prefix "nothing/"
expect_ok "list_empty_prefix_success"
expect_json_field "list_empty_count" "objects" "0"

# --- secret canary / cleanup sweep -----------------------------------------

if grep -R -F -- "$CANARY_SECRET" "$TMPROOT" >/dev/null 2>&1; then
    fail "secret_canary_access_key_not_leaked" "found secret canary in outputs/logs"
fi
pass "secret_canary_access_key_not_leaked"
if grep -R -F -- "$CANARY_TOKEN" "$TMPROOT" >/dev/null 2>&1; then
    fail "secret_canary_session_token_not_leaked" "found token canary in outputs/logs"
fi
pass "secret_canary_session_token_not_leaked"
if grep -R -F -- "$CANARY_KEY_ID" "$TMPROOT" >/dev/null 2>&1; then
    fail "secret_canary_access_key_id_not_leaked" "found key-id canary in outputs/logs"
fi
pass "secret_canary_access_key_id_not_leaked"

printf '%s: %d passed, 0 failed\n' "$SCRIPT_NAME" "$PASS_COUNT"
