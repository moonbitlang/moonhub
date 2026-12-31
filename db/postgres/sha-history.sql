ALTER TABLE merge_review_request DROP COLUMN version;
ALTER TABLE merge_request DROP COLUMN current_version;
DROP TABLE merge_revision;

-- An event records a change in the reviewed range. A target advance alone
-- updates the live row and leaves this history untouched.
CREATE VIEW merge_range_history AS
SELECT id AS merge_request_id, range_activity_id AS version, head_sha AS source_sha,
       target_sha, target_branch, merge_base_sha AS base_sha, coalesce(merge_tree_sha,'') AS merge_tree,
       block_reason, 0 AS priority
FROM merge_request WHERE head_sha IS NOT NULL
UNION ALL
SELECT merge_request_id, id, head_sha, target_sha, target_branch, merge_base_sha,
       coalesce(merge_tree_sha,''),block_reason,1
FROM merge_activity WHERE kind IN ('opened','updated','retargeted') AND head_sha IS NOT NULL
UNION ALL
SELECT merge_request_id, version, source_sha, target_sha, target_branch, base_sha, merge_tree, block_reason,2
FROM merge_legacy_range
UNION ALL
SELECT merge_request_id, range_activity_id, head_sha, target_sha, target_branch, merge_base_sha,
       '', '',3 FROM merge_check;

CREATE OR REPLACE FUNCTION mh_merge_activity_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  -- A receipt must not subscribe the pusher or duplicate the comparison event.
  IF NEW.push_key IS NOT NULL THEN RETURN NEW; END IF;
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
    WHERE merge_request_id = NEW.merge_request_id AND user_id = NEW.actor_id
      AND NEW.kind IN ('approved', 'changes_requested');
  UPDATE merge_review_request SET pending = TRUE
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
      COALESCE(m.merged_sha,m.head_sha),
      json_build_object('action',CASE NEW.kind WHEN 'ready' THEN 'ready_for_review' WHEN 'close' THEN 'closed' WHEN 'merged' THEN 'closed' ELSE 'edited' END,
        'number',m.number,'ref',CASE WHEN m.status='merged' THEN 'refs/heads/'||m.target_branch ELSE 'refs/pull/'||m.number||'/merge' END,
        'repository',json_build_object('full_name',t.name_key||'/'||r.name),
        'pull_request',json_build_object('id',m.id,'number',m.number,'title',m.title,'body',m.description,
          'draft',CAST(CASE WHEN m.draft=TRUE THEN 'true' ELSE 'false' END AS json),
          'merged',CAST(CASE WHEN m.status='merged' THEN 'true' ELSE 'false' END AS json),
          'state',CASE WHEN m.status='open' THEN 'open' ELSE 'closed' END,
          'head',json_build_object('sha',m.head_sha,'ref',m.source_branch,'repo',json_build_object('full_name',t.name_key||'/'||r.name)),
          'base',json_build_object('sha',m.target_sha,'ref',m.target_branch,'repo',json_build_object('full_name',t.name_key||'/'||r.name))))
    FROM merge_request m
    JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id WHERE m.id=NEW.merge_request_id AND m.head_sha IS NOT NULL;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_merge_review_request_notifications() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO notification_subscription(thread_id, user_id)
    SELECT t.id, NEW.user_id FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
      AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.user_id)
    UNION SELECT t.id, NEW.requested_by FROM collaboration_thread t WHERE t.merge_request_id = NEW.merge_request_id
      AND NOT EXISTS (SELECT 1 FROM notification_subscription s WHERE s.thread_id = t.id AND s.user_id = NEW.requested_by) ON CONFLICT DO NOTHING;
  INSERT INTO collaboration_event(thread_id, event_key, actor_id, kind, version, recipient_id)
    SELECT id, 'review-request:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,
      NEW.requested_by, 'review_requested', (SELECT range_activity_id FROM merge_request WHERE id=NEW.merge_request_id), NEW.user_id
    FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION mh_merge_review_rerequest_notifications() RETURNS trigger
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
        NEW.requested_by, 'review_requested', (SELECT range_activity_id FROM merge_request WHERE id=NEW.merge_request_id), NEW.user_id
      FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id;
  END IF;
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
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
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
 AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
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
 WHERE (q.id IS NULL OR q.batch_last=TRUE) AND m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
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
   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
  END IF;
  RETURN NEW;
END;
$$;

ALTER TABLE merge_discussion ADD COLUMN display_anchor TEXT CHECK (display_anchor IS NULL OR display_anchor IS JSON);
CREATE VIEW merge_discussion_position AS
SELECT id, merge_request_id, anchor FROM merge_discussion WHERE anchor IS NOT NULL
UNION ALL
SELECT id, merge_request_id, display_anchor FROM merge_discussion WHERE display_anchor IS NOT NULL;

-- Keep online commit lookups in sync with readable owners in the audit view.
CREATE INDEX merge_request_target_sha ON merge_request(repository_id,target_sha);
CREATE INDEX merge_request_merge_base_sha ON merge_request(repository_id,merge_base_sha);
CREATE INDEX merge_activity_readable ON merge_activity
  USING gin ((ARRAY[head_sha,target_sha,merge_base_sha]))
  WHERE kind IN ('opened','updated','retargeted') AND head_sha IS NOT NULL;
CREATE INDEX merge_legacy_range_readable ON merge_legacy_range
  USING gin ((ARRAY[source_sha,target_sha,base_sha]));
