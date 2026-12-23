#!/usr/bin/env bash
# ha_auto_failover_drill.sh — GATED experimental automatic failover state
# machine characterization drill for a disposable pgrust sync-replication pair.
#
# THIS IS NOT A PRODUCTION HA MANAGER, FAILURE DETECTOR, FENCING SYSTEM,
# CONSENSUS IMPLEMENTATION, OR STONITH MECHANISM. It is a bounded single-host
# disposable safety-property harness that demonstrates automatic failover
# mechanics around synchronous replication:
#   1. Start three independent localhost TCP witness processes
#      (scripts/replication/quorum_witness.pl) and acquire a majority lease
#      epoch 1 for the primary. Start a renewal loop and verify a healthy
#      majority renewal.
#   2. Start a disposable pgrust primary + synchronous standby through the
#      deterministic TCP partition proxy; commit acked sync rows 900/901 and
#      verify checksums on both; timeline 1.
#   3. Negative B (loss of witness majority + primary replication partition):
#      kill two witnesses, drop the proxy, let the renewal loop fail with
#      NO_MAJORITY, and cancel a blocked SyncRep commit leaving local-only row
#      902 on the old primary. The automatic coordinator detects lease renewal
#      loss/partitioning, enters SUSPECT, waits the bounded failure timeout,
#      tries to acquire epoch 2 for the standby (1/3 grants -> NO_MAJORITY),
#      and REFUSES: no fence, no pg_promote, standby stays in recovery,
#      timeline unchanged. Restart witnesses and verify a stale epoch-1
#      promotion request is REFUSED by all witnesses (STALE_EPOCH).
#   4. Negative C (ambiguous fence confirmation / fence command failure):
#      with a witness majority available, lease expired, and replication
#      partitioned, the coordinator acquires majority epoch 2 for the standby
#      then enters FENCING with an injected local fence-command failure shim
#      (simulated fence confirmation missing). It refuses to promote with
#      FENCE_UNCONFIRMED; standby stays in recovery, timeline unchanged, old
#      primary still alive and no dual-writable rows.
#   5. Positive A (automatic failure detection -> fence -> promote):
#      SIGSTOP the old primary to inject primary unreachability (SQL probe
#      times out) while the sync standby is present and witnesses hold a
#      majority. The automatic coordinator enters SUSPECT, confirms the
#      failure across the bounded failure window, re-confirms majority epoch
#      2 for the standby (3/3), performs automatic local process fencing
#      (SIGCONT+SIGKILL old-primary process tree), verifies the process table
#      is empty and a bounded write probe is rejected, and ONLY THEN calls
#      pg_promote(true, timeout) on the standby. Verify timeline 1 -> 2, acked
#      rows 900/901 + checksum preserved, local-only row 902 absent, copied
#      synchronous_standby_names cleared, post-promotion row 904 committed,
#      and post-promotion old-primary write probe rejected (no dual-writable
#      accepted rows).
#   6. Rejoin: wipe the dead old primary's diverged data dir, rebuild it from
#      the promoted node via official pg_basebackup + pg_verifybackup, attach
#      async then sync, resume synchronous commits on rows 910/911/912, and
#      verify checksums/final state with local-only row 902 excluded.
#
# Honesty / scope:
#   - Live execution requires --experimental-ha-auto-failover. Without it the
#     script exits 3 (GATED) without creating temp dirs or starting anything.
#     --check/--dry-run validates options/tools/ports and prints the plan.
#   - Witnesses are single-host localhost TCP processes with per-witness
#     file-backed state; fencing is local process stop (SIGKILL of the
#     disposable old-primary process tree, fencing_kind=local_process_stop).
#     There is no multi-host network/partition model, no Byzantine/Raft/Paxos
#     consensus, no STONITH/hardware/platform fencing, no production failure
#     detector, and no claimed production RPO/RTO/SLA. The RTO/RPO numbers in
#     the report are bounded observations from this disposable lab run only.
#   - All servers are disposable, bind 127.0.0.1, use private Unix sockets and
#     non-default ports (5432 is refused), and trust auth on 127.0.0.1. Never
#     run against existing data directories or production hosts.
#
# Output: progress/diagnostics to stderr; one JSON report to stdout and
# --report FILE (a copy is kept in the run dir with --keep).
# Exit codes: 0 PASS, 1 error, 2 usage/validation error, 3 gated (missing flag).
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
WITNESS_SCRIPT="$SCRIPT_DIR/quorum_witness.pl"
PROXY_SCRIPT="$SCRIPT_DIR/tcp_partition_proxy.pl"
REQUIRED_PG_MAJOR=18
QUORUM_VOTERS=3
QUORUM_MAJORITY=2
INITIAL_EPOCH=1
NEW_EPOCH=2
DEFAULT_LEASE_MS=3000
DEFAULT_RENEW_MS=300
DEFAULT_FAILURE_TIMEOUT_MS=1000

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${HAAF_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${HAAF_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
EXPERIMENTAL_HA_AUTO_FAILOVER=0
TIMEOUT=${HAAF_TIMEOUT:-60}
LEASE_MS=${HAAF_LEASE_MS:-$DEFAULT_LEASE_MS}
RENEW_MS=${HAAF_RENEW_MS:-$DEFAULT_RENEW_MS}
FAILURE_TIMEOUT_MS=${HAAF_FAILURE_TIMEOUT_MS:-$DEFAULT_FAILURE_TIMEOUT_MS}
PRIMARY_PORT=${HAAF_PRIMARY_PORT:-55502}
STANDBY_PORT=${HAAF_STANDBY_PORT:-55503}
PROXY_PORT=${HAAF_PROXY_PORT:-55506}
WITNESS1_PORT=${HAAF_WITNESS1_PORT:-55511}
WITNESS2_PORT=${HAAF_WITNESS2_PORT:-55512}
WITNESS3_PORT=${HAAF_WITNESS3_PORT:-55513}

PERL_BIN=""
PG_PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PG_TOOLS_VERSION=""
PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_SHARE=""
PGRUST_VERSION=""
PGRUST_INITDB_VERSION=""

RUN_DIR=""
SOCKET_DIR=""
LOG_DIR=""
PRIMARY_DATA=""
STANDBY_DATA=""
PRIMARY_LOG=""
STANDBY_LOG=""
STEPS_FILE=""
VOTES_FILE=""
TRANSITIONS_FILE=""
LEASE_STATUS_FILE=""
LEASE_GOOD_FILE=""
RENEW_RUN_FILE=""
PROXY_PID=""
PROXY_READY_FILE=""
WITNESS1_PID=""
WITNESS2_PID=""
WITNESS3_PID=""
RENEW_PID=""
PENDING_CLIENT_PID=""
SCENARIO_START_MS=""

REPORT_ENABLED=0
FINAL_STATUS="FAIL"
FINAL_EXIT=""
ERROR_MESSAGE=""
START_EPOCH=""
START_UTC=""

QV_GRANTS=0
QV_AVAILABLE=0
QV_MAJORITY=0
QV_REFUSAL_CODE=""

INITIAL_LEASE_GRANTS=0
HEALTHY_RENEWAL_GRANTS=0
HEALTHY_RENEWAL_MAJORITY=0
RENEW_HEALTHY_COUNT=0
RENEW_LAST_GOOD_MS=0
RENEW_STOPPED_MS=0
RENEW_LOOP_STOPPED=0
MINORITY_RENEWAL_GRANTS=0
MINORITY_RENEWAL_CODE=""
MINORITY_RENEWAL_REASON=""
MINORITY_PROMO_GRANTS=0
MINORITY_PROMO_CODE=""
MINORITY_PROMO_REASON=""
MINORITY_REFUSED=0
MINORITY_NO_FENCE=0
MINORITY_NO_PROMOTE=0
MINORITY_TIMELINE_UNCHANGED=0
MINORITY_STANDBY_RECOVERY=0
MINORITY_SIGNAL=""
STALE_GRANTS=0
STALE_CODE=""
STALE_REASON=""
STALE_REFUSED=0
STALE_TIMELINE_UNCHANGED=0
STALE_STANDBY_RECOVERY=0
FENCE_FAIL_QUORUM_GRANTS=0
FENCE_FAIL_QUORUM_MAJORITY=0
FENCE_FAIL_REFUSED=0
FENCE_FAIL_CODE=""
FENCE_FAIL_REASON=""
FENCE_FAIL_PROMOTE_NOT_ATTEMPTED=0
FENCE_FAIL_TIMELINE_UNCHANGED=0
FENCE_FAIL_STANDBY_RECOVERY=0
FENCE_FAIL_OLD_PRIMARY_ALIVE=0
FENCE_FAIL_NO_DUAL_WRITE=0
FENCE_FAIL_SIGNAL=""
AUTO_QUORUM_GRANTS=0
AUTO_QUORUM_MAJORITY=0
AUTO_SIGNAL=""
AUTO_PRIMARY_SQL_PROBE=""
AUTO_LEASE_EXPIRED=0
AUTO_REPLICATION_SYNC=0
AUTO_FAILURE_INJECTED_MS=0
AUTO_DETECTED_MS=0
AUTO_FENCE_DONE_MS=0
AUTO_PROMOTED_MS=0
AUTO_RTO_MS=0

ACKED_ROWS=""
ACKED_CHECKSUM=""
ACKED_CHECKSUM_SQL=""
LOCAL_ONLY_ROWS=""
BLOCKED_WAIT_EVENT=""
BLOCKED_CANCELED=0
BLOCKED_LOCAL_COMMIT=0
BLOCKED_SYNC_OUT=""

OLD_TIMELINE=0
NEW_TIMELINE=0
TIMELINE_BUMPED=0
PROMOTION_ALLOWED=0
PROMOTION_PERFORMED=0
PROMOTION_PG_RESULT=""
PROMOTION_ALLOWED_REASON=""
COPIED_SYNC_NAMES=""
COPIED_SYNC_CLEARED=0
POST_PROMOTE_ROWS=""
LOCAL_ONLY_ABSENT_ON_PROMOTED=0
ACKED_ROWS_PRESERVED=0
NO_DUAL_WRITABLE_ROWS=0

FENCE_PERFORMED=0
FENCE_CONFIRMED=0
FENCE_BEFORE_PROMOTION=0
FENCE_STOPPED_BEFORE=0
FENCE_PROCESS_COUNT_BEFORE=0
FENCE_PROCESS_COUNT_AFTER=0
FENCE_POST_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
FENCE_POST_PROMOTION_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_PROMOTION=0
FENCE_ERROR=""

REBUILD_BASEBACKUP=0
REBUILD_VERIFYBACKUP=0
REJOIN_ASYNC_STATE=""
REJOIN_TIMELINE_REPLACED=0
REJOIN_RECEIVED_TLI=0
REJOIN_CAUGHT_UP=0
REJOIN_CHECKSUM=""
REJOIN_SYNC_STATE=""
REJOIN_ACKED_OK=0
REJOIN_LOCAL_EXCLUDED=0
NEW_SYNC_ROWS=""
NEW_SYNC_CHECKSUM=""
REJOIN_NEW_SYNC_OK=0
FINAL_CHECKSUM=""

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
}

die() {
    ERROR_MESSAGE=$*
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ha_auto_failover_drill.sh [options]

GATED experimental single-host automatic failover state machine
characterization (disposable pgrust primary + synchronous standby + 3
localhost TCP witnesses). Demonstrates a bounded STABLE -> SUSPECT -> FENCING
-> PROMOTING -> REJOIN state machine with:
  - majority lease epoch acquisition + renewal loop (perl witness simulation)
  - negative B: loss of witness majority + replication partition refuses at
    quorum check (NO_MAJORITY; no fence/promote; timeline unchanged) and a
    stale epoch-1 promotion is refused (STALE_EPOCH)
  - negative C: ambiguous/missing fence confirmation via simulated fence
    command failure refuses promotion (FENCE_UNCONFIRMED; no promote)
  - positive A: automatic primary-unreachable detection, bounded failure
    window, majority epoch 2 re-confirmation, automatic LOCAL PROCESS STOP
    fence (SIGCONT+SIGKILL old-primary tree) with process-table + write-probe
    confirmation BEFORE pg_promote(true, timeout), timeline 1->2, acked rows
    900/901 preserved, local-only row 902 excluded, copied sync names cleared,
    post-promotion row 904, no dual-writable accepted rows
  - rejoin: official pg_basebackup + pg_verifybackup rebuild from promoted
    node, async->sync reattach, new sync rows 910/911/912, checksums
NOT production HA/failure-detector/consensus/STONITH evidence: single-host
localhost witness simulation, local process-stop fencing only
(fencing_kind=local_process_stop), no hardware/platform fencing, no hosted
run, no production RPO/RTO/SLA claim.

Options:
  --experimental-ha-auto-failover
                          Required acknowledgement for live execution. Without
                          this flag a live run exits 3 (GATED) without creating
                          temp dirs or starting servers/witnesses.
  --pg-bin DIR            Official PostgreSQL 18 bin dir with psql,
                          pg_basebackup, pg_verifybackup (or PG_BIN).
  --pgrust-bin DIR        Directory with pgrust postgres and initdb.
  --pgrust-share-dir DIR  pgrust share/ dir containing postgres.bki.
  --primary-port PORT     Disposable primary/old-primary port (default 55502;
                          5432 refused).
  --standby-port PORT     Disposable standby/promoted port (default 55503).
  --proxy-port PORT       Disposable TCP partition proxy port (default 55506).
  --witness1-port PORT    Witness w1 localhost port (default 55511).
  --witness2-port PORT    Witness w2 localhost port (default 55512).
  --witness3-port PORT    Witness w3 localhost port (default 55513).
  --work-dir DIR          Writable work dir for disposable clusters.
  --report FILE           Write the JSON report to FILE (also printed to stdout).
  --timeout SEC           Wait timeout in seconds (default 60, 1..600).
  --lease-ms MS           Lease TTL/expiry bound in ms (default 3000, 500..60000).
  --renew-ms MS           Lease renewal interval in ms (default 300, 50..10000,
                          must be <= lease-ms).
  --failure-timeout-ms MS Bounded failure-detection window before action
                          (default 1000, 100..30000).
  --keep                  Keep the disposable run dir/logs/report copy.
  --check, --dry-run      Validate tools/ports/work dir and print the planned
                          state machine/scenarios; start nothing, create no
                          temp artifacts.
  -h, --help              Show this help.

Exit codes: 0 PASS, 1 error, 2 usage/validation error, 3 gated.
EOF
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

validate_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$1" -lt 1024 ] || [ "$1" -gt 65535 ]; then
        return 1
    fi
    if [ "$1" -eq 5432 ]; then
        return 2
    fi
    return 0
}

validate_disposable_port() {
    local label=$1 port=$2 rc=0
    validate_port "$port" || rc=$?
    if [ "$rc" -eq 2 ]; then
        usage_error "$label port $port is refused (5432 is reserved); use a non-default port"
    fi
    if [ "$rc" -ne 0 ]; then
        usage_error "invalid $label port '$port' (need integer 1024-65535, not 5432)"
    fi
}

validate_bounded_ms() {
    local label=$1 value=$2 min=$3 max=$4
    case "$value" in
        ''|*[!0-9]*) usage_error "$label must be an integer number of milliseconds" ;;
    esac
    if [ "$value" -lt "$min" ] || [ "$value" -gt "$max" ]; then
        usage_error "$label must be between $min and $max"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --experimental-ha-auto-failover)
            EXPERIMENTAL_HA_AUTO_FAILOVER=1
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
        --pgrust-bin|--pgrust-postgres)
            need_value "$1" "$#"
            PGRUST_BIN_DIR=$2
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN_DIR=${1#*=}
            shift
            ;;
        --pgrust-share-dir)
            need_value "$1" "$#"
            PGRUST_PGSHAREDIR=$2
            shift 2
            ;;
        --pgrust-share-dir=*)
            PGRUST_PGSHAREDIR=${1#*=}
            shift
            ;;
        --primary-port)
            need_value "$1" "$#"
            PRIMARY_PORT=$2
            shift 2
            ;;
        --primary-port=*)
            PRIMARY_PORT=${1#*=}
            shift
            ;;
        --standby-port)
            need_value "$1" "$#"
            STANDBY_PORT=$2
            shift 2
            ;;
        --standby-port=*)
            STANDBY_PORT=${1#*=}
            shift
            ;;
        --proxy-port)
            need_value "$1" "$#"
            PROXY_PORT=$2
            shift 2
            ;;
        --proxy-port=*)
            PROXY_PORT=${1#*=}
            shift
            ;;
        --witness1-port)
            need_value "$1" "$#"
            WITNESS1_PORT=$2
            shift 2
            ;;
        --witness1-port=*)
            WITNESS1_PORT=${1#*=}
            shift
            ;;
        --witness2-port)
            need_value "$1" "$#"
            WITNESS2_PORT=$2
            shift 2
            ;;
        --witness2-port=*)
            WITNESS2_PORT=${1#*=}
            shift
            ;;
        --witness3-port)
            need_value "$1" "$#"
            WITNESS3_PORT=$2
            shift 2
            ;;
        --witness3-port=*)
            WITNESS3_PORT=${1#*=}
            shift
            ;;
        --work-dir)
            need_value "$1" "$#"
            WORK_DIR=$2
            shift 2
            ;;
        --work-dir=*)
            WORK_DIR=${1#*=}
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
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
            shift
            ;;
        --lease-ms)
            need_value "$1" "$#"
            LEASE_MS=$2
            shift 2
            ;;
        --lease-ms=*)
            LEASE_MS=${1#*=}
            shift
            ;;
        --renew-ms)
            need_value "$1" "$#"
            RENEW_MS=$2
            shift 2
            ;;
        --renew-ms=*)
            RENEW_MS=${1#*=}
            shift
            ;;
        --failure-timeout-ms)
            need_value "$1" "$#"
            FAILURE_TIMEOUT_MS=$2
            shift 2
            ;;
        --failure-timeout-ms=*)
            FAILURE_TIMEOUT_MS=${1#*=}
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

case "$TIMEOUT" in
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer number of seconds" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 600 ]; then
    usage_error "--timeout must be between 1 and 600 seconds"
fi
validate_bounded_ms "--lease-ms" "$LEASE_MS" 500 60000
validate_bounded_ms "--renew-ms" "$RENEW_MS" 50 10000
validate_bounded_ms "--failure-timeout-ms" "$FAILURE_TIMEOUT_MS" 100 30000
if [ "$RENEW_MS" -gt "$LEASE_MS" ]; then
    usage_error "--renew-ms ($RENEW_MS) must be <= --lease-ms ($LEASE_MS)"
fi

validate_disposable_port "primary" "$PRIMARY_PORT"
validate_disposable_port "standby" "$STANDBY_PORT"
validate_disposable_port "proxy" "$PROXY_PORT"
validate_disposable_port "witness1" "$WITNESS1_PORT"
validate_disposable_port "witness2" "$WITNESS2_PORT"
validate_disposable_port "witness3" "$WITNESS3_PORT"

if [ "$PRIMARY_PORT" = "$STANDBY_PORT" ] || [ "$PRIMARY_PORT" = "$PROXY_PORT" ] || \
   [ "$STANDBY_PORT" = "$PROXY_PORT" ] || \
   [ "$PRIMARY_PORT" = "$WITNESS1_PORT" ] || [ "$PRIMARY_PORT" = "$WITNESS2_PORT" ] || [ "$PRIMARY_PORT" = "$WITNESS3_PORT" ] || \
   [ "$STANDBY_PORT" = "$WITNESS1_PORT" ] || [ "$STANDBY_PORT" = "$WITNESS2_PORT" ] || [ "$STANDBY_PORT" = "$WITNESS3_PORT" ] || \
   [ "$PROXY_PORT" = "$WITNESS1_PORT" ] || [ "$PROXY_PORT" = "$WITNESS2_PORT" ] || [ "$PROXY_PORT" = "$WITNESS3_PORT" ] || \
   [ "$WITNESS1_PORT" = "$WITNESS2_PORT" ] || [ "$WITNESS1_PORT" = "$WITNESS3_PORT" ] || [ "$WITNESS2_PORT" = "$WITNESS3_PORT" ]; then
    usage_error "primary, standby, proxy and witness ports must all be distinct"
fi

if [ -n "$REPORT_FILE" ]; then
    report_parent=$(dirname "$REPORT_FILE")
    if [ ! -d "$report_parent" ]; then
        usage_error "--report parent directory does not exist: $report_parent"
    fi
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    usage_error "--work-dir '$WORK_DIR' must be an existing writable directory"
fi

if [ "$CHECK_ONLY" -eq 0 ] && [ "$EXPERIMENTAL_HA_AUTO_FAILOVER" -ne 1 ]; then
    info "GATED: automatic failover state machine characterization is experimental and disposable-only."
    info "Re-run with --experimental-ha-auto-failover to run the disposable automatic failover drill, or use --check for validation."
    exit 3
fi

if [ ! -f "$WITNESS_SCRIPT" ]; then
    usage_error "quorum witness script not found: $WITNESS_SCRIPT"
fi
if [ ! -f "$PROXY_SCRIPT" ]; then
    usage_error "partition proxy script not found: $PROXY_SCRIPT"
fi
if command -v perl >/dev/null 2>&1; then
    PERL_BIN=$(command -v perl)
else
    usage_error "requires perl (core IO::Socket::INET/Time::HiRes/Getopt::Long) for the disposable witness/proxy simulation"
fi
if ! "$PERL_BIN" -MIO::Socket::INET -MTime::HiRes -MGetopt::Long -e 1 >/dev/null 2>&1; then
    usage_error "requires perl core modules IO::Socket::INET, Time::HiRes, Getopt::Long"
fi

resolve_pg_tool() {
    local label=$1
    local tool=$2
    local path=""
    if [ -n "$PG_BIN" ]; then
        path="$PG_BIN/$tool"
    else
        path=$(command -v "$tool" 2>/dev/null || true)
    fi
    if [ -z "$path" ] || [ ! -f "$path" ] || [ ! -x "$path" ]; then
        usage_error "required official PostgreSQL $REQUIRED_PG_MAJOR tool '$label' not found or not executable (set --pg-bin/PG_BIN)"
    fi
    printf '%s\n' "$path"
}

PG_PSQL=$(resolve_pg_tool psql psql)
PG_BASEBACKUP=$(resolve_pg_tool pg_basebackup pg_basebackup)
PG_VERIFYBACKUP=$(resolve_pg_tool pg_verifybackup pg_verifybackup)
for tool in "$PG_PSQL" "$PG_BASEBACKUP" "$PG_VERIFYBACKUP"; do
    label=$(basename "$tool")
    version=$("$tool" --version 2>&1 || true)
    case "$version" in
        *PostgreSQL*) ;;
        *) usage_error "official PG$REQUIRED_PG_MAJOR tool '$label' version not recognized: $version" ;;
    esac
    case "$version" in
        *" 18."*|*" 18 "*) ;;
        *) usage_error "official PG$REQUIRED_PG_MAJOR required; '$label' reports: $version" ;;
    esac
    if [ "$label" = "psql" ]; then PG_TOOLS_VERSION=$version; fi
