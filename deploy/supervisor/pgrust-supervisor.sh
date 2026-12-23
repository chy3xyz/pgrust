#!/usr/bin/env bash
# pgrust-supervisor.sh — external supervisor/watchdog for the pgrust server.
#
# pgrust runs all client backends as threads inside a single server process.
# Current builds fork a small postmaster crash-supervisor parent that can
# restart a crashed server generation, but startup crashes, fatal process-wide
# aborts/signals, OOM kills, or restart_after_crash=off still terminate the
# top-level process. Production and non-systemd deployments therefore need an
# external supervisor that restarts the whole server, captures crash artifacts,
# and forwards graceful-shutdown signals.
#
# Required pgrust runtime settings enforced by this wrapper:
#   RUST_MIN_STACK=33554432 (exported to the child)
#   stack limit 65520 KiB (ulimit -s 65520, inherited by the child)
#   -c io_method=sync -c max_stack_depth=60000 (passed on the command line)
#
# Dependencies: bash, POSIX/coreutils utilities (date, sleep, mkdir, kill,
# dirname, basename, hostname, tr, ln). JSON artifacts are written by plain
# bash; jq and python3 are NOT required (python3 is only useful for pretty-
# printing/validating the JSON artifacts after a crash).

set -euo pipefail

SCRIPT_NAME="${0##*/}"

# ---------------------------------------------------------------------------
# Configuration (environment defaults; flags override)
# ---------------------------------------------------------------------------
PGRUST_BIN="${PGRUST_BIN:-/opt/pgrust/bin/postgres}"
PGDATA="${PGDATA:-/var/lib/pgrust}"
PGRUST_SOCKET_DIR="${PGRUST_SOCKET_DIR:-/run/pgrust}"
PGRUST_LOG_DIR="${PGRUST_LOG_DIR:-/var/log/pgrust}"
PGRUST_ARTIFACT_DIR="${PGRUST_ARTIFACT_DIR:-}"
PGRUST_PID_FILE="${PGRUST_PID_FILE:-}"
PGRUST_PGSHAREDIR="${PGRUST_PGSHAREDIR:-}"
RUST_MIN_STACK="${RUST_MIN_STACK:-33554432}"
PGRUST_STACK_LIMIT_KB="${PGRUST_STACK_LIMIT_KB:-65520}"

PGRUST_RESTART_BASE_DELAY="${PGRUST_RESTART_BASE_DELAY:-1}"
PGRUST_RESTART_MAX_DELAY="${PGRUST_RESTART_MAX_DELAY:-60}"
PGRUST_MAX_RESTARTS="${PGRUST_MAX_RESTARTS:-5}"
PGRUST_RESTART_WINDOW="${PGRUST_RESTART_WINDOW:-300}"
PGRUST_STABLE_UPTIME="${PGRUST_STABLE_UPTIME:-60}"
PGRUST_STOP_TIMEOUT="${PGRUST_STOP_TIMEOUT:-90}"
PGRUST_CORE_ULIMIT="${PGRUST_CORE_ULIMIT:-}"
PGRUST_EXTRA_ARGS="${PGRUST_EXTRA_ARGS:-}"
PGRUST_SKIP_DATA_CHECK="${PGRUST_SKIP_DATA_CHECK:-0}"
PGRUST_ALLOW_LOW_STACK="${PGRUST_ALLOW_LOW_STACK:-0}"

MODE="run"
config_errors=0

# Runtime state
child_pid=""
sleep_pid=""
stop_timer_pid=""
running_marker=""
last_log_file=""
finished_pid=""
child_rc=0
child_started_epoch=0
child_ended_epoch=0
shutdown_requested=0
shutdown_signal=""
run_number=0
window_start=0
restarts_in_window=0
extra_args=()
cmd=()

