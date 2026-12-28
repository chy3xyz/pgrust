#!/usr/bin/env bash
# ha_multicontainer_drill.sh — GATED experimental multi-container HA +
# quorum + container-fencing automatic failover drill for pgrust.
#
# THIS IS NOT A PRODUCTION HA MANAGER, FAILURE DETECTOR, CONSENSUS
# IMPLEMENTATION, OR STONITH/FENCING SYSTEM. It is a disposable single
# Docker-host characterization harness that runs pgrust and its witnesses in
# separate containers/PID/network namespaces on an isolated user-defined
# Docker bridge network (no published host ports) and demonstrates:
#   1. Separate containers: disposable pgrust primary, synchronous pgrust
#      standby (official PG18 pg_basebackup + pg_verifybackup, streaming sync
#      over TCP), three independent Perl TCP witness containers with
#      persistent per-witness state volumes, and a coordinator/tooling
#      container on the same isolated bridge. Servers drop to the postgres
#      user; pgrust binaries are bind-mounted read-only; data lives in
#      container-local named volumes.
#   2. Initial majority lease epoch 1 for primary from 3/3 witness containers,
#      sync acked rows 900/901 with checksums, healthy lease renewals, and
#      timeline 1.
#   3. Positive A automatic failover: inject real container network
#      partition (docker network disconnect primary), observe bounded SQL
#      probe failure, keep a local-only row 902 on the isolated old primary
#      and verify a synchronous row 903 times out on SyncRep without silent
#      ack. After the bounded failure timeout and lease expiry, acquire
#      majority epoch 2 for standby from the witnesses, perform external
#      container fencing (docker stop primary, confirm container not running
#      + write probe rejected), and ONLY THEN call pg_promote(true, timeout)
#      on standby. Verify timeline 1->2, acked rows/checksum preserved,
#      local-only row excluded, copied synchronous_standby_names cleared,
#      bounded client retry to the standby container IP succeeds, and
#      post-promotion writes work. Record observed RTO/RPO (single Docker
#      host lab observation, not an SLA).
#   4. Rejoin: old primary container and its data volume are removed and
#      recreated fresh, rebuilt from the promoted container via official PG18
#      pg_basebackup + pg_verifybackup, rejoined async then sync over TCP;
#      verify received_tli=2, acked rows/checksum match, new sync rows
#      910/911/912 replicate, final checksum matches.
#   5. Negative B (after promotion/rejoin): stop 2/3 witness containers ->
#      current primary lease renewal and standby promotion attempt are
#      REFUSED with NO_MAJORITY; no fence/promotion, timeline unchanged;
#      restart witnesses and verify stale epoch rejection (STALE_EPOCH).
#   6. Negative C (after promotion/rejoin): inject primary container network
#      partition and a container-stop command failure (nonexistent target
#      container) with a witness majority epoch 4 available -> coordinator
#      refuses with FENCE_UNCONFIRMED, performs no pg_promote, standby stays
#      in recovery, timeline unchanged, old primary alive, no dual-writable
#      accepted rows; restore network and verify replication resumes.
#   7. SyncRep timeout/cancel regression (W186 semantics, after network
#      restore): standby container disconnected while the current primary
#      runs a bounded C-contract matrix — normal sync commit with
#      statement_timeout=500ms blocks (timeout ignored before commit) then
#      cancels locally; COMMIT PREPARED with statement_timeout=500ms and
#      5x(8000-savepoint, statement_timeout=1ms) emits the C WARNING and
#      commits locally promptly (no hang, waiters=0, prepared consumed);
#      pg_cancel_backend/pg_terminate_backend/client-disconnect warnings and
#      local commit/backend behavior; all rows replicate and checksums match
#      after the standby reconnects (no silent sync ack).
#   8. Cleanup: remove drill containers, network, volumes and temp run dir on
#      exit unless --keep; no published host ports.
#
# Honesty / scope:
#   - Live execution requires --experimental-ha-multicontainer. Without it
#     the script exits 3 (GATED) without creating temp dirs, containers,
#     networks or volumes. --check/--dry-run validates options/tools and
#     prints the plan without touching Docker.
#   - All containers and the Docker network are disposable and unique to this
#     run; no host ports are published. This is a SINGLE Docker host:
#     separate containers/PID/network namespaces are NOT multi-host or
#     physical network separation, NOT production consensus (witnesses are a
#     simplified Perl simulation with file-backed state, no Raft/Paxos/
#     Byzantine tolerance), NOT STONITH/hardware fencing, and NOT production
#     failure detection or HA. Fencing is local Docker-daemon container stop
#     (fencing_scope=local_docker_daemon, stonith_proof=false,
#     production_fencing=false, multi_host=false, consensus_simulation=true).
#   - RTO/RPO numbers are observations from this disposable lab run only and
#     are not production SLA evidence. Optional operator-specified thresholds
#     (--sla-rto-ms/--sla-rpo-rows) are evaluated report-only unless
#     --enforce-sla is supplied (then a failed threshold aborts fail-closed).
#   - Optional --fencing-command CMD/--fencing-timeout S replace the built-in
#     local container_stop action in the fencing phase with an operator-supplied
#     external command hook (STONITH-style integration seam). The hook receives
#     only safe validated identifiers in env (PGRUST_FENCE_NODE,
#     PGRUST_FENCE_EPOCH, PGRUST_FENCE_TARGET, PGRUST_FENCE_TARGET_IP,
#     PGRUST_FENCE_ROLE, PGRUST_FENCE_REASON), must exit 0 within the timeout to
#     mean a confirmed fence, and nonzero/timeout/missing command => fail-closed
#     FENCE_UNCONFIRMED with no promotion. Raw commands are never logged or
#     placed in the report; bounded redacted stdout/stderr is captured. This
#     hook does not make the drill production multi-host HA or prove STONITH
#     hardware/cloud fencing.
#
# Output: progress/diagnostics to stderr; one JSON report to stdout and
# --report FILE (a copy is kept in the run dir with --keep).
# Exit codes: 0 PASS, 1 error, 2 usage/validation error, 3 gated (missing flag).
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
NODE_HELPER="$SCRIPT_DIR/ha_multicontainer_node.sh"
WITNESS_SCRIPT="$SCRIPT_DIR/quorum_witness.pl"
QUORUM_VOTERS=3
QUORUM_MAJORITY=2
INITIAL_EPOCH=1
POSITIVE_EPOCH=2
MINORITY_EPOCH=3
STALE_EPOCH=1
FENCE_FAIL_EPOCH=4
DEFAULT_LEASE_MS=3000
DEFAULT_RENEW_MS=300
DEFAULT_FAILURE_TIMEOUT_MS=1000
DEFAULT_PROBE_INTERVAL_MS=200
DEFAULT_FAILURE_THRESHOLD=1
DEFAULT_PROMOTE_TIMEOUT_MS=0
DEFAULT_FENCING_TIMEOUT_S=10

DOCKER_BIN=${DOCKER_BIN:-docker}
PG_IMAGE=${HMC_PG_IMAGE:-postgres:18}
PGRUST_ARTIFACT_TAR=${PGRUST_ARTIFACT_TAR:-}
PGRUST_SHA256=${PGRUST_SHA256:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${HMC_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${HMC_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
EXPERIMENTAL_HA_MULTICONTAINER=0
TIMEOUT=${HMC_TIMEOUT:-60}
LEASE_MS=${HMC_LEASE_MS:-$DEFAULT_LEASE_MS}
RENEW_MS=${HMC_RENEW_MS:-$DEFAULT_RENEW_MS}
FAILURE_TIMEOUT_MS=${HMC_FAILURE_TIMEOUT_MS:-$DEFAULT_FAILURE_TIMEOUT_MS}
PROBE_INTERVAL_MS=${HMC_PROBE_INTERVAL_MS:-$DEFAULT_PROBE_INTERVAL_MS}
FAILURE_THRESHOLD=${HMC_FAILURE_THRESHOLD:-$DEFAULT_FAILURE_THRESHOLD}
PROMOTE_TIMEOUT_MS=${HMC_PROMOTE_TIMEOUT_MS:-$DEFAULT_PROMOTE_TIMEOUT_MS}
FENCING_COMMAND=${HMC_FENCING_COMMAND:-}
FENCING_TIMEOUT_S=${HMC_FENCING_TIMEOUT_S:-$DEFAULT_FENCING_TIMEOUT_S}
SLA_RTO_MS=${HMC_SLA_RTO_MS:-}
SLA_RPO_ROWS=${HMC_SLA_RPO_ROWS:-}
ENFORCE_SLA=0
PG_PORT=${HMC_PG_PORT:-55432}
WITNESS_PORT=${HMC_WITNESS_PORT:-7000}

PERL_BIN=""
PG_TOOLS_VERSION=""
PGRUST_VERSION=""
PGRUST_INITDB_VERSION=""
PGRUST_HOST_BIN=""
PGRUST_HOST_SHARE=""

RUN_TOKEN=""
RUN_DIR=""
LOG_DIR=""
STEPS_FILE=""
VOTES_FILE=""
TRANSITIONS_FILE=""
NET_NAME=""
VOL_PREFIX=""
PRIMARY_C=""
STANDBY_C=""
COORD_C=""
W1_C=""
W2_C=""
W3_C=""
PRIMARY_VOL=""
STANDBY_VOL=""
W1_VOL=""
W2_VOL=""
W3_VOL=""
NET_SUBNET=""
PRIMARY_IP=""
STANDBY_IP=""
CLIENT_LOOP_PID=""
UNACKED_PID=""

REPORT_ENABLED=0
FINAL_STATUS="FAIL"
FINAL_EXIT=""
ERROR_MESSAGE=""
START_EPOCH=""
START_UTC=""
SCENARIO_START_MS=0
QV_GRANTS=0
QV_AVAILABLE=0
QV_MAJORITY=0
QV_REFUSAL_CODE=""

INITIAL_LEASE_GRANTS=0
INITIAL_LEASE_AVAILABLE=0
INITIAL_LEASE_MAJORITY=0
INITIAL_LEASE_GRANTED=0
HEALTHY_RENEWAL_LAST_GRANTS=0
HEALTHY_RENEWAL_COUNT=0
HEALTHY_RENEWAL_OK=0
LEASE_LAST_GOOD_MS=0
POSITIVE_GRANTS=0
POSITIVE_MAJORITY=0
POSITIVE_GRANTED=0

MINORITY_RENEWAL_GRANTS=0
MINORITY_RENEWAL_AVAILABLE=0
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
FENCE_FAIL_INJECTED_MS=0
FENCE_FAIL_DETECTED_MS=0
FENCE_FAIL_RESTORED=0
FENCE_FAIL_REPLICATION_RESUMED=0

PROBE_FAIL_MS=0
DETECTED_MS=0
LEASE_EXPIRY_MS=0
PRIMARY_SQL_PROBE=""
PRIMARY_RECOVERED=0
AUTO_FAILOVERS=0

ACKED_ROWS=""
ACKED_CHECKSUM=""
ACKED_CHECKSUM_SQL=""
LOCAL_ONLY_ROWS=""
UNACKED_ROWS=""
UNACKED_WAIT_EVENT=""
UNACKED_TIMEOUT=0
UNACKED_COMMITTED=0
UNACKED_NO_SILENT_ACK=0
UNACKED_OUT=""

ACKED_ROWS_COMMITTED=0
LOCAL_ONLY_ROWS_COMMITTED=0
UNACKED_ROWS_COMMITTED=0
RPO_ROWS_LOST=0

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

FENCE_ATTEMPTED=0
FENCE_PERFORMED=0
FENCE_CONFIRMED=0
FENCE_OUTPUT=""
FENCE_EXIT_CODE=""
FENCE_PROVIDER="container_stop"
FENCE_RESULT="not_attempted"
FENCE_TIMED_OUT=0
FENCE_EVIDENCE_CAPTURED=0
FENCE_OUTPUT_EXCERPT=""
FENCE_DURATION_MS=0
FENCE_TIMEOUT_USED=5
FENCE_COMMAND_CONFIGURED=0
FENCE_RUNNING_BEFORE=""
FENCE_RUNNING_AFTER=""
FENCE_BEFORE_PROMOTION=0
FENCE_COMPLETED_MS=0
FENCE_POST_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
FENCE_POST_PROMOTION_PROBE=""
FENCE_ACCEPTED_WRITE_AFTER_PROMOTION=0
NO_DUAL_WRITABLE_ROWS=0

FENCE_FAIL_ATTEMPTED=0
FENCE_FAIL_CONFIRMED=0
FENCE_FAIL_ACTION=""
FENCE_FAIL_ERROR=""
FENCE_FAIL_OLD_PRIMARY_RUNNING_AFTER=0
FENCE_FAIL_PROBE=""
FENCE_FAIL_STANDBY_ROWS_BEFORE=""
FENCE_FAIL_STANDBY_ROWS_AFTER=""
FENCE_FAIL_PROVIDER="container_stop"
FENCE_FAIL_RESULT="not_attempted"
FENCE_FAIL_TIMED_OUT=0
FENCE_FAIL_EXIT_CODE=""
FENCE_FAIL_EVIDENCE_CAPTURED=0
FENCE_FAIL_OUTPUT_EXCERPT=""

CLIENT_ATTEMPTS_FILE=""
CLIENT_ATTEMPTS=0
CLIENT_FAILED_ATTEMPTS=0
CLIENT_SUCCEEDED=0
CLIENT_SUCCESS_MS=0
CLIENT_ELAPSED_MS=0
CLIENT_TARGET=""
CLIENT_LAST_ERROR=""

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
FINAL_TIMELINE=0

POSITIVE_INJECTED_MS=0
POSITIVE_DETECTED_MS=0
POSITIVE_FENCE_STARTED_MS=0
POSITIVE_FENCE_COMPLETED_MS=0
POSITIVE_PROMOTION_STARTED_MS=0
POSITIVE_PROMOTION_COMPLETED_MS=0
POSITIVE_FAILURE_PROBES=0
FAILOVER_RTO_MS=0
FAILOVER_RTO_DETECTED_TO_CLIENT_MS=0
SLA_RTO_STATUS="NOT_CONFIGURED"
SLA_RPO_STATUS="NOT_CONFIGURED"
SLA_OVERALL_STATUS="NOT_CONFIGURED"

SYNCT_BG_PID=""
SYNCT_STATUS="FAIL"
SYNCT_PARTITIONED=0
SYNCT_STANDBY_CONTAINER=""
SYNCT_C_CONTRACT_VERIFIED=0
SYNCT_STATEMENT_TIMEOUT_COMMIT_IGNORED=0
SYNCT_NORMAL_ROW=920
SYNCT_NORMAL_OBSERVED_MS=0
SYNCT_NORMAL_ALIVE=0
SYNCT_NORMAL_WAIT_EVENT=""
SYNCT_NORMAL_ROW_BEFORE_RELEASE=1
SYNCT_NORMAL_RELEASE=""
SYNCT_NORMAL_RELEASE_RC=1
SYNCT_NORMAL_RELEASE_MS=0
SYNCT_NORMAL_WARNING=0
SYNCT_NORMAL_LOCAL_COMMIT=0
SYNCT_CP_ITERATIONS=0
SYNCT_BIG_SAVEPOINTS=8000
SYNCT_BIG_ITERATIONS=5
SYNCT_CP_BIG_ALL_RC_ZERO=0
SYNCT_CP_BIG_ALL_WARNING=0
SYNCT_CP_BIG_ALL_LOCAL_COMMIT=0
SYNCT_CP_BIG_DURATION_MIN_MS=0
SYNCT_CP_BIG_DURATION_MAX_MS=0
SYNCT_CP_HANG_DETECTED=0
SYNCT_CP_WAITERS_FINAL=1
SYNCT_CP_PREPARED_FINAL=1
SYNCT_CP_500_RC=1
SYNCT_CP_500_ELAPSED_MS=0
SYNCT_CP_500_WARNING=0
SYNCT_CP_500_LOCAL_COMMIT=0
SYNCT_CP_500_PREPARED_LEFT=1
SYNCT_CANCEL_ROW=927
SYNCT_CANCEL_WAIT_EVENT=""
SYNCT_CANCEL_RC=1
SYNCT_CANCEL_ELAPSED_MS=0
SYNCT_CANCEL_WARNING=0
SYNCT_CANCEL_LOCAL_COMMIT=0
SYNCT_TERMINATE_ROW=928
SYNCT_TERMINATE_WAIT_EVENT=""
SYNCT_TERMINATE_RC=0
SYNCT_TERMINATE_ELAPSED_MS=0
SYNCT_TERMINATE_WARNING=0
SYNCT_TERMINATE_LOCAL_COMMIT=0
SYNCT_TERMINATE_BACKEND_GONE=0
SYNCT_TERMINATE_CONN_LOST=0
SYNCT_DISCONNECT_ROW=929
SYNCT_DISCONNECT_WAIT_EVENT=""
SYNCT_DISCONNECT_BACKEND_STILL_WAITING=0
SYNCT_DISCONNECT_REPLICATED=0
SYNCT_PRIMARY_ROWS_BEFORE_RESUME=-1
SYNCT_STANDBY_ROWS_BEFORE_RESUME=-1
SYNCT_RESTORED=0
SYNCT_REPLICATION_RESUMED=0
SYNCT_POST_RESUME_ROW=930
SYNCT_POST_RESUME_SYNC_OK=0
SYNCT_ROWS="920,921,922,923,924,925,926,927,928,929"
SYNCT_ROWS_CHECKSUM=""
SYNCT_PRIMARY_CHECKSUM=""
SYNCT_STANDBY_CHECKSUM=""
SYNCT_CHECKSUMS_MATCH=0
SYNCT_WAITERS_FINAL=1
SYNCT_PREPARED_FINAL=1
SYNCT_NO_SILENT_SYNC_ACK=0

CLEANUP_PERFORMED=0
CLEANUP_CONTAINERS_REMOVED=0
CLEANUP_NETWORK_REMOVED=0
CLEANUP_VOLUMES_REMOVED=0
CLEANUP_KEPT=0
CLEANUP_ERROR=""
CLEANUP_LEFTOVER_CONTAINERS=0
CLEANUP_LEFTOVER_NETWORKS=0
CLEANUP_LEFTOVER_VOLUMES=0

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
Usage: ha_multicontainer_drill.sh [options]

GATED experimental single-Docker-host multi-container HA + quorum +
container-fencing automatic failover drill for pgrust. Creates a disposable
isolated Docker bridge network (no published host ports) with separate
containers/PID/network namespaces: pgrust primary, synchronous pgrust standby,
three independent Perl TCP witness containers with persistent state volumes,
and a coordinator/tooling container. Official postgres:18 image supplies
psql/pg_basebackup/pg_verifybackup/openssl; pgrust binaries are mounted
read-only and database data uses container-local volumes. Servers run as the
postgres user. NOT production HA/consensus/STONITH evidence: single Docker
host, simplified local witness simulation, local Docker-daemon container-stop
fencing (fencing_kind=container_stop, fencing_scope=local_docker_daemon,
multi_host=false, consensus_simulation=true, stonith_proof=false,
production_fencing=false), no multi-host/physical network separation, no
production failure detector/SLA.

Demonstrates: lease epochs + healthy renewals; real container network
partition failure injection; local-only row + timed-out unacked sync row (no
silent ack); majority promo quorum; automatic external container-stop fence
confirmed + write-probe rejected BEFORE pg_promote; timeline 1->2; client
retry to standby container IP; rebuild/rejoin via official pg_basebackup +
pg_verifybackup; negative witness-minority NO_MAJORITY + stale-epoch refusal;
negative injected container-stop fence failure FENCE_UNCONFIRMED refusal;
SyncRep timeout/cancel C-contract regression (normal commit
statement_timeout ignored; COMMIT PREPARED warning+local commit including
8000-savepoint 1ms wakeup race iterations; cancel/terminate/disconnect;
replicate + checksum after restore; no silent sync ack).

Options:
  --experimental-ha-multicontainer
                          Required acknowledgement for live Docker execution.
                          Without it a live run exits 3 (GATED) without
                          creating temp dirs, containers, networks or volumes.
  --pgrust-artifact-tar FILE
                          Linux pgrust artifact tarball (bin/ + share/) to
                          extract into the disposable run dir and mount
                          read-only into database containers.
  --pgrust-sha256 HEX     Optional SHA-256 pin for --pgrust-artifact-tar.
  --pgrust-bin DIR        Directory with Linux pgrust postgres and initdb
                          (alternative to --pgrust-artifact-tar).
  --pgrust-share-dir DIR  pgrust share/ dir with postgres.bki (default
                          <pgrust-bin>/share).
  --pg-image IMAGE        Official PostgreSQL 18 image (default postgres:18;
                          must already be present locally).
  --pg-port PORT          Container-internal PostgreSQL port (default 55432;
                          5432 refused; never published on the host).
  --witness-port PORT     Container-internal witness TCP port (default 7000;
                          5432 refused; never published on the host).
  --lease-ms MS           Lease TTL in ms (default 3000, 500..60000).
  --renew-ms MS           Healthy renewal interval in ms (default 300,
                          50..10000, <= lease-ms).
  --failure-timeout-ms MS Bounded failure confirmation window in ms
                          (default 1000, 100..30000).
  --probe-interval-ms MS  Failure-detector probe interval in ms (default 200,
                          50..10000).
  --failure-threshold N   Consecutive failed SQL probes required to declare
                          failure (default 1, 1..10; bounded by --timeout).
  --promote-timeout-ms MS Bounded pg_promote wait in ms (default 0 = derive
                          from --timeout seconds; 100..600000).
  --fencing-command CMD   Optional external fencing provider hook executed
                          via `bash -c CMD` instead of built-in container
                          stop. Env contract: PGRUST_FENCE_NODE (logical node),
                          PGRUST_FENCE_EPOCH (lease epoch), PGRUST_FENCE_TARGET
                          (container/host target), PGRUST_FENCE_TARGET_IP,
                          PGRUST_FENCE_ROLE=old_primary, PGRUST_FENCE_REASON.
                          Identifiers are validated ([A-Za-z0-9._-]); never
                          embed secrets in CMD (visible in host argv) - use a
                          wrapper script. Exit 0 within --fencing-timeout means
                          confirmed fence; nonzero/timeout/missing command =>
                          fail-closed FENCE_UNCONFIRMED, no promotion. Raw
                          command is never logged; stdout/stderr is captured
                          bounded/redacted. Not STONITH proof.
  --fencing-timeout S     External fencing command timeout seconds (default
                          10, 1..120). Built-in container_stop keeps 5s.
  --sla-rto-ms N          Optional operator lab RTO threshold in ms (failure
                          detected -> first successful client write/read on
                          promoted primary). Report-only unless --enforce-sla;
                          not a production SLA claim.
  --sla-rpo-rows N        Optional operator lab RPO threshold in acked rows
                          lost (committed/acked rows missing on promoted node).
                          Report-only unless --enforce-sla.
  --enforce-sla           Fail closed (nonzero exit, no PASS report) when any
                          configured --sla-rto-ms/--sla-rpo-rows is missed.
                          Requires at least one SLA threshold.
  --timeout SEC           Bounded wait timeout in seconds (default 60,
                          1..600).
  --work-dir DIR          Writable work dir for disposable run dirs/logs.
  --report FILE           Write the JSON report to FILE (also printed).
  --keep                  Keep disposable containers/network/volumes and run
                          dir/logs/report copy (default removes everything).
  --check, --dry-run      Validate options and print the planned topology;
                          create nothing and do not contact Docker.
  -h, --help              Show this help.

Report SLA fields document observed lab values and whether the optional
operator-specified lab thresholds were met (report-only default; --enforce-sla
fails closed). They are NOT production HA/multi-host/SLA evidence. Default
fencing remains local Docker-daemon container_stop (fencing_provider=
container_stop); --fencing-command selects fencing_provider=external_command
and still records stonith_proof=false/production_fencing=false.

Exit codes: 0 PASS, 1 error, 2 usage/validation error, 3 gated.
EOF
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

validate_disposable_port() {
    local label=$1 port=$2
    case "$port" in
        ''|*[!0-9]*) usage_error "invalid $label port '$port' (need integer 1024-65535, not 5432)" ;;
    esac
    if [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
        usage_error "invalid $label port '$port' (need integer 1024-65535, not 5432)"
    fi
    if [ "$port" -eq 5432 ]; then
        usage_error "$label port 5432 is refused (reserved; choose a non-default internal port)"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --experimental-ha-multicontainer)
            EXPERIMENTAL_HA_MULTICONTAINER=1
            shift
            ;;
        --pgrust-artifact-tar)
            need_value "$1" "$#"
            PGRUST_ARTIFACT_TAR=$2
            shift 2
            ;;
        --pgrust-artifact-tar=*)
            PGRUST_ARTIFACT_TAR=${1#*=}
            shift
            ;;
        --pgrust-sha256)
            need_value "$1" "$#"
            PGRUST_SHA256=$2
            shift 2
            ;;
        --pgrust-sha256=*)
            PGRUST_SHA256=${1#*=}
            shift
            ;;
        --pgrust-bin)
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
        --pg-image)
            need_value "$1" "$#"
            PG_IMAGE=$2
            shift 2
            ;;
        --pg-image=*)
            PG_IMAGE=${1#*=}
            shift
            ;;
        --pg-port)
            need_value "$1" "$#"
            PG_PORT=$2
            shift 2
            ;;
        --pg-port=*)
            PG_PORT=${1#*=}
            shift
            ;;
        --witness-port)
            need_value "$1" "$#"
            WITNESS_PORT=$2
            shift 2
            ;;
        --witness-port=*)
            WITNESS_PORT=${1#*=}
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
        --probe-interval-ms)
            need_value "$1" "$#"
            PROBE_INTERVAL_MS=$2
            shift 2
            ;;
        --probe-interval-ms=*)
            PROBE_INTERVAL_MS=${1#*=}
            shift
            ;;
        --failure-threshold)
            need_value "$1" "$#"
            FAILURE_THRESHOLD=$2
            shift 2
            ;;
        --failure-threshold=*)
            FAILURE_THRESHOLD=${1#*=}
            shift
            ;;
        --promote-timeout-ms)
            need_value "$1" "$#"
            PROMOTE_TIMEOUT_MS=$2
            shift 2
            ;;
        --promote-timeout-ms=*)
            PROMOTE_TIMEOUT_MS=${1#*=}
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
        --timeout)
            need_value "$1" "$#"
            TIMEOUT=$2
            shift 2
            ;;
        --timeout=*)
            TIMEOUT=${1#*=}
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
case "$LEASE_MS" in
    ''|*[!0-9]*) usage_error "--lease-ms must be an integer" ;;
