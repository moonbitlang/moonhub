///|
pub async fn seed_unavailable_repository(
  client : @database.Database,
  id : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (id, namespace_id, name)
    #|VALUES ($1, 1, $2)
  client.execute(sql, params=[id, name])
}

///|
pub async fn seed_webhook_intent(
  client : @database.Database,
  id : Int64,
  source_key : String,
  old_sha : String,
  sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO webhook_ref_intent (repository_id, actor_id, source_key, reference, old_sha, new_sha, state)
    #|VALUES ($1, 1, $2, 'refs/tags/recovery-regression', $3, $4, 'prepared')
  client.execute(sql, params=[id, source_key, old_sha, sha])
}

///|
pub async fn rename_demo(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET name = 'original'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn claim_demo_name(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET name = 'demo'
    #|WHERE id = 121
  client.execute(sql)
}

///|
pub async fn webhook_intent_state(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT state
    #|FROM webhook_ref_intent
    #|WHERE repository_id = 121
  client.query_one(sql).get_name("state")
}

///|
pub async fn webhook_event_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM webhook_event
  client.query_one(sql).get_name("count")
}

///|
pub async fn release_demo_name(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET name = 'finished'
    #|WHERE id = 121
  client.execute(sql)
}

///|
pub async fn reassign_demo_name(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET name = 'demo'
    #|WHERE id = 101
  client.execute(sql)
}

///|
pub async fn previous_intent_state(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT state
    #|FROM webhook_ref_intent
    #|WHERE repository_id = 101
  client.query_one(sql).get_name("state")
}

///|
pub async fn retry_delivery(
  client : @database.Database,
  delivery : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  client.execute(sql, params=[delivery])
}

///|
pub async fn delivery_delay(
  client : @database.Database,
  delivery : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT
    #|  floor(extract(epoch FROM d.next_attempt_at::timestamp))::bigint - floor(extract(epoch FROM a.completed_at::timestamp))::bigint AS seconds
    #|FROM webhook_delivery d
    #|JOIN webhook_attempt a ON a.delivery_id = d.id
    #|  AND a.attempt = d.attempts
    #|WHERE d.id = $1
  client.query_one(sql, params=[delivery]).get_name("seconds")
}

///|
pub struct DeliveryAttemptsRow {
  attempts : Int64
  max_attempts : Int64
  seconds : Int64
}

///|
pub async fn delivery_attempts(
  client : @database.Database,
  delivery : Int64,
) -> DeliveryAttemptsRow {
  let sql =
    // language = SQL
    #|SELECT
    #|  attempts,
    #|  max_attempts,
    #|  floor(extract(epoch FROM d.next_attempt_at::timestamp))::bigint - floor(extract(epoch FROM a.completed_at::timestamp))::bigint AS seconds
    #|FROM webhook_delivery d
    #|JOIN webhook_attempt a ON a.delivery_id = d.id
    #|  AND a.attempt = d.attempts
    #|WHERE d.id = $1
  let row = client.query_one(sql, params=[delivery])
  {
    attempts: row.get_name("attempts"),
    max_attempts: row.get_name("max_attempts"),
    seconds: row.get_name("seconds"),
  }
}

///|
pub async fn delivery_status(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT status
    #|FROM webhook_delivery
  client.query_one(sql).get_name("status")
}

///|
pub async fn restore_transferred_repository(
  client : @database.Database,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = TRUE
    #|WHERE id = 1;
    #|
    #|DELETE FROM repository_transfer
    #|WHERE repository_id = 1;
  client.batch_execute(sql)
}

///|
pub async fn seed_webhook_membership(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES (1, 2, 'write')
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write';
    #|
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 2, 'Before');
    #|
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 2, 'comment', 'Hello 世界');
  client.batch_execute(sql)
}

///|
pub async fn rename_issue(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET title = 'After'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn retry_failed_delivery(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql)
}

///|
pub async fn expire_delivery_claim(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  locked_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  client.execute(sql)
}

///|
pub struct FirstAttemptErrorRow {
  error : String
}

///|
pub async fn first_attempt_error(
  client : @database.Database,
) -> FirstAttemptErrorRow {
  let sql =
    // language = SQL
    #|SELECT error
    #|FROM webhook_attempt
    #|WHERE attempt = 1
  let row = client.query_one(sql)
  { error: row.get_name("error"), }
}

///|
pub async fn seed_webhook_issue(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 1, 'Rollback fixture')
  client.execute(sql)
}

///|
pub async fn add_webhook_comment(client : @database.DbTransaction) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 1, 'comment', 'Never commit')
  client.execute(sql)
}

///|
pub async fn cancelled_webhook_attempts(
  client : @database.Database,
  hook : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS count
    #|FROM webhook_delivery d
    #|JOIN webhook_attempt a ON a.delivery_id = d.id AND a.attempt = d.attempts
    #|WHERE d.webhook_id = $1 AND d.status = 'cancelled'
    #|  AND d.lease IS NULL AND d.locked_at IS NULL
    #|  AND a.completed_at = d.completed_at AND a.error = d.last_error
    #|  AND a.error = 'Webhook configuration changed' AND a.response_code = 0
  client.query_one(sql, params=[hook]).get_name("count")
}

///|
pub async fn simulate_legacy_cancellation(
  client : @database.Database,
  delivery : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_attempt SET completed_at = NULL, error = ''
    #|WHERE delivery_id = $1 AND attempt = 1
  client.execute(sql, params=[delivery])
}
