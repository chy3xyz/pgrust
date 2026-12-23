#!/usr/bin/env bash
# network_partition_drill.sh — GATED experimental real kernel network fault
# drill for pgrust synchronous replication using Linux network namespaces,
# a veth pair, tc netem delay and iptables DROP.
#
# THIS IS NOT A PRODUCTION HA/FENCING/BENCHMARK HARNESS. It runs two
# disposable pgrust servers in separate network namespaces inside a
# privileged disposable Linux container (root creates namespaces/veth/qdisc/
# iptables rules, then drops to the postgres user for database processes):
#   1. Feasibility probes: netns create, veth across netns, loopback, tc
#      netem delay probe and iptables DROP probe (all cleaned up).
#   2. Baseline: pgrust primary + synchronous standby s1 streaming over the
#      real veth; bounded synchronous commits; record acked rows, checksum and
#      per-commit latency (min/avg/p50/p95/p99/max).
#   3. tc netem delay (per direction on both veth ends): bounded synchronous
#      commits, latency distribution vs baseline, acked-row/checksum checks.
#   4. Real kernel partition: iptables DROP between primary and standby IPs;
#      a synchronous commit blocks on SyncRep (verified via wait_event), is
#      canceled with the C SyncRep warning and completes locally per
#      PostgreSQL C cancel semantics (no silent sync ack); a local-only row
#      commits while the standby remains in recovery; the walsender times out
#      and disconnects (wal_sender_timeout).
#   5. Restore network: remove iptables DROP, verify walsender reconnects
#      (new pid / sync state), standby catches up and receives the local-only
#      rows; acked rows/checksum preserved; resumed synchronous commit acked;
#      final full checksum matches.
#   6. Cleanup of processes/iptables/qdisc/namespaces/veth and JSON report.
#
# Scope honesty:
#   - Live execution requires --experimental-netns-partition. Without it the
#     script exits 3 (GATED) without creating temp dirs or namespaces.
#   - --check/--dry-run validates tools/options/ports/work dir and prints the
#     planned scenarios; it creates nothing and does not require root.
#   - Single-host Linux network namespaces inside a disposable privileged
#     container; NOT multi-host physical networking, external network,
#     production latency/SLA benchmark, automatic failover, fencing/quorum,
#     or production HA evidence. production_supported=false,
#     automatic_failover=false, automatic_fencing=false.
#
# Output: progress/diagnostics to stderr; one JSON report to stdout and
# --report FILE (a copy is kept in the run dir with --keep).
# Exit codes: 0 PASS, 1 error, 2 usage/validation/prereq error, 3 gated.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
NET_TOOLS_DIR=${NETNS_TOOLS_DIR:-}
WORK_DIR=${NETNS_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${NETNS_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
EXPERIMENTAL_NETNS_PARTITION=0
TIMEOUT=${NETNS_TIMEOUT:-60}
PRIMARY_PORT=${NETNS_PRIMARY_PORT:-55482}
STANDBY_PORT=${NETNS_STANDBY_PORT:-55483}
DELAY_MS=${NETNS_DELAY_MS:-25}
COMMITS=${NETNS_COMMITS:-20}
BLOCK_HOLD_MS=${NETNS_BLOCK_HOLD_MS:-1000}
PRIMARY_IP=${NETNS_PRIMARY_IP:-10.200.1.1}
STANDBY_IP=${NETNS_STANDBY_IP:-10.200.1.2}
IP_PREFIX=24
NETNS_PREFIX="w167p$$"
NS_PRIMARY="${NETNS_PREFIX}-p"
NS_STANDBY="${NETNS_PREFIX}-s"
VETH_PRIMARY="vp$$"
VETH_STANDBY="vs$$"
WAL_TIMEOUT_S=3

PG_PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PG_TOOLS_VERSION=""
PGRUST_POSTGRES=""
PGRUST_INITDB=""
PGRUST_SHARE=""
PGRUST_VERSION=""
PGRUST_INITDB_VERSION=""
IP_BIN=""
TC_BIN=""
IPT_BIN=""
IP_VERSION=""
TC_VERSION=""
IPT_VERSION=""
KERNEL_VERSION=""
PG_RUN_USER=""
DROP_TO_PG=0
DROP_PREFIX=()

RUN_DIR=""
PRIMARY_DATA=""
STANDBY_DATA=""
SOCKET_DIR=""
LOG_DIR=""
PRIMARY_LOG=""
STANDBY_LOG=""
STEPS_FILE=""
BASELINE_LAT_FILE=""
DELAYED_LAT_FILE=""
PRIMARY_PID=""
STANDBY_PID=""
PENDING_CLIENT_PID=""

REPORT_ENABLED=0
FINAL_STATUS="FAIL"
FINAL_EXIT=""
ERROR_MESSAGE=""
START_EPOCH=""
START_UTC=""

NS_CREATED=0
VETH_CREATED=0
FEAS_NETNS=0
FEAS_VETH=0
FEAS_LOOPBACK=0
FEAS_NETEM=0
FEAS_IPTABLES=0
NETEM_APPLIED=0
NETEM_REMOVED=0
IPTABLES_APPLIED=0
IPTABLES_REMOVED=0
NETWORK_RESTORED=0
PROCESSES_STOPPED=0
NETNS_REMOVED=0
VETH_REMOVED=0
CLEANUP_PERFORMED=0

BASELINE_ROWS=""
BASELINE_CHECKSUM=""
BASELINE_STATS_JSON="{}"
BASELINE_AVG=0
DELAYED_ROWS=""
DELAYED_CHECKSUM=""
DELAYED_STATS_JSON="{}"
DELAYED_AVG=0
DELAY_OBSERVED=0
DELTA_AVG_MS=0
NETEM_PRIMARY_SHOW=""
NETEM_STANDBY_SHOW=""
NETEM_PRIMARY_PACKETS=0
NETEM_STANDBY_PACKETS=0
BASELINE_SYNC_OK=0
DELAYED_SYNC_OK=0

PARTITION_RULES=""
PROBE_BLOCKED=0
PROBE_OUTPUT=""
BLOCKED_PID=""
BLOCKED_WAIT_EVENT=""
BLOCKED_CANCELED=0
BLOCKED_C_CANCEL_WARNING=0
BLOCKED_LOCAL_COMMIT=0
BLOCKED_WAITED_MS=0
LOCAL_ONLY_ROWS="300,301"
LOCAL_ONLY_COMMIT_WITHOUT_SYNC=0
STANDBY_RECOVERY_PARTITION=0
NO_SILENT_ACK=0
OLD_PRIMARY_WRITABLE=0
WALSENDER_DISCONNECTED=0
OLD_WALSENDER_PID=""
NEW_WALSENDER_PID=""

RECONNECT_MS=0
CATCH_UP_MS=0
RECONNECT_OK=0
ACKED_ROWS=""
ACKED_CHECKSUM=""
ACKED_ROWS_PRESERVED=0
ACKED_CHECKSUM_MATCH=0
LOCAL_ONLY_CHECKSUM=""
LOCAL_ONLY_REPLICATED=0
LOCAL_ONLY_CHECKSUM_MATCH=0
RESUMED_SYNC_ROWS="400,401"
RESUMED_SYNC_CHECKSUM=""
RESUMED_SYNC_ACK=0
RESUMED_SYNC_CHECKSUM_MATCH=0
FINAL_CHECKSUM=""
FINAL_CHECKSUM_MATCH=0
FINAL_ROWS_COUNT=0
RECOVERY_SYNC_STATE=""
RECOVERY_STANDBY_RECOVERY=0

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
Usage: network_partition_drill.sh [options]

GATED experimental real kernel network fault drill for pgrust synchronous
replication using two Linux network namespaces connected by a veth pair, tc
netem delay and iptables DROP. Disposable privileged container only.
Demonstrates: baseline sync commits over veth, netem delay latency
distribution, iptables DROP SyncRep blocking/cancel (no silent ack), local-only
commit while standby is in recovery, walsender reconnect/catch-up after
restore, resumed sync commit and checksum match.
NOT production HA/fencing/consensus/SLA evidence: single-host network
namespaces inside a disposable container, no multi-host network, no automatic
failover or fencing.

Options:
  --experimental-netns-partition
                          Required acknowledgement for live execution. Without
                          this flag a live run exits 3 (GATED) without
                          creating temp dirs or namespaces.
  --pg-bin DIR            Official PostgreSQL 18 bin dir with psql,
                          pg_basebackup, pg_verifybackup (or PG_BIN).
  --pgrust-bin DIR        Directory with pgrust postgres and initdb.
  --pgrust-share-dir DIR  pgrust share/ dir containing postgres.bki.
  --net-tools-dir DIR     Directory with ip, tc and iptables binaries
                          (default: PATH; or NETNS_TOOLS_DIR).
  --primary-port PORT     Disposable primary port (default 55482; 5432 refused).
  --standby-port PORT     Disposable standby port (default 55483; 5432 refused).
  --primary-ip IP         Primary veth IP (default 10.200.1.1).
  --standby-ip IP         Standby veth IP (default 10.200.1.2).
  --delay-ms N            tc netem delay per direction in ms (default 25,
                          1..500).
  --commits N             Bounded sync commits per scenario (default 20,
                          1..200).
  --block-hold-ms N       Hold partitioned SyncRep wait before cancel
                          (default 1000, 200..10000).
  --work-dir DIR          Writable work dir for disposable clusters.
  --report FILE           Write the JSON report to FILE (also printed to stdout).
  --timeout SEC           Wait timeout in seconds (default 60, 1..600).
  --keep                  Keep the disposable run dir/logs/report copy.
  --check, --dry-run      Validate tools/options/ports/work dir and print the
                          planned network-partition scenarios; creates nothing
                          and does not require root.
  -h, --help              Show this help.

Exit codes: 0 PASS, 1 error, 2 usage/validation/prereq error, 3 gated.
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

validate_range() {
    local label=$1 value=$2 min=$3 max=$4
    case "$value" in
        ''|*[!0-9]*) usage_error "$label must be an integer between $min and $max" ;;
    esac
    if [ "$value" -lt "$min" ] || [ "$value" -gt "$max" ]; then
        usage_error "$label must be between $min and $max"
    fi
}

validate_ipv4() {
    local label=$1 ip=$2 o1 o2 o3 o4 rest
    case "$ip" in
        *.*.*.*) ;;
        *) usage_error "$label must be an IPv4 address, got '$ip'" ;;
    esac
    IFS=. read -r o1 o2 o3 o4 rest <<< "$ip"
    if [ -n "${rest:-}" ]; then
        usage_error "$label must be an IPv4 address, got '$ip'"
    fi
    for octet in "$o1" "$o2" "$o3" "$o4"; do
        case "$octet" in
            ''|*[!0-9]*) usage_error "$label must be an IPv4 address, got '$ip'" ;;
        esac
        if [ "$octet" -gt 255 ]; then
            usage_error "$label must be an IPv4 address, got '$ip'"
        fi
    done
    if [ "$o1" -ne 10 ] || [ "$o2" -ne 200 ] || [ "$o3" -ne 1 ] || [ "$o4" -eq 0 ] || [ "$o4" -eq 255 ]; then
        usage_error "$label must be in 10.200.1.1-254 (isolated drill veth subnet), got '$ip'"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --experimental-netns-partition)
            EXPERIMENTAL_NETNS_PARTITION=1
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
        --net-tools-dir)
            need_value "$1" "$#"
            NET_TOOLS_DIR=$2
            shift 2
            ;;
        --net-tools-dir=*)
            NET_TOOLS_DIR=${1#*=}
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
        --primary-ip)
            need_value "$1" "$#"
            PRIMARY_IP=$2
            shift 2
            ;;
        --primary-ip=*)
            PRIMARY_IP=${1#*=}
            shift
            ;;
        --standby-ip)
            need_value "$1" "$#"
            STANDBY_IP=$2
            shift 2
            ;;
        --standby-ip=*)
            STANDBY_IP=${1#*=}
            shift
            ;;
        --delay-ms)
            need_value "$1" "$#"
            DELAY_MS=$2
            shift 2
            ;;
        --delay-ms=*)
            DELAY_MS=${1#*=}
            shift
            ;;
        --commits)
            need_value "$1" "$#"
            COMMITS=$2
            shift 2
            ;;
        --commits=*)
            COMMITS=${1#*=}
            shift
            ;;
        --block-hold-ms)
            need_value "$1" "$#"
            BLOCK_HOLD_MS=$2
            shift 2
            ;;
        --block-hold-ms=*)
            BLOCK_HOLD_MS=${1#*=}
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

validate_disposable_port "primary" "$PRIMARY_PORT"
validate_disposable_port "standby" "$STANDBY_PORT"
if [ "$PRIMARY_PORT" = "$STANDBY_PORT" ]; then
    usage_error "primary and standby ports must be distinct"
fi
validate_range "--timeout" "$TIMEOUT" 1 600
validate_range "--delay-ms" "$DELAY_MS" 1 500
validate_range "--commits" "$COMMITS" 1 200
validate_range "--block-hold-ms" "$BLOCK_HOLD_MS" 200 10000
validate_ipv4 "--primary-ip" "$PRIMARY_IP"
validate_ipv4 "--standby-ip" "$STANDBY_IP"
if [ "$PRIMARY_IP" = "$STANDBY_IP" ]; then
    usage_error "--primary-ip and --standby-ip must be distinct"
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

resolve_net_tool() {
    local label=$1
    local tool=$2
    local path=""
    if [ -n "$NET_TOOLS_DIR" ]; then
        if [ ! -d "$NET_TOOLS_DIR" ]; then
            usage_error "--net-tools-dir is not a directory: $NET_TOOLS_DIR"
        fi
        path="$NET_TOOLS_DIR/$tool"
    else
        path=$(command -v "$tool" 2>/dev/null || true)
    fi
    if [ -z "$path" ] || [ ! -f "$path" ] || [ ! -x "$path" ]; then
        usage_error "required kernel net tool '$label' not found or not executable (set --net-tools-dir or PATH)"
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

IP_BIN=$(resolve_net_tool ip ip)
TC_BIN=$(resolve_net_tool tc tc)
IPT_BIN=$(resolve_net_tool iptables iptables)
IP_VERSION=$("$IP_BIN" -V 2>&1 || true)
TC_VERSION=$("$TC_BIN" -V 2>&1 || true)
IPT_VERSION=$("$IPT_BIN" --version 2>&1 || true)
case "$IP_VERSION" in
    *ip\ utility*|*iproute2*) ;;
    *) usage_error "ip binary version not recognized: $IP_VERSION" ;;
