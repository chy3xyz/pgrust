#!/usr/bin/env bash
# linux_container_soak.sh — disposable-cluster Linux soak launcher.
#
# Runs inside a Linux container as an unprivileged user. It creates a fresh
# initdb cluster, starts pgrust with the documented Linux soak settings,
# drives scripts/soak/soak_long.sh (which wraps connection_soak.sh with
# checkpoints/status/collect), then stops only its own server and records
# container-meta.json. Intended to be started detached (e.g. docker exec -d)
# with the run directory bind-mounted and persistent.
#
# It does not install packages, edit sysctls, or write outside --run-dir.
# Workload is read-only (validated by connection_soak.sh).
#
# Expected artifact layout: <artifact-dir>/bin/{postgres,initdb,psql,share/}.
# The server profile matches W45/W123/W128 Linux soak runs:
#   max_connections=6000, shared_buffers=16MB, io_method=sync,
#   max_stack_depth=60000, log_connections/disconnections=off,
#   log_min_messages=debug1 (default), server ulimit -n 1048576, -s 65520,
#   RUST_MIN_STACK=33554432, client ulimit -n 65536.
#
# Bash 3.2 compatible; shellcheck-clean; Python 3 stdlib used for metadata.

set -euo pipefail

EX_USAGE=2
EX_PREREQ=3

RUN_DIR="/out/run"
ARTIFACT_DIR="/artifacts"
REPO_DIR="/repo"
DURATION_RAW="24h"
DURATION_SECONDS=86400
IDLE_CONNS=5000
ACTIVE_CONNS=0
RAMP_STEPS=5
RAMP_INTERVAL=15
SAMPLE_INTERVAL=30
CHECKPOINT_INTERVAL=300
PORT=55432
PG_BIN_OPT=""
LOG_MIN_MESSAGES="debug1"
DRY_RUN=0
MODE="run"
FORCE_COLLECT=0

EXTRA_ARGS=()
SERVER_PID=""
SOAK_RC=""
STARTED_EPOCH=0
STARTED_ISO=""
PYTHON_BIN=""
SERVER_STARTED=0
META_WRITTEN=0

usage() {
    cat <<'EOF'
Usage:
  scripts/soak/linux_container_soak.sh [OPTIONS] [-- EXTRA_SOAK_LONG_OPTIONS]
  scripts/soak/linux_container_soak.sh --dry-run [OPTIONS]
  scripts/soak/linux_container_soak.sh --status [--run-dir DIR] [--repo-dir DIR]
  scripts/soak/linux_container_soak.sh --collect [--run-dir DIR] [--repo-dir DIR] [--force]
  scripts/soak/linux_container_soak.sh --help

Disposable-cluster Linux soak launcher for use inside a container (run as an
unprivileged user). Creates a fresh cluster under --run-dir, starts pgrust
with the documented Linux soak profile, runs scripts/soak/soak_long.sh, and
stops the server on exit. Never modifies host data or sysctls.

Options:
  --run-dir DIR            Container run directory (default: /out/run; must
                           be absent or empty; holds data/, soak/, logs)
  --artifact-dir DIR       Artifact root with bin/{postgres,initdb,psql,share}
                           (default: /artifacts)
  --repo-dir DIR           Repo/worktree with scripts/soak (default: /repo)
  --duration DUR           Soak hold duration (default: 24h; s/m/h/d suffix)
  --idle-conns N           Idle connections (default: 5000)
  --active-conns N         Active read-only connections (default: 0)
  --ramp-steps N           Ramp steps (default: 5)
  --ramp-interval SEC      Seconds between ramp steps (default: 15)
  --sample-interval SEC    CSV sample interval (default: 30)
  --checkpoint-interval DUR
                           Checkpoint summary interval (default: 300s)
  --port PORT              Loopback server port (default: 55432)
  --pg-bin DIR             Client bin dir with psql+pgbench (default: auto:
                           /usr/lib/postgresql/18/bin when both exist)
  --log-min-messages LEVEL Server log_min_messages (default: debug1)
  --dry-run, --plan        Print resolved plan; delegate to
                           soak_long.sh --dry-run; do not initdb/start server
  --status                 Delegate to soak_long.sh --status for
                           RUN_DIR/soak (read-only; no server start)
  --collect                Delegate to soak_long.sh --collect for
                           RUN_DIR/soak (writes/snapshots summary.json)
  --force                  With --collect only: forward --force to soak_long
  --help, -h               Show this help and exit
  --                       Remaining arguments are forwarded verbatim to
                           soak_long.sh/connection_soak.sh (e.g.
                           --max-mb-per-conn, --active-query, --allow-over-max-connections)

Outputs under --run-dir:
  initdb.log, server.log, server.pid, soak-driver.stdout.log
  soak/                     soak_long.sh connection_soak output
                            (samples.csv, summary.json, run-meta.json,
                             checkpoints/, long-soak-meta.json, ...)
  container-meta.json       config, artifact hashes, rc, timings, env

Exit codes follow soak_long.sh/connection_soak.sh (0 pass, 1 threshold fail,
2 usage, 3 prerequisite/runtime; signals 128+n). The server is stopped by an
EXIT trap; the container itself can remain running when launched via a
separate detached exec.
EOF
}

