///|
pub(all) struct SmtpSettings {
  host : String
  port : Int32
  security : String
  auth : String
  username : String
  password : String
  tls_trust : String
  tls_root_cert_file : String
  helo_name : String
  from : String
}

///|
pub(all) struct MailSettings {
  transport : String
  smtp : SmtpSettings
}

///|
pub async fn settings(client : @database.Database) -> MailSettings? {
  let sql =
    // language = SQL
    #|SELECT
    #|  transport,
    #|  smtp_host,
    #|  smtp_port,
    #|  smtp_security,
    #|  smtp_auth,
    #|  smtp_username,
    #|  smtp_password,
    #|  smtp_tls_trust,
    #|  smtp_tls_root_cert_file,
    #|  smtp_helo_name,
    #|  smtp_from
    #|FROM mail_settings
    #|WHERE id = 1
  client
  .query_opt(sql)
  .map(row => {
    transport: row.get_name("transport"),
    smtp: {
      host: row.get_name("smtp_host"),
      port: (row.get_name("smtp_port") : Int64).to_int(),
      security: row.get_name("smtp_security"),
      auth: row.get_name("smtp_auth"),
      username: row.get_name("smtp_username"),
      password: row.get_name("smtp_password"),
      tls_trust: row.get_name("smtp_tls_trust"),
      tls_root_cert_file: row.get_name("smtp_tls_root_cert_file"),
      helo_name: row.get_name("smtp_helo_name"),
      from: row.get_name("smtp_from"),
    },
  })
}

///|
pub struct ClaimedEmail {
  id : Int64
  claim : String
  to_email : String
  subject : String
  body : String
}

///|
let unleased_pending_sql =
  // language = SQL
  #|status = 'pending' AND (
  #|  locked_at IS NULL
  #|  OR locked_at <= to_char(
  #|    clock_timestamp() AT TIME ZONE 'UTC' - interval '5 minutes',
  #|    'YYYY-MM-DD HH24:MI:SS'
  #|  )
  #|)

///|
let active_invitation_sql =
  // language = SQL
  #|invitation.id = email_outbox.invitation_id
  #|AND invitation.status = 'sent'
  #|AND invitation.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')

