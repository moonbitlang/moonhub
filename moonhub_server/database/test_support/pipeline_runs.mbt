///|
pub async fn job_need_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_job_need").length()
}

///|
pub async fn succeed_jobs(
  client : @database.DbClient,
  original_id : @ids.RunId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job SET status = 'completed', conclusion = 'success' WHERE run_id = ?",
    params=[original_id],
  )
}

///|
pub async fn demote_site_admin(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET is_site_admin = 0 WHERE id = 3")
}

///|
pub async fn run_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM pipeline_run").length()
}

///|
pub struct WorkflowSnapshotRow {
  workflow_source : String
  definition_json : String
}

///|
pub async fn workflow_snapshot(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> WorkflowSnapshotRow {
  let row = client.query_one(
    "SELECT workflow_source,definition_json FROM pipeline_run WHERE id=?",
    params=[run_id],
  )
  {
    workflow_source: row.get_name("workflow_source"),
    definition_json: row.get_name("definition_json"),
  }
}

///|
pub async fn reject_snapshot(
  client : @database.DbClient,
  table : String,
) -> Unit {
  guard ["pipeline_job", "pipeline_cache_scope"].contains(table) else {
    fail("unknown fixture table")
  }
  client.batch_execute(
    "ALTER TABLE \{table} ADD CONSTRAINT reject_snapshot CHECK (false) NOT VALID",
  )
}

///|
pub async fn job_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM pipeline_job").length()
}

///|
pub async fn cache_scope_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT run_id FROM pipeline_cache_scope").length()
}

///|
pub async fn allow_snapshot(
  client : @database.DbClient,
  table : String,
) -> Unit {
  guard ["pipeline_job", "pipeline_cache_scope"].contains(table) else {
    fail("unknown fixture table")
  }
  client.batch_execute("ALTER TABLE \{table} DROP CONSTRAINT reject_snapshot")
}

///|
pub async fn change_workflow_source(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE pipeline_run SET workflow_source = 'changed' WHERE number = 1",
  )
}

///|
pub async fn seed_pipeline_accounts(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO \"user\" (id, name_key, display_name, password_hash) VALUES (1, 'alice', 'Alice', 'test');\n" +
    "INSERT INTO team (id, name_key, display_name, kind) VALUES (1, 'alice', 'Alice', 'personal');\n" +
    "INSERT INTO team_member (team_id, user_id, role) VALUES (1, 1, 'owner');\n" +
    "INSERT INTO repository (id, team_id, name, visibility) VALUES (1, 1, 'demo', 'private');",
  )
}

///|
pub async fn lease_first_attempt(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_job_attempt (job_id, number, status) VALUES (?, 1, 'leased')",
    params=[job_id],
  )
}

///|
pub async fn lease_second_attempt(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_job_attempt (job_id, number, status) VALUES (?, 2, 'leased')",
    params=[job_id],
  )
}

///|
pub async fn complete_attempt(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job_attempt SET status = 'completed', conclusion = 'lost', finished_at = datetime('now') WHERE job_id = ?",
    params=[job_id],
  )
}

