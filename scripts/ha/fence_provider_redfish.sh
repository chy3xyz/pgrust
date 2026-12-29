#!/bin/bash
# DMTF Redfish external fencing provider adapter (W252).
#
# Invoked by pgrust-ha as direct argv with only PGRUST_FENCE_* env vars:
#   fence_provider_redfish.sh --config /abs/path/to/fence-providers.json
#
# - Maps PGRUST_FENCE_CLUSTER / PGRUST_FENCE_NODE to a configured BMC endpoint
#   and Redfish ComputerSystem path.
# - Uses curl over HTTPS with CA verification (system trust or ca_file);
#   insecure_tls=true is an explicit lab-only opt-in and defaults false.
# - Basic-auth credentials come from an owner-only 0600 password file and are
#   passed to curl via stdin config (-K -), never argv, stdout, stderr, or logs.
# - If already Off -> exit 0 (idempotent). Otherwise POST the configured
#   ResetType (ForceOff default, or PowerOff) and poll GET PowerState until
#   "Off" within verify_timeout_seconds. Only confirmed Off exits 0.
# - Missing tool/config/TLS/node mapping, malformed/unknown state, HTTP errors
#   or timeout fail closed nonzero.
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
Usage: fence_provider_redfish.sh --config FILE
       fence_provider_redfish.sh --help

DMTF Redfish fencing adapter for the pgrust-ha fencing_command hook.

Environment (set by pgrust-ha; all required):
  PGRUST_FENCE_CLUSTER   configured cluster mapping key
  PGRUST_FENCE_NODE      configured node key to power off
  PGRUST_FENCE_TERM      old term (unsigned integer)
  PGRUST_FENCE_NEW_TERM  new term (unsigned integer)
  PGRUST_FENCE_REASON    reason string

Exit 0 only after GET PowerState confirms "Off" (or was already "Off").
Any config, TLS, HTTP, unknown-node, malformed-state or timeout condition
exits nonzero (fail closed). stdout/stderr never contain secrets.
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
fence_load_config redfish "$CONFIG_FILE"

CFG_USERNAME=""
CFG_PASSWORD_FILE=""
CFG_CA_FILE=""
CFG_INSECURE_TLS="false"
CFG_RESET_TYPE="ForceOff"
CFG_REQUEST_TIMEOUT="10"
CFG_VERIFY_TIMEOUT="30"
CFG_POLL_INTERVAL="2"
CFG_CURL_BIN="curl"
NODE_ENDPOINT=""
NODE_SYSTEM_ID=""

idx=0
while [ "$idx" -lt "${#FENCE_CFG_KEYS[@]}" ]; do
    key=${FENCE_CFG_KEYS[$idx]}
    val=${FENCE_CFG_VALS[$idx]}
    case "$key" in
        username) CFG_USERNAME=$val ;;
        password_file) CFG_PASSWORD_FILE=$val ;;
        ca_file) CFG_CA_FILE=$val ;;
        insecure_tls) CFG_INSECURE_TLS=$val ;;
        reset_type) CFG_RESET_TYPE=$val ;;
        request_timeout_seconds) CFG_REQUEST_TIMEOUT=$val ;;
        verify_timeout_seconds) CFG_VERIFY_TIMEOUT=$val ;;
        poll_interval_seconds) CFG_POLL_INTERVAL=$val ;;
        curl_bin) CFG_CURL_BIN=$val ;;
        node.endpoint) NODE_ENDPOINT=$val ;;
        node.system_id) NODE_SYSTEM_ID=$val ;;
        *) fence_die "internal config mapping error" ;;
    esac
    idx=$((idx + 1))
done

