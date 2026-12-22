#!/usr/bin/env bash
# Offline tests for scripts/ops/pitr_drill.sh option validation, pgrust
# gating, and pgrust restore-target dry-run resolution.
# Uses stub binaries and a temporary WAL archive; no server, connection, or
# Docker image is required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PITR="$SCRIPT_DIR/pitr_drill.sh"

usage() {
    cat <<'EOF'
Usage: test_pitr_drill.sh [--help]

Run offline tests for scripts/ops/pitr_drill.sh (stub binaries, no server).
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

if [ ! -f "$PITR" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$PITR" >&2
    exit 1
fi

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset PITR_SOURCE_HOST PITR_SOURCE_PORT PITR_SOURCE_USER PITR_SOURCE_DB
unset PGRUST_PGSHAREDIR PGRUST_TZDIR

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-pitr-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PG_BIN="$TMPROOT/pgbin"
PGRUST_BIN="$TMPROOT/pgrustbin"
PGRUST_NOSHARE_BIN="$TMPROOT/pgrustbin-noshare"
NATIVE_TARGET_BIN="$TMPROOT/nativebin"
WAL="$TMPROOT/wal"
mkdir -p "$PG_BIN" "$PGRUST_BIN/share/timezone" "$PGRUST_NOSHARE_BIN" \
    "$NATIVE_TARGET_BIN" "$WAL"
: > "$WAL/000000010000000000000001"
: > "$PGRUST_BIN/share/postgres.bki"
: > "$PGRUST_BIN/share/timezone/UTC"

cat > "$PG_BIN/pg_basebackup" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_basebackup (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF
cat > "$PG_BIN/pg_verifybackup" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_verifybackup (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF
cat > "$PG_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "postgres (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF
cat > "$PG_BIN/psql" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        --version)
            echo "psql (PostgreSQL) 18.7"
            exit 0
            ;;
        *server_version_num*)
            printf '%s\n' '180006|logical|on|100|8|10|0|64|PostgreSQL 18.6 on x86_64-pc-linux-gnu'
            exit 0
            ;;
    esac
done
exit 1
EOF
cat > "$PGRUST_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)"
    exit 0
fi
exit 1
EOF
cat > "$PGRUST_BIN/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
exit 1
EOF
cp "$PGRUST_BIN/postgres" "$PGRUST_NOSHARE_BIN/postgres"
cp "$PGRUST_BIN/psql" "$PGRUST_NOSHARE_BIN/psql"
cat > "$NATIVE_TARGET_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "postgres (PostgreSQL) 18.7)"
    exit 0
fi
exit 1
EOF
cat > "$NATIVE_TARGET_BIN/psql" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 18.7"
    exit 0
fi
exit 1
EOF
chmod +x "$PG_BIN"/* "$PGRUST_BIN/postgres" "$PGRUST_BIN/psql" \
    "$PGRUST_NOSHARE_BIN/postgres" "$PGRUST_NOSHARE_BIN/psql" \
    "$NATIVE_TARGET_BIN/postgres" "$NATIVE_TARGET_BIN/psql"

COMMON_ARGS=(
    --source-host 127.0.0.1
    --source-port 55453
    --source-user postgres
    --source-db postgres
    --wal-archive "$WAL"
    --target-time now
    --switch-wal
    --verify-sql "SELECT true"
)

PASS_COUNT=0

run_case() {
    local name=$1 expected_rc=$2 pattern=$3
    shift 3
    local out="$TMPROOT/$name.out"
    local err="$TMPROOT/$name.err"
    local rc=0

    set +e
    bash "$PITR" "$@" >"$out" 2>"$err"
    rc=$?
    set -e
    if [ "$rc" -ne "$expected_rc" ]; then
        printf '%s: FAIL case=%s exit=%s expected=%s\n' \
            "$SCRIPT_NAME" "$name" "$rc" "$expected_rc" >&2
        cat "$out" >&2 || true
        cat "$err" >&2 || true
        exit 1
    fi
    if [ -n "$pattern" ]; then
        if ! grep -Fq -- "$pattern" "$out" "$err"; then
            printf '%s: FAIL case=%s output missing %s\n' \
                "$SCRIPT_NAME" "$name" "$pattern" >&2
            cat "$out" >&2 || true
            cat "$err" >&2 || true
            exit 1
        fi
    fi
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s exit=%s\n' "$name" "$rc"
}

run_case help 0 "--target-flavor" --help
run_case native-dry-run 0 "dry-run: validation OK" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case source-flavor-gate 3 "pgrust-specific basebackup/PITR is gated" \
    --source-flavor pgrust "${COMMON_ARGS[@]}"
run_case target-flavor-gate 3 "pgrust restore target is gated" \
    --target-flavor pgrust --target-pg-bin "$PGRUST_BIN" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}"
run_case experimental-requires-pgrust 2 "requires --source-flavor pgrust and/or --target-flavor pgrust" \
    --experimental-pgrust --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case target-pgrust-requires-bin 2 "requires --target-pg-bin DIR" \
    --target-flavor pgrust --experimental-pgrust \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case target-pg-bin-rejected-for-native 2 "--target-pg-bin requires --target-flavor pgrust" \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-dry-run 0 "dry-run: target_flavor=pgrust" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-both-dry-run 0 "would start disposable pgrust recovery target" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-wrong-binary 1 "requires the target postgres binary to report pgrust" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$NATIVE_TARGET_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-missing-share 1 "requires a pgrust share tree" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_NOSHARE_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-explicit-sharedir 0 "dry-run: validation OK" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_NOSHARE_BIN" \
    --target-pgrust-sharedir "$PGRUST_BIN/share" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run

printf '%s: all pitr_drill tests passed (%s cases)\n' "$SCRIPT_NAME" "$PASS_COUNT"
