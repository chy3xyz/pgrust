#!/usr/bin/env bash
# Offline tests for scripts/ops/backup_cadence.sh. Uses real OpenSSL for the
# encrypted fixtures, stub PostgreSQL 18 binaries for restore_drill.sh, and
# fixed --now-epoch values; no server, Docker, network, or real data required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
CADENCE="$SCRIPT_DIR/backup_cadence.sh"
RESTORE="$SCRIPT_DIR/restore_drill.sh"
HMAC_HELPER="$SCRIPT_DIR/hmac_sha256_file.pl"

usage() {
    cat <<'EOF'
Usage: test_backup_cadence.sh [--help]

Run offline tests for backup cadence verification, RPO/retention checks,
offsite/checksum/metadata negatives, restore drill recording, report schemas,
history JSONL append, and passphrase redaction.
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
if [ ! -f "$CADENCE" ] || [ ! -f "$RESTORE" ]; then
    printf '%s: error: missing backup_cadence.sh or restore_drill.sh in %s\n' "$SCRIPT_NAME" "$SCRIPT_DIR" >&2
    exit 1
fi
if ! command -v openssl >/dev/null 2>&1; then
    printf '%s: error: openssl is required to run cadence tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: error: python3 is required to validate JSON reports\n' "$SCRIPT_NAME" >&2
    exit 1
fi
REAL_OPENSSL=$(command -v openssl)

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset BACKUP_DIR BACKUP_COMPRESS BACKUP_KEEP BACKUP_ENCRYPT
unset BACKUP_ENCRYPT_PASSPHRASE_FILE BACKUP_OFFSITE_DIR BACKUP_OFFSITE_KEEP
unset BACKUP_CADENCE_MAX_AGE_SECONDS BACKUP_CADENCE_MIN_KEEP
unset BACKUP_CADENCE_HISTORY_FILE BACKUP_CADENCE_REQUIRE_ENCRYPTION
unset BACKUP_CADENCE_NOW_EPOCH OPENSSL_BIN RESTORE_DRILL_MODE RESTORE_DRILL_IMAGE

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-backup-cadence-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM
umask 077

PASS_COUNT=0
FAIL_COUNT=0
ALL_LOG="$TMPROOT/test.log"
: > "$ALL_LOG"
LAST_OUT=""
LAST_RC=0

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
    printf '%s\n' "$LAST_OUT" >> "$ALL_LOG"
}

expect_ok() {
    local case_name=$1
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$case_name" "expected success, rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$case_name"
}

expect_rc() {
    local case_name=$1 want_rc=$2
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$case_name"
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

assert_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output" "$hay" ;;
    esac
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

assert_tmp_empty() {
    local case_name=$1 dir=$2
    local found
    found=$(find "$dir" -mindepth 1 -print 2>/dev/null || true)
    if [ -n "$found" ]; then
        fail "$case_name" "temporary directory not cleaned up" "$found"
    fi
}

assert_no_secret() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -f "$p" ]; then
            if grep -a -q -- "$SECRET" "$p" 2>/dev/null || grep -a -q -- "$WRONG_SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "passphrase leaked in file: $p"
            fi
        elif [ -d "$p" ]; then
            if grep -a -R -q -- "$SECRET" "$p" 2>/dev/null || grep -a -R -q -- "$WRONG_SECRET" "$p" 2>/dev/null; then
                fail "$case_name" "passphrase leaked under directory: $p"
            fi
        fi
    done
}

sha256_of() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    else
        shasum -a 256 "$file" | awk '{print $1}'
    fi
}

json_check() {
    local case_name=$1 report=$2 expr=$3
    if ! python3 - "$report" "$expr" <<'PY' >>"$ALL_LOG" 2>&1
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
expr = sys.argv[2]
if not eval(expr, {"__builtins__": {}, "len": len, "float": float, "any": any}, {"d": data}):  # noqa: S307 - test assertion
    raise SystemExit("JSON assertion failed: %s\n%s" % (expr, json.dumps(data, indent=2)))
PY
    then
        fail "$case_name" "JSON report assertion failed: $expr" "$(cat "$report" 2>/dev/null || true)"
    fi
}

# --- Stub PostgreSQL 18 tools ------------------------------------------------

PG_BIN="$TMPROOT/pgbin"
mkdir -p "$PG_BIN"

cat > "$PG_BIN/psql" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    if [ "$arg" = "--version" ]; then
        echo "psql (PostgreSQL) 18.7"
        exit 0
    fi
done
sql=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-c" ]; then
        sql=$arg
    fi
    prev=$arg
done
case "$sql" in
    "CREATE DATABASE"*)
        exit 0
        ;;
    "SELECT 1")
        echo "1"
        exit 0
        ;;
    "SELECT version()")
        echo "PostgreSQL 18.7 (stub)"
        exit 0
        ;;
esac
case "$sql" in
    *'FROM "public"."items"'*)
        case "$sql" in
            *"count(*)"*) echo "${STUB_ITEMS_ROWS:-3}"; exit 0 ;;
            *md5*) echo "${STUB_ITEMS_CHECKSUM:-0123456789abcdef0123456789abcdef}"; exit 0 ;;
        esac
        ;;
    *'FROM "public"."events"'*)
        case "$sql" in
            *"count(*)"*) echo "${STUB_EVENTS_ROWS:-2}"; exit 0 ;;
            *md5*) echo "${STUB_EVENTS_CHECKSUM:-fedcba9876543210fedcba9876543210}"; exit 0 ;;
        esac
        ;;
esac
case "$sql" in
    *false*|*FALSE*)
        echo "f"
        exit 0
        ;;
    *"SELECT true"*|*"SELECT TRUE"*)
        echo "t"
        exit 0
        ;;
esac
if [ -n "${STUB_SQL_FAIL:-}" ] && [[ "$sql" == *"$STUB_SQL_FAIL"* ]]; then
    echo "ERROR: simulated SQL failure" >&2
    exit 1
fi
echo "t"
EOF

cat > "$PG_BIN/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "initdb (PostgreSQL) 18.7"
    exit 0
fi
datadir=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-D" ]; then
        datadir=$arg
    fi
    prev=$arg
done
[ -n "$datadir" ] && [ -d "$datadir" ] || exit 1
: > "$datadir/postgresql.conf"
echo "18" > "$datadir/PG_VERSION"
exit 0
EOF

cat > "$PG_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "postgres (PostgreSQL) 18.7"
    exit 0
fi
datadir=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-D" ]; then
        datadir=$arg
    fi
    prev=$arg
done
[ -n "$datadir" ] && [ -d "$datadir" ] || exit 1
# Background processes started by non-interactive shells ignore SIGINT, so
# exit shortly on our own: restore_drill only needs psql reachability, and
# its cleanup wait loop observes the exit instead of waiting 10s for SIGINT.
trap 'exit 0' TERM
sleep 0.5
exit 0
EOF

