///|
pub async fn stored_token_hash(
  client : @database.DbClient,
  token_hash : String,
) -> String {
  client
  .query_one("SELECT token_hash FROM access_token WHERE token_hash = ?", params=[
    token_hash,
  ])
  .get_name("token_hash")
}

///|
pub async fn expire_access_token(
  client : @database.DbClient,
  stored : String,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET expires_at = datetime('now', '-1 day') WHERE token_hash = ?",
    params=[stored],
  )
}

///|
pub async fn disable_user(
  client : @database.DbClient,
  alice_id : @ids.UserId,
) -> Int32 {
  client.execute("UPDATE \"user\" SET status = 'disabled' WHERE id = ?", params=[
    alice_id,
  ])
}

///|
pub struct TokenPermissionsRow {
  permission : String
  permission_set : String
}

///|
pub async fn token_permissions(
  client : @database.DbClient,
  token_hash : String,
) -> TokenPermissionsRow {
  let row = client.query_one(
    "SELECT permission, permission_set FROM access_token WHERE token_hash = ?",
    params=[token_hash],
  )
  {
    permission: row.get_name("permission"),
    permission_set: row.get_name("permission_set"),
  }
}

///|
pub async fn clear_token_permissions(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set=NULL WHERE token_hash=?",
    params=[token_hash],
  )
}

///|
pub async fn corrupt_token_permissions(
  client : @database.DbClient,
  child_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set='unknown' WHERE id=?",
    params=[child_id],
  )
}

///|
pub async fn set_token_permissions(
  client : @database.DbClient,
  malformed : String,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set=? WHERE token_hash=?",
    params=[malformed, token_hash],
  )
}

///|
pub async fn extend_token_expiry(
  client : @database.DbClient,
  parent_id : Int64,
) -> String {
  client
  .query_one(
    "UPDATE access_token SET expires_at=datetime('now', '+10 minutes') WHERE id=? RETURNING expires_at",
    params=[parent_id],
  )
  .get_name("expires_at")
}

///|
pub async fn delete_team_demo(client : @database.DbClient) -> Int32 {
  client.execute("DELETE FROM repository WHERE team_id=1 AND name='demo'")
}

///|
pub async fn seed_private_demo(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository(team_id,name,visibility) VALUES (1,'demo','private')",
  )
}

///|
pub struct DelegationDetailsRow {
  expires_at : String
  permission_set : String
}

///|
pub async fn delegation_details(
  client : @database.DbClient,
  child_id : Int64,
  token_hash : String,
) -> DelegationDetailsRow {
  let row = client.query_one(
    "SELECT a.expires_at,p.permission_set,d.parent_token_id FROM access_token a JOIN delegated_access_token d ON d.token_id=a.id JOIN access_token p ON p.id=d.parent_token_id WHERE a.id=? AND p.token_hash=?",
    params=[child_id, token_hash],
  )
  {
    expires_at: row.get_name("expires_at"),
    permission_set: row.get_name("permission_set"),
  }
}

///|
pub async fn seed_invitations(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name,
      #|  password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES (1, 'team_member', 'guest@example.com', 'guest', 'Guest', 'test', 1, 'member', 3),
      #|  (4, 'team_member', 'pending@example.com', 'pending', 'Pending', 'test', 1, 'member', 3);
    ),
  )
}

///|
pub struct AcceptedInvitationRow {
  status : String
  accepted_user_id : Int64
}

///|
pub async fn accepted_invitation(
  client : @database.DbClient,
) -> AcceptedInvitationRow {
  let row = client.query_one(
    "SELECT status, accepted_user_id FROM invitation WHERE id = 1",
  )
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
  client : @database.DbClient,
) -> PendingInvitationRow {
  let row = client.query_one(
    "SELECT status, accepted_user_id, accepted_at FROM invitation WHERE id = 4",
  )
  {
    status: row.get_name("status"),
    accepted_user_id: row.get_name("accepted_user_id"),
    accepted_at: row.get_name("accepted_at"),
  }
}

///|
pub async fn reject_invitation_acceptance(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name,
      #|  password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES (4, 'team_member', 'guest@example.com', 'guest', 'Guest', 'test', 1, 'member', 3);
      #|ALTER TABLE invitation ADD CONSTRAINT reject_acceptance CHECK (status <> 'accepted');
    ),
  )
}

///|
pub async fn guest_exists(client : @database.DbClient) -> Bool {
  client.query_opt("SELECT id FROM \"user\" WHERE name_key = 'guest'")
  is Some(_)
}

///|
pub async fn guest_membership_exists(client : @database.DbClient) -> Bool {
  client.query_opt("SELECT user_id FROM team_member WHERE user_id = 4")
  is Some(_)
}

