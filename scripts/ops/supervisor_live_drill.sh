#!/usr/bin/env bash
# shellcheck disable=SC2329
# supervisor_live_drill.sh — disposable live drill for
# deploy/supervisor/pgrust-supervisor.sh against a real pgrust release.
#
# Starts throwaway clusters from already-built pgrust binaries (never builds
# anything, never touches a production data directory or host port) and
# exercises:
#   * --check configuration validation and resolved command;
#   * normal supervised start, SQL readiness, unix-only listener, required
#     RUST_MIN_STACK/stack-limit/GUC baseline, PID file, current.log symlink,
#     timestamped run log, and healthcheck.sh;
#   * SIGHUP forwarding/reload staying alive;
#   * graceful SIGTERM and SIGINT shutdown (exit 0, no crash artifact/restart);
#   * SIGKILL of the real server process tree -> crash JSON/JSONL artifacts,
#     backoff 1s/2s/2s, restarted server, committed rows intact, restart-budget
#     exhaustion exiting 1, then recovery with the last committed rows;
#   * stale PID-file recovery and live duplicate-instance refusal;
#   * stop-timeout SIGKILL escalation to a stub server and its child process;
#   * secret-sentinel absence from supervisor logs and crash artifacts.
#
# Requirements: Linux or macOS, bash 3.2+, coreutils/ps, python3 (JSON
# validation). Run as a non-root user (for example postgres), never as root.
# A release directory must contain postgres, initdb, psql and share/ beside the
# binary (PGRUST_PGSHAREDIR=$bin_dir/share).
#
# Bash 3.2+ compatible (macOS and Linux), no associative arrays.
# Exit codes: 0 all executed checks passed (or dry-run), 1 check failure,
#             2 usage/configuration error.

set -euo pipefail

SCRIPT_NAME="${0##*/}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SUPERVISOR="$ROOT_DIR/deploy/supervisor/pgrust-supervisor.sh"
HEALTHCHECK="$ROOT_DIR/deploy/monitoring/healthcheck.sh"

MODE="run"
BIN_DIR="${PGRUST_BIN_DIR:-}"
PSQL_BIN_OPT="${PGRUST_PSQL:-}"
EVIDENCE_DIR="${PGRUST_SUPERVISOR_EVIDENCE_DIR:-}"
WORK_DIR_OPT=""
KEEP=0
PORT="${PGRUST_DRILL_PORT:-55432}"
SECRET_SENTINEL="w180-supervisor-secret-sentinel-6f3c9b1d-DO-NOT-LOG"

usage() {
  cat <<'EOF'
Usage: supervisor_live_drill.sh [options]

Run a disposable live containment drill for pgrust-supervisor.sh against a
real pgrust release tree. Never run as root. Starts only private temp
clusters under the work directory with a unix socket; no TCP listener and no
host port is used.

Options:
  -h, --help                 Show this help and exit.
      --check                Validate the supplied configuration/tool paths and
                             print the resolved drill plan; start nothing.
      --dry-run              Alias for --check (no files or servers started).
      --bin-dir DIR          Directory containing postgres, initdb, psql and
                             share/ (default $PGRUST_BIN_DIR).
      --psql PATH            psql client to use (default $PGRUST_PSQL or
                             <bin-dir>/psql).
      --work-dir DIR         Create/use a fresh work dir (default: mktemp -d).
                             Must not already exist unless --keep is not set
                             and it is empty; use --keep to retain it.
      --evidence-dir DIR     Copy final case logs/artifacts here before
                             exiting (success or failure).
      --port PORT            Unix-socket port name (default $PGRUST_DRILL_PORT
                             or 55432); TCP is disabled in the temp cluster.
      --keep                 Keep the temporary work directory.
      --                     End of options.

Environment: PGRUST_BIN_DIR, PGRUST_PSQL, PGRUST_SUPERVISOR_EVIDENCE_DIR,
PGRUST_DRILL_PORT.

Checks performed in run mode:
  1. supervisor --check and resolved command;
  2. normal start, SQL baseline, /proc limits/env, PID file, current.log,
     run log, healthcheck.sh --json;
  3. SIGHUP reload forwarding, then graceful SIGTERM clean stop;
  4. second start (data intact), graceful SIGINT clean stop;
  5. crash-loop containment: SIGKILL real server process tree four times with
     --max-restarts 3 --restart-base-delay 1 --restart-max-delay 2; verify
     crash JSON/JSONL fields, delays 1/2/2, row recovery after each restart,
     budget exhaustion exit 1, and committed rows after a fresh recovery
     start;
  6. stale PID file recovery + duplicate-instance refusal while live;
  7. stop-timeout SIGKILL escalation (stub server that ignores SIGTERM and
     forks a child) with no leftover timer sleep process;
  8. no secret-sentinel leakage in logs/artifacts.

Exit codes: 0 all executed checks passed (or dry-run), 1 check failure,
2 usage/configuration error.
EOF
}

usage_error() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$1" >&2
  printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --check|--dry-run)
      MODE="check"
      shift
      ;;
    --bin-dir)
      [ "$#" -ge 2 ] || usage_error "--bin-dir requires a value"
      BIN_DIR="$2"
      shift 2
      ;;
    --psql)
      [ "$#" -ge 2 ] || usage_error "--psql requires a value"
      PSQL_BIN_OPT="$2"
      shift 2
      ;;
    --work-dir)
      [ "$#" -ge 2 ] || usage_error "--work-dir requires a value"
      WORK_DIR_OPT="$2"
      shift 2
      ;;
    --evidence-dir)
      [ "$#" -ge 2 ] || usage_error "--evidence-dir requires a value"
      EVIDENCE_DIR="$2"
      shift 2
      ;;
    --port)
      [ "$#" -ge 2 ] || usage_error "--port requires a value"
      PORT="$2"
      shift 2
      ;;
    --keep)
      KEEP=1
      shift
      ;;
    --)
      shift
      [ "$#" -eq 0 ] || usage_error "unexpected positional argument: $1"
      ;;
    -*)
      usage_error "unknown option: $1"
      ;;
    *)
      usage_error "unexpected positional argument: $1"
      ;;
  esac
done

case "$PORT" in
  ''|*[!0-9]*) usage_error "--port must be a positive integer (got '$PORT')" ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || usage_error "--port must be 1..65535 (got $PORT)"

[ -f "$SUPERVISOR" ] || usage_error "supervisor script is missing: $SUPERVISOR"
[ -f "$HEALTHCHECK" ] || usage_error "healthcheck script is missing: $HEALTHCHECK"

