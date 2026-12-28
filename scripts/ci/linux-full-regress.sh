#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
# linux-full-regress.sh — self-contained Linux/Docker orchestrator for the
# full-feature build, live smoke, 112-test SQL regression policy gate, and
# 510-test isolation schedule.
#
# Based on the documented local Linux containers from:
#   - W42/W48: rust:1.96-bookworm fast-profile full-feature build
#   - W49: postgres:18 SQL regression with PGDG PostgreSQL 18 dev headers/libs
#   - W50: postgres:18 isolation overlay with a PGRUST_TEST_MODULES=1 artifact
#
# It never installs packages on the host. apt-get/rustup/cargo run only inside
# disposable Docker containers, and only containers created by this script are
# removed on exit. Expected outputs and test SQL are never modified: the SQL
# lane keeps the raw pg_regress baseline policy gate (test-level allowance for
# the 13 documented divergences) and additionally enforces the hunk-level
# semantic gate from scripts/regress/analyze_sql_divergences.py against the
# ratified machine-readable register
# (scripts/regress/sql_divergence_register.json); any value mismatch, added
# error, unclassified hunk, unregistered label, or hunk-budget overflow fails.
#
# Bash 3.2+ compatible (macOS and Linux); no associative arrays.
#
# Exit codes: 0 all requested phases passed (or --dry-run/--help),
#             1 a phase or policy gate failed,
#             2 usage/configuration error.

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
DEFAULT_REPO_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)

REPO_DIR="$DEFAULT_REPO_DIR"
MODES_RAW="build,smoke,sql,isolation"
ARTIFACTS_DIR=""
ARTIFACTS_DIR_GIVEN=0
SAVE_ARTIFACTS_DIR=""
DRY_RUN=0
KEEP_BUILD_TARGET=0
FORCE_BUILD=0
BUILD_IMAGE="${PGRUST_LINUX_BUILD_IMAGE:-rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663}"
POSTGRES_IMAGE="${PGRUST_LINUX_POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
PLATFORM="${PGRUST_LINUX_PLATFORM:-}"
BUILD_JOBS="${PGRUST_BUILD_JOBS:-}"
CARGO_HOME_HOST="${PGRUST_LINUX_CARGO_HOME:-}"
PHASE_TIMEOUT=3600
ISOLATION_TIMEOUT=60
ISOLATION_SCHEDULE="full"
PG_LIBPQ_PIN="${PGRUST_PGDG_LIBPQ_PIN:-18.7-1.pgdg13+5}"
DOCKER_BIN="${DOCKER:-docker}"

# The 112-test Linux full-feature baseline: 99 PASS / 13 known divergences.
# Keep this list in lock-step with docs/production/regression-divergence-policy.md.
SQL_BASELINE_TESTS_TOTAL=112
KNOWN_DIVERGENCES="inet geometry create_index updatable_views select_distinct select_distinct_on subselect union join aggregates portals btree_index sysviews"

DO_BUILD=0
DO_SMOKE=0
DO_SQL=0
DO_ISOLATION=0
NEED_FULL=0
NEED_TESTMOD=0
OVERALL_RC=0

FULL_ARTIFACT=""
TESTMOD_ARTIFACT=""
PLANNED_FULL_ARTIFACT=""
PLANNED_TESTMOD_ARTIFACT=""

CONTAINER_PREFIX="pgrust-w53-linux-regress-$$-${RANDOM:-0}"
ACTIVE_CONTAINERS=""
HOST_UID=$(id -u)
HOST_GID=$(id -g)

