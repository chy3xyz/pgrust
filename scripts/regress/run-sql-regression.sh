#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
# run-sql-regression.sh — run upstream PostgreSQL SQL regression tests against
# a live, disposable pgrust cluster using the vendored pg_regress driver.
#
# What it does:
#   1. Validates a built pgrust binary directory (postgres, initdb, share/).
#   2. Compiles the vendored pg_regress driver from
#      crates/postgres-18.6-reference/src/test/regress/ using the official
#      PostgreSQL 18 headers/libs selected with --pg-bin (cached in the run dir).
#   3. Starts a disposable pgrust cluster (fresh temp data dir, unix socket
#      only, dynamic port, UTF8, trust auth, required stack/env/GUC baseline).
#   4. Creates the "regression" database, applies the upstream test_setup.sql
#      fixture SQL (its single C-language regress.so helper is expected to be
#      unsupported by pgrust; it is logged, not hidden), then runs the selected
#      tests with real pg_regress in --use-existing mode.
#   5. Captures per-test status, results/*.out, regression.diffs, logs, and an
#      optional Markdown report. Stops only the server it started and removes
#      only its own temporary directories (unless --keep).
#
# Important client note: pg_regress invokes psql with "-X -a -q". This
# harness uses the official PostgreSQL 18 psql from --pg-bin as the client
# driver while the server under test is pgrust. pgrust's bundled psql now
# accepts -a (W34) and core \pset (W36) but still lacks parts of the full C
# psql option/meta-command surface, so official psql remains the default.
#
# Bash 3.2+ compatible (macOS and Linux); no associative arrays.
#
# Exit codes: 0 all executed tests passed (or --dry-run),
#             1 any test failed or runtime error,
#             2 usage/selection error.

set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)
REGRESS_DIR="$ROOT_DIR/crates/postgres-18.6-reference/src/test/regress"

# Default smoke subset: simple SQL tests that do not need the C regress.so
# extension or contrib extensions. float8 and select_into currently expose
# real pgrust differences; they are kept so the smoke result is honest.
SMOKE_TESTS="boolean char name varchar text int2 int4 int8 oid float4 float8 select_having select_into"

# Default exclusions: tests whose SQL requires loading the C-language regress
# extension (regress.so), which pgrust does not support. test_setup is applied
# separately as fixture setup and never compared as a test.
#
# Known result divergences (tie/unordered row order, result-neutral
# planner/EXPLAIN shape, sysviews Caller tuples, parallel-aggregate balk, and
# build-profile-only euc_kr) are deliberately NOT built-in exclusions: they stay
# visible failures until fixed, carved, or accepted with a documented reason
# (docs/production/sql-regression-triage.md). Use --exclude-pattern only when
# explicitly narrowing a run; every skipped test is reported with its reason.
exclusion_reason() {
    case "$1" in
        test_setup)
            printf '%s' "fixture setup SQL only; requires C regress.so helper binary_coercible; applied separately, not compared"
            return 0
            ;;
        alter_generic|compression_pglz|conversion|create_function_c|create_type|create_view|encoding|foreign_data|indirect_toast|lock|misc_functions|misc|triggers|type_sanity)
            printf '%s' "requires C-language regress.so extension (unsupported by pgrust)"
            return 0
            ;;
    esac
    return 1
}