esac
if [ "$LEASE_MS" -lt 500 ] || [ "$LEASE_MS" -gt 60000 ]; then
    usage_error "--lease-ms must be between 500 and 60000"
fi
case "$RENEW_MS" in
    ''|*[!0-9]*) usage_error "--renew-ms must be an integer" ;;
esac
if [ "$RENEW_MS" -lt 50 ] || [ "$RENEW_MS" -gt 10000 ]; then
    usage_error "--renew-ms must be between 50 and 10000"
fi
if [ "$RENEW_MS" -gt "$LEASE_MS" ]; then
    usage_error "--renew-ms ($RENEW_MS) must be <= --lease-ms ($LEASE_MS)"
fi
case "$FAILURE_TIMEOUT_MS" in
    ''|*[!0-9]*) usage_error "--failure-timeout-ms must be an integer" ;;
esac
if [ "$FAILURE_TIMEOUT_MS" -lt 100 ] || [ "$FAILURE_TIMEOUT_MS" -gt 30000 ]; then
    usage_error "--failure-timeout-ms must be between 100 and 30000"
fi
case "$PROBE_INTERVAL_MS" in
    ''|*[!0-9]*) usage_error "--probe-interval-ms must be an integer" ;;
esac
if [ "$PROBE_INTERVAL_MS" -lt 50 ] || [ "$PROBE_INTERVAL_MS" -gt 10000 ]; then
    usage_error "--probe-interval-ms must be between 50 and 10000"
fi
case "$FAILURE_THRESHOLD" in
    ''|*[!0-9]*) usage_error "--failure-threshold must be an integer" ;;
esac
if [ "$FAILURE_THRESHOLD" -lt 1 ] || [ "$FAILURE_THRESHOLD" -gt 10 ]; then
    usage_error "--failure-threshold must be between 1 and 10"
fi
if [ "$PROMOTE_TIMEOUT_MS" = "0" ] || [ -z "$PROMOTE_TIMEOUT_MS" ]; then
    PROMOTE_TIMEOUT_MS=$(( TIMEOUT * 1000 ))
fi
case "$PROMOTE_TIMEOUT_MS" in
    ''|*[!0-9]*) usage_error "--promote-timeout-ms must be an integer" ;;
esac
if [ "$PROMOTE_TIMEOUT_MS" -lt 100 ] || [ "$PROMOTE_TIMEOUT_MS" -gt 600000 ]; then
    usage_error "--promote-timeout-ms must be between 100 and 600000"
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
    usage_error "--fencing-timeout must be between 1 and 120 seconds"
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
    FENCE_TIMEOUT_USED=$FENCING_TIMEOUT_S
else
    FENCE_PROVIDER="container_stop"
    FENCE_COMMAND_CONFIGURED=0
    FENCE_TIMEOUT_USED=5
fi
validate_disposable_port "pg" "$PG_PORT"
validate_disposable_port "witness" "$WITNESS_PORT"

if [ -n "$PGRUST_ARTIFACT_TAR" ] && [ -n "$PGRUST_BIN_DIR" ]; then
    usage_error "--pgrust-artifact-tar and --pgrust-bin are mutually exclusive"
fi
if [ -z "$PGRUST_ARTIFACT_TAR" ] && [ -z "$PGRUST_BIN_DIR" ]; then
    usage_error "--pgrust-artifact-tar or --pgrust-bin is required (Linux pgrust artifact)"
fi
case "$PGRUST_SHA256" in
    '') ;;
    *[!0-9a-fA-F]*) usage_error "--pgrust-sha256 must be a hex SHA-256 digest" ;;
    *)
        if [ "${#PGRUST_SHA256}" -ne 64 ]; then
            usage_error "--pgrust-sha256 must be 64 hex characters"
        fi
        ;;
esac
case "$PG_IMAGE" in
    ''|*[!A-Za-z0-9._/:@-]*) usage_error "invalid --pg-image '$PG_IMAGE'" ;;
esac

if [ -n "$REPORT_FILE" ]; then
    report_parent=$(dirname "$REPORT_FILE")
    if [ ! -d "$report_parent" ]; then
        usage_error "--report parent directory does not exist: $report_parent"
    fi
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    usage_error "--work-dir '$WORK_DIR' must be an existing writable directory"
fi

sha256_file() {
    local file=$1 out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$file" 2>/dev/null | awk '{print $1}')
    elif command -v shasum >/dev/null 2>&1; then
        out=$(shasum -a 256 "$file" 2>/dev/null | awk '{print $1}')
    fi
    printf '%s\n' "$out"
}

validate_artifact_inputs() {
    local file sha expected
    if [ -n "$PGRUST_ARTIFACT_TAR" ]; then
        if [ ! -f "$PGRUST_ARTIFACT_TAR" ] || [ ! -r "$PGRUST_ARTIFACT_TAR" ]; then
            usage_error "--pgrust-artifact-tar not found or unreadable: $PGRUST_ARTIFACT_TAR"
        fi
        if [ ! -s "$PGRUST_ARTIFACT_TAR" ]; then
            usage_error "--pgrust-artifact-tar is empty: $PGRUST_ARTIFACT_TAR"
        fi
        if [ -n "$PGRUST_SHA256" ]; then
            sha=$(sha256_file "$PGRUST_ARTIFACT_TAR" | tr 'A-F' 'a-f')
            if [ -z "$sha" ]; then
                usage_error "cannot compute SHA-256 (need sha256sum or shasum)"
            fi
            expected=$(printf '%s' "$PGRUST_SHA256" | tr 'A-F' 'a-f')
            if [ "$sha" != "$expected" ]; then
                usage_error "artifact SHA-256 mismatch: expected $expected got $sha"
            fi
        fi
    else
        PGRUST_HOST_BIN=$PGRUST_BIN_DIR
        if [ -z "$PGRUST_PGSHAREDIR" ]; then
            PGRUST_PGSHAREDIR="$PGRUST_BIN_DIR/share"
        fi
        PGRUST_HOST_SHARE=$PGRUST_PGSHAREDIR
        if [ ! -f "$PGRUST_HOST_BIN/postgres" ] || [ ! -x "$PGRUST_HOST_BIN/postgres" ]; then
            usage_error "pgrust postgres binary not found or not executable: $PGRUST_HOST_BIN/postgres"
        fi
        if [ ! -f "$PGRUST_HOST_BIN/initdb" ] || [ ! -x "$PGRUST_HOST_BIN/initdb" ]; then
            usage_error "pgrust initdb binary not found or not executable: $PGRUST_HOST_BIN/initdb"
        fi
        if [ ! -f "$PGRUST_HOST_SHARE/postgres.bki" ]; then
            usage_error "pgrust share directory missing postgres.bki: $PGRUST_HOST_SHARE (set --pgrust-share-dir)"
        fi
    fi
    if [ ! -f "$NODE_HELPER" ]; then
        usage_error "container node helper not found: $NODE_HELPER"
    fi
    if [ ! -f "$WITNESS_SCRIPT" ]; then
        usage_error "quorum witness script not found: $WITNESS_SCRIPT"
    fi
}

if [ "$CHECK_ONLY" -eq 0 ] && [ "$EXPERIMENTAL_HA_MULTICONTAINER" -ne 1 ]; then
    info "GATED: multi-container HA/fencing drill is experimental and disposable-only."
    info "Re-run with --experimental-ha-multicontainer to run disposable Docker containers, or use --check for validation."
    exit 3
fi

validate_artifact_inputs

if command -v perl >/dev/null 2>&1; then
    PERL_BIN=$(command -v perl)
else
    usage_error "requires host perl (core Time::HiRes) for millisecond timing"
fi
if ! "$PERL_BIN" -MTime::HiRes=time -e 'printf "%.0f\n", time()' >/dev/null 2>&1; then
    usage_error "host perl lacks core Time::HiRes"
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf 'ha_multicontainer_drill: check OK\n'
    printf 'gate: --experimental-ha-multicontainer default_exit_code=3\n'
    printf 'topology: single-Docker-host containers on isolated user-defined bridge network (no published host ports)\n'
    printf 'containers: primary(pgrust) standby(pgrust sync) witness1 witness2 witness3 (Perl TCP witnesses, persistent volumes) coordinator(tools)\n'
    printf 'image: %s (must exist locally; not contacted in --check)\n' "$PG_IMAGE"
    if [ -n "$PGRUST_ARTIFACT_TAR" ]; then
        if [ -n "$PGRUST_SHA256" ]; then
            printf 'pgrust: artifact-tar %s sha256=%s\n' "$PGRUST_ARTIFACT_TAR" "$(printf '%s' "$PGRUST_SHA256" | tr 'A-F' 'a-f')"
        else
            printf 'pgrust: artifact-tar %s (sha256 not pinned)\n' "$PGRUST_ARTIFACT_TAR"
        fi
    else
        printf 'pgrust: bin=%s share=%s\n' "$PGRUST_HOST_BIN" "$PGRUST_HOST_SHARE"
    fi
    printf 'ports: pg=%s (container-internal only) witness=%s (container-internal only) published_host_ports=none\n' "$PG_PORT" "$WITNESS_PORT"
    printf 'bounded: lease_ms=%s renew_ms=%s failure_timeout_ms=%s timeout_seconds=%s\n' \
        "$LEASE_MS" "$RENEW_MS" "$FAILURE_TIMEOUT_MS" "$TIMEOUT"
    printf 'failure_detector: probe_interval_ms=%s failure_threshold=%s promote_timeout_ms=%s bounded=true\n' \
        "$PROBE_INTERVAL_MS" "$FAILURE_THRESHOLD" "$PROMOTE_TIMEOUT_MS"
    printf 'sla: report_only_by_default=true enforce_sla=%s rto_ms=%s rpo_rows=%s production_sla_claim=false\n' \
        "$ENFORCE_SLA" "${SLA_RTO_MS:-unset}" "${SLA_RPO_ROWS:-unset}"
    printf 'quorum: voters=%s majority=%s epochs initial=%s positive=%s minority_attempt=%s stale=%s fence_failure=%s model=container-perl-tcp-witness-simulation\n' \
        "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_EPOCH" "$POSITIVE_EPOCH" "$MINORITY_EPOCH" "$STALE_EPOCH" "$FENCE_FAIL_EPOCH"
    if [ -n "$FENCING_COMMAND" ]; then
        printf 'fence: kind=external_command provider=external_command scope=operator_supplied_external_command command_configured=true timeout_s=%s policy=automatic-external-command stonith_proof=false production_fencing=false multi_host=false\n' \
            "$FENCE_TIMEOUT_USED"
    else
        printf 'fence: kind=container_stop scope=local_docker_daemon policy=automatic-container-stop command_configured=false timeout_s=5 stonith_proof=false production_fencing=false multi_host=false\n'
    fi
    printf 'scenarios: positive-network-partition-container-fence-promote client-retry rebuild-rejoin-basebackup-verifybackup negative-witness-minority-no-majority stale-epoch-refusal negative-injected-fence-failure-unconfirmed syncrep-timeout-commit-prepared-cancel-terminate\n'
    printf 'syncrep_timeout: normal-commit-statement_timeout=ignored commit-prepared-timeout=warning+local-commit big-prepared=5x8000-savepoints-1ms cancel-terminate-disconnect=warning+local-commit bounded=true\n'
    if [ "$EXPERIMENTAL_HA_MULTICONTAINER" -eq 1 ]; then
        printf 'experimental_ha_multicontainer=1 (live Docker drill enabled; production_supported=false; multi_host=false; consensus_simulation=true)\n'
    else
        printf 'experimental_ha_multicontainer=0 (live requires --experimental-ha-multicontainer)\n'
    fi
    exit 0
fi

# --- Live Docker drill -----------------------------------------------------

if ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
    usage_error "docker CLI not found (required for live multi-container drill)"
fi
if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
    usage_error "Docker daemon is not reachable via '$DOCKER_BIN info'"
fi
if ! "$DOCKER_BIN" image inspect "$PG_IMAGE" >/dev/null 2>&1; then
    usage_error "official PostgreSQL image '$PG_IMAGE' is not present locally (docker pull $PG_IMAGE)"
fi

# --- Reporting / cleanup helpers -------------------------------------------

# shellcheck disable=SC2329
json_escape() {
    printf '%s' "$1" | tr '\n\t\r' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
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
    "$PERL_BIN" -MTime::HiRes=time -e 'printf "%.0f\n", time() * 1000'
}

