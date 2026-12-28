-- pgrust observability queries (verified against the shipped catalog and source).
--
-- Run as a monitoring role granted pg_read_all_stats (or as postgres over the
-- local socket). All statements are read-only. Some views are optional or
-- feature/extension dependent; each section says what is required.
--
-- Notes:
--   * The catalog views referenced here are defined in
--     crates/bin/initdb/share/system_views.sql. Underlying pg_stat_get_* functions
--     are implemented in crates/backend/utils/adt/pgstatfuncs and
--     crates/backend/utils/activity/pgstat.
--   * pg_stat_wal_receiver.conninfo can contain a connection string with a
--     password. It is deliberately not selected; never dump it to dashboards.
--   * pgrust has no built-in Prometheus exporter. These queries are meant for
--     psql, incident evidence capture, or an external SQL exporter's custom
--     queries (see deploy/monitoring/alerts.yml for the contract metric names).

-- ---------------------------------------------------------------------------
-- 1. Identity, uptime, recovery state
-- ---------------------------------------------------------------------------
SELECT version() AS version,
       current_database() AS database,
       current_user AS session_user,
       pg_postmaster_start_time() AS postmaster_start,
       now() - pg_postmaster_start_time() AS uptime,
       pg_is_in_recovery() AS in_recovery;

-- ---------------------------------------------------------------------------
-- 2. Sessions, active queries, waits, long-running and idle-in-transaction
-- ---------------------------------------------------------------------------
SELECT current_setting('max_connections') AS max_connections,
       current_setting('max_active_queries') AS max_active_queries,
       current_setting('connection_queue_size') AS connection_queue_size,
       current_setting('connection_queue_timeout') AS connection_queue_timeout_ms;

SELECT COALESCE(state, 'background') AS state,
       COUNT(*) AS sessions
FROM pg_stat_activity
GROUP BY COALESCE(state, 'background')
ORDER BY sessions DESC;

-- Wait event breakdown: Extension/MaxActiveQueries are transactions queued at
-- the admission gate; Extension/GravityMemory are Gravity memory waits.
SELECT wait_event_type, wait_event, COUNT(*) AS sessions
FROM pg_stat_activity
WHERE wait_event_type IS NOT NULL
GROUP BY wait_event_type, wait_event
ORDER BY sessions DESC;

-- Active statements running longer than 60 seconds (slow-query triage).
SELECT pid, usename, datname, application_name, state,
       wait_event_type, wait_event,
       EXTRACT(EPOCH FROM (now() - query_start))::numeric(12,1) AS runtime_s,
       substr(query, 1, 200) AS query
FROM pg_stat_activity
WHERE state = 'active'
  AND query_start IS NOT NULL
  AND pid <> pg_backend_pid()
  AND now() - query_start > interval '60 seconds'
ORDER BY query_start ASC;

-- Idle-in-transaction sessions (hold admission slots and snapshots).
SELECT pid, usename, datname, state,
       EXTRACT(EPOCH FROM (now() - xact_start))::numeric(12,1) AS xact_age_s,
       EXTRACT(EPOCH FROM (now() - state_change))::numeric(12,1) AS state_age_s,
       substr(query, 1, 160) AS query
FROM pg_stat_activity
WHERE state IN ('idle in transaction', 'idle in transaction (aborted)')
ORDER BY xact_start ASC;

-- Sessions currently waiting (locks, IO, Extension custom waits, ...).
SELECT pid, usename, datname, state, wait_event_type, wait_event,
       EXTRACT(EPOCH FROM (now() - xact_start))::numeric(12,1) AS xact_age_s,
       substr(query, 1, 160) AS query
FROM pg_stat_activity
WHERE wait_event_type IS NOT NULL
ORDER BY xact_start ASC NULLS LAST;

-- Admission gate + connection queue counters. This is a pgrust simple-query
-- debug command (NOT PostgreSQL SQL; run from psql, not inside a SQL file):
--
--   psql -X -h /run/pgrust -p 5432 -U postgres -d postgres \
--        -c 'pgrust: admission stats'
--
-- Example NOTICE output:
--   admission stats: max_active_queries active=N waiters=N total_waits=N
--   total_wait_ms=N | connection_queue queued=N total_queued=N served=N
--   timeouts=N hangups=N
--
-- Superuser-only per-backend memory context dump (also a debug command; W223
-- appends bounded `memctx: pool ...` lines for process-wide Hearth pool state):
--   psql ... -c 'pgrust: memctx'

-- ---------------------------------------------------------------------------
-- 3. Database counters (commits, temp, deadlocks, checksum failures, sessions)
-- ---------------------------------------------------------------------------
SELECT datname, numbackends,
       xact_commit, xact_rollback,
       blks_read, blks_hit,
       tup_returned, tup_fetched, tup_inserted, tup_updated, tup_deleted,
       temp_files, temp_bytes, deadlocks,
       -- checksum_* are NULL when data checksums are disabled; pgrust initdb
       -- enables checksums by default (--no-data-checksums disables them).
       checksum_failures, checksum_last_failure,
       blk_read_time, blk_write_time,
       sessions, sessions_abandoned, sessions_fatal, sessions_killed,
       parallel_workers_to_launch, parallel_workers_launched,
       stats_reset