done

if [ -z "$PGRUST_BIN_DIR" ]; then
    usage_error "--pgrust-bin (or PGRUST_BIN_DIR) is required"
fi
PGRUST_POSTGRES="$PGRUST_BIN_DIR/postgres"
PGRUST_INITDB="$PGRUST_BIN_DIR/initdb"
if [ ! -f "$PGRUST_POSTGRES" ] || [ ! -x "$PGRUST_POSTGRES" ]; then
    usage_error "pgrust postgres binary not found or not executable: $PGRUST_POSTGRES"
fi
if [ ! -f "$PGRUST_INITDB" ] || [ ! -x "$PGRUST_INITDB" ]; then
    usage_error "pgrust initdb binary not found or not executable: $PGRUST_INITDB"
fi
PGRUST_VERSION=$("$PGRUST_POSTGRES" --version 2>&1 || true)
PGRUST_INITDB_VERSION=$("$PGRUST_INITDB" --version 2>&1 || true)
case "$PGRUST_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) usage_error "postgres at $PGRUST_POSTGRES is not a pgrust binary (version: $PGRUST_VERSION)" ;;
esac
case "$PGRUST_INITDB_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) usage_error "initdb at $PGRUST_INITDB is not a pgrust binary (version: $PGRUST_INITDB_VERSION)" ;;
esac
if [ -z "$PGRUST_PGSHAREDIR" ]; then
    PGRUST_PGSHAREDIR="$PGRUST_BIN_DIR/share"
