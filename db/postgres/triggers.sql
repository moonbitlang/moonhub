-- Side effects and invariants installed after data import.

CREATE FUNCTION mh_pipeline_run_snapshot_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline run snapshots are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_snapshot_immutable BEFORE UPDATE OF repository_id, number, requested_by_user_id, workflow_path,
  workflow_name, source_branch, commit_sha, source_ref, definition_version,
  workflow_source, definition_json ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_snapshot_immutable();

CREATE FUNCTION mh_pipeline_run_trigger_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline trigger identity is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_trigger_immutable BEFORE UPDATE OF trigger_event_id ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_trigger_immutable();

CREATE FUNCTION mh_repository_deploy_key_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE repository_deploy_key SET revoked_at = COALESCE(revoked_at, datetime('now'))
    WHERE repository_id = OLD.id;
  RETURN OLD;
END;
$$;

CREATE TRIGGER repository_deploy_key_delete BEFORE DELETE ON repository
FOR EACH ROW EXECUTE FUNCTION mh_repository_deploy_key_delete();

CREATE FUNCTION mh_repository_deploy_key_identity_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'deploy key identity is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER repository_deploy_key_identity_immutable BEFORE UPDATE OF public_key, fingerprint, creator_id ON repository_deploy_key
FOR EACH ROW EXECUTE FUNCTION mh_repository_deploy_key_identity_immutable();

CREATE FUNCTION mh_repository_deploy_key_binding_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.repository_id IS NOT NULL) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'deploy key binding is immutable';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER repository_deploy_key_binding_immutable BEFORE UPDATE OF repository_id ON repository_deploy_key
FOR EACH ROW EXECUTE FUNCTION mh_repository_deploy_key_binding_immutable();

CREATE FUNCTION mh_repository_deploy_key_no_user_collision() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (EXISTS (SELECT 1 FROM ssh_key WHERE fingerprint = NEW.fingerprint OR public_key = NEW.public_key)) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'SSH public key is already registered';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER repository_deploy_key_no_user_collision BEFORE INSERT ON repository_deploy_key
FOR EACH ROW EXECUTE FUNCTION mh_repository_deploy_key_no_user_collision();

CREATE FUNCTION mh_ssh_key_no_deploy_collision() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (EXISTS (SELECT 1 FROM repository_deploy_key WHERE fingerprint = NEW.fingerprint OR public_key = NEW.public_key)) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'SSH public key is already registered';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER ssh_key_no_deploy_collision BEFORE INSERT ON ssh_key
FOR EACH ROW EXECUTE FUNCTION mh_ssh_key_no_deploy_collision();

CREATE FUNCTION mh_ssh_key_update_no_deploy_collision() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (EXISTS (SELECT 1 FROM repository_deploy_key WHERE fingerprint = NEW.fingerprint OR public_key = NEW.public_key)) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'SSH public key is already registered';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER ssh_key_update_no_deploy_collision BEFORE UPDATE OF fingerprint, public_key ON ssh_key
FOR EACH ROW EXECUTE FUNCTION mh_ssh_key_update_no_deploy_collision();

CREATE FUNCTION mh_merge_check_context_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'merge check context is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_check_context_immutable BEFORE UPDATE OF merge_request_id, version, generation, workflow_path ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_context_immutable();

CREATE FUNCTION mh_pipeline_run_merge_check_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline merge check identity is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_merge_check_immutable BEFORE UPDATE OF merge_check_id ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_merge_check_immutable();

CREATE FUNCTION mh_pipeline_run_merge_check_result() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.merge_check_id IS NOT NULL) IS TRUE THEN
    UPDATE merge_check SET state = NEW.status, conclusion = COALESCE(NEW.conclusion, '')
    WHERE id = NEW.merge_check_id AND run_number = NEW.number;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_merge_check_result AFTER UPDATE OF status, conclusion ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_merge_check_result();

CREATE FUNCTION mh_issue_notification_thread() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO collaboration_thread(repository_id, issue_id) VALUES (NEW.repository_id, NEW.id);
  RETURN NEW;
END;
$$;

CREATE TRIGGER issue_notification_thread AFTER INSERT ON issue
FOR EACH ROW EXECUTE FUNCTION mh_issue_notification_thread();

