///|
pub async fn list_team_hooks(
  client : @database.Database,
  team_id : Int64,
) -> Array[Hook] {
  let sql =
    // language = SQL
    #|SELECT id, url, events, active, version
    #|FROM organization_webhook
    #|WHERE organization_id = $1
    #|ORDER BY id
  client.query_all(sql, params=[team_id]).map(hook_row)
}

///|
pub async fn team_hook_count(
  tx : @database.DbTransaction,
  team_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM organization_webhook
    #|WHERE organization_id = $1
  tx.query_one(sql, params=[team_id]).get_name("count")
}

///|
pub async fn insert_team_hook(
  tx : @database.DbTransaction,
  team_id : Int64,
  actor_id : @domain.UserId,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO organization_webhook (organization_id, creator_id, url, secret, events, active)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      team_id,
      actor_id.0,
      url,
      secret,
      events.map(e => e.name()).join(","),
      active,
    ])
    .get_name("id") : Int64)
}

///|
pub async fn get_team_hook(
  tx : @database.DbTransaction,
  team_id : Int64,
  id : Int64,
) -> Hook? {
  let sql =
    // language = SQL
    #|SELECT id, url, events, active, version
    #|FROM organization_webhook
    #|WHERE id = $1
    #|  AND organization_id = $2
  tx.query_opt(sql, params=[id, team_id]).map(hook_row)
}

///|
pub async fn update_team_hook(
  tx : @database.DbTransaction,
  team_id : Int64,
  actor_id : @domain.UserId,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
  id : Int64,
  expected : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE organization_webhook
    #|SET
    #|  creator_id = $1,
    #|  url = $2,
    #|  secret = CASE WHEN $3 = '' THEN secret ELSE $4 END,
    #|  events = $5,
    #|  active = $6,
    #|  version = version + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $7
    #|  AND organization_id = $8
    #|  AND version = $9
  tx.execute(sql, params=[
    actor_id.0,
    url,
    secret,
    secret,
    events.map(e => e.name()).join(","),
    active,
    id,
    team_id,
    expected,
  ])
}

///|
pub async fn cancel_team_deliveries(
  tx : @database.DbTransaction,
  hook_id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = 'cancelled',
    #|  last_error = 'Webhook configuration changed',
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE webhook_id = $1
    #|  AND status IN ('pending', 'sending')
  ignore(tx.execute(sql, params=[hook_id]))
}

///|
pub async fn redeliver_team_delivery(
  tx : @database.DbTransaction,
  hook_id : Int64,
  delivery_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = 'pending',
    #|  max_attempts = attempts + 5,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = '',
    #|  completed_at = NULL
    #|WHERE id = $1
    #|  AND webhook_id = $2
    #|  AND status IN ('failed', 'succeeded', 'cancelled')
  tx.execute(sql, params=[delivery_id, hook_id])
}

///|
pub async fn insert_team_ping(
  tx : @database.DbTransaction,
  team_id : Int64,
  hook_id : Int64,
  key : String,
  payload : String,
) -> Unit {
  let insert_event_sql =
    // language = SQL
    #|INSERT INTO organization_webhook_event (organization_id, repository_id, event_key, kind, payload)
    #|VALUES ($1, NULL, $2, 'ping', $3)
    #|RETURNING id
  let delete_deliveries_sql =
    // language = SQL
    #|DELETE FROM organization_webhook_delivery
    #|WHERE event_id = $1
  let insert_delivery_sql =
    // language = SQL
    #|INSERT INTO organization_webhook_delivery (webhook_id, event_id)
    #|VALUES ($1, $2)
  let event_id : Int64 = tx
    .query_one(insert_event_sql, params=[team_id, key, payload])
    .get_name("id")
  // A ping is addressed solely to this webhook, independent of subscriptions.
  ignore(tx.execute(delete_deliveries_sql, params=[event_id]))
  ignore(tx.execute(insert_delivery_sql, params=[hook_id, event_id]))
}

///|
pub async fn delete_team_hook(
  tx : @database.DbTransaction,
  team_id : Int64,
  id : Int64,
  expected : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM organization_webhook
    #|WHERE id = $1
    #|  AND organization_id = $2
    #|  AND version = $3
  tx.execute(sql, params=[id, team_id, expected])
}

