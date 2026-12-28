#!/usr/bin/env bash
# ha_quorum_drill.sh — GATED experimental quorum+fencing coordinator
# characterization drill for a disposable pgrust synchronous-replication pair.
#
# THIS IS NOT A PRODUCTION HA MANAGER, FENCING SYSTEM, OR CONSENSUS
# IMPLEMENTATION. It is a disposable single-host safety-property harness that
# demonstrates quorum-gated promotion mechanics around synchronous replication:
#   1. Start three independent localhost TCP witness processes
#      (scripts/replication/quorum_witness.pl, Perl core modules, per-witness
#      file-backed state with atomic rename) and acquire a lease epoch 1 for
#      the primary from a majority (2/3). This is a single-host shared-localhost
#      witness simulation, not Byzantine/network-partition consensus.
#   2. Start a disposable pgrust primary + synchronous standby (streamed
#      through the existing deterministic TCP partition proxy) and commit
#      acked sync rows 900 (synchronous_commit=on) and 901 (remote_apply).
#   3. Partition the primary: drop the proxy (SIGUSR1) and kill two witnesses
#      (minority 1/3 available). The primary's lease renewal gets 1/3 grants
#      (NO_MAJORITY) and fails; a standby promotion request at epoch 2 gets
#      1/3 grants and is REFUSED (NO_MAJORITY). The coordinator gate does not
#      call pg_promote: the standby stays in recovery and no new timeline is
#      created. A canceled sync commit row 902 is characterized as an
#      unacknowledged local-only old-primary commit (C SyncRep cancel).
#   4. Restart witnesses and attempt a stale/old epoch (epoch 1) promotion
#      grant for the standby: all witnesses REFUSE with code=STALE_EPOCH
#      (grants 0/3); promotion stays gated, timeline unchanged.
#   5. With a 2/3 majority (W1 + W2; W3 unavailable), obtain epoch 2 grant for
#      the standby, then manually SIGSTOP-fence the old primary process tree
#      BEFORE promotion. Probe the fenced old primary for writes (timeout /
#      not accepted). Only then call pg_promote(true, timeout) on the standby,
#      verify timeline 1 -> 2, acked rows 900/901 + checksum preserved,
#      local-only row 902 absent, copied synchronous_standby_names cleared,
#      and a post-promotion row 904 committed. Probe the fenced old primary
#      again after promotion (no accepted writes; no dual-writable rows).
#   6. Stop/kill the old primary, wipe its diverged data dir, rebuild it from
#      the promoted node via official pg_basebackup + pg_verifybackup, rejoin
#      async then sync (received timeline 2, local-only row excluded, acked
#      rows/checksum preserved), and replicate new sync rows 910/911/912 with
#      matching checksums.
#
# Honesty / scope:
#   - Live execution requires --experimental-ha-quorum. Without it the script
#     exits 3 (GATED) without creating temp dirs/servers (same gate pattern as
#     the other experimental HA drills). --check/--dry-run validates options,
#     tools, ports and prints the plan without starting anything.
#   - Witness processes are a single-host localhost TCP + per-witness state
#     file simulation; there is no multi-host network partition model, no
#     Byzantine/Raft/Paxos consensus, no STONITH/hardware fencing, no root
#     privileges, no production lease service, and no claimed RPO/RTO/SLA.
#   - Fencing is a manual SIGSTOP of the drill's disposable old-primary process
#     tree (policy=manual-sigstop) executed by the coordinator script before
#     promotion; automatic_failover=false and automatic_fencing=false.
#   - Optional --fencing-command CMD/--fencing-timeout S replace that manual
#     SIGSTOP action in the positive fence and negative fence-unconfirmed
#     phases with an operator-supplied external command hook (STONITH-style
#     integration seam). Safe env identifiers PGRUST_FENCE_NODE,
#     PGRUST_FENCE_EPOCH, PGRUST_FENCE_TARGET, PGRUST_FENCE_TARGET_IP,
#     PGRUST_FENCE_ROLE, PGRUST_FENCE_REASON are passed; exit 0 within timeout
#     means a confirmed fence (still followed by the bounded post-fence write
#     probe), nonzero/timeout/missing command => fail-closed FENCE_UNCONFIRMED
#     with no promotion. Raw commands are never logged/in the report; bounded
#     redacted stdout/stderr excerpt only. Default without the hook preserves
#     manual SIGSTOP simulation. This does not add automatic failover/fencing
#     (automatic_failover=false, automatic_fencing=false).
#   - Optional --sla-rto-ms N / --sla-rpo-rows N evaluate operator lab
#     thresholds report-only unless --enforce-sla (then missed thresholds abort
#     fail-closed). RTO = failure detected -> first successful client write/read
#     on promoted primary; RPO = acked rows lost (local-only/unacked rows
#     excluded). Not production SLA/RTO/RPO evidence.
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
LEASE_TTL_MS=60000
QUORUM_VOTERS=3
QUORUM_MAJORITY=2
INITIAL_EPOCH=1
NEW_EPOCH=2
DEFAULT_FENCING_TIMEOUT_S=10

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${HAQ_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${HAQ_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
EXPERIMENTAL_HA_QUORUM=0
TIMEOUT=${HAQ_TIMEOUT:-30}
FENCING_COMMAND=${HAQ_FENCING_COMMAND:-}
FENCING_TIMEOUT_S=${HAQ_FENCING_TIMEOUT_S:-$DEFAULT_FENCING_TIMEOUT_S}
SLA_RTO_MS=${HAQ_SLA_RTO_MS:-}
SLA_RPO_ROWS=${HAQ_SLA_RPO_ROWS:-}
ENFORCE_SLA=0
PRIMARY_PORT=${HAQ_PRIMARY_PORT:-55452}
STANDBY_PORT=${HAQ_STANDBY_PORT:-55453}
PROXY_PORT=${HAQ_PROXY_PORT:-55456}
WITNESS1_PORT=${HAQ_WITNESS1_PORT:-55461}
WITNESS2_PORT=${HAQ_WITNESS2_PORT:-55462}
WITNESS3_PORT=${HAQ_WITNESS3_PORT:-55463}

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
PROXY_PID=""
PROXY_READY_FILE=""
WITNESS1_PID=""
WITNESS2_PID=""
WITNESS3_PID=""
PENDING_CLIENT_PID=""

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
INITIAL_LEASE_AVAILABLE=0
INITIAL_LEASE_GRANTED=0
PRIMARY_RENEWAL_GRANTS=0
PRIMARY_RENEWAL_CODE=""
PRIMARY_RENEWAL_REASON=""
MINORITY_GRANTS=0
MINORITY_CODE=""
MINORITY_REASON=""
MINORITY_REFUSED=0
MINORITY_TIMELINE_UNCHANGED=0
MINORITY_STANDBY_IN_RECOVERY=0
STALE_GRANTS=0
STALE_CODE=""
STALE_REASON=""
STALE_REFUSED=0
STALE_TIMELINE_UNCHANGED=0
STALE_STANDBY_IN_RECOVERY=0
MAJORITY_GRANTS=0
MAJORITY_GRANTED=0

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
REFUSED_ATTEMPT_CREATED_TIMELINE=0

FENCE_PERFORMED=0
FENCE_BEFORE_PROMOTION=0
FENCE_STOPPED_BEFORE=0
FENCE_STOPPED_AFTER=0
FENCE_POST_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
FENCE_POST_PROMOTION_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_PROMOTION=0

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
NO_DUAL_WRITABLE_ROWS=0

QUORUM_FAILURE_INJECTED_MS=0
QUORUM_FAILURE_DETECTED_MS=0
QUORUM_FENCE_STARTED_MS=0
QUORUM_FENCE_COMPLETED_MS=0
QUORUM_PROMOTION_STARTED_MS=0
QUORUM_PROMOTION_COMPLETED_MS=0
QUORUM_CLIENT_SUCCESS_MS=0
QUORUM_RTO_MS=0
QUORUM_FAILOVER_RTO_MS=0
RPO_ROWS_LOST=0
ACKED_ROWS_COMMITTED=0
LOCAL_ONLY_ROWS_COMMITTED=0
UNACKED_ROWS_COMMITTED=0
SLA_RTO_STATUS="NOT_CONFIGURED"
SLA_RPO_STATUS="NOT_CONFIGURED"
SLA_OVERALL_STATUS="NOT_CONFIGURED"

FENCE_PROVIDER="manual_sigstop"
FENCE_COMMAND_CONFIGURED=0
FENCE_SCOPE="local_process_tree"
FENCE_TIMEOUT_USED=$DEFAULT_FENCING_TIMEOUT_S
FENCE_TARGET=""
FENCE_RESULT="not_attempted"
FENCE_TIMED_OUT=0
FENCE_EVIDENCE_CAPTURED=0
FENCE_OUTPUT_EXCERPT=""
FENCE_DURATION_MS=0
FENCE_EXIT_CODE=""
FENCE_FAIL_PROVIDER="manual_sigstop"
FENCE_FAIL_COMMAND_CONFIGURED=0
FENCE_FAIL_TIMEOUT_USED=$DEFAULT_FENCING_TIMEOUT_S
FENCE_FAIL_ATTEMPTED=0
FENCE_FAIL_ACTION=""
FENCE_FAIL_ERROR=""
FENCE_FAIL_EXIT_CODE=""
FENCE_FAIL_RESULT="not_attempted"
FENCE_FAIL_TIMED_OUT=0
FENCE_FAIL_EVIDENCE_CAPTURED=0
FENCE_FAIL_OUTPUT_EXCERPT=""
FENCE_FAIL_REFUSED=0
FENCE_FAIL_CODE=""
FENCE_FAIL_REASON=""
FENCE_FAIL_PROMOTE_NOT_ATTEMPTED=0
FENCE_FAIL_TIMELINE_UNCHANGED=0
FENCE_FAIL_STANDBY_RECOVERY=0
FENCE_FAIL_OLD_PRIMARY_ALIVE=0
FENCE_FAIL_NO_DUAL_WRITE=0
FENCE_FAIL_QUORUM_GRANTS=0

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
Usage: ha_quorum_drill.sh [options]

GATED experimental single-host quorum+fencing coordinator characterization
(disposable pgrust primary + synchronous standby + 3 localhost TCP witnesses).
Demonstrates: lease epoch 1 majority, sync acked rows, proxy partition + 1/3
minority lease/promotion refusal (NO_MAJORITY), stale epoch refusal
(STALE_EPOCH), 2/3 majority epoch 2 grant, manual SIGSTOP fence of the old
primary BEFORE promotion, timeline 1->2 promotion preserving acked rows and
excluding the local-only row, fenced-old-primary write probes, and rebuild/
rejoin from the promoted node via official pg_basebackup with new sync rows.
NOT production HA/fencing/quorum/consensus evidence: single-host localhost
witness simulation, manual SIGSTOP fence policy by default
(fencing_provider=manual_sigstop) or an operator-supplied external command
hook (fencing_provider=external_command) integration seam only, no STONITH/
hardware fencing, no automatic failover/fencing, no multi-host network
partition model, no production RPO/RTO/SLA claim. Optional --fencing-command
CMD replaces manual SIGSTOP: command runs via bash -c with safe env
PGRUST_FENCE_NODE, PGRUST_FENCE_EPOCH, PGRUST_FENCE_TARGET,
PGRUST_FENCE_TARGET_IP, PGRUST_FENCE_ROLE=old_primary, PGRUST_FENCE_REASON;
exit 0 within --fencing-timeout S means confirmed fence (still followed by
bounded write probe), nonzero/timeout/missing command => fail-closed
FENCE_UNCONFIRMED with no promotion. Raw command is never logged/in report;
bounded (<=1024 B) redacted output excerpt only. Not STONITH proof.

Options:
  --experimental-ha-quorum
                          Required acknowledgement for live execution. Without
                          this flag a live run exits 3 (GATED) without creating
                          temp dirs or starting servers/witnesses.
  --pg-bin DIR            Official PostgreSQL 18 bin dir with psql,
                          pg_basebackup, pg_verifybackup (or PG_BIN).
  --pgrust-bin DIR        Directory with pgrust postgres and initdb.
  --pgrust-share-dir DIR  pgrust share/ dir containing postgres.bki.
  --primary-port PORT     Disposable primary/old-primary port (default 55452;
                          5432 refused).
  --standby-port PORT     Disposable standby/promoted port (default 55453).
  --proxy-port PORT       Disposable TCP partition proxy port (default 55456).
  --witness1-port PORT    Witness w1 localhost port (default 55461).
  --witness2-port PORT    Witness w2 localhost port (default 55462).
  --witness3-port PORT    Witness w3 localhost port (default 55463).
  --work-dir DIR          Writable work dir for disposable clusters.
  --report FILE           Write the JSON report to FILE (also printed to stdout).
  --timeout SEC           Wait timeout in seconds (default 30, 1..600).
  --fencing-command CMD   Optional external fencing provider hook executed
                          instead of manual SIGSTOP via bash -c with safe env
                          PGRUST_FENCE_NODE/EPOCH/TARGET/TARGET_IP/ROLE/REASON;
                          exit 0 within --fencing-timeout means confirmed
                          fence, nonzero/timeout/missing => FENCE_UNCONFIRMED
                          fail-closed no promote. Raw command never logged/in
                          report; bounded redacted output excerpt only. Not
                          STONITH proof.
  --fencing-timeout S     External fencing command timeout seconds (default
                          10, 1..120).
  --sla-rto-ms N          Optional operator lab RTO threshold in ms (failure
                          detected -> first successful client write/read on
                          promoted primary). Report-only unless --enforce-sla;
                          not a production SLA (1..600000).
  --sla-rpo-rows N        Optional operator lab RPO threshold in acked rows
                          lost (0..1000000). Report-only unless --enforce-sla;
                          not a production SLA.
  --enforce-sla           Fail closed (nonzero exit, no PASS report) when any
                          configured --sla-rto-ms/--sla-rpo-rows is missed.
  --keep                  Keep the disposable run dir/logs/report copy.
  --check, --dry-run      Validate tools/ports/work dir and print the planned
                          quorum/fencing scenarios; start nothing, create no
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

while [ $# -gt 0 ]; do
    case "$1" in
        --experimental-ha-quorum)
            EXPERIMENTAL_HA_QUORUM=1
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
        --fencing-command)
            need_value "$1" "$#"
            FENCING_COMMAND=$2
            shift 2
            ;;
        --fencing-command=*)
            FENCING_COMMAND=${1#*=}
            shift
            ;;
        --fencing-timeout)
            need_value "$1" "$#"
            FENCING_TIMEOUT_S=$2
            shift 2
            ;;
        --fencing-timeout=*)
            FENCING_TIMEOUT_S=${1#*=}
            shift
            ;;
        --sla-rto-ms)
            need_value "$1" "$#"
            SLA_RTO_MS=$2
            shift 2
            ;;
        --sla-rto-ms=*)
            SLA_RTO_MS=${1#*=}
            shift
            ;;
        --sla-rpo-rows)
            need_value "$1" "$#"
            SLA_RPO_ROWS=$2
            shift 2
            ;;
        --sla-rpo-rows=*)
            SLA_RPO_ROWS=${1#*=}
            shift
            ;;
        --enforce-sla)
            ENFORCE_SLA=1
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
if [ -n "$FENCING_COMMAND" ]; then
    case "$FENCING_COMMAND" in
        *$'\n'*|*$'\r'*) usage_error "--fencing-command must be a single-line command" ;;
    esac
    if [ -z "$(printf '%s' "$FENCING_COMMAND" | tr -d '[:space:]')" ]; then
        usage_error "--fencing-command must not be empty or whitespace"
    fi
