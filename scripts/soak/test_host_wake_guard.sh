#!/usr/bin/env bash
# Offline tests for scripts/soak/host_wake_guard.sh (W169).
#
# Uses temporary directories, synthetic pmsset-style logs, and PATH shims for
# uname/pmset/ioreg/systemd-inhibit/date so the guard can be tested on macOS
# and Linux without touching real host power settings or the soak containers.
# Covers preflight (clean/battery/lid/caffeinate/preflight-file), minimal
# Linux checks, pmset/monitor log verification (clean, W139 clamshell gap,
# idle sleep, max-sleep-s, window filters, incomplete sleep, missing/bad
# input), and short watch runs (clean, wall-clock gap, lid close, dirty start,
# --allow-battery, running status, TERM stop/cleanup). Watch tests use a 1s
# interval/duration and take only a few seconds total.
#
# Bash 3.2 compatible. Requires python3 (helper script + JSON assertions).

set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
GUARD="$SCRIPT_DIR/host_wake_guard.sh"
HELPER="$SCRIPT_DIR/host_wake_guard.py"

usage() {
    cat <<'EOF'
Usage: test_host_wake_guard.sh [--help]

Run offline tests for scripts/soak/host_wake_guard.sh (PATH shims/synthetic
fixtures in temp dirs; no real host power changes, server, soak or Docker).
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

if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: error: python3 is required for offline host wake guard tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
for f in "$GUARD" "$HELPER"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-host-wake-guard-test.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)
BG_PID=""
cleanup() {
    if [ -n "${BG_PID:-}" ]; then
        kill "$BG_PID" 2>/dev/null || true
    fi
    if [ -n "${TMPROOT:-}" ] && [ -d "$TMPROOT" ]; then
        rm -rf "$TMPROOT"
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

SHIMS="$TMPROOT/shims"
PMSET_DIR="$TMPROOT/pmset"
IOREG_FILE="$TMPROOT/ioreg.txt"
INHIBIT_FILE="$TMPROOT/inhibit.txt"
DATE_OFFSET_FILE="$TMPROOT/date-offset.txt"
SYSFS_EMPTY="$TMPROOT/sysfs-empty"
SYSFS_BAT="$TMPROOT/sysfs-bat"
PROC_EMPTY="$TMPROOT/proc-empty"
PROC_LID="$TMPROOT/proc-lid"
OUT="$TMPROOT/stdout"
ERR="$TMPROOT/stderr"
mkdir -p "$SHIMS" "$PMSET_DIR" "$SYSFS_EMPTY" "$PROC_EMPTY" "$SYSFS_BAT" "$PROC_LID"

cat > "$SHIMS/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -s) printf '%s\n' "${FAKE_UNAME_S:-Darwin}" ;;
    -m) printf 'arm64\n' ;;
    -sm) printf '%s arm64\n' "${FAKE_UNAME_S:-Darwin}" ;;
    *) exec /bin/uname "$@" ;;
esac
EOF
cat > "$SHIMS/pmset" <<'EOF'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
    "-g batt") cat "${FAKE_PMSET_DIR:?}/batt.txt" ;;
    "-g assertions") cat "${FAKE_PMSET_DIR:?}/assertions.txt" ;;
    "-g log") cat "${FAKE_PMSET_DIR:?}/log.txt" ;;
    *)
        echo "fake pmset: unsupported args: $*" >&2
        exit 1
        ;;
esac
EOF
cat > "$SHIMS/ioreg" <<'EOF'
#!/usr/bin/env bash
cat "${FAKE_IOREG_FILE:?}"
EOF
cat > "$SHIMS/systemd-inhibit" <<'EOF'
#!/usr/bin/env bash
cat "${FAKE_SYSTEMD_INHIBIT_FILE:?}"
EOF
cat > "$SHIMS/date" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
offset=0
if [ -n "${FAKE_DATE_OFFSET_FILE:-}" ] && [ -f "$FAKE_DATE_OFFSET_FILE" ]; then
    offset="$(cat "$FAKE_DATE_OFFSET_FILE" 2>/dev/null || echo 0)"
fi
if [ "$offset" = "0" ]; then
    exec /bin/date "$@"
fi
case "${1:-}" in
    +%s)
        python3 -c 'import sys, time; print(int(time.time()) + int(sys.argv[1]))' "$offset"
        ;;
    -u)
        if [ "${2:-}" = "+%Y-%m-%dT%H:%M:%SZ" ]; then
            python3 -c 'import sys, time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(time.time()) + int(sys.argv[1]))))' "$offset"
        else
            exec /bin/date "$@"
        fi
        ;;
    *)
        exec /bin/date "$@"
        ;;
