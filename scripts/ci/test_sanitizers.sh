#!/usr/bin/env bash
# test_sanitizers.sh — offline tests for scripts/ci/sanitizers.sh.
#
# Uses stub cargo/docker executables and --plan/--check only; never runs a
# sanitizer, Miri, cargo test, or Docker container. Bash 3.2 compatible.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/ci/sanitizers.sh"
PINNED_IMAGE="rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-sanitizers-test.XXXXXX")"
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

expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "--lanes LIST" "help documents --lanes"
check_contains "$LAST_OUT" "--plan" "help documents --plan"

expect_rc 0 "list" bash "$SCRIPT" --list
for token in asan tsan pagepool-tsan miri ubsan GAP; do
    check_contains "$LAST_OUT" "$token" "list contains $token"
done

expect_rc 0 "plan all lanes" env DOCKER=/no-such-docker bash "$SCRIPT" --plan
PLAN="$LAST_OUT"
for token in "--lanes asan" "--lanes tsan" "scripts/pagepool-tsan.sh" "miri test" \
    "-Zsanitizer=address" "-Zsanitizer=thread" "pagepool_tsan" "no Docker or cargo test run" \
    "SKIP" "Docker binary/daemon unavailable"; do
    check_contains "$PLAN" "$token" "plan all contains $token"
done
check_not_contains "$PLAN" "ubsan lane is an explicit GAP" "default all excludes ubsan"

expect_rc 0 "plan includes ubsan explicit gap" bash "$SCRIPT" --plan --lanes ubsan
check_contains "$LAST_OUT" "GAP (exit 78)" "ubsan plan gap"
check_contains "$LAST_OUT" "undefined" "ubsan plan reason"
check_contains "$LAST_OUT" "SKIP" "ubsan plan explicit skip"
check_not_contains "$LAST_OUT" "ubsan: READY" "ubsan not advertised ready"
check_not_contains "$LAST_OUT" "passed" "ubsan plan does not claim pass"

expect_rc 0 "dry-run alias" bash "$SCRIPT" --dry-run --lanes asan
check_contains "$LAST_OUT" "plan complete" "dry-run prints plan complete"

expect_rc 0 "check default" env DOCKER=/no-such-docker bash "$SCRIPT" --check
check_contains "$LAST_OUT" "check OK" "check summary"
check_contains "$LAST_OUT" "NOT a test pass" "check no fake pass"
check_contains "$LAST_OUT" "SKIP" "check explicit skip at missing docker"

expect_rc 0 "check ubsan" bash "$SCRIPT" --check --lanes ubsan
check_contains "$LAST_OUT" "GAP/SKIP" "check ubsan gap"
check_contains "$LAST_OUT" "undefined" "check ubsan reason"

# Fake docker + fake miri-capable cargo make --check report READY (not a run).
FAKE_BIN="$TMP_DIR/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/docker" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = "info" ]; then exit 0; fi
exit 1
EOS
cat > "$FAKE_BIN/cargo" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = "+nightly-2026-12-21" ] && [ "${2:-}" = "miri" ] && [ "${3:-}" = "--version" ]; then
    echo "miri 0.1.0 (fake)"
    exit 0
fi
exit 1
EOS
chmod +x "$FAKE_BIN/docker" "$FAKE_BIN/cargo"

expect_rc 0 "check ready with fake tools" env DOCKER="$FAKE_BIN/docker" PATH="$FAKE_BIN:$PATH" \
    bash "$SCRIPT" --check --lanes asan,tsan,pagepool-tsan,miri,ubsan
for token in "asan: READY" "tsan: READY" "pagepool-tsan: READY" "miri: READY" "ubsan: GAP/SKIP"; do
    check_contains "$LAST_OUT" "$token" "fake-ready check contains $token"
done
check_not_contains "$LAST_OUT" "requested lane(s) passed" "check never claims sanitizer pass"

# Fake cargo that fails miri --version -> explicit SKIP.
FAKE_FAIL_BIN="$TMP_DIR/bin-fail"
mkdir -p "$FAKE_FAIL_BIN"
cat > "$FAKE_FAIL_BIN/cargo" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
chmod +x "$FAKE_FAIL_BIN/cargo"
expect_rc 0 "check miri missing toolchain" env PATH="$FAKE_FAIL_BIN:$PATH" \
    bash "$SCRIPT" --check --lanes miri
check_contains "$LAST_OUT" "miri: SKIP" "miri skip"
check_contains "$LAST_OUT" "cargo +nightly-2026-12-21 miri --version unavailable" "miri skip reason"

expect_rc 2 "unpinned image rejected" bash "$SCRIPT" --check --docker-image "rust:1.96-bookworm"
check_contains "$LAST_OUT" "digest-pinned" "unpinned image diagnostic"
expect_rc 2 "short digest rejected" bash "$SCRIPT" --check --docker-image "rust@sha256:abcd"
expect_rc 2 "nonhex digest rejected" bash "$SCRIPT" --check --docker-image "rust@sha256:zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"
expect_rc 2 "unknown lane" bash "$SCRIPT" --check --lanes nope
expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option
expect_rc 0 "pinned image accepted" bash "$SCRIPT" --check --lanes asan --docker-image "$PINNED_IMAGE"

# Execution fails closed (exit 78) for ubsan and missing Docker; no fake PASS.
expect_rc 78 "ubsan execution gap" bash "$SCRIPT" --lanes ubsan
check_contains "$LAST_OUT" "GAP" "ubsan execution GAP"
check_contains "$LAST_OUT" "UBSan is not supported" "ubsan execution reason"
expect_rc 78 "missing docker execution gap" env DOCKER=/no-such-docker bash "$SCRIPT" --lanes asan
check_contains "$LAST_OUT" "GAP" "missing docker GAP"
check_not_contains "$LAST_OUT" "requested lane(s) passed" "missing docker does not pass"

printf 'test_sanitizers.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