fi
case "$FENCING_TIMEOUT_S" in
    ''|*[!0-9]*) usage_error "--fencing-timeout must be an integer number of seconds" ;;
esac
if [ "$FENCING_TIMEOUT_S" -lt 1 ] || [ "$FENCING_TIMEOUT_S" -gt 120 ]; then
    usage_error "--fencing-timeout must be between 1 and 120"
fi
if [ -n "$SLA_RTO_MS" ]; then
    case "$SLA_RTO_MS" in
        ''|*[!0-9]*) usage_error "--sla-rto-ms must be a positive integer" ;;
    esac
    if [ "$SLA_RTO_MS" -lt 1 ] || [ "$SLA_RTO_MS" -gt 600000 ]; then
        usage_error "--sla-rto-ms must be between 1 and 600000"
    fi
fi
if [ -n "$SLA_RPO_ROWS" ]; then
    case "$SLA_RPO_ROWS" in
        ''|*[!0-9]*) usage_error "--sla-rpo-rows must be a non-negative integer" ;;
    esac
    if [ "$SLA_RPO_ROWS" -lt 0 ] || [ "$SLA_RPO_ROWS" -gt 1000000 ]; then
        usage_error "--sla-rpo-rows must be between 0 and 1000000"
    fi
fi
if [ "$ENFORCE_SLA" -eq 1 ] && [ -z "$SLA_RTO_MS" ] && [ -z "$SLA_RPO_ROWS" ]; then
    usage_error "--enforce-sla requires --sla-rto-ms and/or --sla-rpo-rows"
fi
if [ -n "$FENCING_COMMAND" ]; then
    FENCE_PROVIDER="external_command"
    FENCE_COMMAND_CONFIGURED=1
    FENCE_SCOPE="operator_supplied_external_command"
    FENCE_FAIL_PROVIDER="external_command"
    FENCE_FAIL_COMMAND_CONFIGURED=1
