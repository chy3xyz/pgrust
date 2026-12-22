#!/usr/bin/env bash
# shellcheck disable=SC2016
# concurrency-quality-gates.sh — runnable concurrency-model and sanitizer
# quality gates for pgrust.
#
# Wraps only commands validated in this checkout (local evidence and exact
# pass/fail/runtimes are recorded in
# docs/production/concurrency-quality-gates.md). It never installs host
# packages: sanitizer lanes run in disposable Linux Docker containers
# (rust:1.96-bookworm), and Miri uses an already-installed pinned nightly
# toolchain (install hint is printed if missing).
#
# Shell compatibility: bash 3.2+ (macOS stock /bin/bash and Linux bash).
#
# Exit codes:
#   0  requested lane(s) passed, or --help/--list/--self-test/--dry-run
#   1  a lane command failed
#   2  usage/configuration error
#  78  GAP: required tool/toolchain is missing, Docker is unavailable, or the
#      lane is explicitly unsupported (ubsan); never a pass.
#
# Validated lanes (see docs/production/concurrency-quality-gates.md):
#   loom        waiter, waiter/build loom_litmus, fdnb, pgrc_marks, the fast
#               pagepool loom subset, latch, pg_barrier, pgrc_read, the fast
#               runtime subset (43 of 53), and pgrc_write (104 tests total)
#   shuttle     pagepool shuttle models: claim/dead/retag/shed/shelf/r1
#               (6 tests; shuttle_r1 fixed in W73 and promoted into the gate)
#   miri        types_error + pg_errno + pg_qsort + secure_zero lib tests
#               under Miri (15 + 1 + 6 + 5 = 27 tests; ~402 s locally,
#               dominated by pg_qsort; allow a >=60 min hosted job timeout)
#   asan        pg_qsort + waiter lib tests under AddressSanitizer in Docker
#               (6 + 26 passed/1 ignored; leak detection enabled)
#   tsan        waiter lib tests under ThreadSanitizer in Docker
#   pagepool-tsan  pagepool tests under ThreadSanitizer with cfg(pagepool_tsan)
#                  in Docker (scripts/pagepool-tsan.sh --docker; 34 default
#                  targets; W84 fixed W83-F1/F2 and promoted pagepool_suite_a
#                  and global_alloc into the default passing set)
#   ubsan       GAP (rustc has no -Zsanitizer=undefined on pinned 1.96.0)
#   shuttle-r1  focused single-model lane for shuttle_r1 (also in shuttle gate)
#
# Excluded slow loom targets (recorded in the doc, not run here):
#   runtime dag_abort_live_siblings_completes_once, dag_fanout_publish_exactly_once,
#     finalization_protocol, ledger_starved_leave_wake_gate_no_lost_wakeup,
#     mailbox_bounded_pipeline_delivers_and_closes,
#     mailbox_mpmc_close_wakes_every_receiver,
#     mailbox_try_send_feeder_never_loses_a_chunk,
#     standing_predrive_death_reap_unparks_leader (>180 s locally),
#     stream_source_handshake, stride_two_active_rgs_exactly_once (>60 s each);
#   pagepool loom_central::three_threads_pop_and_push_back and loom_runs::*
#     are too slow for a gate (>120 s; central exceeded 30 min locally).

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)

EX_GAP=78

DRY_RUN=0
OFFLINE=0
SELF_TEST=0
LANES_GIVEN=0

DO_LOOM=0
DO_SHUTTLE=0
DO_SHUTTLE_R1=0
DO_MIRI=0
DO_ASAN=0
DO_TSAN=0
DO_PAGEPOOL_TSAN=0
DO_UBSAN=0

MIRI_TOOLCHAIN="${PGRUST_MIRI_TOOLCHAIN:-nightly-2026-12-21}"
DOCKER_BIN="${DOCKER:-docker}"
DOCKER_IMAGE="${PGRUST_CONCURRENCY_DOCKER_IMAGE:-rust:1.96-bookworm}"

