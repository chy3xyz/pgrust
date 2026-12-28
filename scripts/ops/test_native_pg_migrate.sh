#!/usr/bin/env bash
# Offline tests for scripts/ops/native_pg_migrate.sh and the logical_upgrade.sh
# non-UTF8 source-refusal guard. Uses stub official-pgrust/PG18 binaries and
# fake psql query responses; no server, network, or PostgreSQL install needed.
# Compatible with macOS bash 3.2 and Linux bash.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
MIGRATE="$SCRIPT_DIR/native_pg_migrate.sh"
LOGICAL="$SCRIPT_DIR/logical_upgrade.sh"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: $SCRIPT_NAME"
    echo "Run offline native_pg_migrate.sh / logical_upgrade.sh guard tests (stub binaries, temp dirs only)."
    exit 0
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-native-migrate-test.XXXXXX")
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

# --- Stub official PostgreSQL 18 tools --------------------------------------

PGROOT="$TMPROOT/pg"
PG_BIN="$PGROOT/bin"
PGRUST_PG="$TMPROOT/pgrust-pg/bin"
PG17_BIN="$TMPROOT/pg17/bin"
PG_MISSING="$TMPROOT/pgmissing/bin"
PG_MISSING_DUMPALL="$TMPROOT/pgmissingdumpall/bin"
mkdir -p "$PG_BIN" "$PGROOT/share/postgresql/18/extension" \
    "$PGRUST_PG" "$PG17_BIN" "$PG_MISSING" "$PG_MISSING_DUMPALL"
printf 'default_version = '\''1.0'\''\n' > "$PGROOT/share/postgresql/18/extension/plpgsql.control"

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

# Official 18.7 tool versions for all required tools.
for tool in postgres initdb pg_dump pg_restore psql pg_dumpall; do
    if [ "$tool" = "psql" ]; then
        cat > "$PG_BIN/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"
    exit 0
fi
if [ "${STUB_CONNECT_FAIL:-0}" = "1" ]; then
    exit 1
fi
sql=""
stub_db=""
while [ $# -gt 0 ]; do
    case "${1:-}" in
        -c) shift; sql=${1:-} ;;
        -d) shift; stub_db=${1:-} ;;
        -h) shift ;;
        -p) shift ;;
        -U) shift ;;
    esac
    shift
done
case "$sql" in
    *"SELECT current_setting('server_version_num')"*)
        printf '%s\n' "${STUB_SERVER_VERSION_NUM:-180006}" ;;
    *"SELECT current_setting('server_version')"*)
        printf '%s\n' "${STUB_SERVER_VERSION:-18.6}" ;;
    *"SELECT version()"*)
        printf '%s\n' "${STUB_BANNER:-PostgreSQL 18.6 (pgrust 0.4-beta, build stub) on aarch64-unknown-linux-gnu, 64-bit}" ;;
    *"SELECT 1"*)
        printf '1\n' ;;
    *datallowconn*)
        printf '%s\n' "${STUB_DBLIST:-appdb
analytics
postgres}" ;;
    *pg_encoding_to_char*)
        printf '%s\n' "${STUB_ENCODING:-UTF8}" ;;
    *pgrcolumnar*)
        printf '%s\n' "${STUB_COLUMNAR:-}" ;;
    *pg_current_xact_id*)
        if [ "${stub_db:-}" = "analytics" ]; then
            printf '12399|12340|0|0\n'
        else
            printf '%s\n' "${STUB_PRE_DUMP:-12345|12340|0|0}"
        fi ;;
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
    else
        write_official_tool "$PG_BIN" "$tool"
    fi
done
# postgres -V / --version stubs both handled by write_official_tool.
# Replace postgres stub to emit the real -V shape too.
cat > "$PG_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "postgres (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0 ;;
    -V) echo "postgres (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0 ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$PG_BIN/postgres"
cat > "$PG_BIN/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "initdb (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0; fi
exit 1
EOF
chmod +x "$PG_BIN/initdb"

for tool in postgres initdb pg_dump pg_restore psql pg_dumpall; do
    write_pgrust_tool "$PGRUST_PG" "$tool"
    write_pg17_tool "$PG17_BIN" "$tool"
done
for tool in postgres initdb pg_dump psql; do
    cp "$PG_BIN/$tool" "$PG_MISSING/$tool"
done
for tool in postgres initdb pg_dump pg_restore psql; do
    cp "$PG_BIN/$tool" "$PG_MISSING_DUMPALL/$tool"
done

# --- Fixture helpers --------------------------------------------------------

SRC_DATADIR="$TMPROOT/source-datadir"
mkdir -p "$SRC_DATADIR"
export STUB_DATADIR="$SRC_DATADIR"

CASE_COUNT=0
BASE_ARGS=()
build_base_args() {
    BASE_ARGS=(
        --new-pg-bin "$PG_BIN"
        --host "$TMPROOT/source-sock" --port 55440 --user postgres
        --db appdb
        --source-datadir "$SRC_DATADIR"
        --new-datadir "$NEWDATA"
        --dump-dir "$DUMPDIR"
        --new-port 55450
    )
}
new_case() {
    CASE_COUNT=$((CASE_COUNT + 1))
    CASE_DIR="$TMPROOT/case${CASE_COUNT}-$1"
    mkdir -p "$CASE_DIR"
    NEWDATA="$CASE_DIR/newdata"
    DUMPDIR="$CASE_DIR/dumps"
    build_base_args
}

# Run a command expecting an exit code and a substring in combined output.
# Usage: run_expect CASE_NAME EXPECT_EXIT EXPECT_SUBSTR -- CMD [ARGS...]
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

# --- Tests: help and argument guards ---------------------------------------

out=$(bash "$MIGRATE" --help)
case "$out" in
    *"Usage: native_pg_migrate.sh"*) ;;
    *) fail "help" "missing Usage header" ;;
esac
case "$out" in
    *"--convert-columnar-to-heap"*) ;;
    *) fail "help" "missing --convert-columnar-to-heap" ;;
esac
case "$out" in
    *"--globals"*) ;;
    *) fail "help" "missing --globals" ;;
esac
case "$out" in
    *"--metadata"*) ;;
    *) fail "help" "missing --metadata" ;;
esac
pass "help"

new_case "usage"
run_expect "missing-db" 2 "missing --db DB" -- \
    "$MIGRATE" --new-pg-bin "$PG_BIN" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR"
run_expect "port-5432-refused" 2 "must not be 5432" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --new-port 5432 --dry-run
run_expect "new-port-equals-source" 2 "must differ from source --port" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --new-port 55440 --dry-run
assert_no_path "usage" "$NEWDATA" "$DUMPDIR"

# --- Tests: target tool validation -----------------------------------------

