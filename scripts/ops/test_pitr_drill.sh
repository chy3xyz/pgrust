#!/usr/bin/env bash
# Offline tests for scripts/ops/pitr_drill.sh option validation, pgrust
# gating, pgrust restore-target dry-run resolution, source-session GUC and
# extra-database/DDL options, timeline/promotion options, tablespace
# relocation and long-running transaction options, archive validation
# failures, and stub-tool runtime failure paths.
# Uses stub binaries and temporary WAL archives; no server, connection, or
# Docker image is required. (Archive-failure, missing-segment,
# target-before-backup and pgrcolumnar by-reference/missing-archive-part
# recovery behavior is also exercised live by the experimental self-pitr mode
# in scripts/ci/live-pgrust-drills.sh.)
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
WAL_EMPTY="$TMPROOT/wal-empty"
WAL_FILE="$TMPROOT/wal-file"
PROMOTE_ARCH="$TMPROOT/promote-archive"
BASEBAD="$TMPROOT/basebackup-bad"
BASEOK="$TMPROOT/basebackup-ok"
mkdir -p "$PG_BIN" "$PGRUST_BIN/share/timezone" "$PGRUST_NOSHARE_BIN" \
    "$NATIVE_TARGET_BIN" "$WAL" "$WAL_EMPTY" "$PROMOTE_ARCH" "$BASEBAD" "$BASEOK"
: > "$WAL/000000010000000000000001"
: > "$WAL_FILE"
: > "$BASEBAD/PG_VERSION"
: > "$BASEBAD/backup_label"
: > "$BASEOK/PG_VERSION"
: > "$BASEOK/backup_label"
: > "$BASEOK/backup_manifest"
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
        *pg_tablespace_location*)
            printf '%s\n' '16385|/tmp/pitr-src-tablespace'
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

# --- Offline artifact-only drill (native and experimental pgrust self-restore) ---
OFFLINE_COMMON=(
    --offline
    --basebackup "$BASEOK"
    --wal-archive "$WAL"
    --target-time "2026-12-23 12:00:00+00"
    --verify-sql "SELECT true"
    --dry-run
)
run_case help-offline 0 "pgrust self-restore" --help
run_case offline-native-dry-run 0 "source=offline" \
    --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-pgrust-gate 3 "pgrust restore target is gated" \
    --source-flavor pgrust --target-flavor pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-pgrust-dry-run 0 "run experimental pgrust self-restore" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-pgrust-marker-dry-run 0 "source_flavor=pgrust target_flavor=pgrust" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-mixed-flavors-rejected 2 "matching source/target flavors" \
    --source-flavor pgrust --target-flavor native --experimental-pgrust \
    --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-experimental-native-rejected 2 "requires --source-flavor pgrust" \
    --experimental-pgrust --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-requires-basebackup 2 "--offline requires --basebackup DIR" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" --offline \
    --wal-archive "$WAL" --target-time "2026-12-23 12:00:00+00" \
    --verify-sql "SELECT true" --dry-run
run_case offline-pgrust-missing-target-bin 2 "requires --target-pg-bin DIR" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}"
run_case offline-pgrust-source-mutating-rejected 2 "--offline cannot be combined with source-querying or source-mutating options" \
    --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" "${OFFLINE_COMMON[@]}" \
    --switch-wal

# --- Unsupported/invalid flags and option combinations ---------------------
run_case unknown-option 2 "unknown option: --bogus-flag" \
    --bogus-flag --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case invalid-source-flavor 2 "--source-flavor must be native or pgrust" \
    --source-flavor mysql --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case invalid-target-flavor 2 "--target-flavor must be native or pgrust" \
    --target-flavor mysql --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run
run_case target-time-lsn-exclusive 2 "--target-time and --target-lsn are mutually exclusive" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres --wal-archive "$WAL" \
    --target-time now --target-lsn 0/16B3748 --switch-wal \
    --verify-sql "SELECT true" --dry-run
run_case target-time-now-requires-switch 2 "--target-time now requires --switch-wal" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres --wal-archive "$WAL" \
    --target-time now --verify-sql "SELECT true" --dry-run
run_case invalid-target-lsn 2 "--target-lsn must look like X/Y" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres --wal-archive "$WAL" \
    --target-lsn not-an-lsn --verify-sql "SELECT true" --dry-run
run_case verify-required 2 "at least one --verify-sql or --table is required" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres --wal-archive "$WAL" \
    --target-time now --switch-wal --dry-run
run_case invalid-port-5432 2 "--port must not be the default PostgreSQL port 5432" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres --wal-archive "$WAL" \
    --target-time now --switch-wal --verify-sql "SELECT true" \
    --port 5432 --dry-run
run_case invalid-archive-wait 2 "--archive-wait must be >= 1" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --archive-wait 0 --dry-run
run_case pgrust-target-sharedir-native-rejected 2 "--target-pgrust-sharedir requires --target-flavor pgrust" \
    --target-pgrust-sharedir "$PGRUST_BIN/share" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-missing-dir 1 "--target-pg-bin directory does not exist" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$TMPROOT/no-such-bin" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --dry-run
