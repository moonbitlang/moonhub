///|
pub async fn has_site_admin(client : @database.DbClient) -> Bool {
  let admin_sql =
    #|SELECT id
    #|FROM "user"
    #|WHERE is_site_admin = 1
    #|  AND status = 'active'
    #|LIMIT 1
  client.query_opt(admin_sql) is Some(_)
}

///|
pub async fn insert_root_invitation(
  client : @database.DbClient,
  name_key : String,
  password_hash : String,
) -> Int32 {
  let sql =
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  is_site_admin,
    #|  expires_at
    #|)
    #|VALUES (
    #|  'root',
    #|  lower(? || '@localhost'),
    #|  ?,
    #|  ?,
    #|  ?,
    #|  1,
    #|  datetime('now', '+365 days')
    #|)
    #|ON CONFLICT DO NOTHING
  client.execute(sql, params=[name_key, name_key, name_key, password_hash])
}

///|
fn login_query(by_email : Bool) -> String {
  let column = if by_email { "email" } else { "name_key" }
  (
    $|SELECT * FROM (
    $|  SELECT id, password_hash, status, 0 AS invitation FROM "user"
    $|  WHERE \{column} = ?
    $|  UNION ALL
    $|  SELECT id, password_hash, status, 1 AS invitation FROM invitation
    $|  WHERE \{column} = ? AND invited_user_id IS NULL AND status = 'sent'
    $|    AND expires_at > datetime('now') AND password_hash <> ''
    $|) AS credential ORDER BY invitation, id DESC LIMIT 1
  )
}

///|
pub struct LoginCredential {
  id : Int64
  status : String
  password_hash : String
  invitation : Bool
}

///|
fn decode_login(row : @database.DbRow) -> LoginCredential raise {
  {
    id: row.get_name("id"),
    status: row.get_name("status"),
    password_hash: row.get_name("password_hash"),
    invitation: row.get_name("invitation"),
  }
}

///|
pub async fn lookup_login(
  client : @database.DbClient,
  identifier : String,
  by_email : Bool,
) -> LoginCredential? {
  let login_sql = login_query(by_email)
  let params : Array[&@database.DbParam] = [identifier, identifier]
  client.query_opt(login_sql, params~).map(row => decode_login(row))
}

///|
pub async fn recheck_login(
  tx : @database.DbTransaction,
  identifier : String,
  by_email : Bool,
) -> LoginCredential? {
  let login_sql = login_query(by_email)
  let params : Array[&@database.DbParam] = [identifier, identifier]
  tx.query_opt(login_sql, params~).map(row => decode_login(row))
}

///|
pub async fn session_user(
  client : @database.DbClient,
  token_hash : String,
) -> @domain.CurrentUser? {
  let sql =
    #|SELECT
    #|  "user".id,
    #|  "user".name_key,
    #|  "user".display_name,
    #|  "user".is_site_admin,
    #|  (SELECT time_zone FROM user_preferences WHERE user_id = "user".id) AS time_zone
    #|FROM session
    #|JOIN "user" ON "user".id = session.user_id
    #|WHERE session.token_hash = ?
    #|  AND session.revoked_at IS NULL
    #|  AND session.expires_at > datetime('now')
    #|  AND "user".status = 'active'
  client
  .query_opt(sql, params=[token_hash])
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: row.get_name("time_zone"),
  })
}

///|
pub async fn touch_session(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE session SET last_seen_at = datetime('now') WHERE token_hash = ?",
    params=[token_hash],
  )
}

///|
pub async fn invitation_session(
  client : @database.DbClient,
  token_hash : String,
) -> InvitationSession? {
  let sql =
    #|SELECT
    #|  invitation_session.id,
    #|  invitation_session.invitation_id,
    #|  invitation.name_key,
    #|  invitation.display_name,
    #|  invitation.kind <> 'root' AS requires_registration_code
    #|FROM invitation_session
    #|JOIN invitation ON invitation.id = invitation_session.invitation_id
    #|WHERE invitation_session.token_hash = ?
    #|  AND invitation_session.revoked_at IS NULL
    #|  AND invitation_session.expires_at > datetime('now')
    #|  AND invitation.invited_user_id IS NULL
    #|  AND invitation.status = 'sent'
    #|  AND invitation.expires_at > datetime('now')
  client
  .query_opt(sql, params=[token_hash])
  .map(row => {
    id: row.get_name("invitation_id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    requires_registration_code: row.get_name("requires_registration_code"),
  })
}

///|
pub async fn revoke_session(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    (
      #|UPDATE session
      #|SET revoked_at = datetime('now')
      #|WHERE token_hash = ?
      #|  AND revoked_at IS NULL
    ),
    params=[token_hash],
  )
}