CREATE FUNCTION mh_merge_notification_thread() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO collaboration_thread(repository_id, merge_request_id) VALUES (NEW.repository_id, NEW.id);
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_notification_thread AFTER INSERT ON merge_request
FOR EACH ROW EXECUTE FUNCTION mh_merge_notification_thread();

CREATE FUNCTION mh_collaboration_event_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO collaboration_notification(event_id, user_id)
  SELECT NEW.id, access.user_id FROM collaboration_thread t
  JOIN collaboration_access access ON access.repository_id = t.repository_id
  LEFT JOIN notification_subscription s ON s.thread_id = t.id AND s.user_id = access.user_id
  WHERE t.id = NEW.thread_id AND access.user_id <> COALESCE(NEW.actor_id, 0)
    AND ((NEW.recipient_id IS NOT NULL AND access.user_id = NEW.recipient_id)
      OR (NEW.recipient_id IS NULL AND s.subscribed = 1)) ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE TRIGGER collaboration_event_notifications AFTER INSERT ON collaboration_event
FOR EACH ROW EXECUTE FUNCTION mh_collaboration_event_notifications();

CREATE FUNCTION mh_issue_activity_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO notification_subscription(thread_id, user_id)
    SELECT id, NEW.actor_id FROM collaboration_thread WHERE issue_id = NEW.issue_id ON CONFLICT DO NOTHING;
  INSERT INTO notification_subscription(thread_id, user_id)
    SELECT t.id, i.assignee_id FROM collaboration_thread t JOIN issue i ON i.id = t.issue_id
    WHERE i.id = NEW.issue_id AND i.assignee_id IS NOT NULL ON CONFLICT DO NOTHING;
  INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, recipient_id)
    SELECT t.id, 'issue-activity:' || NEW.id, NEW.actor_id,
      CASE WHEN NEW.kind = 'opened' AND i.assignee_id IS NOT NULL THEN 'assigned' ELSE NEW.kind END,
      CASE WHEN NEW.kind IN ('opened', 'assigned') THEN i.assignee_id ELSE NULL END
    FROM collaboration_thread t JOIN issue i ON i.id = t.issue_id
    WHERE i.id = NEW.issue_id AND NEW.kind IN ('opened', 'assigned', 'comment', 'close', 'reopen');
  RETURN NEW;
END;
$$;

CREATE TRIGGER issue_activity_notifications AFTER INSERT ON issue_activity
FOR EACH ROW EXECUTE FUNCTION mh_issue_activity_notifications();

CREATE FUNCTION mh_merge_review_request_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO notification_subscription(thread_id, user_id)
    SELECT t.id, NEW.user_id FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
      AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.user_id)
    UNION SELECT t.id, NEW.requested_by FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
      AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.requested_by) ON CONFLICT DO NOTHING;
  INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, recipient_id)
    SELECT id, 'review-request:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,
      NEW.requested_by, 'review_requested', NEW.version, NEW.user_id
    FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_review_request_notifications AFTER INSERT ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_merge_review_request_notifications();

CREATE FUNCTION mh_merge_review_rerequest_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.generation <> OLD.generation) IS TRUE THEN
    INSERT INTO notification_subscription(thread_id, user_id)
      SELECT t.id, NEW.user_id FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
        AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.user_id)
      UNION SELECT t.id, NEW.requested_by FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
        AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.requested_by) ON CONFLICT DO NOTHING;
    INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, recipient_id)
      SELECT id, 'review-request:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,
        NEW.requested_by, 'review_requested', NEW.version, NEW.user_id
      FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_review_rerequest_notifications AFTER UPDATE OF generation ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_merge_review_rerequest_notifications();

CREATE FUNCTION mh_merge_check_waiting_notification() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state = 'awaiting_approval') IS TRUE THEN
    INSERT INTO collaboration_event(thread_id, event_key, kind, version)
      SELECT id, 'check:' || NEW.id || ':approval', 'checks_awaiting_approval', NEW.version
      FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_check_waiting_notification AFTER INSERT ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_waiting_notification();