esac
EOF
chmod +x "$SHIMS/uname" "$SHIMS/pmset" "$SHIMS/ioreg" "$SHIMS/systemd-inhibit" "$SHIMS/date"

PASS=0
FAIL=0
RC=0

ok() {
    PASS=$((PASS + 1))
    printf 'ok %d - %s\n' "$PASS" "$1"
}

not_ok() {
    FAIL=$((FAIL + 1))
    printf 'not ok - %s\n' "$1" >&2
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" >&2
    fi
}

check_rc() {
    local expected="$1" label="$2"
    if [ "$RC" -eq "$expected" ]; then
        ok "$label (rc=$RC)"
    else
        not_ok "$label: expected rc=$expected got rc=$RC" "stdout: $(cat "$OUT" 2>/dev/null) stderr: $(cat "$ERR" 2>/dev/null)"
    fi
}

check_contains() {
    local file="$1" needle="$2" label="$3"
    if grep -qF -- "$needle" "$file"; then
        ok "$label"
    else
        not_ok "$label: missing '$needle' in $file" "$(cat "$file" 2>/dev/null)"
    fi
}

check_out_contains() {
    check_contains "$OUT" "$1" "$2"
}

check_file() {
    local path="$1" label="$2"
    if [ -e "$path" ]; then
        ok "$label"
    else
        not_ok "$label: missing $path"
    fi
}

check_no_file() {
    local path="$1" label="$2"
    if [ ! -e "$path" ]; then
        ok "$label"
    else
        not_ok "$label: unexpected file $path"
    fi
}

check_json_str() {
    local path="$1" key="$2" expected="$3" label="$4" actual=""
    actual="$(python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
value = data.get(sys.argv[2])
if isinstance(value, bool):
    print("true" if value else "false")
else:
    print(value)
' "$path" "$key")"
    if [ "$actual" = "$expected" ]; then
        ok "$label"
    else
        not_ok "$label: key $key expected '$expected' got '$actual'" "$(cat "$path" 2>/dev/null)"
    fi
}

check_json_has_violation() {
    local path="$1" kind="$2" label="$3"
    if python3 - "$path" "$kind" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
kinds = [item.get("kind") for item in data.get("violations", [])]
sys.exit(0 if sys.argv[2] in kinds else 1)
PY
    then
        ok "$label"
    else
        not_ok "$label: missing violation kind '$kind' in $path" "$(cat "$path" 2>/dev/null)"
    fi
}

check_json_checks_nonempty() {
    local path="$1" label="$2"
    if python3 - "$path" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
sys.exit(0 if len(data.get("checks", [])) >= 3 else 1)
PY
    then
        ok "$label"
    else
        not_ok "$label: checks array missing/too short in $path" "$(cat "$path" 2>/dev/null)"
    fi
}

check_json_gap_le_limit() {
    local path="$1" label="$2"
    if python3 - "$path" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
gap = data.get("max_gap_s")
limit = data.get("gap_limit_s")
sys.exit(0 if isinstance(gap, int) and isinstance(limit, int) and 0 <= gap <= limit else 1)
PY
    then
        ok "$label"
    else
        not_ok "$label: max_gap_s exceeds gap_limit_s in $path" "$(cat "$path" 2>/dev/null)"
    fi
}

write_batt_ac() {
    cat > "$PMSET_DIR/batt.txt" <<'EOF'
Now drawing from 'AC Power'
 -InternalBattery-0 (id=24182883)	65%; charging; 1:24 remaining present: true
EOF
}

write_batt_battery() {
    cat > "$PMSET_DIR/batt.txt" <<'EOF'
Now drawing from 'Battery Power'
 -InternalBattery-0 (id=24182883)	53%; discharging; 3:12 remaining present: true
EOF
}

write_batt_ac_discharging() {
    cat > "$PMSET_DIR/batt.txt" <<'EOF'
Now drawing from 'AC Power'
 -InternalBattery-0 (id=24182883)	20%; discharging; 0:45 remaining present: true
EOF
}

