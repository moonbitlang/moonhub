///|
pub async fn deployment_snapshot(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> String {
  client
  .query_one(
    "SELECT data_json FROM pipeline_run_deployment_snapshot WHERE run_id=?",
    params=[run_id],
  )
  .get_name("data_json")
}

///|
pub async fn seed_environment(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO repository_deployment_environment(id,repository_id,name,reviewers_json)
      #|VALUES(1,1,'one','[]');
      #|INSERT INTO deployment_environment_variable(environment_id,name,value)
      #|SELECT 1,k,repeat('界',16384) FROM unnest(ARRAY['A','B','C','D','E']) AS k;
    ),
  )
}

///|
pub async fn seed_environment_variable(
  client : @database.DbClient,
  value : String,
) -> Int32 {
  client.execute(
    "INSERT INTO deployment_environment_variable(environment_id,name,value) VALUES(1,'F',?)",
    params=[value],
  )
}

///|
pub async fn extend_environment_value(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE deployment_environment_variable SET value=value||'x' WHERE name='F'",
  )
}

///|
pub async fn delete_deployment_snapshot(
  client : @database.DbClient,
  first_id : @ids.RunId,
) -> Int32 {
  client.execute(
    "DELETE FROM pipeline_run_deployment_snapshot WHERE run_id=?",
    params=[first_id],
  )
}

///|
pub async fn reset_environment_data(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|UPDATE deployment_environment_variable SET value='' WHERE name='F';
      #|INSERT INTO repository_deployment_environment(id,repository_id,name,reviewers_json)
      #|VALUES(2,1,'two','[]'),(3,1,'three','[]'),(4,1,'four','[]');
      #|INSERT INTO deployment_environment_variable(environment_id,name,value)
      #|SELECT n,name,value FROM generate_series(2,4) AS n CROSS JOIN deployment_environment_variable WHERE environment_id=1;
    ),
  )
}

///|
pub async fn set_environment_value(
  client : @database.DbClient,
  value : String,
  environment_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE deployment_environment_variable SET value=? WHERE name='F' AND environment_id=?",
    params=[value, environment_id],
  )
}

///|
pub async fn grow_environment_values(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE deployment_environment_variable SET value=value||'x' WHERE name='F' AND environment_id=1",
  )
}

///|
pub async fn run_finish_time(
  client : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Int64? {
  client
  .query_one("SELECT finished_at_ms FROM pipeline_run WHERE id=?", params=[
    run_id,
  ])
  .get_name("finished_at_ms")
}

///|
pub async fn revert_run_finish_schema(client : @database.DbClient) -> Unit {
  client.batch_execute("ALTER TABLE pipeline_run DROP COLUMN finished_at_ms")
}

///|
pub async fn set_schema_70(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE moonhub_schema SET version=70")
}

///|
pub async fn seed_display_runs(
  client : @database.DbClient,
  sha : String,
) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch,current_version)
      #|VALUES(1,1,1,1,'check','feature','main',1);
      #|INSERT INTO merge_revision(merge_request_id,version,source_sha,target_sha,base_sha)
      $|VALUES(1,1,'\{sha}','t','b');
      #|INSERT INTO merge_check(id,merge_request_id,version,generation,workflow_path) VALUES(1,1,1,1,'build');
      #|INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,merge_check_id)
      $|VALUES(1,1,1,'build','Build','main','\{sha}','r1',10,'src','{}',NULL),
      $|(1,2,1,'build','Build','main','\{sha}','r2',10,'src','{}',NULL),
      $|(1,3,1,'build','Build','feature','\{sha}','r3',10,'src','{}',NULL),
      $|(1,4,1,'lint','Lint','main','\{sha}','r4',10,'src','{}',NULL),
      $|(1,5,1,'build','Build','main','\{sha}','r5',10,'src','{}',1),
      $|(2,6,1,'lint','Lint','main','\{sha}','r6',10,'src','{}',NULL);
    ),
  )
}

///|
pub async fn seed_display_run(
  client : @database.DbClient,
  number : Int64,
  sha : String,
  source_ref : String,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json) VALUES(1,?,1,'build.yml','Build','master',?,?,1,'workflow','{}')",
    params=[number, sha, source_ref],
  )
}

///|
pub struct VariableAuditRow {
  detail : String
}

