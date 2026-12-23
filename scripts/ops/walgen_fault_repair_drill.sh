#!/usr/bin/env bash
# shellcheck disable=SC2329
# walgen_fault_repair_drill.sh — disposable pgrust WALGEN publish fault
# injection and offline WALGEN repair validation drill.
#
# What it exercises (all disposable, private temp dirs, trust auth on local
# unix sockets, non-default port; no existing cluster is touched):
#   1. Publish fault injection through scripts/ops/walgen_fault_shim.c
#      (LD_PRELOAD, one-shot deterministic error on a target table directory):
#        - fsync(WALGEN.tmp) EIO
#        - fsync(WALGEN.tmp) ENOSPC
#        - rename(WALGEN.tmp -> WALGEN) EIO
#        - fsync(table directory) EIO
#        - open(WALGEN.tmp) EACCES
#      For each case the SQL publish must fail (the shim log proves the
#      injection fired), the failed row must stay absent, the previous
#      WALGEN/CURRENT generation must remain valid (no partial/stale stamp
#      accepted), the auto-recovered server must answer, and a subsequent
#      publish + clean restart must succeed with checksums/WALGEN aligned.
#      Final offline `pg_checksums --check --wal-dir` validates the cluster.
#   2. Offline WALGEN repair via `pg_checksums --repair-walgen --wal-dir ...`
#      on a clean multi-generation cluster:
#        - missing/corrupt/stale/tampered WALGEN refused by the loader before
#          repair, repaired only when CURRENT/manifests + WAL TABLE_DIR_GEN
#          prove the generation chain, then accepted by `--check` and reload;
#        - ambiguous/missing generation cases (WAL ahead, WAL behind, missing
#          base-manifest proof with no WAL record, broken manifest) refuse
#          with exit 1 and change no files;
#        - repair write faults under the same one-shot shim (open tmp EACCES,
#          partial write tmp EIO, fsync tmp ENOSPC, rename EIO, table-dir
#          fsync EIO) preserve the old stamp until rename, clean tmp, fail
#          loud, and rerun idempotently; a pre-existing stale WALGEN.tmp
#          leftover is refused before any write.
#
# This is experimental small-scale error-return fault injection, not a
# power-loss / filesystem-corruption lab: the shim does not simulate lost
# page cache, torn writes, reordered writes, ENOSPC space exhaustion, or a
# hardware/VM power cut. Native PostgreSQL 18 remains the supported PITR path.
#
# Options:
#   --artifact-dir DIR       pgrust artifact dir (postgres, initdb, psql, share/)
#                            (or ARTIFACT_DIR/ART; default /art).
#   --pg-checksums PATH      pgrust pg_checksums binary with --repair-walgen
#                            (or PG_CHECKSUMS; default ARTIFACT_DIR/pg_checksums
#                            if present).
#   --shim PATH              prebuilt Linux walgen_fault_shim.so for this image
#                            (or WALGEN_FAULT_SHIM; default
#                            ARTIFACT_DIR/walgen_fault_shim.so).
#   --work-dir DIR           Existing writable parent dir for the disposable run
#                            directory (or WALGEN_FAULT_WORK_DIR; default TMPDIR
#                            or /tmp).
#   --evidence-dir DIR       Keep logs/WALGEN snapshots/summaries here (created
#                            at runtime; not created by --check).
#   --json-report PATH       Write a PASS JSON summary (drill/status/flags/
#                            stages/case lists) here for experimental_report.py
#                            validation (not created by --check).
#   --port PORT              Disposable port (default 55831; 5432 refused).
#   --timeout SEC            Server readiness/query timeout (default 90).
#   --keep                   Keep the disposable run directory on exit.
#   --check, --dry-run       Validate options/tools/versions/ports/work dir and
#                            print the plan; start no server and write nothing.
#   -h, --help               Show this help.
#
# Exit codes: 0 PASS (or --check), 1 runtime/validation failure, 2 usage error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

ARTIFACT_DIR=${ARTIFACT_DIR:-${ART:-/art}}
PG_CHECKSUMS=${PG_CHECKSUMS:-}
SHIM=${WALGEN_FAULT_SHIM:-}
WORK_DIR=${WALGEN_FAULT_WORK_DIR:-${TMPDIR:-/tmp}}
EVIDENCE_DIR=${WALGEN_FAULT_EVIDENCE_DIR:-}
JSON_REPORT=${WALGEN_FAULT_JSON_REPORT:-}
PORT=${WALGEN_FAULT_PORT:-55831}
TIMEOUT=${WALGEN_FAULT_TIMEOUT:-90}
KEEP=0
CHECK_ONLY=0

PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_PSQL=""
PGRUST_VERSION=""
PG_CHECKSUMS_VERSION=""

RUN_DIR=""
EVID=""
SRV_PID=""
SRV_SOCK=""
SRV_PORT=""
ACTIVE_ARCHIVE=""
FAULT_DATA=""
FAULT_SOCK=""
FAULT_ARCHIVE=""
FAULT_DIR=""
REPAIR_DATA=""
REPAIR_ARCHIVE=""
TRIGGER=""
FAULT_FAULT_LOG=""
EXPECTED_COUNT=""
EXPECTED_SUM=""
PASS_STAGES=0

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
}

log() {
    printf 'WALGEN_FAULT_DRILL: %s\n' "$*"
}

pass_step() {
    local name=$1 detail=$2 line
    PASS_STAGES=$((PASS_STAGES + 1))
    line="PASS $name: $detail"
    printf 'WALGEN_FAULT_DRILL: %s\n' "$line"
    printf '%s\n' "$line" >> "$EVID/summary.txt"
}

usage() {
    cat <<'EOF'
Usage: walgen_fault_repair_drill.sh [options]

Disposable pgrust WALGEN publish fault-injection + offline WALGEN repair drill.

Scenarios:
  fault-injection    one-shot LD_PRELOAD errors on WALGEN publish fsync/rename/
                     open/table-dir-fsync (EIO/ENOSPC/EACCES): failed publish,
                     no row, previous WALGEN/CURRENT valid, auto-recovery,
                     retry publish, clean restart, offline pg_checksums check
  repair-positives   missing/corrupt/stale/tampered WALGEN refused by loader
                     then repaired via pg_checksums --repair-walgen and
                     accepted by --check + server reload
  repair-negatives   WAL ahead/behind, corrupt CURRENT, broken manifest:
                     repair refuses with exit 1 and changes no files
  repair-faults      one-shot LD_PRELOAD repair write faults (open_tmp EACCES,
                     write_tmp EIO, fsync_tmp ENOSPC, rename EIO, fsync_dir
                     EIO) + stale WALGEN.tmp refusal: old stamp preserved
                     pre-rename, tmp cleaned, loud failure, idempotent rerun

Options:
  --artifact-dir DIR       pgrust artifact dir (postgres, initdb, psql, share/)
                           (or ARTIFACT_DIR/ART; default /art).
  --pg-checksums PATH      pgrust pg_checksums binary (or PG_CHECKSUMS).
  --shim PATH              prebuilt Linux walgen_fault_shim.so (or
                           WALGEN_FAULT_SHIM).
  --work-dir DIR           Existing writable parent dir (or WALGEN_FAULT_WORK_DIR).
  --evidence-dir DIR       Keep logs/WALGEN snapshots/summary here (created at
                           runtime; not created by --check).
  --json-report PATH       Write PASS JSON summary here for
                           experimental_report.py (not created by --check).
  --port PORT              Disposable port (default 55831; 5432 refused).
  --timeout SEC            Server readiness timeout (default 90).
  --keep                   Keep the disposable run directory on exit.
  --check, --dry-run       Validate options/tools/ports/work dir and print the
                           plan; start no server and write nothing.
  -h, --help               Show this help.

Exit codes: 0 PASS (or --check), 1 runtime/validation failure, 2 usage error.
EOF
}