new_case "pgrust-target"
run_expect "pgrust-target-refused" 1 "must be official PostgreSQL 18, not pgrust" -- \
    env NEW_PG_BIN="$PGRUST_PG" "$MIGRATE" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "pgrust-target" "$NEWDATA" "$DUMPDIR"

new_case "wrong-major"
run_expect "wrong-major-refused" 1 "major version 17 is not supported" -- \
    "$MIGRATE" --new-pg-bin "$PG17_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "wrong-major" "$NEWDATA" "$DUMPDIR"

new_case "missing-tool"
run_expect "missing-pg-restore-refused" 1 "required official PostgreSQL 18 tool 'pg_restore' not found" -- \
    "$MIGRATE" --new-pg-bin "$PG_MISSING" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "missing-tool" "$NEWDATA" "$DUMPDIR"

new_case "globals-missing-pg-dumpall"
run_expect "globals-requires-pg-dumpall" 1 "tool 'pg_dumpall' not found" -- \
    "$MIGRATE" --new-pg-bin "$PG_MISSING_DUMPALL" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --globals --dry-run
assert_no_path "globals-missing-pg-dumpall" "$NEWDATA" "$DUMPDIR"

# --- Tests: target path safety ---------------------------------------------

new_case "nonempty-datadir"
mkdir -p "$NEWDATA"
printf 'sentinel\n' > "$NEWDATA/keep-me.txt"
run_expect "non-empty-datadir-refused" 1 "refusing non-empty --new-datadir" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
if [ "$(cat "$NEWDATA/keep-me.txt" 2>/dev/null || true)" != "sentinel" ]; then
    fail "non-empty-datadir-refused" "existing sentinel file changed"
fi
assert_no_path "non-empty-datadir-refused" "$DUMPDIR"

new_case "datadir-inside-source"
NEWDATA="$SRC_DATADIR/newchild"
build_base_args
run_expect "new-datadir-inside-source-refused" 1 "is the same as or inside the old/source data directory" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "new-datadir-inside-source-refused" "$NEWDATA" "$DUMPDIR"

new_case "connected-source-overlap"
NEWDATA="$SRC_DATADIR/connected-child"
run_expect "connected-source-datadir-overlap-refused" 1 "overlaps the connected source server's data_directory" -- \
    "$MIGRATE" --new-pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --new-port 55450 --dry-run
assert_no_path "connected-source-datadir-overlap-refused" "$NEWDATA" "$DUMPDIR"

# --- Tests: source validation ----------------------------------------------

new_case "source-connect-fail"
run_expect "source-connect-failure" 1 "cannot connect to source database" -- \
    env STUB_CONNECT_FAIL=1 "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "source-connect-failure" "$NEWDATA" "$DUMPDIR"

new_case "source-non-utf8"
run_expect "non-utf8-source-refused" 1 "refusing non-UTF8 source database 'appdb'" -- \
    env STUB_ENCODING=LATIN1 "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "non-utf8-source-refused" "$NEWDATA" "$DUMPDIR"

new_case "source-wrong-major"
run_expect "source-wrong-major-refused" 1 "connected source is not PostgreSQL 18 compatible" -- \
    env STUB_SERVER_VERSION_NUM=170002 STUB_BANNER="PostgreSQL 17.2" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run

# --- Tests: dry-run / --check ----------------------------------------------

new_case "dryrun"
run_expect "ordinary-dry-run" 0 "dry-run: validation OK" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
out=$(env STUB_DATADIR="$SRC_DATADIR" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run 2>&1)
case "$out" in *"dry-run: columnar=none"*) ;; *) fail "ordinary-dry-run" "missing columnar=none: $out" ;; esac
case "$out" in *"dry-run: globals=disabled"*) ;; *) fail "ordinary-dry-run" "missing globals=disabled warning: $out" ;; esac
case "$out" in *"dry-run: metadata=disabled"*) ;; *) fail "ordinary-dry-run" "missing metadata=disabled warning: $out" ;; esac
case "$out" in *"dry-run: extensions=verified available"*) ;; *) fail "ordinary-dry-run" "missing extensions verified: $out" ;; esac
assert_no_path "ordinary-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "check-alias"
run_expect "check-alias-dry-run" 0 "dry-run: validation OK" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --check
assert_no_path "check-alias-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "all-databases-dryrun"
run_expect "all-databases-dry-run" 0 "dry-run: databases (3): appdb analytics postgres" -- \
    env STUB_DBLIST="$(printf 'appdb\nanalytics\npostgres')" "$MIGRATE" \
    --new-pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --all-databases --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --new-port 55450 --dry-run
assert_no_path "all-databases-dry-run" "$NEWDATA" "$DUMPDIR"

# --- Tests: columnar policy ------------------------------------------------

new_case "columnar-refusal"
run_expect "columnar-default-refusal-real" 1 "refusing migration: source contains pgrcolumnar table(s)" -- \
    env STUB_COLUMNAR="public.events||r" "$MIGRATE" "${BASE_ARGS[@]}"
assert_no_path "columnar-default-refusal-real" "$NEWDATA" "$DUMPDIR"

new_case "columnar-refusal-dryrun"
out=$(env STUB_COLUMNAR="public.events||r" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run 2>&1) && \
    fail "columnar-default-refusal-dry-run" "expected non-zero exit"
case "$out" in *"appdb:public.events"*) ;; *) fail "columnar-default-refusal-dry-run" "missing table list: $out" ;; esac
case "$out" in *"--convert-columnar-to-heap"*) ;; *) fail "columnar-default-refusal-dry-run" "missing remediation: $out" ;; esac
pass "columnar-default-refusal-dry-run"
assert_no_path "columnar-default-refusal-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "columnar-convert-dryrun"
run_expect "columnar-convert-dry-run" 0 "columnar=convert-to-heap (1 table(s): appdb:public.events" -- \
    env STUB_COLUMNAR="public.events||r" "$MIGRATE" "${BASE_ARGS[@]}" --convert-columnar-to-heap --dry-run
assert_no_path "columnar-convert-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "columnar-reloptions"
run_expect "columnar-convert-reloptions-refused" 1 "cannot safely convert pgrcolumnar table(s)" -- \
    env STUB_COLUMNAR="public.events|sorted_by=kind|r" "$MIGRATE" "${BASE_ARGS[@]}" --convert-columnar-to-heap --dry-run
out=$(env STUB_COLUMNAR="public.events|sorted_by=kind|r" "$MIGRATE" "${BASE_ARGS[@]}" --convert-columnar-to-heap --dry-run 2>&1 || true)
case "$out" in *"reloptions=sorted_by=kind"*) ;; *) fail "columnar-convert-reloptions-refused" "missing reloptions detail: $out" ;; esac
assert_no_path "columnar-convert-reloptions-refused" "$NEWDATA" "$DUMPDIR"

