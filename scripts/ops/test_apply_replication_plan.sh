#!/usr/bin/env bash
# Offline tests for scripts/ops/apply_replication_plan.sh. Uses a stub psql
# binary with controlled preflight query results and a recorded invocation log;
# no server, network, or PostgreSQL install is required. Compatible with
# macOS bash 3.2 and Linux bash.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
APPLY="$SCRIPT_DIR/apply_replication_plan.sh"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: $SCRIPT_NAME"
    echo "Run offline apply_replication_plan.sh tests (stub psql, temp dirs only)."
    exit 0
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-apply-replplan-test.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PASS_COUNT=0
FAIL_COUNT=0

pass_case() {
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

assert_no_path() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            fail "$case_name" "unexpected path was created: $p"
        fi
    done
}

assert_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected output to contain '$needle'; got: $hay" ;;
    esac
}

assert_not_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) fail "$case_name" "output leaked/contained '$needle': $hay" ;;
        *) ;;
    esac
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

# --- Stub psql --------------------------------------------------------------

STUB_DIR="$TMPROOT/stubbin"
mkdir -p "$STUB_DIR"
PSQL_STUB="$STUB_DIR/psql"
cat > "$PSQL_STUB" <<'EOF'
#!/usr/bin/env bash
set -u
db=""
args="$*"
while [ "$#" -gt 0 ]; do
    case "${1:-}" in
        -d) shift; db=${1:-} ;;
        --dbname=*) db=${1#*=} ;;
    esac
    shift
done
sql=$(cat)
if [ -n "${STUB_LOG:-}" ]; then
    {
        printf 'INVOCATION db=%s args=%s\n' "$db" "$args"
        printf 'SQL %s\n' "$(printf '%s' "$sql" | tr '\n' ' ')"
    } >> "$STUB_LOG"
fi
if [ "${STUB_CONNECT_FAIL:-0}" = "1" ] && [ "$sql" = "SELECT 1" ]; then
    echo "psql: error: could not connect to server: Connection refused" >&2
    exit 1
fi
case "$sql" in
    "SELECT 1")
        printf '1\n'
        exit 0
        ;;
    *"FROM pg_replication_slots ORDER BY slot_name"*)
        if [ -n "${STUB_SLOTS_FILE:-}" ] && [ -f "$STUB_SLOTS_FILE" ]; then
            cat "$STUB_SLOTS_FILE"
        fi
        exit 0
        ;;
    "SELECT 1 FROM pg_database WHERE datname = '"*"'"*)
        dbn=${sql#*"datname = '"}
        dbn=${dbn%%\'*}
        case " ${STUB_DATABASES:-postgres appdb} " in
            *" $dbn "*) printf '1\n' ;;
        esac
        exit 0
        ;;
    "SELECT 1 FROM pg_roles WHERE rolname = '"*"'"*)
        role=${sql#*"rolname = '"}
        role=${role%%\'*}
        case " ${STUB_ROLES:-postgres app_owner} " in
            *" $role "*) printf '1\n' ;;
        esac
        exit 0
        ;;
    *"FROM pg_subscription s WHERE"*)
        sub=${sql#*"s.subname = '"}
        sub=${sub%%\'*}
        f="${STUB_STATE_DIR:-}/subs/${db}.${sub}"
        if [ -n "${STUB_STATE_DIR:-}" ] && [ -f "$f" ]; then
            cat "$f"
        fi
        exit 0
        ;;
    *pg_create_physical_replication_slot*|*pg_create_logical_replication_slot*)
        if [ "${STUB_FAIL_CREATE_SLOT:-0}" = "1" ]; then
            echo "ERROR: simulated slot creation failure" >&2
            exit 1
        fi
        printf 'slot_created\n'
        exit 0
        ;;
    "CREATE SUBSCRIPTION "*)
        if [ "${STUB_ECHO_SQL_ERROR:-0}" = "1" ]; then
            echo "ERROR: simulated CREATE SUBSCRIPTION failure: $sql" >&2
            exit 1
        fi
        if [ "${STUB_LEAK_PASSWORD_ERROR:-0}" = "1" ]; then
            echo "ERROR: fake connection failure password=TOPSECRET_W202" >&2
            exit 1
        fi
        if [ "${STUB_FAIL_CREATE_SUB:-0}" = "1" ]; then
            echo "ERROR: simulated subscription creation failure" >&2
            exit 1
        fi
        printf 'CREATE SUBSCRIPTION\n'
        exit 0
        ;;
    "ALTER SUBSCRIPTION "*)
        if [ "${STUB_FAIL_ALTER_SUB:-0}" = "1" ]; then
            echo "ERROR: simulated ALTER SUBSCRIPTION failure" >&2
            exit 1
        fi
        printf 'ALTER SUBSCRIPTION\n'
        exit 0
        ;;
esac
echo "stub psql: unexpected SQL: $sql" >&2
exit 1
EOF
chmod +x "$PSQL_STUB"

# --- Fixtures ---------------------------------------------------------------

SECRET="TOPSECRET_W202"
PLAN_HEADER='format=pgrust-migration-replication-plan-v1
script=logical_upgrade.sh
generated_at_utc=2026-12-28T00:00:00Z
source_server_version=18.7
source_server_version_num=180007
slot_mode=manifest
subscription_mode=manifest
slots_source_present=yes
slots_source_count=2
subscriptions_source_present=yes
subscriptions_source_count=1
# comments are allowed after the format line'

