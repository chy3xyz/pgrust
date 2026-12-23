#!/usr/bin/env bash
# soak_long.sh — repeatable 24-72h soak orchestrator around connection_soak.sh.
#
# connection_soak.sh already accepts a long --hold-seconds and writes a final
# summary.json. This wrapper adds the long-run workflow around it:
#   * explicit --duration (e.g. 24h / 72h; suffixes s/m/h/d);
#   * periodic checkpoint summaries (stable snapshot of samples.csv analyzed
#     by soak_report.py) without waiting for completion;
#   * wrapper metadata/status so completion and interruption are detectable;
#   * read-only --status for a live/completed run directory;
#   * --collect to (re)analyze samples.csv with thresholds recorded in
#     run-meta.json (or long-soak-meta.json fallback) and write summary.json;
#     sample cadence gaps fail closed via soak_report.py sample_cadence;
#   * --dry-run/--plan delegating prerequisite/tuning checks to
#     connection_soak.sh --dry-run without contacting a server or writing.
#
# The wrapper does not start/stop the server and never writes server data or
# configuration. Workload is read-only and validated by connection_soak.sh.
# Bash 3.2 compatible; Python 3 stdlib required for checkpoint/status/collect.
#
# Exit codes follow connection_soak.sh for runs: 0 pass, 1 threshold fail,
# 2 usage/config error, 3 prerequisite/runtime error; interrupted runs exit
# 128+signal. --status/--collect return the analyzer's 0/1/2 code.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONNECTION_SOAK="$SCRIPT_DIR/connection_soak.sh"
ANALYZER="$SCRIPT_DIR/soak_report.py"

EX_USAGE=2
EX_PREREQ=3

MODE="run"

# Long-soak options.
DURATION_SECONDS=86400
DURATION_RAW="24h"
CHECKPOINT_INTERVAL=300
FORCE_COLLECT=0

# connection_soak.sh options (defaults mirror connection_soak.sh except
# --sample-interval defaults to 30s for multi-hour runs).
HOST="127.0.0.1"
PORT="5432"
PGUSER="postgres"
DBNAME="postgres"
IDLE_CONNS=100
ACTIVE_CONNS=0
RAMP_STEPS=1
RAMP_INTERVAL=1
JOBS=""
ACTIVE_QUERY="SELECT 1;"
PSQL_OPT=""
PGBENCH_OPT=""
PG_BIN_OPT="${PG_BIN:-}"
SERVER_PID=""
PGREP_PATTERN=""
DATA_DIR=""
SERVER_LOG=""
OUTDIR=""
SAMPLE_INTERVAL=30
MAX_MB_PER_CONN="1.0"
MAX_SLOPE_MB_PER_HOUR="1.0"
MAX_ERRORS="0"
MAX_TIMEOUTS="0"
ALLOW_OVER_MAX_CONNS=0

# Runtime state.
PYTHON_BIN=""
CHILD_PID=""
TAIL_PID=""
TMP_LOG=""
STARTED_EPOCH=0
STARTED_ISO=""
NEXT_CKPT_EPOCH=0
CP_INDEX=0
INTERRUPTED=""
SIGNAL_SENT_EPOCH=0
KILL_SENT=0
KILL_GRACE_SECONDS="${SOAK_LONG_KILL_GRACE_SECONDS:-30}"
DRIVER_PID=""
ORIG_ARGV=()
CHILD_ARGS=()
ANALYZER_ARGS=()

usage() {
    cat <<'EOF'
Usage:
  scripts/soak/soak_long.sh [OPTIONS]
  scripts/soak/soak_long.sh --dry-run [OPTIONS]
  scripts/soak/soak_long.sh --status --output-dir DIR
  scripts/soak/soak_long.sh --collect --output-dir DIR [--force]
  scripts/soak/soak_long.sh --help

Long-duration soak orchestrator around scripts/soak/connection_soak.sh.
It assumes the server is already running and only issues read-only queries.

Long-soak options:
  --duration DUR           Hold duration after ramp (default: 24h; accepts
                           integer seconds or suffix s/m/h/d, e.g. 24h, 72h)
  --checkpoint-interval DUR
                           Write a stable samples.csv snapshot + checkpoint
                           summary every DUR (default: 300s; suffix s/m/h/d)
  --output-dir DIR         Run output directory (refuses non-empty on run;
                           required for --status/--collect)
  --status                 Print live/completed run status for --output-dir
                           (read-only; no server connection)
  --collect                Snapshot samples.csv and run soak_report.py to
                           write DIR/summary.json using thresholds recorded in
                           DIR/run-meta.json (or DIR/long-soak-meta.json
                           fallback); sample cadence gaps fail sample_cadence
                           (refuses while driver is alive unless --force)
  --force                  With --collect only: allow analysis while driver alive
  --dry-run, --plan        Print the resolved plan (delegates prerequisite/
                           tuning checks to connection_soak.sh --dry-run)
  --help, -h               Show this help and exit

Connection / workload / threshold options forwarded to connection_soak.sh:
  --host HOST              Server host or Unix socket directory (default 127.0.0.1)
  --port PORT              Server port (default 5432)
  --user USER              Database user (default postgres)
  --db DB                  Database name (default postgres)
  --idle-conns N           Target idle connections (default 100)
  --active-conns N         Target active read-only connections (default 0)
  --ramp-steps N           Equal ramp steps to reach targets (default 1)
  --ramp-interval SEC      Seconds between ramp steps (default 1)
  --jobs N                 pgbench threads per client batch
  --active-query SQL       Single read-only query for active clients
                           (default: SELECT 1;)
  --sample-interval SEC    Sample interval in seconds (default: 30 for long
                           runs; 5s in standalone connection_soak.sh)
  --server-pid PID         Server PID to sample
  --pgrep-pattern PATTERN  pgrep -f pattern; all matching server PIDs summed
  --data-dir PATH          Optional server data dir for disk sampling
  --server-log FILE        Optional server log file for error/cancel counts
  --pg-bin DIR             Directory to prefer for psql/pgbench (env: PG_BIN)
  --psql PATH              Explicit psql binary
  --pgbench PATH           Explicit pgbench binary
  --max-mb-per-conn FLOAT  Max steady-state MB per target connection (default 1.0)
  --max-slope-mb-per-hour FLOAT
                           Max linear RSS slope in MB/hour (default 1.0)
  --max-errors N           Max client workload error lines (default 0)
  --max-timeouts N         Max admission queue timeouts (default 0)
  --allow-over-max-connections
                           Forwarded to connection_soak.sh

Outputs under --output-dir:
  samples.csv, summary.json, run-meta.json, logs/, scripts/ (connection_soak)
  checkpoints/latest.json, checkpoints/latest.txt, checkpoints/latest.csv,
  checkpoints/checkpoint-NNNN.json, checkpoints/checkpoints.log
  soak-long.pid, soak-long.driver.log, long-soak-meta.json,
  long-soak-command.txt, summary.partial.json (aborted/interrupted only)

Monitoring / completion:
  While running:  scripts/soak/soak_long.sh --status --output-dir DIR
  On completion connection_soak.sh writes DIR/summary.json and the wrapper
  records status=completed in DIR/long-soak-meta.json. If summary.json is
  missing (killed/interrupted), run:
    scripts/soak/soak_long.sh --collect --output-dir DIR
  which writes DIR/summary.json from complete CSV rows using thresholds from
  DIR/run-meta.json (or DIR/long-soak-meta.json fallback). Analyzer checks
  include sample_cadence (host/VM wall-time gaps fail closed with 0 allowed
  missed intervals); an analyzer threshold/cadence failure (exit 1) is an
  honest FAIL (e.g. measured MB/conn above --max-mb-per-conn or a sample gap);
  do not edit thresholds or bypass cadence to turn a run green.

Honesty notes:
  * Checkpoint slopes during the first hour include the connection ramp/burst
    and are diagnostic only; the final summary's hold-phase slope over the
    whole duration is the gated slope.
  * The final summary also gates sample_cadence against sample_interval_s
    (post-workload sample excluded); host/VM suspension or sampler stalls
    make summary.pass=false with explicit missed_intervals/max_gap_s. Report
    gap-tainted runs as incomplete evidence, not a clean 24h/72h PASS.
  * The 24h/72h soak does not by itself prove the <=1 MB/conn target; report
    steady RSS/PSS MB/conn and slope with duration and thresholds.

Environment: PG_BIN, PGPASSWORD, PGSSLMODE, PGCONNECT_TIMEOUT and other
libpq variables are honored by connection_soak.sh. No password option.
SOAK_LONG_KILL_GRACE_SECONDS (default 30) bounds how long the wrapper waits
after forwarding TERM before it SIGKILLs a stuck driver on interruption.

See docs/production/soak-and-connection-testing.md for the 24-72h matrix.
EOF
}