new_case "columnar-partitioned"
run_expect "columnar-convert-partition-refused" 1 "relkind=p" -- \
    env STUB_COLUMNAR="public.events||p" "$MIGRATE" "${BASE_ARGS[@]}" --convert-columnar-to-heap --dry-run

# --- Tests: extension policy -----------------------------------------------

new_case "ext-unsupported"
run_expect "unsupported-extension-refused" 1 "refusing migration: source extension(s) are not available" -- \
    env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run 2>&1 || true)
case "$out" in *"appdb:pgcrypto=1.4"*) ;; *) fail "unsupported-extension-refused" "missing extension name: $out" ;; esac
assert_no_path "unsupported-extension-refused" "$NEWDATA" "$DUMPDIR"

new_case "ext-supported"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
run_expect "supported-extension-dry-run" 0 "dry-run: validation OK" -- \
    env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --dry-run
assert_no_path "supported-extension-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "globals-enabled"
run_expect "globals-enabled-dry-run" 0 "globals=enabled" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --dry-run
assert_no_path "globals-enabled-dry-run" "$NEWDATA" "$DUMPDIR"

# --- Tests: logical_upgrade.sh non-UTF8 refusal guard -----------------------

LG_PG="$TMPROOT/lg-pg/bin"
LG_PGRUST="$TMPROOT/lg-pgrust/bin"
mkdir -p "$LG_PG" "$LG_PGRUST/share/extension"
for tool in pg_dump pg_restore; do
    cat > "$LG_PG/$tool" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then echo "$tool (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0; fi
exit 1
EOF
    chmod +x "$LG_PG/$tool"
done
cat > "$LG_PG/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0; fi
sql=""
stub_db=""
while [ $# -gt 0 ]; do
    case "${1:-}" in
        -c) shift; sql=${1:-} ;;
        -h) shift ;;
        -p) shift ;;
        -U) shift ;;
        -d) shift; stub_db=${1:-} ;;
    esac
    shift
done
case "$sql" in
    *"current_setting('server_version_num'), current_setting('server_version')"*)
        printf '180007|18.7\n' ;;
    *"SELECT 1"*)
        printf '1\n' ;;
    *pg_encoding_to_char*)
        printf '%s\n' "${STUB_ENCODING:-UTF8}" ;;
    *"SHOW data_directory"*)
        printf '%s\n' "${STUB_DATADIR:-}" ;;
    *pg_tablespace*)
        printf '%s\n' "${STUB_TABLESPACES:-}" ;;
    *pg_replication_slots*)
        printf '%s\n' "${STUB_SLOTS:-}" ;;
    *pg_subscription*)
        printf '%s\n' "${STUB_SUBSCRIPTIONS:-}" ;;
    *pg_current_xact_id*)
        if [ "${stub_db:-}" = "analytics" ]; then
            printf '12399|12340|0|0\n'
        else
            printf '%s\n' "${STUB_PRE_DUMP:-12345|12340|0|0}"
        fi ;;
    *pg_extension*)
        printf '%s\n' "${STUB_EXTENSIONS:-plpgsql|1.0}" ;;
    *)
        exit 1 ;;
esac
EOF
chmod +x "$LG_PG/psql"
cat > "$LG_PG/pg_dumpall" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "pg_dumpall (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)"; exit 0; fi
exit 1
EOF
chmod +x "$LG_PG/pg_dumpall"
LG_PG_MISSING_DUMPALL="$TMPROOT/lg-pg-missing-dumpall/bin"
mkdir -p "$LG_PG_MISSING_DUMPALL"
for tool in pg_dump pg_restore psql; do
    cp "$LG_PG/$tool" "$LG_PG_MISSING_DUMPALL/$tool"
done
cat > "$LG_PGRUST/postgres" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)"; exit 0 ;;
    -V) echo "postgres (PostgreSQL) 18.6"; exit 0 ;;
    *) exit 1 ;;
esac
EOF
cat > "$LG_PGRUST/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "initdb (pgrust) 18.6"; exit 0; fi
exit 1
EOF
chmod +x "$LG_PGRUST/postgres" "$LG_PGRUST/initdb"
printf 'kspell\n' > "$LG_PGRUST/share/postgres.bki"
printf 'default_version = '\''1.0'\''\n' > "$LG_PGRUST/share/extension/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$LG_PGRUST/share/extension/pgcrypto.control"
printf 'default_version = '\''1.8'\''\n' > "$LG_PGRUST/share/extension/hstore.control"

new_case "logical-nonutf8"
run_expect "logical-non-utf8-refused" 1 "refusing non-UTF8 source database(s): latin1db=LATIN1" -- \
    env STUB_ENCODING=LATIN1 bash "$LOGICAL" \
    --pg-bin "$LG_PG" --new-pgrust-bin "$LG_PGRUST" --share-dir "$LG_PGRUST/share" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --db latin1db --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --new-port 55434 --dry-run
assert_no_path "logical-non-utf8-refused" "$NEWDATA" "$DUMPDIR"

# --- Tests: W177 globals/metadata/tablespace/slot/subscription guards ------

out=$(bash "$LOGICAL" --help)
case "$out" in
    *"--globals"*"--metadata"*) ;;
    *) fail "logical-help-w177" "missing --globals/--metadata in logical_upgrade.sh help" ;;
esac
pass "logical-help-w177"

LG_BASE_ARGS=(
    --pg-bin "$LG_PG" --new-pgrust-bin "$LG_PGRUST" --share-dir "$LG_PGRUST/share"
    --host "$TMPROOT/source-sock" --port 55440 --user postgres
    --db appdb --source-datadir "$SRC_DATADIR"
    --new-port 55434
)

new_case "metadata-without-globals-native"
run_expect "metadata-requires-globals-native" 2 "--metadata requires --globals" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --metadata --dry-run
new_case "metadata-without-globals-logical"
run_expect "metadata-requires-globals-logical" 2 "--metadata requires --globals" -- \
    bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --metadata --dry-run
assert_no_path "metadata-requires-globals" "$NEWDATA" "$DUMPDIR"

new_case "tablespace-native"
run_expect "tablespace-refused-native" 1 "refusing migration: source uses non-default tablespace(s): ts_app" -- \
    env STUB_TABLESPACES=ts_app "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "tablespace-refused-native" "$NEWDATA" "$DUMPDIR"

new_case "tablespace-logical"
run_expect "tablespace-refused-logical" 1 "refusing migration: source uses non-default tablespace(s): ts_app" -- \
    env STUB_TABLESPACES=ts_app bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "tablespace-refused-logical" "$NEWDATA" "$DUMPDIR"

new_case "slot-native"
run_expect "slot-refused-native" 1 "refusing migration: source has replication slot(s): w177_slot|logical|appdb" -- \
    env STUB_SLOTS="w177_slot|logical|appdb" "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "slot-refused-native" "$NEWDATA" "$DUMPDIR"