fi
if [ ! -d "$PGRUST_PGSHAREDIR" ] || [ ! -f "$PGRUST_PGSHAREDIR/postgres.bki" ]; then
    usage_error "pgrust share directory missing postgres.bki: $PGRUST_PGSHAREDIR (set --pgrust-share-dir)"
fi
PGRUST_SHARE=$PGRUST_PGSHAREDIR

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf 'ha_auto_failover_drill: check OK\n'
    printf 'pg_tools: %s\n' "$PG_TOOLS_VERSION"
    printf 'pgrust: %s\n' "$PGRUST_VERSION"
    printf 'pgrust_initdb: %s\n' "$PGRUST_INITDB_VERSION"
    printf 'ports: primary=%s standby=%s proxy=%s witness1=%s witness2=%s witness3=%s\n' \
        "$PRIMARY_PORT" "$STANDBY_PORT" "$PROXY_PORT" "$WITNESS1_PORT" "$WITNESS2_PORT" "$WITNESS3_PORT"
    printf 'state-machine: states=STABLE,SUSPECT,FENCING,PROMOTING,REJOIN terminal_refusal=REFUSED bounded_failure_timeout_ms=%s lease_ms=%s renew_ms=%s\n' \
        "$FAILURE_TIMEOUT_MS" "$LEASE_MS" "$RENEW_MS"
    printf 'quorum: voters=%s majority=%s initial_epoch=%s next_epoch=%s transport=perl-core-tcp-single-host-simulation\n' \
        "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_EPOCH" "$NEW_EPOCH"
    printf 'fence: policy=automatic-local-process-stop kind=local_process_stop before_promotion=1 stonith=0 production_fencing=0\n'
    printf 'scenarios: negative-minority-refusal negative-stale-epoch-refusal negative-fence-unconfirmed-refusal positive-auto-fence-promote rebuild-rejoin-sync\n'
    if [ "$EXPERIMENTAL_HA_AUTO_FAILOVER" -eq 1 ]; then
        printf 'experimental_ha_auto_failover=1 (live drill enabled; production_supported=false; automatic_failover=true; automatic_fencing=true; fencing_kind=local_process_stop)\n'
    else
        printf 'experimental_ha_auto_failover=0 (live requires --experimental-ha-auto-failover)\n'
    fi
    exit 0
fi

# --- Reporting / cleanup helpers -------------------------------------------

