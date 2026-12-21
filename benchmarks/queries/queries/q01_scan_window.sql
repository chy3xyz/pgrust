-- q01: range-filtered scan + scalar aggregation over a selective date window.
-- Exercises: date predicate on the sorted-in-time fact column (potential
-- granule/zone-map pruning on columnar), low-cardinality text equality,
-- count/sum/avg over a filtered subset.
SELECT count(*) AS rows,
       sum(bytes_out) AS total_bytes,
       avg(duration_ms) AS avg_duration_ms
FROM events
WHERE occurred_on BETWEEN DATE '2025-02-01' AND DATE '2025-02-07'
  AND platform = 'web';
