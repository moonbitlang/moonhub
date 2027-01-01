///|
pub async fn has_site_admin(client : @database.Database) -> Bool {
  let admin_sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE is_site_admin = TRUE
    #|  AND status = 'active'
    #|LIMIT 1
  client.query_opt(admin_sql) is Some(_)
}

///|
pub async fn insert_root_invitation(
  client : @database.Database,
  name_key : String,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  is_site_admin,
    #|  expires_at
    #|)
    #|VALUES
    #|  (
    #|    'root',
    #|    lower($1 || '@localhost'),
    #|    $2,
    #|    $3,
    #|    $4,
    #|    TRUE,
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '+365 days',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  )
    #|ON CONFLICT DO NOTHING
  client.execute(sql, params=[name_key, name_key, name_key, password_hash])
}

///|
fn login_query(by_email : Bool) -> String {
  let column = if by_email { "email" } else { "name_key" }
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM (
    #|  SELECT id, password_hash, status, FALSE AS invitation
    #|  FROM "user"
    $|  WHERE \{column} = $1
    #|  UNION ALL
    #|  SELECT id, password_hash, status, TRUE AS invitation
    #|  FROM invitation
    $|  WHERE \{column} = $2
    #|    AND invited_user_id IS NULL
    #|    AND status = 'sent'
    #|    AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    AND password_hash <> ''
    #|) AS credential
    #|ORDER BY invitation, id DESC
    #|LIMIT 1
  sql
}

///|
pub struct LoginCredential {
  id : Int64
  status : String
  password_hash : String
  invitation : Bool
}

///|
fn decode_login(row : @pgclient.Row) -> LoginCredential raise {
  {
    id: row.get_name("id"),
    status: row.get_name("status"),
    password_hash: row.get_name("password_hash"),
    invitation: row.get_name("invitation"),
  }
}

///|
pub async fn lookup_login(
  client : @database.Database,
  identifier : String,
  by_email : Bool,
) -> LoginCredential? {
  let login_sql = login_query(by_email)
  let params : Array[&@pgclient.ToSql] = [identifier, identifier]
  client.query_opt(login_sql, params~).map(row => decode_login(row))
}

///|
pub async fn recheck_login(
  tx : @database.DbTransaction,
  identifier : String,
  by_email : Bool,
) -> LoginCredential? {
  let lock_user =
    // language = SQL
    #|SELECT id FROM "user" WHERE id = $1 FOR SHARE
  let lock_invitation =
    // language = SQL
    #|SELECT id FROM invitation WHERE id = $1 FOR SHARE
  let login_sql = login_query(by_email)
  let params : Array[&@pgclient.ToSql] = [identifier, identifier]
  guard tx.query_opt(login_sql, params~) is Some(row) else { return None }
  let prior = decode_login(row)
  let sql = if prior.invitation { lock_invitation } else { lock_user }
  guard tx.query_opt(sql, params=[prior.id]) is Some(_) else { return None }
  tx.query_opt(login_sql, params~).map(row => decode_login(row))
}

///|
pub async fn session_user(
  client : @database.Database,
  token_hash : String,
) -> @domain.CurrentUser? {
  let sql =
    // language = SQL
    #|SELECT
    #|  "user".id,
    #|  "user".name_key,
    #|  "user".display_name,
    #|  "user".is_site_admin,
    #|  (
    #|    SELECT time_zone
    #|    FROM user_preferences
    #|    WHERE user_id = "user".id
    #|  ) AS time_zone
    #|FROM session
    #|JOIN "user" ON "user".id = session.user_id
    #|WHERE session.token_hash = $1
    #|  AND session.revoked_at IS NULL
    #|  AND session.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND "user".status = 'active'
  client
  .query_opt(sql, params=[token_hash])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: row.get_name("time_zone"),
  })
}

///|
pub async fn invitation_session(
  client : @database.Database,
  token_hash : String,
) -> InvitationSession? {
  let sql =
    // language = SQL
    #|SELECT
    #|  invitation_session.id,
    #|  invitation_session.invitation_id,
    #|  invitation.name_key,
    #|  invitation.display_name,
    #|  invitation.kind <> 'root' AS requires_registration_code
    #|FROM invitation_session
    #|JOIN invitation ON invitation.id = invitation_session.invitation_id
    #|WHERE invitation_session.token_hash = $1
    #|  AND invitation_session.revoked_at IS NULL
    #|  AND invitation_session.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND invitation.invited_user_id IS NULL
    #|  AND invitation.status = 'sent'
    #|  AND invitation.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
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
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE session
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE token_hash = $1
    #|  AND revoked_at IS NULL
  client.execute(sql, params=[token_hash])
}