cat > "$PG_BIN/pg_restore" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_restore (PostgreSQL) 18.7"
    exit 0
fi
list_mode=0
last=""
for arg in "$@"; do
    case "$arg" in
        --list|--list=*) list_mode=1 ;;
    esac
    last=$arg
done
file=$last
if [ ! -f "$file" ] || [ "$(head -n 1 "$file" 2>/dev/null || true)" != "PGDMP-STUB" ]; then
    echo "pg_restore: error: input file does not appear to be a valid archive" >&2
    exit 1
fi
if [ "$list_mode" -eq 1 ]; then
    exit 0
fi
if [ "${STUB_RESTORE_FAIL:-0}" = "1" ]; then
    echo "pg_restore: error: simulated restore failure" >&2
    exit 1
fi
if [ -n "${STUB_RESTORE_SLEEP:-}" ]; then
    sleep "$STUB_RESTORE_SLEEP"
fi
exit 0
EOF

chmod +x "$PG_BIN/psql" "$PG_BIN/initdb" "$PG_BIN/postgres" "$PG_BIN/pg_restore"

# --- Keys and fixture helpers ------------------------------------------------

SECRET="S3cr3t-W182-Cadence-Passphrase-DoNotLeak"
WRONG_SECRET="Wr0ng-W182-Cadence-Passphrase-DoNotLeak"
KEY_DIR="$TMPROOT/keys"
mkdir -p "$KEY_DIR"
chmod 700 "$KEY_DIR"
KEY_FILE="$KEY_DIR/backup.key"
WRONG_KEY_FILE="$KEY_DIR/wrong.key"
printf '%s\n' "$SECRET" > "$KEY_FILE"
printf '%s\n' "$WRONG_SECRET" > "$WRONG_KEY_FILE"
chmod 600 "$KEY_FILE" "$WRONG_KEY_FILE"

FIXED_TS=20261223T120000Z
FIXED_ISO=2026-12-23T12:00:00Z
FIXED_EPOCH=$(date -u -d "2026-12-23T12:00:00Z" +%s 2>/dev/null || \
    date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "2026-12-23T12:00:00Z" +%s)
AGE_NOW=$((FIXED_EPOCH + 120))
ITEMS_CHECKSUM=0123456789abcdef0123456789abcdef

build_meta_body() {
    local dir=$1 base=$2 enc=$3 sha=$4 bytes=$5
    printf 'format=pgrust-backup-metadata-v1\n'
    printf 'backup_file=%s\n' "$base"
    printf 'backup_path=%s/%s\n' "$dir" "$base"
    printf 'created_at_utc=%s\n' "$FIXED_ISO"
    printf 'started_at_utc=%s\n' "$FIXED_ISO"
    printf 'finished_at_utc=%s\n' "$FIXED_ISO"
    printf 'duration_seconds=0\n'
    printf 'database=appdb\n'
    printf 'host=/tmp/stub-socket\n'
    printf 'port=55432\n'
    printf 'user=postgres\n'
    printf 'server_version_num=180007\n'
    printf 'server_version=PostgreSQL 18.7\n'
    printf 'pg_dump_version=pg_dump (PostgreSQL) 18.7\n'
    printf 'pg_dump_path=%s/pg_dump\n' "$PG_BIN"
    printf 'compress=gzip:6\n'
    printf 'dump_bytes=%s\n' "$bytes"
    printf 'sha256=%s\n' "$sha"
    if [ "$enc" -eq 1 ]; then
        printf 'encryption=openssl-aes-256-cbc\n'
        printf 'cipher=aes-256-cbc\n'
        printf 'kdf=pbkdf2\n'
        printf 'kdf_iter=200000\n'
        printf 'kdf_digest=sha256\n'
        printf 'salted=yes\n'
        printf 'plaintext_format=pg_dump-custom\n'
    fi
}

# make_set DIR BASE PAYLOAD ENC(0|1)
make_set() {
    local dir=$1 base=$2 payload=$3 enc=$4 sha bytes mac
    mkdir -p "$dir"
    chmod 700 "$dir"
    if [ "$enc" -eq 1 ]; then
        printf 'PGDMP-STUB\n%s\n' "$payload" | \
            "$REAL_OPENSSL" enc -aes-256-cbc -salt -pbkdf2 -iter 200000 -md sha256 \
            -pass "file:$KEY_FILE" -out "$dir/$base" 2>/dev/null
    else
        printf 'PGDMP-STUB\n%s\n' "$payload" > "$dir/$base"
    fi
    chmod 600 "$dir/$base"
    sha=$(sha256_of "$dir/$base")
    bytes=$(wc -c < "$dir/$base" | tr -d ' ')
    printf '%s  %s\n' "$sha" "$base" > "$dir/$base.sha256"
    if [ "$enc" -eq 1 ]; then
        mac=$(build_meta_body "$dir" "$base" "$enc" "$sha" "$bytes" \
            | perl "$HMAC_HELPER" --key-file "$KEY_FILE" --key-mode passphrase \
                --data "$dir/$base" --context-file -) || exit 1
        {
            build_meta_body "$dir" "$base" "$enc" "$sha" "$bytes"
            printf 'mac_alg=hmac-sha256\n'
            printf 'ciphertext_mac=%s\n' "$mac"
        } > "$dir/$base.meta"
    else
        build_meta_body "$dir" "$base" "$enc" "$sha" "$bytes" > "$dir/$base.meta"
    fi
    chmod 600 "$dir/$base.sha256" "$dir/$base.meta"
}

# make_set_independent DIR BASE PAYLOAD MAC_KEY_FILE MAC_KEY_ID
# Builds an encrypted backup set using the W230 independent MAC key v3 path.
make_set_independent() {
    local dir=$1 base=$2 payload=$3 macfile=$4 macid=$5 sha bytes mac
    mkdir -p "$dir"
    chmod 700 "$dir"
    printf 'PGDMP-STUB\n%s\n' "$payload" | \
        "$REAL_OPENSSL" enc -aes-256-cbc -salt -pbkdf2 -iter 200000 -md sha256 \
        -pass "file:$KEY_FILE" -out "$dir/$base" 2>/dev/null
    chmod 600 "$dir/$base"
    sha=$(sha256_of "$dir/$base")
    bytes=$(wc -c < "$dir/$base" | tr -d ' ')
    printf '%s  %s\n' "$sha" "$base" > "$dir/$base.sha256"
    mac=$({ build_meta_body "$dir" "$base" 1 "$sha" "$bytes"; \
            printf 'mac_key_source=independent\n'; printf 'mac_key_id=%s\n' "$macid"; } \
        | perl "$HMAC_HELPER" --mac-key-file "$macfile" --data "$dir/$base" --context-file -) || exit 1
    {
        build_meta_body "$dir" "$base" 1 "$sha" "$bytes"
        printf 'mac_key_source=independent\n'
        printf 'mac_key_id=%s\n' "$macid"
        printf 'mac_alg=hmac-sha256\n'
        printf 'ciphertext_mac=%s\n' "$mac"
    } > "$dir/$base.meta"
    chmod 600 "$dir/$base.sha256" "$dir/$base.meta"
}

