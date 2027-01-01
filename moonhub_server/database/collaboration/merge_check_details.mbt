///|
pub struct Details {
  workflow_path : String
  state : String
  commit_sha : String?
  run_id : @ids.RunId?
  conclusion : String
  workflow_name : String?
  linked_run_number : @ids.RunNumber?
  last_error : String
  automatic : Bool
}

///|
fn decode_details(row : @pgclient.Row) -> Details raise {
  {
    workflow_path: row.get_name("workflow_path"),
    state: row.get_name("state"),
    commit_sha: row.get_name("commit_sha"),
    run_id: match (row.get_name("run_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    conclusion: row.get_name("conclusion"),
    workflow_name: row.get_name("workflow_name"),
    linked_run_number: match (row.get_name("linked_run_number") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    last_error: row.get_name("last_error"),
    automatic: row.get_name("automatic"),
  }
}

///|
pub async fn details(
  client : @database.Database,
  merge_id : Int64,
  head : String,
  tip : String,
  target : String,
  base : String,
  use_rules : Bool,
) -> Array[Details] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, $6::boolean AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT c.*, r.id AS run_id, r.number AS linked_run_number, r.workflow_name,
    #|  COALESCE(c.candidate_sha,r.commit_sha) AS commit_sha
    #|FROM selected s JOIN merge_check_result c ON c.id=s.id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|LEFT JOIN pipeline_current_run r ON (r.merge_check_id = c.id OR COALESCE(r.public_run_id,r.id) = c.head_run_id)
    #|  AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha
    #|  AND r.repository_id = m.repository_id
    #|ORDER BY c.workflow_path
  client
  .query_all(sql, params=[merge_id, head, tip, target, base, use_rules])
  .map(decode_details)
}

///|
pub async fn merge_check_history(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  merge_id : Int64,
) -> Array[(String, String, Int64)] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT r.commit_sha, r.workflow_path, r.number
    #|FROM merge_check c
    #|JOIN pipeline_run r ON r.repository_id = $1 AND r.workflow_path = c.workflow_path
    #|  AND (r.merge_check_id = c.id OR COALESCE(r.public_run_id, r.id) = c.head_run_id)
    #|WHERE c.merge_request_id = $2
    #|ORDER BY r.number DESC
    #|LIMIT 30
  client
  .query_all(sql, params=[repository_id.0, merge_id])
  .map(row => {
    (
      row.get_name("commit_sha"),
      row.get_name("workflow_path"),
      row.get_name("number"),
    )
  })
}

///|
pub struct CheckReportRow {
  workflow_path : String
  workflow_name : String?
  run_number : @ids.RunNumber
  job_id : @ids.JobId
  job_key : String
  job_name : String?
  job_status : String
  job_conclusion : String
  content_json : String
}

///|
fn decode_check_report_row(row : @pgclient.Row) -> CheckReportRow raise {
  {
    workflow_path: row.get_name("workflow_path"),
    workflow_name: row.get_name("workflow_name"),
    run_number: @ids.Id::new(row.get_name("run_number")),
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    job_name: row.get_name("job_name"),
    job_status: row.get_name("job_status"),
    job_conclusion: row.get_name("job_conclusion"),
    content_json: row.get_name("content_json"),
  }
}

///|
/// Load persisted job attempt reports attached to the merge checks for one MR
/// comparison revision in a single query.
pub async fn check_reports(
  client : @database.Database,
  merge_id : Int64,
  head : String,
  tip : String,
  target : String,
  base : String,
  use_rules : Bool,
) -> Array[CheckReportRow] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, $6::boolean AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT
    #|  c.workflow_path,
    #|  r.workflow_name,
    #|  r.number AS run_number,
    #|  j.id AS job_id,
    #|  j.job_key,
    #|  definition.value ->> 'name' AS job_name,
    #|  j.status AS job_status,
    #|  COALESCE(j.conclusion, '') AS job_conclusion,
    #|  rep.content_json
    #|FROM selected s
    #|JOIN merge_check_result c ON c.id = s.id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN pipeline_current_run r ON (r.merge_check_id = c.id OR COALESCE(r.public_run_id, r.id) = c.head_run_id)
    #|  AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha
    #|  AND r.repository_id = m.repository_id
    #|JOIN pipeline_job j ON j.run_id = r.id
    #|JOIN pipeline_job_attempt a ON a.id = (
    #|  SELECT latest.id
    #|  FROM pipeline_job_attempt latest
    #|  WHERE latest.job_id = j.id
    #|  ORDER BY latest.number DESC
    #|  LIMIT 1
    #|)
    #|JOIN pipeline_attempt_report rep ON rep.attempt_id = a.id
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
    #|ORDER BY c.workflow_path, j.ordinal, j.id
  client
  .query_all(sql, params=[merge_id, head, tip, target, base, use_rules])
  .map(decode_check_report_row)
}