SLOT_PHYS='slot=name=w202_phys_slot;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
SLOT_LOG='slot=name=w202_log_slot;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=0/16B3748;confirmed_flush_lsn=0/16B3748;migrated=false;manual_recreate=required'
SUB_OK='subscription=database=appdb;name=w202_sub;owner=app_owner;enabled=true;active=false;slotname=w202_sub_slot;publications=w202_pub;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'

write_plan() {
    local path=$1
    shift
    {
        printf '%s\n' "$PLAN_HEADER"
        printf '%s\n' "$@"
    } > "$path"
    chmod 600 "$path"
}

write_plan_counts() {
    local path=$1 nslots=$2 nsubs=$3
    shift 3
    local sm=manifest smn=manifest sp=yes snp=yes header
    if [ "$nslots" -eq 0 ]; then
        sm=refuse
        sp=no
    fi
    if [ "$nsubs" -eq 0 ]; then
        smn=refuse
        snp=no
    fi
    header=$(printf '%s\n' "$PLAN_HEADER" | sed \
        -e "s/^slot_mode=.*/slot_mode=$sm/" \
        -e "s/^subscription_mode=.*/subscription_mode=$smn/" \
        -e "s/^slots_source_present=.*/slots_source_present=$sp/" \
        -e "s/^slots_source_count=.*/slots_source_count=$nslots/" \
        -e "s/^subscriptions_source_present=.*/subscriptions_source_present=$snp/" \
        -e "s/^subscriptions_source_count=.*/subscriptions_source_count=$nsubs/")
    {
        printf '%s\n' "$header"
        printf '%s\n' "$@"
    } > "$path"
    chmod 600 "$path"
}

PLAN_OK="$TMPROOT/plan-ok.txt"
write_plan "$PLAN_OK" "$SLOT_PHYS" "$SLOT_LOG" "$SUB_OK"

CONN_OK="$TMPROOT/conninfo-ok.txt"
printf '# conninfo fixture (test-only password)\nsubscription=appdb.w202_sub\thost=127.0.0.1 port=55461 user=postgres dbname=appdb password=%s\n' "$SECRET" > "$CONN_OK"
chmod 600 "$CONN_OK"

new_case() {
    CASE_NAME=$1
    CASE_DIR="$TMPROOT/cases/$CASE_NAME"
    mkdir -p "$CASE_DIR/state/subs"
    STUB_LOG="$CASE_DIR/psql.log"
    STUB_STATE_DIR="$CASE_DIR/state"
    unset STUB_DATABASES STUB_ROLES STUB_SLOTS_FILE STUB_CONNECT_FAIL STUB_FAIL_CREATE_SLOT \
        STUB_FAIL_CREATE_SUB STUB_FAIL_ALTER_SUB STUB_ECHO_SQL_ERROR STUB_LEAK_PASSWORD_ERROR || true
    export STUB_LOG STUB_STATE_DIR
}

run_cmd() {
    RC=0
    OUT=$("$@" 2>&1) || RC=$?
}

check_ok() {
    local c=$1
    shift
    run_cmd "$@"
    [ "$RC" -eq 0 ] || fail "$c" "expected exit 0, got $RC; output: $OUT"
    pass_case "$c"
}

check_fail_substr() {
    local c=$1 want=$2
    shift 2
    run_cmd "$@"
    [ "$RC" -eq 1 ] || fail "$c" "expected exit 1, got $RC; output: $OUT"
    assert_contains "$c" "$OUT" "$want"
    assert_not_contains "$c" "$OUT" "$SECRET"
    pass_case "$c"
}

check_usage_substr() {
    local c=$1 want=$2
    shift 2
    run_cmd "$@"
    [ "$RC" -eq 2 ] || fail "$c" "expected exit 2, got $RC; output: $OUT"
    assert_contains "$c" "$OUT" "$want"
    pass_case "$c"
}

log_has() {
    local c=$1 needle=$2
    if [ -f "$STUB_LOG" ] && grep -Fq -- "$needle" "$STUB_LOG"; then
        return 0
    fi
    fail "$c" "expected psql log to contain '$needle'"
}

log_lacks() {
    local c=$1 needle=$2
    if [ -f "$STUB_LOG" ] && grep -Fq -- "$needle" "$STUB_LOG"; then
        fail "$c" "expected psql log NOT to contain '$needle'"
    fi
}

# --- Usage / help -----------------------------------------------------------

new_case help
check_ok help "$APPLY" --help
assert_contains help "$OUT" "--conninfo-file"
assert_contains help "$OUT" "--dry-run"
assert_contains help "$OUT" "--check"
assert_contains help "$OUT" "--report-json"
pass_case help-options

