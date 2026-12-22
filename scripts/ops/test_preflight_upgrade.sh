#!/usr/bin/env bash
# Offline tests for scripts/ops/preflight_upgrade.sh PGRUST_FORMAT checks.
# Builds synthetic PG18-shaped data directories and stub version-only binaries
# so no server, network, or real cluster is required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
ROOT_DIR=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
PREFLIGHT="$SCRIPT_DIR/preflight_upgrade.sh"
SHARE_DIR="$ROOT_DIR/crates/bin/initdb/share"

if ! command -v python3 >/dev/null 2>&1; then
    echo "$SCRIPT_NAME: python3 is required for JSON/control-file fixtures" >&2
    exit 77
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-preflight-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PGRUST_BIN="$TMPROOT/pgrustbin"
PG_BIN="$TMPROOT/pgbin"
mkdir -p "$PGRUST_BIN" "$PG_BIN"

cat > "$PGRUST_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)" ;;
    -V) echo "postgres (PostgreSQL) 18.6" ;;
    *) exit 1 ;;
esac
EOF
cat > "$PGRUST_BIN/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "initdb (pgrust) 18.6"; exit 0; fi
exit 1
EOF
for tool in pg_dump pg_restore psql pg_dumpall; do
    cat > "$PG_BIN/$tool" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "$tool (PostgreSQL) 18.6"; exit 0; fi
exit 1
EOF
done
chmod +x "$PGRUST_BIN/postgres" "$PGRUST_BIN/initdb" \
    "$PG_BIN/pg_dump" "$PG_BIN/pg_restore" "$PG_BIN/psql" "$PG_BIN/pg_dumpall"

make_datadir() {
    local dir=$1
    mkdir -p "$dir/base" "$dir/pg_wal" "$dir/global"
    printf '18\n' > "$dir/PG_VERSION"
    chmod 700 "$dir"
    python3 - "$dir/global/pg_control" <<'PY'
import struct
import sys

buf = bytearray(8192)
struct.pack_into('<Q', buf, 0, 123456789)
struct.pack_into('<I', buf, 8, 1800)
struct.pack_into('<I', buf, 12, 202506291)
struct.pack_into('<I', buf, 16, 1)
struct.pack_into('<I', buf, 172, 1)
struct.pack_into('<I', buf, 204, 8)
struct.pack_into('<I', buf, 216, 8192)
struct.pack_into('<I', buf, 228, 16777216)
buf[248] = 1
struct.pack_into('<I', buf, 252, 1)
with open(sys.argv[1], 'wb') as f:
    f.write(buf)
PY
}

write_valid_marker() {
    local path=$1
    cat > "$path" <<'EOF'
marker_version=1
pgrust_format_version=1
pg_compat_version=18.6
pg_control_version=1800
catalog_version_no=202506291
xlog_page_magic=0xD118
pgrc_format_version=1
EOF
    chmod 600 "$path"
}

run_case() {
    local name=$1 check_status=$2 marker_status=$3 expected_exit=$4
    local dir="$TMPROOT/$name.datadir"
    local out="$TMPROOT/$name.json"
    local err="$TMPROOT/$name.err"
    local rc

    set +e
    "$PREFLIGHT" \
        --data-dir "$dir" \
        --pgrust-bin "$PGRUST_BIN" \
        --pg-bin "$PG_BIN" \
        --share-dir "$SHARE_DIR" \
        --offline --min-free-mb 0 --json > "$out" 2> "$err"
    rc=$?
    set -e
    if [ "$rc" -ne "$expected_exit" ]; then
        echo "$SCRIPT_NAME: FAIL case=$name exit=$rc expected=$expected_exit" >&2
        cat "$err" >&2
        cat "$out" >&2
        exit 1
    fi
    python3 - "$out" "$name" "$check_status" "$marker_status" <<'PY'
import json
import sys

path, name, check_status, marker_status = sys.argv[1:5]
with open(path, encoding='utf-8') as f:
    data = json.load(f)
checks = [c for c in data["checks"] if c["id"] == "datadir.pgrust_format"]
if len(checks) != 1:
    raise SystemExit(f"{name}: expected one datadir.pgrust_format check, got {checks}")
if checks[0]["status"] != check_status:
    raise SystemExit(
        f"{name}: check status {checks[0]['status']!r} != {check_status!r}: {checks[0]}"
    )
meta_status = data["metadata"].get("pgrust_format_status")
if meta_status != marker_status:
    raise SystemExit(
        f"{name}: metadata pgrust_format_status {meta_status!r} != {marker_status!r}"
    )
if marker_status == "valid" and "pgrust_format_version=1" not in checks[0]["detail"]:
    raise SystemExit(f"{name}: valid detail missing tuple: {checks[0]['detail']}")
PY
    printf 'PASS case=%s check=%s marker=%s exit=%s\n' \
        "$name" "$check_status" "$marker_status" "$rc"
}

make_datadir "$TMPROOT/valid.datadir"
write_valid_marker "$TMPROOT/valid.datadir/PGRUST_FORMAT"
run_case valid PASS valid 0

make_datadir "$TMPROOT/legacy-absent.datadir"
run_case legacy-absent WARN legacy-absent 0

make_datadir "$TMPROOT/malformed.datadir"
printf 'not-a-marker\n' > "$TMPROOT/malformed.datadir/PGRUST_FORMAT"
run_case malformed FAIL invalid 1

make_datadir "$TMPROOT/newer.datadir"
write_valid_marker "$TMPROOT/newer.datadir/PGRUST_FORMAT"
sed 's/^pgrust_format_version=1$/pgrust_format_version=2/' \
    "$TMPROOT/newer.datadir/PGRUST_FORMAT" > "$TMPROOT/newer.tmp"
mv "$TMPROOT/newer.tmp" "$TMPROOT/newer.datadir/PGRUST_FORMAT"
run_case newer FAIL incompatible 1

make_datadir "$TMPROOT/mismatch.datadir"
write_valid_marker "$TMPROOT/mismatch.datadir/PGRUST_FORMAT"
sed 's/^catalog_version_no=202506291$/catalog_version_no=202506292/' \
    "$TMPROOT/mismatch.datadir/PGRUST_FORMAT" > "$TMPROOT/mismatch.tmp"
mv "$TMPROOT/mismatch.tmp" "$TMPROOT/mismatch.datadir/PGRUST_FORMAT"
run_case mismatch FAIL incompatible 1

make_datadir "$TMPROOT/duplicate.datadir"
write_valid_marker "$TMPROOT/duplicate.datadir/PGRUST_FORMAT"
printf 'pg_compat_version=18.6\n' >> "$TMPROOT/duplicate.datadir/PGRUST_FORMAT"
run_case duplicate FAIL invalid 1

make_datadir "$TMPROOT/unknown.datadir"
write_valid_marker "$TMPROOT/unknown.datadir/PGRUST_FORMAT"
printf 'future_field=1\n' >> "$TMPROOT/unknown.datadir/PGRUST_FORMAT"
run_case unknown FAIL invalid 1

echo "$SCRIPT_NAME: all preflight PGRUST_FORMAT tests passed (7 cases)"
