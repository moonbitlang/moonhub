-- time.sql has replaced the defaults and trigger bodies in this transaction.
-- Do not resolve a similarly named function in another schema or cascade
-- through unexpected dependencies. A failure rolls back the entire upgrade.
SELECT set_config('search_path', quote_ident(current_schema()), true);
DROP FUNCTION strftime(text, numeric, text);
DROP FUNCTION strftime(text, text, text);
DROP FUNCTION datetime(text, text);
DROP FUNCTION moonhub_utc_time(text, text);
