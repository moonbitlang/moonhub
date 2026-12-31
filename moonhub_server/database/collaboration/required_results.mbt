///|
pub async fn required_results(
  tx : @database.DbReadSnapshot,
  repository : @domain.RepositoryId,
  branch : String,
) -> Array[@v1.RequiredCheck] {
  tx
  .query_all(select_branch_required_check_sql, params=[
    repository.0,
    branch,
    repository.0,
    branch,
  ])
  .map(decode_requirement)
}

///|
pub struct ResultEntry {
  job_id : @ids.JobId
  job_key : String
  name : String?
  name_pending : Bool
  status : String
  conclusion : String
  finished_at_ms : Int64?
}

///|
fn decode_resultentry(row : @pgclient.Row) -> ResultEntry raise {
  {
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    name: row.get_name("name"),
    name_pending: row.get_name("name_pending"),
    status: row.get_name("status"),
    conclusion: row.get_name("conclusion"),
    finished_at_ms: row.get_name("finished_at_ms"),
  }
}

///|
pub async fn jobs(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Array[ResultEntry] {
  let sql =
    // language = SQL
    #|SELECT
    #|  j.id AS job_id,
    #|  j.job_key,
    #|  definition.value ->> 'name' AS name,
    #|  j.status = 'waiting'
    #|  AND (
    #|    COALESCE(definition.value @? '$.**.scheduled_fields[*] ? (@[0] == "JobName")', FALSE)
    #|    OR (definition.value IS NULL AND strpos(j.job_key, '/') > 0)
    #|  ) AS name_pending,
    #|  j.status,
    #|  COALESCE(j.conclusion, '') AS conclusion,
    #|  COALESCE(
    #|    (
    #|      SELECT MAX(a.finished_at_ms)
    #|      FROM pipeline_job_attempt a
    #|      WHERE a.job_id = j.id
    #|    ),
    #|    r.finished_at_ms
    #|  ) AS finished_at_ms
    #|FROM pipeline_job j
    #|JOIN pipeline_current_run r ON r.id = j.run_id
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_definition previous ON previous.job_id = reuse.source_job_id
    #|CROSS JOIN LATERAL (
    #|  SELECT
    #|    COALESCE(
    #|      previous.definition_json,
    #|      d.definition_json,
    #|      (
    #|        SELECT value
    #|        FROM jsonb_array_elements_text(
    #|          CASE jsonb_typeof(r.definition_json::jsonb -> 'jobs')
    #|            WHEN 'array' THEN r.definition_json::jsonb -> 'jobs'
    #|            WHEN 'object' THEN jsonb_path_query_array(r.definition_json::jsonb -> 'jobs', '$.*')
    #|            ELSE '[]'::jsonb
    #|          END
    #|        )
    #|        WHERE value::jsonb ->> 'id' = j.job_key
    #|      )
    #|    )::jsonb AS value
    #|) definition
    #|WHERE j.run_id = $1
    #|ORDER BY j.ordinal, j.id
  client.query_all(sql, params=[run_id.0]).map(decode_resultentry)
}

///|
pub async fn check_runs(
  client : @database.Database,
  repository : @domain.RepositoryId,
  run_id : @ids.RunId,
  candidate : String,
) -> Array[ResultEntry] {
  let sql =
    // language = SQL
    #|SELECT
    #|  a.job_id,
    #|  '' AS job_key,
    #|  k.name,
    #|  FALSE AS name_pending, CASE
    #|    WHEN a.status = 'completed' AND a.conclusion IN ('cancelled', 'lost', 'timed_out') THEN a.conclusion
    #|    WHEN a.status <> 'completed' AND k.status = 'completed' THEN 'pending'
    #|    ELSE k.status
    #|  END AS status,
    #|  k.conclusion,
    #|  a.finished_at_ms
    #|FROM pipeline_check_run k
    #|JOIN pipeline_job_attempt a ON a.id = k.attempt_id
    #|WHERE k.repository_id = $1
    #|  AND k.run_id = $2
    #|  AND k.head_sha = $3
    #|  AND a.number = (
    #|    SELECT MAX(n.number)
    #|    FROM pipeline_job_attempt n
    #|    WHERE n.job_id = a.job_id
    #|  )
    #|ORDER BY k.id
  client
  .query_all(sql, params=[repository.0, run_id.0, candidate])
  .map(decode_resultentry)
}

///|
pub async fn named_results(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Array[@v1.RequiredCheck] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM branch_required_result
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|ORDER BY workflow_path, kind, name
  client
  .query_all(sql, params=[repository_id.0, target])
  .map(decode_requirement)
}

///|
pub async fn current_run(
  client : @database.Database,
  merge_id : Int64,
  path : String,
) -> Run? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.commit_sha, c.state, c.conclusion, NULL::bigint AS finished_at_ms
    #|FROM merge_check_result c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|LEFT JOIN pipeline_current_run r ON r.number = c.run_number AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha AND (
    #|    (r.merge_check_id = c.id AND c.candidate_sha = m.test_merge_sha)
    #|    OR (COALESCE(r.public_run_id, r.id) = c.head_run_id AND c.candidate_sha = m.head_sha)
    #|  )
    #|  AND r.repository_id = m.repository_id
    #|WHERE m.id = $1
    #|  AND c.active AND c.head_sha = m.head_sha AND c.target_sha = m.target_sha
    #|  AND c.target_branch = m.target_branch
    #|  AND c.generation = m.check_generation
    #|  AND c.workflow_path = $2
  client.query_opt(sql, params=[merge_id, path]).map(decode_run)
}

///|
pub async fn enabled(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT 1 AS enabled
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|  AND merge_queue = TRUE
  client.query_opt(sql, params=[repository_id.0, target]).map(_ => ())
}
