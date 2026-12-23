#!/usr/bin/env bash
# bench_gate.sh — reproducible bounded performance gate for pgrust.
#
# Runs the deterministic synthetic analytics suite (pgrcolumnar + heap) and
# official pgbench tpcb-like OLTP against a pgrust artifact inside a
# digest-pinned, network-disabled, non-root postgres:18 container; validates
# exact query result checksums/row counts and raw timed outputs; writes a
# deterministic JSON report (pgrust-bench-gate-report-v1) + Markdown summary;
# optionally compares against a checked-in or supplied baseline.
#
# Default policy: correctness + completeness + report are fail-closed.
# Performance regression thresholds are report-only unless
# --enforce-regression is supplied (and are skipped for noisy/incomparable
# hardware per docs/production/performance-gates.md).
#
# Bash 3.2 compatible; shellcheck-clean. Exit codes: 0 pass, 1 gate failure,
# 2 usage error.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPORT_PY="$SCRIPT_DIR/bench_gate_report.py"
SUMMARY_SCRIPT="$SCRIPT_DIR/reproducible_bench.sh"
RUNNER_SCRIPT="$SCRIPT_DIR/bench_runner.sh"
EXPECTED_CHECKSUMS="$PROJECT_ROOT/benchmarks/queries/expected-checksums.json"
EXPECTED_RESULTS_DIR="$PROJECT_ROOT/benchmarks/queries/expected-results"
DEFAULT_BASELINE="$PROJECT_ROOT/benchmarks/baselines/linux-arm64-smoke.json"
DEFAULT_IMAGE="postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"
GATE_VERSION="1.0"

MODE="run"
FROM_RAW=""
ARTIFACT_DIR=""
WORK_DIR=""
EVIDENCE_DIR=""
ITERATIONS=5
WARMUP=2
DURATION=300
TRANSACTIONS=500
BASELINE=""
REQUIRE_BASELINE=0
MAX_REGRESSION_PCT="25"
ENFORCE_REGRESSION=0
NOISE_CV_PCT="10"
LATENCY_FLOOR_MS="1"
P95_FLOOR_MS="2"
THROUGHPUT_FLOOR_TPS="100"
KEEP=0
DOCKER_IMAGE="$DEFAULT_IMAGE"
HISTORY=""
CONTAINER_NAME=""