///|
pub async fn guest_session_exists(client : @database.DbClient) -> Bool {
  client.query_opt("SELECT id FROM session WHERE user_id = 4") is Some(_)
}

///|
pub async fn allow_invitation_acceptance(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE invitation DROP CONSTRAINT reject_acceptance",
  )
}

///|
pub async fn set_fixture_password(
  client : @database.DbClient,
  password_hash : String,
) -> Int32 {
  client.execute("UPDATE \"user\" SET password_hash = ? WHERE id IN (1, 2)", params=[
    password_hash,
  ])
}

///|
pub async fn set_work_email(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'alice+work@example.com' WHERE id = 1",
  )
}

///|
pub async fn seed_guest_invitation(
  client : @database.DbClient,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash,
      #|  team_id, team_role, invited_by_user_id)
      #|VALUES (41, 'team_member', 'guest+team@example.com', 'guest', 'Guest', ?, 3, 'member', 3)
    ),
    params=[password_hash],
  )
}

///|
pub async fn invalidate_invitation(
  client : @database.DbClient,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "revoke_invitation" =>
        "UPDATE invitation SET status = 'revoked' WHERE id = 41"
      "mark_invitation_expired" =>
        "UPDATE invitation SET status = 'expired' WHERE id = 41"
      "accept_invitation" =>
        "UPDATE invitation SET status = 'accepted' WHERE id = 41"
      "expire_invitation" =>
        "UPDATE invitation SET expires_at = datetime('now', '-1 second') WHERE id = 41"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_invitation(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE invitation SET status = 'sent', expires_at = datetime('now', '+1 day') WHERE id = 41",
  )
}

///|
pub async fn set_alice_credentials(
  client : @database.DbClient,
  password_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'alice@example.com', password_hash = ? WHERE id = 1",
    params=[password_hash],
  )
}

///|
pub async fn seed_alice_invitation(
  client : @database.DbClient,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash,
      #|  team_id, team_role, invited_by_user_id)
      #|VALUES ('team_member', 'alice@example.com', 'alice', 'Alice', ?, 3, 'member', 3)
    ),
    params=[password_hash],
  )
}

///|
pub async fn disable_alice(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET status = 'disabled' WHERE id = 1")
}

///|
pub async fn session_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM session").length()
}

///|
pub async fn invitation_session_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM invitation_session").length()
}

///|
pub async fn session_revision(
  client : @database.DbClient,
  token_hash : String,
) -> String {
  client
  .query_one(
    "SELECT xmin::text AS revision FROM session WHERE token_hash = ?",
    params=[token_hash],
  )
  .get_name("revision")
}

///|
pub async fn activate_alice(client : @database.DbClient) -> Unit {
  client.batch_execute("UPDATE \"user\" SET status = 'active' WHERE id = 1")
}

///|
pub async fn expire_session(
  client : @database.DbClient,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE session SET expires_at = datetime('now') WHERE token_hash = ?",
    params=[token_hash],
  )
}

///|
pub struct LatestResetBodyRow {
  body : String
}

///|
pub async fn latest_reset_body(
  client : @database.DbClient,
) -> LatestResetBodyRow {
  let row = client.query_one(
    "SELECT body FROM email_outbox WHERE template = 'password_reset' ORDER BY id DESC LIMIT 1",
  )
  { body: row.get_name("body"), }
}

///|
pub struct PasswordResetStateRow {
  token_hash : String
  used_at : String?
}

///|
pub async fn password_reset_state(
  client : @database.DbClient,
) -> PasswordResetStateRow {
  let row = client.query_one("SELECT token_hash, used_at FROM password_reset")
  { token_hash: row.get_name("token_hash"), used_at: row.get_name("used_at"), }
}

///|
pub async fn age_reset(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE password_reset SET created_at = datetime('now', '-2 minutes')",
  )
}

///|
pub async fn unused_reset_count(client : @database.DbClient) -> Int32 {
  client
  .query_all("SELECT id FROM password_reset WHERE used_at IS NULL")
  .length()
}

///|
pub struct ResetMessagesRow {
  body : String
  status : String
}

///|
pub async fn reset_messages(
  client : @database.DbClient,
) -> Array[ResetMessagesRow] {
  client
  .query_all(
    "SELECT body, status FROM email_outbox WHERE template = 'password_reset'",
  )
  .map(row => { body: row.get_name("body"), status: row.get_name("status"), })
}

///|
pub struct PasswordChangeRecipientRow {
  to_email : String
}

///|
pub async fn password_change_recipient(
  client : @database.DbClient,
) -> PasswordChangeRecipientRow {
  let row = client.query_one(
    "SELECT to_email FROM email_outbox WHERE template = 'password_changed'",
  )
  { to_email: row.get_name("to_email"), }
}