///|
pub async fn revoke_invitation_session(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    (
      #|UPDATE invitation_session
      #|SET revoked_at = datetime('now')
      #|WHERE token_hash = ?
      #|  AND revoked_at IS NULL
    ),
    params=[token_hash],
  )
}

///|
pub async fn personal_namespace_exists(
  tx : @database.DbTransaction,
  name_key : String,
) -> Bool {
  tx.query_opt("SELECT id FROM team WHERE name_key = ? AND kind = 'personal'", params=[
    name_key,
  ])
  is Some(_)
}

///|
pub async fn insert_personal_namespace(
  tx : @database.DbTransaction,
  name_key : String,
  display_name : String,
) -> Bool {
  tx.query_opt(
    (
      #|INSERT INTO team (name_key, display_name, kind)
      #|VALUES (?, ?, 'personal')
      #|ON CONFLICT (name_key) DO NOTHING
      #|RETURNING id
    ),
    params=[name_key, display_name],
  )
  is Some(_)
}

///|
pub async fn ensure_namespace_owner(
  tx : @database.DbTransaction,
  name_key : String,
  user_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO team_member (team_id, user_id, role)
      #|VALUES (
      #|  (SELECT id FROM team WHERE name_key = ? AND kind = 'personal'),
      #|  ?,
      #|  'owner'
      #|)
      #|ON CONFLICT (team_id, user_id) DO UPDATE
      #|SET role = excluded.role
    ),
    params=[name_key, user_id],
  )
}

///|
pub struct Invitation {
  kind : String
  email : String
  name_key : String
  display_name : String
  is_site_admin : Bool
  team_id : Int64?
  team_role : String?
}

///|
pub async fn find_invitation(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Invitation? {
  let invitation_sql =
    #|SELECT
    #|  id,
    #|  kind AS kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  is_site_admin,
    #|  team_id,
    #|  team_role AS team_role
    #|FROM invitation
    #|WHERE id = ?
    #|  AND invited_user_id IS NULL
    #|  AND status = 'sent'
    #|  AND expires_at > datetime('now')
  tx
  .query_opt(invitation_sql, params=[invitation_id])
  .map(row => {
    kind: row.get_name("kind"),
    email: row.get_name("email"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    team_id: row.get_name("team_id"),
    team_role: row.get_name("team_role"),
  })
}

///|
pub async fn insert_invited_user(
  tx : @database.DbTransaction,
  name_key : String,
  display_name : String,
  email : String,
  password_hash : String,
  is_site_admin : Bool,
) -> @domain.CurrentUser? {
  let create_user_sql =
    #|INSERT INTO "user" (
    #|  name_key,
    #|  display_name,
    #|  email,
    #|  password_hash,
    #|  is_site_admin,
    #|  status
    #|)
    #|VALUES (?, ?, ?, ?, ?, 'active')
    #|ON CONFLICT DO NOTHING
    #|RETURNING id, name_key, display_name, is_site_admin
  let params : Array[&@database.DbParam] = [
    name_key as &@database.DbParam,
    display_name as &@database.DbParam,
    email as &@database.DbParam,
    password_hash as &@database.DbParam,
    is_site_admin as &@database.DbParam,
  ]
  tx
  .query_opt(create_user_sql, params~)
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: None,
  })
}

///|
pub async fn upsert_member(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
  role : String,
) -> Int32 {
  let member_params : Array[&@database.DbParam] = [team_id, user_id, role]
  tx.execute(
    (
      #|INSERT INTO team_member (team_id, user_id, role)
      #|VALUES (?, ?, ?)
      #|ON CONFLICT (team_id, user_id) DO UPDATE
      #|SET role = excluded.role
    ),
    params=member_params,
  )
}

///|
pub async fn accept_invitation(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  invitation_id : Int64,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE invitation
      #|SET status = 'accepted',
      #|    accepted_at = datetime('now'),
      #|    accepted_user_id = ?
      #|WHERE id = ?
    ),
    params=[user_id, invitation_id],
  )
}

///|
pub async fn end_invitation_sessions(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE invitation_session
      #|SET revoked_at = datetime('now')
      #|WHERE invitation_id = ?
    ),
    params=[invitation_id],
  )
}

///|
pub async fn namespace_reserved(
  tx : @database.DbTransaction,
  name_key : String,
) -> Bool {
  tx.query_opt(
    (
      #|SELECT 1 FROM "user" WHERE name_key = ?
      #|UNION ALL
      #|SELECT 1 FROM invitation
      #|WHERE name_key = ? AND invited_user_id IS NULL
      #|  AND status = 'sent' AND expires_at > datetime('now')
      #|LIMIT 1
    ),
    params=[name_key, name_key],
  )
  is Some(_)
}

