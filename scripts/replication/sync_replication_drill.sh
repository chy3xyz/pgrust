#!/usr/bin/env bash
# sync_replication_drill.sh — disposable live synchronous-replication drill
# for a pgrust primary with two pgrust streaming standbys.
#
# Scope (all instances are disposable, trust auth on 127.0.0.1, private ports):
#   1. synchronous_standby_names syntax/range validation on the live server.
#   2. Priority mode FIRST 1 (s1, s2): s1 sync/sync_priority 1, s2 potential
#      priority 2; a paused synchronous standby blocks a commit (wait_event
#      SyncRep); killing s1 lets s2 take over and release the waiter.
#   3. Quorum mode ANY 1 (s1, s2): one paused candidate still commits through
#      the other (sync_state=quorum); ANY 2 blocks until both acknowledge.
#   4. remote_apply / on / remote_write: pg_wal_replay_pause() on s1 lets
#      synchronous_commit=on complete after WAL flush while the row is not
#      yet visible, and makes remote_apply wait for replay.
#   5. pg_cancel_backend() during a SyncRep wait emits the C warning and
#      commits locally; the row reaches the standby when it resumes.
#   6. Dead sync standby: commits with synchronous_commit=on block (no silent
#      RPO>0 success), local commits proceed; kill the primary, promote s1,
#      verify acked rows survive and timeline bumps; a promoted node with
#      synchronous_standby_names still set blocks until the GUC is cleared,
#      then wakes and commits normally.
#   7. --tls-scram (optional): disposable self-signed cert (SAN IP:127.0.0.1),
#      hostssl + scram-sha-256 with mode-0600 passfile, sslmode=verify-full,
#      hostnossl TCP rejected, and TLS verified via pg_stat_ssl on clients and
#      both walsenders. Passwords/cert/key/passfile are never printed and are
#      removed with the run dir.
#   8. 2PC sync wait: PREPARE TRANSACTION and COMMIT PREPARED block on SyncRep
#      while the sync standby is paused, then complete; a dead sync standby
#      also blocks a prepared transaction (no silent RPO>0 success).
#   9. Bounded concurrent high-load commits against the sync standby: measure
#      per-commit latency/throughput, verify every acknowledged row is present
#      on primary and replay-verified on the sync standby. This is a small
#      disposable sanity load, not a production performance/soak gate.
#  10. Bounded sustained soak (--soak-seconds, default 30; --soak-workers,
#      default 4): continuous concurrent synchronous_commit=on workers for the
#      requested duration, measuring per-commit latency p50/p95/p99 and
#      throughput; every acknowledged row must be present on primary and
#      replay-verified on the sync standby with zero worker errors/timeouts.
#      During the soak the sync standby is paused (SIGSTOP) and then killed and
#      restarted: queued commits must block on SyncRep, release when the
#      standby resumes/reconnects, and no acknowledged row may be lost. This
#      is a bounded disposable soak, not a long-duration production soak/SLA.
#  11. --replica-flavor native: standbys are official PostgreSQL 18 servers
#      (pgrust primary -> native PG18 synchronous standby cross-flavor mode);
#      the same scenarios run against the native standby binaries.
#  12. --cascade (optional): cascading standby scenario primary -> s1 -> s3
#      on --cascade-port. s1 is the direct sync standby; s3 is a cascading
#      receiver/sender served by s1's walsender. Verifies a cascading walsender
#      is never a synchronous candidate (sync_priority=0/async even when s1's
#      synchronous_standby_names names s3, matching C), acked rows replicate
#      through the cascade, remote_apply waits on s1 replay while s3 can receive
#      received-but-not-replayed WAL via the cascading sender's standby flush
#      pointer, a dead cascaded standby does not block primary synchronous
#      commits, and s3 follows s1 across promotion to timeline 2.
#  13. --promotion-chain (optional): repeated promotion/timeline chain. After
#      the first promotion (s1, timeline 2), rebuilds the third node from the
#      promoted s1 with pg_basebackup, attaches it as a new sync standby,
#      writes/verifies acked rows and table checksum, promotes that node to
#      timeline 3, verifies acked rows/checksum survive, clears its copied
#      synchronous_standby_names (blocks until cleared), and checks TLS/SCRAM
#      across the chain under --tls-scram.
#  14. --partition-proxy (optional): route sync standby s1 through a
#      disposable localhost TCP proxy (Perl core-module proxy in
#      scripts/replication/tcp_partition_proxy.pl; no kernel privileges, works
#      with --network none and keeps TLS end-to-end). Verifies streaming/sync
#      through the proxy, freezes the proxy (SIGSTOP) so a synchronous commit
#      blocks on SyncRep with no silent ack, drops proxy connections (closes
#      active sockets and rejects new connects while the listener stays bound)
#      so a synchronous commit blocks while the old primary still accepts
#      local commits (unfenced split-brain boundary; no automatic failover/
#      fencing claimed), resumes forwarding and verifies reconnect/catch-up/
#      resumed commits with all acked rows present, and measures bounded
#      commit latency through --proxy-delay-ms per-direction delay (default
#      20 ms).
#  15. --cert-rotation (requires --tls-scram): while streaming, rotates the
#      disposable CA/server certificate+key and client trust bundle on disk,
#      reloads via pg_reload_conf/SIGHUP, verifies new connections present
#      the new serial/fingerprint/not_after (openssl s_client -starttls
#      postgres), old established sessions continue working, walsenders are
#      terminated and reconnect with the new cert, and a disposable SCRAM
#      password/passfile rotation rejects the old password while accepting the
#      new one; logs are checked for secret leakage. This is disposable
#      self-signed CA/leaf rotation, not an external PKI/HSM/credential-store
#      integration.
#  16. --partition-failover (requires --partition-proxy; optional
#      --failover-fence-policy unfenced|stop): fresh disposable split-brain/
#      rejoin chain. Streams s1 through the proxy, writes/verifies acked sync
#      rows, then drops the proxy so a sync commit blocks on SyncRep (canceled
#      with no silent ack) while the old primary accepts a local-only row.
#      Promotes s1 via pg_promote while the old primary is still running (or
#      manually SIGSTOP-fenced with policy=stop), verifies diverged timelines
#      old TLI1 vs promoted TLI2, acked rows/checksum preserved on promoted,
#      local-only rows absent there, clears inherited synchronous_standby_names
#      on promoted (blocked SyncRep commit until cleared), and rebuilds/rejoins
#      the old primary as a fresh standby from promoted s1 via official
#      pg_basebackup/pg_verifybackup (diverged local-only data wiped; timeline
#      replaced; async then synchronous catch-up), then writes new sync rows
#      and promotes the rebuilt node to timeline 3 preserving all acked rows.
#      Unfenced split-brain is characterized, not resolved; no automatic
#      failover/fencing/quorum claim.
#
# This is disposable-artifact validation of the synchronous-commit safety
# property (an acknowledged commit has been flushed/applied by the synced
# standby). It is NOT production HA/failover evidence: no fencing, no
# automatic failover, no quorum manager, no long-duration soak/power-loss run.
# The partition proxy is a deterministic single-host TCP fault injector, not a
# real multi-host network/netem or production credential-store test. pgrust
# promotion remains gated/experimental; native PostgreSQL 18 stays the source
# of truth.
#
# Options:
#   --pg-bin DIR             Official PostgreSQL 18 bin dir containing psql,
#                            pg_basebackup, pg_verifybackup (or PG_BIN).
#   --pgrust-bin DIR         Directory with pgrust postgres and initdb.
#   --pgrust-share-dir DIR   pgrust share/ dir containing postgres.bki.
#   --primary-port PORT      Disposable primary port (default 55452; 5432 refused).
#   --replica1-port PORT     Disposable s1 port (default 55453).
#   --replica2-port PORT     Disposable s2 port (default 55454).
#   --work-dir DIR           Writable work dir for disposable clusters.
#   --report FILE            Write the JSON report to FILE (also stdout).
#   --timeout SEC            Per-wait timeout in seconds (default 30).
#   --tls-scram              Disposable-only TLS + SCRAM mode (requires
#                            openssl; self-signed cert, hostssl + scram-sha-256,
#                            mode-0600 passfile, sslmode=verify-full).
#   --load-workers N         Concurrent high-load commit workers (default 4).
#   --load-commits N         Commits per worker in the high-load step (default 25).
#   --soak-seconds N         Bounded sustained soak duration in seconds
#                            (default 30; 0 disables; enabled range 5..120).
#   --soak-workers N         Concurrent soak commit workers (default 4, 1..8).
#   --replica-flavor FLAVOR  Standby server flavor: pgrust (default) or native
#                            (official PG18 postgres binaries from --pg-bin).
#   --cascade                Add the cascading synchronous standby scenario
#                            (primary -> s1 -> s3 on --cascade-port).
#   --promotion-chain        Add the repeated promotion/timeline chain
#                            (rebuild s3 from promoted s1, sync-write, promote
#                            to timeline 3, clear copied sync config).
#   --cascade-port PORT      Disposable third node port used by --cascade and
#                            --promotion-chain (default 55455; 5432 refused).
#   --partition-proxy        Route sync standby s1 through a disposable TCP
#                            proxy and run the partition/freeze/drop/delay
#                            scenario (no kernel privileges; TLS end-to-end).
#   --proxy-port PORT        Disposable proxy listen port (default 55456;
#                            5432 refused; distinct from server ports).
#   --proxy-delay-ms N       Per-direction proxy forwarding delay in ms
#                            (default 20, range 0..500).
#   --proxy-commits N        Bounded sync commits measured through the proxy
#                            (default 20, range 1..200).
#   --cert-rotation          Requires --tls-scram: rotate disposable CA/server
#                            cert+key, reload and verify new serial/fingerprint/
#                            not_after, old sessions, walsender reconnect, and
#                            SCRAM password/passfile rotation.
#   --partition-failover     Requires --partition-proxy: add a fresh
#                            partition-triggered failover/split-brain/rejoin
#                            chain (old primary TLI1 vs promoted s1 TLI2,
#                            acked sync rows preserved, local-only row absent
#                            on promoted, clear inherited sync names, rebuild
#                            old primary from promoted s1 via pg_basebackup,
#                            async then sync rejoin, second promotion TLI3).
#   --failover-fence-policy POLICY
#                            Old-primary policy for --partition-failover:
#                            unfenced (default; stays running/writable during
#                            promotion, documenting split-brain) or stop
#                            (manually SIGSTOP old primary before promotion;
#                            a manual policy, not automatic fencing).
#   --keep                   Keep the run directory on exit.
#   --check                  Validate tools/versions/ports/work dir and print
#                            the planned scenarios; start no server, write
#                            nothing, use no temp dirs.
#   -h, --help               Show this help.
#
# Exit codes: 0 PASS, 1 failure, 2 usage/validation error.
set -euo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PROXY_SCRIPT="$SCRIPT_DIR/tcp_partition_proxy.pl"
PERL_BIN=""
REQUIRED_PG_MAJOR=18

PG_BIN=${PG_BIN:-}
PGRUST_BIN_DIR=${PGRUST_BIN_DIR:-}
PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-}
WORK_DIR=${REPL_WORK_DIR:-${TMPDIR:-/tmp}}
REPORT_FILE=${REPL_REPORT_FILE:-}
KEEP=0
CHECK_ONLY=0
TIMEOUT=30
TLS_SCRAM=0
LOAD_WORKERS=${REPL_LOAD_WORKERS:-4}
LOAD_COMMITS=${REPL_LOAD_COMMITS:-25}
LOAD_MAX_AVG_MS=2000
SOAK_SECONDS=${REPL_SOAK_SECONDS:-30}
SOAK_WORKERS=${REPL_SOAK_WORKERS:-4}
SOAK_MAX_AVG_MS=5000
REPLICA_FLAVOR=${REPL_REPLICA_FLAVOR:-pgrust}
PRIMARY_PORT=55452
REPLICA1_PORT=55453
REPLICA2_PORT=55454

TLS_ROLE=pgrust_drill_repl
TLS_CERT=""
TLS_KEY=""
TLS_CA=""
TLS_CA_KEY=""
TLS_PASSFILE=""
TLS_OLD_PASSWORD=""
TLS_MODE=disabled
TLS_AUTH=trust
TLS_SSLMODE=""
TLS_CLIENT_VERSION=""
TLS_REPLICA1_CLIENT_VERSION=""
TLS_REPLICA2_CLIENT_VERSION=""
TLS_WALSENDER_SSL=0
TLS_WALSENDER_TLS_VERSION=""
TLS_NONSSL_REJECTED=0
TLS_POST_PROMOTE_VERSION=""
OPENSSL_BIN=""
CLIENT_USER=postgres
CLIENT_ENV=(env PGCONNECT_TIMEOUT=10)

TWOPHASE_PREPARE_WAITED=0
TWOPHASE_PREPARE_WAIT_EVENT=""
TWOPHASE_COMMIT_WAITED=0
TWOPHASE_COMMIT_WAIT_EVENT=""
TWOPHASE_DEAD_STANDBY_WAITED=0
TWOPHASE_ROWS=0
LOAD_ELAPSED_MS=0
LOAD_COMMITS_PER_SEC="0"
LOAD_MIN_MS="0"
LOAD_AVG_MS="0"
LOAD_P95_MS="0"
LOAD_MAX_MS="0"
LOAD_ALL_PRIMARY=0
LOAD_ALL_STANDBY=0
LOAD_ACKED=0
LOAD_SYNC_STATE=""
SOAK_ENABLED=0
SOAK_ACKED=0
SOAK_ELAPSED_MS=0
SOAK_COMMITS_PER_SEC="0"
SOAK_MIN_MS="0"
SOAK_AVG_MS="0"
SOAK_P50_MS="0"
SOAK_P95_MS="0"
SOAK_P99_MS="0"
SOAK_MAX_MS="0"
SOAK_ALL_PRIMARY=0
SOAK_ALL_STANDBY=0
SOAK_SYNC_STATE=""
SOAK_ERRORS=0
SOAK_PAUSE_INJECTED=0
SOAK_RESTART_INJECTED=0
SOAK_PAUSE_WAITERS=0
SOAK_RESTART_WAITERS=0
SOAK_QUEUED_RELEASED=0
SOAK_STATEMENT_TIMEOUT_IGNORED=0
SOAK_PIDS=()
PARTITION_PROXY=0
PROXY_PORT=${REPL_PROXY_PORT:-55456}
PROXY_DELAY_MS=${REPL_PROXY_DELAY_MS:-20}
PROXY_LATENCY_COMMITS=${REPL_PROXY_COMMITS:-20}
PROXY_MAX_AVG_MS=5000
PROXY_PID=""
PROXY_LOG=""
PROXY_READY_FILE=""
PROXY_ENABLED=0
PROXY_STREAMING=0
PROXY_TLS_THROUGH_PROXY=0
PROXY_WALSENDER_SSL=0
PROXY_FREEZE_INJECTED=0
PROXY_FREEZE_WAIT_EVENT=""
PROXY_FREEZE_BLOCKED=0
PROXY_FREEZE_RESUMED=0
PROXY_FREEZE_ACKED=0
PROXY_FREEZE_ROWS=""
PROXY_FREEZE_STANDBY_OK=0
PROXY_DROP_INJECTED=0
PROXY_DROP_WAIT_EVENT=""
PROXY_DROP_BLOCKED=0
PROXY_DROP_LOCAL_ACKED=0
PROXY_OLD_PRIMARY_WRITABLE=0
PROXY_STANDBY_IN_RECOVERY=0
PROXY_AUTOMATIC_FAILOVER=0
PROXY_AUTOMATIC_FENCING=0
PROXY_RECONNECTED=0
PROXY_RESUME_ACKED=0
PROXY_DROP_ROWS=""
PROXY_ACKED_CHECKSUM=""
PROXY_CONNECTIONS=0
PROXY_LATENCY_ACKED=0
PROXY_LATENCY_MIN_MS="0"
PROXY_LATENCY_AVG_MS="0"
PROXY_LATENCY_P50_MS="0"
PROXY_LATENCY_P95_MS="0"
PROXY_LATENCY_P99_MS="0"
PROXY_LATENCY_MAX_MS="0"
PROXY_LATENCY_SUM=""
CERT_ROTATION=0
CERT_ROTATION_ENABLED=0
CERT_OLD_SERIAL=""
CERT_OLD_FINGERPRINT=""
CERT_OLD_NOT_AFTER=""
CERT_NEW_SERIAL=""
CERT_NEW_FINGERPRINT=""
CERT_NEW_NOT_AFTER=""
CERT_OLD_CA_FINGERPRINT=""
CERT_NEW_CA_FINGERPRINT=""
CERT_PEER_OLD_SERIAL=""
CERT_PEER_NEW_SERIAL=""
CERT_PEER_NEW_FINGERPRINT=""
CERT_PEER_NEW_NOT_AFTER=""
CERT_RELOAD_SIGNALED=0
CERT_OLD_CONN_PRESERVED=0
CERT_OLD_CONN_PID_SAME=0
CERT_OLD_CA_REJECTED=0
CERT_STANDBYS_RELOADED=0
CERT_WALSENDER_RECONNECTED=0
CERT_WALSENDER_SSL=0
CERT_SYNC_ACKED=0
CERT_ROWS_AFTER=""
CERT_CREDENTIAL_ROTATED=0
CERT_OLD_PASSWORD_REJECTED=0
CERT_NEW_PASSWORD_ACCEPTED=0
CERT_PASSFILE_MODE_0600=0
CERT_SECRET_LEAK_CHECKED=0
CERT_SECRET_LEAK_FOUND=0
PERSISTENT_CLIENT_PID=""
CASCADE=0
PROMOTION_CHAIN=0
CASCADE_PORT=${REPL_CASCADE_PORT:-55455}
CASCADE_ENABLED=0
CASCADE_ROWS=""
CASCADE_CHECKSUM=""
CASCADE_SYNC_PRIORITY=0
CASCADE_SYNC_STATE=""
CASCADE_SYNC_NAMES_IGNORED=0
CASCADE_PAUSE_WAIT_EVENT=""
CASCADE_PAUSE_RECEIVED=0
CASCADE_DEAD_STANDBY_ACKED=0
CASCADE_CAUGHT_UP=0
CASCADE_FOLLOWED_PROMOTION=0
CASCADE_FOLLOWED_TIMELINE=0
CASCADE_TLS_VERSION=""
CASCADE_WALSENDER_SSL=0
CASCADE_WALSENDER_TLS_VERSION=""
PROMOTION_CHAIN_ENABLED=0
CHAIN_REBUILT_FROM_PROMOTED=0
CHAIN_FIRST_TIMELINE=0
CHAIN_SECOND_TIMELINE=0
CHAIN_ACKED_ROWS=""
CHAIN_CHECKSUM=""
CHAIN_SYNC_STATE=""
CHAIN_COPIED_SYNC_BLOCKED=0
CHAIN_COPIED_SYNC_CLEARED=0
CHAIN_POST_PROMOTE_ROWS=0
CHAIN_POST_PROMOTE_SSL_VERSION=""
CHAIN_WALSENDER_SSL=0

PARTITION_FAILOVER=0
FAILOVER_FENCE_POLICY=${REPL_FAILOVER_FENCE_POLICY:-unfenced}
PARTITION_FAILOVER_ENABLED=0
TLS_CURRENT_PASSWORD=""
PF_FENCE_POLICY_ACTIVE=""
PF_OLD_PRIMARY_WRITABLE_WHILE_PARTITIONED=0
PF_OLD_PRIMARY_STOPPED_BEFORE_PROMOTION=0
PF_OLD_PRIMARY_WRITABLE_AFTER_PROMOTE=0
PF_LOCAL_ONLY_ROWS=""
PF_BLOCKED_WAIT_EVENT=""
PF_BLOCKED_CANCELED=0
PF_BLOCKED_LOCAL_COMMIT=0
PF_OLD_PRIMARY_TIMELINE=0
PF_PROMOTED_TIMELINE=0
PF_TIMELINE_DIVERGED=0
PF_ACKED_ROWS=""
PF_ACKED_CHECKSUM=""
PF_PROMOTED_ACKED_OK=0
PF_LOCAL_ONLY_ABSENT_ON_PROMOTED=0
PF_COPIED_SYNC_NAMES=""
PF_COPIED_SYNC_BLOCKED=0
PF_COPIED_SYNC_CLEARED=0
PF_COPIED_SYNC_LOCAL_COMMIT=0
PF_REBUILD_BASEBACKUP=0
PF_REBUILD_VERIFYBACKUP=0
PF_REJOIN_ASYNC_STATE=""
PF_REJOIN_TIMELINE_REPLACED=0
PF_REJOIN_CAUGHT_UP=0
PF_REJOIN_CHECKSUM=""
PF_REJOIN_SYNC_STATE=""
PF_REJOIN_SYNC_ROWS=""
PF_REJOIN_SYNC_CHECKSUM=""
PF_REJOIN_WALSENDER_SSL=0
PF_REJOIN_CATCHUP_TLS_VERSION=""
PF_SECOND_PROMOTION_TIMELINE=0
PF_SECOND_ACKED_ROWS=""
PF_SECOND_PROMOTED_ACKED_OK=0
PF_SECOND_PROMOTED_CHECKSUM=""
PF_SECOND_POST_PROMOTE_ROWS=0
PF_SECOND_LOCAL_ONLY_ABSENT=0
PF_SECOND_COPIED_SYNC_NAMES=""
PF_SECOND_COPIED_SYNC_BLOCKED=0
PF_SECOND_COPIED_SYNC_CLEARED=0
PF_SECOND_COPIED_SYNC_LOCAL_COMMIT=0
PF_SECOND_PROMOTE_POST_TLS_VERSION=""
PF_AUTOMATIC_FAILOVER=0
PF_AUTOMATIC_FENCING=0

PG_PSQL=""
PG_BASEBACKUP=""
PG_VERIFYBACKUP=""
PG_TOOLS_VERSION=""
PGRUST_POSTGRES=""
PGRUST_INITDB=""
REPLICA_POSTGRES=""
REPLICA_VERSION=""
PGRUST_SHARE=""
PGRUST_VERSION=""
PGRUST_INITDB_VERSION=""

RUN_DIR=""
STEPS_FILE=""
PENDING_CLIENT_PID=""
CURRENT_STEP=""
PRIMARY_VERSION_LINE=""

usage() {
    cat <<'EOF'
Usage: sync_replication_drill.sh [options]

Disposable live synchronous-replication drill: pgrust primary + two standbys
(pgrust by default, or official PG18 with --replica-flavor native) covering
synchronous_standby_names validation, FIRST priority takeover, ANY quorum,
remote_apply vs on with replay paused, SyncRep cancel, dead-standby blocking,
promotion RPO=0 for acked commits, clearing sync config on the promoted node,
optional --tls-scram TLS/SCRAM verification, 2PC (PREPARE/COMMIT PREPARED)
sync waits, a bounded concurrent high-load commit latency/throughput sanity
check, a bounded sustained soak with p50/p95/p99 latency plus standby
pause/reconnect/restart fault injection, optional cascading synchronous
standby (--cascade), and an optional repeated promotion/timeline chain
(--promotion-chain).

Options:
  --pg-bin DIR             Official PostgreSQL 18 bin dir with psql,
                           pg_basebackup, pg_verifybackup (or PG_BIN).
  --pgrust-bin DIR         Directory containing pgrust postgres and initdb.
  --pgrust-share-dir DIR   pgrust share/ directory containing postgres.bki.
  --primary-port PORT      Primary port (default 55452; 5432 is refused).
  --replica1-port PORT     First standby port (default 55453).
  --replica2-port PORT     Second standby port (default 55454).
  --work-dir DIR           Writable directory for disposable clusters.
  --report FILE            Write the JSON report to FILE (stdout gets it too).
  --timeout SEC            Wait timeout in seconds for sync/catch-up steps.
  --tls-scram              Disposable-only TLS + SCRAM drill: generate a
                           self-signed cert (SAN IP:127.0.0.1), hostssl +
                           scram-sha-256 with a mode-0600 passfile, reject
                           non-SSL TCP, and use sslmode=verify-full. Requires
                           openssl; no password is printed or passed in argv.
  --load-workers N         Concurrent commit workers for the bounded
                           high-load sync step (default 4, range 1..8).
  --load-commits N         Commits per worker (default 25, range 1..200;
                           workers*commits <= 1000).
  --soak-seconds N         Bounded sustained soak duration in seconds
                           (default 30; 0 disables; enabled range 5..120).
                           During the soak the sync standby is paused and then
                           killed/restarted to verify queued commits block and
                           release without losing acknowledged rows.
  --soak-workers N         Concurrent soak commit workers (default 4, 1..8).
  --replica-flavor FLAVOR  Standby flavor: pgrust (default) or native
                           (official PostgreSQL 18 postgres from --pg-bin).
                           native exercises pgrust primary -> native PG18
                           synchronous standby cross-flavor streaming.
  --cascade                Add cascading sync standby primary -> s1 -> s3:
                           s3 streams from s1; cascading walsender is never a
                           sync candidate (priority 0), acked rows reach s3,
                           remote_apply blocks on s1 replay while s3 can receive
                           received-not-replayed WAL, dead s3 does not block
                           primary sync commits, and s3 follows s1 promotion.
  --promotion-chain        After promotion to timeline 2, rebuild s3 from the
                           promoted s1 with pg_basebackup, attach it as a new
                           synchronous standby, write acked rows, promote s3
                           to timeline 3, verify rows/checksum/copied sync
                           config reset and TLS across the chain.
  --cascade-port PORT      Disposable third node port for --cascade /
                           --promotion-chain (default 55455; 5432 refused).
  --partition-proxy        Route sync standby s1 through a disposable TCP
                           proxy and run freeze/drop/reconnect/delay checks
                           (Perl core-module proxy; no kernel privileges; TLS
                           remains end-to-end).
  --proxy-port PORT        Disposable proxy listen port (default 55456; 5432
                           refused; distinct from server ports).
  --proxy-delay-ms N       Per-direction proxy delay in ms (default 20,
                           range 0..500); bounded commit latency is reported.
  --proxy-commits N        Bounded sync commits measured through the proxy
                           (default 20, range 1..200).
  --cert-rotation          Requires --tls-scram: rotate the disposable CA,
                           server cert/key and client trust bundle with
                           pg_reload_conf/SIGHUP, verify new serial/fingerprint/
                           not_after, old established sessions, walsender
                           reconnect, and SCRAM password/passfile rotation.
  --partition-failover     Requires --partition-proxy: add a fresh
                           partition-triggered failover/split-brain/rejoin
                           chain: acked sync rows preserved on promoted TLI2,
                           local-only old-primary rows excluded, inherited
                           sync names cleared, old primary rebuilt from
                           promoted s1 via official pg_basebackup, async then
                           sync rejoin, new sync rows, and second promotion
                           to timeline 3. Unfenced old-primary split-brain is
                           characterized, not resolved (no automatic
                           failover/fencing claim).
  --failover-fence-policy POLICY
                           Old-primary policy for --partition-failover:
                           unfenced (default; remains running/writable during
                           promotion) or stop (manually SIGSTOP before
                           promotion; manual policy, not automatic fencing).
  --keep                   Keep the disposable run directory on exit.
  --check                  Validate tools/versions/ports/work dir and print
                           the planned scenarios without starting a server or
                           creating temp directories.
  -h, --help               Show this help.

Notes:
  - Official PostgreSQL 18 tools (psql, pg_basebackup, pg_verifybackup) are
    required; pgrust release tarballs do not ship them.
  - pgrust promotion is experimental/gated elsewhere; this drill exercises it
    only on disposable clusters to verify synchronous-commit RPO=0 for acked
    commits and honest sync-state reset behavior. It is not production HA
    evidence: no fencing, no automatic failover, no quorum manager, no
    long-duration soak/network-partition/power-loss test. The bounded soak is
    a disposable safety/latency sanity check, not a production SLA/soak gate.
    Cascading synchronous standby is impossible by design (C sets cascading
    walsender sync priority 0); --cascade validates that boundary and cascaded
    streaming/sync behavior without claiming cascaded synchronous durability.
  - By default no passwords are used; disposable clusters use trust on
    127.0.0.1. With --tls-scram a random disposable SCRAM password is
    generated and kept only in a mode-0600 passfile inside the run dir.
  - This is disposable safety/semantics validation, not production HA,
    failover, fencing, quorum-manager, long-duration soak, or performance
    evidence.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s\n' "$*" >&2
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

while [ $# -gt 0 ]; do
    case "$1" in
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
        --replica1-port)
            need_value "$1" "$#"
            REPLICA1_PORT=$2
            shift 2
            ;;
        --replica1-port=*)
            REPLICA1_PORT=${1#*=}
            shift
            ;;
        --replica2-port)
            need_value "$1" "$#"
            REPLICA2_PORT=$2
            shift 2
            ;;
        --replica2-port=*)
            REPLICA2_PORT=${1#*=}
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
        --tls-scram)
            TLS_SCRAM=1
            shift
            ;;
        --load-workers)
            need_value "$1" "$#"
            LOAD_WORKERS=$2
            shift 2
            ;;
        --load-workers=*)
            LOAD_WORKERS=${1#*=}
            shift
            ;;
        --load-commits)
            need_value "$1" "$#"
            LOAD_COMMITS=$2
            shift 2
            ;;
        --load-commits=*)
            LOAD_COMMITS=${1#*=}
            shift
            ;;
        --soak-seconds)
            need_value "$1" "$#"
            SOAK_SECONDS=$2
            shift 2
            ;;
        --soak-seconds=*)
            SOAK_SECONDS=${1#*=}
            shift
            ;;
        --soak-workers)
            need_value "$1" "$#"
            SOAK_WORKERS=$2
            shift 2
            ;;
        --soak-workers=*)
            SOAK_WORKERS=${1#*=}
            shift
            ;;
        --replica-flavor)
            need_value "$1" "$#"
            REPLICA_FLAVOR=$2
            shift 2
            ;;
        --replica-flavor=*)
            REPLICA_FLAVOR=${1#*=}
            shift
            ;;
        --cascade)
            CASCADE=1
            shift
            ;;
        --promotion-chain)
            PROMOTION_CHAIN=1
            shift
            ;;
        --cascade-port)
            need_value "$1" "$#"
            CASCADE_PORT=$2
            shift 2
            ;;
        --cascade-port=*)
            CASCADE_PORT=${1#*=}
            shift
            ;;
        --partition-proxy)
            PARTITION_PROXY=1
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
        --proxy-delay-ms)
            need_value "$1" "$#"
            PROXY_DELAY_MS=$2
            shift 2
            ;;
        --proxy-delay-ms=*)
            PROXY_DELAY_MS=${1#*=}
            shift
            ;;
        --proxy-commits)
            need_value "$1" "$#"
            PROXY_LATENCY_COMMITS=$2
            shift 2
            ;;
        --proxy-commits=*)
            PROXY_LATENCY_COMMITS=${1#*=}
            shift
            ;;
        --cert-rotation)
            CERT_ROTATION=1
            shift
            ;;
        --partition-failover)
            PARTITION_FAILOVER=1
            shift
            ;;
        --failover-fence-policy)
            need_value "$1" "$#"
            FAILOVER_FENCE_POLICY=$2
            shift 2
            ;;
        --failover-fence-policy=*)
            FAILOVER_FENCE_POLICY=${1#*=}
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --check)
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
    ''|*[!0-9]*) usage_error "--timeout must be a positive integer" ;;
