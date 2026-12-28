#!/usr/bin/env bash
# test_live_crash_fuzz_wiring.sh — offline wiring/gap tests for crash-simulator
# and fuzzgen live modes. Runs no cargo, no server, and asserts explicit
# fail-closed GAP behavior instead of fake live passes. Bash 3.2 compatible.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCAFFOLD="$ROOT_DIR/scripts/ci/live-crash-fuzz-modes.sh"
VERIFY_ALL="$ROOT_DIR/scripts/ci/verify-all.sh"
NIGHTLY="$ROOT_DIR/.github/workflows/nightly.yml"
GAPS_DOC="$ROOT_DIR/docs/production/verification-gaps.md"
MATRIX_DOC="$ROOT_DIR/docs/ci-matrix.md"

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
        *) fail "$label: expected output to contain '$needle'"; printf '%s\n' "$haystack" | sed -n '1,80p' >&2 ;;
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
        printf '%s\n' "$LAST_OUT" | sed -n '1,80p' >&2
    fi
}

expect_rc 0 "scaffold help" bash "$SCAFFOLD" --help
check_contains "$LAST_OUT" "--live MODE" "help documents live gap"

expect_rc 0 "scaffold check" bash "$SCAFFOLD" --check
check_contains "$LAST_OUT" "check OK" "check summary"
check_contains "$LAST_OUT" "not a live run" "check no fake live pass"

expect_rc 0 "scaffold plan" bash "$SCAFFOLD" --plan
PLAN="$LAST_OUT"
check_contains "$PLAN" "verify-all.sh --lane crash-simulator" "plan offline crash lane"
check_contains "$PLAN" "verify-all.sh --lane fuzzgen" "plan offline fuzz lane"
check_contains "$PLAN" "live GAP: crash-simulator" "plan crash live gap"
check_contains "$PLAN" "live GAP: fuzzgen" "plan fuzz live gap"
check_contains "$PLAN" "sitediff-cell.sh" "plan absent cell script"
check_not_contains "$PLAN" "live run passed" "plan no fake live pass"

expect_rc 0 "scaffold dry-run alias" bash "$SCAFFOLD" --dry-run
check_contains "$LAST_OUT" "offline lane" "dry-run alias output"

expect_rc 0 "scaffold list" bash "$SCAFFOLD" --list
for token in "crash-simulator" "fuzzgen" "GAP, exit 78" "sitediff-cell.sh"; do
    check_contains "$LAST_OUT" "$token" "list token $token"
done

expect_rc 78 "live crash gap exit 78" bash "$SCAFFOLD" --live crash-simulator
check_contains "$LAST_OUT" "GAP" "live crash GAP prefix"
check_contains "$LAST_OUT" "requires a live pgrust DUT" "live crash gap reason"
expect_rc 78 "live fuzz gap exit 78" bash "$SCAFFOLD" --live fuzzgen
check_contains "$LAST_OUT" "GAP" "live fuzz GAP prefix"
check_contains "$LAST_OUT" "sitediff-cell.sh (absent)" "live fuzz gap reason"
expect_rc 2 "invalid live mode" bash "$SCAFFOLD" --live nope
expect_rc 2 "unknown option" bash "$SCAFFOLD" --nope
expect_rc 2 "no args usage" bash "$SCAFFOLD"

# Offline verify-all lanes and documentation of gaps.
expect_rc 0 "verify-all list" bash "$VERIFY_ALL" --list
VLIST="$LAST_OUT"
check_contains "$VLIST" "crash-simulator" "verify-all lists crash-simulator"
check_contains "$VLIST" "fuzzgen" "verify-all lists fuzzgen"
check_contains "$VLIST" "profile CLI" "verify-all documents crash offline profile CLI"
check_contains "$VLIST" "sitediff smoke --dry-run" "verify-all documents sitediff dry-run"
check_contains "$VLIST" "live-server crash-simulator / fuzzgen modes" "verify-all documents live gap"

VERIFY_SRC="$(cat "$VERIFY_ALL")"
check_contains "$VERIFY_SRC" "lane_crash_simulator()" "verify-all crash lane function"
check_contains "$VERIFY_SRC" "lane_fuzzgen()" "verify-all fuzz lane function"
check_contains "$VERIFY_SRC" "cargo test --locked" "crash lane cargo test"
check_contains "$VERIFY_SRC" "validate-profile profiles/default.json" "crash lane profile validation"
check_contains "$VERIFY_SRC" "cargo test -p fuzzgen --locked" "fuzz lane cargo test"
check_contains "$VERIFY_SRC" "smoke --dry-run" "fuzz lane sitediff dry-run"

NIGHTLY_SRC="$(cat "$NIGHTLY")"
check_contains "$NIGHTLY_SRC" "crash-simulator:" "nightly crash-simulator job"
check_contains "$NIGHTLY_SRC" "fuzzgen:" "nightly fuzzgen job"
check_contains "$NIGHTLY_SRC" "verify-all.sh --lane crash-simulator" "nightly invokes crash lane"
check_contains "$NIGHTLY_SRC" "verify-all.sh --lane fuzzgen" "nightly invokes fuzz lane"
check_contains "$NIGHTLY_SRC" "crash-fuzz-live-gap:" "nightly explicit GAP job"
check_contains "$NIGHTLY_SRC" "--live crash-simulator" "nightly asserts crash live GAP"
check_contains "$NIGHTLY_SRC" "--live fuzzgen" "nightly asserts fuzz live GAP"

GAPS_SRC="$(cat "$GAPS_DOC")"
for token in \
    "crash-simulator/fuzzgen live" \
    "live-server crash-simulator" \
    "sitediff-cell.sh" \
    "W204"; do
    check_contains "$GAPS_SRC" "$token" "verification-gaps documents $token"
done

if [ -f "$MATRIX_DOC" ]; then
    pass
    MATRIX_SRC="$(cat "$MATRIX_DOC")"
    check_contains "$MATRIX_SRC" "crash-simulator" "ci-matrix doc mentions crash-simulator"
    check_contains "$MATRIX_SRC" "fuzzgen" "ci-matrix doc mentions fuzzgen"
    check_contains "$MATRIX_SRC" "GAP" "ci-matrix doc mentions GAP"
else
    fail "docs/ci-matrix.md is missing"
fi

if [ -e "$ROOT_DIR/scripts/sitediff-cell.sh" ]; then
    fail "scripts/sitediff-cell.sh unexpectedly exists; live fuzzgen scaffold must be revisited"
else
    pass
fi

printf 'test_live_crash_fuzz_wiring.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
