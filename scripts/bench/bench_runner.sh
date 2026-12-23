#!/usr/bin/env bash
# bench_runner.sh - in-container driver for scripts/bench/bench_gate.sh.
#
# Intended to run as the unprivileged postgres user inside a digest-pinned
# postgres:18 container with --network none, a read-only repo and artifact
# mount, and a writable work directory. It:
#   1. validates the pgrust artifact layout and records SHA-256 hashes,
#   2. initdb's a fresh disposable cluster under --work-dir and starts pgrust
#      on a Unix socket only (listen_addresses=''),
#   3. runs the deterministic synthetic analytics suite on pgrcolumnar and
#      heap plus official pgbench tpcb-like OLTP via reproducible_bench.sh,
#   4. captures server peak RSS / cgroup limits, stops the server, and writes
#      runner.env (key=value) plus logs for host-side report generation.
#
# Bash 3.2 compatible; shellcheck-clean. No host ports, no network, no writes
# outside --work-dir/--out-dir.

set -euo pipefail

ARTIFACT_DIR="/artifacts"
REPO_DIR="/repo"
WORK_DIR="/work/run"
OUT_DIR="/work/out"
ITERATIONS=5
WARMUP=2
SCALE=1
SEED="w11-v1"
TRANSACTIONS=500
RUN_TIMEOUT=300
PG_BIN=""

PORT=55432
DATABASE="pgrust_bench"
SERVER_PID=""
SERVER_STARTED=0
ENV_WRITTEN=0
STATUS="fail"
FAIL_REASON=""
SERVER_RSS_VMHWM_KB="unknown"
SERVER_RSS_VMRSS_KB="unknown"
SERVER_THREADS="unknown"
SERVER_UPTIME_SECONDS="unknown"
TOTAL_START=$(date +%s)

usage() {
    cat <<'EOF'
bench_runner.sh - bounded in-container benchmark workload runner

Usage:
  scripts/bench/bench_runner.sh --artifact-dir DIR --work-dir DIR --out-dir DIR [options]

Options:
  --artifact-dir DIR    Extracted pgrust artifact root with bin/{postgres,initdb,psql,share/}
  --repo-dir DIR        Repository root with scripts/bench/reproducible_bench.sh
  --work-dir DIR        Disposable directory for initdb data/socket/logs
  --out-dir DIR         Output directory for runner.env, logs, workloads/
  --pg-bin DIR          Official PostgreSQL 18 client tools (default: /usr/lib/postgresql/18/bin)
  --iterations N        Timed repetitions (default: 5)
  --warmup N            Untimed warmups (default: 2)
  --scale N             Fixture/pgbench scale (fixed gate checksums require 1)
  --seed TEXT           Fixture seed (fixed gate checksums require w11-v1)
  --transactions N      pgbench transactions per client per run (default: 500)
  --duration SECONDS    Per-workload timeout (default: 300)
  --help, -h            Show this help and exit

This script only starts a Unix-socket pgrust server inside a disposable
cluster; it never connects over TCP and never touches host data.
EOF
}

usage_error() {
    echo "bench_runner: usage error: $*" >&2
    exit 2
}

