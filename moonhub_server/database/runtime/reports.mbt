///|
pub struct ReportRecord {
  revision : Int64
  payload_hash : String
  priv content_json : String
}

///|
fn decode_report_record(row : @pgclient.Row) -> ReportRecord raise {
  {
    revision: row.get_name("revision"),
    payload_hash: row.get_name("payload_hash"),
    content_json: row.get_name("content_json"),
  }
}

///|
pub async fn previous_report(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> ReportRecord? {
  let sql =
    // language = SQL
    #|SELECT revision, payload_hash,
    #|  content_json
    #|FROM pipeline_attempt_report
    #|WHERE attempt_id = $1
  tx.query_opt(sql, params=[id.0]).map(decode_report_record)
}

///|
pub async fn reported_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT step_id
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND step_id = $2
    #|  AND state <> 'pending'
  tx.query_opt(sql, params=[id.0, step_id]).map(_ => ())
}

///|
pub async fn report_size(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
  id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(octet_length(p.content_json)), 0) n
    #|FROM pipeline_attempt_report p
    #|JOIN pipeline_job_attempt a ON a.id = p.attempt_id
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|WHERE j.run_id = $1
    #|  AND p.attempt_id <> $2
  tx.query_one(sql, params=[run_id.0, id.0]).get_name("n")
}

///|
pub async fn save_report(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  revision : Int64,
  digest : String,
  content : @protocol.JobReport,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_attempt_report (attempt_id, revision, payload_hash, content_json)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (attempt_id) DO UPDATE
    #|SET
    #|  revision = excluded.revision,
    #|  payload_hash = excluded.payload_hash,
    #|  content_json = excluded.content_json
  tx.execute(sql, params=[
    id.0,
    revision,
    digest,
    ToJson::to_json(content).stringify(),
  ])
}

///|
pub async fn attempt_in_run(
  c : @database.Database,
  id : @ids.AttemptId,
  source_id : @ids.RunId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT a.id
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|WHERE a.id = $1
    #|  AND j.run_id = $2
  c.query_opt(sql, params=[id.0, source_id.0]).map(_ => ())
}

///|
pub fn ReportRecord::report(self : ReportRecord) -> @protocol.JobReport raise {
  @json.from_json(@json.parse(self.content_json))
}

///|
pub async fn attempt_report(
  c : @database.Database,
  id : @ids.AttemptId,
) -> @protocol.JobReport? {
  let sql =
    // language = SQL
    #|SELECT content_json
    #|FROM pipeline_attempt_report
    #|WHERE attempt_id = $1
  c
  .query_opt(sql, params=[id.0])
  .map(row => {
    @json.from_json(@json.parse((row.get_name("content_json") : String)))
  })
}

///|
pub struct RunReportRow {
  attempt_id : @ids.AttemptId
  reused_from_attempt_id : @ids.AttemptId?
  job_id : @ids.JobId
  job_key : String
  job_name : String?
  job_status : String
  job_conclusion : String
  content_json : String
}

///|
fn decode_run_report_row(row : @pgclient.Row) -> RunReportRow raise {
  {
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    reused_from_attempt_id: match
      (row.get_name("reused_from_attempt_id") : Int64?) {
      Some(id) => Some(@ids.Id::new(id))
      None => None
    },
    job_id: @ids.Id::new(row.get_name("job_id")),
    job_key: row.get_name("job_key"),
    job_name: row.get_name("job_name"),
    job_status: row.get_name("job_status"),
    job_conclusion: row.get_name("job_conclusion"),
    content_json: row.get_name("content_json"),
  }
}

///|
/// List persisted structured run reports (summaries + annotations) for all jobs
/// in a workflow run (including explicitly reused jobs on failed-only reruns)
/// or for one specific historical attempt within that run.
pub async fn run_reports(
  client : @database.Database,
  run_id : @ids.RunId,
  attempt_id? : @ids.AttemptId,
) -> Array[RunReportRow] {
  match attempt_id {
    Some(target_attempt) => {
      let sql =
        // language = SQL
        #|SELECT
        #|  a.id AS attempt_id,
        #|  NULL::bigint AS reused_from_attempt_id,
        #|  j.id AS job_id,
        #|  j.job_key,
        #|  COALESCE(d.definition_json::jsonb ->> 'name', j.job_key) AS job_name,
        #|  j.status AS job_status,
        #|  COALESCE(j.conclusion, '') AS job_conclusion,
        #|  rep.content_json
        #|FROM pipeline_run r
        #|JOIN pipeline_job j ON j.run_id = r.id
        #|JOIN pipeline_job_attempt a ON a.job_id = j.id AND a.id = $2
        #|JOIN pipeline_attempt_report rep ON rep.attempt_id = a.id
        #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
        #|WHERE r.id = $1
        #|ORDER BY j.ordinal, j.id
      client
      .query_all(sql, params=[run_id.0, target_attempt.0])
      .map(decode_run_report_row)
    }
    None => {
      let sql =
        // language = SQL
        #|SELECT
        #|  eff.effective_attempt_id AS attempt_id,
        #|  eff.reused_from_attempt_id,
        #|  j.id AS job_id,
        #|  j.job_key,
        #|  COALESCE(
        #|    prev_def.definition_json::jsonb ->> 'name',
        #|    cur_def.definition_json::jsonb ->> 'name',
        #|    j.job_key
        #|  ) AS job_name,
        #|  j.status AS job_status,
        #|  COALESCE(j.conclusion, '') AS job_conclusion,
        #|  rep.content_json
        #|FROM pipeline_job j
        #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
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
        #|    END AS reused_from_attempt_id
        #|) eff
        #|JOIN pipeline_attempt_report rep ON rep.attempt_id = eff.effective_attempt_id
        #|WHERE j.run_id = $1
        #|ORDER BY j.ordinal, j.id
      client.query_all(sql, params=[run_id.0]).map(decode_run_report_row)
    }
  }
}