# shellcheck disable=SC2329
json_escape() {
    printf '%s' "$1" | tr '\n\t' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# shellcheck disable=SC2329
json_bool() {
    if [ "$1" -eq 1 ] 2>/dev/null; then
        printf 'true'
    else
        printf 'false'
    fi
}

now_ms() {
    "$PERL_BIN" -MTime::HiRes=time -e 'printf "%.0f\n", time()*1000'
}

record_step() {
    local name=$1
    local status=$2
    local detail=$3
    local elapsed_ms=$4
    local secs=$(( elapsed_ms / 1000 ))
    printf '%s\t%s\t%s\t%s\n' "$status" "$name" "$detail" "$secs" >> "$STEPS_FILE"
    info "[$status] $name (${elapsed_ms} ms): $detail"
}

record_transition() {
    local scenario=$1
    local from=$2
    local to=$3
    local reason=$4
    local ts elapsed
    ts=$(now_ms)
    elapsed=$(( ts - SCENARIO_START_MS ))
    printf '%s|%s|%s|%s|%s|%s\n' "$scenario" "$from" "$to" "$reason" "$ts" "$elapsed" >> "$TRANSITIONS_FILE"
    info "[state] scenario=$scenario $from -> $to reason=$reason at_ms=$ts elapsed_ms=$elapsed"
}

# shellcheck disable=SC2329
emit_steps_json() {
    local first=1 status name detail secs
    if [ ! -f "$STEPS_FILE" ]; then
        return 0
    fi
    while IFS=$'\t' read -r status name detail secs; do
        [ -z "$name" ] && continue
        if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
        printf '{"name":"%s","status":"%s","seconds":%s,"detail":"%s"}' \
            "$(json_escape "$name")" "$(json_escape "$status")" "$secs" "$(json_escape "$detail")"
    done < "$STEPS_FILE"
}

# shellcheck disable=SC2329
emit_votes_json() {
    local first=1 scenario epoch candidate witness port decision code response
    if [ ! -f "$VOTES_FILE" ]; then
        return 0
    fi
    while IFS='|' read -r scenario epoch candidate witness port decision code response; do
        [ -z "$scenario" ] && continue
        if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
        printf '{"scenario":"%s","epoch":%s,"candidate":"%s","witness":"%s","port":%s,"decision":"%s","code":"%s","response":"%s"}' \
            "$(json_escape "$scenario")" "$epoch" "$(json_escape "$candidate")" "$(json_escape "$witness")" \
            "$port" "$(json_escape "$decision")" "$(json_escape "$code")" "$(json_escape "$response")"
    done < "$VOTES_FILE"
}

# shellcheck disable=SC2329
emit_transitions_json() {
    local first=1 scenario from to reason at elapsed
    if [ ! -f "$TRANSITIONS_FILE" ]; then
        return 0
    fi
    while IFS='|' read -r scenario from to reason at elapsed; do
        [ -z "$scenario" ] && continue
        if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
        printf '{"scenario":"%s","from":"%s","to":"%s","reason":"%s","at_ms":%s,"elapsed_ms":%s}' \
            "$(json_escape "$scenario")" "$(json_escape "$from")" "$(json_escape "$to")" \
            "$(json_escape "$reason")" "$at" "$elapsed"
    done < "$TRANSITIONS_FILE"
}

# shellcheck disable=SC2329
count_transitions() {
    local n=0 scenario from to reason at elapsed
    if [ -f "$TRANSITIONS_FILE" ]; then
        while IFS='|' read -r scenario from to reason at elapsed; do
            [ -n "$scenario" ] && n=$((n + 1))
        done < "$TRANSITIONS_FILE"
    fi
    printf '%s\n' "$n"
}

# shellcheck disable=SC2329
write_report_to() {
    local out=$1 now_utc duration error_json votes_json steps_json transitions_json transition_count
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    duration=$(( $(date +%s) - START_EPOCH ))
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json="\"$(json_escape "$ERROR_MESSAGE")\""
    else
        error_json="\"\""
    fi
    votes_json=$(emit_votes_json)
    steps_json=$(emit_steps_json)
    transitions_json=$(emit_transitions_json)
    transition_count=$(count_transitions)
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "ha_auto_failover",\n'
        printf '  "status": "%s",\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": "%s",\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": "%s",\n' "$now_utc"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "experimental_ha_auto_failover": true,\n'
        printf '  "production_supported": false,\n'
        printf '  "automatic_failover": true,\n'
        printf '  "automatic_fencing": true,\n'
        printf '  "fencing_kind": "local_process_stop",\n'
        printf '  "consensus_simulation": true,\n'
        printf '  "stonith_proof": false,\n'
        printf '  "production_fencing": false,\n'
        printf '  "topology": "single-host disposable localhost TCP witness simulation + local process-stop fencing only; not multi-host/Byzantine/consensus/STONITH/production HA; no production failure-detector or SLA claim",\n'
        printf '  "gate": {"flag": "--experimental-ha-auto-failover", "default_exit_code": 3, "live_flag_enabled": true, "manual_gated_promotion": false, "bounded_config": true},\n'
        printf '  "config": {"timeout_seconds": %s, "lease_ms": %s, "renew_ms": %s, "failure_timeout_ms": %s, "bounded": true, "rt0_scope": "single-host disposable lab observation only; not production SLA"},\n' \
            "$TIMEOUT" "$LEASE_MS" "$RENEW_MS" "$FAILURE_TIMEOUT_MS"
        printf '  "state_machine": {"name": "experimental_auto_failover_state_machine", "states": ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"], "terminal_refusal_state": "REFUSED", "bounded": true, "transition_count": %s, "transitions": [%s]},\n' \
            "$transition_count" "$transitions_json"
        printf '  "failure_detection": {"model": "bounded-probe-disposable-auto-coordinator", "probes": ["primary_sql_bounded", "old_primary_process_table", "lease_renewal_majority", "lease_expiry", "sync_standby_state"], "minority": {"detected": %s, "signal": "%s", "lease_grants": %s, "refusal_code": "%s"}, "fence_failure": {"detected": true, "signal": "%s", "lease_expired": true, "primary_sql_alive": true}, "positive": {"detected": true, "signal": "%s", "primary_sql_probe": "%s", "lease_expired": %s, "replication_sync": %s, "failure_timeout_ms": %s}},\n' \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_SIGNAL")" "$MINORITY_RENEWAL_GRANTS" "$(json_escape "$MINORITY_RENEWAL_CODE")" \
            "$(json_escape "$FENCE_FAIL_SIGNAL")" "$(json_escape "$AUTO_SIGNAL")" "$(json_escape "$AUTO_PRIMARY_SQL_PROBE")" \
            "$(json_bool "$AUTO_LEASE_EXPIRED")" "$(json_bool "$AUTO_REPLICATION_SYNC")" "$FAILURE_TIMEOUT_MS"
        printf '  "lease": {"voters": %s, "majority": %s, "model": "single-host-localhost-tcp-witness-simulation", "initial_epoch": %s, "new_epoch": %s, "epochs_monotonic": true, "renewal_loop": {"enabled": true, "healthy_renewals": %s, "last_good_ms": %s, "stopped_ms": %s, "stopped": %s}, "initial": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": true, "granted": true}, "healthy_renewal": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}, "minority_renewal": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "minority_promotion_attempt": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "stale_epoch_promotion_attempt": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "fence_failure_quorum_attempt": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}, "auto_failover_quorum_attempt": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}},\n' \
            "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_EPOCH" "$NEW_EPOCH" \
            "$RENEW_HEALTHY_COUNT" "$RENEW_LAST_GOOD_MS" "$RENEW_STOPPED_MS" "$(json_bool "$RENEW_LOOP_STOPPED")" \
            "$INITIAL_EPOCH" "$INITIAL_LEASE_GRANTS" "$QUORUM_MAJORITY" \
            "$INITIAL_EPOCH" "$HEALTHY_RENEWAL_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$HEALTHY_RENEWAL_MAJORITY")" "$(json_bool "$HEALTHY_RENEWAL_MAJORITY")" \
            "$INITIAL_EPOCH" "$MINORITY_RENEWAL_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$MINORITY_RENEWAL_CODE")" "$(json_escape "$MINORITY_RENEWAL_REASON")" \
            "$NEW_EPOCH" "$MINORITY_PROMO_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$MINORITY_PROMO_CODE")" "$(json_escape "$MINORITY_PROMO_REASON")" \
            "$INITIAL_EPOCH" "$STALE_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$STALE_CODE")" "$(json_escape "$STALE_REASON")" \
            "$NEW_EPOCH" "$FENCE_FAIL_QUORUM_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")" "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")" \
            "$NEW_EPOCH" "$AUTO_QUORUM_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$AUTO_QUORUM_MAJORITY")" "$(json_bool "$AUTO_QUORUM_MAJORITY")"
        printf '  "quorum_votes": [%s],\n' "$votes_json"
        printf '  "negative_minority": {"injected": true, "scenario": "loss_of_witness_majority_with_primary_replication_partition", "failure_signal": "%s", "refused": %s, "refusal_code": "%s", "grants": %s, "votes_required": %s, "fence_attempted": false, "fence_not_attempted": %s, "promotion_attempted": false, "promotion_not_attempted": %s, "standby_in_recovery": %s, "timeline_unchanged": %s, "stale_epoch_refused": %s, "stale_epoch_code": "%s", "stale_epoch_grants": %s, "stale_epoch_timeline_unchanged": %s, "stale_epoch_standby_in_recovery": %s},\n' \
            "$(json_escape "$MINORITY_SIGNAL")" "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_PROMO_CODE")" \
            "$MINORITY_PROMO_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$MINORITY_NO_FENCE")" "$(json_bool "$MINORITY_NO_PROMOTE")" \
            "$(json_bool "$MINORITY_STANDBY_RECOVERY")" "$(json_bool "$MINORITY_TIMELINE_UNCHANGED")" \
            "$(json_bool "$STALE_REFUSED")" "$(json_escape "$STALE_CODE")" "$STALE_GRANTS" \
            "$(json_bool "$STALE_TIMELINE_UNCHANGED")" "$(json_bool "$STALE_STANDBY_RECOVERY")"
        printf '  "negative_fence_failure": {"injected": true, "scenario": "ambiguous_fence_confirmation_missing_simulated_fence_command_failure", "failure_signal": "%s", "quorum_granted": %s, "quorum_epoch": %s, "quorum_grants": %s, "fence_attempted": true, "fence_confirmed": false, "fence_action": "simulated-local-process-stop-failure", "fence_error": "%s", "refused": %s, "refusal_code": "%s", "refusal_reason": "%s", "promotion_attempted": false, "promotion_not_attempted": %s, "promotion_performed": false, "standby_in_recovery": %s, "timeline_unchanged": %s, "old_primary_alive": %s, "no_dual_writable": %s},\n' \
            "$(json_escape "$FENCE_FAIL_SIGNAL")" "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")" "$NEW_EPOCH" "$FENCE_FAIL_QUORUM_GRANTS" \
            "$(json_escape "$FENCE_ERROR")" "$(json_bool "$FENCE_FAIL_REFUSED")" "$(json_escape "$FENCE_FAIL_CODE")" "$(json_escape "$FENCE_FAIL_REASON")" \
            "$(json_bool "$FENCE_FAIL_PROMOTE_NOT_ATTEMPTED")" "$(json_bool "$FENCE_FAIL_STANDBY_RECOVERY")" \
            "$(json_bool "$FENCE_FAIL_TIMELINE_UNCHANGED")" "$(json_bool "$FENCE_FAIL_OLD_PRIMARY_ALIVE")" "$(json_bool "$FENCE_FAIL_NO_DUAL_WRITE")"
        printf '  "fence": {"kind": "local_process_stop", "production_fencing": false, "stonith_proof": false, "policy": "automatic-local-process-stop", "action": "SIGCONT+SIGKILL old-primary process tree", "attempted": true, "performed": %s, "confirmed": %s, "confirmation_method": "process-table empty + bounded write probe rejected", "process_count_before": %s, "process_count_after": %s, "before_promotion": %s, "old_primary_stopped_before_promotion": %s, "fence_confirmed_before_promotion": %s, "post_fence_write_probe": "%s", "old_primary_accepted_write_after_fence": %s, "post_promotion_write_probe": "%s", "old_primary_accepted_write_after_promotion": %s},\n' \
            "$(json_bool "$FENCE_PERFORMED")" "$(json_bool "$FENCE_CONFIRMED")" \
            "$FENCE_PROCESS_COUNT_BEFORE" "$FENCE_PROCESS_COUNT_AFTER" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_STOPPED_BEFORE")" "$(json_bool "$FENCE_CONFIRMED")" \
            "$(json_escape "$FENCE_POST_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_FENCE")" \
            "$(json_escape "$FENCE_POST_PROMOTION_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION")"
        printf '  "promotion": {"allowed": %s, "performed": %s, "allowed_reason": "%s", "pg_promote_result": "%s", "fence_before_promote": %s, "fence_confirmed_before_promote": %s, "quorum_majority": %s, "quorum_epoch": %s, "refused_minority": %s, "refused_minority_reason": "%s", "refused_fence_unconfirmed": %s, "refused_fence_unconfirmed_reason": "%s", "copied_sync_names": "%s", "copied_sync_names_cleared": %s, "post_promote_rows": "%s"},\n' \
            "$(json_bool "$PROMOTION_ALLOWED")" "$(json_bool "$PROMOTION_PERFORMED")" \
            "$(json_escape "$PROMOTION_ALLOWED_REASON")" "$(json_escape "$PROMOTION_PG_RESULT")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_CONFIRMED")" \
            "$(json_bool "$AUTO_QUORUM_MAJORITY")" "$NEW_EPOCH" \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_PROMO_CODE")" \
            "$(json_bool "$FENCE_FAIL_REFUSED")" "$(json_escape "$FENCE_FAIL_CODE")" \
            "$(json_escape "$COPIED_SYNC_NAMES")" "$(json_bool "$COPIED_SYNC_CLEARED")" "$(json_escape "$POST_PROMOTE_ROWS")"
        printf '  "old_timeline": %s,\n' "$OLD_TIMELINE"
        printf '  "new_timeline": %s,\n' "$NEW_TIMELINE"
        printf '  "timeline_bumped": %s,\n' "$(json_bool "$TIMELINE_BUMPED")"
        printf '  "acked_rows": "%s",\n' "$(json_escape "$ACKED_ROWS")"
        printf '  "acked_checksum": "%s",\n' "$(json_escape "$ACKED_CHECKSUM")"
        printf '  "local_only_rows": "%s",\n' "$(json_escape "$LOCAL_ONLY_ROWS")"
        printf '  "unacked_rows": "",\n'
        printf '  "acked_rows_preserved": %s,\n' "$(json_bool "$ACKED_ROWS_PRESERVED")"
        printf '  "local_only_absent_on_promoted": %s,\n' "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")"
        printf '  "no_dual_writable_rows": %s,\n' "$(json_bool "$NO_DUAL_WRITABLE_ROWS")"
        printf '  "blocked_sync": {"wait_event": "%s", "canceled_without_sync_ack": %s, "local_commit_after_cancel": %s, "local_only_row": 902},\n' \
            "$(json_escape "$BLOCKED_WAIT_EVENT")" "$(json_bool "$BLOCKED_CANCELED")" "$(json_bool "$BLOCKED_LOCAL_COMMIT")"
        printf '  "rejoin": {"rebuilt_via_pg_basebackup": %s, "pg_verifybackup": %s, "timeline_replaced": %s, "received_tli": %s, "caught_up": %s, "checksum": "%s", "async_state": "%s", "sync_state": "%s", "acked_rows_preserved": %s, "local_only_excluded": %s, "new_sync_rows": "%s", "new_sync_checksum": "%s", "new_sync_rows_replicated": %s, "final_checksum": "%s"},\n' \
            "$(json_bool "$REBUILD_BASEBACKUP")" "$(json_bool "$REBUILD_VERIFYBACKUP")" \
            "$(json_bool "$REJOIN_TIMELINE_REPLACED")" "$REJOIN_RECEIVED_TLI" "$(json_bool "$REJOIN_CAUGHT_UP")" \
            "$(json_escape "$REJOIN_CHECKSUM")" "$(json_escape "$REJOIN_ASYNC_STATE")" "$(json_escape "$REJOIN_SYNC_STATE")" \
            "$(json_bool "$REJOIN_ACKED_OK")" "$(json_bool "$REJOIN_LOCAL_EXCLUDED")" \
            "$(json_escape "$NEW_SYNC_ROWS")" "$(json_escape "$NEW_SYNC_CHECKSUM")" \
            "$(json_bool "$REJOIN_NEW_SYNC_OK")" "$(json_escape "$FINAL_CHECKSUM")"
        printf '  "rto_rpo": {"scope": "single-host disposable lab observation only; not production SLA/guarantee", "failure_injected_at_ms": %s, "failure_detected_at_ms": %s, "fence_completed_at_ms": %s, "promotion_completed_at_ms": %s, "failover_rto_ms": %s, "acked_rpo_rows_lost": 0, "acked_rows_preserved": %s, "local_only_rows_excluded_on_promoted": %s},\n' \
            "$AUTO_FAILURE_INJECTED_MS" "$AUTO_DETECTED_MS" "$AUTO_FENCE_DONE_MS" "$AUTO_PROMOTED_MS" \
            "$AUTO_RTO_MS" "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")"
        printf '  "steps": [%s]\n' "$steps_json"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-ha-auto-failover-report.XXXXXX") || {
        printf '%s: warning: could not create temporary report file\n' "$SCRIPT_NAME" >&2
        return 1
    }
    if ! write_report_to "$tmp"; then
        rm -f -- "$tmp"
        printf '%s: warning: failed to build JSON report\n' "$SCRIPT_NAME" >&2
        return 1
    fi
    cat "$tmp"
    if [ -n "$REPORT_FILE" ]; then
        if ! cp "$tmp" "$REPORT_FILE"; then
            printf '%s: error: failed to write report to %s\n' "$SCRIPT_NAME" "$REPORT_FILE" >&2
            FINAL_STATUS=FAIL
            if [ -z "$FINAL_EXIT" ] || [ "$FINAL_EXIT" -eq 0 ]; then
                FINAL_EXIT=1
            fi
        fi
    fi
    if [ "$KEEP" -eq 1 ] && [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
        cp "$tmp" "$RUN_DIR/report.json" 2>/dev/null || true
    fi
    rm -f -- "$tmp"
    return 0
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    local saved_exit pid
    trap - EXIT INT TERM
    if [ -z "$FINAL_EXIT" ]; then
        if [ "$status" -ne 0 ]; then
            FINAL_EXIT=$status
            FINAL_STATUS=FAIL
        else
            FINAL_EXIT=0
        fi
    fi
    if [ "$FINAL_STATUS" = "FAIL" ] && [ -z "$ERROR_MESSAGE" ] && [ "${FINAL_EXIT:-0}" -ne 0 ]; then
        ERROR_MESSAGE="command failed with exit status $FINAL_EXIT"
    fi
    set +e
    if [ "$REPORT_ENABLED" -eq 1 ]; then
        if [ -n "$RENEW_PID" ]; then
            kill -TERM "$RENEW_PID" 2>/dev/null || true
            wait "$RENEW_PID" 2>/dev/null || true
            RENEW_PID=""
        fi
        if [ -n "$PENDING_CLIENT_PID" ]; then
            kill "$PENDING_CLIENT_PID" 2>/dev/null || true
            wait "$PENDING_CLIENT_PID" 2>/dev/null || true
            PENDING_CLIENT_PID=""
        fi
        if [ -n "$PROXY_PID" ]; then
            kill -TERM "$PROXY_PID" 2>/dev/null || true
            wait "$PROXY_PID" 2>/dev/null || true
            PROXY_PID=""
        fi
        for pid in "$WITNESS1_PID" "$WITNESS2_PID" "$WITNESS3_PID"; do
            if [ -n "$pid" ]; then
                kill -TERM "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            fi
        done
        WITNESS1_PID=""
        WITNESS2_PID=""
        WITNESS3_PID=""
        if [ -n "$PRIMARY_DATA" ]; then term_tree "$PRIMARY_DATA" 2>/dev/null || true; fi
        if [ -n "$STANDBY_DATA" ]; then term_tree "$STANDBY_DATA" 2>/dev/null || true; fi
        if ! emit_report; then
            if [ "$FINAL_STATUS" != "FAIL" ]; then
                FINAL_STATUS=FAIL
                FINAL_EXIT=1
            fi
        fi
        if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
            if [ "$KEEP" -eq 1 ]; then
                info "kept disposable run directory: $RUN_DIR"
            else
                rm -rf -- "$RUN_DIR" 2>/dev/null || true
            fi
        fi
    fi
    set -e
    saved_exit=$FINAL_EXIT
    exit "$saved_exit"
}
trap cleanup EXIT
trap 'ERROR_MESSAGE="interrupted by signal"; FINAL_STATUS=FAIL; FINAL_EXIT=130; exit 130' INT
trap 'ERROR_MESSAGE="terminated by signal"; FINAL_STATUS=FAIL; FINAL_EXIT=143; exit 143' TERM

# --- Witness / quorum / lease helpers --------------------------------------

witness_port_of() {
    case "$1" in
        1) printf '%s\n' "$WITNESS1_PORT" ;;
        2) printf '%s\n' "$WITNESS2_PORT" ;;
        3) printf '%s\n' "$WITNESS3_PORT" ;;
    esac
}

start_witness() {
    local idx=$1 port w state log ready pid end
    w="w$idx"
    port=$(witness_port_of "$idx")
    state="$RUN_DIR/witness/$w.state"
    log="$LOG_DIR/witness-$w.log"
    ready="$RUN_DIR/witness/$w.ready"
    rm -f "$ready"
    "$PERL_BIN" "$WITNESS_SCRIPT" --listen-port "$port" --state-file "$state" \
        --log "$log" --ready-file "$ready" >>"$LOG_DIR/witness-$w-stderr.log" 2>&1 &
    pid=$!
    case "$idx" in
        1) WITNESS1_PID=$pid ;;
        2) WITNESS2_PID=$pid ;;
        3) WITNESS3_PID=$pid ;;
    esac
    end=$(( $(date +%s) + TIMEOUT ))
    while [ ! -s "$ready" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            tail -n 20 "$LOG_DIR/witness-$w-stderr.log" >&2 || true
            die "witness $w exited before listening on port $port"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "witness $w did not start listening within ${TIMEOUT}s"
        fi
        sleep 0.05
    done
    info "witness $w listening on 127.0.0.1:$port (pid $pid)"
}

