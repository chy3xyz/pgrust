#!/usr/bin/env bash
# shellcheck disable=SC2329
# fault_injection_drill.sh — crash/data-safety fault-injection drill.
#
# Native PostgreSQL 18 reference path (default): starts disposable, checksummed
# clusters in a private mktemp run directory on non-default ports and unix
# sockets only, injects failures, and verifies the data-safety invariants
# ("committed not lost, uncommitted not visible") or explicit detection of
# corruption. Every mode prints a structured PASS/SKIP/FAIL result and the run
# writes markdown + JSON summaries.
#
# Modes:
#   kill9                kill -9 postmaster + children during open transaction
#   page_corruption      corrupt a heap page block (alias: torn_page)
#   wal_truncate         truncate latest WAL segment through checkpoint record
#   wal_corruption       corrupt a post-checkpoint WAL record
#   checkpoint_interrupt pending CHECKPOINT frozen then crash (postmaster kill)
#   enospc | eio | fsync explicit SKIP (no reliable unprivileged simulation)
#
# pgrust path: --target-flavor pgrust requires --experimental-pgrust and a
# built pgrust bin dir (postgres, initdb, psql, staged share/) via --pg-bin.
# The harness applies the pgrust runtime baseline (ulimit -s 65520,
# RUST_MIN_STACK=33554432, -c io_method=sync -c max_stack_depth=60000),
# adapts psql/session naming for pgrust's psql, treats kill -9 as killing the
# whole process tree (crash-supervisor parent + server-generation child), and
# explicitly SKIPs checkpoint_interrupt (in-process checkpointer thread).
# pgrust results remain experimental and are never production evidence.
#
# Exit codes: 0 success (including explicit SKIPs; overall PASS_WITH_SKIPS),
# 1 runtime/validation failure, 2 usage error, 3 pgrust path gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

ALL_MODES="kill9 page_corruption wal_truncate wal_corruption checkpoint_interrupt enospc eio fsync"
ALL_MODES_DESC="kill9, page_corruption (torn_page), wal_truncate, wal_corruption, checkpoint_interrupt, enospc, eio, fsync"

PG_BIN=${PG_BIN:-}
WORK_ROOT=${FAULT_DRILL_WORK_DIR:-}
REPORT_FILE=${FAULT_DRILL_REPORT:-}
JSON_REPORT_FILE=${FAULT_DRILL_JSON_REPORT:-}
TIMEOUT=${FAULT_DRILL_TIMEOUT:-120}
PORT_BASE=${FAULT_DRILL_PORT_BASE:-55450}
TARGET_FLAVOR=${FAULT_DRILL_TARGET_FLAVOR:-native}
EXPERIMENTAL_PGRUST=0
KEEP=0
DRY_RUN=0
REPORT_APPEND=0
MODES_SPECIFIED=0

MODE_LIST=()
MODE_COUNT=0

POSTGRES_BIN=""
INITDB_BIN=""
PSQL_BIN=""
POSTGRES_VERSION_LINE=""
PG_BIN_USE=""
PGRUST_SHARE_DIR=""
PGRUST_TZ_DIR=""
UNCOMMITTED_SETUP_SQL=""

RUN_DIR=""
MODE_DETAIL_FILE=""
SERVER_PID=""
CRASH_CHILD_COUNT=0
CRASH_CHILDREN_SURVIVED=0
CRASH_LAST_CHILD=""

STARTED_AT=""
START_EPOCH=""

RESULT_NAMES=()
RESULT_STATUSES=()
RESULT_DETAILS=()
RESULT_SECONDS=()
RESULT_COUNT=0
OVERALL_FAIL=0

# When launched as root (default postgres:18 container user), re-exec as the
# postgres user because PostgreSQL refuses to run as root.
if [ "$(id -u)" -eq 0 ]; then
    if ! id postgres >/dev/null 2>&1; then
        printf '%s: error: refusing to run as root and no postgres user exists; run as a non-root user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u postgres -- bash "$0" "$@"
    elif command -v gosu >/dev/null 2>&1; then
        exec gosu postgres bash "$0" "$@"
    else
        printf '%s: error: running as root requires runuser or gosu to drop to the postgres user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi
fi

usage() {
    cat <<'EOF'
Usage: fault_injection_drill.sh [options]

Run crash/data-safety fault-injection drills against a disposable, checksummed
PostgreSQL 18 reference cluster (or a future explicitly gated pgrust build).
Intended to run in the official postgres:18 image or on a host with official
PostgreSQL 18 server/client binaries. Never touches existing data directories.

Modes (comma-separated, repeatable --modes; default: all):
  kill9                Start cluster, commit rows after a checkpoint, hold an
                       uncommitted row in an open transaction, kill -9 the
                       postmaster and all child processes, restart and verify
                       committed rows survive and the uncommitted row is absent.
  page_corruption      Clean-shutdown, zero 64 bytes in heap block 1 of a known
                       table file (alias: torn_page), restart, and verify the
                       server detects the corrupt page via checksums instead of
                       silently returning rows.
  wal_truncate         Crash after checkpoint + committed WAL, truncate the
                       latest WAL segment through the checkpoint record, and
                       verify startup refuses recovery with a reported failure.
  wal_corruption       Crash after checkpoint + committed WAL, overwrite bytes
                       in a post-checkpoint WAL record, restart, and verify the
                       server reports WAL corruption (or refuses startup) and
                       does not silently serve the corrupted transaction.
  checkpoint_interrupt Freeze the checkpointer with SIGSTOP, issue CHECKPOINT,
                       kill -9 the postmaster and all children before the
                       checkpoint completes, restart and verify committed rows
                       survive and the uncommitted row is absent. On pgrust
                       this is an explicit SKIP: the checkpointer is an
                       in-process thread, not a freezeable child process.
  enospc               Explicit SKIP: ENOSPC needs a dedicated fault-injection
                       filesystem or privileged small mount; not simulated.
  eio                  Explicit SKIP: EIO needs dm-flakey/dm-error, scsi_debug,
                       or another fault-injection block device; not simulated.
  fsync                Explicit SKIP: fsync failure/power-loss needs block or
                       syscall fault injection; not simulated.
  all                  Expand to every mode listed above.

Options:
  --modes LIST            Comma-separated mode names (or 'all'). Repeatable.
  --pg-bin DIR            Directory with PostgreSQL server/client binaries:
                          postgres, initdb, psql (or PG_BIN). Default: dir of
                          initdb on PATH, else /usr/lib/postgresql/18/bin.
                          For pgrust, pass the built bin dir; its staged
                          share/ tree is found beside the binaries or via
                          PGRUST_PGSHAREDIR.
  --target-flavor native|pgrust
                          native (default): official PostgreSQL 18 reference.
                          pgrust: gated experimental path; requires
                          --experimental-pgrust and pgrust binaries via
                          --pg-bin. NOT production evidence.
  --experimental-pgrust   Explicit acknowledgement for --target-flavor pgrust.
                          The harness applies the pgrust runtime baseline
                          (ulimit -s 65520, RUST_MIN_STACK=33554432,
                          io_method=sync, max_stack_depth=60000) and adapts
                          psql/session naming and whole-process-tree kill; it
                          never changes pgrust product code or claims
                          production validity.
  --work-dir DIR          Writable parent directory for disposable clusters
                          (or FAULT_DRILL_WORK_DIR; default TMPDIR or /tmp).
  --report FILE           Markdown report path (or FAULT_DRILL_REPORT).
                          Default: $GITHUB_STEP_SUMMARY when set (appended),
                          else /tmp/pgrust-fault-injection-drill.md.
  --json-report FILE      JSON report path (or FAULT_DRILL_JSON_REPORT).
                          Default: sibling .json for an explicit --report,
                          else /tmp/pgrust-fault-injection-drill.json.
  --timeout SECONDS       Startup/readiness/step timeout (default 120).
  --port-base PORT        First port of the per-mode non-default range
                          (default 55450; range must not include 5432).
  --keep                  Keep this run's disposable directory/logs.
  --dry-run, --check      Validate options, tools and mode selection, print the
                          plan and write a report with every mode SKIPPED; no
                          server is started and no temporary cluster is made.
  -h, --help              Show this help.

Safety:
  - Disposable mktemp run directory under --work-dir, removed on exit unless
    --keep; server sockets are private unix sockets, listen_addresses='', trust
    auth, checksums enabled (initdb --data-checksums), non-default ports.
  - For pgrust, the runtime baseline and share env above are applied by the
    harness; pgrust initdb accepts --data-checksums and enables it by default.
  - Cleanup stops only processes started by this script.
  - Explicit SKIP modes never count as PASS; overall status is
    PASS_WITH_SKIPS when any mode is skipped.

Exit codes: 0 success (or dry-run; PASS_WITH_SKIPS included), 1 runtime/
validation failure, 2 usage error, 3 pgrust path gated. See
docs/production/fault-injection-matrix.md.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

append_mode() {
    local mode=$1
    MODE_LIST[MODE_COUNT]=$mode
    MODE_COUNT=$((MODE_COUNT + 1))
}

add_modes_spec() {
    local spec=$1 item old_ifs
    if [ -z "$spec" ]; then
        usage_error "--modes requires a non-empty comma-separated list"
    fi
    MODES_SPECIFIED=1
    old_ifs=$IFS
    IFS=','
    for item in $spec; do
        IFS=$old_ifs
        case "$item" in
            kill9) append_mode kill9 ;;
            page_corruption|torn_page) append_mode page_corruption ;;
            wal_truncate) append_mode wal_truncate ;;
            wal_corruption) append_mode wal_corruption ;;
            checkpoint_interrupt) append_mode checkpoint_interrupt ;;
            enospc) append_mode enospc ;;
            eio) append_mode eio ;;
            fsync) append_mode fsync ;;
            all)
                local m old_ifs2
                old_ifs2=$IFS
                IFS=' '
                for m in $ALL_MODES; do
                    IFS=$old_ifs2
                    append_mode "$m"
                done
                IFS=$old_ifs2
                ;;
            '')
                usage_error "--modes contains an empty mode name: '$spec'"
                ;;
            *)
                usage_error "unknown mode '$item' (valid: $ALL_MODES_DESC)"
                ;;
        esac
        IFS=','
    done
    IFS=$old_ifs
}

