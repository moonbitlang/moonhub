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
  let sql =
    // language = SQL
    #|SELECT name, branch, workflow_path, version,
    #|  created_at, updated_at
    #|FROM repository_secret
    #|WHERE repository_id = $1
    #|ORDER BY name
  client
  .query_all(sql, params=[repository_id.0])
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
  let sql =
    // language = SQL
    #|SELECT version, value
    #|FROM repository_secret
    #|WHERE repository_id = $1
    #|  AND name = $2
  tx
  .query_opt(sql, params=[repository_id.0, name])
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
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS total
    #|FROM repository_secret
    #|WHERE repository_id = $1
  let row = tx.query_one(sql, params=[repository_id.0])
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
  version : Int64,
) -> RepositorySecret? {
  let create =
    // language = SQL
    #|INSERT INTO repository_secret (repository_id, name, value, branch, workflow_path)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT DO NOTHING
    #|RETURNING name, branch, workflow_path, version, created_at, updated_at
  let update =
    // language = SQL
    #|UPDATE repository_secret
    #|SET value = $3, branch = $4, workflow_path = $5, version = DEFAULT,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE repository_id = $1 AND name = $2 AND version = $6
    #|RETURNING name, branch, workflow_path, version, created_at, updated_at
  let row = if version == 0L {
    tx.query_opt(create, params=[
      repository_id.0,
      name,
      value,
      branch,
      workflow_path,
    ])
  } else {
    tx.query_opt(update, params=[
      repository_id.0,
      name,
      value,
      branch,
      workflow_path,
      version,
    ])
  }
  row.map(secret_metadata)
}

///|
pub async fn delete_secret(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_secret
    #|WHERE repository_id = $1
    #|  AND name = $2
    #|  AND version = $3
  tx.execute(sql, params=[repository_id.0, name, version])
}

///|
pub async fn secret_policy_matches(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  branch : String,
  workflow_path : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT name
    #|FROM repository_secret
    #|WHERE repository_id = $1
    #|  AND name = $2
    #|  AND branch = $3
    #|  AND workflow_path = $4
  tx.query_opt(sql, params=[repository_id.0, name, branch, workflow_path])
  is Some(_)
}

///|
pub async fn secret_step_running(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
  step_id : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT step_id
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND step_id = $2
    #|  AND state = 'running'
  tx.query_opt(sql, params=[attempt_id.0, step_id]) is Some(_)
}

///|
let current_run_by_id_sql : String =
  // language = SQL
  #|SELECT *
  #|FROM pipeline_current_run
  #|WHERE id = $1