///|
pub async fn revoke_invitation_session(
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation_session
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE token_hash = $1
    #|  AND revoked_at IS NULL
  client.execute(sql, params=[token_hash])
}

///|
pub async fn personal_namespace_exists(
  tx : @database.DbTransaction,
  name_key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM namespace
    #|WHERE name_key = $1
    #|  AND kind = 'user'
  tx.query_opt(sql, params=[name_key]) is Some(_)
}

///|
pub async fn insert_personal_namespace(
  tx : @database.DbTransaction,
  name_key : String,
  user_id : @domain.UserId,
) -> Bool {
  let sql =
    // language = SQL
    #|INSERT INTO namespace (name_key, kind, user_id)
    #|VALUES ($1, 'user', $2)
    #|ON CONFLICT (name_key) DO NOTHING
    #|RETURNING id
  tx.query_opt(sql, params=[name_key, user_id.0]) is Some(_)
}

///|
pub async fn ensure_namespace_owner(
  tx : @database.DbTransaction,
  name_key : String,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM namespace
    #|WHERE name_key = $1
    #|  AND kind = 'user'
    #|  AND user_id = $2
  if tx.query_opt(sql, params=[name_key, user_id.0]) is Some(_) {
    1
  } else {
    0
  }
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
    // language = SQL
    #|SELECT
    #|  id,
    #|  kind AS kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  is_site_admin,
    #|  organization_id AS team_id,
    #|  organization_role AS team_role
    #|FROM invitation
    #|WHERE id = $1
    #|  AND invited_user_id IS NULL
    #|  AND status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|FOR UPDATE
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
    // language = SQL
    #|INSERT INTO "user" (name_key, display_name, email, password_hash, is_site_admin, status)
    #|VALUES ($1, $2, $3, $4, $5, 'active')
    #|ON CONFLICT DO NOTHING
    #|RETURNING id, name_key, display_name, is_site_admin
  let params : Array[&@pgclient.ToSql] = [
    name_key as &@pgclient.ToSql,
    display_name as &@pgclient.ToSql,
    email as &@pgclient.ToSql,
    password_hash as &@pgclient.ToSql,
    is_site_admin as &@pgclient.ToSql,
  ]
  tx
  .query_opt(create_user_sql, params~)
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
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
  let sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT (organization_id, user_id) DO UPDATE
    #|SET role = excluded.role
  let member_params : Array[&@pgclient.ToSql] = [team_id, user_id.0, role]
  tx.execute(sql, params=member_params)
}

///|
pub async fn accept_invitation(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  invitation_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  status = 'accepted',
    #|  accepted_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  accepted_user_id = $1
    #|WHERE id = $2 AND status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql, params=[user_id.0, invitation_id])
}

///|
pub async fn end_invitation_sessions(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation_session
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE invitation_id = $1
  tx.execute(sql, params=[invitation_id])
}

///|
pub async fn namespace_reserved(
  tx : @database.DbTransaction,
  name_key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM "user"
    #|WHERE name_key = $1
    #|UNION ALL
    #|SELECT 1
    #|FROM namespace
    #|WHERE name_key = $1
    #|UNION ALL
    #|SELECT 1
    #|FROM organization
    #|WHERE name_key = $1
    #|UNION ALL
    #|SELECT 1
    #|FROM invitation
    #|WHERE name_key = $2
    #|  AND invited_user_id IS NULL
    #|  AND status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|LIMIT 1
  tx.lock(Namespace(name_key))
  tx.query_opt(sql, params=[name_key, name_key]) is Some(_)
}