while [ $# -gt 0 ]; do
    case "$1" in
        --modes)
            need_value "$1" "$#"
            add_modes_spec "$2"
            shift 2
            ;;
        --modes=*)
            add_modes_spec "${1#*=}"
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN=${1#*=}
            shift
            ;;
        --target-flavor)
            need_value "$1" "$#"
            TARGET_FLAVOR=$2
            shift 2
            ;;
        --target-flavor=*)
            TARGET_FLAVOR=${1#*=}
            shift
            ;;
        --experimental-pgrust)
            EXPERIMENTAL_PGRUST=1
            shift
            ;;
        --work-dir)
            need_value "$1" "$#"
            WORK_ROOT=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_ROOT=${1#*=}
            shift
            ;;
        --report)
            need_value "$1" "$#"
            REPORT_FILE=$2
            shift 2
            ;;
        --report=*)
            REPORT_FILE=${1#*=}
            shift
            ;;
        --json-report)
            need_value "$1" "$#"
            JSON_REPORT_FILE=$2
            shift 2
            ;;
        --json-report=*)
            JSON_REPORT_FILE=${1#*=}
            shift
            ;;
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --port-base)
            need_value "$1" "$#"
            PORT_BASE=$2
            shift 2
            ;;
        --port-base=*)
            PORT_BASE=${1#*=}
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --dry-run|--check)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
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

if [ "$MODES_SPECIFIED" -eq 0 ]; then
    append_mode kill9
    append_mode page_corruption
    append_mode wal_truncate
    append_mode wal_corruption
    append_mode checkpoint_interrupt
    append_mode enospc
    append_mode eio
    append_mode fsync
fi

case "$TARGET_FLAVOR" in
    native|pgrust) ;;
    *) usage_error "--target-flavor must be native or pgrust" ;;
esac
if [ "$TARGET_FLAVOR" = pgrust ] && [ "$EXPERIMENTAL_PGRUST" -ne 1 ]; then
    printf '%s: error: pgrust fault-injection path is gated: no built pgrust binary is verified and pgrust crash/WAL/page-recovery behavior is not production-validated.\n' "$SCRIPT_NAME" >&2
    printf '%s:        Use the native PostgreSQL 18 reference drill (default), or pass --target-flavor pgrust --experimental-pgrust with --pg-bin DIR pointing at a built pgrust binary to run the explicitly experimental path.\n' "$SCRIPT_NAME" >&2
    printf '%s:        pgrust-side fault-injection remains NEEDS-VERIFICATION; see docs/production/fault-injection-matrix.md.\n' "$SCRIPT_NAME" >&2
    exit 3
fi
if [ "$TARGET_FLAVOR" = native ] && [ "$EXPERIMENTAL_PGRUST" -eq 1 ]; then
    usage_error "--experimental-pgrust requires --target-flavor pgrust"
fi
if [ "$TARGET_FLAVOR" = pgrust ]; then
    # pgrust psql ignores PGAPPNAME (it sends argv[0] as application_name),
    # so name the drill's uncommitted session explicitly in its SQL.
    UNCOMMITTED_SETUP_SQL="SET application_name = 'fault-drill-uncommitted'; "
fi

case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ]; then
    usage_error "--timeout must be >= 1"
fi

case "$PORT_BASE" in
    ''|*[!0-9]*) usage_error "--port-base must be a positive integer" ;;
esac
if [ "$PORT_BASE" -lt 1024 ] || [ "$PORT_BASE" -gt 65527 ]; then
    usage_error "--port-base must be between 1024 and 65527 (8 ports)"
fi
if [ "$PORT_BASE" -le 5432 ] && [ $((PORT_BASE + 7)) -ge 5432 ]; then
    usage_error "--port-base range $PORT_BASE-$((PORT_BASE + 7)) must not include the default PostgreSQL port 5432"
fi

if [ -z "$WORK_ROOT" ]; then
    WORK_ROOT=${TMPDIR:-/tmp}
fi
if [ ! -d "$WORK_ROOT" ] || [ ! -w "$WORK_ROOT" ]; then
    die "work directory is missing or not writable: $WORK_ROOT"
fi

if [ -z "$REPORT_FILE" ]; then
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        REPORT_FILE=$GITHUB_STEP_SUMMARY
        REPORT_APPEND=1
    else
        REPORT_FILE=/tmp/pgrust-fault-injection-drill.md
    fi
fi
if [ -z "$JSON_REPORT_FILE" ]; then
    if [ "$REPORT_APPEND" -eq 0 ]; then
        case "$REPORT_FILE" in
            *.md) JSON_REPORT_FILE="${REPORT_FILE%.md}.json" ;;
            *) JSON_REPORT_FILE="${REPORT_FILE}.json" ;;
        esac
    else
        JSON_REPORT_FILE=/tmp/pgrust-fault-injection-drill.json
    fi
fi
if [ "$REPORT_FILE" = "$JSON_REPORT_FILE" ]; then
    die "--report and --json-report must be different files"
fi
for report_dir in "$(dirname "$REPORT_FILE")" "$(dirname "$JSON_REPORT_FILE")"; do
    if [ ! -d "$report_dir" ]; then
        mkdir -p -- "$report_dir" || die "cannot create report directory: $report_dir"
    fi
    if [ ! -w "$report_dir" ]; then
        die "report directory is not writable: $report_dir"
    fi
done
if [ -e "$REPORT_FILE" ] && [ ! -w "$REPORT_FILE" ]; then
    die "report file exists and is not writable: $REPORT_FILE"
fi
if [ -e "$JSON_REPORT_FILE" ] && [ ! -w "$JSON_REPORT_FILE" ]; then
    die "JSON report file exists and is not writable: $JSON_REPORT_FILE"
fi