usage() {
  cat <<'EOF'
Usage: pgrust-supervisor.sh [options] [-- server-args...]

Supervise the pgrust single-process server: capture stdout/stderr to
timestamped log files, write crash records, restart with bounded exponential
backoff, and forward SIGTERM/SIGINT for graceful shutdown.

Options:
  -h, --help                     Show this help and exit.
      --check                    Validate configuration and binaries, print the
                                 resolved configuration, and exit without
                                 starting the server. (--dry-run is an alias.)
      --bin PATH                 pgrust server binary (default $PGRUST_BIN or
                                 /opt/pgrust/bin/postgres).
      --data-dir DIR             Cluster data directory (default $PGDATA or
                                 /var/lib/pgrust).
      --socket-dir DIR           Unix socket directory (default
                                 $PGRUST_SOCKET_DIR or /run/pgrust; empty
                                 omits unix_socket_directories).
      --log-dir DIR              Directory for timestamped run logs and
                                 supervisor.log (default $PGRUST_LOG_DIR or
                                 /var/log/pgrust).
      --artifact-dir DIR         Directory for crash JSON/JSONL records
                                 (default $PGRUST_ARTIFACT_DIR or
                                 <log-dir>/crash).
      --pid-file FILE            Supervisor PID file (default
                                 $PGRUST_PID_FILE or <log-dir>/supervisor.pid).
      --restart-base-delay SEC   Initial restart delay in seconds (default 1).
      --restart-max-delay SEC    Maximum restart delay in seconds (default 60).
      --max-restarts N           Maximum restarts per restart window
                                 (default 5; 0 = never restart).
      --restart-window SEC       Window for counting restarts (default 300).
      --stable-uptime SEC        Uptime that resets the restart budget
                                 (default 60; 0 disables reset).
      --stop-timeout SEC         Seconds to wait after forwarding SIGTERM/SIGINT
                                 before sending SIGKILL (default 90).
      --                         Pass all following arguments verbatim to the
                                 server (after -D and the required GUCs).

Environment variables (flags override where applicable):
  PGRUST_BIN, PGDATA, PGRUST_SOCKET_DIR, PGRUST_LOG_DIR,
  PGRUST_ARTIFACT_DIR, PGRUST_PID_FILE, PGRUST_PGSHAREDIR,
  RUST_MIN_STACK (default 33554432; must be >= 33554432),
  PGRUST_STACK_LIMIT_KB (default 65520), PGRUST_EXTRA_ARGS (word-split,
  whitespace-separated), PGRUST_RESTART_BASE_DELAY,
  PGRUST_RESTART_MAX_DELAY, PGRUST_MAX_RESTARTS, PGRUST_RESTART_WINDOW,
  PGRUST_STABLE_UPTIME, PGRUST_STOP_TIMEOUT, PGRUST_CORE_ULIMIT (e.g.
  "unlimited" to enable core dumps for the child; default inherits),
  PGRUST_SKIP_DATA_CHECK=1 (skip PGDATA/PG_VERSION validation in --check),
  PGRUST_ALLOW_LOW_STACK=1 (testing only: tolerate stack limits below 65520).

Behavior:
  * The supervisor always starts:
      <bin> -D <data-dir> -c io_method=sync -c max_stack_depth=60000 \
            [-c unix_socket_directories=<socket-dir>] [extra server args]
    with RUST_MIN_STACK=33554432 and stack limit 65520 KiB applied first.
  * Child stdout/stderr are appended to
    <log-dir>/pgrust-<UTC-timestamp>-run<N>.log; <log-dir>/current.log is a
    symlink to the latest run log. Supervisor events go to stderr and
    <log-dir>/supervisor.log.
  * SIGTERM/SIGINT received by the supervisor are forwarded to the child;
    the supervisor waits for the child and exits 0 without restarting. If the
    child does not exit within --stop-timeout, SIGKILL is sent to the child and
    its descendant processes. SIGHUP is forwarded to the child (configuration
    reload) without stopping.
  * The PID file is acquired with an exclusive create. A stale PID file whose
    process is gone is removed with a log warning; a PID file that names a
    live process makes the supervisor refuse to start (exit 2) instead of
    clobbering another instance's PID/log/current.log state.
  * A non-zero exit or signal crash writes
    <artifact-dir>/crash-<UTC-timestamp>-run<N>.json and appends a line to
    <artifact-dir>/crashes.jsonl, including exit code, signal name, uptime,
    last log path, core_pattern/ulimit notes, and restart decision.
  * Crashes restart with delay min(base * 2^(n-1), max), at most --max-restarts
    times within --restart-window seconds. A crash-loop that exhausts the
    budget exits 1. A clean exit 0 exits 0 and is not restarted.

Exit status: 0 clean child exit or graceful shutdown; 1 crash-loop budget
exhausted; 2 configuration/validation error.
EOF
}

utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

config_error() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
  config_errors=$((config_errors + 1))
}

config_warn() {
  printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

log() {
  local line=""
  line="$(utc_now) [pgrust-supervisor] $*"
  printf '%s\n' "$line" >&2
  if [ -n "${PGRUST_LOG_DIR:-}" ] && [ -d "$PGRUST_LOG_DIR" ] && [ -w "$PGRUST_LOG_DIR" ]; then
    printf '%s\n' "$line" >> "$PGRUST_LOG_DIR/supervisor.log" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
if [ -n "$PGRUST_EXTRA_ARGS" ]; then
  # Intentionally word-split: PGRUST_EXTRA_ARGS is a whitespace-separated
  # argument list for simple deployments. Use `--` for args containing spaces.
  # shellcheck disable=SC2086
  for arg in $PGRUST_EXTRA_ARGS; do
    extra_args+=("$arg")
  done
fi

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
    --bin)
      if [ "$#" -lt 2 ]; then config_error "--bin requires a value"; break; fi
      PGRUST_BIN="$2"
      shift 2
      ;;
    --data-dir|-D)
      if [ "$#" -lt 2 ]; then config_error "--data-dir requires a value"; break; fi
      PGDATA="$2"
      shift 2
      ;;
    --socket-dir)
      if [ "$#" -lt 2 ]; then config_error "--socket-dir requires a value"; break; fi
      PGRUST_SOCKET_DIR="$2"
      shift 2
      ;;
    --log-dir)
      if [ "$#" -lt 2 ]; then config_error "--log-dir requires a value"; break; fi
      PGRUST_LOG_DIR="$2"
      shift 2
      ;;
    --artifact-dir)
      if [ "$#" -lt 2 ]; then config_error "--artifact-dir requires a value"; break; fi
      PGRUST_ARTIFACT_DIR="$2"
      shift 2
      ;;
    --pid-file)
      if [ "$#" -lt 2 ]; then config_error "--pid-file requires a value"; break; fi
      PGRUST_PID_FILE="$2"
      shift 2
      ;;
    --restart-base-delay)
      if [ "$#" -lt 2 ]; then config_error "--restart-base-delay requires a value"; break; fi
      PGRUST_RESTART_BASE_DELAY="$2"
      shift 2
      ;;
    --restart-max-delay)
      if [ "$#" -lt 2 ]; then config_error "--restart-max-delay requires a value"; break; fi
      PGRUST_RESTART_MAX_DELAY="$2"
      shift 2
      ;;
    --max-restarts)
      if [ "$#" -lt 2 ]; then config_error "--max-restarts requires a value"; break; fi
      PGRUST_MAX_RESTARTS="$2"
      shift 2
      ;;
    --restart-window)
      if [ "$#" -lt 2 ]; then config_error "--restart-window requires a value"; break; fi
      PGRUST_RESTART_WINDOW="$2"
      shift 2
      ;;
    --stable-uptime)
      if [ "$#" -lt 2 ]; then config_error "--stable-uptime requires a value"; break; fi
      PGRUST_STABLE_UPTIME="$2"
      shift 2
      ;;
    --stop-timeout)
      if [ "$#" -lt 2 ]; then config_error "--stop-timeout requires a value"; break; fi
      PGRUST_STOP_TIMEOUT="$2"
      shift 2
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        extra_args+=("$1")
        shift
      done
      ;;
    -*)
      config_error "unknown option: $1 (use --help)"
      shift
      ;;
    *)
      config_error "unexpected positional argument: $1 (pass server args after --)"
      shift
      ;;
  esac
done

# Derived defaults after parsing so flag/env overrides are honored.
if [ -z "$PGRUST_ARTIFACT_DIR" ]; then
  PGRUST_ARTIFACT_DIR="$PGRUST_LOG_DIR/crash"
