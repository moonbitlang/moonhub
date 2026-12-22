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
