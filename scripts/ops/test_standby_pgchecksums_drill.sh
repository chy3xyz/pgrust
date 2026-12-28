#!/usr/bin/env bash
# test_standby_pgchecksums_drill.sh - offline self-test for the W200 real
# stopped hot-standby pg_checksums drill (scripts/ops/standby_pgchecksums_drill.sh).
# No Docker or real pgrust artifact is required: stubs validate usage,
# preflight refusals, no-files-created --check, and the live drill's required
# safety markers (archive-recovery warning, mutating refusal, corrupt-WAL/
# heap/columnar negatives, WALGEN summary assertions).
set -uo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
drill="$here/standby_pgchecksums_drill.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1" >&2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/standby-pgchecksums-test.XXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

[ -x "$drill" ] || { printf 'FAIL: drill missing/non-executable: %s\n' "$drill" >&2; exit 1; }

expect_rc() {
    local want=$1 label=$2
    shift 2
    local out rc
    out=$("$@" 2>&1)
    rc=$?
    if [ "$rc" -eq "$want" ]; then
        ok "$label (rc=$rc)"
    else
        bad "$label (want rc=$want got rc=$rc): $out"
    fi
}

# --- stub artifact + official PG18 tools ----------------------------------
art="$tmp/art"
pgbin="$tmp/pgbin"
mkdir -p "$art/share" "$pgbin"
for b in initdb postgres; do
    cat > "$art/$b" <<'EOF'
#!/bin/sh
[ "$1" = "--version" ] && { echo "pgrust 0.4-beta (stub)"; exit 0; }
echo "stub $0 $*" >&2
exit 1
EOF
    chmod +x "$art/$b"
done
cat > "$art/pg_checksums" <<'EOF'
#!/bin/sh
case "${1:-}" in
    --help) echo "pg_checksums [OPTION]... [DATADIR]"; echo "  --wal-dir=DIR  bind WAL"; exit 0 ;;
    --version) echo "pg_checksums (PostgreSQL) 18.6 (pgrust stub)"; exit 0 ;;
    *) echo "stub pg_checksums $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$art/pg_checksums"
for b in psql pg_basebackup pg_verifybackup pg_controldata; do
    printf '#!/bin/sh\necho "%s (PostgreSQL) 18.7 (stub)"\n' "$b" > "$pgbin/$b"
    chmod +x "$pgbin/$b"
done

# --- usage / preflight refusals --------------------------------------------
expect_rc 0 "--help exits 0" bash "$drill" --help
expect_rc 2 "unknown option refused" bash "$drill" --no-such-option
expect_rc 1 "missing artifact-dir refused" bash "$drill" --check --work-dir "$tmp"
expect_rc 1 "--check missing official tool refused" bash "$drill" --check \
    --artifact-dir "$art" --pg-bin "$tmp/no-pg-bin" --work-dir "$tmp"

# Old pg_checksums without --wal-dir in --help is refused at preflight.
oldart="$tmp/art-old"
mkdir -p "$oldart/share"
cp "$art/initdb" "$art/postgres" "$oldart/"
cat > "$oldart/pg_checksums" <<'EOF'
#!/bin/sh
case "${1:-}" in
    --help) echo "pg_checksums [OPTION]... [DATADIR]"; exit 0 ;;
    --version) echo "pg_checksums (PostgreSQL) 18.6 (old stub)"; exit 0 ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$oldart/pg_checksums"
expect_rc 1 "pg_checksums without --wal-dir refused" bash "$drill" --check \
    --artifact-dir "$oldart" --pg-bin "$pgbin" --work-dir "$tmp"

# --- --check succeeds with stub and creates no files ------------------------
ev="$tmp/evidence-should-not-exist"
work="$tmp/work-should-not-exist"
mkdir -p "$work"
before=$(find "$tmp" | LC_ALL=C sort)
out=$(bash "$drill" --check --artifact-dir "$art" --pg-bin "$pgbin" --work-dir "$work" 2>&1)
rc=$?
after=$(find "$tmp" | LC_ALL=C sort)
if [ "$rc" -eq 0 ] && grep -q 'check OK' <<< "$out" \
   && grep -q 'sha256=' <<< "$out" && [ "$before" = "$after" ] && [ ! -e "$ev" ]; then
    ok "--check passes with stub, reports sha256, creates no files"
else
    bad "--check stub (rc=$rc, changed=$([ "$before" = "$after" ] && echo no || echo yes)): $out"
fi

# Live mode without --evidence-dir is refused before creating work dirs.
worklive="$tmp/work-live-refuse"
mkdir -p "$worklive"
before=$(find "$tmp" | LC_ALL=C sort)
expect_rc 1 "live missing --evidence-dir refused" bash "$drill" \
    --artifact-dir "$art" --pg-bin "$pgbin" --work-dir "$worklive"
after=$(find "$tmp" | LC_ALL=C sort)
if [ "$before" = "$after" ]; then
    ok "live refusal creates no files"
else
    bad "live refusal created files"
fi

# --- static safety markers in the drill script -----------------------------
missing=""
for marker in \
    'cluster is in archive recovery state' \
    'cluster must be shut down' \
    'invalid WAL page magic' \
    'Bad columnar WAL generations: 0' \
    'Bad checksums:  0' \
    'Bad columnar files: 0' \
    'Columnar WAL generations bound:' \
    'pg_basebackup' \
    'pg_verifybackup' \
    'standby.signal' \
    'pg_is_in_recovery' \
    'production_supported=false' \
    'synthetic_state_patch": false' \
    'read-only --check' \
    'immediate-mutating-refused' \
    'neg-corrupt-heap-page' \
    'neg-corrupt-columnar-part' \
    'neg-corrupt-wal-magic' \
    'neg-truncated-wal' \
    'neg-empty-waldir' \
    '--wal-dir' \
    'tree_hash'; do
    grep -qF -- "$marker" "$drill" || missing="$missing [$marker]"
done
if [ -z "$missing" ]; then
    ok "drill contains required real-standby/read-only/negative markers"
else
    bad "drill missing markers:$missing"
fi

printf 'standby-pgchecksums offline test: %d PASS, %d FAIL\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