new_case "slot-logical"
run_expect "slot-refused-logical" 1 "refusing migration: source has replication slot(s): w177_slot|logical|appdb" -- \
    env STUB_SLOTS="w177_slot|logical|appdb" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "slot-refused-logical" "$NEWDATA" "$DUMPDIR"

new_case "subscription-native"
run_expect "subscription-refused-native" 1 "refusing migration: source database 'appdb' has subscription(s): sub1" -- \
    env STUB_SUBSCRIPTIONS=sub1 "$MIGRATE" "${BASE_ARGS[@]}" --dry-run
assert_no_path "subscription-refused-native" "$NEWDATA" "$DUMPDIR"

new_case "subscription-logical"
run_expect "subscription-refused-logical" 1 "refusing migration: source database 'appdb' has subscription(s): sub1" -- \
    env STUB_SUBSCRIPTIONS=sub1 bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "subscription-refused-logical" "$NEWDATA" "$DUMPDIR"

new_case "metadata-dryrun-native"
out=$(env STUB_COLUMNAR="" "$MIGRATE" "${BASE_ARGS[@]}" --globals --metadata --dry-run 2>&1) || \
    fail "metadata-dry-run-native" "expected exit 0"
case "$out" in *"metadata=enabled"*) ;; *) fail "metadata-dry-run-native" "missing metadata=enabled: $out" ;; esac
case "$out" in *"globals=enabled"*) ;; *) fail "metadata-dry-run-native" "missing globals=enabled: $out" ;; esac
pass "metadata-dry-run-native"
assert_no_path "metadata-dry-run-native" "$NEWDATA" "$DUMPDIR"

new_case "metadata-dryrun-logical"
out=$(bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --globals --metadata --dry-run 2>&1) || \
    fail "metadata-dry-run-logical" "expected exit 0"
case "$out" in *"metadata=enabled"*) ;; *) fail "metadata-dry-run-logical" "missing metadata=enabled: $out" ;; esac
case "$out" in *"globals=enabled"*) ;; *) fail "metadata-dry-run-logical" "missing globals=enabled: $out" ;; esac
case "$out" in *"source-feature guards"*) ;; *) fail "metadata-dry-run-logical" "missing source-feature guards: $out" ;; esac
pass "metadata-dry-run-logical"
assert_no_path "metadata-dry-run-logical" "$NEWDATA" "$DUMPDIR"

new_case "logical-globals-missing-pg-dumpall"
run_expect "logical-globals-requires-pg-dumpall" 1 "required tool 'pg_dumpall' not found" -- \
    bash "$LOGICAL" --pg-bin "$LG_PG_MISSING_DUMPALL" --new-pgrust-bin "$LG_PGRUST" --share-dir "$LG_PGRUST/share" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres --db appdb \
    --source-datadir "$SRC_DATADIR" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --new-port 55434 \
    --globals --dry-run
assert_no_path "logical-globals-requires-pg-dumpall" "$NEWDATA" "$DUMPDIR"


# --- Tests: W191 tablespace mapping and replication manifest semantics ------

out=$(bash "$MIGRATE" --help)
case "$out" in
    *"--tablespace-map"*) ;;
    *) fail "help-w191-native" "missing --tablespace-map in native_pg_migrate.sh help" ;;
esac
case "$out" in
    *"--replication-plan"*) ;;
    *) fail "help-w191-native" "missing --replication-plan in native_pg_migrate.sh help" ;;
esac
out=$(bash "$LOGICAL" --help)
case "$out" in
    *"--slot-mode"*"--subscription-mode"*"--tablespace-dir"*) ;;
    *) fail "help-w191-logical" "missing W191 options in logical_upgrade.sh help" ;;
esac
pass "w191-help-options"

TS_ROW='w191_ts|w191_ts|postgres|postgres'
TS_ROW2='w191_ts2|w191_ts2|postgres|postgres'
TS_OWNER_ROW='w191_ts|w191_ts|app_owner|app_owner'
SLOT_ROW='w191_slot|logical|appdb|test_decoding|false|false|0/16B3748|0/16B3748'
SLOT_ACTIVE_ROW='w191_act|logical|appdb|test_decoding|false|true|0/16B3800|0/16B3800'
SUB_ROW='w191_sub|postgres|false|false|w191_slot|w191_pub|false|off|REDACTED'

new_case "ts-map-unmapped-source"
mkdir -p "$CASE_DIR/ts_dst"
run_expect "ts-map-unmapped-source-refused" 1 "source non-default tablespace 'w191_ts2' is not mapped" -- \
    env STUB_TABLESPACES="$(printf '%s\n%s' "$TS_ROW" "$TS_ROW2")" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run
assert_no_path "ts-map-unmapped-source-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-map-unknown-source"
mkdir -p "$CASE_DIR/ts_dst" "$CASE_DIR/ts_other"
run_expect "ts-map-unknown-source-refused" 1 "--tablespace-map source tablespace 'w191_missing' does not exist on source" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" \
    --tablespace-map w191_missing=w191_other --tablespace-dir "w191_other=$CASE_DIR/ts_other" --dry-run
assert_no_path "ts-map-unknown-source-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-map-duplicate-source"
mkdir -p "$CASE_DIR/ts_a" "$CASE_DIR/ts_b"
run_expect "ts-map-duplicate-source-refused" 2 "duplicate --tablespace-map source tablespace 'w191_ts'" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_a --tablespace-map w191_ts=w191_b \
    --tablespace-dir "w191_a=$CASE_DIR/ts_a" --tablespace-dir "w191_b=$CASE_DIR/ts_b" --dry-run
assert_no_path "ts-map-duplicate-source-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-map-duplicate-target"
mkdir -p "$CASE_DIR/ts_a"
run_expect "ts-map-duplicate-target-refused" 2 "duplicate --tablespace-map target tablespace 'w191_new'" -- \
    env STUB_TABLESPACES="$(printf '%s\n%s' "$TS_ROW" "$TS_ROW2")" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-map w191_ts2=w191_new \
    --tablespace-dir "w191_new=$CASE_DIR/ts_a" --dry-run

new_case "ts-dir-missing-target"
run_expect "ts-map-missing-dir-refused" 2 "--tablespace-map target 'w191_new' requires --tablespace-dir" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --dry-run

new_case "ts-dir-unknown-target"
mkdir -p "$CASE_DIR/ts_a" "$CASE_DIR/ts_b"
run_expect "ts-dir-unknown-target-refused" 2 "--tablespace-dir target 'w191_other' is not referenced" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_a" \
    --tablespace-dir "w191_other=$CASE_DIR/ts_b" --dry-run

