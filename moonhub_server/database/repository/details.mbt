///|
pub struct Details {
  id : @domain.RepositoryId
  team_id : Int64
  visibility : String
  ready : Bool
  transfer_id : Int64?
  status : String?
}

///|
pub async fn details(
  client : @database.Database,
  owner : String,
  name : String,
) -> Details? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.team_id, r.visibility, r.ready, j.status,
    #|  x.repository_id AS transfer_id
    #|FROM repository AS r
    #|JOIN team AS t ON t.id = r.team_id
    #|LEFT JOIN repository_job AS j ON j.repository_id = r.id
    #|LEFT JOIN repository_transfer AS x ON x.repository_id = r.id
    #|WHERE t.name_key = $1
    #|  AND r.name = $2
  client
  .query_opt(sql, params=[owner, name])
  .map(row => Details::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    visibility: row.get_name("visibility"),
    ready: row.get_name("ready"),
    transfer_id: row.get_name("transfer_id"),
    status: row.get_name("status"),
  })
}