die() {
    FAIL_REASON="$*"
    echo "bench_runner: error: $*" >&2
    exit 1
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --artifact-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; ARTIFACT_DIR="$2"; shift 2 ;;
            --repo-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; REPO_DIR="$2"; shift 2 ;;
            --work-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; WORK_DIR="$2"; shift 2 ;;
            --out-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; OUT_DIR="$2"; shift 2 ;;
            --pg-bin) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; PG_BIN="$2"; shift 2 ;;
            --iterations) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; ITERATIONS="$2"; shift 2 ;;
            --warmup) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; WARMUP="$2"; shift 2 ;;
            --scale) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; SCALE="$2"; shift 2 ;;
            --seed) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; SEED="$2"; shift 2 ;;
            --transactions) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; TRANSACTIONS="$2"; shift 2 ;;
            --duration) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; RUN_TIMEOUT="$2"; shift 2 ;;
            *) usage_error "unknown option: $1" ;;
        esac
    done
    require_uint() { is_uint "$2" || usage_error "$1 must be a non-negative integer (got '$2')"; }
    require_uint --iterations "$ITERATIONS"
    require_uint --warmup "$WARMUP"
    require_uint --scale "$SCALE"
    require_uint --transactions "$TRANSACTIONS"
    require_uint --duration "$RUN_TIMEOUT"
    [ "$ITERATIONS" -ge 1 ] || usage_error "--iterations must be >= 1"
    [ "$SCALE" -eq 1 ] || usage_error "--scale must be 1 for the fixed gate checksum workload (got '$SCALE')"
    [ "$SEED" = "w11-v1" ] || usage_error "--seed must be w11-v1 for the fixed gate checksum workload (got '$SEED')"
    [ "$TRANSACTIONS" -ge 1 ] || usage_error "--transactions must be >= 1"
    [ "$RUN_TIMEOUT" -ge 10 ] || usage_error "--duration must be >= 10 seconds"
    case "$SEED" in
        *[!A-Za-z0-9._-]*) usage_error "--seed contains unsafe characters" ;;
    esac
}

kv() {
    local key="$1" value="$2"
    value="$(printf '%s' "$value" | tr '\n\r' '  ')"
    printf '%s=%s\n' "$key" "$value" >> "$ENV_TMP"
}

write_env() {
    [ "$ENV_WRITTEN" -eq 1 ] && return 0
    ENV_WRITTEN=1
    mkdir -p "$OUT_DIR" 2>/dev/null || true
    ENV_TMP="$OUT_DIR/runner.env.tmp"
    : > "$ENV_TMP"
    kv RUNNER_SCHEMA_VERSION 1
    kv RUNNER_STATUS "$STATUS"
    kv RUNNER_FAIL_REASON "$FAIL_REASON"
    kv RUNNER_FINISHED_AT_UTC "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    kv RUNNER_REQUESTED_ITERATIONS "$ITERATIONS"
    kv RUNNER_REQUESTED_WARMUP "$WARMUP"
    kv RUNNER_REQUESTED_SCALE "$SCALE"
    kv RUNNER_REQUESTED_SEED "$SEED"
    kv RUNNER_REQUESTED_TRANSACTIONS "$TRANSACTIONS"
    kv RUNNER_WALL_SECONDS "$(( $(date +%s) - TOTAL_START ))"
    kv ARTIFACT_POSTGRES_SHA256 "${ART_POSTGRES_SHA:-unknown}"
    kv ARTIFACT_INITDB_SHA256 "${ART_INITDB_SHA:-unknown}"
    kv ARTIFACT_PSQL_SHA256 "${ART_PSQL_SHA:-unknown}"
    kv ARTIFACT_SHARE_BKI_SHA256 "${ART_BKI_SHA:-unknown}"
    kv ARTIFACT_BUILD_INFO_SHA256 "${ART_BUILD_INFO_SHA:-unknown}"
    kv BUILD_INFO_COMMIT "${BUILD_INFO_COMMIT:-}"
    kv BUILD_INFO_VERSION "${BUILD_INFO_VERSION:-}"
    kv BUILD_INFO_PROFILE "${BUILD_INFO_PROFILE:-}"
    kv BUILD_INFO_FEATURES "${BUILD_INFO_FEATURES:-}"
    kv BUILD_INFO_TARGET "${BUILD_INFO_TARGET:-}"
    kv BUILD_INFO_DIRTY "${BUILD_INFO_DIRTY:-}"
    kv CONTAINER_ARCH "${CONTAINER_ARCH:-unknown}"
    kv CONTAINER_KERNEL "${CONTAINER_KERNEL:-unknown}"
    kv CONTAINER_OS "${CONTAINER_OS:-unknown}"
    kv CONTAINER_CPU_COUNT "${CONTAINER_CPU_COUNT:-unknown}"
    kv CONTAINER_CPU_MODEL "${CONTAINER_CPU_MODEL:-unknown}"
    kv CONTAINER_MEMORY_TOTAL "${CONTAINER_MEMORY_TOTAL:-unknown}"
    kv CGROUP_CPU_MAX "${CGROUP_CPU_MAX:-unknown}"
    kv CGROUP_MEMORY_MAX "${CGROUP_MEMORY_MAX:-unknown}"
    kv CGROUP_MEMORY_PEAK_BYTES "${CGROUP_MEMORY_PEAK_BYTES:-unknown}"
    kv SERVER_VERSION "${SERVER_VERSION:-}"
    kv PSQL_VERSION "${PSQL_VERSION:-}"
    kv PGBENCH_VERSION "${PGBENCH_VERSION:-}"
    kv SERVER_PID "${SERVER_PID:-}"
    kv SERVER_UPTIME_SECONDS "$SERVER_UPTIME_SECONDS"
    kv SERVER_RSS_VMHWM_KB "$SERVER_RSS_VMHWM_KB"
    kv SERVER_RSS_VMRSS_KB "$SERVER_RSS_VMRSS_KB"
    kv SERVER_THREADS "$SERVER_THREADS"
    kv ULIMIT_STACK_KB "${ULIMIT_STACK_KB:-unknown}"
    mv "$ENV_TMP" "$OUT_DIR/runner.env"
}

