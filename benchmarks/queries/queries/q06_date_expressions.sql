-- q06: date/timestamp expression grouping.
-- Exercises: date_trunc('month', timestamp), extract(isodow ...), timestamp
-- range predicate, count/avg grouped by derived date keys.
SELECT date_trunc('month', occurred_at)::timestamp AS month,
       extract(isodow FROM occurred_at)::int AS dow,
       count(*) AS events,
       avg(duration_ms) AS avg_duration_ms
FROM events
WHERE occurred_at >= TIMESTAMP '2025-01-01 00:00:00'
GROUP BY 1, 2
ORDER BY 1, 2;