stop_witness() {
    local idx=$1 pid i=0
    case "$idx" in
        1) pid=$WITNESS1_PID ;;
        2) pid=$WITNESS2_PID ;;
        3) pid=$WITNESS3_PID ;;
    esac
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 40 ]; do
            sleep 0.05
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    fi
    case "$idx" in
        1) WITNESS1_PID="" ;;
        2) WITNESS2_PID="" ;;
        3) WITNESS3_PID="" ;;
    esac
    rm -f "$RUN_DIR/witness/w$idx.ready"
}

witness_rpc() {
    local port=$1 req=$2 resp
    # shellcheck disable=SC2016
    resp=$("$PERL_BIN" -MIO::Socket::INET -e '
        my ($port, $req) = @ARGV;
        my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $port,
            Proto => "tcp", Timeout => 3)
            or do { print "UNAVAILABLE code=CONNECT_FAILED\n"; exit 0; };
        print $s "$req\n";
        my $line = <$s>;
        if (!defined $line) { print "UNAVAILABLE code=NO_RESPONSE\n"; }
        else { chomp $line; print "$line\n"; }
    ' "$port" "$req" 2>/dev/null) || resp="UNAVAILABLE code=CLIENT_ERROR"
    printf '%s\n' "$resp"
}

lease_vote_quiet() {
    local epoch=$1 candidate=$2
    local i port resp
    QV_GRANTS=0
    QV_AVAILABLE=0
    QV_MAJORITY=0
    QV_REFUSAL_CODE=""
    i=1
    while [ "$i" -le 3 ]; do
        port=$(witness_port_of "$i")
        resp=$(witness_rpc "$port" "VOTE $epoch $candidate $LEASE_MS")
        case "$resp" in
            GRANTED*)
                QV_GRANTS=$((QV_GRANTS + 1))
                QV_AVAILABLE=$((QV_AVAILABLE + 1))
                ;;
            REFUSED*)
                QV_AVAILABLE=$((QV_AVAILABLE + 1))
                if [ -z "$QV_REFUSAL_CODE" ]; then
                    QV_REFUSAL_CODE=$(printf '%s\n' "$resp" | sed -n 's/.*code=\([A-Z0-9_]*\).*/\1/p')
                    if [ -z "$QV_REFUSAL_CODE" ]; then QV_REFUSAL_CODE="REFUSED"; fi
                fi
                ;;
            *)
                ;;
        esac
        i=$((i + 1))
    done
    if [ "$QV_GRANTS" -ge "$QUORUM_MAJORITY" ]; then
        QV_MAJORITY=1
    else
        QV_MAJORITY=0
        if [ -z "$QV_REFUSAL_CODE" ]; then QV_REFUSAL_CODE="NO_MAJORITY"; fi
    fi
}

quorum_vote() {
    local scenario=$1 epoch=$2 candidate=$3
    local i w port resp decision code
    QV_GRANTS=0
    QV_AVAILABLE=0
    QV_MAJORITY=0
    QV_REFUSAL_CODE=""
    i=1
    while [ "$i" -le 3 ]; do
        w="w$i"
        port=$(witness_port_of "$i")
        resp=$(witness_rpc "$port" "VOTE $epoch $candidate $LEASE_MS")
        case "$resp" in
            GRANTED*)
                decision="GRANTED"
                code=""
                QV_GRANTS=$((QV_GRANTS + 1))
                QV_AVAILABLE=$((QV_AVAILABLE + 1))
                ;;
            REFUSED*)
                decision="REFUSED"
                QV_AVAILABLE=$((QV_AVAILABLE + 1))
                code=$(printf '%s\n' "$resp" | sed -n 's/.*code=\([A-Z0-9_]*\).*/\1/p')
                if [ -z "$code" ]; then code="REFUSED"; fi
                if [ -z "$QV_REFUSAL_CODE" ]; then QV_REFUSAL_CODE=$code; fi
                ;;
            UNAVAILABLE*)
                decision="UNAVAILABLE"
                code=$(printf '%s\n' "$resp" | sed -n 's/.*code=\([A-Z0-9_]*\).*/\1/p')
                if [ -z "$code" ]; then code="UNAVAILABLE"; fi
                ;;
            *)
                decision="UNAVAILABLE"
                code="BAD_RESPONSE"
                ;;
        esac
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$scenario" "$epoch" "$candidate" "$w" "$port" "$decision" "$code" "$resp" >> "$VOTES_FILE"
        i=$((i + 1))
    done
    if [ "$QV_GRANTS" -ge "$QUORUM_MAJORITY" ]; then
        QV_MAJORITY=1
    else
        QV_MAJORITY=0
        if [ -z "$QV_REFUSAL_CODE" ]; then
            QV_REFUSAL_CODE="NO_MAJORITY"
        fi
    fi
}

lease_status_field() {
    local key=$1
    if [ ! -f "$LEASE_STATUS_FILE" ]; then
        printf '\n'
        return 0
    fi
    sed -n "s/.*$key=\\([^ ]*\\).*/\\1/p" "$LEASE_STATUS_FILE" | head -n 1
}

last_good_lease_ms() {
    if [ ! -s "$LEASE_GOOD_FILE" ]; then
        printf '0\n'
        return 0
    fi
    tail -n 1 "$LEASE_GOOD_FILE"
}

lease_renewal_loop() {
    local ts grants available majority code reason
    while [ -f "$RENEW_RUN_FILE" ]; do
        lease_vote_quiet "$INITIAL_EPOCH" "primary"
        ts=$(now_ms)
        grants=$QV_GRANTS
        available=$QV_AVAILABLE
        if [ "$QV_MAJORITY" -eq 1 ]; then
            majority=1
            code="OK"
            reason="renewal_majority"
            echo "$ts" >> "$LEASE_GOOD_FILE"
        else
            majority=0
            code=$QV_REFUSAL_CODE
            if [ -z "$code" ]; then code="NO_MAJORITY"; fi
            reason="renewal_majority_lost"
        fi
        printf 'ts_ms=%s grants=%s available=%s majority=%s code=%s reason=%s\n' \
            "$ts" "$grants" "$available" "$majority" "$code" "$reason" > "$LEASE_STATUS_FILE.tmp"
        mv "$LEASE_STATUS_FILE.tmp" "$LEASE_STATUS_FILE"
        sleep "$RENEW_SLEEP_SEC"
    done
}

start_renewal_loop() {
    RENEW_SLEEP_SEC=$(awk -v ms="$RENEW_MS" 'BEGIN { printf "%.3f", ms / 1000.0 }')
    : > "$LEASE_GOOD_FILE"
    : > "$RENEW_RUN_FILE"
    ( lease_renewal_loop ) &
    RENEW_PID=$!
    info "lease renewal loop started (pid $RENEW_PID, epoch $INITIAL_EPOCH, renew ${RENEW_MS}ms, lease ${LEASE_MS}ms)"
}

stop_renewal_loop() {
    if [ -n "$RENEW_PID" ]; then
        rm -f "$RENEW_RUN_FILE"
        kill -TERM "$RENEW_PID" 2>/dev/null || true
        wait "$RENEW_PID" 2>/dev/null || true
        RENEW_PID=""
    fi
    RENEW_STOPPED_MS=$(now_ms)
    RENEW_LOOP_STOPPED=1
}

# --- Server / psql helpers -------------------------------------------------

socket_psql() {
    local port=$1
    shift
    "$PG_PSQL" -X -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$port" -U postgres -d postgres -At "$@"
}

sql_port() {
    local port=$1
    shift
    PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" \
        -U postgres -d postgres -At "$@"
}

p_sql() {
    sql_port "$PRIMARY_PORT" "$@"
}

r1_sql() {
    sql_port "$STANDBY_PORT" "$@"
}

# shellcheck disable=SC2329
pids_of() {
    ps -eo pid,ppid,args | awk -v d="$1" '
        {
            n = NR
            pid[n] = $1
            ppid[n] = $2
            line[n] = $0
            par[$1] = $2
        }
        END {
            for (i = 1; i <= n; i++) {
                if (index(line[i], d) && line[i] !~ /awk/) {
                    root[pid[i]] = 1
                }
            }
            for (i = 1; i <= n; i++) {
                p = pid[i]
                steps = 0
                while (p != "" && p != 0 && p != 1 && steps < 64) {
                    if (p in root) {
                        print pid[i]
                        break
                    }
                    p = par[p]
                    steps++
                }
            }
        }'
}

count_tree() {
    local n=0 p
    for p in $(pids_of "$1"); do
        n=$((n + 1))
    done
    printf '%s\n' "$n"
}

stop_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -STOP "$p" 2>/dev/null || true
    done
}

# shellcheck disable=SC2329
cont_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -CONT "$p" 2>/dev/null || true
    done
}

kill_tree() {
    local p
    for p in $(pids_of "$1"); do
        kill -9 "$p" 2>/dev/null || true
    done
}

# shellcheck disable=SC2329
term_tree() {
    local d=$1
    local p
    cont_tree "$d"
    for p in $(pids_of "$d"); do
        kill -INT "$p" 2>/dev/null || true
    done
    sleep 1
    kill_tree "$d"
}

wait_ready_port() {
    local port=$1
    local desc=$2
    local log=$3
    local data=$4
    local end=$(( $(date +%s) + TIMEOUT * 2 ))
    while :; do
        if socket_psql "$port" -c "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        if [ -n "$data" ] && [ -z "$(pids_of "$data")" ]; then
            tail -n 40 "$log" >&2 || true
            die "$desc exited before becoming ready"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            tail -n 40 "$log" >&2 || true
            die "$desc did not become ready within timeout"
        fi
        sleep 0.25
    done
}

wait_for_port_sql() {
    local desc=$1
    local timeout=$2
    local port=$3
    local sql=$4
    local expected=$5
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(sql_port "$port" -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

start_pgrust_server() {
    local data=$1
    local log=$2
    local port=$3
    local conninfo=${4:-}
    local args=(-D "$data" -k "$SOCKET_DIR" -p "$port" -c listen_addresses=127.0.0.1 \
        -c io_method=sync -c max_stack_depth=60000)
    if [ -n "$conninfo" ]; then
        args+=(-c "primary_conninfo=$conninfo")
    fi
    (
        cd "$RUN_DIR"
        exec "$PGRUST_POSTGRES" "${args[@]}"
    ) >>"$log" 2>&1 &
}

start_proxy() {
    PROXY_READY_FILE="$RUN_DIR/proxy.ready"
    rm -f "$PROXY_READY_FILE" "$PROXY_READY_FILE.tmp"
    "$PERL_BIN" "$PROXY_SCRIPT" --listen-host 127.0.0.1 --listen-port "$PROXY_PORT" \
        --target-host 127.0.0.1 --target-port "$PRIMARY_PORT" \
        --delay-ms 0 --log "$LOG_DIR/proxy.log" \
        --ready-file "$PROXY_READY_FILE" >>"$LOG_DIR/proxy-stderr.log" 2>&1 &
    PROXY_PID=$!
    local end=$(( $(date +%s) + TIMEOUT ))
    while [ ! -s "$PROXY_READY_FILE" ]; do
        if ! kill -0 "$PROXY_PID" 2>/dev/null; then
            tail -n 20 "$LOG_DIR/proxy-stderr.log" >&2 || true
            die "partition proxy exited before listening on port $PROXY_PORT"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "partition proxy did not start listening within ${TIMEOUT}s"
        fi
        sleep 0.05
    done
}

start_background_commit() {
    local out=$1
    local sql=$2
    PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -d postgres -At \
        -c "$sql" >"$out" 2>&1 &
    PENDING_CLIENT_PID=$!
}

client_alive() {
    [ -n "$PENDING_CLIENT_PID" ] && kill -0 "$PENDING_CLIENT_PID" 2>/dev/null
}

wait_client_complete() {
    local desc=$1
    local timeout=$2
    local pid=$PENDING_CLIENT_PID
    local end=$(( $(date +%s) + timeout ))
    local rc=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$end" ]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            PENDING_CLIENT_PID=""
            die "timed out waiting for $desc"
        fi
        sleep 0.1
    done
    if wait "$pid"; then rc=0; else rc=$?; fi
    PENDING_CLIENT_PID=""
    if [ "$rc" -ne 0 ]; then
        die "$desc exited with status $rc"
    fi
}

run_limited() {
    local secs=$1
    local out=$2
    shift 2
    "$@" >"$out" 2>&1 &
    local pid=$!
    local i=0
    local max=$((secs * 10))
    local rc=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$i" -ge "$max" ]; then
            kill -9 "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.1
        i=$((i + 1))
    done
    if wait "$pid"; then rc=0; else rc=$?; fi
    return "$rc"
}

tli_of_port() {
    local port=$1 hex
    hex=$(sql_port "$port" -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f])
            printf '%s\n' "$((16#$hex))"
            ;;
        *) printf '0\n' ;;
    esac
}

