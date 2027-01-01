#!/usr/bin/env bash
# Read-only pre-upgrade preflight for pgrust / PostgreSQL 18.
#
# This tool never writes to the data directory or any database and never
# starts/stops services. It inspects binaries, data directory metadata,
# control file fields and CRC, extensions, disk space, and optionally runs
# read-only SQL through psql when a server is reachable.
#
# Output: human-readable PASS/WARN/FAIL lines, or one JSON document with
# --json. Exit codes: 0 no FAIL (WARN allowed unless --strict), 1 FAIL or
# strict warnings, 2 usage error.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REQUIRED_PG_MAJOR=18
EXPECTED_PG_VERSION="18.6"
EXPECTED_PG_CONTROL_VERSION=1800
EXPECTED_CATALOG_VERSION_NO=202506291
EXPECTED_PG_VERSION_FILE_MAJOR=18
EXPECTED_BLCKSZ=8192
EXPECTED_MAXALIGN=8
EXPECTED_DATA_CHECKSUM_VERSION=1
EXPECTED_PGRUST_MARKER_VERSION=1
EXPECTED_PGRUST_FORMAT_VERSION=1
EXPECTED_PGRUST_XLOG_PAGE_MAGIC="0xd118"
EXPECTED_PGRUST_PGRC_FORMAT_VERSION=1
EXPECTED_PGRUST_FORMAT_MAX_BYTES=16384

DATA_DIR=${PGDATA:-}
PG_BIN=${PG_BIN:-}
PGRUST_BIN=${PGRUST_BIN:-}
CURRENT_PGRUST_BIN=${CURRENT_PGRUST_BIN:-}
CONTROLDATA_BIN=${PG_CONTROLDATA:-}
CONTROLDATA_EXPLICIT=0
if [ -n "$CONTROLDATA_BIN" ]; then
    CONTROLDATA_EXPLICIT=1
fi
CHECKSUMS_BIN=${PG_CHECKSUMS:-}
CHECKSUMS_EXPLICIT=0
if [ -n "$CHECKSUMS_BIN" ]; then
    CHECKSUMS_EXPLICIT=1
fi
WALDUMP_BIN=${PG_WALDUMP:-}
WALDUMP_EXPLICIT=0
if [ -n "$WALDUMP_BIN" ]; then
    WALDUMP_EXPLICIT=1
fi
SHARE_DIR=${PGRUST_PGSHAREDIR:-}
SHARE_DIR_EXPLICIT=0
SHARE_DIR_CLI=""
EXTENSION_DIR=""
EXTENSION_DIR_EXPLICIT=0
HOST=${PGHOST:-}
PORT=${PGPORT:-}
DBUSER=${PGUSER:-}
DB=${PGDATABASE:-postgres}
PASSWORD_FILE=""
MIN_FREE_MB=1024
JSON=0
STRICT=0
OFFLINE=0
SCAN_V03=0
CONNECT_TIMEOUT=${PREFLIGHT_TIMEOUT:-3}

TARGET_DIRS=()
TARGET_DIRS_COUNT=0

CHECK_IDS=()
CHECK_STATUSES=()
CHECK_DETAILS=()
CHECK_COUNT=0
SUMMARY_PASS=0
SUMMARY_WARN=0
SUMMARY_FAIL=0

DATA_DIR_CANON=""
DATA_DIR_OK=0
PG_VERSION_FILE_VALUE=""
PGRUST_FORMAT_STATUS=""
PGRUST_FORMAT_DETAIL=""
CTL_SYSTEM_ID=""
CTL_CONTROL_VERSION=""
CTL_CATALOG_VERSION=""
CTL_STATE=""
CTL_STATE_LABEL=""
CTL_WAL_LEVEL=""
CTL_MAXALIGN=""
CTL_BLCKSZ=""
CTL_XLOG_SEG_SIZE=""
CTL_FLOAT8BYVAL=""
CTL_CHECKSUM_VERSION=""
CTL_FILE_SIZE=""
CONTROL_CRC_STATUS=""
CONTROL_CRC_DETAIL=""
CONTROLDATA_TOOL_PATH=""
CONTROLDATA_TOOL_VERSION=""
CHECKSUMS_TOOL_PATH=""
CHECKSUMS_TOOL_VERSION=""
WALDUMP_TOOL_PATH=""
WALDUMP_TOOL_VERSION=""

TARGET_PGRUST_VERSION=""
TARGET_INITDB_VERSION=""
CURRENT_PGRUST_VERSION=""
CURRENT_INITDB_VERSION=""
PG_DUMP_VERSION_LINE=""
PG_RESTORE_VERSION_LINE=""
PSQL_VERSION_LINE=""
PG_DUMPALL_VERSION_LINE=""
FOUND_SHARE_DIR=""
CONTROL_FILES=""
CONTROL_COUNT=0
ONLINE_REACHED=0
SERVER_VERSION=""
SERVER_VERSION_NUM=""
SERVER_FLAVOR=""
PSQL_ONLINE=""

usage() {
    cat <<'EOF'
Usage: preflight_upgrade.sh --data-dir DIR [options]

Read-only upgrade preflight for pgrust / PostgreSQL 18. Collects PASS/WARN/FAIL
checks for binaries, data directory metadata, control file fields, extensions,
columnar tables (via psql if reachable), disk space, and running-service
warnings. It never mutates data, never starts/stops a server, and never writes
to the data directory.

Required:
  --data-dir DIR            Data directory to inspect (or PGDATA).

Binaries (all version checks only run `--version`/`-V`):
  --pgrust-bin DIR          Target/new pgrust binaries (postgres, initdb), or
                            PGRUST_BIN. pgrust release tarballs contain these.
  --current-pgrust-bin DIR  Optional currently deployed pgrust binaries for
                            comparison/rollback evidence, or CURRENT_PGRUST_BIN.
                            v0.3.x releases shipped only the postgres binary
                            (no initdb/psql); a missing current initdb is a WARN
                            rather than FAIL, while the target --pgrust-bin
                            still requires a pgrust initdb.
  --pg-bin DIR              Official PostgreSQL 18 client tools (pg_dump,
                            pg_restore, psql; pg_dumpall optional), or PG_BIN.
                            pgrust tarballs do NOT ship pg_dump/pg_restore.
  --pg-controldata FILE     Optional pg_controldata binary for control-file
                            CRC/WAL cross-check (or PG_CONTROLDATA). pgrust
                            release tarballs ship bin/pg_controldata; when not
                            set explicitly it is auto-detected beside
                            --pgrust-bin/--current-pgrust-bin/--pg-bin. If no
                            tool is found, a built-in read-only CRC32C probe
                            still validates the control file and a WARN records
                            the skipped tool cross-check.
  --pg-checksums FILE       Optional pg_checksums binary for availability and
                            version reporting only (or PG_CHECKSUMS). pgrust
                            release tarballs ship bin/pg_checksums; when not set
                            explicitly it is auto-detected beside --pgrust-bin/
                            --current-pgrust-bin/--pg-bin. Preflight does not
                            run checksum verification or toggling.
  --pg-waldump FILE         Optional pg_waldump binary for availability and
                            version reporting only (or PG_WALDUMP). pgrust
                            release tarballs ship bin/pg_waldump; when not set
                            explicitly it is auto-detected beside --pgrust-bin/
                            --current-pgrust-bin/--pg-bin. Preflight does not
                            decode WAL.
  --share-dir DIR           pgrust share directory containing postgres.bki and
                            extension/*.control (or PGRUST_PGSHAREDIR). When
                            omitted, auto-detects beside --pgrust-bin/
                            --current-pgrust-bin/--pg-bin or from a packaged
                            tarball's <root>/bin/share, or a source checkout's
                            crates/bin/initdb/share.
  --extension-dir DIR       Directory containing extension *.control files
                            (default: SHARE_DIR/extension, else packaged
                            share extension controls, else in-tree source
                            control files if run from a repository checkout).

Online read-only SQL checks (optional; skipped/offline if unreachable):
  --host HOST               Server host or Unix socket directory (or PGHOST).
  --port PORT               Server port (or PGPORT).
  --user USER               Database user (or PGUSER).
  --db DB                   Maintenance database for the first connection
                            (or PGDATABASE; default: postgres).
  --password-file FILE      Read password from the first line of FILE into
                            PGPASSWORD for psql only; never printed.
  --connect-timeout SEC     psql connect timeout (default 3).
  --offline                 Do not attempt any SQL connection.

Disk / extra checks:
  --target-dir DIR          Repeatable. Additional directory whose nearest
                            existing parent's free space is checked (for
                            example new datadir parent or dump destination).
  --min-free-mb MB          WARN when free space is below MB MiB (default 1024).
  --scan-v03-columnar       Read-only scan of base/*/* main-fork files for the
                            v0.3 pgrcolumnar V1_MAGIC prefix. Can be slow on
                            large data directories; covers default tablespace
                            base/ only.

Output:
  --json                    Print one JSON document to stdout (human lines are
                            suppressed; errors go to stderr).
  --strict                  Treat WARN as failure for the exit status.
  -h, --help                Show this help.

Exit codes:
  0  no FAIL (and no WARN with --strict)
  1  at least one FAIL (or WARN with --strict)
  2  usage error

Notes / known limits:
  - Control file fields are parsed read-only from global/pg_control offsets
    (PG_CONTROL_VERSION=1800, CATALOG_VERSION_NO=202506291, 8192-byte control
    block, data_checksum_version @252). Offsets are decoded little-endian
    (supported x86-64/aarch64 Linux and macOS targets). The control-file CRC
    (CRC32C over bytes 0..291, stored little-endian @292) is always verified
    read-only: via --pg-controldata/PG_CONTROLDATA or a pg_controldata found
    beside --pgrust-bin/--current-pgrust-bin/--pg-bin when present, otherwise
    via a built-in bash/od CRC32C probe. pg_controldata exits 0 even on a CRC
    mismatch, so its warning output is parsed and turned into FAIL. When no
    pg_controldata binary is found, datadir.control_crc still PASS/FAILs via
    the built-in probe and datadir.controldata_tool is WARN (strict fails).
    pgrust release tarballs ship pg_controldata, pg_checksums, and
    pg_waldump. Preflight uses pg_controldata for the CRC cross-check and
    only reports pg_checksums/pg_waldump availability/version; it does not
    run them or verify data pages/WAL.
  - pgrust v0.4 accepts UTF8 databases only; non-UTF8 databases are reported as
    a WARN and must be restored into UTF8 after conversion testing.
  - PGRUST_FORMAT (written by pgrust initdb) is validated read-only when
    present: marker_version, pgrust_format_version, pg_compat_version,
    pg_control_version, catalog_version_no, xlog_page_magic, and
    pgrc_format_version must match this release's tuple (the same check the
    server and pg_combinebackup enforce). A missing marker is a WARN: stock
    PostgreSQL 18 / native or pre-marker pgrust data directories are accepted
    as the legacy PostgreSQL 18.6 baseline and are never modified. Malformed,
    unknown, newer, older, or mismatched markers are FAIL.
  - Columnar format FORMAT_VERSION is 1 in v0.4; v0.3.x main-fork segment
    files (V1_MAGIC) are refused by v0.4 with SQLSTATE 0A000 and require a
    logical dump from a running v0.3 server with official PG18 pg_dump plus
    restore into a new v0.4 cluster. pgrust v0.3.1 shipped only postgres (no
    pg_dump/initdb/psql); W173 validated that path with logical_upgrade.sh.
  - Online object checks (encodings, extensions, pgrcolumnar tables, roles,
    tablespaces, replication slots) require a reachable server and psql.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