log_msg() {
    printf '[%s] soak_long: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2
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

is_nonneg_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

is_pos_int() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]
}

is_number() {
    [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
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

parse_args() {
    ORIG_ARGV=("$@")
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --duration)
                [ "$#" -ge 2 ] || usage_error "--duration requires a value"
                parse_duration "$2" "--duration"
                DURATION_SECONDS="$PARSED_SECONDS"
                DURATION_RAW="$2"; shift 2 ;;
            --checkpoint-interval)
                [ "$#" -ge 2 ] || usage_error "--checkpoint-interval requires a value"
                parse_duration "$2" "--checkpoint-interval"
                CHECKPOINT_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --status)
                if [ "$MODE" = "dry-run" ]; then
                    usage_error "--dry-run cannot be combined with --status/--collect"
                fi
                [ "$MODE" = "run" ] || usage_error "--status cannot be combined with another mode"
                MODE="status"; shift ;;
            --collect)
                if [ "$MODE" = "dry-run" ]; then
                    usage_error "--dry-run cannot be combined with --status/--collect"
                fi
                [ "$MODE" = "run" ] || usage_error "--collect cannot be combined with another mode"
                MODE="collect"; shift ;;
            --force)
                FORCE_COLLECT=1; shift ;;
            --host)
                [ "$#" -ge 2 ] || usage_error "--host requires a value"
                HOST="$2"; shift 2 ;;
            --port)
                [ "$#" -ge 2 ] || usage_error "--port requires a value"
                PORT="$2"; shift 2 ;;
            --user)
                [ "$#" -ge 2 ] || usage_error "--user requires a value"
                PGUSER="$2"; shift 2 ;;
            --db)
                [ "$#" -ge 2 ] || usage_error "--db requires a value"
                DBNAME="$2"; shift 2 ;;
            --idle-conns)
                [ "$#" -ge 2 ] || usage_error "--idle-conns requires a value"
                IDLE_CONNS="$2"; shift 2 ;;
            --active-conns)
                [ "$#" -ge 2 ] || usage_error "--active-conns requires a value"
                ACTIVE_CONNS="$2"; shift 2 ;;
            --ramp-steps)
                [ "$#" -ge 2 ] || usage_error "--ramp-steps requires a value"
                RAMP_STEPS="$2"; shift 2 ;;
            --ramp-interval)
                [ "$#" -ge 2 ] || usage_error "--ramp-interval requires a value"
                parse_duration "$2" "--ramp-interval"
                RAMP_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --jobs)
                [ "$#" -ge 2 ] || usage_error "--jobs requires a value"
                JOBS="$2"; shift 2 ;;
            --active-query)
                [ "$#" -ge 2 ] || usage_error "--active-query requires a value"
                ACTIVE_QUERY="$2"; shift 2 ;;
            --sample-interval)
                [ "$#" -ge 2 ] || usage_error "--sample-interval requires a value"
                parse_duration "$2" "--sample-interval"
                SAMPLE_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --server-pid)
                [ "$#" -ge 2 ] || usage_error "--server-pid requires a value"
                SERVER_PID="$2"; shift 2 ;;
            --pgrep-pattern)
                [ "$#" -ge 2 ] || usage_error "--pgrep-pattern requires a value"
                PGREP_PATTERN="$2"; shift 2 ;;
            --data-dir)
                [ "$#" -ge 2 ] || usage_error "--data-dir requires a value"
                DATA_DIR="$2"; shift 2 ;;
            --server-log)
                [ "$#" -ge 2 ] || usage_error "--server-log requires a value"
                SERVER_LOG="$2"; shift 2 ;;
            --output-dir)
                [ "$#" -ge 2 ] || usage_error "--output-dir requires a value"
                OUTDIR="$2"; shift 2 ;;
            --pg-bin)
                [ "$#" -ge 2 ] || usage_error "--pg-bin requires a value"
                PG_BIN_OPT="$2"; shift 2 ;;
            --psql)
                [ "$#" -ge 2 ] || usage_error "--psql requires a value"
                PSQL_OPT="$2"; shift 2 ;;
            --pgbench)
                [ "$#" -ge 2 ] || usage_error "--pgbench requires a value"
                PGBENCH_OPT="$2"; shift 2 ;;
            --max-mb-per-conn)
                [ "$#" -ge 2 ] || usage_error "--max-mb-per-conn requires a value"
                MAX_MB_PER_CONN="$2"; shift 2 ;;
            --max-slope-mb-per-hour)
                [ "$#" -ge 2 ] || usage_error "--max-slope-mb-per-hour requires a value"
                MAX_SLOPE_MB_PER_HOUR="$2"; shift 2 ;;
            --max-errors)
                [ "$#" -ge 2 ] || usage_error "--max-errors requires a value"
                MAX_ERRORS="$2"; shift 2 ;;
            --max-timeouts)
                [ "$#" -ge 2 ] || usage_error "--max-timeouts requires a value"
                MAX_TIMEOUTS="$2"; shift 2 ;;
            --allow-over-max-connections)
                ALLOW_OVER_MAX_CONNS=1; shift ;;
            --dry-run|--plan)
                [ "$MODE" = "run" ] || usage_error "--dry-run cannot be combined with --status/--collect"
                MODE="dry-run"; shift ;;
            --help|-h)
                usage; exit 0 ;;
            --)
                shift
                if [ "$#" -gt 0 ]; then
                    usage_error "unexpected positional argument: $1"
                fi
                ;;
            -*)
                usage_error "unknown option: $1" ;;
            *)
                usage_error "unexpected positional argument: $1" ;;
        esac
    done
}