new_case "ts-dir-relative"
run_expect "ts-dir-relative-refused" 2 "must be an absolute path" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=relative/dir" --dry-run

new_case "ts-dir-nonempty"
mkdir -p "$CASE_DIR/ts_dst"
printf 'sentinel\n' > "$CASE_DIR/ts_dst/keep.txt"
run_expect "ts-dir-nonempty-refused" 1 "refusing non-empty target tablespace directory" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run
if [ "$(cat "$CASE_DIR/ts_dst/keep.txt" 2>/dev/null || true)" != "sentinel" ]; then
    fail "ts-dir-nonempty-refused" "sentinel file changed"
fi
assert_no_path "ts-dir-nonempty-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-dir-unsafe-mode"
mkdir -p "$CASE_DIR/ts_dst"
chmod 777 "$CASE_DIR/ts_dst"
run_expect "ts-dir-unsafe-mode-refused" 1 "unsafe permissions on --tablespace-dir" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run
chmod 700 "$CASE_DIR/ts_dst"
assert_no_path "ts-dir-unsafe-mode-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-dir-symlink"
mkdir -p "$CASE_DIR/ts_real"
ln -s "$CASE_DIR/ts_real" "$CASE_DIR/ts_link"
run_expect "ts-dir-symlink-refused" 1 "symlink component" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_link" --dry-run
assert_no_path "ts-dir-symlink-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-dir-missing-parent"
run_expect "ts-dir-missing-parent-refused" 1 "parent directory does not exist" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/no-parent/ts_dst" --dry-run
assert_no_path "ts-dir-missing-parent-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-dir-overlap-newdatadir"
run_expect "ts-dir-overlap-newdatadir-refused" 1 "overlaps --new-datadir" -- \
    env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$NEWDATA" --dry-run
assert_no_path "ts-dir-overlap-newdatadir-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-owner-role-no-globals"
mkdir -p "$CASE_DIR/ts_dst"
run_expect "ts-owner-role-no-globals-refused" 1 "is owned by role 'app_owner' but --globals was not given" -- \
    env STUB_TABLESPACES="$TS_OWNER_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run
assert_no_path "ts-owner-role-no-globals-refused" "$NEWDATA" "$DUMPDIR"

new_case "ts-valid-missing-dir-dryrun"
out=$(env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_future" --dry-run 2>&1) || \
    fail "ts-valid-map-dry-run-native" "expected exit 0"
case "$out" in *"tablespace-map=enabled maps=1"*) ;; *) fail "ts-valid-map-dry-run-native" "missing tablespace-map info: $out" ;; esac
pass "ts-valid-map-dry-run-native"
assert_no_path "ts-valid-map-dry-run-native" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/ts_future"

new_case "ts-valid-existing-empty-dir-dryrun"
mkdir -p "$CASE_DIR/ts_dst"
chmod 700 "$CASE_DIR/ts_dst"
out=$(env STUB_TABLESPACES="$TS_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run 2>&1) || \
    fail "ts-valid-map-existing-dir-dry-run-native" "expected exit 0"
case "$out" in *"tablespace-map=enabled maps=1"*) ;; *) fail "ts-valid-map-existing-dir-dry-run-native" "missing tablespace-map info: $out" ;; esac
pass "ts-valid-map-existing-dir-dry-run-native"
assert_no_path "ts-valid-map-existing-dir-dry-run-native" "$NEWDATA" "$DUMPDIR"

new_case "ts-valid-logical-dryrun"
out=$(env STUB_TABLESPACES="$TS_OWNER_ROW" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --globals \
    --tablespace-map w191_ts=w191_new --tablespace-dir "w191_new=$CASE_DIR/ts_dst" --dry-run 2>&1) || \
    fail "ts-valid-map-dry-run-logical" "expected exit 0"
case "$out" in *"tablespace-map=enabled maps=1"*) ;; *) fail "ts-valid-map-dry-run-logical" "missing tablespace-map info: $out" ;; esac
pass "ts-valid-map-dry-run-logical"
assert_no_path "ts-valid-map-dry-run-logical" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/ts_dst"

new_case "slot-mode-invalid"
run_expect "slot-mode-invalid-refused" 2 "--slot-mode must be refuse or manifest" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --slot-mode bogus --dry-run
new_case "subscription-mode-invalid"
run_expect "subscription-mode-invalid-refused" 2 "--subscription-mode must be refuse or manifest" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --subscription-mode bogus --dry-run
new_case "manifest-plan-required"
run_expect "slot-manifest-requires-plan" 2 "requires --replication-plan FILE" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --slot-mode manifest --dry-run
new_case "plan-requires-manifest"
run_expect "plan-without-manifest-refused" 2 "--replication-plan requires --slot-mode manifest" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --replication-plan "$CASE_DIR/plan.txt" --dry-run

new_case "slot-manifest-dryrun"
out=$(env STUB_SLOTS="$SLOT_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --slot-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run 2>&1) || \
    fail "slot-manifest-dry-run-native" "expected exit 0"
case "$out" in *"slot-mode=manifest"*"source_slots_present=1"*) ;; *) fail "slot-manifest-dry-run-native" "missing manifest dry-run info: $out" ;; esac
pass "slot-manifest-dry-run-native"
assert_no_path "slot-manifest-dry-run-native" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/plan.txt"

new_case "slot-active-manifest-dryrun"
out=$(env STUB_SLOTS="$SLOT_ACTIVE_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --slot-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run 2>&1) || \
    fail "slot-active-manifest-dry-run-native" "expected exit 0"
case "$out" in *"source_slots_present=1"*) ;; *) fail "slot-active-manifest-dry-run-native" "missing active slot presence: $out" ;; esac
pass "slot-active-manifest-dry-run-native"
assert_no_path "slot-active-manifest-dry-run-native" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/plan.txt"

new_case "sub-manifest-dryrun"
out=$(env STUB_SUBSCRIPTIONS="$SUB_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --subscription-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run 2>&1) || \
    fail "subscription-manifest-dry-run-native" "expected exit 0"
case "$out" in *"subscription-mode=manifest"*"source_subscriptions_present=1"*) ;; *) fail "subscription-manifest-dry-run-native" "missing subscription manifest info: $out" ;; esac
pass "subscription-manifest-dry-run-native"
assert_no_path "subscription-manifest-dry-run-native" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/plan.txt"

new_case "sub-manifest-dryrun-logical"
out=$(env STUB_SUBSCRIPTIONS="$SUB_ROW" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --subscription-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run 2>&1) || \
    fail "subscription-manifest-dry-run-logical" "expected exit 0"
case "$out" in *"subscription-mode=manifest"*"source_subscriptions_present=1"*) ;; *) fail "subscription-manifest-dry-run-logical" "missing subscription manifest info: $out" ;; esac
pass "subscription-manifest-dry-run-logical"
assert_no_path "subscription-manifest-dry-run-logical" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/plan.txt"

