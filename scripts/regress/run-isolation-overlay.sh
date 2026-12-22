#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
# run-isolation-overlay.sh — compile and run the vendored PostgreSQL 18
# isolation harness against a disposable live pgrust cluster.
#
# The vendored reference tree is never modified.  A shadow input directory is
# assembled in a temporary work directory from:
#   crates/postgres-18.6-reference/src/test/isolation/{specs,expected}
#   regress/isolation-overlay/{specs,expected,schedule.extra}
# (overlay files replace same-named vendor files, and schedule.extra is
# appended to the vendor isolation_schedule for the default "full" schedule).
#
# isolationtester and pg_isolation_regress are compiled in the temporary work
# directory from the vendored C sources.  Generated parser/scanner files and
# pg_config_paths.h stay in the temporary build directory.  Only the system
# PostgreSQL 18 headers and frontend libraries (libpgcommon, libpgport, libpq)
# are used; no Rust build and no network access are needed.
#
# Bash 3.2 compatible (macOS and Linux); no associative arrays.
#
# Exit codes: 0 all executed tests passed (or dry-run / pass with skips),
#             1 any test failed, no runnable tests, or harness/runtime error,
#             2 usage error.

set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)

REF_DIR="$ROOT_DIR/crates/postgres-18.6-reference"
ISO_DIR="$REF_DIR/src/test/isolation"
REGRESS_DIR="$REF_DIR/src/test/regress"
OVERLAY_DIR="$ROOT_DIR/regress/isolation-overlay"

# Options and resolved configuration.
BIN_DIR_OPT=""
BIN_DIR_FROM_ENV="${PGRUST_BIN_DIR:-}"
BIN_DIR=""
PG_BIN_OPT=""
PG_BIN_FROM_ENV="${PG_BIN:-}"
PG_CONFIG=""
PG_VERSION_LINE=""
PG_MAJOR=""
PG_INCLUDEDIR=""
PG_INCLUDEDIR_SERVER=""
PG_LIBDIR=""
PG_PKGLIBDIR=""
WORK_DIR_OPT=""
WORK_DIR=""
WORK_DIR_PREEXISTED=0
TESTS_RAW=""
TESTS_NORMALIZED=""
SCHEDULE_ARG="full"
SCHEDULE_MODE="full"
SCHEDULE_FILE=""
TIMEOUT=60
STEP_TIMEOUT=30
KEEP=0
DRY_RUN=0
PG_PRELUDE_MODE="auto"
USE_PRELUDE=0
PGRC_PRELUDE_APPLIED=0
PRELUDE_SQL_FILE=""
REPORT_FILE="${PGRUST_ISOLATION_REPORT:-}"

# Runtime state.
RUN_DIR=""
SHADOW_DIR=""
BUILD_DIR=""
TOOLS_DIR=""
LOG_DIR=""
DATA_DIR=""
SOCKET_DIR=""
SERVER_LOG=""
SERVER_PID=""
PORT=""
SHARE_DIR=""
POSTGRES_BIN=""
INITDB_BIN=""
PSQL_BIN=""
POSTGRES_VERSION_LINE=""
INITDB_VERSION_LINE=""
PSQL_VERSION_LINE=""
SERVER_VERSION_LINE=""
CC_BIN=""
BISON_BIN=""
FLEX_BIN=""
TOOL_BUILD_METHOD=""
LINK_LIBS_USED=""
SHADOW_SPECS_COUNT=0
SHADOW_EXPECTED_COUNT=0
SELECTED_COUNT=0
RUNNABLE_COUNT=0
PRESKIP_COUNT=0
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
UNREPORTED_COUNT=0
TEST_RC=0
OVERALL_STATUS="DRY_RUN"
EXIT_STATUS=0
STAGE="init"
STAGE_DETAIL=""
START_EPOCH=0
END_EPOCH=0
SELECTED_LIST=""
PASSED_NAMES=""
FAILED_NAMES=""
EFFECTIVE_SCHEDULE=""
RUNNABLE_LIST=""
SKIP_LOG=""
TEST_RUN_LOG=""
TEST_OUTPUT_DIR=""

