-- Executed once, while schema 87 writers and Git maintenance are stopped.
ALTER TABLE merge_request
  ADD COLUMN head_sha TEXT,
  ADD COLUMN target_sha TEXT,
  ADD COLUMN merge_base_sha TEXT,
  ADD COLUMN merge_tree_sha TEXT,
  ADD COLUMN test_merge_sha TEXT,
  ADD COLUMN block_reason TEXT NOT NULL DEFAULT '',
  ADD COLUMN range_activity_id BIGINT NOT NULL DEFAULT 0;

ALTER TABLE merge_activity
  ADD COLUMN push_key TEXT,
  ADD COLUMN push_deploy_key_id BIGINT,
  ADD COLUMN before_sha TEXT CHECK (before_sha ~ '^([0-9a-f]{40}|[0-9a-f]{64})$'),
  ADD COLUMN after_sha TEXT CHECK (after_sha ~ '^([0-9a-f]{40}|[0-9a-f]{64})$'),
  ADD CONSTRAINT merge_source_push CHECK (
    (push_key IS NOT NULL) = (kind IN ('source_push','force_push','source_deleted','source_restored'))
    AND (before_sha IS NOT NULL) = (kind IN ('source_push','force_push','source_deleted'))
    AND (after_sha IS NOT NULL) = (kind IN ('source_push','force_push','source_restored'))
    AND (push_key IS NULL OR (actor_id IS NULL) <> (push_deploy_key_id IS NULL))
  ),
  ADD COLUMN head_sha TEXT,
  ADD COLUMN target_sha TEXT,
  ADD COLUMN merge_base_sha TEXT,
  ADD COLUMN target_branch TEXT,
  ADD COLUMN merge_tree_sha TEXT,
  ADD COLUMN block_reason TEXT NOT NULL DEFAULT '';

-- Confirmed ref transactions can outnumber comparisons. These coordinates
-- are audit metadata only, never a readable range or an archive claim.
CREATE UNIQUE INDEX merge_source_push_once ON merge_activity(push_key, merge_request_id)
  WHERE push_key IS NOT NULL;

DO $$
DECLARE
  blocked_job BIGINT;
BEGIN
  -- A saved result is a publication intent. Only the schema 87 worker can
  -- reconcile it against the matching Git receipt while the old refs exist.
  SELECT j.merge_request_id INTO blocked_job
  FROM merge_job j JOIN merge_request m ON m.id = j.merge_request_id
  WHERE j.status = 'running' OR (j.status = 'pending' AND (
    j.result_sha IS NOT NULL OR m.status <> 'open' OR m.draft OR m.merged_sha IS NOT NULL
    OR m.current_version = 0 OR j.version <> m.current_version
    OR m.comparison_state <> 'current' OR m.comparison_requested <> m.comparison_processed
    OR EXISTS (SELECT FROM merge_queue_entry q WHERE q.merge_request_id = m.id
               AND q.active AND q.batch_group_id IS NOT NULL)
  ))
  ORDER BY j.merge_request_id LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'Reconcile merge job for merge_request_id % before upgrading to schema 88', blocked_job
      USING ERRCODE = '23514';
  END IF;
  IF EXISTS (
    SELECT FROM merge_request m LEFT JOIN merge_revision r
      ON r.merge_request_id=m.id AND r.version=m.current_version
    WHERE m.current_version <> 0 AND (r.id IS NULL OR r.target_branch <> m.target_branch)
  ) OR EXISTS (
    SELECT FROM merge_revision r WHERE r.target_branch='' OR r.version <= 0
      OR r.source_sha !~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
      OR r.target_sha !~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
      OR r.base_sha !~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
      OR (r.merge_tree <> '' AND r.merge_tree !~ '^([0-9a-f]{40}|[0-9a-f]{64})$')
  ) THEN
    RAISE EXCEPTION 'Unmapped or invalid historical comparison';
  END IF;
END;
$$;

UPDATE merge_request m SET head_sha=r.source_sha, target_sha=r.target_sha,
  merge_base_sha=r.base_sha, merge_tree_sha=NULLIF(r.merge_tree,''),
  block_reason=r.block_reason, range_activity_id=r.version
FROM merge_revision r WHERE r.merge_request_id=m.id AND r.version=m.current_version;

UPDATE merge_request SET comparison_requested=comparison_processed+1, comparison_poll_after=0
WHERE status='open' AND head_sha IS NULL;

CREATE INDEX merge_head_lookup ON merge_request(repository_id,head_sha);
CREATE INDEX merge_target_open ON merge_request(repository_id,target_branch) WHERE status='open';

-- Old numbers are only meaningful within the original PR. Never allocate
-- another entry after the import, including when an old PR is reopened.
CREATE TABLE merge_legacy_range (
  merge_request_id BIGINT REFERENCES merge_request(id) ON DELETE CASCADE,
  version BIGINT NOT NULL,
  source_sha TEXT NOT NULL,
  target_sha TEXT NOT NULL,
  target_branch TEXT NOT NULL,
  base_sha TEXT NOT NULL,
  merge_tree TEXT NOT NULL,
  block_reason TEXT NOT NULL,
  PRIMARY KEY (merge_request_id, version)
);
INSERT INTO merge_legacy_range
SELECT merge_request_id, version, source_sha, target_sha, target_branch, base_sha, merge_tree, block_reason
FROM merge_revision;
CREATE FUNCTION mh_seal_range() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='historical PR link mapping is sealed';
END;
$$;
CREATE TRIGGER seal_merge_ranges BEFORE INSERT OR UPDATE ON merge_legacy_range
FOR EACH STATEMENT EXECUTE FUNCTION mh_seal_range();

-- Newly allocated timeline IDs must not collide with links from the import.
DO $$
DECLARE
  next_id BIGINT := greatest(
    coalesce((SELECT max(id) FROM merge_activity),0),
    coalesce((SELECT max(version) FROM merge_legacy_range),0),
    coalesce(pg_sequence_last_value(pg_get_serial_sequence('merge_activity','id')::regclass),0)) + 1;
BEGIN
  EXECUTE format('ALTER TABLE merge_activity ALTER COLUMN id RESTART WITH %s', next_id);
END;
$$;

CREATE INDEX merge_legacy_head ON merge_legacy_range(merge_request_id,source_sha);
CREATE INDEX merge_activity_head ON merge_activity(merge_request_id,head_sha) WHERE head_sha IS NOT NULL;

-- A repository writer publishes one PR at a time. The journal must survive
-- rollback of the PR itself, including the transaction that creates it.
CREATE TABLE merge_ref_publication (
  repository_id BIGINT PRIMARY KEY REFERENCES repository(id) ON DELETE CASCADE,
  operation_id BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE,
  number BIGINT NOT NULL,
  before_refs JSONB NOT NULL,
  after_refs JSONB NOT NULL,
  committed BOOLEAN NOT NULL DEFAULT FALSE
);
