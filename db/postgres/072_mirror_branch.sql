ALTER TABLE repository_mirror ADD COLUMN branch TEXT CHECK (branch IS NULL OR (branch <> '' AND force_push=0 AND prune=0));

CREATE OR REPLACE FUNCTION mh_mirror_ref_ready() RETURNS trigger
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

CREATE OR REPLACE FUNCTION mh_mirror_merge_push() RETURNS trigger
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
