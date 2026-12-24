///|
#derive(Debug, ToJson)
pub(all) struct DeploymentEnvironment {
  id : Int64
  name : String
  version : Int64
  reviewers : Array[Int64]
  reviewer_names : Array[String]
  reviewer_users : Array[(Int64, String)]
  variables : Map[String, String]
  variable_versions : Map[String, Int64]
  secrets : Map[String, Int64]
}

///|
pub async fn environments(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[DeploymentEnvironment] {
  let select_repository_deployment_environment_sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|ORDER BY name
  let list_environment_variables_sql =
    // language = SQL
    #|SELECT name, value, version
    #|FROM deployment_environment_variable
    #|WHERE environment_id = $1
    #|ORDER BY name
  let select_reviewers_sql =
    // language = SQL
    #|SELECT id, name_key, display_name
    #|FROM "user"
    #|WHERE id IN (
    #|  SELECT CAST(value AS BIGINT)
    #|  FROM jsonb_array_elements_text($1::text::jsonb)
    #|)
    #|ORDER BY name_key
  let select_deployment_environment_secret_sql =
    // language = SQL
    #|SELECT name, version
    #|FROM deployment_environment_secret
    #|WHERE environment_id = $1
  let rows = client.query_all(select_repository_deployment_environment_sql, params=[
    repository_id.0,
  ])
  [
    for row in rows => {
      let id : Int64 = row.get_name("id")
      let variables : Map[String, String] = Map([])
      let variable_versions : Map[String, Int64] = Map([])
      for value in client.query_all(list_environment_variables_sql, params=[id]) {
        let name : String = value.get_name("name")
        variables[name] = value.get_name("value")
        variable_versions[name] = value.get_name("version")
      }
      let users = client.query_all(select_reviewers_sql, params=[
        (row.get_name("reviewers_json") : String),
      ])
      let secrets : Map[String, Int64] = Map([])
      for
        value in client.query_all(select_deployment_environment_secret_sql, params=[
          id,
        ]) {
        secrets[value.get_name("name")] = value.get_name("version")
      }
      {
        id,
        name: row.get_name("name"),
        version: row.get_name("version"),
        reviewers: @json.from_json(
          @json.parse((row.get_name("reviewers_json") : String)),
        ),
        reviewer_names: users.map(user => user.get_name("name_key")),
        reviewer_users: users.map(user => {
          (user.get_name("id"), user.get_name("display_name"))
        }),
        variables,
        variable_versions,
        secrets,
      }
    }
  ]
}

///|

///|
pub async fn valid_reviewer(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  reviewer : Int64,
) -> Bool {
  tx.query_opt(select_user_sql, params=[repository_id.0, reviewer]) is Some(_)
}

///|
pub struct EnvironmentVersion {
  id : Int64
  version : Int64
}

///|
pub async fn environment_version(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
) -> EnvironmentVersion? {
  let sql =
    // language = SQL
    #|SELECT id, version
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|  AND name = $2
  tx
  .query_opt(sql, params=[repository_id.0, name])
  .map(row => { id: row.get_name("id"), version: row.get_name("version"), })
}

///|
pub async fn update_reviewers(
  tx : @database.DbTransaction,
  reviewers : Array[Int64],
  id : Int64,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_deployment_environment
    #|SET reviewers_json = $1,
    #|  version = version + 1
    #|WHERE id = $2 AND version = $3
  tx.execute(sql, params=[ToJson::to_json(reviewers).stringify(), id, version])
}

///|
pub async fn cancel_environment_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE status <> 'completed'
    #|  AND job_id IN (
    #|    SELECT job_id
    #|    FROM pipeline_job_deployment
    #|    WHERE environment_id = $2
    #|  )
  tx.execute(sql, params=[now, id])
}

///|
pub async fn release_environment_slots(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_concurrency_slot
    #|WHERE job_id IN (
    #|  SELECT j.id
    #|  FROM pipeline_job j
    #|  JOIN pipeline_job_deployment d ON d.job_id = j.id
    #|  WHERE d.environment_id = $1
    #|    AND j.status = 'queued'
    #|)
  tx.execute(sql, params=[id])
}

