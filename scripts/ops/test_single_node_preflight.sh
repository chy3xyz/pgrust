#!/usr/bin/env bash
# Offline tests for scripts/ops/single_node_preflight.sh. Builds synthetic
# pgrust artifact, official PG18 tool, deploy template, backup env/secret and
# PGDATA fixtures under mktemp so no real host paths, server, network, or
# systemd are required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
ROOT_DIR=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
PREFLIGHT="$SCRIPT_DIR/single_node_preflight.sh"
CURRENT_OWNER=$(id -un)

if ! command -v python3 >/dev/null 2>&1; then
    echo "$SCRIPT_NAME: python3 is required for JSON fixtures" >&2
    exit 77
fi

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-single-node-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PASS_COUNT=0
FAIL_COUNT=0
CASE_N=0
OUT_FILE="$TMPROOT/last.out"
OUT=""
RC=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL: %s\n' "$*" >&2
}

run_preflight() {
    set +e
    "$PREFLIGHT" "$@" > "$OUT_FILE" 2>&1
    RC=$?
    set -e
    OUT=$(cat "$OUT_FILE")
}

expect_rc() {
    local want=$1 label=$2
    if [ "$RC" -eq "$want" ]; then
        pass
    else
        fail "$label: exit $RC (want $want)"
        printf '%s\n' "$OUT" | sed 's/^/    | /' >&2
    fi
}

expect_contains() {
    local needle=$1 label=$2
    case "$OUT" in
        *"$needle"*) pass ;;
        *)
            fail "$label: output missing '$needle'"
            printf '%s\n' "$OUT" | sed 's/^/    | /' >&2
            ;;
    esac
}

expect_not_contains() {
    local needle=$1 label=$2
    case "$OUT" in
        *"$needle"*) fail "$label: output leaked '$needle'" ;;
        *) pass ;;
    esac
}

expect_json() {
    local label=$1
    if python3 - "$OUT_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as f:
    data = json.load(f)
for key in ('tool', 'generated_at_utc', 'summary', 'metadata', 'checks'):
    if key not in data:
        raise SystemExit(f'missing top-level key {key}')
summary = data['summary']
if set(summary) != {'pass', 'warn', 'fail', 'result'}:
    raise SystemExit(f'bad summary keys: {sorted(summary)}')
if summary['result'] not in ('PASS', 'WARN', 'FAIL'):
    raise SystemExit(f'bad result {summary["result"]}')
if summary['pass'] + summary['warn'] + summary['fail'] != len(data['checks']):
    raise SystemExit('summary counts do not match checks length')
for entry in data['checks']:
    if set(entry) != {'id', 'status', 'detail'}:
        raise SystemExit(f'bad check keys: {sorted(entry)}')
    if entry['status'] not in ('PASS', 'WARN', 'FAIL'):
        raise SystemExit(f'bad status {entry["status"]}')
PY
    then
        pass
    else
        fail "$label: invalid JSON"
        printf '%s\n' "$OUT" | sed 's/^/    | /' >&2
    fi
}

json_field() {
    python3 - "$OUT_FILE" "$1" <<'PY'
import json
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as f:
    data = json.load(f)
value = data
for part in sys.argv[2].split('.'):
    value = value[part]
print(value)
PY
}

new_case() {
    CASE_N=$((CASE_N + 1))
    CASE_DIR="$TMPROOT/case$CASE_N"
    mkdir -p "$CASE_DIR"
}

# Shared stub binaries are created and warmed once; fixtures symlink to them.
# Creating a fresh executable script per test is very slow on macOS due to
# first-execution code-signing checks (~100ms each), making 100 fixtures take
# minutes. Symlinked targets that were already executed once start instantly.
STUB_ROOT="$TMPROOT/stubs"
STUB_PGRUST="$STUB_ROOT/pgrust"
STUB_PG="$STUB_ROOT/pg"
make_shared_stubs() {
    local tool
    mkdir -p "$STUB_PGRUST" "$STUB_PG"
    printf '#!/bin/sh\necho "%s"\n' 'pgrust 0.4-beta (PostgreSQL 18.6 compatible)' > "$STUB_PGRUST/postgres"
    printf '#!/bin/sh\necho "%s"\n' 'initdb (pgrust) 18.6' > "$STUB_PGRUST/initdb"
    printf '#!/bin/sh\necho "%s"\n' 'psql (PostgreSQL) 18.6 (pgrust)' > "$STUB_PGRUST/psql"
    for tool in pg_controldata pg_checksums pg_waldump; do
        printf '#!/bin/sh\necho "%s (PostgreSQL) 18.6 (pgrust)"\n' "$tool" > "$STUB_PGRUST/$tool"
    done
    for tool in pg_dump pg_restore pg_basebackup pg_verifybackup pg_waldump initdb postgres pg_dumpall; do
        printf '#!/bin/sh\necho "%s (PostgreSQL) 18.6"\n' "$tool" > "$STUB_PG/$tool"
    done
    # Official PG18 psql stub: --version for tool probing, otherwise a
    # configurable online-baseline fixture row (or a connection failure).
    cat > "$STUB_PG/psql" <<'STUB'
#!/bin/sh
for arg in "$@"; do
    if [ "$arg" = "--version" ] || [ "$arg" = "-V" ]; then
        echo "psql (PostgreSQL) 18.6"
        exit 0
    fi
done
if [ -n "${PGRUST_TEST_PSQL_ARGS_LOG:-}" ]; then
    printf '%s\n' "$@" > "$PGRUST_TEST_PSQL_ARGS_LOG"
fi
if [ "${PGRUST_TEST_PSQL_FAIL:-0}" = "1" ]; then
    echo "psql: error: connection to server on socket failed: No such file or directory" >&2
    exit 2
fi
if [ -n "${PGRUST_TEST_PSQL_OUT:-}" ]; then
    printf '%s\n' "$PGRUST_TEST_PSQL_OUT"
    exit 0
fi
printf '%s\n' "${PGRUST_TEST_PSQL_DEFAULT:-18.6|180006|UTF8|on|f|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on aarch64-unknown-linux-gnu, 64-bit|0}"
STUB
    chmod +x "$STUB_PGRUST/"* "$STUB_PG/"*
    for tool in postgres initdb psql pg_controldata pg_checksums pg_waldump; do
        "$STUB_PGRUST/$tool" --version >/dev/null
    done
    for tool in pg_dump pg_restore psql pg_basebackup pg_verifybackup pg_waldump initdb postgres pg_dumpall; do
        "$STUB_PG/$tool" --version >/dev/null
    done
}

make_pgrust_tree() {
    local root=$1 tool
    mkdir -p "$root/bin/share/timezone" "$root/bin/share/extension"
    for tool in postgres initdb psql pg_controldata pg_checksums pg_waldump; do
        ln -s "$STUB_PGRUST/$tool" "$root/bin/$tool"
    done
    printf 'bki\n' > "$root/bin/share/postgres.bki"
    printf 'tz\n' > "$root/bin/share/timezone/UTC"
    printf '# plpgsql\n' > "$root/bin/share/extension/plpgsql.control"
}

make_pg_bin() {
    local root=$1 tool
    mkdir -p "$root"
    for tool in pg_dump pg_restore psql pg_basebackup pg_verifybackup pg_waldump initdb postgres pg_dumpall; do
        ln -s "$STUB_PG/$tool" "$root/$tool"
    done
}

make_shared_stubs

make_deploy_fixture() {
    local root=$1 src="$ROOT_DIR/deploy"
    mkdir -p "$root/systemd" "$root/backup"
    cp "$src/systemd/"* "$root/systemd/"
    cp "$src/backup/"* "$root/backup/"
}

make_secret() {
    local path=$1 content=$2
    printf '%s\n' "$content" > "$path"
    chmod 600 "$path"
}

