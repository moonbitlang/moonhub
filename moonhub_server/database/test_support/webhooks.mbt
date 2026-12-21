///|
pub async fn seed_unavailable_repository(
  client : @database.DbClient,
  id : Int64,
  value_2 : String,
) -> Int32 {
  client.execute("INSERT INTO repository(id,team_id,name) VALUES(?,1,?)", params=[
    id, value_2,
  ])
}

///|
pub async fn seed_webhook_intent(
  client : @database.DbClient,
  id : Int64,
  value_2 : String,
  value_3 : String,
  sha : String,
) -> Int32 {
  client.execute(
    "INSERT INTO webhook_ref_intent(repository_id,actor_id,source_key,reference,old_sha,new_sha,state) VALUES(?,1,?,'refs/tags/recovery-regression',?,?,'prepared')",
    params=[id, value_2, value_3, sha],
  )
}

///|
pub async fn rename_demo(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET name='original' WHERE id=1")
}

///|
pub async fn claim_demo_name(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET name='demo' WHERE id=121")
}

///|
pub async fn webhook_intent_state(client : @database.DbClient) -> String {
  client
  .query_one("SELECT state FROM webhook_ref_intent WHERE repository_id=121")
  .get_name("state")
}

///|
pub async fn webhook_event_count(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT COUNT(*) AS count FROM webhook_event")
  .get_name("count")
}

///|
pub async fn release_demo_name(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET name='finished' WHERE id=121")
}

///|
pub async fn reassign_demo_name(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET name='demo' WHERE id=101")
}

///|
pub async fn previous_intent_state(client : @database.DbClient) -> String {
  client
  .query_one("SELECT state FROM webhook_ref_intent WHERE repository_id=101")
  .get_name("state")
}

///|
pub async fn retry_delivery(
  client : @database.DbClient,
  delivery : Int64,
) -> Int32 {
  client.execute(
    "UPDATE webhook_delivery SET next_attempt_at=datetime('now') WHERE id=?",
    params=[delivery],
  )
}

///|
pub async fn delivery_delay(
  client : @database.DbClient,
  delivery : Int64,
) -> Int64 {
  client
  .query_one(
    "SELECT CAST(strftime('%s',d.next_attempt_at) AS BIGINT)-CAST(strftime('%s',a.completed_at) AS BIGINT) AS seconds FROM webhook_delivery d JOIN webhook_attempt a ON a.delivery_id=d.id AND a.attempt=d.attempts WHERE d.id=?",
    params=[delivery],
  )
  .get_name("seconds")
}

///|
pub struct DeliveryAttemptsRow {
  attempts : Int64
  max_attempts : Int64
  seconds : Int64
}

///|
pub async fn delivery_attempts(
  client : @database.DbClient,
  delivery : Int64,
) -> DeliveryAttemptsRow {
  let row = client.query_one(
    "SELECT attempts,max_attempts,CAST(strftime('%s',d.next_attempt_at) AS BIGINT)-CAST(strftime('%s',a.completed_at) AS BIGINT) AS seconds FROM webhook_delivery d JOIN webhook_attempt a ON a.delivery_id=d.id AND a.attempt=d.attempts WHERE d.id=?",
    params=[delivery],
  )
  {
    attempts: row.get_name("attempts"),
    max_attempts: row.get_name("max_attempts"),
    seconds: row.get_name("seconds"),
  }
}

///|
pub async fn delivery_status(client : @database.DbClient) -> String {
  client.query_one("SELECT status FROM webhook_delivery").get_name("status")
}

///|
pub async fn restore_transferred_repository(
  client : @database.DbClient,
) -> Unit {
  client.batch_execute(
    "UPDATE repository SET ready=1 WHERE id=1; DELETE FROM repository_transfer WHERE repository_id=1;",
  )
}

///|
pub async fn seed_webhook_membership(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO team_member(team_id,user_id,role) VALUES(1,2,'member'); INSERT INTO issue(id,repository_id,number,author_id,title) VALUES(1,1,1,2,'Before'); INSERT INTO issue_activity(issue_id,actor_id,kind,body) VALUES(1,2,'comment','Hello 世界');",
  )
}

///|
pub async fn rename_issue(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE issue SET title='After' WHERE id=1")
}

///|
pub async fn retry_failed_delivery(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE webhook_delivery SET next_attempt_at=datetime('now')")
}

///|
pub async fn expire_delivery_claim(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE webhook_delivery SET locked_at=datetime('now','-2 minutes')",
  )
}

///|
pub struct FirstAttemptErrorRow {
  error : String
}

///|
pub async fn first_attempt_error(
  client : @database.DbClient,
) -> FirstAttemptErrorRow {
  let row = client.query_one(
    "SELECT error FROM webhook_attempt WHERE attempt=1",
  )
  { error: row.get_name("error"), }
}

///|
pub async fn seed_webhook_issue(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO issue(id,repository_id,number,author_id,title) VALUES(1,1,1,1,'Rollback fixture')",
  )
}

///|
pub async fn add_webhook_comment(client : @database.DbTransaction) -> Int32 {
  client.execute(
    "INSERT INTO issue_activity(issue_id,actor_id,kind,body) VALUES(1,1,'comment','Never commit')",
  )
}