if [ -n "$BIN_DIR" ]; then
  BIN_DIR="$(cd "$BIN_DIR" 2>/dev/null && pwd -P)" || usage_error "--bin-dir does not exist: $BIN_DIR"
  for f in postgres initdb psql; do
    [ -x "$BIN_DIR/$f" ] || usage_error "required executable missing/not executable: $BIN_DIR/$f"
  done
  [ -d "$BIN_DIR/share" ] || usage_error "required share tree missing: $BIN_DIR/share"
fi
PSQL_BIN="${PSQL_BIN_OPT:-${BIN_DIR:+$BIN_DIR/psql}}"

print_plan() {
  printf 'supervisor_live_drill resolved configuration:\n'
  printf '  mode=%s\n' "$MODE"
  printf '  root_dir=%s\n' "$ROOT_DIR"
  printf '  supervisor=%s\n' "$SUPERVISOR"
  printf '  healthcheck=%s\n' "$HEALTHCHECK"
  printf '  bin_dir=%s\n' "${BIN_DIR:-<required for live run>}"
  printf '  psql=%s\n' "${PSQL_BIN:-<required for live run>}"
  printf '  work_dir=%s\n' "${WORK_DIR_OPT:-<mktemp -d>}"
  printf '  evidence_dir=%s\n' "${EVIDENCE_DIR:-<not requested>}"
  printf '  port=%s (unix socket only; TCP listen_addresses empty)\n' "$PORT"
  printf '  restart_policy=base=1 max=2 max_restarts=3 window=300 stable_uptime=60\n'
  printf '  cases=check,graceful-hup-term,int,crash-restart-loop,stale-pid-duplicate,stop-timeout-stub,secret-scan\n'
  printf '  requires_non_root=yes; dependencies=bash,coreutils,ps,python3\n'
}

if [ "$MODE" = "check" ]; then
  print_plan
  printf 'check: OK (dry-run; no files or servers started)\n'
  exit 0
fi

# ---------------------------------------------------------------------------
# Live run prerequisite validation
# ---------------------------------------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  usage_error "refusing to run as root; run as an unprivileged user such as postgres"
fi
[ -n "$BIN_DIR" ] || usage_error "--bin-dir is required for a live run (or set PGRUST_BIN_DIR)"
command -v python3 >/dev/null 2>&1 || usage_error "python3 is required for crash-artifact JSON validation"
command -v ps >/dev/null 2>&1 || usage_error "ps is required for process-tree checks"

if [ -n "$WORK_DIR_OPT" ]; then
  WORK_DIR="$WORK_DIR_OPT"
  if [ -e "$WORK_DIR" ]; then
    if [ ! -d "$WORK_DIR" ]; then
      usage_error "--work-dir exists but is not a directory: $WORK_DIR"
    fi
    if [ -n "$(ls -A "$WORK_DIR" 2>/dev/null || true)" ]; then
      usage_error "--work-dir must be empty/new: $WORK_DIR"
    fi
  else
    mkdir -p "$WORK_DIR" || usage_error "cannot create --work-dir: $WORK_DIR"
  fi
  WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
else
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-supervisor-drill.XXXXXX")"
fi
chmod 0700 "$WORK_DIR"

umask 077

DATA_DIR="$WORK_DIR/pgdata"
CASE_ROOT="$WORK_DIR/cases"
mkdir -p "$CASE_ROOT"

PASSED=0
FAILED=0
LOG_DIR=""
ARTIFACT_DIR=""
SOCKET_DIR=""
PID_FILE=""
CASE_DIR=""
SUP_PID=""
SUP_ENV=()
SIGNAL_WRAPPER="plain"
STARTED_SUPERVISORS=""

pass_check() {
  PASSED=$((PASSED + 1))
  printf 'ok %d - %s\n' "$PASSED" "$1"
}

fail_check() {
  FAILED=$((FAILED + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

cleanup() {
  local pid=""
  for pid in $STARTED_SUPERVISORS; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  # Reap any remaining supervisor children and kill leftover servers in the
  # private work tree (best effort; only processes this drill started).
  for pid in $STARTED_SUPERVISORS; do
    if [ -n "$pid" ]; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ] && [ "$KEEP" -eq 0 ]; then
    # Kill any stub/server processes launched by this drill before deletion.
    local p=""
    p="$(ps -A -o pid= -o args= 2>/dev/null | awk -v d="$DATA_DIR" -v c="$CASE_ROOT" 'index($0, d) > 0 || index($0, c) > 0 {print $1}' || true)"
    for pid in $p; do
      kill -KILL "$pid" 2>/dev/null || true
    done
    rm -rf "$WORK_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

copy_evidence() {
  if [ -n "$EVIDENCE_DIR" ] && [ -d "$CASE_ROOT" ]; then
    mkdir -p "$EVIDENCE_DIR/cases"
    cp -R "$CASE_ROOT"/. "$EVIDENCE_DIR/cases/" 2>/dev/null || true
    printf 'captured_cases=%s\n' "$(find "$EVIDENCE_DIR/cases" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l | tr -d '[:space:]')" > "$EVIDENCE_DIR/drill-evidence.txt" 2>/dev/null || true
    printf 'passed=%s failed=%s\n' "$PASSED" "$FAILED" >> "$EVIDENCE_DIR/drill-evidence.txt" 2>/dev/null || true
  fi
}

if env --default-signal=INT --default-signal=QUIT true >/dev/null 2>&1; then
  SIGNAL_WRAPPER="gnu-env"
elif command -v perl >/dev/null 2>&1; then
  SIGNAL_WRAPPER="perl"
fi

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
set_case_paths() {
  local name="$1"
  CASE_DIR="$CASE_ROOT/$name"
  LOG_DIR="$CASE_DIR/logs"
  ARTIFACT_DIR="$CASE_DIR/crash"
  SOCKET_DIR="$CASE_DIR/socket"
  PID_FILE="$CASE_DIR/supervisor.pid"
  mkdir -p "$LOG_DIR" "$ARTIFACT_DIR" "$SOCKET_DIR"
  SUP_ENV=(
    "PGRUST_BIN=$BIN_DIR/postgres"
    "PGDATA=$DATA_DIR"
    "PGRUST_SOCKET_DIR=$SOCKET_DIR"
    "PGRUST_LOG_DIR=$LOG_DIR"
    "PGRUST_ARTIFACT_DIR=$ARTIFACT_DIR"
    "PGRUST_PID_FILE=$PID_FILE"
    "PGRUST_PGSHAREDIR=$BIN_DIR/share"
    "W180_DRILL_SECRET=$SECRET_SENTINEL"
    "W180_DRILL_WORK_DIR=$WORK_DIR"
  )
}

launch_supervisor() {
  local out_log="$1"
  shift
  case "$SIGNAL_WRAPPER" in
    gnu-env)
      env --default-signal=INT --default-signal=QUIT "${SUP_ENV[@]}" \
        bash "$SUPERVISOR" "$@" >>"$out_log" 2>&1 &
      ;;
    perl)
      env "${SUP_ENV[@]}" perl -e "\$SIG{INT}='DEFAULT'; \$SIG{QUIT}='DEFAULT'; exec @ARGV or die 'exec failed';" -- \
        bash "$SUPERVISOR" "$@" >>"$out_log" 2>&1 &
      ;;
    *)
      env "${SUP_ENV[@]}" bash "$SUPERVISOR" "$@" >>"$out_log" 2>&1 &
      ;;
  esac
  SUP_PID=$!
  STARTED_SUPERVISORS="$STARTED_SUPERVISORS $SUP_PID"
}