usage() {
    cat <<'EOF'
Usage: concurrency-quality-gates.sh [options]

Run pgrust concurrency-model (loom/shuttle), Miri, and sanitizer quality
gates. Host cargo lanes honour --offline; Docker sanitizer lanes need network
inside the container to fetch rust-src/build-std crates (no host packages).

Options:
  --lanes LIST            Comma-separated lanes to run (or "all"/"default" =
                          loom,shuttle,miri,asan,tsan,pagepool-tsan).
                          Valid lanes: loom, shuttle, shuttle-r1, miri, asan,
                          tsan, pagepool-tsan, ubsan.
  --lane NAME             Run one lane (same names as --lanes).
  --dry-run               Print the exact planned commands without running
                          cargo, Docker, or tests.
  --offline               Pass --offline to host cargo lanes (loom, shuttle,
                          shuttle-r1, miri). Docker sanitizer containers still
                          need network for rust-src/build-std crates.
  --miri-toolchain NAME   Pinned nightly toolchain with miri + rust-src
                          (default: nightly-2026-12-21; env
                          PGRUST_MIRI_TOOLCHAIN).
  --docker-image IMAGE    Linux Rust image for sanitizer lanes (default:
                          rust:1.96-bookworm; env
                          PGRUST_CONCURRENCY_DOCKER_IMAGE).
  --self-test             Validate help/list/dry-run/argument handling only;
                          does not build or run cargo/Docker.
  --list                  List lanes and what each runs.
  -h, --help              Show this help and exit 0.

Lanes (see docs/production/concurrency-quality-gates.md for pass evidence):
  loom        RUSTFLAGS="--cfg loom": waiter loom (25) + loom_litmus (1),
              fdnb loom (2), pgrc_marks loom (7), pagepool fast loom subset
              (loom_central push_pop_aba/take_all_races_pop, loom_abandoned 2,
              loom_small 2 with --features global), latch loom (6),
              pg_barrier loom (3), pgrc_read loom (5), runtime fast loom
              subset (43; 10 slow models skipped), pgrc_write loom (6);
              104 tests total.
  shuttle     RUSTFLAGS="--cfg shuttle": pagepool shuttle_claim, shuttle_dead,
              shuttle_retag, shuttle_shed, shuttle_shelf, shuttle_r1 (6 tests).
  miri        cargo +<toolchain> miri test -p types_error -p pg_errno
              -p pg_qsort -p secure_zero --lib (15 + 1 + 6 + 5 = 27
              tests; pinned nightly with miri + rust-src). Slow: ~402 s
              locally, dominated by pg_qsort; allow >=60 min on CI.
  asan        Docker rust:1.96-bookworm, one fresh container per crate:
              RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=address"
              cargo test -p pg_qsort --lib (6 tests) and -p waiter --lib
              (26 pass, 1 ignored), both with leak detection enabled.
  tsan        Docker rust:1.96-bookworm: RUSTC_BOOTSTRAP=1
              RUSTFLAGS="-Zsanitizer=thread" cargo test -p waiter --lib
              -Zbuild-std --target <host> (26 pass, 1 ignored).
  pagepool-tsan  Docker rust:1.96-bookworm via scripts/pagepool-tsan.sh
              --docker: RUSTC_BOOTSTRAP=1 RUSTFLAGS="--cfg pagepool_tsan
              -Zsanitizer=thread" cargo test -p pagepool --features global
              (--lib + all non-loom/shuttle [[test]] targets; 34 default
              targets including W84-promoted pagepool_suite_a and
              global_alloc, ~126 s fresh container locally; excludes
              realloc_guard, the two mimalloc benchmarks, and the
              fault-count/fork tests ignored under cfg(pagepool_tsan)).
  ubsan       Explicit GAP (exit 78): rustc 1.96.0 rejects
              -Zsanitizer=undefined; no fake passing lane is wired.
  shuttle-r1  Focused single-model lane for shuttle_r1 (cargo test -p pagepool
              --test shuttle_r1); also included in the shuttle gate.

Exit codes: 0 pass/help/list/self-test/dry-run, 1 lane failed, 2 usage error,
78 GAP (missing tool/toolchain/Docker or documented-unsupported ubsan).
EOF
}