write_assertions_active() {
    cat > "$PMSET_DIR/assertions.txt" <<'EOF'
Assertion status system-wide:
   PreventSystemSleep             1
Listed by owning process:
   pid 23344(caffeinate): [0x000308dc000789f6] 11:55:48 PreventSystemSleep named: "caffeinate command-line tool"
   pid 23344(caffeinate): [0x000308dc000989f7] 11:55:48 UserIsActive named: "caffeinate command-line tool"
EOF
}

write_assertions_missing() {
    cat > "$PMSET_DIR/assertions.txt" <<'EOF'
Assertion status system-wide:
   PreventSystemSleep             0
Listed by owning process:
   pid 369(powerd): [0x00034b2500019649] 01:34:06 PreventUserIdleSystemSleep named: "Powerd - Prevent sleep while display is on"
EOF
}

write_ioreg_open() {
    cat > "$IOREG_FILE" <<'EOF'
    | |   "AppleClamshellCausesSleep" = No
    | |   "AppleClamshellState" = No
EOF
}

write_ioreg_closed() {
    cat > "$IOREG_FILE" <<'EOF'
    | |   "AppleClamshellCausesSleep" = Yes
    | |   "AppleClamshellState" = Yes
EOF
}

write_log_clean() {
    cat > "$PMSET_DIR/log.txt" <<'EOF'
2026-12-01 12:00:00 +0800 Wake               	Wake from Deep Idle [CDNVA] : due to UserActivity Using AC (Charge:100%)
EOF
}

write_inhibit_active() {
    cat > "$INHIBIT_FILE" <<'EOF'
WHO UID USER PID COMM WHAT WHY MODE
root 0 root 1 systemd sleep:idle pgrust soak wake lock block
EOF
}

write_inhibit_empty() {
    cat > "$INHIBIT_FILE" <<'EOF'
WHO UID USER PID COMM WHAT WHY MODE
EOF
}

reset_macos_env() {
    FAKE_UNAME_S="Darwin"
    FAKE_PMSET_DIR="$PMSET_DIR"
    FAKE_IOREG_FILE="$IOREG_FILE"
    FAKE_SYSTEMD_INHIBIT_FILE="$INHIBIT_FILE"
    FAKE_DATE_OFFSET_FILE="$DATE_OFFSET_FILE"
    FAKE_SYSFS="$SYSFS_EMPTY"
    FAKE_PROC="$PROC_EMPTY"
    write_batt_ac
    write_assertions_active
    write_ioreg_open
    write_log_clean
    write_inhibit_active
    rm -f "$DATE_OFFSET_FILE"
}

run_guard() {
    set +e
    PATH="$SHIMS:$PATH" \
    FAKE_UNAME_S="$FAKE_UNAME_S" \
    FAKE_PMSET_DIR="$FAKE_PMSET_DIR" \
    FAKE_IOREG_FILE="$FAKE_IOREG_FILE" \
    FAKE_SYSTEMD_INHIBIT_FILE="$FAKE_SYSTEMD_INHIBIT_FILE" \
    FAKE_DATE_OFFSET_FILE="$FAKE_DATE_OFFSET_FILE" \
    HOST_WAKE_GUARD_SYSFS="$FAKE_SYSFS" \
    HOST_WAKE_GUARD_PROC="$FAKE_PROC" \
    bash "$GUARD" "$@" >"$OUT" 2>"$ERR"
    RC=$?
    set -e
}

# ---------------------------------------------------------------------------
# Help/usage
# ---------------------------------------------------------------------------
reset_macos_env
run_guard --help
check_rc 0 "--help exits 0"
check_out_contains "Usage:" "--help prints usage"
check_out_contains "--verify-log" "--help lists verify-log"

run_guard
check_rc 2 "no action is usage error"
run_guard --bogus
check_rc 2 "unknown option is usage error"
run_guard --watch
check_rc 2 "--watch without --evidence-dir is usage error"
run_guard --status
check_rc 2 "--status without --evidence-dir is usage error"
run_guard --check --watch --evidence-dir "$TMPROOT/x"
check_rc 2 "multiple actions are usage error"
run_guard --check --duration nope
check_rc 2 "invalid duration is usage error"
run_guard --watch --evidence-dir "$TMPROOT/x" --interval 0
check_rc 2 "invalid interval is usage error"
run_guard --verify-log "$TMPROOT/missing.log"
check_rc 3 "verify-log missing file exits 3"
run_guard --preflight-file "$TMPROOT/missing.json"
check_rc 3 "preflight-file missing file exits 3"