supervisor_command() {
  # Usage: supervisor_command <case_name> [supervisor options...]
  local case_name="$1"
  shift
  set_case_paths "$case_name"
  local case_log="$CASE_DIR/supervisor.invocation.log"
  : > "$case_log"
  launch_supervisor "$case_log" \
    --bin "$BIN_DIR/postgres" --data-dir "$DATA_DIR" \
    --socket-dir "$SOCKET_DIR" --log-dir "$LOG_DIR" \
    --artifact-dir "$ARTIFACT_DIR" --pid-file "$PID_FILE" "$@"
}

psql_socket() {
  local query="$1"
  PGCONNECT_TIMEOUT=3 "$PSQL_BIN" -h "$SOCKET_DIR" -p "$PORT" -U postgres -d postgres \
    -v ON_ERROR_STOP=1 -tAc "$query"
}

pid_running() {
  local pid="$1" state=""
  if ! kill -0 "$pid" 2>/dev/null; then
    return 1
  fi
  state="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
  case "$state" in
    ''|Z*|z*) return 1 ;;
    *) return 0 ;;
  esac
}

wait_exit() {
  # Usage: wait_exit <pid> <max_tries_100ms>; sets WAIT_RC to exit status (or
  # 124 on timeout). Must be called in the current shell so `wait` can reap
  # the background child directly.
  local pid="$1" max_tries="$2" tries=0 rc=0
  while kill -0 "$pid" 2>/dev/null; do
    if ! pid_running "$pid"; then
      break
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge "$max_tries" ]; then
      WAIT_RC=124
      return 0
    fi
    sleep 0.1
  done
  if wait "$pid"; then
    rc=0
  else
    rc=$?
  fi
  WAIT_RC="$rc"
  return 0
}

wait_for_log_pattern() {
  local file="$1" pattern="$2" max_tries="$3" tries=0
  while [ "$tries" -lt "$max_tries" ]; do
    if [ -f "$file" ] && grep -q -- "$pattern" "$file"; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

wait_supervisor_run_started() {
  local sup_log="$LOG_DIR/supervisor.log" run="$1" max_tries="$2" tries=0
  while [ "$tries" -lt "$max_tries" ]; do
    if [ -f "$sup_log" ] && grep -q "started child run #$run " "$sup_log"; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

run_child_pid() {
  local sup_log="$LOG_DIR/supervisor.log" run="$1" line=""
  line="$(grep "started child run #$run " "$sup_log" 2>/dev/null | tail -n 1 || true)"
  printf '%s' "$line" | sed -n 's/.*started child run #[0-9][0-9]* pid=\([0-9][0-9]*\).*/\1/p'
}

wait_server_ready() {
  local max_tries="$1" tries=0
  while [ "$tries" -lt "$max_tries" ]; do
    if psql_socket 'SELECT 1;' >/dev/null 2>&1; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.2
  done
  return 1
}

list_descendants() {
  local root="$1" ps_out="" frontier="" next="" p="" ppid="" all=""
  ps_out="$(ps -A -o pid= -o ppid= 2>/dev/null || ps -ax -o pid= -o ppid= 2>/dev/null || true)"
  [ -n "$ps_out" ] || return 0
  frontier="$root"
  while [ -n "$frontier" ]; do
    next=""
    while read -r p ppid; do
      [ -n "$p" ] || continue
      case " $frontier " in
        *" $ppid "*)
          case " $all " in
            *" $p "*) ;;
            *)
              all="${all:+$all }$p"
              next="${next:+$next }$p"
              ;;
          esac
          ;;
      esac
    done <<EOF
$ps_out
EOF
    frontier="$next"
  done
  printf '%s' "$all"
}

kill_tree_sigkill() {
  local root="$1" descendants="" d=""
  descendants="$(list_descendants "$root")"
  kill -KILL "$root" 2>/dev/null || true
  for d in $descendants; do
    kill -KILL "$d" 2>/dev/null || true
  done
}

validate_crash_json() {
  local file="$1" run="$2" will="$3" delay="$4" restarts="$5" reason="$6"
  python3 - "$file" "$run" "$will" "$delay" "$restarts" "$reason" "$SECRET_SENTINEL" "$BIN_DIR/postgres" "$DATA_DIR" <<'PY'
import json
import os
import sys

(path, run, will, delay, restarts, reason, secret, binary, data_dir) = sys.argv[1:10]
run = int(run)
will = (will == "true")
delay = int(delay)
restarts = int(restarts)
with open(path, "r", encoding="utf-8") as fh:
    rec = json.load(fh)
assert isinstance(rec, dict), "crash record is not an object"
for key in (
    "timestamp_utc", "timestamp_epoch", "hostname", "supervisor_pid",
    "child_pid", "run_number", "binary", "data_dir", "command",
    "exit_code", "signal_number", "signal_name", "uptime_seconds",
    "last_log_path", "supervisor_log_path", "core_ulimit", "core_pattern",
    "core_pattern_type", "core_note", "core_candidates", "will_restart",
    "restart_delay_seconds", "restarts_in_window", "max_restarts",
    "restart_window_seconds", "restart_reason",
):
    assert key in rec, "missing key %s" % key
assert rec["run_number"] == run, ("run_number", rec["run_number"], run)
assert rec["exit_code"] == 137, ("exit_code", rec["exit_code"])
assert rec["signal_number"] == 9, ("signal_number", rec["signal_number"])
assert rec["signal_name"] == "SIGKILL", ("signal_name", rec["signal_name"])
assert rec["binary"] == binary, ("binary", rec["binary"], binary)
assert rec["data_dir"] == data_dir, ("data_dir", rec["data_dir"], data_dir)
cmd = rec["command"]
assert "-c io_method=sync" in cmd and "-c max_stack_depth=60000" in cmd, cmd
assert "unix_socket_directories=" in cmd, cmd
assert isinstance(rec["uptime_seconds"], int) and rec["uptime_seconds"] >= 0
assert os.path.isfile(rec["last_log_path"]), rec["last_log_path"]
assert os.path.isfile(rec["supervisor_log_path"]), rec["supervisor_log_path"]
assert rec["core_pattern_type"] in ("file", "pipe", "unknown"), rec["core_pattern_type"]
assert isinstance(rec["core_note"], str) and rec["core_note"], rec["core_note"]
assert rec["will_restart"] is will, ("will_restart", rec["will_restart"], will)
assert rec["restart_delay_seconds"] == delay, ("delay", rec["restart_delay_seconds"], delay)
assert rec["restarts_in_window"] == restarts, ("restarts", rec["restarts_in_window"], restarts)
assert rec["max_restarts"] == 3, ("max_restarts", rec["max_restarts"])
assert rec["restart_window_seconds"] == 300, ("window", rec["restart_window_seconds"])
assert rec["restart_reason"] == reason, ("reason", rec["restart_reason"], reason)
assert "core_candidates" in rec and isinstance(rec["core_candidates"], str)
assert secret not in json.dumps(rec), "secret sentinel leaked into crash JSON"
PY
}

