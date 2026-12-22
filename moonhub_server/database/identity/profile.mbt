///|
pub(all) struct UserProfile {
  name_key : String
  display_name : String
  email : String?
  time_zone : String?
}

///|
pub async fn user_profile(
  client : @database.Database,
  user_id : @domain.UserId,
) -> UserProfile? {
  let sql =
    // language = SQL
    #|SELECT
    #|  name_key,
    #|  display_name,
    #|  email,
    #|  (
    #|    SELECT time_zone
    #|    FROM user_preferences
    #|    WHERE user_id = "user".id
    #|  ) AS time_zone
    #|FROM "user"
    #|WHERE id = $1
  client
  .query_opt(sql, params=[user_id.0])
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
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET
    #|  display_name = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[display_name, user_id.0])
}

///|
pub async fn set_time_zone(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  time_zone : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO user_preferences (user_id, time_zone)
    #|VALUES ($1, NULLIF($2, ''))
    #|ON CONFLICT (user_id) DO UPDATE
    #|SET time_zone = excluded.time_zone
  tx.execute(sql, params=[user_id.0, time_zone])
}

///|
pub async fn rename_personal_namespace(
  tx : @database.DbTransaction,
  display_name : String,
  name_key : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE team
    #|SET
    #|  display_name = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE name_key = $2
    #|  AND kind = 'personal'
  tx.execute(sql, params=[display_name, name_key])
}
