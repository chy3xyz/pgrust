#!/usr/bin/env bash
# host_wake_guard.sh — host-awake preflight, watch/guard, and log verifier for
# clean 24h/72h soak runs (macOS/Darwin and minimal Linux).
#
# Why this exists: on 2026-12-23 the W139 clean 24h soak
# (w139-soak-24h-clean) suffered a ~3.7h sampler gap because the macOS host
# entered Clamshell Sleep at 02:39:34Z and only woke at 06:22:43Z, despite
# `caffeinate -dimsu -t 120000` running. `caffeinate` cannot prevent clamshell
# (lid-close) sleep. This tool does not change analyzer thresholds or the soak
# run itself; it prevents starting/continuing a clean run on an unsafe host and
# records/verifies the host-awake evidence around the run.
#
# Modes:
#   --check [--evidence-dir DIR] [--allow-battery] [--allow-no-inhibitor]
#       One-shot preflight: macOS AC power (battery/discharging fails unless
#       --allow-battery), clamshell state, active caffeinate assertion, recent
#       pmset sleep/clamshell summary. Linux: sysfs power/lid and systemd
#       sleep/idle inhibitor (if systemd-inhibit exists). Optional evidence
#       files: DIR/host-wake-guard-preflight.{json,txt}. Never modifies power
#       settings (no sudo, no pmset writes).
#   --preflight-file FILE
#       Re-check a saved preflight JSON artifact; exits 0 only when clean.
#   --watch, --start --evidence-dir DIR [--duration DUR] [--interval SEC]
#                     [--max-gap SEC] [--max-sleep-s N] [--allow-battery]
#       Foreground watchdog (run with nohup/&). Lightweight polling (default
#       30s, min 1s): records power/clamshell/caffeinate state, wall-clock gap
#       between ticks, fail-fast on battery/discharging (unless
#       --allow-battery), closed lid, lost caffeinate, any gap > --max-gap
#       (default interval+5s), and (macOS) pmset sleep/clamshell events in the
#       window. Writes DIR/host-wake-guard.{json,log,pid}; exits 0 when clean
#       (duration reached or stopped by TERM/INT), 1 on any violation.
#   --status --evidence-dir DIR
#       Read-only summary of DIR/host-wake-guard.json (+ pid liveness). Exit 0
#       if running clean or completed/stopped clean; 1 if dirty/stale; 3 if
#       the JSON is missing/unreadable.
#   --verify-log FILE [--since EPOCH|ISO] [--until EPOCH|ISO]
#                  [--max-sleep-s N] [--evidence-dir DIR]
#       Verify a saved `pmset -g log` capture or host-wake-guard.log for sleep
#       intervals / Clamshell Sleep / Wake events inside the window. Default
#       --max-sleep-s 0 and any clamshell event fails. Optional evidence:
#       DIR/host-wake-guard-verify.{json,txt}. Exit 0 clean, 1 violation/sleep,
#       2 usage, 3 missing/unparseable input.
#
# Exit codes: 0 clean/pass, 1 fail/violation, 2 usage/config error, 3
# prerequisite/runtime error (missing tool/file).
#
# Environment overrides (mainly for tests): HOST_WAKE_GUARD_SYSFS (default
# /sys) and HOST_WAKE_GUARD_PROC (default /proc) root paths for Linux sysfs/
# ACPI checks. Bash 3.2 compatible; Python 3 stdlib helper
# scripts/soak/host_wake_guard.py required for log/JSON operations.
#
# See docs/production/soak-and-connection-testing.md and
# docs/runbooks/soak-host-wake-guard.md for the clean-run runbook.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD_PY="$SCRIPT_DIR/host_wake_guard.py"

EX_USAGE=2
EX_PREREQ=3

MODE=""
ACTION_SET=0
EVIDENCE_DIR=""
VERIFY_FILE=""
PREFLIGHT_FILE=""
DURATION_SECONDS=0
INTERVAL=30
MAX_GAP_OPT=""
MAX_SLEEP_S=0
SINCE_OPT=""
UNTIL_OPT=""
ALLOW_BATTERY=0
ALLOW_NO_INHIBITOR=0

# Runtime state (shared by modes/functions).
OS_NAME=""
PLATFORM=""
TMP_WORK=""
STATE_FILE=""
VIOLATIONS_FILE=""
EVENTS_FILE=""
CHECKS_FILE=""
OUT_TXT=""
LOG_FILE=""
JSON_FILE=""
PID_FILE=""
SLEEP_PID=""
STOP_SIGNAL=""
FIRST_TICK=1
STARTED_EPOCH=0
STARTED_AT=""
ENDED_EPOCH=""
ENDED_AT=""
ELAPSED_S=0
LAST_TICK_EPOCH=0
OBSERVED_MAX_GAP=0
MAX_GAP_LIMIT=0
GUARD_STATUS="running"
CLEAN_WORD="true"
VIOLATION_COUNT=0
BATTERY_SEEN=0
CLAMSHELL_CLOSED_SEEN=0
CAFFEINATE_LOST=0
CLAMSHELL_VIOLATION=0
BATTERY_VIOLATION=0
CAFFEINATE_VIOLATION=0
PMSET_MAX_SLEEP=0
PMSET_TOTAL_SLEEP=0
PMSET_SLEEP_EVENTS=0
PMSET_WAKE=0
PMSET_DARKWAKE=0
PMSET_CLAMSHELL=0
PMSET_INCOMPLETE=0
ST_POWER="unknown"
ST_POWER_DETAIL="none"
ST_BATTERY_BAD=0
ST_CLAMSHELL="unknown"
ST_CLAMSHELL_DETAIL="none"
ST_CAFFEINATE="unknown"
ST_CAFFEINATE_DETAIL="none"
FAILED=0
WARNED=0
RECENT_EVENTS=0
RECENT_SLEEP=0
RECENT_CLAMSHELL=0
RECENT_WAKE=0
RECENT_MAX_SLEEP=0

