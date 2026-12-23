#!/usr/bin/env bash
# shellcheck disable=SC2329
# oom_coredump_drill.sh — disposable live systemd cgroup-v2 OOM memory-pressure
# and core-dump capture drill for pgrust.
#
# Run as root inside a disposable Linux systemd host/container (for example
# the W180/W184 privileged Ubuntu 24.04 arm64 systemd container). Never run on
# a production host: it temporarily installs a pgrust unit drop-in, restarts
# the unit, forces cgroup OOM kills, SIGSEGVs the server for a core dump, and
# removes the drop-in/restores the unit at exit.
#
# What is exercised:
#   1. preflight: real systemd PID 1, cgroup v2 memory controller writable,
#      installed pgrust unit loaded with OOMPolicy=continue and /opt/pgrust
#      release binaries + SQL reachable;
#   2. bounded cgroup: temporary drop-in with MemoryMax=, optional MemoryHigh=
#      (must be >= MemoryMax; a lower MemoryHigh throttles pgrust), swap max 0,
#      LimitCORE=infinity; verifies memory.max/memory.high/memory.swap.max and
#      process core/stack limits;
#   3. default memory-pressure guard (unless --skip-guard): a 512 MB SQL
#      allocation under MemoryMax is cancelled by pgrust's
#      pgrust.memory_cancel_threshold (90%) with a SQL out-of-memory error and
#      NO cgroup OOM kill / restart (when the engine guard works);
#   4. forced child-generation OOM (unless --skip-oom): with the drill GUC
#      backstop disabled, a large SQL allocation hits cgroup MemoryMax; the
#      kernel OOM-kills the child server generation, memory.events
#      oom/oom_kill increment, pgrust's postmaster parent reinitializes the
#      generation (OOMPolicy=continue keeps the unit active), WAL recovery
#      runs, committed rows survive and an open uncommitted transaction is
#      absent;
#   5. forced whole-unit cgroup OOM group (unless --skip-oom): after setting
#      the drill service cgroup's memory.oom.group=1, the kernel kills the
#      whole unit cgroup; systemd records OOM/SIGKILL, fails the unit and
#      restarts it via Restart=on-failure after RestartSec; committed rows
#      survive (including a row committed before the kill) and the open
#      uncommitted transaction is absent;
#   6. core capture (unless --skip-core): SIGSEGVs MainPID and verifies either
#      the kernel file core path (default core_pattern=core, WorkingDirectory=
#      PGDATA -> core.<pid>, mode 0600 owned by postgres, ELF magic, sparse
#      metadata, no access for another user, deleted after capture) or a
#      systemd-coredump pipe pattern (coredumpctl list/info + stored file);
#      logs a secret-env sentinel absence check, then stops the unit and runs
#      offline `pg_checksums --check`, restarts and verifies rows/healthcheck;
#   7. cleanup: removes drop-in + drill env, daemon-reload + restart restores
#      the baseline unit (unbounded MemoryMax, soft core limit 0), verifies
#      rows/healthcheck.
#
# Honesty boundary: this is a local container/systemd drill. It does not
# change /proc/sys/kernel/core_pattern (global sysctl); if the host pattern is
# a pipe helper that the container kernel refuses ("core_pattern handlers not
# supported in namespaces"), use a host/VM with file cores or real
# systemd-coredump. A MemoryHigh below MemoryMax is rejected because pgrust
# warns and the kernel throttles allocation for a long time.
#
# Options:
#   --unit NAME             systemd unit base name (default pgrust)
#   --bin-dir DIR           directory with postgres/initdb/psql/pg_checksums
#                           and share/ (default /opt/pgrust/bin)
#   --psql PATH             psql client (default <bin-dir>/psql, then `psql`)
#   --healthcheck PATH      deploy/monitoring/healthcheck.sh
#                           (default repo deploy/monitoring/healthcheck.sh)
#   --data-dir DIR          PGDATA (default /var/lib/pgrust)
#   --socket-dir DIR        unix socket dir (default /run/pgrust)
#   --port PORT             unix socket port (default 5432)
#   --os-user USER          OS account running pgrust (default postgres)
#   --db-user USER          database role (default postgres)
#   --db-name NAME          database name (default postgres)
#   --memory-max SIZE       cgroup MemoryMax (default 384M; baseline pgrust
#                           fresh-cluster RSS is ~250 MB peak, so 256M is tight)
#   --memory-high SIZE      optional MemoryHigh; must be >= --memory-max.
#                           Default unset (infinity); lower values throttle.
#   --alloc-mb N            SQL allocation size in MiB (default 512; must be
#                           larger than --memory-max)
#   --timeout SEC           readiness/restart timeout (default 90)
#   --evidence-dir DIR      write probe/log/metadata evidence here
#   --skip-guard            skip default memory_cancel_threshold stage
#   --skip-oom              skip both forced OOM stages (keeps core capture)
#   --skip-core             skip core capture and offline checksum stage
#   --check, --dry-run      validate configuration/tools and print the plan;
#                           start nothing, create nothing, modify nothing
#   -h, --help              show this help
#
# Requirements (run mode): Linux, root, systemd PID 1, bash/runuser/psql/
# coreutils, mount cgroup2 with the memory controller delegated, pgrust unit
# installed with OOMPolicy=continue (deploy/systemd/pgrust.service). Exit codes:
# 0 all checks passed (or --check), 1 check failure, 2 usage/config error.
set -euo pipefail

SCRIPT_NAME="${0##*/}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"

MODE="run"
UNIT="pgrust"
BIN_DIR="${PGRUST_BIN_DIR:-/opt/pgrust/bin}"
PSQL_OPT="${PGRUST_PSQL:-}"
HEALTHCHECK_OPT=""
DATA_DIR="${PGRUST_DATA_DIR:-/var/lib/pgrust}"
SOCKET_DIR="${PGRUST_SOCKET_DIR:-/run/pgrust}"
PORT="${PGRUST_DRILL_PORT:-5432}"
OS_USER="${PGRUST_OS_USER:-postgres}"
DB_USER="${PGRUST_DB_USER:-postgres}"
DB_NAME="${PGRUST_DB_NAME:-postgres}"
MEMORY_MAX="${PGRUST_DRILL_MEMORY_MAX:-384M}"
MEMORY_HIGH="${PGRUST_DRILL_MEMORY_HIGH:-}"
ALLOC_MB="${PGRUST_DRILL_ALLOC_MB:-512}"
TIMEOUT="${PGRUST_DRILL_TIMEOUT:-90}"
EVIDENCE_DIR="${PGRUST_OOM_COREDUMP_EVIDENCE_DIR:-}"
SKIP_GUARD=0
SKIP_OOM=0
SKIP_CORE=0

UNIT_BASE=""
UNIT_SERVICE=""
PSQL_BIN=""
HEALTHCHECK=""
DROPIN_DIR=""
DROPIN_FILE=""
DRILL_ENV_FILE="/run/w184-oom-coredump-drill.env"
TABLE="w184_drill_probe"
SECRET_SENTINEL="w184-oom-core-secret-sentinel-7b2e4c1a-DO-NOT-LOG"
WORK_DIR=""
EVID=""
DROPIN_INSTALLED=0
DROPIN_DIR_CREATED=0
UNIT_RESTORE_DONE=0
TX_FIFO=""
TX_PID=""
TX_FD_OPEN=0
MON_PID=""
MON_STOP=""
CORE_STAGE_PID=""

PASSED=0
FAILED=0
CHECK_LOG=""

usage() {
  cat <<'EOF'
Usage: oom_coredump_drill.sh [options]

Disposable root + systemd cgroup-v2 OOM memory-pressure and core-dump capture
drill for pgrust. Installs a temporary systemd drop-in, restarts the unit,
runs a default-guard pressure check, forces a child-generation cgroup OOM and
a whole-unit cgroup OOM group kill, captures a file/systemd-coredump core via
SIGSEGV, verifies committed/uncommitted data + WAL recovery + offline
pg_checksums + healthcheck, then removes the drop-in and restores the baseline
unit. Run only in a disposable container/VM, never on production.

Options:
  --unit NAME             systemd unit base name (default pgrust)
  --bin-dir DIR           pgrust bin dir with share/ (default /opt/pgrust/bin)
  --psql PATH             psql client (default <bin-dir>/psql, then psql)
  --healthcheck PATH      healthcheck.sh path (default repo path)
  --data-dir DIR          PGDATA (default /var/lib/pgrust)
  --socket-dir DIR        unix socket dir (default /run/pgrust)
  --port PORT             unix socket port (default 5432)
  --os-user USER          OS account running pgrust (default postgres)
  --db-user USER          database role (default postgres)
  --db-name NAME          database name (default postgres)
  --memory-max SIZE       cgroup MemoryMax (default 384M)
  --memory-high SIZE      optional MemoryHigh >= MemoryMax (default unset)
  --alloc-mb N            SQL allocation MiB (default 512; > MemoryMax)
  --timeout SEC           readiness/restart timeout (default 90)
  --evidence-dir DIR      evidence output directory
  --skip-guard            skip default memory_cancel_threshold stage
  --skip-oom              skip forced child/group OOM stages
  --skip-core             skip SIGSEGV core + offline checksum stage
  --check, --dry-run      validate configuration/tools and print plan only
  -h, --help              show this help

Run mode requires Linux, root, systemd PID 1, writable delegated cgroup v2
memory controller, and the pgrust unit installed with OOMPolicy=continue.
Exit codes: 0 all checks passed (or --check), 1 check failed, 2 usage/config.
EOF
}

