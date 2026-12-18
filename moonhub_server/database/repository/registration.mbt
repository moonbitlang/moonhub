///|
pub async fn find_name(
  client : @database.DbClient,
  team_id : Int64,
  name : String,
) -> Unit? {
  client
  .query_opt("SELECT id FROM repository WHERE team_id = ? AND name = ?", params=[
    team_id, name,
  ])
  .map(_ => ())
}

///|
pub async fn register(
  client : @database.DbClient,
  team_id : Int64,
  name : String,
  visibility : String,
) -> Int32 {
  client.execute(
    "INSERT INTO repository (team_id, name, visibility) VALUES (?, ?, ?)",
    params=[team_id, name, visibility],
  )
}