else
    FENCE_PROVIDER="manual_sigstop"
    FENCE_COMMAND_CONFIGURED=0
    FENCE_SCOPE="local_process_tree"
    FENCE_FAIL_PROVIDER="manual_sigstop"
    FENCE_FAIL_COMMAND_CONFIGURED=0
fi
FENCE_TIMEOUT_USED=$FENCING_TIMEOUT_S
FENCE_FAIL_TIMEOUT_USED=$FENCING_TIMEOUT_S
FENCE_TARGET="old_primary:$PRIMARY_PORT"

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

if [ "$CHECK_ONLY" -eq 0 ] && [ "$EXPERIMENTAL_HA_QUORUM" -ne 1 ]; then
    info "GATED: quorum+fencing coordinator characterization is experimental and disposable-only."
    info "Re-run with --experimental-ha-quorum to run the disposable quorum/fencing simulation, or use --check for validation."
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
    printf 'ha_quorum_drill: check OK\n'
    printf 'pg_tools: %s\n' "$PG_TOOLS_VERSION"
    printf 'pgrust: %s\n' "$PGRUST_VERSION"
    printf 'pgrust_initdb: %s\n' "$PGRUST_INITDB_VERSION"
    printf 'ports: primary=%s standby=%s proxy=%s witness1=%s witness2=%s witness3=%s\n' \
        "$PRIMARY_PORT" "$STANDBY_PORT" "$PROXY_PORT" "$WITNESS1_PORT" "$WITNESS2_PORT" "$WITNESS3_PORT"
    printf 'quorum: voters=%s majority=%s lease_initial_epoch=%s lease_new_epoch=%s transport=perl-core-tcp-single-host-simulation\n' \
        "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_EPOCH" "$NEW_EPOCH"
    if [ "$FENCE_PROVIDER" = "external_command" ]; then
        printf 'fence: policy=external-command before_promotion=1 automatic_fencing=0 provider=external_command command_configured=true timeout_s=%s scope=operator_supplied_external_command\n' "$FENCE_TIMEOUT_USED"
    else
        printf 'fence: policy=manual-sigstop before_promotion=1 automatic_fencing=0 provider=manual_sigstop command_configured=false timeout_s=%s\n' "$FENCE_TIMEOUT_USED"
    fi
    if [ -n "$SLA_RTO_MS" ]; then sla_rto_show=$SLA_RTO_MS; else sla_rto_show="unset"; fi
    if [ -n "$SLA_RPO_ROWS" ]; then sla_rpo_show=$SLA_RPO_ROWS; else sla_rpo_show="unset"; fi
    printf 'failure_detector: bounded_probe=true manual_fence=true sla_report_only_by_default=true\n'
    printf 'sla: report_only_by_default=true enforce_sla=%s rto_ms=%s rpo_rows=%s production_sla_claim=false\n' "$ENFORCE_SLA" "$sla_rto_show" "$sla_rpo_show"
    printf 'scenarios: normal-lease-sync-commit primary-lease-renewal-loss minority-quorum-refusal stale-epoch-refusal fenced-promotion-tli-bump rebuild-rejoin-sync negative-fence-unconfirmed-refusal\n'
    if [ "$EXPERIMENTAL_HA_QUORUM" -eq 1 ]; then
        printf 'experimental_ha_quorum=1 (live simulation enabled; production_supported=false)\n'
    else
        printf 'experimental_ha_quorum=0 (live requires --experimental-ha-quorum)\n'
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
    date +%s
}

now_millis() {
    "$PERL_BIN" -MTime::HiRes=time -e 'printf "%.0f\n", time()*1000'
}

validate_fence_identifier() {
    local label=$1 value=$2
    case "$value" in
        ''|*[!A-Za-z0-9._:-]*)
            die "unsafe fencing identifier $label (allowed [A-Za-z0-9._:-])"
            ;;
    esac
}

# shellcheck disable=SC2329
redact_and_bound_fence_output() {
    local out_file=$1
    if [ ! -f "$out_file" ]; then
        return 0
    fi
    # shellcheck disable=SC2016
    "$PERL_BIN" -e '
        use strict;
        use warnings;
        my $path = shift;
        open my $fh, "<", $path or exit 0;
        my $buf = "";
        read($fh, $buf, 16384);
        close $fh;
        $buf =~ s/\r\n?/\n/g;
        $buf =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
        $buf =~ s{://[^/\s\@]+\@}{://[REDACTED]\@}g;
        $buf =~ s/\b((?:password|passwd|pwd|secret|token|api[_-]?key|credential|authorization)[A-Za-z0-9_-]*)(\s*[=:]\s*)[^\s]+/${1}${2}[REDACTED]/gi;
        $buf =~ s/\b((?:PGSERVICE|PGPASSWORD|PGPASSFILE)[A-Za-z0-9_]*)=[^\s]+/${1}=[REDACTED]/gi;
        $buf =~ s/\s+/ /g;
        $buf =~ s/^ //;
        $buf =~ s/ $//;
        my $truncated = 0;
        if (length($buf) > 1024) {
            $buf = substr($buf, 0, 1024);
            $truncated = 1;
        }
        print $buf;
        print " [truncated]" if $truncated;
    ' "$out_file"
}

# Run operator-supplied fencing command with safe env identifiers, bounded
# timeout (own process group) and output to a raw file that the caller must
# immediately redact/bound and remove. Returns command exit code, or 124 on
# timeout, 125 on spawn failure, 127 if shell command missing.
run_external_fence_command() {
    local epoch=$1 target=$2 target_ip=$3 reason=$4 raw_out=$5
    validate_fence_identifier "PGRUST_FENCE_NODE" "primary"
    validate_fence_identifier "PGRUST_FENCE_TARGET" "$target"
    validate_fence_identifier "PGRUST_FENCE_TARGET_IP" "$target_ip"
    validate_fence_identifier "PGRUST_FENCE_REASON" "$reason"
    case "$epoch" in
        ''|*[!0-9]*) die "unsafe fencing epoch '$epoch'" ;;
    esac
    # shellcheck disable=SC2016
    PGRUST_FENCE_NODE="primary" \
    PGRUST_FENCE_EPOCH="$epoch" \
    PGRUST_FENCE_TARGET="$target" \
    PGRUST_FENCE_TARGET_IP="$target_ip" \
    PGRUST_FENCE_ROLE="old_primary" \
    PGRUST_FENCE_REASON="$reason" \
    "$PERL_BIN" -MPOSIX -e '
        use strict;
        use warnings;
        my ($secs, $out, @cmd) = @ARGV;
        my $pid = fork();
        die "fork failed: $!\n" unless defined $pid;
        if ($pid == 0) {
            eval { POSIX::setpgid(0, 0); };
            open(STDOUT, ">", $out) or exit 125;
            open(STDERR, ">&STDOUT") or exit 125;
            if (!exec { $cmd[0] } @cmd) {
                print STDERR "fence command exec failed: $!\n";
                exit 127;
            }
        }
        my $timed_out = 0;
        my $old_alarm = $SIG{ALRM};
        $SIG{ALRM} = sub { die "__fence_timeout__\n"; };
        eval {
            alarm($secs);
            waitpid($pid, 0);
            alarm(0);
        };
        my $err = $@;
        alarm(0);
        $SIG{ALRM} = $old_alarm if defined $old_alarm;
        if ($err && $err =~ /__fence_timeout__/) {
            kill "TERM", -$pid;
            select(undef, undef, undef, 0.2);
            kill "KILL", -$pid;
            waitpid($pid, 0);
            exit 124;
        }
        my $status = $?;
        exit 125 if $status == -1;
        exit(128 + ($status & 127)) if $status & 127;
        exit($status >> 8);
    ' "$FENCING_TIMEOUT_S" "$raw_out" bash -c "$FENCING_COMMAND"
}