usage() {
    cat <<'EOF'
Usage: run-isolation-overlay.sh [options]

Compile the vendored PostgreSQL 18 isolation tools in a temporary directory,
assemble a shadow input tree (vendor + regress/isolation-overlay), start a
throwaway pgrust cluster, and run isolation tests against it.  The vendor
reference tree is never modified.

Options:
  --bin-dir DIR           Directory containing pgrust postgres, initdb and psql
                          plus the staged share/ tree beside them (or
                          ../share/postgresql/). Default: $PGRUST_BIN_DIR if set,
                          otherwise target/release under the repository root.
                          Relative paths resolve from the current directory.
  --pg-bin DIR            Directory of official PostgreSQL 18 tools/headers
                          (looks for pg_config in DIR, else on PATH). Used to
                          locate PG18 headers and libpgcommon/libpgport/libpq.
                          Default: $PG_BIN if set, else pg_config on PATH.
  --work-dir DIR          Parent/base directory for the temporary run tree, or
                          an existing empty directory to use as the run tree.
                          Default: a fresh mktemp -d under $TMPDIR or /tmp.
                          The run tree is removed on exit unless --keep.
  --tests LIST            Comma- or space-separated test names to run instead of
                          a schedule (e.g. --tests pgrc-compact-epq,pgrc-dd).
                          Mutually exclusive with --schedule.
  --schedule ARG          full (default): vendor isolation_schedule plus
                          regress/isolation-overlay/schedule.extra;
                          overlay: schedule.extra only;
                          vendor: vendor isolation_schedule only;
                          or a path to a custom schedule file.
  --timeout SECONDS       Cluster readiness timeout and desired per-step
                          isolationtester timeout in seconds (default 60).
                          Exported as PG_TEST_TIMEOUT_DEFAULT=SECONDS/2.
  --keep                  Keep the temporary work tree, logs, results and
                          unix socket directory after shutdown.
  --pgrc-prelude          Force the pgrcolumnar prelude: create the user-minted
                          pgrcolumnar access method and pgrc_flush/pgrc_compact/
                          pgrc_tombstones/pgrc_seal helpers in isolation_regression
                          before tests (needed by pgrc-* overlay specs).
  --no-pgrc-prelude       Disable the prelude (raw vendor+overlay environment;
                          pgrc-* specs will fail at CREATE TABLE ... USING
                          pgrcolumnar).
  --report FILE           Markdown report path (default:
                          $PGRUST_ISOLATION_REPORT if set, else
                          ${TMPDIR:-/tmp}/pgrust-isolation-overlay-report.md).
  --dry-run, --check      Validate options/paths/tools, print resolved config
                          and selected tests, write a DRY_RUN report, and exit
                          0 without creating a cluster or running tests.
  -h, --help              Show this help and exit 0.

Environment:
  PGRUST_BIN_DIR, PGRUST_PGSHAREDIR, PGRUST_TZDIR, PG_BIN,
  PGRUST_ISOLATION_REPORT, TMPDIR.

Runtime baseline:
  * Disposable cluster under the run tree; unix socket only; dynamic free TCP
    port; trust auth; initdb --no-locale --encoding UTF8 -U postgres -A trust;
    RUST_MIN_STACK=33554432; ulimit -s 65520; -c io_method=sync
    -c max_stack_depth=60000 -c shared_buffers=16MB.
  * pg_isolation_regress runs with --use-existing omitted, so it creates and
    drops the isolation_regression database through pgrust psql, unless the
    pgrcolumnar prelude is active (auto for selected pgrc-* tests).  Failures
    are reported with test names and diffs; expected outputs are never
    rewritten.
  * Cleanup stops only the server process started by this script and removes
    only its own temporary work/socket directories unless --keep is given.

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

abs_dir() {
    local p="$1"
    if [ -d "$p" ]; then
        ( cd "$p" && pwd -P )
    else
        case "$p" in
            /*) printf '%s\n' "$p" ;;
            *) printf '%s/%s\n' "$(pwd -P)" "$p" ;;
        esac
    fi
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
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR_OPT="$2"
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR_OPT="${1#*=}"
            shift
            ;;
        --tests)
            need_value "$1" "$#"
            TESTS_RAW="$TESTS_RAW $2"
            shift 2
            ;;
        --tests=*)
            TESTS_RAW="$TESTS_RAW ${1#*=}"
            shift
            ;;
        --schedule)
            need_value "$1" "$#"
            SCHEDULE_ARG="$2"
            shift 2
            ;;
        --schedule=*)
            SCHEDULE_ARG="${1#*=}"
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
        --pgrc-prelude)
            PG_PRELUDE_MODE="on"
            shift
            ;;
        --no-pgrc-prelude)
            PG_PRELUDE_MODE="off"
            shift
            ;;
        --dry-run|--check)
            DRY_RUN=1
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
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected argument: $1"
            ;;
    esac
done

if ! is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be a positive integer (got '$TIMEOUT')"
fi
STEP_TIMEOUT=$((TIMEOUT / 2))
if [ "$STEP_TIMEOUT" -lt 1 ]; then
    STEP_TIMEOUT=1
fi

TESTS_NORMALIZED=$(printf '%s' "$TESTS_RAW" | tr ',' ' ')
if [ -n "$TESTS_NORMALIZED" ]; then
    if [ "$SCHEDULE_ARG" != "full" ]; then
        usage_error "--tests and --schedule are mutually exclusive"
    fi
    SCHEDULE_MODE="tests"
else
    case "$SCHEDULE_ARG" in
        full) SCHEDULE_MODE="full" ;;
        overlay) SCHEDULE_MODE="overlay" ;;
        vendor) SCHEDULE_MODE="vendor" ;;
        *)
            SCHEDULE_MODE="file"
            SCHEDULE_FILE="$SCHEDULE_ARG"
            case "$SCHEDULE_FILE" in
                /*) ;;
                *) SCHEDULE_FILE="$(pwd -P)/$SCHEDULE_FILE" ;;
            esac
            if [ ! -f "$SCHEDULE_FILE" ] || [ ! -r "$SCHEDULE_FILE" ]; then
                usage_error "--schedule file is not readable: $SCHEDULE_FILE"
            fi
            ;;
    esac
fi

if [ -z "$REPORT_FILE" ]; then
    REPORT_FILE="${TMPDIR:-/tmp}/pgrust-isolation-overlay-report.md"
fi
case "$REPORT_FILE" in
    /*) ;;
    *) REPORT_FILE="$(pwd -P)/$REPORT_FILE" ;;
esac
REPORT_DIR=$(dirname "$REPORT_FILE")
if [ ! -d "$REPORT_DIR" ]; then
    mkdir -p -- "$REPORT_DIR" || die "cannot create report directory: $REPORT_DIR"
fi
if [ ! -w "$REPORT_DIR" ]; then
    die "report directory is not writable: $REPORT_DIR"
fi
if [ -e "$REPORT_FILE" ] && [ ! -w "$REPORT_FILE" ]; then
    die "report file is not writable: $REPORT_FILE"
fi

# ---------------------------------------------------------------------------
# Resolution and prerequisite checks
# ---------------------------------------------------------------------------
resolve_bin_dir() {
    local raw="$1"
    if [ -d "$raw" ]; then
        BIN_DIR=$(abs_dir "$raw")
    else
        BIN_DIR=$(abs_dir "$raw")
    fi
}

if [ -n "$BIN_DIR_OPT" ]; then
    resolve_bin_dir "$BIN_DIR_OPT"
elif [ -n "$BIN_DIR_FROM_ENV" ]; then
    resolve_bin_dir "$BIN_DIR_FROM_ENV"
else
    resolve_bin_dir "$ROOT_DIR/target/release"
fi

resolve_pg_config() {
    local candidate=""
    if [ -n "$PG_BIN_OPT" ] && [ -x "$PG_BIN_OPT/pg_config" ]; then
        candidate="$PG_BIN_OPT/pg_config"
    elif [ -n "$PG_BIN_FROM_ENV" ] && [ -x "$PG_BIN_FROM_ENV/pg_config" ]; then
        candidate="$PG_BIN_FROM_ENV/pg_config"
    elif command -v pg_config >/dev/null 2>&1; then
        candidate=$(command -v pg_config)
    fi
    if [ -n "$candidate" ]; then
        PG_CONFIG="$candidate"
        PG_VERSION_LINE=$("$PG_CONFIG" --version 2>/dev/null | head -n 1 || true)
        PG_MAJOR=$(printf '%s' "$PG_VERSION_LINE" | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
        PG_INCLUDEDIR=$("$PG_CONFIG" --includedir 2>/dev/null || true)
        PG_INCLUDEDIR_SERVER=$("$PG_CONFIG" --includedir-server 2>/dev/null || true)
        PG_LIBDIR=$("$PG_CONFIG" --libdir 2>/dev/null || true)
        PG_PKGLIBDIR=$("$PG_CONFIG" --pkglibdir 2>/dev/null || true)
    fi
}

resolve_pgrust_paths() {
    POSTGRES_BIN="$BIN_DIR/postgres"
    INITDB_BIN="$BIN_DIR/initdb"
    PSQL_BIN="$BIN_DIR/psql"
    SHARE_DIR=""
    if [ -n "${PGRUST_PGSHAREDIR:-}" ] && [ -f "${PGRUST_PGSHAREDIR%/}/postgres.bki" ]; then
        SHARE_DIR=$(abs_dir "${PGRUST_PGSHAREDIR%/}")
    elif [ -f "$BIN_DIR/share/postgres.bki" ]; then
        SHARE_DIR=$(abs_dir "$BIN_DIR/share")
    elif [ -f "$BIN_DIR/../share/postgresql/postgres.bki" ]; then
        SHARE_DIR=$(abs_dir "$BIN_DIR/../share/postgresql")
    fi
    if [ -x "$POSTGRES_BIN" ]; then
        POSTGRES_VERSION_LINE=$("$POSTGRES_BIN" --version 2>&1 | head -n 1 || true)
    fi
    if [ -x "$INITDB_BIN" ]; then
        INITDB_VERSION_LINE=$("$INITDB_BIN" --version 2>&1 | head -n 1 || true)
    fi
    if [ -x "$PSQL_BIN" ]; then
        PSQL_VERSION_LINE=$("$PSQL_BIN" --version 2>&1 | head -n 1 || true)
    fi
}

resolve_toolchain() {
    CC_BIN=""
    BISON_BIN=""
    FLEX_BIN=""
    if command -v cc >/dev/null 2>&1; then
        CC_BIN=$(command -v cc)
    elif command -v gcc >/dev/null 2>&1; then
        CC_BIN=$(command -v gcc)
    elif command -v clang >/dev/null 2>&1; then
        CC_BIN=$(command -v clang)
    fi
    if command -v bison >/dev/null 2>&1; then
        BISON_BIN=$(command -v bison)
    fi
    if command -v flex >/dev/null 2>&1; then
        FLEX_BIN=$(command -v flex)
    fi
}

resolve_pg_config
resolve_pgrust_paths
resolve_toolchain

# Compute the missing prerequisite list.  Dry-run reports them but still exits
# 0; a live run refuses to start.
MISSING_PREREQS=""
add_missing() {
    if [ -n "$MISSING_PREREQS" ]; then
        MISSING_PREREQS="$MISSING_PREREQS; $1"
    else
        MISSING_PREREQS="$1"
    fi
}

if [ ! -d "$ISO_DIR/specs" ] || [ ! -d "$ISO_DIR/expected" ]; then
    add_missing "vendored isolation tree missing: $ISO_DIR"
fi
if [ ! -d "$OVERLAY_DIR/specs" ] || [ ! -d "$OVERLAY_DIR/expected" ] || [ ! -f "$OVERLAY_DIR/schedule.extra" ]; then
    add_missing "overlay tree incomplete: $OVERLAY_DIR"
fi
if [ -z "$CC_BIN" ]; then
    add_missing "C compiler not found (cc/gcc/clang)"
fi
if [ -z "$BISON_BIN" ]; then
    add_missing "bison not found"
fi
if [ -z "$FLEX_BIN" ]; then
    add_missing "flex not found"
fi
if [ -z "$PG_CONFIG" ]; then
    add_missing "pg_config not found (use --pg-bin or put PG18 pg_config on PATH)"
else
    if [ "$PG_MAJOR" != "18" ]; then
        add_missing "pg_config is not PostgreSQL 18: ${PG_VERSION_LINE:-unknown} ($PG_CONFIG)"
    fi
    if [ -z "$PG_INCLUDEDIR_SERVER" ] || [ ! -f "$PG_INCLUDEDIR_SERVER/postgres_fe.h" ]; then
        add_missing "PostgreSQL server headers not found under ${PG_INCLUDEDIR_SERVER:-<unset>} (postgres_fe.h missing)"
    fi
    if [ -z "$PG_LIBDIR" ] || [ ! -d "$PG_LIBDIR" ]; then
        add_missing "PostgreSQL libdir not found: ${PG_LIBDIR:-<unset>}"
    fi
fi
if [ ! -x "$POSTGRES_BIN" ]; then
    add_missing "pgrust postgres binary missing or not executable: $POSTGRES_BIN"
fi
if [ ! -x "$INITDB_BIN" ]; then
    add_missing "pgrust initdb binary missing or not executable: $INITDB_BIN"
fi
if [ ! -x "$PSQL_BIN" ]; then
    add_missing "pgrust psql binary missing or not executable: $PSQL_BIN"
fi
if [ -z "$SHARE_DIR" ]; then
    add_missing "pgrust share tree not found (postgres.bki missing beside binary; set PGRUST_PGSHAREDIR)"
fi
if [ -x "$POSTGRES_BIN" ] && [ -x "$INITDB_BIN" ]; then
    case "$POSTGRES_VERSION_LINE" in
        *pgrust*|*PGRUST*) ;;
        *) add_missing "postgres does not identify as pgrust: ${POSTGRES_VERSION_LINE:-?}" ;;
    esac
    case "$INITDB_VERSION_LINE" in
        *pgrust*|*PGRUST*) ;;
        *) add_missing "initdb does not identify as pgrust: ${INITDB_VERSION_LINE:-?}" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Schedule / test selection helpers
# ---------------------------------------------------------------------------
emit_schedule_tests() {
    case "$SCHEDULE_MODE" in
        overlay)
            awk '/^[ \t]*test:/ { for (i = 2; i <= NF; i++) print $i }' "$OVERLAY_DIR/schedule.extra"
            ;;
        vendor)
            awk '/^[ \t]*test:/ { for (i = 2; i <= NF; i++) print $i }' "$ISO_DIR/isolation_schedule"
            ;;
        file)
            awk '/^[ \t]*test:/ { for (i = 2; i <= NF; i++) print $i }' "$SCHEDULE_FILE"
            ;;
        full|*)
            {
                awk '/^[ \t]*test:/ { for (i = 2; i <= NF; i++) print $i }' "$ISO_DIR/isolation_schedule"
                awk '/^[ \t]*test:/ { for (i = 2; i <= NF; i++) print $i }' "$OVERLAY_DIR/schedule.extra"
            }
            ;;
    esac
}

selected_test_names() {
    if [ "$SCHEDULE_MODE" = "tests" ]; then
        printf '%s' "$TESTS_NORMALIZED" | tr -s ' ' '\n' | sed '/^$/d'
    else
        emit_schedule_tests
    fi
}

has_expected_variant() {
    local root="$1" t="$2" f
    for f in "$root/expected/$t"_*.out; do
        if [ -f "$f" ]; then
            return 0
        fi
    done
    return 1
}

dryrun_test_skip_reason() {
    local t="$1"
    if [ ! -f "$OVERLAY_DIR/specs/$t.spec" ] && [ ! -f "$ISO_DIR/specs/$t.spec" ]; then
        printf '%s' "missing spec"
        return 0
    fi
    if [ ! -f "$OVERLAY_DIR/expected/$t.out" ] && [ ! -f "$ISO_DIR/expected/$t.out" ]; then
        if has_expected_variant "$OVERLAY_DIR" "$t" || has_expected_variant "$ISO_DIR" "$t"; then
            printf '%s' "missing canonical expected output (only a variant expected file exists)"
        else
            printf '%s' "missing expected output"
        fi
        return 0
    fi
    printf '%s' ""
}

live_test_skip_reason() {
    local t="$1"
    if [ ! -f "$SHADOW_DIR/input/specs/$t.spec" ]; then
        printf '%s' "missing spec"
        return 0
    fi
    if [ ! -f "$SHADOW_DIR/input/expected/$t.out" ]; then
        if has_expected_variant "$SHADOW_DIR/input" "$t"; then
            printf '%s' "missing canonical expected output (only a variant expected file exists)"
        else
            printf '%s' "missing expected output"
        fi
        return 0
    fi
    printf '%s' ""
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------
append_limited_file() {
    local file="$1" limit="$2" marker="$3"
    if [ ! -f "$file" ]; then
        printf '%s\n' "(not present: $file)"
        return 0
    fi
    local lines
    lines=$(wc -l < "$file" | tr -d '[:space:]')
    if [ "$lines" -le "$limit" ]; then
        cat "$file"
    else
        head -n "$limit" "$file"
        printf '\n... (%s truncated; %s lines total; %s)\n' "$marker" "$lines" "$file"
    fi
}

write_report() {
    local report_dir report_tmp
    report_dir=$(dirname "$REPORT_FILE")
    mkdir -p -- "$report_dir" 2>/dev/null || true
    report_tmp="$REPORT_FILE.tmp.$$"
    {
        printf '# pgrust isolation/regression run report\n\n'
        printf -- '- Generated: %s UTC\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf -- '- Host: `%s`\n' "$(uname -a | tr -d '\r')"
        printf -- '- Repository: `%s`\n' "$ROOT_DIR"
        if command -v git >/dev/null 2>&1; then
            local commit
            commit=$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || true)
            if [ -n "$commit" ]; then
                printf -- '- Repository commit: `%s`\n' "$commit"
            fi
        fi
        printf -- '- Outcome: **%s** (exit %s)\n' "$OVERALL_STATUS" "$EXIT_STATUS"
        printf -- '- Stage: `%s`%s\n' "$STAGE" "$(if [ -n "$STAGE_DETAIL" ]; then printf ' — %s' "$STAGE_DETAIL"; fi)"
        printf -- '- Schedule mode: `%s`%s\n' "$SCHEDULE_MODE" "$(if [ "$SCHEDULE_MODE" = "file" ]; then printf ' (`%s`)' "$SCHEDULE_FILE"; fi)"
        printf -- '- Timeout: %ss (PG_TEST_TIMEOUT_DEFAULT=%s)\n' "$TIMEOUT" "$STEP_TIMEOUT"
        printf -- '- pgrcolumnar prelude: %s\n' "$(if [ "$USE_PRELUDE" -eq 1 ]; then printf 'yes (mode=%s, %s)' "$PG_PRELUDE_MODE" "$(if [ "$PGRC_PRELUDE_APPLIED" -eq 1 ]; then printf applied; else printf planned; fi)"; else printf 'no (mode=%s)' "$PG_PRELUDE_MODE"; fi)"
        printf -- '- Bin dir: `%s`\n' "$BIN_DIR"
        printf -- '- pgrust postgres: `%s`\n' "${POSTGRES_VERSION_LINE:-<unavailable>}"
        printf -- '- pgrust initdb: `%s`\n' "${INITDB_VERSION_LINE:-<unavailable>}"
        printf -- '- pgrust psql: `%s`\n' "${PSQL_VERSION_LINE:-<unavailable>}"
        printf -- '- pgrust share dir: `%s`\n' "${SHARE_DIR:-<not found>}"
        printf -- '- Official PG toolchain: `%s` (%s)\n' "${PG_CONFIG:-<not found>}" "${PG_VERSION_LINE:-unknown}"
        printf -- '- PG include/lib dirs: `%s`, `%s`, `%s`\n' "${PG_INCLUDEDIR:-?}" "${PG_INCLUDEDIR_SERVER:-?}" "${PG_LIBDIR:-?}"
        printf -- '- Server version: `%s`\n' "${SERVER_VERSION_LINE:-<not started>}"
        if [ -n "$PORT" ]; then
            printf -- '- Cluster: unix socket `%s`, port `%s` (listen_addresses=%s)\n' "${SOCKET_DIR:-?}" "$PORT" "''"
        fi
        if [ -n "$RUN_DIR" ]; then
            printf -- '- Work dir: `%s` (%s)\n' "$RUN_DIR" "$(if [ "$KEEP" -eq 1 ]; then printf kept; else printf removed-on-exit; fi)"
        fi
        printf -- '- Report: `%s`\n' "$REPORT_FILE"
        printf '\n## Summary\n\n'
        printf '| Selected | Runnable | Passed | Failed | Skipped | Tool exit |\n'
        printf '|---:|---:|---:|---:|---:|---:|\n'
        printf '| %s | %s | %s | %s | %s | %s |\n' \
            "$SELECTED_COUNT" "$RUNNABLE_COUNT" "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT" "$TEST_RC"
        printf '\n'
        if [ -n "$MISSING_PREREQS" ]; then
            printf '### Missing prerequisites\n\n'
            printf -- '- %s\n' "$MISSING_PREREQS"
            printf '\n'
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '### Dry-run\n\n'
            printf 'No cluster was started, no tools were compiled, and no tests were executed. Planned runnable tests: %s; selected tests skipped for missing spec/expected output: %s.\n\n' "$RUNNABLE_COUNT" "$PRESKIP_COUNT"
        fi
        if [ -n "$TOOL_BUILD_METHOD" ]; then
            printf '## Tool build\n\n%s\n\n' "$TOOL_BUILD_METHOD"
        fi
        if [ -n "$FAILED_NAMES" ]; then
            printf '## Failed tests\n\n'
            printf '%s\n' "$FAILED_NAMES" | sed '/^$/d' | sed 's/^/- /'
            printf '\n'
        else
            printf '## Failed tests\n\nNone.\n\n'
        fi
        if [ -f "${SKIP_LOG:-}" ] && [ -s "${SKIP_LOG:-}" ]; then
            printf '## Skipped tests\n\n'
            while IFS="$(printf '\t')" read -r skip_name skip_reason; do
                [ -n "$skip_name" ] || continue
                printf -- '- `%s` — %s\n' "$skip_name" "$skip_reason"
            done < "$SKIP_LOG"
            printf '\n'
        fi
        if [ -n "$PASSED_NAMES" ] && [ "$DRY_RUN" -ne 1 ]; then
            printf '## Passed tests\n\n'
            printf '%s\n' "$PASSED_NAMES" | sed '/^$/d' | sed 's/^/- /'
            printf '\n'
        fi
        if [ -f "${TEST_OUTPUT_DIR:-/nonexistent}/regression.diffs" ] && [ -s "${TEST_OUTPUT_DIR:-/nonexistent}/regression.diffs" ]; then
            printf '## Output diffs\n\n'
            printf '```diff\n'
            append_limited_file "$TEST_OUTPUT_DIR/regression.diffs" 400 "diff excerpt"
            printf '```\n\n'
        elif [ "$DRY_RUN" -ne 1 ] && [ "$STAGE" = "run" ]; then
            printf '## Output diffs\n\nNone.\n\n'
        fi
        if [ -n "${TEST_RUN_LOG:-}" ] && [ -f "$TEST_RUN_LOG" ]; then
            printf '## pg_isolation_regress log\n\n'
            printf '```text\n'
            append_limited_file "$TEST_RUN_LOG" 300 "log excerpt"
            printf '```\n\n'
        fi
        if [ -n "$STAGE_DETAIL" ] && [ "$STAGE" != "run" ]; then
            printf '## Failure detail\n\n%s\n\n' "$STAGE_DETAIL"
            if [ -n "${LOG_DIR:-}" ]; then
                local lf
                for lf in "$LOG_DIR/compile.log" "$LOG_DIR/link.log" "$LOG_DIR/shadow.log" "$LOG_DIR/initdb.log" "$LOG_DIR/server.log" "$LOG_DIR/prelude_db.log"; do
                    if [ -f "$lf" ] && [ -s "$lf" ]; then
                        printf '### `%s` tail\n\n```text\n' "$(basename "$lf")"
                        tail -n 60 "$lf"
                        printf '```\n\n'
                    fi
                done
            fi
        fi
        if [ -n "${LOG_DIR:-}" ] && [ -d "$LOG_DIR" ] && [ "$KEEP" -eq 1 ]; then
            printf '## Artifacts\n\n'
            printf -- '- Logs: `%s`\n' "$LOG_DIR"
            if [ -n "$PRELUDE_SQL_FILE" ] && [ -f "$PRELUDE_SQL_FILE" ]; then
                printf -- '- Prelude SQL: `%s`\n' "$PRELUDE_SQL_FILE"
            fi
            printf -- '- Output/results: `%s`\n' "${TEST_OUTPUT_DIR:-$RUN_DIR/output}"
            printf -- '- Shadow input tree: `%s`\n' "${SHADOW_DIR:-<not built>}"
            printf '\n'
        fi
    } > "$report_tmp"
    mv -f "$report_tmp" "$REPORT_FILE"
}

# ---------------------------------------------------------------------------
# Process / cluster cleanup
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

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_server
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            printf '%s: keeping run directory: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        elif [ "$WORK_DIR_PREEXISTED" -eq 1 ]; then
            find "$RUN_DIR" -mindepth 1 -exec rm -rf -- {} + 2>/dev/null || true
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
# Toolchain compilation
# ---------------------------------------------------------------------------
sanitize_pg_flags() {
    # Parse pg_config flag output, dropping -isysroot pairs that point at a
    # nonexistent SDK directory (seen with some Homebrew builds whose recorded
    # SDK path is not installed).  Results are appended to global arrays.
    local raw="$1" kind="$2"
    local tok next
    # shellcheck disable=SC2086
    set -- $raw
    while [ $# -gt 0 ]; do
        tok="$1"
        case "$tok" in
            -isysroot)
                if [ $# -ge 2 ]; then
                    next="$2"
                    if [ -d "$next" ]; then
                        if [ "$kind" = "cpp" ]; then CFLAGS+=("-isysroot" "$next"); else LDFLAGS+=("-isysroot" "$next"); fi
                    fi
                    shift 2
                else
                    shift
                fi
                ;;
            *)
                if [ "$kind" = "cpp" ]; then CFLAGS+=("$tok"); else LDFLAGS+=("$tok"); fi
                shift
                ;;
        esac
    done
}

compile_tools() {
    local rc=0
    BUILD_DIR="$RUN_DIR/build"
    TOOLS_DIR="$RUN_DIR/tools"
    mkdir -p "$BUILD_DIR" "$TOOLS_DIR" "$LOG_DIR"
    : > "$LOG_DIR/compile.log"

    if ! "$BISON_BIN" -d -o "$BUILD_DIR/specparse.c" "$ISO_DIR/specparse.y" >>"$LOG_DIR/compile.log" 2>&1; then
        STAGE_DETAIL="bison failed on $ISO_DIR/specparse.y (log: $LOG_DIR/compile.log)"
        return 1
    fi
    if ! "$FLEX_BIN" -o "$BUILD_DIR/specscanner.c" "$ISO_DIR/specscanner.l" >>"$LOG_DIR/compile.log" 2>&1; then
        STAGE_DETAIL="flex failed on $ISO_DIR/specscanner.l (log: $LOG_DIR/compile.log)"
        return 1
    fi

    local host_tuple
    host_tuple=$("$CC_BIN" -dumpmachine 2>/dev/null | head -n 1 || true)
    if [ -z "$host_tuple" ]; then
        host_tuple=$(uname -s | tr '[:upper:]' '[:lower:]')
    fi
    {
        printf '/* generated by %s in a temporary build directory */\n' "$SCRIPT_NAME"
        printf '#define PGBINDIR "%s"\n' "$BIN_DIR"
        printf '#define PKGLIBDIR "%s"\n' "$PG_LIBDIR"
        printf '#define PG_LIBDIR "%s"\n' "$PG_LIBDIR"
        printf '#define HOST_TUPLE "%s"\n' "$host_tuple"
        printf '#define SHELLPROG "/bin/sh"\n'
    } > "$BUILD_DIR/pg_config_paths.h"

    CFLAGS=(-g -O0 -I"$BUILD_DIR" -I"$ISO_DIR" -I"$REGRESS_DIR" -I"$PG_INCLUDEDIR_SERVER")
    if [ -d "$PG_INCLUDEDIR/internal" ]; then
        CFLAGS+=(-I"$PG_INCLUDEDIR/internal")
    fi
    CFLAGS+=(-I"$PG_INCLUDEDIR")
    LDFLAGS=(-g)
    # Debian/Ubuntu packages install libpq in --libdir but the static
    # libpgcommon/libpgport archives in --pkglibdir; search both when they
    # differ (same directory or unset on Homebrew/macOS).
    LIBDIR_FLAGS=(-L"$PG_LIBDIR")
    if [ -n "$PG_PKGLIBDIR" ] && [ "$PG_PKGLIBDIR" != "$PG_LIBDIR" ]; then
        if [ -d "$PG_PKGLIBDIR" ]; then
            LIBDIR_FLAGS+=(-L"$PG_PKGLIBDIR")
        fi
    fi
    sanitize_pg_flags "$("$PG_CONFIG" --cppflags 2>/dev/null || true)" cpp
    sanitize_pg_flags "$("$PG_CONFIG" --ldflags 2>/dev/null || true)" ld

    local src obj
    for src in "$ISO_DIR/isolationtester.c" "$BUILD_DIR/specparse.c" "$BUILD_DIR/specscanner.c" "$REGRESS_DIR/pg_regress.c" "$ISO_DIR/isolation_main.c"; do
        case "$src" in
            */isolationtester.c) obj="$BUILD_DIR/isolationtester.o" ;;
            */specparse.c) obj="$BUILD_DIR/specparse.o" ;;
            */specscanner.c) obj="$BUILD_DIR/specscanner.o" ;;
            */pg_regress.c) obj="$BUILD_DIR/pg_regress.o" ;;
            */isolation_main.c) obj="$BUILD_DIR/isolation_main.o" ;;
            *) obj="$BUILD_DIR/$(basename "$src").o" ;;
        esac
        if ! "$CC_BIN" "${CFLAGS[@]}" -c "$src" -o "$obj" >>"$LOG_DIR/compile.log" 2>&1; then
            STAGE_DETAIL="compile failed for $src (log: $LOG_DIR/compile.log)"
            return 1
        fi
    done

    link_both_minimal() {
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolationtester.o" "$BUILD_DIR/specparse.o" "$BUILD_DIR/specscanner.o" \
            -lpgcommon -lpgport -lpq -lm -o "$TOOLS_DIR/isolationtester" &&
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolation_main.o" "$BUILD_DIR/pg_regress.o" \
            -lpgcommon -lpgport -lpq -lm -o "$TOOLS_DIR/pg_isolation_regress"
    }
    link_both_intl() {
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolationtester.o" "$BUILD_DIR/specparse.o" "$BUILD_DIR/specscanner.o" \
            -lpgcommon -lpgport -lpq -lintl -lm -o "$TOOLS_DIR/isolationtester" &&
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolation_main.o" "$BUILD_DIR/pg_regress.o" \
            -lpgcommon -lpgport -lpq -lintl -lm -o "$TOOLS_DIR/pg_isolation_regress"
    }
    link_both_pg_libs() {
        local raw
        raw=$("$PG_CONFIG" --libs 2>/dev/null || true)
        # shellcheck disable=SC2086
        set -- $raw
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolationtester.o" "$BUILD_DIR/specparse.o" "$BUILD_DIR/specscanner.o" \
            -lpq "$@" -o "$TOOLS_DIR/isolationtester" &&
        "$CC_BIN" "${LDFLAGS[@]}" "${LIBDIR_FLAGS[@]}" \
            "$BUILD_DIR/isolation_main.o" "$BUILD_DIR/pg_regress.o" \
            -lpq "$@" -o "$TOOLS_DIR/pg_isolation_regress"
    }

    if link_both_minimal >>"$LOG_DIR/compile.log" 2>&1; then
        LINK_LIBS_USED="-lpgcommon -lpgport -lpq -lm"
    elif link_both_intl >>"$LOG_DIR/compile.log" 2>&1; then
        LINK_LIBS_USED="-lpgcommon -lpgport -lpq -lintl -lm"
    elif link_both_pg_libs >>"$LOG_DIR/compile.log" 2>&1; then
        LINK_LIBS_USED="-lpq + pg_config --libs"
    else
        STAGE_DETAIL="link failed for isolationtester/pg_isolation_regress (log: $LOG_DIR/compile.log)"
        return 1
    fi

    chmod +x "$TOOLS_DIR/isolationtester" "$TOOLS_DIR/pg_isolation_regress"
    local libpath_env
    libpath_env="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$PG_LIBDIR"
    local dyld_env
    dyld_env="${DYLD_LIBRARY_PATH:+$DYLD_LIBRARY_PATH:}$PG_LIBDIR"
    if ! LD_LIBRARY_PATH="$libpath_env" DYLD_LIBRARY_PATH="$dyld_env" "$TOOLS_DIR/isolationtester" -V >"$LOG_DIR/versions.log" 2>&1; then
        STAGE_DETAIL="compiled isolationtester failed to run -V (log: $LOG_DIR/versions.log)"
        return 1
    fi
    if ! LD_LIBRARY_PATH="$libpath_env" DYLD_LIBRARY_PATH="$dyld_env" "$TOOLS_DIR/pg_isolation_regress" --version >>"$LOG_DIR/versions.log" 2>&1; then
        STAGE_DETAIL="compiled pg_isolation_regress failed to run --version (log: $LOG_DIR/versions.log)"
        return 1
    fi

    local libdir_desc="$PG_LIBDIR"
    if [ -n "$PG_PKGLIBDIR" ] && [ "$PG_PKGLIBDIR" != "$PG_LIBDIR" ]; then
        libdir_desc="$PG_LIBDIR, $PG_PKGLIBDIR"
    fi
    TOOL_BUILD_METHOD=$(printf '%s\n' \
        "- Sources (read-only): \`$ISO_DIR/{isolationtester.c,isolation_main.c,specparse.y,specscanner.l}\` and \`$REGRESS_DIR/pg_regress.c\`" \
        "- Generated in temp: \`bison -d specparse.y\`, \`flex specscanner.l\`, minimal \`pg_config_paths.h\`" \
        "- Compiler: \`$CC_BIN\` with PG18 headers from \`$PG_INCLUDEDIR_SERVER\` / \`$PG_INCLUDEDIR/internal\`" \
        "- Link libs: \`$LINK_LIBS_USED\` from \`$libdir_desc\`" \
        "- Version output: \`$(tr '\n' ';' < "$LOG_DIR/versions.log" | sed 's/;$//')\`")
    return 0
}

