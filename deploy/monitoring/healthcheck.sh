#!/usr/bin/env bash
# pgrust healthcheck.sh - dependency-light liveness/readiness probe for pgrust.
#
# Checks:
#   * process exists (PID file or pgrep by PGDATA/process name)
#   * Unix socket exists, or TCP listener accepts a connection
#   * simple SQL query succeeds through a configured psql client
#   * data directory is writable; filesystem/inode usage against thresholds
#   * optional: replication lag / standby WAL receiver state
#   * optional: WAL archiver latest-failure check
#   * optional: TLS certificate expiry via openssl (no network call)
#
# Exit codes:
#   0  healthy
#   1  degraded  (at least one warning, no critical failure)
#   2  unhealthy (at least one critical failure)
#   3  usage/config error in the healthcheck invocation itself
#
# Secrets: the script never prints PGPASSWORD or password=... values. It passes
# the password only through the environment inherited by psql (.pgpass or
# PGPASSWORD); use a dedicated monitoring role or peer auth over the socket.
#
# Compatible with bash 3.2+ (macOS and Linux). Requires bash plus standard
# POSIX tools (awk, sed, df, ps, mktemp) and a psql client. Optional checks
# need nc or bash /dev/tcp (TCP preflight), timeout/gtimeout (hard timeout),
# openssl (--ssl-cert). See docs/runbooks/observability.md.

set -euo pipefail

PROG="${0##*/}"

EXIT_HEALTHY=0
EXIT_DEGRADED=1
EXIT_UNHEALTHY=2
EXIT_USAGE=3

# ---------------------------------------------------------------------------
# Defaults (environment overrides in parentheses; flags override both)
# ---------------------------------------------------------------------------
DATA_DIR="${PGDATA:-/var/lib/pgrust}"
SOCKET_DIR="${PGRUST_SOCKET_DIR:-/run/pgrust}"
TCP_HOST=""
PORT="${PGPORT:-5432}"
DB_USER="${PGUSER:-postgres}"
DATABASE="${PGDATABASE:-postgres}"
PSQL_BIN="${PGRUST_PSQL:-}"
PID_FILE="${PGRUST_PID_FILE:-}"
PROCESS_NAME="${PGRUST_PROCESS_NAME:-postgres}"
DISK_WARN=80
DISK_CRIT=90
CONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-3}"
SQL_TIMEOUT_MS="${PGRUST_HEALTHCHECK_SQL_TIMEOUT_MS:-5000}"
BRIEF=0
JSON=0
CHECK_REPLICATION=0
LAG_WARN="${PGRUST_LAG_WARN_SECONDS:-30}"
LAG_CRIT="${PGRUST_LAG_CRIT_SECONDS:-300}"
CHECK_ARCHIVER=0
SSL_CERT=""
CERT_WARN_DAYS=30
CERT_CRIT_DAYS=7

CHECK_NAMES=()
CHECK_STATUS=()
CHECK_DETAIL=()
WARN_COUNT=0
CRIT_COUNT=0

SQL_RC=0
SQL_OUT=""
SQL_OK=0
PSQL_HOST=""
TIMEOUT_BIN=""
PSQL_HAS_NO_PASSWORD_FLAG=1
WRITE_TEST_FILE=""