///|
pub async fn reset_environment_jobs(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
    #|WHERE status = 'queued'
    #|  AND id IN (
    #|    SELECT job_id
    #|    FROM pipeline_job_deployment
    #|    WHERE environment_id = $1
    #|  )
  tx.execute(sql, params=[id])
}

///|
pub async fn environment_count(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
  let row = tx.query_one(sql, params=[repository_id.0])
  row.get_name("n")
}

///|
pub async fn insert_environment(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  reviewers : Array[Int64],
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_deployment_environment (repository_id, name, reviewers_json)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[
    repository_id.0,
    name,
    ToJson::to_json(reviewers).stringify(),
  ])
}

///|
pub async fn find_environment_version(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  version : Int64,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|  AND name = $2
    #|  AND version = $3
  tx
  .query_opt(sql, params=[repository_id.0, name, version])
  .map(row => row.get_name("id"))
}

///|
pub async fn cancel_environment_jobs(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET
    #|  status = 'completed',
    #|  conclusion = 'cancelled',
    #|  scheduling_error = 'Deployment environment was deleted'
    #|WHERE status IN ('waiting', 'queued')
    #|  AND id IN (
    #|    SELECT job_id
    #|    FROM pipeline_job_deployment
    #|    WHERE environment_id = $1
    #|  )
  tx.execute(sql, params=[id])
}

///|
pub async fn delete_environment(
  tx : @database.DbTransaction,
  id : Int64,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_deployment_environment
    #|WHERE id = $1 AND version = $2
  tx.execute(sql, params=[id, version])
}

///|
pub async fn find_environment(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|  AND name = $2
  tx
  .query_opt(sql, params=[repository_id.0, name])
  .map(row => row.get_name("id"))
}

///|
fn environment_value_table(secret : Bool) -> String {
  if secret {
    "deployment_environment_secret"
  } else {
    "deployment_environment_variable"
  }
}

///|
pub async fn environment_value_version(
  tx : @database.DbTransaction,
  id : Int64,
  name : String,
  secret : Bool,
) -> Int64? {
  let table = environment_value_table(secret)
  let sql =
    // language = SQL
    #|SELECT version
    $|FROM \{table}
    #|WHERE environment_id = $1
    #|  AND name = $2
  tx.query_opt(sql, params=[id, name]).map(row => row.get_name("version"))
}

///|
pub async fn count_other_values(
  tx : @database.DbTransaction,
  id : Int64,
  name : String,
  secret : Bool,
) -> Int64 {
  let table = environment_value_table(secret)
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    $|FROM \{table}
    #|WHERE environment_id = $1
    #|  AND name <> $2
  let row = tx.query_one(sql, params=[id, name])
  row.get_name("n")
}

///|
pub async fn save_environment_value(
  tx : @database.DbTransaction,
  id : Int64,
  name : String,
  value : String,
  secret : Bool,
  version : Int64,
) -> Int32 {
  let table = environment_value_table(secret)
  let create =
    // language = SQL
    $|INSERT INTO \{table} (environment_id, name, value)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT DO NOTHING
  let update =
    // language = SQL
    $|UPDATE \{table} SET value = $3, version = DEFAULT
    #|WHERE environment_id = $1 AND name = $2 AND version = $4
  if version == 0L {
    tx.execute(create, params=[id, name, value])
  } else {
    tx.execute(update, params=[id, name, value, version])
  }
}

///|
pub async fn delete_environment_value(
  tx : @database.DbTransaction,
  id : Int64,
  name : String,
  secret : Bool,
  version : Int64,
) -> Int32 {
  let table = environment_value_table(secret)
  let sql =
    // language = SQL
    $|DELETE FROM \{table}
    #|WHERE environment_id = $1
    #|  AND name = $2 AND version = $3
  tx.execute(sql, params=[id, name, version])
}

///|
pub struct EnvironmentValue {
  name : String
  value : String
}

///|
pub async fn environment_variables(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[EnvironmentValue] {
  tx
  .query_all(select_deployment_environment_variable_sql, params=[id])
  .map(row => { name: row.get_name("name"), value: row.get_name("value"), })
}
