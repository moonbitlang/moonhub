-- Schema 98: Org webhook upstream trigger parity.
-- Extends the 7 repository webhook trigger functions (issue, merge_request,
-- review, merge-push, workflow_run) so org repositories without repository-level
-- webhooks still emit webhook_event rows for active org team_webhook fanout.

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
 AND (
   EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
   OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',issue,') > 0))
 );
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_merge_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  -- The repository ref transaction already delivers the push webhook.
  IF NEW.push_key IS NOT NULL THEN RETURN NEW; END IF;
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'mr:' || NEW.id,CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event',CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,'action',NEW.kind,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'draft',CAST(CASE resource.draft WHEN TRUE THEN 'true' ELSE 'false' END AS json),'merge_base_sha',resource.merge_base_sha,'source_branch',resource.source_branch,'target_branch',resource.target_branch,'merged_sha',resource.merged_sha,'source_sha',resource.head_sha,'target_sha',resource.target_sha),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body,'head_sha',resource.head_sha,'discussion_id',CAST(COALESCE(NEW.discussion_id,CASE WHEN NEW.kind='comment' OR (NEW.kind IN ('approved','changes_requested','withdrawn') AND trim(NEW.body) <> '') THEN NEW.id END) AS TEXT)))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.actor_id
 WHERE resource.id=NEW.merge_request_id
 AND (
   EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
   OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',' || (CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END) || ',') > 0))
 );
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_review_request() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'head_sha',resource.head_sha),'reviewer_id',CAST(NEW.user_id AS TEXT))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.requested_by
 WHERE resource.id=NEW.merge_request_id
 AND (
   EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
   OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',review,') > 0))
 );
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
   'ref','refs/heads/' || m.target_branch,'before',COALESCE(q.batch_base_sha,m.target_sha),'after',m.merged_sha)
   FROM merge_request m
   JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=NEW.actor_id
   LEFT JOIN merge_queue_entry q ON q.id=(SELECT MAX(e.id) FROM merge_queue_entry e JOIN merge_queue_group g ON g.entry_id=e.id WHERE e.merge_request_id=m.id AND g.state='merged' AND g.head_sha=m.merged_sha)
 WHERE (q.id IS NULL OR q.batch_last=TRUE) AND m.id=NEW.merge_request_id
   AND (
     EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
     OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',push,') > 0))
   );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_webhook_review_rerequest() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.generation<>OLD.generation) IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'head_sha',resource.head_sha),'reviewer_id',CAST(NEW.user_id AS TEXT))
   FROM merge_request resource
   JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
   LEFT JOIN "user" u ON u.id=NEW.requested_by
   WHERE resource.id=NEW.merge_request_id
   AND (
     EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
     OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',review,') > 0))
   );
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
 AND (
   EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
   OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',workflow_run,') > 0))
 );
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
   AND (
     EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE)
     OR (t.kind='org' AND EXISTS(SELECT 1 FROM team_webhook th WHERE th.team_id=r.team_id AND th.active=TRUE AND strpos(',' || th.events || ',', ',workflow_run,') > 0))
   );
  END IF;
  RETURN NEW;
END;
$$;