resolve_pg_bin() {
    local candidate=""
    if [ -n "$PG_BIN" ]; then
        if [ ! -d "$PG_BIN" ]; then
            die "--pg-bin/PG_BIN directory does not exist: $PG_BIN"
        fi
        PG_BIN_USE=$(cd "$PG_BIN" && pwd -P) || die "cannot resolve --pg-bin directory: $PG_BIN"
        return 0
    fi
    if command -v initdb >/dev/null 2>&1; then
        candidate=$(command -v initdb)
        PG_BIN_USE=$(cd "$(dirname "$candidate")" && pwd -P) || die "cannot resolve initdb directory: $candidate"
        return 0
    fi
    if [ -d /usr/lib/postgresql/18/bin ]; then
        PG_BIN_USE=$(cd /usr/lib/postgresql/18/bin && pwd -P) || die "cannot resolve /usr/lib/postgresql/18/bin"
        return 0
    fi
    die "PostgreSQL server/client tools not found (set --pg-bin/PG_BIN; need postgres, initdb, psql)"
}

tool_major() {
    local version_line=$1
    printf '%s\n' "$version_line" | sed -n 's/.*PostgreSQL[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -n 1
}

check_native_tool() {
    local label=$1 path=$2 version_line major
    if [ ! -x "$path" ]; then
        die "required PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable: $path"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for $label"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*)
            die "$label at $path reports pgrust, not official PostgreSQL $REQUIRED_PG_MAJOR: $version_line"
            ;;
    esac
    major=$(tool_major "$version_line")
    if [ -z "$major" ] || [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        die "$label at $path must be official PostgreSQL $REQUIRED_PG_MAJOR (found: $version_line)"
    fi
    printf '%s\n' "$version_line"
}

resolve_pgrust_share() {
    local candidate=""
    if [ -n "${PGRUST_PGSHAREDIR:-}" ] && [ -f "${PGRUST_PGSHAREDIR%/}/postgres.bki" ]; then
        candidate=${PGRUST_PGSHAREDIR%/}
    elif [ -f "$PG_BIN_USE/share/postgres.bki" ]; then
        candidate="$PG_BIN_USE/share"
    fi
    if [ -n "$candidate" ]; then
        PGRUST_SHARE_DIR=$(cd "$candidate" && pwd -P) || PGRUST_SHARE_DIR=$candidate
        if [ -d "$PGRUST_SHARE_DIR/timezone" ]; then
            PGRUST_TZ_DIR="$PGRUST_SHARE_DIR/timezone"
        fi
    else
        warn "pgrust share tree not found under $PG_BIN_USE/share or PGRUST_PGSHAREDIR; relying on pgrust's built-in share lookup"
    fi
}

check_pgrust_tool() {
    local label=$1 path=$2 version_line major
    if [ ! -x "$path" ]; then
        die "required tool '$label' not found or not executable: $path"
    fi
    if ! version_line=$("$path" --version 2>/dev/null); then
        die "cannot run '$path --version' for $label"
    fi
    case "$version_line" in
        *pgrust*|*PGRUST*) ;;
        *) warn "$label at $path does not report pgrust in --version ($version_line); experimental pgrust drill continues explicitly" ;;
    esac
    major=$(tool_major "$version_line")
    if [ -n "$major" ] && [ "$major" != "$REQUIRED_PG_MAJOR" ]; then
        warn "$label at $path reports PostgreSQL major $major, expected $REQUIRED_PG_MAJOR"
    fi
    printf '%s\n' "$version_line"
}

resolve_pg_bin
POSTGRES_BIN="$PG_BIN_USE/postgres"
INITDB_BIN="$PG_BIN_USE/initdb"
PSQL_BIN="$PG_BIN_USE/psql"

if [ "$TARGET_FLAVOR" = native ]; then
    POSTGRES_VERSION_LINE=$(check_native_tool postgres "$POSTGRES_BIN")
    check_native_tool initdb "$INITDB_BIN" >/dev/null
    check_native_tool psql "$PSQL_BIN" >/dev/null
else
    POSTGRES_VERSION_LINE=$(check_pgrust_tool postgres "$POSTGRES_BIN")
    check_pgrust_tool initdb "$INITDB_BIN" >/dev/null
    check_pgrust_tool psql "$PSQL_BIN" >/dev/null
    resolve_pgrust_share
    warn "experimental pgrust fault-injection path enabled; this script's native PostgreSQL 18 assertions and process-kill assumptions are NOT validated against pgrust"
fi

for basic_tool in awk dd grep sed tr wc ps; do
    if ! command -v "$basic_tool" >/dev/null 2>&1; then
        die "required basic utility not found on PATH: $basic_tool"
    fi
done

port_for_mode() {
    case "$1" in
        kill9) printf '%s' "$((PORT_BASE + 0))" ;;
        page_corruption) printf '%s' "$((PORT_BASE + 1))" ;;
        wal_truncate) printf '%s' "$((PORT_BASE + 2))" ;;
        wal_corruption) printf '%s' "$((PORT_BASE + 3))" ;;
        checkpoint_interrupt) printf '%s' "$((PORT_BASE + 4))" ;;
        enospc) printf '%s' "$((PORT_BASE + 5))" ;;
        eio) printf '%s' "$((PORT_BASE + 6))" ;;
        fsync) printf '%s' "$((PORT_BASE + 7))" ;;
        *) printf '%s' "$PORT_BASE" ;;
    esac
}

mode_description() {
    case "$1" in
        kill9) printf '%s' "kill -9 postmaster+children; verify committed rows survive and uncommitted row absent" ;;
        page_corruption) printf '%s' "corrupt heap block 1; verify checksum page failure detected" ;;
        wal_truncate) printf '%s' "truncate WAL through checkpoint record; verify startup recovery failure reported" ;;
        wal_corruption) printf '%s' "corrupt post-checkpoint WAL record; verify corruption reported and not silently served" ;;
        checkpoint_interrupt) printf '%s' "freeze checkpointer, queue CHECKPOINT, crash; verify recovery invariants" ;;
        enospc) printf '%s' "explicit SKIP: ENOSPC requires dedicated fault-injection mount/filesystem" ;;
        eio) printf '%s' "explicit SKIP: EIO requires fault-injection block device" ;;
        fsync) printf '%s' "explicit SKIP: fsync failure/power-loss requires block or syscall fault injection" ;;
        *) printf '%s' "unknown" ;;
    esac
}

# shellcheck disable=SC2329
stop_server() {
    local pid=${SERVER_PID:-}
    local i=0
    SERVER_PID=""
    if [ -z "$pid" ]; then
        return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -INT "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 75 ]; do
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

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    stop_server
    if [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ]; then
        if [ "$KEEP" -eq 1 ]; then
            info "keeping run directory: $RUN_DIR"
        else
            rm -rf -- "$RUN_DIR"
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

list_children() {
    local pid=$1 child
    if [ -r "/proc/$pid/task/$pid/children" ]; then
        tr ' ' '\n' <"/proc/$pid/task/$pid/children" 2>/dev/null | while IFS= read -r child; do
            if [ -n "$child" ]; then
                printf '%s\n' "$child"
            fi
        done
    elif command -v pgrep >/dev/null 2>&1; then
        pgrep -P "$pid" 2>/dev/null || true
    else
        ps -o pid= -P "$pid" 2>/dev/null | tr -d ' ' || true
    fi
}

process_args() {
    local pid=$1
    if [ -r "/proc/$pid/cmdline" ]; then
        tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true
    else
        ps -o args= -p "$pid" 2>/dev/null || true
    fi
}

process_state() {
    local pid=$1
    if [ -r "/proc/$pid/stat" ]; then
        awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true
    else
        ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ' || true
    fi
}

run_pgrust_initdb() {
    local data=$1 log=$2
    (
        ulimit -s 65520 2>/dev/null || true
        export RUST_MIN_STACK=33554432
        if [ -n "$PGRUST_SHARE_DIR" ]; then
            export PGRUST_PGSHAREDIR="$PGRUST_SHARE_DIR"
        fi
        if [ -n "$PGRUST_TZ_DIR" ]; then
            export PGRUST_TZDIR="$PGRUST_TZ_DIR"
        fi
        exec "$INITDB_BIN" -D "$data" --no-locale --encoding=UTF8 \
            -U postgres -A trust --data-checksums
    ) >"$log" 2>&1
}

init_cluster() {
    local data=$1 log=$2
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        if ! run_pgrust_initdb "$data" "$log"; then
            die "initdb failed (see $log): $(tail -n 1 "$log" 2>/dev/null || true)"
        fi
        return 0
    fi
    if ! "$INITDB_BIN" -D "$data" --no-locale --encoding=UTF8 \
            -U postgres -A trust --data-checksums >"$log" 2>&1; then
        die "initdb failed (see $log): $(tail -n 1 "$log" 2>/dev/null || true)"
    fi
}

start_pg_server() {
    local data=$1 sock=$2 port=$3 log=$4
    shift 4
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        (
            ulimit -s 65520 2>/dev/null || true
            export RUST_MIN_STACK=33554432
            if [ -n "$PGRUST_SHARE_DIR" ]; then
                export PGRUST_PGSHAREDIR="$PGRUST_SHARE_DIR"
            fi
            if [ -n "$PGRUST_TZ_DIR" ]; then
                export PGRUST_TZDIR="$PGRUST_TZ_DIR"
            fi
            exec "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
                -c "listen_addresses=" -c log_min_messages=log \
                -c fsync=on -c synchronous_commit=on -c log_checkpoints=on \
                -c io_method=sync -c max_stack_depth=60000 \
                "$@"
        ) >>"$log" 2>&1 &
    else
        "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
            -c "listen_addresses=" -c log_min_messages=log \
            -c fsync=on -c synchronous_commit=on -c log_checkpoints=on \
            "$@" >>"$log" 2>&1 &
    fi
    SERVER_PID=$!
}

psql_run() {
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        "$PSQL_BIN" -X "$@"
    else
        "$PSQL_BIN" -X -w "$@"
    fi
}

wait_pg_ready() {
    local sock=$1 port=$2 log=$3
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -n "${SERVER_PID:-}" ] && ! kill -0 "$SERVER_PID" 2>/dev/null; then
            printf '%s: error: disposable PostgreSQL exited before becoming ready; log tail:\n' "$SCRIPT_NAME" >&2
            tail -n 60 "$log" >&2 || true
            return 1
        fi
        if PGCONNECT_TIMEOUT=5 psql_run -h "$sock" -p "$port" \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.2
    done
    printf '%s: error: disposable PostgreSQL not ready within %ss; log tail:\n' "$SCRIPT_NAME" "$TIMEOUT" >&2
    tail -n 60 "$log" >&2 || true
    return 1
}