log_msg() {
    printf '[%s] container_soak: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2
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
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir)
                [ "$#" -ge 2 ] || usage_error "--run-dir requires a value"
                RUN_DIR="$2"; shift 2 ;;
            --artifact-dir)
                [ "$#" -ge 2 ] || usage_error "--artifact-dir requires a value"
                ARTIFACT_DIR="$2"; shift 2 ;;
            --repo-dir)
                [ "$#" -ge 2 ] || usage_error "--repo-dir requires a value"
                REPO_DIR="$2"; shift 2 ;;
            --duration)
                [ "$#" -ge 2 ] || usage_error "--duration requires a value"
                parse_duration "$2" "--duration"
                DURATION_SECONDS="$PARSED_SECONDS"; DURATION_RAW="$2"; shift 2 ;;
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
            --sample-interval)
                [ "$#" -ge 2 ] || usage_error "--sample-interval requires a value"
                parse_duration "$2" "--sample-interval"
                SAMPLE_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --checkpoint-interval)
                [ "$#" -ge 2 ] || usage_error "--checkpoint-interval requires a value"
                parse_duration "$2" "--checkpoint-interval"
                CHECKPOINT_INTERVAL="$PARSED_SECONDS"; shift 2 ;;
            --port)
                [ "$#" -ge 2 ] || usage_error "--port requires a value"
                PORT="$2"; shift 2 ;;
            --pg-bin)
                [ "$#" -ge 2 ] || usage_error "--pg-bin requires a value"
                PG_BIN_OPT="$2"; shift 2 ;;
            --log-min-messages)
                [ "$#" -ge 2 ] || usage_error "--log-min-messages requires a value"
                LOG_MIN_MESSAGES="$2"; shift 2 ;;
            --dry-run|--plan)
                [ "$MODE" = "run" ] || usage_error "--dry-run cannot be combined with --status/--collect"
                DRY_RUN=1; shift ;;
            --status)
                if [ "$DRY_RUN" = "1" ]; then
                    usage_error "--dry-run cannot be combined with --status/--collect"
                fi
                [ "$MODE" = "run" ] || usage_error "--status cannot be combined with another mode"
                MODE="status"; shift ;;
            --collect)
                if [ "$DRY_RUN" = "1" ]; then
                    usage_error "--dry-run cannot be combined with --status/--collect"
                fi
                [ "$MODE" = "run" ] || usage_error "--collect cannot be combined with another mode"
                MODE="collect"; shift ;;
            --force)
                FORCE_COLLECT=1; shift ;;
            --help|-h)
                usage; exit 0 ;;
            --)
                shift
                while [ "$#" -gt 0 ]; do
                    EXTRA_ARGS+=("$1"); shift
                done ;;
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
    is_nonneg_int "$IDLE_CONNS" || usage_error "--idle-conns must be non-negative"
    is_nonneg_int "$ACTIVE_CONNS" || usage_error "--active-conns must be non-negative"
    [ $((IDLE_CONNS + ACTIVE_CONNS)) -gt 0 ] || usage_error "at least one of --idle-conns/--active-conns must be > 0"
    is_pos_int "$RAMP_STEPS" || usage_error "--ramp-steps must be positive"
    is_nonneg_int "$RAMP_INTERVAL" || usage_error "--ramp-interval must be non-negative"
    is_pos_int "$SAMPLE_INTERVAL" || usage_error "--sample-interval must be > 0"
    is_pos_int "$CHECKPOINT_INTERVAL" || usage_error "--checkpoint-interval must be > 0"
    is_pos_int "$DURATION_SECONDS" || usage_error "--duration must be > 0"
    if [ -n "$PG_BIN_OPT" ] && [ ! -d "$PG_BIN_OPT" ]; then
        usage_error "--pg-bin directory does not exist: $PG_BIN_OPT"
    fi
}

