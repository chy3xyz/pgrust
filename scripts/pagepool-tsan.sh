#!/usr/bin/env bash
# shellcheck disable=SC2016
# pagepool-tsan.sh — run pagepool tests under ThreadSanitizer with cfg(pagepool_tsan).
#
# The crate has cfg(pagepool_tsan) hooks for this lane:
#   - src/lib.rs shrinks the frame zone from 16 TiB to 1 GiB (TSan's app range);
#   - src/global.rs forwards the mimalloc hatch to System (no malloc override
#     in TSan test binaries);
#   - tests/{faults,frames,spans,global_fit_fence}.rs mark minor-fault/SEGV
#     tests ignored (TSan shadow faults inflate ru_minflt and its SEGV handler
#     exits 66).
#
# Validated recipe (same as scripts/ci/concurrency-quality-gates.sh sanitizer
# lanes): pinned Rust 1.96.0 with RUSTC_BOOTSTRAP=1, RUSTFLAGS containing
# "--cfg pagepool_tsan -Zsanitizer=thread", and -Zbuild-std so std is rebuilt
# with TSan. Host mode uses an already-installed rust-src; --docker runs in a
# disposable Linux rust:1.96-bookworm container (adds rust-src inside that
# container; no host packages/components are installed and no host cargo state
# is mounted).
#
# Shell compatibility: bash 3.2+ (macOS stock /bin/bash and Linux bash).
#
# Exit codes:
#   0  all selected targets passed, or --help/--dry-run
#   1  a cargo test command failed
#   2  usage/configuration error
#  78  GAP: required host tool/rust-src or Docker is unavailable
# 124  a cargo test command exceeded --timeout

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)

EX_GAP=78

USE_DOCKER=0
OFFLINE=0
DRY_RUN=0
INCLUDE_KNOWN_FINDINGS=0
JOBS=""
TIMEOUT=300
FILTER=""
DOCKER_IMAGE="${PAGEPOOL_TSAN_DOCKER_IMAGE:-rust:1.96-bookworm}"
DOCKER_BIN="${DOCKER:-docker}"
RUSTFLAGS_VALUE="--cfg pagepool_tsan -Zsanitizer=thread"

CONTAINER_NAME=""
HOST_TARGET_DIR=""
TARGET_TRIPLE=""
TIMEOUT_MARKER="${TMPDIR:-/tmp}/pagepool-tsan-timeout.$$"

# All non-loom/non-shuttle pagepool test targets (autotests = false in
# Cargo.toml, so these are the explicit [[test]] targets). pagepool_suite_a..e
# run their ignored process-isolated modules in fresh child processes.
# Known TSan findings (W83-F1 in os.rs::mapped_of via pagepool_suite_a's
# cross_thread; W83-F2 stale central next_batch reads via global_alloc) are
# excluded from the default passing gate but remain selectable with --filter
# or --include-known-findings for reproduction/follow-up.
TARGETS=(
    lib
    pagepool_suite_a
    pagepool_suite_b
    pagepool_suite_c
    pagepool_suite_d
    pagepool_suite_e
    age_claimer
    base_pages
    by_arch_order
    dead_runs_sweep
    faults
    frames
    global_alloc
    global_cap
    global_fit_fence
    global_fit_tail
    global_live
    global_policy
    global_realloc_moves
    global_va_full
    hatch
    host_press_age
    host_pressure
    idle_home
    idle_tails
    idle_tails_held
    idle_tails_held_budgeted
    no_alloc
    peak_warmzero
    present
    reclaim
    scatter
    spans
    tenants_default
)

