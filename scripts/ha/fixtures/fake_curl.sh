#!/bin/bash
# Fake curl stub for offline fencing provider tests (W252). Test-only.
# Logs sanitized argv plus a SHA-256 hash of stdin config (never raw secrets)
# and simulates Redfish GET/POST flows via FAKE_CURL_MODE.
set -euo pipefail
export LC_ALL=C

log=${FAKE_CURL_LOG:?FAKE_CURL_LOG is required}
mode=${FAKE_CURL_MODE:-off_after_reset}
counter="${FAKE_CURL_COUNTER:-$log.counter}"
state="${FAKE_CURL_STATE_FILE:-$log.state}"

sha256_text() {
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(printf '%s' "$1" | sha256sum | awk '{print $1}')
    else
        out=$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}')
    fi
    printf '%s' "$out"
}

stdin_line=""
IFS= read -r stdin_line || true
stdin_hash=$(sha256_text "$stdin_line")
has_user=0
case "$stdin_line" in
    'user = "'*) has_user=1 ;;
esac
unset stdin_line
while IFS= read -r _drain || [ -n "${_drain:-}" ]; do
    :
done

n=0
if [ -f "$counter" ]; then
    n=$(cat "$counter")
fi
n=$((n + 1))
printf '%s\n' "$n" > "$counter"

method="GET"
url=""
out_file=""
data=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-X" ]; then
        method=$arg
    fi
    if [ "$prev" = "-o" ]; then
        out_file=$arg
    fi
    if [ "$prev" = "--data-binary" ]; then
        data=$arg
    fi
    prev=$arg
done
for arg in "$@"; do
    url=$arg
done

{
    printf 'CALL %s\n' "$n"
    for arg in "$@"; do
        printf 'ARG %s\n' "$arg"
    done
    printf 'METHOD %s\n' "$method"
    printf 'URL %s\n' "$url"
    printf 'DATA %s\n' "$data"
    printf 'STDIN_SHA256 %s\n' "$stdin_hash"
    printf 'STDIN_HAS_USER %s\n' "$has_user"
} >> "$log"

write_body() {
    local body=$1
    if [ -n "$out_file" ]; then
        printf '%s' "$body" > "$out_file"
    fi
}

state_get() {
    if [ -f "$state" ]; then
        cat "$state"
    else
        printf 'on'
    fi
}

state_set() {
    printf '%s' "$1" > "$state"
}

emit() {
    local code=$1 body=$2
    write_body "$body"
    printf '%s' "$code"
}

if [ "$method" = "GET" ]; then
    case "$mode" in
        already_off)
            emit 200 '{"PowerState":"Off"}'
            ;;
        off_after_reset)
            if [ "$(state_get)" = "off" ]; then
                emit 200 '{"PowerState":"Off"}'
            else
                emit 200 '{"PowerState":"On"}'
            fi
            ;;
        off_after_two_gets)
            st=$(state_get)
            case "$st" in
                reset)
                    state_set off
                    emit 200 '{"PowerState":"PoweringOff"}'
                    ;;
                off)
                    emit 200 '{"PowerState":"Off"}'
                    ;;
                *)
                    emit 200 '{"PowerState":"On"}'
                    ;;
            esac
            ;;
        stay_on|stays_on|post_401|post_500_then_off|post_timeout_then_off)
            if [ "$mode" = "post_500_then_off" ] || [ "$mode" = "post_timeout_then_off" ]; then
                if [ "$(state_get)" = "off" ]; then
                    emit 200 '{"PowerState":"Off"}'
                else
                    emit 200 '{"PowerState":"On"}'
                fi
            else
                emit 200 '{"PowerState":"On"}'
            fi
            ;;
        get_timeout)
            exit 28
            ;;
        get_500)
            emit 500 '{}'
            ;;
        get_malformed)
            emit 200 '{"PowerState":'
            ;;
        get_unknown)
            emit 200 '{"PowerState":"Bogus"}'
            ;;
        get_missing_state)
            emit 200 '{}'
            ;;
        *)
            printf 'fake_curl: unknown mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
    exit 0
fi

if [ "$method" = "POST" ]; then
    case "$mode" in
        already_off)
            emit 409 '{}'
            ;;
        off_after_reset)
            state_set off
            emit 204 ''
            ;;
        off_after_two_gets)
            state_set reset
            emit 202 ''
            ;;
        stay_on|stays_on)
            emit 204 ''
            ;;
        post_401)
            emit 401 '{}'
            ;;
        post_500_then_off)
            state_set off
            emit 500 '{}'
            ;;
        post_timeout_then_off)
            state_set off
            exit 28
            ;;
        *)
            printf 'fake_curl: unsupported POST mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
    exit 0
fi

exit 91