check_executable() {
    local label=$1 path=$2
    if [ -z "$path" ] || [ ! -x "$path" ]; then
        die "missing or non-executable $label: $path"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --artifact-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            ARTIFACT_DIR=$2
            shift 2
            ;;
        --artifact-dir=*)
            ARTIFACT_DIR=${1#*=}
            shift
            ;;
        --pg-checksums)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            PG_CHECKSUMS=$2
            shift 2
            ;;
        --pg-checksums=*)
            PG_CHECKSUMS=${1#*=}
            shift
            ;;
        --shim)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            SHIM=$2
            shift 2
            ;;
        --shim=*)
            SHIM=${1#*=}
            shift
            ;;
        --work-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
            shift
            ;;
        --evidence-dir)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            EVIDENCE_DIR=$2
            shift 2
            ;;
        --evidence-dir=*)
            EVIDENCE_DIR=${1#*=}
            shift
            ;;
        --json-report)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            JSON_REPORT=$2
            shift 2
            ;;
        --json-report=*)
            JSON_REPORT=${1#*=}
            shift
            ;;
        --port)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            PORT=$2
            shift 2
            ;;
        --port=*)
            PORT=${1#*=}
            shift
            ;;
        --timeout)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --check|--dry-run)
            CHECK_ONLY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

case "$PORT" in
    ''|*[!0-9]*) usage_error "--port must be an integer in 1024..65535" ;;
esac
if [ "$PORT" -eq 5432 ]; then
    usage_error "port 5432 is reserved/refused; use a non-default port"
fi
if [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then
    usage_error "--port must be in 1024..65535 (got $PORT)"
fi
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 3600 ]; then
    usage_error "--timeout must be between 1 and 3600 (got $TIMEOUT)"
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    die "work directory is missing or not writable: $WORK_DIR"
fi
if [ -n "$EVIDENCE_DIR" ]; then
    if [ -e "$EVIDENCE_DIR" ] && [ ! -d "$EVIDENCE_DIR" ]; then
        usage_error "--evidence-dir exists and is not a directory: $EVIDENCE_DIR"
    fi
    ev_parent=$(dirname "$EVIDENCE_DIR")
    if [ ! -d "$ev_parent" ] || [ ! -w "$ev_parent" ]; then
        die "evidence-dir parent is missing or not writable: $ev_parent"
    fi
fi
if [ -n "$JSON_REPORT" ]; then
    if [ -d "$JSON_REPORT" ]; then
        usage_error "--json-report is a directory: $JSON_REPORT"
    fi
    json_parent=$(dirname "$JSON_REPORT")
    if [ ! -d "$json_parent" ] || [ ! -w "$json_parent" ]; then
        die "json-report parent is missing or not writable: $json_parent"
    fi
fi

PGRUST_POSTGRES="$ARTIFACT_DIR/postgres"
PGRUST_INITDB="$ARTIFACT_DIR/initdb"
PGRUST_PSQL="$ARTIFACT_DIR/psql"
check_executable "pgrust postgres" "$PGRUST_POSTGRES"
check_executable "pgrust initdb" "$PGRUST_INITDB"
check_executable "pgrust psql" "$PGRUST_PSQL"
if [ ! -f "$ARTIFACT_DIR/share/postgres.bki" ]; then
    die "pgrust share/postgres.bki missing under $ARTIFACT_DIR/share"
fi
if ! PGRUST_VERSION=$("$PGRUST_POSTGRES" --version 2>/dev/null); then
    die "cannot run '$PGRUST_POSTGRES --version'"
fi
case "$PGRUST_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "artifact postgres does not report pgrust: $PGRUST_VERSION" ;;
esac
PGRUST_MAJOR=$(printf '%s\n' "$PGRUST_VERSION" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
if [ "$PGRUST_MAJOR" != "$REQUIRED_PG_MAJOR" ]; then
    die "artifact postgres must report PostgreSQL $REQUIRED_PG_MAJOR compatibility (found: $PGRUST_VERSION)"
fi
if [ -z "$PG_CHECKSUMS" ] && [ -x "$ARTIFACT_DIR/pg_checksums" ]; then
    PG_CHECKSUMS="$ARTIFACT_DIR/pg_checksums"
fi
check_executable "pg_checksums" "$PG_CHECKSUMS"
if ! PG_CHECKSUMS_VERSION=$("$PG_CHECKSUMS" --version 2>/dev/null); then
    die "cannot run '$PG_CHECKSUMS --version'"
fi
case "$PG_CHECKSUMS_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "pg_checksums does not report pgrust: $PG_CHECKSUMS_VERSION" ;;
esac
PG_CHECKSUMS_HELP=$("$PG_CHECKSUMS" --help 2>/dev/null || true)
case "$PG_CHECKSUMS_HELP" in
    *--repair-walgen*) ;;
    *) die "pg_checksums lacks --repair-walgen: $PG_CHECKSUMS" ;;
esac
if [ -z "$SHIM" ] && [ -f "$ARTIFACT_DIR/walgen_fault_shim.so" ]; then
    SHIM="$ARTIFACT_DIR/walgen_fault_shim.so"
fi
if [ -z "$SHIM" ] || [ ! -f "$SHIM" ] || [ ! -r "$SHIM" ]; then
    die "missing or unreadable WALGEN fault shim (.so): ${SHIM:-<unset>}"
fi
if [ ! -s "$SHIM" ]; then
    die "WALGEN fault shim is empty: $SHIM"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "check OK"
    info "artifact_dir=$ARTIFACT_DIR pgrust=$PGRUST_VERSION"
    info "pg_checksums=$PG_CHECKSUMS ($PG_CHECKSUMS_VERSION)"
    info "shim=$SHIM"
    info "port=$PORT timeout=$TIMEOUT work_dir=$WORK_DIR evidence_dir=${EVIDENCE_DIR:-<none>} json_report=${JSON_REPORT:-<none>}"
    info "scenarios: fault-injection(fsync_tmp-EIO,fsync_tmp-ENOSPC,rename-EIO,fsync_dir-EIO,open_tmp-EACCES) repair-positives(missing,corrupt,stale,tampered) repair-negatives(wal-ahead,wal-behind,broken-current,broken-manifest) repair-faults(open_tmp-EACCES,write_tmp-EIO,fsync_tmp-ENOSPC,rename-EIO,fsync_dir-EIO,stale-tmp)"
    exit 0
fi

if [ ! -r /proc/self/fd ] || [ ! -L /proc/self/fd/0 ]; then
    die "/proc/self/fd is unavailable; WALGEN fault shim path matching unsupported"
fi

# --- Live helpers -----------------------------------------------------------

export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share"
if [ -d "$ARTIFACT_DIR/share/timezone" ]; then
    export PGRUST_TZDIR="$ARTIFACT_DIR/share/timezone"
fi
export PATH="$ARTIFACT_DIR:$PATH"
ulimit -s 65520 2>/dev/null || true

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-walgen-fault.XXXXXX") || die "cannot create run directory under $WORK_DIR"
if [ -n "$EVIDENCE_DIR" ]; then
    EVID="$EVIDENCE_DIR"
    mkdir -p "$EVID" || die "cannot create evidence dir $EVID"
else
    EVID="$RUN_DIR/evidence"
    mkdir -p "$EVID"
fi
: > "$EVID/summary.txt"
TRIGGER="$RUN_DIR/walgen-trigger"
FAULT_FAULT_LOG="$RUN_DIR/walgen-inject.log"