validate_config() {
    is_pos_int "$PORT" || usage_error "--port must be 1..65535"
    [ "$PORT" -le 65535 ] || usage_error "--port must be 1..65535"
    is_nonneg_int "$IDLE_CONNS" || usage_error "--idle-conns must be a non-negative integer"
    is_nonneg_int "$ACTIVE_CONNS" || usage_error "--active-conns must be a non-negative integer"
    [ $((IDLE_CONNS + ACTIVE_CONNS)) -gt 0 ] || usage_error "at least one of --idle-conns/--active-conns must be > 0"
    is_pos_int "$RAMP_STEPS" || usage_error "--ramp-steps must be a positive integer"
    is_nonneg_int "$RAMP_INTERVAL" || usage_error "--ramp-interval must be a non-negative integer"
    if [ -n "$JOBS" ]; then
        is_pos_int "$JOBS" || usage_error "--jobs must be a positive integer"
    fi
    is_pos_int "$DURATION_SECONDS" || usage_error "--duration must be > 0"
    is_pos_int "$CHECKPOINT_INTERVAL" || usage_error "--checkpoint-interval must be > 0"
    is_pos_int "$SAMPLE_INTERVAL" || usage_error "--sample-interval must be > 0"
    if ! is_pos_int "$KILL_GRACE_SECONDS"; then
        usage_error "SOAK_LONG_KILL_GRACE_SECONDS must be a positive integer"
    fi
    is_number "$MAX_MB_PER_CONN" || usage_error "--max-mb-per-conn must be a non-negative number"
    is_number "$MAX_SLOPE_MB_PER_HOUR" || usage_error "--max-slope-mb-per-hour must be a non-negative number"
    is_nonneg_int "$MAX_ERRORS" || usage_error "--max-errors must be a non-negative integer"
    is_nonneg_int "$MAX_TIMEOUTS" || usage_error "--max-timeouts must be a non-negative integer"
    if [ -n "$SERVER_PID" ]; then
        is_pos_int "$SERVER_PID" || usage_error "--server-pid must be a positive integer"
    fi
    if [ -n "$PSQL_OPT" ] && [ ! -x "$PSQL_OPT" ]; then
        usage_error "--psql is not executable: $PSQL_OPT"
    fi
    if [ -n "$PGBENCH_OPT" ] && [ ! -x "$PGBENCH_OPT" ]; then
        usage_error "--pgbench is not executable: $PGBENCH_OPT"
    fi
    if [ -n "$PG_BIN_OPT" ] && [ ! -d "$PG_BIN_OPT" ]; then
        usage_error "--pg-bin/PG_BIN directory does not exist: $PG_BIN_OPT"
    fi
    if [ -n "$OUTDIR" ]; then
        if [ -e "$OUTDIR" ] && [ ! -d "$OUTDIR" ]; then
            usage_error "--output-dir exists and is not a directory: $OUTDIR"
        fi
        if [ -d "$OUTDIR" ]; then
            OUTDIR="$(cd "$OUTDIR" && pwd)"
        fi
    fi
}

require_runtime_tools() {
    PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
    [ -n "$PYTHON_BIN" ] || fail_prereq "python3 not found (required for checkpoint/status/collect)"
    [ -f "$ANALYZER" ] || fail_prereq "analyzer missing: $ANALYZER"
}

build_analyzer_args() {
    local csv_path="$1" summary_path="$2" include_meta="$3" expected
    ANALYZER_ARGS=(--csv "$csv_path" --summary-json "$summary_path"
        --target-conns "$TARGET_CONNS"
        --max-mb-per-conn "$MAX_MB_PER_CONN"
        --max-slope-mb-per-hour "$MAX_SLOPE_MB_PER_HOUR"
        --max-errors "$MAX_ERRORS"
        --max-timeouts "$MAX_TIMEOUTS")
    expected="$(meta_value sample_interval_s "")"
    if [ -n "$expected" ]; then
        ANALYZER_ARGS+=(--expected-sample-interval "$expected")
    fi
    if [ "$include_meta" = "1" ] && [ -s "$OUTDIR/run-meta.json" ]; then
        ANALYZER_ARGS+=(--metadata "$OUTDIR/run-meta.json")
    fi
}

build_child_args() {
    TARGET_CONNS=$((IDLE_CONNS + ACTIVE_CONNS))
    CHILD_ARGS=(--host "$HOST" --port "$PORT" --user "$PGUSER" --db "$DBNAME"
        --idle-conns "$IDLE_CONNS" --active-conns "$ACTIVE_CONNS"
        --ramp-steps "$RAMP_STEPS" --ramp-interval "$RAMP_INTERVAL"
        --active-query "$ACTIVE_QUERY"
        --hold-seconds "$DURATION_SECONDS"
        --sample-interval "$SAMPLE_INTERVAL"
        --max-mb-per-conn "$MAX_MB_PER_CONN"
        --max-slope-mb-per-hour "$MAX_SLOPE_MB_PER_HOUR"
        --max-errors "$MAX_ERRORS"
        --max-timeouts "$MAX_TIMEOUTS")
    if [ -n "$JOBS" ]; then CHILD_ARGS+=(--jobs "$JOBS"); fi
    if [ -n "$SERVER_PID" ]; then CHILD_ARGS+=(--server-pid "$SERVER_PID"); fi
    if [ -n "$PGREP_PATTERN" ]; then CHILD_ARGS+=(--pgrep-pattern "$PGREP_PATTERN"); fi
    if [ -n "$DATA_DIR" ]; then CHILD_ARGS+=(--data-dir "$DATA_DIR"); fi
    if [ -n "$SERVER_LOG" ]; then CHILD_ARGS+=(--server-log "$SERVER_LOG"); fi
    if [ -n "$PG_BIN_OPT" ]; then CHILD_ARGS+=(--pg-bin "$PG_BIN_OPT"); fi
    if [ -n "$PSQL_OPT" ]; then CHILD_ARGS+=(--psql "$PSQL_OPT"); fi
    if [ -n "$PGBENCH_OPT" ]; then CHILD_ARGS+=(--pgbench "$PGBENCH_OPT"); fi
    if [ "$ALLOW_OVER_MAX_CONNS" = "1" ]; then CHILD_ARGS+=(--allow-over-max-connections); fi
    if [ -n "$OUTDIR" ]; then CHILD_ARGS+=(--output-dir "$OUTDIR"); fi
}

format_command() {
    local out="" arg
    for arg in "$@"; do
        if [ -z "$out" ]; then
            out="$(printf '%q' "$arg")"
        else
            out="$out $(printf '%q' "$arg")"
        fi
    done
    printf '%s\n' "$out"
}