record() {
    local id=$1 status=$2 detail=$3
    CHECK_IDS[CHECK_COUNT]=$id
    CHECK_STATUSES[CHECK_COUNT]=$status
    CHECK_DETAILS[CHECK_COUNT]=$detail
    CHECK_COUNT=$((CHECK_COUNT + 1))
    case "$status" in
        PASS) SUMMARY_PASS=$((SUMMARY_PASS + 1)) ;;
        WARN) SUMMARY_WARN=$((SUMMARY_WARN + 1)) ;;
        FAIL) SUMMARY_FAIL=$((SUMMARY_FAIL + 1)) ;;
    esac
    if [ "$JSON" -eq 0 ]; then
        printf '[%s] %s: %s\n' "$status" "$id" "$detail"
    fi
}

json_escape() {
    local s=$1
    s=$(printf '%s' "$s" | tr '\n\r\t' '   ' | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    printf '%s' "$s"
}

first_line() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

# Read `count` bytes at byte offset `offset` and print them as lowercase hex.
read_hex_bytes() {
    local file=$1 offset=$2 count=$3
    od -An -v -tx1 -j "$offset" -N "$count" "$file" 2>/dev/null | tr -d ' \n'
}

# Decode an unsigned little-endian 32-bit integer at `offset`.
read_le_u32() {
    local file=$1 offset=$2 h
    h=$(read_hex_bytes "$file" "$offset" 4) || return 1
    if [ "${#h}" -ne 8 ]; then
        return 1
    fi
    printf '%d' "0x${h:6:2}${h:4:2}${h:2:2}${h:0:2}" 2>/dev/null
}

# Decode an unsigned little-endian 64-bit value at `offset` as 0x+16 hex digits.
read_le_u64_hex() {
    local file=$1 offset=$2 h
    h=$(read_hex_bytes "$file" "$offset" 8) || return 1
    if [ "${#h}" -ne 16 ]; then
        return 1
    fi
    printf '0x%s%s%s%s%s%s%s%s' \
        "${h:14:2}" "${h:12:2}" "${h:10:2}" "${h:8:2}" \
        "${h:6:2}" "${h:4:2}" "${h:2:2}" "${h:0:2}"
}

# Decode one unsigned byte at `offset`.
read_u8() {
    local file=$1 offset=$2 h
    h=$(read_hex_bytes "$file" "$offset" 1) || return 1
    if [ "${#h}" -ne 2 ]; then
        return 1
    fi
    printf '%d' "0x$h" 2>/dev/null
}

# Compute CRC-32C (Castagnoli, reflected, init/final 0xFFFFFFFF) over the first
# 292 (OFFSETOF_CRC) bytes of the control file, matching PostgreSQL
# pg_comp_crc32c / controldata_utils::crc_of_image. Read-only; prints the
# unsigned decimal checksum. Pure bash 3.2 + od so no external tool is needed.
control_crc32c_bash() {
    local file=$1 bytes crc b i
    bytes=$(od -An -v -tu1 -j 0 -N 292 "$file" 2>/dev/null) || return 1
    # Intentional word splitting: od prints whitespace-separated byte values.
    # shellcheck disable=SC2086
    set -- $bytes
    if [ "$#" -ne 292 ]; then
        return 1
    fi
    crc=$((0xFFFFFFFF))
    for b in "$@"; do
        crc=$((crc ^ b))
        i=0
        while [ "$i" -lt 8 ]; do
            if [ $((crc & 1)) -ne 0 ]; then
                crc=$(((crc >> 1) ^ 0x82F63B78))
            else
                crc=$((crc >> 1))
            fi
            i=$((i + 1))
        done
    done
    printf '%d\n' $((crc ^ 0xFFFFFFFF))
}

# Find pg_controldata: explicit --pg-controldata/PG_CONTROLDATA first, else
# beside one of the configured pgrust/PG binary directories. Returns 0 with
# the path on stdout, 2 when an explicit value is unusable, 1 when not found.
resolve_pg_controldata() {
    local candidate
    if [ "$CONTROLDATA_EXPLICIT" -eq 1 ]; then
        if [ -f "$CONTROLDATA_BIN" ] && [ -x "$CONTROLDATA_BIN" ]; then
            printf '%s\n' "$CONTROLDATA_BIN"
            return 0
        fi
        return 2
    fi
    for candidate in \
        "${PGRUST_BIN:+${PGRUST_BIN%/}/pg_controldata}" \
        "${CURRENT_PGRUST_BIN:+${CURRENT_PGRUST_BIN%/}/pg_controldata}" \
        "${PG_BIN:+${PG_BIN%/}/pg_controldata}"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Verify the control-file CRC read-only. Prefer pg_controldata when available
# (also catches invalid WAL segment warnings); otherwise use the built-in
# CRC32C probe and record an explicit WARN that the tool cross-check was skipped.
check_control_file_crc() {
    local control_file=$1
    local tool="" tool_res=0 version_out version_line major tool_err tool_rc
    local tool_warnings computed stored

    CONTROL_CRC_STATUS=""
    CONTROL_CRC_DETAIL=""
    CONTROLDATA_TOOL_PATH=""
    CONTROLDATA_TOOL_VERSION=""

    if tool=$(resolve_pg_controldata); then
        :
    else
        tool_res=$?
        tool=""
    fi

    if [ "$tool_res" -eq 2 ]; then
        record "datadir.controldata_tool" FAIL "explicit pg_controldata binary is missing or not executable: $CONTROLDATA_BIN"
        tool=""
    fi

    if [ -n "$tool" ]; then
        CONTROLDATA_TOOL_PATH=$tool
        if ! version_out=$("$tool" --version 2>&1); then
            record "datadir.controldata_tool" FAIL "failed to run $tool --version: $(first_line "$version_out")"
            tool=""
        else
            version_line=$(first_line "$version_out")
            CONTROLDATA_TOOL_VERSION=$version_line
            major=$(printf '%s' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
            if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
                record "datadir.controldata_tool" FAIL "expected PostgreSQL major $REQUIRED_PG_MAJOR pg_controldata (or pgrust), got '${major:-?}': $version_line"
                tool=""
            fi
        fi
    fi

    if [ -n "$tool" ]; then
        if tool_err=$("$tool" -D "$DATA_DIR_CANON" 2>&1 >/dev/null); then
            tool_rc=0
        else
            tool_rc=$?
        fi
        if [ "$tool_rc" -ne 0 ]; then
            CONTROL_CRC_STATUS="error"
            CONTROL_CRC_DETAIL="pg_controldata failed (exit $tool_rc): $(first_line "$tool_err")"
            record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
            record "datadir.controldata_tool" FAIL "pg_controldata failed (exit $tool_rc): $tool"
            return 0
        fi
        case "$tool_err" in
            *"calculated CRC checksum does not match"*)
                CONTROL_CRC_STATUS="mismatch"
                CONTROL_CRC_DETAIL="control-file CRC mismatch reported by $tool ($version_line): $(first_line "$tool_err")"
                record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
                ;;
            *)
                CONTROL_CRC_STATUS="valid"
                CONTROL_CRC_DETAIL="control-file CRC32C valid (verified by $tool; $version_line)"
                record "datadir.control_crc" PASS "$CONTROL_CRC_DETAIL"
                ;;
        esac
        tool_warnings=$(printf '%s\n' "$tool_err" \
            | grep -v 'invalid PGRUST_FORMAT marker' \
            | grep 'pg_controldata: warning:' || true)
        if [ -n "$tool_warnings" ]; then
            record "datadir.controldata_tool" FAIL "pg_controldata reported warning(s): $(first_line "$tool_warnings")"
        else
            record "datadir.controldata_tool" PASS "pg_controldata=$tool version=\"$version_line\" exit=0 no control-file warnings"
        fi
        return 0
    fi

    if computed=$(control_crc32c_bash "$control_file"); then
        stored=$(read_le_u32 "$control_file" 292 || true)
        if [ -z "$stored" ]; then
            CONTROL_CRC_STATUS="error"
            CONTROL_CRC_DETAIL="could not read stored control-file CRC from offset 292: $control_file"
            record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
        elif [ "$computed" = "$stored" ]; then
            CONTROL_CRC_STATUS="valid"
            CONTROL_CRC_DETAIL="control-file CRC32C valid (built-in read-only probe; stored=$stored computed=$computed)"
            record "datadir.control_crc" PASS "$CONTROL_CRC_DETAIL"
        else
            CONTROL_CRC_STATUS="mismatch"
            CONTROL_CRC_DETAIL="control-file CRC32C mismatch (built-in read-only probe; stored=$stored computed=$computed)"
            record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
        fi
    else
        CONTROL_CRC_STATUS="error"
        CONTROL_CRC_DETAIL="could not compute control-file CRC32C (od failed or file shorter than 292 bytes)"
        record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
    fi
    if [ "$tool_res" -eq 1 ]; then
        record "datadir.controldata_tool" WARN "pg_controldata binary not found (pass --pg-controldata FILE or PG_CONTROLDATA, or place it beside --pgrust-bin/--current-pgrust-bin/--pg-bin); built-in CRC32C probe used, WAL-segment/marker cross-check skipped"
    fi
    return 0
}

# Find an optional packaged offline tool: explicit --pg-checksums/--pg-waldump
# (or PG_CHECKSUMS/PG_WALDUMP) first, else beside one of the configured
# pgrust/PG binary directories. Returns 0 with the path on stdout, 2 when an
# explicit value is unusable, 1 when not found.
resolve_pg_optional_tool() {
    local name=$1 explicit=$2 explicit_path=$3 candidate
    if [ "$explicit" -eq 1 ]; then
        if [ -f "$explicit_path" ] && [ -x "$explicit_path" ]; then
            printf '%s\n' "$explicit_path"
            return 0
        fi
        return 2
    fi
    for candidate in \
        "${PGRUST_BIN:+${PGRUST_BIN%/}/$name}" \
        "${CURRENT_PGRUST_BIN:+${CURRENT_PGRUST_BIN%/}/$name}" \
        "${PG_BIN:+${PG_BIN%/}/$name}"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Report optional offline tool availability/version only. Never runs checksum
# verification or WAL decoding, and never treats a missing optional tool as FAIL
# unless it was named explicitly.
check_optional_pg_tool() {
    local id=$1 name=$2 explicit=$3 explicit_path=$4
    local tool="" tool_res=0 out line major
    if tool=$(resolve_pg_optional_tool "$name" "$explicit" "$explicit_path"); then
        :
    else
        tool_res=$?
        tool=""
    fi
    if [ "$tool_res" -eq 2 ]; then
        record "$id" FAIL "explicit $name binary is missing or not executable: $explicit_path"
        return 0
    fi
    if [ -z "$tool" ]; then
        record "$id" WARN "$name not found beside --pgrust-bin/--current-pgrust-bin/--pg-bin (optional offline tool; pgrust release tarballs ship bin/$name; not required for this read-only preflight)"
        return 0
    fi
    if ! out=$("$tool" --version 2>&1); then
        record "$id" FAIL "failed to run $tool --version: $(first_line "$out")"
        return 0
    fi
    line=$(first_line "$out")
    major=$(printf '%s' "$line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        record "$id" FAIL "expected PostgreSQL major $REQUIRED_PG_MAJOR $name (or pgrust), got '${major:-?}': $line"
        return 0
    fi
    case "$name" in
        pg_checksums)
            CHECKSUMS_TOOL_PATH=$tool
            CHECKSUMS_TOOL_VERSION=$line
            ;;
        pg_waldump)
            WALDUMP_TOOL_PATH=$tool
            WALDUMP_TOOL_VERSION=$line
            ;;
    esac
    record "$id" PASS "$line ($tool; availability/version only; preflight does not run $name)"
}

find_share_dir() {
    local bin_dir=$1 c
    if [ "$SHARE_DIR_EXPLICIT" -eq 1 ]; then
        if [ -n "$SHARE_DIR_CLI" ] && [ -f "${SHARE_DIR_CLI%/}/postgres.bki" ]; then
            (cd "${SHARE_DIR_CLI%/}" && pwd -P)
            return 0
        fi
        return 1
    fi
    if [ -n "$bin_dir" ]; then
        for c in "${bin_dir%/}/share" "${bin_dir%/}/../share" "${bin_dir%/}/../share/postgresql"; do
            if [ -f "$c/postgres.bki" ]; then
                (cd "$c" && pwd -P)
                return 0
            fi
        done
    fi
    if [ -n "$SHARE_DIR" ] && [ -f "${SHARE_DIR%/}/postgres.bki" ]; then
        (cd "${SHARE_DIR%/}" && pwd -P)
        return 0
    fi
    return 1
}

load_control_files() {
    local f
    CONTROL_FILES=""
    if [ "$EXTENSION_DIR_EXPLICIT" -eq 1 ]; then
        if [ ! -d "$EXTENSION_DIR" ]; then
            return 1
        fi
        CONTROL_FILES=$(find "$EXTENSION_DIR" -maxdepth 1 -type f -name '*.control' 2>/dev/null | LC_ALL=C sort)
    elif [ -n "$FOUND_SHARE_DIR" ] && [ -d "$FOUND_SHARE_DIR/extension" ]; then
        CONTROL_FILES=$(find "$FOUND_SHARE_DIR/extension" -maxdepth 1 -type f -name '*.control' 2>/dev/null | LC_ALL=C sort)
    else
        # Running from a source checkout: inspect vendored extension controls.
        if [ -d "$SCRIPT_DIR/../../crates/contrib" ] || [ -d "$SCRIPT_DIR/../../crates/pl" ]; then
            CONTROL_FILES=$(find "$SCRIPT_DIR/../../crates/contrib" "$SCRIPT_DIR/../../crates/pl" \
                -path '*/extension/*.control' -type f 2>/dev/null | LC_ALL=C sort)
        elif [ -n "$FOUND_SHARE_DIR" ] && [ -d "$FOUND_SHARE_DIR" ]; then
            f=$(find "$FOUND_SHARE_DIR" -maxdepth 2 -type f -name '*.control' 2>/dev/null | LC_ALL=C sort)
            if [ -n "$f" ]; then
                CONTROL_FILES=$f
            fi
        fi
    fi
    if [ -n "$CONTROL_FILES" ]; then
        CONTROL_COUNT=$(printf '%s\n' "$CONTROL_FILES" | awk 'NF { n++ } END { print n + 0 }')
    else
        CONTROL_COUNT=0
    fi
    return 0
}

control_default_version() {
    local ext=$1 f base val
    [ -n "$CONTROL_FILES" ] || return 1
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        base=$(basename "$f")
        [ "$base" = "$ext.control" ] || continue
        val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$f" | head -n 1)
        if [ -z "$val" ]; then
            val=$(sed -n "s/^[[:space:]]*default_version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" "$f" | head -n 1)
        fi
        if [ -n "$val" ]; then
            printf '%s\n' "$val"
            return 0
        fi
    done <<EOF
$CONTROL_FILES
EOF
    return 1
}

stat_mode_owner() {
    local path=$1 info
    if info=$(stat -c '%a %u:%g' "$path" 2>/dev/null); then
        printf '%s\n' "$info"
        return 0
    fi
    if info=$(stat -f '%Lp %u:%g' "$path" 2>/dev/null); then
        printf '%s\n' "$info"
        return 0
    fi
    return 1
}

nearest_existing_dir() {
    local p=$1 d
    if [ -d "$p" ]; then
        (cd "$p" && pwd -P)
        return 0
    fi
    d=$p
    while [ "$d" != "/" ] && [ "$d" != "." ] && [ -n "$d" ]; do
        d=$(dirname "$d")
        if [ -d "$d" ]; then
            (cd "$d" && pwd -P)
            return 0
        fi
    done
    return 1
}

check_disk_space() {
    local id=$1 path=$2 min_mb=$3 df_line avail_kb pct detail
    if ! df_line=$(df -Pk "$path" 2>/dev/null | awk 'NR == 2 { print $4 " " $5 }'); then
        record "$id" FAIL "could not read free space for $path"
        return 0
    fi
    avail_kb=$(printf '%s\n' "$df_line" | awk '{ print $1 }')
    pct=$(printf '%s\n' "$df_line" | awk '{ print $2 }')
    case "$avail_kb" in
        ''|*[!0-9]*) record "$id" FAIL "could not parse df output for $path: '$df_line'"; return 0 ;;
    esac
    detail="path=$path available=$((avail_kb / 1024))MiB used=${pct:-unknown} threshold=${min_mb}MiB"
    if [ "$avail_kb" -lt $((min_mb * 1024)) ]; then
        record "$id" WARN "$detail (below threshold)"
    else
        record "$id" PASS "$detail"
    fi
}

