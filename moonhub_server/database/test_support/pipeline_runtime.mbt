///|
pub async fn deployment_snapshot(
  client : @database.Database,
  run_id : @ids.RunId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT data_json
    #|FROM pipeline_run_deployment_snapshot
    #|WHERE run_id = $1
  client.query_one(sql, params=[run_id.0]).get_name("data_json")
}

///|
pub async fn seed_environment(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_deployment_environment (id, repository_id, name, reviewers_json)
    #|VALUES (1, 1, 'one', '[]');
    #|
    #|INSERT INTO deployment_environment_variable (environment_id, name, value)
    #|SELECT 1, k, repeat('界', 16384)
    #|FROM unnest(ARRAY['A', 'B', 'C', 'D', 'E']) AS k;
  client.batch_execute(sql)
}

///|
pub async fn seed_environment_variable(
  client : @database.Database,
  value : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO deployment_environment_variable (environment_id, name, value)
    #|VALUES (1, 'F', $1)
  client.execute(sql, params=[value])
}

///|
pub async fn extend_environment_value(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE deployment_environment_variable
    #|SET value = value || 'x'
    #|WHERE name = 'F'
  client.execute(sql)
}

///|
pub async fn delete_deployment_snapshot(
  client : @database.Database,
  first_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_run_deployment_snapshot
    #|WHERE run_id = $1
  client.execute(sql, params=[first_id.0])
}

///|
pub async fn reset_environment_data(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE deployment_environment_variable
    #|SET value = ''
    #|WHERE name = 'F';
    #|
    #|INSERT INTO repository_deployment_environment (id, repository_id, name, reviewers_json)
    #|VALUES (2, 1, 'two', '[]'),
    #|  (3, 1, 'three', '[]'),
    #|  (4, 1, 'four', '[]');
    #|
    #|INSERT INTO deployment_environment_variable (environment_id, name, value)
    #|SELECT n, name, value
    #|FROM generate_series(2, 4) AS n
    #|CROSS JOIN deployment_environment_variable
    #|WHERE environment_id = 1;
  client.batch_execute(sql)
}

///|
pub async fn set_environment_value(
  client : @database.Database,
  value : String,
  environment_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE deployment_environment_variable
    #|SET value = $1
    #|WHERE name = 'F'
    #|  AND environment_id = $2
  client.execute(sql, params=[value, environment_id])
}

///|
pub async fn grow_environment_values(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE deployment_environment_variable
    #|SET value = value || 'x'
    #|WHERE name = 'F'
    #|  AND environment_id = 1
  client.execute(sql)
}

///|
pub async fn run_finish_time(
  client : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT finished_at_ms
    #|FROM pipeline_run
    #|WHERE id = $1
  client.query_one(sql, params=[run_id.0]).get_name("finished_at_ms")
}