usage() {
    cat <<'EOF'
Usage: run-sql-regression.sh [options]

Run upstream PostgreSQL SQL regression tests (vendored 18.6 corpus) against a
live, disposable pgrust cluster with the real pg_regress driver.

Options:
  --bin-dir DIR           Directory containing built pgrust postgres, initdb,
                          psql and the staged share/ tree (or ../share/postgresql/).
                          Default: $PGRUST_BIN_DIR if set, else target/release
                          under the repository root. Relative paths resolve
                          from the current directory.
  --pg-bin DIR            Official PostgreSQL 18 tools directory containing
                          pg_config, psql and the matching headers/libs.
                          Default: $PG_BIN if set, else the directory of
                          pg_config on PATH. pg_regress is compiled against
                          these PG18 headers/libs and uses this psql as the
                          client for full C pg_regress compatibility (pgrust
                          psql supports -a and core \pset, not the whole
                          option surface).
  --work-dir DIR          Use DIR as the run directory (created if absent;
                          retained on exit, including logs/results/diffs).
                          Default: fresh mktemp dir removed on exit unless
                          --keep. DIR must not already contain data/.
  --tests LIST            Comma- or space-separated test names to run
                          (e.g. "boolean,int4,text"). Mutually exclusive with
                          --schedule and --suite.
  --suite NAME            Named test list; currently only "smoke" (default).
  --schedule FILE         Read test names from a pg_regress schedule file
                          (all "test:" lines, flattened to sequential tests).
                          test_setup and C-extension tests are excluded
                          automatically with explicit reasons. Mutually
                          exclusive with --tests and --suite.
  --timeout SECONDS       Server readiness and overall pg_regress timeout
                          (default 120).
  --keep                  Keep the disposable run directory and socket dir
                          after shutdown for inspection.
  --report FILE           Write a Markdown run report to FILE.
  --exclude-pattern PAT   Skip test names matching shell glob PAT (e.g.
                          'create_*'); skipped tests are reported with reason.
  --dry-run               Validate options/paths/tools, print resolved config
                          and planned tests/steps, and exit 0 without starting
                          a server or creating a temporary cluster.
  -h, --help              Show this help and exit 0.

Environment:
  PGRUST_BIN_DIR, PGRUST_PGSHAREDIR, PGRUST_TZDIR, PG_BIN.

Runtime baseline:
  initdb --no-locale --encoding UTF8 -U postgres -A trust; server started with
  unix socket only, dynamic port, listen_addresses='', io_method=sync,
  max_stack_depth=60000, shared_buffers=16MB, ulimit -s 65520,
  RUST_MIN_STACK=33554432.

Exit codes: 0 all executed tests passed or dry-run, 1 test/runtime failure,
2 usage or test-selection error.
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

# ---------------------------------------------------------------------------
# Option parsing
# ---------------------------------------------------------------------------
BIN_DIR_OPT=""
BIN_DIR_FROM_ENV="${PGRUST_BIN_DIR:-}"
PG_BIN_OPT=""
PG_BIN_FROM_ENV="${PG_BIN:-}"
WORK_DIR_OPT=""
TESTS_RAW=""
SUITE=""
SCHEDULE_FILE=""
EXCLUDE_PATTERN=""
REPORT_FILE=""
TIMEOUT=120
KEEP=0
DRY_RUN=0
SELECTION_COUNT=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --bin-dir)
            need_value "$1" "$#"
            BIN_DIR_OPT="$2"
            shift 2
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN_OPT="$2"
            shift 2
            ;;
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR_OPT="$2"
            shift 2
            ;;
        --tests)
            need_value "$1" "$#"
            [ "$SELECTION_COUNT" -eq 0 ] || usage_error "--tests, --schedule and --suite are mutually exclusive"
            SELECTION_COUNT=1
            TESTS_RAW="$2"
            shift 2
            ;;
        --suite)
            need_value "$1" "$#"
            [ "$SELECTION_COUNT" -eq 0 ] || usage_error "--tests, --schedule and --suite are mutually exclusive"
            SELECTION_COUNT=1
            SUITE="$2"
            shift 2
            ;;
        --schedule)
            need_value "$1" "$#"
            [ "$SELECTION_COUNT" -eq 0 ] || usage_error "--tests, --schedule and --suite are mutually exclusive"
            SELECTION_COUNT=1
            SCHEDULE_FILE="$2"
            shift 2
            ;;
        --exclude-pattern)
            need_value "$1" "$#"
            EXCLUDE_PATTERN="$2"
            shift 2
            ;;
        --timeout)
            need_value "$1" "$#"
            is_uint "$2" || usage_error "--timeout must be a positive integer"
            [ "$2" -gt 0 ] || usage_error "--timeout must be a positive integer"
            TIMEOUT="$2"
            shift 2
            ;;
        --report)
            need_value "$1" "$#"
            REPORT_FILE="$2"
            shift 2
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                usage_error "unexpected argument: $1"
            fi
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

if [ "$SELECTION_COUNT" -eq 0 ]; then
    SUITE="smoke"
fi
if [ -n "$SUITE" ] && [ "$SUITE" != "smoke" ]; then
    usage_error "unsupported --suite '$SUITE' (available: smoke)"
fi

# ---------------------------------------------------------------------------
# Test selection and exclusions (before touching the filesystem)
# ---------------------------------------------------------------------------
if [ ! -d "$REGRESS_DIR/sql" ] || [ ! -d "$REGRESS_DIR/expected" ] || [ ! -f "$REGRESS_DIR/pg_regress.c" ]; then
    die "vendored regression corpus not found at $REGRESS_DIR"
fi

REQUESTED=""
if [ -n "$TESTS_RAW" ]; then
    REQUESTED=$(printf '%s' "$TESTS_RAW" | tr ',' ' ')
elif [ -n "$SCHEDULE_FILE" ]; then
    [ -f "$SCHEDULE_FILE" ] || usage_error "schedule file not found: $SCHEDULE_FILE"
    REQUESTED=$(awk '
        {
            line = $0
            sub(/#.*/, "", line)
            if (line ~ /^[ \t]*test:[ \t]*/) {
                sub(/^[ \t]*test:[ \t]*/, "", line)
                n = split(line, a, /[ \t]+/)
                for (i = 1; i <= n; i++)
                    if (a[i] != "")
                        print a[i]
            }
        }
    ' "$SCHEDULE_FILE")
elif [ "$SUITE" = "smoke" ]; then
    REQUESTED="$SMOKE_TESTS"
fi

[ -n "$(printf '%s' "$REQUESTED" | tr -d '[:space:]')" ] || usage_error "no tests selected"

RUN_TESTS=""
SEEN_TESTS=""
SKIPPED_LIST=""
for t in $REQUESTED; do
    case " $SEEN_TESTS " in
        *" $t "*) continue ;;
    esac
    SEEN_TESTS="$SEEN_TESTS $t"
    reason=""
    if reason=$(exclusion_reason "$t"); then
        :
    else
        reason=""
    fi
    if [ -z "$reason" ] && [ -n "$EXCLUDE_PATTERN" ]; then
        # Deliberately match the user-supplied shell glob pattern.
        # shellcheck disable=SC2254
        case "$t" in
            $EXCLUDE_PATTERN)
                reason="matched --exclude-pattern '$EXCLUDE_PATTERN'"
                ;;
        esac
    fi
    if [ -n "$reason" ]; then
        SKIPPED_LIST="${SKIPPED_LIST}${t}|${reason}
