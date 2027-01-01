///|
pub struct Assignment {
  id : Int64
  event_id : Int64
  kind : String
  body : String
  url : String
  secret : String
  attempt : Int64
  lease : String
}

///|
pub async fn claim_delivery(
  tx : @database.DbTransaction,
  lease : String,
) -> Assignment? {
  let expire_deliveries_sql =
    // language = SQL
    #|WITH expired AS (
    #|  SELECT id FROM webhook_delivery WHERE status = 'sending'
    #|    AND locked_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC' - interval '1 minute','YYYY-MM-DD HH24:MI:SS')
    #|  ORDER BY locked_at,id LIMIT 32 FOR UPDATE SKIP LOCKED
    #|), reclaimed AS (
    #|UPDATE webhook_delivery
    #|SET
    #|  status = CASE
    #|    WHEN attempts >= max_attempts THEN 'failed'
    #|    ELSE 'pending'
    #|  END,
    #|  completed_at = CASE
    #|    WHEN attempts >= max_attempts THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE NULL
    #|  END,
    #|  lease = NULL,
    #|  locked_at = NULL,
    #|  last_error = 'Delivery lease expired'
    #|WHERE id IN (SELECT id FROM expired)
    #|RETURNING id, attempts)
    #|UPDATE webhook_attempt a
    #|SET completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS'),
    #|    error = 'Delivery lease expired'
    #|FROM reclaimed d WHERE a.delivery_id = d.id AND a.attempt = d.attempts AND a.completed_at IS NULL
  let cancel_deliveries_sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  status = 'cancelled',
    #|  last_error = 'Webhook disabled or owner access revoked',
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id IN (SELECT id FROM webhook_delivery WHERE status = 'pending'
    #|  AND webhook_id NOT IN (
    #|    SELECT h.id
    #|    FROM repository_webhook h
    #|    JOIN repository_transfer x ON x.repository_id = h.repository_id
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM repository_webhook h
    #|    JOIN repository r ON r.id = h.repository_id
    #|    JOIN namespace n ON n.id = r.namespace_id
    #|    JOIN "user" u ON u.id = h.creator_id
    #|      AND u.status = 'active'
    #|    LEFT JOIN organization_member m ON m.organization_id = n.organization_id
    #|      AND m.user_id = u.id
    #|    WHERE h.id = webhook_delivery.webhook_id
    #|      AND h.active = TRUE
    #|      AND r.ready = TRUE
    #|      AND (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR m.role IN ('owner', 'admin'))
    #|  )
    #|ORDER BY id LIMIT 32 FOR UPDATE SKIP LOCKED)
  let select_webhook_delivery_sql =
    // language = SQL
    #|SELECT d.id, d.event_id, d.attempts, e.kind, e.payload, h.url,
    #|  h.secret
    #|FROM webhook_delivery d
    #|JOIN webhook_event e ON e.id = d.event_id
    #|JOIN repository_webhook h ON h.id = d.webhook_id
    #|JOIN repository r ON r.id=h.repository_id
    #|JOIN namespace n ON n.id=r.namespace_id
    #|JOIN "user" u ON u.id=h.creator_id
    #|WHERE d.status = 'pending' AND h.active AND r.ready AND u.status='active'
    #| AND (u.is_site_admin OR (n.kind='user' AND n.user_id=u.id) OR EXISTS (SELECT 1 FROM organization_member m WHERE m.organization_id=n.organization_id
    #|   AND m.user_id=u.id AND m.role IN ('owner','admin') FOR SHARE))
    #|  AND d.next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM repository_transfer x
    #|    WHERE x.repository_id = h.repository_id
    #|  )
    #|ORDER BY d.next_attempt_at, d.id
    #|LIMIT 1 FOR UPDATE OF d SKIP LOCKED FOR SHARE OF h,u SKIP LOCKED FOR KEY SHARE OF r SKIP LOCKED
  let update_webhook_delivery_sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  status = 'sending',
    #|  attempts = $1,
    #|  lease = $2,
    #|  locked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3 AND status='pending' AND attempts = $1::bigint - 1
    #|  AND EXISTS (
    #|    SELECT 1 FROM repository_webhook h
    #|    JOIN repository r ON r.id=h.repository_id
    #|    JOIN namespace n ON n.id=r.namespace_id
    #|    JOIN "user" u ON u.id=h.creator_id
    #|    WHERE h.id=webhook_delivery.webhook_id AND h.active AND r.ready AND u.status='active'
    #|      AND NOT EXISTS (SELECT 1 FROM repository_transfer x WHERE x.repository_id=r.id)
    #|      AND (u.is_site_admin OR (n.kind='user' AND n.user_id=u.id) OR EXISTS (SELECT 1 FROM organization_member m WHERE m.organization_id=n.organization_id
    #|        AND m.user_id=u.id AND m.role IN ('owner','admin') FOR SHARE))
    #|  ) RETURNING id
  let insert_webhook_attempt_sql =
    // language = SQL
    #|INSERT INTO webhook_attempt (delivery_id, attempt)
    #|VALUES ($1, $2)
  // Restarted/expired attempts remain visible, and can be retried at least once.
  ignore(tx.execute(expire_deliveries_sql))
  ignore(tx.execute(cancel_deliveries_sql))
  guard tx.query_opt(select_webhook_delivery_sql) is Some(row) else {
    return None
  }
  let id : Int64 = row.get_name("id")
  let attempt = (row.get_name("attempts") : Int64) + 1L

  guard tx.query_opt(update_webhook_delivery_sql, params=[attempt, lease, id])
    is Some(_) else {
    return None
  }
  ignore(tx.execute(insert_webhook_attempt_sql, params=[id, attempt]))
  Some({
    id,
    event_id: row.get_name("event_id"),
    kind: row.get_name("kind"),
    body: row.get_name("payload"),
    url: row.get_name("url"),
    secret: row.get_name("secret"),
    attempt,
    lease,
  })
}

///|
pub async fn finish_delivery(
  tx : @database.DbTransaction,
  job : Assignment,
  success : Bool,
  code : Int32,
  error : String,
) -> Unit {
  let current =
    // language = SQL
    #|WITH owned AS MATERIALIZED (
    #|  SELECT id,locked_at FROM webhook_delivery WHERE id=$1 AND status='sending'
    #|    AND lease=$2 AND attempts=$3 FOR UPDATE
    #|)
    #|SELECT id FROM owned WHERE locked_at >
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC' - interval '1 minute','YYYY-MM-DD HH24:MI:SS')
  let update_webhook_attempt_sql =
    // language = SQL
    #|UPDATE webhook_attempt
    #|SET
    #|  response_code = $1,
    #|  error = $2,
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE delivery_id = $3
    #|  AND attempt = $4
    #|  AND completed_at IS NULL
  let update_webhook_delivery_sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  status = CASE
    #|    WHEN $1 THEN 'succeeded'
    #|    WHEN attempts >= max_attempts THEN 'failed'
    #|    ELSE 'pending'
    #|  END,
    #|  response_code = $2,
    #|  last_error = $3,
    #|  lease = NULL,
    #|  locked_at = NULL,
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
    #|  AND lease = $6
  guard tx.query_opt(current, params=[job.id, job.lease, job.attempt])
    is Some(_) else {
    return
  }
  ignore(
    tx.execute(update_webhook_attempt_sql, params=[
      code.to_int64(),
      error,
      job.id,
      job.attempt,
    ]),
  )
  // Each budget contains five attempts; remaining budget identifies this
  // retry cycle without resetting the cumulative attempt/history identity.
  ignore(
    tx.execute(update_webhook_delivery_sql, params=[
      success,
      code.to_int64(),
      error,
      success,
      job.id,
      job.lease,
    ]),
  )
}

///|
pub async fn is_current(client : @database.Database, job : Assignment) -> Bool {
  let sql =
    // language = SQL
    #|SELECT d.id
    #|FROM webhook_delivery d
    #|JOIN repository_webhook h ON h.id = d.webhook_id
    #|JOIN repository r ON r.id = h.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN "user" u ON u.id = h.creator_id
    #|  AND u.status = 'active'
    #|LEFT JOIN organization_member m ON m.organization_id = n.organization_id
    #|  AND m.user_id = u.id
    #|WHERE d.id = $1
    #|  AND d.lease = $2
    #|  AND d.status = 'sending' AND d.attempts=$3
    #|  AND d.locked_at > to_char(clock_timestamp() AT TIME ZONE 'UTC' - interval '1 minute','YYYY-MM-DD HH24:MI:SS')
    #|  AND h.url=$4 AND h.secret=$5
    #|  AND NOT EXISTS (SELECT 1 FROM repository_transfer x WHERE x.repository_id=r.id)
    #|  AND h.active = TRUE
    #|  AND r.ready = TRUE
    #|  AND (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR m.role IN ('owner', 'admin'))
  client.query_opt(sql, params=[
    job.id,
    job.lease,
    job.attempt,
    job.url,
    job.secret,
  ])
  is Some(_)
}