check_usage_substr usage-no-args "--plan FILE is required" "$APPLY"
check_usage_substr usage-unknown-option "unknown option" "$APPLY" --bogus
check_usage_substr usage-plan-missing-value "requires a non-empty value" "$APPLY" --plan
check_usage_substr usage-duplicate-plan "duplicate --plan" "$APPLY" --plan "$PLAN_OK" --plan "$PLAN_OK"
check_usage_substr usage-password-option "passwords are never accepted" "$APPLY" --plan "$PLAN_OK" --target-password x
check_usage_substr usage-port-invalid "--target-port must be an integer" "$APPLY" --plan "$PLAN_OK" --target-port 99999
check_usage_substr usage-target-user-invalid "invalid --target-user" "$APPLY" --plan "$PLAN_OK" --target-user "bad-user"
check_usage_substr usage-host-socket-conflict "mutually exclusive" "$APPLY" --plan "$PLAN_OK" --target-host 127.0.0.1 --target-socket /tmp
check_usage_substr usage-check-dry-conflict "mutually exclusive" "$APPLY" --plan "$PLAN_OK" --check --dry-run
check_usage_substr usage-both-psql "--pg-bin or --target-psql" "$APPLY" --plan "$PLAN_OK" --pg-bin /tmp --target-psql "$PSQL_STUB"
check_usage_substr usage-report-with-check "not supported with --check or --dry-run" "$APPLY" --plan "$PLAN_OK" --check --report-json "$TMPROOT/cases/x.json"
check_usage_substr usage-report-with-dryrun "not supported with --check or --dry-run" "$APPLY" --plan "$PLAN_OK" --dry-run --report-json "$TMPROOT/cases/y.json"
check_usage_substr usage-duplicate-target-host "duplicate --target-host" "$APPLY" --plan "$PLAN_OK" --target-host a --target-host b

# --- Plan file security -----------------------------------------------------

new_case plan-missing
check_fail_substr plan-missing-file "does not exist" "$APPLY" --plan "$CASE_DIR/nope.txt" --check

new_case plan-symlink
printf 'sentinel\n' > "$CASE_DIR/real.txt"
chmod 600 "$CASE_DIR/real.txt"
ln -s "$CASE_DIR/real.txt" "$CASE_DIR/plan.link"
check_fail_substr plan-symlink-refused "refusing symlink --plan path" "$APPLY" --plan "$CASE_DIR/plan.link" --check

new_case plan-insecure-mode
cp "$PLAN_OK" "$CASE_DIR/plan.txt"
chmod 644 "$CASE_DIR/plan.txt"
check_fail_substr plan-mode-0644-refused "refusing insecure permissions 644 on --plan" "$APPLY" --plan "$CASE_DIR/plan.txt" --check
chmod 640 "$CASE_DIR/plan.txt"
check_fail_substr plan-mode-0640-refused "refusing insecure permissions 640 on --plan" "$APPLY" --plan "$CASE_DIR/plan.txt" --check
chmod 400 "$CASE_DIR/plan.txt"
check_ok plan-mode-0400-accepted "$APPLY" --plan "$CASE_DIR/plan.txt" --conninfo-file "$CONN_OK" --check
assert_contains plan-mode-0400-accepted "$OUT" "CHECK_OK"

new_case plan-dir
mkdir -p "$CASE_DIR/plandir"
chmod 600 "$CASE_DIR/plandir"
check_fail_substr plan-not-regular "is not a regular file" "$APPLY" --plan "$CASE_DIR/plandir" --check

# --- Check / dry-run --------------------------------------------------------

new_case check
check_ok check-ok "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --check --target-psql "$PSQL_STUB"
assert_contains check-ok "$OUT" "CHECK_OK"
assert_contains check-ok "$OUT" "slots=2 subscriptions=1"
assert_no_path check-ok "$STUB_LOG"
check_fail_substr check-missing-conninfo "was not provided" "$APPLY" --plan "$PLAN_OK" --check

new_case dryrun
check_ok dry-run-ok "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --dry-run --target-psql "$PSQL_STUB"
assert_contains dry-run-ok "$OUT" "DRY_RUN slot"
assert_contains dry-run-ok "$OUT" "DRY_RUN subscription"
assert_contains dry-run-ok "$OUT" "SELECT pg_create_physical_replication_slot('w202_phys_slot');"
assert_contains dry-run-ok "$OUT" "SELECT pg_create_logical_replication_slot('w202_log_slot', 'test_decoding');"
assert_contains dry-run-ok "$OUT" "CONNECTION 'REDACTED'"
assert_contains dry-run-ok "$OUT" "create_slot = true"
assert_contains dry-run-ok "$OUT" "streaming = parallel"
assert_not_contains dry-run-ok "$OUT" "$SECRET"
assert_no_path dry-run-ok "$STUB_LOG" "$CASE_DIR/report.json"

# --- Conninfo file security / parsing ---------------------------------------

new_case conninfo
cp "$CONN_OK" "$CASE_DIR/conn.txt"
chmod 644 "$CASE_DIR/conn.txt"
check_fail_substr conninfo-mode-refused "refusing insecure permissions 644 on --conninfo-file" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/conn.txt" --check
ln -s "$CASE_DIR/conn.txt" "$CASE_DIR/conn.link"
check_fail_substr conninfo-symlink-refused "refusing symlink --conninfo-file path" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/conn.link" --check
check_fail_substr conninfo-missing-file "does not exist" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/nope.txt" --check