# --- Argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --data-dir|--pgdata)
            need_value "$1" "$#"
            DATA_DIR=$2
            shift 2
            ;;
        --data-dir=*|--pgdata=*)
            DATA_DIR=${1#*=}
            shift
            ;;
        --pgrust-bin)
            need_value "$1" "$#"
            PGRUST_BIN=$2
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN=${1#*=}
            shift
            ;;
        --current-pgrust-bin)
            need_value "$1" "$#"
            CURRENT_PGRUST_BIN=$2
            shift 2
            ;;
        --current-pgrust-bin=*)
            CURRENT_PGRUST_BIN=${1#*=}
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
            shift
            ;;
        --pg-controldata)
            need_value "$1" "$#"
            CONTROLDATA_BIN=$2
            CONTROLDATA_EXPLICIT=1
            shift 2
            ;;
        --pg-controldata=*)
            CONTROLDATA_BIN=${1#*=}
            CONTROLDATA_EXPLICIT=1
            shift
            ;;
        --pg-checksums)
            need_value "$1" "$#"
            CHECKSUMS_BIN=$2
            CHECKSUMS_EXPLICIT=1
            shift 2
            ;;
        --pg-checksums=*)
            CHECKSUMS_BIN=${1#*=}
            CHECKSUMS_EXPLICIT=1
            shift
            ;;
        --pg-waldump)
            need_value "$1" "$#"
            WALDUMP_BIN=$2
            WALDUMP_EXPLICIT=1
            shift 2
            ;;
        --pg-waldump=*)
            WALDUMP_BIN=${1#*=}
            WALDUMP_EXPLICIT=1
            shift
            ;;
        --share-dir)
            need_value "$1" "$#"
            SHARE_DIR=$2
            SHARE_DIR_CLI=$2
            SHARE_DIR_EXPLICIT=1
            shift 2
            ;;
        --share-dir=*)
            SHARE_DIR=${1#*=}
            SHARE_DIR_CLI=${1#*=}
            SHARE_DIR_EXPLICIT=1
            shift
            ;;
        --extension-dir)
            need_value "$1" "$#"
            EXTENSION_DIR=$2
            EXTENSION_DIR_EXPLICIT=1
            shift 2
            ;;
        --extension-dir=*)
            EXTENSION_DIR=${1#*=}
            EXTENSION_DIR_EXPLICIT=1
            shift
            ;;
        --host)
            need_value "$1" "$#"
            HOST=$2
            shift 2
            ;;
        --host=*)
            HOST=${1#*=}
            shift
            ;;
        --port)
            need_value "$1" "$#"
            PORT=$2
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
            shift
            ;;
        --user)
            need_value "$1" "$#"
            DBUSER=$2
            shift 2
            ;;
        --user=*)
            DBUSER=${1#*=}
            shift
            ;;
        --db)
            need_value "$1" "$#"
            DB=$2
            shift 2
            ;;
        --db=*)
            DB=${1#*=}
            shift
            ;;
        --password-file)
            need_value "$1" "$#"
            PASSWORD_FILE=$2
            shift 2
            ;;
        --password-file=*)
            PASSWORD_FILE=${1#*=}
            shift
            ;;
        --target-dir)
            need_value "$1" "$#"
            TARGET_DIRS[TARGET_DIRS_COUNT]=$2
            TARGET_DIRS_COUNT=$((TARGET_DIRS_COUNT + 1))
            shift 2
            ;;
        --target-dir=*)
            TARGET_DIRS[TARGET_DIRS_COUNT]=${1#*=}
            TARGET_DIRS_COUNT=$((TARGET_DIRS_COUNT + 1))
            shift
            ;;
        --min-free-mb)
            need_value "$1" "$#"
            MIN_FREE_MB=$2
            shift 2
            ;;
        --min-free-mb=*)
            MIN_FREE_MB=${1#*=}
            shift
            ;;
        --connect-timeout)
            need_value "$1" "$#"
            CONNECT_TIMEOUT=$2
            shift 2
            ;;
        --connect-timeout=*)
            CONNECT_TIMEOUT=${1#*=}
            shift
            ;;
        --json)
            JSON=1
            shift
            ;;
        --strict)
            STRICT=1
            shift
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        --scan-v03-columnar)
            SCAN_V03=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ $# -gt 0 ]; then
                usage_error "unexpected positional argument: $1"
            fi
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected positional argument: $1"
            ;;
    esac
done

# --- Validate arguments -----------------------------------------------------

[ -n "$DATA_DIR" ] || usage_error "missing --data-dir DIR (or PGDATA)"

case "$MIN_FREE_MB" in
    ''|*[!0-9]*) usage_error "--min-free-mb must be a non-negative integer" ;;
esac
case "$CONNECT_TIMEOUT" in
    ''|*[!0-9]*) usage_error "--connect-timeout must be a positive integer" ;;
