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

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${HAQ_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${HAQ_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
EXPERIMENTAL_HA_QUORUM=0
TIMEOUT=${HAQ_TIMEOUT:-30}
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
witness simulation, manual SIGSTOP fence policy, no STONITH/hardware fencing,
no automatic failover/fencing, no multi-host network partition model.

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
    printf 'fence: policy=manual-sigstop before_promotion=1 automatic_fencing=0\n'
    printf 'scenarios: normal-lease-sync-commit primary-lease-renewal-loss minority-quorum-refusal stale-epoch-refusal fenced-promotion-tli-bump rebuild-rejoin-sync\n'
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
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    duration=$(( $(date +%s) - START_EPOCH ))
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json="\"$(json_escape "$ERROR_MESSAGE")\""
    else
        error_json="\"\""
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
        printf '  "consensus_simulation": true,\n'
        printf '  "topology": "single-host shared-localhost 3-voter witness simulation (3 independent Perl TCP witnesses with per-witness file-backed state; not Byzantine/network-partition consensus, no STONITH/hardware fencing, no multi-host quorum)",\n'
        printf '  "gate": {"flag": "--experimental-ha-quorum", "default_exit_code": 3, "live_flag_enabled": true, "manual_gated_promotion": true},\n'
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
        printf '  "fence": {"performed": %s, "action": "SIGSTOP process tree", "policy": "manual-sigstop", "before_promotion": %s, "old_primary_stopped_before_promotion": %s, "old_primary_stopped_after_fence": %s, "post_fence_write_probe": "%s", "old_primary_accepted_write_after_fence": %s, "post_promotion_write_probe": "%s", "old_primary_accepted_write_after_promotion": %s},\n' \
            "$(json_bool "$FENCE_PERFORMED")" "$(json_bool "$FENCE_BEFORE_PROMOTION")" \
            "$(json_bool "$FENCE_STOPPED_BEFORE")" "$(json_bool "$FENCE_STOPPED_AFTER")" \
            "$(json_escape "$FENCE_POST_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_FENCE")" \
            "$(json_escape "$FENCE_POST_PROMOTION_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION")"
        printf '  "promotion": {"allowed": %s, "performed": %s, "allowed_reason": "%s", "pg_promote_result": "%s", "fence_before_promote": %s, "quorum_majority": %s, "quorum_epoch": %s, "refused_minority": %s, "refused_minority_reason": "%s", "refused_stale_epoch": %s, "refused_stale_epoch_reason": "%s", "refused_attempt_created_timeline": %s, "copied_sync_names": "%s", "copied_sync_names_cleared": %s, "post_promote_rows": "%s"},\n' \
            "$(json_bool "$PROMOTION_ALLOWED")" "$(json_bool "$PROMOTION_PERFORMED")" \
            "$(json_escape "$PROMOTION_ALLOWED_REASON")" "$(json_escape "$PROMOTION_PG_RESULT")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$MAJORITY_GRANTED")" "$NEW_EPOCH" \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_CODE")" \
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
stop_witness 2
stop_witness 3
if ! kill -USR1 "$PROXY_PID" 2>/dev/null; then
    die "could not signal partition proxy drop (SIGUSR1) pid $PROXY_PID"
fi
wait_for_port_sql "standby s1 walsender gone after proxy drop" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1') = 0" "t"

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
FENCE_PROBE_OUT="$RUN_DIR/post_fence_probe.out"
set +e
probe_fenced_old_primary 903 "$FENCE_PROBE_OUT"
probe_rc=$?
set -e
if [ "$probe_rc" -eq 0 ]; then
    die "fenced old primary unexpectedly accepted write probe row 903"
fi
if [ "$probe_rc" -eq 124 ]; then
    FENCE_POST_PROBE="timeout"
else
    FENCE_POST_PROBE="connection_failed_rc=$probe_rc"
fi
FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
record_step "fence_old_primary" "PASS" "majority epoch $NEW_EPOCH grant=$MAJORITY_GRANTS/3 (W1+W2; W3 unavailable in simulation); manual SIGSTOP fence applied to old primary process tree ($stopped_count/$total_count processes stopped) before promotion; post-fence write probe row 903 not accepted ($FENCE_POST_PROBE)" "$(( $(now_ms) - t0 ))"

t0=$(now_ms)
if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby unexpectedly left recovery before gated promotion"
fi
if [ "$MAJORITY_GRANTED" -ne 1 ] || [ "$FENCE_BEFORE_PROMOTION" -ne 1 ] || [ "$FENCE_STOPPED_BEFORE" -ne 1 ]; then
    die "promotion gate not satisfied (majority=$MAJORITY_GRANTED fence=$FENCE_BEFORE_PROMOTION stopped=$FENCE_STOPPED_BEFORE)"
fi
PROMOTION_ALLOWED=1
PROMOTION_ALLOWED_REASON="quorum majority epoch $NEW_EPOCH granted ($MAJORITY_GRANTS/3 voters) and old primary manually fenced (SIGSTOP) before promote"
promote_out=$(r1_sql -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on standby failed: $promote_out"
fi
PROMOTION_PG_RESULT=$promote_out
wait_for_port_sql "promoted standby out of recovery" "$TIMEOUT" "$STANDBY_PORT" "SELECT NOT pg_is_in_recovery()" "t"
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
record_step "fenced_promotion_tli_bump" "PASS" "promotion allowed only after epoch $NEW_EPOCH majority ($MAJORITY_GRANTS/3) and manual SIGSTOP fence; pg_promote=$PROMOTION_PG_RESULT; timeline $OLD_TIMELINE->$NEW_TIMELINE; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM preserved; local-only row 902 absent; copied sync names='$COPIED_SYNC_NAMES' cleared; post-promotion row 904 committed; fenced old primary post-promotion write probe not accepted ($FENCE_POST_PROMOTION_PROBE); no dual-writable accepted rows" "$(( $(now_ms) - t0 ))"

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