sleep_ms() {
    local delay_ms=$1
    if [ "$delay_ms" -le 0 ]; then
        return 0
    fi
    sleep "$(printf '%d.%03d' $((delay_ms / 1000)) $((delay_ms % 1000)))"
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

record_transition() {
    local scenario=$1
    local from_state=$2
    local to_state=$3
    local reason=$4
    local at_ms elapsed_ms
    at_ms=$(now_ms)
    elapsed_ms=$((at_ms - SCENARIO_START_MS))
    if [ "$elapsed_ms" -lt 0 ]; then elapsed_ms=0; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$scenario" "$from_state" "$to_state" "$reason" "$at_ms" "$elapsed_ms" >> "$TRANSITIONS_FILE"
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
    local first=1 scenario from_state to_state reason at_ms elapsed_ms
    if [ ! -f "$TRANSITIONS_FILE" ]; then
        return 0
    fi
    while IFS=$'\t' read -r scenario from_state to_state reason at_ms elapsed_ms; do
        [ -z "$scenario" ] && continue
        if [ "$first" -eq 1 ]; then first=0; else printf ','; fi
        printf '{"scenario":"%s","from":"%s","to":"%s","reason":"%s","at_ms":%s,"elapsed_ms":%s}' \
            "$(json_escape "$scenario")" "$(json_escape "$from_state")" "$(json_escape "$to_state")" \
            "$(json_escape "$reason")" "$at_ms" "$elapsed_ms"
    done < "$TRANSITIONS_FILE"
}

# shellcheck disable=SC2329
emit_containers_json() {
    printf '{"primary":"%s","standby":"%s","coordinator":"%s","witness1":"%s","witness2":"%s","witness3":"%s"}' \
        "$(json_escape "$PRIMARY_C")" "$(json_escape "$STANDBY_C")" "$(json_escape "$COORD_C")" \
        "$(json_escape "$W1_C")" "$(json_escape "$W2_C")" "$(json_escape "$W3_C")"
}

# shellcheck disable=SC2329
emit_volumes_json() {
    printf '["%s","%s","%s","%s","%s"]' \
        "$(json_escape "$PRIMARY_VOL")" "$(json_escape "$STANDBY_VOL")" \
        "$(json_escape "$W1_VOL")" "$(json_escape "$W2_VOL")" "$(json_escape "$W3_VOL")"
}

# shellcheck disable=SC2329
write_report_to() {
    local out=$1 now_utc duration error_json steps_json votes_json transitions_json
    local sla_rto_json sla_rpo_json fence_scope fence_policy fence_action fence_confirmation nf_signal
    if [ -n "$SLA_RTO_MS" ]; then sla_rto_json=$SLA_RTO_MS; else sla_rto_json=null; fi
    if [ -n "$SLA_RPO_ROWS" ]; then sla_rpo_json=$SLA_RPO_ROWS; else sla_rpo_json=null; fi
    if [ "$FENCE_PROVIDER" = "external_command" ]; then
        fence_scope="operator_supplied_external_command"
        fence_policy="automatic-external-command"
        fence_action="external fence command (operator-supplied, raw command redacted): PGRUST_FENCE_NODE=primary PGRUST_FENCE_EPOCH=$POSITIVE_EPOCH PGRUST_FENCE_TARGET=$PRIMARY_C"
        fence_confirmation="external fencing command exit 0 within timeout + bounded write probe rejected"
    else
        fence_scope="local_docker_daemon"
        fence_policy="automatic-container-stop"
        fence_action="docker stop --timeout 5 container $PRIMARY_C"
        fence_confirmation="docker inspect State.Running=false + bounded write probe rejected"
    fi
    if [ -n "$FENCE_FAIL_SIGNAL" ]; then
        nf_signal=$FENCE_FAIL_SIGNAL
    else
        nf_signal="primary_sql_probe_failed_network_partitioned: sql_probe=$FENCE_FAIL_PROBE; ${FENCE_PROVIDER}_injected_failure; fence unconfirmed"
    fi
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    duration=$(( $(date +%s) - START_EPOCH ))
    if [ -n "$ERROR_MESSAGE" ]; then
        error_json="\"$(json_escape "$ERROR_MESSAGE")\""
    else
        error_json="\"\""
    fi
    steps_json=$(emit_steps_json)
    votes_json=$(emit_votes_json)
    transitions_json=$(emit_transitions_json)
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "drill": "ha_multicontainer_failover",\n'
        printf '  "status": "%s",\n' "$(json_escape "$FINAL_STATUS")"
        printf '  "exit_code": %s,\n' "${FINAL_EXIT:-1}"
        printf '  "started_at_utc": "%s",\n' "$(json_escape "$START_UTC")"
        printf '  "finished_at_utc": "%s",\n' "$now_utc"
        printf '  "duration_seconds": %s,\n' "$duration"
        printf '  "error": %s,\n' "$error_json"
        printf '  "experimental_ha_multicontainer": true,\n'
        printf '  "production_supported": false,\n'
        printf '  "automatic_failover": true,\n'
        printf '  "automatic_fencing": true,\n'
        printf '  "fencing_kind": "%s",\n' "$(json_escape "$FENCE_PROVIDER")"
        printf '  "fencing_provider": "%s",\n' "$(json_escape "$FENCE_PROVIDER")"
        printf '  "fencing_command_configured": %s,\n' "$(json_bool "$FENCE_COMMAND_CONFIGURED")"
        printf '  "fencing_scope": "%s",\n' "$(json_escape "$fence_scope")"
        printf '  "multi_host": false,\n'
        printf '  "consensus_simulation": true,\n'
        printf '  "stonith_proof": false,\n'
        printf '  "production_fencing": false,\n'
        printf '  "topology": "single-Docker-host disposable containers on an isolated user-defined bridge network (separate containers/PID namespaces/network namespaces for primary, standby, 3 Perl TCP witness containers and coordinator; no published host ports; not multi-host/physical network separation, not production consensus, not STONITH/hardware fencing, not production failure detector or HA/SLA evidence)",\n'
        printf '  "gate": {"flag": "--experimental-ha-multicontainer", "default_exit_code": 3, "live_flag_enabled": true, "bounded_config": true},\n'
        printf '  "config": {"timeout_seconds": %s, "lease_ms": %s, "renew_ms": %s, "failure_timeout_ms": %s, "probe_interval_ms": %s, "failure_threshold": %s, "promote_timeout_ms": %s, "fencing_timeout_seconds": %s, "bounded": true, "rto_scope": "single-Docker-host disposable lab observation only; not production SLA"},\n' \
            "$TIMEOUT" "$LEASE_MS" "$RENEW_MS" "$FAILURE_TIMEOUT_MS" "$PROBE_INTERVAL_MS" "$FAILURE_THRESHOLD" "$PROMOTE_TIMEOUT_MS" "$FENCE_TIMEOUT_USED"
        printf '  "docker": {"network": "%s", "network_driver": "bridge", "subnet": "%s", "containers": %s, "container_ips": {"primary": "%s", "standby": "%s"}, "volumes": %s, "published_host_ports": [], "server_user": "postgres", "pgrust_bin_mount": "read_only", "container_isolation": "separate containers with separate PID and network namespaces on user-defined Docker bridge", "single_docker_host": true, "multi_host": false},\n' \
            "$(json_escape "$NET_NAME")" "$(json_escape "$NET_SUBNET")" "$(emit_containers_json)" \
            "$(json_escape "$PRIMARY_IP")" "$(json_escape "$STANDBY_IP")" "$(emit_volumes_json)"
        printf '  "pg_tools_version": "%s",\n' "$(json_escape "$PG_TOOLS_VERSION")"
        printf '  "pgrust_version": "%s",\n' "$(json_escape "$PGRUST_VERSION")"
        printf '  "pgrust_initdb_version": "%s",\n' "$(json_escape "$PGRUST_INITDB_VERSION")"
        printf '  "witnesses": {"voters": %s, "majority": %s, "model": "3-independent-container-perl-tcp-witnesses", "port": %s, "persistent_state_volumes": true, "transport": "tcp-over-isolated-docker-bridge"},\n' \
            "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$WITNESS_PORT"
        printf '  "lease": {"voters": %s, "majority": %s, "model": "container-perl-tcp-witness-simulation", "initial_epoch": %s, "new_epoch": %s, "minority_attempt_epoch": %s, "stale_epoch": %s, "fence_failure_attempt_epoch": %s, "epochs_monotonic": true,\n' \
            "$QUORUM_VOTERS" "$QUORUM_MAJORITY" "$INITIAL_EPOCH" "$POSITIVE_EPOCH" "$MINORITY_EPOCH" "$STALE_EPOCH" "$FENCE_FAIL_EPOCH"
        printf '    "initial": {"epoch": %s, "candidate": "primary", "grants": %s, "available": %s, "votes_required": %s, "majority": %s, "granted": %s},\n' \
            "$INITIAL_EPOCH" "$INITIAL_LEASE_GRANTS" "$INITIAL_LEASE_AVAILABLE" "$QUORUM_MAJORITY" "$(json_bool "$INITIAL_LEASE_MAJORITY")" "$(json_bool "$INITIAL_LEASE_GRANTED")"
        printf '    "renewal_loop": {"enabled": true, "healthy_renewals": %s, "renew_interval_ms": %s, "last_good_ms": %s, "stopped": true},\n' \
            "$HEALTHY_RENEWAL_COUNT" "$RENEW_MS" "$LEASE_LAST_GOOD_MS"
        printf '    "healthy_renewal": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s},\n' \
            "$INITIAL_EPOCH" "$HEALTHY_RENEWAL_LAST_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$HEALTHY_RENEWAL_OK")" "$(json_bool "$HEALTHY_RENEWAL_OK")"
        printf '    "positive_promotion_quorum": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s},\n' \
            "$POSITIVE_EPOCH" "$POSITIVE_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$POSITIVE_MAJORITY")" "$(json_bool "$POSITIVE_GRANTED")"
        printf '    "minority_renewal": {"epoch": %s, "candidate": "standby", "grants": %s, "available": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"},\n' \
            "$POSITIVE_EPOCH" "$MINORITY_RENEWAL_GRANTS" "$MINORITY_RENEWAL_AVAILABLE" "$QUORUM_MAJORITY" \
            "$(json_escape "$MINORITY_RENEWAL_CODE")" "$(json_escape "$MINORITY_RENEWAL_REASON")"
        printf '    "minority_promotion_attempt": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"},\n' \
            "$MINORITY_EPOCH" "$MINORITY_PROMO_GRANTS" "$QUORUM_MAJORITY" \
            "$(json_escape "$MINORITY_PROMO_CODE")" "$(json_escape "$MINORITY_PROMO_REASON")"
        printf '    "stale_epoch_promotion_attempt": {"epoch": %s, "candidate": "standby", "grants": %s, "votes_required": %s, "majority": false, "granted": false, "refusal_code": "%s", "refusal_reason": "%s"},\n' \
            "$STALE_EPOCH" "$STALE_GRANTS" "$QUORUM_MAJORITY" "$(json_escape "$STALE_CODE")" "$(json_escape "$STALE_REASON")"
        printf '    "fence_failure_quorum": {"epoch": %s, "candidate": "primary", "grants": %s, "votes_required": %s, "majority": %s, "granted": %s}},\n' \
            "$FENCE_FAIL_EPOCH" "$FENCE_FAIL_QUORUM_GRANTS" "$QUORUM_MAJORITY" "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")" "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")"
        printf '  "quorum_votes": [%s],\n' "$votes_json"
        printf '  "state_machine": {"name": "experimental_multicontainer_failover_state_machine", "states": ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"], "terminal_refusal_state": "REFUSED", "bounded": true, "transition_count": %s, "transitions": [%s]},\n' \
            "$(wc -l < "$TRANSITIONS_FILE" | tr -d ' ')" "$transitions_json"
        printf '  "failure_detection": {"model": "bounded-probe-disposable-auto-coordinator", "probes": ["primary_sql_bounded", "primary_container_network_state", "lease_renewal_majority", "lease_expiry", "sync_standby_state", "container_running_state"],\n'
        printf '    "positive": {"detected": true, "signal": "primary_sql_probe_failed_lease_expired_replication_partitioned", "primary_sql_probe": "%s", "lease_expired": true, "replication_sync": false, "failure_timeout_ms": %s, "failure_threshold": %s, "consecutive_failed_probes": %s, "probe_interval_ms": %s, "failure_injected_at_ms": %s, "detected_at_ms": %s},\n' \
            "$(json_escape "$PRIMARY_SQL_PROBE")" "$FAILURE_TIMEOUT_MS" "$FAILURE_THRESHOLD" "$POSITIVE_FAILURE_PROBES" "$PROBE_INTERVAL_MS" "$POSITIVE_INJECTED_MS" "$POSITIVE_DETECTED_MS"
        printf '    "minority": {"detected": true, "signal": "lease_renewal_majority_lost: grants=%s/3 code=%s; witness containers 2/3 stopped", "lease_grants": %s, "refusal_code": "%s"},\n' \
            "$MINORITY_RENEWAL_GRANTS" "$(json_escape "$MINORITY_RENEWAL_CODE")" "$MINORITY_RENEWAL_GRANTS" "$(json_escape "$MINORITY_RENEWAL_CODE")"
        printf '    "fence_failure": {"detected": true, "signal": "primary_sql_probe_failed_network_partitioned; %s_injected_failure; fence unconfirmed", "lease_expired": false, "primary_sql_alive": false, "fence_injected_failure": true, "failure_injected_at_ms": %s, "detected_at_ms": %s}},\n' \
            "$(json_escape "$FENCE_PROVIDER")" "$FENCE_FAIL_INJECTED_MS" "$FENCE_FAIL_DETECTED_MS"
        printf '  "fence": {"kind": "%s", "provider": "%s", "scope": "%s", "policy": "%s", "action": "%s", "command_configured": %s, "timeout_seconds": %s, "result": "%s", "timed_out": %s, "evidence_captured": %s, "durations_ms": %s, "output_excerpt": "%s", "attempted": %s, "performed": %s, "confirmed": %s, "confirmation_method": "%s", "container_running_before": %s, "container_running_after": %s, "exit_code": "%s", "before_promotion": %s, "fence_confirmed_before_promotion": %s, "post_fence_write_probe": "%s", "old_primary_accepted_write_after_fence": %s, "post_promotion_write_probe": "%s", "old_primary_accepted_write_after_promotion": %s},\n' \
            "$(json_escape "$FENCE_PROVIDER")" "$(json_escape "$FENCE_PROVIDER")" "$(json_escape "$fence_scope")" "$(json_escape "$fence_policy")" \
            "$(json_escape "$fence_action")" "$(json_bool "$FENCE_COMMAND_CONFIGURED")" "$FENCE_TIMEOUT_USED" \
            "$(json_escape "$FENCE_RESULT")" "$(json_bool "$FENCE_TIMED_OUT")" "$(json_bool "$FENCE_EVIDENCE_CAPTURED")" \
            "$FENCE_DURATION_MS" "$(json_escape "$FENCE_OUTPUT_EXCERPT")" \
            "$(json_bool "$FENCE_ATTEMPTED")" "$(json_bool "$FENCE_PERFORMED")" "$(json_bool "$FENCE_CONFIRMED")" "$(json_escape "$fence_confirmation")" \
            "$(json_escape "$FENCE_RUNNING_BEFORE")" "$(json_escape "$FENCE_RUNNING_AFTER")" "$(json_escape "$FENCE_EXIT_CODE")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_CONFIRMED")" \
            "$(json_escape "$FENCE_POST_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_FENCE")" \
            "$(json_escape "$FENCE_POST_PROMOTION_PROBE")" "$(json_bool "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION")"
        printf '  "promotion": {"allowed": %s, "performed": %s, "allowed_reason": "%s", "pg_promote_result": "%s", "fence_before_promote": %s, "fence_confirmed_before_promote": %s, "quorum_majority": %s, "quorum_epoch": %s, "automatic_failover": %s, "refused_minority": %s, "refused_minority_reason": "%s", "refused_fence_unconfirmed": %s, "refused_fence_unconfirmed_reason": "%s", "refused_stale_epoch": %s, "refused_stale_epoch_reason": "%s", "refused_attempt_created_timeline": %s, "copied_sync_names": "%s", "copied_sync_names_cleared": %s, "post_promote_rows": "%s"},\n' \
            "$(json_bool "$PROMOTION_ALLOWED")" "$(json_bool "$PROMOTION_PERFORMED")" \
            "$(json_escape "$PROMOTION_ALLOWED_REASON")" "$(json_escape "$PROMOTION_PG_RESULT")" \
            "$(json_bool "$FENCE_BEFORE_PROMOTION")" "$(json_bool "$FENCE_CONFIRMED")" \
            "$(json_bool "$POSITIVE_MAJORITY")" "$POSITIVE_EPOCH" "$(json_bool "$AUTO_FAILOVERS")" \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_PROMO_CODE")" \
            "$(json_bool "$FENCE_FAIL_REFUSED")" "$(json_escape "$FENCE_FAIL_CODE")" \
            "$(json_bool "$STALE_REFUSED")" "$(json_escape "$STALE_CODE")" \
            "$(json_bool "$REFUSED_ATTEMPT_CREATED_TIMELINE")" \
            "$(json_escape "$COPIED_SYNC_NAMES")" "$(json_bool "$COPIED_SYNC_CLEARED")" \
            "$(json_escape "$POST_PROMOTE_ROWS")"
        printf '  "old_timeline": %s,\n' "$OLD_TIMELINE"
        printf '  "new_timeline": %s,\n' "$NEW_TIMELINE"
        printf '  "timeline_bumped": %s,\n' "$(json_bool "$TIMELINE_BUMPED")"
        printf '  "acked_rows": "%s",\n' "$(json_escape "$ACKED_ROWS")"
        printf '  "acked_checksum": "%s",\n' "$(json_escape "$ACKED_CHECKSUM")"
        printf '  "local_only_rows": "%s",\n' "$(json_escape "$LOCAL_ONLY_ROWS")"
        printf '  "unacked_rows": "%s",\n' "$(json_escape "$UNACKED_ROWS")"
        printf '  "unacked_sync_attempt": {"row": 903, "wait_event": "%s", "timed_out": %s, "committed": %s, "no_silent_ack": %s, "output": "%s"},\n' \
            "$(json_escape "$UNACKED_WAIT_EVENT")" "$(json_bool "$UNACKED_TIMEOUT")" \
            "$(json_bool "$UNACKED_COMMITTED")" "$(json_bool "$UNACKED_NO_SILENT_ACK")" \
            "$(json_escape "$UNACKED_OUT")"
        printf '  "acked_rows_preserved": %s,\n' "$(json_bool "$ACKED_ROWS_PRESERVED")"
        printf '  "local_only_absent_on_promoted": %s,\n' "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")"
        printf '  "no_dual_writable_rows": %s,\n' "$(json_bool "$NO_DUAL_WRITABLE_ROWS")"
        printf '  "blocked_sync": {"wait_event": "%s", "unacked_row": 903, "timeout_without_sync_ack": %s, "committed_after_timeout": %s, "local_only_row": 902, "local_commit_after_partition": true},\n' \
            "$(json_escape "$UNACKED_WAIT_EVENT")" "$(json_bool "$UNACKED_TIMEOUT")" "$(json_bool "$UNACKED_COMMITTED")"
        printf '  "syncrep_timeout": {"status": "%s", "scenario": "sync standby container network-disconnected; real SyncRep timeout/cancel semantics checked against PostgreSQL 18 C contract", "standby_partitioned": %s, "standby_container": "%s", "c_contract_verified": %s, "statement_timeout_commit_ignored": %s, "normal_sync_commit": {"row": %s, "statement_timeout_ms": 500, "observed_ms": %s, "timeout_ignored": %s, "alive_after_1200ms": %s, "wait_event": "%s", "row_committed_before_release": %s, "release": "%s", "release_rc": %s, "release_elapsed_ms": %s, "warning": %s, "local_commit": %s}, "commit_prepared": {"iterations": %s, "big_savepoints": %s, "statement_timeout_ms": 1, "all_rc_zero": %s, "all_warning": %s, "all_local_commit": %s, "duration_min_ms": %s, "duration_max_ms": %s, "hang_detected": %s, "waiters_final": %s, "prepared_final": %s, "normal_500ms": {"rc": %s, "elapsed_ms": %s, "warning": %s, "local_commit": %s, "prepared_left": %s}}, "cancel": {"row": %s, "wait_event": "%s", "rc": %s, "elapsed_ms": %s, "warning": %s, "local_commit": %s}, "terminate": {"row": %s, "wait_event": "%s", "rc": %s, "elapsed_ms": %s, "warning": %s, "local_commit": %s, "backend_gone": %s, "connection_lost": %s}, "client_disconnect": {"row": %s, "wait_event": "%s", "backend_still_waiting": %s, "replicated_after_resume": %s}, "primary_rows_before_resume": %s, "standby_rows_before_resume": %s, "restored": %s, "replication_resumed": %s, "post_resume_sync_row": %s, "post_resume_sync_ok": %s, "rows": "%s", "rows_checksum": "%s", "primary_checksum": "%s", "standby_checksum": "%s", "checksums_match": %s, "waiters_final": %s, "prepared_final": %s, "no_silent_sync_ack": %s},\n' \
            "$(json_escape "$SYNCT_STATUS")" "$(json_bool "$SYNCT_PARTITIONED")" "$(json_escape "$SYNCT_STANDBY_CONTAINER")" \
            "$(json_bool "$SYNCT_C_CONTRACT_VERIFIED")" "$(json_bool "$SYNCT_STATEMENT_TIMEOUT_COMMIT_IGNORED")" \
            "$SYNCT_NORMAL_ROW" "$SYNCT_NORMAL_OBSERVED_MS" "$(json_bool "$SYNCT_STATEMENT_TIMEOUT_COMMIT_IGNORED")" \
            "$(json_bool "$SYNCT_NORMAL_ALIVE")" "$(json_escape "$SYNCT_NORMAL_WAIT_EVENT")" \
            "$(json_bool "$SYNCT_NORMAL_ROW_BEFORE_RELEASE")" "$(json_escape "$SYNCT_NORMAL_RELEASE")" \
            "$SYNCT_NORMAL_RELEASE_RC" "$SYNCT_NORMAL_RELEASE_MS" "$(json_bool "$SYNCT_NORMAL_WARNING")" "$(json_bool "$SYNCT_NORMAL_LOCAL_COMMIT")" \
            "$SYNCT_CP_ITERATIONS" "$SYNCT_BIG_SAVEPOINTS" "$(json_bool "$SYNCT_CP_BIG_ALL_RC_ZERO")" \
            "$(json_bool "$SYNCT_CP_BIG_ALL_WARNING")" "$(json_bool "$SYNCT_CP_BIG_ALL_LOCAL_COMMIT")" \
            "$SYNCT_CP_BIG_DURATION_MIN_MS" "$SYNCT_CP_BIG_DURATION_MAX_MS" "$(json_bool "$SYNCT_CP_HANG_DETECTED")" \
            "$SYNCT_CP_WAITERS_FINAL" "$SYNCT_CP_PREPARED_FINAL" \
            "$SYNCT_CP_500_RC" "$SYNCT_CP_500_ELAPSED_MS" "$(json_bool "$SYNCT_CP_500_WARNING")" \
            "$(json_bool "$SYNCT_CP_500_LOCAL_COMMIT")" "$SYNCT_CP_500_PREPARED_LEFT" \
            "$SYNCT_CANCEL_ROW" "$(json_escape "$SYNCT_CANCEL_WAIT_EVENT")" "$SYNCT_CANCEL_RC" "$SYNCT_CANCEL_ELAPSED_MS" \
            "$(json_bool "$SYNCT_CANCEL_WARNING")" "$(json_bool "$SYNCT_CANCEL_LOCAL_COMMIT")" \
            "$SYNCT_TERMINATE_ROW" "$(json_escape "$SYNCT_TERMINATE_WAIT_EVENT")" "$SYNCT_TERMINATE_RC" "$SYNCT_TERMINATE_ELAPSED_MS" \
            "$(json_bool "$SYNCT_TERMINATE_WARNING")" "$(json_bool "$SYNCT_TERMINATE_LOCAL_COMMIT")" \
            "$(json_bool "$SYNCT_TERMINATE_BACKEND_GONE")" "$(json_bool "$SYNCT_TERMINATE_CONN_LOST")" \
            "$SYNCT_DISCONNECT_ROW" "$(json_escape "$SYNCT_DISCONNECT_WAIT_EVENT")" \
            "$(json_bool "$SYNCT_DISCONNECT_BACKEND_STILL_WAITING")" "$(json_bool "$SYNCT_DISCONNECT_REPLICATED")" \
            "$SYNCT_PRIMARY_ROWS_BEFORE_RESUME" "$SYNCT_STANDBY_ROWS_BEFORE_RESUME" \
            "$(json_bool "$SYNCT_RESTORED")" "$(json_bool "$SYNCT_REPLICATION_RESUMED")" \
            "$SYNCT_POST_RESUME_ROW" "$(json_bool "$SYNCT_POST_RESUME_SYNC_OK")" "$(json_escape "$SYNCT_ROWS")" \
            "$(json_escape "$SYNCT_ROWS_CHECKSUM")" "$(json_escape "$SYNCT_PRIMARY_CHECKSUM")" \
            "$(json_escape "$SYNCT_STANDBY_CHECKSUM")" "$(json_bool "$SYNCT_CHECKSUMS_MATCH")" \
            "$SYNCT_WAITERS_FINAL" "$SYNCT_PREPARED_FINAL" "$(json_bool "$SYNCT_NO_SILENT_SYNC_ACK")"
        printf '  "negative_minority": {"injected": true, "scenario": "stop witness containers w2/w3 (2/3 unavailable), attempt lease renewal and standby promotion", "failure_signal": "lease_renewal_majority_lost: grants=%s/3 code=%s; witnesses w2/w3 containers stopped", "refused": %s, "refusal_code": "%s", "grants": %s, "votes_required": %s, "fence_attempted": false, "fence_not_attempted": %s, "promotion_attempted": false, "promotion_not_attempted": %s, "standby_in_recovery": %s, "timeline_unchanged": %s, "stale_epoch_refused": %s, "stale_epoch_code": "%s", "stale_epoch_grants": %s, "stale_epoch_timeline_unchanged": %s, "stale_epoch_standby_in_recovery": %s},\n' \
            "$MINORITY_RENEWAL_GRANTS" "$(json_escape "$MINORITY_RENEWAL_CODE")" \
            "$(json_bool "$MINORITY_REFUSED")" "$(json_escape "$MINORITY_PROMO_CODE")" \
            "$MINORITY_PROMO_GRANTS" "$QUORUM_MAJORITY" \
            "$(json_bool "$MINORITY_NO_FENCE")" "$(json_bool "$MINORITY_NO_PROMOTE")" \
            "$(json_bool "$MINORITY_STANDBY_RECOVERY")" "$(json_bool "$MINORITY_TIMELINE_UNCHANGED")" \
            "$(json_bool "$STALE_REFUSED")" "$(json_escape "$STALE_CODE")" "$STALE_GRANTS" \
            "$(json_bool "$STALE_TIMELINE_UNCHANGED")" "$(json_bool "$STALE_STANDBY_RECOVERY")"
        printf '  "negative_fence_failure": {"injected": true, "scenario": "partition current primary and inject %s fence command failure (nonexistent target) with witness majority epoch %s available", "failure_signal": "%s", "quorum_granted": %s, "quorum_epoch": %s, "quorum_grants": %s, "fence_provider": "%s", "fence_attempted": %s, "fence_confirmed": %s, "fence_action": "%s", "fence_error": "%s", "fence_exit_code": "%s", "fence_result": "%s", "fence_timed_out": %s, "fence_evidence_captured": %s, "fence_output_excerpt": "%s", "old_primary_running_after_fence": %s, "old_primary_alive": %s, "write_probe": "%s", "refused": %s, "refusal_code": "%s", "refusal_reason": "%s", "promotion_attempted": false, "promotion_not_attempted": %s, "promotion_performed": false, "standby_in_recovery": %s, "timeline_unchanged": %s, "no_dual_writable": %s, "standby_rejected_write_probe": %s, "restored": %s, "replication_resumed": %s},\n' \
            "$(json_escape "$FENCE_PROVIDER")" "$FENCE_FAIL_EPOCH" "$(json_escape "$nf_signal")" \
            "$(json_bool "$FENCE_FAIL_QUORUM_MAJORITY")" "$FENCE_FAIL_EPOCH" "$FENCE_FAIL_QUORUM_GRANTS" "$(json_escape "$FENCE_FAIL_PROVIDER")" \
            "$(json_bool "$FENCE_FAIL_ATTEMPTED")" "$(json_bool "$FENCE_FAIL_CONFIRMED")" \
            "$(json_escape "$FENCE_FAIL_ACTION")" "$(json_escape "$FENCE_FAIL_ERROR")" \
            "$(json_escape "$FENCE_FAIL_EXIT_CODE")" "$(json_escape "$FENCE_FAIL_RESULT")" \
            "$(json_bool "$FENCE_FAIL_TIMED_OUT")" "$(json_bool "$FENCE_FAIL_EVIDENCE_CAPTURED")" "$(json_escape "$FENCE_FAIL_OUTPUT_EXCERPT")" \
            "$(json_bool "$FENCE_FAIL_OLD_PRIMARY_RUNNING_AFTER")" "$(json_bool "$FENCE_FAIL_OLD_PRIMARY_ALIVE")" \
            "$(json_escape "$FENCE_FAIL_PROBE")" "$(json_bool "$FENCE_FAIL_REFUSED")" \
            "$(json_escape "$FENCE_FAIL_CODE")" "$(json_escape "$FENCE_FAIL_REASON")" \
            "$(json_bool "$FENCE_FAIL_PROMOTE_NOT_ATTEMPTED")" \
            "$(json_bool "$FENCE_FAIL_STANDBY_RECOVERY")" "$(json_bool "$FENCE_FAIL_TIMELINE_UNCHANGED")" \
            "$(json_bool "$FENCE_FAIL_NO_DUAL_WRITE")" "$(json_bool "$FENCE_FAIL_NO_DUAL_WRITE")" \
            "$(json_bool "$FENCE_FAIL_RESTORED")" "$(json_bool "$FENCE_FAIL_REPLICATION_RESUMED")"
        printf '  "client_retry": {"from": "host-orchestrated coordinator container", "target": "%s", "bounded": true, "attempts": %s, "failed_attempts": %s, "elapsed_ms": %s, "succeeded": %s, "row": 904, "last_error": "%s"},\n' \
            "$(json_escape "$CLIENT_TARGET")" "$CLIENT_ATTEMPTS" "$CLIENT_FAILED_ATTEMPTS" \
            "$CLIENT_ELAPSED_MS" "$(json_bool "$CLIENT_SUCCEEDED")" "$(json_escape "$CLIENT_LAST_ERROR")"
        printf '  "rejoin": {"rebuilt_via_pg_basebackup": %s, "pg_verifybackup": %s, "timeline_replaced": %s, "received_tli": %s, "caught_up": %s, "checksum": "%s", "async_state": "%s", "sync_state": "%s", "acked_rows_preserved": %s, "local_only_excluded": %s, "new_sync_rows": "%s", "new_sync_checksum": "%s", "new_sync_rows_replicated": %s, "final_checksum": "%s", "final_timeline": %s},\n' \
            "$(json_bool "$REBUILD_BASEBACKUP")" "$(json_bool "$REBUILD_VERIFYBACKUP")" \
            "$(json_bool "$REJOIN_TIMELINE_REPLACED")" "$REJOIN_RECEIVED_TLI" "$(json_bool "$REJOIN_CAUGHT_UP")" \
            "$(json_escape "$REJOIN_CHECKSUM")" "$(json_escape "$REJOIN_ASYNC_STATE")" "$(json_escape "$REJOIN_SYNC_STATE")" \
            "$(json_bool "$REJOIN_ACKED_OK")" "$(json_bool "$REJOIN_LOCAL_EXCLUDED")" \
            "$(json_escape "$NEW_SYNC_ROWS")" "$(json_escape "$NEW_SYNC_CHECKSUM")" \
            "$(json_bool "$REJOIN_NEW_SYNC_OK")" "$(json_escape "$FINAL_CHECKSUM")" "$FINAL_TIMELINE"
        printf '  "rto_rpo": {"scope": "single-Docker-host disposable lab observation only; not production SLA", "failure_injected_at_ms": %s, "failure_detected_at_ms": %s, "fence_started_at_ms": %s, "fence_completed_at_ms": %s, "promotion_started_at_ms": %s, "promotion_completed_at_ms": %s, "client_success_at_ms": %s, "rto_ms": %s, "rto_definition": "failure_detected_at_ms to first successful client write/read on promoted primary (row 904)", "failover_rto_ms": %s, "client_reconnect_ms": %s, "acked_rows_committed": %s, "local_only_rows_committed": %s, "unacked_rows_committed": %s, "acked_rpo_rows_lost": %s, "rpo_rows_lost": %s, "acked_rows_preserved": %s, "local_only_rows_excluded_on_promoted": %s, "rpo": {"acked_rows_committed": %s, "acked_rows_lost": %s, "local_only_rows_excluded": %s, "unacked_rows_committed": %s, "rpo_rows_lost": %s, "acked_rows_preserved": %s, "local_only_rows_excluded_on_promoted": %s}},\n' \
            "$POSITIVE_INJECTED_MS" "$POSITIVE_DETECTED_MS" "$POSITIVE_FENCE_STARTED_MS" "$POSITIVE_FENCE_COMPLETED_MS" \
            "$POSITIVE_PROMOTION_STARTED_MS" "$POSITIVE_PROMOTION_COMPLETED_MS" "$CLIENT_SUCCESS_MS" "$FAILOVER_RTO_DETECTED_TO_CLIENT_MS" \
            "$FAILOVER_RTO_MS" "$CLIENT_ELAPSED_MS" \
            "$ACKED_ROWS_COMMITTED" "$LOCAL_ONLY_ROWS_COMMITTED" "$UNACKED_ROWS_COMMITTED" "$RPO_ROWS_LOST" "$RPO_ROWS_LOST" \
            "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")" \
            "$ACKED_ROWS_COMMITTED" "$RPO_ROWS_LOST" "$LOCAL_ONLY_ROWS_COMMITTED" "$UNACKED_ROWS_COMMITTED" "$RPO_ROWS_LOST" \
            "$(json_bool "$ACKED_ROWS_PRESERVED")" "$(json_bool "$LOCAL_ONLY_ABSENT_ON_PROMOTED")"
        printf '  "sla": {"scope": "operator-specified lab threshold evaluation only; report-only unless --enforce-sla; not production SLA", "rto_ms_limit": %s, "rpo_rows_limit": %s, "observed_rto_ms": %s, "observed_rpo_rows": %s, "rto_check": "%s", "rpo_check": "%s", "overall": "%s", "enforce": %s, "report_only": %s, "rto_definition": "failure detected to first successful client write/read on promoted primary", "rpo_definition": "acked committed rows lost on promoted primary after injected local-only/unacked gap"},\n' \
            "$sla_rto_json" "$sla_rpo_json" "$FAILOVER_RTO_DETECTED_TO_CLIENT_MS" "$RPO_ROWS_LOST" \
            "$(json_escape "$SLA_RTO_STATUS")" "$(json_escape "$SLA_RPO_STATUS")" "$(json_escape "$SLA_OVERALL_STATUS")" \
            "$(json_bool "$ENFORCE_SLA")" "$(json_bool "$((1 - ENFORCE_SLA))")"
        printf '  "cleanup": {"performed": %s, "kept": %s, "containers_removed": %s, "network_removed": %s, "volumes_removed": %s, "published_host_ports": [], "leftover_containers": %s, "leftover_networks": %s, "leftover_volumes": %s, "error": "%s"},\n' \
            "$(json_bool "$CLEANUP_PERFORMED")" "$(json_bool "$CLEANUP_KEPT")" \
            "$(json_bool "$CLEANUP_CONTAINERS_REMOVED")" "$(json_bool "$CLEANUP_NETWORK_REMOVED")" \
            "$(json_bool "$CLEANUP_VOLUMES_REMOVED")" "$CLEANUP_LEFTOVER_CONTAINERS" \
            "$CLEANUP_LEFTOVER_NETWORKS" "$CLEANUP_LEFTOVER_VOLUMES" "$(json_escape "$CLEANUP_ERROR")"
        printf '  "steps": [%s]\n' "$steps_json"
        printf '}\n'
    } >"$out"
}

