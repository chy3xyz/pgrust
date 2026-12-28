#!/usr/bin/env bash
# live-drill-matrix.sh — code-defined platform x mode drill matrix.
#
# Platforms: linux/amd64, linux/arm64
# Modes:     build, smoke, sql, isolation, upgrade, backup, benchmark, soak,
#            observability
#
# Modes with an existing runnable orchestrator are delegated:
#   build, smoke, sql, isolation -> scripts/ci/linux-full-regress.sh (supports
#                                  --platform, digest-pinned Docker images)
#   benchmark                    -> scripts/bench/bench_gate.sh (requires an
#                                  artifact dir for live run; platform via
#                                  DOCKER_DEFAULT_PLATFORM)
#   observability                -> deploy/monitoring/live_observability_drill.sh
#                                  (requires artifact dir; platform via
#                                  DOCKER_DEFAULT_PLATFORM)
# Modes whose live orchestration is not wired yet are explicit fail-closed
# GAPs (exit 78), never fake PASSes:
#   upgrade     (scripts/ops/preflight_upgrade.sh, logical_upgrade.sh,
#                native_pg_migrate.sh exist but need explicit artifacts/inputs)
#   backup      (scripts/ops/backup_logical.sh, restore_drill.sh,
#                backup_cadence.sh exist but need PG18 tools/artifact)
#   soak        (scripts/soak/linux_container_soak.sh exists; container
#                orchestration is wired in .github/workflows/soak-ci.yml, not a
#                matrix driver here)
#
# Bash 3.2+ compatible (macOS stock /bin/bash and Linux bash).
#
# Exit codes: 0 plan/dry-run/check/list/pass, 1 failure, 2 usage error,
#             78 explicit GAP or missing required artifact/tool.

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)

EX_GAP=78

FULL_REGRESS_SCRIPT="$ROOT/scripts/ci/linux-full-regress.sh"
BENCH_SCRIPT="$ROOT/scripts/bench/bench_gate.sh"
SOAK_SCRIPT="$ROOT/scripts/soak/linux_container_soak.sh"
OBS_SCRIPT="$ROOT/deploy/monitoring/live_observability_drill.sh"
BACKUP_SCRIPTS=(
    "scripts/ops/backup_logical.sh"
    "scripts/ops/restore_drill.sh"
    "scripts/ops/backup_cadence.sh"
)
UPGRADE_SCRIPTS=(
    "scripts/ops/preflight_upgrade.sh"
    "scripts/ops/logical_upgrade.sh"
    "scripts/ops/native_pg_migrate.sh"
)

PLATFORM_RAW="all"
MODES_RAW="all"
ARTIFACTS_DIR="${PGRUST_MATRIX_ARTIFACTS_DIR:-}"
TIMEOUT=""
MODE="run"
SOAK_DURATION="${PGRUST_MATRIX_SOAK_DURATION:-10m}"

DO_BUILD=0
DO_SMOKE=0
DO_SQL=0
DO_ISOLATION=0
DO_UPGRADE=0
DO_BACKUP=0
DO_BENCHMARK=0
DO_SOAK=0
DO_OBSERVABILITY=0

PLATFORMS=()

