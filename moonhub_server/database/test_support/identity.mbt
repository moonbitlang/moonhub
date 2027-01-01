///|
pub async fn stored_token_hash(
  client : @database.Database,
  token_hash : String,
) -> String {
  let sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM access_token
    #|WHERE token_hash = $1
  client.query_one(sql, params=[token_hash]).get_name("token_hash")
}

///|
pub async fn expire_access_token(
  client : @database.Database,
  stored : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 day',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE token_hash = $1
  client.execute(sql, params=[stored])
}

///|
pub struct TokenPermissionsRow {
  permission : String
  permission_set : String
}

///|
pub async fn token_permissions(
  client : @database.Database,
  token_hash : String,
) -> TokenPermissionsRow {
  let sql =
    // language = SQL
    #|SELECT permission, permission_set
    #|FROM access_token
    #|WHERE token_hash = $1
  let row = client.query_one(sql, params=[token_hash])
  {
    permission: row.get_name("permission"),
    permission_set: row.get_name("permission_set"),
  }
}

///|
pub async fn clear_token_permissions(
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET permission_set = NULL
    #|WHERE token_hash = $1
  client.execute(sql, params=[token_hash])
}

///|
pub async fn corrupt_token_permissions(
  client : @database.Database,
  child_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET permission_set = 'unknown'
    #|WHERE id = $1
  client.execute(sql, params=[child_id])
}

///|
pub async fn set_token_permissions(
  client : @database.Database,
  malformed : String,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET permission_set = $1
    #|WHERE token_hash = $2
  client.execute(sql, params=[malformed, token_hash])
}

///|
pub async fn extend_token_expiry(
  client : @database.Database,
  parent_id : Int64,
) -> String {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+10 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
    #|RETURNING expires_at
  client.query_one(sql, params=[parent_id]).get_name("expires_at")
}

///|
pub async fn delete_team_demo(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE namespace_id = 1
    #|  AND name = 'demo'
  client.execute(sql)
}

///|
pub async fn seed_private_demo(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (1, 'demo', 'private')
  client.execute(sql)
}

///|
pub struct DelegationDetailsRow {
  expires_at : String
  permission_set : String
}

///|
pub async fn delegation_details(
  client : @database.Database,
  child_id : Int64,
  token_hash : String,
) -> DelegationDetailsRow {
  let sql =
    // language = SQL
    #|SELECT a.expires_at, p.permission_set, d.parent_token_id
    #|FROM access_token a
    #|JOIN delegated_access_token d ON d.token_id = a.id
    #|JOIN access_token p ON p.id = d.parent_token_id
    #|WHERE a.id = $1
    #|  AND p.token_hash = $2
  let row = client.query_one(sql, params=[child_id, token_hash])
  {
    expires_at: row.get_name("expires_at"),
    permission_set: row.get_name("permission_set"),
  }
}

///|
pub async fn seed_invitations(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    'organization_member',
    #|    'guest@example.com',
    #|    'guest',
    #|    'Guest',
    #|    'test',
    #|    3,
    #|    'member',
    #|    3
    #|  ),
    #|  (
    #|    4,
    #|    'organization_member',
    #|    'pending@example.com',
    #|    'pending',
    #|    'Pending',
    #|    'test',
    #|    3,
    #|    'member',
    #|    3
    #|  );
  client.batch_execute(sql)
}

///|
pub struct AcceptedInvitationRow {
  status : String
  accepted_user_id : Int64
}

///|
pub async fn accepted_invitation(
  client : @database.Database,
) -> AcceptedInvitationRow {
  let sql =
    // language = SQL
    #|SELECT status, accepted_user_id
    #|FROM invitation
    #|WHERE id = 1
  let row = client.query_one(sql)
  {
    status: row.get_name("status"),
    accepted_user_id: row.get_name("accepted_user_id"),
  }
}

///|
pub struct PendingInvitationRow {
  status : String
  accepted_user_id : Int64?
  accepted_at : String?
}

///|
pub async fn pending_invitation(
  client : @database.Database,
) -> PendingInvitationRow {
  let sql =
    // language = SQL
    #|SELECT status, accepted_user_id, accepted_at
    #|FROM invitation
    #|WHERE id = 4
  let row = client.query_one(sql)
  {
    status: row.get_name("status"),
    accepted_user_id: row.get_name("accepted_user_id"),
    accepted_at: row.get_name("accepted_at"),
  }
}