esac
if [ "$CONNECT_TIMEOUT" -lt 1 ]; then
    usage_error "--connect-timeout must be >= 1"
fi
if [ -n "$PORT" ]; then
    case "$PORT" in
        ''|*[!0-9]*) usage_error "--port must be a positive integer" ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        usage_error "--port must be between 1 and 65535"
    fi
fi
if [ -n "$PASSWORD_FILE" ]; then
    [ -r "$PASSWORD_FILE" ] || die "password file is not readable: $PASSWORD_FILE"
    [ -f "$PASSWORD_FILE" ] || die "password file is not a regular file: $PASSWORD_FILE"
    IFS= read -r PGPASSWORD < "$PASSWORD_FILE" || true
    if [ -z "${PGPASSWORD:-}" ]; then
        die "password file first line is empty: $PASSWORD_FILE"
    fi
    export PGPASSWORD
fi

# --- Binary checks ----------------------------------------------------------

check_pgrust_bin_pair() {
    local label=$1 dir=$2 postgres initdb out line ver compat
    if [ -z "$dir" ]; then
        if [ "$label" = "current" ]; then
            record "binary.$label.pgrust" WARN "not provided (optional; pass --current-pgrust-bin DIR to verify the current release)"
        else
            record "binary.$label.pgrust" WARN "not provided (pass --pgrust-bin DIR to verify the target release binaries)"
        fi
        return 0
    fi
    if [ ! -d "$dir" ]; then
        record "binary.$label.pgrust" FAIL "binary directory does not exist: $dir"
        return 0
    fi
    postgres="${dir%/}/postgres"
    initdb="${dir%/}/initdb"

    if [ ! -x "$postgres" ]; then
        record "binary.$label.postgres" FAIL "missing executable: $postgres"
    else
        if ! out=$("$postgres" --version 2>&1); then
            record "binary.$label.postgres" FAIL "failed to run $postgres --version: $(first_line "$out")"
        else
            line=$(first_line "$out")
            case "$line" in
                *pgrust*)
                    ver=$(printf '%s' "$line" | sed -n 's/^pgrust[[:space:]]*\([^[:space:]]*\).*/\1/p')
                    compat=$(printf '%s' "$line" | sed -n 's/.*PostgreSQL[[:space:]]*\([0-9][0-9.]*\)[[:space:]]*compatible.*/\1/p')
                    if [ "$label" = "target" ]; then
                        TARGET_PGRUST_VERSION=$ver
                    else
                        CURRENT_PGRUST_VERSION=$ver
                    fi
                    if [ "$compat" = "$EXPECTED_PG_VERSION" ]; then
                        record "binary.$label.postgres" PASS "pgrust=$ver compat=$compat line=\"$line\""
                    else
                        record "binary.$label.postgres" FAIL "expected PostgreSQL $EXPECTED_PG_VERSION compatibility, got compat='${compat:-?}': $line"
                    fi
                    ;;
                *)
                    record "binary.$label.postgres" FAIL "not a pgrust postgres binary: $line"
                    ;;
            esac
        fi
        if ! out=$("$postgres" -V 2>&1); then
            record "binary.$label.postgres_V" FAIL "failed to run $postgres -V: $(first_line "$out")"
        else
            line=$(first_line "$out")
            case "$line" in
                *"PostgreSQL) $EXPECTED_PG_VERSION"*)
                    record "binary.$label.postgres_V" PASS "$line"
                    ;;
                *)
                    record "binary.$label.postgres_V" FAIL "expected 'postgres (PostgreSQL) $EXPECTED_PG_VERSION', got: $line"
                    ;;
            esac
        fi
    fi

    if [ ! -x "$initdb" ]; then
        if [ "$label" = "current" ]; then
            record "binary.$label.initdb" WARN "missing executable: $initdb (older pgrust releases such as v0.3.x shipped only the server binary and used official PostgreSQL 18 initdb; current initdb version comparison skipped; target --pgrust-bin still requires pgrust initdb)"
        else
            record "binary.$label.initdb" FAIL "missing executable: $initdb"
        fi
    else
        if ! out=$("$initdb" --version 2>&1); then
            record "binary.$label.initdb" FAIL "failed to run $initdb --version: $(first_line "$out")"
        else
            line=$(first_line "$out")
            if [ "$label" = "target" ]; then
                TARGET_INITDB_VERSION=$line
            else
                CURRENT_INITDB_VERSION=$line
            fi
            case "$line" in
                *pgrust*"$EXPECTED_PG_VERSION"*)
                    record "binary.$label.initdb" PASS "$line"
                    ;;
                *)
                    record "binary.$label.initdb" FAIL "expected pgrust initdb compatible with $EXPECTED_PG_VERSION, got: $line"
                    ;;
            esac
        fi
    fi
}

check_pg_tool() {
    local tool=$1 required=$2 path out line major
    if [ -n "$PG_BIN" ]; then
        if [ ! -d "$PG_BIN" ]; then
            record "binary.pg.$tool" FAIL "PG_BIN directory does not exist: $PG_BIN"
            return 0
        fi
        path="${PG_BIN%/}/$tool"
        if [ ! -x "$path" ]; then
            if [ "$required" -eq 1 ]; then
                record "binary.pg.$tool" FAIL "missing executable: $path (official PostgreSQL 18 client tools required; pgrust tarballs ship neither pg_dump nor pg_restore)"
            else
                record "binary.pg.$tool" WARN "missing optional executable: $path"
            fi
            return 0
        fi
    else
        if ! path=$(command -v "$tool" 2>/dev/null) || [ -z "$path" ]; then
            if [ "$required" -eq 1 ]; then
                record "binary.pg.$tool" FAIL "not found on PATH; pass --pg-bin DIR pointing at official PostgreSQL 18 client tools"
            else
                record "binary.pg.$tool" WARN "not found on PATH (optional; needed for dumping globals)"
            fi
            return 0
        fi
    fi
    if ! out=$("$path" --version 2>&1); then
        if [ "$required" -eq 1 ]; then
            record "binary.pg.$tool" FAIL "failed to run $path --version: $(first_line "$out")"
        else
            record "binary.pg.$tool" WARN "failed to run $path --version: $(first_line "$out")"
        fi
        return 0
    fi
    line=$(first_line "$out")
    major=$(printf '%s' "$line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    case "$tool" in
        pg_dump) PG_DUMP_VERSION_LINE=$line ;;
        pg_restore) PG_RESTORE_VERSION_LINE=$line ;;
        psql) PSQL_VERSION_LINE=$line ;;
        pg_dumpall) PG_DUMPALL_VERSION_LINE=$line ;;
    esac
    if [ "$major" = "$REQUIRED_PG_MAJOR" ]; then
        record "binary.pg.$tool" PASS "$line ($path)"
    else
        if [ "$required" -eq 1 ]; then
            record "binary.pg.$tool" FAIL "expected PostgreSQL major $REQUIRED_PG_MAJOR, got major '${major:-?}': $line"
        else
            record "binary.pg.$tool" WARN "expected PostgreSQL major $REQUIRED_PG_MAJOR, got major '${major:-?}': $line"
        fi
    fi
}

check_pgrust_bin_pair target "$PGRUST_BIN"
check_pgrust_bin_pair current "$CURRENT_PGRUST_BIN"

if [ -n "$TARGET_PGRUST_VERSION" ] || [ -n "$CURRENT_PGRUST_VERSION" ]; then
    if [ -n "$TARGET_PGRUST_VERSION" ] && [ -n "$CURRENT_PGRUST_VERSION" ]; then
        if [ "$TARGET_PGRUST_VERSION" = "$CURRENT_PGRUST_VERSION" ]; then
            record "binary.upgrade_pair" WARN "target and current pgrust report the same version '$TARGET_PGRUST_VERSION'; confirm this is an intentional rebuild/in-place replacement"
        else
            record "binary.upgrade_pair" PASS "current=$CURRENT_PGRUST_VERSION target=$TARGET_PGRUST_VERSION (confirm format compatibility in release notes/preflight format checks)"
        fi
    fi
fi

check_pg_tool pg_dump 1
check_pg_tool pg_restore 1
check_pg_tool psql 1
check_pg_tool pg_dumpall 0
check_optional_pg_tool binary.tool.pg_checksums pg_checksums "$CHECKSUMS_EXPLICIT" "$CHECKSUMS_BIN"
check_optional_pg_tool binary.tool.pg_waldump pg_waldump "$WALDUMP_EXPLICIT" "$WALDUMP_BIN"

# Share tree: explicit share dir, or beside the target/current pgrust binaries.
SHARE_BIN_HINT=""
if [ -n "$PGRUST_BIN" ]; then
    SHARE_BIN_HINT=$PGRUST_BIN
elif [ -n "$CURRENT_PGRUST_BIN" ]; then
    SHARE_BIN_HINT=$CURRENT_PGRUST_BIN
fi
if FOUND_SHARE_DIR=$(find_share_dir "$SHARE_BIN_HINT"); then
    record "share.tree" PASS "share directory: $FOUND_SHARE_DIR (postgres.bki present)"
else
    if [ "$SHARE_DIR_EXPLICIT" -eq 1 ]; then
        record "share.tree" FAIL "explicit share directory does not contain postgres.bki: $SHARE_DIR_CLI"
    elif [ -n "$SHARE_BIN_HINT" ]; then
        record "share.tree" FAIL "share/postgres.bki not found beside $SHARE_BIN_HINT (looked in <bin>/share, <bin>/../share, <bin>/../share/postgresql); set --share-dir or PGRUST_PGSHAREDIR"
    else
        # Unpacked release tarball (bin/share) or source checkout fallback.
        if [ -f "$SCRIPT_DIR/../../bin/share/postgres.bki" ]; then
            FOUND_SHARE_DIR=$(cd "$SCRIPT_DIR/../../bin/share" && pwd -P)
            record "share.tree" PASS "packaged share directory: $FOUND_SHARE_DIR (postgres.bki present)"
        elif [ -f "$SCRIPT_DIR/../../crates/bin/initdb/share/postgres.bki" ]; then
            FOUND_SHARE_DIR=$(cd "$SCRIPT_DIR/../../crates/bin/initdb/share" && pwd -P)
            record "share.tree" PASS "in-tree source share directory: $FOUND_SHARE_DIR (not an installed release share tree)"
        else
            record "share.tree" WARN "no pgrust share directory found; pass --pgrust-bin/--share-dir to verify postgres.bki and extension controls"
        fi
    fi
fi

if [ "$EXTENSION_DIR_EXPLICIT" -eq 1 ]; then
    if load_control_files; then
        record "share.extensions" PASS "extension directory: $EXTENSION_DIR ($CONTROL_COUNT control file(s))"
    else
        record "share.extensions" FAIL "extension directory does not exist: $EXTENSION_DIR"
    fi