# append_manifest OFFSITE BASE ENC STATUS
append_manifest() {
    local off=$1 base=$2 enc=$3 status=$4 sha bytes enc_field
    sha=$(sha256_of "$off/$base")
    bytes=$(wc -c < "$off/$base" | tr -d ' ')
    if [ "$enc" -eq 1 ]; then enc_field=openssl-aes-256-cbc; else enc_field=none; fi
    if [ ! -e "$off/offsite-manifest.tsv" ]; then
        printf '# format=pgrust-offsite-manifest-v1\n' > "$off/offsite-manifest.tsv"
        printf '# verified_at_utc\tbackup_file\tsha256\tbytes\tencryption\tstatus\tsource_dir\n' >> "$off/offsite-manifest.tsv"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$FIXED_ISO" "$base" "$sha" "$bytes" "$enc_field" "$status" "$TMPROOT/local" \
        >> "$off/offsite-manifest.tsv"
    chmod 600 "$off/offsite-manifest.tsv"
}

# new_pair NAME [BASE] [ENC] [PAYLOAD] -> CASE_LOCAL CASE_OFF CASE_BASE
new_pair() {
    local name=$1 base=${2:-appdb_${FIXED_TS}.dump.enc}
    local enc=${3:-1} payload=${4:-fixture-$name}
    CASE_LOCAL="$TMPROOT/$name/local"
    CASE_OFF="$TMPROOT/$name/offsite"
    CASE_BASE=$base
    make_set "$CASE_LOCAL" "$base" "$payload" "$enc"
    mkdir -p "$CASE_OFF"
    chmod 700 "$CASE_OFF"
    cp "$CASE_LOCAL/$base" "$CASE_OFF/$base"
    cp "$CASE_LOCAL/$base.sha256" "$CASE_OFF/$base.sha256"
    cp "$CASE_LOCAL/$base.meta" "$CASE_OFF/$base.meta"
    chmod 600 "$CASE_OFF/$base" "$CASE_OFF/$base.sha256" "$CASE_OFF/$base.meta"
    append_manifest "$CASE_OFF" "$base" "$enc" verified
}

COMMON_RESTORE=(--pg-bin "$PG_BIN" --mode local --timeout 10)

# --- Help / argument validation ---------------------------------------------

run_cmd bash "$CADENCE" --help
expect_ok "help"
assert_contains "help" "$LAST_OUT" "--verify-only"
assert_contains "help" "$LAST_OUT" "--max-rpo-seconds"
assert_contains "help" "$LAST_OUT" "--history-file"
assert_contains "help" "$LAST_OUT" "pgrust-backup-cadence-report-v1"

run_cmd bash "$CADENCE" --unknown-option
expect_fail_rc_substr "unknown-option" 2 "unknown option"

run_cmd bash "$CADENCE" --verify-only
expect_fail_rc_substr "missing-dirs" 2 "at least one of --backup-dir / --offsite-dir"

run_cmd bash "$CADENCE" --backup-dir "$TMPROOT" --max-age-seconds nope
expect_fail_rc_substr "invalid-max-age" 2 "max-age-seconds"

run_cmd bash "$CADENCE" --backup-dir "$TMPROOT" --expect-rows public.items=bad
expect_fail_rc_substr "invalid-expect-rows" 2 "--expect-rows"

run_cmd bash "$CADENCE" --backup-dir "$TMPROOT" --port 5432
expect_fail_rc_substr "invalid-port" 2 "default PostgreSQL port 5432"

# --- Pass fixtures / dry-run / verify-only ----------------------------------

new_pair pass
PASS_LOCAL="$CASE_LOCAL"
PASS_OFF="$CASE_OFF"
PASS_REPORT_DIR="$TMPROOT/pass-reports"
mkdir -p "$PASS_REPORT_DIR"
PASS_HISTORY="$PASS_REPORT_DIR/history.jsonl"
PASS_WORK="$TMPROOT/pass-work"
PASS_JSON="$PASS_REPORT_DIR/pass.json"
PASS_MD="$PASS_REPORT_DIR/pass.md"
PASS_TMP="$TMPROOT/pass-tmp"
mkdir -p "$PASS_TMP"

# Dry-run (verify-only) checks artifacts but writes no reports/history/work dir.
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" \
    --passphrase-file "$KEY_FILE" \
    --verify-only --dry-run --now-epoch "$AGE_NOW" \
    --report-json "$PASS_JSON" --report-markdown "$PASS_MD" \
    --history-file "$PASS_HISTORY" --work-dir "$PASS_WORK"
expect_ok "dry-run-verify-only"
assert_contains "dry-run-verify-only" "$LAST_OUT" "dry-run: validation OK"
assert_no_path "dry-run-verify-only" "$PASS_JSON" "$PASS_MD" "$PASS_HISTORY" "$PASS_WORK"
assert_tmp_empty "dry-run-verify-only-tmp" "$PASS_TMP"

# Dry-run (full mode) invokes restore_drill.sh --dry-run (decrypts checksum
# fixture in temp and validates PG18 tools) without side effects.
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --dry-run \
    --report-json "$PASS_JSON" --report-markdown "$PASS_MD" \
    --history-file "$PASS_HISTORY" --work-dir "$PASS_WORK"
expect_ok "dry-run-full"
assert_contains "dry-run-full" "$LAST_OUT" "restore_drill.sh --dry-run validation OK"
assert_no_path "dry-run-full" "$PASS_JSON" "$PASS_MD" "$PASS_HISTORY" "$PASS_WORK"
assert_tmp_empty "dry-run-full-tmp" "$PASS_TMP"

# Verify-only with report + markdown + history, no restore, no work dir.
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" \
    --passphrase-file "$KEY_FILE" \
    --verify-only --now-epoch "$AGE_NOW" \
    --report-json "$PASS_JSON" --report-markdown "$PASS_MD" \
    --history-file "$PASS_HISTORY" --work-dir "$PASS_WORK"