usage() {
    cat <<'EOF'
Usage:
  scripts/soak/host_wake_guard.sh --help
  scripts/soak/host_wake_guard.sh --check [OPTIONS]
  scripts/soak/host_wake_guard.sh --preflight-file FILE
  scripts/soak/host_wake_guard.sh --watch|--start --evidence-dir DIR [OPTIONS]
  scripts/soak/host_wake_guard.sh --status --evidence-dir DIR
  scripts/soak/host_wake_guard.sh --verify-log FILE [OPTIONS]

Host-awake preflight, monitor/guard, and sleep/clamshell log verifier for
clean 24h/72h soak runs. Never changes host power settings and never touches a
soak container/server; it only reads host wake state and writes guard evidence.

Actions (choose one):
  --check                  Run one-shot host preflight (AC power, lid state,
                           caffeinate/inhibitor, recent pmset sleep summary)
  --preflight-file FILE    Validate a saved preflight JSON; exit 0 iff clean
  --watch, --start         Run foreground monitor until --duration elapses or
                           TERM/INT; fails fast on unsafe host/gap
  --status                 Print read-only summary of DIR/host-wake-guard.json
  --verify-log FILE        Verify saved pmset log or host-wake-guard.log for
                           sleep intervals/Clamshell Sleep/Wake events
  --help, -h               Show this help and exit

Options:
  --evidence-dir DIR       Directory for guard evidence files (required for
                           --watch/--start and --status; optional for
                           --check/--verify-log)
  --duration DUR           Watch duration (default 0 = run until TERM/INT;
                           integer seconds or suffix s/m/h/d, e.g. 24h, 25h)
  --interval SEC           Watch poll interval seconds (default 30, min 1)
  --max-gap SEC            Watch maximum allowed wall-clock seconds between
                           ticks before a host-suspend gap is recorded
                           (default: interval + 5)
  --max-sleep-s N          Allowed sleep interval seconds for --verify-log and
                           watch pmset summary (default 0; any sleep fails)
  --since EPOCH|ISO        Verify events at/after this time (default: file start)
  --until EPOCH|ISO        Verify events at/on/before this time (default: file end)
  --allow-battery          Warn (not fail) on battery/discharging; explicit
                           non-gated override only -- clean soak needs AC
  --allow-no-inhibitor     Linux: warn (not fail) if no systemd sleep/idle
                           block inhibitor is present

Preflight checks:
  * macOS: pmset -g batt must report AC Power and not discharging (battery
    fails unless --allow-battery); ioreg AppleClamshellState must not be Yes;
    pmset -g assertions must show an active caffeinate PreventSystemSleep
    assertion; recent pmset -g log sleep/clamshell events are summarized as a
    warning (historical events before the window do not fail current state).
  * Linux: sysfs battery/AC status and ACPI lid state if present; systemd-inhibit
    sleep/idle block inhibitor when systemd-inhibit exists (fail unless
    --allow-no-inhibitor; warn if systemd-inhibit is absent).
  * Other OSes fail preflight. Missing prerequisite tools fail/watch exit 3.
  * Owner action for macOS lid sleep cannot be automated: keep the lid open on
    AC power, or run `sudo pmset -a disablesleep 1` manually (and restore it
    later), or use a dedicated Linux host/VM with wake lock/never-suspend.

Watch evidence:
  DIR/host-wake-guard.pid, DIR/host-wake-guard.log (start/sample/violation/end
  lines; pmset sleep/wake/clamshell counts), DIR/host-wake-guard.json
  (schema pgrust-host-wake-guard/1: status, clean, started/ended, elapsed,
  max_gap_s, gap_limit_s, power_source, clamshell_state, caffeinate status,
  pmset counts/max_sleep_s, violations[]). Exit 0 clean, 1 violation, 3
  prerequisite/runtime error. Clean watch example (macOS): start caffeinate
  with -t covering hold+margin, `--check`, then `--watch --duration 25h` in the
  background and inspect `--status`/`--verify-log` after collection.

Verify-log evidence:
  Parses macOS pmset lines (`Entering Sleep state`, `Clamshell Sleep`,
  `Wake from`, `DarkWake from`) or host-wake-guard.log (`event=violation`,
  `event=end`), computes max continuous sleep episode (spanning DarkWake
  cycles), total sleep-state time, and event counts. Any sleep episode over
  --max-sleep-s, any clamshell event, or an incomplete sleep episode fails
  (exit 1). Saved evidence (when --evidence-dir is given):
  DIR/host-wake-guard-verify.{json,txt}.

Typical clean 24h/72h run on macOS:
  scripts/soak/host_wake_guard.sh --check --evidence-dir DIR
  scripts/soak/host_wake_guard.sh --preflight-file DIR/host-wake-guard-preflight.json
  nohup scripts/soak/host_wake_guard.sh --watch --evidence-dir DIR \
    --duration 25h --interval 30 > DIR/watch.stdout 2>&1 &
  # ... start linux_container_soak.sh/soak_long.sh; after completion/collect ...
  scripts/soak/host_wake_guard.sh --status --evidence-dir DIR
  scripts/soak/host_wake_guard.sh --verify-log DIR/host-wake-guard.log \
    --evidence-dir DIR
  pmset -g log > DIR/pmset-at-end.log
  scripts/soak/host_wake_guard.sh --verify-log DIR/pmset-at-end.log \
    --since START_EPOCH --evidence-dir DIR

Exit codes: 0 clean/pass; 1 fail/violation/threshold; 2 usage error;
3 prerequisite/runtime error (missing tool or unusable file). Analyzer
thresholds in soak_report.py/soak_long.sh are unchanged by this tool.
EOF
}

usage_error() {
    echo "ERROR: $*" >&2
    echo "Run with --help for usage." >&2
    exit "$EX_USAGE"
}

fail_prereq() {
    echo "ERROR: $*" >&2
    exit "$EX_PREREQ"
}

sanitize() {
    printf '%s' "$1" | tr '\t\r\n' '   '
}

