///|
pub(all) struct CollaboratorRow {
  user_id : @domain.UserId
  username : String
  display_name : String
  role : String
  created_at : String
}

///|
pub async fn list_collaborators(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[CollaboratorRow] {
  let sql =
    // language = SQL
    #|SELECT u.id AS user_id, u.name_key AS username, u.display_name,
    #|  rc.role, rc.created_at
    #|FROM repository_collaborator rc
    #|JOIN "user" u ON u.id = rc.user_id
    #|WHERE rc.repository_id = $1
    #|  AND u.status = 'active'
    #|ORDER BY CASE rc.role
    #|  WHEN 'maintain' THEN 0
    #|  WHEN 'write' THEN 1
    #|  ELSE 2
    #|END, u.name_key
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => CollaboratorRow::{
    user_id: @ids.Id::new(row.get_name("user_id")),
    username: row.get_name("username"),
    display_name: row.get_name("display_name"),
    role: row.get_name("role"),
    created_at: row.get_name("created_at"),
  })
}

///|
pub async fn find_active_collaborator_target(
  tx : @database.DbTransaction,
  username : String,
) -> (@domain.UserId, String, String)? {
  let sql =
    // language = SQL
    #|SELECT id, name_key, display_name
    #|FROM "user"
    #|WHERE name_key = $1
    #|  AND status = 'active'
  tx
  .query_opt(sql, params=[username])
  .map(row => {
    (
      @ids.Id::new(row.get_name("id")),
      row.get_name("name_key"),
      row.get_name("display_name"),
    )
  })
}

///|
pub async fn upsert_collaborator(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  user_id : @domain.UserId,
  role : String,
  added_by : @domain.UserId,
) -> String {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role, added_by_user_id)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (repository_id, user_id)
    #|DO UPDATE SET role = EXCLUDED.role, added_by_user_id = EXCLUDED.added_by_user_id
    #|RETURNING created_at
  tx
  .query_one(sql, params=[repository_id.0, user_id.0, role, added_by.0])
  .get_name("created_at")
}

///|
pub async fn delete_collaborator(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_collaborator
    #|WHERE repository_id = $1
    #|  AND user_id = $2
  tx.execute(sql, params=[repository_id.0, user_id.0])
}

///|
pub async fn clear_collaborators(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_collaborator
    #|WHERE repository_id = $1
  tx.execute(sql, params=[repository_id.0])
}