# ---------------------------------------------------------------------------
# Preflight (macOS shims)
# ---------------------------------------------------------------------------
reset_macos_env
EV="$TMPROOT/evidence-pre"
run_guard --check --evidence-dir "$EV"
check_rc 0 "preflight clean host passes"
check_out_contains "[PASS] platform:" "preflight platform check"
check_out_contains "[PASS] power:" "preflight AC power check"
check_out_contains "[PASS] clamshell:" "preflight open lid check"
check_out_contains "[PASS] caffeinate:" "preflight caffeinate assertion check"
check_out_contains "result=PASS" "preflight clean summary"
check_file "$EV/host-wake-guard-preflight.json" "preflight JSON written"
check_file "$EV/host-wake-guard-preflight.txt" "preflight text written"
check_json_str "$EV/host-wake-guard-preflight.json" "clean" "true" "preflight JSON clean=true"
check_json_str "$EV/host-wake-guard-preflight.json" "power_source" "ac" "preflight JSON power_source=ac"
check_json_str "$EV/host-wake-guard-preflight.json" "clamshell_state" "open" "preflight JSON clamshell=open"
check_json_str "$EV/host-wake-guard-preflight.json" "caffeinate_active" "active" "preflight JSON caffeinate=active"
check_json_checks_nonempty "$EV/host-wake-guard-preflight.json" "preflight JSON checks array present"
run_guard --preflight-file "$EV/host-wake-guard-preflight.json"
check_rc 0 "preflight-file clean exits 0"
check_out_contains "result=PASS" "preflight-file clean prints PASS"

write_batt_battery
run_guard --check --evidence-dir "$TMPROOT/pre-batt"
check_rc 1 "preflight battery fails by default"
check_out_contains "[FAIL] power:" "preflight battery failure line"
check_json_str "$TMPROOT/pre-batt/host-wake-guard-preflight.json" "clean" "false" "preflight battery JSON clean=false"
run_guard --preflight-file "$TMPROOT/pre-batt/host-wake-guard-preflight.json"
check_rc 1 "preflight-file dirty exits 1"
run_guard --check --allow-battery --evidence-dir "$TMPROOT/pre-batt-allow"
check_rc 0 "--check --allow-battery warns and passes"
check_out_contains "[WARN] power:" "--allow-battery warning line"
check_json_str "$TMPROOT/pre-batt-allow/host-wake-guard-preflight.json" "allow_battery" "1" "allow-battery recorded in JSON"

write_batt_ac_discharging
run_guard --check
check_rc 1 "preflight AC-but-discharging fails"
check_out_contains "[FAIL] power:" "preflight discharging failure line"

write_batt_ac
write_ioreg_closed
run_guard --check --evidence-dir "$TMPROOT/pre-lid"
check_rc 1 "preflight closed lid fails"
check_out_contains "[FAIL] clamshell:" "preflight closed lid failure line"
check_json_str "$TMPROOT/pre-lid/host-wake-guard-preflight.json" "clamshell_state" "closed" "preflight JSON clamshell=closed"
run_guard --check --allow-battery
check_rc 1 "--allow-battery does not bypass closed lid"
write_ioreg_open

write_assertions_missing
run_guard --check
check_rc 1 "preflight missing caffeinate assertion fails"
check_out_contains "[FAIL] caffeinate:" "preflight caffeinate failure line"
write_assertions_active

# ---------------------------------------------------------------------------
# Preflight (minimal Linux shims)
# ---------------------------------------------------------------------------
reset_macos_env
FAKE_UNAME_S="Linux"
FAKE_SYSFS="$SYSFS_EMPTY"
FAKE_PROC="$PROC_EMPTY"
write_inhibit_active
run_guard --check --evidence-dir "$TMPROOT/pre-linux"
check_rc 0 "preflight Linux clean (no battery, inhibitor active) passes"
check_out_contains "platform=linux" "preflight Linux platform reported"
check_out_contains "[PASS] wake_lock:" "preflight Linux inhibitor pass"
check_out_contains "[PASS] clamshell: no lid state interface" "preflight Linux headless lid accepted"
check_json_str "$TMPROOT/pre-linux/host-wake-guard-preflight.json" "platform" "linux" "preflight Linux JSON platform=linux"

write_inhibit_empty
run_guard --check
check_rc 1 "preflight Linux missing inhibitor fails"
check_out_contains "[FAIL] wake_lock:" "preflight Linux inhibitor failure line"
run_guard --check --allow-no-inhibitor
check_rc 0 "preflight Linux --allow-no-inhibitor warns and passes"
check_out_contains "[WARN] wake_lock:" "preflight Linux inhibitor warning line"