parse_duration() {
    local raw="$1" name="$2" num unit mult
    if [[ ! "$raw" =~ ^([0-9]+)([smhdSMHD])?$ ]]; then
        usage_error "invalid $name: '$raw' (expected integer seconds or suffix s/m/h/d)"
    fi
    num="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[2]:-}"
    case "$unit" in
        d|D) mult=86400 ;;
        h|H) mult=3600 ;;
        m|M) mult=60 ;;
        *) mult=1 ;;
    esac
    PARSED_SECONDS=$((10#$num * mult))
}

set_mode() {
    local new_mode="$1"
    if [ "$ACTION_SET" = "1" ] && [ "$MODE" != "$new_mode" ]; then
        usage_error "only one action may be selected (already '$MODE', got '$new_mode')"
    fi
    MODE="$new_mode"
    ACTION_SET=1
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --check)
                set_mode check; shift ;;
            --preflight-file)
                [ "$#" -ge 2 ] || usage_error "--preflight-file requires a value"
                set_mode preflight-file
                PREFLIGHT_FILE="$2"; shift 2 ;;
            --watch|--start)
                set_mode watch; shift ;;
            --status)
                set_mode status; shift ;;
            --verify-log)
                [ "$#" -ge 2 ] || usage_error "--verify-log requires a value"
                set_mode verify-log
                VERIFY_FILE="$2"; shift 2 ;;
            --evidence-dir)
                [ "$#" -ge 2 ] || usage_error "--evidence-dir requires a value"
                EVIDENCE_DIR="$2"; shift 2 ;;
            --duration)
                [ "$#" -ge 2 ] || usage_error "--duration requires a value"
                parse_duration "$2" "--duration"
                DURATION_SECONDS="$PARSED_SECONDS"; shift 2 ;;
            --interval)
                [ "$#" -ge 2 ] || usage_error "--interval requires a value"
                [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] \
                    || usage_error "invalid --interval: '$2' (expected integer >= 1)"
                INTERVAL="$2"; shift 2 ;;
            --max-gap)
                [ "$#" -ge 2 ] || usage_error "--max-gap requires a value"
                [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] \
                    || usage_error "invalid --max-gap: '$2' (expected integer >= 1)"
                MAX_GAP_OPT="$2"; shift 2 ;;
            --max-sleep-s)
                [ "$#" -ge 2 ] || usage_error "--max-sleep-s requires a value"
                [[ "$2" =~ ^[0-9]+$ ]] \
                    || usage_error "invalid --max-sleep-s: '$2' (expected integer >= 0)"
                MAX_SLEEP_S="$2"; shift 2 ;;
            --since)
                [ "$#" -ge 2 ] || usage_error "--since requires a value"
                SINCE_OPT="$2"; shift 2 ;;
            --until)
                [ "$#" -ge 2 ] || usage_error "--until requires a value"
                UNTIL_OPT="$2"; shift 2 ;;
            --allow-battery)
                ALLOW_BATTERY=1; shift ;;
            --allow-no-inhibitor)
                ALLOW_NO_INHIBITOR=1; shift ;;
            --help|-h)
                usage; exit 0 ;;
            --)
                shift
                [ "$#" -eq 0 ] || usage_error "unexpected argument: '$1'"
                break ;;
            -*)
                usage_error "unknown option: '$1'" ;;
            *)
                usage_error "unexpected argument: '$1'" ;;
        esac
    done

    [ "$ACTION_SET" = "1" ] || usage_error "one action is required (--check, --watch, --status, --verify-log, --preflight-file)"
    case "$MODE" in
        watch)
            [ -n "$EVIDENCE_DIR" ] || usage_error "--watch/--start requires --evidence-dir DIR" ;;
        status)
            [ -n "$EVIDENCE_DIR" ] || usage_error "--status requires --evidence-dir DIR" ;;
    esac
}

require_python() {
    command -v python3 >/dev/null 2>&1 || fail_prereq "python3 is required for host_wake_guard log/JSON operations"
    [ -f "$GUARD_PY" ] || fail_prereq "missing helper script: $GUARD_PY"
}

detect_platform() {
    OS_NAME="$(uname -s 2>/dev/null || echo unknown)"
    case "$OS_NAME" in
        Darwin) PLATFORM="macos" ;;
        Linux) PLATFORM="linux" ;;
        *) PLATFORM="other" ;;
    esac
}

require_darwin_cmds() {
    local missing="" c
    for c in pmset ioreg; do
        if ! command -v "$c" >/dev/null 2>&1; then
            missing="$missing $c"
        fi
    done
    if [ -n "$missing" ]; then
        fail_prereq "missing required macOS command(s):$missing"
    fi
}