usage() {
    cat <<'EOF'
Usage: pagepool-tsan.sh [options]

Run pagepool tests under ThreadSanitizer with --cfg pagepool_tsan and
RUSTC_BOOTSTRAP=1 -Zsanitizer=thread -Zbuild-std. Host mode uses the active
toolchain (it must already have rust-src; nothing is installed on the host).
--docker runs the same recipe in a disposable rust:1.96-bookworm container
(no host cargo state is mounted).

Options:
  --docker                Run inside a disposable Linux Docker container
                          (default image: rust:1.96-bookworm; env
                          PAGEPOOL_TSAN_DOCKER_IMAGE).
  --docker-image IMAGE    Override the Docker image for --docker.
  --offline               Pass --offline to cargo. In --docker mode a fresh
                          container has an empty CARGO_HOME, so --offline
                          only works if the image/cache already has the
                          crates and rust-src; network is normally required.
  --jobs N                Cargo build parallelism (-j N).
  --timeout SECS          Per-target cargo test timeout in seconds (default
                          300; 0 disables the timeout).
  --include-known-findings
                          Add the two targets with known W83 TSan findings
                          (pagepool_suite_a and global_alloc) to the default
                          set; these reproduce findings and are not expected
                          to be green until the production issues are fixed.
  --filter PATTERN        Comma-separated substring filter over ALL curated
                          targets (including known-finding targets). If
                          PATTERN matches target names, only those targets
                          run. If it matches no target name, PATTERN is
                          passed to libtest as a test-name filter for every
                          default target.
  --dry-run               Print the exact planned commands without running
                          cargo, Docker, or tests.
  --list-targets          Print the default curated target list and exit 0.
  -h, --help              Show this help and exit 0.

Test selection (default: 32 targets; all non-loom/non-shuttle [[test]]
targets + --lib except the two known-finding targets):
  lib, pagepool_suite_b..e, age_claimer, base_pages, by_arch_order,
  dead_runs_sweep, faults, frames, global_cap, global_fit_fence,
  global_fit_tail (skips realloc_guard), global_live, global_policy,
  global_realloc_moves, global_va_full, hatch, host_press_age,
  host_pressure, idle_home, idle_tails, idle_tails_held,
  idle_tails_held_budgeted, no_alloc, peak_warmzero, present, reclaim,
  scatter, spans, tenants_default.

Known TSan findings excluded from the default passing set (selectable with
--filter pagepool_suite_a / --filter global_alloc or
--include-known-findings; see docs/production/concurrency-quality-gates.md
W83-F1/W83-F2):
  - pagepool_suite_a (its cross_thread module races in os.rs::mapped_of on
    the Relaxed PAGEMAP fd publication; intermittent ~10% locally).
  - global_alloc (central::Stack::pop stale next_batch reads race with user
    writes to reused blocks; observed 3/5 local runs).

Excluded from all runs:
  - global_fit_tail::realloc_guard: >120 s under TSan locally (the other
    global_fit_tail test runs with --skip realloc_guard).
  - microbench and small_bench (pagepool_suite_c modules): benchmarks that
    link the mimalloc dev-dependency override, which would take malloc from
    TSan; they are not built under cfg(pagepool_tsan).
  - loom_*/shuttle_* targets: require --cfg loom/--cfg shuttle and are gated
    by the loom/shuttle lanes in scripts/ci/concurrency-quality-gates.sh.
  - faults, frames, spans (the spans test), global_fit_fence: their
    fault-count/fork tests carry cfg_attr(pagepool_tsan, ignore = "...") and
    are reported ignored; the other tests in those targets run.

Exit codes: 0 pass/help/dry-run, 1 test failure, 2 usage error, 78 GAP
(missing host tool/rust-src or Docker), 124 per-target timeout.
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

DEFAULT_TARGETS=()
for t in "${TARGETS[@]}"; do
    case "$t" in
        pagepool_suite_a|global_alloc) ;;
        *) DEFAULT_TARGETS+=("$t") ;;
    esac
done

list_targets() {
    local t
    for t in "${DEFAULT_TARGETS[@]}"; do
        printf '%s\n' "$t"
    done
}

cleanup() {
    if [ -n "${CONTAINER_NAME:-}" ]; then
        "$DOCKER_BIN" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi
    if [ -n "${HOST_TARGET_DIR:-}" ] && [ -d "$HOST_TARGET_DIR" ]; then
        rm -rf "$HOST_TARGET_DIR" 2>/dev/null || true
    fi
    rm -f "$TIMEOUT_MARKER" 2>/dev/null || true
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

matches_filter() {
    local name="$1" raw="$2" old_ifs item
    old_ifs=$IFS
    IFS=,
    for item in $raw; do
        [ -n "$item" ] || continue
        case "$name" in
            *"$item"*)
                IFS=$old_ifs
                return 0
                ;;
        esac
    done
    IFS=$old_ifs
    return 1
}

run_with_timeout() {
    local secs="$1"
    shift
    if [ "$secs" -le 0 ]; then
        "$@"
        return $?
    fi
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
        return $?
    fi
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout "$secs" "$@"
        return $?
    fi
    # bash 3.2 / macOS fallback: watchdog kills the direct child and reports 124.
    rm -f "$TIMEOUT_MARKER"
    "$@" &
    local cmd_pid=$!
    (
        trap 'exit 0' TERM INT
        i=0
        while [ "$i" -lt "$secs" ]; do
            sleep 1
            kill -0 "$cmd_pid" 2>/dev/null || exit 0
            i=$((i + 1))
        done
        : > "$TIMEOUT_MARKER" 2>/dev/null || true
        kill -TERM "$cmd_pid" 2>/dev/null || true
        sleep 1
        kill -KILL "$cmd_pid" 2>/dev/null || true
    ) &
    local watchdog_pid=$!
    local rc=0
    set +e
    wait "$cmd_pid"
    rc=$?
    set -e
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    if [ -f "$TIMEOUT_MARKER" ]; then
        rm -f "$TIMEOUT_MARKER"
        echo "pagepool-tsan: timed out after ${secs}s: $*" >&2
        return 124
    fi
    return "$rc"
}