CREATE FUNCTION mh_merge_check_failure_notification() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state IN ('completed', 'error') AND (NEW.state <> OLD.state OR NEW.conclusion <> OLD.conclusion)
  AND NEW.conclusion <> 'success') IS TRUE THEN
    INSERT INTO collaboration_event(thread_id, event_key, kind, version)
      SELECT t.id, 'check:' || NEW.id || ':' || COALESCE(NEW.run_number, 0) || ':' || NEW.state || ':' || NEW.conclusion,
        'checks_failed', NEW.version FROM collaboration_thread t JOIN merge_request m ON m.id = t.merge_request_id
      WHERE m.id = NEW.merge_request_id AND m.status = 'open' AND m.draft = 0
        AND m.current_version = NEW.version AND m.check_generation = NEW.generation ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_check_failure_notification AFTER UPDATE OF state, conclusion ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_failure_notification();

CREATE FUNCTION mh_pipeline_run_context_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline run context is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_context_immutable BEFORE UPDATE OF context_json ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_context_immutable();

CREATE FUNCTION mh_merge_discussion_root() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.discussion_id IS NULL AND (NEW.kind = 'comment'
  OR (NEW.kind IN ('approved', 'changes_requested', 'withdrawn') AND trim(NEW.body) <> ''))) IS TRUE THEN
    INSERT INTO merge_discussion(id, merge_request_id, author_id, version)
      VALUES (NEW.id, NEW.merge_request_id, NEW.actor_id, NEW.version);
    UPDATE merge_activity SET discussion_id = NEW.id WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER a_merge_discussion_root AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_merge_discussion_root();

CREATE FUNCTION mh_merge_discussion_reply_scope() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.discussion_id IS NOT NULL) IS TRUE THEN
    IF NOT EXISTS (
      SELECT 1 FROM merge_discussion d WHERE d.id = NEW.discussion_id
        AND d.merge_request_id = NEW.merge_request_id AND d.version = NEW.version
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'discussion does not belong to this merge request revision';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_discussion_reply_scope BEFORE INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_merge_discussion_reply_scope();

CREATE FUNCTION mh_collaboration_notification_email() RETURNS trigger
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
  JOIN notification_preferences p ON p.user_id = u.id AND p.email_enabled = 1
  WHERE v.id = NEW.id AND u.email IS NOT NULL;
  RETURN NEW;
END;
$$;

CREATE TRIGGER collaboration_notification_email AFTER INSERT ON collaboration_notification
FOR EACH ROW EXECUTE FUNCTION mh_collaboration_notification_email();

CREATE FUNCTION mh_merge_discussion_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state_version <> OLD.state_version) IS TRUE THEN
    INSERT INTO merge_activity(merge_request_id, actor_id, kind, version, discussion_id)
      VALUES (NEW.merge_request_id, NEW.state_actor_id,
        CASE WHEN NEW.resolved = 1 THEN 'discussion_resolved' ELSE 'discussion_reopened' END,
        NEW.version, NEW.id);
    INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, discussion_id)
      SELECT id, 'merge-discussion:' || NEW.id || ':' || NEW.state_version, NEW.state_actor_id,
        CASE WHEN NEW.resolved = 1 THEN 'discussion_resolved' ELSE 'discussion_reopened' END,
        NEW.version, NEW.id FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_discussion_notifications AFTER UPDATE OF state_version ON merge_discussion
FOR EACH ROW EXECUTE FUNCTION mh_merge_discussion_notifications();

CREATE FUNCTION mh_merge_discussion_anchor_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (OLD.anchor IS NOT NULL AND OLD.anchor IS DISTINCT FROM NEW.anchor) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'discussion anchors are immutable';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_discussion_anchor_immutable BEFORE UPDATE OF anchor ON merge_discussion
FOR EACH ROW EXECUTE FUNCTION mh_merge_discussion_anchor_immutable();

CREATE FUNCTION mh_webhook_event_deliveries() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_delivery(webhook_id,event_id)
 SELECT h.id,NEW.id FROM repository_webhook h
 WHERE h.repository_id=NEW.repository_id AND h.active=1
 AND instr(',' || h.events || ',', ',' || NEW.kind || ',')>0;
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_event_deliveries AFTER INSERT ON webhook_event
FOR EACH ROW EXECUTE FUNCTION mh_webhook_event_deliveries();

CREATE FUNCTION mh_webhook_issue_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'issue:' || NEW.id,'issue',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','issue','action',NEW.kind,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'issue',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'edit_version',CAST(resource.edit_version AS TEXT)),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body))
 FROM issue resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.actor_id
 WHERE resource.id=NEW.issue_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_issue_activity AFTER INSERT ON issue_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_issue_activity();