elif load_control_files && [ "$CONTROL_COUNT" -gt 0 ]; then
    if [ -n "$FOUND_SHARE_DIR" ] && [ -d "$FOUND_SHARE_DIR/extension" ]; then
        record "share.extensions" PASS "installed extension controls: $FOUND_SHARE_DIR/extension ($CONTROL_COUNT control file(s))"
    else
        record "share.extensions" PASS "in-tree extension controls found ($CONTROL_COUNT control file(s))"
    fi
else
    record "share.extensions" WARN "no extension *.control files found (share/extension not staged; set --extension-dir or --share-dir)"
fi

# --- Data directory metadata ------------------------------------------------

check_pgrust_format_marker() {
    local data_dir=$1
    local path="${data_dir}/PGRUST_FORMAT"
    local line key val size xlog_lc
    local seen_mv=0 seen_fv=0 seen_pg=0 seen_pgc=0 seen_cat=0 seen_xlog=0 seen_pgrc=0
    local mv="" fv="" pg="" pgc="" cat="" xlog="" pgrc=""
    local bad="" missing="" duplicate="" status="invalid"

    PGRUST_FORMAT_STATUS=""
    PGRUST_FORMAT_DETAIL=""

    if [ ! -e "$path" ]; then
        PGRUST_FORMAT_STATUS="legacy-absent"
        PGRUST_FORMAT_DETAIL="missing PGRUST_FORMAT marker (legacy PostgreSQL $EXPECTED_PG_VERSION / native or pre-marker pgrust data directory accepted as the PG18.6 baseline; pgrust-specific format compatibility cannot be proven beyond PG_VERSION/control/catalog checks; preflight never writes the marker)"
        record "datadir.pgrust_format" WARN "$PGRUST_FORMAT_DETAIL"
        return 0
    fi
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        PGRUST_FORMAT_STATUS="invalid"
        PGRUST_FORMAT_DETAIL="PGRUST_FORMAT is not a readable regular file: $path"
        record "datadir.pgrust_format" FAIL "$PGRUST_FORMAT_DETAIL"
        return 0
    fi
    size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
    case "$size" in
        ''|*[!0-9]*)
            PGRUST_FORMAT_STATUS="invalid"
            PGRUST_FORMAT_DETAIL="could not determine PGRUST_FORMAT size: $path"
            record "datadir.pgrust_format" FAIL "$PGRUST_FORMAT_DETAIL"
            return 0
            ;;
        *)
            if [ "$size" -gt "$EXPECTED_PGRUST_FORMAT_MAX_BYTES" ]; then
                PGRUST_FORMAT_STATUS="invalid"
                PGRUST_FORMAT_DETAIL="PGRUST_FORMAT is too large ($size bytes; maximum $EXPECTED_PGRUST_FORMAT_MAX_BYTES)"
                record "datadir.pgrust_format" FAIL "$PGRUST_FORMAT_DETAIL"
                return 0
            fi
            ;;
    esac

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        case "$line" in
            ''|'#'*) continue ;;
        esac
        case "$line" in
            *=*) ;;
            *)
                bad="malformed marker line (expected key=value): $line"
                break
                ;;
        esac
        key=${line%%=*}
        val=${line#*=}
        key=$(printf '%s' "$key" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        val=$(printf '%s' "$val" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        if [ -z "$key" ] || [ -z "$val" ]; then
            bad="malformed marker line with empty key or value: $line"
            break
        fi
        case "$key" in
            marker_version)
                if [ "$seen_mv" -eq 1 ]; then duplicate=$key; break; fi
                seen_mv=1; mv=$val ;;
            pgrust_format_version)
                if [ "$seen_fv" -eq 1 ]; then duplicate=$key; break; fi
                seen_fv=1; fv=$val ;;
            pg_compat_version)
                if [ "$seen_pg" -eq 1 ]; then duplicate=$key; break; fi
                seen_pg=1; pg=$val ;;
            pg_control_version)
                if [ "$seen_pgc" -eq 1 ]; then duplicate=$key; break; fi
                seen_pgc=1; pgc=$val ;;
            catalog_version_no)
                if [ "$seen_cat" -eq 1 ]; then duplicate=$key; break; fi
                seen_cat=1; cat=$val ;;
            xlog_page_magic)
                if [ "$seen_xlog" -eq 1 ]; then duplicate=$key; break; fi
                seen_xlog=1; xlog=$val ;;
            pgrc_format_version)
                if [ "$seen_pgrc" -eq 1 ]; then duplicate=$key; break; fi
                seen_pgrc=1; pgrc=$val ;;
            *)
                bad="unknown field '$key'"
                break
                ;;
        esac
    done < "$path"

    if [ -n "$duplicate" ]; then
        bad="duplicate field '$duplicate'"
    fi
    if [ -z "$bad" ]; then
        if [ "$seen_mv" -ne 1 ]; then missing="$missing marker_version"; fi
        if [ "$seen_fv" -ne 1 ]; then missing="$missing pgrust_format_version"; fi
        if [ "$seen_pg" -ne 1 ]; then missing="$missing pg_compat_version"; fi
        if [ "$seen_pgc" -ne 1 ]; then missing="$missing pg_control_version"; fi
        if [ "$seen_cat" -ne 1 ]; then missing="$missing catalog_version_no"; fi
        if [ "$seen_xlog" -ne 1 ]; then missing="$missing xlog_page_magic"; fi
        if [ "$seen_pgrc" -ne 1 ]; then missing="$missing pgrc_format_version"; fi
        if [ -n "$missing" ]; then
            bad="missing required field(s):$missing"
        fi
    fi

    if [ -z "$bad" ]; then
        case "$mv" in
            ''|*[!0-9]*) bad="invalid marker_version '$mv'"; status="invalid" ;;
            "$EXPECTED_PGRUST_MARKER_VERSION") ;;
            *)
                bad="unsupported marker_version=$mv (this preflight supports $EXPECTED_PGRUST_MARKER_VERSION)"
                status="incompatible"
                ;;
        esac
    fi
    if [ -z "$bad" ]; then
        case "$fv" in
            ''|*[!0-9]*) bad="invalid pgrust_format_version '$fv'"; status="invalid" ;;
            "$EXPECTED_PGRUST_FORMAT_VERSION") ;;
            *)
                if [ "$fv" -gt "$EXPECTED_PGRUST_FORMAT_VERSION" ]; then
                    bad="data directory uses newer pgrust_format_version=$fv (this release supports $EXPECTED_PGRUST_FORMAT_VERSION); dump/restore into a new cluster or use matching binaries"
                else
                    bad="data directory uses older pgrust_format_version=$fv (this release supports $EXPECTED_PGRUST_FORMAT_VERSION); dump/restore into a new cluster"
                fi
                status="incompatible"
                ;;
        esac
    fi
    if [ -z "$bad" ] && [ "$pg" != "$EXPECTED_PG_VERSION" ]; then
        bad="field pg_compat_version is '$pg', expected '$EXPECTED_PG_VERSION'"
        status="incompatible"
    fi
    if [ -z "$bad" ] && [ "$pgc" != "$EXPECTED_PG_CONTROL_VERSION" ]; then
        bad="field pg_control_version is '$pgc', expected '$EXPECTED_PG_CONTROL_VERSION'"
        status="incompatible"
    fi
    if [ -z "$bad" ] && [ "$cat" != "$EXPECTED_CATALOG_VERSION_NO" ]; then
        bad="field catalog_version_no is '$cat', expected '$EXPECTED_CATALOG_VERSION_NO'"
        status="incompatible"
    fi
    if [ -z "$bad" ]; then
        xlog_lc=$(printf '%s' "$xlog" | tr 'ABCDEF' 'abcdef')
        if [ "$xlog_lc" != "$EXPECTED_PGRUST_XLOG_PAGE_MAGIC" ]; then
            bad="field xlog_page_magic is '$xlog', expected '$EXPECTED_PGRUST_XLOG_PAGE_MAGIC'"
            status="incompatible"
        fi
    fi
    if [ -z "$bad" ] && [ "$pgrc" != "$EXPECTED_PGRUST_PGRC_FORMAT_VERSION" ]; then
        bad="field pgrc_format_version is '$pgrc', expected '$EXPECTED_PGRUST_PGRC_FORMAT_VERSION'"
        status="incompatible"
    fi

    if [ -n "$bad" ]; then
        PGRUST_FORMAT_STATUS=$status
        PGRUST_FORMAT_DETAIL="invalid PGRUST_FORMAT marker ($path): $bad"
        record "datadir.pgrust_format" FAIL "$PGRUST_FORMAT_DETAIL"
        return 0
    fi

    PGRUST_FORMAT_STATUS="valid"
    PGRUST_FORMAT_DETAIL="PGRUST_FORMAT marker valid: marker_version=$mv pgrust_format_version=$fv pg_compat_version=$pg pg_control_version=$pgc catalog_version_no=$cat xlog_page_magic=$xlog pgrc_format_version=$pgrc"
    record "datadir.pgrust_format" PASS "$PGRUST_FORMAT_DETAIL"
    return 0
}

if [ ! -d "$DATA_DIR" ]; then
    record "datadir.exists" FAIL "data directory does not exist: $DATA_DIR"
elif [ ! -r "$DATA_DIR" ]; then
    record "datadir.exists" FAIL "data directory is not readable: $DATA_DIR"
else
    DATA_DIR_OK=1
    DATA_DIR_CANON=$(cd "$DATA_DIR" && pwd -P)
    record "datadir.exists" PASS "data directory: $DATA_DIR_CANON"
fi