usage() {
  cat <<'EOF'
Usage: healthcheck.sh [options]

Dependency-light health check for a pgrust deployment. Prints one check per
line (default), a single status line (--brief), or JSON (--json). Secrets are
never printed.

Connection options:
  --socket-dir DIR         Unix socket directory to check (default $PGRUST_SOCKET_DIR
                           or /run/pgrust). Uses DIR/.s.PGSQL.PORT.
  --tcp-host HOST          Check and connect over TCP to HOST instead of the
                           Unix socket.
  --port PORT              Server port (default $PGPORT or 5432).
  --user USER              Database user for psql (default $PGUSER or postgres).
  --database DB            Database for psql (default $PGDATABASE or postgres).
  --psql PATH              psql client to run (default $PGRUST_PSQL, psql in
                           PATH, then /opt/pgrust/bin/psql). Passwords come
                           only from the environment/.pgpass (stock psql gets
                           -w/no-password; pgrust's psql port never prompts;
                           never from argv).
  --connect-timeout SEC    Connection/command timeout seconds (default
                           $PGCONNECT_TIMEOUT or 3; SQL statement_timeout is
                           passed through PGOPTIONS).

Local checks:
  --data-dir DIR           PGDATA to check for writability and disk usage
                           (default $PGDATA or /var/lib/pgrust).
  --pid-file FILE          PID file to check (default $PGRUST_PID_FILE if set).
                           Without it, pgrep looks for "postgres -D PGDATA"
                           then a process named postgres.
  --process-name NAME      Process name for pgrep fallback (default postgres).
  --disk-warn PCT          Disk/inode warning threshold percent (default 80).
  --disk-crit PCT          Disk/inode critical threshold percent (default 90).

Optional probes:
  --check-replication      Query pg_is_in_recovery()/pg_stat_replication (or
                           pg_stat_wal_receiver on a standby). Requires the
                           monitoring role to see replication stats.
  --lag-warn SEC           Replication replay lag warning threshold (default 30).
  --lag-crit SEC           Replication replay lag critical threshold (default 300).
  --check-archiver         Warn when pg_stat_archiver's latest attempt failed
                           and archive_mode is enabled.
  --ssl-cert FILE          Check PEM certificate expiry using openssl. Uses
                           openssl x509 -checkend; no network call.
  --cert-warn-days DAYS    Certificate warning threshold (default 30).
  --cert-crit-days DAYS    Certificate critical threshold (default 7).

Output:
  --brief                  Single-line summary: "healthy ..." / "degraded ...".
  --json                   Machine-readable JSON on stdout (mutually exclusive
                           with --brief). Exit code still carries the status.
  -h, --help               Show this help and exit 0.

Exit codes:
  0 healthy   all checks ok (skip is not a failure)
  1 degraded  at least one warning, no critical failure
  2 unhealthy at least one critical failure
  3 usage/config error in the healthcheck invocation

Notes:
  * Run as the postgres service account (or a monitoring account) so the
    data-directory write test and socket permissions reflect reality.
  * The write test creates and removes one temporary file
    .pgrust-healthcheck.XXXXXX in PGDATA.
  * Use a dedicated read-only role with pg_read_all_stats (or peer auth as
    postgres) for health checks; optional views may error without privileges
    and are reported as warnings only when the probe is enabled.
  * TCP preflight uses nc or bash /dev/tcp; the SQL check is authoritative if
    neither transport is available. Unix-socket mode checks the socket file
    and relies on psql for accept/auth.
EOF
}

usage_error() {
  printf '%s: %s\n' "$PROG" "$1" >&2
  printf "Try '%s --help'.\n" "$PROG" >&2
  exit "$EXIT_USAGE"
}

is_uint() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

