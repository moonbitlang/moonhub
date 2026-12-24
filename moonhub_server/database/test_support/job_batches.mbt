///|
/// Force failure after jobs, labels and groups have already been inserted.
/// This index is rolled back with the caller's transaction.
pub async fn reject_multiple_job_needs(tx : @database.DbTransaction) -> Unit {
  let sql =
    // language = SQL
    #|CREATE UNIQUE INDEX reject_multiple_job_needs ON pipeline_job_need(run_id)
  ignore(tx.execute(sql))
}

///|
pub struct BatchJob {
  id : @ids.JobId
  key : String
  ordinal : Int64
  labels : Array[String]
  group_name : String?
  definition_key : String?
}

///|
pub async fn batch_jobs(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Array[BatchJob] {
  let sql =
    // language = SQL
    #|SELECT j.id, j.job_key, j.ordinal,
    #|  ARRAY(SELECT label FROM pipeline_job_label WHERE job_id = j.id ORDER BY label) AS labels,
    #|  g.group_name, d.definition_json::json ->> 'id' AS definition_key
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_runner_group g ON g.job_id = j.id
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|WHERE j.run_id = $1
    #|ORDER BY j.ordinal
  client
  .query_all(sql, params=[run_id.0])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    key: row.get_name("job_key"),
    ordinal: row.get_name("ordinal"),
    labels: row.get_name("labels"),
    group_name: row.get_name("group_name"),
    definition_key: row.get_name("definition_key"),
  })
}
