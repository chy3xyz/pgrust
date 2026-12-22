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
#   enospc               fill a small dedicated tmpfs to real ENOSPC, verify
#                        failed writes/rollback, restart after freeing space
#                        (auto-mounts tmpfs when root/privileged, or uses
#                        --enospc-dir; explicit SKIP when no small mount is
#                        available)
#   eio                  privileged loop+dm-error EIO drill with restore and
#                        restart checks; explicit SKIP when dm/loop unavailable
#   fsync                one-shot LD_PRELOAD fsync/fdatasync EIO injection on a
#                        WAL flush (pg_wal/): verify failed COMMIT/PANIC, crash
#                        restart/recovery, committed row survival. PASS requires
#                        the failed row to be absent; if the already-written WAL
#                        record is replayed after the sync error, returns explicit
#                        SKIP (not a fake PASS). Also explicit SKIP when
#                        unsupported (non-Linux, no C compiler, static server, no
#                        /proc/self/fd). Error-return only; does not simulate lost
#                        unsynced pages or a power cut.
#
# pgrust path: --target-flavor pgrust requires --experimental-pgrust and a
# built pgrust bin dir (postgres, initdb, psql, staged share/) via --pg-bin.
# The harness applies the pgrust runtime baseline (ulimit -s 65520,
# RUST_MIN_STACK=33554432, -c io_method=sync -c max_stack_depth=60000),
# adapts psql/session naming for pgrust's psql, treats kill -9 as killing the
# whole process tree (crash-supervisor parent + server-generation child), and
# drives checkpoint_interrupt through the test-only checkpointer hold hook
# (PGRUST_TEST_CHECKPOINT_HOLD marker/release handshake, since the checkpointer
# is an in-process thread); explicit SKIP when the binary lacks that hook.
# pgrust results remain experimental and are never production evidence.
#
# Exit codes: 0 success (including explicit SKIPs; overall PASS_WITH_SKIPS),
# 1 runtime/validation failure, 2 usage error, 3 pgrust path gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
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
ENOSPC_DIR=${FAULT_DRILL_ENOSPC_DIR:-}
ENOSPC_SIZE=${FAULT_DRILL_ENOSPC_SIZE:-64}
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
ENOSPC_WORK_DIR=""
ENOSPC_MOUNTED_DIR=""

STARTED_AT=""
START_EPOCH=""

RESULT_NAMES=()
RESULT_STATUSES=()
RESULT_DETAILS=()
RESULT_SECONDS=()
RESULT_COUNT=0
OVERALL_FAIL=0

# True when the command line may run the given mode (no --modes means all).
root_wants_mode() {
    local want=$1
    shift
    local arg expect=0 saw_modes=0
    for arg in "$@"; do
        if [ "$expect" -eq 1 ]; then
            expect=0
            saw_modes=1
            case ",$arg," in
                *,"$want",*|*,all,*) return 0 ;;
            esac
            continue
        fi
        case "$arg" in
            --modes)
                expect=1
                ;;
            --modes=*)
                saw_modes=1
                case ",${arg#*=}," in
                    *,"$want",*|*,all,*) return 0 ;;
                esac
                ;;
        esac
    done
    if [ "$saw_modes" -eq 0 ]; then
        return 0
    fi
    return 1
}

# Root-side helper for the eio mode: services inject_eio/restore_linear
# requests from the postgres-user drill over a request/response directory.
# The filesystem is mounted read-only by ext4 after an I/O error, so dmsetup
# and the umount/remount must run as root outside the dropped-privilege script.
#
# Recovery constraint: after dm-error + ext4 emergency_ro, restore must fully
# detach the aborted ext4 superblock (including any lazy unmount / lingering
# holders) before reloading dm-linear and remounting. Reloading the backing
# device while a stale mount or page cache is still live can replay dirty
# failed pages after restart and violate the crash-consistency invariant. The
# helper therefore retries umount, falls back to a lazy unmount only after
# waiting for all /proc holders to drain, uses --nolockfs/--noflush for the
# suspended error target (freeze_bdev on an emergency-ro ext4 returns EROFS),
# and retries the mount (with a last-resort offline e2fsck) only after the
# linear device is inactive.
eio_helper_log() {
    local log=$1
    shift
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)" "$*" >>"$log" 2>/dev/null || true
}

eio_helper_run() {
    local log=$1
    shift
    printf '+ %s\n' "$*" >>"$log" 2>&1 || true
    "$@" >>"$log" 2>&1
}

eio_helper_tail() {
    local log=$1
    tail -n 4 "$log" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//' || true
}

eio_mount_is_mounted() {
    local mnt=$1
    awk -v m="$mnt" '$2 == m { found = 1 } END { exit(found ? 0 : 1) }' /proc/mounts 2>/dev/null
}