esac
if [ "$TIMEOUT" -lt 1 ] || [ "$TIMEOUT" -gt 600 ]; then
    usage_error "--timeout must be between 1 and 600 seconds"
fi
case "$LOAD_WORKERS" in
    ''|*[!0-9]*) usage_error "--load-workers must be an integer" ;;
esac
if [ "$LOAD_WORKERS" -lt 1 ] || [ "$LOAD_WORKERS" -gt 8 ]; then
    usage_error "--load-workers must be between 1 and 8"
fi
case "$LOAD_COMMITS" in
    ''|*[!0-9]*) usage_error "--load-commits must be an integer" ;;
esac
if [ "$LOAD_COMMITS" -lt 1 ] || [ "$LOAD_COMMITS" -gt 200 ]; then
    usage_error "--load-commits must be between 1 and 200"
fi
if [ $((LOAD_WORKERS * LOAD_COMMITS)) -gt 1000 ]; then
    usage_error "--load-workers * --load-commits must be <= 1000"
fi
case "$SOAK_SECONDS" in
    ''|*[!0-9]*) usage_error "--soak-seconds must be an integer" ;;
esac
if [ "$SOAK_SECONDS" -ne 0 ] && { [ "$SOAK_SECONDS" -lt 5 ] || [ "$SOAK_SECONDS" -gt 120 ]; }; then
    usage_error "--soak-seconds must be 0 (disabled) or between 5 and 120"
fi
case "$SOAK_WORKERS" in
    ''|*[!0-9]*) usage_error "--soak-workers must be an integer" ;;
esac
if [ "$SOAK_WORKERS" -lt 1 ] || [ "$SOAK_WORKERS" -gt 8 ]; then
    usage_error "--soak-workers must be between 1 and 8"
fi
case "$REPLICA_FLAVOR" in
    pgrust|native) ;;
    *) usage_error "--replica-flavor must be pgrust or native" ;;
esac
rc=0
validate_port "$CASCADE_PORT" || rc=$?
if [ "$rc" -eq 2 ]; then
    usage_error "cascade port 5432 is reserved; choose a private port"
elif [ "$rc" -ne 0 ]; then
    usage_error "cascade port '$CASCADE_PORT' must be an integer in 1024..65535"
fi
if [ "$TLS_SCRAM" -eq 1 ]; then
    TLS_MODE="self-signed-disposable"
    TLS_AUTH="scram-sha-256"
    TLS_SSLMODE="verify-full"
    if command -v openssl >/dev/null 2>&1; then
        OPENSSL_BIN=$(command -v openssl)
    else
        usage_error "--tls-scram requires openssl to generate a disposable self-signed CA/certificate/key"
    fi
fi
if [ "$CERT_ROTATION" -eq 1 ] && [ "$TLS_SCRAM" -ne 1 ]; then
    usage_error "--cert-rotation requires --tls-scram"
fi
if [ "$PARTITION_FAILOVER" -eq 1 ] && [ "$PARTITION_PROXY" -ne 1 ]; then
    usage_error "--partition-failover requires --partition-proxy"
fi
case "$FAILOVER_FENCE_POLICY" in
    unfenced|stop) ;;
    *) usage_error "--failover-fence-policy must be unfenced or stop" ;;
esac
case "$PROXY_DELAY_MS" in
    ''|*[!0-9]*) usage_error "--proxy-delay-ms must be an integer" ;;
esac
if [ "$PROXY_DELAY_MS" -lt 0 ] || [ "$PROXY_DELAY_MS" -gt 500 ]; then
    usage_error "--proxy-delay-ms must be between 0 and 500"
fi
case "$PROXY_LATENCY_COMMITS" in
    ''|*[!0-9]*) usage_error "--proxy-commits must be an integer" ;;
esac
if [ "$PROXY_LATENCY_COMMITS" -lt 1 ] || [ "$PROXY_LATENCY_COMMITS" -gt 200 ]; then
    usage_error "--proxy-commits must be between 1 and 200"
fi
if [ "$PARTITION_PROXY" -eq 1 ]; then
    rc=0
    validate_port "$PROXY_PORT" || rc=$?
    if [ "$rc" -eq 2 ]; then
        usage_error "proxy port 5432 is reserved; choose a private port"
    elif [ "$rc" -ne 0 ]; then
        usage_error "proxy port '$PROXY_PORT' must be an integer in 1024..65535"
    fi
fi

for spec in "primary:$PRIMARY_PORT" "replica1:$REPLICA1_PORT" "replica2:$REPLICA2_PORT"; do
    name=${spec%%:*}
    port=${spec#*:}
    rc=0
    validate_port "$port" || rc=$?
    if [ "$rc" -eq 2 ]; then
        usage_error "$name port 5432 is reserved; choose a private port"
    elif [ "$rc" -ne 0 ]; then
        usage_error "$name port '$port' must be an integer in 1024..65535"
    fi
done
if [ "$PRIMARY_PORT" = "$REPLICA1_PORT" ] || [ "$PRIMARY_PORT" = "$REPLICA2_PORT" ] || [ "$REPLICA1_PORT" = "$REPLICA2_PORT" ]; then
    usage_error "primary/replica1/replica2 ports must be distinct"
fi
if [ "$CASCADE" -eq 1 ] || [ "$PROMOTION_CHAIN" -eq 1 ]; then
    if [ "$CASCADE_PORT" = "$PRIMARY_PORT" ] || [ "$CASCADE_PORT" = "$REPLICA1_PORT" ] || [ "$CASCADE_PORT" = "$REPLICA2_PORT" ]; then
        usage_error "cascade port must be distinct from primary/replica1/replica2 ports"
    fi
fi
if [ "$PARTITION_PROXY" -eq 1 ]; then
    if [ "$PROXY_PORT" = "$PRIMARY_PORT" ] || [ "$PROXY_PORT" = "$REPLICA1_PORT" ] || [ "$PROXY_PORT" = "$REPLICA2_PORT" ]; then
        usage_error "proxy port must be distinct from primary/replica1/replica2 ports"
    fi
    if [ "$CASCADE" -eq 1 ] || [ "$PROMOTION_CHAIN" -eq 1 ]; then
        if [ "$PROXY_PORT" = "$CASCADE_PORT" ]; then
            usage_error "proxy port must be distinct from cascade port when enabled"
        fi
    fi
    if [ ! -f "$PROXY_SCRIPT" ]; then
        usage_error "partition proxy script not found: $PROXY_SCRIPT"
    fi
    if command -v perl >/dev/null 2>&1; then
        PERL_BIN=$(command -v perl)
    else
        usage_error "--partition-proxy requires perl (core IO::Socket::INET/IO::Select) for the disposable TCP proxy"
    fi
    if ! "$PERL_BIN" -MIO::Socket::INET -MIO::Select -MTime::HiRes -e 1 >/dev/null 2>&1; then
        usage_error "--partition-proxy requires perl core modules IO::Socket::INET, IO::Select, Time::HiRes"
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
        *" 18."*|*" 18 ") ;;
        *) usage_error "official PG$REQUIRED_PG_MAJOR required; '$label' reports: $version" ;;
    esac
    if [ "$label" = "psql" ]; then PG_TOOLS_VERSION=$version; fi
done

if [ -z "$PGRUST_BIN_DIR" ]; then
    if [ -n "${PGRUST_BIN:-}" ]; then
        PGRUST_BIN_DIR=$PGRUST_BIN
    else
        usage_error "--pgrust-bin (or PGRUST_BIN_DIR) is required"
    fi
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

if [ "$REPLICA_FLAVOR" = "native" ]; then
    if [ -n "$PG_BIN" ]; then
        REPLICA_POSTGRES="$PG_BIN/postgres"
    else
        REPLICA_POSTGRES=$(command -v postgres 2>/dev/null || true)
    fi
    if [ -z "$REPLICA_POSTGRES" ] || [ ! -f "$REPLICA_POSTGRES" ] || [ ! -x "$REPLICA_POSTGRES" ]; then
        usage_error "native --replica-flavor requires official PG$REQUIRED_PG_MAJOR postgres binary (set --pg-bin/PG_BIN)"
    fi
    REPLICA_VERSION=$("$REPLICA_POSTGRES" --version 2>&1 || true)
    case "$REPLICA_VERSION" in
        *pgrust*|*PGRUST*) usage_error "native --replica-flavor postgres at $REPLICA_POSTGRES is a pgrust binary: $REPLICA_VERSION" ;;
        *PostgreSQL*) ;;
        *) usage_error "native --replica-flavor postgres version not recognized: $REPLICA_VERSION" ;;
    esac
    case "$REPLICA_VERSION" in
        *" 18."*|*" 18 ") ;;
        *) usage_error "native --replica-flavor requires PostgreSQL $REQUIRED_PG_MAJOR; got: $REPLICA_VERSION" ;;
    esac
else
    REPLICA_POSTGRES=$PGRUST_POSTGRES
    REPLICA_VERSION=$PGRUST_VERSION
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf 'sync_replication_drill: check OK\n'
    printf 'pg_tools: %s\n' "$PG_TOOLS_VERSION"
    printf 'pgrust: %s\n' "$PGRUST_VERSION"
    printf 'pgrust_initdb: %s\n' "$PGRUST_INITDB_VERSION"
    printf 'pgrust_share: %s\n' "$PGRUST_SHARE"
    printf 'replica_flavor: %s (%s)\n' "$REPLICA_FLAVOR" "$REPLICA_VERSION"
    printf 'ports: primary=%s replica1=%s replica2=%s cascade=%s\n' "$PRIMARY_PORT" "$REPLICA1_PORT" "$REPLICA2_PORT" "$CASCADE_PORT"
    printf 'work_dir: %s\n' "$WORK_DIR"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        printf 'tls: enabled mode=%s auth=%s sslmode=%s\n' "$TLS_MODE" "$TLS_AUTH" "$TLS_SSLMODE"
    else
        printf 'tls: disabled (localhost trust)\n'
    fi
    printf 'load: workers=%s commits_per_worker=%s total=%s\n' "$LOAD_WORKERS" "$LOAD_COMMITS" "$((LOAD_WORKERS * LOAD_COMMITS))"
    if [ "$SOAK_SECONDS" -eq 0 ]; then
        printf 'soak: disabled\n'
    else
        printf 'soak: seconds=%s workers=%s fault_injection=pause+restart\n' "$SOAK_SECONDS" "$SOAK_WORKERS"
    fi
    if [ "$CASCADE" -eq 1 ]; then
        printf 'cascade: enabled port=%s cascading_standby=async-only\n' "$CASCADE_PORT"
    else
        printf 'cascade: disabled\n'
    fi
    if [ "$PROMOTION_CHAIN" -eq 1 ]; then
        printf 'promotion_chain: enabled rebuilt_from_promoted_timeline_2_to_3 port=%s\n' "$CASCADE_PORT"
    else
        printf 'promotion_chain: disabled\n'
    fi
    if [ "$PARTITION_PROXY" -eq 1 ]; then
        printf 'partition_proxy: enabled port=%s delay_ms=%s commits=%s transport=perl-core-tcp\n' "$PROXY_PORT" "$PROXY_DELAY_MS" "$PROXY_LATENCY_COMMITS"
    else
        printf 'partition_proxy: disabled\n'
    fi
    if [ "$PARTITION_FAILOVER" -eq 1 ]; then
        printf 'partition_failover: enabled fence_policy=%s requires_partition_proxy=1 rebuild_sync_rejoin=1 second_promotion_timeline=3\n' "$FAILOVER_FENCE_POLICY"
    else
        printf 'partition_failover: disabled\n'
    fi
    if [ "$CERT_ROTATION" -eq 1 ]; then
        printf 'cert_rotation: enabled ca_leaf_rotation=reload scram_password_passfile_rotation=reload\n'
    else
        printf 'cert_rotation: disabled\n'
    fi
    scenarios='config-validation priority-first-takeover quorum-any1-any2 remote-apply-replay-pause cancel-wait dead-standby promotion-rpo0 promoted-sync-reset tls-scram twophase-sync high-load-latency soak-sync-faults cross-flavor-standby'
    if [ "$PARTITION_PROXY" -eq 1 ]; then scenarios="$scenarios partition-proxy"; fi
    if [ "$PARTITION_FAILOVER" -eq 1 ]; then scenarios="$scenarios partition-failover"; fi
    if [ "$CERT_ROTATION" -eq 1 ]; then scenarios="$scenarios tls-cert-rotation"; fi
    if [ "$CASCADE" -eq 1 ]; then scenarios="$scenarios cascade-sync"; fi
    if [ "$PROMOTION_CHAIN" -eq 1 ]; then scenarios="$scenarios promotion-chain"; fi
    printf 'scenarios: %s\n' "$scenarios"
    exit 0
fi


record_step() {
    local name=$1
    local status=$2
    local detail=$3
    local secs=$4
    printf '%s\t%s\t%s\t%s\n' "$status" "$name" "$detail" "$secs" >> "$STEPS_FILE"
    info "[$status] $name ($secs s): $detail"
}

die() {
    record_step "${CURRENT_STEP:-drill}" "FAIL" "$1" 0
    exit 1
}


start_proxy() {
    local log=${PROXY_LOG:-$LOG_DIR/proxy.log}
    PROXY_LOG=$log
    PROXY_READY_FILE="$RUN_DIR/proxy.ready"
    rm -f "$PROXY_READY_FILE" "$PROXY_READY_FILE.tmp"
    "$PERL_BIN" "$PROXY_SCRIPT" --listen-host 127.0.0.1 --listen-port "$PROXY_PORT" \
        --target-host 127.0.0.1 --target-port "$PRIMARY_PORT" \
        --delay-ms "$PROXY_DELAY_MS" --log "$PROXY_LOG" \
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

generate_ca() {
    local ca_crt=$1 ca_key=$2 cn=$3 log=$4
    rm -f "$ca_crt" "$ca_key"
    "$OPENSSL_BIN" req -new -x509 -days 2 -nodes -newkey rsa:2048 \
        -keyout "$ca_key" -out "$ca_crt" -subj "/CN=$cn" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" >>"$log" 2>&1 || return 1
    chmod 600 "$ca_key"
    chmod 644 "$ca_crt"
}

generate_server_cert() {
    local crt=$1 key=$2 ca_crt=$3 ca_key=$4 serial=$5 days=$6 workdir=$7 log=$8
    local csr="$workdir/server-$serial.csr"
    local ext="$workdir/server-$serial.ext"
    cat > "$ext" <<'EOF'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1
EOF
    "$OPENSSL_BIN" req -new -nodes -newkey rsa:2048 -keyout "$key" -out "$csr" \
        -subj "/CN=127.0.0.1" >>"$log" 2>&1 || return 1
    "$OPENSSL_BIN" x509 -req -in "$csr" -CA "$ca_crt" -CAkey "$ca_key" \
        -set_serial "$serial" -days "$days" -extfile "$ext" -out "$crt" >>"$log" 2>&1 || return 1
    chmod 600 "$key"
    chmod 644 "$crt"
}

cert_serial() {
    "$OPENSSL_BIN" x509 -in "$1" -noout -serial 2>/dev/null | sed 's/^serial=//' || true
}

cert_fingerprint() {
    "$OPENSSL_BIN" x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//' || true
}

cert_not_after() {
    "$OPENSSL_BIN" x509 -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true
}

peer_cert_info() {
    local port=$1 label=$2
    local out="$RUN_DIR/tls/peer-$label.out"
    local pem="$RUN_DIR/tls/peer-$label.pem"
    local err="$RUN_DIR/tls/peer-$label.err"
    rm -f "$out" "$pem" "$err"
    timeout 15 "$OPENSSL_BIN" s_client -starttls postgres -connect "127.0.0.1:$port" \
        -CAfile "$TLS_CA" -verify_return_error -showcerts </dev/null >"$out" 2>"$err" || true
    awk '/-----BEGIN CERTIFICATE-----/{f=1} f{print} /-----END CERTIFICATE-----/{if(f) exit}' "$out" > "$pem"
    if [ ! -s "$pem" ]; then
        tail -n 30 "$err" >&2 || true
        return 1
    fi
    printf '%s|%s|%s\n' "$(cert_serial "$pem")" "$(cert_fingerprint "$pem")" "$(cert_not_after "$pem")"
}

wait_peer_cert_serial() {
    local port=$1 label=$2 expected_serial=$3 expected_fp=$4
    local end=$(( $(date +%s) + TIMEOUT ))
    local info s f
    while :; do
        info=$(peer_cert_info "$port" "$label" 2>/dev/null || true)
        if [ -n "$info" ]; then
            IFS='|' read -r s f _ <<EOF
$info
EOF
            if [ "$s" = "$expected_serial" ] && [ "$f" = "$expected_fp" ]; then
                printf '%s\n' "$info"
                return 0
            fi
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            return 1
        fi
        sleep 0.2
    done
}

persistent_client_start() {
    local in="$RUN_DIR/tls/persist.in"
    local out="$RUN_DIR/tls/persist.out"
    rm -f "$in" "$out"
    mkfifo "$in" "$out" || return 1
    if command -v stdbuf >/dev/null 2>&1; then
        "${CLIENT_ENV[@]}" stdbuf -oL -eL "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 \
            -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -d postgres -At \
            <"$in" >"$out" 2>&1 &
    else
        "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 \
            -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -d postgres -At \
            <"$in" >"$out" 2>&1 &
    fi
    PERSISTENT_CLIENT_PID=$!
    exec 7>"$in"
    exec 8<"$out"
    printf '\\echo __READY__\n' >&7
    local line=""
    while IFS= read -r -t 15 line <&8; do
        if [ "$line" = "__READY__" ]; then
            return 0
        fi
    done
    return 1
}

persistent_client_query() {
    local sql=$1
    local marker="__PC_DONE_$$_${RANDOM}__"
    local line out=""
    printf '%s\n\\echo %s\n' "$sql" "$marker" >&7
    while IFS= read -r -t 20 line <&8; do
        if [ "$line" = "$marker" ]; then
            printf '%s' "$out"
            return 0
        fi
        if [ -n "$out" ]; then
            out="$out
$line"
        else
            out=$line
        fi
    done
    return 1
}

persistent_client_stop() {
    # Do not attach 2>/dev/null to exec here: that would permanently redirect
    # the main shell's stderr for the rest of the drill.
    exec 7>&- || true
    exec 8<&- || true
    if [ -n "$PERSISTENT_CLIENT_PID" ]; then
        kill "$PERSISTENT_CLIENT_PID" 2>/dev/null || true
        wait "$PERSISTENT_CLIENT_PID" 2>/dev/null || true
        PERSISTENT_CLIENT_PID=""
    fi
}

file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || true
}


# ---------------------------------------------------------------------------
# Live drill
# ---------------------------------------------------------------------------

info "sync_replication_drill: $PGRUST_VERSION / $PGRUST_INITDB_VERSION / $PG_TOOLS_VERSION"
info "replica flavor: $REPLICA_FLAVOR ($REPLICA_VERSION)"
info "ports: primary=$PRIMARY_PORT replica1=$REPLICA1_PORT replica2=$REPLICA2_PORT"
if [ "$TLS_SCRAM" -eq 1 ]; then
    info "tls: enabled mode=$TLS_MODE auth=$TLS_AUTH sslmode=$TLS_SSLMODE (self-signed disposable CA/leaf + generated passfile in disposable run dir; secret not printed)"
else
    info "tls: disabled (localhost trust)"
fi
if [ "$PARTITION_PROXY" -eq 1 ]; then
    info "partition proxy: s1 upstream 127.0.0.1:$PROXY_PORT -> 127.0.0.1:$PRIMARY_PORT delay=${PROXY_DELAY_MS}ms/direction (perl core TCP proxy; no kernel privileges)"
fi
if [ "$PARTITION_FAILOVER" -eq 1 ]; then
    info "partition failover: fresh split-brain/rejoin phase fence_policy=$FAILOVER_FENCE_POLICY (unfenced split-brain characterization; no automatic failover/fencing)"
fi
if [ "$CERT_ROTATION" -eq 1 ]; then
    info "cert rotation: disposable CA/leaf + SCRAM passfile rotation via pg_reload_conf/SIGHUP"
fi

RUN_DIR=$(mktemp -d "$WORK_DIR/sync-rep-drill.XXXXXX")
STEPS_FILE="$RUN_DIR/steps.tsv"
: > "$STEPS_FILE"
PRIMARY_DATA="$RUN_DIR/primary"
R1_DATA="$RUN_DIR/r1"
R2_DATA="$RUN_DIR/r2"
R3_DATA="$RUN_DIR/r3"
SOCKET_DIR="$RUN_DIR/sock"
LOG_DIR="$RUN_DIR/logs"
mkdir -p "$PRIMARY_DATA" "$R1_DATA" "$R2_DATA" "$SOCKET_DIR" "$LOG_DIR"
PRIMARY_LOG="$LOG_DIR/primary.log"
R1_LOG="$LOG_DIR/r1.log"
R2_LOG="$LOG_DIR/r2.log"
R3_LOG="$LOG_DIR/r3.log"

export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
ulimit -s 65520 2>/dev/null || true

if [ "$TLS_SCRAM" -eq 1 ]; then
    mkdir -p "$RUN_DIR/tls" || die "cannot create TLS run subdirectory"
    TLS_CERT="$RUN_DIR/tls/server.crt"
    TLS_KEY="$RUN_DIR/tls/server.key"
    TLS_CA="$RUN_DIR/tls/ca.crt"
    TLS_CA_KEY="$RUN_DIR/tls/ca.key"
    TLS_PASSFILE="$RUN_DIR/tls/pgpass"
    info "generating disposable self-signed CA + server certificate (SAN IP:127.0.0.1)"
    if ! generate_ca "$TLS_CA" "$TLS_CA_KEY" "pgrust-drill-ca" "$RUN_DIR/tls/openssl.log"; then
        tail -n 40 "$RUN_DIR/tls/openssl.log" >&2 || true
        die "openssl failed to generate disposable TLS CA"
    fi
    if ! generate_server_cert "$TLS_CERT" "$TLS_KEY" "$TLS_CA" "$TLS_CA_KEY" "0x1001" 1 "$RUN_DIR/tls" "$RUN_DIR/tls/openssl.log"; then
        tail -n 40 "$RUN_DIR/tls/openssl.log" >&2 || true
        die "openssl failed to generate disposable TLS server certificate"
    fi
    TLS_PASSWORD=$("$OPENSSL_BIN" rand -hex 16) || die "cannot generate disposable TLS/SCRAM password"
    TLS_CURRENT_PASSWORD=$TLS_PASSWORD
    if [ "$CERT_ROTATION" -eq 1 ]; then
        TLS_OLD_PASSWORD=$TLS_PASSWORD
    fi
    umask 077
    printf '127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n' \
        "$PRIMARY_PORT" "$TLS_ROLE" "$TLS_PASSWORD" \
        "$REPLICA1_PORT" "$TLS_ROLE" "$TLS_PASSWORD" \
        "$REPLICA2_PORT" "$TLS_ROLE" "$TLS_PASSWORD" \
        "$CASCADE_PORT" "$TLS_ROLE" "$TLS_PASSWORD" >"$TLS_PASSFILE" || die "cannot write disposable passfile"
    if [ "$PARTITION_PROXY" -eq 1 ]; then
        printf '127.0.0.1:%s:*:%s:%s\n' "$PROXY_PORT" "$TLS_ROLE" "$TLS_PASSWORD" >>"$TLS_PASSFILE" \
            || die "cannot add partition-proxy port to disposable passfile"
    fi
    chmod 600 "$TLS_PASSFILE"
    CLIENT_USER=$TLS_ROLE
    CLIENT_ENV=(env PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" PGCONNECT_TIMEOUT=10)
else
    CLIENT_USER=postgres
    CLIENT_ENV=(env PGCONNECT_TIMEOUT=10)
fi

socket_psql() {
    local port=$1
    shift
    "$PG_PSQL" -X -v ON_ERROR_STOP=1 -h "$SOCKET_DIR" -p "$port" -U postgres -d postgres -At "$@"
}
client_psql() {
    local port=$1
    shift
    "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" -U "$CLIENT_USER" -d postgres -At "$@"
}
p_sql() {
    client_psql "$PRIMARY_PORT" "$@"
}
r1_sql() {
    client_psql "$REPLICA1_PORT" "$@"
}
r2_sql() {
    client_psql "$REPLICA2_PORT" "$@"
}
r3_sql() {
    client_psql "$CASCADE_PORT" "$@"
}

conninfo_value() {
    local v=$1
    v=${v//\\/\\\\}
    v=${v//\'/\\\'}
    printf "'%s'" "$v"
}

# shellcheck disable=SC2329
json_bool() {
    if [ "$1" -eq 1 ]; then printf 'true'; else printf 'false'; fi
}

now_epoch_ms() {
    local ns
    ns=$(date +%s%N 2>/dev/null || true)
    case "$ns" in
        ''|*[!0-9]*) printf '%s000\n' "$(date +%s)" ;;
        *) printf '%s\n' "$((ns / 1000000))" ;;
    esac
}

now_ns() {
    local ns
    ns=$(date +%s%N 2>/dev/null || true)
    case "$ns" in
        ''|*[!0-9]*) printf '%s000000000\n' "$(date +%s)" ;;
        *) printf '%s\n' "$ns" ;;
    esac
}