usage() {
    cat <<'EOF'
bench_gate.sh - reproducible bounded pgrust benchmark gate

Usage:
  scripts/bench/bench_gate.sh [options]
  scripts/bench/bench_gate.sh --check [options]
  scripts/bench/bench_gate.sh --dry-run [options]
  scripts/bench/bench_gate.sh --from-raw RAW_DIR [options]
  scripts/bench/bench_gate.sh --help

Modes:
  (default)             Run the bounded benchmark inside Docker (postgres:18
                        digest-pinned image, --user postgres, --network none,
                        no published ports), validate correctness, write report.
  --check               Offline validation of repo assets, digest-pinned image,
                        optional --artifact-dir, and optional/required baseline.
                        Does not contact Docker or write files.
  --dry-run             Print the resolved Docker/workload/baseline plan; writes
                        no files and starts no container.
  --from-raw RAW_DIR    Re-validate/report a previously produced raw runner
                        directory (offline replay; no Docker). Artifact is still
                        required for provenance. Used by offline tests.

Options:
  --artifact-dir DIR    pgrust artifact root containing bin/{postgres,initdb,
                        psql,share/}, OR a directory containing a single
                        pgrust-*.tar.gz release tarball (auto-extracted into the
                        work dir for run mode). Required for run/from-raw.
  --work-dir DIR        Disposable work dir (default: mktemp under TMPDIR or /tmp)
  --evidence-dir DIR    Evidence output directory for report.json, report.md,
                        raw/ (default: ./bench-results/gate-<UTC>-<pid>)
  --iterations N        Timed repetitions per query/workload (default: 5)
  --warmup N            Untimed warmups per query/workload (default: 2)
  --duration SECONDS    Bounded wall-clock timeout for the container run
                        (default: 300, min: 10, max: 1800)
  --transactions N      pgbench transactions per client per run (default: 500)
  --baseline FILE       Baseline JSON to compare against (validated fail-closed;
                        checksum mismatch always fails; performance comparison
                        report-only unless --enforce-regression)
  --require-baseline    Fail closed if no readable baseline is available; with
                        no --baseline, uses benchmarks/baselines/linux-arm64-smoke.json
  --max-regression-pct N
                        Latency increase / throughput drop percent threshold
                        (default: 25)
  --enforce-regression  Fail the gate when a non-noisy, comparable metric
                        exceeds --max-regression-pct AND the absolute floor.
                        Default is report-only.
  --noise-cv-pct N      CV threshold marking samples noisy/inconclusive
                        (default: 10; noisy comparisons are skipped, not failed)
  --latency-floor-ms N  Absolute p50/avg latency floor (default: 1 ms)
  --p95-floor-ms N      Absolute p95/p99 latency floor (default: 2 ms)
  --throughput-floor-tps N
                        Absolute OLTP throughput floor (default: 100 tps)
  --keep                Keep the work directory after the run
  --docker-image REF    Digest-pinned image repo@sha256:<64hex> (default:
                        postgres@sha256:5bf055c7...37fae579, postgres:18)
  --history FILE        Append one JSONL history record per gate report
  --help, -h            Show this help and exit

Workload (fixed deterministic smoke-v1, not ClickBench/TPC):
  scale=1, seed=w11-v1 => 200,000 events + 2,000 tenants per analytics run.
  - analytics_columnar: 8 queries on pgrcolumnar (checksum + golden timed output)
  - analytics_heap:      8 queries on pgrust heap
  - oltp:                pgbench tpcb-like, 1 client/1 thread, simple protocol
  Exact result SHA-256/row counts come from benchmarks/queries/expected-checksums.json
  and expected-results/*.result; any mismatch/missing data fails closed.

Outputs:
  report.json   pgrust-bench-gate-report-v1 (sorted keys, deterministic schema)
  report.md     Human-readable summary
  raw/          runner.env, driver metadata/results/CSV, raw psql/pgbench logs

Limits:
  The checked-in linux-arm64-smoke baseline is local Observed reference
  evidence from a shared host over a tiny synthetic fixture, NOT a universal
  SLA. Enable --enforce-regression only on a dedicated pinned runner.
EOF
}

usage_error() {
    echo "bench_gate: usage error: $*" >&2
    echo "Try --help for usage." >&2
    exit 2
}

fail() {
    echo "bench_gate: error: $*" >&2
    exit 1
}

note() {
    echo "bench_gate: $*"
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_number() {
    awk -v v="${1:-}" 'BEGIN { if (v ~ /^[0-9]+(\.[0-9]+)?$/) exit 0; exit 1 }'
}

require_uint() {
    is_uint "$2" || usage_error "$1 must be a non-negative integer (got '$2')"
}

require_number() {
    is_number "$2" || usage_error "$1 must be a non-negative number (got '$2')"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --check)
                [ "$MODE" = "run" ] || usage_error "--check cannot be combined with other modes"
                MODE="check"; shift ;;
            --dry-run|--plan)
                [ "$MODE" = "run" ] || usage_error "--dry-run cannot be combined with other modes"
                MODE="dry-run"; shift ;;
            --from-raw)
                [ "$#" -ge 2 ] || usage_error "--from-raw requires a value"
                [ "$MODE" = "run" ] || usage_error "--from-raw cannot be combined with other modes"
                MODE="from-raw"; FROM_RAW="$2"; shift 2 ;;
            --artifact-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; ARTIFACT_DIR="$2"; shift 2 ;;
            --work-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; WORK_DIR="$2"; shift 2 ;;
            --evidence-dir) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; EVIDENCE_DIR="$2"; shift 2 ;;
            --iterations) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; ITERATIONS="$2"; shift 2 ;;
            --warmup) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; WARMUP="$2"; shift 2 ;;
            --duration) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; DURATION="$2"; shift 2 ;;
            --transactions) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; TRANSACTIONS="$2"; shift 2 ;;
            --baseline) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; BASELINE="$2"; shift 2 ;;
            --require-baseline) REQUIRE_BASELINE=1; shift ;;
            --max-regression-pct) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; MAX_REGRESSION_PCT="$2"; shift 2 ;;
            --enforce-regression|--fail-on-regression) ENFORCE_REGRESSION=1; shift ;;
            --noise-cv-pct) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; NOISE_CV_PCT="$2"; shift 2 ;;
            --latency-floor-ms) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; LATENCY_FLOOR_MS="$2"; shift 2 ;;
            --p95-floor-ms) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; P95_FLOOR_MS="$2"; shift 2 ;;
            --throughput-floor-tps) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; THROUGHPUT_FLOOR_TPS="$2"; shift 2 ;;
            --keep) KEEP=1; shift ;;
            --docker-image) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; DOCKER_IMAGE="$2"; shift 2 ;;
            --history) [ "$#" -ge 2 ] || usage_error "$1 requires a value"; HISTORY="$2"; shift 2 ;;
            --) shift; break ;;
            *) usage_error "unknown option: $1" ;;
        esac
    done

    require_uint --iterations "$ITERATIONS"
    require_uint --warmup "$WARMUP"
    require_uint --duration "$DURATION"
    require_uint --transactions "$TRANSACTIONS"
    require_uint --throughput-floor-tps "$THROUGHPUT_FLOOR_TPS"
    require_number --max-regression-pct "$MAX_REGRESSION_PCT"
    require_number --noise-cv-pct "$NOISE_CV_PCT"
    require_number --latency-floor-ms "$LATENCY_FLOOR_MS"
    require_number --p95-floor-ms "$P95_FLOOR_MS"
    [ "$ITERATIONS" -ge 1 ] || usage_error "--iterations must be >= 1"
    [ "$DURATION" -ge 10 ] || usage_error "--duration must be >= 10 seconds"
    [ "$DURATION" -le 1800 ] || usage_error "--duration must be <= 1800 seconds (bounded gate)"
    [ "$TRANSACTIONS" -ge 1 ] || usage_error "--transactions must be >= 1"

    case "$DOCKER_IMAGE" in
        *@sha256:*) ;;
        *) usage_error "--docker-image must be digest-pinned as repo@sha256:<64hex> (got '$DOCKER_IMAGE')" ;;
    esac
    local digest="${DOCKER_IMAGE##*@sha256:}"
    case "$digest" in
        ''|*[!0-9a-f]*) usage_error "--docker-image digest must be 64 lowercase hex characters" ;;
    esac
    [ "${#digest}" -eq 64 ] || usage_error "--docker-image digest must be 64 hex characters"

    if [ "$REQUIRE_BASELINE" -eq 1 ] && [ -z "$BASELINE" ]; then
        BASELINE="$DEFAULT_BASELINE"
    fi
    if [ "$MODE" = "run" ] || [ "$MODE" = "from-raw" ]; then
        [ -n "$ARTIFACT_DIR" ] || usage_error "--artifact-dir is required for $MODE mode (fail-closed required artifact)"
    fi
    if [ "$MODE" = "from-raw" ]; then
        [ -d "$FROM_RAW" ] || usage_error "--from-raw directory not found: $FROM_RAW"
    fi
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    else
        fail "no sha256 tool found (need sha256sum, shasum or openssl)"
    fi
}

# Staged artifact globals (set by resolve_artifact).
ART_KIND=""
ART_INPUT=""
ART_ROOT=""
ART_TARBALL_SHA=""
ART_POSTGRES_SHA=""
ART_INITDB_SHA=""
ART_PSQL_SHA=""
ART_BKI_SHA=""
ART_PRIMARY_SHA=""
ART_BUILD_INFO_JSON="{}"

validate_artifact_dir() {
    local root="$1"
    [ -x "$root/bin/postgres" ] || fail "artifact missing executable bin/postgres: $root"
    [ -x "$root/bin/initdb" ] || fail "artifact missing executable bin/initdb: $root"
    [ -x "$root/bin/psql" ] || fail "artifact missing executable bin/psql: $root"
    [ -f "$root/bin/share/postgres.bki" ] || fail "artifact missing bin/share/postgres.bki: $root"
}

record_artifact_hashes() {
    local root="$1"
    validate_artifact_dir "$root"
    ART_POSTGRES_SHA="$(sha256_file "$root/bin/postgres")"
    ART_INITDB_SHA="$(sha256_file "$root/bin/initdb")"
    ART_PSQL_SHA="$(sha256_file "$root/bin/psql")"
    ART_BKI_SHA="$(sha256_file "$root/bin/share/postgres.bki")"
    if [ "$ART_KIND" = "tarball" ]; then
        ART_PRIMARY_SHA="$ART_TARBALL_SHA"
    else
        ART_PRIMARY_SHA="$ART_POSTGRES_SHA"
    fi
    local info=""
    if [ -f "$root/BUILD_INFO.json" ]; then
        info="$root/BUILD_INFO.json"
    elif [ -f "$root/../BUILD_INFO.json" ]; then
        info="$root/../BUILD_INFO.json"
    fi
    if [ -n "$info" ]; then
        ART_BUILD_INFO_JSON="$(python3 -c '
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    data = {}
keys = ("schema_version","name","version","tag","commit","target","platform","profile","features","dirty","source_date_epoch","source_date_utc","rustc","cargo")
out = {k: data[k] for k in keys if k in data}
print(json.dumps(out, sort_keys=True))
' "$info")"
    else
        ART_BUILD_INFO_JSON="{}"
    fi
}

# resolve_artifact <stage_dir|-->
# For run mode stage_dir is provided and the artifact is copied/extracted there
# with world-readable permissions for the non-root container user. For
# check/dry-run no files are written.
resolve_artifact() {
    local stage_dir="$1"
    [ -n "$ARTIFACT_DIR" ] || fail "--artifact-dir is required"
    [ -d "$ARTIFACT_DIR" ] || fail "artifact directory not found: $ARTIFACT_DIR"
    ART_INPUT="$(basename "$ARTIFACT_DIR")"
    ART_TARBALL_SHA=""
    ART_BUILD_INFO_JSON="{}"
    if [ -x "$ARTIFACT_DIR/bin/postgres" ] && [ -d "$ARTIFACT_DIR/bin" ]; then
        ART_KIND="directory"
        if [ "$stage_dir" != "--" ]; then
            mkdir -p "$stage_dir"
            cp -R "$ARTIFACT_DIR/." "$stage_dir/"
            chmod -R a+rX "$stage_dir"
            ART_ROOT="$stage_dir"
            record_artifact_hashes "$ART_ROOT"
        else
            validate_artifact_dir "$ARTIFACT_DIR"
            ART_ROOT="$ARTIFACT_DIR"
            record_artifact_hashes "$ART_ROOT"
        fi
        return 0
    fi
    # Otherwise expect exactly one pgrust-*.tar.gz release tarball.
    local tar_count=0 tar_path="" f
    for f in "$ARTIFACT_DIR"/*.tar.gz; do
        if [ -f "$f" ]; then
            tar_count=$((tar_count + 1))
            tar_path="$f"
        fi
    done
    [ "$tar_count" -ge 1 ] || fail "artifact dir has neither bin/postgres nor a pgrust-*.tar.gz tarball: $ARTIFACT_DIR"
    [ "$tar_count" -eq 1 ] || fail "multiple *.tar.gz files in $ARTIFACT_DIR; pass an artifact dir with bin/ or a directory with one tarball"
    ART_KIND="tarball"
    ART_TARBALL_SHA="$(sha256_file "$tar_path")"
    ART_PRIMARY_SHA="$ART_TARBALL_SHA"
    if [ "$stage_dir" = "--" ]; then
        local listing
        listing="$(tar tzf "$tar_path")" || fail "cannot read artifact tarball: $tar_path"
        grep -Eq '(^|/)(bin/postgres|postgres)$' <<< "$listing" || fail "artifact tarball missing postgres binary: $tar_path"
        grep -Eq '(^|/)bin/initdb$' <<< "$listing" || fail "artifact tarball missing initdb binary: $tar_path"
        grep -Eq '(^|/)bin/psql$' <<< "$listing" || fail "artifact tarball missing psql binary: $tar_path"
        grep -Eq '(^|/)bin/share/postgres\.bki$' <<< "$listing" || fail "artifact tarball missing bin/share/postgres.bki: $tar_path"
        ART_ROOT=""
        ART_POSTGRES_SHA=""
        ART_INITDB_SHA=""
        ART_PSQL_SHA=""
        ART_BKI_SHA=""
        return 0
    fi
    mkdir -p "$stage_dir"
    tar xzf "$tar_path" -C "$stage_dir"
    local found=""
    found="$(find "$stage_dir" -maxdepth 4 -type f -path '*/bin/postgres' | head -n 1)"
    [ -n "$found" ] || fail "extracted artifact has no bin/postgres: $tar_path"
    ART_ROOT="$(dirname "$(dirname "$found")")"
    chmod -R a+rX "$ART_ROOT"
    record_artifact_hashes "$ART_ROOT"
}

