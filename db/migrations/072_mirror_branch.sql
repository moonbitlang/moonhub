ALTER TABLE repository_mirror ADD COLUMN branch TEXT CHECK (branch IS NULL OR (branch <> '' AND force_push=0 AND prune=0));

DROP TRIGGER IF EXISTS mirror_ref_ready;
DROP TRIGGER IF EXISTS mirror_merge_push;

CREATE TRIGGER mirror_ref_ready AFTER UPDATE OF state ON mirror_ref_intent
WHEN NEW.state='ready' AND OLD.state='prepared' BEGIN
 UPDATE repository_mirror SET generation=generation+1,
 status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
 attempts=0,next_attempt_at=datetime('now'),last_error=''
 WHERE repository_id=NEW.repository_id AND active=1
   AND (branch IS NULL OR NEW.reference='refs/heads/' || branch);
END;

CREATE TRIGGER mirror_merge_push AFTER INSERT ON merge_activity
WHEN NEW.kind='merged' BEGIN
 UPDATE repository_mirror SET generation=generation+1,
 status=CASE WHEN status='syncing' THEN status ELSE 'pending' END,
 attempts=0,next_attempt_at=datetime('now'),last_error=''
 WHERE repository_id=(SELECT repository_id FROM merge_request WHERE id=NEW.merge_request_id) AND active=1
   AND (branch IS NULL OR branch=(SELECT target_branch FROM merge_request WHERE id=NEW.merge_request_id));
END;