soak_worker() {
    local w=$1
    local out=$2
    local end_epoch=$3
    local base=$(( 200000 + (w - 1) * 100000 ))
    local seq=0 id t0 t1 line ready=0 tag_seen=0 done_seen=0
    local in_fifo="$RUN_DIR/soak_w${w}.in"
    local out_fifo="$RUN_DIR/soak_w${w}.out"
    local psql_pid=""
    mkfifo "$in_fifo" "$out_fifo" || return 1
    if command -v stdbuf >/dev/null 2>&1; then
        "${CLIENT_ENV[@]}" stdbuf -oL -eL "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -d postgres -At <"$in_fifo" >"$out_fifo" 2>&1 &
    else
        "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -d postgres -At <"$in_fifo" >"$out_fifo" 2>&1 &
    fi
    psql_pid=$!
    printf '%s\n' "$psql_pid" > "$RUN_DIR/soak_w${w}.pid"
    exec 3>"$in_fifo"
    exec 4<"$out_fifo"
    printf 'SET synchronous_commit=on;\n\\timing on\n\\echo __READY__\n' >&3
    while IFS= read -r -t 30 line <&4; do
        if [ "$line" = "__READY__" ]; then ready=1; break; fi
    done
    if [ "$ready" -ne 1 ]; then
        printf 'ERROR worker %s init failed (last=%s)\n' "$w" "$line" >&2
        exec 3>&- 2>/dev/null || true
        kill "$psql_pid" 2>/dev/null || true
        return 1
    fi
    while :; do
        t0=$(now_ns)
        if [ "$(date +%s)" -ge "$end_epoch" ]; then break; fi
        seq=$((seq + 1))
        id=$((base + seq))
        printf "INSERT INTO sync_drill_items VALUES (%s, 'soak_w%s_i%s');\n" "$id" "$w" "$seq" >&3 || {
            printf 'ERROR worker %s write failed seq=%s\n' "$w" "$seq" >&2
            exec 3>&- 2>/dev/null || true
            kill "$psql_pid" 2>/dev/null || true
            return 1
        }
        printf '\\echo __DONE__\n' >&3 || {
            printf 'ERROR worker %s marker write failed seq=%s\n' "$w" "$seq" >&2
            exec 3>&- 2>/dev/null || true
            kill "$psql_pid" 2>/dev/null || true
            return 1
        }
        tag_seen=0
        done_seen=0
        while IFS= read -r -t 60 line <&4; do
            case "$line" in
                "__DONE__") done_seen=1; break ;;
                "INSERT 0 1") tag_seen=1 ;;
            esac
        done
        if [ "$done_seen" -ne 1 ] || [ "$tag_seen" -ne 1 ]; then
            printf 'ERROR worker %s commit seq=%s failed (done=%s tag=%s last=%s)\n' "$w" "$seq" "$done_seen" "$tag_seen" "$line" >&2
            exec 3>&- 2>/dev/null || true
            kill "$psql_pid" 2>/dev/null || true
            return 1
        fi
        t1=$(now_ns)
        printf '%s\t%s\n' "$id" "$((t1 - t0))" >>"$out"
    done
    printf '\\q\n' >&3 2>/dev/null || true
    exec 3>&- 2>/dev/null || true
    wait "$psql_pid" 2>/dev/null || true
    exec 4<&- 2>/dev/null || true
    return 0
}