cleanup() {
    if [ -n "${SLEEP_PID:-}" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
    fi
    if [ -n "${TMP_WORK:-}" ] && [ -d "$TMP_WORK" ]; then
        rm -rf "$TMP_WORK"
    fi
    if [ -n "${PID_FILE:-}" ] && [ -f "$PID_FILE" ]; then
        if [ "$(cat "$PID_FILE" 2>/dev/null || true)" = "$$" ]; then
            rm -f "$PID_FILE"
        fi
    fi
}

collect_state() {
    ST_POWER="unknown"
    ST_POWER_DETAIL="none"
    ST_BATTERY_BAD=0
    ST_CLAMSHELL="unknown"
    ST_CLAMSHELL_DETAIL="none"
    ST_CAFFEINATE="unknown"
    ST_CAFFEINATE_DETAIL="none"

    case "$PLATFORM" in
        macos)
            local batt_out batt_line ioreg_out assert_out
            batt_out="$(pmset -g batt 2>/dev/null || true)"
            if grep -q "AC Power" <<<"$batt_out"; then
                ST_POWER="ac"
                batt_line="$(printf '%s\n' "$batt_out" | grep -v "Now drawing" | head -n 1 || true)"
                ST_POWER_DETAIL="$(sanitize "$batt_line")"
                if [ -z "$ST_POWER_DETAIL" ]; then
                    ST_POWER_DETAIL="AC Power"
                fi
                if grep -qi "discharging" <<<"$batt_out"; then
                    ST_BATTERY_BAD=1
                fi
            elif grep -q "Battery Power" <<<"$batt_out"; then
                ST_POWER="battery"
                ST_BATTERY_BAD=1
                batt_line="$(printf '%s\n' "$batt_out" | grep -v "Now drawing" | head -n 1 || true)"
                ST_POWER_DETAIL="$(sanitize "$batt_line")"
                if [ -z "$ST_POWER_DETAIL" ]; then
                    ST_POWER_DETAIL="Battery Power"
                fi
            elif [ -n "$batt_out" ]; then
                ST_POWER="unknown"
                ST_POWER_DETAIL="unrecognized pmset -g batt output"
            else
                ST_POWER="unknown"
                ST_POWER_DETAIL="pmset -g batt failed or empty"
            fi

            ioreg_out="$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null || true)"
            if grep -Eq '"AppleClamshellState"[[:space:]]*=[[:space:]]*Yes' <<<"$ioreg_out" ||
                grep -Eq '"AppleClamshellCausesSleep"[[:space:]]*=[[:space:]]*Yes' <<<"$ioreg_out"; then
                ST_CLAMSHELL="closed"
                ST_CLAMSHELL_DETAIL="AppleClamshellState=Yes"
            elif grep -Eq '"AppleClamshellState"[[:space:]]*=[[:space:]]*No' <<<"$ioreg_out"; then
                ST_CLAMSHELL="open"
                ST_CLAMSHELL_DETAIL="AppleClamshellState=No"
            else
                ST_CLAMSHELL="unknown"
                ST_CLAMSHELL_DETAIL="AppleClamshellState not reported"
            fi

            assert_out="$(pmset -g assertions 2>/dev/null || true)"
            if grep -q "caffeinate" <<<"$assert_out" &&
                grep -q "PreventSystemSleep" <<<"$assert_out"; then
                ST_CAFFEINATE="active"
                ST_CAFFEINATE_DETAIL="$(printf '%s\n' "$assert_out" | grep "caffeinate" | head -n 1 || true)"
            else
                ST_CAFFEINATE="inactive"
                ST_CAFFEINATE_DETAIL="no active caffeinate PreventSystemSleep assertion"
            fi
            ;;
        linux)
            local sysfs_root power_dir proc_root p type status online
            local any_battery ac_online bat_discharging lid_file lid_state seen_lid
            sysfs_root="${HOST_WAKE_GUARD_SYSFS:-/sys}"
            power_dir="$sysfs_root/class/power_supply"
            if [ -d "$power_dir" ]; then
                any_battery=0
                ac_online=""
                bat_discharging=0
                for p in "$power_dir"/*; do
                    [ -d "$p" ] || continue
                    type="$(cat "$p/type" 2>/dev/null || true)"
                    case "$type" in
                        Battery)
                            any_battery=1
                            status="$(cat "$p/status" 2>/dev/null || true)"
                            if [ "$status" = "Discharging" ]; then
                                bat_discharging=1
                            fi
                            ;;
                        Mains|USB|Wireless|AC|Line)
                            online="$(cat "$p/online" 2>/dev/null || true)"
                            if [ -n "$online" ]; then
                                ac_online="$online"
                            fi
                            ;;
                    esac
                done
                if [ "$any_battery" = "1" ]; then
                    if [ "$ac_online" = "1" ] && [ "$bat_discharging" = "0" ]; then
                        ST_POWER="ac"
                        ST_POWER_DETAIL="battery present, AC online=1 discharging=0"
                    else
                        ST_POWER="battery"
                        ST_BATTERY_BAD=1
                        ST_POWER_DETAIL="battery present, AC online=${ac_online:-unknown} discharging=$bat_discharging"
                    fi
                else
                    ST_POWER="unknown"
                    ST_POWER_DETAIL="no battery in power_supply sysfs (server/container)"
                fi
            else
                ST_POWER="unknown"
                ST_POWER_DETAIL="no power_supply sysfs"
            fi

            proc_root="${HOST_WAKE_GUARD_PROC:-/proc}"
            seen_lid=0
            lid_state=""
            for lid_file in "$proc_root"/acpi/button/lid/*/state; do
                [ -f "$lid_file" ] || continue
                seen_lid=1
                lid_state="$(cat "$lid_file" 2>/dev/null || true)"
            done
            if [ "$seen_lid" = "1" ]; then
                if [ "$lid_state" = "closed" ]; then
                    ST_CLAMSHELL="closed"
                    ST_CLAMSHELL_DETAIL="ACPI lid state=closed"
                else
                    ST_CLAMSHELL="open"
                    ST_CLAMSHELL_DETAIL="ACPI lid state=${lid_state:-open}"
                fi
            else
                ST_CLAMSHELL="unknown"
                ST_CLAMSHELL_DETAIL="no ACPI lid state (headless/server)"
            fi
            ST_CAFFEINATE="n/a"
            ST_CAFFEINATE_DETAIL="linux: systemd-inhibit/suspend target checked in preflight"
            ;;
        *)
            ST_POWER_DETAIL="unsupported OS"
            ST_CLAMSHELL_DETAIL="unsupported OS"
            ST_CAFFEINATE_DETAIL="unsupported OS"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# --check preflight
# ---------------------------------------------------------------------------
emit_check() {
    printf '%s\n' "$1" >> "$OUT_TXT"
}

add_check() {
    local status="$1" name="$2" detail="$3" label
    detail="$(sanitize "$detail")"
    printf '%s\t%s\t%s\n' "$status" "$name" "$detail" >> "$CHECKS_FILE"
    case "$status" in
        pass) label="PASS" ;;
        warn) label="WARN"; WARNED=$((WARNED + 1)) ;;
        fail) label="FAIL"; FAILED=$((FAILED + 1)) ;;
        *) label="INFO" ;;
    esac
    emit_check "[$label] $name: $detail"
}

check_linux_inhibitor() {
    local inh=""
    if command -v systemd-inhibit >/dev/null 2>&1; then
        inh="$(systemd-inhibit --list --no-pager 2>/dev/null || true)"
        if [ -n "$inh" ] && grep -Eqi "sleep|idle" <<<"$inh" && grep -qi "block" <<<"$inh"; then
            add_check pass wake_lock "systemd-inhibit sleep/idle block inhibitor present"
        elif [ "$ALLOW_NO_INHIBITOR" = "1" ]; then
            add_check warn wake_lock "no systemd-inhibit sleep/idle block inhibitor; allowed by --allow-no-inhibitor"
        else
            add_check fail wake_lock "no systemd-inhibit sleep/idle block inhibitor (use --allow-no-inhibitor only for a host proven not to suspend)"
        fi
    elif [ "$ALLOW_NO_INHIBITOR" = "1" ]; then
        add_check warn wake_lock "systemd-inhibit not installed; allowed by --allow-no-inhibitor"
    else
        add_check warn wake_lock "systemd-inhibit not installed; ensure the dedicated host is configured not to suspend"
    fi
}

summarize_recent_pmset_log() {
    local recent_vals="" recent_rc=3
    if ! command -v pmset >/dev/null 2>&1; then
        add_check warn recent_pmset_log "pmset unavailable; cannot summarize pmset -g log"
        return
    fi
    if ! pmset -g log > "$TMP_WORK/pmset.log" 2>/dev/null; then
        add_check warn recent_pmset_log "pmset -g log failed"
        return
    fi
    if [ ! -s "$TMP_WORK/pmset.log" ]; then
        add_check warn recent_pmset_log "pmset -g log was empty"
        return
    fi
    set +e
    python3 "$GUARD_PY" parse-log --file "$TMP_WORK/pmset.log" \
        --since "$((STARTED_EPOCH - 86400))" --until "$STARTED_EPOCH" \
        --max-sleep-s 0 --json-out "$TMP_WORK/recent.json" \
        --txt-out "$TMP_WORK/recent.txt" >/dev/null 2>&1
    recent_rc=$?
    set -e
    if [ ! -f "$TMP_WORK/recent.json" ]; then
        add_check warn recent_pmset_log "pmset -g log had no parseable sleep/wake events (rc=$recent_rc)"
        return
    fi
    recent_vals="$(python3 - "$TMP_WORK/recent.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
print("%d %d %d %d %d" % (
    int(data.get("events_in_window", 0)),
    int(data.get("sleep_events", 0)),
    int(data.get("clamshell_events", 0)),
    int(data.get("wake_events", 0)),
    int(data.get("max_sleep_s", 0)),
))
PY
)"
    read -r RECENT_EVENTS RECENT_SLEEP RECENT_CLAMSHELL RECENT_WAKE RECENT_MAX_SLEEP <<< "$recent_vals"
    if [ "$RECENT_SLEEP" -gt 0 ] || [ "$RECENT_CLAMSHELL" -gt 0 ]; then
        add_check warn recent_pmset_log "sleep/clamshell events in last 24h: events=$RECENT_EVENTS sleep=$RECENT_SLEEP clamshell=$RECENT_CLAMSHELL wake=$RECENT_WAKE max_sleep_s=$RECENT_MAX_SLEEP (historical; current state checked above)"
    else
        add_check pass recent_pmset_log "no sleep/clamshell events in last 24h (events=$RECENT_EVENTS wake=$RECENT_WAKE)"
    fi
}