///|
pub async fn reject_invitation_acceptance(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES (
    #|  4,
    #|  'organization_member',
    #|  'guest@example.com',
    #|  'guest',
    #|  'Guest',
    #|  'test',
    #|  3,
    #|  'member',
    #|  3
    #|);
    #|
    #|ALTER TABLE invitation ADD CONSTRAINT reject_acceptance CHECK (status <> 'accepted');
  client.batch_execute(sql)
}

///|
pub async fn guest_exists(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE name_key = 'guest'
  client.query_opt(sql) is Some(_)
}

///|
pub async fn guest_membership_exists(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT user_id
    #|FROM organization_member
    #|WHERE user_id = 4
  client.query_opt(sql) is Some(_)
}

///|
pub async fn guest_session_exists(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM session
    #|WHERE user_id = 4
  client.query_opt(sql) is Some(_)
}

///|
pub async fn allow_invitation_acceptance(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE invitation DROP CONSTRAINT reject_acceptance
  client.batch_execute(sql)
}

///|
pub async fn set_fixture_password(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET password_hash = $1
    #|WHERE id IN (1, 2)
  client.execute(sql, params=[password_hash])
}

///|
pub async fn set_work_email(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice+work@example.com'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn seed_guest_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES
    #|  (
    #|    41,
    #|    'organization_member',
    #|    'guest+team@example.com',
    #|    'guest',
    #|    'Guest',
    #|    $1,
    #|    3,
    #|    'member',
    #|    3
    #|  )
  client.execute(sql, params=[password_hash])
}

///|
pub async fn invalidate_invitation(
  client : @database.Database,
  mutation : String,
) -> Unit {
  let revoke_invitation_sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = 'revoked'
    #|WHERE id = 41
  let mark_invitation_expired_sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = 'expired'
    #|WHERE id = 41
  let accept_invitation_sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = 'accepted'
    #|WHERE id = 41
  let expire_invitation_sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = 41
  client.batch_execute(
    match mutation {
      "revoke_invitation" => revoke_invitation_sql
      "mark_invitation_expired" => mark_invitation_expired_sql
      "accept_invitation" => accept_invitation_sql
      "expire_invitation" => expire_invitation_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_invitation(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  status = 'sent',
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 day',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = 41
  client.execute(sql)
}

///|
pub async fn set_alice_credentials(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice@example.com',
    #|  password_hash = $1
    #|WHERE id = 1
  client.execute(sql, params=[password_hash])
}

///|
pub async fn seed_alice_invitation(
  client : @database.Database,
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
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES ('organization_member', 'alice@example.com', 'alice', 'Alice', $1, 3, 'member', 3)
  client.execute(sql, params=[password_hash])
}

///|
pub async fn session_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM session
  client.query_all(sql).length()
}

///|
pub async fn invitation_session_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM invitation_session
  client.query_all(sql).length()
}

///|
pub async fn session_revision(
  client : @database.Database,
  token_hash : String,
) -> String {
  let sql =
    // language = SQL
    #|SELECT xmin::text AS revision
    #|FROM session
    #|WHERE token_hash = $1
  client.query_one(sql, params=[token_hash]).get_name("revision")
}

///|
pub async fn expire_session(
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE session
    #|SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE token_hash = $1
  client.execute(sql, params=[token_hash])
}

///|
pub struct LatestResetBodyRow {
  body : String
}

///|
pub async fn latest_reset_body(
  client : @database.Database,
) -> LatestResetBodyRow {
  let sql =
    // language = SQL
    #|SELECT body
    #|FROM email_outbox
    #|WHERE template = 'password_reset'
    #|ORDER BY id DESC
    #|LIMIT 1
  let row = client.query_one(sql)
  { body: row.get_name("body"), }
}

///|
pub struct PasswordResetStateRow {
  token_hash : String
  used_at : String?
}

///|
pub async fn password_reset_state(
  client : @database.Database,
) -> PasswordResetStateRow {
  let sql =
    // language = SQL
    #|SELECT token_hash, used_at
    #|FROM password_reset
  let row = client.query_one(sql)
  { token_hash: row.get_name("token_hash"), used_at: row.get_name("used_at"), }
}

///|
pub async fn age_reset(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE password_reset
    #|SET
    #|  created_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  client.execute(sql)
}

///|
pub async fn unused_reset_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM password_reset
    #|WHERE used_at IS NULL
  client.query_all(sql).length()
}

///|
pub struct ResetMessagesRow {
  body : String
  status : String
}

///|
let select_email_outbox_sql : String =
  // language = SQL
  #|SELECT body, status
  #|FROM email_outbox
  #|WHERE template = 'password_reset'

///|
pub async fn reset_messages(
  client : @database.Database,
) -> Array[ResetMessagesRow] {
  client
  .query_all(select_email_outbox_sql)
  .map(row => { body: row.get_name("body"), status: row.get_name("status"), })
}

///|
pub struct PasswordChangeRecipientRow {
  to_email : String
}

///|
pub async fn password_change_recipient(
  client : @database.Database,
) -> PasswordChangeRecipientRow {
  let sql =
    // language = SQL
    #|SELECT to_email
    #|FROM email_outbox
    #|WHERE template = 'password_changed'
  let row = client.query_one(sql)
  { to_email: row.get_name("to_email"), }
}

///|
pub async fn set_alice_email(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice@example.com'
    #|WHERE id = 1
  client.execute(sql)
}

///|
let update_password_reset_sql : String =
  // language = SQL
  #|UPDATE password_reset
  #|SET
  #|  expires_at = to_char(
  #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second',
  #|    'YYYY-MM-DD HH24:MI:SS'
  #|  )

///|
let disable_user_sql : String =
  // language = SQL
  #|UPDATE "user"
  #|SET status = 'disabled'
  #|WHERE id = 1

///|
let change_user_email_sql : String =
  // language = SQL
  #|UPDATE "user"
  #|SET email = 'other@example.com'
  #|WHERE id = 1

///|
pub async fn invalidate_reset(
  client : @database.Database,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "expire_password_reset" => update_password_reset_sql
      "disable_alice" => disable_user_sql
      "change_alice_email" => change_user_email_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_reset(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE password_reset
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+30 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  );
    #|
    #|UPDATE "user"
    #|SET email = 'alice@example.com',
    #|  status = 'active'
    #|WHERE id = 1;
  client.batch_execute(sql)
}

///|
pub struct AlicePasswordHashRow {
  password_hash : String
}

///|
pub async fn alice_password_hash(
  client : @database.Database,
) -> AlicePasswordHashRow {
  let sql =
    // language = SQL
    #|SELECT password_hash
    #|FROM "user"
    #|WHERE id = 1
  let row = client.query_one(sql)
  { password_hash: row.get_name("password_hash"), }
}

///|
let delete_user_sql : String =
  // language = SQL
  #|DELETE FROM "user"
  #|WHERE id = 1

///|
pub async fn delete_alice(client : @database.Database) -> Int32 {
  client.execute(delete_user_sql)
}

///|
pub async fn seed_reset_accounts(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice@example.com'
    #|WHERE id = 1;
    #|
    #|UPDATE "user"
    #|SET email = 'bob@example.com',
    #|  status = 'disabled'
    #|WHERE id = 2;
    #|
    #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, is_site_admin)
    #|VALUES ('root', 'pending@example.com', 'pending', 'Pending', 'test', TRUE);
  client.batch_execute(sql)
}

///|
pub async fn reset_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM password_reset
  client.query_all(sql).length()
}