expect_ok "verify-only-pass"
assert_contains "verify-only-pass" "$LAST_OUT" "BACKUP_CADENCE_OK status=PASS mode=verify-only"
assert_no_path "verify-only-pass" "$PASS_WORK"
json_check "verify-only-pass-json" "$PASS_JSON" \
    'd["schema"]=="pgrust-backup-cadence-report-v1" and d["status"]=="PASS" and d["exit_code"]==0 and d["mode"]=="verify-only" and d["backup"]["base"]=="appdb_20261223T120000Z.dump.enc" and d["backup"]["encrypted"] is True and len(d["backup"]["sha256"])==64 and d["age"]["backup_age_seconds"]==120 and d["age"]["rpo_seconds"]==120 and d["age"]["rpo_ok"] is True and d["restore"]["performed"] is False and d["restore"]["skipped_reason"]=="verify-only" and d["offsite"]["verified"] is True and d["offsite"]["matches_local"] is True and d["offsite"]["manifest_status"]=="verified" and d["offsite"]["manifest_ok"] is True and d["integrity"]["checksum_ok"] is True and d["integrity"]["metadata_ok"] is True and d["integrity"]["permissions_ok"] is True and d["integrity"]["ownership_ok"] is True and d["retention"]["ok"] is True and d["local"]["complete_sets"]==1 and d["offsite"]["complete_sets"]==1 and d["errors"]==[]'
assert_file_contains "verify-only-pass-md" "$PASS_MD" "**Status:** PASS"
assert_file_contains "verify-only-pass-md" "$PASS_MD" "Offsite | 1 | 1"
if ! python3 - "$PASS_HISTORY" <<'PY' >>"$ALL_LOG" 2>&1
import json, sys
lines = open(sys.argv[1]).read().splitlines()
assert len(lines) == 1, lines
d = json.loads(lines[0])
assert d["schema"] == "pgrust-backup-cadence-history-v1"
assert d["status"] == "PASS" and d["exit_code"] == 0
assert d["backup_base"] == "appdb_20261223T120000Z.dump.enc"
assert d["rpo_seconds"] == 120
assert d["restore_performed"] is False
PY
then fail "verify-only-history" "invalid history JSONL"; fi
pass "verify-only-history"
assert_no_secret "verify-only-secret" "$ALL_LOG" "$PASS_JSON" "$PASS_MD" "$PASS_HISTORY"

# Full restore drill from offsite copy with explicit table/rows/checksum/SQL.
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" \
    --table public.items --expect-rows public.items=3 \
    --expect-checksum "public.items=$ITEMS_CHECKSUM" \
    --verify-sql "SELECT count(*) = 3 FROM public.items" \
    --report-json "$PASS_JSON" --report-markdown "$PASS_MD" \
    --history-file "$PASS_HISTORY" --work-dir "$PASS_WORK"
expect_ok "full-restore-pass"
assert_contains "full-restore-pass" "$LAST_OUT" "BACKUP_CADENCE_OK status=PASS mode=full"
assert_contains "full-restore-pass" "$LAST_OUT" "restore_source=offsite"
json_check "full-restore-pass-json" "$PASS_JSON" \
    'd["status"]=="PASS" and d["mode"]=="full" and d["restore"]["requested"] is True and d["restore"]["performed"] is True and d["restore"]["verified"] is True and d["restore"]["source"]=="offsite" and d["restore"]["verification_mode"]=="explicit" and d["restore"]["tables"]==["public.items"] and d["restore"]["expect_rows"]==["public.items=3"] and d["restore"]["expect_checksums"]==["public.items=0123456789abcdef0123456789abcdef"] and d["restore"]["verify_sql_count"]==1 and float(d["restore"]["restore_seconds"]) >= 0 and float(d["restore"]["rto_seconds"]) >= 0 and d["restore"]["restore_drill_restore_seconds"] is not None and d["restore"]["temp_clean"] is True and d["restore"]["error"] is None and d["errors"]==[]'
assert_file_contains "full-restore-pass-md" "$PASS_MD" "**Status:** PASS"
assert_file_contains "full-restore-pass-log" "$PASS_WORK/restore_drill.log" "RESTORE_DRILL_OK"
assert_tmp_empty "full-restore-pass-worktmp" "$PASS_WORK/tmp"
assert_tmp_empty "full-restore-pass-tmp" "$PASS_TMP"
assert_no_secret "full-restore-pass-secret" "$ALL_LOG" "$PASS_JSON" "$PASS_MD" "$PASS_HISTORY" "$PASS_WORK"
if ! python3 - "$PASS_HISTORY" <<'PY' >>"$ALL_LOG" 2>&1
import json, sys
lines = open(sys.argv[1]).read().splitlines()
assert len(lines) == 2, lines
d = json.loads(lines[1])
assert d["schema"] == "pgrust-backup-cadence-history-v1"
assert d["status"] == "PASS" and d["mode"] == "full"
assert d["restore_performed"] is True and d["restore_verified"] is True
assert d["restore_source"] == "offsite"
assert d["restore_seconds"] is not None and d["rto_seconds"] is not None
assert d["rpo_seconds"] == 120
PY
then fail "full-restore-history" "invalid appended history"; fi
pass "full-restore-history"

# Local-only plain backup restore (no offsite) + auto work-dir cleanup.
new_pair localplain appdb_20261223T120000Z.dump 0 local-plain
PLAIN_LOCAL="$CASE_LOCAL"
PLAIN_JSON="$PASS_REPORT_DIR/plain.json"
PLAIN_MD="$PASS_REPORT_DIR/plain.md"
# Remove offsite to test local-only discovery.
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PLAIN_LOCAL" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$PLAIN_JSON" --report-markdown "$PLAIN_MD" \
    --passphrase-file "$KEY_FILE" --require-encryption
expect_fail_rc_substr "plain-with-require-encryption" 1 "encryption is required"
json_check "plain-with-require-encryption-json" "$PLAIN_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["require_encryption"] is True and d["integrity"]["plaintext_present"] is True and any("plaintext" in e for e in d["errors"])'

run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PLAIN_LOCAL" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$PLAIN_JSON" --report-markdown "$PLAIN_MD"
expect_ok "local-plain-restore"
json_check "local-plain-restore-json" "$PLAIN_JSON" \
    'd["status"]=="PASS" and d["backup"]["encrypted"] is False and d["backup"]["encryption"]=="none" and d["restore"]["source"]=="local" and d["restore"]["performed"] is True and d["restore"]["verified"] is True and d["offsite"]["configured"] is False and len(d["warnings"]) >= 1'
assert_tmp_empty "local-plain-restore-tmp" "$PASS_TMP"
assert_no_secret "local-plain-restore-secret" "$PASS_JSON" "$PLAIN_MD" "$PASS_TMP"

# History append preserves existing content (no overwrite) and supports repeats.
HIST_DIR="$TMPROOT/history-sentinel"
mkdir -p "$HIST_DIR"
HIST_FILE="$HIST_DIR/cadence.jsonl"
printf '{"schema":"sentinel","note":"preserve-existing"}\n' > "$HIST_FILE"
chmod 600 "$HIST_FILE"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" \
    --now-epoch "$AGE_NOW" --history-file "$HIST_FILE"
