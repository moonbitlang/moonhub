///|
pub(all) struct UserProfile {
  name_key : String
  display_name : String
  email : String?
  time_zone : String?
}

///|
pub async fn user_profile(
  client : @database.DbClient,
  user_id : @domain.UserId,
) -> UserProfile? {
  client
  .query_opt(
    (
      #|SELECT name_key, display_name, email,
      #|  (SELECT time_zone FROM user_preferences WHERE user_id = "user".id) AS time_zone
      #|FROM "user"
      #|WHERE id = ?
    ),
    params=[user_id],
  )
  .map(row => {
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    email: row.get_name("email"),
    time_zone: row.get_name("time_zone"),
  })
}

///|
pub async fn set_display_name(
  tx : @database.DbTransaction,
  display_name : String,
  user_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE "user"
      #|SET display_name = ?, updated_at = datetime('now')
      #|WHERE id = ?
    ),
    params=[display_name, user_id],
  )
}

///|
pub async fn set_time_zone(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  time_zone : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO user_preferences(user_id, time_zone) VALUES (?, NULLIF(?, '')) ON CONFLICT(user_id) DO UPDATE SET time_zone = excluded.time_zone",
    params=[user_id, time_zone],
  )
}

///|
pub async fn rename_personal_namespace(
  tx : @database.DbTransaction,
  display_name : String,
  name_key : String,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE team
      #|SET display_name = ?, updated_at = datetime('now')
      #|WHERE name_key = ? AND kind = 'personal'
    ),
    params=[display_name, name_key],
  )
}
