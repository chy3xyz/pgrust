#!/usr/bin/env bash
# Offline tests for scripts/ops/pitr_cadence.sh. Uses stub PostgreSQL 18
# binaries and synthetic backup_manifest/backup_label/WAL fixtures in temp
# dirs; exercises option validation, dry-run, basebackup discovery/manifest
# verification (official stub + built-in JSON/CRC32C helper), WAL archive
# naming/continuity/timeline/history/corruption negatives, age/RPO, reports,
# JSONL history append, and full PITR drill orchestration through the real
# pitr_drill.sh --offline path with stub tools (no server, Docker, or network).
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
CADENCE="$SCRIPT_DIR/pitr_cadence.sh"

usage() {
    cat <<'EOF'
Usage: test_pitr_cadence.sh [--help]

Run offline tests for scripts/ops/pitr_cadence.sh (stub PostgreSQL tools,
synthetic WAL/backup fixtures; no server, Docker, or network).
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2
    usage >&2
    exit 2
fi
if [ ! -f "$CADENCE" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$CADENCE" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: error: python3 is required to build fixtures and validate reports\n' "$SCRIPT_NAME" >&2
    exit 1
fi

unset PG_BIN PITR_CADENCE_BACKUP_DIR PITR_CADENCE_WAL_ARCHIVE_DIR
unset PITR_CADENCE_MODE PITR_CADENCE_MAX_AGE_SECONDS PITR_CADENCE_MAX_RPO_SECONDS
unset PITR_CADENCE_MAX_RTO_SECONDS PITR_CADENCE_MAX_WAL_SCAN PITR_CADENCE_WAL_SEGMENT_SIZE
unset PITR_CADENCE_PORT PITR_CADENCE_TIMEOUT PITR_CADENCE_ARCHIVE_WAIT PITR_CADENCE_NOW_EPOCH
unset STUB_VERIFYBACKUP_FAIL STUB_VERIFY_DELAY STUB_LEAK_TMP STUB_WALDUMP_FAIL_SEG
unset STUB_SQL_FAIL STUB_ITEMS_ROWS STUB_ITEMS_CHECKSUM STUB_POSTGRES_SLEEP

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-cadence-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM
umask 077

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUT=""
LAST_RC=0
FIXED_EPOCH=1798027200
NOW_EPOCH=$((FIXED_EPOCH + 120))
SEG2=000000010000000000000002
SEG3=000000010000000000000003
SEG4=000000010000000000000004
SEG_T2=000000020000000000000000

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s\n' "$1"
}

fail() {
    printf '%s: FAIL case=%s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >&2
    fi
    exit 1
}

run_cmd() {
    set +e
    LAST_OUT=$("$@" 2>&1)
    LAST_RC=$?
    set -e
}

expect_ok() {
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$1" "expected exit 0, got rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$1"
}

expect_fail_rc_substr() {
    local case_name=$1 want_rc=$2 needle=$3
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
    esac
    pass "$case_name"
}

assert_file_contains() {
    local case_name=$1 file=$2 needle=$3
    if [ ! -f "$file" ]; then
        fail "$case_name" "missing file: $file"
    fi
    if ! grep -Fq -- "$needle" "$file"; then
        fail "$case_name" "expected '$needle' in $file" "$(cat "$file" 2>/dev/null || true)"
    fi
}

assert_no_path() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            fail "$case_name" "unexpected path exists: $p"
        fi
    done
}

json_check() {
    local case_name=$1 report=$2 expr=$3
    if ! python3 - "$report" "$expr" <<'PY' >/dev/null 2>&1
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
expr = sys.argv[2]
if not eval(expr, {"__builtins__": {}, "len": len, "any": any, "int": int}, {"d": data}):  # noqa: S307 - test assertion
    raise SystemExit(1)
PY
    then
        fail "$case_name" "JSON assertion failed: $expr" "$(cat "$report" 2>/dev/null || true)"
    fi
}

assert_mode_600() {
    local case_name=$1 file=$2 mode
    mode=$(python3 - "$file" <<'PY'
import os, sys
print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))
PY
)
    if [ "$mode" != "600" ]; then
        fail "$case_name" "expected mode 600 for $file, got $mode"
    fi
}

# --- Fixture generator ------------------------------------------------------

MIG="$TMPROOT/mkfixture.py"
cat > "$MIG" <<'PY'
import calendar
import hashlib
import io
import json
import os
import sys
import tarfile
import time

_CRC_TABLE = []
for _i in range(256):
    _c = _i
    for _ in range(8):
        _c = (_c >> 1) ^ (0x82F63B78 if (_c & 1) else 0)
    _CRC_TABLE.append(_c)


