#!/usr/bin/env bash
# test_single_node_systemd_drill.sh — offline tests for
# scripts/ci/single_node_systemd_drill.sh.
#
# Exercises --help/--plan and fail-closed usage/precondition validation with
# fake id/uname shims and fake PG tool stubs. It never runs Docker, never
# requires root/systemd, and never touches /opt/pgrust or /var/lib/pgrust.
#
# Bash 3.2 compatible. Exit 0 when all checks pass, 1 otherwise.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/ci/single_node_systemd_drill.sh"

OPT_PGRUST_PREEXISTED=0
if [ -e /opt/pgrust ]; then
    OPT_PGRUST_PREEXISTED=1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-single-node-systemd-drill-test.XXXXXX")"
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
        *)
            fail "$label: expected output to contain '$needle'"
            printf '%s\n' "$haystack" | sed -n '1,80p' >&2
            ;;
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

expect_rc_env() {
    local expected="$1" label="$2" path_prefix="$3"
    shift 3
    local rc=0
    set +e
    LAST_OUT="$(PATH="$path_prefix:$PATH" "$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq "$expected" ]; then
        pass
    else
        fail "$label: expected exit $expected, got $rc"
        printf '%s\n' "$LAST_OUT" | sed -n '1,80p' >&2
    fi
}

# Fixtures: fake release tarball, fake official PG18 tool dir, fake id/uname.
FAKE_TARBALL="$TMP_DIR/pgrust-0.4-beta-test.tar.gz"
printf 'not-a-real-tarball\n' > "$FAKE_TARBALL"
ln -s "$FAKE_TARBALL" "$TMP_DIR/tarball-link.tar.gz"

FAKE_PG_BIN="$TMP_DIR/pg18-bin"
mkdir -p "$FAKE_PG_BIN"
for tool in psql pg_dump pg_restore initdb postgres pg_ctl pg_basebackup pg_verifybackup pg_waldump; do
    printf '#!/bin/sh\nexit 0\n' > "$FAKE_PG_BIN/$tool"
    chmod +x "$FAKE_PG_BIN/$tool"
done

