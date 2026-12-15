ALTER TABLE access_token DROP COLUMN last_used_at;

-- Compare the JSON view to the saved text as JSON on existing installations.
CREATE OR REPLACE FUNCTION mh_pipeline_expanded_job_restore_saved_environment() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pipeline_job_environment (job_id, environment_json)
  SELECT NEW.job_id, saved.environment_json
  FROM pipeline_job j
  JOIN pipeline_run_saved_environment saved ON saved.run_id=j.run_id AND saved.job_key=j.job_key
  JOIN pipeline_expanded_job_runner_identity expanded ON expanded.job_id=j.id
    AND expanded.identity_json::jsonb=saved.expanded_identity_json::jsonb
  WHERE j.id=NEW.job_id;
  RETURN NEW;
END;
$$;

-- Schedule garbage collection ten minutes after asset deletion.
CREATE OR REPLACE FUNCTION mh_release_asset_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO release_blob_garbage(location,storage_key,due_ms)
  VALUES(old.location,old.storage_key,floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint + 600000) ON CONFLICT DO NOTHING;
  RETURN OLD;
END;
$$;