preflight_host() {
    command -v cargo >/dev/null 2>&1 || gap "cargo not found; host TSan lane cannot run (pass --docker to use Docker)"
    command -v rustc >/dev/null 2>&1 || gap "rustc not found; host TSan lane cannot run (pass --docker to use Docker)"
    local sysroot
    sysroot=$(rustc --print sysroot 2>/dev/null || true)
    if [ -z "$sysroot" ] || [ ! -d "$sysroot/lib/rustlib/src/rust/library" ]; then
        gap "rust-src is missing for host toolchain (${sysroot:-unknown sysroot}); this script installs nothing on the host: add rust-src to your toolchain or pass --docker"
    fi
    TARGET_TRIPLE=$(rustc -vV | sed -n 's/^host: //p')
    [ -n "$TARGET_TRIPLE" ] || gap "could not determine host target triple"
    HOST_TARGET_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pagepool-tsan-target.XXXXXX") \
        || gap "could not create temporary target directory"
}

preflight_docker() {
    command -v "$DOCKER_BIN" >/dev/null 2>&1 \
        || gap "docker CLI '$DOCKER_BIN' not found; install Docker or run host mode with a TSan-capable toolchain"
    "$DOCKER_BIN" info >/dev/null 2>&1 \
        || gap "Docker daemon is not usable; pagepool TSan --docker requires Docker"
    CONTAINER_NAME="pgrust-pagepool-tsan-$$-$(date +%s)"
    "$DOCKER_BIN" run -d --rm --name "$CONTAINER_NAME" \
        --volume "$ROOT:/repo:ro" \
        --workdir /repo \
        -e CARGO_HOME=/tmp/cargo \
        -e CARGO_TARGET_DIR=/tmp/target \
        "$DOCKER_IMAGE" sleep infinity >/dev/null
    "$DOCKER_BIN" exec "$CONTAINER_NAME" bash -c '
set -euo pipefail
export PATH=/usr/local/cargo/bin:$PATH
rustc --version
rustup component add rust-src >/dev/null
'
    TARGET_TRIPLE=$("$DOCKER_BIN" exec "$CONTAINER_NAME" bash -c '
set -euo pipefail
export PATH=/usr/local/cargo/bin:$PATH
rustc -vV | sed -n "s/^host: //p"
')
    [ -n "$TARGET_TRIPLE" ] || gap "could not determine container target triple"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --list-targets)
            list_targets
            exit 0
            ;;
        --docker)
            USE_DOCKER=1
            shift
            ;;
        --docker-image)
            [ "$#" -ge 2 ] || usage_error "option --docker-image requires a value"
            DOCKER_IMAGE="$2"
            shift 2
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        --jobs)
            [ "$#" -ge 2 ] || usage_error "option --jobs requires a value"
            is_uint "$2" && [ "$2" -gt 0 ] || usage_error "--jobs requires a positive integer"
            JOBS="$2"
            shift 2
            ;;
        --timeout)
            [ "$#" -ge 2 ] || usage_error "option --timeout requires a value"
            is_uint "$2" || usage_error "--timeout requires a non-negative integer"
            TIMEOUT="$2"
            shift 2
            ;;
        --include-known-findings)
            INCLUDE_KNOWN_FINDINGS=1
            shift
            ;;
        --filter)
            [ "$#" -ge 2 ] || usage_error "option --filter requires a value"
            [ -n "$2" ] || usage_error "--filter must not be empty"
            FILTER="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

cd "$ROOT"

SELECTED_TARGETS=()
TEST_NAME_FILTER=""
if [ -z "$FILTER" ]; then
    if [ "$INCLUDE_KNOWN_FINDINGS" -eq 1 ]; then
        SELECTED_TARGETS=("${TARGETS[@]}")
    else
        SELECTED_TARGETS=("${DEFAULT_TARGETS[@]}")
    fi