cleanup() {
    local rc=$?
    local i=0
    if [ "$SERVER_STARTED" -eq 1 ] && [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -TERM "$SERVER_PID" 2>/dev/null || true
        while [ "$i" -lt 50 ] && kill -0 "$SERVER_PID" 2>/dev/null; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -KILL "$SERVER_PID" 2>/dev/null || true
        fi
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    if [ -f "$WORK_DIR/initdb.log" ]; then
        cp "$WORK_DIR/initdb.log" "$OUT_DIR/initdb.log" 2>/dev/null || true
    fi
    if [ -f "$WORK_DIR/server.log" ]; then
        cp "$WORK_DIR/server.log" "$OUT_DIR/server.log" 2>/dev/null || true
    fi
    if [ "$rc" -ne 0 ] && [ "$STATUS" = "ok" ]; then
        STATUS="fail"
        [ -n "$FAIL_REASON" ] || FAIL_REASON="runner exited with status $rc"
    fi
    write_env || true
    exit "$rc"
}
trap cleanup EXIT

run_bounded() {
    if command -v timeout >/dev/null 2>&1; then
        timeout --signal=TERM --kill-after=5 "$RUN_TIMEOUT" "$@"
    else
        "$@"
    fi
}

collect_env() {
    CONTAINER_ARCH="$(uname -m 2>/dev/null || echo unknown)"
    CONTAINER_KERNEL="$(uname -r 2>/dev/null || echo unknown)"
    CONTAINER_OS="unknown"
    if [ -r /etc/os-release ]; then
        CONTAINER_OS="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release | head -n 1)"
    fi
    CONTAINER_CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo unknown)"
    CONTAINER_CPU_MODEL="$(awk -F: '/^model name/ { sub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null || true)"
    CONTAINER_MEMORY_TOTAL="$(awk '/^MemTotal:/ { printf "%s kB", $2; exit }' /proc/meminfo 2>/dev/null || true)"
    CGROUP_CPU_MAX="unknown"
    [ -r /sys/fs/cgroup/cpu.max ] && CGROUP_CPU_MAX="$(cat /sys/fs/cgroup/cpu.max 2>/dev/null || echo unknown)"
    CGROUP_MEMORY_MAX="unknown"
    [ -r /sys/fs/cgroup/memory.max ] && CGROUP_MEMORY_MAX="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo unknown)"
    CGROUP_MEMORY_PEAK_BYTES="unknown"
    [ -r /sys/fs/cgroup/memory.peak ] && CGROUP_MEMORY_PEAK_BYTES="$(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo unknown)"
    ULIMIT_STACK_KB="$(ulimit -s 2>/dev/null || echo unknown)"
}