///|
pub async fn insert_team(
  tx : @database.DbTransaction,
  name_key : String,
  display_name : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|WITH org AS (
    #|  INSERT INTO organization (name_key, display_name)
    #|  VALUES ($1, $2)
    #|  ON CONFLICT (name_key) DO NOTHING
    #|  RETURNING id, name_key
    #|), ns AS (
    #|  INSERT INTO namespace (name_key, kind, organization_id)
    #|  SELECT name_key, 'organization', id
    #|  FROM org
    #|  RETURNING organization_id
    #|)
    #|SELECT organization_id AS id
    #|FROM ns
  tx
  .query_opt(sql, params=[name_key, display_name])
  .map(row => row.get_name("id"))
}

///|
pub async fn insert_team_owner(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES ($1, $2, 'owner')
  let params : Array[&@pgclient.ToSql] = [team_id, user_id.0]
  tx.execute(sql, params~)
}

///|
fn decode_team(row : @pgclient.Row) -> TeamSummary raise {
  {
    id: row.get_name("id"),
    organization_id: row.get_name("organization_id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    kind: row.get_name("kind"),
    default_repo_permission: row.get_name("default_repo_permission"),
    role: row.get_name("role"),
  }
}

///|
pub async fn all_teams(
  client : @database.Database,
  user_id : @domain.UserId,
) -> Array[TeamSummary] {
  let sql =
    // language = SQL
    #|SELECT
    #|  n.id,
    #|  o.id AS organization_id,
    #|  o.name_key,
    #|  o.display_name,
    #|  'org'::text AS kind,
    #|  o.default_repo_permission,
    #|  om.role AS role
    #|FROM organization o
    #|JOIN namespace n ON n.organization_id = o.id
    #|LEFT JOIN organization_member om ON om.organization_id = o.id
    #|  AND om.user_id = $1
    #|ORDER BY o.name_key
  client.query_all(sql, params=[user_id.0]).map(row => decode_team(row))
}

///|
pub async fn member_teams(
  client : @database.Database,
  user_id : @domain.UserId,
) -> Array[TeamSummary] {
  let sql =
    // language = SQL
    #|SELECT
    #|  n.id,
    #|  o.id AS organization_id,
    #|  o.name_key,
    #|  o.display_name,
    #|  'org'::text AS kind,
    #|  o.default_repo_permission,
    #|  om.role AS role
    #|FROM organization o
    #|JOIN namespace n ON n.organization_id = o.id
    #|JOIN organization_member om ON om.organization_id = o.id
    #|WHERE om.user_id = $1
    #|ORDER BY o.name_key
  client.query_all(sql, params=[user_id.0]).map(row => decode_team(row))
}

///|
pub async fn find_team(
  client : @database.Database,
  name_key : String,
) -> TeamSummary? {
  let sql =
    // language = SQL
    #|SELECT
    #|  n.id,
    #|  n.organization_id,
    #|  n.name_key,
    #|  COALESCE(o.display_name, u.display_name) AS display_name,
    #|  CASE WHEN n.kind = 'organization' THEN 'org' ELSE 'personal' END AS kind,
    #|  COALESCE(o.default_repo_permission, 'write') AS default_repo_permission
    #|FROM namespace n
    #|LEFT JOIN organization o ON o.id = n.organization_id
    #|LEFT JOIN "user" u ON u.id = n.user_id
    #|WHERE n.name_key = $1
  client
  .query_opt(sql, params=[name_key])
  .map(row => {
    id: row.get_name("id"),
    organization_id: row.get_name("organization_id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    kind: row.get_name("kind"),
    default_repo_permission: row.get_name("default_repo_permission"),
    role: None,
  })
}

///|
let team_role_sql : String =
  // language = SQL
  #|SELECT
  #|  CASE
  #|    WHEN n.kind = 'user' AND n.user_id = $2 THEN 'owner'
  #|    ELSE om.role
  #|  END AS role
  #|FROM namespace n
  #|LEFT JOIN organization_member om
  #|  ON om.organization_id = n.organization_id
  #| AND om.user_id = $2
  #|WHERE n.id = $1
  #|  AND (
  #|    (n.kind = 'user' AND n.user_id = $2)
  #|    OR om.role IS NOT NULL
  #|  )

///|
pub async fn team_role(
  client : @database.Database,
  team_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  client
  .query_opt(team_role_sql, params=[team_id, user_id.0])
  .map(row => row.get_name("role"))
}

///|
pub async fn team_role_tx(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT
    #|  CASE
    #|    WHEN n.kind = 'user' AND n.user_id = $2 THEN 'owner'
    #|    ELSE om.role
    #|  END AS role
    #|FROM namespace n
    #|LEFT JOIN organization_member om
    #|  ON om.organization_id = n.organization_id
    #| AND om.user_id = $2
    #|WHERE n.id = $1
    #|  AND (
    #|    (n.kind = 'user' AND n.user_id = $2)
    #|    OR om.role IS NOT NULL
    #|  )
    #|FOR SHARE OF n
  tx
  .query_opt(sql, params=[team_id, user_id.0])
  .map(row => row.get_name("role"))
}

///|
pub async fn org_role_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT role
    #|FROM organization_member
    #|WHERE organization_id = $1
    #|  AND user_id = $2
    #|FOR SHARE
  tx
  .query_opt(sql, params=[organization_id, user_id.0])
  .map(row => row.get_name("role"))
}

///|
pub async fn team_members(
  client : @database.Database,
  organization_id : Int64,
) -> Array[TeamMemberSummary] {
  let sql =
    // language = SQL
    #|SELECT "user".id, "user".name_key, "user".display_name, "user".email, organization_member.role AS role
    #|FROM organization_member
    #|JOIN "user" ON "user".id = organization_member.user_id
    #|WHERE organization_member.organization_id = $1
    #|ORDER BY CASE organization_member.role
    #|  WHEN 'owner' THEN 0
    #|  WHEN 'admin' THEN 1
    #|  ELSE 2
    #|END, "user".name_key
  client
  .query_all(sql, params=[organization_id])
  .map(row => {
    user_id: @ids.Id::new(row.get_name("id")),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    email: row.get_name("email"),
    role: row.get_name("role"),
  })
}

///|
pub async fn count_team_members(
  client : @database.Database,
  organization_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM organization_member
    #|WHERE organization_id = $1
  client.query_one(sql, params=[organization_id]).get_name("n")
}

///|
pub async fn count_team_owners_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM organization_member
    #|WHERE organization_id = $1
    #|  AND role = 'owner'
  tx.query_one(sql, params=[organization_id]).get_name("n")
}

///|
pub async fn update_team_member_role(
  tx : @database.DbTransaction,
  organization_id : Int64,
  user_id : @domain.UserId,
  role : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE organization_member
    #|SET role = $3
    #|WHERE organization_id = $1
    #|  AND user_id = $2
  let params : Array[&@pgclient.ToSql] = [organization_id, user_id.0, role]
  tx.execute(sql, params~)
}

///|
pub async fn delete_team_member(
  tx : @database.DbTransaction,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM organization_member
    #|WHERE organization_id = $1
    #|  AND user_id = $2
  tx.execute(sql, params=[organization_id, user_id.0])
}

///|
pub async fn update_team_display_name(
  tx : @database.DbTransaction,
  organization_id : Int64,
  display_name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE organization
    #|SET
    #|  display_name = $2,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  let params : Array[&@pgclient.ToSql] = [organization_id, display_name]
  tx.execute(sql, params~)
}

///|
pub async fn update_org_settings(
  tx : @database.DbTransaction,
  organization_id : Int64,
  display_name : String,
  default_repo_permission : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE organization
    #|SET
    #|  display_name = $2,
    #|  default_repo_permission = $3,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  let params : Array[&@pgclient.ToSql] = [
    organization_id, display_name, default_repo_permission,
  ]
  tx.execute(sql, params~)
}

