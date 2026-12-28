#!/usr/bin/env bash
# shellcheck disable=SC2329
# powerloss_nbd_drill.sh — disposable privileged-Docker power-cut drill using
# a userspace NBD block device with a volatile write cache.
#
# What this exercises (all disposable; loop/dm untouched; no host package
# installs; pgrust runs as the postgres user inside a privileged Linux
# container on a kernel NBD device backed by a file served by
# scripts/ops/nbd_powerloss_server.py):
#   - probe-prereqs: kernel NBD device + nbd-client connect, handshake=go,
#     advertised FLUSH/FUA, kernel queue write_cache="write back", ext4
#     mount; dm targets and KVM presence recorded (dm-flakey not used).
#   - powercut-drop-uncommitted: committed baseline rows are flushed through
#     NBD FLUSH/FUA; an uncommitted columnar publish writes pending blocks;
#     the NBD server and pgrust are frozen, then a simulated power cut drops
#     every unflushed pending block write (drop mode). The crashed backing
#     image is attached on a second NBD device, ext4 is mounted/recovered,
#     pgrust restarts, committed rows survive, uncommitted rows are absent,
#     WALGEN/CURRENT agree, retry publish works, offline pg_checksums passes.
#   - powercut-torn-reorder-uncommitted: same crash shape with the server in
#     tear mode: pending unflushed writes are persisted in reverse arrival
#     order and one pending write has its last 4 KiB page torn (3072 of
#     the page's 4096 bytes dropped). Recovery must preserve
#     committed rows, keep uncommitted rows absent, leave ext4 clean,
#     normalize WALGEN/CURRENT, and pass offline pg_checksums.
#   - powercut-acked-commits-reorder: an autocommit client inserts committed
#     heap rows (each commit flushes WAL through NBD FLUSH/FUA) while a
#     concurrent uncommitted columnar publish holds >=2 pending writes; the
#     server reorders pending writes in reverse order (reorder mode) on the
#     simulated power cut. Every acknowledged committed row survives; the
#     uncommitted publish is absent; WALGEN/CURRENT, retry publish and
#     offline pg_checksums pass.
#
# Honesty boundary: this is a real kernel block-layer fault on a userspace
# NBD volatile-cache model (server acks writes into memory, honors FLUSH/FUA,
# drops/reorders/tears only pending unflushed writes on a simulated power
# cut), with real ext4 crash recovery and pgrust restart on a new NBD device.
# Offline checksum boundary: PGDATA/pg_wal is left untouched. Every WAL
# segment is inventoried in evidence (name/size/sha256 + zero classification);
# trailing all-zero future segments are retained in place and the fixed
# pg_checksums (W194 semantics: trailing all-zero segments skipped, diagnosed
# and counted as "Columnar WAL zero segments skipped") must pass directly on
# PGDATA+pg_wal with rc=0. The W192 delete-the-zero-segment workaround was
# removed in W199; old binaries that reject all-zero segments are unsupported.
# A read-only negative control corrupts a copy of one initialized segment and
# requires pg_checksums to reject it with "invalid WAL page magic".
# It is NOT a physical disk, host filesystem power cut, VM reset/reboot, or
# dm-flakey/hardware power-loss test; the host backing file is fsync'd when
# the crash image is materialized. The pgrust process group is SIGKILLed and
# the container stays up (--init reaps zombies; socket dirs model volatile
# runtime state).
#
# Options:
#   --artifact-dir DIR       pgrust artifact dir (postgres, initdb, psql,
#                            share/) (or ARTIFACT_DIR/ART; default /art).
#   --pg-checksums PATH      fixed pgrust pg_checksums with --wal-dir and W194
#                            trailing all-zero WAL segment support (old
#                            binaries unsupported; or PG_CHECKSUMS; default
#                            ARTIFACT_DIR/pg_checksums).
#   --work-dir DIR           Existing writable parent for disposable run dir
#                            (or NBD_POWERLOSS_WORK_DIR; default TMPDIR or /tmp).
#   --evidence-dir DIR       Keep logs/stats/summaries here (created at live
#                            runtime; not created by --check).
#   --json-report PATH       Write a PASS JSON summary (not created by --check).
#   --port PORT              Disposable pgrust unix-socket port (default 55850;
#                            5432 refused).
#   --timeout SEC            Server readiness timeout (default 90).
#   --keep                   Keep the disposable run directory on exit.
#   --check, --dry-run       Validate options/tools/artifact and print the plan;
#                            start no server/NBD device, create no files.
#   -h, --help               Show this help.
#
# Live mode must run as root inside a privileged Linux container (NBD device
# + mount; root helper starts NBD servers and drops to user postgres for
# pgrust). Exit codes: 0 PASS (or --check), 1 failure, 2 usage.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
SERVER_PY="$SCRIPT_DIR/nbd_powerloss_server.py"
REQUIRED_PG_MAJOR=18
BACKING_SIZE=167772160
DEV_A=/dev/nbd0
DEV_B=/dev/nbd1

ARTIFACT_DIR=${ARTIFACT_DIR:-${ART:-/art}}
PG_CHECKSUMS=${PG_CHECKSUMS:-}
WORK_DIR=${NBD_POWERLOSS_WORK_DIR:-${TMPDIR:-/tmp}}
EVIDENCE_DIR=${NBD_POWERLOSS_EVIDENCE_DIR:-}
JSON_REPORT=${NBD_POWERLOSS_JSON_REPORT:-}
PORT=${NBD_POWERLOSS_PORT:-55850}
TIMEOUT=${NBD_POWERLOSS_TIMEOUT:-90}
KEEP=0
CHECK_ONLY=0
ONLY_SCENARIO=""

PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_PSQL=""
PGRUST_VERSION=""
PG_CHECKSUMS_VERSION=""
PG_CHECKSUMS_SHA256=""
PG_TZDIR=""

RUN_DIR=""
EVID=""
LOGS=""
MNT_A=""
MNT_B=""
SOCK_A=""
SOCK_B=""
DATA_A=""
DATA_B=""
BACKING_A=""
BACKING_B=""
STATS_A=""
STATS_B=""
STATUS_A=""
STATUS_B=""
READY_A=""
READY_B=""
SRV_PID=""
NBD_PID=""
NBD_B_PID=""
CUR_SOCK=""
CUR_PORT=""
CUR_NAME=""
CLIENT_PIDS=""
LAST_JSON=""
PASS_STAGES=0
CHECKSUMS_ZERO_WAL_SKIPPED=0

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
    printf 'POWERLOSS_NBD_DRILL: %s\n' "$*"
}

pass_step() {
    local name=$1 detail=$2 line
    PASS_STAGES=$((PASS_STAGES + 1))
    line="PASS $name: $detail"
    printf 'POWERLOSS_NBD_DRILL: %s\n' "$line"
    printf '%s\n' "$line" >> "$EVID/summary.txt"
}

usage() {
    cat <<'EOF'
Usage: powerloss_nbd_drill.sh [options]

Disposable privileged-Docker userspace-NBD volatile-cache power-cut drill.

Scenarios (experimental; not physical/VM power-loss evidence):
  probe-prereqs                      NBD connect/write_cache=write back,
                                     FLUSH/FUA, ext4 mount; KVM/dm recorded
  powercut-drop-uncommitted          freeze + drop unflushed pending writes
                                     during uncommitted columnar publish
  powercut-torn-reorder-uncommitted  freeze + reverse-order pending writes and
                                     tear a 4 KiB page during uncommitted publish
  powercut-acked-commits-reorder     freeze + reverse-order pending writes while
                                     committed heap rows are being acknowledged

Every crash scenario copies the crashed backing image to a second NBD device,
mounts ext4 (journal recovery), restarts pgrust, checks committed rows survive,
uncommitted rows are absent, WALGEN/CURRENT agree, retry publish works, offline
`pg_checksums --check --wal-dir` passes read-only directly on retained
PGDATA+pg_wal (trailing all-zero future segments skipped/counted, no removal),
a corrupt-WAL copy negative control fails closed, and e2fsck -fn is clean.

Options:
  --artifact-dir DIR     pgrust artifact dir (or ARTIFACT_DIR/ART; default /art)
  --pg-checksums PATH    fixed pgrust pg_checksums with --wal-dir (W194+)
  --work-dir DIR         Existing writable parent dir for disposable run dir
  --evidence-dir DIR     Keep logs/stats/summaries here
  --json-report PATH     Write PASS JSON summary here (not created by --check)
  --port PORT            Disposable pgrust unix socket port (default 55850; 5432 refused)
  --only SCENARIO        Run one scenario only (powercut-drop-uncommitted,
                         powercut-torn-reorder-uncommitted or
                         powercut-acked-commits-reorder). Recommended on
                         kernels where a crashed ext4-mounted NBD device is
                         not freed until container teardown; run each
                         scenario in a fresh container.
  --timeout SEC          Server readiness timeout (default 90)
  --keep                 Keep disposable run directory
  --check, --dry-run     Validate tools/options/artifact and print plan; start no
                         NBD device/server and write nothing
  -h, --help             Show this help

Live mode requires root inside a privileged Linux container with /dev/nbd0 and
/dev/nbd1, nbd-client, python3, e2fsprogs, util-linux and a postgres user.
Runtime uses pgrust unix sockets only; the container needs no network. Exit
codes: 0 PASS/--check, 1 failure, 2 usage error.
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
        --only)
            [ "$#" -ge 2 ] || usage_error "option $1 requires a value"
            ONLY_SCENARIO=$2
            shift 2
            ;;
        --only=*)
            ONLY_SCENARIO=${1#*=}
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
if [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then
    usage_error "--port must be in 1024..65535 (got $PORT)"
fi
if [ "$PORT" -eq 5432 ]; then
    usage_error "port 5432 is reserved/refused; use a non-default port"
fi
case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 3600 ]; then
    usage_error "--timeout must be between 1 and 3600 (got $TIMEOUT)"
fi
case "$ONLY_SCENARIO" in
    ''|powercut-drop-uncommitted|powercut-torn-reorder-uncommitted|powercut-acked-commits-reorder) ;;
    *) usage_error "--only must be one of powercut-drop-uncommitted, powercut-torn-reorder-uncommitted, powercut-acked-commits-reorder (got $ONLY_SCENARIO)" ;;