if [ "$DATA_DIR_OK" -eq 1 ]; then
    if stat_out=$(stat_mode_owner "$DATA_DIR_CANON" 2>/dev/null); then
        mode=$(printf '%s' "$stat_out" | awk '{ print $1 }')
        owner=$(printf '%s' "$stat_out" | awk '{ print $2 }')
        me=$(id -u 2>/dev/null || true)
        detail="mode=$mode owner_uid_gid=$owner checker_uid=${me:-unknown}"
        if [ "$mode" = "700" ]; then
            if [ -n "$me" ] && [ "${owner%%:*}" != "$me" ]; then
                record "datadir.permissions" WARN "$detail (owner differs from checker; ensure service user can read/write; mode 0700 expected)"
            else
                record "datadir.permissions" PASS "$detail"
            fi
        else
            record "datadir.permissions" WARN "$detail (operations baseline expects mode 0700, owned by postgres/service user)"
        fi
    else
        record "datadir.permissions" WARN "could not stat data directory permissions: $DATA_DIR_CANON"
    fi

    if [ ! -f "$DATA_DIR_CANON/PG_VERSION" ]; then
        record "datadir.pg_version" FAIL "missing PG_VERSION file: $DATA_DIR_CANON/PG_VERSION"
    elif [ ! -r "$DATA_DIR_CANON/PG_VERSION" ]; then
        record "datadir.pg_version" FAIL "PG_VERSION is not readable: $DATA_DIR_CANON/PG_VERSION"
    else
        PG_VERSION_FILE_VALUE=$(tr -d '\r\n' < "$DATA_DIR_CANON/PG_VERSION")
        major=$(printf '%s' "$PG_VERSION_FILE_VALUE" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\).*/\1/p')
        if [ -z "$major" ]; then
            record "datadir.pg_version" FAIL "PG_VERSION does not start with a number: '$PG_VERSION_FILE_VALUE'"
        elif [ "$major" != "$EXPECTED_PG_VERSION_FILE_MAJOR" ]; then
            record "datadir.pg_version" FAIL "PG_VERSION major is $major, expected $EXPECTED_PG_VERSION_FILE_MAJOR (PostgreSQL $EXPECTED_PG_VERSION layout)"
        else
            record "datadir.pg_version" PASS "PG_VERSION='$PG_VERSION_FILE_VALUE' (major $major matches PostgreSQL $EXPECTED_PG_VERSION layout)"
        fi
    fi

    if [ ! -d "$DATA_DIR_CANON/pg_wal" ]; then
        record "datadir.layout" FAIL "missing pg_wal directory (not a PostgreSQL/pgrust data directory?)"
    elif [ ! -d "$DATA_DIR_CANON/base" ]; then
        record "datadir.layout" FAIL "missing base directory (not a PostgreSQL/pgrust data directory?)"
    else
        wal_note="$DATA_DIR_CANON/pg_wal"
        if [ -L "$DATA_DIR_CANON/pg_wal" ]; then
            link=$(readlink "$DATA_DIR_CANON/pg_wal" 2>/dev/null || true)
            wal_note="$wal_note (symlink -> ${link:-?})"
        fi
        record "datadir.layout" PASS "base/ and pg_wal/ present; $wal_note"
    fi

    CONTROL_FILE="$DATA_DIR_CANON/global/pg_control"
    if [ ! -f "$CONTROL_FILE" ]; then
        record "datadir.control" FAIL "missing control file: $CONTROL_FILE"
        CONTROL_CRC_STATUS="error"
        CONTROL_CRC_DETAIL="control file missing: $CONTROL_FILE"
        record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
    elif [ ! -r "$CONTROL_FILE" ]; then
        record "datadir.control" FAIL "control file is not readable: $CONTROL_FILE"
        CONTROL_CRC_STATUS="error"
        CONTROL_CRC_DETAIL="control file is not readable: $CONTROL_FILE"
        record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
    else
        CTL_FILE_SIZE=$(wc -c < "$CONTROL_FILE" 2>/dev/null | tr -d ' ')
        case "$CTL_FILE_SIZE" in
            ''|*[!0-9]*)
                record "datadir.control" FAIL "could not determine control file size: $CONTROL_FILE"
                CTL_FILE_SIZE=""
                CONTROL_CRC_STATUS="error"
                CONTROL_CRC_DETAIL="could not determine control file size: $CONTROL_FILE"
                record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
                ;;
            *)
                if [ "$CTL_FILE_SIZE" -lt 296 ]; then
                    record "datadir.control" FAIL "control file is too small ($CTL_FILE_SIZE bytes; ControlFileData is 296 bytes)"
                    CONTROL_CRC_STATUS="error"
                    CONTROL_CRC_DETAIL="control file too small for CRC verification ($CTL_FILE_SIZE bytes; need at least 296)"
                    record "datadir.control_crc" FAIL "$CONTROL_CRC_DETAIL"
                else
                    check_control_file_crc "$CONTROL_FILE"
                    if CTL_SYSTEM_ID=$(read_le_u64_hex "$CONTROL_FILE" 0) \
                        && CTL_CONTROL_VERSION=$(read_le_u32 "$CONTROL_FILE" 8) \
                        && CTL_CATALOG_VERSION=$(read_le_u32 "$CONTROL_FILE" 12) \
                        && CTL_STATE=$(read_le_u32 "$CONTROL_FILE" 16) \
                        && CTL_WAL_LEVEL=$(read_le_u32 "$CONTROL_FILE" 172) \
                        && CTL_MAXALIGN=$(read_le_u32 "$CONTROL_FILE" 204) \
                        && CTL_BLCKSZ=$(read_le_u32 "$CONTROL_FILE" 216) \
                        && CTL_XLOG_SEG_SIZE=$(read_le_u32 "$CONTROL_FILE" 228) \
                        && CTL_FLOAT8BYVAL=$(read_u8 "$CONTROL_FILE" 248) \
                        && CTL_CHECKSUM_VERSION=$(read_le_u32 "$CONTROL_FILE" 252); then
                        if [ "$CTL_FILE_SIZE" -eq 8192 ]; then
                            record "datadir.control" PASS "control file parsed: size=$CTL_FILE_SIZE system_identifier=$CTL_SYSTEM_ID pg_control_version=$CTL_CONTROL_VERSION catalog_version_no=$CTL_CATALOG_VERSION"
                        else
                            record "datadir.control" WARN "control file parsed but size=$CTL_FILE_SIZE (PG_CONTROL_FILE_SIZE is 8192); system_identifier=$CTL_SYSTEM_ID"
                        fi
                    else
                        record "datadir.control" FAIL "could not parse control file fields (od failed or file truncated): $CONTROL_FILE"
                        CTL_CONTROL_VERSION=""
                        CTL_CATALOG_VERSION=""
                    fi
                fi
                ;;
        esac
    fi

    if [ -n "${CTL_CONTROL_VERSION:-}" ]; then
        if [ "$CTL_CONTROL_VERSION" = "$EXPECTED_PG_CONTROL_VERSION" ]; then
            record "datadir.control_version" PASS "pg_control_version=$CTL_CONTROL_VERSION"
        else
            record "datadir.control_version" FAIL "pg_control_version=$CTL_CONTROL_VERSION, expected $EXPECTED_PG_CONTROL_VERSION (server will refuse this cluster)"
        fi
    fi
    if [ -n "${CTL_CATALOG_VERSION:-}" ]; then
        if [ "$CTL_CATALOG_VERSION" = "$EXPECTED_CATALOG_VERSION_NO" ]; then
            record "datadir.catalog_version" PASS "catalog_version_no=$CTL_CATALOG_VERSION"
        else
            record "datadir.catalog_version" FAIL "catalog_version_no=$CTL_CATALOG_VERSION, expected $EXPECTED_CATALOG_VERSION_NO (server will refuse; dump/restore into a new cluster)"
        fi
    fi

    if [ -n "${CTL_MAXALIGN:-}" ] && [ -n "${CTL_BLCKSZ:-}" ] && [ -n "${CTL_XLOG_SEG_SIZE:-}" ] && [ -n "${CTL_FLOAT8BYVAL:-}" ]; then
        geometry_bad=""
        if [ "$CTL_MAXALIGN" != "$EXPECTED_MAXALIGN" ]; then
            geometry_bad="$geometry_bad maxAlign=$CTL_MAXALIGN(expected $EXPECTED_MAXALIGN)"
        fi
        if [ "$CTL_BLCKSZ" != "$EXPECTED_BLCKSZ" ]; then
            geometry_bad="$geometry_bad blcksz=$CTL_BLCKSZ(expected $EXPECTED_BLCKSZ)"
        fi
        if [ "$CTL_FLOAT8BYVAL" != "1" ]; then
            geometry_bad="$geometry_bad float8ByVal=$CTL_FLOAT8BYVAL(expected 1)"
        fi
        case "$CTL_XLOG_SEG_SIZE" in
            1048576|2097152|4194304|8388608|16777216|33554432|67108864|134217728|268435456|536870912|1073741824) ;;
            *) geometry_bad="$geometry_bad xlog_seg_size=$CTL_XLOG_SEG_SIZE(invalid)" ;;
        esac
        if [ -n "$geometry_bad" ]; then
            record "datadir.control_geometry" FAIL "invalid control geometry:$geometry_bad"
        else
            record "datadir.control_geometry" PASS "maxAlign=$CTL_MAXALIGN blcksz=$CTL_BLCKSZ xlog_seg_size=$CTL_XLOG_SEG_SIZE float8ByVal=$CTL_FLOAT8BYVAL"
        fi
    fi

    if [ -n "${CTL_CHECKSUM_VERSION:-}" ]; then
        if [ "$CTL_CHECKSUM_VERSION" = "$EXPECTED_DATA_CHECKSUM_VERSION" ]; then
            record "datadir.checksums" PASS "data checksums enabled (data_checksum_version=$CTL_CHECKSUM_VERSION)"
        elif [ "$CTL_CHECKSUM_VERSION" = "0" ]; then
            record "datadir.checksums" WARN "data checksums disabled (data_checksum_version=0); pgrust initdb defaults checksums on and the packaged bin/pg_checksums CLI can enable or verify checksums offline on a shut-down cluster"
        else
            record "datadir.checksums" FAIL "unknown data_checksum_version=$CTL_CHECKSUM_VERSION (expected 0 or $EXPECTED_DATA_CHECKSUM_VERSION)"
        fi
    fi

    check_pgrust_format_marker "$DATA_DIR_CANON"

    if [ -n "${CTL_STATE:-}" ]; then
        case "$CTL_STATE" in
            0) CTL_STATE_LABEL="starting up" ;;
            1) CTL_STATE_LABEL="shut down" ;;
            2) CTL_STATE_LABEL="shut down in recovery" ;;
            3) CTL_STATE_LABEL="shutting down" ;;
            4) CTL_STATE_LABEL="in crash recovery" ;;
            5) CTL_STATE_LABEL="in archive recovery" ;;
            6) CTL_STATE_LABEL="in production" ;;
            *) CTL_STATE_LABEL="unknown" ;;
        esac
        if [ "$CTL_STATE" = "1" ]; then
            record "datadir.state" PASS "control state=$CTL_STATE ($CTL_STATE_LABEL); wal_level=$CTL_WAL_LEVEL system_identifier=$CTL_SYSTEM_ID"
        else
            record "datadir.state" WARN "control state=$CTL_STATE ($CTL_STATE_LABEL), not cleanly shut down; stop gracefully before in-place upgrade or stopped-directory snapshot"
        fi
    fi

    PID_FILE="$DATA_DIR_CANON/postmaster.pid"
    if [ ! -e "$PID_FILE" ]; then
        record "service.running" PASS "no postmaster.pid present"
    else
        pid=""
        pid_dir_line=""
        if [ -r "$PID_FILE" ]; then
            pid=$(sed -n '1p' "$PID_FILE" | tr -d ' \r\n')
            pid_dir_line=$(sed -n '2p' "$PID_FILE" | tr -d '\r\n')
        fi
        pid_bad=0
        case "$pid" in
            ''|*[!0-9]*) pid_bad=1 ;;
        esac
        if [ "$pid_bad" -eq 1 ]; then
            record "service.running" WARN "postmaster.pid exists but PID is unreadable/invalid (stale lock?); verify no server is running; script will not modify it"
        elif kill -0 "$pid" 2>/dev/null; then
            record "service.running" WARN "postmaster.pid PID $pid is alive (server running); logical dump/pg_dump can run online, but stop gracefully before in-place upgrade/cutover (do not delete postmaster.pid)"
        else
            record "service.running" WARN "stale postmaster.pid PID $pid is not alive; verify no server is running and remove manually only after confirming; script will not modify data directory"
        fi
        if [ -n "$pid_dir_line" ] && [ "$pid_dir_line" != "$DATA_DIR_CANON" ]; then
            record "service.pid_datadir" WARN "postmaster.pid data_directory line '$pid_dir_line' differs from --data-dir '$DATA_DIR_CANON'"
        fi
    fi