list_lanes() {
    cat <<'EOF'
Lanes in scripts/ci/concurrency-quality-gates.sh:

  loom        [gate]  RUSTFLAGS="--cfg loom" cargo test --release --locked
                      waiter loom (25), waiter loom_litmus (1), fdnb loom (2),
                      pgrc_marks loom (7), pagepool fast subset (6; skip slow
                      three_threads_pop_and_push_back), latch loom (6),
                      pg_barrier loom (3), pgrc_read loom (5), runtime fast
                      subset (43; --skip 10 slow >60 s models), pgrc_write
                      loom (6) — 104 tests total
  shuttle     [gate]  RUSTFLAGS="--cfg shuttle" cargo test --release --locked
                      pagepool shuttle_claim/dead/retag/shed/shelf/r1 (6)
  miri        [gate]  cargo +nightly-2026-12-21 miri test -p types_error
                      -p pg_errno -p pg_qsort -p secure_zero --lib --locked
                      (27 tests; ~402 s dominated by pg_qsort; needs miri+rust-src)
  asan        [gate]  Docker rust:1.96-bookworm: -Zsanitizer=address
                      -Zbuild-std cargo test -p pg_qsort (6 tests) and
                      -p waiter (26 pass, 1 ignored) --lib; two fresh
                      containers, leak detection enabled
  tsan        [gate]  Docker rust:1.96-bookworm: -Zsanitizer=thread
                      -Zbuild-std cargo test -p waiter --lib (26 pass, 1 ignored)
  pagepool-tsan [gate] Docker rust:1.96-bookworm: scripts/pagepool-tsan.sh
                      --docker (cfg(pagepool_tsan) + -Zsanitizer=thread;
                      --lib + all non-loom/shuttle [[test]] targets, 34
                      default targets; W84 fixed W83-F1/F2 and promoted
                      pagepool_suite_a/global_alloc; excludes realloc_guard,
                      mimalloc benchmarks, and ignored fault/fork tests)
  ubsan       [GAP]   exits 78: -Zsanitizer=undefined is not supported by
                      rustc 1.96.0; documented-only gap
  shuttle-r1  [model, also in gate]  focused single-target run of
                      pagepool tests/shuttle_r1.rs (R1 landing/return_warm_now;
                      W73 fixed the non-Linux inline fallback accounting)

Default/all gate set: loom,shuttle,miri,asan,tsan,pagepool-tsan
(ubsan is documented-only; shuttle-r1 is included in the shuttle gate.)

Not wired (documented in docs/production/concurrency-quality-gates.md):
  - runtime slow loom models skipped in the gate: dag_abort_live_siblings_completes_once,
    dag_fanout_publish_exactly_once, finalization_protocol,
    ledger_starved_leave_wake_gate_no_lost_wakeup,
    mailbox_bounded_pipeline_delivers_and_closes,
    mailbox_mpmc_close_wakes_every_receiver,
    mailbox_try_send_feeder_never_loses_a_chunk,
    standing_predrive_death_reap_unparks_leader (>180 s locally),
    stream_source_handshake, stride_two_active_rgs_exactly_once (>60 s each)
  - pagepool loom_central::three_threads_pop_and_push_back and
    pagepool loom_runs::cross_class_takes_and_frees are too slow (>120 s;
    three_threads exceeded 30 min locally) and are excluded from the gate
  - UBSan is not a rustc sanitizer on the pinned toolchain
  - full workspace sanitizer/Miri coverage (FFI/mmap/asm crates)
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

select_lanes() {
    local raw="$1" item old_ifs
    [ -n "$raw" ] || usage_error "lane list must not be empty"
    old_ifs=$IFS
    IFS=,
    for item in $raw; do
        case "$item" in
            all|default)
                DO_LOOM=1
                DO_SHUTTLE=1
                DO_MIRI=1
                DO_ASAN=1
                DO_TSAN=1
                DO_PAGEPOOL_TSAN=1
                ;;
            loom) DO_LOOM=1 ;;
            shuttle) DO_SHUTTLE=1 ;;
            shuttle-r1) DO_SHUTTLE_R1=1 ;;
            miri) DO_MIRI=1 ;;
            asan) DO_ASAN=1 ;;
            tsan) DO_TSAN=1 ;;
            pagepool-tsan) DO_PAGEPOOL_TSAN=1 ;;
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

