#!/usr/bin/env bash
# Offline tests for scripts/ops/cutover_drill.sh. Uses stub PG18/pgrust
# binaries and fake psql responses; no server, network, or PostgreSQL install.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
DRILL="$SCRIPT_DIR/cutover_drill.sh"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: $SCRIPT_NAME"
    echo "Run offline cutover_drill.sh dry-run/preflight/guard tests (stub binaries, temp dirs only)."
    exit 0
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-cutover-drill-test.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PASS_COUNT=0
FAIL_COUNT=0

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

assert_no_path() {
    local case_name=$1
    shift
    local p
    for p in "$@"; do
        if [ -e "$p" ]; then
            fail "$case_name" "unexpected path was created: $p"
        fi
    done
}

# --- Stub official PostgreSQL 18 / pgrust binaries --------------------------

PG_BIN="$TMPROOT/pg/bin"
PGRUST_BIN="$TMPROOT/pgrust/bin"
PGRUST_SRC="$TMPROOT/pgrust-src/bin"
NATIVE_SRC="$TMPROOT/native-src/bin"
PG17_BIN="$TMPROOT/pg17/bin"
mkdir -p "$PG_BIN" "$PGRUST_BIN/share/extension" "$PGRUST_SRC" "$NATIVE_SRC" \
    "$PG17_BIN" "$TMPROOT/pg/share/postgresql/18/extension" \
    "$TMPROOT/pg17/share/postgresql/18/extension"

printf 'default_version = '\''1.0'\''\n' > "$TMPROOT/pg/share/postgresql/18/extension/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$TMPROOT/pg/share/postgresql/18/extension/pgcrypto.control"
printf 'default_version = '\''1.8'\''\n' > "$TMPROOT/pg/share/postgresql/18/extension/hstore.control"
cp "$TMPROOT/pg/share/postgresql/18/extension/"*.control "$PGRUST_BIN/share/extension/"
printf 'kspell\n' > "$PGRUST_BIN/share/postgres.bki"
printf 'kspell\n' > "$PGRUST_SRC/share.postgres.bki"

write_official_tool() {
    local dir=$1 tool=$2
    cat > "$dir/$tool" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
    --version) echo "$tool (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0 ;;
    -V) echo "$tool (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0 ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$dir/$tool"
}

write_pgrust_tool() {
    local dir=$1 tool=$2
    cat > "$dir/$tool" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version)
        case "$(basename "$0")" in
            postgres) echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)" ;;
            initdb) echo "initdb (pgrust) 18.6" ;;
            *) echo "$(basename "$0") (pgrust) 18.6" ;;
        esac
        exit 0
        ;;
    -V) echo "postgres (PostgreSQL) 18.6"; exit 0 ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$dir/$tool"
}

write_pg17_tool() {
    local dir=$1 tool=$2
    cat > "$dir/$tool" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ] || [ "\${1:-}" = "-V" ]; then
    echo "$tool (PostgreSQL) 17.2 (Debian 17.2-1)"
    exit 0
fi
exit 1
EOF
    chmod +x "$dir/$tool"
}

cat > "$PG_BIN/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"
    exit 0
fi
sql=""
stub_db=""
while [ $# -gt 0 ]; do
    case "${1:-}" in
        -c) shift; sql=${1:-} ;;
        -d) shift; stub_db=${1:-} ;;
        -h|-p|-U) shift ;;
    esac
    shift
done
case "$sql" in
    *"SELECT current_setting('server_version_num'), current_setting('server_version')"*)
        printf '%s\n' "${STUB_VERSION_PAIR:-180006|18.6}" ;;
    *"SELECT current_setting('server_version_num')"*)
        printf '%s\n' "${STUB_SERVER_VERSION_NUM:-180006}" ;;
    *"SELECT current_setting('server_version')"*)
        printf '%s\n' "${STUB_SERVER_VERSION:-18.6}" ;;
    *"SELECT version()"*)
        printf '%s\n' "${STUB_BANNER:-PostgreSQL 18.6 (pgrust 0.4-beta, build stub) on aarch64-unknown-linux-gnu, 64-bit}" ;;
    *"SELECT 1"*)
        printf '1\n' ;;
    *datallowconn*)
        printf 'appdb\n' ;;
    *pg_encoding_to_char*)
        printf '%s\n' "${STUB_ENCODING:-UTF8}" ;;
    *pgrcolumnar*)
        printf '%s\n' "${STUB_COLUMNAR:-}" ;;
    *pg_current_xact_id*)
        printf '%s\n' "${STUB_PRE_DUMP:-12345|12340|0|0}" ;;
    *pg_extension*)
        printf '%s\n' "${STUB_EXTENSIONS:-plpgsql|1.0}" ;;
    *"SHOW data_directory"*)
        printf '%s\n' "${STUB_DATADIR:-}" ;;
    *pg_tablespace*)
        printf '%s\n' "${STUB_TABLESPACES:-}" ;;
    *pg_replication_slots*)
        printf '%s\n' "${STUB_SLOTS:-}" ;;
    *pg_subscription*)
        printf '%s\n' "${STUB_SUBSCRIPTIONS:-}" ;;
    *)
        exit 1 ;;
