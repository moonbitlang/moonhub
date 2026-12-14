ALTER TABLE merge_queue_entry ADD FOREIGN KEY (merge_request_id) REFERENCES merge_job(merge_request_id) ON DELETE CASCADE;
ALTER TABLE merge_queue_group ADD FOREIGN KEY (entry_id) REFERENCES merge_queue_entry(id) ON DELETE CASCADE;
ALTER TABLE pipeline_run ADD FOREIGN KEY (merge_group_id) REFERENCES merge_queue_group(id) ON DELETE SET NULL;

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
 WHERE (q.id IS NULL OR q.batch_last=1) AND m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=1);
  END IF;
  RETURN NEW;
END;
$$;