capture_artifact() {
    local bin="$ARTIFACT_DIR/bin"
    [ -d "$ARTIFACT_DIR" ] || die "artifact directory not found: $ARTIFACT_DIR"
    [ -x "$bin/postgres" ] || die "artifact missing executable bin/postgres under $ARTIFACT_DIR"
    [ -x "$bin/initdb" ] || die "artifact missing executable bin/initdb under $ARTIFACT_DIR"
    [ -x "$bin/psql" ] || die "artifact missing executable bin/psql under $ARTIFACT_DIR"
    [ -f "$bin/share/postgres.bki" ] || die "artifact missing bin/share/postgres.bki under $ARTIFACT_DIR"
    ART_POSTGRES_SHA="$(sha256sum "$bin/postgres" | awk '{print $1}')"
    ART_INITDB_SHA="$(sha256sum "$bin/initdb" | awk '{print $1}')"
    ART_PSQL_SHA="$(sha256sum "$bin/psql" | awk '{print $1}')"
    ART_BKI_SHA="$(sha256sum "$bin/share/postgres.bki" | awk '{print $1}')"
    ART_BUILD_INFO_SHA="unknown"
    BUILD_INFO_COMMIT=""
    BUILD_INFO_VERSION=""
    BUILD_INFO_PROFILE=""
    BUILD_INFO_FEATURES=""
    BUILD_INFO_TARGET=""
    BUILD_INFO_DIRTY=""
    local info=""
    if [ -f "$ARTIFACT_DIR/BUILD_INFO.json" ]; then
        info="$ARTIFACT_DIR/BUILD_INFO.json"
    elif [ -f "$ARTIFACT_DIR/../BUILD_INFO.json" ]; then
        info="$ARTIFACT_DIR/../BUILD_INFO.json"
    fi
    if [ -n "$info" ]; then
        ART_BUILD_INFO_SHA="$(sha256sum "$info" | awk '{print $1}')"
        cp "$info" "$OUT_DIR/artifact-build-info.json" 2>/dev/null || true
        BUILD_INFO_COMMIT="$(sed -n 's/.*"commit"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$info" | head -n 1)"
        BUILD_INFO_VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$info" | head -n 1)"
        BUILD_INFO_PROFILE="$(sed -n 's/.*"profile"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$info" | head -n 1)"
        BUILD_INFO_FEATURES="$(sed -n 's/.*"features"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$info" | head -n 1)"
        BUILD_INFO_TARGET="$(sed -n 's/.*"target"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$info" | head -n 1)"
        BUILD_INFO_DIRTY="$(sed -n 's/.*"dirty"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p' "$info" | head -n 1)"
    fi
}

run_workload() {
    local name="$1" log out
    shift
    out="$OUT_DIR/workloads/$name"
    log="$OUT_DIR/workloads/${name}.driver.log"
    mkdir -p "$out"
    echo "bench_runner: workload=$name"
    if ! run_bounded bash "$REPO_DIR/scripts/bench/reproducible_bench.sh" \
        --host "$SOCK" --port "$PORT" --user postgres --database "$DATABASE" \
        --pg-bin "$PG_BIN" --scale "$SCALE" --seed "$SEED" \
        --warmups "$WARMUP" --reps "$ITERATIONS" --output "$out" "$@" \
        >"$log" 2>&1; then
        tail -n 80 "$log" >&2 || true
        die "workload $name failed (see $OUT_DIR/workloads/${name}.driver.log)"
    fi
    [ -f "$out/results.json" ] || die "workload $name did not produce results.json"
    [ -f "$out/metadata.json" ] || die "workload $name did not produce metadata.json"
}

