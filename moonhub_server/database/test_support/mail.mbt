///|
pub async fn set_bob_email(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'bob@example.com' WHERE name_key = 'bob'",
  )
}

///|
pub async fn delete_invitation(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute("DELETE FROM invitation WHERE id = $1", params=[id])
}

///|
pub async fn has_unlinked_mail(client : @database.Database) -> Bool {
  client.query_opt("SELECT id FROM email_outbox WHERE invitation_id IS NULL")
  is Some(_)
}

///|
pub async fn enqueue_plain_mail(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox (to_email, subject, body) VALUES ('guest@example.com', 'Plain email', 'Message')",
  )
}

///|
pub async fn mark_invitation_mail_failed(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE email_outbox SET last_error = 'old failure' WHERE invitation_id = $1",
    params=[id],
  )
}

///|
pub async fn expire_mail_claim(
  client : @database.Database,
  message_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE email_outbox SET locked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-6 minutes', 'YYYY-MM-DD HH24:MI:SS') WHERE id = $1",
    params=[message_id],
  )
}

///|
pub async fn enqueue_fixture_mail(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox(to_email,subject,body) VALUES('guest@example.com','Message','Fixture')",
  )
}

///|
pub struct MailClaimRow {
  status : String
  locked_by : String
  attempt_count : Int64
  last_error : String?
}

///|
pub async fn mail_claim(
  client : @database.Database,
  current_id : Int64,
) -> MailClaimRow {
  let row = client.query_one(
    "SELECT status,locked_by,attempt_count,last_error FROM email_outbox WHERE id=$1",
    params=[current_id],
  )
  {
    status: row.get_name("status"),
    locked_by: row.get_name("locked_by"),
    attempt_count: row.get_name("attempt_count"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub struct DeliveredMailRow {
  status : String
  provider_message_id : String
}

///|
pub async fn delivered_mail(
  client : @database.Database,
  current_id : Int64,
) -> DeliveredMailRow {
  let row = client.query_one(
    "SELECT status,provider_message_id FROM email_outbox WHERE id=$1",
    params=[current_id],
  )
  {
    status: row.get_name("status"),
    provider_message_id: row.get_name("provider_message_id"),
  }
}

///|
pub async fn enable_admin_notifications(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email = 'admin@example.com' WHERE id = 3;
      #|INSERT INTO notification_preferences(user_id, email_enabled) VALUES (3, TRUE);
      #|INSERT INTO issue(repository_id, number, author_id, title) VALUES (1, 1, 1, 'Private issue');
      #|INSERT INTO notification_subscription(thread_id, user_id) SELECT id, 3 FROM collaboration_thread;
      #|INSERT INTO issue_activity(issue_id, actor_id, kind, body) VALUES (1, 1, 'comment', 'Secret reply');
    ),
  )
}

///|
pub async fn restore_admin_notifications(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET is_site_admin = TRUE, email = 'admin@example.com' WHERE id = 3;
      #|UPDATE notification_preferences SET email_enabled = TRUE WHERE user_id = 3;
      #|UPDATE notification_subscription SET subscribed = TRUE WHERE user_id = 3;
      #|INSERT INTO issue_activity(issue_id, actor_id, kind, body) VALUES (1, 1, 'comment', 'Another reply');
    ),
  )
}

///|
pub async fn revoke_notification_access(
  client : @database.Database,
  revoked : String,
) -> Int32 {
  client.execute(
    match revoked {
      "preference" =>
        "UPDATE notification_preferences SET email_enabled = FALSE WHERE user_id = 3"
      "subscription" =>
        "UPDATE notification_subscription SET subscribed = FALSE WHERE user_id = 3"
      "address" =>
        "UPDATE \"user\" SET email = 'other@example.com' WHERE id = 3"
      _ => "UPDATE \"user\" SET is_site_admin = FALSE WHERE id = 3"
    },
  )
}