new_case "plan-existing"
printf 'sentinel\n' > "$CASE_DIR/plan.txt"
run_expect "plan-existing-refused" 1 "refusing existing --replication-plan path" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --slot-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run
if [ "$(cat "$CASE_DIR/plan.txt" 2>/dev/null || true)" != "sentinel" ]; then
    fail "plan-existing-refused" "existing plan file changed"
fi
assert_no_path "plan-existing-refused" "$NEWDATA" "$DUMPDIR"

new_case "plan-symlink"
printf 'sentinel\n' > "$CASE_DIR/real.txt"
ln -s "$CASE_DIR/real.txt" "$CASE_DIR/plan.link"
run_expect "plan-symlink-refused" 1 "refusing symlink --replication-plan path" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --slot-mode manifest --replication-plan "$CASE_DIR/plan.link" --dry-run
assert_no_path "plan-symlink-refused" "$NEWDATA" "$DUMPDIR"

new_case "plan-parent-missing"
run_expect "plan-parent-missing-refused" 1 "--replication-plan parent directory does not exist" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --slot-mode manifest --replication-plan "$CASE_DIR/no-dir/plan.txt" --dry-run
assert_no_path "plan-parent-missing-refused" "$NEWDATA" "$DUMPDIR"

new_case "plan-inside-dumpdir"
out=$(env STUB_SLOTS="$SLOT_ROW" STUB_SUBSCRIPTIONS="$SUB_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --slot-mode manifest --subscription-mode manifest --replication-plan "$DUMPDIR/plan.txt" --dry-run 2>&1) || \
    fail "plan-dumpdir-missing-allowed-dry-run" "expected exit 0"
case "$out" in *"replication-plan=$DUMPDIR/plan.txt"*) ;; *) fail "plan-dumpdir-missing-allowed-dry-run" "missing plan path: $out" ;; esac
pass "plan-dumpdir-missing-allowed-dry-run"
assert_no_path "plan-dumpdir-missing-allowed-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "slot-manifest-sub-refuse"
run_expect "slot-manifest-still-refuses-subscriptions" 1 "source database 'appdb' has subscription(s): w191_sub" -- \
    env STUB_SLOTS="$SLOT_ROW" STUB_SUBSCRIPTIONS="$SUB_ROW" "$MIGRATE" "${BASE_ARGS[@]}" \
    --slot-mode manifest --replication-plan "$CASE_DIR/plan.txt" --dry-run
assert_no_path "slot-manifest-still-refuses-subscriptions" "$NEWDATA" "$DUMPDIR" "$CASE_DIR/plan.txt"

# --- Tests: W197 role password login / extension update / pre-dump check ------

out=$(bash "$MIGRATE" --help)
case "$out" in
    *"--test-role-login"*"--update-extensions"*"--pre-dump-check"*"--require-quiesced"*) ;;
    *) fail "help-w197-native" "missing W197 options in native_pg_migrate.sh help" ;;
esac
out=$(bash "$LOGICAL" --help)
case "$out" in
    *"--test-role-login"*"--update-extensions"*"--pre-dump-check"*"--require-quiesced"*) ;;
    *) fail "help-w197-logical" "missing W197 options in logical_upgrade.sh help" ;;
esac
pass "w197-help-options"

W197_PASSFILE="$TMPROOT/w197-pass.txt"
printf 'w197-test-secret-do-not-print\n' > "$W197_PASSFILE"
chmod 600 "$W197_PASSFILE"
W197_EMPTY="$TMPROOT/w197-empty.txt"
: > "$W197_EMPTY"

new_case "role-login-no-globals"
run_expect "role-login-requires-globals-native" 2 "--test-role-login requires --globals" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --test-role-login "app_owner:$W197_PASSFILE" --dry-run
assert_no_path "role-login-requires-globals" "$NEWDATA" "$DUMPDIR"

new_case "role-login-malformed"
run_expect "role-login-malformed-refused" 2 "--test-role-login expects USER:PASSFILE" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "app_owner" --dry-run
run_expect "role-login-bad-user-refused" 2 "invalid --test-role-login user" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "bad-user:$W197_PASSFILE" --dry-run

new_case "role-login-duplicate"
run_expect "role-login-duplicate-refused" 2 "duplicate --test-role-login user 'app_owner'" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals \
    --test-role-login "app_owner:$W197_PASSFILE" --test-role-login "app_owner:$W197_PASSFILE" --dry-run

new_case "role-login-superuser"
run_expect "role-login-bootstrap-superuser-refused" 2 "bootstrap superuser" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "postgres:$W197_PASSFILE" --dry-run

new_case "role-login-passfiles"
run_expect "role-login-missing-passfile-refused" 1 "passfile is not a regular file" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "app_owner:$CASE_DIR/nope.txt" --dry-run
run_expect "role-login-empty-passfile-refused" 1 "passfile first line is empty" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "app_owner:$W197_EMPTY" --dry-run
assert_no_path "role-login-passfiles" "$NEWDATA" "$DUMPDIR"

new_case "role-login-dryrun-native"
out=$("$MIGRATE" "${BASE_ARGS[@]}" --globals --test-role-login "app_owner:$W197_PASSFILE" --dry-run 2>&1) || \
    fail "role-login-dry-run-native" "expected exit 0"
case "$out" in *"test-role-login=enabled roles=app_owner"*) ;; *) fail "role-login-dry-run-native" "missing test-role-login info: $out" ;; esac
case "$out" in *"w197-test-secret-do-not-print"*) fail "role-login-dry-run-native" "password leaked into output" ;; esac
pass "role-login-dry-run-native"
assert_no_path "role-login-dry-run-native" "$NEWDATA" "$DUMPDIR"

new_case "role-login-dryrun-logical"
out=$(bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --globals --test-role-login "app_owner:$W197_PASSFILE" --dry-run 2>&1) || \
    fail "role-login-dry-run-logical" "expected exit 0"
case "$out" in *"test-role-login=enabled roles=app_owner"*) ;; *) fail "role-login-dry-run-logical" "missing test-role-login info: $out" ;; esac
case "$out" in *"w197-test-secret-do-not-print"*) fail "role-login-dry-run-logical" "password leaked into output" ;; esac
pass "role-login-dry-run-logical"
assert_no_path "role-login-dry-run-logical" "$NEWDATA" "$DUMPDIR"

new_case "ext-update-mismatch-native"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.3')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --update-extensions --dry-run 2>&1) || \
    fail "ext-update-mismatch-dry-run-native" "expected exit 0"
