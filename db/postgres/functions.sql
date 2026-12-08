-- Keep the persisted UTC timestamp and JSON text representations used by
-- MoonHub wire payloads and imported rows.
CREATE COLLATION moonhub_nocase (
  provider = icu, locale = 'und-u-ks-level2', deterministic = false
);

CREATE FUNCTION moonhub_utc_time(value text, modifier text) RETURNS timestamp
LANGUAGE plpgsql VOLATILE
AS $$
DECLARE result timestamp;
BEGIN
  IF modifier = 'unixepoch' THEN
    RETURN to_timestamp(value::double precision) AT TIME ZONE 'UTC';
  ELSIF value = 'now' THEN
    result := clock_timestamp() AT TIME ZONE 'UTC';
  ELSE
    result := value::timestamp;
  END IF;
  RETURN result + COALESCE(modifier::interval, interval '0');
END;
$$;

CREATE FUNCTION datetime(value text, modifier text DEFAULT NULL) RETURNS text
LANGUAGE sql VOLATILE
RETURN to_char(moonhub_utc_time(value, modifier), 'YYYY-MM-DD HH24:MI:SS');

CREATE FUNCTION strftime(format text, value text, modifier text DEFAULT NULL) RETURNS text
LANGUAGE sql VOLATILE
RETURN CASE format
  WHEN '%s' THEN floor(extract(epoch FROM moonhub_utc_time(value, modifier)))::bigint::text
  WHEN '%Y-%m-%dT%H:%M:%SZ' THEN to_char(moonhub_utc_time(value, modifier), 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  WHEN '%Y-%m-%dT%H:%M:%fZ' THEN to_char(moonhub_utc_time(value, modifier), 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
END;

CREATE FUNCTION strftime(format text, value numeric, modifier text) RETURNS text
LANGUAGE sql VOLATILE
RETURN strftime(format, value::text, modifier);

CREATE FUNCTION instr(haystack text, needle text) RETURNS integer
LANGUAGE sql IMMUTABLE STRICT
RETURN strpos(haystack, needle);

CREATE FUNCTION json_valid(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT
RETURN value IS JSON;

CREATE FUNCTION json_extract(value text, path text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
RETURN value::jsonb #>> string_to_array(substr(path, 3), '.');

CREATE FUNCTION json_type(value text, path text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
RETURN jsonb_typeof(value::jsonb #> string_to_array(substr(path, 3), '.'));

CREATE FUNCTION json_set(value text, path text, replacement json) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
RETURN jsonb_set(value::jsonb, string_to_array(substr(path, 3), '.'), replacement::jsonb)::text;

CREATE FUNCTION json_each(document text, path text DEFAULT NULL)
RETURNS TABLE(key text, value text)
LANGUAGE sql IMMUTABLE
AS $$
  SELECT entry.key, entry.value
  FROM (
    SELECT CASE
      WHEN path IS NULL THEN document::jsonb
      ELSE document::jsonb #> string_to_array(substr(path, 3), '.')
    END AS obj
  ) input
  CROSS JOIN LATERAL jsonb_each_text(
    CASE WHEN jsonb_typeof(input.obj) = 'object' THEN input.obj ELSE '{}'::jsonb END
  ) entry
  UNION ALL
  SELECT (entry.number - 1)::text, entry.value
  FROM (
    SELECT CASE
      WHEN path IS NULL THEN document::jsonb
      ELSE document::jsonb #> string_to_array(substr(path, 3), '.')
    END AS obj
  ) input
  CROSS JOIN LATERAL jsonb_array_elements_text(
    CASE WHEN jsonb_typeof(input.obj) = 'array' THEN input.obj ELSE '[]'::jsonb END
  ) WITH ORDINALITY AS entry(value, number)
$$;

CREATE FUNCTION json_type(value text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
RETURN jsonb_typeof(value::jsonb);

CREATE FUNCTION json_array_length(value text) RETURNS integer
LANGUAGE sql IMMUTABLE STRICT
RETURN CASE WHEN jsonb_typeof(value::jsonb) = 'array'
  THEN jsonb_array_length(value::jsonb)
  ELSE 0
END;

CREATE FUNCTION max(left_value bigint, right_value bigint) RETURNS bigint
LANGUAGE sql IMMUTABLE STRICT
RETURN greatest(left_value, right_value);

CREATE FUNCTION min(left_value bigint, right_value bigint) RETURNS bigint
LANGUAGE sql IMMUTABLE STRICT
RETURN least(left_value, right_value);

-- SQLite json() accepts JSON text and preserves nested JSON values in builders.
CREATE FUNCTION json(value json) RETURNS json
LANGUAGE sql IMMUTABLE STRICT
RETURN value;