psql_at() {
    local sock=$1 port=$2 sql=$3
    PGCONNECT_TIMEOUT=5 psql_run -v ON_ERROR_STOP=1 \
        -h "$sock" -p "$port" -U postgres -d postgres -At -c "$sql"
}

fail_mode() {
    printf '%s\n' "$*" >"$MODE_DETAIL_FILE"
    exit 1
}

pass_mode() {
    printf '%s\n' "$*" >"$MODE_DETAIL_FILE"
    exit 0
}

# Kill the postmaster and every direct child (backends, checkpointer, io
# workers, etc.) with SIGKILL, wait for them to disappear, and record counts.
# Requires SERVER_PID set by start_pg_server (or a manually started server).
crash_postmaster() {
    local pid=${SERVER_PID:-}
    local kids c alive i
    CRASH_CHILD_COUNT=0
    CRASH_CHILDREN_SURVIVED=0
    CRASH_LAST_CHILD=""
    if [ -z "$pid" ]; then
        fail_mode "internal error: crash_postmaster called with no SERVER_PID"
    fi
    kids=$(list_children "$pid")
    SERVER_PID=""
    kill -KILL "$pid" 2>/dev/null || true
    for c in $kids; do
        kill -KILL "$c" 2>/dev/null || true
        CRASH_CHILD_COUNT=$((CRASH_CHILD_COUNT + 1))
    done
    wait "$pid" 2>/dev/null || true

    i=0
    while [ "$i" -lt 25 ]; do
        alive=""
        for c in $kids; do
            if kill -0 "$c" 2>/dev/null; then
                alive="$c"
            fi
        done
        if [ -z "$alive" ]; then
            break
        fi
        for c in $kids; do
            kill -KILL "$c" 2>/dev/null || true
        done
        sleep 0.1
        i=$((i + 1))
    done
    for c in $kids; do
        if kill -0 "$c" 2>/dev/null; then
            CRASH_CHILDREN_SURVIVED=$((CRASH_CHILDREN_SURVIVED + 1))
            CRASH_LAST_CHILD=$c
        fi
    done
}

wait_bg_exit() {
    local pid=$1 i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
}

# --- Mode: kill9 ------------------------------------------------------------

