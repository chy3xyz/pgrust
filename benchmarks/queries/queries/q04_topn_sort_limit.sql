-- q04: top-N tenants by bytes_out.
-- Exercises: grouped aggregation over a higher-cardinality integer key,
-- full sort + LIMIT (top-N) with deterministic tie-breakers.
SELECT tenant_id,
       sum(bytes_out) AS total_bytes,
       count(*) AS events
FROM events
GROUP BY tenant_id
ORDER BY total_bytes DESC, tenant_id
LIMIT 10;
