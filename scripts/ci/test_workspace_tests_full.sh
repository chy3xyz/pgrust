#!/usr/bin/env bash
# test_workspace_tests_full.sh — offline tests for workspace-tests-full.sh.
#
# Uses a tiny cargo metadata fixture and fake cargo binaries; no real cargo
# build/test and no network. Bash 3.2 compatible.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/ci/workspace-tests-full.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-workspace-full-test.XXXXXX")"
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
        *) fail "$label: expected output to contain '$needle'"; printf '%s\n' "$haystack" | sed -n '1,60p' >&2 ;;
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
        printf '%s\n' "$LAST_OUT" | sed -n '1,60p' >&2
    fi
}

META="$TMP_DIR/meta.json"
cat > "$META" <<'EOF'
{
  "packages": [
    {"name": "zeta", "id": "zeta 0.1.0 (path+file:///repo/zeta)"},
    {"name": "alpha", "id": "alpha 0.1.0 (path+file:///repo/alpha)"},
    {"name": "fuzzgen", "id": "fuzzgen 0.1.0 (path+file:///repo/fuzzgen)"},
    {"name": "gamma", "id": "gamma 0.1.0 (path+file:///repo/gamma)"},
    {"name": "beta", "id": "beta 0.1.0 (path+file:///repo/beta)"},
    {"name": "delta", "id": "delta 0.1.0 (path+file:///repo/delta)"}
  ],
  "workspace_members": [
    "zeta 0.1.0 (path+file:///repo/zeta)",
    "alpha 0.1.0 (path+file:///repo/alpha)",
    "fuzzgen 0.1.0 (path+file:///repo/fuzzgen)",
    "gamma 0.1.0 (path+file:///repo/gamma)",
    "beta 0.1.0 (path+file:///repo/beta)",
    "delta 0.1.0 (path+file:///repo/delta)"
  ]
}
EOF

META_NO_FUZZ="$TMP_DIR/no-fuzz.json"
cat > "$META_NO_FUZZ" <<'EOF'
{
  "packages": [
    {"name": "alpha", "id": "alpha 0.1.0 (path+file:///repo/alpha)"}
  ],
  "workspace_members": ["alpha 0.1.0 (path+file:///repo/alpha)"]
}
EOF

expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "--shard N/M" "help documents shard"
check_contains "$LAST_OUT" "--plan" "help documents plan"

expect_rc 0 "check fixture" bash "$SCRIPT" --check --metadata-file "$META"
check_contains "$LAST_OUT" "check OK" "check summary"
check_contains "$LAST_OUT" "fuzzgen=excluded" "check excludes fuzzgen"

expect_rc 0 "plan fixture" bash "$SCRIPT" --plan --metadata-file "$META"
PLAN_OUT="$LAST_OUT"
check_contains "$PLAN_OUT" "-p alpha" "plan includes alpha"
check_contains "$PLAN_OUT" "--all-targets" "plan check kind uses --all-targets"
check_contains "$PLAN_OUT" "--locked" "plan uses --locked"
check_not_contains "$PLAN_OUT" "-p fuzzgen" "plan excludes fuzzgen package"

expect_rc 0 "dry-run alias" bash "$SCRIPT" --dry-run --metadata-file "$META"
check_contains "$LAST_OUT" "plan (offline plan" "dry-run prints plan header"

expect_rc 0 "plan shard 1/2" bash "$SCRIPT" --plan --shard 1/2 --metadata-file "$META"
S1="$LAST_OUT"
expect_rc 0 "plan shard 2/2" bash "$SCRIPT" --plan --shard 2/2 --metadata-file "$META"
S2="$LAST_OUT"
# Sorted packages: alpha, beta, delta, gamma, zeta -> shard1 alpha/delta/zeta,
# shard2 beta/gamma (round-robin deterministic).
check_contains "$S1" "-p alpha" "shard 1 has alpha"
check_contains "$S1" "-p delta" "shard 1 has delta"
check_contains "$S1" "-p zeta" "shard 1 has zeta"
check_not_contains "$S1" "-p beta" "shard 1 excludes beta"
check_not_contains "$S1" "-p gamma" "shard 1 excludes gamma"
check_contains "$S2" "-p beta" "shard 2 has beta"
check_contains "$S2" "-p gamma" "shard 2 has gamma"
check_not_contains "$S2" "-p alpha" "shard 2 excludes alpha"

expect_rc 0 "plan test kind" bash "$SCRIPT" --plan --kind test --metadata-file "$META"
check_contains "$LAST_OUT" "test -p alpha" "test kind command"
check_not_contains "$LAST_OUT" "--all-targets" "test kind has no --all-targets"

expect_rc 2 "invalid shard zero" bash "$SCRIPT" --plan --shard 0/2 --metadata-file "$META"
expect_rc 2 "invalid shard high" bash "$SCRIPT" --plan --shard 3/2 --metadata-file "$META"
expect_rc 2 "invalid shard nonnumeric" bash "$SCRIPT" --plan --shard x/2 --metadata-file "$META"
expect_rc 2 "invalid kind" bash "$SCRIPT" --plan --kind nope --metadata-file "$META"
expect_rc 2 "invalid timeout" bash "$SCRIPT" --plan --timeout -1 --metadata-file "$META"
expect_rc 2 "invalid jobs" bash "$SCRIPT" --plan --jobs 0 --metadata-file "$META"
expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option
expect_rc 1 "missing metadata file" bash "$SCRIPT" --check --metadata-file "$TMP_DIR/missing.json"
expect_rc 1 "metadata missing fuzzgen excluded contract" bash "$SCRIPT" --check --metadata-file "$META_NO_FUZZ"
check_contains "$LAST_OUT" "fuzzgen" "missing fuzzgen diagnostic"

# Fake cargo success path records argv and exits 0.
FAKE_BIN="$TMP_DIR/bin-ok"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/cargo" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_CARGO_LOG:?}"
exit 0
EOS
chmod +x "$FAKE_BIN/cargo"
FAKE_LOG="$TMP_DIR/cargo-ok.log"
: > "$FAKE_LOG"
expect_rc 0 "fake cargo execution" env PATH="$FAKE_BIN:$PATH" FAKE_CARGO_LOG="$FAKE_LOG" \
    bash "$SCRIPT" --metadata-file "$META" --shard 2/2
check_contains "$(cat "$FAKE_LOG")" "check" "fake cargo received kind"
check_contains "$(cat "$FAKE_LOG")" "-p beta" "fake cargo received shard package"
check_not_contains "$(cat "$FAKE_LOG")" "fuzzgen" "fake cargo argv excludes fuzzgen"
check_contains "$LAST_OUT" "shard 2/2 (check) passed" "execution pass summary"

# Fake cargo timeout path: sleep longer than --timeout 1 -> exit 124.
FAKE_SLEEP="$TMP_DIR/bin-sleep"
mkdir -p "$FAKE_SLEEP"
cat > "$FAKE_SLEEP/cargo" <<'EOS'
#!/usr/bin/env bash
sleep 5
exit 0
EOS
chmod +x "$FAKE_SLEEP/cargo"
expect_rc 124 "fake cargo timeout" env PATH="$FAKE_SLEEP:$PATH" \
    bash "$SCRIPT" --metadata-file "$META" --kind test --timeout 1
check_contains "$LAST_OUT" "timed out after 1s" "timeout diagnostic"

printf 'test_workspace_tests_full.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
