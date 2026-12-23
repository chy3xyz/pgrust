#!/usr/bin/env bash
# shellcheck disable=SC2329
# test_filesystem_fault_drill.sh - offline tests for
# scripts/ops/filesystem_fault_drill.sh (help, --check validation, option
# errors, artifact/pg_checksums validation, evidence/json non-creation). Uses
# stub binaries and temp dirs only; no root, loop device, server, or Docker
# image is required.
set -euo pipefail

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    cat <<'EOF'
Usage: test_filesystem_fault_drill.sh [--help]

Offline stub tests for scripts/ops/filesystem_fault_drill.sh.
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf 'test_filesystem_fault_drill.sh: error: unexpected argument: %s\n' "$1" >&2
    exit 2
fi

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
DRILL="$SCRIPT_DIR/filesystem_fault_drill.sh"
[ -f "$DRILL" ] || { printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$DRILL" >&2; exit 1; }

unset ARTIFACT_DIR ART PG_CHECKSUMS FS_FAULT_DRILL_WORK_DIR
unset FS_FAULT_DRILL_EVIDENCE_DIR FS_FAULT_DRILL_PORT FS_FAULT_DRILL_TIMEOUT
unset FS_FAULT_DRILL_JSON_REPORT FS_FAULT_DRILL_ROLE FS_FAULT_DRILL_RUN_DIR
unset FS_FAULT_DRILL_BLK_MNT FS_FAULT_DRILL_ENS_MNT FS_FAULT_DRILL_CTL

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/fs-fault-drill-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

ART="$TMPROOT/art"
WORK="$TMPROOT/work"
OUT="$TMPROOT/out"
ERR="$TMPROOT/err"
mkdir -p "$ART/share" "$WORK"
: > "$ART/share/postgres.bki"
cat > "$ART/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "${STUB_POSTGRES_VERSION:-pgrust 0.4-beta (PostgreSQL 18.6 compatible)}"
    exit 0
fi
echo "stub postgres must not run live" >&2
exit 1
EOF
chmod +x "$ART/postgres"
cat > "$ART/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "initdb (pgrust) 18.6"
    exit 0
fi
echo "stub initdb must not run live" >&2
exit 1
EOF
chmod +x "$ART/initdb"
cat > "$ART/psql" <<'EOF'
#!/usr/bin/env bash
echo "stub psql must not run live" >&2
exit 1
EOF
chmod +x "$ART/psql"
cat > "$TMPROOT/pg_checksums" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_checksums (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
if [ "${1:-}" = "--help" ]; then
    echo "      --repair-walgen      rebuild missing/corrupt/stale WALGEN stamps"
    exit 0
fi
echo "stub pg_checksums must not run live" >&2
exit 1
EOF
chmod +x "$TMPROOT/pg_checksums"
cat > "$TMPROOT/pg_checksums_noflag" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_checksums (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
if [ "${1:-}" = "--help" ]; then
    echo "pg_checksums without repair mode"
    exit 0
fi
exit 1
EOF
chmod +x "$TMPROOT/pg_checksums_noflag"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
not_ok() {
    FAIL=$((FAIL + 1))
    printf 'not ok - %s\n' "$1" >&2
    [ -z "${2:-}" ] || printf '%s\n' "$2" >&2
}

run_expect() {
    local expected_rc=$1 label=$2
    shift 2
    set +e
    "$@" >"$OUT" 2>"$ERR"
    local rc=$?
    set -e
    if [ "$rc" -ne "$expected_rc" ]; then
        not_ok "$label (expected exit $expected_rc, got $rc)" "$(cat "$ERR")"
        return 1
    fi
    return 0
}

base_check() {
    bash "$DRILL" --check --artifact-dir "$ART" \
        --pg-checksums "$TMPROOT/pg_checksums" \
        --work-dir "$WORK" --port 55842 "$@"
}

if run_expect 0 "help" bash "$DRILL" --help \
    && grep -q -- '--pg-checksums' "$OUT" && grep -q -- '--artifact-dir' "$OUT" \
    && grep -q -- '--json-report' "$OUT" && grep -q 'enospc-publish' "$OUT" \
    && grep -q 'block-eio-publish' "$OUT" && grep -q 'crash-kill9-remount' "$OUT" \
    && grep -q 'not true power-loss' "$OUT"; then
    ok "--help documents options, scenarios and true-power-loss boundary"
else
    not_ok "--help" "$(cat "$ERR")"
fi

BEFORE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "base --check" base_check \
    && grep -q 'check OK' "$ERR" && grep -q 'scenarios:' "$ERR" \
    && grep -q 'dm-flakey' "$ERR" && grep -q 'true power-loss not simulated' "$ERR"; then
    AFTER=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE" = "$AFTER" ] && [ ! -e "$TMPROOT/evidence" ]; then
        ok "--check validates artifact/options and writes no temp/evidence files"
    else
        not_ok "--check created temp/evidence artifacts"
    fi
else
    not_ok "--check" "$(cat "$ERR")"
fi

if run_expect 0 "check evidence not created" base_check --evidence-dir "$TMPROOT/evidence" \
    && [ ! -e "$TMPROOT/evidence" ]; then
    ok "--check does not create --evidence-dir"
else
    not_ok "--check evidence-dir not created" "$(cat "$ERR")"
fi
if run_expect 0 "check json report not created" base_check --json-report "$TMPROOT/report.json" \
    && [ ! -e "$TMPROOT/report.json" ] && grep -q 'json_report=' "$ERR"; then
    ok "--check validates --json-report and does not create it"
else
    not_ok "--check json-report not created" "$(cat "$ERR")"
fi
if run_expect 2 "json report missing value" bash "$DRILL" --json-report \
    && grep -q 'requires a value' "$ERR"; then
    ok "--json-report requires a value"
else
    not_ok "--json-report missing value" "$(cat "$ERR")"
fi
if run_expect 2 "json report directory rejected" base_check --json-report "$TMPROOT" \
    && grep -q 'is a directory' "$ERR"; then
    ok "--json-report rejects a directory path"
else
    not_ok "--json-report directory" "$(cat "$ERR")"
fi
if run_expect 1 "json report missing parent" base_check --json-report "$TMPROOT/no-dir/report.json" \
    && grep -q 'json-report parent is missing or not writable' "$ERR"; then
    ok "--json-report rejects a missing parent directory"
else
    not_ok "--json-report missing parent" "$(cat "$ERR")"
fi

if run_expect 1 "missing default pg_checksums in artifact" bash "$DRILL" --check \
    --artifact-dir "$ART" --work-dir "$WORK" --port 55843 \
    && grep -q 'missing or non-executable pg_checksums' "$ERR"; then
    ok "--check requires pg_checksums when artifact has no default"
else
    not_ok "missing default pg_checksums" "$(cat "$ERR")"
fi
cp "$TMPROOT/pg_checksums" "$ART/pg_checksums"
if run_expect 0 "check artifact default pg_checksums" bash "$DRILL" --check \
    --artifact-dir "$ART" --work-dir "$WORK" --port 55844 \
    && grep -q "pg_checksums=$ART/pg_checksums" "$ERR"; then
    ok "--check accepts artifact-dir default pg_checksums"
else
    not_ok "--check artifact default pg_checksums" "$(cat "$ERR")"
fi
rm -f "$ART/pg_checksums"

if run_expect 2 "5432 rejected" base_check --port 5432 \
    && grep -q '5432 is reserved' "$ERR"; then
    ok "--check refuses port 5432"
else
    not_ok "port 5432 rejection" "$(cat "$ERR")"
fi
if run_expect 2 "bad port format" base_check --port abc \
    && grep -q 'must be an integer' "$ERR"; then
    ok "--check validates port format"
else
    not_ok "port format" "$(cat "$ERR")"
fi
if run_expect 2 "bad port range" base_check --port 80 \
    && grep -q '1024..65535' "$ERR"; then
    ok "--check validates port range"
else
    not_ok "port range" "$(cat "$ERR")"
fi
if run_expect 2 "bad timeout" base_check --timeout 0 \
    && grep -q 'between 1 and 3600' "$ERR"; then
    ok "--check validates timeout range"
else
    not_ok "timeout range" "$(cat "$ERR")"
fi
if run_expect 2 "unknown option" bash "$DRILL" --bogus; then
    ok "unknown option exits 2"
else
    not_ok "unknown option" "$(cat "$ERR")"
fi
if run_expect 1 "missing work dir" bash "$DRILL" --check --artifact-dir "$ART" \
    --pg-checksums "$TMPROOT/pg_checksums" --work-dir "$TMPROOT/no-such-dir"; then
    ok "missing work dir rejected"
else
    not_ok "missing work dir" "$(cat "$ERR")"
fi
if run_expect 2 "evidence-dir file" base_check --evidence-dir "$TMPROOT/pg_checksums" \
    && grep -q 'not a directory' "$ERR"; then
    ok "evidence-dir existing file rejected"
else
    not_ok "evidence-dir file" "$(cat "$ERR")"
fi
if run_expect 1 "missing artifact postgres" bash "$DRILL" --check \
    --artifact-dir "$TMPROOT/no-art" --pg-checksums "$TMPROOT/pg_checksums" \
    --work-dir "$WORK"; then
    ok "missing artifact rejected"
else
    not_ok "missing artifact" "$(cat "$ERR")"
fi
if run_expect 1 "non-pgrust postgres" env STUB_POSTGRES_VERSION="PostgreSQL 18.6" \
    bash "$DRILL" --check --artifact-dir "$ART" --pg-checksums "$TMPROOT/pg_checksums" \
    --work-dir "$WORK" \
    && grep -q 'does not report pgrust' "$ERR"; then
    ok "non-pgrust artifact postgres rejected"
else
    not_ok "non-pgrust postgres" "$(cat "$ERR")"
fi
if run_expect 1 "wrong PG major" env STUB_POSTGRES_VERSION="pgrust 0.4-beta (PostgreSQL 17.9 compatible)" \
    bash "$DRILL" --check --artifact-dir "$ART" --pg-checksums "$TMPROOT/pg_checksums" \
    --work-dir "$WORK" \
    && grep -q 'PostgreSQL 18 compatibility' "$ERR"; then
    ok "wrong PostgreSQL major rejected"
else
    not_ok "wrong PG major" "$(cat "$ERR")"
fi
if run_expect 1 "missing pg_checksums" bash "$DRILL" --check --artifact-dir "$ART" \
    --pg-checksums "$TMPROOT/nope" --work-dir "$WORK"; then
    ok "missing pg_checksums rejected"
else
    not_ok "missing pg_checksums" "$(cat "$ERR")"
fi
if run_expect 1 "pg_checksums no repair flag" bash "$DRILL" --check \
    --artifact-dir "$ART" --pg-checksums "$TMPROOT/pg_checksums_noflag" \
    --work-dir "$WORK" \
    && grep -q 'lacks --repair-walgen' "$ERR"; then
    ok "pg_checksums lacking --repair-walgen rejected"
else
    not_ok "pg_checksums repair flag" "$(cat "$ERR")"
fi
if run_expect 1 "inner role requires run dir" env FS_FAULT_DRILL_ROLE=user \
    bash "$DRILL" --artifact-dir "$ART" --pg-checksums "$TMPROOT/pg_checksums" \
    --work-dir "$WORK" --port 55845 \
    && grep -q 'inner role missing run directory' "$ERR"; then
    ok "hidden user role refuses missing run directory (no live start)"
else
    not_ok "inner role missing run dir" "$(cat "$ERR")"
fi
if run_expect 1 "live mode requires privileged container/tools" bash "$DRILL" \
    --artifact-dir "$ART" --pg-checksums "$TMPROOT/pg_checksums" \
    --work-dir "$WORK" --port 55846 \
    && grep -Eq 'live drill requires (root|Linux)|missing privileged tool' "$ERR"; then
    ok "live mode without root/Linux/privileged tools fails closed before starting anything"
else
    not_ok "live mode prereq rejection" "$(cat "$ERR")"
fi

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