expect_ok "history-append-verify"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$PASS_LOCAL" --offsite-dir "$PASS_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --history-file "$HIST_FILE"
expect_ok "history-append-second"
if ! python3 - "$HIST_FILE" <<'PY' >>"$ALL_LOG" 2>&1
import json, sys
lines = open(sys.argv[1]).read().splitlines()
assert len(lines) == 3, lines
assert json.loads(lines[0]) == {"schema": "sentinel", "note": "preserve-existing"}
for line in lines[1:]:
    d = json.loads(line)
    assert d["schema"] == "pgrust-backup-cadence-history-v1"
    assert d["status"] == "PASS" and d["mode"] == "verify-only"
PY
then fail "history-append-preserve" "history sentinel/append invalid"; fi
pass "history-append-preserve"
assert_no_secret "history-append-secret" "$HIST_FILE"

# Offsite-only mode (no --backup-dir) verifies offsite and restores from it.
OFF_ONLY_JSON="$PASS_REPORT_DIR/offsite-only.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --offsite-dir "$PASS_OFF" --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$OFF_ONLY_JSON"
expect_ok "offsite-only-restore"
json_check "offsite-only-restore-json" "$OFF_ONLY_JSON" \
    'd["status"]=="PASS" and d["local"]["configured"] is False and d["offsite"]["verified"] is True and d["restore"]["source"]=="offsite" and d["restore"]["verified"] is True'
assert_tmp_empty "offsite-only-tmp" "$PASS_TMP"

# --- Stale / RPO / retention negatives --------------------------------------

new_pair stale
STALE_LOCAL="$CASE_LOCAL"
STALE_OFF="$CASE_OFF"
STALE_JSON="$PASS_REPORT_DIR/stale.json"
run_cmd bash "$CADENCE" \
    --backup-dir "$STALE_LOCAL" --offsite-dir "$STALE_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" \
    --now-epoch "$AGE_NOW" --max-age-seconds 60 \
    --report-json "$STALE_JSON"
expect_fail_rc_substr "stale-max-age" 1 "newest backup is stale"
json_check "stale-max-age-json" "$STALE_JSON" \
    'd["status"]=="FAIL" and d["age"]["stale"] is True and d["age"]["rpo_ok"] is False and d["age"]["backup_age_seconds"]==120 and d["age"]["max_age_seconds"]==60 and any("stale" in e for e in d["errors"])'

run_cmd bash "$CADENCE" \
    --backup-dir "$STALE_LOCAL" --offsite-dir "$STALE_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" \
    --now-epoch "$AGE_NOW" --max-rpo-seconds 60
expect_fail_rc_substr "stale-max-rpo-alias" 1 "newest backup is stale"

new_pair retention2
RET_LOCAL="$CASE_LOCAL"
RET_OFF="$CASE_OFF"
make_set "$RET_LOCAL" "appdb_20261223T110000Z.dump.enc" old-ret 1
cp "$RET_LOCAL/appdb_20261223T110000Z.dump.enc" "$RET_OFF/appdb_20261223T110000Z.dump.enc"
cp "$RET_LOCAL/appdb_20261223T110000Z.dump.enc.sha256" "$RET_OFF/appdb_20261223T110000Z.dump.enc.sha256"
cp "$RET_LOCAL/appdb_20261223T110000Z.dump.enc.meta" "$RET_OFF/appdb_20261223T110000Z.dump.enc.meta"
chmod 600 "$RET_OFF"/appdb_20261223T110000Z.dump.enc*
append_manifest "$RET_OFF" "appdb_20261223T110000Z.dump.enc" 1 verified
RET_JSON="$PASS_REPORT_DIR/retention.json"
run_cmd bash "$CADENCE" \
    --backup-dir "$RET_LOCAL" --offsite-dir "$RET_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" \
    --now-epoch "$AGE_NOW" --min-keep 3 --report-json "$RET_JSON"
expect_fail_rc_substr "retention-min-keep" 1 "retention violation"
json_check "retention-min-keep-json" "$RET_JSON" \
    'd["status"]=="FAIL" and d["retention"]["ok"] is False and d["local"]["complete_sets"]==2 and d["offsite"]["complete_sets"]==2 and any("local-retention-min" in e for e in d["errors"]) and any("offsite-retention-min" in e for e in d["errors"])'

run_cmd bash "$CADENCE" \
    --backup-dir "$RET_LOCAL" --offsite-dir "$RET_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" \
    --now-epoch "$AGE_NOW" --max-keep 1
expect_fail_rc_substr "retention-max-keep" 1 "retention violation"

# --- Integrity / offsite / metadata negatives -------------------------------

new_pair tamper-checksum
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
printf 'x' >> "$T_LOCAL/$T_BASE"
T_JSON="$PASS_REPORT_DIR/tamper-checksum.json"
run_cmd bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --now-epoch "$AGE_NOW" --passphrase-file "$KEY_FILE" \
    --report-json "$T_JSON"
expect_fail_rc_substr "checksum-mismatch" 1 "checksum mismatch"
json_check "checksum-mismatch-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["checksum_ok"] is False and d["restore"]["performed"] is False and d["restore"]["skipped_reason"]=="precheck-failed"'

new_pair tamper-mac
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/^ciphertext_mac=.*/ciphertext_mac=0000000000000000000000000000000000000000000000000000000000000000/' "$T_LOCAL/$T_BASE.meta"
rm -f "$T_LOCAL/$T_BASE.meta.bak"
chmod 600 "$T_LOCAL/$T_BASE.meta"
T_JSON="$PASS_REPORT_DIR/tamper-mac.json"
run_cmd bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "tamper-mac" 1 "ciphertext MAC verification failed"
json_check "tamper-mac-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["metadata_ok"] is False'

new_pair bad-sidecar-format
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
printf 'not-a-valid-sidecar\n' > "$T_LOCAL/$T_BASE.sha256"
chmod 600 "$T_LOCAL/$T_BASE.sha256"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "sidecar-format" 1 "checksum sidecar format"

new_pair missing-checksum
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
rm -f "$T_LOCAL/$T_BASE.sha256"
T_JSON="$PASS_REPORT_DIR/missing-checksum.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "missing-checksum" 1 "missing checksum sidecar"
json_check "missing-checksum-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["checksum_ok"] is False and d["integrity"]["checksum_format_ok"] is False'

new_pair missing-meta
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
rm -f "$T_LOCAL/$T_BASE.meta"
T_JSON="$PASS_REPORT_DIR/missing-meta.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "missing-meta" 1 "missing metadata sidecar"
json_check "missing-meta-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["metadata_ok"] is False'

new_pair meta-mismatch
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/^sha256=.*/sha256=0000000000000000000000000000000000000000000000000000000000000000/' "$T_LOCAL/$T_BASE.meta"
rm -f "$T_LOCAL/$T_BASE.meta.bak"
chmod 600 "$T_LOCAL/$T_BASE.meta"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "meta-sha-mismatch" 1 "metadata sha256 does not match"