record_step() {
    local name=$1
    local status=$2
    local detail=$3
    local secs=$4
    printf '%s\t%s\t%s\t%s\n' "$status" "$name" "$detail" "$secs" >> "$STEPS_FILE"
    info "[$status] $name ($secs s): $detail"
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
write_report_to() {
    local out=$1 now_utc duration error_json votes_json steps_json
    local fence_scope fence_policy fence_action topology sla_rto_json sla_rpo_json nf_scenario
    local detected_after_injected
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    duration=$(( $(date +%s) - START_EPOCH ))
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json="\"$(json_escape "$ERROR_MESSAGE")\""
    else
        error_json="\"\""
    fi
    if [ -n "$SLA_RTO_MS" ]; then sla_rto_json=$SLA_RTO_MS; else sla_rto_json=null; fi
    if [ -n "$SLA_RPO_ROWS" ]; then sla_rpo_json=$SLA_RPO_ROWS; else sla_rpo_json=null; fi
    if [ "$FENCE_PROVIDER" = "external_command" ]; then
        fence_scope=$FENCE_SCOPE
        fence_policy="external-command"
        fence_action="external fence command (operator-supplied, raw command redacted): PGRUST_FENCE_NODE=primary PGRUST_FENCE_EPOCH=$NEW_EPOCH PGRUST_FENCE_TARGET=$FENCE_TARGET"
        topology="single-host shared-localhost 3-voter witness simulation (3 independent Perl TCP witnesses with per-witness file-backed state; not Byzantine/network-partition consensus, no STONITH/hardware fencing, no multi-host quorum; operator-supplied external fencing command hook only, raw command redacted, not STONITH proof)"
        nf_scenario="majority_epoch_2_available_inject_external_fence_command_failure"
    else
        fence_scope=$FENCE_SCOPE
        fence_policy="manual-sigstop"
        fence_action="SIGSTOP process tree"
        topology="single-host shared-localhost 3-voter witness simulation (3 independent Perl TCP witnesses with per-witness file-backed state; not Byzantine/network-partition consensus, no STONITH/hardware fencing, no multi-host quorum)"
        nf_scenario="majority_epoch_2_available_inject_manual_sigstop_fence_failure"
    fi
    votes_json=$(emit_votes_json)
    steps_json=$(emit_steps_json)
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "ha_quorum_fencing",\n'
        printf '  "status": "%s",\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": "%s",\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": "%s",\n' "$now_utc"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "experimental_ha_quorum": true,\n'
        printf '  "production_supported": false,\n'
        printf '  "automatic_failover": false,\n'
        printf '  "automatic_fencing": false,\n'
        printf '  "fencing_kind": "%s",\n' "$(json_escape "$FENCE_PROVIDER")"
        printf '  "fencing_provider": "%s",\n' "$(json_escape "$FENCE_PROVIDER")"
        printf '  "fencing_command_configured": %s,\n' "$(json_bool "$FENCE_COMMAND_CONFIGURED")"
        printf '  "fencing_scope": "%s",\n' "$(json_escape "$fence_scope")"
        printf '  "consensus_simulation": true,\n'
        printf '  "topology": "%s",\n' "$(json_escape "$topology")"
        printf '  "gate": {"flag": "--experimental-ha-quorum", "default_exit_code": 3, "live_flag_enabled": true, "manual_gated_promotion": true, "bounded_config": true},\n'
        printf '  "config": {"timeout_seconds": %s, "fencing_timeout_seconds": %s, "bounded": true, "rto_scope": "single-host disposable lab observation only; not production SLA"},\n' \
            "$TIMEOUT" "$FENCE_TIMEOUT_USED"
        printf '  "quorum": {"voters": %s, "majority": %s, "model": "single-host-localhost-tcp-witness-simulation", "normal_available_voters": %s, "initial_lease": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}, "primary_renewal_minority": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "minority_promotion": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "stale_epoch_promotion": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"}, "majority_promotion": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}},\n' \
            "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_LEASE_AVAILABLE" \
            "$INITIAL_EPOCH" "$INITIAL_LEASE_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$INITIAL_LEASE_GRANTED")" "$(json_bool "$INITIAL_LEASE_GRANTED")" \
            "$INITIAL_EPOCH" "$PRIMARY_RENEWAL_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$PRIMARY_RENEWAL_CODE")" "$(json_escape "$PRIMARY_RENEWAL_REASON")" \
            "$NEW_EPOCH" "$MINORITY_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$MINORITY_CODE")" "$(json_escape "$MINORITY_REASON")" \
            "$INITIAL_EPOCH" "$STALE_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$STALE_CODE")" "$(json_escape "$STALE_REASON")" \
            "$NEW_EPOCH" "$MAJORITY_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$MAJORITY_GRANTED")" "$(json_bool "$MAJORITY_GRANTED")"
        printf '  "lease_epochs": {"initial": %s, "new": %s, "monotonic": true, "primary_renewal_without_quorum": true, "stale_epoch_rejected": %s},\n' \
            "$INITIAL_EPOCH" "$NEW_EPOCH" "$(json_bool "$STALE_REFUSED")"
        printf '  "quorum_votes": [%s],\n' "$votes_json"
        printf '  "minority_refusal": {"attempted": true, "refused": %s, "epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "refusal_code": "%s", "refusal_reason": "%s", "promotion_not_attempted": true, "timeline_unchanged": %s, "standby_in_recovery": %s},\n' \
            "$(json_bool "$MINORITY_REFUSED")" "$NEW_EPOCH" "$MINORITY_GRANTS" "$QUORUM_MAJORITY" \
            "$(json_escape "$MINORITY_CODE")" "$(json_escape "$MINORITY_REASON")" \
            "$(json_bool "$MINORITY_TIMELINE_UNCHANGED")" "$(json_bool "$MINORITY_STANDBY_IN_RECOVERY")"
        printf '  "stale_epoch_rejection": {"attempted": true, "refused": %s, "epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "refusal_code": "%s", "refusal_reason": "%s", "promotion_not_attempted": true, "timeline_unchanged": %s, "standby_in_recovery": %s},\n' \
            "$(json_bool "$STALE_REFUSED")" "$INITIAL_EPOCH" "$STALE_GRANTS" "$QUORUM_MAJORITY" \
            "$(json_escape "$STALE_CODE")" "$(json_escape "$STALE_REASON")" \
            "$(json_bool "$STALE_TIMELINE_UNCHANGED")" "$(json_bool "$STALE_STANDBY_IN_RECOVERY")"
        detected_after_injected=$QUORUM_FAILURE_DETECTED_MS
        if [ "$detected_after_injected" -lt "$QUORUM_FAILURE_INJECTED_MS" ]; then
            detected_after_injected=$QUORUM_FAILURE_INJECTED_MS
        fi
        printf '  "failure_detection": {"model": "bounded-probe-disposable-coordinator-manual-driver", "probes": ["witness_lease_renewal_majority", "witness_promotion_majority", "replication_sync_state", "old_primary_process_table"], "positive": {"detected": true, "signal": "primary_replication_partitioned_witness_minority_refusal_stale_epoch_refused_then_majority_epoch_2_granted", "failure_injected_at_ms": %s, "detected_at_ms": %s}},\n' \
            "$QUORUM_FAILURE_INJECTED_MS" "$detected_after_injected"
        printf '  "fence": {"kind": "%s", "provider": "%s", "scope": "%s", "performed": %s, "action": "%s", "policy": "%s", "command_configured": %s, "timeout_seconds": %s, "result": "%s", "timed_out": %s, "evidence_captured": %s, "durations_ms": %s, "output_excerpt": "%s", "exit_code": "%s", "before_promotion": %s, "fence_confirmed_before_promotion": %s, "old_primary_stopped_before_promotion": %s, "old_primary_stopped_after_fence": %s, "post_fence_write_probe": "%s", "old_primary_accepted_write_after_fence": %s, "post_promotion_write_probe": "%s", "old_primary_accepted_write_after_promotion": %s},\n' \
            "$(json_escape "$FENCE_PROVIDER")" "$(json_escape "$FENCE_PROVIDER")" "$(json_escape "$fence_scope")" \
            "$(json_bool "$FENCE_PERFORMED")" "$(json_escape "$fence_action")" "$(json_escape "$fence_policy")" \
            "$(json_bool "$FENCE_COMMAND_CONFIGURED")" "$FENCE_TIMEOUT_USED" "$(json_escape "$FENCE_RESULT")" \
            "$(json_bool "$FENCE_TIMED_OUT")" "$(json_bool "$FENCE_EVIDENCE_CAPTURED")" "$FENCE_DURATION_MS" \
            "$(json_escape "$FENCE_OUTPUT_EXCERPT")" "$(json_escape "$FENCE_EXIT_CODE")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_BEFORE_PROMOTION")" \
            "$(json_bool "$FENCE_STOPPED_BEFORE")" "$(json_bool "$FENCE_STOPPED_AFTER")" \
            "$(json_escape "$FENCE_POST_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_FENCE")" \
            "$(json_escape "$FENCE_POST_PROMOTION_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION")"
        printf '  "negative_fence_failure": {"injected": true, "scenario": "%s", "failure_signal": "fence_confirmation_missing_after_quorum_majority_epoch_%s", "quorum_granted": true, "quorum_epoch": %s, "quorum_grants": %s, "fence_provider": "%s", "fence_command_configured": %s, "fence_timeout_seconds": %s, "fence_attempted": %s, "fence_confirmed": false, "fence_action": "%s", "fence_error": "%s", "fence_exit_code": "%s", "fence_result": "%s", "fence_timed_out": %s, "fence_evidence_captured": %s, "fence_output_excerpt": "%s", "refused": %s, "refusal_code": "%s", "refusal_reason": "%s", "promotion_attempted": false, "promotion_not_attempted": %s, "promotion_performed": false, "standby_in_recovery": %s, "timeline_unchanged": %s, "old_primary_alive": %s, "no_dual_writable": %s},\n' \
            "$(json_escape "$nf_scenario")" "$NEW_EPOCH" "$NEW_EPOCH" "$FENCE_FAIL_QUORUM_GRANTS" \
            "$(json_escape "$FENCE_FAIL_PROVIDER")" "$(json_bool "$FENCE_FAIL_COMMAND_CONFIGURED")" "$FENCE_FAIL_TIMEOUT_USED" \
            "$(json_bool "$FENCE_FAIL_ATTEMPTED")" "$(json_escape "$FENCE_FAIL_ACTION")" "$(json_escape "$FENCE_FAIL_ERROR")" \
            "$(json_escape "$FENCE_FAIL_EXIT_CODE")" "$(json_escape "$FENCE_FAIL_RESULT")" "$(json_bool "$FENCE_FAIL_TIMED_OUT")" \
            "$(json_bool "$FENCE_FAIL_EVIDENCE_CAPTURED")" "$(json_escape "$FENCE_FAIL_OUTPUT_EXCERPT")" \
            "$(json_bool "$FENCE_FAIL_REFUSED")" "$(json_escape "$FENCE_FAIL_CODE")" "$(json_escape "$FENCE_FAIL_REASON")" \
            "$(json_bool "$FENCE_FAIL_PROMOTE_NOT_ATTEMPTED")" "$(json_bool "$FENCE_FAIL_STANDBY_RECOVERY")" \
            "$(json_bool "$FENCE_FAIL_TIMELINE_UNCHANGED")" "$(json_bool "$FENCE_FAIL_OLD_PRIMARY_ALIVE")" "$(json_bool "$FENCE_FAIL_NO_DUAL_WRITE")"
        printf '  "promotion": {"allowed": %s, "performed": %s, "allowed_reason": "%s", "pg_promote_result": "%s", "fence_before_promote": %s, "fence_confirmed_before_promote": %s, "quorum_majority": %s, "quorum_epoch": %s, "refused_minority": %s, "refused_minority_reason": "%s", "refused_fence_unconfirmed": %s, "refused_fence_unconfirmed_reason": "%s", "refused_stale_epoch": %s, "refused_stale_epoch_reason": "%s", "refused_attempt_created_timeline": %s, "copied_sync_names": "%s", "copied_sync_names_cleared": %s, "post_promote_rows": "%s"},\n' \
            "$(json_bool "$PROMOTION_ALLOWED")" "$(json_bool "$PROMOTION_PERFORMED")" \
            "$(json_escape "$PROMOTION_ALLOWED_REASON")" "$(json_escape "$PROMOTION_PG_RESULT")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_BEFORE_PROMOTION")" \
            "$(json_bool "$MAJORITY_GRANTED")" "$NEW_EPOCH" \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_CODE")" \
            "$(json_bool "$FENCE_FAIL_REFUSED")" "$(json_escape "$FENCE_FAIL_CODE")" \
            "$(json_bool "$STALE_REFUSED")" "$(json_escape "$STALE_CODE")" \
            "$(json_bool "$REFUSED_ATTEMPT_CREATED_TIMELINE")" \
            "$(json_escape "$COPIED_SYNC_NAMES")" "$(json_bool "$COPIED_SYNC_CLEARED")" "$(json_escape "$POST_PROMOTE_ROWS")"
        printf '  "old_timeline": %s,\n' "$OLD_TIMELINE"
        printf '  "new_timeline": %s,\n' "$NEW_TIMELINE"
        printf '  "timeline_bumped": %s,\n' "$(json_bool "$TIMELINE_BUMPED")"
        printf '  "acked_rows": "%s",\n' "$(json_escape "$ACKED_ROWS")"
        printf '  "acked_checksum": "%s",\n' "$(json_escape "$ACKED_CHECKSUM")"
        printf '  "local_only_rows": "%s",\n' "$(json_escape "$LOCAL_ONLY_ROWS")"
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
        printf '  "rto_rpo": {"scope": "single-host disposable lab observation only; not production SLA/guarantee", "failure_injected_at_ms": %s, "failure_detected_at_ms": %s, "fence_started_at_ms": %s, "fence_completed_at_ms": %s, "promotion_started_at_ms": %s, "promotion_completed_at_ms": %s, "client_success_at_ms": %s, "rto_ms": %s, "rto_definition": "failure_detected_at_ms to first successful client write/read on promoted primary (row 904)", "failover_rto_ms": %s, "acked_rows_committed": %s, "local_only_rows_committed": %s, "unacked_rows_committed": %s, "acked_rpo_rows_lost": 0, "rpo_rows_lost": %s, "acked_rows_preserved": %s, "local_only_rows_excluded_on_promoted": %s, "rpo": {"acked_rows_committed": %s, "acked_rows_lost": 0, "local_only_rows_excluded": %s, "unacked_rows_committed": %s, "rpo_rows_lost": %s, "acked_rows_preserved": %s, "local_only_rows_excluded_on_promoted": %s}},\n' \
            "$QUORUM_FAILURE_INJECTED_MS" "$detected_after_injected" "$QUORUM_FENCE_STARTED_MS" "$QUORUM_FENCE_COMPLETED_MS" \
            "$QUORUM_PROMOTION_STARTED_MS" "$QUORUM_PROMOTION_COMPLETED_MS" "$QUORUM_CLIENT_SUCCESS_MS" "$QUORUM_RTO_MS" \
            "$QUORUM_FAILOVER_RTO_MS" "$ACKED_ROWS_COMMITTED" "$LOCAL_ONLY_ROWS_COMMITTED" "$UNACKED_ROWS_COMMITTED" \
            "$RPO_ROWS_LOST" "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")" \
            "$ACKED_ROWS_COMMITTED" "$LOCAL_ONLY_ROWS_COMMITTED" "$UNACKED_ROWS_COMMITTED" "$RPO_ROWS_LOST" \
            "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")"
        printf '  "sla": {"scope": "operator-specified lab threshold evaluation only; report-only unless --enforce-sla; not production SLA", "rto_ms_limit": %s, "rpo_rows_limit": %s, "observed_rto_ms": %s, "observed_rpo_rows": %s, "rto_check": "%s", "rpo_check": "%s", "overall": "%s", "enforce": %s, "report_only": %s, "rto_definition": "failure detected to first successful client write/read on promoted primary", "rpo_definition": "acked committed rows lost on promoted primary after injected local-only/unacked gap"},\n' \
            "$sla_rto_json" "$sla_rpo_json" "$QUORUM_RTO_MS" "$RPO_ROWS_LOST" \
            "$(json_escape "$SLA_RTO_STATUS")" "$(json_escape "$SLA_RPO_STATUS")" "$(json_escape "$SLA_OVERALL_STATUS")" \
            "$(json_bool "$ENFORCE_SLA")" "$(json_bool "$((1 - ENFORCE_SLA))")"
        printf '  "steps": [%s]\n' "$steps_json"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-ha-quorum-report.XXXXXX") || {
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