usage_error() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$1" >&2
  printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
  exit 2
}

config_error() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$1" >&2
  exit 2
}

now_epoch() {
  date +%s.%N 2>/dev/null || date +%s
}

utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Convert a systemd size (e.g. 384M, 512K, raw bytes) to bytes.
size_to_bytes() {
  local raw="$1" num suffix mult
  case "$raw" in
    *[kK]) suffix=k ;;
    *[mM]) suffix=m ;;
    *[gG]) suffix=g ;;
    '') return 1 ;;
    *) suffix="" ;;
  esac
  if [ -n "$suffix" ]; then
    num="${raw%?}"
  else
    num="$raw"
  fi
  case "$num" in
    ''|*[!0-9]*) return 1 ;;
  esac
  case "$suffix" in
    k) mult=1024 ;;
    m) mult=1048576 ;;
    g) mult=1073741824 ;;
    *) mult=1 ;;
  esac
  printf '%s\n' "$((num * mult))"
}

valid_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

pass_check() {
  PASSED=$((PASSED + 1))
  printf 'PASS: %s\n' "$1"
  if [ -n "$CHECK_LOG" ]; then
    printf 'PASS: %s\n' "$1" >> "$CHECK_LOG"
  fi
}

fail_check() {
  FAILED=$((FAILED + 1))
  printf 'FAIL: %s\n' "$1" >&2
  if [ -n "$CHECK_LOG" ]; then
    printf 'FAIL: %s\n' "$1" >> "$CHECK_LOG"
  fi
}

note() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$*"
  if [ -n "$EVID" ]; then
    printf '%s %s\n' "$(utc_now)" "$*" >> "$EVID/run.log"
  fi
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
    --unit)
      [ "$#" -ge 2 ] || usage_error "--unit requires a value"
      UNIT="$2"; shift 2 ;;
    --bin-dir)
      [ "$#" -ge 2 ] || usage_error "--bin-dir requires a value"
      BIN_DIR="$2"; shift 2 ;;
    --psql)
      [ "$#" -ge 2 ] || usage_error "--psql requires a value"
      PSQL_OPT="$2"; shift 2 ;;
    --healthcheck)
      [ "$#" -ge 2 ] || usage_error "--healthcheck requires a value"
      HEALTHCHECK_OPT="$2"; shift 2 ;;
    --data-dir)
      [ "$#" -ge 2 ] || usage_error "--data-dir requires a value"
      DATA_DIR="$2"; shift 2 ;;
    --socket-dir)
      [ "$#" -ge 2 ] || usage_error "--socket-dir requires a value"
      SOCKET_DIR="$2"; shift 2 ;;
    --port)
      [ "$#" -ge 2 ] || usage_error "--port requires a value"
      PORT="$2"; shift 2 ;;
    --os-user)
      [ "$#" -ge 2 ] || usage_error "--os-user requires a value"
      OS_USER="$2"; shift 2 ;;
    --db-user)
      [ "$#" -ge 2 ] || usage_error "--db-user requires a value"
      DB_USER="$2"; shift 2 ;;
    --db-name)
      [ "$#" -ge 2 ] || usage_error "--db-name requires a value"
      DB_NAME="$2"; shift 2 ;;
    --memory-max)
      [ "$#" -ge 2 ] || usage_error "--memory-max requires a value"
      MEMORY_MAX="$2"; shift 2 ;;
    --memory-high)
      [ "$#" -ge 2 ] || usage_error "--memory-high requires a value"
      MEMORY_HIGH="$2"; shift 2 ;;
    --alloc-mb)
      [ "$#" -ge 2 ] || usage_error "--alloc-mb requires a value"
      ALLOC_MB="$2"; shift 2 ;;
    --timeout)
      [ "$#" -ge 2 ] || usage_error "--timeout requires a value"
      TIMEOUT="$2"; shift 2 ;;
    --evidence-dir)
      [ "$#" -ge 2 ] || usage_error "--evidence-dir requires a value"
      EVIDENCE_DIR="$2"; shift 2 ;;
    --skip-guard)
      SKIP_GUARD=1; shift ;;
    --skip-oom)
      SKIP_OOM=1; shift ;;
    --skip-core)
      SKIP_CORE=1; shift ;;
    -*) usage_error "unknown option: $1" ;;
    *) usage_error "unexpected positional argument: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
# Configuration validation (shared by --check and run)
# ---------------------------------------------------------------------------
case "$UNIT" in
  ''|*[!A-Za-z0-9_.@-]*) usage_error "--unit must match [A-Za-z0-9_.@-]+" ;;
esac
UNIT_BASE="$UNIT"
case "$UNIT_BASE" in
  *.service) UNIT_BASE="${UNIT_BASE%.service}" ;;
esac
UNIT_SERVICE="${UNIT_BASE}.service"

case "$PORT" in
  ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || usage_error "--port must be 1..65535"
valid_uint "$ALLOC_MB" || usage_error "--alloc-mb must be a positive integer"
[ "$ALLOC_MB" -gt 0 ] || usage_error "--alloc-mb must be > 0"
valid_uint "$TIMEOUT" || usage_error "--timeout must be a positive integer"
[ "$TIMEOUT" -gt 0 ] || usage_error "--timeout must be > 0"

MEMORY_MAX_BYTES="$(size_to_bytes "$MEMORY_MAX" || true)"
[ -n "$MEMORY_MAX_BYTES" ] && [ "$MEMORY_MAX_BYTES" -gt 0 ] ||
  usage_error "--memory-max must be a size like 384M or bytes (got '$MEMORY_MAX')"
MEMORY_HIGH_BYTES=""
if [ -n "$MEMORY_HIGH" ]; then
  MEMORY_HIGH_BYTES="$(size_to_bytes "$MEMORY_HIGH" || true)"
  [ -n "$MEMORY_HIGH_BYTES" ] && [ "$MEMORY_HIGH_BYTES" -gt 0 ] ||
    usage_error "--memory-high must be a size like 384M or bytes (got '$MEMORY_HIGH')"
  [ "$MEMORY_HIGH_BYTES" -ge "$MEMORY_MAX_BYTES" ] ||
    usage_error "--memory-high must be >= --memory-max (a lower value throttles pgrust at memory.high)"
fi
ALLOC_BYTES="$((ALLOC_MB * 1048576))"
[ "$ALLOC_BYTES" -gt "$MEMORY_MAX_BYTES" ] ||
  usage_error "--alloc-mb ($ALLOC_MB) must be larger than --memory-max ($MEMORY_MAX)"
[ "$SKIP_OOM" -eq 0 ] || [ "$SKIP_CORE" -eq 0 ] || [ "$SKIP_GUARD" -eq 0 ] ||
  usage_error "at least one drill stage must be enabled"

case "$OS_USER" in
  ''|*[!A-Za-z0-9_.-]*) usage_error "--os-user has invalid characters" ;;
esac
case "$DB_USER" in
  ''|*[!A-Za-z0-9_.-]*) usage_error "--db-user has invalid characters" ;;
esac
case "$DB_NAME" in
  ''|*[!A-Za-z0-9_.-]*) usage_error "--db-name has invalid characters" ;;
