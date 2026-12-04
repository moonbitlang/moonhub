ALTER TABLE merge_request ADD COLUMN comparison_requested INTEGER NOT NULL DEFAULT 0;
ALTER TABLE merge_request ADD COLUMN comparison_processed INTEGER NOT NULL DEFAULT 0;
ALTER TABLE merge_request ADD COLUMN comparison_state TEXT NOT NULL DEFAULT 'current'
  CHECK (comparison_state IN ('current', 'branches_unavailable', 'comparison_unavailable'));
ALTER TABLE merge_request ADD COLUMN comparison_poll_after INTEGER NOT NULL DEFAULT 0;
UPDATE merge_request SET comparison_requested = 1 WHERE status = 'open';

CREATE INDEX merge_request_comparison_queue
  ON merge_request(comparison_poll_after, repository_id, id) WHERE status = 'open';
CREATE INDEX merge_request_comparison_source
  ON merge_request(repository_id, source_branch) WHERE status = 'open';
CREATE INDEX merge_request_comparison_target
  ON merge_request(repository_id, target_branch) WHERE status = 'open';

CREATE TABLE merge_comparison_ref_intent (
  repository_id INTEGER NOT NULL REFERENCES repository(id) ON DELETE CASCADE,
  source_key TEXT NOT NULL,
  reference TEXT NOT NULL,
  old_sha TEXT NOT NULL,
  new_sha TEXT NOT NULL,
  PRIMARY KEY (repository_id, source_key, reference, old_sha, new_sha)
) WITHOUT ROWID;

-- Each MR has one temporary source/target pair. Record ownership before writing
-- either ref so a later worker can remove them even after a process exit.
CREATE TABLE merge_comparison_work (
  merge_request_id INTEGER PRIMARY KEY REFERENCES merge_request(id) ON DELETE CASCADE,
  repository_id INTEGER NOT NULL REFERENCES repository(id) ON DELETE CASCADE
);
CREATE INDEX merge_comparison_work_repository ON merge_comparison_work(repository_id);