# shellcheck disable=SC2329
emit_report() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/pgrust-ha-multicontainer-report.XXXXXX") || {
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
docker_cleanup() {
    local c v out
    set +e
    if [ -n "$CLIENT_LOOP_PID" ]; then
        kill "$CLIENT_LOOP_PID" 2>/dev/null || true
        wait "$CLIENT_LOOP_PID" 2>/dev/null || true
        CLIENT_LOOP_PID=""
    fi
    if [ -n "$UNACKED_PID" ]; then
        kill "$UNACKED_PID" 2>/dev/null || true
        wait "$UNACKED_PID" 2>/dev/null || true
        UNACKED_PID=""
    fi
    if [ -n "$SYNCT_BG_PID" ]; then
        kill "$SYNCT_BG_PID" 2>/dev/null || true
        wait "$SYNCT_BG_PID" 2>/dev/null || true
        SYNCT_BG_PID=""
    fi
    if [ -n "$RUN_TOKEN" ]; then
        if [ "$KEEP" -eq 1 ]; then
            CLEANUP_KEPT=1
            CLEANUP_PERFORMED=0
        else
            CLEANUP_ERROR=""
            for c in $("$DOCKER_BIN" ps -aq --filter "label=pgrust.w181=$RUN_TOKEN" 2>/dev/null); do
                "$DOCKER_BIN" rm -f "$c" >/dev/null 2>&1 || CLEANUP_ERROR="failed to remove container $c"
            done
            for v in $("$DOCKER_BIN" volume ls -q --filter "label=pgrust.w181=$RUN_TOKEN" 2>/dev/null); do
                "$DOCKER_BIN" volume rm -f "$v" >/dev/null 2>&1 || CLEANUP_ERROR="failed to remove volume $v"
            done
            if [ -n "$NET_NAME" ]; then
                if "$DOCKER_BIN" network inspect "$NET_NAME" >/dev/null 2>&1; then
                    "$DOCKER_BIN" network rm "$NET_NAME" >/dev/null 2>&1 || CLEANUP_ERROR="failed to remove network $NET_NAME"
                fi
            fi
            out=$("$DOCKER_BIN" ps -aq --filter "label=pgrust.w181=$RUN_TOKEN" 2>/dev/null | wc -l | tr -d ' ')
            CLEANUP_LEFTOVER_CONTAINERS=${out:-0}
            out=$("$DOCKER_BIN" volume ls -q --filter "label=pgrust.w181=$RUN_TOKEN" 2>/dev/null | wc -l | tr -d ' ')
            CLEANUP_LEFTOVER_VOLUMES=${out:-0}
            CLEANUP_LEFTOVER_NETWORKS=0
            if [ -n "$NET_NAME" ] && "$DOCKER_BIN" network inspect "$NET_NAME" >/dev/null 2>&1; then
                CLEANUP_LEFTOVER_NETWORKS=1
            fi
            if [ "$CLEANUP_LEFTOVER_CONTAINERS" -eq 0 ] && [ "$CLEANUP_LEFTOVER_VOLUMES" -eq 0 ] && [ "$CLEANUP_LEFTOVER_NETWORKS" -eq 0 ] && [ -z "$CLEANUP_ERROR" ]; then
                CLEANUP_PERFORMED=1
                CLEANUP_CONTAINERS_REMOVED=1
                CLEANUP_NETWORK_REMOVED=1
                CLEANUP_VOLUMES_REMOVED=1
            else
                CLEANUP_PERFORMED=0
                CLEANUP_CONTAINERS_REMOVED=0
                CLEANUP_NETWORK_REMOVED=0
                CLEANUP_VOLUMES_REMOVED=0
                if [ -z "$CLEANUP_ERROR" ]; then
                    CLEANUP_ERROR="leftover resources after cleanup: containers=$CLEANUP_LEFTOVER_CONTAINERS networks=$CLEANUP_LEFTOVER_NETWORKS volumes=$CLEANUP_LEFTOVER_VOLUMES"
                fi
            fi
        fi
    fi
    set -e
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    local saved_exit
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
        # Capture container logs before teardown when possible.
        if [ -n "$LOG_DIR" ] && [ -d "$LOG_DIR" ]; then
            local c
            for c in "$PRIMARY_C" "$STANDBY_C" "$COORD_C" "$W1_C" "$W2_C" "$W3_C"; do
                if [ -n "$c" ]; then
                    "$DOCKER_BIN" logs "$c" >"$LOG_DIR/container-$c.log" 2>&1 || true
                fi
            done
        fi
        if [ -n "$RUN_TOKEN" ]; then
            docker_cleanup
            if [ "$KEEP" -eq 0 ]; then
                if [ "$CLEANUP_PERFORMED" -ne 1 ]; then
                    if [ "$FINAL_STATUS" != "FAIL" ]; then
                        FINAL_STATUS=FAIL
                        FINAL_EXIT=1
                        if [ -z "$ERROR_MESSAGE" ]; then
                            ERROR_MESSAGE="cleanup failed: $CLEANUP_ERROR"
                        fi
                    fi
                fi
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
                info "kept disposable run directory, containers, network and volumes (label pgrust.w181=$RUN_TOKEN): $RUN_DIR"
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

# --- Docker / probe helpers ------------------------------------------------

docker_logs_tail() {
    local c=$1
    "$DOCKER_BIN" logs "$c" 2>&1 | tail -n 60 >&2 || true
}

container_running() {
    local c=$1 state
    state=$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$c" 2>/dev/null || true)
    [ "$state" = "true" ]
}

container_status_line() {
    local c=$1
    "$DOCKER_BIN" inspect -f '{{.State.Status}} exit={{.State.ExitCode}} running={{.State.Running}}' "$c" 2>/dev/null || true
}

container_ip() {
    local c=$1
    "$DOCKER_BIN" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$c" 2>/dev/null || true
}

psql_coord() {
    local host=$1
    shift
    "$DOCKER_BIN" exec "$COORD_C" env PGCONNECT_TIMEOUT=3 psql -X -w -v ON_ERROR_STOP=1 \
        -h "$host" -p "$PG_PORT" -U postgres -d postgres -At "$@"
}

bounded_sql() {
    local host=$1
    local sql=$2
    local secs=$3
    local out=$4
    local rc=0
    if "$DOCKER_BIN" exec "$COORD_C" timeout "$secs" env PGCONNECT_TIMEOUT=1 psql -X -w -v ON_ERROR_STOP=1 \
        -h "$host" -p "$PG_PORT" -U postgres -d postgres -At -c "$sql" >"$out" 2>&1; then
        rc=0
    else
        rc=$?
    fi
    return "$rc"
}

wait_psql_ready() {
    local desc=$1
    local host=$2
    local timeout=$3
    local container=${4:-}
    local end=$(( $(date +%s) + timeout ))
    local out=""
    while :; do
        if out=$(psql_coord "$host" -c "SELECT 1" 2>&1); then
            return 0
        fi
        if [ -n "$container" ] && ! container_running "$container"; then
            docker_logs_tail "$container"
            die "$desc container $container exited before becoming ready: $out"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            if [ -n "$container" ]; then docker_logs_tail "$container"; fi
            die "timed out after ${timeout}s waiting for $desc ($host) readiness: $out"
        fi
        sleep 0.2
    done
}

wait_for_sql() {
    local desc=$1
    local host=$2
    local sql=$3
    local expected=$4
    local timeout=$5
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(psql_coord "$host" -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (host=$host last='$v' expected='$expected')"
        fi
        sleep 0.2
    done
}

wait_container_log() {
    local desc=$1
    local c=$2
    local pattern=$3
    local timeout=$4
    local end=$(( $(date +%s) + timeout ))
    local logs=""
    while :; do
        logs=$("$DOCKER_BIN" logs "$c" 2>&1 || true)
        case "$logs" in
            *"$pattern"*) return 0 ;;
        esac
        if ! container_running "$c"; then
            docker_logs_tail "$c"
            die "$desc container $c exited before logging expected marker '$pattern'"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            docker_logs_tail "$c"
            die "timed out waiting for $desc marker '$pattern' in container $c"
        fi
        sleep 0.2
    done
}

wait_container_stopped() {
    local desc=$1
    local c=$2
    local timeout=$3
    local end=$(( $(date +%s) + timeout ))
    while container_running "$c"; do
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc container $c to stop"
        fi
        sleep 0.1
    done
}

witness_rpc() {
    local host=$1
    local req=$2
    local resp=""
    resp=$("$DOCKER_BIN" exec "$COORD_C" bash /opt/drill/ha_multicontainer_node.sh \
        witness_rpc "$host" "$WITNESS_PORT" "$req" 2>/dev/null || true)
    if [ -z "$resp" ]; then
        resp="UNAVAILABLE code=CLIENT_ERROR"
    fi
    printf '%s\n' "$resp"
}

quorum_vote() {
    local scenario=$1
    local epoch=$2
    local candidate=$3
    local idx=1 host resp decision code
    QV_GRANTS=0
    QV_AVAILABLE=0
    QV_MAJORITY=0
    QV_REFUSAL_CODE=""
        while [ "$idx" -le 3 ]; do
        host="witness$idx"
        resp=$(witness_rpc "$host" "VOTE $epoch $candidate $LEASE_MS")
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
        printf '%s|%s|%s|w%s|%s|%s|%s|%s\n' \
            "$scenario" "$epoch" "$candidate" "$idx" "$WITNESS_PORT" "$decision" "$code" "$resp" >> "$VOTES_FILE"
        idx=$((idx + 1))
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

wait_witness_ready() {
    local desc=$1
    local host=$2
    local timeout=$3
    local container=${4:-}
    local end=$(( $(date +%s) + timeout ))
    local resp=""
    while :; do
        resp=$(witness_rpc "$host" "PING")
        case "$resp" in
            "OK pong") return 0 ;;
        esac
        if [ -n "$container" ] && ! container_running "$container"; then
            docker_logs_tail "$container"
            die "$desc container $container exited before PING succeeded: $resp"
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            if [ -n "$container" ]; then docker_logs_tail "$container"; fi
            die "timed out waiting for $desc witness PING on $host: $resp"
        fi
        sleep 0.2
    done
}

tli_of_host() {
    local host=$1 hex
    hex=$(psql_coord "$host" -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f])
            printf '%s\n' "$((16#$hex))"
            ;;
        *) printf '0\n' ;;
    esac
}

local_psql_primary() {
    local container=$1
    shift
    "$DOCKER_BIN" exec -u postgres "$container" psql -X -w -v ON_ERROR_STOP=1 \
        -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At "$@"
}

probe_write() {
    # probe_write HOST ROW OUT_FILE SECS -> writes classified status to stdout,
    # returns 0 if write was accepted (bad), nonzero if rejected (good).
    local host=$1
    local row=$2
    local out=$3
    local secs=$4
    local rc=0
    local sql="SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES ($row, 'ha_multicontainer_probe');"
    if bounded_sql "$host" "$sql" "$secs" "$out"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        printf 'accepted_rc=0\n'
        return 0
    fi
    if [ "$rc" -eq 124 ]; then
        printf 'timeout\n'
        return 124
    fi
    if grep -qi 'connection refused' "$out" 2>/dev/null; then
        printf 'connection_refused_rc=%s\n' "$rc"
        return 1
    fi
    if grep -qi 'could not connect' "$out" 2>/dev/null || grep -qi 'timeout expired' "$out" 2>/dev/null || grep -qi 'no route to host' "$out" 2>/dev/null; then
        printf 'connect_failed_rc=%s\n' "$rc"
        return 1
    fi
    printf 'failed_rc=%s\n' "$rc"
    return 1
}

start_pgrust_container() {
    local container=$1
    local role=$2
    local alias=$3
    local volume=$4
    local primary_host=${5:-}
    local app_name=${6:-}
    local extra=()
    case "$role" in
        primary)
            extra=(-e "PGPORT=$PG_PORT" -e "PGDATA=/var/lib/pgrust")
            ;;
        standby)
            extra=(-e "PGPORT=$PG_PORT" -e "PGDATA=/var/lib/pgrust" \
                -e "PRIMARY_HOST=$primary_host" -e "APP_NAME=$app_name")
            ;;
        *)
            die "unknown pgrust container role '$role'"
            ;;
    esac
    "$DOCKER_BIN" run -d \
        --name "$container" \
        --hostname "$container" \
        --network "$NET_NAME" \
        --network-alias "$alias" \
        --label "pgrust.w181=$RUN_TOKEN" \
        -v "$volume:/var/lib/pgrust" \
        -v "$NODE_HELPER:/opt/drill/ha_multicontainer_node.sh:ro" \
        -v "$PGRUST_HOST_BIN:/opt/pgrust/bin:ro" \
        -v "$PGRUST_HOST_SHARE:/opt/pgrust/share:ro" \
        "${extra[@]}" \
        --entrypoint bash \
        "$PG_IMAGE" /opt/drill/ha_multicontainer_node.sh server "$role" >/dev/null
}

start_witness_container() {
    local container=$1
    local alias=$2
    local volume=$3
    "$DOCKER_BIN" run -d \
        --name "$container" \
        --hostname "$container" \
        --network "$NET_NAME" \
        --network-alias "$alias" \
        --label "pgrust.w181=$RUN_TOKEN" \
        -v "$volume:/state" \
        -v "$WITNESS_SCRIPT:/opt/drill/quorum_witness.pl:ro" \
        --entrypoint bash \
        "$PG_IMAGE" -c "chown postgres:postgres /state && exec gosu postgres perl /opt/drill/quorum_witness.pl --listen-host 0.0.0.0 --listen-port $WITNESS_PORT --state-file /state/witness.state --log /state/witness.log" >/dev/null
}

start_pod_container() {
    local container=$1
    local alias=$2
    local volume=$3
    local primary_host=$4
    local app_name=$5
    "$DOCKER_BIN" run -d \
        --name "$container" \
        --hostname "$container" \
        --network "$NET_NAME" \
        --network-alias "$alias" \
        --label "pgrust.w181=$RUN_TOKEN" \
        -v "$volume:/var/lib/pgrust" \
        -v "$NODE_HELPER:/opt/drill/ha_multicontainer_node.sh:ro" \
        -v "$PGRUST_HOST_BIN:/opt/pgrust/bin:ro" \
        -v "$PGRUST_HOST_SHARE:/opt/pgrust/share:ro" \
        -e "PGPORT=$PG_PORT" \
        -e "PGDATA=/var/lib/pgrust" \
        -e "PRIMARY_HOST=$primary_host" \
        -e "APP_NAME=$app_name" \
        --entrypoint bash \
        "$PG_IMAGE" /opt/drill/ha_multicontainer_node.sh server standby >/dev/null
}

# shellcheck disable=SC2329
client_retry_loop() {
    local target=$1
    local max_attempts=$2
    local attempt=0 rc=0 out=""
    while [ "$attempt" -lt "$max_attempts" ]; do
        attempt=$((attempt + 1))
        set +e
        out=$("$DOCKER_BIN" exec "$COORD_C" timeout 3 env PGCONNECT_TIMEOUT=2 psql -X -w -v ON_ERROR_STOP=1 \
            -h "$target" -p "$PG_PORT" -U postgres -d postgres -At \
            -c "SET statement_timeout='1500ms'; SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (904, 'ha_multicontainer_promoted_ok');" 2>&1)
        rc=$?
        set -e
        out=$(printf '%s' "$out" | tr '\n\t\r' '   ')
        if [ "$rc" -eq 0 ]; then
            printf '%s\tOK\t%s\t%s\n' "$attempt" "$(now_ms)" "$out" >> "$CLIENT_ATTEMPTS_FILE"
            return 0
        fi
        printf '%s\tFAIL\t%s\trc=%s %s\n' "$attempt" "$(now_ms)" "$rc" "$out" >> "$CLIENT_ATTEMPTS_FILE"
        sleep 0.2
    done
    return 1
}

