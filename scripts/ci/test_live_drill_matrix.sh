#!/usr/bin/env bash
# test_live_drill_matrix.sh — offline plan/argv/refusal tests for
# scripts/ci/live-drill-matrix.sh.
#
# Uses a fake Docker executable that records invocations; plan/dry-run/check and
# fail-closed gaps must never invoke it. Runs no Docker/cargo/live drill.
# Bash 3.2 compatible.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/ci/live-drill-matrix.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-live-drill-matrix-test.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

PASSED=0
FAILED=0
LAST_OUT=""

pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

check_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*) pass ;;
        *) fail "$label: expected output to contain '$needle'"; printf '%s\n' "$haystack" | sed -n '1,100p' >&2 ;;
    esac
}

check_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*) fail "$label: expected output NOT to contain '$needle'" ;;
        *) pass ;;
    esac
}

expect_rc() {
    local expected="$1" label="$2"
    shift 2
    local rc=0
    set +e
    LAST_OUT="$("$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq "$expected" ]; then
        pass
    else
        fail "$label: expected exit $expected, got $rc"
        printf '%s\n' "$LAST_OUT" | sed -n '1,100p' >&2
    fi
}

FAKE_DOCKER="$TMP_DIR/fake-docker"
cat > "$FAKE_DOCKER" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
exit 1
EOS
chmod +x "$FAKE_DOCKER"
FAKE_DOCKER_LOG="$TMP_DIR/fake-docker.log"
export FAKE_DOCKER_LOG
export DOCKER="$FAKE_DOCKER"
: > "$FAKE_DOCKER_LOG"

expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "linux/amd64" "help documents amd64"
check_contains "$LAST_OUT" "linux/arm64" "help documents arm64"
check_contains "$LAST_OUT" "observability" "help documents modes"

expect_rc 0 "check" bash "$SCRIPT" --check
check_contains "$LAST_OUT" "check OK" "check summary"
check_contains "$LAST_OUT" "linux/amd64/build: SUPPORTED" "check supported modes"
check_contains "$LAST_OUT" "GAP" "check exposes gaps"
check_contains "$LAST_OUT" "not a live drill pass" "check no fake live pass"

expect_rc 0 "plan default all" bash "$SCRIPT" --plan
PLAN="$LAST_OUT"
for token in \
    "MATRIX platform=linux/amd64 mode=build status=SUPPORTED" \
    "MATRIX platform=linux/arm64 mode=build status=SUPPORTED" \
    "MATRIX platform=linux/amd64 mode=sql status=SUPPORTED" \
    "MATRIX platform=linux/arm64 mode=isolation status=SUPPORTED" \
    "mode=benchmark status=SUPPORTED_REQUIRES_ARTIFACT" \
    "mode=observability status=SUPPORTED_REQUIRES_ARTIFACT" \
    "mode=upgrade status=GAP" \
    "mode=backup status=GAP" \
    "mode=soak status=GAP" \
    "plan complete"; do
    check_contains "$PLAN" "$token" "plan contains $token"
done

expect_rc 0 "plan single platform" bash "$SCRIPT" --plan --platform linux/arm64 --modes build,upgrade
check_contains "$LAST_OUT" "platform=linux/arm64 mode=build" "single platform plan has arm64"
check_contains "$LAST_OUT" "platform=linux/arm64 mode=upgrade status=GAP" "single platform plan has upgrade gap"
check_not_contains "$LAST_OUT" "platform=linux/amd64" "single platform plan excludes amd64"

expect_rc 2 "invalid platform" bash "$SCRIPT" --plan --platform windows/amd64
expect_rc 2 "invalid mode" bash "$SCRIPT" --plan --modes build,nosuch
expect_rc 2 "empty mode" bash "$SCRIPT" --plan --modes ""
expect_rc 2 "invalid timeout" bash "$SCRIPT" --plan --timeout 0
expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option

# Dry-run delegates offline plans only; fake docker remains untouched.
expect_rc 0 "dry-run full-regress modes arm64" \
    bash "$SCRIPT" --dry-run --platform linux/arm64 --modes build,smoke,sql,isolation \
    --artifacts-dir "$TMP_DIR/artifacts"
check_contains "$LAST_OUT" "--platform linux/arm64" "dry-run passes platform to full-regress"
check_contains "$LAST_OUT" "dry-run complete (no Docker run, no live claim)" "dry-run summary"
check_contains "$LAST_OUT" "isolation-full-510.md" "dry-run includes isolation plan"
if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "dry-run full-regress invoked fake docker: $(head -5 "$FAKE_DOCKER_LOG")"
else
    pass
fi

expect_rc 0 "dry-run gap modes plan-only" \
    bash "$SCRIPT" --dry-run --platform linux/amd64 --modes upgrade,backup,soak
DRY_GAPS="$LAST_OUT"
check_contains "$DRY_GAPS" "mode=upgrade GAP" "dry-run upgrade gap"
check_contains "$DRY_GAPS" "mode=backup GAP" "dry-run backup gap"
check_contains "$DRY_GAPS" "soak_long.sh plan (dry-run" "dry-run soak delegated"
check_not_contains "$DRY_GAPS" "requested live modes passed" "dry-run gaps not a live pass"

expect_rc 0 "dry-run benchmark" \
    bash "$SCRIPT" --dry-run --platform linux/arm64 --modes benchmark
check_contains "$LAST_OUT" "DOCKER_DEFAULT_PLATFORM=linux/arm64" "benchmark platform env"
check_contains "$LAST_OUT" "bench_gate.sh" "benchmark delegate plan"

expect_rc 0 "dry-run observability" \
    bash "$SCRIPT" --dry-run --platform linux/amd64 --modes observability \
    --artifacts-dir "$TMP_DIR/artifacts"
check_contains "$LAST_OUT" "observability-drill" "observability delegate plan"
check_contains "$LAST_OUT" "dry-run plan (no containers started, no files written)" "observability dry-run marker"

if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "plan/dry-run/check invoked fake docker: $(head -5 "$FAKE_DOCKER_LOG")"
else
    pass
fi

# Live execution of documented gaps fails closed (78) before Docker.
expect_rc 78 "live upgrade gap" bash "$SCRIPT" --platform linux/arm64 --modes upgrade
check_contains "$LAST_OUT" "GAP: mode=upgrade" "upgrade live gap message"
expect_rc 78 "live backup gap" bash "$SCRIPT" --platform linux/amd64 --modes backup
check_contains "$LAST_OUT" "GAP: mode=backup" "backup live gap message"
expect_rc 78 "live soak gap" bash "$SCRIPT" --platform linux/arm64 --modes soak
check_contains "$LAST_OUT" "GAP: mode=soak" "soak live gap message"

expect_rc 78 "live benchmark missing artifact" \
    bash "$SCRIPT" --platform linux/amd64 --modes benchmark
check_contains "$LAST_OUT" "requires --artifacts-dir" "benchmark missing artifact refusal"
expect_rc 78 "live benchmark nonexistent artifact" \
    bash "$SCRIPT" --platform linux/amd64 --modes benchmark --artifacts-dir "$TMP_DIR/missing-art"
check_contains "$LAST_OUT" "artifact directory not found" "benchmark nonexistent artifact refusal"
expect_rc 78 "live observability missing artifact" \
    bash "$SCRIPT" --platform linux/arm64 --modes observability
check_contains "$LAST_OUT" "requires --artifacts-dir" "observability missing artifact refusal"

if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "fail-closed refusals invoked fake docker: $(head -5 "$FAKE_DOCKER_LOG")"
else
    pass
fi

printf 'test_live_drill_matrix.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