need_arg() {
  if [[ $2 -lt 2 ]]; then
    usage_error "$1 requires a value"
  fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit "$EXIT_HEALTHY"
      ;;
    --brief)
      BRIEF=1
      shift
      ;;
    --json)
      JSON=1
      shift
      ;;
    --check-replication)
      CHECK_REPLICATION=1
      shift
      ;;
    --check-archiver)
      CHECK_ARCHIVER=1
      shift
      ;;
    --socket-dir)
      need_arg "$1" "$#"
      SOCKET_DIR="$2"
      shift 2
      ;;
    --socket-dir=*)
      SOCKET_DIR="${1#*=}"
      shift
      ;;
    --tcp-host)
      need_arg "$1" "$#"
      TCP_HOST="$2"
      shift 2
      ;;
    --tcp-host=*)
      TCP_HOST="${1#*=}"
      shift
      ;;
    --port)
      need_arg "$1" "$#"
      PORT="$2"
      shift 2
      ;;
    --port=*)
      PORT="${1#*=}"
      shift
      ;;
    --user)
      need_arg "$1" "$#"
      DB_USER="$2"
      shift 2
      ;;
    --user=*)
      DB_USER="${1#*=}"
      shift
      ;;
    --database)
      need_arg "$1" "$#"
      DATABASE="$2"
      shift 2
      ;;
    --database=*)
      DATABASE="${1#*=}"
      shift
      ;;
    --psql)
      need_arg "$1" "$#"
      PSQL_BIN="$2"
      shift 2
      ;;
    --psql=*)
      PSQL_BIN="${1#*=}"
      shift
      ;;
    --connect-timeout)
      need_arg "$1" "$#"
      CONNECT_TIMEOUT="$2"
      shift 2
      ;;
    --connect-timeout=*)
      CONNECT_TIMEOUT="${1#*=}"
      shift
      ;;
    --data-dir)
      need_arg "$1" "$#"
      DATA_DIR="$2"
      shift 2
      ;;
    --data-dir=*)
      DATA_DIR="${1#*=}"
      shift
      ;;
    --pid-file)
      need_arg "$1" "$#"
      PID_FILE="$2"
      shift 2
      ;;
    --pid-file=*)
      PID_FILE="${1#*=}"
      shift
      ;;
    --process-name)
      need_arg "$1" "$#"
      PROCESS_NAME="$2"
      shift 2
      ;;
    --process-name=*)
      PROCESS_NAME="${1#*=}"
      shift
      ;;
    --disk-warn)
      need_arg "$1" "$#"
      DISK_WARN="$2"
      shift 2
      ;;
    --disk-warn=*)
      DISK_WARN="${1#*=}"
      shift
      ;;
    --disk-crit)
      need_arg "$1" "$#"
      DISK_CRIT="$2"
      shift 2
      ;;
    --disk-crit=*)
      DISK_CRIT="${1#*=}"
      shift
      ;;
    --lag-warn)
      need_arg "$1" "$#"
      LAG_WARN="$2"
      shift 2
      ;;
    --lag-warn=*)
      LAG_WARN="${1#*=}"
      shift
      ;;
    --lag-crit)
      need_arg "$1" "$#"
      LAG_CRIT="$2"
      shift 2
      ;;
    --lag-crit=*)
      LAG_CRIT="${1#*=}"
      shift
      ;;
    --ssl-cert)
      need_arg "$1" "$#"
      SSL_CERT="$2"
      shift 2
      ;;
    --ssl-cert=*)
      SSL_CERT="${1#*=}"
      shift
      ;;
    --cert-warn-days)
      need_arg "$1" "$#"
      CERT_WARN_DAYS="$2"
      shift 2
      ;;
    --cert-warn-days=*)
      CERT_WARN_DAYS="${1#*=}"
      shift
      ;;
    --cert-crit-days)
      need_arg "$1" "$#"
      CERT_CRIT_DAYS="$2"
      shift 2
      ;;
    --cert-crit-days=*)
      CERT_CRIT_DAYS="${1#*=}"
      shift
      ;;
    --)
      shift
      if [[ $# -gt 0 ]]; then
        usage_error "unexpected argument: $1"
      fi
      ;;
    *)
      usage_error "unknown option: $1"
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Argument validation
# ---------------------------------------------------------------------------
if [[ "$BRIEF" -eq 1 && "$JSON" -eq 1 ]]; then
  usage_error "--brief and --json are mutually exclusive"
fi
if [[ -z "$DATA_DIR" ]]; then
  usage_error "--data-dir must not be empty"
fi
if [[ -z "$TCP_HOST" && -z "$SOCKET_DIR" ]]; then
  usage_error "either --tcp-host or --socket-dir must be set"
fi
if ! is_uint "$PORT" || [[ "$PORT" -lt 1 || "$PORT" -gt 65535 ]]; then
  usage_error "invalid --port: $PORT"
fi
if [[ -z "$DB_USER" || -z "$DATABASE" ]]; then
  usage_error "--user and --database must not be empty"
fi
if ! is_uint "$CONNECT_TIMEOUT" || [[ "$CONNECT_TIMEOUT" -lt 1 || "$CONNECT_TIMEOUT" -gt 120 ]]; then
  usage_error "invalid --connect-timeout: $CONNECT_TIMEOUT"
fi
if ! is_uint "$SQL_TIMEOUT_MS" || [[ "$SQL_TIMEOUT_MS" -lt 100 ]]; then
  usage_error "invalid PGRUST_HEALTHCHECK_SQL_TIMEOUT_MS: $SQL_TIMEOUT_MS"
fi
if ! is_uint "$DISK_WARN" || [[ "$DISK_WARN" -lt 1 || "$DISK_WARN" -gt 100 ]]; then
  usage_error "invalid --disk-warn threshold: $DISK_WARN"
fi
if ! is_uint "$DISK_CRIT" || [[ "$DISK_CRIT" -lt 1 || "$DISK_CRIT" -gt 100 ]]; then
  usage_error "invalid --disk-crit threshold: $DISK_CRIT"
fi
if [[ "$DISK_WARN" -ge "$DISK_CRIT" ]]; then
  usage_error "--disk-warn ($DISK_WARN) must be less than --disk-crit ($DISK_CRIT)"
fi
if ! is_uint "$LAG_WARN" || ! is_uint "$LAG_CRIT" || [[ "$LAG_WARN" -gt "$LAG_CRIT" ]]; then
  usage_error "--lag-warn ($LAG_WARN) must be an integer <= --lag-crit ($LAG_CRIT)"
fi
if ! is_uint "$CERT_WARN_DAYS" || ! is_uint "$CERT_CRIT_DAYS" || [[ "$CERT_CRIT_DAYS" -gt "$CERT_WARN_DAYS" ]]; then
  usage_error "--cert-crit-days ($CERT_CRIT_DAYS) must be an integer <= --cert-warn-days ($CERT_WARN_DAYS)"
fi

if [[ -n "$TCP_HOST" ]]; then
  PSQL_HOST="$TCP_HOST"
else
  PSQL_HOST="$SOCKET_DIR"
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# shellcheck disable=SC2329  # invoked indirectly by the EXIT trap below
cleanup() {
  if [[ -n "$WRITE_TEST_FILE" && -e "$WRITE_TEST_FILE" ]]; then
    rm -f "$WRITE_TEST_FILE" 2>/dev/null || true
  fi
}
trap cleanup EXIT

add_check() {
  local name="$1" status="$2" detail="$3"
  CHECK_NAMES+=("$name")
  CHECK_STATUS+=("$status")
  CHECK_DETAIL+=("$detail")
  case "$status" in
    warn) WARN_COUNT=$((WARN_COUNT + 1)) ;;
    crit) CRIT_COUNT=$((CRIT_COUNT + 1)) ;;
  esac
}

