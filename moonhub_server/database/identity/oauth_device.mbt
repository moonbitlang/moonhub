///|
pub(all) struct OAuthClient {
  client_id : String
  name : String
  allowed_grants : String
  max_scopes : String
  enabled : Bool
}

///|
pub(all) struct OAuthDeviceCodeSummary {
  client_id : String
  client_name : String
  device_name : String
  scope : String
  expires_days : Int64
}

///|
pub(all) struct OAuthDeviceCodePollRow {
  id : Int64
  client_id : String
  client_name : String
  device_name : String
  scope : String
  expires_days : Int64
  status : String
  user_id : @domain.UserId?
  interval_seconds : Int64
  last_polled_at : Int64
  expired : Bool
  now_ms : Int64
}

///|
pub async fn find_oauth_client(
  tx : @database.DbTransaction,
  client_id : String,
) -> OAuthClient? {
  let sql =
    // language = SQL
    #|SELECT client_id, name, allowed_grants, max_scopes, enabled FROM oauth_client WHERE client_id = $1
  tx
  .query_opt(sql, params=[client_id])
  .map(r => {
    client_id: r.get_name("client_id"),
    name: r.get_name("name"),
    allowed_grants: r.get_name("allowed_grants"),
    max_scopes: r.get_name("max_scopes"),
    enabled: r.get_name("enabled"),
  })
}

///|
pub async fn delete_expired_device_codes(tx : @database.DbTransaction) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM oauth_device_code WHERE expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql)
}

///|
pub async fn count_pending_device_codes(tx : @database.DbTransaction) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n FROM oauth_device_code
    #|WHERE status = 'pending' AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.query_one(sql).get_name("n")
}

///|
pub async fn insert_device_code(
  tx : @database.DbTransaction,
  client_id : String,
  device_code_hash : String,
  user_code_hash : String,
  device_name : String,
  scope : String,
  expires_days : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO oauth_device_code
    #|  (client_id, device_code_hash, user_code_hash, device_name, scope, expires_days, interval_seconds, expires_at)
    #|VALUES ($1, $2, $3, $4, $5, $6, 5,
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '600 seconds', 'YYYY-MM-DD HH24:MI:SS'))
  tx.execute(sql, params=[
    client_id, device_code_hash, user_code_hash, device_name, scope, expires_days,
  ])
}

///|
pub async fn find_pending_device_code_by_user_code(
  reader : @database.DbReadSnapshot,
  user_code_hash : String,
) -> OAuthDeviceCodeSummary? {
  let sql =
    // language = SQL
    #|SELECT d.client_id, c.name AS client_name, d.device_name, d.scope, d.expires_days
    #|FROM oauth_device_code d JOIN oauth_client c ON c.client_id = d.client_id
    #|WHERE d.user_code_hash = $1 AND d.status = 'pending' AND c.enabled = TRUE
    #|  AND d.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  reader
  .query_opt(sql, params=[user_code_hash])
  .map(r => {
    client_id: r.get_name("client_id"),
    client_name: r.get_name("client_name"),
    device_name: r.get_name("device_name"),
    scope: r.get_name("scope"),
    expires_days: r.get_name("expires_days"),
  })
}

///|
pub async fn decide_pending_device_code(
  tx : @database.DbTransaction,
  user_code_hash : String,
  approved_user_id : @domain.UserId?,
) -> Int32 {
  let sql = match approved_user_id {
    Some(_) =>
      // language = SQL
      (
        #|UPDATE oauth_device_code d
        #|SET status = 'approved', user_id = $2, approved_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
        #|FROM oauth_client c WHERE d.client_id = c.client_id AND c.enabled = TRUE
        #|  AND d.user_code_hash = $1 AND d.status = 'pending'
        #|  AND d.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      )
    None =>
      // language = SQL
      (
        #|UPDATE oauth_device_code d SET status = 'denied'
        #|FROM oauth_client c WHERE d.client_id = c.client_id AND c.enabled = TRUE
        #|  AND d.user_code_hash = $1 AND d.status = 'pending'
        #|  AND d.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      )
  }
  match approved_user_id {
    Some(uid) => tx.execute(sql, params=[user_code_hash, uid.0])
    None => tx.execute(sql, params=[user_code_hash])
  }
}

///|
pub async fn lock_device_code_for_poll(
  tx : @database.DbTransaction,
  device_code_hash : String,
  now_ms_override : Int64?,
) -> OAuthDeviceCodePollRow? {
  let sql =
    // language = SQL
    #|SELECT d.id, d.client_id, c.name AS client_name, d.device_name, d.scope,
    #|  d.expires_days, d.status, d.user_id, d.interval_seconds, d.last_polled_at,
    #|  d.expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS expired,
    #|  COALESCE($2::bigint, floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint) AS now_ms
    #|FROM oauth_device_code d JOIN oauth_client c ON c.client_id = d.client_id
    #|WHERE d.device_code_hash = $1 FOR UPDATE OF d
  tx
  .query_opt(sql, params=[device_code_hash, now_ms_override])
  .map(r => {
    id: r.get_name("id"),
    client_id: r.get_name("client_id"),
    client_name: r.get_name("client_name"),
    device_name: r.get_name("device_name"),
    scope: r.get_name("scope"),
    expires_days: r.get_name("expires_days"),
    status: r.get_name("status"),
    user_id: (r.get_name("user_id") : Int64?).map(uid => @ids.Id::new(uid)),
    interval_seconds: r.get_name("interval_seconds"),
    last_polled_at: r.get_name("last_polled_at"),
    expired: r.get_name("expired"),
    now_ms: r.get_name("now_ms"),
  })
}

///|
pub async fn update_device_code_poll(
  tx : @database.DbTransaction,
  id : Int64,
  interval_seconds : Int64,
  last_polled_at : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_device_code SET interval_seconds = $2, last_polled_at = $3 WHERE id = $1
  tx.execute(sql, params=[id, interval_seconds, last_polled_at])
}

///|
pub async fn redeem_device_code(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_device_code SET status = 'redeemed',
    #|  redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1 AND status = 'approved'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql, params=[id])
}

///|
pub async fn revoke_user_device_codes(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_device_code SET status = 'denied', user_id = NULL WHERE user_id = $1 AND status = 'approved'
  tx.execute(sql, params=[user_id.0])
}