stop_server() {
    local sig=${1:-TERM} i=0
    if [ -n "${SRV_PID:-}" ]; then
        if kill -0 "$SRV_PID" 2>/dev/null; then
            kill "-$sig" "$SRV_PID" 2>/dev/null || true
            while kill -0 "$SRV_PID" 2>/dev/null && [ "$i" -lt 300 ]; do
                sleep 0.1
                i=$((i + 1))
            done
            if kill -0 "$SRV_PID" 2>/dev/null; then
                kill -KILL "$SRV_PID" 2>/dev/null || true
            fi
        fi
        wait "$SRV_PID" 2>/dev/null || true
    fi
    SRV_PID=""
    if [ -n "${SRV_SOCK:-}" ] && [ -n "${SRV_PORT:-}" ]; then
        rm -f "$SRV_SOCK/.s.PGSQL.$SRV_PORT" "$SRV_SOCK/.s.PGSQL.$SRV_PORT.lock" 2>/dev/null || true
    fi
}

cleanup() {
    local rc=$?
    set +e
    stop_server TERM
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            printf '%s: kept run directory: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

launch_server() {
    local style=$1 data=$2 sock=$3 port=$4 logfile=$5
    local log_dir
    log_dir=$(dirname "$logfile")
    mkdir -p "$log_dir" "$sock" "$ACTIVE_ARCHIVE"
    if [ "$style" = shim ]; then
        local op=${FAULT_OP:-} errno_name=${FAULT_ERRNO:-EIO} match=${FAULT_MATCH:-}
        env LD_PRELOAD="$SHIM" \
            WALGEN_FAULT_TRIGGER="$TRIGGER" \
            WALGEN_FAULT_OP="$op" \
            WALGEN_FAULT_ERRNO="$errno_name" \
            WALGEN_FAULT_PATH_MATCH="$match" \
            WALGEN_FAULT_DIR_MATCH="$match" \
            WALGEN_FAULT_LOG="$FAULT_FAULT_LOG" \
            "$PGRUST_POSTGRES" -D "$data" -k "$sock" -p "$port" \
            -c "listen_addresses=127.0.0.1" -c "io_method=sync" \
            -c "max_stack_depth=60000" -c "shared_buffers=16MB" \
            -c "archive_mode=on" -c "archive_command=cp %p '$ACTIVE_ARCHIVE/%f'" \
            >>"$logfile" 2>&1 &
    else
        env -u LD_PRELOAD -u WALGEN_FAULT_TRIGGER -u WALGEN_FAULT_OP \
            -u WALGEN_FAULT_ERRNO -u WALGEN_FAULT_PATH_MATCH \
            -u WALGEN_FAULT_DIR_MATCH -u WALGEN_FAULT_LOG \
            "$PGRUST_POSTGRES" -D "$data" -k "$sock" -p "$port" \
            -c "listen_addresses=127.0.0.1" -c "io_method=sync" \
            -c "max_stack_depth=60000" -c "shared_buffers=16MB" \
            -c "archive_mode=on" -c "archive_command=cp %p '$ACTIVE_ARCHIVE/%f'" \
            >>"$logfile" 2>&1 &
    fi
    SRV_PID=$!
    SRV_SOCK=$sock
    SRV_PORT=$port
}

wait_ready() {
    local sock=$1 port=$2 pid=$3 label=$4 deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if ! kill -0 "$pid" 2>/dev/null; then
            return 1
        fi
        if [ "$("$PGRUST_PSQL" -X -A -t -w -h "$sock" -p "$port" -U postgres -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            info "$label not ready within ${TIMEOUT}s"
            return 1
        fi
        sleep 0.1
    done
}

start_or_die() {
    local style=$1 data=$2 sock=$3 port=$4 logfile=$5 label=$6
    launch_server "$style" "$data" "$sock" "$port" "$logfile"
    if ! wait_ready "$sock" "$port" "$SRV_PID" "$label"; then
        tail -n 60 "$logfile" >&2 || true
        die "$label exited or did not become ready"
    fi
}

sql() {
    local db=$1
    shift
    "$PGRUST_PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$SRV_SOCK" -p "$SRV_PORT" -U postgres -d "$db" "$@"
}

sql_at() {
    local db=$1
    shift
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$SRV_SOCK" -p "$SRV_PORT" -U postgres -d "$db" "$@"
}

relpath_of() {
    local db=$1 table=$2
    sql_at "$db" -c "SELECT pg_relation_filepath('$table');" | tr -d '[:space:]'
}

path_for_rel() {
    local root=$1 rel=$2
    printf '%s/%s/pgrc_%s\n' "$root" "$(dirname "$rel")" "${rel##*/}"
}

current_gen() {
    local dir=$1
    if [ -f "$dir/CURRENT" ]; then
        od -An -tu8 -N8 "$dir/CURRENT" | tr -d '[:space:]'
    else
        printf '0'
    fi
}

walgen_latest_gen() {
    awk 'NR>1 && NF==2 {g=$1} END {print g+0}' "$1/WALGEN"
}

walgen_summary() {
    if [ -f "$1/WALGEN" ]; then
        tr '\n' '|' < "$1/WALGEN"
    else
        printf 'MISSING'
    fi
}

assert_walgen() {
    local dir=$1 label=$2 allow_ahead=${3:-0} f magic n latest cur base base_pub latest_pub
    f="$dir/WALGEN"
    [ -f "$f" ] || die "$label: missing WALGEN at $f"
    magic=$(sed -n '1p' "$f")
    [ "$magic" = "pgrc-walgen 1" ] || die "$label: bad WALGEN magic '$magic' in $f"
    n=$(awk 'NR>1 && NF==2 {c++} END {print c+0}' "$f")
    if [ "$n" -lt 1 ] || [ "$n" -gt 2 ]; then
        die "$label: WALGEN has $n entries in $f"
    fi
    latest=$(awk 'NR>1 && NF==2 {g=$1} END {print g+0}' "$f")
    latest_pub=$(awk 'NR>1 && NF==2 {p=$2} END {print p+0}' "$f")
    [ "$latest" -gt 0 ] && [ "$latest_pub" -gt 0 ] || die "$label: non-positive WALGEN gen/publisher in $f"
    if [ "$n" -eq 2 ]; then
        base=$(awk 'NR>1 && NF==2 {if (c==0) print $1; c++}' "$f")
        base_pub=$(awk 'NR>1 && NF==2 {if (c==0) print $2; c++}' "$f")
        [ "$base" -gt 0 ] && [ "$base_pub" -gt 0 ] && [ "$base" -lt "$latest" ] || die "$label: invalid WALGEN base entry in $f"
    fi
    cur=$(current_gen "$dir")
    if [ "$latest" = "$cur" ]; then
        [ -f "$dir/manifest-$latest.pgrcm" ] || die "$label: manifest-$latest.pgrcm missing in $dir"
        return 0
    fi
    if [ "$allow_ahead" -eq 1 ] && [ "$latest" -gt "$cur" ]; then
        # A PANIC after the WALGEN rename but before commit can leave a
        # structurally valid stamp naming the failed publisher's generation
        # above CURRENT; the loader accepts it only because that publisher is
        # not committed, and the next publish replaces it. Callers assert the
        # strict latest==CURRENT invariant after the recovery retry/restart.
        [ -f "$dir/manifest-$cur.pgrcm" ] || die "$label: CURRENT manifest-$cur.pgrcm missing in $dir"
        return 0
    fi
    die "$label: WALGEN latest gen $latest != CURRENT gen $cur in $dir"
}

hash_tree() {
    local dir=$1
    (cd "$dir" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
}

run_pg_checksums_check() {
    local data=$1 archive=$2 out=$3
    "$PG_CHECKSUMS" --check --wal-dir "$archive" --wal-dir "$data/pg_wal" -D "$data" >"$out" 2>"$out.err"
}

# --- Phase 1: WALGEN publish fault injection --------------------------------

FAULT_DATA="$RUN_DIR/fault-data"
FAULT_SOCK="$RUN_DIR/fault-sock"
FAULT_ARCHIVE="$RUN_DIR/fault-archive"
mkdir -p "$FAULT_SOCK" "$FAULT_ARCHIVE"
ACTIVE_ARCHIVE="$FAULT_ARCHIVE"

info "initdb fault cluster"
"$PGRUST_INITDB" -D "$FAULT_DATA" --no-locale --encoding UTF8 -U postgres -A trust \
    >"$EVID/fault-initdb.log" 2>&1 || { tail -n 60 "$EVID/fault-initdb.log" >&2; die "fault cluster initdb failed"; }
start_or_die normal "$FAULT_DATA" "$FAULT_SOCK" "$PORT" "$EVID/fault-base-server.log" "fault base primary"
sql postgres -c "CREATE DATABASE faultdb;" >/dev/null
sql faultdb -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
sql faultdb -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
sql faultdb -c "CREATE FUNCTION pgrc_compact(regclass,text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';" >/dev/null
sql faultdb -c "CREATE TABLE fault_t (id bigint, tag text) USING pgrcolumnar;
INSERT INTO fault_t VALUES (1,'base1'),(2,'base2'); SELECT pgrc_flush('fault_t');" >/dev/null
FAULT_REL=$(relpath_of faultdb fault_t)
FAULT_DIR=$(path_for_rel "$FAULT_DATA" "$FAULT_REL")
assert_walgen "$FAULT_DIR" "fault-base"
EXPECTED_COUNT=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
EXPECTED_SUM=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
cp "$FAULT_DIR/WALGEN" "$EVID/WALGEN-fault-base.txt"
pass_step "fault-setup" "fault cluster ready: table dir $FAULT_REL WALGEN $(walgen_summary "$FAULT_DIR") count=$EXPECTED_COUNT sum=$EXPECTED_SUM"

run_fault_case() {
    local label=$1 op=$2 errno_name=$3 errno_num=$4 retry_id=$5
    local shim_log="$EVID/fault-$label-shim.log"
    local recover_log="$EVID/fault-$label-recover.log"
    local restart_log="$EVID/fault-$label-restart.log"
    local sql_rc=0 sql_out before_gen after_gen before_walgen after_walgen
    local pre_count pre_sum after_count after_sum post_count post_sum

    stop_server TERM
    : > "$FAULT_FAULT_LOG"
    rm -f "$TRIGGER"
    FAULT_OP=$op
    FAULT_ERRNO=$errno_name
    # File operations use a relative table path (e.g. base/16384/pgrc_16388)
    # while fd fsyncs resolve through /proc/self/fd to an absolute path; the
    # pgrc_<rel> basename substring matches both forms.
    FAULT_MATCH="pgrc_${FAULT_REL##*/}"
    cp "$FAULT_DIR/WALGEN" "$EVID/WALGEN-fault-$label-before.txt" 2>/dev/null || true
    start_or_die shim "$FAULT_DATA" "$FAULT_SOCK" "$PORT" "$shim_log" "fault-$label shim server"
    before_gen=$(walgen_latest_gen "$FAULT_DIR")
    before_walgen=$(walgen_summary "$FAULT_DIR")
    pre_count=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
    pre_sum=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
    [ "$pre_count" = "$EXPECTED_COUNT" ] && [ "$pre_sum" = "$EXPECTED_SUM" ] || die "fault-$label baseline mismatch before injection"

    : > "$TRIGGER"
    set +e
    sql_out=$(sql faultdb -c "INSERT INTO fault_t VALUES (1000,'$label'); SELECT pgrc_flush('fault_t');" 2>&1)
    sql_rc=$?
    set -e
    # Wait for the one-shot injection record (the trigger is consumed by shim).
    local i=0
    while ! grep -q "injected $op errno=$errno_num" "$FAULT_FAULT_LOG" 2>/dev/null; do
        i=$((i + 1))
        [ "$i" -lt 50 ] || break
        sleep 0.1
    done
    if ! grep -q "injected $op errno=$errno_num" "$FAULT_FAULT_LOG" 2>/dev/null; then
        tail -n 40 "$shim_log" >&2 || true
        die "fault-$label: shim injection $op/$errno_name did not fire (sql_rc=$sql_rc out=$sql_out)"
    fi
    [ -e "$TRIGGER" ] && die "fault-$label: trigger not consumed"

    # The failed publish must fail loudly (psql error), not commit the row.
    if [ "$sql_rc" -eq 0 ]; then
        die "fault-$label: publish unexpectedly succeeded after $op $errno_name: $sql_out"
    fi
    # Supervisor auto-reinitializes after PANIC; wait for the restarted server.
    if ! wait_ready "$FAULT_SOCK" "$PORT" "$SRV_PID" "fault-$label auto-recovery"; then
        # If the supervisor itself exited, restart normally after clearing sockets.
        if kill -0 "$SRV_PID" 2>/dev/null; then
            tail -n 60 "$shim_log" >&2 || true
            die "fault-$label: server did not recover after $op $errno_name"
        fi
        stop_server TERM
        start_or_die normal "$FAULT_DATA" "$FAULT_SOCK" "$PORT" "$recover_log" "fault-$label manual recovery"
    fi
    after_count=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
    after_sum=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
    if [ "$after_count" != "$pre_count" ] || [ "$after_sum" != "$pre_sum" ]; then
        die "fault-$label: failed publish left visible rows (count=$after_count sum=$after_sum pre=$pre_count/$pre_sum)"
    fi
    local failed_rows
    failed_rows=$(sql_at faultdb -c "SELECT count(*) FROM fault_t WHERE tag='$label';" | tr -d '[:space:]')
    [ "$failed_rows" = "0" ] || die "fault-$label: failed row is visible"
    # Stop before inspecting WALGEN/CURRENT files: a live server may have a
    # background publish between the manifest/CURRENT and WALGEN updates.
    stop_server TERM
    assert_walgen "$FAULT_DIR" "fault-$label recovered" 1
    after_gen=$(walgen_latest_gen "$FAULT_DIR")
    after_walgen=$(walgen_summary "$FAULT_DIR")
    cp "$FAULT_DIR/WALGEN" "$EVID/WALGEN-fault-$label-after.txt"
    local ahead_note="none"
    if [ "$after_gen" -lt "$before_gen" ]; then
        die "fault-$label: recovered WALGEN gen $after_gen regressed below committed $before_gen"
    fi
    if [ "$after_gen" -gt "$before_gen" ]; then
        ahead_note="transient-uncommitted-gen-$after_gen-above-CURRENT-$before_gen"
    elif [ "$after_walgen" != "$before_walgen" ]; then
        die "fault-$label: recovered WALGEN ($after_walgen) changed publisher at the same generation as committed ($before_walgen)"
    fi
    {
        printf 'CASE %s op=%s errno=%s num=%s\n' "$label" "$op" "$errno_name" "$errno_num"
        printf 'sql_rc=%s\n' "$sql_rc"
        printf 'sql_output=%s\n' "$sql_out"
        printf 'inject_log=%s\n' "$(tr '\n' '|' < "$FAULT_FAULT_LOG")"
        printf 'walgen_before=%s\nwalgen_after=%s\nafter_gen_note=%s\n' "$before_walgen" "$after_walgen" "$ahead_note"
        printf 'rows_before=%s:%s rows_after=%s:%s failed_tag_rows=%s\n' \
            "$pre_count" "$pre_sum" "$after_count" "$after_sum" "$failed_rows"
    } > "$EVID/fault-$label.txt"

    # Clean restart + retry publish on the recovered cluster, stop, assert the
    # persisted WALGEN/CURRENT alignment, then restart again and verify rows.
    start_or_die normal "$FAULT_DATA" "$FAULT_SOCK" "$PORT" "$recover_log" "fault-$label pre-retry restart"
    pre_count=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
    pre_sum=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
    [ "$pre_count" = "$EXPECTED_COUNT" ] && [ "$pre_sum" = "$EXPECTED_SUM" ] || die "fault-$label: rows changed across recovery restart"
    sql faultdb -c "INSERT INTO fault_t VALUES ($retry_id,'recovery-$label'); SELECT pgrc_flush('fault_t');" >/dev/null
    EXPECTED_COUNT=$((pre_count + 1))
    EXPECTED_SUM=$((pre_sum + retry_id))
    post_count=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
    post_sum=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
    [ "$post_count" = "$EXPECTED_COUNT" ] && [ "$post_sum" = "$EXPECTED_SUM" ] || die "fault-$label: retry publish rows mismatch"
    stop_server TERM
    assert_walgen "$FAULT_DIR" "fault-$label retry"
    local retry_gen
    retry_gen=$(walgen_latest_gen "$FAULT_DIR")
    [ "$retry_gen" -gt "$before_gen" ] || die "fault-$label: retry publish did not advance WALGEN generation ($retry_gen <= $before_gen)"
    [ ! -e "$FAULT_DIR/WALGEN.tmp" ] || die "fault-$label: stale WALGEN.tmp left after retry stop"
    cp "$FAULT_DIR/WALGEN" "$EVID/WALGEN-fault-$label-recovered.txt"
    start_or_die normal "$FAULT_DATA" "$FAULT_SOCK" "$PORT" "$restart_log" "fault-$label clean restart"
    post_count=$(sql_at faultdb -c "SELECT count(*) FROM fault_t;" | tr -d '[:space:]')
    post_sum=$(sql_at faultdb -c "SELECT coalesce(sum(id),0) FROM fault_t;" | tr -d '[:space:]')
    [ "$post_count" = "$EXPECTED_COUNT" ] && [ "$post_sum" = "$EXPECTED_SUM" ] || die "fault-$label: clean restart rows mismatch"
    stop_server TERM
    assert_walgen "$FAULT_DIR" "fault-$label clean restart"
    pass_step "fault-$label" "one-shot $op $errno_name fired; SQL rc=$sql_rc; row absent; recovered WALGEN $(printf '%s' "$after_walgen") ($ahead_note); auto-recovered; retry publish gen $retry_gen and clean restart aligned (count=$post_count sum=$post_sum)"
}

run_fault_case fsync-tmp-eio fsync_tmp EIO 5 2001
run_fault_case fsync-tmp-enospc fsync_tmp ENOSPC 28 2002
run_fault_case rename-eio rename EIO 5 2003
run_fault_case fsync-dir-eio fsync_dir EIO 5 2004
run_fault_case open-tmp-eacces open_tmp EACCES 13 2005

stop_server TERM
FAULT_BEFORE_HASH=$(hash_tree "$FAULT_DATA")
if ! run_pg_checksums_check "$FAULT_DATA" "$FAULT_ARCHIVE" "$EVID/fault-pgchecksums-check.out"; then
    cat "$EVID/fault-pgchecksums-check.out.err" >&2 || true
    die "fault cluster offline pg_checksums --check --wal-dir failed after fault/recovery suite"
fi
[ ! -s "$EVID/fault-pgchecksums-check.out.err" ] || { cat "$EVID/fault-pgchecksums-check.out.err" >&2; die "fault pg_checksums check emitted stderr"; }
grep -q 'Bad columnar WAL generations: 0' "$EVID/fault-pgchecksums-check.out" || { cat "$EVID/fault-pgchecksums-check.out" >&2; die "fault pg_checksums check missing clean WALGEN summary"; }
[ "$FAULT_BEFORE_HASH" = "$(hash_tree "$FAULT_DATA")" ] || die "pg_checksums --check modified fault PGDATA"
pass_step "fault-offline-check" "clean shutdown + pg_checksums --check --wal-dir passed read-only: $(grep 'Columnar WAL generations bound:' "$EVID/fault-pgchecksums-check.out" | tr -d '\n') / Bad columnar WAL generations: 0"

# --- Phase 2: offline WALGEN repair positives and negatives -----------------

REPAIR_DATA="$RUN_DIR/repair-data"
REPAIR_SOCK="$RUN_DIR/repair-sock"
REPAIR_ARCHIVE="$RUN_DIR/repair-archive"
mkdir -p "$REPAIR_SOCK" "$REPAIR_ARCHIVE"
ACTIVE_ARCHIVE="$REPAIR_ARCHIVE"

info "initdb repair cluster"
"$PGRUST_INITDB" -D "$REPAIR_DATA" --no-locale --encoding UTF8 -U postgres -A trust \
    >"$EVID/repair-initdb.log" 2>&1 || { tail -n 60 "$EVID/repair-initdb.log" >&2; die "repair cluster initdb failed"; }
start_or_die normal "$REPAIR_DATA" "$REPAIR_SOCK" "$PORT" "$EVID/repair-base-server.log" "repair base primary"
sql postgres -c "CREATE DATABASE repdb;" >/dev/null
sql repdb -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
sql repdb -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
sql repdb -c "CREATE FUNCTION pgrc_compact(regclass,text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';" >/dev/null
sql repdb -c "CREATE TABLE repair_t (id bigint, v text) USING pgrcolumnar;
INSERT INTO repair_t VALUES (1,'a'),(2,'b'); SELECT pgrc_flush('repair_t');" >/dev/null
REPAIR_REL=$(relpath_of repdb repair_t)
REPAIR_TABLE_DIR=$(path_for_rel "$REPAIR_DATA" "$REPAIR_REL")
assert_walgen "$REPAIR_TABLE_DIR" "repair gen1"
sql postgres -c "SELECT pg_switch_wal();" >/dev/null
deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
    have_seg=0
    for segfile in "$REPAIR_ARCHIVE"/*; do
        [ -f "$segfile" ] || continue
        segbase=${segfile##*/}
        if [ "${#segbase}" -eq 24 ]; then
            case "$segbase" in
                *[!0-9A-F]*) ;;
                *) have_seg=1 ;;
            esac
        fi
        [ "$have_seg" -eq 1 ] && break
    done
    [ "$have_seg" -eq 1 ] && break
    [ "$(date +%s)" -lt "$deadline" ] || die "initial archive segment did not arrive"
    sleep 0.1
