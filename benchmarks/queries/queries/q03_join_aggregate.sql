-- q03: join between the event fact and the tenant dimension, then aggregate.
-- Exercises: hash join build/probe, grouped aggregation over joined keys,
-- nullable numeric sum, sort/limit on the aggregate result.
SELECT t.plan,
       t.region,
       count(*) AS events,
       coalesce(sum(e.amount), 0)::numeric(18,2) AS revenue,
       avg(e.duration_ms) AS avg_duration_ms
FROM events e
JOIN tenants t ON t.tenant_id = e.tenant_id
GROUP BY t.plan, t.region
ORDER BY revenue DESC, t.plan, t.region
LIMIT 20;
