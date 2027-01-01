///|
pub(all) struct RegistrationCode {
  id : Int64
  code : String
  mnemonic : String
  created_at : String
  expires_at : String
  status : String
  redeemed_by : String?
}

///|
let registration_code_rows : String =
  // language = SQL
  #|SELECT
  #|  c.id,
  #|  c.code,
  #|  c.mnemonic,
  #|  c.created_at,
  #|  c.expires_at,
  #|  u.name_key, CASE
  #|    WHEN c.redeemed_at IS NOT NULL THEN 'Used'
  #|    WHEN c.revoked_at IS NOT NULL THEN 'Revoked'
  #|    WHEN c.expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') THEN 'Expired'
  #|    ELSE 'Available'
  #|  END AS status
  #|FROM registration_code c
  #|LEFT JOIN "user" u ON u.id = c.redeemed_by_user_id

///|
fn registration_code_from_row(row : @pgclient.Row) -> RegistrationCode raise {
  {
    id: row.get_name("id"),
    code: row.get_name("code"),
    mnemonic: row.get_name("mnemonic"),
    created_at: row.get_name("created_at"),
    expires_at: row.get_name("expires_at"),
    status: row.get_name("status"),
    redeemed_by: row.get_name("name_key"),
  }
}

///|
let filtered : String =
  // language = SQL
  $|WITH codes AS (\{registration_code_rows}),
  #|  filtered AS (
  #|    SELECT *
  #|    FROM codes
  #|    WHERE ($1 = '' OR lower(status) = $2)
  #|      AND (
  #|        strpos(lower(mnemonic), lower($3)) > 0
  #|        OR strpos(lower(COALESCE(name_key, '')), lower($4)) > 0
  #|      )
  #|  )

///|
pub async fn count_codes(
  tx : @database.DbReadSnapshot,
  status : String,
  query : String,
) -> Int64 {
  let sql =
    // language = SQL
    $|\{filtered}
    #|SELECT count(*) AS total
    #|FROM filtered
  let row = tx.query_one(sql, params=[status, status, query, query])
  row.get_name("total")
}

///|
pub async fn list_codes(
  tx : @database.DbReadSnapshot,
  status : String,
  query : String,
  page_size : Int64,
  offset : Int64,
) -> Array[RegistrationCode] {
  let sql =
    // language = SQL
    $|\{filtered}
    #|SELECT *
    #|FROM filtered
    #|ORDER BY id DESC
    #|LIMIT $5
    #|OFFSET $6
  tx
  .query_all(sql, params=[status, status, query, query, page_size, offset])
  .map(row => registration_code_from_row(row))
}

///|
pub async fn find_code(
  client : @database.Database,
  id : Int64,
) -> RegistrationCode? {
  let sql =
    // language = SQL
    $|\{registration_code_rows}
    #|WHERE c.id = $1
  client.query_opt(sql, params=[id]).map(row => registration_code_from_row(row))
}

///|
pub async fn insert_code(
  tx : @database.DbTransaction,
  code : String,
  mnemonic : String,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO registration_code (code, mnemonic, created_by_user_id)
    #|VALUES ($1, $2, $3)
  tx.execute(sql, params=[code, mnemonic, user_id.0])
}

///|
pub async fn set_mnemonic(
  client : @database.Database,
  mnemonic : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET mnemonic = $1
    #|WHERE id = $2
  client.execute(sql, params=[mnemonic, id])
}

///|
pub async fn revoke_code(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND redeemed_at IS NULL
    #|  AND revoked_at IS NULL
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql, params=[id])
}

///|
pub async fn redeem_code(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  code_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET
    #|  redeemed_by_user_id = $1,
    #|  redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
    #|  AND redeemed_at IS NULL
    #|  AND revoked_at IS NULL
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql, params=[user_id.0, code_id])
}