fi
if [ -z "$PGRUST_PID_FILE" ]; then
  PGRUST_PID_FILE="$PGRUST_LOG_DIR/supervisor.pid"
fi

# ---------------------------------------------------------------------------
# Configuration validation
# ---------------------------------------------------------------------------
is_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

require_int_min() {
  local name="$1" value="$2" min="$3"
  if ! is_int "$value"; then
    config_error "$name must be a non-negative integer (got '$value')"
    return 0
  fi
  if [ "$value" -lt "$min" ]; then
    config_error "$name must be >= $min (got $value)"
  fi
}

check_writable_path() {
  local path="$1" label="$2" parent=""
  if [ -e "$path" ]; then
    if [ ! -d "$path" ]; then
      config_error "$label exists but is not a directory: $path"
      return 0
    fi
    if [ ! -w "$path" ]; then
      config_error "$label is not writable: $path"
    fi
    return 0
  fi
  parent="$path"
  while [ "$parent" != "/" ] && [ ! -d "$parent" ]; do
    parent="$(dirname "$parent")"
  done
  if [ ! -d "$parent" ]; then
    config_error "$label cannot be created (no existing parent for $path)"
  elif [ ! -w "$parent" ]; then
    config_error "$label cannot be created (parent is not writable: $parent)"
  fi
  return 0
}

validate_config() {
  # Required stack/env values.
  if ! is_int "$RUST_MIN_STACK"; then
    config_error "RUST_MIN_STACK must be an integer >= 33554432 (got '$RUST_MIN_STACK')"
  elif [ "$RUST_MIN_STACK" -lt 33554432 ]; then
    config_error "RUST_MIN_STACK must be >= 33554432 (32 MiB) for pgrust (got $RUST_MIN_STACK)"
  fi

  if ! is_int "$PGRUST_STACK_LIMIT_KB"; then
    config_error "PGRUST_STACK_LIMIT_KB must be an integer (got '$PGRUST_STACK_LIMIT_KB')"
  elif [ "$PGRUST_STACK_LIMIT_KB" -lt 65520 ]; then
    if [ "$PGRUST_ALLOW_LOW_STACK" = "1" ]; then
      config_warn "PGRUST_STACK_LIMIT_KB=$PGRUST_STACK_LIMIT_KB is below the pgrust baseline 65520 (allowed by PGRUST_ALLOW_LOW_STACK=1)"
    else
      config_error "PGRUST_STACK_LIMIT_KB must be >= 65520 (pgrust baseline; set PGRUST_ALLOW_LOW_STACK=1 only for testing)"
    fi
  fi

  require_int_min "PGRUST_RESTART_BASE_DELAY" "$PGRUST_RESTART_BASE_DELAY" 1
  require_int_min "PGRUST_RESTART_MAX_DELAY" "$PGRUST_RESTART_MAX_DELAY" 1
  require_int_min "PGRUST_MAX_RESTARTS" "$PGRUST_MAX_RESTARTS" 0
  require_int_min "PGRUST_RESTART_WINDOW" "$PGRUST_RESTART_WINDOW" 1
  require_int_min "PGRUST_STABLE_UPTIME" "$PGRUST_STABLE_UPTIME" 0
  require_int_min "PGRUST_STOP_TIMEOUT" "$PGRUST_STOP_TIMEOUT" 1

  if is_int "$PGRUST_RESTART_BASE_DELAY" && is_int "$PGRUST_RESTART_MAX_DELAY"; then
    if [ "$PGRUST_RESTART_BASE_DELAY" -gt "$PGRUST_RESTART_MAX_DELAY" ]; then
      config_error "PGRUST_RESTART_BASE_DELAY ($PGRUST_RESTART_BASE_DELAY) must be <= PGRUST_RESTART_MAX_DELAY ($PGRUST_RESTART_MAX_DELAY)"
    fi
  fi

  if [ "$PGRUST_SKIP_DATA_CHECK" != "0" ] && [ "$PGRUST_SKIP_DATA_CHECK" != "1" ]; then
    config_error "PGRUST_SKIP_DATA_CHECK must be 0 or 1 (got '$PGRUST_SKIP_DATA_CHECK')"
  fi
  if [ "$PGRUST_ALLOW_LOW_STACK" != "0" ] && [ "$PGRUST_ALLOW_LOW_STACK" != "1" ]; then
    config_error "PGRUST_ALLOW_LOW_STACK must be 0 or 1 (got '$PGRUST_ALLOW_LOW_STACK')"
  fi

  # Binary.
  if [ -z "$PGRUST_BIN" ]; then
    config_error "binary path is empty (set --bin or PGRUST_BIN)"
  elif [ ! -e "$PGRUST_BIN" ]; then
    config_error "binary not found: $PGRUST_BIN"
  elif [ ! -f "$PGRUST_BIN" ]; then
    config_error "binary is not a regular file: $PGRUST_BIN"
  elif [ ! -x "$PGRUST_BIN" ]; then
    config_error "binary is not executable: $PGRUST_BIN"
  fi

  # Share tree (warning only: PGRUST_PGSHAREDIR may point elsewhere, or a
  # non-pgrust test command may be used with --bin).
  if [ -n "$PGRUST_PGSHAREDIR" ]; then
    if [ ! -d "$PGRUST_PGSHAREDIR" ]; then
      config_warn "PGRUST_PGSHAREDIR does not exist: $PGRUST_PGSHAREDIR"
    fi
  elif [ -n "$PGRUST_BIN" ] && [ -d "$(dirname "$PGRUST_BIN")" ]; then
    if [ ! -d "$(dirname "$PGRUST_BIN")/share" ] && [ ! -d "$(dirname "$(dirname "$PGRUST_BIN")")/share" ]; then
      config_warn "no share/ directory beside $PGRUST_BIN (set PGRUST_PGSHAREDIR if the pgrust share tree is elsewhere)"
    fi
  fi

  # Data directory.
  if [ "$PGRUST_SKIP_DATA_CHECK" = "1" ]; then
    config_warn "data directory validation skipped (PGRUST_SKIP_DATA_CHECK=1)"
  else
    if [ -z "$PGDATA" ]; then
      config_error "data directory is empty (set --data-dir or PGDATA)"
    elif [ ! -d "$PGDATA" ]; then
      config_error "data directory does not exist: $PGDATA (initialize with pgrust initdb)"
    elif [ ! -f "$PGDATA/PG_VERSION" ]; then
      config_error "data directory is not an initialized cluster (missing PG_VERSION): $PGDATA"
    elif [ ! -w "$PGDATA" ]; then
      config_error "data directory is not writable: $PGDATA"
    fi
  fi

  # Log, artifact, socket, pid paths.
  if [ -z "$PGRUST_LOG_DIR" ]; then
    config_error "log directory is empty (set --log-dir or PGRUST_LOG_DIR)"
  else
    check_writable_path "$PGRUST_LOG_DIR" "log_dir"
  fi
  if [ -z "$PGRUST_ARTIFACT_DIR" ]; then
    config_error "artifact directory is empty (set --artifact-dir or PGRUST_ARTIFACT_DIR)"
  else
    check_writable_path "$PGRUST_ARTIFACT_DIR" "artifact_dir"
  fi
  if [ -n "$PGRUST_SOCKET_DIR" ]; then
    check_writable_path "$PGRUST_SOCKET_DIR" "socket_dir"
  else
    config_warn "socket_dir is empty; unix_socket_directories will come from postgresql.conf"
  fi
  if [ -z "$PGRUST_PID_FILE" ]; then
    config_error "pid file path is empty (set --pid-file or PGRUST_PID_FILE)"
  else
    check_writable_path "$(dirname "$PGRUST_PID_FILE")" "pid_file directory"
    if [ -e "$PGRUST_PID_FILE" ] && [ ! -w "$PGRUST_PID_FILE" ]; then
      config_error "pid file is not writable: $PGRUST_PID_FILE"
    fi
  fi

  # Stack limit: current value or ability to raise it in this shell.
  if is_int "$PGRUST_STACK_LIMIT_KB"; then
    local stack_current="" stack_raised="" stack_ok=0
    stack_current="$(ulimit -s 2>/dev/null || echo unknown)"
    case "$stack_current" in
      unlimited) stack_ok=1 ;;
      ''|*[!0-9]*) stack_ok=1 ;;
      *)
        if [ "$stack_current" -ge "$PGRUST_STACK_LIMIT_KB" ]; then
          stack_ok=1
        fi
        ;;
    esac
    if [ "$stack_ok" -eq 0 ]; then
      stack_raised="$( ( ulimit -s "$PGRUST_STACK_LIMIT_KB" 2>/dev/null && ulimit -s ) 2>/dev/null || true )"
      case "$stack_raised" in
        ''|*[!0-9]*) stack_ok=0 ;;
        *)
          if [ "$stack_raised" -ge "$PGRUST_STACK_LIMIT_KB" ]; then
            stack_ok=1
          fi
          ;;
      esac
      if [ "$stack_ok" -eq 0 ]; then
        if [ "$PGRUST_ALLOW_LOW_STACK" = "1" ]; then
          config_warn "cannot raise stack limit to ${PGRUST_STACK_LIMIT_KB} KiB (current: ${stack_current}); allowed by PGRUST_ALLOW_LOW_STACK=1"
        else
          config_error "cannot raise stack limit to ${PGRUST_STACK_LIMIT_KB} KiB (current: ${stack_current}); raise the hard RLIMIT_STACK or use LimitSTACK=65520K under systemd"
        fi
      fi
    fi
  fi

  # Core ulimit option.
  if [ -n "$PGRUST_CORE_ULIMIT" ]; then
    case "$PGRUST_CORE_ULIMIT" in
      unlimited) ;;
      ''|*[!0-9]*) config_error "PGRUST_CORE_ULIMIT must be 'unlimited' or a non-negative integer (got '$PGRUST_CORE_ULIMIT')" ;;
    esac
    if ! ( ulimit -c "$PGRUST_CORE_ULIMIT" 2>/dev/null ); then
      config_warn "current shell cannot set core ulimit to '$PGRUST_CORE_ULIMIT'"
    fi
  fi
}

