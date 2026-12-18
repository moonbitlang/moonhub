///|
pub struct Name {
  owner : String
  name : String
}

///|
pub async fn local_name(client : @database.DbClient, id : Int64) -> Name? {
  client
  .query_opt(
    "SELECT t.name_key AS owner, r.name FROM repository AS r JOIN team AS t ON t.id = r.team_id WHERE r.id = ? AND r.ready = 1",
    params=[id],
  )
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub struct Identifier {
  id : Int64
}

///|
pub async fn local_id(
  client : @database.DbClient,
  owner : String,
  name : String,
) -> Identifier? {
  client
  .query_opt(
    "SELECT r.id FROM repository AS r JOIN team AS t ON t.id = r.team_id WHERE t.name_key = ? AND r.name = ? AND r.ready = 1",
    params=[owner, name],
  )
  .map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub async fn pin_local(
  client : @database.DbClient,
  id : Int64,
  source_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET source_kind = 'local', source_repository_id = ? WHERE repository_id = ?",
    params=[id, source_id],
  )
}

///|
pub async fn pin_external(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_job SET source_kind = 'external' WHERE repository_id = ?",
    params=[id],
  )
}