new_pair meta-format
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/^format=.*/format=bogus-v0/' "$T_LOCAL/$T_BASE.meta"
rm -f "$T_LOCAL/$T_BASE.meta.bak"
chmod 600 "$T_LOCAL/$T_BASE.meta"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "meta-format" 1 "unsupported or missing metadata format"

new_pair meta-encryption-conflict
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/^encryption=.*/encryption=none/' "$T_LOCAL/$T_BASE.meta"
rm -f "$T_LOCAL/$T_BASE.meta.bak"
chmod 600 "$T_LOCAL/$T_BASE.meta"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "meta-encryption-conflict" 1 "encrypted dump metadata has encryption='none'"

new_pair missing-offsite
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
rm -f "$T_OFF/$T_BASE" "$T_OFF/$T_BASE.sha256" "$T_OFF/$T_BASE.meta"
T_JSON="$PASS_REPORT_DIR/missing-offsite.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "missing-offsite" 1 "no timestamped backup sets found in offsite directory"
json_check "missing-offsite-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["offsite"]["verified"] is False and any("offsite" in e for e in d["errors"])'

# Offsite copy present but missing (local has newer set; offsite older).
new_pair offsite-lag
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
make_set "$T_LOCAL" "appdb_20261223T130000Z.dump.enc" newer 1
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "offsite-lag" 1 "does not match local newest"

new_pair offsite-tamper
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
printf 'zz' >> "$T_OFF/$T_BASE"
chmod 600 "$T_OFF/$T_BASE"
T_JSON="$PASS_REPORT_DIR/offsite-tamper.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "offsite-tamper" 1 "checksum mismatch"
json_check "offsite-tamper-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["offsite"]["verified"] is False'

new_pair manifest-unverified
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/\tverified\t/\tunverified\t/' "$T_OFF/offsite-manifest.tsv"
rm -f "$T_OFF/offsite-manifest.tsv.bak"
chmod 600 "$T_OFF/offsite-manifest.tsv"
T_JSON="$PASS_REPORT_DIR/manifest-unverified.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "manifest-unverified" 1 "expected verified"
json_check "manifest-unverified-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["offsite"]["manifest_status"]=="unverified" and d["offsite"]["manifest_ok"] is False'

new_pair manifest-missing-row
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
rm -f "$T_OFF/offsite-manifest.tsv"
printf '# format=pgrust-offsite-manifest-v1\n' > "$T_OFF/offsite-manifest.tsv"
chmod 600 "$T_OFF/offsite-manifest.tsv"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "manifest-missing-row" 1 "has no row for"

new_pair manifest-sha-mismatch
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
sed -i.bak 's/\t[0-9a-f]\{64\}\t/\t0000000000000000000000000000000000000000000000000000000000000000\t/' "$T_OFF/offsite-manifest.tsv"
rm -f "$T_OFF/offsite-manifest.tsv.bak"
chmod 600 "$T_OFF/offsite-manifest.tsv"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "manifest-sha-mismatch" 1 "offsite manifest sha256"

new_pair plaintext-present
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
make_set "$T_LOCAL" "appdb_20261223T100000Z.dump" stray-plain 0
T_JSON="$PASS_REPORT_DIR/plaintext-present.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --require-encryption --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "plaintext-present" 1 "plaintext backup present while encryption is required"
json_check "plaintext-present-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["plaintext_present"] is True and d["integrity"]["require_encryption"] is True'

new_pair insecure-dump
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
chmod 644 "$T_LOCAL/$T_BASE"
T_JSON="$PASS_REPORT_DIR/insecure-dump.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --report-json "$T_JSON"
expect_fail_rc_substr "insecure-dump-mode" 1 "insecure permissions"
json_check "insecure-dump-mode-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["permissions_ok"] is False'

new_pair insecure-sidecar
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
chmod 646 "$T_LOCAL/$T_BASE.sha256"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only --now-epoch "$AGE_NOW"
expect_fail_rc_substr "insecure-sidecar-mode" 1 "insecure permissions"

new_pair insecure-key
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
cp "$KEY_FILE" "$TMPROOT/insecure.key"
chmod 644 "$TMPROOT/insecure.key"
run_cmd bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --passphrase-file "$TMPROOT/insecure.key" --now-epoch "$AGE_NOW"
expect_fail_rc_substr "insecure-key-mode" 1 "passphrase file permissions are too open"

new_pair no-backups
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
rm -rf "$T_LOCAL"
mkdir -p "$T_LOCAL"
chmod 700 "$T_LOCAL"
T_JSON="$PASS_REPORT_DIR/no-backups.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$T_LOCAL" --verify-only --now-epoch "$AGE_NOW" \
    --report-json "$T_JSON"
expect_fail_rc_substr "no-backups" 1 "no timestamped backup sets found in local directory"
json_check "no-backups-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["backup"]["base"] is None and d["restore"]["performed"] is False'

# --- Restore drill negatives (real restore_drill.sh + stub PG18) ------------

new_pair wrong-key
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
T_JSON="$PASS_REPORT_DIR/wrong-key.json"
T_MD="$PASS_REPORT_DIR/wrong-key.md"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$WRONG_KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$T_JSON" --report-markdown "$T_MD" --work-dir "$TMPROOT/wrong-key-work"
expect_fail_rc_substr "wrong-key-restore" 1 "ciphertext MAC verification failed"
json_check "wrong-key-restore-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["performed"] is False and d["restore"]["verified"] is False and d["restore"]["error"] is None and any("MAC verification failed" in e for e in d["errors"])'
assert_file_contains "wrong-key-restore-md" "$T_MD" "**Status:** FAIL"
assert_tmp_empty "wrong-key-tmp" "$PASS_TMP"
assert_tmp_empty "wrong-key-worktmp" "$TMPROOT/wrong-key-work/tmp"
assert_no_secret "wrong-key-secret" "$ALL_LOG" "$T_JSON" "$T_MD" "$TMPROOT/wrong-key-work"

new_pair missing-key
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/missing-key.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --now-epoch "$AGE_NOW" "${COMMON_RESTORE[@]}" \
    --report-json "$T_JSON"
expect_fail_rc_substr "missing-key-full" 1 "requires --passphrase-file"
json_check "missing-key-full-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["performed"] is False and any("passphrase" in e.lower() for e in d["errors"])'

new_pair restore-fail
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/restore-fail.json"
run_cmd env TMPDIR="$PASS_TMP" STUB_RESTORE_FAIL=1 bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$T_JSON"
expect_fail_rc_substr "restore-failure" 1 "pg_restore failed"
json_check "restore-failure-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["performed"] is True and d["restore"]["verified"] is False and d["restore"]["error"] is not None and d["restore"]["temp_clean"] is True'
assert_tmp_empty "restore-failure-tmp" "$PASS_TMP"

new_pair row-mismatch
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/row-mismatch.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --expect-rows public.items=99 \
    --report-json "$T_JSON"