CREATE INDEX merge_review_readable ON merge_review
  USING gin ((ARRAY[commit_sha,merge_base_sha]));
CREATE INDEX merge_check_readable ON merge_check
  USING gin ((ARRAY[head_sha,target_sha,merge_base_sha]));
CREATE INDEX merge_discussion_readable ON merge_discussion
  USING gin ((ARRAY[anchor::jsonb->>'base_sha',anchor::jsonb->>'head_sha',anchor::jsonb->>'commit_sha']))
  WHERE anchor IS NOT NULL;

-- Derive ownership directly from retained domain records. Removing a consumer
-- releases only its claim, never another PR's reference to the same object.
-- Candidate commits and runs belong to CI. A pin alone grants no content access.
CREATE VIEW merge_archive_consumer AS
SELECT m.repository_id, m.id AS merge_request_id, c.purpose, c.owner_id,
       c.sha, c.object_type, c.readable
FROM merge_request m JOIN LATERAL (
  SELECT CASE h.priority WHEN 1 THEN 'activity' ELSE 'legacy' END AS purpose,
         h.version AS owner_id, v.sha, v.object_type, v.object_type='commit' AS readable
  FROM merge_range_history h
  CROSS JOIN LATERAL (VALUES (h.source_sha,'commit'), (h.base_sha,'commit'),
    (h.target_sha,'commit'), (h.merge_tree,'tree')) v(sha,object_type)
  WHERE h.merge_request_id=m.id AND h.priority IN (1,2)
  UNION ALL
  SELECT 'review', r.id, v.sha, 'commit', TRUE FROM merge_review r
  CROSS JOIN LATERAL (VALUES (r.commit_sha),(r.merge_base_sha)) v(sha)
  WHERE r.merge_request_id=m.id
  UNION ALL
  SELECT 'discussion', d.id, v.sha, 'commit', TRUE FROM merge_discussion d
  CROSS JOIN LATERAL (VALUES (d.anchor::jsonb->>'base_sha'),
    (d.anchor::jsonb->>'head_sha'),(d.anchor::jsonb->>'commit_sha')) v(sha)
  WHERE d.merge_request_id=m.id AND d.anchor IS NOT NULL
  UNION ALL
  SELECT 'check', k.id, v.sha, 'commit', v.readable FROM merge_check k
  CROSS JOIN LATERAL (VALUES (k.head_sha,TRUE),(k.target_sha,TRUE),
    (k.merge_base_sha,TRUE),(k.candidate_sha,FALSE)) v(sha,readable)
  WHERE k.merge_request_id=m.id
  UNION ALL
  SELECT 'run', p.id, p.commit_sha, 'commit', FALSE FROM merge_check k
  JOIN pipeline_run p ON p.merge_check_id=k.id AND p.repository_id=m.repository_id
  WHERE k.merge_request_id=m.id
) c ON c.sha IS NOT NULL AND c.sha<>'';

-- A new token on enqueue AND on lease acquisition fences interrupted workers,
-- including a return to the very same pair of commits.
CREATE SEQUENCE merge_discussion_remap_token;
CREATE TABLE merge_discussion_remap (
  merge_request_id BIGINT PRIMARY KEY REFERENCES merge_request(id) ON DELETE CASCADE,
  base_sha TEXT NOT NULL,
  head_sha TEXT NOT NULL,
  token BIGINT NOT NULL DEFAULT nextval('merge_discussion_remap_token'),
  failures INTEGER NOT NULL DEFAULT 0,
  due_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  lease_until TIMESTAMPTZ
);
CREATE INDEX merge_remap_due ON merge_discussion_remap(due_at, merge_request_id);
CREATE INDEX merge_discussion_display ON merge_discussion(merge_request_id)
  WHERE display_anchor IS NOT NULL;
CREATE INDEX merge_discussion_original ON merge_discussion(merge_request_id, id DESC)
  WHERE anchor IS NOT NULL AND anchor::jsonb->>'commit_sha' = '';

CREATE FUNCTION mh_schedule_discussion_remap() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.merge_base_sha, NEW.head_sha) IS DISTINCT FROM (OLD.merge_base_sha, OLD.head_sha) THEN
    UPDATE merge_discussion SET display_anchor=NULL
      WHERE merge_request_id=NEW.id AND display_anchor IS NOT NULL;
    DELETE FROM merge_discussion_remap WHERE merge_request_id=NEW.id;
    IF NEW.head_sha IS NOT NULL THEN
      INSERT INTO merge_discussion_remap(merge_request_id,base_sha,head_sha)
      SELECT NEW.id,NEW.merge_base_sha,NEW.head_sha WHERE EXISTS (
        SELECT FROM merge_discussion WHERE merge_request_id=NEW.id
          AND anchor IS NOT NULL AND anchor::jsonb->>'commit_sha' = ''
      );
    END IF;
  ELSIF (NEW.status,NEW.target_branch) IS DISTINCT FROM (OLD.status,OLD.target_branch) THEN
    UPDATE merge_discussion_remap SET token=DEFAULT, lease_until=NULL, due_at=DEFAULT
      WHERE merge_request_id=NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER merge_schedule_discussion_remap
AFTER UPDATE OF merge_base_sha,head_sha,status,target_branch ON merge_request
FOR EACH ROW EXECUTE FUNCTION mh_schedule_discussion_remap();