///|
pub async fn insert_team(
  tx : @database.DbTransaction,
  name_key : String,
  display_name : String,
) -> Int64? {
  tx
  .query_opt(
    "INSERT INTO team (name_key, display_name, kind) VALUES (?, ?, 'org') ON CONFLICT (name_key) DO NOTHING RETURNING id",
    params=[name_key, display_name],
  )
  .map(row => row.get_name("id"))
}

///|
pub async fn insert_team_owner(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    #|INSERT INTO team_member (team_id, user_id, role)
    #|VALUES (?, ?, 'owner')
  let params : Array[&@database.DbParam] = [team_id, user_id]
  tx.execute(sql, params~)
}

///|
fn decode_team(row : @database.DbRow) -> TeamSummary raise {
  {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    kind: row.get_name("kind"),
    role: row.get_name("role"),
  }
}

///|
pub async fn all_teams(
  client : @database.DbClient,
  user_id : @domain.UserId,
) -> Array[TeamSummary] {
  client
  .query_all(
    (
      #|SELECT
      #|  team.id,
      #|  team.name_key,
      #|  team.display_name,
      #|  team.kind AS kind,
      #|  team_member.role AS role
      #|FROM team
      #|LEFT JOIN team_member
      #|  ON team_member.team_id = team.id
      #| AND team_member.user_id = ?
      #|WHERE team.kind = 'org'
      #|ORDER BY team.name_key
    ),
    params=[user_id],
  )
  .map(row => decode_team(row))
}

///|
pub async fn member_teams(
  client : @database.DbClient,
  user_id : @domain.UserId,
) -> Array[TeamSummary] {
  client
  .query_all(
    (
      #|SELECT
      #|  team.id,
      #|  team.name_key,
      #|  team.display_name,
      #|  team.kind AS kind,
      #|  team_member.role AS role
      #|FROM team
      #|JOIN team_member ON team_member.team_id = team.id
      #|WHERE team_member.user_id = ?
      #|  AND team.kind = 'org'
      #|ORDER BY team.name_key
    ),
    params=[user_id],
  )
  .map(row => decode_team(row))
}

///|
pub async fn find_team(
  client : @database.DbClient,
  name_key : String,
) -> TeamSummary? {
  client
  .query_opt(
    (
      #|SELECT id, name_key, display_name, kind AS kind
      #|FROM team
      #|WHERE name_key = ?
    ),
    params=[name_key],
  )
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    kind: row.get_name("kind"),
    role: None,
  })
}

///|
const TEAM_ROLE_QUERY : String = "SELECT role FROM team_member WHERE team_id = ? AND user_id = ?"

///|
pub async fn team_role(
  client : @database.DbClient,
  team_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  client
  .query_opt(TEAM_ROLE_QUERY, params=[team_id, user_id])
  .map(row => row.get_name("role"))
}

///|
pub async fn team_role_tx(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  tx
  .query_opt(TEAM_ROLE_QUERY, params=[team_id, user_id])
  .map(row => row.get_name("role"))
}

///|
pub async fn team_members(
  client : @database.DbClient,
  team_id : Int64,
) -> Array[TeamMemberSummary] {
  client
  .query_all(
    (
      #|SELECT
      #|  "user".name_key,
      #|  "user".display_name,
      #|  "user".email,
      #|  team_member.role AS role
      #|FROM team_member
      #|JOIN "user" ON "user".id = team_member.user_id
      #|WHERE team_member.team_id = ?
      #|ORDER BY
      #|  CASE team_member.role
      #|    WHEN 'owner' THEN 0
      #|    WHEN 'admin' THEN 1
      #|    ELSE 2
      #|  END,
      #|  "user".name_key
    ),
    params=[team_id],
  )
  .map(row => {
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    email: row.get_name("email"),
    role: row.get_name("role"),
  })
}