validate_crash_jsonl() {
  local file="$1" expected_lines="$2"
  python3 - "$file" "$expected_lines" "$SECRET_SENTINEL" <<'PY'
import json
import sys

path, expected, secret = sys.argv[1:4]
expected = int(expected)
with open(path, "r", encoding="utf-8") as fh:
    lines = [ln for ln in fh.read().splitlines() if ln.strip()]
assert len(lines) == expected, ("jsonl lines", len(lines), expected)
seen = []
for ln in lines:
    rec = json.loads(ln)
    assert rec["run_number"] not in seen, "duplicate run in crashes.jsonl"
    seen.append(rec["run_number"])
    assert secret not in ln, "secret sentinel leaked into crashes.jsonl"
assert sorted(seen) == list(range(1, expected + 1)), seen
PY
}

print_plan
printf '\n[dependency] non_root_uid=%s\n' "$(id -u)"

# ---------------------------------------------------------------------------
# 0. Prepare fresh temp cluster
# ---------------------------------------------------------------------------
printf '\n== setup: fresh private cluster ==\n'
(
  export PGRUST_PGSHAREDIR="$BIN_DIR/share"
  "$BIN_DIR/initdb" -D "$DATA_DIR" --no-locale --encoding UTF8 -U postgres -A trust >"$WORK_DIR/initdb.log" 2>&1
)
chmod 0700 "$DATA_DIR"
printf "\nlisten_addresses = ''\nport = %s\nshared_buffers = '16MB'\n" "$PORT" >> "$DATA_DIR/postgresql.conf"
pass_check "initdb created private UTF8 cluster (data dir 0700)"

# ---------------------------------------------------------------------------
# 1. --check configuration validation
# ---------------------------------------------------------------------------
printf '\n== case 1: supervisor --check ==\n'
CHECK_OUT="$WORK_DIR/check.out"
if env PGRUST_PGSHAREDIR="$BIN_DIR/share" bash "$SUPERVISOR" --check \
    --bin "$BIN_DIR/postgres" --data-dir "$DATA_DIR" \
    --socket-dir "$WORK_DIR/check-socket" --log-dir "$WORK_DIR/check-logs" \
    --artifact-dir "$WORK_DIR/check-crash" --pid-file "$WORK_DIR/check.pid" \
    --restart-base-delay 1 --restart-max-delay 2 --max-restarts 3 \
    --restart-window 300 --stable-uptime 60 --stop-timeout 90 >"$CHECK_OUT" 2>&1; then
  if grep -q '^check: OK$' "$CHECK_OUT" &&
     grep -q '^  io_method=sync$' "$CHECK_OUT" &&
     grep -q '^  max_stack_depth=60000$' "$CHECK_OUT" &&
     grep -q "^  command=$BIN_DIR/postgres -D $DATA_DIR -c io_method=sync -c max_stack_depth=60000 -c unix_socket_directories=$WORK_DIR/check-socket" "$CHECK_OUT"; then
    pass_check "--check OK with expected command and GUC baseline"
  else
    fail_check "--check output missing expected resolved configuration"
  fi
else
  fail_check "--check exited non-zero: $(cat "$CHECK_OUT" 2>/dev/null | tail -n 3)"
fi

# ---------------------------------------------------------------------------
# 2. Graceful start, SQL baseline, HUP, SIGTERM; then SIGINT
# ---------------------------------------------------------------------------
printf '\n== case 2: normal start, SQL, SIGHUP, graceful SIGTERM/SIGINT ==\n'
supervisor_command "graceful" --restart-base-delay 1 --restart-max-delay 4 \
  --max-restarts 2 --restart-window 300 --stable-uptime 60 --stop-timeout 90

if wait_supervisor_run_started 1 100 && wait_server_ready 100; then
  CHILD_PID="$(run_child_pid 1)"
  pass_check "supervisor started server run #1 (child pid $CHILD_PID)"
else
  fail_check "server did not become ready under supervisor"
  CHILD_PID=""
fi