# run_cargo <rustflags> <cargo args...>
# Inserts --offline before any trailing `-- <test args>` when --offline is set.
run_cargo() {
    local rustflags="$1" arg inserted=0
    shift
    local args=()
    for arg in "$@"; do
        if [ "$arg" = "--" ] && [ "$OFFLINE" -eq 1 ] && [ "$inserted" -eq 0 ]; then
            args+=("--offline")
            inserted=1
        fi
        args+=("$arg")
    done
    if [ "$OFFLINE" -eq 1 ] && [ "$inserted" -eq 0 ]; then
        args+=("--offline")
    fi

    local prefix="cargo"
    if [ -n "$rustflags" ]; then
        prefix="RUSTFLAGS=$rustflags cargo"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY-RUN: %s' "$prefix"
        printf ' %q' "${args[@]}"
        printf '\n'
        return 0
    fi

    printf '+'
    if [ -n "$rustflags" ]; then
        printf ' RUSTFLAGS=%q' "$rustflags"
    fi
    printf ' cargo'
    printf ' %q' "${args[@]}"
    printf '\n'
    (
        cd "$ROOT"
        RUSTFLAGS="$rustflags" cargo "${args[@]}"
    )
}

lane_loom() {
    echo "== lane: loom =="
    run_cargo "--cfg loom" test -p waiter --test loom --release --locked
    run_cargo "--cfg loom" test -p waiter --test loom_litmus --release --locked
    run_cargo "--cfg loom" test -p fdnb --test loom --release --locked
    run_cargo "--cfg loom" test -p pgrc_marks --test loom --release --locked
    run_cargo "--cfg loom" test -p pagepool --features global \
        --test loom_central --test loom_abandoned --test loom_small \
        --release --locked -- --skip three_threads_pop_and_push_back
    run_cargo "--cfg loom" test -p latch --test loom --release --locked
    run_cargo "--cfg loom" test -p pg_barrier --test loom --release --locked
    run_cargo "--cfg loom" test -p pgrc_read --test loom --release --locked
    run_cargo "--cfg loom" test -p runtime --test loom --release --locked -- \
        --skip dag_abort_live_siblings_completes_once \
        --skip dag_fanout_publish_exactly_once \
        --skip finalization_protocol \
        --skip ledger_starved_leave_wake_gate_no_lost_wakeup \
        --skip mailbox_bounded_pipeline_delivers_and_closes \
        --skip mailbox_mpmc_close_wakes_every_receiver \
        --skip mailbox_try_send_feeder_never_loses_a_chunk \
        --skip standing_predrive_death_reap_unparks_leader \
        --skip stream_source_handshake \
        --skip stride_two_active_rgs_exactly_once
    run_cargo "--cfg loom" test -p pgrc_write --test loom --release --locked
}

lane_shuttle() {
    echo "== lane: shuttle =="
    run_cargo "--cfg shuttle" test -p pagepool \
        --test shuttle_claim --test shuttle_dead --test shuttle_retag \
        --test shuttle_shed --test shuttle_shelf --test shuttle_r1 \
        --release --locked
}

lane_shuttle_r1() {
    echo "== lane: shuttle-r1 (focused shuttle_r1 model; also in the shuttle gate) =="
    run_cargo "--cfg shuttle" test -p pagepool --test shuttle_r1 --release --locked
}

lane_miri() {
    echo "== lane: miri (toolchain: $MIRI_TOOLCHAIN; 27 tests; ~402 s dominated by pg_qsort) =="
    if [ "$DRY_RUN" -eq 0 ]; then
        command -v cargo >/dev/null 2>&1 || gap "cargo is not installed; miri lane cannot run"
        if ! cargo "+$MIRI_TOOLCHAIN" miri --version >/dev/null 2>&1; then
            gap "Miri toolchain '$MIRI_TOOLCHAIN' (cargo miri) is not installed; install with: rustup toolchain install $MIRI_TOOLCHAIN --profile minimal --component miri --component rust-src"
        fi
    fi
    run_cargo "" "+$MIRI_TOOLCHAIN" miri test -p types_error -p pg_errno \
        -p pg_qsort -p secure_zero --lib --locked
}