# PIDs with an open fd/cwd/exe below the mount point (root helper can read all
# /proc entries in the container).
eio_mount_holders() {
    local mnt=$1 prefix p id link target holders=""
    prefix="${mnt%/}/"
    for p in /proc/[0-9]*; do
        [ -d "$p" ] || continue
        id=${p#/proc/}
        if [ "$id" = "$$" ]; then
            continue
        fi
        for link in "$p/cwd" "$p/root" "$p/exe" "$p"/fd/*; do
            [ -L "$link" ] || continue
            target=$(readlink "$link" 2>/dev/null || true)
            case "$target" in
                "$mnt"|"$prefix"*) holders="$holders $id" ;;
            esac
        done
    done
    printf '%s\n' "$holders" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//'
}

eio_wait_mount_released() {
    local mnt=$1 i=0 holders
    while [ "$i" -lt 60 ]; do
        if ! eio_mount_is_mounted "$mnt"; then
            holders=$(eio_mount_holders "$mnt")
            if [ -z "$holders" ]; then
                return 0
            fi
        fi
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

eio_helper_loop() {
    local base=$1 ctl=$2 dm=$3 sz=$4 node=$5 loop=$6 mnt=$7
    local req="$ctl/req" resp="$ctl/resp" cmd out log="$base/helper.log"
    : >"$log" 2>/dev/null || true
    chmod 0644 "$log" 2>/dev/null || true
    trap 'exit 0' TERM INT
    while :; do
        if [ -f "$req" ]; then
            cmd=$(cat "$req" 2>/dev/null || true)
            rm -f "$req" 2>/dev/null || true
            out="err unknown command: $cmd"
            case "$cmd" in
                inject_eio)
                    eio_helper_log "$log" "inject_eio start"
                    if eio_helper_run "$log" dmsetup suspend "$dm" && \
                       eio_helper_run "$log" dmsetup reload "$dm" --table "0 $sz error" && \
                       eio_helper_run "$log" dmsetup resume "$dm"; then
                        eio_helper_log "$log" "inject_eio ok"
                        out="ok"
                    else
                        out="err inject_eio failed: $(eio_helper_tail "$log")"
                    fi
                    ;;
                restore_linear)
                    local why="" holders="" mount_rc=0 retry i
                    eio_helper_log "$log" "restore_linear start"
                    if eio_mount_is_mounted "$mnt"; then
                        if ! eio_helper_run "$log" umount "$mnt"; then
                            # Postgres may still be tearing down after stop_server;
                            # give the kernel a brief moment, then retry.
                            retry=0
                            while [ "$retry" -lt 10 ]; do
                                sleep 0.1
                                retry=$((retry + 1))
                            done
                            if ! eio_helper_run "$log" umount "$mnt"; then
                                eio_helper_log "$log" "umount busy; falling back to lazy unmount after holder drain"
                                if ! eio_helper_run "$log" umount -l "$mnt"; then
                                    why="umount -l failed"
                                fi
                            fi
                        fi
                    fi
                    if [ -z "$why" ] && ! eio_wait_mount_released "$mnt"; then
                        holders=$(eio_mount_holders "$mnt")
                        if eio_mount_is_mounted "$mnt"; then
                            why="mount still present after unmount (holders:${holders:-none})"
                        else
                            why="stale mount holders remain after lazy unmount: ${holders:-unknown}"
                        fi
                    fi
                    if [ -z "$why" ]; then
                        # The aborted ext4 is detached; lockfs (freeze_bdev) on a
                        # read-only/ext4-error superblock fails with EROFS, so
                        # suspend without lockfs/flush and reload linear.
                        if ! eio_helper_run "$log" dmsetup suspend --nolockfs --noflush "$dm"; then
                            why="dmsetup suspend --nolockfs --noflush failed"
                        fi
                    fi
                    if [ -z "$why" ] && ! eio_helper_run "$log" dmsetup reload "$dm" --table "0 $sz linear $loop 0"; then
                        why="dmsetup reload linear failed"
                    fi
                    if [ -z "$why" ] && ! eio_helper_run "$log" dmsetup resume "$dm"; then
                        why="dmsetup resume failed"
                    fi
                    if [ -z "$why" ]; then
                        mount_rc=0
                        if ! eio_helper_run "$log" mount -t ext4 "$node" "$mnt"; then
                            # Do not hide a journal replay failure: log and retry
                            # once; an offline fsck is a last-resort filesystem
                            # metadata repair only after linear is active and no
                            # holders remain (never while the old superblock is pinned).
                            eio_helper_log "$log" "mount retry after first failure"
                            sleep 0.2
                            if ! eio_helper_run "$log" mount -t ext4 "$node" "$mnt"; then
                                eio_helper_log "$log" "mount failed twice; attempting offline e2fsck -fy"
                                if eio_helper_run "$log" e2fsck -fy "$node" && \
                                   eio_helper_run "$log" mount -t ext4 "$node" "$mnt"; then
                                    eio_helper_log "$log" "mount ok after e2fsck"
                                else
                                    mount_rc=1
                                    why="mount ext4 failed after retry and offline e2fsck"
                                fi
                            fi
                        fi
                    fi
                    if [ -z "$why" ] && [ "$mount_rc" -eq 0 ]; then
                        chown postgres:postgres "$mnt" 2>/dev/null || true
                        chmod 755 "$mnt" 2>/dev/null || true
                        eio_helper_log "$log" "restore_linear ok"
                        out="ok"
                    else
                        eio_helper_log "$log" "restore_linear failed: $why"
                        out="err restore_linear failed: $why: $(eio_helper_tail "$log")"
                    fi
                    ;;
            esac
            printf '%s\n' "$out" >"$resp.tmp" 2>/dev/null && \
                chmod 0644 "$resp.tmp" 2>/dev/null && \
                mv -f "$resp.tmp" "$resp" 2>/dev/null || true
        fi
        sleep 0.05
    done
}

# When launched as root (default postgres:18 container user), re-exec as the
# postgres user because PostgreSQL refuses to run as root. In a privileged
# container, provision a small tmpfs for enospc and a 128MB loop+dm-linear
# ext4 device (with an error-target toggle helper) for eio before dropping
# privileges. Best effort: unprivileged containers simply explicit-SKIP those
# modes with the setup reason.
if [ "$(id -u)" -eq 0 ]; then
    if ! id postgres >/dev/null 2>&1; then
        printf '%s: error: refusing to run as root and no postgres user exists; run as a non-root user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi
    if ! command -v runuser >/dev/null 2>&1 && ! command -v gosu >/dev/null 2>&1; then
        printf '%s: error: running as root requires runuser or gosu to drop to the postgres user\n' "$SCRIPT_NAME" >&2
        exit 1
    fi

    enospc_auto_mount=""
    if [ -z "${FAULT_DRILL_ENOSPC_DIR:-}" ] && root_wants_mode enospc "$@"; then
        if command -v mount >/dev/null 2>&1; then
            enospc_auto_mount=$(mktemp -d "${TMPDIR:-/tmp}/fd-enospc.XXXXXX" 2>/dev/null || true)
            if [ -n "$enospc_auto_mount" ] && \
                    mount -t tmpfs -o "size=${FAULT_DRILL_ENOSPC_SIZE:-64}m" tmpfs "$enospc_auto_mount" 2>/dev/null; then
                chown postgres "$enospc_auto_mount" 2>/dev/null || true
                export FAULT_DRILL_ENOSPC_DIR="$enospc_auto_mount"
            else
                if [ -n "$enospc_auto_mount" ]; then
                    rmdir "$enospc_auto_mount" 2>/dev/null || true
                fi
                enospc_auto_mount=""
            fi
        fi
    fi

    eio_base=""
    eio_loop=""
    eio_dm=""
    eio_node=""
    eio_mnt=""
    eio_ctl=""
    eio_sz=""
    eio_helper_pid=""
    eio_setup_error=""
    if [ -z "${FAULT_DRILL_EIO_DIR:-}" ] && root_wants_mode eio "$@"; then
        eio_missing=""
        for eio_tool in dmsetup losetup mkfs.ext4 mount umount blockdev mknod awk; do
            if ! command -v "$eio_tool" >/dev/null 2>&1; then
                eio_missing="$eio_missing $eio_tool"
            fi
        done
        if [ -n "$eio_missing" ]; then
            eio_setup_error="missing privileged tool(s):$eio_missing"
        elif [ ! -e /dev/mapper/control ]; then
            eio_setup_error="device-mapper control node /dev/mapper/control unavailable"
        elif ! command -v fallocate >/dev/null 2>&1 && ! command -v dd >/dev/null 2>&1; then
            eio_setup_error="dd/fallocate unavailable for loop backing file"
        else
            eio_base=$(mktemp -d "${TMPDIR:-/tmp}/fd-eio.XXXXXX" 2>/dev/null || true)
            if [ -z "$eio_base" ]; then
                eio_setup_error="cannot create temporary directory for loop device"
            else
                chmod 755 "$eio_base" 2>/dev/null || true
                eio_dm="fd-eio-$$-$RANDOM"
                eio_mnt="$eio_base/mnt"
                eio_ctl="$eio_base/ctl"
                mkdir -p -- "$eio_mnt" "$eio_ctl" 2>/dev/null || true
                if ! (dd if=/dev/zero of="$eio_base/disk.img" bs=1M count=128 >/dev/null 2>"$eio_base/setup.err") || \
                   ! eio_loop=$(losetup -f --show "$eio_base/disk.img" 2>>"$eio_base/setup.err") || \
                   ! eio_sz=$(blockdev --getsz "$eio_loop" 2>>"$eio_base/setup.err") || \
                   ! dmsetup create "$eio_dm" --table "0 $eio_sz linear $eio_loop 0" >>"$eio_base/setup.err" 2>&1; then
                    eio_setup_error="setup failed: $(tail -n 1 "$eio_base/setup.err" 2>/dev/null || true)"
                else
                    eio_maj=$(awk '/device-mapper/ {print $1; exit}' /proc/devices 2>/dev/null || true)
                    eio_min=$(dmsetup info -c --noheadings -o minor "$eio_dm" 2>/dev/null | tr -d ' \t' || true)
                    eio_node="/dev/fd-eio-$$-$RANDOM"
                    if [ -z "$eio_maj" ] || [ -z "$eio_min" ] || \
                       ! mknod "$eio_node" b "$eio_maj" "$eio_min" 2>>"$eio_base/setup.err" || \
                       ! chmod 660 "$eio_node" 2>>"$eio_base/setup.err" || \
                       ! mkfs.ext4 -q -F "$eio_node" >>"$eio_base/setup.err" 2>&1 || \
                       ! mount -t ext4 "$eio_node" "$eio_mnt" >>"$eio_base/setup.err" 2>&1; then
                        eio_setup_error="filesystem setup failed: $(tail -n 1 "$eio_base/setup.err" 2>/dev/null || true)"
                    else
                        chown postgres:postgres "$eio_mnt" 2>/dev/null || true
                        chmod 777 "$eio_ctl" 2>/dev/null || true
                        ( eio_helper_loop "$eio_base" "$eio_ctl" "$eio_dm" "$eio_sz" "$eio_node" "$eio_loop" "$eio_mnt" ) &
                        eio_helper_pid=$!
                        export FAULT_DRILL_EIO_DIR="$eio_mnt"
                        export FAULT_DRILL_EIO_CTL="$eio_ctl"
                    fi
                fi
            fi
        fi
        if [ -n "$eio_setup_error" ]; then
            export FAULT_DRILL_EIO_SETUP_ERROR="$eio_setup_error"
        fi
    fi

    root_cleanup_enospc() {
        set +e
        if [ -n "${enospc_auto_mount:-}" ]; then
            umount "$enospc_auto_mount" 2>/dev/null || umount -l "$enospc_auto_mount" 2>/dev/null || true
            rmdir "$enospc_auto_mount" 2>/dev/null || true
            enospc_auto_mount=""
        fi
    }
    root_cleanup_eio() {
        set +e
        local i=0
        if [ -n "${eio_helper_pid:-}" ]; then
            kill -TERM "$eio_helper_pid" 2>/dev/null || true
            wait "$eio_helper_pid" 2>/dev/null || true
            eio_helper_pid=""
        fi
        if [ -n "${eio_mnt:-}" ]; then
            umount "$eio_mnt" 2>/dev/null || umount -l "$eio_mnt" 2>/dev/null || true
        fi
        if [ -n "${eio_dm:-}" ]; then
            while [ "$i" -lt 20 ]; do
                dmsetup remove "$eio_dm" 2>/dev/null && break
                dmsetup remove -f "$eio_dm" 2>/dev/null && break
                i=$((i + 1))
                sleep 0.1
            done
            eio_dm=""
        fi
        if [ -n "${eio_loop:-}" ]; then
            i=0
            while [ "$i" -lt 20 ]; do
                losetup -d "$eio_loop" 2>/dev/null && break
                i=$((i + 1))
                sleep 0.1
            done
            eio_loop=""
        fi
        if [ -n "${eio_node:-}" ] && [ -e "$eio_node" ]; then
            rm -f -- "$eio_node" 2>/dev/null || true
            eio_node=""
        fi
        if [ -n "${eio_base:-}" ]; then
            rm -rf -- "$eio_base" 2>/dev/null || true
            eio_base=""
        fi
    }

    need_root_wrapper=0
    if [ -n "$enospc_auto_mount" ] || [ -n "$eio_base" ] || [ -n "$eio_setup_error" ]; then
        need_root_wrapper=1
    fi
    if [ "$need_root_wrapper" -eq 1 ]; then
        root_cleanup_all() {
            root_cleanup_eio
            root_cleanup_enospc
        }
        trap 'root_cleanup_all' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        set +e
        if command -v runuser >/dev/null 2>&1; then
            runuser -u postgres -- env \
                FAULT_DRILL_ENOSPC_DIR="${FAULT_DRILL_ENOSPC_DIR:-}" \
                FAULT_DRILL_EIO_DIR="${FAULT_DRILL_EIO_DIR:-}" \
                FAULT_DRILL_EIO_CTL="${FAULT_DRILL_EIO_CTL:-}" \
                FAULT_DRILL_EIO_HELPER_LOG="${eio_base:+$eio_base/helper.log}" \
                FAULT_DRILL_EIO_SETUP_ERROR="${FAULT_DRILL_EIO_SETUP_ERROR:-}" \
                bash "$0" "$@"
            rc=$?
        else
            env \
                FAULT_DRILL_ENOSPC_DIR="${FAULT_DRILL_ENOSPC_DIR:-}" \
                FAULT_DRILL_EIO_DIR="${FAULT_DRILL_EIO_DIR:-}" \
                FAULT_DRILL_EIO_CTL="${FAULT_DRILL_EIO_CTL:-}" \
                FAULT_DRILL_EIO_HELPER_LOG="${eio_base:+$eio_base/helper.log}" \
                FAULT_DRILL_EIO_SETUP_ERROR="${FAULT_DRILL_EIO_SETUP_ERROR:-}" \
                gosu postgres bash "$0" "$@"
            rc=$?
        fi
        set -e
        root_cleanup_all
        trap - EXIT INT TERM
        exit "$rc"
    fi
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u postgres -- bash "$0" "$@"
    fi
    exec gosu postgres bash "$0" "$@"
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
                       the checkpointer is an in-process thread, so the mode
                       uses the test-only PGRUST_TEST_CHECKPOINT_HOLD marker/
                       release hook (explicit SKIP if the binary lacks it).
  enospc               Fill a small dedicated tmpfs with real data until
                       ENOSPC, then verify failed writes/temp sort error cleanly,
                       partial transactions roll back, server remains usable or
                       restarts cleanly after freeing space, and committed rows
                       survive with no silent truncation/corruption. Uses a
                       small tmpfs auto-mounted when running as root in a
                       privileged container, or --enospc-dir/FAULT_DRILL_ENOSPC_DIR
                       pointing at a pre-mounted tmpfs (48-256 MB); otherwise an
                       explicit SKIP with the exact reason (never a fake PASS).
  eio                  Real EIO drill on a privileged loop-backed ext4 over a
                       device-mapper linear target; switch the target to dm-error
                       while running, verify the failed transaction does not
                       commit, the server reports the I/O error (and may abort),
                       then restore the linear target, remount, restart and
                       verify committed rows survive and the failed row is
                       absent. Auto-provisioned when running as root in a
                       privileged container with dmsetup/losetup/mkfs.ext4 and
                       loop/device-mapper access (128 MB loop file under TMPDIR);
                       otherwise an explicit SKIP with the setup reason.
  fsync                Build a small LD_PRELOAD shim (scripts/ops/fsync_fault_shim.c)
                       and arm a one-shot EIO error return on the next WAL
                       fdatasync/fsync (pg_wal/) during COMMIT. Verify the
                       transaction fails (nonzero/PANIC), the server crash-
                       restarts or exits controlled, committed row 1 survives
                       recovery, and check failed row 2. PASS requires row 2
                       absent; if the already-written WAL record for row 2 is
                       replayed after the sync error, result is explicit SKIP
                       with evidence (ambiguous outcome; not a fake PASS).
                       Unsupported environments (non-Linux, no C compiler,
                       static binary, no /proc/self/fd) are also explicit SKIP.
                       Error-return only: does not simulate lost unsynced
                       pages, torn writes, or a power cut.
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
  --enospc-dir DIR        Existing writable directory on a small filesystem
                          (ideally a tmpfs mount, total <= 1 GiB) used only for
                          the enospc mode's disposable PGDATA and fill file
                          (or FAULT_DRILL_ENOSPC_DIR). The mode refuses to fill
                          a filesystem larger than 1 GiB.
  --enospc-size MB        Size of the tmpfs auto-mounted for enospc when
                          running as root in a privileged container (or
                          FAULT_DRILL_ENOSPC_SIZE; default 64, range 48-1024).
                          Must leave room for initdb (~40 MB) plus fill space.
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
        --enospc-dir)
            need_value "$1" "$#"
            ENOSPC_DIR=$2
            shift 2
            ;;
        --enospc-dir=*)
            ENOSPC_DIR=${1#*=}
            shift
            ;;
        --enospc-size)
            need_value "$1" "$#"
            ENOSPC_SIZE=$2
            shift 2
            ;;
        --enospc-size=*)
            ENOSPC_SIZE=${1#*=}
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
case "$ENOSPC_SIZE" in
    ''|*[!0-9]*) usage_error "--enospc-size/FAULT_DRILL_ENOSPC_SIZE must be a positive integer (MB)" ;;
esac
if [ "$ENOSPC_SIZE" -lt 48 ] || [ "$ENOSPC_SIZE" -gt 1024 ]; then
    usage_error "--enospc-size must be between 48 and 1024 MB"
fi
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
        checkpoint_interrupt) printf '%s' "freeze checkpointer (native SIGSTOP; pgrust test hold hook), queue CHECKPOINT, crash; verify recovery invariants" ;;
        enospc) printf '%s' "fill small tmpfs to ENOSPC, verify failed write/rollback/temp error and clean restart after freeing space (SKIP when no small mount available)" ;;
        eio) printf '%s' "dm-error EIO on loop-backed ext4; verify failed tx not committed, recovery after restoring linear (SKIP when privileged dm/loop unavailable)" ;;
        fsync) printf '%s' "one-shot LD_PRELOAD WAL fdatasync/fsync EIO during COMMIT; verify PANIC/failed tx, crash recovery, committed-row survival and failed-row absence (SKIP when unsupported or failed WAL record is replayed after the sync error; error-return only, not power loss)" ;;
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
    if [ -n "${ENOSPC_WORK_DIR:-}" ] && [ -d "$ENOSPC_WORK_DIR" ]; then
        rm -rf -- "$ENOSPC_WORK_DIR" 2>/dev/null || true
    fi
    if [ -n "${ENOSPC_MOUNTED_DIR:-}" ]; then
        umount -- "$ENOSPC_MOUNTED_DIR" 2>/dev/null || true
        rmdir -- "$ENOSPC_MOUNTED_DIR" 2>/dev/null || true
    fi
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
    local preload=${FAULT_DRILL_PRELOAD_SO:-}
    local fsync_trigger=${FAULT_DRILL_FSYNC_TRIGGER:-}
    local fsync_match=${FAULT_DRILL_FSYNC_PATH_MATCH:-}
    local fsync_log=${FAULT_DRILL_FSYNC_LOG:-}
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
            if [ -n "$preload" ]; then
                export LD_PRELOAD="$preload"
                export FAULT_DRILL_FSYNC_TRIGGER="$fsync_trigger"
                export FAULT_DRILL_FSYNC_PATH_MATCH="$fsync_match"
                export FAULT_DRILL_FSYNC_LOG="$fsync_log"
            fi
            exec "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
                -c "listen_addresses=" -c log_min_messages=log \
                -c fsync=on -c synchronous_commit=on -c log_checkpoints=on \
                -c io_method=sync -c max_stack_depth=60000 \
                "$@"
        ) >>"$log" 2>&1 &
    else
        if [ -n "$preload" ]; then
            env LD_PRELOAD="$preload" \
                FAULT_DRILL_FSYNC_TRIGGER="$fsync_trigger" \
                FAULT_DRILL_FSYNC_PATH_MATCH="$fsync_match" \
                FAULT_DRILL_FSYNC_LOG="$fsync_log" \
                "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
                -c "listen_addresses=" -c log_min_messages=log \
                -c fsync=on -c synchronous_commit=on -c log_checkpoints=on \
                "$@" >>"$log" 2>&1 &
        else
            "$POSTGRES_BIN" -D "$data" -k "$sock" -p "$port" \
                -c "listen_addresses=" -c log_min_messages=log \
                -c fsync=on -c synchronous_commit=on -c log_checkpoints=on \
                "$@" >>"$log" 2>&1 &
        fi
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
ENOSPC_WORK_DIR=""
ENOSPC_MOUNTED_DIR=""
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
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        if grep -Eq 'panicked at|panicked while processing panic|Box<dyn Any>' "$WAL_DIR/startup.log"; then
            fail_mode "pgrust startup failure emitted Rust panic/double-panic diagnostics: $(grep -E 'panicked at|panicked while processing panic|Box<dyn Any>' "$WAL_DIR/startup.log" | head -n 1)"
        fi
        if grep -Eq 'startup process .* terminated by signal 6' "$WAL_DIR/startup.log"; then
            pgrust_abort_note="; pgrust startup process terminated by signal 6 (controlled abort) after reporting PANIC"
        fi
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

wait_for_checkpoint_hold() {
    local marker=$1 pid=$2 timeout=$3 deadline
    deadline=$(( $(date +%s) + timeout ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -f "$marker" ]; then
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            return 1
        fi
        sleep 0.05
    done
    return 1
}

wait_for_marker_removed() {
    local marker=$1 timeout=$2 deadline
    deadline=$(( $(date +%s) + timeout ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ ! -e "$marker" ]; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

mode_checkpoint_interrupt_pgrust() {
    local dir="$RUN_DIR/checkpoint_interrupt"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local hold="$dir/checkpoint-hold"
    local marker="$hold/checkpointer.held"
    local release="$hold/checkpointer.release"
    local port sock upid active cpid deadline
    local ck_starts_before ck_completes_before ck_starts_after ck_completes_after
    local out expected hold_timeout_ms baseline_marker pending_marker

    if ! grep -aq 'PGRUST_TEST_CHECKPOINT_HOLD' "$POSTGRES_BIN" 2>/dev/null; then
        printf '%s\n' "SKIP: pgrust binary $POSTGRES_BIN does not contain the PGRUST_TEST_CHECKPOINT_HOLD checkpointer test hook (older artifact); rebuild pgrust and rerun; not counted as PASS" >"$MODE_DETAIL_FILE"
        exit 99
    fi

    port=$(port_for_mode checkpoint_interrupt)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$sock" "$dir" "$hold"
    init_cluster "$data" "$dir/initdb.log"

    hold_timeout_ms=$(( TIMEOUT * 1000 ))
    if [ "$hold_timeout_ms" -lt 5000 ]; then
        hold_timeout_ms=5000
    fi
    if [ "$hold_timeout_ms" -gt 600000 ]; then
        hold_timeout_ms=600000
    fi
    export PGRUST_TEST_CHECKPOINT_HOLD="$hold"
    export PGRUST_TEST_CHECKPOINT_HOLD_TIMEOUT_MS="$hold_timeout_ms"
    start_pg_server "$data" "$sock" "$port" "$log"
    unset PGRUST_TEST_CHECKPOINT_HOLD PGRUST_TEST_CHECKPOINT_HOLD_TIMEOUT_MS
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "disposable cluster did not become ready"
    fi
    if ! psql_at "$sock" "$port" "CREATE TABLE public.fault_ckpt (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); INSERT INTO public.fault_ckpt VALUES (1, 'seed-committed', 10);" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed checkpoint table: $(tail -n 1 "$dir/seed.log")"
    fi

    # Baseline checkpoint: the hold hook must park the checkpointer at the
    # marker; release it and verify the checkpoint completes normally.
    psql_at "$sock" "$port" "CHECKPOINT;" >"$dir/baseline_checkpoint.log" 2>&1 &
    cpid=$!
    if ! wait_for_checkpoint_hold "$marker" "$cpid" "$TIMEOUT"; then
        wait_bg_exit "$cpid"
        fail_mode "pgrust checkpointer did not park at PGRUST_TEST_CHECKPOINT_HOLD for the baseline checkpoint (hook missing, checkpointer stalled, or marker write failed; see $log)"
    fi
    sleep 0.2
    if ! kill -0 "$cpid" 2>/dev/null; then
        fail_mode "baseline CHECKPOINT completed while checkpointer was held at $marker"
    fi
    baseline_marker=$(tr '\n' ' ' <"$marker" 2>/dev/null | sed 's/[[:space:]]*$//' || true)
    : >"$release"
    if ! wait "$cpid"; then
        fail_mode "baseline CHECKPOINT failed after releasing checkpoint hold: $(tail -n 1 "$dir/baseline_checkpoint.log" 2>/dev/null || true)"
    fi
    if ! wait_for_marker_removed "$marker" 5; then
        fail_mode "checkpointer hold marker $marker was not cleaned after release"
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

    ck_starts_before=$(grep -c 'checkpoint starting' "$log" || true)
    ck_completes_before=$(grep -c 'checkpoint complete' "$log" || true)

    psql_at "$sock" "$port" "CHECKPOINT" >"$dir/checkpoint.log" 2>&1 &
    cpid=$!
    if ! wait_for_checkpoint_hold "$marker" "$cpid" "$TIMEOUT"; then
        wait_bg_exit "$cpid"
        wait_bg_exit "$upid"
        fail_mode "pgrust checkpointer did not park at PGRUST_TEST_CHECKPOINT_HOLD for the pending CHECKPOINT (see $log)"
    fi
    sleep 0.3
    if ! kill -0 "$cpid" 2>/dev/null; then
        fail_mode "CHECKPOINT did not remain pending while checkpointer was held at $marker: $(tail -n 1 "$dir/checkpoint.log" 2>/dev/null || true)"
    fi
    if [ ! -f "$marker" ]; then
        fail_mode "checkpoint hold marker disappeared while CHECKPOINT was expected pending"
    fi
    pending_marker=$(tr '\n' ' ' <"$marker" 2>/dev/null | sed 's/[[:space:]]*$//' || true)
    if [ "$pending_marker" = "$baseline_marker" ]; then
        fail_mode "checkpoint hold marker did not advance between baseline and pending checkpoints (marker: $pending_marker)"
    fi
    ck_starts_after=$(grep -c 'checkpoint starting' "$log" || true)
    ck_completes_after=$(grep -c 'checkpoint complete' "$log" || true)
    if [ "$ck_starts_after" != "$ck_starts_before" ] || [ "$ck_completes_after" != "$ck_completes_before" ]; then
        wait_bg_exit "$cpid"
        wait_bg_exit "$upid"
        fail_mode "checkpoint advanced while checkpointer was held (starts $ck_starts_before->$ck_starts_after, completes $ck_completes_before->$ck_completes_after)"
    fi

    crash_postmaster
    wait_bg_exit "$cpid"
    wait_bg_exit "$upid"
    if [ "$CRASH_CHILDREN_SURVIVED" -ne 0 ]; then
        fail_mode "child process(es) survived SIGKILL during checkpoint interruption (count=$CRASH_CHILDREN_SURVIVED)"
    fi
    if [ ! -f "$marker" ]; then
        fail_mode "checkpoint hold marker disappeared before crash (checkpoint was not held at kill time)"
    fi
    ck_completes_after=$(grep -c 'checkpoint complete' "$log" || true)
    if [ "$ck_completes_after" != "$ck_completes_before" ]; then
        fail_mode "pending checkpoint completed before crash (completes $ck_completes_before->$ck_completes_after)"
    fi

    unset PGRUST_TEST_CHECKPOINT_HOLD PGRUST_TEST_CHECKPOINT_HOLD_TIMEOUT_MS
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
    pass_mode "pgrust checkpointer thread parked at PGRUST_TEST_CHECKPOINT_HOLD marker (baseline: $baseline_marker; pending: $pending_marker); pending CHECKPOINT queued uncompleted (starts=$ck_starts_before, completes=$ck_completes_before); crashed postmaster + $CRASH_CHILD_COUNT children; restart recovered 500 committed rows, 0 uncommitted (row 9999 absent)"
}

mode_checkpoint_interrupt() {
    local dir="$RUN_DIR/checkpoint_interrupt"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local port sock upid ckpid args state
    local deadline active cpid ck_starts_before ck_completes_before ck_starts_after ck_completes_after
    local out expected

    if [ "$TARGET_FLAVOR" = pgrust ]; then
        mode_checkpoint_interrupt_pgrust
        return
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
    local reason=""
    if [ -n "${RUN_DIR:-}" ] && [ -s "$RUN_DIR/enospc/mount.err" ]; then
        reason=" (mount error: $(short_err "$RUN_DIR/enospc/mount.err"))"
    fi
    printf '%s\n' "SKIP: ENOSPC not simulated - no small dedicated writable filesystem/tmpfs available: --enospc-dir/FAULT_DRILL_ENOSPC_DIR is unset and the current user cannot mount tmpfs (CAP_SYS_ADMIN unavailable; shared host /tmp is too large to fill safely)${reason}. Run as root in a privileged container (the script auto-mounts a ${ENOSPC_SIZE}MB tmpfs), or pre-mount a 48-256MB tmpfs and pass --enospc-dir DIR; not counted as PASS" >"$MODE_DETAIL_FILE"
    exit 99
}

skip_eio() {
    local reason=""
    if [ -n "${FAULT_DRILL_EIO_SETUP_ERROR:-}" ]; then
        reason=" (privileged setup probe: $FAULT_DRILL_EIO_SETUP_ERROR)"
    fi
    printf '%s\n' "SKIP: EIO (read/write I/O error) not simulated - the privileged loop+device-mapper EIO path is unavailable${reason}. The eio mode requires root in a privileged container with loop devices, /dev/mapper/control, dmsetup, losetup, and mkfs.ext4 (it auto-provisions a 128MB loop-backed ext4 over dm-linear and toggles the dm error target), or a dedicated block fault-injection lab (dm-flakey/scsi_debug); not counted as PASS" >"$MODE_DETAIL_FILE"
    exit 99
}

skip_fsync() {
    local reason=${1:-}
    if [ -n "$reason" ]; then
        reason=" ($reason)"
    fi
    printf '%s\n' "SKIP: fsync/fdatasync syscall failure not simulated - the LD_PRELOAD WAL-fsync error-return drill needs Linux, /proc/self/fd, a C compiler (cc/gcc) for scripts/ops/fsync_fault_shim.c, and a dynamically linked server${reason}; not counted as PASS. This shim only injects one EIO error return during a WAL sync flush; it does not model lost unsynced pages, torn writes, or a power cut (hardware/VM lab remains required)" >"$MODE_DETAIL_FILE"
    exit 99
}

# --- Mode: enospc -----------------------------------------------------------

# True while the disposable server process is alive (not exited/zombie).
server_running() {
    local pid=${SERVER_PID:-} state
    if [ -z "$pid" ]; then
        return 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    state=$(process_state "$pid")
    case "$state" in
        Z*) return 1 ;;
    esac
    return 0
}

# Reap an exited server and return its exit status in ENOSPC_SERVER_RC.
reap_dead_server() {
    local pid=${SERVER_PID:-}
    ENOSPC_SERVER_RC="unknown"
    if [ -z "$pid" ]; then
        return 0
    fi
    SERVER_PID=""
    set +e
    wait "$pid" 2>/dev/null
    ENOSPC_SERVER_RC=$?
    set -e
}

err_is_enospc() {
    grep -Eqi 'No space left on device|ENOSPC|disk is full|disk full|not enough space' "$1"
}

short_err() {
    tr '\n' ' ' <"$1" 2>/dev/null | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//' | cut -c1-240
}

mode_enospc() {
    local dir="$RUN_DIR/enospc"
    local port sock log work data fill
    local total_kb avail_kb fill_kb fill_rc fill_size
    local tx_full_rc tx_full_err sort_rc sort_err atomic_rc atomic_err
    local ids_out after_full_visible="" sort_note="" atomic_note="" server_note="" crash_note=""
    local post_check_note="" expected

    port=$(port_for_mode enospc)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$dir" "$sock"

    if [ -z "$ENOSPC_DIR" ]; then
        local mnt="$RUN_DIR/enospc-mnt"
        mkdir -p -- "$mnt" 2>/dev/null || true
        if command -v mount >/dev/null 2>&1 && \
                mount -t tmpfs -o "size=${ENOSPC_SIZE}m" tmpfs "$mnt" 2>"$dir/mount.err"; then
            ENOSPC_MOUNTED_DIR=$mnt
            ENOSPC_DIR=$mnt
        else
            rmdir -- "$mnt" 2>/dev/null || true
            skip_enospc
        fi
    fi
    if [ ! -d "$ENOSPC_DIR" ] || [ ! -w "$ENOSPC_DIR" ]; then
        fail_mode "enospc target directory is missing or not writable: $ENOSPC_DIR"
    fi
    total_kb=$(df -Pk "$ENOSPC_DIR" 2>/dev/null | awk 'NR==2 {print $2}')
    avail_kb=$(df -Pk "$ENOSPC_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
    case "$total_kb" in
        ''|*[!0-9]*) fail_mode "cannot determine filesystem size for enospc target: $ENOSPC_DIR" ;;
    esac
    if [ "$total_kb" -gt 1048576 ]; then
        fail_mode "refusing to fill enospc target filesystem (${total_kb}KB total > 1048576KB limit): $ENOSPC_DIR; pass a dedicated tmpfs mount (48-256MB) via --enospc-dir/FAULT_DRILL_ENOSPC_DIR"
    fi
    if [ "$avail_kb" -lt 45056 ]; then
        fail_mode "enospc target filesystem has only ${avail_kb}KB free; need >= 45056KB free before initdb on $ENOSPC_DIR (a 48MB+ tmpfs)"
    fi

    work="$ENOSPC_DIR/fd-enospc-$$"
    ENOSPC_WORK_DIR=$work
    data="$work/data"
    fill="$work/fill.bin"
    log="$dir/postgres.log"
    mkdir -p -- "$work" || fail_mode "cannot create enospc work dir under $ENOSPC_DIR"
    info "enospc: target filesystem $ENOSPC_DIR total=${total_kb}KB avail=${avail_kb}KB"

    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "enospc cluster did not become ready"
    fi

    if ! psql_at "$sock" "$port" "CREATE TABLE public.fault_enospc (id bigint PRIMARY KEY, note text NOT NULL, val integer NOT NULL); ALTER TABLE public.fault_enospc ALTER COLUMN note SET STORAGE EXTERNAL; INSERT INTO public.fault_enospc VALUES (1, 'committed-before-full', 10);" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed fault_enospc table: $(tail -n 1 "$dir/seed.log" 2>/dev/null || true)"
    fi
    if ! psql_at "$sock" "$port" "CHECKPOINT;" >"$dir/checkpoint.log" 2>&1; then
        fail_mode "failed to checkpoint seeded enospc table: $(tail -n 1 "$dir/checkpoint.log" 2>/dev/null || true)"
    fi

    # Fill the small filesystem until the kernel reports ENOSPC.
    set +e
    dd if=/dev/zero of="$fill" bs=64k >"$dir/fill.out" 2>"$dir/fill.err"
    fill_rc=$?
    set -e
    fill_kb=$(df -Pk "$ENOSPC_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
    fill_size=$(wc -c <"$fill" 2>/dev/null | tr -d '[:space:]' || true)
    [ -n "$fill_size" ] || fill_size=0
    if [ "$fill_rc" -eq 0 ] || [ "${fill_kb:-999999}" -gt 64 ]; then
        fail_mode "fill workload did not exhaust the filesystem (dd rc=$fill_rc, fill=${fill_size} bytes, free=${fill_kb:-?}KB); need a smaller tmpfs"
    fi
    if ! err_is_enospc "$dir/fill.err"; then
        fail_mode "fill failed (rc=$fill_rc) without ENOSPC evidence: $(short_err "$dir/fill.err")"
    fi

    # Phase A: a large transactional write at zero free space must fail with ENOSPC.
    set +e
    psql_run -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U postgres -d postgres -At \
        -c "BEGIN; INSERT INTO public.fault_enospc SELECT g, repeat('x', 1048576), g FROM generate_series(2, 8) g; COMMIT;" \
        >"$dir/tx_full.out" 2>"$dir/tx_full.err"
    tx_full_rc=$?
    set -e
    if [ "$tx_full_rc" -eq 0 ]; then
        fail_mode "large transaction unexpectedly succeeded on a full filesystem (fill=${fill_size} bytes, free=${fill_kb}KB)"
    fi
    if ! err_is_enospc "$dir/tx_full.err"; then
        fail_mode "failed transaction (rc=$tx_full_rc) did not report ENOSPC: $(short_err "$dir/tx_full.err")"
    fi
    tx_full_err=$(short_err "$dir/tx_full.err")

    if server_running; then
        server_note="stayed up"
        if ! ids_out=$(psql_at "$sock" "$port" "SELECT id FROM public.fault_enospc ORDER BY id" 2>"$dir/after_full.err"); then
            fail_mode "query after failed ENOSPC transaction failed: $(short_err "$dir/after_full.err")"
        fi
        ids_out=$(printf '%s' "$ids_out" | tr -d '[:space:]')
        if [ "$ids_out" != "1" ]; then
            fail_mode "failed ENOSPC transaction left visible rows [$ids_out] (expected only committed seed id=1)"
        fi
        after_full_visible="only-row-1-visible"

        # Phase B: temp/sort file write while full must fail cleanly with ENOSPC.
        set +e
        psql_run -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U postgres -d postgres -At \
            -c "SET work_mem='64kB'; SELECT count(*) FROM (SELECT g AS a, repeat('y', 200) AS b FROM generate_series(1, 200000) g ORDER BY b, a) s;" \
            >"$dir/sort.out" 2>"$dir/sort.err"
        sort_rc=$?
        set -e
        if [ "$sort_rc" -eq 0 ]; then
            fail_mode "large temp/sort query unexpectedly succeeded on a full filesystem"
        fi
        if ! err_is_enospc "$dir/sort.err"; then
            fail_mode "failed temp/sort query (rc=$sort_rc) did not report ENOSPC: $(short_err "$dir/sort.err")"
        fi
        sort_err=$(short_err "$dir/sort.err")
        sort_note="temp/sort failed rc=$sort_rc ($sort_err)"
        if ! server_running; then
            reap_dead_server
            server_note="exited after temp/sort ENOSPC (rc=$ENOSPC_SERVER_RC)"
        fi

        if server_running; then
            # Phase C: give back 256KB headroom, then a transaction whose first
            # small INSERT fits but whose second large INSERT hits ENOSPC must
            # roll back the entire transaction.
            if command -v truncate >/dev/null 2>&1; then
                truncate -s -262144 "$fill" || fail_mode "failed to free 256KB headroom from $fill"
            else
                fail_mode "truncate utility required for enospc headroom phase"
            fi
            avail_kb=$(df -Pk "$ENOSPC_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
            set +e
            psql_run -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U postgres -d postgres -At \
                -c "BEGIN; INSERT INTO public.fault_enospc VALUES (4, 'small-in-tx-must-rollback', 40); INSERT INTO public.fault_enospc SELECT g, repeat('z', 1048576), g FROM generate_series(5, 10) g; COMMIT;" \
                >"$dir/tx_atomic.out" 2>"$dir/tx_atomic.err"
            atomic_rc=$?
            set -e
            if [ "$atomic_rc" -eq 0 ]; then
                fail_mode "partially-fitting transaction unexpectedly committed with ${avail_kb}KB free on full filesystem"
            fi
            if ! err_is_enospc "$dir/tx_atomic.err"; then
                fail_mode "atomicity-phase transaction (rc=$atomic_rc) did not report ENOSPC: $(short_err "$dir/tx_atomic.err")"
            fi
            atomic_err=$(short_err "$dir/tx_atomic.err")
            if ! ids_out=$(psql_at "$sock" "$port" "SELECT id FROM public.fault_enospc ORDER BY id" 2>"$dir/after_atomic.err"); then
                fail_mode "query after atomicity-phase ENOSPC transaction failed: $(short_err "$dir/after_atomic.err")"
            fi
            ids_out=$(printf '%s' "$ids_out" | tr -d '[:space:]')
            if [ "$ids_out" != "1" ]; then
                fail_mode "partial transaction leaked rows after ENOSPC failure [$ids_out] (expected only committed seed id=1; small row 4 must roll back)"
            fi
            atomic_note="partial tx (small row 4 + big insert) failed rc=$atomic_rc ($atomic_err) with row 4 rolled back; only-row-1-visible"
        fi
    else
        reap_dead_server
        server_note="exited after ENOSPC (rc=$ENOSPC_SERVER_RC)"
        after_full_visible="not-queried-server-dead"
        sort_note="not-run-server-dead"
        atomic_note="not-run-server-dead"
    fi

    # Free the filler and stop/restart on the same data directory.
    rm -f -- "$fill" 2>/dev/null || true
    avail_kb=$(df -Pk "$ENOSPC_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
    if [ "${avail_kb:-0}" -lt 4096 ]; then
        fail_mode "freeing filler did not recover filesystem space (free=${avail_kb:-?}KB)"
    fi
    stop_server
    if grep -Eqi 'page verification failed|invalid page in block|incorrect resource manager data checksum|invalid magic number|invalid WAL record' "$log" 2>/dev/null; then
        fail_mode "server log reported corruption/WAL violation during ENOSPC drill: $(grep -Ei 'page verification failed|invalid page in block|incorrect resource manager data checksum|invalid magic number|invalid WAL record' "$log" | tail -n 1)"
    fi

    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "restart after ENOSPC and freeing space did not become ready (see $log)"
    fi
    if ! ids_out=$(psql_at "$sock" "$port" "SELECT id || ':' || note || ':' || val FROM public.fault_enospc ORDER BY id" 2>"$dir/verify_restart.err"); then
        fail_mode "query after ENOSPC restart failed: $(short_err "$dir/verify_restart.err")"
    fi
    if [ "$ids_out" != "1:committed-before-full:10" ]; then
        fail_mode "committed/rollback invariant failed after ENOSPC restart: got [$ids_out], expected [1:committed-before-full:10]"
    fi
    if ! psql_at "$sock" "$port" "INSERT INTO public.fault_enospc VALUES (3, 'committed-after-free', 30); CHECKPOINT;" >"$dir/post_free.log" 2>&1; then
        fail_mode "post-free commit/checkpoint failed: $(tail -n 1 "$dir/post_free.log" 2>/dev/null || true)"
    fi
    if ! ids_out=$(psql_at "$sock" "$port" "SELECT id || ':' || note || ':' || val FROM public.fault_enospc ORDER BY id" 2>"$dir/verify_final.err"); then
        fail_mode "final query after post-free commit failed: $(short_err "$dir/verify_final.err")"
    fi
    expected=$(printf '1:committed-before-full:10\n3:committed-after-free:30')
    if [ "$ids_out" != "$expected" ]; then
        fail_mode "final data invariant failed after ENOSPC recovery: got [$ids_out], expected [$expected]"
    fi
    stop_server
    if grep -Eqi 'PANIC:|panicked at' "$log" 2>/dev/null; then
        crash_note="; log contains panic: $(grep -Ei 'PANIC:|panicked at' "$log" | tail -n 1 | sed 's/^.*: //' | cut -c1-100)"
    fi
    if grep -Eq 'database system was interrupted|automatic recovery in progress|redo starts at' "$log" 2>/dev/null; then
        post_check_note="; restart log shows crash recovery"
    fi

    pass_mode "real ENOSPC on ${total_kb}KB filesystem ($ENOSPC_DIR): seed row 1 committed+checkpointed; fill hit ENOSPC at ${fill_size} bytes (free=${fill_kb}KB); large write tx failed rc=$tx_full_rc ($tx_full_err); joined=$after_full_visible; $sort_note; $atomic_note; server $server_note; freed filler (free=${avail_kb}KB), restarted cleanly, recovered only committed row 1 and committed row 3 after free (final rows 1,3)$post_check_note$crash_note"
}

# Send one request to the root-side eio helper and wait for its response.
eio_ctl_cmd() {
    local ctl=$1 cmd=$2 req resp i out
    req="$ctl/req"
    resp="$ctl/resp"
    EIO_CTL_RESP=""
    rm -f -- "$resp" 2>/dev/null || true
    if ! printf '%s\n' "$cmd" >"$req.tmp" 2>/dev/null || \
       ! mv -f -- "$req.tmp" "$req" 2>/dev/null; then
        EIO_CTL_RESP="cannot submit request to $ctl"
        return 1
    fi
    i=0
    while [ "$i" -lt 400 ]; do
        if [ -f "$resp" ]; then
            out=$(head -n 1 "$resp" 2>/dev/null || true)
            EIO_CTL_RESP=$out
            rm -f -- "$resp" 2>/dev/null || true
            case "$out" in
                ok*) return 0 ;;
                *) return 1 ;;
            esac
        fi
        sleep 0.05
        i=$((i + 1))
    done
    EIO_CTL_RESP="timed out waiting for helper response to $cmd"
    return 1
}

save_eio_helper_log() {
    local dir=$1 helper_log=${FAULT_DRILL_EIO_HELPER_LOG:-}
    if [ -n "$helper_log" ] && [ -f "$helper_log" ]; then
        cp "$helper_log" "$dir/helper.log" 2>/dev/null || true
    fi
}

mode_eio() {
    local eio_dir=${FAULT_DRILL_EIO_DIR:-}
    local ctl=${FAULT_DRILL_EIO_CTL:-}
    local dir port sock data log
    local rc err ids_out panic_line server_note="" crash_note="" pgrust_panic_note=""
    local expected server_exited=0

    if [ -z "$eio_dir" ] || [ -z "$ctl" ]; then
        skip_eio
    fi
    port=$(port_for_mode eio)
    sock="$RUN_DIR/s-$port"
    dir="$RUN_DIR/eio"
    mkdir -p -- "$sock" "$dir"
    data="$eio_dir/data"
    log="$dir/postgres.log"

    init_cluster "$data" "$dir/initdb.log"
    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "eio cluster did not become ready"
    fi
    if ! psql_at "$sock" "$port" "CREATE TABLE public.eio_t (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.eio_t VALUES (1, 'committed-before-eio'); CHECKPOINT;" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed eio table: $(tail -n 1 "$dir/seed.log" 2>/dev/null || true)"
    fi
    if ! eio_ctl_cmd "$ctl" inject_eio; then
        save_eio_helper_log "$dir"
        fail_mode "failed to inject EIO via device-mapper helper: $EIO_CTL_RESP"
    fi

    set +e
    if command -v timeout >/dev/null 2>&1; then
        if [ "$TARGET_FLAVOR" = pgrust ]; then
            timeout "$TIMEOUT" "$PSQL_BIN" -X -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
                -U postgres -d postgres -At \
                -c "BEGIN; INSERT INTO public.eio_t VALUES (2, 'must-not-commit-after-eio'); COMMIT;" \
                >"$dir/tx_eio.out" 2>"$dir/tx_eio.err"
        else
            timeout "$TIMEOUT" "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
                -U postgres -d postgres -At \
                -c "BEGIN; INSERT INTO public.eio_t VALUES (2, 'must-not-commit-after-eio'); COMMIT;" \
                >"$dir/tx_eio.out" 2>"$dir/tx_eio.err"
        fi
        rc=$?
    else
        psql_run -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
            -U postgres -d postgres -At \
            -c "BEGIN; INSERT INTO public.eio_t VALUES (2, 'must-not-commit-after-eio'); COMMIT;" \
            >"$dir/tx_eio.out" 2>"$dir/tx_eio.err"
        rc=$?
    fi
    set -e
    if [ "$rc" -eq 0 ]; then
        stop_server
        fail_mode "transaction unexpectedly succeeded under injected EIO (dm-error target); expected write/fsync failure"
    fi
    if [ "$rc" -eq 124 ]; then
        stop_server
        fail_mode "EIO transaction client timed out after ${TIMEOUT}s; server or client hung instead of reporting an I/O error"
    fi
    if ! grep -Eqi 'Input/output error|Read-only file system|PANIC:|server closed the connection|connection to server was lost|could not fdatasync|could not fsync' "$dir/tx_eio.err"; then
        stop_server
        fail_mode "failed EIO transaction (rc=$rc) has no I/O error evidence: $(short_err "$dir/tx_eio.err")"
    fi
    err=$(grep -m1 -Ei 'PANIC:|Input/output error|Read-only file system|could not fdatasync|could not fsync' "$dir/tx_eio.err" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//' || true)
    if [ -z "$err" ]; then
        err=$(short_err "$dir/tx_eio.err")
    fi

    # Give a crash-restarting server (notably pgrust's crash supervisor) a
    # bounded settle window before deciding it stayed alive. Querying and
    # SIGINT-killing it immediately can race the crash-restart and mask
    # postmaster.pid EROFS fail-fast (the supervisor needs a moment to spawn
    # the next generation, hit FATAL, and exit nonzero).
    if server_running; then
        settle=${FAULT_DRILL_EIO_SETTLE_SECS:-10}
        case "$settle" in
            ''|*[!0-9]*) settle=10 ;;
        esac
        settle_deadline=$(( $(date +%s) + settle ))
        while server_running && [ "$(date +%s)" -lt "$settle_deadline" ]; do
            sleep 0.1
        done
    fi
    if server_running; then
        set +e
        ids_out=$(psql_at "$sock" "$port" "SELECT id FROM public.eio_t ORDER BY id" 2>"$dir/after_eio.err")
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            ids_out=$(printf '%s' "$ids_out" | tr -d '[:space:]')
            if [ "$ids_out" != "1" ]; then
                stop_server
                fail_mode "EIO-failed transaction committed/left rows while server stayed up: [$ids_out] (expected only committed row 1)"
            fi
            server_note="stayed up after EIO error (query still saw only row 1); stopped before restoring device"
        else
            server_note="top-level process still running after EIO error (post-error query failed rc=$rc); stopped before restoring device"
        fi
        stop_server
    else
        reap_dead_server
        server_exited=1
        server_note="terminated after EIO error (rc=$ENOSPC_SERVER_RC)"
    fi
    if ! eio_ctl_cmd "$ctl" restore_linear; then
        save_eio_helper_log "$dir"
        fail_mode "failed to restore linear target/remount filesystem after EIO: $EIO_CTL_RESP"
    fi
    save_eio_helper_log "$dir"
    if [ "$TARGET_FLAVOR" = pgrust ]; then
        if [ "$server_exited" -ne 1 ]; then
            fail_mode "pgrust crash supervisor stayed alive after EIO error instead of exiting nonzero on postmaster.pid EROFS/EIO (W102 fail-fast regression)"
        fi
        if [ "$ENOSPC_SERVER_RC" = 0 ]; then
            fail_mode "pgrust crash supervisor exited 0 after EIO error; expected nonzero fail-fast exit"
        fi
        if ! grep -Eq 'FATAL:.*(could not (write to|open|read from) file "postmaster\.pid"|could not remove old lock file "postmaster\.pid"): (Read-only file system|Input/output error)' "$log" 2>/dev/null; then
            fail_mode "pgrust log has no typed postmaster.pid EROFS/EIO FATAL (W102 fail-fast) after EIO crash restart"
        fi
    fi
    if ! grep -Eqi 'could not fdatasync|could not fsync|could not write|Input/output error|Read-only file system' "$log" 2>/dev/null; then
        fail_mode "server log has no EIO/fdatasync/read-only error evidence"
    fi
    panic_line=$(grep -Ei 'PANIC:.*(fdatasync|fsync|Input/output|Read-only)|could not (fdatasync|fsync)' "$log" 2>/dev/null | head -n 1 | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]+( \[[0-9]+\])? //; s/[[:space:]]+/ /g' | cut -c1-200)
    if [ -z "$panic_line" ]; then
        panic_line=$(grep -Ei 'PANIC:|Input/output error|Read-only file system' "$log" 2>/dev/null | head -n 1 | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]+( \[[0-9]+\])? //; s/[[:space:]]+/ /g' | cut -c1-200)
    fi
    if [ "$TARGET_FLAVOR" = pgrust ] && grep -Eq 'panicked at|panicking backend query' "$log" 2>/dev/null; then
        pgrust_panic_note="; pgrust also panicked the backend thread (Rust panic, signal 6/abort) after reporting the I/O panic"
    fi

    start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "restart after EIO and restoring linear target did not become ready (see $log)"
    fi
    if ! ids_out=$(psql_at "$sock" "$port" "SELECT id || ':' || note FROM public.eio_t ORDER BY id" 2>"$dir/verify_restart.err"); then
        fail_mode "query after EIO recovery failed: $(short_err "$dir/verify_restart.err")"
    fi
    if [ "$ids_out" != "1:committed-before-eio" ]; then
        fail_mode "commit/rollback invariant failed after EIO recovery: got [$ids_out], expected [1:committed-before-eio]"
    fi
    if ! psql_at "$sock" "$port" "INSERT INTO public.eio_t VALUES (3, 'committed-after-eio-recovery'); CHECKPOINT;" >"$dir/post_eio.log" 2>&1; then
        fail_mode "post-EIO commit/checkpoint failed: $(tail -n 1 "$dir/post_eio.log" 2>/dev/null || true)"
    fi
    if ! ids_out=$(psql_at "$sock" "$port" "SELECT id || ':' || note FROM public.eio_t ORDER BY id" 2>"$dir/verify_final.err"); then
        fail_mode "final query after EIO recovery failed: $(short_err "$dir/verify_final.err")"
    fi
    expected=$(printf '1:committed-before-eio\n3:committed-after-eio-recovery')
    if [ "$ids_out" != "$expected" ]; then
        fail_mode "final data invariant failed after EIO recovery: got [$ids_out], expected [$expected]"
    fi
    stop_server
    if grep -Eq 'database system was interrupted|automatic recovery in progress|redo starts at' "$log" 2>/dev/null; then
        crash_note="; restart log shows crash recovery"
    else
        crash_note="; restart succeeded without crash-recovery log"
    fi
    pass_mode "real EIO (dm-error target over loop-backed ext4): seed row 1 committed+checkpointed; injected EIO made transaction fail rc=$rc ($err); server $server_note; restored dm-linear and remounted; restart recovered only committed row 1, failed row 2 absent, post-recovery row 3 committed (final rows 1,3)$crash_note; log: $panic_line$pgrust_panic_note"
}

find_fsync_compiler() {
    local candidate
    for candidate in "${CC:-}" cc gcc clang; do
        if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1; then
            command -v "$candidate"
            return 0
        fi
    done
    return 1
}

fsync_server_is_dynamic() {
    local libs
    if ! command -v ldd >/dev/null 2>&1; then
        return 0
    fi
    libs=$(ldd "$POSTGRES_BIN" 2>/dev/null || true)
    case "$libs" in
        *libc.so*) return 0 ;;
        *) return 1 ;;
    esac
}

mode_fsync() {
    local dir="$RUN_DIR/fsync"
    local data="$dir/data"
    local log="$dir/postgres.log"
    local port sock shim_src shim cc_bin trigger inject_log
    local tx_rc err inj_line panic_line rows row1 row2 row3 expected
    local server_exited=0 server_note="" crash_note="" failed_row_note=""
    local row2_replayed=0 ready=0 deadline pgrust_panic_note=""

    port=$(port_for_mode fsync)
    sock="$RUN_DIR/s-$port"
    mkdir -p -- "$sock" "$dir"

    if [ "$(uname -s 2>/dev/null || true)" != Linux ]; then
        skip_fsync "LD_PRELOAD shim requires Linux (uname -s reports $(uname -s 2>/dev/null || printf unknown))"
    fi
    if [ ! -d /proc/self/fd ]; then
        skip_fsync "/proc/self/fd is unavailable; shim cannot identify the synced descriptor path"
    fi
    shim_src="$SCRIPT_DIR/fsync_fault_shim.c"
    if [ ! -f "$shim_src" ]; then
        fail_mode "fsync shim source missing: $shim_src"
    fi
    if ! cc_bin=$(find_fsync_compiler); then
        skip_fsync "no C compiler (cc/gcc/clang) available to build the LD_PRELOAD fsync shim"
    fi
    if ! fsync_server_is_dynamic; then
        skip_fsync "server binary is not dynamically linked against libc; LD_PRELOAD cannot interpose fsync/fdatasync"
    fi
    shim="$dir/fsync_fault_shim.so"
    if ! "$cc_bin" -shared -fPIC -O2 -Wall -Wextra -o "$shim" "$shim_src" -ldl >"$dir/compile.log" 2>&1; then
        fail_mode "failed to build LD_PRELOAD fsync shim with $cc_bin: $(short_err "$dir/compile.log")"
    fi
    info "fsync fault shim: $shim (built with $cc_bin)"
    trigger="$dir/arm.trigger"
    inject_log="$dir/inject.log"
    : >"$inject_log"

    init_cluster "$data" "$dir/initdb.log"
    FAULT_DRILL_PRELOAD_SO="$shim" \
        FAULT_DRILL_FSYNC_TRIGGER="$trigger" \
        FAULT_DRILL_FSYNC_PATH_MATCH="pg_wal/" \
        FAULT_DRILL_FSYNC_LOG="$inject_log" \
        start_pg_server "$data" "$sock" "$port" "$log"
    if ! wait_pg_ready "$sock" "$port" "$log"; then
        fail_mode "fsync drill cluster did not become ready"
    fi
    if ! psql_at "$sock" "$port" "CREATE TABLE public.fsync_t (id bigint PRIMARY KEY, note text NOT NULL); INSERT INTO public.fsync_t VALUES (1, 'seed-before-fsync-eio'); CHECKPOINT;" >"$dir/seed.log" 2>&1; then
        fail_mode "failed to seed fsync table: $(tail -n 1 "$dir/seed.log" 2>/dev/null || true)"
    fi

    # Arm exactly one WAL fdatasync/fsync EIO injection after the committed seed
    # checkpoint has fully finished, then fail the next COMMIT's WAL flush.
    : >"$trigger"
    set +e
    if command -v timeout >/dev/null 2>&1; then
        if [ "$TARGET_FLAVOR" = pgrust ]; then
            timeout "$TIMEOUT" "$PSQL_BIN" -X -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
                -U postgres -d postgres -At \
                -c "BEGIN; INSERT INTO public.fsync_t VALUES (2, 'must-not-commit-after-fsync-eio'); COMMIT;" \
                >"$dir/tx_fsync.out" 2>"$dir/tx_fsync.err"
        else
            timeout "$TIMEOUT" "$PSQL_BIN" -X -w -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
                -U postgres -d postgres -At \
                -c "BEGIN; INSERT INTO public.fsync_t VALUES (2, 'must-not-commit-after-fsync-eio'); COMMIT;" \
                >"$dir/tx_fsync.out" 2>"$dir/tx_fsync.err"
        fi
        tx_rc=$?
    else
        psql_run -v ON_ERROR_STOP=1 -h "$sock" -p "$port" \
            -U postgres -d postgres -At \
            -c "BEGIN; INSERT INTO public.fsync_t VALUES (2, 'must-not-commit-after-fsync-eio'); COMMIT;" \
            >"$dir/tx_fsync.out" 2>"$dir/tx_fsync.err"
        tx_rc=$?
    fi
    set -e
    if [ "$tx_rc" -eq 0 ]; then
        rm -f -- "$trigger"
        stop_server
        fail_mode "COMMIT unexpectedly succeeded under injected WAL fsync/fdatasync EIO (expected nonzero error/PANIC)"
    fi
    if grep -Eq '^COMMIT$' "$dir/tx_fsync.out" 2>/dev/null; then
        stop_server
        fail_mode "client reported COMMIT success under injected WAL fsync/fdatasync EIO despite nonzero rc=$tx_rc"
    fi
    if [ "$tx_rc" -eq 124 ]; then
        rm -f -- "$trigger"
        stop_server
        fail_mode "fsync-injected transaction timed out after ${TIMEOUT}s; server or client hung instead of reporting the sync error/PANIC"
    fi
    if [ ! -s "$inject_log" ] || ! grep -Eq 'injected (fdatasync|fsync) EIO' "$inject_log"; then
        stop_server
        fail_mode "WAL fsync/fdatasync EIO injection did not fire (trigger $(if [ -e "$trigger" ]; then printf 'still armed'; else printf 'consumed without record'; fi); LD_PRELOAD compatibility issue or no matching pg_wal/ sync; inject.log: $(short_err "$inject_log"))"
    fi
    inj_line=$(grep -m1 -E 'injected (fdatasync|fsync) EIO' "$inject_log" | tr '\n' ' ' | cut -c1-220)
    if ! grep -Eqi 'PANIC:|could not fdatasync|could not fsync|Input/output error|server closed the connection|connection to server was lost' "$dir/tx_fsync.err"; then
        stop_server
        fail_mode "failed fsync transaction (rc=$tx_rc) has no sync-error/PANIC evidence: $(short_err "$dir/tx_fsync.err")"
    fi
    err=$(grep -m1 -Ei 'PANIC:|could not fdatasync|could not fsync|Input/output error' "$dir/tx_fsync.err" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//' | cut -c1-220 || true)
    if [ -z "$err" ]; then
        err=$(short_err "$dir/tx_fsync.err")
    fi

    # The injected sync failure PANICs the committing backend and triggers a
    # crash restart/recovery (or, if the top-level process exits, a controlled
    # exit). Wait for the crashed generation to recover before querying rows.
    deadline=$(( $(date +%s) + TIMEOUT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if ! server_running; then
            break
        fi
        if grep -Eq 'database system was interrupted|automatic recovery in progress|redo starts at' "$log" 2>/dev/null && \
           PGCONNECT_TIMEOUT=1 psql_run -h "$sock" -p "$port" \
                -U postgres -d postgres -At -c "SELECT 1" >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 0.2
    done
    if [ "$ready" -eq 1 ]; then
        server_note="crash-restarted automatically and became ready"
    elif ! server_running; then
        server_exited=1
        reap_dead_server
        if [ "$ENOSPC_SERVER_RC" = 0 ]; then
            fail_mode "server exited 0 after injected WAL fsync/fdatasync EIO PANIC (expected nonzero controlled exit)"
        fi
        server_note="exited after fsync error (rc=$ENOSPC_SERVER_RC)"
    else
        stop_server
        fail_mode "server stayed alive but did not crash-recover and become ready within ${TIMEOUT}s after injected WAL fsync/fdatasync EIO"
    fi
    if [ "$server_exited" -eq 1 ]; then
        start_pg_server "$data" "$sock" "$port" "$log"
        if ! wait_pg_ready "$sock" "$port" "$log"; then
            fail_mode "restart after injected WAL fsync/fdatasync EIO did not become ready (see $log)"
        fi
        server_note="$server_note; restarted manually and became ready"
    fi

    if ! grep -q 'PANIC:' "$log" 2>/dev/null; then
        stop_server
        fail_mode "server log has no PANIC after injected WAL fsync/fdatasync EIO"
    fi
    if ! grep -Eq 'could not fdatasync|could not fsync' "$log" 2>/dev/null; then
        stop_server
        fail_mode "server log has no fsync/fdatasync failure message after injected EIO"
    fi
    if ! grep -Eq 'database system was interrupted|automatic recovery in progress|redo starts at' "$log" 2>/dev/null; then
        stop_server
        fail_mode "server log has no crash-recovery evidence after PANIC from injected WAL fsync EIO"
    fi
    panic_line=$(grep -Ei 'PANIC:.*(could not fdatasync|could not fsync)|could not (fdatasync|fsync)' "$log" 2>/dev/null | head -n 1 | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]+( \[[0-9]+\])? //; s/[[:space:]]+/ /g' | cut -c1-200)
    crash_note="; restart log shows crash recovery"
    if [ "$TARGET_FLAVOR" = pgrust ] && grep -Eq 'panicked at|panicking backend query' "$log" 2>/dev/null; then
        pgrust_panic_note="; pgrust also logged Rust panic text after the EIO/PANIC path"
    fi

    row1='1:seed-before-fsync-eio'
    row2='2:must-not-commit-after-fsync-eio'
    row3='3:committed-after-fsync-recovery'
    if ! rows=$(psql_at "$sock" "$port" "SELECT id || ':' || note FROM public.fsync_t ORDER BY id" 2>"$dir/verify_restart.err"); then
        stop_server
        fail_mode "query after fsync-EIO recovery failed: $(short_err "$dir/verify_restart.err")"
    fi
    expected=$(printf '%s\n%s' "$row1" "$row2")
    if [ "$rows" = "$row1" ]; then
        row2_replayed=0
        failed_row_note="failed row 2 absent after restart"
    elif [ "$rows" = "$expected" ]; then
        row2_replayed=1
        failed_row_note="failed row 2 visible after crash restart (WAL record was already written before the failed sync and replay applied it; commit outcome after an fsync error is ambiguous, but the client received error/PANIC not silent success)"
    else
        stop_server
        fail_mode "committed/failed row invariant failed after fsync-EIO recovery: got [$rows], expected [$row1] or [$expected]"
    fi
    if ! psql_at "$sock" "$port" "INSERT INTO public.fsync_t VALUES (3, 'committed-after-fsync-recovery'); CHECKPOINT;" >"$dir/post_fsync.log" 2>&1; then
        stop_server
        fail_mode "post-recovery commit/checkpoint after fsync EIO failed: $(tail -n 1 "$dir/post_fsync.log" 2>/dev/null || true)"
    fi
    if ! rows=$(psql_at "$sock" "$port" "SELECT id || ':' || note FROM public.fsync_t ORDER BY id" 2>"$dir/verify_final.err"); then
        stop_server
        fail_mode "final query after fsync-EIO recovery failed: $(short_err "$dir/verify_final.err")"
    fi
    if [ "$row2_replayed" -eq 1 ]; then
        expected=$(printf '%s\n%s\n%s' "$row1" "$row2" "$row3")
    else
        expected=$(printf '%s\n%s' "$row1" "$row3")
    fi
    if [ "$rows" != "$expected" ]; then
        stop_server
        fail_mode "final data invariant failed after fsync-EIO recovery: got [$rows], expected [$expected]"
    fi
    stop_server

    if [ "$row2_replayed" -eq 1 ]; then
        printf '%s\n' "SKIP: deterministic one-shot LD_PRELOAD WAL fsync/fdatasync EIO injection executed, but FAILED row 2 was replayed/visible after crash restart (WAL commit record was already written before the failed sync; outcome after an fsync error is ambiguous). Required failed-transaction-not-committed/unsynced-loss invariant is NOT validated by a syscall error return: seed row 1 committed+checkpointed; $inj_line; COMMIT failed rc=$tx_rc ($err); log: $panic_line; server $server_note$crash_note; post-recovery row 3 committed+checkpointed (final rows $(printf '%s' "$rows" | tr '\n' ',' | sed 's/,$//'))$pgrust_panic_note. Not counted as PASS; needs block-layer/power-loss/torn-write lab" >"$MODE_DETAIL_FILE"
        exit 99
    fi
    pass_mode "deterministic one-shot LD_PRELOAD WAL sync error: seed row 1 committed+checkpointed; $inj_line; COMMIT failed rc=$tx_rc ($err); log: $panic_line; server $server_note$crash_note; $failed_row_note; post-recovery row 3 committed+checkpointed (final rows $(printf '%s' "$rows" | tr '\n' ',' | sed 's/,$//'))$pgrust_panic_note"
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
            if [ -n "${ENOSPC_WORK_DIR:-}" ] && [ -d "$ENOSPC_WORK_DIR" ]; then
                rm -rf -- "$ENOSPC_WORK_DIR" 2>/dev/null || true
            fi
            if [ -n "${ENOSPC_MOUNTED_DIR:-}" ]; then
                umount -- "$ENOSPC_MOUNTED_DIR" 2>/dev/null || true
                rmdir -- "$ENOSPC_MOUNTED_DIR" 2>/dev/null || true
            fi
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
