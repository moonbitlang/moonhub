///|
pub async fn job_need_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_job_need
  client.query_all(sql).length()
}

///|
pub async fn succeed_jobs(
  client : @database.Database,
  original_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'success'
    #|WHERE run_id = $1
  client.execute(sql, params=[original_id.0])
}

///|
pub async fn run_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_run
  client.query_all(sql).length()
}

///|
pub struct WorkflowSnapshotRow {
  workflow_source : String
  definition_json : String
}

///|
pub async fn workflow_snapshot(
  client : @database.Database,
  run_id : @ids.RunId,
) -> WorkflowSnapshotRow {
  let sql =
    // language = SQL
    #|SELECT workflow_source, definition_json
    #|FROM pipeline_run
    #|WHERE id = $1
  let row = client.query_one(sql, params=[run_id.0])
  {
    workflow_source: row.get_name("workflow_source"),
    definition_json: row.get_name("definition_json"),
  }
}

///|
pub async fn reject_snapshot(
  client : @database.Database,
  table : String,
) -> Unit {
  let sql =
    // language = SQL
    $|ALTER TABLE \{table} ADD CONSTRAINT reject_snapshot CHECK (false) NOT VALID
  guard ["pipeline_job", "pipeline_cache_scope"].contains(table) else {
    fail("unknown fixture table")
  }
  client.batch_execute(sql)
}

///|
pub async fn job_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job
  client.query_all(sql).length()
}

///|
pub async fn cache_scope_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT run_id
    #|FROM pipeline_cache_scope
  client.query_all(sql).length()
}

///|
pub async fn allow_snapshot(
  client : @database.Database,
  table : String,
) -> Unit {
  let sql =
    // language = SQL
    $|ALTER TABLE \{table} DROP CONSTRAINT reject_snapshot
  guard ["pipeline_job", "pipeline_cache_scope"].contains(table) else {
    fail("unknown fixture table")
  }
  client.batch_execute(sql)
}

///|
pub async fn change_workflow_source(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET workflow_source = 'changed'
    #|WHERE number = 1
  client.execute(sql)
}

///|
pub async fn seed_pipeline_accounts(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'alice', 'Alice', 'test');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'alice', 'Alice', 'personal');
    #|
    #|INSERT INTO team_member (team_id, user_id, role)
    #|VALUES (1, 1, 'owner');
    #|
    #|INSERT INTO repository (id, team_id, name, visibility)
    #|VALUES (1, 1, 'demo', 'private');
  client.batch_execute(sql)
}

///|
pub async fn complete_attempt(
  client : @database.Database,
  job_id : @ids.JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET
    #|  status = 'completed',
    #|  conclusion = 'lost',
    #|  finished_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE job_id = $1
  client.execute(sql, params=[job_id.0])
}

///|
pub async fn attempts_for_job(
  client : @database.Database,
  job_id : @ids.JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE job_id = $1
  client.query_all(sql, params=[job_id.0]).length()
}

///|
pub async fn violate_job_constraint(
  client : @database.Database,
  mutation : String,
) -> Int32 {
  let update_pipeline_run_sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET status = 'completed'
    #|WHERE number = 1
  let update_pipeline_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET conclusion = 'success'
    #|WHERE status = 'queued'
  let insert_pipeline_job_need_sql =
    // language = SQL
    #|INSERT INTO pipeline_job_need (run_id, job_key, needs_job_key)
    #|VALUES (999, 'build', 'test')
  client.execute(
    match mutation {
      "complete_run_without_conclusion" => update_pipeline_run_sql
      "conclude_queued_job" => update_pipeline_job_sql
      "insert_orphan_job_need" => insert_pipeline_job_need_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn clear_run_context(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET context_json = '{}'
    #|WHERE id = $1
  client.execute(sql, params=[run_id.0])
}

///|
pub struct CacheScopesRow {
  scope : String
  base_scope : String
  default_scope : String
}

///|
pub async fn cache_scopes(
  client : @database.Database,
  run_id : @ids.RunId,
) -> CacheScopesRow {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_cache_scope
    #|WHERE run_id = $1
  let row = client.query_one(sql, params=[run_id.0])
  {
    scope: row.get_name("scope"),
    base_scope: row.get_name("base_scope"),
    default_scope: row.get_name("default_scope"),
  }
}

///|
pub async fn rename_source_branch(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET source_branch = 'renamed'
    #|WHERE id = $1
  client.execute(sql, params=[mr_id])
}

///|
pub async fn rename_default_branch(
  client : @database.Database,
  mr_repository_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET default_branch = 'renamed'
    #|WHERE id = $1
  client.execute(sql, params=[mr_repository_id.0])
}

///|
pub async fn insert_legacy_run(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  number : Int64,
  actor_id : @ids.UserId,
  source_ref : String,
  definition_version : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id,
    #|  number,
    #|  requested_by_user_id,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref,
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json
    #|)
    #|VALUES
    #|  (
    #|    $1,
    #|    $2,
    #|    $3,
    #|    '.github/workflows/build.yml',
    #|    'Build',
    #|    'main',
    #|    repeat('a', 40),
    #|    $4,
    #|    $5,
    #|    'old',
    #|    '{}'
    #|  )
    #|RETURNING id
  client
  .query_one(sql, params=[
    repository_id.0,
    number,
    actor_id.0,
    source_ref,
    definition_version,
  ])
  .get_name("id")
}

///|
pub async fn seed_legacy_job(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job (run_id, job_key, ordinal, status)
    #|VALUES ($1, 'test', 0, 'queued')
  client.execute(sql, params=[id])
}

///|
pub async fn schedule_group(
  client : @database.Database,
  original_id : @ids.RunId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT group_key
    #|FROM pipeline_run_schedule
    #|WHERE run_id = $1
  client.query_one(sql, params=[original_id.0]).get_name("group_key")
}

///|
pub async fn clear_run_finish_time(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET finished_at_ms = NULL
    #|WHERE id = $1
  client.execute(sql, params=[run_id.0])
}

///|
pub async fn clear_step_timing(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_step
    #|SET started_at_ms = NULL,
    #|  finished_at_ms = NULL
    #|WHERE attempt_id = $1
  client.execute(sql, params=[id.0])
}

///|
pub async fn expire_attempt_lease(
  client : @database.Database,
  lease_until_ms : Int64,
  deadline_ms : Int64,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET lease_until_ms = $1,
    #|  deadline_ms = $2
    #|WHERE id = $3
  client.execute(sql, params=[lease_until_ms, deadline_ms, attempt_id.0])
}

///|
pub async fn concurrency_group(
  client : @database.Database,
  again_id : @ids.RunId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT group_key
    #|FROM pipeline_concurrency_slot
    #|WHERE run_id = $1
  client.query_one(sql, params=[again_id.0]).get_name("group_key")
}

///|
pub async fn job_slot_count(
  client : @database.Database,
  pending_job_id : @ids.JobId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_concurrency_slot
    #|WHERE job_id = $1
  client.query_one(sql, params=[pending_job_id.0]).get_name("n")
}

///|
pub async fn job_attempt_count(
  client : @database.Database,
  pending_job_id : @ids.JobId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_job_attempt
    #|WHERE job_id = $1
  client.query_one(sql, params=[pending_job_id.0]).get_name("n")
}

///|
pub async fn lease_attempt(
  client : @database.Database,
  job_id : @ids.JobId,
  number : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_attempt (job_id, number, status)
    #|VALUES ($1, $2, 'leased')
  ignore(client.execute(sql, params=[job_id.0, number]))
}