CREATE FUNCTION mh_webhook_merge_activity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'mr:' || NEW.id,CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,json_build_object('schema_version',1,'occurred_at',datetime('now'),'event',CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,'action',NEW.kind,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'draft',CAST(CASE resource.draft WHEN 1 THEN 'true' ELSE 'false' END AS json),'version',CAST(resource.current_version AS TEXT),'source_branch',resource.source_branch,'target_branch',resource.target_branch,'merged_sha',resource.merged_sha,'source_sha',(SELECT source_sha FROM merge_revision WHERE merge_request_id=resource.id AND version=NEW.version),'target_sha',(SELECT target_sha FROM merge_revision WHERE merge_request_id=resource.id AND version=NEW.version)),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body,'version',CAST(NEW.version AS TEXT),'discussion_id',CAST(COALESCE(NEW.discussion_id,CASE WHEN NEW.kind='comment' THEN NEW.id END) AS TEXT)))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.actor_id
 WHERE resource.id=NEW.merge_request_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_merge_activity AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_merge_activity();

CREATE FUNCTION mh_webhook_review_request() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','review','action','review_requested',
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'version',CAST(NEW.version AS TEXT)),'reviewer_id',CAST(NEW.user_id AS TEXT))
 FROM merge_request resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.requested_by
 WHERE resource.id=NEW.merge_request_id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_review_request AFTER INSERT ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_webhook_review_request();

CREATE FUNCTION mh_webhook_review_rerequest() RETURNS trigger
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
   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_review_rerequest AFTER UPDATE OF generation ON merge_review_request
FOR EACH ROW EXECUTE FUNCTION mh_webhook_review_rerequest();

CREATE FUNCTION mh_webhook_pipeline_created() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','workflow_run','action',NEW.status,
 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'run',json_build_object('number',CAST(resource.number AS TEXT),'workflow',resource.workflow_path,'branch',resource.source_branch,'sha',resource.commit_sha,'state',resource.status,'conclusion',resource.conclusion))
 FROM pipeline_run resource
 JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
 LEFT JOIN "user" u ON u.id=NEW.requested_by_user_id
 WHERE resource.id=NEW.id
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_pipeline_created AFTER INSERT ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_webhook_pipeline_created();

CREATE FUNCTION mh_webhook_pipeline_state() RETURNS trigger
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
   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_pipeline_state AFTER UPDATE OF status,conclusion ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_webhook_pipeline_state();

CREATE FUNCTION mh_webhook_ref_ready() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state='ready' AND OLD.state<>'ready') IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','push',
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

CREATE TRIGGER webhook_ref_ready AFTER UPDATE OF state ON webhook_ref_intent
FOR EACH ROW EXECUTE FUNCTION mh_webhook_ref_ready();

CREATE FUNCTION mh_webhook_merge_push() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.kind='merged') IS TRUE THEN
    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
   SELECT r.id,'merge-push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',datetime('now'),'event','push','action','updated',
   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),
   'sender',json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key),
   'ref','refs/heads/' || m.target_branch,'before',v.target_sha,'after',m.merged_sha)
   FROM merge_request m JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=NEW.version
   JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=NEW.actor_id
   WHERE m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_merge_push AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_webhook_merge_push();

CREATE FUNCTION mh_webhook_discussion_anchor() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (OLD.anchor IS NULL AND NEW.anchor IS NOT NULL) IS TRUE THEN
    UPDATE webhook_event SET payload=json_set(payload,'$.activity.anchor',CAST(NEW.anchor AS json))
   WHERE event_key='mr:' || NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER webhook_discussion_anchor AFTER UPDATE OF anchor ON merge_discussion
FOR EACH ROW EXECUTE FUNCTION mh_webhook_discussion_anchor();

CREATE FUNCTION mh_mirror_ref_ready() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.state='ready' AND OLD.state='prepared') IS TRUE THEN
    UPDATE repository_mirror SET generation=generation+1,
   status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
   attempts=0,next_attempt_at=datetime('now'),last_error=''
   WHERE repository_id=NEW.repository_id AND active=1
   AND (branch IS NULL OR NEW.reference='refs/heads/' || branch);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER mirror_ref_ready AFTER UPDATE OF state ON mirror_ref_intent