# Sanitizer lanes use a disposable Linux container; no host packages or
# host cargo state are mounted, and the container filesystem is discarded.
run_sanitizer_container() {
    local sanitizer="$1" crate="$2"
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY-RUN: %s run --rm --volume %q --workdir /repo -e CARGO_HOME=/tmp/cargo -e CARGO_TARGET_DIR=/tmp/target -e SANITIZER=%q -e CRATE=%q %q bash -c <container script>\n' \
            "$DOCKER_BIN" "$ROOT:/repo:ro" "$sanitizer" "$crate" "$DOCKER_IMAGE"
        printf 'DRY-RUN: container step: rustup component add rust-src; RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=%s" cargo test -p "%s" --lib --locked -Zbuild-std --target <host triple>\n' \
            "$sanitizer" "$crate"
        return 0
    fi
    command -v "$DOCKER_BIN" >/dev/null 2>&1 || gap "docker CLI '$DOCKER_BIN' not found; sanitizer lanes run in Linux Docker containers"
    if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
        gap "Docker daemon is not usable; sanitizer lanes require Docker (or run --lane loom/shuttle/miri without sanitizers)"
    fi
    printf '+ %s run --rm --volume %q --workdir /repo -e CARGO_HOME=/tmp/cargo -e CARGO_TARGET_DIR=/tmp/target -e SANITIZER=%q -e CRATE=%q %q bash -c <rust-src + -Zsanitizer=%s -Zbuild-std cargo test>\n' \
        "$DOCKER_BIN" "$ROOT:/repo:ro" "$sanitizer" "$crate" "$DOCKER_IMAGE" "$sanitizer"
    "$DOCKER_BIN" run --rm \
        --volume "$ROOT:/repo:ro" \
        --workdir /repo \
        -e CARGO_HOME=/tmp/cargo \
        -e CARGO_TARGET_DIR=/tmp/target \
        -e SANITIZER="$sanitizer" \
        -e CRATE="$crate" \
        "$DOCKER_IMAGE" bash -c '
set -euo pipefail
export PATH=/usr/local/cargo/bin:$PATH
rustc --version >/dev/null
rustup component add rust-src >/dev/null
target="$(rustc -vV | sed -n "s/^host: //p")"
echo "container target: $target sanitizer: $SANITIZER crate: $CRATE"
RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=${SANITIZER}" \
    cargo test -p "${CRATE}" --lib --locked -Zbuild-std --target "$target"
'
}

lane_asan() {
    echo "== lane: asan (pg_qsort + waiter, Docker $DOCKER_IMAGE) =="
    run_sanitizer_container address pg_qsort
    run_sanitizer_container address waiter
}

lane_tsan() {
    echo "== lane: tsan (waiter, Docker $DOCKER_IMAGE) =="
    run_sanitizer_container thread waiter
}

lane_pagepool_tsan() {
    echo "== lane: pagepool-tsan (scripts/pagepool-tsan.sh --docker, Docker $DOCKER_IMAGE) =="
    if [ "$DRY_RUN" -eq 1 ]; then
        "$ROOT/scripts/pagepool-tsan.sh" --dry-run --docker --docker-image "$DOCKER_IMAGE"
        return 0
    fi
    "$ROOT/scripts/pagepool-tsan.sh" --docker --docker-image "$DOCKER_IMAGE"
}

lane_ubsan() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "DRY-RUN: ubsan lane is an explicit GAP (exit 78): rustc 1.96.0 rejects -Zsanitizer=undefined; no fake passing lane."
        return 0
    fi
    gap "UBSan is not supported by rustc 1.96.0: -Zsanitizer=undefined is rejected (valid sanitizers: address, cfi, dataflow, hwaddress, kcfi, kernel-address, kernel-hwaddress, leak, memory, memtag, safestack, shadow-call-stack, thread, realtime). Documented-only gap; no passing lane is wired."
}