esac
EOF
chmod +x "$PG_BIN/psql"

for tool in pg_dump pg_restore pg_dumpall; do
    write_official_tool "$PG_BIN" "$tool"
done
write_official_tool "$PG_BIN" postgres
write_official_tool "$PG_BIN" initdb

for tool in postgres initdb pg_dump pg_restore psql pg_dumpall; do
    write_pgrust_tool "$PGRUST_BIN" "$tool"
    write_pgrust_tool "$PGRUST_SRC" "$tool"
done
write_pgrust_tool "$PGRUST_SRC" postgres
write_pgrust_tool "$PGRUST_BIN" postgres
write_pgrust_tool "$PGRUST_BIN" initdb

for tool in postgres initdb pg_dump pg_restore psql pg_dumpall; do
    if [ "$tool" = "psql" ]; then
        cp "$PG_BIN/psql" "$NATIVE_SRC/$tool"
    else
        write_official_tool "$NATIVE_SRC" "$tool"
    fi
done
write_official_tool "$NATIVE_SRC" postgres
write_official_tool "$NATIVE_SRC" initdb
# Native target bin needs psql/pg_dump/pg_restore/pg_dumpall stubs too.
for tool in pg_dump pg_restore pg_dumpall; do
    write_official_tool "$PG_BIN" "$tool"
done
for tool in postgres initdb pg_dump pg_restore psql pg_dumpall; do
    write_pg17_tool "$PG17_BIN" "$tool"
done

# --- Fixture helpers --------------------------------------------------------

SRC_DATADIR="$TMPROOT/source-datadir"
mkdir -p "$SRC_DATADIR"
export STUB_DATADIR="$SRC_DATADIR"

CASE_COUNT=0
BASE_ARGS=()
build_base_args() {
    BASE_ARGS=(
        --source-mode native --target-mode pgrust
        --source-bin "$NATIVE_SRC" --target-bin "$PGRUST_BIN" --pg-bin "$PG_BIN"
        --target-share "$PGRUST_BIN/share"
        --host "$TMPROOT/source-sock" --port 55440 --user postgres
        --db appdb --source-datadir "$SRC_DATADIR"
        --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR"
        --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR"
        --new-port 55450
    )
}
new_case() {
    CASE_COUNT=$((CASE_COUNT + 1))
    CASE_DIR="$TMPROOT/case${CASE_COUNT}-$1"
    mkdir -p "$CASE_DIR"
    NEWDATA="$CASE_DIR/newdata"
    DUMPDIR="$CASE_DIR/dumps"
    WORKDIR="$CASE_DIR/work"
    EVIDENCEDIR="$CASE_DIR/evidence"
    build_base_args
}

run_expect() {
    local name=$1 exp_rc=$2 substr=$3
    shift 3
    [ "${1:-}" = "--" ] && shift
    local out rc
    set +e
    out=$("$@" 2>&1)
    rc=$?
    set -e
    if [ "$rc" -ne "$exp_rc" ]; then
        fail "$name" "exit=$rc expected=$exp_rc output: $out"
    fi
    case "$out" in
        *"$substr"*) ;;
        *) fail "$name" "output missing '$substr': $out" ;;
    esac
    pass "$name"
}

# --- Tests: help/argument/knowledge guards ----------------------------------

