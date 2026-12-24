///|
pub async fn saved_job(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> @workflow.Job? {
  let sql =
    // language = SQL
    #|SELECT definition_json
    #|FROM pipeline_job_definition
    #|WHERE job_id = $1
  tx
  .query_opt(sql, params=[job_id.0])
  .map(row => {
    @json.from_json(@json.parse((row.get_name("definition_json") : String)))
  })
}

///|
pub async fn saved_matrix(
  tx : @database.DbTransaction,
  run_id : RunId,
  key : String,
) -> Json? {
  let sql =
    // language = SQL
    #|SELECT e.matrix_json
    #|FROM pipeline_run_reuse_source r
    #|JOIN pipeline_job previous ON previous.run_id = r.source_run_id
    #|JOIN pipeline_matrix_expansion e ON e.job_id = previous.id
    #|WHERE r.run_id = $1
    #|  AND previous.job_key = $2
  tx
  .query_opt(sql, params=[run_id.0, key])
  .map(row => @json.parse((row.get_name("matrix_json") : String)))
}

///|
pub async fn insert_matrix(
  tx : @database.DbTransaction,
  job_id : JobId,
  matrix : Json,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_matrix_expansion (job_id, matrix_json)
    #|VALUES ($1, $2)
  tx.execute(sql, params=[job_id.0, matrix.stringify()])
}

///|
pub async fn matrix_conclusions(
  tx : @database.DbTransaction,
  run_id : RunId,
  key : String,
) -> Array[Conclusion?] {
  let sql =
    // language = SQL
    #|SELECT conclusion, actual_conclusion
    #|FROM pipeline_job
    #|WHERE run_id = $1
    #|  AND matrix_group = $2
  tx
  .query_all(sql, params=[run_id.0, key])
  .map(row => decode_conclusion(row.get_name("conclusion")))
}

///|
pub async fn matrix_definition_bytes(
  tx : @database.DbTransaction,
  run_id : RunId,
  key : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(SUM(octet_length(COALESCE(previous.definition_json, d.definition_json))), 0) AS bytes
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_definition previous ON previous.job_id = reuse.source_job_id
    #|WHERE j.run_id = $1
    #|  AND j.matrix_group = $2
  let bytes : Int64 = tx
    .query_one(sql, params=[run_id.0, key])
    .get_name("bytes")
  bytes.to_int()
}

///|
pub async fn complete_barrier(
  tx : @database.DbTransaction,
  conclusion : Conclusion,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = $1
    #|WHERE id = $2
    #|  AND status = 'waiting'
  tx.execute(sql, params=[conclusion.to_string(), job_id.0])
}

///|
pub struct ExpandedJob {
  job : @workflow.Job
  bytes : Int32
}

///|
pub async fn expanded_jobs(
  tx : @database.DbTransaction,
  run : Run,
) -> Array[ExpandedJob] {
  let sql =
    // language = SQL
    #|SELECT
    #|  j.job_key,
    #|  COALESCE(previous.definition_json, d.definition_json) AS definition_json,
    #|  e.inputs_json
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_definition previous ON previous.job_id = reuse.source_job_id
    #|LEFT JOIN pipeline_job parent ON parent.run_id = j.run_id
    #|  AND strpos(j.job_key, '/') > 0
    #|  AND parent.job_key = left(j.job_key, length(j.job_key) - strpos(reverse(j.job_key), '/'))
    #|LEFT JOIN pipeline_call_expansion e ON e.job_id = parent.id
    #|WHERE j.run_id = $1
    #|  AND (d.job_id IS NOT NULL OR previous.job_id IS NOT NULL OR e.job_id IS NOT NULL)
  tx
  .query_all(sql, params=[run.id.0])
  .map(row => {
    let (job, text) = match (row.get_name("definition_json") : String?) {
      Some(text) => (@json.from_json(@json.parse(text)), text)
      None => {
        // Pending or skipped reusable children still occupy plan capacity.
        let inputs = @json.from_json(
          @json.parse((row.get_name("inputs_json") : String)),
        )
        guard run.definition.reusable_job(row.get_name("job_key"), inputs)
          is Some(job) else {
          raise InvalidRecord
        }
        (job, ToJson::to_json(job).stringify())
      }
    }
    { job, bytes: @utf8.encode(text).length(), }
  })
}

///|
pub async fn reuse_source(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> RunId? {
  let sql =
    // language = SQL
    #|SELECT source_run_id
    #|FROM pipeline_run_reuse_source
    #|WHERE run_id = $1
  tx
  .query_opt(sql, params=[run_id.0])
  .map(row => @ids.Id::new(row.get_name("source_run_id")))
}
