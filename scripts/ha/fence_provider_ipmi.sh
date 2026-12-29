#!/bin/bash
# IPMI external fencing provider adapter (W252).
#
# Invoked by pgrust-ha as direct argv with only PGRUST_FENCE_* env vars:
#   fence_provider_ipmi.sh --config /abs/path/to/fence-providers.json
#
# - Maps PGRUST_FENCE_CLUSTER / PGRUST_FENCE_NODE to a configured BMC host.
# - Uses ipmitool over the encrypted lanplus interface only (-I lanplus,
#   configurable cipher suite, -E to read IPMI_PASSWORD from the child env).
# - Password comes from an owner-only 0600 password file and is passed only in
#   the ipmitool child environment (never argv, stdout, stderr, or logs).
# - If status already reports "Chassis Power is off" -> exit 0 (idempotent).
# - Otherwise runs "chassis power off" and polls "chassis power status" until
#   "Chassis Power is off" within verify_timeout_seconds. Only confirmed off
#   exits 0; missing tool/config/unknown node/malformed status/timeouts fail.
#
# Contract: docs/production/ha-fencing-providers.md
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck source=scripts/ha/fence_provider_lib.sh
. "$SCRIPT_DIR/fence_provider_lib.sh"

usage() {
    cat <<'EOF'
Usage: fence_provider_ipmi.sh --config FILE
       fence_provider_ipmi.sh --help

IPMI (lanplus) fencing adapter for the pgrust-ha fencing_command hook.

Environment (set by pgrust-ha; all required):
  PGRUST_FENCE_CLUSTER   configured cluster mapping key
  PGRUST_FENCE_NODE      configured node key to power off
  PGRUST_FENCE_TERM      old term (unsigned integer)
  PGRUST_FENCE_NEW_TERM  new term (unsigned integer)
  PGRUST_FENCE_REASON    reason string

Exit 0 only after chassis power status reports "Chassis Power is off" (or it
was already off). Config, tool, auth, transport, malformed-status or timeout
conditions exit nonzero (fail closed). stdout/stderr never contain secrets.
EOF
}

CONFIG_FILE=""
CONFIG_SET=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config)
            [ "$#" -ge 2 ] || fence_usage_error "option --config requires a value"
            [ "$CONFIG_SET" -eq 0 ] || fence_usage_error "duplicate --config"
            CONFIG_FILE=$2
            CONFIG_SET=1
            shift 2
            ;;
        --config=*)
            [ "$CONFIG_SET" -eq 0 ] || fence_usage_error "duplicate --config"
            CONFIG_FILE=${1#*=}
            CONFIG_SET=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fence_usage_error "unknown option: $1 (try --help)"
            ;;
    esac
done
[ "$CONFIG_SET" -eq 1 ] || fence_usage_error "--config is required"

fence_init
fence_parse_env
fence_load_config ipmi "$CONFIG_FILE"

CFG_USERNAME=""
CFG_PASSWORD_FILE=""
CFG_INTERFACE="lanplus"
CFG_CIPHER_SUITE="17"
CFG_POWER_ACTION="off"
CFG_REQUEST_TIMEOUT="10"
CFG_VERIFY_TIMEOUT="30"
CFG_POLL_INTERVAL="2"
CFG_IPMITOOL_BIN="ipmitool"
NODE_HOST=""

idx=0
while [ "$idx" -lt "${#FENCE_CFG_KEYS[@]}" ]; do
    key=${FENCE_CFG_KEYS[$idx]}
    val=${FENCE_CFG_VALS[$idx]}
    case "$key" in
        username) CFG_USERNAME=$val ;;
        password_file) CFG_PASSWORD_FILE=$val ;;
        interface) CFG_INTERFACE=$val ;;
        cipher_suite) CFG_CIPHER_SUITE=$val ;;
        power_action) CFG_POWER_ACTION=$val ;;
        request_timeout_seconds) CFG_REQUEST_TIMEOUT=$val ;;
        verify_timeout_seconds) CFG_VERIFY_TIMEOUT=$val ;;
        poll_interval_seconds) CFG_POLL_INTERVAL=$val ;;
        ipmitool_bin) CFG_IPMITOOL_BIN=$val ;;
        node.host) NODE_HOST=$val ;;
        *) fence_die "internal config mapping error" ;;
    esac
    idx=$((idx + 1))
done

[ -n "$CFG_USERNAME" ] || fence_die "config username is required"
[ "${#CFG_USERNAME}" -le 64 ] || fence_die "config username is too long"
fence_has_control "$CFG_USERNAME" && fence_die "config username contains control characters"
[[ "$CFG_USERNAME" =~ ^[A-Za-z0-9._@+-]+$ ]] ||
    fence_die "config username contains unsupported characters"
case "$CFG_USERNAME" in
    -*) fence_die "config username must not start with '-'" ;;