def crc32c(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc = _CRC_TABLE[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return "%08x" % (crc ^ 0xFFFFFFFF)


def manifest_for(entries, timeline, start_lsn, end_lsn):
    parts = ['{ "PostgreSQL-Backup-Manifest-Version": 2,\n', '"Files": [\n']
    row = []
    for path, data in entries:
        row.append('{ "Path": "%s", "Size": %d, "Checksum-Algorithm": "CRC32C", "Checksum": "%s" }' % (path, len(data), crc32c(data)))
    parts.append(",\n".join(row))
    parts.append('\n],\n"WAL-Ranges": [\n')
    parts.append('{ "Timeline": %d, "Start-LSN": "%s", "End-LSN": "%s" }\n' % (timeline, start_lsn, end_lsn))
    parts.append("],\n")
    prefix = "".join(parts)
    checksum = hashlib.sha256(prefix.encode("utf-8")).hexdigest()
    return (prefix + '"Manifest-Checksum": "%s"}\n' % checksum).encode("utf-8")


def label_bytes(epoch, start_file, start_lsn):
    timeline = int(start_file[:8], 16)
    start_time = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(epoch))
    text = (
        "START WAL LOCATION: %s (file %s)\n"
        "CHECKPOINT LOCATION: %s\n"
        "BACKUP METHOD: streamed\n"
        "BACKUP FROM: primary\n"
        "START TIME: %s\n"
        "LABEL: pg_basebackup base backup\n"
        "START TIMELINE: %d\n"
    ) % (start_lsn, start_file, start_lsn, start_time, timeline)
    return text.encode("utf-8")


def cmd_plain(root, epoch, start_file, start_lsn, end_lsn, fmt):
    os.makedirs(root, exist_ok=True)
    timeline = int(start_file[:8], 16)
    files = [
        ("backup_label", label_bytes(epoch, start_file, start_lsn)),
        ("PG_VERSION", b"18\n"),
        ("data.txt", b"baseline data\n"),
    ]
    manifest = manifest_for(files, timeline, start_lsn, end_lsn)
    if fmt == "tar":
        tar_path = os.path.join(root, "base.tar")
        with tarfile.open(tar_path, "w") as tf:
            for path, data in files:
                info = tarfile.TarInfo(path)
                info.size = len(data)
                info.mtime = epoch
                tf.addfile(info, io.BytesIO(data))
        with open(os.path.join(root, "backup_manifest"), "wb") as fh:
            fh.write(manifest)
        os.utime(tar_path, (epoch, epoch))
        os.utime(os.path.join(root, "backup_manifest"), (epoch + 10, epoch + 10))
    else:
        for path, data in files:
            full = os.path.join(root, path)
            with open(full, "wb") as fh:
                fh.write(data)
            os.utime(full, (epoch, epoch))
        with open(os.path.join(root, "backup_manifest"), "wb") as fh:
            fh.write(manifest)
        os.utime(os.path.join(root, "backup_manifest"), (epoch + 10, epoch + 10))


def cmd_rebuild_manifest(root, epoch, start_file, start_lsn, end_lsn, fmt):
    timeline = int(start_file[:8], 16)
    files = []
    for name in ("backup_label", "PG_VERSION", "data.txt"):
        path = os.path.join(root, name)
        with open(path, "rb") as fh:
            files.append((name, fh.read()))
        os.utime(path, (epoch, epoch))
    manifest = manifest_for(files, timeline, start_lsn, end_lsn)
    with open(os.path.join(root, "backup_manifest"), "wb") as fh:
        fh.write(manifest)
    os.utime(os.path.join(root, "backup_manifest"), (epoch + 10, epoch + 10))


def cmd_mtime(path, epoch):
    epoch = int(epoch)
    if os.path.isdir(path):
        for name in sorted(os.listdir(path)):
            full = os.path.join(path, name)
            if os.path.isfile(full):
                os.utime(full, (epoch, epoch))
        os.utime(path, (epoch, epoch))
    else:
        os.utime(path, (epoch, epoch))


def cmd_setfile(path, text):
    with open(path, "wb") as fh:
        fh.write(text.encode("utf-8"))


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "plain":
        cmd_plain(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7])
    elif mode == "rebuild":
        cmd_rebuild_manifest(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7])
    elif mode == "mtime":
        cmd_mtime(sys.argv[2], sys.argv[3])
    elif mode == "setfile":
        cmd_setfile(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit("unknown mode")
PY

make_backup() {
    local dir=$1 fmt=${2:-plain} epoch=${3:-$FIXED_EPOCH} start_file=${4:-$SEG2} start_lsn=${5:-0/2000028} end_lsn=${6:-0/2000120}
    python3 "$MIG" plain "$dir" "$epoch" "$start_file" "$start_lsn" "$end_lsn" "$fmt"
}

make_wal() {
    local dir=$1 epoch=$2
    shift 2
    mkdir -p "$dir"
    local name
    for name in "$@"; do
        printf 'PGWAL-SEGMENT %s\n' "$name" > "$dir/$name"
    done
    python3 "$MIG" mtime "$dir" "$epoch"
}

set_mtime() {
    python3 "$MIG" mtime "$1" "$2"
}

# --- Stub PostgreSQL 18 tools ----------------------------------------------

PG_BIN="$TMPROOT/pgbin"
PG_BIN_NO_VB="$TMPROOT/pgbin-no-verifybackup"
PG_BIN_NO_WALDUMP="$TMPROOT/pgbin-no-waldump"
mkdir -p "$PG_BIN" "$PG_BIN_NO_VB" "$PG_BIN_NO_WALDUMP"

cat > "$TMPROOT/stub_pg_waldump" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_waldump (PostgreSQL) 18.7"
    exit 0
fi
dir=""
name=""
for a in "$@"; do
    case "$a" in
        --path=*) dir=${a#*=} ;;
        --quiet) ;;
        *) name=$a ;;
    esac
done
if [ -z "$dir" ] || [ -z "$name" ] || [ ! -f "$dir/$name" ]; then
    echo "pg_waldump: error: could not find WAL file $name" >&2
    exit 1
fi
if [ ! -s "$dir/$name" ]; then
    echo "pg_waldump: error: WAL file is empty: $name" >&2
    exit 1
fi
if head -c 64 "$dir/$name" | grep -q -e 'CORRUPT' -e 'TRUNCATED'; then
    echo "pg_waldump: error: invalid WAL record header/magic in $name (stub)" >&2
    exit 1
fi
if [ -n "${STUB_WALDUMP_FAIL_SEG:-}" ] && [ "$name" = "$STUB_WALDUMP_FAIL_SEG" ]; then
    echo "pg_waldump: error: simulated WAL decode failure in $name" >&2
    exit 1
