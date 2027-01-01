///|
pub async fn set_bob_email(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'bob@example.com'
    #|WHERE name_key = 'bob'
  client.execute(sql)
}

///|
pub async fn delete_invitation(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM invitation
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn has_unlinked_mail(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM email_outbox
    #|WHERE invitation_id IS NULL
  client.query_opt(sql) is Some(_)
}

///|
pub async fn enqueue_plain_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body)
    #|VALUES ('guest@example.com', 'Plain email', 'Message')
  client.execute(sql)
}

///|
pub async fn mark_invitation_mail_failed(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET last_error = 'old failure'
    #|WHERE invitation_id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn expire_mail_claim(
  client : @database.Database,
  message_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  locked_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-6 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
  client.execute(sql, params=[message_id])
}

///|
pub async fn enqueue_fixture_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body)
    #|VALUES ('guest@example.com', 'Message', 'Fixture')
  client.execute(sql)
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
  let sql =
    // language = SQL
    #|SELECT status, locked_by, attempt_count, last_error
    #|FROM email_outbox
    #|WHERE id = $1
  let row = client.query_one(sql, params=[current_id])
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
  let sql =
    // language = SQL
    #|SELECT status, provider_message_id
    #|FROM email_outbox
    #|WHERE id = $1
  let row = client.query_one(sql, params=[current_id])
  {
    status: row.get_name("status"),
    provider_message_id: row.get_name("provider_message_id"),
  }
}

///|
pub async fn enable_admin_notifications(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'admin@example.com'
    #|WHERE id = 3;
    #|
    #|INSERT INTO notification_preferences (user_id, email_enabled)
    #|VALUES (3, TRUE);
    #|
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 'Private issue');
    #|
    #|INSERT INTO notification_subscription (thread_id, user_id)
    #|SELECT id, 3
    #|FROM collaboration_thread;
    #|
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 1, 'comment', 'Secret reply');
  client.batch_execute(sql)
}

///|
pub async fn restore_admin_notifications(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET is_site_admin = TRUE,
    #|  email = 'admin@example.com'
    #|WHERE id = 3;
    #|
    #|UPDATE notification_preferences
    #|SET email_enabled = TRUE
    #|WHERE user_id = 3;
    #|
    #|UPDATE notification_subscription
    #|SET subscribed = TRUE
    #|WHERE user_id = 3;
    #|
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 1, 'comment', 'Another reply');
  client.batch_execute(sql)
}

///|
pub async fn revoke_notification_access(
  client : @database.Database,
  revoked : String,
) -> Int32 {
  let update_notification_preferences_sql =
    // language = SQL
    #|UPDATE notification_preferences
    #|SET email_enabled = FALSE
    #|WHERE user_id = 3
  let update_notification_subscription_sql =
    // language = SQL
    #|UPDATE notification_subscription
    #|SET subscribed = FALSE
    #|WHERE user_id = 3
  let change_recipient_email_sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'other@example.com'
    #|WHERE id = 3
  client.execute(
    match revoked {
      "preference" => update_notification_preferences_sql
      "subscription" => update_notification_subscription_sql
      "address" => change_recipient_email_sql
      _ => revoke_admin_sql
    },
  )
}

///|
pub async fn configure_notification_recipient(
  client : @database.Database,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'admin@example.com'
    #|WHERE id = 3;
    #|
    #|INSERT INTO notification_preferences (user_id, email_enabled)
    #|VALUES (3, TRUE);
    #|
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 'Moved issue');
    #|
    #|INSERT INTO notification_subscription (thread_id, user_id)
    #|SELECT id, 3
    #|FROM collaboration_thread;
    #|
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 1, 'comment', 'A new reply');
  client.batch_execute(sql)
}

///|
pub async fn begin_demo_transfer(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_transfer (repository_id, target_namespace_id, name)
    #|VALUES (1, 3, 'demo');
    #|
    #|UPDATE repository
    #|SET ready = FALSE
    #|WHERE id = 1;
  client.batch_execute(sql)
}

///|
pub struct NotificationMailRow {
  status : String
  body : String
  attempt_count : Int64
  locked_by : String?
}

///|
pub async fn notification_mail(
  client : @database.Database,
) -> NotificationMailRow {
  let sql =
    // language = SQL
    #|SELECT status, body, attempt_count, locked_by
    #|FROM email_outbox
    #|WHERE template = 'collaboration_notification'
  let row = client.query_one(sql)
  {
    status: row.get_name("status"),
    body: row.get_name("body"),
    attempt_count: row.get_name("attempt_count"),
    locked_by: row.get_name("locked_by"),
  }
}