///|
pub async fn invitations(
  client : @database.DbClient,
  team_id : Int64,
) -> Array[InvitationSummary] {
  client
  .query_all(
    (
      #|SELECT
      #|  invitation.id,
      #|  NULLIF(invitation.email, '-') AS email,
      #|  invitation.name_key,
      #|  invitation.display_name,
      #|  invitation.invited_user_id IS NOT NULL AS for_existing_account,
      #|  invitation.team_role AS role,
      #|  CASE WHEN invitation.status = 'sent' AND invitation.expires_at <= datetime('now')
      #|    THEN 'expired' ELSE invitation.status END AS status,
      #|  (SELECT status FROM email_outbox
      #|   WHERE email_outbox.invitation_id = invitation.id
      #|   ORDER BY id DESC LIMIT 1) AS email_status,
      #|  (SELECT sent_at FROM email_outbox
      #|   WHERE email_outbox.invitation_id = invitation.id
      #|   ORDER BY id DESC LIMIT 1) AS email_sent_at,
      #|  (SELECT last_error FROM email_outbox
      #|   WHERE email_outbox.invitation_id = invitation.id
      #|   ORDER BY id DESC LIMIT 1) AS email_last_error
      #|FROM invitation
      #|WHERE invitation.team_id = ?
      #|ORDER BY invitation.id DESC
    ),
    params=[team_id],
  )
  .map(row => {
    id: row.get_name("id"),
    email: row.get_name("email"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    role: row.get_name("role"),
    status: row.get_name("status"),
    for_existing_account: row.get_name("for_existing_account"),
    email_status: row.get_name("email_status"),
    email_sent_at: row.get_name("email_sent_at"),
    email_last_error: row.get_name("email_last_error"),
  })
}

///|
pub struct Recipient {
  id : @domain.UserId
  name_key : String
  email : String?
}

///|
pub async fn find_recipient(
  tx : @database.DbTransaction,
  recipient : String,
  by_email : Bool,
) -> Recipient? {
  let column = if by_email { "email" } else { "name_key" }
  tx
  .query_opt(
    (
      $|SELECT id, name_key, email FROM "user" WHERE \{column} = ? AND status = 'active'
    ),
    params=[recipient],
  )
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    email: row.get_name("email"),
  })
}

///|
pub async fn is_member(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> Bool {
  tx.query_opt("SELECT 1 FROM team_member WHERE team_id = ? AND user_id = ?", params=[
    team_id, user_id,
  ])
  is Some(_)
}

///|
pub async fn expire_invitations(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE invitation SET status = 'expired'
      #|WHERE status = 'sent' AND expires_at <= datetime('now')
      #|  AND team_id = ? AND invited_user_id = ?
    ),
    params=[team_id, user_id],
  )
}

///|
pub async fn invite_member(
  tx : @database.DbTransaction,
  submitted_email : String,
  name_key : String,
  team_id : Int64,
  role : String,
  actor_id : @domain.UserId,
  user_id : @domain.UserId,
) -> Int64? {
  let params : Array[&@database.DbParam] = [
    submitted_email, name_key, team_id, role, actor_id, user_id,
  ]
  tx
  .query_opt(
    (
      #|INSERT INTO invitation (
      #|  kind,
      #|  email,
      #|  name_key,
      #|  display_name,
      #|  password_hash,
      #|  is_site_admin,
      #|  team_id,
      #|  team_role,
      #|  invited_by_user_id,
      #|  invited_user_id
      #|)
      #|VALUES (
      #|  'team_member',
      #|  ?,
      #|  ?,
      #|  'Existing account',
      #|  'account-invitation',
      #|  0,
      #|  ?,
      #|  ?,
      #|  ?,
      #|  ?
      #|)
      #|ON CONFLICT DO NOTHING
      #|RETURNING id
    ),
    params~,
  )
  .map(row => row.get_name("id"))
}

///|
pub async fn invitation_team(
  client : @database.DbClient,
  invitation_id : Int64,
  team_id : Int64,
) -> Int64? {
  client
  .query_opt(
    (
      #|SELECT team_id
      #|FROM invitation
      #|WHERE id = ?
      #|  AND team_id = ?
      #|  AND kind = 'team_member'
    ),
    params=[invitation_id, team_id],
  )
  .map(row => row.get_name("team_id"))
}

///|
pub async fn revoke_invitation(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE invitation
      #|SET status = 'revoked',
      #|    revoked_at = datetime('now')
      #|WHERE id = ?
      #|  AND status = 'sent'
    ),
    params=[invitation_id],
  )
}

///|
pub async fn revoke_invitation_sessions(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE invitation_session
      #|SET revoked_at = datetime('now')
      #|WHERE invitation_id = ?
      #|  AND revoked_at IS NULL
    ),
    params=[invitation_id],
  )
}

///|
pub async fn insert_session(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  token_hash : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO session (user_id, token_hash, expires_at, last_seen_at)
      #|VALUES (?, ?, datetime('now', '+30 days'), datetime('now'))
    ),
    params=[user_id, token_hash],
  )
}

///|
pub async fn insert_invitation_session(
  tx : @database.DbTransaction,
  invitation_id : Int64,
  token_hash : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO invitation_session (invitation_id, token_hash, expires_at)
      #|VALUES (?, ?, datetime('now', '+2 hours'))
    ),
    params=[invitation_id, token_hash],
  )
}

///|
pub async fn active_user_by_name(
  client : @database.DbClient,
  name_key : String,
) -> @domain.CurrentUser? {
  client
  .query_opt(
    (
      #|SELECT id, name_key, display_name, is_site_admin
      #|FROM "user" WHERE name_key = ? AND status = 'active'
    ),
    params=[name_key],
  )
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: None,
  })
}