fence_validate_https_endpoint() {
    local url=$1 rest="" host="" port=""
    case "$url" in
        https://*) ;;
        *) fence_die "node endpoint must use https://" ;;
    esac
    fence_has_control "$url" && fence_die "node endpoint contains control characters"
    [ "${#url}" -le 2048 ] || fence_die "node endpoint is too long"
    rest=${url#https://}
    case "$rest" in
        ''|*[/?#@[:space:]]*) fence_die "node endpoint must be an https origin without path, query, fragment, userinfo or whitespace" ;;
        \[*\]:*)
            host=${rest%%\]:*}
            host=${host#\[}
            port=${rest##*\]:}
            ;;
        \[*\])
            host=${rest#\[}
            host=${host%\]}
            ;;
        *:*)
            host=${rest%%:*}
            port=${rest#*:}
            ;;
        *)
            host=$rest
            ;;
    esac
    [ -n "$host" ] || fence_die "node endpoint host is empty"
    if [[ "$host" == *:* ]]; then
        [[ "$host" =~ ^[0-9A-Fa-f:]+$ ]] ||
            fence_die "node endpoint IPv6 host is invalid"
    else
        [ "${#host}" -le 253 ] || fence_die "node endpoint host is too long"
        [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
            fence_die "node endpoint host is invalid"
        case "$host" in
            *..*) fence_die "node endpoint host is invalid" ;;
        esac
    fi
    if [ -n "$port" ]; then
        case "$port" in
            ''|*[!0-9]*) fence_die "node endpoint port is invalid" ;;
        esac
        [ "${#port}" -le 5 ] || fence_die "node endpoint port is invalid"
        [ "$port" -ge 1 ] && [ "$port" -le 65535 ] ||
            fence_die "node endpoint port must be in 1..=65535"
    fi
}