sanitize() {
  local s="${1:-}"
  s=$(printf '%s' "$s" | tr '\r\n\t' '   ')
  s=$(printf '%s' "$s" | sed -E 's/(password|PGPASSWORD|sslpassword)=[^[:space:]]+/\1=***/Ig; s#://[^/@[:space:]]+:[^/@[:space:]]+@#://***@#g')
  s=$(printf '%s' "$s" | tr -s ' ')
  s="${s# }"
  s="${s% }"
  if [[ "${#s}" -gt 240 ]]; then
    s="${s:0:240}..."
  fi
  printf '%s' "$s"
}

first_line() {
  printf '%s' "${1:-}" | tr -d '\r' | awk 'NF { print; exit }'
}

json_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

resolve_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_BIN=$(command -v timeout)
  elif command -v gtimeout >/dev/null 2>&1; then
    TIMEOUT_BIN=$(command -v gtimeout)
  else
    TIMEOUT_BIN=""
  fi
}

resolve_psql() {
  if [[ -n "$PSQL_BIN" ]]; then
    if [[ "$PSQL_BIN" == */* ]]; then
      if [[ -x "$PSQL_BIN" ]]; then
        return 0
      fi
      return 1
    fi
    local resolved
    resolved=$(command -v -- "$PSQL_BIN" 2>/dev/null || true)
    if [[ -n "$resolved" ]]; then
      PSQL_BIN="$resolved"
      return 0
    fi
    return 1
  fi
  if command -v psql >/dev/null 2>&1; then
    PSQL_BIN=$(command -v psql)
    return 0
  fi
  if [[ -x /opt/pgrust/bin/psql ]]; then
    PSQL_BIN=/opt/pgrust/bin/psql
    return 0
  fi
  return 1
}

discover_psql_flavor() {
  # pgrust's own psql port does not accept stock psql's -w flag and never
  # prompts for a password (it uses PGPASSWORD only). Stock psql gets -w so a
  # non-interactive health check can never block on a password prompt.
  local v
  v=$("$PSQL_BIN" --version 2>/dev/null || true)
  case "$v" in
    *pgrust*) PSQL_HAS_NO_PASSWORD_FLAG=0 ;;
    *) PSQL_HAS_NO_PASSWORD_FLAG=1 ;;
  esac
}

run_sql() {
  local sql="$1" out rc=0 pgopts
  pgopts="-c statement_timeout=${SQL_TIMEOUT_MS}"
  if [[ -n "${PGOPTIONS:-}" ]]; then
    pgopts="${PGOPTIONS} ${pgopts}"
  fi
  local -a cmd
  cmd=("$PSQL_BIN" -X -q -A -t -v ON_ERROR_STOP=1)
  if [[ "$PSQL_HAS_NO_PASSWORD_FLAG" -eq 1 ]]; then
    cmd+=(-w)
  fi
  cmd+=(-h "$PSQL_HOST" -p "$PORT" -U "$DB_USER" -d "$DATABASE" -c "$sql")
  set +e
  if [[ -n "$TIMEOUT_BIN" ]]; then
    out=$(PGCONNECT_TIMEOUT="$CONNECT_TIMEOUT" PGAPPNAME="pgrust-healthcheck" PGOPTIONS="$pgopts" "$TIMEOUT_BIN" "$((CONNECT_TIMEOUT + 5))" "${cmd[@]}" </dev/null 2>&1)
    rc=$?
  else
    out=$(PGCONNECT_TIMEOUT="$CONNECT_TIMEOUT" PGAPPNAME="pgrust-healthcheck" PGOPTIONS="$pgopts" "${cmd[@]}" </dev/null 2>&1)
    rc=$?
  fi
  set -e
  SQL_RC=$rc
  SQL_OUT=$out
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
process_pid_usable() {
  local candidate="$1" stat comm
  if ! kill -0 "$candidate" 2>/dev/null; then
    return 1
  fi
  if command -v ps >/dev/null 2>&1; then
    stat=$(ps -p "$candidate" -o stat= 2>/dev/null || true)
    case "$stat" in
      Z*) return 1 ;;
    esac
    comm=$(ps -p "$candidate" -o comm= 2>/dev/null || true)
    comm="${comm##*/}"
    comm=$(printf '%s' "$comm" | tr -d '[:space:]')
    if [[ -n "$comm" && "$comm" != "$PROCESS_NAME" ]]; then
      return 1
    fi
  fi
  return 0
}

check_process() {
  local pid="" detail=""
  if [[ -n "$PID_FILE" ]]; then
    if [[ ! -r "$PID_FILE" ]]; then
      add_check process crit "pid file $PID_FILE is not readable"
      return
    fi
    pid=$(tr -dc '0-9' < "$PID_FILE" 2>/dev/null || true)
    if ! is_uint "$pid"; then
      add_check process crit "pid file $PID_FILE has no numeric pid"
      return
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      add_check process crit "pid $pid from $PID_FILE is not running"
      return
    fi
    if command -v ps >/dev/null 2>&1; then
      local stat
      stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
      case "$stat" in
        Z*) add_check process crit "pid $pid from $PID_FILE is a zombie"; return ;;
      esac
    fi
    detail="pid $pid alive (from $PID_FILE)"
    add_check process ok "$detail"
    return
  fi

  if command -v pgrep >/dev/null 2>&1; then
    # A launcher/wrapper (su, env, a shell) may include "-D PGDATA" in its
    # command line yet be owned by another user; pick the first matching
    # accessible non-zombie process whose comm matches PROCESS_NAME instead of
    # blindly taking pgrep's first hit (which can fail kill -0 with EPERM).
    local candidates="" candidate=""
    if [[ -n "$DATA_DIR" ]]; then
      candidates=$(pgrep -f -- "-D ${DATA_DIR}" 2>/dev/null || true)
    fi
    candidates="${candidates} $(pgrep -x "$PROCESS_NAME" 2>/dev/null || true)"
    for candidate in $candidates; do
      if process_pid_usable "$candidate"; then
        pid="$candidate"
        break
      fi
    done
  else
    pid=$(ps -eo pid=,args= 2>/dev/null | awk -v d="$DATA_DIR" -v n="$PROCESS_NAME" 'index($0, "-D " d) && index($0, n) { print $1; exit }' || true)
  fi
  if [[ -z "$pid" ]]; then
    add_check process crit "no running $PROCESS_NAME process found (set --pid-file for systemd/supervisor deployments)"
    return
  fi
  if kill -0 "$pid" 2>/dev/null; then
    add_check process ok "pid $pid alive ($PROCESS_NAME)"
  else
    add_check process crit "pid $pid is not running"
  fi
}

