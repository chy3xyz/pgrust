-- q07: selective error-status filter + grouped aggregate.
-- Exercises: inequality/range predicate on an integer column with day
-- predicates, selective scan plus count/max aggregation grouped by status.
SELECT status_code,
       count(*) AS events,
       max(duration_ms) AS max_duration_ms
FROM events
WHERE status_code >= 500
  AND occurred_on >= DATE '2025-03-01'
GROUP BY status_code
ORDER BY status_code;