make_backup_env_fixture() {
    local root=$1 pgbindir=$2
    mkdir -p "$root/secrets"
    make_secret "$root/secrets/pgpass" "secret-file-canary-456"
    make_secret "$root/secrets/backup-passphrase" "backup-pass-canary"
    make_secret "$root/secrets/pitr-passphrase" "pitr-pass-canary"
    printf '%s\n' \
        '# synthetic installed backup env' \
        "PG_BIN=$pgbindir" \
        'PGHOST=db.example.invalid' \
        "PGPASSFILE=$root/secrets/pgpass" \
        'BACKUP_DIR=/var/backups/pgrust/logical' \
        "BACKUP_ENCRYPT_PASSPHRASE_FILE=$root/secrets/backup-passphrase" \
        "PITR_ENCRYPTED_PASSPHRASE_FILE=$root/secrets/pitr-passphrase" \
        > "$root/backup.env"
    chmod 640 "$root/backup.env"
}

make_data_dir_fixture() {
    local root=$1
    mkdir -p "$root/base" "$root/pg_wal" "$root/global"
    printf '18\n' > "$root/PG_VERSION"
    printf '%s\n' \
        'marker_version=1' \
        'pgrust_format_version=1' \
        'pg_compat_version=18.6' \
        'pg_control_version=1800' \
        'catalog_version_no=202506291' \
        'xlog_page_magic=0xd118' \
        'pgrc_format_version=1' \
        > "$root/PGRUST_FORMAT"
    printf 'control\x00binary' > "$root/global/pg_control"
    printf 'table-data-canary-789\n' > "$root/base/12345"
    printf '%s\n' \
        "# pgrust.ha_lease_file = '/should/be/ignored'" \
        '# pgrust.instance_aux = on' \
        > "$root/postgresql.conf"
    chmod 700 "$root"
}

# Builds a complete passing fixture and defines a helper run that passes the
# fixture paths to the preflight script.
build_pass_fixture() {
    local root=$1
    make_pgrust_tree "$root/pgrust"
    make_pg_bin "$root/pgbin"
    make_deploy_fixture "$root/deploy"
    make_backup_env_fixture "$root" "$root/pgbin"
    make_data_dir_fixture "$root/data"
}

run_pass_fixture() {
    local root=$1
    shift
    run_preflight \
        --pgrust-dir "$root/pgrust" \
        --pg-bin "$root/pgbin" \
        --deploy-dir "$root/deploy" \
        --backup-env "$root/backup.env" \
        --data-dir "$root/data" \
        --expected-owner "$CURRENT_OWNER" \
        "$@"
}

# --- 1. --help works without any host paths ---------------------------------

run_preflight --help
expect_rc 0 "help exit"
expect_contains "Usage: single_node_preflight.sh" "help usage"
expect_contains "--backup-env FILE" "help backup env"
expect_contains "Read-only and support boundary" "help boundary"

# --- 2. Complete passing fixture (strict, JSON, read-only) ------------------

new_case
BASE1="$CASE_DIR"
build_pass_fixture "$BASE1"
BEFORE_SNAPSHOT=$(find "$BASE1/data" -exec stat -f '%N %m %z %Lp' {} \; 2>/dev/null || find "$BASE1/data" -printf '%p %T@ %s %m\n' | sort)
run_pass_fixture "$BASE1"
expect_rc 0 "passing fixture exit"
expect_contains "PASS: " "passing fixture summary"
expect_contains "FAIL: 0" "passing fixture zero fail"
expect_contains "RESULT: PASS" "passing fixture result"
expect_contains "[PASS] artifact.pgrust.postgres: pgrust 0.4-beta (PostgreSQL 18.6 compatible)" "postgres version exact"
expect_contains "[PASS] artifact.share:" "share check"
expect_contains "[PASS] tools.pg.pg_dump:" "pg_dump check"
expect_contains "[PASS] deploy.pgrust_unit.baseline:" "pgrust unit baseline"
expect_contains "[PASS] deploy.backup_units:" "backup unit baseline"
expect_contains "[PASS] backup_env.file:" "backup env metadata"
expect_contains "[PASS] backup_env.unsupported:" "backup env supported"
expect_contains "[PASS] backup_env.secret.pgpass:" "pgpass metadata"
expect_contains "[PASS] backup_env.secret.backup_passphrase:" "backup passphrase metadata"
expect_contains "[PASS] backup_env.secret.pitr_passphrase:" "pitr passphrase metadata"
expect_contains "[PASS] data_dir.metadata:" "data dir metadata"
expect_contains "[PASS] data_dir.pg_version: PG_VERSION=18" "data dir PG_VERSION"
expect_contains "[PASS] data_dir.pgrust_format:" "data dir PGRUST_FORMAT"
expect_contains "[PASS] data_dir.control:" "data dir control"
expect_contains "[PASS] data_dir.layout:" "data dir layout"
expect_contains "[PASS] data_dir.signal:" "data dir signal"
expect_contains "[PASS] data_dir.unsupported:" "data dir unsupported config"
expect_contains "[PASS] data_dir.running:" "data dir running"
expect_not_contains "secret-file-canary-456" "secret file content not printed"
expect_not_contains "table-data-canary-789" "table data content not read/printed"
AFTER_SNAPSHOT=$(find "$BASE1/data" -exec stat -f '%N %m %z %Lp' {} \; 2>/dev/null || find "$BASE1/data" -printf '%p %T@ %s %m\n' | sort)
if [ "$BEFORE_SNAPSHOT" = "$AFTER_SNAPSHOT" ]; then pass; else fail "data dir changed during read-only preflight"; fi
if [ "$(cat "$BASE1/data/base/12345")" = "table-data-canary-789" ]; then pass; else fail "table data file changed"; fi

run_pass_fixture "$BASE1" --strict
expect_rc 0 "passing fixture strict exit"
expect_contains "RESULT: PASS" "passing fixture strict result"

run_pass_fixture "$BASE1" --json --strict
expect_rc 0 "passing fixture json exit"
expect_json "passing fixture json"
if [ "$(json_field summary.result)" = "PASS" ]; then pass; else fail "json result PASS"; fi
if [ "$(json_field metadata.postgres_version)" = "pgrust 0.4-beta (PostgreSQL 18.6 compatible)" ]; then pass; else fail "json metadata postgres_version"; fi
if [ "$(json_field metadata.data_dir)" = "$BASE1/data" ]; then pass; else fail "json metadata data_dir"; fi

# --- 3. Optional inputs missing -> WARN, strict fails -----------------------

new_case
BASE2="$CASE_DIR"
make_pgrust_tree "$BASE2/pgrust"
make_pg_bin "$BASE2/pgbin"
make_deploy_fixture "$BASE2/deploy"
run_preflight --pgrust-dir "$BASE2/pgrust" --pg-bin "$BASE2/pgbin" \
    --deploy-dir "$BASE2/deploy" --expected-owner "$CURRENT_OWNER"
expect_rc 0 "optional inputs omitted exit"
expect_contains "[WARN] backup_env: not provided" "backup env omitted warn"
expect_contains "[WARN] data_dir: not provided" "data dir omitted warn"
expect_contains "RESULT: WARN" "optional inputs result warn"

run_preflight --pgrust-dir "$BASE2/pgrust" --pg-bin "$BASE2/pgbin" \
    --deploy-dir "$BASE2/deploy" --expected-owner "$CURRENT_OWNER" --strict
expect_rc 1 "strict warns exit"

# --- 4. Artifact checks -----------------------------------------------------

new_case
A1="$CASE_DIR"
build_pass_fixture "$A1"
rm "$A1/pgrust/bin/psql"
run_pass_fixture "$A1"
expect_rc 1 "missing pgrust psql exit"
expect_contains "[FAIL] artifact.pgrust.psql: missing pgrust binary" "missing pgrust psql"

new_case
A2="$CASE_DIR"
build_pass_fixture "$A2"
rm "$A2/pgrust/bin/pg_waldump"
printf '#!/bin/sh\necho no\n' > "$A2/pgrust/bin/pg_waldump"
run_pass_fixture "$A2"
expect_rc 1 "non-executable pgrust tool exit"
expect_contains "[FAIL] artifact.pgrust.pg_waldump: pgrust binary is not executable" "non-executable pgrust tool"

