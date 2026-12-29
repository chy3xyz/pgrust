#!/bin/bash
# Offline tests for pgrust HA external fencing provider adapters (W252).
#
# Uses local fake curl/ipmitool/ssh stubs on PATH or via absolute tool paths,
# temp dirs, and canary secrets. No real BMC/Redfish/IPMI/SSH host, network,
# Docker, or python3 is required (bash 3.2+ and Perl core JSON::PP).
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PROVIDER_REDFISH="$SCRIPT_DIR/fence_provider_redfish.sh"
PROVIDER_IPMI="$SCRIPT_DIR/fence_provider_ipmi.sh"
PROVIDER_SSH="$SCRIPT_DIR/fence_provider_ssh.sh"
LIB="$SCRIPT_DIR/fence_provider_lib.sh"
FIX_CURL="$SCRIPT_DIR/fixtures/fake_curl.sh"
FIX_IPMI="$SCRIPT_DIR/fixtures/fake_ipmitool.sh"
FIX_SSH="$SCRIPT_DIR/fixtures/fake_ssh.sh"
EXAMPLE_JSON="$SCRIPT_DIR/fence-providers.example.json"
EXAMPLE_CONF="$SCRIPT_DIR/fence-providers.example.conf"

usage() {
    cat <<'EOF'
Usage: test_fence_providers.sh [--help]

Run offline tests for scripts/ha/fence_provider_{redfish,ipmi,ssh}.sh using
fake curl/ipmitool/ssh stubs. No real hardware, network, or Docker required.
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

for f in "$PROVIDER_REDFISH" "$PROVIDER_IPMI" "$PROVIDER_SSH" "$LIB" \
    "$FIX_CURL" "$FIX_IPMI" "$FIX_SSH" "$EXAMPLE_JSON" "$EXAMPLE_CONF"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing required file: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-fence-test.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)
# shellcheck disable=SC2329
cleanup_tmp() {
    set +e
    rm -rf -- "$TMPROOT"
}
trap cleanup_tmp EXIT HUP INT TERM
umask 077

BINDIR="$TMPROOT/bin"
CFGDIR="$TMPROOT/cfg"
SECRETDIR="$TMPROOT/secret"
LOGDIR="$TMPROOT/logs"
OUTDIR="$TMPROOT/out"
STATEDIR="$TMPROOT/state"
mkdir -p "$BINDIR" "$CFGDIR" "$SECRETDIR" "$LOGDIR" "$OUTDIR" "$STATEDIR"

cp "$FIX_CURL" "$BINDIR/curl"
cp "$FIX_IPMI" "$BINDIR/ipmitool"
cp "$FIX_SSH" "$BINDIR/ssh"
chmod 755 "$BINDIR/curl" "$BINDIR/ipmitool" "$BINDIR/ssh"

PATH="$BINDIR:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

CANARY_PASSWORD='pgrust-FENCE-secret-W252-"quote:colon\slash'
CANARY_KEY='CANARY_KEY_W252_DO_NOT_LEAK'

PWFILE="$SECRETDIR/redfish-password"
IPMI_PWFILE="$SECRETDIR/ipmi-password"
IDENTITY="$SECRETDIR/ssh-identity"
KNOWN_HOSTS="$SECRETDIR/known_hosts"
CAFILE="$SECRETDIR/redfish-ca.crt"

printf '%s\n' "$CANARY_PASSWORD" > "$PWFILE"
chmod 600 "$PWFILE"
printf '%s\n' "$CANARY_PASSWORD" > "$IPMI_PWFILE"
chmod 600 "$IPMI_PWFILE"
{
    printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----'
    printf '%s\n' "$CANARY_KEY"
    printf '%s\n' '-----END OPENSSH PRIVATE KEY-----'
} > "$IDENTITY"
chmod 600 "$IDENTITY"
{
    printf '%s\n' '-----BEGIN CERTIFICATE-----'
    printf '%s\n' 'DUMMY_CA_W252_NOT_A_REAL_CERT'
    printf '%s\n' '-----END CERTIFICATE-----'
} > "$CAFILE"
chmod 644 "$CAFILE"
printf '%s\n' 'node1.example.invalid ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUMMY' > "$KNOWN_HOSTS"
chmod 600 "$KNOWN_HOSTS"

FAKE_CURL_LOG="$LOGDIR/fake-curl.log"
FAKE_IPMI_LOG="$LOGDIR/fake-ipmitool.log"
FAKE_SSH_LOG="$LOGDIR/fake-ssh.log"
FAKE_CURL_COUNTER="$STATEDIR/curl.counter"
FAKE_CURL_STATE_FILE="$STATEDIR/curl.state"
FAKE_IPMI_COUNTER="$STATEDIR/ipmi.counter"
FAKE_IPMI_STATE_FILE="$STATEDIR/ipmi.state"
FAKE_SSH_COUNTER="$STATEDIR/ssh.counter"
FAKE_SSH_STATE_FILE="$STATEDIR/ssh.state"
: > "$FAKE_CURL_LOG"
: > "$FAKE_IPMI_LOG"
: > "$FAKE_SSH_LOG"
export FAKE_CURL_LOG FAKE_IPMI_LOG FAKE_SSH_LOG
export FAKE_CURL_COUNTER FAKE_CURL_STATE_FILE
export FAKE_IPMI_COUNTER FAKE_IPMI_STATE_FILE
export FAKE_SSH_COUNTER FAKE_SSH_STATE_FILE

# Supervisor contract env (overridden per negative test).
PGRUST_FENCE_NODE=node-1
PGRUST_FENCE_CLUSTER=cluster-a
PGRUST_FENCE_TERM=10
PGRUST_FENCE_NEW_TERM=11
PGRUST_FENCE_REASON=failover
export PGRUST_FENCE_NODE PGRUST_FENCE_CLUSTER PGRUST_FENCE_TERM
export PGRUST_FENCE_NEW_TERM PGRUST_FENCE_REASON

# --- config fixtures --------------------------------------------------------

