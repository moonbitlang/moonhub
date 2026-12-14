ALTER TABLE branch_rule ADD COLUMN merge_queue INTEGER NOT NULL DEFAULT 0 CHECK(merge_queue IN (0, 1));
ALTER TABLE branch_rule ADD COLUMN queue_build_concurrency INTEGER NOT NULL DEFAULT 5 CHECK(queue_build_concurrency BETWEEN 1 AND 100);
ALTER TABLE branch_rule ADD COLUMN queue_timeout_minutes INTEGER NOT NULL DEFAULT 60 CHECK(queue_timeout_minutes BETWEEN 1 AND 1440);
ALTER TABLE branch_rule ADD COLUMN queue_merge_method TEXT NOT NULL DEFAULT 'merge' CHECK(queue_merge_method IN ('merge', 'squash', 'rebase'));
ALTER TABLE branch_rule ADD COLUMN queue_minimum_batch INTEGER NOT NULL DEFAULT 1 CHECK(queue_minimum_batch BETWEEN 1 AND 100);
ALTER TABLE branch_rule ADD COLUMN queue_maximum_batch INTEGER NOT NULL DEFAULT 1 CHECK(queue_maximum_batch BETWEEN 1 AND 100);
ALTER TABLE branch_rule ADD COLUMN queue_batch_wait_minutes INTEGER NOT NULL DEFAULT 5 CHECK(queue_batch_wait_minutes BETWEEN 1 AND 1440);
ALTER TABLE branch_rule ADD COLUMN queue_only_passing INTEGER NOT NULL DEFAULT 1 CHECK(queue_only_passing IN (0, 1));

CREATE TABLE merge_queue_entry (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  merge_request_id INTEGER NOT NULL REFERENCES merge_job(merge_request_id) ON DELETE CASCADE,
  active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0, 1)),
  priority INTEGER NOT NULL DEFAULT 0,
  poll_after BIGINT NOT NULL DEFAULT 0,
  batch_base_sha TEXT,
  batch_group_id BIGINT,
  batch_position BIGINT,
  batch_last INTEGER NOT NULL DEFAULT 0 CHECK(batch_last IN (0, 1))
);
CREATE UNIQUE INDEX merge_queue_entry_live ON merge_queue_entry(merge_request_id) WHERE active = 1;
CREATE INDEX merge_queue_entry_due ON merge_queue_entry(poll_after, id) WHERE active = 1;

CREATE TABLE merge_queue_group (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  entry_id INTEGER NOT NULL REFERENCES merge_queue_entry(id) ON DELETE CASCADE,
  base_sha TEXT NOT NULL,
  parent_sha TEXT NOT NULL,
  head_sha TEXT NOT NULL,
  head_ref TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN ('pending', 'checking', 'merged', 'failed', 'obsolete')),
  deadline BIGINT NOT NULL,
  retry_after BIGINT NOT NULL DEFAULT 0,
  last_error TEXT NOT NULL DEFAULT '',
  ready_since BIGINT,
  ref_cleaned INTEGER NOT NULL DEFAULT 0 CHECK(ref_cleaned IN (0, 1))
);
CREATE UNIQUE INDEX merge_queue_group_live ON merge_queue_group(entry_id) WHERE state IN ('pending', 'checking');
CREATE INDEX merge_queue_group_pending ON merge_queue_group(retry_after, id) WHERE state = 'pending';

ALTER TABLE pipeline_run ADD COLUMN merge_group_id INTEGER REFERENCES merge_queue_group(id) ON DELETE SET NULL;
CREATE UNIQUE INDEX pipeline_run_merge_group_unique ON pipeline_run(merge_group_id, workflow_path) WHERE merge_group_id IS NOT NULL;

CREATE INDEX merge_queue_group_cleanup ON merge_queue_group(id) WHERE ref_cleaned = 0 AND state IN ('merged', 'failed', 'obsolete');

DROP TRIGGER webhook_merge_push;
CREATE TRIGGER webhook_merge_push AFTER INSERT ON merge_activity WHEN NEW.kind='merged' BEGIN
 INSERT INTO webhook_event(repository_id,event_key,kind,payload)
 SELECT r.id,'merge-push:' || NEW.id,'push',json_object('schema_version',1,'occurred_at',datetime('now'),'event','push','action','updated',
 'repository',json_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),
 'sender',json_object('id',CAST(u.id AS TEXT),'username',u.name_key),
 'ref','refs/heads/' || m.target_branch,'before',COALESCE(q.batch_base_sha,v.target_sha),'after',m.merged_sha)
 FROM merge_request m JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=NEW.version
 JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=NEW.actor_id
 LEFT JOIN merge_queue_entry q ON q.id=(SELECT MAX(e.id) FROM merge_queue_entry e JOIN merge_queue_group g ON g.entry_id=e.id WHERE e.merge_request_id=m.id AND g.state='merged' AND g.head_sha=m.merged_sha)
 WHERE (q.id IS NULL OR q.batch_last=1) AND m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
END;
