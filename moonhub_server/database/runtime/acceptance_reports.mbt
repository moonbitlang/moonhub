///|
pub struct ExistingAcceptanceReport {
  step_id : String
  payload_hash : String
  summary_status : String
}

///|
fn decode_existing_acceptance(
  row : @pgclient.Row,
) -> ExistingAcceptanceReport raise {
  {
    step_id: row.get_name("step_id"),
    payload_hash: row.get_name("payload_hash"),
    summary_status: row.get_name("summary_status"),
  }
}

///|
pub async fn existing_acceptance_report(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
  suite : String,
) -> ExistingAcceptanceReport? {
  let sql =
    // language = SQL
    #|SELECT step_id, payload_hash, summary_status
    #|FROM pipeline_acceptance_report
    #|WHERE attempt_id = $1
    #|  AND suite = $2
  tx
  .query_opt(sql, params=[attempt_id.0, suite])
  .map(decode_existing_acceptance)
}

///|
pub struct AcceptanceAttemptUsage {
  count : Int64
  total_bytes : Int64
}

///|
pub async fn acceptance_attempt_usage(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> AcceptanceAttemptUsage {
  let sql =
    // language = SQL
    #|SELECT
    #|  COUNT(*)::bigint AS count,
    #|  COALESCE(SUM(octet_length(payload_json)), 0)::bigint AS total_bytes
    #|FROM pipeline_acceptance_report
    #|WHERE attempt_id = $1
  let row = tx.query_one(sql, params=[attempt_id.0])
  { count: row.get_name("count"), total_bytes: row.get_name("total_bytes"), }
}

///|
/// Return the subset of `artifact_ids` that belong to `repository_id` and
/// `attempt_id`, are finalized (`state = 'ready'`), `kind = 'artifact'`, and
/// have not expired at `now`.
pub async fn valid_attempt_evidence_artifacts(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  attempt_id : @ids.AttemptId,
  artifact_ids : Array[Int64],
  now : Int64,
) -> Array[Int64] {
  if artifact_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_artifact
    #|WHERE id = ANY($1::bigint[])
    #|  AND repository_id = $2
    #|  AND attempt_id = $3
    #|  AND kind = 'artifact'
    #|  AND state = 'ready'
    #|  AND expires_ms > $4
  tx
  .query_all(sql, params=[artifact_ids, repository_id.0, attempt_id.0, now])
  .map(row => row.get_name("id"))
}

///|
pub async fn insert_acceptance_report(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
  suite : String,
  step_id : String,
  candidate_sha : String,
  baseline_sha : String?,
  profile : String,
  summary_status : String,
  payload_hash : String,
  payload_json : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_acceptance_report (
    #|  attempt_id,
    #|  suite,
    #|  step_id,
    #|  candidate_sha,
    #|  baseline_sha,
    #|  profile,
    #|  summary_status,
    #|  payload_hash,
    #|  payload_json,
    #|  created_at
    #|)
    #|VALUES (
    #|  $1, $2, $3, $4, $5, $6, $7, $8, $9,
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    #|)
  tx.execute(sql, params=[
    attempt_id.0,
    suite,
    step_id,
    candidate_sha,
    baseline_sha,
    profile,
    summary_status,
    payload_hash,
    payload_json,
  ])
}

///|
pub struct RunAcceptanceReportRow {
  attempt_id : @ids.AttemptId
  reused_from_attempt_id : @ids.AttemptId?
  source_run_id : @ids.RunId
  job_id : @ids.JobId
  job_key : String
  job_name : String?
  job_status : String
  job_conclusion : String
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
fn decode_run_acceptance_row(
  row : @pgclient.Row,
) -> RunAcceptanceReportRow raise {
  {
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    reused_from_attempt_id: match
      (row.get_name("reused_from_attempt_id") : Int64?) {
      Some(id) => Some(@ids.Id::new(id))
      None => None
    },
    source_run_id: @ids.Id::new(row.get_name("source_run_id")),
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    job_name: row.get_name("job_name"),
    job_status: row.get_name("job_status"),
    job_conclusion: row.get_name("job_conclusion"),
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
/// List acceptance reports for a workflow run. When `attempt_id` is `None`,
/// returns reports from each job's latest attempt, plus reports from any
/// explicitly reused source job (marking `reused_from_attempt_id`). When
/// `attempt_id` is `Some`, queries that specific attempt belonging to `run_id`.
pub async fn run_acceptance_reports(
  client : @database.Database,
  run_id : @ids.RunId,
  attempt_id? : @ids.AttemptId,
) -> Array[RunAcceptanceReportRow] {
  match attempt_id {
    Some(target_attempt) => {
      let sql =
        // language = SQL
        #|SELECT
        #|  a.id AS attempt_id,
        #|  NULL::bigint AS reused_from_attempt_id,
        #|  r.id AS source_run_id,
        #|  j.id AS job_id,
        #|  j.job_key,
        #|  COALESCE(d.definition_json::jsonb ->> 'name', j.job_key) AS job_name,
        #|  j.status AS job_status,
        #|  COALESCE(j.conclusion, '') AS job_conclusion,
        #|  ar.step_id,
        #|  ar.suite,
        #|  ar.profile,
        #|  ar.candidate_sha,
        #|  ar.baseline_sha,
        #|  ar.summary_status,
        #|  ar.payload_json,
        #|  ar.created_at
        #|FROM pipeline_run r
        #|JOIN pipeline_job j ON j.run_id = r.id
        #|JOIN pipeline_job_attempt a ON a.job_id = j.id AND a.id = $2
        #|JOIN pipeline_acceptance_report ar ON ar.attempt_id = a.id
        #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
        #|WHERE r.id = $1
        #|ORDER BY ar.suite
      client
      .query_all(sql, params=[run_id.0, target_attempt.0])
      .map(decode_run_acceptance_row)
    }
    None => {
      let sql =
        // language = SQL
        #|SELECT
        #|  eff.effective_attempt_id AS attempt_id,
        #|  eff.reused_from_attempt_id,
        #|  eff.source_run_id,
        #|  j.id AS job_id,
        #|  j.job_key,
        #|  COALESCE(
        #|    prev_def.definition_json::jsonb ->> 'name',
        #|    cur_def.definition_json::jsonb ->> 'name',
        #|    j.job_key
        #|  ) AS job_name,
        #|  j.status AS job_status,
        #|  COALESCE(j.conclusion, '') AS job_conclusion,
        #|  ar.step_id,
        #|  ar.suite,
        #|  ar.profile,
        #|  ar.candidate_sha,
        #|  ar.baseline_sha,
        #|  ar.summary_status,
        #|  ar.payload_json,
        #|  ar.created_at
        #|FROM pipeline_job j
        #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
        #|LEFT JOIN pipeline_job src_job ON src_job.id = reuse.source_job_id
        #|LEFT JOIN pipeline_job_definition cur_def ON cur_def.job_id = j.id
        #|LEFT JOIN pipeline_job_definition prev_def ON prev_def.job_id = reuse.source_job_id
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
        #|    END AS reused_from_attempt_id,
        #|    CASE
        #|      WHEN reuse.source_job_id IS NOT NULL AND NOT EXISTS (
        #|        SELECT 1 FROM pipeline_job_attempt la WHERE la.job_id = j.id
        #|      ) THEN src_job.run_id
        #|      ELSE j.run_id
        #|    END AS source_run_id
        #|) eff
        #|JOIN pipeline_acceptance_report ar ON ar.attempt_id = eff.effective_attempt_id
        #|WHERE j.run_id = $1
        #|ORDER BY j.ordinal, j.id, ar.suite
      client.query_all(sql, params=[run_id.0]).map(decode_run_acceptance_row)
    }
  }
}

///|
pub struct AvailableEvidenceArtifact {
  id : Int64
  run_id : @ids.RunId
}

///|
/// Return the subset of `artifact_ids` currently available for download within
/// `repository_id` (`kind = 'artifact'`, `state = 'ready'`, `expires_ms > now`).
pub async fn available_evidence_artifacts(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  artifact_ids : Array[Int64],
  now : Int64,
) -> Array[AvailableEvidenceArtifact] {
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
    #|  AND expires_ms > $3
  client
  .query_all(sql, params=[artifact_ids, repository_id.0, now])
  .map(row => {
    id: row.get_name("id"),
    run_id: @ids.Id::new(row.get_name("run_id")),
  })
}