tcp_connect_check() {
  local err="" rc=0
  if command -v nc >/dev/null 2>&1; then
    if nc -z -w "$CONNECT_TIMEOUT" "$TCP_HOST" "$PORT" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  set +e
  if [[ -n "$TIMEOUT_BIN" ]]; then
    err=$("$TIMEOUT_BIN" "$((CONNECT_TIMEOUT + 1))" bash -c 'exec 3<>/dev/tcp/${1}/${2}' _ "$TCP_HOST" "$PORT" 2>&1)
    rc=$?
  else
    err=$(bash -c 'exec 3<>/dev/tcp/${1}/${2}' _ "$TCP_HOST" "$PORT" 2>&1)
    rc=$?
  fi
  set -e
  if [[ "$rc" -eq 0 ]]; then
    return 0
  fi
  case "$err" in
    *"No such file or directory"*)
      return 2
      ;;
    *)
      return 1
      ;;
  esac
}

check_transport() {
  if [[ -n "$TCP_HOST" ]]; then
    local rc=0
    tcp_connect_check || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      add_check transport ok "tcp $TCP_HOST:$PORT accepted connection"
    elif [[ "$rc" -eq 2 ]]; then
      add_check transport skip "nc unavailable and bash /dev/tcp unsupported; TCP preflight skipped (SQL check is authoritative)"
    else
      add_check transport crit "tcp $TCP_HOST:$PORT did not accept a connection"
    fi
    return
  fi
  local sock="$SOCKET_DIR/.s.PGSQL.$PORT"
  if [[ -S "$sock" ]]; then
    add_check transport ok "unix socket $sock exists"
  else
    add_check transport crit "unix socket $sock is missing or not a socket"
  fi
}

