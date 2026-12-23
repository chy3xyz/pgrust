#!/usr/bin/env bash
# shellcheck disable=SC2329
# filesystem_fault_drill.sh — disposable privileged-Docker drill for real ext4
# filesystem and device-mapper block-layer faults against pgrust columnar
# WAL/WALGEN/checkpoint durability.
#
# What this exercises (all disposable, loopback disk images + privileged
# device-mapper/loop/mount inside a throwaway Linux container; no host cluster
# or host package install is touched):
#   - probe-prereqs: record kernel and `dmsetup targets`; require dm-linear
#     and dm-error (real block EIO) and ext4 on loop+dm. This kernel's dm
#     exposes only striped/linear/error, so dm-flakey (drop_writes/torn
#     sectors) is recorded unavailable and NOT simulated/faked.
#   - enospc-publish: small loop ext4 filled near ENOSPC; a pgrcolumnar
#     publish fails with a real filesystem ENOSPC (SQL error, no row, old
#     WALGEN/CURRENT preserved, table directory unchanged); freeing space,
#     retry publish, clean restart, and offline `pg_checksums --check
#     --wal-dir` pass.
#   - enospc-repair: real ENOSPC during `pg_checksums --repair-walgen` on a
#     WALGEN-removed table: repair fails loud with exit 1, leaves no tmp and
#     changes no file; freeing space lets repair restore the exact stamp and
#     `--check`/server reload pass.
#   - block-eio-publish: real dm-error block-layer EIO while a columnar
#     publish runs (ext4 emergency-ro/PANIC): SQL fails loudly, old
#     WALGEN/CURRENT survive, failed row is absent after restoring dm-linear
#     + offline e2fsck + remount + restart; retry publish and checks pass.
#   - block-eio-checkpoint: real dm-error EIO during CHECKPOINT after an
#     acknowledged committed row: checkpointer PANIC/error, restore/remount,
#     committed rows survive, checkpoint retry and checks pass.
#   - crash-kill9-remount: an open transaction flushes an uncommitted
#     columnar generation, then the whole pgrust process group is SIGKILLed;
#     the block device is detached/re-attached and ext4 remounted, pgrust
#     restarts, committed rows survive, the uncommitted row is absent, and
#     WALGEN/CURRENT agree after recovery. Aborted publish WAL records remain
#     in WAL; offline `--check --wal-dir` ignores them as provably aborted
#     (counted in the summary) and passes, and `--repair-walgen` exits 0
#     as a no-op (WALGEN already valid) changing no files; a subsequent
#     committed publish advances the generation and `--check` still passes.
#
# Honesty boundary: these are real filesystem/block-device error returns,
# real ENOSPC, and real process SIGKILL + filesystem detach/remount on loop
# devices. They are NOT true power-loss or dropped/torn unflushed block
# writes: this kernel has no dm-flakey target and the host container is not
# power-cycled. True power-loss evidence needs a Linux host/VM with dm_mod
# targets flakey/delay and a controlled power-cut/VM snapshot harness.
#
# Options:
#   --artifact-dir DIR       pgrust artifact dir (postgres, initdb, psql,
#                            share/) (or ARTIFACT_DIR/ART; default /art).
#   --pg-checksums PATH      pgrust pg_checksums binary with --repair-walgen
#                            (or PG_CHECKSUMS; default ARTIFACT_DIR/pg_checksums).
#   --work-dir DIR           Existing writable parent for disposable run dir
#                            (or FS_FAULT_DRILL_WORK_DIR; default TMPDIR or /tmp).
#   --evidence-dir DIR       Keep logs/WALGEN snapshots/summaries here (created
#                            at runtime; not created by --check).
#   --json-report PATH       Write a PASS JSON summary (not created by --check).
#   --port PORT              Disposable port (default 55841; 5432 refused).
#   --timeout SEC            Server readiness timeout (default 90).
#   --keep                   Keep the disposable run directory on exit.
#   --check, --dry-run       Validate options/tools/artifact and print the plan;
#                            start no server, create no devices, write nothing.
#   -h, --help               Show this help.
#
# Live mode must run as root inside a privileged Linux container (it uses
# loop devices, device-mapper and mount, then drops to the postgres user for
# the pgrust server). Exit codes: 0 PASS (or --check), 1 failure, 2 usage.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

ARTIFACT_DIR=${ARTIFACT_DIR:-${ART:-/art}}
PG_CHECKSUMS=${PG_CHECKSUMS:-}
WORK_DIR=${FS_FAULT_DRILL_WORK_DIR:-${TMPDIR:-/tmp}}
EVIDENCE_DIR=${FS_FAULT_DRILL_EVIDENCE_DIR:-}
JSON_REPORT=${FS_FAULT_DRILL_JSON_REPORT:-}
PORT=${FS_FAULT_DRILL_PORT:-55841}
TIMEOUT=${FS_FAULT_DRILL_TIMEOUT:-90}
KEEP=0
CHECK_ONLY=0
ROLE=${FS_FAULT_DRILL_ROLE:-}

PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_PSQL=""
PGRUST_VERSION=""
PG_CHECKSUMS_VERSION=""

RUN_DIR=""
EVID=""
BLK_MNT=""
ENS_MNT=""
CTL=""
HELPER_LOG=""
PROBE_FILE=""
SRV_PID=""
CUR_SOCK=""
CUR_PORT=""
PASS_STAGES=0
FLAKEY_AVAILABLE="no"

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
    printf 'FILESYSTEM_FAULT_DRILL: %s\n' "$*"
}

pass_step() {
    local name=$1 detail=$2 line
    PASS_STAGES=$((PASS_STAGES + 1))
    line="PASS $name: $detail"
    printf 'FILESYSTEM_FAULT_DRILL: %s\n' "$line"
    printf '%s\n' "$line" >> "$EVID/summary.txt"
}

usage() {
    cat <<'EOF'
Usage: filesystem_fault_drill.sh [options]

Disposable privileged-Docker pgrust real ext4/dm block-layer fault drill.

Scenarios (experimental; not true power-loss):
  probe-prereqs          privileged loop + dm-linear/dm-error ext4; record
                         kernel/dm targets (dm-flakey absence is recorded,
                         never faked)
  enospc-publish         real ext4 ENOSPC during columnar publish: typed
                         failure, old WALGEN/CURRENT preserved, space freed,
                         retry publish/restart/checksums pass
  enospc-repair          real ext4 ENOSPC during pg_checksums --repair-walgen:
                         exit 1, no tmp/no file changes; free space restores
                         exact WALGEN, --check and reload pass
  block-eio-publish      real dm-error block EIO during columnar publish:
                         loud failure/PANIC, old WALGEN/CURRENT preserved,
                         e2fsck/remount/restart recovers committed rows,
                         failed row absent, retry/checksums pass
  block-eio-checkpoint   real dm-error block EIO during CHECKPOINT: loud
                         checkpointer error/PANIC, e2fsck/remount/restart keeps
                         acknowledged committed row, checkpoint retry passes
  crash-kill9-remount    SIGKILL whole pgrust process group during an open
                         transaction that published uncommitted columnar gen;
                         detach/reattach loop+dm and remount ext4; committed
                         rows survive, uncommitted row absent, WALGEN/CURRENT
                         agree; offline --check ignores provably aborted WAL
                         generation records and passes, repair is a no-op;
                         committed retry publish/check passes

Options:
  --artifact-dir DIR     pgrust artifact dir (or ARTIFACT_DIR/ART; default /art)
  --pg-checksums PATH    pgrust pg_checksums with --repair-walgen
  --work-dir DIR         Existing writable parent dir for disposable run dir
  --evidence-dir DIR     Keep logs/WALGEN snapshots/summaries here
  --json-report PATH     Write PASS JSON summary here (not created by --check)
  --port PORT            Disposable port (default 55841; 5432 refused)
  --timeout SEC          Server readiness timeout (default 90)
  --keep                 Keep disposable run directory
  --check, --dry-run     Validate tools/options/artifact and print plan;
                         start no server, create no devices, write nothing
  -h, --help             Show this help

Live mode requires root inside a privileged Linux container (loop + dm +
mount); pgrust then runs as the postgres user. Exit codes: 0 PASS/--check,
1 failure, 2 usage error.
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

if [ "$CHECK_ONLY" -eq 1 ]; then
    info "check OK"
    info "artifact_dir=$ARTIFACT_DIR pgrust=$PGRUST_VERSION"
    info "pg_checksums=$PG_CHECKSUMS ($PG_CHECKSUMS_VERSION)"
    info "port=$PORT timeout=$TIMEOUT work_dir=$WORK_DIR evidence_dir=${EVIDENCE_DIR:-<none>} json_report=${JSON_REPORT:-<none>}"
    info "scenarios: probe-prereqs enospc-publish enospc-repair block-eio-publish block-eio-checkpoint crash-kill9-remount"
    info "live_requires=root in privileged Linux container with dmsetup (linear+error targets) losetup mkfs.ext4 mount e2fsck and postgres user; dm-flakey optional/recorded; true power-loss not simulated"
    exit 0
fi

# --- Live helpers shared by root wrapper and postgres-user inner role --------

export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share"
if [ -d "$ARTIFACT_DIR/share/timezone" ]; then
    export PGRUST_TZDIR="$ARTIFACT_DIR/share/timezone"
fi
export PATH="$ARTIFACT_DIR:$PATH"
ulimit -s 65520 2>/dev/null || true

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
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" \
        -c "SELECT pg_relation_filepath('$table');" | tr -d '[:space:]'
}

