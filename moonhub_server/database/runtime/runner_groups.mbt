///|
pub async fn group_labels(
  tx : @database.DbTransaction,
  provider : Int64,
) -> Array[ProviderLabel] {
  let sql =
    // language = SQL
    #|SELECT label
    #|FROM pipeline_provider_label
    #|WHERE provider_id = $1
    #|  AND label IN ('linux', 'windows', 'macos')
  tx.query_all(sql, params=[provider]).map(decode_provider_label)
}

///|
pub struct GroupRecord {
  id : Int64
  name : String
  revision : Int64
}

///|
fn decode_group_record(row : @pgclient.Row) -> GroupRecord raise {
  {
    id: row.get_name("id"),
    name: row.get_name("name"),
    revision: row.get_name("revision"),
  }
}

///|
pub async fn runner_groups(client : @database.Database) -> Array[GroupRecord] {
  let sql =
    // language = SQL
    #|SELECT id, name, revision
    #|FROM pipeline_runner_group
    #|ORDER BY name
  client.query_all(sql).map(decode_group_record)
}

///|
pub struct GroupProvider {
  provider_id : Int64
}

///|
fn decode_group_provider(row : @pgclient.Row) -> GroupProvider raise {
  { provider_id: row.get_name("provider_id"), }
}

///|
pub async fn group_providers(
  client : @database.Database,
  id : Int64,
) -> Array[GroupProvider] {
  let sql =
    // language = SQL
    #|SELECT provider_id
    #|FROM pipeline_runner_group_provider
    #|WHERE group_id = $1
    #|ORDER BY provider_id
  client.query_all(sql, params=[id]).map(decode_group_provider)
}

///|
pub struct GroupRepository {
  name : String
}

///|
fn decode_group_repository(row : @pgclient.Row) -> GroupRepository raise {
  { name: row.get_name("name"), }
}

///|
pub async fn group_repositories(
  client : @database.Database,
  id : Int64,
) -> Array[GroupRepository] {
  let sql =
    // language = SQL
    #|SELECT n.name_key || '/' || r.name AS name
    #|FROM pipeline_runner_group_repository g
    #|JOIN repository r ON r.id = g.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE g.group_id = $1
    #|ORDER BY name
  client.query_all(sql, params=[id]).map(decode_group_repository)
}

///|
pub struct GroupVersion {
  revision : Int64
  id : Int64
}

///|
fn decode_group_version(row : @pgclient.Row) -> GroupVersion raise {
  { revision: row.get_name("revision"), id: row.get_name("id"), }
}

///|
pub async fn group_named(
  tx : @database.DbTransaction,
  name : String,
) -> GroupVersion? {
  let sql =
    // language = SQL
    #|SELECT id, revision
    #|FROM pipeline_runner_group
    #|WHERE name = $1 FOR UPDATE
  tx.query_opt(sql, params=[name]).map(decode_group_version)
}

///|
pub async fn lock_claim_group(
  tx : @database.DbTransaction,
  name : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_runner_group WHERE name = $1 FOR SHARE SKIP LOCKED
  tx.query_opt(sql, params=[name]) is Some(_)
}

///|
pub async fn group_count(tx : @database.DbTransaction) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_runner_group
  tx.query_one(sql).get_name("count")
}

///|
pub async fn insert_group(tx : @database.DbTransaction, name : String) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_runner_group (name)
    #|VALUES ($1)
    #|RETURNING id
  tx.query_one(sql, params=[name]).get_name("id")
}

///|
pub async fn available_provider(
  tx : @database.DbTransaction,
  provider : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE id = $1
    #|  AND revoked = FALSE
  tx.query_opt(sql, params=[provider]).map(_ => ())
}

///|
pub async fn clear_group_providers(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_runner_group_provider
    #|WHERE group_id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn clear_group_repositories(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_runner_group_repository
    #|WHERE group_id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn add_group_provider(
  tx : @database.DbTransaction,
  id : Int64,
  provider : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_runner_group_provider (group_id, provider_id)
    #|VALUES ($1, $2)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[id, provider])
}

///|
pub async fn add_group_repository(
  tx : @database.DbTransaction,
  id : Int64,
  repo : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_runner_group_repository (group_id, repository_id)
    #|VALUES ($1, $2)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[id, repo.0])
}

///|
pub async fn advance_group(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_runner_group
    #|SET revision = revision + 1
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn cancel_group_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE status <> 'completed'
    #|  AND job_id IN (
    #|    SELECT job_id
    #|    FROM pipeline_job_runner_group
    #|    WHERE group_name = $2
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_job_group allowed
    #|    WHERE allowed.job_id = pipeline_job_attempt.job_id
    #|      AND allowed.provider_id = pipeline_job_attempt.provider_id
    #|  )
  tx.execute(sql, params=[now, name])
}
