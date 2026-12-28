-- pgrust metrics queries for postgres_exporter / manual verification.
--
-- All statements are read-only and verified against the shipped catalog
-- (crates/bin/initdb/share/system_views.sql) and deploy/monitoring/queries.sql.
-- They are duplicated inline in deploy/monitoring/postgres_exporter.yml because
-- postgres_exporter's custom-query YAML embeds its own SQL strings. Keep both
-- files in sync.
--
-- Metric names below assume postgres_exporter's default --metric-prefix=pg.
-- postgres_exporter names a custom query metric `<query_key>_<column>` where
-- `<query_key>` is the YAML top-level key (with the first "pg" replaced by the
-- metric prefix). Each query key here starts with pgrust_, producing the
-- contract names used in deploy/monitoring/alerts.yml.
--
-- Not available as SQL (see deploy/monitoring/README.md):
--   * pgrust_connection_queue_depth / pgrust_admission_active_queries:
--     no catalog view; `psql -c 'pgrust: admission stats'` emits one NOTICE
--     with the D6 connection-queue counters, parsed from watched logs by
--     deploy/monitoring/pgrust_metrics_watcher.sh; timeout log lines are
--     counted by the same watcher. pgrust_connection_queue_depth is the
--     alert metric (the watcher also emits diagnostic admission-stats gauges).
--   * pgrust_instance_aux_*: /v1/status is mTLS JSON, not SQL; scraped by
--     deploy/monitoring/pgrust_aux_bridge.sh/.py (read-only bridge).

-- pgrust_connections_current, pgrust_connections_max
SELECT
  COALESCE(SUM(CASE WHEN backend_type = 'client backend' THEN 1 ELSE 0 END), 0) AS "current",
  CAST(current_setting('max_connections') AS integer) AS "max"
FROM pg_stat_activity;

-- pgrust_admission_gate_waiters
SELECT COUNT(*) AS waiters
FROM pg_stat_activity
WHERE wait_event_type = 'Extension'
  AND wait_event = 'MaxActiveQueries';

-- pgrust_active_queries_over_60s
SELECT COUNT(*) AS over_60s
FROM pg_stat_activity
WHERE state = 'active'
  AND query_start IS NOT NULL
  AND pid <> pg_backend_pid()
  AND now() - query_start > interval '60 seconds';

-- pgrust_checksum_failures_total{datname="..."}
-- checksum_failures is NULL when data checksums are disabled; omitted then.
SELECT datname, checksum_failures AS total
FROM pg_stat_database
WHERE datname IS NOT NULL
  AND checksum_failures IS NOT NULL;

-- pgrust_replication_lag_seconds{application_name="..."}
-- Aggregated per application_name to avoid duplicate Prometheus label sets.
SELECT application_name,
       COALESCE(MAX(EXTRACT(EPOCH FROM replay_lag)), 0)::double precision AS seconds
FROM (
  SELECT COALESCE(application_name, '') AS application_name, replay_lag
  FROM pg_stat_replication
) AS replication
GROUP BY application_name;

-- pgrust_replication_streaming_standbys, pgrust_replication_expected_standbys
-- Replace the literal 0 with the expected standby count to enable
-- PgrustReplicationBroken (0 disables it).
SELECT
  COALESCE(SUM(CASE WHEN state = 'streaming' THEN 1 ELSE 0 END), 0) AS streaming_standbys,
  0 AS expected_standbys
FROM pg_stat_replication;

-- pgrust_wal_receiver_connected
-- Returns zero rows on a primary; on a standby returns 1 (streaming) or 0.
-- conninfo is deliberately not selected (it can contain a password).
SELECT CASE
         WHEN EXISTS (
           SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming'
         ) THEN 1 ELSE 0
       END AS connected
FROM (SELECT 1 AS probe) AS probe_row
WHERE pg_is_in_recovery();

-- pgrust_wal_archiver_failing
SELECT CASE
         WHEN current_setting('archive_mode') = 'off' THEN 0
         WHEN last_failed_time IS NOT NULL
              AND (last_archived_time IS NULL OR last_failed_time > last_archived_time)
           THEN 1
         ELSE 0
       END AS failing
FROM pg_stat_archiver;