cat > "$CFGDIR/redfish.json" <<EOF
{
  "schema": "pgrust-ha-fencing-providers-v1",
  "providers": {
    "redfish": {
      "username": "fence-bot",
      "password_file": "$PWFILE",
      "ca_file": "$CAFILE",
      "insecure_tls": false,
      "reset_type": "ForceOff",
      "request_timeout_seconds": 1,
      "verify_timeout_seconds": 2,
      "poll_interval_seconds": 1,
      "clusters": {
        "cluster-a": {
          "nodes": {
            "node-1": {
              "endpoint": "https://bmc1.example.invalid",
              "system_id": "/redfish/v1/Systems/1"
            }
          }
        }
      }
    }
  }
}
EOF

sed 's/"reset_type": "ForceOff"/"reset_type": "PowerOff"/' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_poweroff.json"
sed -e 's/"insecure_tls": false/"insecure_tls": true/' \
    -e '/"ca_file":/d' "$CFGDIR/redfish.json" > "$CFGDIR/redfish_insecure.json"
sed '/"ca_file":/d' "$CFGDIR/redfish.json" > "$CFGDIR/redfish_no_ca.json"
awk '{print} /"username": "fence-bot",/ {print "      \"curl_bin\": \"missing-curl-w252-tool\","}' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_missing_tool.json"
awk -v tool="$BINDIR/curl_envtest" \
    '{print} /"username": "fence-bot",/ {print "      \"curl_bin\": \"" tool "\","}' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_env.json"
printf '{\n' > "$CFGDIR/redfish_bad_json.json"
sed 's/pgrust-ha-fencing-providers-v1/wrong-schema/' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_bad_schema.json"
awk '{print} /"username": "fence-bot",/ {print "      \"bogus_field\": \"x\","}' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_unknown_field.json"
awk '{print} /"username": "fence-bot",/ {print "      \"password\": \"not-allowed-here\","}' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_raw_password_field.json"
sed 's#https://bmc1.example.invalid#http://bmc1.example.invalid#' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_http_endpoint.json"
sed 's#https://bmc1.example.invalid#https://user@bmc1.example.invalid#' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_userinfo_endpoint.json"
sed 's#/redfish/v1/Systems/1#/redfish/v1/Systems/../Secrets#' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_bad_system_id.json"
sed 's/"reset_type": "ForceOff"/"reset_type": "On"/' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_bad_reset_type.json"
sed 's/"username": "fence-bot"/"username": "fence bot;id"/' \
    "$CFGDIR/redfish.json" > "$CFGDIR/redfish_bad_username.json"
sed "s#$PWFILE#$SECRETDIR/missing-password#" "$CFGDIR/redfish.json" > "$CFGDIR/redfish_missing_pw.json"
ln -s "$PWFILE" "$SECRETDIR/redfish-password-symlink"
sed "s#$PWFILE#$SECRETDIR/redfish-password-symlink#" "$CFGDIR/redfish.json" > "$CFGDIR/redfish_symlink_pw.json"
sed "s#$CAFILE#$SECRETDIR/missing-ca.crt#" "$CFGDIR/redfish.json" > "$CFGDIR/redfish_missing_ca.json"

cat > "$CFGDIR/redfish_kv.conf" <<EOF
# key=value config (placeholders are test temp paths)
schema=pgrust-ha-fencing-providers-v1
provider=redfish
username=fence-bot
password_file=$PWFILE
ca_file=$CAFILE
insecure_tls=false
reset_type=ForceOff
request_timeout_seconds=1
verify_timeout_seconds=2
poll_interval_seconds=1
node.cluster-a/node-1.endpoint=https://bmc1.example.invalid
node.cluster-a/node-1.system_id=/redfish/v1/Systems/1
EOF
cat > "$CFGDIR/redfish_kv_dup.conf" <<EOF
schema=pgrust-ha-fencing-providers-v1
provider=redfish
username=fence-bot
username=fence-bot
password_file=$PWFILE
node.cluster-a/node-1.endpoint=https://bmc1.example.invalid
node.cluster-a/node-1.system_id=/redfish/v1/Systems/1
EOF
cat > "$CFGDIR/redfish_kv_unknown.conf" <<EOF
schema=pgrust-ha-fencing-providers-v1
provider=redfish
username=fence-bot
password_file=$PWFILE
unknown_field=x
node.cluster-a/node-1.endpoint=https://bmc1.example.invalid
node.cluster-a/node-1.system_id=/redfish/v1/Systems/1
EOF
sed 's/insecure_tls=false/insecure_tls=maybe/' \
    "$CFGDIR/redfish_kv.conf" > "$CFGDIR/redfish_kv_bad_bool.conf"

cat > "$CFGDIR/ipmi.json" <<EOF
{
  "schema": "pgrust-ha-fencing-providers-v1",
  "providers": {
    "ipmi": {
      "username": "fence-bot",
      "password_file": "$IPMI_PWFILE",
      "interface": "lanplus",
      "cipher_suite": 17,
      "power_action": "off",
      "request_timeout_seconds": 1,
      "verify_timeout_seconds": 2,
      "poll_interval_seconds": 1,
      "clusters": {
        "cluster-a": {
          "nodes": {
            "node-1": {"host": "bmc1.example.invalid"}
          }
        }
      }
    }
  }
}
EOF
awk '{print} /"username": "fence-bot",/ {print "      \"ipmitool_bin\": \"missing-ipmitool-w252-tool\","}' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_missing_tool.json"
sed 's#"host": "bmc1.example.invalid"#"host": "bmc;id"#' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_bad_host.json"
sed 's#"host": "bmc1.example.invalid"#"host": "-oBMC"#' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_dash_host.json"
sed 's/"username": "fence-bot"/"username": "-fence"/' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_dash_username.json"
sed 's/"interface": "lanplus"/"interface": "lan"/' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_lan_interface.json"
sed 's/"cipher_suite": 17/"cipher_suite": 18/' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_bad_cipher.json"
sed 's/"power_action": "off"/"power_action": "cycle"/' \
    "$CFGDIR/ipmi.json" > "$CFGDIR/ipmi_bad_action.json"