mode_kill9() {
    local dir="$RUN_DIR/kill9"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local port sock upid active out rows expected
    local deadline

    port=$(port_for_mode kill9)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$sock" "$dir"
    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "disposable cluster did not become ready"
    fi

    if ! psql_at "$sock" "$port" "CREATE TABLE public.fault_items (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.fault_items (id, note, val) VALUES (1, 'seed-committed', 10);" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed table: $(tail -n 1 "$dir/seed.log")"
    fi
    if ! psql_at "$sock" "$port" "CHECKPOINT;" >"$dir/checkpoint.log" 2>&1; then
        fail_mode "failed to checkpoint seeded table: $(tail -n 1 "$dir/checkpoint.log")"
    fi
    if ! psql_at "$sock" "$port" "INSERT INTO public.fault_items (id, note, val) VALUES (2, 'post-checkpoint-committed', 20);" >"$dir/committed.log" 2>&1; then
        fail_mode "failed to insert post-checkpoint committed row: $(tail -n 1 "$dir/committed.log")"
    fi

    PGAPPNAME=fault-drill-uncommitted psql_run \
        -h "$sock" -p "$port" -U postgres -d postgres -At \
        -c "${UNCOMMITTED_SETUP_SQL}BEGIN; INSERT INTO public.fault_items (id, note, val) VALUES (3, 'uncommitted-hidden', 30); SELECT pg_sleep(120); COMMIT;" \
        >"$dir/uncommitted.log" 2>&1 &
    upid=$!

    active=0
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        active=$(PGCONNECT_TIMEOUT=5 psql_run -h "$sock" -p "$port" \
            -U postgres -d postgres -At \
            -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'fault-drill-uncommitted' AND state = 'active'" \
            2>/dev/null || true)
        active=$(printf '%s' "$active" | tr -d '[:space:]')
        if [ "$active" = "1" ]; then
            break
        fi
        sleep 0.1
    done
    if [ "$active" != "1" ]; then
        wait_bg_exit "$upid"
        fail_mode "uncommitted transaction backend did not become active in pg_stat_activity"
    fi

    crash_postmaster
    wait_bg_exit "$upid"
    if [ "$CRASH_CHILDREN_SURVIVED" -ne 0 ]; then
        fail_mode "child process(es) survived SIGKILL (count=$CRASH_CHILDREN_SURVIVED, last=$CRASH_LAST_CHILD)"
    fi
    if [ "$TARGET_FLAVOR" = native ] && [ "$CRASH_CHILD_COUNT" -lt 1 ]; then
        fail_mode "no child processes were observed before kill -9 (cannot verify child kill/backend termination)"
    fi

    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "restart after kill -9 did not become ready"
    fi

    if ! rows=$(psql_at "$sock" "$port" "SELECT id || ':' || note || ':' || val FROM public.fault_items ORDER BY id" 2>"$dir/verify.err"); then
        fail_mode "query after kill -9 restart failed: $(tail -n 1 "$dir/verify.err")"
    fi
    expected=$(printf '1:seed-committed:10\n2:post-checkpoint-committed:20')
    if [ "$rows" != "$expected" ]; then
        fail_mode "committed/uncommitted invariant failed: got [$rows], expected [$expected]"
    fi
    if ! grep -Eq 'database system was interrupted|automatic recovery in progress|redo starts at' "$log"; then
        fail_mode "restart log has no crash-recovery evidence (expected interrupted/redo message)"
    fi
    stop_server
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        pass_mode "kill -9 whole pgrust process tree (top-level crash supervisor + $CRASH_CHILD_COUNT server-generation child) dead; active uncommitted session thread died with the server process; restart recovered committed rows 1-2 and excluded uncommitted row 3; crash-recovery log present"
    else
        pass_mode "kill -9 postmaster + $CRASH_CHILD_COUNT children (incl. active/uncommitted backend) all dead; restart recovered committed rows 1-2 and excluded uncommitted row 3; crash-recovery log present"
    fi
}

# --- Mode: page_corruption / torn_page --------------------------------------

mode_page_corruption() {
    local dir="$RUN_DIR/page_corruption"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local port sock rel file size err_rc err_msg checksum_note
    local out

    port=$(port_for_mode page_corruption)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$sock" "$dir"
    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "disposable cluster did not become ready"
    fi
    if ! psql_at "$sock" "$port" "CREATE TABLE public.fault_pages (id bigint PRIMARY KEY, pad text NOT NULL); INSERT INTO public.fault_pages SELECT i, repeat('x', 200) FROM generate_series(1, 5000) i;" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed fault_pages table: $(tail -n 1 "$dir/seed.log")"
    fi
    if ! rel=$(psql_at "$sock" "$port" "SELECT pg_relation_filepath('public.fault_pages')" 2>"$dir/rel.err"); then
        fail_mode "could not resolve heap relation filepath: $(tail -n 1 "$dir/rel.err")"
    fi
    rel=$(printf '%s' "$rel" | tr -d '[:space:]')
    stop_server

    file="$data/$rel"
    if [ ! -f "$file" ]; then
        fail_mode "heap relation file does not exist after clean shutdown: $file"
    fi
    size=$(wc -c <"$file" | tr -d '[:space:]')
    if [ "$size" -le 16384 ]; then
        fail_mode "heap relation file too small to hold block 1 (size=$size): $file"
    fi
    if ! dd if=/dev/zero bs=1 count=64 seek=$((8192 + 4096)) conv=notrunc of="$file" 2>/dev/null; then
        fail_mode "failed to zero bytes in heap block 1 of $file"
    fi

    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "restart after page corruption did not become ready (server refused startup instead of detecting page corruption via query)"
    fi
    set +e
    out=$(psql_at "$sock" "$port" "SELECT count(*) FROM public.fault_pages" 2>"$dir/query.err")
    err_rc=$?
    set -e
    if [ "$err_rc" -eq 0 ]; then
        fail_mode "corrupted heap block was silently returned: SELECT count(*) returned '$out'"
    fi
    err_msg=$(tr '\n' ' ' <"$dir/query.err" | sed 's/[[:space:]]\+/ /g')
    if ! grep -Eqi 'invalid page|page verification failed|checksum' "$dir/query.err"; then
        fail_mode "corrupted page query failed (rc=$err_rc) without page/checksum error: $err_msg"
    fi
    if ! grep -Eqi 'page verification failed|checksum' "$log"; then
        fail_mode "server log has no checksum verification failure for corrupted page (err=$err_msg)"
    fi
    checksum_note=$(grep -Ei 'page verification failed|checksum' "$log" | tail -n 1 | sed 's/^.*LOG:  //')
    stop_server
    pass_mode "zeroed 64 bytes in heap block 1 ($rel) with data checksums on; restart ready but SELECT failed rc=$err_rc ($err_msg); log: $checksum_note"
}

# --- Shared WAL setup -------------------------------------------------------

# Sets globals WAL_DIR/DATA/SOCK/LOG/PORT/REL_* for the WAL modes.
wal_prepare_cluster() {
    local name=$1 dir port
    dir="$RUN_DIR/$name"
    port=$(port_for_mode "$name")
    mkdir -p -- "$RUN_DIR/s-$port" "$dir"
    WAL_DIR=$dir
    WAL_DATA="$dir/data"
    WAL_SOCK="$RUN_DIR/s-$port"
    WAL_LOG="$dir/postgres.log"
    WAL_PORT=$port
    init_cluster "$WAL_DATA" "$dir/initdb.log"
    start_pg_server "$WAL_DATA" "$WAL_SOCK" "$WAL_PORT" "$WAL_LOG"
    if ! wait_pg_ready "$WAL_SOCK" "$WAL_PORT" "$WAL_LOG"; then
        fail_mode "disposable cluster did not become ready"
    fi
    if ! psql_at "$WAL_SOCK" "$WAL_PORT" "CREATE TABLE public.fault_wal (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.fault_wal VALUES (1, 'seed-before-checkpoint');" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed WAL table: $(tail -n 1 "$dir/seed.log")"
    fi
    if ! psql_at "$WAL_SOCK" "$WAL_PORT" "CHECKPOINT;" >"$dir/checkpoint.log" 2>&1; then
        fail_mode "failed to checkpoint WAL table: $(tail -n 1 "$dir/checkpoint.log")"
    fi
    if ! psql_at "$WAL_SOCK" "$WAL_PORT" "INSERT INTO public.fault_wal VALUES (2, 'committed-after-checkpoint'); INSERT INTO public.fault_wal SELECT g, repeat('w', 200) FROM generate_series(3, 200) g;" >"$dir/workload.log" 2>&1; then
        fail_mode "failed to write post-checkpoint WAL workload: $(tail -n 1 "$dir/workload.log")"
    fi
    if ! WAL_CKPT_INFO=$(psql_at "$WAL_SOCK" "$WAL_PORT" "SELECT checkpoint_lsn || '|' || pg_walfile_name(checkpoint_lsn) FROM pg_control_checkpoint()" 2>"$dir/ckpt.err"); then
        fail_mode "failed to read checkpoint LSN/segment: $(tail -n 1 "$dir/ckpt.err")"
    fi
    WAL_CKPT_INFO=$(printf '%s' "$WAL_CKPT_INFO" | tr -d '[:space:]')
    WAL_CKPT=${WAL_CKPT_INFO%%|*}
    WAL_SEG=${WAL_CKPT_INFO#*|}
    WAL_FILE="$WAL_DATA/pg_wal/$WAL_SEG"
    WAL_OFF_CKPT=$(( (16#${WAL_CKPT#*/}) % 16777216 ))
    WAL_LOG_LINES=$(wc -l <"$WAL_LOG" | tr -d '[:space:]')
}

wal_new_log() {
    local out=$1
    tail -n +$((WAL_LOG_LINES + 1)) "$WAL_LOG" >"$out" 2>/dev/null || true
}

# --- Mode: wal_truncate -----------------------------------------------------

mode_wal_truncate() {
    local rc res startup_err pgrust_abort_note=""
    wal_prepare_cluster wal_truncate
    if [ ! -f "$WAL_FILE" ]; then
        fail_mode "checkpoint WAL segment not found: $WAL_FILE"
    fi
    crash_postmaster
    if [ "$CRASH_CHILDREN_SURVIVED" -ne 0 ]; then
        fail_mode "child process(es) survived SIGKILL after WAL workload"
    fi
    if [ "$WAL_OFF_CKPT" -lt 16 ] || [ "$WAL_OFF_CKPT" -gt 16777100 ]; then
        fail_mode "unexpected checkpoint offset within WAL segment: $WAL_OFF_CKPT"
    fi
    # Destroy the checkpoint record (keep the segment file present but cut it
    # just after the checkpoint record start, so recovery cannot locate it).
    if ! dd if=/dev/null of="$WAL_FILE" bs=1 seek=$((WAL_OFF_CKPT + 8)) 2>/dev/null; then
        fail_mode "failed to truncate WAL segment: $WAL_FILE"
    fi

    start_pg_server "$WAL_DATA" "$WAL_SOCK" "$WAL_PORT" "$WAL_LOG"
    res=""
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            res=EXITED
            break
        fi
        if PGCONNECT_TIMEOUT=1 psql_run -h "$WAL_SOCK" -p "$WAL_PORT" \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            res=READY
            break
        fi
        sleep 0.2
    done
    if [ "$res" = READY ]; then
        stop_server
        fail_mode "server started despite truncated WAL checkpoint segment (expected recovery failure)"
    fi
    if [ "$res" != EXITED ]; then
        local stuck_pid=$SERVER_PID
        SERVER_PID=""
        kill -KILL "$stuck_pid" 2>/dev/null || true
        wait "$stuck_pid" 2>/dev/null || true
        fail_mode "server neither exited nor became ready within ${TIMEOUT}s after WAL truncation"
    fi
    set +e
    wait "$SERVER_PID" 2>/dev/null
    rc=$?
    set -e
    SERVER_PID=""
    if [ "$rc" -eq 0 ]; then
        fail_mode "server exited 0 after WAL truncation (expected nonzero recovery failure)"
    fi
    wal_new_log "$WAL_DIR/startup.log"
    if ! grep -Eqi 'PANIC:|could not locate a valid checkpoint record|invalid checkpoint record|could not read from WAL segment' "$WAL_DIR/startup.log"; then
        fail_mode "startup failed rc=$rc but log has no checkpoint/WAL recovery failure message"
    fi
    startup_err=$(grep -Ei 'PANIC:|could not locate a valid checkpoint record|invalid checkpoint record|could not read from WAL segment' "$WAL_DIR/startup.log" | tail -n 1 | sed 's/^.*: //')
    if [ "$TARGET_FLAVOR" = pgrust ] && grep -Eq 'panicked at|startup process .* terminated by signal 6' "$WAL_DIR/startup.log"; then
        pgrust_abort_note="; pgrust startup thread also panicked/aborted (Rust panic, signal 6) after reporting PANIC"
    fi
    pass_mode "checkpoint WAL segment $WAL_SEG truncated at offset $((WAL_OFF_CKPT + 8)) (through checkpoint record at $WAL_CKPT); restart exited rc=$rc as expected; log: $startup_err$pgrust_abort_note"
}

# --- Mode: wal_corruption ---------------------------------------------------

mode_wal_corruption() {
    local rc res corrupt_off corrupt_log startup_log out
    wal_prepare_cluster wal_corruption
    if [ ! -f "$WAL_FILE" ]; then
        fail_mode "checkpoint WAL segment not found: $WAL_FILE"
    fi
    crash_postmaster
    if [ "$CRASH_CHILDREN_SURVIVED" -ne 0 ]; then
        fail_mode "child process(es) survived SIGKILL after WAL workload"
    fi
    corrupt_off=$((WAL_OFF_CKPT + 2000))
    if [ "$corrupt_off" -lt 0 ] || [ "$corrupt_off" -gt 16777100 ]; then
        fail_mode "unexpected WAL corruption offset: $corrupt_off"
    fi
    if ! (dd if=/dev/zero bs=1 count=64 2>/dev/null | LC_ALL=C tr '\000' '\377' | dd of="$WAL_FILE" bs=1 seek="$corrupt_off" conv=notrunc 2>/dev/null); then
        fail_mode "failed to overwrite WAL record bytes at offset $corrupt_off in $WAL_FILE"
    fi

    start_pg_server "$WAL_DATA" "$WAL_SOCK" "$WAL_PORT" "$WAL_LOG"
    res=""
    local deadline
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            res=EXITED
            break
        fi
        if PGCONNECT_TIMEOUT=1 psql_run -h "$WAL_SOCK" -p "$WAL_PORT" \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            res=READY
            break
        fi
        sleep 0.2
    done

    if [ "$res" = EXITED ]; then
        set +e
        wait "$SERVER_PID" 2>/dev/null
        rc=$?
        set -e
        SERVER_PID=""
        if [ "$rc" -eq 0 ]; then
            fail_mode "server exited 0 after WAL corruption (expected failure or detected recovery stop)"
        fi
        wal_new_log "$WAL_DIR/startup.log"
        if ! grep -Eqi 'incorrect resource manager data checksum|invalid magic number|invalid resource manager|invalid WAL record|WAL record.*invalid|invalid.*WAL record' "$WAL_DIR/startup.log"; then
            fail_mode "startup failed rc=$rc after WAL corruption but log has no WAL corruption/checksum message"
        fi
        startup_log=$(grep -Ei 'incorrect resource manager data checksum|invalid magic number|invalid resource manager|invalid WAL record' "$WAL_DIR/startup.log" | tail -n 1 | sed 's/^.*: //')
        pass_mode "corrupted WAL record bytes at offset $corrupt_off of $WAL_SEG; restart refused with rc=$rc as expected; log: $startup_log"
    fi
    if [ "$res" != READY ]; then
        local stuck_pid=$SERVER_PID
        SERVER_PID=""
        kill -KILL "$stuck_pid" 2>/dev/null || true
        wait "$stuck_pid" 2>/dev/null || true
        fail_mode "server neither exited nor became ready within ${TIMEOUT}s after WAL corruption"
    fi

    wal_new_log "$WAL_DIR/startup.log"
    if ! grep -Eqi 'incorrect resource manager data checksum|invalid magic number|invalid resource manager|invalid WAL record|WAL record.*invalid|invalid.*WAL record' "$WAL_DIR/startup.log"; then
        stop_server
        fail_mode "server started after WAL corruption without reporting a WAL checksum/magic/record error"
    fi
    corrupt_log=$(grep -Ei 'incorrect resource manager data checksum|invalid magic number|invalid resource manager|invalid WAL record' "$WAL_DIR/startup.log" | tail -n 1 | sed 's/^.*LOG:  //')
    if ! out=$(psql_at "$WAL_SOCK" "$WAL_PORT" "SELECT count(*) || '|' || coalesce(sum(CASE WHEN id = 1 THEN 1 ELSE 0 END), 0) || '|' || coalesce(sum(CASE WHEN id = 2 THEN 1 ELSE 0 END), 0) FROM public.fault_wal" 2>"$WAL_DIR/verify.err"); then
        stop_server
        fail_mode "query after WAL corruption recovery failed: $(tail -n 1 "$WAL_DIR/verify.err")"
    fi
    out=$(printf '%s' "$out" | tr -d '[:space:]')
    stop_server
    if [ "$out" != "1|1|0" ]; then
        fail_mode "WAL corruption was not safely handled: expected pre-checkpoint seed only (1|1|0 = count|seed|post-checkpoint-committed), got $out"
    fi
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        pass_mode "corrupted 64 bytes at offset $corrupt_off of $WAL_SEG; pgrust detected WAL corruption and stopped recovery ($corrupt_log), server started with pre-checkpoint seed only (count=1, post-checkpoint transaction invisible)"
    else
        pass_mode "corrupted 64 bytes at offset $corrupt_off of $WAL_SEG; PG18 detected WAL corruption and stopped recovery ($corrupt_log), server started with pre-checkpoint seed only (count=1, post-checkpoint transaction invisible)"
    fi
}

# --- Mode: checkpoint_interrupt --------------------------------------------

mode_checkpoint_interrupt() {
    local dir="$RUN_DIR/checkpoint_interrupt"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local port sock upid ckpid args state
    local deadline active cpid ck_starts_before ck_completes_before ck_starts_after ck_completes_after
    local out expected

    if [ "$TARGET_FLAVOR" = pgrust ]; then
        printf '%s\n' "SKIP: pgrust runs the checkpointer as an in-process thread, not a separate child process; there is no checkpointer child to SIGSTOP, so the deterministic pending-checkpoint freeze cannot be injected without product fault hooks (observed process tree: top-level crash-supervisor parent + one server-generation child). Whole-process crash recovery is covered by kill9; pgrust pending/mid-checkpoint interruption remains NEEDS-VERIFICATION; not counted as PASS" >"$MODE_DETAIL_FILE"
        exit 99
    fi

    port=$(port_for_mode checkpoint_interrupt)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$sock" "$dir"
    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "disposable cluster did not become ready"
    fi
    if ! psql_at "$sock" "$port" "CREATE TABLE public.fault_ckpt (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.fault_ckpt VALUES (1, 'seed-committed', 10);" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed checkpoint table: $(tail -n 1 "$dir/seed.log")"
    fi
    if ! psql_at "$sock" "$port" "CHECKPOINT;" >"$dir/checkpoint.log" 2>&1; then
        fail_mode "failed to checkpoint seeded table: $(tail -n 1 "$dir/checkpoint.log")"
    fi
    if ! psql_at "$sock" "$port" "INSERT INTO public.fault_ckpt VALUES (2, 'post-checkpoint-committed', 20); INSERT INTO public.fault_ckpt SELECT g, repeat('c', 100), g FROM generate_series(3, 500) g;" >"$dir/committed.log" 2>&1; then
        fail_mode "failed to insert post-checkpoint workload: $(tail -n 1 "$dir/committed.log")"
    fi

    PGAPPNAME=fault-drill-uncommitted psql_run \
        -h "$sock" -p "$port" -U postgres -d postgres -At \
        -c "${UNCOMMITTED_SETUP_SQL}BEGIN; INSERT INTO public.fault_ckpt (id, note, val) VALUES (9999, 'uncommitted-hidden', 99); SELECT pg_sleep(120); COMMIT;" \
        >"$dir/uncommitted.log" 2>&1 &
    upid=$!
    active=0
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        active=$(PGCONNECT_TIMEOUT=5 psql_run -h "$sock" -p "$port" \
            -U postgres -d postgres -At \
            -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'fault-drill-uncommitted' AND state = 'active'" \
            2>/dev/null || true)
        active=$(printf '%s' "$active" | tr -d '[:space:]')
        if [ "$active" = "1" ]; then
            break
        fi
        sleep 0.1
    done
    if [ "$active" != "1" ]; then
        wait_bg_exit "$upid"
        fail_mode "uncommitted transaction backend did not become active in pg_stat_activity"
    fi

    ckpid=""
    for c in $(list_children "$SERVER_PID"); do
        args=$(process_args "$c")
        case "$args" in
            *checkpointer*)
                ckpid=$c
                break
                ;;
        esac
    done
    if [ -z "$ckpid" ]; then
        wait_bg_exit "$upid"
        fail_mode "could not identify checkpointer child of postmaster pid $SERVER_PID"
    fi
    ck_starts_before=$(grep -c 'checkpoint starting' "$log" || true)
    ck_completes_before=$(grep -c 'checkpoint complete' "$log" || true)

    kill -STOP "$ckpid" 2>/dev/null || fail_mode "failed to SIGSTOP checkpointer pid $ckpid"
    state=$(process_state "$ckpid")
    case "$state" in
        *T*) ;;
        *)
            wait_bg_exit "$upid"
            fail_mode "checkpointer pid $ckpid did not enter stopped state after SIGSTOP (state=$state)"
            ;;
    esac

    psql_at "$sock" "$port" "CHECKPOINT" >"$dir/checkpoint.log" 2>&1 &
    cpid=$!
    sleep 0.3
    if ! kill -0 "$cpid" 2>/dev/null; then
        kill -CONT "$ckpid" 2>/dev/null || true
        wait_bg_exit "$upid"
        fail_mode "CHECKPOINT did not remain pending while checkpointer was SIGSTOPped: $(tail -n 1 "$dir/checkpoint.log" 2>/dev/null || true)"
    fi
    ck_starts_after=$(grep -c 'checkpoint starting' "$log" || true)
    ck_completes_after=$(grep -c 'checkpoint complete' "$log" || true)
    if [ "$ck_starts_after" != "$ck_starts_before" ] || [ "$ck_completes_after" != "$ck_completes_before" ]; then
        kill -CONT "$ckpid" 2>/dev/null || true
        wait_bg_exit "$cpid"
        wait_bg_exit "$upid"
        fail_mode "checkpoint advanced while checkpointer was frozen (starts $ck_starts_before->$ck_starts_after, completes $ck_completes_before->$ck_completes_after)"
    fi

    crash_postmaster
    wait_bg_exit "$cpid"
    wait_bg_exit "$upid"
    if [ "$CRASH_CHILDREN_SURVIVED" -ne 0 ]; then
        fail_mode "child process(es) survived SIGKILL during checkpoint interruption (count=$CRASH_CHILDREN_SURVIVED)"
    fi
    if kill -0 "$ckpid" 2>/dev/null; then
        fail_mode "stopped checkpointer pid $ckpid survived crash"
    fi
    ck_completes_after=$(grep -c 'checkpoint complete' "$log" || true)
    if [ "$ck_completes_after" != "$ck_completes_before" ]; then
        fail_mode "pending checkpoint completed before crash (completes $ck_completes_before->$ck_completes_after)"
    fi

    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "restart after checkpoint interruption did not become ready"
    fi
    if ! out=$(psql_at "$sock" "$port" "SELECT count(*) || '|' || coalesce(sum(CASE WHEN id = 9999 THEN 1 ELSE 0 END), 0) || '|' || min(id) || '|' || max(id) FROM public.fault_ckpt" 2>"$dir/verify.err"); then
        fail_mode "query after checkpoint interruption restart failed: $(tail -n 1 "$dir/verify.err")"
    fi
    out=$(printf '%s' "$out" | tr -d '[:space:]')
    expected="500|0|1|500"
    if [ "$out" != "$expected" ]; then
        fail_mode "checkpoint-interruption invariant failed: got [$out], expected [$expected] (count|uncommitted-9999|min|max)"
    fi
    if ! grep -Eq 'database system was interrupted|redo starts at' "$log"; then
        fail_mode "restart log has no crash-recovery evidence after interrupted checkpoint"
    fi
    stop_server
    pass_mode "checkpointer pid $ckpid SIGSTOPped; CHECKPOINT queued uncompleted (starts=$ck_starts_before, completes=$ck_completes_before); crashed postmaster + $CRASH_CHILD_COUNT children incl. stopped checkpointer; restart recovered 500 committed rows, 0 uncommitted (row 9999 absent)"
}

# --- Explicit SKIP modes ----------------------------------------------------

skip_enospc() {
    printf '%s\n' "SKIP: ENOSPC not simulated - an unprivileged postgres:18 container/host has no reliable way to exhaust only the disposable PGDATA/WAL filesystem without a privileged tiny tmpfs/loop mount or fault-injection filesystem (CAP_SYS_ADMIN unavailable; host /tmp shared); requires a dedicated small-size tmpfs/loop-backed mount or dm-flonum/fault-injection FS, plus a fill workload, to assert committed-data invariants under ENOSPC; not counted as PASS" >"$MODE_DETAIL_FILE"
    exit 99
}

skip_eio() {
    printf '%s\n' "SKIP: EIO (read/write I/O error) not simulated - requires a fault-injection block device (dm-flakey/dm-error, scsi_debug, or FUSE/overlay hook) or privileged mount; unavailable inside unprivileged postgres:18 container with --network none; needs a dedicated kernel/block fault-injection harness to inject EIO on data/WAL reads/writes and verify recovery; not counted as PASS" >"$MODE_DETAIL_FILE"
    exit 99
}

skip_fsync() {
    printf '%s\n' "SKIP: fsync failure/power-loss not simulated - requires block-layer fault injection, LD_PRELOAD/syscall fault injection for fsync, or VM/power-cut harness to drop or fail fsync writes and model lost unsynced pages; unavailable/unverified in unprivileged postgres:18 container; needs a dedicated crash-consistency harness; not counted as PASS" >"$MODE_DETAIL_FILE"
    exit 99
}

mode_enospc() {
    skip_enospc
}

mode_eio() {
    skip_eio
}

mode_fsync() {
    skip_fsync
}

# --- Reporting --------------------------------------------------------------

record_result() {
    local name=$1 status=$2 detail=$3 seconds=$4
    RESULT_NAMES[RESULT_COUNT]=$name
    RESULT_STATUSES[RESULT_COUNT]=$status
    RESULT_DETAILS[RESULT_COUNT]=$detail
    RESULT_SECONDS[RESULT_COUNT]=$seconds
    RESULT_COUNT=$((RESULT_COUNT + 1))
    printf '%s: [%s] %s (%ss) - %s\n' "$SCRIPT_NAME" "$status" "$name" "$seconds" "$detail"
}

run_mode() {
    local name=$1 fn=$2
    local start end rc seconds detail
    start=$(date +%s)
    : >"$MODE_DETAIL_FILE"
    set +e
    (
        set -e
        # shellcheck disable=SC2329
        cleanup_mode() {
            local status=$?
            trap - EXIT INT TERM
            set +e
            stop_server
            exit "$status"
        }
        trap cleanup_mode EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        "$fn"
    )
    rc=$?
    set -e
    end=$(date +%s)
    seconds=$((end - start))
    detail=$(head -n 1 "$MODE_DETAIL_FILE" 2>/dev/null || true)
    if [ "$rc" -eq 0 ]; then
        if [ -z "$detail" ]; then
            detail="completed"
        fi
        record_result "$name" "PASS" "$detail" "$seconds"
    elif [ "$rc" -eq 99 ]; then
        if [ -z "$detail" ]; then
            detail="skipped"
        fi
        record_result "$name" "SKIP" "$detail" "$seconds"
    else
        OVERALL_FAIL=1
        if [ -z "$detail" ]; then
            detail="failed with exit status $rc (re-run with --keep for logs)"
        else
            detail="failed with exit status $rc: $detail (re-run with --keep for logs)"
        fi
        record_result "$name" "FAIL" "$detail" "$seconds"
    fi
}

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

overall_status() {
    local pass_count=0 skip_count=0 fail_count=0 i=0
    while [ "$i" -lt "$RESULT_COUNT" ]; do
        case "${RESULT_STATUSES[$i]}" in
            PASS) pass_count=$((pass_count + 1)) ;;
            SKIP) skip_count=$((skip_count + 1)) ;;
            *) fail_count=$((fail_count + 1)) ;;
        esac
        i=$((i + 1))
    done
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY_RUN\n'
    elif [ "$fail_count" -gt 0 ] || [ "$OVERALL_FAIL" -ne 0 ]; then
        printf 'FAIL\n'
    elif [ "$skip_count" -gt 0 ]; then
        printf 'PASS_WITH_SKIPS\n'
    else
        printf 'PASS\n'
    fi
}