synct_waiting_pid() {
    local note=$1 i=0 pid=""
    while [ "$i" -lt 200 ]; do
        pid=$(local_psql_primary "$STANDBY_C" -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%${note}%' AND pid <> pg_backend_pid() AND wait_event = 'SyncRep' LIMIT 1" 2>/dev/null || true)
        if [ -n "$pid" ]; then
            printf '%s\n' "$pid"
            return 0
        fi
        i=$((i + 1))
        sleep 0.05
    done
    return 1
}

# shellcheck disable=SC2329
synct_wait_bg() {
    local pid=$1 desc=$2 max_secs=$3 end rc=0
    end=$(( $(date +%s) + max_secs ))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$end" ]; then
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            die "syncrep_timeout: $desc did not finish within ${max_secs}s bound (possible hang)"
        fi
        sleep 0.05
    done
    wait "$pid" || rc=$?
    return "$rc"
}

# shellcheck disable=SC2329
synct_primary_scalar() {
    local sql=$1
    local_psql_primary "$STANDBY_C" -c "$sql" 2>/dev/null || true
}

# shellcheck disable=SC2329
synct_has_user_warning() {
    grep -Eq 'WARNING:.*canceling wait for synchronous replication due to user request' "$1" 2>/dev/null
}

# shellcheck disable=SC2329
synct_has_terminate_warning() {
    grep -Eq 'WARNING:.*canceling the wait for synchronous replication and terminating connection due to administrator command' "$1" 2>/dev/null
}

# shellcheck disable=SC2329
synct_has_detail() {
    grep -Eq 'DETAIL:.*The transaction has already committed locally, but might not have been replicated to the standby' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Live drill start
# ---------------------------------------------------------------------------

START_EPOCH=$(date +%s)
START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_TOKEN="w181-ha-$(date +%s)-$$"
NET_NAME="$RUN_TOKEN-net"
VOL_PREFIX="$RUN_TOKEN"
PRIMARY_C="$RUN_TOKEN-primary"
STANDBY_C="$RUN_TOKEN-standby"
COORD_C="$RUN_TOKEN-coordinator"
W1_C="$RUN_TOKEN-w1"
W2_C="$RUN_TOKEN-w2"
W3_C="$RUN_TOKEN-w3"
PRIMARY_VOL="$VOL_PREFIX-primary-data"
STANDBY_VOL="$VOL_PREFIX-standby-data"
W1_VOL="$VOL_PREFIX-w1-state"
W2_VOL="$VOL_PREFIX-w2-state"
W3_VOL="$VOL_PREFIX-w3-state"

RUN_DIR=$(mktemp -d "$WORK_DIR/ha-multicontainer-drill.XXXXXX") || die "cannot create disposable run dir under $WORK_DIR"
REPORT_ENABLED=1
LOG_DIR="$RUN_DIR/logs"
STEPS_FILE="$RUN_DIR/steps.tsv"
VOTES_FILE="$RUN_DIR/quorum_votes.tsv"
TRANSITIONS_FILE="$RUN_DIR/transitions.tsv"
CLIENT_ATTEMPTS_FILE="$RUN_DIR/client_attempts.tsv"
mkdir -p "$LOG_DIR"
: > "$STEPS_FILE"
: > "$VOTES_FILE"
: > "$TRANSITIONS_FILE"
: > "$CLIENT_ATTEMPTS_FILE"

if [ -n "$PGRUST_ARTIFACT_TAR" ]; then
    mkdir -p "$RUN_DIR/pgrust"
    if ! tar -xzf "$PGRUST_ARTIFACT_TAR" -C "$RUN_DIR/pgrust" >>"$LOG_DIR/artifact-extract.log" 2>&1; then
        die "failed to extract pgrust artifact tar $PGRUST_ARTIFACT_TAR"
    fi
    artifact_postgres=$(find "$RUN_DIR/pgrust" -maxdepth 3 -type f -path '*/bin/postgres' | head -n 1 || true)
    if [ -z "$artifact_postgres" ] || [ ! -f "$artifact_postgres" ] || [ ! -f "$(dirname "$artifact_postgres")/initdb" ]; then
        die "pgrust artifact tar layout missing bin/postgres and bin/initdb"
    fi
    artifact_bin=$(dirname "$artifact_postgres")
    if [ -f "${artifact_bin%/bin}/share/postgres.bki" ]; then
        artifact_share="${artifact_bin%/bin}/share"
    elif [ -f "$artifact_bin/share/postgres.bki" ]; then
        artifact_share="$artifact_bin/share"
    else
        die "pgrust artifact tar layout missing share/postgres.bki"
    fi
    chmod -R a+rX "$RUN_DIR/pgrust"
    PGRUST_HOST_BIN=$artifact_bin
    PGRUST_HOST_SHARE=$artifact_share
fi

chmod +x "$NODE_HELPER" 2>/dev/null || true

info "ha_multicontainer_drill: single-Docker-host experimental multi-container HA/fencing drill (production_supported=false; multi_host=false)"
info "docker network=$NET_NAME containers=$PRIMARY_C,$STANDBY_C,$W1_C,$W2_C,$W3_C,$COORD_C (no published host ports)"
info "config: lease_ms=$LEASE_MS renew_ms=$RENEW_MS failure_timeout_ms=$FAILURE_TIMEOUT_MS timeout=${TIMEOUT}s pg_port=$PG_PORT witness_port=$WITNESS_PORT"

# --- Step 1: Docker network, volumes, coordinator, witnesses ---------------

t0=$(now_ms)
NET_SUBNET=$("$DOCKER_BIN" network create --driver bridge \
    --label "pgrust.w181=$RUN_TOKEN" \
    --label "pgrust.drill=ha_multicontainer" \
    "$NET_NAME" >/dev/null 2>&1 \
    && "$DOCKER_BIN" network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$NET_NAME" 2>/dev/null \
    || true)
if [ -z "$NET_SUBNET" ]; then
    die "failed to create disposable Docker bridge network $NET_NAME (bridge network creation may be blocked)"
fi
for VOL in "$PRIMARY_VOL" "$STANDBY_VOL" "$W1_VOL" "$W2_VOL" "$W3_VOL"; do
    if ! "$DOCKER_BIN" volume create --label "pgrust.w181=$RUN_TOKEN" "$VOL" >/dev/null; then
        die "failed to create Docker volume $VOL"
    fi
done
if ! "$DOCKER_BIN" run -d \
    --name "$COORD_C" \
    --hostname "$COORD_C" \
    --network "$NET_NAME" \
    --network-alias coordinator \
    --label "pgrust.w181=$RUN_TOKEN" \
    -v "$NODE_HELPER:/opt/drill/ha_multicontainer_node.sh:ro" \
    --entrypoint sleep \
    "$PG_IMAGE" infinity >/dev/null; then
    die "failed to start coordinator container"
fi
start_witness_container "$W1_C" witness1 "$W1_VOL"
start_witness_container "$W2_C" witness2 "$W2_VOL"
start_witness_container "$W3_C" witness3 "$W3_VOL"
wait_witness_ready "witness1" witness1 "$TIMEOUT" "$W1_C"
wait_witness_ready "witness2" witness2 "$TIMEOUT" "$W2_C"
wait_witness_ready "witness3" witness3 "$TIMEOUT" "$W3_C"

PG_TOOLS_VERSION=$("$DOCKER_BIN" exec "$COORD_C" psql --version 2>&1 | tr -d '\r')
case "$PG_TOOLS_VERSION" in
    *PostgreSQL*18.*) ;;
    *) die "coordinator container psql is not official PostgreSQL 18: $PG_TOOLS_VERSION" ;;
esac
PGRUST_VERSION=$("$DOCKER_BIN" run --rm --network none \
    -v "$PGRUST_HOST_BIN:/opt/pgrust/bin:ro" -v "$PGRUST_HOST_SHARE:/opt/pgrust/share:ro" \
    --entrypoint /opt/pgrust/bin/postgres "$PG_IMAGE" --version 2>&1 | tr -d '\r' || true)
case "$PGRUST_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "mounted postgres binary is not pgrust: $PGRUST_VERSION" ;;
esac
PGRUST_INITDB_VERSION=$("$DOCKER_BIN" run --rm --network none \
    -v "$PGRUST_HOST_BIN:/opt/pgrust/bin:ro" -v "$PGRUST_HOST_SHARE:/opt/pgrust/share:ro" \
    --entrypoint /opt/pgrust/bin/initdb "$PG_IMAGE" --version 2>&1 | tr -d '\r' || true)
case "$PGRUST_INITDB_VERSION" in
    *pgrust*|*PGRUST*) ;;
    *) die "mounted initdb binary is not pgrust: $PGRUST_INITDB_VERSION" ;;
esac
info "pg tools: $PG_TOOLS_VERSION"
info "pgrust: $PGRUST_VERSION / $PGRUST_INITDB_VERSION"

quorum_vote initial_lease "$INITIAL_EPOCH" "primary"
INITIAL_LEASE_GRANTS=$QV_GRANTS
INITIAL_LEASE_AVAILABLE=$QV_AVAILABLE
INITIAL_LEASE_MAJORITY=$QV_MAJORITY
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "initial lease epoch $INITIAL_EPOCH did not acquire witness majority (grants=$QV_GRANTS)"
fi
INITIAL_LEASE_GRANTED=1
record_step "initial_lease" "PASS" "3 independent witness containers on isolated bridge network granted primary lease epoch $INITIAL_EPOCH by $INITIAL_LEASE_GRANTS/3 voters (majority=$QUORUM_MAJORITY; container-perl-tcp-witness-simulation; production_supported=false)" "$(( ($(now_ms) - t0) / 1000 ))"

# --- Step 2: disposable pgrust primary + sync standby over TCP -------------

t0=$(now_ms)
start_pgrust_container "$PRIMARY_C" primary primary "$PRIMARY_VOL"
wait_container_log "primary server start" "$PRIMARY_C" "W181_EVENT=server_start role=primary" "$TIMEOUT"
wait_psql_ready "pgrust primary" "primary" "$TIMEOUT" "$PRIMARY_C"
PRIMARY_IP=$(container_ip "$PRIMARY_C")
if [ -z "$PRIMARY_IP" ]; then
    die "could not determine primary container IP on isolated bridge network"
fi
psql_coord primary -c "CREATE TABLE sync_drill_items (id int PRIMARY KEY, note text); INSERT INTO sync_drill_items VALUES (0, 'seed');" >/dev/null \
    || die "failed to seed primary table"
psql_coord primary -c "ALTER SYSTEM SET synchronous_standby_names = 's1';" >/dev/null \
    || die "failed to configure synchronous_standby_names=s1 on primary"
psql_coord primary -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf failed on primary"
wait_for_sql "primary synchronous_standby_names=s1" primary "SHOW synchronous_standby_names" "s1" "$TIMEOUT"

start_pgrust_container "$STANDBY_C" standby standby "$STANDBY_VOL" "primary" "s1"
wait_container_log "standby basebackup" "$STANDBY_C" "W181_EVENT=basebackup_ok" "$((TIMEOUT * 2))"
wait_container_log "standby verifybackup" "$STANDBY_C" "W181_EVENT=verifybackup_ok" "$((TIMEOUT * 2))"
wait_psql_ready "pgrust standby s1" "standby" "$((TIMEOUT * 2))" "$STANDBY_C"
STANDBY_IP=$(container_ip "$STANDBY_C")
if [ -z "$STANDBY_IP" ]; then
    die "could not determine standby container IP on isolated bridge network"
