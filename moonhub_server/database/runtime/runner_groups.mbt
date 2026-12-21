///|
pub async fn group_labels(
  tx : @database.DbTransaction,
  provider : Int64,
) -> Array[ProviderLabel] {
  tx
  .query_all(
    "SELECT label FROM pipeline_provider_label WHERE provider_id=$1 AND label IN ('linux','windows','macos')",
    params=[provider],
  )
  .map(decode_provider_label)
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
  client
  .query_all("SELECT id,name,revision FROM pipeline_runner_group ORDER BY name")
  .map(decode_group_record)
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
  client
  .query_all(
    "SELECT provider_id FROM pipeline_runner_group_provider WHERE group_id=$1 ORDER BY provider_id",
    params=[id],
  )
  .map(decode_group_provider)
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
  client
  .query_all(
    "SELECT t.name_key || '/' || r.name AS name FROM pipeline_runner_group_repository g JOIN repository r ON r.id=g.repository_id JOIN team t ON t.id=r.team_id WHERE g.group_id=$1 ORDER BY name",
    params=[id],
  )
  .map(decode_group_repository)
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
  tx
  .query_opt("SELECT id,revision FROM pipeline_runner_group WHERE name=$1", params=[
    name,
  ])
  .map(decode_group_version)
}

///|
pub async fn group_count(tx : @database.DbTransaction) -> Int64 {
  tx
  .query_one("SELECT COUNT(*) AS count FROM pipeline_runner_group")
  .get_name("count")
}

///|
pub async fn insert_group(tx : @database.DbTransaction, name : String) -> Int64 {
  tx
  .query_one(
    "INSERT INTO pipeline_runner_group(name) VALUES($1) RETURNING id",
    params=[name],
  )
  .get_name("id")
}

///|
pub async fn available_provider(
  tx : @database.DbTransaction,
  provider : Int64,
) -> Unit? {
  tx
  .query_opt("SELECT id FROM pipeline_provider WHERE id=$1 AND revoked=FALSE", params=[
    provider,
  ])
  .map(_ => ())
}

///|
pub async fn clear_group_providers(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_runner_group_provider WHERE group_id=$1", params=[
    id,
  ])
}

///|
pub async fn clear_group_repositories(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_runner_group_repository WHERE group_id=$1", params=[
    id,
  ])
}

///|
pub async fn add_group_provider(
  tx : @database.DbTransaction,
  id : Int64,
  provider : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_runner_group_provider(group_id,provider_id) VALUES($1,$2) ON CONFLICT DO NOTHING",
    params=[id, provider],
  )
}

///|
pub async fn add_group_repository(
  tx : @database.DbTransaction,
  id : Int64,
  repo : @ids.RepositoryId,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_runner_group_repository(group_id,repository_id) VALUES($1,$2) ON CONFLICT DO NOTHING",
    params=[id, repo.0],
  )
}

///|
pub async fn advance_group(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE pipeline_runner_group SET revision=revision+1 WHERE id=$1",
    params=[id],
  )
}

///|
pub async fn cancel_group_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  name : String,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms=COALESCE(cancel_at_ms,$1) WHERE status<>'completed' AND job_id IN (SELECT job_id FROM pipeline_job_runner_group WHERE group_name=$2) AND NOT EXISTS (SELECT 1 FROM pipeline_provider_job_group allowed WHERE allowed.job_id=pipeline_job_attempt.job_id AND allowed.provider_id=pipeline_job_attempt.provider_id)",
    params=[now, name],
  )
}