-- ---------------------------------------------------------------------------
-- W229 Hearth page-pool accounting (optional pgrust_memory_pool view)
-- Dependencies: a superuser must apply scripts/memory-broker-views.sql once
-- per database (OID 9082). Diagnostic gauges; no alert rule consumes them.
-- Metric names:
--   pgrust_memory_pool_pool_allocates
--   pgrust_memory_pool_pool_on
--   pgrust_memory_pool_hearth_default
--   pgrust_memory_pool_global_build
--   pgrust_memory_pool_claimed_bytes
--   pgrust_memory_pool_warm_free_bytes
--   pgrust_memory_pool_lazy_committed_bytes
--   pgrust_memory_pool_in_use_total_bytes
--   pgrust_memory_pool_moved_vmas_bytes
--   pgrust_memory_pool_warm_target_bytes
--   pgrust_memory_pool_idle_tail_default
--   pgrust_memory_pool_idle_tail_switch
--   pgrust_memory_pool_idle_tail_active
--   pgrust_memory_pool_idle_tail_cuts_total
--   pgrust_memory_pool_idle_tail_runs_total
--   pgrust_memory_pool_idle_tail_bytes_total
--   pgrust_memory_pool_idle_tail_defers_total
--   pgrust_memory_pool_idle_tail_splits_total
--   pgrust_memory_pool_idle_tail_stops_total
--   pgrust_memory_pool_idle_tail_ns_total
--   pgrust_memory_pool_idle_tail_max_ns
--   pgrust_memory_pool_resident_bytes
--   pgrust_memory_pool_resident_age_ms
--   pgrust_memory_pool_warm_bytes
--   pgrust_memory_pool_in_use_bytes
--   pgrust_memory_pool_allocator_info

WITH p AS (
  SELECT kind, name, CAST(value AS double precision) AS num
  FROM pgrust_memory_pool
  WHERE kind IN ('pool', 'warm', 'idle_tail')
     OR (kind = 'allocator' AND name IN ('hearth_default', 'global_build'))
)
SELECT
  MAX(CASE WHEN kind = 'pool' AND name = 'allocates' THEN num END) AS pool_allocates,
  MAX(CASE WHEN kind = 'pool' AND name = 'on' THEN num END) AS pool_on,
  MAX(CASE WHEN kind = 'allocator' AND name = 'hearth_default' THEN num END) AS hearth_default,
  MAX(CASE WHEN kind = 'allocator' AND name = 'global_build' THEN num END) AS global_build,
  MAX(CASE WHEN kind = 'pool' AND name = 'claimed' THEN num END) AS claimed_bytes,
  MAX(CASE WHEN kind = 'pool' AND name = 'warm_free' THEN num END) AS warm_free_bytes,
  MAX(CASE WHEN kind = 'pool' AND name = 'lazy_committed' THEN num END) AS lazy_committed_bytes,
  MAX(CASE WHEN kind = 'pool' AND name = 'in_use_total' THEN num END) AS in_use_total_bytes,
  MAX(CASE WHEN kind = 'pool' AND name = 'moved_vmas' THEN num END) AS moved_vmas_bytes,
  MAX(CASE WHEN kind = 'pool' AND name = 'warm_target' THEN num END) AS warm_target_bytes,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'default' THEN num END) AS idle_tail_default,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'switch' THEN num END) AS idle_tail_switch,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'active' THEN num END) AS idle_tail_active,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'cuts' THEN num END) AS idle_tail_cuts_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'runs' THEN num END) AS idle_tail_runs_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'bytes' THEN num END) AS idle_tail_bytes_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'defers' THEN num END) AS idle_tail_defers_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'splits' THEN num END) AS idle_tail_splits_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'stops' THEN num END) AS idle_tail_stops_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'ns' THEN num END) AS idle_tail_ns_total,
  MAX(CASE WHEN kind = 'idle_tail' AND name = 'max_ns' THEN num END) AS idle_tail_max_ns
FROM p;

-- Resident bytes/age are NULL before the first present sweep (and when the pool
-- is off). HAVING COUNT(*) > 0 makes rows absent instead of emitting NULL.
SELECT
  MAX(CASE WHEN name = 'bytes' THEN CAST(value AS double precision) END) AS bytes,
  MAX(CASE WHEN name = 'age_ms' THEN CAST(value AS double precision) END) AS age_ms
FROM pgrust_memory_pool
WHERE kind = 'resident'
  AND value IS NOT NULL
HAVING COUNT(*) > 0;

-- Warm-free split by pool part (zero/dirty/central/shelved/dead/stranded/parked/waste).
SELECT name AS part,
       CAST(value AS double precision) AS bytes
FROM pgrust_memory_pool
WHERE kind = 'warm';

-- Live pool bytes by tag (16 bounded tags from pagepool::Tag::ALL).
SELECT name AS tag,
       CAST(value AS double precision) AS bytes
FROM pgrust_memory_pool
WHERE kind = 'in_use';

-- Allocator choice as an info gauge.
SELECT value AS allocator,
       1 AS info
FROM pgrust_memory_pool
WHERE kind = 'allocator'
  AND name = 'allocator';