run_check() {
    require_python
    detect_platform
    STARTED_EPOCH="$(date +%s)"
    STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-host-wake-guard-preflight.XXXXXX")"
    CHECKS_FILE="$TMP_WORK/checks.tsv"
    STATE_FILE="$TMP_WORK/state.txt"
    OUT_TXT="$TMP_WORK/preflight.txt"
    : > "$CHECKS_FILE"
    : > "$OUT_TXT"
    trap cleanup EXIT

    emit_check "host_wake_guard preflight: checked_at=$STARTED_AT os=$OS_NAME platform=$PLATFORM allow_battery=$ALLOW_BATTERY"

    if [ "$PLATFORM" = "macos" ] || [ "$PLATFORM" = "linux" ]; then
        add_check pass platform "os=$OS_NAME platform=$PLATFORM"
    else
        add_check fail platform "unsupported OS '$OS_NAME'"
    fi

    if [ "$PLATFORM" = "macos" ]; then
        local missing="" c
        for c in pmset ioreg; do
            if ! command -v "$c" >/dev/null 2>&1; then
                missing="$missing $c"
            fi
        done
        if [ -n "$missing" ]; then
            add_check fail prerequisites "missing required macOS command(s):$missing"
        else
            add_check pass prerequisites "pmset and ioreg available"
        fi
    fi

    collect_state

    if [ "$PLATFORM" = "macos" ]; then
        if [ "$ST_POWER" = "ac" ] && [ "$ST_BATTERY_BAD" = "0" ]; then
            add_check pass power "AC Power: $ST_POWER_DETAIL"
        elif [ "$ST_POWER" = "battery" ] || [ "$ST_BATTERY_BAD" = "1" ]; then
            if [ "$ALLOW_BATTERY" = "1" ]; then
                add_check warn power "battery/discharging overridden by --allow-battery: power=$ST_POWER ($ST_POWER_DETAIL)"
            else
                add_check fail power "battery/discharging (require AC power; --allow-battery is an explicit non-gated override): power=$ST_POWER ($ST_POWER_DETAIL)"
            fi
        else
            add_check fail power "unable to confirm AC power: $ST_POWER_DETAIL"
        fi
        case "$ST_CLAMSHELL" in
            open)
                add_check pass clamshell "clamshell open ($ST_CLAMSHELL_DETAIL)" ;;
            closed)
                add_check fail clamshell "clamshell/lid closed; open the lid or run 'sudo pmset -a disablesleep 1' manually ($ST_CLAMSHELL_DETAIL)" ;;
            *)
                add_check warn clamshell "clamshell state unknown ($ST_CLAMSHELL_DETAIL); desktop/no-lid is expected to report No" ;;
        esac
        if [ "$ST_CAFFEINATE" = "active" ]; then
            add_check pass caffeinate "active caffeinate PreventSystemSleep assertion ($ST_CAFFEINATE_DETAIL)"
        else
            add_check fail caffeinate "no active caffeinate PreventSystemSleep assertion; start 'caffeinate -dimsu -t SECONDS' covering hold+margin (caffeinate does not override clamshell sleep)"
        fi
        summarize_recent_pmset_log
    elif [ "$PLATFORM" = "linux" ]; then
        if [ "$ST_POWER" = "ac" ] || [ "$ST_POWER" = "unknown" ]; then
            add_check pass power "power=$ST_POWER ($ST_POWER_DETAIL)"
        elif [ "$ALLOW_BATTERY" = "1" ]; then
            add_check warn power "battery/discharging overridden by --allow-battery: $ST_POWER_DETAIL"
        else
            add_check fail power "battery/discharging (require AC power or --allow-battery): $ST_POWER_DETAIL"
        fi
        case "$ST_CLAMSHELL" in
            closed)
                add_check fail clamshell "ACPI lid closed; open the lid or use a lid-less/dedicated host ($ST_CLAMSHELL_DETAIL)" ;;
            open)
                add_check pass clamshell "ACPI lid open ($ST_CLAMSHELL_DETAIL)" ;;
            *)
                add_check pass clamshell "no lid state interface ($ST_CLAMSHELL_DETAIL)" ;;
        esac
        check_linux_inhibitor
    fi

    local clean_word="false" rc="1" evidence_note="none"
    if [ "$FAILED" -eq 0 ]; then
        clean_word="true"
        rc="0"
    fi
    emit_check "host_wake_guard preflight: result=$([ "$rc" = "0" ] && echo PASS || echo FAIL) failures=$FAILED warnings=$WARNED"

    if [ -n "$EVIDENCE_DIR" ]; then
        mkdir -p "$EVIDENCE_DIR" || fail_prereq "cannot create evidence dir: $EVIDENCE_DIR"
        local pre_json="$EVIDENCE_DIR/host-wake-guard-preflight.json"
        {
            printf 'schema=pgrust-host-wake-guard-preflight/1\n'
            printf 'checked_at=%s\n' "$STARTED_AT"
            printf 'checked_epoch=%s\n' "$STARTED_EPOCH"
            printf 'os=%s\n' "$OS_NAME"
            printf 'platform=%s\n' "$PLATFORM"
            printf 'clean=%s\n' "$clean_word"
            printf 'rc=%s\n' "$rc"
            printf 'allow_battery=%s\n' "$ALLOW_BATTERY"
            printf 'allow_no_inhibitor=%s\n' "$ALLOW_NO_INHIBITOR"
            printf 'power_source=%s\n' "$ST_POWER"
            printf 'battery_detail=%s\n' "$ST_POWER_DETAIL"
            printf 'clamshell_state=%s\n' "$ST_CLAMSHELL"
            printf 'clamshell_detail=%s\n' "$ST_CLAMSHELL_DETAIL"
            printf 'caffeinate_active=%s\n' "$ST_CAFFEINATE"
            printf 'failures=%s\n' "$FAILED"
            printf 'warnings=%s\n' "$WARNED"
            printf 'recent_24h_events=%s\n' "$RECENT_EVENTS"
            printf 'recent_24h_sleep_events=%s\n' "$RECENT_SLEEP"
            printf 'recent_24h_clamshell_events=%s\n' "$RECENT_CLAMSHELL"
            printf 'recent_24h_wake_events=%s\n' "$RECENT_WAKE"
            printf 'recent_24h_max_sleep_s=%s\n' "$RECENT_MAX_SLEEP"
        } > "$STATE_FILE"
        python3 "$GUARD_PY" write-json --out "$pre_json" --state-file "$STATE_FILE" --checks-file "$CHECKS_FILE"
        evidence_note="$pre_json"
    fi
    emit_check "evidence: $evidence_note"
    if [ -n "$EVIDENCE_DIR" ]; then
        cp "$OUT_TXT" "$EVIDENCE_DIR/host-wake-guard-preflight.txt"
    fi
    cat "$OUT_TXT"
    return "$rc"
}

