-- W211 TEST FIXTURE ONLY - synthetic SQL-only extension, not a real extension.
CREATE FUNCTION w211_fixture_marker() RETURNS text
LANGUAGE sql
AS $$ SELECT 'w211-synthetic-fixture'::text $$;