done
stop_server TERM
cp -a "$REPAIR_DATA" "$RUN_DIR/early-data"
cp -a "$REPAIR_ARCHIVE" "$RUN_DIR/early-archive"
# Continue with later generations in the main repair cluster.
start_or_die normal "$REPAIR_DATA" "$REPAIR_SOCK" "$PORT" "$EVID/repair-gens-server.log" "repair cluster gens"
sql repdb -c "INSERT INTO repair_t VALUES (3,'c'),(4,'d'); SELECT pgrc_flush('repair_t');
INSERT INTO repair_t VALUES (5,'e'); SELECT pgrc_flush('repair_t'); SELECT pgrc_compact('repair_t','concat');" >/dev/null
sql postgres -c "SELECT pg_switch_wal();" >/dev/null
sleep 0.5
sql postgres -c "CHECKPOINT;" >/dev/null
EXPECTED_REPAIR_COUNT=$(sql_at repdb -c "SELECT count(*) FROM repair_t;" | tr -d '[:space:]')
EXPECTED_REPAIR_SUM=$(sql_at repdb -c "SELECT coalesce(sum(id),0) FROM repair_t;" | tr -d '[:space:]')
EXPECTED_REPAIR_GEN=$(current_gen "$REPAIR_TABLE_DIR")
[ "$EXPECTED_REPAIR_GEN" -ge 3 ] || die "repair cluster expected effective gen >=3, got $EXPECTED_REPAIR_GEN"
stop_server TERM
cp "$REPAIR_TABLE_DIR/WALGEN" "$RUN_DIR/repair-walgen.good"
cp "$REPAIR_TABLE_DIR/WALGEN" "$EVID/WALGEN-repair-good.txt"