cat > "$CFGDIR/ssh.json" <<EOF
{
  "schema": "pgrust-ha-fencing-providers-v1",
  "providers": {
    "ssh": {
      "user": "fence",
      "identity_file": "$IDENTITY",
      "known_hosts_file": "$KNOWN_HOSTS",
      "process_user": "postgres",
      "process_name": "postgres",
      "request_timeout_seconds": 1,
      "connect_timeout_seconds": 1,
      "verify_timeout_seconds": 2,
      "poll_interval_seconds": 1,
      "clusters": {
        "cluster-a": {
          "nodes": {
            "node-1": {"host": "node1.example.invalid", "port": 2222}
          }
        }
      }
    }
  }
}
EOF
sed -e 's/"user": "fence"/"user": "fence2"/' \
    -e 's/"process_user": "postgres"/"process_user": "pgrust"/' \
    -e 's/"process_name": "postgres"/"process_name": "pgrust-server"/' \
    -e 's/"host": "node1.example.invalid"/"host": "203.0.113.10"/' \
    -e 's/"port": 2222/"port": 2200/' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_custom.json"
awk '{print} /"user": "fence",/ {print "      \"ssh_bin\": \"missing-ssh-w252-tool\","}' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_missing_tool.json"
sed 's/"process_user": "postgres"/"process_user": "postgres;id"/' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_inject_process_user.json"
# shellcheck disable=SC2016
sed 's/"process_name": "postgres"/"process_name": "postgres$(id)"/' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_inject_process_name.json"
sed 's/"process_name": "postgres"/"process_name": "-postgres"/' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_dash_process_name.json"
sed 's/"user": "fence"/"user": "-oProxyCommand=x"/' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_dash_user.json"
sed 's#"host": "node1.example.invalid"#"host": "-oProxyCommand=x"#' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_dash_host.json"
sed 's#"host": "node1.example.invalid"#"host": "node;id"#' \
    "$CFGDIR/ssh.json" > "$CFGDIR/ssh_inject_host.json"
sed 's/"port": 2222/"port": 0/' "$CFGDIR/ssh.json" > "$CFGDIR/ssh_port_zero.json"
sed 's/"port": 2222/"port": 70000/' "$CFGDIR/ssh.json" > "$CFGDIR/ssh_port_high.json"
sed "s#$IDENTITY#$SECRETDIR/missing-identity#" "$CFGDIR/ssh.json" > "$CFGDIR/ssh_missing_identity.json"
sed "s#$KNOWN_HOSTS#$SECRETDIR/missing-known-hosts#" "$CFGDIR/ssh.json" > "$CFGDIR/ssh_missing_known_hosts.json"
ln -s "$IDENTITY" "$SECRETDIR/ssh-identity-symlink"
sed "s#$IDENTITY#$SECRETDIR/ssh-identity-symlink#" "$CFGDIR/ssh.json" > "$CFGDIR/ssh_symlink_identity.json"
ln -s "$KNOWN_HOSTS" "$SECRETDIR/known-hosts-symlink"
sed "s#$KNOWN_HOSTS#$SECRETDIR/known-hosts-symlink#" "$CFGDIR/ssh.json" > "$CFGDIR/ssh_symlink_known_hosts.json"
cat > "$CFGDIR/ssh_kv.conf" <<EOF
schema=pgrust-ha-fencing-providers-v1
provider=ssh
user=fence
identity_file=$IDENTITY
known_hosts_file=$KNOWN_HOSTS
process_user=postgres
process_name=postgres
request_timeout_seconds=1
connect_timeout_seconds=1
verify_timeout_seconds=2
poll_interval_seconds=1
node.cluster-a/node-1.host=node1.example.invalid
node.cluster-a/node-1.port=2222
EOF