if [ -n "$CHILD_PID" ]; then
  if [ "$(cat "$PID_FILE" 2>/dev/null || true)" = "$SUP_PID" ]; then
    pass_check "PID file contains supervisor PID $SUP_PID"
  else
    fail_check "PID file mismatch (expected $SUP_PID, got '$(cat "$PID_FILE" 2>/dev/null || true)')"
  fi
  if [ -L "$LOG_DIR/current.log" ] && grep -q 'database system is ready to accept connections' "$LOG_DIR/current.log"; then
    pass_check "current.log symlink points at active run log with readiness line"
  else
    fail_check "current.log symlink/readiness missing"
  fi
  RUN1_LOG="$(find "$LOG_DIR" -maxdepth 1 -type f -name 'pgrust-*-run1.log' -print -quit 2>/dev/null || true)"
  if [ -n "$RUN1_LOG" ]; then
    pass_check "timestamped run log exists"
  else
    fail_check "timestamped run log missing"
  fi
  if [ -r "/proc/$CHILD_PID/limits" ]; then
    STACK_LIMITS="$(awk '/^Max stack size/ {print $4 " " $5}' "/proc/$CHILD_PID/limits" 2>/dev/null || true)"
    if [ "$STACK_LIMITS" = "67092480 67092480" ]; then
      pass_check "server /proc limits stack soft/hard = 67092480 bytes (65520 KiB)"
    elif [ "$STACK_LIMITS" = "unlimited unlimited" ]; then
      pass_check "server /proc limits stack soft/hard = unlimited"
    else
      fail_check "unexpected server stack limits: $STACK_LIMITS"
    fi
  fi
  if [ -r "/proc/$CHILD_PID/environ" ]; then
    ENV_DUMP="$(tr '\0' '\n' < "/proc/$CHILD_PID/environ")"
    if grep -qx 'RUST_MIN_STACK=33554432' <<< "$ENV_DUMP"; then
      pass_check "server environment has RUST_MIN_STACK=33554432"
    else
      fail_check "server environment missing RUST_MIN_STACK=33554432"
    fi
    if grep -qx "W180_DRILL_SECRET=$SECRET_SENTINEL" <<< "$ENV_DUMP"; then
      pass_check "secret sentinel present in server env for leak check"
    else
      fail_check "drill secret sentinel was not exported to server environment"
    fi
  fi
  if [ -r "/proc/$CHILD_PID/status" ]; then
    CHILD_UID="$(awk '/^Uid:/ {print $2}' "/proc/$CHILD_PID/status" 2>/dev/null || true)"
    if [ -n "$CHILD_UID" ] && [ "$CHILD_UID" != "0" ]; then
      pass_check "server runs as non-root uid $CHILD_UID"
    else
      fail_check "server uid is root/unknown: $CHILD_UID"
    fi
  fi

  SQL_VERSION="$(psql_socket 'SELECT version();' 2>/dev/null || true)"
  if grep -q 'pgrust 0.4-beta' <<< "$SQL_VERSION"; then
    pass_check "SQL SELECT version() reports pgrust 0.4-beta"
  else
    fail_check "unexpected SQL version output: $SQL_VERSION"
  fi
  SQL_BASELINE="$(psql_socket "SELECT current_setting('io_method') || '|' || current_setting('max_stack_depth') || '|' || current_setting('unix_socket_directories') || '|' || current_setting('data_checksums');" 2>/dev/null || true)"
  if [ "$SQL_BASELINE" = "sync|60000kB|$SOCKET_DIR|on" ]; then
    pass_check "SQL GUC baseline io_method=sync max_stack_depth=60000kB socket dir + checksums on"
  else
    fail_check "unexpected GUC baseline: $SQL_BASELINE"
  fi
  if psql_socket "CREATE TABLE IF NOT EXISTS w180_probe(id int primary key, note text); INSERT INTO w180_probe VALUES (1, 'committed-before-crash') ON CONFLICT (id) DO NOTHING;" >/dev/null 2>&1; then
    pass_check "committed w180_probe seed row before crash scenarios"
  else
    fail_check "failed to commit seed row"
  fi

  HC_RC=0
  HC_OUT="$CASE_DIR/healthcheck.json"
  if bash "$HEALTHCHECK" --socket-dir "$SOCKET_DIR" --port "$PORT" \
      --user postgres --database postgres --psql "$PSQL_BIN" \
      --data-dir "$DATA_DIR" --disk-warn 99 --disk-crit 100 --json >"$HC_OUT" 2>"$CASE_DIR/healthcheck.err"; then
    HC_RC=0
  else
    HC_RC=$?
  fi
  if [ "$HC_RC" -eq 0 ] && grep -q '"status": "healthy"' "$HC_OUT"; then
    pass_check "healthcheck.sh --json reports healthy (exit 0)"
  else
    fail_check "healthcheck.sh failed: exit=$HC_RC output=$(tr '\n' ' ' < "$HC_OUT" 2>/dev/null | head -c 240)"
  fi

  kill -HUP "$SUP_PID" 2>/dev/null || true
  if wait_for_log_pattern "$LOG_DIR/supervisor.log" "forwarded SIGHUP to child pid $CHILD_PID" 30 &&
     wait_for_log_pattern "$LOG_DIR/current.log" "received SIGHUP, reloading configuration files" 50; then
    if kill -0 "$SUP_PID" 2>/dev/null && kill -0 "$CHILD_PID" 2>/dev/null &&
       [ "$(psql_socket 'SELECT 1;' 2>/dev/null || true)" = "1" ]; then
      pass_check "SIGHUP forwarded/reloaded while server and supervisor stay alive"
    else
      fail_check "server/supervisor not healthy after SIGHUP"
    fi
  else
    fail_check "SIGHUP forwarding/reload not observed in logs"
  fi

  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_exit "$SUP_PID" 300
  TERM_RC="$WAIT_RC"
  if [ "$TERM_RC" = "0" ] && [ ! -e "$PID_FILE" ] && [ ! -e "$SOCKET_DIR/.s.PGSQL.$PORT" ] &&
     [ ! -e "$ARTIFACT_DIR/crashes.jsonl" ] && [ -z "$(find "$ARTIFACT_DIR" -name 'crash-*.json' -print -quit)" ] &&
     grep -q 'graceful shutdown complete (signal SIGTERM' "$LOG_DIR/supervisor.log"; then
    pass_check "SIGTERM graceful stop exit 0, no crash artifact/restart, PID file/socket removed"
  else
    fail_check "SIGTERM graceful stop failed (rc=$TERM_RC pidfile=$([ -e "$PID_FILE" ] && echo present || echo gone))"
  fi
else
  fail_check "skipping SQL/HUP/SIGTERM checks because server did not start"
fi

# Second start -> data survives, SIGINT graceful stop.
supervisor_command "graceful-int" --restart-base-delay 1 --restart-max-delay 4 \
  --max-restarts 2 --restart-window 300 --stable-uptime 60 --stop-timeout 90
if wait_supervisor_run_started 1 100 && wait_server_ready 100; then
  CHILD_PID="$(run_child_pid 1)"
  if [ "$(psql_socket 'SELECT note FROM w180_probe WHERE id=1;' 2>/dev/null || true)" = "committed-before-crash" ]; then
    pass_check "committed row survived clean stop/start"
  else
    fail_check "seed row missing after restart"
  fi
  kill -INT "$SUP_PID" 2>/dev/null || true
  wait_exit "$SUP_PID" 300
  INT_RC="$WAIT_RC"
  if [ "$INT_RC" = "0" ] && [ ! -e "$PID_FILE" ] &&
     [ ! -e "$ARTIFACT_DIR/crashes.jsonl" ] && [ -z "$(find "$ARTIFACT_DIR" -name 'crash-*.json' -print -quit)" ] &&
     grep -q 'graceful shutdown complete (signal SIGINT' "$LOG_DIR/supervisor.log"; then
    pass_check "SIGINT graceful stop exit 0, no crash artifact/restart, PID file removed"
  else
    fail_check "SIGINT graceful stop failed (rc=$INT_RC)"
  fi
else
  fail_check "server did not start for SIGINT scenario"
fi

# ---------------------------------------------------------------------------
# 3. Real SIGKILL crash containment, backoff, budget exhaustion, recovery
# ---------------------------------------------------------------------------
printf '\n== case 3: real server SIGKILL crash loop, backoff, artifacts, recovery ==\n'
supervisor_command "crash-loop" --restart-base-delay 1 --restart-max-delay 2 \
  --max-restarts 3 --restart-window 300 --stable-uptime 60 --stop-timeout 90

