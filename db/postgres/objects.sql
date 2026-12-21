-- Shared by new installations and the upgrade from schema 80.
CREATE UNIQUE INDEX repository_release_tag ON repository_release(repository_id,tag) WHERE deleted=FALSE;

CREATE INDEX pipeline_concurrency_unadmitted_run ON pipeline_concurrency_slot(run_id, job_id)
    WHERE admitted = FALSE;

CREATE INDEX merge_discussion_file_cursor ON merge_discussion(
  merge_request_id,
  (anchor::jsonb->>'base_sha'),
  (anchor::jsonb->>'head_sha'),
  (anchor::jsonb->>'old_path'),
  (anchor::jsonb->>'new_path'),
  id
);

CREATE UNIQUE INDEX pipeline_provider_default_environment ON pipeline_provider_environment(provider_id)
  WHERE is_default=TRUE;

CREATE UNIQUE INDEX merge_queue_entry_live ON merge_queue_entry(merge_request_id) WHERE active = TRUE;

CREATE INDEX merge_queue_entry_due ON merge_queue_entry(poll_after, id) WHERE active = TRUE;

CREATE INDEX merge_queue_group_cleanup ON merge_queue_group(id) WHERE ref_cleaned = FALSE AND state IN ('merged', 'failed', 'obsolete');

CREATE VIEW pipeline_current_run AS
SELECT * FROM pipeline_run WHERE definition_version = 10
WITH LOCAL CHECK OPTION;

CREATE VIEW collaboration_access AS
SELECT r.id AS repository_id, u.id AS user_id,
       ((u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))) AS contributor
FROM repository r JOIN "user" u ON u.status = 'active'
LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
WHERE r.ready = TRUE AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member') OR r.visibility = 'public');

CREATE VIEW collaboration_notification_visible AS
SELECT n.id, n.user_id, n.read_at, e.kind, e.version, e.created_at,
       e.actor_id, e.discussion_id, e.comment_id,
       COALESCE(actor.display_name, 'Moonhub') AS actor,
       t.id AS thread_id, t.repository_id, t.issue_id, t.merge_request_id,
       owner.name_key AS owner, r.name AS repository_name,
       COALESCE(i.number, m.number) AS number, COALESCE(i.title, m.title) AS title
FROM collaboration_notification n JOIN collaboration_event e ON e.id = n.event_id
JOIN collaboration_thread t ON t.id = e.thread_id
JOIN collaboration_access access ON access.repository_id = t.repository_id AND access.user_id = n.user_id
JOIN repository r ON r.id = t.repository_id JOIN team owner ON owner.id = r.team_id
LEFT JOIN "user" actor ON actor.id = e.actor_id
LEFT JOIN issue i ON i.id = t.issue_id LEFT JOIN merge_request m ON m.id = t.merge_request_id;

CREATE VIEW pipeline_provider_job_group AS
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

CREATE VIEW pipeline_run_schedule AS SELECT run_id,repository_id,group_key,admitted FROM pipeline_concurrency_slot WHERE job_id IS NULL;

CREATE VIEW pipeline_concurrency_live AS
  SELECT s.*,COALESCE(j.status,r.status) AS status,r.cancel_requested FROM pipeline_concurrency_slot s JOIN pipeline_current_run r ON r.id=s.run_id LEFT JOIN pipeline_job j ON j.id=s.job_id WHERE COALESCE(j.status,r.status)<>'completed';

CREATE VIEW pipeline_deployment_admission AS
 SELECT d.job_id FROM pipeline_job_deployment d JOIN repository_deployment_environment e ON e.id=d.environment_id JOIN pipeline_job j ON j.id=d.job_id JOIN pipeline_current_run r ON r.id=j.run_id
 WHERE d.state='approved' AND d.policy_version=e.version AND e.repository_id=r.repository_id
 AND (jsonb_array_length(e.reviewers_json::jsonb)=0 OR EXISTS (
   SELECT 1 FROM pipeline_deployment_review v JOIN "user" u ON u.id=v.actor_id JOIN repository repo ON repo.id=r.repository_id LEFT JOIN team_member tm ON tm.team_id=repo.team_id AND tm.user_id=u.id
   WHERE v.job_id=d.job_id AND v.environment_id=e.id AND v.policy_version=e.version AND v.decision='approved' AND u.status='active'
     AND (u.is_site_admin=TRUE OR tm.role IN ('owner','admin','member'))
     AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(e.reviewers_json::jsonb) reviewer WHERE reviewer.value=u.id::text)
 ));