///|
pub async fn attempts_for_job(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Int32 {
  client
  .query_all("SELECT id FROM pipeline_job_attempt WHERE job_id = ?", params=[
    job_id,
  ])
  .length()
}

///|
pub async fn violate_job_constraint(
  client : @database.DbClient,
  mutation : String,
) -> Int32 {
  client.execute(
    match mutation {
      "complete_run_without_conclusion" =>
        "UPDATE pipeline_run SET status = 'completed' WHERE number = 1"
      "conclude_queued_job" =>
        "UPDATE pipeline_job SET conclusion = 'success' WHERE status = 'queued'"
      "insert_orphan_job_need" =>
        "INSERT INTO pipeline_job_need (run_id, job_key, needs_job_key) VALUES (999, 'build', 'test')"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn clear_run_context(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> Int32 {
  client.execute("UPDATE pipeline_run SET context_json = '{}' WHERE id = ?", params=[
    run_id,
  ])
}

///|
pub struct CacheScopesRow {
  scope : String
  base_scope : String
  default_scope : String
}

///|
pub async fn cache_scopes(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> CacheScopesRow {
  let row = client.query_one(
    "SELECT * FROM pipeline_cache_scope WHERE run_id=?",
    params=[run_id],
  )
  {
    scope: row.get_name("scope"),
    base_scope: row.get_name("base_scope"),
    default_scope: row.get_name("default_scope"),
  }
}

///|
pub async fn rename_source_branch(
  client : @database.DbClient,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_request SET source_branch = 'renamed' WHERE id = ?",
    params=[mr_id],
  )
}

///|
pub async fn rename_default_branch(
  client : @database.DbClient,
  mr_repository_id : @ids.RepositoryId,
) -> Int32 {
  client.execute("UPDATE repository SET default_branch='renamed' WHERE id=?", params=[
    mr_repository_id,
  ])
}

///|
pub async fn insert_legacy_run(
  client : @database.DbClient,
  repository_id : @ids.RepositoryId,
  number : Int64,
  actor_id : @ids.UserId,
  source_ref : String,
  definition_version : Int64,
) -> Int64 {
  client
  .query_one(
    "INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json) VALUES(?,?,?,'.github/workflows/build.yml','Build','main',repeat('a',40),?,?,'old','{}') RETURNING id",
    params=[repository_id, number, actor_id, source_ref, definition_version],
  )
  .get_name("id")
}

///|
pub async fn seed_legacy_job(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_job(run_id,job_key,ordinal,status) VALUES(?,'test',0,'queued')",
    params=[id],
  )
}

///|
pub async fn schedule_group(
  client : @database.DbClient,
  original_id : @ids.RunId,
) -> String {
  client
  .query_one("SELECT group_key FROM pipeline_run_schedule WHERE run_id=?", params=[
    original_id,
  ])
  .get_name("group_key")
}

///|
pub async fn clear_run_finish_time(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> Int32 {
  client.execute("UPDATE pipeline_run SET finished_at_ms=NULL WHERE id=?", params=[
    run_id,
  ])
}

///|
pub async fn clear_step_timing(
  client : @database.DbClient,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_step SET started_at_ms=NULL,finished_at_ms=NULL WHERE attempt_id=?",
    params=[id],
  )
}

///|
pub async fn expire_attempt_lease(
  client : @database.DbClient,
  lease_until_ms : Int64,
  deadline_ms : Int64,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job_attempt SET lease_until_ms=?,deadline_ms=? WHERE attempt_id=?",
    params=[lease_until_ms, deadline_ms, attempt_id],
  )
}

///|
pub async fn concurrency_group(
  client : @database.DbClient,
  again_id : @ids.RunId,
) -> String {
  client
  .query_one("SELECT group_key FROM pipeline_concurrency_slot WHERE run_id=?", params=[
    again_id,
  ])
  .get_name("group_key")
}

///|
pub async fn job_slot_count(
  client : @database.DbClient,
  pending_job_id : @ids.JobId,
) -> Int64 {
  client
  .query_one(
    "SELECT count(*) AS n FROM pipeline_concurrency_slot WHERE job_id=?",
    params=[pending_job_id],
  )
  .get_name("n")
}

///|
pub async fn job_attempt_count(
  client : @database.DbClient,
  pending_job_id : @ids.JobId,
) -> Int64 {
  client
  .query_one("SELECT count(*) AS n FROM pipeline_job_attempt WHERE job_id=?", params=[
    pending_job_id,
  ])
  .get_name("n")
}

///|
pub async fn revoke_site_admin(
  client : @database.DbClient,
  reviewer_id : @ids.UserId,
) -> Int32 {
  client.execute("UPDATE \"user\" SET is_site_admin=0 WHERE id=?", params=[
    reviewer_id,
  ])
}

///|
pub async fn restore_site_admin(
  client : @database.DbClient,
  reviewer_id : @ids.UserId,
) -> Int32 {
  client.execute("UPDATE \"user\" SET is_site_admin=1 WHERE id=?", params=[
    reviewer_id,
  ])
}