esac
[ -n "$CFG_PASSWORD_FILE" ] || fence_die "config password_file is required"
[ "$CFG_INTERFACE" = "lanplus" ] ||
    fence_die "config interface must be lanplus (plaintext lan is refused)"
fence_require_bounded_int "config cipher_suite" "$CFG_CIPHER_SUITE" 0 17
[ "$CFG_POWER_ACTION" = "off" ] ||
    fence_die "config power_action must be off"
fence_require_bounded_int "config request_timeout_seconds" "$CFG_REQUEST_TIMEOUT" 1 60
fence_require_bounded_int "config verify_timeout_seconds" "$CFG_VERIFY_TIMEOUT" 1 300
fence_require_bounded_int "config poll_interval_seconds" "$CFG_POLL_INTERVAL" 1 30
fence_resolve_tool "$CFG_IPMITOOL_BIN" "config ipmitool_bin"
FENCE_IPMITOOL=$FENCE_TOOL_PATH

[ -n "$NODE_HOST" ] || fence_die "node host is required"
[ "${#NODE_HOST}" -le 253 ] || fence_die "node host is too long"
fence_has_control "$NODE_HOST" && fence_die "node host contains control characters"
case "$NODE_HOST" in
    -*) fence_die "node host must not start with '-'" ;;
esac
if [[ "$NODE_HOST" == *:* ]]; then
    [[ "$NODE_HOST" =~ ^[0-9A-Fa-f:]+$ ]] || fence_die "node host is invalid"
else
    [[ "$NODE_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
        fence_die "node host is invalid"
    case "$NODE_HOST" in
        *..*) fence_die "node host is invalid" ;;
    esac
fi

FENCE_PASSWORD=$(fence_read_secret_file "$CFG_PASSWORD_FILE" "IPMI password file") ||
    exit 1
[ -n "$FENCE_PASSWORD" ] || fence_die "IPMI password file content is empty"

IPMI_BASE_ARGS=(-I "$CFG_INTERFACE" -H "$NODE_HOST" -U "$CFG_USERNAME" \
    -C "$CFG_CIPHER_SUITE" -E)

ipmi_call() {
    local limit=$1 out=$2
    shift 2
    : > "$out"
    # The password is exported ONLY into this child process environment for
    # ipmitool's -E option; it is never placed in argv or any file/log.
    IPMI_PASSWORD="$FENCE_PASSWORD" "$FENCE_IPMITOOL" "${IPMI_BASE_ARGS[@]}" \
        "$@" > "$out" 2>/dev/null &
    local pid=$!
    fence_wait_pid "$limit" "$pid"
}

IPMI_STATE=""

# Returns 0 with IPMI_STATE=off|on; 1 retryable transport/timeout error;
# 2 indeterminate/malformed output.
ipmi_query_state() {
    local out="$FENCE_TMP/ipmi-status.out"
    local norm="$FENCE_TMP/ipmi-status.norm"
    IPMI_STATE=""
    if ! ipmi_call "$CFG_REQUEST_TIMEOUT" "$out" chassis power status; then
        return 1
    fi
    local size
    size=$(fence_file_size "$out") || return 2
    [ "$size" -le 65536 ] || return 2
    tr -d '\r' < "$out" | sed 's/[[:space:]]*$//' > "$norm"
    if grep -qx 'Chassis Power is off' "$norm"; then
        IPMI_STATE=off
        return 0
    fi
    if grep -qx 'Chassis Power is on' "$norm"; then
        IPMI_STATE=on
        return 0
    fi
    return 2
}

deadline=$((SECONDS + CFG_VERIFY_TIMEOUT))

while :; do
    if ipmi_query_state; then
        if [ "$IPMI_STATE" = "off" ]; then
            exit 0
        fi
        break
    else
        q_rc=$?
    fi
    if [ "$q_rc" -eq 2 ]; then
        fence_die "IPMI power status returned an invalid/indeterminate state"
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        fence_die "IPMI power status query timed out"
    fi
    sleep "$CFG_POLL_INTERVAL"
done

action_failed=0
if ! ipmi_call "$CFG_REQUEST_TIMEOUT" "$FENCE_TMP/ipmi-off.out" chassis power off; then
    action_failed=1
fi

while :; do
    if ipmi_query_state; then
        if [ "$IPMI_STATE" = "off" ]; then
            exit 0
        fi
    else
        q_rc=$?
        if [ "$q_rc" -eq 2 ]; then
            fence_die "IPMI power status returned an invalid/indeterminate state"
        fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        fence_die "IPMI power off not confirmed within ${CFG_VERIFY_TIMEOUT}s"
    fi
    if [ "$action_failed" -eq 1 ]; then
        if ipmi_call "$CFG_REQUEST_TIMEOUT" "$FENCE_TMP/ipmi-off.out" chassis power off; then
            action_failed=0
        fi
    fi
    sleep "$CFG_POLL_INTERVAL"
done
