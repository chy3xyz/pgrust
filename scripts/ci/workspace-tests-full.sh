#!/usr/bin/env bash
# workspace-tests-full.sh — deterministic, shardable full-workspace Rust lane.
#
# Covers the broad workspace lane described in AGENTS.md:
#   cargo check --workspace --exclude fuzzgen --all-targets --locked
# and the corresponding test lane (`--kind test`), with deterministic package
# enumeration from `cargo metadata --no-deps --offline` (or an explicit
# offline metadata fixture), round-robin sharding, and a per-invocation
# timeout.
#
# The script never installs packages. It runs one cargo invocation for the
# selected shard. Shards are disjoint and cover every workspace package except
# `fuzzgen` (excluded for the broad compile/test gate).
#
# Bash 3.2+ compatible (macOS stock /bin/bash and Linux bash).
#
# Exit codes:
#   0  plan/dry-run/check OK, or selected shard passed
#   1  metadata/configuration/runtime failure, or cargo failed
#   2  usage error
#   78 GAP: required tool (cargo/python3) is missing
#   124 the cargo invocation exceeded --timeout

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/../.." && pwd -P)

EX_GAP=78

PLAN=0
CHECK=0
KIND="check"
SHARD_INDEX=1
SHARD_TOTAL=1
TIMEOUT=7200
OFFLINE=0
METADATA_FILE="${PGRUST_WORKSPACE_METADATA_FILE:-}"
TIMEOUT_MARKER="${TMPDIR:-/tmp}/pgrust-workspace-tests-full-timeout.$$"

usage() {
    cat <<'EOF'
Usage: workspace-tests-full.sh [options]

Run or plan a deterministic shard of the full Rust workspace gate. The lane
enumerates workspace packages from `cargo metadata --no-deps --offline`,
sorts them, drops `fuzzgen`, and assigns packages round-robin to shards so
every package belongs to exactly one shard.

Options:
  --plan                  Print the resolved shard packages and planned cargo
                          command; do not compile or run tests.
  --dry-run               Alias for --plan.
  --check                 Offline validation only: verify metadata enumeration,
                          exclusions, shard bounds and driver files; run no
                          cargo build/test.
  --kind check|test       `check` (default): cargo check ... --all-targets
                          --locked (the AGENTS.md broad compile gate).
                          `test`: cargo test ... --locked.
  --shard N/M             Select shard N of M (1 <= N <= M, default 1/1;
                          M must be a positive integer).
  --timeout SECONDS       Per-invocation timeout in seconds (default 7200;
                          0 disables the timeout). Exit 124 on expiry.
  --offline               Pass --offline to cargo for the build/test command
                          (metadata is always enumerated offline).
  --metadata-file FILE    Use a saved `cargo metadata --no-deps --format-version 1`
                          JSON file instead of invoking cargo (offline tests).
  --jobs N                Optional cargo -j N parallelism limit.
  -h, --help              Show this help and exit 0.

Environment:
  PGRUST_WORKSPACE_METADATA_FILE  Same as --metadata-file.
  PGRUST_WORKSPACE_FULL_KIND, PGRUST_WORKSPACE_FULL_SHARD,
  PGRUST_WORKSPACE_FULL_TIMEOUT are read by `verify-all.sh --lane
  workspace-tests-full` when set.

Examples:
  scripts/ci/workspace-tests-full.sh --check
  scripts/ci/workspace-tests-full.sh --plan --kind check --shard 3/16
  scripts/ci/workspace-tests-full.sh --kind check --shard 3/16 --timeout 7200

Exit codes: 0 pass/plan/check, 1 failure, 2 usage error, 78 missing cargo or
python3, 124 timeout. Never reports a skip or missing tool as a pass.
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

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --plan)
            PLAN=1
            shift
            ;;
        --dry-run)
            PLAN=1
            shift
            ;;
        --check)
            CHECK=1
            shift
            ;;
        --kind)
            [ "$#" -ge 2 ] || usage_error "--kind requires a value"
            KIND="$2"
            shift 2
            ;;
        --shard)
            [ "$#" -ge 2 ] || usage_error "--shard requires N/M"
            shard_raw="$2"
            case "$shard_raw" in
                */*) ;;
                *) usage_error "--shard must be N/M (got '$shard_raw')" ;;
            esac
            SHARD_INDEX="${shard_raw%%/*}"
            SHARD_TOTAL="${shard_raw#*/}"
            if ! is_uint "$SHARD_INDEX" || ! is_uint "$SHARD_TOTAL"; then
                usage_error "--shard must be positive integers N/M (got '$shard_raw')"
            fi
            if [ "$SHARD_TOTAL" -lt 1 ] || [ "$SHARD_INDEX" -lt 1 ] || [ "$SHARD_INDEX" -gt "$SHARD_TOTAL" ]; then
                usage_error "--shard requires 1 <= N <= M and M >= 1 (got '$shard_raw')"
            fi
            shift 2
            ;;
        --timeout)
            [ "$#" -ge 2 ] || usage_error "--timeout requires a value"
            is_uint "$2" || usage_error "--timeout requires a non-negative integer"
            TIMEOUT="$2"
            shift 2
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        --metadata-file)
            [ "$#" -ge 2 ] || usage_error "--metadata-file requires a value"
            [ -n "$2" ] || usage_error "--metadata-file must not be empty"
            METADATA_FILE="$2"
            shift 2
            ;;
        --jobs)
            [ "$#" -ge 2 ] || usage_error "--jobs requires a value"
            is_uint "$2" && [ "$2" -gt 0 ] || usage_error "--jobs requires a positive integer"
            JOBS="$2"
            shift 2
            ;;
        *)
            usage_error "unknown or unexpected argument '$1'"
            ;;
    esac
