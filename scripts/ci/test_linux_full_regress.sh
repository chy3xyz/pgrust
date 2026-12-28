#!/usr/bin/env bash
# test_linux_full_regress.sh — offline tests for scripts/ci/linux-full-regress.sh.
#
# Uses --dry-run and a fake DOCKER executable (no Docker daemon, no server, no
# network). Verifies options, platform/image wiring, artifact reuse, SQL and
# isolation policy fail-closed behavior, and --save-artifacts layout.
#
# Bash 3.2 compatible. Exit 0 when all checks pass, 1 otherwise.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/ci/linux-full-regress.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-linux-full-regress-test.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASSED=0
FAILED=0

pass() {
    PASSED=$((PASSED + 1))
}

fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

check_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*)
            pass
            ;;
        *)
            fail "$label: expected output to contain '$needle'"
            printf '%s\n' "$haystack" | sed -n '1,80p' >&2
            ;;
    esac
}

check_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*)
            fail "$label: expected output NOT to contain '$needle'"
            ;;
        *)
            pass
            ;;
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

make_full_artifact() {
    local root="$1"
    mkdir -p "$root/share"
    : > "$root/postgres"
    : > "$root/initdb"
    : > "$root/psql"
    chmod +x "$root/postgres" "$root/initdb" "$root/psql"
    printf 'bki\n' > "$root/share/postgres.bki"
}

make_testmod_artifact() {
    local root="$1"
    make_full_artifact "$root"
    mkdir -p "$root/share/extension"
    printf 'control\n' > "$root/share/extension/injection_points.control"
}

FAKE_DOCKER="$TMP_DIR/fake-docker"
cat > "$FAKE_DOCKER" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
out_dir=""
for a in "$@"; do
    case "$a" in
        *:/out:rw)
            out_dir="${a%:/out:rw}"
            ;;
    esac
done
if [ -n "${FAKE_DOCKER_WRITE_REPORT:-}" ] && [ -n "$out_dir" ]; then
    mkdir -p "$out_dir"
    if [ "$FAKE_DOCKER_WRITE_REPORT" = "pass" ]; then
        cat > "$out_dir/isolation-full-510.md" <<'EOF'
| Selected | Runnable | Passed | Failed | Skipped | Tool exit |
|---:|---:|---:|---:|---:|---:|
| 510 | 510 | 510 | 0 | 0 | 0 |
EOF
        printf '0\n' > "$out_dir/container_exit_code"
    elif [ "$FAKE_DOCKER_WRITE_REPORT" = "pass509" ]; then
        cat > "$out_dir/isolation-full-510.md" <<'EOF'
| Selected | Runnable | Passed | Failed | Skipped | Tool exit |
|---:|---:|---:|---:|---:|---:|
| 509 | 510 | 508 | 1 | 1 | 1 |
EOF
        printf '0\n' > "$out_dir/container_exit_code"
    fi
fi
if [ -n "${FAKE_DOCKER_EXIT:-}" ]; then
    exit "$FAKE_DOCKER_EXIT"
fi
exit 0
EOS
chmod +x "$FAKE_DOCKER"
export FAKE_DOCKER_LOG="$TMP_DIR/fake-docker.log"
: > "$FAKE_DOCKER_LOG"

# --- help and argument validation -----------------------------------------
expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "--platform PLATFORM" "help documents --platform"
check_contains "$LAST_OUT" "rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663" "help documents pinned build image"
check_contains "$LAST_OUT" "postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579" "help documents pinned postgres image"

expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option
expect_rc 2 "unknown mode" bash "$SCRIPT" --modes build,nosuch --dry-run
expect_rc 2 "bad schedule" bash "$SCRIPT" --isolation-schedule nosuch --dry-run
expect_rc 2 "invalid timeout" bash "$SCRIPT" --timeout 0 --dry-run
expect_rc 2 "platform validation" bash "$SCRIPT" --platform "linux/amd64;rm" --dry-run
expect_rc 2 "save-artifacts inside repo" bash "$SCRIPT" --dry-run --modes build \
    --save-artifacts "$ROOT_DIR/forbidden-saved-artifacts"

# --- dry-run wiring --------------------------------------------------------
PLATFORM_ARTIFACTS="$TMP_DIR/artifacts-platform"
expect_rc 0 "dry-run all modes with platform" \
    bash "$SCRIPT" --dry-run --modes build,smoke,sql,isolation \
    --platform linux/amd64 --artifacts-dir "$PLATFORM_ARTIFACTS"
DRY_OUT="$LAST_OUT"
check_contains "$DRY_OUT" "run --rm --name" "dry-run prints docker run"
check_contains "$DRY_OUT" "--platform linux/amd64" "dry-run passes --platform"
check_contains "$DRY_OUT" "rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663" "dry-run uses pinned build image"
check_contains "$DRY_OUT" "postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579" "dry-run uses pinned postgres image"
check_contains "$DRY_OUT" "PG_LIBPQ_PIN=18.7-1.pgdg13+5" "dry-run passes libpq pin"
check_contains "$DRY_OUT" "libpq5=\${PG_LIBPQ_PIN}" "isolation container pins libpq5"
check_contains "$DRY_OUT" "libpq-dev=\${PG_LIBPQ_PIN}" "isolation container pins libpq-dev"
check_contains "$DRY_OUT" "CARGO_HOME=/usr/local/cargo rustup toolchain install 1.96.0" "build installs rustup with image CARGO_HOME"
check_contains "$DRY_OUT" "isolation-full-510.md" "dry-run names full isolation report"
check_contains "$DRY_OUT" "semantic SQL divergence hunk-level gate (enforced)" "dry-run prints enforced semantic gate plan"
check_contains "$DRY_OUT" "analyze_sql_divergences.py" "dry-run references semantic classifier"
check_contains "$DRY_OUT" "--register " "dry-run passes ratified divergence register"
check_not_contains "$DRY_OUT" "report-only" "dry-run no longer labels semantic gate report-only"

