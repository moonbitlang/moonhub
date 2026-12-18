-- Run only while all writers and workers are stopped. Fail closed when a
-- runner or Git merge still owns work that may have external side effects.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pipeline_job_attempt WHERE status <> 'completed')
     OR EXISTS (SELECT 1 FROM merge_job WHERE status IN ('pending','running')) THEN
    RAISE EXCEPTION 'Drain active pipeline attempts and in-progress Git merges before schema 79';
  END IF;
END;
$$;

CREATE VIEW pipeline_current_run AS
SELECT * FROM pipeline_run WHERE definition_version = 10
WITH LOCAL CHECK OPTION;

-- Retain the historical runs and their numbers, pins and event ownership.
-- Avoid updating run status, which triggers webhooks and workflow_run events.
UPDATE pipeline_run SET cancel_requested = 1
WHERE definition_version <> 10 AND status <> 'completed' AND cancel_requested = 0;
UPDATE pipeline_job_attempt a SET token_hash = NULL
FROM pipeline_job j JOIN pipeline_run r ON r.id = j.run_id
WHERE j.id = a.job_id AND r.definition_version <> 10 AND a.token_hash IS NOT NULL;
DELETE FROM pipeline_concurrency_slot s USING pipeline_run r
WHERE s.run_id = r.id AND r.definition_version <> 10;
-- The normal deployment cancellation trigger closes pending approvals.
UPDATE pipeline_job j SET status = 'completed', conclusion = 'cancelled'
FROM pipeline_run r WHERE r.id = j.run_id AND r.definition_version <> 10
AND j.status <> 'completed';

-- Never inherit a previous generation's success or execution approval.
-- The normal check worker rediscovers workflows under current permissions.
UPDATE merge_request m SET check_generation = check_generation + 1, checks_poll_after = 0
WHERE m.status = 'open' AND EXISTS (
  SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id
    AND c.generation = m.check_generation AND c.version = m.current_version
);
UPDATE merge_check SET state = 'completed', conclusion = 'cancelled'
WHERE state IN ('pending','queued','running','awaiting_approval')
  AND NOT EXISTS (
    SELECT 1 FROM merge_request m WHERE m.id = merge_check.merge_request_id
      AND m.status = 'open' AND m.current_version = merge_check.version
      AND m.check_generation = merge_check.generation
  );
UPDATE pipeline_workflow_event e SET state = 'processed'
WHERE e.event_name = 'workflow_run' AND e.state = 'pending'
  AND EXISTS (
    SELECT 1 FROM pipeline_run r WHERE r.definition_version <> 10
      AND r.repository_id = e.repository_id AND e.source_key = 'completed:' || r.id
  );
UPDATE merge_queue_group SET state = 'obsolete' WHERE state IN ('pending', 'checking');
UPDATE merge_queue_entry SET batch_group_id = NULL, batch_position = NULL,
  batch_base_sha = NULL, batch_last = 0, poll_after = 0 WHERE active = 1;

CREATE OR REPLACE VIEW pipeline_provider_job_group AS
SELECT p.id AS provider_id,j.id AS job_id
FROM pipeline_provider p CROSS JOIN pipeline_job j
JOIN pipeline_run r ON r.id=j.run_id AND r.definition_version=10
LEFT JOIN pipeline_job_runner_group required ON required.job_id=j.id
WHERE required.job_id IS NULL OR EXISTS (
  SELECT 1 FROM pipeline_runner_group g
  JOIN pipeline_runner_group_provider member ON member.group_id=g.id AND member.provider_id=p.id
  JOIN pipeline_runner_group_repository grant_ ON grant_.group_id=g.id AND grant_.repository_id=r.repository_id
  WHERE g.name=required.group_name
);

CREATE OR REPLACE VIEW pipeline_run_schedule AS SELECT run_id,repository_id,group_key,admitted FROM pipeline_concurrency_slot WHERE job_id IS NULL;

CREATE OR REPLACE VIEW pipeline_concurrency_live AS
  SELECT s.*,COALESCE(j.status,r.status) AS status,r.cancel_requested FROM pipeline_concurrency_slot s JOIN pipeline_current_run r ON r.id=s.run_id LEFT JOIN pipeline_job j ON j.id=s.job_id WHERE COALESCE(j.status,r.status)<>'completed';

CREATE OR REPLACE VIEW pipeline_deployment_admission AS
 SELECT d.job_id FROM pipeline_job_deployment d JOIN repository_deployment_environment e ON e.id=d.environment_id JOIN pipeline_job j ON j.id=d.job_id JOIN pipeline_current_run r ON r.id=j.run_id
 WHERE d.state='approved' AND d.policy_version=e.version AND e.repository_id=r.repository_id
 AND (json_array_length(e.reviewers_json)=0 OR EXISTS (
   SELECT 1 FROM pipeline_deployment_review v JOIN "user" u ON u.id=v.actor_id JOIN repository repo ON repo.id=r.repository_id LEFT JOIN team_member tm ON tm.team_id=repo.team_id AND tm.user_id=u.id
   WHERE v.job_id=d.job_id AND v.environment_id=e.id AND v.policy_version=e.version AND v.decision='approved' AND u.status='active'
     AND (u.is_site_admin=1 OR tm.role IN ('owner','admin','member'))
     AND EXISTS (SELECT 1 FROM json_each(e.reviewers_json) reviewer WHERE reviewer.value=u.id::text)
 ));