new_case
A3="$CASE_DIR"
build_pass_fixture "$A3"
rm "$A3/pgrust/bin/postgres"
cat > "$A3/pgrust/bin/postgres" <<'EOF'
#!/usr/bin/env bash
echo "pgrust 0.4-alpha (PostgreSQL 18.6 compatible)"
EOF
chmod +x "$A3/pgrust/bin/postgres"
run_pass_fixture "$A3"
expect_rc 1 "wrong postgres version exit"
expect_contains "unexpected postgres --version" "wrong postgres version"

new_case
A4="$CASE_DIR"
build_pass_fixture "$A4"
rm "$A4/pgrust/bin/initdb"
cat > "$A4/pgrust/bin/initdb" <<'EOF'
#!/usr/bin/env bash
echo "initdb (PostgreSQL) 18.6"
EOF
chmod +x "$A4/pgrust/bin/initdb"
run_pass_fixture "$A4"
expect_rc 1 "non-pgrust initdb output exit"
expect_contains "does not identify a pgrust tool" "non-pgrust tool output"

new_case
A5="$CASE_DIR"
build_pass_fixture "$A5"
rm "$A5/pgrust/bin/pg_checksums"
cat > "$A5/pgrust/bin/pg_checksums" <<'EOF'
#!/usr/bin/env bash
echo "pg_checksums (PostgreSQL) 17.6 (pgrust)"
EOF
chmod +x "$A5/pgrust/bin/pg_checksums"
run_pass_fixture "$A5"
expect_rc 1 "wrong pgrust tool major exit"
expect_contains "does not target PostgreSQL major 18" "wrong pgrust tool major"

new_case
A6="$CASE_DIR"
build_pass_fixture "$A6"
rm -rf "$A6/pgrust/bin/share/extension"
run_pass_fixture "$A6"
expect_rc 1 "missing share extension exit"
expect_contains "[FAIL] artifact.share:" "missing share extension"
expect_contains "extension/" "missing share extension detail"

new_case
A7="$CASE_DIR"
build_pass_fixture "$A7"
rm "$A7/pgrust/bin/share/postgres.bki"
run_pass_fixture "$A7"
expect_rc 1 "missing postgres.bki exit"
expect_contains "postgres.bki" "missing postgres.bki detail"

new_case
A8="$CASE_DIR"
build_pass_fixture "$A8"
rm -rf "$A8/pgrust/bin/share"
run_pass_fixture "$A8"
expect_rc 1 "missing share dir exit"
expect_contains "[FAIL] artifact.share:" "missing share dir"

new_case
A9="$CASE_DIR"
build_pass_fixture "$A9"
run_pass_fixture "$A9" --expected-version 9.9
expect_rc 1 "expected-version mismatch exit"
expect_contains "unexpected postgres --version" "expected-version mismatch"

new_case
A10="$CASE_DIR"
build_pass_fixture "$A10"
run_pass_fixture "$A10" --expected-pg-major 17
expect_rc 1 "expected-pg-major mismatch exit"
expect_contains "does not target PostgreSQL major 17" "expected-pg-major mismatch"

# --pgrust-bin / --share-dir overrides
new_case
A11="$CASE_DIR"
make_pgrust_tree "$A11"
make_pg_bin "$A11/pgbin"
make_deploy_fixture "$A11/deploy"
make_backup_env_fixture "$A11" "$A11/pgbin"
make_data_dir_fixture "$A11/data"
mv "$A11/bin/share" "$A11/share"
run_preflight --pgrust-bin "$A11/bin" --share-dir "$A11/share" \
    --pg-bin "$A11/pgbin" --deploy-dir "$A11/deploy" \
    --backup-env "$A11/backup.env" --data-dir "$A11/data" \
    --expected-owner "$CURRENT_OWNER"
expect_rc 0 "pgrust-bin/share-dir override exit"
expect_contains "[PASS] artifact.share: share directory $A11/share" "share override path"

# --- 5. Official PostgreSQL 18 tools ----------------------------------------

new_case
P1="$CASE_DIR"
build_pass_fixture "$P1"
rm "$P1/pgbin/pg_dump"
run_pass_fixture "$P1"
expect_rc 1 "missing required pg_dump exit"
expect_contains "[FAIL] tools.pg.pg_dump:" "missing required pg tool"

new_case
P2="$CASE_DIR"
build_pass_fixture "$P2"
rm "$P2/pgbin/pg_dumpall"
run_pass_fixture "$P2"
expect_rc 0 "missing optional pg_dumpall exit"
expect_contains "[WARN] tools.pg.pg_dumpall: optional official PostgreSQL 18 tool missing" "missing optional pg tool"
run_pass_fixture "$P2" --strict
expect_rc 1 "missing optional pg_dumpall strict exit"

new_case
P3="$CASE_DIR"
build_pass_fixture "$P3"
rm "$P3/pgbin/psql"
cat > "$P3/pgbin/psql" <<'EOF'
#!/usr/bin/env bash
echo "psql (PostgreSQL) 18.6 (pgrust)"
EOF
chmod +x "$P3/pgbin/psql"
run_pass_fixture "$P3"
expect_rc 1 "pg-bin pgrust output exit"
expect_contains "[FAIL] tools.pg.psql: official PostgreSQL 18 tool required, got pgrust-looking output" "pg-bin pgrust output"

new_case
P4="$CASE_DIR"
build_pass_fixture "$P4"
rm "$P4/pgbin/pg_basebackup"
cat > "$P4/pgbin/pg_basebackup" <<'EOF'
#!/usr/bin/env bash
echo "pg_basebackup (PostgreSQL) 17.9"
EOF
chmod +x "$P4/pgbin/pg_basebackup"
run_pass_fixture "$P4"
expect_rc 1 "pg-bin wrong major exit"
expect_contains "[FAIL] tools.pg.pg_basebackup: official PostgreSQL 18 tool required" "pg-bin wrong major"

new_case
P5="$CASE_DIR"
build_pass_fixture "$P5"
rm "$P5/pgbin/pg_verifybackup"
cat > "$P5/pgbin/pg_verifybackup" <<'EOF'
#!/usr/bin/env bash
echo "boom" >&2
exit 3
EOF
chmod +x "$P5/pgbin/pg_verifybackup"
run_pass_fixture "$P5"
expect_rc 1 "pg-bin version failure exit"
expect_contains "[FAIL] tools.pg.pg_verifybackup:" "pg-bin version failure"

# --- 6. Deploy templates / unsupported directives ---------------------------

new_case
D1="$CASE_DIR"
build_pass_fixture "$D1"
printf '\nWatchdogSec=30s\n' >> "$D1/deploy/systemd/pgrust.service"
run_pass_fixture "$D1"
expect_rc 1 "WatchdogSec in pgrust unit exit"
expect_contains "[FAIL] deploy.pgrust_unit.unsupported:" "WatchdogSec unsupported"
expect_contains "WatchdogSec" "WatchdogSec detail"

new_case
D2="$CASE_DIR"
build_pass_fixture "$D2"
sed 's/^MemoryDenyWriteExecute=false$/MemoryDenyWriteExecute=true/' \
    "$D2/deploy/systemd/pgrust.service" > "$D2/deploy/systemd/pgrust.service.tmp"
mv "$D2/deploy/systemd/pgrust.service.tmp" "$D2/deploy/systemd/pgrust.service"
run_pass_fixture "$D2"
expect_rc 1 "MemoryDenyWriteExecute true exit"
expect_contains "[FAIL] deploy.pgrust_unit.baseline:" "MemoryDenyWriteExecute baseline fail"
expect_contains "[FAIL] deploy.pgrust_unit.unsupported:" "MemoryDenyWriteExecute unsupported fail"

new_case
D3="$CASE_DIR"
build_pass_fixture "$D3"
grep -v '^ProtectSystem=strict$' "$D3/deploy/systemd/pgrust.service" > "$D3/deploy/systemd/pgrust.service.tmp"
mv "$D3/deploy/systemd/pgrust.service.tmp" "$D3/deploy/systemd/pgrust.service"
run_pass_fixture "$D3"
expect_rc 1 "missing ProtectSystem strict exit"
expect_contains "ProtectSystem=strict" "ProtectSystem detail"