"
        continue
    fi
    if [ ! -f "$REGRESS_DIR/sql/$t.sql" ]; then
        usage_error "test SQL not found: $REGRESS_DIR/sql/$t.sql"
    fi
    if [ ! -f "$REGRESS_DIR/expected/$t.out" ]; then
        usage_error "expected output not found: $REGRESS_DIR/expected/$t.out"
    fi
    RUN_TESTS="$RUN_TESTS $t"
done
RUN_TESTS=${RUN_TESTS# }
if [ -z "$RUN_TESTS" ]; then
    usage_error "no runnable tests remain after exclusions"
fi

# ---------------------------------------------------------------------------
# Path and prerequisite resolution
# ---------------------------------------------------------------------------
resolve_dir() {
    local raw="$1"
    case "$raw" in
        /*) ;;
        *) raw="$PWD/$raw" ;;
    esac
    if [ -d "$raw" ]; then
        (cd "$raw" && pwd -P)
    else
        printf '%s\n' "$raw"
    fi
}

BIN_DIR_RAW="$BIN_DIR_OPT"
if [ -z "$BIN_DIR_RAW" ]; then
    BIN_DIR_RAW="$BIN_DIR_FROM_ENV"
fi
if [ -z "$BIN_DIR_RAW" ]; then
    BIN_DIR_RAW="$ROOT_DIR/target/release"
fi
BIN_DIR=$(resolve_dir "$BIN_DIR_RAW")
POSTGRES_BIN="$BIN_DIR/postgres"
INITDB_BIN="$BIN_DIR/initdb"
PGRUST_PSQL_BIN="$BIN_DIR/psql"

PG_BIN_RAW="$PG_BIN_OPT"
if [ -z "$PG_BIN_RAW" ]; then
    PG_BIN_RAW="$PG_BIN_FROM_ENV"
fi
if [ -z "$PG_BIN_RAW" ]; then
    if command -v pg_config >/dev/null 2>&1; then
        PG_BIN_RAW=$(dirname "$(command -v pg_config)")
    fi
fi
PG_BIN_ABS=""
if [ -n "$PG_BIN_RAW" ]; then
    PG_BIN_ABS=$(resolve_dir "$PG_BIN_RAW")
fi
PG_CONFIG="$PG_BIN_ABS/pg_config"
PG_PSQL="$PG_BIN_ABS/psql"

if [ -n "$REPORT_FILE" ]; then
    case "$REPORT_FILE" in
        /*) ;;
        *) REPORT_FILE="$PWD/$REPORT_FILE" ;;
    esac
fi

SHARE_DIR=""
if [ -n "${PGRUST_PGSHAREDIR:-}" ] && [ -f "${PGRUST_PGSHAREDIR%/}/postgres.bki" ]; then
    SHARE_DIR="${PGRUST_PGSHAREDIR%/}"
elif [ -f "$BIN_DIR/share/postgres.bki" ]; then
    SHARE_DIR="$BIN_DIR/share"
elif [ -f "$BIN_DIR/../share/postgresql/postgres.bki" ]; then
    SHARE_DIR=$(resolve_dir "$BIN_DIR/../share/postgresql")
fi
if [ -n "$SHARE_DIR" ] && [ -d "$SHARE_DIR" ]; then
    SHARE_DIR=$(resolve_dir "$SHARE_DIR")
fi

POSTGRES_VERSION_LINE=""
INITDB_VERSION_LINE=""
PGRUST_PSQL_VERSION_LINE=""
PG_VERSION_LINE=""
PG_CONFIG_VERSION=""
CC_BIN=""
PREREQ_OK=1
PREREQ_MISSING=""

add_prereq_missing() {
    if [ -z "$PREREQ_MISSING" ]; then
        PREREQ_MISSING="$1"
    else
        PREREQ_MISSING="$PREREQ_MISSING; $1"
    fi
    PREREQ_OK=0
}

if [ ! -d "$BIN_DIR" ]; then
    add_prereq_missing "pgrust binary directory not found: $BIN_DIR"
fi
if [ -x "$POSTGRES_BIN" ]; then
    POSTGRES_VERSION_LINE=$("$POSTGRES_BIN" --version 2>&1 | head -n 1 || true)
else
    add_prereq_missing "pgrust postgres missing or not executable: $POSTGRES_BIN"
fi
if [ -x "$INITDB_BIN" ]; then
    INITDB_VERSION_LINE=$("$INITDB_BIN" --version 2>&1 | head -n 1 || true)
else
    add_prereq_missing "pgrust initdb missing or not executable: $INITDB_BIN"
fi
if [ -x "$PGRUST_PSQL_BIN" ]; then
    PGRUST_PSQL_VERSION_LINE=$("$PGRUST_PSQL_BIN" --version 2>&1 | head -n 1 || true)
fi
if [ -z "$SHARE_DIR" ]; then
    add_prereq_missing "pgrust share tree not found (postgres.bki missing beside binary; set PGRUST_PGSHAREDIR)"
fi
case "$POSTGRES_VERSION_LINE" in
    *pgrust*|*PGRUST*) ;;
    *) [ -z "$POSTGRES_VERSION_LINE" ] || add_prereq_missing "postgres does not identify as pgrust: $POSTGRES_VERSION_LINE" ;;
esac
case "$INITDB_VERSION_LINE" in
    *pgrust*|*PGRUST*) ;;
    *) [ -z "$INITDB_VERSION_LINE" ] || add_prereq_missing "initdb does not identify as pgrust: $INITDB_VERSION_LINE" ;;
esac

if [ -z "$PG_BIN_ABS" ]; then
    add_prereq_missing "official PostgreSQL 18 tools not found (set --pg-bin/PG_BIN or put pg_config on PATH)"
else
    if [ -x "$PG_CONFIG" ]; then
        PG_CONFIG_VERSION=$("$PG_CONFIG" --version 2>&1 | head -n 1 || true)
        case "$PG_CONFIG_VERSION" in
            *" 18."*|*" 18 "*) ;;
            *) add_prereq_missing "pg_config is not PostgreSQL 18: ${PG_CONFIG_VERSION:-unknown}" ;;
        esac
    else
        add_prereq_missing "pg_config missing or not executable: $PG_CONFIG"
    fi
    if [ ! -x "$PG_PSQL" ]; then
        add_prereq_missing "official psql missing or not executable: $PG_PSQL"
    else
        PG_VERSION_LINE=$("$PG_PSQL" --version 2>&1 | head -n 1 || true)
    fi
fi

if command -v cc >/dev/null 2>&1; then
    CC_BIN=$(command -v cc)
elif command -v gcc >/dev/null 2>&1; then
    CC_BIN=$(command -v gcc)
else
    add_prereq_missing "no C compiler (cc/gcc) found to build pg_regress"
fi
command -v diff >/dev/null 2>&1 || add_prereq_missing "diff not found on PATH"
command -v awk >/dev/null 2>&1 || add_prereq_missing "awk not found on PATH"

# ---------------------------------------------------------------------------
# Resolve run directory
# ---------------------------------------------------------------------------
RUN_DIR=""
OWN_RUN_DIR=0
if [ -n "$WORK_DIR_OPT" ]; then
    RUN_DIR=$(resolve_dir "$WORK_DIR_OPT")
    if [ -e "$RUN_DIR" ] && [ ! -d "$RUN_DIR" ]; then
        usage_error "--work-dir exists but is not a directory: $RUN_DIR"
    fi
    if [ -d "$RUN_DIR/data" ]; then
        usage_error "--work-dir already contains data/; choose a fresh directory: $RUN_DIR"
    fi
else
    if [ "$DRY_RUN" -eq 0 ]; then
        RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-sql-regress.XXXXXX") || die "cannot create temporary run directory"
        OWN_RUN_DIR=1
    else
        RUN_DIR="${TMPDIR:-/tmp}/pgrust-sql-regress.<mktemp>"
    fi
fi

print_config() {
    local tests_display="$RUN_TESTS"
    printf '%s resolved configuration:\n' "$SCRIPT_NAME"
    printf '  bin_dir=%s\n' "$BIN_DIR"
    printf '  postgres=%s\n' "$POSTGRES_BIN"
    printf '  initdb=%s\n' "$INITDB_BIN"
    printf '  pgrust_psql=%s\n' "$PGRUST_PSQL_BIN"
    printf '  share_dir=%s\n' "${SHARE_DIR:-<not found>}"
    printf '  pg_bin=%s\n' "${PG_BIN_ABS:-<not found>}"
    printf '  pg_config=%s\n' "$PG_CONFIG"
    printf '  official_psql=%s\n' "$PG_PSQL"
    printf '  regress_src=%s\n' "$REGRESS_DIR"
    printf '  work_dir=%s\n' "$RUN_DIR"
    printf '  timeout=%ss\n' "$TIMEOUT"
    printf '  keep=%s\n' "$KEEP"
    printf '  tests=%s\n' "$tests_display"
    if [ -n "$SKIPPED_LIST" ]; then
        printf '  excluded_tests:\n'
        printf '%s' "$SKIPPED_LIST" | while IFS='|' read -r name reason; do
            [ -n "$name" ] && printf '    - %s: %s\n' "$name" "$reason"
        done
    else
        printf '  excluded_tests=none\n'
    fi
    printf '  postgres_version=%s\n' "${POSTGRES_VERSION_LINE:-<unavailable>}"
    printf '  initdb_version=%s\n' "${INITDB_VERSION_LINE:-<unavailable>}"
    printf '  pgrust_psql_version=%s\n' "${PGRUST_PSQL_VERSION_LINE:-<unavailable>}"
    printf '  pg_config_version=%s\n' "${PG_CONFIG_VERSION:-<unavailable>}"
    printf '  official_psql_version=%s\n' "${PG_VERSION_LINE:-<unavailable>}"
    printf '  report=%s\n' "${REPORT_FILE:-<work-dir>/report.md}"
    if [ "$PREREQ_OK" -eq 1 ]; then
        printf '  prerequisites=OK\n'
    else
        printf '  prerequisites=MISSING: %s\n' "$PREREQ_MISSING"
    fi
}

if [ "$DRY_RUN" -eq 1 ]; then
    print_config
    cat <<EOF

planned steps (dry-run; no server started, no files written):
  1. compile pg_regress from $REGRESS_DIR/pg_regress.c and pg_regress_main.c
     with $CC_BIN against PG18 headers/libs from $PG_CONFIG
  2. initdb disposable pgrust cluster with --no-locale --encoding UTF8 -U postgres -A trust
  3. start pgrust server on unix socket only (dynamic port, io_method=sync,
     max_stack_depth=60000, shared_buffers=16MB, ulimit -s 65520,
     RUST_MIN_STACK=33554432)
  4. create database regression and apply test_setup.sql fixture
     (expected unsupported C regress.so helper error is logged)
  5. run pg_regress --use-existing with official psql for: $RUN_TESTS
  6. capture logs/results/regression.diffs and stop/clean disposable server
EOF
    if [ -n "$SKIPPED_LIST" ]; then
        printf '\nskipped tests:\n'
        printf '%s' "$SKIPPED_LIST" | while IFS='|' read -r name reason; do
            [ -n "$name" ] && printf '  - %s: %s\n' "$name" "$reason"
        done
    fi
    if [ "$PREREQ_OK" -ne 1 ]; then
        printf '\ndry-run prerequisite warnings: %s\n' "$PREREQ_MISSING"
    fi
    exit 0
fi

[ "$PREREQ_OK" -eq 1 ] || die "prerequisites failed: $PREREQ_MISSING"

# ---------------------------------------------------------------------------
# Run directory layout and cleanup
# ---------------------------------------------------------------------------
mkdir -p "$RUN_DIR"
if [ "$OWN_RUN_DIR" -eq 0 ] && [ ! -w "$RUN_DIR" ]; then
    die "work directory is not writable: $RUN_DIR"
fi
LOG_DIR="$RUN_DIR/logs"
OUT_DIR="$RUN_DIR/out"
mkdir -p "$LOG_DIR" "$OUT_DIR"

SERVER_PID=""
SERVER_STARTED=0
SOCKET_DIR=""
PORT=""

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [ "${SERVER_STARTED:-0}" -eq 1 ] && [ -n "${SERVER_PID:-}" ]; then
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -INT "$SERVER_PID" 2>/dev/null
            local i=0
            while [ "$i" -lt 50 ] && kill -0 "$SERVER_PID" 2>/dev/null; do
                sleep 0.1
                i=$((i + 1))
            done
            if kill -0 "$SERVER_PID" 2>/dev/null; then
                kill -TERM "$SERVER_PID" 2>/dev/null
                sleep 0.5
            fi
            if kill -0 "$SERVER_PID" 2>/dev/null; then
                kill -KILL "$SERVER_PID" 2>/dev/null
            fi
        fi
        wait "$SERVER_PID" 2>/dev/null
    fi
    if [ "${KEEP:-0}" -ne 1 ]; then
        if [ -n "${SOCKET_DIR:-}" ] && [ -d "$SOCKET_DIR" ]; then
            case "$SOCKET_DIR" in
                /tmp/pgrust-sql-sock.*|"${RUN_DIR:-/nonexistent}"/sock)
                    rm -rf -- "$SOCKET_DIR"
                    ;;
            esac
        fi
        if [ "${OWN_RUN_DIR:-0}" -eq 1 ] && [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
            rm -rf -- "$RUN_DIR"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Build/cache pg_regress
# ---------------------------------------------------------------------------
PGREGRESS_BIN="$RUN_DIR/pg_regress"
BUILD_LOG="$LOG_DIR/pg_regress-build.log"

build_pg_regress() {
    if [ -x "$PGREGRESS_BIN" ]; then
        info "reusing cached pg_regress: $PGREGRESS_BIN"
        return 0
    fi
    info "building pg_regress from vendored 18.6 source against $PG_CONFIG"
    local build_src="$RUN_DIR/pg_regress-src"
    local inc inc_server lib pkglib cppflags ldflags extra_inc extra_lib pg_libs host_tuple dlsuffix
    mkdir -p "$build_src"
    inc=$("$PG_CONFIG" --includedir)
    inc_server=$("$PG_CONFIG" --includedir-server)
    lib=$("$PG_CONFIG" --libdir)
    pkglib=$("$PG_CONFIG" --pkglibdir)
    cppflags=$("$PG_CONFIG" --cppflags)
    ldflags=$("$PG_CONFIG" --ldflags)
    pg_libs=$("$PG_CONFIG" --libs)
    extra_inc=""
    for tok in $cppflags; do
        case "$tok" in
            -I*) extra_inc="$extra_inc $tok" ;;
        esac
    done
    extra_lib=""
    for tok in $ldflags; do
        case "$tok" in
            -L*) extra_lib="$extra_lib $tok" ;;
        esac
    done
    host_tuple="$(uname -m)-$(uname -s | tr '[:upper:]' '[:lower:]')"

    cat > "$build_src/pg_config_paths.h" <<EOF
#define PGBINDIR "$PG_BIN_ABS"
#define PGSHAREDIR "$("$PG_CONFIG" --sharedir)"
#define SYSCONFDIR "$("$PG_CONFIG" --sysconfdir)"
#define INCLUDEDIR "$inc"
#define PKGINCLUDEDIR "$("$PG_CONFIG" --pkgincludedir)"
#define INCLUDEDIRSERVER "$("$PG_CONFIG" --includedir-server)"
#define PKGLIBDIR "$("$PG_CONFIG" --pkglibdir)"
#define LOCALEDIR "$("$PG_CONFIG" --localedir)"
#define DOCDIR "$("$PG_CONFIG" --docdir)"
#define HTMLDIR "$("$PG_CONFIG" --htmldir)"
#define MANDIR "$("$PG_CONFIG" --mandir)"
EOF

    # pg_regress.c needs the generated pg_config_paths.h and frontend/server
    # headers. Only -I flags are taken from pg_config --cppflags so a stale
    # -isysroot on the host does not break the compile. Keep internal headers
    # first (Homebrew layout) but also include --includedir-server and link
    # with --pkglibdir, which Debian splits out of --includedir/--libdir.
    # shellcheck disable=SC2086
    if ! "$CC_BIN" -O2 \
        -I"$build_src" -I"$inc/internal" -I"$inc_server" -I"$inc/server" -I"$inc" $extra_inc \
        -DHOST_TUPLE="\"$host_tuple\"" -DSHELLPROG="\"/bin/sh\"" \
        "$REGRESS_DIR/pg_regress.c" "$REGRESS_DIR/pg_regress_main.c" \
        -L"$lib" -L"$pkglib" $extra_lib $pg_libs -lpq \
        -o "$PGREGRESS_BIN" >"$BUILD_LOG" 2>&1; then
        cat "$BUILD_LOG" >&2
        die "failed to compile pg_regress (log: $BUILD_LOG)"
    fi
    [ -x "$PGREGRESS_BIN" ] || die "pg_regress build did not produce $PGREGRESS_BIN"
    dlsuffix=$(awk '/^#define[ \t]+DLSUFFIX[ \t]+/ { gsub(/"/, "", $3); print $3; exit }' "$inc/pg_config.h" 2>/dev/null || true)
    if [ -z "$dlsuffix" ]; then
        dlsuffix=".so"
    fi
    printf '%s\n' "$dlsuffix" > "$RUN_DIR/dl_suffix"
    info "built pg_regress: $PGREGRESS_BIN ($("$PGREGRESS_BIN" --version 2>&1 | head -n 1 || true))"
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

# ---------------------------------------------------------------------------
# Disposable pgrust cluster
# ---------------------------------------------------------------------------
start_cluster() {
    DATA_DIR="$RUN_DIR/data"
    mkdir -p "$DATA_DIR"
    if ! SOCKET_DIR=$(mktemp -d "/tmp/pgrust-sql-sock.XXXXXX" 2>/dev/null); then
        SOCKET_DIR="$RUN_DIR/sock"
        mkdir -p "$SOCKET_DIR"
    fi
    if ! PORT=$(choose_free_port); then
        die "could not choose a free port"
    fi

    info "initializing disposable pgrust cluster ($DATA_DIR)"
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        export PGRUST_PGSHAREDIR="$SHARE_DIR"
        if [ -d "$SHARE_DIR/timezone" ]; then
            export PGRUST_TZDIR="$SHARE_DIR/timezone"
        fi
        exec "$INITDB_BIN" -D "$DATA_DIR" --no-locale --encoding UTF8 -U postgres -A trust
    ) >"$LOG_DIR/initdb.log" 2>&1 || {
        tail -n 40 "$LOG_DIR/initdb.log" >&2 || true
        die "pgrust initdb failed (log: $LOG_DIR/initdb.log)"
    }
    [ -f "$DATA_DIR/PG_VERSION" ] || die "initdb exited 0 but $DATA_DIR/PG_VERSION is missing"

    : > "$LOG_DIR/server.log"
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        export PGRUST_PGSHAREDIR="$SHARE_DIR"
        if [ -d "$SHARE_DIR/timezone" ]; then
            export PGRUST_TZDIR="$SHARE_DIR/timezone"
        fi
        exec "$POSTGRES_BIN" -D "$DATA_DIR" -k "$SOCKET_DIR" -p "$PORT" \
            -c "listen_addresses=" \
            -c "io_method=sync" \
            -c "max_stack_depth=60000" \
            -c "shared_buffers=16MB"
    ) >>"$LOG_DIR/server.log" 2>&1 &
    SERVER_PID=$!
    SERVER_STARTED=1
    printf '%s\n' "$SERVER_PID" > "$RUN_DIR/server.pid"

    local i=0 max_ticks
    max_ticks=$((TIMEOUT * 5))
    while [ "$i" -lt "$max_ticks" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            tail -n 40 "$LOG_DIR/server.log" >&2 || true
            die "pgrust server exited during startup (log: $LOG_DIR/server.log)"
        fi
        if PGHOST="$SOCKET_DIR" PGPORT="$PORT" PGUSER=postgres PGCONNECT_TIMEOUT=5 \
            "$PG_PSQL" -X -q -d postgres -Atqc 'SELECT 1' >/dev/null 2>&1; then
            info "pgrust server ready on $SOCKET_DIR port $PORT pid $SERVER_PID"
            return 0
        fi
        sleep 0.2
        i=$((i + 1))
    done
    tail -n 40 "$LOG_DIR/server.log" >&2 || true
    die "pgrust server not ready within ${TIMEOUT}s (log: $LOG_DIR/server.log)"
}

# ---------------------------------------------------------------------------
# Fixture setup (upstream test_setup.sql; C regress.so helper expected to fail)
# ---------------------------------------------------------------------------
SETUP_ERROR_COUNT=0
SETUP_TABLES_OK=0

prepare_regression_db() {
    info "creating database regression and applying test_setup.sql fixture"
    if ! PGHOST="$SOCKET_DIR" PGPORT="$PORT" PGUSER=postgres \
        "$PG_PSQL" -X -q -d postgres -c 'DROP DATABASE IF EXISTS regression' \
        >"$LOG_DIR/dropdb.log" 2>&1; then
        cat "$LOG_DIR/dropdb.log" >&2 || true
        die "failed to drop old regression database"
    fi
    if ! PGHOST="$SOCKET_DIR" PGPORT="$PORT" PGUSER=postgres \
        "$PG_PSQL" -X -q -d postgres -c 'CREATE DATABASE regression' \
        >"$LOG_DIR/createdb.log" 2>&1; then
        cat "$LOG_DIR/createdb.log" >&2 || true
        die "failed to create regression database"
    fi

    local dlsuffix
    dlsuffix=$(cat "$RUN_DIR/dl_suffix" 2>/dev/null || true)
    if [ -z "$dlsuffix" ]; then
        local inc
        inc=$("$PG_CONFIG" --includedir)
        dlsuffix=$(awk '/^#define[ \t]+DLSUFFIX[ \t]+/ { gsub(/"/, "", $3); print $3; exit }' "$inc/pg_config.h" 2>/dev/null || true)
        [ -n "$dlsuffix" ] || dlsuffix=".so"
    fi
    mkdir -p "$RUN_DIR/no-extension"

    set +e
    PGHOST="$SOCKET_DIR" PGPORT="$PORT" PGUSER=postgres \
        PG_ABS_SRCDIR="$REGRESS_DIR" \
        PG_LIBDIR="$RUN_DIR/no-extension" \
        PG_DLSUFFIX="$dlsuffix" \
        "$PG_PSQL" -X -a -q -d regression \
        < "$REGRESS_DIR/sql/test_setup.sql" >"$LOG_DIR/setup.log" 2>&1
    local setup_rc=$?
    set -e
    SETUP_ERROR_COUNT=$(grep -c '^ERROR:' "$LOG_DIR/setup.log" 2>/dev/null || true)
    if [ "$setup_rc" -ne 0 ]; then
        info "test_setup.sql psql exited $setup_rc (see $LOG_DIR/setup.log)"
    fi

    local tables
    tables=$(PGHOST="$SOCKET_DIR" PGPORT="$PORT" PGUSER=postgres \
        "$PG_PSQL" -X -q -d regression -Atqc \
        "SELECT count(*) FROM pg_class WHERE relname IN ('int4_tbl','text_tbl','char_tbl','onek')" 2>/dev/null || true)
    if [ "$tables" != "4" ]; then
        tail -n 40 "$LOG_DIR/setup.log" >&2 || true
        die "test_setup.sql did not create the expected fixture tables (found $tables/4; log: $LOG_DIR/setup.log)"
    fi
    SETUP_TABLES_OK=1
    info "fixture ready (test_setup.sql errors: $SETUP_ERROR_COUNT; expected C regress.so helper is unsupported by pgrust)"
}

# ---------------------------------------------------------------------------
# pg_regress execution with overall timeout
# ---------------------------------------------------------------------------
run_with_timeout() {
    local secs="$1"
    local logfile="$2"
    shift 2
    "$@" >"$logfile" 2>&1 &
    local pid=$!
    local start now
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        now=$(date +%s)
        if [ $((now - start)) -ge "$secs" ]; then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 1
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
    done
    wait "$pid"
}

PGREGRESS_LOG="$LOG_DIR/pg_regress.log"
PGREGRESS_RC=0
PASS_COUNT=0
FAIL_COUNT=0

run_pg_regress() {
    info "running pg_regress --use-existing for:$RUN_TESTS"
    set +e
    (
        cd "$RUN_DIR" || exit 1
        # shellcheck disable=SC2086
        set -- "$PGREGRESS_BIN" --use-existing \
            --host="$SOCKET_DIR" --port="$PORT" --user=postgres \
            --bindir="$PG_BIN_ABS" \
            --inputdir="$REGRESS_DIR" \
            --expecteddir="$REGRESS_DIR/expected" \
            --outputdir="$OUT_DIR" \
            --encoding=UTF8 \
            $RUN_TESTS
        run_with_timeout "$TIMEOUT" "$PGREGRESS_LOG" "$@"
    )
    PGREGRESS_RC=$?
    set -e
    if [ "$PGREGRESS_RC" -eq 124 ]; then
        info "pg_regress timed out after ${TIMEOUT}s"
    fi
    PASS_COUNT=$(grep -c '^ok ' "$PGREGRESS_LOG" 2>/dev/null || true)
    FAIL_COUNT=$(grep -c '^not ok ' "$PGREGRESS_LOG" 2>/dev/null || true)
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------
write_report() {
    local overall="$1"
    local report_path="$RUN_DIR/report.md"
    local diffs_file="$OUT_DIR/regression.diffs"
    local diff_lines=0
    if [ -f "$diffs_file" ]; then
        diff_lines=$(wc -l < "$diffs_file" | tr -d '[:space:]')
    fi
    {
        printf '# SQL regression live results (pgrust)\n\n'
        printf -- '- Overall: **%s**\n' "$overall"
        printf -- '- Generated: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf -- '- pg_regress exit code: `%s`\n' "$PGREGRESS_RC"
        printf -- '- Executed tests: %s passed, %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
        printf -- '- pgrust binaries: `%s`\n' "$BIN_DIR"
        printf -- '- pgrust versions: postgres=`%s`; initdb=`%s`; psql=`%s`\n' \
            "${POSTGRES_VERSION_LINE:-?}" "${INITDB_VERSION_LINE:-?}" "${PGRUST_PSQL_VERSION_LINE:-?}"
        printf -- '- Official PG18 tools: `%s`; pg_config=`%s`; psql=`%s`\n' \
            "$PG_BIN_ABS" "${PG_CONFIG_VERSION:-?}" "${PG_VERSION_LINE:-?}"
        printf -- '- pg_regress: `%s` (compiled from vendored `crates/postgres-18.6-reference/src/test/regress`)\n' "$PGREGRESS_BIN"
        printf -- '- Regression corpus: `%s`\n' "$REGRESS_DIR"
        printf -- '- Client note: official PG18 psql used as default client (pgrust psql supports `-a`/core `\\pset`, not the full C option surface); server under test is pgrust.\n'
        printf -- '- Fixture: `test_setup.sql` applied separately; essential tables OK=%s; logged errors=%s (expected unsupported C regress.so helper)\n' \
            "$SETUP_TABLES_OK" "$SETUP_ERROR_COUNT"
        printf -- '- Tests requested: `%s`\n' "$RUN_TESTS"
        printf -- '- Timeout: %ss\n\n' "$TIMEOUT"

        printf '## Per-test results (pg_regress TAP lines)\n\n```text\n'
        if [ -f "$PGREGRESS_LOG" ]; then
            grep -E '^(ok|not ok) |^1\.\.|^# ' "$PGREGRESS_LOG" 2>/dev/null || true
        fi
        printf '```\n\n'

        if [ -n "$SKIPPED_LIST" ]; then
            printf '## Excluded / skipped tests\n\n'
            printf '%s' "$SKIPPED_LIST" | while IFS='|' read -r name reason; do
                [ -n "$name" ] && printf -- '- `%s`: %s\n' "$name" "$reason"
            done
            printf '\n'
        fi

        if [ "$FAIL_COUNT" -gt 0 ] || [ "$PGREGRESS_RC" -ne 0 ]; then
            printf '## Diff summary\n\n'
            printf -- '- Full diffs: `%s` (%s lines)\n' "$diffs_file" "$diff_lines"
            printf -- '- Raw results: `%s/results/`\n' "$OUT_DIR"
            printf -- '- Full pg_regress log: `%s`\n\n' "$PGREGRESS_LOG"
            if [ -f "$diffs_file" ] && [ "$diff_lines" -gt 0 ]; then
                printf '```diff\n'
                sed -n '1,160p' "$diffs_file"
                if [ "$diff_lines" -gt 160 ]; then
                    printf '... (%s more lines; see full diffs file)\n' "$((diff_lines - 160))"
                fi
                printf '```\n\n'
            fi
            if [ ! -s "$PGREGRESS_LOG" ] || [ "$FAIL_COUNT" -eq 0 ]; then
                printf '### pg_regress log tail\n\n```text\n'
                tail -n 60 "$PGREGRESS_LOG" 2>/dev/null || true
                printf '```\n\n'
            fi
        fi

        printf '## Setup log summary\n\n'
        printf '```text\n'
        grep -n -E '^ERROR:|^psql:' "$LOG_DIR/setup.log" 2>/dev/null | head -n 20 || true
        printf '```\n\n'

        printf '## Artifacts\n\n'
        printf -- '- Run dir: `%s`\n' "$RUN_DIR"
        printf -- '- Logs: `%s`\n' "$LOG_DIR"
        printf -- '- Output results: `%s`\n' "$OUT_DIR"
        printf -- '- Server pid file: `%s`\n' "$RUN_DIR/server.pid"
    } > "$report_path"

    if [ -n "$REPORT_FILE" ] && [ "$REPORT_FILE" != "$report_path" ]; then
        mkdir -p "$(dirname "$REPORT_FILE")" 2>/dev/null || true
        cp "$report_path" "$REPORT_FILE" || die "failed to write report: $REPORT_FILE"
    fi
    if [ -n "$REPORT_FILE" ]; then
        info "report written: $REPORT_FILE"
    else
        info "report written: $report_path"
    fi
}

# ---------------------------------------------------------------------------
# Main flow
# ---------------------------------------------------------------------------
print_config
build_pg_regress
start_cluster
prepare_regression_db
run_pg_regress

if [ "$PGREGRESS_RC" -eq 0 ] && [ "$FAIL_COUNT" -eq 0 ]; then
    OVERALL="PASS"
else
    OVERALL="FAIL"
fi

if [ -f "$PGREGRESS_LOG" ]; then
    cat "$PGREGRESS_LOG"
fi

write_report "$OVERALL"

printf '%s: %s: %s passed, %s failed, %s skipped (pg_regress rc=%s)\n' \
    "$SCRIPT_NAME" "$OVERALL" "$PASS_COUNT" "$FAIL_COUNT" \
    "$(printf '%s' "$SKIPPED_LIST" | grep -c . 2>/dev/null || true)" "$PGREGRESS_RC"

if [ -f "$OUT_DIR/regression.diffs" ] && [ -s "$OUT_DIR/regression.diffs" ]; then
    info "diffs: $OUT_DIR/regression.diffs"
fi
if [ "$KEEP" -eq 1 ] || [ "$OWN_RUN_DIR" -eq 0 ]; then
    info "artifacts retained: $RUN_DIR"
else
    info "temporary run directory will be removed (pass --keep to retain)"
fi

if [ "$OVERALL" = "PASS" ]; then
    exit 0
fi
exit 1