done

case "$KIND" in
    check|test) ;;
    *) usage_error "--kind must be check or test (got '$KIND')" ;;
esac

JOBS="${JOBS:-}"

command -v python3 >/dev/null 2>&1 || gap "python3 is required to parse cargo metadata; lane cannot run"

TMP_META=""
cleanup() {
    if [ -n "$TMP_META" ] && [ -f "$TMP_META" ]; then
        rm -f "$TMP_META"
    fi
    rm -f "$TIMEOUT_MARKER" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$METADATA_FILE" ]; then
    [ -f "$METADATA_FILE" ] || { echo "FAIL: metadata file not found: $METADATA_FILE" >&2; exit 1; }
    META_PATH="$METADATA_FILE"
else
    command -v cargo >/dev/null 2>&1 || gap "cargo is required to enumerate workspace packages; lane cannot run"
    TMP_META=$(mktemp "${TMPDIR:-/tmp}/pgrust-workspace-metadata.XXXXXX.json")
    if ! (cd "$ROOT" && cargo metadata --no-deps --offline --format-version 1 >"$TMP_META"); then
        echo "FAIL: cargo metadata --no-deps --offline failed" >&2
        exit 1
    fi
    META_PATH="$TMP_META"
fi

PACKAGE_LIST=$(python3 - "$META_PATH" "$SHARD_INDEX" "$SHARD_TOTAL" <<'PY'
import json
import sys

path, shard_index, shard_total = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)
if not isinstance(data, dict) or not isinstance(data.get("packages"), list):
    raise SystemExit("metadata JSON does not contain a packages array")
workspace_members = set(data.get("workspace_members") or [])
names = set()
for pkg in data["packages"]:
    if not isinstance(pkg, dict) or "name" not in pkg:
        raise SystemExit("metadata package entry is missing a name")
    if workspace_members and pkg.get("id") not in workspace_members:
        continue
    names.add(str(pkg["name"]))
if not names:
    raise SystemExit("metadata contains no workspace packages")
all_sorted = sorted(names)
if "fuzzgen" in all_sorted:
    all_sorted = [n for n in all_sorted if n != "fuzzgen"]
else:
    # Keep the exclusion explicit and fail closed if the expected package is
    # absent: the metadata fixture/workspace contract changed.
    raise SystemExit("expected workspace package 'fuzzgen' to be present and excluded")
if not all_sorted:
    raise SystemExit("no packages remain after excluding fuzzgen")
selected = [name for idx, name in enumerate(all_sorted) if idx % shard_total == (shard_index - 1)]
if not selected:
    raise SystemExit("shard %d/%d selects no packages (workspace has %d packages)" % (shard_index, shard_total, len(all_sorted)))
sys.stderr.write("workspace-tests-full: enumerated %d workspace packages (%d after excluding fuzzgen), shard %d/%d -> %d packages\n" % (
    len(names), len(all_sorted), shard_index, shard_total, len(selected)))
for name in selected:
    print(name)
PY
) || { echo "FAIL: workspace package enumeration failed" >&2; exit 1; }

