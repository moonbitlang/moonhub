///|
pub async fn find_name(
  client : @database.Database,
  team_id : Int64,
  name : String,
) -> Unit? {
  client
  .query_opt("SELECT id FROM repository WHERE team_id = $1 AND name = $2", params=[
    team_id, name,
  ])
  .map(_ => ())
}

///|
pub async fn register(
  client : @database.Database,
  team_id : Int64,
  name : String,
  visibility : String,
) -> Int32 {
  client.execute(
    "INSERT INTO repository (team_id, name, visibility) VALUES ($1, $2, $3)",
    params=[team_id, name, visibility],
  )
}