fi

# --- Optional offline v0.3 columnar scan ------------------------------------

if [ "$SCAN_V03" -eq 1 ]; then
    if [ "$DATA_DIR_OK" -ne 1 ]; then
        record "datadir.columnar_v03" WARN "skipped: data directory not readable"
    elif [ ! -d "$DATA_DIR_CANON/base" ]; then
        record "datadir.columnar_v03" WARN "skipped: base/ directory missing"
    else
        total=0
        hits=0
        hit_names=""
        v03_candidates=$(find "$DATA_DIR_CANON/base" -mindepth 2 -maxdepth 2 -type f 2>/dev/null | LC_ALL=C sort)
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            base=$(basename "$f")
            case "$base" in
                [0-9]*)
                    case "$base" in
                        *.*) continue ;;
                    esac
                    ;;
                *) continue ;;
            esac
            total=$((total + 1))
            h=$(read_hex_bytes "$f" 0 8 || true)
            if [ "$h" = "3165726f74736263" ]; then
                hits=$((hits + 1))
                if [ "$hits" -le 5 ]; then
                    hit_names="$hit_names ${base}"
                fi
            fi
        done <<EOF
$v03_candidates
EOF
        if [ "$hits" -gt 0 ]; then
            record "datadir.columnar_v03" WARN "found $hits v0.3.x pgrcolumnar main-fork segment(s) (V1_MAGIC) among $total base/* files scanned:$hit_names; v0.4 refuses these tables (0A000) and requires dump with v0.3 tooling + restore into a new cluster"
        else
            record "datadir.columnar_v03" PASS "no v0.3 pgrcolumnar V1_MAGIC main-fork segment found among $total base/* files scanned (default tablespace base/ only)"
        fi
    fi
elif [ -n "${DATA_DIR_CANON:-}" ] && [ -d "$DATA_DIR_CANON/base" ]; then
    record "datadir.columnar_v03" WARN "offline v0.3 columnar magic scan not run; pass --scan-v03-columnar or run online SQL checks (v0.4 FORMAT_VERSION=1; v0.3 tables require dump/restore)"
fi

# --- Disk space checks ------------------------------------------------------

if [ "$DATA_DIR_OK" -eq 1 ]; then
    check_disk_space "disk.datadir" "$DATA_DIR_CANON" "$MIN_FREE_MB"
fi
idx=0
while [ "$idx" -lt "$TARGET_DIRS_COUNT" ]; do
    target=${TARGET_DIRS[$idx]}
    if existing=$(nearest_existing_dir "$target"); then
        check_disk_space "disk.target.$idx" "$existing" "$MIN_FREE_MB"
    else
        record "disk.target.$idx" FAIL "could not find an existing parent directory for target path: $target"
    fi
    idx=$((idx + 1))
done

# --- Optional online read-only SQL checks -----------------------------------

find_psql_online() {
    local candidate
    if [ -n "$PG_BIN" ]; then
        candidate="${PG_BIN%/}/psql"
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    if candidate=$(command -v psql 2>/dev/null) && [ -n "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    if [ -n "$PGRUST_BIN" ]; then
        candidate="${PGRUST_BIN%/}/psql"
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    return 1
}

online_psql() {
    local db=$1
    shift
    PGCONNECT_TIMEOUT="$CONNECT_TIMEOUT" "$PSQL_ONLINE" -X -w -v ON_ERROR_STOP=1 -At \
        ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} -d "$db" "$@"
}

if [ "$OFFLINE" -eq 1 ]; then
    record "online.checks" WARN "skipped (--offline); encodings, columnar tables, installed extensions, roles/tablespaces/slots not verified online"
elif ! PSQL_ONLINE=$(find_psql_online); then
    record "online.checks" WARN "skipped (psql not found); pass --pg-bin or install official PG18 client tools for online checks"
    PSQL_ONLINE=""
else
    CONN_ARGS=()
    if [ -n "$HOST" ]; then
        CONN_ARGS[${#CONN_ARGS[@]}]=-h
        CONN_ARGS[${#CONN_ARGS[@]}]=$HOST
    fi
    if [ -n "$PORT" ]; then
        CONN_ARGS[${#CONN_ARGS[@]}]=-p
        CONN_ARGS[${#CONN_ARGS[@]}]=$PORT
    fi
    if [ -n "$DBUSER" ]; then
        CONN_ARGS[${#CONN_ARGS[@]}]=-U
        CONN_ARGS[${#CONN_ARGS[@]}]=$DBUSER
    fi

    if ! ping_out=$(online_psql "$DB" -c "SELECT 1" 2>&1); then
        record "online.checks" WARN "server not reachable on db '$DB' (host=${HOST:-<libpq-default>} port=${PORT:-<libpq-default>} user=${DBUSER:-<libpq-default>}); online checks skipped: $(first_line "$ping_out")"
    else
        ONLINE_REACHED=1
        if ! meta=$(online_psql "$DB" -c "SELECT current_setting('server_version'), current_setting('server_version_num'), version()" 2>&1); then
            record "online.server_version" WARN "could not query server version: $(first_line "$meta")"
        else
            SERVER_VERSION=$(printf '%s\n' "$meta" | awk -F'|' 'NR==1 { print $1 }')
            SERVER_VERSION_NUM=$(printf '%s\n' "$meta" | awk -F'|' 'NR==1 { print $2 }')
            version_banner=$(printf '%s\n' "$meta" | awk -F'|' 'NR==1 { print $3 }')
            case "$version_banner" in
                *pgrust*) SERVER_FLAVOR="pgrust" ;;
                *) SERVER_FLAVOR="native-or-unknown" ;;
            esac
            case "$SERVER_VERSION_NUM" in
                18[0-9][0-9][0-9][0-9]) num_ok=1 ;;
                *) num_ok=0 ;;
            esac
            if [ "$num_ok" -eq 0 ]; then
                record "online.server_version" FAIL "server_version_num='$SERVER_VERSION_NUM' is not PostgreSQL 18 compatible (server_version='$SERVER_VERSION', flavor=$SERVER_FLAVOR)"
            elif [ "$SERVER_VERSION" = "$EXPECTED_PG_VERSION" ]; then
                record "online.server_version" PASS "server_version=$SERVER_VERSION server_version_num=$SERVER_VERSION_NUM flavor=$SERVER_FLAVOR"
            else
                record "online.server_version" WARN "server reports version $SERVER_VERSION (num $SERVER_VERSION_NUM, flavor=$SERVER_FLAVOR); policy baseline is PostgreSQL $EXPECTED_PG_VERSION"
            fi
            record "online.flavor" PASS "version() flavor=$SERVER_FLAVOR banner=$(first_line "$version_banner")"
        fi

        if ! dd_out=$(online_psql "$DB" -c "SHOW data_directory" 2>&1); then
            record "online.data_directory" WARN "could not read data_directory via SQL: $(first_line "$dd_out")"
        else
            dd_out=$(printf '%s' "$dd_out" | tr -d '\r\n')
            if [ "$DATA_DIR_OK" -eq 1 ]; then
                if [ -n "$dd_out" ] && [ -d "$dd_out" ] && [ "$(cd "$dd_out" && pwd -P)" = "$DATA_DIR_CANON" ]; then
                    record "online.data_directory" PASS "connected server data_directory matches --data-dir: $dd_out"
                elif [ "$dd_out" = "$DATA_DIR_CANON" ]; then
                    record "online.data_directory" PASS "connected server data_directory matches --data-dir: $dd_out"
                else
                    record "online.data_directory" FAIL "connected server reports data_directory='$dd_out' but --data-dir is '$DATA_DIR_CANON' (wrong server?)"
                fi
            else
                record "online.data_directory" PASS "connected server data_directory=$dd_out"
            fi
        fi

        if recovery=$(online_psql "$DB" -c "SELECT pg_is_in_recovery()" 2>&1); then
            recovery=$(printf '%s' "$recovery" | tr -d '[:space:]')
            if [ "$recovery" = "t" ] || [ "$recovery" = "true" ]; then
                record "online.recovery" WARN "server is in recovery/standby (pg_is_in_recovery=$recovery); logical dump is read-only, but do not treat a standby as an upgrade target"
            else
                record "online.recovery" PASS "server is not in recovery (pg_is_in_recovery=$recovery)"
            fi
        else
            record "online.recovery" WARN "could not query pg_is_in_recovery(): $(first_line "$recovery")"
        fi

        if dc_out=$(online_psql "$DB" -c "SHOW data_checksums" 2>&1); then
            dc_out=$(printf '%s' "$dc_out" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
            if [ -n "${CTL_CHECKSUM_VERSION:-}" ]; then
                if { [ "$CTL_CHECKSUM_VERSION" = "1" ] && [ "$dc_out" = "on" ]; } || { [ "$CTL_CHECKSUM_VERSION" = "0" ] && [ "$dc_out" = "off" ]; }; then
                    record "online.checksums" PASS "SHOW data_checksums=$dc_out matches control data_checksum_version=$CTL_CHECKSUM_VERSION"
                else
                    record "online.checksums" WARN "SHOW data_checksums=$dc_out does not match control data_checksum_version=$CTL_CHECKSUM_VERSION"
                fi
            else
                record "online.checksums" PASS "SHOW data_checksums=$dc_out"
            fi
        else
            record "online.checksums" WARN "could not query SHOW data_checksums: $(first_line "$dc_out")"
        fi

        if enc_out=$(online_psql "$DB" -c "SELECT datname || '=' || pg_encoding_to_char(encoding) FROM pg_database WHERE encoding <> 6 ORDER BY 1" 2>&1); then
            if [ -n "$(printf '%s' "$enc_out" | tr -d '[:space:]')" ]; then
                record "online.encoding" WARN "non-UTF8 database(s) present: $(first_line "$enc_out"); pgrust v0.4 accepts UTF8 only; restore into a UTF8 target after conversion testing"
            else
                record "online.encoding" PASS "all databases use UTF8"
            fi
        else
            record "online.encoding" WARN "could not query database encodings: $(first_line "$enc_out")"
        fi

        if roles_out=$(online_psql "$DB" -c "SELECT count(*) FROM pg_roles WHERE oid >= 16384" 2>&1); then
            roles_out=$(printf '%s' "$roles_out" | tr -d '[:space:]')
            case "$roles_out" in
                ''|*[!0-9]*) record "online.roles" WARN "unexpected pg_roles count output: '$roles_out'" ;;
                0) record "online.roles" PASS "no non-builtin roles" ;;
                *) record "online.roles" WARN "$roles_out non-builtin role(s) present; logical_upgrade.sh does not restore globals/roles; dump/restore pg_dumpall --globals-only separately" ;;
            esac
        else
            record "online.roles" WARN "could not query pg_roles: $(first_line "$roles_out")"
        fi

        if ts_out=$(online_psql "$DB" -c "SELECT count(*) FROM pg_tablespace WHERE oid >= 16384" 2>&1); then
            ts_out=$(printf '%s' "$ts_out" | tr -d '[:space:]')
            case "$ts_out" in
                ''|*[!0-9]*) record "online.tablespaces" WARN "unexpected pg_tablespace count output: '$ts_out'" ;;
                0) record "online.tablespaces" PASS "no user-created tablespaces" ;;
                *) record "online.tablespaces" WARN "$ts_out user-created tablespace(s) present; pg_restore --no-tablespaces does not recreate tablespaces" ;;
            esac
        else
            record "online.tablespaces" WARN "could not query pg_tablespace: $(first_line "$ts_out")"
        fi

        if slot_out=$(online_psql "$DB" -c "SELECT count(*) FROM pg_replication_slots" 2>&1); then
            slot_out=$(printf '%s' "$slot_out" | tr -d '[:space:]')
            case "$slot_out" in
                ''|*[!0-9]*) record "online.replication_slots" WARN "unexpected pg_replication_slots count output: '$slot_out'" ;;
                0) record "online.replication_slots" PASS "no replication slots" ;;
                *) record "online.replication_slots" WARN "$slot_out replication slot(s) present; logical dump/restore does not preserve slots or subscriptions" ;;
            esac
        else
            record "online.replication_slots" WARN "could not query pg_replication_slots: $(first_line "$slot_out")"
        fi

        if db_list=$(online_psql "$DB" -c "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1" 2>&1); then
            columnar_total=0
            columnar_names=""
            ext_total=0
            ext_mismatch=0
            ext_mismatch_names=""
            db_count=0
            while IFS= read -r dbname; do
                [ -n "$dbname" ] || continue
                db_count=$((db_count + 1))
                if col_out=$(online_psql "$dbname" -c "SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_am am ON am.oid = c.relam WHERE c.relkind IN ('r','p') AND am.amname = 'pgrcolumnar' AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg_%' ORDER BY 1" 2>/dev/null); then
                    while IFS= read -r tname; do
                        [ -n "$tname" ] || continue
                        columnar_total=$((columnar_total + 1))
                        if [ "$columnar_total" -le 10 ]; then
                            columnar_names="$columnar_names $dbname:$tname"
                        fi
                    done <<EOF
