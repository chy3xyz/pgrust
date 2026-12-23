#!/usr/bin/env bash
# shellcheck disable=SC2329
# live-pgrust-drills.sh — disposable live verification harness for pgrust.
#
# Starts a throwaway pgrust cluster from already-built binaries (never builds
# anything itself), then exercises the live paths that the static/offline gates
# can only dry-run:
#
#   core             version, DDL/DML, transactions/rollback, types,
#                    aggregates, joins, sort, UTF8 text and UTF8-only gate
#   columnar         pgrcolumnar access method + insert/select/update/delete
#   health           deploy/monitoring/healthcheck.sh against the live cluster
#   backup-restore   scripts/ops/backup_logical.sh against pgrust, then
#                    scripts/ops/restore_drill.sh into a disposable native PG18
#                    cluster (SKIP when official PostgreSQL 18 tools are absent)
#   pitr             pgrust PITR source path is gated by scripts/ops/pitr_drill.sh;
#                    default is an explicit SKIP after checking the gate exits 3;
#                    --experimental-pgrust-pitr opts into the experimental
#                    cross-check into a native PG18 target (not production evidence)
#   self-pitr        experimental pgrust source -> pgrust target self-restore PITR;
#                    default is an explicit SKIP after checking the target gate
#                    exits 3; --experimental-pgrust-pitr opts into the
#                    experimental drill plus concurrent-writer-during-basebackup,
#                    pgrcolumnar-table, extra-database/DDL/sequence,
#                    pgrcolumnar-by-reference/pgrc_archive_parts, multi-promotion
#                    timeline history, in-tree SQL-only extension, library-backed
#                    extensions (pgcrypto/hstore/uuid-ossp on full builds), large
#                    object, long-running transaction, and tablespace-relocation
#                    scenarios and archive-failure/missing-segment/early-target/
#                    missing-archive-part/corrupted-part/truncated-segment/
#                    garbage-segment/missing-timeline-history negatives (not
#                    production evidence)
#   supervisor       deploy/supervisor/pgrust-supervisor.sh --check only
#   soak             explicitly SKIPped: long connection/RSS soak is not a
#                    cheap smoke check; use scripts/soak/connection_soak.sh
#
# Safety:
#   - Uses a fresh mktemp run directory, a private short unix-socket directory,
#     a dynamically selected free port, listen_addresses='' (unix socket only),
#     and trust auth. It never touches existing data directories or ports.
#   - Cleanup stops only the server process it started, then removes only its
#     own temporary directories unless --keep is given.
#   - Requires RUST_MIN_STACK=33554432, ulimit -s 65520, io_method=sync,
#     max_stack_depth=60000 and a small shared_buffers, matching README.md.
#
# Bash 3.2+ compatible (macOS and Linux), no associative arrays.
#
# Exit codes: 0 all executed steps passed (or dry-run), 1 any FAIL,
#             2 usage error.

set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)

# Defaults / options.
BIN_DIR_OPT=""
BIN_DIR_FROM_ENV="${PGRUST_BIN_DIR:-}"
BIN_DIR=""
TIMEOUT=60
KEEP=0
DRY_RUN=0
MODES_RAW="all"
PG_BIN_OPT=""
PG_BIN_FROM_ENV="${PG_BIN:-}"
REPORT_FILE="${PGRUST_LIVE_REPORT:-}"
JSON_REPORT_FILE="${PGRUST_LIVE_JSON_REPORT:-}"
REPORT_APPEND=0
EXPERIMENTAL_PGRUST_PITR=0
REQUIRE_LIBRARY_EXTENSIONS=0

# Repository scripts.
HEALTHCHECK_SCRIPT="$ROOT_DIR/deploy/monitoring/healthcheck.sh"
SUPERVISOR_SCRIPT="$ROOT_DIR/deploy/supervisor/pgrust-supervisor.sh"
BACKUP_SCRIPT="$ROOT_DIR/scripts/ops/backup_logical.sh"
RESTORE_SCRIPT="$ROOT_DIR/scripts/ops/restore_drill.sh"
PITR_SCRIPT="$ROOT_DIR/scripts/ops/pitr_drill.sh"
SOAK_SCRIPT="$ROOT_DIR/scripts/soak/connection_soak.sh"

# Resolved pgrust paths and tool state.
POSTGRES_BIN=""
INITDB_BIN=""
PSQL_BIN=""
SHARE_DIR=""
POSTGRES_OK=0
INITDB_OK=0
PSQL_OK=0
PGRUST_FLAVOR_OK=0
SCRIPTS_OK=1
POSTGRES_VERSION_LINE=""
INITDB_VERSION_LINE=""
PSQL_VERSION_LINE=""
PREREQ_OK=1
PREREQ_MISSING=""

# Official PostgreSQL 18 tools (only needed by backup-restore / experimental PITR).
PG_TOOLS_OK=0
PG_BIN_USE=""
PG_TOOLS_REASON=""
PG_VERSION_LINE=""
# Narrower tool subset (pg_basebackup, pg_verifybackup, official psql) needed
# for the experimental pgrust self-PITR mode; kept separate so a missing
# pg_dump/pg_restore does not hide working basebackup tools.
SELF_PITR_PG_TOOLS_OK=0
SELF_PITR_PG_BIN=""
SELF_PITR_PG_TOOLS_REASON=""

# Runtime state.
PORT=""
DATA_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
PID_FILE=""
SERVER_PID=""
PITR_SERVER_PID=""
RUN_DIR=""
STEP_LOG_DIR=""
RESTORE_PORT=""
SERVER_VERSION_LINE=""

# Mode selection.
MODES=()
MODE_COUNT=0

# Step reporting state.
STEP_NAMES=()
STEP_STATUSES=()
STEP_DETAILS=()
STEP_SECONDS=()
STEP_LOGS=()
STEP_COUNT=0
FAIL_STEP_NAMES=()
FAIL_LOG_PATHS=()
FAIL_LOG_TAILS=()
FAIL_STEP_COUNT=0
CURRENT_DETAIL=""
LAST_STEP_STATUS=""
REPORTS_READY=0
REPORTS_WRITTEN=0
REPORT_PASS_COUNT=0
REPORT_FAIL_COUNT=0
REPORT_SKIP_COUNT=0

STARTED_AT=""
START_EPOCH=0

usage() {
    cat <<'EOF'
Usage: live-pgrust-drills.sh [options]

Run live, disposable-cluster verification drills against built pgrust
binaries. The harness never builds binaries and never touches existing data
directories or ports.

Options:
  --bin-dir DIR           Directory containing pgrust postgres, initdb and psql
                          plus the staged share/ tree beside them (or
                          ../share/postgresql/). Default: $PGRUST_BIN_DIR if set,
                          otherwise target/release under the repository root.
                          Relative paths resolve from the current directory.
  --pg-bin DIR            Optional directory of official PostgreSQL 18 tools
                          (pg_dump, pg_restore, initdb, postgres, psql) for
                          backup-restore and experimental PITR. Default:
                          $PG_BIN if set, otherwise the directory of initdb on
                          PATH. Missing tools make backup-restore SKIP.
  --modes LIST            Comma-separated modes (default: all):
                            all, core, columnar, health, backup-restore,
                            pitr, self-pitr, supervisor, soak
  --timeout SECONDS       Readiness/operation timeout in seconds (default 60).
  --keep                  Keep the disposable run directory, logs and socket
                          directory after shutdown for inspection.
  --experimental-pgrust-pitr
                          Opt into the gated experimental pgrust PITR modes:
                          `pitr` runs a pgrust-source cross-check into a
                          native PG18 target; `self-pitr` runs a pgrust
                          source -> pgrust target self-restore drill plus
                          concurrent-writer-during-basebackup, pgrcolumnar
                          table, extra-database/DDL/sequence, by-reference
                          pgrc_archive_parts, multi-promotion timeline history,
                          in-tree SQL-only extension intagg, library-backed
                          extensions (pgcrypto/hstore/uuid-ossp; skipped with
                          the exact load error on builds without the contrib
                          runtime builtins unless --require-library-extensions
                          is set), large object, long-running transaction
                          (abort/commit-before/after target), and
                          tablespace-relocation scenarios plus archive-failure/
                          missing-segment/early-target/missing-archive-part/
                          corrupted-part/truncated-segment/garbage-segment/
                          missing-timeline-history negatives. Not production
                          evidence.
  --require-library-extensions
                          With --experimental-pgrust-pitr, FAIL instead of
                          skipping the library-backed extension PITR scenario
                          (pgcrypto/hstore/uuid-ossp) when the artifact lacks
                          contrib runtime builtins. Use a --features
                          main_main/full artifact for full extension coverage.
  --report FILE           Markdown report path (default:
                          $PGRUST_LIVE_REPORT, else $GITHUB_STEP_SUMMARY with
                          append mode when set, else
                          /tmp/pgrust-live-drills-report.md).
  --json-report FILE      JSON report path (default:
                          $PGRUST_LIVE_JSON_REPORT, else sibling .json for an
                          explicit markdown report, else
                          /tmp/pgrust-live-drills-report.json).
  --dry-run, --check      Validate options/paths/tools, print resolved config
                          and planned steps, write reports with planned steps
                          marked SKIP, and exit 0 without starting a server or
                          creating a temporary cluster. Missing prerequisites
                          are reported as SKIP in dry-run; a live run treats
                          them as FAIL.
  -h, --help              Show this help and exit 0.

Environment:
  PGRUST_BIN_DIR, PGRUST_PGSHAREDIR, PGRUST_TZDIR, PG_BIN, GITHUB_STEP_SUMMARY,
  PGRUST_LIVE_REPORT, PGRUST_LIVE_JSON_REPORT.

Safety and runtime:
  * Disposable cluster under mktemp -d; unix socket only; dynamic free port;
    RUST_MIN_STACK=33554432; ulimit -s 65520; -c io_method=sync
    -c max_stack_depth=60000 -c shared_buffers=16MB.
  * Cleanup sends SIGINT/SIGTERM to the server started by this script and
    removes only its own temporary directories unless --keep.
  * Modes are independent checks; backup-restore is SKIPped when official
    PostgreSQL 18 tools are unavailable; pgrust PITR and self-pitr are gated
    and SKIPped unless --experimental-pgrust-pitr is passed (self-pitr also
    SKIPs when pg_basebackup/pg_verifybackup/official psql are absent); soak
    is always SKIPped here.
  * Writes a markdown + JSON summary (PASS/FAIL/SKIP counts, durations,
    versions, resolved bin dir, failure log tails). Exits nonzero on any FAIL.

Exit codes: 0 success or dry-run, 1 any FAIL or runtime error, 2 usage error.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

first_line() {
    printf '%s' "${1:-}" | tr -d '\r' | awk 'NF { print; exit }'
}

one_line() {
    printf '%s' "${1:-}" | tr '\r\n\t' '   ' | tr -s ' ' | awk '{ print substr($0, 1, 400) }'
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --bin-dir)
            need_value "$1" "$#"
            BIN_DIR_OPT="$2"
            shift 2
            ;;
        --bin-dir=*)
            BIN_DIR_OPT="${1#*=}"
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN_OPT="$2"
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN_OPT="${1#*=}"
            shift
            ;;
        --modes)
            need_value "$1" "$#"
            MODES_RAW="$2"
            shift 2
            ;;
        --modes=*)
            MODES_RAW="${1#*=}"
            shift
            ;;
        --timeout)
            need_value "$1" "$#"
            TIMEOUT="$2"
            shift 2
            ;;
        --timeout=*)
            TIMEOUT="${1#*=}"
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --experimental-pgrust-pitr)
            EXPERIMENTAL_PGRUST_PITR=1
            shift
            ;;
        --require-library-extensions)
            REQUIRE_LIBRARY_EXTENSIONS=1
            shift
            ;;
        --report)
            need_value "$1" "$#"
            REPORT_FILE="$2"
            shift 2
            ;;
        --report=*)
            REPORT_FILE="${1#*=}"
            shift
            ;;
        --json-report)
            need_value "$1" "$#"
            JSON_REPORT_FILE="$2"
            shift 2
            ;;
        --json-report=*)
            JSON_REPORT_FILE="${1#*=}"
            shift
            ;;
        --dry-run|--check)
            DRY_RUN=1
            shift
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

if ! is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be a positive integer (got '$TIMEOUT')"
fi
if [ "$REQUIRE_LIBRARY_EXTENSIONS" -eq 1 ] && [ "$EXPERIMENTAL_PGRUST_PITR" -ne 1 ]; then
    usage_error "--require-library-extensions requires --experimental-pgrust-pitr"
fi

# ---------------------------------------------------------------------------
# Mode parsing (comma-separated, deduplicated, bash 3.2-safe)
# ---------------------------------------------------------------------------
mode_known() {
    case "$1" in
        core|columnar|health|backup-restore|pitr|self-pitr|supervisor|soak) return 0 ;;
        *) return 1 ;;
    esac
}

add_mode() {
    local candidate="$1" i=0
    if ! mode_known "$candidate"; then
        usage_error "unknown mode '$candidate' (allowed: all, core, columnar, health, backup-restore, pitr, self-pitr, supervisor, soak)"
    fi
    while [ "$i" -lt "$MODE_COUNT" ]; do
        if [ "${MODES[$i]}" = "$candidate" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    MODES[MODE_COUNT]="$candidate"
    MODE_COUNT=$((MODE_COUNT + 1))
}

add_all_modes() {
    add_mode core
    add_mode columnar
    add_mode health
    add_mode backup-restore
    add_mode pitr
    add_mode self-pitr
    add_mode supervisor
    add_mode soak
}

if [ -z "$MODES_RAW" ]; then
    usage_error "--modes must not be empty"
fi
modes_rest="${MODES_RAW},"
while [ -n "$modes_rest" ]; do
    mode_item="${modes_rest%%,*}"
    modes_rest="${modes_rest#*,}"
    if [ -z "$mode_item" ]; then
        continue
    fi
    case "$mode_item" in
        all) add_all_modes ;;
        *) add_mode "$mode_item" ;;
    esac
done
if [ "$MODE_COUNT" -eq 0 ]; then
    usage_error "--modes did not select any mode"
fi