new_case
D4="$CASE_DIR"
build_pass_fixture "$D4"
sed 's/-c io_method=sync //' "$D4/deploy/systemd/pgrust.service" > "$D4/deploy/systemd/pgrust.service.tmp"
mv "$D4/deploy/systemd/pgrust.service.tmp" "$D4/deploy/systemd/pgrust.service"
run_pass_fixture "$D4"
expect_rc 1 "missing io_method sync exit"
expect_contains "ExecStart contains 'io_method=sync'" "io_method sync detail"

new_case
D5="$CASE_DIR"
build_pass_fixture "$D5"
rm "$D5/deploy/backup/pgrust-pitr-verify.service"
run_pass_fixture "$D5"
expect_rc 1 "missing backup service exit"
expect_contains "[FAIL] deploy.backup_units:" "missing backup service"
expect_contains "pgrust-pitr-verify.service(missing)" "missing backup service detail"

new_case
D6="$CASE_DIR"
build_pass_fixture "$D6"
grep -v '^Persistent=true$' "$D6/deploy/backup/pgrust-backup.timer" > "$D6/deploy/backup/pgrust-backup.timer.tmp"
mv "$D6/deploy/backup/pgrust-backup.timer.tmp" "$D6/deploy/backup/pgrust-backup.timer"
run_pass_fixture "$D6"
expect_rc 1 "missing Persistent timer exit"
expect_contains "Persistent=true" "Persistent detail"

new_case
D7="$CASE_DIR"
build_pass_fixture "$D7"
printf '\nEnvironment=PGPASSWORD=inline-canary-value\n' >> "$D7/deploy/backup/pgrust-backup.service"
run_pass_fixture "$D7"
expect_rc 1 "inline secret in backup unit exit"
expect_contains "[FAIL] deploy.backup_units.unsupported:" "inline secret unsupported"
expect_contains "inline secret assignment" "inline secret detail"
expect_not_contains "inline-canary-value" "inline secret value not echoed"

new_case
D8="$CASE_DIR"
build_pass_fixture "$D8"
sed 's#^ExecStart=/opt/pgrust/scripts/ops/#ExecStart=/opt/pgrust/scripts/ops/ --mode pgrust #' \
    "$D8/deploy/backup/pgrust-pitr-verify.service" > "$D8/deploy/backup/pgrust-pitr-verify.service.tmp"
mv "$D8/deploy/backup/pgrust-pitr-verify.service.tmp" "$D8/deploy/backup/pgrust-pitr-verify.service"
run_pass_fixture "$D8"
expect_rc 1 "experimental pgrust pitr flag in unit exit"
expect_contains "--mode pgrust" "experimental flag detail"

new_case
D9="$CASE_DIR"
build_pass_fixture "$D9"
grep -v '^RUST_MIN_STACK=33554432$' "$D9/deploy/systemd/pgrust.env.example" > "$D9/deploy/systemd/pgrust.env.example.tmp"
mv "$D9/deploy/systemd/pgrust.env.example.tmp" "$D9/deploy/systemd/pgrust.env.example"
run_pass_fixture "$D9"
expect_rc 1 "pgrust env example missing baseline exit"
expect_contains "[FAIL] deploy.pgrust_env_example:" "pgrust env example baseline"

new_case
D10="$CASE_DIR"
build_pass_fixture "$D10"
grep -v '^PG_BIN=/usr/lib/postgresql/18/bin$' "$D10/deploy/backup/pgrust-backup.env.example" > "$D10/deploy/backup/pgrust-backup.env.example.tmp"
mv "$D10/deploy/backup/pgrust-backup.env.example.tmp" "$D10/deploy/backup/pgrust-backup.env.example"
run_pass_fixture "$D10"
expect_rc 1 "backup env example missing baseline exit"
expect_contains "[FAIL] deploy.backup_env_example:" "backup env example baseline"

new_case
D11="$CASE_DIR"
build_pass_fixture "$D11"
rm -rf "$D11/deploy"
run_pass_fixture "$D11"
expect_rc 1 "missing deploy dir exit"
expect_contains "[FAIL] deploy.pgrust_unit.baseline:" "missing deploy dir unit fail"
expect_contains "[FAIL] deploy.backup_units:" "missing deploy dir backup fail"

# --- 7. Backup env / secret metadata ---------------------------------------

new_case
E1="$CASE_DIR"
build_pass_fixture "$E1"
chmod 644 "$E1/backup.env"
run_pass_fixture "$E1"
expect_rc 1 "backup env world-readable exit"
expect_contains "[FAIL] backup_env.file:" "backup env mode fail"
expect_contains "mode=" "backup env mode detail"

new_case
E2="$CASE_DIR"
build_pass_fixture "$E2"
chmod 640 "$E2/backup.env"
run_pass_fixture "$E2"
expect_rc 0 "backup env 0640 accepted"

new_case
E3="$CASE_DIR"
build_pass_fixture "$E3"
ln -s "$E3/backup.env" "$E3/backup.env.link"
run_pass_fixture "$E3" --backup-env "$E3/backup.env.link"
expect_rc 1 "backup env symlink exit"
expect_contains "[FAIL] backup_env.file: backup env must not be a symlink" "backup env symlink"

new_case
E4="$CASE_DIR"
build_pass_fixture "$E4"
printf 'NOT_AN_ASSIGNMENT\n' >> "$E4/backup.env"
run_pass_fixture "$E4"
expect_rc 1 "backup env malformed line exit"
expect_contains "malformed env line without '='" "backup env malformed line"

new_case
E5="$CASE_DIR"
build_pass_fixture "$E5"
printf 'export FOO=bar\n' >> "$E5/backup.env"
run_pass_fixture "$E5"
expect_rc 1 "backup env export line exit"
expect_contains "malformed env key" "backup env export rejected"

new_case
E6="$CASE_DIR"
build_pass_fixture "$E6"
printf 'PGPASSWORD=secret-value-canary-123\n' >> "$E6/backup.env"
run_pass_fixture "$E6" --json
expect_rc 1 "backup env secret value key exit"
expect_json "backup env secret key json"
expect_contains "PGPASSWORD" "secret value key named"
expect_not_contains "secret-value-canary-123" "PGPASSWORD value not leaked"

new_case
E7="$CASE_DIR"
build_pass_fixture "$E7"
printf 'BACKUP_ENCRYPT_PASSPHRASE=backup-secret-canary\n' >> "$E7/backup.env"
run_pass_fixture "$E7"
expect_rc 1 "backup passphrase value exit"
expect_contains "[FAIL] backup_env.unsupported:" "backup passphrase value unsupported"
expect_not_contains "backup-secret-canary" "backup passphrase value not leaked"

new_case
E8="$CASE_DIR"
build_pass_fixture "$E8"
printf 'PITR_ENCRYPTED_MAC_KEY=mac-key-canary\n' >> "$E8/backup.env"
run_pass_fixture "$E8"
expect_rc 1 "pitr mac key value exit"
expect_contains "PITR_ENCRYPTED_MAC_KEY" "pitr mac key named"
expect_not_contains "mac-key-canary" "pitr mac key value not leaked"

new_case
E9="$CASE_DIR"
build_pass_fixture "$E9"
chmod 644 "$E9/secrets/pgpass"
run_pass_fixture "$E9"
expect_rc 1 "pgpass loose mode exit"
expect_contains "[FAIL] backup_env.secret.pgpass:" "pgpass loose mode"
expect_contains "must be 0400 or 0600" "pgpass mode detail"

new_case
E10="$CASE_DIR"
build_pass_fixture "$E10"
ln -s "$E10/secrets/pgpass" "$E10/secrets/pgpass.link"
sed "s#$E10/secrets/pgpass#$E10/secrets/pgpass.link#" "$E10/backup.env" > "$E10/backup.env.tmp"
mv "$E10/backup.env.tmp" "$E10/backup.env"
chmod 640 "$E10/backup.env"
run_pass_fixture "$E10"
expect_rc 1 "pgpass symlink exit"
expect_contains "[FAIL] backup_env.secret.pgpass: PGPASSFILE must not be a symlink" "pgpass symlink"
expect_not_contains "secret-file-canary-456" "pgpass symlink content not leaked"