write_inhibit_active
mkdir -p "$SYSFS_BAT/class/power_supply/BAT0" "$SYSFS_BAT/class/power_supply/AC"
printf 'Battery\n' > "$SYSFS_BAT/class/power_supply/BAT0/type"
printf 'Discharging\n' > "$SYSFS_BAT/class/power_supply/BAT0/status"
printf 'Mains\n' > "$SYSFS_BAT/class/power_supply/AC/type"
printf '0\n' > "$SYSFS_BAT/class/power_supply/AC/online"
FAKE_SYSFS="$SYSFS_BAT"
run_guard --check
check_rc 1 "preflight Linux discharging battery fails"
check_out_contains "[FAIL] power:" "preflight Linux battery failure line"
run_guard --check --allow-battery
check_rc 0 "preflight Linux --allow-battery warns and passes"

mkdir -p "$PROC_LID/acpi/button/lid/LID0"
printf 'closed\n' > "$PROC_LID/acpi/button/lid/LID0/state"
FAKE_SYSFS="$SYSFS_EMPTY"
FAKE_PROC="$PROC_LID"
run_guard --check
check_rc 1 "preflight Linux closed lid fails"
check_out_contains "[FAIL] clamshell:" "preflight Linux lid failure line"

# ---------------------------------------------------------------------------
# --verify-log: pmset fixtures
# ---------------------------------------------------------------------------
reset_macos_env
LOG_CLEAN="$TMPROOT/log-clean.txt"
cat > "$LOG_CLEAN" <<'EOF'
2026-12-23 18:00:00 +0800 Wake               	Wake from Deep Idle [CDNVA] : due to UserActivity Using AC (Charge:100%)
2026-12-23 18:00:01 +0800 Assertions          	PID 426(WindowServer) Created UserIsActive "test"
EOF
run_guard --verify-log "$LOG_CLEAN" --evidence-dir "$TMPROOT/verify-clean"
check_rc 0 "verify-log clean pmset log passes"
check_out_contains "result=PASS" "verify-log clean result PASS"
check_out_contains "max_sleep_s=0" "verify-log clean max_sleep_s=0"
check_file "$TMPROOT/verify-clean/host-wake-guard-verify.json" "verify JSON written"
check_file "$TMPROOT/verify-clean/host-wake-guard-verify.txt" "verify text written"
check_json_str "$TMPROOT/verify-clean/host-wake-guard-verify.json" "source_format" "pmset" "verify JSON source_format=pmset"
check_json_str "$TMPROOT/verify-clean/host-wake-guard-verify.json" "clean" "true" "verify clean JSON clean=true"

LOG_W139="$TMPROOT/log-w139.txt"
cat > "$LOG_W139" <<'EOF'
2026-12-23 10:39:34 +0800 Sleep               	Entering DarkWake state due to 'Clamshell Sleep':TCPKeepAlive=active Using AC (Charge:53%)
2026-12-23 10:39:39 +0800 Sleep               	Entering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:53%) 2 secs
2026-12-23 10:39:41 +0800 DarkWake            	DarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty centauri-beta/ Using BATT (Charge:53%) 5 secs
2026-12-23 10:39:46 +0800 Sleep               	Entering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using Batt (Charge:53%) 235 secs
2026-12-23 14:22:43 +0800 Wake                	Wake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) lid SMC.OutboxNotEmpty RTP.multi-touch/HID Activity Using BATT (Charge:53%)
EOF
run_guard --verify-log "$LOG_W139" --evidence-dir "$TMPROOT/verify-w139"
check_rc 1 "verify-log W139 clamshell sleep fails"
check_out_contains "max_sleep_s=13389" "verify-log W139 episode 13389s"
check_out_contains "clamshell_events=2" "verify-log W139 clamshell count 2"
check_out_contains "sleep_events=2" "verify-log W139 sleep count 2"
check_out_contains "wake_events=1" "verify-log W139 full wake count 1"
check_out_contains "darkwake_events=1" "verify-log W139 darkwake count 1"
check_out_contains "result=FAIL" "verify-log W139 result FAIL"
check_json_str "$TMPROOT/verify-w139/host-wake-guard-verify.json" "max_sleep_s" "13389" "verify W139 JSON max_sleep_s=13389"
check_json_str "$TMPROOT/verify-w139/host-wake-guard-verify.json" "clamshell_events" "2" "verify W139 JSON clamshell_events=2"
check_json_str "$TMPROOT/verify-w139/host-wake-guard-verify.json" "clean" "false" "verify W139 JSON clean=false"
check_json_has_violation "$TMPROOT/verify-w139/host-wake-guard-verify.json" "sleep_interval" "verify W139 JSON sleep_interval violation"
check_json_has_violation "$TMPROOT/verify-w139/host-wake-guard-verify.json" "clamshell_sleep" "verify W139 JSON clamshell violation"