build_command() {
  cmd=("$PGRUST_BIN" -D "$PGDATA" -c io_method=sync -c max_stack_depth=60000)
  if [ -n "$PGRUST_SOCKET_DIR" ]; then
    cmd+=(-c "unix_socket_directories=$PGRUST_SOCKET_DIR")
  fi
  if [ "${#extra_args[@]}" -gt 0 ]; then
    cmd+=("${extra_args[@]}")
  fi
}

format_command() {
  local out="" a=""
  for a in "${cmd[@]}"; do
    out="$out $(printf '%q' "$a")"
  done
  printf '%s' "${out# }"
}

print_resolved_config() {
  local cmd_display=""
  cmd_display="$(format_command)"
  printf 'pgrust-supervisor resolved configuration:\n'
  printf '  binary=%s\n' "$PGRUST_BIN"
  printf '  data_dir=%s\n' "$PGDATA"
  printf '  socket_dir=%s\n' "$PGRUST_SOCKET_DIR"
  printf '  log_dir=%s\n' "$PGRUST_LOG_DIR"
  printf '  artifact_dir=%s\n' "$PGRUST_ARTIFACT_DIR"
  printf '  pid_file=%s\n' "$PGRUST_PID_FILE"
  printf '  pgrust_pgsharedir=%s\n' "$PGRUST_PGSHAREDIR"
  printf '  rust_min_stack=%s\n' "$RUST_MIN_STACK"
  printf '  stack_limit_kb=%s\n' "$PGRUST_STACK_LIMIT_KB"
  printf '  io_method=sync\n'
  printf '  max_stack_depth=60000\n'
  printf '  restart_base_delay=%s\n' "$PGRUST_RESTART_BASE_DELAY"
  printf '  restart_max_delay=%s\n' "$PGRUST_RESTART_MAX_DELAY"
  printf '  max_restarts=%s\n' "$PGRUST_MAX_RESTARTS"
  printf '  restart_window=%s\n' "$PGRUST_RESTART_WINDOW"
  printf '  stable_uptime=%s\n' "$PGRUST_STABLE_UPTIME"
  printf '  stop_timeout=%s\n' "$PGRUST_STOP_TIMEOUT"
  printf '  core_ulimit=%s\n' "$(ulimit -c 2>/dev/null || echo unknown)"
  printf '  pgrust_core_ulimit_override=%s\n' "$PGRUST_CORE_ULIMIT"
  printf '  command=%s\n' "$cmd_display"
}

