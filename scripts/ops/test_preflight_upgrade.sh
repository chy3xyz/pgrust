#!/usr/bin/env bash
# Offline tests for scripts/ops/preflight_upgrade.sh PGRUST_FORMAT and
# control-file CRC checks. Builds synthetic PG18-shaped data directories and
# stub version-only binaries so no server, network, or real cluster is
# required.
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
PGRUST_BIN_NOTOOL="$TMPROOT/pgrustbin-notool"
PG_BIN_NOTOOL="$TMPROOT/pgbin-notool"
mkdir -p "$PGRUST_BIN" "$PG_BIN" "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL"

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
cat > "$PGRUST_BIN/pg_controldata" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ] || [ "${1:-}" = "-V" ]; then
    echo "pg_controldata (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-?" ]; then
    echo "pg_controldata displays control information of a PostgreSQL database cluster."
    exit 0
fi
dir=""
if [ "${1:-}" = "-D" ]; then
    dir="${2:-}"
else
    dir="${1:-}"
fi
if [ -z "$dir" ]; then
    echo "pg_controldata: error: no data directory specified" >&2
    exit 1
fi
python3 - "$dir/global/pg_control" <<'PY'
import struct
import sys

path = sys.argv[1]
try:
    with open(path, 'rb') as f:
        data = f.read(296)
except OSError as exc:
    print(f'pg_controldata: error: could not open file "{path}": {exc}', file=sys.stderr)
    raise SystemExit(1)
if len(data) < 296:
    print(f'pg_controldata: error: could not read file "{path}": read {len(data)} of 296', file=sys.stderr)
    raise SystemExit(1)

def crc32c(buf):
    crc = 0xFFFFFFFF
    for b in buf:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF

computed = crc32c(data[:292])
stored = struct.unpack_from('<I', data, 292)[0]
if computed != stored:
    print('pg_controldata: warning: calculated CRC checksum does not match value stored in control file', file=sys.stderr)
print('pg_control version number:            1800')
PY
EOF
cat > "$PGRUST_BIN/pg_checksums" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ] || [ "${1:-}" = "-V" ]; then
    echo "pg_checksums (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-?" ]; then
    echo "pg_checksums verifies or enables/disables data checksums."
    exit 0
fi
exit 1
EOF
cat > "$PGRUST_BIN/pg_waldump" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ] || [ "${1:-}" = "-V" ]; then
    echo "pg_waldump (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-?" ]; then
    echo "pg_waldump decodes and displays WAL records."
    exit 0
fi
exit 1
EOF
chmod +x "$PGRUST_BIN/postgres" "$PGRUST_BIN/initdb" "$PGRUST_BIN/pg_controldata" \
    "$PGRUST_BIN/pg_checksums" "$PGRUST_BIN/pg_waldump" \
    "$PG_BIN/pg_dump" "$PG_BIN/pg_restore" "$PG_BIN/psql" "$PG_BIN/pg_dumpall"
cp "$PGRUST_BIN/postgres" "$PGRUST_BIN/initdb" "$PGRUST_BIN_NOTOOL/"
cp "$PG_BIN/pg_dump" "$PG_BIN/pg_restore" "$PG_BIN/psql" "$PG_BIN/pg_dumpall" "$PG_BIN_NOTOOL/"

make_datadir() {
    local dir=$1
    local checksum_version=${2:-1}
    mkdir -p "$dir/base" "$dir/pg_wal" "$dir/global"
    printf '18\n' > "$dir/PG_VERSION"
    chmod 700 "$dir"
    python3 - "$dir/global/pg_control" "$checksum_version" <<'PY'
import struct
import sys


def crc32c(buf):
    crc = 0xFFFFFFFF
    for b in buf:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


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
struct.pack_into('<I', buf, 252, int(sys.argv[2]))
struct.pack_into('<I', buf, 292, crc32c(buf[:292]))
with open(sys.argv[1], 'wb') as f:
    f.write(buf)
PY
}