esac
case "$TC_VERSION" in
    *tc\ utility*|*iproute2*) ;;
    *) usage_error "tc binary version not recognized: $TC_VERSION" ;;
esac
case "$IPT_VERSION" in
    *iptables*) ;;
    *) usage_error "iptables binary version not recognized: $IPT_VERSION" ;;
esac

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

if [ "$CHECK_ONLY" -eq 0 ] && [ "$EXPERIMENTAL_NETNS_PARTITION" -ne 1 ]; then
    info "GATED: real netns/netem/iptables network-partition drill is experimental and disposable-only."
    info "Re-run with --experimental-netns-partition to run the disposable netns drill, or use --check for validation."
    exit 3
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf 'network_partition_drill: check OK\n'
    printf 'pg_tools: %s\n' "$PG_TOOLS_VERSION"
    printf 'pgrust: %s\n' "$PGRUST_VERSION"
    printf 'pgrust_initdb: %s\n' "$PGRUST_INITDB_VERSION"
    printf 'net_tools: ip=%s tc=%s iptables=%s\n' "$IP_VERSION" "$TC_VERSION" "$IPT_VERSION"
    printf 'ports: primary=%s standby=%s\n' "$PRIMARY_PORT" "$STANDBY_PORT"
    printf 'network: namespaces=%s,%s veth=%s,%s ips=%s/24,%s/24\n' \
        "$NS_PRIMARY" "$NS_STANDBY" "$VETH_PRIMARY" "$VETH_STANDBY" "$PRIMARY_IP" "$STANDBY_IP"
    printf 'faults: baseline-sync-commits netem-delay=%sms-per-direction iptables-drop SyncRep-block-cancel local-only-commit restore-reconnect-catchup resumed-sync\n' "$DELAY_MS"
    printf 'bounded: commits=%s block_hold_ms=%s timeout_s=%s cleanup=processes,iptables,qdisc,netns,veth\n' \
        "$COMMITS" "$BLOCK_HOLD_MS" "$TIMEOUT"
    if [ "$EXPERIMENTAL_NETNS_PARTITION" -eq 1 ]; then
        printf 'experimental_netns_partition=1 (live drill enabled; production_supported=false; automatic_failover=false; automatic_fencing=false)\n'
    else
        printf 'experimental_netns_partition=0 (live requires --experimental-netns-partition)\n'
    fi
    exit 0
fi

# --- Live prerequisite checks (root + privilege drop) ----------------------

if [ "$(id -u)" -ne 0 ]; then
    usage_error "live --experimental-netns-partition requires root (CAP_SYS_ADMIN/CAP_NET_ADMIN) to create network namespaces; run in a privileged disposable container"
fi
PG_RUN_USER=${NETNS_PG_USER:-postgres}
if ! id "$PG_RUN_USER" >/dev/null 2>&1; then
    usage_error "live drill requires a non-root database user '$PG_RUN_USER' (postgres) to drop privileges for postgres processes"
fi
if command -v setpriv >/dev/null 2>&1; then
    DROP_TO_PG=1
    DROP_PREFIX=(setpriv --reuid="$PG_RUN_USER" --regid="$PG_RUN_USER" --init-groups)
else
    usage_error "live drill requires setpriv (util-linux) to drop from root to '$PG_RUN_USER' for postgres processes"
fi
KERNEL_VERSION=$(uname -sr 2>&1 || true)
if ! "$IP_BIN" netns list >/dev/null 2>&1; then
    usage_error "root cannot list network namespaces; kernel lacks netns/CAP_SYS_ADMIN support"
fi
if "$IP_BIN" netns list 2>/dev/null | grep -E "^(${NS_PRIMARY}|${NS_STANDBY})( |$)" >/dev/null; then
    usage_error "stale namespaces already exist: $NS_PRIMARY/$NS_STANDBY"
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
    date +%s%3N
}