build_command
validate_config

if [ "$MODE" = "check" ]; then
  print_resolved_config
  if [ "$config_errors" -gt 0 ]; then
    printf 'check: FAILED (%s error(s))\n' "$config_errors" >&2
    exit 2
  fi
  printf 'check: OK\n'
  exit 0
fi

if [ "$config_errors" -gt 0 ]; then
  printf '%s: %s configuration error(s); run with --check for details\n' "$SCRIPT_NAME" "$config_errors" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Runtime setup
# ---------------------------------------------------------------------------
apply_runtime_limits() {
  # Raise the process stack limit before spawning the child (inherited across
  # fork/exec). This matches `ulimit -s 65520` in the documented startup.
  if ! ulimit -s "$PGRUST_STACK_LIMIT_KB" 2>/dev/null; then
    printf '%s: warning: ulimit -s %s failed (current: %s)\n' "$SCRIPT_NAME" "$PGRUST_STACK_LIMIT_KB" "$(ulimit -s 2>/dev/null || echo unknown)" >&2
  fi
  local current_stack=""
  current_stack="$(ulimit -s 2>/dev/null || echo unknown)"
  case "$current_stack" in
    unlimited|''|*[!0-9]*) ;;
    *)
      if [ "$current_stack" -lt "$PGRUST_STACK_LIMIT_KB" ]; then
        if [ "$PGRUST_ALLOW_LOW_STACK" = "1" ]; then
          printf '%s: warning: stack limit %s KiB below %s KiB (allowed by PGRUST_ALLOW_LOW_STACK=1)\n' "$SCRIPT_NAME" "$current_stack" "$PGRUST_STACK_LIMIT_KB" >&2
        else
          printf '%s: error: stack limit is %s KiB, required >= %s KiB; raise hard RLIMIT_STACK\n' "$SCRIPT_NAME" "$current_stack" "$PGRUST_STACK_LIMIT_KB" >&2
          exit 2
        fi
      fi
      ;;
  esac

  if [ -n "$PGRUST_CORE_ULIMIT" ]; then
    if ! ulimit -c "$PGRUST_CORE_ULIMIT" 2>/dev/null; then
      printf '%s: warning: could not set core ulimit to %s\n' "$SCRIPT_NAME" "$PGRUST_CORE_ULIMIT" >&2
    fi
  fi

  export RUST_MIN_STACK
  export PGDATA
  if [ -n "$PGRUST_PGSHAREDIR" ]; then
    export PGRUST_PGSHAREDIR
  fi
}

ensure_runtime_dirs() {
  local d=""
  for d in "$PGRUST_LOG_DIR" "$PGRUST_ARTIFACT_DIR" "$(dirname "$PGRUST_PID_FILE")"; do
    if [ -n "$d" ] && [ ! -d "$d" ]; then
      if ! mkdir -p "$d" 2>/dev/null; then
        printf '%s: error: cannot create directory: %s\n' "$SCRIPT_NAME" "$d" >&2
        exit 2
      fi
    fi
  done
  if [ -n "$PGRUST_SOCKET_DIR" ] && [ ! -d "$PGRUST_SOCKET_DIR" ]; then
    if ! mkdir -p "$PGRUST_SOCKET_DIR" 2>/dev/null; then
      printf '%s: error: cannot create socket directory: %s\n' "$SCRIPT_NAME" "$PGRUST_SOCKET_DIR" >&2
      exit 2
    fi
  fi
  if [ ! -w "$PGRUST_LOG_DIR" ]; then
    printf '%s: error: log directory is not writable: %s\n' "$SCRIPT_NAME" "$PGRUST_LOG_DIR" >&2
    exit 2
  fi
  if [ ! -w "$PGRUST_ARTIFACT_DIR" ]; then
    printf '%s: error: artifact directory is not writable: %s\n' "$SCRIPT_NAME" "$PGRUST_ARTIFACT_DIR" >&2
    exit 2
  fi
}

cleanup() {
  if [ -n "${running_marker:-}" ]; then
    rm -f "$running_marker" 2>/dev/null || true
  fi
  if [ -n "${stop_timer_pid:-}" ]; then
    kill "$stop_timer_pid" 2>/dev/null || true
    wait "$stop_timer_pid" 2>/dev/null || true
    stop_timer_pid=""
  fi
  if [ -n "${PGRUST_PID_FILE:-}" ] && [ -f "$PGRUST_PID_FILE" ]; then
    if [ "$(cat "$PGRUST_PID_FILE" 2>/dev/null || true)" = "$$" ]; then
      rm -f "$PGRUST_PID_FILE" 2>/dev/null || true
    fi
  fi
}