self_test() {
    local out token
    if ! out=$(bash "$0" --help); then
        echo "self-test FAIL: --help exited non-zero" >&2
        return 1
    fi
    case "$out" in *"--lanes LIST"*) ;; *) echo "self-test FAIL: --help missing --lanes" >&2; return 1 ;; esac

    if ! out=$(bash "$0" --list); then
        echo "self-test FAIL: --list exited non-zero" >&2
        return 1
    fi
    for token in loom shuttle miri asan tsan pagepool-tsan ubsan shuttle-r1 latch pg_barrier pgrc_read runtime pgrc_write; do
        case "$out" in *"$token"*) ;; *) echo "self-test FAIL: --list missing $token" >&2; return 1 ;; esac
    done

    if ! out=$(bash "$0" --dry-run --lanes all --offline); then
        echo "self-test FAIL: dry-run all exited non-zero" >&2
        return 1
    fi
    for token in "DRY-RUN" "--cfg loom" "--cfg shuttle" "shuttle_r1" "miri test" "types_error" "pg_errno" "pg_qsort" "secure_zero" "-Zsanitizer=address" "-Zsanitizer=thread" "SANITIZER=address -e CRATE=pg_qsort" "SANITIZER=address -e CRATE=waiter" "waiter" "--offline" "latch --test loom" "pg_barrier --test loom" "pgrc_read --test loom" "runtime --test loom" "pgrc_write --test loom" "--skip stride_two_active_rgs_exactly_once" "pagepool-tsan" "scripts/pagepool-tsan.sh" "--cfg pagepool_tsan" "--test pagepool_suite_a" "--test global_alloc"; do
        case "$out" in *"$token"*) ;; *) echo "self-test FAIL: dry-run output missing '$token'" >&2; return 1 ;; esac
    done

    if ! out=$(bash "$ROOT/scripts/pagepool-tsan.sh" --list-targets); then
        echo "self-test FAIL: pagepool-tsan --list-targets exited non-zero" >&2
        return 1
    fi
    local count
    count=$(printf '%s\n' "$out" | grep -c . || true)
    if [ "$count" -ne 34 ]; then
        echo "self-test FAIL: pagepool-tsan default target count is $count, expected 34" >&2
        return 1
    fi
    for token in pagepool_suite_a global_alloc; do
        case "$out" in *"$token"*) ;; *) echo "self-test FAIL: pagepool-tsan default targets missing $token" >&2; return 1 ;; esac
    done

    if ! out=$(bash "$0" --dry-run --lanes ubsan); then
        echo "self-test FAIL: dry-run ubsan exited non-zero" >&2
        return 1
    fi
    case "$out" in *"GAP"*"undefined"*) ;; *) echo "self-test FAIL: ubsan dry-run missing GAP message" >&2; return 1 ;; esac

    if ! out=$(bash "$0" --dry-run --lanes shuttle-r1); then
        echo "self-test FAIL: dry-run shuttle-r1 exited non-zero" >&2
        return 1
    fi
    case "$out" in *"shuttle_r1"*) ;; *) echo "self-test FAIL: shuttle-r1 dry-run missing target" >&2; return 1 ;; esac

    local rc=0
    set +e
    bash "$0" --lanes nope >/dev/null 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 2 ]; then
        echo "self-test FAIL: unknown lane exited $rc, expected 2" >&2
        return 1
    fi

    echo "self-test: OK (help/list/dry-run/arg validation; no cargo or Docker run)"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --list)
            list_lanes
            exit 0
            ;;
        --self-test)
            SELF_TEST=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        --lanes)
            [ "$#" -ge 2 ] || usage_error "option --lanes requires a value"
            select_lanes "$2"
            shift 2
            ;;
        --lane)
            [ "$#" -ge 2 ] || usage_error "option --lane requires a value"
            select_lanes "$2"
            shift 2
            ;;
        --miri-toolchain)
            [ "$#" -ge 2 ] || usage_error "option --miri-toolchain requires a value"
            MIRI_TOOLCHAIN="$2"
            shift 2
            ;;
        --docker-image)
            [ "$#" -ge 2 ] || usage_error "option --docker-image requires a value"
            DOCKER_IMAGE="$2"
            shift 2
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

if [ "$SELF_TEST" -eq 1 ]; then
    if [ "$LANES_GIVEN" -eq 1 ]; then
        usage_error "--self-test cannot be combined with --lanes/--lane"
    fi
    self_test
    exit 0
fi

if [ "$LANES_GIVEN" -eq 0 ]; then
    usage >&2
    exit 2
fi

if [ "$DO_LOOM" -eq 1 ]; then lane_loom; fi
if [ "$DO_SHUTTLE" -eq 1 ]; then lane_shuttle; fi
if [ "$DO_SHUTTLE_R1" -eq 1 ]; then lane_shuttle_r1; fi
if [ "$DO_MIRI" -eq 1 ]; then lane_miri; fi
if [ "$DO_ASAN" -eq 1 ]; then lane_asan; fi
if [ "$DO_TSAN" -eq 1 ]; then lane_tsan; fi
if [ "$DO_PAGEPOOL_TSAN" -eq 1 ]; then lane_pagepool_tsan; fi
if [ "$DO_UBSAN" -eq 1 ]; then lane_ubsan; fi

if [ "$DRY_RUN" -eq 1 ]; then
    echo "concurrency-quality-gates: dry-run complete (no cargo or Docker run)"
else
    echo "concurrency-quality-gates: requested lane(s) passed"
fi