///|
pub struct CheckAcceptanceRow {
  workflow_path : String
  workflow_name : String?
  run_number : @ids.RunNumber
  job_id : @ids.JobId
  job_key : String
  job_name : String?
  job_status : String
  job_conclusion : String
  attempt_id : @ids.AttemptId
  reused_from_attempt_id : @ids.AttemptId?
  step_id : String
  suite : String
  profile : String
  candidate_sha : String
  baseline_sha : String?
  summary_status : String
  payload_json : String
  created_at : String
}

///|
fn decode_check_acceptance_row(row : @pgclient.Row) -> CheckAcceptanceRow raise {
  {
    workflow_path: row.get_name("workflow_path"),
    workflow_name: row.get_name("workflow_name"),
    run_number: @ids.Id::new(row.get_name("run_number")),
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    job_name: row.get_name("job_name"),
    job_status: row.get_name("job_status"),
    job_conclusion: row.get_name("job_conclusion"),
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    reused_from_attempt_id: match
      (row.get_name("reused_from_attempt_id") : Int64?) {
      Some(id) => Some(@ids.Id::new(id))
      None => None
    },
    step_id: row.get_name("step_id"),
    suite: row.get_name("suite"),
    profile: row.get_name("profile"),
    candidate_sha: row.get_name("candidate_sha"),
    baseline_sha: row.get_name("baseline_sha"),
    summary_status: row.get_name("summary_status"),
    payload_json: row.get_name("payload_json"),
    created_at: row.get_name("created_at"),
  }
}