new_case conninfo-parse
printf 'subscription=appdb.w202_sub host=127.0.0.1\n' > "$CASE_DIR/no-tab.txt"
chmod 600 "$CASE_DIR/no-tab.txt"
check_fail_substr conninfo-no-tab "malformed line" "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/no-tab.txt" --check
printf 'badkey=appdb.w202_sub\thost=127.0.0.1\n' > "$CASE_DIR/bad-key.txt"
chmod 600 "$CASE_DIR/bad-key.txt"
check_fail_substr conninfo-bad-key "malformed key" "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/bad-key.txt" --check
printf 'subscription=appdb_w202_sub\thost=127.0.0.1\n' > "$CASE_DIR/no-dot.txt"
chmod 600 "$CASE_DIR/no-dot.txt"
check_fail_substr conninfo-no-dot "malformed subscription key" "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/no-dot.txt" --check
printf 'subscription=appdb.w202_sub\t\n' > "$CASE_DIR/empty-val.txt"
chmod 600 "$CASE_DIR/empty-val.txt"
check_fail_substr conninfo-empty-value "empty conninfo" "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/empty-val.txt" --check
printf 'subscription=appdb.w202_sub\tx\nsubscription=appdb.w202_sub\ty\n' > "$CASE_DIR/dup.txt"
chmod 600 "$CASE_DIR/dup.txt"
check_fail_substr conninfo-duplicate "duplicate entry" "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/dup.txt" --check
printf 'subscription=appdb.w202_sub\tx\nsubscription=appdb.other\ty\n' > "$CASE_DIR/extra.txt"
chmod 600 "$CASE_DIR/extra.txt"
check_fail_substr conninfo-unexpected-entry "unexpected entry 'appdb.other'" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/extra.txt" --check
printf '# only comment\n' > "$CASE_DIR/missing-entry.txt"
chmod 600 "$CASE_DIR/missing-entry.txt"
check_fail_substr conninfo-missing-entry "missing conninfo entry for subscription 'appdb.w202_sub'" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/missing-entry.txt" --check
printf 'subscription=appdb.w202_sub\thost=127.0.0.1\n' > "$CASE_DIR/ok.txt"
chmod 400 "$CASE_DIR/ok.txt"
check_ok conninfo-mode-0400-accepted "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CASE_DIR/ok.txt" --check

# --- Strict plan parser -----------------------------------------------------

new_case plan-format
{ printf 'format=pgrust-migration-replication-plan-v2\n'; printf '%s\n' "$SLOT_PHYS"; } > "$CASE_DIR/wrong.txt"
chmod 600 "$CASE_DIR/wrong.txt"
check_fail_substr plan-wrong-format "unsupported format" "$APPLY" --plan "$CASE_DIR/wrong.txt" --check
{ printf '# comment first\n'; printf 'format=pgrust-migration-replication-plan-v1\n'; } > "$CASE_DIR/comment-first.txt"
chmod 600 "$CASE_DIR/comment-first.txt"
check_fail_substr plan-format-not-first "missing required format" "$APPLY" --plan "$CASE_DIR/comment-first.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nformat=pgrust-migration-replication-plan-v1\n' > "$CASE_DIR/dup-format.txt"
chmod 600 "$CASE_DIR/dup-format.txt"
check_fail_substr plan-duplicate-format "duplicate header field 'format'" "$APPLY" --plan "$CASE_DIR/dup-format.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nbogus=1\n' > "$CASE_DIR/unknown-hdr.txt"
chmod 600 "$CASE_DIR/unknown-hdr.txt"
check_fail_substr plan-unknown-header "unexpected header field 'bogus'" "$APPLY" --plan "$CASE_DIR/unknown-hdr.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\n\n' > "$CASE_DIR/blank.txt"
chmod 600 "$CASE_DIR/blank.txt"
check_fail_substr plan-blank-line "blank lines are not allowed" "$APPLY" --plan "$CASE_DIR/blank.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\ngarbage-line\n' > "$CASE_DIR/garbage.txt"
chmod 600 "$CASE_DIR/garbage.txt"
check_fail_substr plan-garbage-line "malformed or unknown plan line" "$APPLY" --plan "$CASE_DIR/garbage.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical\n' > "$CASE_DIR/short-slot.txt"
chmod 600 "$CASE_DIR/short-slot.txt"
check_fail_substr plan-malformed-slot "malformed slot entry" "$APPLY" --plan "$CASE_DIR/short-slot.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required;extra=1\n' > "$CASE_DIR/extra-slot.txt"
chmod 600 "$CASE_DIR/extra-slot.txt"
check_fail_substr plan-slot-extra-field "malformed slot entry" "$APPLY" --plan "$CASE_DIR/extra-slot.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical;database=;plugin=;bogus=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/renamed-field.txt"
chmod 600 "$CASE_DIR/renamed-field.txt"
check_fail_substr plan-slot-unexpected-field "unexpected slot field" "$APPLY" --plan "$CASE_DIR/renamed-field.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\nslot=name=x;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/dup-slot.txt"
chmod 600 "$CASE_DIR/dup-slot.txt"
check_fail_substr plan-duplicate-slot "duplicate slot entry 'x'" "$APPLY" --plan "$CASE_DIR/dup-slot.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nsubscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required\nsubscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl2;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required\n' > "$CASE_DIR/dup-sub.txt"
chmod 600 "$CASE_DIR/dup-sub.txt"
check_fail_substr plan-duplicate-subscription "duplicate subscription 'appdb.s'" "$APPLY" --plan "$CASE_DIR/dup-sub.txt" --check

