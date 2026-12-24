///|
pub async fn output_merge_number(
  tx : @database.DbTransaction,
  id : @ids.RunId,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT m.number
    #|FROM pipeline_current_run r
    #|LEFT JOIN merge_check c ON c.id = r.merge_check_id
    #|LEFT JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE r.id = $1
  tx.query_one(sql, params=[id.0]).get_name("number")
}

///|
pub struct JobNeed {
  job_key : String
  matrix_group : String
  priv outputs_json : String?
  conclusion : String?
}

///|
fn decode_job_need(row : @pgclient.Row) -> JobNeed raise {
  {
    job_key: row.get_name("job_key"),
    matrix_group: row.get_name("matrix_group"),
    outputs_json: row.get_name("outputs_json"),
    conclusion: row.get_name("conclusion"),
  }
}

///|
pub fn JobNeed::outputs(self : JobNeed) -> Map[String, String]? raise {
  self.outputs_json.map(s => @json.from_json(@json.parse(s)))
}

///|
pub async fn job_needs(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Array[JobNeed] {
  let sql =
    // language = SQL
    #|SELECT
    #|  j.job_key,
    #|  j.matrix_group,
    #|  j.conclusion,
    #|  COALESCE(o.outputs_json, call_output.outputs_json) AS outputs_json
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_output o ON o.job_id = COALESCE(reuse.source_job_id, j.id)
    #|LEFT JOIN pipeline_call_output call_output ON call_output.job_id = COALESCE(reuse.source_job_id, j.id)
    #|WHERE j.run_id = $1
    #|  AND j.status = 'completed'
    #|ORDER BY COALESCE(o.id, 0), j.ordinal
  tx.query_all(sql, params=[run_id.0]).map(decode_job_need)
}

///|
pub async fn output_secrets(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Array[SecretValue] {
  tx
  .query_all(select_pipeline_secret_delivery_sql, params=[id.0])
  .map(decode_secret_value)
}

///|
pub async fn insert_outputs(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
  id : @ids.AttemptId,
  outputs : Map[String, String],
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_output (job_id, attempt_id, outputs_json)
    #|VALUES ($1, $2, $3)
  tx.execute(sql, params=[job_id.0, id.0, ToJson::to_json(outputs).stringify()])
}

///|
pub async fn output_bytes(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(octet_length(COALESCE(o.outputs_json, c.outputs_json))), 0) AS bytes
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_output o ON o.job_id = COALESCE(reuse.source_job_id, j.id)
    #|LEFT JOIN pipeline_call_output c ON c.job_id = COALESCE(reuse.source_job_id, j.id)
    #|WHERE j.run_id = $1
  tx.query_one(sql, params=[run_id.0]).get_name("bytes")
}