check_assets() {
    [ -f "$SUMMARY_SCRIPT" ] || fail "missing $SUMMARY_SCRIPT"
    [ -f "$RUNNER_SCRIPT" ] || fail "missing $RUNNER_SCRIPT"
    [ -f "$REPORT_PY" ] || fail "missing $REPORT_PY"
    [ -f "$EXPECTED_CHECKSUMS" ] || fail "missing $EXPECTED_CHECKSUMS"
    [ -d "$EXPECTED_RESULTS_DIR" ] || fail "missing $EXPECTED_RESULTS_DIR"
    [ -f "$PROJECT_ROOT/benchmarks/queries/fixture.sql" ] || fail "missing benchmarks/queries/fixture.sql"
    local qf qbase golden_count=0 q_count=0
    for qf in "$PROJECT_ROOT/benchmarks/queries/queries"/*.sql; do
        [ -f "$qf" ] || continue
        q_count=$((q_count + 1))
        qbase="$(basename "$qf" .sql)"
        [ -f "$EXPECTED_RESULTS_DIR/$qbase.result" ] || fail "missing golden expected result for query $qbase"
    done
    [ "$q_count" -ge 1 ] || fail "no query files under benchmarks/queries/queries"
    for qf in "$EXPECTED_RESULTS_DIR"/*.result; do
        [ -f "$qf" ] && golden_count=$((golden_count + 1))
    done
    [ "$golden_count" -eq "$q_count" ] || fail "expected-results count ($golden_count) != query count ($q_count)"
    local py_args=(check-assets --expected-checksums "$EXPECTED_CHECKSUMS" --expected-dir "$EXPECTED_RESULTS_DIR")
    if [ -n "$BASELINE" ]; then
        py_args+=(--baseline "$BASELINE")
    fi
    if [ "$REQUIRE_BASELINE" -eq 1 ]; then
        py_args+=(--require-baseline)
    fi
    python3 "$REPORT_PY" "${py_args[@]}"
}

collect_host_facts() {
    HOST_SYSNAME="$(uname -s 2>/dev/null || echo unknown)"
    HOST_RELEASE="$(uname -r 2>/dev/null || echo unknown)"
    HOST_MACHINE="$(uname -m 2>/dev/null || echo unknown)"
    HOST_CPU_MODEL=""
    if command -v sysctl >/dev/null 2>&1; then
        HOST_CPU_MODEL="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
    fi
    if [ -z "$HOST_CPU_MODEL" ] && [ -r /proc/cpuinfo ]; then
        HOST_CPU_MODEL="$(awk -F: '/^model name/ { sub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo)"
    fi
    [ -n "$HOST_CPU_MODEL" ] || HOST_CPU_MODEL="$(uname -p 2>/dev/null || echo unknown)"
    HOST_CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    if [ -z "$HOST_CPU_COUNT" ] && command -v sysctl >/dev/null 2>&1; then
        HOST_CPU_COUNT="$(sysctl -n hw.ncpu 2>/dev/null || true)"
    fi
    [ -n "$HOST_CPU_COUNT" ] || HOST_CPU_COUNT="unknown"
    HOST_MEMORY="unknown"
    if command -v sysctl >/dev/null 2>&1; then
        local mem_bytes
        mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || true)"
        [ -n "$mem_bytes" ] && HOST_MEMORY="$mem_bytes bytes"
    elif [ -r /proc/meminfo ]; then
        HOST_MEMORY="$(awk '/^MemTotal:/ { printf "%s kB", $2; exit }' /proc/meminfo)"
    fi
    HOST_OS="$HOST_SYSNAME $HOST_RELEASE"
    if command -v sw_vers >/dev/null 2>&1; then
        HOST_OS="$(sw_vers -productName 2>/dev/null || true) $(sw_vers -productVersion 2>/dev/null || true)"
    elif [ -r /etc/os-release ]; then
        local os_line
        os_line="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release | head -n 1)"
        [ -n "$os_line" ] && HOST_OS="$os_line"
    fi
    if command -v git >/dev/null 2>&1 && git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        SOURCE_COMMIT="$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
        SOURCE_BRANCH="$(git -C "$PROJECT_ROOT" symbolic-ref --short -q HEAD 2>/dev/null || echo detached)"
        local dirty_count
        dirty_count="$(git -C "$PROJECT_ROOT" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ')"
        if [ "${dirty_count:-0}" -gt 0 ]; then
            SOURCE_DIRTY="true"
        else
            SOURCE_DIRTY="false"
        fi
    else
        SOURCE_COMMIT="${BENCH_GATE_SOURCE_COMMIT:-unknown}"
        SOURCE_BRANCH="unknown"
        SOURCE_DIRTY="${BENCH_GATE_SOURCE_DIRTY:-false}"
    fi
    IMAGE_ID="unknown"
    if [ -n "${IMAGE_ID_AFTER:-}" ]; then
        IMAGE_ID="$IMAGE_ID_AFTER"
    elif command -v docker >/dev/null 2>&1; then
        IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$DOCKER_IMAGE" 2>/dev/null || echo unknown)"
    fi
}

write_run_config() {
    local config_path="$1" raw_dir="$2" run_id="$3" generated_at="$4"
    BG_CONFIG_PATH="$config_path" BG_RAW_DIR="$raw_dir" BG_RUN_ID="$run_id" BG_GENERATED_AT="$generated_at" \
    BG_EXPECTED_CHECKSUMS="$EXPECTED_CHECKSUMS" BG_EXPECTED_RESULTS_DIR="$EXPECTED_RESULTS_DIR" \
    BG_BASELINE="$BASELINE" BG_BASELINE_REQUIRED="$REQUIRE_BASELINE" \
    BG_ARTIFACT_INPUT="$ART_INPUT" BG_ARTIFACT_KIND="$ART_KIND" BG_ARTIFACT_PRIMARY="$ART_PRIMARY_SHA" \
    BG_ARTIFACT_TARBALL="$ART_TARBALL_SHA" BG_BUILD_INFO="$ART_BUILD_INFO_JSON" \
    BG_ART_POSTGRES="$ART_POSTGRES_SHA" BG_ART_INITDB="$ART_INITDB_SHA" BG_ART_PSQL="$ART_PSQL_SHA" BG_ART_BKI="$ART_BKI_SHA" \
    BG_SOURCE_COMMIT="$SOURCE_COMMIT" BG_SOURCE_BRANCH="$SOURCE_BRANCH" BG_SOURCE_DIRTY="$SOURCE_DIRTY" \
    BG_HOST_SYSNAME="$HOST_SYSNAME" BG_HOST_RELEASE="$HOST_RELEASE" BG_HOST_MACHINE="$HOST_MACHINE" \
    BG_HOST_OS="$HOST_OS" BG_HOST_CPU_MODEL="$HOST_CPU_MODEL" BG_HOST_CPU_COUNT="$HOST_CPU_COUNT" BG_HOST_MEMORY="$HOST_MEMORY" \
    BG_IMAGE_REF="$DOCKER_IMAGE" BG_IMAGE_ID="$IMAGE_ID" \
    BG_ITERATIONS="$ITERATIONS" BG_WARMUP="$WARMUP" BG_TRANSACTIONS="$TRANSACTIONS" BG_DURATION="$DURATION" \
    BG_MAX_REGRESSION_PCT="$MAX_REGRESSION_PCT" BG_ENFORCE_REGRESSION="$ENFORCE_REGRESSION" \
    BG_NOISE_CV_PCT="$NOISE_CV_PCT" BG_LATENCY_FLOOR="$LATENCY_FLOOR_MS" BG_P95_FLOOR="$P95_FLOOR_MS" \
    BG_THROUGHPUT_FLOOR="$THROUGHPUT_FLOOR_TPS" \
    python3 - <<'PY'
import json, os, pathlib

def b(name):
    return os.environ.get(name, "") == "1"

def integer(name, default):
    try:
        return int(os.environ.get(name, ""))
    except ValueError:
        return default

def flt(name, default):
    try:
        return float(os.environ.get(name, ""))
    except ValueError:
        return default

baseline = os.environ.get("BG_BASELINE", "")
config = {
    "run_id": os.environ["BG_RUN_ID"],
    "generated_at_utc": os.environ["BG_GENERATED_AT"],
    "expected_checksums": os.environ["BG_EXPECTED_CHECKSUMS"],
    "expected_results_dir": os.environ["BG_EXPECTED_RESULTS_DIR"],
    "baseline_path": baseline,
    "baseline_path_basename": os.path.basename(baseline) if baseline else "",
    "baseline_required": b("BG_BASELINE_REQUIRED"),
    "comparison": {
        "max_regression_pct": flt("BG_MAX_REGRESSION_PCT", 25.0),
        "enforce_regression": b("BG_ENFORCE_REGRESSION"),
        "noise_cv_pct": flt("BG_NOISE_CV_PCT", 10.0),
        "latency_floor_ms": flt("BG_LATENCY_FLOOR", 1.0),
        "p95_floor_ms": flt("BG_P95_FLOOR", 2.0),
        "throughput_floor_tps": flt("BG_THROUGHPUT_FLOOR", 100.0),
    },
    "source": {
        "commit": os.environ.get("BG_SOURCE_COMMIT", "unknown"),
        "branch": os.environ.get("BG_SOURCE_BRANCH", "unknown"),
        "dirty_tracked_files": os.environ.get("BG_SOURCE_DIRTY", "false") == "true",
    },
    "artifact": {
        "input": os.environ.get("BG_ARTIFACT_INPUT", ""),
        "kind": os.environ.get("BG_ARTIFACT_KIND", ""),
        "primary_sha256": os.environ.get("BG_ARTIFACT_PRIMARY", ""),
        "tarball_sha256": os.environ.get("BG_ARTIFACT_TARBALL", ""),
        "binaries": {
            "postgres_sha256": os.environ.get("BG_ART_POSTGRES", ""),
            "initdb_sha256": os.environ.get("BG_ART_INITDB", ""),
            "psql_sha256": os.environ.get("BG_ART_PSQL", ""),
            "share_postgres_bki_sha256": os.environ.get("BG_ART_BKI", ""),
        },
        "build_info": json.loads(os.environ.get("BG_BUILD_INFO", "{}") or "{}"),
    },
    "host": {
        "sysname": os.environ.get("BG_HOST_SYSNAME", "unknown"),
        "release": os.environ.get("BG_HOST_RELEASE", "unknown"),
        "machine": os.environ.get("BG_HOST_MACHINE", "unknown"),
        "os": os.environ.get("BG_HOST_OS", "unknown"),
        "cpu_model": os.environ.get("BG_HOST_CPU_MODEL", "unknown"),
        "cpu_logical_count": os.environ.get("BG_HOST_CPU_COUNT", "unknown"),
        "memory_total": os.environ.get("BG_HOST_MEMORY", "unknown"),
    },
    "image": {
        "ref": os.environ.get("BG_IMAGE_REF", ""),
        "id": os.environ.get("BG_IMAGE_ID", "unknown"),
    },
    "config": {
        "workload_name": "w11-synthetic-smoke-v1",
        "scale": 1,
        "seed": "w11-v1",
        "iterations": integer("BG_ITERATIONS", 3),
        "warmup": integer("BG_WARMUP", 1),
        "transactions_per_client": integer("BG_TRANSACTIONS", 500),
        "duration_seconds": integer("BG_DURATION", 300),
        "docker_network": "none",
        "container_user": "postgres",
        "container_cpus": "4",
        "container_memory": "4g",
        "docker_image": os.environ.get("BG_IMAGE_REF", ""),
        "runner": "scripts/bench/bench_gate.sh + bench_runner.sh + reproducible_bench.sh",
    },
}
pathlib.Path(os.environ["BG_CONFIG_PATH"]).write_text(
    json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
}

run_with_timeout() {
    local seconds="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout --signal=TERM --kill-after=10 "$seconds" "$@"
        return $?
    fi
    "$@" &
    local cmd_pid=$!
    local waited=0
    while [ "$waited" -lt "$seconds" ]; do
        if ! kill -0 "$cmd_pid" 2>/dev/null; then
            wait "$cmd_pid"
            return $?
        fi
        sleep 1
        waited=$((waited + 1))
    done
    kill -TERM "$cmd_pid" 2>/dev/null || true
    sleep 2
    kill -KILL "$cmd_pid" 2>/dev/null || true
    wait "$cmd_pid" 2>/dev/null || true
    return 124
}

cleanup() {
    if [ -n "$CONTAINER_NAME" ]; then
        if command -v docker >/dev/null 2>&1; then
            docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
        fi
    fi
    if [ "$KEEP" -eq 0 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

run_docker_gate() {
    local work="$1" evidence="$2"
    command -v docker >/dev/null 2>&1 || fail "docker is required for run mode (use --check/--dry-run/--from-raw offline)"
    docker info >/dev/null 2>&1 || fail "docker daemon is not available"

    local stage="$work/artifact"
    resolve_artifact "$stage"
    [ -n "$ART_ROOT" ] || fail "internal error: artifact root not resolved"

    img_id=""
    img_id="$(docker image inspect --format '{{.Id}}' "$DOCKER_IMAGE" 2>/dev/null || true)"
    if [ -z "$img_id" ]; then
        note "pulling digest-pinned image $DOCKER_IMAGE"
        docker pull "$DOCKER_IMAGE" >/dev/null 2>&1 || fail "failed to pull digest-pinned image $DOCKER_IMAGE"
        img_id="$(docker image inspect --format '{{.Id}}' "$DOCKER_IMAGE" 2>/dev/null || true)"
    fi
    IMAGE_ID="${img_id:-unknown}"

    mkdir -p "$work/run" "$work/out"
    chmod 0777 "$work" "$work/run" "$work/out"
    CONTAINER_NAME="pgrust-bench-gate-$$-$(date -u +%H%M%S)"

    local raw="$work/out"
    local run_id
    run_id="gate-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    local generated_at
    generated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    collect_host_facts
    write_run_config "$work/run-config.json" "$raw" "$run_id" "$generated_at"

    note "running bounded benchmark in $DOCKER_IMAGE (user postgres, --network none, timeout ${DURATION}s)"
    note "artifact: kind=$ART_KIND primary_sha256=$ART_PRIMARY_SHA build_commit=$(printf '%s' "$ART_BUILD_INFO_JSON" | sed -n 's/.*"commit": "\([^"]*\)".*/\1/p')"
    local rc=0
    set +e
    run_with_timeout "$DURATION" docker run --rm --name "$CONTAINER_NAME" \
        --user postgres \
        --network none \
        --cpus 4 --memory 4g --memory-swap 4g \
        --security-opt no-new-privileges \
        -e HOME=/work/run/home \
        -e TMPDIR=/work/run/tmp \
        -v "$PROJECT_ROOT:/repo:ro" \
        -v "$ART_ROOT:/artifacts:ro" \
        -v "$work:/work:rw" \
        -w /work \
        "$DOCKER_IMAGE" \
        bash /repo/scripts/bench/bench_runner.sh \
            --artifact-dir /artifacts \
            --repo-dir /repo \
            --work-dir /work/run \
            --out-dir /work/out \
            --pg-bin /usr/lib/postgresql/18/bin \
            --iterations "$ITERATIONS" \
            --warmup "$WARMUP" \
            --scale 1 --seed w11-v1 \
            --transactions "$TRANSACTIONS" \
            --duration "$DURATION" \
        >"$work/runner.log" 2>&1
    rc=$?
    set -e
    # Container is removed by --rm on normal completion; cleanup trap covers
    # timeout/signal paths. Clear name so cleanup does not touch anything else.
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    CONTAINER_NAME=""

    if [ "$rc" -ne 0 ]; then
        local msg="docker run exited with status $rc"
        if [ "$rc" -eq 124 ]; then
            msg="bounded timeout ${DURATION}s exceeded (docker run killed)"
            printf 'FAILURE_RC=%s\nFAILURE_TIMEOUT=true\nFAILURE_MESSAGE=%s\n' "$rc" "$msg" > "$raw/failure.env"
        else
            printf 'FAILURE_RC=%s\nFAILURE_TIMEOUT=false\nFAILURE_MESSAGE=%s\n' "$rc" "$msg" > "$raw/failure.env"
        fi
        tail -n 80 "$work/runner.log" >&2 || true
    fi
    cp "$work/runner.log" "$raw/runner.log" 2>/dev/null || true

    mkdir -p "$evidence"
    cp -R "$raw" "$evidence/raw"
    if [ -f "$evidence/raw/runner.log" ] && [ "$rc" -eq 0 ]; then
        note "container run completed: $(tail -n 1 "$evidence/raw/runner.log" 2>/dev/null || true)"
    fi
    local report_rc=0
    set +e
    python3 "$REPORT_PY" report \
        --raw-dir "$evidence/raw" \
        --evidence-dir "$evidence" \
        --config "$work/run-config.json" \
        --history "$HISTORY"
    report_rc=$?
    set -e
    if [ "$report_rc" -ne 0 ]; then
        exit "$report_rc"
    fi
    if [ "$KEEP" -eq 1 ]; then
        note "kept work dir: $work"
    fi
}