out=$(bash "$DRILL" --help)
case "$out" in *"Usage: cutover_drill.sh"*) ;; *) fail "help" "missing usage" ;; esac
case "$out" in *"--extension-preflight"*) ;; *) fail "help" "missing --extension-preflight marker" ;; esac
case "$out" in *"--require-quiesced"*) ;; *) fail "help" "missing --require-quiesced marker" ;; esac
case "$out" in *"--convert-columnar-to-heap"*) ;; *) fail "help" "missing convert-columnar-to-heap option" ;; esac
case "$out" in *"--simulate-verification-failure"*) ;; *) fail "help" "missing simulate-verification-failure option" ;; esac
case "$out" in *"--switch-sql"*) ;; *) fail "help" "missing --switch-sql" ;; esac
case "$out" in *"--rollback-probe-sql"*) ;; *) fail "help" "missing --rollback-probe-sql" ;; esac
case "$out" in *"--evidence-dir"*) ;; *) fail "help" "missing --evidence-dir" ;; esac
case "$out" in *"production_supported=false"*) ;; *) fail "help" "missing production_supported boundary" ;; esac
case "$out" in *"PGSSLMODE=verify-full"*"PGSSLROOTCERT"*"PGPASSFILE"*) ;; *) fail "help" "missing TLS/SCRAM source env note" ;; esac
pass "help"

new_case "usage"
run_expect "missing-source-mode" 2 "missing --source-mode" -- \
    bash "$DRILL" --target-mode pgrust --source-bin "$NATIVE_SRC" --target-bin "$PGRUST_BIN" \
    --pg-bin "$PG_BIN" --db appdb --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR"
run_expect "bad-target-mode" 2 "--target-mode must be pgrust or native" -- \
    bash "$DRILL" --source-mode native --target-mode oracle --source-bin "$NATIVE_SRC" \
    --target-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" --db appdb --new-datadir "$NEWDATA" \
    --dump-dir "$DUMPDIR" --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR"
run_expect "same-modes-refused" 2 "must differ" -- \
    bash "$DRILL" --source-mode native --target-mode native --source-bin "$NATIVE_SRC" \
    --target-bin "$NATIVE_SRC" --pg-bin "$PG_BIN" --db appdb --new-datadir "$NEWDATA" \
    --dump-dir "$DUMPDIR" --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR"
run_expect "bad-db-name" 2 "invalid --db name" -- \
    bash "$DRILL" "${BASE_ARGS[@]}" --db "bad name" --dry-run
run_expect "port-5432-refused" 2 "must not be 5432" -- \
    bash "$DRILL" "${BASE_ARGS[@]}" --new-port 5432 --dry-run
run_expect "new-port-equals-source" 2 "must differ from source --port" -- \
    bash "$DRILL" "${BASE_ARGS[@]}" --new-port 55440 --dry-run
run_expect "empty-switch-sql-refused" 2 "--switch-sql must not be empty" -- \
    bash "$DRILL" "${BASE_ARGS[@]}" --switch-sql "   " --dry-run
run_expect "convert-columnar-wrong-target-refused" 2 "--convert-columnar-to-heap is only valid with --target-mode native" -- \
    bash "$DRILL" "${BASE_ARGS[@]}" --convert-columnar-to-heap --dry-run
assert_no_path "usage" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "flavor"
run_expect "source-flavor-mismatch-refused" 1 "source postgres must be pgrust" -- \
    env STUB_EXTENSIONS=plpgsql "$DRILL" --source-mode pgrust --target-mode native \
    --source-bin "$NATIVE_SRC" --target-bin "$NATIVE_SRC" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run
run_expect "target-pgrust-flavor-mismatch-refused" 1 "target postgres must be pgrust" -- \
    bash "$DRILL" --source-mode native --target-mode pgrust \
    --source-bin "$NATIVE_SRC" --target-bin "$NATIVE_SRC" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run
run_expect "pg17-client-refused" 1 "official PostgreSQL 18" -- \
    bash "$DRILL" --source-mode native --target-mode pgrust \
    --source-bin "$NATIVE_SRC" --target-bin "$PGRUST_BIN" --pg-bin "$PG17_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run
assert_no_path "flavor" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

# --- Tests: dry-run preflight / extension boundary / quiescence -------------

new_case "dryrun-native-to-pgrust"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" bash "$DRILL" \
    "${BASE_ARGS[@]}" --dry-run --switch-sql "INSERT INTO cutover_probe VALUES (1, 'x')" \
    --rollback-probe-sql "SELECT 1" 2>&1) || \
    fail "dryrun-native-to-pgrust" "expected exit 0: $out"