check_sql() {
  if ! resolve_psql; then
    add_check sql crit "no psql client found (use --psql PATH, PGRUST_PSQL, psql in PATH, or /opt/pgrust/bin/psql)"
    return 1
  fi
  discover_psql_flavor
  run_sql "SELECT 1"
  local line
  line=$(first_line "$SQL_OUT")
  if [[ "$SQL_RC" -ne 0 ]]; then
    add_check sql crit "SELECT 1 failed (rc=$SQL_RC): $(sanitize "$line")"
    return 1
  fi
  local trimmed
  trimmed=$(printf '%s' "$SQL_OUT" | tr -d '[:space:]')
  if [[ "$trimmed" != "1" ]]; then
    add_check sql crit "SELECT 1 returned unexpected output: $(sanitize "$line")"
    return 1
  fi
  if [[ -n "$TCP_HOST" ]]; then
    add_check sql ok "SELECT 1 succeeded via tcp $TCP_HOST:$PORT as $DB_USER/$DATABASE"
  else
    add_check sql ok "SELECT 1 succeeded via unix socket $SOCKET_DIR as $DB_USER/$DATABASE"
  fi
  return 0
}

check_data_dir() {
  if [[ ! -d "$DATA_DIR" ]]; then
    add_check data_dir crit "data directory $DATA_DIR does not exist or is not a directory"
    return
  fi
  if [[ ! -w "$DATA_DIR" ]]; then
    add_check data_dir crit "data directory $DATA_DIR is not writable by uid $(id -u)"
    return
  fi
  local tmp=""
  if ! tmp=$(mktemp "$DATA_DIR/.pgrust-healthcheck.XXXXXX" 2>/dev/null); then
    add_check data_dir crit "data directory $DATA_DIR is not writable (mktemp failed)"
    return
  fi
  WRITE_TEST_FILE="$tmp"
  if printf 'ok\n' > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    WRITE_TEST_FILE=""
    local detail="data directory $DATA_DIR writable"
    if [[ "$(id -u)" -eq 0 ]]; then
      detail="$detail (checked as root; run as postgres for an authoritative write test)"
    fi
    add_check data_dir ok "$detail"
  else
    rm -f "$tmp" 2>/dev/null || true
    WRITE_TEST_FILE=""
    add_check data_dir crit "data directory $DATA_DIR write test failed"
  fi
}

usage_level() {
  local pct="$1" warn="$2" crit="$3"
  awk -v p="$pct" -v w="$warn" -v c="$crit" 'BEGIN { if (p >= c) print "crit"; else if (p >= w) print "warn"; else print "ok" }'
}

check_disk_blocks() {
  local line="" pct="" avail="" total="" level="" detail=""
  line=$(df -P -k "$DATA_DIR" 2>/dev/null | awk 'NR==2 { print $5, $4, $2 }' || true)
  if [[ -z "$line" ]]; then
    add_check disk_used crit "df -P -k failed for $DATA_DIR"
    return
  fi
  read -r pct avail total <<< "$line"
  pct="${pct%\%}"
  if ! is_uint "$pct"; then
    add_check disk_used crit "could not parse df output for $DATA_DIR: $(sanitize "$line")"
    return
  fi
  level=$(usage_level "$pct" "$DISK_WARN" "$DISK_CRIT")
  detail="filesystem ${pct}% used (${avail} KiB available of ${total} KiB; thresholds ${DISK_WARN}%/${DISK_CRIT}%)"
  case "$level" in
    crit) add_check disk_used crit "$detail" ;;
    warn) add_check disk_used warn "$detail" ;;
    *) add_check disk_used ok "$detail" ;;
  esac
}

check_disk_inodes() {
  local line="" pct="" avail="" total="" level="" detail=""
  line=$(df -P -k -i "$DATA_DIR" 2>/dev/null | awk 'NR==2 { print $5, $4, $2 }' || true)
  if [[ -z "$line" ]]; then
    add_check disk_inodes skip "df -i unavailable for $DATA_DIR"
    return
  fi
  read -r pct avail total <<< "$line"
  pct="${pct%\%}"
  if ! is_uint "$pct"; then
    add_check disk_inodes skip "inode usage not reported for $DATA_DIR"
    return
  fi
  level=$(usage_level "$pct" "$DISK_WARN" "$DISK_CRIT")
  detail="inodes ${pct}% used (${avail} free of ${total}; thresholds ${DISK_WARN}%/${DISK_CRIT}%)"
  case "$level" in
    crit) add_check disk_inodes crit "$detail" ;;
    warn) add_check disk_inodes warn "$detail" ;;
    *) add_check disk_inodes ok "$detail" ;;
  esac
}