run_from_raw_gate() {
    local work="$1" evidence="$2"
    resolve_artifact "$work/artifact"
    local run_id
    run_id="gate-replay-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    local generated_at
    generated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    collect_host_facts
    mkdir -p "$work" "$evidence"
    write_run_config "$work/run-config.json" "$FROM_RAW" "$run_id" "$generated_at"
    if [ "$(cd "$FROM_RAW" && pwd)" != "$(cd "$evidence" && pwd)/raw" ]; then
        mkdir -p "$evidence/raw"
        cp -R "$FROM_RAW/." "$evidence/raw/"
    fi
    local report_rc=0
    set +e
    python3 "$REPORT_PY" report \
        --raw-dir "$evidence/raw" \
        --evidence-dir "$evidence" \
        --config "$work/run-config.json" \
        --history "$HISTORY"
    report_rc=$?
    set -e
    exit "$report_rc"
}

main() {
    parse_args "$@"
    if [ "$MODE" = "check" ]; then
        check_assets
        if [ -n "$ARTIFACT_DIR" ]; then
            resolve_artifact "--"
            note "artifact check OK: kind=$ART_KIND primary_sha256=$ART_PRIMARY_SHA"
        fi
        note "check OK (offline; no Docker contacted, no files written)"
        exit 0
    fi
    if [ "$MODE" = "dry-run" ]; then
        check_assets
        if [ -n "$ARTIFACT_DIR" ]; then
            resolve_artifact "--"
            note "artifact plan: kind=$ART_KIND primary_sha256=$ART_PRIMARY_SHA"
        else
            note "artifact plan: --artifact-dir not supplied (required for run mode)"
        fi
        echo "bench_gate.sh v$GATE_VERSION plan (dry-run: no files written, no server started, no Docker run)"
        echo "plan: image=$DOCKER_IMAGE"
        echo "plan: workload=w11-synthetic-smoke-v1 scale=1 seed=w11-v1 iterations=$ITERATIONS warmup=$WARMUP transactions=$TRANSACTIONS duration=${DURATION}s"
        echo "plan: docker run --rm --name pgrust-bench-gate-<id> --user postgres --network none --cpus 4 --memory 4g --memory-swap 4g --security-opt no-new-privileges -v <repo>:/repo:ro -v <artifact>:/artifacts:ro -v <work>:/work:rw -w /work $DOCKER_IMAGE bash /repo/scripts/bench/bench_runner.sh --artifact-dir /artifacts --repo-dir /repo --work-dir /work/run --out-dir /work/out --pg-bin /usr/lib/postgresql/18/bin --iterations $ITERATIONS --warmup $WARMUP --scale 1 --seed w11-v1 --transactions $TRANSACTIONS --duration $DURATION"
        echo "plan: baseline=${BASELINE:-<none>} require_baseline=$REQUIRE_BASELINE enforce_regression=$ENFORCE_REGRESSION max_regression_pct=$MAX_REGRESSION_PCT noise_cv_pct=$NOISE_CV_PCT latency_floor_ms=$LATENCY_FLOOR_MS p95_floor_ms=$P95_FLOOR_MS throughput_floor_tps=$THROUGHPUT_FLOOR_TPS"
        echo "plan: evidence_dir=${EVIDENCE_DIR:-<default ./bench-results/gate-UTC-pid>}"
        echo "plan: report schema=pgrust-bench-gate-report-v1; raw logs copied to evidence/raw/"
        exit 0
    fi

    # Run/from-raw: validate repo assets + baseline format before executing.
    check_assets
    if [ -z "$EVIDENCE_DIR" ]; then
        EVIDENCE_DIR="$PWD/bench-results/gate-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    fi
    if [ -d "$EVIDENCE_DIR" ]; then
        if [ -n "$(ls -A "$EVIDENCE_DIR" 2>/dev/null || true)" ]; then
            fail "evidence dir must be empty or absent: $EVIDENCE_DIR (use --history for append-only runs)"
        fi
    fi
    if [ -z "$WORK_DIR" ]; then
        WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-bench-gate.XXXXXX")"
    else
        mkdir -p "$WORK_DIR"
    fi
    case "$(cd "$EVIDENCE_DIR" 2>/dev/null && pwd || echo "$EVIDENCE_DIR")" in
        "$(cd "$WORK_DIR" && pwd)"|"$(cd "$WORK_DIR" && pwd)"/*)
            fail "--evidence-dir must not be inside --work-dir" ;;
    esac
    if [ "$MODE" = "from-raw" ]; then
        run_from_raw_gate "$WORK_DIR" "$EVIDENCE_DIR"
    else
        run_docker_gate "$WORK_DIR" "$EVIDENCE_DIR"
    fi
}

main "$@"
