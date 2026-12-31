CREATE INDEX repository_ref_latest ON repository_ref_event(repository_id, reference, id DESC)
  WHERE state IN ('ready','processed');

-- Existing protections always require the current integration candidate.
ALTER TABLE branch_rule ADD COLUMN check_policy TEXT NOT NULL DEFAULT 'candidate'
  CHECK (check_policy IN ('candidate', 'strict', 'loose'));

-- Only migrate approvals whose original target context is unambiguous.
ALTER TABLE merge_execution_approval ADD COLUMN target_branch TEXT;
UPDATE merge_execution_approval a
SET target_branch = m.target_branch
FROM merge_request m
WHERE m.id = a.merge_request_id AND m.check_generation = a.generation
  AND m.head_sha = a.source_sha AND m.status = 'open' AND NOT m.draft
  AND EXISTS (SELECT 1 FROM merge_revision v WHERE v.merge_request_id = m.id
    AND v.version = m.range_activity_id AND v.source_sha = a.source_sha AND v.target_branch = m.target_branch)
  AND NOT EXISTS (SELECT 1 FROM merge_revision v WHERE v.merge_request_id = m.id
    AND v.source_sha = a.source_sha AND v.target_branch <> m.target_branch);

-- Git verified the raw tree, parents and legacy/public pins. Recheck every
-- coordinate against the current comparison before consuming that evidence.
DO $$
BEGIN
  IF EXISTS (
    SELECT FROM verified_candidate e LEFT JOIN merge_request m ON m.id=e.mr
    WHERE (m.repository_id=e.repository AND m.number=e.number AND m.range_activity_id=e.comparison
      AND m.check_generation=e.generation AND m.head_sha=e.head AND m.target_sha=e.target
      AND m.merge_base_sha=e.ancestor AND m.merge_tree_sha=e.tree AND m.target_branch=e.branch
      AND m.status='open' AND NOT m.draft AND m.comparison_state='current'
      AND m.comparison_requested=m.comparison_processed) IS NOT TRUE
  ) OR EXISTS (
    SELECT FROM merge_request m JOIN merge_check c ON c.merge_request_id=m.id AND c.version=m.range_activity_id
    JOIN pipeline_run p ON p.merge_check_id=c.id LEFT JOIN verified_candidate e ON e.mr=m.id
    WHERE m.status='open' AND NOT m.draft AND m.comparison_state='current'
      AND m.comparison_requested=m.comparison_processed AND p.commit_sha IS DISTINCT FROM e.candidate
  ) THEN
    RAISE EXCEPTION 'Invalid or incomplete PR candidate evidence';
  END IF;
END;
$$;
UPDATE merge_request m SET test_merge_sha=e.candidate FROM verified_candidate e WHERE m.id=e.mr;

CREATE TEMP TABLE pr_check_policy ON COMMIT DROP AS
SELECT c.id, c.disposition
FROM pr_inventory i CROSS JOIN LATERAL json_to_recordset(i.item->'ci') c(id bigint, disposition text);
ALTER TABLE pr_check_policy ADD PRIMARY KEY(id);

-- Freeze check inputs independently of the lifetime of a comparison.
DROP TRIGGER merge_check_context_immutable ON merge_check;
ALTER TABLE merge_check
  ADD COLUMN range_activity_id BIGINT,
  ADD COLUMN head_sha TEXT,
  ADD COLUMN target_sha TEXT,
  ADD COLUMN target_branch TEXT,
  ADD COLUMN merge_base_sha TEXT,
  ADD COLUMN candidate_sha TEXT,
  ADD COLUMN head_run_id BIGINT REFERENCES pipeline_run(id),
  ADD COLUMN active BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN requires_explicit_approval BOOLEAN NOT NULL DEFAULT FALSE,
  ADD CHECK (NOT requires_explicit_approval OR NOT active OR
             (state='awaiting_approval' AND run_number IS NULL AND requested_by_user_id IS NULL));
UPDATE merge_check c
SET range_activity_id = c.version,
    head_sha = v.source_sha,
    target_sha = v.target_sha,
    target_branch = v.target_branch,
    merge_base_sha = v.base_sha,
    candidate_sha = (
      SELECT p.commit_sha FROM pipeline_run p
      WHERE p.merge_check_id = c.id AND p.repository_id = m.repository_id
        AND p.number = c.run_number AND p.workflow_path = c.workflow_path
    ),
    active = FALSE