REPAIR_BEFORE_HASH=$(hash_tree "$REPAIR_DATA")
if ! run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-clean-check.out"; then
    cat "$EVID/repair-clean-check.out.err" >&2 || true
    die "repair cluster initial pg_checksums --check --wal-dir failed"
fi
[ "$REPAIR_BEFORE_HASH" = "$(hash_tree "$REPAIR_DATA")" ] || die "pg_checksums --check modified repair PGDATA"
pass_step "repair-clean-check" "multi-generation repair cluster clean ($REPAIR_REL gen=$EXPECTED_REPAIR_GEN WALGEN $(walgen_summary "$REPAIR_TABLE_DIR")); --check --wal-dir passed read-only"

probe_loader_refusal() {
    local label=$1 pattern=$2 logfile="$EVID/repair-loader-$1.log"
    local rc=0 out
    launch_server normal "$REPAIR_DATA" "$REPAIR_SOCK" "$PORT" "$logfile"
    if wait_ready "$REPAIR_SOCK" "$PORT" "$SRV_PID" "loader-$label"; then
        set +e
        out=$(sql_at repdb -c "SELECT count(*) FROM repair_t;" 2>&1)
        rc=$?
        set -e
        stop_server TERM
        if [ "$rc" -eq 0 ]; then
            die "loader-$label: query unexpectedly succeeded with $out"
        fi
        case "$out" in
            *"$pattern"*) ;;
            *) die "loader-$label: error '$out' lacks expected '$pattern'" ;;
        esac
    else
        stop_server TERM
        if ! grep -q "$pattern" "$logfile"; then
            tail -n 60 "$logfile" >&2 || true
            die "loader-$label: startup refused without expected '$pattern'"
        fi
        out="startup refused: $(grep -m1 "$pattern" "$logfile")"
    fi
    printf '%s\n' "$out" > "$EVID/repair-loader-$label.txt"
}