CRASH_LOOP_OK=1
for RUN in 1 2 3 4; do
  if ! wait_supervisor_run_started "$RUN" 150 || ! wait_server_ready 150; then
    fail_check "crash-loop run #$RUN did not become ready"
    CRASH_LOOP_OK=0
    break
  fi
  CHILD_PID="$(run_child_pid "$RUN")"
  if [ -z "$CHILD_PID" ] || ! kill -0 "$CHILD_PID" 2>/dev/null; then
    fail_check "crash-loop run #$RUN child pid missing/not alive"
    CRASH_LOOP_OK=0
    break
  fi
  if ! psql_socket "INSERT INTO w180_probe VALUES ($((100 + RUN)), 'committed-before-kill-$RUN') ON CONFLICT (id) DO NOTHING;" >/dev/null 2>&1; then
    fail_check "failed to commit row before kill #$RUN"
    CRASH_LOOP_OK=0
    break
  fi
  # Verify the committed count before crashing this generation.
  EXPECT_COUNT=$((1 + RUN))
  COUNT_BEFORE="$(psql_socket 'SELECT count(*) FROM w180_probe;' 2>/dev/null || true)"
  if [ "$COUNT_BEFORE" != "$EXPECT_COUNT" ]; then
    fail_check "run #$RUN pre-crash row count=$COUNT_BEFORE expected $EXPECT_COUNT"
    CRASH_LOOP_OK=0
    break
  fi
  TREE_PIDS="$(list_descendants "$CHILD_PID")"
  kill_tree_sigkill "$CHILD_PID"

  if [ "$RUN" -lt 4 ]; then
    if [ "$RUN" -eq 1 ]; then EXPECT_DELAY=1; EXPECT_RESTARTS=1; else EXPECT_DELAY=2; EXPECT_RESTARTS="$RUN"; fi
    if wait_supervisor_run_started "$((RUN + 1))" 200 && wait_server_ready 200; then
      if kill -0 "$SUP_PID" 2>/dev/null &&
         [ "$(psql_socket 'SELECT count(*) FROM w180_probe;' 2>/dev/null || true)" = "$EXPECT_COUNT" ]; then
        pass_check "crash #$RUN: restarted run #$((RUN + 1)) ready, committed rows=$EXPECT_COUNT intact, tree=[$TREE_PIDS]"
      else
        fail_check "crash #$RUN: supervisor/query failed after restart"
        CRASH_LOOP_OK=0
        break
      fi
    else
      fail_check "crash #$RUN: server did not restart"
      CRASH_LOOP_OK=0
      break
    fi
    CRASH_FILE="$(find "$ARTIFACT_DIR" -maxdepth 1 -type f -name "crash-*-run${RUN}.json" -print 2>/dev/null | sort | head -n 1 || true)"
    if [ -z "$CRASH_FILE" ]; then
      fail_check "crash #$RUN: missing crash JSON artifact"
      CRASH_LOOP_OK=0
      break
    fi
    if validate_crash_json "$CRASH_FILE" "$RUN" "true" "$EXPECT_DELAY" "$EXPECT_RESTARTS" "crash_restart"; then
      pass_check "crash #$RUN JSON fields valid (restart_delay=${EXPECT_DELAY}s, restarts=${EXPECT_RESTARTS}/3)"
    else
      fail_check "crash #$RUN JSON validation failed: $CRASH_FILE"
      CRASH_LOOP_OK=0
      break
    fi
  else
    # Fourth crash must exhaust the restart budget and exit 1.
    wait_exit "$SUP_PID" 300
    LAST_RC="$WAIT_RC"
    CRASH_FILE="$(find "$ARTIFACT_DIR" -maxdepth 1 -type f -name 'crash-*-run4.json' -print 2>/dev/null | sort | head -n 1 || true)"
    if [ "$LAST_RC" = "1" ] && [ ! -e "$PID_FILE" ]; then
      pass_check "crash #4 exhausted budget: supervisor exited 1, PID file removed"
    else
      fail_check "crash #4 expected supervisor exit 1/pidfile removed (rc=$LAST_RC)"
      CRASH_LOOP_OK=0
    fi
    if [ -n "$CRASH_FILE" ] && validate_crash_json "$CRASH_FILE" 4 "false" 0 3 "max_restarts_exceeded"; then
      pass_check "crash #4 JSON will_restart=false reason=max_restarts_exceeded"
    else
      fail_check "crash #4 JSON validation failed"
      CRASH_LOOP_OK=0
    fi
  fi
done

if [ "$CRASH_LOOP_OK" -eq 1 ] && validate_crash_jsonl "$ARTIFACT_DIR/crashes.jsonl" 4; then
  pass_check "crashes.jsonl has 4 ordered unique crash records"
else
  fail_check "crashes.jsonl validation failed"
fi

# Recovery start after crash-loop exhaustion; all committed rows must survive.
supervisor_command "post-crash-recovery" --restart-base-delay 1 --restart-max-delay 2 \
  --max-restarts 1 --restart-window 300 --stable-uptime 60 --stop-timeout 90
if wait_supervisor_run_started 1 150 && wait_server_ready 150; then
  RECOVER_COUNT="$(psql_socket 'SELECT count(*) FROM w180_probe;' 2>/dev/null || true)"
  RECOVER_NOTE4="$(psql_socket 'SELECT note FROM w180_probe WHERE id=104;' 2>/dev/null || true)"
  if [ "$RECOVER_COUNT" = "5" ] && [ "$RECOVER_NOTE4" = "committed-before-kill-4" ]; then
    pass_check "fresh supervisor recovered all 5 committed rows after crash-loop budget exhaustion"
  else
    fail_check "post-crash recovery rows wrong (count=$RECOVER_COUNT note4=$RECOVER_NOTE4)"
  fi
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_exit "$SUP_PID" 300
  REC_RC="$WAIT_RC"
  if [ "$REC_RC" = "0" ] && [ ! -e "$ARTIFACT_DIR/crashes.jsonl" ]; then
    pass_check "post-crash supervisor graceful stop exit 0 with no new crash artifact"
  else
    fail_check "post-crash graceful stop failed (rc=$REC_RC)"
  fi
else
  fail_check "post-crash recovery supervisor did not become ready"
fi