FROM merge_revision v JOIN merge_request m ON m.id = v.merge_request_id
WHERE v.merge_request_id = c.merge_request_id AND v.version = c.version;

-- A waiting row cannot inherit a pre-cutover push or execution grant.
-- Keep terminal and in-flight attempts bound to their original IDs.
UPDATE merge_check c SET active=TRUE,
  requires_explicit_approval=(policy.disposition='waiting'),
  requested_by_user_id=CASE WHEN policy.disposition <> 'waiting' THEN c.requested_by_user_id END
FROM pr_check_policy policy, merge_request m
WHERE policy.id=c.id AND c.merge_request_id=m.id AND (
  policy.disposition IN ('pending','waiting') OR
  (policy.disposition='verified' AND c.candidate_sha=m.test_merge_sha)
);
ALTER TABLE merge_check
  DROP COLUMN version,
  ALTER COLUMN range_activity_id SET NOT NULL,
  ALTER COLUMN head_sha SET NOT NULL,
  ALTER COLUMN target_sha SET NOT NULL,
  ALTER COLUMN target_branch SET NOT NULL,
  ALTER COLUMN merge_base_sha SET NOT NULL,
  ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;
-- Insert replacements before installing runtime bind/notification triggers.
-- Old run IDs remain attached exclusively to their inactive check.
ALTER TABLE merge_check DISABLE TRIGGER merge_check_waiting_notification;
INSERT INTO merge_check (merge_request_id, generation, workflow_path, automatic,
  range_activity_id, head_sha, target_sha, target_branch, merge_base_sha,
  state, requires_explicit_approval, last_error)
SELECT c.merge_request_id, c.generation, c.workflow_path, c.automatic,
       c.range_activity_id, c.head_sha, c.target_sha, c.target_branch, c.merge_base_sha,
       'awaiting_approval', TRUE,
       'The previous check result or execution permission could not be verified during upgrade. An owner or admin must approve checks again.'
FROM merge_check c JOIN pr_check_policy policy ON policy.id=c.id
WHERE policy.disposition='reapprove';
ALTER TABLE merge_check ENABLE TRIGGER merge_check_waiting_notification;

-- A pending job prevents explicit approval. Release the affected entries and
-- invalidate speculative groups on the same queue before workers can resume.
CREATE TEMP TABLE blocked_pr ON COMMIT DROP AS
SELECT DISTINCT m.id, m.repository_id, m.target_branch
FROM merge_request m JOIN merge_job j ON j.merge_request_id=m.id AND j.status='pending'
JOIN merge_check c ON c.merge_request_id=m.id AND c.active AND c.requires_explicit_approval
JOIN branch_required_check b ON b.repository_id=m.repository_id
  AND b.branch=m.target_branch AND b.workflow_path=c.workflow_path;
UPDATE merge_queue_group g SET state='obsolete'
FROM merge_queue_entry q JOIN merge_request m ON m.id=q.merge_request_id
WHERE g.entry_id=q.id AND q.active AND g.state IN ('pending','checking')
  AND EXISTS (SELECT FROM blocked_pr p JOIN merge_queue_entry e ON e.merge_request_id=p.id
    WHERE e.active AND p.repository_id=m.repository_id AND p.target_branch=m.target_branch
      AND (e.priority<q.priority OR (e.priority=q.priority AND e.id<=q.id)));
UPDATE merge_queue_entry SET active=FALSE WHERE active AND merge_request_id IN (SELECT id FROM blocked_pr);
UPDATE merge_job SET status='failed', last_error='Approve required checks again after upgrade.'
WHERE merge_request_id IN (SELECT id FROM blocked_pr);

CREATE UNIQUE INDEX merge_check_active_path
  ON merge_check(merge_request_id, generation, workflow_path) WHERE active;
CREATE INDEX merge_check_owned_pending ON merge_check(merge_request_id)
  WHERE head_run_id IS NULL AND state IN ('pending','awaiting_approval','queued','running','error');
CREATE INDEX merge_check_history ON merge_check(merge_request_id, range_activity_id, id DESC);
CREATE TRIGGER merge_check_context_immutable
BEFORE UPDATE OF merge_request_id, range_activity_id, head_sha, target_sha,
                 target_branch, merge_base_sha, generation, workflow_path ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_context_immutable();