corrupt_control_crc() {
    local path=$1/global/pg_control
    python3 - "$path" <<'PY'
import sys

path = sys.argv[1]
with open(path, 'rb') as f:
    data = bytearray(f.read())
data[292] ^= 0xFF
with open(path, 'wb') as f:
    f.write(data)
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

run_crc_case() {
    local name=$1 expected_exit=$2 crc_status=$3 tool_status=$4
    local bin_dir=$5 pg_bin_dir=$6 corrupt=$7 marker=$8 expect_substr=$9
    shift 9
    local extra=("$@")
    local dir="$TMPROOT/$name.datadir"
    local out="$TMPROOT/$name.json"
    local err="$TMPROOT/$name.err"
    local rc

    make_datadir "$dir"
    if [ "$marker" = "yes" ]; then
        write_valid_marker "$dir/PGRUST_FORMAT"
    fi
    if [ "$corrupt" = "yes" ]; then
        corrupt_control_crc "$dir"
    fi

    set +e
    "$PREFLIGHT" \
        --data-dir "$dir" \
        --pgrust-bin "$bin_dir" \
        --pg-bin "$pg_bin_dir" \
        --share-dir "$SHARE_DIR" \
        --offline --min-free-mb 0 --json \
        ${extra[@]+"${extra[@]}"} > "$out" 2> "$err"
    rc=$?
    set -e
    if [ "$rc" -ne "$expected_exit" ]; then
        echo "$SCRIPT_NAME: FAIL case=$name exit=$rc expected=$expected_exit" >&2
        cat "$err" >&2
        cat "$out" >&2
        exit 1
    fi
    python3 - "$out" "$name" "$crc_status" "$tool_status" "$marker" "$expect_substr" "$bin_dir" <<'PY'
import json
import os
import sys

path, name, crc_status, tool_status, marker, expect_substr, tool_bin_dir = sys.argv[1:8]
with open(path, encoding='utf-8') as f:
    data = json.load(f)
checks = {c["id"]: c for c in data["checks"]}
crc = checks.get("datadir.control_crc")
tool = checks.get("datadir.controldata_tool")
fmt = checks.get("datadir.pgrust_format")
if not crc:
    raise SystemExit(f"{name}: missing datadir.control_crc check")
if crc["status"] != crc_status:
    raise SystemExit(f"{name}: control_crc status {crc['status']!r} != {crc_status!r}: {crc}")
if expect_substr not in crc["detail"]:
    raise SystemExit(f"{name}: control_crc detail missing {expect_substr!r}: {crc}")
if not tool:
    raise SystemExit(f"{name}: missing datadir.controldata_tool check")
if tool["status"] != tool_status:
    raise SystemExit(f"{name}: controldata_tool status {tool['status']!r} != {tool_status!r}: {tool}")
if not fmt:
    raise SystemExit(f"{name}: missing datadir.pgrust_format check")
want_fmt = "PASS" if marker == "yes" else "WARN"
if fmt["status"] != want_fmt:
    raise SystemExit(f"{name}: pgrust_format status {fmt['status']!r} != {want_fmt!r}: {fmt}")
meta = data["metadata"]
want_meta = "valid" if crc_status == "PASS" else "mismatch"
if meta.get("control_crc_status") != want_meta:
    raise SystemExit(f"{name}: metadata control_crc_status {meta.get('control_crc_status')!r} != {want_meta!r}")
if tool_status == "PASS":
    if not meta.get("pg_controldata_path"):
        raise SystemExit(f"{name}: metadata pg_controldata_path is empty")
    if "18.6" not in meta.get("pg_controldata_version", ""):
        raise SystemExit(f"{name}: unexpected pg_controldata_version {meta.get('pg_controldata_version')!r}")
if tool_status == "WARN" and meta.get("pg_controldata_path"):
    raise SystemExit(f"{name}: missing tool but metadata pg_controldata_path is set")
for check_id, tool_name, meta_prefix in (
    ("binary.tool.pg_checksums", "pg_checksums", "pg_checksums"),
    ("binary.tool.pg_waldump", "pg_waldump", "pg_waldump"),
):
    opt = checks.get(check_id)
    if not opt:
        raise SystemExit(f"{name}: missing {check_id} check")
    tool_path = os.path.join(tool_bin_dir, tool_name)
    want_opt = "PASS" if os.path.isfile(tool_path) and os.access(tool_path, os.X_OK) else "WARN"
    if opt["status"] != want_opt:
        raise SystemExit(f"{name}: {check_id} status {opt['status']!r} != {want_opt!r}: {opt}")
    if want_opt == "PASS":
        if not meta.get(f"{meta_prefix}_path"):
            raise SystemExit(f"{name}: metadata {meta_prefix}_path is empty")
        if "18.6" not in meta.get(f"{meta_prefix}_version", ""):
            raise SystemExit(f"{name}: unexpected {meta_prefix}_version {meta.get(f'{meta_prefix}_version')!r}")
    else:
        if meta.get(f"{meta_prefix}_path"):
            raise SystemExit(f"{name}: missing {tool_name} but metadata {meta_prefix}_path is set")
        if "ship bin/" not in opt["detail"]:
            raise SystemExit(f"{name}: missing-tool detail lacks packaged hint: {opt}")
PY
    printf 'PASS case=%s control_crc=%s tool=%s exit=%s\n' \
        "$name" "$crc_status" "$tool_status" "$rc"
}

run_crc_case crc-valid-tool 0 PASS PASS \
    "$PGRUST_BIN" "$PG_BIN" no yes "verified by"
run_crc_case crc-invalid-tool 1 FAIL FAIL \
    "$PGRUST_BIN" "$PG_BIN" yes yes "CRC mismatch"
run_crc_case crc-valid-builtin 0 PASS WARN \
    "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL" no yes "built-in read-only probe"
run_crc_case crc-invalid-builtin 1 FAIL WARN \
    "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL" yes yes "built-in read-only probe"
run_crc_case crc-explicit-valid 0 PASS PASS \
    "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL" no yes "verified by" \
    "--pg-controldata=$PGRUST_BIN/pg_controldata"
run_crc_case crc-explicit-missing 1 PASS FAIL \
    "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL" no yes "built-in read-only probe" \
    "--pg-controldata=$TMPROOT/no-such-pg-controldata"
run_crc_case crc-valid-strict-builtin 1 PASS WARN \
    "$PGRUST_BIN_NOTOOL" "$PG_BIN_NOTOOL" no yes "built-in read-only probe" \
    --strict

run_optional_tool_failure() {
    local name=$1 flag=$2 check_id=$3
    local dir="$TMPROOT/$name.datadir"
    local out="$TMPROOT/$name.json"
    local err="$TMPROOT/$name.err"
    local rc

    make_datadir "$dir"
    write_valid_marker "$dir/PGRUST_FORMAT"
    set +e
    "$PREFLIGHT" \
        --data-dir "$dir" \
        --pgrust-bin "$PGRUST_BIN_NOTOOL" \
        --pg-bin "$PG_BIN_NOTOOL" \
        --share-dir "$SHARE_DIR" \
        --offline --min-free-mb 0 --json "$flag" > "$out" 2> "$err"
    rc=$?
    set -e
    if [ "$rc" -ne 1 ]; then
        echo "$SCRIPT_NAME: FAIL case=$name exit=$rc expected=1" >&2
        cat "$err" >&2
        cat "$out" >&2
        exit 1
    fi
    python3 - "$out" "$name" "$check_id" <<'PY'
import json
import sys

path, name, check_id = sys.argv[1:4]
with open(path, encoding='utf-8') as f:
    data = json.load(f)
checks = {c["id"]: c for c in data["checks"]}
check = checks.get(check_id)
if not check:
    raise SystemExit(f"{name}: missing {check_id} check")
if check["status"] != "FAIL":
    raise SystemExit(f"{name}: {check_id} status {check['status']!r} != 'FAIL': {check}")
if "missing or not executable" not in check["detail"]:
    raise SystemExit(f"{name}: unexpected detail: {check}")
PY
    printf 'PASS case=%s check=%s FAIL exit=%s\n' "$name" "$check_id" "$rc"
}

run_optional_tool_failure missing-pg-checksums \
    "--pg-checksums=$TMPROOT/no-such-pg-checksums" binary.tool.pg_checksums
run_optional_tool_failure missing-pg-waldump \
    "--pg-waldump=$TMPROOT/no-such-pg-waldump" binary.tool.pg_waldump

# Explicit overrides make the optional tools PASS even when absent beside bins.
make_datadir "$TMPROOT/checksums-disabled.datadir" 0
write_valid_marker "$TMPROOT/checksums-disabled.datadir/PGRUST_FORMAT"
"$PREFLIGHT" \
    --data-dir "$TMPROOT/checksums-disabled.datadir" \
    --pgrust-bin "$PGRUST_BIN_NOTOOL" \
    --pg-bin "$PG_BIN_NOTOOL" \
    --share-dir "$SHARE_DIR" \
    --pg-checksums "$PGRUST_BIN/pg_checksums" \
    --pg-waldump "$PGRUST_BIN/pg_waldump" \
    --offline --min-free-mb 0 --json > "$TMPROOT/checksums-disabled.json" \
    2> "$TMPROOT/checksums-disabled.err"
python3 - "$TMPROOT/checksums-disabled.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
checks = {c["id"]: c for c in data["checks"]}
for check_id in ("binary.tool.pg_checksums", "binary.tool.pg_waldump"):
    if checks[check_id]["status"] != "PASS":
        raise SystemExit(f"checksums-disabled: {check_id} != PASS: {checks[check_id]}")
    if "availability/version only" not in checks[check_id]["detail"]:
        raise SystemExit(f"checksums-disabled: unexpected detail: {checks[check_id]}")
warn = checks.get("datadir.checksums")
if not warn or warn["status"] != "WARN":
    raise SystemExit(f"checksums-disabled: datadir.checksums != WARN: {warn}")
if "packaged bin/pg_checksums" not in warn["detail"]:
    raise SystemExit(f"checksums-disabled: stale warning text: {warn}")
if "no pg_checksums tool is shipped" in warn["detail"]:
    raise SystemExit(f"checksums-disabled: unshipped claim remains: {warn}")
meta = data["metadata"]
if not meta.get("pg_checksums_version", "").startswith("pg_checksums (PostgreSQL) 18.6"):
    raise SystemExit(f"checksums-disabled: unexpected pg_checksums_version: {meta}")
if not meta.get("pg_waldump_version", "").startswith("pg_waldump (PostgreSQL) 18.6"):
    raise SystemExit(f"checksums-disabled: unexpected pg_waldump_version: {meta}")
PY
printf 'PASS case=checksums-disabled optional-tools=PASS warning=updated\n'

echo "$SCRIPT_NAME: all preflight PGRUST_FORMAT/CRC tests passed (7 marker + 7 CRC + 2 optional-tool failure + 1 checksum-disabled cases)"
