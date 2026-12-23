#!/usr/bin/env bash
# shellcheck disable=SC2329
# Offline self-tests for deploy/supervisor/pgrust-supervisor.sh and the W180
# supervisor live-drill wrapper. No Docker, real server, pgrust artifact, or
# network is used: a tiny bash stub stands in for the server binary.
#
# Bash 3.2+ compatible (macOS and Linux). Prints a pass/fail summary and exits
# non-zero on any failure.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SUPERVISOR="$ROOT_DIR/deploy/supervisor/pgrust-supervisor.sh"
DRILL="$ROOT_DIR/scripts/ops/supervisor_live_drill.sh"

passed=0
failed=0

pass() {
  passed=$((passed + 1))
  printf 'ok %d - %s\n' "$passed" "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'not ok %d - %s\n' "$failed" "$1" >&2
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-supervisor-tests.XXXXXX")"
ACTIVE_SUPERVISORS=""

cleanup() {
  local pid=""
  for pid in $ACTIVE_SUPERVISORS; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  # Kill any stub server/grandchild still carrying this test's state path.
  local p=""
  p="$(ps -A -o pid= -o args= 2>/dev/null | awk -v d="$TMP" 'index($0, d) > 0 {print $1}' || true)"
  for pid in $p; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

STUB="$TMP/fake-postgres"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${STUB_STATE_DIR:?}"
mode="${STUB_MODE:-sleep}"
printf '%s\n' "$$" > "$state/child.pid"
printf '%s\n' "$*" > "$state/args"
printf 'start %s\n' "$$" >> "$state/starts"
if [ "$mode" = "exit0" ]; then
  exit 0
fi
if [ "$mode" = "exit3" ]; then
  exit 3
fi
if [ "$mode" = "ignore" ]; then
  trap '' TERM INT HUP
  sleep 300 &
  child=$!
  printf '%s\n' "$child" > "$state/grandchild.pid"
  while :; do
    wait "$child" 2>/dev/null || true
    sleep 1
  done
fi
if [ "$mode" = "int" ]; then
  # Bash cannot reset an inherited ignored SIGINT, so use Python for this
  # stub: Python can install its SIGINT handler and exit 0 cleanly.
  exec python3 -c 'import os, signal, sys, time
def _stop(signum, frame):
    os._exit(0)
signal.signal(signal.SIGINT, _stop)
with open(sys.argv[1], "w") as fh:
    fh.write(str(os.getpid()))
time.sleep(60)' "$state/int-ready"
fi
trap 'printf "HUP\n" >> "$state/signals"' HUP
trap 'printf "TERM\n" >> "$state/signals"; exit 0' TERM
trap 'printf "INT\n" >> "$state/signals"; exit 0' INT
while :; do
  sleep 0.2 &
  wait "$!" 2>/dev/null || true
done
EOF
chmod 0755 "$STUB"

python3 -c 'import json' >/dev/null 2>&1 || {
  printf 'test_supervisor_live_drill.sh: python3 with json module is required\n' >&2
  exit 1
}

SIGNAL_WRAPPER="plain"
if env --default-signal=INT --default-signal=QUIT true >/dev/null 2>&1; then
  SIGNAL_WRAPPER="gnu-env"
elif command -v perl >/dev/null 2>&1; then
  SIGNAL_WRAPPER="perl"
fi

pid_alive() {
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

wait_pid_exit() {
  local pid="$1" max_tries="$2" tries=0 rc=0
  while kill -0 "$pid" 2>/dev/null; do
    if ! pid_alive "$pid"; then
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

WAIT_RC=0

wait_file() {
  local file="$1" max_tries="$2" tries=0
  while [ "$tries" -lt "$max_tries" ]; do
    if [ -s "$file" ]; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

wait_grep() {
  local file="$1" pattern="$2" max_tries="$3" tries=0
  while [ "$tries" -lt "$max_tries" ]; do
    if [ -f "$file" ] && grep -q -- "$pattern" "$file" 2>/dev/null; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

wait_starts() {
  local state="$1" expected="$2" max_tries="$3" tries=0 count=0
  while [ "$tries" -lt "$max_tries" ]; do
    count=0
    if [ -f "$state/starts" ]; then
      count="$(wc -l < "$state/starts" | tr -d '[:space:]')"
    fi
    if [ "$count" -ge "$expected" ]; then
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

# Per-case directories: logs, crash, socket, pid, state, invocation.log.
CASE_NO=0
new_case() {
  CASE_NO=$((CASE_NO + 1))
  CASE="$TMP/case$CASE_NO"
  CASE_LOG="$CASE/invocation.log"
  CASE_STATE="$CASE/state"
  mkdir -p "$CASE/logs" "$CASE/crash" "$CASE/socket" "$CASE_STATE"
  : > "$CASE_LOG"
}

# Launch supervisor with default SIGINT/SIGQUIT dispositions so INT forwarding
# is testable even from a non-interactive background job.
launch_sup() {
  local mode="$1"
  shift
  if [ "$SIGNAL_WRAPPER" = "gnu-env" ]; then
    env --default-signal=INT --default-signal=QUIT "${SUP_ENV[@]}" \
      STUB_STATE_DIR="$CASE_STATE" STUB_MODE="$mode" \
      bash "$SUPERVISOR" --bin "$STUB" --data-dir "$TMP/data" \
      --socket-dir "$CASE/socket" --log-dir "$CASE/logs" \
      --artifact-dir "$CASE/crash" --pid-file "$CASE/supervisor.pid" \
      "$@" >>"$CASE_LOG" 2>&1 &
  elif [ "$SIGNAL_WRAPPER" = "perl" ]; then
    env "${SUP_ENV[@]}" STUB_STATE_DIR="$CASE_STATE" STUB_MODE="$mode" \
      perl -e "\$SIG{INT}='DEFAULT'; \$SIG{QUIT}='DEFAULT'; exec @ARGV or die 'exec failed';" -- \
      bash "$SUPERVISOR" --bin "$STUB" --data-dir "$TMP/data" \
      --socket-dir "$CASE/socket" --log-dir "$CASE/logs" \
      --artifact-dir "$CASE/crash" --pid-file "$CASE/supervisor.pid" \
      "$@" >>"$CASE_LOG" 2>&1 &
  else
    env "${SUP_ENV[@]}" STUB_STATE_DIR="$CASE_STATE" STUB_MODE="$mode" \
      bash "$SUPERVISOR" --bin "$STUB" --data-dir "$TMP/data" \
      --socket-dir "$CASE/socket" --log-dir "$CASE/logs" \
      --artifact-dir "$CASE/crash" --pid-file "$CASE/supervisor.pid" \
      "$@" >>"$CASE_LOG" 2>&1 &
  fi
  SUP_PID=$!
  ACTIVE_SUPERVISORS="$ACTIVE_SUPERVISORS $SUP_PID"
}

wait_ready_file() {
  wait_file "$CASE_STATE/child.pid" 100
}

json_field() {
  local file="$1" expr="$2"
  python3 - "$file" "$expr" <<'PY'
import json
import sys

path, expr = sys.argv[1:3]
with open(path, "r", encoding="utf-8") as fh:
    rec = json.load(fh)
for part in expr.split("."):
    rec = rec[part]
if isinstance(rec, bool):
    print("true" if rec else "false")
else:
    print(rec)
PY
}

# ---------------------------------------------------------------------------
# 1. Drill script help / dry-run / usage errors
# ---------------------------------------------------------------------------
if out="$(bash "$DRILL" --help 2>&1)" &&
   grep -q -- '--bin-dir' <<<"$out" &&
   grep -q -- '--dry-run' <<<"$out" &&
   grep -q -- '--evidence-dir' <<<"$out" &&
   grep -q 'Never run as root' <<<"$out"; then
  pass "supervisor_live_drill --help documents options and non-root requirement"
else
  fail "supervisor_live_drill --help missing expected options"
fi

DRY="$TMP/dry-run-should-not-exist"
if out="$(bash "$DRILL" --dry-run --work-dir "$DRY" --evidence-dir "$DRY-ev" 2>&1)" &&
   grep -q '^check: OK (dry-run; no files or servers started)$' <<<"$out" &&
   [[ ! -e "$DRY" && ! -e "$DRY-ev" ]]; then
  pass "supervisor_live_drill --dry-run prints plan and creates no files"
else
  fail "supervisor_live_drill --dry-run behavior wrong"
fi

set +e
bash "$DRILL" --no-such-option >/dev/null 2>&1
rc=$?
bash "$DRILL" --port nope --dry-run >/dev/null 2>&1
rc2=$?
set -e
if [ "$rc" -eq 2 ] && [ "$rc2" -eq 2 ]; then
  pass "supervisor_live_drill rejects unknown option/bad port with exit 2"
else
  fail "supervisor_live_drill usage errors wrong (rc=$rc/$rc2)"
fi

# ---------------------------------------------------------------------------
# 2. Supervisor help / invalid config
# ---------------------------------------------------------------------------
if out="$(bash "$SUPERVISOR" --help 2>&1)" &&
   grep -q 'stale PID file' <<<"$out" &&
   grep -q 'descendant processes' <<<"$out" &&
   grep -q 'refuse to start' <<<"$out"; then
  pass "supervisor --help documents stale/duplicate PID and descendant SIGKILL behavior"
else
  fail "supervisor --help missing PID/descendant documentation"
fi

mkdir -p "$TMP/data"
chmod 0700 "$TMP/data"
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
  "PGRUST_LOG_DIR=$TMP/invalid-logs"
  "PGRUST_ARTIFACT_DIR=$TMP/invalid-crash"
  "PGRUST_PID_FILE=$TMP/invalid.pid"
)
set +e
out="$(env "${SUP_ENV[@]}" bash "$SUPERVISOR" --check --bin "$STUB" --data-dir "$TMP/data" \
  --socket-dir "$TMP/invalid-socket" --log-dir "$TMP/invalid-logs" \
  --artifact-dir "$TMP/invalid-crash" --pid-file "$TMP/invalid.pid" 2>&1)"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -q '^check: OK$' <<<"$out"; then
  pass "stub supervisor --check accepts test configuration"
else
  fail "stub supervisor --check failed (rc=$rc)"
fi

set +e
out="$(env RUST_MIN_STACK=1024 PGRUST_SKIP_DATA_CHECK=1 PGRUST_ALLOW_LOW_STACK=1 \
  bash "$SUPERVISOR" --check --bin "$STUB" --data-dir "$TMP/data" \
  --socket-dir "$TMP/invalid-socket" --log-dir "$TMP/invalid-logs" \
  --artifact-dir "$TMP/invalid-crash" --pid-file "$TMP/invalid.pid" 2>&1)"
rc=$?
set -e
if [ "$rc" -eq 2 ] && grep -q 'RUST_MIN_STACK must be >= 33554432' <<<"$out"; then
  pass "supervisor --check rejects low RUST_MIN_STACK with exit 2"
else
  fail "supervisor --check low stack behavior wrong (rc=$rc)"
fi

# ---------------------------------------------------------------------------
# 3. Normal start, HUP forwarding, graceful SIGTERM (no crash/restart)
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup sleep --restart-base-delay 1 --restart-max-delay 4 --max-restarts 2 \
  --restart-window 300 --stable-uptime 60 --stop-timeout 90
if wait_ready_file && wait_starts "$CASE_STATE" 1 50; then
  CHILD="$(cat "$CASE_STATE/child.pid")"
  STARTS_ARGS="$(cat "$CASE_STATE/args")"
  if grep -q -- '-c io_method=sync -c max_stack_depth=60000' <<<"$STARTS_ARGS" &&
     [ "$(cat "$CASE/supervisor.pid")" = "$SUP_PID" ] &&
     [ -L "$CASE/logs/current.log" ]; then
    pass "normal start writes PID file, current.log symlink, and required command args"
  else
    fail "normal start state/PID/args wrong"
  fi
  kill -HUP "$SUP_PID" 2>/dev/null || true
  if wait_grep "$CASE_STATE/signals" '^HUP$' 50; then
    if pid_alive "$SUP_PID" && pid_alive "$CHILD"; then
      pass "SIGHUP forwarded to child; supervisor and child stay alive"
    else
      fail "SIGHUP terminated supervisor/child"
    fi
  else
    fail "SIGHUP not forwarded to stub child"
  fi
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_pid_exit "$SUP_PID" 100
  if [ "$WAIT_RC" = "0" ] && [ ! -e "$CASE/supervisor.pid" ] &&
     [ ! -e "$CASE/crash/crashes.jsonl" ] &&
     [ -z "$(find "$CASE/crash" -name 'crash-*.json' -print -quit)" ] &&
     wait_grep "$CASE_STATE/signals" '^TERM$' 30 &&
     grep -q 'graceful shutdown complete (signal SIGTERM' "$CASE/logs/supervisor.log"; then
    pass "graceful SIGTERM forwarded: exit 0, PID file removed, no crash/restart"
  else
    fail "graceful SIGTERM behavior wrong (rc=$WAIT_RC)"
  fi
else
  fail "stub server did not start under supervisor"
fi

# ---------------------------------------------------------------------------
# 4. Graceful SIGINT
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup int --max-restarts 2 --stop-timeout 90
if wait_ready_file && wait_file "$CASE_STATE/int-ready" 100; then
  kill -INT "$SUP_PID" 2>/dev/null || true
  wait_pid_exit "$SUP_PID" 100
  if [ "$WAIT_RC" = "0" ] && [ ! -e "$CASE/supervisor.pid" ] &&
     [ ! -e "$CASE/crash/crashes.jsonl" ] &&
     grep -q "forwarded SIGINT to child pid" "$CASE/logs/supervisor.log" &&
     grep -q 'graceful shutdown complete (signal SIGINT' "$CASE/logs/supervisor.log"; then
    pass "graceful SIGINT forwarded: exit 0, no crash artifact/restart"
  else
    fail "graceful SIGINT behavior wrong (rc=$WAIT_RC)"
  fi
else
  fail "stub server did not start for SIGINT test"
fi

# ---------------------------------------------------------------------------
# 5. Clean child exit 0 is not restarted; nonzero exit writes artifact
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup exit0 --max-restarts 2 --stop-timeout 5
wait_pid_exit "$SUP_PID" 100
if [ "$WAIT_RC" = "0" ] && [ "$(wc -l < "$CASE_STATE/starts" | tr -d '[:space:]')" = "1" ] &&
   [ ! -e "$CASE/crash/crashes.jsonl" ] && [ ! -e "$CASE/supervisor.pid" ]; then
  pass "clean child exit 0 exits 0 without restart or crash artifact"
else
  fail "clean exit 0 handling wrong (rc=$WAIT_RC)"
fi

new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup exit3 --max-restarts 0 --stop-timeout 5
wait_pid_exit "$SUP_PID" 100
C3="$(find "$CASE/crash" -name 'crash-*-run1.json' -print -quit 2>/dev/null || true)"
if [ "$WAIT_RC" = "1" ] && [ -n "$C3" ] &&
   [ "$(json_field "$C3" exit_code)" = "3" ] &&
   [ "$(json_field "$C3" signal_number)" = "0" ] &&
   [ "$(json_field "$C3" signal_name)" = "none" ] &&
   [ "$(json_field "$C3" will_restart)" = "false" ] &&
   [ "$(json_field "$C3" restart_reason)" = "max_restarts_exceeded" ] &&
   [ "$(wc -l < "$CASE/crash/crashes.jsonl" | tr -d '[:space:]')" = "1" ]; then
  pass "nonzero exit (no signal) writes crash JSON/JSONL and exits 1 at max_restarts=0"
else
  fail "nonzero exit crash artifact handling wrong (rc=$WAIT_RC file=$C3)"
fi

# ---------------------------------------------------------------------------
# 6. SIGKILL retry backoff 1s/2s and budget exhaustion
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup sleep --restart-base-delay 1 --restart-max-delay 2 --max-restarts 2 \
  --restart-window 300 --stable-uptime 60 --stop-timeout 90
CRASH_LOOP=$(
  set +e
  ok=1
  for run in 1 2 3; do
    if ! wait_ready_file || ! wait_starts "$CASE_STATE" "$run" 80; then ok=0; break; fi
    child="$(cat "$CASE_STATE/child.pid")"
    kill -KILL "$child" 2>/dev/null || true
    if [ "$run" -lt 3 ]; then
      next=$((run + 1))
      if ! wait_starts "$CASE_STATE" "$next" 150; then ok=0; break; fi
    fi
  done
  printf '%s' "$ok"
)
wait_pid_exit "$SUP_PID" 150
F1="$(find "$CASE/crash" -name 'crash-*-run1.json' -print -quit 2>/dev/null || true)"
F2="$(find "$CASE/crash" -name 'crash-*-run2.json' -print -quit 2>/dev/null || true)"
F3="$(find "$CASE/crash" -name 'crash-*-run3.json' -print -quit 2>/dev/null || true)"
if [ "$CRASH_LOOP" = "1" ] && [ "$WAIT_RC" = "1" ] &&
   [ -n "$F1" ] && [ -n "$F2" ] && [ -n "$F3" ] &&
   [ "$(json_field "$F1" exit_code)" = "137" ] &&
   [ "$(json_field "$F1" signal_number)" = "9" ] &&
   [ "$(json_field "$F1" signal_name)" = "SIGKILL" ] &&
   [ "$(json_field "$F1" will_restart)" = "true" ] &&
   [ "$(json_field "$F1" restart_delay_seconds)" = "1" ] &&
   [ "$(json_field "$F1" restarts_in_window)" = "1" ] &&
   [ "$(json_field "$F2" restart_delay_seconds)" = "2" ] &&
   [ "$(json_field "$F2" restarts_in_window)" = "2" ] &&
   [ "$(json_field "$F3" will_restart)" = "false" ] &&
   [ "$(json_field "$F3" restart_delay_seconds)" = "0" ] &&
   [ "$(json_field "$F3" restarts_in_window)" = "2" ] &&
   [ "$(json_field "$F3" restart_reason)" = "max_restarts_exceeded" ] &&
   [ "$(wc -l < "$CASE/crash/crashes.jsonl" | tr -d '[:space:]')" = "3" ] &&
   [ ! -e "$CASE/supervisor.pid" ]; then
  pass "SIGKILL restarts with 1s/2s backoff, decodes SIGKILL, exhausts budget exit 1"
else
  fail "SIGKILL crash-loop/backoff behavior wrong (loop=$CRASH_LOOP rc=$WAIT_RC)"
fi

# ---------------------------------------------------------------------------
# 7. Clean stop while supervisor is waiting in restart backoff
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup sleep --restart-base-delay 5 --restart-max-delay 5 --max-restarts 5 \
  --restart-window 300 --stable-uptime 60 --stop-timeout 90
if wait_ready_file; then
  kill -KILL "$(cat "$CASE_STATE/child.pid")" 2>/dev/null || true
  if wait_grep "$CASE/logs/supervisor.log" 'restarting in 5s' 100; then
    kill -TERM "$SUP_PID" 2>/dev/null || true
    wait_pid_exit "$SUP_PID" 100
    if [ "$WAIT_RC" = "0" ] && [ ! -e "$CASE/supervisor.pid" ] &&
       [ "$(wc -l < "$CASE_STATE/starts" | tr -d '[:space:]')" = "1" ] &&
       grep -q 'shutdown requested during restart backoff; exiting cleanly' "$CASE/logs/supervisor.log"; then
      pass "SIGTERM during restart backoff exits 0 without launching another run"
    else
      fail "stop during backoff behavior wrong (rc=$WAIT_RC)"
    fi
  else
    fail "supervisor did not enter restart backoff"
  fi
else
  fail "stub server did not start for backoff-stop test"
fi

# ---------------------------------------------------------------------------
# 8. Stale PID recovery, duplicate instance refusal, invalid PID refusal
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
( exit 0 ) &
DEAD=$!
wait "$DEAD" 2>/dev/null || true
printf '%s\n' "$DEAD" > "$CASE/supervisor.pid"
launch_sup sleep --max-restarts 2 --stop-timeout 90
if wait_ready_file && wait_starts "$CASE_STATE" 1 50; then
  if [ "$(cat "$CASE/supervisor.pid")" = "$SUP_PID" ] &&
     grep -q "removing stale PID file $CASE/supervisor.pid" "$CASE/logs/supervisor.log"; then
    pass "stale PID file removed with warning and replaced by live supervisor PID"
  else
    fail "stale PID replacement wrong"
  fi
  cp "$CASE/logs/supervisor.log" "$CASE/logs/supervisor.before-dup"
  # Duplicate uses the same PID/log/artifact paths; must refuse before touching any.
  set +e
  dup_out="$(env "${SUP_ENV[@]}" STUB_STATE_DIR="$CASE_STATE" STUB_MODE="sleep" \
    bash "$SUPERVISOR" --bin "$STUB" --data-dir "$TMP/data" \
    --socket-dir "$CASE/socket" --log-dir "$CASE/logs" \
    --artifact-dir "$CASE/crash" --pid-file "$CASE/supervisor.pid" \
    --max-restarts 0 --stop-timeout 1 2>&1)"
  dup_rc=$?
  set -e
  if [ "$dup_rc" -eq 2 ] && grep -q 'refusing duplicate instance' <<<"$dup_out" &&
     [ "$(cat "$CASE/supervisor.pid")" = "$SUP_PID" ] &&
     cmp -s "$CASE/logs/supervisor.log" "$CASE/logs/supervisor.before-dup" &&
     pid_alive "$SUP_PID" &&
     [ "$(wc -l < "$CASE_STATE/starts" | tr -d '[:space:]')" = "1" ]; then
    pass "duplicate supervisor refused exit 2; PID/log/child untouched"
  else
    fail "duplicate supervisor handling wrong (rc=$dup_rc)"
  fi
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_pid_exit "$SUP_PID" 100
  if [ "$WAIT_RC" = "0" ] && [ ! -e "$CASE/supervisor.pid" ] &&
     [ ! -e "$CASE/crash/crashes.jsonl" ]; then
    pass "supervisor with recovered stale PID stops cleanly"
  else
    fail "recovered-PID supervisor stop failed (rc=$WAIT_RC)"
  fi
else
  fail "supervisor did not recover stale PID file"
fi

new_case
printf 'not-a-pid\n' > "$CASE/supervisor.pid"
set +e
inv_out="$(env "${SUP_ENV[@]}" STUB_STATE_DIR="$CASE_STATE" STUB_MODE="sleep" \
  bash "$SUPERVISOR" --bin "$STUB" --data-dir "$TMP/data" \
  --socket-dir "$CASE/socket" --log-dir "$CASE/logs" \
  --artifact-dir "$CASE/crash" --pid-file "$CASE/supervisor.pid" 2>&1)"
inv_rc=$?
set -e
if [ "$inv_rc" -eq 2 ] && grep -q 'invalid PID' <<<"$inv_out" &&
   [ "$(cat "$CASE/supervisor.pid")" = "not-a-pid" ] &&
   [ ! -e "$CASE_STATE/starts" ] && [ ! -e "$CASE/logs/supervisor.log" ]; then
  pass "invalid PID file refused exit 2 without overwrite or child start"
else
  fail "invalid PID file handling wrong (rc=$inv_rc)"
fi

# ---------------------------------------------------------------------------
# 9. Stop timeout SIGKILL kills stub server and child descendant
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup ignore --max-restarts 0 --stop-timeout 1
if wait_file "$CASE_STATE/grandchild.pid" 100; then
  STUB_MAIN="$(cat "$CASE_STATE/child.pid")"
  STUB_KID="$(cat "$CASE_STATE/grandchild.pid")"
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_pid_exit "$SUP_PID" 150
  sleep 0.2
  if [ "$WAIT_RC" = "0" ] &&
     ! pid_alive "$STUB_MAIN" && ! pid_alive "$STUB_KID" &&
     grep -q "stop timeout (1s) elapsed; sent SIGKILL to child pid $STUB_MAIN" "$CASE/logs/supervisor.log" &&
     grep -q "descendant(s) $STUB_KID" "$CASE/logs/supervisor.log" &&
     [ ! -e "$CASE/supervisor.pid" ] && [ ! -e "$CASE/crash/crashes.jsonl" ]; then
    pass "stop timeout SIGKILL terminates stub server and child; exit 0, no crash artifact"
  else
    fail "stop-timeout tree SIGKILL wrong (rc=$WAIT_RC main=$(pid_alive "$STUB_MAIN" && echo alive || echo dead) kid=$(pid_alive "$STUB_KID" && echo alive || echo dead))"
  fi
else
  fail "ignore-signal stub server/child did not start"
fi

# ---------------------------------------------------------------------------
# 10. Graceful stop cancels stop timer without leaving orphan sleep
# ---------------------------------------------------------------------------
new_case
SUP_ENV=(
  "RUST_MIN_STACK=33554432"
  "PGRUST_SKIP_DATA_CHECK=1"
  "PGRUST_ALLOW_LOW_STACK=1"
)
launch_sup sleep --max-restarts 0 --stop-timeout 43
if wait_ready_file; then
  kill -TERM "$SUP_PID" 2>/dev/null || true
  wait_pid_exit "$SUP_PID" 100
  sleep 0.2
  SLEEP43="$(ps -A -o args= 2>/dev/null | awk '$1 == "sleep" && $2 == "43" {c++} END {print c + 0}')"
  if [ "$WAIT_RC" = "0" ] && [ "$SLEEP43" = "0" ] && [ ! -e "$CASE/supervisor.pid" ]; then
    pass "graceful stop cancels stop timer without orphan sleep 43 process"
  else
    fail "stop-timer cleanup wrong (rc=$WAIT_RC sleep43=$SLEEP43)"
  fi
else
  fail "stub server did not start for timer-cleanup test"
fi

printf 'test_supervisor_live_drill.sh: %d passed, %d failed\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]