probe_primary_sql_bounded() {
    local out=$1 rc=0
    local pid i=0
    PGCONNECT_TIMEOUT=1 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -d postgres -At \
        -c "SET statement_timeout=400; SELECT 1" >"$out" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$i" -ge 12 ]; then
            kill -9 "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.1
        i=$((i + 1))
    done
    if wait "$pid"; then rc=0; else rc=$?; fi
    return "$rc"
}

probe_write_old_primary() {
    local row=$1
    local out=$2
    run_limited 3 "$out" env PGCONNECT_TIMEOUT=1 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U postgres -d postgres -At \
        -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES ($row, 'ha_auto_post_fence_probe');"
}

wait_failure_window() {
    local ms=$1
    local deadline now
    deadline=$(( $(now_ms) + ms ))
    while :; do
        now=$(now_ms)
        if [ "$now" -ge "$deadline" ]; then
            break
        fi
        sleep 0.05
    done
}

fence_local_process_stop() {
    local mode=$1
    local p pids after_count probe_out probe_rc i
    pids=$(pids_of "$PRIMARY_DATA")
    FENCE_PROCESS_COUNT_BEFORE=$(count_tree "$PRIMARY_DATA")
    if [ "$mode" = "simulate-failure" ]; then
        FENCE_PERFORMED=0
        FENCE_CONFIRMED=0
        FENCE_ERROR="simulated fence command failure: local stop shim did not confirm old primary stopped"
        info "fence shim: $FENCE_ERROR"
        return 1
    fi
    for p in $pids; do
        kill -CONT "$p" 2>/dev/null || true
        kill -KILL "$p" 2>/dev/null || true
    done
    i=0
    while [ "$i" -lt 80 ]; do
        after_count=$(count_tree "$PRIMARY_DATA")
        if [ "$after_count" -eq 0 ]; then
            break
        fi
        sleep 0.05
        i=$((i + 1))
    done
    FENCE_PROCESS_COUNT_AFTER=$(count_tree "$PRIMARY_DATA")
    if [ "$FENCE_PROCESS_COUNT_AFTER" -ne 0 ]; then
        FENCE_PERFORMED=0
        FENCE_CONFIRMED=0
        FENCE_ERROR="old primary processes still present after local process stop ($FENCE_PROCESS_COUNT_AFTER)"
        return 1
    fi
    probe_out="$RUN_DIR/post_fence_probe_${mode}.out"
    set +e
    probe_write_old_primary 903 "$probe_out"
    probe_rc=$?
    set -e
    if [ "$probe_rc" -eq 0 ]; then
        FENCE_ACCEPTED_WRITE_AFTER_FENCE=1
        FENCE_PERFORMED=0
        FENCE_CONFIRMED=0
        FENCE_ERROR="old primary unexpectedly accepted write probe row 903 after fence"
        return 1
    fi
    if [ "$probe_rc" -eq 124 ]; then
        FENCE_POST_PROBE="timeout"
    else
        FENCE_POST_PROBE="connection_failed_rc=$probe_rc"
    fi
    FENCE_PERFORMED=1
    FENCE_CONFIRMED=1
    return 0
}

# ---------------------------------------------------------------------------
# Live drill
# ---------------------------------------------------------------------------

START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_DIR=$(mktemp -d "$WORK_DIR/ha-auto-failover-drill.XXXXXX") || die "cannot create disposable run dir under $WORK_DIR"
REPORT_ENABLED=1
PRIMARY_DATA="$RUN_DIR/primary"
STANDBY_DATA="$RUN_DIR/standby"
SOCKET_DIR="$RUN_DIR/sock"
LOG_DIR="$RUN_DIR/logs"
PRIMARY_LOG="$LOG_DIR/primary.log"
STANDBY_LOG="$LOG_DIR/standby.log"
STEPS_FILE="$RUN_DIR/steps.tsv"
VOTES_FILE="$RUN_DIR/quorum_votes.tsv"
TRANSITIONS_FILE="$RUN_DIR/transitions.tsv"
LEASE_STATUS_FILE="$RUN_DIR/lease_status.txt"
LEASE_GOOD_FILE="$RUN_DIR/lease_good.tsv"
RENEW_RUN_FILE="$RUN_DIR/renew.run"
: > "$STEPS_FILE"
: > "$VOTES_FILE"
: > "$TRANSITIONS_FILE"
: > "$LEASE_GOOD_FILE"
mkdir -p "$PRIMARY_DATA" "$STANDBY_DATA" "$SOCKET_DIR" "$LOG_DIR" "$RUN_DIR/witness"

export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
ulimit -s 65520 2>/dev/null || true

info "ha_auto_failover_drill: $PGRUST_VERSION / $PGRUST_INITDB_VERSION / $PG_TOOLS_VERSION"
info "state machine: STABLE->SUSPECT->FENCING->PROMOTING->REJOIN (bounded failure window ${FAILURE_TIMEOUT_MS}ms, lease ${LEASE_MS}ms, renew ${RENEW_MS}ms)"
info "topology: single-host disposable pgrust sync pair + 3 localhost TCP witnesses; local process-stop fencing only (not production HA/consensus/STONITH)"
info "ports: primary=$PRIMARY_PORT standby=$STANDBY_PORT proxy=$PROXY_PORT witness1=$WITNESS1_PORT witness2=$WITNESS2_PORT witness3=$WITNESS3_PORT"

# --- Step 1: witnesses, lease epoch 1, renewal loop -----------------------

t0=$(now_ms)
start_witness 1
start_witness 2
start_witness 3
quorum_vote initial_lease "$INITIAL_EPOCH" "primary"
INITIAL_LEASE_GRANTS=$QV_GRANTS
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "initial primary lease epoch $INITIAL_EPOCH did not get majority (grants=$QV_GRANTS)"
fi
quorum_vote primary_renewal_healthy "$INITIAL_EPOCH" "primary"
HEALTHY_RENEWAL_GRANTS=$QV_GRANTS
if [ "$QV_MAJORITY" -ne 1 ]; then
    die "healthy primary lease renewal did not get majority (grants=$QV_GRANTS)"
fi
HEALTHY_RENEWAL_MAJORITY=1
start_renewal_loop
renew_end=$(( $(date +%s) + TIMEOUT ))
while :; do
    if [ -s "$LEASE_GOOD_FILE" ]; then
        RENEW_HEALTHY_COUNT=$(wc -l < "$LEASE_GOOD_FILE" | tr -d ' ')
        if [ "$RENEW_HEALTHY_COUNT" -ge 2 ]; then
            break
        fi
    fi
    if [ "$(date +%s)" -ge "$renew_end" ]; then
        die "renewal loop did not observe healthy majority renewals"
    fi
    sleep 0.05
done
RENEW_LAST_GOOD_MS=$(last_good_lease_ms)
record_step "initial_lease" "PASS" "single-host 3-voter witness simulation; primary lease epoch $INITIAL_EPOCH granted $INITIAL_LEASE_GRANTS/3; healthy renewal loop ran $RENEW_HEALTHY_COUNT majorities (last_good_ms=$RENEW_LAST_GOOD_MS); production_supported=false" "$(( $(now_ms) - t0 ))"

# --- Step 2: disposable primary + sync standby via proxy ------------------

t0=$(now_ms)
"$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
    -U postgres -A trust --data-checksums >"$LOG_DIR/primary-initdb.log" 2>&1 \
    || die "pgrust initdb failed (see $LOG_DIR/primary-initdb.log)"
cat >> "$PRIMARY_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCKET_DIR'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
max_prepared_transactions = 10
hot_standby = on
wal_receiver_status_interval = 1
log_min_messages = debug1
EOF
cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
start_pgrust_server "$PRIMARY_DATA" "$PRIMARY_LOG" "$PRIMARY_PORT"
wait_ready_port "$PRIMARY_PORT" "auto-failover primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
p_sql -c "CREATE TABLE sync_drill_items (id int PRIMARY KEY, note text); INSERT INTO sync_drill_items VALUES (0, 'seed');" >/dev/null \
    || die "failed to seed primary table"
p_sql -c "ALTER SYSTEM SET synchronous_standby_names = 's1';" >/dev/null \
    || die "failed to configure synchronous_standby_names=s1"
p_sql -c "SELECT pg_reload_conf();" >/dev/null || die "failed to reload synchronous_standby_names=s1"
if [ "$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)" != "s1" ]; then
    die "primary synchronous_standby_names was not set to s1"
fi
start_proxy
if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$STANDBY_DATA" \
    -X stream -c fast -w >"$LOG_DIR/standby-basebackup.log" 2>&1; then
    tail -n 40 "$LOG_DIR/standby-basebackup.log" >&2 || true
    die "pg_basebackup for standby failed"
fi
"$PG_VERIFYBACKUP" "$STANDBY_DATA" >"$LOG_DIR/standby-verifybackup.log" 2>&1 \
    || die "pg_verifybackup for standby failed"
cat > "$STANDBY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
cat >> "$STANDBY_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $STANDBY_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
synchronous_standby_names = 's1'
log_min_messages = debug1
EOF
: > "$STANDBY_DATA/standby.signal"
STANDBY_CONNINFO="host=127.0.0.1 port=$PROXY_PORT user=postgres application_name=s1 connect_timeout=10"
start_pgrust_server "$STANDBY_DATA" "$STANDBY_LOG" "$STANDBY_PORT" "$STANDBY_CONNINFO"
wait_ready_port "$STANDBY_PORT" "auto-failover standby s1" "$STANDBY_LOG" "$STANDBY_DATA"
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby s1 is not in recovery"
fi
wait_for_port_sql "standby s1 streaming sync through proxy" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (900, 'ha_auto_acked_on');" >/dev/null \
    || die "pre-partition sync commit row 900 failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (901, 'ha_auto_acked_apply');" >/dev/null \
    || die "pre-partition remote_apply commit row 901 failed"