new_case
E11="$CASE_DIR"
build_pass_fixture "$E11"
rm "$E11/secrets/backup-passphrase"
run_pass_fixture "$E11"
expect_rc 1 "missing backup passphrase file exit"
expect_contains "[FAIL] backup_env.secret.backup_passphrase: BACKUP_ENCRYPT_PASSPHRASE_FILE missing" "missing passphrase file"

new_case
E12="$CASE_DIR"
build_pass_fixture "$E12"
run_pass_fixture "$E12" --expected-owner definitely-not-a-real-user-pgrust
expect_rc 1 "backup env owner mismatch exit"
expect_contains "does not match expected owner" "owner mismatch detail"

new_case
E13="$CASE_DIR"
build_pass_fixture "$E13"
grep -v '^PGPASSFILE=' "$E13/backup.env" > "$E13/backup.env.tmp"
mv "$E13/backup.env.tmp" "$E13/backup.env"
chmod 640 "$E13/backup.env"
run_pass_fixture "$E13"
expect_rc 0 "missing PGPASSFILE assignment exit"
expect_contains "[WARN] backup_env.secret.pgpass: PGPASSFILE not set" "missing PGPASSFILE warn"
run_pass_fixture "$E13" --strict
expect_rc 1 "missing PGPASSFILE strict exit"

new_case
E14="$CASE_DIR"
build_pass_fixture "$E14"
grep -v '^PITR_ENCRYPTED_PASSPHRASE_FILE=' "$E14/backup.env" > "$E14/backup.env.tmp"
mv "$E14/backup.env.tmp" "$E14/backup.env"
chmod 640 "$E14/backup.env"
run_pass_fixture "$E14"
expect_rc 0 "missing pitr passphrase assignment exit"
expect_contains "[WARN] backup_env.secret.pitr_passphrase: PITR_ENCRYPTED_PASSPHRASE_FILE not set" "missing pitr passphrase warn"

new_case
E15="$CASE_DIR"
build_pass_fixture "$E15"
grep -v '^BACKUP_ENCRYPT_PASSPHRASE_FILE=' "$E15/backup.env" > "$E15/backup.env.tmp"
mv "$E15/backup.env.tmp" "$E15/backup.env"
chmod 640 "$E15/backup.env"
run_pass_fixture "$E15"
expect_rc 0 "missing backup passphrase assignment exit"
expect_contains "[WARN] backup_env.secret.backup_passphrase: BACKUP_ENCRYPT_PASSPHRASE_FILE not set" "missing backup passphrase warn"

# BACKUP_ENCRYPT edge cases
new_case
E16="$CASE_DIR"
build_pass_fixture "$E16"
grep -v '^BACKUP_ENCRYPT_PASSPHRASE_FILE=' "$E16/backup.env" > "$E16/backup.env.tmp"
printf 'BACKUP_ENCRYPT=openssl-aes-256-cbc\n' >> "$E16/backup.env.tmp"
mv "$E16/backup.env.tmp" "$E16/backup.env"
chmod 640 "$E16/backup.env"
run_pass_fixture "$E16"
expect_rc 1 "openssl encrypt without passphrase exit"
expect_contains "[FAIL] backup_env.secret.backup_passphrase: BACKUP_ENCRYPT=openssl-aes-256-cbc requires" "openssl encrypt requires passphrase"

new_case
E17="$CASE_DIR"
build_pass_fixture "$E17"
grep -v '^BACKUP_ENCRYPT_PASSPHRASE_FILE=' "$E17/backup.env" > "$E17/backup.env.tmp"
printf 'BACKUP_ENCRYPT=none\n' >> "$E17/backup.env.tmp"
mv "$E17/backup.env.tmp" "$E17/backup.env"
chmod 640 "$E17/backup.env"
run_pass_fixture "$E17"
expect_rc 0 "BACKUP_ENCRYPT none without passphrase exit"
expect_contains "[PASS] backup_env.secret.backup_passphrase: BACKUP_ENCRYPT_PASSPHRASE_FILE not configured (BACKUP_ENCRYPT=none)" "encrypt none passphrase pass"

new_case
E18="$CASE_DIR"
build_pass_fixture "$E18"
grep -v '^BACKUP_ENCRYPT_PASSPHRASE_FILE=' "$E18/backup.env" > "$E18/backup.env.tmp"
printf 'BACKUP_ENCRYPT=auto\n' >> "$E18/backup.env.tmp"
mv "$E18/backup.env.tmp" "$E18/backup.env"
chmod 640 "$E18/backup.env"
run_pass_fixture "$E18"
expect_rc 1 "BACKUP_ENCRYPT auto without key/kms exit"
expect_contains "BACKUP_ENCRYPT=auto requires BACKUP_ENCRYPT_PASSPHRASE_FILE or BACKUP_KMS_WRAP_COMMAND" "auto requires passphrase/kms"

new_case
E19="$CASE_DIR"
build_pass_fixture "$E19"
grep -v '^BACKUP_ENCRYPT_PASSPHRASE_FILE=' "$E19/backup.env" > "$E19/backup.env.tmp"
printf 'BACKUP_ENCRYPT=auto\nBACKUP_KMS_WRAP_COMMAND=/usr/local/bin/wrap\n' >> "$E19/backup.env.tmp"
mv "$E19/backup.env.tmp" "$E19/backup.env"
chmod 640 "$E19/backup.env"
run_pass_fixture "$E19"
expect_rc 0 "BACKUP_ENCRYPT auto with KMS exit"
expect_contains "[PASS] backup_env.secret.backup_passphrase: BACKUP_ENCRYPT_PASSPHRASE_FILE not configured (auto with KMS wrap command)" "auto kms pass"

new_case
E20="$CASE_DIR"
build_pass_fixture "$E20"
printf 'BACKUP_ENCRYPT=bogus\n' >> "$E20/backup.env"
run_pass_fixture "$E20"
expect_rc 1 "invalid BACKUP_ENCRYPT exit"
expect_contains "invalid BACKUP_ENCRYPT mode 'bogus'" "invalid BACKUP_ENCRYPT"

new_case
E21="$CASE_DIR"
build_pass_fixture "$E21"
printf 'BACKUP_ENCRYPT=none\nBACKUP_CADENCE_REQUIRE_ENCRYPTION=1\n' >> "$E21/backup.env"
run_pass_fixture "$E21"
expect_rc 1 "none vs cadence require encryption exit"
expect_contains "BACKUP_ENCRYPT=none contradicts BACKUP_CADENCE_REQUIRE_ENCRYPTION=1" "none cadence conflict"

new_case
E22="$CASE_DIR"
build_pass_fixture "$E22"
printf 'BACKUP_OFFSITE_IMMUTABLE=1\nBACKUP_OFFSITE_KEEP=3\nBACKUP_OFFSITE_DIR=/backups/offsite\n' >> "$E22/backup.env"
run_pass_fixture "$E22"
expect_rc 1 "immutable with keep exit"
expect_contains "BACKUP_OFFSITE_IMMUTABLE=1 is incompatible with non-empty BACKUP_OFFSITE_KEEP" "immutable keep conflict"

new_case
E23="$CASE_DIR"
build_pass_fixture "$E23"
printf 'BACKUP_OFFSITE_IMMUTABLE=1\n' >> "$E23/backup.env"
run_pass_fixture "$E23"
expect_rc 1 "immutable without offsite dir exit"
expect_contains "BACKUP_OFFSITE_IMMUTABLE=1 requires BACKUP_OFFSITE_DIR" "immutable dir requirement"

new_case
E24="$CASE_DIR"
build_pass_fixture "$E24"
printf 'BACKUP_OFFSITE_IMMUTABLE=1\nBACKUP_OFFSITE_DIR=/backups/offsite\n' >> "$E24/backup.env"
run_pass_fixture "$E24"
expect_rc 0 "immutable with dir and empty keep exit"