# ---------------------------------------------------------------------------
# 4. Stale PID recovery + duplicate-instance refusal
# ---------------------------------------------------------------------------
printf '\n== case 4: stale PID recovery and duplicate refusal ==\n'
set_case_paths "stale-duplicate"
# Use a known dead PID from a short-lived child of this shell.
( exit 0 ) &
DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null || true
printf '%s\n' "$DEAD_PID" > "$PID_FILE"
CASE_LOG="$CASE_DIR/supervisor.invocation.log"
: > "$CASE_LOG"
launch_supervisor "$CASE_LOG" \
  --bin "$BIN_DIR/postgres" --data-dir "$DATA_DIR" \
  --socket-dir "$SOCKET_DIR" --log-dir "$LOG_DIR" \
  --artifact-dir "$ARTIFACT_DIR" --pid-file "$PID_FILE" \
  --restart-base-delay 1 --restart-max-delay 2 --max-restarts 2 \
  --restart-window 300 --stable-uptime 60 --stop-timeout 90

if wait_supervisor_run_started 1 100 && wait_server_ready 100; then
  if grep -q "removing stale PID file $PID_FILE" "$LOG_DIR/supervisor.log" &&
     [ "$(cat "$PID_FILE" 2>/dev/null || true)" = "$SUP_PID" ]; then
    pass_check "stale PID file (dead pid $DEAD_PID) replaced by live supervisor PID $SUP_PID"
  else
    fail_check "stale PID recovery did not log/replace PID file"
  fi
  ORIG_CHILD="$(run_child_pid 1)"
  # Launch a duplicate supervisor with a private log/crash dir but the same
  # data/socket/PID paths. It must refuse before starting any server or
  # modifying the original PID file/current.log/crash dir.
  DUP_DIR="$CASE_ROOT/duplicate-attempt"
  mkdir -p "$DUP_DIR/logs" "$DUP_DIR/crash"
  DUP_OUT="$DUP_DIR/dup.out"
  DUP_RC=0
  if env PGRUST_BIN="$BIN_DIR/postgres" PGDATA="$DATA_DIR" \
      PGRUST_SOCKET_DIR="$SOCKET_DIR" PGRUST_LOG_DIR="$DUP_DIR/logs" \
      PGRUST_ARTIFACT_DIR="$DUP_DIR/crash" PGRUST_PID_FILE="$PID_FILE" \
      PGRUST_PGSHAREDIR="$BIN_DIR/share" \
      bash "$SUPERVISOR" --bin "$BIN_DIR/postgres" --data-dir "$DATA_DIR" \
      --socket-dir "$SOCKET_DIR" --log-dir "$DUP_DIR/logs" \
      --artifact-dir "$DUP_DIR/crash" --pid-file "$PID_FILE" \
      --max-restarts 0 --stop-timeout 1 >"$DUP_OUT" 2>&1; then
    DUP_RC=0
  else
    DUP_RC=$?
  fi
  if [ "$DUP_RC" -eq 2 ] && grep -q 'refusing duplicate instance' "$DUP_OUT" &&
     [ "$(cat "$PID_FILE" 2>/dev/null || true)" = "$SUP_PID" ] &&
     [ -z "$(find "$DUP_DIR/crash" -name 'crash-*.json' -print -quit)" ] &&
     kill -0 "$SUP_PID" 2>/dev/null && [ "$(psql_socket 'SELECT count(*) FROM w180_probe;' 2>/dev/null || true)" = "5" ]; then
    pass_check "duplicate supervisor refused exit 2; live PID file/log/DB untouched"
  else
    fail_check "duplicate supervisor was not refused safely (rc=$DUP_RC)"
  fi
  if [ "$(run_child_pid 1)" = "$ORIG_CHILD" ] && [ ! -e "$DUP_DIR/logs/supervisor.log" ]; then
    pass_check "duplicate attempt started no child and wrote no supervisor log"
  else
    fail_check "duplicate attempt changed original child or wrote logs"
  fi
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_exit "$SUP_PID" 300
  STALE_RC="$WAIT_RC"
  if [ "$STALE_RC" = "0" ] && [ ! -e "$PID_FILE" ]; then
    pass_check "supervisor holding recovered stale PID file stopped cleanly"
  else
    fail_check "stale-recovery supervisor stop failed (rc=$STALE_RC)"
  fi
else
  fail_check "supervisor did not start on stale PID file"
fi

# Invalid PID file must be refused, not silently overwritten.
INVALID_CASE="$CASE_ROOT/invalid-pid"
mkdir -p "$INVALID_CASE/logs" "$INVALID_CASE/crash" "$INVALID_CASE/socket"
printf 'not-a-pid\n' > "$INVALID_CASE/supervisor.pid"
INV_RC=0
if env PGRUST_BIN="$BIN_DIR/postgres" PGDATA="$DATA_DIR" \
    PGRUST_SOCKET_DIR="$INVALID_CASE/socket" PGRUST_LOG_DIR="$INVALID_CASE/logs" \
    PGRUST_ARTIFACT_DIR="$INVALID_CASE/crash" PGRUST_PID_FILE="$INVALID_CASE/supervisor.pid" \
    PGRUST_PGSHAREDIR="$BIN_DIR/share" \
    bash "$SUPERVISOR" --bin "$BIN_DIR/postgres" --data-dir "$DATA_DIR" \
    --socket-dir "$INVALID_CASE/socket" --log-dir "$INVALID_CASE/logs" \
    --artifact-dir "$INVALID_CASE/crash" --pid-file "$INVALID_CASE/supervisor.pid" \
    --max-restarts 0 --stop-timeout 1 >"$INVALID_CASE/invalid.out" 2>&1; then
  INV_RC=0
else
  INV_RC=$?
fi
if [ "$INV_RC" -eq 2 ] && [ "$(cat "$INVALID_CASE/supervisor.pid")" = "not-a-pid" ] &&
   grep -q 'invalid PID' "$INVALID_CASE/invalid.out"; then
  pass_check "invalid PID file refused exit 2 without overwrite"
else
  fail_check "invalid PID file handling wrong (rc=$INV_RC)"
fi

# ---------------------------------------------------------------------------
# 5. Stop-timeout SIGKILL escalation (stub server + child, ignores TERM/INT)
# ---------------------------------------------------------------------------
printf '\n== case 5: stop-timeout SIGKILL escalation (stub server) ==\n'
STUB_DIR="$CASE_ROOT/stop-timeout"
STUB_STATE="$STUB_DIR/state"
mkdir -p "$STUB_DIR/logs" "$STUB_DIR/crash" "$STUB_DIR/socket" "$STUB_STATE"
STUB_BIN="$STUB_DIR/fake-postgres"
cat > "$STUB_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
trap '' TERM INT HUP
# Ignore single-shot kill probe.
printf '%s\n' "$$" > "$W180_DRILL_STUB_STATE/main.pid"
sleep 300 &
child=$!
printf '%s\n' "$child" > "$W180_DRILL_STUB_STATE/child.pid"
while :; do
  wait "$child" 2>/dev/null || true
  sleep 1
