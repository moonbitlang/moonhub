-- Shared by fresh installs and the schema 81 to 82 upgrade.
-- Persist UTC text even when the database session uses another time zone.
ALTER TABLE "user"
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE team
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE team_member
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE invitation
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN expires_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+7 days', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE session
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE invitation_session
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE email_outbox
  ALTER COLUMN next_attempt_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE ssh_key
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_job
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE site_settings
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE merge_request
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE merge_revision
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE merge_activity
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE merge_job
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE issue
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE issue_activity
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_audit
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE mail_settings
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE pipeline_run
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE pipeline_job_attempt
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE password_reset
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN expires_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+30 minutes', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_ref_event
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_deploy_key
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE collaboration_event
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE "attachment"
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_webhook
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE webhook_event
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE webhook_delivery
  ALTER COLUMN next_attempt_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE webhook_attempt
  ALTER COLUMN started_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE webhook_ref_intent
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_mirror
  ALTER COLUMN next_attempt_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE mirror_attempt
  ALTER COLUMN started_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE mirror_host_check
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_secret
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_variable
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE repository_release
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
ALTER TABLE release_asset
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
ALTER TABLE repository_file_garbage
  ALTER COLUMN next_attempt_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE attachment_file_garbage
  ALTER COLUMN next_attempt_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE pipeline_deployment_review
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE pipeline_check_run
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN updated_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE "access_token"
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE merge_viewed_file
  ALTER COLUMN viewed_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE registration_code
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN expires_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+7 days', 'YYYY-MM-DD HH24:MI:SS'));
ALTER TABLE registration_email_verification
  ALTER COLUMN created_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
  ALTER COLUMN expires_at SET DEFAULT (to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+30 minutes', 'YYYY-MM-DD HH24:MI:SS'));

CREATE OR REPLACE FUNCTION mh_repository_deploy_key_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE repository_deploy_key SET revoked_at = COALESCE(revoked_at, to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'))
    WHERE repository_id = OLD.id;
  RETURN OLD;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_ref_ready() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state='ready' AND OLD.state<>'ready') IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','push',
   'action',CASE WHEN replace(NEW.new_sha,'0','')='' THEN 'deleted' WHEN replace(NEW.old_sha,'0','')='' THEN 'created' ELSE 'updated' END,
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),
   'sender',CASE WHEN NEW.deploy_key_id IS NOT NULL THEN json_build_object('type','deploy_key','id',CAST(NEW.deploy_key_id AS TEXT)) ELSE json_build_object('type','user','id',CAST(u.id AS TEXT),'username',u.name_key) END,
   'ref',NEW.reference,'before',NEW.old_sha,'after',NEW.new_sha)
   FROM repository r JOIN team t ON t.id=r.team_id LEFT JOIN "user" u ON u.id=NEW.actor_id
   WHERE r.id=NEW.repository_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_pipeline_artifact_storage_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms)
  VALUES(COALESCE((SELECT location FROM pipeline_artifact_location WHERE artifact_id=OLD.id),'legacy-fs'),
    OLD.storage_key,'namespace',floor(extract(epoch FROM clock_timestamp()))::bigint*1000+600000) ON CONFLICT(location,key,kind) DO UPDATE SET not_before_ms=excluded.not_before_ms;
  RETURN OLD;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_issue_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'issue:' || NEW.id,'issue',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','issue','action',NEW.kind,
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
 SELECT r.id,'mr:' || NEW.id,CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event',CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,'action',NEW.kind,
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
 SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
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
   SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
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
 SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','workflow_run','action',NEW.status,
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
   SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','workflow_run','action',NEW.status,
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
   SELECT r.id,'merge-push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','push','action','updated',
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

CREATE OR REPLACE FUNCTION mh_mirror_ref_ready() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state='ready' AND OLD.state='prepared') IS TRUE THEN
    UPDATE repository_mirror SET generation=generation+1,
   status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
   attempts=0,next_attempt_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),last_error=''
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
   attempts=0,next_attempt_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),last_error=''
   WHERE repository_id=(SELECT repository_id FROM merge_request WHERE id=NEW.merge_request_id) AND active=TRUE
   AND (branch IS NULL OR branch=(SELECT target_branch FROM merge_request WHERE id=NEW.merge_request_id));
  END IF;
  RETURN NEW;
END;
$$;
