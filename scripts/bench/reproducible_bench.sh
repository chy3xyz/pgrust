#!/usr/bin/env bash
# reproducible_bench.sh - minimal, honest benchmark driver for pgrust vs PostgreSQL 18.
#
# Runs pinned workload suites against an explicit test database and schema:
#   analytics - deterministic synthetic fixture + SQL queries under
#               benchmarks/queries/ (use --storage heap|columnar)
#   oltp      - official PostgreSQL 18 pgbench built-in workload in the same
#               explicit test schema (requires --init the first time)
#
# Writes metadata.json, results.json and results.csv into the output directory.
# Refuses reserved database/schema names and never creates or drops objects
# outside the explicitly named schema. --init is the only destructive mode and
# drops/recreates that one schema in the test database.
#
# Compatible with macOS bash 3.2 and Linux bash (no associative arrays).
#
# Exit codes: 0 success, 1 runtime failure, 2 usage/validation error.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
QUERIES_DIR="$PROJECT_ROOT/benchmarks/queries"
DRIVER_VERSION="1.1"

usage() {
    cat <<'EOF'
reproducible_bench.sh - reproducible pgrust / PostgreSQL 18 benchmark driver

Usage:
  scripts/bench/reproducible_bench.sh --database DB --schema SCHEMA [options]
  scripts/bench/reproducible_bench.sh --plan --database DB --schema SCHEMA [options]
  scripts/bench/reproducible_bench.sh --help

Required:
  --database, --db DB       Explicit test database. Refuses postgres, template0,
                            template1. (env: BENCH_DATABASE)
  --schema SCHEMA           Explicit lowercase benchmark schema matching
                            [a-z_][a-z0-9_]{0,62}; refuses public, pg_catalog,
                            information_schema, pg_toast and pg_temp_*.
                            (env: BENCH_SCHEMA)

Connection / tools:
  --host HOST               Server host/socket directory (env: PGHOST or --host)
  --port PORT               Server port (env: PGPORT or --port)
  --user USER               Database user (env: PGUSER or --user)
  --pg-bin DIR              Directory containing psql/pgbench (env: PG_BIN).
                            Default: locate psql/pgbench on PATH.
  Passwords are never accepted as flags; use PGPASSWORD or ~/.pgpass.

Workload selection:
  --suite NAME              analytics | oltp | all (default: all)
                            (env: BENCH_SUITE)
  --storage METHOD          heap | columnar for the analytics fixture
                            (default: heap; env: BENCH_STORAGE)
                            columnar requires a pgrust server and registers
                            pgrcolumnar if it is not already registered.
  --scale N                 Fixture scale / pgbench scale (default: 1)
                            analytics scale 1 = 200000 events, 20000 users,
                            2000 tenants. (env: BENCH_SCALE)
  --seed TEXT               Deterministic fixture seed (default: w11-v1)
                            (env: BENCH_SEED)
  --warmups N               Untimed warmup runs per query/workload (default: 2)
                            (env: BENCH_WARMUPS)
  --reps N                  Timed repetitions (default: 5; env: BENCH_REPS)
  --clients N               pgbench clients (default: 1; env: BENCH_CLIENTS)
  --threads N               pgbench threads (default: 1; env: BENCH_THREADS)
  --transactions N          pgbench transactions per client per run
                            (default: 200; env: BENCH_TRANSACTIONS)
  --protocol MODE           pgbench protocol: simple | extended | prepared
                            (default: simple; env: BENCH_PROTOCOL)
  --oltp-workload NAME      pgbench builtin: tpcb-like | select-only
                            (default: tpcb-like; env: BENCH_OLTP_WORKLOAD)
  --random-seed N           pgbench deterministic random seed (default: 42)

Safety / mode:
  --init                    DESTRUCTIVE opt-in: drop and recreate only SCHEMA
                            in the explicit test database, load the analytics
                            fixture (or initialize pgbench tables) there.
                            Without --init the driver only reads/verifies that
                            the fixture tables already exist; pgbench still
                            writes inside its initialized test tables.
  --plan                    Print the planned commands and tool availability
                            without connecting or modifying anything.
  --output DIR              Artifact directory (default:
                            ./bench-results/run-<UTC timestamp>-<pid>)
                            (env: BENCH_OUTPUT_DIR)

Artifacts (written to --output):
  metadata.json             Environment, hardware, git commit, server version,
                            GUCs, connection target, workload parameters.
  results.json              Structured per-workload samples and statistics.
  results.csv               Long-form rows:
                            suite,workload,rep,metric,value,unit,result_sha256
  raw/                      Raw psql/pgbench outputs and timing logs.

Examples:
  # Plan only (no server contact):
  scripts/bench/reproducible_bench.sh --plan --database bench_test --schema w11_bench

  # Create test DB once, then initialize and benchmark pgrust columnar:
  createdb -h /tmp -p 5433 -U postgres pgrust_bench
  PG_BIN=/path/to/pgrust/bin scripts/bench/reproducible_bench.sh \
    --host /tmp --port 5433 --user postgres --database pgrust_bench \
    --schema w11_bench --suite analytics --storage columnar --init \
    --scale 1 --warmups 2 --reps 5 --output bench-results/pgrust-col

  # Same queries on native PostgreSQL 18 heap for comparison:
  PG_BIN=/usr/lib/postgresql/18/bin scripts/bench/reproducible_bench.sh \
    --host /tmp --port 5432 --user postgres --database pg18_bench \
    --schema w11_bench --suite analytics --storage heap --init \
    --scale 1 --warmups 2 --reps 5 --output bench-results/pg18-heap

  # pgbench OLTP in the explicit test schema:
  scripts/bench/reproducible_bench.sh --database bench_test --schema w11_bench \
    --suite oltp --init --scale 1 --clients 1 --threads 1 --transactions 200

Notes:
  * This is a small synthetic harness, not ClickBench/TPC-H/TPC-DS. Published
    README claims remain unverified; see docs/production/performance-gates.md.
  * Run against a disposable test database, not production data.
  * Results require the metadata.json produced next to them; do not quote a
    number without its environment and server version.
EOF
}