FAKE_PG_MISSING="$TMP_DIR/pg18-missing"
mkdir -p "$FAKE_PG_MISSING"
cp -p "$FAKE_PG_BIN"/* "$FAKE_PG_MISSING/"
rm -f "$FAKE_PG_MISSING/psql"

FAKE_BIN_ROOT="$TMP_DIR/fake-bin-nonroot"
mkdir -p "$FAKE_BIN_ROOT"
cat > "$FAKE_BIN_ROOT/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
    echo 1000
    exit 0
fi
exit 1
EOF
chmod +x "$FAKE_BIN_ROOT/id"

FAKE_BIN_LINUX="$TMP_DIR/fake-bin-root-darwin"
mkdir -p "$FAKE_BIN_LINUX"
cat > "$FAKE_BIN_LINUX/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
    echo 0
    exit 0
fi
exit 1
EOF
cat > "$FAKE_BIN_LINUX/uname" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-s" ]; then
    echo Darwin
    exit 0
fi
exit 1
EOF
chmod +x "$FAKE_BIN_LINUX/id" "$FAKE_BIN_LINUX/uname"

# --- 1. Help / plan ----------------------------------------------------------

expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "Usage: single_node_systemd_drill.sh --tarball FILE" "help usage"
check_contains "$LAST_OUT" "--preflight-script FILE" "help documents preflight overlay"
check_contains "$LAST_OUT" "--allow-non-container" "help documents container opt-in"
check_contains "$LAST_OUT" "Exit codes: 0 all steps passed, 1 drill failure" "help exit codes"
check_contains "$LAST_OUT" "production_supported=false" "help keeps beta disclaimer"

# Plan works without root/Docker/systemd and does not create the work dir.
PLAN_WORK="$TMP_DIR/plan-work"
expect_rc 0 "plan" bash "$SCRIPT" --plan --tarball "$FAKE_TARBALL" \
    --pg-bin "$FAKE_PG_BIN" --preflight-script "$TMP_DIR/overlay.sh" \
    --work-dir "$PLAN_WORK" --app-db demo
check_contains "$LAST_OUT" "single_node_systemd_drill.sh plan" "plan header"
for step in "  0." "  1." "  2." "  3." "  4." "  5." "  6." "  7." "  8."; do
    check_contains "$LAST_OUT" "$step" "plan has step$step"
done
check_contains "$LAST_OUT" "extract $FAKE_TARBALL into /opt/pgrust (replace-install=0)" "plan tarball path"
check_contains "$LAST_OUT" "overlay preflight script: $TMP_DIR/overlay.sh" "plan overlay path"
check_contains "$LAST_OUT" "fresh $PLAN_WORK" "plan work dir"
check_contains "$LAST_OUT" "create database demo" "plan app db"
check_contains "$LAST_OUT" "heap public.items (42 rows)" "plan heap rows"
check_contains "$LAST_OUT" "pgrcolumnar public.col_items (1000 rows)" "plan columnar rows"
check_contains "$LAST_OUT" "--strict --json" "plan offline preflight"
check_contains "$LAST_OUT" "restore_drill.sh on native PG18 (42/1000 rows)" "plan restore drill"
if [ -e "$PLAN_WORK" ]; then
    fail "plan created work dir: $PLAN_WORK"
else
    pass
fi

expect_rc 0 "plan replace-install" bash "$SCRIPT" --plan --tarball "$FAKE_TARBALL" --replace-install
check_contains "$LAST_OUT" "replace-install=1" "plan replace-install flag"
check_contains "$LAST_OUT" "overlay preflight script: <tarball bundled copy>" "plan default bundled preflight"

# --- 2. Argument validation --------------------------------------------------

expect_rc 2 "missing tarball" bash "$SCRIPT"
check_contains "$LAST_OUT" "--tarball is required" "missing tarball detail"

expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option
check_contains "$LAST_OUT" "unknown argument: --no-such-option" "unknown option detail"

expect_rc 2 "missing value" bash "$SCRIPT" --tarball
check_contains "$LAST_OUT" "option --tarball requires a value" "missing value detail"

expect_rc 2 "missing value pg-bin" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin
check_contains "$LAST_OUT" "option --pg-bin requires a value" "missing pg-bin value detail"

expect_rc 2 "empty tarball" bash "$SCRIPT" --tarball ""
check_contains "$LAST_OUT" "--tarball is required" "empty tarball detail"

expect_rc 2 "empty pg-bin" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin ""
check_contains "$LAST_OUT" "--pg-bin must not be empty" "empty pg-bin detail"

expect_rc 2 "empty work-dir" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --work-dir ""
check_contains "$LAST_OUT" "--work-dir must not be empty" "empty work-dir detail"

expect_rc 2 "empty app-db" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --app-db ""
check_contains "$LAST_OUT" "--app-db must not be empty" "empty app-db detail"

for bad_db in "bad-name" "1abc" "postgres" "template0" "template1"; do
    expect_rc 2 "bad app-db $bad_db" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --app-db "$bad_db"
    check_contains "$LAST_OUT" "--app-db" "bad app-db $bad_db detail"
done

# --- 3. Input path validation (deterministic before root check) -------------

expect_rc 2 "missing tarball file" bash "$SCRIPT" --tarball "$TMP_DIR/no-such.tar.gz"
check_contains "$LAST_OUT" "--tarball must be a readable regular non-symlink file" "missing tarball file detail"

expect_rc 2 "symlink tarball" bash "$SCRIPT" --tarball "$TMP_DIR/tarball-link.tar.gz"
check_contains "$LAST_OUT" "--tarball must be a readable regular non-symlink file" "symlink tarball detail"

expect_rc 2 "directory tarball" bash "$SCRIPT" --tarball "$TMP_DIR"
check_contains "$LAST_OUT" "--tarball must be a readable regular non-symlink file" "directory tarball detail"

expect_rc 2 "missing pg-bin dir" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$TMP_DIR/no-pg"
check_contains "$LAST_OUT" "--pg-bin is not a directory" "missing pg-bin dir detail"

expect_rc 2 "pg-bin missing tool" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$FAKE_PG_MISSING"
check_contains "$LAST_OUT" "required official PostgreSQL 18 tool missing or not executable" "pg-bin missing tool detail"

expect_rc 2 "missing preflight overlay" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$FAKE_PG_BIN" \
    --preflight-script "$TMP_DIR/no-preflight.sh"
check_contains "$LAST_OUT" "--preflight-script must be a readable regular non-symlink file" "missing preflight detail"

ln -s "$FAKE_TARBALL" "$TMP_DIR/preflight-link.sh"
expect_rc 2 "symlink preflight overlay" bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$FAKE_PG_BIN" \
    --preflight-script "$TMP_DIR/preflight-link.sh"
check_contains "$LAST_OUT" "--preflight-script must be a readable regular non-symlink file" "symlink preflight detail"

# --- 4. Environment preconditions (fake id/uname) ----------------------------

expect_rc_env 2 "non-root refused" "$FAKE_BIN_ROOT" \
    bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$FAKE_PG_BIN"
check_contains "$LAST_OUT" "must run as root" "non-root refusal detail"

expect_rc_env 2 "non-Linux refused" "$FAKE_BIN_LINUX" \
    bash "$SCRIPT" --tarball "$FAKE_TARBALL" --pg-bin "$FAKE_PG_BIN"
check_contains "$LAST_OUT" "must run on Linux" "non-Linux refusal detail"

# No tarball extraction or /opt/pgrust mutation occurred in any refusal.
if [ "$OPT_PGRUST_PREEXISTED" -eq 0 ] && [ -e /opt/pgrust ]; then
    fail "offline tests unexpectedly created /opt/pgrust"
else
    pass
fi

printf 'test_single_node_systemd_drill.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
