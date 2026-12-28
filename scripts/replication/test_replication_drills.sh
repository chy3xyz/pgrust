#!/usr/bin/env bash
# Offline tests for scripts/replication/physical_failover_drill.sh (--tls-scram
# option/dry-run/gating), scripts/replication/ha_splitbrain_drill.sh
# (gated split-brain/fencing option validation and --check dry-run),
# scripts/replication/sync_replication_drill.sh (sync/cascade/promotion
# option validation and --check), and
# scripts/replication/walgen_lifecycle_drill.sh (WALGEN lifecycle/hot-standby
# option validation and --check).
# Uses stub binaries and temporary directories; no server, connection, or
# Docker image is required.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PHYSICAL="$SCRIPT_DIR/physical_failover_drill.sh"
SPLITBRAIN="$SCRIPT_DIR/ha_splitbrain_drill.sh"
SYNCREP="$SCRIPT_DIR/sync_replication_drill.sh"
WALGEN="$SCRIPT_DIR/walgen_lifecycle_drill.sh"
HAQUORUM="$SCRIPT_DIR/ha_quorum_drill.sh"
HA_AUTO_FAILOVER="$SCRIPT_DIR/ha_auto_failover_drill.sh"
NETNS_DRILL="$SCRIPT_DIR/network_partition_drill.sh"
HA_MULTICONTAINER="$SCRIPT_DIR/ha_multicontainer_drill.sh"
NODE_HELPER="$SCRIPT_DIR/ha_multicontainer_node.sh"
NETNS_REPORT_TEST="$SCRIPT_DIR/test_netns_partition_report.py"
HMC_REPORT_PY="$SCRIPT_DIR/../ci/experimental_report.py"
WITNESS="$SCRIPT_DIR/quorum_witness.pl"
PROXY_SCRIPT="$SCRIPT_DIR/tcp_partition_proxy.pl"