emit_markdown() {
    local overall=$1 finished_utc=$2 total_seconds=$3
    local pass_count=0 skip_count=0 fail_count=0 i=0 detail
    while [ "$i" -lt "$RESULT_COUNT" ]; do
        case "${RESULT_STATUSES[$i]}" in
            PASS) pass_count=$((pass_count + 1)) ;;
            SKIP) skip_count=$((skip_count + 1)) ;;
            *) fail_count=$((fail_count + 1)) ;;
        esac
        i=$((i + 1))
    done
    printf '### Fault-injection crash/data-safety drills (%s)\n\n' "$TARGET_FLAVOR"
    printf -- '- Overall: **%s** (%s pass, %s fail, %s skip)\n' "$overall" "$pass_count" "$fail_count" "$skip_count"
    printf -- '- Started: %s\n' "$STARTED_AT"
    printf -- '- Finished: %s\n' "$finished_utc"
    printf -- '- Duration: %ss\n' "$total_seconds"
    printf -- '- PostgreSQL tools: %s (%s)\n' "$PG_BIN_USE" "$POSTGRES_VERSION_LINE"
    if [ "$TARGET_FLAVOR" = native ]; then
        printf -- '- Scope: native PostgreSQL 18 reference fault-injection drills only; no pgrust binary or pgrust runtime behavior was exercised. pgrust crash/WAL/page fault behavior remains NEEDS-VERIFICATION.\n'
    else
        printf -- '- Scope: experimental pgrust-target fault injection (NOT validated evidence); native PostgreSQL 18 reference remains the only verified path.\n'
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        printf -- '- Mode: dry-run (no servers started, no temporary cluster created)\n'
    fi
    printf '\n| Mode | Status | Seconds | Detail |\n|---|---|---|---|\n'
    i=0
    while [ "$i" -lt "$RESULT_COUNT" ]; do
        detail=$(printf '%s' "${RESULT_DETAILS[$i]}" | tr '\n|' '  ')
        printf '| %s | %s | %s | %s |\n' \
            "${RESULT_NAMES[$i]}" "${RESULT_STATUSES[$i]}" "${RESULT_SECONDS[$i]}" "$detail"
        i=$((i + 1))
    done
    printf '\n'
}

