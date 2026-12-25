-- Count every merged event before filtering by actor or SHA.
WITH evidence AS (
  SELECT merge_request_id, max(actor_id) AS actor_id, max(body) AS sha
  FROM merge_activity
  WHERE kind = 'merged'
  GROUP BY merge_request_id
  HAVING count(*) = 1
), attributed AS (
  UPDATE merge_request m
  SET merged_by_user_id = e.actor_id
  FROM evidence e JOIN "user" u ON u.id = e.actor_id
  WHERE m.id = e.merge_request_id AND m.status = 'merged'
    AND m.merged_by_user_id IS NULL
    AND m.merged_sha ~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
    AND e.sha = m.merged_sha
    AND NOT EXISTS (
      SELECT 1 FROM merge_job j
      WHERE j.merge_request_id = m.id AND j.status = 'succeeded'
        AND (j.actor_id <> e.actor_id OR
             (j.result_sha IS NOT NULL AND j.result_sha <> m.merged_sha))
    )
  RETURNING m.id
)
SELECT count(*) AS attributed,
       (SELECT count(*) FROM merge_request WHERE status = 'merged') - count(*) AS unknown
FROM attributed;