new_case
E25="$CASE_DIR"
build_pass_fixture "$E25"
printf 'PITR_ENCRYPTED_OFFSITE_IMMUTABLE=1\n' >> "$E25/backup.env"
run_pass_fixture "$E25"
expect_rc 1 "pitr immutable without dirs exit"
expect_contains "PITR_ENCRYPTED_OFFSITE_IMMUTABLE=1 requires" "pitr immutable dir requirement"

new_case
E26="$CASE_DIR"
build_pass_fixture "$E26"
printf 'PITR_ENCRYPTED_PGRUST_BIN=/opt/pgrust/bin/postgres\n' >> "$E26/backup.env"
run_pass_fixture "$E26"
expect_rc 1 "experimental pitr pgrust bin exit"
expect_contains "experimental pgrust-source PITR path configured" "experimental pitr pgrust bin"

new_case
E27="$CASE_DIR"
build_pass_fixture "$E27"
printf 'PITR_ENCRYPTED_ARGS="--mode pgrust"\n' >> "$E27/backup.env"
run_pass_fixture "$E27"
expect_rc 1 "experimental pitr args mode exit"
expect_contains "experimental pgrust-source PITR flags in PITR_ENCRYPTED_ARGS" "experimental pitr args"

new_case
E28="$CASE_DIR"
build_pass_fixture "$E28"
printf 'PITR_ENCRYPTED_ARGS="--experimental-pgrust-pitr"\n' >> "$E28/backup.env"
run_pass_fixture "$E28"
expect_rc 1 "experimental pitr flag exit"

new_case
E29="$CASE_DIR"
build_pass_fixture "$E29"
sed "s#^PG_BIN=.*#PG_BIN=$E29/pgrust/bin#" "$E29/backup.env" > "$E29/backup.env.tmp"
mv "$E29/backup.env.tmp" "$E29/backup.env"
chmod 640 "$E29/backup.env"
run_pass_fixture "$E29"
expect_rc 1 "backup env PG_BIN pgrust exit"
expect_contains "[FAIL] backup_env.pg_bin: PG_BIN points at pgrust tools" "backup env PG_BIN pgrust"

new_case
E30="$CASE_DIR"
build_pass_fixture "$E30"
sed "s#^PG_BIN=.*#PG_BIN=/usr/lib/postgresql/18/bin_scalar#" "$E30/backup.env" > "$E30/backup.env.tmp"
mv "$E30/backup.env.tmp" "$E30/backup.env"
chmod 640 "$E30/backup.env"
run_pass_fixture "$E30"
expect_rc 0 "backup env PG_BIN differs exit"
expect_contains "[WARN] backup_env.pg_bin: PG_BIN=/usr/lib/postgresql/18/bin_scalar differs from --pg-bin" "backup env PG_BIN differs"

new_case
E31="$CASE_DIR"
build_pass_fixture "$E31"
printf 'PITR_ENCRYPTED_MAC_KEY_FILE=%s/secrets/mac-key\n' "$E31" >> "$E31/backup.env"
make_secret "$E31/secrets/mac-key" "mac-key-file-canary"
run_pass_fixture "$E31"
expect_rc 0 "optional pitr mac key file exit"
expect_contains "[PASS] backup_env.secret.pitr_mac_key: PITR_ENCRYPTED_MAC_KEY_FILE metadata-ok" "pitr mac key file"
expect_not_contains "mac-key-file-canary" "mac key content not leaked"

new_case
E32="$CASE_DIR"
build_pass_fixture "$E32"
printf 'PITR_ENCRYPTED_MAC_KEY_FILE=%s/secrets/mac-key-bad\n' "$E32" >> "$E32/backup.env"
make_secret "$E32/secrets/mac-key-bad" "mac-key-bad-canary"
chmod 644 "$E32/secrets/mac-key-bad"
run_pass_fixture "$E32"
expect_rc 1 "pitr mac key loose mode exit"
expect_contains "[FAIL] backup_env.secret.pitr_mac_key:" "pitr mac key loose mode"

new_case
E33="$CASE_DIR"
build_pass_fixture "$E33"
cat >> "$E33/backup.env" <<EOF
# command substitution in a value must never execute
PGHOST=\$(touch $E33/pwned)
EOF
run_pass_fixture "$E33"
expect_contains "RESULT: PASS" "command substitution env value accepted literally"
if [ -e "$E33/pwned" ]; then fail "backup env was executed/sourced"; else pass; fi

new_case
E34="$CASE_DIR"
build_pass_fixture "$E34"
run_pass_fixture "$E34" --backup-env "$E34/missing.env"
expect_rc 1 "missing backup env exit"
expect_contains "[FAIL] backup_env.file: backup env file missing" "missing backup env"

# --- 8. PGDATA metadata checks ---------------------------------------------

new_case
G1="$CASE_DIR"
build_pass_fixture "$G1"
chmod 755 "$G1/data"
run_pass_fixture "$G1"
expect_rc 1 "data dir mode 0755 exit"
expect_contains "[FAIL] data_dir.metadata:" "data dir mode fail"
expect_contains "mode=755 must be 0700" "data dir mode detail"

new_case
G2="$CASE_DIR"
build_pass_fixture "$G2"
ln -s "$G2/data" "$G2/data.link"
run_pass_fixture "$G2" --data-dir "$G2/data.link"
expect_rc 1 "data dir symlink exit"
expect_contains "[FAIL] data_dir.path: data directory must be an existing non-symlink directory" "data dir symlink"

new_case
G3="$CASE_DIR"
build_pass_fixture "$G3"
printf '18.5\n' > "$G3/data/PG_VERSION"
run_pass_fixture "$G3"
expect_rc 1 "PG_VERSION mismatch exit"
expect_contains "PG_VERSION='18.5' (expected '18'; PG_VERSION is the major-version marker; PGRUST_FORMAT carries pg_compat_version '18.6')" "PG_VERSION mismatch"

new_case
G4="$CASE_DIR"
build_pass_fixture "$G4"
rm "$G4/data/PG_VERSION"
run_pass_fixture "$G4"
expect_rc 1 "missing PG_VERSION exit"
expect_contains "[FAIL] data_dir.pg_version:" "missing PG_VERSION"

new_case
G5="$CASE_DIR"
build_pass_fixture "$G5"
rm "$G5/data/PGRUST_FORMAT"
run_pass_fixture "$G5"
expect_rc 0 "missing PGRUST_FORMAT nonstrict exit"
expect_contains "[WARN] data_dir.pgrust_format: missing PGRUST_FORMAT marker" "missing PGRUST_FORMAT warn"
run_pass_fixture "$G5" --strict
expect_rc 1 "missing PGRUST_FORMAT strict exit"

new_case
G6="$CASE_DIR"
build_pass_fixture "$G6"
printf 'marker_version=1\npgrust_format_version=2\npg_compat_version=18.6\npg_control_version=1800\ncatalog_version_no=202506291\nxlog_page_magic=0xd118\npgrc_format_version=1\n' > "$G6/data/PGRUST_FORMAT"
run_pass_fixture "$G6"
expect_rc 1 "PGRUST_FORMAT unsupported version exit"
expect_contains "unsupported pgrust_format_version=2" "PGRUST_FORMAT version"

new_case
G7="$CASE_DIR"
build_pass_fixture "$G7"
printf 'marker_version=1\npgrust_format_version=1\npg_compat_version=18.6\npg_control_version=1800\ncatalog_version_no=202506291\nxlog_page_magic=0xD118\npgrc_format_version=1\n' > "$G7/data/PGRUST_FORMAT"
run_pass_fixture "$G7"
expect_rc 0 "PGRUST_FORMAT uppercase xlog magic accepted"

new_case
G8="$CASE_DIR"
build_pass_fixture "$G8"
printf 'marker_version=1\npgrust_format_version=1\npg_compat_version=18.6\npg_control_version=1800\ncatalog_version_no=202506291\nxlog_page_magic=0xd118\npgrc_format_version=1\nextra_field=1\n' > "$G8/data/PGRUST_FORMAT"
run_pass_fixture "$G8"
expect_rc 1 "PGRUST_FORMAT unknown field exit"
expect_contains "unknown field 'extra_field'" "PGRUST_FORMAT unknown field"