///|
pub async fn count_team_repositories_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.organization_id = $1
  tx.query_one(sql, params=[organization_id]).get_name("n")
}

///|
pub async fn count_team_pending_transfers_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM repository_transfer t
    #|JOIN namespace n ON n.id = t.target_namespace_id
    #|WHERE n.organization_id = $1
  tx.query_one(sql, params=[organization_id]).get_name("n")
}

///|
pub async fn team_invitation_ids_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Array[Int64] {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM invitation
    #|WHERE organization_id = $1
  tx.query_all(sql, params=[organization_id]).map(row => row.get_name("id"))
}

///|
pub async fn delete_team_org_resources_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Unit {
  // Remove org webhooks before cascading organization_member deletes so the
  // organization_membership trigger does not attempt to insert into organization_webhook_event.
  ignore(
    tx.execute("DELETE FROM organization_webhook WHERE organization_id = $1", params=[
      organization_id,
    ]),
  )
  ignore(
    tx.execute(
      "DELETE FROM organization_webhook_event WHERE organization_id = $1",
      params=[organization_id],
    ),
  )
  ignore(
    tx.execute("DELETE FROM organization_secret WHERE organization_id = $1", params=[
      organization_id,
    ]),
  )
}

///|
pub async fn delete_org_team_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM organization
    #|WHERE id = $1
  tx.execute(sql, params=[organization_id])
}

