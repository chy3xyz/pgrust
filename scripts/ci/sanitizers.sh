#!/usr/bin/env bash
# sanitizers.sh — reusable sanitizer/Miri lane matrix for pgrust.
#
# Wraps the already-validated concurrency/sanitizer gates:
#   asan, tsan      scripts/ci/concurrency-quality-gates.sh --lanes asan|tsan
#   pagepool-tsan   scripts/pagepool-tsan.sh --docker
#   miri            scripts/ci/concurrency-quality-gates.sh --lanes miri
#   ubsan           explicit GAP: rustc 1.96.0 rejects -Zsanitizer=undefined
#
# No host packages are installed. Sanitizer lanes run in a digest-pinned
# disposable Linux Docker image; Miri uses a pinned nightly toolchain that must
# already be installed locally/CI. Missing tools are never reported as PASS:
# --check prints explicit SKIP/READY annotations, and execution exits 78 (GAP)
# when the required tool or toolchain is unavailable.
#
# Bash 3.2+ compatible (macOS stock /bin/bash and Linux bash).
#
# Exit codes: 0 plan/check/list/pass, 1 failure, 2 usage error,
#             78 GAP (missing Docker/toolchain or documented-unsupported ubsan).

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)

EX_GAP=78

DOCKER_BIN="${DOCKER:-docker}"
# Digest-pinned Rust 1.96 image matching linux-regress.yml (contains rust 1.96
# and rustup; rust-src is added inside the disposable container by the wrapped
# gate scripts).
DEFAULT_DOCKER_IMAGE="rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663"
DOCKER_IMAGE="${PGRUST_SANITIZER_DOCKER_IMAGE:-$DEFAULT_DOCKER_IMAGE}"
MIRI_TOOLCHAIN="${PGRUST_MIRI_TOOLCHAIN:-nightly-2026-12-21}"
PAGEPOOL_TSAN_TIMEOUT="${PGRUST_PAGEPOOL_TSAN_TIMEOUT:-300}"

CONCURRENCY_SCRIPT="$ROOT/scripts/ci/concurrency-quality-gates.sh"
PAGEPOOL_SCRIPT="$ROOT/scripts/pagepool-tsan.sh"

MODE="run"
LANES_RAW="all"
LANES_GIVEN=0
DO_ASAN=0
DO_TSAN=0
DO_PAGEPOOL_TSAN=0
DO_MIRI=0
DO_UBSAN=0

usage() {
    cat <<'EOF'
Usage: sanitizers.sh [options]

Options:
  --lanes LIST       Comma-separated lanes (or "all"/"default" =
                     asan,tsan,pagepool-tsan,miri). Valid lanes: asan, tsan,
                     pagepool-tsan, miri, ubsan.
  --plan, --dry-run  Print the resolved lane plan and delegate dry-run
                     commands; starts no container and runs no test.
  --check            Offline configuration/prerequisite check. Verifies lane
                     scripts exist and prints READY or explicit SKIP reason
                     for each tool-dependent lane; never claims a lane passed.
  --list             List lanes and their support status.
  --docker-image REF Digest-pinned Linux Rust image for sanitizer lanes
                     (default rust@sha256:a339...; env
                     PGRUST_SANITIZER_DOCKER_IMAGE). Unpinned tags are refused.
  --miri-toolchain T Pinned nightly toolchain with miri + rust-src (default
                     nightly-2026-12-21; env PGRUST_MIRI_TOOLCHAIN).
  -h, --help         Show this help and exit 0.

Lanes:
  asan           Docker digest image: concurrency-quality-gates.sh --lanes asan
                 (pg_qsort 6 + waiter 26 pass/1 ignored, leak detection).
  tsan           Docker digest image: concurrency-quality-gates.sh --lanes tsan
                 (waiter 26 pass/1 ignored under ThreadSanitizer).
  pagepool-tsan  Docker digest image: scripts/pagepool-tsan.sh --docker
                 (34 default pagepool targets, cfg(pagepool_tsan), TSan).
  miri           Host pinned nightly toolchain: concurrency-quality-gates.sh
                 --lanes miri (27 tests; requires miri + rust-src).
  ubsan          Explicit GAP (exit 78): rustc 1.96.0 rejects
                 -Zsanitizer=undefined; no fake PASS lane exists.

Exit codes: 0 pass/plan/check/list, 1 lane failure, 2 usage error, 78 GAP.
EOF
}

