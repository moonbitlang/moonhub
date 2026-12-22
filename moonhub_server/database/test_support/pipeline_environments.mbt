///|
pub async fn configure_scaling_provider(
  client : @database.Database,
  vm_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET mode = 'asg',
    #|  config_json = '{"execution_mode":"linux-ci"}'
    #|WHERE id = $1
  client.execute(sql, params=[vm_id])
}

///|
pub struct ScheduledJobKeysRow {
  job_key : String
}

///|
pub async fn scheduled_job_keys(
  client : @database.Database,
  run_id : @ids.RunId,
  provider_id : Int64,
) -> Array[ScheduledJobKeysRow] {
  let sql =
    // language = SQL
    #|SELECT j.job_key
    #|FROM pipeline_job j
    #|JOIN pipeline_provider_job_routing routing ON routing.job_id = j.id
    #|WHERE j.run_id = $1
    #|  AND routing.provider_id = $2
    #|ORDER BY j.job_key
  client
  .query_all(sql, params=[run_id.0, provider_id])
  .map(row => { job_key: row.get_name("job_key"), })
}

///|
pub async fn remove_provider_repository(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_provider_repository
    #|WHERE provider_id = $1
  client.execute(sql, params=[provider_id])
}

///|
pub async fn grant_provider_repository(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_repository (provider_id, repository_id)
    #|SELECT $1, id
    #|FROM repository
    #|WHERE name = 'demo'
  client.execute(sql, params=[provider_id])
}

///|
pub async fn provider_environment_count(
  client : @database.Database,
  provider_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_provider_environment
    #|WHERE provider_id = $1
  client.query_one(sql, params=[provider_id]).get_name("n")
}

///|
pub async fn change_provider_environment(
  client : @database.Database,
  reordered : String,
  provider_id : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider_environment
    #|SET environment_json = $1,
    #|  release_json = '{"source_sha":"known-release"}'
    #|WHERE provider_id = $2
    #|  AND name = $3
  client.execute(sql, params=[reordered, provider_id, name])
}

///|
pub async fn released_environment_count(
  client : @database.Database,
  provider_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM pipeline_provider_environment
    #|WHERE provider_id = $1
    #|  AND release_json IS NOT NULL
    #|  AND current_environment_id IS NULL
  client.query_one(sql, params=[provider_id]).get_name("n")
}

///|
pub async fn current_environment_count(
  client : @database.Database,
  provider_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM pipeline_provider_environment
    #|WHERE provider_id = $1
    #|  AND current_environment_id IS NOT NULL
  client.query_one(sql, params=[provider_id]).get_name("n")
}

///|
pub async fn age_worker(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET last_seen_ms = 0
    #|WHERE provider_id = $1
  client.execute(sql, params=[provider_id])
}

///|
pub async fn seed_worker_history(
  client : @database.Database,
  provider_id : Int64,
  worker_key : String,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_worker (provider_id, worker_key, token_hash, state, last_seen_ms, idle_since_ms)
    #|VALUES ($1, $2, $3, 'drained', 0, 0)
  client.execute(sql, params=[provider_id, worker_key, token_hash])
}

///|
pub async fn add_build_labels(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_label (job_id, label)
    #|SELECT id, 'moonhub-build'
    #|FROM pipeline_job
    #|WHERE run_id = $1
  client.execute(sql, params=[run_id.0])
}

///|
pub async fn provider_repository_count(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT repository_id
    #|FROM pipeline_provider_repository
    #|WHERE provider_id = $1
  client.query_all(sql, params=[provider_id]).length()
}

///|
pub async fn configure_worker_scaling(
  client : @database.Database,
  retired_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET mode = 'asg',
    #|  config_revision = 1
    #|WHERE id = $1
  client.execute(sql, params=[retired_id])
}