///|
pub async fn finish_demo_transfer(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM repository_transfer
    #|WHERE repository_id = 1;
    #|
    #|UPDATE repository
    #|SET ready = TRUE
    #|WHERE id = 1;
  client.batch_execute(sql)
}

///|
pub async fn retry_notification_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE template = 'collaboration_notification'
    #|  AND status = 'pending'
  client.execute(sql)
}

///|
pub struct OnlyMessageRow {
  status : String
  body : String
}

///|
pub async fn only_message(client : @database.Database) -> OnlyMessageRow {
  let sql =
    // language = SQL
    #|SELECT body, status
    #|FROM email_outbox
  let row = client.query_one(sql)
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn invalidate_reset_mail(
  client : @database.Database,
  mutation : String,
) -> Unit {
  let use_reset_sql =
    // language = SQL
    #|UPDATE password_reset
    #|SET used_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.batch_execute(
    match mutation {
      "expire_password_reset" => update_password_reset_sql
      "use_password_reset" => use_reset_sql
      "disable_alice" => disable_user_sql
      "change_alice_email" => change_user_email_sql
      "delete_alice" => delete_user_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn enqueue_alice_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body)
    #|VALUES ('alice@example.com', 'Ordinary email', 'Unchanged')
  client.execute(sql)
}

///|
pub struct ResetMessageRow {
  status : String
  body : String
}

///|
pub async fn reset_message(client : @database.Database) -> ResetMessageRow {
  let row = client.query_one(select_email_outbox_sql)
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn invalidate_registration_mail(
  client : @database.Database,
  mutation : String,
) -> Unit {
  let update_registration_email_verification_sql =
    // language = SQL
    #|UPDATE registration_email_verification
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  let expire_registration_code_sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  let revoke_registration_code_sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  let redeem_registration_code_sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.batch_execute(
    match mutation {
      "expire_verification" => update_registration_email_verification_sql
      "expire_registration_code" => expire_registration_code_sql
      "revoke_registration_code" => revoke_registration_code_sql
      "redeem_registration_code" => redeem_registration_code_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn enqueue_guest_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body)
    #|VALUES ('guest@example.com', 'Ordinary email', 'Unchanged')
  client.execute(sql)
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
  let sql =
    // language = SQL
    #|SELECT body, status
    #|FROM email_outbox
    #|WHERE template = 'registration_verification'
  let row = client.query_one(sql)
  { status: row.get_name("status"), body: row.get_name("body"), }
}

///|
pub async fn enqueue_settings_mail(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body)
    #|VALUES ('reader@example.com', 'Live SMTP', 'Invitation body')
  client.execute(sql)
}

///|
pub async fn sent_mail_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS count
    #|FROM email_outbox
    #|WHERE status = 'sent'
  client.query_one(sql).get_name("count")
}

///|
pub async fn redeem_code_as_bob(
  client : @database.Database,
  oldest_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE registration_code
    #|SET
    #|  redeemed_by_user_id = 2,
    #|  redeemed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  client.execute(sql, params=[oldest_id])
}

///|
/// Allow the cleanup sweep's plain read, then block SELECT FOR KEY SHARE
/// before a worker can pick a notification. Use only in a private fixture.
pub async fn hold_notification_selection(
  tx : @database.DbTransaction,
  make_private~ : Bool = false,
) -> Unit {
  let hold =
    // language = SQL
    #|LOCK TABLE repository IN EXCLUSIVE MODE
  let hide =
    // language = SQL
    #|UPDATE repository SET visibility = 'private' WHERE id = 1
  ignore(tx.execute(hold))
  if make_private {
    ignore(tx.execute(hide))
  }
}

///|
pub struct InvitationMailRow {
  status : String
  body : String
  last_error : String?
  locked_at : String?
  locked_by : String?
}

///|
pub async fn invitation_mail(
  client : @database.Database,
  id : Int64?,
) -> InvitationMailRow {
  let sql =
    // language = SQL
    #|SELECT status, body, last_error, locked_at, locked_by
    #|FROM email_outbox
    #|WHERE template = 'team_invitation'
    #|  AND invitation_id IS NOT DISTINCT FROM $1
  let row = client.query_one(sql, params=[id])
  {
    status: row.get_name("status"),
    body: row.get_name("body"),
    last_error: row.get_name("last_error"),
    locked_at: row.get_name("locked_at"),
    locked_by: row.get_name("locked_by"),
  }
}

///|
pub async fn revoke_invitation_in_progress(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation SET status = 'revoked' WHERE id = $1
  tx.execute(sql, params=[id])
}
