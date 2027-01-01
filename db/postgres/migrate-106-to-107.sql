-- Schema 107: Fork repositories, cross-repository fork MRs, and untrusted fork PR check execution (#113).

ALTER TABLE repository
  ADD COLUMN fork_source_repository_id BIGINT REFERENCES repository(id) ON DELETE SET NULL,
  ADD COLUMN fork_pr_check_policy TEXT NOT NULL DEFAULT 'disabled'
    CHECK (fork_pr_check_policy IN ('disabled', 'approval_required', 'untrusted'));

CREATE INDEX repository_fork_source_idx
  ON repository (fork_source_repository_id)
  WHERE fork_source_repository_id IS NOT NULL;

ALTER TABLE merge_request
  ADD COLUMN source_repository_id BIGINT REFERENCES repository(id) ON DELETE SET NULL;

DO $$
DECLARE
  cname TEXT;
BEGIN
  SELECT conname INTO cname
  FROM pg_constraint
  WHERE conrelid = 'merge_request'::regclass
    AND contype = 'c'
    AND pg_get_constraintdef(oid) LIKE '%source_branch <> target_branch%';
  IF cname IS NOT NULL THEN
    EXECUTE format('ALTER TABLE merge_request DROP CONSTRAINT %I', cname);
  END IF;
END $$;

ALTER TABLE merge_request
  ADD CONSTRAINT merge_request_source_target_check
  CHECK (source_repository_id IS NOT NULL OR source_branch <> target_branch);

DROP INDEX IF EXISTS merge_request_open_branches;
CREATE UNIQUE INDEX merge_request_open_branches
  ON merge_request (repository_id, COALESCE(source_repository_id, repository_id), source_branch, target_branch)
  WHERE status = 'open';

CREATE INDEX merge_request_source_repository_idx
  ON merge_request (source_repository_id)
  WHERE source_repository_id IS NOT NULL;

ALTER TABLE pipeline_run
  ADD COLUMN untrusted_fork BOOLEAN NOT NULL DEFAULT FALSE;