CREATE FUNCTION mh_bind_merge_check() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  SELECT m.range_activity_id, m.head_sha, m.target_sha, m.target_branch, m.merge_base_sha,
    (SELECT c.candidate_sha FROM merge_check c
     WHERE c.merge_request_id=m.id AND c.active AND c.generation=m.check_generation
       AND c.head_sha=m.head_sha AND c.target_sha=m.target_sha AND c.target_branch=m.target_branch
       AND c.merge_base_sha=m.merge_base_sha AND c.candidate_sha=m.test_merge_sha LIMIT 1)
  INTO STRICT NEW.range_activity_id, NEW.head_sha, NEW.target_sha, NEW.target_branch, NEW.merge_base_sha, NEW.candidate_sha
  FROM merge_request m WHERE m.id = NEW.merge_request_id
    AND m.check_generation = NEW.generation;
  RETURN NEW;
END;
$$;
CREATE TRIGGER merge_check_bind BEFORE INSERT ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_bind_merge_check();

CREATE FUNCTION mh_merge_check_candidate_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (NEW.active AND NOT OLD.active)
     OR (OLD.head_run_id IS NOT NULL AND NEW.head_run_id IS DISTINCT FROM OLD.head_run_id)
     OR (NEW.head_run_id IS NOT NULL AND (NEW.run_number IS NOT NULL OR OLD.run_number IS NOT NULL))
     OR (OLD.candidate_sha IS NOT NULL AND OLD.candidate_sha IS DISTINCT FROM NEW.candidate_sha) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'obsolete or immutable merge check candidate';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER merge_check_candidate_guard BEFORE UPDATE OF candidate_sha, active, head_run_id, run_number ON merge_check
FOR EACH ROW EXECUTE FUNCTION mh_merge_check_candidate_guard();

-- Queue membership is owned by the current job. Allocate a new job identity on retry.
ALTER TABLE merge_job
  ADD COLUMN job_id BIGINT GENERATED BY DEFAULT AS IDENTITY UNIQUE,
  ADD COLUMN expected_head_sha TEXT,
  ADD COLUMN expected_target_branch TEXT,
  ADD COLUMN expected_edit_version BIGINT,
  ADD COLUMN expected_push_key TEXT,
  ADD COLUMN publication_target_sha TEXT,
  ADD COLUMN publication_order BIGINT;
UPDATE merge_job j SET expected_head_sha = v.source_sha, expected_target_branch = v.target_branch,
  expected_edit_version = m.edit_version,
  publication_target_sha = CASE WHEN j.result_sha IS NOT NULL THEN COALESCE(
    (SELECT q.batch_base_sha FROM merge_queue_entry q
     WHERE q.merge_request_id = j.merge_request_id AND q.batch_group_id IS NOT NULL
     ORDER BY q.id DESC LIMIT 1), v.target_sha) END
FROM merge_revision v JOIN merge_request m ON m.id = v.merge_request_id
WHERE v.merge_request_id = j.merge_request_id AND v.version = j.version;
ALTER TABLE merge_job DROP COLUMN version,
  ADD CONSTRAINT merge_job_has_intent CHECK (status NOT IN ('pending','running') OR
    (expected_head_sha IS NOT NULL AND expected_target_branch IS NOT NULL AND expected_edit_version IS NOT NULL));
CREATE FUNCTION mh_bind_merge_job() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  SELECT m.head_sha, m.target_branch, m.edit_version, p.source_key
  INTO STRICT NEW.expected_head_sha, NEW.expected_target_branch, NEW.expected_edit_version, NEW.expected_push_key
  FROM merge_request m LEFT JOIN repository_last_push p ON p.repository_id=m.repository_id
    AND p.branch=m.source_branch WHERE m.id = NEW.merge_request_id;
  RETURN NEW;
END;
$$;
CREATE TRIGGER merge_job_bind BEFORE INSERT ON merge_job
FOR EACH ROW EXECUTE FUNCTION mh_bind_merge_job();

CREATE FUNCTION mh_detach_merge_checks() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.head_sha IS NOT NULL AND NEW.check_generation = OLD.check_generation
     AND (NEW.head_sha IS DISTINCT FROM OLD.head_sha OR NEW.target_branch <> OLD.target_branch
       OR (NEW.comparison_state <> 'current' AND OLD.comparison_state = 'current')) THEN
    NEW.check_generation := OLD.check_generation + 1;
  END IF;
  IF NEW.head_sha IS DISTINCT FROM OLD.head_sha OR NEW.target_sha IS DISTINCT FROM OLD.target_sha
     OR NEW.target_branch <> OLD.target_branch OR NEW.comparison_state <> 'current'
     OR NEW.check_generation <> OLD.check_generation OR NEW.status <> 'open' OR NEW.draft THEN
    UPDATE merge_check SET active = FALSE WHERE merge_request_id = NEW.id AND active;
    NEW.test_merge_sha := NULL;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER merge_request_detach_checks BEFORE UPDATE OF head_sha, target_sha,
  target_branch, comparison_state, check_generation, status, draft ON merge_request