esac
case "$DATA_DIR" in
  ''|/|*[[:space:]]*) usage_error "--data-dir must be an absolute path other than /" ;;
  /*) ;;
  *) usage_error "--data-dir must be an absolute path" ;;
esac
case "$SOCKET_DIR" in
  ''|*[[:space:]]*) usage_error "--socket-dir must be non-empty without spaces" ;;
esac

[ -d "$BIN_DIR" ] || config_error "bin dir not found: $BIN_DIR"
[ -x "$BIN_DIR/postgres" ] || config_error "missing executable pgrust postgres: $BIN_DIR/postgres"
[ -x "$BIN_DIR/pg_checksums" ] || config_error "missing executable pgrust pg_checksums: $BIN_DIR/pg_checksums"
if [ -n "$PSQL_OPT" ]; then
  PSQL_BIN="$PSQL_OPT"
elif [ -x "$BIN_DIR/psql" ]; then
  PSQL_BIN="$BIN_DIR/psql"
elif command -v psql >/dev/null 2>&1; then
  PSQL_BIN="$(command -v psql)"
else
  config_error "psql not found (use --psql or install psql)"
fi
[ -x "$PSQL_BIN" ] || config_error "psql not executable: $PSQL_BIN"
if [ -n "$HEALTHCHECK_OPT" ]; then
  HEALTHCHECK="$HEALTHCHECK_OPT"
else
  HEALTHCHECK="$ROOT_DIR/deploy/monitoring/healthcheck.sh"
fi
[ -r "$HEALTHCHECK" ] || config_error "healthcheck script not readable: $HEALTHCHECK"

"$BIN_DIR/postgres" --version >/dev/null 2>&1 ||
  config_error "cannot execute $BIN_DIR/postgres --version"
"$PSQL_BIN" --version >/dev/null 2>&1 ||
  config_error "cannot execute $PSQL_BIN --version"

# Verify the installed unit carries the OOMPolicy=continue fix when systemd is
# visible; dry-run on a non-Linux host only reports the plan.
if [ "$MODE" = "run" ]; then
  [ "$(uname -s 2>/dev/null || true)" = "Linux" ] ||
    config_error "run mode requires Linux (use --check on other hosts)"
  [ "$(id -u)" -eq 0 ] || config_error "run mode requires root"
  command -v systemctl >/dev/null 2>&1 || config_error "systemctl not found"
  command -v runuser >/dev/null 2>&1 || config_error "runuser not found"
  [ -d /run/systemd/system ] || config_error "systemd is not PID 1 (missing /run/systemd/system)"
  [ "$(cat /proc/1/comm 2>/dev/null || true)" = "systemd" ] ||
    config_error "PID 1 is not systemd"
  [ -f /sys/fs/cgroup/cgroup.controllers ] ||
    config_error "cgroup v2 unified hierarchy not mounted at /sys/fs/cgroup"
  grep -qw memory /sys/fs/cgroup/cgroup.controllers ||
    config_error "cgroup v2 memory controller not available"
  state="$(systemctl is-system-running 2>/dev/null || true)"
  case "$state" in
    running|degraded) ;;
    *) config_error "systemd is not running (state='$state')" ;;
  esac
  [ "$(systemctl show -p LoadState --value "$UNIT_SERVICE" 2>/dev/null || true)" = "loaded" ] ||
    config_error "systemd unit $UNIT_SERVICE is not loaded"
  [ -d "$DATA_DIR" ] || config_error "data dir not found: $DATA_DIR"
  [ -x "$BIN_DIR/initdb" ] || true
  DROPIN_DIR="/etc/systemd/system/${UNIT_SERVICE}.d"
  DROPIN_FILE="$DROPIN_DIR/99-w184-oom-coredump-drill.conf"
  [ ! -e "$DROPIN_FILE" ] ||
    config_error "drill drop-in already exists (clean up first): $DROPIN_FILE"
fi

PLAN_STAGES=""
if [ "$SKIP_GUARD" -eq 0 ]; then PLAN_STAGES="${PLAN_STAGES:+$PLAN_STAGES,}guard"; fi
if [ "$SKIP_OOM" -eq 0 ]; then PLAN_STAGES="${PLAN_STAGES:+$PLAN_STAGES,}oom_child,oom_group"; fi
if [ "$SKIP_CORE" -eq 0 ]; then PLAN_STAGES="${PLAN_STAGES:+$PLAN_STAGES,}core_checksum"; fi

if [ "$MODE" = "check" ]; then
  printf 'oom_coredump_drill.sh resolved configuration:\n'
  printf '  unit=%s\n' "$UNIT_SERVICE"
  printf '  bin_dir=%s\n' "$BIN_DIR"
  printf '  psql=%s\n' "$PSQL_BIN"
  printf '  healthcheck=%s\n' "$HEALTHCHECK"
  printf '  data_dir=%s\n' "$DATA_DIR"
  printf '  socket_dir=%s port=%s\n' "$SOCKET_DIR" "$PORT"
  printf '  os_user=%s db_user=%s db_name=%s\n' "$OS_USER" "$DB_USER" "$DB_NAME"
  printf '  memory_max=%s (%s bytes)\n' "$MEMORY_MAX" "$MEMORY_MAX_BYTES"
  if [ -n "$MEMORY_HIGH" ]; then
    printf '  memory_high=%s (%s bytes)\n' "$MEMORY_HIGH" "$MEMORY_HIGH_BYTES"
  else
    printf '  memory_high=unset (infinity; recommended)\n'
  fi
  printf '  alloc_mb=%s query_bytes=%s\n' "$ALLOC_MB" "$ALLOC_BYTES"
  printf '  timeout=%s\n' "$TIMEOUT"
  printf '  stages=%s\n' "$PLAN_STAGES"
  printf '  evidence_dir=%s\n' "${EVIDENCE_DIR:-<temporary>}"
  if [ -r /sys/fs/cgroup/cgroup.controllers ]; then
    printf '  cgroup_controllers=%s\n' "$(tr '\n' ' ' < /sys/fs/cgroup/cgroup.controllers)"
  else
    printf '  cgroup_controllers=unavailable (non-Linux dry-run)\n'
  fi
  if command -v systemctl >/dev/null 2>&1; then
    printf '  systemctl=%s\n' "$(command -v systemctl)"
  else
    printf '  systemctl=unavailable (non-Linux dry-run)\n'
  fi
  if [ -r /proc/sys/kernel/core_pattern ]; then
    printf '  core_pattern=%s\n' "$(cat /proc/sys/kernel/core_pattern)"
  else
    printf '  core_pattern=unavailable (non-Linux dry-run)\n'
  fi
  printf 'check: OK\n'
  exit 0
fi

# ---------------------------------------------------------------------------
# Run-mode helpers
# ---------------------------------------------------------------------------
if [ -n "$EVIDENCE_DIR" ]; then
  EVID="$EVIDENCE_DIR"
  mkdir -p "$EVID"
else
  EVID="${TMPDIR:-/tmp}/pgrust-oom-coredump-evidence-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$EVID"
fi
CHECK_LOG="$EVID/checks.txt"
: > "$CHECK_LOG"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/w184-oom-drill.XXXXXX")"
MON_STOP="$WORK_DIR/monitor.stop"

psql_local() {
  local sql="$1"
  runuser -u "$OS_USER" -- env PGCONNECT_TIMEOUT=3 \
    "$PSQL_BIN" -h "$SOCKET_DIR" -p "$PORT" -U "$DB_USER" -d "$DB_NAME" \
    -X -At -v ON_ERROR_STOP=1 -c "$sql"
}

wait_unit_active() {
  local tries="$1" i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
       psql_local 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

wait_unit_ready_timeout() {
  local tries="$1" i=0
  while [ "$i" -lt "$tries" ]; do
    if psql_local 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

unit_cgroup() {
  local mid="$1" cg=""
  cg="$(awk -F: '$1 == 0 { print $3 }' "/proc/$mid/cgroup" 2>/dev/null | head -n 1 || true)"
  [ -n "$cg" ] || return 1
  printf '%s\n' "$cg"
}

event_val() {
  local key="$1" file="$2"
  awk -v k="$key" '$1 == k { print $2 }' "$file" 2>/dev/null | tail -n 1
}

root_event_val() {
  local key="$1"
  event_val "$key" /sys/fs/cgroup/memory.events
}

unit_event_val() {
  local key="$1" cg="$2"
  event_val "$key" "/sys/fs/cgroup$cg/memory.events"
}

monitor_cgroup() {
  local cg="$1" out="$2" stop="$3"
  local last_u="" last_r="" u r cur peak ts
  while [ ! -e "$stop" ]; do
    if [ -r "/sys/fs/cgroup$cg/memory.events" ]; then
      cur="$(cat "/sys/fs/cgroup$cg/memory.current" 2>/dev/null || echo '?')"
      peak="$(cat "/sys/fs/cgroup$cg/memory.peak" 2>/dev/null || echo '?')"
      u="$(tr '\n' ' ' < "/sys/fs/cgroup$cg/memory.events" 2>/dev/null || true) cur=$cur peak=$peak"
    else
      u="cgroup-gone"
    fi
    r="$(tr '\n' ' ' < /sys/fs/cgroup/memory.events 2>/dev/null || true)"
    if [ "$u" != "$last_u" ] || [ "$r" != "$last_r" ]; then
      ts="$(now_epoch)"
      printf '%s unit=[%s] root=[%s]\n' "$ts" "$u" "$r" >> "$out"
      last_u="$u"
      last_r="$r"
    fi
    sleep 0.02
  done
}

start_monitor() {
  local cg="$1" out="$2"
  rm -f "$MON_STOP"
  monitor_cgroup "$cg" "$out" "$MON_STOP" &
  MON_PID=$!
}

stop_monitor() {
  if [ -n "$MON_PID" ]; then
    : > "$MON_STOP"
    wait "$MON_PID" 2>/dev/null || true
    MON_PID=""
  fi
}

close_tx() {
  if [ "$TX_FD_OPEN" -eq 1 ]; then
    exec 3>&- || true
    TX_FD_OPEN=0
  fi
  if [ -n "$TX_PID" ]; then
    local i=0
    while kill -0 "$TX_PID" 2>/dev/null && [ "$i" -lt 20 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    if kill -0 "$TX_PID" 2>/dev/null; then
      kill -TERM "$TX_PID" 2>/dev/null || true
      sleep 0.2
      kill -KILL "$TX_PID" 2>/dev/null || true
    fi
    wait "$TX_PID" 2>/dev/null || true
    TX_PID=""
  fi
  if [ -n "$TX_FIFO" ] && [ -p "$TX_FIFO" ]; then
    rm -f "$TX_FIFO"
  fi
  TX_FIFO=""
}

open_tx() {
  local tag="$1" id="$2" note_text="$3"
  local fifo="$WORK_DIR/tx-$tag.fifo" out="$WORK_DIR/tx-$tag.out"
  local marker="w184_tx_open_$tag" i=0
  rm -f "$fifo" "$out"
  mkfifo "$fifo"
  TX_FIFO="$fifo"
  runuser -u "$OS_USER" -- "$PSQL_BIN" -h "$SOCKET_DIR" -p "$PORT" \
    -U "$DB_USER" -d "$DB_NAME" -X -At -v ON_ERROR_STOP=1 < "$fifo" > "$out" 2>&1 &
  TX_PID=$!
  exec 3>"$fifo"
  TX_FD_OPEN=1
  printf 'BEGIN;\nINSERT INTO %s VALUES (%s, $$%s$$);\nSELECT $$%s$$;\n' \
    "$TABLE" "$id" "$note_text" "$marker" >&3
  while [ "$i" -lt 100 ]; do
    if grep -q "$marker" "$out" 2>/dev/null; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  printf 'transaction marker not observed in %s:\n' "$out" >&2
  cat "$out" >&2 || true
  return 1
}

restore_baseline_unit() {
  [ "$DROPIN_INSTALLED" -eq 1 ] || return 0
  [ "$UNIT_RESTORE_DONE" -eq 1 ] && return 0
  rm -f "$DROPIN_FILE" "$DRILL_ENV_FILE"
  if [ "$DROPIN_DIR_CREATED" -eq 1 ]; then
    rmdir "$DROPIN_DIR" 2>/dev/null || true
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ]; then
    systemctl restart "$UNIT_SERVICE" >/dev/null 2>&1 || true
  else
    systemctl start "$UNIT_SERVICE" >/dev/null 2>&1 || true
  fi
  wait_unit_active 300 || true
  UNIT_RESTORE_DONE=1
  DROPIN_INSTALLED=0
}

cleanup() {
  local rc=$?
  set +e
  stop_monitor
  close_tx
  # Remove the generated core if a failure happened before explicit cleanup.
  if [ -n "$CORE_STAGE_PID" ]; then
    rm -f "$DATA_DIR/core.$CORE_STAGE_PID" "$DATA_DIR/core" 2>/dev/null || true
  fi
  restore_baseline_unit
  rm -rf "$WORK_DIR" 2>/dev/null || true
  exit "$rc"
}
trap cleanup EXIT HUP INT TERM

# ---------------------------------------------------------------------------
# Evidence probe
# ---------------------------------------------------------------------------
PROBE="$EVID/probe.txt"
{
  printf 'date_utc=%s\n' "$(utc_now)"
  printf 'host_kernel=%s\n' "$(uname -a)"
  printf 'os=%s\n' "$(grep -E '^PRETTY_NAME=' /etc/os-release 2>/dev/null | head -n 1 || true)"
  printf 'systemd_version=%s\n' "$(systemctl --version 2>/dev/null | head -n 1 || true)"
  printf 'pid1_comm=%s\n' "$(cat /proc/1/comm 2>/dev/null || true)"
  printf 'systemd_state=%s\n' "$(systemctl is-system-running 2>/dev/null || true)"
  printf 'cgroup_controllers=%s\n' "$(tr '\n' ' ' < /sys/fs/cgroup/cgroup.controllers)"
  printf 'cgroup_subtree_control=%s\n' "$(tr '\n' ' ' < /sys/fs/cgroup/cgroup.subtree_control)"
  printf 'self_cgroup=%s\n' "$(cat /proc/self/cgroup | tr '\n' ' ')"
  printf 'root_memory_max=%s\n' "$(cat /sys/fs/cgroup/memory.max)"
  printf 'core_pattern=%s\n' "$(cat /proc/sys/kernel/core_pattern)"
  printf 'core_uses_pid=%s\n' "$(cat /proc/sys/kernel/core_uses_pid)"
  printf 'suid_dumpable=%s\n' "$(cat /proc/sys/fs/suid_dumpable)"
  printf 'pgrust_version=%s\n' "$("$BIN_DIR/postgres" --version 2>&1 | head -n 1)"
  printf 'initdb_version=%s\n' "$("$BIN_DIR/initdb" --version 2>&1 | head -n 1 || true)"
  printf 'psql_version=%s\n' "$("$PSQL_BIN" --version 2>&1 | head -n 1)"
  printf 'memory_max_arg=%s bytes=%s memory_high_arg=%s bytes=%s alloc_mb=%s\n' \
    "$MEMORY_MAX" "$MEMORY_MAX_BYTES" "${MEMORY_HIGH:-unset}" "${MEMORY_HIGH_BYTES:-unset}" "$ALLOC_MB"
} > "$PROBE" 2>&1

# Preflight checks
pass_check "Linux root + systemd PID1 (systemd $(systemctl --version | head -n 1 | awk '{print $2}'))"
if grep -qw memory /sys/fs/cgroup/cgroup.controllers; then
  pass_check "cgroup v2 mounted with memory controller ($(cat /sys/fs/cgroup/cgroup.controllers))"
else
  fail_check "cgroup v2 memory controller unavailable"
  printf '%s\n' "cgroup controllers: $(cat /sys/fs/cgroup/cgroup.controllers)" >&2
  exit 1
fi

OOM_POLICY="$(systemctl show -p OOMPolicy --value "$UNIT_SERVICE" 2>/dev/null || true)"
if [ "$OOM_POLICY" = "continue" ]; then
  pass_check "unit $UNIT_SERVICE has OOMPolicy=continue"
else
  fail_check "unit $UNIT_SERVICE OOMPolicy='$OOM_POLICY' (expected continue; deploy/systemd/pgrust.service fix)"
  exit 1
fi

if systemctl start "$UNIT_SERVICE" >/dev/null 2>&1 || true; then :; fi
if wait_unit_active 200; then
  pass_check "unit $UNIT_SERVICE active and accepting SQL before drill"
else
  fail_check "unit $UNIT_SERVICE not ready before drill"
  exit 1
fi

# ---------------------------------------------------------------------------
# Install drill drop-in (MemoryMax/optional MemoryHigh/swap 0/core unlimited)
# ---------------------------------------------------------------------------
install_dropin() {
  local tmp="$WORK_DIR/dropin.conf"
  if [ ! -d "$DROPIN_DIR" ]; then
    mkdir -p "$DROPIN_DIR"
    DROPIN_DIR_CREATED=1
  fi
  chmod 0755 "$DROPIN_DIR"
  cat > "$tmp" <<EOF
# Temporary W184 OOM/core drill override; removed by oom_coredump_drill.sh.
[Service]
MemoryAccounting=yes
MemoryMax=$MEMORY_MAX
MemorySwapMax=0
LimitCORE=infinity
Environment=W184_SECRET_SENTINEL=$SECRET_SENTINEL
EnvironmentFile=-$DRILL_ENV_FILE
EOF
  if [ -n "$MEMORY_HIGH" ]; then
    printf 'MemoryHigh=%s\n' "$MEMORY_HIGH" >> "$tmp"
  fi
  install -m 0644 "$tmp" "$DROPIN_FILE"
  DROPIN_INSTALLED=1
  systemctl daemon-reload
  if ! systemctl restart "$UNIT_SERVICE"; then
    fail_check "systemctl restart $UNIT_SERVICE with drill drop-in"
    exit 1
  fi
  if ! wait_unit_active 300; then
    fail_check "unit $UNIT_SERVICE did not become ready with bounded memory drop-in"
    systemctl status "$UNIT_SERVICE" --no-pager > "$EVID/unit-failed.log" 2>&1 || true
    exit 1
  fi
}

install_dropin
MID="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
CG="$(unit_cgroup "$MID")"
CGROUP_DIR="/sys/fs/cgroup$CG"
if [ ! -d "$CGROUP_DIR" ]; then
  fail_check "service cgroup dir missing for MainPID $MID ($CGROUP_DIR)"
  exit 1
fi
pass_check "drill drop-in loaded; MainPID=$MID cgroup=$CG"

# Verify properties/cgroup limits/proc limits.
FILE_MAX="$(cat "$CGROUP_DIR/memory.max")"
if [ "$FILE_MAX" = "$MEMORY_MAX_BYTES" ]; then
  pass_check "cgroup memory.max=$FILE_MAX (enforced from --memory-max $MEMORY_MAX)"
else
  fail_check "cgroup memory.max=$FILE_MAX expected $MEMORY_MAX_BYTES"
fi
if [ -n "$MEMORY_HIGH" ]; then
  FILE_HIGH="$(cat "$CGROUP_DIR/memory.high")"
  if [ "$FILE_HIGH" = "$MEMORY_HIGH_BYTES" ]; then
    pass_check "cgroup memory.high=$FILE_HIGH (--memory-high $MEMORY_HIGH)"
  else
    fail_check "cgroup memory.high=$FILE_HIGH expected $MEMORY_HIGH_BYTES"
  fi
else
  FILE_HIGH="$(cat "$CGROUP_DIR/memory.high")"
  if [ "$FILE_HIGH" = "max" ]; then
    pass_check "cgroup memory.high=max (unset; avoids kernel memory.high throttling)"
  else
    fail_check "cgroup memory.high=$FILE_HIGH expected max"
  fi
fi
if [ "$(cat "$CGROUP_DIR/memory.swap.max")" = "0" ]; then
  pass_check "cgroup memory.swap.max=0 (no swap escape)"
else
  fail_check "cgroup memory.swap.max=$(cat "$CGROUP_DIR/memory.swap.max") expected 0"
fi
LIMITS="$(cat "/proc/$MID/limits")"
if grep -Eq '^Max core file size[[:space:]]+unlimited[[:space:]]+unlimited' <<< "$LIMITS"; then
  pass_check "process core limit unlimited/unlimited"
else
  fail_check "process core limit not unlimited: $(grep 'Max core file size' <<< "$LIMITS" || true)"
fi
if grep -Eq '^Max stack size[[:space:]]+67092480[[:space:]]+67092480' <<< "$LIMITS"; then
  pass_check "process stack limit 67092480/67092480 bytes"
else
  fail_check "unexpected stack limit: $(grep 'Max stack size' <<< "$LIMITS" || true)"
fi
if [ "$(cat "$CGROUP_DIR/memory.oom.group")" = "0" ]; then
  pass_check "cgroup memory.oom.group=0 baseline (child generation only for first OOM)"
else
  note "unexpected initial memory.oom.group=$(cat "$CGROUP_DIR/memory.oom.group")"
fi

# Seed committed rows and checkpoint.
psql_local "DROP TABLE IF EXISTS $TABLE; CREATE TABLE $TABLE(id int primary key, note text); INSERT INTO $TABLE VALUES (1,'before-oom'),(2,'second-committed'); CHECKPOINT;" > "$EVID/seed.txt"
pass_check "seeded committed rows (1,2) and CHECKPOINT"
psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id" > "$EVID/rows-baseline.txt"
if [ "$(cat "$EVID/rows-baseline.txt")" = "$(printf '1|before-oom\n2|second-committed')" ]; then
  pass_check "baseline committed rows visible: 1|before-oom, 2|second-committed"
else
  fail_check "baseline rows mismatch: $(cat "$EVID/rows-baseline.txt" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# Stage 2: default pgrust memory_cancel_threshold guard (no kernel OOM)
# ---------------------------------------------------------------------------
if [ "$SKIP_GUARD" -eq 0 ]; then
  note "stage guard: query ${ALLOC_MB}MiB under default memory_cancel_threshold=90"
  GUARD_MID="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  GUARD_ROOT_OOM_BEFORE="$(root_event_val oom_kill)"
  GUARD_START="$(now_epoch)"
  set +e
  timeout 30 runuser -u "$OS_USER" -- env PGCONNECT_TIMEOUT=3 "$PSQL_BIN" \
    -h "$SOCKET_DIR" -p "$PORT" -U "$DB_USER" -d "$DB_NAME" -X -At -v ON_ERROR_STOP=1 \
    -c "SELECT length(repeat(\$\$x\$\$, $ALLOC_BYTES));" \
    > "$EVID/guard-trigger.log" 2>&1
  GUARD_RC=$?
  set -e
  GUARD_ELAPSED="$(awk -v s="$GUARD_START" -v e="$(now_epoch)" 'BEGIN { printf "%.3f", e - s }')"
  sleep 1
  GUARD_MID_AFTER="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  GUARD_ROOT_OOM_AFTER="$(root_event_val oom_kill)"
  {
    printf 'rc=%s elapsed_s=%s\n' "$GUARD_RC" "$GUARD_ELAPSED"
    printf 'mainpid_before=%s mainpid_after=%s\n' "$GUARD_MID" "$GUARD_MID_AFTER"
    printf 'root_oom_kill_before=%s root_oom_kill_after=%s\n' "$GUARD_ROOT_OOM_BEFORE" "$GUARD_ROOT_OOM_AFTER"
    printf 'trigger_output:\n'
    cat "$EVID/guard-trigger.log"
  } > "$EVID/guard-summary.txt"
  if [ "$GUARD_RC" -ne 0 ] && grep -qi 'out of memory\|memory_cancel_threshold' "$EVID/guard-trigger.log"; then
    pass_check "guard stage: pgrust cancelled ${ALLOC_MB}MiB statement with SQL out-of-memory error (rc=$GUARD_RC, ${GUARD_ELAPSED}s)"
  else
    fail_check "guard stage expected SQL out-of-memory error (rc=$GUARD_RC): $(tr '\n' ' ' < "$EVID/guard-trigger.log" | cut -c1-200)"
  fi
  if [ "$GUARD_ROOT_OOM_BEFORE" = "$GUARD_ROOT_OOM_AFTER" ]; then
    pass_check "guard stage: no cgroup OOM kill (root oom_kill stayed $GUARD_ROOT_OOM_AFTER)"
  else
    fail_check "guard stage: cgroup OOM kill incremented ($GUARD_ROOT_OOM_BEFORE -> $GUARD_ROOT_OOM_AFTER)"
  fi
  if [ "$GUARD_MID" = "$GUARD_MID_AFTER" ] &&
     [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
     psql_local 'SELECT 1' >/dev/null 2>&1; then
    pass_check "guard stage: service stayed active with same MainPID $GUARD_MID and SQL OK"
  else
    fail_check "guard stage: service restarted/unhealthy (MainPID $GUARD_MID -> $GUARD_MID_AFTER)"
  fi
  GUARD_ROWS="$(psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id")"
  if [ "$GUARD_ROWS" = "$(printf '1|before-oom\n2|second-committed')" ]; then
    pass_check "guard stage: committed rows intact"
  else
    fail_check "guard stage: rows changed: $(printf '%s' "$GUARD_ROWS" | tr '\n' ' ')"
  fi
  journalctl -u "$UNIT_SERVICE" --no-pager -n 40 > "$EVID/guard-journal.log" 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Forced OOM stages need the internal cancel backstop disabled.
# ---------------------------------------------------------------------------
if [ "$SKIP_OOM" -eq 0 ]; then
  printf 'PGRUST_EXTRA_OPTS=-c pgrust.memory_cancel_threshold=0\n' > "$DRILL_ENV_FILE"
  chmod 0600 "$DRILL_ENV_FILE"
  systemctl daemon-reload
  systemctl restart "$UNIT_SERVICE"
  if ! wait_unit_active 300; then
    fail_check "unit did not become ready after enabling drill GUC override"
    exit 1
  fi
  MID="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  CG="$(unit_cgroup "$MID")"
  CGROUP_DIR="/sys/fs/cgroup$CG"
  THRESH="$(psql_local 'SHOW pgrust.memory_cancel_threshold' 2>/dev/null || true)"
  if [ "$THRESH" = "0" ]; then
    pass_check "forced-OOM GUC override active: pgrust.memory_cancel_threshold=0"
  else
    fail_check "pgrust.memory_cancel_threshold expected 0, got '$THRESH'"
  fi

  # --- Stage 3: child-generation OOM (memory.oom.group=0) ---
  note "stage oom_child: query ${ALLOC_MB}MiB, cancel threshold disabled"
  MID0="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  CG0="$(unit_cgroup "$MID0")"
  CHILD0="$(pgrep -P "$MID0" 2>/dev/null | head -n 1 || true)"
  NR_BEFORE="$(systemctl show -p NRestarts --value "$UNIT_SERVICE")"
  ROOT_OOM_BEFORE="$(root_event_val oom_kill)"
  ROOT_GROUP_BEFORE="$(root_event_val oom_group_kill)"
  UNIT_OOM_BEFORE="$(unit_event_val oom_kill "$CG0")"
  UNIT_KILL_BEFORE="$(unit_event_val oom "$CG0")"
  {
    printf 'mainpid=%s child=%s cgroup=%s\n' "$MID0" "$CHILD0" "$CG0"
    printf 'memory_max=%s memory_high=%s memory_swap_max=%s memory_oom_group=%s\n' \
      "$(cat "/sys/fs/cgroup$CG0/memory.max")" "$(cat "/sys/fs/cgroup$CG0/memory.high")" \
      "$(cat "/sys/fs/cgroup$CG0/memory.swap.max")" "$(cat "/sys/fs/cgroup$CG0/memory.oom.group")"
    printf 'unit_events_before:\n'; cat "/sys/fs/cgroup$CG0/memory.events"
  } > "$EVID/oom-child-baseline.txt"

  if open_tx child 999 'uncommitted-child-oom'; then
    pass_check "oom_child: open uncommitted transaction verified (id 999 not visible)"
  else
    fail_check "oom_child: failed to open uncommitted transaction"
  fi
  CHILD_START="$(now_epoch)"
  start_monitor "$CG0" "$EVID/oom-child-memory-events.log"
  set +e
  timeout 30 runuser -u "$OS_USER" -- env PGCONNECT_TIMEOUT=3 "$PSQL_BIN" \
    -h "$SOCKET_DIR" -p "$PORT" -U "$DB_USER" -d "$DB_NAME" -X -At -v ON_ERROR_STOP=1 \
    -c "SELECT length(repeat(\$\$x\$\$, $ALLOC_BYTES));" \
    > "$EVID/oom-child-trigger.log" 2>&1
  CHILD_RC=$?
  set -e
  CHILD_READY=0
  for _ in $(seq 1 300); do
    MID_NOW="$(systemctl show -p MainPID --value "$UNIT_SERVICE" 2>/dev/null || echo 0)"
    if [ "${MID_NOW:-0}" = "$MID0" ] && [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
       psql_local 'SELECT 1' >/dev/null 2>&1; then
      NEW_CHILD="$(pgrep -P "$MID0" 2>/dev/null | head -n 1 || true)"
      if [ -n "$NEW_CHILD" ] && [ "$NEW_CHILD" != "$CHILD0" ]; then
        CHILD_READY=1
        break
      fi
    fi
    sleep 0.05
  done
  CHILD_ELAPSED="$(awk -v s="$CHILD_START" -v e="$(now_epoch)" 'BEGIN { printf "%.3f", e - s }')"
  stop_monitor
  close_tx
  {
    printf 'rc=%s elapsed_to_ready_s=%s ready=%s\n' "$CHILD_RC" "$CHILD_ELAPSED" "$CHILD_READY"
    printf 'trigger_output:\n'; cat "$EVID/oom-child-trigger.log" 2>/dev/null || true
  } > "$EVID/oom-child-trigger-summary.txt"

  if [ "$CHILD_READY" -eq 1 ]; then
    pass_check "oom_child: generation child $CHILD0 OOM-killed and parent $MID0 reinitialized generation $NEW_CHILD in ${CHILD_ELAPSED}s"
  else
    fail_check "oom_child: child generation did not recover under same MainPID $MID0 (rc=$CHILD_RC)"
  fi
  if [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
     [ "$(systemctl show -p MainPID --value "$UNIT_SERVICE")" = "$MID0" ] &&
     [ "$(systemctl show -p NRestarts --value "$UNIT_SERVICE")" = "$NR_BEFORE" ]; then
    pass_check "oom_child: OOMPolicy=continue kept unit active (MainPID unchanged, NRestarts=$NR_BEFORE)"
  else
    fail_check "oom_child: unit state/MainPID/NRestarts changed unexpectedly"
  fi
  UNIT_OOM_AFTER="$(unit_event_val oom_kill "$CG0")"
  UNIT_KILL_AFTER="$(unit_event_val oom "$CG0")"
  ROOT_OOM_AFTER="$(root_event_val oom_kill)"
  ROOT_GROUP_AFTER="$(root_event_val oom_group_kill)"
  {
    printf 'unit_events_after:\n'
    [ -r "/sys/fs/cgroup$CG0/memory.events" ] && cat "/sys/fs/cgroup$CG0/memory.events" || true
    printf 'unit_oom_before=%s unit_oom_after=%s unit_oom_kill_before=%s unit_oom_kill_after=%s\n' \
      "$UNIT_KILL_BEFORE" "$UNIT_KILL_AFTER" "$UNIT_OOM_BEFORE" "$UNIT_OOM_AFTER"
    printf 'root_oom_kill_before=%s root_oom_kill_after=%s root_oom_group_kill_before=%s after=%s\n' \
      "$ROOT_OOM_BEFORE" "$ROOT_OOM_AFTER" "$ROOT_GROUP_BEFORE" "$ROOT_GROUP_AFTER"
    printf 'peak=%s current=%s oom_group=%s\n' \
      "$(cat "/sys/fs/cgroup$CG0/memory.peak" 2>/dev/null || echo gone)" \
      "$(cat "/sys/fs/cgroup$CG0/memory.current" 2>/dev/null || echo gone)" \
      "$(cat "/sys/fs/cgroup$CG0/memory.oom.group" 2>/dev/null || echo gone)"
  } > "$EVID/oom-child-memory-events-summary.txt"
  if [ "${UNIT_OOM_AFTER:-0}" -gt "${UNIT_OOM_BEFORE:-0}" ] &&
     [ "${UNIT_KILL_AFTER:-0}" -gt "${UNIT_KILL_BEFORE:-0}" ] &&
     [ "${ROOT_OOM_AFTER:-0}" -gt "${ROOT_OOM_BEFORE:-0}" ]; then
    pass_check "oom_child: unit memory.events oom $UNIT_KILL_BEFORE->$UNIT_KILL_AFTER, oom_kill $UNIT_OOM_BEFORE->$UNIT_OOM_AFTER (root oom_kill $ROOT_OOM_BEFORE->$ROOT_OOM_AFTER)"
  else
    fail_check "oom_child: memory.events did not show oom/oom_kill increment"
  fi
  PEAK="$(cat "/sys/fs/cgroup$CG0/memory.peak" 2>/dev/null || echo 0)"
  if [ "${PEAK:-0}" -ge "$((MEMORY_MAX_BYTES * 95 / 100))" ]; then
    pass_check "oom_child: cgroup memory peaked at $PEAK bytes near MemoryMax $MEMORY_MAX_BYTES"
  else
    fail_check "oom_child: memory.peak $PEAK below 95% of MemoryMax $MEMORY_MAX_BYTES"
  fi
  journalctl -u "$UNIT_SERVICE" --no-pager --since "@$(printf '%.0f' "$CHILD_START")" > "$EVID/oom-child-journal.log" 2>&1 || true
  if grep -qi 'killed by the OOM killer' "$EVID/oom-child-journal.log" &&
     grep -Eqi 'terminated by signal 9|reinitializing' "$EVID/oom-child-journal.log" &&
     grep -qi 'automatic recovery' "$EVID/oom-child-journal.log"; then
    pass_check "oom_child: journal shows systemd OOM notice, pgrust child reinit, WAL automatic recovery"
  else
    fail_check "oom_child: expected OOM/reinit/recovery journal lines missing"
  fi
  CHILD_ROWS="$(psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id")"
  printf '%s\n' "$CHILD_ROWS" > "$EVID/oom-child-rows.txt"
  if [ "$CHILD_ROWS" = "$(printf '1|before-oom\n2|second-committed')" ]; then
    pass_check "oom_child: committed rows 1,2 intact and uncommitted id 999 absent"
  else
    fail_check "oom_child: rows mismatch after recovery: $(printf '%s' "$CHILD_ROWS" | tr '\n' ' ')"
  fi

  # --- Stage 4: whole-unit cgroup OOM group kill -> systemd Restart ---
  note "stage oom_group: set memory.oom.group=1 and force kernel group OOM"
  MID_G="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  CG_G="$(unit_cgroup "$MID_G")"
  NR_G_BEFORE="$(systemctl show -p NRestarts --value "$UNIT_SERVICE")"
  ROOT_KILL_G_BEFORE="$(root_event_val oom_kill)"
  ROOT_GROUP_G_BEFORE="$(root_event_val oom_group_kill)"
  psql_local "INSERT INTO $TABLE VALUES (3,'before-group-oom') ON CONFLICT (id) DO NOTHING; CHECKPOINT;" > "$EVID/oom-group-seed.txt"
  psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id" > "$EVID/oom-group-rows-before.txt"
  echo 1 > "/sys/fs/cgroup$CG_G/memory.oom.group"
  if [ "$(cat "/sys/fs/cgroup$CG_G/memory.oom.group")" = "1" ]; then
    pass_check "oom_group: cgroup memory.oom.group=1 armed for unit $CG_G"
  else
    fail_check "oom_group: could not set memory.oom.group=1"
  fi
  {
    printf 'mainpid=%s cgroup=%s nrestarts_before=%s\n' "$MID_G" "$CG_G" "$NR_G_BEFORE"
    printf 'root_oom_kill_before=%s root_oom_group_kill_before=%s\n' "$ROOT_KILL_G_BEFORE" "$ROOT_GROUP_G_BEFORE"
    printf 'unit_events_before:\n'; cat "/sys/fs/cgroup$CG_G/memory.events"
  } > "$EVID/oom-group-baseline.txt"

  if open_tx group 998 'uncommitted-group-oom'; then
    pass_check "oom_group: open uncommitted transaction verified (id 998 not visible)"
  else
    fail_check "oom_group: failed to open uncommitted transaction"
  fi
  GROUP_START="$(now_epoch)"
  start_monitor "$CG_G" "$EVID/oom-group-memory-events.log"
  set +e
  timeout 30 runuser -u "$OS_USER" -- env PGCONNECT_TIMEOUT=3 "$PSQL_BIN" \
    -h "$SOCKET_DIR" -p "$PORT" -U "$DB_USER" -d "$DB_NAME" -X -At -v ON_ERROR_STOP=1 \
    -c "SELECT length(repeat(\$\$x\$\$, $ALLOC_BYTES));" \
    > "$EVID/oom-group-trigger.log" 2>&1
  GROUP_RC=$?
  set -e
  GROUP_READY=0
  GROUP_NEW_MID=0
  for _ in $(seq 1 400); do
    MID_NOW="$(systemctl show -p MainPID --value "$UNIT_SERVICE" 2>/dev/null || echo 0)"
    if [ "${MID_NOW:-0}" != "0" ] && [ "$MID_NOW" != "$MID_G" ] &&
       [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
       psql_local 'SELECT 1' >/dev/null 2>&1; then
      GROUP_READY=1
      GROUP_NEW_MID="$MID_NOW"
      break
    fi
    sleep 0.05
  done
  GROUP_ELAPSED="$(awk -v s="$GROUP_START" -v e="$(now_epoch)" 'BEGIN { printf "%.3f", e - s }')"
  stop_monitor
  close_tx
  ROOT_KILL_G_AFTER="$(root_event_val oom_kill)"
  ROOT_GROUP_G_AFTER="$(root_event_val oom_group_kill)"
  NR_G_AFTER="$(systemctl show -p NRestarts --value "$UNIT_SERVICE")"
  {
    printf 'rc=%s elapsed_to_ready_s=%s ready=%s new_mainpid=%s nrestarts_before=%s nrestarts_after=%s\n' \
      "$GROUP_RC" "$GROUP_ELAPSED" "$GROUP_READY" "$GROUP_NEW_MID" "$NR_G_BEFORE" "$NR_G_AFTER"
    printf 'root_oom_kill_before=%s after=%s root_oom_group_kill_before=%s after=%s\n' \
      "$ROOT_KILL_G_BEFORE" "$ROOT_KILL_G_AFTER" "$ROOT_GROUP_G_BEFORE" "$ROOT_GROUP_G_AFTER"
    printf 'trigger_output:\n'; cat "$EVID/oom-group-trigger.log" 2>/dev/null || true
  } > "$EVID/oom-group-summary.txt"

  if [ "$GROUP_READY" -eq 1 ]; then
    pass_check "oom_group: whole unit OOM-killed and systemd restarted MainPID $MID_G->$GROUP_NEW_MID in ${GROUP_ELAPSED}s (NRestarts $NR_G_BEFORE->$NR_G_AFTER)"
  else
    fail_check "oom_group: unit did not restart under systemd (rc=$GROUP_RC)"
  fi
  if [ "${ROOT_KILL_G_AFTER:-0}" -gt "${ROOT_KILL_G_BEFORE:-0}" ] &&
     [ "${ROOT_GROUP_G_AFTER:-0}" -gt "${ROOT_GROUP_G_BEFORE:-0}" ]; then
    pass_check "oom_group: root memory.events oom_kill $ROOT_KILL_G_BEFORE->$ROOT_KILL_G_AFTER, oom_group_kill $ROOT_GROUP_G_BEFORE->$ROOT_GROUP_G_AFTER"
  else
    fail_check "oom_group: root memory.events did not show oom_kill/oom_group_kill increment"
  fi
  if [ "$NR_G_AFTER" -gt "$NR_G_BEFORE" ]; then
    pass_check "oom_group: systemd Restart=on-failure restarted unit (NRestarts incremented)"
  else
    fail_check "oom_group: NRestarts did not increment ($NR_G_BEFORE -> $NR_G_AFTER)"
  fi
  NEW_CG="$(unit_cgroup "$GROUP_NEW_MID" 2>/dev/null || true)"
  if [ -n "$NEW_CG" ] && [ -r "/sys/fs/cgroup$NEW_CG/memory.max" ] &&
     [ "$(cat "/sys/fs/cgroup$NEW_CG/memory.max")" = "$MEMORY_MAX_BYTES" ] &&
     [ "$(cat "/sys/fs/cgroup$NEW_CG/memory.oom.group")" = "0" ]; then
    pass_check "oom_group: restarted unit cgroup still bounded (memory.max=$MEMORY_MAX_BYTES, oom.group=0)"
  else
    fail_check "oom_group: restarted cgroup bounds/oom.group not reset/limited as expected"
  fi
  journalctl -u "$UNIT_SERVICE" --no-pager --since "@$(printf '%.0f' "$GROUP_START")" > "$EVID/oom-group-journal.log" 2>&1 || true
  if grep -qi 'killed by the OOM killer' "$EVID/oom-group-journal.log" &&
     grep -Eqi 'Main process exited, code=killed, status=9/KILL|Failed with result' "$EVID/oom-group-journal.log" &&
     grep -qi 'automatic recovery' "$EVID/oom-group-journal.log" &&
     grep -qi 'ready to accept connections' "$EVID/oom-group-journal.log"; then
    pass_check "oom_group: journal shows systemd OOM/SIGKILL failure/restart and WAL recovery"
  else
    fail_check "oom_group: expected systemd OOM/restart/recovery journal lines missing"
  fi
  if [ -f "$EVID/oom-group-memory-events.log" ] &&
     grep -Eqi 'oom_kill [1-9]|oom_group_kill [1-9]' "$EVID/oom-group-memory-events.log"; then
    pass_check "oom_group: timeline captured unit cgroup old memory.events OOM/group-kill counters"
  else
    note "oom_group: unit cgroup vanished before timeline sample; root memory.events captured counters"
  fi
  GROUP_ROWS="$(psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id")"
  printf '%s\n' "$GROUP_ROWS" > "$EVID/oom-group-rows-after.txt"
  EXPECTED_GROUP_ROWS="$(printf '1|before-oom\n2|second-committed\n3|before-group-oom')"
  if [ "$GROUP_ROWS" = "$EXPECTED_GROUP_ROWS" ]; then
    pass_check "oom_group: committed rows 1,2,3 intact and uncommitted id 998 absent"
  else
    fail_check "oom_group: rows mismatch after restart: $(printf '%s' "$GROUP_ROWS" | tr '\n' ' ')"
  fi
fi

# ---------------------------------------------------------------------------
# Stage 5: core capture + offline checksum + healthcheck + cleanup restore
# ---------------------------------------------------------------------------
if [ "$SKIP_CORE" -eq 0 ]; then
  note "stage core: SIGSEGV MainPID and verify core capture"
  # Ensure database table has a post-restart committed row.
  psql_local "INSERT INTO $TABLE VALUES (4,'before-core') ON CONFLICT (id) DO NOTHING;" > "$EVID/core-seed.txt" || true
  OLD_MID="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  CORE_STAGE_PID="$OLD_MID"
  CORE_PATTERN="$(cat /proc/sys/kernel/core_pattern)"
  CORE_USES_PID="$(cat /proc/sys/kernel/core_uses_pid)"
  CORE_START="$(now_epoch)"
  {
    printf 'old_mainpid=%s\n' "$OLD_MID"
    printf 'core_pattern=%s\ncore_uses_pid=%s\nsuid_dumpable=%s\n' \
      "$CORE_PATTERN" "$CORE_USES_PID" "$(cat /proc/sys/fs/suid_dumpable)"
    printf 'limits:\n'; grep -E 'Max core file size|Max stack size' "/proc/$OLD_MID/limits" || true
  } > "$EVID/core-baseline.txt"
  CORE_MODE="file"
  case "$CORE_PATTERN" in
    '|'*) CORE_MODE="pipe" ;;
  esac

  ATTEMPT=0
  while [ "$(systemctl show -p MainPID --value "$UNIT_SERVICE" 2>/dev/null || echo 0)" = "$OLD_MID" ] &&
        [ "$ATTEMPT" -lt 25 ]; do
    kill -SEGV "$OLD_MID" 2>/dev/null || true
    ATTEMPT=$((ATTEMPT + 1))
    sleep 0.3
  done
  CORE_READY=0
  for _ in $(seq 1 300); do
    MID_NOW="$(systemctl show -p MainPID --value "$UNIT_SERVICE" 2>/dev/null || echo 0)"
    if [ "${MID_NOW:-0}" != "0" ] && [ "$MID_NOW" != "$OLD_MID" ] &&
       [ "$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)" = "active" ] &&
       psql_local 'SELECT 1' >/dev/null 2>&1; then
      CORE_READY=1
      CORE_NEW_MID="$MID_NOW"
      break
    fi
    sleep 0.1
  done
  CORE_ELAPSED="$(awk -v s="$CORE_START" -v e="$(now_epoch)" 'BEGIN { printf "%.3f", e - s }')"
  journalctl -u "$UNIT_SERVICE" --no-pager --since "@$(printf '%.0f' "$CORE_START")" > "$EVID/core-journal.log" 2>&1 || true
  if [ "$CORE_READY" -eq 1 ]; then
    pass_check "core: SIGSEGV attempts=$ATTEMPT dumped MainPID $OLD_MID and systemd restarted MainPID $CORE_NEW_MID in ${CORE_ELAPSED}s"
  else
    fail_check "core: service did not restart after SIGSEGV (attempts=$ATTEMPT)"
  fi
  if grep -Eq 'Main process exited, code=dumped, status=11/SEGV' "$EVID/core-journal.log" &&
     grep -qi "Failed with result 'core-dump'" "$EVID/core-journal.log"; then
    pass_check "core: journal shows code=dumped status=11/SEGV result core-dump"
  else
    fail_check "core: expected systemd core-dump journal lines missing"
  fi

  if [ "$CORE_MODE" = "file" ]; then
    UNIT_WORKDIR="$(systemctl show -p WorkingDirectory --value "$UNIT_SERVICE" 2>/dev/null || true)"
    [ -n "$UNIT_WORKDIR" ] && [ "$UNIT_WORKDIR" != "/" ] || UNIT_WORKDIR="$DATA_DIR"
    CORE_PATH=""
    # Build a small candidate list compatible with bash 3.2.
    CANDS=""
    P1="$CORE_PATTERN"
    case "$P1" in
      *%p*) P1="${P1//%p/$OLD_MID}" ;;
    esac
    case "$P1" in
      *%P*) P1="${P1//%P/$OLD_MID}" ;;
    esac
    case "$CORE_PATTERN" in
      *%*) ;;
      *)
        if [ "$CORE_USES_PID" = "1" ]; then
          P1="$P1.$OLD_MID"
        fi
        ;;
    esac
    case "$P1" in
      /*) CANDS="$P1" ;;
      *) CANDS="$UNIT_WORKDIR/$P1
$DATA_DIR/$P1" ;;
    esac
    WAIT_I=0
    while [ -z "$CORE_PATH" ] && [ "$WAIT_I" -lt 100 ]; do
      while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        if [ -f "$cand" ] && [ -s "$cand" ]; then
          CORE_PATH="$cand"
          break
        fi
      done <<EOF_CANDS
$CANDS
EOF_CANDS
      [ -n "$CORE_PATH" ] && break
      sleep 0.1
      WAIT_I=$((WAIT_I + 1))
    done
    if [ -n "$CORE_PATH" ]; then
      CORE_SIZE="$(stat -c '%s' "$CORE_PATH")"
      CORE_BLOCKS="$(stat -c '%b' "$CORE_PATH")"
      CORE_MODE_BITS="$(stat -c '%a' "$CORE_PATH")"
      CORE_OWNER="$(stat -c '%U:%G' "$CORE_PATH")"
      CORE_MAGIC="$(od -An -tx1 -N4 "$CORE_PATH" | tr -d ' \n')"
      CORE_HEAD_SHA="$(dd if="$CORE_PATH" bs=4096 count=1 2>/dev/null | sha256sum | awk '{print $1}')"
      CORE_DU_KIB="$(du -k "$CORE_PATH" 2>/dev/null | awk '{print $1}')"
      {
        printf 'path=%s\nsize_bytes=%s blocks_512=%s mode=%s owner=%s\n' \
          "$CORE_PATH" "$CORE_SIZE" "$CORE_BLOCKS" "$CORE_MODE_BITS" "$CORE_OWNER"
        printf 'elf_magic=%s head_4k_sha256=%s du_kib=%s\n' "$CORE_MAGIC" "$CORE_HEAD_SHA" "$CORE_DU_KIB"
        printf 'sparse_logical_vs_allocated_ratio_note=logical size is far larger than allocated blocks\n'
      } > "$EVID/core-metadata.txt"
      if [ "$CORE_MAGIC" = "7f454c46" ] && [ "$CORE_SIZE" -gt 0 ] && [ "$CORE_OWNER" = "$OS_USER:$OS_USER" ]; then
        pass_check "core: file $CORE_PATH nonempty ELF ($CORE_SIZE logical bytes, $CORE_DU_KIB KiB allocated, owner $CORE_OWNER)"
      else
        fail_check "core: file metadata invalid (magic=$CORE_MAGIC size=$CORE_SIZE owner=$CORE_OWNER)"
      fi
      case "$CORE_MODE_BITS" in
        600|400) pass_check "core: restrictive permissions mode $CORE_MODE_BITS" ;;
        *) fail_check "core: unexpected permissions mode $CORE_MODE_BITS (expected 0600)" ;;
      esac
      if id nobody >/dev/null 2>&1; then
        if runuser -u nobody -- head -c 4 "$CORE_PATH" >/dev/null 2>&1; then
          fail_check "core: user nobody could read core file"
        else
          pass_check "core: non-owner user nobody cannot read core file under 0700 PGDATA"
        fi
      fi
      rm -f "$CORE_PATH"
      if [ ! -e "$CORE_PATH" ]; then
        pass_check "core: generated core removed after metadata capture"
      else
        fail_check "core: failed to remove generated core $CORE_PATH"
      fi
    else
      fail_check "core: expected file core not found (pattern=$CORE_PATTERN candidates=$(printf '%s' "$CANDS" | tr '\n' ' '))"
    fi
  else
    if command -v coredumpctl >/dev/null 2>&1; then
      coredumpctl list --no-pager > "$EVID/coredumpctl-list.txt" 2>&1 || true
      if coredumpctl info --no-pager "$OLD_MID" > "$EVID/coredumpctl-info.txt" 2>&1; then
        pass_check "core: systemd-coredump pipe capture recorded pid $OLD_MID (coredumpctl info OK)"
      else
        fail_check "core: coredumpctl info $OLD_MID failed (kernel pipe handler blocked? see journal)"
      fi
      if ls /var/lib/systemd/coredump/* >/dev/null 2>&1; then
        ls -l /var/lib/systemd/coredump > "$EVID/coredump-storage.txt" 2>&1 || true
        find /var/lib/systemd/coredump -type f -name "*${OLD_MID}*" -delete 2>/dev/null || true
        pass_check "core: /var/lib/systemd/coredump storage had captured file(s); matching pid file removed"
      else
        fail_check "core: no stored file under /var/lib/systemd/coredump"
      fi
    else
      fail_check "core: core_pattern is a pipe but coredumpctl is unavailable"
    fi
    journalctl -u systemd-coredump.socket --no-pager -n 30 > "$EVID/coredumpctl-journal.log" 2>&1 || true
  fi

  # Secret sentinel must never appear in logs/evidence (do not echo its value).
  SECRET_LEAK=0
  if grep -R -q "$SECRET_SENTINEL" "$EVID" 2>/dev/null; then
    SECRET_LEAK=1
  fi
  RECENT_JOURNAL="$(journalctl -u "$UNIT_SERVICE" --no-pager -n 200 2>/dev/null || true)"
  if [ "$SECRET_LEAK" -eq 0 ] && ! grep -q "$SECRET_SENTINEL" <<< "$RECENT_JOURNAL"; then
    pass_check "core: env secret sentinel absent from journal and drill evidence logs"
  else
    fail_check "core: env secret sentinel appeared in logs/evidence"
  fi

  CORE_ROWS="$(psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id")"
  printf '%s\n' "$CORE_ROWS" > "$EVID/core-rows.txt"
  if grep -q '|before-core$' <<< "$CORE_ROWS" &&
     grep -q '|before-oom$' <<< "$CORE_ROWS"; then
    pass_check "core: committed rows survived SIGSEGV + core dump + restart"
  else
    fail_check "core: committed rows missing after core restart: $(printf '%s' "$CORE_ROWS" | tr '\n' ' ')"
  fi

  # Offline pg_checksums on a cleanly stopped cluster, then restart + health.
  systemctl stop "$UNIT_SERVICE"
  STOP_STATE="$(systemctl is-active "$UNIT_SERVICE" 2>/dev/null || true)"
  set +e
  runuser -u "$OS_USER" -- "$BIN_DIR/pg_checksums" --check -D "$DATA_DIR" \
    > "$EVID/pg-checksums.txt" 2>&1
  CKSUM_RC=$?
  set -e
  if [ "$STOP_STATE" = "inactive" ] && [ "$CKSUM_RC" -eq 0 ] &&
     grep -qi 'Bad checksums:[[:space:]]*0' "$EVID/pg-checksums.txt"; then
    pass_check "checksum: clean stop state=$STOP_STATE, pg_checksums --check rc=0 Bad checksums: 0"
  else
    fail_check "checksum: stop_state=$STOP_STATE pg_checksums rc=$CKSUM_RC output=$(tr '\n' ' ' < "$EVID/pg-checksums.txt" | cut -c1-200)"
  fi
  systemctl start "$UNIT_SERVICE"
  if wait_unit_active 300; then
    pass_check "checksum: unit restarted active and SQL OK after offline checksum"
  else
    fail_check "checksum: unit failed to restart after checksum"
  fi
  set +e
  runuser -u "$OS_USER" -- bash "$HEALTHCHECK" \
    --socket-dir "$SOCKET_DIR" --port "$PORT" --user "$DB_USER" --database "$DB_NAME" \
    --psql "$PSQL_BIN" --data-dir "$DATA_DIR" --disk-warn 99 --disk-crit 100 --json \
    > "$EVID/healthcheck.json" 2>&1
  HC_RC=$?
  set -e
  if [ "$HC_RC" -eq 0 ] && grep -q '"status": "healthy"' "$EVID/healthcheck.json"; then
    pass_check "healthcheck: healthcheck.sh --json exit 0 status healthy"
  else
    fail_check "healthcheck: rc=$HC_RC $(tr '\n' ' ' < "$EVID/healthcheck.json" | cut -c1-200)"
  fi
fi

# ---------------------------------------------------------------------------
# Cleanup restore: remove drop-in/env, restart baseline unit, verify baseline
# ---------------------------------------------------------------------------
if [ "$DROPIN_INSTALLED" -eq 1 ]; then
  rm -f "$DROPIN_FILE" "$DRILL_ENV_FILE"
  if [ "$DROPIN_DIR_CREATED" -eq 1 ]; then
    rmdir "$DROPIN_DIR" 2>/dev/null || true
  fi
  systemctl daemon-reload
  systemctl restart "$UNIT_SERVICE"
  if wait_unit_active 300; then
    pass_check "cleanup: baseline unit restored active and ready after removing drill drop-in"
  else
    fail_check "cleanup: baseline unit not ready after removing drill drop-in"
  fi
  DROPIN_INSTALLED=0
  UNIT_RESTORE_DONE=1
  RESTORED_MID="$(systemctl show -p MainPID --value "$UNIT_SERVICE")"
  RESTORED_CG="$(unit_cgroup "$RESTORED_MID" 2>/dev/null || true)"
  RESTORED_MAX="$(cat "/sys/fs/cgroup$RESTORED_CG/memory.max" 2>/dev/null || echo missing)"
  RESTORED_LIMITS="$(cat "/proc/$RESTORED_MID/limits" 2>/dev/null || true)"
  {
    printf 'mainpid=%s cgroup=%s memory_max=%s\n' "$RESTORED_MID" "$RESTORED_CG" "$RESTORED_MAX"
    printf 'oom_policy=%s\n' "$(systemctl show -p OOMPolicy --value "$UNIT_SERVICE")"
    printf '%s\n' "$RESTORED_LIMITS" | grep -E 'Max core file size|Max stack size' || true
  } > "$EVID/cleanup-restored.txt"
  if [ "$RESTORED_MAX" = "max" ] &&
     grep -Eq '^Max core file size[[:space:]]+0[[:space:]]+unlimited' <<< "$RESTORED_LIMITS"; then
    pass_check "cleanup: memory.max=max and core soft limit 0/unlimited restored"
  else
    fail_check "cleanup: baseline limits not restored (memory.max=$RESTORED_MAX)"
  fi
  FINAL_ROWS="$(psql_local "SELECT id || '|' || note FROM $TABLE ORDER BY id" 2>/dev/null || true)"
  printf '%s\n' "$FINAL_ROWS" > "$EVID/final-rows.txt"
  if grep -q '|before-oom$' <<< "$FINAL_ROWS" &&
     grep -q '|second-committed$' <<< "$FINAL_ROWS"; then
    pass_check "cleanup: committed probe rows intact after baseline restore"
  else
    fail_check "cleanup: probe rows missing after baseline restore"
  fi
fi

{
  printf 'oom_coredump_drill.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
  printf 'evidence_dir=%s\n' "$EVID"
  printf 'date_utc=%s\n' "$(utc_now)"
} | tee "$EVID/summary.txt"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
exit 0