new_case plan-slot-semantics
write_plan "$CASE_DIR/temp.txt" 'slot=name=t;type=logical;database=appdb;plugin=test_decoding;temporary=true;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr temp-slot-refused "temporary slot 't' cannot be recreated persistently" "$APPLY" --plan "$CASE_DIR/temp.txt" --check
write_plan "$CASE_DIR/badtype.txt" 'slot=name=t;type=weird;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-bad-type "invalid slot type" "$APPLY" --plan "$CASE_DIR/badtype.txt" --check
write_plan "$CASE_DIR/migrated.txt" 'slot=name=t;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=true;manual_recreate=required'
check_fail_substr slot-migrated-true "must have migrated=false" "$APPLY" --plan "$CASE_DIR/migrated.txt" --check
write_plan "$CASE_DIR/manual.txt" 'slot=name=t;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=false'
check_fail_substr slot-manual-false "must have manual_recreate=required" "$APPLY" --plan "$CASE_DIR/manual.txt" --check
write_plan "$CASE_DIR/physdb.txt" 'slot=name=t;type=physical;database=appdb;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr physical-slot-database "physical slot 't' must have an empty database field" "$APPLY" --plan "$CASE_DIR/physdb.txt" --check
write_plan "$CASE_DIR/badlsn.txt" 'slot=name=t;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=not-an-lsn;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-bad-lsn "invalid restart_lsn" "$APPLY" --plan "$CASE_DIR/badlsn.txt" --check

new_case plan-sub-semantics
write_plan "$CASE_DIR/conn.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=host=127.0.0.1 password=LEAKPLAN;migrated=false;manual_recreate=required'
check_fail_substr plan-non-redacted-conninfo "conninfo must be REDACTED" "$APPLY" --plan "$CASE_DIR/conn.txt" --check
write_plan "$CASE_DIR/stream.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=banana;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-bad-stream "invalid stream value" "$APPLY" --plan "$CASE_DIR/stream.txt" --check
write_plan "$CASE_DIR/enabled.txt" 'subscription=database=appdb;name=s;owner=o;enabled=maybe;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-bad-enabled "invalid enabled value" "$APPLY" --plan "$CASE_DIR/enabled.txt" --check
write_plan "$CASE_DIR/pubs-empty.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-empty-publications "has no publications" "$APPLY" --plan "$CASE_DIR/pubs-empty.txt" --check
write_plan "$CASE_DIR/pubs-dup.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p,p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-duplicate-publication "duplicate publication 'p'" "$APPLY" --plan "$CASE_DIR/pubs-dup.txt" --check
write_plan "$CASE_DIR/pubs-comma.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p,,q;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-empty-publication-item "invalid publication identifier" "$APPLY" --plan "$CASE_DIR/pubs-comma.txt" --check

new_case plan-identifiers
write_plan "$CASE_DIR/slot-inject.txt" "slot=name=x'DROP;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required"
check_fail_substr slot-identifier-injection "invalid slot name identifier" "$APPLY" --plan "$CASE_DIR/slot-inject.txt" --check
write_plan "$CASE_DIR/slot-dash.txt" 'slot=name=bad-slot;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-identifier-dash "invalid slot name identifier" "$APPLY" --plan "$CASE_DIR/slot-dash.txt" --check
write_plan "$CASE_DIR/sub-inject.txt" 'subscription=database=appdb;name=bad-name;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr subscription-identifier-injection "invalid subscription name identifier" "$APPLY" --plan "$CASE_DIR/sub-inject.txt" --check
write_plan "$CASE_DIR/owner-inject.txt" 'subscription=database=appdb;name=s;owner=own-er;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr owner-identifier-injection "invalid subscription owner identifier" "$APPLY" --plan "$CASE_DIR/owner-inject.txt" --check
write_plan "$CASE_DIR/db-inject.txt" 'subscription=database=app-db;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr database-identifier-injection "invalid subscription database identifier" "$APPLY" --plan "$CASE_DIR/db-inject.txt" --check
write_plan "$CASE_DIR/plugin-inject.txt" 'slot=name=x;type=logical;database=appdb;plugin=test-decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr plugin-identifier-injection "invalid slot plugin identifier" "$APPLY" --plan "$CASE_DIR/plugin-inject.txt" --check
write_plan "$CASE_DIR/pub-inject.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=good,bad-pub;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr publication-identifier-injection "invalid publication identifier" "$APPLY" --plan "$CASE_DIR/pub-inject.txt" --check
write_plan "$CASE_DIR/slotname-inject.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=bad-slot;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr slotname-identifier-injection "invalid subscription slotname identifier" "$APPLY" --plan "$CASE_DIR/slotname-inject.txt" --check