///|
pub async fn available_code(
  tx : @database.DbTransaction,
  code : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM registration_code
    #|WHERE code = $1
    #|  AND redeemed_at IS NULL
    #|  AND revoked_at IS NULL
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|FOR UPDATE
  tx.query_opt(sql, params=[code]).map(row => row.get_name("id"))
}

///|
pub struct RecentRequests {
  cooling_down : Bool
  count : Int64
}

///|
pub async fn recent_verifications(
  tx : @database.DbTransaction,
  code_id : Int64,
) -> RecentRequests {
  let sql =
    // language = SQL
    #|SELECT
    #|  COUNT(*) AS count,
    #|  COALESCE(
    #|    MAX(created_at) > to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    ),
    #|    FALSE
    #|  ) AS cooling_down
    #|FROM registration_email_verification
    #|WHERE registration_code_id = $1
    #|  AND created_at > to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 hour',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  let row = tx.query_one(sql, params=[code_id])
  { cooling_down: row.get_name("cooling_down"), count: row.get_name("count"), }
}

///|
pub async fn insert_verification(
  tx : @database.DbTransaction,
  code_id : Int64,
  browser_hash : String,
  email : String,
  token_hash : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO registration_email_verification (registration_code_id, browser_hash, email, token_hash)
    #|VALUES ($1, $2, $3, $4)
    #|RETURNING id
  let row = tx.query_one(sql, params=[code_id, browser_hash, email, token_hash])
  row.get_name("id")
}

///|
pub async fn registration_email(
  client : @database.Database,
  browser_hash : String,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT v.email
    #|FROM registration_email_verification v
    #|JOIN registration_code c ON c.id = v.registration_code_id
    #|WHERE v.browser_hash = $1
    #|  AND v.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND c.redeemed_at IS NULL
    #|  AND c.revoked_at IS NULL
    #|  AND c.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|ORDER BY v.id DESC
    #|LIMIT 1
  client.query_opt(sql, params=[browser_hash]).map(row => row.get_name("email"))
}

///|
pub struct Verification {
  token_hash : String
  email : String
  registration_code_id : Int64
}

///|
pub async fn find_verification(
  tx : @database.DbTransaction,
  browser_hash : String,
) -> Verification? {
  let sql =
    // language = SQL
    #|SELECT v.email, v.registration_code_id,
    #|  v.token_hash
    #|FROM registration_email_verification v
    #|JOIN registration_code c ON c.id = v.registration_code_id
    #|WHERE v.browser_hash = $1
    #|  AND v.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND c.redeemed_at IS NULL
    #|  AND c.revoked_at IS NULL
    #|  AND c.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|ORDER BY v.id DESC
    #|LIMIT 1 FOR UPDATE OF c,v
  tx
  .query_opt(sql, params=[browser_hash])
  .map(row => {
    token_hash: row.get_name("token_hash"),
    email: row.get_name("email"),
    registration_code_id: row.get_name("registration_code_id"),
  })
}

///|
pub async fn username_reserved(
  tx : @database.DbTransaction,
  name_key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM namespace
    #|WHERE name_key = $1
    #|UNION ALL
    #|SELECT 1
    #|FROM organization
    #|WHERE name_key = $1
    #|UNION ALL
    #|SELECT 1
    #|FROM invitation
    #|WHERE name_key = $2
    #|  AND invited_user_id IS NULL
    #|  AND status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|LIMIT 1
  tx.lock(Namespace(name_key))
  tx.query_opt(sql, params=[name_key, name_key]) is Some(_)
}

///|
pub async fn register_user(
  tx : @database.DbTransaction,
  name_key : String,
  display_name : String,
  email : String,
  password_hash : String,
) -> @domain.UserId? {
  let sql =
    // language = SQL
    #|INSERT INTO "user" (name_key, display_name, email, password_hash)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT DO NOTHING
    #|RETURNING id
  tx
  .query_opt(sql, params=[name_key, display_name, email, password_hash])
  .map(row => @ids.Id::new(row.get_name("id")))
}
