///|
pub async fn delegation_target(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  owner : String,
  name : String,
  admin : Bool,
  permission : String,
) -> @domain.RepositoryId? {
  tx
  .query_opt(
    (
      #|SELECT r.id FROM repository r
      #|JOIN team t ON t.id = r.team_id
      #|LEFT JOIN team_member m ON m.team_id = t.id AND m.user_id = ?
      #|WHERE t.name_key = ? AND r.name = ? AND r.ready = 1
      #|  AND (? = 1 OR m.role IN ('owner', 'admin', 'member') OR (? = 'read' AND r.visibility = 'public'))
    ),
    params=[user_id, owner, name, if admin { 1L } else { 0L }, permission],
  )
  .map(row => row.get_name("id"))
}

///|
pub async fn requested_expiry(
  tx : @database.DbTransaction,
  minutes : Int64,
) -> String {
  let row = tx.query_one("SELECT datetime('now', ?) AS expiry", params=[
    "+\{minutes} minutes",
  ])
  row.get_name("expiry")
}

///|
pub async fn insert_repository_token(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  name : String,
  token_hash : String,
  permission : String,
  expires_at : String,
) -> Int64 {
  let row = tx.query_one(
    "INSERT INTO access_token(user_id, name, token_hash, permission, expires_at) VALUES (?, ?, ?, ?, ?) RETURNING id",
    params=[user_id, name, token_hash, permission, expires_at],
  )
  row.get_name("id")
}

///|
pub async fn record_delegation(
  tx : @database.DbTransaction,
  id : Int64,
  parent_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute(
    "INSERT INTO delegated_access_token(token_id, parent_token_id, repository_id) VALUES (?, ?, ?)",
    params=[id, parent_id, repository_id],
  )
}

///|
pub async fn matches_repository(
  reader : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  owner : String,
  name : String,
) -> Bool {
  reader.query_opt(
    (
      #|SELECT r.id FROM repository r JOIN team t ON t.id = r.team_id
      #|WHERE r.id = ? AND t.name_key = ? AND r.name = ? AND r.ready = 1
    ),
    params=[repository_id, owner, name],
  )
  is Some(_)
}