expect_fail_rc_substr "row-count-mismatch" 1 "row count mismatch"
json_check "row-count-mismatch-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["verified"] is False and "row count mismatch" in d["restore"]["error"]'

new_pair checksum-assert-mismatch
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/checksum-assert-mismatch.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --expect-checksum public.items=ffffffffffffffffffffffffffffffff \
    --report-json "$T_JSON"
expect_fail_rc_substr "checksum-assert-mismatch" 1 "checksum mismatch"
json_check "checksum-assert-mismatch-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["verified"] is False and "checksum mismatch" in d["restore"]["error"]'

new_pair verify-sql-false
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/verify-sql-false.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --verify-sql "SELECT false" \
    --report-json "$T_JSON"
expect_fail_rc_substr "verify-sql-false" 1 "returned non-truthy value"
json_check "verify-sql-false-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["verified"] is False and "non-truthy" in d["restore"]["error"]'

new_pair rto-budget
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_JSON="$PASS_REPORT_DIR/rto-budget.json"
run_cmd env TMPDIR="$PASS_TMP" STUB_RESTORE_SLEEP=1 bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --max-rto-seconds 0 --report-json "$T_JSON"
expect_fail_rc_substr "rto-budget-exceeded" 1 "exceeds max_rto_seconds=0"
json_check "rto-budget-exceeded-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["restore"]["verified"] is True and d["restore"]["rto_ok"] is False and float(d["restore"]["restore_seconds"]) > 0 and any("restore-rto-budget" in e for e in d["errors"])'

# Secret in backup metadata fails closed and is not echoed/written to reports.
new_pair meta-secret-leak
T_LOCAL="$CASE_LOCAL"
T_OFF="$CASE_OFF"
T_BASE="$CASE_BASE"
printf '# leaked=%s\n' "$SECRET" >> "$T_LOCAL/$T_BASE.meta"
chmod 600 "$T_LOCAL/$T_BASE.meta"
T_JSON="$PASS_REPORT_DIR/meta-secret-leak.json"
T_HIST="$PASS_REPORT_DIR/meta-secret-leak.jsonl"
run_cmd bash "$CADENCE" \
    --backup-dir "$T_LOCAL" --offsite-dir "$T_OFF" --verify-only \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --report-json "$T_JSON" --history-file "$T_HIST"
expect_fail_rc_substr "meta-secret-leak" 1 "passphrase value leaked into backup metadata"
assert_no_secret "meta-secret-leak-redaction" "$ALL_LOG" "$T_JSON" "$T_HIST"
json_check "meta-secret-leak-json" "$T_JSON" \
    'd["status"]=="FAIL" and d["integrity"]["metadata_ok"] is False and any("passphrase value leaked" in e for e in d["errors"])'

# Collision-suffix discovery: _1 is newer than the same-second unsuffixed set.
new_pair collision
C_LOCAL="$CASE_LOCAL"
C_OFF="$CASE_OFF"
C_BASE="appdb_20261223T120000Z_1.dump.enc"
make_set "$C_LOCAL" "$C_BASE" collision-newer 1
cp "$C_LOCAL/$C_BASE" "$C_OFF/$C_BASE"
cp "$C_LOCAL/$C_BASE.sha256" "$C_OFF/$C_BASE.sha256"
cp "$C_LOCAL/$C_BASE.meta" "$C_OFF/$C_BASE.meta"
chmod 600 "$C_OFF/$C_BASE" "$C_OFF/$C_BASE.sha256" "$C_OFF/$C_BASE.meta"
append_manifest "$C_OFF" "$C_BASE" 1 verified
C_JSON="$PASS_REPORT_DIR/collision.json"
run_cmd bash "$CADENCE" \
    --passphrase-file "$KEY_FILE" \
    --backup-dir "$C_LOCAL" --offsite-dir "$C_OFF" --verify-only \
    --now-epoch "$AGE_NOW" --min-keep 2 --report-json "$C_JSON"
expect_ok "collision-suffix-newest"
json_check "collision-suffix-newest-json" "$C_JSON" \
    'd["status"]=="PASS" and d["backup"]["base"]=="appdb_20261223T120000Z_1.dump.enc" and d["local"]["newest"]=="appdb_20261223T120000Z_1.dump.enc" and d["local"]["complete_sets"]==2 and d["offsite"]["complete_sets"]==2'

# --- W230 independent MAC key propagation ----------------------------------

CAD_MAC_SECRET="W230-cadence-independent-mac-key-do-not-leak-0123456789abcdef"
CAD_MAC_KEY="$TMPROOT/cadence-mac.key"
CAD_WRONG_KEY="$TMPROOT/cadence-mac-wrong.key"
CAD_BADPERM="$TMPROOT/cadence-mac-badperm.key"
umask 077
printf '%s' "$CAD_MAC_SECRET" > "$CAD_MAC_KEY"
printf '%s' "W230-cadence-wrong-mac-key-do-not-leak-fedcba9876543210abcdef" > "$CAD_WRONG_KEY"
chmod 600 "$CAD_MAC_KEY" "$CAD_WRONG_KEY"
printf '%s' "$CAD_MAC_SECRET" > "$CAD_BADPERM"
chmod 644 "$CAD_BADPERM"
umask 022
CAD_KMS_CMD="$TMPROOT/cadence-mac-unwrap.sh"
CAD_KMS_LOG="$TMPROOT/cadence-mac-kms.log"
: > "$CAD_KMS_LOG"
cat > "$CAD_KMS_CMD" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'cadence-mac-unwrap key_id=%s argv=%s\\n' "\${MAC_KEY_ID:-}" "\$*" >> "$CAD_KMS_LOG"
cat >/dev/null || true
printf '%s' "$CAD_MAC_SECRET"
EOF
chmod 700 "$CAD_KMS_CMD"

CAD_LOCAL="$TMPROOT/cadence-mac/local"
CAD_OFF="$TMPROOT/cadence-mac/offsite"
CAD_BASE="appdb_${FIXED_TS}.dump.enc"
make_set_independent "$CAD_LOCAL" "$CAD_BASE" "cadence-mac-payload" "$CAD_MAC_KEY" "cad-mac-1"
mkdir -p "$CAD_OFF"
chmod 700 "$CAD_OFF"
cp "$CAD_LOCAL/$CAD_BASE" "$CAD_OFF/$CAD_BASE"
cp "$CAD_LOCAL/$CAD_BASE.sha256" "$CAD_OFF/$CAD_BASE.sha256"
cp "$CAD_LOCAL/$CAD_BASE.meta" "$CAD_OFF/$CAD_BASE.meta"
chmod 600 "$CAD_OFF/$CAD_BASE" "$CAD_OFF/$CAD_BASE.sha256" "$CAD_OFF/$CAD_BASE.meta"
append_manifest "$CAD_OFF" "$CAD_BASE" 1 verified
CAD_REPORT_DIR="$TMPROOT/cadence-mac-reports"
mkdir -p "$CAD_REPORT_DIR"
CAD_JSON="$CAD_REPORT_DIR/verify.json"
CAD_HIST="$CAD_REPORT_DIR/history.jsonl"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_MAC_KEY" --mac-key-id cad-mac-1 \
    --report-json "$CAD_JSON" --history-file "$CAD_HIST"