# W139 event epochs: sleep/clamshell window starts 10:39:34 +0800 (02:39:34Z),
# wake is 14:22:43 +0800 (06:22:43Z). Use Python for portable epoch math.
W139_AFTER_WAKE="$(python3 -c '
import datetime
print(int(datetime.datetime.strptime("2026-12-23 14:22:44 +0800", "%Y-%m-%d %H:%M:%S %z").timestamp()))
')"
run_guard --verify-log "$LOG_W139" --since "$W139_AFTER_WAKE"
check_rc 0 "verify-log W139 ignored when window starts after wake"
check_out_contains "in_window=0" "verify-log W139 window filter excludes events"
W139_AT_SLEEP="$(python3 -c '
import datetime
print(int(datetime.datetime.strptime("2026-12-23 10:39:34 +0800", "%Y-%m-%d %H:%M:%S %z").timestamp()))
')"
run_guard --verify-log "$LOG_W139" --since "$W139_AT_SLEEP"
check_rc 1 "verify-log W139 fails when window starts at clamshell event"

LOG_IDLE="$TMPROOT/log-idle.txt"
cat > "$LOG_IDLE" <<'EOF'
2026-12-23 10:00:00 +0800 Sleep               	Entering Sleep state due to 'Idle Sleep': Using AC (Charge:100%)
2026-12-23 10:02:20 +0800 Wake                	Wake from Deep Idle [CDNVA] : due to UserActivity Using AC (Charge:100%)
EOF
run_guard --verify-log "$LOG_IDLE"
check_rc 1 "verify-log idle sleep (140s) fails default max-sleep-s=0"
check_out_contains "max_sleep_s=140" "verify-log idle sleep reports 140s"
run_guard --verify-log "$LOG_IDLE" --max-sleep-s 200
check_rc 0 "verify-log idle sleep passes with --max-sleep-s 200"
check_out_contains "result=PASS" "verify-log idle allowed result PASS"

LOG_INCOMPLETE="$TMPROOT/log-incomplete.txt"
cat > "$LOG_INCOMPLETE" <<'EOF'
2026-12-23 10:00:00 +0800 Sleep               	Entering Sleep state due to 'Idle Sleep': Using AC (Charge:100%)
EOF
INCOMPLETE_UNTIL="$(python3 -c '
import datetime
print(int(datetime.datetime.strptime("2026-12-23 10:01:40 +0800", "%Y-%m-%d %H:%M:%S %z").timestamp()))
')"
run_guard --verify-log "$LOG_INCOMPLETE" --until "$INCOMPLETE_UNTIL" --max-sleep-s 200 --evidence-dir "$TMPROOT/verify-incomplete"
check_rc 1 "verify-log incomplete sleep fails even under max-sleep-s"
check_out_contains "incomplete=yes" "verify-log incomplete flagged"
check_json_str "$TMPROOT/verify-incomplete/host-wake-guard-verify.json" "incomplete_sleep" "true" "verify incomplete JSON incomplete_sleep=true"
check_json_has_violation "$TMPROOT/verify-incomplete/host-wake-guard-verify.json" "incomplete_sleep" "verify incomplete JSON violation"

printf 'not a pmset log\n' > "$TMPROOT/not-a-log.txt"
run_guard --verify-log "$TMPROOT/not-a-log.txt"
check_rc 3 "verify-log unrecognized text exits 3"
: > "$TMPROOT/empty.log"
run_guard --verify-log "$TMPROOT/empty.log"
check_rc 3 "verify-log empty file exits 3"