die() {
    echo "reproducible_bench: error: $*" >&2
    exit 1
}

usage_error() {
    echo "reproducible_bench: usage error: $*" >&2
    echo "Try --help for usage." >&2
    exit 2
}

note() {
    echo "reproducible_bench: $*"
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

require_uint() {
    is_uint "$2" || usage_error "$1 must be a non-negative integer (got '$2')"
}

# ---- defaults / option parsing ---------------------------------------------
PG_BIN="${PG_BIN:-}"
HOST="${PGHOST:-}"
PORT="${PGPORT:-}"
USER_NAME="${PGUSER:-}"
DATABASE="${BENCH_DATABASE:-}"
SCHEMA="${BENCH_SCHEMA:-}"
SUITE="${BENCH_SUITE:-all}"
STORAGE="${BENCH_STORAGE:-heap}"
SCALE="${BENCH_SCALE:-1}"
SEED="${BENCH_SEED:-w11-v1}"
WARMUPS="${BENCH_WARMUPS:-2}"
REPS="${BENCH_REPS:-5}"
CLIENTS="${BENCH_CLIENTS:-1}"
THREADS="${BENCH_THREADS:-1}"
TRANSACTIONS="${BENCH_TRANSACTIONS:-200}"
PROTOCOL="${BENCH_PROTOCOL:-simple}"
OLTP_WORKLOAD="${BENCH_OLTP_WORKLOAD:-tpcb-like}"
RANDOM_SEED="${BENCH_RANDOM_SEED:-42}"
OUTPUT_DIR="${BENCH_OUTPUT_DIR:-}"
INIT=0
PLAN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --database|--db)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            DATABASE="$2"
            shift 2
            ;;
        --schema)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            SCHEMA="$2"
            shift 2
            ;;
        --host)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            HOST="$2"
            shift 2
            ;;
        --port)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            PORT="$2"
            shift 2
            ;;
        --user)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            USER_NAME="$2"
            shift 2
            ;;
        --pg-bin)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            PG_BIN="$2"
            shift 2
            ;;
        --suite)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            SUITE="$2"
            shift 2
            ;;
        --storage)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            STORAGE="$2"
            shift 2
            ;;
        --scale)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            SCALE="$2"
            shift 2
            ;;
        --seed)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            SEED="$2"
            shift 2
            ;;
        --warmups)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            WARMUPS="$2"
            shift 2
            ;;
        --reps)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            REPS="$2"
            shift 2
            ;;
        --clients)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            CLIENTS="$2"
            shift 2
            ;;
        --threads)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            THREADS="$2"
            shift 2
            ;;
        --transactions)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            TRANSACTIONS="$2"
            shift 2
            ;;
        --protocol)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            PROTOCOL="$2"
            shift 2
            ;;
        --oltp-workload)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            OLTP_WORKLOAD="$2"
            shift 2
            ;;
        --random-seed)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            RANDOM_SEED="$2"
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || usage_error "$1 requires a value"
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --init)
            INIT=1
            shift
            ;;
        --plan|--dry-run)
            PLAN=1
            shift
            ;;
        --)
            shift
            break
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

# ---- validation ------------------------------------------------------------
[ -n "$DATABASE" ] || usage_error "explicit --database (test database) is required"
[ -n "$SCHEMA" ] || usage_error "explicit --schema (test schema) is required"

case "$DATABASE" in
    postgres|template0|template1)
        usage_error "refusing reserved database '$DATABASE'; create and name an explicit test database"
        ;;
esac

case "$SCHEMA" in
    ''|*[!a-z0-9_]*|[0-9]*)
        usage_error "schema must match [a-z_][a-z0-9_]{0,62} (got '$SCHEMA')"
        ;;
    public|pg_catalog|information_schema|pg_toast|pg_temp_*)
        usage_error "refusing reserved schema '$SCHEMA'; use an explicit test schema"
        ;;
esac
if [ "${#SCHEMA}" -gt 63 ]; then
    usage_error "schema name longer than 63 characters"
fi

case "$SUITE" in
    analytics|oltp|all) ;;
    *) usage_error "--suite must be analytics, oltp or all (got '$SUITE')" ;;
esac

case "$STORAGE" in
    heap|columnar) ;;
    *) usage_error "--storage must be heap or columnar (got '$STORAGE')" ;;
esac

case "$PROTOCOL" in
    simple|extended|prepared) ;;
    *) usage_error "--protocol must be simple, extended or prepared (got '$PROTOCOL')" ;;
esac

case "$OLTP_WORKLOAD" in
    tpcb-like|select-only) ;;
    *) usage_error "--oltp-workload must be tpcb-like or select-only (got '$OLTP_WORKLOAD')" ;;
esac

case "$SEED" in
    ''|*[!A-Za-z0-9._-]*)
        usage_error "--seed must contain only letters, digits, '.', '_' or '-' (got '$SEED')"
        ;;
esac

require_uint "--scale" "$SCALE"
require_uint "--warmups" "$WARMUPS"
require_uint "--reps" "$REPS"
require_uint "--clients" "$CLIENTS"
require_uint "--threads" "$THREADS"
require_uint "--transactions" "$TRANSACTIONS"
require_uint "--random-seed" "$RANDOM_SEED"
[ "$SCALE" -ge 1 ] || usage_error "--scale must be >= 1"
[ "$REPS" -ge 1 ] || usage_error "--reps must be >= 1"
[ "$CLIENTS" -ge 1 ] || usage_error "--clients must be >= 1"
[ "$THREADS" -ge 1 ] || usage_error "--threads must be >= 1"
[ "$TRANSACTIONS" -ge 1 ] || usage_error "--transactions must be >= 1"

