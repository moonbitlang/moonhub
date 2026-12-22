///|
pub async fn run_admitted(
  client : @database.Database,
  other_id : @ids.RunId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT admitted
    #|FROM pipeline_run_schedule
    #|WHERE run_id = $1
  client.query_one(sql, params=[other_id.0]).get_name("admitted")
}

///|
pub struct ScheduledGroupsRow {
  admitted : Bool
  group_key : String
}

///|
pub async fn scheduled_groups(
  client : @database.Database,
) -> Array[ScheduledGroupsRow] {
  let sql =
    // language = SQL
    #|SELECT group_key, admitted
    #|FROM pipeline_run_schedule
    #|ORDER BY run_id
  client
  .query_all(sql)
  .map(row => {
    admitted: row.get_name("admitted"),
    group_key: row.get_name("group_key"),
  })
}

///|
pub async fn wait_for_run(
  client : @database.Database,
  next_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
    #|WHERE run_id = $1
  client.execute(sql, params=[next_id.0])
}

///|
pub async fn clear_admission(
  client : @database.Database,
  next_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_concurrency_slot
    #|SET admitted = FALSE
    #|WHERE run_id = $1
  client.execute(sql, params=[next_id.0])
}

///|
pub async fn wait_for_later_runs(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
    #|WHERE run_id >= $1
  client.execute(sql, params=[run_id.0])
}

///|
pub struct ReconciliationStateRow {
  after_id : Int64
  upper_id : Int64
}

///|
pub async fn reconciliation_state(
  client : @database.Database,
) -> ReconciliationStateRow {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_reconciliation
  let row = client.query_one(sql)
  { after_id: row.get_name("after_id"), upper_id: row.get_name("upper_id"), }
}

///|
pub async fn wait_for_two_runs(
  client : @database.Database,
  first_id : @ids.RunId,
  arrival_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
    #|WHERE run_id IN ($1, $2)
  client.execute(sql, params=[first_id.0, arrival_id.0])
}

///|
pub async fn wait_for_all_jobs(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
  client.execute(sql)
}

///|
pub async fn clear_admissions(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_concurrency_slot
    #|SET admitted = FALSE
  client.execute(sql)
}

///|
pub async fn matrix_entry_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_matrix_expansion
  client.query_one(sql).get_name("n")
}

///|
pub async fn job_definition_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_job_definition
  client.query_one(sql).get_name("n")
}

///|
pub async fn matrix_json(
  client : @database.Database,
  again_id : @ids.RunId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT e.matrix_json
    #|FROM pipeline_matrix_expansion e
    #|JOIN pipeline_job j ON j.id = e.job_id
    #|WHERE j.run_id = $1
    #|  AND j.job_key = 'build'
  client.query_one(sql, params=[again_id.0]).get_name("matrix_json")
}