dry_run_plan() {
    local total_seconds ramp_duration estimates
    build_child_args
    ramp_duration=$((RAMP_INTERVAL * (RAMP_STEPS - 1)))
    total_seconds=$((ramp_duration + DURATION_SECONDS))
    estimates=$((DURATION_SECONDS / SAMPLE_INTERVAL))
    echo "soak_long.sh plan (dry-run: no files written, no server contacted)"
    echo "  duration: ${DURATION_RAW} (${DURATION_SECONDS}s); ramp=${RAMP_STEPS}x${RAMP_INTERVAL}s (${ramp_duration}s); total~${total_seconds}s"
    echo "  sample_interval=${SAMPLE_INTERVAL}s (~${estimates} hold samples + baseline/post)"
    echo "  checkpoint_interval=${CHECKPOINT_INTERVAL}s (~$((DURATION_SECONDS / CHECKPOINT_INTERVAL)) checkpoints)"
    echo "  output_dir=${OUTDIR:-<auto: PWD/soak-out/long-<UTC timestamp>>}"
    echo "  target_conns=${TARGET_CONNS} (idle=${IDLE_CONNS} active=${ACTIVE_CONNS})"
    echo "  thresholds: max_mb_per_conn=${MAX_MB_PER_CONN} max_slope_mb_per_hour=${MAX_SLOPE_MB_PER_HOUR} max_errors=${MAX_ERRORS} max_timeouts=${MAX_TIMEOUTS}"
    echo "  checkpoints: <output-dir>/checkpoints/{latest.json,latest.txt,latest.csv,checkpoint-NNNN.json,checkpoints.log}"
    echo "  monitor: scripts/soak/soak_long.sh --status --output-dir <output-dir>"
    echo "  collect: scripts/soak/soak_long.sh --collect --output-dir <output-dir>"
    echo "  driver: bash scripts/soak/connection_soak.sh $(format_command "${CHILD_ARGS[@]}")"
    if [ "$DURATION_SECONDS" -lt 3600 ]; then
        echo "  WARNING: duration < 1h; this is a smoke leg, not a long soak"
    fi
    if [ "$SAMPLE_INTERVAL" -gt "$CHECKPOINT_INTERVAL" ]; then
        echo "  WARNING: sample_interval (${SAMPLE_INTERVAL}s) > checkpoint_interval (${CHECKPOINT_INTERVAL}s)"
    fi
    echo "  honesty: per_connection_memory gate stays at --max-mb-per-conn=${MAX_MB_PER_CONN} MB/conn;"
    echo "           a measured floor above the limit is an honest FAIL (do not raise the threshold to green it)."
    echo "           Early checkpoint slopes include the connection ramp/burst and are diagnostic only."
    echo
    echo "Delegating prerequisite/tuning checks to connection_soak.sh --dry-run:"
    echo
    bash "$CONNECTION_SOAK" --dry-run "${CHILD_ARGS[@]}"
}

prepare_run_output_dir() {
    if [ -z "$OUTDIR" ]; then
        OUTDIR="$PWD/soak-out/long-$(date -u +%Y%m%dT%H%M%SZ)"
    fi
    if [ -e "$OUTDIR" ]; then
        if [ ! -d "$OUTDIR" ]; then
            usage_error "output path exists and is not a directory: $OUTDIR"
        fi
        if [ -n "$(ls -A "$OUTDIR" 2>/dev/null || true)" ]; then
            fail_prereq "refusing to reuse non-empty output directory: $OUTDIR"
        fi
    else
        mkdir -p "$OUTDIR"
    fi
    OUTDIR="$(cd "$OUTDIR" && pwd)"
}

snapshot_csv() {
    local src="$1" dst="$2"
    "$PYTHON_BIN" - "$src" "$dst" <<'PY'
import sys

src, dst = sys.argv[1], sys.argv[2]
try:
    with open(src, "rb") as handle:
        data = handle.read()
except OSError:
    sys.exit(0)
last = data.rfind(b"\n")
if last < 0:
    sys.exit(0)
with open(dst, "wb") as handle:
    handle.write(data[:last + 1])
PY
}