# --- Durable witness / quorum helpers --------------------------------------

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
        resp=$(witness_rpc "$port" "VOTE $epoch $candidate $LEASE_TTL_MS")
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

probe_fenced_old_primary() {
    local row=$1
    local out=$2
    run_limited 4 "$out" env PGCONNECT_TIMEOUT=2 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U postgres -d postgres -At \
        -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES ($row, 'post_fence_probe');"
}

# ---------------------------------------------------------------------------
# Live drill
# ---------------------------------------------------------------------------

START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_DIR=$(mktemp -d "$WORK_DIR/ha-quorum-drill.XXXXXX") || die "cannot create disposable run dir under $WORK_DIR"
REPORT_ENABLED=1
PRIMARY_DATA="$RUN_DIR/primary"
STANDBY_DATA="$RUN_DIR/standby"
SOCKET_DIR="$RUN_DIR/sock"
LOG_DIR="$RUN_DIR/logs"
PRIMARY_LOG="$LOG_DIR/primary.log"
STANDBY_LOG="$LOG_DIR/standby.log"
STEPS_FILE="$RUN_DIR/steps.tsv"
VOTES_FILE="$RUN_DIR/quorum_votes.tsv"
: > "$STEPS_FILE"
: > "$VOTES_FILE"
mkdir -p "$PRIMARY_DATA" "$STANDBY_DATA" "$SOCKET_DIR" "$LOG_DIR" "$RUN_DIR/witness"

export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
ulimit -s 65520 2>/dev/null || true

info "ha_quorum_drill: $PGRUST_VERSION / $PGRUST_INITDB_VERSION / $PG_TOOLS_VERSION"
info "topology: single-host 3-voter localhost TCP witness simulation (not consensus/multi-host fencing; production_supported=false)"
info "ports: primary=$PRIMARY_PORT standby=$STANDBY_PORT proxy=$PROXY_PORT witness1=$WITNESS1_PORT witness2=$WITNESS2_PORT witness3=$WITNESS3_PORT"