///|
pub async fn seed_display_runs(
  client : @database.Database,
  sha : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_request (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  current_version
    #|)
    #|VALUES (1, 1, 1, 1, 'check', 'feature', 'main', 1);
    #|
    #|INSERT INTO merge_revision (merge_request_id, version, source_sha, target_sha, base_sha)
    $|VALUES (1, 1, '\{sha}', 't', 'b');
    #|
    #|INSERT INTO merge_check (id, merge_request_id, version, generation, workflow_path)
    #|VALUES (1, 1, 1, 1, 'build');
    #|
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
    #|  definition_json,
    #|  merge_check_id
    #|)
    #|VALUES
    $|  (1, 1, 1, 'build', 'Build', 'main', '\{sha}', 'r1', 10, 'src', '{}', NULL),
    $|  (1, 2, 1, 'build', 'Build', 'main', '\{sha}', 'r2', 10, 'src', '{}', NULL),
    $|  (1, 3, 1, 'build', 'Build', 'feature', '\{sha}', 'r3', 10, 'src', '{}', NULL),
    $|  (1, 4, 1, 'lint', 'Lint', 'main', '\{sha}', 'r4', 10, 'src', '{}', NULL),
    $|  (1, 5, 1, 'build', 'Build', 'main', '\{sha}', 'r5', 10, 'src', '{}', 1),
    $|  (2, 6, 1, 'lint', 'Lint', 'main', '\{sha}', 'r6', 10, 'src', '{}', NULL);
  client.batch_execute(sql)
}

///|
pub async fn seed_display_run(
  client : @database.Database,
  number : Int64,
  sha : String,
  source_ref : String,
) -> Int32 {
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
    #|VALUES (1, $1, 1, 'build.yml', 'Build', 'master', $2, $3, 1, 'workflow', '{}')
  client.execute(sql, params=[number, sha, source_ref])
}

///|
pub struct VariableAuditRow {
  detail : String
}

///|
pub async fn variable_audit(
  client : @database.Database,
) -> Array[VariableAuditRow] {
  let sql =
    // language = SQL
    #|SELECT kind, detail
    #|FROM repository_audit
    #|WHERE kind LIKE 'variable_%'
  client.query_all(sql).map(row => { detail: row.get_name("detail"), })
}

///|
pub struct PublicRepositoryRow {
  id : Int64
}

///|
pub async fn public_repository(
  client : @database.Database,
) -> PublicRepositoryRow {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository
    #|WHERE name = 'public'
  let row = client.query_one(sql)
  { id: row.get_name("id"), }
}

///|
pub async fn delete_variables(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_variable
    #|WHERE repository_id = 1
  client.execute(sql)
}

///|
pub struct ReadyArtifactCountRow {
  count : Int64
}

///|
pub async fn ready_artifact_count(
  client : @database.Database,
) -> ReadyArtifactCountRow {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_artifact
    #|WHERE state = 'ready'
  let row = client.query_one(sql)
  { count: row.get_name("count"), }
}

///|
pub async fn seed_windows_run(
  client : @database.Database,
  workflow_path : String,
  workflow_name : String,
  sha : String,
  definition_version : Int64,
  source : String,
  definition_json : String,
  context_json : String,
) -> Int32 {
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
    #|  definition_json,
    #|  context_json
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    $1,
    #|    $2,
    #|    'desktop',
    #|    $3,
    #|    'refs/moonhub/pipelines/desktop',
    #|    $4,
    #|    $5,
    #|    $6,
    #|    $7
    #|  )
  client.execute(sql, params=[
    workflow_path, workflow_name, sha, definition_version, source, definition_json,
    context_json,
  ])
}

///|
pub async fn seed_windows_cache(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_cache_scope (run_id, scope, base_scope, default_scope)
    #|VALUES (1, 'v10:refs/pull/1/merge', 'v10:refs/heads/main', 'v10:refs/heads/main')
  client.execute(sql)
}

///|
pub async fn seed_windows_job(
  client : @database.Database,
  job_key : String,
  ordinal : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job (run_id, job_key, ordinal, status)
    #|VALUES (1, $1, $2, 'queued')
  client.execute(sql, params=[job_key, ordinal])
}

///|
pub async fn job_id_for_key(
  client : @database.Database,
  job_id : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job
    #|WHERE job_key = $1
  client.query_one(sql, params=[job_id]).get_name("id")
}

///|
pub async fn add_job_label(
  client : @database.Database,
  id : Int64,
  label : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_label (job_id, label)
    #|VALUES ($1, $2)
  client.execute(sql, params=[id, label])
}

///|
pub async fn successful_job_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_job
    #|WHERE status = 'completed'
    #|  AND conclusion = 'success'
  client.query_one(sql).get_name("count")
}

///|
pub async fn ready_file_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_artifact
    #|WHERE kind = 'artifact'
    #|  AND state = 'ready'
    #|  AND name = 'SeekMoon-windows-x64'
  client.query_one(sql).get_name("count")
}

///|
pub async fn ready_cache_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_cache
    #|WHERE state = 'ready'
  client.query_one(sql).get_name("count")
}

///|
pub struct AttemptLogsRow {
  content : String
}