///|
pub async fn outbox_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM email_outbox
  client.query_all(sql).length()
}

///|
pub async fn age_reset_past_limit(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE password_reset
    #|SET
    #|  created_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-61 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  client.execute(sql)
}

///|
pub async fn reject_reset_mail(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice@example.com'
    #|WHERE id = 1;
    #|
    #|ALTER TABLE email_outbox ADD CONSTRAINT reject_reset_mail CHECK (false) NOT VALID;
  client.batch_execute(sql)
}

///|
pub async fn allow_reset_mail(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE email_outbox DROP CONSTRAINT reject_reset_mail
  client.batch_execute(sql)
}

///|
pub async fn reject_reset_revocation(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE access_token ADD CONSTRAINT reject_reset CHECK (revoked_at IS NULL)
  client.batch_execute(sql)
}

///|
pub async fn reset_used_at(client : @database.Database) -> String? {
  let sql =
    // language = SQL
    #|SELECT used_at
    #|FROM password_reset
  client.query_one(sql).get_name("used_at")
}

///|
pub async fn allow_reset_revocation(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE access_token DROP CONSTRAINT reject_reset
  client.batch_execute(sql)
}

///|
pub async fn seed_reserved_names(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|WITH org AS (
    #|  INSERT INTO organization (name_key, display_name)
    #|  VALUES ('acme', 'Acme')
    #|  RETURNING id
    #|), ns AS (
    #|  INSERT INTO namespace (name_key, kind, organization_id)
    #|  SELECT 'acme', 'organization', id FROM org
    #|  RETURNING organization_id
    #|)
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|SELECT
    #|  9,
    #|  'organization_member',
    #|  'newcomer@example.com',
    #|  'newcomer',
    #|  'Newcomer',
    #|  'test',
    #|  organization_id,
    #|  'member',
    #|  3
    #|FROM ns;
  client.batch_execute(sql)
}

///|
pub async fn namespace_count(
  client : @database.Database,
  table : String,
  name : String,
) -> Int64 {
  let resolved = if table == "team" { "namespace" } else { table }
  let sql =
    // language = SQL
    #|SELECT count(*) n
    $|FROM \{resolved}
    #|WHERE name_key = $1
  guard ["namespace", "\"user\"", "invitation"].contains(resolved) else {
    fail("unknown fixture table")
  }
  client.query_one(sql, params=[name]).get_name("n")
}

///|
pub async fn seed_reserved_invitation(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  is_site_admin,
    #|  expires_at
    #|)
    #|VALUES (90, 'root', 'api@localhost', 'api', 'API', 'test', TRUE, '2999-01-01')
  client.execute(sql)
}

///|
pub async fn api_user_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM "user"
    #|WHERE name_key = 'api'
  client.query_one(sql).get_name("n")
}