FROM pg_stat_database
ORDER BY datname;

-- ---------------------------------------------------------------------------
-- 4. WAL, checkpointer, bgwriter, archiver
-- ---------------------------------------------------------------------------
SELECT wal_records, wal_fpi, wal_bytes, wal_buffers_full, stats_reset
FROM pg_stat_wal;

SELECT num_timed, num_requested, num_done,
       restartpoints_timed, restartpoints_req, restartpoints_done,
       write_time, sync_time, buffers_written, slru_written, stats_reset
FROM pg_stat_checkpointer;

SELECT buffers_clean, maxwritten_clean, buffers_alloc, stats_reset
FROM pg_stat_bgwriter;

SELECT current_setting('archive_mode') AS archive_mode,
       archived_count, last_archived_wal, last_archived_time,
       failed_count, last_failed_wal, last_failed_time, stats_reset
FROM pg_stat_archiver;

-- ---------------------------------------------------------------------------
-- 5. IO and SLRU statistics (enable track_io_timing / track_wal_io_timing
--    for read_time/write_time/sync_time values to be meaningful)
-- ---------------------------------------------------------------------------
SELECT backend_type, object, context,
       reads, read_bytes, read_time,
       writes, write_bytes, write_time,
       writebacks, writeback_time,
       extends, extend_bytes, extend_time,
       hits, evictions, reuses,
       fsyncs, fsync_time, stats_reset
FROM pg_stat_io
WHERE COALESCE(reads, 0) + COALESCE(writes, 0) + COALESCE(fsyncs, 0) > 0
ORDER BY backend_type, object, context;

SELECT name, blks_zeroed, blks_hit, blks_read, blks_written,
       blks_exists, flushes, truncates, stats_reset
FROM pg_stat_slru
ORDER BY name;

-- ---------------------------------------------------------------------------
-- 6. Table activity / vacuum health (examples: most dead tuples, oldest stats)
-- ---------------------------------------------------------------------------
SELECT schemaname, relname,
       seq_scan, seq_tup_read, idx_scan,
       n_tup_ins, n_tup_upd, n_tup_del, n_tup_hot_upd,
       n_live_tup, n_dead_tup, n_mod_since_analyze, n_ins_since_vacuum,
       last_vacuum, last_autovacuum, last_analyze, last_autoanalyze,
       vacuum_count, autovacuum_count, analyze_count, autoanalyze_count
FROM pg_stat_user_tables
ORDER BY n_dead_tup DESC
LIMIT 20;

-- Live VACUUM progress (optional; view exists in the shipped catalog).
SELECT pid, datname, relid, phase,
       heap_blks_total, heap_blks_scanned, heap_blks_vacuumed,
       indexes_total, indexes_processed
FROM pg_stat_progress_vacuum;

-- ---------------------------------------------------------------------------
-- 7. Replication (only meaningful when a standby/streaming setup is configured;
--    G3 end-to-end production validation is pending per docs/production/GOALS.md)
-- ---------------------------------------------------------------------------
-- Primary side: streaming standbys and lag.
SELECT pid, usename, application_name, client_addr, state,
       sent_lsn, write_lsn, flush_lsn, replay_lsn,
       write_lag, flush_lag, replay_lag,
       sync_priority, sync_state, reply_time
FROM pg_stat_replication
ORDER BY pid;

-- Replication slots (watch inactive slots and retained WAL).
SELECT slot_name, plugin, slot_type, database,
       temporary, active, active_pid,
       restart_lsn, confirmed_flush_lsn,
       wal_status, safe_wal_size, inactive_since,
       conflicting, invalidation_reason
FROM pg_replication_slots
ORDER BY slot_name;

-- Standby side: WAL receiver state. conninfo is intentionally omitted because
-- it can contain a password/connection string.
SELECT pid, status,
       receive_start_lsn, receive_start_tli,
       written_lsn, flushed_lsn, received_tli,
       last_msg_send_time, last_msg_receipt_time,
       latest_end_lsn, latest_end_time,
       slot_name, sender_host, sender_port
FROM pg_stat_wal_receiver;

-- Standby byte lag when in recovery (NULL outside recovery).
SELECT pg_is_in_recovery() AS in_recovery,
       pg_last_wal_receive_lsn() AS receive_lsn,
       pg_last_wal_replay_lsn() AS replay_lsn,
       pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS replay_bytes_behind;

-- ---------------------------------------------------------------------------
-- 8. TLS session visibility (cipher/version only; certificate expiry is NOT in
--    SQL. Use instance_aux /v1/status tls.*.not_after or healthcheck.sh --ssl-cert)
-- ---------------------------------------------------------------------------
SELECT ssl, version, cipher, bits, COUNT(*) AS sessions
FROM pg_stat_ssl
GROUP BY ssl, version, cipher, bits
ORDER BY sessions DESC;

