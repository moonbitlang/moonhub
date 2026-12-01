DROP VIEW pipeline_provider_job_routing;

CREATE VIEW pipeline_provider_job_routing AS
SELECT candidate.*
FROM pipeline_provider_job_environment candidate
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
    OR EXISTS (SELECT 1 FROM pipeline_job_environment WHERE job_id = candidate.job_id)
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