FOR EACH ROW EXECUTE FUNCTION mh_mirror_ref_ready();

CREATE FUNCTION mh_mirror_merge_push() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.kind='merged') IS TRUE THEN
    UPDATE repository_mirror SET generation=generation+1,
   status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
   attempts=0,next_attempt_at=datetime('now'),last_error=''
   WHERE repository_id=(SELECT repository_id FROM merge_request WHERE id=NEW.merge_request_id) AND active=1
   AND (branch IS NULL OR branch=(SELECT target_branch FROM merge_request WHERE id=NEW.merge_request_id));
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER mirror_merge_push AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_mirror_merge_push();

CREATE FUNCTION mh_pipeline_cache_scope_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline cache scopes are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_cache_scope_immutable BEFORE UPDATE ON pipeline_cache_scope
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_cache_scope_immutable();

CREATE FUNCTION mh_merge_activity_notifications() RETURNS trigger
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
  UPDATE merge_review_request SET pending = 0
    WHERE merge_request_id = NEW.merge_request_id AND user_id = NEW.actor_id AND version = NEW.version
      AND NEW.kind IN ('approved', 'changes_requested');
  UPDATE merge_review_request SET version = NEW.version, pending = 1
    WHERE merge_request_id = NEW.merge_request_id AND NEW.kind IN ('updated', 'ready', 'reopen', 'retargeted');
  UPDATE merge_review_request SET pending = 1 WHERE merge_request_id = NEW.merge_request_id AND user_id = NEW.actor_id AND NEW.kind = 'withdrawn';
  RETURN NEW;
END;
$$;

CREATE TRIGGER merge_activity_notifications AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_merge_activity_notifications();

CREATE FUNCTION mh_pipeline_artifact_storage_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms)
  VALUES(COALESCE((SELECT location FROM pipeline_artifact_location WHERE artifact_id=OLD.id),'legacy-fs'),
    OLD.storage_key,'namespace',CAST(strftime('%s','now') AS BIGINT)*1000+600000) ON CONFLICT(location,key,kind) DO UPDATE SET not_before_ms=excluded.not_before_ms;
  RETURN OLD;
END;
$$;

CREATE TRIGGER pipeline_artifact_storage_delete BEFORE DELETE ON pipeline_artifact
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_artifact_storage_delete();

CREATE FUNCTION mh_release_asset_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO release_blob_garbage(location,storage_key,due_ms)
  VALUES(old.location,old.storage_key,floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint + 600000) ON CONFLICT DO NOTHING;
  RETURN OLD;
END;
$$;

CREATE TRIGGER release_asset_delete BEFORE DELETE ON release_asset
FOR EACH ROW EXECUTE FUNCTION mh_release_asset_delete();

CREATE FUNCTION mh_pipeline_display_title_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'pipeline display title is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_display_title_immutable BEFORE UPDATE OF display_title ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_display_title_immutable();

CREATE FUNCTION mh_repository_cleanup_name_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (EXISTS (
  SELECT 1 FROM repository_file_garbage g JOIN team t ON t.name_key=g.owner
  WHERE t.id=NEW.team_id AND g.name=NEW.name AND g.kind='git'
)) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'repository files are still being deleted; retry later';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER repository_cleanup_name_guard BEFORE INSERT ON repository
FOR EACH ROW EXECUTE FUNCTION mh_repository_cleanup_name_guard();

CREATE FUNCTION mh_attachment_storage_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO attachment_file_garbage(id) VALUES(OLD.id) ON CONFLICT DO NOTHING;
  RETURN OLD;
END;
$$;

CREATE TRIGGER attachment_storage_delete BEFORE DELETE ON attachment
FOR EACH ROW EXECUTE FUNCTION mh_attachment_storage_delete();

CREATE FUNCTION mh_pipeline_job_environment_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'job execution environments are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_job_environment_immutable BEFORE UPDATE ON pipeline_job_environment
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_job_environment_immutable();

CREATE FUNCTION mh_repository_transfer_name_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (EXISTS (
  SELECT 1 FROM repository_transfer
  WHERE target_team_id=NEW.team_id AND name=NEW.name
)) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'repository name is reserved by an unfinished transfer';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER repository_transfer_name_guard BEFORE INSERT ON repository
FOR EACH ROW EXECUTE FUNCTION mh_repository_transfer_name_guard();