resolve_pg_bin() {
    if [ -n "$PG_BIN_OPT" ]; then
        printf '%s\n' "$PG_BIN_OPT"
        return 0
    fi
    if [ -x "/usr/lib/postgresql/18/bin/psql" ] && [ -x "/usr/lib/postgresql/18/bin/pgbench" ]; then
        printf '%s\n' "/usr/lib/postgresql/18/bin"
        return 0
    fi
    return 0
}

build_soak_args() {
    local pg_bin="$1" pattern
    SOAK_ARGS=(--host 127.0.0.1 --port "$PORT" --user postgres --db postgres
        --idle-conns "$IDLE_CONNS" --active-conns "$ACTIVE_CONNS"
        --ramp-steps "$RAMP_STEPS" --ramp-interval "$RAMP_INTERVAL"
        --duration "$DURATION_RAW"
        --sample-interval "$SAMPLE_INTERVAL"
        --checkpoint-interval "$CHECKPOINT_INTERVAL"
        --data-dir "$DATA_DIR"
        --server-log "$SERVER_LOG"
        --output-dir "$SOAK_OUT")
    pattern="postgres -D $DATA_DIR"
    SOAK_ARGS+=(--pgrep-pattern "$pattern")
    if [ -n "$pg_bin" ]; then
        SOAK_ARGS+=(--pg-bin "$pg_bin")
    fi
    if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
        SOAK_ARGS+=("${EXTRA_ARGS[@]}")
    fi
}

