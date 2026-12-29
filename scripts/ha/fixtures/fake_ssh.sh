#!/bin/bash
# Fake ssh stub for offline fencing provider tests (W252). Test-only.
# Records argv (including strict options and remote command) and simulates
# kill/verify remote outcomes via FAKE_SSH_MODE.
set -euo pipefail
export LC_ALL=C

log=${FAKE_SSH_LOG:?FAKE_SSH_LOG is required}
mode=${FAKE_SSH_MODE:-present_then_absent}
state="${FAKE_SSH_STATE_FILE:-$log.state}"

{
    printf 'CALL\n'
    for arg in "$@"; do
        printf 'ARG %s\n' "$arg"
    done
} >> "$log"

remote_cmd=""
for arg in "$@"; do
    remote_cmd=$arg
done
case "$remote_cmd" in
    *pkill*)
        kind="kill"
        ;;
    *pgrep*)
        kind="verify"
        ;;
    *)
        printf 'fake_ssh: unexpected remote command\n' >&2
        exit 91
        ;;
esac

state_get() {
    if [ -f "$state" ]; then
        cat "$state"
    else
        printf 'running'
    fi
}
state_set() {
    printf '%s' "$1" > "$state"
}

if [ "$kind" = "kill" ]; then
    case "$mode" in
        absent|always_present|always_present_no_kill)
            exit 0
            ;;
        present_then_absent)
            state_set killed
            exit 0
            ;;
        kill_timeout_then_absent)
            state_set killed
            sleep 5
            exit 0
            ;;
        kill_fail_then_absent)
            exit 255
            ;;
        conn_fail)
            exit 255
            ;;
        verify_malformed|verify_error_remote)
            exit 0
            ;;
        *)
            printf 'fake_ssh: unknown kill mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
fi

if [ "$kind" = "verify" ]; then
    case "$mode" in
        absent|kill_fail_then_absent)
            printf 'absent\n'
            exit 0
            ;;
        present_then_absent)
            if [ "$(state_get)" = "killed" ]; then
                printf 'absent\n'
            else
                printf 'present\n'
            fi
            exit 0
            ;;
        kill_timeout_then_absent)
            if [ "$(state_get)" = "killed" ]; then
                printf 'absent\n'
            else
                printf 'present\n'
            fi
            exit 0
            ;;
        always_present|always_present_no_kill)
            printf 'present\n'
            exit 0
            ;;
        conn_fail)
            exit 255
            ;;
        verify_malformed)
            printf 'maybe\n'
            exit 0
            ;;
        verify_error_remote)
            exit 127
            ;;
        *)
            printf 'fake_ssh: unknown verify mode %s\n' "$mode" >&2
            exit 91
            ;;
    esac
fi

exit 91