CREATE FUNCTION mh_pipeline_job_runner_group_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'job runner groups are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_job_runner_group_immutable BEFORE UPDATE ON pipeline_job_runner_group
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_job_runner_group_immutable();

CREATE FUNCTION mh_pipeline_run_attempt_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'run identity is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_attempt_immutable BEFORE UPDATE OF public_run_id,run_attempt ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_attempt_immutable();

CREATE FUNCTION mh_pipeline_job_reuse_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'reused job identity is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_job_reuse_immutable BEFORE UPDATE ON pipeline_job_reuse
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_job_reuse_immutable();

CREATE FUNCTION mh_pipeline_workflow_event_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'workflow events are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_workflow_event_immutable BEFORE UPDATE OF repository_id,actor_id,source_key,event_name,branch,payload_json,depth ON pipeline_workflow_event
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_workflow_event_immutable();

CREATE FUNCTION mh_pipeline_workflow_commit_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (OLD.commit_sha IS NOT NULL) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'workflow event commits are immutable';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_workflow_commit_immutable BEFORE UPDATE OF commit_sha ON pipeline_workflow_event
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_workflow_commit_immutable();

CREATE FUNCTION mh_pipeline_run_workflow_event_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'workflow event origins are immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_workflow_event_immutable BEFORE UPDATE OF workflow_event_id ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_workflow_event_immutable();

CREATE FUNCTION mh_pipeline_completed_event() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.status='completed' AND OLD.status<>'completed') IS TRUE THEN
    INSERT INTO pipeline_workflow_event(repository_id,actor_id,source_key,event_name,branch,payload_json,depth)
    SELECT NEW.repository_id,NEW.requested_by_user_id,'completed:'||NEW.id,'workflow_run',r.default_branch,
      json_build_object('action','completed','repository',json_build_object('full_name',t.name_key||'/'||r.name),
        'ref','refs/heads/'||r.default_branch,
        'workflow_run',json_build_object('id',COALESCE(NEW.public_run_id,NEW.id),'run_attempt',NEW.run_attempt,
          'record_number',NEW.number,'name',NEW.workflow_name,'path',NEW.workflow_path,
          'conclusion',NEW.conclusion,'head_branch',NEW.source_branch,'head_sha',NEW.commit_sha,'status','completed')),
      COALESCE(e.depth,0)+1
    FROM repository r JOIN team t ON t.id=r.team_id
    LEFT JOIN pipeline_workflow_event e ON e.id=NEW.workflow_event_id
    WHERE r.id=NEW.repository_id AND COALESCE(e.depth,0)<3;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_completed_event AFTER UPDATE OF status ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_completed_event();

CREATE FUNCTION mh_pipeline_mr_lifecycle_event() RETURNS trigger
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
          'draft',CAST(CASE WHEN m.draft=1 THEN 'true' ELSE 'false' END AS json),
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

CREATE TRIGGER pipeline_mr_lifecycle_event AFTER INSERT ON merge_activity
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_mr_lifecycle_event();

CREATE FUNCTION mh_pipeline_job_definition_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable expanded job';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_job_definition_immutable BEFORE UPDATE ON pipeline_job_definition
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_job_definition_immutable();

CREATE FUNCTION mh_pipeline_matrix_expansion_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable matrix expansion';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_matrix_expansion_immutable BEFORE UPDATE ON pipeline_matrix_expansion
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_matrix_expansion_immutable();

CREATE FUNCTION mh_pipeline_run_reuse_source_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable reuse source';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_run_reuse_source_immutable BEFORE UPDATE ON pipeline_run_reuse_source
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_run_reuse_source_immutable();

CREATE FUNCTION mh_pipeline_call_expansion_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable reusable inputs';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_call_expansion_immutable BEFORE UPDATE OF job_id,inputs_json ON pipeline_call_expansion
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_call_expansion_immutable();

CREATE FUNCTION mh_pipeline_call_output_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable reusable outputs';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_call_output_immutable BEFORE UPDATE ON pipeline_call_output
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_call_output_immutable();

CREATE FUNCTION mh_pipeline_call_secret_hash_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable secret fingerprint';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_call_secret_hash_immutable BEFORE UPDATE ON pipeline_call_secret_hash
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_call_secret_hash_immutable();