new_case
G9="$CASE_DIR"
build_pass_fixture "$G9"
printf 'marker_version=1\nmarker_version=1\npgrust_format_version=1\npg_compat_version=18.6\npg_control_version=1800\ncatalog_version_no=202506291\nxlog_page_magic=0xd118\npgrc_format_version=1\n' > "$G9/data/PGRUST_FORMAT"
run_pass_fixture "$G9"
expect_rc 1 "PGRUST_FORMAT duplicate field exit"
expect_contains "duplicate field 'marker_version'" "PGRUST_FORMAT duplicate"

new_case
G10="$CASE_DIR"
build_pass_fixture "$G10"
printf 'bad_line_no_equals\n' > "$G10/data/PGRUST_FORMAT"
run_pass_fixture "$G10"
expect_rc 1 "PGRUST_FORMAT malformed exit"
expect_contains "malformed marker line" "PGRUST_FORMAT malformed"

new_case
G11="$CASE_DIR"
build_pass_fixture "$G11"
ln -s "$G11/data/PGRUST_FORMAT" "$G11/data/PGRUST_FORMAT.link"
rm "$G11/data/PGRUST_FORMAT"
mv "$G11/data/PGRUST_FORMAT.link" "$G11/data/PGRUST_FORMAT"
run_pass_fixture "$G11"
expect_rc 1 "PGRUST_FORMAT symlink exit"
expect_contains "PGRUST_FORMAT is not a readable regular non-symlink file" "PGRUST_FORMAT symlink"

new_case
G12="$CASE_DIR"
build_pass_fixture "$G12"
rm "$G12/data/global/pg_control"
run_pass_fixture "$G12"
expect_rc 1 "missing pg_control exit"
expect_contains "[FAIL] data_dir.control:" "missing pg_control"

new_case
G13="$CASE_DIR"
build_pass_fixture "$G13"
: > "$G13/data/global/pg_control"
run_pass_fixture "$G13"
expect_rc 1 "empty pg_control exit"
expect_contains "global/pg_control missing or empty" "empty pg_control"

new_case
G14="$CASE_DIR"
build_pass_fixture "$G14"
rm -rf "$G14/data/pg_wal"
run_pass_fixture "$G14"
expect_rc 1 "missing pg_wal layout exit"
expect_contains "[FAIL] data_dir.layout:" "missing pg_wal layout"

new_case
G15="$CASE_DIR"
build_pass_fixture "$G15"
touch "$G15/data/standby.signal"
run_pass_fixture "$G15"
expect_rc 1 "standby.signal exit"
expect_contains "[FAIL] data_dir.signal: standby.signal present" "standby.signal fail"

new_case
G16="$CASE_DIR"
build_pass_fixture "$G16"
touch "$G16/data/recovery.signal"
run_pass_fixture "$G16"
expect_rc 0 "recovery.signal nonstrict exit"
expect_contains "[WARN] data_dir.signal: recovery.signal present" "recovery.signal warn"
run_pass_fixture "$G16" --strict
expect_rc 1 "recovery.signal strict exit"

new_case
G17="$CASE_DIR"
build_pass_fixture "$G17"
touch "$G17/data/postmaster.pid"
run_pass_fixture "$G17"
expect_rc 0 "postmaster.pid nonstrict exit"
expect_contains "[WARN] data_dir.running: postmaster.pid present" "postmaster.pid warn"
run_pass_fixture "$G17" --strict
expect_rc 1 "postmaster.pid strict exit"

new_case
G18="$CASE_DIR"
build_pass_fixture "$G18"
printf "pgrust.ha_lease_file = '/var/lib/pgrust/ha.lease'\n" >> "$G18/data/postgresql.conf"
run_pass_fixture "$G18"
expect_rc 1 "ha lease file configured exit"
expect_contains "[FAIL] data_dir.unsupported: unsupported config" "HA lease config fail"
expect_contains "pgrust.ha_lease_file is configured" "HA lease config detail"

new_case
G19="$CASE_DIR"
build_pass_fixture "$G19"
printf "pgrust.ha_lease_file = '/var/lib/pgrust/auto.lease'\n" >> "$G19/data/postgresql.auto.conf"
run_pass_fixture "$G19"
expect_rc 1 "ha lease file in auto.conf exit"
expect_contains "pgrust.ha_lease_file is configured" "HA lease auto conf"

new_case
G20="$CASE_DIR"
build_pass_fixture "$G20"
printf "pgrust.ha_lease_file = '/commented/only'\n" >> "$G20/data/postgresql.auto.conf"
sed -i.bak "s/^pgrust.ha_lease_file/# pgrust.ha_lease_file/" "$G20/data/postgresql.auto.conf"
rm -f "$G20/data/postgresql.auto.conf.bak"
run_pass_fixture "$G20"
expect_rc 0 "commented ha lease file ignored"

new_case
G21="$CASE_DIR"
build_pass_fixture "$G21"
rm "$G21/data/postgresql.conf"
run_pass_fixture "$G21"
expect_rc 0 "missing optional postgresql.conf accepted"

new_case
G22="$CASE_DIR"
build_pass_fixture "$G22"
run_pass_fixture "$G22" --data-dir "$G22/missing-data"
expect_rc 1 "missing data dir exit"
expect_contains "[FAIL] data_dir.path:" "missing data dir"

new_case
G23="$CASE_DIR"
build_pass_fixture "$G23"
run_pass_fixture "$G23" --expected-owner definitely-not-a-real-user-pgrust
expect_rc 1 "data dir owner mismatch exit"
expect_contains "[FAIL] data_dir.metadata:" "data dir owner mismatch"

# --- 8b. Online read-only baseline checks (W265) ----------------------------

new_case
O1="$CASE_DIR"
build_pass_fixture "$O1"
ONLINE_ARGS_LOG="$O1/psql-args.log"
PGRUST_TEST_PSQL_ARGS_LOG="$ONLINE_ARGS_LOG" \
    run_pass_fixture "$O1" --online \
    --online-host /run/pgrust --online-port 5432 \
    --online-user postgres --online-db postgres --strict
expect_rc 0 "online pass exit"
expect_contains "RESULT: PASS" "online pass result"
expect_contains "[PASS] online.connection:" "online connection pass"
expect_contains "[PASS] online.version: PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef)" "online version pass"
expect_contains "[PASS] online.server_version: server_version=18.6 server_version_num=180006" "online server_version pass"
expect_contains "[PASS] online.encoding: server_encoding=UTF8; 0 non-UTF8 databases" "online encoding pass"
expect_contains "[PASS] online.checksums: data_checksums=on" "online checksums pass"
expect_contains "[PASS] online.recovery: pg_is_in_recovery=f" "online recovery pass"
expect_contains "[PASS] online.io_method: io_method=sync" "online io_method pass"
expect_contains "[PASS] online.max_stack_depth: max_stack_depth=60000" "online max_stack_depth pass"
expect_contains "[PASS] online.ha_lease: pgrust.ha_lease_file unset" "online ha lease pass"
for arg in -X -w -A -t -F -v -h -p -U -d -c; do
    if grep -Fxq -- "$arg" "$ONLINE_ARGS_LOG"; then pass; else fail "online psql arg missing: $arg"; fi
done
for arg in /run/pgrust 5432 postgres; do
    if grep -Fxq -- "$arg" "$ONLINE_ARGS_LOG"; then pass; else fail "online psql connection arg missing: $arg"; fi
done
if grep -Eq -- '^(-W|--password)$' "$ONLINE_ARGS_LOG"; then
    fail "online psql must not request a password prompt"
else
    pass
fi
if grep -Fq "SELECT current_setting('server_version')" "$ONLINE_ARGS_LOG"; then
    pass
else
    fail "online psql query missing read-only baseline SELECT"
fi
if grep -Eiq -- '(^|[^A-Za-z])(INSERT|UPDATE|DELETE|CREATE|ALTER|DROP|TRUNCATE)([^A-Za-z]|$)' "$ONLINE_ARGS_LOG"; then
    fail "online psql query must be read-only"
else
    pass
fi