fi
exit 0
EOF

cat > "$TMPROOT/stub_pg_verifybackup" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_verifybackup (PostgreSQL) 18.7"
    exit 0
fi
if [ "${STUB_VERIFYBACKUP_FAIL:-0}" = "1" ]; then
    echo "pg_verifybackup: error: simulated manifest verification failure" >&2
    exit 1
fi
if [ -n "${STUB_VERIFY_DELAY:-}" ]; then
    sleep "$STUB_VERIFY_DELAY"
fi
if [ "${STUB_LEAK_TMP:-0}" = "1" ]; then
    : > "${TMPDIR:-/tmp}/leftover-cadence-tmp"
fi
exit 0
EOF

cat > "$TMPROOT/stub_pg_common" <<'EOF'
#!/usr/bin/env bash
name=$(basename "$0")
if [ "${1:-}" = "--version" ]; then
    echo "$name (PostgreSQL) 18.7"
    exit 0
fi
if [ "$name" = "pg_basebackup" ]; then
    exit 0
fi
if [ "$name" = "postgres" ]; then
    trap 'exit 0' INT TERM
    sleep "${STUB_POSTGRES_SLEEP:-0.5}"
    exit 0
fi
if [ "$name" = "psql" ]; then
    sql=""
    prev=""
    for a in "$@"; do
        if [ "$prev" = "-c" ]; then
            sql=$a
        fi
        prev=$a
    done
    case "$sql" in
        *pg_is_in_recovery*)
            echo f
            exit 0
            ;;
        *"SELECT version()"*)
            echo "PostgreSQL 18.7 (stub)"
            exit 0
            ;;
        *pg_walfile_name*)
            echo "${STUB_WALFILE:-000000010000000000000003}"
            exit 0
            ;;
        *pg_current_wal_lsn*)
            echo "0/3000100"
            exit 0
            ;;
        *'FROM "public"."items"'*)
            case "$sql" in
                *"count(*)"*)
                    echo "${STUB_ITEMS_ROWS:-2}"
                    exit 0
                    ;;
                *"md5("*)
                    echo "${STUB_ITEMS_CHECKSUM:-0123456789abcdef0123456789abcdef}"
                    exit 0
                    ;;
            esac
            ;;
        *false*|*FALSE*)
            echo f
            exit 0
            ;;
    esac
    if [ -n "${STUB_SQL_FAIL:-}" ] && [[ "$sql" == *"$STUB_SQL_FAIL"* ]]; then
        echo "ERROR: simulated SQL failure" >&2
        exit 1
    fi
    echo t
    exit 0
fi
exit 1
EOF
chmod +x "$TMPROOT/stub_pg_waldump" "$TMPROOT/stub_pg_verifybackup" "$TMPROOT/stub_pg_common"