///|
pub async fn variable_audit(
  client : @database.DbClient,
) -> Array[VariableAuditRow] {
  client
  .query_all(
    "SELECT kind,detail FROM repository_audit WHERE kind LIKE 'variable_%'",
  )
  .map(row => { detail: row.get_name("detail"), })
}

///|
pub struct PublicRepositoryRow {
  id : Int64
}

///|
pub async fn public_repository(
  client : @database.DbClient,
) -> PublicRepositoryRow {
  let row = client.query_one("SELECT id FROM repository WHERE name='public'")
  { id: row.get_name("id"), }
}

///|
pub async fn delete_variables(client : @database.DbClient) -> Int32 {
  client.execute("DELETE FROM repository_variable WHERE repository_id=1")
}

///|
pub struct ReadyArtifactCountRow {
  count : Int64
}

///|
pub async fn ready_artifact_count(
  client : @database.DbClient,
) -> ReadyArtifactCountRow {
  let row = client.query_one(
    "SELECT COUNT(*) AS count FROM pipeline_artifact WHERE state='ready'",
  )
  { count: row.get_name("count"), }
}

///|
pub async fn seed_windows_run(
  client : @database.DbClient,
  workflow_path : String,
  workflow_name : String,
  sha : String,
  definition_version : Int64,
  source : String,
  definition_json : String,
  context_json : String,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,context_json) VALUES(1,1,1,?,?,'desktop',?,'refs/moonhub/pipelines/desktop',?,?,?,?)",
    params=[
      workflow_path, workflow_name, sha, definition_version, source, definition_json,
      context_json,
    ],
  )
}

///|
pub async fn seed_windows_cache(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_cache_scope(run_id,scope,base_scope,default_scope) VALUES(1,'v10:refs/pull/1/merge','v10:refs/heads/main','v10:refs/heads/main')",
  )
}

///|
pub async fn seed_windows_job(
  client : @database.DbClient,
  job_key : String,
  ordinal : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_job(run_id,job_key,ordinal,status) VALUES(1,?,?,'queued')",
    params=[job_key, ordinal],
  )
}

///|
pub async fn job_id_for_key(
  client : @database.DbClient,
  job_id : String,
) -> Int64 {
  client
  .query_one("SELECT id FROM pipeline_job WHERE job_key=?", params=[job_id])
  .get_name("id")
}

///|
pub async fn add_job_label(
  client : @database.DbClient,
  id : Int64,
  label : String,
) -> Int32 {
  client.execute("INSERT INTO pipeline_job_label(job_id,label) VALUES(?,?)", params=[
    id, label,
  ])
}

///|
pub async fn successful_job_count(client : @database.DbClient) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_job WHERE status='completed' AND conclusion='success'",
  )
  .get_name("count")
}

///|
pub async fn ready_file_count(client : @database.DbClient) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_artifact WHERE kind='artifact' AND state='ready' AND name='SeekMoon-windows-x64'",
  )
  .get_name("count")
}

///|
pub async fn ready_cache_count(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT COUNT(*) AS count FROM pipeline_cache WHERE state='ready'")
  .get_name("count")
}

///|
pub struct AttemptLogsRow {
  content : String
}

///|
pub async fn attempt_logs(
  client : @database.DbClient,
  attempt_id : @ids.AttemptId,
) -> Array[AttemptLogsRow] {
  client
  .query_all("SELECT content FROM pipeline_log_chunk WHERE attempt_id=?", params=[
    attempt_id,
  ])
  .map(row => { content: row.get_name("content"), })
}

///|
pub struct JobOutputsRow {
  outputs_json : String
}

///|
pub async fn job_outputs(
  client : @database.DbClient,
  attempt_id : @ids.AttemptId,
) -> Array[JobOutputsRow] {
  client
  .query_all(
    "SELECT outputs_json FROM pipeline_job_output WHERE attempt_id=?",
    params=[attempt_id],
  )
  .map(row => { outputs_json: row.get_name("outputs_json"), })
}

///|
pub async fn run_repository(
  client : @database.DbClient,
  run_id : Int64,
) -> Int64 {
  client
  .query_one("SELECT repository_id FROM pipeline_run WHERE id=?", params=[
    run_id,
  ])
  .get_name("repository_id")
}

///|
pub async fn hide_provider_labels(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE pipeline_provider_label RENAME TO unavailable_provider_label",
  )
}

///|
pub async fn exhaust_dependency_requests(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_dependency_runtime SET requests=4095 WHERE token_hash=?",
    params=[token_hash],
  )
}