pids_of() {
    # Match processes whose command line contains the data dir and all of
    # their descendants (native PG children rewrite argv to e.g.
    # "postgres: walreceiver ..." without the data dir path, so matching argv
    # alone would only stop the postmaster and leave the walreceiver acking).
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

# shellcheck disable=SC2329
json_escape() {
    printf '%s' "$1" | tr '\n\t' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

now_ms() {
    date +%s
}

# shellcheck disable=SC2329
write_report() {
    local rc=$1
    local status="FAIL"
    local first=1
    if [ "$rc" -eq 0 ]; then status="PASS"; fi
    {
        printf '{\n'
        printf '  "drill": "sync_replication",\n'
        printf '  "status": "%s",\n' "$status"
        printf '  "exit_code": %s,\n' "$rc"
        printf '  "pg_tools_version": "%s",\n' "$(json_escape "$PG_TOOLS_VERSION")"
        printf '  "pgrust_version": "%s",\n' "$(json_escape "$PGRUST_VERSION")"
        printf '  "primary_version_line": "%s",\n' "$(json_escape "${PRIMARY_VERSION_LINE:-}")"
        printf '  "replica_flavor": "%s",\n' "$(json_escape "$REPLICA_FLAVOR")"
        printf '  "replica_version": "%s",\n' "$(json_escape "$REPLICA_VERSION")"
        printf '  "production_supported": false,\n'
        printf '  "ports": {"primary": %s, "replica1": %s, "replica2": %s, "cascade": %s},\n' "$PRIMARY_PORT" "$REPLICA1_PORT" "$REPLICA2_PORT" "$CASCADE_PORT"
        printf '  "tls": {"enabled": %s, "mode": "%s", "auth": "%s", "sslmode": "%s", "nonssl_rejected": %s, "client_ssl_version": "%s", "replica1_client_ssl_version": "%s", "replica2_client_ssl_version": "%s", "walsender_ssl": %s, "walsender_tls_version": "%s", "post_promote_ssl_version": "%s"},\n' \
            "$(json_bool "$TLS_SCRAM")" "$(json_escape "$TLS_MODE")" "$(json_escape "$TLS_AUTH")" \
            "$(json_escape "$TLS_SSLMODE")" "$(json_bool "$TLS_NONSSL_REJECTED")" \
            "$(json_escape "$TLS_CLIENT_VERSION")" "$(json_escape "$TLS_REPLICA1_CLIENT_VERSION")" \
            "$(json_escape "$TLS_REPLICA2_CLIENT_VERSION")" "$(json_bool "$TLS_WALSENDER_SSL")" \
            "$(json_escape "$TLS_WALSENDER_TLS_VERSION")" "$(json_escape "$TLS_POST_PROMOTE_VERSION")"
        printf '  "two_phase": {"prepare_waited": %s, "prepare_wait_event": "%s", "commit_prepared_waited": %s, "commit_prepared_wait_event": "%s", "dead_standby_waited": %s, "rows_applied": %s},\n' \
            "$(json_bool "$TWOPHASE_PREPARE_WAITED")" "$(json_escape "$TWOPHASE_PREPARE_WAIT_EVENT")" \
            "$(json_bool "$TWOPHASE_COMMIT_WAITED")" "$(json_escape "$TWOPHASE_COMMIT_WAIT_EVENT")" \
            "$(json_bool "$TWOPHASE_DEAD_STANDBY_WAITED")" "$TWOPHASE_ROWS"
        printf '  "high_load": {"workers": %s, "commits_per_worker": %s, "total_commits": %s, "acked_commits": %s, "elapsed_ms": %s, "commits_per_second": %s, "latency_ms_min": %s, "latency_ms_avg": %s, "latency_ms_p95": %s, "latency_ms_max": %s, "avg_latency_threshold_ms": %s, "bounded_timeout_seconds": %s, "all_rows_present_primary": %s, "all_rows_present_standby": %s, "sync_standby_state": "%s"},\n' \
            "$LOAD_WORKERS" "$LOAD_COMMITS" "$((LOAD_WORKERS * LOAD_COMMITS))" "$LOAD_ACKED" \
            "$LOAD_ELAPSED_MS" "$LOAD_COMMITS_PER_SEC" "$LOAD_MIN_MS" "$LOAD_AVG_MS" \
            "$LOAD_P95_MS" "$LOAD_MAX_MS" "$LOAD_MAX_AVG_MS" "$((TIMEOUT * 2))" \
            "$(json_bool "$LOAD_ALL_PRIMARY")" "$(json_bool "$LOAD_ALL_STANDBY")" "$(json_escape "$LOAD_SYNC_STATE")"
        printf '  "soak": {"enabled": %s, "requested_seconds": %s, "workers": %s, "acked_commits": %s, "elapsed_ms": %s, "commits_per_second": %s, "latency_ms_min": %s, "latency_ms_avg": %s, "latency_ms_p50": %s, "latency_ms_p95": %s, "latency_ms_p99": %s, "latency_ms_max": %s, "avg_latency_threshold_ms": %s, "all_rows_present_primary": %s, "all_rows_present_standby": %s, "sync_standby_state": "%s", "worker_errors": %s, "standby_pause_injected": %s, "standby_restart_injected": %s, "queued_waiters_during_pause": %s, "queued_waiters_during_restart": %s, "queued_released": %s, "statement_timeout_ignored": %s},\n' \
            "$(json_bool "$SOAK_ENABLED")" "$SOAK_SECONDS" "$SOAK_WORKERS" "$SOAK_ACKED" \
            "$SOAK_ELAPSED_MS" "$SOAK_COMMITS_PER_SEC" "$SOAK_MIN_MS" "$SOAK_AVG_MS" \
            "$SOAK_P50_MS" "$SOAK_P95_MS" "$SOAK_P99_MS" "$SOAK_MAX_MS" "$SOAK_MAX_AVG_MS" \
            "$(json_bool "$SOAK_ALL_PRIMARY")" "$(json_bool "$SOAK_ALL_STANDBY")" "$(json_escape "$SOAK_SYNC_STATE")" \
            "$SOAK_ERRORS" "$(json_bool "$SOAK_PAUSE_INJECTED")" "$(json_bool "$SOAK_RESTART_INJECTED")" \
            "$SOAK_PAUSE_WAITERS" "$SOAK_RESTART_WAITERS" "$(json_bool "$SOAK_QUEUED_RELEASED")" \
            "$(json_bool "$SOAK_STATEMENT_TIMEOUT_IGNORED")"
        printf '  "cascade": {"enabled": %s, "rows": "%s", "checksum": "%s", "standby_sync_priority": %s, "standby_sync_state": "%s", "sync_names_on_standby_ignored": %s, "remote_apply_wait_event": "%s", "cascade_received_while_upstream_replay_paused": %s, "dead_cascade_async_commit_acked": %s, "caught_up": %s, "followed_promotion": %s, "followed_timeline": %s, "client_ssl_version": "%s", "walsender_ssl": %s, "walsender_tls_version": "%s"},\n' \
            "$(json_bool "$CASCADE_ENABLED")" "$(json_escape "$CASCADE_ROWS")" "$(json_escape "$CASCADE_CHECKSUM")" \
            "$CASCADE_SYNC_PRIORITY" "$(json_escape "$CASCADE_SYNC_STATE")" "$(json_bool "$CASCADE_SYNC_NAMES_IGNORED")" \
            "$(json_escape "$CASCADE_PAUSE_WAIT_EVENT")" "$(json_bool "$CASCADE_PAUSE_RECEIVED")" \
            "$(json_bool "$CASCADE_DEAD_STANDBY_ACKED")" "$(json_bool "$CASCADE_CAUGHT_UP")" \
            "$(json_bool "$CASCADE_FOLLOWED_PROMOTION")" "$CASCADE_FOLLOWED_TIMELINE" \
            "$(json_escape "$CASCADE_TLS_VERSION")" "$(json_bool "$CASCADE_WALSENDER_SSL")" \
            "$(json_escape "$CASCADE_WALSENDER_TLS_VERSION")"
        printf '  "promotion_chain": {"enabled": %s, "rebuilt_from_promoted": %s, "first_timeline": %s, "second_timeline": %s, "acked_rows": "%s", "checksum": "%s", "sync_standby_state": "%s", "copied_sync_blocked": %s, "copied_sync_cleared": %s, "post_promote_rows": %s, "walsender_ssl": %s, "post_promote_ssl_version": "%s"},\n' \
            "$(json_bool "$PROMOTION_CHAIN_ENABLED")" "$(json_bool "$CHAIN_REBUILT_FROM_PROMOTED")" \
            "$CHAIN_FIRST_TIMELINE" "$CHAIN_SECOND_TIMELINE" "$(json_escape "$CHAIN_ACKED_ROWS")" \
            "$(json_escape "$CHAIN_CHECKSUM")" "$(json_escape "$CHAIN_SYNC_STATE")" \
            "$(json_bool "$CHAIN_COPIED_SYNC_BLOCKED")" "$(json_bool "$CHAIN_COPIED_SYNC_CLEARED")" \
            "$CHAIN_POST_PROMOTE_ROWS" "$(json_bool "$CHAIN_WALSENDER_SSL")" \
            "$(json_escape "$CHAIN_POST_PROMOTE_SSL_VERSION")"
        printf '  "partition_proxy": {"enabled": %s, "port": %s, "delay_ms": %s, "streaming_through_proxy": %s, "tls_through_proxy": %s, "walsender_ssl": %s, "freeze_injected": %s, "freeze_wait_event": "%s", "freeze_blocked": %s, "freeze_resumed": %s, "freeze_acked": %s, "freeze_rows": "%s", "freeze_standby_ok": %s, "drop_injected": %s, "drop_wait_event": "%s", "drop_blocked": %s, "drop_local_acked": %s, "old_primary_writable_while_partitioned": %s, "standby_still_in_recovery": %s, "automatic_failover": %s, "automatic_fencing": %s, "reconnected": %s, "resume_acked": %s, "drop_rows": "%s", "acked_checksum": "%s", "connections_accepted": %s, "latency_commits": %s, "latency_ms_min": %s, "latency_ms_avg": %s, "latency_ms_p50": %s, "latency_ms_p95": %s, "latency_ms_p99": %s, "latency_ms_max": %s, "latency_sanity_bound_ms": %s, "latency_rows_checksum": "%s"},\n' \
            "$(json_bool "$PROXY_ENABLED")" "$PROXY_PORT" "$PROXY_DELAY_MS" \
            "$(json_bool "$PROXY_STREAMING")" "$(json_bool "$PROXY_TLS_THROUGH_PROXY")" \
            "$(json_bool "$PROXY_WALSENDER_SSL")" "$(json_bool "$PROXY_FREEZE_INJECTED")" \
            "$(json_escape "$PROXY_FREEZE_WAIT_EVENT")" "$(json_bool "$PROXY_FREEZE_BLOCKED")" \
            "$(json_bool "$PROXY_FREEZE_RESUMED")" "$(json_bool "$PROXY_FREEZE_ACKED")" \
            "$(json_escape "$PROXY_FREEZE_ROWS")" "$(json_bool "$PROXY_FREEZE_STANDBY_OK")" \
            "$(json_bool "$PROXY_DROP_INJECTED")" "$(json_escape "$PROXY_DROP_WAIT_EVENT")" \
            "$(json_bool "$PROXY_DROP_BLOCKED")" "$(json_bool "$PROXY_DROP_LOCAL_ACKED")" \
            "$(json_bool "$PROXY_OLD_PRIMARY_WRITABLE")" "$(json_bool "$PROXY_STANDBY_IN_RECOVERY")" \
            "$(json_bool "$PROXY_AUTOMATIC_FAILOVER")" "$(json_bool "$PROXY_AUTOMATIC_FENCING")" \
            "$(json_bool "$PROXY_RECONNECTED")" "$(json_bool "$PROXY_RESUME_ACKED")" \
            "$(json_escape "$PROXY_DROP_ROWS")" "$(json_escape "$PROXY_ACKED_CHECKSUM")" \
            "$PROXY_CONNECTIONS" "$PROXY_LATENCY_ACKED" "$PROXY_LATENCY_MIN_MS" \
            "$PROXY_LATENCY_AVG_MS" "$PROXY_LATENCY_P50_MS" "$PROXY_LATENCY_P95_MS" \
            "$PROXY_LATENCY_P99_MS" "$PROXY_LATENCY_MAX_MS" "$PROXY_MAX_AVG_MS" \
            "$(json_escape "$PROXY_LATENCY_SUM")"
        printf '  "partition_failover": {"enabled": %s, "fence_policy": "%s", "automatic_failover": %s, "automatic_fencing": %s, "old_primary_writable_while_partitioned": %s, "old_primary_stopped_before_promotion": %s, "old_primary_writable_after_promote": %s, "local_only_rows": "%s", "blocked_wait_event": "%s", "blocked_canceled": %s, "blocked_local_commit_after_cancel": %s, "old_primary_timeline": %s, "promoted_timeline": %s, "timeline_diverged": %s, "acked_rows": "%s", "acked_checksum": "%s", "promoted_acked_ok": %s, "local_only_absent_on_promoted": %s, "copied_sync_names": "%s", "copied_sync_blocked": %s, "copied_sync_cleared": %s, "copied_sync_local_commit_after_cancel": %s, "rebuild_basebackup": %s, "rebuild_verifybackup": %s, "rejoin_async_state": "%s", "rejoin_timeline_replaced": %s, "rejoin_caught_up": %s, "rejoin_checksum": "%s", "rejoin_sync_state": "%s", "rejoin_sync_rows": "%s", "rejoin_sync_checksum": "%s", "rejoin_walsender_ssl": %s, "rejoin_catchup_tls_version": "%s", "second_promotion_timeline": %s, "second_acked_rows": "%s", "second_promoted_acked_ok": %s, "second_promoted_checksum": "%s", "second_post_promote_rows": %s, "second_local_only_absent": %s, "second_copied_sync_names": "%s", "second_copied_sync_blocked": %s, "second_copied_sync_cleared": %s, "second_copied_sync_local_commit_after_cancel": %s, "second_promote_post_tls_version": "%s"},\n' \
            "$(json_bool "$PARTITION_FAILOVER_ENABLED")" "$(json_escape "$PF_FENCE_POLICY_ACTIVE")" \
            "$(json_bool "$PF_AUTOMATIC_FAILOVER")" "$(json_bool "$PF_AUTOMATIC_FENCING")" \
            "$(json_bool "$PF_OLD_PRIMARY_WRITABLE_WHILE_PARTITIONED")" \
            "$(json_bool "$PF_OLD_PRIMARY_STOPPED_BEFORE_PROMOTION")" \
            "$(json_bool "$PF_OLD_PRIMARY_WRITABLE_AFTER_PROMOTE")" \
            "$(json_escape "$PF_LOCAL_ONLY_ROWS")" "$(json_escape "$PF_BLOCKED_WAIT_EVENT")" \
            "$(json_bool "$PF_BLOCKED_CANCELED")" "$(json_bool "$PF_BLOCKED_LOCAL_COMMIT")" \
            "$PF_OLD_PRIMARY_TIMELINE" \
            "$PF_PROMOTED_TIMELINE" "$(json_bool "$PF_TIMELINE_DIVERGED")" \
            "$(json_escape "$PF_ACKED_ROWS")" "$(json_escape "$PF_ACKED_CHECKSUM")" \
            "$(json_bool "$PF_PROMOTED_ACKED_OK")" "$(json_bool "$PF_LOCAL_ONLY_ABSENT_ON_PROMOTED")" \
            "$(json_escape "$PF_COPIED_SYNC_NAMES")" "$(json_bool "$PF_COPIED_SYNC_BLOCKED")" \
            "$(json_bool "$PF_COPIED_SYNC_CLEARED")" "$(json_bool "$PF_COPIED_SYNC_LOCAL_COMMIT")" \
            "$(json_bool "$PF_REBUILD_BASEBACKUP")" \
            "$(json_bool "$PF_REBUILD_VERIFYBACKUP")" "$(json_escape "$PF_REJOIN_ASYNC_STATE")" \
            "$(json_bool "$PF_REJOIN_TIMELINE_REPLACED")" "$(json_bool "$PF_REJOIN_CAUGHT_UP")" \
            "$(json_escape "$PF_REJOIN_CHECKSUM")" "$(json_escape "$PF_REJOIN_SYNC_STATE")" \
            "$(json_escape "$PF_REJOIN_SYNC_ROWS")" "$(json_escape "$PF_REJOIN_SYNC_CHECKSUM")" \
            "$(json_bool "$PF_REJOIN_WALSENDER_SSL")" "$(json_escape "$PF_REJOIN_CATCHUP_TLS_VERSION")" \
            "$PF_SECOND_PROMOTION_TIMELINE" "$(json_escape "$PF_SECOND_ACKED_ROWS")" \
            "$(json_bool "$PF_SECOND_PROMOTED_ACKED_OK")" \
            "$(json_escape "$PF_SECOND_PROMOTED_CHECKSUM")" "$PF_SECOND_POST_PROMOTE_ROWS" \
            "$(json_bool "$PF_SECOND_LOCAL_ONLY_ABSENT")" \
            "$(json_escape "$PF_SECOND_COPIED_SYNC_NAMES")" \
            "$(json_bool "$PF_SECOND_COPIED_SYNC_BLOCKED")" \
            "$(json_bool "$PF_SECOND_COPIED_SYNC_CLEARED")" \
            "$(json_bool "$PF_SECOND_COPIED_SYNC_LOCAL_COMMIT")" \
            "$(json_escape "$PF_SECOND_PROMOTE_POST_TLS_VERSION")"
        printf '  "cert_rotation": {"enabled": %s, "old_serial": "%s", "old_fingerprint_sha256": "%s", "old_not_after": "%s", "new_serial": "%s", "new_fingerprint_sha256": "%s", "new_not_after": "%s", "old_ca_fingerprint_sha256": "%s", "new_ca_fingerprint_sha256": "%s", "peer_old_serial": "%s", "peer_new_serial": "%s", "peer_new_fingerprint_sha256": "%s", "peer_new_not_after": "%s", "reload_signaled": %s, "old_connection_preserved": %s, "old_connection_pid_same": %s, "old_ca_rejected": %s, "standbys_reloaded": %s, "walsender_reconnected": %s, "walsender_ssl": %s, "sync_acked_after_rotation": %s, "rows_after_rotation": "%s", "credential_rotated": %s, "old_password_rejected": %s, "new_password_accepted": %s, "passfile_mode_0600": %s, "secret_leak_checked": %s, "secret_leak_found": %s},\n' \
            "$(json_bool "$CERT_ROTATION_ENABLED")" "$(json_escape "$CERT_OLD_SERIAL")" \
            "$(json_escape "$CERT_OLD_FINGERPRINT")" "$(json_escape "$CERT_OLD_NOT_AFTER")" \
            "$(json_escape "$CERT_NEW_SERIAL")" "$(json_escape "$CERT_NEW_FINGERPRINT")" \
            "$(json_escape "$CERT_NEW_NOT_AFTER")" "$(json_escape "$CERT_OLD_CA_FINGERPRINT")" \
            "$(json_escape "$CERT_NEW_CA_FINGERPRINT")" "$(json_escape "$CERT_PEER_OLD_SERIAL")" \
            "$(json_escape "$CERT_PEER_NEW_SERIAL")" "$(json_escape "$CERT_PEER_NEW_FINGERPRINT")" \
            "$(json_escape "$CERT_PEER_NEW_NOT_AFTER")" "$(json_bool "$CERT_RELOAD_SIGNALED")" \
            "$(json_bool "$CERT_OLD_CONN_PRESERVED")" "$(json_bool "$CERT_OLD_CONN_PID_SAME")" \
            "$(json_bool "$CERT_OLD_CA_REJECTED")" "$(json_bool "$CERT_STANDBYS_RELOADED")" \
            "$(json_bool "$CERT_WALSENDER_RECONNECTED")" "$(json_bool "$CERT_WALSENDER_SSL")" \
            "$(json_bool "$CERT_SYNC_ACKED")" "$(json_escape "$CERT_ROWS_AFTER")" \
            "$(json_bool "$CERT_CREDENTIAL_ROTATED")" "$(json_bool "$CERT_OLD_PASSWORD_REJECTED")" \
            "$(json_bool "$CERT_NEW_PASSWORD_ACCEPTED")" "$(json_bool "$CERT_PASSFILE_MODE_0600")" \
            "$(json_bool "$CERT_SECRET_LEAK_CHECKED")" "$(json_bool "$CERT_SECRET_LEAK_FOUND")"
        printf '  "steps": [\n'
        if [ -f "$STEPS_FILE" ]; then
            while IFS='	' read -r s_status s_name s_detail s_secs; do
                if [ "$first" -eq 0 ]; then printf ',\n'; fi
                first=0
                printf '    {"name": "%s", "status": "%s", "detail": "%s", "seconds": %s}' \
                    "$(json_escape "$s_name")" "$(json_escape "$s_status")" \
                    "$(json_escape "$s_detail")" "${s_secs:-0}"
            done < "$STEPS_FILE"
        fi
        printf '\n  ]\n}\n'
    }
}

# shellcheck disable=SC2329
cleanup() {
    local rc=$?
    set +e
    if [ -n "$PENDING_CLIENT_PID" ]; then
        kill "$PENDING_CLIENT_PID" 2>/dev/null || true
        wait "$PENDING_CLIENT_PID" 2>/dev/null || true
    fi
    if [ -n "$PERSISTENT_CLIENT_PID" ]; then
        kill "$PERSISTENT_CLIENT_PID" 2>/dev/null || true
        wait "$PERSISTENT_CLIENT_PID" 2>/dev/null || true
        PERSISTENT_CLIENT_PID=""
    fi
    if [ -n "$PROXY_PID" ]; then
        kill -CONT "$PROXY_PID" 2>/dev/null || true
        kill -KILL "$PROXY_PID" 2>/dev/null || true
        wait "$PROXY_PID" 2>/dev/null || true
        PROXY_PID=""
    fi
    for spid in "${SOAK_PIDS[@]:-}"; do
        if [ -n "$spid" ]; then
            kill "$spid" 2>/dev/null || true
            wait "$spid" 2>/dev/null || true
        fi
    done
    if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
        for spidfile in "$RUN_DIR"/soak_w*.pid; do
            if [ -f "$spidfile" ]; then
                spid=$(cat "$spidfile" 2>/dev/null || true)
                if [ -n "$spid" ]; then kill "$spid" 2>/dev/null || true; fi
            fi
        done
    fi
    if [ -n "$RUN_DIR" ]; then
        cont_tree "$R1_DATA" 2>/dev/null || true
        cont_tree "$R2_DATA" 2>/dev/null || true
        cont_tree "$R3_DATA" 2>/dev/null || true
        cont_tree "$PRIMARY_DATA" 2>/dev/null || true
        term_tree "$R3_DATA" 2>/dev/null || true
        term_tree "$R2_DATA" 2>/dev/null || true
        term_tree "$R1_DATA" 2>/dev/null || true
        term_tree "$PRIMARY_DATA" 2>/dev/null || true
        write_report "$rc" > "$RUN_DIR/report.json" 2>/dev/null || true
        if [ -n "$REPORT_FILE" ]; then
            write_report "$rc" > "$REPORT_FILE" 2>/dev/null || true
        fi
        write_report "$rc" || true
        if [ "$KEEP" -eq 1 ]; then
            info "kept run directory: $RUN_DIR"
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT

wait_for_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(p_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_for_r1_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(r1_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_for_r2_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(r2_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
}

wait_for_r3_sql() {
    local desc=$1
    local timeout=$2
    local sql=$3
    local expected=$4
    local end=$(( $(date +%s) + timeout ))
    local v=""
    while :; do
        v=$(r3_sql -c "$sql" 2>/dev/null || true)
        if [ "$v" = "$expected" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$end" ]; then
            die "timed out waiting for $desc (last='$v', expected='$expected')"
        fi
        sleep 0.25
    done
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

start_background_commit_port() {
    local port=$1
    local out=$2
    local sql=$3
    "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -h 127.0.0.1 -p "$port" -U "$CLIENT_USER" -d postgres -At \
        -c "$sql" >"$out" 2>&1 &
    PENDING_CLIENT_PID=$!
}

start_background_commit() {
    local out=$1
    local sql=$2
    start_background_commit_port "$PRIMARY_PORT" "$out" "$sql"
}

client_alive() {
    [ -n "$PENDING_CLIENT_PID" ] && kill -0 "$PENDING_CLIENT_PID" 2>/dev/null
}

wait_client_complete() {
    local desc=$1
    local timeout=$2
    local pid=$PENDING_CLIENT_PID
    local end=$(( $(date +%s) + timeout ))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$end" ]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            PENDING_CLIENT_PID=""
            die "timed out waiting for $desc"
        fi
        sleep 0.1
    done
    local rc=0
    if wait "$pid"; then rc=0; else rc=$?; fi
    PENDING_CLIENT_PID=""
    if [ "$rc" -ne 0 ]; then
        die "$desc exited with status $rc"
    fi
}

wait_sync_state() {
    local desc=$1
    local app=$2
    local priority=$3
    local state=$4
    wait_for_sql "$desc" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = '$app' AND sync_priority = $priority AND sync_state = '$state') = 1" \
        "t"
}

reload_sync_names() {
    local value=$1
    p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '$value';" >/dev/null || die "ALTER SYSTEM synchronous_standby_names='$value' failed"
    p_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf failed"
}

start_replica_process() {
    local data=$1
    local log=$2
    local port=$3
    local conninfo=$4
    local args=(-D "$data" -k "$SOCKET_DIR" -p "$port" -c listen_addresses=127.0.0.1)
    if [ "$REPLICA_FLAVOR" = "pgrust" ]; then
        args+=(-c io_method=sync -c max_stack_depth=60000)
    else
        # Native PG18 refuses to start on a data dir whose pg_control records
        # higher recovery-required settings than the standby's defaults.
        args+=(-c max_worker_processes=32 -c max_wal_senders=10 \
            -c max_replication_slots=10 -c max_prepared_transactions=10)
    fi
    args+=(-c "primary_conninfo=$conninfo")
    if [ "$TLS_SCRAM" -eq 1 ]; then
        args+=(-c ssl=on -c "ssl_cert_file=$TLS_CERT" -c "ssl_key_file=$TLS_KEY" -c password_encryption=scram-sha-256)
    fi
    (
        cd "$RUN_DIR"
        exec "$REPLICA_POSTGRES" "${args[@]}"
    ) >>"$log" 2>&1 &
}


prepare_third_data() {
    local source_port=$1
    local label=$2
    local copied_sync=${3:-}
    rm -rf "$R3_DATA"
    mkdir -p "$R3_DATA"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if ! PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
            "$PG_BASEBACKUP" -h 127.0.0.1 -p "$source_port" -U "$CLIENT_USER" -D "$R3_DATA" \
            -X stream -c fast -w >"$LOG_DIR/${label}-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/${label}-basebackup.log" >&2 || true
            die "pg_basebackup for third node ($label) from port $source_port failed"
        fi
    else
        if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$source_port" -U postgres -D "$R3_DATA" \
            -X stream -c fast -w >"$LOG_DIR/${label}-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/${label}-basebackup.log" >&2 || true
            die "pg_basebackup for third node ($label) from port $source_port failed"
        fi
    fi
    "$PG_VERIFYBACKUP" "$R3_DATA" >"$LOG_DIR/${label}-verifybackup.log" 2>&1 \
        || die "pg_verifybackup for third node ($label) failed"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        cat > "$R3_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
    else
        cat > "$R3_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
    fi
    rm -f "$R3_DATA/postgresql.auto.conf"
    cat >> "$R3_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $CASCADE_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
log_min_messages = debug1
EOF
    if [ -n "$copied_sync" ]; then
        printf "synchronous_standby_names = '%s'\n" "$copied_sync" >> "$R3_DATA/postgresql.conf"
    fi
    : > "$R3_DATA/standby.signal"
}

# --- Step 1: create disposable primary + basebackup ------------------------

CURRENT_STEP="prepare_clusters"
t0=$(now_ms)
if [ "$TLS_SCRAM" -eq 1 ]; then
    "$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
        -U postgres --auth-local=trust --auth-host=scram-sha-256 --data-checksums >"$LOG_DIR/primary-initdb.log" 2>&1 \
        || die "pgrust initdb failed (see $LOG_DIR/primary-initdb.log)"
else
    "$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
        -U postgres -A trust --data-checksums >"$LOG_DIR/primary-initdb.log" 2>&1 \
        || die "pgrust initdb failed (see $LOG_DIR/primary-initdb.log)"
fi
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
if [ "$TLS_SCRAM" -eq 1 ]; then
    cat > "$PRIMARY_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
else
    cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
fi
PRIMARY_ARGS=(-D "$PRIMARY_DATA" -k "$SOCKET_DIR" -p "$PRIMARY_PORT" \
    -c listen_addresses=127.0.0.1 -c io_method=sync -c max_stack_depth=60000)
if [ "$TLS_SCRAM" -eq 1 ]; then
    PRIMARY_ARGS+=(-c ssl=on -c "ssl_cert_file=$TLS_CERT" -c "ssl_key_file=$TLS_KEY" -c password_encryption=scram-sha-256)
fi
(
    cd "$RUN_DIR"
    exec "$PGRUST_POSTGRES" "${PRIMARY_ARGS[@]}"
) >"$PRIMARY_LOG" 2>&1 &
wait_ready_port "$PRIMARY_PORT" "primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
if [ "$TLS_SCRAM" -eq 1 ]; then
    info "creating disposable TLS/SCRAM role $TLS_ROLE (superuser/replication, password not printed)"
    # Suppress server statement logging for the credential DDL (log_min_messages
    # debug1 logs statement context for some LOG messages in pgrust); the
    # disposable secret must not leak into kept logs.
    if ! printf "SET log_min_error_statement = 'panic';\nCREATE ROLE %s LOGIN SUPERUSER REPLICATION PASSWORD %s;\n" \
        "$TLS_ROLE" "'$TLS_PASSWORD'" | socket_psql "$PRIMARY_PORT" -q >"$RUN_DIR/tls/role-setup.out" 2>&1; then
        tail -n 40 "$RUN_DIR/tls/role-setup.out" >&2 || true
        die "failed to create disposable TLS/SCRAM role on primary"
    fi
    unset TLS_PASSWORD
fi
PRIMARY_VERSION_LINE=$(p_sql -c "SELECT version()" 2>/dev/null || true)
case "$PRIMARY_VERSION_LINE" in
    *pgrust*) ;;
    *) die "primary does not report pgrust: $PRIMARY_VERSION_LINE" ;;
esac
p_sql -c "CREATE TABLE sync_drill_items (id int PRIMARY KEY, note text); INSERT INTO sync_drill_items VALUES (0, 'seed');" >/dev/null \
    || die "failed to create/seed sync_drill_items"
record_step "start_primary" "PASS" "$PRIMARY_VERSION_LINE" "$(( $(now_ms) - t0 ))"

CURRENT_STEP="basebackup_and_standbys"
t0=$(now_ms)
if [ "$TLS_SCRAM" -eq 1 ]; then
    if ! PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
        "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -D "$R1_DATA" \
        -X stream -c fast -w >"$LOG_DIR/r1-basebackup.log" 2>&1; then
        tail -n 40 "$LOG_DIR/r1-basebackup.log" >&2 || true
        die "pg_basebackup for s1 failed"
    fi
else
    "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$R1_DATA" \
        -X stream -c fast -w >"$LOG_DIR/r1-basebackup.log" 2>&1 \
        || die "pg_basebackup for s1 failed"
fi
"$PG_VERIFYBACKUP" "$R1_DATA" >"$LOG_DIR/r1-verifybackup.log" 2>&1 \
    || die "pg_verifybackup for s1 failed"
if [ "$TLS_SCRAM" -eq 1 ]; then
    if ! PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
        "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -D "$R2_DATA" \
        -X stream -c fast -w >"$LOG_DIR/r2-basebackup.log" 2>&1; then
        tail -n 40 "$LOG_DIR/r2-basebackup.log" >&2 || true
        die "pg_basebackup for s2 failed"
    fi
else
    "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$R2_DATA" \
        -X stream -c fast -w >"$LOG_DIR/r2-basebackup.log" 2>&1 \
        || die "pg_basebackup for s2 failed"
fi
"$PG_VERIFYBACKUP" "$R2_DATA" >"$LOG_DIR/r2-verifybackup.log" 2>&1 \
    || die "pg_verifybackup for s2 failed"

# s1 copies synchronous_standby_names='s1' into its persistent config, like a
# standby cloned from a primary that had the setting in postgresql.conf. This
# lets the promoted-node step prove a promoted server still configured as a
# sync primary blocks until the GUC is cleared (no automatic reset).
R1_UPSTREAM_PORT=$PRIMARY_PORT
if [ "$PARTITION_PROXY" -eq 1 ]; then
    R1_UPSTREAM_PORT=$PROXY_PORT
fi
if [ "$TLS_SCRAM" -eq 1 ]; then
    cat > "$R1_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
    cat > "$R2_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
    R1_CONNINFO="host=127.0.0.1 port=$R1_UPSTREAM_PORT user=$TLS_ROLE application_name=s1 connect_timeout=10 passfile=$(conninfo_value "$TLS_PASSFILE") sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CA")"
    R2_CONNINFO="host=127.0.0.1 port=$PRIMARY_PORT user=$TLS_ROLE application_name=s2 connect_timeout=10 passfile=$(conninfo_value "$TLS_PASSFILE") sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CA")"
    R3_CONNINFO="host=127.0.0.1 port=$REPLICA1_PORT user=$TLS_ROLE application_name=s3 connect_timeout=10 passfile=$(conninfo_value "$TLS_PASSFILE") sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CA")"
else
    cat > "$R1_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
    cat > "$R2_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
    R1_CONNINFO="host=127.0.0.1 port=$R1_UPSTREAM_PORT user=postgres application_name=s1 connect_timeout=10"
    R2_CONNINFO="host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=s2 connect_timeout=10"
    R3_CONNINFO="host=127.0.0.1 port=$REPLICA1_PORT user=postgres application_name=s3 connect_timeout=10"
fi
cat >> "$R1_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $REPLICA1_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
synchronous_standby_names = 's1'
log_min_messages = debug1
EOF
if [ "$PARTITION_PROXY" -eq 1 ] || [ "$CERT_ROTATION" -eq 1 ]; then
    printf 'wal_retrieve_retry_interval = 1\n' >> "$R1_DATA/postgresql.conf"
fi
: > "$R1_DATA/standby.signal"
cat >> "$R2_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $REPLICA2_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
log_min_messages = debug1
EOF
if [ "$CERT_ROTATION" -eq 1 ]; then
    printf 'wal_retrieve_retry_interval = 1\n' >> "$R2_DATA/postgresql.conf"
fi
: > "$R2_DATA/standby.signal"
if [ "$PARTITION_PROXY" -eq 1 ]; then
    info "starting disposable TCP partition proxy on 127.0.0.1:$PROXY_PORT -> 127.0.0.1:$PRIMARY_PORT (delay ${PROXY_DELAY_MS}ms/direction)"
    start_proxy
fi
start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT" "$R1_CONNINFO"
start_replica_process "$R2_DATA" "$R2_LOG" "$REPLICA2_PORT" "$R2_CONNINFO"
wait_ready_port "$REPLICA1_PORT" "replica s1" "$R1_LOG" "$R1_DATA"
wait_ready_port "$REPLICA2_PORT" "replica s2" "$R2_LOG" "$R2_DATA"
r1_in_recovery=$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
r2_in_recovery=$(r2_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
if [ "$r1_in_recovery" != "t" ] || [ "$r2_in_recovery" != "t" ]; then
    die "standbys not in recovery (s1='$r1_in_recovery' s2='$r2_in_recovery')"
fi
wait_for_sql "two streaming standbys" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming') = 2" "t"
record_step "basebackup_and_standbys" "PASS" "official pg_basebackup + pg_verifybackup for s1,s2; both in recovery and streaming" "$(( $(now_ms) - t0 ))"

# --- TLS / SCRAM verification ----------------------------------------------

if [ "$TLS_SCRAM" -eq 1 ]; then
    CURRENT_STEP="tls_scram"
    t0=$(now_ms)
    if PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=disable "$PG_PSQL" -X -w \
        -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$TLS_ROLE" -d postgres \
        -At -c "SELECT 1" >"$RUN_DIR/tls/nonssl-client.log" 2>&1; then
        die "hostnossl rule did not reject a non-SSL TCP connection"
    fi
    TLS_NONSSL_REJECTED=1
    TLS_CLIENT_ROW=$(p_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect primary client TLS state: $TLS_CLIENT_ROW"
    TLS_CLIENT_SSL=${TLS_CLIENT_ROW%%|*}
    TLS_CLIENT_VERSION=${TLS_CLIENT_ROW#*|}
    if [ "$TLS_CLIENT_SSL" != "t" ] || [ -z "$TLS_CLIENT_VERSION" ]; then
        die "primary client connection is not using TLS (got '$TLS_CLIENT_ROW')"
    fi
    TLS_R1_ROW=$(r1_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect replica1 client TLS state: $TLS_R1_ROW"
    TLS_R1_SSL=${TLS_R1_ROW%%|*}
    TLS_REPLICA1_CLIENT_VERSION=${TLS_R1_ROW#*|}
    if [ "$TLS_R1_SSL" != "t" ] || [ -z "$TLS_REPLICA1_CLIENT_VERSION" ]; then
        die "replica1 client connection is not using TLS (got '$TLS_R1_ROW')"
    fi
    TLS_R2_ROW=$(r2_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect replica2 client TLS state: $TLS_R2_ROW"
    TLS_R2_SSL=${TLS_R2_ROW%%|*}
    TLS_REPLICA2_CLIENT_VERSION=${TLS_R2_ROW#*|}
    if [ "$TLS_R2_SSL" != "t" ] || [ -z "$TLS_REPLICA2_CLIENT_VERSION" ]; then
        die "replica2 client connection is not using TLS (got '$TLS_R2_ROW')"
    fi
    TLS_WALSENDER_ROW=$(p_sql -F '|' -c "SELECT count(*), coalesce(max(s.version), '') FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE s.ssl" 2>&1) || die "cannot inspect walsender TLS state: $TLS_WALSENDER_ROW"
    TLS_WALSENDER_COUNT=${TLS_WALSENDER_ROW%%|*}
    TLS_WALSENDER_TLS_VERSION=${TLS_WALSENDER_ROW#*|}
    if [ "$TLS_WALSENDER_COUNT" != "2" ]; then
        die "expected 2 TLS walsenders, got count='$TLS_WALSENDER_COUNT' (row='$TLS_WALSENDER_ROW')"
    fi
    TLS_WALSENDER_SSL=1
    case "$TLS_WALSENDER_TLS_VERSION" in
        TLSv1.2*|TLSv1.3*) ;;
        *) die "unexpected walsender TLS version '$TLS_WALSENDER_TLS_VERSION'" ;;
    esac
    record_step "tls_scram" "PASS" "non-SSL TCP rejected by hostnossl; scram-sha-256 + mode-0600 passfile; sslmode=verify-full; primary client ssl=t ($TLS_CLIENT_VERSION); replica1 ssl=t ($TLS_REPLICA1_CLIENT_VERSION); replica2 ssl=t ($TLS_REPLICA2_CLIENT_VERSION); 2 walsenders ssl=t ($TLS_WALSENDER_TLS_VERSION); self-signed disposable cert SAN IP:127.0.0.1" "$(( $(now_ms) - t0 ))"
fi

# --- Step 1b: TLS cert/CA + SCRAM credential rotation (optional) -----------

if [ "$CERT_ROTATION" -eq 1 ]; then
    CURRENT_STEP="tls_cert_rotation"
    t0=$(now_ms)
    CERT_ROTATION_ENABLED=1
    ROT_DIR="$RUN_DIR/tls/rotate"
    mkdir -p "$ROT_DIR" || die "cannot create TLS rotation dir"
    CERT_OLD_SERIAL=$(cert_serial "$TLS_CERT")
    CERT_OLD_FINGERPRINT=$(cert_fingerprint "$TLS_CERT")
    CERT_OLD_NOT_AFTER=$(cert_not_after "$TLS_CERT")
    CERT_OLD_CA_FINGERPRINT=$(cert_fingerprint "$TLS_CA")
    if [ -z "$CERT_OLD_SERIAL" ] || [ -z "$CERT_OLD_FINGERPRINT" ] || [ -z "$CERT_OLD_NOT_AFTER" ]; then
        die "cannot read initial disposable server certificate fields"
    fi
    old_peer=$(peer_cert_info "$PRIMARY_PORT" "old-primary") \
        || die "openssl s_client could not verify/read primary peer certificate before rotation"
    IFS='|' read -r CERT_PEER_OLD_SERIAL old_peer_fp old_peer_na <<EOF
$old_peer
EOF
    if [ "$CERT_PEER_OLD_SERIAL" != "$CERT_OLD_SERIAL" ] \
        || [ "$old_peer_fp" != "$CERT_OLD_FINGERPRINT" ] \
        || [ "$old_peer_na" != "$CERT_OLD_NOT_AFTER" ]; then
        die "pre-rotation primary peer cert mismatch (serial=$CERT_PEER_OLD_SERIAL expected=$CERT_OLD_SERIAL)"
    fi
    if ! persistent_client_start; then
        die "could not open persistent TLS client connection before cert rotation"
    fi
    OLD_CONN_BACKEND_PID=$(persistent_client_query "SELECT pg_backend_pid();" 2>/dev/null || true)
    case "$OLD_CONN_BACKEND_PID" in
        ''|*[!0-9]*) die "persistent TLS client did not return a backend pid (got '$OLD_CONN_BACKEND_PID')" ;;
    esac
    cp "$TLS_CA" "$ROT_DIR/old-ca.crt" || die "cannot save old disposable CA for rotation check"
    if ! generate_ca "$ROT_DIR/new-ca.crt" "$ROT_DIR/new-ca.key" "pgrust-drill-ca-2" "$ROT_DIR/openssl-rotate.log"; then
        tail -n 40 "$ROT_DIR/openssl-rotate.log" >&2 || true
        die "openssl failed to generate rotated disposable CA"
    fi
    if ! generate_server_cert "$ROT_DIR/new-server.crt" "$ROT_DIR/new-server.key" \
        "$ROT_DIR/new-ca.crt" "$ROT_DIR/new-ca.key" "0x2002" 2 "$ROT_DIR" "$ROT_DIR/openssl-rotate.log"; then
        tail -n 40 "$ROT_DIR/openssl-rotate.log" >&2 || true
        die "openssl failed to generate rotated disposable server certificate"
    fi
    CERT_NEW_SERIAL=$(cert_serial "$ROT_DIR/new-server.crt")
    CERT_NEW_FINGERPRINT=$(cert_fingerprint "$ROT_DIR/new-server.crt")
    CERT_NEW_NOT_AFTER=$(cert_not_after "$ROT_DIR/new-server.crt")
    CERT_NEW_CA_FINGERPRINT=$(cert_fingerprint "$ROT_DIR/new-ca.crt")
    if [ -z "$CERT_NEW_SERIAL" ] || [ -z "$CERT_NEW_FINGERPRINT" ]; then
        die "cannot read rotated disposable server certificate fields"
    fi
    if [ "$CERT_NEW_SERIAL" = "$CERT_OLD_SERIAL" ] || [ "$CERT_NEW_FINGERPRINT" = "$CERT_OLD_FINGERPRINT" ]; then
        die "rotated certificate did not change serial/fingerprint"
    fi
    if [ "$CERT_NEW_CA_FINGERPRINT" = "$CERT_OLD_CA_FINGERPRINT" ]; then
        die "rotated CA fingerprint did not change"
    fi
    # Install the new server key/cert and an overlap CA bundle (old+new) so
    # in-flight/new connections verify while postmasters process reload.
    cp "$ROT_DIR/new-server.key" "$TLS_KEY.new" || die "cannot stage rotated TLS key"
    chmod 600 "$TLS_KEY.new"
    cp "$ROT_DIR/new-server.crt" "$TLS_CERT.new" || die "cannot stage rotated TLS cert"
    chmod 644 "$TLS_CERT.new"
    cat "$ROT_DIR/old-ca.crt" "$ROT_DIR/new-ca.crt" > "$TLS_CA.new" || die "cannot stage overlap CA bundle"
    chmod 644 "$TLS_CA.new"
    mv "$TLS_KEY.new" "$TLS_KEY" || die "cannot install rotated TLS key"
    mv "$TLS_CERT.new" "$TLS_CERT" || die "cannot install rotated TLS cert"
    mv "$TLS_CA.new" "$TLS_CA" || die "cannot install overlap CA bundle"
    p_sql -c "SELECT pg_reload_conf()" >/dev/null || die "pg_reload_conf on primary failed during cert rotation"
    r1_sql -c "SELECT pg_reload_conf()" >/dev/null || die "pg_reload_conf on s1 failed during cert rotation"
    r2_sql -c "SELECT pg_reload_conf()" >/dev/null || die "pg_reload_conf on s2 failed during cert rotation"
    CERT_RELOAD_SIGNALED=1
    new_peer=$(wait_peer_cert_serial "$PRIMARY_PORT" "new-primary" "$CERT_NEW_SERIAL" "$CERT_NEW_FINGERPRINT") \
        || die "primary did not serve rotated TLS certificate after pg_reload_conf/SIGHUP (reload unsupported or failed; see $PRIMARY_LOG)"
    IFS='|' read -r CERT_PEER_NEW_SERIAL CERT_PEER_NEW_FINGERPRINT CERT_PEER_NEW_NOT_AFTER <<EOF
$new_peer
EOF
    if [ "$CERT_PEER_NEW_NOT_AFTER" != "$CERT_NEW_NOT_AFTER" ]; then
        die "primary peer cert not_after '$CERT_PEER_NEW_NOT_AFTER' != installed '$CERT_NEW_NOT_AFTER'"
    fi
    wait_peer_cert_serial "$REPLICA1_PORT" "new-s1" "$CERT_NEW_SERIAL" "$CERT_NEW_FINGERPRINT" >/dev/null \
        || die "standby s1 did not serve rotated TLS certificate after pg_reload_conf/SIGHUP"
    wait_peer_cert_serial "$REPLICA2_PORT" "new-s2" "$CERT_NEW_SERIAL" "$CERT_NEW_FINGERPRINT" >/dev/null \
        || die "standby s2 did not serve rotated TLS certificate after pg_reload_conf/SIGHUP"
    CERT_STANDBYS_RELOADED=1
    # Narrow the client trust bundle to the new CA only, then verify clients
    # reject the old CA against the new server leaf and accept the new CA.
    cp "$ROT_DIR/new-ca.crt" "$TLS_CA.new" || die "cannot stage rotated CA"
    chmod 644 "$TLS_CA.new"
    mv "$TLS_CA.new" "$TLS_CA" || die "cannot install rotated CA"
    verified_peer=$(peer_cert_info "$PRIMARY_PORT" "verified-new-primary") \
        || die "new CA could not verify primary rotated certificate"
    IFS='|' read -r verified_s verified_f verified_n <<EOF
$verified_peer
EOF
    if [ "$verified_s" != "$CERT_NEW_SERIAL" ] || [ "$verified_f" != "$CERT_NEW_FINGERPRINT" ] || [ "$verified_n" != "$CERT_NEW_NOT_AFTER" ]; then
        die "verified primary peer cert mismatch after rotation (got $verified_peer)"
    fi
    if PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$ROT_DIR/old-ca.crt" \
        PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U "$CLIENT_USER" -d postgres -At -c "SELECT 1" >"$ROT_DIR/old-ca-client.out" 2>&1; then
        die "new connection still verified with old-only CA after cert rotation"
    fi
    CERT_OLD_CA_REJECTED=1
    old_conn_pid_after=$(persistent_client_query "SELECT pg_backend_pid();" 2>/dev/null || true)
    if [ "$old_conn_pid_after" != "$OLD_CONN_BACKEND_PID" ]; then
        die "old established TLS session did not survive cert reload (pid before=$OLD_CONN_BACKEND_PID after='$old_conn_pid_after')"
    fi
    CERT_OLD_CONN_PID_SAME=1
    reload_sync_names "s1"
    wait_sync_state "s1 sync before cert-rotation write" "s1" 1 "sync"
    old_conn_insert=$(persistent_client_query "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (480, 'rotation_old_session');" 2>/dev/null || true)
    case "$old_conn_insert" in
        *"INSERT 0 1"*) ;;
        *) die "old TLS session sync insert failed after cert reload: '$old_conn_insert'" ;;
    esac
    wait_for_r1_sql "row 480 on s1 after old-session commit" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 480" "1"
    CERT_OLD_CONN_PRESERVED=1
    # Terminate existing walsenders so replication must handshake again using
    # the rotated server cert and new-only CA trust file.
    p_sql -c "SELECT pg_terminate_backend(pid) FROM pg_stat_replication WHERE application_name IN ('s1', 's2')" >/dev/null \
        || die "could not terminate walsenders for cert-rotation reconnect check"
    wait_for_sql "standbys reconnect streaming after cert rotation" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND application_name IN ('s1', 's2')) = 2" "t"
    wait_sync_state "s1 sync after cert-rotation walsender reconnect" "s1" 1 "sync"
    ws_ssl_row=$(p_sql -F '|' -c "SELECT count(*), coalesce(max(s.version), '') FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name IN ('s1', 's2') AND s.ssl AND s.version LIKE 'TLSv1.%'" 2>&1) \
        || die "cannot inspect rotated walsender TLS state: $ws_ssl_row"
    ws_ssl_count=${ws_ssl_row%%|*}
    if [ "$ws_ssl_count" != "2" ]; then
        die "expected 2 TLS walsenders after cert rotation, got count='$ws_ssl_count' (row='$ws_ssl_row')"
    fi
    CERT_WALSENDER_SSL=1
    CERT_WALSENDER_RECONNECTED=1
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (481, 'rotation_new_conn');" >/dev/null \
        || die "sync commit after cert rotation failed"
    wait_for_r1_sql "row 481 on s1 after cert-rotation sync commit" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 481" "1"
    # Credential reload: rotate the disposable SCRAM password and passfile
    # (stdin only; never argv/report), reject the old password, accept the new
    # one, and reconnect walsenders with the rewritten passfile.
    CERT_NEW_PASSWORD=$("$OPENSSL_BIN" rand -hex 16) || die "cannot generate rotated disposable SCRAM password"
    if ! printf "SET log_min_error_statement = 'panic';\nALTER ROLE %s PASSWORD '%s';\n" \
        "$TLS_ROLE" "$CERT_NEW_PASSWORD" \
        | socket_psql "$PRIMARY_PORT" -q >"$ROT_DIR/cred-alter.out" 2>&1; then
        tail -n 20 "$ROT_DIR/cred-alter.out" >&2 || true
        unset CERT_NEW_PASSWORD
        die "ALTER ROLE password rotation failed on primary"
    fi
    CERT_CREDENTIAL_ROTATED=1
    printf '127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n' \
        "$PRIMARY_PORT" "$TLS_ROLE" "$CERT_NEW_PASSWORD" \
        "$REPLICA1_PORT" "$TLS_ROLE" "$CERT_NEW_PASSWORD" \
        "$REPLICA2_PORT" "$TLS_ROLE" "$CERT_NEW_PASSWORD" \
        "$CASCADE_PORT" "$TLS_ROLE" "$CERT_NEW_PASSWORD" >"$TLS_PASSFILE.new" \
        || { unset CERT_NEW_PASSWORD; die "cannot write rotated disposable passfile"; }
    if [ "$PARTITION_PROXY" -eq 1 ]; then
        printf '127.0.0.1:%s:*:%s:%s\n' "$PROXY_PORT" "$TLS_ROLE" "$CERT_NEW_PASSWORD" >>"$TLS_PASSFILE.new" \
            || { unset CERT_NEW_PASSWORD; die "cannot add partition-proxy port to rotated passfile"; }
    fi
    chmod 600 "$TLS_PASSFILE.new"
    mv "$TLS_PASSFILE.new" "$TLS_PASSFILE" || { unset CERT_NEW_PASSWORD; die "cannot install rotated disposable passfile"; }
    TLS_CURRENT_PASSWORD=$CERT_NEW_PASSWORD
    printf '127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:%s:%s\n' \
        "$PRIMARY_PORT" "$TLS_ROLE" "$TLS_OLD_PASSWORD" \
        "$REPLICA1_PORT" "$TLS_ROLE" "$TLS_OLD_PASSWORD" \
        "$REPLICA2_PORT" "$TLS_ROLE" "$TLS_OLD_PASSWORD" \
        "$CASCADE_PORT" "$TLS_ROLE" "$TLS_OLD_PASSWORD" >"$ROT_DIR/old-passfile" \
        || { unset CERT_NEW_PASSWORD; die "cannot write old-password probe passfile"; }
    if [ "$PARTITION_PROXY" -eq 1 ]; then
        printf '127.0.0.1:%s:*:%s:%s\n' "$PROXY_PORT" "$TLS_ROLE" "$TLS_OLD_PASSWORD" >>"$ROT_DIR/old-passfile" \
            || { unset CERT_NEW_PASSWORD; die "cannot add partition-proxy port to old-password probe passfile"; }
    fi
    chmod 600 "$ROT_DIR/old-passfile"
    if PGPASSFILE="$ROT_DIR/old-passfile" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
        PGCONNECT_TIMEOUT=10 "$PG_PSQL" -X -w -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U "$CLIENT_USER" -d postgres -At -c "SELECT 1" >"$ROT_DIR/old-password.out" 2>&1; then
        unset CERT_NEW_PASSWORD
        die "old SCRAM password still accepted after credential rotation"
    fi
    CERT_OLD_PASSWORD_REJECTED=1
    if [ "$(p_sql -c "SELECT 1" 2>/dev/null || true)" != "1" ]; then
        unset CERT_NEW_PASSWORD
        die "new SCRAM password/passfile did not authenticate on primary"
    fi
    # Wait for the ALTER ROLE WAL to replay on both standbys; new passfile
    # authentication proves both replay and rotated credential acceptance.
    wait_for_r1_sql "s1 accepts rotated SCRAM password" "$TIMEOUT" "SELECT 1" "1"
    wait_for_r2_sql "s2 accepts rotated SCRAM password" "$TIMEOUT" "SELECT 1" "1"
    CERT_NEW_PASSWORD_ACCEPTED=1
    # Force walsenders to reconnect using the rewritten passfile + new TLS.
    p_sql -c "SELECT pg_terminate_backend(pid) FROM pg_stat_replication WHERE application_name IN ('s1', 's2')" >/dev/null \
        || die "could not terminate walsenders for credential-rotation reconnect check"
    wait_for_sql "standbys reconnect streaming after credential rotation" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND application_name IN ('s1', 's2')) = 2" "t"
    wait_sync_state "s1 sync after credential-rotation reconnect" "s1" 1 "sync"
    p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (482, 'rotation_new_credential');" >/dev/null \
        || die "sync commit after credential rotation failed"
    wait_for_r1_sql "row 482 on s1 after credential rotation" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 482" "1"
    CERT_SYNC_ACKED=1
    CERT_ROWS_AFTER=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 480 AND 482" 2>/dev/null || true)
    if [ "$CERT_ROWS_AFTER" != "480,481,482" ]; then
        unset CERT_NEW_PASSWORD
        die "rotation acked rows unexpected: '$CERT_ROWS_AFTER'"
    fi
    cert_mode=$(file_mode "$TLS_PASSFILE")
    if [ "$cert_mode" != "600" ]; then
        unset CERT_NEW_PASSWORD
        die "rotated passfile mode '$cert_mode' is not 0600"
    fi
    CERT_PASSFILE_MODE_0600=1
    if grep -Fq -- "$TLS_OLD_PASSWORD" "$PRIMARY_LOG" "$R1_LOG" "$R2_LOG" "$STEPS_FILE" "$ROT_DIR/openssl-rotate.log" "$ROT_DIR/cred-alter.out" 2>/dev/null \
        || grep -Fq -- "$CERT_NEW_PASSWORD" "$PRIMARY_LOG" "$R1_LOG" "$R2_LOG" "$STEPS_FILE" "$ROT_DIR/openssl-rotate.log" "$ROT_DIR/cred-alter.out" 2>/dev/null; then
        unset CERT_NEW_PASSWORD
        CERT_SECRET_LEAK_FOUND=1
        die "disposable rotation secret appeared in logs"
    fi
    CERT_SECRET_LEAK_CHECKED=1
    unset TLS_OLD_PASSWORD CERT_NEW_PASSWORD TLS_PASSWORD
    reload_sync_names ""
    wait_for_sql "primary synchronous_standby_names reset after rotation" "$TIMEOUT" \
        "SELECT current_setting('synchronous_standby_names')" ""
    persistent_client_stop || true
    record_step "tls_cert_rotation" "PASS" "disposable CA+leaf rotated and reloaded (serial $CERT_OLD_SERIAL->$CERT_PEER_NEW_SERIAL, fingerprint sha256 changed, not_after $CERT_OLD_NOT_AFTER->$CERT_PEER_NEW_NOT_AFTER); old-only CA rejected; old established TLS session preserved (same backend pid=$OLD_CONN_BACKEND_PID, sync row 480); primary+s1+s2 reloaded; walsenders terminated/reconnected TLS after cert+credential rotation; new SCRAM password/passfile accepted, old password rejected, passfile mode 0600; acked rows=[$CERT_ROWS_AFTER]; no secret in logs" "$(( $(now_ms) - t0 ))"
fi

# --- Step 2: synchronous_standby_names validation --------------------------

CURRENT_STEP="config_validation"
t0=$(now_ms)
initial_names=$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$initial_names" ]; then
    die "expected empty initial synchronous_standby_names, got '$initial_names'"
fi
if p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '2 (';" >"$LOG_DIR/bad-syntax.out" 2>&1; then
    die "invalid synchronous_standby_names syntax was accepted"
fi
if ! grep -q "syntax error" "$LOG_DIR/bad-syntax.out"; then
    die "invalid syntax error did not mention syntax error: $(cat "$LOG_DIR/bad-syntax.out")"
fi
if p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '0 (s1)';" >"$LOG_DIR/bad-range.out" 2>&1; then
    die "synchronous_standby_names num_sync=0 was accepted"
fi
if ! grep -q "must be greater than zero" "$LOG_DIR/bad-range.out"; then
    die "num_sync=0 error missing expected message: $(cat "$LOG_DIR/bad-range.out")"
fi
after_invalid=$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$after_invalid" ]; then
    die "invalid setting changed synchronous_standby_names to '$after_invalid'"
fi
record_step "config_validation" "PASS" "invalid syntax and num_sync=0 rejected; prior empty setting preserved" "$(( $(now_ms) - t0 ))"

# --- Step 3: priority FIRST 1 takeover -------------------------------------

CURRENT_STEP="priority_takeover"
t0=$(now_ms)
reload_sync_names "FIRST 1 (s1, s2)"
wait_sync_state "s1 sync priority 1" "s1" 1 "sync"
wait_sync_state "s2 potential priority 2" "s2" 2 "potential"
stop_tree "$R1_DATA"
sleep 0.4
PRIO_OUT="$RUN_DIR/prio_commit.out"
start_background_commit "$PRIO_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (100, 'priority_takeover');"
sleep 1.5
if ! client_alive; then
    die "commit did not block while priority sync standby s1 was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE 'SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (100%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "paused priority commit wait_event='$wait_event' (expected SyncRep)"
fi
kill_tree "$R1_DATA"
sleep 0.5
wait_client_complete "priority takeover commit" "$TIMEOUT"
if ! grep -q "INSERT 0 1" "$PRIO_OUT"; then
    die "priority takeover commit output unexpected: $(cat "$PRIO_OUT")"
fi
wait_sync_state "s2 sync takeover priority 2" "s2" 2 "sync"
sleep 0.3
if [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 100" 2>/dev/null || true)" != "1" ]; then
    die "s2 did not apply priority takeover row 100"
fi
# Restart s1 so the quorum and remote_apply steps have two standbys again.
start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT" "$R1_CONNINFO"
wait_ready_port "$REPLICA1_PORT" "restarted s1" "$R1_LOG" "$R1_DATA"
wait_for_sql "s1 reconnects streaming" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming') = 1" "t"
record_step "priority_takeover" "PASS" "FIRST 1: s1 sync/priority1,s2 potential/priority2; paused s1 blocked commit (wait_event SyncRep); killing s1 let s2 takeover priority2/release and apply row 100; s1 restarted" "$(( $(now_ms) - t0 ))"

# --- Step 4: quorum ANY 1 / ANY 2 ------------------------------------------

CURRENT_STEP="quorum"
t0=$(now_ms)
reload_sync_names "ANY 1 (s1, s2)"
wait_for_sql "two quorum candidates" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE sync_priority = 1 AND sync_state = 'quorum') = 2" "t"
stop_tree "$R1_DATA"
sleep 0.4
start_background_commit "$RUN_DIR/any1_commit.out" "INSERT INTO sync_drill_items VALUES (200, 'quorum_any1');"
wait_client_complete "ANY 1 commit with s1 paused" 5
if ! grep -q "INSERT 0 1" "$RUN_DIR/any1_commit.out"; then
    die "ANY 1 commit failed: $(cat "$RUN_DIR/any1_commit.out")"
fi
if [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 200" 2>/dev/null || true)" != "1" ]; then
    die "ANY 1 commit row 200 not applied on s2"
fi
cont_tree "$R1_DATA"
sleep 1
reload_sync_names "ANY 2 (s1, s2)"
wait_for_sql "two quorum candidates ANY 2" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE sync_priority = 1 AND sync_state = 'quorum') = 2" "t"
stop_tree "$R1_DATA"
sleep 0.4
AN2_OUT="$RUN_DIR/any2_commit.out"
start_background_commit "$AN2_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (201, 'quorum_any2');"
sleep 1.5
if ! client_alive; then
    die "ANY 2 commit completed while s1 was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE 'SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (201%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "ANY 2 paused commit wait_event='$wait_event' (expected SyncRep)"