main() {
    parse_args "$@"
    mkdir -p "$OUT_DIR" "$OUT_DIR/workloads" "$WORK_DIR/data" "$WORK_DIR/sock" "$WORK_DIR/home" "$WORK_DIR/tmp"
    collect_env
    capture_artifact
    if [ -z "$PG_BIN" ]; then
        if [ -x /usr/lib/postgresql/18/bin/psql ] && [ -x /usr/lib/postgresql/18/bin/pgbench ]; then
            PG_BIN=/usr/lib/postgresql/18/bin
        elif command -v psql >/dev/null 2>&1 && command -v pgbench >/dev/null 2>&1; then
            PG_BIN="$(dirname "$(command -v psql)")"
        else
            die "official PostgreSQL 18 psql/pgbench not found (pass --pg-bin DIR)"
        fi
    fi
    [ -x "$PG_BIN/psql" ] || die "psql not executable in --pg-bin=$PG_BIN"
    [ -x "$PG_BIN/pgbench" ] || die "pgbench not executable in --pg-bin=$PG_BIN"
    PSQL_VERSION="$("$PG_BIN/psql" --version 2>/dev/null | head -n 1 || true)"
    PGBENCH_VERSION="$("$PG_BIN/pgbench" --version 2>/dev/null | head -n 1 || true)"

    export HOME="$WORK_DIR/home"
    export TMPDIR="$WORK_DIR/tmp"
    export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/bin/share"
    export RUST_MIN_STACK=33554432
    ulimit -s 65520 2>/dev/null || true
    ULIMIT_STACK_KB="$(ulimit -s 2>/dev/null || echo unknown)"

    SOCK="$WORK_DIR/sock"
    echo "bench_runner: initdb"
    if ! "$ARTIFACT_DIR/bin/initdb" -D "$WORK_DIR/data" --no-locale --encoding UTF8 -U postgres -A trust \
        >"$WORK_DIR/initdb.log" 2>&1; then
        tail -n 60 "$WORK_DIR/initdb.log" >&2 || true
        die "initdb failed"
    fi

    echo "bench_runner: starting server (unix socket only)"
    "$ARTIFACT_DIR/bin/postgres" -D "$WORK_DIR/data" -k "$SOCK" -p "$PORT" \
        -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 \
        -c shared_buffers=128MB -c max_worker_processes=8 \
        -c max_parallel_workers=8 -c max_parallel_workers_per_gather=2 \
        >"$WORK_DIR/server.log" 2>&1 &
    SERVER_PID=$!
    SERVER_STARTED=1

    local ready=0 i=0
    while [ "$i" -lt 150 ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            tail -n 80 "$WORK_DIR/server.log" >&2 || true
            die "server exited during startup"
        fi
        if "$PG_BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -d postgres -X -q -At \
            -v ON_ERROR_STOP=1 -c 'SELECT 1' >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 0.2
        i=$((i + 1))
    done
    [ "$ready" -eq 1 ] || { tail -n 80 "$WORK_DIR/server.log" >&2 || true; die "server did not become ready"; }

    SERVER_VERSION="$("$PG_BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -d postgres -X -q -At \
        -v ON_ERROR_STOP=1 -c 'SELECT version()')"
    case "$SERVER_VERSION" in
        *pgrust*) ;;
        *) die "artifact server did not report pgrust: $SERVER_VERSION" ;;
    esac

    if ! "$PG_BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -d postgres -X -q -At \
        -v ON_ERROR_STOP=1 -c "CREATE DATABASE $DATABASE" >"$OUT_DIR/createdb.log" 2>&1; then
        cat "$OUT_DIR/createdb.log" >&2
        die "failed to create disposable test database $DATABASE"
    fi

    run_workload analytics_columnar --suite analytics --storage columnar --schema w189_col --init
    run_workload analytics_heap --suite analytics --storage heap --schema w189_heap --init
    run_workload oltp --suite oltp --storage heap --schema w189_oltp --init \
        --clients 1 --threads 1 --transactions "$TRANSACTIONS" \
        --protocol simple --oltp-workload tpcb-like --random-seed 42

    # Capture server memory/uptime before stopping the server.
    if [ -r "/proc/$SERVER_PID/status" ]; then
        SERVER_RSS_VMHWM_KB="$(awk '/^VmHWM:/ { print $2; exit }' "/proc/$SERVER_PID/status")"
        SERVER_RSS_VMRSS_KB="$(awk '/^VmRSS:/ { print $2; exit }' "/proc/$SERVER_PID/status")"
        SERVER_THREADS="$(awk '/^Threads:/ { print $2; exit }' "/proc/$SERVER_PID/status")"
    fi
    SERVER_UPTIME_SECONDS="$(ps -o etimes= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || true)"
    [ -n "$SERVER_UPTIME_SECONDS" ] || SERVER_UPTIME_SECONDS="unknown"
    [ -r /sys/fs/cgroup/memory.peak ] && CGROUP_MEMORY_PEAK_BYTES="$(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo unknown)"

    STATUS="ok"
    echo "bench_runner: complete"
}

main "$@"