CREATE VIEW pipeline_job_saved_runner_image AS
SELECT job_id, environment_json FROM pipeline_job_environment
UNION ALL
SELECT reuse.job_id, source.environment_json
FROM pipeline_job_reuse reuse
JOIN pipeline_job_environment source ON source.job_id=reuse.source_job_id
WHERE NOT EXISTS (SELECT 1 FROM pipeline_job_environment saved WHERE saved.job_id=reuse.job_id);

CREATE VIEW pipeline_expanded_job_runner_identity AS
SELECT job_id, json_array(
  (definition_json::jsonb->>'matrix'),
  (definition_json::jsonb->>'call_inputs'),
  (definition_json::jsonb->>'runs_on'),
  (definition_json::jsonb->>'runner_group'),
  (definition_json::jsonb->>'containers') IS NOT NULL
) AS identity_json
FROM pipeline_job_definition;

CREATE VIEW pipeline_provider_job_environment_by_policy AS
WITH policy(use_saved_environment) AS (VALUES (FALSE), (TRUE))
SELECT candidate.* FROM (
SELECT p.id AS provider_id, j.id AS job_id, e.id AS environment_id,
  e.environment_json, e.is_default, policy.use_saved_environment,
  COALESCE(pinned.environment_json, reused.environment_json) IS NOT NULL AS has_saved_environment
FROM pipeline_provider p
JOIN pipeline_provider_environment e ON e.provider_id=p.id
CROSS JOIN pipeline_job j
CROSS JOIN policy
LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id AND policy.use_saved_environment
LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id AND policy.use_saved_environment AND pinned.job_id IS NULL
LEFT JOIN pipeline_job_environment reused ON reused.job_id=reuse.source_job_id
WHERE (e.current_environment_id IS NULL OR
  (policy.use_saved_environment AND COALESCE(pinned.job_id,reused.job_id) IS NOT NULL))
AND NOT EXISTS (
  SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(
        CASE jsonb_typeof(e.labels_json::jsonb)
          WHEN 'array' THEN e.labels_json::jsonb
          WHEN 'object' THEN jsonb_path_query_array(e.labels_json::jsonb, '$.*')
          ELSE '[]'::jsonb
        END
      ) own WHERE own.value=required.label)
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
    AND (preferred.environment_json::jsonb->>'image')=(e.environment_json::jsonb->>'image')
    AND (preferred.environment_json::jsonb->>'selector')=(e.environment_json::jsonb->>'selector')
    AND (preferred.environment_json::jsonb->>'architecture')=(e.environment_json::jsonb->>'architecture')
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(
        CASE jsonb_typeof(preferred.labels_json::jsonb)
          WHEN 'array' THEN preferred.labels_json::jsonb
          WHEN 'object' THEN jsonb_path_query_array(preferred.labels_json::jsonb, '$.*')
          ELSE '[]'::jsonb
        END
      ) own WHERE own.value=required.label)
      AND NOT EXISTS (
        SELECT 1 FROM pipeline_provider_label shared WHERE shared.provider_id=p.id AND shared.label=required.label
          AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
          AND shared.label NOT IN ('x64','arm64')
      )
    )
))
AND (
  COALESCE(pinned.job_id, reused.job_id) IS NOT NULL OR e.is_default=TRUE OR EXISTS (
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
    (COALESCE(pinned.environment_json,reused.environment_json)::jsonb->>'image')=(e.environment_json::jsonb->>'image')
    AND (COALESCE(pinned.environment_json,reused.environment_json)::jsonb->>'selector')=(e.environment_json::jsonb->>'selector')
    AND (COALESCE(pinned.environment_json,reused.environment_json)::jsonb->>'architecture')=(e.environment_json::jsonb->>'architecture')
  )
)
UNION ALL
SELECT p.id, j.id, NULL, NULL, TRUE, policy.use_saved_environment, false
FROM pipeline_provider p CROSS JOIN pipeline_job j CROSS JOIN policy
WHERE NOT EXISTS (SELECT 1 FROM pipeline_provider_environment e WHERE e.provider_id=p.id)
  AND (NOT policy.use_saved_environment OR NOT EXISTS (SELECT 1 FROM pipeline_job_saved_runner_image pinned WHERE pinned.job_id=j.id))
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
FROM pipeline_provider_job_environment_by_policy WHERE use_saved_environment;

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
      CROSS JOIN LATERAL jsonb_array_elements_text(
        CASE jsonb_typeof(environment.labels_json::jsonb)
          WHEN 'array' THEN environment.labels_json::jsonb
          WHEN 'object' THEN jsonb_path_query_array(environment.labels_json::jsonb, '$.*')
          ELSE '[]'::jsonb
        END
      ) advertised
      WHERE requested.job_id = candidate.job_id
        AND requested.label IN ('ubuntu-latest', 'ubuntu-22.04', 'ubuntu-24.04')
        AND (
          advertised.value = requested.label || '-slim'
          OR (advertised.value = 'ubuntu-slim' AND (
            requested.label = 'ubuntu-latest'
            OR requested.label = (environment.environment_json::jsonb->>'selector')
          ))
        )
    )
  )
  WHEN (p.config_json::jsonb->>'execution_mode') = 'windows-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'windows') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos-vm')
    AND (
      (p.config_json::jsonb->>'windows_vm_default') = 'enabled'
      OR EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label = 'windows-vm')
    )
  WHEN (p.config_json::jsonb->>'execution_mode') = 'macos-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'windows-vm', 'x64', 'macos-14'))
  WHEN (p.config_json::jsonb->>'execution_mode') = 'linux-ci' THEN
    NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('windows', 'macos', 'windows-vm', 'macos-vm'))
  ELSE false