///|
pub async fn attempt_logs(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Array[AttemptLogsRow] {
  let sql =
    // language = SQL
    #|SELECT content
    #|FROM pipeline_log_chunk
    #|WHERE attempt_id = $1
  client
  .query_all(sql, params=[attempt_id.0])
  .map(row => { content: row.get_name("content"), })
}

///|
pub struct JobOutputsRow {
  outputs_json : String
}

///|
pub async fn job_outputs(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Array[JobOutputsRow] {
  let sql =
    // language = SQL
    #|SELECT outputs_json
    #|FROM pipeline_job_output
    #|WHERE attempt_id = $1
  client
  .query_all(sql, params=[attempt_id.0])
  .map(row => { outputs_json: row.get_name("outputs_json"), })
}

///|
pub async fn run_repository(
  client : @database.Database,
  run_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT repository_id
    #|FROM pipeline_run
    #|WHERE id = $1
  client.query_one(sql, params=[run_id]).get_name("repository_id")
}

///|
pub async fn hide_provider_labels(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE pipeline_provider_label RENAME TO unavailable_provider_label
  client.batch_execute(sql)
}

///|
pub async fn exhaust_dependency_requests(
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_dependency_runtime
    #|SET requests = 4095
    #|WHERE token_hash = $1
  client.execute(sql, params=[token_hash])
}

///|
pub async fn blocked_writers(tx : @database.DbTransaction) -> Int64 {
  let sql =
    // language = SQL
    #|WITH RECURSIVE blocked(pid) AS (
    #|  SELECT pg_backend_pid()
    #|  UNION
    #|  SELECT l.pid FROM pg_locks l JOIN blocked b ON b.pid = ANY(pg_blocking_pids(l.pid))
    #|  WHERE NOT l.granted
    #|)
    #|SELECT count(*) - 1 AS n FROM blocked
  tx.query_one(sql).get_name("n")
}

///|
pub async fn hold_runner_group(
  tx : @database.DbTransaction,
  name : String,
) -> Unit {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_runner_group WHERE name = $1 FOR UPDATE
  ignore(tx.query_one(sql, params=[name]))
}

///|
pub async fn fill_variable_quota(pool : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_variable(repository_id, name, value)
    #|SELECT 1, 'KEY_' || i, '' FROM generate_series(1,499) i
  ignore(pool.execute(sql))
}

///|
pub async fn mark_reconciliation_page(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_reconciliation SET after_id = 1, upper_id = 1
  client.batch_execute(sql)
}

///|
pub async fn scheduling_state(
  client : @database.Database,
) -> (Int64, Int64, Int64) {
  let sql =
    // language = SQL
    #|SELECT after_id,
    #| (SELECT count(*) FROM pipeline_job WHERE status = 'waiting') AS waiting,
    #| (SELECT count(*) FROM pipeline_job_attempt WHERE status = 'leased') AS leased
    #|FROM pipeline_reconciliation
  let row = client.query_one(sql)
  (row.get_name("after_id"), row.get_name("waiting"), row.get_name("leased"))
}

///|
pub async fn block_policy_reconciliation(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE pipeline_reconciliation ADD CONSTRAINT block_page CHECK (after_id <> 0)
  client.batch_execute(sql)
}

///|
pub async fn restore_reconciliation_and_block_audit(
  client : @database.Database,
) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE pipeline_reconciliation DROP CONSTRAINT block_page;
    #|ALTER TABLE repository_audit ADD CONSTRAINT block_audit CHECK (kind <> 'deployment_environment_saved') NOT VALID
  client.batch_execute(sql)
}

///|
/// Leave the previous state visible to preflight reads while the transaction
/// holds the row the configuration writer must lock.
pub async fn change_config_access(
  tx : @database.DbTransaction,
  change : String,
) -> Unit {
  let demote =
    // language = SQL
    #|UPDATE team_member SET role = 'member' WHERE team_id = 1 AND user_id = 1
  let disable =
    // language = SQL
    #|UPDATE "user" SET status = 'disabled' WHERE id = 1
  let hold_member =
    // language = SQL
    #|SELECT role FROM team_member WHERE team_id = 1 AND user_id = 1 FOR UPDATE
  let transfer =
    // language = SQL
    #|UPDATE repository SET team_id = 3 WHERE id = $1
  let replace =
    // language = SQL
    #|INSERT INTO repository (team_id, name) VALUES (1, 'demo')
  match change {
    "demote" => ignore(tx.execute(demote))
    "disable" => ignore(tx.execute(disable))
    "revoke_admin" => ignore(tx.execute(revoke_admin_sql))
    "transfer" | "reuse" => {
      // Release the membership wait into a fresh lookup of the original path.
      ignore(tx.query_one(hold_member))
      ignore(tx.execute(transfer, params=[1L]))
      if change == "reuse" {
        ignore(tx.execute(replace))
      }
    }
    "move_source" => ignore(tx.execute(transfer, params=[2L]))
    _ => fail("unknown configuration access change")
  }
}

///|
pub async fn demo_variable(client : @database.Database) -> (String, Int64) {
  let sql =
    // language = SQL
    #|SELECT value, version FROM repository_variable WHERE repository_id = 1
  let row = client.query_one(sql)
  (row.get_name("value"), row.get_name("version"))
}

///|
pub async fn dependency_grant_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n FROM pipeline_dependency_grant
  client.query_one(sql).get_name("n")
}

///|
pub async fn hold_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Unit {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_job_attempt WHERE id = $1 FOR UPDATE
  ignore(tx.query_one(sql, params=[id.0]))
}

///|
pub async fn hold_check_run(tx : @database.DbTransaction, id : Int64) -> Unit {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_check_run WHERE id = $1 FOR UPDATE
  ignore(tx.query_one(sql, params=[id]))
}

///|
pub async fn seed_api_grants(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
  execution_id : String,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_api_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|SELECT 'seed-api-' || ($1::bigint)::text || '-' || i::text, $1, $2, $3
    #|FROM generate_series(1, $4) AS i
  ignore(
    client.execute(sql, params=[attempt_id.0, execution_id, expires_ms, count]),
  )
}

///|
pub async fn api_grant_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_api_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn seed_dependency_grants(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
  execution_id : String,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_dependency_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|SELECT 'seed-dep-' || ($1::bigint)::text || '-' || i::text, $1, $2, $3
    #|FROM generate_series(1, $4) AS i
  ignore(
    client.execute(sql, params=[attempt_id.0, execution_id, expires_ms, count]),
  )
}

///|
pub async fn dependency_runtime_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_dependency_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn set_dependency_requests(
  client : @database.Database,
  token_hash : String,
  count : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_dependency_runtime
    #|SET requests = $2
    #|WHERE token_hash = $1
  client.execute(sql, params=[token_hash, count])
}

///|
pub async fn dependency_request_sum(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(requests)::bigint, 0) AS n
    #|FROM pipeline_dependency_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}