# ---------------------------------------------------------------------------
# Shadow input tree and schedule filtering
# ---------------------------------------------------------------------------
build_shadow() {
    SHADOW_DIR="$RUN_DIR/shadow"
    TEST_OUTPUT_DIR="$RUN_DIR/output"
    EFFECTIVE_SCHEDULE="$RUN_DIR/effective_schedule"
    SKIP_LOG="$LOG_DIR/skipped.tsv"
    : > "$SKIP_LOG"
    mkdir -p "$SHADOW_DIR/input/specs" "$SHADOW_DIR/input/expected" "$TEST_OUTPUT_DIR"
    if ! cp "$ISO_DIR/specs/"*.spec "$SHADOW_DIR/input/specs/" >>"$LOG_DIR/shadow.log" 2>&1; then
        STAGE_DETAIL="failed to copy vendored specs (log: $LOG_DIR/shadow.log)"
        return 1
    fi
    if ! cp "$ISO_DIR/expected/"*.out "$SHADOW_DIR/input/expected/" >>"$LOG_DIR/shadow.log" 2>&1; then
        STAGE_DETAIL="failed to copy vendored expected outputs (log: $LOG_DIR/shadow.log)"
        return 1
    fi
    if ! cp -f "$OVERLAY_DIR/specs/"*.spec "$SHADOW_DIR/input/specs/" >>"$LOG_DIR/shadow.log" 2>&1; then
        STAGE_DETAIL="failed to copy overlay specs (log: $LOG_DIR/shadow.log)"
        return 1
    fi
    if ! cp -f "$OVERLAY_DIR/expected/"*.out "$SHADOW_DIR/input/expected/" >>"$LOG_DIR/shadow.log" 2>&1; then
        STAGE_DETAIL="failed to copy overlay expected outputs (log: $LOG_DIR/shadow.log)"
        return 1
    fi
    SHADOW_SPECS_COUNT=$(find "$SHADOW_DIR/input/specs" -maxdepth 1 -type f -name '*.spec' | wc -l | tr -d '[:space:]')
    SHADOW_EXPECTED_COUNT=$(find "$SHADOW_DIR/input/expected" -maxdepth 1 -type f -name '*.out' | wc -l | tr -d '[:space:]')

    # Build the unfiltered shadow schedule (only needed for full/vendor/overlay
    # modes; --tests generates the effective schedule directly).
    local shadow_schedule="$SHADOW_DIR/input/isolation_schedule"
    case "$SCHEDULE_MODE" in
        full)
            {
                cat "$ISO_DIR/isolation_schedule"
                printf '\n'
                cat "$OVERLAY_DIR/schedule.extra"
            } > "$shadow_schedule"
            ;;
        overlay)
            cat "$OVERLAY_DIR/schedule.extra" > "$shadow_schedule"
            ;;
        vendor)
            cat "$ISO_DIR/isolation_schedule" > "$shadow_schedule"
            ;;
        file)
            cat "$SCHEDULE_FILE" > "$shadow_schedule"
            ;;
        tests)
            : > "$shadow_schedule"
            ;;
    esac

    : > "$EFFECTIVE_SCHEDULE"
    RUNNABLE_LIST="$RUN_DIR/logs/runnable.txt"
    : > "$RUNNABLE_LIST"
    SELECTED_LIST="$RUN_DIR/logs/selected.txt"
    : > "$SELECTED_LIST"
    local names t reason
    names=$(selected_test_names)
    SELECTED_COUNT=0
    RUNNABLE_COUNT=0
    PRESKIP_COUNT=0
    for t in $names; do
        SELECTED_COUNT=$((SELECTED_COUNT + 1))
        printf '%s\n' "$t" >> "$SELECTED_LIST"
        reason=$(live_test_skip_reason "$t")
        if [ -n "$reason" ]; then
            PRESKIP_COUNT=$((PRESKIP_COUNT + 1))
            printf '%s\t%s\n' "$t" "$reason" >> "$SKIP_LOG"
        else
            printf 'test: %s\n' "$t" >> "$EFFECTIVE_SCHEDULE"
            printf '%s\n' "$t" >> "$RUNNABLE_LIST"
            RUNNABLE_COUNT=$((RUNNABLE_COUNT + 1))
        fi
    done
    if [ "$RUNNABLE_COUNT" -eq 0 ]; then
        STAGE_DETAIL="no runnable tests selected (selected=$SELECTED_COUNT, skipped=$PRESKIP_COUNT)"
        return 1
    fi
    USE_PRELUDE=0
    case "$PG_PRELUDE_MODE" in
        on)
            USE_PRELUDE=1
            ;;
        off)
            USE_PRELUDE=0
            ;;
        auto)
            while IFS= read -r t; do
                case "$t" in
                    pgrc-*) USE_PRELUDE=1 ;;
                esac
            done < "$RUNNABLE_LIST"
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Cluster startup and test run
# ---------------------------------------------------------------------------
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

