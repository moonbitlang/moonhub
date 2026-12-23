///|
pub async fn active_user_id(
  tx : @database.DbTransaction,
  email : String,
) -> @domain.UserId? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE email = $1
    #|  AND status = 'active'
    #|FOR UPDATE
  tx.query_opt(sql, params=[email]).map(row => @ids.Id::new(row.get_name("id")))
}

///|
pub async fn recent_resets(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> RecentRequests {
  let sql =
    // language = SQL
    #|SELECT
    #|  count(*) AS count,
    #|  COALESCE(
    #|    MAX(created_at) > to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    ),
    #|    FALSE
    #|  ) AS cooling_down
    #|FROM password_reset
    #|WHERE user_id = $1
    #|  AND created_at > to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 hour',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  let row = tx.query_one(sql, params=[user_id.0])
  { cooling_down: row.get_name("cooling_down"), count: row.get_name("count"), }
}

///|
pub async fn insert_reset(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  email : String,
  token_hash : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO password_reset (user_id, email, token_hash)
    #|VALUES ($1, $2, $3)
    #|RETURNING id
  let row = tx.query_one(sql, params=[user_id.0, email, token_hash])
  row.get_name("id")
}

///|
pub async fn reset_user(
  tx : @database.DbTransaction,
  token_hash : String,
  email : String,
) -> @domain.UserId? {
  let account =
    // language = SQL
    #|SELECT id FROM "user" WHERE email=$1 AND status='active' FOR UPDATE
  let sql =
    // language = SQL
    #|SELECT r.user_id
    #|FROM password_reset AS r
    #|JOIN "user" AS u ON u.id = r.user_id
    #|WHERE r.token_hash = $1
    #|  AND r.email = $2
    #|  AND u.email = r.email
    #|  AND u.status = 'active'
    #|  AND r.used_at IS NULL
    #|  AND r.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|FOR UPDATE OF u, r
  guard tx.query_opt(account, params=[email]) is Some(_) else { return None }
  tx
  .query_opt(sql, params=[token_hash, email])
  .map(row => @ids.Id::new(row.get_name("user_id")))
}

///|
pub async fn change_password(
  tx : @database.DbTransaction,
  password_hash : String,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET
    #|  password_hash = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[password_hash, user_id.0])
}

///|
pub async fn revoke_user_sessions(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE session
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE user_id = $1
    #|  AND revoked_at IS NULL
  tx.execute(sql, params=[user_id.0])
}

///|
pub async fn revoke_user_tokens(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE user_id = $1
    #|  AND revoked_at IS NULL
  tx.execute(sql, params=[user_id.0])
}

///|
pub async fn consume_resets(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE password_reset
    #|SET used_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE user_id = $1
    #|  AND used_at IS NULL
  tx.execute(sql, params=[user_id.0])
}