///|
pub async fn secret_run(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> SecretRun {
  let row = tx.query_one(current_run_by_id_sql, params=[run_id.0])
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
  let sql =
    // language = SQL
    #|SELECT s.value, d.environment_id
    #|FROM pipeline_job_deployment d
    #|JOIN pipeline_deployment_admission allowed ON allowed.job_id = d.job_id
    #|JOIN deployment_environment_secret s ON s.environment_id = d.environment_id
    #|WHERE d.job_id = $1
    #|  AND s.name = $2
  tx
  .query_opt(sql, params=[job_id.0, name])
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
  let sql =
    // language = SQL
    #|SELECT value, source_environment_id
    #|FROM pipeline_secret_delivery
    #|WHERE attempt_id = $1
    #|  AND step_id = $2
    #|  AND env_name = $3
  tx
  .query_opt(sql, params=[attempt_id.0, step_id, variable])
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
  let sql =
    // language = SQL
    #|SELECT value
    #|FROM repository_secret
    #|WHERE repository_id = $1
    #|  AND name = $2
  let row = tx.query_one(sql, params=[repository_id.0, name])
  row.get_name("value")
}

///|
pub async fn secret_delivery_bytes(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(octet_length(value)), 0) AS total
    #|FROM pipeline_secret_delivery
    #|WHERE attempt_id = $1
  let row = tx.query_one(sql, params=[attempt_id.0])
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
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_secret_delivery (attempt_id, step_id, env_name, value, source_environment_id)
    #|VALUES ($1, $2, $3, $4, $5)
  tx.execute(sql, params=[
    attempt_id.0,
    step_id,
    variable,
    value,
    source_environment_id,
  ])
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

///|
#derive(Debug)
pub(all) struct TeamSecret {
  name : String
  visibility : String
  repositories : Array[String]
  branch : String
  workflow_path : String
  version : Int64
  created_at : String
  updated_at : String
}

///|
fn team_secret_metadata(
  row : @pgclient.Row,
  repositories : Array[String],
) -> TeamSecret raise {
  {
    name: row.get_name("name"),
    visibility: row.get_name("visibility"),
    repositories,
    branch: row.get_name("branch"),
    workflow_path: row.get_name("workflow_path"),
    version: row.get_name("version"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
pub async fn list_team_secrets(
  client : @database.Database,
  team_id : Int64,
) -> Array[TeamSecret] {
  let sql =
    // language = SQL
    #|SELECT name, visibility, branch, workflow_path, version, created_at, updated_at
    #|FROM organization_secret
    #|WHERE organization_id = $1
    #|ORDER BY name
  let repo_sql =
    // language = SQL
    #|SELECT osr.secret_name, r.name AS repo_name
    #|FROM organization_secret_repository osr
    #|JOIN repository r ON r.id = osr.repository_id
    #|WHERE osr.organization_id = $1
    #|  AND r.ready = TRUE
    #|ORDER BY osr.secret_name, r.name
  let repos_by_secret : Map[String, Array[String]] = Map([])
  for row in client.query_all(repo_sql, params=[team_id]) {
    let secret_name : String = row.get_name("secret_name")
    let repo_name : String = row.get_name("repo_name")
    match repos_by_secret.get(secret_name) {
      Some(items) => items.push(repo_name)
      None => repos_by_secret[secret_name] = [repo_name]
    }
  }
  client
  .query_all(sql, params=[team_id])
  .map(row => {
    let name : String = row.get_name("name")
    let repos = repos_by_secret.get(name).unwrap_or([])
    team_secret_metadata(row, repos)
  })
}

///|
pub async fn find_team_secret(
  tx : @database.DbTransaction,
  team_id : Int64,
  name : String,
) -> StoredSecret? {
  let sql =
    // language = SQL
    #|SELECT version, value
    #|FROM organization_secret
    #|WHERE organization_id = $1
    #|  AND name = $2
  tx
  .query_opt(sql, params=[team_id, name])
  .map(row => {
    version: row.get_name("version"),
    value: row.get_name("value"),
  })
}

///|
pub async fn team_secret_count(
  tx : @database.DbTransaction,
  team_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS total
    #|FROM organization_secret
    #|WHERE organization_id = $1
  tx.query_one(sql, params=[team_id]).get_name("total")
}

///|
pub async fn find_org_secret_repository_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
  repo_name : String,
) -> (@domain.RepositoryId, String)? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.organization_id = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
  tx
  .query_opt(sql, params=[organization_id, repo_name])
  .map(row => (@ids.Id::new(row.get_name("id")), row.get_name("name")))
}

///|
pub async fn save_team_secret(
  tx : @database.DbTransaction,
  team_id : Int64,
  name : String,
  value : String,
  version : Int64,
  visibility~ : String = "all",
  branch~ : String = "",
  workflow_path~ : String = "",
  repository_ids~ : Array[@domain.RepositoryId] = [],
  repository_names~ : Array[String] = [],
) -> TeamSecret? {
  let create =
    // language = SQL
    #|INSERT INTO organization_secret (organization_id, name, value, visibility, branch, workflow_path)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|ON CONFLICT DO NOTHING
    #|RETURNING name, visibility, branch, workflow_path, version, created_at, updated_at
  let update =
    // language = SQL
    #|UPDATE organization_secret
    #|SET value = $3, visibility = $4, branch = $5, workflow_path = $6, version = DEFAULT,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE organization_id = $1 AND name = $2 AND version = $7
    #|RETURNING name, visibility, branch, workflow_path, version, created_at, updated_at
  let row = if version == 0L {
    tx.query_opt(create, params=[
      team_id, name, value, visibility, branch, workflow_path,
    ])
  } else {
    tx.query_opt(update, params=[
      team_id, name, value, visibility, branch, workflow_path, version,
    ])
  }
  guard row is Some(row) else { return None }
  let clear_repos =
    // language = SQL
    #|DELETE FROM organization_secret_repository
    #|WHERE organization_id = $1
    #|  AND secret_name = $2
  ignore(tx.execute(clear_repos, params=[team_id, name]))
  if visibility == "selected" {
    let insert_repo =
      // language = SQL
      #|INSERT INTO organization_secret_repository (organization_id, secret_name, repository_id)
      #|VALUES ($1, $2, $3)
      #|ON CONFLICT DO NOTHING
    for repo_id in repository_ids {
      ignore(tx.execute(insert_repo, params=[team_id, name, repo_id.0]))
    }
  }
  let stored_names = if visibility == "selected" {
    repository_names
  } else {
    []
  }
  Some(team_secret_metadata(row, stored_names))
}

///|
pub async fn delete_team_secret(
  tx : @database.DbTransaction,
  team_id : Int64,
  name : String,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM organization_secret
    #|WHERE organization_id = $1
    #|  AND name = $2
    #|  AND version = $3
  tx.execute(sql, params=[team_id, name, version])
}

///|
pub async fn team_secret_for_repository(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  branch : String,
  workflow_path : String,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT os.value
    #|FROM organization_secret os
    #|JOIN namespace n ON n.organization_id = os.organization_id
    #|JOIN repository r ON r.namespace_id = n.id
    #|WHERE r.id = $1
    #|  AND os.name = $2
    #|  AND (os.branch = '' OR os.branch = $3)
    #|  AND (os.workflow_path = '' OR os.workflow_path = $4)
    #|  AND (
    #|    os.visibility = 'all'
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM organization_secret_repository osr
    #|      WHERE osr.organization_id = os.organization_id
    #|        AND osr.secret_name = os.name
    #|        AND osr.repository_id = r.id
    #|    )
    #|  )
  tx
  .query_opt(sql, params=[repository_id.0, name, branch, workflow_path])
  .map(r => r.get_name("value"))
}