new_case plan-consistency
write_plan "$CASE_DIR/count-slot.txt" "$SLOT_PHYS"
check_fail_substr plan-slot-count-mismatch "slots_source_count=2 does not match 1" "$APPLY" --plan "$CASE_DIR/count-slot.txt" --check
{ printf '%s\n' "$PLAN_HEADER"; printf '%s\n' "$SLOT_PHYS" "$SLOT_LOG"; } > "$CASE_DIR/count-sub.txt"
chmod 600 "$CASE_DIR/count-sub.txt"
check_fail_substr plan-sub-count-mismatch "subscriptions_source_count=1 does not match 0" "$APPLY" --plan "$CASE_DIR/count-sub.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslots_source_present=yes\n' > "$CASE_DIR/present-yes.txt"
chmod 600 "$CASE_DIR/present-yes.txt"
check_fail_substr plan-present-yes-empty "slots_source_present=yes contradicts empty slot list" "$APPLY" --plan "$CASE_DIR/present-yes.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslots_source_present=no\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/present-no.txt"
chmod 600 "$CASE_DIR/present-no.txt"
check_fail_substr plan-present-no-nonempty "slots_source_present=no contradicts slot entries" "$APPLY" --plan "$CASE_DIR/present-no.txt" --check
printf 'format=pgrust-migration-replication-plan-v1\nslot_mode=refuse\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/mode-refuse.txt"
chmod 600 "$CASE_DIR/mode-refuse.txt"
check_fail_substr plan-mode-refuse-nonempty "slot_mode=refuse contradicts slot entries" "$APPLY" --plan "$CASE_DIR/mode-refuse.txt" --check

# --- Apply behavior ---------------------------------------------------------

new_case apply-ok
check_ok apply-creates-all "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" \
    --target-host 127.0.0.1 --target-port 55462 --target-user postgres --report-json "$CASE_DIR/report.json"
assert_contains apply-creates-all "$OUT" "APPLY_REPLICATION_PLAN_OK"
assert_contains apply-creates-all "$OUT" "slots_planned=2 slots_applied=2 slots_skipped=0 subscriptions_planned=1 subscriptions_applied=1 subscriptions_skipped=0"
assert_contains apply-creates-all "$OUT" "applied slot name=w202_phys_slot"
assert_contains apply-creates-all "$OUT" "applied subscription database=appdb name=w202_sub owner=app_owner"
assert_not_contains apply-creates-all "$OUT" "$SECRET"
[ -f "$CASE_DIR/report.json" ] || fail apply-creates-all "report not written"
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail apply-creates-all "report mode not 600: $(file_mode "$CASE_DIR/report.json")"
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains apply-creates-all "$REPORT_CONTENT" '"status": "PASS"'
assert_contains apply-creates-all "$REPORT_CONTENT" '"applied": 3'
assert_contains apply-creates-all "$REPORT_CONTENT" '"skipped": 0'
assert_contains apply-creates-all "$REPORT_CONTENT" '"slots": {"planned": 2, "applied": 2, "skipped": 0}'
assert_contains apply-creates-all "$REPORT_CONTENT" '"subscriptions": {"planned": 1, "applied": 1, "skipped": 0}'
assert_not_contains apply-creates-all "$REPORT_CONTENT" "$SECRET"

# Exact SQL and order: slots first then subscription create then owner alter.
log_has apply-creates-all "SQL SELECT pg_create_physical_replication_slot('w202_phys_slot');"
log_has apply-creates-all "SQL SELECT pg_create_logical_replication_slot('w202_log_slot', 'test_decoding');"
log_has apply-creates-all "SQL CREATE SUBSCRIPTION \"w202_sub\" CONNECTION 'host=127.0.0.1 port=55461 user=postgres dbname=appdb password=$SECRET' PUBLICATION \"w202_pub\" WITH (slot_name = 'w202_sub_slot', create_slot = true, enabled = true, binary = false, streaming = parallel);"
log_has apply-creates-all "SQL ALTER SUBSCRIPTION \"w202_sub\" OWNER TO \"app_owner\";"
log_has apply-creates-all "INVOCATION db=appdb args=-X -q -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 55462 -U postgres"
PHYS_LINE=$(grep -nF "pg_create_physical_replication_slot" "$STUB_LOG" | head -n 1 | cut -d: -f1)
LOG_LINE=$(grep -nF "pg_create_logical_replication_slot" "$STUB_LOG" | head -n 1 | cut -d: -f1)
SUB_LINE=$(grep -nF "CREATE SUBSCRIPTION \"w202_sub\"" "$STUB_LOG" | tail -n 1 | cut -d: -f1)
ALTER_LINE=$(grep -nF "ALTER SUBSCRIPTION \"w202_sub\"" "$STUB_LOG" | head -n 1 | cut -d: -f1)
[ "$PHYS_LINE" -lt "$LOG_LINE" ] || fail apply-creates-all "physical slot not applied before logical slot"
[ "$LOG_LINE" -lt "$SUB_LINE" ] || fail apply-creates-all "logical slot not applied before subscription"
[ "$SUB_LINE" -lt "$ALTER_LINE" ] || fail apply-creates-all "subscription not created before owner alter"
# Secrets must never appear in psql argv (invocation lines).
INVOCATION_LINES=$(grep '^INVOCATION ' "$STUB_LOG" || true)
assert_not_contains apply-creates-all "$INVOCATION_LINES" "$SECRET"
pass_case apply-slots-before-subscriptions-and-no-secret-argv

new_case apply-options
SUB_OFF='subscription=database=appdb;name=w202_sub;owner=app_owner;enabled=false;active=false;slotname=w202_sub_slot;publications=w202_pub;binary=true;stream=off;conninfo=REDACTED;migrated=false;manual_recreate=required'
write_plan_counts "$CASE_DIR/plan.txt" 0 1 "$SUB_OFF"
check_ok apply-enabled-false-binary-true-stream-map "$APPLY" --plan "$CASE_DIR/plan.txt" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"
log_has apply-enabled-false-binary-true-stream-map "create_slot = true, enabled = false, binary = true, streaming = off"
pass_case apply-options-sql