# ---------------------------------------------------------------------------
# --watch: clean short run, status, monitor-log verification, cleanup
# ---------------------------------------------------------------------------
reset_macos_env
W_CLEAN="$TMPROOT/watch-clean"
run_guard --watch --evidence-dir "$W_CLEAN" --duration 1s --interval 1
check_rc 0 "watch clean 1s run exits 0"
check_out_contains "status=completed clean=true" "watch clean summary completed/clean"
check_file "$W_CLEAN/host-wake-guard.json" "watch JSON written"
check_file "$W_CLEAN/host-wake-guard.log" "watch log written"
check_no_file "$W_CLEAN/host-wake-guard.pid" "watch pid file cleaned up"
check_json_str "$W_CLEAN/host-wake-guard.json" "schema" "pgrust-host-wake-guard/1" "watch JSON schema"
check_json_str "$W_CLEAN/host-wake-guard.json" "status" "completed" "watch JSON completed"
check_json_str "$W_CLEAN/host-wake-guard.json" "clean" "true" "watch JSON clean=true"
check_json_str "$W_CLEAN/host-wake-guard.json" "power_source" "ac" "watch JSON power ac"
check_json_str "$W_CLEAN/host-wake-guard.json" "clamshell_state" "open" "watch JSON clamshell open"
check_json_gap_le_limit "$W_CLEAN/host-wake-guard.json" "watch JSON max_gap_s within gap_limit_s"
check_json_str "$W_CLEAN/host-wake-guard.json" "violation_count" "0" "watch JSON zero violations"
check_contains "$W_CLEAN/host-wake-guard.log" "event=start" "watch log start event"
check_contains "$W_CLEAN/host-wake-guard.log" "event=sample" "watch log sample event"
check_contains "$W_CLEAN/host-wake-guard.log" "event=end status=completed clean=true" "watch log end event"
run_guard --status --evidence-dir "$W_CLEAN"
check_rc 0 "status clean completed exits 0"
check_out_contains "status=completed clean=true" "status prints completed/clean"
check_out_contains "result=PASS" "status prints PASS"
run_guard --verify-log "$W_CLEAN/host-wake-guard.log"
check_rc 0 "verify-log clean monitor log passes"
check_out_contains "format=monitor" "verify-log identifies monitor log"
check_out_contains "result=PASS" "verify-log clean monitor result PASS"

# Wall-clock jump simulation: fake date adds +20s after the first sample.
reset_macos_env
W_GAP="$TMPROOT/watch-gap"
( sleep 0.4; printf '20\n' > "$DATE_OFFSET_FILE" ) &
BG_PID=$!
run_guard --watch --evidence-dir "$W_GAP" --duration 5s --interval 1 --max-gap 5
wait "$BG_PID" 2>/dev/null || true
BG_PID=""
check_rc 1 "watch wall-clock gap exits 1"
check_out_contains "status=failed clean=false" "watch gap summary failed"
check_json_str "$W_GAP/host-wake-guard.json" "status" "failed" "watch gap JSON failed"
check_json_str "$W_GAP/host-wake-guard.json" "clean" "false" "watch gap JSON clean=false"
check_json_has_violation "$W_GAP/host-wake-guard.json" "wall_gap" "watch gap JSON wall_gap violation"
check_contains "$W_GAP/host-wake-guard.log" "event=violation kind=wall_gap" "watch gap log violation"
run_guard --status --evidence-dir "$W_GAP"
check_rc 1 "status dirty gap run exits 1"
check_out_contains "result=FAIL" "status dirty gap prints FAIL"
run_guard --verify-log "$W_GAP/host-wake-guard.log"
check_rc 1 "verify-log dirty monitor log fails"
check_out_contains "result=FAIL" "verify-log dirty monitor result FAIL"
rm -f "$DATE_OFFSET_FILE"

# Lid closes during watch (second sample sees closed lid).
reset_macos_env
W_LID="$TMPROOT/watch-lid"
( sleep 0.4; write_ioreg_closed ) &
BG_PID=$!
run_guard --watch --evidence-dir "$W_LID" --duration 5s --interval 1
wait "$BG_PID" 2>/dev/null || true
BG_PID=""
check_rc 1 "watch closed lid mid-run exits 1"
check_out_contains "kind=clamshell_closed" "watch lid violation detail"
check_json_str "$W_LID/host-wake-guard.json" "clamshell_state" "closed" "watch lid JSON clamshell closed"
check_json_str "$W_LID/host-wake-guard.json" "clamshell_closed_seen" "true" "watch lid JSON seen=true"
check_json_has_violation "$W_LID/host-wake-guard.json" "clamshell_closed" "watch lid JSON clamshell violation"
write_ioreg_open