check_replication() {
  if [[ "$SQL_OK" -ne 1 ]]; then
    add_check replication skip "SQL check failed; replication probe skipped"
    return
  fi
  run_sql "SELECT pg_is_in_recovery()"
  if [[ "$SQL_RC" -ne 0 ]]; then
    add_check replication warn "pg_is_in_recovery probe failed: $(sanitize "$(first_line "$SQL_OUT")")"
    return
  fi
  local recovery
  recovery=$(printf '%s' "$SQL_OUT" | tr -d '[:space:]')
  case "$recovery" in
    t|true|on|yes|1)
      run_sql "SELECT COALESCE((SELECT status FROM pg_stat_wal_receiver LIMIT 1), 'none')"
      if [[ "$SQL_RC" -ne 0 ]]; then
        add_check replication warn "pg_stat_wal_receiver probe failed: $(sanitize "$(first_line "$SQL_OUT")")"
        return
      fi
      local status
      status=$(first_line "$SQL_OUT" | tr -d '[:space:]')
      if [[ "$status" == "streaming" ]]; then
        add_check replication ok "standby: WAL receiver streaming"
      else
        add_check replication warn "standby: WAL receiver status=${status:-none} (expected streaming)"
      fi
      ;;
    f|false|off|no|0)
      run_sql "SELECT COUNT(*), COALESCE(MAX(EXTRACT(EPOCH FROM replay_lag)), 0) FROM pg_stat_replication"
      if [[ "$SQL_RC" -ne 0 ]]; then
        add_check replication warn "pg_stat_replication probe failed: $(sanitize "$(first_line "$SQL_OUT")")"
        return
      fi
      local line count lag level
      line=$(first_line "$SQL_OUT")
      if [[ -z "$line" ]]; then
        add_check replication warn "pg_stat_replication returned no parseable row"
        return
      fi
      IFS='|' read -r count lag <<< "$line"
      if ! is_uint "$count"; then
        add_check replication warn "could not parse pg_stat_replication row: $(sanitize "$line")"
        return
      fi
      if [[ "$count" -eq 0 ]]; then
        add_check replication ok "primary: no standbys connected (pg_stat_replication empty)"
        return
      fi
      if ! awk -v v="$lag" 'BEGIN { exit !(v ~ /^[0-9]+([.][0-9]+)?$/) }'; then
        add_check replication warn "could not parse replication lag value: $(sanitize "$lag")"
        return
      fi
      level=$(awk -v l="$lag" -v w="$LAG_WARN" -v c="$LAG_CRIT" 'BEGIN { if (l >= c) print "crit"; else if (l >= w) print "warn"; else print "ok" }')
      case "$level" in
        crit)
          add_check replication crit "standbys=$count max replay lag=${lag}s (critical >= ${LAG_CRIT}s)"
          ;;
        warn)
          add_check replication warn "standbys=$count max replay lag=${lag}s (warning >= ${LAG_WARN}s)"
          ;;
        *)
          add_check replication ok "standbys=$count max replay lag=${lag}s"
          ;;
      esac
      ;;
    *)
      add_check replication warn "unexpected pg_is_in_recovery result: $(sanitize "$recovery")"
      ;;
  esac
}

check_archiver() {
  if [[ "$SQL_OK" -ne 1 ]]; then
    add_check archiver skip "SQL check failed; archiver probe skipped"
    return
  fi
  run_sql "SELECT current_setting('archive_mode'), COALESCE(failed_count, 0), CASE WHEN last_failed_time IS NOT NULL AND (last_archived_time IS NULL OR last_failed_time > last_archived_time) THEN 1 ELSE 0 END FROM pg_stat_archiver"
  if [[ "$SQL_RC" -ne 0 ]]; then
    add_check archiver warn "pg_stat_archiver probe failed: $(sanitize "$(first_line "$SQL_OUT")")"
    return
  fi
  local line mode failed latest_fail
  line=$(first_line "$SQL_OUT")
  if [[ -z "$line" ]]; then
    add_check archiver warn "pg_stat_archiver returned no row"
    return
  fi
  IFS='|' read -r mode failed latest_fail <<< "$line"
  mode=$(printf '%s' "$mode" | tr -d '[:space:]')
  failed=$(printf '%s' "$failed" | tr -d '[:space:]')
  latest_fail=$(printf '%s' "$latest_fail" | tr -d '[:space:]')
  if [[ "$mode" == "off" || "$mode" == "" ]]; then
    add_check archiver skip "archive_mode=${mode:-unknown}; archiver not configured"
    return
  fi
  if [[ "$latest_fail" == "1" || "$latest_fail" == "t" || "$latest_fail" == "true" ]]; then
    add_check archiver warn "archive_mode=$mode: latest WAL archive attempt failed (failed_count=${failed:-?})"
  else
    add_check archiver ok "archive_mode=$mode: latest archive attempt ok (failed_count=${failed:-?} since stats reset)"
  fi
}