expect_ok "w230-cadence-independent-verify-only"
json_check "w230-cadence-independent-report" "$CAD_JSON" \
    'd["status"]=="PASS" and d["backup"]["mac_alg"]=="hmac-sha256" and d["backup"]["mac_key_source"]=="independent" and d["backup"]["mac_key_id"]=="cad-mac-1" and d["backup"]["authenticated"] is True and any(c["name"]=="local-meta-mac" and c["status"]=="PASS" for c in d["checks"])'
if ! python3 - "$CAD_HIST" <<'PY' >>"$ALL_LOG" 2>&1
import json, sys
d = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert d["mac_alg"] == "hmac-sha256" and d["mac_key_source"] == "independent" and d["mac_key_id"] == "cad-mac-1" and d["authenticated"] is True
PY
then fail "w230-cadence-history-fields" "history missing MAC fields"; fi
pass "w230-cadence-history-fields"
assert_no_secret "w230-cadence-no-secret" "$ALL_LOG" "$CAD_REPORT_DIR"
if grep -a -R -Fq -- "$CAD_MAC_SECRET" "$ALL_LOG" "$CAD_REPORT_DIR" "$CAD_LOCAL" "$CAD_OFF" 2>/dev/null; then
    fail "w230-cadence-no-secret" "cadence MAC key leaked"
fi
pass "w230-cadence-mac-no-leak"

# Full restore propagates independent MAC key options to restore_drill.
CAD_FULL_JSON="$CAD_REPORT_DIR/full.json"
run_cmd env TMPDIR="$PASS_TMP" bash "$CADENCE" \
    --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_MAC_KEY" --mac-key-id cad-mac-1 \
    "${COMMON_RESTORE[@]}" --table public.items --expect-rows public.items=3 \
    --report-json "$CAD_FULL_JSON"
expect_ok "w230-cadence-independent-full-restore"
json_check "w230-cadence-independent-full-json" "$CAD_FULL_JSON" \
    'd["status"]=="PASS" and d["backup"]["mac_key_source"]=="independent" and d["restore"]["verified"] is True and d["restore"]["performed"] is True'
assert_tmp_empty "w230-cadence-independent-full-tmp" "$PASS_TMP"

# KMS/HSM MAC-key unwrap hook propagates through verify-only.
CAD_KMS_JSON="$CAD_REPORT_DIR/kms.json"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-kms-unwrap-command "$CAD_KMS_CMD" --mac-key-id cad-mac-1 \
    --report-json "$CAD_KMS_JSON"
expect_ok "w230-cadence-independent-kms-hook"
json_check "w230-cadence-independent-kms-json" "$CAD_KMS_JSON" \
    'd["status"]=="PASS" and d["backup"]["mac_key_source"]=="independent" and d["backup"]["mac_key_id"]=="cad-mac-1"'

CAD_BAD_JSON="$CAD_REPORT_DIR/bad.json"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --report-json "$CAD_BAD_JSON"
expect_fail_rc_substr "w230-cadence-missing-mac-key" 1 "requires an independent MAC key"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_WRONG_KEY" --mac-key-id cad-mac-1
expect_fail_rc_substr "w230-cadence-wrong-mac-key" 1 "ciphertext MAC verification failed"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_MAC_KEY" --mac-key-id wrong-id
expect_fail_rc_substr "w230-cadence-wrong-key-id" 1 "MAC key id mismatch"
run_cmd bash "$CADENCE" --backup-dir "$CAD_LOCAL" --offsite-dir "$CAD_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_BADPERM"
expect_fail_rc_substr "w230-cadence-badperm-mac-key" 1 "permissions are 644"

# Derived fixture rejects independent MAC key config.
new_pair cad-derived-check
D_LOCAL="$CASE_LOCAL"
D_OFF="$CASE_OFF"
run_cmd bash "$CADENCE" --backup-dir "$D_LOCAL" --offsite-dir "$D_OFF" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_MAC_KEY"
expect_fail_rc_substr "w230-cadence-derived-with-independent-key" 1 "refusing key-source mismatch"

# Tampered independent metadata fails closed.
CAD_TAMPER="$TMPROOT/cadence-mac/tamper"
mkdir -p "$CAD_TAMPER/local" "$CAD_TAMPER/offsite"
cp "$CAD_LOCAL/$CAD_BASE" "$CAD_TAMPER/local/$CAD_BASE"
cp "$CAD_LOCAL/$CAD_BASE.sha256" "$CAD_TAMPER/local/$CAD_BASE.sha256"
sed 's/^mac_key_id=.*/mac_key_id=other-id/' "$CAD_LOCAL/$CAD_BASE.meta" > "$CAD_TAMPER/local/$CAD_BASE.meta"
chmod 600 "$CAD_TAMPER/local/"*
cp "$CAD_TAMPER/local/$CAD_BASE" "$CAD_TAMPER/offsite/$CAD_BASE"
cp "$CAD_TAMPER/local/$CAD_BASE.sha256" "$CAD_TAMPER/offsite/$CAD_BASE.sha256"
cp "$CAD_TAMPER/local/$CAD_BASE.meta" "$CAD_TAMPER/offsite/$CAD_BASE.meta"
chmod 600 "$CAD_TAMPER/offsite/"*
append_manifest "$CAD_TAMPER/offsite" "$CAD_BASE" 1 verified
run_cmd bash "$CADENCE" --backup-dir "$CAD_TAMPER/local" --offsite-dir "$CAD_TAMPER/offsite" \
    --verify-only --passphrase-file "$KEY_FILE" --now-epoch "$AGE_NOW" \
    --mac-key-file "$CAD_MAC_KEY" --mac-key-id cad-mac-1
expect_fail_rc_substr "w230-cadence-tampered-key-id" 1 "MAC key id mismatch"

# Final cleanup / secret sweep over all logs and generated report files.
assert_no_secret "final-secret-sweep" "$ALL_LOG" "$PASS_REPORT_DIR" "$TMPROOT/pass-work" \
    "$CAD_REPORT_DIR"
assert_tmp_empty "final-pass-tmp" "$PASS_TMP"
if grep -a -R -Fq -- "$CAD_MAC_SECRET" "$ALL_LOG" "$CAD_REPORT_DIR" "$CAD_LOCAL" "$CAD_OFF" "$CAD_TAMPER" 2>/dev/null; then
    fail "final-secret-sweep" "independent MAC key leaked"
fi

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