END;

CREATE VIEW pipeline_provider_job_routing AS
SELECT provider_id, job_id, environment_id, environment_json, is_default
FROM pipeline_provider_job_routing_by_policy WHERE use_saved_environment;

CREATE TRIGGER pipeline_container_requirement_immutable BEFORE UPDATE OF requires_containers ON pipeline_job
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_container_requirement_immutable();

CREATE OR REPLACE FUNCTION mh_collaboration_event_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO collaboration_notification(event_id, user_id)
  SELECT NEW.id, access.user_id FROM collaboration_thread t
  JOIN collaboration_access access ON access.repository_id = t.repository_id
  LEFT JOIN notification_subscription s ON s.thread_id = t.id AND s.user_id = access.user_id
  WHERE t.id = NEW.thread_id AND access.user_id <> COALESCE(NEW.actor_id, 0)
    AND ((NEW.recipient_id IS NOT NULL AND access.user_id = NEW.recipient_id)
      OR (NEW.recipient_id IS NULL AND s.subscribed = TRUE)) ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_merge_check_failure_notification() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state IN ('completed', 'error') AND (NEW.state <> OLD.state OR NEW.conclusion <> OLD.conclusion)
  AND NEW.conclusion <> 'success') IS TRUE THEN
    INSERT INTO collaboration_event(thread_id, event_key, kind, version)
      SELECT t.id, 'check:' || NEW.id || ':' || COALESCE(NEW.run_number, 0) || ':' || NEW.state || ':' || NEW.conclusion,
        'checks_failed', NEW.version FROM collaboration_thread t JOIN merge_request m ON m.id = t.merge_request_id
      WHERE m.id = NEW.merge_request_id AND m.status = 'open' AND m.draft = FALSE
        AND m.current_version = NEW.version AND m.check_generation = NEW.generation ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_collaboration_notification_email() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO email_outbox(notification_id, to_email, subject, body, template)
  SELECT NEW.id, u.email, 'Moonhub collaboration notification',
    'New activity: ' || v.kind || chr(10) || '/' || v.owner || '/' || v.repository_name ||
    CASE WHEN v.issue_id IS NOT NULL THEN '/issues/' ELSE '/merge-requests/' END || v.number ||
    CASE WHEN v.discussion_id IS NOT NULL THEN '?discussion=' || v.discussion_id ||
      CASE WHEN v.comment_id IS NOT NULL THEN '&comment=' || v.comment_id || '#comment-' || v.comment_id
        ELSE '#discussion-' || v.discussion_id END
      ELSE '' END || chr(10) ||
    'Open Moonhub to view this item. Manage email delivery in your Inbox settings.', 'collaboration_notification'
  FROM collaboration_notification_visible v JOIN "user" u ON u.id = v.user_id
  JOIN notification_preferences p ON p.user_id = u.id AND p.email_enabled = TRUE
  WHERE v.id = NEW.id AND u.email IS NOT NULL;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_merge_discussion_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state_version <> OLD.state_version) IS TRUE THEN
    INSERT INTO merge_activity(merge_request_id, actor_id, kind, version, discussion_id)
      VALUES (NEW.merge_request_id, NEW.state_actor_id,
        CASE WHEN NEW.resolved = TRUE THEN 'discussion_resolved' ELSE 'discussion_reopened' END,
        NEW.version, NEW.id);
    INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, discussion_id)
      SELECT id, 'merge-discussion:' || NEW.id || ':' || NEW.state_version, NEW.state_actor_id,
        CASE WHEN NEW.resolved = TRUE THEN 'discussion_resolved' ELSE 'discussion_reopened' END,
        NEW.version, NEW.id FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_event_deliveries() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_delivery(webhook_id,event_id)
 SELECT h.id,NEW.id FROM repository_webhook h
 WHERE h.repository_id=NEW.repository_id AND h.active=TRUE
 AND strpos(',' || h.events || ',', ',' || NEW.kind || ',')>0;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_issue_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'issue:' || NEW.id,'issue',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','issue','action',NEW.kind,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'issue',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'edit_version',CAST(resource.edit_version AS TEXT)),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body))
 FROM issue resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.actor_id
 WHERE resource.id=NEW.issue_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_merge_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'mr:' || NEW.id,CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,json_build_object('schema_version',1,'occurred_at',datetime('now'),'event',CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,'action',NEW.kind,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'draft',CAST(CASE resource.draft WHEN TRUE THEN 'true' ELSE 'false' END AS json),'version',CAST(resource.current_version AS TEXT),'source_branch',resource.source_branch,'target_branch',resource.target_branch,'merged_sha',resource.merged_sha,'source_sha',(SELECT source_sha FROM merge_revision WHERE merge_request_id=resource.id AND version=NEW.version),'target_sha',(SELECT target_sha FROM merge_revision WHERE merge_request_id=resource.id AND version=NEW.version)),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body,'version',CAST(NEW.version AS TEXT),'discussion_id',CAST(COALESCE(NEW.discussion_id,CASE WHEN NEW.kind='comment' THEN NEW.id END) AS TEXT)))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.actor_id
 WHERE resource.id=NEW.merge_request_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_review_request() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','review','action','review_requested',
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'version',CAST(NEW.version AS TEXT)),'reviewer_id',CAST(NEW.user_id AS TEXT))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.requested_by
 WHERE resource.id=NEW.merge_request_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_review_rerequest() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.generation<>OLD.generation) IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','review','action','review_requested',
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'version',CAST(NEW.version AS TEXT)),'reviewer_id',CAST(NEW.user_id AS TEXT))
   FROM merge_request resource
   JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
   LEFT JOIN "user" u ON u.id=NEW.requested_by
   WHERE resource.id=NEW.merge_request_id
   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_pipeline_created() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','workflow_run','action',NEW.status,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'run',json_build_object('number',CAST(resource.number AS TEXT),'workflow',resource.workflow_path,'branch',resource.source_branch,'sha',resource.commit_sha,'state',resource.status,'conclusion',resource.conclusion))
 FROM pipeline_run resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.requested_by_user_id
 WHERE resource.id=NEW.id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_pipeline_state() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.status<>OLD.status OR COALESCE(NEW.conclusion,'')<>COALESCE(OLD.conclusion,'')) IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','workflow_run','action',NEW.status,
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'run',json_build_object('number',CAST(resource.number AS TEXT),'workflow',resource.workflow_path,'branch',resource.source_branch,'sha',resource.commit_sha,'state',resource.status,'conclusion',resource.conclusion))
   FROM pipeline_run resource
   JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
   LEFT JOIN "user" u ON u.id=NEW.requested_by_user_id
   WHERE resource.id=NEW.id
   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_merge_push() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.kind='merged') IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'merge-push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','push','action','updated',
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),
   'sender',json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key),
   'ref','refs/heads/' || m.target_branch,'before',COALESCE(q.batch_base_sha,v.target_sha),'after',m.merged_sha)
   FROM merge_request m JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=NEW.version
   JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=NEW.actor_id
   LEFT JOIN merge_queue_entry q ON q.id=(SELECT MAX(e.id) FROM merge_queue_entry e JOIN merge_queue_group g ON g.entry_id=e.id WHERE e.merge_request_id=m.id AND g.state='merged' AND g.head_sha=m.merged_sha)
 WHERE (q.id IS NULL OR q.batch_last=TRUE) AND m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_discussion_anchor() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (OLD.anchor IS NULL AND NEW.anchor IS NOT NULL) IS TRUE THEN
    UPDATE webhook_event SET payload=jsonb_set(payload::jsonb,'{activity,anchor}',NEW.anchor::jsonb)::text
   WHERE event_key='mr:' || NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_mirror_ref_ready() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state='ready' AND OLD.state='prepared') IS TRUE THEN
    UPDATE repository_mirror SET generation=generation+1,
   status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
   attempts=0,next_attempt_at=datetime('now'),last_error=''
   WHERE repository_id=NEW.repository_id AND active=TRUE
   AND (branch IS NULL OR NEW.reference='refs/heads/' || branch);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_mirror_merge_push() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.kind='merged') IS TRUE THEN
    UPDATE repository_mirror SET generation=generation+1,
   status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
   attempts=0,next_attempt_at=datetime('now'),last_error=''
   WHERE repository_id=(SELECT repository_id FROM merge_request WHERE id=NEW.merge_request_id) AND active=TRUE
   AND (branch IS NULL OR branch=(SELECT target_branch FROM merge_request WHERE id=NEW.merge_request_id));
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_merge_activity_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO notification_subscription(thread_id, user_id)
    SELECT id, NEW.actor_id FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id AND NEW.actor_id IS NOT NULL ON CONFLICT DO NOTHING;
  INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, discussion_id, comment_id)
    SELECT id, 'merge-activity:' || NEW.id, NEW.actor_id, NEW.kind, NEW.version,
      CASE WHEN NEW.discussion_id IS NOT NULL THEN NEW.discussion_id
        WHEN NEW.kind = 'comment' OR (NEW.kind IN ('approved', 'changes_requested', 'withdrawn') AND trim(NEW.body) <> '') THEN NEW.id
        ELSE NULL END,
      CASE WHEN NEW.discussion_id IS NOT NULL OR NEW.kind = 'comment'
        OR (NEW.kind IN ('approved', 'changes_requested', 'withdrawn') AND trim(NEW.body) <> '') THEN NEW.id ELSE NULL END
    FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id
      AND NEW.kind IN ('opened', 'comment', 'approved', 'changes_requested', 'withdrawn', 'merged', 'close', 'reopen', 'ready', 'updated', 'retargeted');
  UPDATE merge_review_request SET pending = FALSE
    WHERE merge_request_id = NEW.merge_request_id AND user_id = NEW.actor_id AND version = NEW.version
      AND NEW.kind IN ('approved', 'changes_requested');
  UPDATE merge_review_request SET version = NEW.version, pending = TRUE
    WHERE merge_request_id = NEW.merge_request_id AND NEW.kind IN ('updated', 'ready', 'reopen', 'retargeted');
  UPDATE merge_review_request SET pending = TRUE WHERE merge_request_id = NEW.merge_request_id AND user_id = NEW.actor_id AND NEW.kind = 'withdrawn';
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_pipeline_mr_lifecycle_event() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.kind IN ('ready','edit','retargeted','close','merged') AND NEW.actor_id IS NOT NULL) IS TRUE THEN
    INSERT INTO pipeline_workflow_event(repository_id,actor_id,source_key,event_name,branch,commit_sha,payload_json)
    SELECT m.repository_id,NEW.actor_id,'mr-activity:'||NEW.id,'pull_request',m.source_branch,
      COALESCE(m.merged_sha,v.source_sha),
      json_build_object('action',CASE NEW.kind WHEN 'ready' THEN 'ready_for_review' WHEN 'close' THEN 'closed' WHEN 'merged' THEN 'closed' ELSE 'edited' END,
        'number',m.number,'ref',CASE WHEN m.status='merged' THEN 'refs/heads/'||m.target_branch ELSE 'refs/pull/'||m.number||'/merge' END,
        'repository',json_build_object('full_name',t.name_key||'/'||r.name),
        'pull_request',json_build_object('id',m.id,'number',m.number,'title',m.title,'body',m.description,
          'draft',CAST(CASE WHEN m.draft=TRUE THEN 'true' ELSE 'false' END AS json),
          'merged',CAST(CASE WHEN m.status='merged' THEN 'true' ELSE 'false' END AS json),
          'state',CASE WHEN m.status='open' THEN 'open' ELSE 'closed' END,
          'head',json_build_object('sha',v.source_sha,'ref',m.source_branch,'repo',json_build_object('full_name',t.name_key||'/'||r.name)),
          'base',json_build_object('sha',v.target_sha,'ref',m.target_branch,'repo',json_build_object('full_name',t.name_key||'/'||r.name))))
    FROM merge_request m JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=m.current_version
    JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id WHERE m.id=NEW.merge_request_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER collaboration_event_notifications AFTER INSERT ON collaboration_event
