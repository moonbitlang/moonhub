-- Preview an unpinned rerun against the same routing rules that claims use.
DROP VIEW pipeline_provider_job_routing;
DROP VIEW pipeline_provider_job_environment;

CREATE VIEW pipeline_provider_job_environment_by_policy AS
WITH policy(use_saved_environment) AS (VALUES (0), (1))
SELECT candidate.* FROM (
SELECT p.id AS provider_id, j.id AS job_id, e.id AS environment_id,
  e.environment_json, e.is_default, policy.use_saved_environment
FROM pipeline_provider p
JOIN pipeline_provider_environment e ON e.provider_id=p.id
CROSS JOIN pipeline_job j
CROSS JOIN policy
LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id AND policy.use_saved_environment=1
WHERE NOT EXISTS (
  SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
  AND NOT EXISTS (SELECT 1 FROM json_each(e.labels_json) own WHERE own.value=required.label)
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_provider_label shared
    WHERE shared.provider_id=p.id AND shared.label=required.label
      AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
      AND shared.label NOT IN ('x64','arm64')
  )
)
AND (
  pinned.job_id IS NOT NULL OR e.is_default=1 OR EXISTS (
    SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_provider_label shared
      WHERE shared.provider_id=p.id AND shared.label=required.label
        AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
        AND shared.label NOT IN ('x64','arm64')
    )
  )
)
AND (
  pinned.job_id IS NULL OR (
    json_extract(pinned.environment_json,'$.image')=json_extract(e.environment_json,'$.image')
    AND json_extract(pinned.environment_json,'$.selector')=json_extract(e.environment_json,'$.selector')
    AND json_extract(pinned.environment_json,'$.architecture')=json_extract(e.environment_json,'$.architecture')
  )
)
UNION ALL
SELECT p.id, j.id, NULL, NULL, 1, policy.use_saved_environment
FROM pipeline_provider p CROSS JOIN pipeline_job j CROSS JOIN policy
WHERE NOT EXISTS (SELECT 1 FROM pipeline_provider_environment e WHERE e.provider_id=p.id)
  AND (policy.use_saved_environment=0 OR NOT EXISTS (SELECT 1 FROM pipeline_job_environment pinned WHERE pinned.job_id=j.id))
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_provider_label own
      WHERE own.provider_id=p.id AND own.label=required.label
    )
  )
) candidate JOIN pipeline_provider_job_group authorized
ON authorized.job_id=candidate.job_id AND authorized.provider_id=candidate.provider_id;

CREATE VIEW pipeline_provider_job_environment AS
SELECT provider_id, job_id, environment_id, environment_json, is_default
FROM pipeline_provider_job_environment_by_policy WHERE use_saved_environment=1;

CREATE VIEW pipeline_provider_job_routing_by_policy AS
SELECT candidate.*
FROM pipeline_provider_job_environment_by_policy candidate
JOIN pipeline_provider p ON p.id = candidate.provider_id
WHERE (
  (p.mode = 'docker' AND candidate.environment_id IS NOT NULL)
  OR NOT EXISTS (
    SELECT 1 FROM pipeline_job_label
    WHERE job_id = candidate.job_id
      AND label IN ('ubuntu-slim', 'ubuntu-22.04-slim', 'ubuntu-24.04-slim', 'debian-12-slim')
  )
)
AND CASE
  WHEN p.mode <> 'asg' THEN NOT EXISTS (
    SELECT 1 FROM pipeline_job_label
    WHERE job_id = candidate.job_id AND label IN ('windows-vm', 'macos-vm')
  )
  AND (
    p.mode <> 'docker'
    -- Keep the exact image available to jobs pinned before the provider changed.
    OR (candidate.use_saved_environment=1 AND EXISTS (
      SELECT 1 FROM pipeline_job_environment WHERE job_id=candidate.job_id
    ))
    OR NOT EXISTS (
      SELECT 1 FROM pipeline_job_label requested
      JOIN pipeline_provider_environment environment ON environment.provider_id = p.id
      JOIN json_each(environment.labels_json) advertised
      WHERE requested.job_id = candidate.job_id
        AND requested.label IN ('ubuntu-latest', 'ubuntu-22.04', 'ubuntu-24.04')
        AND (
          advertised.value = requested.label || '-slim'
          OR (advertised.value = 'ubuntu-slim' AND (
            requested.label = 'ubuntu-latest'
            OR requested.label = json_extract(environment.environment_json, '$.selector')
          ))
        )
    )
  )
  WHEN json_extract(p.config_json, '$.execution_mode') = 'windows-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'windows') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos-vm')
    AND (
      json_extract(p.config_json, '$.windows_vm_default') = 'enabled'
      OR EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label = 'windows-vm')
    )
  WHEN json_extract(p.config_json, '$.execution_mode') = 'macos-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'windows-vm', 'x64', 'macos-14'))
  WHEN json_extract(p.config_json, '$.execution_mode') = 'linux-ci' THEN
    NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('windows', 'macos', 'windows-vm', 'macos-vm'))
  ELSE 0
END;

CREATE VIEW pipeline_provider_job_routing AS
SELECT provider_id, job_id, environment_id, environment_json, is_default
FROM pipeline_provider_job_routing_by_policy WHERE use_saved_environment=1;

-- An explicit replay also applies saved images to jobs that expand later.
CREATE TABLE pipeline_run_saved_environment (
  run_id INTEGER NOT NULL REFERENCES pipeline_run(id) ON DELETE CASCADE,
  job_key TEXT NOT NULL,
  environment_json TEXT NOT NULL CHECK (json_valid(environment_json)),
  PRIMARY KEY (run_id, job_key)
);

CREATE TRIGGER pipeline_job_restore_saved_environment AFTER INSERT ON pipeline_job
BEGIN
  INSERT INTO pipeline_job_environment (job_id, environment_json)
  SELECT NEW.id, environment_json FROM pipeline_run_saved_environment
  WHERE run_id=NEW.run_id AND job_key=NEW.job_key;
END;