case "$out" in *"extension default_version mismatch (preflight)"*) ;; *) fail "ext-update-mismatch-dry-run-native" "missing mismatch warning: $out" ;; esac
case "$out" in *"appdb:pgcrypto source=1.3 target_default=1.4"*) ;; *) fail "ext-update-mismatch-dry-run-native" "missing mismatch detail: $out" ;; esac
case "$out" in *"update-extensions=enabled"*) ;; *) fail "ext-update-mismatch-dry-run-native" "missing update-extensions=enabled: $out" ;; esac
pass "ext-update-mismatch-dry-run-native"
assert_no_path "ext-update-mismatch-dry-run-native" "$NEWDATA" "$DUMPDIR"

new_case "ext-update-match-native"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --dry-run 2>&1) || \
    fail "ext-update-match-dry-run-native" "expected exit 0"
case "$out" in *"update-extensions=disabled"*) ;; *) fail "ext-update-match-dry-run-native" "missing disabled info: $out" ;; esac
case "$out" in *"preflight mismatches=0"*) ;; *) fail "ext-update-match-dry-run-native" "missing mismatches=0 info: $out" ;; esac
case "$out" in *"extension default_version mismatch (preflight)"*) fail "ext-update-match-dry-run-native" "unexpected mismatch warning: $out" ;; esac
pass "ext-update-match-dry-run-native"

new_case "ext-update-mismatch-logical"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.3')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --update-extensions --dry-run 2>&1) || \
    fail "ext-update-mismatch-dry-run-logical" "expected exit 0"
case "$out" in *"appdb:pgcrypto source=1.3 target_default=1.4"*) ;; *) fail "ext-update-mismatch-dry-run-logical" "missing mismatch detail: $out" ;; esac
case "$out" in *"update-extensions=enabled"*) ;; *) fail "ext-update-mismatch-dry-run-logical" "missing update-extensions=enabled: $out" ;; esac
pass "ext-update-mismatch-dry-run-logical"
assert_no_path "ext-update-mismatch-dry-run-logical" "$NEWDATA" "$DUMPDIR"

new_case "pre-dump-check-native"
out=$("$MIGRATE" "${BASE_ARGS[@]}" --pre-dump-check --dry-run 2>&1) || \
    fail "pre-dump-check-dry-run-native" "expected exit 0"
case "$out" in *"pre-dump-check: database 'appdb' current_xid=12345 snapshot_xmin=12340 other_open_txns=0 other_active_backends=0"*) ;; *) fail "pre-dump-check-dry-run-native" "missing per-db report: $out" ;; esac
case "$out" in *"pre-dump-check=enabled require-quiesced=0"*) ;; *) fail "pre-dump-check-dry-run-native" "missing dry-run info: $out" ;; esac
pass "pre-dump-check-dry-run-native"
assert_no_path "pre-dump-check-dry-run-native" "$NEWDATA" "$DUMPDIR"

new_case "pre-dump-quiesced-violation"
run_expect "require-quiesced-open-txn-refused" 1 "--require-quiesced found open/active client transaction(s) on source: appdb(open_txns=2,active=0)" -- \
    env STUB_PRE_DUMP="12345|12340|2|0" "$MIGRATE" "${BASE_ARGS[@]}" --require-quiesced --dry-run
assert_no_path "require-quiesced-open-txn-refused" "$NEWDATA" "$DUMPDIR"

new_case "pre-dump-quiesced-clean"
out=$("$MIGRATE" "${BASE_ARGS[@]}" --require-quiesced --dry-run 2>&1) || \
    fail "require-quiesced-clean-dry-run" "expected exit 0"
case "$out" in *"require-quiesced=1"*) ;; *) fail "require-quiesced-clean-dry-run" "missing require-quiesced=1: $out" ;; esac
pass "require-quiesced-clean-dry-run"

new_case "pre-dump-snapshot-mismatch"
out=$(env STUB_DBLIST="$(printf 'appdb\nanalytics\npostgres')" "$MIGRATE" \
    --new-pg-bin "$PG_BIN" \
    --host "$TMPROOT/source-sock" --port 55440 --user postgres \
    --all-databases --source-datadir "$SRC_DATADIR" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --new-port 55450 \
    --pre-dump-check --dry-run 2>&1) || \
    fail "pre-dump-snapshot-mismatch" "expected exit 0"
case "$out" in *"recorded current_xid differs across databases"*) ;; *) fail "pre-dump-snapshot-mismatch" "missing mismatch warning: $out" ;; esac
case "$out" in *"snapshot_mismatch_warn=1"*) ;; *) fail "pre-dump-snapshot-mismatch" "missing snapshot_mismatch_warn=1: $out" ;; esac
pass "pre-dump-snapshot-mismatch"
assert_no_path "pre-dump-snapshot-mismatch" "$NEWDATA" "$DUMPDIR"

new_case "pre-dump-check-logical"
out=$(bash "$LOGICAL" "${LG_BASE_ARGS[@]}" --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" \
    --require-quiesced --dry-run 2>&1) || \
    fail "pre-dump-check-dry-run-logical" "expected exit 0"
case "$out" in *"pre-dump-check: database 'appdb' current_xid=12345"*"require-quiesced=1"*) ;; *) fail "pre-dump-check-dry-run-logical" "missing logical pre-dump report: $out" ;; esac
pass "pre-dump-check-dry-run-logical"
assert_no_path "pre-dump-check-dry-run-logical" "$NEWDATA" "$DUMPDIR"

# --- Tests: W205 extension compatibility preflight ---------------------------

out=$(bash "$MIGRATE" --help)
case "$out" in
    *"--extension-preflight"*"--allow-missing-extension"*) ;;
    *) fail "help-w205-native" "missing W205 extension preflight options in native help" ;;
esac
out=$(bash "$LOGICAL" --help)
case "$out" in
    *"--extension-preflight"*"--allow-missing-extension"*) ;;
    *) fail "help-w205-logical" "missing W205 extension preflight options in logical help" ;;
esac
pass "w205-help-options"

new_case "w205-ext-native-supported"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
printf 'default_version = '\''1.8'\''\n' > "$EXTDIR/hstore.control"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\nhstore|1.8')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --extension-preflight --dry-run 2>&1) || \
    fail "w205-native-supported-dry-run" "expected exit 0"
