-- q02: grouped aggregation on two low-cardinality dictionary columns.
-- Exercises: full-table scan, hash/group aggregation, sum/avg over integers
-- and nullable numeric, ordered top-N output.
SELECT platform,
       country_code,
       count(*) AS events,
       sum(bytes_out) AS total_bytes,
       avg(duration_ms) AS avg_duration_ms,
       coalesce(sum(amount), 0)::numeric(18,2) AS revenue
FROM events
GROUP BY platform, country_code
ORDER BY events DESC, platform, country_code
LIMIT 20;
