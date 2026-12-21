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