///|
pub async fn list_team_deliveries(
  client : @database.Database,
  team_id : Int64,
  hook_id : Int64,
) -> Array[Delivery] {
  let sql =
    // language = SQL
    #|SELECT d.id, d.event_id, e.kind, d.status, d.attempts,
    #|  d.response_code, d.last_error, d.created_at, d.next_attempt_at
    #|FROM organization_webhook_delivery d
    #|JOIN organization_webhook h ON h.id = d.webhook_id
    #|JOIN organization_webhook_event e ON e.id = d.event_id
    #|WHERE h.organization_id = $1
    #|  AND h.id = $2
    #|ORDER BY d.id DESC
    #|LIMIT 50
  client
  .query_all(sql, params=[team_id, hook_id])
  .map(row => {
    id: row.get_name("id"),
    event_id: row.get_name("event_id"),
    kind: row.get_name("kind"),
    status: row.get_name("status"),
    attempts: row.get_name("attempts"),
    response_code: row.get_name("response_code"),
    error: row.get_name("last_error"),
    created_at: row.get_name("created_at"),
    next_attempt_at: row.get_name("next_attempt_at"),
  })
}

///|
pub async fn claim_team_delivery(tx : @database.DbTransaction) -> Assignment? {
  let expire_deliveries_sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = CASE
    #|    WHEN attempts >= max_attempts THEN 'failed'
    #|    ELSE 'pending'
    #|  END,
    #|  completed_at = CASE
    #|    WHEN attempts >= max_attempts THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE NULL
    #|  END,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = 'Delivery lease expired'
    #|WHERE id IN (
    #|  SELECT id FROM organization_webhook_delivery
    #|  WHERE status = 'sending'
    #|    AND next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  ORDER BY next_attempt_at, id
    #|  LIMIT 32 FOR UPDATE SKIP LOCKED
    #|)
  let cancel_deliveries_sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = 'cancelled',
    #|  last_error = 'Webhook disabled or owner access revoked',
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id IN (
    #|  SELECT d.id
    #|  FROM organization_webhook_delivery d
    #|  JOIN organization_webhook_event e ON e.id = d.event_id
    #|  WHERE d.status = 'pending'
    #|    AND (
    #|      e.repository_id IS NULL
    #|      OR NOT EXISTS (
    #|        SELECT 1 FROM repository_transfer x WHERE x.repository_id = e.repository_id
    #|      )
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1
    #|      FROM organization_webhook h
    #|      JOIN organization o ON o.id = h.organization_id
    #|      JOIN "user" u ON u.id = h.creator_id
    #|        AND u.status = 'active'
    #|      LEFT JOIN organization_member m ON m.organization_id = o.id
    #|        AND m.user_id = u.id
    #|      WHERE h.id = d.webhook_id
    #|        AND h.active = TRUE
    #|        AND (u.is_site_admin = TRUE OR m.role IN ('owner', 'admin'))
    #|    )
    #|  ORDER BY d.id LIMIT 32 FOR UPDATE OF d SKIP LOCKED
    #|)
  let select_delivery_sql =
    // language = SQL
    #|SELECT d.id, d.event_id, d.attempts, e.kind, e.payload, h.url, h.secret
    #|FROM organization_webhook_delivery d
    #|JOIN organization_webhook_event e ON e.id = d.event_id
    #|JOIN organization_webhook h ON h.id = d.webhook_id
    #|JOIN organization o ON o.id = h.organization_id
    #|JOIN "user" u ON u.id = h.creator_id
    #|WHERE d.status = 'pending'
    #|  AND h.active
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin OR EXISTS (
    #|    SELECT 1 FROM organization_member m
    #|    WHERE m.organization_id = h.organization_id
    #|      AND m.user_id = u.id
    #|      AND m.role IN ('owner', 'admin')
    #|    FOR SHARE
    #|  ))
    #|  AND d.next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND (
    #|    e.repository_id IS NULL
    #|    OR NOT EXISTS (
    #|      SELECT 1 FROM repository_transfer x WHERE x.repository_id = e.repository_id
    #|    )
    #|  )
    #|ORDER BY d.next_attempt_at, d.id
    #|LIMIT 1 FOR UPDATE OF d SKIP LOCKED FOR SHARE OF h, u SKIP LOCKED
  let claim_sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = 'sending',
    #|  attempts = $1,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $2
    #|  AND status = 'pending'
    #|  AND attempts = $1::bigint - 1
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM organization_webhook h
    #|    JOIN organization o ON o.id = h.organization_id
    #|    JOIN "user" u ON u.id = h.creator_id
    #|    WHERE h.id = organization_webhook_delivery.webhook_id
    #|      AND h.active
    #|      AND u.status = 'active'
    #|      AND (u.is_site_admin OR EXISTS (
    #|        SELECT 1 FROM organization_member m
    #|        WHERE m.organization_id = h.organization_id
    #|          AND m.user_id = u.id
    #|          AND m.role IN ('owner', 'admin')
    #|        FOR SHARE
    #|      ))
    #|  )
    #|RETURNING next_attempt_at
  ignore(tx.execute(expire_deliveries_sql))
  ignore(tx.execute(cancel_deliveries_sql))
  guard tx.query_opt(select_delivery_sql) is Some(row) else { return None }
  let id : Int64 = row.get_name("id")
  let attempt : Int64 = (row.get_name("attempts") : Int64) + 1L
  guard tx.query_opt(claim_sql, params=[attempt, id]) is Some(updated) else {
    return None
  }
  Some({
    id,
    event_id: row.get_name("event_id"),
    kind: row.get_name("kind"),
    body: row.get_name("payload"),
    url: row.get_name("url"),
    secret: row.get_name("secret"),
    attempt,
    lease: updated.get_name("next_attempt_at"),
  })
}

///|
pub async fn finish_team_delivery(
  tx : @database.DbTransaction,
  job : Assignment,
  success : Bool,
  code : Int32,
  error : String,
) -> Unit {
  let current =
    // language = SQL
    #|WITH owned AS MATERIALIZED (
    #|  SELECT id, next_attempt_at
    #|  FROM organization_webhook_delivery
    #|  WHERE id = $1
    #|    AND status = 'sending'
    #|    AND attempts = $2
    #|    AND next_attempt_at = $3
    #|  FOR UPDATE
    #|)
    #|SELECT id
    #|FROM owned
    #|WHERE next_attempt_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  let sql =
    // language = SQL
    #|UPDATE organization_webhook_delivery
    #|SET
    #|  status = CASE
    #|    WHEN $1 THEN 'succeeded'
    #|    WHEN attempts >= max_attempts THEN 'failed'
    #|    ELSE 'pending'
    #|  END,
    #|  response_code = $2,
    #|  last_error = $3,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + (CASE max_attempts - attempts WHEN 4 THEN 10 WHEN 3 THEN 60 WHEN 2 THEN 300 ELSE 1800 END) * interval '1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  ),
    #|  completed_at = CASE
    #|    WHEN $4 OR attempts >= max_attempts THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE NULL
    #|  END
    #|WHERE id = $5
    #|  AND status = 'sending'
    #|  AND attempts = $6
    #|  AND next_attempt_at = $7
  guard tx.query_opt(current, params=[job.id, job.attempt, job.lease])
    is Some(_) else {
    return
  }
  ignore(
    tx.execute(sql, params=[
      success,
      code.to_int64(),
      error,
      success,
      job.id,
      job.attempt,
      job.lease,
    ]),
  )
}

///|
pub async fn is_current_team_delivery(
  client : @database.Database,
  job : Assignment,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT d.id
    #|FROM organization_webhook_delivery d
    #|JOIN organization_webhook_event e ON e.id = d.event_id
    #|JOIN organization_webhook h ON h.id = d.webhook_id
    #|JOIN organization o ON o.id = h.organization_id
    #|JOIN "user" u ON u.id = h.creator_id
    #|  AND u.status = 'active'
    #|LEFT JOIN organization_member m ON m.organization_id = o.id
    #|  AND m.user_id = u.id
    #|WHERE d.id = $1
    #|  AND d.status = 'sending'
    #|  AND d.attempts = $2
    #|  AND d.next_attempt_at = $3
    #|  AND d.next_attempt_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND h.url = $4
    #|  AND h.secret = $5
    #|  AND h.active = TRUE
    #|  AND (u.is_site_admin = TRUE OR m.role IN ('owner', 'admin'))
    #|  AND (
    #|    e.repository_id IS NULL
    #|    OR NOT EXISTS (
    #|      SELECT 1 FROM repository_transfer x WHERE x.repository_id = e.repository_id
    #|    )
    #|  )
  client.query_opt(sql, params=[
    job.id,
    job.attempt,
    job.lease,
    job.url,
    job.secret,
  ])
  is Some(_)
}