chmod 600 "$CFGDIR"/*.json "$CFGDIR"/*.conf

# env -i wrapper for the minimal supervisor-like environment test.
cat > "$BINDIR/curl_envtest" <<EOF
#!/bin/bash
export FAKE_CURL_LOG="$FAKE_CURL_LOG"
export FAKE_CURL_COUNTER="$FAKE_CURL_COUNTER"
export FAKE_CURL_STATE_FILE="$FAKE_CURL_STATE_FILE"
export FAKE_CURL_MODE=already_off
exec "$BINDIR/curl" "\$@"
EOF
chmod 755 "$BINDIR/curl_envtest"
ln -s "$CFGDIR/redfish.json" "$CFGDIR/redfish_link.json"

# --- test harness -----------------------------------------------------------

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUT=""
LAST_ERR=""
LAST_RC=0
ALL_LOG="$OUTDIR/test.log"
: > "$ALL_LOG"
CURL_MARK=0
IPMI_MARK=0
SSH_MARK=0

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
    local out="$OUTDIR/cmd.out" err="$OUTDIR/cmd.err"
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

snap_logs() {
    CURL_MARK=$(wc -l < "$FAKE_CURL_LOG" | tr -d '[:space:]')
    IPMI_MARK=$(wc -l < "$FAKE_IPMI_LOG" | tr -d '[:space:]')
    SSH_MARK=$(wc -l < "$FAKE_SSH_LOG" | tr -d '[:space:]')
}

new_curl_log() {
    tail -n +$((CURL_MARK + 1)) "$FAKE_CURL_LOG"
}
new_ipmi_log() {
    tail -n +$((IPMI_MARK + 1)) "$FAKE_IPMI_LOG"
}
new_ssh_log() {
    tail -n +$((SSH_MARK + 1)) "$FAKE_SSH_LOG"
}

reset_fake_state() {
    rm -f "$FAKE_CURL_COUNTER" "$FAKE_CURL_STATE_FILE" \
        "$FAKE_IPMI_COUNTER" "$FAKE_IPMI_STATE_FILE" \
        "$FAKE_SSH_COUNTER" "$FAKE_SSH_STATE_FILE"
}

expect_ok() {
    local c=$1
    [ "$LAST_RC" -eq 0 ] || fail "$c" "expected rc=0, got rc=$LAST_RC" "$LAST_ERR"
    [ -z "$LAST_ERR" ] || fail "$c" "unexpected stderr on success" "$LAST_ERR"
    [ -z "$LAST_OUT" ] || fail "$c" "provider wrote stdout" "$LAST_OUT"
    pass "$c"
}

expect_fail() {
    local c=$1 needle=${2:-}
    [ "$LAST_RC" -ne 0 ] || fail "$c" "expected failure but rc=0" "$LAST_OUT"
    [ "$LAST_RC" -ne 2 ] || fail "$c" "expected runtime/config failure (not usage rc=2)" "$LAST_ERR"
    [ -z "$LAST_OUT" ] || fail "$c" "error path wrote stdout" "$LAST_OUT"
    if [ -n "$needle" ]; then
        case "$LAST_ERR" in
            *"$needle"*) ;;
            *) fail "$c" "stderr missing '$needle' (rc=$LAST_RC)" "$LAST_ERR" ;;
        esac
    fi
    pass "$c"
}

expect_usage_error() {
    local c=$1
    [ "$LAST_RC" -eq 2 ] || fail "$c" "expected usage rc=2, got rc=$LAST_RC" "$LAST_ERR"
    [ -z "$LAST_OUT" ] || fail "$c" "usage error wrote stdout" "$LAST_OUT"
    pass "$c"
}

expect_help_ok() {
    local c=$1
    [ "$LAST_RC" -eq 0 ] || fail "$c" "expected help rc=0, got rc=$LAST_RC" "$LAST_ERR"
    [ -z "$LAST_ERR" ] || fail "$c" "unexpected stderr on help" "$LAST_ERR"
    case "$LAST_OUT" in
        *Usage:*) ;;
        *) fail "$c" "help stdout missing Usage" "$LAST_OUT" ;;
    esac
    pass "$c"
}

assert_curl_has() {
    local c=$1 needle=$2
    if new_curl_log | grep -F -- "$needle" >/dev/null 2>&1; then
        pass "$c"
    else
        fail "$c" "new curl log missing '$needle'" "$(new_curl_log)"
    fi
}

assert_curl_lacks() {
    local c=$1 needle=$2
    if new_curl_log | grep -F -- "$needle" >/dev/null 2>&1; then
        fail "$c" "new curl log unexpectedly contains '$needle'" "$(new_curl_log)"
    else
        pass "$c"
    fi
}

assert_ipmi_has() {
    local c=$1 needle=$2
    if new_ipmi_log | grep -F -- "$needle" >/dev/null 2>&1; then
        pass "$c"
    else
        fail "$c" "new ipmitool log missing '$needle'" "$(new_ipmi_log)"
    fi
}

assert_ipmi_lacks() {
    local c=$1 needle=$2
    if new_ipmi_log | grep -F -- "$needle" >/dev/null 2>&1; then
        fail "$c" "new ipmitool log unexpectedly contains '$needle'" "$(new_ipmi_log)"
    else
        pass "$c"
    fi
}

assert_ssh_has() {
    local c=$1 needle=$2
    if new_ssh_log | grep -F -- "$needle" >/dev/null 2>&1; then
        pass "$c"
    else
        fail "$c" "new ssh log missing '$needle'" "$(new_ssh_log)"
    fi
}

assert_ssh_lacks() {
    local c=$1 needle=$2
    if new_ssh_log | grep -F -- "$needle" >/dev/null 2>&1; then
        fail "$c" "new ssh log unexpectedly contains '$needle'" "$(new_ssh_log)"
    else
        pass "$c"
    fi
}

assert_no_fake_calls() {
    local c=$1
    local call=""
    call=$(new_curl_log; new_ipmi_log; new_ssh_log)
    [ -z "$call" ] || fail "$c" "provider invoked external tool before failing" "$call"
    pass "$c"
}

run_redfish_cfg() {
    local cfg=$1
    snap_logs
    reset_fake_state
    run_cmd "$PROVIDER_REDFISH" --config "$cfg"
}
run_ipmi_cfg() {
    local cfg=$1
    snap_logs
    reset_fake_state
    run_cmd "$PROVIDER_IPMI" --config "$cfg"
}
run_ssh_cfg() {
    local cfg=$1
    snap_logs
    reset_fake_state
    run_cmd "$PROVIDER_SSH" --config "$cfg"
}
run_redfish_env() {
    local cfg=$1
    shift
    snap_logs
    reset_fake_state
    run_cmd env "$@" "$PROVIDER_REDFISH" --config "$cfg"
}
run_ipmi_env() {
    local cfg=$1
    shift
    snap_logs
    reset_fake_state
    run_cmd env "$@" "$PROVIDER_IPMI" --config "$cfg"
}
run_ssh_env() {
    local cfg=$1
    shift
    snap_logs
    reset_fake_state
    run_cmd env "$@" "$PROVIDER_SSH" --config "$cfg"
}

sha256_no_nl() {
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(printf '%s' "$1" | sha256sum | awk '{print $1}')
    else
        out=$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}')
    fi
    printf '%s' "$out"
}
test_escape() {
    local v=$1
    v=${v//\\/\\\\}
    v=${v//\"/\\\"}
    printf '%s' "$v"
}

EXPECTED_PW_HASH=$(sha256_no_nl "$CANARY_PASSWORD")
EXPECTED_AUTH_LINE="user = \"fence-bot:$(test_escape "$CANARY_PASSWORD")\""
EXPECTED_AUTH_HASH=$(sha256_no_nl "$EXPECTED_AUTH_LINE")

# ===========================================================================
# Static contract / CLI
# ===========================================================================

run_cmd "$PROVIDER_REDFISH" --help
expect_help_ok "redfish_help"
run_cmd "$PROVIDER_IPMI" --help
expect_help_ok "ipmi_help"
run_cmd "$PROVIDER_SSH" --help
expect_help_ok "ssh_help"

run_cmd "$PROVIDER_REDFISH"
expect_usage_error "redfish_missing_config_arg"
run_cmd "$PROVIDER_IPMI" --unknown
expect_usage_error "ipmi_unknown_arg"
run_cmd "$PROVIDER_SSH" --config "$CFGDIR/ssh.json" extra
expect_usage_error "ssh_extra_arg"

if grep -F -- '--proto' "$PROVIDER_REDFISH" >/dev/null &&
    grep -F -- '=https' "$PROVIDER_REDFISH" >/dev/null &&
    grep -F -- '-K -' "$PROVIDER_REDFISH" >/dev/null &&
    grep -F -- '--cacert' "$PROVIDER_REDFISH" >/dev/null &&
    grep -F -- '--insecure' "$PROVIDER_REDFISH" >/dev/null; then
    pass "static_redfish_tls_auth_flags"
else
    fail "static_redfish_tls_auth_flags" "missing TLS/auth flags"
fi
if grep -F -- 'StrictHostKeyChecking=yes' "$PROVIDER_SSH" >/dev/null &&
    grep -F -- 'BatchMode=yes' "$PROVIDER_SSH" >/dev/null &&
    grep -F -- 'IdentitiesOnly=yes' "$PROVIDER_SSH" >/dev/null &&
    grep -F -- 'UserKnownHostsFile=' "$PROVIDER_SSH" >/dev/null &&
    grep -F -- 'ConnectTimeout=' "$PROVIDER_SSH" >/dev/null &&
    grep -F -- 'ServerAliveInterval=' "$PROVIDER_SSH" >/dev/null; then
    pass "static_ssh_strict_options"
else
    fail "static_ssh_strict_options" "missing strict ssh options"
fi
if grep -F -- 'StrictHostKeyChecking=no' "$PROVIDER_SSH" >/dev/null; then
    fail "static_ssh_no_insecure_bypass" "found StrictHostKeyChecking=no"
else
    pass "static_ssh_no_insecure_bypass"
fi
if grep -F -- 'IPMI_PASSWORD=' "$PROVIDER_IPMI" >/dev/null &&
    grep -F -- '-E)' "$PROVIDER_IPMI" >/dev/null &&
    grep -F -- 'CFG_INTERFACE' "$PROVIDER_IPMI" >/dev/null; then
    pass "static_ipmi_uses_lanplus_and_env_password"
else
    fail "static_ipmi_uses_lanplus_and_env_password" "missing -I/-E/env password wiring"
fi
if grep -F -- ' --password' "$PROVIDER_IPMI" >/dev/null; then
    fail "static_ipmi_password_not_argv" "ipmitool script references argv password option"
else
    pass "static_ipmi_password_not_argv"
fi
if grep -F -- 'PGRUST_FENCE_NODE' "$LIB" >/dev/null &&
    grep -F -- 'PGRUST_FENCE_CLUSTER' "$LIB" >/dev/null &&
    grep -F -- 'PGRUST_FENCE_TERM' "$LIB" >/dev/null &&
    grep -F -- 'PGRUST_FENCE_NEW_TERM' "$LIB" >/dev/null &&
    grep -F -- 'PGRUST_FENCE_REASON' "$LIB" >/dev/null; then
    pass "static_env_contract_names"
else
    fail "static_env_contract_names" "missing PGRUST_FENCE_* env names"
fi
if grep -F '"password_file"' "$EXAMPLE_JSON" >/dev/null &&
    ! grep -E '"password"[[:space:]]*:' "$EXAMPLE_JSON" >/dev/null &&
    ! grep -F 'PRIVATE KEY' "$EXAMPLE_JSON" "$EXAMPLE_CONF" >/dev/null; then
    pass "static_examples_placeholders_only"
else
    fail "static_examples_placeholders_only" "example config contains raw secret-looking fields"
fi

# ===========================================================================
# Env / config security negatives (redfish)
# ===========================================================================

run_redfish_env "$CFGDIR/redfish.json" -u PGRUST_FENCE_NODE
expect_fail "env_missing_node"
assert_no_fake_calls "env_missing_node_no_call"

run_redfish_env "$CFGDIR/redfish.json" -u PGRUST_FENCE_CLUSTER
expect_fail "env_missing_cluster"

run_redfish_env "$CFGDIR/redfish.json" -u PGRUST_FENCE_TERM
expect_fail "env_missing_term"

run_redfish_env "$CFGDIR/redfish.json" -u PGRUST_FENCE_NEW_TERM
expect_fail "env_missing_new_term"

run_redfish_env "$CFGDIR/redfish.json" -u PGRUST_FENCE_REASON
expect_fail "env_missing_reason"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_NODE='node-1;id'
expect_fail "env_node_injection_rejected"
assert_no_fake_calls "env_node_injection_no_call"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_NODE='..'
expect_fail "env_node_dotdot_rejected"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_CLUSTER='cluster/a'
expect_fail "env_cluster_slash_rejected"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_TERM='10;id'
expect_fail "env_term_injection_rejected"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_REASON='bad
reason'
expect_fail "env_reason_control_rejected"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_NODE=node-unknown
expect_fail "unknown_node_fail_closed"
assert_no_fake_calls "unknown_node_no_call"

run_redfish_env "$CFGDIR/redfish.json" PGRUST_FENCE_CLUSTER=cluster-unknown
expect_fail "unknown_cluster_fail_closed"
assert_no_fake_calls "unknown_cluster_no_call"

run_redfish_cfg "$CFGDIR/does-not-exist.json"
expect_fail "config_missing_fail_closed"

run_redfish_cfg "relative/redfish.json"
expect_fail "config_relative_path_rejected"

chmod 644 "$CFGDIR/redfish.json"
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "config_mode_0644_rejected" "mode must be 0600"
chmod 600 "$CFGDIR/redfish.json"

run_redfish_cfg "$CFGDIR/redfish_link.json"
expect_fail "config_symlink_rejected" "symlink"

run_redfish_cfg "$CFGDIR/redfish_bad_json.json"
expect_fail "config_malformed_json_rejected"

run_redfish_cfg "$CFGDIR/redfish_bad_schema.json"
expect_fail "config_bad_schema_rejected"

run_redfish_cfg "$CFGDIR/redfish_unknown_field.json"
expect_fail "config_unknown_field_rejected"

run_redfish_cfg "$CFGDIR/redfish_raw_password_field.json"
expect_fail "config_raw_password_field_rejected"

run_redfish_cfg "$CFGDIR/redfish_kv_dup.conf"
expect_fail "config_kv_duplicate_field_rejected"

run_redfish_cfg "$CFGDIR/redfish_kv_unknown.conf"
expect_fail "config_kv_unknown_field_rejected"

run_redfish_cfg "$CFGDIR/redfish_kv_bad_bool.conf"
expect_fail "config_kv_bad_bool_rejected"

chmod 644 "$PWFILE"
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_password_mode_0644_rejected" "mode must be 0600"
chmod 600 "$PWFILE"

run_redfish_cfg "$CFGDIR/redfish_symlink_pw.json"
expect_fail "redfish_password_symlink_rejected" "symlink"

run_redfish_cfg "$CFGDIR/redfish_missing_pw.json"
expect_fail "redfish_password_missing_rejected"

chmod 666 "$CAFILE"
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_ca_world_writable_rejected" "writable"
chmod 644 "$CAFILE"

run_redfish_cfg "$CFGDIR/redfish_missing_ca.json"
expect_fail "redfish_ca_missing_rejected"

run_redfish_cfg "$CFGDIR/redfish_http_endpoint.json"
expect_fail "redfish_http_endpoint_rejected" "https://"

run_redfish_cfg "$CFGDIR/redfish_userinfo_endpoint.json"
expect_fail "redfish_userinfo_endpoint_rejected"

run_redfish_cfg "$CFGDIR/redfish_bad_system_id.json"
expect_fail "redfish_bad_system_id_rejected"

run_redfish_cfg "$CFGDIR/redfish_bad_reset_type.json"
expect_fail "redfish_bad_reset_type_rejected"

run_redfish_cfg "$CFGDIR/redfish_bad_username.json"
expect_fail "redfish_bad_username_rejected"

export FAKE_CURL_MODE=already_off
run_redfish_cfg "$CFGDIR/redfish_missing_tool.json"
expect_fail "redfish_missing_curl_fail_closed" "not found"

# ===========================================================================
# Redfish functional behavior
# ===========================================================================

export FAKE_CURL_MODE=already_off
run_redfish_cfg "$CFGDIR/redfish.json"
expect_ok "redfish_already_off_idempotent"
assert_curl_has "redfish_already_off_https_proto" "ARG --proto"
assert_curl_has "redfish_already_off_https_proto_value" "ARG =https"
assert_curl_has "redfish_already_off_cacert" "ARG --cacert"
assert_curl_has "redfish_already_off_cacert_path" "ARG $CAFILE"
assert_curl_has "redfish_already_off_config_stdin" "ARG -K"
assert_curl_has "redfish_already_off_config_stdin_dash" "ARG -"
assert_curl_has "redfish_already_off_max_time" "ARG --max-time"
assert_curl_has "redfish_already_off_max_filesize" "ARG --max-filesize"
assert_curl_has "redfish_auth_stdin_hash" "STDIN_SHA256 $EXPECTED_AUTH_HASH"
assert_curl_has "redfish_auth_stdin_user_flag" "STDIN_HAS_USER 1"
assert_curl_lacks "redfish_no_insecure_default" "ARG --insecure"
assert_curl_lacks "redfish_no_user_argv_option" "ARG --user"
assert_curl_lacks "redfish_no_short_u_argv_option" "ARG -u"
assert_curl_lacks "redfish_no_password_argv" "$CANARY_PASSWORD"
assert_curl_lacks "redfish_already_off_no_post" "METHOD POST"
assert_curl_has "redfish_get_url" "URL https://bmc1.example.invalid/redfish/v1/Systems/1"

export FAKE_CURL_MODE=off_after_reset
run_redfish_cfg "$CFGDIR/redfish.json"
expect_ok "redfish_reset_confirm_off"
assert_curl_has "redfish_reset_post_method" "METHOD POST"
assert_curl_has "redfish_reset_post_body" 'DATA {"ResetType":"ForceOff"}'
assert_curl_has "redfish_reset_post_url" "URL https://bmc1.example.invalid/redfish/v1/Systems/1/Actions/ComputerSystem.Reset"
assert_curl_has "redfish_reset_auth_hash" "STDIN_SHA256 $EXPECTED_AUTH_HASH"

export FAKE_CURL_MODE=off_after_reset
run_redfish_cfg "$CFGDIR/redfish_poweroff.json"
expect_ok "redfish_poweroff_reset_type"
assert_curl_has "redfish_poweroff_post_body" 'DATA {"ResetType":"PowerOff"}'

export FAKE_CURL_MODE=off_after_two_gets
run_redfish_cfg "$CFGDIR/redfish.json"
expect_ok "redfish_poweringoff_then_off"

export FAKE_CURL_MODE=stay_on
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_stays_on_timeout_fail_closed" "not confirmed Off"

export FAKE_CURL_MODE=post_401
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_post_401_fail_closed" "HTTP 401"

export FAKE_CURL_MODE=post_500_then_off
run_redfish_cfg "$CFGDIR/redfish.json"
expect_ok "redfish_post_500_poll_confirms_off"

export FAKE_CURL_MODE=post_timeout_then_off
run_redfish_cfg "$CFGDIR/redfish.json"
expect_ok "redfish_post_timeout_poll_confirms_off"

export FAKE_CURL_MODE=get_timeout
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_get_timeout_fail_closed"

export FAKE_CURL_MODE=get_500
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_get_500_fail_closed"

export FAKE_CURL_MODE=get_malformed
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_get_malformed_fail_closed"

export FAKE_CURL_MODE=get_unknown
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_get_unknown_state_fail_closed"

export FAKE_CURL_MODE=get_missing_state
run_redfish_cfg "$CFGDIR/redfish.json"
expect_fail "redfish_get_missing_state_fail_closed"

export FAKE_CURL_MODE=already_off
run_redfish_cfg "$CFGDIR/redfish_insecure.json"
expect_ok "redfish_insecure_lab_opt_in"
assert_curl_has "redfish_insecure_flag_sent" "ARG --insecure"
assert_curl_lacks "redfish_insecure_no_cacert" "ARG --cacert"

export FAKE_CURL_MODE=already_off
run_redfish_cfg "$CFGDIR/redfish_no_ca.json"
expect_ok "redfish_system_trust_default"
assert_curl_lacks "redfish_system_trust_no_insecure" "ARG --insecure"
assert_curl_lacks "redfish_system_trust_no_cacert" "ARG --cacert"

export FAKE_CURL_MODE=already_off
run_redfish_cfg "$CFGDIR/redfish_kv.conf"
expect_ok "redfish_kv_config_success"

export FAKE_CURL_MODE=already_off
run_redfish_env "$CFGDIR/redfish_env.json" -i \
    PGRUST_FENCE_CLUSTER=cluster-a \
    PGRUST_FENCE_NODE=node-1 \
    PGRUST_FENCE_TERM=10 \
    PGRUST_FENCE_NEW_TERM=11 \
    PGRUST_FENCE_REASON=failover
expect_ok "redfish_minimal_env_clear_contract"
assert_curl_has "redfish_minimal_env_auth_hash" "STDIN_SHA256 $EXPECTED_AUTH_HASH"

# ===========================================================================
# IPMI
# ===========================================================================

export FAKE_IPMI_MODE=already_off
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_ok "ipmi_already_off_idempotent"
assert_ipmi_has "ipmi_args_interface" "ARG lanplus"
assert_ipmi_has "ipmi_args_interface_flag" "ARG -I"
assert_ipmi_has "ipmi_args_host" "ARG bmc1.example.invalid"
assert_ipmi_has "ipmi_args_user" "ARG fence-bot"
assert_ipmi_has "ipmi_args_cipher" "ARG 17"
assert_ipmi_has "ipmi_args_use_env" "ARG -E"
assert_ipmi_has "ipmi_status_subcommand" "ARG status"
assert_ipmi_lacks "ipmi_already_off_no_power_off" "ARG off"
assert_ipmi_lacks "ipmi_no_password_argv_short_P" "ARG -P"
assert_ipmi_lacks "ipmi_no_password_argv_short_p" "ARG -p"
assert_ipmi_lacks "ipmi_no_password_argv_long" "ARG --password"
assert_ipmi_lacks "ipmi_no_password_canary" "$CANARY_PASSWORD"
assert_ipmi_has "ipmi_env_password_present" "ENV_PW_PRESENT 1"
assert_ipmi_has "ipmi_env_password_hash" "ENV_PW_SHA256 $EXPECTED_PW_HASH"

export FAKE_IPMI_MODE=off_after_power
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_ok "ipmi_power_off_confirm_off"
assert_ipmi_has "ipmi_power_off_invoked" "ARG off"
assert_ipmi_has "ipmi_power_off_env_hash" "ENV_PW_SHA256 $EXPECTED_PW_HASH"

export FAKE_IPMI_MODE=action_error_then_off
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_ok "ipmi_action_error_but_status_off_confirmed"

export FAKE_IPMI_MODE=action_timeout_then_off
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_ok "ipmi_action_timeout_but_status_off_confirmed"

export FAKE_IPMI_MODE=stay_on
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_fail "ipmi_stays_on_timeout_fail_closed" "not confirmed"

export FAKE_IPMI_MODE=action_stuck_on
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_fail "ipmi_action_fails_stays_on_fail_closed"

export FAKE_IPMI_MODE=status_error
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_fail "ipmi_status_error_timeout_fail_closed"

export FAKE_IPMI_MODE=status_malformed
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_fail "ipmi_status_malformed_fail_closed" "invalid/indeterminate"

run_ipmi_cfg "$CFGDIR/ipmi_missing_tool.json"
expect_fail "ipmi_missing_tool_fail_closed" "not found"

chmod 644 "$IPMI_PWFILE"
run_ipmi_cfg "$CFGDIR/ipmi.json"
expect_fail "ipmi_password_mode_0644_rejected" "mode must be 0600"
chmod 600 "$IPMI_PWFILE"

run_ipmi_cfg "$CFGDIR/ipmi_bad_host.json"
expect_fail "ipmi_host_injection_rejected"
assert_no_fake_calls "ipmi_host_injection_no_call"

run_ipmi_cfg "$CFGDIR/ipmi_dash_host.json"
expect_fail "ipmi_dash_host_rejected"

run_ipmi_cfg "$CFGDIR/ipmi_dash_username.json"
expect_fail "ipmi_dash_username_rejected"

run_ipmi_cfg "$CFGDIR/ipmi_lan_interface.json"
expect_fail "ipmi_plaintext_lan_rejected" "lanplus"

run_ipmi_cfg "$CFGDIR/ipmi_bad_cipher.json"
expect_fail "ipmi_bad_cipher_rejected"

run_ipmi_cfg "$CFGDIR/ipmi_bad_action.json"
expect_fail "ipmi_bad_power_action_rejected"

run_ipmi_env "$CFGDIR/ipmi.json" PGRUST_FENCE_NODE=node-unknown
expect_fail "ipmi_unknown_node_fail_closed"
assert_no_fake_calls "ipmi_unknown_node_no_call"

# ===========================================================================
# SSH
# ===========================================================================

export FAKE_SSH_MODE=present_then_absent
run_ssh_cfg "$CFGDIR/ssh.json"
expect_ok "ssh_kill_then_verified_absent"
assert_ssh_has "ssh_ignore_user_config" "ARG /dev/null"
assert_ssh_has "ssh_batch_mode" "ARG BatchMode=yes"
assert_ssh_has "ssh_strict_hostkey" "ARG StrictHostKeyChecking=yes"
assert_ssh_has "ssh_known_hosts_option" "ARG UserKnownHostsFile=$KNOWN_HOSTS"
assert_ssh_has "ssh_global_known_hosts_null" "ARG GlobalKnownHostsFile=/dev/null"
assert_ssh_has "ssh_identities_only" "ARG IdentitiesOnly=yes"
assert_ssh_has "ssh_identity_file" "ARG IdentityFile=$IDENTITY"
assert_ssh_has "ssh_pubkey_only" "ARG PreferredAuthentications=publickey"
assert_ssh_has "ssh_password_auth_no" "ARG PasswordAuthentication=no"
assert_ssh_has "ssh_connect_timeout" "ARG ConnectTimeout=1"
assert_ssh_has "ssh_server_alive_interval" "ARG ServerAliveInterval=5"
assert_ssh_has "ssh_server_alive_count" "ARG ServerAliveCountMax=2"
assert_ssh_has "ssh_forward_agent_no" "ARG ForwardAgent=no"
assert_ssh_has "ssh_permit_local_command_no" "ARG PermitLocalCommand=no"
assert_ssh_has "ssh_port_option" "ARG 2222"
assert_ssh_has "ssh_user_option" "ARG fence"
assert_ssh_has "ssh_host_destination" "ARG node1.example.invalid"
assert_ssh_has "ssh_kill_command" "pkill -KILL -u postgres -x postgres"
assert_ssh_has "ssh_verify_command" "pgrep -u postgres -x postgres"
assert_ssh_lacks "ssh_no_strict_hostkey_no" "StrictHostKeyChecking=no"
assert_ssh_lacks "ssh_user_known_hosts_not_null" "UserKnownHostsFile=/dev/null"
assert_ssh_lacks "ssh_identity_key_not_read" "$CANARY_KEY"

export FAKE_SSH_MODE=absent
run_ssh_cfg "$CFGDIR/ssh.json"
expect_ok "ssh_already_absent_idempotent"

export FAKE_SSH_MODE=kill_timeout_then_absent
run_ssh_cfg "$CFGDIR/ssh.json"
expect_ok "ssh_kill_timeout_but_verified_absent"

export FAKE_SSH_MODE=kill_fail_then_absent
run_ssh_cfg "$CFGDIR/ssh.json"
expect_ok "ssh_action_error_but_verified_absent"

export FAKE_SSH_MODE=always_present
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_process_remains_timeout_fail_closed" "not verified absent"

export FAKE_SSH_MODE=conn_fail
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_connection_failure_fail_closed"

export FAKE_SSH_MODE=verify_malformed
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_verify_malformed_fail_closed" "invalid/indeterminate"

export FAKE_SSH_MODE=verify_error_remote
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_verify_remote_error_fail_closed" "invalid/indeterminate"

run_ssh_cfg "$CFGDIR/ssh_missing_tool.json"
expect_fail "ssh_missing_tool_fail_closed" "not found"

chmod 644 "$IDENTITY"
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_identity_mode_0644_rejected" "mode must be 0600"
chmod 600 "$IDENTITY"

run_ssh_cfg "$CFGDIR/ssh_symlink_identity.json"
expect_fail "ssh_identity_symlink_rejected" "symlink"

run_ssh_cfg "$CFGDIR/ssh_missing_identity.json"
expect_fail "ssh_identity_missing_rejected"

chmod 666 "$KNOWN_HOSTS"
run_ssh_cfg "$CFGDIR/ssh.json"
expect_fail "ssh_known_hosts_writable_rejected" "writable"
chmod 600 "$KNOWN_HOSTS"

run_ssh_cfg "$CFGDIR/ssh_symlink_known_hosts.json"
expect_fail "ssh_known_hosts_symlink_rejected" "symlink"

run_ssh_cfg "$CFGDIR/ssh_missing_known_hosts.json"
expect_fail "ssh_known_hosts_missing_rejected"

run_ssh_cfg "$CFGDIR/ssh_inject_process_user.json"
expect_fail "ssh_process_user_injection_rejected"
assert_no_fake_calls "ssh_process_user_injection_no_call"

run_ssh_cfg "$CFGDIR/ssh_inject_process_name.json"
expect_fail "ssh_process_name_injection_rejected"
assert_no_fake_calls "ssh_process_name_injection_no_call"

run_ssh_cfg "$CFGDIR/ssh_dash_process_name.json"
expect_fail "ssh_dash_process_name_rejected"

run_ssh_cfg "$CFGDIR/ssh_dash_user.json"
expect_fail "ssh_dash_user_rejected"

run_ssh_cfg "$CFGDIR/ssh_dash_host.json"
expect_fail "ssh_dash_host_rejected"

run_ssh_cfg "$CFGDIR/ssh_inject_host.json"
expect_fail "ssh_host_injection_rejected"
assert_no_fake_calls "ssh_host_injection_no_call"

run_ssh_cfg "$CFGDIR/ssh_port_zero.json"
expect_fail "ssh_port_zero_rejected"

run_ssh_cfg "$CFGDIR/ssh_port_high.json"
expect_fail "ssh_port_high_rejected"

run_ssh_env "$CFGDIR/ssh.json" PGRUST_FENCE_NODE=node-unknown
expect_fail "ssh_unknown_node_fail_closed"
assert_no_fake_calls "ssh_unknown_node_no_call"

export FAKE_SSH_MODE=present_then_absent
run_ssh_cfg "$CFGDIR/ssh_custom.json"
expect_ok "ssh_custom_identifiers_success"
assert_ssh_has "ssh_custom_port" "ARG 2200"
assert_ssh_has "ssh_custom_user" "ARG fence2"
assert_ssh_has "ssh_custom_host" "ARG 203.0.113.10"
assert_ssh_has "ssh_custom_kill" "pkill -KILL -u pgrust -x pgrust-server"
assert_ssh_has "ssh_custom_verify" "pgrep -u pgrust -x pgrust-server"

export FAKE_SSH_MODE=present_then_absent
run_ssh_cfg "$CFGDIR/ssh_kv.conf"
expect_ok "ssh_kv_config_success"

# ===========================================================================
# Secret canary sweep
# ===========================================================================

if grep -R -F -- "$CANARY_PASSWORD" "$LOGDIR" "$OUTDIR" >/dev/null 2>&1; then
    fail "secret_canary_password_sweep" "password canary leaked into logs/output"
else
    pass "secret_canary_password_sweep"
fi
if grep -R -F -- "$CANARY_KEY" "$LOGDIR" "$OUTDIR" >/dev/null 2>&1; then
    fail "secret_canary_key_sweep" "private key canary leaked into logs/output"
else
    pass "secret_canary_key_sweep"
fi

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ] || exit 1
exit 0