new_case apply-stream-mapping
SUB_ON='subscription=database=appdb;name=s1;owner=app_owner;enabled=true;active=false;slotname=slot1;publications=pub1;binary=false;stream=f;conninfo=REDACTED;migrated=false;manual_recreate=required'
SUB_PAR='subscription=database=appdb;name=s2;owner=app_owner;enabled=true;active=false;slotname=slot2;publications=pub1,pub2;binary=false;stream=parallel;conninfo=REDACTED;migrated=false;manual_recreate=required'
write_plan_counts "$CASE_DIR/plan.txt" 0 2 "$SUB_ON" "$SUB_PAR"
printf '# map\nsubscription=appdb.s1\thost=127.0.0.1 password=%s\nsubscription=appdb.s2\thost=127.0.0.2 password=%s\n' "$SECRET" "$SECRET" > "$CASE_DIR/conn.txt"
chmod 600 "$CASE_DIR/conn.txt"
check_ok apply-stream-and-multi-publication "$APPLY" --plan "$CASE_DIR/plan.txt" --conninfo-file "$CASE_DIR/conn.txt" --target-psql "$PSQL_STUB"
log_has apply-stream-and-multi-publication "WITH (slot_name = 'slot1', create_slot = true, enabled = true, binary = false, streaming = off);"
log_has apply-stream-and-multi-publication "PUBLICATION \"pub1\", \"pub2\" WITH (slot_name = 'slot2', create_slot = true, enabled = true, binary = false, streaming = parallel);"
pass_case apply-stream-mapping-cases

new_case apply-create-slot-false
MATCH_SLOT='slot=name=w202_match;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
MATCH_SUB='subscription=database=appdb;name=w202_sub;owner=app_owner;enabled=true;active=false;slotname=w202_match;publications=w202_pub;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
write_plan_counts "$CASE_DIR/plan.txt" 1 1 "$MATCH_SLOT" "$MATCH_SUB"
check_ok apply-plan-slot-match-create-slot-false "$APPLY" --plan "$CASE_DIR/plan.txt" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"
log_has apply-plan-slot-match-create-slot-false "WITH (slot_name = 'w202_match', create_slot = false, enabled = true, binary = false, streaming = parallel);"
pass_case apply-create-slot-match-policy

new_case apply-no-subscriptions
PLAN_SLOT_ONLY="$CASE_DIR/plan.txt"
write_plan_counts "$PLAN_SLOT_ONLY" 2 0 "$SLOT_PHYS" "$SLOT_LOG"
check_ok apply-plan-without-subscriptions-no-conninfo "$APPLY" --plan "$PLAN_SLOT_ONLY" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains apply-plan-without-subscriptions-no-conninfo "$OUT" "slots_planned=2 slots_applied=2 slots_skipped=0 subscriptions_planned=0 subscriptions_applied=0 subscriptions_skipped=0"
log_lacks apply-plan-without-subscriptions-no-conninfo "CREATE SUBSCRIPTION"
pass_case apply-no-subscriptions-no-conninfo-required

new_case apply-idempotent
printf '%s\n' \
    'w202_phys_slot|physical|||false' \
    'w202_log_slot|logical|appdb|test_decoding|false' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
printf '%s\n' 'w202_sub|app_owner|true|w202_sub_slot|w202_pub|false|p' > "$CASE_DIR/state/subs/appdb.w202_sub"
check_ok apply-idempotent-skip "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains apply-idempotent-skip "$OUT" "slots_planned=2 slots_applied=0 slots_skipped=2 subscriptions_planned=1 subscriptions_applied=0 subscriptions_skipped=1"
assert_contains apply-idempotent-skip "$OUT" "skipped slot name=w202_phys_slot"
assert_contains apply-idempotent-skip "$OUT" "skipped subscription database=appdb name=w202_sub"
log_lacks apply-idempotent-skip "pg_create_physical_replication_slot"
log_lacks apply-idempotent-skip "pg_create_logical_replication_slot"
log_lacks apply-idempotent-skip "CREATE SUBSCRIPTION"
log_lacks apply-idempotent-skip "ALTER SUBSCRIPTION"
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains apply-idempotent-skip "$REPORT_CONTENT" '"applied": 0'
assert_contains apply-idempotent-skip "$REPORT_CONTENT" '"skipped": 3'
assert_contains apply-idempotent-skip "$REPORT_CONTENT" '"slots": {"planned": 2, "applied": 0, "skipped": 2}'
pass_case apply-idempotent-counts

new_case apply-slot-mismatch
printf '%s\n' 'w202_log_slot|logical|appdb|pgoutput|false' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
check_fail_substr existing-slot-plugin-mismatch "existing target replication slot 'w202_log_slot' mismatches plan" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
log_lacks existing-slot-plugin-mismatch "pg_create_physical_replication_slot"
log_lacks existing-slot-plugin-mismatch "pg_create_logical_replication_slot"
log_lacks existing-slot-plugin-mismatch "CREATE SUBSCRIPTION"
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail existing-slot-plugin-mismatch "FAIL report mode not 600"
assert_contains existing-slot-plugin-mismatch "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