path_for_rel() {
    local root=$1 rel=$2
    printf '%s/%s/pgrc_%s\n' "$root" "$(dirname "$rel")" "${rel##*/}"
}

sql_run() {
    local db=$1
    shift
    "$PGRUST_PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" "$@"
}

sql_at() {
    local db=$1
    shift
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -h "$CUR_SOCK" -p "$CUR_PORT" -U postgres -d "$db" "$@"
}

stop_server() {
    local sig=${1:-TERM} i=0
    if [ -n "${SRV_PID:-}" ]; then
        if kill -0 -- "-$SRV_PID" 2>/dev/null; then
            kill "-$sig" -- "-$SRV_PID" 2>/dev/null || true
            while kill -0 -- "-$SRV_PID" 2>/dev/null && [ "$i" -lt 200 ]; do
                sleep 0.1
                i=$((i + 1))
            done
            if kill -0 -- "-$SRV_PID" 2>/dev/null; then
                kill -KILL -- "-$SRV_PID" 2>/dev/null || true
            fi
        fi
        wait "$SRV_PID" 2>/dev/null || true
    fi
    SRV_PID=""
    if [ -n "${CUR_SOCK:-}" ] && [ -n "${CUR_PORT:-}" ]; then
        rm -f "$CUR_SOCK/.s.PGSQL.$CUR_PORT" "$CUR_SOCK/.s.PGSQL.$CUR_PORT.lock" 2>/dev/null || true
    fi
}

launch_server() {
    local data=$1 sock=$2 port=$3 logfile=$4 archive=$5
    mkdir -p "$sock" "$archive"
    setsid "$PGRUST_POSTGRES" -D "$data" -k "$sock" -p "$port" \
        -c "listen_addresses=127.0.0.1" -c "io_method=sync" \
        -c "max_stack_depth=60000" -c "shared_buffers=16MB" \
        -c "archive_mode=on" -c "archive_command=cp %p '$archive/%f'" \
        >>"$logfile" 2>&1 &
    SRV_PID=$!
    CUR_SOCK=$sock
    CUR_PORT=$port
}

