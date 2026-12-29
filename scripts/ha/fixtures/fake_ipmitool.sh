#!/bin/bash
# Fake ipmitool stub for offline fencing provider tests (W252). Test-only.
# Logs sanitized argv plus SHA-256 of IPMI_PASSWORD (never the raw value).
set -euo pipefail
export LC_ALL=C

log=${FAKE_IPMI_LOG:?FAKE_IPMI_LOG is required}
mode=${FAKE_IPMI_MODE:-off_after_power}
state="${FAKE_IPMI_STATE_FILE:-$log.state}"

sha256_text() {
    local out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(printf '%s' "$1" | sha256sum | awk '{print $1}')
    else
        out=$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}')
    fi
    printf '%s' "$out"
}

pw_hash="none"
pw_present=0
if [ "${IPMI_PASSWORD+x}" = "x" ]; then
    pw_present=1
    pw_hash=$(sha256_text "$IPMI_PASSWORD")
fi

{
    printf 'CALL\n'
    for arg in "$@"; do
        printf 'ARG %s\n' "$arg"
    done
    printf 'ENV_PW_PRESENT %s\n' "$pw_present"
    printf 'ENV_PW_SHA256 %s\n' "$pw_hash"
} >> "$log"

sub=""
for arg in "$@"; do
    case "$arg" in
        status|off) sub=$arg ;;
    esac
done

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

if [ "$sub" = "status" ]; then
    case "$mode" in
        already_off)
            printf 'Chassis Power is off\n'
            exit 0
            ;;
        off_after_power|action_timeout_then_off|action_error_then_off)
            if [ "$(state_get)" = "off" ]; then
                printf 'Chassis Power is off\n'
            else
                printf 'Chassis Power is on\n'
            fi
            exit 0
            ;;
        stay_on|stays_on|action_stuck_on)
            printf 'Chassis Power is on\n'
            exit 0
            ;;
        status_error)
            exit 1
            ;;
        status_malformed)
            printf 'garbage output\n'
            exit 0
            ;;
        status_timeout)
            sleep 5
            exit 0
            ;;
        *)
            printf 'fake_ipmitool: unknown mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
fi

if [ "$sub" = "off" ]; then
    case "$mode" in
        already_off)
            exit 1
            ;;
        off_after_power)
            state_set off
            printf 'Chassis Power Control: Down/Off\n'
            exit 0
            ;;
        stay_on|stays_on)
            printf 'Chassis Power Control: Down/Off\n'
            exit 0
            ;;
        action_error_then_off)
            state_set off
            exit 1
            ;;
        action_timeout_then_off)
            state_set off
            sleep 5
            exit 0
            ;;
        action_stuck_on)
            exit 1
            ;;
        *)
            printf 'fake_ipmitool: unsupported off mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
fi

printf 'fake_ipmitool: unexpected arguments\n' >&2
exit 91