init_cluster() {
    DATA_DIR="$RUN_DIR/data"
    mkdir -p "$DATA_DIR"
    local rc=0
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$SHARE_DIR"
            if [ -d "$SHARE_DIR/timezone" ]; then
                export PGRUST_TZDIR="$SHARE_DIR/timezone"
            fi
        fi
        exec "$INITDB_BIN" -D "$DATA_DIR" --no-locale --encoding UTF8 -U postgres -A trust
    ) >"$LOG_DIR/initdb.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        STAGE_DETAIL="pgrust initdb failed with exit $rc (log: $LOG_DIR/initdb.log)"
        return 1
    fi
    if [ ! -f "$DATA_DIR/PG_VERSION" ]; then
        STAGE_DETAIL="pgrust initdb exited 0 but $DATA_DIR/PG_VERSION is missing"
        return 1
    fi
    return 0
}

start_server() {
    SERVER_LOG="$LOG_DIR/server.log"
    if [ -d /tmp ] && [ -w /tmp ]; then
        SOCKET_DIR=$(mktemp -d "/tmp/pgrust-iso-sock.XXXXXX" 2>/dev/null || true)
    fi
    if [ -z "$SOCKET_DIR" ] || [ ! -d "$SOCKET_DIR" ]; then
        SOCKET_DIR="$RUN_DIR/sock"
        mkdir -p "$SOCKET_DIR"
    fi
    PORT=$(choose_free_port) || {
        STAGE_DETAIL="could not select a free TCP port"
        return 1
    }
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
    local deadline out
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            wait "$SERVER_PID" 2>/dev/null || true
            STAGE_DETAIL="pgrust server exited before becoming ready (log: $SERVER_LOG)"
            return 1
        fi
        out=$(PGCONNECT_TIMEOUT=2 "$PSQL_BIN" -X -q -A -t -h "$SOCKET_DIR" -p "$PORT" \
            -U postgres -d postgres -c "SELECT 1" 2>/dev/null || true)
        if [ "$(printf '%s' "$out" | tr -d '[:space:]')" = "1" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            STAGE_DETAIL="pgrust server not ready within ${TIMEOUT}s (log: $SERVER_LOG)"
            return 1
        fi
        sleep 0.2
    done
    SERVER_VERSION_LINE=$(PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -A -t -h "$SOCKET_DIR" -p "$PORT" \
        -U postgres -d postgres -c "SELECT version()" 2>/dev/null | head -n 1 || true)
    return 0
}

prepare_prelude_db() {
    PRELUDE_SQL_FILE="$LOG_DIR/pgrcolumnar-prelude.sql"
    cat > "$PRELUDE_SQL_FILE" <<'SQL'
-- Reconstructed pgrcolumnar prelude for the overlay pgrc-* specs.  The
-- pgrcolumnar access method is user-minted in pgrust (not created by initdb),
-- and the specs call pgrc_seal/pgrc_flush/pgrc_compact/pgrc_tombstones as
-- database-level wrappers over the internal builtins.
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
CREATE FUNCTION pgrc_flush(regclass) RETURNS integer
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';
CREATE FUNCTION pgrc_compact(regclass, text) RETURNS integer
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';
CREATE FUNCTION pgrc_tombstones(regclass) RETURNS bigint
    LANGUAGE internal STRICT VOLATILE AS 'pgrc_tombstones';
CREATE PROCEDURE pgrc_seal(regclass) LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pgrc_flush($1);
END $$;
SQL
    local rc=0
    PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$PORT" \
        -U postgres -d postgres \
        -c "DROP DATABASE IF EXISTS isolation_regression" \
        -c "CREATE DATABASE isolation_regression TEMPLATE=template0" \
        -c "ALTER DATABASE isolation_regression SET lc_messages TO 'C'" \
        -c "ALTER DATABASE isolation_regression SET lc_monetary TO 'C'" \
        -c "ALTER DATABASE isolation_regression SET lc_numeric TO 'C'" \
        -c "ALTER DATABASE isolation_regression SET lc_time TO 'C'" \
        -c "ALTER DATABASE isolation_regression SET bytea_output TO 'hex'" \
        -c "ALTER DATABASE isolation_regression SET timezone_abbreviations TO 'Default'" \
        >"$LOG_DIR/prelude_db.log" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        PGCONNECT_TIMEOUT=5 "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$PORT" \
            -U postgres -d isolation_regression -f "$PRELUDE_SQL_FILE" \
            >>"$LOG_DIR/prelude_db.log" 2>&1 || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        STAGE_DETAIL="failed to create isolation_regression or apply pgrcolumnar prelude (log: $LOG_DIR/prelude_db.log)"
        return 1
    fi
    PGRC_PRELUDE_APPLIED=1
    return 0
}

run_tests() {
    TEST_RUN_LOG="$LOG_DIR/pg_isolation_regress.log"
    local libpath_env dyld_env
    libpath_env="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$PG_LIBDIR"
    dyld_env="${DYLD_LIBRARY_PATH:+$DYLD_LIBRARY_PATH:}$PG_LIBDIR"
    TEST_RC=0
    (
        export PGHOST="$SOCKET_DIR"
        export PGPORT="$PORT"
        export PGUSER=postgres
        export PG_TEST_TIMEOUT_DEFAULT="$STEP_TIMEOUT"
        export LD_LIBRARY_PATH="$libpath_env"
        export DYLD_LIBRARY_PATH="$dyld_env"
        if [ "$PGRC_PRELUDE_APPLIED" -eq 1 ]; then
            exec "$TOOLS_DIR/pg_isolation_regress" \
                --bindir="$BIN_DIR" \
                --inputdir="$SHADOW_DIR/input" \
                --outputdir="$TEST_OUTPUT_DIR" \
                --dbname="isolation_regression" \
                --use-existing \
                --schedule="$EFFECTIVE_SCHEDULE"
        else
            exec "$TOOLS_DIR/pg_isolation_regress" \
                --bindir="$BIN_DIR" \
                --inputdir="$SHADOW_DIR/input" \
                --outputdir="$TEST_OUTPUT_DIR" \
                --dbname="isolation_regression" \
                --schedule="$EFFECTIVE_SCHEDULE"
        fi
    ) >"$TEST_RUN_LOG" 2>&1 || TEST_RC=$?

    PASSED_NAMES=$(sed -n 's/^ok[[:space:]][[:space:]]*[0-9][0-9]*[[:space:]][[:space:]]*[-+][[:space:]][[:space:]]*\([^[:space:]]*\).*/\1/p' "$TEST_RUN_LOG")
    FAILED_NAMES=$(sed -n 's/^not ok[[:space:]][[:space:]]*[0-9][0-9]*[[:space:]][[:space:]]*[-+][[:space:]][[:space:]]*\([^[:space:]]*\).*/\1/p' "$TEST_RUN_LOG")
    PASS_COUNT=$(printf '%s\n' "$PASSED_NAMES" | sed '/^$/d' | wc -l | tr -d '[:space:]')
    FAIL_COUNT=$(printf '%s\n' "$FAILED_NAMES" | sed '/^$/d' | wc -l | tr -d '[:space:]')

    # Any runnable test not reported by pg_isolation_regress (e.g. harness bail
    # or crash) is recorded as skipped/not-run, and forces overall FAIL below.
    UNREPORTED_COUNT=0
    local t
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        if grep -F -x -q -- "$t" <<< "$PASSED_NAMES"; then
            continue
        fi
        if grep -F -x -q -- "$t" <<< "$FAILED_NAMES"; then
            continue
        fi
        UNREPORTED_COUNT=$((UNREPORTED_COUNT + 1))
        printf '%s\t%s\n' "$t" "not reported by pg_isolation_regress (tool exit $TEST_RC)" >> "$SKIP_LOG"
    done < "$RUNNABLE_LIST"

    SKIP_COUNT=$((PRESKIP_COUNT + UNREPORTED_COUNT))
    if [ "$FAIL_COUNT" -gt 0 ] || [ "$TEST_RC" -ne 0 ] || [ "$UNREPORTED_COUNT" -gt 0 ]; then
        OVERALL_STATUS="FAIL"
        EXIT_STATUS=1
    elif [ "$PASS_COUNT" -eq 0 ]; then
        OVERALL_STATUS="FAIL"
        EXIT_STATUS=1
        STAGE_DETAIL="no tests passed"
    elif [ "$SKIP_COUNT" -gt 0 ]; then
        OVERALL_STATUS="PASS_WITH_SKIPS"
        EXIT_STATUS=0
    else
        OVERALL_STATUS="PASS"
        EXIT_STATUS=0
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Dry-run
# ---------------------------------------------------------------------------
run_dry_run() {
    STAGE="dry-run"
    STAGE_DETAIL=""
    local names t reason
    names=$(selected_test_names)
    SELECTED_COUNT=0
    RUNNABLE_COUNT=0
    PRESKIP_COUNT=0
    SKIP_LOG=""
    SKIP_LOG=$(mktemp "${TMPDIR:-/tmp}/pgrust-isolation-dryrun-skips.XXXXXX") || die "cannot create temporary skip log"
    : > "$SKIP_LOG"
    USE_PRELUDE=0
    for t in $names; do
        SELECTED_COUNT=$((SELECTED_COUNT + 1))
        reason=$(dryrun_test_skip_reason "$t")
        if [ -n "$reason" ]; then
            PRESKIP_COUNT=$((PRESKIP_COUNT + 1))
            printf '%s\t%s\n' "$t" "$reason" >> "$SKIP_LOG"
        else
            RUNNABLE_COUNT=$((RUNNABLE_COUNT + 1))
            if [ "$PG_PRELUDE_MODE" = "on" ]; then
                USE_PRELUDE=1
            elif [ "$PG_PRELUDE_MODE" = "auto" ]; then
                case "$t" in
                    pgrc-*) USE_PRELUDE=1 ;;
                esac
            fi
        fi
    done
    PASS_COUNT=0
    FAIL_COUNT=0
    SKIP_COUNT=$PRESKIP_COUNT
    OVERALL_STATUS="DRY_RUN"
    EXIT_STATUS=0
    printf '%s: resolved configuration\n' "$SCRIPT_NAME"
    printf '  bin_dir=%s\n' "$BIN_DIR"
    printf '  postgres=%s (%s)\n' "$POSTGRES_BIN" "${POSTGRES_VERSION_LINE:-<unavailable>}"
    printf '  initdb=%s (%s)\n' "$INITDB_BIN" "${INITDB_VERSION_LINE:-<unavailable>}"
    printf '  psql=%s (%s)\n' "$PSQL_BIN" "${PSQL_VERSION_LINE:-<unavailable>}"
    printf '  share_dir=%s\n' "${SHARE_DIR:-<not found>}"
    printf '  pg_config=%s (%s)\n' "${PG_CONFIG:-<not found>}" "${PG_VERSION_LINE:-unknown}"
    printf '  pg_include=%s\n' "${PG_INCLUDEDIR_SERVER:-<unset>}"
    printf '  pg_libdir=%s\n' "${PG_LIBDIR:-<unset>}"
    printf '  compiler=%s\n' "${CC_BIN:-<not found>}"
    printf '  bison=%s\n' "${BISON_BIN:-<not found>}"
    printf '  flex=%s\n' "${FLEX_BIN:-<not found>}"
    printf '  schedule_mode=%s\n' "$SCHEDULE_MODE"
    if [ "$SCHEDULE_MODE" = "file" ]; then
        printf '  schedule_file=%s\n' "$SCHEDULE_FILE"
    fi
    printf '  selected_tests=%s\n' "$SELECTED_COUNT"
    printf '  runnable_tests=%s\n' "$RUNNABLE_COUNT"
    printf '  skipped_tests=%s\n' "$PRESKIP_COUNT"
    printf '  timeout=%s (PG_TEST_TIMEOUT_DEFAULT=%s)\n' "$TIMEOUT" "$STEP_TIMEOUT"
    printf '  pgrcolumnar_prelude=%s (mode=%s)\n' "$(if [ "$USE_PRELUDE" -eq 1 ]; then printf yes; else printf no; fi)" "$PG_PRELUDE_MODE"
    printf '  report=%s\n' "$REPORT_FILE"
    if [ -n "$MISSING_PREREQS" ]; then
        printf '  missing_prerequisites=%s\n' "$MISSING_PREREQS"
    else
        printf '  missing_prerequisites=none\n'
    fi
    if ! write_report; then
        rm -f "$SKIP_LOG"
        die "failed to write dry-run report"
    fi
    rm -f "$SKIP_LOG"
    info "dry-run report: $REPORT_FILE"
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    run_dry_run
    exit 0
fi

# Live run requires all prerequisites.
if [ -n "$MISSING_PREREQS" ]; then
    RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-isolation.XXXXXX") || die "cannot create temporary run directory"
    LOG_DIR="$RUN_DIR/logs"
    mkdir -p "$LOG_DIR"
    STAGE="prerequisites"
    STAGE_DETAIL="missing prerequisites: $MISSING_PREREQS"
    OVERALL_STATUS="FAIL"
    EXIT_STATUS=1
    TEST_RC=1
    printf '%s: error: missing prerequisites: %s\n' "$SCRIPT_NAME" "$MISSING_PREREQS" >&2
    write_report || true
    rm -rf -- "$RUN_DIR"
    exit 1
fi

# Set up the temporary run tree.
if [ -n "$WORK_DIR_OPT" ]; then
    case "$WORK_DIR_OPT" in
        /*) WORK_DIR="$WORK_DIR_OPT" ;;
        *) WORK_DIR="$(pwd -P)/$WORK_DIR_OPT" ;;
    esac
    if [ -d "$WORK_DIR" ]; then
        if [ -n "$(ls -A "$WORK_DIR" 2>/dev/null || true)" ]; then
            usage_error "--work-dir must be absent or empty: $WORK_DIR"
        fi
        WORK_DIR_PREEXISTED=1
    elif [ -e "$WORK_DIR" ]; then
        usage_error "--work-dir exists and is not a directory: $WORK_DIR"
    else
        mkdir -p -- "$WORK_DIR" || die "cannot create work directory: $WORK_DIR"
    fi
    RUN_DIR="$WORK_DIR"
else
    RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-isolation.XXXXXX") || die "cannot create temporary run directory"
fi
LOG_DIR="$RUN_DIR/logs"
mkdir -p "$LOG_DIR"

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

START_EPOCH=$(date +%s)
printf '%s: run dir=%s\n' "$SCRIPT_NAME" "$RUN_DIR"
printf '%s: bin dir=%s\n' "$SCRIPT_NAME" "$BIN_DIR"
printf '%s: pg_config=%s (%s)\n' "$SCRIPT_NAME" "$PG_CONFIG" "$PG_VERSION_LINE"

STAGE="compile"
if ! compile_tools; then
    OVERALL_STATUS="FAIL"
    EXIT_STATUS=1
    TEST_RC=1
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$STAGE_DETAIL" >&2
    write_report || true
    exit 1
fi
info "compiled isolationtester and pg_isolation_regress in $TOOLS_DIR"

STAGE="shadow"
if ! build_shadow; then
    OVERALL_STATUS="FAIL"
    EXIT_STATUS=1
    TEST_RC=1
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$STAGE_DETAIL" >&2
    write_report || true
    exit 1
fi
info "shadow input: $SHADOW_SPECS_COUNT specs, $SHADOW_EXPECTED_COUNT expected outputs; selected=$SELECTED_COUNT runnable=$RUNNABLE_COUNT skipped=$PRESKIP_COUNT"

STAGE="initdb"
if ! init_cluster; then
    OVERALL_STATUS="FAIL"
    EXIT_STATUS=1
    TEST_RC=1
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$STAGE_DETAIL" >&2
    write_report || true
    exit 1
fi
info "initialized disposable cluster in $DATA_DIR"

STAGE="server_start"
if ! start_server; then
    OVERALL_STATUS="FAIL"
    EXIT_STATUS=1
    TEST_RC=1
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$STAGE_DETAIL" >&2
    write_report || true
    exit 1
fi
info "server ready: socket=$SOCKET_DIR port=$PORT pid=$SERVER_PID"
info "server version: ${SERVER_VERSION_LINE:-<unknown>}"

if [ "$USE_PRELUDE" -eq 1 ]; then
    STAGE="prelude"
    if ! prepare_prelude_db; then
        OVERALL_STATUS="FAIL"
        EXIT_STATUS=1
        TEST_RC=1
        printf '%s: error: %s\n' "$SCRIPT_NAME" "$STAGE_DETAIL" >&2
        write_report || true
        exit 1
    fi
    info "created isolation_regression and applied pgrcolumnar prelude ($PRELUDE_SQL_FILE)"
fi

STAGE="run"
run_tests
END_EPOCH=$(date +%s)
info "result: $OVERALL_STATUS (passed=$PASS_COUNT failed=$FAIL_COUNT skipped=$SKIP_COUNT selected=$SELECTED_COUNT runnable=$RUNNABLE_COUNT tool_exit=$TEST_RC duration=$((END_EPOCH - START_EPOCH))s)"
if [ -n "$FAILED_NAMES" ]; then
    printf '%s: failed tests:\n' "$SCRIPT_NAME"
    printf '%s\n' "$FAILED_NAMES" | sed '/^$/d' | sed 's/^/  - /'
fi
if [ -f "$TEST_OUTPUT_DIR/regression.diffs" ] && [ -s "$TEST_OUTPUT_DIR/regression.diffs" ]; then
    printf '%s: diff excerpt (%s):\n' "$SCRIPT_NAME" "$TEST_OUTPUT_DIR/regression.diffs"
    head -n 120 "$TEST_OUTPUT_DIR/regression.diffs"
fi
if [ "$TEST_RC" -ne 0 ] && [ -f "$TEST_RUN_LOG" ]; then
    printf '%s: pg_isolation_regress output (tail):\n' "$SCRIPT_NAME"
    tail -n 40 "$TEST_RUN_LOG"
fi
if ! write_report; then
    die "failed to write report: $REPORT_FILE"
fi
info "report: $REPORT_FILE"
if [ "$KEEP" -eq 1 ]; then
    info "kept work dir: $RUN_DIR"
    info "kept socket dir: $SOCKET_DIR"
fi
exit "$EXIT_STATUS"