# ---------------------------------------------------------------------------
# --watch / --start
# ---------------------------------------------------------------------------
log_line() {
    local epoch="$1" rest="$2" stamp
    stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '%s host_wake_guard epoch=%s %s\n' "$stamp" "$epoch" "$rest" >> "$LOG_FILE"
}

record_violation() {
    local epoch="$1" kind="$2" detail="$3" gap="${4:-0}" log_detail
    detail="$(sanitize "$detail")"
    printf '%s\t%s\t%s\n' "$epoch" "$kind" "$detail" >> "$VIOLATIONS_FILE"
    VIOLATION_COUNT=$((VIOLATION_COUNT + 1))
    log_detail="$(printf '%s' "$detail" | tr ' \t' '__')"
    if [ "$gap" != "0" ]; then
        log_line "$epoch" "event=violation kind=$kind gap_s=$gap detail=$log_detail"
    else
        log_line "$epoch" "event=violation kind=$kind detail=$log_detail"
    fi
}

emit_guard_json() {
    local now_epoch="$1" clamshell_word battery_word allow_word caffeinate_word signal_word
    local ended_at_value ended_epoch_value updated_at
    if [ "$CLAMSHELL_CLOSED_SEEN" = "1" ]; then clamshell_word="true"; else clamshell_word="false"; fi
    if [ "$BATTERY_SEEN" = "1" ]; then battery_word="true"; else battery_word="false"; fi
    if [ "$ALLOW_BATTERY" = "1" ]; then allow_word="true"; else allow_word="false"; fi
    if [ "$CAFFEINATE_LOST" = "1" ]; then caffeinate_word="true"; else caffeinate_word="false"; fi
    signal_word="${STOP_SIGNAL:-none}"
    updated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [ -n "$ENDED_AT" ]; then
        ended_at_value="$ENDED_AT"
        ended_epoch_value="$ENDED_EPOCH"
    else
        ended_at_value="null"
        ended_epoch_value="null"
    fi
    {
        printf 'schema=pgrust-host-wake-guard/1\n'
        printf 'mode=watch\n'
        printf 'status=%s\n' "$GUARD_STATUS"
        printf 'clean=%s\n' "$CLEAN_WORD"
        printf 'os=%s\n' "$OS_NAME"
        printf 'platform=%s\n' "$PLATFORM"
        printf 'pid=%s\n' "$$"
        printf 'started_at=%s\n' "$STARTED_AT"
        printf 'started_epoch=%s\n' "$STARTED_EPOCH"
        printf 'updated_at=%s\n' "$updated_at"
        printf 'updated_epoch=%s\n' "$now_epoch"
        printf 'ended_at=%s\n' "$ended_at_value"
        printf 'ended_epoch=%s\n' "$ended_epoch_value"
        printf 'duration_requested_s=%s\n' "$DURATION_SECONDS"
        printf 'elapsed_s=%s\n' "$ELAPSED_S"
        printf 'interval_s=%s\n' "$INTERVAL"
        printf 'gap_limit_s=%s\n' "$MAX_GAP_LIMIT"
        printf 'max_gap_s=%s\n' "$OBSERVED_MAX_GAP"
        printf 'clamshell_state=%s\n' "$ST_CLAMSHELL"
        printf 'clamshell_closed_seen=%s\n' "$clamshell_word"
        printf 'power_source=%s\n' "$ST_POWER"
        printf 'battery_seen=%s\n' "$battery_word"
        printf 'allow_battery=%s\n' "$allow_word"
        printf 'caffeinate_active=%s\n' "$ST_CAFFEINATE"
        printf 'caffeinate_lost=%s\n' "$caffeinate_word"
        printf 'pmset_max_sleep_s=%s\n' "$PMSET_MAX_SLEEP"
        printf 'pmset_total_sleep_s=%s\n' "$PMSET_TOTAL_SLEEP"
        printf 'pmset_sleep_events=%s\n' "$PMSET_SLEEP_EVENTS"
        printf 'pmset_clamshell_events=%s\n' "$PMSET_CLAMSHELL"
        printf 'pmset_wake_events=%s\n' "$PMSET_WAKE"
        printf 'pmset_darkwake_events=%s\n' "$PMSET_DARKWAKE"
        printf 'violation_count=%s\n' "$VIOLATION_COUNT"
        printf 'interrupted_signal=%s\n' "$signal_word"
    } > "$STATE_FILE"
    python3 "$GUARD_PY" write-json --out "$JSON_FILE" --state-file "$STATE_FILE" \
        --violations-file "$VIOLATIONS_FILE" --events-file "$EVENTS_FILE"
}

