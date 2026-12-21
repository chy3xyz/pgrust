-- Deterministic synthetic analytical fixture for the reproducible benchmark driver.
--
-- This is NOT ClickBench, TPC-H, TPC-DS or TPC-C. It is a small self-contained
-- schema and loader intended to compare scan/aggregate/join/sort/string/date
-- operator behavior between pgrust (heap or pgrcolumnar) and native PostgreSQL 18.
--
-- Usage (run inside an explicit, disposable test schema):
--   CREATE SCHEMA bench_test;
--   PGOPTIONS='-c search_path=bench_test' psql -X -v ON_ERROR_STOP=1 \
--     -v table_am=heap -v scale=1 -v seed=w11-v1 -f benchmarks/queries/fixture.sql
--
-- pgrust columnar:
--   First register the access method in the database (once):
--     CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
--   then pass -v table_am=pgrcolumnar.
--
-- psql variables:
--   scale     integer >= 1; 1 => 200000 events, 20000 users, 2000 tenants (default 1)
--   seed      text; mixed into md5 row hashes (default w11-v1)
--   table_am  heap | pgrcolumnar (default heap)
--
-- Determinism: every value is derived from the row number and md5(seed || ...).
-- No random(), clock, or external files are used. Same (scale, seed) produces
-- identical rows on every host and every engine.
--
-- The loader creates tables without dropping existing objects. It is meant to
-- fail if run in a schema that already contains these tables; the driver drops
-- and recreates only the explicitly named test schema when --init is passed.

\set ON_ERROR_STOP on

\if :{?scale}
\else
\set scale 1
\endif
\if :{?seed}
\else
\set seed w11-v1
\endif
\if :{?table_am}
\else
\set table_am heap
\endif

SET client_min_messages = warning;

CREATE TABLE tenants (
    tenant_id integer NOT NULL,
    name text COLLATE "C" NOT NULL,
    plan text COLLATE "C" NOT NULL,
    region text COLLATE "C" NOT NULL,
    seats integer NOT NULL,
    mrr numeric(12,2) NOT NULL
) USING :"table_am";

INSERT INTO tenants
SELECT t.i::int AS tenant_id,
       'tenant-' || lpad(t.i::text, 6, '0') AS name,
       (ARRAY['free','starter','team','business','enterprise'])[1 + (t.h1 % 5)] AS plan,
       (ARRAY['us-east','us-west','eu-west','eu-central','ap-south'])[1 + ((t.h1 / 5) % 5)] AS region,
       10 + (t.h2 % 500)::int AS seats,
       ((t.h2 % 500000) / 100.0)::numeric(12,2) AS mrr
FROM (
    SELECT g.i,
           (('x' || substr(md5(:'seed' || '-tenant-a-' || g.i::text), 1, 7))::bit(28)::int) AS h1,
           (('x' || substr(md5(:'seed' || '-tenant-b-' || g.i::text), 1, 7))::bit(28)::int) AS h2
    FROM generate_series(1, (:scale * 2000)::bigint) AS g(i)
) t;

CREATE TABLE events (
    event_id bigint NOT NULL,
    occurred_at timestamp NOT NULL,
    occurred_on date NOT NULL,
    tenant_id integer NOT NULL,
    user_id integer NOT NULL,
    event_type text COLLATE "C" NOT NULL,
    platform text COLLATE "C" NOT NULL,
    country_code text COLLATE "C" NOT NULL,
    status_code integer NOT NULL,
    duration_ms integer NOT NULL,
    bytes_out bigint NOT NULL,
    amount numeric(12,2),
    payload text COLLATE "C",
    request_id text COLLATE "C" NOT NULL
) USING :"table_am";

INSERT INTO events
SELECT y.i::bigint AS event_id,
       y.occurred_at,
       y.occurred_at::date AS occurred_on,
       (1 + (y.h1 % (:scale * 2000)))::int AS tenant_id,
       (1 + (y.h2 % (:scale * 20000)))::int AS user_id,
       (ARRAY['api.view','api.write','ui.click','ui.submit','auth.login','auth.fail',
              'billing.charge','billing.refund','search.query','file.upload','share.create','admin.sync'])[1 + (y.h3 % 12)] AS event_type,
       (ARRAY['web','ios','android','macos','windows','api'])[1 + (y.h2 / 20000 % 6)] AS platform,
       (ARRAY['US','DE','GB','FR','IN','BR','JP','CA','AU','NL','ES','IT','SE','PL','MX','KR','SG','CH','BE','AT'])[1 + (y.h4 % 20)] AS country_code,
       (CASE WHEN y.h3 % 1000 < 880 THEN 200
             WHEN y.h3 % 1000 < 915 THEN 201
             WHEN y.h3 % 1000 < 930 THEN 204
             WHEN y.h3 % 1000 < 950 THEN 302
             WHEN y.h3 % 1000 < 970 THEN 400
             WHEN y.h3 % 1000 < 985 THEN 404
             WHEN y.h3 % 1000 < 995 THEN 429
             ELSE 503 END)::int AS status_code,
       (y.h4 % 10000)::int AS duration_ms,
       (y.h1 % 500000)::bigint * 10 AS bytes_out,
       CASE WHEN y.h2 % 5 = 0
            THEN ((y.h3 % 100000) / 100.0)::numeric(12,2)
       END AS amount,
       CASE WHEN y.h2 % 4 = 0
            THEN '{"trace":"' || substr(md5(:'seed' || '-payload-' || y.i::text), 1, 16)
                 || '","ok":' || (y.h4 % 10 <> 0)::text || '}'
       END AS payload,
       md5(:'seed' || '-req-' || y.i::text) AS request_id
FROM (
    SELECT x.*,
           TIMESTAMP '2025-01-01 00:00:00'
             + ((x.i - 1) * 7776000 / (:scale * 200000)::bigint) * INTERVAL '1 second'
             + (x.h4 % 1000) * INTERVAL '1 millisecond' AS occurred_at
    FROM (
        SELECT g.i,
               (('x' || substr(md5(:'seed' || '-event-a-' || g.i::text), 1, 7))::bit(28)::int) AS h1,
               (('x' || substr(md5(:'seed' || '-event-b-' || g.i::text), 1, 7))::bit(28)::int) AS h2,
               (('x' || substr(md5(:'seed' || '-event-c-' || g.i::text), 1, 7))::bit(28)::int) AS h3,
               (('x' || substr(md5(:'seed' || '-event-d-' || g.i::text), 1, 7))::bit(28)::int) AS h4
        FROM generate_series(1, (:scale * 200000)::bigint) AS g(i)
    ) x
) y;

ANALYZE tenants;
ANALYZE events;

SELECT 'events' AS relation, count(*) AS rows FROM events
UNION ALL
SELECT 'tenants', count(*) FROM tenants;