esac

[ -d "$ARTIFACT_DIR" ] || die "artifact dir does not exist: $ARTIFACT_DIR"
if [ -z "$PG_CHECKSUMS" ]; then
    PG_CHECKSUMS="$ARTIFACT_DIR/pg_checksums"
fi
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    die "work dir must be an existing writable directory: $WORK_DIR"
fi
if [ -n "$EVIDENCE_DIR" ] && [ -e "$EVIDENCE_DIR" ] && [ ! -d "$EVIDENCE_DIR" ]; then
    usage_error "--evidence-dir exists and is not a directory: $EVIDENCE_DIR"
fi
if [ -n "$JSON_REPORT" ] && [ -d "$JSON_REPORT" ]; then
    usage_error "--json-report is a directory: $JSON_REPORT"
fi
[ -f "$SERVER_PY" ] || die "missing helper server: $SERVER_PY"
command -v python3 >/dev/null 2>&1 || die "missing python3 (needed for helper server)"
if [ ! -r "$SERVER_PY" ]; then
    die "helper server is not readable: $SERVER_PY"
fi

PGRUST_POSTGRES="$ARTIFACT_DIR/postgres"
PGRUST_INITDB="$ARTIFACT_DIR/initdb"
PGRUST_PSQL="$ARTIFACT_DIR/psql"
check_executable "pgrust postgres" "$PGRUST_POSTGRES"
check_executable "pgrust initdb" "$PGRUST_INITDB"
check_executable "pgrust psql" "$PGRUST_PSQL"
[ -d "$ARTIFACT_DIR/share" ] || die "artifact share directory missing: $ARTIFACT_DIR/share"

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

check_executable "pg_checksums" "$PG_CHECKSUMS"
PG_CHECKSUMS_SHA256=$(sha256sum "$PG_CHECKSUMS" | awk '{print $1}')
if ! PG_CHECKSUMS_VERSION=$("$PG_CHECKSUMS" --version 2>/dev/null); then
    die "cannot run '$PG_CHECKSUMS --version'"
fi
case "$PG_CHECKSUMS_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "pg_checksums does not report pgrust: $PG_CHECKSUMS_VERSION" ;;
esac
PG_CHECKSUMS_HELP=$("$PG_CHECKSUMS" --help 2>/dev/null || true)
case "$PG_CHECKSUMS_HELP" in
    *--wal-dir*) ;;
    *) die "pg_checksums lacks --wal-dir: $PG_CHECKSUMS" ;;
esac
if [ -d "$ARTIFACT_DIR/share/timezone" ]; then
    PG_TZDIR="$ARTIFACT_DIR/share/timezone"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "check OK"
    info "artifact_dir=$ARTIFACT_DIR pgrust=$PGRUST_VERSION"
    info "pg_checksums=$PG_CHECKSUMS ($PG_CHECKSUMS_VERSION sha256=$PG_CHECKSUMS_SHA256)"
    info "pg_checksums_wal_requirement=W194 fixed binary: trailing all-zero future WAL segments retained and skipped/counted; W192 deletion workaround removed"
    info "port=$PORT timeout=$TIMEOUT work_dir=$WORK_DIR evidence_dir=${EVIDENCE_DIR:-<none>} json_report=${JSON_REPORT:-<none>}"
    info "scenarios: probe-prereqs powercut-drop-uncommitted powercut-torn-reorder-uncommitted powercut-acked-commits-reorder"
    info "live_requires=root in privileged Linux container with /dev/nbd0 /dev/nbd1, nbd-client, python3, e2fsprogs, util-linux, postgres user; kernel nbd client with FLUSH/FUA; userspace NBD volatile-cache power cut is modeled, not physical/VM power loss"
    exit 0
fi

# --- Live helpers -----------------------------------------------------------

export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share"
if [ -n "$PG_TZDIR" ]; then
    export PGRUST_TZDIR="$PG_TZDIR"
fi
export PATH="$ARTIFACT_DIR:$PATH"
ulimit -s 65520 2>/dev/null || true

pg_run() {
    if [ -n "$PG_TZDIR" ]; then
        runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PGRUST_TZDIR="$PG_TZDIR" PATH="$ARTIFACT_DIR:$PATH" \
            RUST_MIN_STACK=33554432 "$@"
    else
        runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PATH="$ARTIFACT_DIR:$PATH" RUST_MIN_STACK=33554432 "$@"
    fi
}