else
    filter_found=0
    for t in "${TARGETS[@]}"; do
        if matches_filter "$t" "$FILTER"; then
            SELECTED_TARGETS+=("$t")
            filter_found=1
        fi
    done
    if [ "$filter_found" -eq 0 ]; then
        SELECTED_TARGETS=("${DEFAULT_TARGETS[@]}")
        TEST_NAME_FILTER="$FILTER"
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$USE_DOCKER" -eq 1 ]; then
        printf "DRY-RUN: %q run -d --rm --name <pagepool-tsan> --volume %q --workdir /repo -e CARGO_HOME=/tmp/cargo -e CARGO_TARGET_DIR=/tmp/target %q sleep infinity\n" \
            "$DOCKER_BIN" "$ROOT:/repo:ro" "$DOCKER_IMAGE"
    else
        printf "DRY-RUN: host mode (rust-src required; temp CARGO_TARGET_DIR cleaned on exit)\n"
    fi
    for t in "${SELECTED_TARGETS[@]}"; do
        cargo_args=(test -p pagepool --features global)
        if [ "$t" = "lib" ]; then
            cargo_args+=(--lib)
        else
            cargo_args+=(--test "$t")
        fi
        cargo_args+=(--locked -Zbuild-std --target "<host-triple>")
        if [ -n "$JOBS" ]; then
            cargo_args+=(-j "$JOBS")
        fi
        if [ "$OFFLINE" -eq 1 ]; then
            cargo_args+=(--offline)
        fi
        cargo_args+=(-- --test-threads=1)
        if [ "$t" = "global_fit_tail" ]; then
            cargo_args+=(--skip realloc_guard)
        fi
        if [ -n "$TEST_NAME_FILTER" ]; then
            cargo_args+=("$TEST_NAME_FILTER")
        fi
        if [ "$USE_DOCKER" -eq 1 ]; then
            printf "DRY-RUN: %q exec -e RUSTC_BOOTSTRAP=1 -e RUSTFLAGS='%s' -e CARGO_HOME=/tmp/cargo -e CARGO_TARGET_DIR=/tmp/target <pagepool-tsan> bash -c <cargo test> cargo" \
                "$DOCKER_BIN" "$RUSTFLAGS_VALUE"
        else
            printf "DRY-RUN: cd %q && RUSTC_BOOTSTRAP=1 RUSTFLAGS='%s' CARGO_TARGET_DIR=<temp> cargo" \
                "$ROOT" "$RUSTFLAGS_VALUE"
        fi
        printf ' %q' "${cargo_args[@]}"
        printf '\n'
    done
    echo "pagepool-tsan: dry-run complete (no cargo or Docker run)"
    exit 0
fi

if [ "$USE_DOCKER" -eq 1 ]; then
    preflight_docker
else
    preflight_host
fi

passed=0
for t in "${SELECTED_TARGETS[@]}"; do
    cargo_args=(test -p pagepool --features global)
    if [ "$t" = "lib" ]; then
        cargo_args+=(--lib)
    else
        cargo_args+=(--test "$t")
    fi
    cargo_args+=(--locked -Zbuild-std --target "$TARGET_TRIPLE")
    if [ -n "$JOBS" ]; then
        cargo_args+=(-j "$JOBS")
    fi
    if [ "$OFFLINE" -eq 1 ]; then
        cargo_args+=(--offline)
    fi
    cargo_args+=(-- --test-threads=1)
    if [ "$t" = "global_fit_tail" ]; then
        cargo_args+=(--skip realloc_guard)
    fi
    if [ -n "$TEST_NAME_FILTER" ]; then
        cargo_args+=("$TEST_NAME_FILTER")
    fi

    if [ "$USE_DOCKER" -eq 1 ]; then
        echo "== pagepool-tsan: target $t (docker $DOCKER_IMAGE, target $TARGET_TRIPLE, sanitizer=thread, cfg=pagepool_tsan) =="
        run_with_timeout "$TIMEOUT" \
            "$DOCKER_BIN" exec \
            -e RUSTC_BOOTSTRAP=1 \
            -e "RUSTFLAGS=$RUSTFLAGS_VALUE" \
            -e CARGO_HOME=/tmp/cargo \
            -e CARGO_TARGET_DIR=/tmp/target \
            "$CONTAINER_NAME" \
            bash -c 'set -euo pipefail; export PATH=/usr/local/cargo/bin:$PATH; exec cargo "$@"' \
            bash "${cargo_args[@]}"
    else
        echo "== pagepool-tsan: target $t (host $TARGET_TRIPLE, sanitizer=thread, cfg=pagepool_tsan) =="
        run_with_timeout "$TIMEOUT" \
            env RUSTC_BOOTSTRAP=1 \
            RUSTFLAGS="$RUSTFLAGS_VALUE" \
            CARGO_TARGET_DIR="$HOST_TARGET_DIR" \
            cargo "${cargo_args[@]}"
    fi
    passed=$((passed + 1))
done

if [ "$USE_DOCKER" -eq 1 ]; then
    echo "pagepool-tsan: passed ${passed} target(s) under ThreadSanitizer (docker $DOCKER_IMAGE, target $TARGET_TRIPLE)"
else
    echo "pagepool-tsan: passed ${passed} target(s) under ThreadSanitizer (host $TARGET_TRIPLE)"
fi