///|
pub async fn configure_notification_recipient(
  client : @database.Database,
) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email='admin@example.com' WHERE id=3;
      #|INSERT INTO notification_preferences(user_id,email_enabled) VALUES(3,TRUE);
      #|INSERT INTO issue(repository_id,number,author_id,title) VALUES(1,1,1,'Moved issue');
      #|INSERT INTO notification_subscription(thread_id,user_id) SELECT id,3 FROM collaboration_thread;
      #|INSERT INTO issue_activity(issue_id,actor_id,kind,body) VALUES(1,1,'comment','A new reply');
    ),
  )
}

///|
pub async fn begin_demo_transfer(client : @database.Database) -> Unit {
  client.batch_execute(
    "INSERT INTO repository_transfer(repository_id,target_team_id,name) VALUES(1,3,'demo'); UPDATE repository SET ready=FALSE WHERE id=1;",
  )
}

///|
pub struct NotificationMailRow {
  status : String
  body : String
  locked_by : String?
}

///|
pub async fn notification_mail(
  client : @database.Database,
) -> NotificationMailRow {
  let row = client.query_one(
    "SELECT status,body,locked_by FROM email_outbox WHERE template='collaboration_notification'",
  )
  {
    status: row.get_name("status"),
    body: row.get_name("body"),
    locked_by: row.get_name("locked_by"),
  }
}

///|
pub async fn finish_demo_transfer(client : @database.Database) -> Unit {
  client.batch_execute(
    "DELETE FROM repository_transfer WHERE repository_id=1; UPDATE repository SET ready=TRUE WHERE id=1;",
  )
}

///|
pub async fn retry_notification_mail(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE email_outbox SET next_attempt_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') WHERE template='collaboration_notification' AND status='pending'",
  )
}

///|
pub struct OnlyMessageRow {
  status : String
  body : String
}

///|
pub async fn only_message(client : @database.Database) -> OnlyMessageRow {
  let row = client.query_one("SELECT body, status FROM email_outbox")
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn invalidate_reset_mail(
  client : @database.Database,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "expire_password_reset" =>
        "UPDATE password_reset SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS')"
      "use_password_reset" =>
        "UPDATE password_reset SET used_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')"
      "disable_alice" => "UPDATE \"user\" SET status = 'disabled' WHERE id = 1"
      "change_alice_email" =>
        "UPDATE \"user\" SET email = 'other@example.com' WHERE id = 1"
      "delete_alice" => "DELETE FROM \"user\" WHERE id = 1"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn enqueue_alice_mail(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox (to_email, subject, body) VALUES ('alice@example.com', 'Ordinary email', 'Unchanged')",
  )
}

///|
pub struct ResetMessageRow {
  status : String
  body : String
}

///|
pub async fn reset_message(client : @database.Database) -> ResetMessageRow {
  let row = client.query_one(
    "SELECT body, status FROM email_outbox WHERE template = 'password_reset'",
  )
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn invalidate_registration_mail(
  client : @database.Database,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "expire_verification" =>
        "UPDATE registration_email_verification SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS')"
      "expire_registration_code" =>
        "UPDATE registration_code SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS')"
      "revoke_registration_code" =>
        "UPDATE registration_code SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')"
      "redeem_registration_code" =>
        "UPDATE registration_code SET redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn enqueue_guest_mail(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox (to_email, subject, body) VALUES ('guest@example.com', 'Ordinary email', 'Unchanged')",
  )
}

///|
pub struct RegistrationMessageRow {
  status : String
  body : String
}

///|
pub async fn registration_message(
  client : @database.Database,
) -> RegistrationMessageRow {
  let row = client.query_one(
    "SELECT body, status FROM email_outbox WHERE template = 'registration_verification'",
  )
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn enqueue_settings_mail(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox (to_email, subject, body) VALUES ('reader@example.com', 'Live SMTP', 'Invitation body')",
  )
}

///|
pub async fn sent_mail_count(client : @database.Database) -> Int64 {
  client
  .query_one("SELECT count(*) AS count FROM email_outbox WHERE status = 'sent'")
  .get_name("count")
}

///|
pub async fn redeem_code_as_bob(
  client : @database.Database,
  oldest_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE registration_code SET redeemed_by_user_id = 2, redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') WHERE id = $1",
    params=[oldest_id],
  )
}