write_initial_meta() {
    local now_iso cmd_file meta_file
    now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cmd_file="$OUTDIR/long-soak-command.txt"
    meta_file="$OUTDIR/long-soak-meta.json"
    {
        printf 'script=scripts/soak/soak_long.sh\n'
        format_command "${ORIG_ARGV[@]}"
    } > "$cmd_file"
    "$PYTHON_BIN" - "$meta_file" \
        "schema=pgrust-long-soak-meta/1" \
        "status=running" \
        "started_at=$STARTED_ISO" \
        "started_epoch=$STARTED_EPOCH" \
        "duration_requested_s=$DURATION_SECONDS" \
        "checkpoint_interval_s=$CHECKPOINT_INTERVAL" \
        "sample_interval_s=$SAMPLE_INTERVAL" \
        "target_conns=$TARGET_CONNS" \
        "idle_conns=$IDLE_CONNS" \
        "active_conns=$ACTIVE_CONNS" \
        "ramp_steps=$RAMP_STEPS" \
        "ramp_interval_s=$RAMP_INTERVAL" \
        "max_mb_per_conn=$MAX_MB_PER_CONN" \
        "max_slope_mb_per_hour=$MAX_SLOPE_MB_PER_HOUR" \
        "max_errors=$MAX_ERRORS" \
        "max_timeouts=$MAX_TIMEOUTS" \
        "driver_pid=${DRIVER_PID:-$CHILD_PID}" \
        "output_dir=$OUTDIR" \
        "command_file=long-soak-command.txt" \
        "driver_log=soak-long.driver.log" <<'PY'
import json
import sys

out = sys.argv[1]
data = {}
for item in sys.argv[2:]:
    key, sep, value = item.partition("=")
    if not sep:
        continue
    if key in ("started_epoch", "duration_requested_s", "checkpoint_interval_s",
               "sample_interval_s", "target_conns", "idle_conns",
               "active_conns", "ramp_steps", "ramp_interval_s",
               "max_errors", "max_timeouts", "driver_pid"):
        try:
            data[key] = int(value)
        except ValueError:
            data[key] = value
    elif key in ("max_mb_per_conn", "max_slope_mb_per_hour"):
        try:
            data[key] = float(value)
        except ValueError:
            data[key] = value
    else:
        data[key] = value
with open(out, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

write_final_meta() {
    local status="$1" driver_rc="$2" final_iso elapsed checkpoints summary_kind
    final_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    elapsed=$(( $(date +%s) - STARTED_EPOCH ))
    checkpoints="$CP_INDEX"
    if [ -f "$OUTDIR/summary.json" ]; then
        summary_kind="summary.json"
    elif [ -f "$OUTDIR/summary.partial.json" ]; then
        summary_kind="summary.partial.json"
    else
        summary_kind="none"
    fi
    "$PYTHON_BIN" - "$OUTDIR/long-soak-meta.json" \
        "status=$status" \
        "driver_rc=$driver_rc" \
        "finished_at=$final_iso" \
        "elapsed_s=$elapsed" \
        "interrupted_signal=$INTERRUPTED" \
        "checkpoints_written=$checkpoints" \
        "summary_file=$summary_kind" <<'PY'
import json
import sys

path = sys.argv[1]
updates = {}
for item in sys.argv[2:]:
    key, sep, value = item.partition("=")
    if not sep:
        continue
    if key in ("driver_rc", "elapsed_s", "checkpoints_written"):
        try:
            updates[key] = int(value)
        except ValueError:
            updates[key] = value
    else:
        updates[key] = value
try:
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
except (OSError, ValueError):
    data = {"schema": "pgrust-long-soak-meta/1"}
data.update(updates)
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

do_checkpoint() {
    local kind="$1" now now_iso elapsed rows rc snap latest txt ckpt line
    [ -f "$OUTDIR/samples.csv" ] || return 0
    mkdir -p "$OUTDIR/checkpoints"
    snap="$OUTDIR/checkpoints/latest.csv"
    latest="$OUTDIR/checkpoints/latest.json"
    txt="$OUTDIR/checkpoints/latest.txt"
    now="$(date +%s)"
    now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    elapsed=$((now - STARTED_EPOCH))
    if [ "$elapsed" -lt 0 ]; then elapsed=0; fi
    snapshot_csv "$OUTDIR/samples.csv" "$snap" || return 0
    rows="$(wc -l < "$snap" | tr -d '[:space:]')"
    if [ -n "$rows" ] && [ "$rows" -gt 0 ]; then rows=$((rows - 1)); else rows=0; fi
    if [ "$rows" -lt 2 ]; then
        log_msg "checkpoint skipped (kind=${kind} elapsed=${elapsed}s rows=${rows} < 2)"
        return 0
    fi
    build_analyzer_args "$snap" "$latest" 1
    set +e
    "$PYTHON_BIN" "$ANALYZER" "${ANALYZER_ARGS[@]}" > "$txt" 2>> "$OUTDIR/checkpoints/analyzer.err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then
        log_msg "checkpoint analysis skipped (kind=${kind} elapsed=${elapsed}s rows=${rows} analyzer_rc=${rc})"
        return 0
    fi
    CP_INDEX=$((CP_INDEX + 1))
    ckpt="$OUTDIR/checkpoints/checkpoint-$(printf '%04d' "$CP_INDEX").json"
    cp "$latest" "$ckpt"
    line="$("$PYTHON_BIN" - "$latest" "$now_iso" "$elapsed" "$rows" "$kind" "$rc" <<'PY'
import json
import sys

path, ts, elapsed, rows, kind, rc = sys.argv[1:7]
with open(path, "r", encoding="utf-8") as handle:
    summary = json.load(handle)
rss = summary.get("rss", {})
errs = summary.get("errors", {})
peak = summary.get("peak", {}) or {}


def num(value, digits=3):
    if value is None:
        return "n/a"
    return f"{float(value):.{digits}f}"


line = (
    f"ts={ts} kind={kind} elapsed={elapsed}s rows={rows} "
    f"pass={'true' if summary.get('pass') else 'false'} "
    f"rss_steady_mb={num(rss.get('steady_mb'))} "
    f"rss_end_mb={num(rss.get('end_mb'))} "
    f"pss_peak_mb={num(peak.get('pss_mb'))} "
    f"mb_per_conn={num(rss.get('mb_per_conn'), 4)} "
    f"slope_mb_per_hour={num(rss.get('slope_mb_per_hour'), 4)} "
    f"slope_r2={num(rss.get('slope_r2'), 4)} "
    f"errors={errs.get('errors_total', 'n/a')} "
    f"timeouts={errs.get('timeouts_total', 'n/a')} "
    f"sampler_errors={errs.get('sampler_errors_total', 'n/a')} "
    f"analyzer_rc={rc}"
)
print(line)
PY
)"
    printf '%s\n' "$line" >> "$OUTDIR/checkpoints/checkpoints.log"
    log_msg "checkpoint ${CP_INDEX}: ${line}"
    if [ -n "$TMP_LOG" ] && [ -f "$TMP_LOG" ]; then
        cp "$TMP_LOG" "$OUTDIR/soak-long.driver.log" 2>/dev/null || true
    fi
}

run_partial_analysis() {
    local snap="$OUTDIR/checkpoints/partial-snapshot.csv" rc=0
    [ -f "$OUTDIR/samples.csv" ] || return 0
    mkdir -p "$OUTDIR/checkpoints"
    snapshot_csv "$OUTDIR/samples.csv" "$snap" || return 0
    build_analyzer_args "$snap" "$OUTDIR/summary.partial.json" 1
    set +e
    "$PYTHON_BIN" "$ANALYZER" "${ANALYZER_ARGS[@]}" > "$OUTDIR/checkpoints/partial.txt" 2>> "$OUTDIR/checkpoints/analyzer.err"
    rc=$?
    set -e
    log_msg "partial analysis (interrupted/aborted): analyzer_rc=${rc} summary=${OUTDIR}/summary.partial.json"
    return 0
}

# Invoked indirectly from the trap handlers in run_soak_mode.
# shellcheck disable=SC2329
forward_signal() {
    local sig="$1"
    INTERRUPTED="$sig"
    if [ "$SIGNAL_SENT_EPOCH" -eq 0 ]; then
        SIGNAL_SENT_EPOCH="$(date +%s)"
    fi
    log_msg "received SIG${sig}; stopping driver pid=${CHILD_PID}"
    if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
        kill -TERM "$CHILD_PID" 2>/dev/null || true
    fi
}

maybe_kill_stuck_driver() {
    local now="$1"
    [ -n "$INTERRUPTED" ] || return 0
    [ "$KILL_SENT" = "0" ] || return 0
    [ -n "$CHILD_PID" ] || return 0
    kill -0 "$CHILD_PID" 2>/dev/null || return 0
    [ "$SIGNAL_SENT_EPOCH" -gt 0 ] || return 0
    if [ $((now - SIGNAL_SENT_EPOCH)) -ge "$KILL_GRACE_SECONDS" ]; then
        log_msg "driver pid=${CHILD_PID} still alive ${KILL_GRACE_SECONDS}s after SIG${INTERRUPTED}; sending SIGKILL"
        kill -KILL "$CHILD_PID" 2>/dev/null || true
        KILL_SENT=1
    fi
}

cleanup_temp() {
    if [ -n "$TAIL_PID" ]; then
        kill "$TAIL_PID" 2>/dev/null || true
        wait "$TAIL_PID" 2>/dev/null || true
        TAIL_PID=""
    fi
    if [ -n "$TMP_LOG" ] && [ -f "$TMP_LOG" ]; then
        rm -f "$TMP_LOG" 2>/dev/null || true
    fi
    if [ -n "$OUTDIR" ] && [ -f "$OUTDIR/soak-long.pid" ]; then
        rm -f "$OUTDIR/soak-long.pid" 2>/dev/null || true
    fi
}

run_soak_mode() {
    local rc=0 final_status="aborted" waited=0 now
    require_runtime_tools
    prepare_run_output_dir
    build_child_args
    STARTED_EPOCH="$(date +%s)"
    STARTED_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    NEXT_CKPT_EPOCH=$((STARTED_EPOCH + CHECKPOINT_INTERVAL))
    TMP_LOG="$(mktemp "${TMPDIR:-/tmp}/soak-long-driver.XXXXXX")"

    trap 'cleanup_temp' EXIT
    trap 'forward_signal TERM' TERM
    trap 'forward_signal INT' INT
    trap 'forward_signal HUP' HUP

    log_msg "starting long soak duration=${DURATION_RAW} (${DURATION_SECONDS}s) target=${TARGET_CONNS} sample=${SAMPLE_INTERVAL}s checkpoint=${CHECKPOINT_INTERVAL}s out=${OUTDIR}"
    bash "$CONNECTION_SOAK" "${CHILD_ARGS[@]}" >>"$TMP_LOG" 2>&1 &
    CHILD_PID=$!
    DRIVER_PID="$CHILD_PID"
    tail -f "$TMP_LOG" >&2 &
    TAIL_PID=$!

    # connection_soak.sh refuses a non-empty output directory; wait until it
    # has passed that check and created samples.csv before writing our files.
    while [ ! -e "$OUTDIR/samples.csv" ] && kill -0 "$CHILD_PID" 2>/dev/null; do
        if [ "$waited" -ge 300 ]; then break; fi
        sleep 0.2
        waited=$((waited + 1))
    done

    if [ -e "$OUTDIR/samples.csv" ]; then
        mkdir -p "$OUTDIR/checkpoints"
        printf '%s\n' "$CHILD_PID" > "$OUTDIR/soak-long.pid"
        write_initial_meta
    fi

    while kill -0 "$CHILD_PID" 2>/dev/null; do
        now="$(date +%s)"
        maybe_kill_stuck_driver "$now"
        if [ "$now" -ge "$NEXT_CKPT_EPOCH" ]; then
            do_checkpoint periodic
            while [ "$NEXT_CKPT_EPOCH" -le "$now" ]; do
                NEXT_CKPT_EPOCH=$((NEXT_CKPT_EPOCH + CHECKPOINT_INTERVAL))
            done
        fi
        sleep 1
    done

    set +e
    wait "$CHILD_PID" 2>/dev/null
    rc=$?
    set -e
    CHILD_PID=""

    if [ -n "$TAIL_PID" ]; then
        sleep 1
        kill "$TAIL_PID" 2>/dev/null || true
        wait "$TAIL_PID" 2>/dev/null || true
        TAIL_PID=""
    fi

    if [ -e "$OUTDIR/samples.csv" ]; then
        if [ ! -f "$OUTDIR/long-soak-meta.json" ]; then
            printf '0\n' > "$OUTDIR/soak-long.pid" 2>/dev/null || true
            write_initial_meta
        fi
        do_checkpoint final
        if [ ! -f "$OUTDIR/summary.json" ]; then
            run_partial_analysis
        fi
    elif [ -d "$OUTDIR" ] && [ ! -f "$OUTDIR/long-soak-meta.json" ]; then
        # The driver failed before creating samples.csv (e.g. prerequisite or
        # connection error). Preserve the wrapper/driver log and record the
        # aborted status instead of leaving a bare output directory.
        write_initial_meta
    fi
    if [ -n "$OUTDIR" ] && [ -d "$OUTDIR" ] && [ -f "$TMP_LOG" ]; then
        cp "$TMP_LOG" "$OUTDIR/soak-long.driver.log" 2>/dev/null || true
    fi

    if [ -n "$INTERRUPTED" ]; then
        final_status="interrupted"
        case "$INTERRUPTED" in
            INT) rc=130 ;;
            HUP) rc=129 ;;
            *) rc=143 ;;
        esac
    elif [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
        final_status="completed"
    else
        final_status="aborted"
    fi

    if [ -d "$OUTDIR" ] && { [ -e "$OUTDIR/samples.csv" ] || [ -f "$OUTDIR/long-soak-meta.json" ]; }; then
        write_final_meta "$final_status" "$rc"
    fi
    cleanup_temp
    trap - EXIT TERM INT HUP

    if [ "$final_status" = "completed" ]; then
        log_msg "completed: status=${final_status} driver_rc=${rc} summary=${OUTDIR}/summary.json meta=${OUTDIR}/long-soak-meta.json"
        if [ "$rc" -eq 0 ]; then
            log_msg "result: PASS (all configured thresholds passed)"
        else
            log_msg "result: FAIL (one or more thresholds/checks failed; see summary.json; this is an honest result)"
        fi
    else
        log_msg "ended: status=${final_status} driver_rc=${rc} out=${OUTDIR}"
    fi
    exit "$rc"
}