fi
cont_tree "$R1_DATA"
sleep 0.3
wait_client_complete "ANY 2 commit after s1 resume" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 201" 2>/dev/null || true)" != "1" ] || \
   [ "$(r2_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 201" 2>/dev/null || true)" != "1" ]; then
    die "ANY 2 row 201 missing on a standby"
fi
record_step "quorum" "PASS" "ANY 1: both quorum/priority1, paused s1 still committed via s2 (row 200); ANY 2: paused s1 blocked (wait_event SyncRep), resume released (row 201 on s1+s2)" "$(( $(now_ms) - t0 ))"

# --- Step 5: remote_apply vs on with replay paused -------------------------

CURRENT_STEP="remote_apply"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync priority 1" "s1" 1 "sync"
wait_for_sql "s2 async priority 0" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's2' AND sync_priority = 0 AND sync_state = 'async') = 1" "t"
r1_sql -c "SELECT pg_wal_replay_pause()" >/dev/null || die "pg_wal_replay_pause failed on s1"
sleep 0.5
paused_state=$(r1_sql -c "SELECT pg_is_wal_replay_paused()" 2>/dev/null || true)
if [ "$paused_state" != "t" ]; then
    die "s1 did not report pg_is_wal_replay_paused()=t (got '$paused_state')"
fi
start_background_commit "$RUN_DIR/on_commit.out" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (300, 'on_paused_replay');"
wait_client_complete "synchronous_commit=on with replay paused" 5
primary_lsn=$(p_sql -c "SELECT pg_current_wal_lsn()" 2>/dev/null || true)
sleep 1.2
pgrust_visible_300=$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 300" 2>/dev/null || true)
if [ "$pgrust_visible_300" != "0" ]; then
    die "row 300 unexpectedly visible on s1 while replay paused"
fi
flush_lsn=$(p_sql -c "SELECT coalesce(flush_lsn::text, '') FROM pg_stat_replication WHERE application_name = 's1'" 2>/dev/null || true)
if [ -z "$flush_lsn" ] || [ "$flush_lsn" = "0/0" ]; then
    die "s1 flush_lsn missing from pg_stat_replication: '$flush_lsn'"
fi
start_background_commit "$RUN_DIR/apply_commit.out" "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (301, 'remote_apply_paused_replay');"
sleep 1.5
if ! client_alive; then
    die "remote_apply commit did not block while s1 replay was paused"
fi
wait_event=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%remote_apply_paused_replay%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$wait_event" != "SyncRep" ]; then
    die "remote_apply paused commit wait_event='$wait_event' (expected SyncRep)"
fi
r1_sql -c "SELECT pg_wal_replay_resume()" >/dev/null || die "pg_wal_replay_resume failed on s1"
wait_client_complete "remote_apply after replay resume" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 301" 2>/dev/null || true)" != "1" ]; then
    die "row 301 not visible on s1 after remote_apply commit returned"
fi
start_background_commit "$RUN_DIR/write_commit.out" "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (302, 'remote_write');"
wait_client_complete "remote_write commit" "$TIMEOUT"
sleep 0.5
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 302" 2>/dev/null || true)" != "1" ]; then
    die "row 302 not applied on s1 after remote_write"
fi
record_step "remote_apply" "PASS" "s1 sync/priority1 s2 async/priority0; replay paused: on commit completed with flush_lsn=$flush_lsn primary_lsn=$primary_lsn while s1 row 300 not visible; remote_apply blocked (wait_event SyncRep) until pg_wal_replay_resume then row 301 visible; remote_write row 302 acked" "$(( $(now_ms) - t0 ))"

# --- Step 6: cancel a SyncRep wait -----------------------------------------

CURRENT_STEP="cancel_wait"
t0=$(now_ms)
stop_tree "$R1_DATA"
sleep 0.4
CANCEL_OUT="$RUN_DIR/cancel_commit.out"
start_background_commit "$CANCEL_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (320, 'cancel_me');"
sleep 1.2
if ! client_alive; then
    die "cancel-wait commit did not block while s1 paused"
fi
victim_pid=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%cancel_me%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$victim_pid" ]; then
    die "could not find victim backend for cancel test"
fi
cancel_ok=$(p_sql -c "SELECT pg_cancel_backend($victim_pid)" 2>/dev/null || true)
if [ "$cancel_ok" != "t" ]; then
    die "pg_cancel_backend($victim_pid) returned '$cancel_ok'"
fi
wait_client_complete "canceled SyncRep commit" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$CANCEL_OUT"; then
    die "canceled commit missing C warning: $(cat "$CANCEL_OUT")"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 320" 2>/dev/null || true)" != "1" ]; then
    die "canceled commit row 320 not committed locally"
fi
cont_tree "$R1_DATA"
sleep 0.8
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 320" 2>/dev/null || true)" != "1" ]; then
    die "canceled commit row 320 did not reach s1 after resume"
fi
record_step "cancel_wait" "PASS" "paused s1: commit waited on SyncRep; pg_cancel_backend emitted C warning, committed locally, row 320 reached s1 after resume" "$(( $(now_ms) - t0 ))"

# --- Step 6b: 2PC PREPARE / COMMIT PREPARED sync waits ----------------------

CURRENT_STEP="twophase_sync"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync before 2PC" "s1" 1 "sync"
stop_tree "$R1_DATA"
sleep 0.4
TP_PREP_OUT="$RUN_DIR/twophase_prepare.out"
start_background_commit "$TP_PREP_OUT" "SET synchronous_commit=on; BEGIN; INSERT INTO sync_drill_items VALUES (350, 'two_phase_prepare'); PREPARE TRANSACTION 'sync_drill_2pc';"
sleep 1.2
if ! client_alive; then
    die "PREPARE TRANSACTION did not block while sync standby s1 was paused"
fi
tp_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%two_phase_prepare%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$tp_wait" != "SyncRep" ]; then
    die "PREPARE TRANSACTION paused wait_event='$tp_wait' (expected SyncRep)"
fi
TWOPHASE_PREPARE_WAITED=1
TWOPHASE_PREPARE_WAIT_EVENT=$tp_wait
# PostgreSQL/pgrust create the prepared state before the SyncRep wait (C
# PrepareTransaction calls MarkAsPrepared then SyncRepWaitForLSN), so
# pg_prepared_xacts may already list the gid while the client is still waiting.
# The row itself must remain invisible until COMMIT PREPARED returns.
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 350" 2>/dev/null || true)" != "0" ]; then
    die "prepared row 350 became visible on primary while PREPARE was waiting"
fi
cont_tree "$R1_DATA"
sleep 0.3
wait_client_complete "PREPARE TRANSACTION after s1 resume" "$TIMEOUT"
if ! grep -q "PREPARE TRANSACTION" "$TP_PREP_OUT"; then
    die "PREPARE TRANSACTION output unexpected: $(cat "$TP_PREP_OUT")"
fi
tp_prepared=$(p_sql -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = 'sync_drill_2pc'" 2>/dev/null || true)
if [ "$tp_prepared" != "1" ]; then
    die "prepared transaction sync_drill_2pc missing after PREPARE returned (count='$tp_prepared')"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 350" 2>/dev/null || true)" != "0" ]; then
    die "prepared row 350 unexpectedly visible on primary before COMMIT PREPARED"
fi
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 350" 2>/dev/null || true)" != "0" ]; then
    die "prepared row 350 unexpectedly visible on s1 before COMMIT PREPARED"
fi
# COMMIT PREPARED is a commit: it must also wait for the sync standby.
stop_tree "$R1_DATA"
sleep 0.4
TP_COMMIT_OUT="$RUN_DIR/twophase_commit.out"
start_background_commit "$TP_COMMIT_OUT" "COMMIT PREPARED 'sync_drill_2pc';"
sleep 1.2
if ! client_alive; then
    die "COMMIT PREPARED did not block while sync standby s1 was paused"
fi
tp_commit_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%COMMIT PREPARED%sync_drill_2pc%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$tp_commit_wait" != "SyncRep" ]; then
    die "COMMIT PREPARED paused wait_event='$tp_commit_wait' (expected SyncRep)"
fi
TWOPHASE_COMMIT_WAITED=1
TWOPHASE_COMMIT_WAIT_EVENT=$tp_commit_wait
cont_tree "$R1_DATA"
sleep 0.3
wait_client_complete "COMMIT PREPARED after s1 resume" "$TIMEOUT"
if ! grep -q "COMMIT PREPARED" "$TP_COMMIT_OUT"; then
    die "COMMIT PREPARED output unexpected: $(cat "$TP_COMMIT_OUT")"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 350" 2>/dev/null || true)" != "1" ]; then
    die "row 350 missing on primary after COMMIT PREPARED"
fi
wait_for_r1_sql "row 350 applied on s1 after COMMIT PREPARED" "$TIMEOUT" \
    "SELECT count(*) FROM sync_drill_items WHERE id = 350" "1"
if [ "$(p_sql -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = 'sync_drill_2pc'" 2>/dev/null || true)" != "0" ]; then
    die "sync_drill_2pc still present in pg_prepared_xacts after COMMIT PREPARED"
fi
TWOPHASE_ROWS=1

# Dead sync standby boundary: PREPARE TRANSACTION with a dead sync standby
# blocks (no silent RPO>0 success) until canceled; the locally prepared xact
# is then rolled back after restoring a live sync standby.
reload_sync_names "s2"
wait_sync_state "s2 sync before 2PC dead-standby boundary" "s2" 1 "sync"
kill_tree "$R2_DATA"
sleep 1.2
TP_DEAD_OUT="$RUN_DIR/twophase_dead.out"
start_background_commit "$TP_DEAD_OUT" "SET synchronous_commit=on; BEGIN; INSERT INTO sync_drill_items VALUES (352, 'two_phase_dead_standby'); PREPARE TRANSACTION 'sync_drill_2pc_dead';"
sleep 1.5
if ! client_alive; then
    die "PREPARE TRANSACTION completed with sync standby s2 dead"
fi
tp_dead_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%two_phase_dead_standby%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$tp_dead_wait" != "SyncRep" ]; then
    die "2PC dead-standby wait_event='$tp_dead_wait' (expected SyncRep)"
fi
TWOPHASE_DEAD_STANDBY_WAITED=1
tp_dead_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%two_phase_dead_standby%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$tp_dead_victim" ]; then
    die "could not find 2PC dead-standby victim backend"
fi
p_sql -c "SELECT pg_cancel_backend($tp_dead_victim)" >/dev/null 2>&1 || die "pg_cancel_backend on 2PC dead-standby waiter failed"
wait_client_complete "2PC dead-standby canceled PREPARE" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$TP_DEAD_OUT"; then
    die "2PC dead-standby canceled PREPARE missing C warning: $(cat "$TP_DEAD_OUT")"
fi
if [ "$(p_sql -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = 'sync_drill_2pc_dead'" 2>/dev/null || true)" != "1" ]; then
    die "canceled dead-standby PREPARE did not leave prepared state locally"
fi
if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 352" 2>/dev/null || true)" != "0" ]; then
    die "dead-standby prepared row 352 unexpectedly visible"
fi
reload_sync_names "s1"
wait_sync_state "s1 sync before 2PC rollback" "s1" 1 "sync"
p_sql -c "ROLLBACK PREPARED 'sync_drill_2pc_dead';" >/dev/null || die "ROLLBACK PREPARED sync_drill_2pc_dead failed"
if [ "$(p_sql -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = 'sync_drill_2pc_dead'" 2>/dev/null || true)" != "0" ]; then
    die "sync_drill_2pc_dead still present after ROLLBACK PREPARED"
fi
# Restart s2 so later steps (dead-standby/promotion) have both standbys.
start_replica_process "$R2_DATA" "$R2_LOG" "$REPLICA2_PORT" "$R2_CONNINFO"
wait_ready_port "$REPLICA2_PORT" "restarted s2" "$R2_LOG" "$R2_DATA"
wait_for_sql "s2 reconnects streaming after 2PC boundary" "$TIMEOUT" \
    "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's2' AND state = 'streaming') = 1" "t"
record_step "twophase_sync" "PASS" "PREPARE TRANSACTION paused s1 blocked (wait_event SyncRep, prepared state local, row invisible while waiting), resumed and prepared; COMMIT PREPARED paused s1 blocked (wait_event SyncRep), resumed and row 350 visible/applied on primary+s1; dead s2 blocked PREPARE TRANSACTION (wait_event SyncRep) until canceled with C warning, local prepared state rolled back after restoring s1; s2 restarted" "$(( $(now_ms) - t0 ))"

# --- Step 6c: bounded concurrent high-load sync commits --------------------

CURRENT_STEP="high_load_sync"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync before high-load" "s1" 1 "sync"
LOAD_TOTAL=$((LOAD_WORKERS * LOAD_COMMITS))
LOAD_PIDS=()
LOAD_START_MS=$(now_epoch_ms)
for w in $(seq 1 "$LOAD_WORKERS"); do
    load_sql="$RUN_DIR/load_w${w}.sql"
    {
        printf 'SET synchronous_commit=on;\n'
        printf '\\timing on\n'
        for i in $(seq 1 "$LOAD_COMMITS"); do
            row_id=$(( 1000 + (w - 1) * 1000 + i ))
            printf "INSERT INTO sync_drill_items VALUES (%s, 'load_w%s_i%s');\n" "$row_id" "$w" "$i"
        done
    } > "$load_sql"
    "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U "$CLIENT_USER" -d postgres -At -f "$load_sql" >"$RUN_DIR/load_w${w}.out" 2>&1 &
    LOAD_PIDS+=($!)
done
load_deadline=$(( $(date +%s) + TIMEOUT * 2 ))
while :; do
    load_alive=0
    for pid in "${LOAD_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            load_alive=1
        fi
    done
    if [ "$load_alive" -eq 0 ]; then
        break
    fi
    if [ "$(date +%s)" -ge "$load_deadline" ]; then
        for pid in "${LOAD_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
        for pid in "${LOAD_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
        die "high-load sync commits exceeded bounded timeout ($((TIMEOUT * 2))s)"
    fi
    sleep 0.05
done
load_rc=0
for pid in "${LOAD_PIDS[@]}"; do
    if ! wait "$pid"; then load_rc=1; fi
done
LOAD_END_MS=$(now_epoch_ms)
if [ "$load_rc" -ne 0 ]; then
    for w in $(seq 1 "$LOAD_WORKERS"); do
        if [ -f "$RUN_DIR/load_w${w}.out" ]; then
            printf '%s: load worker %s output:\n' "$SCRIPT_NAME" "$w" >&2
            tail -n 20 "$RUN_DIR/load_w${w}.out" >&2 || true
        fi
    done
    die "one or more high-load sync commit workers failed"
fi
LOAD_ELAPSED_MS=$((LOAD_END_MS - LOAD_START_MS))
if [ "$LOAD_ELAPSED_MS" -lt 1 ]; then LOAD_ELAPSED_MS=1; fi
cat "$RUN_DIR"/load_w*.out 2>/dev/null | awk '/^Time: / {print $2}' > "$RUN_DIR/load_timings.txt"
LOAD_ACKED=$(wc -l < "$RUN_DIR/load_timings.txt" | tr -d ' ')
if [ "$LOAD_ACKED" != "$LOAD_TOTAL" ]; then
    die "high-load timing/ack count mismatch: got $LOAD_ACKED expected $LOAD_TOTAL"
fi
# Every worker must have produced the expected INSERT command tags too.
tag_count=$(cat "$RUN_DIR"/load_w*.out 2>/dev/null | grep -c '^INSERT 0 1$' || true)
if [ "$tag_count" != "$LOAD_TOTAL" ]; then
    die "high-load INSERT tag count mismatch: got $tag_count expected $LOAD_TOTAL"