fi
if [ "$(psql_coord standby -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby s1 is not in recovery"
fi
wait_for_sql "standby s1 streaming sync over TCP" primary \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" \
    "t" "$TIMEOUT"
psql_coord primary -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (900, 'ha_multicontainer_acked_on');" >/dev/null \
    || die "pre-failover sync commit row 900 failed"
psql_coord primary -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (901, 'ha_multicontainer_acked_apply');" >/dev/null \
    || die "pre-failover remote_apply commit row 901 failed"
wait_for_sql "acked rows 900,901 on standby s1" standby \
    "SELECT count(*) FROM sync_drill_items WHERE id IN (900, 901)" "2" "$TIMEOUT"
ACKED_ROWS="900,901"
ACKED_CHECKSUM_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id IN (900, 901)"
ACKED_CHECKSUM=$(psql_coord primary -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
standby_acked_sum=$(psql_coord standby -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
if [ -z "$ACKED_CHECKSUM" ] || [ "$ACKED_CHECKSUM" != "$standby_acked_sum" ]; then
    die "acked checksum mismatch primary='$ACKED_CHECKSUM' standby='$standby_acked_sum'"
fi
OLD_TIMELINE=$(tli_of_host primary)
if [ "$OLD_TIMELINE" -ne 1 ]; then
    die "expected fresh primary timeline 1, got $OLD_TIMELINE"
fi
record_step "cluster_sync_acked" "PASS" "separate pgrust primary/standby containers streaming sync over isolated bridge TCP with official PG18 pg_basebackup+pg_verifybackup; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM verified on both; old timeline=$OLD_TIMELINE; container IPs primary=$PRIMARY_IP standby=$STANDBY_IP" "$(( ($(now_ms) - t0) / 1000 ))"

# --- Step 3: healthy lease renewals right before failure injection ----------

t0=$(now_ms)
HEALTHY_RENEWAL_COUNT=0
while [ "$HEALTHY_RENEWAL_COUNT" -lt 3 ]; do
    sleep_ms=$((RENEW_MS))
    sleep "$(printf '%d.%03d' $((sleep_ms / 1000)) $((sleep_ms % 1000)))"
    quorum_vote "primary_renewal_healthy" "$INITIAL_EPOCH" "primary"
    if [ "$QV_MAJORITY" -ne 1 ]; then
        die "healthy lease renewal epoch $INITIAL_EPOCH lost majority (grants=$QV_GRANTS)"
    fi
    HEALTHY_RENEWAL_COUNT=$((HEALTHY_RENEWAL_COUNT + 1))
    HEALTHY_RENEWAL_LAST_GRANTS=$QV_GRANTS
    LEASE_LAST_GOOD_MS=$(now_ms)
done
HEALTHY_RENEWAL_OK=1
record_step "healthy_lease_renewal" "PASS" "primary lease epoch $INITIAL_EPOCH renewed $HEALTHY_RENEWAL_COUNT times via witness majority (last grants=$HEALTHY_RENEWAL_LAST_GRANTS/3, renew_ms=$RENEW_MS, lease_ms=$LEASE_MS); last_good_ms=$LEASE_LAST_GOOD_MS" "$(( ($(now_ms) - t0) / 1000 ))"

# --- Step 4: Positive A — real network partition failure injection ---------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
if ! "$DOCKER_BIN" network disconnect "$NET_NAME" "$PRIMARY_C" >/dev/null 2>&1; then
    die "failed to disconnect primary container $PRIMARY_C from bridge network (failure injection)"
fi
POSITIVE_INJECTED_MS=$(now_ms)
info "failure injected: primary container $PRIMARY_C disconnected from isolated bridge network $NET_NAME (old IP $PRIMARY_IP); container still running"

# Bounded failure detection: SQL probe over the isolated bridge network must
# fail (timeout/connection failure); wait for both failure confirmation window
# and lease expiry before requesting a new epoch for standby.
PROBE_FAIL_OUT="$LOG_DIR/positive-primary-probe.log"
probe_deadline_ms=$(( $(now_ms) + TIMEOUT * 1000 ))
PRIMARY_SQL_PROBE=""
POSITIVE_FAILURE_PROBES=0
while :; do
    if bounded_sql "$PRIMARY_IP" "SELECT 1" 2 "$PROBE_FAIL_OUT"; then
        die "primary SQL probe unexpectedly succeeded after network disconnect"
    else
        probe_rc=$?
    fi
    if [ "$probe_rc" -eq 124 ]; then
        PRIMARY_SQL_PROBE="timeout"
    elif grep -qi 'timeout expired' "$PROBE_FAIL_OUT" 2>/dev/null; then
        PRIMARY_SQL_PROBE="timeout"
    elif grep -qi 'connection refused' "$PROBE_FAIL_OUT" 2>/dev/null; then
        PRIMARY_SQL_PROBE="connection_refused_rc=$probe_rc"
    else
        PRIMARY_SQL_PROBE="failed_rc=$probe_rc"
    fi
    POSITIVE_FAILURE_PROBES=$((POSITIVE_FAILURE_PROBES + 1))
    if [ "$POSITIVE_FAILURE_PROBES" -ge "$FAILURE_THRESHOLD" ]; then
        break
    fi
    if [ "$(now_ms)" -ge "$probe_deadline_ms" ]; then
        die "timed out waiting for $FAILURE_THRESHOLD consecutive failed SQL probes"
    fi
    sleep_ms "$PROBE_INTERVAL_MS"
done
PROBE_FAIL_MS=$(now_ms)
DETECTED_MS=$PROBE_FAIL_MS
POSITIVE_DETECTED_MS=$DETECTED_MS
LEASE_EXPIRY_MS=$((LEASE_LAST_GOOD_MS + LEASE_MS))
record_transition "positive_auto_failover" "STABLE" "SUSPECT" \
    "failure_signal=primary_sql_probe_failed_lease_expired_replication_partitioned: sql_probe=$PRIMARY_SQL_PROBE; lease_age_ms=$((PROBE_FAIL_MS - LEASE_LAST_GOOD_MS)); replication_sync=false; container_network_disconnected=true"

# Isolated old primary accepts a local-only write via its container-local
# Unix socket; verify standby does not have it. Then show a synchronous commit
# blocks on SyncRep and times out without committing (no silent ack).
local_psql_primary "$PRIMARY_C" -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (902, 'ha_multicontainer_local_only');" >/dev/null \
    || die "failed to insert local-only row 902 on isolated old primary"
if [ "$(local_psql_primary "$PRIMARY_C" -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "1" ]; then
    die "local-only row 902 missing on isolated old primary"
fi
if [ "$(psql_coord standby -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 902 unexpectedly present on standby"
fi
LOCAL_ONLY_ROWS="902"
LOCAL_ONLY_ROWS_COMMITTED=1
ACKED_ROWS_COMMITTED=2

UNACKED_OUT="$LOG_DIR/unacked-sync-attempt.log"
set +e
"$DOCKER_BIN" exec -u postgres "$PRIMARY_C" timeout 2 psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (903, 'ha_multicontainer_unacked');" \
    >"$UNACKED_OUT" 2>&1 &
UNACKED_PID=$!
set -e
sleep 0.5
UNACKED_WAIT_EVENT=$(local_psql_primary "$PRIMARY_C" -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%ha_multicontainer_unacked%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$UNACKED_WAIT_EVENT" != "SyncRep" ]; then
    kill "$UNACKED_PID" 2>/dev/null || true
    wait "$UNACKED_PID" 2>/dev/null || true
    UNACKED_PID=""
    die "partitioned synchronous commit row 903 wait_event='$UNACKED_WAIT_EVENT' (expected SyncRep)"
fi
unacked_end=$(( $(date +%s) + TIMEOUT ))
while kill -0 "$UNACKED_PID" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$unacked_end" ]; then
        kill "$UNACKED_PID" 2>/dev/null || true
        wait "$UNACKED_PID" 2>/dev/null || true
        UNACKED_PID=""
        die "partitioned synchronous commit row 903 did not finish within bounded client timeout"
    fi
    sleep 0.1
done
set +e
wait "$UNACKED_PID"
unacked_rc=$?
set -e
UNACKED_PID=""
if [ "$unacked_rc" -eq 0 ]; then
    die "partitioned synchronous commit row 903 unexpectedly succeeded (silent ack)"
fi
if grep -q 'INSERT 0 1' "$UNACKED_OUT" 2>/dev/null; then
    die "partitioned synchronous commit row 903 reported success output despite SyncRep wait"
fi
if [ "$(local_psql_primary "$PRIMARY_C" -c "SELECT count(*) FROM sync_drill_items WHERE id = 903" 2>/dev/null || true)" != "0" ]; then
    die "unacked row 903 committed on isolated old primary despite no sync ack"
fi
UNACKED_ROWS=""
UNACKED_TIMEOUT=1
UNACKED_COMMITTED=0
UNACKED_NO_SILENT_ACK=1
unacked_out_text=$(tr '\n\t\r' '   ' < "$UNACKED_OUT")
if [ -n "$unacked_out_text" ]; then
    UNACKED_OUT=$unacked_out_text
else
    UNACKED_OUT="client_psql_killed_after_bounded_timeout_rc=$unacked_rc; wait_event=SyncRep; row 903 not committed"
fi

while :; do
    now=$(now_ms)
    if [ "$now" -ge "$LEASE_EXPIRY_MS" ] && [ "$now" -ge "$((DETECTED_MS + FAILURE_TIMEOUT_MS))" ]; then
        break
    fi
    if [ "$now" -ge "$probe_deadline_ms" ]; then
        die "timed out waiting for bounded failure confirmation/lease expiry"
    fi
    sleep 0.1
done
# Final bounded probe must still fail during the failure window.
if bounded_sql "$PRIMARY_IP" "SELECT 1" 2 "$PROBE_FAIL_OUT"; then
    PRIMARY_RECOVERED=1
    die "primary recovered during bounded failure window; aborting failover"
fi
if [ "$PRIMARY_RECOVERED" -ne 0 ]; then
    die "primary recovered unexpectedly"
fi
if [ "$(psql_coord primary -c "SELECT 1" 2>/dev/null || true)" = "1" ]; then
    die "primary still reachable by coordinator after partition wait"
fi

# Acquire epoch E+1 majority for standby BEFORE fencing/promotion.
quorum_vote positive_promotion_quorum "$POSITIVE_EPOCH" "standby"
POSITIVE_GRANTS=$QV_GRANTS
POSITIVE_MAJORITY=$QV_MAJORITY
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "standby promotion epoch $POSITIVE_EPOCH did not get witness majority (grants=$QV_GRANTS)"
fi
POSITIVE_GRANTED=1
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    record_transition "positive_auto_failover" "SUSPECT" "FENCING" \
        "quorum_majority=true epoch=$POSITIVE_EPOCH candidate=standby grants=$POSITIVE_GRANTS/3; kind=external_command scope=operator_supplied_external_command; invoking external fencing command hook on old primary container (command redacted, timeout_s=$FENCING_TIMEOUT_S)"
else
    record_transition "positive_auto_failover" "SUSPECT" "FENCING" \
        "quorum_majority=true epoch=$POSITIVE_EPOCH candidate=standby grants=$POSITIVE_GRANTS/3; kind=container_stop scope=local_docker_daemon; invoking automatic container-stop fence on old primary container"
fi

# External fencing BEFORE promotion: built-in container_stop by default, or
# the operator-supplied external fencing command hook when configured.
FENCE_ATTEMPTED=1
POSITIVE_FENCE_STARTED_MS=$(now_ms)
FENCE_RUNNING_BEFORE=$(container_running "$PRIMARY_C" && printf 'true' || printf 'false')
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    FENCE_TIMEOUT_USED=$FENCING_TIMEOUT_S
    fence_external_raw="$LOG_DIR/fence-external.raw.log"
    set +e
    run_external_fence_command "$POSITIVE_EPOCH" "$PRIMARY_C" "$PRIMARY_IP" "positive_auto_failover_fence" "$fence_external_raw"
    fence_external_rc=$?
    set -e
    FENCE_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$fence_external_raw")
    printf '%s\n' "$FENCE_OUTPUT_EXCERPT" > "$LOG_DIR/fence-external.log"
    rm -f -- "$fence_external_raw"
    FENCE_EVIDENCE_CAPTURED=1
    FENCE_DURATION_MS=$(( $(now_ms) - POSITIVE_FENCE_STARTED_MS ))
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
    if [ "$fence_external_rc" -ne 0 ]; then
        FENCE_PERFORMED=0
        FENCE_CONFIRMED=0
        die "FENCE_UNCONFIRMED: external fencing command provider failed for target $PRIMARY_C epoch $POSITIVE_EPOCH (exit=$fence_external_rc timed_out=$FENCE_TIMED_OUT timeout_s=$FENCING_TIMEOUT_S); promotion refused fail-closed; output_excerpt='$FENCE_OUTPUT_EXCERPT'"
    fi
    # shellcheck disable=SC2034
    FENCE_OUTPUT="$FENCE_OUTPUT_EXCERPT"
    FENCE_RUNNING_AFTER=$(container_running "$PRIMARY_C" && printf 'true' || printf 'false')
    FENCE_STATUS=$(container_status_line "$PRIMARY_C")
    info "external fencing command provider did not fail (exit=0, target=$PRIMARY_C); collected bounded redacted output ($(printf '%s' "$FENCE_OUTPUT_EXCERPT" | wc -c | tr -d ' ') bytes)"
else
    FENCE_TIMEOUT_USED=5
    if ! "$DOCKER_BIN" stop --timeout 5 "$PRIMARY_C" >"$LOG_DIR/fence-container-stop.log" 2>&1; then
        FENCE_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$LOG_DIR/fence-container-stop.log")
        FENCE_RESULT="unconfirmed_exit_rc"
        FENCE_EXIT_CODE="1"
        die "FENCE_UNCONFIRMED: container_stop fence command failed for $PRIMARY_C: $FENCE_OUTPUT_EXCERPT"
    fi
    wait_container_stopped "fenced old primary" "$PRIMARY_C" "$TIMEOUT"
    FENCE_RUNNING_AFTER=$(container_running "$PRIMARY_C" && printf 'true' || printf 'false')
    FENCE_STATUS=$(container_status_line "$PRIMARY_C")
    FENCE_EXIT_CODE=$(printf '%s' "$FENCE_STATUS" | sed -n 's/.*exit=\([0-9-]*\).*/\1/p')
    if [ "$FENCE_RUNNING_AFTER" = "true" ]; then
        die "old primary container $PRIMARY_C still running after container_stop fence"
    fi
    FENCE_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$LOG_DIR/fence-container-stop.log")
    printf '%s\n' "$FENCE_OUTPUT_EXCERPT" > "$LOG_DIR/fence-container-stop.redacted.log"
    # shellcheck disable=SC2034
    FENCE_OUTPUT="$FENCE_OUTPUT_EXCERPT"
    FENCE_EVIDENCE_CAPTURED=1
    FENCE_RESULT="confirmed"
    FENCE_TIMED_OUT=0
    FENCE_DURATION_MS=$(( $(now_ms) - POSITIVE_FENCE_STARTED_MS ))
fi
FENCE_COMPLETED_MS=$(now_ms)
POSITIVE_FENCE_COMPLETED_MS=$FENCE_COMPLETED_MS
FENCE_POST_OUT="$LOG_DIR/post-fence-write-probe.log"
set +e
fprobe=$(probe_write "$PRIMARY_IP" 905 "$FENCE_POST_OUT" 2)
fprobe_rc=$?
set -e
if [ "$fprobe_rc" -eq 0 ] || [ "$fprobe" = "accepted_rc=0" ]; then
    FENCE_RESULT="unconfirmed_write_probe_accepted"
    die "fenced old primary unexpectedly accepted write probe row 905"
fi
FENCE_POST_PROBE=$fprobe
if [ -z "$FENCE_POST_PROBE" ]; then FENCE_POST_PROBE="failed_rc=$fprobe_rc"; fi
FENCE_ACCEPTED_WRITE_AFTER_FENCE=0
FENCE_PERFORMED=1
FENCE_CONFIRMED=1
FENCE_BEFORE_PROMOTION=1
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    record_transition "positive_auto_failover" "FENCING" "PROMOTING" \
        "fence_confirmed=true kind=external_command provider=external_command exit_code=$FENCE_EXIT_CODE timed_out=false timeout_s=$FENCING_TIMEOUT_S write_probe=$FENCE_POST_PROBE; quorum_majority=true"
else
    record_transition "positive_auto_failover" "FENCING" "PROMOTING" \
        "fence_confirmed=true kind=container_stop container_stop_running_after=$FENCE_RUNNING_AFTER exit_code=$FENCE_EXIT_CODE write_probe=$FENCE_POST_PROBE; quorum_majority=true"
fi

# Start bounded client retry loop against standby container IP while standby
# is still in recovery; early attempts fail, later attempts succeed only
# after promotion and copied sync names are cleared.
CLIENT_TARGET="$STANDBY_IP"
CLIENT_MAX_ATTEMPTS=$(( TIMEOUT * 5 ))
if [ "$CLIENT_MAX_ATTEMPTS" -lt 20 ]; then CLIENT_MAX_ATTEMPTS=20; fi
( client_retry_loop "$STANDBY_IP" "$CLIENT_MAX_ATTEMPTS" ) &
CLIENT_LOOP_PID=$!

if [ "$(psql_coord standby -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby unexpectedly left recovery before gated promotion"
fi
if [ "$POSITIVE_MAJORITY" -ne 1 ] || [ "$FENCE_BEFORE_PROMOTION" -ne 1 ] || [ "$FENCE_CONFIRMED" -ne 1 ]; then
    die "promotion gate not satisfied (quorum_majority=$POSITIVE_MAJORITY fence=$FENCE_BEFORE_PROMOTION confirmed=$FENCE_CONFIRMED)"
fi
PROMOTION_ALLOWED=1
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    PROMOTION_ALLOWED_REASON="quorum majority epoch $POSITIVE_EPOCH granted ($POSITIVE_GRANTS/3 witness containers) and external_command fence confirmed before promote (provider exit 0 within timeout, write probe rejected)"
else
    PROMOTION_ALLOWED_REASON="quorum majority epoch $POSITIVE_EPOCH granted ($POSITIVE_GRANTS/3 witness containers) and external container_stop fence confirmed before promote"
fi
POSITIVE_PROMOTION_STARTED_MS=$(now_ms)
promote_timeout_s=$(( (PROMOTE_TIMEOUT_MS + 999) / 1000 ))
promote_out=$(psql_coord standby -c "SELECT pg_promote(true, $promote_timeout_s)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on standby failed: $promote_out"
fi
PROMOTION_PG_RESULT=$promote_out
wait_for_sql "promoted standby out of recovery" standby "SELECT NOT pg_is_in_recovery()" "t" "$TIMEOUT"
POSITIVE_PROMOTION_COMPLETED_MS=$(now_ms)
if [ "$POSITIVE_PROMOTION_COMPLETED_MS" -lt "$FENCE_COMPLETED_MS" ]; then
    POSITIVE_PROMOTION_COMPLETED_MS=$(now_ms)
fi
NEW_TIMELINE=$(tli_of_host standby)
if [ "$NEW_TIMELINE" -ne $((OLD_TIMELINE + 1)) ]; then
    die "promoted timeline did not bump: old=$OLD_TIMELINE new=$NEW_TIMELINE"
fi
PROMOTION_PERFORMED=1
TIMELINE_BUMPED=1
AUTO_FAILOVERS=1
promoted_acked_sum=$(psql_coord standby -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)
if [ "$promoted_acked_sum" != "$ACKED_CHECKSUM" ]; then
    die "acked rows lost on promoted node: expected '$ACKED_CHECKSUM' got '$promoted_acked_sum'"
fi
ACKED_ROWS_PRESERVED=1
if [ "$(psql_coord standby -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only old-primary row 902 leaked onto promoted node"
fi
LOCAL_ONLY_ABSENT_ON_PROMOTED=1
COPIED_SYNC_NAMES=$(psql_coord standby -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ "$COPIED_SYNC_NAMES" != "s1" ]; then
    die "promoted node did not inherit copied synchronous_standby_names='s1' (got '$COPIED_SYNC_NAMES')"
fi
psql_coord standby -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null \
    || die "failed to clear promoted synchronous_standby_names"
psql_coord standby -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on promoted node failed"
wait_for_sql "promoted synchronous_standby_names cleared" standby "SELECT current_setting('synchronous_standby_names')" "" "$TIMEOUT"
COPIED_SYNC_CLEARED=1

# Wait for bounded client retry loop.
client_wait_end=$(( $(date +%s) + TIMEOUT ))
while kill -0 "$CLIENT_LOOP_PID" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$client_wait_end" ]; then
        kill "$CLIENT_LOOP_PID" 2>/dev/null || true
        wait "$CLIENT_LOOP_PID" 2>/dev/null || true
        CLIENT_LOOP_PID=""
        die "bounded client retry loop did not finish within timeout"
    fi
    sleep 0.1
done
set +e
wait "$CLIENT_LOOP_PID"
client_loop_rc=$?
set -e
CLIENT_LOOP_PID=""
if [ "$client_loop_rc" -ne 0 ]; then
    die "bounded client retry loop failed to reconnect to standby container IP $STANDBY_IP: $(tail -n 5 "$CLIENT_ATTEMPTS_FILE" 2>/dev/null || true)"
fi
CLIENT_SUCCEEDED=1
CLIENT_ATTEMPTS=$(wc -l < "$CLIENT_ATTEMPTS_FILE" | tr -d ' ')
CLIENT_FAILED_ATTEMPTS=$(awk -F'\t' '$2 == "FAIL" {n++} END {print n+0}' "$CLIENT_ATTEMPTS_FILE")
CLIENT_SUCCESS_MS=$(awk -F'\t' '$2 == "OK" {print $3; exit}' "$CLIENT_ATTEMPTS_FILE")
CLIENT_LAST_ERROR=$(awk -F'\t' '$2 == "FAIL" {last=$4} END {print last}' "$CLIENT_ATTEMPTS_FILE")
CLIENT_LAST_ERROR=$(printf '%s' "$CLIENT_LAST_ERROR" | tr '\n\t\r' '   ')
if [ -z "$CLIENT_SUCCESS_MS" ]; then CLIENT_SUCCESS_MS=$(now_ms); fi
CLIENT_ELAPSED_MS=$((CLIENT_SUCCESS_MS - POSITIVE_FENCE_COMPLETED_MS))
if [ "$CLIENT_ELAPSED_MS" -lt 0 ]; then CLIENT_ELAPSED_MS=0; fi
FAILOVER_RTO_DETECTED_TO_CLIENT_MS=$((CLIENT_SUCCESS_MS - POSITIVE_DETECTED_MS))
if [ "$FAILOVER_RTO_DETECTED_TO_CLIENT_MS" -lt 0 ]; then
    die "invalid positive RTO timestamp ordering (client_success=$CLIENT_SUCCESS_MS detected=$POSITIVE_DETECTED_MS)"
fi
if [ "$(psql_coord "$STANDBY_IP" -c "SELECT count(*) FROM sync_drill_items WHERE id = 904" 2>/dev/null || true)" != "1" ]; then
    die "post-promotion client row 904 missing on promoted node"
fi
POST_PROMOTE_ROWS="904"
FENCE_POST_PROMOTION_OUT="$LOG_DIR/post-promotion-write-probe.log"
set +e
fprobe2=$(probe_write "$PRIMARY_IP" 906 "$FENCE_POST_PROMOTION_OUT" 2)
fprobe2_rc=$?
set -e
if [ "$fprobe2_rc" -eq 0 ] || [ "$fprobe2" = "accepted_rc=0" ]; then
    die "fenced old primary unexpectedly accepted post-promotion write probe row 906"
fi
FENCE_POST_PROMOTION_PROBE=$fprobe2
if [ -z "$FENCE_POST_PROMOTION_PROBE" ]; then FENCE_POST_PROMOTION_PROBE="failed_rc=$fprobe2_rc"; fi
FENCE_ACCEPTED_WRITE_AFTER_PROMOTION=0
if [ "$FENCE_ACCEPTED_WRITE_AFTER_FENCE" -eq 0 ] && [ "$FENCE_ACCEPTED_WRITE_AFTER_PROMOTION" -eq 0 ] && \
   [ "$LOCAL_ONLY_ABSENT_ON_PROMOTED" -eq 1 ] && [ "$ACKED_ROWS_PRESERVED" -eq 1 ]; then
    NO_DUAL_WRITABLE_ROWS=1
fi
if [ "$NO_DUAL_WRITABLE_ROWS" -ne 1 ]; then
    die "dual-writable accepted-row invariant not established"
fi
if [ "$POSITIVE_PROMOTION_COMPLETED_MS" -lt "$POSITIVE_INJECTED_MS" ]; then
    die "invalid positive promotion timestamp ordering"
fi
FAILOVER_RTO_MS=$((POSITIVE_PROMOTION_COMPLETED_MS - POSITIVE_INJECTED_MS))
RPO_ROWS_LOST=0
if [ -n "$SLA_RTO_MS" ]; then
    if [ "$FAILOVER_RTO_DETECTED_TO_CLIENT_MS" -le "$SLA_RTO_MS" ]; then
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
SLA_OVERALL_STATUS="NOT_CONFIGURED"
if [ -n "$SLA_RTO_MS" ] || [ -n "$SLA_RPO_ROWS" ]; then
    if [ "$SLA_RTO_STATUS" = "FAIL" ] || [ "$SLA_RPO_STATUS" = "FAIL" ]; then
        SLA_OVERALL_STATUS="FAIL"
    else
        SLA_OVERALL_STATUS="PASS"
    fi
fi
if [ "$ENFORCE_SLA" -eq 1 ] && [ "$SLA_OVERALL_STATUS" = "FAIL" ]; then
    die "SLA enforcement failed (--enforce-sla): observed_rto_ms=$FAILOVER_RTO_DETECTED_TO_CLIENT_MS limit_rto_ms=${SLA_RTO_MS:-unset} (${SLA_RTO_STATUS}); observed_rpo_rows=$RPO_ROWS_LOST limit_rpo_rows=${SLA_RPO_ROWS:-unset} (${SLA_RPO_STATUS})"
fi
record_step "positive_container_fence_promotion" "PASS" "primary container network disconnect failure injected (tzero ms=$POSITIVE_INJECTED_MS); bounded probe_interval_ms=$PROBE_INTERVAL_MS failure_threshold=$FAILURE_THRESHOLD consecutive_failed_probes=$POSITIVE_FAILURE_PROBES probe=$PRIMARY_SQL_PROBE detected (ms=$POSITIVE_DETECTED_MS); local-only row 902 committed on isolated old primary; sync row 903 timed out with wait_event=$UNACKED_WAIT_EVENT (no silent ack, unacked_rows=[]); bounded failure timeout ($FAILURE_TIMEOUT_MS ms) + lease expiry waited; station standby epoch $POSITIVE_EPOCH majority $POSITIVE_GRANTS/3 granted; fence_provider=$FENCE_PROVIDER fence_result=$FENCE_RESULT exit=$FENCE_EXIT_CODE timeout_s=$FENCE_TIMEOUT_USED timed_out=$FENCE_TIMED_OUT evidence_captured=$FENCE_EVIDENCE_CAPTURED confirmed, write probe rejected ($FENCE_POST_PROBE) BEFORE pg_promote=$PROMOTION_PG_RESULT (promote_timeout_ms=$PROMOTE_TIMEOUT_MS); timeline $OLD_TIMELINE->$NEW_TIMELINE; acked rows=[$ACKED_ROWS] checksum=$ACKED_CHECKSUM preserved; local-only row 902 absent; copied sync names='$COPIED_SYNC_NAMES' cleared; post-promotion row 904 committed; old-primary post-promotion probe rejected ($FENCE_POST_PROMOTION_PROBE); observed rto_ms=$FAILOVER_RTO_DETECTED_TO_CLIENT_MS (detected->client success) failover_rto_ms=$FAILOVER_RTO_MS (injected->promotion) rpo_rows_lost=$RPO_ROWS_LOST sla=$SLA_OVERALL_STATUS rto_check=$SLA_RTO_STATUS rpo_check=$SLA_RPO_STATUS enforce=$ENFORCE_SLA (single-Docker-host lab observation only, not production SLA); no dual-writable accepted rows" "$(( ($(now_ms) - t0) / 1000 ))"
record_step "client_reconnect_retry" "PASS" "bounded host-orchestrated client retry loop from coordinator container to standby container IP $STANDBY_IP: attempts=$CLIENT_ATTEMPTS failed_attempts=$CLIENT_FAILED_ATTEMPTS elapsed_ms=$CLIENT_ELAPSED_MS succeeded=$CLIENT_SUCCEEDED row=904; transient errors observed before promotion/sync-name clear: $CLIENT_LAST_ERROR" 0

# --- Step 5: Rejoin old primary via official pg_basebackup + pg_verifybackup -

t0=$(now_ms)
record_transition "positive_auto_failover" "PROMOTING" "REJOIN" \
    "promotion_performed=true timeline=$OLD_TIMELINE->$NEW_TIMELINE; acked_checksum_preserved=true; local_only_row_excluded=true; fence_before_promote=true"
info "rejoin: removing stopped/disconnected old primary container and data volume, recreating fresh standby from promoted container via official pg_basebackup + pg_verifybackup"
if ! "$DOCKER_BIN" rm -f "$PRIMARY_C" >/dev/null 2>&1; then
    die "failed to remove stopped old primary container $PRIMARY_C"
fi
if ! "$DOCKER_BIN" volume rm -f "$PRIMARY_VOL" >/dev/null 2>&1; then
    die "failed to remove diverged old primary data volume $PRIMARY_VOL"
fi
if ! "$DOCKER_BIN" volume create --label "pgrust.w181=$RUN_TOKEN" "$PRIMARY_VOL" >/dev/null; then
    die "failed to create fresh old-primary data volume $PRIMARY_VOL"
fi
start_pod_container "$PRIMARY_C" primary "$PRIMARY_VOL" "standby" "oldp"
wait_container_log "rejoined old primary basebackup" "$PRIMARY_C" "W181_EVENT=basebackup_ok" "$((TIMEOUT * 2))"
wait_container_log "rejoined old primary verifybackup" "$PRIMARY_C" "W181_EVENT=verifybackup_ok" "$((TIMEOUT * 2))"
rejoin_logs=$("$DOCKER_BIN" logs "$PRIMARY_C" 2>&1 || true)
case "$rejoin_logs" in
    *W181_EVENT=basebackup_ok*source=standby*) ;;
    *) die "rejoin pg_basebackup marker missing or source was not promoted standby" ;;
esac
case "$rejoin_logs" in
    *W181_EVENT=verifybackup_ok*) ;;
    *) die "rejoin pg_verifybackup marker missing" ;;
esac
REBUILD_BASEBACKUP=1
REBUILD_VERIFYBACKUP=1
wait_psql_ready "rebuilt old primary standby" "primary" "$((TIMEOUT * 2))" "$PRIMARY_C"
if [ "$(psql_coord primary -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "rebuilt old primary is not in recovery"
fi
wait_for_sql "rebuilt old primary streaming async on promoted node" standby \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 0 AND sync_state = 'async') = 1" \
    "t" "$TIMEOUT"
REJOIN_ASYNC_STATE="async"
wait_for_sql "rebuilt old primary received timeline $NEW_TIMELINE" primary \
    "SELECT received_tli FROM pg_stat_wal_receiver LIMIT 1" "$NEW_TIMELINE" "$TIMEOUT"
REJOIN_RECEIVED_TLI=$NEW_TIMELINE
REJOIN_TIMELINE_REPLACED=1
FULL_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items"
promoted_full=$(psql_coord standby -c "$FULL_SQL" 2>/dev/null || true)
wait_for_sql "rebuilt old primary caught up to promoted full checksum" primary "$FULL_SQL" "$promoted_full" "$TIMEOUT"
if [ "$(psql_coord primary -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "rebuilt old primary retained diverged local-only row 902"
fi
REJOIN_LOCAL_EXCLUDED=1
if [ "$(psql_coord primary -c "SELECT count(*) FROM sync_drill_items WHERE id IN (900, 901)" 2>/dev/null || true)" != "2" ]; then
    die "rebuilt old primary missing acked rows 900,901"
fi
if [ "$(psql_coord primary -c "$ACKED_CHECKSUM_SQL" 2>/dev/null || true)" != "$ACKED_CHECKSUM" ]; then
    die "rebuilt old primary acked checksum mismatch"
fi
REJOIN_ACKED_OK=1
REJOIN_CHECKSUM=$promoted_full
REJOIN_CAUGHT_UP=1
psql_coord standby -c "ALTER SYSTEM SET synchronous_standby_names = 'oldp';" >/dev/null \
    || die "failed to configure synchronous_standby_names=oldp on promoted node"
psql_coord standby -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf for oldp failed"
wait_for_sql "rebuilt old primary becomes sync standby" standby \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" \
    "t" "$TIMEOUT"
REJOIN_SYNC_STATE="sync"
psql_coord standby -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (910, 'ha_multicontainer_rejoin_on');" >/dev/null \
    || die "post-rejoin sync commit row 910 failed"
psql_coord standby -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (911, 'ha_multicontainer_rejoin_write');" >/dev/null \
    || die "post-rejoin remote_write commit row 911 failed"
psql_coord standby -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (912, 'ha_multicontainer_rejoin_apply');" >/dev/null \
    || die "post-rejoin remote_apply commit row 912 failed"
wait_for_sql "post-rejoin sync rows 910..912 on rebuilt old primary" primary \
    "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 910 AND 912" "3" "$TIMEOUT"
NEW_SYNC_ROWS="910,911,912"
NEW_SYNC_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id BETWEEN 910 AND 912"
NEW_SYNC_CHECKSUM=$(psql_coord standby -c "$NEW_SYNC_SQL" 2>/dev/null || true)
old_new_sync_sum=$(psql_coord primary -c "$NEW_SYNC_SQL" 2>/dev/null || true)
if [ -z "$NEW_SYNC_CHECKSUM" ] || [ "$NEW_SYNC_CHECKSUM" != "$old_new_sync_sum" ]; then
    die "post-rejoin sync checksum mismatch promoted='$NEW_SYNC_CHECKSUM' rebuilt='$old_new_sync_sum'"
fi
REJOIN_NEW_SYNC_OK=1
FINAL_CHECKSUM=$(psql_coord standby -c "$FULL_SQL" 2>/dev/null || true)
rebuilt_final=$(psql_coord primary -c "$FULL_SQL" 2>/dev/null || true)
if [ -z "$FINAL_CHECKSUM" ] || [ "$FINAL_CHECKSUM" != "$rebuilt_final" ]; then
    die "final full checksum mismatch after rejoin sync rows"
fi
FINAL_TIMELINE=$(tli_of_host standby)
if [ "$FINAL_TIMELINE" -ne "$NEW_TIMELINE" ]; then
    die "final timeline changed unexpectedly: $FINAL_TIMELINE (expected $NEW_TIMELINE)"
fi
if [ "$(psql_coord primary -c "SELECT count(*) FROM sync_drill_items WHERE id = 902" 2>/dev/null || true)" != "0" ]; then
    die "local-only row 902 present after sync rejoin"
fi
record_transition "positive_auto_failover" "REJOIN" "STABLE" \
    "rejoin_complete=true async=$REJOIN_ASYNC_STATE sync=$REJOIN_SYNC_STATE received_tli=$REJOIN_RECEIVED_TLI checksum_matched=true final_checksum=$FINAL_CHECKSUM"
record_step "rebuild_rejoin_sync" "PASS" "old primary container+volume removed and recreated fresh; rebuilt from promoted container via official PG18 pg_basebackup + pg_verifybackup into old primary container/volume; rejoined async (received_tli=$REJOIN_RECEIVED_TLI, timeline replaced, local-only row 902 excluded, acked rows 900/901 checksum=$ACKED_CHECKSUM matched, full checksum=$REJOIN_CHECKSUM); became sync standby (state=$REJOIN_SYNC_STATE); new sync rows=[$NEW_SYNC_ROWS] checksum=$NEW_SYNC_CHECKSUM replicated; final checksum=$FINAL_CHECKSUM timeline=$FINAL_TIMELINE matched" "$(( ($(now_ms) - t0) / 1000 ))"

# --- Step 6: Negative B — witness minority NO_MAJORITY + stale epoch -------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
info "negative B: stopping witness containers w2/w3 (majority unavailable); attempting renewal and promotion"
"$DOCKER_BIN" stop --timeout 5 "$W2_C" "$W3_C" >/dev/null 2>&1 || die "failed to stop witness containers w2/w3"
wait_container_stopped "witness w2" "$W2_C" "$TIMEOUT"
wait_container_stopped "witness w3" "$W3_C" "$TIMEOUT"
quorum_vote "minority_renewal" "$POSITIVE_EPOCH" "standby"
MINORITY_RENEWAL_GRANTS=$QV_GRANTS
MINORITY_RENEWAL_AVAILABLE=$QV_AVAILABLE
MINORITY_RENEWAL_CODE=$QV_REFUSAL_CODE
if [ "$QV_MAJORITY" -eq 1 ]; then
    die "current primary lease renewal unexpectedly got witness majority with 2/3 witnesses stopped (grants=$QV_GRANTS)"
fi
if [ "$MINORITY_RENEWAL_CODE" != "NO_MAJORITY" ]; then
    die "minority renewal refusal code unexpected: '$MINORITY_RENEWAL_CODE' (expected NO_MAJORITY)"
fi
MINORITY_RENEWAL_REASON="current primary lease renewal epoch $POSITIVE_EPOCH refused: ${MINORITY_RENEWAL_GRANTS}/3 witness containers granted, majority $QUORUM_MAJORITY required (${MINORITY_RENEWAL_CODE}; w2/w3 containers stopped)"
MINORITY_REFUSED=1
record_transition "negative_minority" "STABLE" "SUSPECT" \
    "failure_signal=lease_renewal_majority_lost: grants=$MINORITY_RENEWAL_GRANTS/3 code=$MINORITY_RENEWAL_CODE; witness containers 2/3 stopped; replication_sync=false"

quorum_vote "minority_promotion" "$MINORITY_EPOCH" "primary"
MINORITY_PROMO_GRANTS=$QV_GRANTS
MINORITY_PROMO_CODE=$QV_REFUSAL_CODE
if [ "$QV_MAJORITY" -eq 1 ]; then
    die "standby promotion attempt epoch $MINORITY_EPOCH unexpectedly got majority (grants=$QV_GRANTS)"
fi
if [ "$MINORITY_PROMO_CODE" != "NO_MAJORITY" ]; then
    die "minority promotion refusal code unexpected: '$MINORITY_PROMO_CODE' (expected NO_MAJORITY)"
fi
MINORITY_PROMO_REASON="standby promotion epoch $MINORITY_EPOCH refused: ${MINORITY_PROMO_GRANTS}/3 witness containers granted, majority $QUORUM_MAJORITY required (${MINORITY_PROMO_CODE}; witness minority 1/3)"
if [ "$(psql_coord primary -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery despite minority promotion refusal"
fi
if "$DOCKER_BIN" exec "$PRIMARY_C" test -e /var/lib/pgrust/pg_wal/00000003.history 2>/dev/null; then
    die "refused minority promotion created timeline 3 history on standby"
fi
if [ "$(tli_of_host standby)" -ne "$NEW_TIMELINE" ]; then
    die "timeline changed after refused minority promotion"
fi
if ! container_running "$STANDBY_C"; then
    die "current primary container was stopped during minority refusal (fence attempted?)"
fi
MINORITY_NO_FENCE=1
MINORITY_NO_PROMOTE=1
MINORITY_TIMELINE_UNCHANGED=1
MINORITY_STANDBY_RECOVERY=1
record_transition "negative_minority" "SUSPECT" "REFUSED" \
    "refusal=$MINORITY_PROMO_CODE: epoch=$MINORITY_EPOCH candidate=primary grants=$MINORITY_PROMO_GRANTS/3; fence_attempted=false promote_attempted=false; timeline_unchanged=true standby_in_recovery=true"

info "restarting witness containers w2/w3 and testing stale epoch refusal"
"$DOCKER_BIN" start "$W2_C" "$W3_C" >/dev/null 2>&1 || die "failed to restart witness containers w2/w3"
wait_witness_ready "restarted witness w2" witness2 "$TIMEOUT" "$W2_C"
wait_witness_ready "restarted witness w3" witness3 "$TIMEOUT" "$W3_C"
quorum_vote "stale_epoch_promotion" "$STALE_EPOCH" "standby"
STALE_GRANTS=$QV_GRANTS
STALE_CODE=$QV_REFUSAL_CODE
if [ "$QV_MAJORITY" -eq 1 ] || [ "$STALE_GRANTS" -ne 0 ]; then
    die "stale epoch $STALE_EPOCH unexpectedly granted (grants=$STALE_GRANTS code=$STALE_CODE)"
fi
if [ "$STALE_CODE" != "STALE_EPOCH" ]; then
    die "stale epoch refusal code unexpected: '$STALE_CODE' (expected STALE_EPOCH)"
fi
STALE_REASON="stale epoch $STALE_EPOCH promotion attempt refused by witness containers: ${STALE_GRANTS}/3 grants (${STALE_CODE}); witness terms already advanced"
STALE_REFUSED=1
if [ "$(psql_coord primary -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery after stale epoch attempt"
fi
if "$DOCKER_BIN" exec "$PRIMARY_C" test -e /var/lib/pgrust/pg_wal/00000003.history 2>/dev/null; then
    die "stale epoch refusal created timeline 3 history on standby"
fi
STALE_TIMELINE_UNCHANGED=1
STALE_STANDBY_RECOVERY=1
record_step "negative_minority_refusal" "PASS" "stopped witness containers w2/w3: current primary renewal epoch $POSITIVE_EPOCH grants=$MINORITY_RENEWAL_GRANTS/3 code=$MINORITY_RENEWAL_CODE; promotion attempt epoch $MINORITY_EPOCH grants=$MINORITY_PROMO_GRANTS/3 code=$MINORITY_PROMO_CODE -> REFUSED NO_MAJORITY; no fence, no pg_promote, standby in recovery, timeline stayed $NEW_TIMELINE and no timeline 3 history; restarted witnesses and stale epoch $STALE_EPOCH promotion attempt grants=$STALE_GRANTS/3 code=$STALE_CODE STALE_EPOCH refused, standby in recovery, timeline unchanged" "$(( ($(now_ms) - t0) / 1000 ))"

# --- Step 7: Negative C — injected container-stop fence failure ------------

t0=$(now_ms)
SCENARIO_START_MS=$(now_ms)
info "negative C: partitioning current primary container and injecting container-stop fence failure; expecting FENCE_UNCONFIRMED refusal"
STANDBY_OLD_IP=$STANDBY_IP
if ! "$DOCKER_BIN" network disconnect "$NET_NAME" "$STANDBY_C" >/dev/null 2>&1; then
    die "failed to disconnect current primary container $STANDBY_C for fence-failure negative"
fi
FENCE_FAIL_INJECTED_MS=$(now_ms)
FENCE_FAIL_PROBE_OUT="$LOG_DIR/negative-fence-primary-probe.log"
fence_fail_deadline_ms=$(( $(now_ms) + TIMEOUT * 1000 ))
FENCE_FAIL_DETECTED_MS=0
FENCE_FAIL_PROBE=""
probe_attempts=0
while [ "$probe_attempts" -lt "$FAILURE_THRESHOLD" ]; do
    probe_attempts=$((probe_attempts + 1))
    if bounded_sql "$STANDBY_OLD_IP" "SELECT 1" 2 "$FENCE_FAIL_PROBE_OUT"; then
        die "current primary SQL probe unexpectedly succeeded after negative-C network disconnect"
    else
        probe_rc=$?
    fi
    if [ "$probe_rc" -eq 124 ]; then
        FENCE_FAIL_PROBE="timeout"
    elif grep -qi 'timeout expired' "$FENCE_FAIL_PROBE_OUT" 2>/dev/null; then
        FENCE_FAIL_PROBE="timeout"
    elif grep -qi 'connection refused' "$FENCE_FAIL_PROBE_OUT" 2>/dev/null; then
        FENCE_FAIL_PROBE="connection_refused_rc=$probe_rc"
    else
        FENCE_FAIL_PROBE="failed_rc=$probe_rc"
    fi
    FENCE_FAIL_DETECTED_MS=$(now_ms)
    if [ "$probe_attempts" -lt "$FAILURE_THRESHOLD" ]; then
        if [ "$FENCE_FAIL_DETECTED_MS" -ge "$fence_fail_deadline_ms" ]; then
            die "negative-C failure detection exceeded timeout"
        fi
        sleep_ms "$PROBE_INTERVAL_MS"
    fi
done
if [ "$FENCE_FAIL_DETECTED_MS" -eq 0 ]; then
    die "failed to detect current primary failure for negative-C scenario"
fi
if [ "$(now_ms)" -gt "$fence_fail_deadline_ms" ]; then
    die "negative-C failure detection exceeded timeout"
fi
FENCE_FAIL_SIGNAL="primary_sql_probe_failed_network_partitioned: sql_probe=$FENCE_FAIL_PROBE; ${FENCE_PROVIDER}_injected_failure; fence unconfirmed"
record_transition "negative_fence_failure" "STABLE" "SUSPECT" \
    "failure_signal=$FENCE_FAIL_SIGNAL; lease_age_ms=$(now_ms); replication_sync=false"
sleep "$(printf '%d.%03d' $((FAILURE_TIMEOUT_MS / 1000)) $((FAILURE_TIMEOUT_MS % 1000)))"
if bounded_sql "$STANDBY_OLD_IP" "SELECT 1" 2 "$FENCE_FAIL_PROBE_OUT"; then
    die "current primary unexpectedly recovered during negative-C failure window"
fi

quorum_vote "fence_failure_quorum" "$FENCE_FAIL_EPOCH" "primary"
FENCE_FAIL_QUORUM_GRANTS=$QV_GRANTS
FENCE_FAIL_QUORUM_MAJORITY=$QV_MAJORITY
if [ "$QV_MAJORITY" -ne 1 ] || [ "$QV_GRANTS" -lt "$QUORUM_MAJORITY" ]; then
    die "negative-C witness majority epoch $FENCE_FAIL_EPOCH was not available (grants=$QV_GRANTS)"
fi
FENCE_FAIL_PROVIDER=$FENCE_PROVIDER
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    record_transition "negative_fence_failure" "SUSPECT" "FENCING" \
        "quorum_majority=true epoch=$FENCE_FAIL_EPOCH grants=$FENCE_FAIL_QUORUM_GRANTS/3; kind=external_command; invoking external fencing command hook with injected failure (nonexistent target, command redacted)"
else
    record_transition "negative_fence_failure" "SUSPECT" "FENCING" \
        "quorum_majority=true epoch=$FENCE_FAIL_EPOCH grants=$FENCE_FAIL_QUORUM_GRANTS/3; kind=container_stop; invoking automatic container-stop fence with injected command failure"
fi

# Inject fencing command failure by targeting a nonexistent container name;
# the old primary container remains running/alive and fence confirmation must
# therefore fail closed.
FENCE_FAIL_ATTEMPTED=1
fence_missing_target="${STANDBY_C}-injected-missing"
if [ "$FENCE_PROVIDER" = "external_command" ]; then
    FENCE_TIMEOUT_USED=$FENCING_TIMEOUT_S
    fence_fail_external_raw="$LOG_DIR/negative-fence-external.raw.log"
    set +e
    run_external_fence_command "$FENCE_FAIL_EPOCH" "$fence_missing_target" "$STANDBY_OLD_IP" "negative_fence_failure_injected_missing_target" "$fence_fail_external_raw"
    fence_inject_rc=$?
    set -e
    FENCE_FAIL_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$fence_fail_external_raw")
    printf '%s\n' "$FENCE_FAIL_OUTPUT_EXCERPT" > "$LOG_DIR/negative-fence-external.log"
    rm -f -- "$fence_fail_external_raw"
    FENCE_FAIL_EVIDENCE_CAPTURED=1
    FENCE_FAIL_EXIT_CODE="$fence_inject_rc"
    FENCE_FAIL_TIMED_OUT=0
    if [ "$fence_inject_rc" -eq 124 ]; then
        FENCE_FAIL_TIMED_OUT=1
        FENCE_FAIL_RESULT="unconfirmed_timeout"
    else
        FENCE_FAIL_RESULT="unconfirmed_exit_rc_${fence_inject_rc}"
    fi
    if [ -z "$FENCE_FAIL_OUTPUT_EXCERPT" ]; then
        FENCE_FAIL_ERROR="injected external fence command failed rc=$fence_inject_rc (output empty)"
    else
        FENCE_FAIL_ERROR="$FENCE_FAIL_OUTPUT_EXCERPT"
    fi
    FENCE_FAIL_ACTION="external_command (injected failure: redacted operator command rc=$fence_inject_rc timeout_s=$FENCING_TIMEOUT_S timed_out=$FENCE_FAIL_TIMED_OUT; real target $STANDBY_C not passed/stopped)"
else
    set +e
    "$DOCKER_BIN" stop --timeout 5 "$fence_missing_target" >"$LOG_DIR/negative-fence-injected-stop.log" 2>&1
    fence_inject_rc=$?
    set -e
    FENCE_FAIL_OUTPUT_EXCERPT=$(redact_and_bound_fence_output "$LOG_DIR/negative-fence-injected-stop.log")
    printf '%s\n' "$FENCE_FAIL_OUTPUT_EXCERPT" > "$LOG_DIR/negative-fence-injected-stop.redacted.log"
    FENCE_FAIL_EVIDENCE_CAPTURED=1
    FENCE_FAIL_EXIT_CODE="$fence_inject_rc"
    FENCE_FAIL_TIMED_OUT=0
    if [ "$fence_inject_rc" -eq 124 ]; then
        FENCE_FAIL_TIMED_OUT=1
        FENCE_FAIL_RESULT="unconfirmed_timeout"
    else
        FENCE_FAIL_RESULT="unconfirmed_exit_rc_${fence_inject_rc}"
    fi
    FENCE_FAIL_ERROR=$(tr '\n\t\r' '   ' < "$LOG_DIR/negative-fence-injected-stop.log")
    FENCE_FAIL_ACTION="container_stop (injected failure: docker stop $fence_missing_target failed rc=$fence_inject_rc; real target $STANDBY_C not stopped)"
fi
if [ "$fence_inject_rc" -eq 0 ]; then
    die "negative-C injected fence command unexpectedly succeeded for nonexistent target"
fi
if container_running "$STANDBY_C"; then
    FENCE_FAIL_OLD_PRIMARY_RUNNING_AFTER=1
else
    FENCE_FAIL_OLD_PRIMARY_RUNNING_AFTER=0
fi
FENCE_FAIL_CONFIRMED=0
if [ "$FENCE_FAIL_OLD_PRIMARY_RUNNING_AFTER" -ne 1 ]; then
    die "negative-C old primary container was unexpectedly stopped despite injected fence failure"
fi
if [ -z "$FENCE_FAIL_ERROR" ]; then
    FENCE_FAIL_ERROR="injected docker stop failed rc=$fence_inject_rc"
fi
# Verify both cluster-role invariant and write rejection on standby: no promotion happened.
if [ "$(psql_coord primary -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
    die "standby left recovery despite FENCE_UNCONFIRMED refusal (promotion attempted?)"
fi
FENCE_FAIL_STANDBY_ROWS_BEFORE=$(psql_coord primary -c "$FULL_SQL" 2>/dev/null || true)
if "$DOCKER_BIN" exec "$PRIMARY_C" test -e /var/lib/pgrust/pg_wal/00000003.history 2>/dev/null; then
    die "FENCE_UNCONFIRMED refusal created timeline 3 history on standby"
fi
# Current primary is network-isolated but still running; query timeline locally.
local_stby_tli=""
hex_tli=$( "$DOCKER_BIN" exec -u postgres "$STANDBY_C" psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true )
case "$hex_tli" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f])
        local_stby_tli=$((16#$hex_tli))
        ;;
esac
if [ "$local_stby_tli" -ne "$NEW_TIMELINE" ]; then
    die "current primary timeline changed after FENCE_UNCONFIRMED refusal: '$local_stby_tli' (expected $NEW_TIMELINE)"
fi
# Standby must reject write attempts (read-only recovery) => no dual-writable accepted rows.
standby_probe_out="$LOG_DIR/negative-fence-standby-write-probe.log"
set +e
"$DOCKER_BIN" exec "$COORD_C" timeout 3 env PGCONNECT_TIMEOUT=2 psql -X -w -v ON_ERROR_STOP=1 \
    -h primary -p "$PG_PORT" -U postgres -d postgres -At \
    -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (907, 'ha_multicontainer_no_promote_probe');" \
    >"$standby_probe_out" 2>&1
standby_probe_rc=$?
set -e
if [ "$standby_probe_rc" -eq 0 ]; then
    die "standby unexpectedly accepted write row 907 after FENCE_UNCONFIRMED refusal (dual-writable)"
fi
FENCE_FAIL_STANDBY_ROWS_AFTER=$(psql_coord primary -c "$FULL_SQL" 2>/dev/null || true)
if [ "$FENCE_FAIL_STANDBY_ROWS_BEFORE" != "$FENCE_FAIL_STANDBY_ROWS_AFTER" ]; then
    die "standby rows/checksum changed despite FENCE_UNCONFIRMED refusal"
fi
if [ "$(psql_coord primary -c "SELECT count(*) FROM sync_drill_items WHERE id = 907" 2>/dev/null || true)" != "0" ]; then
    die "row 907 present on standby despite FENCE_UNCONFIRMED refusal"
fi
FENCE_FAIL_REFUSED=1
FENCE_FAIL_CODE="FENCE_UNCONFIRMED"
FENCE_FAIL_REASON="refusal=FENCE_UNCONFIRMED: fence_attempted=true kind=${FENCE_PROVIDER} provider=${FENCE_PROVIDER} injected failure rc=$fence_inject_rc timed_out=$FENCE_FAIL_TIMED_OUT confirmed=false; promotion_attempted=false; old_primary_alive=true"
FENCE_FAIL_PROMOTE_NOT_ATTEMPTED=1
FENCE_FAIL_TIMELINE_UNCHANGED=1
FENCE_FAIL_STANDBY_RECOVERY=1
FENCE_FAIL_OLD_PRIMARY_ALIVE=1
FENCE_FAIL_NO_DUAL_WRITE=1
record_transition "negative_fence_failure" "FENCING" "REFUSED" \
    "refusal=FENCE_UNCONFIRMED: injected ${FENCE_PROVIDER} fence command failed rc=$fence_inject_rc timed_out=$FENCE_FAIL_TIMED_OUT; fence_confirmed=false; promotion_attempted=false; old_primary_alive=true; timeline_unchanged=true"

info "restoring current primary container network and verifying replication resumes"
if ! "$DOCKER_BIN" network connect --alias standby "$NET_NAME" "$STANDBY_C" >/dev/null 2>&1; then
    die "failed to reconnect current primary container $STANDBY_C to bridge network"
fi
STANDBY_IP=$(container_ip "$STANDBY_C")
wait_psql_ready "reconnected current primary" "standby" "$TIMEOUT" "$STANDBY_C"
wait_for_sql "replication resumed sync from reconnected primary" standby \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" \
    "t" "$TIMEOUT"
wait_for_sql "standby still in recovery after restore" primary "SELECT pg_is_in_recovery()" "t" "$TIMEOUT"
if [ "$(tli_of_host standby)" -ne "$NEW_TIMELINE" ]; then
    die "timeline changed after restoring negative-C network"
fi
if [ "$(psql_coord standby -c "$FULL_SQL" 2>/dev/null || true)" != "$(psql_coord primary -c "$FULL_SQL" 2>/dev/null || true)" ]; then
    die "post-restore full checksum mismatch between promoted primary and standby"
fi
FENCE_FAIL_RESTORED=1
FENCE_FAIL_REPLICATION_RESUMED=1
record_step "negative_fence_unconfirmed_refusal" "PASS" "current primary container network disconnected (probe=$FENCE_FAIL_PROBE) and ${FENCE_PROVIDER} fence command injected failure (target=$fence_missing_target rc=$fence_inject_rc timed_out=$FENCE_FAIL_TIMED_OUT error='$FENCE_FAIL_ERROR') with witness majority epoch $FENCE_FAIL_EPOCH grants=$FENCE_FAIL_QUORUM_GRANTS/3 granted; coordinator REFUSED promotion code=$FENCE_FAIL_CODE fence_confirmed=false; old primary container still running/alive; no pg_promote attempted; standby in recovery, timeline unchanged $NEW_TIMELINE and no timeline 3 history; standby rejected write row 907 (read-only) so no dual-writable accepted rows; restored network and replication sync state resumed" "$(( ($(now_ms) - t0) / 1000 ))"
# --- Step 8: SyncRep timeout/cancel semantics regression (W186) -------------

t0=$(now_ms)
SYNCT_STATUS="FAIL"
SYNCT_STANDBY_CONTAINER="$PRIMARY_C"
info "syncrep_timeout: preparing 2PC transactions (500ms + ${SYNCT_BIG_ITERATIONS}x${SYNCT_BIG_SAVEPOINTS} savepoints) on current primary while sync standby connected"
SYNCT_PREP_SQL="$RUN_DIR/syncrep-prepare-2pc.sql"
{
    printf "BEGIN;\nINSERT INTO sync_drill_items VALUES (921, 'w193_cp_timeout_500ms');\nPREPARE TRANSACTION 'w193_cp500';\n"
    i=1
    while [ "$i" -le "$SYNCT_BIG_ITERATIONS" ]; do
        printf "BEGIN;\nINSERT INTO sync_drill_items VALUES (%d, 'w193_cp_timeout_1ms_big_%d');\n" "$((921 + i))" "$i"
        # shellcheck disable=SC2016
        "$PERL_BIN" -e 'my $n = shift; for my $j (1..$n) { print "SAVEPOINT s$j; RELEASE SAVEPOINT s$j;\n"; }' "$SYNCT_BIG_SAVEPOINTS"
        printf "PREPARE TRANSACTION 'w193_big_%d';\n" "$i"
        i=$((i + 1))
    done
} > "$SYNCT_PREP_SQL"
if ! "$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout "$TIMEOUT" psql -X -w -q -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    < "$SYNCT_PREP_SQL" >"$LOG_DIR/syncrep-prepare-2pc.log" 2>&1; then
    die "syncrep_timeout: failed to prepare 2PC transactions: $(tr '\n\t\r' '   ' < "$LOG_DIR/syncrep-prepare-2pc.log")"
fi
synct_prep_count=$(synct_primary_scalar "SELECT count(*) FROM pg_prepared_xacts WHERE gid LIKE 'w193_%'")
if [ "$synct_prep_count" != "6" ]; then
    die "syncrep_timeout: expected 6 prepared transactions before partition, got '$synct_prep_count'"
fi
if ! "$DOCKER_BIN" network disconnect "$NET_NAME" "$PRIMARY_C" >/dev/null 2>&1; then
    die "syncrep_timeout: failed to disconnect standby container $PRIMARY_C from bridge network"
fi
SYNCT_PARTITIONED=1
info "syncrep_timeout: standby container $PRIMARY_C disconnected from $NET_NAME; running timeout/cancel matrix on current primary $STANDBY_C"

# Normal sync commit with statement_timeout=500ms: C disables the timeout
# before commit (finish_xact_command), so the commit must stay blocked on
# SyncRep past 500ms until an external release (pg_cancel_backend).
SYNCT_NORMAL_NOTE="w193_normal_timeout_ignored"
SYNCT_NORMAL_SQL="$RUN_DIR/syncrep-normal.sql"
SYNCT_NORMAL_OUT="$LOG_DIR/syncrep-normal.log"
cat > "$SYNCT_NORMAL_SQL" <<'SQL'
SET statement_timeout='500ms';
SET synchronous_commit=on;
INSERT INTO sync_drill_items VALUES (920, 'w193_normal_timeout_ignored');
SQL
SYNCT_NORMAL_START_MS=$(now_ms)
"$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout 30 psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    < "$SYNCT_NORMAL_SQL" > "$SYNCT_NORMAL_OUT" 2>&1 &
SYNCT_BG_PID=$!
if ! SYNCT_NORMAL_VPID=$(synct_waiting_pid "$SYNCT_NORMAL_NOTE"); then
    kill "$SYNCT_BG_PID" 2>/dev/null || true
    wait "$SYNCT_BG_PID" 2>/dev/null || true
    SYNCT_BG_PID=""
    die "syncrep_timeout: normal sync commit with statement_timeout=500ms did not enter SyncRep wait: $(tr '\n\t\r' '   ' < "$SYNCT_NORMAL_OUT")"
fi
sleep 1.2
SYNCT_NORMAL_OBSERVED_MS=$(( $(now_ms) - SYNCT_NORMAL_START_MS ))
if ! kill -0 "$SYNCT_BG_PID" 2>/dev/null; then
    set +e
    wait "$SYNCT_BG_PID"
    early_rc=$?
    set -e
    SYNCT_BG_PID=""
    die "syncrep_timeout: normal sync commit returned early rc=$early_rc despite statement_timeout=500ms while blocked (timeout must be ignored per C)"
fi
SYNCT_NORMAL_ALIVE=1
SYNCT_NORMAL_WAIT_EVENT="SyncRep"
normal_row_before=$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = 920")
if [ "$normal_row_before" != "0" ]; then
    kill "$SYNCT_BG_PID" 2>/dev/null || true
    wait "$SYNCT_BG_PID" 2>/dev/null || true
    SYNCT_BG_PID=""
    die "syncrep_timeout: normal sync commit row 920 committed before sync release (silent ack, count=$normal_row_before)"
fi
SYNCT_NORMAL_ROW_BEFORE_RELEASE=0
SYNCT_NORMAL_RELEASE="pg_cancel_backend"
synct_t_cancel=$(now_ms)
if ! local_psql_primary "$STANDBY_C" -q -c "SELECT pg_cancel_backend($SYNCT_NORMAL_VPID)" >/dev/null 2>&1; then
    die "syncrep_timeout: pg_cancel_backend($SYNCT_NORMAL_VPID) failed for normal sync commit"
fi
set +e
synct_wait_bg "$SYNCT_BG_PID" "normal sync commit after pg_cancel_backend" 10
synct_normal_rc=$?
set -e
SYNCT_BG_PID=""
SYNCT_NORMAL_RELEASE_MS=$(( $(now_ms) - synct_t_cancel ))
SYNCT_NORMAL_RELEASE_RC=$synct_normal_rc
if [ "$synct_normal_rc" -ne 0 ]; then
    die "syncrep_timeout: normal sync commit after cancel rc=$synct_normal_rc output=$(tr '\n\t\r' '   ' < "$SYNCT_NORMAL_OUT")"
fi
if ! synct_has_user_warning "$SYNCT_NORMAL_OUT" || ! synct_has_detail "$SYNCT_NORMAL_OUT"; then
    die "syncrep_timeout: normal sync commit cancel missing C warning/DETAIL: $(tr '\n\t\r' '   ' < "$SYNCT_NORMAL_OUT")"
fi
SYNCT_NORMAL_WARNING=1
if [ "$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = 920")" != "1" ]; then
    die "syncrep_timeout: normal sync commit row 920 not committed locally after cancel"
fi
SYNCT_NORMAL_LOCAL_COMMIT=1
SYNCT_STATEMENT_TIMEOUT_COMMIT_IGNORED=1

# COMMIT PREPARED with statement_timeout=500ms while standby partitioned:
# statement timer stays armed through portal execution -> C WARNING +
# local COMMIT PREPARED around 500ms, prepared state consumed.
SYNCT_CP500_SQL="$RUN_DIR/syncrep-cp500.sql"
SYNCT_CP500_OUT="$LOG_DIR/syncrep-cp500.log"
cat > "$SYNCT_CP500_SQL" <<'SQL'
SET statement_timeout='500ms';
COMMIT PREPARED 'w193_cp500';
SQL
set +e
synct_t_cp=$(now_ms)
"$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout 4 psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    < "$SYNCT_CP500_SQL" > "$SYNCT_CP500_OUT" 2>&1
synct_cp_rc=$?
SYNCT_CP_500_ELAPSED_MS=$(( $(now_ms) - synct_t_cp ))
set -e
SYNCT_CP_500_RC=$synct_cp_rc
if [ "$synct_cp_rc" -ne 0 ]; then
    SYNCT_CP_HANG_DETECTED=1
    die "syncrep_timeout: COMMIT PREPARED statement_timeout=500ms failed/hung rc=$synct_cp_rc elapsed_ms=$SYNCT_CP_500_ELAPSED_MS output=$(tr '\n\t\r' '   ' < "$SYNCT_CP500_OUT")"
fi
if [ "$SYNCT_CP_500_ELAPSED_MS" -lt 400 ] || [ "$SYNCT_CP_500_ELAPSED_MS" -gt 3000 ]; then
    die "syncrep_timeout: COMMIT PREPARED statement_timeout=500ms elapsed_ms=$SYNCT_CP_500_ELAPSED_MS outside bounded 400..3000ms range"
fi
if ! synct_has_user_warning "$SYNCT_CP500_OUT" || ! synct_has_detail "$SYNCT_CP500_OUT" || ! grep -q 'COMMIT PREPARED' "$SYNCT_CP500_OUT"; then
    die "syncrep_timeout: COMMIT PREPARED statement_timeout=500ms missing C warning/DETAIL/COMMIT PREPARED: $(tr '\n\t\r' '   ' < "$SYNCT_CP500_OUT")"
fi
SYNCT_CP_500_WARNING=1
if [ "$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = 921")" != "1" ]; then
    die "syncrep_timeout: COMMIT PREPARED 500ms row 921 not committed locally"
fi
SYNCT_CP_500_PREPARED_LEFT=$(synct_primary_scalar "SELECT count(*) FROM pg_prepared_xacts WHERE gid = 'w193_cp500'")
if [ "$SYNCT_CP_500_PREPARED_LEFT" != "0" ]; then
    die "syncrep_timeout: prepared transaction w193_cp500 left in pg_prepared_xacts after COMMIT PREPARED timeout"
fi
if [ "$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")" != "0" ]; then
    die "syncrep_timeout: waiter left after COMMIT PREPARED 500ms timeout"
fi
SYNCT_CP_500_LOCAL_COMMIT=1

# Large prepared transactions (8000 savepoints, statement_timeout=1ms)
# repeated N iterations to exercise the W186 lost-timeout-wakeup race:
# each must emit the C warning and complete locally promptly, never hang.
synct_big_min=999999
synct_big_max=0
i=1
while [ "$i" -le "$SYNCT_BIG_ITERATIONS" ]; do
    gid="w193_big_$i"
    row=$((921 + i))
    sqlf="$RUN_DIR/syncrep-big-$i.sql"
    outf="$LOG_DIR/syncrep-big-$i.log"
    printf "SET statement_timeout='1ms';\nCOMMIT PREPARED '%s';\n" "$gid" > "$sqlf"
    set +e
    synct_t_i=$(now_ms)
    "$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout 3 psql -X -w -v ON_ERROR_STOP=1 \
        -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
        < "$sqlf" > "$outf" 2>&1
    rci=$?
    el=$(( $(now_ms) - synct_t_i ))
    set -e
    if [ "$el" -lt "$synct_big_min" ]; then synct_big_min=$el; fi
    if [ "$el" -gt "$synct_big_max" ]; then synct_big_max=$el; fi
    if [ "$rci" -ne 0 ] || [ "$el" -gt 2500 ]; then
        SYNCT_CP_HANG_DETECTED=1
        die "syncrep_timeout: big COMMIT PREPARED iteration $i (${SYNCT_BIG_SAVEPOINTS} savepoints, statement_timeout=1ms) rc=$rci elapsed_ms=$el exceeds prompt bound 2500ms; output=$(tr '\n\t\r' '   ' < "$outf")"
    fi
    if ! synct_has_user_warning "$outf" || ! synct_has_detail "$outf" || ! grep -q 'COMMIT PREPARED' "$outf"; then
        die "syncrep_timeout: big COMMIT PREPARED iteration $i missing C warning/DETAIL/COMMIT PREPARED: $(tr '\n\t\r' '   ' < "$outf")"
    fi
    if [ "$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = $row")" != "1" ]; then
        die "syncrep_timeout: big COMMIT PREPARED iteration $i row $row not committed locally"
    fi
    if [ "$(synct_primary_scalar "SELECT count(*) FROM pg_prepared_xacts WHERE gid = '$gid'")" != "0" ]; then
        die "syncrep_timeout: big COMMIT PREPARED iteration $i prepared state $gid not consumed"
    fi
    if [ "$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")" != "0" ]; then
        die "syncrep_timeout: big COMMIT PREPARED iteration $i left SyncRep waiter queued"
    fi
    SYNCT_CP_ITERATIONS=$i
    i=$((i + 1))
done
SYNCT_CP_BIG_DURATION_MIN_MS=$synct_big_min
SYNCT_CP_BIG_DURATION_MAX_MS=$synct_big_max
SYNCT_CP_BIG_ALL_RC_ZERO=1
SYNCT_CP_BIG_ALL_WARNING=1
SYNCT_CP_BIG_ALL_LOCAL_COMMIT=1
SYNCT_CP_WAITERS_FINAL=$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")
SYNCT_CP_PREPARED_FINAL=$(synct_primary_scalar "SELECT count(*) FROM pg_prepared_xacts WHERE gid LIKE 'w193_%'")
if [ "$SYNCT_CP_WAITERS_FINAL" != "0" ] || [ "$SYNCT_CP_PREPARED_FINAL" != "0" ]; then
    die "syncrep_timeout: prepared loop cleanup bad: waiters=$SYNCT_CP_WAITERS_FINAL prepared=$SYNCT_CP_PREPARED_FINAL"
fi

# pg_cancel_backend matrix: C WARNING + local commit, client rc=0.
SYNCT_CANCEL_NOTE="w193_cancel"
cat > "$RUN_DIR/syncrep-cancel.sql" <<'SQL'
SET synchronous_commit=on;
INSERT INTO sync_drill_items VALUES (927, 'w193_cancel');
SQL
SYNCT_CANCEL_OUT="$LOG_DIR/syncrep-cancel.log"
"$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout 30 psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    < "$RUN_DIR/syncrep-cancel.sql" > "$SYNCT_CANCEL_OUT" 2>&1 &
SYNCT_BG_PID=$!
if ! SYNCT_CANCEL_VPID=$(synct_waiting_pid "$SYNCT_CANCEL_NOTE"); then
    kill "$SYNCT_BG_PID" 2>/dev/null || true
    wait "$SYNCT_BG_PID" 2>/dev/null || true
    SYNCT_BG_PID=""
    die "syncrep_timeout: cancel test sync commit did not enter SyncRep wait"
fi
SYNCT_CANCEL_WAIT_EVENT="SyncRep"
synct_t_cancel=$(now_ms)
if ! local_psql_primary "$STANDBY_C" -q -c "SELECT pg_cancel_backend($SYNCT_CANCEL_VPID)" >/dev/null 2>&1; then
    die "syncrep_timeout: pg_cancel_backend($SYNCT_CANCEL_VPID) failed for cancel test"
fi
set +e
synct_wait_bg "$SYNCT_BG_PID" "cancel test commit after pg_cancel_backend" 10
synct_cancel_rc=$?
set -e
SYNCT_BG_PID=""
SYNCT_CANCEL_ELAPSED_MS=$(( $(now_ms) - synct_t_cancel ))
SYNCT_CANCEL_RC=$synct_cancel_rc
if [ "$synct_cancel_rc" -ne 0 ]; then
    die "syncrep_timeout: cancel test rc=$synct_cancel_rc output=$(tr '\n\t\r' '   ' < "$SYNCT_CANCEL_OUT")"
fi
if ! synct_has_user_warning "$SYNCT_CANCEL_OUT" || ! synct_has_detail "$SYNCT_CANCEL_OUT"; then
    die "syncrep_timeout: cancel test missing C warning/DETAIL: $(tr '\n\t\r' '   ' < "$SYNCT_CANCEL_OUT")"
fi
if [ "$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = 927")" != "1" ]; then
    die "syncrep_timeout: cancel test row 927 not committed locally"
fi
SYNCT_CANCEL_WARNING=1
SYNCT_CANCEL_LOCAL_COMMIT=1

# pg_terminate_backend matrix: C WARNING + connection lost; row committed
# locally, backend gone.
SYNCT_TERMINATE_NOTE="w193_terminate"
cat > "$RUN_DIR/syncrep-terminate.sql" <<'SQL'
SET synchronous_commit=on;
INSERT INTO sync_drill_items VALUES (928, 'w193_terminate');
SQL
SYNCT_TERMINATE_OUT="$LOG_DIR/syncrep-terminate.log"
"$DOCKER_BIN" exec -i -u postgres "$STANDBY_C" timeout 30 psql -X -w -v ON_ERROR_STOP=1 \
    -h /var/run/postgresql -p "$PG_PORT" -U postgres -d postgres -At \
    < "$RUN_DIR/syncrep-terminate.sql" > "$SYNCT_TERMINATE_OUT" 2>&1 &
SYNCT_BG_PID=$!
if ! SYNCT_TERMINATE_VPID=$(synct_waiting_pid "$SYNCT_TERMINATE_NOTE"); then
    kill "$SYNCT_BG_PID" 2>/dev/null || true
    wait "$SYNCT_BG_PID" 2>/dev/null || true
    SYNCT_BG_PID=""
    die "syncrep_timeout: terminate test sync commit did not enter SyncRep wait"
fi
SYNCT_TERMINATE_WAIT_EVENT="SyncRep"
synct_t_term=$(now_ms)
if ! local_psql_primary "$STANDBY_C" -q -c "SELECT pg_terminate_backend($SYNCT_TERMINATE_VPID)" >/dev/null 2>&1; then
    die "syncrep_timeout: pg_terminate_backend($SYNCT_TERMINATE_VPID) failed for terminate test"
fi
set +e
synct_wait_bg "$SYNCT_BG_PID" "terminate test commit after pg_terminate_backend" 10
synct_term_rc=$?
set -e
SYNCT_BG_PID=""
SYNCT_TERMINATE_ELAPSED_MS=$(( $(now_ms) - synct_t_term ))
SYNCT_TERMINATE_RC=$synct_term_rc
if [ "$synct_term_rc" -eq 0 ]; then
    die "syncrep_timeout: terminate test unexpectedly succeeded rc=0; C requires connection loss"
fi
if ! synct_has_terminate_warning "$SYNCT_TERMINATE_OUT" || ! synct_has_detail "$SYNCT_TERMINATE_OUT"; then
    die "syncrep_timeout: terminate test missing C warning/DETAIL: $(tr '\n\t\r' '   ' < "$SYNCT_TERMINATE_OUT")"
fi
if ! grep -Eq 'connection to server was lost|server closed the connection unexpectedly' "$SYNCT_TERMINATE_OUT"; then
    die "syncrep_timeout: terminate test output missing connection loss: $(tr '\n\t\r' '   ' < "$SYNCT_TERMINATE_OUT")"
fi
SYNCT_TERMINATE_WARNING=1
SYNCT_TERMINATE_CONN_LOST=1
synct_gone=0
j=0
while [ "$j" -lt 40 ]; do
    if [ "$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE pid = $SYNCT_TERMINATE_VPID")" = "0" ]; then
        synct_gone=1
        break
    fi
    j=$((j + 1))
    sleep 0.05
done
if [ "$synct_gone" -ne 1 ]; then
    die "syncrep_timeout: terminated backend pid $SYNCT_TERMINATE_VPID still present"
fi
SYNCT_TERMINATE_BACKEND_GONE=1
if [ "$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id = 928")" != "1" ]; then
    die "syncrep_timeout: terminate test row 928 not committed locally"
fi
SYNCT_TERMINATE_LOCAL_COMMIT=1

# Client disconnect while waiting: backend stays in SyncRep until standby
# resumes; row is not silently acked.
SYNCT_DISCONNECT_NOTE="w193_disconnect"
"$DOCKER_BIN" exec -u postgres "$STANDBY_C" bash -c '
    rm -f /tmp/w193_disconnect.out /tmp/w193_disconnect.pid
    psql -X -w -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$2" -U postgres -d postgres -At \
      -c "$1" > /tmp/w193_disconnect.out 2>&1 &
    echo $! > /tmp/w193_disconnect.pid
' _ "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (929, 'w193_disconnect');" "$PG_PORT"
if ! SYNCT_DISCONNECT_VPID=$(synct_waiting_pid "$SYNCT_DISCONNECT_NOTE"); then
    die "syncrep_timeout: client-disconnect sync commit did not enter SyncRep wait"
fi
SYNCT_DISCONNECT_WAIT_EVENT="SyncRep"
synct_disc_cpid=$("$DOCKER_BIN" exec -u postgres "$STANDBY_C" cat /tmp/w193_disconnect.pid 2>/dev/null | tr -d '\r\n' || true)
if [ -z "$synct_disc_cpid" ]; then
    die "syncrep_timeout: could not read client psql pid for disconnect test"
fi
"$DOCKER_BIN" exec -u postgres "$STANDBY_C" bash -c "kill -KILL $synct_disc_cpid" >/dev/null 2>&1 || true
sleep 0.3
synct_still=$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE pid = $SYNCT_DISCONNECT_VPID AND wait_event = 'SyncRep'")
if [ "$synct_still" != "1" ]; then
    die "syncrep_timeout: client disconnect unexpectedly released SyncRep wait (still=$synct_still); C backend stays waiting until sync release"
fi
SYNCT_DISCONNECT_BACKEND_STILL_WAITING=1

# Before restore: rows that locally completed (920..928 = 9 rows) are local
# only; disconnected standby has none; client-disconnect row 929 not visible.
SYNCT_PRIMARY_ROWS_BEFORE_RESUME=$(synct_primary_scalar "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 920 AND 929")
if [ "$SYNCT_PRIMARY_ROWS_BEFORE_RESUME" != "9" ]; then
    die "syncrep_timeout: expected 9 locally completed rows 920..928 before resume, got $SYNCT_PRIMARY_ROWS_BEFORE_RESUME"
fi
SYNCT_STANDBY_ROWS_BEFORE_RESUME=$(local_psql_primary "$PRIMARY_C" -c "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 920 AND 929" 2>/dev/null || true)
if [ "$SYNCT_STANDBY_ROWS_BEFORE_RESUME" != "0" ]; then
    die "syncrep_timeout: standby unexpectedly has rows 920..929 before resume (count=$SYNCT_STANDBY_ROWS_BEFORE_RESUME; silent ack?)"
fi

info "syncrep_timeout: restoring standby container $PRIMARY_C network; verifying replication and checksums"
if ! "$DOCKER_BIN" network connect --alias primary "$NET_NAME" "$PRIMARY_C" >/dev/null 2>&1; then
    die "syncrep_timeout: failed to reconnect standby container $PRIMARY_C to bridge network"
fi
SYNCT_RESTORED=1
SYNCT_PRIMARY_NEW_IP=$(container_ip "$PRIMARY_C")
if [ -z "$SYNCT_PRIMARY_NEW_IP" ] || [ "$SYNCT_PRIMARY_NEW_IP" = "$STANDBY_IP" ]; then
    die "syncrep_timeout: invalid reconnected standby container IP '$SYNCT_PRIMARY_NEW_IP'"
fi
PRIMARY_IP=$SYNCT_PRIMARY_NEW_IP
wait_psql_ready "syncrep_timeout reconnected standby" "primary" "$TIMEOUT" "$PRIMARY_C"
wait_for_sql "syncrep_timeout sync standby reattached" standby \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" \
    "t" "$TIMEOUT"
wait_for_sql "syncrep_timeout rows 920..929 replicated to standby" primary \
    "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 920 AND 929" "10" "$TIMEOUT"
wait_for_sql "syncrep_timeout waiters drained" standby \
    "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'" "0" "$TIMEOUT"
SYNCT_REPLICATION_RESUMED=1
SYNCT_DISCONNECT_REPLICATED=1
psql_coord standby -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (930, 'w193_post_resume_sync_ok');" >/dev/null \
    || die "syncrep_timeout: post-resume healthy synchronous commit row 930 failed"
wait_for_sql "syncrep_timeout post-resume sync row 930 replicated" primary \
    "SELECT count(*) FROM sync_drill_items WHERE id = 930" "1" "$TIMEOUT"
SYNCT_POST_RESUME_SYNC_OK=1
SYNCT_WAITERS_FINAL=$(synct_primary_scalar "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'")
SYNCT_PREPARED_FINAL=$(synct_primary_scalar "SELECT count(*) FROM pg_prepared_xacts")
if [ "$SYNCT_WAITERS_FINAL" != "0" ] || [ "$SYNCT_PREPARED_FINAL" != "0" ]; then
    die "syncrep_timeout: final cleanup bad: waiters=$SYNCT_WAITERS_FINAL prepared=$SYNCT_PREPARED_FINAL"
fi
SYNCT_ROWS_SQL="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id),'')) FROM sync_drill_items WHERE id BETWEEN 920 AND 929"
synct_rows_p=$(psql_coord standby -c "$SYNCT_ROWS_SQL" 2>/dev/null || true)
synct_rows_s=$(psql_coord primary -c "$SYNCT_ROWS_SQL" 2>/dev/null || true)
if [ -z "$synct_rows_p" ] || [ "$synct_rows_p" != "$synct_rows_s" ]; then
    die "syncrep_timeout: rows 920..929 checksum mismatch primary='$synct_rows_p' standby='$synct_rows_s'"
fi
case "$synct_rows_p" in
    10:*) ;;
    *) die "syncrep_timeout: unexpected rows 920..929 checksum '$synct_rows_p' (expected 10:<md5>)" ;;
esac
SYNCT_ROWS_CHECKSUM=$synct_rows_p
synct_full_p=$(psql_coord standby -c "$FULL_SQL" 2>/dev/null || true)
synct_full_s=$(psql_coord primary -c "$FULL_SQL" 2>/dev/null || true)
if [ -z "$synct_full_p" ] || [ "$synct_full_p" != "$synct_full_s" ]; then
    die "syncrep_timeout: final full checksum mismatch primary='$synct_full_p' standby='$synct_full_s'"
fi
SYNCT_PRIMARY_CHECKSUM=$synct_full_p
SYNCT_STANDBY_CHECKSUM=$synct_full_s
SYNCT_CHECKSUMS_MATCH=1
SYNCT_NO_SILENT_SYNC_ACK=1
SYNCT_C_CONTRACT_VERIFIED=1
SYNCT_STATUS="PASS"
record_step "syncrep_timeout_semantics" "PASS" "standby container $PRIMARY_C network-disconnected: normal sync commit statement_timeout=500ms ignored/blocked >${SYNCT_NORMAL_OBSERVED_MS}ms wait_event=$SYNCT_NORMAL_WAIT_EVENT row_before_release=$SYNCT_NORMAL_ROW_BEFORE_RELEASE then pg_cancel_backend warning+local commit (rc=$SYNCT_NORMAL_RELEASE_RC ${SYNCT_NORMAL_RELEASE_MS}ms); COMMIT PREPARED statement_timeout=500ms warning+local COMMIT PREPARED ${SYNCT_CP_500_ELAPSED_MS}ms prepared_left=$SYNCT_CP_500_PREPARED_LEFT; big COMMIT PREPARED ${SYNCT_BIG_SAVEPOINTS} savepoints statement_timeout=1ms x${SYNCT_CP_ITERATIONS} all rc=0 warning+local commit min/max ${SYNCT_CP_BIG_DURATION_MIN_MS}/${SYNCT_CP_BIG_DURATION_MAX_MS}ms waiters=$SYNCT_CP_WAITERS_FINAL prepared=$SYNCT_CP_PREPARED_FINAL; cancel rc=$SYNCT_CANCEL_RC ${SYNCT_CANCEL_ELAPSED_MS}ms warning+local commit; terminate rc=$SYNCT_TERMINATE_RC ${SYNCT_TERMINATE_ELAPSED_MS}ms warning+connection_lost+local commit backend_gone=$SYNCT_TERMINATE_BACKEND_GONE; client_disconnect backend_still_waiting=$SYNCT_DISCONNECT_BACKEND_STILL_WAITING; before_resume primary_rows=$SYNCT_PRIMARY_ROWS_BEFORE_RESUME standby_rows=$SYNCT_STANDBY_ROWS_BEFORE_RESUME; restored network sync reattached row 930 healthy sync ok; rows 920..929 checksum=$SYNCT_ROWS_CHECKSUM full checksum=$SYNCT_PRIMARY_CHECKSUM matched; waiters_final=$SYNCT_WAITERS_FINAL prepared_final=$SYNCT_PREPARED_FINAL; no silent sync ack (W186 C contract verified)" "$(( ($(now_ms) - t0) / 1000 ))"
record_step "ha_multicontainer_drill_complete" "PASS" "EXPERIMENTAL single-Docker-host multi-container HA+quorum+fencing drill passed: separate containers on isolated bridge network (no published host ports), lease epochs $INITIAL_EPOCH->$POSITIVE_EPOCH, fencing_provider=$FENCE_PROVIDER (fencing_kind=$FENCE_PROVIDER) fence confirmed before pg_promote, timeline $OLD_TIMELINE->$NEW_TIMELINE, rejoin verified, negative NO_MAJORITY/stale-epoch/FENCE_UNCONFIRMED refusals, SyncRep timeout/cancel C-contract regression verified; observed rto_ms=$FAILOVER_RTO_DETECTED_TO_CLIENT_MS rpo_rows_lost=$RPO_ROWS_LOST sla=$SLA_OVERALL_STATUS enforce_sla=$ENFORCE_SLA; NOT multi-host/STONITH/production consensus/HA/SLA evidence" 0
FINAL_STATUS="PASS"
FINAL_EXIT=0
exit 0