verify_loader_ok() {
    local label=$1 logfile="$EVID/repair-reload-$1.log"
    local count sum
    start_or_die normal "$REPAIR_DATA" "$REPAIR_SOCK" "$PORT" "$logfile" "reload-$label"
    count=$(sql_at repdb -c "SELECT count(*) FROM repair_t;" | tr -d '[:space:]')
    sum=$(sql_at repdb -c "SELECT coalesce(sum(id),0) FROM repair_t;" | tr -d '[:space:]')
    [ "$count" = "$EXPECTED_REPAIR_COUNT" ] && [ "$sum" = "$EXPECTED_REPAIR_SUM" ] || {
        die "reload-$label rows mismatch: $count/$sum expected $EXPECTED_REPAIR_COUNT/$EXPECTED_REPAIR_SUM"
    }
    assert_walgen "$REPAIR_TABLE_DIR" "reload-$label"
    stop_server TERM
}

run_repair_positive() {
    local label=$1 mutation=$2 loader_pattern=$3
    local wpath="$REPAIR_TABLE_DIR/WALGEN"
    cp "$RUN_DIR/repair-walgen.good" "$wpath"
    case "$mutation" in
        remove)
            rm -f "$wpath"
            ;;
        corrupt)
            printf 'pgrc-walgen 1\n123' > "$wpath"
            ;;
        stale)
            awk 'NR==1 {print; next} NF==2 {print; exit}' "$RUN_DIR/repair-walgen.good" > "$wpath"
            ;;
        tampered)
            awk 'NR==1 {print; next} {lines[++n]=$0} END {for (i=1;i<=n;i++) {if (i==n) {split(lines[i],a," "); print a[1], (a[2]+4242)} else print lines[i]}}' \
                "$RUN_DIR/repair-walgen.good" > "$wpath"
            ;;
        *)
            die "unknown repair mutation $mutation"
            ;;
    esac

    # --check must fail, and the loader must refuse the mutated stamp typed.
    local check_rc=0
    set +e
    run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-$label-before-check.out"
    check_rc=$?
    set -e
    [ "$check_rc" -ne 0 ] || die "repair-$label: --check unexpectedly passed before repair"
    probe_loader_refusal "$label" "$loader_pattern"
    {
        printf 'PRE-REPAIR %s mutation=%s check_rc=%s WALGEN=%s\n' "$label" "$mutation" "$check_rc" "$(walgen_summary "$REPAIR_TABLE_DIR")"
        printf 'loader_refusal=%s\n' "$(cat "$EVID/repair-loader-$label.txt")"
        printf 'check_stderr=%s\n' "$(tr '\n' '|' < "$EVID/repair-$label-before-check.out.err")"
    } > "$EVID/repair-$label-pre.txt"

    local before_tree after_tree repair_rc=0
    before_tree=$(hash_tree "$REPAIR_DATA")
    set +e
    "$PG_CHECKSUMS" --repair-walgen --wal-dir "$REPAIR_ARCHIVE" --wal-dir "$REPAIR_DATA/pg_wal" \
        -D "$REPAIR_DATA" >"$EVID/repair-$label.out" 2>"$EVID/repair-$label.err"
    repair_rc=$?
    set -e
    [ "$repair_rc" -eq 0 ] || { cat "$EVID/repair-$label.err" >&2 || true; die "repair-$label: --repair-walgen exit $repair_rc"; }
    grep -q '^WALGEN repaired: 1$' "$EVID/repair-$label.out" || { cat "$EVID/repair-$label.out" >&2; die "repair-$label: expected one repaired WALGEN"; }
    cmp -s "$wpath" "$RUN_DIR/repair-walgen.good" || die "repair-$label: repaired WALGEN differs from valid chain stamp"
    [ ! -e "$REPAIR_TABLE_DIR/WALGEN.tmp" ] || die "repair-$label: WALGEN.tmp left after repair"
    after_tree=$(hash_tree "$REPAIR_DATA")
    # Only base/.../WALGEN may differ between before/after trees.
    local diff_lines
    diff_lines=$(diff \
        <(printf '%s\n' "$before_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") \
        <(printf '%s\n' "$after_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") || true)
    if [ -n "$diff_lines" ]; then
        printf '%s\n' "$diff_lines" >&2
        die "repair-$label: repair modified files other than WALGEN"
    fi
    run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-$label-after-check.out" || {
        cat "$EVID/repair-$label-after-check.out.err" >&2 || true
        die "repair-$label: --check failed after repair"
    }
    [ ! -s "$EVID/repair-$label-after-check.out.err" ] || { cat "$EVID/repair-$label-after-check.out.err" >&2; die "repair-$label: check stderr after repair"; }
    verify_loader_ok "$label"
    cp "$wpath" "$EVID/WALGEN-repair-$label-fixed.txt"
    pass_step "repair-$label" "$mutation WALGEN refused pre-repair ($(head -n1 "$EVID/repair-loader-$label.txt")); --repair-walgen repaired exactly WALGEN ($(tr '\n' '|' < "$wpath")); --check and server reload accepted rows=$EXPECTED_REPAIR_COUNT"
}

run_repair_positive missing remove "missing_generation"
run_repair_positive corrupt corrupt "WALGEN is corrupt or truncated"
run_repair_positive stale stale "WALGEN is stale"
run_repair_positive tampered tampered "disagrees with"
cp "$RUN_DIR/repair-walgen.good" "$REPAIR_TABLE_DIR/WALGEN"

