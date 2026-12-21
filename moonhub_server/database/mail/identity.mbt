///|
pub async fn enqueue_invitation(
  tx : @database.DbTransaction,
  invitation_id : Int64,
  email : String,
  subject : String,
  body : String,
) -> Int32 {
  let email_params : Array[&@pgclient.ToSql] = [
    invitation_id, email, subject, body,
  ]
  tx.execute(
    (
      #|INSERT INTO email_outbox (
      #|  invitation_id,
      #|  to_email,
      #|  subject,
      #|  body,
      #|  template
      #|)
      #|VALUES (
      #|  $1,
      #|  $2,
      #|  $3,
      #|  $4,
      #|  'team_invitation'
      #|)
    ),
    params=email_params,
  )
}

///|
pub async fn resend_invitation(
  client : @database.Database,
  invitation_id : Int64,
  team_id : Int64,
) -> Int32 {
  client.execute(
    (
      #|UPDATE email_outbox
      #|SET status = 'pending',
      #|    attempt_count = 0,
      #|    next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
      #|    locked_at = NULL,
      #|    locked_by = NULL,
      #|    last_error = NULL,
      #|    provider_message_id = NULL,
      #|    sent_at = NULL
      #|WHERE id = (
      #|  SELECT email_outbox.id
      #|  FROM email_outbox
      #|  JOIN invitation ON invitation.id = email_outbox.invitation_id
      #|  WHERE invitation.id = $1
      #|    AND invitation.team_id = $2
      #|    AND invitation.kind = 'team_member'
      #|    AND invitation.status = 'sent'
      #|    AND invitation.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      #|    AND email_outbox.status IN ('pending', 'failed')
      #|    AND email_outbox.last_error IS NOT NULL
      #|    AND email_outbox.locked_at IS NULL
      #|  ORDER BY email_outbox.id DESC
      #|  LIMIT 1
      #|)
    ),
    params=[invitation_id, team_id],
  )
}

///|
pub async fn enqueue_verification(
  tx : @database.DbTransaction,
  id : Int64,
  email : String,
  body : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO email_outbox (registration_verification_id, to_email, subject, body, template)
      #|VALUES ($1, $2, 'Verify your MoonHub email address', $3, 'registration_verification')
    ),
    params=[id, email, body],
  )
}

///|
pub async fn enqueue_reset(
  tx : @database.DbTransaction,
  reset_id : Int64,
  email : String,
  body : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO email_outbox (password_reset_id, to_email, subject, body, template)
      #|VALUES ($1, $2, 'Reset your Moonhub password', $3, 'password_reset')
    ),
    params=[reset_id, email, body],
  )
}

///|
pub async fn invalidate_resets(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE email_outbox SET body = 'Password reset code is no longer valid.',
      #|  status = CASE WHEN status = 'pending' THEN 'failed' ELSE status END,
      #|  locked_at = NULL, locked_by = NULL
      #|WHERE template = 'password_reset' AND password_reset_id IN (
      #|  SELECT id FROM password_reset WHERE user_id = $1
      #|)
    ),
    params=[user_id.0],
  )
}

///|
pub async fn enqueue_password_changed(
  tx : @database.DbTransaction,
  email : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO email_outbox (to_email, subject, body, template)
      #|VALUES ($1, 'Your Moonhub password was changed',
      #|  'Your Moonhub password was reset, all previous sessions were signed out and all access tokens were revoked. If this was not you, contact your site administrator immediately.',
      #|  'password_changed')
    ),
    params=[email],
  )
}