# Refuse to clobber a live supervisor's PID file, recover a stale one left by
# an unclean exit, and publish our PID atomically (hard link fails if another
# supervisor raced us to create the file).
acquire_pid_file() {
  local pid_file="$PGRUST_PID_FILE"
  local existing="" tmp_pid_file=""

  if [ -e "$pid_file" ]; then
    if [ ! -f "$pid_file" ]; then
      printf '%s: error: PID file exists but is not a regular file: %s\n' "$SCRIPT_NAME" "$pid_file" >&2
      exit 2
    fi
    existing="$(cat "$pid_file" 2>/dev/null || true)"
    existing="$(printf '%s' "$existing" | tr -d '[:space:]')"
    case "$existing" in
      ''|*[!0-9]*)
        printf '%s: error: PID file contains an invalid PID (%s): %s; confirm no supervisor is running and remove it\n' \
          "$SCRIPT_NAME" "${existing:-empty}" "$pid_file" >&2
        exit 2
        ;;
    esac
    if [ "$existing" != "$$" ] && kill -0 "$existing" 2>/dev/null; then
      printf '%s: error: another supervisor appears to be running (pid %s from %s); refusing duplicate instance\n' \
        "$SCRIPT_NAME" "$existing" "$pid_file" >&2
      exit 2
    fi
    log "removing stale PID file $pid_file (pid ${existing:-unknown} is not running)"
    if ! rm -f "$pid_file" 2>/dev/null; then
      printf '%s: error: cannot remove stale PID file: %s\n' "$SCRIPT_NAME" "$pid_file" >&2
      exit 2
    fi
  fi

  tmp_pid_file="${pid_file}.tmp.$$"
  if ! ( umask 077; printf '%s\n' "$$" > "$tmp_pid_file" ) 2>/dev/null; then
    printf '%s: error: cannot write temporary PID file: %s\n' "$SCRIPT_NAME" "$tmp_pid_file" >&2
    exit 2
  fi
  if ! ln "$tmp_pid_file" "$pid_file" 2>/dev/null; then
    rm -f "$tmp_pid_file" 2>/dev/null || true
    printf '%s: error: another supervisor created %s concurrently; refusing duplicate instance\n' "$SCRIPT_NAME" "$pid_file" >&2
    exit 2
  fi
  rm -f "$tmp_pid_file" 2>/dev/null || true
}

# List all descendant PIDs of a process (best effort via ps; used so the
# stop-timeout SIGKILL also terminates forked server generations/backends
# instead of orphaning them).
list_descendants() {
  local root="$1" ps_out="" frontier="" next="" p="" ppid="" all=""
  if ! command -v ps >/dev/null 2>&1; then
    return 0
  fi
  ps_out="$(ps -A -o pid= -o ppid= 2>/dev/null || ps -ax -o pid= -o ppid= 2>/dev/null || true)"
  if [ -z "$ps_out" ]; then
    return 0
  fi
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

start_stop_timer() {
  if [ -n "${stop_timer_pid:-}" ]; then
    return 0
  fi
  local timeout="$PGRUST_STOP_TIMEOUT"
  local marker="${running_marker:-}"
  local pid="${child_pid:-}"
  local log_path="$PGRUST_LOG_DIR/supervisor.log"
  local timer_sleep_pid=""
  (
    timer_sleep_pid=""
    # shellcheck disable=SC2154
    trap 'kill "$timer_sleep_pid" 2>/dev/null || true; for jp in $(jobs -p 2>/dev/null || true); do kill "$jp" 2>/dev/null || true; done; exit 0' TERM INT HUP
    sleep "$timeout" &
    timer_sleep_pid=$!
    wait "$timer_sleep_pid" 2>/dev/null || true
    timer_sleep_pid=""
    if [ -n "$marker" ] && [ -f "$marker" ] && [ -n "$pid" ]; then
      local descendants="" d="" desc_display=""
      descendants="$(list_descendants "$pid")"
      kill -KILL "$pid" 2>/dev/null || true
      for d in $descendants; do
        kill -KILL "$d" 2>/dev/null || true
        desc_display="${desc_display:+$desc_display,}$d"
      done
      local msg=""
      msg="$(date -u +%Y-%m-%dT%H:%M:%SZ) [pgrust-supervisor] stop timeout (${timeout}s) elapsed; sent SIGKILL to child pid ${pid}"
      if [ -n "$desc_display" ]; then
        msg="${msg} and descendant(s) ${desc_display}"
      fi
      printf '%s\n' "$msg" >> "$log_path" 2>/dev/null || true
      printf '%s\n' "$msg" >&2
    fi
  ) &
  stop_timer_pid=$!
}

cancel_stop_timer() {
  if [ -n "${stop_timer_pid:-}" ]; then
    kill "$stop_timer_pid" 2>/dev/null || true
    wait "$stop_timer_pid" 2>/dev/null || true
    stop_timer_pid=""
  fi
}

handle_signal() {
  local sig="$1"
  if [ "$shutdown_requested" -eq 0 ]; then
    shutdown_requested=1
    shutdown_signal="$sig"
    log "received SIG$sig; beginning graceful shutdown"
  else
    log "received SIG$sig again; child pid ${child_pid:-none}"
  fi
  if [ -n "${sleep_pid:-}" ] && kill -0 "$sleep_pid" 2>/dev/null; then
    kill "$sleep_pid" 2>/dev/null || true
  fi
  if [ -n "${child_pid:-}" ] && kill -0 "$child_pid" 2>/dev/null; then
    if kill "-$sig" "$child_pid" 2>/dev/null; then
      log "forwarded SIG$sig to child pid $child_pid"
    else
      log "could not forward SIG$sig to child pid $child_pid (already exiting?)"
    fi
    start_stop_timer
  fi
  return 0
}

handle_hup() {
  if [ -n "${child_pid:-}" ] && kill -0 "$child_pid" 2>/dev/null; then
    if kill -HUP "$child_pid" 2>/dev/null; then
      log "forwarded SIGHUP to child pid $child_pid"
    fi
  fi
  return 0
}

interruptible_sleep() {
  local remaining="$1"
  while [ "$remaining" -gt 0 ]; do
    if [ "$shutdown_requested" -eq 1 ]; then
      return 0
    fi
    sleep 1 &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
    remaining=$((remaining - 1))
  done
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

collect_core_info() {
  core_ulimit="$(ulimit -c 2>/dev/null || echo unknown)"
  core_pattern=""
  core_pattern_type="unknown"
  core_note=""
  if [ -r /proc/sys/kernel/core_pattern ]; then
    core_pattern="$(tr -d '\n' < /proc/sys/kernel/core_pattern 2>/dev/null || true)"
    case "$core_pattern" in
      \|*)
        core_pattern_type="pipe"
        core_note="kernel core_pattern is a pipe; cores are handled by the configured helper (e.g. systemd-coredump; check coredumpctl)."
        ;;
      '')
        core_pattern_type="unknown"
        core_note="kernel core_pattern is empty; file core dumps are disabled."
        ;;
      *)
        core_pattern_type="file"
        core_note="kernel writes file cores using core_pattern '${core_pattern}' (relative paths resolve to the crashed process cwd); check ulimit -c and free space."
        ;;
    esac
  else
    if command -v sysctl >/dev/null 2>&1; then
      core_pattern="$(sysctl -n kern.corefile 2>/dev/null || true)"
    fi
    if [ -n "$core_pattern" ]; then
      core_pattern_type="file"
      core_note="non-Linux core pattern/kern.corefile is '${core_pattern}'; check ulimit -c and free space in that directory."
    else
      core_pattern_type="unknown"
      core_note="core_pattern unavailable (non-Linux or restricted /proc); check host core-dump configuration and ulimit -c."
    fi
  fi

  core_candidates=""
  local candidate=""
  for candidate in "$PGDATA/core" "$PGDATA/core.$finished_pid" "./core" "./core.$finished_pid"; do
    if [ -f "$candidate" ]; then
      if [ -z "$core_candidates" ]; then
        core_candidates="$candidate"
      else
        core_candidates="$core_candidates,$candidate"
      fi
    fi
  done
}