///|
/// Load structured acceptance reports attached to the current merge-check runs
/// for one MR comparison revision (respecting check_generation, candidate_sha,
/// and explicit job reuse on failed-only reruns).
pub async fn check_acceptance_reports(
  client : @database.Database,
  merge_id : Int64,
  head : String,
  tip : String,
  target : String,
  base : String,
  use_rules : Bool,
) -> Array[CheckAcceptanceRow] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, $6::boolean AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT
    #|  c.workflow_path,
    #|  r.workflow_name,
    #|  r.number AS run_number,
    #|  j.id AS job_id,
    #|  j.job_key,
    #|  COALESCE(
    #|    previous.definition_json::jsonb ->> 'name',
    #|    d.definition_json::jsonb ->> 'name',
    #|    j.job_key
    #|  ) AS job_name,
    #|  j.status AS job_status,
    #|  COALESCE(j.conclusion, '') AS job_conclusion,
    #|  eff.effective_attempt_id AS attempt_id,
    #|  eff.reused_from_attempt_id,
    #|  ar.step_id,
    #|  ar.suite,
    #|  ar.profile,
    #|  ar.candidate_sha,
    #|  ar.baseline_sha,
    #|  ar.summary_status,
    #|  ar.payload_json,
    #|  ar.created_at
    #|FROM selected s
    #|JOIN merge_check_result c ON c.id = s.id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN pipeline_current_run r ON (r.merge_check_id = c.id OR COALESCE(r.public_run_id, r.id) = c.head_run_id)
    #|  AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha
    #|  AND r.repository_id = m.repository_id
    #|JOIN pipeline_job j ON j.run_id = r.id
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_definition previous ON previous.job_id = reuse.source_job_id
    #|CROSS JOIN LATERAL (
    #|  SELECT
    #|    COALESCE(
    #|      (
    #|        SELECT la.id
    #|        FROM pipeline_job_attempt la
    #|        WHERE la.job_id = j.id
    #|        ORDER BY la.number DESC
    #|        LIMIT 1
    #|      ),
    #|      (
    #|        SELECT sa.id
    #|        FROM pipeline_job_attempt sa
    #|        WHERE sa.job_id = reuse.source_job_id
    #|        ORDER BY sa.number DESC
    #|        LIMIT 1
    #|      )
    #|    ) AS effective_attempt_id,
    #|    CASE
    #|      WHEN reuse.source_job_id IS NOT NULL AND NOT EXISTS (
    #|        SELECT 1 FROM pipeline_job_attempt la WHERE la.job_id = j.id
    #|      ) THEN (
    #|        SELECT sa.id
    #|        FROM pipeline_job_attempt sa
    #|        WHERE sa.job_id = reuse.source_job_id
    #|        ORDER BY sa.number DESC
    #|        LIMIT 1
    #|      )
    #|      ELSE NULL
    #|    END AS reused_from_attempt_id
    #|) eff
    #|JOIN pipeline_acceptance_report ar ON ar.attempt_id = eff.effective_attempt_id
    #|  AND ar.candidate_sha = c.candidate_sha
    #|ORDER BY c.workflow_path, j.ordinal, j.id, ar.suite
  client
  .query_all(sql, params=[merge_id, head, tip, target, base, use_rules])
  .map(decode_check_acceptance_row)
}

///|
/// Return live downloadable artifact run IDs for evidence items within one repository.
pub async fn available_evidence_runs(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  artifact_ids : Array[Int64],
) -> Array[(Int64, Int64)] {
  if artifact_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT id, run_id
    #|FROM pipeline_artifact
    #|WHERE id = ANY($1::bigint[])
    #|  AND repository_id = $2
    #|  AND kind = 'artifact'
    #|  AND state = 'ready'
    #|  AND expires_ms > floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint
  client
  .query_all(sql, params=[artifact_ids, repository_id.0])
  .map(row => (row.get_name("id"), row.get_name("run_id")))
}

///|
pub struct CheckDeploymentLinkRow {
  environment : String
  url : String
  state : String
  job_id : @ids.JobId
  job_key : String
  run_number : @ids.RunNumber
  candidate_sha : String
}

///|
/// Load generic candidate-bound deployment URLs recorded on the current
/// merge-check runs for one MR comparison revision (RFC 0002 Interface 3).
pub async fn check_deployment_links(
  client : @database.Database,
  merge_id : Int64,
  head : String,
  tip : String,
  target : String,
  base : String,
  use_rules : Bool,
) -> Array[CheckDeploymentLinkRow] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, $6::boolean AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT
    #|  dep.name AS environment,
    #|  dep.url,
    #|  dep.state,
    #|  j.id AS job_id,
    #|  j.job_key,
    #|  r.number AS run_number,
    #|  c.candidate_sha
    #|FROM selected s
    #|JOIN merge_check_result c ON c.id = s.id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN pipeline_current_run r ON (r.merge_check_id = c.id OR COALESCE(r.public_run_id, r.id) = c.head_run_id)
    #|  AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha
    #|  AND r.repository_id = m.repository_id
    #|JOIN pipeline_job j ON j.run_id = r.id
    #|JOIN pipeline_job_deployment dep ON dep.job_id = j.id
    #|WHERE dep.url <> ''
    #|ORDER BY dep.name, j.ordinal, j.id
  client
  .query_all(sql, params=[merge_id, head, tip, target, base, use_rules])
  .map(row => {
    environment: row.get_name("environment"),
    url: row.get_name("url"),
    state: row.get_name("state"),
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    run_number: @ids.Id::new(row.get_name("run_number")),
    candidate_sha: row.get_name("candidate_sha"),
  })
}