run_case pgrust-target-bad-sharedir 1 "--target-pgrust-sharedir directory does not exist" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_NOSHARE_BIN" \
    --target-pgrust-sharedir "$TMPROOT/no-such-share" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --dry-run

# --- WAL archive validation ("archive failure" / missing archive) ----------
run_case wal-archive-missing 1 "WAL archive directory does not exist" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$TMPROOT/no-such-wal" --target-time now --switch-wal \
    --verify-sql "SELECT true" --dry-run
run_case wal-archive-not-dir 1 "WAL archive directory does not exist" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$WAL_FILE" --target-time now --switch-wal \
    --verify-sql "SELECT true" --dry-run
run_case wal-archive-no-segments 1 "no archived WAL segment files" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$WAL_EMPTY" --target-time now --switch-wal \
    --verify-sql "SELECT true" --dry-run
run_case basebackup-missing-manifest 1 "--basebackup directory is missing backup_manifest" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$WAL" --basebackup "$BASEBAD" --target-time now \
    --switch-wal --verify-sql "SELECT true" --dry-run

# --- Concurrent-writer / after-target experimental options -----------------
run_case help-concurrent-writer 0 "--concurrent-writer-sql" --help
run_case concurrent-writer-requires-experimental 2 "require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --concurrent-writer-sql "SELECT 1" --dry-run
run_case after-target-requires-experimental 2 "require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --after-target-sql "SELECT 1" --dry-run
run_case concurrent-writer-with-basebackup-rejected 2 "cannot be combined with --basebackup" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --basebackup "$BASEBAD" \
    --concurrent-writer-sql "SELECT 1" --dry-run
run_case concurrent-writer-invalid-interval 2 "must be a non-negative number of seconds" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --concurrent-writer-sql "SELECT 1" \
    --concurrent-writer-interval abc --dry-run
run_case concurrent-writer-invalid-max 2 "must be >= 1" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --concurrent-writer-sql "SELECT 1" \
    --concurrent-writer-max 0 --dry-run
run_case concurrent-writer-dry-run 0 "would run 1 concurrent writer SQL statement" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --concurrent-writer-sql "SELECT 1" \
    --concurrent-writer-interval 0.05 --concurrent-writer-max 10 --dry-run
run_case after-target-dry-run 0 "would run 1 --after-target-sql" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --after-target-sql "SELECT 1" --dry-run
run_case concurrent-writer-stub-failure 1 "concurrent writer failed before pg_basebackup" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$WAL" --target-time now --switch-wal \
    --verify-sql "SELECT true" \
    --concurrent-writer-sql "SELECT 1" --concurrent-writer-max 5

# --- Source-session GUC, extra database, and post-backup DDL options ------
run_case after-backup-sql-dry-run 0 "would run 1 --after-backup-sql" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --after-backup-sql "CREATE TABLE ddl_t (id int); ALTER TABLE ddl_t ADD COLUMN note text;" --dry-run
run_case extra-db-verify-db-dry-run 0 "verify in database 'self_pitr_extra'" \
    --source-flavor pgrust --experimental-pgrust \
    --target-flavor pgrust --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --source-host 127.0.0.1 --source-port 55453 --source-user postgres \
    --source-db self_pitr_extra --verify-db self_pitr_extra \
    --wal-archive "$WAL" --target-time now --switch-wal \
    --verify-sql "SELECT true" --port 55454 --dry-run
run_case source-guc-requires-experimental 2 "experimental and require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --source-guc "pgrust.pgrc_parts_in_wal=reference" --dry-run
run_case source-guc-invalid 2 "--source-guc expects NAME=VALUE without whitespace" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --source-guc "pgrust.pgrc_parts_in_wal reference" --dry-run
run_case source-guc-missing-value 2 "--source-guc requires a value" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --source-guc
run_case source-guc-dry-run 0 "would set source session GUC pgrust.pgrc_parts_in_wal=reference" \
    --source-flavor pgrust --experimental-pgrust \
    --target-flavor pgrust --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" \
    --source-guc "pgrust.pgrc_parts_in_wal=reference" \
    --source-guc=pgrust.pgrc_archive_parts=on \
    --source-guc "pgrust.pgrc_ref_min_bytes=1" --dry-run