check_ssl_cert() {
  local file="$SSL_CERT"
  if [[ -z "$file" ]]; then
    return
  fi
  if [[ ! -r "$file" ]]; then
    add_check ssl_cert crit "certificate file $file is not readable"
    return
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    add_check ssl_cert warn "openssl not available; cannot check certificate expiry for $file"
    return
  fi
  if openssl x509 -in "$file" -noout -checkend $((CERT_CRIT_DAYS * 86400)) >/dev/null 2>&1; then
    if openssl x509 -in "$file" -noout -checkend $((CERT_WARN_DAYS * 86400)) >/dev/null 2>&1; then
      add_check ssl_cert ok "certificate $file valid for at least ${CERT_WARN_DAYS} days"
    else
      add_check ssl_cert warn "certificate $file expires within ${CERT_WARN_DAYS} days"
    fi
  else
    if openssl x509 -in "$file" -noout -checkend 0 >/dev/null 2>&1; then
      add_check ssl_cert crit "certificate $file expires within ${CERT_CRIT_DAYS} days"
    else
      add_check ssl_cert crit "certificate $file is expired or not a readable PEM certificate"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
print_human() {
  local overall="$1" code="$2" i n="${#CHECK_NAMES[@]}" label
  for ((i = 0; i < n; i++)); do
    label=$(printf '%s' "${CHECK_STATUS[$i]}" | tr '[:lower:]' '[:upper:]')
    printf '%-4s %-18s %s\n' "$label" "${CHECK_NAMES[$i]}" "${CHECK_DETAIL[$i]}"
  done
  printf '\nstatus: %s (exit %d; critical=%d warning=%d)\n' "$overall" "$code" "$CRIT_COUNT" "$WARN_COUNT"
}

print_brief() {
  local overall="$1" code="$2" i n="${#CHECK_NAMES[@]}" parts=""
  for ((i = 0; i < n; i++)); do
    if [[ -n "$parts" ]]; then
      parts="$parts "
    fi
    parts="${parts}${CHECK_NAMES[$i]}=${CHECK_STATUS[$i]}"
  done
  printf '%s %s critical=%d warning=%d exit=%d\n' "$overall" "$parts" "$CRIT_COUNT" "$WARN_COUNT" "$code"
}

print_json() {
  local overall="$1" code="$2" i n="${#CHECK_NAMES[@]}" sep=""
  printf '{\n'
  printf '  "status": "%s",\n' "$overall"
  printf '  "exit_code": %d,\n' "$code"
  printf '  "critical": %d,\n' "$CRIT_COUNT"
  printf '  "warning": %d,\n' "$WARN_COUNT"
  printf '  "checks": [\n'
  for ((i = 0; i < n; i++)); do
    printf '%s    {"name": "%s", "status": "%s", "detail": "%s"}' "$sep" \
      "$(json_escape "${CHECK_NAMES[$i]}")" \
      "$(json_escape "${CHECK_STATUS[$i]}")" \
      "$(json_escape "${CHECK_DETAIL[$i]}")"
    sep=$',\n'
  done
  if [[ "$n" -gt 0 ]]; then
    printf '\n'
  fi
  printf '  ]\n}\n'
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
resolve_timeout

check_process
check_transport
if check_sql; then
  SQL_OK=1
else
  SQL_OK=0
fi
check_data_dir
check_disk_blocks
check_disk_inodes
if [[ "$CHECK_REPLICATION" -eq 1 ]]; then
  check_replication
fi
if [[ "$CHECK_ARCHIVER" -eq 1 ]]; then
  check_archiver
fi
if [[ -n "$SSL_CERT" ]]; then
  check_ssl_cert
fi

if [[ "$CRIT_COUNT" -gt 0 ]]; then
  OVERALL="unhealthy"
  CODE="$EXIT_UNHEALTHY"
elif [[ "$WARN_COUNT" -gt 0 ]]; then
  OVERALL="degraded"
  CODE="$EXIT_DEGRADED"
else
  OVERALL="healthy"
  CODE="$EXIT_HEALTHY"
fi

if [[ "$JSON" -eq 1 ]]; then
  print_json "$OVERALL" "$CODE"
elif [[ "$BRIEF" -eq 1 ]]; then
  print_brief "$OVERALL" "$CODE"
else
  print_human "$OVERALL" "$CODE"
fi
exit "$CODE"