write_crash_record() {
  # Globals populated by handle_crash.
  local crash_ts_iso="$1"
  local crash_ts_epoch="$2"
  local hostname_val="$3"
  local sig_num="$4"
  local sig_name="$5"
  local uptime="$6"
  local will_restart="$7"
  local restart_delay="$8"
  local reason="$9"

  local crash_stamp=""
  crash_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local crash_file="$PGRUST_ARTIFACT_DIR/crash-${crash_stamp}-run${run_number}.json"
  local jsonl_file="$PGRUST_ARTIFACT_DIR/crashes.jsonl"
  local will_restart_json="false"
  if [ "$will_restart" -eq 1 ]; then
    will_restart_json="true"
  fi

  {
    printf '{\n'
    printf '  "timestamp_utc": "%s",\n' "$(json_escape "$crash_ts_iso")"
    printf '  "timestamp_epoch": %s,\n' "$crash_ts_epoch"
    printf '  "hostname": "%s",\n' "$(json_escape "$hostname_val")"
    printf '  "supervisor_pid": %s,\n' "$$"
    printf '  "child_pid": %s,\n' "$finished_pid"
    printf '  "run_number": %s,\n' "$run_number"
    printf '  "binary": "%s",\n' "$(json_escape "$PGRUST_BIN")"
    printf '  "data_dir": "%s",\n' "$(json_escape "$PGDATA")"
    printf '  "command": "%s",\n' "$(json_escape "$(format_command)")"
    printf '  "exit_code": %s,\n' "$child_rc"
    printf '  "signal_number": %s,\n' "$sig_num"
    printf '  "signal_name": "%s",\n' "$(json_escape "$sig_name")"
    printf '  "uptime_seconds": %s,\n' "$uptime"
    printf '  "last_log_path": "%s",\n' "$(json_escape "$last_log_file")"
    printf '  "supervisor_log_path": "%s",\n' "$(json_escape "$PGRUST_LOG_DIR/supervisor.log")"
    printf '  "core_ulimit": "%s",\n' "$(json_escape "$core_ulimit")"
    printf '  "core_pattern": "%s",\n' "$(json_escape "$core_pattern")"
    printf '  "core_pattern_type": "%s",\n' "$(json_escape "$core_pattern_type")"
    printf '  "core_note": "%s",\n' "$(json_escape "$core_note")"
    printf '  "core_candidates": "%s",\n' "$(json_escape "$core_candidates")"
    printf '  "will_restart": %s,\n' "$will_restart_json"
    printf '  "restart_delay_seconds": %s,\n' "$restart_delay"
    printf '  "restarts_in_window": %s,\n' "$restarts_in_window"
    printf '  "max_restarts": %s,\n' "$PGRUST_MAX_RESTARTS"
    printf '  "restart_window_seconds": %s,\n' "$PGRUST_RESTART_WINDOW"
    printf '  "restart_reason": "%s"\n' "$(json_escape "$reason")"
    printf '}\n'
  } > "$crash_file"

  printf '{"timestamp_utc":"%s","timestamp_epoch":%s,"hostname":"%s","supervisor_pid":%s,"child_pid":%s,"run_number":%s,"exit_code":%s,"signal_number":%s,"signal_name":"%s","uptime_seconds":%s,"last_log_path":"%s","core_pattern_type":"%s","core_candidates":"%s","will_restart":%s,"restart_delay_seconds":%s,"restarts_in_window":%s,"max_restarts":%s,"restart_window_seconds":%s,"restart_reason":"%s"}\n' \
    "$(json_escape "$crash_ts_iso")" "$crash_ts_epoch" "$(json_escape "$hostname_val")" "$$" "$finished_pid" "$run_number" "$child_rc" "$sig_num" "$(json_escape "$sig_name")" "$uptime" "$(json_escape "$last_log_file")" "$(json_escape "$core_pattern_type")" "$(json_escape "$core_candidates")" "$will_restart_json" "$restart_delay" "$restarts_in_window" "$PGRUST_MAX_RESTARTS" "$PGRUST_RESTART_WINDOW" "$(json_escape "$reason")" >> "$jsonl_file"

  printf '%s' "$crash_file"
}