CREATE FUNCTION mh_pipeline_deployment_snapshot_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable deployment snapshot';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_deployment_snapshot_immutable BEFORE UPDATE ON pipeline_run_deployment_snapshot
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_deployment_snapshot_immutable();

CREATE FUNCTION mh_pipeline_deployment_identity_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable deployment identity';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_deployment_identity_immutable BEFORE UPDATE OF job_id,environment_id,name,url,variables_json ON pipeline_job_deployment
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_deployment_identity_immutable();

CREATE FUNCTION mh_pipeline_deployment_review_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable deployment review';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_deployment_review_immutable BEFORE UPDATE OF job_id,environment_id,policy_version,decision,created_at ON pipeline_deployment_review
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_deployment_review_immutable();

CREATE FUNCTION mh_pipeline_deployment_cancelled() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.status='completed' AND NEW.conclusion='cancelled') IS TRUE THEN
    INSERT INTO pipeline_deployment_review(job_id,environment_id,policy_version,decision) SELECT job_id,environment_id,policy_version,'cancelled' FROM pipeline_job_deployment WHERE job_id=NEW.id AND state='pending';
   UPDATE pipeline_job_deployment SET state='cancelled' WHERE job_id=NEW.id AND state='pending';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_deployment_cancelled AFTER UPDATE OF status ON pipeline_job
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_deployment_cancelled();

CREATE FUNCTION mh_pipeline_container_requirement_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable container requirement';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_container_requirement_immutable BEFORE UPDATE OF requires_containers ON pipeline_job
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_container_requirement_immutable();

CREATE FUNCTION mh_pipeline_dependency_snapshot_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable dependency snapshot';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_dependency_snapshot_immutable BEFORE UPDATE ON pipeline_dependency_snapshot
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_dependency_snapshot_immutable();

CREATE FUNCTION mh_pipeline_check_identity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'immutable check identity';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_check_identity BEFORE UPDATE OF repository_id,run_id,attempt_id,writer_id,head_sha,name ON pipeline_check_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_check_identity();

CREATE FUNCTION mh_pipeline_workflow_run_number_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'workflow run number is immutable';
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_workflow_run_number_immutable BEFORE UPDATE OF workflow_run_number ON pipeline_run
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_workflow_run_number_immutable();

CREATE FUNCTION mh_pipeline_job_restore_saved_environment() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pipeline_job_environment (job_id, environment_json)
  SELECT NEW.id, environment_json FROM pipeline_run_saved_environment
  WHERE run_id=NEW.run_id AND job_key=NEW.job_key AND expanded_identity_json IS NULL;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_job_restore_saved_environment AFTER INSERT ON pipeline_job
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_job_restore_saved_environment();

CREATE FUNCTION mh_pipeline_expanded_job_restore_saved_environment() RETURNS trigger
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

CREATE TRIGGER pipeline_expanded_job_restore_saved_environment AFTER INSERT ON pipeline_job_definition
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_expanded_job_restore_saved_environment();

CREATE FUNCTION mh_pipeline_provider_environment_history_immutable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (OLD.current_environment_id IS NOT NULL) IS TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'historical execution environments are immutable';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_provider_environment_history_immutable BEFORE UPDATE ON pipeline_provider_environment
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_provider_environment_history_immutable();

CREATE FUNCTION mh_pipeline_provider_environment_history_owner() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.current_environment_id IS NOT NULL) IS TRUE THEN
    IF NOT EXISTS (SELECT 1 FROM pipeline_provider_environment current
      WHERE current.id=NEW.current_environment_id AND current.provider_id=NEW.provider_id
        AND current.current_environment_id IS NULL)
      THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'history requires a current environment in the same provider';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_provider_environment_history_owner BEFORE INSERT ON pipeline_provider_environment
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_provider_environment_history_owner();

CREATE FUNCTION mh_pipeline_provider_environment_limit() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.current_environment_id IS NULL) IS TRUE THEN
    IF (SELECT COUNT(*) FROM pipeline_provider_environment
      WHERE provider_id=NEW.provider_id AND current_environment_id IS NULL)>=8
      THEN
      RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'at most eight current environments';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER pipeline_provider_environment_limit BEFORE INSERT ON pipeline_provider_environment
FOR EACH ROW EXECUTE FUNCTION mh_pipeline_provider_environment_limit();