usage() {
    cat <<'EOF'
Usage: live-drill-matrix.sh [options]

Options:
  --plan                 Print the resolved platform x mode matrix with
                         supported driver/gap status and planned commands; runs
                         no Docker/cargo/tests.
  --dry-run              Validate argv by delegating each mode's offline
                         dry-run (linux-full-regress.sh --dry-run, bench
                         --dry-run, soak --dry-run, observability --dry-run);
                         prints explicit GAP lines for unwired modes; starts
                         no Docker container and creates no run dirs.
  --check                Offline validation of matrix definitions and driver
                         scripts; prints supported/gap inventory; no execution.
  --platform NAME        linux/amd64, linux/arm64, or all (default: all).
  --modes LIST           Comma-separated modes or all/default. Valid:
                         build,smoke,sql,isolation,upgrade,backup,benchmark,
                         soak,observability.
  --artifacts-dir DIR    Host artifact directory for live build/smoke/sql/
                         isolation (linux-full-regress.sh), benchmark,
                         observability, or soak plan. Required for live
                         benchmark/observability execution; fail-closed GAP
                         when missing.
  --timeout SECONDS      Per-container/phase timeout passed to
                         linux-full-regress.sh (positive integer).
  -h, --help             Show this help and exit 0.

Modes:
  build,smoke,sql,isolation  delegate to scripts/ci/linux-full-regress.sh
                             with --platform (digest-pinned images)
  benchmark                  delegate to scripts/bench/bench_gate.sh (live
                             run requires --artifacts-dir)
  observability              delegate to deploy/monitoring/live_observability_drill.sh
                             (live run requires --artifacts-dir)
  upgrade,backup,soak        explicit fail-closed GAP (exit 78) for live runs;
                             scripts exist but the matrix orchestrator/wrapper
                             is not wired. --plan/--dry-run still show them.

Exit codes: 0 pass/plan/dry-run/check, 1 failure, 2 usage error, 78 GAP.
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

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

select_modes() {
    local raw="$1" item old_ifs
    [ -n "$raw" ] || usage_error "--modes must not be empty"
    old_ifs=$IFS
    IFS=,
    for item in $raw; do
        case "$item" in
            all|default)
                DO_BUILD=1
                DO_SMOKE=1
                DO_SQL=1
                DO_ISOLATION=1
                DO_UPGRADE=1
                DO_BACKUP=1
                DO_BENCHMARK=1
                DO_SOAK=1
                DO_OBSERVABILITY=1
                ;;
            build) DO_BUILD=1 ;;
            smoke) DO_SMOKE=1 ;;
            sql) DO_SQL=1 ;;
            isolation) DO_ISOLATION=1 ;;
            upgrade) DO_UPGRADE=1 ;;
            backup) DO_BACKUP=1 ;;
            benchmark) DO_BENCHMARK=1 ;;
            soak) DO_SOAK=1 ;;
            observability) DO_OBSERVABILITY=1 ;;
            *)
                IFS=$old_ifs
                usage_error "unknown mode '$item'"
                ;;
        esac
    done
    IFS=$old_ifs
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --plan)
            MODE="plan"
            shift
            ;;
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --check)
            MODE="check"
            shift
            ;;
        --platform)
            [ "$#" -ge 2 ] || usage_error "--platform requires a value"
            PLATFORM_RAW="$2"
            shift 2
            ;;
        --modes)
            [ "$#" -ge 2 ] || usage_error "--modes requires a value"
            MODES_RAW="$2"
            shift 2
            ;;
        --artifacts-dir)
            [ "$#" -ge 2 ] || usage_error "--artifacts-dir requires a value"
            ARTIFACTS_DIR="$2"
            shift 2
            ;;
        --timeout)
            [ "$#" -ge 2 ] || usage_error "--timeout requires a value"
            is_uint "$2" && [ "$2" -gt 0 ] || usage_error "--timeout requires a positive integer"
            TIMEOUT="$2"
            shift 2
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

case "$PLATFORM_RAW" in
    all)
        PLATFORMS=("linux/amd64" "linux/arm64")
        ;;
    linux/amd64|linux/arm64)
        PLATFORMS=("$PLATFORM_RAW")
        ;;
    *)
        usage_error "--platform must be linux/amd64, linux/arm64, or all (got '$PLATFORM_RAW')"
        ;;
esac

select_modes "$MODES_RAW"
if [ "$((DO_BUILD + DO_SMOKE + DO_SQL + DO_ISOLATION + DO_UPGRADE + DO_BACKUP + DO_BENCHMARK + DO_SOAK + DO_OBSERVABILITY))" -eq 0 ]; then
    usage_error "no modes selected"
fi