///|
pub async fn api_team_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM namespace
    #|WHERE name_key = 'api'
  client.query_one(sql).get_name("n")
}

///|
pub async fn invited_user_id(client : @database.Database) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT invited_user_id
    #|FROM invitation
    #|WHERE id = 90
  client.query_one(sql).get_name("invited_user_id")
}

///|
let revoke_admin_sql : String =
  // language = SQL
  #|UPDATE "user"
  #|SET is_site_admin = FALSE
  #|WHERE id = 3

///|
let disable_admin_sql : String =
  // language = SQL
  #|UPDATE "user"
  #|SET is_site_admin = TRUE,
  #|  status = 'disabled'
  #|WHERE id = 3

///|
pub async fn invalidate_admin(
  client : @database.Database,
  mutation : String,
) -> Int32 {
  client.execute(
    match mutation {
      "demote_admin" => revoke_admin_sql
      "disable_admin" => disable_admin_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn seed_management_admin(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash, is_site_admin)
    #|VALUES (1, 'admin', 'Admin', 'test', TRUE);
    #|
    #|INSERT INTO namespace (id, name_key, kind, user_id)
    #|VALUES (1, 'admin', 'user', 1);
    #|
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (1, 'demo', 'private');
  client.batch_execute(sql)
}

///|
pub async fn corrupt_account_token(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET permission_set = 'unknown-sentinel'
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn seed_team_invitations(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES
    #|  (4, 'organization_member', 'first@example.com', 'first', 'First', $1, 3, 'admin', 3),
    #|  (
    #|    5,
    #|    'organization_member',
    #|    'second@example.com',
    #|    'second',
    #|    'Second',
    #|    $2,
    #|    3,
    #|    'member',
    #|    3
    #|  )
  client.execute(sql, params=[password_hash, password_hash])
}

///|
pub struct SecondInvitationRow {
  status : String
  accepted_user_id : Int64
  accepted_at : String?
}

///|
pub async fn second_invitation(
  client : @database.Database,
) -> SecondInvitationRow {
  let sql =
    // language = SQL
    #|SELECT status, accepted_user_id, accepted_at
    #|FROM invitation
    #|WHERE id = 5
  let row = client.query_one(sql)
  {
    status: row.get_name("status"),
    accepted_user_id: row.get_name("accepted_user_id"),
    accepted_at: row.get_name("accepted_at"),
  }
}

///|
pub async fn workshop_role(
  client : @database.Database,
  user_id : Int64,
) -> String {
  let sql =
    // language = SQL
    #|SELECT role
    #|FROM organization_member
    #|WHERE organization_id = 3
    #|  AND user_id = $1
  client.query_one(sql, params=[user_id]).get_name("role")
}

///|
pub async fn accepted_user_id(
  client : @database.Database,
  invitation_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT accepted_user_id
    #|FROM invitation
    #|WHERE id = $1
    #|  AND status = 'accepted'
  client.query_one(sql, params=[invitation_id]).get_name("accepted_user_id")
}

///|
pub async fn seed_admin_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin)
    #|VALUES (41, 'root', 'new-root@localhost', 'new-root', 'New root', $1, TRUE)
  client.execute(sql, params=[password_hash])
}

///|
pub struct InvitationAcceptanceRow {
  status : String
  accepted_user_id : Int64
}

///|
pub async fn invitation_acceptance(
  client : @database.Database,
  invitation_id : Int64,
) -> InvitationAcceptanceRow {
  let sql =
    // language = SQL
    #|SELECT status, accepted_user_id
    #|FROM invitation
    #|WHERE id = $1
  let row = client.query_one(sql, params=[invitation_id])
  {
    status: row.get_name("status"),
    accepted_user_id: row.get_name("accepted_user_id"),
  }
}

///|
pub struct PersonalTeamRow {
  name_key : String
  kind : String
  role : String
}

///|
pub async fn personal_team(
  client : @database.Database,
  user_id : @ids.UserId,
) -> PersonalTeamRow {
  let sql =
    // language = SQL
    #|SELECT n.name_key, 'personal'::text AS kind, 'owner'::text AS role
    #|FROM namespace AS n
    #|WHERE n.kind = 'user'
    #|  AND n.user_id = $1
  let row = client.query_one(sql, params=[user_id.0])
  {
    name_key: row.get_name("name_key"),
    kind: row.get_name("kind"),
    role: row.get_name("role"),
  }
}

///|
pub async fn seed_conflicting_invitation(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES ('organization_member', 'guest@example.com', 'guest', 'Guest', 'test', 3, 'member', 1)
    #|RETURNING id
  client.query_one(sql).get_name("id")
}

///|
pub async fn conflict_with_guest(
  client : @database.Database,
  field : String,
) -> Int32 {
  let set_guest_email_sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'guest@example.com'
    #|WHERE id = 2
  let set_guest_name_sql =
    // language = SQL
    #|UPDATE "user"
    #|SET name_key = 'guest'
    #|WHERE id = 2
  client.execute(
    if field == "email" {
      set_guest_email_sql
    } else {
      set_guest_name_sql
    },
  )
}

///|
pub async fn user_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
  client.query_all(sql).length()
}