# Dirty start: closed lid at t0 fails fast and cleans up pid file.
reset_macos_env
write_ioreg_closed
W_START="$TMPROOT/watch-dirty-start"
run_guard --watch --evidence-dir "$W_START" --duration 5s --interval 1
check_rc 1 "watch closed lid at start fails fast"
check_json_str "$W_START/host-wake-guard.json" "status" "failed" "watch dirty-start JSON failed"
check_json_has_violation "$W_START/host-wake-guard.json" "clamshell_closed" "watch dirty-start violation"
check_no_file "$W_START/host-wake-guard.pid" "watch dirty-start pid file cleaned"
write_ioreg_open

# Battery allowed explicitly during watch records warning, stays clean.
reset_macos_env
write_batt_battery
W_BATT="$TMPROOT/watch-batt-allow"
run_guard --watch --evidence-dir "$W_BATT" --duration 1s --interval 1 --allow-battery
check_rc 0 "watch battery with --allow-battery passes"
check_json_str "$W_BATT/host-wake-guard.json" "battery_seen" "true" "watch battery JSON battery_seen=true"
check_json_str "$W_BATT/host-wake-guard.json" "allow_battery" "true" "watch battery JSON allow_battery=true"
check_json_str "$W_BATT/host-wake-guard.json" "clean" "true" "watch battery allowed JSON clean=true"
check_contains "$W_BATT/host-wake-guard.log" "event=warning kind=battery" "watch battery allowed logs warning"

# Signal stop + live status + alias --start.
reset_macos_env
W_STOP="$TMPROOT/watch-stop"
PATH="$SHIMS:$PATH" \
FAKE_UNAME_S="$FAKE_UNAME_S" \
FAKE_PMSET_DIR="$FAKE_PMSET_DIR" \
FAKE_IOREG_FILE="$FAKE_IOREG_FILE" \
FAKE_SYSTEMD_INHIBIT_FILE="$FAKE_SYSTEMD_INHIBIT_FILE" \
FAKE_DATE_OFFSET_FILE="$FAKE_DATE_OFFSET_FILE" \
HOST_WAKE_GUARD_SYSFS="$FAKE_SYSFS" \
HOST_WAKE_GUARD_PROC="$FAKE_PROC" \
bash "$GUARD" --start --evidence-dir "$W_STOP" --duration 10s --interval 1 >"$OUT" 2>"$ERR" &
BG_PID=$!
i=0
while { [ ! -f "$W_STOP/host-wake-guard.pid" ] || [ ! -f "$W_STOP/host-wake-guard.json" ]; } && [ "$i" -lt 40 ]; do
    sleep 0.05
    i=$((i + 1))
done
check_file "$W_STOP/host-wake-guard.pid" "watch --start writes pid file"
check_file "$W_STOP/host-wake-guard.json" "watch --start writes initial JSON"
run_guard --status --evidence-dir "$W_STOP"
check_rc 0 "status while running clean exits 0"
check_out_contains "status=running clean=true" "status prints running clean"
kill -TERM "$BG_PID" 2>/dev/null || true
set +e
wait "$BG_PID"
RC=$?
set -e
BG_PID=""
check_rc 0 "watch --start TERM stop exits 0 when clean"
check_json_str "$W_STOP/host-wake-guard.json" "status" "stopped" "watch TERM JSON stopped"
check_json_str "$W_STOP/host-wake-guard.json" "clean" "true" "watch TERM JSON clean=true"
check_json_str "$W_STOP/host-wake-guard.json" "interrupted_signal" "TERM" "watch TERM signal recorded"
check_no_file "$W_STOP/host-wake-guard.pid" "watch TERM pid file cleaned"
run_guard --status --evidence-dir "$W_STOP"
check_rc 0 "status after clean stop exits 0"
check_out_contains "status=stopped clean=true" "status prints stopped clean"

# Stale running JSON (pid dead) must fail status.
python3 - "$W_STOP/host-wake-guard.json" "$TMPROOT/stale.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
data["status"] = "running"
data["pid"] = 999999
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2)
PY
mkdir -p "$TMPROOT/stale-evidence"
cp "$TMPROOT/stale.json" "$TMPROOT/stale-evidence/host-wake-guard.json"
run_guard --status --evidence-dir "$TMPROOT/stale-evidence"
check_rc 1 "status stale running pid exits 1"
check_out_contains "stale=true" "status detects stale running pid"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
cleanup
trap - EXIT HUP INT TERM
printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