cp "$TMPROOT/stub_pg_waldump" "$PG_BIN/pg_waldump"
cp "$TMPROOT/stub_pg_verifybackup" "$PG_BIN/pg_verifybackup"
cp "$TMPROOT/stub_pg_common" "$PG_BIN/pg_basebackup"
cp "$TMPROOT/stub_pg_common" "$PG_BIN/psql"
cp "$TMPROOT/stub_pg_common" "$PG_BIN/postgres"
chmod +x "$PG_BIN"/*

cp "$TMPROOT/stub_pg_waldump" "$PG_BIN_NO_VB/pg_waldump"
chmod +x "$PG_BIN_NO_VB/pg_waldump"
cp "$TMPROOT/stub_pg_verifybackup" "$PG_BIN_NO_WALDUMP/pg_verifybackup"
chmod +x "$PG_BIN_NO_WALDUMP/pg_verifybackup"

# --- Standard fixture -------------------------------------------------------

BASE_ROOT="$TMPROOT/fixtures"
STD_BACKUP="$BASE_ROOT/backups/b1"
STD_WAL="$BASE_ROOT/wal-std"
make_backup "$STD_BACKUP" plain
make_wal "$STD_WAL" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"

# Helper to build an isolated backup+archive case under $TMPROOT/cases/NAME.
CASE_SEQ=0
new_case() {
    CASE_SEQ=$((CASE_SEQ + 1))
    CASE_DIR="$TMPROOT/cases/c$CASE_SEQ"
    mkdir -p "$CASE_DIR/backups"
    make_backup "$CASE_DIR/backups/b1" plain
    make_wal "$CASE_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
}

run_std() {
    run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$STD_WAL" \
        --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" "$@"
}

# --- Help / usage validation ------------------------------------------------

run_cmd bash "$CADENCE" --help
expect_ok help
case "$LAST_OUT" in
    *--backup-dir*--wal-archive-dir*--verify-only*--report-json*--history-file*) pass help-mentions-options ;;
    *) fail help-mentions-options "help output missing options" "$LAST_OUT" ;;
esac
run_cmd bash "$CADENCE" --bogus-flag
expect_fail_rc_substr unknown-option 2 "unknown option: --bogus-flag"
run_cmd bash "$CADENCE"
expect_fail_rc_substr missing-backup-dir 2 "missing --backup-dir"
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP"
expect_fail_rc_substr missing-wal-dir 2 "missing --wal-archive-dir"
run_std --max-age-seconds abc
expect_fail_rc_substr invalid-max-age 2 "--max-age-seconds must be"
run_std --max-rpo-seconds -1
expect_fail_rc_substr invalid-max-rpo 2 "--max-rpo-seconds must be"
run_std --max-rto-seconds x
expect_fail_rc_substr invalid-max-rto 2 "--max-rto-seconds must be"
run_std --max-wal-scan -2
expect_fail_rc_substr invalid-max-wal-scan 2 "--max-wal-scan must be"
run_std --wal-segment-size 12345
expect_fail_rc_substr invalid-wal-seg-size 2 "--wal-segment-size must"
run_std --port 5432
expect_fail_rc_substr invalid-port-5432 2 "must not be the default PostgreSQL port 5432"
run_std --port 99999
expect_fail_rc_substr invalid-port-range 2 "--port must be between"
run_std --target-time now
expect_fail_rc_substr target-time-now 2 "--target-time now is not allowed"
run_std --target-time "2026-12-23 12:00:00+00" --target-lsn 0/2000120
expect_fail_rc_substr target-time-lsn-exclusive 2 "mutually exclusive"
run_std --target-lsn not-an-lsn
expect_fail_rc_substr invalid-target-lsn 2 "--target-lsn must look like X/Y"
run_std --mode pgrust
expect_fail_rc_substr mode-pgrust-gated 2 "pgrust self-PITR is not"
run_std --mode bogus
expect_fail_rc_substr invalid-mode 2 "--mode must be native"
run_std --expect-rows badspec
expect_fail_rc_substr invalid-expect-rows-format 2 "--expect-rows expects TABLE=COUNT"
run_std --table public.t --expect-checksum public.t=xyz
expect_fail_rc_substr invalid-expect-checksum 2 "must be 32 hex"
run_std --table "bad table"
expect_fail_rc_substr invalid-table-name 2 "invalid --table name"
run_std --verify-sql ""
expect_fail_rc_substr empty-verify-sql 2 "requires a non-empty SQL"
run_std --timeout 0
expect_fail_rc_substr invalid-timeout 2 "--timeout must be a positive"
run_std --archive-wait 0
expect_fail_rc_substr invalid-archive-wait 2 "--archive-wait must be a positive"
run_std --now-epoch abc
expect_fail_rc_substr invalid-now-epoch 2 "--now-epoch must be"
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$STD_WAL" extra-arg
expect_fail_rc_substr unexpected-arg 2 "unexpected positional argument"

# --- Dry-run / check --------------------------------------------------------

DRY_JSON="$TMPROOT/dry.json"
DRY_HIST="$TMPROOT/dry.jsonl"
DRY_WORK="$TMPROOT/dry-work"
run_std --verify-only --dry-run --report-json "$DRY_JSON" --history-file "$DRY_HIST" --work-dir "$DRY_WORK"
expect_ok dry-run-verify-only
case "$LAST_OUT" in
    *PITR_CADENCE_PLAN_OK*mode=dry-run*) pass dry-run-verify-only-plan ;;
    *) fail dry-run-verify-only-plan "missing plan marker" "$LAST_OUT" ;;
esac
assert_no_path dry-run-verify-only-no-writes "$DRY_JSON" "$DRY_HIST" "$DRY_WORK"

run_std --dry-run --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_ok dry-run-full
case "$LAST_OUT" in
    *"would run pitr_drill.sh --offline"*) pass dry-run-full-plan ;;
    *) fail dry-run-full-plan "missing drill plan line" "$LAST_OUT" ;;
esac
assert_no_path dry-run-full-no-writes "$DRY_JSON"

run_std --verify-only --dry-run --now-epoch $((FIXED_EPOCH + 200000)) --report-json "$DRY_JSON"
expect_fail_rc_substr dry-run-stale-fails 1 "base backup is stale"
assert_no_path dry-run-stale-no-report "$DRY_JSON"

# --- Verification-only positive + reports/history --------------------------

REPORT_JSON="$TMPROOT/reports/r.json"
REPORT_MD="$TMPROOT/reports/r.md"
HISTORY="$TMPROOT/reports/history.jsonl"
run_std --verify-only --report-json "$REPORT_JSON" --report-markdown "$REPORT_MD" --history-file "$HISTORY"
expect_ok verify-only-pass
assert_file_contains verify-only-json-schema "$REPORT_JSON" '"schema": "pgrust-pitr-cadence-report-v1"'
assert_file_contains verify-only-debug "$REPORT_JSON" '"status": "PASS"'
assert_file_contains verify-only-mode "$REPORT_JSON" '"mode": "verify-only"'
assert_file_contains verify-only-manifest "$REPORT_JSON" '"manifest_verified_by": "pg_verifybackup"'
assert_file_contains verify-only-skipped "$REPORT_JSON" '"skipped_reason": "verify-only"'
assert_file_contains verify-only-md "$REPORT_MD" "# PITR cadence verification report"
assert_file_contains verify-only-md-status "$REPORT_MD" "- **Status:** PASS"
assert_file_contains verify-only-history "$HISTORY" '"schema":"pgrust-pitr-cadence-history-v1"'
assert_file_contains verify-only-history-status "$HISTORY" '"status":"PASS"'
assert_mode_600 verify-only-report-mode "$REPORT_JSON"
assert_mode_600 verify-only-md-mode "$REPORT_MD"
assert_mode_600 verify-only-history-mode "$HISTORY"
json_check verify-only-json-fields "$REPORT_JSON" 'd["schema"] == "pgrust-pitr-cadence-report-v1" and d["status"] == "PASS" and d["exit_code"] == 0 and d["basebackup"]["age_seconds"] == 120 and d["wal_archive"]["segment_count"] == 2 and d["wal_archive"]["rpo_seconds"] == 70 and d["wal_archive"]["rpo_ok"] is True and d["wal_archive"]["timelines"][0]["segments"] == 2 and d["wal_archive"]["segments_sha256"] and d["checks"]'

# Basebackup discovery: newest manifest mtime wins; direct dir also works.
CASE1="$TMPROOT/cases/discover"
mkdir -p "$CASE1/backups"
make_backup "$CASE1/backups/older" plain $((FIXED_EPOCH - 300))
make_backup "$CASE1/backups/newer" plain $((FIXED_EPOCH - 60))
python3 "$MIG" mtime "$CASE1/backups/older/backup_manifest" $((FIXED_EPOCH - 200))
python3 "$MIG" mtime "$CASE1/backups/newer/backup_manifest" $((FIXED_EPOCH + 10))
make_wal "$CASE1/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
DISCOVER_JSON="$TMPROOT/discover.json"
run_cmd bash "$CADENCE" --backup-dir "$CASE1/backups" --wal-archive-dir "$CASE1/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only --report-json "$DISCOVER_JSON"
expect_ok discover-newest
json_check discover-newest-dir "$DISCOVER_JSON" 'd["basebackup"]["dir"].endswith("/newer") and d["basebackup"]["start_time_utc"] == "2026-12-23 11:59:00 UTC"'
DIRECT_JSON="$TMPROOT/direct.json"
run_cmd bash "$CADENCE" --backup-dir "$CASE1/backups/older" --wal-archive-dir "$CASE1/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only --report-json "$DIRECT_JSON"
expect_ok discover-direct-dir
json_check discover-direct-dir-fields "$DIRECT_JSON" 'd["basebackup"]["dir"].endswith("/older") and d["basebackup"]["age_seconds"] == 420'

# --- Basebackup / archive validation negatives ------------------------------

CASE2="$TMPROOT/cases/no-sets"
mkdir -p "$CASE2/backups" "$CASE2/wal"
make_wal "$CASE2/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
run_cmd bash "$CADENCE" --backup-dir "$CASE2/backups" --wal-archive-dir "$CASE2/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr no-backup-set 1 "no pg_basebackup set"

run_cmd bash "$CADENCE" --backup-dir "$TMPROOT/no-such-backups" --wal-archive-dir "$STD_WAL" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr missing-backup-dir-fails 1 "backup directory does not exist"
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$TMPROOT/no-such-wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr missing-wal-dir-fails 1 "WAL archive directory does not exist"

new_case
rm "$CASE_DIR/backups/b1/backup_manifest"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr missing-backup-manifest 1 "no pg_basebackup set"

new_case
rm "$CASE_DIR/backups/b1/backup_label"
rm "$CASE_DIR/backups/b1/data.txt"
rm -rf "$CASE_DIR/backups/b1"
mkdir -p "$CASE_DIR/backups/b1"
printf 'not a backup\n' > "$CASE_DIR/backups/b1/backup_manifest"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr invalid-backup-format 1 "neither plain"

# Built-in manifest verifier (no pg_verifybackup available).
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$STD_WAL" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_ok builtin-manifest-pass

new_case
python3 "$MIG" setfile "$CASE_DIR/backups/b1/data.txt" "tampered data\n"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr builtin-manifest-tamper 1 "built-in manifest verification failed"

new_case
rm "$CASE_DIR/backups/b1/data.txt"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr builtin-manifest-missing-file 1 "missing file from manifest"

new_case
printf 'extra\n' > "$CASE_DIR/backups/b1/extra.txt"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr builtin-manifest-extra-file 1 "unexpected extra file not in manifest"

new_case
python3 - "$CASE_DIR/backups/b1/backup_manifest" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('"Manifest-Checksum": "', '"Manifest-Checksum": "0')
open(p, "w").write(s)
PY
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr builtin-manifest-checksum 1 "Manifest-Checksum"

new_case
printf '{ not json\n' > "$CASE_DIR/backups/b1/backup_manifest"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr builtin-manifest-malformed-json 1 "not valid JSON"

new_case
STUB_VERIFYBACKUP_FAIL=1 run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr official-verifybackup-fail 1 "pg_verifybackup failed"

# Stale/future age checks.
run_std --verify-only --now-epoch $((FIXED_EPOCH + 90000))
expect_fail_rc_substr stale-basebackup 1 "base backup is stale"
run_std --verify-only --now-epoch $((FIXED_EPOCH - 10))
expect_fail_rc_substr future-basebackup 1 "base backup START TIME is in the future"
run_std --verify-only --max-age-seconds 120 --max-rpo-seconds 70
expect_ok age-thresholds-boundary
run_std --verify-only --max-age-seconds 119
expect_fail_rc_substr age-threshold-exceeded 1 "base backup is stale"
run_std --verify-only --max-rpo-seconds 69
expect_fail_rc_substr rpo-threshold-exceeded 1 "newest archived WAL segment is stale"

# Tar-format basebackup (stub verifybackup) verify-only passes; built-in
# manifest verifier also supports tar member checksums when pg_verifybackup
# is unavailable.
TAR_BACKUP="$TMPROOT/tar-backup"
make_backup "$TAR_BACKUP" tar
TAR_WAL="$TMPROOT/tar-wal"
make_wal "$TAR_WAL" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
run_cmd bash "$CADENCE" --backup-dir "$TAR_BACKUP" --wal-archive-dir "$TAR_WAL" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_ok tar-backup-verify-only
run_cmd bash "$CADENCE" --backup-dir "$TAR_BACKUP" --wal-archive-dir "$TAR_WAL" --pg-bin "$PG_BIN_NO_VB" --now-epoch "$NOW_EPOCH" --verify-only
expect_ok tar-backup-builtin-manifest-pass

# Tablespace tar set is rejected closed.
TAR_TS="$TMPROOT/tar-tablespace"
make_backup "$TAR_TS" tar
cp "$TAR_TS/base.tar" "$TAR_TS/16385.tar"
run_cmd bash "$CADENCE" --backup-dir "$TAR_TS" --wal-archive-dir "$TAR_WAL" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr tar-tablespace-rejected 1 "tablespace tar"

# --- WAL archive validation negatives ---------------------------------------

# Empty WAL archive.
new_case
rm -f "$CASE_DIR/wal"/*
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-archive-empty 1 "no archived WAL segment"

# Zero-length segment.
new_case
: > "$CASE_DIR/wal/$SEG3"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-segment-zero 1 "zero-length WAL segment"

# Corrupt magic / decode failure.
new_case
printf 'CORRUPT-WAL\n' > "$CASE_DIR/wal/$SEG2"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-segment-corrupt 1 "pg_waldump rejected WAL segment"

# Truncated segment.
new_case
printf 'TRUNCATED-WAL\n' > "$CASE_DIR/wal/$SEG3"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-segment-truncated 1 "pg_waldump rejected WAL segment"

# Simulated pg_waldump failure.
new_case
STUB_WALDUMP_FAIL_SEG=$SEG3 run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-waldump-failure 1 "simulated WAL decode failure"

# .partial file rejected.
new_case
: > "$CASE_DIR/wal/${SEG3}.partial"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-partial-rejected 1 "partial/temp WAL archive file"

# Unrecognized file rejected.
new_case
printf 'junk\n' > "$CASE_DIR/wal/README"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-unexpected-file 1 "unrecognized file in WAL archive"

# Symlink rejection.
new_case
ln -s "$CASE_DIR/wal/$SEG2" "$CASE_DIR/wal/$SEG3.link"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-symlink-rejected 1 "symlink not allowed"

# Missing segment gap between start and max.
new_case
rm -f "$CASE_DIR/wal/$SEG3"
make_wal "$CASE_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG4"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-gap-detected 1 "missing WAL segment gap"

# Missing archive start segment.
new_case
rm -f "$CASE_DIR/wal/$SEG2"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-start-missing 1 "basebackup START WAL LOCATION segment is missing"

# Manifest WAL-Ranges end segment missing from archive.
new_case
make_backup "$CASE_DIR/backups/b1" plain "$FIXED_EPOCH" "$SEG2" "0/2000028" "0/5000028"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-range-end-missing 1 "manifest WAL-Ranges end segment missing"

# Multiple archive dirs: split segments pass; conflicting duplicate fails;
# identical duplicate passes with warning.
new_case
SPLIT_A="$TMPROOT/cases/split-a"
SPLIT_B="$TMPROOT/cases/split-b"
make_wal "$SPLIT_A" $((FIXED_EPOCH + 50)) "$SEG2"
make_wal "$SPLIT_B" $((FIXED_EPOCH + 50)) "$SEG3"
SPLIT_JSON="$TMPROOT/split.json"
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$SPLIT_A" --archive-dir "$SPLIT_B" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only --report-json "$SPLIT_JSON"
expect_ok wal-multiple-dirs-pass
json_check wal-multiple-dirs-fields "$SPLIT_JSON" 'd["wal_archive"]["segment_count"] == 2 and len(d["wal_archive"]["dirs"]) == 2'

CONFLICT_A="$TMPROOT/cases/conflict-a"
CONFLICT_B="$TMPROOT/cases/conflict-b"
make_wal "$CONFLICT_A" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
make_wal "$CONFLICT_B" $((FIXED_EPOCH + 50)) "$SEG2"
printf 'DIFFERENT BYTES\n' > "$CONFLICT_B/$SEG2"
set_mtime "$CONFLICT_B" $((FIXED_EPOCH + 50))
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$CONFLICT_A" --wal-archive-dir "$CONFLICT_B" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-duplicate-conflict 1 "duplicate WAL segment"

IDENTICAL_B="$TMPROOT/cases/identical-b"
make_wal "$IDENTICAL_B" $((FIXED_EPOCH + 50)) "$SEG2"
cp "$STD_WAL/$SEG2" "$IDENTICAL_B/$SEG2"
set_mtime "$IDENTICAL_B" $((FIXED_EPOCH + 50))
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$STD_WAL" --wal-archive-dir "$IDENTICAL_B" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_ok wal-duplicate-identical-warning
case "$LAST_OUT" in
    *warnings=1*) pass wal-duplicate-identical-warn-count ;;
    *) fail wal-duplicate-identical-warn-count "expected one warning" "$LAST_OUT" ;;
esac

# Future archive mtime fails closed.
new_case
set_mtime "$CASE_DIR/wal" $((FIXED_EPOCH + 500))
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-archive-future-mtime 1 "mtime is in the future"

# Bounded pg_waldump sampling: first + newest decoded, middle skipped, warning
# recorded, filename/continuity still validate every segment.
new_case
make_wal "$CASE_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3" "$SEG4"
BOUNDED_JSON="$TMPROOT/bounded.json"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only --max-wal-scan 1 --report-json "$BOUNDED_JSON"
expect_ok wal-bounded-scan-pass
json_check wal-bounded-scan-fields "$BOUNDED_JSON" 'd["wal_archive"]["wal_scan"]["checked"] == 2 and d["wal_archive"]["wal_scan"]["limit"] == 1 and len(d["warnings"]) == 1 and d["status"] == "PASS"'

# Timeline 2 requires 00000002.history; valid history passes; malformed fails.
new_case
make_wal "$CASE_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3" "$SEG_T2"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr timeline-history-missing 1 "missing timeline history file '00000002.history'"
printf '1\t0/4000000\tno recovery target specified\n' > "$CASE_DIR/wal/00000002.history"
set_mtime "$CASE_DIR/wal" $((FIXED_EPOCH + 50))
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_ok timeline-history-valid
printf 'garbage history\n' > "$CASE_DIR/wal/00000002.history"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr timeline-history-malformed 1 "malformed timeline history line"

# .backup label (including real <seg>.<lsn>.backup suffix) allowed; archive_status directory ignored.
new_case
printf 'START WAL LOCATION: 0/2000028\n' > "$CASE_DIR/wal/${SEG2}.00000028.backup"
mkdir -p "$CASE_DIR/wal/archive_status" "$CASE_DIR/wal/archive_status.tmp"
rmdir "$CASE_DIR/wal/archive_status.tmp"
set_mtime "$CASE_DIR/wal" $((FIXED_EPOCH + 50))
BACKUP_JSON="$TMPROOT/backup-label.json"
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-only --report-json "$BACKUP_JSON"
expect_ok wal-backup-label-and-status-dir
json_check wal-backup-label-field "$BACKUP_JSON" 'd["wal_archive"]["backup_label_files"] == ["000000010000000000000002.00000028.backup"]'

# Missing pg_waldump tool fails closed.
new_case
run_cmd bash "$CADENCE" --backup-dir "$CASE_DIR/backups" --wal-archive-dir "$CASE_DIR/wal" --pg-bin "$PG_BIN_NO_WALDUMP" --now-epoch "$NOW_EPOCH" --verify-only
expect_fail_rc_substr wal-tool-missing 1 "required pg_waldump"

# --- Full drill orchestration -----------------------------------------------

DRILL_DIR="$TMPROOT/drill"
mkdir -p "$DRILL_DIR"
make_backup "$DRILL_DIR/backups/b1" plain
make_wal "$DRILL_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
DRILL_JSON="$DRILL_DIR/report.json"
DRILL_MD="$DRILL_DIR/report.md"
DRILL_HIST="$DRILL_DIR/history.jsonl"
DRILL_WORK="$DRILL_DIR/work"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" \
    --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" \
    --work-dir "$DRILL_WORK" --report-json "$DRILL_JSON" --report-markdown "$DRILL_MD" --history-file "$DRILL_HIST"
expect_ok full-drill-pass
assert_file_contains full-drill-log-present "$DRILL_WORK/pitr_drill.log" "PITR_DRILL_OK"
if [ -n "$(find "$DRILL_WORK/tmp" -mindepth 1 -print 2>/dev/null)" ]; then
    fail full-drill-temp-clean "work tmp not clean" "$(find "$DRILL_WORK/tmp" -print)"
fi
pass full-drill-temp-clean
json_check full-drill-fields "$DRILL_JSON" 'd["status"] == "PASS" and d["mode"] == "full" and d["drill"]["requested"] is True and d["drill"]["performed"] is True and d["drill"]["verified"] is True and d["drill"]["target_mode"] == "time" and d["drill"]["rto_seconds"] is not None and d["drill"]["recovery_seconds"] is not None and d["drill"]["temp_clean"] is True and d["drill"]["log"].endswith("/work/pitr_drill.log")'
assert_file_contains full-drill-history "$DRILL_HIST" '"drill_performed":true'
assert_file_contains full-drill-md "$DRILL_MD" "| RTO / recovery seconds |"

# Explicit table/rows/checksum assertions pass; wrong expectation fails.
ROW_JSON="$DRILL_DIR/rows.json"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" \
    --table public.items --expect-rows public.items=2 \
    --expect-checksum public.items=0123456789abcdef0123456789abcdef \
    --report-json "$ROW_JSON"
expect_ok full-drill-table-assertions
json_check full-drill-explicit "$ROW_JSON" 'd["drill"]["verification_mode"] == "explicit" and d["drill"]["verified"] is True and d["drill"]["tables"] == ["public.items"]'
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" \
    --table public.items --expect-rows public.items=99
expect_fail_rc_substr full-drill-row-mismatch 1 "PITR_DRILL_OK"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" \
    --verify-sql "SELECT false"
expect_fail_rc_substr full-drill-verify-sql-false 1 "PITR_DRILL_OK"
STUB_SQL_FAIL=stubbed_error run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" \
    --verify-sql "SELECT stubbed_error"
expect_fail_rc_substr full-drill-sql-error 1 "PITR_DRILL_OK"

# Default target = latest-archived-WAL heuristic; LSN target mode.
LATEST_JSON="$DRILL_DIR/latest.json"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --verify-sql "SELECT true" \
    --report-json "$LATEST_JSON"
expect_ok full-drill-latest-default
json_check full-drill-latest-fields "$LATEST_JSON" 'd["drill"]["target_mode"] == "latest" and d["drill"]["target_time"] == "2026-12-23 12:00:51+00" and d["drill"]["verified"] is True'
LSN_JSON="$DRILL_DIR/lsn.json"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --recovery-target "0/3000120" \
    --verify-sql "SELECT true" --report-json "$LSN_JSON"
expect_ok full-drill-lsn-target
json_check full-drill-lsn-fields "$LSN_JSON" 'd["drill"]["target_mode"] == "lsn" and d["drill"]["target_lsn"] == "0/3000120" and d["drill"]["verified"] is True'

# Tar-format base backup extracted for disposable drill.
TAR_DRILL_DIR="$TMPROOT/drill-tar"
mkdir -p "$TAR_DRILL_DIR/backups"
make_backup "$TAR_DRILL_DIR/backups/b1" tar
make_wal "$TAR_DRILL_DIR/wal" $((FIXED_EPOCH + 50)) "$SEG2" "$SEG3"
run_cmd bash "$CADENCE" --backup-dir "$TAR_DRILL_DIR/backups" --wal-archive-dir "$TAR_DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_ok full-drill-tar-basebackup

# Multiple archive dirs union staged for drill.
UNION_DRILL="$TMPROOT/drill-union"
mkdir -p "$UNION_DRILL"
run_cmd bash "$CADENCE" --backup-dir "$STD_BACKUP" --wal-archive-dir "$SPLIT_A" --wal-archive-dir "$SPLIT_B" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_ok full-drill-union-archive

# Auto-created work dir is removed after full drill unless --keep-work.
AUTO_TMP="$TMPROOT/autowork"
mkdir -p "$AUTO_TMP"
TMPDIR="$AUTO_TMP" run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_ok full-drill-auto-work-cleanup
if [ -n "$(find "$AUTO_TMP" -mindepth 1 -print 2>/dev/null)" ]; then
    fail full-drill-auto-work-cleanup-fs "auto work dir not removed" "$(find "$AUTO_TMP" -print)"
fi
pass full-drill-auto-work-cleanup-fs
TMPDIR="$AUTO_TMP" run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" --keep-work
expect_ok full-drill-keep-work
if [ -z "$(find "$AUTO_TMP" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null)" ]; then
    fail full-drill-keep-work-fs "expected kept work dir" "$(find "$AUTO_TMP" -print)"
fi
pass full-drill-keep-work-fs

# Explicit --work-dir must be empty.
mkdir -p "$TMPROOT/nonempty-work"
printf 'x\n' > "$TMPROOT/nonempty-work/file"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" \
    --work-dir "$TMPROOT/nonempty-work"
expect_fail_rc_substr work-dir-nonempty 1 "explicit --work-dir must be empty"

# Drill failure writes FAIL report/history and exits 1.
FAIL_JSON="$DRILL_DIR/fail.json"
FAIL_HIST="$DRILL_DIR/fail-history.jsonl"
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" \
    --work-dir "$DRILL_DIR/work-fail" --report-json "$FAIL_JSON" --history-file "$FAIL_HIST"
expect_ok full-drill-fail-case-setup
# Reuse a fresh work dir for the actual failing case (previous work dir is kept).
rm -rf "$DRILL_DIR/work-fail" "$FAIL_JSON" "$FAIL_HIST"
STUB_SQL_FAIL=stubbed_fail run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT stubbed_fail" \
    --work-dir "$DRILL_DIR/work-fail" --report-json "$FAIL_JSON" --history-file "$FAIL_HIST"
expect_fail_rc_substr full-drill-fail-report 1 "PITR_DRILL_OK"
json_check full-drill-fail-fields "$FAIL_JSON" 'd["status"] == "FAIL" and d["exit_code"] == 1 and d["drill"]["performed"] is True and d["drill"]["verified"] is False and d["errors"]'
assert_file_contains full-drill-fail-history "$FAIL_HIST" '"status":"FAIL"'

# RTO budget failure using a delayed pg_verifybackup stub.
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_ok rto-budget-baseline
# Force >=1s drill duration and a 0s RTO budget.
STUB_VERIFY_DELAY=1.2 run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" --max-rto-seconds 0
expect_fail_rc_substr rto-budget-exceeded 1 "PITR drill RTO"

# Disposable temp leak detection (pg_verifybackup stub drops a file in TMPDIR).
STUB_LEAK_TMP=1 run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true"
expect_fail_rc_substr drill-temp-leak-detected 1 "left disposable target temp files"

# Precheck failure skips drill and exits 1.
run_cmd bash "$CADENCE" --backup-dir "$DRILL_DIR/backups" --wal-archive-dir "$DRILL_DIR/wal" \
    --pg-bin "$PG_BIN" --now-epoch "$NOW_EPOCH" --target-time "2026-12-23 12:00:30+00" --verify-sql "SELECT true" --now-epoch $((FIXED_EPOCH + 90000))
expect_fail_rc_substr drill-precheck-fail 1 "PITR drill not run because precheck"

# --- History append preservation and aliases --------------------------------

HIST_PRESERVE="$TMPROOT/history-preserve.jsonl"
printf '%s\n' '{"schema":"pre-existing","note":"preserve-me"}' > "$HIST_PRESERVE"
run_std --verify-only --history "$HIST_PRESERVE"
expect_ok history-first-append
# Append legacy line without trailing newline, then append again; all lines intact.
printf '%s' '{"schema":"no-newline-legacy"}' >> "$HIST_PRESERVE"
run_std --verify-only --history-file "$HIST_PRESERVE"
expect_ok history-second-append
if ! python3 - "$HIST_PRESERVE" <<'PY'
import json, sys

raw = open(sys.argv[1], "r", encoding="utf-8").read()
lines = [ln for ln in raw.splitlines() if ln.strip()]
assert len(lines) == 4, lines
assert lines[0] == '{"schema":"pre-existing","note":"preserve-me"}'
assert lines[2] == '{"schema":"no-newline-legacy"}'
recs = [json.loads(lines[0]), json.loads(lines[1]), json.loads(lines[3])]
assert recs[1]["schema"] == "pgrust-pitr-cadence-history-v1" and recs[1]["status"] == "PASS"
assert recs[2]["schema"] == "pgrust-pitr-cadence-history-v1" and recs[2]["status"] == "PASS"
PY
then
    fail history-preserve-lines "history lines not preserved/valid" "$(cat "$HIST_PRESERVE")"
fi
pass history-preserve-lines
assert_mode_600 history-preserve-mode "$HIST_PRESERVE"

OUT_MD="$TMPROOT/alias-output.md"
run_std --verify-only --output "$OUT_MD"
expect_ok output-alias-markdown
assert_file_contains output-alias-content "$OUT_MD" "# PITR cadence verification report"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
exit 0