fence_validate_system_id() {
    local sid=$1 segment=""
    [ -n "$sid" ] || fence_die "node system_id is required"
    [ "${#sid}" -le 512 ] || fence_die "node system_id is too long"
    fence_has_control "$sid" && fence_die "node system_id contains control characters"
    case "$sid" in
        /redfish/v1/Systems/*) ;;
        *) fence_die "node system_id must start with /redfish/v1/Systems/" ;;
    esac
    [[ "$sid" =~ ^/redfish/v1/Systems/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] ||
        fence_die "node system_id contains unsupported characters"
    local old_ifs=$IFS
    IFS=/
    set -f
    for segment in $sid; do
        case "$segment" in
            .|..) fence_die "node system_id contains traversal segment" ;;
        esac
    done
    IFS=$old_ifs
    set +f
}

[ -n "$CFG_USERNAME" ] || fence_die "config username is required"
[ "${#CFG_USERNAME}" -le 128 ] || fence_die "config username is too long"
fence_has_control "$CFG_USERNAME" && fence_die "config username contains control characters"
[[ "$CFG_USERNAME" =~ ^[A-Za-z0-9._@+-]+$ ]] ||
    fence_die "config username contains unsupported characters"
case "$CFG_USERNAME" in
    -*) fence_die "config username must not start with '-'" ;;
esac
[ -n "$CFG_PASSWORD_FILE" ] || fence_die "config password_file is required"
if [ -n "$CFG_CA_FILE" ]; then
    fence_require_trust_file "$CFG_CA_FILE" "Redfish CA file"
fi
case "$CFG_INSECURE_TLS" in
    true|false) ;;
    *) fence_die "config insecure_tls must be a boolean" ;;
esac
case "$CFG_RESET_TYPE" in
    ForceOff|PowerOff) ;;
    *) fence_die "config reset_type must be ForceOff or PowerOff" ;;
esac
fence_require_bounded_int "config request_timeout_seconds" "$CFG_REQUEST_TIMEOUT" 1 60
fence_require_bounded_int "config verify_timeout_seconds" "$CFG_VERIFY_TIMEOUT" 1 300
fence_require_bounded_int "config poll_interval_seconds" "$CFG_POLL_INTERVAL" 1 30
fence_resolve_tool "$CFG_CURL_BIN" "config curl_bin"
FENCE_CURL=$FENCE_TOOL_PATH
fence_validate_https_endpoint "$NODE_ENDPOINT"
fence_validate_system_id "$NODE_SYSTEM_ID"

FENCE_PASSWORD=$(fence_read_secret_file "$CFG_PASSWORD_FILE" "Redfish password file") ||
    exit 1
[ -n "$FENCE_PASSWORD" ] || fence_die "Redfish password file content is empty"

escape_curl_config_value() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

CURL_USER_ESC=$(escape_curl_config_value "$CFG_USERNAME")
CURL_PASS_ESC=$(escape_curl_config_value "$FENCE_PASSWORD")
CURL_AUTH_LINE="user = \"$CURL_USER_ESC:$CURL_PASS_ESC\""
unset FENCE_PASSWORD CURL_PASS_ESC

GET_URL="$NODE_ENDPOINT$NODE_SYSTEM_ID"
POST_URL="$NODE_ENDPOINT$NODE_SYSTEM_ID/Actions/ComputerSystem.Reset"

REDFISH_RC=0
REDFISH_STATUS=""

redfish_curl() {
    local method=$1 url=$2 data=$3 body=$4
    local status="" rc=0
    CURL_ARGS=(-q -s -g -o "$body" -w '%{http_code}' \
        --max-time "$CFG_REQUEST_TIMEOUT" \
        --connect-timeout "$CFG_REQUEST_TIMEOUT" \
        --max-filesize 1048576 \
        --proto "=https" --tlsv1.2 \
        -X "$method" -H 'Accept: application/json')
    if [ "$CFG_INSECURE_TLS" = "true" ]; then
        CURL_ARGS+=(--insecure)
    elif [ -n "$CFG_CA_FILE" ]; then
        CURL_ARGS+=(--cacert "$CFG_CA_FILE")
    fi
    if [ -n "$data" ]; then
        CURL_ARGS+=(-H 'Content-Type: application/json' --data-binary "$data")
    fi
    if status=$(printf '%s\n' "$CURL_AUTH_LINE" |
        "$FENCE_CURL" "${CURL_ARGS[@]}" -K - "$url" 2>/dev/null); then
        rc=0
    else
        rc=$?
    fi
    REDFISH_RC=$rc
    REDFISH_STATUS=$status
}

redfish_extract_power_state() {
    local body=$1 state=""
    state=$(perl -MJSON::PP -e '
        my $path = shift;
        open my $fh, "<:raw", $path or exit 2;
        local $/;
        my $raw = <$fh>;
        exit 2 unless defined $raw && length($raw) <= 1048576;
        my $j = eval { JSON::PP->new->decode($raw) };
        exit 2 if $@ || ref($j) ne "HASH";
        my $ps = $j->{PowerState};
        exit 2 unless defined $ps && !ref($ps);
        exit 2 unless $ps =~ /\A[A-Za-z]+\z/;
        print $ps;
    ' "$body" 2>/dev/null) || return 1
    printf '%s' "$state"
}

REDFISH_POWER_STATE=""

# Returns 0 with valid known state in REDFISH_POWER_STATE; 1 retryable
# transport/HTTP transient failure; 2 fatal config/auth/malformed failure.
redfish_get_state() {
    local body="$FENCE_TMP/redfish-get.json"
    local state=""
    : > "$body"
    redfish_curl GET "$GET_URL" "" "$body"
    if [ "$REDFISH_RC" -ne 0 ]; then
        return 1
    fi
    case "$REDFISH_STATUS" in
        200) ;;
        429|500|502|503|504) return 1 ;;
        *) return 2 ;;
    esac
    if ! state=$(redfish_extract_power_state "$body"); then
        return 2
    fi
    case "$state" in
        Off|On|PoweringOn|PoweringOff|Paused)
            REDFISH_POWER_STATE=$state
            return 0
            ;;
        *)
            return 2
            ;;
    esac
}

deadline=$((SECONDS + CFG_VERIFY_TIMEOUT))

initial_state=""
while :; do
    if redfish_get_state; then
        initial_state=$REDFISH_POWER_STATE
        break
    else
        q_rc=$?
    fi
    if [ "$q_rc" -eq 2 ]; then
        fence_die "Redfish power state query failed or returned an invalid/unknown state"
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        fence_die "Redfish power state query timed out"
    fi
    sleep "$CFG_POLL_INTERVAL"
done

if [ "$initial_state" = "Off" ]; then
    exit 0
fi

action_body="$FENCE_TMP/redfish-post.out"
: > "$action_body"
redfish_curl POST "$POST_URL" "{\"ResetType\":\"$CFG_RESET_TYPE\"}" "$action_body"
if [ "$REDFISH_RC" -eq 0 ]; then
    case "$REDFISH_STATUS" in
        200|202|204) ;;
        429|500|502|503|504) ;;
        *) fence_die "Redfish reset request rejected (HTTP $REDFISH_STATUS)" ;;
    esac
fi

while :; do
    if redfish_get_state; then
        if [ "$REDFISH_POWER_STATE" = "Off" ]; then
            exit 0
        fi
    else
        q_rc=$?
        if [ "$q_rc" -eq 2 ]; then
            fence_die "Redfish verification returned an invalid/unknown state"
        fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        fence_die "Redfish reset not confirmed Off within ${CFG_VERIFY_TIMEOUT}s"
    fi
    sleep "$CFG_POLL_INTERVAL"
done