# Defaults: host /run/pgrust, port 5432, user postgres, db postgres.
new_case
O2="$CASE_DIR"
build_pass_fixture "$O2"
(
    export PGHOST='' PGPORT='' PGUSER='' PGDATABASE=''
    export PGRUST_TEST_PSQL_ARGS_LOG="$O2/psql-default-args.log"
    run_pass_fixture "$O2" --online --strict
)
expect_rc 0 "online default connection options exit"
for arg in /run/pgrust 5432 postgres; do
    if grep -Fxq -- "$arg" "$O2/psql-default-args.log"; then pass; else fail "online default conn arg missing: $arg"; fi
done

# Online JSON document + offline metadata.online false.
new_case
O3="$CASE_DIR"
build_pass_fixture "$O3"
run_pass_fixture "$O3" --online --json --strict
expect_rc 0 "online json exit"
expect_json "online json document"
if [ "$(json_field metadata.online)" = "True" ]; then pass; else fail "json metadata.online True"; fi
if [ "$(json_field metadata.online_host)" = "/run/pgrust" ]; then pass; else fail "json metadata.online_host"; fi
if [ "$(json_field metadata.online_port)" = "5432" ]; then pass; else fail "json metadata.online_port"; fi
if [ "$(json_field metadata.online_user)" = "postgres" ]; then pass; else fail "json metadata.online_user"; fi
if [ "$(json_field metadata.online_db)" = "postgres" ]; then pass; else fail "json metadata.online_db"; fi
run_pass_fixture "$O3" --json --strict
expect_rc 0 "offline json exit unchanged"
expect_json "offline json document unchanged"
if [ "$(json_field metadata.online)" = "False" ]; then pass; else fail "json metadata.online False when offline"; fi
expect_not_contains "online.connection" "offline run has no online checks"
expect_not_contains "[PASS] online." "offline run skips online checks"

# 60000kB accepted and custom online row overrides.
new_case
O4="$CASE_DIR"
build_pass_fixture "$O4"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|sync|60000kB||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O4" --online --strict
expect_rc 0 "online max_stack_depth 60000kB exit"
expect_contains "[PASS] online.max_stack_depth: max_stack_depth=60000kB" "online max_stack_depth kB"

# Connection failure fails closed, edge is explicit and no secret is echoed.
new_case
O5="$CASE_DIR"
build_pass_fixture "$O5"
PGRUST_TEST_PSQL_FAIL=1 run_pass_fixture "$O5" --online
expect_rc 1 "online connection failure exit"
expect_contains "[FAIL] online.connection: official psql could not query" "online connection failure detail"
expect_contains "connection to server on socket failed" "online connection failure first line"
expect_not_contains "secret-file-canary-456" "online failure secret canary"

# Version / flavor mismatch.
new_case
O6="$CASE_DIR"
build_pass_fixture "$O6"
PGRUST_TEST_PSQL_OUT='18.7|180007|UTF8|on|f|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O6" --online
expect_rc 1 "online server_version mismatch exit"
expect_contains "[FAIL] online.server_version: server_version='18.7' (expected '18.6'); server_version_num='180007' (expected '180006')" "online server_version mismatch detail"

new_case
O7="$CASE_DIR"
build_pass_fixture "$O7"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|sync|60000||PostgreSQL 18.6 (Debian 18.6-1.pgdg13+1)|0' \
    run_pass_fixture "$O7" --online
expect_rc 1 "online native/flavor mismatch exit"
expect_contains "[FAIL] online.version: unexpected version() banner" "online version flavor fail"
expect_contains "missing 'pgrust 0.4-beta'" "online version flavor detail"

# Encoding failures.
new_case
O8="$CASE_DIR"
build_pass_fixture "$O8"
PGRUST_TEST_PSQL_OUT='18.6|180006|EUC_KR|on|f|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O8" --online
expect_rc 1 "online non-UTF8 server_encoding exit"
expect_contains "[FAIL] online.encoding: server_encoding='EUC_KR' (expected UTF8)" "online server_encoding fail"

new_case
O9="$CASE_DIR"
build_pass_fixture "$O9"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|2' \
    run_pass_fixture "$O9" --online
expect_rc 1 "online non-UTF8 database count exit"
expect_contains "[FAIL] online.encoding: 2 non-UTF8 database(s) present (expected 0)" "online database encoding fail"

# Checksums off.
new_case
O10="$CASE_DIR"
build_pass_fixture "$O10"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|off|f|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O10" --online
expect_rc 1 "online checksums off exit"
expect_contains "[FAIL] online.checksums: data_checksums='off' (expected on" "online checksums fail"

# Recovery/standby.
new_case
O11="$CASE_DIR"
build_pass_fixture "$O11"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|t|sync|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O11" --online
expect_rc 1 "online recovery true exit"
expect_contains "[FAIL] online.recovery: pg_is_in_recovery=t" "online recovery fail"

# io_method=worker.
new_case
O12="$CASE_DIR"
build_pass_fixture "$O12"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|worker|60000||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O12" --online
expect_rc 1 "online io_method worker exit"
expect_contains "[FAIL] online.io_method: io_method='worker' (expected sync" "online io_method fail"

# max_stack_depth mismatch.
new_case
O13="$CASE_DIR"
build_pass_fixture "$O13"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|sync|2048||PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O13" --online
expect_rc 1 "online max_stack_depth mismatch exit"
expect_contains "[FAIL] online.max_stack_depth: max_stack_depth='2048' (expected 60000" "online max_stack_depth fail"

# HA lease configured online.
new_case
O14="$CASE_DIR"
build_pass_fixture "$O14"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8|on|f|sync|60000|/var/lib/pgrust/ha.lease|PostgreSQL 18.6 (pgrust 0.4-beta, build deadbeef) on x86_64-unknown-linux-gnu, 64-bit|0' \
    run_pass_fixture "$O14" --online
expect_rc 1 "online HA lease configured exit"
expect_contains "[FAIL] online.ha_lease: pgrust.ha_lease_file is enabled ('/var/lib/pgrust/ha.lease')" "online HA lease fail"

# Truncated/unexpected psql output fails closed.
new_case
O15="$CASE_DIR"
build_pass_fixture "$O15"
PGRUST_TEST_PSQL_OUT='18.6|180006|UTF8' \
    run_pass_fixture "$O15" --online
expect_rc 1 "online short psql output exit"
expect_contains "[FAIL] online.connection: unexpected psql output" "online short output fail"

# Online option validation.
run_preflight --online --online-port abc
expect_rc 2 "online non-numeric port exit"
expect_contains "--online-port must be numeric" "online non-numeric port detail"

run_preflight --online --online-host ""
expect_rc 2 "online empty host exit"
expect_contains "--online-host must not be empty" "online empty host detail"

run_preflight --online --online-user ""
expect_rc 2 "online empty user exit"
expect_contains "--online-user must not be empty" "online empty user detail"

run_preflight --online --online-db ""
expect_rc 2 "online empty db exit"
expect_contains "--online-db must not be empty" "online empty db detail"

# --- 9. Usage errors / JSON failure document --------------------------------

run_preflight --unknown-option
expect_rc 2 "unknown option exit"
expect_contains "unknown argument: --unknown-option" "unknown option detail"

run_preflight --pg-bin
expect_rc 2 "missing option value exit"
expect_contains "requires a value" "missing option value detail"

run_preflight --expected-pg-major abc
expect_rc 2 "non-numeric pg major exit"
expect_contains "--expected-pg-major must be numeric" "non-numeric pg major detail"

run_preflight --expected-version ""
expect_rc 2 "empty expected version exit"

new_case
J1="$CASE_DIR"
build_pass_fixture "$J1"
rm "$J1/pgrust/bin/postgres"
run_pass_fixture "$J1" --json
expect_rc 1 "json failure exit"
expect_json "json failure document"
if [ "$(json_field summary.result)" = "FAIL" ]; then pass; else fail "json failure result"; fi
expect_not_contains "secret-file-canary-456" "json failure secret canary"
expect_not_contains "table-data-canary-789" "json failure table canary"

# --- Summary ----------------------------------------------------------------

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
    exit 1
fi
exit 0