$col_out
EOF
                else
                    record "online.columnar.$dbname" WARN "could not query pgrcolumnar tables in database '$dbname'"
                fi
                if ext_out=$(online_psql "$dbname" -c "SELECT extname || '|' || extversion FROM pg_extension ORDER BY extname" 2>/dev/null); then
                    while IFS= read -r extrow; do
                        [ -n "$extrow" ] || continue
                        extname=${extrow%%|*}
                        extver=${extrow#*|}
                        ext_total=$((ext_total + 1))
                        if [ "$CONTROL_COUNT" -gt 0 ]; then
                            if defver=$(control_default_version "$extname"); then
                                if [ "$extver" != "$defver" ]; then
                                    ext_mismatch=$((ext_mismatch + 1))
                                    if [ "$ext_mismatch" -le 10 ]; then
                                        ext_mismatch_names="$ext_mismatch_names $dbname:$extname=$extver(default=$defver)"
                                    fi
                                fi
                            fi
                        fi
                    done <<EOF
$ext_out
EOF
                else
                    record "online.extensions.$dbname" WARN "could not query pg_extension in database '$dbname'"
                fi
            done <<EOF
$db_list
EOF
            if [ "$columnar_total" -gt 0 ]; then
                record "online.columnar" PASS "$columnar_total pgrcolumnar table(s) across $db_count database(s):$columnar_names (v0.4 FORMAT_VERSION=1; v0.3 tables require dump with v0.3 tooling + restore)"
            elif [ "$db_count" -gt 0 ]; then
                record "online.columnar" PASS "no pgrcolumnar tables found across $db_count connectable database(s)"
            else
                record "online.columnar" WARN "no connectable non-template databases found"
            fi
            if [ "$CONTROL_COUNT" -gt 0 ]; then
                if [ "$ext_mismatch" -gt 0 ]; then
                    record "online.extensions" WARN "$ext_mismatch installed extension(s) differ from target share default_version across $db_count database(s):$ext_mismatch_names (review ALTER EXTENSION UPDATE paths and restore compatibility)"
                else
                    record "online.extensions" PASS "$ext_total installed extension row(s) across $db_count database(s); all checked versions match available control default_version"
                fi
            else
                record "online.extensions" WARN "$ext_total installed extension row(s) across $db_count database(s); no extension control files available to compare default versions"
            fi
        else
            record "online.columnar" WARN "could not list databases: $(first_line "$db_list")"
        fi
    fi
fi


# --- Summary ----------------------------------------------------------------

if [ "$SUMMARY_FAIL" -gt 0 ]; then
    OVERALL="FAIL"
elif [ "$SUMMARY_WARN" -gt 0 ]; then
    OVERALL="WARN"
else
    OVERALL="PASS"
fi
GENERATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

if [ "$JSON" -eq 1 ]; then
    printf '{\n'
    printf '  "tool": "%s",\n' "$(json_escape "$SCRIPT_NAME")"
    printf '  "generated_at_utc": "%s",\n' "$(json_escape "$GENERATED_AT")"
    printf '  "data_dir": "%s",\n' "$(json_escape "${DATA_DIR_CANON:-$DATA_DIR}")"
    printf '  "summary": {"pass": %s, "warn": %s, "fail": %s, "result": "%s"},\n' \
        "$SUMMARY_PASS" "$SUMMARY_WARN" "$SUMMARY_FAIL" "$OVERALL"
    printf '  "metadata": {\n'
    printf '    "pg_version_file": "%s",\n' "$(json_escape "$PG_VERSION_FILE_VALUE")"
    printf '    "pgrust_format_status": "%s",\n' "$(json_escape "$PGRUST_FORMAT_STATUS")"
    printf '    "pgrust_format_detail": "%s",\n' "$(json_escape "$PGRUST_FORMAT_DETAIL")"
    printf '    "control_crc_status": "%s",\n' "$(json_escape "$CONTROL_CRC_STATUS")"
    printf '    "control_crc_detail": "%s",\n' "$(json_escape "$CONTROL_CRC_DETAIL")"
    printf '    "pg_controldata_path": "%s",\n' "$(json_escape "$CONTROLDATA_TOOL_PATH")"
    printf '    "pg_controldata_version": "%s",\n' "$(json_escape "$CONTROLDATA_TOOL_VERSION")"
    printf '    "pg_checksums_path": "%s",\n' "$(json_escape "$CHECKSUMS_TOOL_PATH")"
    printf '    "pg_checksums_version": "%s",\n' "$(json_escape "$CHECKSUMS_TOOL_VERSION")"
    printf '    "pg_waldump_path": "%s",\n' "$(json_escape "$WALDUMP_TOOL_PATH")"
    printf '    "pg_waldump_version": "%s",\n' "$(json_escape "$WALDUMP_TOOL_VERSION")"
    printf '    "system_identifier": "%s",\n' "$(json_escape "$CTL_SYSTEM_ID")"
    printf '    "pg_control_version": "%s",\n' "$(json_escape "$CTL_CONTROL_VERSION")"
    printf '    "catalog_version_no": "%s",\n' "$(json_escape "$CTL_CATALOG_VERSION")"
    printf '    "control_state": "%s",\n' "$(json_escape "$CTL_STATE")"
    printf '    "control_state_label": "%s",\n' "$(json_escape "$CTL_STATE_LABEL")"
    printf '    "wal_level": "%s",\n' "$(json_escape "$CTL_WAL_LEVEL")"
    printf '    "max_align": "%s",\n' "$(json_escape "$CTL_MAXALIGN")"
    printf '    "blcksz": "%s",\n' "$(json_escape "$CTL_BLCKSZ")"
    printf '    "xlog_seg_size": "%s",\n' "$(json_escape "$CTL_XLOG_SEG_SIZE")"
    printf '    "float8_byval": "%s",\n' "$(json_escape "$CTL_FLOAT8BYVAL")"
    printf '    "data_checksum_version": "%s",\n' "$(json_escape "$CTL_CHECKSUM_VERSION")"
    printf '    "target_pgrust_version": "%s",\n' "$(json_escape "$TARGET_PGRUST_VERSION")"
    printf '    "target_initdb_version": "%s",\n' "$(json_escape "$TARGET_INITDB_VERSION")"
    printf '    "current_pgrust_version": "%s",\n' "$(json_escape "$CURRENT_PGRUST_VERSION")"
    printf '    "current_initdb_version": "%s",\n' "$(json_escape "$CURRENT_INITDB_VERSION")"
    printf '    "pg_dump_version": "%s",\n' "$(json_escape "$PG_DUMP_VERSION_LINE")"
    printf '    "pg_restore_version": "%s",\n' "$(json_escape "$PG_RESTORE_VERSION_LINE")"
    printf '    "psql_version": "%s",\n' "$(json_escape "$PSQL_VERSION_LINE")"
    printf '    "pg_dumpall_version": "%s",\n' "$(json_escape "$PG_DUMPALL_VERSION_LINE")"
    printf '    "share_dir": "%s",\n' "$(json_escape "$FOUND_SHARE_DIR")"
    printf '    "extension_control_count": "%s",\n' "$(json_escape "$CONTROL_COUNT")"
    printf '    "online_reached": %s,\n' "$([ "$ONLINE_REACHED" -eq 1 ] && printf true || printf false)"
    printf '    "server_version": "%s",\n' "$(json_escape "$SERVER_VERSION")"
    printf '    "server_version_num": "%s",\n' "$(json_escape "$SERVER_VERSION_NUM")"
    printf '    "server_flavor": "%s"\n' "$(json_escape "$SERVER_FLAVOR")"
    printf '  },\n'
    printf '  "checks": [\n'
    i=0
    while [ "$i" -lt "$CHECK_COUNT" ]; do
        comma=","
        if [ "$i" -eq $((CHECK_COUNT - 1)) ]; then
            comma=""
        fi
        printf '    {"id": "%s", "status": "%s", "detail": "%s"}%s\n' \
            "$(json_escape "${CHECK_IDS[$i]}")" \
            "$(json_escape "${CHECK_STATUSES[$i]}")" \
            "$(json_escape "${CHECK_DETAILS[$i]}")" \
            "$comma"
        i=$((i + 1))
    done
    printf '  ]\n'
    printf '}\n'
else
    printf '\n=== Preflight summary ===\n'
    printf 'PASS: %s\n' "$SUMMARY_PASS"
    printf 'WARN: %s\n' "$SUMMARY_WARN"
    printf 'FAIL: %s\n' "$SUMMARY_FAIL"
    printf 'RESULT: %s\n' "$OVERALL"
fi

if [ "$SUMMARY_FAIL" -gt 0 ]; then
    exit 1
fi
if [ "$STRICT" -eq 1 ] && [ "$SUMMARY_WARN" -gt 0 ]; then
    exit 1
fi
exit 0