# --- Phase 2b: repair write-path fault injection and stale-tmp refusal ------

run_repair_fault_case() {
    local label=$1 op=$2 errno_name=$3 errno_num=$4 expected_pattern=$5 replaced=$6
    local wpath="$REPAIR_TABLE_DIR/WALGEN"
    local trigger="$RUN_DIR/repair-fault-trigger"
    local shim_log="$EVID/repair-fault-$label-shim.log"
    local before_tree after_fault_tree rerun_tree rc=0
    printf 'stale-old-walgen\n' > "$wpath"
    rm -f "$trigger"
    : > "$shim_log"
    : > "$trigger"
    before_tree=$(hash_tree "$REPAIR_DATA")
    set +e
    env LD_PRELOAD="$SHIM" \
        WALGEN_FAULT_TRIGGER="$trigger" \
        WALGEN_FAULT_OP="$op" \
        WALGEN_FAULT_ERRNO="$errno_name" \
        WALGEN_FAULT_PATH_MATCH="pgrc_${REPAIR_REL##*/}" \
        WALGEN_FAULT_DIR_MATCH="pgrc_${REPAIR_REL##*/}" \
        WALGEN_FAULT_LOG="$shim_log" \
        "$PG_CHECKSUMS" --repair-walgen --wal-dir "$REPAIR_ARCHIVE" --wal-dir "$REPAIR_DATA/pg_wal" \
        -D "$REPAIR_DATA" >"$EVID/repair-fault-$label.out" 2>"$EVID/repair-fault-$label.err"
    rc=$?
    set -e
    [ "$rc" -eq 1 ] || { cat "$EVID/repair-fault-$label.err" >&2 || true; die "repair-fault-$label: expected exit 1, got $rc"; }
    [ ! -e "$trigger" ] || die "repair-fault-$label: fault trigger not consumed"
    grep -q "injected $op errno=$errno_num" "$shim_log" || {
        cat "$shim_log" >&2 || true
        die "repair-fault-$label: shim did not log injected $op errno=$errno_num"
    }
    grep -q 'WALGEN repair failed while writing WALGEN' "$EVID/repair-fault-$label.err" || {
        cat "$EVID/repair-fault-$label.err" >&2
        die "repair-fault-$label: missing write-failure headline"
    }
    grep -q 're-run --repair-walgen' "$EVID/repair-fault-$label.err" || {
        cat "$EVID/repair-fault-$label.err" >&2
        die "repair-fault-$label: missing rerun guidance"
    }
    grep -q "$expected_pattern" "$EVID/repair-fault-$label.err" || {
        cat "$EVID/repair-fault-$label.err" >&2
        die "repair-fault-$label: failure detail lacks '$expected_pattern'"
    }
    if grep -q 'no files changed' "$EVID/repair-fault-$label.err"; then
        cat "$EVID/repair-fault-$label.err" >&2
        die "repair-fault-$label: write failure falsely claimed no files changed"
    fi
    [ ! -e "$REPAIR_TABLE_DIR/WALGEN.tmp" ] || die "repair-fault-$label: WALGEN.tmp left after failed repair"
    after_fault_tree=$(hash_tree "$REPAIR_DATA")
    if [ "$replaced" = "1" ]; then
        cmp -s "$wpath" "$RUN_DIR/repair-walgen.good" || die "repair-fault-$label: post-rename stamp differs from valid chain stamp"
        local diff_lines
        diff_lines=$(diff \
            <(printf '%s\n' "$before_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") \
            <(printf '%s\n' "$after_fault_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") || true)
        [ -z "$diff_lines" ] || die "repair-fault-$label: dir-fsync fault changed files other than WALGEN"
    else
        [ "$(cat "$wpath")" = "stale-old-walgen" ] || die "repair-fault-$label: old WALGEN stamp was not preserved before rename"
        [ "$before_tree" = "$after_fault_tree" ] || die "repair-fault-$label: pre-rename fault changed files"
    fi
    # Rerun without the fault: pre-rename faults repair once; post-rename
    # dir-fsync fault rerun is an AlreadyValid no-op.
    set +e
    "$PG_CHECKSUMS" --repair-walgen --wal-dir "$REPAIR_ARCHIVE" --wal-dir "$REPAIR_DATA/pg_wal" \
        -D "$REPAIR_DATA" >"$EVID/repair-fault-$label-rerun.out" 2>"$EVID/repair-fault-$label-rerun.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || { cat "$EVID/repair-fault-$label-rerun.err" >&2 || true; die "repair-fault-$label: rerun exit $rc"; }
    rerun_tree=$(hash_tree "$REPAIR_DATA")
    if [ "$replaced" = "1" ]; then
        grep -q '^WALGEN repaired: 0$' "$EVID/repair-fault-$label-rerun.out" || die "repair-fault-$label: rerun should repair 0"
        grep -q '^WALGEN already valid: 1$' "$EVID/repair-fault-$label-rerun.out" || die "repair-fault-$label: rerun should report already valid"
        [ "$after_fault_tree" = "$rerun_tree" ] || die "repair-fault-$label: idempotent rerun modified files"
    else
        grep -q '^WALGEN repaired: 1$' "$EVID/repair-fault-$label-rerun.out" || die "repair-fault-$label: rerun should repair exactly 1"
        cmp -s "$wpath" "$RUN_DIR/repair-walgen.good" || die "repair-fault-$label: rerun stamp differs from valid chain stamp"
        local diff_lines
        diff_lines=$(diff \
            <(printf '%s\n' "$before_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") \
            <(printf '%s\n' "$rerun_tree" | grep -v "pgrc_${REPAIR_REL##*/}/WALGEN$") || true)
        [ -z "$diff_lines" ] || die "repair-fault-$label: rerun changed files other than WALGEN"
    fi
    [ ! -e "$REPAIR_TABLE_DIR/WALGEN.tmp" ] || die "repair-fault-$label: WALGEN.tmp left after rerun"
    run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-fault-$label-check.out" || {
        cat "$EVID/repair-fault-$label-check.out.err" >&2 || true
        die "repair-fault-$label: --check failed after recovery"
    }
    pass_step "repair-fault-$label" "one-shot $op $errno_name fired during --repair-walgen (exit 1, $expected_pattern, no tmp leftover); $(if [ "$replaced" = "1" ]; then printf 'rename replaced WALGEN then dir fsync failed; idempotent rerun repaired 0/already valid 1'; else printf 'old stamp preserved unchanged; rerun repaired 1 exactly WALGEN'; fi); --check passed"
}

run_repair_fault_case open-tmp-eacces open_tmp EACCES 13 "could not create" 0
run_repair_fault_case write-tmp-eio write_tmp EIO 5 "could not write/sync" 0
run_repair_fault_case fsync-tmp-enospc fsync_tmp ENOSPC 28 "could not write/sync" 0
run_repair_fault_case rename-eio rename EIO 5 "could not rename" 0
run_repair_fault_case fsync-dir-eio fsync_dir EIO 5 "could not fsync table directory" 1

# A pre-existing stale WALGEN.tmp must fail loud before any write and stay
# byte-identical (operator must remove it after confirming no interrupted run).
rm -f "$REPAIR_TABLE_DIR/WALGEN"
printf 'stale-tmp-leftover' > "$REPAIR_TABLE_DIR/WALGEN.tmp"
before_tree=$(hash_tree "$REPAIR_DATA")
rc=0
set +e
"$PG_CHECKSUMS" --repair-walgen --wal-dir "$REPAIR_ARCHIVE" --wal-dir "$REPAIR_DATA/pg_wal" \
    -D "$REPAIR_DATA" >"$EVID/repair-fault-stale-tmp.out" 2>"$EVID/repair-fault-stale-tmp.err"
