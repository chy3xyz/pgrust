-- q08: per-tenant distinct users with top-N.
-- Exercises: count(DISTINCT user_id), grouped aggregation with a distinct
-- state, sort + LIMIT with deterministic tie-breakers.
SELECT tenant_id,
       count(DISTINCT user_id) AS active_users
FROM events
WHERE occurred_on >= DATE '2025-02-15'
GROUP BY tenant_id
ORDER BY active_users DESC, tenant_id
LIMIT 10;