on_signal() {
    STOP_SIGNAL="$1"
    if [ -n "${SLEEP_PID:-}" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
    fi
}

parse_watch_pmset_log() {
    local vals=""
    if ! command -v pmset >/dev/null 2>&1; then
        return 0
    fi
    if ! pmset -g log > "$TMP_WORK/pmset-end.log" 2>/dev/null; then
        return 0
    fi
    if [ ! -s "$TMP_WORK/pmset-end.log" ]; then
        return 0
    fi
    set +e
    python3 "$GUARD_PY" parse-log --file "$TMP_WORK/pmset-end.log" \
        --since "$STARTED_EPOCH" --until "$ENDED_EPOCH" \
        --max-sleep-s "$MAX_SLEEP_S" \
        --json-out "$TMP_WORK/pmset-verify.json" \
        --txt-out "$TMP_WORK/pmset-verify.txt" \
        --events-tsv "$EVENTS_FILE" >/dev/null 2>&1
    set -e
    if [ ! -f "$TMP_WORK/pmset-verify.json" ]; then
        return 0
    fi
    vals="$(python3 - "$TMP_WORK/pmset-verify.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
print("%d %d %d %d %d %d %d" % (
    int(data.get("max_sleep_s", 0)),
    int(data.get("total_sleep_s", 0)),
    int(data.get("clamshell_events", 0)),
    int(data.get("sleep_events", 0)),
    int(data.get("wake_events", 0)),
    int(data.get("darkwake_events", 0)),
    1 if data.get("incomplete_sleep") else 0,
))
PY
)"
    read -r PMSET_MAX_SLEEP PMSET_TOTAL_SLEEP PMSET_CLAMSHELL PMSET_SLEEP_EVENTS PMSET_WAKE PMSET_DARKWAKE PMSET_INCOMPLETE <<< "$vals"
    if [ "$PMSET_MAX_SLEEP" -gt "$MAX_SLEEP_S" ]; then
        record_violation "$ENDED_EPOCH" "pmset_sleep" \
            "pmset log shows sleep/clamshell gap max_sleep_s=$PMSET_MAX_SLEEP total_sleep_s=$PMSET_TOTAL_SLEEP" \
            "$PMSET_MAX_SLEEP"
    fi
    if [ "$PMSET_CLAMSHELL" -gt 0 ] || [ "$PMSET_INCOMPLETE" = "1" ]; then
        record_violation "$ENDED_EPOCH" "clamshell_sleep" \
            "pmset log shows clamshell_events=$PMSET_CLAMSHELL incomplete_sleep=$PMSET_INCOMPLETE"
    fi
    return 0
}

run_watch() {
    require_python
    detect_platform
    if [ "$PLATFORM" = "macos" ]; then
        require_darwin_cmds
    fi
    mkdir -p "$EVIDENCE_DIR" || fail_prereq "cannot create evidence dir: $EVIDENCE_DIR"
    LOG_FILE="$EVIDENCE_DIR/host-wake-guard.log"
    JSON_FILE="$EVIDENCE_DIR/host-wake-guard.json"
    PID_FILE="$EVIDENCE_DIR/host-wake-guard.pid"

    if [ -f "$PID_FILE" ]; then
        local oldpid=""
        oldpid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ "$oldpid" =~ ^[0-9]+$ ]] && kill -0 "$oldpid" 2>/dev/null; then
            echo "ERROR: host_wake_guard already running (pid $oldpid, pid file $PID_FILE)" >&2
            exit 1
        fi
        rm -f "$PID_FILE"
    fi

    TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-host-wake-guard-watch.XXXXXX")"
    STATE_FILE="$TMP_WORK/state.txt"
    VIOLATIONS_FILE="$TMP_WORK/violations.tsv"
    EVENTS_FILE="$TMP_WORK/events.tsv"
    : > "$VIOLATIONS_FILE"
    : > "$EVENTS_FILE"
    : > "$LOG_FILE"
    trap cleanup EXIT
    trap 'on_signal TERM' TERM
    trap 'on_signal INT' INT
    trap 'on_signal HUP' HUP

    if [ -n "$MAX_GAP_OPT" ]; then
        MAX_GAP_LIMIT="$MAX_GAP_OPT"
    else
        MAX_GAP_LIMIT=$((INTERVAL + 5))
    fi
    STARTED_EPOCH="$(date +%s)"
    STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    LAST_TICK_EPOCH="$STARTED_EPOCH"
    printf '%s\n' "$$" > "$PID_FILE"
    log_line "$STARTED_EPOCH" "event=start pid=$$ interval_s=$INTERVAL gap_limit_s=$MAX_GAP_LIMIT duration_s=$DURATION_SECONDS platform=$PLATFORM os=$OS_NAME"

    local now_epoch gap new_violation sleep_for remaining
    while :; do
        now_epoch="$(date +%s)"
        if [ "$FIRST_TICK" = "1" ]; then
            gap=0
        else
            gap=$((now_epoch - LAST_TICK_EPOCH))
            if [ "$gap" -lt 0 ]; then
                gap=0
            fi
        fi
        if [ "$gap" -gt "$OBSERVED_MAX_GAP" ]; then
            OBSERVED_MAX_GAP="$gap"
        fi
        ELAPSED_S=$((now_epoch - STARTED_EPOCH))
        if [ "$ELAPSED_S" -lt 0 ]; then
            ELAPSED_S=0
        fi
        collect_state
        if [ "$ST_BATTERY_BAD" = "1" ] || [ "$ST_POWER" = "battery" ]; then
            BATTERY_SEEN=1
        fi
        if [ "$ST_CLAMSHELL" = "closed" ]; then
            CLAMSHELL_CLOSED_SEEN=1
        fi
        log_line "$now_epoch" "event=sample elapsed_s=$ELAPSED_S gap_s=$gap power=$ST_POWER clamshell=$ST_CLAMSHELL caffeinate=$ST_CAFFEINATE"

        new_violation=0
        if [ "$FIRST_TICK" = "0" ] && [ "$gap" -gt "$MAX_GAP_LIMIT" ]; then
            record_violation "$now_epoch" "wall_gap" \
                "wall-clock gap ${gap}s exceeds limit ${MAX_GAP_LIMIT}s (interval ${INTERVAL}s)" \
                "$gap"
            new_violation=1
        fi
        if [ "$ST_CLAMSHELL" = "closed" ] && [ "$CLAMSHELL_VIOLATION" = "0" ]; then
            record_violation "$now_epoch" "clamshell_closed" \
                "clamshell/lid closed during watch (state=closed)"
            CLAMSHELL_VIOLATION=1
            new_violation=1
        fi
        if [ "$ST_BATTERY_BAD" = "1" ] || [ "$ST_POWER" = "battery" ]; then
            if [ "$ALLOW_BATTERY" = "1" ]; then
                if [ "$BATTERY_VIOLATION" = "0" ]; then
                    log_line "$now_epoch" "event=warning kind=battery power=$ST_POWER"
                    BATTERY_VIOLATION=2
                fi
            elif [ "$BATTERY_VIOLATION" = "0" ]; then
                record_violation "$now_epoch" "battery" \
                    "battery/discharging during watch (power=$ST_POWER; --allow-battery not set)"
                BATTERY_VIOLATION=1
                new_violation=1
            fi
        fi
        if [ "$PLATFORM" = "macos" ] && [ "$ST_CAFFEINATE" != "active" ] && [ "$CAFFEINATE_VIOLATION" = "0" ]; then
            if [ "$FIRST_TICK" = "1" ]; then
                record_violation "$now_epoch" "caffeinate_missing" \
                    "caffeinate PreventSystemSleep assertion inactive at watch start"
            else
                CAFFEINATE_LOST=1
                record_violation "$now_epoch" "caffeinate_lost" \
                    "caffeinate PreventSystemSleep assertion lost during watch"
            fi
            CAFFEINATE_VIOLATION=1
            new_violation=1
        fi

        GUARD_STATUS="running"
        if [ "$new_violation" = "1" ]; then
            CLEAN_WORD="false"
        fi
        emit_guard_json "$now_epoch"
        FIRST_TICK=0
        LAST_TICK_EPOCH="$now_epoch"

        if [ "$new_violation" = "1" ]; then
            break
        fi
        if [ "$DURATION_SECONDS" -gt 0 ] && [ "$ELAPSED_S" -ge "$DURATION_SECONDS" ]; then
            break
        fi
        if [ -n "$STOP_SIGNAL" ]; then
            break
        fi
        sleep_for="$INTERVAL"
        if [ "$DURATION_SECONDS" -gt 0 ]; then
            remaining=$((DURATION_SECONDS - ELAPSED_S))
            if [ "$sleep_for" -gt "$remaining" ]; then
                sleep_for="$remaining"
            fi
        fi
        if [ "$sleep_for" -lt 1 ]; then
            sleep_for=1
        fi
        sleep "$sleep_for" &
        SLEEP_PID=$!
        set +e
        wait "$SLEEP_PID" 2>/dev/null
        set -e
        SLEEP_PID=""
        if [ -n "$STOP_SIGNAL" ]; then
            break
        fi
    done

    ENDED_EPOCH="$(date +%s)"
    ENDED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    ELAPSED_S=$((ENDED_EPOCH - STARTED_EPOCH))
    if [ "$ELAPSED_S" -lt 0 ]; then
        ELAPSED_S=0
    fi
    if [ "$PLATFORM" = "macos" ]; then
        parse_watch_pmset_log
    fi

    if [ "$VIOLATION_COUNT" -gt 0 ]; then
        GUARD_STATUS="failed"
        CLEAN_WORD="false"
    elif [ -n "$STOP_SIGNAL" ]; then
        GUARD_STATUS="stopped"
        CLEAN_WORD="true"
    else
        GUARD_STATUS="completed"
        CLEAN_WORD="true"
    fi
    emit_guard_json "$ENDED_EPOCH"
    log_line "$ENDED_EPOCH" "event=end status=$GUARD_STATUS clean=$CLEAN_WORD elapsed_s=$ELAPSED_S max_gap_s=$OBSERVED_MAX_GAP pmset_max_sleep_s=$PMSET_MAX_SLEEP violations=$VIOLATION_COUNT"

    printf 'host_wake_guard watch: status=%s clean=%s elapsed_s=%s max_gap_s=%s gap_limit_s=%s pmset_max_sleep_s=%s violations=%s evidence=%s\n' \
        "$GUARD_STATUS" "$CLEAN_WORD" "$ELAPSED_S" "$OBSERVED_MAX_GAP" "$MAX_GAP_LIMIT" \
        "$PMSET_MAX_SLEEP" "$VIOLATION_COUNT" "$EVIDENCE_DIR"
    if [ -s "$VIOLATIONS_FILE" ]; then
        while IFS=$'\t' read -r v_epoch v_kind v_detail; do
            printf '  violation: epoch=%s kind=%s detail=%s\n' "$v_epoch" "$v_kind" "$v_detail"
        done < "$VIOLATIONS_FILE"
    fi
    if [ "$CLEAN_WORD" = "true" ]; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# --status / --verify-log / --preflight-file