wait_ready() {
    local sock=$1 port=$2 deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if [ -n "${SRV_PID:-}" ] && ! kill -0 "$SRV_PID" 2>/dev/null; then
            return 1
        fi
        if [ "$("$PGRUST_PSQL" -X -A -t -w -h "$sock" -p "$port" -U postgres -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.1
    done
}

start_or_die() {
    local data=$1 sock=$2 port=$3 logfile=$4 archive=$5 label=$6
    launch_server "$data" "$sock" "$port" "$logfile" "$archive"
    if ! wait_ready "$sock" "$port"; then
        tail -n 80 "$logfile" >&2 || true
        die "$label exited or did not become ready"
    fi
}

helper_req() {
    local cmd=$1 i=0 res
    rm -f "$CTL/resp"
    printf '%s\n' "$cmd" > "$CTL/req.tmp"
    mv -f "$CTL/req.tmp" "$CTL/req"
    while [ ! -f "$CTL/resp" ]; do
        i=$((i + 1))
        if [ "$i" -lt 600 ]; then
            sleep 0.05
        else
            die "block-device helper timed out on '$cmd'"
        fi
    done
    res=$(cat "$CTL/resp")
    if [ "$res" != "ok" ]; then
        die "block-device helper '$cmd' failed: $res"
    fi
}

run_pg_checksums_check() {
    local data=$1 archive=$2 out=$3
    "$PG_CHECKSUMS" --check --wal-dir "$archive" --wal-dir "$data/pg_wal" -D "$data" >"$out" 2>"$out.err"
}

check_clean_checksums() {
    local data=$1 archive=$2 label=$3 out=$4 before_hash after_hash
    before_hash=$(hash_tree "$data")
    if ! run_pg_checksums_check "$data" "$archive" "$out"; then
        cat "$out.err" >&2 || true
        die "$label: pg_checksums --check --wal-dir failed"
    fi
    [ ! -s "$out.err" ] || { cat "$out.err" >&2; die "$label: pg_checksums --check emitted stderr"; }
    grep -q 'Bad checksums:  0' "$out" || { cat "$out" >&2; die "$label: pg_checksums bad checksums"; }
    grep -q 'Bad columnar files: 0' "$out" || { cat "$out" >&2; die "$label: pg_checksums bad columnar files"; }
    grep -q 'Bad columnar WAL generations: 0' "$out" || { cat "$out" >&2; die "$label: pg_checksums bad columnar WAL generations"; }
    after_hash=$(hash_tree "$data")
    [ "$before_hash" = "$after_hash" ] || die "$label: pg_checksums --check modified PGDATA"
}

# Fill `dir` until `df --output=avail` is <= leave (0 leaves no free block for
# postgres). Writes only `filler`; the caller frees it with rm.
fill_fs_to_free() {
    local dir=$1 leave=$2 filler=$3 avail delta chunk sz i=0 j progressed
    avail=$(df -B1 --output=avail "$dir" | tail -n 1 | tr -d '[:space:]')
    if [ "$avail" -gt $((leave + 1048576)) ]; then
        fallocate -l $((avail - leave - 1048576)) "$filler" 2>/dev/null || true
    fi
    while [ "$i" -lt 200 ]; do
        i=$((i + 1))
        avail=$(df -B1 --output=avail "$dir" | tail -n 1 | tr -d '[:space:]')
        [ "$avail" -gt "$leave" ] || break
        delta=$((avail - leave))
        if [ "$delta" -gt 65536 ]; then
            chunk=65536
        else
            chunk=$delta
        fi
        sz=$(stat -c %s "$filler" 2>/dev/null || printf '0')
        if fallocate -l $((sz + chunk)) "$filler" 2>/dev/null; then
            continue
        fi
        progressed=0
        j=0
        while [ "$j" -lt 64 ]; do
            sz=$(stat -c %s "$filler" 2>/dev/null || printf '0')
            if fallocate -l $((sz + 4096)) "$filler" 2>/dev/null; then
                progressed=1
                j=$((j + 1))
            else
                break
            fi
        done
        [ "$progressed" -eq 1 ] || break
    done
    df -B1 --output=avail "$dir" | tail -n 1 | tr -d '[:space:]'
}

run_user_drill() {
    [ -n "$RUN_DIR" ] || die "inner role missing run directory"
    [ -n "$BLK_MNT" ] || die "inner role missing block mount"
    [ -n "$ENS_MNT" ] || die "inner role missing ENOSPC mount"
    [ -n "$CTL" ] || die "inner role missing helper control directory"
    if [ -n "$EVIDENCE_DIR" ]; then
        EVID="$EVIDENCE_DIR"
    else
        EVID="$RUN_DIR/evidence"
    fi
    mkdir -p "$EVID" || die "cannot create evidence dir $EVID"
    : > "$EVID/summary.txt"
    local LOGS="$RUN_DIR/logs"
    mkdir -p "$LOGS" "$EVID"
    local flakey_note="dm-flakey unavailable on this kernel (no dropped/torn block write simulation)"
    if [ "${FS_FAULT_DRILL_FLAKEY:-no}" = "yes" ]; then
        flakey_note="dm-flakey target present but this drill does not implement a power-loss/drop_writes scenario"
    fi
    local probe_targets
    probe_targets=$(awk '/^(striped|linear|error|flakey|delay) / { printf "%s=%s ", $1, $2 }' "$EVID/probe.txt" 2>/dev/null || true)
    pass_step "probe-prereqs" "privileged loop + dm-linear/dm-error ext4 mounted; dmsetup targets: ${probe_targets:-recorded in probe.txt}; $flakey_note; no torn/dropped block writes simulated"

    # --- Scenario 1: ENOSPC during columnar publish -------------------------
    info "enospc-publish: initdb/client on loop ext4"
    local ENS_DATA="$ENS_MNT/pgdata"
    local ENS_SOCK="$RUN_DIR/ens-sock"
    local ENS_ARCH="$LOGS/ens-arch"
    local ENS_LOG="$LOGS/enospc-server.log"
    local ENS_TDIR ENS_REL ENS_WALGEN_BEFORE ENS_CUR_BEFORE ENS_HASH_BEFORE
    local ENS_COUNT ENS_SUM
    mkdir -p "$ENS_SOCK" "$ENS_ARCH"
    "$PGRUST_INITDB" -D "$ENS_DATA" --no-locale --encoding UTF8 -U postgres -A trust \
        >"$LOGS/enospc-initdb.log" 2>&1 || { tail -n 60 "$LOGS/enospc-initdb.log" >&2; die "enospc initdb failed"; }
    start_or_die "$ENS_DATA" "$ENS_SOCK" "$PORT" "$ENS_LOG" "$ENS_ARCH" "enospc primary"
    sql_run postgres -c "CREATE DATABASE d;" >/dev/null
    sql_run d -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
    sql_run d -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
    sql_run d -c "CREATE FUNCTION pgrc_compact(regclass,text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';" >/dev/null
    sql_run d -c "CREATE TABLE t (id bigint, v text) USING pgrcolumnar; INSERT INTO t VALUES (1,'base1'),(2,'base2'); SELECT pgrc_flush('t');" >/dev/null
    ENS_REL=$(relpath_of d t)
    ENS_TDIR=$(path_for_rel "$ENS_DATA" "$ENS_REL")
    assert_walgen "$ENS_TDIR" "enospc-base"
    ENS_WALGEN_BEFORE=$(walgen_summary "$ENS_TDIR")
    ENS_CUR_BEFORE=$(current_gen "$ENS_TDIR")
    cp "$ENS_TDIR/WALGEN" "$EVID/enospc-WALGEN-before.txt"
    ENS_COUNT=$(sql_at d -c "SELECT count(*) FROM t;" | tr -d '[:space:]')
    ENS_SUM=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    ENS_HASH_BEFORE=$(hash_tree "$ENS_TDIR")
    local ENS_FILLER="$ENS_MNT/filler.bin"
    local ENS_AVAIL
    ENS_AVAIL=$(fill_fs_to_free "$ENS_MNT" 262144 "$ENS_FILLER")
    local ENS_SQL_OUT="$LOGS/enospc-publish.out" ENS_SQL_ERR="$LOGS/enospc-publish.err" ENS_SQL_RC=0
    set +e
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -h "$ENS_SOCK" -p "$PORT" -U postgres -d d \
        -c "INSERT INTO t SELECT g, repeat(md5(g::text), 20) FROM generate_series(1, 5000) g; SELECT pgrc_flush('t');" \
        >"$ENS_SQL_OUT" 2>"$ENS_SQL_ERR"
    ENS_SQL_RC=$?
    set -e
    [ "$ENS_SQL_RC" -ne 0 ] || die "enospc-publish: publish unexpectedly succeeded with avail=${ENS_AVAIL:-?}: $(cat "$ENS_SQL_OUT")"
    grep -q 'No space left on device' "$ENS_SQL_ERR" || {
        cat "$ENS_SQL_ERR" >&2
        die "enospc-publish: SQL failure lacks real ENOSPC message"
    }
    [ "$(walgen_summary "$ENS_TDIR")" = "$ENS_WALGEN_BEFORE" ] || die "enospc-publish: failed publish changed WALGEN"
    [ "$(current_gen "$ENS_TDIR")" = "$ENS_CUR_BEFORE" ] || die "enospc-publish: failed publish changed CURRENT"
    [ "$(hash_tree "$ENS_TDIR")" = "$ENS_HASH_BEFORE" ] || die "enospc-publish: failed publish changed table directory files"
    [ ! -e "$ENS_TDIR/WALGEN.tmp" ] || die "enospc-publish: WALGEN.tmp left behind"
    rm -f "$ENS_FILLER"
    if ! kill -0 "$SRV_PID" 2>/dev/null; then
        start_or_die "$ENS_DATA" "$ENS_SOCK" "$PORT" "$ENS_LOG" "$ENS_ARCH" "enospc post-free start"
    fi
    [ "$(sql_at d -c "SELECT count(*) FROM t;" | tr -d '[:space:]')" = "$ENS_COUNT" ] || die "enospc-publish: baseline count changed after failure"
    [ "$(sql_at d -c "SELECT coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$ENS_SUM" ] || die "enospc-publish: baseline sum changed after failure"
    [ "$(sql_at d -c "SELECT count(*) FROM t WHERE id > 2;" | tr -d '[:space:]')" = "0" ] || die "enospc-publish: failed rows became visible"
    sql_run d -c "INSERT INTO t VALUES (3,'retry-after-enospc'); SELECT pgrc_flush('t');" >/dev/null
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "3:6" ] || die "enospc-publish: retry publish rows mismatch"
    stop_server TERM
    assert_walgen "$ENS_TDIR" "enospc-publish retry"
    local ENS_GEN_AFTER
    ENS_GEN_AFTER=$(walgen_latest_gen "$ENS_TDIR")
    [ "$ENS_GEN_AFTER" -gt 0 ] || die "enospc-publish: retry did not advance WALGEN"
    cp "$ENS_TDIR/WALGEN" "$EVID/enospc-WALGEN-after-publish.txt"
    start_or_die "$ENS_DATA" "$ENS_SOCK" "$PORT" "$ENS_LOG" "$ENS_ARCH" "enospc clean restart"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "3:6" ] || die "enospc-publish: clean restart rows mismatch"
    stop_server TERM
    check_clean_checksums "$ENS_DATA" "$ENS_ARCH" "enospc-publish" "$EVID/enospc-publish-check.out"
    cp "$ENS_SQL_ERR" "$EVID/enospc-publish-sql.err"
    pass_step "enospc-publish" "real ext4 ENOSPC (avail=${ENS_AVAIL}B) failed SQL rc=$ENS_SQL_RC: $(tr '\n' '|' < "$EVID/enospc-publish-sql.err"); WALGEN/CURRENT/table-dir unchanged (${ENS_WALGEN_BEFORE}); free+retry+clean restart rows=3:6; pg_checksums --check --wal-dir passed read-only"

    # --- Scenario 2: ENOSPC during offline --repair-walgen ------------------
    info "enospc-repair: WALGEN removed, filesystem filled to zero free, --repair-walgen"
    local REP_WALGEN_GOOD="$LOGS/ens-walgen.good"
    cp "$ENS_TDIR/WALGEN" "$REP_WALGEN_GOOD"
    rm -f "$ENS_TDIR/WALGEN"
    local REP_HASH_BEFORE REP_FILLER="$ENS_MNT/filler-repair.bin" REP_AVAIL
    REP_HASH_BEFORE=$(hash_tree "$ENS_DATA")
    REP_AVAIL=$(fill_fs_to_free "$ENS_MNT" 0 "$REP_FILLER")
    local REP_RC=0 REP_OUT="$LOGS/enospc-repair.out" REP_ERR="$LOGS/enospc-repair.err"
    set +e
    "$PG_CHECKSUMS" --repair-walgen --wal-dir "$ENS_ARCH" --wal-dir "$ENS_DATA/pg_wal" -D "$ENS_DATA" \
        >"$REP_OUT" 2>"$REP_ERR"
    REP_RC=$?
    set -e
    [ "$REP_RC" -eq 1 ] || { cat "$REP_OUT" "$REP_ERR" >&2; die "enospc-repair: expected exit 1, got $REP_RC"; }
    grep -q 'WALGEN repair failed while writing WALGEN' "$REP_ERR" || { cat "$REP_ERR" >&2; die "enospc-repair: missing write-failure headline"; }
    grep -q 'No space left on device' "$REP_ERR" || { cat "$REP_ERR" >&2; die "enospc-repair: missing ENOSPC detail"; }
    [ ! -e "$ENS_TDIR/WALGEN" ] || die "enospc-repair: failed repair created WALGEN"
    [ ! -e "$ENS_TDIR/WALGEN.tmp" ] || die "enospc-repair: failed repair left WALGEN.tmp"
    [ "$(hash_tree "$ENS_DATA")" = "$REP_HASH_BEFORE" ] || die "enospc-repair: failed repair changed files"
    cp "$REP_ERR" "$EVID/enospc-repair-write-err.txt"
    rm -f "$REP_FILLER"
    "$PG_CHECKSUMS" --repair-walgen --wal-dir "$ENS_ARCH" --wal-dir "$ENS_DATA/pg_wal" -D "$ENS_DATA" \
        >"$LOGS/enospc-repair-recover.out" 2>"$LOGS/enospc-repair-recover.err" || {
        cat "$LOGS/enospc-repair-recover.err" >&2
        die "enospc-repair: repair failed after freeing space"
    }
    grep -q '^WALGEN repaired: 1$' "$LOGS/enospc-repair-recover.out" || {
        cat "$LOGS/enospc-repair-recover.out" >&2
        die "enospc-repair: expected one repaired WALGEN"
    }
    cmp -s "$ENS_TDIR/WALGEN" "$REP_WALGEN_GOOD" || die "enospc-repair: repaired WALGEN differs from pre-repair good stamp"
    [ ! -e "$ENS_TDIR/WALGEN.tmp" ] || die "enospc-repair: WALGEN.tmp left after successful repair"
    check_clean_checksums "$ENS_DATA" "$ENS_ARCH" "enospc-repair" "$EVID/enospc-repair-check.out"
    start_or_die "$ENS_DATA" "$ENS_SOCK" "$PORT" "$ENS_LOG" "$ENS_ARCH" "enospc-repair reload"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "3:6" ] || die "enospc-repair: reload rows mismatch"
    stop_server TERM
    cp "$ENS_TDIR/WALGEN" "$EVID/enospc-WALGEN-repaired.txt"
    pass_step "enospc-repair" "real ext4 ENOSPC (avail=$REP_AVAIL) during --repair-walgen: exit 1, headline+No space left on device, no WALGEN/tmp, PGDATA unchanged; free space restored exact stamp (repaired 1); --check and reload rows=3:6 passed"

    # --- Scenario 3: dm-error block EIO during columnar publish -------------
    info "block-eio-publish: initdb/client on dm-linear loop ext4"
    local BLK_DATA="$BLK_MNT/pgdata"
    local BLK_SOCK="$RUN_DIR/blk-sock"
    local BLK_ARCH="$LOGS/blk-arch"
    local BLK_LOG="$LOGS/blk-publish.log"
    local BLK_TDIR BLK_REL BLK_WALGEN_BASE BLK_CUR_BASE
    local BLK_C1 BLK_S1
    mkdir -p "$BLK_SOCK" "$BLK_ARCH"
    "$PGRUST_INITDB" -D "$BLK_DATA" --no-locale --encoding UTF8 -U postgres -A trust \
        >"$LOGS/blk-initdb.log" 2>&1 || { tail -n 60 "$LOGS/blk-initdb.log" >&2; die "block initdb failed"; }
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$BLK_LOG" "$BLK_ARCH" "block base primary"
    sql_run postgres -c "CREATE DATABASE d;" >/dev/null
    sql_run d -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
    sql_run d -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
    sql_run d -c "CREATE FUNCTION pgrc_compact(regclass,text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';" >/dev/null
    sql_run d -c "CREATE TABLE t (id bigint, v text) USING pgrcolumnar; INSERT INTO t VALUES (1,'base1'),(2,'base2'); SELECT pgrc_flush('t');" >/dev/null
    sql_run d -c "INSERT INTO t VALUES (3,'base3'),(4,'base4'); SELECT pgrc_flush('t');" >/dev/null
    sql_run d -c "CREATE TABLE h (id bigint, v text); INSERT INTO h VALUES (1,'heap1'),(2,'heap2'); CHECKPOINT;" >/dev/null
    BLK_REL=$(relpath_of d t)
    BLK_TDIR=$(path_for_rel "$BLK_DATA" "$BLK_REL")
    assert_walgen "$BLK_TDIR" "block-base"
    BLK_WALGEN_BASE=$(walgen_summary "$BLK_TDIR")
    BLK_CUR_BASE=$(current_gen "$BLK_TDIR")
    cp "$BLK_TDIR/WALGEN" "$EVID/block-WALGEN-before-eio-publish.txt"
    BLK_C1=$(sql_at d -c "SELECT count(*) FROM t;" | tr -d '[:space:]')
    BLK_S1=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    [ "$BLK_C1:$BLK_S1" = "4:10" ] || die "block-eio-publish: unexpected baseline rows $BLK_C1:$BLK_S1"

    helper_req inject_eio
    local BEP_OUT="$LOGS/block-eio-publish.out" BEP_ERR="$LOGS/block-eio-publish.err" BEP_RC=0
    set +e
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -h "$BLK_SOCK" -p "$PORT" -U postgres -d d \
        -c "INSERT INTO t VALUES (5,'eio-failed-publish'); SELECT pgrc_flush('t');" \
        >"$BEP_OUT" 2>"$BEP_ERR"
    BEP_RC=$?
    set -e
    [ "$BEP_RC" -ne 0 ] || die "block-eio-publish: publish unexpectedly succeeded after dm-error EIO: $(cat "$BEP_OUT")"
    sleep 0.5
    if ! grep -qE 'Read-only file system|Input/output error|PANIC|ERROR:' "$BEP_ERR" && \
       ! grep -qE 'PANIC:|Read-only file system|Input/output error' "$BLK_LOG"; then
        tail -n 60 "$BLK_LOG" >&2
        die "block-eio-publish: no EIO/emergency-ro/PANIC evidence after failed publish"
    fi
    stop_server TERM
    helper_req restore_linear
    [ "$(walgen_summary "$BLK_TDIR")" = "$BLK_WALGEN_BASE" ] || die "block-eio-publish: WALGEN changed across EIO failure"
    [ "$(current_gen "$BLK_TDIR")" = "$BLK_CUR_BASE" ] || die "block-eio-publish: CURRENT changed across EIO failure"
    [ ! -e "$BLK_TDIR/WALGEN.tmp" ] || die "block-eio-publish: WALGEN.tmp left after EIO publish failure"
    cp "$BLK_TDIR/WALGEN" "$EVID/block-WALGEN-after-eio-publish-failure.txt"
    cp "$BEP_ERR" "$EVID/block-eio-publish.err"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-publish-recover.log" "$BLK_ARCH" "block publish recovery"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$BLK_C1:$BLK_S1" ] || die "block-eio-publish: baseline rows changed after recovery"
    [ "$(sql_at d -c "SELECT count(*) FROM t WHERE id=5;" | tr -d '[:space:]')" = "0" ] || die "block-eio-publish: failed row visible after recovery"
    sql_run d -c "INSERT INTO t VALUES (2001,'retry-after-eio'); SELECT pgrc_flush('t');" >/dev/null
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "5:2011" ] || die "block-eio-publish: retry rows mismatch"
    stop_server TERM
    assert_walgen "$BLK_TDIR" "block-eio-publish retry"
    local BLK_GEN_AFTER
    BLK_GEN_AFTER=$(walgen_latest_gen "$BLK_TDIR")
    [ "$BLK_GEN_AFTER" -gt "$BLK_CUR_BASE" ] || die "block-eio-publish: retry did not advance WALGEN"
    cp "$BLK_TDIR/WALGEN" "$EVID/block-WALGEN-after-eio-publish-retry.txt"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-publish-restart.log" "$BLK_ARCH" "block publish clean restart"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "5:2011" ] || die "block-eio-publish: clean restart rows mismatch"
    stop_server TERM
    check_clean_checksums "$BLK_DATA" "$BLK_ARCH" "block-eio-publish" "$EVID/block-eio-publish-check.out"
    pass_step "block-eio-publish" "real dm-error block EIO: SQL rc=$BEP_RC ($(tr '\n' '|' < "$EVID/block-eio-publish.err")); old WALGEN/CURRENT ($BLK_WALGEN_BASE) intact; dm-linear restored + offline e2fsck + rw remount; rows=$BLK_C1:$BLK_S1 survived, failed row absent; retry gen $BLK_GEN_AFTER + restart + read-only --check passed"

    # --- Scenario 4: dm-error block EIO during CHECKPOINT -------------------
    info "block-eio-checkpoint: committed row before EIO then CHECKPOINT"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-ckpt-pre.log" "$BLK_ARCH" "block ckpt pre"
    sql_run d -c "INSERT INTO t VALUES (2002,'committed-before-ckpt-eio'); SELECT pgrc_flush('t');" >/dev/null
    sql_run d -c "INSERT INTO h VALUES (3,'heap-before-ckpt-eio');" >/dev/null
    sql_run d -c "CHECKPOINT;" >/dev/null
    local BC_C1 BC_S1 BC_BC BC_BS
    BC_C1=$(sql_at d -c "SELECT count(*) FROM t;" | tr -d '[:space:]')
    BC_S1=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    BC_BC=$(sql_at d -c "SELECT count(*) FROM h;" | tr -d '[:space:]')
    BC_BS=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')
    [ "$BC_C1:$BC_S1" = "6:4013" ] || die "block-eio-checkpoint: pre-EIO t rows mismatch $BC_C1:$BC_S1"
    [ "$BC_BC:$BC_BS" = "3:6" ] || die "block-eio-checkpoint: pre-EIO h rows mismatch $BC_BC:$BC_BS"
    helper_req inject_eio
    local BEC_OUT="$LOGS/block-eio-ckpt.out" BEC_ERR="$LOGS/block-eio-ckpt.err" BEC_RC=0
    set +e
    "$PGRUST_PSQL" -X -A -t -w -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -h "$BLK_SOCK" -p "$PORT" -U postgres -d d \
        -c "INSERT INTO h VALUES (4,'during-eio-ckpt'); CHECKPOINT;" \
        >"$BEC_OUT" 2>"$BEC_ERR"
    BEC_RC=$?
    set -e
    [ "$BEC_RC" -ne 0 ] || die "block-eio-checkpoint: CHECKPOINT unexpectedly succeeded under dm-error EIO"
    sleep 0.5
    grep -qE 'PANIC:|Input/output error|Read-only file system' "$LOGS/blk-ckpt-pre.log" || {
        cat "$BEC_ERR" >&2
        tail -n 60 "$LOGS/blk-ckpt-pre.log" >&2
        die "block-eio-checkpoint: no checkpointer PANIC/EIO evidence"
    }
    stop_server TERM
    helper_req restore_linear
    cp "$BEC_ERR" "$EVID/block-eio-ckpt.err"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-ckpt-recover.log" "$BLK_ARCH" "block ckpt recovery"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$BC_C1:$BC_S1" ] || die "block-eio-checkpoint: t rows changed after checkpoint EIO recovery"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')" = "$BC_BC:$BC_BS" ] || die "block-eio-checkpoint: acked heap row lost after checkpoint EIO recovery"
    [ "$(sql_at d -c "SELECT count(*) FROM h WHERE id=4;" | tr -d '[:space:]')" = "0" ] || die "block-eio-checkpoint: failed checkpoint insert became visible"
    sql_run d -c "CHECKPOINT;" >/dev/null
    stop_server TERM
    assert_walgen "$BLK_TDIR" "block-eio-checkpoint recovery"
    local BC_GEN
    BC_GEN=$(walgen_latest_gen "$BLK_TDIR")
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-ckpt-restart.log" "$BLK_ARCH" "block ckpt clean restart"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$BC_C1:$BC_S1" ] || die "block-eio-checkpoint: clean restart t mismatch"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')" = "$BC_BC:$BC_BS" ] || die "block-eio-checkpoint: clean restart h mismatch"
    stop_server TERM
    check_clean_checksums "$BLK_DATA" "$BLK_ARCH" "block-eio-checkpoint" "$EVID/block-eio-checkpoint-check.out"
    pass_step "block-eio-checkpoint" "real dm-error EIO during CHECKPOINT: SQL rc=$BEC_RC, checkpointer PANIC/EIO logged; dm-linear restored + offline e2fsck + rw remount; committed t=$BC_C1:$BC_S1 and heap=$BC_BC:$BC_BS survived, failed h row absent; retry CHECKPOINT + restart + read-only --check passed (gen $BC_GEN)"

    # --- Scenario 5: SIGKILL during uncommitted publish + detach/remount ----
    info "crash-kill9-remount: open transaction publishes uncommitted gen then SIGKILL + loop/dm detach/remount"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-crash-pre.log" "$BLK_ARCH" "block crash pre"
    sql_run d -c "INSERT INTO t VALUES (2020,'committed-before-kill9'); SELECT pgrc_flush('t');" >/dev/null
    local CK_C1 CK_S1 CK_BC CK_BS CK_BEFORE_GEN
    CK_C1=$(sql_at d -c "SELECT count(*) FROM t;" | tr -d '[:space:]')
    CK_S1=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')
    CK_BC=$(sql_at d -c "SELECT count(*) FROM h;" | tr -d '[:space:]')
    CK_BS=$(sql_at d -c "SELECT coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')
    CK_BEFORE_GEN=$(walgen_latest_gen "$BLK_TDIR")
    local CK_SQL="$LOGS/uncommitted.sql"
    cat > "$CK_SQL" <<'EOSQL'
BEGIN;
INSERT INTO t VALUES (9001,'uncommitted-kill9');
SELECT pgrc_flush('t');
SELECT pg_sleep(30);
COMMIT;
EOSQL
    "$PGRUST_PSQL" -X -q -w -v ON_ERROR_STOP=1 -h "$BLK_SOCK" -p "$PORT" -U postgres -d d -f "$CK_SQL" \
        >"$LOGS/uncommitted-client.log" 2>&1 &
    local CK_CLIENT_PID=$!
    local i=0 ck_gen=0
    while [ "$i" -lt 100 ]; do
        i=$((i + 1))
        if ! kill -0 "$CK_CLIENT_PID" 2>/dev/null; then
            cat "$LOGS/uncommitted-client.log" >&2 || true
            die "crash-kill9: uncommitted client exited before kill"
        fi
        ck_gen=$(walgen_latest_gen "$BLK_TDIR")
        if [ "$ck_gen" -gt "$CK_BEFORE_GEN" ]; then
            break
        fi
        sleep 0.05
    done
    [ "$ck_gen" -gt "$CK_BEFORE_GEN" ] || {
        cat "$LOGS/uncommitted-client.log" >&2 || true
        die "crash-kill9: uncommitted transaction's flush did not publish a generation"
    }
    local CK_UNCOMMITTED_WALGEN="$LOGS/uncommitted-WALGEN.txt"
    local CK_UNCOMMITTED_CUR
    CK_UNCOMMITTED_CUR=$(current_gen "$BLK_TDIR")
    cp "$BLK_TDIR/WALGEN" "$CK_UNCOMMITTED_WALGEN"
    cp "$CK_UNCOMMITTED_WALGEN" "$EVID/block-WALGEN-uncommitted-before-kill9.txt"
    kill -KILL "$CK_CLIENT_PID" 2>/dev/null || true
    wait "$CK_CLIENT_PID" 2>/dev/null || true
    kill -KILL -- "-$SRV_PID" 2>/dev/null || true
    i=0
    while kill -0 -- "-$SRV_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    if kill -0 -- "-$SRV_PID" 2>/dev/null; then
        die "crash-kill9: pgrust process group survived SIGKILL"
    fi
    wait "$SRV_PID" 2>/dev/null || true
    SRV_PID=""
    rm -f "$BLK_SOCK/.s.PGSQL.$PORT" "$BLK_SOCK/.s.PGSQL.$PORT.lock" 2>/dev/null || true
    helper_req detach_remount
    cp "$BLK_TDIR/WALGEN" "$EVID/block-WALGEN-after-detach.txt"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-crash-recover.log" "$BLK_ARCH" "block crash recovery"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$CK_C1:$CK_S1" ] || die "crash-kill9: committed rows lost across recovery"
    [ "$(sql_at d -c "SELECT count(*) FROM t WHERE id=9001;" | tr -d '[:space:]')" = "0" ] || die "crash-kill9: uncommitted row became visible after crash"
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM h;" | tr -d '[:space:]')" = "$CK_BC:$CK_BS" ] || die "crash-kill9: heap rows changed after crash"
    stop_server TERM
    local CK_RECOVERED_WALGEN_BYTES CK_RECOVERED_CUR CK_RECOVERED_GEN
    CK_RECOVERED_GEN=$(current_gen "$BLK_TDIR")
    CK_RECOVERED_CUR=$CK_RECOVERED_GEN
    assert_walgen "$BLK_TDIR" "crash-kill9 recovered"
    CK_RECOVERED_WALGEN_BYTES=$(walgen_summary "$BLK_TDIR")
    cp "$BLK_TDIR/WALGEN" "$EVID/block-WALGEN-after-kill9-recovery.txt"
    local CK_HASH_BEFORE_CHECK CK_RECOVER_OUT="$LOGS/crash-recovery-check.out"
    CK_HASH_BEFORE_CHECK=$(hash_tree "$BLK_DATA")
    local CK_RC=0
    set +e
    run_pg_checksums_check "$BLK_DATA" "$BLK_ARCH" "$CK_RECOVER_OUT"
    CK_RC=$?
    set -e
    local CK_OFFLINE_NOTE=""
    [ "$CK_RC" -eq 0 ] || {
        cat "$CK_RECOVER_OUT" "${CK_RECOVER_OUT}.err" >&2
        die "crash-kill9: offline --check failed after recovery (rc=$CK_RC)"
    }
    grep -q 'Bad checksums:  0' "$CK_RECOVER_OUT" || die "crash-kill9: check pass lacked Bad checksums: 0"
    grep -q 'Bad columnar WAL generations: 0' "$CK_RECOVER_OUT" || die "crash-kill9: check pass lacked Bad columnar WAL generations: 0"
    grep -q 'Columnar WAL aborted generation records ignored: [1-9]' "$CK_RECOVER_OUT" || {
        cat "$CK_RECOVER_OUT" >&2
        die "crash-kill9: offline --check did not count the aborted WAL generation record"
    }
    cp "$CK_RECOVER_OUT" "$EVID/crash-recovery-check.out"
    local CK_REPAIR_RC=0
    set +e
    "$PG_CHECKSUMS" --repair-walgen --wal-dir "$BLK_ARCH" --wal-dir "$BLK_DATA/pg_wal" -D "$BLK_DATA" \
        >"$LOGS/crash-recovery-repair.out" 2>"$LOGS/crash-recovery-repair.err"
    CK_REPAIR_RC=$?
    set -e
    [ "$CK_REPAIR_RC" -eq 0 ] || {
        cat "$LOGS/crash-recovery-repair.out" "$LOGS/crash-recovery-repair.err" >&2
        die "crash-kill9: expected no-op --repair-walgen exit 0, got $CK_REPAIR_RC"
    }
    grep -q 'WALGEN aborted WAL generation records ignored: [1-9]' "$LOGS/crash-recovery-repair.out" || {
        cat "$LOGS/crash-recovery-repair.out" >&2
        die "crash-kill9: repair no-op did not count the aborted WAL generation record"
    }
    grep -q 'WALGEN already valid: 1' "$LOGS/crash-recovery-repair.out" || {
        cat "$LOGS/crash-recovery-repair.out" >&2
        die "crash-kill9: repair no-op did not report the normalized stamp valid"
    }
    cp "$LOGS/crash-recovery-repair.out" "$EVID/crash-recovery-repair-noop.out"
    CK_OFFLINE_NOTE="WALGEN/CURRENT agree; offline --check ignored provably aborted WAL publish record(s) and passed; --repair-walgen exited 0 as a no-op (WALGEN already valid) leaving PGDATA unchanged"
    [ "$(hash_tree "$BLK_DATA")" = "$CK_HASH_BEFORE_CHECK" ] || die "crash-kill9: offline check modified PGDATA"
    start_or_die "$BLK_DATA" "$BLK_SOCK" "$PORT" "$LOGS/blk-crash-retry.log" "$BLK_ARCH" "block crash retry"
    sql_run d -c "INSERT INTO t VALUES (2021,'retry-after-kill9'); SELECT pgrc_flush('t');" >/dev/null
    [ "$(sql_at d -c "SELECT count(*)||':'||coalesce(sum(id),0) FROM t;" | tr -d '[:space:]')" = "$((CK_C1 + 1)):$((CK_S1 + 2021))" ] || die "crash-kill9: retry publish rows mismatch"
    stop_server TERM
    assert_walgen "$BLK_TDIR" "crash-kill9 retry"
    local CK_FINAL_GEN
    CK_FINAL_GEN=$(walgen_latest_gen "$BLK_TDIR")
    [ "$CK_FINAL_GEN" -gt "$CK_RECOVERED_CUR" ] || die "crash-kill9: retry did not advance WALGEN"
    check_clean_checksums "$BLK_DATA" "$BLK_ARCH" "crash-kill9-retry" "$EVID/block-eio-crash-retry-check.out"
    pass_step "crash-kill9-remount" "SIGKILL whole pgrust group during open tx with uncommitted flush (WALGEN $(tr '\n' '|' < "$CK_UNCOMMITTED_WALGEN"), CURRENT $CK_UNCOMMITTED_CUR); loop/dm detach-reattach + ext4 remount recovered committed t=$CK_C1:$CK_S1 and heap=$CK_BC:$CK_BS, uncommitted 9001 absent; WALGEN/CURRENT normalized ($CK_RECOVERED_WALGEN_BYTES at gen $CK_RECOVERED_CUR); $CK_OFFLINE_NOTE; committed retry gen $CK_FINAL_GEN + read-only --check passed"

    for f in "$LOGS"/*.log "$LOGS"/*.sql; do
        [ -f "$f" ] || continue
        cp "$f" "$EVID/$(basename "$f")"
    done
    if [ -n "$JSON_REPORT" ]; then
        cat > "$JSON_REPORT" <<EOF
{
  "drill": "filesystem_fault_drill",
  "status": "PASS",
  "production_supported": false,
  "experimental": true,
  "true_power_loss": false,
  "dropped_or_torn_block_writes": false,
  "dm_flakey_available": $([ "${FS_FAULT_DRILL_FLAKEY:-no}" = "yes" ] && printf true || printf false),
  "pass_stages": $PASS_STAGES,
  "scenarios": [
    "probe-prereqs",
    "enospc-publish",
    "enospc-repair",
    "block-eio-publish",
    "block-eio-checkpoint",
    "crash-kill9-remount"
  ],
  "faults": {
    "filesystem_enospc": true,
    "dm_error_block_eio": true,
    "process_sigkill": true,
    "loop_dm_detach_remount": true,
    "dm_flakey_drop_writes": false
  },
  "scope": "experimental real loop+dm-linear ext4 ENOSPC and dm-error block EIO plus SIGKILL/detach-remount; not true power-loss/dropped-write hardware evidence"
}
EOF
    fi
    printf 'FILESYSTEM_FAULT_DRILL_RESULT: PASS\n' >> "$EVID/summary.txt"
    log "ALL FILESYSTEM FAULT CHECKS PASSED ($flakey_note)"
}

# --- Root wrapper: live privileged setup, helper daemon, drop to postgres ---

if [ "$ROLE" = "user" ]; then
    RUN_DIR=${FS_FAULT_DRILL_RUN_DIR:-}
    BLK_MNT=${FS_FAULT_DRILL_BLK_MNT:-}
    ENS_MNT=${FS_FAULT_DRILL_ENS_MNT:-}
    CTL=${FS_FAULT_DRILL_CTL:-}
    run_user_drill
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    die "live drill requires root in a privileged Linux container (run with --check for offline validation)"
fi
if [ "$(uname -s)" != "Linux" ]; then
    die "live drill requires Linux (loop/device-mapper/ext4); use --check on other hosts"
fi
if ! id postgres >/dev/null 2>&1; then
    die "live drill requires a postgres user to run pgrust"
fi
if ! command -v runuser >/dev/null 2>&1; then
    die "live drill requires runuser to drop to the postgres user"
fi
for tool in dmsetup losetup mkfs.ext4 mount umount blockdev e2fsck setsid truncate fallocate df awk sed grep sha256sum find sort xargs od; do
    command -v "$tool" >/dev/null 2>&1 || die "missing privileged tool: $tool"
done
if [ ! -e /dev/mapper/control ]; then
    die "/dev/mapper/control unavailable; run in --privileged Docker"
fi
DM_TARGETS=$(dmsetup targets 2>&1 || true)
grep -q '^linear ' <<< "$DM_TARGETS" || die "dm-linear target unavailable: $DM_TARGETS"
grep -q '^error ' <<< "$DM_TARGETS" || die "dm-error target unavailable: $DM_TARGETS"
if grep -q '^flakey ' <<< "$DM_TARGETS"; then
    FLAKEY_AVAILABLE="yes"
fi

RUN_DIR=$(mktemp -d "$WORK_DIR/pgrust-fs-fault.XXXXXX") || die "cannot create run directory under $WORK_DIR"
chmod 755 "$RUN_DIR"
if [ -z "$EVIDENCE_DIR" ]; then
    EVIDENCE_DIR="$RUN_DIR/evidence"
fi
mkdir -p "$EVIDENCE_DIR" || die "cannot create evidence dir $EVIDENCE_DIR"
chown postgres:postgres "$EVIDENCE_DIR" 2>/dev/null || chmod 777 "$EVIDENCE_DIR"
if [ -n "$JSON_REPORT" ]; then
    : > "$JSON_REPORT" || die "cannot create json report placeholder $JSON_REPORT"
    chown postgres:postgres "$JSON_REPORT" 2>/dev/null || true
fi
EVID="$EVIDENCE_DIR"
LOGS_DIR="$RUN_DIR/logs"
CTL="$RUN_DIR/ctl"
PROBE_FILE="$EVID/probe.txt"
mkdir -p "$LOGS_DIR" "$CTL" "$RUN_DIR/blk/mnt" "$RUN_DIR/ens/mnt" "$RUN_DIR/blk-sock" "$RUN_DIR/ens-sock"
chmod 755 "$RUN_DIR/blk" "$RUN_DIR/ens"
chown postgres:postgres "$LOGS_DIR" "$CTL" "$RUN_DIR/blk-sock" "$RUN_DIR/ens-sock" 2>/dev/null || true
chmod 777 "$CTL"
{
    printf 'date_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'uname=%s\n' "$(uname -a)"
    printf 'id_uid=%s\n' "$(id -u)"
    printf 'dm_targets:\n%s\n' "$DM_TARGETS"
    printf 'dm_dm_flakey_available=%s\n' "$FLAKEY_AVAILABLE"
    printf 'dm_version:\n'
    dmsetup version 2>&1 || true
    printf 'mkfs_ext4=%s\n' "$(mkfs.ext4 -V 2>&1 | head -n 1 || true)"
    printf 'e2fsck=%s\n' "$(e2fsck -V 2>&1 | head -n 1 || true)"
    printf 'loop_control=%s\n' "$(test -e /dev/loop-control && printf yes || printf no)"
    printf 'loop0=%s\n' "$(test -b /dev/loop0 && printf yes || printf no)"
    if command -v dpkg-query >/dev/null 2>&1; then
        dpkg-query -W -f='pkg ${Package} ${Version}\n' dmsetup e2fsprogs util-linux 2>/dev/null || true
    fi
} > "$PROBE_FILE" 2>&1
chmod 644 "$PROBE_FILE"

HELPER_LOG="$RUN_DIR/helper.log"
: > "$HELPER_LOG"
chmod 644 "$HELPER_LOG"
# In this OrbStack Linux container a transient startup probe can hold a freshly created dm device open;
# let container startup settle before creating loop/dm devices (otherwise umount/e2fsck/remove can see in-use).
sleep 1.5

BLK_IMG="$RUN_DIR/blk/disk.img"
ENS_IMG="$RUN_DIR/ens/disk.img"
BLK_DM="w161b$$_${RANDOM}"
ENS_DM="w161e$$_${RANDOM}"
BLK_LOOP=""
BLK_DEV="/dev/mapper/$BLK_DM"
ENS_DEV="/dev/mapper/$ENS_DM"
BLK_MNT="$RUN_DIR/blk/mnt"
ENS_MNT="$RUN_DIR/ens/mnt"
HELPER_PID=""
INNER_PID=""

mount_present() {
    local mnt=$1
    awk -v m="$mnt" '$2 == m { found = 1 } END { exit(found ? 0 : 1) }' /proc/mounts 2>/dev/null
}

setup_one_fs() {
    local tag=$1 img=$2 dm=$3 dev=$4 mnt=$5 loop sz
    truncate -s 128M "$img" || return 1
    loop=$(losetup -f --show "$img" 2>>"$HELPER_LOG") || return 1
    sz=$(blockdev --getsz "$loop" 2>>"$HELPER_LOG") || return 1
    if [ "$tag" = "blk" ]; then
        BLK_LOOP=$loop
    fi
    dmsetup create "$dm" --table "0 $sz linear $loop 0" >>"$HELPER_LOG" 2>&1 || return 1
    dmsetup mknodes >>"$HELPER_LOG" 2>&1 || return 1
    [ -b "$dev" ] || return 1
    mkfs.ext4 -q -m 0 "$dev" >>"$HELPER_LOG" 2>&1 || return 1
    mount -t ext4 "$dev" "$mnt" >>"$HELPER_LOG" 2>&1 || return 1
    chown postgres:postgres "$mnt" 2>/dev/null || true
    printf '%s loop=%s dm=%s minor=%s\n' "$tag" "$loop" "$dm" "$(dmsetup info -c --noheadings -o minor "$dm" | tr -d '[:space:]')" >> "$PROBE_FILE"
}

cleanup_root() {
    local rc=$? i dm img l
    set +e
    if [ -n "${INNER_PID:-}" ]; then
        kill -KILL -- "-$INNER_PID" 2>/dev/null || true
        wait "$INNER_PID" 2>/dev/null || true
    fi
    if [ -n "${HELPER_PID:-}" ]; then
        kill -TERM "$HELPER_PID" 2>/dev/null || true
        wait "$HELPER_PID" 2>/dev/null || true
    fi
    for m in "$BLK_MNT" "$ENS_MNT"; do
        [ -n "$m" ] || continue
        if mount_present "$m"; then
            if ! umount "$m" 2>/dev/null; then
                sleep 0.2
                if ! umount "$m" 2>/dev/null; then
                    umount -l "$m" 2>/dev/null || true
                fi
            fi
        fi
    done
    for dm in "$BLK_DM" "$ENS_DM"; do
        [ -n "$dm" ] || continue
        i=0
        while [ "$i" -lt 30 ]; do
            if ! dmsetup info "$dm" >/dev/null 2>&1; then
                break
            fi
            if dmsetup remove "$dm" >/dev/null 2>&1; then
                break
            fi
            sleep 0.1
            i=$((i + 1))
        done
        if dmsetup info "$dm" >/dev/null 2>&1; then
            dmsetup suspend --nolockfs --noflush "$dm" >/dev/null 2>&1 || true
            dmsetup reload "$dm" --table "0 1 error" >/dev/null 2>&1 || true
            dmsetup resume "$dm" >/dev/null 2>&1 || true
            dmsetup remove "$dm" >/dev/null 2>&1 || true
        fi
    done
    for img in "$BLK_IMG" "$ENS_IMG"; do
        [ -f "$img" ] || continue
        for l in $(losetup -j "$img" 2>/dev/null | awk -F: '{print $1}'); do
            losetup -d "$l" 2>/dev/null || true
        done
    done
    if [ -n "${EVID:-}" ] && [ -n "${HELPER_LOG:-}" ] && [ -f "$HELPER_LOG" ]; then
        cp "$HELPER_LOG" "$EVID/block-helper.log" 2>/dev/null || true
        chmod 644 "$EVID/block-helper.log" 2>/dev/null || true
    fi
    if [ -n "${EVID:-}" ] && [ -d "$EVID" ]; then
        chmod -R a+rX "$EVID" 2>/dev/null || true
    fi
    if [ -n "${JSON_REPORT:-}" ] && [ -f "$JSON_REPORT" ]; then
        chmod a+r "$JSON_REPORT" 2>/dev/null || true
    fi
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "${KEEP:-0}" -eq 1 ]; then
            printf '%s: kept run directory: %s\n' "$SCRIPT_NAME" "$RUN_DIR" >&2
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    exit "$rc"
}

trap cleanup_root EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

setup_one_fs blk "$BLK_IMG" "$BLK_DM" "$BLK_DEV" "$BLK_MNT" || { cat "$HELPER_LOG" >&2; die "failed to provision block loop/dm ext4"; }
setup_one_fs ens "$ENS_IMG" "$ENS_DM" "$ENS_DEV" "$ENS_MNT" || { cat "$HELPER_LOG" >&2; die "failed to provision ENOSPC loop/dm ext4"; }

helper_loop() {
    local cmd why i progressed l cur_loop cur_sz frc
    cur_loop=$BLK_LOOP
    cur_sz=$(blockdev --getsz "$cur_loop" 2>/dev/null || printf '0')
    while :; do
        if [ -f "$CTL/req" ]; then
            cmd=$(cat "$CTL/req" 2>/dev/null || true)
            rm -f "$CTL/req"
            why=""
            case "$cmd" in
                inject_eio)
                    if ! dmsetup suspend "$BLK_DM" >>"$HELPER_LOG" 2>&1; then
                        why="suspend failed"
                    fi
                    if [ -z "$why" ] && ! dmsetup reload "$BLK_DM" --table "0 $cur_sz error" >>"$HELPER_LOG" 2>&1; then
                        why="reload error failed"
                    fi
                    if [ -z "$why" ] && ! dmsetup resume "$BLK_DM" >>"$HELPER_LOG" 2>&1; then
                        why="resume failed"
                    fi
                    ;;
                restore_linear)
                    i=0
                    while [ "$i" -lt 40 ]; do
                        if ! mount_present "$BLK_MNT"; then
                            break
                        fi
                        if umount "$BLK_MNT" >>"$HELPER_LOG" 2>&1; then
                            break
                        fi
                        sleep 0.1
                        i=$((i + 1))
                    done
                    if mount_present "$BLK_MNT"; then
                        why="umount failed"
                    fi
                    if [ -z "$why" ] && ! dmsetup suspend --nolockfs --noflush "$BLK_DM" >>"$HELPER_LOG" 2>&1; then
                        why="suspend restore failed"
                    fi
                    if [ -z "$why" ] && ! dmsetup reload "$BLK_DM" --table "0 $cur_sz linear $cur_loop 0" >>"$HELPER_LOG" 2>&1; then
                        why="reload linear failed"
                    fi
                    if [ -z "$why" ] && ! dmsetup resume "$BLK_DM" >>"$HELPER_LOG" 2>&1; then
                        why="resume restore failed"
                    fi
                    if [ -z "$why" ]; then
                        frc=0
                        e2fsck -fy "$BLK_DEV" >>"$HELPER_LOG" 2>&1 || frc=$?
                        printf 'e2fsck restore rc=%s\n' "$frc" >>"$HELPER_LOG"
                        if [ "$frc" -gt 1 ]; then
                            why="e2fsck failed rc=$frc"
                        fi
                    fi
                    if [ -z "$why" ] && ! mount -t ext4 "$BLK_DEV" "$BLK_MNT" >>"$HELPER_LOG" 2>&1; then
                        why="remount failed"
                    fi
                    chown postgres:postgres "$BLK_MNT" 2>/dev/null || true
                    if [ -z "$why" ]; then
                        if touch "$BLK_MNT/.rw_probe" 2>>"$HELPER_LOG" && rm -f "$BLK_MNT/.rw_probe"; then
                            :
                        else
                            why="remount is not writable"
                        fi
                    fi
                    ;;
                detach_remount)
                    i=0
                    while [ "$i" -lt 40 ]; do
                        if ! mount_present "$BLK_MNT"; then
                            break
                        fi
                        if umount "$BLK_MNT" >>"$HELPER_LOG" 2>&1; then
                            break
                        fi
                        sleep 0.1
                        i=$((i + 1))
                    done
                    if mount_present "$BLK_MNT"; then
                        why="umount failed"
                    fi
                    if [ -z "$why" ]; then
                        i=0
                        while [ "$i" -lt 30 ]; do
                            if ! dmsetup info "$BLK_DM" >/dev/null 2>&1; then
                                break
                            fi
                            if dmsetup remove "$BLK_DM" >>"$HELPER_LOG" 2>&1; then
                                break
                            fi
                            sleep 0.1
                            i=$((i + 1))
                        done
                        if dmsetup info "$BLK_DM" >/dev/null 2>&1; then
                            why="dm remove failed"
                        fi
                    fi
                    if [ -z "$why" ]; then
                        sync
                        for l in $(losetup -j "$BLK_IMG" 2>/dev/null | awk -F: '{print $1}'); do
                            if ! losetup -d "$l" >>"$HELPER_LOG" 2>&1; then
                                why="loop detach failed"
                            fi
                        done
                    fi
                    if [ -z "$why" ]; then
                        if ! cur_loop=$(losetup -f --show "$BLK_IMG" 2>>"$HELPER_LOG"); then
                            why="loop attach failed"
                        fi
                    fi
                    if [ -z "$why" ]; then
                        if ! cur_sz=$(blockdev --getsz "$cur_loop" 2>>"$HELPER_LOG"); then
                            why="blockdev failed"
                        fi
                    fi
                    if [ -z "$why" ] && ! dmsetup create "$BLK_DM" --table "0 $cur_sz linear $cur_loop 0" >>"$HELPER_LOG" 2>&1; then
                        why="dm recreate failed"
                    fi
                    if [ -z "$why" ]; then
                        if ! dmsetup mknodes >>"$HELPER_LOG" 2>&1; then
                            why="dm mknodes failed"
                        fi
                    fi
                    if [ -z "$why" ] && [ ! -b "$BLK_DEV" ]; then
                        why="dm node missing after mknodes"
                    fi
                    if [ -z "$why" ] && ! mount -t ext4 "$BLK_DEV" "$BLK_MNT" >>"$HELPER_LOG" 2>&1; then
                        why="remount failed"
                    fi
                    chown postgres:postgres "$BLK_MNT" 2>/dev/null || true
                    if [ -z "$why" ]; then
                        if touch "$BLK_MNT/.rw_probe" 2>>"$HELPER_LOG" && rm -f "$BLK_MNT/.rw_probe"; then
                            :
                        else
                            why="remount is not writable"
                        fi
                    fi
                    ;;
                *)
                    why="unknown helper command: $cmd"
                    ;;
            esac
            if [ -z "$why" ]; then
                printf 'ok\n' > "$CTL/resp.tmp"
            else
                printf 'err %s: %s\n' "$why" "$(tail -n 4 "$HELPER_LOG" 2>/dev/null | tr '\n' '|')" > "$CTL/resp.tmp"
            fi
            chmod 644 "$CTL/resp.tmp" || true
            mv -f "$CTL/resp.tmp" "$CTL/resp"
        fi
        sleep 0.05
    done
}

helper_loop &
HELPER_PID=$!

info "running pgrust user scenarios (postgres uid)"
setsid runuser -u postgres -- env \
    FS_FAULT_DRILL_ROLE=user \
    FS_FAULT_DRILL_RUN_DIR="$RUN_DIR" \
    FS_FAULT_DRILL_BLK_MNT="$BLK_MNT" \
    FS_FAULT_DRILL_ENS_MNT="$ENS_MNT" \
    FS_FAULT_DRILL_CTL="$CTL" \
    FS_FAULT_DRILL_EVIDENCE_DIR="$EVIDENCE_DIR" \
    FS_FAULT_DRILL_FLAKEY="$FLAKEY_AVAILABLE" \
    FS_FAULT_DRILL_JSON_REPORT="$JSON_REPORT" \
    bash "$0" "$@" &
INNER_PID=$!
INNER_RC=0
wait "$INNER_PID" || INNER_RC=$?
if [ "$INNER_RC" -ne 0 ]; then
    exit "$INNER_RC"
fi
if [ "${KEEP:-0}" -eq 1 ]; then
    info "kept run directory: $RUN_DIR"
else
    # KEEP honored by cleanup_root after copying helper log; leave RUN_DIR for trap.
    :
fi
exit "$INNER_RC"