done
EOF
chmod 0755 "$STUB_BIN"
STUB_PID_FILE="$STUB_DIR/supervisor.pid"
: > "$STUB_DIR/stub-start.log"
env PGRUST_BIN="$STUB_BIN" PGDATA="$DATA_DIR" \
  PGRUST_SOCKET_DIR="$STUB_DIR/socket" PGRUST_LOG_DIR="$STUB_DIR/logs" \
  PGRUST_ARTIFACT_DIR="$STUB_DIR/crash" PGRUST_PID_FILE="$STUB_PID_FILE" \
  PGRUST_SKIP_DATA_CHECK=1 PGRUST_ALLOW_LOW_STACK=1 \
  W180_DRILL_STUB_STATE="$STUB_STATE" W180_DRILL_SECRET="$SECRET_SENTINEL" \
  bash "$SUPERVISOR" --bin "$STUB_BIN" --data-dir "$DATA_DIR" \
  --socket-dir "$STUB_DIR/socket" --log-dir "$STUB_DIR/logs" \
  --artifact-dir "$STUB_DIR/crash" --pid-file "$STUB_PID_FILE" \
  --max-restarts 0 --stop-timeout 1 >>"$STUB_DIR/stub-start.log" 2>&1 &
STUB_SUP_PID=$!
STARTED_SUPERVISORS="$STARTED_SUPERVISORS $STUB_SUP_PID"
# Wait for stub parent and its child to initialize.
STUB_OK=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if [ -s "$STUB_STATE/main.pid" ] && [ -s "$STUB_STATE/child.pid" ]; then
    STUB_OK=1
    break
  fi
  sleep 0.1
done
if [ "$STUB_OK" -eq 1 ]; then
  STUB_MAIN_PID="$(cat "$STUB_STATE/main.pid")"
  STUB_CHILD_PID="$(cat "$STUB_STATE/child.pid")"
  kill -TERM "$STUB_SUP_PID" 2>/dev/null || true
  wait_exit "$STUB_SUP_PID" 150
  STUB_RC="$WAIT_RC"
  if [ "$STUB_RC" = "0" ] && ! pid_running "$STUB_MAIN_PID" &&
     ! pid_running "$STUB_CHILD_PID" &&
     grep -q "stop timeout (1s) elapsed; sent SIGKILL to child pid $STUB_MAIN_PID" "$STUB_DIR/logs/supervisor.log" &&
     grep -q "descendant(s) $STUB_CHILD_PID" "$STUB_DIR/logs/supervisor.log" &&
     [ ! -e "$STUB_PID_FILE" ] && [ ! -e "$STUB_DIR/crash/crashes.jsonl" ]; then
    pass_check "stop timeout SIGKILL killed stub server pid $STUB_MAIN_PID and child $STUB_CHILD_PID; exit 0, no crash artifact"
  else
    MAIN_ALIVE=no; if pid_running "$STUB_MAIN_PID"; then MAIN_ALIVE=yes; fi
    CHILD_ALIVE=no; if pid_running "$STUB_CHILD_PID"; then CHILD_ALIVE=yes; fi
    fail_check "stop-timeout escalation failed (rc=$STUB_RC main_alive=$MAIN_ALIVE child_alive=$CHILD_ALIVE)"
  fi
else
  fail_check "stub server did not start under supervisor"
fi

# Graceful immediate exit with a long --stop-timeout must not leave an orphan
# timer sleep process behind.
GRACE_DIR="$CASE_ROOT/stop-timer-cleanup"
GRACE_STATE="$GRACE_DIR/state"
mkdir -p "$GRACE_DIR/logs" "$GRACE_DIR/crash" "$GRACE_DIR/socket" "$GRACE_STATE"
cat > "$GRACE_DIR/fake-postgres" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
trap 'exit 0' TERM INT
printf '%s\n' "$$" > "$W180_DRILL_STUB_STATE/main.pid"
while :; do
  sleep 1
done
EOF
chmod 0755 "$GRACE_DIR/fake-postgres"
env PGRUST_BIN="$GRACE_DIR/fake-postgres" PGDATA="$DATA_DIR" \
  PGRUST_SOCKET_DIR="$GRACE_DIR/socket" PGRUST_LOG_DIR="$GRACE_DIR/logs" \
  PGRUST_ARTIFACT_DIR="$GRACE_DIR/crash" PGRUST_PID_FILE="$GRACE_DIR/supervisor.pid" \
  PGRUST_SKIP_DATA_CHECK=1 PGRUST_ALLOW_LOW_STACK=1 \
  W180_DRILL_STUB_STATE="$GRACE_STATE" \
  bash "$SUPERVISOR" --bin "$GRACE_DIR/fake-postgres" --data-dir "$DATA_DIR" \
  --socket-dir "$GRACE_DIR/socket" --log-dir "$GRACE_DIR/logs" \
  --artifact-dir "$GRACE_DIR/crash" --pid-file "$GRACE_DIR/supervisor.pid" \
  --max-restarts 0 --stop-timeout 47 >>"$GRACE_DIR/supervisor.invocation.log" 2>&1 &
GRACE_SUP_PID=$!
STARTED_SUPERVISORS="$STARTED_SUPERVISORS $GRACE_SUP_PID"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$GRACE_STATE/main.pid" ] && break
  sleep 0.1
done
kill -TERM "$GRACE_SUP_PID" 2>/dev/null || true
wait_exit "$GRACE_SUP_PID" 150
GRACE_RC="$WAIT_RC"
sleep 0.2
SLEEP47_COUNT="$(ps -A -o args= 2>/dev/null | awk '$1 == "sleep" && $2 == "47" {c++} END {print c + 0}')"
if [ "$GRACE_RC" = "0" ] && [ "$SLEEP47_COUNT" = "0" ]; then
  pass_check "graceful stop cancels stop timer without orphan sleep 47 process"
else
  fail_check "graceful stop left stop-timer sleep process or failed (rc=$GRACE_RC sleep47=$SLEEP47_COUNT)"
fi

# ---------------------------------------------------------------------------
# 6. Secret sentinel scan across all logs/artifacts produced by real server
# ---------------------------------------------------------------------------
printf '\n== secret/path leak scan ==\n'
LEAK_HITS="$(grep -R -l -- "$SECRET_SENTINEL" "$CASE_ROOT" 2>/dev/null || true)"
# Exclude only the stub state/command environment files? No file should carry it.
if [ -z "$LEAK_HITS" ]; then
  pass_check "secret sentinel absent from all case logs and crash artifacts"
else
  fail_check "secret sentinel leaked into: $(printf '%s' "$LEAK_HITS" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# Summary / cleanup / optional evidence export
# ---------------------------------------------------------------------------
printf '\nwork_dir=%s keep=%s\n' "$WORK_DIR" "$KEEP"
copy_evidence
printf 'supervisor_live_drill.sh: %d passed, %d failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
exit 0