-- ---------------------------------------------------------------------------
-- 9. Optional: pg_stat_statements (in-tree compiled-in contrib extension)
--    Requires preload_contrib = 'pg_stat_statements' at server start and
--    CREATE EXTENSION pg_stat_statements. Verify availability with
--    SELECT * FROM pg_available_extensions WHERE name = 'pg_stat_statements';
--    (pgrust's shipped full build includes the module; dev/minimal builds may not.)
-- ---------------------------------------------------------------------------
SELECT queryid, calls,
       round(total_exec_time::numeric, 1) AS total_exec_ms,
       round(mean_exec_time::numeric, 1) AS mean_exec_ms,
       round(max_exec_time::numeric, 1) AS max_exec_ms,
       rows, shared_blks_hit, shared_blks_read,
       substr(query, 1, 160) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;

SELECT dealloc, stats_reset
FROM pg_stat_statements_info;

-- Reset (superuser, explicit operator action only):
-- SELECT pg_stat_statements_reset();

-- ---------------------------------------------------------------------------
-- 10. Key configuration snapshot (safe subset; no secrets)
-- ---------------------------------------------------------------------------
SELECT name, setting, unit, source
FROM pg_settings
WHERE name IN (
    'max_connections',
    'superuser_reserved_connections',
    'reserved_connections',
    'max_active_queries',
    'connection_queue_size',
    'connection_queue_timeout',
    'shared_buffers',
    'work_mem',
    'max_stack_depth',
    'io_method',
    'track_activities',
    'track_counts',
    'track_io_timing',
    'track_wal_io_timing',
    'compute_query_id',
    'stats_fetch_consistency',
    'log_destination',
    'logging_collector',
    'log_min_duration_statement',
    'log_statement',
    'log_connections',
    'log_disconnections',
    'log_lock_waits',
    'log_temp_files',
    'log_line_prefix',
    'archive_mode',
    'archive_command',
    'wal_level',
    'max_wal_senders',
    'max_replication_slots',
    'ssl',
    'ssl_cert_file',
    'ssl_key_file',
    'ssl_ca_file',
    'preload_contrib',
    'pgrust.instance_aux',
    'pgrust.memory_watchdog',
    'pgrust.memory_watchdog_threshold',
    'pgrust.memory_cancel_threshold',
    'pgrust.memory_watchdog_limit',
    'pgrust.memory_governor_threshold',
    'pgrust.memory_target',
    'pgrust.memory_broker',
    'pgrust.memory_ladder',
    'pgrust.memory_cancel_rule',
    'pgrust.statement_mem_limit'
)
ORDER BY name;

-- ---------------------------------------------------------------------------
-- 11. Optional pgrust memory broker/ladder views
--     These views are NOT in the shipped catalog. A superuser must apply
--     scripts/memory-broker-views.sql once (DROP/CREATE statements; on demand)
--     on the target database before querying them. Functions are reserved
--     builtins 9070-9082 in crates/gravity/hosts/src/membroker/view.rs.
-- ---------------------------------------------------------------------------
SELECT mode, limit_bytes, b_bytes, free_b_bytes,
       r_low_bytes, r_high_bytes, bar_bytes, fixed_bytes,
       unattributed_bytes, work_demand_bytes, fits,
       plans, plan_us_max, panics, stopped, age_s, parts
FROM pgrust_memory_budget;

SELECT consumer, current_bytes, cap_bytes, floor_bytes, ceiling_bytes,
       desired_bytes, target_bytes, elastic_bytes,
       frozen, hold, targeted,
       hits, misses, evicted_bytes
FROM pgrust_memory_broker
ORDER BY current_bytes DESC
LIMIT 20;

SELECT kind, name, misses, waits, wait_ns, wait_max_ns,
       refusals, last_tries, climbs, runs,
       relief_bytes, ns, cancels, line_bytes
FROM pgrust_memory_ladder
ORDER BY kind, name;

SELECT seq, started, ended, wait_us, site,
       need_bytes, read_bytes, line_bytes, rungs, relief_bytes, outcome
FROM pgrust_memory_ladder_episodes
ORDER BY seq DESC
LIMIT 20;

SELECT account, pid, running,
       statement_bytes, statement_peak_bytes,
       account_bytes, heap_bytes, mapped_bytes,
       pool_reserved_bytes, class
FROM pgrust_memory_accounts
ORDER BY account_bytes DESC
LIMIT 20;

SELECT kind, name, value, default_value, source
FROM pgrust_memory_settings
ORDER BY kind, name;

-- Process-wide Hearth page-pool accounting (W223): allocator choice, claimed/warm/in-use/resident bytes
-- and idle-tail default/active/counters. W237 adds kind 'stack' (process-wide thread-stack mapped/resident
-- from /proc/self/smaps) and kind 'retained' (allocator-retained decomposition with explicit live/resident
-- source, Hearth free-present lower bound). Values are text so counters and names share one row shape.
-- W237 also measures pgrust_memory_reconcile's thread_stacks term (resident stack Rss), and defines
-- allocator_retained = max(0, allocator_resident - live + not_resident_heap); see the W237 docs.
SELECT kind, name, value, source, note
FROM pgrust_memory_pool
ORDER BY kind, name;