mode_enabled() {
    local needle="$1" i=0
    while [ "$i" -lt "$MODE_COUNT" ]; do
        if [ "${MODES[$i]}" = "$needle" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

modes_csv() {
    local i=0 out=""
    while [ "$i" -lt "$MODE_COUNT" ]; do
        if [ -z "$out" ]; then
            out="${MODES[$i]}"
        else
            out="$out,${MODES[$i]}"
        fi
        i=$((i + 1))
    done
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# Configuration resolution
# ---------------------------------------------------------------------------
resolve_bin_dir() {
    local raw="$1"
    if [ -z "$raw" ]; then
        raw="$ROOT_DIR/target/release"
    fi
    case "$raw" in
        /*) ;;
        *) raw="$PWD/$raw" ;;
    esac
    if [ -d "$raw" ]; then
        BIN_DIR=$(cd "$raw" && pwd -P) || BIN_DIR="$raw"
    else
        BIN_DIR="$raw"
    fi
}

add_prereq_missing() {
    if [ -z "$PREREQ_MISSING" ]; then
        PREREQ_MISSING="$1"
    else
        PREREQ_MISSING="$PREREQ_MISSING; $1"
    fi
    PREREQ_OK=0
}

resolve_pgrust_paths() {
    POSTGRES_BIN="$BIN_DIR/postgres"
    INITDB_BIN="$BIN_DIR/initdb"
    PSQL_BIN="$BIN_DIR/psql"

    if [ -f "$POSTGRES_BIN" ] && [ -x "$POSTGRES_BIN" ]; then
        POSTGRES_OK=1
        POSTGRES_VERSION_LINE=$("$POSTGRES_BIN" --version 2>&1 | head -n 1 || true)
    fi
    if [ -f "$INITDB_BIN" ] && [ -x "$INITDB_BIN" ]; then
        INITDB_OK=1
        INITDB_VERSION_LINE=$("$INITDB_BIN" --version 2>&1 | head -n 1 || true)
    fi
    if [ -f "$PSQL_BIN" ] && [ -x "$PSQL_BIN" ]; then
        PSQL_OK=1
        PSQL_VERSION_LINE=$("$PSQL_BIN" --version 2>&1 | head -n 1 || true)
    fi

    SHARE_DIR=""
    if [ -n "${PGRUST_PGSHAREDIR:-}" ] && [ -f "${PGRUST_PGSHAREDIR%/}/postgres.bki" ]; then
        SHARE_DIR="${PGRUST_PGSHAREDIR%/}"
    elif [ -f "$BIN_DIR/share/postgres.bki" ]; then
        SHARE_DIR="$BIN_DIR/share"
    elif [ -f "$BIN_DIR/../share/postgresql/postgres.bki" ]; then
        if [ -d "$BIN_DIR/../share/postgresql" ]; then
            SHARE_DIR=$(cd "$BIN_DIR/../share/postgresql" && pwd -P) || SHARE_DIR="$BIN_DIR/../share/postgresql"
        fi
    fi
    if [ -n "$SHARE_DIR" ] && [ -d "$SHARE_DIR" ]; then
        SHARE_DIR=$(cd "$SHARE_DIR" && pwd -P) || true
    fi

    PGRUST_FLAVOR_OK=0
    if [ "$POSTGRES_OK" -eq 1 ] && [ "$INITDB_OK" -eq 1 ]; then
        case "$POSTGRES_VERSION_LINE" in
            *pgrust*|*PGRUST*) pg_flavor=1 ;;
            *) pg_flavor=0 ;;
        esac
        case "$INITDB_VERSION_LINE" in
            *pgrust*|*PGRUST*) initdb_flavor=1 ;;
            *) initdb_flavor=0 ;;
        esac
        if [ "$pg_flavor" -eq 1 ] && [ "$initdb_flavor" -eq 1 ]; then
            PGRUST_FLAVOR_OK=1
        fi
    fi

    SCRIPTS_OK=1
    if [ ! -f "$HEALTHCHECK_SCRIPT" ]; then SCRIPTS_OK=0; fi
    if [ ! -f "$SUPERVISOR_SCRIPT" ]; then SCRIPTS_OK=0; fi
    if [ ! -f "$BACKUP_SCRIPT" ]; then SCRIPTS_OK=0; fi
    if [ ! -f "$RESTORE_SCRIPT" ]; then SCRIPTS_OK=0; fi
    if [ ! -f "$PITR_SCRIPT" ]; then SCRIPTS_OK=0; fi
    if [ ! -f "$SOAK_SCRIPT" ]; then SCRIPTS_OK=0; fi

    if [ ! -d "$BIN_DIR" ]; then
        add_prereq_missing "binary directory not found: $BIN_DIR"
    fi
    if [ "$POSTGRES_OK" -ne 1 ]; then
        add_prereq_missing "postgres binary missing or not executable: $POSTGRES_BIN"
    fi
    if [ "$INITDB_OK" -ne 1 ]; then
        add_prereq_missing "initdb binary missing or not executable: $INITDB_BIN"
    fi
    if [ "$PSQL_OK" -ne 1 ]; then
        add_prereq_missing "psql binary missing or not executable: $PSQL_BIN"
    fi
    if [ -z "$SHARE_DIR" ]; then
        add_prereq_missing "pgrust share tree not found (postgres.bki missing beside binary; set PGRUST_PGSHAREDIR)"
    fi
    if [ "$POSTGRES_OK" -eq 1 ] && [ "$INITDB_OK" -eq 1 ] && [ "$PGRUST_FLAVOR_OK" -ne 1 ]; then
        add_prereq_missing "postgres/initdb do not identify as pgrust (postgres: ${POSTGRES_VERSION_LINE:-?}; initdb: ${INITDB_VERSION_LINE:-?})"
    fi
    if [ "$SCRIPTS_OK" -ne 1 ]; then
        add_prereq_missing "one or more repository drill scripts are missing under $ROOT_DIR"
    fi
}

resolve_pg_tools() {
    local candidate_dir="" tool path version_line major
    if [ -n "$PG_BIN_OPT" ]; then
        candidate_dir="$PG_BIN_OPT"
    elif [ -n "$PG_BIN_FROM_ENV" ]; then
        candidate_dir="$PG_BIN_FROM_ENV"
    elif command -v initdb >/dev/null 2>&1; then
        candidate_dir=$(dirname "$(command -v initdb)")
    fi

    if [ -z "$candidate_dir" ]; then
        PG_TOOLS_REASON="official PostgreSQL 18 tools not found (set --pg-bin/PG_BIN or put PG18 initdb on PATH)"
        SELF_PITR_PG_TOOLS_REASON="$PG_TOOLS_REASON"
        return 0
    fi
    if [ ! -d "$candidate_dir" ]; then
        PG_TOOLS_REASON="official PostgreSQL 18 tools directory does not exist: $candidate_dir"
        SELF_PITR_PG_TOOLS_REASON="$PG_TOOLS_REASON"
        return 0
    fi
    PG_BIN_USE=$(cd "$candidate_dir" && pwd -P) || {
        PG_TOOLS_REASON="cannot resolve PostgreSQL tools directory: $candidate_dir"
        SELF_PITR_PG_TOOLS_REASON="$PG_TOOLS_REASON"
        return 0
    }

    # Narrow subset for experimental pgrust self-PITR: official PG18
    # pg_basebackup/pg_verifybackup/psql only (no native server needed).
    local self_tools_ok=1 self_reason="" self_path self_version self_major
    for tool in pg_basebackup pg_verifybackup psql; do
        self_path="$PG_BIN_USE/$tool"
        if [ ! -f "$self_path" ] || [ ! -x "$self_path" ]; then
            self_reason="missing official PostgreSQL 18 tool '$tool' in $PG_BIN_USE"
            self_tools_ok=0
            break
        fi
        self_version=$("$self_path" --version 2>&1 | head -n 1 || true)
        case "$self_version" in
            *pgrust*|*PGRUST*)
                self_reason="$tool at $self_path reports pgrust, not official PostgreSQL 18: $self_version"
                self_tools_ok=0
                break
                ;;
        esac
        self_major=$(printf '%s\n' "$self_version" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
        if [ "$self_major" != "18" ]; then
            self_reason="$tool at $self_path is not official PostgreSQL 18: $self_version"
            self_tools_ok=0
            break
        fi
    done
    if [ "$self_tools_ok" -eq 1 ]; then
        SELF_PITR_PG_TOOLS_OK=1
        SELF_PITR_PG_BIN="$PG_BIN_USE"
        SELF_PITR_PG_TOOLS_REASON=""
    else
        SELF_PITR_PG_TOOLS_OK=0
        SELF_PITR_PG_BIN=""
        SELF_PITR_PG_TOOLS_REASON="$self_reason"
    fi

    local full_bin_use="$PG_BIN_USE"
    for tool in pg_dump pg_restore initdb postgres psql; do
        path="$full_bin_use/$tool"
        if [ ! -f "$path" ] || [ ! -x "$path" ]; then
            PG_TOOLS_REASON="missing official PostgreSQL 18 tool '$tool' in $full_bin_use"
            PG_BIN_USE=""
            return 0
        fi
        version_line=$("$path" --version 2>&1 | head -n 1 || true)
        case "$version_line" in
            *pgrust*|*PGRUST*)
                PG_TOOLS_REASON="$tool at $path reports pgrust, not official PostgreSQL 18: $version_line"
                PG_BIN_USE=""
                return 0
                ;;
        esac
        major=$(printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
        if [ "$major" != "18" ]; then
            PG_TOOLS_REASON="$tool at $path is not official PostgreSQL 18: $version_line"
            PG_BIN_USE=""
            return 0
        fi
        if [ -z "$PG_VERSION_LINE" ] && [ "$tool" = "postgres" ]; then
            PG_VERSION_LINE="$version_line"
        fi
    done
    PG_TOOLS_OK=1
    PG_TOOLS_REASON=""
}

resolve_report_paths() {
    if [ -z "$REPORT_FILE" ]; then
        if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
            REPORT_FILE="$GITHUB_STEP_SUMMARY"
            REPORT_APPEND=1
        else
            REPORT_FILE="/tmp/pgrust-live-drills-report.md"
        fi
    fi
    if [ -z "$JSON_REPORT_FILE" ]; then
        if [ "$REPORT_APPEND" -eq 0 ]; then
            case "$REPORT_FILE" in
                *.md) JSON_REPORT_FILE="${REPORT_FILE%.md}.json" ;;
                *) JSON_REPORT_FILE="${REPORT_FILE}.json" ;;
            esac
        else
            JSON_REPORT_FILE="/tmp/pgrust-live-drills-report.json"
        fi
    fi
    if [ "$REPORT_FILE" = "$JSON_REPORT_FILE" ]; then
        usage_error "--report and --json-report must be different files"
    fi
    local report_dir json_dir
    report_dir=$(dirname "$REPORT_FILE")
    json_dir=$(dirname "$JSON_REPORT_FILE")
    if [ ! -d "$report_dir" ]; then
        mkdir -p -- "$report_dir" || die "cannot create report directory: $report_dir"
    fi
    if [ ! -d "$json_dir" ]; then
        mkdir -p -- "$json_dir" || die "cannot create report directory: $json_dir"
    fi
    if [ ! -w "$report_dir" ]; then
        die "report directory is not writable: $report_dir"
    fi
    if [ ! -w "$json_dir" ]; then
        die "report directory is not writable: $json_dir"
    fi
    if [ -e "$REPORT_FILE" ] && [ ! -w "$REPORT_FILE" ]; then
        die "report file exists and is not writable: $REPORT_FILE"
    fi
    if [ -e "$JSON_REPORT_FILE" ] && [ ! -w "$JSON_REPORT_FILE" ]; then
        die "JSON report file exists and is not writable: $JSON_REPORT_FILE"
    fi
}

choose_free_port() {
    local attempt=0 p=""
    while [ "$attempt" -lt 5 ]; do
        p=""
        if command -v python3 >/dev/null 2>&1; then
            p=$(python3 -c 'import socket; s=socket.socket(socket.AF_INET, socket.SOCK_STREAM); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()' 2>/dev/null || true)
            case "$p" in
                ''|*[!0-9]*) p="" ;;
            esac
        fi
        if [ -z "$p" ]; then
            p=$((20000 + (RANDOM % 40000)))
            if command -v lsof >/dev/null 2>&1; then
                if lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; then
                    p=""
                fi
            fi
        fi
        if [ -n "$p" ] && [ "$p" -ge 1024 ] && [ "$p" -le 65535 ] && [ "$p" -ne 5432 ]; then
            printf '%s\n' "$p"
            return 0
        fi
        attempt=$((attempt + 1))
    done
    return 1
}

choose_other_port() {
    local exclude1="$1" exclude2="$2" attempts=0 candidate=""
    while [ "$attempts" -lt 8 ]; do
        candidate=$(choose_free_port) || candidate=""
        if [ -n "$candidate" ] && [ "$candidate" != "5432" ] && \
                [ "$candidate" != "$PORT" ] && \
                [ "$candidate" != "$exclude1" ] && [ "$candidate" != "$exclude2" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
        attempts=$((attempts + 1))
    done
    return 1
}

wait_self_pitr_archive_file() {
    local archive="$1" segment="$2" pid="$3" log="$4" label="$5"
    local deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -f "$archive/$segment" ]; then
            return 0
        fi
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            tail -n 40 "$log" >&2 || true
            CURRENT_DETAIL="$label source exited before archiving WAL segment $segment"
            return 1
        fi
        sleep 0.25
    done
    return 1
}

print_config() {
    local modes_display pg_display share_display data_display socket_display port_display
    modes_display=$(modes_csv)
    if [ "$PG_TOOLS_OK" -eq 1 ]; then
        pg_display="$PG_BIN_USE"
    elif [ -n "$PG_TOOLS_REASON" ]; then
        pg_display="unavailable ($PG_TOOLS_REASON)"
    else
        pg_display="unavailable"
    fi
    share_display="${SHARE_DIR:-<not found>}"
    data_display="${DATA_DIR:-<mktemp>/data}"
    socket_display="${SOCKET_DIR:-<mktemp>/socket}"
    port_display="${PORT:-<dynamic>}"

    printf 'live-pgrust-drills.sh resolved configuration:\n'
    printf '  bin_dir=%s\n' "$BIN_DIR"
    printf '  postgres=%s\n' "$POSTGRES_BIN"
    printf '  initdb=%s\n' "$INITDB_BIN"
    printf '  psql=%s\n' "$PSQL_BIN"
    printf '  share_dir=%s\n' "$share_display"
    printf '  pg_bin=%s\n' "$pg_display"
    printf '  modes=%s\n' "$modes_display"
    printf '  timeout=%ss\n' "$TIMEOUT"
    printf '  port=%s\n' "$port_display"
    printf '  data_dir=%s\n' "$data_display"
    printf '  socket_dir=%s\n' "$socket_display"
    printf '  postgres_version=%s\n' "${POSTGRES_VERSION_LINE:-<unavailable>}"
    printf '  initdb_version=%s\n' "${INITDB_VERSION_LINE:-<unavailable>}"
    printf '  psql_version=%s\n' "${PSQL_VERSION_LINE:-<unavailable>}"
    printf '  official_pg18=%s\n' "${PG_VERSION_LINE:-<unavailable>}"
    if [ "$SELF_PITR_PG_TOOLS_OK" -eq 1 ]; then
        printf '  self_pitr_pg_tools=%s\n' "$SELF_PITR_PG_BIN"
    else
        printf '  self_pitr_pg_tools=unavailable (%s)\n' "${SELF_PITR_PG_TOOLS_REASON:-unavailable}"
    fi
    if [ "$PREREQ_OK" -eq 1 ]; then
        printf '  prerequisites=OK\n'
    else
        printf '  prerequisites=MISSING: %s\n' "$PREREQ_MISSING"
    fi
    printf '  report=%s\n' "$REPORT_FILE"
    printf '  json_report=%s\n' "$JSON_REPORT_FILE"
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------
json_escape() {
    printf '%s' "$1" | awk '
    BEGIN { ORS = ""; print "\"" }
    {
        if (NR > 1) print "\\n"
        gsub(/\\/, "\\\\")
        gsub(/"/, "\\\"")
        gsub(/\t/, "\\t")
        gsub(/\r/, "\\r")
        print
    }
    END { print "\"" }'
}

record_step() {
    local name="$1" status="$2" detail="$3" seconds="$4" logfile="$5"
    STEP_NAMES[STEP_COUNT]="$name"
    STEP_STATUSES[STEP_COUNT]="$status"
    STEP_DETAILS[STEP_COUNT]="$detail"
    STEP_SECONDS[STEP_COUNT]="$seconds"
    STEP_LOGS[STEP_COUNT]="$logfile"
    STEP_COUNT=$((STEP_COUNT + 1))
    LAST_STEP_STATUS="$status"
    printf '%s: [%s] %s (%ss) - %s\n' "$SCRIPT_NAME" "$status" "$name" "$seconds" "$detail"
}

capture_failure_tail() {
    local step_name="$1" logfile="$2" tail_text=""
    if [ -n "$logfile" ] && [ -f "$logfile" ]; then
        tail_text=$(tail -n 30 "$logfile" 2>/dev/null | tail -c 4000 || true)
    fi
    if [ -z "$tail_text" ]; then
        tail_text="(no log output captured)"
    fi
    FAIL_STEP_NAMES[FAIL_STEP_COUNT]="$step_name"
    FAIL_LOG_PATHS[FAIL_STEP_COUNT]="$logfile"
    FAIL_LOG_TAILS[FAIL_STEP_COUNT]="$tail_text"
    FAIL_STEP_COUNT=$((FAIL_STEP_COUNT + 1))
}

run_step() {
    local name="$1" fn="$2"
    local start end rc seconds logfile
    start=$(date +%s)
    logfile="$STEP_LOG_DIR/step-${STEP_COUNT}-${name}.log"
    : > "$logfile"
    CURRENT_DETAIL=""
    set +e
    "$fn" >"$logfile" 2>&1
    rc=$?
    set -e
    end=$(date +%s)
    seconds=$((end - start))
    if [ "$seconds" -lt 0 ]; then
        seconds=0
    fi
    if [ "$rc" -eq 0 ]; then
        if [ -z "$CURRENT_DETAIL" ]; then
            CURRENT_DETAIL="completed"
        fi
        record_step "$name" "PASS" "$CURRENT_DETAIL" "$seconds" "$logfile"
    elif [ "$rc" -eq 99 ]; then
        if [ -z "$CURRENT_DETAIL" ]; then
            CURRENT_DETAIL="skipped"
        fi
        record_step "$name" "SKIP" "$CURRENT_DETAIL" "$seconds" "$logfile"
    else
        if [ -z "$CURRENT_DETAIL" ]; then
            CURRENT_DETAIL="failed with exit status $rc"
        fi
        record_step "$name" "FAIL" "$CURRENT_DETAIL" "$seconds" "$logfile"
        capture_failure_tail "$name" "$logfile"
    fi
}

emit_markdown() {
    local overall="$1" finished_utc="$2" total_seconds="$3"
    local i=0 detail modes_display pg_display
    modes_display=$(modes_csv)
    if [ "$PG_TOOLS_OK" -eq 1 ]; then
        pg_display="$PG_BIN_USE ($PG_VERSION_LINE)"
    else
        pg_display="unavailable ($PG_TOOLS_REASON)"
    fi
    printf '### Live pgrust verification drills\n\n'
    printf -- '- Overall: **%s** (%s pass, %s fail, %s skip)\n' "$overall" "$REPORT_PASS_COUNT" "$REPORT_FAIL_COUNT" "$REPORT_SKIP_COUNT"
    printf -- '- Started: %s\n' "$STARTED_AT"
    printf -- '- Finished: %s\n' "$finished_utc"
    printf -- '- Duration: %ss\n' "$total_seconds"
    if [ "$DRY_RUN" -eq 1 ]; then
        printf -- '- Mode: dry-run (no server started, no temporary cluster created)\n'
    else
        printf -- '- Mode: live disposable cluster (unix socket only, port %s)\n' "${PORT:-?}"
    fi
    printf -- "- Resolved bin dir: \`%s\`\n" "$BIN_DIR"
    printf -- "- Binaries: postgres=\`%s\`; initdb=\`%s\`; psql=\`%s\`; share=\`%s\`\n" "$POSTGRES_BIN" "$INITDB_BIN" "$PSQL_BIN" "${SHARE_DIR:-<not found>}"
    printf -- "- Official PG18 tools: \`%s\`\n" "$pg_display"
    printf -- "- Self-PITR PG18 tools (pg_basebackup/pg_verifybackup/psql): \`%s\`\n" \
        "$(if [ "$SELF_PITR_PG_TOOLS_OK" -eq 1 ]; then printf '%s' "$SELF_PITR_PG_BIN"; else printf 'unavailable (%s)' "${SELF_PITR_PG_TOOLS_REASON:-unavailable}"; fi)"
    printf -- "- Modes: \`%s\`; timeout=%ss\n" "$modes_display" "$TIMEOUT"
    printf -- "- Versions: postgres=\`%s\`; initdb=\`%s\`; psql=\`%s\`; server=\`%s\`\n" \
        "${POSTGRES_VERSION_LINE:-<unavailable>}" "${INITDB_VERSION_LINE:-<unavailable>}" \
        "${PSQL_VERSION_LINE:-<unavailable>}" "${SERVER_VERSION_LINE:-<not started>}"
    printf -- '- Scope: disposable live smoke only; does not cover replication/failover, long soak, crash-injection, upgrade, or production hardening. pgrust remains v0.4-beta and is not recommended for production use.\n'
    printf '\n| Step | Status | Seconds | Detail |\n|---|---|---|---|\n'
    while [ "$i" -lt "$STEP_COUNT" ]; do
        detail=$(printf '%s' "${STEP_DETAILS[$i]:-}" | tr '\r\n|' '   ')
        printf '| %s | %s | %s | %s |\n' \
            "${STEP_NAMES[$i]:-}" "${STEP_STATUSES[$i]:-}" "${STEP_SECONDS[$i]:-0}" "$detail"
        i=$((i + 1))
    done
    printf '\n'
    if [ "$FAIL_STEP_COUNT" -gt 0 ]; then
        printf '#### Failure log tails\n\n'
        i=0
        while [ "$i" -lt "$FAIL_STEP_COUNT" ]; do
            printf '##### %s\n\n' "${FAIL_STEP_NAMES[$i]:-unknown}"
            printf "Log: \`%s\`\n\n" "${FAIL_LOG_PATHS[$i]:-<none>}"
            printf '%s\n' "${FAIL_LOG_TAILS[$i]:-}" | sed 's/^/    /'
            printf '\n'
            i=$((i + 1))
        done
    fi
}

emit_json() {
    local overall="$1" finished_utc="$2" total_seconds="$3"
    local i=0 sep mode_sep
    printf '{\n'
    printf '  "schema_version": 1,\n'
    printf '  "kind": "live-pgrust-drills",\n'
    printf '  "status": %s,\n' "$(json_escape "$overall")"
    printf '  "started_at_utc": %s,\n' "$(json_escape "$STARTED_AT")"
    printf '  "finished_at_utc": %s,\n' "$(json_escape "$finished_utc")"
    printf '  "duration_seconds": %s,\n' "$total_seconds"
    printf '  "dry_run": %s,\n' "$(if [ "$DRY_RUN" -eq 1 ]; then printf true; else printf false; fi)"
    printf '  "pass": %s,\n' "$REPORT_PASS_COUNT"
    printf '  "fail": %s,\n' "$REPORT_FAIL_COUNT"
    printf '  "skip": %s,\n' "$REPORT_SKIP_COUNT"
    printf '  "resolved_bin_dir": %s,\n' "$(json_escape "$BIN_DIR")"
    printf '  "resolved": {\n'
    printf '    "postgres": %s,\n' "$(json_escape "$POSTGRES_BIN")"
    printf '    "initdb": %s,\n' "$(json_escape "$INITDB_BIN")"
    printf '    "psql": %s,\n' "$(json_escape "$PSQL_BIN")"
    printf '    "share_dir": %s,\n' "$(json_escape "$SHARE_DIR")"
    printf '    "pg_bin": %s,\n' "$(json_escape "$PG_BIN_USE")"
    printf '    "pg_tools_ok": %s,\n' "$(if [ "$PG_TOOLS_OK" -eq 1 ]; then printf true; else printf false; fi)"
    printf '    "pg_tools_reason": %s,\n' "$(json_escape "$PG_TOOLS_REASON")"
    printf '    "self_pitr_pg_bin": %s,\n' "$(json_escape "$SELF_PITR_PG_BIN")"
    printf '    "self_pitr_pg_tools_ok": %s,\n' "$(if [ "$SELF_PITR_PG_TOOLS_OK" -eq 1 ]; then printf true; else printf false; fi)"
    printf '    "self_pitr_pg_tools_reason": %s,\n' "$(json_escape "$SELF_PITR_PG_TOOLS_REASON")"
    printf '    "port": %s,\n' "${PORT:-0}"
    printf '    "timeout_seconds": %s,\n' "$TIMEOUT"
    printf '    "modes": ['
    mode_sep=""
    i=0
    while [ "$i" -lt "$MODE_COUNT" ]; do
        printf '%s%s' "$mode_sep" "$(json_escape "${MODES[$i]}")"
        mode_sep=", "
        i=$((i + 1))
    done
    printf ']\n'
    printf '  },\n'
    printf '  "versions": {\n'
    printf '    "postgres": %s,\n' "$(json_escape "$POSTGRES_VERSION_LINE")"
    printf '    "initdb": %s,\n' "$(json_escape "$INITDB_VERSION_LINE")"
    printf '    "psql": %s,\n' "$(json_escape "$PSQL_VERSION_LINE")"
    printf '    "official_postgres": %s,\n' "$(json_escape "$PG_VERSION_LINE")"
    printf '    "server": %s\n' "$(json_escape "$SERVER_VERSION_LINE")"
    printf '  },\n'
    printf '  "steps": [\n'
    i=0
    while [ "$i" -lt "$STEP_COUNT" ]; do
        sep=","
        if [ "$i" -eq $((STEP_COUNT - 1)) ]; then
            sep=""
        fi
        printf '    {"name": %s, "status": %s, "seconds": %s, "detail": %s, "log": %s}%s\n' \
            "$(json_escape "${STEP_NAMES[$i]:-}")" \
            "$(json_escape "${STEP_STATUSES[$i]:-}")" \
            "${STEP_SECONDS[$i]:-0}" \
            "$(json_escape "${STEP_DETAILS[$i]:-}")" \
            "$(json_escape "${STEP_LOGS[$i]:-}")" "$sep"
        i=$((i + 1))
    done
    printf '  ],\n'
    printf '  "failure_log_tails": [\n'
    i=0
    while [ "$i" -lt "$FAIL_STEP_COUNT" ]; do
        sep=","
        if [ "$i" -eq $((FAIL_STEP_COUNT - 1)) ]; then
            sep=""
        fi
        printf '    {"step": %s, "log": %s, "tail": %s}%s\n' \
            "$(json_escape "${FAIL_STEP_NAMES[$i]:-}")" \
            "$(json_escape "${FAIL_LOG_PATHS[$i]:-}")" \
            "$(json_escape "${FAIL_LOG_TAILS[$i]:-}")" "$sep"
        i=$((i + 1))
    done
    printf '  ]\n'
    printf '}\n'
}

write_reports() {
    local overall finished_utc total_seconds i status
    local pass_count=0 fail_count=0 skip_count=0
    i=0
    while [ "$i" -lt "$STEP_COUNT" ]; do
        status="${STEP_STATUSES[$i]:-}"
        case "$status" in
            PASS) pass_count=$((pass_count + 1)) ;;
            SKIP) skip_count=$((skip_count + 1)) ;;
            *) fail_count=$((fail_count + 1)) ;;
        esac
        i=$((i + 1))
    done
    if [ "$DRY_RUN" -eq 1 ]; then
        overall="DRY_RUN"
    elif [ "$fail_count" -gt 0 ]; then
        overall="FAIL"
    elif [ "$skip_count" -gt 0 ]; then
        overall="PASS_WITH_SKIPS"
    else
        overall="PASS"
    fi
    REPORT_PASS_COUNT="$pass_count"
    REPORT_FAIL_COUNT="$fail_count"
    REPORT_SKIP_COUNT="$skip_count"
    finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    total_seconds=$(( $(date +%s) - START_EPOCH ))
    if [ "$total_seconds" -lt 0 ]; then
        total_seconds=0
    fi

    if [ "$REPORT_APPEND" -eq 1 ]; then
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >>"$REPORT_FILE" || return 1
    else
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >"$REPORT_FILE" || return 1
        chmod 0644 "$REPORT_FILE" 2>/dev/null || true
    fi
    emit_json "$overall" "$finished_utc" "$total_seconds" >"$JSON_REPORT_FILE" || return 1
    chmod 0644 "$JSON_REPORT_FILE" 2>/dev/null || true
    REPORTS_WRITTEN=1
    info "report: $REPORT_FILE"
    info "JSON report: $JSON_REPORT_FILE"
    return 0
}

# ---------------------------------------------------------------------------
# Cleanup and server lifecycle
# ---------------------------------------------------------------------------
stop_server() {
    local pid="${SERVER_PID:-}" i=0
    SERVER_PID=""
    if [ -z "$pid" ]; then
        return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -INT "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            i=0
            while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 25 ]; do
                sleep 0.2
                i=$((i + 1))
            done
        fi
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    wait "$pid" 2>/dev/null || true
}

stop_pitr_server() {
    local pid="${PITR_SERVER_PID:-}" i=0
    PITR_SERVER_PID=""
    if [ -z "$pid" ]; then
        return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -INT "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            i=0
            while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 25 ]; do
                sleep 0.2
                i=$((i + 1))
            done
        fi
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    wait "$pid" 2>/dev/null || true
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_pitr_server
    stop_server
    if [ "$REPORTS_READY" -eq 1 ] && [ "$REPORTS_WRITTEN" -eq 0 ]; then
        CURRENT_DETAIL="unexpected exit status $status before reports were written"
        record_step "harness_aborted" "FAIL" "$CURRENT_DETAIL" 0 ""
        write_reports >/dev/null 2>&1 || true
    fi
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            printf '%s: keeping run directory: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        else
            rm -rf -- "$RUN_DIR"
        fi
    fi
    if [ -n "${SOCKET_DIR:-}" ] && [ -d "$SOCKET_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            printf '%s: keeping socket directory: %s\n' "$SCRIPT_NAME" "$SOCKET_DIR" >&2
        else
            rm -rf -- "$SOCKET_DIR"
        fi
    fi
    exit "$status"
}

# ---------------------------------------------------------------------------
# SQL and readiness helpers
# ---------------------------------------------------------------------------
psql_exec() {
    local db="$1" rc=0
    shift
    PSQL_OUT=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
        -h "$SOCKET_DIR" -p "$PORT" -U postgres -d "$db" "$@" 2>&1) || rc=$?
    return "$rc"
}

psql_scalar() {
    local db="$1" sql="$2" rc=0
    PSQL_OUT=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t -v ON_ERROR_STOP=1 \
        -h "$SOCKET_DIR" -p "$PORT" -U postgres -d "$db" -c "$sql" 2>&1) || rc=$?
    return "$rc"
}

check_true() {
    local db="$1" sql="$2" label="$3" norm=""
    if ! psql_scalar "$db" "$sql"; then
        CURRENT_DETAIL="$label: query failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    norm=$(printf '%s' "$PSQL_OUT" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$norm" in
        t|true|1) return 0 ;;
        *)
            CURRENT_DETAIL="$label: expected true, got '$(one_line "$PSQL_OUT")'"
            return 1
            ;;
    esac
}

wait_for_ready_on() {
    local sock="$1" port="$2" pid="$3" log="$4" label="$5"
    local deadline out
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null || true
            tail -n 40 "$log" >&2 || true
            CURRENT_DETAIL="$label server exited before becoming ready (log: $log)"
            return 1
        fi
        out=$(PGCONNECT_TIMEOUT=2 "$PSQL_BIN" -X -q -A -t -h "$sock" -p "$port" \
            -U postgres -d postgres -c "SELECT 1" 2>/dev/null || true)
        if [ "$(printf '%s' "$out" | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 40 "$log" >&2 || true
            CURRENT_DETAIL="$label server not ready within ${TIMEOUT}s (log: $log)"
            return 1
        fi
        sleep 0.2
    done
}

run_pgrust_initdb() {
    local data_dir="$1" log="$2" rc=0
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$INITDB_BIN" -D "$data_dir" --no-locale --encoding UTF8 -U postgres -A trust
    ) >"$log" 2>&1 || rc=$?
    return "$rc"
}

# ---------------------------------------------------------------------------
# Step functions (each returns 0 PASS, 99 SKIP, other FAIL)
# ---------------------------------------------------------------------------
step_prerequisites() {
    if [ "$PREREQ_OK" -ne 1 ]; then
        CURRENT_DETAIL="prerequisites failed: $PREREQ_MISSING"
        return 1
    fi
    CURRENT_DETAIL="postgres=${POSTGRES_VERSION_LINE}; initdb=${INITDB_VERSION_LINE}; psql=${PSQL_VERSION_LINE}; share=$SHARE_DIR; timezone=$(if [ -d "$SHARE_DIR/timezone" ]; then printf yes; else printf no; fi)"
    return 0
}

step_initdb() {
    DATA_DIR="$RUN_DIR/data"
    mkdir -p "$DATA_DIR"
    if ! run_pgrust_initdb "$DATA_DIR" "$STEP_LOG_DIR/initdb.log"; then
        tail -n 40 "$STEP_LOG_DIR/initdb.log" >&2 || true
        CURRENT_DETAIL="pgrust initdb failed (log: $STEP_LOG_DIR/initdb.log)"
        return 1
    fi
    if [ ! -f "$DATA_DIR/PG_VERSION" ]; then
        CURRENT_DETAIL="pgrust initdb exited 0 but $DATA_DIR/PG_VERSION is missing"
        return 1
    fi
    CURRENT_DETAIL="initialized disposable cluster at $DATA_DIR (initdb --no-locale --encoding UTF8 -U postgres -A trust)"
    return 0
}

step_server_start() {
    DATA_DIR="$RUN_DIR/data"
    SERVER_LOG="$STEP_LOG_DIR/server.log"
    PID_FILE="$RUN_DIR/server.pid"
    : > "$SERVER_LOG"
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$POSTGRES_BIN" -D "$DATA_DIR" -k "$SOCKET_DIR" -p "$PORT" \
            -c "listen_addresses=" \
            -c "io_method=sync" \
            -c "max_stack_depth=60000" \
            -c "shared_buffers=16MB"
    ) >>"$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    printf '%s\n' "$SERVER_PID" > "$PID_FILE"
    if ! wait_for_ready_on "$SOCKET_DIR" "$PORT" "$SERVER_PID" "$SERVER_LOG" "primary"; then
        return 1
    fi
    CURRENT_DETAIL="server ready pid=$SERVER_PID socket=$SOCKET_DIR port=$PORT (listen_addresses='', io_method=sync, max_stack_depth=60000, shared_buffers=16MB)"
    return 0
}

step_core_version() {
    if ! psql_scalar postgres "SELECT version()"; then
        CURRENT_DETAIL="SELECT version() failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    SERVER_VERSION_LINE=$(first_line "$PSQL_OUT")
    case "$SERVER_VERSION_LINE" in
        *pgrust*|*PGRUST*) ;;
        *)
            CURRENT_DETAIL="server does not identify as pgrust: $SERVER_VERSION_LINE"
            return 1
            ;;
    esac
    if ! psql_scalar postgres "SHOW server_encoding"; then
        CURRENT_DETAIL="SHOW server_encoding failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    local enc
    enc=$(printf '%s' "$PSQL_OUT" | tr -d '[:space:]')
    if [ "$enc" != "UTF8" ]; then
        CURRENT_DETAIL="server_encoding expected UTF8, got '$enc'"
        return 1
    fi
    CURRENT_DETAIL="version=$SERVER_VERSION_LINE; server_encoding=UTF8"
    return 0
}

step_core_dml() {
    local db="pgrust_live_smoke"
    local sqlfile="$RUN_DIR/sql/core_dml.sql"
    if ! psql_exec postgres -c "CREATE DATABASE $db"; then
        CURRENT_DETAIL="CREATE DATABASE $db failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    cat > "$sqlfile" <<'SQL'
CREATE TABLE smoke_items (
    id integer PRIMARY KEY,
    name text NOT NULL,
    amount numeric(10,2),
    active boolean,
    created_at timestamp
);
INSERT INTO smoke_items (id, name, amount, active, created_at) VALUES
    (1, 'alpha', 10.50, true, '2026-01-01 12:00:00'),
    (2, 'café 日本語', 20.25, false, '2026-01-02 12:00:00'),
    (3, 'naïve 🚀', NULL, true, '2026-01-03 12:00:00');
SQL
    if ! psql_exec "$db" -f "$sqlfile"; then
        CURRENT_DETAIL="core table create/insert failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 3 FROM smoke_items;" "initial row count" || return 1
    check_true "$db" "SELECT name = 'café 日本語' FROM smoke_items WHERE id = 2;" "UTF8 text round-trip" || return 1
    check_true "$db" "SELECT amount IS NULL FROM smoke_items WHERE id = 3;" "NULL value" || return 1
    if ! psql_exec "$db" -c "UPDATE smoke_items SET amount = 21.25 WHERE id = 2"; then
        CURRENT_DETAIL="core UPDATE failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT amount = 21.25 FROM smoke_items WHERE id = 2;" "UPDATE visibility" || return 1
    if ! psql_exec "$db" -c "DELETE FROM smoke_items WHERE id = 3"; then
        CURRENT_DETAIL="core DELETE failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 2 FROM smoke_items;" "DELETE row count" || return 1
    CURRENT_DETAIL="database/table create, insert/select/update/delete, NULL and UTF8 text checks passed"
    return 0
}

step_core_transaction() {
    local db="pgrust_live_smoke"
    local sqlfile="$RUN_DIR/sql/core_transaction.sql"
    cat > "$sqlfile" <<'SQL'
BEGIN;
INSERT INTO smoke_items (id, name, amount, active, created_at)
    VALUES (4, 'rolled-back', 99.99, true, '2026-01-04 00:00:00');
UPDATE smoke_items SET name = 'changed' WHERE id = 1;
ROLLBACK;
SQL
    if ! psql_exec "$db" -f "$sqlfile"; then
        CURRENT_DETAIL="transaction rollback SQL failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 2 FROM smoke_items;" "rollback row count" || return 1
    check_true "$db" "SELECT name = 'alpha' FROM smoke_items WHERE id = 1;" "rollback UPDATE undone" || return 1
    CURRENT_DETAIL="BEGIN/INSERT/UPDATE/ROLLBACK left row count and values unchanged"
    return 0
}

step_core_types() {
    local db="pgrust_live_smoke"
    if ! psql_exec "$db" -c "CREATE TABLE smoke_tags (item_id integer NOT NULL, tag text NOT NULL); INSERT INTO smoke_tags (item_id, tag) VALUES (1, 'x'), (1, 'y'), (2, 'x');"; then
        CURRENT_DETAIL="create/insert smoke_tags failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 3 FROM smoke_items s JOIN smoke_tags t ON t.item_id = s.id;" "join row count" || return 1
    check_true "$db" "SELECT count(*) = 2 AND sum(amount) = 31.75 AND min(amount) = 10.50 AND max(amount) = 21.25 FROM smoke_items;" "aggregates" || return 1
    check_true "$db" "SELECT string_agg(id::text, ',' ORDER BY amount DESC) = '2,1' FROM smoke_items;" "sort order" || return 1
    CURRENT_DETAIL="basic types, aggregates, join and sort assertions passed"
    return 0
}

step_core_encoding_gate() {
    local rc=0 lc=""
    psql_exec postgres -c "CREATE DATABASE pgrust_live_bad ENCODING 'SQL_ASCII';"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        CURRENT_DETAIL="CREATE DATABASE ... ENCODING 'SQL_ASCII' unexpectedly succeeded (UTF8-only gate not enforced)"
        return 1
    fi
    lc=$(printf '%s' "$PSQL_OUT" | tr '[:upper:]' '[:lower:]')
    if grep -E -q 'server encoding|sql_ascii|utf8|not supported' <<< "$lc"; then
        CURRENT_DETAIL="SQL_ASCII database rejected as expected: $(one_line "$PSQL_OUT")"
        return 0
    fi
    CURRENT_DETAIL="SQL_ASCII database creation failed with unexpected error: $(one_line "$PSQL_OUT")"
    return 1
}

step_columnar() {
    local db="pgrust_live_columnar" rc=0 lc=""
    if ! psql_exec postgres -c "CREATE DATABASE $db"; then
        CURRENT_DETAIL="CREATE DATABASE $db failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    psql_exec "$db" -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        lc=$(printf '%s' "$PSQL_OUT" | tr '[:upper:]' '[:lower:]')
        if grep -E -q 'not supported|does not exist|unknown access method|not available|0a000' <<< "$lc"; then
            CURRENT_DETAIL="pgrcolumnar unavailable: $(one_line "$PSQL_OUT")"
            return 99
        fi
        CURRENT_DETAIL="CREATE ACCESS METHOD pgrcolumnar failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    if ! psql_exec "$db" -c "CREATE TABLE events (id bigint, kind text, val double precision, at timestamp) USING pgrcolumnar;"; then
        CURRENT_DETAIL="CREATE TABLE ... USING pgrcolumnar failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    if ! psql_exec "$db" -c "INSERT INTO events VALUES (1, 'alpha', 1.5, '2026-01-01 00:00:00'), (2, 'beta', 2.5, '2026-01-02 00:00:00'), (3, 'gamma', 3.5, '2026-01-03 00:00:00');"; then
        CURRENT_DETAIL="columnar INSERT failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 3 AND sum(val) = 7.5 FROM events;" "columnar initial select" || return 1
    if ! psql_exec "$db" -c "UPDATE events SET val = val + 10 WHERE id = 2;"; then
        CURRENT_DETAIL="columnar UPDATE failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT val = 12.5 FROM events WHERE id = 2;" "columnar UPDATE visibility" || return 1
    if ! psql_exec "$db" -c "DELETE FROM events WHERE id = 3;"; then
        CURRENT_DETAIL="columnar DELETE failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    check_true "$db" "SELECT count(*) = 2 AND sum(val) = 14.0 FROM events;" "columnar final select" || return 1
    CURRENT_DETAIL="pgrcolumnar registered; insert/select/update/delete verified (final 2 rows, sum 14.0)"
    return 0
}

step_health() {
    local out="" rc=0 status=""
    out=$(bash "$HEALTHCHECK_SCRIPT" \
        --socket-dir "$SOCKET_DIR" --port "$PORT" --user postgres --database postgres \
        --psql "$PSQL_BIN" --data-dir "$DATA_DIR" --pid-file "$PID_FILE" \
        --disk-warn 99 --disk-crit 100 --json 2>&1) || rc=$?
    printf '%s\n' "$out"
    status=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*"status": "\([^"]*\)".*/\1/p' | head -n 1)
    if [ "$rc" -eq 0 ] && [ "$status" = "healthy" ]; then
        CURRENT_DETAIL="healthcheck.sh status=healthy exit=0 (JSON; process/socket/SQL/data-dir/disk checks)"
        return 0
    fi
    CURRENT_DETAIL="healthcheck.sh failed: exit=$rc status=${status:-unknown} output=$(one_line "$out")"
    return 1
}

step_supervisor() {
    local out="" rc=0
    out=$(RUST_MIN_STACK=33554432 PGRUST_PGSHAREDIR="${SHARE_DIR:-}" bash "$SUPERVISOR_SCRIPT" --check \
        --bin "$POSTGRES_BIN" --data-dir "$DATA_DIR" --socket-dir "$SOCKET_DIR" \
        --log-dir "$RUN_DIR/supervisor-logs" --artifact-dir "$RUN_DIR/supervisor-crash" \
        --pid-file "$RUN_DIR/supervisor.pid" 2>&1) || rc=$?
    printf '%s\n' "$out"
    if [ "$rc" -eq 0 ] && grep -q '^check: OK$' <<< "$out"; then
        CURRENT_DETAIL="pgrust-supervisor.sh --check OK (binary/share/data-dir/stack config validated; no supervised crash/restart drill)"
        return 0
    fi
    CURRENT_DETAIL="pgrust-supervisor.sh --check failed: exit=$rc output=$(one_line "$out")"
    return 1
}

step_backup_restore() {
    local db="pgrust_live_backup"
    local backup_dir="$RUN_DIR/backups"
    local backup_log="$RUN_DIR/logs/backup_logical.log"
    local restore_log="$RUN_DIR/logs/restore_drill.log"
    local dump="" base="" bytes="" rc=0 candidate="" attempts=0

    if [ "$PG_TOOLS_OK" -ne 1 ]; then
        CURRENT_DETAIL="official PostgreSQL 18 tools unavailable: $PG_TOOLS_REASON"
        return 99
    fi
    if ! psql_exec postgres -c "CREATE DATABASE $db"; then
        CURRENT_DETAIL="CREATE DATABASE $db failed: $(one_line "$PSQL_OUT")"
        return 1
    fi
    if ! psql_exec "$db" -c "CREATE TABLE public.drill_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.drill_items (id, note, val) VALUES (1, 'alpha', 10), (2, 'café 日本語', 20), (3, 'gamma', 30); CREATE TABLE public.drill_marker (tag text); INSERT INTO public.drill_marker (tag) VALUES ('live-pgrust-backup-restore');"; then
        CURRENT_DETAIL="seed backup database failed: $(one_line "$PSQL_OUT")"
        return 1
    fi

    mkdir -p "$backup_dir"
    bash "$BACKUP_SCRIPT" --pg-bin "$PG_BIN_USE" --host "$SOCKET_DIR" --port "$PORT" \
        --user postgres --db "$db" --output-dir "$backup_dir" >"$backup_log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 40 "$backup_log" >&2 || true
        CURRENT_DETAIL="backup_logical.sh failed (rc=$rc; log: $backup_log)"
        return 1
    fi
    dump=$(find "$backup_dir" -maxdepth 1 -type f -name '*.dump' -print | head -n 1)
    if [ -z "$dump" ] || [ ! -s "$dump" ]; then
        CURRENT_DETAIL="backup_logical.sh did not create a non-empty .dump in $backup_dir"
        return 1
    fi
    if [ ! -s "$dump.sha256" ] || [ ! -s "$dump.meta" ]; then
        CURRENT_DETAIL="backup_logical.sh did not create .sha256 and .meta sidecars for $dump"
        return 1
    fi
    if ! grep -q '^format=pgrust-backup-metadata-v1$' "$dump.meta"; then
        CURRENT_DETAIL="backup metadata format marker missing in $dump.meta"
        return 1
    fi
    if ! grep -q '^server_version_num=18' "$dump.meta"; then
        CURRENT_DETAIL="backup metadata does not record PostgreSQL 18 server_version_num in $dump.meta"
        return 1
    fi
    base=$(basename "$dump")
    if command -v sha256sum >/dev/null 2>&1; then
        if ! ( cd "$backup_dir" && sha256sum -c "$base.sha256" ) >/dev/null 2>&1; then
            CURRENT_DETAIL="backup sha256 verification failed for $base"
            return 1
        fi
    elif command -v shasum >/dev/null 2>&1; then
        if ! ( cd "$backup_dir" && shasum -a 256 -c "$base.sha256" ) >/dev/null 2>&1; then
            CURRENT_DETAIL="backup sha256 verification failed for $base"
            return 1
        fi
    else
        CURRENT_DETAIL="neither sha256sum nor shasum is available to verify $base.sha256"
        return 1
    fi
    bytes=$(wc -c < "$dump" | tr -d '[:space:]')

    while [ "$attempts" -lt 8 ]; do
        candidate=$(choose_free_port) || candidate=""
        if [ -n "$candidate" ] && [ "$candidate" != "$PORT" ] && [ "$candidate" != "5432" ]; then
            RESTORE_PORT="$candidate"
            break
        fi
        attempts=$((attempts + 1))
    done
    if [ -z "$RESTORE_PORT" ]; then
        CURRENT_DETAIL="could not choose a free port for restore_drill.sh"
        return 1
    fi

    rc=0
    bash "$RESTORE_SCRIPT" --mode local --pg-bin "$PG_BIN_USE" \
        --dump "$dump" --checksum-file "$dump.sha256" --require-checksum \
        --port "$RESTORE_PORT" --target-db restore_drill --timeout "$TIMEOUT" \
        --table public.drill_items --expect-rows public.drill_items=3 \
        --table public.drill_marker --expect-rows public.drill_marker=1 \
        --verify-sql "SELECT count(*) = 3 FROM public.drill_items" \
        --verify-sql "SELECT count(*) = 1 FROM public.drill_items WHERE note = 'café 日本語'" \
        --verify-sql "SELECT count(*) = 1 FROM public.drill_marker WHERE tag = 'live-pgrust-backup-restore'" \
        >"$restore_log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 60 "$restore_log" >&2 || true
        CURRENT_DETAIL="restore_drill.sh failed (rc=$rc; log: $restore_log)"
        return 1
    fi
    if ! grep -q 'RESTORE_DRILL_OK' "$restore_log"; then
        tail -n 60 "$restore_log" >&2 || true
        CURRENT_DETAIL="restore_drill.sh log is missing RESTORE_DRILL_OK marker"
        return 1
    fi
    CURRENT_DETAIL="backup=$base bytes=$bytes sha256 OK; restore_drill RESTORE_DRILL_OK; drill_items rows=3 (incl UTF8 note) and drill_marker verified"
    return 0
}

step_pitr() {
    local gate_rc=0 gate_out=""
    if [ "$EXPERIMENTAL_PGRUST_PITR" -ne 1 ]; then
        gate_out=$(bash "$PITR_SCRIPT" --source-flavor pgrust \
            --wal-archive "$RUN_DIR/pitr-no-archive" --target-time now --switch-wal 2>&1) || gate_rc=$?
        if [ "$gate_rc" -ne 3 ]; then
            CURRENT_DETAIL="pitr_drill.sh pgrust gate expected exit 3, got $gate_rc: $(one_line "$gate_out")"
            return 1
        fi
        CURRENT_DETAIL="pgrust PITR path gated by pitr_drill.sh (exit 3); not executed; pass --experimental-pgrust-pitr to attempt experimental cross-check (not production evidence)"
        return 99
    fi
    if [ "$PG_TOOLS_OK" -ne 1 ]; then
        CURRENT_DETAIL="experimental pgrust PITR skipped: official PostgreSQL 18 tools unavailable: $PG_TOOLS_REASON"
        return 99
    fi

    local pitr_dir="$RUN_DIR/pitr"
    local pitr_data="$pitr_dir/data"
    local pitr_sock="$RUN_DIR/pitr-socket"
    local pitr_archive="$pitr_dir/wal-archive"
    local pitr_initdb_log="$RUN_DIR/logs/pitr-initdb.log"
    local pitr_source_log="$RUN_DIR/logs/pitr-source.log"
    local pitr_drill_log="$RUN_DIR/logs/pitr_drill.log"
    local pitr_port="" pitr_target_port="" candidate="" attempts=0 rc=0 out="" deadline=""

    mkdir -p "$pitr_data" "$pitr_sock" "$pitr_archive"
    if ! run_pgrust_initdb "$pitr_data" "$pitr_initdb_log"; then
        tail -n 40 "$pitr_initdb_log" >&2 || true
        CURRENT_DETAIL="experimental PITR source initdb failed (log: $pitr_initdb_log)"
        return 1
    fi
    while [ "$attempts" -lt 8 ]; do
        candidate=$(choose_free_port) || candidate=""
        if [ -n "$candidate" ] && [ "$candidate" != "$PORT" ] && [ "$candidate" != "${RESTORE_PORT:-}" ] && [ "$candidate" != "5432" ]; then
            pitr_port="$candidate"
            break
        fi
        attempts=$((attempts + 1))
    done
    if [ -z "$pitr_port" ]; then
        CURRENT_DETAIL="could not choose a free port for experimental PITR source"
        return 1
    fi
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$POSTGRES_BIN" -D "$pitr_data" -k "$pitr_sock" -p "$pitr_port" \
            -c "listen_addresses=" \
            -c "io_method=sync" \
            -c "max_stack_depth=60000" \
            -c "shared_buffers=16MB" \
            -c "wal_level=logical" \
            -c "archive_mode=on" \
            -c "archive_command=cp %p '$pitr_archive/%f'" \
            -c "max_wal_senders=10" \
            -c "max_replication_slots=10"
    ) >>"$pitr_source_log" 2>&1 &
    PITR_SERVER_PID=$!
    if ! wait_for_ready_on "$pitr_sock" "$pitr_port" "$PITR_SERVER_PID" "$pitr_source_log" "PITR source"; then
        stop_pitr_server
        return 1
    fi

    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$pitr_sock" -p "$pitr_port" -U postgres -d postgres \
            -c "CREATE TABLE public.pitr_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.pitr_items (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', 30); SELECT pg_switch_wal();" 2>&1); then
        tail -n 40 "$pitr_source_log" >&2 || true
        stop_pitr_server
        CURRENT_DETAIL="experimental PITR source seed/switch_wal failed: $(one_line "$out")"
        return 1
    fi
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -n "$(find "$pitr_archive" -maxdepth 1 -type f -name '0000000*' -print -quit 2>/dev/null)" ]; then
            break
        fi
        if ! kill -0 "$PITR_SERVER_PID" 2>/dev/null; then
            tail -n 40 "$pitr_source_log" >&2 || true
            stop_pitr_server
            CURRENT_DETAIL="experimental PITR source exited before archiving WAL"
            return 1
        fi
        sleep 0.25
    done
    if [ -z "$(find "$pitr_archive" -maxdepth 1 -type f -name '0000000*' -print -quit 2>/dev/null)" ]; then
        tail -n 40 "$pitr_source_log" >&2 || true
        stop_pitr_server
        CURRENT_DETAIL="experimental PITR source did not archive a WAL segment within ${TIMEOUT}s"
        return 1
    fi

    attempts=0
    while [ "$attempts" -lt 8 ]; do
        candidate=$(choose_free_port) || candidate=""
        if [ -n "$candidate" ] && [ "$candidate" != "$PORT" ] && [ "$candidate" != "$pitr_port" ] && [ "$candidate" != "${RESTORE_PORT:-}" ] && [ "$candidate" != "5432" ]; then
            pitr_target_port="$candidate"
            break
        fi
        attempts=$((attempts + 1))
    done
    if [ -z "$pitr_target_port" ]; then
        stop_pitr_server
        CURRENT_DETAIL="could not choose a free port for experimental PITR restore target"
        return 1
    fi

    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$PG_BIN_USE" \
        --source-host "$pitr_sock" --source-port "$pitr_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --experimental-pgrust \
        --wal-archive "$pitr_archive" \
        --after-backup-sql "INSERT INTO public.pitr_items (id, note, val) VALUES (4, 'after-backup', 40);" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --port "$pitr_target_port" --timeout "$TIMEOUT" \
        --table public.pitr_items --expect-rows public.pitr_items=4 \
        --verify-sql "SELECT count(*) = 4 FROM public.pitr_items" \
        --verify-sql "SELECT count(*) = 1 FROM public.pitr_items WHERE id = 4" \
        >"$pitr_drill_log" 2>&1 || rc=$?
    stop_pitr_server
    if [ "$rc" -ne 0 ]; then
        tail -n 60 "$pitr_drill_log" >&2 || true
        CURRENT_DETAIL="experimental pgrust PITR drill failed (rc=$rc; log: $pitr_drill_log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK' "$pitr_drill_log"; then
        tail -n 60 "$pitr_drill_log" >&2 || true
        CURRENT_DETAIL="experimental pgrust PITR log is missing PITR_DRILL_OK marker"
        return 1
    fi
    CURRENT_DETAIL="experimental pgrust PITR cross-check passed (PITR_DRILL_OK; NOT production evidence)"
    return 0
}

step_self_pitr() {
    local gate_rc=0 gate_out=""
    if [ "$EXPERIMENTAL_PGRUST_PITR" -ne 1 ]; then
        gate_out=$(bash "$PITR_SCRIPT" \
            --source-flavor pgrust --target-flavor pgrust \
            --target-pg-bin "$BIN_DIR" \
            --wal-archive "$RUN_DIR/self-pitr-no-archive" \
            --target-time now --switch-wal --verify-sql "SELECT true" 2>&1) || gate_rc=$?
        if [ "$gate_rc" -ne 3 ]; then
            CURRENT_DETAIL="pitr_drill.sh pgrust self-PITR gate expected exit 3, got $gate_rc: $(one_line "$gate_out")"
            return 1
        fi
        case "$gate_out" in
            *"pgrust restore target is gated"*) ;;
            *)
                CURRENT_DETAIL="pitr_drill.sh pgrust self-PITR gate exited 3 without the expected target gate message: $(one_line "$gate_out")"
                return 1
                ;;
        esac
        CURRENT_DETAIL="pgrust self-PITR path gated by pitr_drill.sh (exit 3); not executed; pass --experimental-pgrust-pitr to attempt experimental pgrust self-restore (not production evidence)"
        return 99
    fi
    if [ "$SELF_PITR_PG_TOOLS_OK" -ne 1 ]; then
        CURRENT_DETAIL="experimental pgrust self-PITR skipped: official PostgreSQL 18 tools (pg_basebackup, pg_verifybackup, psql) unavailable: $SELF_PITR_PG_TOOLS_REASON"
        return 99
    fi

    local sp_root="$RUN_DIR/self-pitr"
    local src_data="$sp_root/source-data"
    local src_sock="$sp_root/source-socket"
    local src_log="$sp_root/source.log"
    local wal_now="$sp_root/wal-now"
    local lsn_base="$sp_root/lsn-basebackup"
    local byref_base="$sp_root/byref-basebackup"
    local src_port="" target_port="" early_port="" fail_port="" fail_target_port=""
    local conc_port="" col_port="" ddl_port="" byref_port="" byref_fail_port=""
    local ext_port="" lo_port="" ltx_abort_port="" ltx_before_port="" ltx_after_port="" ts_port=""
    local libext_port="" libext_note="library-backed extension PITR not run"
    local ts_source="$sp_root/tablespace-src"
    local timeline_base="$sp_root/timeline-base" timeline_arch="$sp_root/timeline-promote-archive"
    local timeline_merged="$sp_root/timeline-merged-archive" timeline_no_history="$sp_root/timeline-no-history"
    local timeline_port1="" timeline_port2="" timeline_neg_port=""
    local timeline_lsn="" timeline_corrupt_port="" byref_corrupt_port=""
    local wal_corrupt_trunc="" wal_corrupt_garbage=""
    local rc=0 out="" old_wal="" target_wal="" target_lsn="" byref_target=""
    local neg_timeout="$TIMEOUT"
    if [ "$neg_timeout" -gt 20 ]; then
        neg_timeout=20
    fi

    info "experimental pgrust self-PITR starting (NOT production evidence)"
    mkdir -p "$src_data" "$src_sock" "$wal_now" "$sp_root" || {
        CURRENT_DETAIL="cannot create experimental self-PITR work directories under $sp_root"
        return 1
    }
    if ! run_pgrust_initdb "$src_data" "$sp_root/initdb.log"; then
        tail -n 40 "$sp_root/initdb.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR source initdb failed (log: $sp_root/initdb.log)"
        return 1
    fi
    if ! src_port=$(choose_other_port "" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR source"
        return 1
    fi
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$POSTGRES_BIN" -D "$src_data" -k "$src_sock" -p "$src_port" \
            -c "listen_addresses=" \
            -c "io_method=sync" \
            -c "max_stack_depth=60000" \
            -c "shared_buffers=16MB" \
            -c "wal_level=logical" \
            -c "archive_mode=on" \
            -c "archive_command=cp %p '$wal_now/%f'" \
            -c "max_wal_senders=10" \
            -c "max_replication_slots=10"
    ) >>"$src_log" 2>&1 &
    PITR_SERVER_PID=$!
    if ! wait_for_ready_on "$src_sock" "$src_port" "$PITR_SERVER_PID" "$src_log" "self-PITR source"; then
        return 1
    fi

    # --- Scenario 1: fresh basebackup -> pgrust target, --target-time now ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.self_pitr_items (id, note, val) VALUES (1, 'alpha', 10), (2, 'beta', 20);" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! old_wal=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR source pg_walfile_name failed: $(one_line "$old_wal")"
        return 1
    fi
    old_wal=$(printf '%s' "$old_wal" | tr -d '[:space:]')
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_switch_wal()" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR source switch_wal failed: $(one_line "$out")"
        return 1
    fi
    if ! wait_self_pitr_archive_file "$wal_now" "$old_wal" "$PITR_SERVER_PID" "$src_log" "self-PITR"; then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR source did not archive WAL segment $old_wal within ${TIMEOUT}s"
        return 1
    fi
    if ! target_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --after-backup-sql "INSERT INTO public.self_pitr_items (id, note, val) VALUES (3, 'after-backup', 30);" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_items --expect-rows public.self_pitr_items=3 \
        --verify-sql "SELECT count(*) = 3 FROM public.self_pitr_items" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_items WHERE id = 3 AND note = 'after-backup'" \
        --port "$target_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-time.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 60 "$sp_root/self-pitr-time.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR (fresh basebackup, --target-time now) failed (rc=$rc; log: $sp_root/self-pitr-time.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-time.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-time.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-time.log"; then
        tail -n 60 "$sp_root/self-pitr-time.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR time-now log missing expected target_flavor=pgrust/basebackup=fresh/PITR_DRILL_OK marker (log: $sp_root/self-pitr-time.log)"
        return 1
    fi

    # --- Scenario 2: reused basebackup -> pgrust target, --target-lsn ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_lsn (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_lsn (id, note) VALUES (1, 'seed-before-basebackup');" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! "$SELF_PITR_PG_BIN/pg_basebackup" -h "$src_sock" -p "$src_port" -U postgres \
            -w -D "$lsn_base" -X stream -c fast >"$sp_root/basebackup-lsn.log" 2>&1; then
        tail -n 40 "$sp_root/basebackup-lsn.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR LSN pg_basebackup failed (log: $sp_root/basebackup-lsn.log)"
        return 1
    fi
    if ! "$SELF_PITR_PG_BIN/pg_verifybackup" "$lsn_base" >>"$sp_root/basebackup-lsn.log" 2>&1; then
        tail -n 40 "$sp_root/basebackup-lsn.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR LSN pg_verifybackup failed (log: $sp_root/basebackup-lsn.log)"
        return 1
    fi
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "INSERT INTO public.self_pitr_lsn (id, note) VALUES (2, 'after-basebackup');" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN insert after basebackup failed: $(one_line "$out")"
        return 1
    fi
    if ! target_lsn=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_current_wal_lsn()" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN capture failed: $(one_line "$target_lsn")"
        return 1
    fi
    target_lsn=$(printf '%s' "$target_lsn" | tr -d '[:space:]')
    if ! target_wal=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_walfile_name('$target_lsn')" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN pg_walfile_name failed: $(one_line "$target_wal")"
        return 1
    fi
    target_wal=$(printf '%s' "$target_wal" | tr -d '[:space:]')
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "INSERT INTO public.self_pitr_lsn (id, note) VALUES (3, 'after-target-lsn');" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN insert after target failed: $(one_line "$out")"
        return 1
    fi
    if ! old_wal=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_walfile_name(pg_current_wal_lsn())" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN pg_walfile_name failed: $(one_line "$old_wal")"
        return 1
    fi
    old_wal=$(printf '%s' "$old_wal" | tr -d '[:space:]')
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "SELECT pg_switch_wal()" 2>&1); then
        CURRENT_DETAIL="experimental self-PITR LSN switch_wal failed: $(one_line "$out")"
        return 1
    fi
    if ! wait_self_pitr_archive_file "$wal_now" "$target_wal" "$PITR_SERVER_PID" "$src_log" "self-PITR LSN"; then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR LSN source did not archive WAL segment $target_wal within ${TIMEOUT}s"
        return 1
    fi
    if [ "$old_wal" != "$target_wal" ]; then
        if ! wait_self_pitr_archive_file "$wal_now" "$old_wal" "$PITR_SERVER_PID" "$src_log" "self-PITR LSN"; then
            tail -n 40 "$src_log" >&2 || true
            CURRENT_DETAIL="experimental self-PITR LSN source did not archive WAL segment $old_wal within ${TIMEOUT}s"
            return 1
        fi
    fi
    if ! target_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR LSN target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" --basebackup "$lsn_base" \
        --target-lsn "$target_lsn" \
        --table public.self_pitr_lsn --expect-rows public.self_pitr_lsn=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lsn" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_lsn WHERE id = 3" \
        --port "$target_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-lsn.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 60 "$sp_root/self-pitr-lsn.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR (reused basebackup, --target-lsn $target_lsn) failed (rc=$rc; log: $sp_root/self-pitr-lsn.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-lsn.log" || \
            ! grep -q 'basebackup=existing' "$sp_root/self-pitr-lsn.log"; then
        tail -n 60 "$sp_root/self-pitr-lsn.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR LSN log missing expected target_flavor=pgrust/basebackup=existing/PITR_DRILL_OK marker (log: $sp_root/self-pitr-lsn.log)"
        return 1
    fi

    # --- Scenario 3: concurrent writes during fresh pg_basebackup ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_concurrent (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_concurrent (id, note) VALUES (1, 'seed-1'), (2, 'seed-2'); CREATE TABLE public.self_pitr_concurrent_control (name text PRIMARY KEY, value bigint NOT NULL);" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR concurrent-writer source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! conc_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR concurrent-writer target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --concurrent-writer-sql "INSERT INTO public.self_pitr_concurrent (id, note) SELECT coalesce(max(id), 0) + 1, 'during-basebackup' FROM public.self_pitr_concurrent;" \
        --concurrent-writer-interval 0.02 --concurrent-writer-max 200 \
        --after-backup-sql "INSERT INTO public.self_pitr_concurrent (id, note) SELECT coalesce(max(id), 0) + 1, 'after-backup' FROM public.self_pitr_concurrent; INSERT INTO public.self_pitr_concurrent_control (name, value) SELECT 'pre_target_rows', count(*) FROM public.self_pitr_concurrent;" \
        --after-target-sql "INSERT INTO public.self_pitr_concurrent (id, note) SELECT coalesce(max(id), 0) + 1, 'after-target' FROM public.self_pitr_concurrent;" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_concurrent \
        --verify-sql "SELECT (SELECT count(*) FROM public.self_pitr_concurrent) = (SELECT value FROM public.self_pitr_concurrent_control WHERE name = 'pre_target_rows')" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_concurrent WHERE note = 'after-target'" \
        --verify-sql "SELECT count(*) >= 1 FROM public.self_pitr_concurrent WHERE note = 'during-basebackup'" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_concurrent WHERE note = 'after-backup'" \
        --verify-sql "SELECT count(*) = max(id) - min(id) + 1 FROM public.self_pitr_concurrent" \
        --port "$conc_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-concurrent.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 80 "$sp_root/self-pitr-concurrent.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR concurrent-writer-during-basebackup scenario failed (rc=$rc; log: $sp_root/self-pitr-concurrent.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-concurrent.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-concurrent.log" || \
            ! grep -q 'concurrent_writer=1' "$sp_root/self-pitr-concurrent.log" || \
            ! grep -q 'concurrent writer committed .* during pg_basebackup' "$sp_root/self-pitr-concurrent.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-concurrent.log"; then
        tail -n 80 "$sp_root/self-pitr-concurrent.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR concurrent-writer log missing expected markers (log: $sp_root/self-pitr-concurrent.log)"
        return 1
    fi

    # --- Scenario 4: pgrcolumnar table DML/compaction PITR ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler; CREATE TABLE public.self_pitr_columnar (id bigint, kind text, val double precision) USING pgrcolumnar; INSERT INTO public.self_pitr_columnar (id, kind, val) VALUES (1, 'a', 1.5), (2, 'b', 2.5), (3, 'c', 3.5); UPDATE public.self_pitr_columnar SET val = 20.5 WHERE id = 2; DELETE FROM public.self_pitr_columnar WHERE id = 3; CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush'; CREATE FUNCTION pgrc_compact(regclass, text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact'; SELECT pgrc_flush('public.self_pitr_columnar'); INSERT INTO public.self_pitr_columnar (id, kind, val) VALUES (4, 'd', 4.5), (5, 'e', 5.5); SELECT pgrc_flush('public.self_pitr_columnar'); SELECT pgrc_compact('public.self_pitr_columnar', 'concat');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR columnar source seed/DML/compaction failed: $(one_line "$out")"
        return 1
    fi
    if ! col_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR columnar target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --after-backup-sql "INSERT INTO public.self_pitr_columnar (id, kind, val) VALUES (6, 'after-backup', 10.0);" \
        --after-target-sql "INSERT INTO public.self_pitr_columnar (id, kind, val) VALUES (7, 'after-target', 100.0);" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_columnar --expect-rows public.self_pitr_columnar=5 \
        --verify-sql "SELECT count(*) = 5 AND sum(val) = 42.0 FROM public.self_pitr_columnar" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_columnar WHERE id = 7 OR kind = 'after-target'" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_columnar WHERE id = 3" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_columnar WHERE id = 6 AND kind = 'after-backup'" \
        --verify-sql "SELECT count(*) = 1 FROM pg_am WHERE amname = 'pgrcolumnar'" \
        --port "$col_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-columnar.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-columnar.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR pgrcolumnar-table scenario failed (rc=$rc; log: $sp_root/self-pitr-columnar.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-columnar.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-columnar.log" || \
            ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-columnar.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-columnar.log"; then
        tail -n 100 "$sp_root/self-pitr-columnar.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR columnar log missing expected markers (log: $sp_root/self-pitr-columnar.log)"
        return 1
    fi

    # --- Scenario 5: extra database, schema/sequence, concurrent and post-backup DDL ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE DATABASE self_pitr_extra" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR extra-database create failed: $(one_line "$out")"
        return 1
    fi
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d self_pitr_extra \
            -c "CREATE SCHEMA app; CREATE SEQUENCE app.item_seq START WITH 100; CREATE TABLE app.ddl_items (id bigint PRIMARY KEY DEFAULT nextval('app.item_seq'), note text NOT NULL, qty integer NOT NULL); INSERT INTO app.ddl_items (id, note, qty) VALUES (1, 'seed-1', 1), (2, 'seed-2', 2); SELECT setval('app.item_seq', 10, true);" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR extra-database schema/sequence seed failed: $(one_line "$out")"
        return 1
    fi
    if ! ddl_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR extra-database DDL target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db self_pitr_extra \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --concurrent-writer-sql "ALTER TABLE app.ddl_items ADD COLUMN IF NOT EXISTS during_col text DEFAULT 'ddl-during'; INSERT INTO app.ddl_items (note, qty) VALUES ('during-basebackup', 5);" \
        --concurrent-writer-interval 0.02 --concurrent-writer-max 200 \
        --after-backup-sql "ALTER TABLE app.ddl_items ADD COLUMN after_col integer DEFAULT 7; CREATE TABLE app.ddl_after (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO app.ddl_after (id, note) VALUES (1, 'created-after-backup');" \
        --after-backup-sql "INSERT INTO app.ddl_items (note, qty, during_col, after_col) VALUES ('after-backup', 9, 'from-after', 11);" \
        --after-backup-sql "CREATE TABLE app.ddl_control (name text PRIMARY KEY, value bigint NOT NULL); INSERT INTO app.ddl_control (name, value) SELECT 'pre_target_rows', count(*) FROM app.ddl_items; INSERT INTO app.ddl_control (name, value) SELECT 'pre_target_seq', last_value FROM app.item_seq;" \
        --after-target-sql "INSERT INTO app.ddl_items (note, qty) VALUES ('after-target', 99);" \
        --after-target-sql "INSERT INTO app.ddl_after (id, note) VALUES (2, 'after-target');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --verify-db self_pitr_extra \
        --table app.ddl_items --table app.ddl_after --expect-rows app.ddl_after=1 \
        --verify-sql "SELECT (SELECT count(*) FROM app.ddl_items) = (SELECT value FROM app.ddl_control WHERE name = 'pre_target_rows')" \
        --verify-sql "SELECT count(*) >= 1 FROM app.ddl_items WHERE note = 'during-basebackup'" \
        --verify-sql "SELECT count(*) = 1 FROM app.ddl_items WHERE note = 'after-backup' AND during_col = 'from-after' AND after_col = 11" \
        --verify-sql "SELECT count(*) = 0 FROM app.ddl_items WHERE note = 'after-target'" \
        --verify-sql "SELECT count(*) >= 1 FROM information_schema.columns WHERE table_schema = 'app' AND table_name = 'ddl_items' AND column_name = 'during_col'" \
        --verify-sql "SELECT count(*) = 1 FROM information_schema.columns WHERE table_schema = 'app' AND table_name = 'ddl_items' AND column_name = 'after_col'" \
        --verify-sql "SELECT (SELECT last_value FROM app.item_seq) >= (SELECT value FROM app.ddl_control WHERE name = 'pre_target_seq')" \
        --verify-sql "SELECT nextval('app.item_seq') > (SELECT value FROM app.ddl_control WHERE name = 'pre_target_seq')" \
        --verify-sql "SELECT count(*) = 1 FROM app.ddl_after WHERE id = 1 AND note = 'created-after-backup'" \
        --verify-sql "SELECT count(*) = 0 FROM app.ddl_after WHERE id = 2" \
        --port "$ddl_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-ddl.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-ddl.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR extra-database/DDL scenario failed (rc=$rc; log: $sp_root/self-pitr-ddl.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'source=.*/self_pitr_extra' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'verify_db=self_pitr_extra' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'concurrent_writer=1' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'concurrent writer committed .* during pg_basebackup' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'after_target_sql=2' "$sp_root/self-pitr-ddl.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-ddl.log"; then
        tail -n 100 "$sp_root/self-pitr-ddl.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR extra-database/DDL log missing expected markers (log: $sp_root/self-pitr-ddl.log)"
        return 1
    fi

    # --- Scenario 6: pgrcolumnar by-reference archive parts (pgrc_archive_parts) PITR ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_columnar_ref (id bigint, kind text, val double precision) USING pgrcolumnar; INSERT INTO public.self_pitr_columnar_ref (id, kind, val) VALUES (1, 'seed', 1.0), (2, 'seed', 2.0); SELECT pgrc_flush('public.self_pitr_columnar_ref');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR by-reference columnar seed failed: $(one_line "$out")"
        return 1
    fi
    rm -rf -- "$byref_base"
    if ! "$SELF_PITR_PG_BIN/pg_basebackup" -h "$src_sock" -p "$src_port" -U postgres \
            -w -D "$byref_base" -X stream -c fast >"$sp_root/byref-basebackup.log" 2>&1; then
        tail -n 40 "$sp_root/byref-basebackup.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR by-reference pg_basebackup failed (log: $sp_root/byref-basebackup.log)"
        return 1
    fi
    if ! "$SELF_PITR_PG_BIN/pg_verifybackup" "$byref_base" >>"$sp_root/byref-basebackup.log" 2>&1; then
        tail -n 40 "$sp_root/byref-basebackup.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR by-reference pg_verifybackup failed (log: $sp_root/byref-basebackup.log)"
        return 1
    fi
    if ! byref_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR by-reference target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" --basebackup "$byref_base" \
        --source-guc "pgrust.pgrc_parts_in_wal=reference" \
        --source-guc "pgrust.pgrc_archive_parts=on" \
        --source-guc "pgrust.pgrc_ref_min_bytes=1" \
        --after-backup-sql "INSERT INTO public.self_pitr_columnar_ref (id, kind, val) VALUES (3, 'after-backup-ref', 3.0); SELECT pgrc_flush('public.self_pitr_columnar_ref');" \
        --after-target-sql "INSERT INTO public.self_pitr_columnar_ref (id, kind, val) VALUES (4, 'after-target-ref', 4.0); SELECT pgrc_flush('public.self_pitr_columnar_ref');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_columnar_ref --expect-rows public.self_pitr_columnar_ref=3 \
        --verify-sql "SELECT count(*) = 3 AND sum(val) = 6.0 FROM public.self_pitr_columnar_ref" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_columnar_ref WHERE id = 3 AND kind = 'after-backup-ref'" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_columnar_ref WHERE id = 4 OR kind = 'after-target-ref'" \
        --verify-sql "SELECT count(*) = 1 FROM pg_am WHERE amname = 'pgrcolumnar'" \
        --port "$byref_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-columnar-ref.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-columnar-ref.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR pgrcolumnar by-reference scenario failed (rc=$rc; log: $sp_root/self-pitr-columnar-ref.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-columnar-ref.log" || \
            ! grep -q 'basebackup=existing' "$sp_root/self-pitr-columnar-ref.log" || \
            ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-columnar-ref.log" || \
            ! grep -q 'source_gucs=3' "$sp_root/self-pitr-columnar-ref.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-columnar-ref.log"; then
        tail -n 100 "$sp_root/self-pitr-columnar-ref.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR by-reference log missing expected markers (log: $sp_root/self-pitr-columnar-ref.log)"
        return 1
    fi
    if [ -z "$(find "$wal_now" -maxdepth 1 -type f -name '*.pgrc' -print -quit 2>/dev/null)" ]; then
        tail -n 100 "$sp_root/self-pitr-columnar-ref.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR by-reference scenario archived no .pgrc parts in $wal_now (by-reference path not exercised)"
        return 1
    fi
    byref_target=$(sed -n 's/.*captured --target-time now as \(.*\) (source clock).*/\1/p' "$sp_root/self-pitr-columnar-ref.log" | tail -n 1)
    if [ -z "$byref_target" ]; then
        tail -n 100 "$sp_root/self-pitr-columnar-ref.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR by-reference scenario could not parse captured target time (log: $sp_root/self-pitr-columnar-ref.log)"
        return 1
    fi
    local byref_wal_missing="$sp_root/wal-byref-missing-parts"
    rm -rf -- "$byref_wal_missing"
    if ! cp -a "$wal_now" "$byref_wal_missing"; then
        CURRENT_DETAIL="experimental self-PITR could not copy WAL archive for missing-archive-part negative"
        return 1
    fi
    find "$byref_wal_missing" -maxdepth 1 -type f -name '*.pgrc' -exec rm -f -- {} +
    if [ -n "$(find "$byref_wal_missing" -maxdepth 1 -type f -name '*.pgrc' -print -quit 2>/dev/null)" ]; then
        CURRENT_DETAIL="experimental self-PITR could not remove .pgrc archive parts for missing-archive-part negative"
        return 1
    fi
    if ! byref_fail_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR missing-archive-part negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$byref_wal_missing" --basebackup "$byref_base" \
        --target-time "$byref_target" \
        --table public.self_pitr_columnar_ref --expect-rows public.self_pitr_columnar_ref=3 \
        --verify-sql "SELECT count(*) = 3 FROM public.self_pitr_columnar_ref" \
        --port "$byref_fail_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-columnar-ref-missing-part.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 80 "$sp_root/self-pitr-columnar-ref-missing-part.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-archive-part negative expected exit 1, got $rc (log: $sp_root/self-pitr-columnar-ref-missing-part.log)"
        return 1
    fi
    if ! grep -q 'is not available' "$sp_root/self-pitr-columnar-ref-missing-part.log"; then
        tail -n 80 "$sp_root/self-pitr-columnar-ref-missing-part.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-archive-part negative did not fail with missing referenced part (log: $sp_root/self-pitr-columnar-ref-missing-part.log)"
        return 1
    fi

    # --- Negative: corrupted archived .pgrc part bytes fail recovery (exit 1) ---
    local byref_wal_corrupt="$sp_root/wal-byref-corrupt-parts"
    rm -rf -- "$byref_wal_corrupt"
    if ! cp -a "$wal_now" "$byref_wal_corrupt"; then
        CURRENT_DETAIL="experimental self-PITR could not copy WAL archive for corrupted-archive-part negative"
        return 1
    fi
    local pgrc_part="" pgrc_part_count=0
    for pgrc_part in "$byref_wal_corrupt"/*.pgrc; do
        [ -f "$pgrc_part" ] || continue
        if ! printf 'corrupted-pgrc-archive-part-bytes' | dd of="$pgrc_part" bs=1 count=32 conv=notrunc >/dev/null 2>&1; then
            CURRENT_DETAIL="experimental self-PITR could not corrupt .pgrc archive part $pgrc_part"
            return 1
        fi
        pgrc_part_count=$((pgrc_part_count + 1))
    done
    if [ "$pgrc_part_count" -lt 1 ]; then
        CURRENT_DETAIL="experimental self-PITR corrupted-archive-part negative found no .pgrc parts to corrupt"
        return 1
    fi
    if ! byref_corrupt_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR corrupted-archive-part negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$byref_wal_corrupt" --basebackup "$byref_base" \
        --target-time "$byref_target" \
        --table public.self_pitr_columnar_ref --expect-rows public.self_pitr_columnar_ref=3 \
        --verify-sql "SELECT count(*) = 3 FROM public.self_pitr_columnar_ref" \
        --port "$byref_corrupt_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-columnar-ref-corrupt-part.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 80 "$sp_root/self-pitr-columnar-ref-corrupt-part.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR corrupted-archive-part negative expected exit 1, got $rc (log: $sp_root/self-pitr-columnar-ref-corrupt-part.log)"
        return 1
    fi
    if ! grep -q 'does not hold the referenced bytes' "$sp_root/self-pitr-columnar-ref-corrupt-part.log"; then
        tail -n 80 "$sp_root/self-pitr-columnar-ref-corrupt-part.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR corrupted-archive-part negative did not fail with corrupt referenced part (log: $sp_root/self-pitr-columnar-ref-corrupt-part.log)"
        return 1
    fi

    # --- Negative: missing WAL segment fails recovery (exit 1) ---
    local wal_missing="$sp_root/wal-missing"
    rm -rf -- "$wal_missing"
    if ! cp -a "$wal_now" "$wal_missing"; then
        CURRENT_DETAIL="experimental self-PITR could not copy WAL archive for missing-segment negative"
        return 1
    fi
    rm -f -- "$wal_missing/$target_wal"
    if [ -z "$(find "$wal_missing" -maxdepth 1 -type f -name '0000000*' -print -quit 2>/dev/null)" ]; then
        : > "$wal_missing/0000000100000000000000FE"
    fi
    if ! target_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR missing-segment negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_missing" --basebackup "$lsn_base" \
        --target-lsn "$target_lsn" \
        --table public.self_pitr_lsn --expect-rows public.self_pitr_lsn=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lsn" \
        --port "$target_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-missing-segment.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 60 "$sp_root/self-pitr-missing-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-segment negative expected exit 1, got $rc (log: $sp_root/self-pitr-missing-segment.log)"
        return 1
    fi
    if ! grep -q 'disposable recovery failed or did not reach target within' "$sp_root/self-pitr-missing-segment.log"; then
        tail -n 60 "$sp_root/self-pitr-missing-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-segment negative did not fail during recovery (log: $sp_root/self-pitr-missing-segment.log)"
        return 1
    fi

    # --- Negative: target before backup checkpoint fails verification (exit 1) ---
    if ! early_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR early-target negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" --basebackup "$lsn_base" \
        --target-time "2000-01-01 00:00:00+00" \
        --table public.self_pitr_lsn --expect-rows public.self_pitr_lsn=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lsn" \
        --port "$early_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-early-target.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 60 "$sp_root/self-pitr-early-target.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR early-target negative expected exit 1, got $rc (log: $sp_root/self-pitr-early-target.log)"
        return 1
    fi
    if ! grep -q 'row count mismatch' "$sp_root/self-pitr-early-target.log"; then
        tail -n 60 "$sp_root/self-pitr-early-target.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR early-target negative did not fail with row count mismatch (log: $sp_root/self-pitr-early-target.log)"
        return 1
    fi

    # --- Negatives: truncated and garbage archived WAL segments fail recovery (exit 1) ---
    wal_corrupt_trunc="$sp_root/wal-corrupt-truncated"
    rm -rf -- "$wal_corrupt_trunc"
    if ! cp -a "$wal_now" "$wal_corrupt_trunc"; then
        CURRENT_DETAIL="experimental self-PITR could not copy WAL archive for truncated-segment negative"
        return 1
    fi
    if ! printf 'truncated-wal-segment' > "$wal_corrupt_trunc/$target_wal"; then
        CURRENT_DETAIL="experimental self-PITR could not truncate archived WAL segment for negative"
        return 1
    fi
    if ! timeline_corrupt_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR truncated-segment negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_corrupt_trunc" --basebackup "$lsn_base" \
        --target-lsn "$target_lsn" \
        --table public.self_pitr_lsn --expect-rows public.self_pitr_lsn=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lsn" \
        --port "$timeline_corrupt_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-truncated-segment.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 80 "$sp_root/self-pitr-truncated-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR truncated-segment negative expected exit 1, got $rc (log: $sp_root/self-pitr-truncated-segment.log)"
        return 1
    fi
    if ! grep -q "archive file \"$target_wal\" has wrong size" "$sp_root/self-pitr-truncated-segment.log"; then
        tail -n 80 "$sp_root/self-pitr-truncated-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR truncated-segment negative did not fail with wrong-size archive segment (log: $sp_root/self-pitr-truncated-segment.log)"
        return 1
    fi

    wal_corrupt_garbage="$sp_root/wal-corrupt-garbage"
    rm -rf -- "$wal_corrupt_garbage"
    if ! cp -a "$wal_now" "$wal_corrupt_garbage"; then
        CURRENT_DETAIL="experimental self-PITR could not copy WAL archive for garbage-segment negative"
        return 1
    fi
    if ! dd if=/dev/zero of="$wal_corrupt_garbage/$target_wal" bs=8192 count=1 conv=notrunc >/dev/null 2>&1; then
        CURRENT_DETAIL="experimental self-PITR could not overwrite archived WAL segment with garbage for negative"
        return 1
    fi
    if ! timeline_corrupt_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR garbage-segment negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_corrupt_garbage" --basebackup "$lsn_base" \
        --target-lsn "$target_lsn" \
        --table public.self_pitr_lsn --expect-rows public.self_pitr_lsn=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lsn" \
        --port "$timeline_corrupt_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-garbage-segment.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 80 "$sp_root/self-pitr-garbage-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR garbage-segment negative expected exit 1, got $rc (log: $sp_root/self-pitr-garbage-segment.log)"
        return 1
    fi
    if ! grep -Eq 'FATAL:|PANIC:' "$sp_root/self-pitr-garbage-segment.log" || \
            ! grep -q 'disposable recovery failed or did not reach target within' "$sp_root/self-pitr-garbage-segment.log"; then
        tail -n 80 "$sp_root/self-pitr-garbage-segment.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR garbage-segment negative did not fail during recovery with FATAL/PANIC (log: $sp_root/self-pitr-garbage-segment.log)"
        return 1
    fi

    # --- Scenario 7: multi-promotion timeline history (timeline 1 -> 2 -> 3) ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_timeline (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_timeline (id, note) VALUES (1, 'seed-1'), (2, 'seed-2');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR timeline source seed failed: $(one_line "$out")"
        return 1
    fi
    rm -rf -- "$timeline_base" "$timeline_arch" "$timeline_merged" "$timeline_no_history"
    mkdir -p "$timeline_arch" || {
        CURRENT_DETAIL="experimental self-PITR timeline could not create promote archive directory"
        return 1
    }
    if ! "$SELF_PITR_PG_BIN/pg_basebackup" -h "$src_sock" -p "$src_port" -U postgres \
            -w -D "$timeline_base" -X stream -c fast >"$sp_root/timeline-basebackup.log" 2>&1; then
        tail -n 40 "$sp_root/timeline-basebackup.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR timeline pg_basebackup failed (log: $sp_root/timeline-basebackup.log)"
        return 1
    fi
    if ! "$SELF_PITR_PG_BIN/pg_verifybackup" "$timeline_base" >>"$sp_root/timeline-basebackup.log" 2>&1; then
        tail -n 40 "$sp_root/timeline-basebackup.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR timeline pg_verifybackup failed (log: $sp_root/timeline-basebackup.log)"
        return 1
    fi
    if ! timeline_port1=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR timeline promotion 1"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" --basebackup "$timeline_base" \
        --after-backup-sql "INSERT INTO public.self_pitr_timeline (id, note) VALUES (3, 'after-backup-tli1');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --target-timeline latest --expect-timeline 2 \
        --promote-archive "$timeline_arch" \
        --after-promote-sql "INSERT INTO public.self_pitr_timeline (id, note) VALUES (4, 'promoted-tli2');" \
        --table public.self_pitr_timeline --expect-rows public.self_pitr_timeline=4 \
        --verify-sql "SELECT count(*) = 4 FROM public.self_pitr_timeline" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_timeline WHERE id = 3 AND note = 'after-backup-tli1'" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_timeline WHERE id = 4 AND note = 'promoted-tli2'" \
        --verify-sql "SELECT substring(pg_walfile_name(pg_current_wal_lsn()), 1, 8) = '00000002'" \
        --port "$timeline_port1" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-timeline-promote1.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-timeline-promote1.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR timeline promotion 1 (timeline 2 + archived history) failed (rc=$rc; log: $sp_root/self-pitr-timeline-promote1.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'basebackup=existing' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'timeline=2' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'target_timeline=latest' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'after_promote_sql=1' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'promoted_lsn=' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'timeline history file 00000002.history present in recovered pg_wal' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'promoted timeline history file 00000002.history is present' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'promoted WAL segment 00000002' "$sp_root/self-pitr-timeline-promote1.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-timeline-promote1.log"; then
        tail -n 100 "$sp_root/self-pitr-timeline-promote1.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR timeline promotion 1 log missing expected timeline=2/history/promoted_lsn markers (log: $sp_root/self-pitr-timeline-promote1.log)"
        return 1
    fi
    timeline_lsn=$(sed -n 's/.*captured promote target lsn as \([0-9A-Fa-f]*\/[0-9A-Fa-f]*\) (promoted timeline 2).*/\1/p' "$sp_root/self-pitr-timeline-promote1.log" | tail -n 1)
    if ! [[ "$timeline_lsn" =~ ^[0-9A-Fa-f]+/[0-9A-Fa-f]+$ ]]; then
        tail -n 100 "$sp_root/self-pitr-timeline-promote1.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR timeline promotion 1 could not parse promoted LSN (log: $sp_root/self-pitr-timeline-promote1.log)"
        return 1
    fi
    if [ ! -f "$timeline_arch/00000002.history" ]; then
        CURRENT_DETAIL="experimental self-PITR timeline promotion 1 did not archive 00000002.history into $timeline_arch"
        return 1
    fi
    if ! grep -Eq '^1[[:space:]]+[0-9A-Fa-f]+/[0-9A-Fa-f]+[[:space:]]+' "$timeline_arch/00000002.history"; then
        CURRENT_DETAIL="experimental self-PITR timeline promotion 1 archived 00000002.history has unexpected content: $(one_line "$(cat "$timeline_arch/00000002.history" 2>/dev/null || true)")"
        return 1
    fi
    if [ -z "$(find "$timeline_arch" -maxdepth 1 -type f -name '00000002*' ! -name '*.history' -print -quit 2>/dev/null)" ]; then
        CURRENT_DETAIL="experimental self-PITR timeline promotion 1 archived no timeline-2 WAL segment in $timeline_arch"
        return 1
    fi
    mkdir -p "$timeline_merged" || {
        CURRENT_DETAIL="experimental self-PITR timeline could not create merged archive directory"
        return 1
    }
    if ! cp -a "$wal_now/." "$timeline_merged/" || ! cp -a "$timeline_arch/." "$timeline_merged/"; then
        CURRENT_DETAIL="experimental self-PITR timeline could not merge timeline 1 and 2 WAL archives"
        return 1
    fi
    if ! timeline_port2=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR timeline promotion 2"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$timeline_merged" --basebackup "$timeline_base" \
        --target-lsn "$timeline_lsn" --target-timeline latest --expect-timeline 3 \
        --table public.self_pitr_timeline --expect-rows public.self_pitr_timeline=4 \
        --verify-sql "SELECT count(*) = 4 FROM public.self_pitr_timeline" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_timeline WHERE id = 3 AND note = 'after-backup-tli1'" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_timeline WHERE id = 4 AND note = 'promoted-tli2'" \
        --verify-sql "SELECT substring(pg_walfile_name(pg_current_wal_lsn()), 1, 8) = '00000003'" \
        --port "$timeline_port2" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-timeline-promote2.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 120 "$sp_root/self-pitr-timeline-promote2.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR timeline promotion 2 (timeline history 1->2, promote to 3) failed (rc=$rc; log: $sp_root/self-pitr-timeline-promote2.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'basebackup=existing' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'timeline=3' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'target_timeline=latest' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'timeline history file 00000003.history present in recovered pg_wal' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'parent timeline history file 00000002.history present in recovered pg_wal' "$sp_root/self-pitr-timeline-promote2.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-timeline-promote2.log"; then
        tail -n 120 "$sp_root/self-pitr-timeline-promote2.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR timeline promotion 2 log missing expected timeline=3/parent-history markers (log: $sp_root/self-pitr-timeline-promote2.log)"
        return 1
    fi

    # --- Negative: explicit timeline target without its history file fails (exit 1) ---
    rm -rf -- "$timeline_no_history"
    if ! cp -a "$timeline_merged" "$timeline_no_history"; then
        CURRENT_DETAIL="experimental self-PITR could not copy merged archive for missing-history negative"
        return 1
    fi
    rm -f -- "$timeline_no_history"/*.history
    if [ -n "$(find "$timeline_no_history" -maxdepth 1 -type f -name '*.history' -print -quit 2>/dev/null)" ]; then
        CURRENT_DETAIL="experimental self-PITR could not remove .history files for missing-history negative"
        return 1
    fi
    if ! timeline_neg_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR missing-timeline-history negative"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$timeline_no_history" --basebackup "$timeline_base" \
        --target-lsn "$timeline_lsn" --target-timeline 2 --expect-timeline 3 \
        --table public.self_pitr_timeline --expect-rows public.self_pitr_timeline=4 \
        --verify-sql "SELECT count(*) = 4 FROM public.self_pitr_timeline" \
        --port "$timeline_neg_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-missing-timeline-history.log" 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        tail -n 80 "$sp_root/self-pitr-missing-timeline-history.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-timeline-history negative expected exit 1, got $rc (log: $sp_root/self-pitr-missing-timeline-history.log)"
        return 1
    fi
    if ! grep -q 'recovery target timeline 2 does not exist' "$sp_root/self-pitr-missing-timeline-history.log"; then
        tail -n 80 "$sp_root/self-pitr-missing-timeline-history.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR missing-timeline-history negative did not fail with missing target timeline (log: $sp_root/self-pitr-missing-timeline-history.log)"
        return 1
    fi

    # --- Scenario 8: in-tree SQL-only extension (intagg) create/use PITR ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE EXTENSION intagg; CREATE TABLE public.self_pitr_ext_items (id bigint PRIMARY KEY, tag text NOT NULL, nums integer[] NOT NULL); INSERT INTO public.self_pitr_ext_items (id, tag, nums) SELECT 1, 'seed-before', int_array_aggregate(x) FROM generate_series(1, 3) AS g(x); CREATE VIEW public.self_pitr_ext_view AS SELECT id, tag, nums, int_array_enum(nums) AS elem FROM public.self_pitr_ext_items;" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR extension intagg source seed/create failed: $(one_line "$out")"
        return 1
    fi
    if ! ext_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR extension target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --after-backup-sql "INSERT INTO public.self_pitr_ext_items (id, tag, nums) SELECT 2, 'after-backup', int_array_aggregate(x) FROM generate_series(4, 5) AS g(x); CREATE TABLE public.self_pitr_ext_after (id bigint PRIMARY KEY, ids integer[] NOT NULL); INSERT INTO public.self_pitr_ext_after (id, ids) SELECT 1, int_array_aggregate(x) FROM generate_series(7, 9) AS g(x);" \
        --after-target-sql "INSERT INTO public.self_pitr_ext_items (id, tag, nums) SELECT 3, 'after-target', int_array_aggregate(x) FROM generate_series(9, 10) AS g(x);" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_ext_items --expect-rows public.self_pitr_ext_items=2 \
        --table public.self_pitr_ext_after --expect-rows public.self_pitr_ext_after=1 \
        --verify-sql "SELECT count(*) = 1 FROM pg_extension WHERE extname = 'intagg' AND extversion = '1.1'" \
        --verify-sql "SELECT (SELECT int_array_aggregate(x) FROM generate_series(1, 3) AS g(x)) = ARRAY[1, 2, 3]" \
        --verify-sql "SELECT count(*) = 2 FROM int_array_enum(ARRAY[4, 5]) AS e(v)" \
        --verify-sql "SELECT count(*) = 1 FROM pg_proc WHERE proname = 'int_array_aggregate'" \
        --verify-sql "SELECT count(*) = 5 FROM public.self_pitr_ext_view" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_ext_items WHERE id = 2 AND tag = 'after-backup' AND nums = ARRAY[4, 5]" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_ext_items WHERE id = 3 OR tag = 'after-target'" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_ext_after WHERE id = 1 AND ids = ARRAY[7, 8, 9]" \
        --port "$ext_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-extension.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-extension.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR in-tree extension intagg scenario failed (rc=$rc; log: $sp_root/self-pitr-extension.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-extension.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-extension.log" || \
            ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-extension.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-extension.log"; then
        tail -n 100 "$sp_root/self-pitr-extension.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR extension log missing expected markers (log: $sp_root/self-pitr-extension.log)"
        return 1
    fi

    # --- Scenario 9: large object create/write/append/import PITR ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_lo_refs (id bigint PRIMARY KEY, loid oid NOT NULL); SELECT lo_create(4242); SELECT lo_put(4242, 0, convert_to(repeat('LO-BEFORE-', 300), 'UTF8')); INSERT INTO public.self_pitr_lo_refs (id, loid) VALUES (1, 4242);" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR large-object source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! lo_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR large-object target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --after-backup-sql "SELECT lo_put(4242, 3000, convert_to('LO-AFTER', 'UTF8')); SELECT lo_from_bytea(4243, convert_to('LO-AFTER-BACKUP', 'UTF8')); INSERT INTO public.self_pitr_lo_refs (id, loid) VALUES (2, 4243);" \
        --after-target-sql "SELECT lo_from_bytea(4244, convert_to('LO-AFTER-TARGET', 'UTF8')); INSERT INTO public.self_pitr_lo_refs (id, loid) VALUES (3, 4244);" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_lo_refs --expect-rows public.self_pitr_lo_refs=2 \
        --verify-sql "SELECT count(*) = 1 FROM pg_largeobject_metadata WHERE oid = 4242" \
        --verify-sql "SELECT convert_from(lo_get(4242), 'UTF8') = repeat('LO-BEFORE-', 300) || 'LO-AFTER'" \
        --verify-sql "SELECT convert_from(lo_get(4243), 'UTF8') = 'LO-AFTER-BACKUP'" \
        --verify-sql "SELECT count(*) = 0 FROM pg_largeobject_metadata WHERE oid = 4244" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_lo_refs WHERE id = 3" \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_lo_refs r JOIN pg_largeobject_metadata m ON m.oid = r.loid" \
        --port "$lo_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-large-object.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 100 "$sp_root/self-pitr-large-object.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR large-object scenario failed (rc=$rc; log: $sp_root/self-pitr-large-object.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-large-object.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-large-object.log" || \
            ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-large-object.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-large-object.log"; then
        tail -n 100 "$sp_root/self-pitr-large-object.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR large-object log missing expected markers (log: $sp_root/self-pitr-large-object.log)"
        return 1
    fi

    # --- Scenario 10a: long-running transaction held uncommitted across backup/target ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_longtx (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_longtx (id, note) VALUES (1, 'seed-1'), (2, 'seed-2'); CREATE TABLE public.self_pitr_longtx_ddl_target (id int);" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR long-transaction abort source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! ltx_abort_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR long-transaction abort target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --long-transaction-sql "INSERT INTO public.self_pitr_longtx (id, note) VALUES (901, 'uncommitted-row');" \
        --long-transaction-sql "ALTER TABLE public.self_pitr_longtx_ddl_target ADD COLUMN uncommitted_col text; CREATE TABLE public.self_pitr_longtx_uncommitted (id int); INSERT INTO public.self_pitr_longtx_uncommitted VALUES (1);" \
        --long-transaction-outcome abort \
        --after-backup-sql "INSERT INTO public.self_pitr_longtx (id, note) VALUES (3, 'after-backup');" \
        --after-target-sql "INSERT INTO public.self_pitr_longtx (id, note) VALUES (4, 'after-target');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_longtx --expect-rows public.self_pitr_longtx=3 \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_longtx WHERE id = 901" \
        --verify-sql "SELECT count(*) = 0 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'self_pitr_longtx_ddl_target' AND column_name = 'uncommitted_col'" \
        --verify-sql "SELECT to_regclass('public.self_pitr_longtx_uncommitted') IS NULL" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_longtx WHERE id = 3 AND note = 'after-backup'" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_longtx WHERE id = 4" \
        --port "$ltx_abort_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-longtx-abort.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 120 "$sp_root/self-pitr-longtx-abort.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction abort scenario failed (rc=$rc; log: $sp_root/self-pitr-longtx-abort.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'long_transaction_sql=2' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'long_transaction_outcome=abort' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'holding uncommitted long-running transaction open on source' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'rolled back uncommitted long-running transaction on source after verification' "$sp_root/self-pitr-longtx-abort.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-longtx-abort.log"; then
        tail -n 120 "$sp_root/self-pitr-longtx-abort.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction abort log missing expected markers (log: $sp_root/self-pitr-longtx-abort.log)"
        return 1
    fi

    # --- Scenario 10b: long-running transaction committed before target ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_longtx_before (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_longtx_before (id, note) VALUES (1, 'seed-before');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR long-transaction commit-before-target source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! ltx_before_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR long-transaction commit-before-target target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --long-transaction-sql "INSERT INTO public.self_pitr_longtx_before (id, note) VALUES (2, 'long-tx-before-target');" \
        --long-transaction-sql "ALTER TABLE public.self_pitr_longtx_before ADD COLUMN committed_before_col text DEFAULT 'yes';" \
        --long-transaction-outcome commit-before-target \
        --after-backup-sql "INSERT INTO public.self_pitr_longtx_before (id, note) VALUES (3, 'after-backup');" \
        --after-target-sql "INSERT INTO public.self_pitr_longtx_before (id, note) VALUES (4, 'after-target');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_longtx_before --expect-rows public.self_pitr_longtx_before=3 \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_longtx_before WHERE id = 2 AND note = 'long-tx-before-target' AND committed_before_col = 'yes'" \
        --verify-sql "SELECT count(*) = 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'self_pitr_longtx_before' AND column_name = 'committed_before_col'" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_longtx_before WHERE id = 3 AND note = 'after-backup'" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_longtx_before WHERE id = 4" \
        --port "$ltx_before_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-longtx-commit-before.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 120 "$sp_root/self-pitr-longtx-commit-before.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction commit-before-target scenario failed (rc=$rc; log: $sp_root/self-pitr-longtx-commit-before.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-longtx-commit-before.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-longtx-commit-before.log" || \
            ! grep -q 'long_transaction_sql=2' "$sp_root/self-pitr-longtx-commit-before.log" || \
            ! grep -q 'long_transaction_outcome=commit-before-target' "$sp_root/self-pitr-longtx-commit-before.log" || \
            ! grep -q 'committed long-running transaction on source before target capture' "$sp_root/self-pitr-longtx-commit-before.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-longtx-commit-before.log"; then
        tail -n 120 "$sp_root/self-pitr-longtx-commit-before.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction commit-before-target log missing expected markers (log: $sp_root/self-pitr-longtx-commit-before.log)"
        return 1
    fi

    # --- Scenario 10c: long-running transaction committed after target (excluded) ---
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_longtx_after (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.self_pitr_longtx_after (id, note) VALUES (1, 'seed-before');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR long-transaction commit-after-target source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! ltx_after_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR long-transaction commit-after-target target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" \
        --long-transaction-sql "INSERT INTO public.self_pitr_longtx_after (id, note) VALUES (2, 'long-tx-after-target');" \
        --long-transaction-sql "CREATE TABLE public.self_pitr_longtx_after_table (id int); INSERT INTO public.self_pitr_longtx_after_table VALUES (1);" \
        --long-transaction-outcome commit-after-target \
        --after-backup-sql "INSERT INTO public.self_pitr_longtx_after (id, note) VALUES (3, 'after-backup');" \
        --after-target-sql "INSERT INTO public.self_pitr_longtx_after (id, note) VALUES (4, 'after-target');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_longtx_after --expect-rows public.self_pitr_longtx_after=2 \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_longtx_after WHERE id = 2 OR id = 4" \
        --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_longtx_after WHERE id = 3 AND note = 'after-backup'" \
        --verify-sql "SELECT to_regclass('public.self_pitr_longtx_after_table') IS NULL" \
        --port "$ltx_after_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-longtx-commit-after.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 120 "$sp_root/self-pitr-longtx-commit-after.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction commit-after-target scenario failed (rc=$rc; log: $sp_root/self-pitr-longtx-commit-after.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-longtx-commit-after.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-longtx-commit-after.log" || \
            ! grep -q 'long_transaction_sql=2' "$sp_root/self-pitr-longtx-commit-after.log" || \
            ! grep -q 'long_transaction_outcome=commit-after-target' "$sp_root/self-pitr-longtx-commit-after.log" || \
            ! grep -q 'committed long-running transaction on source after target capture' "$sp_root/self-pitr-longtx-commit-after.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-longtx-commit-after.log"; then
        tail -n 120 "$sp_root/self-pitr-longtx-commit-after.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR long-running transaction commit-after-target log missing expected markers (log: $sp_root/self-pitr-longtx-commit-after.log)"
        return 1
    fi

    # --- Scenario 12: library-backed in-tree extensions (full-feature artifact) ---
    # pgcrypto/hstore/uuid-ossp require contrib runtime builtins compiled under
    # main_main/full. Probe/seed on the source; if this artifact is a plain
    # default build, skip with the exact load error unless the caller required
    # full extension coverage with --require-library-extensions.
    local libext_seed="$sp_root/libext-seed.sql"
    cat > "$libext_seed" <<'SQL'
CREATE EXTENSION pgcrypto;
CREATE EXTENSION hstore;
CREATE EXTENSION "uuid-ossp";
CREATE TABLE public.self_pitr_libext_items (
    id bigint PRIMARY KEY,
    phase text NOT NULL,
    digest_hex text NOT NULL,
    hmac_hex text NOT NULL,
    attrs hstore NOT NULL,
    uid uuid NOT NULL,
    cipher bytea NOT NULL
);
CREATE INDEX self_pitr_libext_items_digest_idx ON public.self_pitr_libext_items (digest_hex);
CREATE INDEX self_pitr_libext_items_attrs_gin ON public.self_pitr_libext_items USING gin (attrs);
CREATE FUNCTION public.self_pitr_libext_hmac(t text) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT
    AS 'SELECT encode(hmac(t, ''self-pitr-key'', ''sha256''), ''hex'')';
INSERT INTO public.self_pitr_libext_items
    (id, phase, digest_hex, hmac_hex, attrs, uid, cipher)
VALUES
    (1, 'seed-before',
     encode(digest('seed-before', 'sha256'), 'hex'),
     public.self_pitr_libext_hmac('seed-before'),
     hstore(ARRAY['phase', 'k1'], ARRAY['seed-before', 'v1']),
     uuid_generate_v5(uuid_ns_url(), 'https://example.test/seed-before'),
     encrypt(convert_to('secret-before', 'UTF8'), convert_to('self-pitr-key', 'UTF8'), 'aes-cbc'));
SQL
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -f "$libext_seed" 2>&1); then
        case "$out" in
            *"could not access file"*|*"is not available"*)
                if [ "$REQUIRE_LIBRARY_EXTENSIONS" -eq 1 ]; then
                    tail -n 40 "$src_log" >&2 || true
                    CURRENT_DETAIL="experimental self-PITR library-backed extension scenario required (--require-library-extensions) but extensions are unavailable on this artifact: $(one_line "$out")"
                    return 1
                fi
                printf 'library-backed extension scenario skipped: %s\n' "$(one_line "$out")" >"$sp_root/self-pitr-library-extensions-skipped.log"
                libext_note="library-backed extension PITR skipped (artifact lacks contrib runtime builtins: $(one_line "$out"))"
                ;;
            *)
                tail -n 40 "$src_log" >&2 || true
                CURRENT_DETAIL="experimental self-PITR library-backed extension source seed/create failed: $(one_line "$out")"
                return 1
                ;;
        esac
    else
        if ! libext_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
            CURRENT_DETAIL="could not choose a free port for experimental self-PITR library-backed extension target"
            return 1
        fi
        rc=0
        bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
            --source-host "$src_sock" --source-port "$src_port" \
            --source-user postgres --source-db postgres \
            --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
            --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
            --wal-archive "$wal_now" \
            --after-backup-sql "INSERT INTO public.self_pitr_libext_items (id, phase, digest_hex, hmac_hex, attrs, uid, cipher) VALUES (2, 'after-backup', encode(digest('after-backup', 'sha256'), 'hex'), public.self_pitr_libext_hmac('after-backup'), hstore(ARRAY['phase', 'k2'], ARRAY['after-backup', 'v2']), uuid_generate_v5(uuid_ns_url(), 'https://example.test/after-backup'), encrypt(convert_to('secret-after', 'UTF8'), convert_to('self-pitr-key', 'UTF8'), 'aes-cbc')); CREATE INDEX self_pitr_libext_items_uid_idx ON public.self_pitr_libext_items (uid); CREATE TABLE public.self_pitr_libext_after (id bigint PRIMARY KEY, digest_hex text NOT NULL, uid uuid NOT NULL); INSERT INTO public.self_pitr_libext_after (id, digest_hex, uid) VALUES (1, encode(digest('after-table', 'sha256'), 'hex'), uuid_generate_v5(uuid_ns_dns(), 'example.test'));" \
            --after-target-sql "INSERT INTO public.self_pitr_libext_items (id, phase, digest_hex, hmac_hex, attrs, uid, cipher) VALUES (3, 'after-target', encode(digest('after-target', 'sha256'), 'hex'), public.self_pitr_libext_hmac('after-target'), hstore(ARRAY['phase'], ARRAY['after-target']), uuid_generate_v5(uuid_ns_url(), 'https://example.test/after-target'), encrypt(convert_to('secret-target', 'UTF8'), convert_to('self-pitr-key', 'UTF8'), 'aes-cbc')); INSERT INTO public.self_pitr_libext_after (id, digest_hex, uid) VALUES (2, encode(digest('after-target-table', 'sha256'), 'hex'), uuid_generate_v5(uuid_ns_dns(), 'after-target.example.test'));" \
            --switch-wal --archive-wait "$TIMEOUT" --target-time now \
            --verify-extension pgcrypto=1.4 --verify-extension hstore=1.8 --verify-extension uuid-ossp=1.1 \
            --table public.self_pitr_libext_items --expect-rows public.self_pitr_libext_items=2 \
            --table public.self_pitr_libext_after --expect-rows public.self_pitr_libext_after=1 \
            --verify-sql "SELECT count(*) = 3 FROM pg_extension WHERE extname IN ('pgcrypto', 'hstore', 'uuid-ossp')" \
            --verify-sql "SELECT encode(digest('abc', 'sha256'), 'hex') = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'" \
            --verify-sql "SELECT public.self_pitr_libext_hmac('abc') = encode(hmac('abc', 'self-pitr-key', 'sha256'), 'hex')" \
            --verify-sql "SELECT (attrs -> 'phase') = 'seed-before' AND (attrs -> 'k1') = 'v1' FROM public.self_pitr_libext_items WHERE id = 1" \
            --verify-sql "SELECT convert_from(decrypt(cipher, convert_to('self-pitr-key', 'UTF8'), 'aes-cbc'), 'UTF8') = 'secret-before' FROM public.self_pitr_libext_items WHERE id = 1" \
            --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_libext_items WHERE id = 2 AND phase = 'after-backup' AND attrs @> 'phase=>after-backup'::hstore AND uid = uuid_generate_v5(uuid_ns_url(), 'https://example.test/after-backup') AND convert_from(decrypt(cipher, convert_to('self-pitr-key', 'UTF8'), 'aes-cbc'), 'UTF8') = 'secret-after'" \
            --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_libext_items WHERE id = 3 OR phase = 'after-target'" \
            --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_libext_after WHERE id = 1 AND digest_hex = encode(digest('after-table', 'sha256'), 'hex') AND uid = uuid_generate_v5(uuid_ns_dns(), 'example.test')" \
            --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_libext_after WHERE id = 2" \
            --verify-sql "SELECT to_regclass('public.self_pitr_libext_items_digest_idx') IS NOT NULL AND to_regclass('public.self_pitr_libext_items_attrs_gin') IS NOT NULL AND to_regclass('public.self_pitr_libext_items_uid_idx') IS NOT NULL" \
            --verify-sql "SELECT count(*) = 1 FROM pg_proc WHERE proname = 'self_pitr_libext_hmac'" \
            --verify-sql "SELECT count(*) = 1 FROM public.self_pitr_libext_items WHERE attrs @> 'k2=>v2'::hstore" \
            --port "$libext_port" --timeout "$TIMEOUT" \
            >"$sp_root/self-pitr-library-extensions.log" 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            tail -n 120 "$sp_root/self-pitr-library-extensions.log" >&2 || true
            CURRENT_DETAIL="experimental pgrust self-PITR library-backed extension scenario failed (rc=$rc; log: $sp_root/self-pitr-library-extensions.log)"
            return 1
        fi
        if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'extensions=3' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'extension pgcrypto: version 1.4 (expected OK)' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'extension hstore: version 1.8 (expected OK)' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'extension uuid-ossp: version 1.1 (expected OK)' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-library-extensions.log" || \
                ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-library-extensions.log"; then
            tail -n 120 "$sp_root/self-pitr-library-extensions.log" >&2 || true
            CURRENT_DETAIL="experimental pgrust self-PITR library-backed extension log missing expected markers (log: $sp_root/self-pitr-library-extensions.log)"
            return 1
        fi
        libext_note="library-backed extensions pgcrypto=1.4/hstore=1.8/uuid-ossp=1.1 with table/custom function/btree+GIN indexes and post-target exclusion"
    fi

    # --- Scenario 11: tablespace with pg_basebackup -T relocation + target recovery ---
    rm -rf -- "$ts_source"
    mkdir -p -- "$ts_source" || {
        CURRENT_DETAIL="cannot create experimental self-PITR source tablespace directory $ts_source"
        return 1
    }
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLESPACE self_pitr_ts LOCATION '$ts_source';" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR tablespace CREATE TABLESPACE failed: $(one_line "$out")"
        return 1
    fi
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$src_sock" -p "$src_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_ts_items (id bigint NOT NULL, note text NOT NULL) TABLESPACE self_pitr_ts; CREATE INDEX self_pitr_ts_items_id_idx ON public.self_pitr_ts_items (id) TABLESPACE self_pitr_ts; INSERT INTO public.self_pitr_ts_items (id, note) VALUES (1, 'seed-in-tablespace');" 2>&1); then
        tail -n 40 "$src_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR tablespace table/index seed failed: $(one_line "$out")"
        return 1
    fi
    if ! ts_port=$(choose_other_port "$src_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR tablespace target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$src_sock" --source-port "$src_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$wal_now" --relocate-tablespaces \
        --after-backup-sql "INSERT INTO public.self_pitr_ts_items (id, note) VALUES (2, 'after-backup-in-tablespace');" \
        --after-target-sql "INSERT INTO public.self_pitr_ts_items (id, note) VALUES (3, 'after-target-in-tablespace');" \
        --switch-wal --archive-wait "$TIMEOUT" --target-time now \
        --table public.self_pitr_ts_items --expect-rows public.self_pitr_ts_items=2 \
        --verify-sql "SELECT count(*) = 1 FROM pg_tablespace WHERE spcname = 'self_pitr_ts'" \
        --verify-sql "SELECT pg_tablespace_location((SELECT oid FROM pg_tablespace WHERE spcname = 'self_pitr_ts')) LIKE '%/tablespaces/%'" \
        --verify-sql "SELECT pg_relation_filepath('public.self_pitr_ts_items') LIKE 'pg_tblspc/%'" \
        --verify-sql "SELECT pg_relation_filepath('public.self_pitr_ts_items_id_idx') LIKE 'pg_tblspc/%'" \
        --verify-sql "SELECT count(*) = 2 AND sum(id) = 3 AND string_agg(note, ',' ORDER BY id) = 'seed-in-tablespace,after-backup-in-tablespace' FROM public.self_pitr_ts_items" \
        --verify-sql "SELECT count(*) = 0 FROM public.self_pitr_ts_items WHERE id = 3" \
        --port "$ts_port" --timeout "$TIMEOUT" \
        >"$sp_root/self-pitr-tablespace.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 120 "$sp_root/self-pitr-tablespace.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR tablespace scenario failed (rc=$rc; log: $sp_root/self-pitr-tablespace.log)"
        return 1
    fi
    if ! grep -q 'PITR_DRILL_OK source_flavor=pgrust target_flavor=pgrust' "$sp_root/self-pitr-tablespace.log" || \
            ! grep -q 'basebackup=fresh' "$sp_root/self-pitr-tablespace.log" || \
            ! grep -q 'tablespaces=1' "$sp_root/self-pitr-tablespace.log" || \
            ! grep -q 'tablespace map: source=.*/tablespace-src target=.*/tablespaces/' "$sp_root/self-pitr-tablespace.log" || \
            ! grep -q 'after_target_sql=1' "$sp_root/self-pitr-tablespace.log" || \
            ! grep -q 'pg_verifybackup OK' "$sp_root/self-pitr-tablespace.log"; then
        tail -n 120 "$sp_root/self-pitr-tablespace.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR tablespace log missing expected markers (log: $sp_root/self-pitr-tablespace.log)"
        return 1
    fi

    stop_pitr_server

    # --- Negative: failing archive_command times out archive wait (exit 1) ---
    local fail_data="$sp_root/fail-data"
    local fail_sock="$sp_root/fail-socket"
    local fail_wal="$sp_root/fail-wal"
    local fail_log="$sp_root/fail-source.log"
    mkdir -p "$fail_data" "$fail_sock" "$fail_wal" "$sp_root" || {
        CURRENT_DETAIL="cannot create experimental self-PITR archive-failure directories"
        return 1
    }
    if ! cp "$wal_now/$target_wal" "$fail_wal/0000000100000000000000FE"; then
        CURRENT_DETAIL="cannot seed validation fixture in archive-failure WAL directory"
        return 1
    fi
    if ! run_pgrust_initdb "$fail_data" "$sp_root/fail-initdb.log"; then
        tail -n 40 "$sp_root/fail-initdb.log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR archive-failure source initdb failed (log: $sp_root/fail-initdb.log)"
        return 1
    fi
    if ! fail_port=$(choose_other_port "" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR archive-failure source"
        return 1
    fi
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$POSTGRES_BIN" -D "$fail_data" -k "$fail_sock" -p "$fail_port" \
            -c "listen_addresses=" \
            -c "io_method=sync" \
            -c "max_stack_depth=60000" \
            -c "shared_buffers=16MB" \
            -c "wal_level=logical" \
            -c "archive_mode=on" \
            -c "archive_command=false" \
            -c "max_wal_senders=10" \
            -c "max_replication_slots=10"
    ) >>"$fail_log" 2>&1 &
    PITR_SERVER_PID=$!
    if ! wait_for_ready_on "$fail_sock" "$fail_port" "$PITR_SERVER_PID" "$fail_log" "self-PITR archive-failure"; then
        return 1
    fi
    if ! out=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 \
            -h "$fail_sock" -p "$fail_port" -U postgres -d postgres \
            -c "CREATE TABLE public.self_pitr_archive_fail (id bigint PRIMARY KEY); INSERT INTO public.self_pitr_archive_fail (id) VALUES (1);" 2>&1); then
        tail -n 40 "$fail_log" >&2 || true
        CURRENT_DETAIL="experimental self-PITR archive-failure source seed failed: $(one_line "$out")"
        return 1
    fi
    if ! fail_target_port=$(choose_other_port "$fail_port" "${RESTORE_PORT:-}"); then
        CURRENT_DETAIL="could not choose a free port for experimental self-PITR archive-failure target"
        return 1
    fi
    rc=0
    bash "$PITR_SCRIPT" --pg-bin "$SELF_PITR_PG_BIN" \
        --source-host "$fail_sock" --source-port "$fail_port" \
        --source-user postgres --source-db postgres \
        --source-flavor pgrust --target-flavor pgrust --experimental-pgrust \
        --target-pg-bin "$BIN_DIR" --target-pgrust-sharedir "$SHARE_DIR" \
        --wal-archive "$fail_wal" \
        --after-backup-sql "INSERT INTO public.self_pitr_archive_fail (id) VALUES (2);" \
        --switch-wal --archive-wait 2 --target-time now \
        --table public.self_pitr_archive_fail --expect-rows public.self_pitr_archive_fail=2 \
        --verify-sql "SELECT count(*) = 2 FROM public.self_pitr_archive_fail" \
        --port "$fail_target_port" --timeout "$neg_timeout" \
        >"$sp_root/self-pitr-archive-fail.log" 2>&1 || rc=$?
    stop_pitr_server
    if [ "$rc" -ne 1 ]; then
        tail -n 60 "$sp_root/self-pitr-archive-fail.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR archive-failure negative expected exit 1, got $rc (log: $sp_root/self-pitr-archive-fail.log)"
        return 1
    fi
    if ! grep -q 'timed out after 2s waiting for' "$sp_root/self-pitr-archive-fail.log"; then
        tail -n 60 "$sp_root/self-pitr-archive-fail.log" >&2 || true
        CURRENT_DETAIL="experimental pgrust self-PITR archive-failure negative did not fail with archive wait timeout (log: $sp_root/self-pitr-archive-fail.log)"
        return 1
    fi

    CURRENT_DETAIL="experimental pgrust self-PITR passed: fresh time-now rows=3; reused-basebackup target-lsn rows=2; concurrent-writer-during-basebackup fresh time-now with post-target row excluded; pgrcolumnar table DML/flush/concat-compaction time-now rows=5 with post-target row excluded; extra database/schema/sequence + concurrent and post-backup DDL with post-target exclusion; pgrcolumnar by-reference pgrc_archive_parts PITR with archived .pgrc parts; multi-promotion timeline history 1->2->3 (promote 1 archived 00000002.history + timeline-2 WAL and promoted_lsn=$timeline_lsn, second restore via merged archive promoted to timeline 3 with parent/current history files); in-tree SQL-only extension intagg create/use (aggregate+enum view, before/after backup and post-target exclusion); ${libext_note}; large object create/put/append/from_bytea with pre/post-backup bytes and post-target LO excluded; long-running transactions (uncommitted insert+DDL held across backup/target and rolled back after verification excluded; commit-before-target present; commit-after-target excluded); tablespace self_pitr_ts on table+index with pg_basebackup -T relocation under disposable run dir and pgrust target recovery verifying pg_tblspc filepaths + rows; negatives exited 1 as expected (missing-segment recovery failure, early-target row-count mismatch, failing archive_command wait timeout, missing-archive-part, corrupted-archive-part bytes, truncated WAL segment wrong-size, garbage WAL segment FATAL/PANIC, missing timeline history for explicit --target-timeline 2) (NOT production evidence)"
    return 0
}

step_soak() {
    CURRENT_DETAIL="not run by live smoke: long connection/RSS soak requires a sustained hold and pgbench; use scripts/soak/connection_soak.sh (see docs/production/soak-and-connection-testing.md)"
    return 99
}

# ---------------------------------------------------------------------------
# Dry-run planning
# ---------------------------------------------------------------------------
run_dry_run() {
    local modes_display
    modes_display=$(modes_csv)
    printf 'DRY-RUN plan (no server started, no temporary cluster created):\n'
    printf '  modes=%s\n' "$modes_display"
    printf '  initdb: %s -D <mktemp>/data --no-locale --encoding UTF8 -U postgres -A trust\n' "$INITDB_BIN"
    printf '  server: RUST_MIN_STACK=33554432 ulimit -s 65520 %s -D <mktemp>/data -k <socket-dir> -p %s -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB\n' "$POSTGRES_BIN" "${PORT:-<dynamic>}"
    printf '  cleanup: SIGINT/SIGTERM own server pid; remove own temp dirs unless --keep\n'

    if [ "$PREREQ_OK" -eq 1 ]; then
        record_step "prerequisites" "PASS" "postgres=${POSTGRES_VERSION_LINE}; initdb=${INITDB_VERSION_LINE}; psql=${PSQL_VERSION_LINE}; share=$SHARE_DIR" 0 ""
    else
        record_step "prerequisites" "SKIP" "dry-run: prerequisites not satisfied: $PREREQ_MISSING" 0 ""
    fi
    record_step "initdb" "SKIP" "dry-run: would initialize disposable cluster in a mktemp dir with --no-locale --encoding UTF8 -U postgres -A trust" 0 ""
    record_step "server_start" "SKIP" "dry-run: would start pgrust server on unix socket only with dynamic port ${PORT:-<dynamic>}, io_method=sync, max_stack_depth=60000, shared_buffers=16MB" 0 ""

    if mode_enabled core; then
        record_step "core_smoke" "SKIP" "dry-run: would run version/server_encoding, create database/table, insert/select/update/delete, transaction rollback, types/aggregates/join/sort, UTF8 text, and SQL_ASCII encoding gate" 0 ""
    fi
    if mode_enabled columnar; then
        record_step "columnar" "SKIP" "dry-run: would CREATE ACCESS METHOD pgrcolumnar, create columnar table, insert/select/update/delete; unsupported access method would SKIP with exact error" 0 ""
    fi
    if mode_enabled health; then
        record_step "health" "SKIP" "dry-run: would invoke deploy/monitoring/healthcheck.sh --json against the cluster and require status=healthy exit=0" 0 ""
    fi
    if mode_enabled backup-restore; then
        if [ "$PG_TOOLS_OK" -eq 1 ]; then
            record_step "backup-restore" "SKIP" "dry-run: would run backup_logical.sh against pgrust and restore_drill.sh --mode local into disposable native PG18 using $PG_BIN_USE" 0 ""
        else
            record_step "backup-restore" "SKIP" "dry-run: would SKIP backup-restore because official PostgreSQL 18 tools are unavailable: $PG_TOOLS_REASON" 0 ""
        fi
    fi
    if mode_enabled pitr; then
        if [ "$EXPERIMENTAL_PGRUST_PITR" -eq 1 ]; then
            if [ "$PG_TOOLS_OK" -eq 1 ]; then
                record_step "pitr" "SKIP" "dry-run: would attempt experimental pgrust PITR cross-check via pitr_drill.sh --source-flavor pgrust --experimental-pgrust (not production evidence)" 0 ""
            else
                record_step "pitr" "SKIP" "dry-run: would SKIP experimental PITR because official PostgreSQL 18 tools are unavailable: $PG_TOOLS_REASON" 0 ""
            fi
        else
            record_step "pitr" "SKIP" "dry-run: would verify pitr_drill.sh pgrust gate exits 3 and SKIP the gated experimental pgrust PITR path (pass --experimental-pgrust-pitr to opt in)" 0 ""
        fi
    fi
    if mode_enabled self-pitr; then
        if [ "$EXPERIMENTAL_PGRUST_PITR" -eq 1 ]; then
            if [ "$SELF_PITR_PG_TOOLS_OK" -eq 1 ]; then
                record_step "self-pitr" "SKIP" "dry-run: would attempt experimental pgrust self-PITR (pgrust source -> pgrust target, fresh --target-time now + reused-basebackup --target-lsn + concurrent-writer-during-basebackup + pgrcolumnar DML/compaction + extra-database/DDL-during-backup/sequence + pgrcolumnar by-reference pgrc_archive_parts + multi-promotion timeline history 1->2->3 via --promote-archive/--expect-timeline + in-tree SQL-only extension intagg + library-backed extensions pgcrypto/hstore/uuid-ossp via --verify-extension (skipped with exact load error on non-full artifacts unless --require-library-extensions) + large object create/write/append + long-running transactions (abort/commit-before-target/commit-after-target) + tablespace with --relocate-tablespaces pg_basebackup -T mapping and target recovery, plus missing-segment/early-target/archive-failure/missing-archive-part/corrupted-archive-part/truncated-segment/garbage-segment/missing-timeline-history negatives) via pitr_drill.sh --source-flavor pgrust --target-flavor pgrust --experimental-pgrust using $SELF_PITR_PG_BIN (not production evidence)" 0 ""
            else
                record_step "self-pitr" "SKIP" "dry-run: would SKIP experimental self-PITR because official PostgreSQL 18 tools (pg_basebackup, pg_verifybackup, psql) are unavailable: $SELF_PITR_PG_TOOLS_REASON" 0 ""
            fi
        else
            record_step "self-pitr" "SKIP" "dry-run: would verify pitr_drill.sh pgrust self-PITR target gate exits 3 and SKIP the gated path (pass --experimental-pgrust-pitr to opt in)" 0 ""
        fi
    fi
    if mode_enabled supervisor; then
        record_step "supervisor" "SKIP" "dry-run: would run deploy/supervisor/pgrust-supervisor.sh --check against the disposable cluster (no server start under supervisor)" 0 ""
    fi
    if mode_enabled soak; then
        record_step "soak" "SKIP" "dry-run: soak mode is SKIPped by this harness; run scripts/soak/connection_soak.sh separately for connection/RSS soak" 0 ""
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_EPOCH=$(date +%s)

if [ -n "$BIN_DIR_OPT" ]; then
    resolve_bin_dir "$BIN_DIR_OPT"
elif [ -n "$BIN_DIR_FROM_ENV" ]; then
    resolve_bin_dir "$BIN_DIR_FROM_ENV"
else
    resolve_bin_dir "$ROOT_DIR/target/release"
fi
resolve_pgrust_paths
resolve_pg_tools
resolve_report_paths
REPORTS_READY=1

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$DRY_RUN" -eq 1 ]; then
    PORT=$(choose_free_port) || PORT=""
    print_config
    run_dry_run
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 0
fi

if [ "$PREREQ_OK" -ne 1 ]; then
    # Still write a structured report with the prerequisite failure.
    RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-live-drills.XXXXXX") || die "cannot create temporary run directory"
    STEP_LOG_DIR="$RUN_DIR/logs"
    mkdir -p "$STEP_LOG_DIR"
    PORT=$(choose_free_port) || PORT="0"
    print_config
    run_step "prerequisites" step_prerequisites
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 1
fi

RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-live-drills.XXXXXX") || die "cannot create temporary run directory"
STEP_LOG_DIR="$RUN_DIR/logs"
mkdir -p "$STEP_LOG_DIR" "$RUN_DIR/data" "$RUN_DIR/sql" "$RUN_DIR/backups"
if [ -d /tmp ] && [ -w /tmp ]; then
    SOCKET_DIR=$(mktemp -d "/tmp/pgrust-live-sock.XXXXXX") || {
        SOCKET_DIR="$RUN_DIR/sock"
        mkdir -p "$SOCKET_DIR"
    }
else
    SOCKET_DIR="$RUN_DIR/sock"
    mkdir -p "$SOCKET_DIR"
fi
DATA_DIR="$RUN_DIR/data"
SERVER_LOG="$RUN_DIR/logs/server.log"
PID_FILE="$RUN_DIR/server.pid"
PORT=$(choose_free_port) || die "could not select a free TCP port"
print_config

run_step "prerequisites" step_prerequisites
if [ "$LAST_STEP_STATUS" != "PASS" ]; then
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 1
fi

run_step "initdb" step_initdb
if [ "$LAST_STEP_STATUS" != "PASS" ]; then
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 1
fi

run_step "server_start" step_server_start
if [ "$LAST_STEP_STATUS" != "PASS" ]; then
    if ! write_reports; then
        die "failed to write reports"
    fi
    exit 1
fi

if mode_enabled core; then
    run_step "core_version" step_core_version
    run_step "core_dml" step_core_dml
    run_step "core_transaction" step_core_transaction
    run_step "core_types" step_core_types
    run_step "core_encoding_gate" step_core_encoding_gate
fi
if mode_enabled columnar; then
    run_step "columnar" step_columnar
fi
if mode_enabled health; then
    run_step "health" step_health
fi
if mode_enabled backup-restore; then
    run_step "backup-restore" step_backup_restore
fi
if mode_enabled pitr; then
    run_step "pitr" step_pitr
fi
if mode_enabled self-pitr; then
    run_step "self-pitr" step_self_pitr
fi
if mode_enabled supervisor; then
    run_step "supervisor" step_supervisor
fi
if mode_enabled soak; then
    run_step "soak" step_soak
fi

if ! write_reports; then
    die "failed to write reports"
fi
if [ "$REPORT_FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