# --- Multi-promotion timeline history / promoted archive options -----------
run_case help-promote-timeline 0 "--promote-archive" --help
run_case target-timeline-invalid 2 "--target-timeline must be latest or a positive integer" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --target-timeline bogus --dry-run
run_case target-timeline-zero 2 "--target-timeline must be latest or a positive integer" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --target-timeline 0 --dry-run
run_case expect-timeline-invalid 2 "--expect-timeline must be a positive integer" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --expect-timeline 0 --dry-run
run_case expect-timeline-missing-value 2 "--expect-timeline requires a value" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --expect-timeline
run_case after-promote-requires-experimental 2 "experimental and require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --after-promote-sql "SELECT 1" --dry-run
run_case promote-archive-requires-experimental 2 "experimental and require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --promote-archive "$PROMOTE_ARCH" --dry-run
run_case promote-archive-missing-dir 1 "--promote-archive directory does not exist" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --promote-archive "$TMPROOT/no-such-promote-archive" --dry-run
run_case promote-archive-file-rejected 1 "--promote-archive directory does not exist" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --promote-archive "$WAL_FILE" --dry-run
run_case after-promote-empty 2 "--after-promote-sql requires a non-empty SQL statement" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --after-promote-sql "" --dry-run
run_case timeline-dry-run 0 "dry-run: target_timeline=latest" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --target-timeline latest --dry-run
run_case expect-timeline-dry-run 0 "would expect promoted timeline=2" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --expect-timeline 2 --dry-run
run_case after-promote-dry-run 0 "would run 1 --after-promote-sql statement(s)" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --after-promote-sql "SELECT 1" --dry-run
run_case promote-archive-dry-run 0 "would archive promoted target timeline history/WAL into" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --promote-archive "$PROMOTE_ARCH" \
    --after-promote-sql "SELECT 1" --target-timeline 2 --expect-timeline 3 --dry-run

# --- Extension verification options ---------------------------------------
run_case help-verify-extension 0 "--verify-extension" --help
run_case verify-extension-empty 2 "--verify-extension requires a non-empty extension name" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --verify-extension "" --dry-run
run_case verify-extension-invalid-name 2 "invalid --verify-extension name" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --verify-extension "bad name" --dry-run
run_case verify-extension-invalid-version 2 "invalid --verify-extension version" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --verify-extension "pgcrypto=1 4" --dry-run
run_case verify-extension-empty-version 2 "invalid --verify-extension version" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --verify-extension "pgcrypto=" --dry-run
run_case verify-extension-missing-value 2 "--verify-extension requires a value" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" --verify-extension
run_case verify-extension-dry-run 0 "would verify extension pgcrypto=1.4" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --verify-extension "pgcrypto=1.4" \
    --verify-extension hstore --verify-extension=uuid-ossp=1.1 --dry-run
run_case verify-extension-hyphen-dry-run 0 "would verify extension uuid-ossp=1.1" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --verify-extension "uuid-ossp=1.1" --dry-run

# --- Tablespace relocation and long-running transaction options -----------
run_case help-relocate-tablespaces 0 "--relocate-tablespaces" --help
run_case help-long-transaction 0 "--long-transaction-sql" --help
run_case relocate-tablespaces-with-basebackup-rejected 2 "cannot be combined with --basebackup" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --basebackup "$BASEBAD" \
    --relocate-tablespaces --dry-run
run_case relocate-tablespaces-dry-run 0 "would relocate 1 source tablespace(s)" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --relocate-tablespaces --dry-run
run_case relocate-tablespaces-map-dry-run 0 "tablespace 16385 /tmp/pitr-src-tablespace -> <run-dir>/tablespaces/16385" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --relocate-tablespaces --dry-run
run_case long-transaction-requires-experimental 2 "require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --long-transaction-sql "SELECT 1" --dry-run
run_case long-transaction-outcome-requires-experimental 2 "require --experimental-pgrust" \
    --pg-bin "$PG_BIN" "${COMMON_ARGS[@]}" \
    --long-transaction-outcome abort --dry-run
run_case long-transaction-empty 2 "--long-transaction-sql requires a non-empty SQL statement" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --long-transaction-sql "" --dry-run
run_case long-transaction-invalid-outcome 2 "--long-transaction-outcome must be abort, commit-before-target, or commit-after-target" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --long-transaction-sql "SELECT 1" \
    --long-transaction-outcome bogus --dry-run
run_case long-transaction-outcome-without-sql 2 "--long-transaction-outcome requires --long-transaction-sql" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --long-transaction-outcome abort --dry-run
run_case long-transaction-with-basebackup-rejected 2 "cannot be combined with --basebackup" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --basebackup "$BASEBAD" \
    --long-transaction-sql "SELECT 1" --dry-run
run_case long-transaction-dry-run 0 "would hold 1 long-running transaction SQL statement(s) in a background source session" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --long-transaction-sql "INSERT INTO t VALUES (1);" \
    --long-transaction-outcome commit-before-target --dry-run
run_case long-transaction-outcome-dry-run 0 "outcome=commit-after-target" \
    --target-flavor pgrust --experimental-pgrust \
    --target-pg-bin "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    "${COMMON_ARGS[@]}" --long-transaction-sql "SELECT 1" \
    --long-transaction-outcome commit-after-target --dry-run

# --- Stub-tool runtime failures (no real server) ---------------------------
# The stub pg_basebackup always fails; schema/tool/archive validation passes
# first, then the basebackup step must fail honestly with exit 1.
run_case pg-basebackup-failure 1 "pg_basebackup failed" \
    --pg-bin "$PG_BIN" --source-host 127.0.0.1 --source-port 55453 \
    --source-user postgres --source-db postgres \
    --wal-archive "$WAL" --target-time now --switch-wal \
    --verify-sql "SELECT true"

printf '%s: all pitr_drill tests passed (%s cases)\n' "$SCRIPT_NAME" "$PASS_COUNT"
