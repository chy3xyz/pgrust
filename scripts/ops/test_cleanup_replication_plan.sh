#!/usr/bin/env bash
# Offline tests for scripts/ops/cleanup_replication_plan.sh. Uses a stateful
# stub psql with controlled source slot / target subscription state and a
# recorded invocation log; no server, network, or PostgreSQL install is
# required. Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
CLEANUP="$SCRIPT_DIR/cleanup_replication_plan.sh"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: $SCRIPT_NAME"
    echo "Run offline cleanup_replication_plan.sh tests (stub psql, temp dirs only)."
    exit 0
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-cleanup-replplan-test.XXXXXX")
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

# --- Stateful stub psql -----------------------------------------------------

STUB_DIR="$TMPROOT/stubbin"
mkdir -p "$STUB_DIR"
PSQL_STUB="$STUB_DIR/psql"
cat > "$PSQL_STUB" <<'EOF'
#!/usr/bin/env bash
set -u
db=""
port=""
args="$*"
while [ "$#" -gt 0 ]; do
    case "${1:-}" in
        -d) shift; db=${1:-} ;;
        -p) shift; port=${1:-} ;;
        --dbname=*) db=${1#*=} ;;
        --port=*) port=${1#*=} ;;
    esac
    shift
done
sql=$(cat)
sql=$(printf '%s' "$sql" | tr '\n' ' ' | sed 's/[[:space:]]*$//')
state=${STUB_STATE_DIR:-}
slots_file="$state/slots"
if [ -n "${STUB_LOG:-}" ]; then
    {
        printf 'INVOCATION db=%s port=%s args=%s\n' "$db" "$port" "$args"
        printf 'SQL %s\n' "$sql"
        if [ "${STUB_LOG_ENV:-0}" = "1" ]; then
            printf 'ENV sslmode=%s sslrootcert=%s pgpassfile_set=%s pgpassword_set=%s\n' \
                "${PGSSLMODE:-}" "${PGSSLROOTCERT:-}" \
                "$([ -n "${PGPASSFILE:-}" ] && printf yes || printf no)" \
                "$([ -n "${PGPASSWORD:-}" ] && printf yes || printf no)"
        fi
    } >> "$STUB_LOG"
fi
echo_secret_error() {
    if [ "${STUB_ECHO_ERROR_PASSWORD:-0}" = "1" ]; then
        echo "ERROR: simulated failure password=TOPSECRET_W233" >&2
    else
        echo "ERROR: simulated failure" >&2
    fi
}
slot_lookup() { # name -> prints matching line or empty
    local want=$1 line
    if [ -f "$slots_file" ]; then
        while IFS= read -r line; do
            if [ "${line%%|*}" = "$want" ]; then
                printf '%s\n' "$line"
                return 0
            fi
        done < "$slots_file"
    fi
    return 0
}
slot_remove() { # name
    local want=$1 tmp
    [ -f "$slots_file" ] || return 0
    tmp="$slots_file.tmp.$$"
    awk -F'|' -v n="$want" '$1 != n' "$slots_file" > "$tmp"
    mv -f "$tmp" "$slots_file"
}
case "$sql" in
    "SELECT 1")
        if [ -n "${STUB_FAIL_SELECT1_PORT:-}" ] && [ "$STUB_FAIL_SELECT1_PORT" = "$port" ]; then
            echo "psql: error: could not connect to server: Connection refused" >&2
            exit 1
        fi
        printf '1\n'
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
    "SELECT subname FROM pg_subscription s WHERE"*)
        sub=${sql#*"s.subname = '"}
        sub=${sub%%\'*}
        f="$state/subs/$db.$sub"
        if [ -n "$state" ] && [ -f "$f" ]; then
            line=$(cat "$f")
            printf '%s\n' "${line%%|*}"
        fi
        exit 0
        ;;
    "SELECT subname || '|'"*)
        sub=${sql#*"s.subname = '"}
        sub=${sub%%\'*}
        f="$state/subs/$db.$sub"
        if [ -n "$state" ] && [ -f "$f" ]; then
            cat "$f"
        fi
        exit 0
        ;;
    *"FROM pg_stat_subscription WHERE subname = '"*)
        sub=${sql#*"WHERE subname = '"}
        sub=${sub%%\'*}
        if [ -n "${STUB_WORKERS_FAIL_SUB:-}" ] && [ "$STUB_WORKERS_FAIL_SUB" = "$sub" ]; then
            echo "ERROR: column ps.pid does not exist (simulated unsupported catalog)" >&2
            exit 1
        fi
        wf="$state/workers/$db.$sub"
        content=""
        if [ -n "$state" ] && [ -f "$wf" ]; then content=$(cat "$wf"); fi
        if [ -n "$content" ] && [ -n "${STUB_CLEAR_WORKERS_AFTER:-}" ]; then
            cf="$state/poll.workers.$db.$sub"
            n=0
            [ -f "$cf" ] && n=$(cat "$cf")
            n=$((n + 1))
            printf '%s\n' "$n" > "$cf"
            if [ "$n" -ge "$STUB_CLEAR_WORKERS_AFTER" ]; then content=""; fi
        fi
        printf '%s\n' "$content"
        exit 0
        ;;
    *"FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid() AND xact_start IS NOT NULL"*)
        if [ -n "${STUB_ACTIVE_TXNS_FAIL_DB:-}" ] && { [ "$STUB_ACTIVE_TXNS_FAIL_DB" = "*" ] || [ "$STUB_ACTIVE_TXNS_FAIL_DB" = "$db" ]; }; then
            echo "ERROR: column xact_start does not exist (simulated unsupported catalog)" >&2
            exit 1
        fi
        tf="$state/txns/$db"
        n=0
        if [ -n "$state" ] && [ -f "$tf" ]; then n=$(cat "$tf"); fi
        printf '%s\n' "$n"
        exit 0
        ;;
    *"FROM pg_replication_slots WHERE slot_name = '"*)
        name=${sql#*"slot_name = '"}
        name=${name%%\'*}
        if [ -n "${STUB_SLOT_QUERY_FAIL:-}" ] && [ "$STUB_SLOT_QUERY_FAIL" = "$name" ]; then
            echo "ERROR: simulated source slot catalog failure for $name" >&2
            exit 1
        fi
        line=$(slot_lookup "$name")
        if [ -n "$line" ] && [ -n "${STUB_CLEAR_ACTIVE_AFTER:-}" ]; then
            IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 <<< "$line"
            if [ "$f5" = "true" ]; then
                cf="$state/poll.slot.$name"
                n=0
                [ -f "$cf" ] && n=$(cat "$cf")
                n=$((n + 1))
                printf '%s\n' "$n" > "$cf"
                if [ "$n" -ge "$STUB_CLEAR_ACTIVE_AFTER" ]; then
                    f5=false
                    f6=""
                    line="$f1|$f2|$f3|$f4|$f5|$f6|$f7"
                fi
            fi
        fi
        if [ -n "$line" ]; then printf '%s\n' "$line"; fi
        exit 0
        ;;
    "ALTER SUBSCRIPTION "*" DISABLE;")
        name=$(printf '%s' "$sql" | sed -n 's/^ALTER SUBSCRIPTION "\([^"]*\)" DISABLE;$/\1/p')
        if [ -z "$name" ]; then echo "stub psql: malformed ALTER" >&2; exit 1; fi
        if [ "${STUB_FAIL_ALTER_SUB:-0}" = "1" ]; then echo_secret_error; exit 1; fi
        f="$state/subs/$db.$name"
        if [ ! -f "$f" ]; then echo "ERROR: subscription \"$name\" does not exist" >&2; exit 1; fi
        line=$(cat "$f")
        IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 <<< "$line"
        printf '%s\n' "$f1|$f2|false|$f4|$f5|$f6|$f7" > "$f"
        printf 'ALTER SUBSCRIPTION\n'
        exit 0
        ;;
    "DROP SUBSCRIPTION "*";")
        name=$(printf '%s' "$sql" | sed -n 's/^DROP SUBSCRIPTION "\([^"]*\)";$/\1/p')
        if [ -z "$name" ]; then echo "stub psql: malformed DROP SUBSCRIPTION" >&2; exit 1; fi
        if [ "${STUB_FAIL_DROP_SUB:-0}" = "1" ]; then echo_secret_error; exit 1; fi
        f="$state/subs/$db.$name"
        if [ ! -f "$f" ]; then echo "ERROR: subscription \"$name\" does not exist" >&2; exit 1; fi
        line=$(cat "$f")
        IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 <<< "$line"
        if [ "${STUB_DROP_SUB_AUTO_DROPS_SLOT:-0}" = "1" ] && [ -n "$f4" ]; then
            slot_remove "$f4"
        fi
        if [ "${STUB_DROP_SUB_KEEP:-0}" != "1" ]; then
            rm -f "$f"
        fi
        printf 'DROP SUBSCRIPTION\n'
        exit 0
        ;;
    "SELECT pg_drop_replication_slot('"*"');")
        name=$(printf '%s' "$sql" | sed -n "s/^SELECT pg_drop_replication_slot('\\([^']*\\)');\$/\\1/p")
        if [ -z "$name" ]; then echo "stub psql: malformed DROP SLOT" >&2; exit 1; fi
        if [ "${STUB_FAIL_DROP_SLOT:-0}" = "1" ]; then echo_secret_error; exit 1; fi
        line=$(slot_lookup "$name")
        if [ -z "$line" ]; then echo "ERROR: replication slot \"$name\" does not exist" >&2; exit 1; fi
        slot_remove "$name"
        printf 'DROP SLOT\n'
        exit 0
        ;;
esac
echo "stub psql: unexpected SQL: $sql" >&2
exit 1
EOF
chmod +x "$PSQL_STUB"

# --- Fixtures ---------------------------------------------------------------

SECRET="TOPSECRET_W233"
ENV_SECRET="TOPSECRET_ENV_W233"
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
SUB_OK='subscription=database=appdb;name=w202_sub;owner=app_owner;enabled=true;active=false;slotname=w202_sub_slot;publications=w202_pub;binary=false;stream=parallel;conninfo=REDACTED;migrated=false;manual_recreate=required'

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
    if [ "$nslots" -eq 0 ]; then sm=refuse; sp=no; fi
    if [ "$nsubs" -eq 0 ]; then smn=refuse; snp=no; fi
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

PLAN_SLOTS_ONLY="$TMPROOT/plan-slots-only.txt"
write_plan_counts "$PLAN_SLOTS_ONLY" 2 0 "$SLOT_PHYS" "$SLOT_LOG"

PLAN_SUBS_ONLY="$TMPROOT/plan-subs-only.txt"
write_plan_counts "$PLAN_SUBS_ONLY" 0 1 "$SUB_OK"

CONN_OK="$TMPROOT/conninfo-ok.txt"
printf '# unused by cleanup (never read)\nsubscription=appdb.w202_sub\thost=127.0.0.1 port=55461 user=postgres dbname=appdb password=%s\n' "$SECRET" > "$CONN_OK"
chmod 600 "$CONN_OK"

new_case() {
    CASE_NAME=$1
    CASE_DIR="$TMPROOT/cases/$CASE_NAME"
    mkdir -p "$CASE_DIR/state/subs" "$CASE_DIR/state/workers" "$CASE_DIR/state/txns"
    STUB_LOG="$CASE_DIR/psql.log"
    STUB_STATE_DIR="$CASE_DIR/state"
    unset STUB_DATABASES STUB_FAIL_SELECT1_PORT STUB_WORKERS_FAIL_SUB STUB_ACTIVE_TXNS_FAIL_DB \
        STUB_SLOT_QUERY_FAIL STUB_FAIL_ALTER_SUB STUB_FAIL_DROP_SUB STUB_FAIL_DROP_SLOT \
        STUB_DROP_SUB_AUTO_DROPS_SLOT STUB_DROP_SUB_KEEP STUB_ECHO_ERROR_PASSWORD \
        STUB_CLEAR_ACTIVE_AFTER STUB_CLEAR_WORKERS_AFTER STUB_LOG_ENV \
        PGSSLMODE PGSSLROOTCERT PGPASSFILE PGPASSWORD || true
    export STUB_LOG STUB_STATE_DIR
}

seed_slots_default() {
    cat > "$STUB_STATE_DIR/slots" <<'EOF'
w202_phys_slot|physical|||false||false
w202_log_slot|logical|appdb|test_decoding|false||false
w202_sub_slot|logical|appdb|pgoutput|false||false
EOF
}

seed_slots_empty() {
    : > "$STUB_STATE_DIR/slots"
}

seed_slots_active() { # slotname active_pid
    local name=$1 pid=$2 line out=""
    if [ -f "$STUB_STATE_DIR/slots" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            IFS='|' read -r f1 f2 f3 f4 _f5 _f6 f7 <<< "$line"
            if [ "$f1" = "$name" ]; then
                out="${out}${f1}|${f2}|${f3}|${f4}|true|${pid}|${f7}"$'\n'
            else
                out="${out}${line}"$'\n'
            fi
        done < "$STUB_STATE_DIR/slots"
        printf '%s' "$out" > "$STUB_STATE_DIR/slots"
    fi
}

seed_sub_slots() { # slotname type database plugin active pid temp
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" >> "$STUB_STATE_DIR/slots"
}

seed_sub() { # db name owner enabled slotname pubs binary stream
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$2" "$3" "$4" "$5" "$6" "$7" "$8" > "$STUB_STATE_DIR/subs/$1.$2"
}

seed_default_sub() {
    seed_sub appdb w202_sub app_owner true w202_sub_slot w202_pub false parallel
}

seed_workers() { # db name "pids"
    printf '%s\n' "$3" > "$STUB_STATE_DIR/workers/$1.$2"
}

seed_txns() { # db count
    printf '%s\n' "$2" > "$STUB_STATE_DIR/txns/$1"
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

log_line_before() { # c first second (first must appear before second if both)
    local c=$1 first=$2 second=$3 a b
    a=$(grep -Fn -- "$first" "$STUB_LOG" | head -1 | cut -d: -f1) || a=""
    b=$(grep -Fn -- "$second" "$STUB_LOG" | head -1 | cut -d: -f1) || b=""
    [ -n "$a" ] && [ -n "$b" ] || fail "$c" "missing ordered SQL lines: '$first' / '$second'"
    [ "$a" -lt "$b" ] || fail "$c" "expected '$first' before '$second' (lines $a/$b)"
}

assert_state_slot_absent() { # case name
    if [ -f "$STUB_STATE_DIR/slots" ] && awk -F'|' -v n="$2" '$1 == n { found=1 } END { exit(found ? 0 : 1) }' "$STUB_STATE_DIR/slots"; then
        fail "$1" "expected source slot '$2' to be absent"
    fi
}

assert_state_slot_present() { # case name
    if [ ! -f "$STUB_STATE_DIR/slots" ] || ! awk -F'|' -v n="$2" '$1 == n { found=1 } END { exit(found ? 0 : 1) }' "$STUB_STATE_DIR/slots"; then
        fail "$1" "expected source slot '$2' to be present"
    fi
}

assert_state_sub_absent() { # case db name
    if [ -f "$STUB_STATE_DIR/subs/$2.$3" ]; then
        fail "$1" "expected target subscription '$2.$3' to be absent"
    fi
}

assert_state_sub_present() { # case db name
    if [ ! -f "$STUB_STATE_DIR/subs/$2.$3" ]; then
        fail "$1" "expected target subscription '$2.$3' to be present"
    fi
}

assert_no_tmp_reports() { # case dir
    local leftover
    leftover=$(find "$2" -name '*.tmp.*' -print 2>/dev/null | head -1) || leftover=""
    if [ -n "$leftover" ]; then
        fail "$1" "leftover temp report file: $leftover"
    fi
}

# --- Usage / help -----------------------------------------------------------

new_case help
check_ok help "$CLEANUP" --help
assert_contains help "$OUT" "--drop-slots"
assert_contains help "$OUT" "--drop-subscriptions"
assert_contains help "$OUT" "--mode"
assert_contains help "$OUT" "--confirm-cutover"
assert_contains help "$OUT" "--apply"
assert_contains help "$OUT" "--dry-run"
assert_contains help "$OUT" "--check"
assert_contains help "$OUT" "--wait-timeout"
assert_contains help "$OUT" "--report-json"
assert_contains help "$OUT" "--source-host"
assert_contains help "$OUT" "--target-host"
assert_contains help "$OUT" "PGSSLMODE=verify-full"
assert_contains help "$OUT" "psql runs with -w"
assert_contains help "$OUT" "DROP SUBSCRIPTION"
assert_contains help "$OUT" "never accepted as arguments"
pass_case help-options

check_usage_substr usage-no-args "--plan FILE is required" "$CLEANUP"
check_usage_substr usage-unknown-option "unknown option" "$CLEANUP" --bogus
check_usage_substr usage-plan-missing-value "requires a non-empty value" "$CLEANUP" --plan
check_usage_substr usage-duplicate-plan "duplicate --plan" "$CLEANUP" --plan "$PLAN_OK" --plan "$PLAN_OK"
check_usage_substr usage-password-target "passwords are never accepted" "$CLEANUP" --plan "$PLAN_OK" --target-password x
check_usage_substr usage-password-source "passwords are never accepted" "$CLEANUP" --plan "$PLAN_OK" --source-password x
check_usage_substr usage-no-scope "select cleanup scope" "$CLEANUP" --plan "$PLAN_OK" --check
check_usage_substr usage-bad-mode "--mode must be slots, subscriptions, or all" "$CLEANUP" --plan "$PLAN_OK" --mode bogus --check
check_usage_substr usage-mode-drop-conflict "use either --mode or --drop-slots" "$CLEANUP" --plan "$PLAN_OK" --mode all --drop-slots --check
check_usage_substr usage-duplicate-mode "duplicate --mode" "$CLEANUP" --plan "$PLAN_OK" --mode slots --mode all --check
check_usage_substr usage-mode-missing-value "requires a non-empty value" "$CLEANUP" --plan "$PLAN_OK" --mode
check_usage_substr usage-target-port-invalid "--target-port must be an integer" "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --target-port 99999 --check
check_usage_substr usage-source-port-invalid "--source-port must be an integer" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --source-port abc --check
check_usage_substr usage-target-user-invalid "invalid --target-user" "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --target-user bad-user --check
check_usage_substr usage-source-user-invalid "invalid --source-user" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --source-user bad-user --check
check_usage_substr usage-target-host-socket "mutually exclusive" "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --target-host 127.0.0.1 --target-socket /tmp --check
check_usage_substr usage-source-host-socket "mutually exclusive" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --source-host 127.0.0.1 --source-socket /tmp --check
check_usage_substr usage-apply-dry-conflict "mutually exclusive" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --dry-run
check_usage_substr usage-apply-check-conflict "mutually exclusive" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --check
check_usage_substr usage-check-dry-conflict "mutually exclusive" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --check --dry-run
check_usage_substr usage-report-with-check "requires --apply" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --check --report-json "$TMPROOT/cases/x.json"
check_usage_substr usage-report-with-dryrun "requires --apply" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --dry-run --report-json "$TMPROOT/cases/y.json"
check_usage_substr usage-report-with-noapply "requires --apply" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --report-json "$TMPROOT/cases/z.json"
check_usage_substr usage-wait-negative "--wait-timeout must be an integer 0-86400" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --wait-timeout -1 --check
check_usage_substr usage-wait-nonnumeric "--wait-timeout must be an integer 0-86400" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --wait-timeout abc --check
check_usage_substr usage-wait-too-large "--wait-timeout must be an integer 0-86400" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --wait-timeout 86401 --check
check_usage_substr usage-wait-missing-value "requires a non-empty value" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --wait-timeout
check_usage_substr usage-wait-duplicate "duplicate --wait-timeout" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --wait-timeout 5 --wait-timeout 6 --check
check_usage_substr usage-duplicate-target-host "duplicate --target-host" "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --target-host a --target-host b --check
check_usage_substr usage-duplicate-source-port "duplicate --source-port" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --source-port 1 --source-port 2 --check
check_usage_substr usage-duplicate-report "duplicate --report-json" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --report-json a --report-json b
check_usage_substr usage-report-newline "--report-json path must not contain newlines" "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --report-json $'a\nb'

# --- Plan file security -----------------------------------------------------

new_case plan-missing
check_fail_substr plan-missing-file "does not exist" "$CLEANUP" --plan "$CASE_DIR/nope.txt" --drop-slots --check

new_case plan-symlink
printf 'sentinel\n' > "$CASE_DIR/real.txt"; chmod 600 "$CASE_DIR/real.txt"
ln -s "$CASE_DIR/real.txt" "$CASE_DIR/plan.link"
check_fail_substr plan-symlink-refused "refusing symlink --plan path" "$CLEANUP" --plan "$CASE_DIR/plan.link" --drop-slots --check

new_case plan-insecure-mode
cp "$PLAN_OK" "$CASE_DIR/plan.txt"
chmod 644 "$CASE_DIR/plan.txt"
check_fail_substr plan-mode-0644-refused "refusing insecure permissions 644 on --plan" "$CLEANUP" --plan "$CASE_DIR/plan.txt" --drop-slots --check
chmod 640 "$CASE_DIR/plan.txt"
check_fail_substr plan-mode-0640-refused "refusing insecure permissions 640 on --plan" "$CLEANUP" --plan "$CASE_DIR/plan.txt" --drop-slots --check
chmod 400 "$CASE_DIR/plan.txt"
check_ok plan-mode-0400-accepted "$CLEANUP" --plan "$CASE_DIR/plan.txt" --drop-slots --check
assert_contains plan-mode-0400-accepted "$OUT" "CHECK_OK"

new_case plan-dir
mkdir -p "$CASE_DIR/plandir"; chmod 600 "$CASE_DIR/plandir"
check_fail_substr plan-not-regular "is not a regular file" "$CLEANUP" --plan "$CASE_DIR/plandir" --drop-slots --check

# --- Check / dry-run --------------------------------------------------------

new_case check
check_ok check-ok "$CLEANUP" --plan "$PLAN_OK" --mode all --check --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_contains check-ok "$OUT" "CHECK_OK"
assert_contains check-ok "$OUT" "slots=2 subscriptions=1 publisher_slots=3 mode=all apply=0"
assert_no_path check-ok "$STUB_LOG"
check_ok check-psql-not-required "$CLEANUP" --plan "$PLAN_OK" --drop-slots --check --source-psql /nonexistent/psql
assert_contains check-psql-not-required "$OUT" "CHECK_OK"

new_case dryrun
check_ok dry-run-default "$CLEANUP" --plan "$PLAN_OK" --mode all --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_contains dry-run-default "$OUT" "dry-run: validated"
assert_contains dry-run-default "$OUT" "mode=all confirm_cutover=0"
assert_contains dry-run-default "$OUT" "DRY_RUN subscription database=appdb name=w202_sub action=disable_if_enabled sql=ALTER SUBSCRIPTION \"w202_sub\" DISABLE;"
assert_contains dry-run-default "$OUT" "action=drop sql=DROP SUBSCRIPTION \"w202_sub\";"
assert_contains dry-run-default "$OUT" "DRY_RUN slot name=w202_phys_slot origin=plan action=drop sql=SELECT pg_drop_replication_slot('w202_phys_slot');"
assert_contains dry-run-default "$OUT" "DRY_RUN slot name=w202_sub_slot origin=subscription action=drop sql=SELECT pg_drop_replication_slot('w202_sub_slot');"
assert_not_contains dry-run-default "$OUT" "$SECRET"
assert_no_path dry-run-default "$STUB_LOG" "$CASE_DIR/report.json"

new_case dryrun-slots
check_ok dry-run-mode-slots "$CLEANUP" --plan "$PLAN_OK" --mode slots --dry-run
assert_contains dry-run-mode-slots "$OUT" "mode=slots"
assert_contains dry-run-mode-slots "$OUT" "DRY_RUN slot"
assert_not_contains dry-run-mode-slots "$OUT" "DRY_RUN subscription"
assert_no_path dry-run-mode-slots "$STUB_LOG"

new_case dryrun-subs
check_ok dry-run-mode-subs "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --dry-run
assert_contains dry-run-mode-subs "$OUT" "mode=subscriptions"
assert_contains dry-run-mode-subs "$OUT" "DRY_RUN subscription"
assert_not_contains dry-run-mode-subs "$OUT" "DRY_RUN slot"
assert_no_path dry-run-mode-subs "$STUB_LOG"

new_case dryrun-flags
check_ok dry-run-drop-flags "$CLEANUP" --plan "$PLAN_OK" --drop-slots --drop-subscriptions --dry-run --wait-timeout 7
assert_contains dry-run-drop-flags "$OUT" "mode=all"
assert_contains dry-run-drop-flags "$OUT" "wait_timeout=7"
assert_contains dry-run-drop-flags "$OUT" "DRY_RUN slot"
assert_contains dry-run-drop-flags "$OUT" "DRY_RUN subscription"
assert_no_path dry-run-drop-flags "$STUB_LOG"
check_ok dry-run-with-conninfo-unused "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --dry-run --target-psql /nonexistent/psql
assert_not_contains dry-run-with-conninfo-unused "$OUT" "$SECRET"

new_case dryrun-subs-only-plan
check_ok dry-run-derived-slot "$CLEANUP" --plan "$PLAN_SUBS_ONLY" --drop-slots --dry-run
assert_contains dry-run-derived-slot "$OUT" "slots=0 subscriptions=1 publisher_slots=1"
assert_contains dry-run-derived-slot "$OUT" "DRY_RUN slot name=w202_sub_slot origin=subscription"
check_ok dry-run-slots-only-plan "$CLEANUP" --plan "$PLAN_SLOTS_ONLY" --mode subscriptions --dry-run
assert_contains dry-run-slots-only-plan "$OUT" "subscriptions=0"
assert_not_contains dry-run-slots-only-plan "$OUT" "DRY_RUN subscription"

# --- Strict plan parser -----------------------------------------------------

new_case plan-format
{ printf 'format=pgrust-migration-replication-plan-v2\n'; printf '%s\n' "$SLOT_PHYS"; } > "$CASE_DIR/wrong.txt"; chmod 600 "$CASE_DIR/wrong.txt"
check_fail_substr plan-wrong-format "unsupported format" "$CLEANUP" --plan "$CASE_DIR/wrong.txt" --drop-slots --check
{ printf '# comment first\n'; printf 'format=pgrust-migration-replication-plan-v1\n'; } > "$CASE_DIR/comment-first.txt"; chmod 600 "$CASE_DIR/comment-first.txt"
check_fail_substr plan-format-not-first "missing required format" "$CLEANUP" --plan "$CASE_DIR/comment-first.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nformat=pgrust-migration-replication-plan-v1\n' > "$CASE_DIR/dup-format.txt"; chmod 600 "$CASE_DIR/dup-format.txt"
check_fail_substr plan-duplicate-format "duplicate header field 'format'" "$CLEANUP" --plan "$CASE_DIR/dup-format.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nbogus=1\n' > "$CASE_DIR/unknown-hdr.txt"; chmod 600 "$CASE_DIR/unknown-hdr.txt"
check_fail_substr plan-unknown-header "unexpected header field 'bogus'" "$CLEANUP" --plan "$CASE_DIR/unknown-hdr.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\n\n' > "$CASE_DIR/blank.txt"; chmod 600 "$CASE_DIR/blank.txt"
check_fail_substr plan-blank-line "blank lines are not allowed" "$CLEANUP" --plan "$CASE_DIR/blank.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nscript=logical_upgrade.sh\r\n' > "$CASE_DIR/cr.txt"; chmod 600 "$CASE_DIR/cr.txt"
check_fail_substr plan-cr-char "CR characters are not allowed" "$CLEANUP" --plan "$CASE_DIR/cr.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\ngarbage-line\n' > "$CASE_DIR/garbage.txt"; chmod 600 "$CASE_DIR/garbage.txt"
check_fail_substr plan-garbage-line "malformed or unknown plan line" "$CLEANUP" --plan "$CASE_DIR/garbage.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical\n' > "$CASE_DIR/short-slot.txt"; chmod 600 "$CASE_DIR/short-slot.txt"
check_fail_substr plan-malformed-slot "malformed slot entry" "$CLEANUP" --plan "$CASE_DIR/short-slot.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required;extra=1\n' > "$CASE_DIR/extra-slot.txt"; chmod 600 "$CASE_DIR/extra-slot.txt"
check_fail_substr plan-slot-extra-field "malformed slot entry" "$CLEANUP" --plan "$CASE_DIR/extra-slot.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=physical;database=;plugin=;bogus=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/renamed-field.txt"; chmod 600 "$CASE_DIR/renamed-field.txt"
check_fail_substr plan-slot-unexpected-field "unexpected slot field" "$CLEANUP" --plan "$CASE_DIR/renamed-field.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslot=name=x;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\nslot=name=x;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/dup-slot.txt"; chmod 600 "$CASE_DIR/dup-slot.txt"
check_fail_substr plan-duplicate-slot "duplicate slot entry 'x'" "$CLEANUP" --plan "$CASE_DIR/dup-slot.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nsubscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required\nsubscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl2;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required\n' > "$CASE_DIR/dup-sub.txt"; chmod 600 "$CASE_DIR/dup-sub.txt"
check_fail_substr plan-duplicate-subscription "duplicate subscription 'appdb.s'" "$CLEANUP" --plan "$CASE_DIR/dup-sub.txt" --drop-subscriptions --check

new_case plan-slot-semantics
write_plan "$CASE_DIR/temp.txt" 'slot=name=t;type=logical;database=appdb;plugin=test_decoding;temporary=true;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr temp-slot-refused "temporary slot 't' cannot be recreated persistently" "$CLEANUP" --plan "$CASE_DIR/temp.txt" --drop-slots --check
write_plan "$CASE_DIR/badtype.txt" 'slot=name=t;type=weird;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-bad-type "invalid slot type" "$CLEANUP" --plan "$CASE_DIR/badtype.txt" --drop-slots --check
write_plan "$CASE_DIR/migrated.txt" 'slot=name=t;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=true;manual_recreate=required'
check_fail_substr slot-migrated-true "must have migrated=false" "$CLEANUP" --plan "$CASE_DIR/migrated.txt" --drop-slots --check
write_plan "$CASE_DIR/manual.txt" 'slot=name=t;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=false'
check_fail_substr slot-manual-false "must have manual_recreate=required" "$CLEANUP" --plan "$CASE_DIR/manual.txt" --drop-slots --check
write_plan "$CASE_DIR/physdb.txt" 'slot=name=t;type=physical;database=appdb;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr physical-slot-database "physical slot 't' must have an empty database field" "$CLEANUP" --plan "$CASE_DIR/physdb.txt" --drop-slots --check
write_plan "$CASE_DIR/badlsn.txt" 'slot=name=t;type=logical;database=appdb;plugin=test_decoding;temporary=false;active=false;restart_lsn=not-an-lsn;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-bad-lsn "invalid restart_lsn" "$CLEANUP" --plan "$CASE_DIR/badlsn.txt" --drop-slots --check

new_case plan-sub-semantics
write_plan "$CASE_DIR/conn.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=host=127.0.0.1 password=LEAKPLAN;migrated=false;manual_recreate=required'
check_fail_substr plan-non-redacted-conninfo "conninfo must be REDACTED" "$CLEANUP" --plan "$CASE_DIR/conn.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/stream.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=banana;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-bad-stream "invalid stream value" "$CLEANUP" --plan "$CASE_DIR/stream.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/enabled.txt" 'subscription=database=appdb;name=s;owner=o;enabled=maybe;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-bad-enabled "invalid enabled value" "$CLEANUP" --plan "$CASE_DIR/enabled.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/pubs-empty.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-empty-publications "has no publications" "$CLEANUP" --plan "$CASE_DIR/pubs-empty.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/pubs-dup.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p,p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-duplicate-publication "duplicate publication 'p'" "$CLEANUP" --plan "$CASE_DIR/pubs-dup.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/pubs-comma.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p,,q;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr plan-empty-publication-item "invalid publication identifier" "$CLEANUP" --plan "$CASE_DIR/pubs-comma.txt" --drop-subscriptions --check

new_case plan-identifiers
write_plan "$CASE_DIR/slot-inject.txt" "slot=name=x'DROP;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required"
check_fail_substr slot-identifier-injection "invalid slot name identifier" "$CLEANUP" --plan "$CASE_DIR/slot-inject.txt" --drop-slots --check
write_plan "$CASE_DIR/slot-dash.txt" 'slot=name=bad-slot;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr slot-identifier-dash "invalid slot name identifier" "$CLEANUP" --plan "$CASE_DIR/slot-dash.txt" --drop-slots --check
write_plan "$CASE_DIR/sub-inject.txt" 'subscription=database=appdb;name=bad-name;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr subscription-identifier-injection "invalid subscription name identifier" "$CLEANUP" --plan "$CASE_DIR/sub-inject.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/owner-inject.txt" 'subscription=database=appdb;name=s;owner=own-er;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr owner-identifier-injection "invalid subscription owner identifier" "$CLEANUP" --plan "$CASE_DIR/owner-inject.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/db-inject.txt" 'subscription=database=app-db;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr database-identifier-injection "invalid subscription database identifier" "$CLEANUP" --plan "$CASE_DIR/db-inject.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/plugin-inject.txt" 'slot=name=x;type=logical;database=appdb;plugin=test-decoding;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required'
check_fail_substr plugin-identifier-injection "invalid slot plugin identifier" "$CLEANUP" --plan "$CASE_DIR/plugin-inject.txt" --drop-slots --check
write_plan "$CASE_DIR/pub-inject.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=sl;publications=good,bad-pub;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr publication-identifier-injection "invalid publication identifier" "$CLEANUP" --plan "$CASE_DIR/pub-inject.txt" --drop-subscriptions --check
write_plan "$CASE_DIR/slotname-inject.txt" 'subscription=database=appdb;name=s;owner=o;enabled=true;active=false;slotname=bad-slot;publications=p;binary=false;stream=p;conninfo=REDACTED;migrated=false;manual_recreate=required'
check_fail_substr slotname-identifier-injection "invalid subscription slotname identifier" "$CLEANUP" --plan "$CASE_DIR/slotname-inject.txt" --drop-subscriptions --check

new_case plan-consistency
write_plan "$CASE_DIR/count-slot.txt" "$SLOT_PHYS"
check_fail_substr plan-slot-count-mismatch "slots_source_count=2 does not match 1" "$CLEANUP" --plan "$CASE_DIR/count-slot.txt" --drop-slots --check
{ printf '%s\n' "$PLAN_HEADER"; printf '%s\n' "$SLOT_PHYS" "$SLOT_LOG"; } > "$CASE_DIR/count-sub.txt"; chmod 600 "$CASE_DIR/count-sub.txt"
check_fail_substr plan-sub-count-mismatch "subscriptions_source_count=1 does not match 0" "$CLEANUP" --plan "$CASE_DIR/count-sub.txt" --drop-subscriptions --check
printf 'format=pgrust-migration-replication-plan-v1\nslots_source_present=yes\n' > "$CASE_DIR/present-yes.txt"; chmod 600 "$CASE_DIR/present-yes.txt"
check_fail_substr plan-present-yes-empty "slots_source_present=yes contradicts empty slot list" "$CLEANUP" --plan "$CASE_DIR/present-yes.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslots_source_present=no\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/present-no.txt"; chmod 600 "$CASE_DIR/present-no.txt"
check_fail_substr plan-present-no-nonempty "slots_source_present=no contradicts slot entries" "$CLEANUP" --plan "$CASE_DIR/present-no.txt" --drop-slots --check
printf 'format=pgrust-migration-replication-plan-v1\nslot_mode=refuse\nslot=name=x;type=physical;database=;plugin=;temporary=false;active=false;restart_lsn=;confirmed_flush_lsn=;migrated=false;manual_recreate=required\n' > "$CASE_DIR/mode-refuse.txt"; chmod 600 "$CASE_DIR/mode-refuse.txt"
check_fail_substr plan-mode-refuse-nonempty "slot_mode=refuse contradicts slot entries" "$CLEANUP" --plan "$CASE_DIR/mode-refuse.txt" --drop-slots --check

# --- Destructive guards -----------------------------------------------------

new_case apply-no-confirm
seed_slots_default; seed_default_sub
check_fail_substr apply-no-confirm-refused "refusing destructive cleanup --apply without --confirm-cutover" \
    "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_no_path apply-no-confirm-refused "$STUB_LOG"
assert_state_slot_present apply-no-confirm-refused w202_phys_slot
assert_state_sub_present apply-no-confirm-refused appdb w202_sub

new_case apply-no-confirm-report
seed_slots_default; seed_default_sub
check_fail_substr apply-no-confirm-report-fail "without --confirm-cutover" \
    "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_no_path apply-no-confirm-report-fail "$STUB_LOG"
[ -f "$CASE_DIR/report.json" ] || fail apply-no-confirm-report-fail "expected FAIL report"
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail apply-no-confirm-report-fail "report mode not 0600"
assert_contains apply-no-confirm-report-fail "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_not_contains apply-no-confirm-report-fail "$(cat "$CASE_DIR/report.json")" "$SECRET"

new_case apply-missing-psql
seed_slots_default; seed_default_sub
check_fail_substr apply-no-target-psql "target psql is missing or not executable" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql /nonexistent/psql --source-psql "$PSQL_STUB"
check_fail_substr apply-no-source-psql "source psql is missing or not executable" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql /nonexistent/psql
assert_no_path apply-no-target-psql "$STUB_LOG"

new_case apply-connect-fail
seed_slots_default; seed_default_sub
export STUB_FAIL_SELECT1_PORT=55462
check_fail_substr apply-target-connect-fail "cannot connect to target cluster" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --target-port 55462 --source-port 55461 --report-json "$CASE_DIR/report.json"
assert_contains apply-target-connect-fail "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_state_sub_present apply-target-connect-fail appdb w202_sub

new_case apply-connect-fail-source
seed_slots_default; seed_default_sub
export STUB_FAIL_SELECT1_PORT=55461
check_fail_substr apply-source-connect-fail "cannot connect to source publisher cluster" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --target-port 55462 --source-port 55461
assert_state_slot_present apply-source-connect-fail w202_phys_slot

new_case scope-subscriptions-only
seed_slots_default; seed_default_sub
check_ok scope-sub-no-source "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql /nonexistent/psql --target-port 55462 --source-port 55461
log_lacks scope-sub-no-source "port=55461"
log_has scope-sub-no-source "port=55462"
assert_state_slot_present scope-sub-no-source w202_phys_slot
assert_state_sub_absent scope-sub-no-source appdb w202_sub

new_case scope-slots-only
seed_slots_default; seed_default_sub
check_ok scope-slots-no-target "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover \
    --target-psql /nonexistent/psql --source-psql "$PSQL_STUB" --target-port 55462 --source-port 55461
log_lacks scope-slots-no-target "port=55462"
log_has scope-slots-no-target "port=55461"
assert_state_sub_present scope-slots-no-target appdb w202_sub
assert_state_slot_absent scope-slots-no-target w202_phys_slot
log_lacks scope-slots-no-target "FROM pg_subscription"

# --- Subscription cleanup behavior -----------------------------------------

new_case sub-positive
seed_slots_default; seed_default_sub
check_ok sub-drop-enabled "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --target-port 55462 --source-port 55461 \
    --report-json "$CASE_DIR/report.json"
assert_contains sub-drop-enabled "$OUT" "CLEANUP_REPLICATION_PLAN_OK"
assert_contains sub-drop-enabled "$OUT" "subscriptions_planned=1 subscriptions_dropped=1 subscriptions_skipped=0 subscriptions_disabled=1"
assert_contains sub-drop-enabled "$OUT" "mode=subscriptions slots_planned=2 slots_candidates=3"
log_has sub-drop-enabled 'SQL ALTER SUBSCRIPTION "w202_sub" DISABLE;'
log_has sub-drop-enabled 'SQL DROP SUBSCRIPTION "w202_sub";'
log_line_before sub-drop-enabled 'SQL ALTER SUBSCRIPTION "w202_sub" DISABLE;' 'SQL DROP SUBSCRIPTION "w202_sub";'
assert_state_sub_absent sub-drop-enabled appdb w202_sub
[ -f "$CASE_DIR/report.json" ] || fail sub-drop-enabled "missing report"
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail sub-drop-enabled "report mode not 0600"
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains sub-drop-enabled "$REPORT_CONTENT" '"schema": "pgrust-replication-plan-cleanup-report-v1"'
assert_contains sub-drop-enabled "$REPORT_CONTENT" '"status": "PASS"'
assert_contains sub-drop-enabled "$REPORT_CONTENT" '"confirm_cutover": true'
assert_contains sub-drop-enabled "$REPORT_CONTENT" '"subscriptions": {"planned": 1, "dropped": 1, "skipped": 0, "disabled": 1}'
assert_contains sub-drop-enabled "$REPORT_CONTENT" '"status": "dropped"'
assert_not_contains sub-drop-enabled "$REPORT_CONTENT" "$SECRET"
assert_not_contains sub-drop-enabled "$OUT" "$SECRET"
assert_no_tmp_reports sub-drop-enabled "$CASE_DIR"

new_case sub-disabled
seed_slots_default
seed_sub appdb w202_sub app_owner false w202_sub_slot w202_pub false parallel
check_ok sub-drop-disabled "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains sub-drop-disabled "$OUT" "subscriptions_dropped=1 subscriptions_skipped=0 subscriptions_disabled=0"
log_lacks sub-drop-disabled "ALTER SUBSCRIPTION"
log_has sub-drop-disabled 'SQL DROP SUBSCRIPTION "w202_sub";'
assert_contains sub-drop-disabled "$(cat "$CASE_DIR/report.json")" '"was_enabled": false'
assert_state_sub_absent sub-drop-disabled appdb w202_sub

new_case sub-missing
seed_slots_default
check_ok sub-drop-missing "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains sub-drop-missing "$OUT" "subscriptions_dropped=0 subscriptions_skipped=1"
assert_contains sub-drop-missing "$OUT" "skipped subscription database=appdb name=w202_sub (missing on target; idempotent)"
log_lacks sub-drop-missing "ALTER SUBSCRIPTION"
log_lacks sub-drop-missing "DROP SUBSCRIPTION"
assert_contains sub-drop-missing "$(cat "$CASE_DIR/report.json")" '"status": "PASS"'
assert_contains sub-drop-missing "$(cat "$CASE_DIR/report.json")" '"status": "skipped_missing"'

new_case sub-missing-db
seed_slots_default; seed_default_sub
export STUB_DATABASES="postgres"
check_fail_substr sub-missing-database "target database 'appdb' does not exist" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
log_lacks sub-missing-database "ALTER SUBSCRIPTION"
log_lacks sub-missing-database "DROP SUBSCRIPTION"
assert_state_sub_present sub-missing-database appdb w202_sub

new_case sub-mismatch-owner
seed_slots_default; seed_sub appdb w202_sub other_owner true w202_sub_slot w202_pub false parallel
check_fail_substr sub-owner-mismatch "mismatches plan attributes: owner" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_sub_present sub-owner-mismatch appdb w202_sub
log_lacks sub-owner-mismatch "DROP SUBSCRIPTION"

new_case sub-mismatch-slotname
seed_slots_default; seed_sub appdb w202_sub app_owner true other_slot w202_pub false parallel
check_fail_substr sub-slotname-mismatch "mismatches plan attributes: slotname" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"

new_case sub-mismatch-pubs
seed_slots_default; seed_sub appdb w202_sub app_owner true w202_sub_slot other_pub false parallel
check_fail_substr sub-pubs-mismatch "mismatches plan attributes: publications" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"

new_case sub-mismatch-binary
seed_slots_default; seed_sub appdb w202_sub app_owner true w202_sub_slot w202_pub true parallel
check_fail_substr sub-binary-mismatch "mismatches plan attributes: binary" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"

new_case sub-mismatch-stream
seed_slots_default; seed_sub appdb w202_sub app_owner true w202_sub_slot w202_pub false on
check_fail_substr sub-stream-mismatch "mismatches plan attributes: stream" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"

new_case sub-active
seed_slots_default; seed_default_sub; seed_workers appdb w202_sub "1234"
check_fail_substr sub-active-refused "refusing to drop active/busy subscription 'appdb.w202_sub': workers=1234" \
    "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_state_sub_present sub-active-refused appdb w202_sub
log_lacks sub-active-refused "ALTER SUBSCRIPTION"
log_lacks sub-active-refused "DROP SUBSCRIPTION"
assert_contains sub-active-refused "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_not_contains sub-active-refused "$(cat "$CASE_DIR/report.json")" "$SECRET"

new_case sub-active-txns
seed_slots_default; seed_default_sub; seed_txns appdb 2
check_fail_substr sub-active-txns-refused "active_transactions=2" \
    "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_sub_present sub-active-txns-refused appdb w202_sub
log_lacks sub-active-txns-refused "DROP SUBSCRIPTION"

new_case sub-active-wait-timeout
seed_slots_default; seed_default_sub; seed_workers appdb w202_sub "1234"
check_fail_substr sub-active-wait-timeout "timed out after 1s waiting for subscription 'appdb.w202_sub' to become idle: workers=1234" \
    "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --wait-timeout 1 --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_sub_present sub-active-wait-timeout appdb w202_sub
log_lacks sub-active-wait-timeout "DROP SUBSCRIPTION"

new_case sub-active-waits-clears
seed_slots_default; seed_default_sub; seed_workers appdb w202_sub "1234"
export STUB_CLEAR_WORKERS_AFTER=2
check_ok sub-active-waits-clears "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --wait-timeout 5 --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains sub-active-waits-clears "$OUT" "subscriptions_dropped=1"
assert_state_sub_absent sub-active-waits-clears appdb w202_sub
log_has sub-active-waits-clears 'SQL DROP SUBSCRIPTION "w202_sub";'

new_case sub-workers-query-fail
seed_slots_default; seed_default_sub
export STUB_WORKERS_FAIL_SUB=w202_sub
check_fail_substr sub-workers-query-fail "failed to query target workers for subscription 'appdb.w202_sub'" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_contains sub-workers-query-fail "$OUT" "pg_stat_subscription"
log_lacks sub-workers-query-fail "DROP SUBSCRIPTION"

new_case sub-txns-query-fail
seed_slots_default; seed_default_sub
export STUB_ACTIVE_TXNS_FAIL_DB=appdb
check_fail_substr sub-txns-query-fail "failed to query active transactions in target database 'appdb'" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_contains sub-txns-query-fail "$OUT" "xact_start"
log_lacks sub-txns-query-fail "DROP SUBSCRIPTION"

new_case sub-drop-fail
seed_slots_default; seed_default_sub
export STUB_FAIL_DROP_SUB=1 STUB_ECHO_ERROR_PASSWORD=1
check_fail_substr sub-drop-fail-report "drop subscription 'appdb.w202_sub' failed" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains sub-drop-fail-report "$OUT" "password=REDACTED"
assert_contains sub-drop-fail-report "$OUT" "disabled subscription database=appdb name=w202_sub"
assert_state_sub_present sub-drop-fail-report appdb w202_sub
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail sub-drop-fail-report "report mode not 0600"
assert_contains sub-drop-fail-report "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_not_contains sub-drop-fail-report "$(cat "$CASE_DIR/report.json")" "$SECRET"
assert_not_contains sub-drop-fail-report "$OUT" "$SECRET"

new_case sub-alter-fail
seed_slots_default; seed_default_sub
export STUB_FAIL_ALTER_SUB=1
check_fail_substr sub-alter-fail "disable subscription 'appdb.w202_sub' failed" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_state_sub_present sub-alter-fail appdb w202_sub
log_lacks sub-alter-fail "DROP SUBSCRIPTION"
assert_contains sub-alter-fail "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

new_case sub-verify-fail
seed_slots_default; seed_default_sub
export STUB_DROP_SUB_KEEP=1
check_fail_substr sub-verify-fail "verification failed: target subscription 'appdb.w202_sub' still exists after cleanup" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_state_sub_present sub-verify-fail appdb w202_sub
assert_contains sub-verify-fail "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'

# --- Publisher slot cleanup behavior ----------------------------------------

new_case slots-positive
seed_slots_default; seed_default_sub
check_ok slots-drop-all "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --source-port 55461 --report-json "$CASE_DIR/report.json"
assert_contains slots-drop-all "$OUT" "CLEANUP_REPLICATION_PLAN_OK"
assert_contains slots-drop-all "$OUT" "slots_planned=2 slots_candidates=3 slots_dropped=3 slots_skipped=0"
log_has slots-drop-all "SQL SELECT pg_drop_replication_slot('w202_phys_slot');"
log_has slots-drop-all "SQL SELECT pg_drop_replication_slot('w202_log_slot');"
log_has slots-drop-all "SQL SELECT pg_drop_replication_slot('w202_sub_slot');"
log_lacks slots-drop-all "ALTER SUBSCRIPTION"
log_lacks slots-drop-all "DROP SUBSCRIPTION"
assert_state_slot_absent slots-drop-all w202_phys_slot
assert_state_slot_absent slots-drop-all w202_log_slot
assert_state_slot_absent slots-drop-all w202_sub_slot
assert_state_sub_present slots-drop-all appdb w202_sub
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail slots-drop-all "report mode not 0600"
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains slots-drop-all "$REPORT_CONTENT" '"slots": {"planned": 2, "candidates": 3, "dropped": 3, "skipped": 0}'
assert_contains slots-drop-all "$REPORT_CONTENT" '"origin": "subscription"'
assert_contains slots-drop-all "$REPORT_CONTENT" '"status": "dropped"'
assert_not_contains slots-drop-all "$REPORT_CONTENT" "$SECRET"
assert_no_tmp_reports slots-drop-all "$CASE_DIR"

new_case slots-missing
seed_slots_empty; seed_default_sub
check_ok slots-missing-skip "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains slots-missing-skip "$OUT" "slots_dropped=0 slots_skipped=3"
log_lacks slots-missing-skip "pg_drop_replication_slot"
assert_contains slots-missing-skip "$(cat "$CASE_DIR/report.json")" '"status": "PASS"'
assert_contains slots-missing-skip "$(cat "$CASE_DIR/report.json")" '"status": "skipped_missing"'

new_case slots-active
seed_slots_default; seed_default_sub; seed_slots_active w202_sub_slot 4321
check_fail_substr slots-active-refused "refusing to drop active source replication slot 'w202_sub_slot' (active=true active_pid=4321" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_state_slot_present slots-active-refused w202_phys_slot
assert_state_slot_present slots-active-refused w202_log_slot
assert_state_slot_present slots-active-refused w202_sub_slot
log_lacks slots-active-refused "pg_drop_replication_slot"
assert_contains slots-active-refused "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_not_contains slots-active-refused "$(cat "$CASE_DIR/report.json")" "$SECRET"

new_case slots-active-wait-timeout
seed_slots_default; seed_default_sub; seed_slots_active w202_sub_slot 4321
check_fail_substr slots-active-wait-timeout "timed out after 1s waiting for source replication slot 'w202_sub_slot' to become inactive: active=true active_pid=4321" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --wait-timeout 1 --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_slot_present slots-active-wait-timeout w202_phys_slot
assert_state_slot_present slots-active-wait-timeout w202_sub_slot
log_lacks slots-active-wait-timeout "pg_drop_replication_slot"

new_case slots-active-waits-clears
seed_slots_default; seed_default_sub; seed_slots_active w202_sub_slot 4321
export STUB_CLEAR_ACTIVE_AFTER=2
check_ok slots-active-waits-clears "$CLEANUP" --plan "$PLAN_OK" --mode slots --wait-timeout 5 --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains slots-active-waits-clears "$OUT" "slots_dropped=3"
assert_state_slot_absent slots-active-waits-clears w202_phys_slot
assert_state_slot_absent slots-active-waits-clears w202_sub_slot

new_case slots-mismatch
seed_slots_default; seed_default_sub
# Replace logical slot with mismatched plugin.
SLOTS_TMP="$CASE_DIR/slots.new"
awk -F'|' '$1 == "w202_log_slot" { print $1"|"$2"|"$3"|wrong_plugin|"$5"|"$6"|"$7; next } { print }' "$STUB_STATE_DIR/slots" > "$SLOTS_TMP"
mv "$SLOTS_TMP" "$STUB_STATE_DIR/slots"
check_fail_substr slots-plugin-mismatch "existing source replication slot 'w202_log_slot' mismatches plan" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_contains slots-plugin-mismatch "$OUT" "plugin=wrong_plugin"
assert_contains slots-plugin-mismatch "$OUT" "plugin=test_decoding"
assert_state_slot_present slots-plugin-mismatch w202_phys_slot
assert_state_slot_present slots-plugin-mismatch w202_log_slot
log_lacks slots-plugin-mismatch "pg_drop_replication_slot"

new_case slots-mismatch-type
seed_slots_default; seed_default_sub
SLOTS_TMP="$CASE_DIR/slots.new"
awk -F'|' '$1 == "w202_sub_slot" { print $1"|physical|"$3"|"$4"|"$5"|"$6"|"$7; next } { print }' "$STUB_STATE_DIR/slots" > "$SLOTS_TMP"
mv "$SLOTS_TMP" "$STUB_STATE_DIR/slots"
check_fail_substr slots-derived-type-mismatch "existing source subscription slot 'w202_sub_slot' is type 'physical' (expected logical)" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
log_lacks slots-derived-type-mismatch "pg_drop_replication_slot"

new_case slots-temporary
seed_slots_default; seed_default_sub
SLOTS_TMP="$CASE_DIR/slots.new"
awk -F'|' '$1 == "w202_phys_slot" { print $1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6 "|true"; next } { print }' "$STUB_STATE_DIR/slots" > "$SLOTS_TMP"
mv "$SLOTS_TMP" "$STUB_STATE_DIR/slots"
check_fail_substr slots-temporary-refused "refusing to drop temporary source replication slot 'w202_phys_slot'" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
log_lacks slots-temporary-refused "pg_drop_replication_slot"
assert_state_slot_present slots-temporary-refused w202_log_slot

new_case slots-query-fail
seed_slots_default; seed_default_sub
export STUB_SLOT_QUERY_FAIL=w202_log_slot
check_fail_substr slots-query-fail "failed to inspect source replication slot 'w202_log_slot'" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
log_lacks slots-query-fail "pg_drop_replication_slot"

new_case slots-drop-fail
seed_slots_default; seed_default_sub
export STUB_FAIL_DROP_SLOT=1 STUB_ECHO_ERROR_PASSWORD=1
check_fail_substr slots-drop-fail-report "drop replication slot 'w202_phys_slot' failed" \
    "$CLEANUP" --plan "$PLAN_OK" --mode slots --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains slots-drop-fail-report "$OUT" "password=REDACTED"
assert_state_slot_present slots-drop-fail-report w202_phys_slot
[ "$(file_mode "$CASE_DIR/report.json")" = "600" ] || fail slots-drop-fail-report "report mode not 0600"
assert_contains slots-drop-fail-report "$(cat "$CASE_DIR/report.json")" '"status": "FAIL"'
assert_not_contains slots-drop-fail-report "$(cat "$CASE_DIR/report.json")" "$SECRET"
assert_not_contains slots-drop-fail-report "$OUT" "$SECRET"

# --- mode all ordering / DROP SUBSCRIPTION auto-drops slot ------------------

new_case all-no-auto-drop
seed_slots_default; seed_default_sub
check_ok all-drop-sub-then-slots "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains all-drop-sub-then-slots "$OUT" "subscriptions_dropped=1"
assert_contains all-drop-sub-then-slots "$OUT" "slots_dropped=3 slots_skipped=0"
log_line_before all-drop-sub-then-slots 'SQL DROP SUBSCRIPTION "w202_sub";' "SQL SELECT pg_drop_replication_slot('w202_phys_slot');"
assert_state_sub_absent all-drop-sub-then-slots appdb w202_sub
assert_state_slot_absent all-drop-sub-then-slots w202_phys_slot
assert_state_slot_absent all-drop-sub-then-slots w202_log_slot
assert_state_slot_absent all-drop-sub-then-slots w202_sub_slot
assert_contains all-drop-sub-then-slots "$(cat "$CASE_DIR/report.json")" '"status": "PASS"'

new_case all-auto-drop
seed_slots_default; seed_default_sub
export STUB_DROP_SUB_AUTO_DROPS_SLOT=1
check_ok all-drop-sub-auto-removes-slot "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains all-drop-sub-auto-removes-slot "$OUT" "subscriptions_dropped=1"
assert_contains all-drop-sub-auto-removes-slot "$OUT" "slots_dropped=2 slots_skipped=1"
assert_contains all-drop-sub-auto-removes-slot "$OUT" "skipped slot name=w202_sub_slot origin=subscription (already absent after subscription drop; idempotent)"
log_lacks all-drop-sub-auto-removes-slot "pg_drop_replication_slot('w202_sub_slot')"
assert_state_slot_absent all-drop-sub-auto-removes-slot w202_sub_slot
assert_state_slot_absent all-drop-sub-auto-removes-slot w202_phys_slot
assert_state_slot_absent all-drop-sub-auto-removes-slot w202_log_slot
assert_state_sub_absent all-drop-sub-auto-removes-slot appdb w202_sub
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains all-drop-sub-auto-removes-slot "$REPORT_CONTENT" '"slots": {"planned": 2, "candidates": 3, "dropped": 2, "skipped": 1}'
assert_contains all-drop-sub-auto-removes-slot "$REPORT_CONTENT" '"status": "skipped_absent_after_subscription_drop"'

new_case sub-catalog-stream-char-p
seed_slots_default
# PG18/pgrust pg_subscription.substream is a "char": 'p' for parallel.
seed_sub appdb w202_sub app_owner true w202_sub_slot w202_pub false p
check_ok sub-catalog-stream-p "$CLEANUP" --plan "$PLAN_OK" --mode subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains sub-catalog-stream-p "$OUT" "subscriptions_dropped=1 subscriptions_skipped=0 subscriptions_disabled=1"
assert_state_sub_absent sub-catalog-stream-p appdb w202_sub
log_has sub-catalog-stream-p 'SQL ALTER SUBSCRIPTION "w202_sub" DISABLE;'
log_has sub-catalog-stream-p 'SQL DROP SUBSCRIPTION "w202_sub";'
assert_contains sub-catalog-stream-p "$(cat "$CASE_DIR/report.json")" '"status": "PASS"'

new_case pgrust-disabled-auto-drop-all
seed_slots_default
# Post-cutover pgrust 0.4 TLS/SCRAM target shape: subscription already
# disabled, pg_subscription substream char 'p', DROP SUBSCRIPTION auto-drops
# its publisher slot through stored TLS conninfo; official PG18 psql + libpq
# TLS/SCRAM env are used for both sides (pgrust bundled psql lacks client TLS).
seed_sub appdb w202_sub app_owner false w202_sub_slot w202_pub false p
export STUB_DROP_SUB_AUTO_DROPS_SLOT=1 STUB_LOG_ENV=1 \
    PGSSLMODE=verify-full PGSSLROOTCERT="$CASE_DIR/ca.crt" \
    PGPASSFILE="$CASE_DIR/pgpass" PGPASSWORD="$ENV_SECRET"
check_ok pgrust-disabled-auto-drop "$CLEANUP" --plan "$PLAN_OK" --mode all --wait-timeout 30 --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --target-host localhost --target-port 55912 --target-user app_owner \
    --source-psql "$PSQL_STUB" --source-host localhost --source-port 55911 --source-user app_owner \
    --report-json "$CASE_DIR/report.json"
assert_contains pgrust-disabled-auto-drop "$OUT" "CLEANUP_REPLICATION_PLAN_OK"
assert_contains pgrust-disabled-auto-drop "$OUT" "subscriptions_dropped=1 subscriptions_skipped=0 subscriptions_disabled=0"
assert_contains pgrust-disabled-auto-drop "$OUT" "slots_dropped=2 slots_skipped=1"
assert_contains pgrust-disabled-auto-drop "$OUT" "skipped slot name=w202_sub_slot origin=subscription (already absent after subscription drop; idempotent)"
log_lacks pgrust-disabled-auto-drop "ALTER SUBSCRIPTION"
log_has pgrust-disabled-auto-drop 'SQL DROP SUBSCRIPTION "w202_sub";'
log_lacks pgrust-disabled-auto-drop "pg_drop_replication_slot('w202_sub_slot')"
log_has pgrust-disabled-auto-drop "INVOCATION db=postgres port=55912 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h localhost -p 55912 -U app_owner"
log_has pgrust-disabled-auto-drop "INVOCATION db=postgres port=55911 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h localhost -p 55911 -U app_owner"
log_has pgrust-disabled-auto-drop "ENV sslmode=verify-full sslrootcert=$CASE_DIR/ca.crt pgpassfile_set=yes pgpassword_set=yes"
assert_state_sub_absent pgrust-disabled-auto-drop appdb w202_sub
assert_state_slot_absent pgrust-disabled-auto-drop w202_phys_slot
assert_state_slot_absent pgrust-disabled-auto-drop w202_log_slot
assert_state_slot_absent pgrust-disabled-auto-drop w202_sub_slot
REPORT_CONTENT=$(cat "$CASE_DIR/report.json")
assert_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" '"status": "PASS"'
assert_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" '"was_enabled": false'
assert_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" '"subscriptions": {"planned": 1, "dropped": 1, "skipped": 0, "disabled": 0}'
assert_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" '"slots": {"planned": 2, "candidates": 3, "dropped": 2, "skipped": 1}'
assert_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" '"status": "skipped_absent_after_subscription_drop"'
assert_not_contains pgrust-disabled-auto-drop "$OUT" "$ENV_SECRET"
assert_not_contains pgrust-disabled-auto-drop "$REPORT_CONTENT" "$ENV_SECRET"
assert_no_tmp_reports pgrust-disabled-auto-drop "$CASE_DIR"

new_case all-idempotent-rerun
seed_slots_empty
check_ok all-idempotent-rerun "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.json"
assert_contains all-idempotent-rerun "$OUT" "subscriptions_dropped=0 subscriptions_skipped=1"
assert_contains all-idempotent-rerun "$OUT" "slots_dropped=0 slots_skipped=3"
log_lacks all-idempotent-rerun "ALTER SUBSCRIPTION"
log_lacks all-idempotent-rerun "DROP SUBSCRIPTION"
log_lacks all-idempotent-rerun "pg_drop_replication_slot"
assert_contains all-idempotent-rerun "$(cat "$CASE_DIR/report.json")" '"dropped": 0'
assert_contains all-idempotent-rerun "$(cat "$CASE_DIR/report.json")" '"skipped": 4'

new_case all-active-sub-no-slot-mutation
seed_slots_default; seed_default_sub; seed_workers appdb w202_sub "1234"
check_fail_substr all-active-preflight-no-mutation "refusing to drop active/busy subscription" \
    "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_slot_present all-active-preflight-no-mutation w202_phys_slot
assert_state_slot_present all-active-preflight-no-mutation w202_sub_slot
assert_state_sub_present all-active-preflight-no-mutation appdb w202_sub
log_lacks all-active-preflight-no-mutation "pg_drop_replication_slot"
log_lacks all-active-preflight-no-mutation "DROP SUBSCRIPTION"

new_case all-active-slot-no-sub-mutation
seed_slots_default; seed_default_sub; seed_slots_active w202_sub_slot 777; seed_workers appdb w202_sub ""
check_fail_substr all-active-slot-preflight "refusing to drop active source replication slot 'w202_sub_slot'" \
    "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
assert_state_sub_present all-active-slot-preflight appdb w202_sub
assert_state_slot_present all-active-slot-preflight w202_log_slot
assert_state_slot_present all-active-slot-preflight w202_sub_slot
log_lacks all-active-slot-preflight "ALTER SUBSCRIPTION"
log_lacks all-active-slot-preflight "DROP SUBSCRIPTION"
log_lacks all-active-slot-preflight "pg_drop_replication_slot"

# --- Report path security ---------------------------------------------------

new_case report-path
seed_slots_default; seed_default_sub
printf 'sentinel\n' > "$CASE_DIR/real.json"; chmod 600 "$CASE_DIR/real.json"
ln -s "$CASE_DIR/real.json" "$CASE_DIR/report.link"
check_fail_substr report-symlink-refused "refusing symlink --report-json path" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/report.link"
mkdir -p "$CASE_DIR/repdir"
check_fail_substr report-nonregular-refused "is not a regular file" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/repdir"
check_fail_substr report-parent-missing "parent directory does not exist" \
    "$CLEANUP" --plan "$PLAN_OK" --drop-slots --apply --confirm-cutover --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB" --report-json "$CASE_DIR/no/such/report.json"
assert_state_slot_present report-symlink-refused w202_phys_slot
log_lacks report-symlink-refused "pg_drop_replication_slot"

# --- Connection args / TLS env pass-through / secret hygiene ----------------

new_case env-args
seed_slots_default; seed_default_sub
export STUB_LOG_ENV=1 PGSSLMODE=verify-full PGSSLROOTCERT="$CASE_DIR/ca.crt" PGPASSFILE="$CASE_DIR/pgpass" PGPASSWORD="$ENV_SECRET"
check_ok env-psql-args "$CLEANUP" --plan "$PLAN_OK" --drop-subscriptions --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --target-host 127.0.0.1 --target-port 55462 --target-user app_owner \
    --source-psql "$PSQL_STUB" --source-port 55461 --report-json "$CASE_DIR/report.json"
assert_not_contains env-psql-args "$OUT" "$ENV_SECRET"
assert_not_contains env-psql-args "$(cat "$CASE_DIR/report.json")" "$ENV_SECRET"
log_has env-psql-args "INVOCATION db=postgres port=55462 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 55462 -U app_owner"
log_has env-psql-args "ENV sslmode=verify-full sslrootcert=$CASE_DIR/ca.crt pgpassfile_set=yes pgpassword_set=yes"
log_lacks env-psql-args "password=$ENV_SECRET"

new_case source-target-args
seed_slots_default; seed_default_sub
check_ok separate-source-target-args "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --target-host target.local --target-port 55462 --target-user target_user \
    --source-psql "$PSQL_STUB" --source-host source.local --source-port 55461 --source-user source_user
log_has separate-source-target-args "INVOCATION db=postgres port=55462 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h target.local -p 55462 -U target_user"
log_has separate-source-target-args "INVOCATION db=postgres port=55461 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h source.local -p 55461 -U source_user"
log_has separate-source-target-args 'SQL DROP SUBSCRIPTION "w202_sub";'
log_has separate-source-target-args "SQL SELECT pg_drop_replication_slot('w202_phys_slot');"

new_case sockets
seed_slots_default; seed_default_sub
check_ok socket-args "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --target-socket "$CASE_DIR/tgtsock" --target-port 55462 --target-user tgt \
    --source-psql "$PSQL_STUB" --source-socket "$CASE_DIR/srcsock" --source-port 55461 --source-user src
log_has socket-args "INVOCATION db=postgres port=55462 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h $CASE_DIR/tgtsock -p 55462 -U tgt"
log_has socket-args "INVOCATION db=postgres port=55461 args=-X -q -w -A -t -v ON_ERROR_STOP=1 -h $CASE_DIR/srcsock -p 55461 -U src"

new_case sql-quoting
seed_slots_default; seed_default_sub
check_ok sql-quoted-identifiers "$CLEANUP" --plan "$PLAN_OK" --mode all --apply --confirm-cutover \
    --target-psql "$PSQL_STUB" --source-psql "$PSQL_STUB"
log_has sql-quoted-identifiers 'SQL ALTER SUBSCRIPTION "w202_sub" DISABLE;'
log_has sql-quoted-identifiers 'SQL DROP SUBSCRIPTION "w202_sub";'
log_has sql-quoted-identifiers "SQL SELECT pg_drop_replication_slot('w202_phys_slot');"

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