dry_run_plan() {
    local art_bin="$ARTIFACT_DIR/bin" pg_bin
    echo "linux_container_soak.sh plan (dry-run: no initdb, no server started, no files written)"
    echo "  run_dir=${RUN_DIR}"
    echo "  artifact_dir=${ARTIFACT_DIR} (bin=${art_bin})"
    echo "  repo_dir=${REPO_DIR}"
    echo "  connections: idle=${IDLE_CONNS} active=${ACTIVE_CONNS} total=$((IDLE_CONNS + ACTIVE_CONNS))"
    echo "  duration=${DURATION_RAW} (${DURATION_SECONDS}s) sample=${SAMPLE_INTERVAL}s checkpoint=${CHECKPOINT_INTERVAL}s"
    echo "  ramp=${RAMP_STEPS}x${RAMP_INTERVAL}s; port=${PORT}; log_min_messages=${LOG_MIN_MESSAGES}"
    echo "  server profile: max_connections=6000 shared_buffers=16MB io_method=sync max_stack_depth=60000"
    echo "  server env: RUST_MIN_STACK=33554432 ulimit -n 1048576 ulimit -s 65520"
    echo "  client: ulimit -n 65536; pg_bin=${pg_bin:-<auto/PATH>}"
    echo "  outputs: ${RUN_DIR}/{initdb.log,server.log,container-meta.json} and ${RUN_DIR}/soak/{samples.csv,summary.json,checkpoints/...}"
    local warn=0
    if [ -n "$ARTIFACT_DIR" ] && [ ! -d "$ARTIFACT_DIR" ]; then
        echo "  WARNING: artifact dir missing: ${ARTIFACT_DIR}"; warn=$((warn + 1))
    fi
    if [ -f "$RUN_DIR" ] || { [ -d "$RUN_DIR" ] && [ -n "$(ls -A "$RUN_DIR" 2>/dev/null || true)" ]; }; then
        echo "  WARNING: run_dir exists and is non-empty (run mode will refuse): ${RUN_DIR}"; warn=$((warn + 1))
    fi
    if [ "$(id -u)" = "0" ]; then
        echo "  WARNING: running as root; initdb refuses root, run as an unprivileged user"; warn=$((warn + 1))
    fi
    if [ "$warn" -eq 0 ]; then echo "  (no environment warnings)"; fi
    echo
    echo "Delegating to soak_long.sh --dry-run:"
    echo
    DATA_DIR="${RUN_DIR}/data"
    SOAK_OUT="${RUN_DIR}/soak"
    SERVER_LOG="${RUN_DIR}/server.log"
    # Do not mkdir; only dry-run the wrapper.
    if [ -f "$REPO_DIR/scripts/soak/soak_long.sh" ]; then
        pg_bin="$(resolve_pg_bin)"
        build_soak_args "$pg_bin"
        bash "$REPO_DIR/scripts/soak/soak_long.sh" --dry-run "${SOAK_ARGS[@]}"
    else
        echo "  scripts/soak/soak_long.sh not found under ${REPO_DIR} (repo mount missing?)"
        return 3
    fi
}

