-- Preserve current IDs and immutable definitions for saved-job replay.
DROP VIEW pipeline_provider_job_routing;
DROP VIEW pipeline_provider_job_routing_by_policy;
DROP VIEW pipeline_provider_job_environment;
DROP VIEW pipeline_provider_job_environment_by_policy;
DROP INDEX pipeline_provider_default_environment;
ALTER TABLE pipeline_provider_environment RENAME TO pipeline_provider_environment_old;
CREATE TABLE pipeline_provider_environment (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  provider_id INTEGER NOT NULL REFERENCES pipeline_provider(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  environment_json TEXT NOT NULL CHECK (json_valid(environment_json)),
  labels_json TEXT NOT NULL CHECK (json_valid(labels_json)),
  is_default INTEGER NOT NULL CHECK (is_default IN (0,1)),
  ordinal INTEGER NOT NULL DEFAULT 0,
  current_environment_id INTEGER REFERENCES pipeline_provider_environment(id) ON DELETE CASCADE,
  release_json TEXT CHECK (json_valid(release_json)),
  CHECK (current_environment_id IS NULL OR (current_environment_id<>id AND is_default=0))
);
INSERT INTO pipeline_provider_environment(id,provider_id,name,environment_json,labels_json,is_default,ordinal)
SELECT id,provider_id,name,environment_json,labels_json,is_default,
  ROW_NUMBER() OVER (PARTITION BY provider_id ORDER BY id)-1
FROM pipeline_provider_environment_old;
DROP TABLE pipeline_provider_environment_old;
CREATE UNIQUE INDEX pipeline_provider_environment_name ON pipeline_provider_environment(provider_id,name)
  WHERE current_environment_id IS NULL;
CREATE UNIQUE INDEX pipeline_provider_default_environment ON pipeline_provider_environment(provider_id)
  WHERE is_default=1;
CREATE INDEX pipeline_provider_environment_history ON pipeline_provider_environment(current_environment_id);
CREATE TRIGGER pipeline_provider_environment_history_immutable BEFORE UPDATE ON pipeline_provider_environment
WHEN OLD.current_environment_id IS NOT NULL
BEGIN SELECT RAISE(ABORT,'historical execution environments are immutable'); END;
CREATE TRIGGER pipeline_provider_environment_history_owner BEFORE INSERT ON pipeline_provider_environment
WHEN NEW.current_environment_id IS NOT NULL
BEGIN
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM pipeline_provider_environment current
    WHERE current.id=NEW.current_environment_id AND current.provider_id=NEW.provider_id
      AND current.current_environment_id IS NULL)
    THEN RAISE(ABORT,'history requires a current environment in the same provider') END;
END;
CREATE TRIGGER pipeline_provider_environment_limit BEFORE INSERT ON pipeline_provider_environment
WHEN NEW.current_environment_id IS NULL
BEGIN
  SELECT CASE WHEN (SELECT COUNT(*) FROM pipeline_provider_environment
    WHERE provider_id=NEW.provider_id AND current_environment_id IS NULL)>=8
    THEN RAISE(ABORT,'at most eight current environments') END;
END;
ALTER TABLE pipeline_worker ADD COLUMN environment_protocol INTEGER NOT NULL DEFAULT 0;
ALTER TABLE pipeline_worker ADD COLUMN prepared_environments_json TEXT NOT NULL DEFAULT '[]'
  CHECK (json_valid(prepared_environments_json));

CREATE VIEW pipeline_provider_job_environment_by_policy AS
WITH policy(use_saved_environment) AS (VALUES (0), (1))
SELECT candidate.* FROM (
SELECT p.id AS provider_id, j.id AS job_id, e.id AS environment_id,
  e.environment_json, e.is_default, policy.use_saved_environment,
  COALESCE(pinned.environment_json, reused.environment_json) IS NOT NULL AS has_saved_environment
FROM pipeline_provider p
JOIN pipeline_provider_environment e ON e.provider_id=p.id
CROSS JOIN pipeline_job j
CROSS JOIN policy
LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id AND policy.use_saved_environment=1
LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id AND policy.use_saved_environment=1 AND pinned.job_id IS NULL
LEFT JOIN pipeline_job_environment reused ON reused.job_id=reuse.source_job_id
WHERE (e.current_environment_id IS NULL OR
  (policy.use_saved_environment=1 AND COALESCE(pinned.job_id,reused.job_id) IS NOT NULL))
AND NOT EXISTS (
  SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
  AND NOT EXISTS (SELECT 1 FROM json_each(e.labels_json) own WHERE own.value=required.label)
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_provider_label shared
    WHERE shared.provider_id=p.id AND shared.label=required.label
      AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
      AND shared.label NOT IN ('x64','arm64')
  )
)
-- Prefer an equivalent current binding, then the earliest retained definition.
-- Keep this correlated with the job: materializing all job/profile candidates
-- would make each heartbeat or claim scan the complete historical job queue.
AND (e.current_environment_id IS NULL OR NOT EXISTS (
  SELECT 1 FROM pipeline_provider_environment preferred
  WHERE preferred.provider_id=e.provider_id
    AND (preferred.current_environment_id IS NULL OR preferred.id<e.id)
    AND json_extract(preferred.environment_json,'$.image')=json_extract(e.environment_json,'$.image')
    AND json_extract(preferred.environment_json,'$.selector')=json_extract(e.environment_json,'$.selector')
    AND json_extract(preferred.environment_json,'$.architecture')=json_extract(e.environment_json,'$.architecture')
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
      AND NOT EXISTS (SELECT 1 FROM json_each(preferred.labels_json) own WHERE own.value=required.label)
      AND NOT EXISTS (
        SELECT 1 FROM pipeline_provider_label shared WHERE shared.provider_id=p.id AND shared.label=required.label
          AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
          AND shared.label NOT IN ('x64','arm64')
      )
    )
))
AND (
  COALESCE(pinned.job_id, reused.job_id) IS NOT NULL OR e.is_default=1 OR EXISTS (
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
  COALESCE(pinned.job_id, reused.job_id) IS NULL OR (
    json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.image')=json_extract(e.environment_json,'$.image')
    AND json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.selector')=json_extract(e.environment_json,'$.selector')
    AND json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.architecture')=json_extract(e.environment_json,'$.architecture')
  )
)
UNION ALL
SELECT p.id, j.id, NULL, NULL, 1, policy.use_saved_environment, 0
FROM pipeline_provider p CROSS JOIN pipeline_job j CROSS JOIN policy
WHERE NOT EXISTS (SELECT 1 FROM pipeline_provider_environment e WHERE e.provider_id=p.id)
  AND (policy.use_saved_environment=0 OR NOT EXISTS (SELECT 1 FROM pipeline_job_saved_runner_image pinned WHERE pinned.job_id=j.id))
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
    OR candidate.has_saved_environment
    OR NOT EXISTS (
      SELECT 1 FROM pipeline_job_label requested
      JOIN pipeline_provider_environment environment ON environment.provider_id = p.id AND environment.current_environment_id IS NULL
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