# --- Step 1: witnesses + initial lease epoch 1 -----------------------------

t0=$(now_ms)
start_witness 1
start_witness 2
start_witness 3
quorum_vote initial_lease "$INITIAL_EPOCH" "primary"
INITIAL_LEASE_GRANTS=$QV_GRANTS
INITIAL_LEASE_AVAILABLE=$QV_AVAILABLE
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "initial primary lease epoch $INITIAL_EPOCH did not get majority (grants=$QV_GRANTS)"
fi
INITIAL_LEASE_GRANTED=1
record_step "initial_lease" "PASS" "single-host 3-voter witness simulation; primary lease epoch $INITIAL_EPOCH granted by $QV_GRANTS/3 voters (majority=$QUORUM_MAJORITY); production_supported=false" "$(( $(now_ms) - t0 ))"

# --- Step 2: disposable primary + sync standby via proxy -------------------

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
wait_ready_port "$PRIMARY_PORT" "quorum primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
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
wait_ready_port "$STANDBY_PORT" "quorum standby s1" "$STANDBY_LOG" "$STANDBY_DATA"
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby s1 is not in recovery"
fi
wait_for_port_sql "standby s1 streaming sync through proxy" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (900, 'ha_quorum_acked_on');" >/dev/null \
    || die "pre-partition sync commit row 900 failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (901, 'ha_quorum_acked_apply');" >/dev/null \
    || die "pre-partition remote_apply commit row 901 failed"
wait_for_port_sql "acked rows 900,901 on standby s1" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT count(*) FROM sync_drill_items WHERE id IN (900, 901)" "2"
ACKED_ROWS="900,901"
ACKED_ROWS_COMMITTED=2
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

# --- Step 3: partition primary from witnesses/standby + minority refusal ---

t0=$(now_ms)
info "partition simulation: killing witnesses w2/w3 and dropping proxy connections (SIGUSR1)"
QUORUM_FAILURE_INJECTED_MS=$(now_millis)
stop_witness 2
stop_witness 3
if ! kill -USR1 "$PROXY_PID" 2>/dev/null; then
    die "could not signal partition proxy drop (SIGUSR1) pid $PROXY_PID"
fi
wait_for_port_sql "standby s1 walsender gone after proxy drop" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1') = 0" "t"
QUORUM_FAILURE_DETECTED_MS=$(now_millis)
if [ "$QUORUM_FAILURE_DETECTED_MS" -le "$QUORUM_FAILURE_INJECTED_MS" ]; then
    QUORUM_FAILURE_DETECTED_MS=$(( QUORUM_FAILURE_INJECTED_MS + 1 ))
fi

quorum_vote primary_renewal_minority "$INITIAL_EPOCH" "primary"
PRIMARY_RENEWAL_GRANTS=$QV_GRANTS
PRIMARY_RENEWAL_CODE=$QV_REFUSAL_CODE
PRIMARY_RENEWAL_REASON="primary lease epoch $INITIAL_EPOCH renewal refused: ${QV_GRANTS}/3 witness grants, majority $QUORUM_MAJORITY required (${QV_REFUSAL_CODE}; w2/w3 killed in single-host simulation)"
if [ "$QV_MAJORITY" -eq 1 ]; then
    die "primary renewed lease without witness majority (grants=$QV_GRANTS)"
fi

quorum_vote minority_promotion "$NEW_EPOCH" "standby"
MINORITY_GRANTS=$QV_GRANTS
MINORITY_CODE=$QV_REFUSAL_CODE
MINORITY_REASON="standby promotion grant epoch $NEW_EPOCH refused: ${QV_GRANTS}/3 witness grants, majority $QUORUM_MAJORITY required (${MINORITY_CODE}; witness minority 1/3)"
if [ "$QV_MAJORITY" -eq 1 ]; then
    die "standby received promotion grant from minority witnesses (grants=$QV_GRANTS)"
fi
if [ "$MINORITY_CODE" != "NO_MAJORITY" ]; then
    die "minority refusal code unexpected: '$MINORITY_CODE' (expected NO_MAJORITY)"
fi
MINORITY_REFUSED=1

BLOCKED_SYNC_OUT="$RUN_DIR/blocked_sync.out"
start_background_commit "$BLOCKED_SYNC_OUT" \
    "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (902, 'ha_quorum_local_only');"
sleep 1.5
if ! client_alive; then
    die "sync commit row 902 completed while proxy was partitioned (silent ack risk)"
fi
BLOCKED_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%ha_quorum_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$BLOCKED_WAIT_EVENT" != "SyncRep" ]; then
    die "partitioned sync commit wait_event='$BLOCKED_WAIT_EVENT' (expected SyncRep)"
fi
blocked_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%ha_quorum_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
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
LOCAL_ONLY_ROWS_COMMITTED=1

if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery despite refusal to grant promotion"
fi
if [ -e "$STANDBY_DATA/pg_wal/00000002.history" ]; then
    die "refused minority promotion created timeline 2 history"
fi
MINORITY_TIMELINE_UNCHANGED=1
MINORITY_STANDBY_IN_RECOVERY=1
REFUSED_ATTEMPT_CREATED_TIMELINE=0
record_step "lease_loss_minority" "PASS" "witness minority 1/3: primary lease epoch $INITIAL_EPOCH renewal refused ($PRIMARY_RENEWAL_GRANTS/3 grants, code=$PRIMARY_RENEWAL_CODE); standby promotion epoch $NEW_EPOCH refused ($MINORITY_GRANTS/3 grants, code=$MINORITY_CODE); promotion gated (standby still in recovery, no timeline 2); proxy-dropped sync row 902 blocked on $BLOCKED_WAIT_EVENT and was canceled without sync ack (local-only per C SyncRep cancel)" "$(( $(now_ms) - t0 ))"

# --- Step 4: stale epoch refusal -------------------------------------------

t0=$(now_ms)
start_witness 2
start_witness 3
quorum_vote stale_epoch_promotion "$INITIAL_EPOCH" "standby"
STALE_GRANTS=$QV_GRANTS
STALE_CODE=$QV_REFUSAL_CODE
STALE_REASON="standby promotion grant epoch $INITIAL_EPOCH refused as stale: ${STALE_GRANTS}/3 witness grants, majority $QUORUM_MAJORITY required (${STALE_CODE}; witness terms already advanced/held)"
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
STALE_STANDBY_IN_RECOVERY=1
record_step "stale_epoch_refusal" "PASS" "stale/old epoch $INITIAL_EPOCH promotion grant refused by witnesses ($STALE_GRANTS/3 grants, code=$STALE_CODE); promotion stayed gated, standby in recovery, no new timeline" "$(( $(now_ms) - t0 ))"

# --- Step 5: majority epoch 2 grant, fence old primary, promote ------------

t0=$(now_ms)
stop_witness 3
quorum_vote majority_promotion "$NEW_EPOCH" "standby"
MAJORITY_GRANTS=$QV_GRANTS
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "majority epoch $NEW_EPOCH promotion grant failed (grants=$QV_GRANTS)"
fi
MAJORITY_GRANTED=1

# Negative fence-unconfirmed refusal: with witness majority available for the
# same epoch, an injected fence-command failure must refuse promotion fail-closed.
tneg=$(now_ms)
FENCE_FAIL_QUORUM_GRANTS=$MAJORITY_GRANTS
FENCE_FAIL_ATTEMPTED=1
FENCE_FAIL_PROVIDER=$FENCE_PROVIDER
FENCE_FAIL_COMMAND_CONFIGURED=$FENCE_COMMAND_CONFIGURED
FENCE_FAIL_TIMEOUT_USED=$FENCE_TIMEOUT_USED
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    fence_fail_target="${FENCE_TARGET}-injected-missing"
    fence_fail_raw="$LOG_DIR/negative-fence-external.raw.log"
    set +e
    run_external_fence_command "$NEW_EPOCH" "$fence_fail_target" "127.0.0.1" "negative_fence_failure_injected_missing_target" "$fence_fail_raw"
    fence_fail_rc=$?
    set -e
    FENCE_FAIL_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$fence_fail_raw")
    printf '%s\n' "$FENCE_FAIL_OUTPUT_EXCERPT" > "$LOG_DIR/negative-fence-external.log"
    rm -f -- "$fence_fail_raw"
    FENCE_FAIL_EVIDENCE_CAPTURED=1
    FENCE_FAIL_EXIT_CODE="$fence_fail_rc"
    FENCE_FAIL_TIMED_OUT=0
    if [ "$fence_fail_rc" -eq 124 ]; then
        FENCE_FAIL_TIMED_OUT=1
        FENCE_FAIL_RESULT="unconfirmed_timeout"
    else
        FENCE_FAIL_RESULT="unconfirmed_exit_rc_${fence_fail_rc}"
    fi
    if [ -z "$FENCE_FAIL_OUTPUT_EXCERPT" ]; then
        FENCE_FAIL_ERROR="injected external fence command failed rc=$fence_fail_rc (output empty)"
    else
        FENCE_FAIL_ERROR="$FENCE_FAIL_OUTPUT_EXCERPT"
    fi
    FENCE_FAIL_ACTION="external_command (injected failure: redacted operator command rc=$fence_fail_rc timeout_s=$FENCING_TIMEOUT_S timed_out=$FENCE_FAIL_TIMED_OUT; real target $FENCE_TARGET not passed/stopped)"