usage() {
    cat <<'EOF'
Usage: linux-full-regress.sh [options]

Run the validated Linux full-feature regression lanes in disposable Docker
containers (digest-pinned rust:1.96-bookworm for builds, digest-pinned
postgres:18 for smoke/SQL/isolation). No host packages are installed; only
containers created by this script are removed on exit.

Options:
  --modes LIST            Comma-separated phases to run:
                          build,smoke,sql,isolation (default: all four).
  --artifacts-dir DIR     Host directory for built artifacts, logs, and
                          reports. If DIR already contains the expected
                          artifact layout (DIR/full-fast-profile and/or
                          DIR/test-modules-fast-profile, or a direct
                          postgres/initdb/psql+share tree), existing artifacts
                          are reused instead of rebuilt. Default: a fresh
                          mktemp directory under $TMPDIR (path printed).
  --repo-dir DIR          Repository checkout to mount read-only in containers.
                          Default: this script's repository root.
  --save-artifacts DIR    Copy built artifacts and reports to DIR outside the
                          repository (rejects a DIR inside --repo-dir).
  --full-schedule         Run the full 510-test isolation schedule (default;
                          accepted explicitly for clarity).
  --isolation-schedule S  Isolation schedule: full (default), overlay, or
                          vendor; passed to run-isolation-overlay.sh.
  --isolation-timeout N   Value passed as --timeout to
                          run-isolation-overlay.sh (default: 60; per-step is
                          N/2).
  --timeout SECONDS       Overall per-container watchdog timeout (default:
                          3600). On expiry only this script's container is
                          killed and the phase fails.
  --jobs N                Cargo -j for the build container (default: nproc).
  --build-image IMAGE     Rust build container image (default digest-pinned
                          rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663).
  --postgres-image IMAGE  PostgreSQL/SQL/isolation image (default
                          digest-pinned postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579).
  --platform PLATFORM     Docker --platform value passed to every container
                          run (default: unset = Docker host default; e.g.
                          linux/amd64 for x86_64 builds on an arm64 host).
  --cargo-home DIR        Host cargo home mounted at /cargo with
                          CARGO_HOME=/cargo (default: $HOME/.cargo if present).
  --pgdg-libpq-pin VER    Exact libpq5/libpq-dev Debian version installed in
                          the SQL container (default: 18.7-1.pgdg13+5, from
                          W49). Override only when the postgres:18 image's PGDG
                          package set changes.
  --force-build           Rebuild even when reusable artifacts are present.
  --keep-build-target     Keep DIR/cargo-target after a successful build
                          (default: removed after build to save CI disk).
  --semantic-report       Legacy compatibility flag (no-op): the hunk-level
                          semantic gate now always runs after the raw SQL
                          policy gate, writing
                          DIR/reports/sql-semantic-report.{md,json} from the
                          preserved raw batch results/diffs using the ratified
                          scripts/regress/sql_divergence_register.json. It
                          fails closed on any value mismatch, added error,
                          unclassified hunk, unregistered label, hunk-budget
                          overflow, or missing/extra register entry; the raw
                          policy allowance and raw evidence remain visible
                          separately.
  --dry-run               Validate options/paths and print the planned Docker
                          commands and container scripts without running
                          Docker, building, or starting tests.
  -h, --help              Show this help and exit 0.

Modes:
  build       Build fast-profile --features main_main/full without test modules
              into DIR/full-fast-profile, then incrementally build with
              PGRUST_TEST_MODULES=1 into DIR/test-modules-fast-profile.
  smoke       Run scripts/ci/live-pgrust-drills.sh --modes
              core,columnar,health,supervisor against the full artifact.
  sql         Run the 9 documented W49 batches (112 unique upstream SQL tests)
              in postgres:18 with PGDG PG18 headers/libs and exact libpq pin;
              classify PASS plus the 13 documented known divergences, failing
              on any new failure, missing/conflicting test, timeout, or new
              error marker (raw policy summary: DIR/reports/sql-summary.md),
              then always enforce the hunk-level semantic gate/register
              (DIR/reports/sql-semantic-report.{md,json}). Reports/diffs are
              saved under DIR/sql.
  isolation   Run run-isolation-overlay.sh (full 510-test schedule by default)
              in postgres:18 against the PGRUST_TEST_MODULES=1 full artifact,
              with report/logs saved under DIR/isolation and
              DIR/reports/isolation-summary.md.

Environment:
  DOCKER, PGRUST_BUILD_JOBS, PGRUST_LINUX_CARGO_HOME, PGRUST_LINUX_PLATFORM,
  PGRUST_LINUX_BUILD_IMAGE, PGRUST_LINUX_POSTGRES_IMAGE, PGRUST_PGDG_LIBPQ_PIN.

Policy/evidence:
  docs/production/regression-divergence-policy.md,
  docs/production/sql-regression-linux-full-results.md,
  docs/production/isolation-linux-results.md.

Unknown divergences are never marked PASS: the raw SQL policy gate allows only
the documented 13 baseline tests and still fails on unexpected error markers;
the always-on hunk-level semantic gate further requires the ratified register
status/labels/hunk budget per test and fails on any real result mismatch.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

resolve_path() {
    local raw="$1"
    if [ -d "$raw" ]; then
        (cd "$raw" && pwd -P)
    else
        case "$raw" in
            /*) printf '%s\n' "$raw" ;;
            *) printf '%s/%s\n' "$(pwd -P)" "$raw" ;;
        esac
    fi
}

path_is_inside() {
    local child="$1" parent="$2"
    case "$child/" in
        "$parent"/*) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Option parsing
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --full-schedule)
            ISOLATION_SCHEDULE="full"
            shift
            ;;
        --force-build)
            FORCE_BUILD=1
            shift
            ;;
        --semantic-report)
            # Legacy flag: hunk-level semantic gate is always enforced in SQL mode.
            shift
            ;;
        --keep-build-target)
            KEEP_BUILD_TARGET=1
            shift
            ;;
        --modes)
            need_value "$1" "$#"
            MODES_RAW="$2"
            shift 2
            ;;
        --artifacts-dir)
            need_value "$1" "$#"
            ARTIFACTS_DIR="$2"
            ARTIFACTS_DIR_GIVEN=1
            shift 2
            ;;
        --repo-dir)
            need_value "$1" "$#"
            REPO_DIR="$2"
            shift 2
            ;;
        --save-artifacts)
            need_value "$1" "$#"
            SAVE_ARTIFACTS_DIR="$2"
            shift 2
            ;;
        --isolation-schedule)
            need_value "$1" "$#"
            ISOLATION_SCHEDULE="$2"
            shift 2
            ;;
        --isolation-timeout)
            need_value "$1" "$#"
            if ! is_uint "$2" || [ "$2" -le 0 ]; then
                usage_error "--isolation-timeout must be a positive integer"
            fi
            ISOLATION_TIMEOUT="$2"
            shift 2
            ;;
        --timeout)
            need_value "$1" "$#"
            if ! is_uint "$2" || [ "$2" -le 0 ]; then
                usage_error "--timeout must be a positive integer"
            fi
            PHASE_TIMEOUT="$2"
            shift 2
            ;;
        --jobs)
            need_value "$1" "$#"
            if ! is_uint "$2" || [ "$2" -le 0 ]; then
                usage_error "--jobs must be a positive integer"
            fi
            BUILD_JOBS="$2"
            shift 2
            ;;
        --build-image)
            need_value "$1" "$#"
            BUILD_IMAGE="$2"
            shift 2
            ;;
        --postgres-image)
            need_value "$1" "$#"
            POSTGRES_IMAGE="$2"
            shift 2
            ;;
        --platform)
            need_value "$1" "$#"
            PLATFORM="$2"
            shift 2
            ;;
        --cargo-home)
            need_value "$1" "$#"
            CARGO_HOME_HOST="$2"
            shift 2
            ;;
        --pgdg-libpq-pin)
            need_value "$1" "$#"
            PG_LIBPQ_PIN="$2"
            shift 2
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                usage_error "unexpected argument: $1"
            fi
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

case "$ISOLATION_SCHEDULE" in
    full|overlay|vendor) ;;
    *) usage_error "--isolation-schedule must be full, overlay, or vendor (got '$ISOLATION_SCHEDULE')" ;;
esac

if [ -n "$PLATFORM" ]; then
    case "$PLATFORM" in
        *[!A-Za-z0-9._/-]*)
            usage_error "--platform must be a Docker platform such as linux/amd64 (got '$PLATFORM')"
            ;;
    esac
fi

if [ -z "$MODES_RAW" ]; then
    usage_error "--modes must not be empty"
fi
for mode in $(printf '%s' "$MODES_RAW" | tr ',' ' '); do
    case "$mode" in
        build) DO_BUILD=1 ;;
        smoke) DO_SMOKE=1 ;;
        sql) DO_SQL=1 ;;
        isolation) DO_ISOLATION=1 ;;
        *) usage_error "unknown mode '$mode' (expected build,smoke,sql,isolation)" ;;
    esac
done
if [ "$DO_BUILD" -eq 0 ] && [ "$DO_SMOKE" -eq 0 ] && [ "$DO_SQL" -eq 0 ] && [ "$DO_ISOLATION" -eq 0 ]; then
    usage_error "no modes selected"
fi

REPO_DIR=$(resolve_path "$REPO_DIR")
[ -d "$REPO_DIR" ] || usage_error "--repo-dir is not a directory: $REPO_DIR"
for required in \
    "$REPO_DIR/scripts/regress/run-sql-regression.sh" \
    "$REPO_DIR/scripts/regress/run-isolation-overlay.sh" \
    "$REPO_DIR/scripts/ci/live-pgrust-drills.sh" \
    "$REPO_DIR/crates/postgres-18.6-reference/src/test/regress/sql" \
    "$REPO_DIR/regress/isolation-overlay/schedule.extra"
do
    [ -e "$required" ] || die "repository prerequisite missing: $required"
done

if [ "$ARTIFACTS_DIR_GIVEN" -eq 0 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        ARTIFACTS_DIR="${TMPDIR:-/tmp}/pgrust-linux-full-regress.<mktemp>"
    else
        ARTIFACTS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-linux-full-regress.XXXXXX") || die "cannot create temporary artifacts directory"
        info "using temporary artifacts directory: $ARTIFACTS_DIR"
    fi
else
    ARTIFACTS_DIR=$(resolve_path "$ARTIFACTS_DIR")
fi

if [ -n "$SAVE_ARTIFACTS_DIR" ]; then
    SAVE_ARTIFACTS_DIR=$(resolve_path "$SAVE_ARTIFACTS_DIR")
    if path_is_inside "$SAVE_ARTIFACTS_DIR" "$REPO_DIR"; then
        usage_error "--save-artifacts must be outside the repository (got $SAVE_ARTIFACTS_DIR)"
    fi
    if [ "$SAVE_ARTIFACTS_DIR" = "$ARTIFACTS_DIR" ]; then
        usage_error "--save-artifacts must differ from --artifacts-dir"
    fi
fi

if [ -z "$CARGO_HOME_HOST" ] && [ -d "${HOME:-}/.cargo" ]; then
    CARGO_HOME_HOST="${HOME}/.cargo"
fi
if [ -n "$CARGO_HOME_HOST" ]; then
    case "$CARGO_HOME_HOST" in
        /*) ;;
        *) CARGO_HOME_HOST=$(resolve_path "$CARGO_HOME_HOST") ;;
    esac
fi

# ---------------------------------------------------------------------------
# Artifact detection and planning
# ---------------------------------------------------------------------------
detect_artifacts() {
    FULL_ARTIFACT=""
    TESTMOD_ARTIFACT=""
    PLANNED_FULL_ARTIFACT="$ARTIFACTS_DIR/full-fast-profile"
    PLANNED_TESTMOD_ARTIFACT="$ARTIFACTS_DIR/test-modules-fast-profile"
    if [ -x "$ARTIFACTS_DIR/full-fast-profile/postgres" ] && \
       [ -x "$ARTIFACTS_DIR/full-fast-profile/initdb" ] && \
       [ -x "$ARTIFACTS_DIR/full-fast-profile/psql" ] && \
       [ -f "$ARTIFACTS_DIR/full-fast-profile/share/postgres.bki" ]; then
        FULL_ARTIFACT="$ARTIFACTS_DIR/full-fast-profile"
    elif [ -x "$ARTIFACTS_DIR/postgres" ] && \
         [ -x "$ARTIFACTS_DIR/initdb" ] && \
         [ -x "$ARTIFACTS_DIR/psql" ] && \
         [ -f "$ARTIFACTS_DIR/share/postgres.bki" ]; then
        FULL_ARTIFACT="$ARTIFACTS_DIR"
    fi
    if [ -x "$ARTIFACTS_DIR/test-modules-fast-profile/postgres" ] && \
       [ -x "$ARTIFACTS_DIR/test-modules-fast-profile/initdb" ] && \
       [ -x "$ARTIFACTS_DIR/test-modules-fast-profile/psql" ] && \
       [ -f "$ARTIFACTS_DIR/test-modules-fast-profile/share/postgres.bki" ] && \
       [ -f "$ARTIFACTS_DIR/test-modules-fast-profile/share/extension/injection_points.control" ]; then
        TESTMOD_ARTIFACT="$ARTIFACTS_DIR/test-modules-fast-profile"
    elif [ -x "$ARTIFACTS_DIR/postgres" ] && \
         [ -f "$ARTIFACTS_DIR/share/extension/injection_points.control" ]; then
        TESTMOD_ARTIFACT="$ARTIFACTS_DIR"
    fi
}

detect_artifacts

if [ "$DO_SMOKE" -eq 1 ]; then NEED_FULL=1; fi
if [ "$DO_SQL" -eq 1 ]; then NEED_FULL=1; fi
if [ "$DO_ISOLATION" -eq 1 ]; then NEED_TESTMOD=1; fi

BUILD_FULL=0
BUILD_TESTMOD=0
if [ "$DO_BUILD" -eq 1 ]; then
    if [ "$FORCE_BUILD" -eq 1 ]; then
        BUILD_FULL=1
        BUILD_TESTMOD=1
    else
        [ -n "$FULL_ARTIFACT" ] || BUILD_FULL=1
        [ -n "$TESTMOD_ARTIFACT" ] || BUILD_TESTMOD=1
    fi
fi

if [ "$DRY_RUN" -eq 0 ]; then
    if [ "$DO_BUILD" -eq 0 ]; then
        if [ "$NEED_FULL" -eq 1 ] && [ -z "$FULL_ARTIFACT" ]; then
            die "full-feature artifact not found under $ARTIFACTS_DIR (expected full-fast-profile/ or direct postgres/initdb/psql+share); run --modes build first or pass existing --artifacts-dir"
        fi
        if [ "$NEED_TESTMOD" -eq 1 ] && [ -z "$TESTMOD_ARTIFACT" ]; then
            die "PGRUST_TEST_MODULES=1 full artifact not found under $ARTIFACTS_DIR (expected test-modules-fast-profile/ with share/extension/injection_points.control); run --modes build first or pass existing --artifacts-dir"
        fi
    elif [ "$BUILD_FULL" -eq 0 ] && [ "$NEED_FULL" -eq 1 ] && [ -z "$FULL_ARTIFACT" ]; then
        die "internal error: full artifact missing and not scheduled for build"
    elif [ "$BUILD_TESTMOD" -eq 0 ] && [ "$NEED_TESTMOD" -eq 1 ] && [ -z "$TESTMOD_ARTIFACT" ]; then
        die "internal error: test-module artifact missing and not scheduled for build"
    fi
    command -v "$DOCKER_BIN" >/dev/null 2>&1 || die "docker command not found: $DOCKER_BIN"
fi

if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$ARTIFACTS_DIR/reports" "$ARTIFACTS_DIR/sql" "$ARTIFACTS_DIR/isolation"
    chmod 0777 "$ARTIFACTS_DIR/reports" "$ARTIFACTS_DIR/sql" "$ARTIFACTS_DIR/isolation" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Cleanup: remove only containers this script created
# ---------------------------------------------------------------------------
# Invoked through `trap cleanup EXIT`; ShellCheck < 0.10 flags the whole trap
# body as unreachable (SC2317) even though the trap invokes it.
# shellcheck disable=SC2317
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    local c
    for c in $ACTIVE_CONTAINERS; do
        if [ -n "$c" ]; then
            "$DOCKER_BIN" rm -f "$c" >/dev/null 2>&1 || true
        fi
    done
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_phase() {
    local phase="$1"
    local timeout_sec="$2"
    local log_file="$3"
    shift 3
    local name="${CONTAINER_PREFIX}-${phase}"
    ACTIVE_CONTAINERS="$ACTIVE_CONTAINERS $name"
    info "starting container phase: $phase (timeout ${timeout_sec}s, log $log_file)"
    "$DOCKER_BIN" run --rm --name "$name" "$@" >"$log_file" 2>&1 &
    local pid=$!
    local start now rc
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        now=$(date +%s)
        if [ "$timeout_sec" -gt 0 ] && [ $((now - start)) -ge "$timeout_sec" ]; then
            printf '%s: error: %s phase timed out after %ss; killing container %s\n' \
                "$SCRIPT_NAME" "$phase" "$timeout_sec" "$name" >&2
            "$DOCKER_BIN" kill "$name" >/dev/null 2>&1 || true
            kill -TERM "$pid" 2>/dev/null || true
            sleep 1
            kill -KILL "$pid" 2>/dev/null || true
            set +e
            wait "$pid" 2>/dev/null
            set -e
            "$DOCKER_BIN" rm -f "$name" >/dev/null 2>&1 || true
            return 124
        fi
        sleep 1
    done
    set +e
    wait "$pid"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '%s: error: %s phase failed (exit %s); log: %s\n' "$SCRIPT_NAME" "$phase" "$rc" "$log_file" >&2
        tail -n 80 "$log_file" >&2 || true
        return "$rc"
    fi
    info "completed container phase: $phase"
    return 0
}

print_docker_prefix() {
    local name="$1"
    shift
    printf '[dry-run] %s run --rm --name %s' "$DOCKER_BIN" "$name"
    local a
    for a in "$@"; do
        printf ' %q' "$a"
    done
}

# ---------------------------------------------------------------------------
# Container scripts (kept as functions so --dry-run can print them verbatim)
# ---------------------------------------------------------------------------
build_container_script() {
    cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates
# rustup's post-install proxy step expects its own CARGO_HOME (/usr/local/cargo
# in rust:1.96-bookworm); a registry-only cache mounted at /cargo has no
# rustup proxy, so install the toolchain with the image's CARGO_HOME and only
# then build with CARGO_HOME=/cargo.
CARGO_HOME=/usr/local/cargo rustup toolchain install 1.96.0 --profile minimal --component rustfmt,clippy
export RUSTUP_TOOLCHAIN=1.96.0
rustc --version
cargo --version
mkdir -p /artifacts/reports
JOBS="${BUILD_JOBS:-}"
if [ -z "$JOBS" ]; then
  JOBS=$(nproc 2>/dev/null || echo 2)
fi
cd /repo
if [ "${BUILD_FULL:-0}" = "1" ]; then
  echo "=== full-feature build: --features main_main/full ==="
  cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql --features main_main/full -j "$JOBS" \
    2>&1 | tee /artifacts/reports/build-full.log
  rm -rf /artifacts/full-fast-profile
  mkdir -p /artifacts/full-fast-profile
  cp -p "$CARGO_TARGET_DIR/fast-profile/postgres" /artifacts/full-fast-profile/postgres
  cp -p "$CARGO_TARGET_DIR/fast-profile/initdb" /artifacts/full-fast-profile/initdb
  cp -p "$CARGO_TARGET_DIR/fast-profile/psql" /artifacts/full-fast-profile/psql
  cp -R "$CARGO_TARGET_DIR/fast-profile/share" /artifacts/full-fast-profile/share
  (cd /artifacts/full-fast-profile && sha256sum postgres initdb psql > SHA256SUMS)
  test -f /artifacts/full-fast-profile/share/postgres.bki
  echo "=== full-feature build OK ==="
fi
if [ "${BUILD_TESTMOD:-0}" = "1" ]; then
  echo "=== full-feature + PGRUST_TEST_MODULES=1 build ==="
  PGRUST_TEST_MODULES=1 cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql --features main_main/full -j "$JOBS" \
    2>&1 | tee /artifacts/reports/build-test-modules.log
  if [ ! -f "$CARGO_TARGET_DIR/fast-profile/share/extension/injection_points.control" ]; then
    echo "error: PGRUST_TEST_MODULES=1 build did not stage injection_points.control (stale seams_init?)" >&2
    exit 1
  fi
  rm -rf /artifacts/test-modules-fast-profile
  mkdir -p /artifacts/test-modules-fast-profile
  cp -p "$CARGO_TARGET_DIR/fast-profile/postgres" /artifacts/test-modules-fast-profile/postgres
  cp -p "$CARGO_TARGET_DIR/fast-profile/initdb" /artifacts/test-modules-fast-profile/initdb
  cp -p "$CARGO_TARGET_DIR/fast-profile/psql" /artifacts/test-modules-fast-profile/psql
  cp -R "$CARGO_TARGET_DIR/fast-profile/share" /artifacts/test-modules-fast-profile/share
  (cd /artifacts/test-modules-fast-profile && sha256sum postgres initdb psql > SHA256SUMS)
  test -f /artifacts/test-modules-fast-profile/share/postgres.bki
  test -f /artifacts/test-modules-fast-profile/share/extension/injection_points.control
  echo "=== test-modules build OK ==="
fi
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" \
  /artifacts/full-fast-profile /artifacts/test-modules-fast-profile \
  /artifacts/cargo-target /artifacts/reports 2>/dev/null || true
EOS
}

smoke_container_script() {
    cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends python3 procps >/dev/null
mkdir -p /out
chmod 0777 /out 2>/dev/null || true
set +e
su -s /bin/bash postgres -c 'cd /repo && bash scripts/ci/live-pgrust-drills.sh --bin-dir /artifacts --modes core,columnar,health,supervisor --timeout 180 --report /out/smoke.md --json-report /out/smoke.json'
rc=$?
set -e
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out 2>/dev/null || true
exit "$rc"
EOS
}

sql_batches_spec() {
    cat <<'EOF'
A|600|boolean,char,name,varchar,text,int2,int4,int8,oid,float4,float8,bit,numeric,txid,uuid,enum,money,rangetypes,pg_lsn,regproc
B|900|rangetypes,strings,md5,numerology,point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,inet,macaddr,macaddr8,multirangetypes
C|900|point,lseg,line,box,path,polygon,circle,date,time,timetz,timestamp,timestamptz,interval,geometry,horology,tstypes,regex,misc_sanity,comments,expressions,unicode,xid,mvcc,database,euc_kr
D|900|create_misc,create_operator,create_procedure,create_table,create_schema,create_index,create_index_spgist,index_including,index_including_gist,create_aggregate,create_function_sql,create_cast,constraints,select,inherit,typed_table,vacuum,drop_if_exists,updatable_views,roleattributes,create_am,hash_func,errors,infinite_recurse
E|900|create_misc,create_aggregate,select_into,select_distinct,select_distinct_on,select_implicit,select_having,subselect,union,case,join,aggregates,transactions,random,portals,arrays,btree_index,hash_index,update,delete,namespace,prepared_xacts
F2|600|json,jsonb,jsonpath,jsonpath_encoding,json_encoding,sysviews,dependency,dbsize,tablesample,init_privs,drop_operator,replica_identity
F3|180|gist,spgist
F4|240|create_index,brin
G|180|gin
EOF
}

sql_container_script() {
    cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  build-essential postgresql-server-dev-18 python3 procps
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  libselinux1-dev libzstd-dev liblz4-dev libxslt1-dev libxml2-dev \
  libpam0g-dev libkrb5-dev zlib1g-dev libreadline-dev libnuma-dev libssl-dev
# W49 pin: postgresql-server-dev-18 pulls libpq-dev/libpq5 19.x from
# trixie-pgdg; pin both to the PG18.7 package matching the image's PG18 tools.
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends \
  "libpq5=${PG_LIBPQ_PIN}" "libpq-dev=${PG_LIBPQ_PIN}"
mkdir -p /out/reports
chmod 0777 /out /out/reports 2>/dev/null || true
printf '%s\n' "$SQL_BATCH_SPEC" > /tmp/pgrust-sql-batches.txt
chmod 0644 /tmp/pgrust-sql-batches.txt
cat > /tmp/pgrust-sql-run.sh <<'RUNB'
set -uo pipefail
cd /repo
run_batch() {
  name="$1"
  timeout_arg="$2"
  tests="$3"
  mkdir -p "/tmp/pgrust-sql/$name" "/out/$name" "/out/reports"
  bash scripts/regress/run-sql-regression.sh \
    --bin-dir /artifacts \
    --pg-bin /usr/lib/postgresql/18/bin \
    --tests "$tests" \
    --timeout "$timeout_arg" \
    --work-dir "/tmp/pgrust-sql/$name" \
    --report "/out/reports/$name.md" \
    >"/out/$name/run.out" 2>&1
  rc=$?
  printf '%s\n' "$rc" > "/out/$name/exit_code"
  cp -f "/tmp/pgrust-sql/$name/out/regression.diffs" "/out/$name/regression.diffs" 2>/dev/null || true
  cp -R "/tmp/pgrust-sql/$name/out/results" "/out/$name/results" 2>/dev/null || true
  cp -f "/tmp/pgrust-sql/$name/logs/pg_regress.log" "/out/$name/pg_regress.log" 2>/dev/null || true
  cp -f "/tmp/pgrust-sql/$name/logs/server.log" "/out/$name/server.log" 2>/dev/null || true
  cp -f "/tmp/pgrust-sql/$name/logs/setup.log" "/out/$name/setup.log" 2>/dev/null || true
  printf 'batch %s rc=%s\n' "$name" "$rc"
  return 0
}
while IFS='|' read -r bname btimeout btests; do
  [ -n "${bname:-}" ] || continue
  run_batch "$bname" "$btimeout" "$btests"
done < /tmp/pgrust-sql-batches.txt
exit 0
RUNB
chmod 0755 /tmp/pgrust-sql-run.sh
set +e
su -s /bin/bash postgres -c 'bash /tmp/pgrust-sql-run.sh'
rc=$?
set -e
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out 2>/dev/null || true
exit "$rc"
EOS
}

isolation_container_script() {
    cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  postgresql-server-dev-18 build-essential bison flex python3
# W49 pin: postgresql-server-dev-18 pulls libpq-dev/libpq5 19.x from
# trixie-pgdg; pin both to the PG18.7 package matching the image's PG18 tools.
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends \
  "libpq5=${PG_LIBPQ_PIN}" "libpq-dev=${PG_LIBPQ_PIN}"
if ! id -u pgrust >/dev/null 2>&1; then
  useradd -m -s /bin/bash pgrust
fi
mkdir -p /out /tmp/pgrust-iso-run
chmod 0777 /out /tmp/pgrust-iso-run 2>/dev/null || true
find /tmp/pgrust-iso-run -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
chown pgrust:pgrust /tmp/pgrust-iso-run
cat > /tmp/pgrust-iso-run.sh <<'ISORUN'
set -uo pipefail
cd /repo
schedule="${1:-full}"
timeout_arg="${2:-60}"
report_name="isolation-${schedule}.md"
if [ "$schedule" = "full" ]; then
  report_name="isolation-full-510.md"
fi
bash scripts/regress/run-isolation-overlay.sh \
  --bin-dir /artifact \
  --pg-bin /usr/lib/postgresql/18/bin \
  --schedule "$schedule" \
  --timeout "$timeout_arg" \
  --work-dir /tmp/pgrust-iso-run \
  --keep \
  --report "/out/$report_name"
rc=$?
printf '%s\n' "$rc" > /out/exit_code
cp -f /tmp/pgrust-iso-run/logs/pg_isolation_regress.log "/out/isolation-${schedule}-pg_isolation_regress.log" 2>/dev/null || true
cp -f /tmp/pgrust-iso-run/logs/server.log "/out/isolation-${schedule}-server.log" 2>/dev/null || true
cp -f /tmp/pgrust-iso-run/output/regression.diffs "/out/isolation-${schedule}-regression.diffs" 2>/dev/null || true
cp -f /tmp/pgrust-iso-run/logs/compile.log "/out/isolation-${schedule}-compile.log" 2>/dev/null || true
exit "$rc"
ISORUN
chmod 0755 /tmp/pgrust-iso-run.sh
set +e
su -s /bin/bash pgrust -c "bash /tmp/pgrust-iso-run.sh '$ISOLATION_SCHEDULE' '$ISOLATION_TIMEOUT'"
rc=$?
set -e
printf '%s\n' "$rc" > /out/container_exit_code
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out 2>/dev/null || true
exit "$rc"
EOS
}

# ---------------------------------------------------------------------------
# Phase: build
# ---------------------------------------------------------------------------
run_build_phase() {
    local full_art_display testmod_art_display
    full_art_display="${FULL_ARTIFACT:-$PLANNED_FULL_ARTIFACT}"
    testmod_art_display="${TESTMOD_ARTIFACT:-$PLANNED_TESTMOD_ARTIFACT}"

    if [ "$BUILD_FULL" -eq 0 ] && [ "$BUILD_TESTMOD" -eq 0 ]; then
        info "reusing existing artifacts: full=$FULL_ARTIFACT test-modules=$TESTMOD_ARTIFACT"
        return 0
    fi

    local -a args
    args=(
        -v "$REPO_DIR:/repo:ro"
        -v "$ARTIFACTS_DIR:/artifacts:rw"
        -e "HOST_UID=$HOST_UID"
        -e "HOST_GID=$HOST_GID"
        -e "CARGO_TARGET_DIR=/artifacts/cargo-target"
        -e "BUILD_FULL=$BUILD_FULL"
        -e "BUILD_TESTMOD=$BUILD_TESTMOD"
        -e "BUILD_JOBS=$BUILD_JOBS"
    )
    if [ -n "$PLATFORM" ]; then
        args=(--platform "$PLATFORM" "${args[@]}")
    fi
    if [ -n "$CARGO_HOME_HOST" ] && [ -d "$CARGO_HOME_HOST" ]; then
        args+=(-v "$CARGO_HOME_HOST:/cargo:rw" -e "CARGO_HOME=/cargo")
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        print_docker_prefix "${CONTAINER_PREFIX}-build" "${args[@]}"
        printf ' %s bash -c %q\n' "$BUILD_IMAGE" "<inline script below>"
        printf '  # full artifact: %s\n' "$full_art_display"
        printf '  # test-mod artifact: %s\n' "$testmod_art_display"
        printf '  # container script:\n'
        build_container_script | sed 's/^/    /'
        return 0
    fi

    info "building artifacts in $BUILD_IMAGE (full=$BUILD_FULL test-modules=$BUILD_TESTMOD)"
    if ! run_phase "build" "$PHASE_TIMEOUT" "$ARTIFACTS_DIR/reports/build-phase.log" \
        "${args[@]}" "$BUILD_IMAGE" bash -c "$(build_container_script)"; then
        return 1
    fi

    detect_artifacts
    if [ "$BUILD_FULL" -eq 1 ] && [ -z "$FULL_ARTIFACT" ]; then
        printf '%s: error: full artifact was not produced under %s\n' "$SCRIPT_NAME" "$ARTIFACTS_DIR" >&2
        return 1
    fi
    if [ "$BUILD_TESTMOD" -eq 1 ] && [ -z "$TESTMOD_ARTIFACT" ]; then
        printf '%s: error: test-module artifact was not produced under %s\n' "$SCRIPT_NAME" "$ARTIFACTS_DIR" >&2
        return 1
    fi
    if [ "$KEEP_BUILD_TARGET" -eq 0 ] && [ -d "$ARTIFACTS_DIR/cargo-target" ]; then
        rm -rf "$ARTIFACTS_DIR/cargo-target"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Phase: smoke
# ---------------------------------------------------------------------------
run_smoke_phase() {
    local artifact="$FULL_ARTIFACT"
    if [ -z "$artifact" ]; then
        artifact="$PLANNED_FULL_ARTIFACT"
    fi
    local -a args
    args=(
        -v "$REPO_DIR:/repo:ro"
        -v "$artifact:/artifacts:ro"
        -v "$ARTIFACTS_DIR/reports:/out:rw"
        -e "HOST_UID=$HOST_UID"
        -e "HOST_GID=$HOST_GID"
    )
    if [ -n "$PLATFORM" ]; then
        args=(--platform "$PLATFORM" "${args[@]}")
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        print_docker_prefix "${CONTAINER_PREFIX}-smoke" "${args[@]}"
        printf ' %s bash -c %q\n' "$POSTGRES_IMAGE" "<inline script below>"
        printf '  # smoke report: %s/reports/smoke.md\n' "$ARTIFACTS_DIR"
        printf '  # container script:\n'
        smoke_container_script | sed 's/^/    /'
        return 0
    fi
    rm -f "$ARTIFACTS_DIR/reports/smoke.md" "$ARTIFACTS_DIR/reports/smoke.json"
    info "running live smoke against $artifact in $POSTGRES_IMAGE"
    if ! run_phase "smoke" "$PHASE_TIMEOUT" "$ARTIFACTS_DIR/reports/smoke-phase.log" \
        "${args[@]}" "$POSTGRES_IMAGE" bash -c "$(smoke_container_script)"; then
        return 1
    fi
    if [ ! -s "$ARTIFACTS_DIR/reports/smoke.md" ]; then
        printf '%s: error: smoke report missing: %s\n' "$SCRIPT_NAME" "$ARTIFACTS_DIR/reports/smoke.md" >&2
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Phase: SQL regression (9 W49 batches + policy classification)
# ---------------------------------------------------------------------------
sql_policy_summary() {
    local sql_dir="$1"
    local report="$ARTIFACTS_DIR/reports/sql-summary.md"
    local results_file="$ARTIFACTS_DIR/reports/sql-results.tsv"
    local errors_file="$ARTIFACTS_DIR/reports/sql-policy-errors.txt"
    local markers_file="$ARTIFACTS_DIR/reports/sql-unexpected-markers.txt"
    local batch_problems=""
    local batch
    local batch_rc
    local logs=""
    local log_count=0

    for batch in A B C D E F2 F3 F4 G; do
        if [ ! -f "$sql_dir/$batch/pg_regress.log" ]; then
            batch_problems="${batch_problems}missing-log:$batch "
            continue
        fi
        logs="$logs $sql_dir/$batch/pg_regress.log"
        log_count=$((log_count + 1))
        if [ -f "$sql_dir/$batch/exit_code" ]; then
            batch_rc=$(tr -d '[:space:]' < "$sql_dir/$batch/exit_code")
        else
            batch_problems="${batch_problems}missing-exit-code:$batch "
            continue
        fi
        case "$batch_rc" in
            0|1) ;;
            *) batch_problems="${batch_problems}unexpected-batch-rc:${batch}=${batch_rc} " ;;
        esac
    done

    : > "$results_file"
    : > "$errors_file"
    local awk_rc=0
    if [ "$log_count" -gt 0 ]; then
        set +e
        # shellcheck disable=SC2086
        awk -v known="$KNOWN_DIVERGENCES" -v expected_total="$SQL_BASELINE_TESTS_TOTAL" '
        function batch_name(f,    parts, n) {
            n = split(f, parts, "/");
            return parts[n - 1];
        }
        BEGIN {
            n = split(known, ka, " ");
            for (i = 1; i <= n; i++) known_set[ka[i]] = 1;
            conflicts = 0;
            known_fail = 0;
            unexpected_fail = 0;
        }
        /^(not )?ok[ \t]+[0-9]+[ \t]+-[ \t]*/ {
            status = "PASS";
            if ($0 ~ /^not ok/) status = "FAIL";
            line = $0;
            sub(/^(not )?ok[ \t]+[0-9]+[ \t]+-[ \t]*/, "", line);
            split(line, a, /[ \t]+/);
            t = a[1];
            if (t == "") next;
            if (!(t in seen)) {
                seen[t] = status;
                batch_of[t] = batch_name(FILENAME);
                if (status == "FAIL") {
                    if (t in known_set) known_fail++;
                    else unexpected_fail++;
                }
            } else if (seen[t] != status) {
                conflicts++;
                print "conflict " t ": " seen[t] " vs " status " (" FILENAME ")" > "/dev/stderr";
            }
        }
        END {
            unique = 0;
            pass = 0;
            fail = 0;
            known_pass = 0;
            known_missing = 0;
            for (t in seen) {
                unique++;
                if (seen[t] == "PASS") {
                    pass++;
                    if (t in known_set) known_pass++;
                } else {
                    fail++;
                }
                printf "ROW\t%s\t%s\t%s\t%s\n", t, seen[t], ((t in known_set) ? "known" : "not-known"), batch_of[t];
            }
            for (t in known_set) {
                if (!(t in seen)) {
                    known_missing++;
                    printf "MISSING_KNOWN\t%s\n", t;
                }
            }
            printf "SUMMARY\tunique=%d\tpass=%d\tfail=%d\tknown_fail=%d\tunexpected_fail=%d\tconflicts=%d\tknown_missing=%d\tknown_pass=%d\texpected=%d\n", \
                unique, pass, fail, known_fail, unexpected_fail, conflicts, known_missing, known_pass, expected_total;
            if (unique != expected_total || unexpected_fail > 0 || conflicts > 0 || known_missing > 0) {
                exit 1;
            }
            exit 0;
        }
        ' $logs > "$results_file" 2>"$errors_file"
        awk_rc=$?
        set -e
    else
        awk_rc=1
        printf 'no pg_regress.log files found under %s\n' "$sql_dir" > "$errors_file"
    fi

    # Scan raw diffs/server logs/run output for new internal error markers.
    : > "$markers_file"
    local f
    for f in "$sql_dir"/*/regression.diffs; do
        [ -f "$f" ] || continue
        grep -n -E '^\+.*(ERROR:|FATAL:|panic|leader_tls|gravity: refused|could not access file)' "$f" >> "$markers_file" 2>/dev/null || true
    done
    for f in "$sql_dir"/*/server.log; do
        [ -f "$f" ] || continue
        # Documented test_setup.sql fixture limitation: pgrust has no C
        # extension ABI, so the intentional absent regress.so helper probe is
        # expected once per batch and is not a new error marker.
        grep -n -E 'FATAL:|panic|leader_tls|gravity: refused|could not access file' "$f" 2>/dev/null | \
            grep -v -E 'terminating connection due to administrator command|could not access file "[^"]*/no-extension/regress\.so": No such file or directory' >> "$markers_file" || true
    done
    for f in "$sql_dir"/*/run.out; do
        [ -f "$f" ] || continue
        grep -n -E 'timed out after|server exited during|initdb failed|prerequisites failed|failed to compile' "$f" >> "$markers_file" 2>/dev/null || true
    done

    local summary_line
    summary_line=$(grep '^SUMMARY' "$results_file" 2>/dev/null | tail -n 1 || true)
    local unique pass fail known_fail unexpected_fail conflicts known_missing known_pass expected
    summary_field() {
        printf '%s\n' "$summary_line" | tr '\t' '\n' | sed -n "s/^$1=//p" | head -n 1
    }
    unique=$(summary_field unique)
    pass=$(summary_field pass)
    fail=$(summary_field fail)
    known_fail=$(summary_field known_fail)
    unexpected_fail=$(summary_field unexpected_fail)
    conflicts=$(summary_field conflicts)
    known_missing=$(summary_field known_missing)
    known_pass=$(summary_field known_pass)
    expected=$(summary_field expected)
    [ -n "$unique" ] || unique="0"
    [ -n "$pass" ] || pass="0"
    [ -n "$fail" ] || fail="0"
    [ -n "$known_fail" ] || known_fail="0"
    [ -n "$unexpected_fail" ] || unexpected_fail="0"
    [ -n "$conflicts" ] || conflicts="0"
    [ -n "$known_missing" ] || known_missing="0"
    [ -n "$known_pass" ] || known_pass="0"
    [ -n "$expected" ] || expected="$SQL_BASELINE_TESTS_TOTAL"

    local marker_count=0
    if [ -s "$markers_file" ]; then
        marker_count=$(wc -l < "$markers_file" | tr -d '[:space:]')
    fi

    local policy_status="PASS"
    local policy_reason="all 112 tests present; only the 13 documented divergences failed"
    if [ "$awk_rc" -ne 0 ] || [ -n "$batch_problems" ] || [ "$marker_count" -ne 0 ]; then
        policy_status="FAIL"
        policy_reason="unexpected failure/missing/conflict/marker (see details)"
    fi

    {
        printf '# SQL regression policy summary (Linux full-feature)\n\n'
        printf -- '- Generated: %s UTC\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf -- '- Policy gate: **%s** — %s\n' "$policy_status" "$policy_reason"
        printf -- '- Policy: `docs/production/regression-divergence-policy.md`; register: `scripts/regress/sql_divergence_register.json`\n'
        printf -- '- Semantic hunk-level gate: always enforced separately (see `%s/reports/sql-semantic-report.{md,json}`); this raw policy summary does not imply upstream 112/112 pass\n' "$ARTIFACTS_DIR"
        printf -- '- Artifact: `%s`\n' "${FULL_ARTIFACT:-$PLANNED_FULL_ARTIFACT}"
        printf -- '- Raw batches: `%s` (9 W49 batches, unmodified corpus, no expected-output edits)\n' "$sql_dir"
        printf -- '- Unique tests: %s (expected %s); PASS: %s; FAIL: %s; known baseline divergences failing: %s; unexpected failures: %s; conflicts: %s; known tests missing: %s; known tests now passing: %s\n' \
            "$unique" "$expected" "$pass" "$fail" "$known_fail" "$unexpected_fail" "$conflicts" "$known_missing" "$known_pass"
        printf -- '- Unexpected error markers/diagnostics: %s (see `%s`)\n' "$marker_count" "$markers_file"
        if [ -n "$batch_problems" ]; then
            printf -- '- Batch problems: %s\n' "$batch_problems"
        fi
        printf '\n## Raw batch exit codes\n\n'
        for batch in A B C D E F2 F3 F4 G; do
            if [ -f "$sql_dir/$batch/exit_code" ]; then
                printf -- '- %s: `%s` (report: `%s/reports/%s.md`)\n' "$batch" "$(tr -d '[:space:]' < "$sql_dir/$batch/exit_code")" "$sql_dir" "$batch"
            else
                printf -- '- %s: missing exit code\n' "$batch"
            fi
        done
        printf '\n## Known divergence failures (allowed by baseline policy; raw diffs preserved)\n\n'
        if [ -s "$results_file" ]; then
            awk -F'\t' '$1 == "ROW" && $3 == "FAIL" && $4 == "known" { printf "- `%s` (batch %s; raw diff preserved)\n", $2, $5 }' "$results_file" || true
        fi
        printf '\n## Unexpected failures (must be empty for PASS)\n\n'
        if [ -s "$results_file" ]; then
            local bad_fail
            bad_fail=$(awk -F'\t' '$1 == "ROW" && $3 == "FAIL" && $4 != "known" { printf "- `%s`\n", $2 }' "$results_file" || true)
            if [ -n "$bad_fail" ]; then
                printf '%s\n' "$bad_fail"
            else
                printf 'None.\n'
            fi
        else
            printf 'Results file missing/empty.\n'
        fi
        printf '\n## Unexpected error markers/diagnostics (must be empty for PASS)\n\n'
        if [ -s "$markers_file" ]; then
            printf '```text\n'
            sed -n '1,120p' "$markers_file"
            printf '```\n'
        else
            printf 'None.\n'
        fi
        printf '\n## Policy errors\n\n'
        if [ -s "$errors_file" ]; then
            printf '```text\n'
            sed -n '1,120p' "$errors_file"
            printf '```\n'
        else
            printf 'None.\n'
        fi
    } > "$report"

    info "SQL policy gate: $policy_status ($pass PASS, $fail FAIL [$known_fail known divergences], $unexpected_fail unexpected, $marker_count marker lines)"
    info "SQL policy summary: $report"
    if [ "$policy_status" = "PASS" ]; then
        return 0
    fi
    return 1
}

sql_semantic_report() {
    local report_md="$ARTIFACTS_DIR/reports/sql-semantic-report.md"
    local report_json="$ARTIFACTS_DIR/reports/sql-semantic-report.json"
    local classifier="$REPO_DIR/scripts/regress/analyze_sql_divergences.py"
    local register="$REPO_DIR/scripts/regress/sql_divergence_register.json"
    if [ ! -f "$classifier" ]; then
        printf '%s: error: semantic classifier missing: %s\n' "$SCRIPT_NAME" "$classifier" >&2
        return 1
    fi
    if [ ! -f "$register" ]; then
        printf '%s: error: SQL divergence register missing: %s\n' "$SCRIPT_NAME" "$register" >&2
        return 1
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '  # semantic SQL divergence hunk-level gate (enforced): python3 %s --artifacts-dir %s --repo-dir %s --register %s --expected-total %s --json-out %s --report %s\n' \
            "$classifier" "$ARTIFACTS_DIR" "$REPO_DIR" "$register" "$SQL_BASELINE_TESTS_TOTAL" "$report_json" "$report_md"
        return 0
    fi
    command -v python3 >/dev/null 2>&1 || {
        printf '%s: error: python3 is required for the semantic SQL divergence gate\n' "$SCRIPT_NAME" >&2
        return 1
    }
    info "running semantic SQL divergence hunk-level gate (enforced; register=$register; raw policy summary preserved separately)"
    local rc=0
    set +e
    python3 "$classifier" \
        --artifacts-dir "$ARTIFACTS_DIR" \
        --repo-dir "$REPO_DIR" \
        --register "$register" \
        --expected-total "$SQL_BASELINE_TESTS_TOTAL" \
        --json-out "$report_json" \
        --report "$report_md" >/dev/null
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '%s: error: semantic SQL divergence hunk-level gate failed (exit %s); see %s and %s\n' \
            "$SCRIPT_NAME" "$rc" "$report_md" "$report_json" >&2
        return 1
    fi
    info "semantic SQL divergence hunk-level gate: PASS ($report_md, $report_json)"
    return 0
}

run_sql_phase() {
    local artifact="$FULL_ARTIFACT"
    if [ -z "$artifact" ]; then
        artifact="$PLANNED_FULL_ARTIFACT"
    fi
    local -a args
    args=(
        -v "$REPO_DIR:/repo:ro"
        -v "$artifact:/artifacts:ro"
        -v "$ARTIFACTS_DIR/sql:/out:rw"
        -e "HOST_UID=$HOST_UID"
        -e "HOST_GID=$HOST_GID"
        -e "PG_LIBPQ_PIN=$PG_LIBPQ_PIN"
        -e "SQL_BATCH_SPEC=$(sql_batches_spec)"
    )
    if [ -n "$PLATFORM" ]; then
        args=(--platform "$PLATFORM" "${args[@]}")
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        print_docker_prefix "${CONTAINER_PREFIX}-sql" "${args[@]}"
        printf ' %s bash -c %q\n' "$POSTGRES_IMAGE" "<inline script below>"
        printf '  # batches (W49):\n'
        sql_batches_spec | sed 's/^/    /'
        sql_semantic_report
        printf '  # container script:\n'
        sql_container_script | sed 's/^/    /'
        return 0
    fi
    rm -rf "$ARTIFACTS_DIR/sql"
    mkdir -p "$ARTIFACTS_DIR/sql"
    chmod 0777 "$ARTIFACTS_DIR/sql" 2>/dev/null || true
    rm -f "$ARTIFACTS_DIR/reports/sql-summary.md" "$ARTIFACTS_DIR/reports/sql-results.tsv" \
        "$ARTIFACTS_DIR/reports/sql-policy-errors.txt" "$ARTIFACTS_DIR/reports/sql-unexpected-markers.txt" \
        "$ARTIFACTS_DIR/reports/sql-semantic-report.md" "$ARTIFACTS_DIR/reports/sql-semantic-report.json"
    info "running 112-test SQL regression batches in $POSTGRES_IMAGE against $artifact"
    if ! run_phase "sql" "$PHASE_TIMEOUT" "$ARTIFACTS_DIR/reports/sql-phase.log" \
        "${args[@]}" "$POSTGRES_IMAGE" bash -c "$(sql_container_script)"; then
        # Preserve and summarize whatever raw results exist before failing.
        sql_policy_summary "$ARTIFACTS_DIR/sql" || true
        sql_semantic_report || true
        return 1
    fi
    local policy_rc=0
    if ! sql_policy_summary "$ARTIFACTS_DIR/sql"; then
        policy_rc=1
    fi
    local semantic_rc=0
    if ! sql_semantic_report; then
        semantic_rc=1
    fi
    if [ "$policy_rc" -ne 0 ] || [ "$semantic_rc" -ne 0 ]; then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Phase: isolation overlay
# ---------------------------------------------------------------------------
isolation_policy_summary() {
    local iso_dir="$1"
    local report="$ARTIFACTS_DIR/reports/isolation-summary.md"
    local iso_report
    if [ "$ISOLATION_SCHEDULE" = "full" ]; then
        iso_report="$iso_dir/isolation-full-510.md"
    else
        iso_report="$iso_dir/isolation-${ISOLATION_SCHEDULE}.md"
    fi
    local container_rc="missing"
    if [ -f "$iso_dir/container_exit_code" ]; then
        container_rc=$(tr -d '[:space:]' < "$iso_dir/container_exit_code")
    fi
    local selected="?" runnable="?" passed="?" failed="?" skipped="?" tool_exit="?"
    if [ -f "$iso_report" ]; then
        local row
        row=$(grep -E '^\| *[0-9]+ *\| *[0-9]+ *\| *[0-9]+ *\| *[0-9]+ *\| *[0-9]+ *\| *[0-9-]+ *\|' "$iso_report" | head -n 1 || true)
        if [ -n "$row" ]; then
            selected=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $2); print $2}')
            runnable=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $3); print $3}')
            passed=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $4); print $4}')
            failed=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $5); print $5}')
            skipped=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $6); print $6}')
            tool_exit=$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $7); print $7}')
        fi
    fi

    local policy_status="PASS"
    local policy_reason="all executed isolation tests passed"
    if [ ! -f "$iso_report" ]; then
        policy_status="FAIL"
        policy_reason="isolation report missing: $iso_report"
    elif [ "$container_rc" != "0" ]; then
        policy_status="FAIL"
        policy_reason="isolation container exited $container_rc"
    elif [ "$ISOLATION_SCHEDULE" = "full" ]; then
        if [ "$selected" != "510" ] || [ "$runnable" != "510" ] || [ "$passed" != "510" ] || [ "$failed" != "0" ] || [ "$skipped" != "0" ] || [ "$tool_exit" != "0" ]; then
            policy_status="FAIL"
            policy_reason="full 510 schedule did not report 510 selected/runnable/passed, 0 failed, 0 skipped, tool exit 0"
        fi
    elif [ "$failed" != "0" ] || [ "$tool_exit" != "0" ]; then
        policy_status="FAIL"
        policy_reason="isolation failures reported"
    fi

    {
        printf '# Isolation overlay policy summary (Linux full+test-modules)\n\n'
        printf -- '- Generated: %s UTC\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf -- '- Policy gate: **%s** — %s\n' "$policy_status" "$policy_reason"
        printf -- '- Schedule: `%s`; report: `%s`\n' "$ISOLATION_SCHEDULE" "$iso_report"
        printf -- '- Artifact: `%s` (PGRUST_TEST_MODULES=1 + main_main/full)\n' "${TESTMOD_ARTIFACT:-$PLANNED_TESTMOD_ARTIFACT}"
        printf -- '- Container exit: %s; selected: %s; runnable: %s; passed: %s; failed: %s; skipped: %s; tool exit: %s\n' \
            "$container_rc" "$selected" "$runnable" "$passed" "$failed" "$skipped" "$tool_exit"
        printf -- '- Raw logs:\n'
        printf -- '  - `%s/isolation-%s-pg_isolation_regress.log`\n' "$iso_dir" "$ISOLATION_SCHEDULE"
        printf -- '  - `%s/isolation-%s-server.log`\n' "$iso_dir" "$ISOLATION_SCHEDULE"
        printf -- '  - `%s/isolation-%s-regression.diffs`\n' "$iso_dir" "$ISOLATION_SCHEDULE"
        printf -- '- Note: the full 510 schedule does not include the 16 runnable pgrc-* pgrc specs; those are explicit --tests selections (see docs/production/isolation-linux-results.md).\n'
    } > "$report"

    info "isolation policy gate: $policy_status (selected=$selected passed=$passed failed=$failed skipped=$skipped container_rc=$container_rc)"
    info "isolation policy summary: $report"
    if [ "$policy_status" = "PASS" ]; then
        return 0
    fi
    return 1
}

run_isolation_phase() {
    local artifact="$TESTMOD_ARTIFACT"
    if [ -z "$artifact" ]; then
        artifact="$PLANNED_TESTMOD_ARTIFACT"
    fi
    local -a args
    args=(
        -v "$REPO_DIR:/repo:ro"
        -v "$artifact:/artifact:ro"
        -v "$ARTIFACTS_DIR/isolation:/out:rw"
        -e "HOST_UID=$HOST_UID"
        -e "HOST_GID=$HOST_GID"
        -e "PG_LIBPQ_PIN=$PG_LIBPQ_PIN"
        -e "ISOLATION_SCHEDULE=$ISOLATION_SCHEDULE"
        -e "ISOLATION_TIMEOUT=$ISOLATION_TIMEOUT"
    )
    if [ -n "$PLATFORM" ]; then
        args=(--platform "$PLATFORM" "${args[@]}")
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        if [ "$ISOLATION_SCHEDULE" = "full" ]; then
            printf '  # isolation report: %s/isolation/isolation-full-510.md\n' "$ARTIFACTS_DIR"
        else
            printf '  # isolation report: %s/isolation/isolation-%s.md\n' "$ARTIFACTS_DIR" "$ISOLATION_SCHEDULE"
        fi
        print_docker_prefix "${CONTAINER_PREFIX}-isolation" "${args[@]}"
        printf ' %s bash -c %q\n' "$POSTGRES_IMAGE" "<inline script below>"
        printf '  # container script:\n'
        isolation_container_script | sed 's/^/    /'
        return 0
    fi
    rm -rf "$ARTIFACTS_DIR/isolation"
    mkdir -p "$ARTIFACTS_DIR/isolation"
    chmod 0777 "$ARTIFACTS_DIR/isolation" 2>/dev/null || true
    rm -f "$ARTIFACTS_DIR/reports/isolation-summary.md"
    info "running isolation schedule '$ISOLATION_SCHEDULE' in $POSTGRES_IMAGE against $artifact"
    if ! run_phase "isolation" "$PHASE_TIMEOUT" "$ARTIFACTS_DIR/reports/isolation-phase.log" \
        "${args[@]}" "$POSTGRES_IMAGE" bash -c "$(isolation_container_script)"; then
        isolation_policy_summary "$ARTIFACTS_DIR/isolation" || true
        return 1
    fi
    if ! isolation_policy_summary "$ARTIFACTS_DIR/isolation"; then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Save artifacts outside the repo
# ---------------------------------------------------------------------------
save_artifacts() {
    local dest="$SAVE_ARTIFACTS_DIR"
    [ -n "$dest" ] || return 0
    mkdir -p "$dest"
    local copied=0
    if [ -n "$FULL_ARTIFACT" ]; then
        rm -rf "$dest/full-fast-profile"
        mkdir -p "$dest/full-fast-profile"
        cp -R "$FULL_ARTIFACT/." "$dest/full-fast-profile/"
        copied=1
    fi
    if [ -n "$TESTMOD_ARTIFACT" ]; then
        rm -rf "$dest/test-modules-fast-profile"
        mkdir -p "$dest/test-modules-fast-profile"
        cp -R "$TESTMOD_ARTIFACT/." "$dest/test-modules-fast-profile/"
        copied=1
    fi
    if [ -d "$ARTIFACTS_DIR/reports" ]; then
        rm -rf "$dest/reports"
        mkdir -p "$dest/reports"
        cp -R "$ARTIFACTS_DIR/reports/." "$dest/reports/"
        copied=1
    fi
    if [ -d "$ARTIFACTS_DIR/sql" ]; then
        rm -rf "$dest/sql"
        mkdir -p "$dest/sql"
        cp -R "$ARTIFACTS_DIR/sql/." "$dest/sql/"
        copied=1
    fi
    if [ -d "$ARTIFACTS_DIR/isolation" ]; then
        rm -rf "$dest/isolation"
        mkdir -p "$dest/isolation"
        cp -R "$ARTIFACTS_DIR/isolation/." "$dest/isolation/"
        copied=1
    fi
    if [ "$copied" -eq 0 ]; then
        printf '%s: error: --save-artifacts requested but no artifacts or reports were produced\n' "$SCRIPT_NAME" >&2
        return 1
    fi
    info "saved artifacts to $dest"
    return 0
}

# ---------------------------------------------------------------------------
# Main flow
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    info "dry-run: no Docker containers will be started and no files will be built"
    info "repo=$REPO_DIR artifacts=$ARTIFACTS_DIR schedule=$ISOLATION_SCHEDULE"
    if [ "$DO_BUILD" -eq 1 ]; then
        if ! run_build_phase; then exit 1; fi
    fi
    if [ "$DO_SMOKE" -eq 1 ]; then
        if ! run_smoke_phase; then exit 1; fi
    fi
    if [ "$DO_SQL" -eq 1 ]; then
        if ! run_sql_phase; then exit 1; fi
    fi
    if [ "$DO_ISOLATION" -eq 1 ]; then
        if ! run_isolation_phase; then exit 1; fi
    fi
    exit 0
fi

if [ "$DO_BUILD" -eq 1 ]; then
    if ! run_build_phase; then
        OVERALL_RC=1
    fi
fi

if [ "$DO_SMOKE" -eq 1 ]; then
    if [ -z "$FULL_ARTIFACT" ]; then
        printf '%s: error: skipping smoke: full artifact unavailable\n' "$SCRIPT_NAME" >&2
        OVERALL_RC=1
    elif ! run_smoke_phase; then
        OVERALL_RC=1
    fi
fi

if [ "$DO_SQL" -eq 1 ]; then
    if [ -z "$FULL_ARTIFACT" ]; then
        printf '%s: error: skipping sql regression: full artifact unavailable\n' "$SCRIPT_NAME" >&2
        OVERALL_RC=1
    elif ! run_sql_phase; then
        OVERALL_RC=1
    fi
fi

if [ "$DO_ISOLATION" -eq 1 ]; then
    if [ -z "$TESTMOD_ARTIFACT" ]; then
        printf '%s: error: skipping isolation: test-module artifact unavailable\n' "$SCRIPT_NAME" >&2
        OVERALL_RC=1
    elif ! run_isolation_phase; then
        OVERALL_RC=1
    fi
fi

if [ -n "$SAVE_ARTIFACTS_DIR" ]; then
    if ! save_artifacts; then
        OVERALL_RC=1
    fi
fi

if [ "$OVERALL_RC" -eq 0 ]; then
    info "all requested phases passed; artifacts/reports under $ARTIFACTS_DIR"
else
    printf '%s: one or more phases failed; artifacts/reports under %s\n' "$SCRIPT_NAME" "$ARTIFACTS_DIR" >&2
fi
exit "$OVERALL_RC"