PACKAGES=()
while IFS= read -r line; do
    [ -n "$line" ] && PACKAGES+=("$line")
done <<< "$PACKAGE_LIST"
[ "${#PACKAGES[@]}" -gt 0 ] || { echo "FAIL: selected shard has no packages" >&2; exit 1; }

build_cargo_args() {
    CARGO_ARGS=("$KIND")
    local pkg
    for pkg in "${PACKAGES[@]}"; do
        CARGO_ARGS+=(-p "$pkg")
    done
    if [ "$KIND" = "check" ]; then
        CARGO_ARGS+=(--all-targets)
    fi
    CARGO_ARGS+=(--locked)
    if [ "$OFFLINE" -eq 1 ]; then
        CARGO_ARGS+=(--offline)
    fi
    if [ -n "${JOBS:-}" ]; then
        CARGO_ARGS+=(-j "$JOBS")
    fi
}
build_cargo_args

print_plan() {
    echo "workspace-tests-full: plan (offline plan; no cargo build/test run)"
    echo "  root: $ROOT"
    echo "  kind: $KIND"
    echo "  shard: $SHARD_INDEX/$SHARD_TOTAL (${#PACKAGES[@]} packages, fuzzgen excluded)"
    echo "  timeout: ${TIMEOUT}s"
    printf '  command: cargo'
    printf ' %q' "${CARGO_ARGS[@]}"
    printf '\n'
    printf '  packages:'
    printf ' %s' "${PACKAGES[@]}"
    printf '\n'
}

if [ "$PLAN" -eq 1 ]; then
    print_plan
    exit 0
fi

if [ "$CHECK" -eq 1 ]; then
    [ -f "$ROOT/Cargo.toml" ] || { echo "FAIL: Cargo.toml missing at $ROOT" >&2; exit 1; }
    [ -f "$ROOT/rust-toolchain.toml" ] || { echo "FAIL: rust-toolchain.toml missing at $ROOT" >&2; exit 1; }
    python3 - "$META_PATH" <<'PY' >/dev/null
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as h:
    data = json.load(h)
assert data.get("packages"), "no packages"
PY
    echo "workspace-tests-full: check OK (kind=$KIND shard=$SHARD_INDEX/$SHARD_TOTAL packages=${#PACKAGES[@]} fuzzgen=excluded metadata=$([ -n "$METADATA_FILE" ] && echo fixture || echo offline-cargo-metadata))"
    exit 0
fi

command -v cargo >/dev/null 2>&1 || gap "cargo is required to run the workspace lane"

run_with_timeout() {
    local secs="$1"
    shift
    if [ "$secs" -le 0 ]; then
        "$@"
        return $?
    fi
    if command -v timeout >/dev/null 2>&1; then
        local rc=0
        set +e
        timeout "$secs" "$@"
        rc=$?
        set -e
        if [ "$rc" -eq 124 ]; then
            echo "workspace-tests-full: timed out after ${secs}s" >&2
        fi
        return "$rc"
    fi
    if command -v gtimeout >/dev/null 2>&1; then
        local rc=0
        set +e
        gtimeout "$secs" "$@"
        rc=$?
        set -e
        if [ "$rc" -eq 124 ]; then
            echo "workspace-tests-full: timed out after ${secs}s" >&2
        fi
        return "$rc"
    fi
    # Bash 3.2 / macOS fallback: watchdog kills the direct child and reports 124.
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
        echo "workspace-tests-full: timed out after ${secs}s" >&2
        return 124
    fi
    return "$rc"
}

echo "== workspace-tests-full: kind=$KIND shard=$SHARD_INDEX/$SHARD_TOTAL (${#PACKAGES[@]} packages; fuzzgen excluded) =="
printf '+ cargo'
printf ' %q' "${CARGO_ARGS[@]}"
printf '\n'
(
    cd "$ROOT"
    run_with_timeout "$TIMEOUT" cargo "${CARGO_ARGS[@]}"
)
echo "workspace-tests-full: shard $SHARD_INDEX/$SHARD_TOTAL ($KIND) passed"