hash_tree() {
    local dir=$1
    (cd "$dir" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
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
    if [ -f "$1/WALGEN" ]; then
        awk 'NR>1 && NF==2 {g=$1} END {print g+0}' "$1/WALGEN"
    else
        printf '0'
    fi
}

walgen_summary() {
    if [ -f "$1/WALGEN" ]; then
        tr '\n' '|' < "$1/WALGEN"
    else
        printf 'MISSING'
    fi
}

assert_walgen() {
    local dir=$1 label=$2 f magic n latest cur base base_pub latest_pub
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
    [ "$latest" = "$cur" ] || die "$label: WALGEN latest gen $latest != CURRENT gen $cur in $dir"
    [ -f "$dir/manifest-$latest.pgrcm" ] || die "$label: manifest-$latest.pgrcm missing in $dir"
}

relpath_of() {
    local db=$1 table=$2
    pg_run "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" \
        -c "SELECT pg_relation_filepath('$table');" | tr -d '[:space:]'
}

path_for_rel() {
    local root=$1 rel=$2
    printf '%s/%s/pgrc_%s\n' "$root" "$(dirname "$rel")" "${rel##*/}"
}

sql_run() {
    local db=$1
    shift
    pg_run "$PGRUST_PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" "$@"
}

sql_at() {
    local db=$1
    shift
    pg_run "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" "$@"
}

start_pgrust() {
    local data=$1 sock=$2 port=$3 logfile=$4 label=$5
    mkdir -p "$sock"
    chown postgres:postgres "$sock"
    if [ -n "$PG_TZDIR" ]; then
        setsid runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PGRUST_TZDIR="$PG_TZDIR" PATH="$ARTIFACT_DIR:$PATH" RUST_MIN_STACK=33554432 \
            bash -c 'ulimit -s 65520; exec "$1" -D "$2" -k "$3" -p "$4" -c listen_addresses="" -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c fsync=on -c synchronous_commit=on' \
            pgrust "$PGRUST_POSTGRES" "$data" "$sock" "$port" >>"$logfile" 2>&1 &
    else
        setsid runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PATH="$ARTIFACT_DIR:$PATH" RUST_MIN_STACK=33554432 \
            bash -c 'ulimit -s 65520; exec "$1" -D "$2" -k "$3" -p "$4" -c listen_addresses="" -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c fsync=on -c synchronous_commit=on' \
            pgrust "$PGRUST_POSTGRES" "$data" "$sock" "$port" >>"$logfile" 2>&1 &
    fi
    SRV_PID=$!
    CUR_SOCK=$sock
    CUR_PORT=$port
    wait_pgrust_ready "$sock" "$port" "$label" "$logfile"
}

wait_pgrust_ready() {
    local sock=$1 port=$2 label=$3 logfile=$4 deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "$SRV_PID" ] && ! kill -0 "$SRV_PID" 2>/dev/null; then
            tail -n 80 "$logfile" >&2 || true
            die "$label: pgrust exited before becoming ready"
        fi
        if [ "$(pg_run "$PGRUST_PSQL" -X -A -t -w -h "$sock" -p "$port" -U postgres -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 80 "$logfile" >&2 || true
            die "$label: pgrust readiness timed out after ${TIMEOUT}s"
        fi
        sleep 0.1
    done
}

stop_pgrust_clean() {
    local i=0
    if [ -n "${SRV_PID:-}" ] && kill -0 -- "-$SRV_PID" 2>/dev/null; then
        kill -TERM -- "-$SRV_PID" 2>/dev/null || true
        while kill -0 -- "-$SRV_PID" 2>/dev/null && [ "$i" -lt 300 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 -- "-$SRV_PID" 2>/dev/null; then
            kill -KILL -- "-$SRV_PID" 2>/dev/null || true
            die "pgrust process group did not stop on SIGTERM"
        fi
        wait "$SRV_PID" 2>/dev/null || true
    fi
    SRV_PID=""
}

json_num() {
    python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    with open(sys.argv[1]) as fh:
        value = json.load(fh).get(sys.argv[2], "")
except Exception:
    value = "ERR"
print(value)
PY
}

json_str() {
    python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    with open(sys.argv[1]) as fh:
        value = json.load(fh).get(sys.argv[2], "")
except Exception:
    value = "ERR"
print(value)
PY
}

assert_stats_file() {
    local file=$1 label=$2
    python3 - "$file" "$label" <<'PY'
import json
import sys
path, label = sys.argv[1], sys.argv[2]
try:
    with open(path) as fh:
        data = json.load(fh)
except Exception as exc:
    raise SystemExit("%s: cannot parse stats %s: %s" % (label, path, exc))
if data.get("errors"):
    raise SystemExit("%s: NBD server recorded errors: %s" % (label, data.get("errors")))
if data.get("exit_reason") not in ("crash", "disconnect", "clean"):
    raise SystemExit("%s: unexpected NBD exit_reason: %r" % (label, data.get("exit_reason")))
PY
}

require_json_gt() {
    local file=$1 key=$2 min=$3 val
    val=$(json_num "$file" "$key")
    case "$val" in
        ''|*[!0-9]*) die "$CUR_NAME: stats $key is not numeric: '$val'" ;;
    esac
    if [ "$val" -le "$min" ]; then
        die "$CUR_NAME: stats $key=$val must be > $min"
    fi
    LAST_JSON=$val
}

require_json_eq() {
    local file=$1 key=$2 expected=$3 val
    val=$(json_num "$file" "$key")
    if [ "$val" != "$expected" ]; then
        die "$CUR_NAME: stats $key=$val expected $expected"
    fi
    LAST_JSON=$val
}

start_nbd_server() {
    local backing=$1 mode=$2 ready=$3 stats=$4 status=$5 log=$6
    rm -f "$ready" "$stats" "$status"
    NBD_PID=""
    python3 "$SERVER_PY" --backing "$backing" --size "$BACKING_SIZE" \
        --port 0 --crash-mode "$mode" --ready-file "$ready" \
        --stats-file "$stats" --status-file "$status" >"$log" 2>&1 &
    NBD_PID=$!
    local i=0
    while [ "$i" -lt 100 ]; do
        if [ -s "$ready" ]; then
            return 0
        fi
        if ! kill -0 "$NBD_PID" 2>/dev/null; then
            cat "$log" >&2 || true
            die "NBD server exited before ready ($log)"
        fi
        sleep 0.05
        i=$((i + 1))
    done
    kill -KILL "$NBD_PID" 2>/dev/null || true
    die "NBD server readiness timed out ($log)"
}

nbd_connect() {
    local ready=$1 dev=$2 log=$3 host port size base out wc
    read -r _ host port size < "$ready"
    case "$port" in
        ''|*[!0-9]*) die "bad NBD port in $ready: $(cat "$ready")" ;;
    esac
    [ "$size" = "$BACKING_SIZE" ] || die "NBD export size $size != $BACKING_SIZE"
    timeout 30 nbd-client -nonetlink -N pgrust "$host" "$port" "$dev" >>"$log" 2>&1 || {
        cat "$log" >&2 || true
        die "nbd-client attach failed on $dev"
    }
    base=$(basename "$dev")
    out=$(blockdev --getsize64 "$dev" 2>/dev/null || true)
    [ "$out" = "$BACKING_SIZE" ] || die "blockdev size mismatch on $dev: '$out' expected $BACKING_SIZE"
    wc=$(cat "/sys/block/$base/queue/write_cache" 2>/dev/null || true)
    [ "$wc" = "write back" ] || die "NBD queue write_cache on $dev is '$wc', expected 'write back'"
    printf 'nbd_attach device=%s port=%s size=%s write_cache=%s kernel_pid=%s\n' \
        "$dev" "$port" "$out" "$wc" "$(cat "/sys/block/$base/pid" 2>/dev/null || true)" >> "$EVID/probe.txt"
}

wait_nbd_device_free() {
    local dev=$1 base i=0 pid
    base=$(basename "$dev")
    while [ "$i" -lt 600 ]; do
        pid=$(cat "/sys/block/$base/pid" 2>/dev/null || true)
        [ -z "$pid" ] && return 0
        sleep 0.05
        i=$((i + 1))
    done
    return 1
}

nbd_disconnect_clean() {
    local dev=$1 pid=$2 stats=$3 log=$4 i=0
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        timeout 10 nbd-client -d "$dev" >>"$log" 2>&1 || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
            sleep 0.05
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -USR1 "$pid" 2>/dev/null || true
            i=0
            while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do
                sleep 0.05
                i=$((i + 1))
            done
        fi
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
            die "NBD server $pid did not exit on disconnect"
        fi
        wait "$pid" 2>/dev/null || true
    fi
    [ -f "$stats" ] || die "missing NBD stats after disconnect: $stats"
    wait_nbd_device_free "$dev" || die "NBD device $dev still busy after disconnect"
}

read_status() {
    local file=$1
    if [ -f "$file" ]; then
        awk 'NR==1 {print $1+0, $2+0}' "$file"
    else
        printf '0 0\n'
    fi
}