emit_json() {
    local overall=$1 finished_utc=$2 total_seconds=$3
    local i=0 sep
    printf '{\n'
    printf '  "schema_version": 1,\n'
    printf '  "kind": "fault-injection-drill",\n'
    printf '  "status": %s,\n' "$(json_escape "$overall")"
    printf '  "dry_run": %s,\n' "$(if [ "$DRY_RUN" -eq 1 ]; then printf true; else printf false; fi)"
    printf '  "target_flavor": %s,\n' "$(json_escape "$TARGET_FLAVOR")"
    printf '  "started_at_utc": %s,\n' "$(json_escape "$STARTED_AT")"
    printf '  "finished_at_utc": %s,\n' "$(json_escape "$finished_utc")"
    printf '  "duration_seconds": %s,\n' "$total_seconds"
    printf '  "pg_bin": %s,\n' "$(json_escape "$PG_BIN_USE")"
    printf '  "postgres_version": %s,\n' "$(json_escape "$POSTGRES_VERSION_LINE")"
    if [ "$TARGET_FLAVOR" = native ]; then
        printf '  "scope": %s,\n' "$(json_escape "native PostgreSQL 18 reference fault-injection drills only; no pgrust binary or pgrust runtime behavior exercised; pgrust fault behavior remains NEEDS-VERIFICATION")"
    else
        printf '  "scope": %s,\n' "$(json_escape "experimental pgrust-target fault-injection drill; NOT validated evidence; native PostgreSQL 18 reference remains the only verified path")"
    fi
    printf '  "modes": [\n'
    while [ "$i" -lt "$RESULT_COUNT" ]; do
        sep=","
        if [ "$i" -eq $((RESULT_COUNT - 1)) ]; then
            sep=""
        fi
        printf '    {"name": %s, "status": %s, "seconds": %s, "detail": %s}%s\n' \
            "$(json_escape "${RESULT_NAMES[$i]}")" \
            "$(json_escape "${RESULT_STATUSES[$i]}")" \
            "${RESULT_SECONDS[$i]}" \
            "$(json_escape "${RESULT_DETAILS[$i]}")" "$sep"
        i=$((i + 1))
    done
    printf '  ]\n'
    printf '}\n'
}