NO_PLATFORM_ARTIFACTS="$TMP_DIR/artifacts-native"
expect_rc 0 "dry-run without platform" \
    bash "$SCRIPT" --dry-run --modes isolation --artifacts-dir "$NO_PLATFORM_ARTIFACTS"
check_not_contains "$LAST_OUT" "--platform" "dry-run omits --platform when unset"

# --- live phase with fake docker: fail-closed policy gates -----------------
ARTIFACTS="$TMP_DIR/artifacts"
make_full_artifact "$ARTIFACTS/full-fast-profile"
make_testmod_artifact "$ARTIFACTS/test-modules-fast-profile"

# Missing artifact fails before Docker is invoked.
MISSING_ARTIFACTS="$TMP_DIR/missing-artifacts"
mkdir -p "$MISSING_ARTIFACTS"
: > "$FAKE_DOCKER_LOG"
expect_rc 1 "missing test-module artifact" \
    env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --modes isolation \
    --artifacts-dir "$MISSING_ARTIFACTS"
check_contains "$LAST_OUT" "PGRUST_TEST_MODULES=1 full artifact not found" "missing artifact diagnostic"
if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "missing artifact should not invoke docker"
else
    pass
fi

# Isolation container exit 1 -> policy summary FAIL, script exit 1.
rm -rf "$ARTIFACTS/reports" "$ARTIFACTS/isolation"
expect_rc 1 "isolation failed container" \
    env DOCKER="$FAKE_DOCKER" FAKE_DOCKER_EXIT=1 bash "$SCRIPT" --modes isolation \
    --artifacts-dir "$ARTIFACTS"
check_contains "$LAST_OUT" "isolation policy gate: FAIL" "failed isolation policy status"
check_contains "$(cat "$ARTIFACTS/reports/isolation-summary.md" 2>/dev/null || true)" \
    "Policy gate: **FAIL**" "failed isolation report"

# Isolation container exit 0 but no 510 report -> fail closed.
rm -rf "$ARTIFACTS/reports" "$ARTIFACTS/isolation"
expect_rc 1 "isolation missing report" \
    env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --modes isolation \
    --artifacts-dir "$ARTIFACTS"
check_contains "$(cat "$ARTIFACTS/reports/isolation-summary.md" 2>/dev/null || true)" \
    "Policy gate: **FAIL**" "missing isolation report FAIL"

# Isolation report with 509 selected -> fail closed.
rm -rf "$ARTIFACTS/reports" "$ARTIFACTS/isolation"
expect_rc 1 "isolation 509 report rejected" \
    env DOCKER="$FAKE_DOCKER" FAKE_DOCKER_WRITE_REPORT=pass509 \
    bash "$SCRIPT" --modes isolation --artifacts-dir "$ARTIFACTS"
check_contains "$(cat "$ARTIFACTS/reports/isolation-summary.md" 2>/dev/null || true)" \
    "Policy gate: **FAIL**" "509 isolation report FAIL"

# Full 510/510 report -> PASS, and --save-artifacts copies reports/raw dirs.
rm -rf "$ARTIFACTS/reports" "$ARTIFACTS/isolation"
SAVED="$TMP_DIR/saved"
expect_rc 0 "isolation 510 pass" \
    env DOCKER="$FAKE_DOCKER" FAKE_DOCKER_WRITE_REPORT=pass \
    bash "$SCRIPT" --modes isolation --artifacts-dir "$ARTIFACTS" \
    --save-artifacts "$SAVED"
check_contains "$(cat "$ARTIFACTS/reports/isolation-summary.md" 2>/dev/null || true)" \
    "Policy gate: **PASS**" "510 isolation report PASS"
if [ -s "$SAVED/reports/isolation-summary.md" ] && \
   [ -s "$SAVED/isolation/isolation-full-510.md" ] && \
   [ -f "$SAVED/test-modules-fast-profile/postgres" ]; then
    pass
else
    fail "save-artifacts should preserve reports, raw isolation dir, and test-module artifact"
fi

# SQL container failure -> policy summary FAIL and exit 1.
rm -rf "$ARTIFACTS/reports" "$ARTIFACTS/sql"
expect_rc 1 "sql failed container" \
    env DOCKER="$FAKE_DOCKER" FAKE_DOCKER_EXIT=1 bash "$SCRIPT" --modes sql \
    --artifacts-dir "$ARTIFACTS"
check_contains "$LAST_OUT" "SQL policy gate: FAIL" "SQL policy gate FAIL status"
check_contains "$(cat "$ARTIFACTS/reports/sql-summary.md" 2>/dev/null || true)" \
    "Policy gate: **FAIL**" "SQL summary report FAIL"

printf 'test_linux_full_regress.sh: %s passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