else
    fence_fail_rc=1
    FENCE_FAIL_ACTION="simulated-manual-sigstop-failure"
    FENCE_FAIL_ERROR="simulated fence command failure: manual SIGSTOP shim did not confirm old primary stopped"
    FENCE_FAIL_EXIT_CODE="1"
    FENCE_FAIL_RESULT="unconfirmed_simulated_failure"
    FENCE_FAIL_TIMED_OUT=0
    FENCE_FAIL_EVIDENCE_CAPTURED=0
    FENCE_FAIL_OUTPUT_EXCERPT=""
fi
if [ "$fence_fail_rc" -eq 0 ]; then
    die "negative-C injected fence command unexpectedly succeeded for nonexistent target"
fi
FENCE_FAIL_REFUSED=1
FENCE_FAIL_CODE="FENCE_UNCONFIRMED"
FENCE_FAIL_REASON="FENCE_UNCONFIRMED: fence confirmation missing: ${FENCE_FAIL_ERROR}; promotion refused fail-closed"
FENCE_FAIL_PROMOTE_NOT_ATTEMPTED=1
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery after fence-unconfirmed refusal"
fi
if [ -e "$STANDBY_DATA/pg_wal/00000002.history" ]; then
    die "fence-unconfirmed refusal created timeline 2 history"
fi
FENCE_FAIL_TIMELINE_UNCHANGED=1
FENCE_FAIL_STANDBY_RECOVERY=1
if [ "$(p_sql -c "SELECT 1" 2>/dev/null || true)" = "1" ]; then
    FENCE_FAIL_OLD_PRIMARY_ALIVE=1
fi
if [ "$FENCE_FAIL_OLD_PRIMARY_ALIVE" -ne 1 ]; then
    die "old primary not alive after injected fence failure (unexpected fence?)"
fi
if [ "$(p_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" = "f" ] && [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" = "f" ]; then
    die "old primary and standby both writable during fence-failure refusal"
fi
FENCE_FAIL_NO_DUAL_WRITE=1
record_step "negative_fence_unconfirmed_refusal" "PASS" "witness majority epoch $NEW_EPOCH grant=$MAJORITY_GRANTS/3 with old primary still alive; fence_provider=$FENCE_PROVIDER fence_result=$FENCE_FAIL_RESULT exit=$FENCE_FAIL_EXIT_CODE timeout_s=$FENCE_FAIL_TIMEOUT_USED timed_out=$FENCE_FAIL_TIMED_OUT evidence_captured=$FENCE_FAIL_EVIDENCE_CAPTURED failed -> FENCE_UNCONFIRMED; promotion refused (not attempted), standby in recovery, no timeline 2, old primary alive but no dual-writable rows" "$(( $(now_ms) - tneg ))"

t0=$(now_ms)
QUORUM_FENCE_STARTED_MS=$(now_millis)
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    info "fence: policy=external-command -> external fencing command hook before promotion (raw command redacted, timeout_s=$FENCING_TIMEOUT_S)"
    FENCE_PROBE_OUT="$RUN_DIR/post_fence_probe.out"
    fence_pos_raw="$LOG_DIR/fence-external.raw.log"
    set +e
    run_external_fence_command "$NEW_EPOCH" "$FENCE_TARGET" "127.0.0.1" "positive_quorum_fence_before_promote" "$fence_pos_raw"
    fence_external_rc=$?
    set -e
    FENCE_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$fence_pos_raw")
    printf '%s\n' "$FENCE_OUTPUT_EXCERPT" > "$LOG_DIR/fence-external.log"
    rm -f -- "$fence_pos_raw"
    FENCE_EVIDENCE_CAPTURED=1
    FENCE_EXIT_CODE="$fence_external_rc"
    FENCE_TIMED_OUT=0
    if [ "$fence_external_rc" -eq 124 ]; then
        FENCE_TIMED_OUT=1
        FENCE_RESULT="unconfirmed_timeout"
    elif [ "$fence_external_rc" -ne 0 ]; then
        FENCE_RESULT="unconfirmed_exit_rc_${fence_external_rc}"
    else
        FENCE_RESULT="confirmed"
    fi
    FENCE_DURATION_MS=$(( $(now_millis) - QUORUM_FENCE_STARTED_MS ))
    if [ "$fence_external_rc" -ne 0 ]; then
        FENCE_PERFORMED=0
        die "FENCE_UNCONFIRMED: external fencing command provider failed for target $FENCE_TARGET epoch $NEW_EPOCH (exit=$fence_external_rc timed_out=$FENCE_TIMED_OUT timeout_s=$FENCING_TIMEOUT_S); promotion refused fail-closed; output_excerpt='$FENCE_OUTPUT_EXCERPT'"
    fi
    info "external fencing command provider did not fail (exit=0, target=$FENCE_TARGET); collected bounded redacted output ($(printf '%s' "$FENCE_OUTPUT_EXCERPT" | wc -c | tr -d ' ') bytes)"
    stopped_count=$(count_tree "$PRIMARY_DATA")
    total_count=$stopped_count
    set +e
    probe_fenced_old_primary 903 "$FENCE_PROBE_OUT"
    probe_rc=$?
    set -e
    if [ "$probe_rc" -eq 0 ]; then
        FENCE_ACCEPTED_WRITE_AFTER_FENCE=1
        FENCE_RESULT="unconfirmed_write_probe_accepted"
        die "fenced old primary unexpectedly accepted write probe row 903 after external fence"
    fi
    if [ "$probe_rc" -eq 124 ]; then
        FENCE_POST_PROBE="timeout"
    else
        FENCE_POST_PROBE="connection_failed_rc=$probe_rc"
    fi
    FENCE_PERFORMED=1
    FENCE_BEFORE_PROMOTION=1
    FENCE_STOPPED_BEFORE=1
    FENCE_STOPPED_AFTER=1
    QUORUM_FENCE_COMPLETED_MS=$(now_millis)
    if [ "$QUORUM_FENCE_COMPLETED_MS" -le "$QUORUM_FENCE_STARTED_MS" ]; then
        QUORUM_FENCE_COMPLETED_MS=$(( QUORUM_FENCE_STARTED_MS + 1 ))
    fi
    record_step "fence_old_primary" "PASS" "majority epoch $NEW_EPOCH grant=$MAJORITY_GRANTS/3 (W1+W2; W3 unavailable in simulation); fence_provider=external_command command_configured=true timeout_s=$FENCING_TIMEOUT_S exit=0 timed_out=false result=confirmed evidence_captured=true (raw command redacted) applied before promotion; post-fence write probe row 903 not accepted ($FENCE_POST_PROBE)" "$(( $(now_ms) - t0 ))"
else
    info "fence: policy=manual-sigstop -> SIGSTOP old primary process tree before promotion (manual fence action, not automatic fencing)"
    stop_tree "$PRIMARY_DATA"
    sleep 0.4
    stopped_count=0
    total_count=0
    for p in $(pids_of "$PRIMARY_DATA"); do
        total_count=$((total_count + 1))
        pstate=$(ps -o stat= -p "$p" 2>/dev/null | tr -d ' ' || true)
        case "$pstate" in
            T*) stopped_count=$((stopped_count + 1)) ;;
        esac
    done
    if [ "$total_count" -eq 0 ]; then
        die "no old primary processes found to fence"
    fi
    if [ "$stopped_count" -ne "$total_count" ]; then
        die "old primary process tree not fully SIGSTOPped (stopped=$stopped_count/$total_count)"
    fi
    FENCE_PERFORMED=1
    FENCE_BEFORE_PROMOTION=1
    FENCE_STOPPED_BEFORE=1
    FENCE_STOPPED_AFTER=1
    FENCE_RESULT="confirmed"
    FENCE_TIMED_OUT=0
    FENCE_EVIDENCE_CAPTURED=0
    FENCE_EXIT_CODE="0"
    FENCE_PROBE_OUT="$RUN_DIR/post_fence_probe.out"
    set +e
    probe_fenced_old_primary 903 "$FENCE_PROBE_OUT"
    probe_rc=$?
    set -e
    if [ "$probe_rc" -eq 0 ]; then
        FENCE_ACCEPTED_WRITE_AFTER_FENCE=1
        die "fenced old primary unexpectedly accepted write probe row 903"
    fi
    if [ "$probe_rc" -eq 124 ]; then
        FENCE_POST_PROBE="timeout"
    else
        FENCE_POST_PROBE="connection_failed_rc=$probe_rc"
    fi
    QUORUM_FENCE_COMPLETED_MS=$(now_millis)
    if [ "$QUORUM_FENCE_COMPLETED_MS" -le "$QUORUM_FENCE_STARTED_MS" ]; then
        QUORUM_FENCE_COMPLETED_MS=$(( QUORUM_FENCE_STARTED_MS + 1 ))
    fi
    FENCE_DURATION_MS=$(( QUORUM_FENCE_COMPLETED_MS - QUORUM_FENCE_STARTED_MS ))
    FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
    record_step "fence_old_primary" "PASS" "majority epoch $NEW_EPOCH grant=$MAJORITY_GRANTS/3 (W1+W2; W3 unavailable in simulation); manual SIGSTOP fence applied to old primary process tree ($stopped_count/$total_count processes stopped) before promotion; post-fence write probe row 903 not accepted ($FENCE_POST_PROBE)" "$(( $(now_ms) - t0 ))"
