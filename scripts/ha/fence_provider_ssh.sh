#!/bin/bash
# Hardened SSH process-fencing provider adapter (W252).
#
# Invoked by pgrust-ha as direct argv with only PGRUST_FENCE_* env vars:
#   fence_provider_ssh.sh --config /abs/path/to/fence-providers.json
#
# Replaces ad-hoc lab `ssh ... pkill` usage with strict host-key and
# credential settings:
#   -F /dev/null, BatchMode=yes, StrictHostKeyChecking=yes,
#   UserKnownHostsFile=<configured non-symlink file>, IdentitiesOnly=yes,
#   IdentityFile=<owner-only 0600 key file>, publickey-only,
#   PasswordAuthentication=no, ConnectTimeout, ServerAliveInterval,
#   ForwardAgent=no, PermitLocalCommand=no, no TTY/agent/X11 forwarding.
# Node/user/process identifiers are allowlist-validated (no shell injection).
# Remote command runs `pkill -KILL -u USER -x PROCESS` and verifies with
# `pgrep -u USER -x PROCESS` that no matching process remains; only verified
# absent exits 0. This is process fencing only, NOT node power/STONITH.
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
Usage: fence_provider_ssh.sh --config FILE
       fence_provider_ssh.sh --help

Hardened SSH process-fencing adapter for the pgrust-ha fencing_command hook.

Environment (set by pgrust-ha; all required):
  PGRUST_FENCE_CLUSTER   configured cluster mapping key
  PGRUST_FENCE_NODE      configured node key to fence
  PGRUST_FENCE_TERM      old term (unsigned integer)
  PGRUST_FENCE_NEW_TERM  new term (unsigned integer)
  PGRUST_FENCE_REASON    reason string

Kills the configured process user/name with SIGKILL and verifies with pgrep
that no process remains within verify_timeout_seconds. Exit 0 only when
verified gone; config, host-key, credential, transport or timeout conditions
exit nonzero (fail closed). stdout/stderr never contain secrets.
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
fence_load_config ssh "$CONFIG_FILE"

CFG_USER=""
CFG_IDENTITY_FILE=""
CFG_KNOWN_HOSTS_FILE=""
CFG_PROCESS_USER=""
CFG_PROCESS_NAME=""
CFG_REQUEST_TIMEOUT="10"
CFG_CONNECT_TIMEOUT="5"
CFG_VERIFY_TIMEOUT="30"
CFG_POLL_INTERVAL="2"
CFG_SSH_BIN="ssh"
NODE_HOST=""
NODE_PORT="22"

idx=0
while [ "$idx" -lt "${#FENCE_CFG_KEYS[@]}" ]; do
    key=${FENCE_CFG_KEYS[$idx]}
    val=${FENCE_CFG_VALS[$idx]}
    case "$key" in
        user) CFG_USER=$val ;;
        identity_file) CFG_IDENTITY_FILE=$val ;;
        known_hosts_file) CFG_KNOWN_HOSTS_FILE=$val ;;
        process_user) CFG_PROCESS_USER=$val ;;
        process_name) CFG_PROCESS_NAME=$val ;;
        request_timeout_seconds) CFG_REQUEST_TIMEOUT=$val ;;
        connect_timeout_seconds) CFG_CONNECT_TIMEOUT=$val ;;
        verify_timeout_seconds) CFG_VERIFY_TIMEOUT=$val ;;
        poll_interval_seconds) CFG_POLL_INTERVAL=$val ;;
        ssh_bin) CFG_SSH_BIN=$val ;;
        node.host) NODE_HOST=$val ;;
        node.port) NODE_PORT=$val ;;
        *) fence_die "internal config mapping error" ;;
    esac
    idx=$((idx + 1))
done

validate_ssh_identifier() {
    local name=$1 value=$2 max_len=$3
    [ -n "$value" ] || fence_die "$name is required"
    [ "${#value}" -le "$max_len" ] || fence_die "$name is too long"
    fence_has_control "$value" && fence_die "$name contains control characters"
    [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] ||
        fence_die "$name contains unsupported characters"
    case "$value" in
        -*) fence_die "$name must not start with '-'" ;;
    esac
}