FOR EACH ROW EXECUTE FUNCTION mh_detach_merge_checks();

CREATE OR REPLACE FUNCTION mh_merge_check_waiting_notification() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.active AND NEW.state = 'awaiting_approval' THEN
    INSERT INTO collaboration_event(thread_id, event_key, kind, version)
      SELECT id, 'check:' || NEW.id || ':approval', 'checks_awaiting_approval', NEW.range_activity_id
      FROM collaboration_thread WHERE merge_request_id = NEW.merge_request_id ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;
CREATE OR REPLACE FUNCTION mh_merge_check_failure_notification() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.active AND NEW.state IN ('completed', 'error')
      AND (NEW.state <> OLD.state OR NEW.conclusion <> OLD.conclusion) AND NEW.conclusion <> 'success' THEN
    INSERT INTO collaboration_event(thread_id, event_key, kind, version)
      SELECT t.id, 'check:' || NEW.id || ':' || COALESCE(NEW.run_number, 0) || ':' || NEW.state || ':' || NEW.conclusion,
        'checks_failed', NEW.range_activity_id FROM collaboration_thread t JOIN merge_request m ON m.id = t.merge_request_id
      WHERE m.id = NEW.merge_request_id AND m.status = 'open' AND m.draft = FALSE
        AND m.check_generation = NEW.generation ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

-- Keep upgraded schemas aligned with the collaboration_access-based admission view.
CREATE OR REPLACE VIEW pipeline_deployment_admission AS
 SELECT d.job_id FROM pipeline_job_deployment d JOIN repository_deployment_environment e ON e.id=d.environment_id JOIN pipeline_job j ON j.id=d.job_id JOIN pipeline_current_run r ON r.id=j.run_id
 WHERE d.state='approved' AND d.policy_version=e.version AND e.repository_id=r.repository_id
 AND (jsonb_array_length(e.reviewers_json::jsonb)=0 OR EXISTS (
   SELECT 1 FROM pipeline_deployment_review v
   JOIN collaboration_access access ON access.repository_id=r.repository_id AND access.user_id=v.actor_id AND access.contributor
   WHERE v.job_id=d.job_id AND v.environment_id=e.id AND v.policy_version=e.version AND v.decision='approved'
     AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(e.reviewers_json::jsonb) reviewer WHERE reviewer.value=v.actor_id::text)
 ));

-- A loose rule can explicitly link an existing source push when the workflow
-- has no pull_request trigger. Only attempts of that same push are eligible.
CREATE VIEW merge_check_result AS
SELECT c.id, c.merge_request_id, c.generation, c.range_activity_id, c.head_sha, c.target_sha, c.merge_base_sha,
       c.target_branch, c.active, c.workflow_path, c.automatic, c.last_error, c.head_run_id,
       COALESCE(h.status, c.state) AS state,
       COALESCE(h.conclusion, c.conclusion) AS conclusion,
       COALESCE(h.number, c.run_number) AS run_number,
       COALESCE(h.commit_sha, c.candidate_sha) AS candidate_sha
FROM merge_check c
LEFT JOIN LATERAL (
  SELECT r.number, r.status, r.conclusion, r.commit_sha
  FROM pipeline_current_run r
  WHERE c.head_run_id IS NOT NULL AND COALESCE(r.public_run_id, r.id) = c.head_run_id
    AND r.workflow_path = c.workflow_path AND r.commit_sha = c.head_sha
    AND r.merge_check_id IS NULL AND r.merge_group_id IS NULL
  ORDER BY r.run_attempt DESC LIMIT 1
) h ON TRUE;

CREATE OR REPLACE FUNCTION mh_pipeline_run_merge_check_result() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.merge_check_id IS NOT NULL THEN
    UPDATE merge_check c SET state = NEW.status, conclusion = COALESCE(NEW.conclusion, '')
    FROM merge_request m
    WHERE c.id = NEW.merge_check_id AND c.run_number = NEW.number
      AND c.candidate_sha = NEW.commit_sha AND c.workflow_path = NEW.workflow_path
      AND m.id = c.merge_request_id AND m.repository_id = NEW.repository_id;
  END IF;
  RETURN NEW;
END;
$$;