FOR EACH ROW EXECUTE FUNCTION mh_collaboration_event_notifications();

CREATE OR REPLACE TRIGGER merge_check_failure_notification AFTER UPDATE OF state, conclusion ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_failure_notification();

CREATE OR REPLACE TRIGGER collaboration_notification_email AFTER INSERT ON collaboration_notification
FOR EACH ROW EXECUTE FUNCTION mh_collaboration_notification_email();

CREATE OR REPLACE TRIGGER merge_discussion_notifications AFTER UPDATE OF state_version ON merge_discussion
FOR EACH ROW EXECUTE FUNCTION mh_merge_discussion_notifications();

CREATE OR REPLACE TRIGGER webhook_event_deliveries AFTER INSERT ON webhook_event
FOR EACH ROW EXECUTE FUNCTION mh_webhook_event_deliveries();

CREATE OR REPLACE TRIGGER webhook_issue_activity AFTER INSERT ON issue_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_issue_activity();

CREATE OR REPLACE TRIGGER webhook_merge_activity AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_merge_activity();

CREATE OR REPLACE TRIGGER webhook_review_request AFTER INSERT ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_webhook_review_request();

CREATE OR REPLACE TRIGGER webhook_review_rerequest AFTER UPDATE OF generation ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_webhook_review_rerequest();

CREATE OR REPLACE TRIGGER webhook_pipeline_created AFTER INSERT ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_webhook_pipeline_created();

CREATE OR REPLACE TRIGGER webhook_pipeline_state AFTER UPDATE OF status,conclusion ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_webhook_pipeline_state();

CREATE OR REPLACE TRIGGER webhook_merge_push AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_merge_push();

CREATE OR REPLACE TRIGGER webhook_discussion_anchor AFTER UPDATE OF anchor ON merge_discussion
FOR EACH ROW EXECUTE FUNCTION mh_webhook_discussion_anchor();

CREATE OR REPLACE TRIGGER mirror_ref_ready AFTER UPDATE OF state ON mirror_ref_intent
FOR EACH ROW EXECUTE FUNCTION mh_mirror_ref_ready();

CREATE OR REPLACE TRIGGER mirror_merge_push AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_mirror_merge_push();

CREATE OR REPLACE TRIGGER merge_activity_notifications AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_merge_activity_notifications();

CREATE OR REPLACE TRIGGER pipeline_mr_lifecycle_event AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_mr_lifecycle_event();