fi
LOAD_STATS=$(sort -n "$RUN_DIR/load_timings.txt" | awk -v n="$LOAD_ACKED" '
    { a[NR] = $1; s += $1 }
    END {
        idx = int((n * 95 + 99) / 100)
        if (idx < 1) idx = 1
        if (idx > n) idx = n
        printf "%.3f %.3f %.3f %.3f", a[1], s / n, a[idx], a[n]
    }')
read -r LOAD_MIN_MS LOAD_AVG_MS LOAD_P95_MS LOAD_MAX_MS <<EOF
$LOAD_STATS
EOF
LOAD_COMMITS_PER_SEC=$(awk -v n="$LOAD_TOTAL" -v ms="$LOAD_ELAPSED_MS" 'BEGIN { printf "%.1f", (n * 1000.0) / ms }')
load_where="id >= 1001 AND id < $(( 1001 + LOAD_WORKERS * 1000 )) AND (id % 1000) BETWEEN 1 AND $LOAD_COMMITS"
LOAD_PRIMARY_COUNT=$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE $load_where" 2>/dev/null || true)
if [ "$LOAD_PRIMARY_COUNT" != "$LOAD_TOTAL" ]; then
    die "high-load acked rows missing on primary: count=$LOAD_PRIMARY_COUNT expected=$LOAD_TOTAL"
fi
load_checksum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE $load_where"
LOAD_PRIMARY_SUM=$(p_sql -c "$load_checksum_sql" 2>/dev/null || true)
load_lsn=$(p_sql -c "SELECT pg_current_wal_lsn()" 2>/dev/null || true)
load_end=$(( $(date +%s) + TIMEOUT ))
LOAD_STANDBY_SUM=""
while :; do
    load_caught=$(r1_sql -c "SELECT (pg_last_wal_replay_lsn() >= '$load_lsn'::pg_lsn)" 2>/dev/null || true)
    LOAD_STANDBY_SUM=$(r1_sql -c "$load_checksum_sql" 2>/dev/null || true)
    if [ "$load_caught" = "t" ] && [ "$LOAD_STANDBY_SUM" = "$LOAD_PRIMARY_SUM" ]; then
        break
    fi
    if [ "$(date +%s)" -ge "$load_end" ]; then
        die "high-load rows did not replay/catch up on sync standby s1 within ${TIMEOUT}s (primary='$LOAD_PRIMARY_SUM' s1='$LOAD_STANDBY_SUM' lsn='$load_lsn' caught='$load_caught')"
    fi
    sleep 0.2
done
LOAD_ALL_PRIMARY=1
LOAD_ALL_STANDBY=1
LOAD_SYNC_STATE=$(p_sql -c "SELECT sync_state FROM pg_stat_replication WHERE application_name = 's1'" 2>/dev/null || true)
if [ "$LOAD_SYNC_STATE" != "sync" ]; then
    die "sync standby s1 state after high-load='$LOAD_SYNC_STATE' (expected sync)"
fi
if awk -v avg="$LOAD_AVG_MS" -v lim="$LOAD_MAX_AVG_MS" 'BEGIN { exit !(avg > lim) }'; then
    die "high-load average commit latency ${LOAD_AVG_MS}ms exceeded disposable sanity bound ${LOAD_MAX_AVG_MS}ms (not a production SLA)"
fi
record_step "high_load_sync" "PASS" "bounded load: workers=$LOAD_WORKERS commits_per_worker=$LOAD_COMMITS total=$LOAD_TOTAL acked=$LOAD_ACKED elapsed=${LOAD_ELAPSED_MS}ms throughput=${LOAD_COMMITS_PER_SEC}/s commit_latency_ms min=$LOAD_MIN_MS avg=$LOAD_AVG_MS p95=$LOAD_P95_MS max=$LOAD_MAX_MS (avg sanity bound ${LOAD_MAX_AVG_MS}ms, not production SLA); sync standby s1 state=$LOAD_SYNC_STATE; all acked rows present on primary+s1 checksum=$LOAD_PRIMARY_SUM" "$(( $(now_ms) - t0 ))"

# --- Step 6d: bounded sustained soak + pause/restart faults ---------------

if [ "$SOAK_SECONDS" -gt 0 ]; then
    CURRENT_STEP="soak_sync_faults"
    t0=$(now_ms)
    reload_sync_names "s1"
    wait_sync_state "s1 sync before soak" "s1" 1 "sync"
    SOAK_ENABLED=1
    SOAK_START_EPOCH=$(date +%s)
    SOAK_START_MS=$(now_epoch_ms)
    SOAK_END_EPOCH=$(( SOAK_START_EPOCH + SOAK_SECONDS ))
    for w in $(seq 1 "$SOAK_WORKERS"); do
        soak_worker "$w" "$RUN_DIR/soak_w${w}.tsv" "$SOAK_END_EPOCH" >"$RUN_DIR/soak_w${w}.err" 2>&1 &
        SOAK_PIDS+=($!)
    done
    sleep 1
    # Pause the sync standby (~25% into the soak): queued commits must block on
    # SyncRep, then release after SIGCONT without losing acked rows.
    pause_at=$(( SOAK_SECONDS / 4 ))
    if [ "$pause_at" -lt 1 ]; then pause_at=1; fi
    pause_target=$(( SOAK_START_EPOCH + pause_at ))
    while [ "$(date +%s)" -lt "$pause_target" ]; do sleep 0.2; done
    stop_tree "$R1_DATA"
    sleep 0.5
    # C semantics: statement_timeout does not interrupt a synchronous commit
    # wait (finish_xact_command disables statement timeout before commit); the
    # waiter must still block on SyncRep and release when the standby resumes.
    SOAK_TIMEOUT_OUT="$RUN_DIR/soak_statement_timeout.out"
    start_background_commit "$SOAK_TIMEOUT_OUT" "SET statement_timeout='200ms'; SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (450, 'soak_statement_timeout');"
    sleep 1.0
    if ! client_alive; then
        cont_tree "$R1_DATA"
        die "soak pause: statement_timeout interrupted the SyncRep wait (expected C semantics: still waiting)"
    fi
    soak_timeout_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%soak_statement_timeout%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$soak_timeout_wait" != "SyncRep" ]; then
        cont_tree "$R1_DATA"
        die "soak pause: statement_timeout probe wait_event='$soak_timeout_wait' (expected SyncRep)"
    fi
    SOAK_STATEMENT_TIMEOUT_IGNORED=1
    SOAK_PAUSE_WAITERS=$(p_sql -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'" 2>/dev/null || true)
    case "$SOAK_PAUSE_WAITERS" in ''|*[!0-9]*) SOAK_PAUSE_WAITERS=0 ;; esac
    if [ "$SOAK_PAUSE_WAITERS" -lt 1 ]; then
        cont_tree "$R1_DATA"
        die "soak pause: expected queued SyncRep waiters while s1 paused, got $SOAK_PAUSE_WAITERS"
    fi
    SOAK_PAUSE_INJECTED=1
    cont_tree "$R1_DATA"
    wait_client_complete "soak statement_timeout probe after s1 resume" "$TIMEOUT"
    if ! grep -q "INSERT 0 1" "$SOAK_TIMEOUT_OUT"; then
        die "soak statement_timeout probe output unexpected: $(cat "$SOAK_TIMEOUT_OUT")"
    fi
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 450" 2>/dev/null || true)" != "1" ]; then
        die "soak statement_timeout probe row 450 missing on primary"
    fi
    wait_for_r1_sql "soak statement_timeout probe row 450 applied on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 450" "1"
    # Probe completion + row 450 replay proves queued waiters released on
    # resume; do not busy-wait for zero waiters because active soak workers
    # legitimately occupy SyncRep almost continuously under proxy delay.
    # Kill and restart the sync standby (~55% into the soak): queued commits
    # must block until the standby reconnects and acknowledges WAL.
    restart_at=$(( SOAK_SECONDS * 55 / 100 ))
    if [ "$restart_at" -le "$pause_at" ]; then restart_at=$(( pause_at + 1 )); fi
    restart_target=$(( SOAK_START_EPOCH + restart_at ))
    while [ "$(date +%s)" -lt "$restart_target" ]; do sleep 0.2; done
    kill_tree "$R1_DATA"
    sleep 1.0
    SOAK_RESTART_WAITERS=$(p_sql -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'SyncRep'" 2>/dev/null || true)
    case "$SOAK_RESTART_WAITERS" in ''|*[!0-9]*) SOAK_RESTART_WAITERS=0 ;; esac
    if [ "$SOAK_RESTART_WAITERS" -lt 1 ]; then
        die "soak restart: expected queued SyncRep waiters while sync standby s1 was killed, got $SOAK_RESTART_WAITERS"
    fi
    SOAK_RESTART_INJECTED=1
    soak_lines_at_kill=0
    for w in $(seq 1 "$SOAK_WORKERS"); do
        soak_f="$RUN_DIR/soak_w${w}.tsv"
        if [ -f "$soak_f" ]; then
            soak_n=$(wc -l < "$soak_f" | tr -d ' ')
            soak_lines_at_kill=$(( soak_lines_at_kill + soak_n ))
        fi
    done
    start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT" "$R1_CONNINFO"
    wait_ready_port "$REPLICA1_PORT" "restarted s1 during soak" "$R1_LOG" "$R1_DATA"
    wait_for_sql "s1 reconnects streaming during soak" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming') = 1" "t"
    wait_for_sql "s1 sync during soak" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
    # A blocked pre-restart commit must release and be acknowledged after
    # reconnect (tsv line count increases), proving queued waiters drained.
    soak_release_end=$(( $(date +%s) + TIMEOUT ))
    while :; do
        soak_lines_now=0
        for w in $(seq 1 "$SOAK_WORKERS"); do
            soak_f="$RUN_DIR/soak_w${w}.tsv"
            if [ -f "$soak_f" ]; then
                soak_n=$(wc -l < "$soak_f" | tr -d ' ')
                soak_lines_now=$(( soak_lines_now + soak_n ))
            fi
        done
        if [ "$soak_lines_now" -gt "$soak_lines_at_kill" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "$soak_release_end" ]; then
            die "soak restart: queued SyncRep waiters did not release after s1 reconnected (acked lines stuck at $soak_lines_now)"
        fi
        sleep 0.05
    done
    SOAK_QUEUED_RELEASED=1
    soak_deadline=$(( $(date +%s) + TIMEOUT * 2 + SOAK_SECONDS ))
    while :; do
        soak_alive=0
        for pid in "${SOAK_PIDS[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then soak_alive=1; fi
        done
        if [ "$soak_alive" -eq 0 ]; then break; fi
        if [ "$(date +%s)" -ge "$soak_deadline" ]; then
            for pid in "${SOAK_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
            for pid in "${SOAK_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
            die "soak workers exceeded bounded timeout"
        fi
        sleep 0.1
    done
    SOAK_END_MS=$(now_epoch_ms)
    SOAK_ELAPSED_MS=$(( SOAK_END_MS - SOAK_START_MS ))
    if [ "$SOAK_ELAPSED_MS" -lt 1 ]; then SOAK_ELAPSED_MS=1; fi
    for pid in "${SOAK_PIDS[@]}"; do
        if ! wait "$pid"; then SOAK_ERRORS=$((SOAK_ERRORS + 1)); fi
    done
    SOAK_PIDS=()
    for w in $(seq 1 "$SOAK_WORKERS"); do
        if [ -s "$RUN_DIR/soak_w${w}.err" ] && grep -q '^ERROR' "$RUN_DIR/soak_w${w}.err"; then
            SOAK_ERRORS=$((SOAK_ERRORS + 1))
        fi
    done
    if [ "$SOAK_ERRORS" -ne 0 ]; then
        for w in $(seq 1 "$SOAK_WORKERS"); do
            if [ -s "$RUN_DIR/soak_w${w}.err" ]; then
                printf '%s: soak worker %s errors:\n' "$SCRIPT_NAME" "$w" >&2
                tail -n 10 "$RUN_DIR/soak_w${w}.err" >&2 || true
            fi
        done
        die "soak worker errors/timeouts: $SOAK_ERRORS"
    fi
    : > "$RUN_DIR/soak_timings.tsv"
    soak_where_parts=()
    SOAK_ACKED=0
    for w in $(seq 1 "$SOAK_WORKERS"); do
        soak_f="$RUN_DIR/soak_w${w}.tsv"
        if [ -f "$soak_f" ]; then
            cat "$soak_f" >> "$RUN_DIR/soak_timings.tsv"
            soak_n=$(wc -l < "$soak_f" | tr -d ' ')
        else
            soak_n=0
        fi
        SOAK_ACKED=$(( SOAK_ACKED + soak_n ))
        if [ "$soak_n" -gt 0 ]; then
            soak_base=$(( 200000 + (w - 1) * 100000 ))
            soak_where_parts+=("(id >= $((soak_base + 1)) AND id <= $((soak_base + soak_n)))")
        fi
    done
    if [ "$SOAK_ACKED" -lt 1 ]; then
        die "soak produced no acknowledged commits"
    fi
    soak_where=""
    for soak_part in "${soak_where_parts[@]}"; do
        if [ -z "$soak_where" ]; then
            soak_where=$soak_part
        else
            soak_where="$soak_where OR $soak_part"
        fi
    done
    SOAK_STATS=$(sort -k2,2n "$RUN_DIR/soak_timings.tsv" | awk -v n="$SOAK_ACKED" '
        { a[NR] = $2; s += $2 }
        END {
            p50 = int((n * 50 + 99) / 100); if (p50 < 1) p50 = 1; if (p50 > n) p50 = n;
            p95 = int((n * 95 + 99) / 100); if (p95 < 1) p95 = 1; if (p95 > n) p95 = n;
            p99 = int((n * 99 + 99) / 100); if (p99 < 1) p99 = 1; if (p99 > n) p99 = n;
            printf "%.3f %.3f %.3f %.3f %.3f %.3f", a[1]/1e6, (s/n)/1e6, a[p50]/1e6, a[p95]/1e6, a[p99]/1e6, a[n]/1e6
        }')
    read -r SOAK_MIN_MS SOAK_AVG_MS SOAK_P50_MS SOAK_P95_MS SOAK_P99_MS SOAK_MAX_MS <<EOF
$SOAK_STATS
EOF
    SOAK_COMMITS_PER_SEC=$(awk -v n="$SOAK_ACKED" -v ms="$SOAK_ELAPSED_MS" 'BEGIN { printf "%.1f", (n * 1000.0) / ms }')
    SOAK_PRIMARY_COUNT=$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE $soak_where" 2>/dev/null || true)
    if [ "$SOAK_PRIMARY_COUNT" != "$SOAK_ACKED" ]; then
        die "soak acked rows missing/extra on primary: count=$SOAK_PRIMARY_COUNT expected=$SOAK_ACKED"
    fi
    soak_checksum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE $soak_where"
    SOAK_PRIMARY_SUM=$(p_sql -c "$soak_checksum_sql" 2>/dev/null || true)
    soak_lsn=$(p_sql -c "SELECT pg_current_wal_lsn()" 2>/dev/null || true)
    soak_end_wait=$(( $(date +%s) + TIMEOUT ))
    SOAK_STANDBY_SUM=""
    while :; do
        soak_caught=$(r1_sql -c "SELECT (pg_last_wal_replay_lsn() >= '$soak_lsn'::pg_lsn)" 2>/dev/null || true)
        SOAK_STANDBY_SUM=$(r1_sql -c "$soak_checksum_sql" 2>/dev/null || true)
        if [ "$soak_caught" = "t" ] && [ "$SOAK_STANDBY_SUM" = "$SOAK_PRIMARY_SUM" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "$soak_end_wait" ]; then
            die "soak acked rows did not replay/catch up on sync standby s1 within ${TIMEOUT}s (primary='$SOAK_PRIMARY_SUM' s1='$SOAK_STANDBY_SUM' lsn='$soak_lsn' caught='$soak_caught')"
        fi
        sleep 0.2
    done
    SOAK_ALL_PRIMARY=1
    SOAK_ALL_STANDBY=1
    SOAK_SYNC_STATE=$(p_sql -c "SELECT sync_state FROM pg_stat_replication WHERE application_name = 's1'" 2>/dev/null || true)
    if [ "$SOAK_SYNC_STATE" != "sync" ]; then
        die "soak sync standby state='$SOAK_SYNC_STATE' (expected sync)"
    fi
    if awk -v avg="$SOAK_AVG_MS" -v lim="$SOAK_MAX_AVG_MS" 'BEGIN { exit !(avg > lim) }'; then
        die "soak average commit latency ${SOAK_AVG_MS}ms exceeded disposable sanity bound ${SOAK_MAX_AVG_MS}ms (not a production SLA)"
    fi
    record_step "soak_sync_faults" "PASS" "bounded soak: requested=${SOAK_SECONDS}s workers=$SOAK_WORKERS acked=$SOAK_ACKED elapsed=${SOAK_ELAPSED_MS}ms throughput=${SOAK_COMMITS_PER_SEC}/s commit_latency_ms min=$SOAK_MIN_MS avg=$SOAK_AVG_MS p50=$SOAK_P50_MS p95=$SOAK_P95_MS p99=$SOAK_P99_MS max=$SOAK_MAX_MS (avg sanity bound ${SOAK_MAX_AVG_MS}ms, not production SLA); worker_errors=$SOAK_ERRORS; sync standby pause injected with queued SyncRep waiters=$SOAK_PAUSE_WAITERS and released (statement_timeout=200ms ignored during SyncRep wait per C semantics, row 450 released/applied); kill/restart injected with queued SyncRep waiters=$SOAK_RESTART_WAITERS and released; all acked rows present on primary+s1 checksum=$SOAK_PRIMARY_SUM; s1 state=$SOAK_SYNC_STATE" "$(( $(now_ms) - t0 ))"
else
    info "soak: disabled (--soak-seconds 0)"
fi


# --- Step 6d2: optional TCP partition proxy (freeze/drop/delay) ------------

if [ "$PARTITION_PROXY" -eq 1 ]; then
    CURRENT_STEP="partition_proxy"
    t0=$(now_ms)
    PROXY_ENABLED=1
    info "partition proxy: verifying sync streaming through 127.0.0.1:$PROXY_PORT (delay ${PROXY_DELAY_MS}ms/direction)"
    if [ -z "$PROXY_PID" ] || ! kill -0 "$PROXY_PID" 2>/dev/null; then
        die "partition proxy process is not running"
    fi
    reload_sync_names "s1"
    wait_sync_state "s1 sync through partition proxy" "s1" 1 "sync"
    wait_for_sql "s1 streaming through partition proxy" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_state = 'sync') = 1" "t"
    if ! grep -q 'event=accept' "$PROXY_LOG" 2>/dev/null; then
        die "partition proxy log shows no accepted standby connection ($PROXY_LOG)"
    fi
    PROXY_STREAMING=1
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if ! client_psql "$PROXY_PORT" -c "SELECT 1" >/dev/null 2>&1; then
            die "TLS verify-full client connection through partition proxy failed"
        fi
        proxy_ws_ssl=$(p_sql -c "SELECT count(*) FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name = 's1' AND s.ssl" 2>/dev/null || true)
        if [ "$proxy_ws_ssl" != "1" ]; then
            die "s1 walsender through partition proxy is not TLS (count='$proxy_ws_ssl')"
        fi
        PROXY_WALSENDER_SSL=1
        PROXY_TLS_THROUGH_PROXY=1
    fi
    # Freeze proxy with SIGSTOP: bytes remain unforwarded, so a synchronous
    # commit must block on SyncRep and must not be silently acknowledged.
    if ! kill -STOP "$PROXY_PID" 2>/dev/null; then
        die "could not SIGSTOP partition proxy pid $PROXY_PID"
    fi
    sleep 0.4
    PROXY_FREEZE_OUT="$RUN_DIR/partition_freeze.out"
    start_background_commit "$PROXY_FREEZE_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (500, 'proxy_freeze');"
    sleep 1.5
    if ! client_alive; then
        kill -CONT "$PROXY_PID" 2>/dev/null || true
        die "sync commit completed while partition proxy was frozen (SIGSTOP)"
    fi
    PROXY_FREEZE_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%proxy_freeze%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$PROXY_FREEZE_WAIT_EVENT" != "SyncRep" ]; then
        kill -CONT "$PROXY_PID" 2>/dev/null || true
        die "frozen-proxy commit wait_event='$PROXY_FREEZE_WAIT_EVENT' (expected SyncRep)"
    fi
    PROXY_FREEZE_INJECTED=1
    PROXY_FREEZE_BLOCKED=1
    if ! kill -CONT "$PROXY_PID" 2>/dev/null; then
        die "could not SIGCONT partition proxy pid $PROXY_PID"
    fi
    wait_client_complete "sync commit after proxy freeze resume" "$TIMEOUT"
    if ! grep -q "INSERT 0 1" "$PROXY_FREEZE_OUT"; then
        die "frozen-proxy commit output unexpected: $(cat "$PROXY_FREEZE_OUT")"
    fi
    PROXY_FREEZE_RESUMED=1
    PROXY_FREEZE_ACKED=1
    PROXY_FREEZE_ROWS="500"
    wait_for_r1_sql "freeze acked row 500 on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 500" "1"
    PROXY_FREEZE_STANDBY_OK=1
    # Bounded per-direction delay measurement through the proxy (multi-host
    # latency approximation; not a production network/SLA measurement).
    PROXY_LATENCY_SQL="$RUN_DIR/proxy_latency.sql"
    {
        printf 'SET synchronous_commit=on;\n'
        printf '\\timing on\n'
        for i in $(seq 1 "$PROXY_LATENCY_COMMITS"); do
            printf "INSERT INTO sync_drill_items VALUES (%s, 'proxy_latency_%s');\n" "$((5500 + i))" "$i"
        done
    } > "$PROXY_LATENCY_SQL"
    PROXY_LATENCY_OUT="$RUN_DIR/proxy_latency.out"
    if ! "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PRIMARY_PORT" \
        -U "$CLIENT_USER" -d postgres -At -f "$PROXY_LATENCY_SQL" >"$PROXY_LATENCY_OUT" 2>&1; then
        tail -n 30 "$PROXY_LATENCY_OUT" >&2 || true
        die "bounded proxy-delay latency commits failed"
    fi
    grep '^Time: ' "$PROXY_LATENCY_OUT" | awk '{print $2}' > "$RUN_DIR/proxy_latency_timings.txt" || true
    PROXY_LATENCY_ACKED=$(wc -l < "$RUN_DIR/proxy_latency_timings.txt" | tr -d ' ')
    if [ "$PROXY_LATENCY_ACKED" != "$PROXY_LATENCY_COMMITS" ]; then
        die "proxy-latency ack/timing count mismatch: got $PROXY_LATENCY_ACKED expected $PROXY_LATENCY_COMMITS"
    fi
    proxy_tag_count=$(grep -c '^INSERT 0 1$' "$PROXY_LATENCY_OUT" || true)
    if [ "$proxy_tag_count" != "$PROXY_LATENCY_COMMITS" ]; then
        die "proxy-latency INSERT tag count mismatch: got $proxy_tag_count expected $PROXY_LATENCY_COMMITS"
    fi
    PROXY_STATS=$(sort -n "$RUN_DIR/proxy_latency_timings.txt" | awk -v n="$PROXY_LATENCY_ACKED" '
        { a[NR] = $1; s += $1 }
        END {
            if (n < 1) exit 1
            p50 = int((n * 50 + 99) / 100); if (p50 < 1) p50 = 1; if (p50 > n) p50 = n;
            p95 = int((n * 95 + 99) / 100); if (p95 < 1) p95 = 1; if (p95 > n) p95 = n;
            p99 = int((n * 99 + 99) / 100); if (p99 < 1) p99 = 1; if (p99 > n) p99 = n;
            printf "%.3f %.3f %.3f %.3f %.3f %.3f", a[1], s / n, a[p50], a[p95], a[p99], a[n]
        }')
    read -r PROXY_LATENCY_MIN_MS PROXY_LATENCY_AVG_MS PROXY_LATENCY_P50_MS PROXY_LATENCY_P95_MS PROXY_LATENCY_P99_MS PROXY_LATENCY_MAX_MS <<EOF
$PROXY_STATS
EOF
    if [ "$PROXY_DELAY_MS" -gt 0 ]; then
        if awk -v avg="$PROXY_LATENCY_AVG_MS" -v d="$PROXY_DELAY_MS" 'BEGIN { exit !(avg < d) }'; then
            die "proxy-delay average commit latency ${PROXY_LATENCY_AVG_MS}ms is below configured one-way delay ${PROXY_DELAY_MS}ms (delay not applied?)"
        fi
    fi
    if awk -v avg="$PROXY_LATENCY_AVG_MS" -v lim="$PROXY_MAX_AVG_MS" 'BEGIN { exit !(avg > lim) }'; then
        die "proxy-delay average commit latency ${PROXY_LATENCY_AVG_MS}ms exceeded disposable sanity bound ${PROXY_MAX_AVG_MS}ms (not a production SLA)"
    fi
    proxy_lat_where="id BETWEEN 5501 AND $((5500 + PROXY_LATENCY_COMMITS))"
    proxy_lat_checksum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE $proxy_lat_where"
    PROXY_LATENCY_SUM=$(p_sql -c "$proxy_lat_checksum_sql" 2>/dev/null || true)
    case "$PROXY_LATENCY_SUM" in
        "$PROXY_LATENCY_ACKED":*) ;;
        *) die "proxy-latency primary check mismatch: '$PROXY_LATENCY_SUM' expected $PROXY_LATENCY_ACKED rows" ;;
    esac
    wait_for_r1_sql "proxy-latency acked rows applied on s1" "$TIMEOUT" "$proxy_lat_checksum_sql" "$PROXY_LATENCY_SUM"
    # Drop the partition: close active connections and reject new ones
    # (deterministic partition while the listener stays bound). A sync commit
    # must block while the old primary stays writable for local commits;
    # standby stays in recovery (no automatic failover/fencing is claimed).
    info "partition proxy: dropping active connections and rejecting new connects (SIGUSR1)"
    if ! kill -USR1 "$PROXY_PID" 2>/dev/null; then
        die "could not signal partition proxy drop (SIGUSR1) pid $PROXY_PID"
    fi
    PROXY_DROP_INJECTED=1
    wait_for_sql "s1 walsender gone after proxy drop" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1') = 0" "t"
    PROXY_DROP_OUT="$RUN_DIR/partition_drop.out"
    start_background_commit "$PROXY_DROP_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (510, 'proxy_drop');"
    sleep 1.5
    if ! client_alive; then
        die "sync commit completed while partition proxy was down (silent ack risk)"
    fi
    PROXY_DROP_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%proxy_drop%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$PROXY_DROP_WAIT_EVENT" != "SyncRep" ]; then
        die "partition-dropped commit wait_event='$PROXY_DROP_WAIT_EVENT' (expected SyncRep)"
    fi
    PROXY_DROP_BLOCKED=1
    if ! p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (511, 'proxy_partition_local');" >/dev/null 2>&1; then
        die "local commit on old primary failed while sync standby was partitioned"
    fi
    PROXY_DROP_LOCAL_ACKED=1
    PROXY_OLD_PRIMARY_WRITABLE=1
    if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "partitioned standby s1 unexpectedly left recovery (automatic promotion claimed?)"
    fi
    PROXY_STANDBY_IN_RECOVERY=1
    PROXY_AUTOMATIC_FAILOVER=0
    PROXY_AUTOMATIC_FENCING=0
    info "partition proxy: resuming forwarding (SIGUSR2) and waiting for s1 reconnect/catch-up"
    if ! kill -USR2 "$PROXY_PID" 2>/dev/null; then
        die "could not signal partition proxy resume (SIGUSR2) pid $PROXY_PID"
    fi
    wait_for_sql "s1 reconnects streaming through resumed proxy" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming') = 1" "t"
    wait_sync_state "s1 sync after partition proxy resume" "s1" 1 "sync"
    wait_client_complete "sync commit after partition proxy resume" "$TIMEOUT"
    if ! grep -q "INSERT 0 1" "$PROXY_DROP_OUT"; then
        die "partition-dropped commit output unexpected: $(cat "$PROXY_DROP_OUT")"
    fi
    PROXY_RECONNECTED=1
    PROXY_RESUME_ACKED=1
    wait_for_r1_sql "drop acked row 510 + local row 511 on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id IN (510, 511)" "2"
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (512, 'proxy_resumed');" >/dev/null \
        || die "resumed sync commit after partition failed"
    wait_for_r1_sql "resumed row 512 on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 512" "1"
    PROXY_DROP_ROWS=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id IN (500, 510, 511, 512)" 2>/dev/null || true)
    if [ "$PROXY_DROP_ROWS" != "500,510,511,512" ]; then
        die "partition acked row set unexpected: '$PROXY_DROP_ROWS'"
    fi
    proxy_sum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id IN (500, 510, 511, 512)"
    proxy_p_sum=$(p_sql -c "$proxy_sum_sql" 2>/dev/null || true)
    proxy_r1_sum=$(r1_sql -c "$proxy_sum_sql" 2>/dev/null || true)
    if [ -z "$proxy_p_sum" ] || [ "$proxy_p_sum" != "$proxy_r1_sum" ]; then
        die "partition acked-row checksum mismatch primary='$proxy_p_sum' s1='$proxy_r1_sum'"
    fi
    PROXY_ACKED_CHECKSUM=$proxy_p_sum
    PROXY_CONNECTIONS=$(grep -c 'event=accept' "$PROXY_LOG" 2>/dev/null || true)
    case "$PROXY_CONNECTIONS" in ''|*[!0-9]*) PROXY_CONNECTIONS=0 ;; esac
    if [ "$PROXY_CONNECTIONS" -lt 2 ]; then
        die "expected at least 2 accepted proxy connections (initial + reconnect), got $PROXY_CONNECTIONS"
    fi
    proxy_tls_detail=""
    if [ "$TLS_SCRAM" -eq 1 ]; then
        proxy_tls_detail="; TLS end-to-end verify-full via proxy + s1 walsender ssl through proxy"
    fi
    record_step "partition_proxy" "PASS" "proxy streaming through 127.0.0.1:$PROXY_PORT delay=${PROXY_DELAY_MS}ms/direction$proxy_tls_detail; SIGSTOP freeze blocked sync commit (wait_event $PROXY_FREEZE_WAIT_EVENT) and resumed/acked row 500 applied on s1; SIGUSR1 partition drop closed active connections/rejected new ones, sync commit blocked (wait_event $PROXY_DROP_WAIT_EVENT), old primary stayed writable for local row 511 while s1 remained in recovery (unfenced old primary; no automatic failover/fencing claimed); SIGUSR2 resume reconnected/caught up, released/acked row 510 and resumed row 512; acked rows=[$PROXY_DROP_ROWS] checksum=$PROXY_ACKED_CHECKSUM; bounded latency commits=$PROXY_LATENCY_ACKED ms min=$PROXY_LATENCY_MIN_MS avg=$PROXY_LATENCY_AVG_MS p50=$PROXY_LATENCY_P50_MS p95=$PROXY_LATENCY_P95_MS p99=$PROXY_LATENCY_P99_MS max=$PROXY_LATENCY_MAX_MS (delay floor ${PROXY_DELAY_MS}ms, sanity bound ${PROXY_MAX_AVG_MS}ms, not production SLA); proxy accepted connections=$PROXY_CONNECTIONS" "$(( $(now_ms) - t0 ))"
fi

# --- Step 6e: optional cascading synchronous standby (primary -> s1 -> s3) --