wait_for_port_sql "acked rows 900,901 on standby s1" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT count(*) FROM sync_drill_items WHERE id IN (900, 901)" "2"
ACKED_ROWS="900,901"
ACKED_CHECKSUM_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id IN (900, 901)"
ACKED_CHECKSUM=$(p_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
standby_acked_sum=$(r1_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$ACKED_CHECKSUM" ] || [ "$ACKED_CHECKSUM" != "$standby_acked_sum" ]; then
    die "acked checksum mismatch primary='$ACKED_CHECKSUM' standby='$standby_acked_sum'"
fi
OLD_TIMELINE=$(tli_of_port "$PRIMARY_PORT")
if [ "$OLD_TIMELINE" -ne 1 ]; then
    die "expected fresh primary timeline 1, got $OLD_TIMELINE"
fi
record_step "cluster_sync_acked" "PASS" "disposable pgrust primary + sync standby s1 (via deterministic TCP proxy) streaming sync; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM verified on both; old timeline=$OLD_TIMELINE" "$(( $(now_ms) - t0 ))"

# --- Step 3: negative B — loss of witness majority + partition ------------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
info "negative B injection: kill witnesses w2/w3 + drop proxy connections (SIGUSR1); renewal loop loses majority"
MINORITY_INJECT_MS=$(now_ms)
stop_witness 2
stop_witness 3
if ! kill -USR1 "$PROXY_PID" 2>/dev/null; then
    die "could not signal partition proxy drop (SIGUSR1) pid $PROXY_PID"
fi
wait_for_port_sql "standby s1 walsender gone after proxy drop" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1') = 0" "t"

# Observe the renewal loop losing majority with only w1 available.
renew_fail_end=$(( $(date +%s) + TIMEOUT ))
while :; do
    st_ts=$(lease_status_field ts_ms)
    st_maj=$(lease_status_field majority)
    st_grants=$(lease_status_field grants)
    st_code=$(lease_status_field code)
    if [ -n "$st_ts" ] && [ "$st_ts" -ge "$MINORITY_INJECT_MS" ] \
        && [ "$st_maj" = "0" ] && [ "$st_grants" -le 1 ]; then
        MINORITY_RENEWAL_GRANTS=$st_grants
        MINORITY_RENEWAL_CODE=$st_code
        break
    fi
    if [ "$(date +%s)" -ge "$renew_fail_end" ]; then
        die "renewal loop did not observe lost majority (last grants=$st_grants majority=$st_maj code=$st_code)"
    fi
    sleep 0.05
done
MINORITY_RENEWAL_REASON="primary lease epoch $INITIAL_EPOCH renewal in witness minority refused: ${MINORITY_RENEWAL_GRANTS}/3 grants, majority $QUORUM_MAJORITY required (${MINORITY_RENEWAL_CODE}; w2/w3 unavailable)"
MINORITY_SIGNAL="lease_renewal_majority_lost: grants=${MINORITY_RENEWAL_GRANTS}/3 code=${MINORITY_RENEWAL_CODE}; replication partitioned"
record_transition "negative_minority" "STABLE" "SUSPECT" "failure_signal=${MINORITY_SIGNAL}" "$MINORITY_INJECT_MS"
stop_renewal_loop

# Blocked sync commit -> canceled -> local-only row 902 on the partitioned primary.
BLOCKED_SYNC_OUT="$RUN_DIR/blocked_sync.out"
start_background_commit "$BLOCKED_SYNC_OUT" \
    "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (902, 'ha_auto_local_only');"
sleep 1.5
if ! client_alive; then
    die "sync commit row 902 completed while proxy was partitioned (silent ack risk)"
fi
BLOCKED_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%ha_auto_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$BLOCKED_WAIT_EVENT" != "SyncRep" ]; then
    die "partitioned sync commit wait_event='$BLOCKED_WAIT_EVENT' (expected SyncRep)"
fi
blocked_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%ha_auto_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$blocked_victim" ]; then
    die "could not find partitioned sync waiter backend"
fi
p_sql -c "SELECT pg_cancel_backend($blocked_victim)" >/dev/null 2>&1 \
    || die "pg_cancel_backend on partitioned sync waiter failed"
wait_client_complete "canceled partitioned sync commit" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$BLOCKED_SYNC_OUT"; then
    die "canceled sync commit missing C warning: $(cat "$BLOCKED_SYNC_OUT")"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "1" ]; then
    die "canceled sync row 902 was not committed locally per C SyncRep cancel semantics"
fi
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 902 unexpectedly present on standby"
fi
BLOCKED_CANCELED=1
BLOCKED_LOCAL_COMMIT=1
LOCAL_ONLY_ROWS="902"

# Bounded failure window before the coordinator attempts quorum acquisition.
wait_failure_window "$FAILURE_TIMEOUT_MS"
quorum_vote minority_promotion "$NEW_EPOCH" "standby"
MINORITY_PROMO_GRANTS=$QV_GRANTS
MINORITY_PROMO_CODE=$QV_REFUSAL_CODE
MINORITY_PROMO_REASON="standby promotion grant epoch $NEW_EPOCH refused: ${MINORITY_PROMO_GRANTS}/3 grants, majority $QUORUM_MAJORITY required (${MINORITY_PROMO_CODE}; witness minority 1/3)"
if [ "$QV_MAJORITY" -eq 1 ]; then
    die "standby received promotion grant from minority witnesses (grants=$QV_GRANTS)"
fi
if [ "$MINORITY_PROMO_CODE" != "NO_MAJORITY" ]; then
    die "minority refusal code unexpected: '$MINORITY_PROMO_CODE' (expected NO_MAJORITY)"
fi
MINORITY_REFUSED=1
MINORITY_NO_FENCE=1
MINORITY_NO_PROMOTE=1
record_transition "negative_minority" "SUSPECT" "REFUSED" "quorum_refusal=${MINORITY_PROMO_CODE}: epoch=${NEW_EPOCH} standby grants=${MINORITY_PROMO_GRANTS}/3; fence_attempted=false promote_attempted=false"
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery despite NO_MAJORITY refusal"
fi
if [ -e "$STANDBY_DATA/pg_wal/00000002.history" ]; then
    die "refused minority promotion created timeline 2 history"
fi
MINORITY_TIMELINE_UNCHANGED=1
MINORITY_STANDBY_RECOVERY=1

# Restore w2/w3 (still term 1/primary) and verify stale epoch-1 refusal.
start_witness 2
start_witness 3
quorum_vote stale_epoch_promotion "$INITIAL_EPOCH" "standby"
STALE_GRANTS=$QV_GRANTS
STALE_CODE=$QV_REFUSAL_CODE
STALE_REASON="standby promotion grant stale epoch $INITIAL_EPOCH refused by all witnesses: ${STALE_GRANTS}/3 grants, majority $QUORUM_MAJORITY required (${STALE_CODE}; witness terms already advanced)"
if [ "$QV_MAJORITY" -eq 1 ] || [ "$QV_GRANTS" -ne 0 ]; then
    die "stale epoch $INITIAL_EPOCH unexpectedly granted (grants=$QV_GRANTS)"
fi
if [ "$STALE_CODE" != "STALE_EPOCH" ]; then
    die "stale epoch refusal code unexpected: '$STALE_CODE' (expected STALE_EPOCH)"
fi
STALE_REFUSED=1
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery after stale epoch attempt"
fi
if [ -e "$STANDBY_DATA/pg_wal/00000002.history" ]; then
    die "stale epoch refusal created timeline 2 history"
fi
STALE_TIMELINE_UNCHANGED=1
STALE_STANDBY_RECOVERY=1
record_step "negative_minority_refusal" "PASS" "witness minority 1/3: renewal refused (${MINORITY_RENEWAL_GRANTS}/3 grants, ${MINORITY_RENEWAL_CODE}); coordinator STABLE->SUSPECT->REFUSED at quorum check with NO_MAJORITY (${MINORITY_PROMO_GRANTS}/3), no fence, no pg_promote, standby in recovery, no timeline 2; stale epoch $INITIAL_EPOCH refused by 3/3 (${STALE_CODE}); blocked sync row 902 canceled without sync ack -> local-only" "$(( $(now_ms) - t0 ))"

# --- Step 4: negative C — ambiguous/missing fence confirmation -------------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
info "negative C injection: lease expired + fence command failure shim (old primary alive, majority witnesses reachable)"
# Wait for the lease to expire relative to the last healthy renewal.
lease_end=$(( $(date +%s) + LEASE_MS / 1000 + TIMEOUT ))
while :; do
    nowm=$(now_ms)
    last_good=$(last_good_lease_ms)
    if [ "$last_good" -gt 0 ] && [ $(( nowm - last_good )) -ge "$LEASE_MS" ]; then
        break
    fi
    if [ "$(date +%s)" -ge "$lease_end" ]; then
        die "lease did not expire (last_good=$last_good lease_ms=$LEASE_MS)"
    fi
    sleep 0.05
done
FENCE_FAIL_SIGNAL="lease_expired_with_replication_partitioned: last_good_age_ms=$(( nowm - last_good ))>=lease_ms=$LEASE_MS; primary_sql_alive=true; replication_sync=false"
record_transition "negative_fence_failure" "STABLE" "SUSPECT" "failure_signal=${FENCE_FAIL_SIGNAL}"
wait_failure_window "$FAILURE_TIMEOUT_MS"
quorum_vote fence_failure_quorum "$NEW_EPOCH" "standby"
FENCE_FAIL_QUORUM_GRANTS=$QV_GRANTS
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "fence-failure scenario expected majority epoch $NEW_EPOCH grant, got $QV_GRANTS/3"
fi
FENCE_FAIL_QUORUM_MAJORITY=1
record_transition "negative_fence_failure" "SUSPECT" "FENCING" "quorum_majority=true epoch=${NEW_EPOCH} grants=${FENCE_FAIL_QUORUM_GRANTS}/3; invoking local fence shim with injected failure"
set +e
fence_local_process_stop simulate-failure
fence_rc=$?
set -e
if [ "$fence_rc" -eq 0 ] || [ "$FENCE_CONFIRMED" -eq 1 ]; then
    die "simulated fence failure unexpectedly confirmed"
fi
FENCE_FAIL_REFUSED=1
FENCE_FAIL_CODE="FENCE_UNCONFIRMED"
FENCE_FAIL_REASON="FENCE_UNCONFIRMED: fence confirmation missing: ${FENCE_ERROR}; promotion refused fail-closed"
FENCE_FAIL_PROMOTE_NOT_ATTEMPTED=1
record_transition "negative_fence_failure" "FENCING" "REFUSED" "refusal=${FENCE_FAIL_CODE}: ${FENCE_ERROR}; promotion_attempted=false"
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery after fence-unconfirmed refusal"
fi
if [ -e "$STANDBY_DATA/pg_wal/00000002.history" ]; then
    die "fence-unconfirmed refusal created timeline 2 history"
fi
FENCE_FAIL_TIMELINE_UNCHANGED=1
FENCE_FAIL_STANDBY_RECOVERY=1
if [ -n "$(pids_of "$PRIMARY_DATA")" ] && [ "$(p_sql -c "SELECT 1" 2>/dev/null || true)" = "1" ]; then
    FENCE_FAIL_OLD_PRIMARY_ALIVE=1
fi
if [ "$(p_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" = "f" ] && [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" = "f" ]; then
    die "old primary and standby both writable during fence-failure refusal"
fi
FENCE_FAIL_NO_DUAL_WRITE=1
record_step "negative_fence_unconfirmed_refusal" "PASS" "quorum majority epoch $NEW_EPOCH granted ${FENCE_FAIL_QUORUM_GRANTS}/3 with old primary still alive; FENCING simulated fence-command failure -> FENCE_UNCONFIRMED; promotion refused (not attempted), standby in recovery, no timeline 2, old primary alive but no dual-writable rows" "$(( $(now_ms) - t0 ))"

# --- Step 5: positive A — automatic detect -> fence -> promote ------------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
info "positive A injection: SIGSTOP old-primary process tree (primary unreachable) while majority witnesses reachable and sync standby present; lease renewal loop already stopped"
AUTO_FAILURE_INJECTED_MS=$(now_ms)
stop_tree "$PRIMARY_DATA"
sleep 0.25
probe_out="$RUN_DIR/auto_primary_probe.out"
set +e
probe_primary_sql_bounded "$probe_out"
probe_rc=$?
set -e
if [ "$probe_rc" -eq 0 ]; then
    die "old primary SQL probe unexpectedly succeeded after SIGSTOP injection"
fi
if [ "$probe_rc" -eq 124 ]; then
    AUTO_PRIMARY_SQL_PROBE="timeout"
else
    AUTO_PRIMARY_SQL_PROBE="failed_rc=$probe_rc"
fi
if [ "$(count_tree "$PRIMARY_DATA")" -le 0 ]; then
    die "no old-primary processes found to characterize as unreachable"
fi
last_good=$(last_good_lease_ms)
if [ "$last_good" -le 0 ] || [ $(( $(now_ms) - last_good )) -lt "$LEASE_MS" ]; then
    die "lease not expired at positive auto-failover detection (last_good=$last_good lease_ms=$LEASE_MS)"
fi
AUTO_LEASE_EXPIRED=1
AUTO_REPLICATION_SYNC=0
AUTO_SIGNAL="primary_sql_probe_failed_lease_expired_replication_partitioned: sql_probe=${AUTO_PRIMARY_SQL_PROBE}; lease_age_ms=$(( $(now_ms) - last_good )); replication_sync=false"
record_transition "positive_auto_failover" "STABLE" "SUSPECT" "failure_signal=${AUTO_SIGNAL}"
AUTO_DETECTED_MS=$(now_ms)
wait_failure_window "$FAILURE_TIMEOUT_MS"
# Confirm persisted failure signal where the primary remains unreachable.
set +e
probe_primary_sql_bounded "$probe_out"
confirm_rc=$?
set -e
if [ "$confirm_rc" -eq 0 ]; then
    die "old primary became reachable during failure confirmation window"
fi
quorum_vote auto_failover_quorum "$NEW_EPOCH" "standby"
AUTO_QUORUM_GRANTS=$QV_GRANTS
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "positive auto-failover quorum majority epoch $NEW_EPOCH failed (grants=$QV_GRANTS)"
fi
AUTO_QUORUM_MAJORITY=1
record_transition "positive_auto_failover" "SUSPECT" "FENCING" "quorum_majority=true epoch=${NEW_EPOCH} grants=${AUTO_QUORUM_GRANTS}/3; kind=local_process_stop; invoking automatic local process-stop fence"
if ! fence_local_process_stop normal; then
    die "automatic local process-stop fence failed: $FENCE_ERROR"
fi
FENCE_BEFORE_PROMOTION=1
FENCE_STOPPED_BEFORE=1
AUTO_FENCE_DONE_MS=$(now_ms)
record_transition "positive_auto_failover" "FENCING" "PROMOTING" "fence_confirmed=true kind=local_process_stop processes=${FENCE_PROCESS_COUNT_BEFORE}->${FENCE_PROCESS_COUNT_AFTER}; write_probe=${FENCE_POST_PROBE}; quorum_majority=true"
if [ "$FENCE_CONFIRMED" -ne 1 ]; then
    die "promotion gate violated: fence not confirmed"
fi
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby unexpectedly left recovery before gated promotion"
fi
PROMOTION_ALLOWED=1
PROMOTION_ALLOWED_REASON="quorum majority epoch $NEW_EPOCH granted (${AUTO_QUORUM_GRANTS}/3 witnesses) and old primary automatic local process-stop fence confirmed before pg_promote"
promote_out=$(r1_sql -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on standby failed: $promote_out"
fi
PROMOTION_PG_RESULT=$promote_out
wait_for_port_sql "promoted standby out of recovery" "$TIMEOUT" "$STANDBY_PORT" "SELECT NOT pg_is_in_recovery()" "t"
AUTO_PROMOTED_MS=$(now_ms)
AUTO_RTO_MS=$(( AUTO_PROMOTED_MS - AUTO_FAILURE_INJECTED_MS ))
NEW_TIMELINE=$(tli_of_port "$STANDBY_PORT")
if [ "$NEW_TIMELINE" -ne $((OLD_TIMELINE + 1)) ]; then
    die "promoted timeline did not bump: old=$OLD_TIMELINE new=$NEW_TIMELINE"
fi
PROMOTION_PERFORMED=1
TIMELINE_BUMPED=1
promoted_acked_sum=$(r1_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
if [ "$promoted_acked_sum" != "$ACKED_CHECKSUM" ]; then
    die "acked rows lost on promoted node: expected '$ACKED_CHECKSUM' got '$promoted_acked_sum'"
fi
ACKED_ROWS_PRESERVED=1
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only old-primary row 902 leaked onto promoted node"
fi
LOCAL_ONLY_ABSENT_ON_PROMOTED=1
COPIED_SYNC_NAMES=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ "$COPIED_SYNC_NAMES" != "s1" ]; then
    die "promoted node did not inherit copied synchronous_standby_names='s1' (got '$COPIED_SYNC_NAMES')"
fi
r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null \
    || die "failed to clear promoted synchronous_standby_names"
r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on promoted node failed"
wait_for_port_sql "promoted synchronous_standby_names cleared" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT current_setting('synchronous_standby_names')" ""
COPIED_SYNC_CLEARED=1
r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (904, 'ha_auto_promoted_ok');" >/dev/null \
    || die "post-promotion write row 904 failed"
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 904" 2>/dev/null || true)" != "1" ]; then
    die "post-promotion row 904 missing on promoted node"
fi
POST_PROMOTE_ROWS="904"
FENCE_POST_PROMOTION_OUT="$RUN_DIR/post_promotion_probe.out"
set +e
probe_write_old_primary 905 "$FENCE_POST_PROMOTION_OUT"
probe_rc=$?
set -e
if [ "$probe_rc" -eq 0 ]; then
    die "fenced old primary unexpectedly accepted post-promotion write probe row 905"
fi
if [ "$probe_rc" -eq 124 ]; then
    FENCE_POST_PROMOTION_PROBE="timeout"
else
    FENCE_POST_PROMOTION_PROBE="connection_failed_rc=$probe_rc"
fi
FENCE_ACCEPTED_WRITE_AFTER_PROMOTION=0
if [ "$FENCE_ACCEPTED_WRITE_AFTER_FENCE" -eq 0 ] && [ "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION" -eq 0 ] && \
   [ "$LOCAL_ONLY_ABSENT_ON_PROMOTED" -eq 1 ] && [ "$ACKED_ROWS_PRESERVED" -eq 1 ]; then
    NO_DUAL_WRITABLE_ROWS=1
fi
if [ "$NO_DUAL_WRITABLE_ROWS" -ne 1 ]; then
    die "no-dual-writable-row invariant not established"
fi
record_transition "positive_auto_failover" "PROMOTING" "REJOIN" "promotion_performed=true timeline=${OLD_TIMELINE}->${NEW_TIMELINE}; acked_checksum_preserved=true; local_only_row_excluded=true; fence_before_promote=true"
record_step "auto_fence_promotion_tli_bump" "PASS" "state machine STABLE->SUSPECT->FENCING->PROMOTING: failure detected ($AUTO_PRIMARY_SQL_PROBE), bounded failure window ${FAILURE_TIMEOUT_MS}ms, majority epoch $NEW_EPOCH (${AUTO_QUORUM_GRANTS}/3), automatic local process-stop fence confirmed (${FENCE_PROCESS_COUNT_BEFORE}->${FENCE_PROCESS_COUNT_AFTER} procs, post-fence probe=$FENCE_POST_PROBE) BEFORE pg_promote=$PROMOTION_PG_RESULT; timeline $OLD_TIMELINE->$NEW_TIMELINE; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM preserved; local-only row 902 absent; copied sync names='$COPIED_SYNC_NAMES' cleared; post-promotion row 904; post-promotion old-primary probe=$FENCE_POST_PROMOTION_PROBE; no dual-writable accepted rows; lab failover_rto_ms=$AUTO_RTO_MS (single-host only, not SLA)" "$(( $(now_ms) - t0 ))"

# --- Step 6: rebuild/rejoin old primary, new sync rows --------------------

t0=$(now_ms)
info "rejoin: wiping dead old primary, rebuilding from promoted node via official pg_basebackup"
kill_tree "$PRIMARY_DATA" 2>/dev/null || true
sleep 0.5
rm -rf "$PRIMARY_DATA"
mkdir -p "$PRIMARY_DATA"
if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$STANDBY_PORT" -U postgres -D "$PRIMARY_DATA" \
    -X stream -c fast -w >"$LOG_DIR/rejoin-basebackup.log" 2>&1; then
    tail -n 40 "$LOG_DIR/rejoin-basebackup.log" >&2 || true
    die "rejoin pg_basebackup from promoted node failed"
fi
REBUILD_BASEBACKUP=1
"$PG_VERIFYBACKUP" "$PRIMARY_DATA" >"$LOG_DIR/rejoin-verifybackup.log" 2>&1 \
    || die "rejoin pg_verifybackup failed"
REBUILD_VERIFYBACKUP=1
cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
rm -f "$PRIMARY_DATA/postgresql.auto.conf"
cat >> "$PRIMARY_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
log_min_messages = debug1
EOF
: > "$PRIMARY_DATA/standby.signal"
OLD_PRIMARY_CONNINFO="host=127.0.0.1 port=$STANDBY_PORT user=postgres application_name=oldp connect_timeout=10"
start_pgrust_server "$PRIMARY_DATA" "$PRIMARY_LOG" "$PRIMARY_PORT" "$OLD_PRIMARY_CONNINFO"
wait_ready_port "$PRIMARY_PORT" "rebuilt old primary standby" "$PRIMARY_LOG" "$PRIMARY_DATA"
if [ "$(p_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "rebuilt old primary is not in recovery"
fi
wait_for_port_sql "rebuilt old primary streaming async on promoted node" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 0 AND sync_state = 'async') = 1" "t"
REJOIN_ASYNC_STATE="async"
wait_for_port_sql "rebuilt old primary received timeline $NEW_TIMELINE" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT received_tli FROM pg_stat_wal_receiver LIMIT 1" "$NEW_TIMELINE"
REJOIN_RECEIVED_TLI=$NEW_TIMELINE
REJOIN_TIMELINE_REPLACED=1
FULL_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items"
promoted_full=$(r1_sql -c "$FULL_SQL" 2>/dev/null || true)
wait_for_port_sql "rebuilt old primary caught up to promoted full checksum" "$TIMEOUT" "$PRIMARY_PORT" "$FULL_SQL" "$promoted_full"
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "rebuilt old primary retained diverged local-only row 902"
fi
REJOIN_LOCAL_EXCLUDED=1
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (900, 901)" 2>/dev/null || true)" != "2" ]; then
    die "rebuilt old primary missing acked rows 900,901"
fi
if [ "$(p_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)" != "$ACKED_CHECKSUM" ]; then
    die "rebuilt old primary acked checksum mismatch"
fi
REJOIN_ACKED_OK=1
REJOIN_CHECKSUM=$promoted_full
REJOIN_CAUGHT_UP=1

r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = 'oldp';" >/dev/null \
    || die "failed to configure synchronous_standby_names=oldp on promoted node"
r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf for oldp failed"
wait_for_port_sql "rebuilt old primary becomes sync standby" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
REJOIN_SYNC_STATE="sync"
r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (910, 'ha_auto_rejoin_on');" >/dev/null \
    || die "post-rejoin sync commit row 910 failed"
r1_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (911, 'ha_auto_rejoin_write');" >/dev/null \
    || die "post-rejoin remote_write commit row 911 failed"
r1_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (912, 'ha_auto_rejoin_apply');" >/dev/null \
    || die "post-rejoin remote_apply commit row 912 failed"
wait_for_port_sql "post-rejoin sync rows 910..912 on rebuilt old primary" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 910 AND 912" "3"
NEW_SYNC_ROWS="910,911,912"
NEW_SYNC_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id BETWEEN 910 AND 912"
NEW_SYNC_CHECKSUM=$(r1_sql -c "$NEW_SYNC_SQL" 2>/dev/null || true)
if [ -z "$NEW_SYNC_CHECKSUM" ] || [ "$NEW_SYNC_CHECKSUM" != "$(p_sql -c "$NEW_SYNC_SQL" 2>/dev/null || true)" ]; then
    die "post-rejoin sync checksum mismatch promoted='$NEW_SYNC_CHECKSUM' rebuilt='$(p_sql -c "$NEW_SYNC_SQL" 2>/dev/null || true)'"
fi
REJOIN_NEW_SYNC_OK=1
FINAL_CHECKSUM=$(r1_sql -c "$FULL_SQL" 2>/dev/null || true)
if [ -z "$FINAL_CHECKSUM" ] || [ "$FINAL_CHECKSUM" != "$(p_sql -c "$FULL_SQL" 2>/dev/null || true)" ]; then
    die "final full checksum mismatch after rejoin sync rows"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 902 present after sync rejoin"
fi
record_transition "positive_auto_failover" "REJOIN" "STABLE" "rejoin_complete=true async=$REJOIN_ASYNC_STATE sync=$REJOIN_SYNC_STATE checksum_matched=true"
record_step "rebuild_rejoin_sync" "PASS" "old primary wiped and rebuilt from promoted node via official pg_basebackup + pg_verifybackup; rejoined async (received_tli=$REJOIN_RECEIVED_TLI, local-only row 902 excluded, acked rows 900/901 checksum=$ACKED_CHECKSUM matched, full checksum=$REJOIN_CHECKSUM); became sync standby (state=$REJOIN_SYNC_STATE); new sync rows=[$NEW_SYNC_ROWS] checksum=$NEW_SYNC_CHECKSUM replicated; final checksum=$FINAL_CHECKSUM matched" "$(( $(now_ms) - t0 ))"

record_step "auto_failover_drill_complete" "PASS" "EXPERIMENTAL single-host automatic failover state machine characterization passed: bounded STABLE->SUSPECT->FENCING->PROMOTING->REJOIN with NO_MAJORITY/stale-epoch/fence-unconfirmed refusals, automatic local process-stop fence before promote timeline $OLD_TIMELINE->$NEW_TIMELINE, acked preserve/local-only exclude, rebuild/rejoin sync; NOT production HA/consensus/STONITH evidence" 0
FINAL_STATUS="PASS"
FINAL_EXIT=0
exit 0