///|
pub async fn bob_password_hash(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT password_hash
    #|FROM "user"
    #|WHERE id = 2
  client.query_one(sql).get_name("password_hash")
}

///|
pub async fn bob_membership(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT user_id
    #|FROM organization_member
    #|WHERE organization_id = 3
    #|  AND user_id = 2
  client.query_opt(sql) is Some(_)
}

///|
pub async fn set_alice_work_credentials(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'alice+work@example.com',
    #|  password_hash = $1
    #|WHERE id = 1
  client.execute(sql, params=[password_hash])
}

///|
pub async fn seed_login_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  id,
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES (41, 'organization_member', 'guest@example.com', 'guest', 'Guest', $1, 3, 'member', 3)
  client.execute(sql, params=[password_hash])
}

///|
pub async fn message_body(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT body
    #|FROM email_outbox
  client.query_one(sql).get_name("body")
}

///|
pub async fn seed_reset_invitation(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin)
    #|VALUES (44, 'root', 'pending@example.com', 'pending', 'Pending', 'test', TRUE)
  client.execute(sql)
}

///|
pub async fn registered_guest_id(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE email = 'guest@example.com'
  client.query_opt(sql) is Some(_)
}

///|
pub async fn verification_message_body(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT body
    #|FROM email_outbox
    #|WHERE template = 'registration_verification'
  client.query_one(sql).get_name("body")
}

///|
pub async fn backdate_issue(
  client : @database.Database,
  issue_id : @ids.IssueId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET created_at = '2020-01-02 03:04:05'
    #|WHERE id = $1
  client.execute(sql, params=[issue_id.0])
}

///|
pub async fn seed_namespace_user(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO "user" (name_key, display_name, email, password_hash)
    #|VALUES ('moonhub_invited_admin', 'Invited Admin', 'invited-admin@example.com', $1)
  client.execute(sql, params=[password_hash])
}

