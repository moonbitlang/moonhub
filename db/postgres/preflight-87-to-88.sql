-- psql -XqAt -v ON_ERROR_STOP=1 -f preflight-87-to-88.sql > inventory.jsonl
-- Stream one JSON object per line in a single read-only snapshot.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
WITH unmapped AS (
    SELECT link.mr, link.v FROM (
      SELECT id, current_version FROM merge_request WHERE current_version <> 0
      UNION ALL SELECT merge_request_id, version FROM merge_review
      UNION ALL SELECT merge_request_id, version FROM merge_review_request
      UNION ALL SELECT merge_request_id, version FROM merge_job
      UNION ALL SELECT merge_request_id, version FROM merge_check
      UNION ALL SELECT merge_request_id, version FROM merge_discussion WHERE version <> 0
      UNION ALL SELECT merge_request_id, version FROM merge_activity WHERE version <> 0
    ) AS link(mr, v)
    LEFT JOIN merge_revision r ON (r.merge_request_id, r.version) = (link.mr, link.v)
    WHERE r.id IS NULL
), unlinked AS (
    SELECT c.id, m.id AS mr FROM merge_check c
    JOIN merge_request m ON m.id = c.merge_request_id
    WHERE EXISTS (SELECT FROM pipeline_run x WHERE x.merge_check_id=c.id
                  AND (x.repository_id<>m.repository_id OR x.workflow_path<>c.workflow_path))
       OR c.run_number IS NOT NULL AND NOT EXISTS (
      SELECT FROM pipeline_run p
      WHERE p.repository_id = m.repository_id AND p.number = c.run_number
        AND p.merge_check_id = c.id AND p.workflow_path = c.workflow_path
    )
)
SELECT json_build_object(
  'schema', (SELECT version FROM moonhub_schema),
  'site', json_build_object('database', current_database(), 'schema', current_schema(),
      'marker', 'moonhub_schema'::regclass::oid::bigint),
  'repositories', (SELECT count(*) FROM repository),
  'requests', (SELECT count(*) FROM merge_request),
  'revisions', (SELECT count(*) FROM merge_revision),
  'reviews', (SELECT count(*) FROM merge_review),
  'grants', (SELECT count(*) FROM merge_execution_approval),
  'checks', (SELECT count(*) FROM merge_check),
  'discussions', (SELECT count(*) FROM merge_discussion),
  'active_queue', (SELECT count(*) FROM merge_queue_entry WHERE active),
  'running_jobs', (SELECT count(*) FROM merge_job WHERE status = 'running'),
  'legacy_run_refs', (SELECT count(*) FROM pipeline_run WHERE source_ref LIKE 'refs/moonhub/mr/%'),
  'pending_jobs', (SELECT count(*) FROM merge_job WHERE status = 'pending'),
  'unmapped', (SELECT count(*) FROM unmapped),
  'unlinked_runs', (SELECT count(*) FROM unlinked),
  'blockers', (SELECT jsonb_agg(to_jsonb(issue)) FROM (
    SELECT t.name_key || '/' || repo.name || '.git' AS path, repo.id AS repository,
           bad.reason, bad.mr, bad.record
    FROM (
      SELECT 'unmapped comparison' AS reason, mr, v AS record FROM unmapped
      UNION ALL SELECT 'unlinked check', mr, id FROM unlinked
      UNION ALL SELECT 'running merge', merge_request_id, version FROM merge_job WHERE status='running'
    ) bad JOIN merge_request m ON m.id=bad.mr
    JOIN repository repo ON repo.id=m.repository_id JOIN team t ON t.id=repo.team_id
    UNION ALL
    SELECT t.name_key || '/' || repo.name || '.git', repo.id, 'legacy run ref', NULL, p.id
    FROM pipeline_run p JOIN repository repo ON repo.id=p.repository_id JOIN team t ON t.id=repo.team_id
    WHERE p.source_ref LIKE 'refs/moonhub/mr/%'
    LIMIT 20
  ) issue),
  'largest_tables', (
    SELECT json_object_agg(relname, bytes) FROM (
      SELECT relname, pg_total_relation_size(relid) AS bytes
      FROM pg_stat_user_tables WHERE schemaname = current_schema()
      ORDER BY bytes DESC LIMIT 10
    ) sizes
  )
);
-- BEGIN FROZEN INVENTORY
-- SchemaInit executes this same SELECT again before changing any PR tables.
-- Classify published results using the live definition format and the entire
-- attempt family. An older success must never mask a newer failure.
WITH checks AS (
  SELECT c.*, p.id AS run_id, p.commit_sha, p.run_attempt, p.definition_version,
    p.status AS run_status, p.conclusion AS run_conclusion,
    CASE
      WHEN c.version <> m.current_version OR c.generation <> m.check_generation
        OR m.status <> 'open' OR m.draft OR m.comparison_state <> 'current'
        OR m.comparison_requested <> m.comparison_processed THEN 'history'
      WHEN c.state = 'awaiting_approval' AND c.run_number IS NULL THEN 'waiting'
      WHEN NOT EXISTS (
        SELECT FROM merge_execution_approval a JOIN "user" u ON u.id = a.user_id
        LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = repo.team_id
        WHERE a.merge_request_id = m.id AND a.generation = c.generation
          AND a.user_id = c.requested_by_user_id AND a.source_sha = v.source_sha
          AND u.status = 'active' AND (u.is_site_admin OR tm.role IN ('owner','admin'))
          AND NOT EXISTS (SELECT FROM merge_revision prev WHERE prev.merge_request_id = m.id
              AND prev.source_sha = a.source_sha AND prev.target_branch <> m.target_branch)
      ) THEN 'reapprove'
      WHEN c.run_number IS NULL AND c.state = 'pending'
        AND NOT EXISTS (SELECT FROM pipeline_run x WHERE x.merge_check_id = c.id) THEN 'pending'
      WHEN p.id IS NOT NULL AND p.status = c.state AND coalesce(p.conclusion, '') = c.conclusion
        AND p.source_branch = m.source_branch AND p.merge_group_id IS NULL
        AND p.run_attempt = (SELECT count(*) FROM pipeline_run x WHERE x.merge_check_id = c.id)
        AND EXISTS (SELECT FROM pipeline_run first_run
          WHERE first_run.id = coalesce(p.public_run_id,p.id) AND first_run.run_attempt = 1
            AND first_run.public_run_id IS NULL AND first_run.merge_check_id = c.id)
        AND NOT EXISTS (
          SELECT FROM pipeline_run x
          WHERE (x.merge_check_id = c.id OR coalesce(x.public_run_id,x.id) = coalesce(p.public_run_id,p.id))
            AND (x.merge_check_id IS DISTINCT FROM c.id OR x.workflow_path <> c.workflow_path
              OR x.repository_id <> m.repository_id OR x.commit_sha <> p.commit_sha
              OR coalesce(x.public_run_id,x.id) <> coalesce(p.public_run_id,p.id)
              OR x.run_attempt > p.run_attempt OR (x.id <> p.id AND x.status <> 'completed'))
        ) THEN 'verified'
      ELSE 'reapprove'
    END AS disposition
  FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id
  JOIN repository repo ON repo.id = m.repository_id
  JOIN merge_revision v ON v.merge_request_id = m.id AND v.version = c.version
  LEFT JOIN pipeline_current_run p ON p.repository_id = m.repository_id
    AND p.number = c.run_number AND p.merge_check_id = c.id AND p.workflow_path = c.workflow_path
)
SELECT json_build_object(
  'generation', m.check_generation,
  'ci', coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.id) FROM checks c
                  WHERE c.merge_request_id=m.id AND c.version=r.version), '[]'::jsonb),
  'repository', repo.id, 'owner', t.name_key, 'name', repo.name, 'ready', repo.ready,
  'job_status', job.status, 'job_kind', job.source_kind,
  'transfer', transfer.target_team_id,
  'request_count', (SELECT count(*) FROM merge_request pr WHERE pr.repository_id = repo.id),
  'revision_count', count(r.id) OVER (PARTITION BY repo.id),
  'mr', m.id, 'number', m.number, 'status', m.status, 'target', m.target_branch,
  'current', m.current_version, 'available', m.comparison_state = 'current'
    AND m.comparison_requested = m.comparison_processed,
  'job_version', j.version, 'draft', m.draft,
  'publishing_batch', EXISTS (
    SELECT FROM merge_queue_entry q WHERE q.merge_request_id = m.id
    AND q.active AND q.batch_group_id IS NOT NULL
  ),
  'linked_candidates', (
    -- Every attempt owns its commit, even after the check clears run_number.
    SELECT json_agg(DISTINCT p.commit_sha)
    FROM merge_check c JOIN pipeline_run p ON p.merge_check_id = c.id
      AND p.repository_id = m.repository_id
    WHERE c.merge_request_id = m.id AND c.version = r.version
  ),
  'job', j.status, 'result', j.result_sha, 'merged', m.merged_sha,
  'version', r.version, 'branch', r.target_branch, 'head', r.source_sha,
  'base', r.target_sha, 'ancestor', r.base_sha, 'tree', r.merge_tree
) AS item
FROM repository repo JOIN team t ON t.id = repo.team_id
LEFT JOIN repository_job job ON job.repository_id = repo.id
LEFT JOIN repository_transfer transfer ON transfer.repository_id = repo.id
LEFT JOIN merge_request m ON m.repository_id = repo.id
LEFT JOIN merge_job j ON j.merge_request_id = m.id
LEFT JOIN merge_revision r ON r.merge_request_id = m.id
ORDER BY repo.id, m.id, r.version;
-- END FROZEN INVENTORY
COMMIT;