# --storage selects the fixture access method: heap -> heap, columnar -> pgrcolumnar.
if [ "$STORAGE" = "columnar" ]; then
    TABLE_AM="pgrcolumnar"
else
    TABLE_AM="heap"
fi

if [ -z "$OUTPUT_DIR" ]; then
    OUTPUT_DIR="$PWD/bench-results/run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
fi

# ---- tool resolution -------------------------------------------------------
PSQL=""
PGBENCH=""
if [ -n "$PG_BIN" ]; then
    if [ -d "$PG_BIN" ]; then
        PSQL="$PG_BIN/psql"
        PGBENCH="$PG_BIN/pgbench"
    fi
else
    PSQL="$(command -v psql 2>/dev/null || true)"
    PGBENCH="$(command -v pgbench 2>/dev/null || true)"
fi

needs_analytics=0
needs_oltp=0
case "$SUITE" in
    analytics) needs_analytics=1 ;;
    oltp) needs_oltp=1 ;;
    all) needs_analytics=1; needs_oltp=1 ;;
esac

# ---- plan mode -------------------------------------------------------------
if [ "$PLAN" -eq 1 ]; then
    echo "PLAN: reproducible_bench.sh v$DRIVER_VERSION"
    echo "PLAN: database=$DATABASE schema=$SCHEMA suite=$SUITE storage=$STORAGE scale=$SCALE seed=$SEED warmups=$WARMUPS reps=$REPS"
    echo "PLAN: host=${HOST:-<libpq default>} port=${PORT:-<libpq default>} user=${USER_NAME:-<libpq default>} pg_bin=${PG_BIN:-<PATH>}"
    echo "PLAN: output_dir=$OUTPUT_DIR"
    if [ -n "$PSQL" ] && [ -x "$PSQL" ]; then
        echo "PLAN: psql=$PSQL (found)"
    else
        echo "PLAN: psql=${PSQL:-psql} (NOT FOUND; analytics and preflight will fail unless PG_BIN/PATH provides it)"
    fi
    if [ -n "$PGBENCH" ] && [ -x "$PGBENCH" ]; then
        echo "PLAN: pgbench=$PGBENCH (found)"
    else
        echo "PLAN: pgbench=${PGBENCH:-pgbench} (NOT FOUND; oltp suite will fail unless PG_BIN/PATH provides it)"
    fi
    echo "PLAN: connection env: PGOPTIONS will set search_path=$SCHEMA (PGHOST/PGPORT/PGUSER/PGPASSWORD or flags)"
    if [ "$INIT" -eq 1 ]; then
        echo "PLAN: [init] psql -X -q -v ON_ERROR_STOP=1 -c 'DROP SCHEMA IF EXISTS \"$SCHEMA\" CASCADE; CREATE SCHEMA \"$SCHEMA\";'"
    else
        echo "PLAN: [no --init] verify fixture tables exist in schema '$SCHEMA'; refuse to modify schema"
    fi
    if [ "$needs_analytics" -eq 1 ]; then
        if [ "$STORAGE" = "columnar" ]; then
            echo "PLAN: [analytics] register pgrust pgrcolumnar access method if absent (requires pgrust server)"
        fi
        if [ "$INIT" -eq 1 ]; then
            echo "PLAN: [analytics] psql -X -q -v ON_ERROR_STOP=1 -v table_am=$TABLE_AM -v scale=$SCALE -v seed=$SEED -f benchmarks/queries/fixture.sql"
        fi
        printf '%s\n' "PLAN: [analytics] for each benchmarks/queries/queries/*.sql: 1 result-digest run, then $((WARMUPS + REPS)) timed runs (warmups=$WARMUPS, reps=$REPS) via psql \\timing on"
    fi
    if [ "$needs_oltp" -eq 1 ]; then
        if [ "$INIT" -eq 1 ]; then
            echo "PLAN: [oltp] pgbench -i -s $SCALE -n (tables created in schema '$SCHEMA' via PGOPTIONS search_path)"
        else
            echo "PLAN: [oltp] verify pgbench_accounts/pgbench_branches/pgbench_tellers exist in schema '$SCHEMA'"
        fi
        echo "PLAN: [oltp] $WARMUPS warmup + $REPS timed runs: pgbench -n -M $PROTOCOL --random-seed=$RANDOM_SEED -c $CLIENTS -j $THREADS -t $TRANSACTIONS -b $OLTP_WORKLOAD [-l]"
    fi
    echo "PLAN: artifacts: $OUTPUT_DIR/metadata.json, results.json, results.csv, raw/"
    echo "PLAN: no server contacted and no files written (plan mode)"
    exit 0
fi

# ---- preflight (run mode) --------------------------------------------------
if [ -z "$PSQL" ] || [ ! -x "$PSQL" ]; then
    die "psql not found (PG_BIN='${PG_BIN:-}', try --pg-bin DIR or put psql on PATH)"
fi
if [ "$needs_oltp" -eq 1 ]; then
    if [ -z "$PGBENCH" ] || [ ! -x "$PGBENCH" ]; then
        die "pgbench not found (PG_BIN='${PG_BIN:-}'); install official PostgreSQL 18 client tools or pass --pg-bin DIR"
    fi
fi

if [ ! -f "$QUERIES_DIR/fixture.sql" ]; then
    die "missing benchmark fixture: $QUERIES_DIR/fixture.sql"
