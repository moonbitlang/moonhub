///|
pub(all) struct InvitationCredentials {
  email : String
  name_key : String
  expires_at : String
  subject : String
  body : String
  email_status : String
  email_sent_at : String?
  email_last_error : String?
}

///|
pub async fn invitation_credentials(
  client : @database.Database,
  invitation_id : Int64,
  team_id : Int64,
) -> InvitationCredentials? {
  let sql =
    // language = SQL
    #|SELECT
    #|  i.email,
    #|  i.name_key,
    #|  i.expires_at,
    #|  e.subject,
    #|  e.body,
    #|  e.status AS email_status,
    #|  e.sent_at AS email_sent_at,
    #|  e.last_error AS email_last_error
    #|FROM invitation AS i
    #|JOIN namespace AS n ON n.organization_id = i.organization_id
    #|JOIN email_outbox AS e ON e.invitation_id = i.id
    #|WHERE i.id = $1
    #|  AND n.id = $2
    #|  AND i.kind = 'organization_member'
    #|  AND i.invited_user_id IS NULL
    #|  AND i.status = 'sent'
    #|  AND i.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND e.template = 'team_invitation'
    #|ORDER BY e.id DESC
    #|LIMIT 1
  client
  .query_opt(sql, params=[invitation_id, team_id])
  .map(row => {
    email: row.get_name("email"),
    name_key: row.get_name("name_key"),
    expires_at: row.get_name("expires_at"),
    subject: row.get_name("subject"),
    body: row.get_name("body"),
    email_status: row.get_name("email_status"),
    email_sent_at: row.get_name("email_sent_at"),
    email_last_error: row.get_name("email_last_error"),
  })
}
