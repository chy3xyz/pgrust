#!/usr/bin/env bash
# shellcheck disable=SC2329
# test_powerloss_nbd_drill.sh - offline self-test for the W192/W199 NBD
# volatile-cache power-loss drill (scripts/ops/powerloss_nbd_drill.sh +
# scripts/ops/nbd_powerloss_server.py). No root, kernel NBD device, Docker,
# or real pgrust artifact is required:
#   - drill usage refusals (exit 2): unknown option, --port 5432, --port
#     below 1024, --timeout 0, --only with an unknown scenario
#   - drill --check with a stub artifact passes and creates no files; a
#     pg_checksums stub without --wal-dir is refused; --check reports the
#     W194 fixed-binary zero-WAL-segment requirement
#   - static regression guards: W192 delete-the-zero-segment workaround is
#     gone, and retained-zero-segment skip diagnostic/count plus corrupt-WAL
#     negative-control assertions are present
#   - drill live mode refuses on a non-root/non-Linux host before creating
#     any run/evidence/output files (exit 1)
#   - NBD server Store semantics in-process: write-then-read overlay,
#     FLUSH persists, FUA persists, crash drop discards pending, crash
#     reorder persists pending in reverse order, crash tear persists a
#     torn 4 KiB page (first 1024 bytes of the torn page kept)
# Prints PASS/FAIL per case; exit 0 only if every case passes.
set -uo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
drill="$here/powerloss_nbd_drill.sh"
server_py="$here/nbd_powerloss_server.py"
pass=0
fail=0

ok() {
    pass=$((pass + 1))
    printf 'PASS: %s\n' "$1"
}
bad() {
    fail=$((fail + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/powerloss-nbd-test.XXXXXX")
cleanup() {
    rm -rf -- "$tmp"
}
trap cleanup EXIT

[ -x "$drill" ] || { printf 'FAIL: drill missing/non-executable: %s\n' "$drill" >&2; exit 1; }
[ -f "$server_py" ] || { printf 'FAIL: NBD server missing: %s\n' "$server_py" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { printf 'FAIL: python3 required for NBD server tests\n' >&2; exit 1; }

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

# --- usage refusals ---------------------------------------------------------
expect_rc 0 "--help exits 0" bash "$drill" --help
expect_rc 2 "unknown option refused" bash "$drill" --no-such-option
expect_rc 2 "port 5432 refused" bash "$drill" --port 5432
expect_rc 2 "port below 1024 refused" bash "$drill" --port 80
expect_rc 2 "non-numeric port refused" bash "$drill" --port abc
expect_rc 2 "timeout 0 refused" bash "$drill" --timeout 0
expect_rc 2 "--only unknown scenario refused" bash "$drill" --only bogus
expect_rc 2 "--only missing value refused" bash "$drill" --only
expect_rc 1 "--check missing artifact dir refused" bash "$drill" --check --artifact-dir "$tmp/no-such-art"

# --- stub artifact: --check passes, creates nothing; live refuses ----------
art="$tmp/art"
mkdir -p "$art/share"
cat > "$art/postgres" <<'EOF'
#!/bin/sh
echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)"
EOF
cat > "$art/pg_checksums" <<'EOF'
#!/bin/sh
case "${1:-}" in
    --help) echo "usage: pg_checksums --check --wal-dir DIR -D DIR" ;;
    *) echo "pg_checksums (PostgreSQL) 18.6 (pgrust)" ;;
esac
EOF
for b in initdb psql; do
    printf '#!/bin/sh\necho stub\n' > "$art/$b"
done
chmod +x "$art/postgres" "$art/pg_checksums" "$art/initdb" "$art/psql"

before=$(find "$tmp" -type f | sort)
expect_rc 0 "--check with stub artifact passes" \
    bash "$drill" --check --artifact-dir "$art" --work-dir "$tmp" \
    --evidence-dir "$tmp/evidence" --json-report "$tmp/report.json" \
    --only powercut-drop-uncommitted
after=$(find "$tmp" -type f | sort)
if [ "$before" = "$after" ] && [ ! -e "$tmp/evidence" ] && [ ! -e "$tmp/report.json" ]; then
    ok "--check created no evidence/report files"
else
    bad "--check created files: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true)"
fi

art_nowal="$tmp/art-nowal"
mkdir -p "$art_nowal/share"
for b in postgres initdb psql; do
    cp "$art/$b" "$art_nowal/$b"
done
cat > "$art_nowal/pg_checksums" <<'EOF'
#!/bin/sh
case "${1:-}" in
    --help) echo "usage: pg_checksums --check -D DIR" ;;
    *) echo "pg_checksums (PostgreSQL) 18.6 (pgrust)" ;;
esac
EOF
chmod +x "$art_nowal/pg_checksums"
expect_rc 1 "pg_checksums without --wal-dir refused" \
    bash "$drill" --check --artifact-dir "$art_nowal" --work-dir "$tmp" \
    --only powercut-drop-uncommitted

check_out=$(bash "$drill" --check --artifact-dir "$art" --work-dir "$tmp" \
    --only powercut-drop-uncommitted 2>&1)
check_rc=$?
if [ "$check_rc" -eq 0 ] && grep -q 'W194 fixed binary' <<< "$check_out"; then
    ok "--check reports W194 fixed-binary zero-WAL requirement"
else
    bad "--check did not report W194 fixed-binary requirement (rc=$check_rc): $check_out"
