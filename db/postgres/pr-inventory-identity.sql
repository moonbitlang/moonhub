SELECT jsonb_build_object(
  'site', jsonb_build_object('database',current_database(),'schema',current_schema(),
                             'marker','moonhub_schema'::regclass::oid::bigint),
  'schema', (SELECT version FROM moonhub_schema),
  'frozen', encode(sha256(coalesce(string_agg(sha256(convert_to(item::text,'UTF8')),
    ''::bytea ORDER BY (item->>'repository')::bigint, (item->>'mr')::bigint,
    (item->>'version')::bigint), ''::bytea)), 'hex')
)::text AS identity FROM pr_inventory