meta_value() {
    local key="$1" default="$2" file="$OUTDIR/run-meta.json"
    if [ -n "$PYTHON_BIN" ] && { [ -s "$file" ] || [ -s "$OUTDIR/long-soak-meta.json" ]; }; then
        "$PYTHON_BIN" - "$file" "$key" "$default" <<'PY'
import json
import os
import sys

run_meta, key, default = sys.argv[1:4]
long_meta = os.path.join(os.path.dirname(run_meta), "long-soak-meta.json")


def read(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


value = None
for path in (run_meta, long_meta):
    candidate = read(path).get(key)
    if candidate is not None and str(candidate).strip() != "":
        value = candidate
        break
if value is None:
    print(default)
else:
    print(value)
PY
    else
        printf '%s\n' "$default"
    fi
}

meta_status() {
    local file="$OUTDIR/long-soak-meta.json"
    if [ -n "$PYTHON_BIN" ] && [ -s "$file" ]; then
        "$PYTHON_BIN" - "$file" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        data = json.load(handle)
    print(data.get("status", "unknown"))
except Exception:
    print("unknown")
PY
    else
        printf 'unknown\n'
    fi
}

run_alive() {
    local pid=""
    if [ -f "$OUTDIR/soak-long.pid" ]; then
        pid="$(tr -cd '0-9' < "$OUTDIR/soak-long.pid" 2>/dev/null || true)"
        if [ -n "$pid" ] && [ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    if [ -f "$OUTDIR/long-soak-meta.json" ] && [ -n "$PYTHON_BIN" ]; then
        pid="$("$PYTHON_BIN" - "$OUTDIR/long-soak-meta.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        data = json.load(handle)
    print(data.get("driver_pid", ""))
except Exception:
    print("")
PY
)"
        if [ -n "$pid" ] && [ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

print_summary_digest() {
    local summary="$1"
    "$PYTHON_BIN" - "$summary" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    s = json.load(handle)
rss = s.get("rss", {})
errs = s.get("errors", {})
print(f"  summary: pass={'true' if s.get('pass') else 'false'} rows={s.get('row_count')} duration_s={s.get('duration_s')}")
print(f"  summary rss: baseline_mb={rss.get('baseline_mb')} steady_mb={rss.get('steady_mb')} peak_mb={rss.get('peak_mb')} end_mb={rss.get('end_mb')}")
print(f"  summary memory: mb_per_conn={rss.get('mb_per_conn')} mb_per_conn_peak={rss.get('mb_per_conn_peak')} target_conns={rss.get('target_conns')}")
print(f"  summary slope: slope_mb_per_hour={rss.get('slope_mb_per_hour')} slope_mb_per_day={rss.get('slope_mb_per_day')} r2={rss.get('slope_r2')} points={rss.get('slope_points')} basis={rss.get('slope_basis')}")
print(f"  summary errors: errors={errs.get('errors_total')} timeouts={errs.get('timeouts_total')} sampler_errors={errs.get('sampler_errors_total')} server_errors={errs.get('server_errors_total')} query_cancels={errs.get('query_cancels_total')}")
for check in s.get("checks", []):
    mark = "PASS" if check.get("passed") else "FAIL"
    unit = f" {check['unit']}" if check.get("unit") else ""
    print(f"  [{mark}] {check.get('name')}: actual={check.get('actual')} limit={check.get('limit')}{unit}")
PY
}

status_mode() {
    local pid="" latest_line rows
    if [ -z "$OUTDIR" ]; then usage_error "--status requires --output-dir DIR"; fi
    if [ ! -d "$OUTDIR" ]; then fail_prereq "output directory not found: $OUTDIR"; fi
    require_runtime_tools
    echo "long soak status: ${OUTDIR}"
    echo "  generated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [ -f "$OUTDIR/long-soak-meta.json" ]; then
        "$PYTHON_BIN" - "$OUTDIR/long-soak-meta.json" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    m = json.load(handle)
for key in ("status", "started_at", "finished_at", "duration_requested_s",
            "elapsed_s", "driver_pid", "driver_rc", "checkpoints_written",
            "interrupted_signal", "summary_file", "target_conns", "idle_conns",
            "active_conns", "sample_interval_s", "checkpoint_interval_s",
            "max_mb_per_conn", "max_slope_mb_per_hour", "max_errors", "max_timeouts"):
    if key in m:
        print(f"  meta.{key}={m.get(key)}")
PY
    else
        echo "  meta=missing (no long-soak-meta.json yet)"
    fi
    if [ -f "$OUTDIR/soak-long.pid" ]; then
        pid="$(tr -cd '0-9' < "$OUTDIR/soak-long.pid" 2>/dev/null || true)"
    fi
    if [ -n "$pid" ] && [ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null; then
        echo "  driver: running (pid=${pid})"
    elif run_alive; then
        echo "  driver: running"
    elif [ -f "$OUTDIR/long-soak-meta.json" ] && [ "$(meta_status)" = "running" ]; then
        echo "  driver: pid not visible in this PID namespace, meta.status=running (if running in a container, inspect inside it)"
    elif [ -f "$OUTDIR/long-soak-meta.json" ]; then
        echo "  driver: not running (meta.status=$(meta_status))"
    else
        echo "  driver: not running (or not started)"
    fi
    if [ ! -f "$OUTDIR/samples.csv" ]; then
        echo "  samples: not created yet"
    else
        echo "  samples: ${OUTDIR}/samples.csv ($(wc -c < "$OUTDIR/samples.csv" 2>/dev/null | tr -d '[:space:]') bytes)"
        latest_line="$("$PYTHON_BIN" - "$OUTDIR/samples.csv" "$(meta_value sample_interval_s 0)" <<'PY'
import csv
import sys

try:
    with open(sys.argv[1], "rb") as handle:
        data = handle.read()
except OSError:
    print("no readable samples.csv")
    raise SystemExit(0)
last = data.rfind(b"\n")
if last < 0:
    print("no complete sample rows yet")
    raise SystemExit(0)
lines = data[:last].split(b"\n")
if len(lines) < 2:
    print("no complete sample rows yet")
    raise SystemExit(0)
header = next(csv.reader([lines[0].decode("utf-8", "replace")]))
last_row = next(csv.reader([lines[-1].decode("utf-8", "replace")]))
row = dict(zip(header, last_row))
rows = len(lines) - 1


def kb_mb(key):
    try:
        value = float(row.get(key, ""))
    except (TypeError, ValueError):
        return "n/a"
    return f"{value / 1024.0:.3f}"


fields = ["timestamp", "elapsed_s", "phase", "server_alive", "threads",
          "conns_total", "conns_active", "conns_idle", "pss_kb",
          "errors_total", "timeouts_total", "sampler_errors_total",
          "server_errors_total", "query_cancels_total"]
print(f"  samples complete_rows={rows} latest: " + " ".join(
    f"{key}={row.get(key, '')}" for key in fields
) + f" rss_mb={kb_mb('rss_kb')} pss_mb={kb_mb('pss_kb')}")
try:
    target = int(float(row.get("target_conns", "0")))
except (TypeError, ValueError):
    target = 0
# Cadence/gap check catches host/VM suspension or sampler stalls so a wall-time
# gap is not silently mistaken for a continuous soak.
try:
    expected_interval = float(sys.argv[2])
except (IndexError, TypeError, ValueError):
    expected_interval = 0.0
elapsed_values = []
all_samples = []
with open(sys.argv[1], "r", encoding="utf-8", errors="replace", newline="") as handle:
    reader = csv.DictReader(handle)
    for sample in reader:
        all_samples.append(sample)
        phase = (sample.get("phase") or "").strip().lower()
        # The post-workload sample is excluded from continuous cadence, same
        # as soak_report.py / soak_ci_report.py.
        if phase == "post":
            continue
        try:
            elapsed_values.append(float(sample.get("elapsed_s", "")))
        except (TypeError, ValueError):
            pass
if len(elapsed_values) >= 2:
    gaps = [b - a for a, b in zip(elapsed_values, elapsed_values[1:]) if b >= a]
    max_gap = max(gaps) if gaps else 0.0
    if expected_interval > 0:
        missed = sum(max(0, int(round(gap / expected_interval)) - 1) for gap in gaps)
        cadence = (f"  cadence: expected_interval_s={expected_interval:.0f} "
                   f"max_gap_s={max_gap:.0f} missed_intervals~{missed}")
        print(cadence)
        if missed > 0:
            print("  WARNING: sample gap detected (host/VM suspension or sampler stall);"
                  " wall elapsed_s includes the gap, treat continuous runtime accordingly")
    else:
        print(f"  cadence: max_gap_s={max_gap:.0f}")
if target > 0:
    try:
        rss_mb = float(row.get("rss_kb", "")) / 1024.0
        pss_mb = float(row.get("pss_kb", "")) / 1024.0
        base_rss = None
        base_pss = None
        for sample in all_samples:
            if (sample.get("phase") or "").strip().lower() == "baseline":
                try:
                    base_rss = float(sample.get("rss_kb", ""))
                    base_pss = float(sample.get("pss_kb", ""))
                except (TypeError, ValueError):
                    base_rss = None
                    base_pss = None
                break
        if base_rss is not None:
            print(f"  latest_delta: rss_mb_per_conn={(rss_mb - base_rss / 1024.0) / target:.4f} target={target}")
        if base_pss is not None:
            print(f"  latest_delta: pss_mb_per_conn={(pss_mb - base_pss / 1024.0) / target:.4f} target={target}")
    except (ValueError, ZeroDivisionError):
        pass
PY
)"
        echo "$latest_line"
    fi
    if [ -f "$OUTDIR/checkpoints/checkpoints.log" ]; then
        echo "  recent checkpoints:"
        tail -n 3 "$OUTDIR/checkpoints/checkpoints.log" | while IFS= read -r line; do
            echo "    ${line}"
        done
    else
        echo "  checkpoints: none yet"
    fi
    if [ -f "$OUTDIR/summary.json" ]; then
        print_summary_digest "$OUTDIR/summary.json"
    elif [ -f "$OUTDIR/summary.partial.json" ]; then
        echo "  note: run incomplete; showing partial summary"
        print_summary_digest "$OUTDIR/summary.partial.json"
    elif [ -f "$OUTDIR/checkpoints/latest.json" ]; then
        echo "  latest checkpoint digest:"
        print_summary_digest "$OUTDIR/checkpoints/latest.json"
    fi
    echo "  collect command: bash scripts/soak/soak_long.sh --collect --output-dir ${OUTDIR}"
    echo "  or: python3 scripts/soak/soak_report.py --csv ${OUTDIR}/samples.csv --summary-json ${OUTDIR}/summary.json $(build_collect_flags)"
}

build_collect_flags() {
    local flags="" target max_mb max_slope max_err max_to expected
    TARGET_CONNS=$((IDLE_CONNS + ACTIVE_CONNS))
    target="$(meta_value target_conns "$TARGET_CONNS")"
    max_mb="$(meta_value max_mb_per_conn "$MAX_MB_PER_CONN")"
    max_slope="$(meta_value max_slope_mb_per_hour "$MAX_SLOPE_MB_PER_HOUR")"
    max_err="$(meta_value max_errors "$MAX_ERRORS")"
    max_to="$(meta_value max_timeouts "$MAX_TIMEOUTS")"
    expected="$(meta_value sample_interval_s "")"
    is_pos_int "$target" || target="$TARGET_CONNS"
    is_number "$max_mb" || max_mb="$MAX_MB_PER_CONN"
    is_number "$max_slope" || max_slope="$MAX_SLOPE_MB_PER_HOUR"
    is_nonneg_int "$max_err" || max_err="$MAX_ERRORS"
    is_nonneg_int "$max_to" || max_to="$MAX_TIMEOUTS"
    flags="--target-conns ${target} --max-mb-per-conn ${max_mb} --max-slope-mb-per-hour ${max_slope} --max-errors ${max_err} --max-timeouts ${max_to}"
    if [ -n "$expected" ]; then
        flags="$flags --expected-sample-interval ${expected}"
    fi
    if [ -s "$OUTDIR/run-meta.json" ]; then
        flags="$flags --metadata ${OUTDIR}/run-meta.json"
    fi
    printf '%s\n' "$flags"
}

collect_mode() {
    local snap target max_mb max_slope max_err max_to expected rc=0
    if [ -z "$OUTDIR" ]; then usage_error "--collect requires --output-dir DIR"; fi
    if [ ! -d "$OUTDIR" ]; then fail_prereq "output directory not found: $OUTDIR"; fi
    require_runtime_tools
    if [ ! -f "$OUTDIR/samples.csv" ]; then
        fail_prereq "samples.csv not found in ${OUTDIR}"
    fi
    if { run_alive || [ "$(meta_status)" = "running" ]; } && [ "$FORCE_COLLECT" != "1" ]; then
        fail_prereq "driver appears to be running or did not record completion for ${OUTDIR}; use --status for live progress, or pass --force to snapshot/collect an interrupted run"
    fi
    mkdir -p "$OUTDIR/checkpoints"
    snap="$OUTDIR/checkpoints/collect-snapshot.csv"
    snapshot_csv "$OUTDIR/samples.csv" "$snap"
    TARGET_CONNS=$((IDLE_CONNS + ACTIVE_CONNS))
    target="$(meta_value target_conns "$TARGET_CONNS")"
    max_mb="$(meta_value max_mb_per_conn "$MAX_MB_PER_CONN")"
    max_slope="$(meta_value max_slope_mb_per_hour "$MAX_SLOPE_MB_PER_HOUR")"
    max_err="$(meta_value max_errors "$MAX_ERRORS")"
    max_to="$(meta_value max_timeouts "$MAX_TIMEOUTS")"
    expected="$(meta_value sample_interval_s "")"
    is_pos_int "$target" || target="$TARGET_CONNS"
    is_number "$max_mb" || max_mb="$MAX_MB_PER_CONN"
    is_number "$max_slope" || max_slope="$MAX_SLOPE_MB_PER_HOUR"
    is_nonneg_int "$max_err" || max_err="$MAX_ERRORS"
    is_nonneg_int "$max_to" || max_to="$MAX_TIMEOUTS"
    ANALYZER_ARGS=(--csv "$snap" --summary-json "$OUTDIR/summary.json"
        --target-conns "$target"
        --max-mb-per-conn "$max_mb"
        --max-slope-mb-per-hour "$max_slope"
        --max-errors "$max_err"
        --max-timeouts "$max_to")
    if [ -n "$expected" ]; then
        ANALYZER_ARGS+=(--expected-sample-interval "$expected")
    fi
    if [ -s "$OUTDIR/run-meta.json" ]; then
        ANALYZER_ARGS+=(--metadata "$OUTDIR/run-meta.json")
    fi
    log_msg "collect: analyzing ${snap} -> ${OUTDIR}/summary.json (target=${target} max_mb_per_conn=${max_mb} max_slope_mb_per_hour=${max_slope} max_errors=${max_err} max_timeouts=${max_to})"
    set +e
    "$PYTHON_BIN" "$ANALYZER" "${ANALYZER_ARGS[@]}"
    rc=$?
    set -e
    exit "$rc"
}

main() {
    parse_args "$@"
    if [ "$FORCE_COLLECT" = "1" ] && [ "$MODE" != "collect" ]; then
        usage_error "--force is only valid with --collect"
    fi
    validate_config
    case "$MODE" in
        dry-run)
            dry_run_plan
            exit 0 ;;
        status)
            OUTDIR="${OUTDIR:-}"
            status_mode
            exit 0 ;;
        collect)
            OUTDIR="${OUTDIR:-}"
            collect_mode ;;
        run)
            run_soak_mode ;;
        *)
            usage_error "unknown mode: ${MODE}" ;;
    esac
}

main "$@"