fi

if ! grep -q 'removed_future_zero_segments\|os\.remove' "$drill"; then
    ok "drill contains no delete-the-zero-WAL-segment workaround"
else
    bad "drill still contains zero-future-WAL deletion workaround"
fi

missing_markers=""
for marker in 'Columnar WAL zero segments skipped' 'skipped all-zero WAL segment' 'all_zero_trailing_future' 'invalid WAL page magic' 'checksums-corrupt-wal'; do
    if ! grep -qF "$marker" "$drill"; then
        missing_markers="$missing_markers $marker"
    fi
done
if [ -z "$missing_markers" ]; then
    ok "drill asserts retained zero-segment skips/count and corrupt-WAL negative"
else
    bad "drill missing fixed-pg_checksums markers:$missing_markers"
fi

if [ "$(id -u)" -ne 0 ] && [ "$(uname -s)" != "Linux" ]; then
    expect_rc 1 "live mode refuses non-root non-Linux host" \
        bash "$drill" --artifact-dir "$art" --work-dir "$tmp" \
        --evidence-dir "$tmp/evidence-live" --json-report "$tmp/report-live.json"
    if [ ! -e "$tmp/evidence-live" ] && [ ! -e "$tmp/report-live.json" ]; then
        ok "live refusal created no evidence/report files"
    else
        bad "live refusal created evidence/report files"
    fi
else
    printf 'SKIP: live-refusal case (root/Linux host; refusal not applicable)\n'
fi

# --- NBD server Store semantics (in-process, no kernel device) --------------
python3 - "$server_py" "$tmp" <<'PY'
import importlib.util, json, os, sys
server_py, tmp = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("nbd_powerloss_server", server_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
failures = []

def check(label, cond, detail=""):
    if cond:
        print("PASS: %s" % label)
    else:
        failures.append(label)
        print("FAIL: %s %s" % (label, detail))

def make(name, mode, size=1 << 20):
    backing = os.path.join(tmp, name)
    with open(backing, "wb") as fh:
        fh.write(b"\0" * size)
    return mod.Store(backing, size, mode, None), backing

def backing_bytes(path, off, n):
    with open(path, "rb") as fh:
        fh.seek(off)
        return fh.read(n)

# write/read overlay + flush persists
st, path = make("flush.img", "drop")
check("write returns 0", st.write(0, b"hello-world", False) == 0)
check("read overlays pending write", st.read(0, 11) == b"hello-world")
check("pending not in backing before flush", backing_bytes(path, 0, 11) == b"\0" * 11)
check("flush returns 0", st.flush() == 0)
check("flush persists to backing", backing_bytes(path, 0, 11) == b"hello-world")
check("store stats count flush", st.stats["flush"] == 1 and st.stats["flush_while_pending"] == 1)

# FUA persists immediately
check("fua write returns 0", st.write(100, b"FUA!", True) == 0)
check("fua persists to backing", backing_bytes(path, 100, 4) == b"FUA!")
check("store stats count fua", st.stats["fua"] == 1)

# crash drop discards pending, keeps flushed
st.write(200, b"PENDING!", False)
st.apply_crash()
check("drop crash discards pending write", backing_bytes(path, 200, 8) == b"\0" * 8)
check("drop crash keeps flushed write", backing_bytes(path, 0, 11) == b"hello-world")
check("drop stats pending/dropped bytes", st.stats["pending_bytes_at_crash"] == 8 and st.stats["dropped_bytes_on_crash"] == 8, str(st.stats))

# crash reorder persists pending in reverse order (later write wins per-byte
# only if it lands last; reversed order means earlier-arriving write lands
# last and wins on overlap)
st, path = make("reorder.img", "reorder")
st.write(0, b"AAAA", False)
st.write(2, b"BB", False)
st.apply_crash()
check("reorder crash persists reversed (first write wins overlap)", backing_bytes(path, 0, 4) == b"AAAA", repr(backing_bytes(path, 0, 4)))
check("reorder stats persisted bytes", st.stats["persisted_bytes_on_crash"] == 6 and st.stats["dropped_bytes_on_crash"] == 0)

# crash tear: newest pending write torn in its last 4 KiB page (first
# 1024 bytes of that page kept, remaining 3072 dropped), others persisted
# in reverse order
st, path = make("tear.img", "tear")
st.write(8192, b"older!", False)
big = b"T" * 8192
st.write(0, big, False)
st.apply_crash()
torn = backing_bytes(path, 0, 8192)
check("tear keeps bytes before torn page", torn[:4096] == b"T" * 4096)
check("tear keeps first 1024B of torn page", torn[4096:5120] == b"T" * 1024)
check("tear drops rest of torn page", torn[5120:] == b"\0" * (8192 - 5120))
check("tear persists older write", backing_bytes(path, 8192, 6) == b"older!")
check("tear stats torn bytes", st.stats["torn_writes"] == 1 and st.stats["torn_bytes"] == 3072, str(st.stats))

if failures:
    print("FAIL: %d NBD server checks failed" % len(failures))
    sys.exit(1)
print("PASS: all NBD server Store checks")
PY
rc=$?
if [ "$rc" -eq 0 ]; then
    ok "NBD server Store semantics (overlay/flush/FUA/drop/reorder/tear)"
else
    bad "NBD server Store semantics"
fi

printf 'powerloss-nbd offline test: %d PASS, %d FAIL\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