list_lanes() {
    cat <<'EOF'
Sanitizer lanes in scripts/ci/sanitizers.sh:
  asan           [READY via Docker]  concurrency-quality-gates.sh --lanes asan
  tsan           [READY via Docker]  concurrency-quality-gates.sh --lanes tsan
  pagepool-tsan  [READY via Docker]  scripts/pagepool-tsan.sh --docker
  miri           [requires pinned nightly miri+rust-src]
                 concurrency-quality-gates.sh --lanes miri
  ubsan          [GAP, exit 78]      rustc 1.96.0 has no -Zsanitizer=undefined
Not wired / documented gaps:
  - full workspace sanitizer/Miri coverage (FFI/mmap/page-pool blocked crates)
  - UBSan on the pinned Rust 1.96 toolchain (explicit SKIP/GAP only)
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
    exit 2
}

gap() {
    echo "GAP: $*" >&2
    exit "$EX_GAP"
}

validate_image() {
    local ref="$1" rest hash
    case "$ref" in
        *@sha256:*) ;;
        *) usage_error "--docker-image must be digest-pinned (repo@sha256:<64 hex>); got '$ref'" ;;
    esac
    rest="${ref#*@sha256:}"
    case "$rest" in
        *@*|*:*|*/*) usage_error "--docker-image digest must be exactly 64 hex characters; got '$ref'" ;;
    esac
    hash="$rest"
    if [ "${#hash}" -ne 64 ]; then
        usage_error "--docker-image digest must be 64 hex characters; got '${#hash}' in '$ref'"
    fi
    case "$hash" in
        *[!0-9a-fA-F]*) usage_error "--docker-image digest must be hexadecimal; got '$ref'" ;;
    esac
}

select_lanes() {
    local raw="$1" item old_ifs
    [ -n "$raw" ] || usage_error "lane list must not be empty"
    old_ifs=$IFS
    IFS=,
    for item in $raw; do
        case "$item" in
            all|default)
                DO_ASAN=1
                DO_TSAN=1
                DO_PAGEPOOL_TSAN=1
                DO_MIRI=1
                ;;
            asan) DO_ASAN=1 ;;
            tsan) DO_TSAN=1 ;;
            pagepool-tsan) DO_PAGEPOOL_TSAN=1 ;;
            miri) DO_MIRI=1 ;;
            ubsan) DO_UBSAN=1 ;;
            *)
                IFS=$old_ifs
                usage_error "unknown lane '$item'"
                ;;
        esac
    done
    IFS=$old_ifs
    LANES_GIVEN=1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --list)
            list_lanes
            exit 0
            ;;
        --plan|--dry-run)
            MODE="plan"
            shift
            ;;
        --check)
            MODE="check"
            shift
            ;;
        --lanes)
            [ "$#" -ge 2 ] || usage_error "--lanes requires a value"
            select_lanes "$2"
            shift 2
            ;;
        --docker-image)
            [ "$#" -ge 2 ] || usage_error "--docker-image requires a value"
            DOCKER_IMAGE="$2"
            shift 2
            ;;
        --miri-toolchain)
            [ "$#" -ge 2 ] || usage_error "--miri-toolchain requires a value"
            MIRI_TOOLCHAIN="$2"
            shift 2
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

validate_image "$DOCKER_IMAGE"
if [ "$LANES_GIVEN" -eq 0 ]; then
    select_lanes "$LANES_RAW"
fi
[ -f "$CONCURRENCY_SCRIPT" ] || { echo "FAIL: missing $CONCURRENCY_SCRIPT" >&2; exit 1; }
[ -f "$PAGEPOOL_SCRIPT" ] || { echo "FAIL: missing $PAGEPOOL_SCRIPT" >&2; exit 1; }

docker_ready() {
    command -v "$DOCKER_BIN" >/dev/null 2>&1 || return 1
    "$DOCKER_BIN" info >/dev/null 2>&1 || return 1
    return 0
}

miri_ready() {
    command -v cargo >/dev/null 2>&1 || return 1
    cargo "+$MIRI_TOOLCHAIN" miri --version >/dev/null 2>&1 || return 1
    return 0
}

print_availability() {
    local lane="$1"
    case "$lane" in
        asan)
            if docker_ready; then echo "  asan: READY (docker: $DOCKER_BIN, image: $DOCKER_IMAGE)"
            else echo "  asan: SKIP (Docker binary/daemon unavailable via '$DOCKER_BIN'; lane must run in Docker)"; fi
            ;;
        tsan)
            if docker_ready; then echo "  tsan: READY (docker: $DOCKER_BIN, image: $DOCKER_IMAGE)"
            else echo "  tsan: SKIP (Docker binary/daemon unavailable via '$DOCKER_BIN'; lane must run in Docker)"; fi
            ;;
        pagepool-tsan)
            if docker_ready; then echo "  pagepool-tsan: READY (docker: $DOCKER_BIN, image: $DOCKER_IMAGE)"
            else echo "  pagepool-tsan: SKIP (Docker binary/daemon unavailable via '$DOCKER_BIN'; lane must run in Docker)"; fi
            ;;
        miri)
            if miri_ready; then echo "  miri: READY (toolchain: $MIRI_TOOLCHAIN)"
            else echo "  miri: SKIP (cargo +$MIRI_TOOLCHAIN miri --version unavailable; install with rustup toolchain install $MIRI_TOOLCHAIN --profile minimal --component miri --component rust-src)"; fi
            ;;
        ubsan)
            echo "  ubsan: GAP/SKIP (rustc 1.96.0 rejects -Zsanitizer=undefined; no fake PASS lane)"
            ;;
        *)
            echo "  $lane: GAP (unknown lane)"
            ;;
    esac
}

run_plan_lane() {
    local lane="$1"
    echo "== sanitizer plan: $lane =="
    case "$lane" in
        asan)
            echo "PLAN: bash scripts/ci/concurrency-quality-gates.sh --lanes asan --docker-image $DOCKER_IMAGE --dry-run"
            bash "$CONCURRENCY_SCRIPT" --dry-run --lanes asan --docker-image "$DOCKER_IMAGE"
            ;;
        tsan)
            echo "PLAN: bash scripts/ci/concurrency-quality-gates.sh --lanes tsan --docker-image $DOCKER_IMAGE --dry-run"
            bash "$CONCURRENCY_SCRIPT" --dry-run --lanes tsan --docker-image "$DOCKER_IMAGE"
            ;;
        miri)
            echo "PLAN: bash scripts/ci/concurrency-quality-gates.sh --lanes miri --miri-toolchain $MIRI_TOOLCHAIN --dry-run"
            bash "$CONCURRENCY_SCRIPT" --dry-run --lanes miri --miri-toolchain "$MIRI_TOOLCHAIN"
            ;;
        pagepool-tsan)
            echo "PLAN: bash scripts/pagepool-tsan.sh --dry-run --docker --docker-image $DOCKER_IMAGE --timeout $PAGEPOOL_TSAN_TIMEOUT"
            bash "$PAGEPOOL_SCRIPT" --dry-run --docker --docker-image "$DOCKER_IMAGE" --timeout "$PAGEPOOL_TSAN_TIMEOUT"
            ;;
        ubsan)
            echo "DRY-RUN: ubsan lane is an explicit GAP (exit 78): rustc 1.96.0 rejects -Zsanitizer=undefined; no fake PASS."
            echo "SKIP: ubsan has no runnable sanitizer on the pinned toolchain (documented in docs/production/concurrency-quality-gates.md)."
            ;;
    esac
}

print_plan_header() {
    echo "sanitizers.sh plan (no Docker or cargo test run):"
    echo "  docker_bin=$DOCKER_BIN"
    echo "  docker_image=$DOCKER_IMAGE"
    echo "  miri_toolchain=$MIRI_TOOLCHAIN"
    echo "  pagepool_tsan_timeout=${PAGEPOOL_TSAN_TIMEOUT}s"
    echo "Availability (informational; execution fails closed when unavailable):"
    if [ "$DO_ASAN" -eq 1 ]; then print_availability asan; fi
    if [ "$DO_TSAN" -eq 1 ]; then print_availability tsan; fi
    if [ "$DO_PAGEPOOL_TSAN" -eq 1 ]; then print_availability pagepool-tsan; fi
    if [ "$DO_MIRI" -eq 1 ]; then print_availability miri; fi
    if [ "$DO_UBSAN" -eq 1 ]; then print_availability ubsan; fi
    return 0
}

if [ "$MODE" = "plan" ]; then
    print_plan_header
    if [ "$DO_ASAN" -eq 1 ]; then run_plan_lane asan; fi
    if [ "$DO_TSAN" -eq 1 ]; then run_plan_lane tsan; fi
    if [ "$DO_PAGEPOOL_TSAN" -eq 1 ]; then run_plan_lane pagepool-tsan; fi
    if [ "$DO_MIRI" -eq 1 ]; then run_plan_lane miri; fi
    if [ "$DO_UBSAN" -eq 1 ]; then run_plan_lane ubsan; fi
    echo "sanitizers.sh: plan complete (no Docker or cargo test run)"
    exit 0
fi

if [ "$MODE" = "check" ]; then
    echo "sanitizers.sh --check (offline validation; READY/SKIP only, NOT a test pass):"
    if [ "$DO_ASAN" -eq 1 ]; then print_availability asan; fi
    if [ "$DO_TSAN" -eq 1 ]; then print_availability tsan; fi
    if [ "$DO_PAGEPOOL_TSAN" -eq 1 ]; then print_availability pagepool-tsan; fi
    if [ "$DO_MIRI" -eq 1 ]; then print_availability miri; fi
    if [ "$DO_UBSAN" -eq 1 ]; then print_availability ubsan; fi
    echo "sanitizers.sh: check OK (lane definitions/scripts valid; no sanitizer test run)"
    exit 0
fi

# Execution: each delegate fails closed (exit 78) when its tool is missing.
if [ "$DO_ASAN" -eq 1 ]; then
    bash "$CONCURRENCY_SCRIPT" --lanes asan --docker-image "$DOCKER_IMAGE"
fi
if [ "$DO_TSAN" -eq 1 ]; then
    bash "$CONCURRENCY_SCRIPT" --lanes tsan --docker-image "$DOCKER_IMAGE"
fi
if [ "$DO_PAGEPOOL_TSAN" -eq 1 ]; then
    bash "$PAGEPOOL_SCRIPT" --docker --docker-image "$DOCKER_IMAGE" --timeout "$PAGEPOOL_TSAN_TIMEOUT"
fi
if [ "$DO_MIRI" -eq 1 ]; then
    bash "$CONCURRENCY_SCRIPT" --lanes miri --miri-toolchain "$MIRI_TOOLCHAIN"
fi
if [ "$DO_UBSAN" -eq 1 ]; then
    gap "UBSan is not supported by rustc 1.96.0: -Zsanitizer=undefined is rejected. Documented-only gap; no passing lane is wired."
fi
echo "sanitizers.sh: requested lane(s) passed"