case "$out" in *"preflight_ok=3 preflight_missing=0 preflight_allowed_missing=0"*) ;; *) fail "w205-native-supported-dry-run" "missing ok counters: $out" ;; esac
case "$out" in *"dry-run: extension-preflight=enabled"*) ;; *) fail "w205-native-supported-dry-run" "missing extension-preflight line: $out" ;; esac
pass "w205-native-supported-dry-run"
assert_no_path "w205-native-supported-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-native-missing"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\npostgis|3.4\nplpython3u|1.0')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --extension-preflight --dry-run 2>&1 || true)
case "$out" in *"refusing migration: source extension(s) are not available"*) ;; *) fail "w205-native-missing-ext" "missing fail-closed message: $out" ;; esac
case "$out" in *"appdb:postgis=3.4"*"appdb:plpython3u=1.0"*) ;; *) fail "w205-native-missing-ext" "missing unsupported names: $out" ;; esac
case "$out" in *"extensions_preflight_missing=2"*) ;; *) fail "w205-native-missing-ext" "missing extensions_preflight_missing counter: $out" ;; esac
case "$out" in *"no C ABI/dlopen"*) ;; *) fail "w205-native-missing-ext" "missing boundary wording: $out" ;; esac
pass "w205-native-missing-ext"
assert_no_path "w205-native-missing-ext" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-native-allow-missing"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
printf 'default_version = '\''1.4'\''\n' > "$EXTDIR/pgcrypto.control"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\npostgis|3.4')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --extension-preflight --allow-missing-extension postgis --dry-run 2>&1) || \
    fail "w205-native-allow-missing" "expected exit 0 with explicit override"
case "$out" in *"preflight_ok=2 preflight_missing=0 preflight_allowed_missing=1"*) ;; *) fail "w205-native-allow-missing" "missing allowed counter: $out" ;; esac
case "$out" in *"allowed by unsafe --allow-missing-extension"*) ;; *) fail "w205-native-allow-missing" "missing unsafe warning: $out" ;; esac
pass "w205-native-allow-missing"
assert_no_path "w205-native-allow-missing" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-native-malformed"
EXTDIR="$CASE_DIR/extensions"
mkdir -p "$EXTDIR"
printf 'default_version = '\''1.0'\''\n' > "$EXTDIR/plpgsql.control"
run_expect "w205-native-malformed-metadata-refused" 1 "unexpected source extension metadata" -- \
    env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\nbad name|1.0')" "$MIGRATE" "${BASE_ARGS[@]}" \
    --extension-dir "$EXTDIR" --dry-run
run_expect "w205-native-bad-allow-name-refused" 2 "invalid --allow-missing-extension name" -- \
    "$MIGRATE" "${BASE_ARGS[@]}" --allow-missing-extension "bad name" --dry-run
assert_no_path "w205-ext-native-malformed" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-logical-supported"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\nhstore|1.8')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --extension-preflight --dry-run 2>&1) || \
    fail "w205-logical-supported-dry-run" "expected exit 0"
case "$out" in *"preflight_ok=3 preflight_missing=0 preflight_allowed_missing=0"*) ;; *) fail "w205-logical-supported-dry-run" "missing ok counters: $out" ;; esac
case "$out" in *"dry-run: extensions=verified available in"*) ;; *) fail "w205-logical-supported-dry-run" "missing extensions verified line: $out" ;; esac
pass "w205-logical-supported-dry-run"
assert_no_path "w205-logical-supported-dry-run" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-logical-missing"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npostgis|3.4\nplpython3u|1.0')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --extension-preflight --dry-run 2>&1 || true)
case "$out" in *"refusing migration: source extension(s) are not available in the pgrust target"*) ;; *) fail "w205-logical-missing-ext" "missing fail-closed message: $out" ;; esac
case "$out" in *"appdb:postgis=3.4"*"appdb:plpython3u=1.0"*) ;; *) fail "w205-logical-missing-ext" "missing unsupported names: $out" ;; esac
case "$out" in *"extensions_preflight_missing=2"*) ;; *) fail "w205-logical-missing-ext" "missing extensions_preflight_missing counter: $out" ;; esac
case "$out" in *"no C ABI/dlopen"*) ;; *) fail "w205-logical-missing-ext" "missing boundary wording: $out" ;; esac
pass "w205-logical-missing-ext"
assert_no_path "w205-logical-missing-ext" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-logical-allow-missing"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.4\npostgis|3.4')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --extension-preflight \
    --allow-missing-extension postgis --dry-run 2>&1) || \
    fail "w205-logical-allow-missing" "expected exit 0 with explicit override"
case "$out" in *"preflight_ok=2 preflight_missing=0 preflight_allowed_missing=1"*) ;; *) fail "w205-logical-allow-missing" "missing allowed counter: $out" ;; esac
case "$out" in *"allowed by unsafe --allow-missing-extension"*) ;; *) fail "w205-logical-allow-missing" "missing unsafe warning: $out" ;; esac
pass "w205-logical-allow-missing"
assert_no_path "w205-logical-allow-missing" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-logical-malformed"
run_expect "w205-logical-malformed-metadata-refused" 1 "unexpected source extension metadata" -- \
    env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\nbad|name|1.0')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --dry-run
assert_no_path "w205-ext-logical-malformed" "$NEWDATA" "$DUMPDIR"

new_case "w205-ext-version-mismatch-with-preflight"
out=$(env STUB_EXTENSIONS="$(printf 'plpgsql|1.0\npgcrypto|1.3')" bash "$LOGICAL" "${LG_BASE_ARGS[@]}" \
    --new-datadir "$NEWDATA" --dump-dir "$DUMPDIR" --extension-preflight --update-extensions --dry-run 2>&1) || \
    fail "w205-version-mismatch-preflight" "expected exit 0 (mismatch is warning; update flag updates)"
case "$out" in *"appdb:pgcrypto source=1.3 target_default=1.4"*) ;; *) fail "w205-version-mismatch-preflight" "missing mismatch warning: $out" ;; esac
case "$out" in *"preflight_ok=2 preflight_missing=0"*) ;; *) fail "w205-version-mismatch-preflight" "missing counters: $out" ;; esac
pass "w205-version-mismatch-preflight"
assert_no_path "w205-version-mismatch-preflight" "$NEWDATA" "$DUMPDIR"

# W228 TLS/SCRAM source env/help and target server env hygiene guards.
out=$(bash "$MIGRATE" --help)
case "$out" in *"TLS/SCRAM source"*"PGSSLMODE=verify-full"*"PGSSLROOTCERT"*) ;; *) fail "w228-native-help-tls" "native help missing TLS/SCRAM source env note" ;; esac
out=$(bash "$LOGICAL" --help)
case "$out" in *"TLS/SCRAM source"*"PGSSLMODE=verify-full"*"PGSSLROOTCERT"*) ;; *) fail "w228-logical-help-tls" "logical help missing TLS/SCRAM source env note" ;; esac
grep -q 'env -u PGPASSWORD -u PGPASSFILE' "$LOGICAL" \
    || fail "w228-logical-target-env-clean" "logical target server should unset PGPASSWORD/PGPASSFILE"
grep -q 'env -u PGPASSWORD -u PGPASSFILE' "$MIGRATE" \
    || fail "w228-native-target-env-clean" "native target server should unset PGPASSWORD/PGPASSFILE"
pass "w228-tls-help-and-target-env-clean"

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