fi
if [ "$needs_analytics" -eq 1 ]; then
    query_found=0
    for qf in "$QUERIES_DIR/queries"/*.sql; do
        if [ -f "$qf" ]; then
            query_found=1
        fi
    done
    [ "$query_found" -eq 1 ] || die "no analytical query files under $QUERIES_DIR/queries/"
fi

PSQL_ARGS=()
PGBENCH_ARGS=()
if [ -n "$HOST" ]; then
    PSQL_ARGS+=(-h "$HOST")
    PGBENCH_ARGS+=(-h "$HOST")
fi
if [ -n "$PORT" ]; then
    PSQL_ARGS+=(-p "$PORT")
    PGBENCH_ARGS+=(-p "$PORT")
fi
if [ -n "$USER_NAME" ]; then
    PSQL_ARGS+=(-U "$USER_NAME")
    PGBENCH_ARGS+=(-U "$USER_NAME")
fi
PSQL_ARGS+=(-d "$DATABASE")
PGBENCH_ARGS+=(-d "$DATABASE")

BASE_PGOPTIONS="${PGOPTIONS:-}"
export PGOPTIONS="${BASE_PGOPTIONS:+$BASE_PGOPTIONS }-c search_path=$SCHEMA"

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
mkdir -p "$OUTPUT_DIR/raw"

if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c 'SELECT 1' >/dev/null 2>"$OUTPUT_DIR/raw/connect.err"; then
    cat "$OUTPUT_DIR/raw/connect.err" >&2
    die "cannot connect to database '$DATABASE' on host '${HOST:-<default>}' port '${PORT:-<default>}' as '${USER_NAME:-<default>}' (check server, PG_BIN, host/port/user/password)"
fi

SERVER_VERSION="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c 'SELECT version()')"
if [ "$STORAGE" = "columnar" ] && [ "$needs_analytics" -eq 1 ]; then
    case "$SERVER_VERSION" in
        *pgrust*)
            ;;
        *)
            die "--storage columnar requires a pgrust server (connected server reports: $SERVER_VERSION). Use --storage heap for native PostgreSQL 18."
            ;;
    esac
fi

note "connected: $SERVER_VERSION"

# ---- shared helpers --------------------------------------------------------
table_exists() {
    local rel="$1"
    local value
    value="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 \
        -c "SELECT to_regclass('$SCHEMA.$rel') IS NOT NULL")"
    [ "$value" = "t" ]
}

init_schema() {
    # DESTRUCTIVE: only ever called for the validated explicit test schema.
    note "recreating schema '$SCHEMA' in test database '$DATABASE' (--init)"
    if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -v ON_ERROR_STOP=1 \
        -c "DROP SCHEMA IF EXISTS \"$SCHEMA\" CASCADE; CREATE SCHEMA \"$SCHEMA\";" \
        >"$OUTPUT_DIR/raw/init_schema.out" 2>"$OUTPUT_DIR/raw/init_schema.err"; then
        cat "$OUTPUT_DIR/raw/init_schema.err" >&2
        die "failed to drop/create test schema '$SCHEMA' in database '$DATABASE'"
    fi
}

ensure_columnar_am() {
    if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -v ON_ERROR_STOP=1 \
        -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_am WHERE amname = 'pgrcolumnar') THEN CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler; END IF; END \$\$;" \
        >"$OUTPUT_DIR/raw/init_columnar_am.out" 2>"$OUTPUT_DIR/raw/init_columnar_am.err"; then
        cat "$OUTPUT_DIR/raw/init_columnar_am.err" >&2
        die "failed to register pgrcolumnar access method (needs a pgrust server and superuser privileges)"
    fi
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    else
        die "no sha256 tool found (need sha256sum, shasum or openssl)"
    fi
}

sha256_stream() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 | awk '{print $NF}'
    else
        die "no sha256 tool found (need sha256sum, shasum or openssl)"
    fi
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    printf '%s' "$s"
}

json_num_array() {
    # Read numeric values (one per line) from a file and print a JSON array.
    awk '
        BEGIN { printf "["; first = 1 }
        {
            gsub(/^[ \t]+|[ \t]+$/, "", $0)
            if ($0 != "") {
                if (!first) printf ","
                printf "%s", $0
                first = 0
            }
        }
        END { printf "]" }
    ' "$1"
}

lines_to_json_array() {
    local data="$1"
    local line esc first=1
    printf '['
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        esc="$(json_escape "$line")"
        if [ "$first" -eq 0 ]; then
            printf ','
        fi
        printf '"%s"' "$esc"
        first=0
    done <<EOF
$data
EOF
    printf ']'
}

stats_of_sorted() {
    # Print: min mean p50 p95 p99 max stdev (nearest-rank percentiles).
    awk '
        {
            v = $1 + 0
            a[NR] = v
            sum += v
            if (NR == 1 || v < min) min = v
            if (NR == 1 || v > max) max = v
        }
        END {
            n = NR
            if (n < 1) exit 1
            mean = sum / n
            ss = 0
            for (i = 1; i <= n; i++) {
                d = a[i] - mean
                ss += d * d
            }
            sd = (n > 1) ? sqrt(ss / (n - 1)) : 0
            p50i = int((50 * n + 99) / 100)
            if (p50i < 1) p50i = 1
            if (p50i > n) p50i = n
            p95i = int((95 * n + 99) / 100)
            if (p95i < 1) p95i = 1
            if (p95i > n) p95i = n
            p99i = int((99 * n + 99) / 100)
            if (p99i < 1) p99i = 1
            if (p99i > n) p99i = n
            printf "%.6f %.6f %.6f %.6f %.6f %.6f %.6f\n", min, mean, a[p50i], a[p95i], a[p99i], max, sd
        }
    ' "$1"
}

stats_json_from_file() {
    # Print {"samples":[...],"stats":{"min":..,"mean":..,"p50":..,"p95":..,"p99":..,"max":..,"stdev":..}}
    local file="$1"
    local sorted stats samples
    sorted="${file}.sorted"
    sort -n "$file" > "$sorted"
    stats="$(stats_of_sorted "$sorted")"
    samples="$(json_num_array "$file")"
    # shellcheck disable=SC2086
    set -- $stats
    printf '{"samples":%s,"stats":{"min":%s,"mean":%s,"p50":%s,"p95":%s,"p99":%s,"max":%s,"stdev":%s}}' \
        "$samples" "$1" "$2" "$3" "$4" "$5" "$6" "$7"
}

csv_add() {
    # suite,workload,rep,metric,value,unit,result_sha256
    printf '%s,%s,%s,%s,%s,%s,%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" >> "$OUTPUT_DIR/results.csv"
}

JSON_ITEMS=""
JSON_COUNT=0
json_item_add() {
    if [ "$JSON_COUNT" -gt 0 ]; then
        JSON_ITEMS="$JSON_ITEMS,
"
    fi
    JSON_ITEMS="$JSON_ITEMS    $1"
    JSON_COUNT=$((JSON_COUNT + 1))
}

# ---- metadata --------------------------------------------------------------
CPU_MODEL=""
if [ -r /proc/cpuinfo ]; then
    CPU_MODEL="$(awk -F: '/^model name/ { sub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo)"
fi
if [ -z "$CPU_MODEL" ] && command -v sysctl >/dev/null 2>&1; then
    CPU_MODEL="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
fi
if [ -z "$CPU_MODEL" ]; then
    CPU_MODEL="$(uname -p 2>/dev/null || echo unknown)"
fi

CPU_LOGICAL="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
if [ -z "$CPU_LOGICAL" ] && command -v sysctl >/dev/null 2>&1; then
    CPU_LOGICAL="$(sysctl -n hw.ncpu 2>/dev/null || true)"
fi
if [ -z "$CPU_LOGICAL" ]; then
    CPU_LOGICAL="unknown"
fi

MEMORY_TOTAL="unknown"
if [ -r /proc/meminfo ]; then
    MEMORY_TOTAL="$(awk '/^MemTotal:/ { printf "%s kB", $2; exit }' /proc/meminfo)"
elif command -v sysctl >/dev/null 2>&1; then
    mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || true)"
    if [ -n "$mem_bytes" ]; then
        MEMORY_TOTAL="$mem_bytes bytes"
    fi
fi

OS_PRETTY="$(uname -sr 2>/dev/null || echo unknown)"
if [ -r /etc/os-release ]; then
    os_line="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release | head -n 1)"
    if [ -n "$os_line" ]; then
        OS_PRETTY="$os_line"
    fi
elif command -v sw_vers >/dev/null 2>&1; then
    OS_PRETTY="$(sw_vers -productName 2>/dev/null || true) $(sw_vers -productVersion 2>/dev/null || true)"
fi

DISK_DF="$(df -Pk "$OUTPUT_DIR" 2>/dev/null | awk 'NR == 2 { print $0 }' || true)"
[ -n "$DISK_DF" ] || DISK_DF="unknown"

GIT_COMMIT="unknown"
GIT_BRANCH="unknown"
GIT_DIRTY="false"
if command -v git >/dev/null 2>&1 && git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    GIT_COMMIT="$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
    GIT_BRANCH="$(git -C "$PROJECT_ROOT" symbolic-ref --short -q HEAD 2>/dev/null || echo detached)"
    dirty_files="$(git -C "$PROJECT_ROOT" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${dirty_files:-0}" -gt 0 ]; then
        GIT_DIRTY="true"
    fi
fi

PSQL_VERSION="$("$PSQL" --version 2>/dev/null | head -n 1 || true)"
PGBENCH_VERSION=""
if [ -n "$PGBENCH" ] && [ -x "$PGBENCH" ]; then
    PGBENCH_VERSION="$("$PGBENCH" --version 2>/dev/null | head -n 1 || true)"
fi

SERVER_VERSION_NUM="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c 'SHOW server_version_num' 2>/dev/null || true)"
CURRENT_USER_NAME="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c 'SELECT current_user' 2>/dev/null || true)"
SERVER_ENCODING="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c 'SHOW server_encoding' 2>/dev/null || true)"

GUC_SELECTED_LINES="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c "
    SELECT name || '=' || setting || coalesce(' ' || unit, '')
    FROM pg_settings
    WHERE name IN (
        'shared_buffers', 'work_mem', 'maintenance_work_mem', 'effective_cache_size',
        'max_parallel_workers', 'max_parallel_workers_per_gather', 'max_worker_processes',
        'max_connections', 'random_page_cost', 'seq_page_cost', 'jit',
        'synchronous_commit', 'io_method', 'max_stack_depth',
        'pgrust.condition_cache', 'pgrust.dict_filter_cache', 'pgrust.zone_store'
    )
    ORDER BY name" 2>/dev/null || true)"

GUC_NONDEFAULT_LINES="$("$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -c "
    SELECT name || '=' || setting || coalesce(' ' || unit, '')
    FROM pg_settings
    WHERE setting IS DISTINCT FROM reset_val
    ORDER BY name" 2>/dev/null || true)"

QUERY_FILES_SHA="$({
    cat "$QUERIES_DIR/fixture.sql"
    if [ -d "$QUERIES_DIR/queries" ]; then
        find "$QUERIES_DIR/queries" -maxdepth 1 -type f -name '*.sql' | LC_ALL=C sort | while IFS= read -r qfile; do
            cat "$qfile"
        done
    fi
} | sha256_stream)"

GEN_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
J_GEN="$(json_escape "$GEN_AT")"
J_GIT_COMMIT="$(json_escape "$GIT_COMMIT")"
J_GIT_BRANCH="$(json_escape "$GIT_BRANCH")"
J_SYSNAME="$(json_escape "$(uname -s)")"
J_RELEASE="$(json_escape "$(uname -r)")"
J_MACHINE="$(json_escape "$(uname -m)")"
J_HOSTNAME="$(json_escape "$(uname -n)")"
J_OS="$(json_escape "$OS_PRETTY")"
J_CPU_MODEL="$(json_escape "$CPU_MODEL")"
J_CPU_COUNT="$(json_escape "$CPU_LOGICAL")"
J_MEMORY="$(json_escape "$MEMORY_TOTAL")"
J_DISK="$(json_escape "$DISK_DF")"
J_PSQL="$(json_escape "$PSQL")"
J_PGBENCH="$(json_escape "${PGBENCH:-}")"
J_PSQL_VERSION="$(json_escape "$PSQL_VERSION")"
J_PGBENCH_VERSION="$(json_escape "$PGBENCH_VERSION")"
J_SERVER_VERSION="$(json_escape "$SERVER_VERSION")"
J_SERVER_VERSION_NUM="$(json_escape "$SERVER_VERSION_NUM")"
J_CURRENT_USER="$(json_escape "$CURRENT_USER_NAME")"
J_SERVER_ENCODING="$(json_escape "$SERVER_ENCODING")"
J_HOST="$(json_escape "$HOST")"
J_PORT="$(json_escape "$PORT")"
J_USER="$(json_escape "$USER_NAME")"
J_DATABASE="$(json_escape "$DATABASE")"
J_SCHEMA="$(json_escape "$SCHEMA")"
J_PGOPTIONS="$(json_escape "$PGOPTIONS")"
J_SEED="$(json_escape "$SEED")"
J_QUERY_SHA="$(json_escape "$QUERY_FILES_SHA")"
J_GUCS_SELECTED="$(lines_to_json_array "$GUC_SELECTED_LINES")"
J_GUCS_NONDEFAULT="$(lines_to_json_array "$GUC_NONDEFAULT_LINES")"

cat > "$OUTPUT_DIR/metadata.json" <<EOF
{
  "schema_version": 1,
  "driver": {
    "name": "reproducible_bench.sh",
    "version": "$DRIVER_VERSION"
  },
  "generated_at_utc": "$J_GEN",
  "repo": {
    "commit": "$J_GIT_COMMIT",
    "branch": "$J_GIT_BRANCH",
    "dirty_tracked_files": $GIT_DIRTY
  },
  "host": {
    "sysname": "$J_SYSNAME",
    "release": "$J_RELEASE",
    "machine": "$J_MACHINE",
    "hostname": "$J_HOSTNAME",
    "os": "$J_OS"
  },
  "cpu": {
    "model": "$J_CPU_MODEL",
    "logical_count": "$J_CPU_COUNT"
  },
  "memory": {
    "total": "$J_MEMORY"
  },
  "disk": {
    "df_Pk": "$J_DISK"
  },
  "tools": {
    "psql_path": "$J_PSQL",
    "psql_version": "$J_PSQL_VERSION",
    "pgbench_path": "$J_PGBENCH",
    "pgbench_version": "$J_PGBENCH_VERSION",
    "server_version": "$J_SERVER_VERSION",
    "server_version_num": "$J_SERVER_VERSION_NUM",
    "server_encoding": "$J_SERVER_ENCODING"
  },
  "connection": {
    "host": "$J_HOST",
    "port": "$J_PORT",
    "user": "$J_USER",
    "current_user": "$J_CURRENT_USER",
    "database": "$J_DATABASE",
    "schema": "$J_SCHEMA",
    "pgoptions": "$J_PGOPTIONS"
  },
  "workload": {
    "suite": "$SUITE",
    "storage": "$STORAGE",
    "analytics_storage": "$STORAGE",
    "oltp_storage": "heap",
    "scale": $SCALE,
    "seed": "$J_SEED",
    "warmups": $WARMUPS,
    "reps": $REPS,
    "clients": $CLIENTS,
    "threads": $THREADS,
    "transactions_per_client": $TRANSACTIONS,
    "pgbench_protocol": "$PROTOCOL",
    "oltp_workload": "$OLTP_WORKLOAD",
    "pgbench_random_seed": $RANDOM_SEED,
    "queries_sha256": "$J_QUERY_SHA"
  },
  "gucs_selected": $J_GUCS_SELECTED,
  "gucs_non_default": $J_GUCS_NONDEFAULT
}
EOF

printf 'suite,workload,rep,metric,value,unit,result_sha256\n' > "$OUTPUT_DIR/results.csv"

# ---- initialization --------------------------------------------------------
if [ "$INIT" -eq 1 ]; then
    init_schema
fi

# ---- analytics suite -------------------------------------------------------
run_analytics() {
    note "analytics suite: storage=$STORAGE scale=$SCALE seed=$SEED warmups=$WARMUPS reps=$REPS"
    if [ "$INIT" -eq 1 ]; then
        if [ "$STORAGE" = "columnar" ]; then
            ensure_columnar_am
        fi
        if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -v ON_ERROR_STOP=1 \
            -v table_am="$TABLE_AM" -v scale="$SCALE" -v seed="$SEED" \
            -f "$QUERIES_DIR/fixture.sql" \
            >"$OUTPUT_DIR/raw/fixture.out" 2>"$OUTPUT_DIR/raw/fixture.err"; then
            cat "$OUTPUT_DIR/raw/fixture.err" >&2
            die "analytics fixture load failed (see $OUTPUT_DIR/raw/fixture.err)"
        fi
        note "fixture loaded (output: $OUTPUT_DIR/raw/fixture.out)"
    else
        if ! table_exists events || ! table_exists tenants; then
            die "analytics fixture tables 'events'/'tenants' not found in schema '$SCHEMA' of database '$DATABASE'; load benchmarks/queries/fixture.sql manually or pass --init (recreates only schema '$SCHEMA')"
        fi
        note "using existing fixture tables in schema '$SCHEMA' (--init not set)"
    fi

    expected=$((WARMUPS + REPS))
    for qf in "$QUERIES_DIR/queries"/*.sql; do
        [ -f "$qf" ] || continue
        qname="$(basename "$qf" .sql)"
        note "analytics $qname"

        if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -f "$qf" \
            >"$OUTPUT_DIR/raw/$qname.result" 2>"$OUTPUT_DIR/raw/$qname.result.err"; then
            cat "$OUTPUT_DIR/raw/$qname.result.err" >&2
            die "analytics query $qname failed"
        fi
        result_sha="$(sha256_file "$OUTPUT_DIR/raw/$qname.result")"
        result_rows="$(wc -l < "$OUTPUT_DIR/raw/$qname.result" | tr -d ' ')"

        timed_sql="$OUTPUT_DIR/raw/$qname.timed.sql"
        {
            printf '%s\n' '\timing on'
            run_idx=0
            while [ "$run_idx" -lt "$expected" ]; do
                cat "$qf"
                run_idx=$((run_idx + 1))
            done
        } > "$timed_sql"

        if ! "$PSQL" "${PSQL_ARGS[@]}" -X -q -At -v ON_ERROR_STOP=1 -f "$timed_sql" \
            >"$OUTPUT_DIR/raw/$qname.timed.out" 2>"$OUTPUT_DIR/raw/$qname.timed.err"; then
            cat "$OUTPUT_DIR/raw/$qname.timed.err" >&2
            die "timed analytics query $qname failed"
        fi

        awk '
            /^Time: / {
                val = $2
                unit = $3
                if (unit == "ms") print val
                else if (unit == "s") print val * 1000
                else if (unit == "us") print val / 1000
            }
        ' "$OUTPUT_DIR/raw/$qname.timed.out" > "$OUTPUT_DIR/raw/$qname.times.all"

        got_lines="$(wc -l < "$OUTPUT_DIR/raw/$qname.times.all" | tr -d ' ')"
        if [ "$got_lines" -ne "$expected" ]; then
            die "query $qname produced $got_lines timing lines, expected $expected (is the query file exactly one statement?)"
        fi

        # Every timed execution must return the same result as the reference
        # run; stripping psql's "Time: ..." lines must leave the reference
        # result repeated $expected times. This rejects fast-but-wrong answers.
        expected_timed_sha="$(
            idx=0
            while [ "$idx" -lt "$expected" ]; do
                cat "$OUTPUT_DIR/raw/$qname.result"
                idx=$((idx + 1))
            done | sha256_stream
        )"
        actual_timed_sha="$(awk '!/^Time: /' "$OUTPUT_DIR/raw/$qname.timed.out" | sha256_stream)"
        if [ "$expected_timed_sha" != "$actual_timed_sha" ]; then
            die "query $qname timed output differs from reference result (expected $expected copies of result sha256 $result_sha); refusing to report timings"
        fi

        tail -n "$REPS" "$OUTPUT_DIR/raw/$qname.times.all" > "$OUTPUT_DIR/raw/$qname.times"
        sort -n "$OUTPUT_DIR/raw/$qname.times" > "$OUTPUT_DIR/raw/$qname.times.sorted"

        stats="$(stats_of_sorted "$OUTPUT_DIR/raw/$qname.times.sorted")"
        # shellcheck disable=SC2086
        set -- $stats
        stat_min="$1"; stat_mean="$2"; stat_p50="$3"; stat_p95="$4"; stat_p99="$5"; stat_max="$6"; stat_sd="$7"

        rep=1
        while IFS= read -r sample; do
            [ -n "$sample" ] || continue
            csv_add "analytics" "$qname" "$rep" "elapsed_ms" "$sample" "ms" "$result_sha"
            rep=$((rep + 1))
        done < "$OUTPUT_DIR/raw/$qname.times"

        metrics_json="{\"elapsed_ms\":$(stats_json_from_file "$OUTPUT_DIR/raw/$qname.times")}"
        json_item_add "$(printf '{"suite":"analytics","workload":"%s","status":"ok","unit":"ms","storage":"%s","scale":%s,"seed":"%s","warmups":%s,"reps":%s,"result_sha256":"%s","rows":%s,"metrics":%s}' \
            "$qname" "$STORAGE" "$SCALE" "$J_SEED" "$WARMUPS" "$REPS" "$result_sha" "$result_rows" "$metrics_json")"

        note "analytics $qname: p50=${stat_p50} ms p95=${stat_p95} ms p99=${stat_p99} ms min=${stat_min} ms mean=${stat_mean} ms max=${stat_max} ms stdev=${stat_sd} ms"
    done
}

# ---- oltp suite (official pgbench) -----------------------------------------
run_oltp() {
    note "oltp suite: workload=$OLTP_WORKLOAD protocol=$PROTOCOL clients=$CLIENTS threads=$THREADS transactions=$TRANSACTIONS scale=$SCALE"
    if [ "$INIT" -eq 1 ]; then
        if ! "$PGBENCH" "${PGBENCH_ARGS[@]}" -i -s "$SCALE" -n \
            >"$OUTPUT_DIR/raw/pgbench_init.out" 2>"$OUTPUT_DIR/raw/pgbench_init.err"; then
            cat "$OUTPUT_DIR/raw/pgbench_init.err" >&2
            die "pgbench initialization failed in schema '$SCHEMA'"
        fi
        note "pgbench tables initialized in schema '$SCHEMA'"
    else
        if ! table_exists pgbench_accounts || ! table_exists pgbench_branches || ! table_exists pgbench_tellers; then
            die "pgbench tables not found in schema '$SCHEMA' of database '$DATABASE'; pass --init (initializes only inside schema '$SCHEMA') or initialize manually"
        fi
        note "using existing pgbench tables in schema '$SCHEMA' (--init not set)"
    fi

    raw="$OUTPUT_DIR/raw"
    mkdir -p "$raw/pgbench_logs"
    tps_file="$raw/oltp_tps_samples.txt"
    lat_file="$raw/oltp_latency_avg_samples.txt"
    p50_file="$raw/oltp_latency_p50_samples.txt"
    p95_file="$raw/oltp_latency_p95_samples.txt"
    p99_file="$raw/oltp_latency_p99_samples.txt"
    : > "$tps_file"
    : > "$lat_file"
    : > "$p50_file"
    : > "$p95_file"
    : > "$p99_file"

    total=$((WARMUPS + REPS))
    idx=1
    while [ "$idx" -le "$total" ]; do
        is_timed=0
        if [ "$idx" -gt "$WARMUPS" ]; then
            is_timed=1
        fi
        pgbench_out="$raw/pgbench_run_${idx}.out"
        pgbench_err="$raw/pgbench_run_${idx}.err"
        pgbench_cmd=("$PGBENCH" "${PGBENCH_ARGS[@]}" -n -M "$PROTOCOL" \
            --random-seed="$RANDOM_SEED" -c "$CLIENTS" -j "$THREADS" \
            -t "$TRANSACTIONS" -b "$OLTP_WORKLOAD")
        if [ "$is_timed" -eq 1 ]; then
            pgbench_cmd+=(-l --log-prefix="$raw/pgbench_logs/rep_${idx}_")
        fi
        if ! "${pgbench_cmd[@]}" >"$pgbench_out" 2>"$pgbench_err"; then
            cat "$pgbench_err" >&2
            die "pgbench run $idx failed"
        fi

        failed_tx="$(awk '/^number of failed transactions:/ { print $5; exit }' "$pgbench_out")"
        if [ -n "$failed_tx" ] && [ "$failed_tx" != "0" ]; then
            cat "$pgbench_out" >&2
            die "pgbench run $idx reported $failed_tx failed transactions"
        fi
        tps="$(awk '/^tps = / { print $3; exit }' "$pgbench_out")"
        lat="$(awk '/^latency average = / { print $4; exit }' "$pgbench_out")"
        if [ -z "$tps" ] || [ -z "$lat" ]; then
            cat "$pgbench_out" >&2
            die "could not parse tps/latency from pgbench run $idx output"
        fi

        if [ "$is_timed" -eq 1 ]; then
            rep=$((idx - WARMUPS))
            printf '%s\n' "$tps" >> "$tps_file"
            printf '%s\n' "$lat" >> "$lat_file"

            log_times="$raw/oltp_log_${idx}.times"
            : > "$log_times"
            found_log=0
            for logf in "$raw/pgbench_logs/rep_${idx}_"*; do
                if [ -f "$logf" ]; then
                    found_log=1
                    awk '{ if ($3 ~ /^[0-9]+$/) printf "%.3f\n", $3 / 1000.0 }' "$logf" >> "$log_times"
                fi
            done
            if [ "$found_log" -ne 1 ] || [ ! -s "$log_times" ]; then
                die "pgbench did not produce a transaction latency log for timed run $idx"
            fi
            sort -n "$log_times" > "$raw/oltp_log_${idx}.sorted"
            log_stats="$(stats_of_sorted "$raw/oltp_log_${idx}.sorted")"
            # shellcheck disable=SC2086
            set -- $log_stats
            log_p50="$3"
            log_p95="$4"
            log_p99="$5"
            printf '%s\n' "$log_p50" >> "$p50_file"
            printf '%s\n' "$log_p95" >> "$p95_file"
            printf '%s\n' "$log_p99" >> "$p99_file"

            csv_add "oltp" "pgbench:$OLTP_WORKLOAD" "$rep" "tps" "$tps" "transactions/s" ""
            csv_add "oltp" "pgbench:$OLTP_WORKLOAD" "$rep" "latency_avg_ms" "$lat" "ms" ""
            csv_add "oltp" "pgbench:$OLTP_WORKLOAD" "$rep" "latency_p50_ms" "$log_p50" "ms" ""
            csv_add "oltp" "pgbench:$OLTP_WORKLOAD" "$rep" "latency_p95_ms" "$log_p95" "ms" ""
            csv_add "oltp" "pgbench:$OLTP_WORKLOAD" "$rep" "latency_p99_ms" "$log_p99" "ms" ""
            note "oltp rep $rep: tps=$tps latency_avg=${lat} ms p50=${log_p50} ms p95=${log_p95} ms p99=${log_p99} ms"
        fi
        idx=$((idx + 1))
    done

    tps_metrics="$(stats_json_from_file "$tps_file")"
    lat_metrics="$(stats_json_from_file "$lat_file")"
    p50_metrics="$(stats_json_from_file "$p50_file")"
    p95_metrics="$(stats_json_from_file "$p95_file")"
    p99_metrics="$(stats_json_from_file "$p99_file")"
    json_item_add "$(printf '{"suite":"oltp","workload":"pgbench:%s","status":"ok","unit":"mixed","storage":"heap","config":{"scale":%s,"clients":%s,"threads":%s,"transactions_per_client":%s,"protocol":"%s","random_seed":%s,"warmups":%s,"reps":%s},"metrics":{"tps":%s,"latency_avg_ms":%s,"latency_p50_ms":%s,"latency_p95_ms":%s,"latency_p99_ms":%s}}' \
        "$OLTP_WORKLOAD" "$SCALE" "$CLIENTS" "$THREADS" "$TRANSACTIONS" "$PROTOCOL" "$RANDOM_SEED" "$WARMUPS" "$REPS" \
        "$tps_metrics" "$lat_metrics" "$p50_metrics" "$p95_metrics" "$p99_metrics")"
}

# ---- run selected suites ---------------------------------------------------
if [ "$needs_analytics" -eq 1 ]; then
    run_analytics
fi
if [ "$needs_oltp" -eq 1 ]; then
    run_oltp
fi

cat > "$OUTPUT_DIR/results.json" <<EOF
{
  "schema_version": 1,
  "metadata": "metadata.json",
  "results": [
$JSON_ITEMS
  ]
}
EOF

note "wrote $OUTPUT_DIR/metadata.json, results.json, results.csv"
note "done"