case "$out" in *"CUTOVER_DRILL_DRY_RUN_OK"*) ;; *) fail "dryrun-native-to-pgrust" "missing DRY_RUN_OK: $out" ;; esac
case "$out" in *"production_supported=false"*) ;; *) fail "dryrun-native-to-pgrust" "missing production_supported=false: $out" ;; esac
case "$out" in *"extension_preflight=ok"*"require_quiesced=ok"*) ;; *) fail "dryrun-native-to-pgrust" "missing preflight flags: $out" ;; esac
case "$out" in *"target_created=0"*) ;; *) fail "dryrun-native-to-pgrust" "missing target_created=0: $out" ;; esac
pass "dryrun-native-to-pgrust"
assert_no_path "dryrun-native-to-pgrust" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-native-unsupported-ext"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\npostgis|3.4\nplpython3u|1.0')" \
    bash "$DRILL" "${BASE_ARGS[@]}" --dry-run 2>&1 || true)
case "$out" in *"refusing migration: source extension(s) are not available"*) ;; *) fail "dryrun-native-unsupported-ext" "missing extension refusal: $out" ;; esac
case "$out" in *"appdb:postgis=3.4"*"appdb:plpython3u=1.0"*) ;; *) fail "dryrun-native-unsupported-ext" "missing extension names: $out" ;; esac
case "$out" in *"CUTOVER_DRILL_DRY_RUN_FAIL"*"production_supported=false"*) ;; *) fail "dryrun-native-unsupported-ext" "missing fail marker: $out" ;; esac
pass "dryrun-native-unsupported-ext"
assert_no_path "dryrun-native-unsupported-ext" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-native-active-writer"
out=$(env STUB_EXTENSIONS="plpgsql|1.0" STUB_PRE_DUMP="12345|12340|2|1" \
    bash "$DRILL" "${BASE_ARGS[@]}" --dry-run 2>&1 || true)
case "$out" in *"require-quiesced found open/active client transaction"*) ;; *) fail "dryrun-native-active-writer" "missing require-quiesced refusal: $out" ;; esac
case "$out" in *"CUTOVER_DRILL_DRY_RUN_FAIL"*) ;; *) fail "dryrun-native-active-writer" "missing fail marker: $out" ;; esac
pass "dryrun-native-active-writer"
assert_no_path "dryrun-native-active-writer" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-native-malformed-ext"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\nbad name|1.0')" \
    bash "$DRILL" "${BASE_ARGS[@]}" --dry-run 2>&1 || true)
case "$out" in *"unexpected source extension metadata"*) ;; *) fail "dryrun-native-malformed-ext" "missing malformed metadata refusal: $out" ;; esac
pass "dryrun-native-malformed-ext"
assert_no_path "dryrun-native-malformed-ext" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-pgrust-to-native"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" \
    bash "$DRILL" --source-mode pgrust --target-mode native \
    --source-bin "$PGRUST_SRC" --target-bin "$PG_BIN" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --db appdb --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run 2>&1) || \
    fail "dryrun-pgrust-to-native" "expected exit 0: $out"
case "$out" in *"CUTOVER_DRILL_DRY_RUN_OK"*"source_mode=pgrust target_mode=native"*) ;; *) fail "dryrun-pgrust-to-native" "missing OK markers: $out" ;; esac
pass "dryrun-pgrust-to-native"
assert_no_path "dryrun-pgrust-to-native" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-pgrust-to-native-columnar-refused"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" STUB_COLUMNAR="public.events||r" \
    bash "$DRILL" --source-mode pgrust --target-mode native \
    --source-bin "$PGRUST_SRC" --target-bin "$PG_BIN" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --db appdb --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run 2>&1 || true)
case "$out" in *"refusing migration: source contains pgrcolumnar table"*"--convert-columnar-to-heap"*) ;; *) fail "dryrun-pgrust-to-native-columnar-refused" "missing columnar refusal: $out" ;; esac
case "$out" in *"CUTOVER_DRILL_DRY_RUN_FAIL"*) ;; *) fail "dryrun-pgrust-to-native-columnar-refused" "missing fail marker: $out" ;; esac
pass "dryrun-pgrust-to-native-columnar-refused"
assert_no_path "dryrun-pgrust-to-native-columnar-refused" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-pgrust-to-native-columnar-convert"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" STUB_COLUMNAR="public.events||r" \
    bash "$DRILL" --source-mode pgrust --target-mode native \
    --source-bin "$PGRUST_SRC" --target-bin "$PG_BIN" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --db appdb --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 \
    --convert-columnar-to-heap --dry-run 2>&1) || \
    fail "dryrun-pgrust-to-native-columnar-convert" "expected exit 0: $out"
