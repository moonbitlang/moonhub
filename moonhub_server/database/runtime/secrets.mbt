///|
#derive(Debug)
pub(all) struct RepositorySecret {
  name : String
  branch : String
  workflow_path : String
  version : Int64
  created_at : String
  updated_at : String
}

///|
pub async fn list_secrets(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RepositorySecret] {
  client
  .query_all(
    "SELECT name, branch, workflow_path, version, created_at, updated_at FROM repository_secret WHERE repository_id = $1 ORDER BY name",
    params=[repository_id.0],
  )
  .map(row => secret_metadata(row))
}

///|
pub struct StoredSecret {
  version : Int64
  value : String
}

///|
pub async fn find_secret(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
) -> StoredSecret? {
  tx
  .query_opt(
    "SELECT version, value FROM repository_secret WHERE repository_id = $1 AND name = $2",
    params=[repository_id.0, name],
  )
  .map(row => {
    version: row.get_name("version"),
    value: row.get_name("value"),
  })
}

///|
pub async fn secret_count(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let row = tx.query_one(
    "SELECT COUNT(*) AS total FROM repository_secret WHERE repository_id = $1",
    params=[repository_id.0],
  )
  row.get_name("total")
}

///|
pub async fn save_secret(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  value : String,
  branch : String,
  workflow_path : String,
) -> RepositorySecret {
  let row = tx.query_one(
    "INSERT INTO repository_secret (repository_id, name, value, branch, workflow_path) VALUES ($1, $2, $3, $4, $5) ON CONFLICT(repository_id, name) DO UPDATE SET value = excluded.value, branch = excluded.branch, workflow_path = excluded.workflow_path, version = excluded.version, updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') RETURNING name, branch, workflow_path, version, created_at, updated_at",
    params=[repository_id.0, name, value, branch, workflow_path],
  )
  secret_metadata(row)
}

///|
pub async fn delete_secret(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  version : Int64,
) -> Int32 {
  tx.execute(
    "DELETE FROM repository_secret WHERE repository_id = $1 AND name = $2 AND version = $3",
    params=[repository_id.0, name, version],
  )
}

///|
pub async fn secret_policy_matches(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  branch : String,
  workflow_path : String,
) -> Bool {
  tx.query_opt(
    "SELECT name FROM repository_secret WHERE repository_id = $1 AND name = $2 AND branch = $3 AND workflow_path = $4",
    params=[repository_id.0, name, branch, workflow_path],
  )
  is Some(_)
}

///|
pub async fn secret_step_running(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
  step_id : String,
) -> Bool {
  tx.query_opt(
    "SELECT step_id FROM pipeline_step WHERE attempt_id = $1 AND step_id = $2 AND state = 'running'",
    params=[attempt_id.0, step_id],
  )
  is Some(_)
}

///|
pub async fn secret_run(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> SecretRun {
  let row = tx.query_one("SELECT * FROM pipeline_current_run WHERE id = $1", params=[
    run_id.0,
  ])
  {
    context: (row.get_name("context_json") : String?).map(
      @workflow.parse_run_context,
    ),
    merge_check_id: row.get_name("merge_check_id"),
    source_branch: row.get_name("source_branch"),
    workflow_path: row.get_name("workflow_path"),
  }
}

///|
pub struct SecretRun {
  context : @workflow.RunContext?
  merge_check_id : Int64?
  source_branch : String
  workflow_path : String
}

///|
pub struct EnvironmentSecret {
  value : String
  environment_id : Int64
}

///|
pub async fn environment_secret(
  tx : @database.DbTransaction,
  job_id : JobId,
  name : String,
) -> EnvironmentSecret? {
  tx
  .query_opt(
    "SELECT s.value,d.environment_id FROM pipeline_job_deployment d JOIN pipeline_deployment_admission allowed ON allowed.job_id=d.job_id JOIN deployment_environment_secret s ON s.environment_id=d.environment_id WHERE d.job_id=$1 AND s.name=$2",
    params=[job_id.0, name],
  )
  .map(row => {
    value: row.get_name("value"),
    environment_id: row.get_name("environment_id"),
  })
}

///|
pub struct DeliveredSecret {
  value : String
  source_environment_id : Int64
}

///|
pub async fn delivered_secret(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
  step_id : String,
  variable : String,
) -> DeliveredSecret? {
  tx
  .query_opt(
    "SELECT value,source_environment_id FROM pipeline_secret_delivery WHERE attempt_id = $1 AND step_id = $2 AND env_name = $3",
    params=[attempt_id.0, step_id, variable],
  )
  .map(row => {
    value: row.get_name("value"),
    source_environment_id: row.get_name("source_environment_id"),
  })
}

///|
pub async fn repository_secret(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
) -> String {
  let row = tx.query_one(
    "SELECT value FROM repository_secret WHERE repository_id=$1 AND name=$2",
    params=[repository_id.0, name],
  )
  row.get_name("value")
}

///|
pub async fn secret_delivery_bytes(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let row = tx.query_one(
    "SELECT COALESCE(SUM(octet_length(value)), 0) AS total FROM pipeline_secret_delivery WHERE attempt_id = $1",
    params=[attempt_id.0],
  )
  row.get_name("total")
}

///|
pub async fn record_delivery(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
  step_id : String,
  variable : String,
  value : String,
  source_environment_id : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_secret_delivery (attempt_id, step_id, env_name, value, source_environment_id) VALUES ($1, $2, $3, $4, $5)",
    params=[attempt_id.0, step_id, variable, value, source_environment_id],
  )
}

///|
fn secret_metadata(row : @pgclient.Row) -> RepositorySecret raise {
  {
    name: row.get_name("name"),
    branch: row.get_name("branch"),
    workflow_path: row.get_name("workflow_path"),
    version: row.get_name("version"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}