# ---------------------------------------------------------------------------
run_status() {
    require_python
    local json_file="$EVIDENCE_DIR/host-wake-guard.json"
    if [ ! -f "$json_file" ]; then
        echo "ERROR: guard JSON not found: $json_file" >&2
        exit "$EX_PREREQ"
    fi
    python3 "$GUARD_PY" show-status --file "$json_file" --pid-file "$EVIDENCE_DIR/host-wake-guard.pid"
}

run_verify_log() {
    require_python
    if [ ! -f "$VERIFY_FILE" ]; then
        echo "ERROR: verify log file not found: $VERIFY_FILE" >&2
        exit "$EX_PREREQ"
    fi
    if [ ! -r "$VERIFY_FILE" ]; then
        echo "ERROR: verify log file not readable: $VERIFY_FILE" >&2
        exit "$EX_PREREQ"
    fi
    local -a v_args
    v_args=(parse-log --file "$VERIFY_FILE" --max-sleep-s "$MAX_SLEEP_S")
    if [ -n "$SINCE_OPT" ]; then
        v_args+=(--since "$SINCE_OPT")
    fi
    if [ -n "$UNTIL_OPT" ]; then
        v_args+=(--until "$UNTIL_OPT")
    fi
    if [ -n "$EVIDENCE_DIR" ]; then
        mkdir -p "$EVIDENCE_DIR" || fail_prereq "cannot create evidence dir: $EVIDENCE_DIR"
        v_args+=(--json-out "$EVIDENCE_DIR/host-wake-guard-verify.json" --txt-out "$EVIDENCE_DIR/host-wake-guard-verify.txt")
    fi
    local rc=0
    set +e
    python3 "$GUARD_PY" "${v_args[@]}"
    rc=$?
    set -e
    exit "$rc"
}

run_preflight_file() {
    require_python
    if [ ! -f "$PREFLIGHT_FILE" ]; then
        echo "ERROR: preflight JSON not found: $PREFLIGHT_FILE" >&2
        exit "$EX_PREREQ"
    fi
    local rc=0
    set +e
    python3 "$GUARD_PY" verify-preflight --file "$PREFLIGHT_FILE"
    rc=$?
    set -e
    exit "$rc"
}

main() {
    parse_args "$@"
    case "$MODE" in
        check) run_check ;;
        preflight-file) run_preflight_file ;;
        watch) run_watch ;;
        status) run_status ;;
        verify-log) run_verify_log ;;
        *) usage_error "unknown action: $MODE" ;;
    esac
}

main "$@"