case "$out" in *"CUTOVER_DRILL_DRY_RUN_OK"*"source_mode=pgrust target_mode=native"*) ;; *) fail "dryrun-pgrust-to-native-columnar-convert" "missing OK markers: $out" ;; esac
pass "dryrun-pgrust-to-native-columnar-convert"
assert_no_path "dryrun-pgrust-to-native-columnar-convert" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

new_case "dryrun-pgrust-to-native-missing-ext"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\ndblink|1.0\npostgis|3.4')" \
    bash "$DRILL" --source-mode pgrust --target-mode native \
    --source-bin "$PGRUST_SRC" --target-bin "$PG_BIN" --pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --db appdb --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --work-dir "$WORKDIR" --evidence-dir "$EVIDENCEDIR" --new-port 55450 --dry-run 2>&1 || true)
case "$out" in *"refusing migration: source extension(s) are not available"*) ;; *) fail "dryrun-pgrust-to-native-missing-ext" "missing native extension refusal: $out" ;; esac
case "$out" in *"appdb:dblink"*"appdb:postgis"*) ;; *) fail "dryrun-pgrust-to-native-missing-ext" "missing extension list: $out" ;; esac
case "$out" in *"extensions_preflight_missing=2"*) ;; *) fail "dryrun-pgrust-to-native-missing-ext" "missing extensions_preflight_missing counter: $out" ;; esac
pass "dryrun-pgrust-to-native-missing-ext"
assert_no_path "dryrun-pgrust-to-native-missing-ext" "$NEWDATA" "$DUMPDIR" "$WORKDIR" "$EVIDENCEDIR"

# --- Tests: live-path local guards (fail before any target/dump) -------------

new_case "live-nonempty-workdir"
mkdir -p "$WORKDIR"
printf 'sentinel\n' > "$WORKDIR/keep.txt"
run_expect "live-nonempty-workdir-refused" 1 "refusing non-empty --work-dir" -- \
    env STUB_EXTENSIONS="plpgsql|1.0" bash "$DRILL" "${BASE_ARGS[@]}"
if [ "$(cat "$WORKDIR/keep.txt" 2>/dev/null || true)" != "sentinel" ]; then
    fail "live-nonempty-workdir-refused" "sentinel changed"
fi
assert_no_path "live-nonempty-workdir-refused" "$NEWDATA" "$DUMPDIR" "$EVIDENCEDIR"

new_case "live-symlink-evidence"
ln -s "$CASE_DIR/target-dir" "$EVIDENCEDIR"
run_expect "live-symlink-evidence-refused" 2 "refusing symlink --evidence-dir" -- \
    bash "$DRILL" "${BASE_ARGS[@]}"
assert_no_path "live-symlink-evidence-refused" "$NEWDATA" "$DUMPDIR" "$WORKDIR"

# --- Tests: static markers / script wiring ----------------------------------

grep -q 'logical_upgrade.sh' "$DRILL" || fail "static-markers" "cutover drill does not reference logical_upgrade.sh"
grep -q 'native_pg_migrate.sh' "$DRILL" || fail "static-markers" "cutover drill does not reference native_pg_migrate.sh"
grep -q -- '--convert-columnar-to-heap' "$DRILL" || fail "static-markers" "missing --convert-columnar-to-heap marker"
grep -q 'convert_columnar_to_heap' "$DRILL" || fail "static-markers" "missing convert_columnar_to_heap report field"
grep -q -- '--extension-preflight' "$DRILL" || fail "static-markers" "missing --extension-preflight marker"
grep -q -- '--require-quiesced' "$DRILL" || fail "static-markers" "missing --require-quiesced marker"
grep -q -- '--update-extensions' "$DRILL" || fail "static-markers" "missing --update-extensions marker"
grep -q -- '--globals' "$DRILL" || fail "static-markers" "missing --globals marker"
grep -q -- '--metadata' "$DRILL" || fail "static-markers" "missing --metadata marker"
grep -q 'production_supported' "$DRILL" || fail "static-markers" "missing production_supported boundary"
grep -q '"rto"' "$DRILL" || fail "static-markers" "missing rto field"
grep -q '"rpo' "$DRILL" || fail "static-markers" "missing rpo field"
grep -q 'rollback_ready' "$DRILL" || fail "static-markers" "missing rollback_ready"
grep -q 'CUTOVER_DRILL_OK' "$DRILL" || fail "static-markers" "missing CUTOVER_DRILL_OK"
grep -q 'env -u PGPASSWORD -u PGPASSFILE' "$DRILL" \
    || fail "static-markers" "target verification server should unset PGPASSWORD/PGPASSFILE"
pass "static-markers"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