if [ "$CASCADE" -eq 1 ]; then
    CURRENT_STEP="cascade_sync"
    t0=$(now_ms)
    CASCADE_ENABLED=1
    reload_sync_names "s1"
    wait_sync_state "s1 sync before cascade" "s1" 1 "sync"
    info "cascade: creating cascaded standby s3 via pg_basebackup from primary; s3 streams from s1 on port $CASCADE_PORT"
    prepare_third_data "$PRIMARY_PORT" "r3-cascade" ""
    start_replica_process "$R3_DATA" "$R3_LOG" "$CASCADE_PORT" "$R3_CONNINFO"
    wait_ready_port "$CASCADE_PORT" "cascaded standby s3" "$R3_LOG" "$R3_DATA"
    if [ "$(r3_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "cascaded s3 is not in recovery"
    fi
    wait_for_r1_sql "cascaded s3 streaming from s1" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's3' AND state = 'streaming') = 1" "t"
    if [ "$(p_sql -c "SELECT count(*) FROM pg_stat_replication WHERE application_name = 's3'" 2>/dev/null || true)" != "0" ]; then
        die "cascaded s3 unexpectedly connected directly to primary"
    fi
    # C syncrep.c: cascading walsenders are never sync standbys (priority 0).
    r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = 's3';" >/dev/null \
        || die "ALTER SYSTEM synchronous_standby_names='s3' on s1 failed"
    r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on s1 failed"
    wait_for_r1_sql "cascading walsender stays async priority 0 despite s1 sync names" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's3' AND sync_priority = 0 AND sync_state = 'async') = 1" "t"
    CASCADE_SYNC_PRIORITY=$(r1_sql -c "SELECT sync_priority FROM pg_stat_replication WHERE application_name = 's3'" 2>/dev/null || true)
    CASCADE_SYNC_STATE=$(r1_sql -c "SELECT sync_state FROM pg_stat_replication WHERE application_name = 's3'" 2>/dev/null || true)
    if [ "$CASCADE_SYNC_PRIORITY" != "0" ] || [ "$CASCADE_SYNC_STATE" != "async" ]; then
        die "cascading s3 priority/state unexpected: priority='$CASCADE_SYNC_PRIORITY' state='$CASCADE_SYNC_STATE'"
    fi
    CASCADE_SYNC_NAMES_IGNORED=1
    r1_sql -c "ALTER SYSTEM RESET synchronous_standby_names;" >/dev/null \
        || die "ALTER SYSTEM RESET synchronous_standby_names on s1 failed"
    r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on s1 after reset failed"
    wait_for_r1_sql "s1 restored synchronous_standby_names=s1" "$TIMEOUT" \
        "SELECT current_setting('synchronous_standby_names')" "s1"
    # Acked rows flow through the cascade; primary's sync standby is s1.
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (600, 'cascade_on');" >/dev/null \
        || die "cascade synchronous_commit=on commit failed"
    p_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (601, 'cascade_write');" >/dev/null \
        || die "cascade synchronous_commit=remote_write commit failed"
    p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (602, 'cascade_apply');" >/dev/null \
        || die "cascade synchronous_commit=remote_apply commit failed"
    wait_for_r1_sql "cascade rows 600..602 on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 600 AND 602" "3"
    wait_for_r3_sql "cascade rows 600..602 on s3" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 600 AND 602" "3"
    cascade_r1_rows=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 600 AND 602" 2>/dev/null || true)
    cascade_r3_rows=$(r3_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 600 AND 602" 2>/dev/null || true)
    if [ "$cascade_r1_rows" != "600,601,602" ] || [ "$cascade_r3_rows" != "$cascade_r1_rows" ]; then
        die "cascade rows mismatch s1='$cascade_r1_rows' s3='$cascade_r3_rows'"
    fi
    # Pause direct sync standby s1 replay: remote_apply must block on primary
    # while the cascading sender still serves received-not-replayed WAL to s3.
    r1_sql -c "SELECT pg_wal_replay_pause()" >/dev/null || die "pg_wal_replay_pause on s1 failed (cascade)"
    if [ "$(r1_sql -c "SELECT pg_is_wal_replay_paused()" 2>/dev/null || true)" != "t" ]; then
        die "s1 did not report replay paused (cascade)"
    fi
    start_background_commit "$RUN_DIR/cascade_paused_apply.out" \
        "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (603, 'cascade_paused_apply');"
    sleep 1.5
    if ! client_alive; then
        die "remote_apply commit did not block on primary while direct sync standby s1 replay was paused (cascade)"
    fi
    CASCADE_PAUSE_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%cascade_paused_apply%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$CASCADE_PAUSE_WAIT_EVENT" != "SyncRep" ]; then
        die "cascade remote_apply wait_event='$CASCADE_PAUSE_WAIT_EVENT' (expected SyncRep)"
    fi
    wait_for_r3_sql "cascaded s3 receives row 603 while s1 replay paused" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 603" "1"
    if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 603" 2>/dev/null || true)" != "0" ]; then
        die "row 603 unexpectedly visible on s1 while replay paused"
    fi
    CASCADE_PAUSE_RECEIVED=1
    r1_sql -c "SELECT pg_wal_replay_resume()" >/dev/null || die "pg_wal_replay_resume on s1 failed (cascade)"
    wait_client_complete "cascade remote_apply after s1 replay resume" "$TIMEOUT"
    if ! grep -q "INSERT 0 1" "$RUN_DIR/cascade_paused_apply.out"; then
        die "cascade remote_apply commit output unexpected: $(cat "$RUN_DIR/cascade_paused_apply.out")"
    fi
    wait_for_r1_sql "cascade row 603 on s1 after resume" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 603" "1"
    wait_for_r3_sql "cascade row 603 on s3 after resume" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 603" "1"
    # A dead cascaded standby must not block primary synchronous commits
    # (sync_standby_names on primary is only s1).
    kill_tree "$R3_DATA"
    sleep 0.8
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (604, 'cascade_dead_async');" >/dev/null \
        || die "primary sync commit blocked/failed while cascaded s3 was dead"
    CASCADE_DEAD_STANDBY_ACKED=1
    wait_for_r1_sql "cascade row 604 on s1 while s3 dead" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 604" "1"
    start_replica_process "$R3_DATA" "$R3_LOG" "$CASCADE_PORT" "$R3_CONNINFO"
    wait_ready_port "$CASCADE_PORT" "restarted cascaded s3" "$R3_LOG" "$R3_DATA"
    wait_for_r1_sql "s3 reconnects streaming on s1" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's3' AND state = 'streaming') = 1" "t"
    wait_for_r3_sql "cascaded s3 catches up rows 600..604" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 600 AND 604" "5"
    CASCADE_CAUGHT_UP=1
    cascade_checksum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id BETWEEN 600 AND 604"
    cascade_p_sum=$(p_sql -c "$cascade_checksum_sql" 2>/dev/null || true)
    cascade_r1_sum=$(r1_sql -c "$cascade_checksum_sql" 2>/dev/null || true)
    cascade_r3_sum=$(r3_sql -c "$cascade_checksum_sql" 2>/dev/null || true)
    if [ -z "$cascade_p_sum" ] || [ "$cascade_p_sum" != "$cascade_r1_sum" ] || [ "$cascade_p_sum" != "$cascade_r3_sum" ]; then
        die "cascade acked-row checksum mismatch primary='$cascade_p_sum' s1='$cascade_r1_sum' s3='$cascade_r3_sum'"
    fi
    CASCADE_ROWS=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 600 AND 604" 2>/dev/null || true)
    CASCADE_CHECKSUM=$cascade_p_sum
    if [ "$TLS_SCRAM" -eq 1 ]; then
        cascade_client_row=$(r3_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) \
            || die "cannot inspect cascaded s3 client TLS state: $cascade_client_row"
        cascade_client_ssl=${cascade_client_row%%|*}
        CASCADE_TLS_VERSION=${cascade_client_row#*|}
        if [ "$cascade_client_ssl" != "t" ] || [ -z "$CASCADE_TLS_VERSION" ]; then
            die "cascaded s3 client connection is not using TLS (got '$cascade_client_row')"
        fi
        cascade_walsender_row=$(r1_sql -F '|' -c "SELECT count(*), coalesce(max(s.version), '') FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name = 's3' AND s.ssl" 2>&1) \
            || die "cannot inspect cascaded walsender TLS state: $cascade_walsender_row"
        cascade_walsender_count=${cascade_walsender_row%%|*}
        CASCADE_WALSENDER_TLS_VERSION=${cascade_walsender_row#*|}
        if [ "$cascade_walsender_count" != "1" ]; then
            die "expected 1 TLS cascading walsender on s1, got count='$cascade_walsender_count' (row='$cascade_walsender_row')"
        fi
        case "$CASCADE_WALSENDER_TLS_VERSION" in
            TLSv1.2*|TLSv1.3*) ;;
            *) die "unexpected cascaded walsender TLS version '$CASCADE_WALSENDER_TLS_VERSION'" ;;
        esac
        CASCADE_WALSENDER_SSL=1
    fi
    record_step "cascade_sync" "PASS" "cascade: s3 pg_basebackup verified, streaming from s1 (not primary); s1 sync names='s3' still yields cascading walsender sync_priority=$CASCADE_SYNC_PRIORITY state=$CASCADE_SYNC_STATE (C synchronous cascade disallowed); acked on/remote_write/remote_apply rows=[$CASCADE_ROWS]; s1 replay paused: primary remote_apply blocked (wait_event $CASCADE_PAUSE_WAIT_EVENT) while s3 received/applied row 603 and s1 did not; resume released/committed; dead s3 did not block primary on row 604; restarted s3 caught up all rows checksum=$CASCADE_CHECKSUM${CASCADE_TLS_VERSION:+; cascade TLS client=$CASCADE_TLS_VERSION walsender=$CASCADE_WALSENDER_TLS_VERSION}" "$(( $(now_ms) - t0 ))"
fi

# --- Step 7: dead standby, promotion RPO=0, promoted sync reset ------------

CURRENT_STEP="promotion_rpo0"
t0=$(now_ms)
reload_sync_names "s1"
wait_sync_state "s1 sync before promotion" "s1" 1 "sync"
p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (400, 'acked_on');" >/dev/null || die "acked on commit failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (401, 'acked_apply');" >/dev/null || die "acked apply commit failed"
p_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (402, 'acked_write');" >/dev/null || die "acked write commit failed"
p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (403, 'acked_marker');" >/dev/null || die "acked marker commit failed"
acked_ids=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400 AND id <= 403" 2>/dev/null || true)
r1_ids=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400 AND id <= 403" 2>/dev/null || true)
if [ "$acked_ids" != "$r1_ids" ]; then
    die "acked rows differ before promotion: primary='$acked_ids' s1='$r1_ids'"
fi
primary_tli=$(p_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
case "$primary_tli" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
    *) die "unexpected primary timeline hex '$primary_tli'" ;;
esac
# Dead sync standby: switch to s2 (the sync standby), kill it, and verify a
# synchronous_commit=on commit blocks (no silent RPO>0 success) while a local
# commit still completes.
reload_sync_names "s2"
wait_sync_state "s2 sync before kill" "s2" 1 "sync"
kill_tree "$R2_DATA"
sleep 1.5
DEAD_OUT="$RUN_DIR/dead_standby.out"
start_background_commit "$DEAD_OUT" "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (410, 'dead_standby_blocks');"
sleep 1.5
if ! client_alive; then
    die "commit completed with sync standby s2 dead while synchronous_standby_names='s2'"
fi
dead_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%dead_standby_blocks%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$dead_wait" != "SyncRep" ]; then
    die "dead-standby commit wait_event='$dead_wait' (expected SyncRep)"
fi
dead_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%dead_standby_blocks%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ -z "$dead_victim" ]; then
    die "could not find dead-standby victim backend"
fi
p_sql -c "SELECT pg_cancel_backend($dead_victim)" >/dev/null 2>&1 || die "pg_cancel_backend on dead-standby waiter failed"
wait_client_complete "dead-standby canceled commit" "$TIMEOUT"
if ! grep -q "canceling wait for synchronous replication due to user request" "$DEAD_OUT"; then
    die "dead-standby canceled commit missing C warning: $(cat "$DEAD_OUT")"
fi
local_sql_rc=0
p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (411, 'local_during_dead');" >/dev/null 2>&1 || local_sql_rc=$?
if [ "$local_sql_rc" -ne 0 ]; then
    die "synchronous_commit=local failed while sync standby dead"
fi
# Switch back to live s1 as the sync standby, then kill the primary and
# promote s1 (still running; its postgresql.conf copied 's1').
reload_sync_names "s1"
wait_sync_state "s1 sync before promotion kill" "s1" 1 "sync"
kill_tree "$PRIMARY_DATA"
sleep 1
# Promote s1.
promote_out=$(r1_sql -c "SELECT pg_promote(true, 60)" 2>&1 || true)
if [ "$promote_out" != "t" ]; then
    die "pg_promote on s1 failed: $promote_out"