///|
pub async fn claim_next_email(
  tx : @database.DbTransaction,
  worker_id : String,
) -> ClaimedEmail? {
  let invalidate_reset_mail_sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  body = 'Password reset code is no longer valid.',
    #|  status = CASE WHEN status = 'pending' THEN 'failed' ELSE status END,
    #|  locked_at = NULL,
    #|  locked_by = NULL
    #|WHERE template = 'password_reset'
    #|  AND body <> 'Password reset code is no longer valid.'
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM password_reset AS r
    #|    JOIN "user" AS u ON u.id = r.user_id
    #|    WHERE r.id = email_outbox.password_reset_id
    #|      AND r.used_at IS NULL
    #|      AND r.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|      AND u.status = 'active'
    #|      AND u.email = r.email
    #|  )
  let invalidate_verification_mail_sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  body = 'Registration verification code is no longer valid.',
    #|  status = 'failed',
    #|  locked_at = NULL,
    #|  locked_by = NULL
    #|WHERE template = 'registration_verification'
    #|  AND status IN ('pending', 'failed')
    #|  AND body <> 'Registration verification code is no longer valid.'
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM registration_email_verification v
    #|    JOIN registration_code c ON c.id = v.registration_code_id
    #|    WHERE v.id = email_outbox.registration_verification_id
    #|      AND v.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|      AND c.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|      AND c.redeemed_at IS NULL
    #|      AND c.revoked_at IS NULL
    #|  )
  let transferring_sql =
    // language = SQL
    #|EXISTS (
    #|  SELECT 1
    #|  FROM collaboration_notification n
    #|  JOIN collaboration_event e ON e.id = n.event_id
    #|  JOIN collaboration_thread t ON t.id = e.thread_id
    #|  JOIN repository_transfer x ON x.repository_id = t.repository_id
    #|  WHERE n.id = email_outbox.notification_id
    #|)
  // Explicit assignments and review requests bypass a discussion mute.
  let deliverable_sql =
    // language = SQL
    #|EXISTS (
    #|  SELECT 1
    #|  FROM collaboration_notification_visible v
    #|  JOIN "user" u ON u.id = v.user_id
    #|  JOIN notification_preferences p ON p.user_id = u.id
    #|    AND p.email_enabled = TRUE
    #|  JOIN collaboration_notification n ON n.id = v.id
    #|  JOIN collaboration_event e ON e.id = n.event_id
    #|  LEFT JOIN notification_subscription s ON s.thread_id = v.thread_id
    #|    AND s.user_id = u.id
    #|  WHERE v.id = email_outbox.notification_id
    #|    AND u.email = email_outbox.to_email
    #|    AND (e.recipient_id = u.id OR s.subscribed = TRUE)
    #|)
  let fail_notification_mail_sql =
    // language = SQL
    $|UPDATE email_outbox
    $|SET
    $|  status = 'failed',
    $|  body = 'Collaboration notification is no longer deliverable.',
    $|  locked_at = NULL,
    $|  locked_by = NULL
    $|WHERE template = 'collaboration_notification'
    $|  AND status = 'pending'
    $|  AND NOT \{transferring_sql}
    $|  AND NOT \{deliverable_sql}
  let select_email_outbox_sql =
    // language = SQL
    $|SELECT id, to_email, subject, body
    $|FROM email_outbox
    $|WHERE \{unleased_pending_sql}
    $|  AND next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    $|  AND (notification_id IS NULL OR EXISTS (
    $|    SELECT 1 FROM collaboration_notification n
    $|    JOIN collaboration_event e ON e.id=n.event_id
    $|    JOIN collaboration_thread t ON t.id=e.thread_id
    $|    JOIN repository r ON r.id=t.repository_id
    $|    WHERE n.id=email_outbox.notification_id AND r.ready
    $|    FOR KEY SHARE OF r SKIP LOCKED))
    $|  AND NOT \{transferring_sql}
    $|  AND (
    $|    (invitation_id IS NULL AND template <> 'team_invitation')
    $|    OR EXISTS (
    $|      SELECT 1
    $|      FROM invitation
    $|      WHERE \{active_invitation_sql}
    $|    )
    $|  )
    $|  AND (
    $|    template <> 'registration_verification'
    $|    OR EXISTS (
    $|      SELECT 1
    $|      FROM registration_email_verification v
    $|      JOIN registration_code c ON c.id = v.registration_code_id
    $|      WHERE v.id = email_outbox.registration_verification_id
    $|        AND v.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    $|        AND c.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    $|        AND c.redeemed_at IS NULL
    $|        AND c.revoked_at IS NULL
    $|    )
    $|  )
    $|ORDER BY next_attempt_at, id
    $|LIMIT 1 FOR UPDATE SKIP LOCKED
  // Identity updates lock the invitation first. Never wait for it with
  // an outbox row locked, and hold its status stable through claim commit.
  let lock_mail_sql =
    // language = SQL
    $|UPDATE email_outbox
    $|SET
    $|  locked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    $|  locked_by = $1 || ':' || gen_random_uuid()::text,
    $|  attempt_count = attempt_count + 1
    $|WHERE id = $2
    $|  AND \{unleased_pending_sql}
    $|  AND (
    $|    (invitation_id IS NULL AND template <> 'team_invitation')
    $|    OR EXISTS (
    $|      SELECT 1 FROM invitation WHERE \{active_invitation_sql}
    $|      FOR SHARE SKIP LOCKED
    $|    )
    $|  )
    $|  AND (template <> 'collaboration_notification'
    $|       OR (NOT \{transferring_sql} AND \{deliverable_sql}))
    $|RETURNING locked_by
  let fail_picked_notification_sql =
    // language = SQL
    $|\{fail_notification_mail_sql} AND id = $1
  let _ = tx.execute(invalidate_reset_mail_sql)
  ignore(tx.execute(invalidate_verification_mail_sql))
  ignore(tx.execute(fail_notification_mail_sql))
  let picked = tx.query_opt(select_email_outbox_sql)
  if picked is Some(row) {
    let id : Int64 = row.get_name("id")
    // A fresh Read Committed snapshot after locking the repository and
    // outbox row fences revocations that committed during the initial sweep.
    let claimed = tx.query_opt(lock_mail_sql, params=[worker_id, id])
    if claimed is Some(claimed) {
      Some({
        id,
        claim: claimed.get_name("locked_by"),
        to_email: row.get_name("to_email"),
        subject: row.get_name("subject"),
        body: row.get_name("body"),
      })
    } else {
      ignore(tx.execute(fail_picked_notification_sql, params=[id]))
      None
    }
  } else {
    None
  }
}

///|
pub async fn mark_delivered(
  client : @database.Database,
  provider_message_id : String,
  id : Int64,
  claim : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  status = 'sent',
    #|  sent_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  provider_message_id = $1,
    #|  body = CASE template
    #|    WHEN 'password_reset' THEN 'Password reset code removed after delivery.'
    #|    WHEN 'registration_verification' THEN 'Verification code removed after delivery.'
    #|    ELSE body
    #|  END,
    #|  locked_at = NULL,
    #|  locked_by = NULL,
    #|  last_error = NULL
    #|WHERE id = $2
    #|  AND status = 'pending'
    #|  AND locked_by = $3
  client.execute(sql, params=[provider_message_id, id, claim])
}

///|
pub async fn mark_failed(
  client : @database.Database,
  error : String,
  id : Int64,
  claim : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  status = CASE WHEN attempt_count >= 10 THEN 'failed' ELSE 'pending' END,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + (LEAST(attempt_count, 10)) * interval '1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  ),
    #|  locked_at = NULL,
    #|  locked_by = NULL,
    #|  last_error = $1
    #|WHERE id = $2
    #|  AND status = 'pending'
    #|  AND locked_by = $3
  client.execute(sql, params=[error, id, claim])
}