handle_crash() {
  local uptime=$((child_ended_epoch - child_started_epoch))
  if [ "$uptime" -lt 0 ]; then
    uptime=0
  fi

  local sig_num=0
  local sig_name="none"
  if [ "$child_rc" -gt 128 ] && [ "$child_rc" -lt 256 ]; then
    sig_num=$((child_rc - 128))
    local sig_raw=""
    sig_raw="$(kill -l "$sig_num" 2>/dev/null || true)"
    case "$sig_raw" in
      '') sig_name="SIG${sig_num}" ;;
      SIG*) sig_name="$sig_raw" ;;
      *[!A-Za-z0-9]*) sig_name="SIG${sig_num}" ;;
      *) sig_name="SIG${sig_raw}" ;;
    esac
  fi

  local now_epoch=""
  now_epoch="$(date +%s)"
  if [ "$PGRUST_STABLE_UPTIME" -gt 0 ] && [ "$uptime" -ge "$PGRUST_STABLE_UPTIME" ]; then
    window_start="$now_epoch"
    restarts_in_window=0
    log "child ran ${uptime}s (>= stable uptime ${PGRUST_STABLE_UPTIME}s); reset restart budget"
  fi
  if [ "$window_start" -eq 0 ] || [ $((now_epoch - window_start)) -ge "$PGRUST_RESTART_WINDOW" ]; then
    window_start="$now_epoch"
    restarts_in_window=0
  fi

  local will_restart=0
  local restart_delay=0
  local reason="max_restarts_exceeded"
  if [ "$restarts_in_window" -ge "$PGRUST_MAX_RESTARTS" ]; then
    will_restart=0
    restart_delay=0
    reason="max_restarts_exceeded"
  else
    will_restart=1
    restarts_in_window=$((restarts_in_window + 1))
    reason="crash_restart"
    restart_delay="$PGRUST_RESTART_BASE_DELAY"
    local exponent=$((restarts_in_window - 1))
    local i=0
    while [ "$i" -lt "$exponent" ]; do
      if [ "$restart_delay" -ge "$PGRUST_RESTART_MAX_DELAY" ]; then
        restart_delay="$PGRUST_RESTART_MAX_DELAY"
        break
      fi
      restart_delay=$((restart_delay * 2))
      i=$((i + 1))
    done
    if [ "$restart_delay" -gt "$PGRUST_RESTART_MAX_DELAY" ]; then
      restart_delay="$PGRUST_RESTART_MAX_DELAY"
    fi
  fi

  local crash_ts_iso=""
  local crash_ts_epoch=""
  local hostname_val=""
  crash_ts_iso="$(utc_now)"
  crash_ts_epoch="$(date +%s)"
  hostname_val="$(hostname 2>/dev/null || uname -n 2>/dev/null || echo unknown)"
  collect_core_info

  local crash_file=""
  crash_file="$(write_crash_record "$crash_ts_iso" "$crash_ts_epoch" "$hostname_val" "$sig_num" "$sig_name" "$uptime" "$will_restart" "$restart_delay" "$reason")"

  local will_restart_json="false"
  if [ "$will_restart" -eq 1 ]; then
    will_restart_json="true"
  fi
  log "crash: child pid $finished_pid run #$run_number exit_code=$child_rc signal=$sig_name uptime=${uptime}s will_restart=$will_restart_json reason=$reason artifact=$crash_file"

  if [ "$will_restart" -eq 0 ]; then
    log "not restarting: restart budget exhausted (${PGRUST_MAX_RESTARTS} restarts per ${PGRUST_RESTART_WINDOW}s window); exiting 1"
    exit 1
  fi

  log "restarting in ${restart_delay}s (restart ${restarts_in_window}/${PGRUST_MAX_RESTARTS} within ${PGRUST_RESTART_WINDOW}s window)"
  interruptible_sleep "$restart_delay"
  if [ "$shutdown_requested" -eq 1 ]; then
    log "shutdown requested during restart backoff; exiting cleanly"
    exit 0
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
apply_runtime_limits
ensure_runtime_dirs

trap cleanup EXIT
trap 'handle_signal TERM' TERM
trap 'handle_signal INT' INT
trap 'handle_hup' HUP

acquire_pid_file
log "starting pgrust-supervisor pid=$$ binary=$PGRUST_BIN data_dir=$PGDATA log_dir=$PGRUST_LOG_DIR artifact_dir=$PGRUST_ARTIFACT_DIR"
log "restart policy: base=${PGRUST_RESTART_BASE_DELAY}s max=${PGRUST_RESTART_MAX_DELAY}s max_restarts=${PGRUST_MAX_RESTARTS} window=${PGRUST_RESTART_WINDOW}s stable_uptime=${PGRUST_STABLE_UPTIME}s stop_timeout=${PGRUST_STOP_TIMEOUT}s"
log "runtime settings: RUST_MIN_STACK=$RUST_MIN_STACK stack_limit=${PGRUST_STACK_LIMIT_KB}KiB io_method=sync max_stack_depth=60000"
log "resolved command: $(format_command)"

while :; do
  if [ "$shutdown_requested" -eq 1 ]; then
    log "shutdown requested before child start; exiting cleanly"
    exit 0
  fi

  run_number=$((run_number + 1))
  last_log_file="$PGRUST_LOG_DIR/pgrust-$(date -u +%Y%m%dT%H%M%SZ)-run${run_number}.log"
  running_marker="$PGRUST_LOG_DIR/.pgrust-run-${run_number}.alive"
  rm -f "$running_marker" 2>/dev/null || true
  : > "$last_log_file"
  ln -sfn "$(basename "$last_log_file")" "$PGRUST_LOG_DIR/current.log" 2>/dev/null || true
  printf '# [%s] pgrust-supervisor run #%s starting: %s\n' "$(utc_now)" "$run_number" "$(format_command)" > "$last_log_file"
  touch "$running_marker"
  child_started_epoch="$(date +%s)"

  "${cmd[@]}" >> "$last_log_file" 2>&1 &
  child_pid=$!
  log "started child run #$run_number pid=$child_pid log=$last_log_file"

  child_rc=0
  while :; do
    if wait "$child_pid"; then
      child_rc=0
    else
      child_rc=$?
    fi
    if kill -0 "$child_pid" 2>/dev/null; then
      # wait was interrupted by a trapped signal while the child is still
      # running (or still a zombie awaiting reap); keep waiting.
      continue
    fi
    break
  done

  child_ended_epoch="$(date +%s)"
  finished_pid="$child_pid"
  rm -f "$running_marker" 2>/dev/null || true
  cancel_stop_timer
  child_pid=""
  log "child run #$run_number pid=$finished_pid exited status=$child_rc after $((child_ended_epoch - child_started_epoch))s"

  if [ "$shutdown_requested" -eq 1 ]; then
    log "graceful shutdown complete (signal SIG${shutdown_signal:-?}, child status $child_rc); not restarting"
    exit 0
  fi

  if [ "$child_rc" -eq 0 ]; then
    log "child exited cleanly with status 0; not restarting"
    exit 0
  fi

  handle_crash
done