new_case apply-slot-type-mismatch
printf '%s\n' 'w202_phys_slot|logical|appdb|test_decoding|false' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
check_fail_substr existing-slot-type-mismatch "existing target replication slot 'w202_phys_slot' mismatches plan" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"
log_lacks existing-slot-type-mismatch "pg_create"

new_case apply-slot-temp-mismatch
printf '%s\n' 'w202_phys_slot|physical|||true' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
check_fail_substr existing-slot-temp-mismatch "existing target replication slot 'w202_phys_slot' mismatches plan" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"

new_case apply-sub-mismatch
printf '%s\n' 'w202_phys_slot|physical|||false' 'w202_log_slot|logical|appdb|test_decoding|false' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
printf '%s\n' 'w202_sub|app_owner|true|w202_sub_slot|other_pub|false|p' > "$CASE_DIR/state/subs/appdb.w202_sub"
check_fail_substr existing-subscription-mismatch "existing target subscription 'appdb.w202_sub' mismatches plan attributes: publications" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
log_lacks existing-subscription-mismatch "CREATE SUBSCRIPTION"
log_lacks existing-subscription-mismatch "ALTER SUBSCRIPTION"

new_case apply-sub-enabled-mismatch
printf '%s\n' 'w202_phys_slot|physical|||false' 'w202_log_slot|logical|appdb|test_decoding|false' > "$CASE_DIR/state/slots.txt"
export STUB_SLOTS_FILE="$CASE_DIR/state/slots.txt"
printf '%s\n' 'w202_sub|app_owner|false|w202_sub_slot|w202_pub|false|p' > "$CASE_DIR/state/subs/appdb.w202_sub"
check_fail_substr existing-subscription-enabled-mismatch "mismatches plan attributes: enabled" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"

new_case apply-missing-owner
export STUB_ROLES="postgres"
check_fail_substr missing-owner-role "target owner role 'app_owner' does not exist for subscription 'appdb.w202_sub'" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
log_lacks missing-owner-role "pg_create"
log_lacks missing-owner-role "CREATE SUBSCRIPTION"
assert_contains missing-owner-role "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

new_case apply-missing-db
export STUB_DATABASES="postgres"
check_fail_substr missing-plan-database "target database 'appdb' does not exist" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB"
log_lacks missing-plan-database "pg_create"
log_lacks missing-plan-database "CREATE SUBSCRIPTION"

new_case apply-connect-fail
export STUB_CONNECT_FAIL=1
check_fail_substr connect-failure "cannot connect to target cluster" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains connect-failure "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

new_case apply-missing-psql
check_fail_substr missing-psql-binary "target psql is missing or not executable" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$CASE_DIR/nope"

new_case apply-pg-bin
check_ok pg-bin-psql-resolution "$APPLY" --plan "$PLAN_SLOT_ONLY" --pg-bin "$STUB_DIR"
assert_contains pg-bin-psql-resolution "$OUT" "APPLY_REPLICATION_PLAN_OK"

new_case apply-create-slot-fail
export STUB_FAIL_CREATE_SLOT=1
check_fail_substr slot-create-failure "create replication slot 'w202_phys_slot' failed" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains slot-create-failure "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_contains slot-create-failure "$(cat "$CASE_DIR/report.json")" '"failed": 1'

new_case apply-create-sub-fail
export STUB_FAIL_CREATE_SUB=1
check_fail_substr subscription-create-failure "create subscription 'appdb.w202_sub' failed" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains subscription-create-failure "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

new_case apply-alter-owner-fail
export STUB_FAIL_ALTER_SUB=1
check_fail_substr subscription-owner-failure "set owner for subscription 'appdb.w202_sub' failed" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"

new_case apply-secret-redaction
export STUB_ECHO_SQL_ERROR=1
check_fail_substr create-error-redacts-conninfo "failed" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_not_contains create-error-redacts-conninfo "$(cat "$CASE_DIR/report.json")" "$SECRET"
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail create-error-redacts-conninfo "report mode not 600"
unset STUB_ECHO_SQL_ERROR
export STUB_LEAK_PASSWORD_ERROR=1
check_fail_substr password-error-redaction "password=REDACTED" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/report2.json"
assert_not_contains password-error-redaction "$(cat "$CASE_DIR/report2.json")" "$SECRET"

new_case apply-report-path
ln -s "$CASE_DIR/target.json" "$CASE_DIR/link.json"
check_fail_substr report-symlink-refused "refusing symlink --report-json path" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/link.json"
assert_no_path report-symlink-refused "$STUB_LOG"
check_fail_substr report-parent-missing "--report-json parent directory does not exist" \
    "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" --report-json "$CASE_DIR/no-dir/report.json"
assert_no_path report-parent-missing "$STUB_LOG"
printf '{"old":true}\n' > "$CASE_DIR/existing.json"
chmod 600 "$CASE_DIR/existing.json"
check_ok report-overwrite-existing "$APPLY" --plan "$PLAN_OK" --conninfo-file "$CONN_OK" --target-psql "$PSQL_STUB" \
    --report-json "$CASE_DIR/existing.json"
[ "$(file_mode "$CASE_DIR/existing.json")" = "600" ] || fail report-overwrite-existing "overwritten report mode not 600"
assert_contains report-overwrite-existing "$(cat "$CASE_DIR/existing.json")" '"status": "PASS"'
pass_case report-overwrite

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