///|
pub async fn invitations(
  client : @database.Database,
  organization_id : Int64,
) -> Array[InvitationSummary] {
  let sql =
    // language = SQL
    #|SELECT
    #|  invitation.id,
    #|  NULLIF(invitation.email, '-') AS email,
    #|  invitation.name_key,
    #|  invitation.display_name,
    #|  invitation.invited_user_id IS NOT NULL AS for_existing_account,
    #|  invitation.organization_role AS role, CASE
    #|    WHEN invitation.status = 'sent' AND invitation.expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') THEN 'expired'
    #|    ELSE invitation.status
    #|  END AS status,
    #|  (
    #|    SELECT status
    #|    FROM email_outbox
    #|    WHERE email_outbox.invitation_id = invitation.id
    #|    ORDER BY id DESC
    #|    LIMIT 1
    #|  ) AS email_status,
    #|  (
    #|    SELECT sent_at
    #|    FROM email_outbox
    #|    WHERE email_outbox.invitation_id = invitation.id
    #|    ORDER BY id DESC
    #|    LIMIT 1
    #|  ) AS email_sent_at,
    #|  (
    #|    SELECT last_error
    #|    FROM email_outbox
    #|    WHERE email_outbox.invitation_id = invitation.id
    #|    ORDER BY id DESC
    #|    LIMIT 1
    #|  ) AS email_last_error
    #|FROM invitation
    #|WHERE invitation.organization_id = $1
    #|ORDER BY invitation.id DESC
  client
  .query_all(sql, params=[organization_id])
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
  let sql =
    // language = SQL
    #|SELECT id, name_key, email
    #|FROM "user"
    $|WHERE \{column} = $1
    #|  AND status = 'active'
  tx
  .query_opt(sql, params=[recipient])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    name_key: row.get_name("name_key"),
    email: row.get_name("email"),
  })
}

///|
pub async fn is_member(
  tx : @database.DbTransaction,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM organization_member
    #|WHERE organization_id = $1
    #|  AND user_id = $2
  tx.query_opt(sql, params=[organization_id, user_id.0]) is Some(_)
}

///|
pub async fn expire_invitations(
  tx : @database.DbTransaction,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> Array[Int64] {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = 'expired'
    #|WHERE status = 'sent'
    #|  AND expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND organization_id = $1
    #|  AND invited_user_id = $2
    #|RETURNING id
  tx
  .query_all(sql, params=[organization_id, user_id.0])
  .map(row => row.get_name("id"))
}

///|
pub async fn invite_member(
  tx : @database.DbTransaction,
  submitted_email : String,
  name_key : String,
  organization_id : Int64,
  role : String,
  actor_id : @domain.UserId,
  user_id : @domain.UserId,
) -> Int64? {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  is_site_admin,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id,
    #|  invited_user_id
    #|)
    #|VALUES
    #|  (
    #|    'organization_member',
    #|    $1,
    #|    $2,
    #|    'Existing account',
    #|    'account-invitation',
    #|    FALSE,
    #|    $3,
    #|    $4,
    #|    $5,
    #|    $6
    #|  )
    #|ON CONFLICT DO NOTHING
    #|RETURNING id
  let params : Array[&@pgclient.ToSql] = [
    submitted_email,
    name_key,
    organization_id,
    role,
    actor_id.0,
    user_id.0,
  ]
  tx.query_opt(sql, params~).map(row => row.get_name("id"))
}

///|
pub async fn invitation_team(
  client : @database.Database,
  invitation_id : Int64,
  namespace_id : Int64,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT n.id AS team_id
    #|FROM invitation i
    #|JOIN namespace n ON n.organization_id = i.organization_id
    #|WHERE i.id = $1
    #|  AND n.id = $2
    #|  AND i.kind = 'organization_member'
  client
  .query_opt(sql, params=[invitation_id, namespace_id])
  .map(row => row.get_name("team_id"))
}

///|
pub async fn revoke_invitation(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  status = 'revoked',
    #|  revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND status = 'sent'
  tx.execute(sql, params=[invitation_id])
}

///|
pub async fn revoke_invitation_sessions(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation_session
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE invitation_id = $1
    #|  AND revoked_at IS NULL
  tx.execute(sql, params=[invitation_id])
}

///|
pub async fn insert_session(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO session (user_id, token_hash, expires_at)
    #|VALUES
    #|  (
    #|    $1,
    #|    $2,
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '+30 days',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  )
  tx.execute(sql, params=[user_id.0, token_hash])
}

///|
pub async fn insert_invitation_session(
  tx : @database.DbTransaction,
  invitation_id : Int64,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation_session (invitation_id, token_hash, expires_at)
    #|VALUES
    #|  (
    #|    $1,
    #|    $2,
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '+2 hours',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  )
  tx.execute(sql, params=[invitation_id, token_hash])
}

///|
pub async fn active_user_by_name(
  client : @database.Database,
  name_key : String,
) -> @domain.CurrentUser? {
  let sql =
    // language = SQL
    #|SELECT id, name_key, display_name, is_site_admin
    #|FROM "user"
    #|WHERE name_key = $1
    #|  AND status = 'active'
  client
  .query_opt(sql, params=[name_key])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: None,
  })
}