wait_pending() {
    local status=$1 min_bytes=$2 min_entries=$3 watch_pid=$4 deadline now pb pe
    deadline=$(( $(date +%s) + 30 ))
    while :; do
        pb=0
        pe=0
        read -r pb pe <<< "$(read_status "$status")"
        if [ "$pb" -ge "$min_bytes" ] && [ "$pe" -ge "$min_entries" ]; then
            return 0
        fi
        if [ -n "$watch_pid" ] && ! kill -0 "$watch_pid" 2>/dev/null; then
            return 1
        fi
        now=$(date +%s)
        if [ "$now" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.05
    done
}

freeze_and_powercut() {
    local label=$1 status=$2 min_pending_bytes=$3 min_pending_entries=$4
    local pb pe srv_pid nbd_pid client kill_i stuck_pid
    srv_pid=$SRV_PID
    nbd_pid=$NBD_PID
    # Freeze the NBD cache first so no in-flight FLUSH can drain pending
    # writes, then freeze the guest process group and workload clients.
    if [ -n "$nbd_pid" ] && kill -0 "$nbd_pid" 2>/dev/null; then
        kill -STOP "$nbd_pid" 2>/dev/null || true
    fi
    if [ -n "$srv_pid" ]; then
        kill -STOP -- "-$srv_pid" 2>/dev/null || true
    fi
    for client in $CLIENT_PIDS; do
        kill -STOP -- "-$client" 2>/dev/null || true
        kill -STOP "$client" 2>/dev/null || true
    done
    sleep 0.1
    read -r pb pe <<< "$(read_status "$status")"
    printf '%s frozen_pending_bytes=%s frozen_pending_entries=%s\n' "$label" "$pb" "$pe" >> "$EVID/probe.txt"
    if [ "$pb" -lt "$min_pending_bytes" ] || [ "$pe" -lt "$min_pending_entries" ]; then
        die "$CUR_NAME: pending writes drained before freeze (bytes=$pb entries=$pe, need bytes>=$min_pending_bytes entries>=$min_pending_entries)"
    fi
    kill -USR2 "$nbd_pid" 2>/dev/null || true
    kill -CONT "$nbd_pid" 2>/dev/null || true
    kill_i=0
    while kill -0 "$nbd_pid" 2>/dev/null && [ "$kill_i" -lt 200 ]; do
        sleep 0.05
        kill_i=$((kill_i + 1))
    done
    if kill -0 "$nbd_pid" 2>/dev/null; then
        kill -KILL "$nbd_pid" 2>/dev/null || true
        die "$CUR_NAME: NBD server did not exit after SIGUSR2 power cut"
    fi
    wait "$nbd_pid" 2>/dev/null || true
    NBD_PID=""
    for client in $CLIENT_PIDS; do
        kill -KILL -- "-$client" 2>/dev/null || true
        kill -KILL "$client" 2>/dev/null || true
        wait "$client" 2>/dev/null || true
    done
    CLIENT_PIDS=""
    if [ -n "$srv_pid" ]; then
        kill -KILL -- "-$srv_pid" 2>/dev/null || true
        kill_i=0
        while kill -0 -- "-$srv_pid" 2>/dev/null && [ "$kill_i" -lt 100 ]; do
            sleep 0.05
            kill_i=$((kill_i + 1))
        done
        if kill -0 -- "-$srv_pid" 2>/dev/null; then
            die "$CUR_NAME: pgrust process group survived SIGKILL after power cut"
        fi
        wait "$srv_pid" 2>/dev/null || true
    fi
    SRV_PID=""
    umount -l "$MNT_A" 2>/dev/null || true
    # Kernel NBD can take seconds to drop the pid after the server socket
    # closes on a crashed connection; retry disconnect until it frees.
    kill_i=0
    while [ "$kill_i" -lt 40 ]; do
        if [ -z "$(cat "/sys/block/$(basename "$DEV_A")/pid" 2>/dev/null || true)" ]; then
            break
        fi
        timeout 5 nbd-client -d "$DEV_A" >>"$LOGS/$CUR_NAME-nbd-detach.log" 2>&1 || true
        kill_i=$((kill_i + 1))
        sleep 0.25
    done
    if ! wait_nbd_device_free "$DEV_A"; then
        stuck_pid=$(cat "/sys/block/$(basename "$DEV_A")/pid" 2>/dev/null || true)
        printf '%s crashed_device_not_freed device=%s pid=%s\n' "$label" "$DEV_A" "$stuck_pid" >> "$EVID/probe.txt"
        if [ -n "$ONLY_SCENARIO" ]; then
            # Single-scenario run: the crashed device is never reused in
            # this invocation (recovery uses DEV_B, container teardown
            # frees DEV_A). Record honestly and continue; a multi-scenario
            # run must fail here because reattaching a stuck device only
            # fake-handshakes (0 reads/writes on the new server).
            info "$CUR_NAME: $DEV_A not freed after power cut (pid=$stuck_pid); continuing single-scenario run, device unused until container teardown"
        else
            die "$CUR_NAME: $DEV_A still busy after power-cut detach (pid=$stuck_pid); use --only per scenario in a fresh container on kernels that do not free crashed mounted NBD devices"
        fi
    fi
    printf '%s powercut_detach_retries=%s\n' "$label" "$kill_i" >> "$EVID/probe.txt"
}

start_recovered_boot() {
    local label=$1
    cp "$BACKING_A" "$BACKING_B" || die "$label: cannot copy crashed backing image"
    chmod 600 "$BACKING_B"
    : > "$READY_B"
    start_nbd_server "$BACKING_B" drop "$READY_B" "$STATS_B" "$STATUS_B" "$LOGS/$CUR_NAME-nbd-b.log"
    NBD_B_PID=$NBD_PID
    NBD_PID=""
    nbd_connect "$READY_B" "$DEV_B" "$LOGS/$CUR_NAME-nbd-b.log"
    timeout 30 mount -t ext4 "$DEV_B" "$MNT_B" >>"$LOGS/$CUR_NAME-mount-b.log" 2>&1 || {
        cat "$LOGS/$CUR_NAME-mount-b.log" >&2 || true
        die "$label: ext4 mount of crashed image failed"
    }
    chown postgres:postgres "$MNT_B"
    if [ -s "$LOGS/$CUR_NAME-mount-b.log" ]; then
        cp "$LOGS/$CUR_NAME-mount-b.log" "$EVID/$CUR_NAME-mount-b.log"
    fi
    start_pgrust "$DATA_B" "$SOCK_B" "$PORT" "$LOGS/$CUR_NAME-recover-server.log" "$label recovery"
}

unmount_and_fsck_recovered() {
    local label=$1 rc=0 out="$EVID/$CUR_NAME-e2fsck.txt"
    umount "$MNT_B" || die "$label: clean ext4 unmount failed"
    set +e
    e2fsck -fn "$DEV_B" >"$out" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        cat "$out" >&2 || true
        die "$label: e2fsck -fn reported errors (rc=$rc)"
    fi
    copy_recovered_logs "$label"
}

copy_recovered_logs() {
    local label=$1
    printf 'e2fsck_rc=0 %s\n' "$label" >> "$EVID/probe.txt"
}

check_offline_checksums() {
    local label=$1 data="$DATA_B" out="$EVID/$CUR_NAME-checksums.out"
    local err="$EVID/$CUR_NAME-checksums.err"
    local seg_record="$EVID/$CUR_NAME-wal-segments.txt"
    local neg_out="$EVID/$CUR_NAME-checksums-corrupt-wal.out"
    local neg_err="$EVID/$CUR_NAME-checksums-corrupt-wal.err"
    local before after rc=0 expected_zero corrupt_seg corrupt_dir neg_rc=0
    # Inventory every WAL segment (name/size/sha256/classification) in
    # evidence WITHOUT modifying pg_wal. Trailing all-zero future segments
    # are retained in place; the fixed pg_checksums (W194) must skip them
    # with a diagnostic and "Columnar WAL zero segments skipped: N" count.
    # The W192 delete-the-zero-segment workaround is intentionally gone.
    expected_zero=$(python3 - "$data/pg_wal" "$seg_record" <<'PY'
import hashlib, os, sys
waldir, record = sys.argv[1], sys.argv[2]
def key(name):
    try:
        return (int(name[0:8], 16), int(name[8:16], 16), int(name[16:24], 16))
    except Exception:
        return None
segs = []
for name in sorted(os.listdir(waldir)):
    if len(name) != 24 or key(name) is None:
        continue
    path = os.path.join(waldir, name)
    if not os.path.isfile(path):
        continue
    h = hashlib.sha256()
    allzero = True
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
            if allzero and chunk.strip(b"\0"):
                allzero = False
    segs.append((key(name), name, os.path.getsize(path), h.hexdigest(), allzero))
last_nonzero = {}
for k, _, _, _, allzero in segs:
    if not allzero:
        tli = k[0]
        if tli not in last_nonzero or k > last_nonzero[tli]:
            last_nonzero[tli] = k
skipped = []
lines = []
for k, name, size, digest, allzero in segs:
    kind = "mixed_or_nonzero"
    if allzero:
        tli = k[0]
        if tli in last_nonzero:
            if k > last_nonzero[tli]:
                kind = "all_zero_trailing_future"
                skipped.append(name)
            else:
                kind = "all_zero_before_initialized_gap"
        else:
            kind = "all_zero_only_timeline_future"
            skipped.append(name)
    lines.append("%s size=%d sha256=%s %s\n" % (name, size, digest, kind))
with open(record, "w") as fh:
    fh.writelines(lines)
    fh.write("expected_zero_segments_skipped=%d\n" % len(skipped))
    fh.write("retained_wal_segments=%d\n" % len(segs))
print(len(skipped))
PY
)
    before=$(hash_tree "$data")
    set +e
    "$PG_CHECKSUMS" --check --wal-dir "$data/pg_wal" -D "$data" >"$out" 2>"$err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        cat "$out" "$err" >&2 || true
        die "$label: offline pg_checksums --check --wal-dir failed (rc=$rc)"
    fi
    if ! python3 - "$out" "$err" "$seg_record" "$expected_zero" "$data/pg_wal" "$label" <<'PY'
import os, sys
out_path, err_path, seg_record, expected_s, waldir, label = sys.argv[1:]
expected = int(expected_s)
out_lines = open(out_path).read().splitlines()
err_lines = open(err_path).read().splitlines()
def fail(msg):
    sys.stderr.write("%s: %s\n" % (label, msg))
    sys.stderr.write("--- pg_checksums stdout ---\n%s\n" % "\n".join(out_lines))
    sys.stderr.write("--- pg_checksums stderr ---\n%s\n" % "\n".join(err_lines))
    raise SystemExit(1)
for needle in (
    "Bad checksums:  0",
    "Bad columnar files: 0",
    "Bad columnar WAL generations: 0",
):
    if needle not in out_lines:
        fail("missing expected summary line %r" % needle)
expected_segs = []
for line in open(seg_record).read().splitlines():
    parts = line.split()
    if len(parts) == 4 and parts[3] in (
        "all_zero_trailing_future",
        "all_zero_only_timeline_future",
    ):
        expected_segs.append(parts[0])
if len(expected_segs) != expected:
    fail("zero-segment inventory mismatch: expected=%d recorded=%r" % (expected, expected_segs))
zero_summary = [
    line for line in out_lines if line.startswith("Columnar WAL zero segments skipped:")
]
if expected > 0:
    want = "Columnar WAL zero segments skipped: %d" % expected
    if zero_summary != [want]:
        fail("expected zero-segment summary %r, got %r" % (want, zero_summary))
    expected_lines = []
    for name in expected_segs:
        tli = int(name[0:8], 16)
        seg = int(name[16:24], 16)
        path = os.path.join(waldir, name)
        expected_lines.append(
            'pg_checksums: skipped all-zero WAL segment "%s" (timeline %d, segment %d): '
            "future/uninitialized segment with no WAL records" % (path, tli, seg)
        )
    seen_lines = sorted(line for line in err_lines if line)
    if seen_lines != sorted(expected_lines):
        fail(
            "zero-skip diagnostics mismatch: seen=%r expected=%r"
            % (seen_lines, sorted(expected_lines))
        )
else:
    if zero_summary:
        fail("unexpected zero-segment summary without zero segments: %r" % zero_summary)
    if [line for line in err_lines if line]:
        fail("unexpected pg_checksums stderr without zero segments")
PY
    then
        die "$label: pg_checksums WAL zero-segment/diagnostic assertions failed"
    fi
    after=$(hash_tree "$data")
    [ "$before" = "$after" ] || die "$label: pg_checksums --check modified PGDATA"

    # Read-only negative control: corrupt a copy of one initialized WAL
    # segment's first magic byte; discovery must fail closed.
    corrupt_seg=$(awk 'NF == 4 && $4 == "mixed_or_nonzero" {print $1; exit}' "$seg_record")
    [ -n "$corrupt_seg" ] || die "$label: no initialized WAL segment for corrupt-WAL negative control"
    corrupt_dir="$RUN_DIR/$CUR_NAME-corrupt-wal"
    rm -rf "$corrupt_dir"
    mkdir -p "$corrupt_dir"
    cp "$data/pg_wal/$corrupt_seg" "$corrupt_dir/$corrupt_seg"
    printf '\252' | dd of="$corrupt_dir/$corrupt_seg" bs=1 seek=0 conv=notrunc status=none
    set +e
    "$PG_CHECKSUMS" --check --wal-dir "$corrupt_dir" -D "$data" >"$neg_out" 2>"$neg_err"
    neg_rc=$?
    set -e
    rm -rf "$corrupt_dir"
    if [ "$neg_rc" -eq 0 ]; then
        cat "$neg_out" "$neg_err" >&2 || true
        die "$label: corrupt WAL negative control unexpectedly passed (rc=0)"
    fi
    if ! grep -q 'invalid WAL page magic' "$neg_err"; then
        cat "$neg_out" "$neg_err" >&2 || true
        die "$label: corrupt WAL negative control failed without invalid WAL page magic (rc=$neg_rc)"
    fi
    after=$(hash_tree "$data")
    [ "$before" = "$after" ] || die "$label: corrupt WAL negative control modified PGDATA"
    printf '%s pg_checksums_zero_wal_segments_skipped=%s corrupt_wal_negative_rc=%s\n' \
        "$label" "$expected_zero" "$neg_rc" >> "$EVID/probe.txt"
    CHECKSUMS_ZERO_WAL_SKIPPED=$expected_zero
}

stop_servers_best_effort() {
    local pid
    for pid in ${NBD_PID:-} ${NBD_B_PID:-}; do
        if [ -n "$pid" ]; then
            kill -CONT "$pid" 2>/dev/null || true
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    NBD_PID=""
    NBD_B_PID=""
}

cleanup_root() {
    local rc=$?
    trap - EXIT HUP INT TERM
    if [ -n "${SRV_PID:-}" ]; then
        kill -CONT -- "-$SRV_PID" 2>/dev/null || true
        kill -KILL -- "-$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    for pid in ${CLIENT_PIDS:-}; do
        kill -CONT -- "-$pid" 2>/dev/null || true
        kill -CONT "$pid" 2>/dev/null || true
        kill -KILL -- "-$pid" 2>/dev/null || true
        kill -KILL "$pid" 2>/dev/null || true
    done
    stop_servers_best_effort
    if [ -n "${MNT_A:-}" ]; then
        umount -l "$MNT_A" 2>/dev/null || true
    fi
    if [ -n "${MNT_B:-}" ]; then
        umount -l "$MNT_B" 2>/dev/null || true
    fi
    if [ -n "${MNT_A:-}" ] || [ -n "${MNT_B:-}" ]; then
        timeout 5 nbd-client -d "$DEV_A" >/dev/null 2>&1 || true
        timeout 5 nbd-client -d "$DEV_B" >/dev/null 2>&1 || true
    fi
    if [ -n "${EVID:-}" ] && [ -d "$EVID" ]; then
        : > "$EVID/cleanup.txt.tmp" 2>/dev/null || true
        rm -f "$EVID/cleanup.txt.tmp" 2>/dev/null || true
    fi
    if [ -n "${EVID:-}" ] && [ -d "$EVID" ] && [ -n "${LOGS:-}" ] && [ -d "$LOGS" ]; then
        copy_logs_to_evidence 2>/dev/null || true
    fi
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            info "kept run directory: $RUN_DIR"
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    rmdir "${MNT_A:-}" "${MNT_B:-}" 2>/dev/null || true
    exit "$rc"
}

copy_logs_to_evidence() {
    local f
    for f in "$LOGS"/*; do
        [ -f "$f" ] || continue
        cp "$f" "$EVID/$(basename "$f")" 2>/dev/null || true
    done
}

# --- Scenario setup helpers -------------------------------------------------

record_probe() {
    local targets kvm dm nbd_nodes
    if [ -s "$EVID/probe.txt" ]; then
        return 0
    fi
    {
        printf 'date_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'kernel=%s\n' "$(uname -srmo)"
        printf 'nbd_client=%s\n' "$(nbd-client --version 2>&1 | head -n 1)"
        printf 'python3=%s\n' "$(python3 --version 2>&1)"
        printf 'pg_checksums_version=%s\n' "$PG_CHECKSUMS_VERSION"
        printf 'pg_checksums_sha256=%s\n' "$PG_CHECKSUMS_SHA256"
        printf 'pgrust_version=%s\n' "$PGRUST_VERSION"
        printf 'kernel_cmdline_nbd=%s\n' "$(tr ' ' '\n' < /proc/cmdline | grep '^nbd\.' | tr '\n' ' ')"
    } >> "$EVID/probe.txt"
    dm=$(dmsetup targets 2>&1 || true)
    targets=$(awk '/^(striped|linear|error|flakey|delay) / {printf "%s=%s ", $1, $2}' <<< "$dm")
    kvm=$(grep -cE 'vmx|svm' /proc/cpuinfo 2>/dev/null || true)
    nbd_nodes=$(find /dev -maxdepth 1 -name 'nbd*' -print 2>/dev/null | tr '\n' ' ' || true)
    {
        printf 'dm_targets=%s\n' "${targets:-unknown}"
        printf 'dmsetup_targets_raw_begin\n%s\ndmsetup_targets_raw_end\n' "$dm"
        if [ -e /dev/kvm ]; then
            printf 'dev_kvm=present\n'
        else
            printf 'dev_kvm=absent\n'
        fi
        printf 'cpu_virtualization_flags=%s\n' "${kvm:-0}"
        printf 'nbd_device_nodes=%s\n' "${nbd_nodes:-none}"
        printf 'dev_ublk_control=%s\n' "$([ -e /dev/ublk-control ] && printf present || printf absent)"
        printf 'model=userspace_nbd_volatile_write_cache_ack_then_flush_drop_reorder_tear; physical_power_loss=false; host_power_cut=false; vm_reset=false\n'
        printf 'backing_size=%s\n' "$BACKING_SIZE"
    } >> "$EVID/probe.txt"
}

begin_scenario() {
    local name=$1 mode=$2
    CUR_NAME=$name
    CLIENT_PIDS=""
    SRV_PID=""
    NBD_PID=""
    NBD_B_PID=""
    BACKING_A="$RUN_DIR/$name-a.img"
    BACKING_B="$RUN_DIR/$name-b.img"
    STATS_A="$EVID/$name-nbd-a-stats.json"
    STATS_B="$EVID/$name-nbd-b-stats.json"
    STATUS_A="$RUN_DIR/$name-status-a"
    STATUS_B="$RUN_DIR/$name-status-b"
    READY_A="$RUN_DIR/$name-ready-a"
    READY_B="$RUN_DIR/$name-ready-b"
    SOCK_A="$RUN_DIR/$name-sock-a"
    SOCK_B="$RUN_DIR/$name-sock-b"
    MNT_A="$RUN_DIR/$name-mnt-a"
    MNT_B="$RUN_DIR/$name-mnt-b"
    mkdir -p "$MNT_A" "$MNT_B" "$SOCK_A" "$SOCK_B"
    chmod 755 "$RUN_DIR" "$MNT_A" "$MNT_B"
    record_probe
    truncate -s "$BACKING_SIZE" "$BACKING_A"
    chmod 600 "$BACKING_A"
    start_nbd_server "$BACKING_A" "$mode" "$READY_A" "$STATS_A" "$STATUS_A" "$LOGS/$name-nbd-a.log"
    nbd_connect "$READY_A" "$DEV_A" "$LOGS/$name-nbd-a.log"
    mkfs.ext4 -q -F -m 0 "$DEV_A" >"$LOGS/$name-mkfs.log" 2>&1 || die "$name: mkfs.ext4 failed"
    timeout 30 mount -t ext4 "$DEV_A" "$MNT_A" >>"$LOGS/$name-mount-a.log" 2>&1 || die "$name: ext4 mount failed"
    chown postgres:postgres "$MNT_A"
    DATA_A="$MNT_A/pgdata"
    DATA_B="$MNT_B/pgdata"
    pg_run "$PGRUST_INITDB" -D "$DATA_A" --no-locale --encoding UTF8 -U postgres -A trust \
        >"$LOGS/$name-initdb.log" 2>&1 || { tail -n 60 "$LOGS/$name-initdb.log" >&2; die "$name: initdb failed"; }
    start_pgrust "$DATA_A" "$SOCK_A" "$PORT" "$LOGS/$name-server-a.log" "$name primary"
}

start_client_bg() {
    local logfile=$1
    shift
    if [ -n "$PG_TZDIR" ]; then
        setsid runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PGRUST_TZDIR="$PG_TZDIR" PATH="$ARTIFACT_DIR:$PATH" RUST_MIN_STACK=33554432 \
            "$@" >"$logfile" 2>&1 &
    else
        setsid runuser -u postgres -- env PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share" \
            PATH="$ARTIFACT_DIR:$PATH" RUST_MIN_STACK=33554432 \
            "$@" >"$logfile" 2>&1 &
    fi
    BG_PID=$!
    CLIENT_PIDS="$CLIENT_PIDS $BG_PID"
}

setup_base_schema() {
    local with_heap=$1
    sql_run postgres -c "CREATE DATABASE d;" >/dev/null
    sql_run d -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
    sql_run d -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
    sql_run d -c "CREATE TABLE t (id bigint, v text) USING pgrcolumnar;" >/dev/null
    sql_run d -c "CREATE TABLE h (id bigint, v text);" >/dev/null
    sql_run d -c "INSERT INTO t VALUES (1,'base1'),(2,'base2'); SELECT pgrc_flush('t');" >/dev/null
    if [ "$with_heap" = "yes" ]; then
        sql_run d -c "INSERT INTO h VALUES (1,'heap1'),(2,'heap2'); CHECKPOINT;" >/dev/null
    else
        sql_run d -c "CHECKPOINT;" >/dev/null
    fi
}

start_uncommitted_publish() {
    local name=$1 loop_flush=${2:-0}
    local sql="$LOGS/$name-uncommitted.sql"
    local log="$LOGS/$name-uncommitted-client.log"
    if [ "$loop_flush" = "1" ]; then
        # Reorder scenario: acked commits FLUSH the whole device, draining
        # publish pending writes. Keep regenerating pending writes with
        # repeated uncommitted flushes so pending writes coexist with
        # acknowledged commits at the freeze moment.
        cat > "$sql" <<'EOSQL'
BEGIN;
INSERT INTO t SELECT g, repeat(md5(g::text), 40) FROM generate_series(9000, 10500) g;
DO $$
BEGIN
  FOR i IN 1..500 LOOP
    PERFORM pgrc_flush('t');
    PERFORM pg_sleep(0.1);
  END LOOP;
END $$;
COMMIT;
EOSQL
    else
        cat > "$sql" <<'EOSQL'
BEGIN;
INSERT INTO t SELECT g, repeat(md5(g::text), 40) FROM generate_series(9000, 10500) g;
SELECT pgrc_flush('t');
SELECT pg_sleep(60);
COMMIT;
EOSQL
    fi
    chown postgres:postgres "$sql"
    start_client_bg "$log" "$PGRUST_PSQL" -X -q -w -v ON_ERROR_STOP=1 \
        -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d d -f "$sql"
    UNCOMMITTED_PID=$BG_PID
}

verify_recovered_baseline() {
    local label=$1 t_counts h_counts uncommitted
    t_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    h_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')
    uncommitted=$(sql_at d -c "SELECT count(*) FROM t WHERE id=9001;" | tr -d '[:space:]')
    [ "$t_counts" = "2:3" ] || die "$label: recovered t=$t_counts expected 2:3"
    [ "$h_counts" = "2:3" ] || die "$label: recovered h=$h_counts expected 2:3"
    [ "$uncommitted" = "0" ] || die "$label: uncommitted row 9001 visible after recovery"
}

finish_common_recovery() {
    local label=$1 rel=$2 tdir_b
    sql_run d -c "INSERT INTO t VALUES (3,'after-recovery'); SELECT pgrc_flush('t');" >/dev/null
    t_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    [ "$t_counts" = "3:6" ] || die "$label: retry publish rows mismatch: $t_counts (expected 3:6)"
    stop_pgrust_clean
    tdir_b=$(path_for_rel "$DATA_B" "$rel")
    assert_walgen "$tdir_b" "$label recovered"
    cp "$tdir_b/WALGEN" "$EVID/$CUR_NAME-WALGEN-after-recovery.txt"
    check_offline_checksums "$label"
    case "$label" in
        drop) DROP_ZERO_WAL_SKIPPED=$CHECKSUMS_ZERO_WAL_SKIPPED ;;
        tear) TEAR_ZERO_WAL_SKIPPED=$CHECKSUMS_ZERO_WAL_SKIPPED ;;
        reorder) REORDER_ZERO_WAL_SKIPPED=$CHECKSUMS_ZERO_WAL_SKIPPED ;;
    esac
    unmount_and_fsck_recovered "$label"
    nbd_disconnect_clean "$DEV_B" "$NBD_B_PID" "$STATS_B" "$LOGS/$CUR_NAME-nbd-b.log"
    NBD_B_PID=""
    assert_stats_file "$STATS_B" "$label recovered NBD"
}

cleanup_scenario() {
    local name=$1
    SRV_PID=""
    NBD_PID=""
    NBD_B_PID=""
    CLIENT_PIDS=""
    umount -l "$MNT_A" 2>/dev/null || true
    umount -l "$MNT_B" 2>/dev/null || true
    timeout 5 nbd-client -d "$DEV_A" >/dev/null 2>&1 || true
    timeout 5 nbd-client -d "$DEV_B" >/dev/null 2>&1 || true
    wait_nbd_device_free "$DEV_A" || true
    wait_nbd_device_free "$DEV_B" || true
    rmdir "$MNT_A" "$MNT_B" 2>/dev/null || true
    rm -f "$BACKING_A" "$BACKING_B"
    copy_logs_to_evidence
    info "scenario $name complete"
}

# --- Scenarios --------------------------------------------------------------

run_scenario_drop_uncommitted() {
    begin_scenario powercut-drop-uncommitted drop
    record_probe
    pass_step "probe-prereqs" "kernel NBD attach on $DEV_A (blockdev size=$BACKING_SIZE, queue write_cache=write back, FLUSH+FUA advertised; handshake=go checked in crash stats), ext4 mount/initdb/pgrust startup; dm targets and /dev/kvm recorded; userspace NBD volatile-cache power-cut model (not physical/VM power loss)"

    setup_base_schema yes
    local rel tdir t_counts h_counts
    rel=$(relpath_of d t)
    tdir=$(path_for_rel "$DATA_A" "$rel")
    assert_walgen "$tdir" "drop base"
    cp "$tdir/WALGEN" "$EVID/powercut-drop-WALGEN-before.txt"
    t_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    h_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')
    [ "$t_counts:$h_counts" = "2:3:2:3" ] || die "drop: baseline mismatch t=$t_counts h=$h_counts"
    sql_run d -c "CHECKPOINT;" >/dev/null

    start_uncommitted_publish powercut-drop-uncommitted
    if ! wait_pending "$STATUS_A" 262144 1 "$UNCOMMITTED_PID"; then
        cat "$LOGS/powercut-drop-uncommitted-uncommitted-client.log" >&2 || true
        die "drop: pending unflushed writes did not reach threshold"
    fi
    freeze_and_powercut "drop" "$STATUS_A" 262144 1
    assert_stats_file "$STATS_A" "drop crash"
    [ "$(json_str "$STATS_A" handshake)" = "go" ] || die "drop: NBD handshake was not NBD_OPT_GO"
    require_json_eq "$STATS_A" crash_mode "drop"
    require_json_eq "$STATS_A" exit_reason "crash"
    require_json_gt "$STATS_A" pending_bytes_at_crash 0
    DROP_PENDING=$LAST_JSON
    require_json_gt "$STATS_A" dropped_bytes_on_crash 0
    DROP_DROPPED=$LAST_JSON
    require_json_eq "$STATS_A" torn_bytes 0
    require_json_eq "$STATS_A" reordered_writes_on_crash 0
    require_json_gt "$STATS_A" flush 0
    DROP_FLUSH=$LAST_JSON
    require_json_gt "$STATS_A" fua 0

    start_recovered_boot "drop recovery"
    verify_recovered_baseline "drop"
    finish_common_recovery "drop" "$rel"
    pass_step "powercut-drop-uncommitted" "frozen NBD power cut (drop) discarded pending=${DROP_PENDING}B (dropped=${DROP_DROPPED}B; flush=$DROP_FLUSH, dropped bytes>0); ext4 journal mount recovered, committed t=$t_counts h=$h_counts survived, uncommitted 9001 absent; retry publish+clean restart+WALGEN/CURRENT agreement; offline pg_checksums --check --wal-dir passed read-only on retained pg_wal (zero WAL segments skipped=${DROP_ZERO_WAL_SKIPPED}, corrupt-WAL negative rejected); e2fsck -fn clean"
    cleanup_scenario powercut-drop-uncommitted
}

run_scenario_torn_uncommitted() {
    begin_scenario powercut-torn-reorder-uncommitted tear
    record_probe
    setup_base_schema yes
    local rel tdir t_counts h_counts
    rel=$(relpath_of d t)
    tdir=$(path_for_rel "$DATA_A" "$rel")
    assert_walgen "$tdir" "tear base"
    cp "$tdir/WALGEN" "$EVID/powercut-tear-WALGEN-before.txt"
    t_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    h_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')
    [ "$t_counts:$h_counts" = "2:3:2:3" ] || die "tear: baseline mismatch t=$t_counts h=$h_counts"
    sql_run d -c "CHECKPOINT;" >/dev/null

    start_uncommitted_publish powercut-torn-reorder-uncommitted
    if ! wait_pending "$STATUS_A" 262144 1 "$UNCOMMITTED_PID"; then
        cat "$LOGS/powercut-torn-reorder-uncommitted-uncommitted-client.log" >&2 || true
        die "tear: pending unflushed writes did not reach threshold"
    fi
    freeze_and_powercut "tear" "$STATUS_A" 262144 1
    assert_stats_file "$STATS_A" "tear crash"
    require_json_eq "$STATS_A" crash_mode "tear"
    require_json_eq "$STATS_A" exit_reason "crash"
    require_json_gt "$STATS_A" pending_bytes_at_crash 0
    TEAR_PENDING=$LAST_JSON
    require_json_gt "$STATS_A" torn_bytes 0
    TEAR_TORN=$LAST_JSON
    require_json_gt "$STATS_A" torn_writes 0
    require_json_gt "$STATS_A" persisted_bytes_on_crash 0
    TEAR_PERSISTED=$LAST_JSON

    start_recovered_boot "tear recovery"
    verify_recovered_baseline "tear"
    finish_common_recovery "tear" "$rel"
    pass_step "powercut-torn-reorder-uncommitted" "frozen NBD power cut (tear: reverse-order pending writes + last 4KiB page torn, 3072B dropped; pending=${TEAR_PENDING}B torn=${TEAR_TORN}B persisted=${TEAR_PERSISTED}B); ext4 mount recovered, committed t=$t_counts h=$h_counts survived, uncommitted 9001 absent; retry publish+WALGEN/CURRENT agreement; offline pg_checksums --check --wal-dir read-only passed on retained pg_wal (zero WAL segments skipped=${TEAR_ZERO_WAL_SKIPPED}, corrupt-WAL negative rejected); e2fsck -fn clean"
    cleanup_scenario powercut-torn-reorder-uncommitted
}

run_scenario_acked_reorder() {
    begin_scenario powercut-acked-commits-reorder reorder
    record_probe
    setup_base_schema no
    local rel tdir
    rel=$(relpath_of d t)
    tdir=$(path_for_rel "$DATA_A" "$rel")
    assert_walgen "$tdir" "reorder base"
    cp "$tdir/WALGEN" "$EVID/powercut-reorder-WALGEN-before.txt"

    start_uncommitted_publish powercut-acked-commits-reorder 1
    local ack_sql="$LOGS/powercut-acked-commits-reorder-acked.sql"
    local ack_log="$LOGS/powercut-acked-commits-reorder-acked-client.log"
    local i=1
    while [ "$i" -le 2000 ]; do
        printf 'INSERT INTO h VALUES (%s, repeat(md5(%s), 20));\n' "$i" "'$i'"
        printf '\\echo ACK %s\n' "$i"
        printf 'SELECT pg_sleep(0.02);\n'
        i=$((i + 1))
    done > "$ack_sql"
    chown postgres:postgres "$ack_sql"
    local stdbuf_cmd=""
    if command -v stdbuf >/dev/null 2>&1; then
        stdbuf_cmd="stdbuf"
    fi
    if [ -n "$stdbuf_cmd" ]; then
        start_client_bg "$ack_log" stdbuf -oL -eL "$PGRUST_PSQL" -X -q -A -t -w -v ON_ERROR_STOP=1 \
            -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d d -f "$ack_sql"
    else
        start_client_bg "$ack_log" "$PGRUST_PSQL" -X -q -A -t -w -v ON_ERROR_STOP=1 \
            -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d d -f "$ack_sql"
    fi
    local ack_pid=$BG_PID
    # Wait until acknowledged commits are flowing and >=2 unflushed pending
    # writes exist (from the concurrent uncommitted publish).
    local deadline max_ack pb pe
    deadline=$(( $(date +%s) + 30 ))
    while :; do
        max_ack=$(awk '$1=="ACK" && $2 ~ /^[0-9]+$/ {m=$2} END {print m+0}' "$ack_log" 2>/dev/null || true)
        pb=0
        pe=0
        read -r pb pe <<< "$(read_status "$STATUS_A")"
        pb=${pb:-0}
        pe=${pe:-0}
        if [ "${max_ack:-0}" -ge 10 ] && [ "$pb" -ge 65536 ] && [ "$pe" -ge 2 ]; then
            break
        fi
        if ! kill -0 "$ack_pid" 2>/dev/null; then
            tail -n 20 "$ack_log" >&2 || true
            die "reorder: acked-commit workload exited early (max_ack=${max_ack:-0} pending=$pb entries=$pe)"
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            tail -n 20 "$ack_log" >&2 || true
            die "reorder: timed out waiting for acked commits + pending writes (max_ack=${max_ack:-0} pending=$pb entries=$pe)"
        fi
        sleep 0.05
    done
    max_ack=$(awk '$1=="ACK" && $2 ~ /^[0-9]+$/ {m=$2} END {print m+0}' "$ack_log" 2>/dev/null || true)
    [ "${max_ack:-0}" -ge 10 ] || die "reorder: fewer than 10 acknowledged commits: ${max_ack:-0}"
    cp "$ack_log" "$EVID/powercut-reorder-acked-client-precut.log"
    freeze_and_powercut "reorder" "$STATUS_A" 65536 2
    assert_stats_file "$STATS_A" "reorder crash"
    require_json_eq "$STATS_A" crash_mode "reorder"
    require_json_eq "$STATS_A" exit_reason "crash"
    require_json_gt "$STATS_A" pending_bytes_at_crash 0
    REORDER_PENDING=$LAST_JSON
    require_json_gt "$STATS_A" pending_at_crash 1
    require_json_gt "$STATS_A" reordered_writes_on_crash 0
    REORDERED=$LAST_JSON
    require_json_gt "$STATS_A" persisted_bytes_on_crash 0
    REORDER_PERSISTED=$LAST_JSON
    require_json_eq "$STATS_A" dropped_bytes_on_crash 0

    start_recovered_boot "reorder recovery"
    local acked_count acked_sum bad_rows max_ack_k
    acked_count=$(sql_at d -c "SELECT count(*) FROM h WHERE id <= $max_ack;" | tr -d '[:space:]')
    acked_sum=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM h WHERE id <= $max_ack;" | tr -d '[:space:]')
    max_ack_k=$(( max_ack * (max_ack + 1) / 2 ))
    bad_rows=$(sql_at d -c "SELECT count(*) FROM h WHERE v <> repeat(md5(id::text), 20);" | tr -d '[:space:]')
    [ "$acked_count" = "$max_ack" ] || die "reorder: acknowledged rows lost: count=$acked_count expected $max_ack"
    [ "$acked_sum" = "$max_ack_k" ] || die "reorder: acknowledged row sum mismatch: $acked_sum expected $max_ack_k"
    [ "$bad_rows" = "0" ] || die "reorder: corrupted heap row content after recovery ($bad_rows bad rows)"
    local t_counts uncommitted
    t_counts=$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    uncommitted=$(sql_at d -c "SELECT count(*) FROM t WHERE id=9001;" | tr -d '[:space:]')
    [ "$t_counts" = "2:3" ] || die "reorder: baseline t=$t_counts expected 2:3"
    [ "$uncommitted" = "0" ] || die "reorder: uncommitted row 9001 visible after recovery"
    INFLIGHT_MAX_ACK=$max_ack
    finish_common_recovery "reorder" "$rel"
    pass_step "powercut-acked-commits-reorder" "frozen NBD power cut (reorder: pending=${REORDER_PENDING}B reversed across ${REORDERED} pending writes, persisted=${REORDER_PERSISTED}B); all $max_ack acknowledged commits survived (sum=$acked_sum), heap row data intact, uncommitted 9001 and baseline t=2:3 preserved; retry publish+WALGEN/CURRENT agreement; offline pg_checksums --check --wal-dir read-only passed on retained pg_wal (zero WAL segments skipped=${REORDER_ZERO_WAL_SKIPPED}, corrupt-WAL negative rejected); e2fsck -fn clean"
    cleanup_scenario powercut-acked-commits-reorder
}

# --- Main live entry --------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
    die "live drill requires root in a privileged Linux container (run with --check for offline validation)"
fi
if [ "$(uname -s)" != "Linux" ]; then
    die "live drill requires Linux (kernel NBD/device-mapper/ext4); use --check on other hosts"
fi
if ! id postgres >/dev/null 2>&1; then
    die "live drill requires a postgres user to run pgrust"
fi
for tool in nbd-client python3 mkfs.ext4 mount umount e2fsck blockdev runuser setsid stdbuf timeout truncate sha256sum od awk sed grep find sort xargs cp date dd; do
    command -v "$tool" >/dev/null 2>&1 || die "missing privileged tool: $tool"
done
[ -b "$DEV_A" ] || die "missing NBD block device: $DEV_A (privileged container with kernel nbd client required)"
[ -b "$DEV_B" ] || die "missing NBD block device: $DEV_B (privileged container with kernel nbd client required)"
for dev in "$DEV_A" "$DEV_B"; do
    base=$(basename "$dev")
    pid=$(cat "/sys/block/$base/pid" 2>/dev/null || true)
    if [ -n "$pid" ]; then
        die "$dev is already in use (kernel pid $pid); refusing to collide with another NBD user"
    fi
done
if ! command -v dmsetup >/dev/null 2>&1; then
    info "dmsetup not installed; dm targets recorded as unavailable (not needed by this NBD drill)"
fi

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-nbd-powerloss.XXXXXX") || die "cannot create run directory under $WORK_DIR"
chmod 755 "$RUN_DIR"
if [ -z "$EVIDENCE_DIR" ]; then
    EVIDENCE_DIR="$RUN_DIR/evidence"
    EVID="$EVIDENCE_DIR"
    mkdir -p "$EVID"
else
    mkdir -p "$EVIDENCE_DIR" || die "cannot create evidence dir $EVIDENCE_DIR"
    EVID="$EVIDENCE_DIR"
fi
chmod 755 "$EVID"
: > "$EVID/summary.txt"
: > "$EVID/probe.txt"
LOGS="$RUN_DIR/logs"
mkdir -p "$LOGS"
chmod 755 "$LOGS"
if [ -n "$JSON_REPORT" ]; then
    : > "$JSON_REPORT" || die "cannot create json report placeholder $JSON_REPORT"
fi
trap cleanup_root EXIT HUP INT TERM

info "artifact_dir=$ARTIFACT_DIR pgrust=$PGRUST_VERSION pg_checksums=$PG_CHECKSUMS"
log "starting userspace-NBD volatile-cache power-cut drill (modeled block-cache power cut; not physical/VM power loss)"

DROP_PENDING=0
DROP_DROPPED=0
DROP_FLUSH=0
DROP_ZERO_WAL_SKIPPED=0
TEAR_PENDING=0
TEAR_TORN=0
TEAR_PERSISTED=0
TEAR_ZERO_WAL_SKIPPED=0
REORDER_PENDING=0
REORDERED=0
REORDER_PERSISTED=0
REORDER_ZERO_WAL_SKIPPED=0
INFLIGHT_MAX_ACK=0

case "$ONLY_SCENARIO" in
    '') run_scenario_drop_uncommitted; run_scenario_torn_uncommitted; run_scenario_acked_reorder ;;
    powercut-drop-uncommitted) run_scenario_drop_uncommitted ;;
    powercut-torn-reorder-uncommitted) run_scenario_torn_uncommitted ;;
    powercut-acked-commits-reorder) run_scenario_acked_reorder ;;
esac

copy_logs_to_evidence
if [ -n "$JSON_REPORT" ]; then
    case "$ONLY_SCENARIO" in
        '') SCENARIOS_JSON='"probe-prereqs", "powercut-drop-uncommitted", "powercut-torn-reorder-uncommitted", "powercut-acked-commits-reorder"' ;;
        powercut-drop-uncommitted) SCENARIOS_JSON='"probe-prereqs", "powercut-drop-uncommitted"' ;;
        *) SCENARIOS_JSON="\"$ONLY_SCENARIO\"" ;;
    esac
    cat > "$JSON_REPORT" <<EOF
{
  "drill": "powerloss_nbd_drill",
  "status": "PASS",
  "production_supported": false,
  "experimental": true,
  "true_power_loss": false,
  "physical_power_loss": false,
  "userspace_nbd_volatile_cache_power_cut": true,
  "real_dropped_unflushed_block_writes": true,
  "real_reordered_unflushed_block_writes": true,
  "real_torn_block_writes": true,
  "vm_reset": false,
  "pass_stages": $PASS_STAGES,
  "single_scenario": $([ -n "$ONLY_SCENARIO" ] && printf 'true' || printf 'false'),
  "scenarios": [
    $SCENARIOS_JSON
  ],
  "faults": {
    "nbd_volatile_write_cache": true,
    "drop_unflushed_writes": true,
    "reorder_unflushed_writes": true,
    "torn_sector_writes": true,
    "ext4_crash_mount_recovery": true,
    "acked_commit_durability_check": true,
    "offline_pg_checksums_wal_dir": true,
    "offline_pg_checksums_zero_wal_segments_retained": true,
    "offline_pg_checksums_corrupt_wal_rejected": true,
    "e2fsck_clean": true,
    "physical_power_cut": false,
    "dm_flakey": false
  },
  "observed": {
    "drop_pending_bytes": $DROP_PENDING,
    "drop_dropped_bytes": $DROP_DROPPED,
    "drop_flush_count": $DROP_FLUSH,
    "drop_pg_checksums_zero_wal_segments_skipped": $DROP_ZERO_WAL_SKIPPED,
    "tear_pending_bytes": $TEAR_PENDING,
    "tear_torn_bytes": $TEAR_TORN,
    "tear_persisted_bytes": $TEAR_PERSISTED,
    "tear_pg_checksums_zero_wal_segments_skipped": $TEAR_ZERO_WAL_SKIPPED,
    "reorder_pending_bytes": $REORDER_PENDING,
    "reorder_reordered_writes": $REORDERED,
    "reorder_persisted_bytes": $REORDER_PERSISTED,
    "reorder_acked_commits_survived": $INFLIGHT_MAX_ACK,
    "reorder_pg_checksums_zero_wal_segments_skipped": $REORDER_ZERO_WAL_SKIPPED
  },
  "scope": "experimental kernel NBD device with userspace volatile-write-cache server (FLUSH/FUA honored; unflushed writes dropped/reordered/torn on simulated power cut), real ext4 crash mount, pgrust restart, acked-commit and offline checksum verification on retained pg_wal with W194 fixed pg_checksums (trailing all-zero future WAL segments skipped/diagnosed/counted, corrupt-WAL negative rejected); not hardware/VM power-loss evidence"
}
EOF
    if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$JSON_REPORT" >/dev/null 2>&1; then
        die "generated JSON report is invalid: $JSON_REPORT"
    fi
fi
printf 'POWERLOSS_NBD_DRILL_RESULT: PASS\n' >> "$EVID/summary.txt"
log "ALL NBD VOLATILE-CACHE POWER-CUT CHECKS PASSED (modeled block-cache power cut, not physical/VM power loss)"
exit 0