rc=$?
set -e
[ "$rc" -eq 1 ] || { cat "$EVID/repair-fault-stale-tmp.err" >&2 || true; die "repair-fault-stale-tmp: expected exit 1, got $rc"; }
grep -q 'WALGEN repair refused (no files changed)' "$EVID/repair-fault-stale-tmp.err" || { cat "$EVID/repair-fault-stale-tmp.err" >&2; die "repair-fault-stale-tmp: missing refusal headline"; }
grep -q 'stale WALGEN.tmp' "$EVID/repair-fault-stale-tmp.err" || { cat "$EVID/repair-fault-stale-tmp.err" >&2; die "repair-fault-stale-tmp: missing stale tmp diagnostic"; }
[ "$before_tree" = "$(hash_tree "$REPAIR_DATA")" ] || die "repair-fault-stale-tmp: refusal modified files"
rm -f "$REPAIR_TABLE_DIR/WALGEN.tmp"
"$PG_CHECKSUMS" --repair-walgen --wal-dir "$REPAIR_ARCHIVE" --wal-dir "$REPAIR_DATA/pg_wal" \
    -D "$REPAIR_DATA" >"$EVID/repair-fault-stale-tmp-recover.out" 2>"$EVID/repair-fault-stale-tmp-recover.err" || {
    cat "$EVID/repair-fault-stale-tmp-recover.err" >&2 || true
    die "repair-fault-stale-tmp: repair failed after removing stale tmp"
}
grep -q '^WALGEN repaired: 1$' "$EVID/repair-fault-stale-tmp-recover.out" || die "repair-fault-stale-tmp: expected one repaired WALGEN after cleanup"
cmp -s "$REPAIR_TABLE_DIR/WALGEN" "$RUN_DIR/repair-walgen.good" || die "repair-fault-stale-tmp: repaired stamp differs from valid chain stamp"
run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-fault-stale-tmp-check.out" || {
    cat "$EVID/repair-fault-stale-tmp-check.out.err" >&2 || true
    die "repair-fault-stale-tmp: --check failed after cleanup repair"
}
pass_step "repair-fault-stale-tmp" "pre-existing WALGEN.tmp refused exit 1/no files changed; removing leftover let repair restore exact WALGEN (repaired 1) and --check pass"

run_repair_negative() {
    local label=$1 data_dir=$2 wal_args=$3 expected=$4
    local before_tree after_tree rc=0
    before_tree=$(hash_tree "$data_dir")
    set +e
    # shellcheck disable=SC2086
    "$PG_CHECKSUMS" --repair-walgen $wal_args -D "$data_dir" \
        >"$EVID/repair-neg-$label.out" 2>"$EVID/repair-neg-$label.err"
    rc=$?
    set -e
    [ "$rc" -eq 1 ] || { cat "$EVID/repair-neg-$label.err" >&2 || true; die "repair-neg-$label: expected exit 1, got $rc"; }
    grep -q 'WALGEN repair refused' "$EVID/repair-neg-$label.err" || { cat "$EVID/repair-neg-$label.err" >&2; die "repair-neg-$label: missing refusal error"; }
    grep -q "$expected" "$EVID/repair-neg-$label.err" || {
        cat "$EVID/repair-neg-$label.err" >&2
        die "repair-neg-$label: refusal lacks expected '$expected'"
    }
    after_tree=$(hash_tree "$data_dir")
    [ "$before_tree" = "$after_tree" ] || die "repair-neg-$label: refused repair modified files"
    pass_step "repair-neg-$label" "refused exit 1 ($expected) and changed no files"
}

# Negative 1: WAL ahead of an early data copy (missing published files).
cp -a "$RUN_DIR/early-data" "$RUN_DIR/neg-ahead"
NEG_AHEAD="$RUN_DIR/neg-ahead"
rm -f "$NEG_AHEAD/$(dirname "$REPAIR_REL")/pgrc_${REPAIR_REL##*/}/WALGEN"
run_repair_negative wal-ahead "$NEG_AHEAD" \
    "--wal-dir $REPAIR_ARCHIVE --wal-dir $REPAIR_DATA/pg_wal" "ahead of live effective generation"

# Negative 2: WAL behind final data (only the early archive segment supplied).
cp -a "$REPAIR_DATA" "$RUN_DIR/neg-behind"
NEG_BEHIND="$RUN_DIR/neg-behind"
rm -f "$NEG_BEHIND/$(dirname "$REPAIR_REL")/pgrc_${REPAIR_REL##*/}/WALGEN"
run_repair_negative wal-behind "$NEG_BEHIND" \
    "--wal-dir $RUN_DIR/early-archive" "behind live effective generation"

# Negative 3: corrupted CURRENT commit pointer (cannot establish manifest chain).
cp -a "$REPAIR_DATA" "$RUN_DIR/neg-current"
NEG_CURRENT="$RUN_DIR/neg-current"
NEG_CURRENT_DIR="$NEG_CURRENT/$(dirname "$REPAIR_REL")/pgrc_${REPAIR_REL##*/}"
rm -f "$NEG_CURRENT_DIR/WALGEN"
printf 'PRCC-broken' > "$NEG_CURRENT_DIR/CURRENT"
run_repair_negative broken-current "$NEG_CURRENT" \
    "--wal-dir $REPAIR_ARCHIVE --wal-dir $REPAIR_DATA/pg_wal" "CURRENT"

# Negative 4: broken manifest chain (effective manifest removed).
cp -a "$REPAIR_DATA" "$RUN_DIR/neg-manifest"
NEG_MANIFEST="$RUN_DIR/neg-manifest"
rm -f "$NEG_MANIFEST/$(dirname "$REPAIR_REL")/pgrc_${REPAIR_REL##*/}/manifest-$EXPECTED_REPAIR_GEN.pgrcm"
run_repair_negative broken-manifest "$NEG_MANIFEST" \
    "--wal-dir $REPAIR_ARCHIVE --wal-dir $REPAIR_DATA/pg_wal" "manifest"

# Final main repair cluster still clean and loadable.
run_pg_checksums_check "$REPAIR_DATA" "$REPAIR_ARCHIVE" "$EVID/repair-final-check.out" || {
    cat "$EVID/repair-final-check.out.err" >&2 || true
    die "final repair cluster --check failed"
}
verify_loader_ok final
cp "$REPAIR_TABLE_DIR/WALGEN" "$EVID/WALGEN-repair-final.txt"
if [ -n "$JSON_REPORT" ]; then
    cat > "$JSON_REPORT" <<EOF
{
  "drill": "walgen_fault_repair",
  "status": "PASS",
  "production_supported": false,
  "experimental": true,
  "error_return_only": true,
  "pass_stages": $PASS_STAGES,
  "fault_cases": ["fsync_tmp-EIO", "fsync_tmp-ENOSPC", "rename-EIO", "fsync_dir-EIO", "open_tmp-EACCES"],
  "repair_positives": ["missing", "corrupt", "stale", "tampered"],
  "repair_negatives": ["wal-ahead", "wal-behind", "broken-current", "broken-manifest"],
  "repair_fault_cases": ["open_tmp-EACCES", "write_tmp-EIO", "fsync_tmp-ENOSPC", "rename-EIO", "fsync_dir-EIO", "stale-tmp"],
  "scope": "experimental deterministic one-shot error-return LD_PRELOAD fault injection; not power-loss/torn-write/hardware evidence"
}
EOF
fi
printf 'WALGEN_FAULT_DRILL_RESULT: PASS\n' >> "$EVID/summary.txt"
log "ALL WALGEN FAULT/REPAIR CHECKS PASSED"
exit 0
