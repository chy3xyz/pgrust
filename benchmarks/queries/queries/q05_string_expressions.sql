-- q05: string predicate and expression evaluation.
-- Exercises: LIKE prefix predicate, lower() expression, IN list over a text
-- column, grouped aggregation over dictionary-coded text columns.
SELECT platform,
       event_type,
       count(*) AS events
FROM events
WHERE event_type LIKE 'api.%'
  AND lower(country_code) IN ('us', 'de', 'gb', 'in')
GROUP BY platform, event_type
ORDER BY events DESC, platform, event_type
LIMIT 20;