validate_ssh_identifier "config user" "$CFG_USER" 64
validate_ssh_identifier "config process_user" "$CFG_PROCESS_USER" 64
validate_ssh_identifier "config process_name" "$CFG_PROCESS_NAME" 64
[ -n "$CFG_IDENTITY_FILE" ] || fence_die "config identity_file is required"
fence_require_secret_file "$CFG_IDENTITY_FILE" "SSH identity file"
[ -n "$CFG_KNOWN_HOSTS_FILE" ] || fence_die "config known_hosts_file is required"
fence_require_trust_file "$CFG_KNOWN_HOSTS_FILE" "SSH known_hosts file"
fence_require_bounded_int "config request_timeout_seconds" "$CFG_REQUEST_TIMEOUT" 1 60
fence_require_bounded_int "config connect_timeout_seconds" "$CFG_CONNECT_TIMEOUT" 1 60
fence_require_bounded_int "config verify_timeout_seconds" "$CFG_VERIFY_TIMEOUT" 1 300
fence_require_bounded_int "config poll_interval_seconds" "$CFG_POLL_INTERVAL" 1 30
fence_require_bounded_int "node port" "$NODE_PORT" 1 65535
fence_resolve_tool "$CFG_SSH_BIN" "config ssh_bin"
FENCE_SSH=$FENCE_TOOL_PATH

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

SSH_BASE_ARGS=(
    -F /dev/null
    -n
    -T
    -x
    -a
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o "UserKnownHostsFile=$CFG_KNOWN_HOSTS_FILE"
    -o GlobalKnownHostsFile=/dev/null
    -o IdentitiesOnly=yes
    -o "IdentityFile=$CFG_IDENTITY_FILE"
    -o PreferredAuthentications=publickey
    -o PasswordAuthentication=no
    -o KbdInteractiveAuthentication=no
    -o "ConnectTimeout=$CFG_CONNECT_TIMEOUT"
    -o ConnectionAttempts=1
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=2
    -o LogLevel=ERROR
    -o ControlMaster=no
    -o ControlPath=none
    -o PermitLocalCommand=no
    -o ForwardAgent=no
    -o ClearAllForwardings=yes
    -o RequestTTY=no
    -p "$NODE_PORT"
    -l "$CFG_USER"
    "$NODE_HOST"
)

# All interpolated identifiers are allowlist-validated above ([A-Za-z0-9._-],
# no leading '-'), so remote shell interpolation cannot inject syntax.
REMOTE_KILL_CMD='command -v pkill >/dev/null 2>&1 || exit 127; pkill -KILL -u '"$CFG_PROCESS_USER"' -x '"$CFG_PROCESS_NAME"' >/dev/null 2>&1 || true'
# shellcheck disable=SC2016
REMOTE_VERIFY_CMD='command -v pgrep >/dev/null 2>&1 || exit 127; pgrep -u '"$CFG_PROCESS_USER"' -x '"$CFG_PROCESS_NAME"' >/dev/null 2>&1; rc=$?; if [ "$rc" -eq 0 ]; then echo present; elif [ "$rc" -eq 1 ]; then echo absent; else exit 2; fi'

ssh_call() {
    local limit=$1 out=$2 cmd=$3
    fence_run_bounded "$limit" "$out" "$FENCE_SSH" "${SSH_BASE_ARGS[@]}" "$cmd"
}

SSH_PROCESS_STATE=""

# Returns 0 with SSH_PROCESS_STATE=absent|present; 1 retryable SSH transport or
# timeout failure; 2 fatal/indeterminate remote command or malformed output.
ssh_query_state() {
    local out="$FENCE_TMP/ssh-verify.out"
    local rc=0 norm=""
    SSH_PROCESS_STATE=""
    if ssh_call "$CFG_REQUEST_TIMEOUT" "$out" "$REMOTE_VERIFY_CMD"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 127 ] || [ "$rc" -eq 2 ]; then
        return 2
    fi
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    local size
    size=$(fence_file_size "$out") || return 2
    [ "$size" -le 1024 ] || return 2
    norm=$(tr -d '\r' < "$out")
    case "$norm" in
        absent)
            SSH_PROCESS_STATE=absent
            return 0
            ;;
        present)
            SSH_PROCESS_STATE=present
            return 0
            ;;
        *)
            return 2
            ;;
    esac
}

deadline=$((SECONDS + CFG_VERIFY_TIMEOUT))

action_failed=0
if ! ssh_call "$CFG_REQUEST_TIMEOUT" "$FENCE_TMP/ssh-kill.out" "$REMOTE_KILL_CMD"; then
    action_failed=1
fi

while :; do
    state=""
    if ssh_query_state; then
        state=$SSH_PROCESS_STATE
        if [ "$state" = "absent" ]; then
            exit 0
        fi
    else
        q_rc=$?
        if [ "$q_rc" -eq 2 ]; then
            fence_die "SSH process verification returned invalid/indeterminate output"
        fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        fence_die "SSH process fence not verified absent within ${CFG_VERIFY_TIMEOUT}s"
    fi
    if [ "$action_failed" -eq 1 ]; then
        if ssh_call "$CFG_REQUEST_TIMEOUT" "$FENCE_TMP/ssh-kill.out" "$REMOTE_KILL_CMD"; then
            action_failed=0
        fi
    fi
    sleep "$CFG_POLL_INTERVAL"
done
