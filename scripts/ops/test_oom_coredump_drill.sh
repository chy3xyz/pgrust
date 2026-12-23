#!/usr/bin/env bash
# shellcheck disable=SC2329
# Offline self-tests for scripts/ops/oom_coredump_drill.sh and the
# deploy/systemd/pgrust.service OOMPolicy=continue fix. No root, Docker,
# systemd, cgroup, pgrust server or network is required: tiny executable
# stubs stand in for the artifact/healthcheck tools.
#
# Bash 3.2+ compatible (macOS and Linux). Prints a pass/fail summary and exits
# non-zero on any failure.
set -euo pipefail

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  cat <<'EOF'
Usage: test_oom_coredump_drill.sh [--help]

Offline stub tests for scripts/ops/oom_coredump_drill.sh.
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
  exit 0
fi
if [ "$#" -gt 0 ]; then
  printf 'test_oom_coredump_drill.sh: error: unexpected argument: %s\n' "$1" >&2
  exit 2
fi

SCRIPT_NAME="${0##*/}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
DRILL="$SCRIPT_DIR/oom_coredump_drill.sh"
UNIT_FILE="$ROOT_DIR/deploy/systemd/pgrust.service"
[ -f "$DRILL" ] || { printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$DRILL" >&2; exit 1; }
[ -f "$UNIT_FILE" ] || { printf '%s: error: missing unit: %s\n' "$SCRIPT_NAME" "$UNIT_FILE" >&2; exit 1; }

unset PGRUST_BIN_DIR PGRUST_PSQL PGRUST_DATA_DIR PGRUST_SOCKET_DIR PGRUST_DRILL_PORT
unset PGRUST_OS_USER PGRUST_DB_USER PGRUST_DB_NAME PGRUST_DRILL_MEMORY_MAX
unset PGRUST_DRILL_MEMORY_HIGH PGRUST_DRILL_ALLOC_MB PGRUST_DRILL_TIMEOUT
unset PGRUST_OOM_COREDUMP_EVIDENCE_DIR

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/w184-oom-coredump-test.XXXXXX")"
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

ART="$TMPROOT/art"
DATA="$TMPROOT/data"
SOCK="$TMPROOT/socket"
EVID="$TMPROOT/evidence"
OUT="$TMPROOT/out"
ERR="$TMPROOT/err"
mkdir -p "$ART" "$DATA" "$SOCK"

cat > "$ART/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "postgres (pgrust) 0.4-beta (PostgreSQL 18.6 compatible)"
  exit 0
fi
echo "stub postgres must not run live" >&2
exit 1
EOF
cat > "$ART/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "initdb (pgrust) 18.6"
  exit 0
fi
echo "stub initdb must not run live" >&2
exit 1
EOF
cat > "$ART/pg_checksums" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "pg_checksums (PostgreSQL) 18.6 (pgrust)"
  exit 0
fi
echo "stub pg_checksums must not run live" >&2
exit 1
EOF
cat > "$ART/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "psql (PostgreSQL) 18.6 (pgrust)"
  exit 0
fi
echo "stub psql must not run live" >&2
exit 1
EOF
cat > "$TMPROOT/healthcheck.sh" <<'EOF'
#!/usr/bin/env bash
echo '{"status":"healthy"}'
EOF
chmod +x "$ART/postgres" "$ART/initdb" "$ART/pg_checksums" "$ART/psql" "$TMPROOT/healthcheck.sh"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
not_ok() {
  FAIL=$((FAIL + 1))
  printf 'not ok - %s\n' "$1" >&2
  [ -z "${2:-}" ] || printf '%s\n' "$2" >&2
}

run_expect() {
  local expected_rc="$1" label="$2"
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

# Helper function runs the drill with the base args plus extra args.
run_drill() {
  local expected_rc="$1" label="$2"
  shift 2
  local args=()
  # Build base args without relying on word-splitting paths with spaces.
  args=(--bin-dir "$ART" --psql "$ART/psql" --healthcheck "$TMPROOT/healthcheck.sh"
        --data-dir "$DATA" --socket-dir "$SOCK" --evidence-dir "$EVID")
  # shellcheck disable=SC2206
  args+=("$@")
  run_expect "$expected_rc" "$label" bash "$DRILL" "${args[@]}"
}

# 1. --help / -h
if run_expect 0 "help exits 0" bash "$DRILL" --help &&
   grep -q '^Usage: oom_coredump_drill.sh' "$OUT" &&
   grep -q -- '--memory-max' "$OUT" &&
   grep -q -- '--dry-run' "$OUT"; then
  ok "help prints usage/options"
else
  not_ok "help output incomplete" "$(cat "$OUT" "$ERR")"
fi
if run_expect 0 "-h exits 0" bash "$DRILL" -h; then
  ok "-h accepted as help"
else
  not_ok "-h rejected"
fi

# 2. option/usage errors
if run_expect 2 "unknown option rejected" bash "$DRILL" --bogus; then
  if grep -q 'unknown option' "$ERR"; then ok "unknown option message"; else not_ok "unknown option message" "$(cat "$ERR")"; fi
fi
if run_expect 2 "positional argument rejected" bash "$DRILL" extra; then
  ok "unexpected positional rejected"
fi

for opt in --unit --bin-dir --psql --healthcheck --data-dir --socket-dir --port \
           --os-user --db-user --db-name --memory-max --memory-high --alloc-mb \
           --timeout --evidence-dir; do
  if run_expect 2 "missing value for $opt" bash "$DRILL" "$opt"; then
    ok "$opt requires a value"
  fi
done

if run_drill 2 "invalid unit characters rejected" --check --unit 'bad/unit'; then
  if grep -q -- '--unit' "$ERR"; then ok "invalid unit diagnostic"; else not_ok "invalid unit diagnostic" "$(cat "$ERR")"; fi
fi
if run_drill 2 "port 0 rejected" --check --port 0; then ok "port lower bound"; fi
if run_drill 2 "port 70000 rejected" --check --port 70000; then ok "port upper bound"; fi
if run_drill 2 "non-numeric port rejected" --check --port nope; then ok "port numeric validation"; fi
if run_drill 2 "invalid memory-max rejected" --check --memory-max 12X; then ok "memory-max size validation"; fi
if run_drill 2 "invalid memory-high rejected" --check --memory-high nope; then ok "memory-high size validation"; fi
if run_drill 2 "memory-high < memory-max rejected" --check --memory-max 384M --memory-high 300M; then
  if grep -q 'memory-high must be >=' "$ERR"; then ok "memory-high >= memory-max diagnostic"; else not_ok "memory-high diagnostic" "$(cat "$ERR")"; fi
fi
if run_drill 2 "alloc-mb <= memory-max rejected" --check --memory-max 384M --alloc-mb 128; then
  if grep -q 'must be larger than --memory-max' "$ERR"; then ok "alloc-mb > memory-max diagnostic"; else not_ok "alloc check diagnostic" "$(cat "$ERR")"; fi
fi
if run_drill 2 "invalid alloc-mb rejected" --check --alloc-mb 0; then ok "alloc-mb positive validation"; fi
if run_drill 2 "invalid timeout rejected" --check --timeout 0; then ok "timeout positive validation"; fi
if run_drill 2 "data-dir root rejected" --check --data-dir /; then ok "data-dir / refused"; fi
if run_drill 2 "relative data-dir rejected" --check --data-dir relative/path; then ok "relative data-dir refused"; fi
if run_drill 2 "all stages skipped rejected" --check --skip-guard --skip-oom --skip-core; then ok "at least one stage required"; fi

# 3. missing/invalid tools
if run_expect 2 "missing bin dir rejected" bash "$DRILL" --check --bin-dir "$TMPROOT/nope" --psql "$ART/psql" --healthcheck "$TMPROOT/healthcheck.sh" --data-dir "$DATA"; then
  ok "missing bin-dir diagnostic"
fi
cp "$ART/postgres" "$TMPROOT/not-exec-postgres"
chmod 0644 "$TMPROOT/not-exec-postgres"
if run_expect 2 "non-executable postgres rejected" bash "$DRILL" --check --bin-dir "$TMPROOT" --psql "$ART/psql" --healthcheck "$TMPROOT/healthcheck.sh" --data-dir "$DATA"; then
  ok "non-executable postgres diagnostic"
fi
# bin dir without pg_checksums
mkdir -p "$TMPROOT/nochk"
cp "$ART/postgres" "$ART/psql" "$TMPROOT/nochk/"
chmod +x "$TMPROOT/nochk/postgres" "$TMPROOT/nochk/psql"
if run_expect 2 "missing pg_checksums rejected" bash "$DRILL" --check --bin-dir "$TMPROOT/nochk" --psql "$TMPROOT/nochk/psql" --healthcheck "$TMPROOT/healthcheck.sh" --data-dir "$DATA"; then
  ok "missing pg_checksums diagnostic"
fi
if run_expect 2 "missing healthcheck rejected" bash "$DRILL" --check --bin-dir "$ART" --psql "$ART/psql" --healthcheck "$TMPROOT/nope.sh" --data-dir "$DATA"; then
  ok "missing healthcheck diagnostic"
fi

# 4. valid --check plan (creates nothing)
rm -rf "$EVID"
if run_drill 0 "valid --check exits 0" --check; then
  ok "valid configuration check"
  for pat in \
    '^oom_coredump_drill.sh resolved configuration:' \
    '^  unit=pgrust.service$' \
    '^  memory_max=384M [(]402653184 bytes[)]$' \
    '^  memory_high=unset' \
    '^  alloc_mb=512 query_bytes=536870912$' \
    '^  stages=guard,oom_child,oom_group,core_checksum$' \
    '^check: OK$'; do
    if grep -Eq "$pat" "$OUT"; then ok "check output: $pat"; else not_ok "check output missing: $pat" "$(cat "$OUT")"; fi
  done
else
  not_ok "valid --check failed" "$(cat "$ERR")"
fi
if [ ! -e "$EVID" ]; then ok "--check did not create evidence dir"; else not_ok "--check created evidence dir"; fi

if run_drill 0 "--dry-run alias exits 0" --dry-run --memory-high 512M --memory-max 384M; then
  if grep -q '^  memory_high=512M (536870912 bytes)$' "$OUT"; then ok "memory-high reflected in plan"; else not_ok "memory-high plan output" "$(cat "$OUT")"; fi
else
  not_ok "--dry-run alias failed" "$(cat "$ERR")"
fi
if run_drill 0 "memory-high equal memory-max accepted" --check --memory-max 384M --memory-high 384M; then
  ok "memory-high == memory-max accepted"
fi
if run_drill 0 "skip flags update stages" --check --skip-guard --skip-core; then
  if grep -q '^  stages=oom_child,oom_group$' "$OUT"; then ok "skip-guard/skip-core stage plan"; else not_ok "skip stages output" "$(cat "$OUT")"; fi
fi
if run_drill 0 "skip-oom stage plan" --check --skip-oom; then
  if grep -q '^  stages=guard,core_checksum$' "$OUT"; then ok "skip-oom stage plan"; else not_ok "skip-oom plan" "$(cat "$OUT")"; fi
fi
if run_drill 0 "unit .service suffix accepted" --check --unit pgrust.service; then
  if grep -q '^  unit=pgrust.service$' "$OUT"; then ok "unit suffix normalized in plan"; else not_ok "unit suffix plan" "$(cat "$OUT")"; fi
else
  not_ok "unit .service suffix rejected" "$(cat "$ERR")"
fi
if run_drill 0 "os-user/db overrides accepted" --check --os-user postgres --db-user app --db-name appdb --port 55432; then
  ok "identity/port overrides accepted"
fi
if run_drill 0 "alloc-mb override accepted" --check --alloc-mb 1024; then
  if grep -q 'query_bytes=1073741824' "$OUT"; then ok "alloc-mb bytes in plan"; else not_ok "alloc-mb plan" "$(cat "$OUT")"; fi
fi
if [ ! -e "$EVID" ]; then ok "dry-runs created no evidence dir"; else not_ok "dry-run created evidence dir"; fi

# 5. static systemd unit fix contract (W184 OOMPolicy=continue)
if grep -Eq '^OOMPolicy=continue$' "$UNIT_FILE"; then
  ok "deploy/systemd/pgrust.service sets OOMPolicy=continue"
else
  not_ok "deploy/systemd/pgrust.service missing OOMPolicy=continue"
fi
if grep -q 'OOMPolicy' "$DRILL"; then
  ok "drill preflight requires OOMPolicy=continue"
else
  not_ok "drill does not check OOMPolicy=continue"
fi

printf 'test_oom_coredump_drill.sh: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