elapsed_s() {
    local start_ms=$1
    printf '%s\n' "$(( ($(now_ms) - start_ms) / 1000 ))"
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
emit_latency_json() {
    local file=$1 sorted="$RUN_DIR/.latency-sorted.tmp"
    if [ ! -s "$file" ]; then
        printf '{"commits":0,"min_ms":0,"avg_ms":0,"p50_ms":0,"p95_ms":0,"p99_ms":0,"max_ms":0}'
        return 0
    fi
    sort -n "$file" > "$sorted"
    awk '
        { a[++n] = $1 + 0; sum += $1 + 0 }
        function idx(p) { i = int(p * n + 0.999999); if (i < 1) i = 1; if (i > n) i = n; return i }
        END {
            printf "{\"commits\":%d,\"min_ms\":%.3f,\"avg_ms\":%.3f,\"p50_ms\":%.3f,\"p95_ms\":%.3f,\"p99_ms\":%.3f,\"max_ms\":%.3f}",
                n, a[1], sum / n, a[idx(0.50)], a[idx(0.95)], a[idx(0.99)], a[n]
        }' "$sorted"
    rm -f "$sorted"
}

# shellcheck disable=SC2329
emit_rules_json() {
    local first=1 rule
    # PARTITION_RULES lines are newline separated
    while IFS= read -r rule; do
        [ -z "$rule" ] && continue
        if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
        printf '"%s"' "$(json_escape "$rule")"
    done <<EOF
$PARTITION_RULES
EOF
}

# shellcheck disable=SC2329
write_report_to() {
    local out=$1 now_utc duration error_json steps_json rules_json
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    duration=$(( $(date +%s) - START_EPOCH ))
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json="\"$(json_escape "$ERROR_MESSAGE")\""
    else
        error_json="\"\""
    fi
    steps_json=$(emit_steps_json)
    rules_json=$(emit_rules_json)
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "netns_partition",\n'
        printf '  "status": "%s",\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": "%s",\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": "%s",\n' "$now_utc"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "experimental_netns_partition": true,\n'
        printf '  "production_supported": false,\n'
        printf '  "automatic_failover": false,\n'
        printf '  "automatic_fencing": false,\n'
        printf '  "topology": "single-host Linux network namespaces inside a disposable privileged container (two netns plus veth pair; real kernel tc netem delay and iptables DROP; not multi-host physical network, not HA consensus, no automatic failover or fencing)",\n'
        printf '  "gate": {"flag": "--experimental-netns-partition", "default_exit_code": 3, "live_flag_enabled": true},\n'
        printf '  "feasibility": {"kernel": "%s", "root": true, "dropped_to_user": "%s", "privilege_drop": %s, "netns": %s, "veth": %s, "loopback": %s, "netem": %s, "iptables": %s, "ip_version": "%s", "tc_version": "%s", "iptables_version": "%s"},\n' \
            "$(json_escape "$KERNEL_VERSION")" "$(json_escape "$PG_RUN_USER")" "$(json_bool "$DROP_TO_PG")" \
            "$(json_bool "$FEAS_NETNS")" "$(json_bool "$FEAS_VETH")" "$(json_bool "$FEAS_LOOPBACK")" \
            "$(json_bool "$FEAS_NETEM")" "$(json_bool "$FEAS_IPTABLES")" \
            "$(json_escape "$IP_VERSION")" "$(json_escape "$TC_VERSION")" "$(json_escape "$IPT_VERSION")"
        printf '  "pg_tools_version": "%s",\n' "$(json_escape "$PG_TOOLS_VERSION")"
        printf '  "pgrust_version": "%s",\n' "$(json_escape "$PGRUST_VERSION")"
        printf '  "network": {"primary_namespace": "%s", "standby_namespace": "%s", "primary_veth": "%s", "standby_veth": "%s", "primary_ip": "%s", "standby_ip": "%s", "prefix_len": %s, "veth_pair": %s, "loopback_up": %s},\n' \
            "$(json_escape "$NS_PRIMARY")" "$(json_escape "$NS_STANDBY")" \
            "$(json_escape "$VETH_PRIMARY")" "$(json_escape "$VETH_STANDBY")" \
            "$(json_escape "$PRIMARY_IP")" "$(json_escape "$STANDBY_IP")" "$IP_PREFIX" \
            "$(json_bool "$VETH_CREATED")" "$(json_bool "$FEAS_LOOPBACK")"
        printf '  "netem": {"applied": %s, "removed": %s, "delay_ms": %s, "direction": "bidirectional", "primary_qdisc": "%s", "standby_qdisc": "%s", "primary_packets_sent": %s, "standby_packets_sent": %s},\n' \
            "$(json_bool "$NETEM_APPLIED")" "$(json_bool "$NETEM_REMOVED")" "$DELAY_MS" \
            "$(json_escape "$NETEM_PRIMARY_SHOW")" "$(json_escape "$NETEM_STANDBY_SHOW")" \
            "$NETEM_PRIMARY_PACKETS" "$NETEM_STANDBY_PACKETS"
        printf '  "latency": {"baseline": %s, "delayed": %s, "delay_observed": %s, "delta_avg_ms": %s},\n' \
            "$BASELINE_STATS_JSON" "$DELAYED_STATS_JSON" "$(json_bool "$DELAY_OBSERVED")" "$DELTA_AVG_MS"
        printf '  "baseline": {"rows": "%s", "checksum": "%s", "sync_state": "sync", "sync_priority": 1, "standby_in_recovery": true, "checksum_match": %s, "commits": %s},\n' \
            "$(json_escape "$BASELINE_ROWS")" "$(json_escape "$BASELINE_CHECKSUM")" \
            "$(json_bool "$BASELINE_SYNC_OK")" "$COMMITS"
        printf '  "delayed": {"rows": "%s", "checksum": "%s", "sync_state": "sync", "sync_priority": 1, "checksum_match": %s, "commits": %s},\n' \
            "$(json_escape "$DELAYED_ROWS")" "$(json_escape "$DELAYED_CHECKSUM")" \
            "$(json_bool "$DELAYED_SYNC_OK")" "$COMMITS"
        printf '  "partition": {"method": "iptables DROP between primary and standby netns IPs", "rules": [%s], "applied": %s, "restored": %s, "probe_blocked": %s, "probe_output": "%s", "blocked_wait_event": "%s", "blocked_row": 300, "blocked_wait_ms": %s, "blocked_canceled": %s, "c_cancel_warning": %s, "local_commit_after_cancel": %s, "local_only_rows": "%s", "local_only_commit_while_partitioned": %s, "standby_in_recovery": %s, "no_silent_ack": %s, "old_primary_writable": %s, "walsender_disconnected": %s, "old_walsender_pid": "%s", "new_walsender_pid": "%s"},\n' \
            "$rules_json" "$(json_bool "$IPTABLES_APPLIED")" "$(json_bool "$IPTABLES_REMOVED")" \
            "$(json_bool "$PROBE_BLOCKED")" "$(json_escape "$PROBE_OUTPUT")" \
            "$(json_escape "$BLOCKED_WAIT_EVENT")" "$BLOCKED_WAITED_MS" \
            "$(json_bool "$BLOCKED_CANCELED")" "$(json_bool "$BLOCKED_C_CANCEL_WARNING")" \
            "$(json_bool "$BLOCKED_LOCAL_COMMIT")" "$(json_escape "$LOCAL_ONLY_ROWS")" \
            "$(json_bool "$LOCAL_ONLY_COMMIT_WITHOUT_SYNC")" "$(json_bool "$STANDBY_RECOVERY_PARTITION")" \
            "$(json_bool "$NO_SILENT_ACK")" "$(json_bool "$OLD_PRIMARY_WRITABLE")" \
            "$(json_bool "$WALSENDER_DISCONNECTED")" "$(json_escape "$OLD_WALSENDER_PID")" \
            "$(json_escape "$NEW_WALSENDER_PID")"
        printf '  "recovery": {"network_restored": %s, "iptables_rules_removed": %s, "reconnect_ms": %s, "catch_up_ms": %s, "walsender_reconnected": %s, "acked_rows": "%s", "acked_checksum": "%s", "acked_rows_preserved": %s, "acked_checksum_match": %s, "local_only_rows_replicated": %s, "local_only_checksum": "%s", "local_only_checksum_match": %s, "resumed_sync_rows": "%s", "resumed_sync_checksum": "%s", "resumed_sync_ack": %s, "resumed_sync_checksum_match": %s, "sync_state": "%s", "standby_in_recovery": %s, "final_checksum": "%s", "final_checksum_match": %s, "final_rows_count": %s},\n' \
            "$(json_bool "$NETWORK_RESTORED")" "$(json_bool "$IPTABLES_REMOVED")" \
            "$RECONNECT_MS" "$CATCH_UP_MS" "$(json_bool "$RECONNECT_OK")" \
            "$(json_escape "$ACKED_ROWS")" "$(json_escape "$ACKED_CHECKSUM")" \
            "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$ACKED_CHECKSUM_MATCH")" \
            "$(json_bool "$LOCAL_ONLY_REPLICATED")" "$(json_escape "$LOCAL_ONLY_CHECKSUM")" \
            "$(json_bool "$LOCAL_ONLY_CHECKSUM_MATCH")" \
            "$(json_escape "$RESUMED_SYNC_ROWS")" "$(json_escape "$RESUMED_SYNC_CHECKSUM")" \
            "$(json_bool "$RESUMED_SYNC_ACK")" "$(json_bool "$RESUMED_SYNC_CHECKSUM_MATCH")" \
            "$(json_escape "$RECOVERY_SYNC_STATE")" "$(json_bool "$RECOVERY_STANDBY_RECOVERY")" \
            "$(json_escape "$FINAL_CHECKSUM")" "$(json_bool "$FINAL_CHECKSUM_MATCH")" \
            "$FINAL_ROWS_COUNT"
        printf '  "steps": [%s],\n' "$steps_json"
        printf '  "cleanup": {"performed": %s, "processes_stopped": %s, "netns_removed": %s, "veth_removed": %s, "qdisc_removed": %s, "iptables_removed": %s}\n' \
            "$(json_bool "$CLEANUP_PERFORMED")" "$(json_bool "$PROCESSES_STOPPED")" \
            "$(json_bool "$NETNS_REMOVED")" "$(json_bool "$VETH_REMOVED")" \
            "$(json_bool "$NETEM_REMOVED")" "$(json_bool "$IPTABLES_REMOVED")"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-netns-partition-report.XXXXXX") || {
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
netns_exists() {
    "$IP_BIN" netns list 2>/dev/null | grep -E "^$1( |$)" >/dev/null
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
        CLEANUP_PERFORMED=1
        if [ -n "$PENDING_CLIENT_PID" ]; then
            kill "$PENDING_CLIENT_PID" 2>/dev/null || true
            wait "$PENDING_CLIENT_PID" 2>/dev/null || true
            PENDING_CLIENT_PID=""
        fi
        if [ -n "$PRIMARY_DATA" ]; then term_tree "$PRIMARY_DATA" 2>/dev/null || true; fi
        if [ -n "$STANDBY_DATA" ]; then term_tree "$STANDBY_DATA" 2>/dev/null || true; fi
        for pid in "$PRIMARY_PID" "$STANDBY_PID"; do
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill -TERM "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            fi
        done
        PRIMARY_PID=""
        STANDBY_PID=""
        sleep 0.3
        if [ -n "$PRIMARY_DATA" ]; then kill_tree "$PRIMARY_DATA" 2>/dev/null || true; fi
        if [ -n "$STANDBY_DATA" ]; then kill_tree "$STANDBY_DATA" 2>/dev/null || true; fi

        if [ "$IPTABLES_APPLIED" -eq 1 ] && netns_exists "$NS_PRIMARY"; then
            "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -D INPUT -s "$STANDBY_IP" -j DROP >/dev/null 2>&1 || true
            "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -D OUTPUT -d "$STANDBY_IP" -j DROP >/dev/null 2>&1 || true
            if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -S 2>/dev/null | grep -- '-j DROP' >/dev/null; then
                IPTABLES_REMOVED=1
            fi
        elif [ "$IPTABLES_APPLIED" -eq 1 ]; then
            IPTABLES_REMOVED=1
        fi
        if [ "$NETEM_APPLIED" -eq 1 ] && netns_exists "$NS_PRIMARY"; then
            "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc del dev "$VETH_PRIMARY" root >/dev/null 2>&1 || true
        fi
        if [ "$NETEM_APPLIED" -eq 1 ] && netns_exists "$NS_STANDBY"; then
            "$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc del dev "$VETH_STANDBY" root >/dev/null 2>&1 || true
        fi
        if [ "$NETEM_APPLIED" -eq 1 ]; then
            if ! netns_exists "$NS_PRIMARY" || ! "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc show dev "$VETH_PRIMARY" 2>/dev/null | grep netem >/dev/null; then
                if ! netns_exists "$NS_STANDBY" || ! "$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc show dev "$VETH_STANDBY" 2>/dev/null | grep netem >/dev/null; then
                    NETEM_REMOVED=1
                fi
            fi
        fi
        if netns_exists "$NS_PRIMARY"; then
            "$IP_BIN" netns del "$NS_PRIMARY" >/dev/null 2>&1 || true
        fi
        if netns_exists "$NS_STANDBY"; then
            "$IP_BIN" netns del "$NS_STANDBY" >/dev/null 2>&1 || true
        fi
        if [ "$NS_CREATED" -eq 1 ]; then
            if ! netns_exists "$NS_PRIMARY" && ! netns_exists "$NS_STANDBY"; then
                NETNS_REMOVED=1
            fi
        fi
        if [ "$VETH_CREATED" -eq 1 ]; then
            if ! "$IP_BIN" link show dev "$VETH_PRIMARY" >/dev/null 2>&1 && \
               ! "$IP_BIN" link show dev "$VETH_STANDBY" >/dev/null 2>&1; then
                VETH_REMOVED=1
            fi
        fi
        if [ -n "$PRIMARY_DATA" ] && [ -n "$STANDBY_DATA" ]; then
            if [ -z "$(pids_of "$PRIMARY_DATA")" ] && [ -z "$(pids_of "$STANDBY_DATA")" ]; then
                PROCESSES_STOPPED=1
            fi
        fi
        if [ "$(id -u)" -ne 0 ] && [ "$NS_CREATED" -eq 0 ]; then
            PROCESSES_STOPPED=1
            NETNS_REMOVED=1
            VETH_REMOVED=1
        fi
        if [ "$FINAL_STATUS" = "PASS" ]; then
            if [ "$NETNS_REMOVED" -ne 1 ] || [ "$VETH_REMOVED" -ne 1 ] || \
               [ "$PROCESSES_STOPPED" -ne 1 ] || [ "$IPTABLES_REMOVED" -ne 1 ] || \
               [ "$NETEM_REMOVED" -ne 1 ]; then
                FINAL_STATUS="FAIL"
                FINAL_EXIT=1
                ERROR_MESSAGE="cleanup incomplete: processes_stopped=$PROCESSES_STOPPED netns_removed=$NETNS_REMOVED veth_removed=$VETH_REMOVED qdisc_removed=$NETEM_REMOVED iptables_removed=$IPTABLES_REMOVED"
            fi
        fi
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

# --- Process / server / psql helpers ---------------------------------------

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

# shellcheck disable=SC2329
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
    for p in $(pids_of "$d"); do
        kill -INT "$p" 2>/dev/null || true
    done
    sleep 0.5
    for p in $(pids_of "$d"); do
        kill -TERM "$p" 2>/dev/null || true
    done
    sleep 0.5
    kill_tree "$d"
}

as_pg() {
    if [ "$DROP_TO_PG" -eq 1 ]; then
        "${DROP_PREFIX[@]}" "$@"
    else
        "$@"
    fi
}

netns_as_pg() {
    local ns=$1
    shift
    if [ "$DROP_TO_PG" -eq 1 ]; then
        "$IP_BIN" netns exec "$ns" "${DROP_PREFIX[@]}" "$@"
    else
        "$IP_BIN" netns exec "$ns" "$@"
    fi
}

local_sql_port() {
    local port=$1
    shift
    env PGCONNECT_TIMEOUT=5 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$port" \
        -U postgres -d postgres -At "$@"
}

p_sql() {
    local_sql_port "$PRIMARY_PORT" "$@"
}

s_sql() {
    local_sql_port "$STANDBY_PORT" "$@"
}

primary_tcp_psql() {
    netns_as_pg "$NS_PRIMARY" env PGCONNECT_TIMEOUT=5 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 \
        -h "$PRIMARY_IP" -p "$PRIMARY_PORT" -U postgres -d postgres -At "$@"
}

standby_tcp_probe() {
    netns_as_pg "$NS_STANDBY" env PGCONNECT_TIMEOUT=1 "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 \
        -h "$PRIMARY_IP" -p "$PRIMARY_PORT" -U postgres -d postgres -At -c "SELECT 1"
}

wait_ready_socket() {
    local port=$1
    local desc=$2
    local log=$3
    local data=$4
    local end=$(( $(date +%s) + TIMEOUT ))
    while :; do
        if local_sql_port "$port" -c "SELECT 1" >/dev/null 2>&1; then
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

wait_sql_eq() {
    local desc=$1
    local timeout=$2
    local port=$3
    local sql=$4
    local expected=$5
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(local_sql_port "$port" -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_sql_eq_value() {
    local desc=$1
    local timeout=$2
    local port=$3
    local sql=$4
    local expected=$5
    local out=$6
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(local_sql_port "$port" -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            printf '%s\n' "$v" >"$out" 2>/dev/null || true
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

start_netns_pgrust() {
    local ns=$1
    local data=$2
    local log=$3
    local port=$4
    local conninfo=${5:-}
    local listen=$6
    local args=(-D "$data" -k "$SOCKET_DIR" -p "$port" -c "listen_addresses=$listen" \
        -c io_method=sync -c max_stack_depth=60000)
    if [ -n "$conninfo" ]; then
        args+=(-c "primary_conninfo=$conninfo")
    fi
    (
        cd "$RUN_DIR"
        exec "$IP_BIN" netns exec "$ns" "${DROP_PREFIX[@]}" "$PGRUST_POSTGRES" "${args[@]}"
    ) >>"$log" 2>&1 &
    if [ "$ns" = "$NS_PRIMARY" ]; then
        PRIMARY_PID=$!
    else
        STANDBY_PID=$!
    fi
}

run_primary_psql_file() {
    local sql_file=$1
    local out_file=$2
    netns_as_pg "$NS_PRIMARY" env PGCONNECT_TIMEOUT=5 "$PG_PSQL" -X -w -q -At \
        -v ON_ERROR_STOP=1 -h "$PRIMARY_IP" -p "$PRIMARY_PORT" -U postgres -d postgres \
        -f "$sql_file" >"$out_file" 2>&1
}

gen_commit_sql() {
    local file=$1 start_id=$2 count=$3 prefix=$4
    local i=0 id
    printf '\\timing on\n' >"$file"
    while [ "$i" -lt "$count" ]; do
        id=$((start_id + i))
        printf "INSERT INTO netns_drill_items VALUES (%s, '%s_%s');\n" "$id" "$prefix" "$id" >>"$file"
        i=$((i + 1))
    done
}

rows_range() {
    local start=$1 count=$2 i last out=""
    last=$((start + count - 1))
    i=$start
    while [ "$i" -le "$last" ]; do
        if [ -z "$out" ]; then out=$i; else out="$out,$i"; fi
        i=$((i + 1))
    done
    printf '%s\n' "$out"
}

checksum_sql_for_ids() {
    local ids=$1
    printf "SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM netns_drill_items WHERE id IN (%s)" "$ids"
}

# --- Live drill ------------------------------------------------------------

START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_DIR=$(mktemp -d "$WORK_DIR/netns-partition-drill.XXXXXX") || die "cannot create disposable run dir under $WORK_DIR"
REPORT_ENABLED=1
PRIMARY_DATA="$RUN_DIR/primary"
STANDBY_DATA="$RUN_DIR/standby"
SOCKET_DIR="$RUN_DIR/sock"
LOG_DIR="$RUN_DIR/logs"
PRIMARY_LOG="$LOG_DIR/primary.log"
STANDBY_LOG="$LOG_DIR/standby.log"
STEPS_FILE="$RUN_DIR/steps.tsv"
BASELINE_LAT_FILE="$RUN_DIR/latency-baseline.tsv"
DELAYED_LAT_FILE="$RUN_DIR/latency-delayed.tsv"
: > "$STEPS_FILE"
mkdir -p "$PRIMARY_DATA" "$STANDBY_DATA" "$SOCKET_DIR" "$LOG_DIR"
chown -R "$PG_RUN_USER:$PG_RUN_USER" "$RUN_DIR"
chmod 0777 "$SOCKET_DIR"

export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
ulimit -s 65520 2>/dev/null || true

info "network_partition_drill: $KERNEL_VERSION; $PGRUST_VERSION / $PGRUST_INITDB_VERSION / $PG_TOOLS_VERSION"
info "tools: $IP_VERSION; $TC_VERSION; $IPT_VERSION"
info "topology: single-host Linux network namespaces $NS_PRIMARY <-> $NS_STANDBY veth $VETH_PRIMARY/$VETH_STANDBY ($PRIMARY_IP/$STANDBY_IP); production_supported=false; automatic_failover=false; automatic_fencing=false"

# --- Step 1: feasibility probes + namespaces/veth --------------------------

t0=$(now_ms)
"$IP_BIN" netns add "$NS_PRIMARY" >"$LOG_DIR/netns-primary.log" 2>&1 || {
    cat "$LOG_DIR/netns-primary.log" >&2 || true
    die "ip netns add $NS_PRIMARY failed (requires CAP_SYS_ADMIN; privileged container?)"
}
NS_CREATED=1
"$IP_BIN" netns add "$NS_STANDBY" >"$LOG_DIR/netns-standby.log" 2>&1 || {
    cat "$LOG_DIR/netns-standby.log" >&2 || true
    die "ip netns add $NS_STANDBY failed"
}
FEAS_NETNS=1
if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IP_BIN" link set lo up >/dev/null 2>&1 || \
   ! "$IP_BIN" netns exec "$NS_STANDBY" "$IP_BIN" link set lo up >/dev/null 2>&1; then
    die "failed to bring loopback up in network namespaces"
fi
if "$IP_BIN" netns exec "$NS_PRIMARY" "$IP_BIN" addr show lo 2>/dev/null | grep '127.0.0.1/8' >/dev/null; then
    FEAS_LOOPBACK=1
else
    die "loopback in $NS_PRIMARY lacks 127.0.0.1/8"
fi

"$IP_BIN" link add "$VETH_PRIMARY" type veth peer name "$VETH_STANDBY" >"$LOG_DIR/veth-add.log" 2>&1 || {
    cat "$LOG_DIR/veth-add.log" >&2 || true
    die "ip link add veth pair failed"
}
"$IP_BIN" link set "$VETH_PRIMARY" netns "$NS_PRIMARY" >/dev/null 2>&1 || die "failed to move $VETH_PRIMARY into $NS_PRIMARY"
"$IP_BIN" link set "$VETH_STANDBY" netns "$NS_STANDBY" >/dev/null 2>&1 || die "failed to move $VETH_STANDBY into $NS_STANDBY"
VETH_CREATED=1
"$IP_BIN" -n "$NS_PRIMARY" addr add "$PRIMARY_IP/$IP_PREFIX" dev "$VETH_PRIMARY" >/dev/null 2>&1 || die "failed to assign $PRIMARY_IP/$IP_PREFIX"
"$IP_BIN" -n "$NS_STANDBY" addr add "$STANDBY_IP/$IP_PREFIX" dev "$VETH_STANDBY" >/dev/null 2>&1 || die "failed to assign $STANDBY_IP/$IP_PREFIX"
"$IP_BIN" -n "$NS_PRIMARY" link set "$VETH_PRIMARY" up >/dev/null 2>&1 || die "failed to bring $VETH_PRIMARY up"
"$IP_BIN" -n "$NS_STANDBY" link set "$VETH_STANDBY" up >/dev/null 2>&1 || die "failed to bring $VETH_STANDBY up"
if "$IP_BIN" -n "$NS_PRIMARY" link show dev "$VETH_PRIMARY" 2>/dev/null | grep 'state UP' >/dev/null && \
   "$IP_BIN" -n "$NS_STANDBY" link show dev "$VETH_STANDBY" 2>/dev/null | grep 'state UP' >/dev/null; then
    FEAS_VETH=1
else
    die "veth endpoints are not UP across namespaces"
fi
"$IP_BIN" netns exec "$NS_PRIMARY" "$IP_BIN" addr show >"$LOG_DIR/netns-primary-addr.log" 2>&1 || true
"$IP_BIN" netns exec "$NS_STANDBY" "$IP_BIN" addr show >"$LOG_DIR/netns-standby-addr.log" 2>&1 || true

# netem feasibility probe on primary veth (add 1ms delay, verify, delete)
if "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc add dev "$VETH_PRIMARY" root netem delay 1ms >"$LOG_DIR/netem-probe.log" 2>&1; then
    if "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc show dev "$VETH_PRIMARY" 2>/dev/null | grep 'netem' >/dev/null; then
        FEAS_NETEM=1
    fi
    "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc del dev "$VETH_PRIMARY" root >/dev/null 2>&1 || true
else
    cat "$LOG_DIR/netem-probe.log" >&2 || true
    die "tc netem probe failed on $VETH_PRIMARY (sch_netem unavailable?)"
fi
if [ "$FEAS_NETEM" -ne 1 ]; then
    die "tc netem qdisc did not appear after probe"
fi

# iptables feasibility probe (drop unused dport 1 briefly, verify, delete)
if "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -A OUTPUT -d "$STANDBY_IP" -p tcp --dport 1 -j DROP >"$LOG_DIR/iptables-probe.log" 2>&1; then
    if "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -S 2>/dev/null | grep -- '-j DROP' >/dev/null; then
        FEAS_IPTABLES=1
    fi
    "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -D OUTPUT -d "$STANDBY_IP" -p tcp --dport 1 -j DROP >/dev/null 2>&1 || true
else
    cat "$LOG_DIR/iptables-probe.log" >&2 || true
    die "iptables probe failed in $NS_PRIMARY"
fi
if [ "$FEAS_IPTABLES" -ne 1 ]; then
    die "iptables probe rule did not appear"
fi
record_step "feasibility_probe" "PASS" "kernel=$KERNEL_VERSION; netns add + loopback=UP; veth $VETH_PRIMARY<->$VETH_STANDBY UP ($PRIMARY_IP/$STANDBY_IP); tc netem delay probe OK; iptables DROP probe OK; privileges root -> postgres user drop for DB processes" "$(elapsed_s "$t0")"

# --- Step 2: baseline pgrust primary + sync standby over real veth ---------

t0=$(now_ms)
if ! as_pg "$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
    -U postgres -A trust --data-checksums >"$LOG_DIR/primary-initdb.log" 2>&1; then
    tail -n 40 "$LOG_DIR/primary-initdb.log" >&2 || true
    die "pgrust initdb failed (see $LOG_DIR/primary-initdb.log)"
fi
cat >> "$PRIMARY_DATA/postgresql.conf" <<EOF
listen_addresses = '$PRIMARY_IP,127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCKET_DIR'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
hot_standby = on
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
wal_sender_timeout = ${WAL_TIMEOUT_S}s
wal_receiver_timeout = ${WAL_TIMEOUT_S}s
log_min_messages = info
EOF
cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
host all all 10.200.1.0/24 trust
host replication all 10.200.1.0/24 trust
EOF
chown -R "$PG_RUN_USER:$PG_RUN_USER" "$PRIMARY_DATA"
start_netns_pgrust "$NS_PRIMARY" "$PRIMARY_DATA" "$PRIMARY_LOG" "$PRIMARY_PORT" "" "$PRIMARY_IP,127.0.0.1"
wait_ready_socket "$PRIMARY_PORT" "pgrust primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
p_sql -c "CREATE TABLE netns_drill_items (id int PRIMARY KEY, note text); INSERT INTO netns_drill_items VALUES (0, 'seed');" >/dev/null \
    || die "failed to seed primary table"
p_sql -c "ALTER SYSTEM SET synchronous_standby_names = 's1';" >/dev/null \
    || die "failed to configure synchronous_standby_names=s1"
p_sql -c "SELECT pg_reload_conf();" >/dev/null || die "failed to reload synchronous_standby_names=s1"
if [ "$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)" != "s1" ]; then
    die "primary synchronous_standby_names was not set to s1"
fi

if ! netns_as_pg "$NS_STANDBY" "$PG_BASEBACKUP" -h "$PRIMARY_IP" -p "$PRIMARY_PORT" -U postgres \
    -D "$STANDBY_DATA" -X stream -c fast -w >"$LOG_DIR/standby-basebackup.log" 2>&1; then
    tail -n 40 "$LOG_DIR/standby-basebackup.log" >&2 || true
    die "pg_basebackup for standby over veth failed"
fi
if ! as_pg "$PG_VERIFYBACKUP" "$STANDBY_DATA" >"$LOG_DIR/standby-verifybackup.log" 2>&1; then
    tail -n 40 "$LOG_DIR/standby-verifybackup.log" >&2 || true
    die "pg_verifybackup for standby failed"
fi
cat > "$STANDBY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
host all all 10.200.1.0/24 trust
host replication all 10.200.1.0/24 trust
EOF
cat >> "$STANDBY_DATA/postgresql.conf" <<EOF
listen_addresses = '$STANDBY_IP,127.0.0.1'
port = $STANDBY_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
wal_sender_timeout = ${WAL_TIMEOUT_S}s
wal_receiver_timeout = ${WAL_TIMEOUT_S}s
log_min_messages = info
EOF
: > "$STANDBY_DATA/standby.signal"
chown -R "$PG_RUN_USER:$PG_RUN_USER" "$STANDBY_DATA"
STANDBY_CONNINFO="host=$PRIMARY_IP port=$PRIMARY_PORT user=postgres application_name=s1 connect_timeout=5"
start_netns_pgrust "$NS_STANDBY" "$STANDBY_DATA" "$STANDBY_LOG" "$STANDBY_PORT" "$STANDBY_CONNINFO" "$STANDBY_IP,127.0.0.1"
wait_ready_socket "$STANDBY_PORT" "pgrust standby s1" "$STANDBY_LOG" "$STANDBY_DATA"
if [ "$(s_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby s1 is not in recovery"
fi
wait_sql_eq "standby s1 streaming sync over veth" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync')" "1"
wait_sql_eq "standby s1 walreceiver active" "$TIMEOUT" "$STANDBY_PORT" \
    "SELECT count(*) FROM pg_stat_wal_receiver" "1"

BASELINE_ROWS=$(rows_range 100 "$COMMITS")
gen_commit_sql "$RUN_DIR/baseline.sql" 100 "$COMMITS" "baseline"
if ! run_primary_psql_file "$RUN_DIR/baseline.sql" "$LOG_DIR/baseline-commits.log"; then
    tail -n 40 "$LOG_DIR/baseline-commits.log" >&2 || true
    die "baseline synchronous commits failed"
fi
awk '/^Time:/ { print $(NF-1) }' "$LOG_DIR/baseline-commits.log" > "$BASELINE_LAT_FILE"
if [ "$(wc -l < "$BASELINE_LAT_FILE" | tr -d ' ')" -ne "$COMMITS" ]; then
    cat "$LOG_DIR/baseline-commits.log" >&2 || true
    die "baseline latency samples mismatch (got $(wc -l < "$BASELINE_LAT_FILE" | tr -d ' '), expected $COMMITS)"
fi
BASELINE_STATS_JSON=$(emit_latency_json "$BASELINE_LAT_FILE")
BASELINE_AVG=$(printf '%s\n' "$BASELINE_STATS_JSON" | sed -n 's/.*"avg_ms":\([0-9.][0-9.]*\).*/\1/p')
BASELINE_CHECKSUM_SQL=$(checksum_sql_for_ids "$BASELINE_ROWS")
BASELINE_CHECKSUM=$(p_sql -c "$BASELINE_CHECKSUM_SQL" 2>/dev/null || true)
wait_sql_eq_value "baseline rows on standby s1" "$TIMEOUT" "$STANDBY_PORT" "$BASELINE_CHECKSUM_SQL" "$BASELINE_CHECKSUM" "$RUN_DIR/baseline-standby-checksum.txt"
standby_baseline=$(s_sql -c "$BASELINE_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$BASELINE_CHECKSUM" ] || [ "$BASELINE_CHECKSUM" != "$standby_baseline" ]; then
    die "baseline checksum mismatch primary='$BASELINE_CHECKSUM' standby='$standby_baseline'"
fi
wait_sql_eq "baseline sync state" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync')" "1"
BASELINE_SYNC_OK=1
record_step "baseline_veth_sync" "PASS" "$COMMITS sync commits acked over real veth; rows=[$BASELINE_ROWS] checksum=$BASELINE_CHECKSUM matched on primary+standby; sync_state=sync; latency=$BASELINE_STATS_JSON" "$(elapsed_s "$t0")"

# --- Step 3: tc netem delay on both veth directions ------------------------

t0=$(now_ms)
if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc add dev "$VETH_PRIMARY" root netem delay "${DELAY_MS}ms" >"$LOG_DIR/netem-add-primary.log" 2>&1; then
    cat "$LOG_DIR/netem-add-primary.log" >&2 || true
    die "tc netem delay add failed on primary veth"
fi
if ! "$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc add dev "$VETH_STANDBY" root netem delay "${DELAY_MS}ms" >"$LOG_DIR/netem-add-standby.log" 2>&1; then
    cat "$LOG_DIR/netem-add-standby.log" >&2 || true
    die "tc netem delay add failed on standby veth"
fi
NETEM_APPLIED=1
NETEM_PRIMARY_SHOW=$("$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc show dev "$VETH_PRIMARY" 2>&1 || true)
NETEM_STANDBY_SHOW=$("$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc show dev "$VETH_STANDBY" 2>&1 || true)
if ! grep "delay ${DELAY_MS}ms" <<< "$NETEM_PRIMARY_SHOW" >/dev/null || \
   ! grep "delay ${DELAY_MS}ms" <<< "$NETEM_STANDBY_SHOW" >/dev/null; then
    die "netem qdisc not active as expected: primary='$NETEM_PRIMARY_SHOW' standby='$NETEM_STANDBY_SHOW'"
fi
DELAYED_ROWS=$(rows_range 200 "$COMMITS")
gen_commit_sql "$RUN_DIR/delayed.sql" 200 "$COMMITS" "delayed"
if ! run_primary_psql_file "$RUN_DIR/delayed.sql" "$LOG_DIR/delayed-commits.log"; then
    tail -n 40 "$LOG_DIR/delayed-commits.log" >&2 || true
    die "netem-delayed synchronous commits failed"
fi
awk '/^Time:/ { print $(NF-1) }' "$LOG_DIR/delayed-commits.log" > "$DELAYED_LAT_FILE"
if [ "$(wc -l < "$DELAYED_LAT_FILE" | tr -d ' ')" -ne "$COMMITS" ]; then
    cat "$LOG_DIR/delayed-commits.log" >&2 || true
    die "delayed latency samples mismatch (got $(wc -l < "$DELAYED_LAT_FILE" | tr -d ' '), expected $COMMITS)"
fi
DELAYED_STATS_JSON=$(emit_latency_json "$DELAYED_LAT_FILE")
DELAYED_AVG=$(printf '%s\n' "$DELAYED_STATS_JSON" | sed -n 's/.*"avg_ms":\([0-9.][0-9.]*\).*/\1/p')
DELTA_AVG_MS=$(awk -v b="$BASELINE_AVG" -v d="$DELAYED_AVG" 'BEGIN { printf "%.3f", d - b }')
if awk -v delta="$DELTA_AVG_MS" -v delay="$DELAY_MS" 'BEGIN { exit !(delta >= delay * 0.8) }'; then
    DELAY_OBSERVED=1
fi
DELAYED_CHECKSUM_SQL=$(checksum_sql_for_ids "$DELAYED_ROWS")
DELAYED_CHECKSUM=$(p_sql -c "$DELAYED_CHECKSUM_SQL" 2>/dev/null || true)
wait_sql_eq_value "delayed rows on standby s1" "$TIMEOUT" "$STANDBY_PORT" "$DELAYED_CHECKSUM_SQL" "$DELAYED_CHECKSUM" "$RUN_DIR/delayed-standby-checksum.txt"
standby_delayed=$(s_sql -c "$DELAYED_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$DELAYED_CHECKSUM" ] || [ "$DELAYED_CHECKSUM" != "$standby_delayed" ]; then
    die "delayed checksum mismatch primary='$DELAYED_CHECKSUM' standby='$standby_delayed'"
fi
wait_sql_eq "delayed sync state" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync')" "1"
if [ "$DELAY_OBSERVED" -ne 1 ]; then
    die "netem delay not observed in sync commit latency (baseline avg=${BASELINE_AVG}ms delayed avg=${DELAYED_AVG}ms delay=${DELAY_MS}ms)"
fi
NETEM_PRIMARY_SHOW=$("$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" -s qdisc show dev "$VETH_PRIMARY" 2>&1 || true)
NETEM_STANDBY_SHOW=$("$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" -s qdisc show dev "$VETH_STANDBY" 2>&1 || true)
NETEM_PRIMARY_PACKETS=$(printf '%s\n' "$NETEM_PRIMARY_SHOW" | sed -n 's/.*Sent [0-9]* bytes \([0-9]*\) pkt.*/\1/p' | head -n 1)
NETEM_STANDBY_PACKETS=$(printf '%s\n' "$NETEM_STANDBY_SHOW" | sed -n 's/.*Sent [0-9]* bytes \([0-9]*\) pkt.*/\1/p' | head -n 1)
case "$NETEM_PRIMARY_PACKETS" in ''|*[!0-9]*) NETEM_PRIMARY_PACKETS=0 ;; esac
case "$NETEM_STANDBY_PACKETS" in ''|*[!0-9]*) NETEM_STANDBY_PACKETS=0 ;; esac
if [ "$NETEM_PRIMARY_PACKETS" -le 0 ] || [ "$NETEM_STANDBY_PACKETS" -le 0 ]; then
    die "netem qdisc stats show no sent packets (primary=$NETEM_PRIMARY_PACKETS standby=$NETEM_STANDBY_PACKETS)"
fi
if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc del dev "$VETH_PRIMARY" root >"$LOG_DIR/netem-del-primary.log" 2>&1 || \
   ! "$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc del dev "$VETH_STANDBY" root >"$LOG_DIR/netem-del-standby.log" 2>&1; then
    cat "$LOG_DIR/netem-del-primary.log" >&2 || true
    cat "$LOG_DIR/netem-del-standby.log" >&2 || true
    die "failed to remove netem qdisc"
fi
if "$IP_BIN" netns exec "$NS_PRIMARY" "$TC_BIN" qdisc show dev "$VETH_PRIMARY" 2>/dev/null | grep netem >/dev/null || \
   "$IP_BIN" netns exec "$NS_STANDBY" "$TC_BIN" qdisc show dev "$VETH_STANDBY" 2>/dev/null | grep netem >/dev/null; then
    die "netem qdisc still present after delete"
fi
NETEM_REMOVED=1
DELAYED_SYNC_OK=1
record_step "netem_delay_sync" "PASS" "tc netem delay ${DELAY_MS}ms per direction on both veth ends; $COMMITS sync commits acked; rows=[$DELAYED_ROWS] checksum=$DELAYED_CHECKSUM matched; qdisc packets sent primary=$NETEM_PRIMARY_PACKETS standby=$NETEM_STANDBY_PACKETS; latency baseline=$BASELINE_STATS_JSON delayed=$DELAYED_STATS_JSON delta_avg=${DELTA_AVG_MS}ms; qdisc removed" "$(elapsed_s "$t0")"

# --- Step 4: iptables DROP real kernel partition ---------------------------

t0=$(now_ms)
OLD_WALSENDER_PID=$(p_sql -c "SELECT pid FROM pg_stat_replication WHERE application_name = 's1' LIMIT 1" 2>/dev/null || true)
if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -A INPUT -s "$STANDBY_IP" -j DROP >"$LOG_DIR/iptables-partition.log" 2>&1 || \
   ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -A OUTPUT -d "$STANDBY_IP" -j DROP >>"$LOG_DIR/iptables-partition.log" 2>&1; then
    cat "$LOG_DIR/iptables-partition.log" >&2 || true
    die "failed to apply iptables partition DROP rules"
fi
IPTABLES_APPLIED=1
PARTITION_RULES=$("$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -S 2>&1 || true)
if ! grep -E -- "-A INPUT -s ${STANDBY_IP}(/32)? .*-j DROP" <<< "$PARTITION_RULES" >/dev/null || \
   ! grep -E -- "-A OUTPUT -d ${STANDBY_IP}(/32)? .*-j DROP" <<< "$PARTITION_RULES" >/dev/null; then
    die "iptables partition rules not found: $PARTITION_RULES"
fi

# Probe that standby->primary TCP is actually blocked by kernel netfilter.
set +e
PROBE_OUTPUT=$(standby_tcp_probe 2>&1)
probe_rc=$?
set -e
PROBE_OUTPUT=$(printf '%s' "$PROBE_OUTPUT" | tr '\n\t' '  ')
if [ "$probe_rc" -ne 0 ]; then
    PROBE_BLOCKED=1
else
    die "partition probe unexpectedly connected from standby to primary during iptables DROP"
fi

BLOCKED_SYNC_OUT="$RUN_DIR/blocked_sync.out"
primary_tcp_psql -c "SET synchronous_commit=on; INSERT INTO netns_drill_items VALUES (300, 'partition_local_only');" \
    >"$BLOCKED_SYNC_OUT" 2>&1 &
PENDING_CLIENT_PID=$!
start_wait_ms=$(now_ms)
blocked_seen=0
deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
    if ! kill -0 "$PENDING_CLIENT_PID" 2>/dev/null; then
        wait "$PENDING_CLIENT_PID" 2>/dev/null || true
        PENDING_CLIENT_PID=""
        die "synchronous commit row 300 unexpectedly completed during iptables partition (silent ack risk?)"
    fi
    wait_ev=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%partition_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$wait_ev" = "SyncRep" ]; then
        blocked_seen=1
        break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        break
    fi
    sleep 0.1
done
if [ "$blocked_seen" -ne 1 ]; then
    die "partitioned sync commit did not reach wait_event SyncRep within ${TIMEOUT}s (last='$wait_ev')"
fi
BLOCKED_WAIT_EVENT="SyncRep"
# Hold the SyncRep wait for a bounded interval to prove it blocks, then cancel.
hold_end_ms=$(( start_wait_ms + BLOCK_HOLD_MS ))
now=$(now_ms)
if [ "$now" -lt "$hold_end_ms" ]; then
    sleep "$(awk -v a="$hold_end_ms" -v b="$now" 'BEGIN { printf "%.3f", (a - b) / 1000 }')"
fi
if ! kill -0 "$PENDING_CLIENT_PID" 2>/dev/null; then
    wait "$PENDING_CLIENT_PID" 2>/dev/null || true
    PENDING_CLIENT_PID=""
    die "synchronous commit row 300 completed during SyncRep hold (silent ack)"
fi
BLOCKED_PID=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%partition_local_only%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$BLOCKED_PID" ]; then
    die "could not find partitioned sync waiter backend pid"
fi
p_sql -c "SELECT pg_cancel_backend($BLOCKED_PID)" >/dev/null 2>&1 || die "pg_cancel_backend on partitioned sync waiter failed"
wait_client_complete() {
    local desc=$1 timeout=$2 pid=$PENDING_CLIENT_PID end=$(( $(date +%s) + $2 )) rc=0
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
wait_client_complete "canceled partitioned sync commit" "$TIMEOUT"
BLOCKED_WAITED_MS=$(( $(now_ms) - start_wait_ms ))
if ! grep -q "canceling wait for synchronous replication due to user request" "$BLOCKED_SYNC_OUT"; then
    die "canceled sync commit missing C SyncRep warning: $(cat "$BLOCKED_SYNC_OUT")"
fi
BLOCKED_C_CANCEL_WARNING=1
BLOCKED_CANCELED=1
if [ "$(p_sql -c "SELECT count(*) FROM netns_drill_items WHERE id = 300" 2>/dev/null || true)" != "1" ]; then
    die "canceled sync row 300 was not committed locally per C SyncRep cancel semantics"
fi
BLOCKED_LOCAL_COMMIT=1
if [ "$(s_sql -c "SELECT count(*) FROM netns_drill_items WHERE id = 300" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 300 unexpectedly present on standby during partition"
fi

#define local-only commit while partitioned
if ! primary_tcp_psql -c "SET synchronous_commit=local; INSERT INTO netns_drill_items VALUES (301, 'partition_local_only');" >"$LOG_DIR/local-only-commit.log" 2>&1; then
    cat "$LOG_DIR/local-only-commit.log" >&2 || true
    die "local-only commit row 301 failed during partition"
fi
if [ "$(p_sql -c "SELECT count(*) FROM netns_drill_items WHERE id = 301" 2>/dev/null || true)" != "1" ]; then
    die "local-only row 301 missing on primary"
fi
if [ "$(s_sql -c "SELECT count(*) FROM netns_drill_items WHERE id = 301" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 301 unexpectedly present on standby during partition"
fi
LOCAL_ONLY_COMMIT_WITHOUT_SYNC=1
OLD_PRIMARY_WRITABLE=1
if [ "$(s_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby unexpectedly left recovery during partition"
fi
STANDBY_RECOVERY_PARTITION=1

# Wait for wal_sender_timeout to drop the partitioned walsender connection.
wait_sql_eq "partitioned walsender timeout/disconnect" "$((TIMEOUT + WAL_TIMEOUT_S))" "$PRIMARY_PORT" \
    "SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1'" "0"
WALSENDER_DISCONNECTED=1
NO_SILENT_ACK=1
record_step "iptables_partition_sync_block" "PASS" "iptables DROP rules in $NS_PRIMARY blocked standby TCP (probe exit=$probe_rc); sync commit row 300 blocked on SyncRep ${BLOCKED_WAITED_MS}ms, canceled with pg_cancel_backend and C warning, then committed locally per C SyncRep cancel semantics (no silent sync ack); local-only row 301 committed via synchronous_commit=local; standby stayed in recovery; walsender pid $OLD_WALSENDER_PID disconnected after wal_sender_timeout" "$(elapsed_s "$t0")"

# --- Step 5: restore network, reconnect, catch-up, resumed sync ------------

t0=$(now_ms)
if ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -D INPUT -s "$STANDBY_IP" -j DROP >"$LOG_DIR/iptables-restore.log" 2>&1 || \
   ! "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -D OUTPUT -d "$STANDBY_IP" -j DROP >>"$LOG_DIR/iptables-restore.log" 2>&1; then
    cat "$LOG_DIR/iptables-restore.log" >&2 || true
    die "failed to remove iptables partition DROP rules"
fi
if "$IP_BIN" netns exec "$NS_PRIMARY" "$IPT_BIN" -S 2>/dev/null | grep -E -- "-A INPUT -s ${STANDBY_IP}|-A OUTPUT -d ${STANDBY_IP}" >/dev/null; then
    die "iptables partition rules still present after restore"
fi
IPTABLES_REMOVED=1
NETWORK_RESTORED=1

restore_ms=$(now_ms)
wait_sql_eq "walsender reconnect and sync streaming after restore" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync')" "1"
RECONNECT_MS=$(( $(now_ms) - restore_ms ))
NEW_WALSENDER_PID=$(p_sql -c "SELECT pid FROM pg_stat_replication WHERE application_name = 's1' LIMIT 1" 2>/dev/null || true)
if [ -z "$NEW_WALSENDER_PID" ] || [ "$NEW_WALSENDER_PID" = "$OLD_WALSENDER_PID" ]; then
    die "walsender did not reconnect with a new pid after restore (old='$OLD_WALSENDER_PID' new='$NEW_WALSENDER_PID')"
fi
RECONNECT_OK=1
RECOVERY_SYNC_STATE="sync"

# Wait for standby to catch up to primary full state including local-only rows.
FULL_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM netns_drill_items"
catchup_start_ms=$(now_ms)
target_full=$(p_sql -c "$FULL_SQL" 2>/dev/null || true)
if [ -z "$target_full" ]; then
    die "could not compute primary full checksum after restore"
fi
wait_sql_eq_value "standby catch-up after restore" "$TIMEOUT" "$STANDBY_PORT" "$FULL_SQL" "$target_full" "$RUN_DIR/catchup-standby-checksum.txt"
CATCH_UP_MS=$(( $(now_ms) - catchup_start_ms ))
ACKED_ROWS="${BASELINE_ROWS},${DELAYED_ROWS}"
ACKED_CHECKSUM_SQL=$(checksum_sql_for_ids "$ACKED_ROWS")
ACKED_CHECKSUM=$(p_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
standby_acked=$(s_sql -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$ACKED_CHECKSUM" ] || [ "$ACKED_CHECKSUM" != "$standby_acked" ]; then
    die "acked checksum mismatch after restart: primary='$ACKED_CHECKSUM' standby='$standby_acked'"
fi
ACKED_CHECKSUM_MATCH=1
ACKED_ROWS_PRESERVED=1
LOCAL_ONLY_CHECKSUM_SQL=$(checksum_sql_for_ids "$LOCAL_ONLY_ROWS")
LOCAL_ONLY_CHECKSUM=$(p_sql -c "$LOCAL_ONLY_CHECKSUM_SQL" 2>/dev/null || true)
standby_local_only=$(s_sql -c "$LOCAL_ONLY_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$LOCAL_ONLY_CHECKSUM" ] || [ "$LOCAL_ONLY_CHECKSUM" != "$standby_local_only" ]; then
    die "local-only rows checksum mismatch after catch-up: primary='$LOCAL_ONLY_CHECKSUM' standby='$standby_local_only'"
fi
LOCAL_ONLY_CHECKSUM_MATCH=1
LOCAL_ONLY_REPLICATED=1
if [ "$(s_sql -c "SELECT count(*) FROM netns_drill_items WHERE id IN (300,301)" 2>/dev/null || true)" != "2" ]; then
    die "standby did not receive both local-only rows after catch-up"
fi
if [ "$(s_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery after restore"
fi
RECOVERY_STANDBY_RECOVERY=1

# Resumed synchronous commits after reconnect.
if ! primary_tcp_psql -c "SET synchronous_commit=on; INSERT INTO netns_drill_items VALUES (400, 'resumed_sync');" >"$LOG_DIR/resumed-sync.log" 2>&1; then
    cat "$LOG_DIR/resumed-sync.log" >&2 || true
    die "resumed synchronous commit row 400 failed"
fi
if ! primary_tcp_psql -c "SET synchronous_commit=remote_apply; INSERT INTO netns_drill_items VALUES (401, 'resumed_sync_apply');" >>"$LOG_DIR/resumed-sync.log" 2>&1; then
    cat "$LOG_DIR/resumed-sync.log" >&2 || true
    die "resumed remote_apply commit row 401 failed"
fi
RESUMED_SYNC_CHECKSUM_SQL=$(checksum_sql_for_ids "$RESUMED_SYNC_ROWS")
RESUMED_SYNC_CHECKSUM=$(p_sql -c "$RESUMED_SYNC_CHECKSUM_SQL" 2>/dev/null || true)
wait_sql_eq_value "resumed sync rows on standby s1" "$TIMEOUT" "$STANDBY_PORT" "$RESUMED_SYNC_CHECKSUM_SQL" "$RESUMED_SYNC_CHECKSUM" "$RUN_DIR/resumed-standby-checksum.txt"
standby_resumed=$(s_sql -c "$RESUMED_SYNC_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$RESUMED_SYNC_CHECKSUM" ] || [ "$RESUMED_SYNC_CHECKSUM" != "$standby_resumed" ]; then
    die "resumed sync checksum mismatch primary='$RESUMED_SYNC_CHECKSUM' standby='$standby_resumed'"
fi
RESUMED_SYNC_CHECKSUM_MATCH=1
RESUMED_SYNC_ACK=1
wait_sql_eq "resumed sync state" "$TIMEOUT" "$PRIMARY_PORT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync')" "1"

FINAL_CHECKSUM=$(p_sql -c "$FULL_SQL" 2>/dev/null || true)
standby_final=$(s_sql -c "$FULL_SQL" 2>/dev/null || true)
if [ -z "$FINAL_CHECKSUM" ] || [ "$FINAL_CHECKSUM" != "$standby_final" ]; then
    die "final full checksum mismatch primary='$FINAL_CHECKSUM' standby='$standby_final'"
fi
FINAL_CHECKSUM_MATCH=1
FINAL_ROWS_COUNT=$(p_sql -c "SELECT count(*) FROM netns_drill_items" 2>/dev/null || true)
record_step "restore_reconnect_catchup" "PASS" "iptables DROP removed (network restored); walsender reconnected new pid=$NEW_WALSENDER_PID (old=$OLD_WALSENDER_PID) in ${RECONNECT_MS}ms; standby caught up in ${CATCH_UP_MS}ms; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM preserved; local-only rows [$LOCAL_ONLY_ROWS] replicated checksum=$LOCAL_ONLY_CHECKSUM; resumed sync rows=[$RESUMED_SYNC_ROWS] checksum=$RESUMED_SYNC_CHECKSUM acked; final checksum=$FINAL_CHECKSUM rows=$FINAL_ROWS_COUNT match" "$(elapsed_s "$t0")"

record_step "netns_partition_drill_complete" "PASS" "EXPERIMENTAL real kernel netns/veth/netem/iptables synchronous replication drill passed; single-host network namespaces in disposable privileged container; NOT multi-host physical network, HA consensus, automatic failover or fencing evidence" 0
FINAL_STATUS="PASS"
FINAL_EXIT=0
exit 0