///|
pub async fn set_alice_email(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET email = 'alice@example.com' WHERE id = 1")
}

///|
pub async fn invalidate_reset(
  client : @database.DbClient,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "expire_password_reset" =>
        "UPDATE password_reset SET expires_at = datetime('now', '-1 second')"
      "disable_alice" => "UPDATE \"user\" SET status = 'disabled' WHERE id = 1"
      "change_alice_email" =>
        "UPDATE \"user\" SET email = 'other@example.com' WHERE id = 1"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_reset(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "UPDATE password_reset SET expires_at = datetime('now', '+30 minutes'); UPDATE \"user\" SET email = 'alice@example.com', status = 'active' WHERE id = 1;",
  )
}

///|
pub struct AlicePasswordHashRow {
  password_hash : String
}

///|
pub async fn alice_password_hash(
  client : @database.DbClient,
) -> AlicePasswordHashRow {
  let row = client.query_one("SELECT password_hash FROM \"user\" WHERE id = 1")
  { password_hash: row.get_name("password_hash"), }
}

///|
pub async fn delete_alice(client : @database.DbClient) -> Int32 {
  client.execute("DELETE FROM \"user\" WHERE id = 1")
}

///|
pub async fn seed_reset_accounts(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email = 'alice@example.com' WHERE id = 1;
      #|UPDATE "user" SET email = 'bob@example.com', status = 'disabled' WHERE id = 2;
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, is_site_admin)
      #|VALUES ('root', 'pending@example.com', 'pending', 'Pending', 'test', 1);
    ),
  )
}

///|
pub async fn reset_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM password_reset").length()
}

///|
pub async fn outbox_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM email_outbox").length()
}

///|
pub async fn age_reset_past_limit(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE password_reset SET created_at = datetime('now', '-61 minutes')",
  )
}

///|
pub async fn reject_reset_mail(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email = 'alice@example.com' WHERE id = 1;
      #|ALTER TABLE email_outbox ADD CONSTRAINT reject_reset_mail CHECK (false) NOT VALID;
    ),
  )
}

///|
pub async fn allow_reset_mail(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE email_outbox DROP CONSTRAINT reject_reset_mail",
  )
}

///|
pub async fn reject_reset_revocation(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE access_token ADD CONSTRAINT reject_reset CHECK (revoked_at IS NULL)",
  )
}

///|
pub async fn reset_used_at(client : @database.DbClient) -> String? {
  client.query_one("SELECT used_at FROM password_reset").get_name("used_at")
}

///|
pub async fn allow_reset_revocation(client : @database.DbClient) -> Unit {
  client.batch_execute("ALTER TABLE access_token DROP CONSTRAINT reject_reset")
}

///|
pub async fn seed_reserved_names(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO team (name_key, display_name, kind) VALUES ('acme', 'Acme', 'org');
      #|INSERT INTO invitation (id, kind, email, name_key, display_name,
      #|  password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES (9, 'team_member', 'newcomer@example.com', 'newcomer', 'Newcomer',
      #|  'test', (SELECT id FROM team WHERE name_key='acme'), 'member', 3);
    ),
  )
}

///|
pub async fn namespace_count(
  client : @database.DbClient,
  table : String,
  name : String,
) -> Int64 {
  guard ["team", "\"user\"", "invitation"].contains(table) else {
    fail("unknown fixture table")
  }
  client
  .query_one("SELECT count(*) n FROM " + table + " WHERE name_key=?", params=[
    name,
  ])
  .get_name("n")
}

///|
pub async fn seed_reserved_invitation(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin, expires_at) VALUES (90, 'root', 'api@localhost', 'api', 'API', 'test', 1, '2999-01-01')",
  )
}

///|
pub async fn api_user_count(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT count(*) n FROM \"user\" WHERE name_key='api'")
  .get_name("n")
}

///|
pub async fn api_team_count(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT count(*) n FROM team WHERE name_key='api'")
  .get_name("n")
}

///|
pub async fn invited_user_id(client : @database.DbClient) -> Int64? {
  client
  .query_one("SELECT invited_user_id FROM invitation WHERE id=90")
  .get_name("invited_user_id")
}

///|
pub async fn invalidate_admin(
  client : @database.DbClient,
  mutation : String,
) -> Int32 {
  client.execute(
    match mutation {
      "demote_admin" => "UPDATE \"user\" SET is_site_admin = 0 WHERE id = 3"
      "disable_admin" =>
        "UPDATE \"user\" SET is_site_admin = 1, status = 'disabled' WHERE id = 3"
      _ => fail("unknown fixture")
    },
  )
}
