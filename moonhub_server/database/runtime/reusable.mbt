///|
pub async fn saved_call_inputs(
  tx : @database.DbTransaction,
  run_id : RunId,
  key : String,
) -> Map[String, Json]? {
  let sql =
    // language = SQL
    #|SELECT e.inputs_json
    #|FROM pipeline_run_reuse_source r
    #|JOIN pipeline_job previous ON previous.run_id = r.source_run_id
    #|JOIN pipeline_call_expansion e ON e.job_id = previous.id
    #|WHERE r.run_id = $1
    #|  AND previous.job_key = $2
  tx
  .query_opt(sql, params=[run_id.0, key])
  .map(row => {
    @json.from_json(@json.parse((row.get_name("inputs_json") : String)))
  })
}

///|
pub async fn current_call_inputs(
  tx : @database.DbTransaction,
  run_id : RunId,
  key : String,
) -> Map[String, Json]? {
  let sql =
    // language = SQL
    #|SELECT e.inputs_json
    #|FROM pipeline_call_expansion e
    #|JOIN pipeline_job p ON p.id = e.job_id
    #|WHERE p.run_id = $1
    #|  AND p.job_key = $2
  tx
  .query_opt(sql, params=[run_id.0, key])
  .map(row => {
    @json.from_json(@json.parse((row.get_name("inputs_json") : String)))
  })
}

///|
pub async fn insert_call(
  tx : @database.DbTransaction,
  job_id : JobId,
  inputs : Map[String, Json],
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_call_expansion (job_id, inputs_json)
    #|VALUES ($1, $2)
  tx.execute(sql, params=[job_id.0, ToJson::to_json(inputs).stringify()])
}

///|
pub struct CallExpansion {
  inputs : Map[String, Json]
  cancel_requested : Bool
}

///|
pub async fn call_expansion(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> CallExpansion {
  let sql =
    // language = SQL
    #|SELECT inputs_json, cancel_requested
    #|FROM pipeline_call_expansion
    #|WHERE job_id = $1
  let row = tx.query_one(sql, params=[job_id.0])
  {
    inputs: @json.from_json(@json.parse((row.get_name("inputs_json") : String))),
    cancel_requested: row.get_name("cancel_requested"),
  }
}

///|
pub async fn insert_call_output(
  tx : @database.DbTransaction,
  job_id : JobId,
  outputs : Map[String, String],
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_call_output (job_id, outputs_json)
    #|VALUES ($1, $2)
  tx.execute(sql, params=[job_id.0, ToJson::to_json(outputs).stringify()])
}

///|
pub async fn cancel_call_tree(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_id : JobId,
  prefix : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_call_expansion
    #|SET cancel_requested = TRUE
    #|WHERE job_id IN (
    #|  SELECT id
    #|  FROM pipeline_job
    #|  WHERE run_id = $1
    #|    AND (id = $2 OR substr(job_key, 1, length($3)) = $4)
    #|)
  tx.execute(sql, params=[run_id.0, job_id.0, prefix, prefix])
}

///|
pub async fn cancel_call_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_id : JobId,
  prefix : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'cancelled'
    #|WHERE run_id = $1
    #|  AND (id = $2 OR substr(job_key, 1, length($3)) = $4)
    #|  AND status IN ('waiting', 'queued')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_call_expansion e
    #|    WHERE e.job_id = pipeline_job.id
    #|  )
  tx.execute(sql, params=[run_id.0, job_id.0, prefix, prefix])
}

///|
pub async fn fence_call_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  run_id : RunId,
  job_id : JobId,
  prefix : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE status <> 'completed'
    #|  AND job_id IN (
    #|    SELECT id
    #|    FROM pipeline_job
    #|    WHERE run_id = $2
    #|      AND (id = $3 OR substr(job_key, 1, length($4)) = $5)
    #|  )
  tx.execute(sql, params=[now, run_id.0, job_id.0, prefix, prefix])
}
