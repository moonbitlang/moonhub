///|
pub async fn list_team_hooks(
  client : @database.Database,
  team_id : Int64,
) -> Array[Hook] {
  let sql =
    // language = SQL
    #|SELECT id, url, events, active, version
    #|FROM team_webhook
    #|WHERE team_id = $1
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
    #|FROM team_webhook
    #|WHERE team_id = $1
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
    #|INSERT INTO team_webhook (team_id, creator_id, url, secret, events, active)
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
pub async fn delete_team_hook(
  tx : @database.DbTransaction,
  team_id : Int64,
  id : Int64,
  expected : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM team_webhook
    #|WHERE id = $1
    #|  AND team_id = $2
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
    #|FROM team_webhook_delivery d
    #|JOIN team_webhook h ON h.id = d.webhook_id
    #|JOIN team_webhook_event e ON e.id = d.event_id
    #|WHERE h.team_id = $1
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