///|
pub struct InvitationDeliveryRow {
  invitation_id : Int64
  status : String
  provider_message_id : String
}

///|
pub async fn invitation_delivery(
  client : @database.Database,
  outbox_id : Int64,
) -> InvitationDeliveryRow {
  let sql =
    // language = SQL
    #|SELECT invitation_id, status AS status, provider_message_id
    #|FROM email_outbox
    #|WHERE id = $1
  let row = client.query_one(sql, params=[outbox_id])
  {
    invitation_id: row.get_name("invitation_id"),
    status: row.get_name("status"),
    provider_message_id: row.get_name("provider_message_id"),
  }
}

///|
pub struct AdminInvitationRow {
  id : Int64
  status : String
}

///|
pub async fn admin_invitation(
  client : @database.Database,
) -> AdminInvitationRow {
  let sql =
    // language = SQL
    #|SELECT id, status AS status
    #|FROM invitation
    #|WHERE email = 'invited-admin@example.com'
    #|ORDER BY id DESC
    #|LIMIT 1
  let row = client.query_one(sql)
  { id: row.get_name("id"), status: row.get_name("status"), }
}

///|
pub async fn fail_invitation_delivery(
  client : @database.Database,
  outbox_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET status = 'failed',
    #|  attempt_count = 10,
    #|  last_error = 'test delivery failure'
    #|WHERE id = $1
  client.execute(sql, params=[outbox_id])
}

///|
pub struct InvitationRetryStateRow {
  status : String
  attempt_count : Int64
  last_error : String?
  provider_message_id : String?
  sent_at : String?
}

///|
pub async fn invitation_retry_state(
  client : @database.Database,
  outbox_id : Int64,
) -> InvitationRetryStateRow {
  let sql =
    // language = SQL
    #|SELECT
    #|  status AS status,
    #|  attempt_count,
    #|  last_error,
    #|  provider_message_id,
    #|  sent_at AS sent_at
    #|FROM email_outbox
    #|WHERE id = $1
  let row = client.query_one(sql, params=[outbox_id])
  {
    status: row.get_name("status"),
    attempt_count: row.get_name("attempt_count"),
    last_error: row.get_name("last_error"),
    provider_message_id: row.get_name("provider_message_id"),
    sent_at: row.get_name("sent_at"),
  }
}

///|
pub struct InvitationStatusRow {
  status : String
}

///|
pub async fn invitation_status(
  client : @database.Database,
  invitation_id : Int64,
) -> InvitationStatusRow {
  let sql =
    // language = SQL
    #|SELECT status AS status
    #|FROM invitation
    #|WHERE id = $1
  let row = client.query_one(sql, params=[invitation_id])
  { status: row.get_name("status"), }
}

///|
pub struct SeedInvitationCredentialsRow {
  id : Int64
}

///|
pub async fn seed_invitation_credentials(
  client : @database.DbTransaction,
  password_hash : String,
) -> SeedInvitationCredentialsRow {
  let sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  organization_id,
    #|  organization_role,
    #|  invited_by_user_id
    #|)
    #|VALUES ('organization_member', 'guest@example.com', 'guest', 'Guest', $1, 3, 'member', 3)
    #|RETURNING id
  let row = client.query_one(sql, params=[password_hash])
  { id: row.get_name("id"), }
}

///|
pub async fn seed_invitation_mail(
  client : @database.DbTransaction,
  id : Int64,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (invitation_id, to_email, subject, body, template)
    #|VALUES ($1, 'guest@example.com', 'Invitation', $2, 'team_invitation')
  client.execute(sql, params=[id, body])
}

///|
pub async fn set_invitation_delivery(
  client : @database.Database,
  status : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET status = $1
    #|WHERE invitation_id = $2
  client.execute(sql, params=[status, id])
}

///|
pub async fn disable_site_admin(client : @database.Database) -> Int32 {
  client.execute(disable_admin_sql)
}

///|
pub async fn set_invitation_expiry(
  client : @database.Database,
  status : String,
  offset : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  status = $1,
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + $2::text::interval,
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $3
  client.execute(sql, params=[status, offset, id])
}