fi
wait_for_r1_sql "s1 out of recovery" "$TIMEOUT" "SELECT NOT pg_is_in_recovery()" "t"
if [ "$TLS_SCRAM" -eq 1 ]; then
    TLS_POST_ROW=$(r1_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) || die "cannot inspect promoted client TLS state: $TLS_POST_ROW"
    TLS_POST_SSL=${TLS_POST_ROW%%|*}
    TLS_POST_PROMOTE_VERSION=${TLS_POST_ROW#*|}
    if [ "$TLS_POST_SSL" != "t" ] || [ -z "$TLS_POST_PROMOTE_VERSION" ]; then
        die "promoted node client connection is not using TLS (got '$TLS_POST_ROW')"
    fi
fi
promoted_tli=$(r1_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
case "$promoted_tli" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
    *) die "unexpected promoted timeline hex '$promoted_tli'" ;;
esac
tl_primary=$((16#$primary_tli))
tl_promoted=$((16#$promoted_tli))
if [ "$tl_promoted" -ne $((tl_primary + 1)) ]; then
    die "promotion timeline did not bump: primary=$primary_tli promoted=$promoted_tli"
fi
promoted_ids=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id >= 400 AND id <= 403" 2>/dev/null || true)
if [ "$promoted_ids" != "$acked_ids" ]; then
    die "acked rows lost on promotion: expected '$acked_ids' got '$promoted_ids'"
fi
promoted_repl=$(r1_sql -c "SELECT count(*) FROM pg_stat_replication" 2>/dev/null || true)
expected_promoted_repl=0
if [ "$CASCADE" -eq 1 ]; then
    expected_promoted_repl=1
fi
if [ "$promoted_repl" != "$expected_promoted_repl" ]; then
    die "promoted pg_stat_replication count=$promoted_repl expected=$expected_promoted_repl (cascade=$CASCADE)"
fi
promoted_sync=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ "$promoted_sync" != "s1" ]; then
    die "promoted node did not retain copied synchronous_standby_names='s1' (got '$promoted_sync')"
fi
# A promoted node that still has synchronous_standby_names set must block
# new synchronous commits (documented PG behavior), and clearing the GUC
# must wake the waiter rather than hanging forever.
PROM_OUT="$RUN_DIR/promoted_still_sync.out"
"${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -h 127.0.0.1 -p "$REPLICA1_PORT" -U "$CLIENT_USER" -d postgres -At \
    -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (420, 'promoted_still_sync');" >"$PROM_OUT" 2>&1 &
PENDING_CLIENT_PID=$!
sleep 1.2
if ! client_alive; then
    die "promoted node commit with synchronous_standby_names still set did not block"
fi
prom_wait=$(r1_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%promoted_still_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
if [ "$prom_wait" != "SyncRep" ]; then
    die "promoted sync wait_event='$prom_wait' (expected SyncRep)"
fi
r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null || die "ALTER SYSTEM clear sync names on promoted node failed"
r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on promoted node failed"
wait_client_complete "promoted commit after clearing sync names" "$TIMEOUT"
if ! grep -q "INSERT 0 1" "$PROM_OUT"; then
    die "promoted commit output unexpected: $(cat "$PROM_OUT")"
fi
cleared_sync=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
if [ -n "$cleared_sync" ]; then
    die "promoted synchronous_standby_names not cleared: '$cleared_sync'"
fi
if ! "${CLIENT_ENV[@]}" "$PG_PSQL" -X -w -h 127.0.0.1 -p "$REPLICA1_PORT" -U "$CLIENT_USER" -d postgres -At \
    -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (421, 'promoted_cleared');" >/dev/null 2>&1; then
    die "promoted commit after clearing sync names failed"
fi
if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 421" 2>/dev/null || true)" != "1" ]; then
    die "row 421 missing on promoted node"
fi
if [ "$CASCADE" -eq 1 ]; then
    promoted_repl_detail="pg_stat_replication has 1 cascading s3 walsender (cascaded standby follows promotion)"
else
    promoted_repl_detail="pg_stat_replication empty"
fi
record_step "promotion_rpo0" "PASS" "dead sync standby s2 blocked on commit (wait_event SyncRep) until canceled; local commit succeeded; promoted s1 with acked rows=[$promoted_ids], timeline $primary_tli->$promoted_tli, $promoted_repl_detail${TLS_POST_PROMOTE_VERSION:+; promoted TLS client ssl=t ($TLS_POST_PROMOTE_VERSION)}; copied sync names still set blocked row 420 until cleared, then waking commit + row 421 succeeded" "$(( $(now_ms) - t0 ))"


# --- Step 7b: optional cascade follow across promotion + promotion chain ----

if [ "$CASCADE" -eq 1 ]; then
    CURRENT_STEP="cascade_promotion"
    t0=$(now_ms)
    wait_for_r3_sql "cascaded s3 follows promoted s1 timeline 2" "$TIMEOUT" \
        "SELECT received_tli FROM pg_stat_wal_receiver" "2"
    wait_for_r3_sql "cascaded s3 applies row 421 after promoted s1 write" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id = 421" "1"
    CASCADE_FOLLOWED_TIMELINE=$(r3_sql -c "SELECT received_tli FROM pg_stat_wal_receiver" 2>/dev/null || true)
    if [ "$CASCADE_FOLLOWED_TIMELINE" != "2" ]; then
        die "cascaded s3 received_tli after promotion='$CASCADE_FOLLOWED_TIMELINE' (expected 2)"
    fi
    CASCADE_FOLLOWED_PROMOTION=1
    record_step "cascade_promotion" "PASS" "cascaded s3 followed promoted s1 across timeline switch to timeline 2 and applied post-promotion row 421 (received_tli=$CASCADE_FOLLOWED_TIMELINE)" "$(( $(now_ms) - t0 ))"
fi

if [ "$PROMOTION_CHAIN" -eq 1 ]; then
    CURRENT_STEP="promotion_chain"
    t0=$(now_ms)
    PROMOTION_CHAIN_ENABLED=1
    chain_tli1_hex=$(r1_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$chain_tli1_hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "unexpected promoted s1 timeline hex '$chain_tli1_hex' before chain" ;;
    esac
    CHAIN_FIRST_TIMELINE=$((16#$chain_tli1_hex))
    if [ "$CHAIN_FIRST_TIMELINE" -ne 2 ]; then
        die "promotion chain expected timeline 2 before rebuild, got $CHAIN_FIRST_TIMELINE"
    fi
    kill_tree "$R3_DATA"
    sleep 0.8
    info "promotion chain: rebuilding s3 from promoted s1 (port $REPLICA1_PORT, timeline $CHAIN_FIRST_TIMELINE) via pg_basebackup"
    prepare_third_data "$REPLICA1_PORT" "r3-chain" "s3"
    start_replica_process "$R3_DATA" "$R3_LOG" "$CASCADE_PORT" "$R3_CONNINFO"
    wait_ready_port "$CASCADE_PORT" "rebuilt chain standby s3" "$R3_LOG" "$R3_DATA"
    if [ "$(r3_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "rebuilt s3 is not in recovery"
    fi
    CHAIN_REBUILT_FROM_PROMOTED=1
    r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = 's3';" >/dev/null \
        || die "ALTER SYSTEM synchronous_standby_names='s3' on promoted s1 failed"
    r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on promoted s1 failed"
    wait_for_r1_sql "rebuilt s3 sync on promoted s1" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's3' AND sync_priority = 1 AND sync_state = 'sync' AND state = 'streaming') = 1" "t"
    CHAIN_SYNC_STATE=$(r1_sql -c "SELECT sync_state FROM pg_stat_replication WHERE application_name = 's3'" 2>/dev/null || true)
    if [ "$CHAIN_SYNC_STATE" != "sync" ]; then
        die "rebuilt s3 sync_state='$CHAIN_SYNC_STATE' on promoted s1 (expected sync)"
    fi
    r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (700, 'chain_on');" >/dev/null \
        || die "chain synchronous_commit=on commit on promoted s1 failed"
    r1_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (701, 'chain_write');" >/dev/null \
        || die "chain synchronous_commit=remote_write commit on promoted s1 failed"
    r1_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (702, 'chain_apply');" >/dev/null \
        || die "chain synchronous_commit=remote_apply commit on promoted s1 failed"
    r1_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (703, 'chain_marker');" >/dev/null \
        || die "chain synchronous_commit=remote_apply marker on promoted s1 failed"
    wait_for_r3_sql "chain rows 700..703 on rebuilt s3" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 700 AND 703" "4"
    chain_checksum_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items"
    chain_s1_sum=$(r1_sql -c "$chain_checksum_sql" 2>/dev/null || true)
    chain_r3_sum=$(r3_sql -c "$chain_checksum_sql" 2>/dev/null || true)
    if [ -z "$chain_s1_sum" ] || [ "$chain_s1_sum" != "$chain_r3_sum" ]; then
        die "chain pre-promotion checksum mismatch s1='$chain_s1_sum' s3='$chain_r3_sum'"
    fi
    CHAIN_CHECKSUM=$chain_s1_sum
    CHAIN_ACKED_ROWS=$(r1_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 700 AND 703" 2>/dev/null || true)
    if [ "$CHAIN_ACKED_ROWS" != "700,701,702,703" ]; then
        die "chain acked row set unexpected: '$CHAIN_ACKED_ROWS'"
    fi
    if [ "$TLS_SCRAM" -eq 1 ]; then
        chain_ws_row=$(r1_sql -F '|' -c "SELECT count(*), coalesce(max(s.version), '') FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name = 's3' AND s.ssl" 2>&1) \
            || die "cannot inspect chain walsender TLS state: $chain_ws_row"
        chain_ws_count=${chain_ws_row%%|*}
        if [ "$chain_ws_count" != "1" ]; then
            die "expected 1 TLS chain walsender, got count='$chain_ws_count' (row='$chain_ws_row')"
        fi
        CHAIN_WALSENDER_SSL=1
    fi
    # Kill the promoted s1 and promote rebuilt s3 to timeline 3.
    kill_tree "$R1_DATA"
    sleep 1
    promote_out=$(r3_sql -c "SELECT pg_promote(true, 60)" 2>&1 || true)
    if [ "$promote_out" != "t" ]; then
        die "pg_promote on chain s3 failed: $promote_out"
    fi
    wait_for_r3_sql "chain s3 out of recovery" "$TIMEOUT" "SELECT NOT pg_is_in_recovery()" "t"
    chain_tli2_hex=$(r3_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$chain_tli2_hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "unexpected chain timeline hex '$chain_tli2_hex'" ;;
    esac
    CHAIN_SECOND_TIMELINE=$((16#$chain_tli2_hex))
    if [ "$CHAIN_SECOND_TIMELINE" -ne $((CHAIN_FIRST_TIMELINE + 1)) ]; then
        die "chain timeline did not bump: first=$CHAIN_FIRST_TIMELINE second=$CHAIN_SECOND_TIMELINE"
    fi
    chain_promoted_rows=$(r3_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id BETWEEN 700 AND 703" 2>/dev/null || true)
    if [ "$chain_promoted_rows" != "$CHAIN_ACKED_ROWS" ]; then
        die "chain acked rows lost on second promotion: expected '$CHAIN_ACKED_ROWS' got '$chain_promoted_rows'"
    fi
    chain_promoted_sum=$(r3_sql -c "$chain_checksum_sql" 2>/dev/null || true)
    if [ "$chain_promoted_sum" != "$CHAIN_CHECKSUM" ]; then
        die "chain checksum mismatch after timeline 3 promotion: expected '$CHAIN_CHECKSUM' got '$chain_promoted_sum'"
    fi
    if [ "$(r3_sql -c "SELECT count(*) FROM pg_stat_replication" 2>/dev/null || true)" != "0" ]; then
        die "chain promoted timeline-3 pg_stat_replication not empty"
    fi
    chain_copied_sync=$(r3_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
    if [ "$chain_copied_sync" != "s3" ]; then
        die "chain promoted node did not retain copied synchronous_standby_names='s3' (got '$chain_copied_sync')"
    fi
    start_background_commit_port "$CASCADE_PORT" "$RUN_DIR/chain_copied_sync.out" \
        "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (704, 'chain_copied_sync');"
    sleep 1.2
    if ! client_alive; then
        die "chain promoted node commit with copied sync names still set did not block"
    fi
    chain_wait=$(r3_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%chain_copied_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$chain_wait" != "SyncRep" ]; then
        die "chain copied sync wait_event='$chain_wait' (expected SyncRep)"
    fi
    CHAIN_COPIED_SYNC_BLOCKED=1
    r3_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null \
        || die "ALTER SYSTEM clear sync names on chain timeline-3 node failed"
    r3_sql -c "SELECT pg_reload_conf();" >/dev/null || die "pg_reload_conf on chain timeline-3 node failed"
    wait_client_complete "chain commit after clearing copied sync names" "$TIMEOUT"
    if ! grep -q "INSERT 0 1" "$RUN_DIR/chain_copied_sync.out"; then
        die "chain post-promote commit output unexpected: $(cat "$RUN_DIR/chain_copied_sync.out")"
    fi
    CHAIN_COPIED_SYNC_CLEARED=1
    if [ -n "$(r3_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)" ]; then
        die "chain timeline-3 sync names not cleared"
    fi
    r3_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (705, 'chain_cleared');" >/dev/null \
        || die "chain post-clear write failed"
    if [ "$(r3_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (704, 705)" 2>/dev/null || true)" != "2" ]; then
        die "chain post-promote rows 704/705 missing on timeline-3 node"
    fi
    CHAIN_POST_PROMOTE_ROWS=2
    if [ "$TLS_SCRAM" -eq 1 ]; then
        chain_client_row=$(r3_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) \
            || die "cannot inspect chain timeline-3 client TLS state: $chain_client_row"
        chain_client_ssl=${chain_client_row%%|*}
        CHAIN_POST_PROMOTE_SSL_VERSION=${chain_client_row#*|}
        if [ "$chain_client_ssl" != "t" ] || [ -z "$CHAIN_POST_PROMOTE_SSL_VERSION" ]; then
            die "chain timeline-3 client connection is not using TLS (got '$chain_client_row')"
        fi
    fi
    record_step "promotion_chain" "PASS" "repeated chain: rebuilt s3 from promoted s1 via official pg_basebackup (pg_verifybackup PASS); s3 became sync standby (state=$CHAIN_SYNC_STATE); acked rows=[$CHAIN_ACKED_ROWS] and full-table checksum=$CHAIN_CHECKSUM matched on s1+s3; promoted s3 timeline $CHAIN_FIRST_TIMELINE->$CHAIN_SECOND_TIMELINE; acked rows+checksum preserved; pg_stat_replication empty; copied synchronous_standby_names='s3' blocked row 704 on SyncRep until cleared, then rows 704/705 committed${CHAIN_POST_PROMOTE_SSL_VERSION:+; chain walsender/client TLS=$CHAIN_POST_PROMOTE_SSL_VERSION}" "$(( $(now_ms) - t0 ))"
fi

# --- Step 8: optional partition-triggered failover/split-brain/rejoin ------

if [ "$PARTITION_FAILOVER" -eq 1 ]; then
    CURRENT_STEP="partition_failover"
    t0=$(now_ms)
    PARTITION_FAILOVER_ENABLED=1
    PF_FENCE_POLICY_ACTIVE=$FAILOVER_FENCE_POLICY
    PF_AUTOMATIC_FAILOVER=0
    PF_AUTOMATIC_FENCING=0
    info "partition failover: stopping prior disposable nodes and starting fresh split-brain/rejoin cluster (policy=$FAILOVER_FENCE_POLICY)"
    term_tree "$R3_DATA" 2>/dev/null || true
    term_tree "$R2_DATA" 2>/dev/null || true
    term_tree "$R1_DATA" 2>/dev/null || true
    term_tree "$PRIMARY_DATA" 2>/dev/null || true
    sleep 0.5
    PRIMARY_DATA="$RUN_DIR/pf-primary"
    R1_DATA="$RUN_DIR/pf-r1"
    R2_DATA="$RUN_DIR/pf-unused-r2"
    R3_DATA="$RUN_DIR/pf-unused-r3"
    PRIMARY_LOG="$LOG_DIR/pf-primary.log"
    R1_LOG="$LOG_DIR/pf-r1.log"
    rm -rf "$PRIMARY_DATA" "$R1_DATA"
    mkdir -p "$PRIMARY_DATA" "$R1_DATA"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        "$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
            -U postgres --auth-local=trust --auth-host=scram-sha-256 --data-checksums >"$LOG_DIR/pf-primary-initdb.log" 2>&1 \
            || die "partition-failover pgrust initdb failed (see $LOG_DIR/pf-primary-initdb.log)"
        if [ -z "$TLS_CURRENT_PASSWORD" ]; then
            die "partition-failover TLS current passfile secret unavailable"
        fi
    else
        "$PGRUST_INITDB" -D "$PRIMARY_DATA" --no-locale --encoding=UTF8 \
            -U postgres -A trust --data-checksums >"$LOG_DIR/pf-primary-initdb.log" 2>&1 \
            || die "partition-failover pgrust initdb failed (see $LOG_DIR/pf-primary-initdb.log)"
    fi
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
    if [ "$TLS_SCRAM" -eq 1 ]; then
        cat > "$PRIMARY_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
    else
        cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
    fi
    pf_p_args=(-D "$PRIMARY_DATA" -k "$SOCKET_DIR" -p "$PRIMARY_PORT" \
        -c listen_addresses=127.0.0.1 -c io_method=sync -c max_stack_depth=60000)
    if [ "$TLS_SCRAM" -eq 1 ]; then
        pf_p_args+=(-c ssl=on -c "ssl_cert_file=$TLS_CERT" -c "ssl_key_file=$TLS_KEY" -c password_encryption=scram-sha-256)
    fi
    (
        cd "$RUN_DIR"
        exec "$PGRUST_POSTGRES" "${pf_p_args[@]}"
    ) >"$PRIMARY_LOG" 2>&1 &
    wait_ready_port "$PRIMARY_PORT" "partition-failover primary" "$PRIMARY_LOG" "$PRIMARY_DATA"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if ! printf "SET log_min_error_statement = 'panic';\nCREATE ROLE %s LOGIN SUPERUSER REPLICATION PASSWORD %s;\n" \
            "$TLS_ROLE" "'$TLS_CURRENT_PASSWORD'" \
            | socket_psql "$PRIMARY_PORT" -q >"$RUN_DIR/pf-role-setup.out" 2>&1; then
            tail -n 20 "$RUN_DIR/pf-role-setup.out" >&2 || true
            die "partition-failover failed to create disposable TLS/SCRAM role"
        fi
    fi
    p_sql -c "CREATE TABLE sync_drill_items (id int PRIMARY KEY, note text); INSERT INTO sync_drill_items VALUES (0, 'seed');" >/dev/null \
        || die "partition-failover failed to seed fresh primary table"
    p_sql -c "ALTER SYSTEM SET synchronous_standby_names = 's1';" >/dev/null \
        || die "partition-failover failed to configure synchronous_standby_names=s1"
    p_sql -c "SELECT pg_reload_conf();" >/dev/null \
        || die "partition-failover failed to reload synchronous_standby_names=s1"
    if [ "$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)" != "s1" ]; then
        die "partition-failover primary synchronous_standby_names was not set to s1"
    fi
    info "partition failover: basebackup s1 from fresh primary via official pg_basebackup"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if ! PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
            "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$CLIENT_USER" -D "$R1_DATA" \
            -X stream -c fast -w >"$LOG_DIR/pf-r1-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/pf-r1-basebackup.log" >&2 || true
            die "partition-failover pg_basebackup for s1 failed"
        fi
    else
        if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$R1_DATA" \
            -X stream -c fast -w >"$LOG_DIR/pf-r1-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/pf-r1-basebackup.log" >&2 || true
            die "partition-failover pg_basebackup for s1 failed"
        fi
    fi
    "$PG_VERIFYBACKUP" "$R1_DATA" >"$LOG_DIR/pf-r1-verifybackup.log" 2>&1 \
        || die "partition-failover pg_verifybackup for s1 failed"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        cat > "$R1_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
        pf_r1_conninfo="host=127.0.0.1 port=$PROXY_PORT user=$TLS_ROLE application_name=s1 connect_timeout=10 passfile=$(conninfo_value "$TLS_PASSFILE") sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CA")"
    else
        cat > "$R1_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
        pf_r1_conninfo="host=127.0.0.1 port=$PROXY_PORT user=postgres application_name=s1 connect_timeout=10"
    fi
    cat >> "$R1_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $REPLICA1_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
synchronous_standby_names = 's1'
log_min_messages = debug1
EOF
    : > "$R1_DATA/standby.signal"
    if [ -z "$PROXY_PID" ] || ! kill -0 "$PROXY_PID" 2>/dev/null; then
        die "partition-failover requires the running partition proxy"
    fi
    if ! kill -USR2 "$PROXY_PID" 2>/dev/null; then
        die "partition-failover could not resume partition proxy pid $PROXY_PID"
    fi
    start_replica_process "$R1_DATA" "$R1_LOG" "$REPLICA1_PORT" "$pf_r1_conninfo"
    wait_ready_port "$REPLICA1_PORT" "partition-failover s1" "$R1_LOG" "$R1_DATA"
    if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "partition-failover s1 is not in recovery"
    fi
    wait_for_sql "partition-failover s1 streaming sync through proxy" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (800, 'pf_acked_sync');" >/dev/null \
        || die "partition-failover pre-failover sync commit row 800 failed"
    p_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (801, 'pf_acked_apply');" >/dev/null \
        || die "partition-failover pre-failover remote_apply commit row 801 failed"
    wait_for_r1_sql "partition-failover acked rows 800,801 on s1" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id IN (800, 801)" "2"
    PF_ACKED_ROWS="800,801"
    pf_acked_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id IN (800, 801)"
    PF_ACKED_CHECKSUM=$(p_sql -c "$pf_acked_sql" 2>/dev/null || true)
    pf_r1_acked_sum=$(r1_sql -c "$pf_acked_sql" 2>/dev/null || true)
    if [ -z "$PF_ACKED_CHECKSUM" ] || [ "$PF_ACKED_CHECKSUM" != "$pf_r1_acked_sum" ]; then
        die "partition-failover pre-failover acked checksum mismatch primary='$PF_ACKED_CHECKSUM' s1='$pf_r1_acked_sum'"
    fi
    pf_old_tli_hex=$(p_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$pf_old_tli_hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "partition-failover unexpected old-primary timeline hex '$pf_old_tli_hex'" ;;
    esac
    PF_OLD_PRIMARY_TIMELINE=$((16#$pf_old_tli_hex))
    if [ "$PF_OLD_PRIMARY_TIMELINE" -ne 1 ]; then
        die "partition-failover expected fresh primary timeline 1, got $PF_OLD_PRIMARY_TIMELINE"
    fi

    info "partition failover: dropping proxy connections (SIGUSR1) to trigger split-brain fence probe and promotion"
    if ! kill -USR1 "$PROXY_PID" 2>/dev/null; then
        die "partition-failover could not signal partition proxy drop (SIGUSR1) pid $PROXY_PID"
    fi
    wait_for_sql "partition-failover s1 walsender gone after proxy drop" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 's1') = 0" "t"
    PF_BLOCKED_OUT="$RUN_DIR/pf_blocked_sync.out"
    start_background_commit "$PF_BLOCKED_OUT" \
        "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (802, 'pf_blocked_sync');"
    sleep 1.5
    if ! client_alive; then
        die "partition-failover sync commit completed while proxy was partitioned (silent ack risk)"
    fi
    PF_BLOCKED_WAIT_EVENT=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%pf_blocked_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$PF_BLOCKED_WAIT_EVENT" != "SyncRep" ]; then
        die "partition-failover partitioned sync commit wait_event='$PF_BLOCKED_WAIT_EVENT' (expected SyncRep)"
    fi
    pf_blocked_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%pf_blocked_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ -z "$pf_blocked_victim" ]; then
        die "partition-failover could not find partitioned sync waiter backend"
    fi
    p_sql -c "SELECT pg_cancel_backend($pf_blocked_victim)" >/dev/null 2>&1 \
        || die "partition-failover pg_cancel_backend on partitioned sync waiter failed"
    wait_client_complete "partition-failover canceled partitioned sync commit" "$TIMEOUT"
    if ! grep -q "canceling wait for synchronous replication due to user request" "$PF_BLOCKED_OUT"; then
        die "partition-failover canceled sync commit missing C warning: $(cat "$PF_BLOCKED_OUT")"
    fi
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 802" 2>/dev/null || true)" != "1" ]; then
        die "partition-failover canceled partitioned sync row 802 was not committed locally per C SyncRep cancel semantics"
    fi
    # C semantics: canceling a commit waiting on SyncRep emits the warning
    # and lets the already-flushed commit complete locally without sync ack.
    # Characterize row 802 as an unacknowledged split-brain local commit.
    PF_BLOCKED_CANCELED=1
    PF_BLOCKED_LOCAL_COMMIT=1
    p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (810, 'pf_local_only');" >/dev/null 2>&1 \
        || die "partition-failover local-only old-primary commit row 810 failed during partition"
    PF_OLD_PRIMARY_WRITABLE_WHILE_PARTITIONED=1
    PF_LOCAL_ONLY_ROWS="802,810"

    if [ "$FAILOVER_FENCE_POLICY" = "stop" ]; then
        info "partition failover: policy=stop -> manually SIGSTOP old primary process tree before promoting s1 (manual policy, not automatic fencing)"
        stop_tree "$PRIMARY_DATA"
        PF_OLD_PRIMARY_STOPPED_BEFORE_PROMOTION=1
    fi
    if [ "$(r1_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "partition-failover s1 unexpectedly left recovery before promotion"
    fi
    pf_promote_out=$(r1_sql -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1 || true)
    if [ "$pf_promote_out" != "t" ]; then
        if [ "$FAILOVER_FENCE_POLICY" = "stop" ]; then cont_tree "$PRIMARY_DATA"; fi
        die "partition-failover pg_promote on s1 failed: $pf_promote_out"
    fi
    wait_for_r1_sql "partition-failover promoted s1 out of recovery" "$TIMEOUT" "SELECT NOT pg_is_in_recovery()" "t"
    pf_r1_tli_hex=$(r1_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$pf_r1_tli_hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "partition-failover unexpected promoted timeline hex '$pf_r1_tli_hex'" ;;
    esac
    PF_PROMOTED_TIMELINE=$((16#$pf_r1_tli_hex))
    if [ "$PF_PROMOTED_TIMELINE" -ne $((PF_OLD_PRIMARY_TIMELINE + 1)) ]; then
        die "partition-failover promoted timeline did not bump: old=$PF_OLD_PRIMARY_TIMELINE promoted=$PF_PROMOTED_TIMELINE"
    fi
    pf_prom_acked_sum=$(r1_sql -c "$pf_acked_sql" 2>/dev/null || true)
    if [ "$pf_prom_acked_sum" != "$PF_ACKED_CHECKSUM" ]; then
        die "partition-failover acked rows lost on promoted node: expected '$PF_ACKED_CHECKSUM' got '$pf_prom_acked_sum'"
    fi
    PF_PROMOTED_ACKED_OK=1
    PF_COPIED_SYNC_NAMES=$(r1_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
    if [ "$PF_COPIED_SYNC_NAMES" != "s1" ]; then
        die "partition-failover promoted node did not inherit copied synchronous_standby_names='s1' (got '$PF_COPIED_SYNC_NAMES')"
    fi
    start_background_commit_port "$REPLICA1_PORT" "$RUN_DIR/pf_copied_sync.out" \
        "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (803, 'pf_copied_sync');"
    sleep 1.2
    if ! client_alive; then
        die "partition-failover promoted commit with copied sync names did not block"
    fi
    pf_copied_wait=$(r1_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%pf_copied_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ "$pf_copied_wait" != "SyncRep" ]; then
        die "partition-failover promoted copied-sync wait_event='$pf_copied_wait' (expected SyncRep)"
    fi
    pf_copied_victim=$(r1_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%pf_copied_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
    if [ -z "$pf_copied_victim" ]; then
        die "partition-failover could not find promoted copied-sync waiter backend"
    fi
    r1_sql -c "SELECT pg_cancel_backend($pf_copied_victim)" >/dev/null 2>&1 \
        || die "partition-failover pg_cancel_backend on promoted copied-sync waiter failed"
    wait_client_complete "partition-failover canceled promoted copied-sync commit" "$TIMEOUT"
    if ! grep -q "canceling wait for synchronous replication due to user request" "$RUN_DIR/pf_copied_sync.out"; then
        die "partition-failover canceled promoted sync commit missing C warning: $(cat "$RUN_DIR/pf_copied_sync.out")"
    fi
    if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 803" 2>/dev/null || true)" != "1" ]; then
        die "partition-failover canceled copied-sync row 803 was not committed locally per C SyncRep cancel semantics"
    fi
    PF_COPIED_SYNC_LOCAL_COMMIT=1
    PF_COPIED_SYNC_BLOCKED=1
    r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null \
        || die "partition-failover failed to clear promoted synchronous_standby_names"
    r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "partition-failover pg_reload_conf on promoted node failed"
    wait_for_r1_sql "partition-failover promoted sync names cleared" "$TIMEOUT" \
        "SELECT current_setting('synchronous_standby_names')" ""
    PF_COPIED_SYNC_CLEARED=1

    if [ "$FAILOVER_FENCE_POLICY" = "stop" ]; then
        cont_tree "$PRIMARY_DATA"
        sleep 0.3
    else
        if ! p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (811, 'pf_splitbrain_local');" >/dev/null 2>&1; then
            die "partition-failover unfenced old primary did not accept post-promotion local row 811"
        fi
        PF_OLD_PRIMARY_WRITABLE_AFTER_PROMOTE=1
        PF_LOCAL_ONLY_ROWS="802,810,811"
    fi
    pf_old_tli_hex_after=$(p_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$pf_old_tli_hex_after" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "partition-failover unexpected old-primary post-promotion timeline hex '$pf_old_tli_hex_after'" ;;
    esac
    if [ "$((16#$pf_old_tli_hex_after))" -ne "$PF_OLD_PRIMARY_TIMELINE" ]; then
        die "partition-failover old primary timeline changed unexpectedly ($PF_OLD_PRIMARY_TIMELINE -> $((16#$pf_old_tli_hex_after)))"
    fi
    PF_TIMELINE_DIVERGED=1
    pf_expected_old_local=2
    if [ "$FAILOVER_FENCE_POLICY" = "unfenced" ]; then pf_expected_old_local=3; fi
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (802, 810, 811)" 2>/dev/null || true)" != "$pf_expected_old_local" ]; then
        die "partition-failover old primary local-only row count unexpected (expected $pf_expected_old_local)"
    fi
    if [ "$(p_sql -c "$pf_acked_sql" 2>/dev/null || true)" != "$PF_ACKED_CHECKSUM" ]; then
        die "partition-failover old primary diverged from expected pre-partition acked rows"
    fi
    if [ "$(r1_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (802, 810, 811)" 2>/dev/null || true)" != "0" ]; then
        die "partition-failover local-only old-primary rows 802/810/811 leaked onto promoted node"
    fi
    PF_LOCAL_ONLY_ABSENT_ON_PROMOTED=1

    info "partition failover: stopping old primary, wiping its diverged data dir, and rebuilding from promoted s1 via official pg_basebackup"
    term_tree "$PRIMARY_DATA" 2>/dev/null || true
    kill_tree "$PRIMARY_DATA" 2>/dev/null || true
    sleep 0.5
    rm -rf "$PRIMARY_DATA"
    mkdir -p "$PRIMARY_DATA"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        if ! PGPASSFILE="$TLS_PASSFILE" PGSSLMODE=verify-full PGSSLROOTCERT="$TLS_CA" \
            "$PG_BASEBACKUP" -h 127.0.0.1 -p "$REPLICA1_PORT" -U "$CLIENT_USER" -D "$PRIMARY_DATA" \
            -X stream -c fast -w >"$LOG_DIR/pf-rebuild-oldp-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/pf-rebuild-oldp-basebackup.log" >&2 || true
            die "partition-failover rebuild pg_basebackup from promoted s1 failed"
        fi
    else
        if ! "$PG_BASEBACKUP" -h 127.0.0.1 -p "$REPLICA1_PORT" -U postgres -D "$PRIMARY_DATA" \
            -X stream -c fast -w >"$LOG_DIR/pf-rebuild-oldp-basebackup.log" 2>&1; then
            tail -n 40 "$LOG_DIR/pf-rebuild-oldp-basebackup.log" >&2 || true
            die "partition-failover rebuild pg_basebackup from promoted s1 failed"
        fi
    fi
    PF_REBUILD_BASEBACKUP=1
    "$PG_VERIFYBACKUP" "$PRIMARY_DATA" >"$LOG_DIR/pf-rebuild-oldp-verifybackup.log" 2>&1 \
        || die "partition-failover rebuild pg_verifybackup failed"
    PF_REBUILD_VERIFYBACKUP=1
    if [ "$TLS_SCRAM" -eq 1 ]; then
        cat > "$PRIMARY_DATA/pg_hba.conf" <<'EOF'
local all all trust
hostssl replication all 127.0.0.1/32 scram-sha-256
hostssl all all 127.0.0.1/32 scram-sha-256
hostnossl all all 127.0.0.1/32 reject
hostnossl replication all 127.0.0.1/32 reject
EOF
        pf_old_conninfo="host=127.0.0.1 port=$REPLICA1_PORT user=$TLS_ROLE application_name=oldp connect_timeout=10 passfile=$(conninfo_value "$TLS_PASSFILE") sslmode=verify-full sslrootcert=$(conninfo_value "$TLS_CA")"
    else
        cat > "$PRIMARY_DATA/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host replication all 127.0.0.1/32 trust
EOF
        pf_old_conninfo="host=127.0.0.1 port=$REPLICA1_PORT user=postgres application_name=oldp connect_timeout=10"
    fi
    rm -f "$PRIMARY_DATA/postgresql.auto.conf"
    cat >> "$PRIMARY_DATA/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCKET_DIR'
hot_standby = on
max_prepared_transactions = 10
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
log_min_messages = debug1
EOF
    : > "$PRIMARY_DATA/standby.signal"
    start_replica_process "$PRIMARY_DATA" "$PRIMARY_LOG" "$PRIMARY_PORT" "$pf_old_conninfo"
    wait_ready_port "$PRIMARY_PORT" "partition-failover rebuilt old primary standby" "$PRIMARY_LOG" "$PRIMARY_DATA"
    if [ "$(p_sql -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)" != "t" ]; then
        die "partition-failover rebuilt old primary is not in recovery"
    fi
    wait_for_r1_sql "partition-failover rebuilt old primary async streaming on promoted s1" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 0 AND sync_state = 'async') = 1" "t"
    PF_REJOIN_ASYNC_STATE="async"
    wait_for_sql "partition-failover rebuilt old primary received timeline $PF_PROMOTED_TIMELINE" "$TIMEOUT" \
        "SELECT received_tli FROM pg_stat_wal_receiver LIMIT 1" "$PF_PROMOTED_TIMELINE"
    PF_REJOIN_TIMELINE_REPLACED=1
    pf_full_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items"
    pf_prom_full=$(r1_sql -c "$pf_full_sql" 2>/dev/null || true)
    wait_for_sql "partition-failover rebuilt old primary caught up to promoted full checksum" "$TIMEOUT" \
        "$pf_full_sql" "$pf_prom_full"
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (802, 810, 811)" 2>/dev/null || true)" != "0" ]; then
        die "partition-failover rebuilt old primary retained diverged local-only rows"
    fi
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (800, 801)" 2>/dev/null || true)" != "2" ]; then
        die "partition-failover rebuilt old primary missing acked rows 800,801"
    fi
    PF_REJOIN_CHECKSUM=$pf_prom_full
    PF_REJOIN_CAUGHT_UP=1

    r1_sql -c "ALTER SYSTEM SET synchronous_standby_names = 'oldp';" >/dev/null \
        || die "partition-failover failed to configure synchronous_standby_names=oldp on promoted s1"
    r1_sql -c "SELECT pg_reload_conf();" >/dev/null || die "partition-failover pg_reload_conf for oldp failed"
    wait_for_r1_sql "partition-failover rebuilt old primary becomes sync standby" "$TIMEOUT" \
        "SELECT (SELECT count(*) FROM pg_stat_replication WHERE application_name = 'oldp' AND state = 'streaming' AND sync_priority = 1 AND sync_state = 'sync') = 1" "t"
    PF_REJOIN_SYNC_STATE="sync"
    if [ "$TLS_SCRAM" -eq 1 ]; then
        pf_ws_row=$(r1_sql -F '|' -c "SELECT count(*), coalesce(max(s.version), '') FROM pg_stat_replication a JOIN pg_stat_ssl s ON s.pid = a.pid WHERE a.application_name = 'oldp' AND s.ssl" 2>&1) \
            || die "partition-failover cannot inspect oldp TLS walsender state"
        pf_ws_count=${pf_ws_row%%|*}
        PF_REJOIN_CATCHUP_TLS_VERSION=${pf_ws_row#*|}
        if [ "$pf_ws_count" != "1" ] || [ -z "$PF_REJOIN_CATCHUP_TLS_VERSION" ]; then
            die "partition-failover expected 1 TLS oldp walsender, got count='$pf_ws_count' (row='$pf_ws_row')"
        fi
        PF_REJOIN_WALSENDER_SSL=1
    fi
    r1_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (820, 'pf_rejoin_on');" >/dev/null \
        || die "partition-failover post-rejoin sync commit row 820 failed"
    r1_sql -c "SET synchronous_commit=remote_write; INSERT INTO sync_drill_items VALUES (821, 'pf_rejoin_write');" >/dev/null \
        || die "partition-failover post-rejoin remote_write commit row 821 failed"
    r1_sql -c "SET synchronous_commit=remote_apply; INSERT INTO sync_drill_items VALUES (822, 'pf_rejoin_apply');" >/dev/null \
        || die "partition-failover post-rejoin remote_apply commit row 822 failed"
    wait_for_sql "partition-failover post-rejoin sync rows 820..822 on rebuilt old primary" "$TIMEOUT" \
        "SELECT count(*) FROM sync_drill_items WHERE id BETWEEN 820 AND 822" "3"
    PF_REJOIN_SYNC_ROWS="820,821,822"
    pf_rejoin_sync_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id BETWEEN 820 AND 822"
    PF_REJOIN_SYNC_CHECKSUM=$(r1_sql -c "$pf_rejoin_sync_sql" 2>/dev/null || true)
    if [ -z "$PF_REJOIN_SYNC_CHECKSUM" ] || [ "$PF_REJOIN_SYNC_CHECKSUM" != "$(p_sql -c "$pf_rejoin_sync_sql" 2>/dev/null || true)" ]; then
        die "partition-failover post-rejoin sync checksum mismatch"
    fi
    PF_SECOND_ACKED_ROWS="800,801,820,821,822"
    pf_second_acked_sql="SELECT count(*)::text || ':' || md5(coalesce(string_agg(id::text || ':' || note, ',' ORDER BY id), '')) FROM sync_drill_items WHERE id IN (800, 801, 820, 821, 822)"
    pf_second_expected=$(r1_sql -c "$pf_second_acked_sql" 2>/dev/null || true)
    if [ -z "$pf_second_expected" ] || [ "$pf_second_expected" != "$(p_sql -c "$pf_second_acked_sql" 2>/dev/null || true)" ]; then
        die "partition-failover pre-second-promotion acked checksum mismatch"
    fi
    pf_full_before_second=$(r1_sql -c "$pf_full_sql" 2>/dev/null || true)
    if [ -z "$pf_full_before_second" ] || [ "$pf_full_before_second" != "$(p_sql -c "$pf_full_sql" 2>/dev/null || true)" ]; then
        die "partition-failover pre-second-promotion full checksum mismatch"
    fi

    info "partition failover: second promotion timeline $PF_PROMOTED_TIMELINE -> $((PF_PROMOTED_TIMELINE + 1)) (kill promoted s1, promote rebuilt old primary)"
    kill_tree "$R1_DATA"
    sleep 1
    pf_second_promote_out=$(p_sql -c "SELECT pg_promote(true, $TIMEOUT)" 2>&1 || true)
    if [ "$pf_second_promote_out" != "t" ]; then
        die "partition-failover second pg_promote on rebuilt old primary failed: $pf_second_promote_out"
    fi
    wait_for_sql "partition-failover second promoted node out of recovery" "$TIMEOUT" "SELECT NOT pg_is_in_recovery()" "t"
    pf_second_tli_hex=$(p_sql -c "SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)" 2>/dev/null || true)
    case "$pf_second_tli_hex" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
        *) die "partition-failover unexpected second-promotion timeline hex '$pf_second_tli_hex'" ;;
    esac
    PF_SECOND_PROMOTION_TIMELINE=$((16#$pf_second_tli_hex))
    if [ "$PF_SECOND_PROMOTION_TIMELINE" -ne $((PF_PROMOTED_TIMELINE + 1)) ]; then
        die "partition-failover second promotion timeline did not bump: $PF_PROMOTED_TIMELINE -> $PF_SECOND_PROMOTION_TIMELINE"
    fi
    if [ "$(p_sql -c "SELECT count(*) FROM pg_stat_replication" 2>/dev/null || true)" != "0" ]; then
        die "partition-failover second promoted node pg_stat_replication not empty"
    fi
    pf_second_actual=$(p_sql -c "$pf_second_acked_sql" 2>/dev/null || true)
    if [ "$pf_second_actual" != "$pf_second_expected" ]; then
        die "partition-failover acked rows lost on second promotion: expected '$pf_second_expected' got '$pf_second_actual'"
    fi
    pf_second_rows=$(p_sql -c "SELECT string_agg(id::text, ',' ORDER BY id) FROM sync_drill_items WHERE id IN (800, 801, 820, 821, 822)" 2>/dev/null || true)
    if [ "$pf_second_rows" != "$PF_SECOND_ACKED_ROWS" ]; then
        die "partition-failover second promoted acked row set unexpected: '$pf_second_rows'"
    fi
    PF_SECOND_PROMOTED_ACKED_OK=1
    pf_full_after_second=$(p_sql -c "$pf_full_sql" 2>/dev/null || true)
    if [ "$pf_full_after_second" != "$pf_full_before_second" ]; then
        die "partition-failover full checksum lost on second promotion: expected '$pf_full_before_second' got '$pf_full_after_second'"
    fi
    PF_SECOND_PROMOTED_CHECKSUM=$pf_full_after_second
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (802, 810, 811)" 2>/dev/null || true)" != "0" ]; then
        die "partition-failover local-only rows present on second promoted node"
    fi
    PF_SECOND_LOCAL_ONLY_ABSENT=1
    PF_SECOND_COPIED_SYNC_NAMES=$(p_sql -c "SHOW synchronous_standby_names" 2>/dev/null || true)
    if [ -n "$PF_SECOND_COPIED_SYNC_NAMES" ]; then
        start_background_commit "$RUN_DIR/pf_second_copied_sync.out" \
            "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (823, 'pf_second_copied_sync');"
        sleep 1.2
        if ! client_alive; then
            die "partition-failover second promoted commit with copied sync names did not block"
        fi
        pf_second_copied_wait=$(p_sql -c "SELECT wait_event FROM pg_stat_activity WHERE query LIKE '%pf_second_copied_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
        if [ "$pf_second_copied_wait" != "SyncRep" ]; then
            die "partition-failover second copied-sync wait_event='$pf_second_copied_wait' (expected SyncRep)"
        fi
        pf_second_copied_victim=$(p_sql -c "SELECT pid FROM pg_stat_activity WHERE query LIKE '%pf_second_copied_sync%' AND pid <> pg_backend_pid() LIMIT 1" 2>/dev/null || true)
        if [ -z "$pf_second_copied_victim" ]; then
            die "partition-failover could not find second copied-sync waiter backend"
        fi
        p_sql -c "SELECT pg_cancel_backend($pf_second_copied_victim)" >/dev/null 2>&1 \
            || die "partition-failover pg_cancel_backend on second copied-sync waiter failed"
        wait_client_complete "partition-failover canceled second copied-sync commit" "$TIMEOUT"
        if ! grep -q "canceling wait for synchronous replication due to user request" "$RUN_DIR/pf_second_copied_sync.out"; then
            die "partition-failover canceled second copied-sync commit missing C warning: $(cat "$RUN_DIR/pf_second_copied_sync.out")"
        fi
        if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id = 823" 2>/dev/null || true)" != "1" ]; then
            die "partition-failover canceled second copied-sync row 823 was not committed locally per C SyncRep cancel semantics"
        fi
        PF_SECOND_COPIED_SYNC_LOCAL_COMMIT=1
        PF_SECOND_COPIED_SYNC_BLOCKED=1
        p_sql -c "ALTER SYSTEM SET synchronous_standby_names = '';" >/dev/null \
            || die "partition-failover failed to clear second-promoted synchronous_standby_names"
        p_sql -c "SELECT pg_reload_conf();" >/dev/null || die "partition-failover pg_reload_conf on second-promoted node failed"
        wait_for_sql "partition-failover second-promoted sync names cleared" "$TIMEOUT" \
            "SELECT current_setting('synchronous_standby_names')" ""
        PF_SECOND_COPIED_SYNC_CLEARED=1
    fi
    p_sql -c "SET synchronous_commit=on; INSERT INTO sync_drill_items VALUES (824, 'pf_second_promoted_1');" >/dev/null \
        || die "partition-failover second-promoted sync commit row 824 failed"
    p_sql -c "SET synchronous_commit=local; INSERT INTO sync_drill_items VALUES (825, 'pf_second_promoted_2');" >/dev/null \
        || die "partition-failover second-promoted local commit row 825 failed"
    if [ "$(p_sql -c "SELECT count(*) FROM sync_drill_items WHERE id IN (824, 825)" 2>/dev/null || true)" != "2" ]; then
        die "partition-failover second-promoted post-promote rows 824/825 missing"
    fi
    PF_SECOND_POST_PROMOTE_ROWS=2
    if [ "$TLS_SCRAM" -eq 1 ]; then
        pf_second_client_row=$(p_sql -F '|' -c "SELECT ssl, version FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1) \
            || die "partition-failover cannot inspect second-promoted client TLS state"
        pf_second_client_ssl=${pf_second_client_row%%|*}
        PF_SECOND_PROMOTE_POST_TLS_VERSION=${pf_second_client_row#*|}
        if [ "$pf_second_client_ssl" != "t" ] || [ -z "$PF_SECOND_PROMOTE_POST_TLS_VERSION" ]; then
            die "partition-failover second-promoted client connection is not using TLS (got '$pf_second_client_row')"
        fi
    fi
    pf_second_copied_detail=""
    if [ -n "$PF_SECOND_COPIED_SYNC_NAMES" ]; then
        pf_second_copied_detail="; second copied sync names=$PF_SECOND_COPIED_SYNC_NAMES blocked=$PF_SECOND_COPIED_SYNC_BLOCKED cleared=$PF_SECOND_COPIED_SYNC_CLEARED"
    fi
    pf_tls_detail=""
    if [ -n "$PF_REJOIN_CATCHUP_TLS_VERSION" ]; then
        pf_tls_detail="$pf_tls_detail; rejoin TLS walsender=$PF_REJOIN_CATCHUP_TLS_VERSION"
    fi
    if [ -n "$PF_SECOND_PROMOTE_POST_TLS_VERSION" ]; then
        pf_tls_detail="$pf_tls_detail; second-promote client TLS=$PF_SECOND_PROMOTE_POST_TLS_VERSION"
    fi
    record_step "partition_failover" "PASS" "fresh partition-triggered failover chain (policy=$PF_FENCE_POLICY_ACTIVE; unfenced split-brain characterized, not resolved; automatic_failover=false automatic_fencing=false): dropped proxy blocked sync commit (SyncRep) until canceled without sync ack (C cancel completed row 802 locally=$PF_BLOCKED_LOCAL_COMMIT), old primary accepted local-only row(s) [$PF_LOCAL_ONLY_ROWS]; promoted s1 TLI $PF_OLD_PRIMARY_TIMELINE->$PF_PROMOTED_TIMELINE while old primary remained TLI $PF_OLD_PRIMARY_TIMELINE (diverged), acked rows=[$PF_ACKED_ROWS] checksum=$PF_ACKED_CHECKSUM preserved on promoted, local-only rows absent there; inherited sync names=$PF_COPIED_SYNC_NAMES blocked until cleared; old primary wiped and rebuilt from promoted s1 via official pg_basebackup/pg_verifybackup, rejoined async then sync (state=$PF_REJOIN_SYNC_STATE), local-only rows excluded, received timeline $PF_PROMOTED_TIMELINE, full checksum=$PF_REJOIN_CHECKSUM matched; new sync rows=[$PF_REJOIN_SYNC_ROWS] checksum=$PF_REJOIN_SYNC_CHECKSUM replicated; second promotion $PF_PROMOTED_TIMELINE->$PF_SECOND_PROMOTION_TIMELINE preserved acked rows=[$PF_SECOND_ACKED_ROWS] checksum=$PF_SECOND_PROMOTED_CHECKSUM$pf_second_copied_detail; post-second-promote rows=$PF_SECOND_POST_PROMOTE_ROWS$pf_tls_detail" "$(( $(now_ms) - t0 ))"
fi

CURRENT_STEP="drill_complete"
exit 0