# Invoked indirectly from cleanup/write paths.
# shellcheck disable=SC2329
write_container_meta() {
    local rc="$1" status="$2" art_bin="$ARTIFACT_DIR/bin" now_iso elapsed
    [ "$META_WRITTEN" = "0" ] || return 0
    [ -n "$PYTHON_BIN" ] || return 0
    if [ -z "$RUN_DIR" ] || [ ! -d "$RUN_DIR" ]; then return 0; fi
    META_WRITTEN=1
    now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    elapsed=0
    if [ -n "$STARTED_EPOCH" ]; then elapsed=$(( $(date +%s) - STARTED_EPOCH )); fi
    "$PYTHON_BIN" - "$RUN_DIR/container-meta.json" \
        "schema=pgrust-container-soak-meta/1" \
        "status=$status" \
        "soak_rc=$rc" \
        "started_at=$STARTED_ISO" \
        "finished_at=$now_iso" \
        "elapsed_s=$elapsed" \
        "run_dir=$RUN_DIR" \
        "artifact_dir=$ARTIFACT_DIR" \
        "repo_dir=$REPO_DIR" \
        "duration_requested_s=$DURATION_SECONDS" \
        "idle_conns=$IDLE_CONNS" \
        "active_conns=$ACTIVE_CONNS" \
        "ramp_steps=$RAMP_STEPS" \
        "ramp_interval_s=$RAMP_INTERVAL" \
        "sample_interval_s=$SAMPLE_INTERVAL" \
        "checkpoint_interval_s=$CHECKPOINT_INTERVAL" \
        "port=$PORT" \
        "log_min_messages=$LOG_MIN_MESSAGES" \
        "server_pid=$SERVER_PID" \
        "server_started=$SERVER_STARTED" \
        "soak_output_dir=$RUN_DIR/soak" \
        "commit=${SOAK_COMMIT:-unknown}" \
        "pool_idle_tail_env=${PGRUST_POOL_IDLE_TAIL:-unset}" \
        "allocator_env=${PGRUST_ALLOCATOR:-unset}" \
        "bin_postgres=$art_bin/postgres" \
        "bin_initdb=$art_bin/initdb" \
        "bin_psql=$art_bin/psql" <<'PY' || true
import hashlib
import json
import os
import platform
import sys

out = sys.argv[1]
data = {}
for item in sys.argv[2:]:
    key, sep, value = item.partition("=")
    if not sep:
        continue
    if key.endswith("_s") or key in (
        "soak_rc", "idle_conns", "active_conns", "ramp_steps",
        "ramp_interval_s", "sample_interval_s", "checkpoint_interval_s",
        "port", "server_pid", "server_started", "duration_requested_s",
    ):
        try:
            data[key] = int(value)
        except ValueError:
            data[key] = value
    else:
        data[key] = value


def sha256(path):
    try:
        digest = hashlib.sha256()
        with open(path, "rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
        return digest.hexdigest()
    except OSError:
        return None


data["artifact_sha256"] = {
    "postgres": sha256(data.get("bin_postgres", "")),
    "initdb": sha256(data.get("bin_initdb", "")),
    "psql": sha256(data.get("bin_psql", "")),
}
for stale in ("bin_postgres", "bin_initdb", "bin_psql"):
    data.pop(stale, None)
data["uname"] = platform.uname()._asdict() if hasattr(platform.uname(), "_asdict") else str(platform.uname())
data["python"] = sys.version.split()[0]
try:
    with open("/proc/meminfo", "r", encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("MemTotal:"):
                data["mem_total"] = line.strip()
                break
except OSError:
    pass
data["nproc"] = os.cpu_count()


def read_json(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else None
    except (OSError, ValueError):
        return None


run_dir = data.get("run_dir", "")
soak_dir = os.path.join(run_dir, "soak")
summary = read_json(os.path.join(soak_dir, "summary.json"))
if summary is not None:
    rss = summary.get("rss") or {}
    checks = summary.get("checks") or []
    data["soak_summary"] = {
        "present": True,
        "pass": summary.get("pass"),
        "row_count": summary.get("row_count"),
        "duration_s": summary.get("duration_s"),
        "mb_per_conn": rss.get("mb_per_conn"),
        "mb_per_conn_peak": rss.get("mb_per_conn_peak"),
        "steady_mb": rss.get("steady_mb"),
        "peak_mb": rss.get("peak_mb"),
        "slope_mb_per_hour": rss.get("slope_mb_per_hour"),
        "slope_r2": rss.get("slope_r2"),
        "errors": summary.get("errors"),
        "thresholds": summary.get("thresholds"),
        "failed_checks": [
            check.get("name") for check in checks
            if isinstance(check, dict) and not check.get("passed")
        ],
    }
else:
    data["soak_summary"] = {"present": False}
long_meta = read_json(os.path.join(soak_dir, "long-soak-meta.json"))
if long_meta is not None:
    data["long_soak_meta"] = {
        "status": long_meta.get("status"),
        "driver_rc": long_meta.get("driver_rc"),
        "summary_file": long_meta.get("summary_file"),
        "checkpoints_written": long_meta.get("checkpoints_written"),
        "elapsed_s": long_meta.get("elapsed_s"),
    }
with open(out, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

# Invoked indirectly from the EXIT/signal traps.
# shellcheck disable=SC2329
cleanup() {
    local rc=$?
    trap - EXIT TERM INT HUP
    set +e
    local own_pids=()
    local pid pids pattern i any stop_status="none_running"
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        own_pids+=("$SERVER_PID")
    fi
    # Stop only the cluster under this run dir (supervisor + server child).
    # Never use a broad `pkill -x postgres`: a shared container or host may
    # run other postgres instances that must not be touched.
    if [ "$SERVER_STARTED" = "1" ] && [ -n "$DATA_DIR" ] && command -v pgrep >/dev/null 2>&1; then
        pattern="postgres -D $DATA_DIR"
        pids="$(pgrep -f "$pattern" 2>/dev/null || true)"
        while IFS= read -r pid; do
            [ -n "$pid" ] || continue
            [ "$pid" = "$$" ] && continue
            [ "$pid" = "$PPID" ] && continue
            own_pids+=("$pid")
        done <<< "$pids"
    fi
    if [ "${#own_pids[@]}" -gt 0 ]; then
        stop_status="stopped"
        for pid in "${own_pids[@]}"; do
            kill -TERM "$pid" 2>/dev/null || true
        done
        i=0
        while [ "$i" -lt 40 ]; do
            any=0
            for pid in "${own_pids[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    any=1
                    break
                fi
            done
            [ "$any" = "0" ] && break
            sleep 0.25
            i=$((i + 1))
        done
        for pid in "${own_pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                stop_status="forced_kill"
                kill -KILL "$pid" 2>/dev/null || true
            fi
        done
    fi
    if [ "$SERVER_STARTED" = "1" ]; then
        {
            echo "server_stopped_at=$(date -u +%Y-%m-%dT%H:%M:%SZ) cleanup_rc=$rc stop_status=$stop_status signaled_pids=${#own_pids[@]}"
            if [ -f "$SERVER_LOG" ]; then
                wc -l "$SERVER_LOG" 2>/dev/null || true
            fi
        } >> "${RUN_DIR}/server-stop.log" 2>/dev/null || true
    fi
    local status="aborted"
    if [ -n "$SOAK_RC" ] && { [ "$SOAK_RC" -eq 0 ] || [ "$SOAK_RC" -eq 1 ]; }; then
        status="completed"
    elif [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ] || [ "$rc" -eq 129 ]; then
        status="interrupted"
    elif [ "$DRY_RUN" = "1" ]; then
        status="dry-run"
    fi
    write_container_meta "$rc" "$status"
    exit "$rc"
}

main() {
    parse_args "$@"
    if [ "$FORCE_COLLECT" = "1" ] && [ "$MODE" != "collect" ]; then
        usage_error "--force is only valid with --collect"
    fi
    validate_config
    if [ "$MODE" = "status" ] || [ "$MODE" = "collect" ]; then
        [ -f "$REPO_DIR/scripts/soak/soak_long.sh" ] || fail_prereq "missing $REPO_DIR/scripts/soak/soak_long.sh"
        local delegate_args=(--output-dir "$RUN_DIR/soak")
        if [ "$MODE" = "collect" ] && [ "$FORCE_COLLECT" = "1" ]; then
            delegate_args+=(--force)
        fi
        exec bash "$REPO_DIR/scripts/soak/soak_long.sh" "--$MODE" "${delegate_args[@]}"
    fi
    PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
    if [ "$DRY_RUN" = "1" ]; then
        dry_run_plan
        exit 0
    fi
    [ -n "$PYTHON_BIN" ] || fail_prereq "python3 not found inside container"
    local art_bin="$ARTIFACT_DIR/bin" bin
    for bin in postgres initdb psql; do
        [ -x "$art_bin/$bin" ] || fail_prereq "missing artifact binary: $art_bin/$bin"
    done
    [ -d "$art_bin/share" ] || fail_prereq "missing artifact share dir: $art_bin/share"
    [ -f "$REPO_DIR/scripts/soak/soak_long.sh" ] || fail_prereq "missing $REPO_DIR/scripts/soak/soak_long.sh"
    [ -f "$REPO_DIR/scripts/soak/connection_soak.sh" ] || fail_prereq "missing $REPO_DIR/scripts/soak/connection_soak.sh"
    command -v pgrep >/dev/null 2>&1 || fail_prereq "pgrep not found inside container (procps)"

    if [ -e "$RUN_DIR" ]; then
        if [ ! -d "$RUN_DIR" ]; then
            fail_prereq "run path exists and is not a directory: $RUN_DIR"
        fi
        if [ -n "$(ls -A "$RUN_DIR" 2>/dev/null || true)" ]; then
            fail_prereq "refusing to reuse non-empty run directory: $RUN_DIR"
        fi
    else
        mkdir -p "$RUN_DIR"
    fi
    DATA_DIR="$RUN_DIR/data"
    SOAK_OUT="$RUN_DIR/soak"
    SERVER_LOG="$RUN_DIR/server.log"
    INITDB_LOG="$RUN_DIR/initdb.log"
    local socket_dir="$RUN_DIR/socket"
    mkdir -p "$socket_dir"

    STARTED_EPOCH="$(date +%s)"
    STARTED_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    trap cleanup EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP

    export PGRUST_PGSHAREDIR="$art_bin/share"
    if [ -d "$art_bin/share/timezone" ]; then
        export PGRUST_TZDIR="$art_bin/share/timezone"
    fi

    log_msg "initdb ${DATA_DIR}"
    set +e
    (
        ulimit -n 1048576 2>/dev/null || echo "WARNING: could not raise ulimit -n to 1048576" >&2
        ulimit -s 65520 2>/dev/null || echo "WARNING: could not raise ulimit -s to 65520" >&2
        exec "$art_bin/initdb" -D "$DATA_DIR" --no-locale --encoding UTF8 -U postgres -A trust
    ) > "$INITDB_LOG" 2>&1
    local rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: initdb failed (rc=$rc); see ${INITDB_LOG}" >&2
        tail -20 "$INITDB_LOG" >&2 || true
        exit "$EX_PREREQ"
    fi

    log_msg "starting server port=${PORT} data=${DATA_DIR} log=${SERVER_LOG}"
    (
        ulimit -n 1048576 2>/dev/null || echo "WARNING: could not raise ulimit -n to 1048576" >&2
        ulimit -s 65520 2>/dev/null || echo "WARNING: could not raise ulimit -s to 65520" >&2
        exec nohup env RUST_MIN_STACK=33554432 \
            PGRUST_PGSHAREDIR="$art_bin/share" \
            "$art_bin/postgres" -D "$DATA_DIR" \
                -c port="$PORT" -c listen_addresses=127.0.0.1 \
                -c unix_socket_directories="$socket_dir" \
                -c max_connections=6000 -c shared_buffers=16MB \
                -c io_method=sync -c max_stack_depth=60000 \
                -c log_connections=off -c log_disconnections=off \
                -c log_min_messages="$LOG_MIN_MESSAGES"
    ) > "$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    SERVER_STARTED=1
    printf '%s\n' "$SERVER_PID" > "$RUN_DIR/server.pid"

    local ready=0 i=0
    while [ "$i" -lt 300 ]; do
        if "$art_bin/psql" -X -q -h 127.0.0.1 -p "$PORT" -U postgres -d postgres \
            -c 'SELECT 1' >/dev/null 2>&1; then
            ready=1
            break
        fi
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            break
        fi
        sleep 0.2
        i=$((i + 1))
    done
    if [ "$ready" != "1" ]; then
        echo "ERROR: server did not become ready on 127.0.0.1:${PORT}; log=${SERVER_LOG}" >&2
        tail -30 "$SERVER_LOG" >&2 || true
        exit "$EX_PREREQ"
    fi
    sleep 2

    local pg_bin
    pg_bin="$(resolve_pg_bin)"
    build_soak_args "$pg_bin"
    log_msg "starting soak_long: idle=${IDLE_CONNS} active=${ACTIVE_CONNS} duration=${DURATION_RAW} sample=${SAMPLE_INTERVAL}s checkpoint=${CHECKPOINT_INTERVAL}s pg_bin=${pg_bin:-auto} out=${SOAK_OUT}"
    set +e
    (
        ulimit -n 65536 2>/dev/null || echo "WARNING: could not raise client ulimit -n to 65536" >&2
        cd "$REPO_DIR"
        exec bash "$REPO_DIR/scripts/soak/soak_long.sh" "${SOAK_ARGS[@]}"
    ) 2>&1 | tee "$RUN_DIR/soak-driver.stdout.log"
    SOAK_RC="${PIPESTATUS[0]}"
    set -e
    log_msg "soak_long exited rc=${SOAK_RC}; summary=${SOAK_OUT}/summary.json"
    exit "$SOAK_RC"
}

main "$@"