///|
pub async fn delete_invitation_mail(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM email_outbox
    #|WHERE invitation_id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn seed_sent_invitation_mail(
  client : @database.Database,
  id : Int64,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO email_outbox (
    #|  invitation_id,
    #|  to_email,
    #|  subject,
    #|  body,
    #|  template,
    #|  status,
    #|  last_error,
    #|  sent_at
    #|)
    #|VALUES
    #|  (
    #|    $1,
    #|    'guest@example.com',
    #|    '<img src=x>',
    #|    $2,
    #|    'team_invitation',
    #|    'failed',
    #|    '<script>error</script>',
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  ),
    #|  (
    #|    $3,
    #|    'guest@example.com',
    #|    'Other email',
    #|    'Unrelated secret',
    #|    'plain',
    #|    'pending',
    #|    NULL,
    #|    NULL
    #|  )
  client.execute(sql, params=[id, body, id])
}

///|
pub async fn invitation_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM invitation
  client.query_all(sql).length()
}

///|
pub async fn set_private_member_email(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'private-member@example.com'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn expire_team_invitation(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  expires_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn set_invitation_status(
  client : @database.Database,
  state : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = $1
    #|WHERE id = $2
  client.execute(sql, params=[state, id])
}

///|
pub async fn set_previous_delivery_error(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET last_error = 'prior failure'
    #|WHERE invitation_id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn reject_invitation_mail(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE email_outbox ADD CONSTRAINT "private-diagnostic-sentinel" CHECK (false) NOT VALID
  client.batch_execute(sql)
}

///|
pub async fn allow_invitation_mail(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE email_outbox DROP CONSTRAINT "private-diagnostic-sentinel"
  client.batch_execute(sql)
}

///|
pub async fn grant_variable_access(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES (1, 2, 'write')
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write'
  client.execute(sql)
}

///|
pub async fn reset_auth_test_data(pool : @database.Database) -> Unit {
  let delete_org_sql =
    // language = SQL
    #|DELETE FROM organization
    #|WHERE id IN (
    #|  SELECT organization_id
    #|  FROM namespace
    #|  WHERE name_key IN ('moonhub_test_root', 'moonhub_test_team')
    #|    AND organization_id IS NOT NULL
    #|)
  let delete_test_users_sql =
    // language = SQL
    #|DELETE FROM "user"
    #|WHERE name_key IN ('moonhub_test_root', 'moonhub_invited_admin')
  let delete_invitation_sql =
    // language = SQL
    #|DELETE FROM invitation
    #|WHERE name_key IN ('moonhub_test_root', 'moonhub_invited_admin')
  let delete_email_outbox_sql =
    // language = SQL
    #|DELETE FROM email_outbox
    #|WHERE to_email IN ('invited-admin@example.com')
  let _ = pool.execute(delete_org_sql)
  let _ = pool.execute(delete_test_users_sql)
  let _ = pool.execute(delete_invitation_sql)
  let _ = pool.execute(delete_email_outbox_sql)
}

///|
pub let alice_id : @ids.UserId = @ids.UserId::new(1L) catch {
  _ => abort("invalid fixture user ID")
}

///|
pub let bob_id : @ids.UserId = @ids.UserId::new(2L) catch {
  _ => abort("invalid fixture user ID")
}

///|
pub let admin_id : @ids.UserId = @ids.UserId::new(3L) catch {
  _ => abort("invalid fixture user ID")
}

///|
pub async fn set_user_status(
  client : @database.Database,
  user_id : @ids.UserId,
  status : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET status = $1
    #|WHERE id = $2
  ignore(client.execute(sql, params=[status, user_id.0]))
}

///|
pub async fn set_site_admin(
  client : @database.Database,
  user_id : @ids.UserId,
  enabled : Bool,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET is_site_admin = $1
    #|WHERE id = $2
  ignore(client.execute(sql, params=[enabled, user_id.0]))
}

///|
pub async fn set_team_role(
  client : @database.Database,
  team_id : Int64,
  user_id : @ids.UserId,
  role : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE organization_member om
    #|SET role = $1
    #|FROM namespace n
    #|WHERE n.id = $2
    #|  AND om.organization_id = n.organization_id
    #|  AND om.user_id = $3
  let updated = client.execute(sql, params=[role, team_id, user_id.0])
  guard updated > 0 else {
    fail(
      "set_team_role matched no organization_member row for namespace \{team_id}, user \{user_id.0}",
    )
  }
}