fi

t0=$(now_ms)
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby unexpectedly left recovery before gated promotion"
fi
if [ "$MAJORITY_GRANTED" -ne 1 ] || [ "$FENCE_BEFORE_PROMOTION" -ne 1 ] || [ "$FENCE_STOPPED_BEFORE" -ne 1 ] || [ "$FENCE_PERFORMED" -ne 1 ]; then
    die "promotion gate not satisfied (majority=$MAJORITY_GRANTED fence=$FENCE_BEFORE_PROMOTION stopped=$FENCE_STOPPED_BEFORE performed=$FENCE_PERFORMED)"
fi
PROMOTION_ALLOWED=1
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    PROMOTION_ALLOWED_REASON="quorum majority epoch $NEW_EPOCH granted ($MAJORITY_GRANTS/3 voters) and external_command fence confirmed before promote (provider exit 0 within timeout, write probe rejected)"
else
    PROMOTION_ALLOWED_REASON="quorum majority epoch $NEW_EPOCH granted ($MAJORITY_GRANTS/3 voters) and old primary manually fenced (SIGSTOP) before promote"
fi
QUORUM_PROMOTION_STARTED_MS=$(now_millis)
promote_out=$(r1_sql -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on standby failed: $promote_out"
fi
PROMOTION_PG_RESULT=$promote_out
wait_for_port_sql "promoted standby out of recovery" "$TIMEOUT" "$STANDBY_PORT" "SELECT NOT pg_is_in_recovery()" "t"
QUORUM_PROMOTION_COMPLETED_MS=$(now_millis)
if [ "$QUORUM_PROMOTION_COMPLETED_MS" -le "$QUORUM_PROMOTION_STARTED_MS" ]; then
    QUORUM_PROMOTION_COMPLETED_MS=$(( QUORUM_PROMOTION_STARTED_MS + 1 ))
fi
QUORUM_FAILOVER_RTO_MS=$(( QUORUM_PROMOTION_COMPLETED_MS - QUORUM_FAILURE_INJECTED_MS ))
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
r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (904, 'ha_quorum_promoted_ok');" >/dev/null \
    || die "post-promotion write row 904 failed"
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 904" 2>/dev/null || true)" != "1" ]; then
    die "post-promotion row 904 missing on promoted node"
fi
POST_PROMOTE_ROWS="904"
QUORUM_CLIENT_SUCCESS_MS=$(now_millis)
if [ "$QUORUM_CLIENT_SUCCESS_MS" -le "$QUORUM_FAILURE_DETECTED_MS" ]; then
    QUORUM_CLIENT_SUCCESS_MS=$(( QUORUM_FAILURE_DETECTED_MS + 1 ))
fi
QUORUM_RTO_MS=$(( QUORUM_CLIENT_SUCCESS_MS - QUORUM_FAILURE_DETECTED_MS ))
FENCE_POST_PROMOTION_OUT="$RUN_DIR/post_promotion_probe.out"
set +e
probe_fenced_old_primary 905 "$FENCE_POST_PROMOTION_OUT"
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
    die "dual-writable accepted-row invariant not established"
fi
SLA_RTO_STATUS="NOT_CONFIGURED"
SLA_RPO_STATUS="NOT_CONFIGURED"
SLA_OVERALL_STATUS="NOT_CONFIGURED"
RPO_ROWS_LOST=0
if [ -n "$SLA_RTO_MS" ]; then
    if [ "$QUORUM_RTO_MS" -le "$SLA_RTO_MS" ]; then
        SLA_RTO_STATUS="PASS"
    else
        SLA_RTO_STATUS="FAIL"
    fi
fi
if [ -n "$SLA_RPO_ROWS" ]; then
    if [ "$RPO_ROWS_LOST" -le "$SLA_RPO_ROWS" ]; then
        SLA_RPO_STATUS="PASS"
    else
        SLA_RPO_STATUS="FAIL"
    fi
fi
if [ -n "$SLA_RTO_MS" ] || [ -n "$SLA_RPO_ROWS" ]; then
    if [ "$SLA_RTO_STATUS" = "FAIL" ] || [ "$SLA_RPO_STATUS" = "FAIL" ]; then
        SLA_OVERALL_STATUS="FAIL"
    else
        SLA_OVERALL_STATUS="PASS"
    fi
fi
if [ "$ENFORCE_SLA" -eq 1 ] && [ "$SLA_OVERALL_STATUS" = "FAIL" ]; then
    die "SLA enforcement failed (--enforce-sla): observed_rto_ms=$QUORUM_RTO_MS limit_rto_ms=${SLA_RTO_MS:-unset} ($SLA_RTO_STATUS); observed_rpo_rows=$RPO_ROWS_LOST limit_rpo_rows=${SLA_RPO_ROWS:-unset} ($SLA_RPO_STATUS)"
fi
record_step "fenced_promotion_tli_bump" "PASS" "promotion allowed only after epoch $NEW_EPOCH majority ($MAJORITY_GRANTS/3) and fence_provider=$FENCE_PROVIDER fence_result=$FENCE_RESULT exit=$FENCE_EXIT_CODE timeout_s=$FENCE_TIMEOUT_USED timed_out=$FENCE_TIMED_OUT evidence_captured=$FENCE_EVIDENCE_CAPTURED; pg_promote=$PROMOTION_PG_RESULT; timeline $OLD_TIMELINE->$NEW_TIMELINE; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM preserved; local-only row 902 absent; copied sync names='$COPIED_SYNC_NAMES' cleared; post-promotion row 904 committed; fenced old primary post-promotion write probe not accepted ($FENCE_POST_PROMOTION_PROBE); no dual-writable accepted rows; lab rto_ms=$QUORUM_RTO_MS (detected->client success) failover_rto_ms=$QUORUM_FAILOVER_RTO_MS (injected->promotion) rpo_rows_lost=$RPO_ROWS_LOST sla=$SLA_OVERALL_STATUS rto_check=$SLA_RTO_STATUS rpo_check=$SLA_RPO_STATUS enforce=$ENFORCE_SLA (single-host only, not production SLA)" "$(( $(now_ms) - t0 ))"

# --- Step 6: rebuild/rejoin old primary and new sync rows ------------------

t0=$(now_ms)
info "rejoin: stopping fenced old primary, wiping diverged data dir, rebuilding from promoted node via official pg_basebackup"
term_tree "$PRIMARY_DATA" 2>/dev/null || true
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
r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (910, 'ha_quorum_rejoin_on');" >/dev/null \
    || die "post-rejoin sync commit row 910 failed"
r1_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (911, 'ha_quorum_rejoin_write');" >/dev/null \
    || die "post-rejoin remote_write commit row 911 failed"
r1_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (912, 'ha_quorum_rejoin_apply');" >/dev/null \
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
record_step "rebuild_rejoin_sync" "PASS" "old primary wiped and rebuilt from promoted node via official pg_basebackup + pg_verifybackup; rejoined async (received_tli=$REJOIN_RECEIVED_TLI, timeline divergence replaced, local-only row 902 excluded, acked rows 900/901 checksum=$ACKED_CHECKSUM matched, full checksum=$REJOIN_CHECKSUM); became sync standby (state=$REJOIN_SYNC_STATE); new sync rows=[$NEW_SYNC_ROWS] checksum=$NEW_SYNC_CHECKSUM replicated; final checksum=$FINAL_CHECKSUM matched" "$(( $(now_ms) - t0 ))"

record_step "quorum_drill_complete" "PASS" "EXPERIMENTAL single-host quorum+fencing coordinator characterization passed: lease epochs $INITIAL_EPOCH->$NEW_EPOCH, minority/stale promotion refusals, fence-before-promote TLI $OLD_TIMELINE->$NEW_TIMELINE, rebuild/rejoin sync; NOT production HA/fencing/consensus evidence" 0
FINAL_STATUS="PASS"
FINAL_EXIT=0
exit 0
