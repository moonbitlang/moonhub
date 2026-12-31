///|
pub struct StackNodeRow {
  id : Int64
  number : Int64
  title : String
  source_branch : String
  target_branch : String
  draft : Bool
  job_status : String
  approvals : Int64
  requested_changes : Int64
  checks : String
  in_queue : Bool
}

///|
fn decode_stack_node_row(row : @pgclient.Row) -> StackNodeRow raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    title: row.get_name("title"),
    source_branch: row.get_name("source_branch"),
    target_branch: row.get_name("target_branch"),
    draft: row.get_name("draft"),
    job_status: row.get_name("job_status"),
    approvals: row.get_name("approvals"),
    requested_changes: row.get_name("requested_changes"),
    checks: row.get_name("checks"),
    in_queue: row.get_name("in_queue"),
  }
}

///|
pub async fn stack_component_open_merges(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  merge_id : Int64,
) -> Array[StackNodeRow] {
  let sql =
    // language = SQL
    #|WITH RECURSIVE walk(id, source_branch, target_branch, depth, path) AS (
    #|  SELECT m.id, m.source_branch, m.target_branch, 0, ARRAY[m.id]
    #|  FROM merge_request m
    #|  WHERE m.repository_id = $1
    #|    AND m.id = $2
    #|    AND m.status = 'open'
    #|  UNION ALL
    #|  SELECT n.id, n.source_branch, n.target_branch, w.depth + 1, w.path || n.id
    #|  FROM walk w
    #|  JOIN merge_request n
    #|    ON n.repository_id = $1
    #|   AND n.status = 'open'
    #|   AND (
    #|     n.source_branch = w.target_branch
    #|     OR n.target_branch = w.source_branch
    #|     OR n.source_branch = w.source_branch
    #|   )
    #|  WHERE w.depth < 18
    #|    AND NOT (n.id = ANY(w.path))
    #|),
    #|nodes AS (
    #|  SELECT DISTINCT id
    #|  FROM walk
    #|  ORDER BY id
    #|  LIMIT 65
    #|)
    #|SELECT
    #|  m.id,
    #|  m.number,
    #|  m.title,
    #|  m.source_branch,
    #|  m.target_branch,
    #|  m.draft,
    #|  COALESCE(j.status, '') AS job_status,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_effective_review v
    #|    WHERE v.repository_id = m.repository_id
    #|      AND v.merge_request_id = m.id
    #|      AND v.decision = 'approved'
    #|  ) AS approvals,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_effective_review v
    #|    WHERE v.repository_id = m.repository_id
    #|      AND v.merge_request_id = m.id
    #|      AND v.decision = 'changes_requested'
    #|  ) AS requested_changes,
    #|  COALESCE(results.checks, '') AS checks,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM merge_queue_entry q
    #|    WHERE q.merge_request_id = m.id
    #|      AND q.active = TRUE
    #|  ) AS in_queue
    #|FROM nodes
    #|JOIN merge_request m ON m.id = nodes.id
    #|LEFT JOIN merge_job j ON j.merge_request_id = m.id
    #|LEFT JOIN (
    #|  SELECT c.merge_request_id, CASE
    #|    WHEN bool_or(c.state = 'error' OR c.conclusion IN ('failure','timed_out','lost','cancelled')) THEN 'failure'
    #|    WHEN bool_or(c.state <> 'completed') THEN 'pending'
    #|    ELSE 'success'
    #|  END AS checks
    #|  FROM merge_check_result c
    #|  JOIN merge_request live ON live.id = c.merge_request_id
    #|  JOIN nodes n ON n.id = live.id
    #|  WHERE live.repository_id = $1
    $|    AND \{live_merge_check_coords_sql("c", "live")}
    #|    AND (c.candidate_sha IS NULL OR c.candidate_sha =
    #|         CASE WHEN c.head_run_id IS NULL THEN live.test_merge_sha ELSE live.head_sha END)
    #|  GROUP BY c.merge_request_id
    #|) results ON results.merge_request_id = m.id
    #|ORDER BY m.number ASC
  client
  .query_all(sql, params=[repository_id.0, merge_id])
  .map(decode_stack_node_row)
}

///|
pub struct StackEdgeRow {
  id : Int64
  number : Int64
  source_branch : String
  target_branch : String
  queued_or_merging : Bool
}

///|
fn decode_stack_edge_row(row : @pgclient.Row) -> StackEdgeRow raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    source_branch: row.get_name("source_branch"),
    target_branch: row.get_name("target_branch"),
    queued_or_merging: row.get_name("queued_or_merging"),
  }
}

///|
pub async fn stack_edges_from_branches_tx(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source_branch : String,
  target_branch : String,
) -> Array[StackEdgeRow] {
  let sql =
    // language = SQL
    #|WITH RECURSIVE walk(id, source_branch, target_branch, depth, path) AS (
    #|  SELECT m.id, m.source_branch, m.target_branch, 1, ARRAY[m.id]
    #|  FROM merge_request m
    #|  WHERE m.repository_id = $1
    #|    AND m.status = 'open'
    #|    AND (
    #|      m.target_branch = $2
    #|      OR m.source_branch = $2
    #|      OR m.source_branch = $3
    #|    )
    #|  UNION ALL
    #|  SELECT n.id, n.source_branch, n.target_branch, w.depth + 1, w.path || n.id
    #|  FROM walk w
    #|  JOIN merge_request n
    #|    ON n.repository_id = $1
    #|   AND n.status = 'open'
    #|   AND (
    #|     n.target_branch = w.source_branch
    #|     OR n.source_branch = w.target_branch
    #|     OR n.source_branch = w.source_branch
    #|   )
    #|  WHERE w.depth < 18
    #|    AND NOT (n.id = ANY(w.path))
    #|),
    #|nodes AS (
    #|  SELECT DISTINCT id
    #|  FROM walk
    #|  ORDER BY id
    #|  LIMIT 65
    #|)
    #|SELECT
    #|  m.id,
    #|  m.number,
    #|  m.source_branch,
    #|  m.target_branch,
    #|  (
    #|    EXISTS (
    #|      SELECT 1
    #|      FROM merge_job j
    #|      WHERE j.merge_request_id = m.id
    #|        AND j.status IN ('pending', 'running')
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_queue_entry q
    #|      WHERE q.merge_request_id = m.id
    #|        AND q.active = TRUE
    #|    )
    #|  ) AS queued_or_merging
    #|FROM nodes
    #|JOIN merge_request m ON m.id = nodes.id
    #|ORDER BY m.number ASC
  tx
  .query_all(sql, params=[repository_id.0, source_branch, target_branch])
  .map(decode_stack_edge_row)
}

///|
pub async fn auto_retarget(
  tx : @database.DbTransaction,
  target : String,
  range_activity_id : Int64,
  merge_id : Int64,
  expected : @ids.MergeEditVersion,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  target_branch = $1,
    #|  range_activity_id = $2,
    #|  edit_version = edit_version + 1,
    #|  check_generation = check_generation + 1,
    #|  checks_poll_after = 0,
    #|  comparison_requested = GREATEST(comparison_requested, comparison_processed + 1),
    #|  comparison_poll_after = 0,
    #|  test_merge_sha = NULL,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
    #|  AND edit_version = $4
    #|  AND status = 'open'
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM merge_job
    #|    WHERE merge_request_id = $3
    #|      AND status IN ('pending', 'running')
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM merge_queue_entry
    #|    WHERE merge_request_id = $3
    #|      AND active = TRUE
    #|  )
  tx.execute(sql, params=[target, range_activity_id, merge_id, expected.0])
}