if [ -n "$ARTIFACTS_DIR" ]; then
    case "$ARTIFACTS_DIR" in
        /*) ;;
        *) ARTIFACTS_DIR="$(pwd -P)/$ARTIFACTS_DIR" ;;
    esac
fi

require_files() {
    local f
    for f in "$@"; do
        [ -f "$f" ] || { echo "FAIL: missing matrix driver script: $f" >&2; exit 1; }
    done
}

check_matrix_files() {
    require_files "$FULL_REGRESS_SCRIPT" "$BENCH_SCRIPT" "$SOAK_SCRIPT" "$OBS_SCRIPT"
    local f
    for f in "${BACKUP_SCRIPTS[@]}" "${UPGRADE_SCRIPTS[@]}"; do
        require_files "$ROOT/$f"
    done
}

full_regress_modes_csv() {
    local out="" m
    for m in build smoke sql isolation; do
        case "$m" in
            build) [ "$DO_BUILD" -eq 1 ] || continue ;;
            smoke) [ "$DO_SMOKE" -eq 1 ] || continue ;;
            sql) [ "$DO_SQL" -eq 1 ] || continue ;;
            isolation) [ "$DO_ISOLATION" -eq 1 ] || continue ;;
        esac
        if [ -n "$out" ]; then out="$out,$m"; else out="$m"; fi
    done
    printf '%s' "$out"
}

full_regress_artifacts_dir() {
    if [ -n "$ARTIFACTS_DIR" ]; then
        printf '%s' "$ARTIFACTS_DIR"
    else
        printf '%s' "${TMPDIR:-/tmp}/pgrust-live-drill-matrix-artifacts"
    fi
}

print_mode_plan() {
    local platform="$1" mode="$2" status driver note
    case "$mode" in
        build|smoke|sql|isolation)
            status="SUPPORTED"
            driver="scripts/ci/linux-full-regress.sh"
            note="delegate --platform $platform --modes $mode (digest-pinned docker images)"
            ;;
        benchmark)
            status="SUPPORTED_REQUIRES_ARTIFACT"
            driver="scripts/bench/bench_gate.sh"
            note="delegate with DOCKER_DEFAULT_PLATFORM=$platform; live run requires --artifacts-dir"
            ;;
        observability)
            status="SUPPORTED_REQUIRES_ARTIFACT"
            driver="deploy/monitoring/live_observability_drill.sh"
            note="delegate with DOCKER_DEFAULT_PLATFORM=$platform; live run requires --artifacts-dir"
            ;;
        soak)
            status="GAP"
            driver="scripts/soak/linux_container_soak.sh"
            note="live matrix wrapper not wired (soak-ci.yml runs bounded Docker soak separately); --dry-run validates harness argv"
            ;;
        upgrade)
            status="GAP"
            driver="scripts/ops/preflight_upgrade.sh,scripts/ops/logical_upgrade.sh,scripts/ops/native_pg_migrate.sh"
            note="live orchestration needs explicit prior/native artifacts and inputs; fail-closed GAP for live execution"
            ;;
        backup)
            status="GAP"
            driver="scripts/ops/backup_logical.sh,scripts/ops/restore_drill.sh,scripts/ops/backup_cadence.sh"
            note="live orchestration needs PG18 tools + pgrust artifact + target inputs; fail-closed GAP for live execution"
            ;;
        *)
            status="GAP"
            driver="unknown"
            note="unknown mode"
            ;;
    esac
    printf 'MATRIX platform=%s mode=%s status=%s driver=%s\n' "$platform" "$mode" "$status" "$driver"
    printf '  note: %s\n' "$note"
    if [ "$mode" = "build" ] || [ "$mode" = "smoke" ] || [ "$mode" = "sql" ] || [ "$mode" = "isolation" ]; then
        printf '  command: bash scripts/ci/linux-full-regress.sh --dry-run --platform %s --modes %s --artifacts-dir %s\n' \
            "$platform" "$mode" "$(full_regress_artifacts_dir)"
    elif [ "$mode" = "benchmark" ]; then
        printf '  command: DOCKER_DEFAULT_PLATFORM=%s bash scripts/bench/bench_gate.sh --dry-run [--artifact-dir DIR]\n' "$platform"
    elif [ "$mode" = "observability" ]; then
        printf '  command: DOCKER_DEFAULT_PLATFORM=%s bash deploy/monitoring/live_observability_drill.sh --dry-run [--artifact-dir DIR]\n' "$platform"
    elif [ "$mode" = "soak" ]; then
        printf '  command: bash scripts/soak/linux_container_soak.sh --dry-run --repo-dir REQ --run-dir TMP --artifact-dir DIR\n'
    fi
    return 0
}

selected_modes() {
    local m
    for m in build smoke sql isolation upgrade backup benchmark soak observability; do
        case "$m" in
            build) [ "$DO_BUILD" -eq 1 ] && printf '%s\n' "$m" ;;
            smoke) [ "$DO_SMOKE" -eq 1 ] && printf '%s\n' "$m" ;;
            sql) [ "$DO_SQL" -eq 1 ] && printf '%s\n' "$m" ;;
            isolation) [ "$DO_ISOLATION" -eq 1 ] && printf '%s\n' "$m" ;;
            upgrade) [ "$DO_UPGRADE" -eq 1 ] && printf '%s\n' "$m" ;;
            backup) [ "$DO_BACKUP" -eq 1 ] && printf '%s\n' "$m" ;;
            benchmark) [ "$DO_BENCHMARK" -eq 1 ] && printf '%s\n' "$m" ;;
            soak) [ "$DO_SOAK" -eq 1 ] && printf '%s\n' "$m" ;;
            observability) [ "$DO_OBSERVABILITY" -eq 1 ] && printf '%s\n' "$m" ;;
        esac
    done
    return 0
}

run_dry_run() {
    check_matrix_files
    local platform freg_csv
    freg_csv=$(full_regress_modes_csv)
    local modes
    modes=$(selected_modes)
    for platform in "${PLATFORMS[@]}"; do
        echo "== live-drill-matrix dry-run: platform=$platform =="
        if [ -n "$freg_csv" ]; then
            local freg_args=(--dry-run --platform "$platform" --modes "$freg_csv" \
                --artifacts-dir "$(full_regress_artifacts_dir)")
            if [ -n "$TIMEOUT" ]; then
                freg_args+=(--timeout "$TIMEOUT")
            fi
            echo "+ bash scripts/ci/linux-full-regress.sh --dry-run --platform $platform --modes $freg_csv (no Docker)"
            bash "$FULL_REGRESS_SCRIPT" "${freg_args[@]}"
        fi
        while IFS= read -r mode; do
            [ -n "$mode" ] || continue
            case "$mode" in
                build|smoke|sql|isolation) ;;
                benchmark)
                    local bench_args=(--dry-run)
                    if [ -n "$ARTIFACTS_DIR" ]; then
                        bench_args+=(--artifact-dir "$ARTIFACTS_DIR")
                    fi
                    echo "+ DOCKER_DEFAULT_PLATFORM=$platform bash scripts/bench/bench_gate.sh --dry-run (no Docker)"
                    env DOCKER_DEFAULT_PLATFORM="$platform" bash "$BENCH_SCRIPT" "${bench_args[@]}"
                    ;;
                soak)
                    local soak_tmp="${TMPDIR:-/tmp}/pgrust-live-drill-matrix-soak-${platform//\//-}"
                    echo "+ DOCKER_DEFAULT_PLATFORM=$platform bash scripts/soak/linux_container_soak.sh --dry-run (no server/files)"
                    env DOCKER_DEFAULT_PLATFORM="$platform" bash "$SOAK_SCRIPT" --dry-run \
                        --repo-dir "$ROOT" \
                        --run-dir "$soak_tmp/run" \
                        --artifact-dir "${ARTIFACTS_DIR:-/artifacts}" \
                        --duration "$SOAK_DURATION" \
                        --idle-conns 1000 --active-conns 64 \
                        --ramp-steps 1 --ramp-interval 1 \
                        --sample-interval 15 --checkpoint-interval 60
                    if [ -e "$soak_tmp/run" ]; then
                        echo "FAIL: soak --dry-run created $soak_tmp/run" >&2
                        exit 1
                    fi
                    ;;
                observability)
                    local obs_args=(--dry-run)
                    if [ -n "$ARTIFACTS_DIR" ]; then
                        obs_args+=(--artifact-dir "$ARTIFACTS_DIR")
                    fi
                    echo "+ DOCKER_DEFAULT_PLATFORM=$platform bash deploy/monitoring/live_observability_drill.sh --dry-run (no Docker)"
                    env DOCKER_DEFAULT_PLATFORM="$platform" bash "$OBS_SCRIPT" "${obs_args[@]}"
                    ;;
                upgrade)
                    echo "DRY-RUN: platform=$platform mode=upgrade GAP: live orchestration not wired; existing scripts: ${UPGRADE_SCRIPTS[*]} (requires explicit prior/native artifacts; not a pass)"
                    ;;
                backup)
                    echo "DRY-RUN: platform=$platform mode=backup GAP: live orchestration not wired; existing scripts: ${BACKUP_SCRIPTS[*]} (requires PG18 tools + pgrust artifact + target inputs; not a pass)"
                    ;;
            esac
        done <<< "$modes"
    done
    echo "live-drill-matrix: dry-run complete (no Docker run, no live claim)"
}

run_plan() {
    check_matrix_files
    local platform mode
    echo "live-drill-matrix: plan (offline; no Docker/test run)"
    echo "  root: $ROOT"
    echo "  platforms: ${PLATFORMS[*]}"
    echo "  artifacts_dir: ${ARTIFACTS_DIR:-<unset; required for live benchmark/observability>}"
    echo "  modes: $(selected_modes | tr '\n' ' ')"
    for platform in "${PLATFORMS[@]}"; do
        while IFS= read -r mode; do
            [ -n "$mode" ] || continue
            print_mode_plan "$platform" "$mode"
        done <<< "$(selected_modes)"
    done
    echo "live-drill-matrix: plan complete (support/gap status shown; hosted Actions disabled — local plan only)"
}

run_check() {
    check_matrix_files
    local platform mode f
    echo "live-drill-matrix: --check (offline validator; no execution, no sanitizer/live pass claim)"
    echo "  matrix: platforms=${PLATFORMS[*]} modes=$(selected_modes | tr '\n' ' ')"
    echo "  scripts:"
    for f in "$FULL_REGRESS_SCRIPT" "$BENCH_SCRIPT" "$SOAK_SCRIPT" "$OBS_SCRIPT" \
        "$ROOT/scripts/ops/backup_logical.sh" "$ROOT/scripts/ops/restore_drill.sh" \
        "$ROOT/scripts/ops/backup_cadence.sh" "$ROOT/scripts/ops/preflight_upgrade.sh" \
        "$ROOT/scripts/ops/logical_upgrade.sh" "$ROOT/scripts/ops/native_pg_migrate.sh"; do
        echo "    present: ${f#"$ROOT"/}"
    done
    for platform in "${PLATFORMS[@]}"; do
        while IFS= read -r mode; do
            [ -n "$mode" ] || continue
            case "$mode" in
                build|smoke|sql|isolation)
                    echo "  $platform/$mode: SUPPORTED (linux-full-regress.sh --platform)" ;;
                benchmark|observability)
                    echo "  $platform/$mode: SUPPORTED_REQUIRES_ARTIFACT (live requires --artifacts-dir)" ;;
                soak|upgrade|backup)
                    echo "  $platform/$mode: GAP (live matrix execution fails closed exit 78; dry-run plan available)" ;;
            esac
        done <<< "$(selected_modes)"
    done
    echo "live-drill-matrix: check OK (definitions/driver scripts valid; not a live drill pass)"
}

run_live() {
    check_matrix_files
    local platform mode freg_csv modes mode
    freg_csv=$(full_regress_modes_csv)
    modes=$(selected_modes)
    for platform in "${PLATFORMS[@]}"; do
        if [ -n "$freg_csv" ]; then
            local freg_args=(--platform "$platform" --modes "$freg_csv" \
                --artifacts-dir "$(full_regress_artifacts_dir)")
            if [ -n "$TIMEOUT" ]; then
                freg_args+=(--timeout "$TIMEOUT")
            fi
            echo "== live-drill-matrix: $platform modes=$freg_csv (linux-full-regress.sh) =="
            bash "$FULL_REGRESS_SCRIPT" "${freg_args[@]}"
        fi
        while IFS= read -r mode; do
            [ -n "$mode" ] || continue
            case "$mode" in
                build|smoke|sql|isolation) ;;
                benchmark)
                    [ -n "$ARTIFACTS_DIR" ] || gap "mode=benchmark platform=$platform requires --artifacts-dir (fail closed; no fake live benchmark)"
                    [ -d "$ARTIFACTS_DIR" ] || gap "mode=benchmark platform=$platform artifact directory not found: $ARTIFACTS_DIR"
                    echo "== live-drill-matrix: $platform mode=benchmark (bench_gate.sh) =="
                    env DOCKER_DEFAULT_PLATFORM="$platform" bash "$BENCH_SCRIPT" --artifact-dir "$ARTIFACTS_DIR"
                    ;;
                observability)
                    [ -n "$ARTIFACTS_DIR" ] || gap "mode=observability platform=$platform requires --artifacts-dir (fail closed; no fake live observability drill)"
                    [ -d "$ARTIFACTS_DIR" ] || gap "mode=observability platform=$platform artifact directory not found: $ARTIFACTS_DIR"
                    echo "== live-drill-matrix: $platform mode=observability (live_observability_drill.sh) =="
                    env DOCKER_DEFAULT_PLATFORM="$platform" bash "$OBS_SCRIPT" --artifact-dir "$ARTIFACTS_DIR"
                    ;;
                soak)
                    gap "mode=soak platform=$platform live matrix execution is a documented GAP: scripts/soak/linux_container_soak.sh exists and soak-ci.yml wires a bounded Docker soak, but this matrix has no container wrapper/artifact orchestration yet"
                    ;;
                upgrade)
                    gap "mode=upgrade platform=$platform live matrix execution is a documented GAP: scripts/ops/preflight_upgrade.sh, logical_upgrade.sh, native_pg_migrate.sh exist but require explicit prior/native artifacts and inputs"
                    ;;
                backup)
                    gap "mode=backup platform=$platform live matrix execution is a documented GAP: scripts/ops/backup_logical.sh, restore_drill.sh, backup_cadence.sh exist but require PG18 tools, pgrust artifact, and target inputs"
                    ;;
            esac
        done <<< "$modes"
    done
    echo "live-drill-matrix: requested live modes passed"
}

case "$MODE" in
    plan) run_plan ;;
    dry-run) run_dry_run ;;
    check) run_check ;;
    run) run_live ;;
esac
