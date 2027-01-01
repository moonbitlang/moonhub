///|
pub async fn enqueue_invitation(
  tx : @database.DbTransaction,
  invitation_id : Int64,
  email : String,
  subject : String,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (invitation_id, to_email, subject, body, template)
    #|VALUES ($1, $2, $3, $4, 'team_invitation')
  let email_params : Array[&@pgclient.ToSql] = [
    invitation_id, email, subject, body,
  ]
  tx.execute(sql, params=email_params)
}

///|
pub async fn resend_invitation(
  client : @database.Database,
  invitation_id : Int64,
  team_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  status = 'pending',
    #|  attempt_count = 0,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  locked_at = NULL,
    #|  locked_by = NULL,
    #|  last_error = NULL,
    #|  provider_message_id = NULL,
    #|  sent_at = NULL
    #|WHERE id = (
    #|  SELECT email_outbox.id
    #|  FROM email_outbox
    #|  JOIN invitation ON invitation.id = email_outbox.invitation_id
    #|  JOIN namespace n ON n.organization_id = invitation.organization_id
    #|  WHERE invitation.id = $1
    #|    AND n.id = $2
    #|    AND invitation.kind = 'organization_member'
    #|    AND invitation.status = 'sent'
    #|    AND invitation.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    AND email_outbox.status IN ('pending', 'failed')
    #|    AND email_outbox.last_error IS NOT NULL
    #|    AND email_outbox.locked_at IS NULL
    #|  ORDER BY email_outbox.id DESC
    #|  LIMIT 1
    #|  FOR SHARE OF invitation SKIP LOCKED
    #|  FOR UPDATE OF email_outbox SKIP LOCKED
    #|)
  client.execute(sql, params=[invitation_id, team_id])
}

///|
pub async fn enqueue_verification(
  tx : @database.DbTransaction,
  id : Int64,
  email : String,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (registration_verification_id, to_email, subject, body, template)
    #|VALUES ($1, $2, 'Verify your MoonHub email address', $3, 'registration_verification')
  tx.execute(sql, params=[id, email, body])
}

///|
pub async fn enqueue_reset(
  tx : @database.DbTransaction,
  reset_id : Int64,
  email : String,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (password_reset_id, to_email, subject, body, template)
    #|VALUES ($1, $2, 'Reset your Moonhub password', $3, 'password_reset')
  tx.execute(sql, params=[reset_id, email, body])
}

///|
pub async fn invalidate_resets(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  body = 'Password reset code is no longer valid.',
    #|  status = CASE WHEN status = 'pending' THEN 'failed' ELSE status END,
    #|  locked_at = NULL,
    #|  locked_by = NULL
    #|WHERE template = 'password_reset'
    #|  AND password_reset_id IN (
    #|    SELECT id
    #|    FROM password_reset
    #|    WHERE user_id = $1
    #|  )
  tx.execute(sql, params=[user_id.0])
}

///|
pub async fn enqueue_password_changed(
  tx : @database.DbTransaction,
  email : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (to_email, subject, body, template)
    #|VALUES
    #|  (
    #|    $1,
    #|    'Your Moonhub password was changed',
    #|    'Your Moonhub password was reset, all previous sessions were signed out and all access tokens were revoked. If this was not you, contact your site administrator immediately.',
    #|    'password_changed'
    #|  )
  tx.execute(sql, params=[email])
}

///|
let invalid_invitation_update_sql =
  // language = SQL
  #|UPDATE email_outbox
  #|SET status = 'failed',
  #|    body = 'Invitation is no longer valid.',
  #|    last_error = 'Invitation is no longer valid.',
  #|    locked_at = NULL,
  #|    locked_by = NULL

///|
pub async fn invalidate_invitations(
  tx : @database.DbTransaction,
  invitation_ids : Array[Int64],
) -> Unit {
  let sql =
    // language = SQL
    $|\{invalid_invitation_update_sql}
    $|WHERE invitation_id = ANY($1::bigint[])
    $|  AND \{unleased_pending_sql}
  if !invitation_ids.is_empty() {
    ignore(tx.execute(sql, params=[invitation_ids]))
  }
}

///|
pub async fn sweep_invalid_invitations(tx : @database.DbTransaction) -> Int32 {
  let sql =
    // language = SQL
    $|WITH invalid AS (
    $|  SELECT id FROM email_outbox
    $|  WHERE \{unleased_pending_sql}
    $|    AND (template = 'team_invitation' OR invitation_id IS NOT NULL)
    $|    AND NOT EXISTS (
    $|      SELECT 1 FROM invitation WHERE \{active_invitation_sql}
    $|    )
    $|  ORDER BY next_attempt_at, id
    $|  LIMIT 32 FOR UPDATE SKIP LOCKED
    $|)
    $|\{invalid_invitation_update_sql}
    $|FROM invalid WHERE email_outbox.id = invalid.id
  tx.execute(sql)
}