write_reports() {
    local overall=$1 finished_utc=$2 total_seconds=$3
    if [ "$REPORT_APPEND" -eq 1 ]; then
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >>"$REPORT_FILE" || return 1
    else
        emit_markdown "$overall" "$finished_utc" "$total_seconds" >"$REPORT_FILE" || return 1
        chmod 0644 "$REPORT_FILE" 2>/dev/null || true
    fi
    emit_json "$overall" "$finished_utc" "$total_seconds" >"$JSON_REPORT_FILE" || return 1
    chmod 0644 "$JSON_REPORT_FILE" 2>/dev/null || true
    info "report: $REPORT_FILE"
    info "JSON report: $JSON_REPORT_FILE"
}

STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_EPOCH=$(date +%s)

if [ "$DRY_RUN" -eq 1 ]; then
    i=0
    while [ "$i" -lt "$MODE_COUNT" ]; do
        mode=${MODE_LIST[$i]}
        record_result "$mode" "SKIP" "dry-run: would run $(mode_description "$mode"); not executed (no server started)" "0"
        i=$((i + 1))
    done
    overall=$(overall_status)
    finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    total_seconds=$(( $(date +%s) - START_EPOCH ))
    if ! write_reports "$overall" "$finished_utc" "$total_seconds"; then
        die "failed to write reports"
    fi
    exit 0
fi

RUN_DIR=$(mktemp -d "${WORK_ROOT%/}/fd.XXXXXX") || die "cannot create temporary run directory under $WORK_ROOT"
MODE_DETAIL_FILE="$RUN_DIR/mode-detail.txt"
# Keep the derived socket path within the Unix-domain socket path limit (107
# bytes on Linux, 103 on macOS): RUN_DIR uses a short fd.XXXXXX name and
# sockets live directly under RUN_DIR as s-<port>/.s.PGSQL.<port>.
if [ "${#RUN_DIR}" -gt 80 ]; then
    rm -rf -- "$RUN_DIR"
    die "work directory path is too long for private Unix sockets (run dir length ${#RUN_DIR} > 80): $WORK_ROOT; pass a shorter --work-dir"
fi
info "run directory: $RUN_DIR"
info "target flavor: $TARGET_FLAVOR ($POSTGRES_VERSION_LINE)"

i=0
while [ "$i" -lt "$MODE_COUNT" ]; do
    mode=${MODE_LIST[$i]}
    run_mode "$mode" "mode_$mode"
    i=$((i + 1))
done

overall=$(overall_status)
finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
total_seconds=$(( $(date +%s) - START_EPOCH ))
if ! write_reports "$overall" "$finished_utc" "$total_seconds"; then
    die "failed to write reports"
fi

if [ "$overall" = "FAIL" ]; then
    exit 1
fi
exit 0