usage() {
    cat <<'EOF'
Usage: test_replication_drills.sh [--help]

Run offline tests for scripts/replication/physical_failover_drill.sh and
scripts/replication/ha_splitbrain_drill.sh (stub binaries, no server).
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2
    usage >&2
    exit 2
fi

if [ ! -f "$PHYSICAL" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$PHYSICAL" >&2
    exit 1
fi
if [ ! -f "$SPLITBRAIN" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$SPLITBRAIN" >&2
    exit 1
fi
if [ ! -f "$SYNCREP" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$SYNCREP" >&2
    exit 1
fi
if [ ! -f "$WALGEN" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$WALGEN" >&2
    exit 1
fi
if [ ! -f "$HAQUORUM" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$HAQUORUM" >&2
    exit 1
fi
if [ ! -f "$HA_AUTO_FAILOVER" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$HA_AUTO_FAILOVER" >&2
    exit 1
fi
if [ ! -f "$NETNS_DRILL" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$NETNS_DRILL" >&2
    exit 1
fi
if [ ! -f "$HA_MULTICONTAINER" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$HA_MULTICONTAINER" >&2
    exit 1
fi
if [ ! -f "$NODE_HELPER" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$NODE_HELPER" >&2
    exit 1
fi
if [ ! -f "$NETNS_REPORT_TEST" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$NETNS_REPORT_TEST" >&2
    exit 1
fi
if [ ! -f "$WITNESS" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$WITNESS" >&2
    exit 1
fi
if [ ! -f "$PROXY_SCRIPT" ]; then
    printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$PROXY_SCRIPT" >&2
    exit 1
fi

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset PGRUST_BIN_DIR PGRUST_POSTGRES PGRUST_PGSHAREDIR PGRUST_BIN
unset PHYSICAL_REPLICA_FLAVOR REPL_PRIMARY_MODE REPL_WORK_DIR REPL_REPORT_FILE
unset SB_WORK_DIR SB_REPORT_FILE SB_SCHEMA SB_TIMEOUT
unset ARTIFACT_DIR ART WALGEN_WORK_DIR WALGEN_EVIDENCE_DIR WALGEN_PRIMARY_PORT
unset WALGEN_STANDBY_PORT WALGEN_ITERATIONS WALGEN_TIMEOUT
unset HAQ_WORK_DIR HAQ_REPORT_FILE HAQ_TIMEOUT HAQ_PRIMARY_PORT
unset HAQ_STANDBY_PORT HAQ_PROXY_PORT HAQ_WITNESS1_PORT HAQ_WITNESS2_PORT HAQ_WITNESS3_PORT
unset HAQ_FENCING_COMMAND HAQ_FENCING_TIMEOUT_S HAQ_SLA_RTO_MS HAQ_SLA_RPO_ROWS ENFORCE_SLA
unset HAAF_WORK_DIR HAAF_REPORT_FILE HAAF_TIMEOUT HAAF_LEASE_MS HAAF_RENEW_MS
unset HAAF_FAILURE_TIMEOUT_MS HAAF_PRIMARY_PORT HAAF_STANDBY_PORT HAAF_PROXY_PORT
unset HAAF_WITNESS1_PORT HAAF_WITNESS2_PORT HAAF_WITNESS3_PORT
unset HAAF_FENCING_COMMAND HAAF_FENCING_TIMEOUT_S HAAF_SLA_RTO_MS HAAF_SLA_RPO_ROWS
unset NETNS_WORK_DIR NETNS_REPORT_FILE NETNS_TIMEOUT NETNS_PRIMARY_PORT NETNS_STANDBY_PORT
unset NETNS_DELAY_MS NETNS_COMMITS NETNS_BLOCK_HOLD_MS NETNS_PRIMARY_IP NETNS_STANDBY_IP
unset NETNS_TOOLS_DIR NETNS_PG_USER
unset HMC_WORK_DIR HMC_REPORT_FILE HMC_TIMEOUT HMC_LEASE_MS HMC_RENEW_MS HMC_FAILURE_TIMEOUT_MS
unset HMC_PG_PORT HMC_WITNESS_PORT HMC_PG_IMAGE PGRUST_ARTIFACT_TAR PGRUST_SHA256 DOCKER_BIN
unset HMC_PROBE_INTERVAL_MS HMC_FAILURE_THRESHOLD HMC_PROMOTE_TIMEOUT_MS
unset HMC_FENCING_COMMAND HMC_FENCING_TIMEOUT_S HMC_SLA_RTO_MS HMC_SLA_RPO_ROWS ENFORCE_SLA

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-repl-drill-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

PG_BIN="$TMPROOT/pgbin"
PGRUST_BIN="$TMPROOT/pgrustbin"
NET_TOOLS="$TMPROOT/nettools"
EMPTY_NET_TOOLS="$TMPROOT/empty-nettools"
WORK="$TMPROOT/work"
mkdir -p "$PG_BIN" "$PGRUST_BIN/share" "$NET_TOOLS" "$EMPTY_NET_TOOLS" "$WORK"

DOCKER_STUB="$TMPROOT/docker-stub"
cat > "$DOCKER_STUB" <<'EOF'
#!/usr/bin/env bash
echo "stub docker must not run in offline ha_multicontainer tests" >&2
exit 99
EOF
chmod +x "$DOCKER_STUB"

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf 'ok %d - %s\n' "$PASS" "$1"
}

not_ok() {
    FAIL=$((FAIL + 1))
    printf 'not ok - %s\n' "$1" >&2
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" >&2
    fi
}

for tool in psql postgres initdb pg_basebackup pg_verifybackup; do
    cat > "$PG_BIN/$tool" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "stub-tool (PostgreSQL) 18.7"
    exit 0
fi
echo "stub tool must not run live" >&2
exit 1
EOF
    chmod +x "$PG_BIN/$tool"
done
cat > "$PGRUST_BIN/postgres" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pgrust 0.4-beta (PostgreSQL 18.6 compatible)"
    exit 0
fi
if [ "${1:-}" = "initdb" ]; then
    echo "initdb (pgrust) 18.6"
    exit 0
fi
echo "stub pgrust must not run live" >&2
exit 1
EOF
chmod +x "$PGRUST_BIN/postgres"
cat > "$PGRUST_BIN/initdb" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "initdb (pgrust) 18.6"
    exit 0
fi
echo "stub pgrust initdb must not run live" >&2
exit 1
EOF
chmod +x "$PGRUST_BIN/initdb"
cat > "$PGRUST_BIN/pg_waldump" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "pg_waldump (PostgreSQL) 18.6 (pgrust)"
    exit 0
fi
echo "stub pgrust pg_waldump must not run live" >&2
exit 1
EOF
chmod +x "$PGRUST_BIN/pg_waldump"
: > "$PGRUST_BIN/share/postgres.bki"

for tool in ip tc; do
    cat > "$NET_TOOLS/$tool" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-V" ] || [ "\${1:-}" = "--version" ]; then
    echo "$tool utility, iproute2-6.15.0"
    exit 0
fi
echo "stub $tool must not run live" >&2
exit 1
EOF
    chmod +x "$NET_TOOLS/$tool"
done
cat > "$NET_TOOLS/iptables" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "iptables v1.8.11 (nf_tables)"
    exit 0
fi
echo "stub iptables must not run live" >&2
exit 1
EOF
chmod +x "$NET_TOOLS/iptables"

OUT="$TMPROOT/out"
ERR="$TMPROOT/err"

run_expect() {
    local expected_rc=$1 label=$2
    shift 2
    set +e
    "$@" >"$OUT" 2>"$ERR"
    local rc=$?
    set -e
    if [ "$rc" -ne "$expected_rc" ]; then
        not_ok "$label (expected exit $expected_rc, got $rc)" "$(cat "$ERR")"
        return 1
    fi
    return 0
}

# --- physical_failover_drill.sh ---------------------------------------------

if run_expect 0 "physical --help" bash "$PHYSICAL" --help && grep -q -- '--tls-scram' "$OUT"; then
    ok "physical_failover_drill --help documents --tls-scram"
else
    not_ok "physical_failover_drill --help"
fi

if run_expect 0 "physical --check pgrust" bash "$PHYSICAL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor pgrust --primary-port 55602 --replica-port 55603 \
    --work-dir "$WORK" && grep -q 'promotion: GATED' "$ERR" && grep -q 'tls: disabled' "$ERR"; then
    ok "physical --check pgrust preserves default gated promotion and trust path"
else
    not_ok "physical --check pgrust" "$(cat "$ERR")"
fi

if run_expect 0 "physical --check pgrust --tls-scram" bash "$PHYSICAL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor pgrust --tls-scram --primary-port 55612 --replica-port 55613 \
    --work-dir "$WORK" && grep -q 'tls: enabled mode=self-signed-disposable auth=scram-sha-256 sslmode=verify-full' "$ERR"; then
    ok "physical --check pgrust --tls-scram reports verify-full + scram dry-run"
else
    not_ok "physical --check pgrust --tls-scram" "$(cat "$ERR")"
fi

if run_expect 0 "physical --check native --tls-scram" bash "$PHYSICAL" --check \
    --pg-bin "$PG_BIN" --replica-flavor native --tls-scram \
    --primary-port 55622 --replica-port 55623 --work-dir "$WORK" && grep -q 'promotion: would run pg_promote' "$ERR"; then
    ok "physical --check native --tls-scram keeps native reference promotion path"
else
    not_ok "physical --check native --tls-scram" "$(cat "$ERR")"
fi

if run_expect 2 "physical --tls-scram existing rejected" bash "$PHYSICAL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor pgrust --tls-scram --primary-mode existing --work-dir "$WORK" \
    && grep -q 'requires a disposable primary' "$ERR"; then
    ok "physical --tls-scram rejects existing-primary mode without connecting"
else
    not_ok "physical --tls-scram existing validation" "$(cat "$ERR")"
fi

if run_expect 2 "physical invalid flavor rejected" bash "$PHYSICAL" --check \
    --pg-bin "$PG_BIN" --replica-flavor bogus --work-dir "$WORK"; then
    ok "physical invalid --replica-flavor exits 2"
else
    not_ok "physical invalid --replica-flavor"
fi

# --- sync_replication_drill.sh ---------------------------------------------

if run_expect 0 "sync_replication --help" bash "$SYNCREP" --help \
    && grep -q -- '--check' "$OUT" && grep -q -- '--tls-scram' "$OUT" \
    && grep -q -- '--load-workers' "$OUT" && grep -q -- '--soak-seconds' "$OUT" \
    && grep -q -- '--soak-workers' "$OUT" && grep -q -- '--replica-flavor' "$OUT" \
    && grep -q -- '--cascade' "$OUT" && grep -q -- '--promotion-chain' "$OUT" \
    && grep -q -- '--cascade-port' "$OUT" \
    && grep -q 'sync_replication_drill' "$OUT"; then
    ok "sync_replication_drill --help documents options and scenarios"
else
    not_ok "sync_replication_drill --help"
fi

BEFORE_SYNC_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "sync_replication --check" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55652 --replica1-port 55653 --replica2-port 55654 \
    --work-dir "$WORK" \
    && grep -q 'sync_replication_drill: check OK' "$OUT" \
    && grep -q 'tls: disabled (localhost trust)' "$OUT" \
    && grep -q 'replica_flavor: pgrust' "$OUT" \
    && grep -q 'load: workers=4 commits_per_worker=25 total=100' "$OUT" \
    && grep -q 'soak: seconds=30 workers=4 fault_injection=pause+restart' "$OUT" \
    && grep -q 'cascade: disabled' "$OUT" \
    && grep -q 'promotion_chain: disabled' "$OUT" \
    && grep -q 'scenarios: config-validation priority-first-takeover quorum-any1-any2 remote-apply-replay-pause cancel-wait dead-standby promotion-rpo0 promoted-sync-reset tls-scram twophase-sync high-load-latency soak-sync-faults cross-flavor-standby' "$OUT"; then
    AFTER_SYNC_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_SYNC_CHECK" = "$AFTER_SYNC_CHECK" ]; then
        ok "sync_replication_drill --check validates stubs/ports/work dir and creates no temp artifacts"
    else
        not_ok "sync_replication_drill --check created temp artifacts"
    fi
else
    not_ok "sync_replication_drill --check" "$(cat "$ERR")"
fi

BEFORE_TLS_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "sync_replication --check --tls-scram" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --tls-scram --load-workers 2 --load-commits 10 \
    --primary-port 55682 --replica1-port 55683 --replica2-port 55684 \
    --work-dir "$WORK" \
    && grep -q 'tls: enabled mode=self-signed-disposable auth=scram-sha-256 sslmode=verify-full' "$OUT" \
    && grep -q 'load: workers=2 commits_per_worker=10 total=20' "$OUT" \
    && grep -q 'twophase-sync high-load-latency' "$OUT"; then
    AFTER_TLS_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_TLS_CHECK" = "$AFTER_TLS_CHECK" ]; then
        ok "sync_replication_drill --check --tls-scram reports verify-full + load plan and creates no temp artifacts"
    else
        not_ok "sync_replication_drill --check --tls-scram created temp artifacts"
    fi
else
    not_ok "sync_replication_drill --check --tls-scram" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication bad load-workers rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --load-workers 0 --work-dir "$WORK" \
    && grep -q -- '--load-workers must be between 1 and 8' "$ERR"; then
    ok "sync_replication_drill validates --load-workers"
else
    not_ok "sync_replication_drill --load-workers validation"
fi

if run_expect 2 "sync_replication bad load-commits rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --load-commits 201 --work-dir "$WORK" \
    && grep -q -- '--load-commits must be between 1 and 200' "$ERR"; then
    ok "sync_replication_drill validates --load-commits"
else
    not_ok "sync_replication_drill --load-commits validation"
fi

if run_expect 2 "sync_replication oversized load rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --load-workers 8 --load-commits 200 --work-dir "$WORK" \
    && grep -q -- '--load-workers \* --load-commits must be <= 1000' "$ERR"; then
    ok "sync_replication_drill bounds total high-load commits"
else
    not_ok "sync_replication_drill high-load total bound"
fi

if run_expect 0 "sync_replication --check --replica-flavor native" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor native --primary-port 55692 --replica1-port 55693 --replica2-port 55694 \
    --work-dir "$WORK" \
    && grep -q 'replica_flavor: native (stub-tool (PostgreSQL) 18.7)' "$OUT"; then
    ok "sync_replication_drill --check --replica-flavor native resolves official PG18 standby binary"
else
    not_ok "sync_replication_drill --check --replica-flavor native" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication bad replica-flavor rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor bogus --work-dir "$WORK" \
    && grep -q -- '--replica-flavor must be pgrust or native' "$ERR"; then
    ok "sync_replication_drill validates --replica-flavor"
else
    not_ok "sync_replication_drill --replica-flavor validation"
fi

if run_expect 0 "sync_replication --check --soak-seconds 0" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --soak-seconds 0 --work-dir "$WORK" \
    && grep -q 'soak: disabled' "$OUT"; then
    ok "sync_replication_drill --soak-seconds 0 disables soak in --check"
else
    not_ok "sync_replication_drill --soak-seconds 0" "$(cat "$ERR")"
fi

if run_expect 0 "sync_replication --check soak+tls+native plan" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --replica-flavor native --tls-scram --soak-seconds 10 --soak-workers 3 \
    --primary-port 55702 --replica1-port 55703 --replica2-port 55704 \
    --work-dir "$WORK" \
    && grep -q 'soak: seconds=10 workers=3 fault_injection=pause+restart' "$OUT" \
    && grep -q 'tls: enabled mode=self-signed-disposable auth=scram-sha-256 sslmode=verify-full' "$OUT"; then
    ok "sync_replication_drill --check reports native+TLS+soak plan"
else
    not_ok "sync_replication_drill --check soak+tls+native plan" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication bad soak-seconds rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --soak-seconds 3 --work-dir "$WORK" \
    && grep -q -- '--soak-seconds must be 0 (disabled) or between 5 and 120' "$ERR"; then
    ok "sync_replication_drill validates --soak-seconds lower bound"
else
    not_ok "sync_replication_drill --soak-seconds lower-bound validation"
fi

if run_expect 2 "sync_replication oversized soak-seconds rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --soak-seconds 121 --work-dir "$WORK" \
    && grep -q -- '--soak-seconds must be 0 (disabled) or between 5 and 120' "$ERR"; then
    ok "sync_replication_drill validates --soak-seconds upper bound"
else
    not_ok "sync_replication_drill --soak-seconds upper-bound validation"
fi

if run_expect 0 "sync_replication --check --cascade --promotion-chain" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --cascade --promotion-chain --cascade-port 55715 \
    --primary-port 55712 --replica1-port 55713 --replica2-port 55714 \
    --work-dir "$WORK" \
    && grep -q 'ports: primary=55712 replica1=55713 replica2=55714 cascade=55715' "$OUT" \
    && grep -q 'cascade: enabled port=55715 cascading_standby=async-only' "$OUT" \
    && grep -q 'promotion_chain: enabled rebuilt_from_promoted_timeline_2_to_3 port=55715' "$OUT" \
    && grep -q 'cross-flavor-standby cascade-sync promotion-chain' "$OUT"; then
    ok "sync_replication_drill --check plans cascade + promotion chain (no server)"
else
    not_ok "sync_replication_drill --check cascade + promotion chain" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication cascade port 5432 rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --cascade --cascade-port 5432 --work-dir "$WORK" \
    && grep -q 'cascade port 5432 is reserved' "$ERR"; then
    ok "sync_replication_drill refuses cascade port 5432"
else
    not_ok "sync_replication_drill cascade port 5432 rejection"
fi

if run_expect 2 "sync_replication duplicate cascade port rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --cascade --primary-port 55722 --replica1-port 55723 --replica2-port 55724 --cascade-port 55722 \
    --work-dir "$WORK" \
    && grep -q 'cascade port must be distinct' "$ERR"; then
    ok "sync_replication_drill rejects duplicate cascade port when enabled"
else
    not_ok "sync_replication_drill duplicate cascade port rejection"
fi

if run_expect 2 "sync_replication bad cascade port rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --promotion-chain --cascade-port 1023 --work-dir "$WORK" \
    && grep -q "cascade port '1023' must be an integer in 1024..65535" "$ERR"; then
    ok "sync_replication_drill validates cascade port format"
else
    not_ok "sync_replication_drill cascade port format validation"
fi

if run_expect 2 "sync_replication bad soak-workers rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --soak-workers 0 --work-dir "$WORK" \
    && grep -q -- '--soak-workers must be between 1 and 8' "$ERR"; then
    ok "sync_replication_drill validates --soak-workers"
else
    not_ok "sync_replication_drill --soak-workers validation"
fi

if run_expect 2 "sync_replication 5432 rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 5432 --work-dir "$WORK" \
    && grep -q '5432 is reserved' "$ERR"; then
    ok "sync_replication_drill refuses port 5432"
else
    not_ok "sync_replication_drill 5432 rejection"
fi

if run_expect 2 "sync_replication duplicate ports rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55662 --replica1-port 55662 --replica2-port 55664 --work-dir "$WORK" \
    && grep -q 'must be distinct' "$ERR"; then
    ok "sync_replication_drill rejects duplicate ports"
else
    not_ok "sync_replication_drill duplicate port rejection"
fi

if run_expect 2 "sync_replication missing work dir rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55672 --replica1-port 55673 --replica2-port 55674 \
    --work-dir "$WORK/does-not-exist"; then
    ok "sync_replication_drill validates --work-dir"
else
    not_ok "sync_replication_drill work-dir validation"
fi

if run_expect 2 "sync_replication missing pgrust rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$TMPROOT/no-such-pgrust" \
    --pgrust-share-dir "$PGRUST_BIN/share" --work-dir "$WORK"; then
    ok "sync_replication_drill refuses missing pgrust binaries"
else
    not_ok "sync_replication_drill pgrust binary validation"
fi

if grep -q -- '--partition-proxy' <<< "$(bash "$SYNCREP" --help)" \
    && grep -q -- '--proxy-delay-ms' <<< "$(bash "$SYNCREP" --help)" \
    && grep -q -- '--proxy-commits' <<< "$(bash "$SYNCREP" --help)" \
    && grep -q -- '--cert-rotation' <<< "$(bash "$SYNCREP" --help)"; then
    ok "sync_replication_drill --help documents --partition-proxy/--proxy-* and --cert-rotation"
else
    not_ok "sync_replication_drill --help new options"
fi

if run_expect 0 "sync_replication --check --partition-proxy" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-port 55731 --proxy-delay-ms 30 --proxy-commits 5 \
    --cascade --cascade-port 55735 \
    --primary-port 55732 --replica1-port 55733 --replica2-port 55734 \
    --work-dir "$WORK" \
    && grep -q 'partition_proxy: enabled port=55731 delay_ms=30 commits=5 transport=perl-core-tcp' "$OUT" \
    && grep -q 'cert_rotation: disabled' "$OUT" \
    && grep -q 'cross-flavor-standby partition-proxy cascade-sync' "$OUT"; then
    ok "sync_replication_drill --check plans partition proxy (no server)"
else
    not_ok "sync_replication_drill --check --partition-proxy" "$(cat "$ERR")"
fi

if run_expect 0 "sync_replication --check --tls-scram --cert-rotation" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --tls-scram --cert-rotation --work-dir "$WORK" \
    && grep -q 'cert_rotation: enabled ca_leaf_rotation=reload scram_password_passfile_rotation=reload' "$OUT" \
    && grep -q 'cross-flavor-standby tls-cert-rotation' "$OUT"; then
    ok "sync_replication_drill --check plans --tls-scram --cert-rotation"
else
    not_ok "sync_replication_drill --check --cert-rotation" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication cert-rotation requires tls" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --cert-rotation --work-dir "$WORK" \
    && grep -q -- '--cert-rotation requires --tls-scram' "$ERR"; then
    ok "sync_replication_drill rejects --cert-rotation without --tls-scram"
else
    not_ok "sync_replication_drill --cert-rotation gating"
fi

if run_expect 2 "sync_replication bad proxy delay rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-delay-ms 501 --work-dir "$WORK" \
    && grep -q -- '--proxy-delay-ms must be between 0 and 500' "$ERR"; then
    ok "sync_replication_drill validates --proxy-delay-ms"
else
    not_ok "sync_replication_drill --proxy-delay-ms validation"
fi

if run_expect 2 "sync_replication bad proxy commits rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-commits 0 --work-dir "$WORK" \
    && grep -q -- '--proxy-commits must be between 1 and 200' "$ERR"; then
    ok "sync_replication_drill validates --proxy-commits"
else
    not_ok "sync_replication_drill --proxy-commits validation"
fi

if run_expect 2 "sync_replication proxy port 5432 rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-port 5432 --work-dir "$WORK" \
    && grep -q 'proxy port 5432 is reserved' "$ERR"; then
    ok "sync_replication_drill refuses proxy port 5432"
else
    not_ok "sync_replication_drill proxy port 5432 rejection"
fi

if run_expect 2 "sync_replication duplicate proxy port rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-port 55743 --primary-port 55742 --replica1-port 55743 --replica2-port 55744 \
    --work-dir "$WORK" \
    && grep -q 'proxy port must be distinct' "$ERR"; then
    ok "sync_replication_drill rejects duplicate proxy port"
else
    not_ok "sync_replication_drill duplicate proxy port rejection"
fi

if run_expect 2 "sync_replication proxy/cascade port collision rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --proxy-port 55755 --cascade --cascade-port 55755 \
    --primary-port 55752 --replica1-port 55753 --replica2-port 55754 \
    --work-dir "$WORK" \
    && grep -q 'proxy port must be distinct from cascade port' "$ERR"; then
    ok "sync_replication_drill rejects proxy/cascade port collision"
else
    not_ok "sync_replication_drill proxy/cascade collision rejection"
fi

if grep -q -- '--partition-failover' <<< "$(bash "$SYNCREP" --help)" \
    && grep -q -- '--failover-fence-policy' <<< "$(bash "$SYNCREP" --help)"; then
    ok "sync_replication_drill --help documents --partition-failover/--failover-fence-policy"
else
    not_ok "sync_replication_drill --help partition failover options"
fi

if run_expect 0 "sync_replication --check --partition-proxy --partition-failover" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --partition-failover --proxy-port 55761 --proxy-delay-ms 20 --proxy-commits 5 \
    --primary-port 55762 --replica1-port 55763 --replica2-port 55764 \
    --work-dir "$WORK" \
    && grep -q 'partition_failover: enabled fence_policy=unfenced requires_partition_proxy=1 rebuild_sync_rejoin=1 second_promotion_timeline=3' "$OUT" \
    && grep -q 'cross-flavor-standby partition-proxy partition-failover' "$OUT"; then
    ok "sync_replication_drill --check plans partition failover scenario (no server)"
else
    not_ok "sync_replication_drill --check --partition-proxy --partition-failover" "$(cat "$ERR")"
fi

if run_expect 0 "sync_replication --check --failover-fence-policy stop" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --partition-failover --failover-fence-policy stop \
    --work-dir "$WORK" \
    && grep -q 'partition_failover: enabled fence_policy=stop' "$OUT"; then
    ok "sync_replication_drill --check plans failover fence policy stop"
else
    not_ok "sync_replication_drill --check --failover-fence-policy stop" "$(cat "$ERR")"
fi

if run_expect 2 "sync_replication partition-failover requires proxy" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-failover --work-dir "$WORK" \
    && grep -q -- '--partition-failover requires --partition-proxy' "$ERR"; then
    ok "sync_replication_drill rejects --partition-failover without --partition-proxy"
else
    not_ok "sync_replication_drill partition-failover gating"
fi

if run_expect 2 "sync_replication bad failover fence policy rejected" bash "$SYNCREP" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --partition-proxy --partition-failover --failover-fence-policy bogus \
    --work-dir "$WORK" \
    && grep -q -- '--failover-fence-policy must be unfenced or stop' "$ERR"; then
    ok "sync_replication_drill validates --failover-fence-policy"
else
    not_ok "sync_replication_drill --failover-fence-policy validation"
fi

if run_expect 0 "partition proxy syntax check" perl -c "$PROXY_SCRIPT"; then
    ok "tcp_partition_proxy.pl compiles under perl"
else
    not_ok "tcp_partition_proxy.pl syntax"
fi

# Functional proxy forwarding smoke test (echo target + delay; no server).
if command -v perl >/dev/null 2>&1; then
    ECHO_PORT_FILE="$TMPROOT/echo.port"
    ECHO_LOG="$TMPROOT/echo.log"
    PROXY_TEST_PORT=$(perl -MIO::Socket::INET -e '
        my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Proto => "tcp", Listen => 1, ReuseAddr => 1) or die $!;
        print $s->sockport;') || PROXY_TEST_PORT=""
    perl -MIO::Socket::INET -e '
        my $arg = shift;
        my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Proto => "tcp", Listen => 5, ReuseAddr => 1) or die $!;
        open(my $f, ">", $arg) or die $!; print $f $s->sockport; close $f;
        $SIG{CHLD} = "IGNORE";
        while (my $c = $s->accept()) { my $l = <$c>; print $c "echo:$l" if defined $l; close $c; }' "$ECHO_PORT_FILE" >"$ECHO_LOG" 2>&1 &
    ECHO_PID=$!
    echo_i=0
    while [ ! -s "$ECHO_PORT_FILE" ] && [ "$echo_i" -lt 100 ]; do sleep 0.05; echo_i=$((echo_i + 1)); done
    TARGET_PORT=$(cat "$ECHO_PORT_FILE" 2>/dev/null || true)
    PROXY_TEST_LOG="$TMPROOT/proxy-test.log"
    PROXY_TEST_READY="$TMPROOT/proxy-test.ready"
    if [ -n "$TARGET_PORT" ] && [ -n "$PROXY_TEST_PORT" ]; then
        perl "$PROXY_SCRIPT" --listen-port "$PROXY_TEST_PORT" --target-port "$TARGET_PORT" \
            --delay-ms 25 --log "$PROXY_TEST_LOG" --ready-file "$PROXY_TEST_READY" >"$TMPROOT/proxy-test.err" 2>&1 &
        PROXY_TEST_PID=$!
        proxy_i=0
        while [ ! -s "$PROXY_TEST_READY" ] && [ "$proxy_i" -lt 100 ]; do sleep 0.05; proxy_i=$((proxy_i + 1)); done
        PROXY_ECHO=$(perl -MIO::Socket::INET -e '
            my ($port, $msg) = @ARGV;
            my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $port, Proto => "tcp", Timeout => 5) or die $!;
            print $s "$msg\n"; my $r = <$s>; print $r if defined $r;' "$PROXY_TEST_PORT" "ping" 2>/dev/null || true)
        if [ "$PROXY_ECHO" = "echo:ping" ] \
            && grep -q 'event=listening' "$PROXY_TEST_LOG" \
            && grep -q 'event=accept' "$PROXY_TEST_LOG" \
            && grep -q 'event=close' "$PROXY_TEST_LOG"; then
            ok "tcp_partition_proxy.pl forwards traffic with delay and logs accept/close events"
        else
            not_ok "tcp_partition_proxy.pl forwarding" "out='$PROXY_ECHO' log=$(cat "$PROXY_TEST_LOG" 2>/dev/null || true) err=$(cat "$TMPROOT/proxy-test.err" 2>/dev/null || true)"
        fi
        kill "$PROXY_TEST_PID" 2>/dev/null || true
        wait "$PROXY_TEST_PID" 2>/dev/null || true
    else
        not_ok "tcp_partition_proxy.pl forwarding setup" "target='$TARGET_PORT' proxy='$PROXY_TEST_PORT'"
    fi
    kill "$ECHO_PID" 2>/dev/null || true
    wait "$ECHO_PID" 2>/dev/null || true
else
    not_ok "tcp_partition_proxy.pl forwarding smoke test requires perl"
fi

# --- ha_quorum_drill.sh ----------------------------------------------------

if run_expect 0 "ha_quorum --help" bash "$HAQUORUM" --help \
    && grep -q -- '--experimental-ha-quorum' "$OUT" \
    && grep -q -- '--check' "$OUT" \
    && grep -q -- '--report' "$OUT" \
    && grep -q -- '--standby-port' "$OUT" \
    && grep -q -- '--witness1-port' "$OUT" \
    && grep -q 'NOT production HA/fencing/quorum/consensus' "$OUT"; then
    ok "ha_quorum_drill --help documents experimental gate, quorum simulation and report options"
else
    not_ok "ha_quorum_drill --help"
fi

if run_expect 0 "quorum witness syntax check" perl -c "$WITNESS"; then
    ok "quorum_witness.pl compiles under perl"
else
    not_ok "quorum_witness.pl syntax"
fi

if command -v perl >/dev/null 2>&1; then
    WSTATE="$TMPROOT/witness-state.txt"
    WLOG="$TMPROOT/witness.log"
    WREADY="$TMPROOT/witness.ready"
    WPORT=$(perl -MIO::Socket::INET -e '
        my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Proto => "tcp", Listen => 1, ReuseAddr => 1) or die $!;
        print $s->sockport;') || WPORT=""
    witness_req() {
        perl -MIO::Socket::INET -e '
            my ($port, $req) = @ARGV;
            my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $port, Proto => "tcp", Timeout => 3) or die $!;
            print $s "$req\n";
            my $r = <$s>; chomp $r if defined $r; print "$r\n";' "$1" "$2" 2>/dev/null || true
    }
    if [ -n "$WPORT" ]; then
        rm -f "$WSTATE" "$WLOG" "$WREADY"
        perl "$WITNESS" --listen-port "$WPORT" --state-file "$WSTATE" \
            --log "$WLOG" --ready-file "$WREADY" >"$TMPROOT/witness-stderr.log" 2>&1 &
        WPID=$!
        wi=0
        while [ ! -s "$WREADY" ] && [ "$wi" -lt 100 ]; do sleep 0.05; wi=$((wi + 1)); done
        WR1=$(witness_req "$WPORT" "VOTE 1 primary 5000")
        WR2=$(witness_req "$WPORT" "VOTE 1 standby 5000")
        WR3=$(witness_req "$WPORT" "VOTE 2 standby 5000")
        WR4=$(witness_req "$WPORT" "VOTE 1 standby 5000")
        kill -TERM "$WPID" 2>/dev/null || true
        wait "$WPID" 2>/dev/null || true
        rm -f "$WREADY"
        perl "$WITNESS" --listen-port "$WPORT" --state-file "$WSTATE" \
            --log "$WLOG" --ready-file "$WREADY" >>"$TMPROOT/witness-stderr.log" 2>&1 &
        WPID=$!
        wi=0
        while [ ! -s "$WREADY" ] && [ "$wi" -lt 100 ]; do sleep 0.05; wi=$((wi + 1)); done
        WR5=$(witness_req "$WPORT" "VOTE 1 primary 5000")
        WR6=$(witness_req "$WPORT" "STATUS")
        kill -TERM "$WPID" 2>/dev/null || true
        wait "$WPID" 2>/dev/null || true
        if grep -q 'GRANTED term=1 candidate=primary renewal=0' <<< "$WR1" \
            && grep -q 'REFUSED code=STALE_EPOCH' <<< "$WR2" \
            && grep -q 'GRANTED term=2 candidate=standby renewal=0' <<< "$WR3" \
            && grep -q 'REFUSED code=STALE_EPOCH' <<< "$WR4" \
            && grep -q 'REFUSED code=STALE_EPOCH' <<< "$WR5" \
            && grep -q 'term=2 holder=standby' <<< "$WR6"; then
            ok "quorum_witness.pl grants monotonic terms, rejects stale/different-holder votes, persists state across restart"
        else
            not_ok "quorum_witness.pl vote/stale/restart smoke test" "r1='$WR1' r2='$WR2' r3='$WR3' r4='$WR4' r5='$WR5' r6='$WR6'"
        fi
    else
        not_ok "quorum_witness.pl smoke test setup" "no free port"
    fi
else
    not_ok "quorum_witness.pl smoke test requires perl"
fi

BEFORE_HAQ_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "ha_quorum --check" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55632 --standby-port 55633 --proxy-port 55634 \
    --witness1-port 55635 --witness2-port 55636 --witness3-port 55637 \
    --work-dir "$WORK" \
    && grep -q 'ha_quorum_drill: check OK' "$OUT" \
    && grep -q 'ports: primary=55632 standby=55633 proxy=55634 witness1=55635 witness2=55636 witness3=55637' "$OUT" \
    && grep -q 'quorum: voters=3 majority=2 lease_initial_epoch=1 lease_new_epoch=2' "$OUT" \
    && grep -q 'fence: policy=manual-sigstop before_promotion=1 automatic_fencing=0' "$OUT" \
    && grep -q 'experimental_ha_quorum=0 (live requires --experimental-ha-quorum)' "$OUT" \
    && grep -q 'minority-quorum-refusal stale-epoch-refusal fenced-promotion-tli-bump rebuild-rejoin-sync' "$OUT"; then
    AFTER_HAQ_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HAQ_CHECK" = "$AFTER_HAQ_CHECK" ]; then
        ok "ha_quorum_drill --check validates stubs/ports/work dir and creates no temp artifacts"
    else
        not_ok "ha_quorum_drill --check created temp artifacts"
    fi
else
    not_ok "ha_quorum_drill --check" "$(cat "$ERR")"
fi

if run_expect 0 "ha_quorum --check --experimental-ha-quorum" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --experimental-ha-quorum --work-dir "$WORK" \
    && grep -q 'experimental_ha_quorum=1 (live simulation enabled; production_supported=false)' "$OUT"; then
    ok "ha_quorum_drill --check reports experimental gate enabled with production_supported=false"
else
    not_ok "ha_quorum_drill --check --experimental-ha-quorum" "$(cat "$ERR")"
fi

BEFORE_HAQ_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 3 "ha_quorum default gate" bash "$HAQUORUM" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" && grep -q 'GATED' "$ERR"; then
    AFTER_HAQ_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HAQ_GATE" = "$AFTER_HAQ_GATE" ]; then
        ok "ha_quorum_drill live run without --experimental-ha-quorum exits 3 and creates no temp dirs"
    else
        not_ok "ha_quorum_drill gated run created temp artifacts"
    fi
else
    not_ok "ha_quorum_drill default gate"
fi

if run_expect 2 "ha_quorum witness port 5432 rejected" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --witness2-port 5432 --work-dir "$WORK" \
    && grep -q 'witness2 port 5432 is refused' "$ERR"; then
    ok "ha_quorum_drill refuses witness port 5432"
else
    not_ok "ha_quorum_drill witness port 5432 rejection"
fi

if run_expect 2 "ha_quorum duplicate ports rejected" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --standby-port 55643 --witness1-port 55643 --work-dir "$WORK" \
    && grep -q 'must all be distinct' "$ERR"; then
    ok "ha_quorum_drill rejects duplicate standby/witness ports"
else
    not_ok "ha_quorum_drill duplicate port rejection"
fi

if run_expect 2 "ha_quorum bad witness port rejected" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --witness3-port 1023 --work-dir "$WORK" \
    && grep -q "invalid witness3 port '1023'" "$ERR"; then
    ok "ha_quorum_drill validates witness port format/range"
else
    not_ok "ha_quorum_drill witness port format validation"
fi

if run_expect 2 "ha_quorum bad timeout rejected" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --timeout 601 --work-dir "$WORK" \
    && grep -q -- '--timeout must be between 1 and 600' "$ERR"; then
    ok "ha_quorum_drill validates --timeout bounds"
else
    not_ok "ha_quorum_drill --timeout validation"
fi

if run_expect 0 "ha_quorum help w220 fencing slas" bash "$HAQUORUM" --help \
    && grep -q -- '--fencing-command CMD' "$OUT" \
    && grep -q -- '--fencing-timeout S' "$OUT" \
    && grep -q 'PGRUST_FENCE_NODE' "$OUT" \
    && grep -q 'PGRUST_FENCE_EPOCH' "$OUT" \
    && grep -q 'PGRUST_FENCE_TARGET' "$OUT" \
    && grep -q 'FENCE_UNCONFIRMED' "$OUT" \
    && grep -q -- '--sla-rto-ms N' "$OUT" \
    && grep -q -- '--sla-rpo-rows N' "$OUT" \
    && grep -q -- '--enforce-sla' "$OUT" \
    && grep -q 'not a production SLA' "$OUT" \
    && grep -q 'Not STONITH proof' "$OUT"; then
    ok "ha_quorum_drill --help documents external fencing hook contract and SLA options"
else
    not_ok "ha_quorum_drill --help w220 fencing/SLA" "$(cat "$ERR")"
fi

if run_expect 0 "ha_quorum --check w220 defaults" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" \
    && grep -q 'fence: policy=manual-sigstop before_promotion=1 automatic_fencing=0 provider=manual_sigstop command_configured=false timeout_s=10' "$OUT" \
    && grep -q 'failure_detector: bounded_probe=true manual_fence=true sla_report_only_by_default=true' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=0 rto_ms=unset rpo_rows=unset production_sla_claim=false' "$OUT" \
    && grep -q 'negative-fence-unconfirmed-refusal' "$OUT"; then
    ok "ha_quorum_drill --check reports W220 manual fence defaults, report-only SLA defaults and negative fence scenario"
else
    not_ok "ha_quorum_drill --check w220 defaults" "$(cat "$ERR")"
fi

if run_expect 0 "ha_quorum --check external fence redacted" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command "echo SUPER_SECRET_TOKEN=abc123" --fencing-timeout 7 \
    --sla-rto-ms 9000 --sla-rpo-rows 0 --enforce-sla --work-dir "$WORK" \
    && grep -q 'fence: policy=external-command before_promotion=1 automatic_fencing=0 provider=external_command command_configured=true timeout_s=7 scope=operator_supplied_external_command' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=1 rto_ms=9000 rpo_rows=0 production_sla_claim=false' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$ERR"; then
    ok "ha_quorum_drill --check external fencing hook records provider/timeout without echoing raw command or secret"
else
    not_ok "ha_quorum_drill --check external fence redacted" "$(cat "$ERR")"
fi

if run_expect 2 "ha_quorum fencing timeout low" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 0 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_quorum fencing timeout high" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 121 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_quorum empty fencing command" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command '   ' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must not be empty or whitespace' "$ERR" \
    && run_expect 2 "ha_quorum multiline fencing command" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command $'echo one\necho two' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must be a single-line command' "$ERR"; then
    ok "ha_quorum_drill validates --fencing-timeout bounds and rejects empty/multiline --fencing-command"
else
    not_ok "ha_quorum_drill fencing option validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_quorum sla rto low" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rto-ms 0 --work-dir "$WORK" \
    && grep -q -- '--sla-rto-ms must be between 1 and 600000' "$ERR" \
    && run_expect 2 "ha_quorum sla rpo negative" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rpo-rows -1 --work-dir "$WORK" \
    && grep -q -- '--sla-rpo-rows must be a non-negative integer' "$ERR" \
    && run_expect 2 "ha_quorum enforce sla without limits" bash "$HAQUORUM" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --enforce-sla --work-dir "$WORK" \
    && grep -q -- '--enforce-sla requires --sla-rto-ms and/or --sla-rpo-rows' "$ERR"; then
    ok "ha_quorum_drill validates SLA bounds and requires a threshold with --enforce-sla"
else
    not_ok "ha_quorum_drill SLA option validation" "$(cat "$ERR")"
fi

if grep -q 'fencing_provider' "$HAQUORUM" \
    && grep -q 'fencing_command_configured' "$HAQUORUM" \
    && grep -q 'PGRUST_FENCE_NODE=' "$HAQUORUM" \
    && grep -q 'PGRUST_FENCE_EPOCH=' "$HAQUORUM" \
    && grep -q 'PGRUST_FENCE_TARGET=' "$HAQUORUM" \
    && grep -q 'redact_and_bound_fence_output' "$HAQUORUM" \
    && grep -q 'FENCE_UNCONFIRMED' "$HAQUORUM" \
    && grep -q 'run_external_fence_command' "$HAQUORUM" \
    && grep -q 'negative_fence_unconfirmed_refusal' "$HAQUORUM" \
    && grep -q 'rto_ms' "$HAQUORUM" \
    && grep -q 'rpo_rows_lost' "$HAQUORUM" \
    && grep -q 'fencing_command_configured' "$HMC_REPORT_PY" \
    && grep -q 'HA quorum' "$HMC_REPORT_PY" \
    && grep -q 'rpo_rows_lost' "$HMC_REPORT_PY"; then
    ok "ha_quorum_drill and validator implement W220 external fencing hook, redaction, negative refusal, RTO/RPO and SLA markers"
else
    not_ok "ha_quorum_drill w220 fencing/SLA implementation markers"
fi

if run_expect 3 "ha_quorum w220 gated external fence default gate" bash "$HAQUORUM" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command 'true' --sla-rto-ms 1000 --work-dir "$WORK" \
    && grep -q 'GATED' "$ERR"; then
    ok "ha_quorum_drill with external fencing/SLA options still exits 3 gated without --experimental-ha-quorum"
else
    not_ok "ha_quorum_drill w220 gated default" "$(cat "$ERR")"
fi

# --- ha_auto_failover_drill.sh ---------------------------------------------

if run_expect 0 "ha_auto_failover --help" bash "$HA_AUTO_FAILOVER" --help \
    && grep -q -- '--experimental-ha-auto-failover' "$OUT" \
    && grep -q -- '--lease-ms' "$OUT" \
    && grep -q -- '--renew-ms' "$OUT" \
    && grep -q -- '--failure-timeout-ms' "$OUT" \
    && grep -q -- '--check' "$OUT" \
    && grep -q 'STABLE -> SUSPECT -> FENCING' "$OUT" \
    && grep -q 'fencing_kind=local_process_stop' "$OUT" \
    && grep -q 'NOT production HA/failure-detector/consensus/STONITH' "$OUT"; then
    ok "ha_auto_failover_drill --help documents gate, state machine, fencing scope and bounded options"
else
    not_ok "ha_auto_failover_drill --help"
fi

BEFORE_HAAF_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "ha_auto_failover --check" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55662 --standby-port 55663 --proxy-port 55664 \
    --witness1-port 55665 --witness2-port 55666 --witness3-port 55667 \
    --work-dir "$WORK" \
    && grep -q 'ha_auto_failover_drill: check OK' "$OUT" \
    && grep -q 'ports: primary=55662 standby=55663 proxy=55664 witness1=55665 witness2=55666 witness3=55667' "$OUT" \
    && grep -q 'state-machine: states=STABLE,SUSPECT,FENCING,PROMOTING,REJOIN terminal_refusal=REFUSED' "$OUT" \
    && grep -q 'lease_ms=3000 renew_ms=300' "$OUT" \
    && grep -q 'fence: policy=automatic-local-process-stop kind=local_process_stop before_promotion=1 stonith=0 production_fencing=0' "$OUT" \
    && grep -q 'experimental_ha_auto_failover=0 (live requires --experimental-ha-auto-failover)' "$OUT"; then
    AFTER_HAAF_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HAAF_CHECK" = "$AFTER_HAAF_CHECK" ]; then
        ok "ha_auto_failover_drill --check validates stubs/ports/state machine and creates no temp artifacts"
    else
        not_ok "ha_auto_failover_drill --check created temp artifacts"
    fi
else
    not_ok "ha_auto_failover_drill --check" "$(cat "$ERR")"
fi

if run_expect 0 "ha_auto_failover --check --experimental" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --experimental-ha-auto-failover --lease-ms 4000 --renew-ms 250 \
    --failure-timeout-ms 500 --work-dir "$WORK" \
    && grep -q 'experimental_ha_auto_failover=1 (live drill enabled; production_supported=false; automatic_failover=true; automatic_fencing=true; fencing_kind=local_process_stop)' "$OUT" \
    && grep -q 'lease_ms=4000 renew_ms=250' "$OUT" \
    && grep -q 'bounded_failure_timeout_ms=500' "$OUT"; then
    ok "ha_auto_failover_drill --check reports experimental gate + bounded local-process-stop flags only"
else
    not_ok "ha_auto_failover_drill --check --experimental-ha-auto-failover" "$(cat "$ERR")"
fi

BEFORE_HAAF_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 3 "ha_auto_failover default gate" bash "$HA_AUTO_FAILOVER" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" && grep -q 'GATED' "$ERR"; then
    AFTER_HAAF_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HAAF_GATE" = "$AFTER_HAAF_GATE" ]; then
        ok "ha_auto_failover_drill live run without --experimental-ha-auto-failover exits 3 and creates no temp dirs"
    else
        not_ok "ha_auto_failover_drill gated run created temp artifacts"
    fi
else
    not_ok "ha_auto_failover_drill default gate"
fi

if run_expect 2 "ha_auto_failover 5432 rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --witness3-port 5432 --work-dir "$WORK" \
    && grep -q 'witness3 port 5432 is refused' "$ERR"; then
    ok "ha_auto_failover_drill refuses reserved port 5432"
else
    not_ok "ha_auto_failover_drill 5432 rejection"
fi

if run_expect 2 "ha_auto_failover duplicate ports rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --primary-port 55672 --standby-port 55672 --work-dir "$WORK" \
    && grep -q 'must all be distinct' "$ERR"; then
    ok "ha_auto_failover_drill rejects duplicate primary/standby ports"
else
    not_ok "ha_auto_failover_drill duplicate port rejection"
fi

if run_expect 2 "ha_auto_failover bad lease-ms rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --lease-ms 100 --work-dir "$WORK" \
    && grep -q -- '--lease-ms must be between 500 and 60000' "$ERR"; then
    ok "ha_auto_failover_drill validates --lease-ms bounds"
else
    not_ok "ha_auto_failover_drill --lease-ms validation"
fi

if run_expect 2 "ha_auto_failover bad renew-ms rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --renew-ms 10 --work-dir "$WORK" \
    && grep -q -- '--renew-ms must be between 50 and 10000' "$ERR"; then
    ok "ha_auto_failover_drill validates --renew-ms bounds"
else
    not_ok "ha_auto_failover_drill --renew-ms validation"
fi

if run_expect 2 "ha_auto_failover bad failure-timeout rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --failure-timeout-ms 1 --work-dir "$WORK" \
    && grep -q -- '--failure-timeout-ms must be between 100 and 30000' "$ERR"; then
    ok "ha_auto_failover_drill validates --failure-timeout-ms bounds"
else
    not_ok "ha_auto_failover_drill --failure-timeout-ms validation"
fi

if run_expect 2 "ha_auto_failover renew > lease rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --lease-ms 500 --renew-ms 1000 --work-dir "$WORK" \
    && grep -q -- '--renew-ms (1000) must be <= --lease-ms (500)' "$ERR"; then
    ok "ha_auto_failover_drill rejects renew interval greater than lease TTL"
else
    not_ok "ha_auto_failover_drill renew/lease relation validation"
fi

if run_expect 2 "ha_auto_failover missing pgrust binary rejected" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$TMPROOT/no-such-pgrust-bin" --work-dir "$WORK" \
    && grep -q 'pgrust postgres binary not found or not executable' "$ERR"; then
    ok "ha_auto_failover_drill refuses missing pgrust artifact binaries"
else
    not_ok "ha_auto_failover_drill missing pgrust binary validation"
fi

if run_expect 0 "ha_auto_failover help w220 fencing slas" bash "$HA_AUTO_FAILOVER" --help \
    && grep -q -- '--fencing-command CMD' "$OUT" \
    && grep -q -- '--fencing-timeout S' "$OUT" \
    && grep -q 'PGRUST_FENCE_NODE' "$OUT" \
    && grep -q 'PGRUST_FENCE_EPOCH' "$OUT" \
    && grep -q 'PGRUST_FENCE_TARGET' "$OUT" \
    && grep -q 'FENCE_UNCONFIRMED' "$OUT" \
    && grep -q -- '--sla-rto-ms N' "$OUT" \
    && grep -q -- '--sla-rpo-rows N' "$OUT" \
    && grep -q -- '--enforce-sla' "$OUT" \
    && grep -q 'not a production SLA' "$OUT" \
    && grep -q 'Not STONITH proof' "$OUT"; then
    ok "ha_auto_failover_drill --help documents external fencing hook contract and SLA options"
else
    not_ok "ha_auto_failover_drill --help w220 fencing/SLA" "$(cat "$ERR")"
fi

if run_expect 0 "ha_auto_failover --check w220 defaults" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" \
    && grep -q 'fence: policy=automatic-local-process-stop kind=local_process_stop before_promotion=1 stonith=0 production_fencing=0 provider=local_process_stop command_configured=false timeout_s=10' "$OUT" \
    && grep -q 'failure_detector: bounded_probe=true failure_timeout_ms=1000 sla_report_only_by_default=true' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=0 rto_ms=unset rpo_rows=unset production_sla_claim=false' "$OUT"; then
    ok "ha_auto_failover_drill --check reports W220 local process-stop provider defaults and report-only SLA defaults"
else
    not_ok "ha_auto_failover_drill --check w220 defaults" "$(cat "$ERR")"
fi

if run_expect 0 "ha_auto_failover --check external fence redacted" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command "echo SUPER_SECRET_TOKEN=abc123" --fencing-timeout 7 \
    --sla-rto-ms 9000 --sla-rpo-rows 0 --enforce-sla --work-dir "$WORK" \
    && grep -q 'fence: policy=automatic-external-command kind=external_command provider=external_command command_configured=true timeout_s=7 scope=operator_supplied_external_command before_promotion=1 stonith=0 production_fencing=0' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=1 rto_ms=9000 rpo_rows=0 production_sla_claim=false' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$ERR"; then
    ok "ha_auto_failover_drill --check external fencing hook records provider/timeout without echoing raw command or secret"
else
    not_ok "ha_auto_failover_drill --check external fence redacted" "$(cat "$ERR")"
fi

if run_expect 2 "ha_auto_failover fencing timeout low" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 0 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_auto_failover fencing timeout high" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 121 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_auto_failover empty fencing command" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command '   ' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must not be empty or whitespace' "$ERR" \
    && run_expect 2 "ha_auto_failover multiline fencing command" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command $'echo one\necho two' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must be a single-line command' "$ERR"; then
    ok "ha_auto_failover_drill validates --fencing-timeout bounds and rejects empty/multiline --fencing-command"
else
    not_ok "ha_auto_failover_drill fencing option validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_auto_failover sla rto low" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rto-ms 0 --work-dir "$WORK" \
    && grep -q -- '--sla-rto-ms must be between 1 and 600000' "$ERR" \
    && run_expect 2 "ha_auto_failover sla rpo negative" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rpo-rows -1 --work-dir "$WORK" \
    && grep -q -- '--sla-rpo-rows must be a non-negative integer' "$ERR" \
    && run_expect 2 "ha_auto_failover enforce sla without limits" bash "$HA_AUTO_FAILOVER" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --enforce-sla --work-dir "$WORK" \
    && grep -q -- '--enforce-sla requires --sla-rto-ms and/or --sla-rpo-rows' "$ERR"; then
    ok "ha_auto_failover_drill validates SLA bounds and requires a threshold with --enforce-sla"
else
    not_ok "ha_auto_failover_drill SLA option validation" "$(cat "$ERR")"
fi

if grep -q 'fencing_provider' "$HA_AUTO_FAILOVER" \
    && grep -q 'fencing_command_configured' "$HA_AUTO_FAILOVER" \
    && grep -q 'PGRUST_FENCE_NODE=' "$HA_AUTO_FAILOVER" \
    && grep -q 'PGRUST_FENCE_EPOCH=' "$HA_AUTO_FAILOVER" \
    && grep -q 'PGRUST_FENCE_TARGET=' "$HA_AUTO_FAILOVER" \
    && grep -q 'redact_and_bound_fence_output' "$HA_AUTO_FAILOVER" \
    && grep -q 'FENCE_UNCONFIRMED' "$HA_AUTO_FAILOVER" \
    && grep -q 'run_external_fence_command' "$HA_AUTO_FAILOVER" \
    && grep -q 'rto_ms' "$HA_AUTO_FAILOVER" \
    && grep -q 'rpo_rows_lost' "$HA_AUTO_FAILOVER" \
    && grep -q 'fencing_command_configured' "$HMC_REPORT_PY" \
    && grep -q 'HA auto-failover' "$HMC_REPORT_PY" \
    && grep -q 'rpo_rows_lost' "$HMC_REPORT_PY"; then
    ok "ha_auto_failover_drill and validator implement W220 external fencing hook, redaction, RTO/RPO and SLA markers"
else
    not_ok "ha_auto_failover_drill w220 fencing/SLA implementation markers"
fi

if run_expect 3 "ha_auto_failover w220 gated external fence default gate" bash "$HA_AUTO_FAILOVER" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command 'true' --sla-rto-ms 1000 --work-dir "$WORK" \
    && grep -q 'GATED' "$ERR"; then
    ok "ha_auto_failover_drill with external fencing/SLA options still exits 3 gated without --experimental-ha-auto-failover"
else
    not_ok "ha_auto_failover_drill w220 gated default" "$(cat "$ERR")"
fi

# --- ha_splitbrain_drill.sh -------------------------------------------------

if run_expect 0 "ha_splitbrain --help" bash "$SPLITBRAIN" --help \
    && grep -q -- '--experimental-split-brain' "$OUT"; then
    ok "ha_splitbrain_drill --help documents the experimental gate"
else
    not_ok "ha_splitbrain_drill --help"
fi

if run_expect 0 "ha_splitbrain --check" bash "$SPLITBRAIN" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --old-primary-port 55632 --promoted-port 55633 --rebuilt-port 55634 --cascade-port 55635 \
    --work-dir "$WORK" && grep -q 'experimental_split_brain=0' "$ERR"; then
    ok "ha_splitbrain_drill --check validates stubs/ports without creating runs"
else
    not_ok "ha_splitbrain_drill --check" "$(cat "$ERR")"
fi

BEFORE_COUNT=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 3 "ha_splitbrain default gate" bash "$SPLITBRAIN" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" && grep -q 'GATED' "$ERR"; then
    AFTER_COUNT=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_COUNT" = "$AFTER_COUNT" ]; then
        ok "ha_splitbrain_drill live run without --experimental-split-brain exits 3 and creates no temp dirs"
    else
        not_ok "ha_splitbrain_drill gated run created temp artifacts"
    fi
else
    not_ok "ha_splitbrain_drill default gate"
fi

if run_expect 2 "ha_splitbrain 5432 rejected" bash "$SPLITBRAIN" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --old-primary-port 5432 --work-dir "$WORK"; then
    ok "ha_splitbrain_drill refuses 5432"
else
    not_ok "ha_splitbrain_drill 5432 rejection"
fi

if run_expect 2 "ha_splitbrain duplicate ports rejected" bash "$SPLITBRAIN" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --old-primary-port 55642 --promoted-port 55642 --work-dir "$WORK"; then
    ok "ha_splitbrain_drill rejects duplicate ports"
else
    not_ok "ha_splitbrain_drill duplicate port rejection"
fi

if run_expect 2 "ha_splitbrain bad schema rejected" bash "$SPLITBRAIN" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --schema public --work-dir "$WORK"; then
    ok "ha_splitbrain_drill refuses non-pgrust_drill_ schema"
else
    not_ok "ha_splitbrain_drill schema guard"
fi

if run_expect 2 "ha_splitbrain bad load batch rejected" bash "$SPLITBRAIN" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --load-batch 0 --work-dir "$WORK"; then
    ok "ha_splitbrain_drill validates --load-batch"
else
    not_ok "ha_splitbrain_drill --load-batch validation"
fi

# --- network_partition_drill.sh --------------------------------------------

if run_expect 0 "network_partition --help" bash "$NETNS_DRILL" --help \
    && grep -q -- '--experimental-netns-partition' "$OUT" \
    && grep -q -- '--check' "$OUT" \
    && grep -q -- '--net-tools-dir' "$OUT" \
    && grep -q -- '--delay-ms' "$OUT" \
    && grep -q -- '--block-hold-ms' "$OUT" \
    && grep -q 'NOT production HA/fencing/consensus/SLA' "$OUT"; then
    ok "network_partition_drill --help documents experimental gate, netns tools, faults and report options"
else
    not_ok "network_partition_drill --help"
fi

BEFORE_NETNS_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "network_partition --check" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --primary-port 55492 --standby-port 55493 \
    --work-dir "$WORK" \
    && grep -q 'network_partition_drill: check OK' "$OUT" \
    && grep -q 'ports: primary=55492 standby=55493' "$OUT" \
    && grep -q 'ips=10.200.1.1/24,10.200.1.2/24' "$OUT" \
    && grep -q 'netem-delay=25ms-per-direction' "$OUT" \
    && grep -q 'experimental_netns_partition=0 (live requires --experimental-netns-partition)' "$OUT"; then
    AFTER_NETNS_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_NETNS_CHECK" = "$AFTER_NETNS_CHECK" ]; then
        ok "network_partition_drill --check validates stubs/ports/tools and creates no temp artifacts"
    else
        not_ok "network_partition_drill --check created temp artifacts"
    fi
else
    not_ok "network_partition_drill --check" "$(cat "$ERR")"
fi

if run_expect 0 "network_partition --check --experimental" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --experimental-netns-partition --delay-ms 40 \
    --commits 5 --block-hold-ms 500 --work-dir "$WORK" \
    && grep -q 'experimental_netns_partition=1 (live drill enabled; production_supported=false; automatic_failover=false; automatic_fencing=false)' "$OUT" \
    && grep -q 'netem-delay=40ms-per-direction' "$OUT" \
    && grep -q 'commits=5 block_hold_ms=500' "$OUT"; then
    ok "network_partition_drill --check reports experimental gate enabled with production_supported=false"
else
    not_ok "network_partition_drill --check --experimental-netns-partition" "$(cat "$ERR")"
fi

BEFORE_NETNS_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 3 "network_partition default gate" bash "$NETNS_DRILL" \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --work-dir "$WORK" && grep -q 'GATED' "$ERR"; then
    AFTER_NETNS_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_NETNS_GATE" = "$AFTER_NETNS_GATE" ]; then
        ok "network_partition_drill live run without --experimental-netns-partition exits 3 and creates no temp dirs"
    else
        not_ok "network_partition_drill gated run created temp artifacts"
    fi
else
    not_ok "network_partition_drill default gate"
fi

if run_expect 2 "network_partition missing ip tool rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$EMPTY_NET_TOOLS" --work-dir "$WORK" \
    && grep -q "required kernel net tool 'ip' not found" "$ERR"; then
    ok "network_partition_drill prereq handling rejects missing ip/tc/iptables tools"
else
    not_ok "network_partition_drill missing net tool handling" "$(cat "$ERR")"
fi

if run_expect 2 "network_partition port 5432 rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --standby-port 5432 --work-dir "$WORK" \
    && grep -q 'standby port 5432 is refused' "$ERR"; then
    ok "network_partition_drill refuses port 5432"
else
    not_ok "network_partition_drill 5432 rejection"
fi

if run_expect 2 "network_partition duplicate ports rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --primary-port 55512 --standby-port 55512 --work-dir "$WORK" \
    && grep -q 'primary and standby ports must be distinct' "$ERR"; then
    ok "network_partition_drill rejects duplicate ports"
else
    not_ok "network_partition_drill duplicate port rejection"
fi

if run_expect 2 "network_partition bad delay rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --delay-ms 0 --work-dir "$WORK" \
    && grep -q -- '--delay-ms must be between 1 and 500' "$ERR"; then
    ok "network_partition_drill validates --delay-ms bounds"
else
    not_ok "network_partition_drill --delay-ms validation"
fi

if run_expect 2 "network_partition bad block hold rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --block-hold-ms 100 --work-dir "$WORK" \
    && grep -q -- '--block-hold-ms must be between 200 and 10000' "$ERR"; then
    ok "network_partition_drill validates --block-hold-ms bounds"
else
    not_ok "network_partition_drill --block-hold-ms validation"
fi

if run_expect 2 "network_partition bad subnet IP rejected" bash "$NETNS_DRILL" --check \
    --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --net-tools-dir "$NET_TOOLS" --primary-ip 192.168.1.10 --work-dir "$WORK" \
    && grep -q 'must be in 10.200.1.1-254' "$ERR"; then
    ok "network_partition_drill validates isolated veth IP subnet"
else
    not_ok "network_partition_drill IP validation"
fi

if command -v python3 >/dev/null 2>&1; then
    if run_expect 0 "network_partition synthetic report validator" \
        python3 "$NETNS_REPORT_TEST" && { grep -q '^OK$' "$OUT" || grep -q '^OK$' "$ERR"; }; then
        ok "network_partition report validator accepts synthetic report and rejects tampering"
    else
        not_ok "network_partition report validator tests" "$(cat "$ERR")"
    fi
else
    printf '# skip - network_partition report validator tests require python3\n'
fi

# --- walgen_lifecycle_drill.sh ---------------------------------------------

if run_expect 0 "walgen --help" bash "$WALGEN" --help \
    && grep -q -- '--experimental-pgrust-promote' "$OUT" \
    && grep -q -- '--no-promote' "$OUT" \
    && grep -q -- '--artifact-dir' "$OUT" \
    && grep -q -- '--evidence-dir' "$OUT" \
    && grep -q -- '--iterations' "$OUT" \
    && grep -q -- '--check' "$OUT" \
    && grep -q 'walgen-negatives' "$OUT"; then
    ok "walgen_lifecycle_drill --help documents options and scenarios"
else
    not_ok "walgen_lifecycle_drill --help"
fi

BEFORE_WALGEN_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "walgen --check" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --primary-port 55802 --standby-port 55803 --work-dir "$WORK" \
    && grep -q 'check OK' "$ERR" \
    && grep -q 'ports: primary=55802 standby=55803' "$ERR" \
    && grep -q 'iterations=4 timeout=90' "$ERR" \
    && grep -q 'promotion: GATED' "$ERR" \
    && grep -q 'setup-multitable' "$ERR" \
    && grep -q 'hot-standby-stream' "$ERR" \
    && grep -q 'walgen-negatives' "$ERR" \
    && grep -q 'promote-walgen' "$ERR"; then
    AFTER_WALGEN_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_WALGEN_CHECK" = "$AFTER_WALGEN_CHECK" ]; then
        ok "walgen --check validates stubs/ports and creates no temp artifacts"
    else
        not_ok "walgen --check created temp artifacts"
    fi
else
    not_ok "walgen --check" "$(cat "$ERR")"
fi

if run_expect 0 "walgen --check --no-promote" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" --no-promote --work-dir "$WORK" \
    && grep -q 'promotion: skipped (--no-promote)' "$ERR"; then
    ok "walgen --check --no-promote reports skipped promotion"
else
    not_ok "walgen --check --no-promote" "$(cat "$ERR")"
fi

if run_expect 0 "walgen --check --experimental-pgrust-promote" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --timeout 25 --iterations 2 --experimental-pgrust-promote --work-dir "$WORK" \
    && grep -q 'iterations=2 timeout=25' "$ERR" \
    && grep -q 'promotion: would run pg_promote(true, 25)' "$ERR"; then
    ok "walgen --check reports experimental promotion + loop/timeout plan"
else
    not_ok "walgen --check --experimental-pgrust-promote" "$(cat "$ERR")"
fi

if run_expect 0 "walgen --check evidence-dir not created" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --evidence-dir "$WORK/walgen-ev-not-created" --work-dir "$WORK"; then
    if [ ! -e "$WORK/walgen-ev-not-created" ]; then
        ok "walgen --check does not create the evidence directory"
    else
        not_ok "walgen --check created evidence directory"
    fi
else
    not_ok "walgen --check evidence-dir" "$(cat "$ERR")"
fi

if run_expect 2 "walgen 5432 rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --primary-port 5432 --work-dir "$WORK" \
    && grep -q '5432 is reserved' "$ERR"; then
    ok "walgen_lifecycle_drill refuses port 5432"
else
    not_ok "walgen_lifecycle_drill 5432 rejection"
fi

if run_expect 2 "walgen duplicate ports rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --primary-port 55812 --standby-port 55812 --work-dir "$WORK" \
    && grep -q 'must be distinct' "$ERR"; then
    ok "walgen_lifecycle_drill rejects duplicate ports"
else
    not_ok "walgen_lifecycle_drill duplicate port rejection"
fi

if run_expect 2 "walgen bad port rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --primary-port 99999 --work-dir "$WORK" \
    && grep -q 'integer in 1024..65535' "$ERR"; then
    ok "walgen_lifecycle_drill validates port format/range"
else
    not_ok "walgen_lifecycle_drill port validation"
fi

if run_expect 2 "walgen bad iterations rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --iterations 21 --work-dir "$WORK" \
    && grep -q -- '--iterations must be between 1 and 20' "$ERR"; then
    ok "walgen_lifecycle_drill validates --iterations"
else
    not_ok "walgen_lifecycle_drill --iterations validation"
fi

if run_expect 2 "walgen bad timeout rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --timeout 0 --work-dir "$WORK" \
    && grep -q -- '--timeout must be between 1 and 3600' "$ERR"; then
    ok "walgen_lifecycle_drill validates --timeout"
else
    not_ok "walgen_lifecycle_drill --timeout validation"
fi

if run_expect 2 "walgen conflicting promote options rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" \
    --no-promote --experimental-pgrust-promote --work-dir "$WORK" \
    && grep -q 'mutually exclusive' "$ERR"; then
    ok "walgen_lifecycle_drill rejects conflicting promotion flags"
else
    not_ok "walgen_lifecycle_drill conflicting promotion flags"
fi

if run_expect 2 "walgen unknown option rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_BIN" --bogus --work-dir "$WORK" \
    && grep -q 'unknown option: --bogus' "$ERR"; then
    ok "walgen_lifecycle_drill rejects unknown option"
else
    not_ok "walgen_lifecycle_drill unknown option"
fi

if run_expect 1 "walgen missing artifact rejected" bash "$WALGEN" --check \
    --artifact-dir "$TMPROOT/no-such-artifact" --pg-bin "$PG_BIN" --work-dir "$WORK" \
    && grep -q 'missing or non-executable pgrust postgres' "$ERR"; then
    ok "walgen_lifecycle_drill refuses missing artifact binaries"
else
    not_ok "walgen_lifecycle_drill missing artifact validation" "$(cat "$ERR")"
fi

PG_PGRUST_TOOL_BIN="$TMPROOT/pgbin-pgrust-tool"
PG17_BIN="$TMPROOT/pgbin17"
mkdir -p "$PG_PGRUST_TOOL_BIN" "$PG17_BIN"
for tool in psql pg_basebackup pg_verifybackup; do
    cat > "$PG_PGRUST_TOOL_BIN/$tool" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 18.7 (pgrust)"
    exit 0
fi
exit 1
EOF
    cat > "$PG17_BIN/$tool" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "psql (PostgreSQL) 17.5 (Debian 17.5-1)"
    exit 0
fi
exit 1
EOF
    chmod +x "$PG_PGRUST_TOOL_BIN/$tool" "$PG17_BIN/$tool"
done

if run_expect 1 "walgen pgrust official tool rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG_PGRUST_TOOL_BIN" --work-dir "$WORK" \
    && grep -q 'reports pgrust, not official PostgreSQL 18' "$ERR"; then
    ok "walgen_lifecycle_drill refuses pgrust binary in --pg-bin"
else
    not_ok "walgen_lifecycle_drill pg-bin pgrust rejection" "$(cat "$ERR")"
fi

if run_expect 1 "walgen pg17 tool rejected" bash "$WALGEN" --check \
    --artifact-dir "$PGRUST_BIN" --pg-bin "$PG17_BIN" --work-dir "$WORK" \
    && grep -q 'must be official PostgreSQL 18' "$ERR"; then
    ok "walgen_lifecycle_drill requires official PostgreSQL 18 tools"
else
    not_ok "walgen_lifecycle_drill pg-bin major validation" "$(cat "$ERR")"
fi


# --- ha_multicontainer_drill.sh offline (no Docker) -------------------------

if run_expect 0 "ha_multicontainer --help" bash "$HA_MULTICONTAINER" --help \
    && grep -q -- '--experimental-ha-multicontainer' "$OUT" \
    && grep -q -- '--pgrust-artifact-tar' "$OUT" \
    && grep -q -- '--lease-ms' "$OUT" \
    && grep -q -- '--renew-ms' "$OUT" \
    && grep -q -- '--failure-timeout-ms' "$OUT" \
    && grep -q -- '--check' "$OUT" \
    && grep -q -- '--report' "$OUT" \
    && grep -q -- '--keep' "$OUT" \
    && grep -q 'container_stop' "$OUT" \
    && grep -q 'local_docker_daemon' "$OUT" \
    && grep -q 'NOT production HA/consensus/STONITH' "$OUT"; then
    ok "ha_multicontainer_drill --help documents gate, Docker topology, bounded options, container_stop scope and non-production limits"
else
    not_ok "ha_multicontainer_drill --help"
fi

if bash -n "$NODE_HELPER" && run_expect 0 "ha_multicontainer_node --help" bash "$NODE_HELPER" --help \
    && grep -q 'Usage: ha_multicontainer_node.sh server primary|standby' "$OUT" \
    && grep -q 'not a production supervisor or HA agent' "$OUT"; then
    ok "ha_multicontainer_node.sh container helper passes bash -n and --help documents disposable subcommands"
else
    not_ok "ha_multicontainer_node.sh syntax/help"
fi

BEFORE_HMC_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 0 "ha_multicontainer --check" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --pg-image postgres:18 --lease-ms 2000 --renew-ms 200 --failure-timeout-ms 500 \
    --timeout 30 --work-dir "$WORK" \
    && grep -q 'ha_multicontainer_drill: check OK' "$OUT" \
    && grep -q 'gate: --experimental-ha-multicontainer default_exit_code=3' "$OUT" \
    && grep -q 'topology: single-Docker-host containers on isolated user-defined bridge network (no published host ports)' "$OUT" \
    && grep -q 'ports: pg=55432 (container-internal only) witness=7000 (container-internal only) published_host_ports=none' "$OUT" \
    && grep -q 'bounded: lease_ms=2000 renew_ms=200 failure_timeout_ms=500 timeout_seconds=30' "$OUT" \
    && grep -q 'quorum: voters=3 majority=2 epochs initial=1 positive=2 minority_attempt=3 stale=1 fence_failure=4' "$OUT" \
    && grep -q 'fence: kind=container_stop scope=local_docker_daemon' "$OUT" \
    && grep -q 'stonith_proof=false production_fencing=false multi_host=false' "$OUT" \
    && grep -q 'experimental_ha_multicontainer=0 (live requires --experimental-ha-multicontainer)' "$OUT"; then
    AFTER_HMC_CHECK=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HMC_CHECK" = "$AFTER_HMC_CHECK" ]; then
        ok "ha_multicontainer_drill --check validates options without contacting Docker or creating temp artifacts"
    else
        not_ok "ha_multicontainer_drill --check created temp artifacts"
    fi
else
    not_ok "ha_multicontainer_drill --check" "$(cat "$ERR")"
fi

if run_expect 0 "ha_multicontainer --check --experimental" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --experimental-ha-multicontainer --lease-ms 4000 --renew-ms 250 --failure-timeout-ms 750 \
    --work-dir "$WORK" \
    && grep -q 'experimental_ha_multicontainer=1 (live Docker drill enabled; production_supported=false; multi_host=false; consensus_simulation=true)' "$OUT" \
    && grep -q 'bounded: lease_ms=4000 renew_ms=250 failure_timeout_ms=750 timeout_seconds=60' "$OUT"; then
    ok "ha_multicontainer_drill --check reports experimental gate and non-production single-Docker-host flags only"
else
    not_ok "ha_multicontainer_drill --check --experimental" "$(cat "$ERR")"
fi

BEFORE_HMC_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
if run_expect 3 "ha_multicontainer default gate" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --work-dir "$WORK" && grep -q 'GATED' "$ERR"; then
    AFTER_HMC_GATE=$(find "$WORK" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$BEFORE_HMC_GATE" = "$AFTER_HMC_GATE" ]; then
        ok "ha_multicontainer_drill live run without --experimental-ha-multicontainer exits 3, no Docker call and no temp dirs"
    else
        not_ok "ha_multicontainer_drill gated run created temp artifacts"
    fi
else
    not_ok "ha_multicontainer_drill default gate"
fi

if run_expect 2 "ha_multicontainer reserved 5432 rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --pg-port 5432 --work-dir "$WORK" \
    && grep -q 'pg port 5432 is refused' "$ERR" \
    && run_expect 2 "ha_multicontainer witness 5432 rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --witness-port 5432 --work-dir "$WORK" \
    && grep -q 'witness port 5432 is refused' "$ERR"; then
    ok "ha_multicontainer_drill refuses reserved container-internal port 5432 for pg and witness"
else
    not_ok "ha_multicontainer_drill 5432 rejection" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer bad lease-ms rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --lease-ms 100 --work-dir "$WORK" \
    && grep -q -- '--lease-ms must be between 500 and 60000' "$ERR" \
    && run_expect 2 "ha_multicontainer bad renew-ms rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --renew-ms 10 --work-dir "$WORK" \
    && grep -q -- '--renew-ms must be between 50 and 10000' "$ERR" \
    && run_expect 2 "ha_multicontainer bad failure-timeout-ms rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --failure-timeout-ms 1 --work-dir "$WORK" \
    && grep -q -- '--failure-timeout-ms must be between 100 and 30000' "$ERR"; then
    ok "ha_multicontainer_drill validates --lease-ms/--renew-ms/--failure-timeout-ms bounds"
else
    not_ok "ha_multicontainer_drill bounded timing validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer renew > lease rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --lease-ms 500 --renew-ms 1000 --work-dir "$WORK" \
    && grep -q -- '--renew-ms (1000) must be <= --lease-ms (500)' "$ERR"; then
    ok "ha_multicontainer_drill rejects renew interval greater than lease TTL"
else
    not_ok "ha_multicontainer_drill renew/lease relation validation"
fi

printf 'offline artifact placeholder\n' > "$TMPROOT/dummy-ha-artifact.tar.gz"
if run_expect 2 "ha_multicontainer artifact sha mismatch" bash "$HA_MULTICONTAINER" --check \
    --pgrust-artifact-tar "$TMPROOT/dummy-ha-artifact.tar.gz" \
    --pgrust-sha256 0000000000000000000000000000000000000000000000000000000000000000 \
    --work-dir "$WORK" \
    && grep -q 'artifact SHA-256 mismatch' "$ERR"; then
    ok "ha_multicontainer_drill validates --pgrust-artifact-tar SHA-256 pin"
else
    not_ok "ha_multicontainer_drill artifact sha validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer missing artifact rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-artifact-tar "$TMPROOT/no-such-ha-artifact.tar.gz" --work-dir "$WORK" \
    && grep -q 'not found or unreadable' "$ERR" \
    && run_expect 2 "ha_multicontainer conflicting artifact options rejected" bash "$HA_MULTICONTAINER" --check \
    --pgrust-artifact-tar "$TMPROOT/dummy-ha-artifact.tar.gz" \
    --pgrust-bin "$PGRUST_BIN" --work-dir "$WORK" \
    && grep -q 'mutually exclusive' "$ERR"; then
    ok "ha_multicontainer_drill rejects missing artifact tar and conflicting --pgrust-bin"
else
    not_ok "ha_multicontainer_drill artifact option validation" "$(cat "$ERR")"
fi

if run_expect 0 "ha_multicontainer help syncrep timeout" bash "$HA_MULTICONTAINER" --help \
    && grep -q 'SyncRep timeout/cancel C-contract regression' "$OUT" \
    && grep -q 'statement_timeout ignored' "$OUT" \
    && grep -q 'COMMIT PREPARED warning+local commit' "$OUT" \
    && grep -q 'no silent sync ack' "$OUT"; then
    ok "ha_multicontainer_drill --help documents SyncRep timeout/cancel C-contract regression"
else
    not_ok "ha_multicontainer_drill --help syncrep timeout" "$(cat "$ERR")"
fi

if run_expect 0 "ha_multicontainer --check syncrep timeout plan" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --work-dir "$WORK" \
    && grep -q 'syncrep-timeout-commit-prepared-cancel-terminate' "$OUT" \
    && grep -q 'syncrep_timeout: normal-commit-statement_timeout=ignored commit-prepared-timeout=warning+local-commit big-prepared=5x8000-savepoints-1ms cancel-terminate-disconnect=warning+local-commit bounded=true' "$OUT"; then
    ok "ha_multicontainer_drill --check advertises bounded SyncRep timeout/cancel stage without Docker"
else
    not_ok "ha_multicontainer_drill --check syncrep timeout plan" "$(cat "$ERR")"
fi

if grep -q 'SYNCT_BIG_ITERATIONS=5' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_BIG_SAVEPOINTS=8000' "$HA_MULTICONTAINER" \
    && grep -q "SET statement_timeout='1ms';" "$HA_MULTICONTAINER" \
    && grep -q "COMMIT PREPARED '%s';" "$HA_MULTICONTAINER" \
    && grep -q 'timeout 3 psql' "$HA_MULTICONTAINER" \
    && grep -q 'timeout 4 psql' "$HA_MULTICONTAINER"; then
    ok "ha_multicontainer_drill bounds big COMMIT PREPARED wakeup-race iterations (5x8000 savepoints, 1ms, timeout guards)"
else
    not_ok "ha_multicontainer_drill syncrep timeout COMMIT PREPARED matrix markers"
fi

if grep -q "SET statement_timeout='500ms';" "$HA_MULTICONTAINER" \
    && grep -q 'timeout must be ignored per C' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_NORMAL_ROW_BEFORE_RELEASE=0' "$HA_MULTICONTAINER" \
    && grep -q 'SELECT pg_cancel_backend' "$HA_MULTICONTAINER" \
    && grep -q 'canceling wait for synchronous replication due to user request' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_STATEMENT_TIMEOUT_COMMIT_IGNORED=1' "$HA_MULTICONTAINER"; then
    ok "ha_multicontainer_drill enforces normal sync commit statement_timeout ignored + local cancel (C semantics)"
else
    not_ok "ha_multicontainer_drill normal commit timeout-ignored semantics"
fi

if grep -q 'SELECT pg_terminate_backend' "$HA_MULTICONTAINER" \
    && grep -q 'canceling the wait for synchronous replication and terminating connection due to administrator command' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_TERMINATE_BACKEND_GONE=1' "$HA_MULTICONTAINER" \
    && grep -q 'client_disconnect' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_DISCONNECT_BACKEND_STILL_WAITING=1' "$HA_MULTICONTAINER" \
    && grep -q 'backend_still_waiting' "$HA_MULTICONTAINER"; then
    ok "ha_multicontainer_drill checks cancel/terminate/client-disconnect warnings, local commit and backend state"
else
    not_ok "ha_multicontainer_drill cancel/terminate/disconnect matrix markers"
fi

if grep -q 'SYNCT_STANDBY_ROWS_BEFORE_RESUME' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_STANDBY_ROWS_BEFORE_RESUME" != "0"' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_REPLICATION_RESUMED=1' "$HA_MULTICONTAINER" \
    && grep -q 'no_silent_sync_ack' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_WAITERS_FINAL' "$HA_MULTICONTAINER" \
    && grep -q 'SYNCT_PREPARED_FINAL' "$HA_MULTICONTAINER"; then
    ok "ha_multicontainer_drill rejects silent sync acks and verifies resume/checksums/waiters/prepared cleanup"
else
    not_ok "ha_multicontainer_drill no-silent-ack/resume contract markers"
fi

if grep -q '"syncrep_timeout": {' "$HA_MULTICONTAINER" \
    && grep -q 'c_contract_verified' "$HA_MULTICONTAINER" \
    && grep -q 'duration_max_ms' "$HA_MULTICONTAINER" \
    && grep -q 'syncrep_timeout' "$HMC_REPORT_PY" \
    && grep -q 'hang_detected' "$HMC_REPORT_PY" \
    && grep -q 'no_silent_sync_ack' "$HMC_REPORT_PY" \
    && grep -q 'syncrep_timeout_semantics' "$HMC_REPORT_PY"; then
    ok "ha_multicontainer_drill report emits syncrep_timeout block and validator fails closed on it"
else
    not_ok "ha_multicontainer_drill syncrep_timeout report/validator markers"
fi

if run_expect 0 "ha_multicontainer help w206 fencing slas" bash "$HA_MULTICONTAINER" --help \
    && grep -q -- '--fencing-command CMD' "$OUT" \
    && grep -q -- '--fencing-timeout S' "$OUT" \
    && grep -q 'PGRUST_FENCE_NODE' "$OUT" \
    && grep -q 'PGRUST_FENCE_EPOCH' "$OUT" \
    && grep -q 'PGRUST_FENCE_TARGET' "$OUT" \
    && grep -q 'FENCE_UNCONFIRMED' "$OUT" \
    && grep -q -- '--probe-interval-ms MS' "$OUT" \
    && grep -q -- '--failure-threshold N' "$OUT" \
    && grep -q -- '--promote-timeout-ms MS' "$OUT" \
    && grep -q -- '--sla-rto-ms N' "$OUT" \
    && grep -q -- '--sla-rpo-rows N' "$OUT" \
    && grep -q -- '--enforce-sla' "$OUT" \
    && grep -q 'not a production SLA' "$OUT" \
    && grep -q 'Not STONITH proof' "$OUT"; then
    ok "ha_multicontainer_drill --help documents external fencing hook contract, failure detector bounds and SLA options"
else
    not_ok "ha_multicontainer_drill --help w206 fencing/SLA" "$(cat "$ERR")"
fi

if run_expect 0 "ha_multicontainer --check w206 defaults" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --pg-image postgres:18 --work-dir "$WORK" \
    && grep -q 'failure_detector: probe_interval_ms=200 failure_threshold=1 promote_timeout_ms=60000 bounded=true' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=0 rto_ms=unset rpo_rows=unset production_sla_claim=false' "$OUT" \
    && grep -q 'fence: kind=container_stop scope=local_docker_daemon policy=automatic-container-stop command_configured=false timeout_s=5' "$OUT" \
    && grep -q 'stonith_proof=false production_fencing=false multi_host=false' "$OUT"; then
    ok "ha_multicontainer_drill --check reports failure-detector defaults, report-only SLA defaults and container_stop regression fields"
else
    not_ok "ha_multicontainer_drill --check w206 defaults" "$(cat "$ERR")"
fi

if run_expect 0 "ha_multicontainer --check external fence redacted" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command "echo SUPER_SECRET_TOKEN=abc123" --fencing-timeout 7 \
    --probe-interval-ms 150 --failure-threshold 3 --promote-timeout-ms 5000 \
    --sla-rto-ms 9000 --sla-rpo-rows 0 --enforce-sla \
    --work-dir "$WORK" \
    && grep -q 'fence: kind=external_command provider=external_command scope=operator_supplied_external_command command_configured=true timeout_s=7' "$OUT" \
    && grep -q 'stonith_proof=false production_fencing=false multi_host=false' "$OUT" \
    && grep -q 'failure_detector: probe_interval_ms=150 failure_threshold=3 promote_timeout_ms=5000 bounded=true' "$OUT" \
    && grep -q 'sla: report_only_by_default=true enforce_sla=1 rto_ms=9000 rpo_rows=0 production_sla_claim=false' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$OUT" \
    && ! grep -q 'SUPER_SECRET_TOKEN' "$ERR"; then
    ok "ha_multicontainer_drill --check external fencing hook records provider/timeout without echoing raw command or secret"
else
    not_ok "ha_multicontainer_drill --check external fence redacted" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer probe interval bound" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --probe-interval-ms 10 --work-dir "$WORK" \
    && grep -q -- '--probe-interval-ms must be between 50 and 10000' "$ERR" \
    && run_expect 2 "ha_multicontainer failure threshold low" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --failure-threshold 0 --work-dir "$WORK" \
    && grep -q -- '--failure-threshold must be between 1 and 10' "$ERR" \
    && run_expect 2 "ha_multicontainer failure threshold high" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --failure-threshold 11 --work-dir "$WORK" \
    && grep -q -- '--failure-threshold must be between 1 and 10' "$ERR" \
    && run_expect 2 "ha_multicontainer promote timeout low" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --promote-timeout-ms 1 --work-dir "$WORK" \
    && grep -q -- '--promote-timeout-ms must be between 100 and 600000' "$ERR"; then
    ok "ha_multicontainer_drill validates --probe-interval-ms/--failure-threshold/--promote-timeout-ms bounds"
else
    not_ok "ha_multicontainer_drill failure detector option validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer fencing timeout low" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 0 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_multicontainer fencing timeout high" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-timeout 121 --work-dir "$WORK" \
    && grep -q -- '--fencing-timeout must be between 1 and 120' "$ERR" \
    && run_expect 2 "ha_multicontainer empty fencing command" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command '   ' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must not be empty or whitespace' "$ERR" \
    && run_expect 2 "ha_multicontainer multiline fencing command" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --fencing-command $'echo one\necho two' --work-dir "$WORK" \
    && grep -q -- '--fencing-command must be a single-line command' "$ERR"; then
    ok "ha_multicontainer_drill validates --fencing-timeout bounds and rejects empty/multiline --fencing-command"
else
    not_ok "ha_multicontainer_drill fencing option validation" "$(cat "$ERR")"
fi

if run_expect 2 "ha_multicontainer sla rto low" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rto-ms 0 --work-dir "$WORK" \
    && grep -q -- '--sla-rto-ms must be between 1 and 600000' "$ERR" \
    && run_expect 2 "ha_multicontainer sla rpo negative" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --sla-rpo-rows -1 --work-dir "$WORK" \
    && grep -q -- '--sla-rpo-rows must be a non-negative integer' "$ERR" \
    && run_expect 2 "ha_multicontainer enforce sla without limits" bash "$HA_MULTICONTAINER" --check \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" --enforce-sla --work-dir "$WORK" \
    && grep -q -- '--enforce-sla requires --sla-rto-ms and/or --sla-rpo-rows' "$ERR"; then
    ok "ha_multicontainer_drill validates SLA bounds and requires a threshold with --enforce-sla"
else
    not_ok "ha_multicontainer_drill SLA option validation" "$(cat "$ERR")"
fi

if grep -q 'fencing_provider' "$HA_MULTICONTAINER" \
    && grep -q 'fencing_command_configured' "$HA_MULTICONTAINER" \
    && grep -q 'PGRUST_FENCE_NODE=' "$HA_MULTICONTAINER" \
    && grep -q 'PGRUST_FENCE_EPOCH=' "$HA_MULTICONTAINER" \
    && grep -q 'PGRUST_FENCE_TARGET=' "$HA_MULTICONTAINER" \
    && grep -q 'redact_and_bound_fence_output' "$HA_MULTICONTAINER" \
    && grep -q 'FENCE_UNCONFIRMED' "$HA_MULTICONTAINER" \
    && grep -q 'run_external_fence_command' "$HA_MULTICONTAINER" \
    && grep -q 'fencing_command_configured' "$HMC_REPORT_PY" \
    && grep -q 'external_command' "$HMC_REPORT_PY" \
    && grep -q 'sla' "$HMC_REPORT_PY" \
    && grep -q 'rto_ms' "$HMC_REPORT_PY" \
    && grep -q 'rpo_rows_lost' "$HMC_REPORT_PY"; then
    ok "ha_multicontainer_drill and validator implement external fencing hook, redaction, RTO/RPO and SLA fail-closed markers"
else
    not_ok "ha_multicontainer_drill w206 fencing/SLA implementation markers"
fi

if run_expect 3 "ha_multicontainer w206 gated external fence default gate" env DOCKER_BIN="$DOCKER_STUB" bash "$HA_MULTICONTAINER" \
    --pgrust-bin "$PGRUST_BIN" --pgrust-share-dir "$PGRUST_BIN/share" \
    --fencing-command 'true' --sla-rto-ms 1000 --work-dir "$WORK" \
    && grep -q 'GATED' "$ERR"; then
    ok "ha_multicontainer_drill with external fencing/SLA options still exits 3 gated without --experimental-ha-multicontainer"
else
    not_ok "ha_multicontainer_drill w206 gated default" "$(cat "$ERR")"
fi

printf '\n%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
