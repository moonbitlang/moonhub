///|
pub async fn stored_token_hash(
  client : @database.Database,
  token_hash : String,
) -> String {
  client
  .query_one("SELECT token_hash FROM access_token WHERE token_hash = $1", params=[
    token_hash,
  ])
  .get_name("token_hash")
}

///|
pub async fn expire_access_token(
  client : @database.Database,
  stored : String,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 day', 'YYYY-MM-DD HH24:MI:SS') WHERE token_hash = $1",
    params=[stored],
  )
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
  let row = client.query_one(
    "SELECT permission, permission_set FROM access_token WHERE token_hash = $1",
    params=[token_hash],
  )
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
  client.execute(
    "UPDATE access_token SET permission_set=NULL WHERE token_hash=$1",
    params=[token_hash],
  )
}

///|
pub async fn corrupt_token_permissions(
  client : @database.Database,
  child_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set='unknown' WHERE id=$1",
    params=[child_id],
  )
}

///|
pub async fn set_token_permissions(
  client : @database.Database,
  malformed : String,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set=$1 WHERE token_hash=$2",
    params=[malformed, token_hash],
  )
}

///|
pub async fn extend_token_expiry(
  client : @database.Database,
  parent_id : Int64,
) -> String {
  client
  .query_one(
    "UPDATE access_token SET expires_at=to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+10 minutes', 'YYYY-MM-DD HH24:MI:SS') WHERE id=$1 RETURNING expires_at",
    params=[parent_id],
  )
  .get_name("expires_at")
}

///|
pub async fn delete_team_demo(client : @database.Database) -> Int32 {
  client.execute("DELETE FROM repository WHERE team_id=1 AND name='demo'")
}

///|
pub async fn seed_private_demo(client : @database.Database) -> Int32 {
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
  client : @database.Database,
  child_id : Int64,
  token_hash : String,
) -> DelegationDetailsRow {
  let row = client.query_one(
    "SELECT a.expires_at,p.permission_set,d.parent_token_id FROM access_token a JOIN delegated_access_token d ON d.token_id=a.id JOIN access_token p ON p.id=d.parent_token_id WHERE a.id=$1 AND p.token_hash=$2",
    params=[child_id, token_hash],
  )
  {
    expires_at: row.get_name("expires_at"),
    permission_set: row.get_name("permission_set"),
  }
}

///|
pub async fn seed_invitations(client : @database.Database) -> Unit {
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
  client : @database.Database,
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
  client : @database.Database,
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
pub async fn reject_invitation_acceptance(client : @database.Database) -> Unit {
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
pub async fn guest_exists(client : @database.Database) -> Bool {
  client.query_opt("SELECT id FROM \"user\" WHERE name_key = 'guest'")
  is Some(_)
}

///|
pub async fn guest_membership_exists(client : @database.Database) -> Bool {
  client.query_opt("SELECT user_id FROM team_member WHERE user_id = 4")
  is Some(_)
}

///|
pub async fn guest_session_exists(client : @database.Database) -> Bool {
  client.query_opt("SELECT id FROM session WHERE user_id = 4") is Some(_)
}

///|
pub async fn allow_invitation_acceptance(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE invitation DROP CONSTRAINT reject_acceptance",
  )
}

///|
pub async fn set_fixture_password(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute("UPDATE \"user\" SET password_hash = $1 WHERE id IN (1, 2)", params=[
    password_hash,
  ])
}

///|
pub async fn set_work_email(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'alice+work@example.com' WHERE id = 1",
  )
}

///|
pub async fn seed_guest_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash,
      #|  team_id, team_role, invited_by_user_id)
      #|VALUES (41, 'team_member', 'guest+team@example.com', 'guest', 'Guest', $1, 3, 'member', 3)
    ),
    params=[password_hash],
  )
}

///|
pub async fn invalidate_invitation(
  client : @database.Database,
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
        "UPDATE invitation SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS') WHERE id = 41"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_invitation(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE invitation SET status = 'sent', expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 day', 'YYYY-MM-DD HH24:MI:SS') WHERE id = 41",
  )
}

///|
pub async fn set_alice_credentials(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'alice@example.com', password_hash = $1 WHERE id = 1",
    params=[password_hash],
  )
}

///|
pub async fn seed_alice_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash,
      #|  team_id, team_role, invited_by_user_id)
      #|VALUES ('team_member', 'alice@example.com', 'alice', 'Alice', $1, 3, 'member', 3)
    ),
    params=[password_hash],
  )
}

///|
pub async fn session_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM session").length()
}

///|
pub async fn invitation_session_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM invitation_session").length()
}

///|
pub async fn session_revision(
  client : @database.Database,
  token_hash : String,
) -> String {
  client
  .query_one(
    "SELECT xmin::text AS revision FROM session WHERE token_hash = $1",
    params=[token_hash],
  )
  .get_name("revision")
}

///|
pub async fn expire_session(
  client : @database.Database,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE session SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') WHERE token_hash = $1",
    params=[token_hash],
  )
}

///|
pub struct LatestResetBodyRow {
  body : String
}

///|
pub async fn latest_reset_body(
  client : @database.Database,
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
  client : @database.Database,
) -> PasswordResetStateRow {
  let row = client.query_one("SELECT token_hash, used_at FROM password_reset")
  { token_hash: row.get_name("token_hash"), used_at: row.get_name("used_at"), }
}

///|
pub async fn age_reset(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE password_reset SET created_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 minutes', 'YYYY-MM-DD HH24:MI:SS')",
  )
}

///|
pub async fn unused_reset_count(client : @database.Database) -> Int32 {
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
  client : @database.Database,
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
  client : @database.Database,
) -> PasswordChangeRecipientRow {
  let row = client.query_one(
    "SELECT to_email FROM email_outbox WHERE template = 'password_changed'",
  )
  { to_email: row.get_name("to_email"), }
}

///|
pub async fn set_alice_email(client : @database.Database) -> Int32 {
  client.execute("UPDATE \"user\" SET email = 'alice@example.com' WHERE id = 1")
}

///|
pub async fn invalidate_reset(
  client : @database.Database,
  mutation : String,
) -> Unit {
  client.batch_execute(
    match mutation {
      "expire_password_reset" =>
        "UPDATE password_reset SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS')"
      "disable_alice" => "UPDATE \"user\" SET status = 'disabled' WHERE id = 1"
      "change_alice_email" =>
        "UPDATE \"user\" SET email = 'other@example.com' WHERE id = 1"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn restore_reset(client : @database.Database) -> Unit {
  client.batch_execute(
    "UPDATE password_reset SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '+30 minutes', 'YYYY-MM-DD HH24:MI:SS'); UPDATE \"user\" SET email = 'alice@example.com', status = 'active' WHERE id = 1;",
  )
}

///|
pub struct AlicePasswordHashRow {
  password_hash : String
}

///|
pub async fn alice_password_hash(
  client : @database.Database,
) -> AlicePasswordHashRow {
  let row = client.query_one("SELECT password_hash FROM \"user\" WHERE id = 1")
  { password_hash: row.get_name("password_hash"), }
}

///|
pub async fn delete_alice(client : @database.Database) -> Int32 {
  client.execute("DELETE FROM \"user\" WHERE id = 1")
}

///|
pub async fn seed_reset_accounts(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email = 'alice@example.com' WHERE id = 1;
      #|UPDATE "user" SET email = 'bob@example.com', status = 'disabled' WHERE id = 2;
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, is_site_admin)
      #|VALUES ('root', 'pending@example.com', 'pending', 'Pending', 'test', TRUE);
    ),
  )
}

///|
pub async fn reset_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM password_reset").length()
}

///|
pub async fn outbox_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM email_outbox").length()
}

///|
pub async fn age_reset_past_limit(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE password_reset SET created_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-61 minutes', 'YYYY-MM-DD HH24:MI:SS')",
  )
}

///|
pub async fn reject_reset_mail(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|UPDATE "user" SET email = 'alice@example.com' WHERE id = 1;
      #|ALTER TABLE email_outbox ADD CONSTRAINT reject_reset_mail CHECK (false) NOT VALID;
    ),
  )
}

///|
pub async fn allow_reset_mail(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE email_outbox DROP CONSTRAINT reject_reset_mail",
  )
}

///|
pub async fn reject_reset_revocation(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE access_token ADD CONSTRAINT reject_reset CHECK (revoked_at IS NULL)",
  )
}

///|
pub async fn reset_used_at(client : @database.Database) -> String? {
  client.query_one("SELECT used_at FROM password_reset").get_name("used_at")
}

///|
pub async fn allow_reset_revocation(client : @database.Database) -> Unit {
  client.batch_execute("ALTER TABLE access_token DROP CONSTRAINT reject_reset")
}

///|
pub async fn seed_reserved_names(client : @database.Database) -> Unit {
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
  client : @database.Database,
  table : String,
  name : String,
) -> Int64 {
  guard ["team", "\"user\"", "invitation"].contains(table) else {
    fail("unknown fixture table")
  }
  client
  .query_one("SELECT count(*) n FROM " + table + " WHERE name_key=$1", params=[
    name,
  ])
  .get_name("n")
}

///|
pub async fn seed_reserved_invitation(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin, expires_at) VALUES (90, 'root', 'api@localhost', 'api', 'API', 'test', TRUE, '2999-01-01')",
  )
}

///|
pub async fn api_user_count(client : @database.Database) -> Int64 {
  client
  .query_one("SELECT count(*) n FROM \"user\" WHERE name_key='api'")
  .get_name("n")
}

///|
pub async fn api_team_count(client : @database.Database) -> Int64 {
  client
  .query_one("SELECT count(*) n FROM team WHERE name_key='api'")
  .get_name("n")
}

///|
pub async fn invited_user_id(client : @database.Database) -> Int64? {
  client
  .query_one("SELECT invited_user_id FROM invitation WHERE id=90")
  .get_name("invited_user_id")
}

///|
pub async fn invalidate_admin(
  client : @database.Database,
  mutation : String,
) -> Int32 {
  client.execute(
    match mutation {
      "demote_admin" => "UPDATE \"user\" SET is_site_admin = FALSE WHERE id = 3"
      "disable_admin" =>
        "UPDATE \"user\" SET is_site_admin = TRUE, status = 'disabled' WHERE id = 3"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn seed_management_admin(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO "user" (id, name_key, display_name, password_hash, is_site_admin)
      #|VALUES (1, 'admin', 'Admin', 'test', TRUE);
      #|INSERT INTO team (id, name_key, display_name, kind) VALUES (1, 'admin', 'Admin', 'personal');
      #|INSERT INTO repository (team_id, name, visibility) VALUES (1, 'demo', 'private');
    ),
  )
}

///|
pub async fn corrupt_account_token(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE access_token SET permission_set='unknown-sentinel' WHERE id=$1",
    params=[id],
  )
}

///|
pub async fn seed_team_invitations(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name,
      #|  password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES (4, 'team_member', 'first@example.com', 'first', 'First', $1, 3, 'admin', 3),
      #|  (5, 'team_member', 'second@example.com', 'second', 'Second', $2, 3, 'member', 3)
    ),
    params=[password_hash, password_hash],
  )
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
  let row = client.query_one(
    "SELECT status, accepted_user_id, accepted_at FROM invitation WHERE id = 5",
  )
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
  client
  .query_one(
    "SELECT role FROM team_member WHERE team_id = 3 AND user_id = $1",
    params=[user_id],
  )
  .get_name("role")
}

///|
pub async fn accepted_user_id(
  client : @database.Database,
  invitation_id : Int64,
) -> Int64 {
  client
  .query_one(
    "SELECT accepted_user_id FROM invitation WHERE id = $1 AND status = 'accepted'",
    params=[invitation_id],
  )
  .get_name("accepted_user_id")
}

///|
pub async fn seed_admin_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin)
      #|VALUES (41, 'root', 'new-root@localhost', 'new-root', 'New root', $1, TRUE)
    ),
    params=[password_hash],
  )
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
  let row = client.query_one(
    "SELECT status, accepted_user_id FROM invitation WHERE id = $1",
    params=[invitation_id],
  )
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
  let row = client.query_one(
    "SELECT t.name_key, t.kind, m.role FROM team_member AS m JOIN team AS t ON t.id = m.team_id WHERE m.user_id = $1",
    params=[user_id.0],
  )
  {
    name_key: row.get_name("name_key"),
    kind: row.get_name("kind"),
    role: row.get_name("role"),
  }
}

///|
pub async fn seed_conflicting_invitation(client : @database.Database) -> Int64 {
  client
  .query_one(
    (
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES ('team_member', 'guest@example.com', 'guest', 'Guest', 'test', 3, 'member', 1)
      #|RETURNING id
    ),
  )
  .get_name("id")
}

///|
pub async fn conflict_with_guest(
  client : @database.Database,
  field : String,
) -> Int32 {
  client.execute(
    if field == "email" {
      "UPDATE \"user\" SET email = 'guest@example.com' WHERE id = 2"
    } else {
      "UPDATE \"user\" SET name_key = 'guest' WHERE id = 2"
    },
  )
}

///|
pub async fn user_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM \"user\"").length()
}

///|
pub async fn bob_password_hash(client : @database.Database) -> String {
  client
  .query_one("SELECT password_hash FROM \"user\" WHERE id = 2")
  .get_name("password_hash")
}

///|
pub async fn bob_membership(client : @database.Database) -> Bool {
  client.query_opt(
    "SELECT user_id FROM team_member WHERE team_id = 3 AND user_id = 2",
  )
  is Some(_)
}

///|
pub async fn set_alice_work_credentials(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'alice+work@example.com', password_hash = $1 WHERE id = 1",
    params=[password_hash],
  )
}

///|
pub async fn seed_login_invitation(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO invitation (id, kind, email, name_key, display_name,
      #|  password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES (41, 'team_member', 'guest@example.com', 'guest', 'Guest', $1, 3, 'member', 3)
    ),
    params=[password_hash],
  )
}

///|
pub async fn message_body(client : @database.Database) -> String {
  client.query_one("SELECT body FROM email_outbox").get_name("body")
}

///|
pub async fn seed_reset_invitation(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin) VALUES (44, 'root', 'pending@example.com', 'pending', 'Pending', 'test', TRUE)",
  )
}

///|
pub async fn registered_guest_id(client : @database.Database) -> Bool {
  client.query_opt("SELECT id FROM \"user\" WHERE email = 'guest@example.com'")
  is Some(_)
}

///|
pub async fn verification_message_body(client : @database.Database) -> String {
  client
  .query_one(
    "SELECT body FROM email_outbox WHERE template = 'registration_verification'",
  )
  .get_name("body")
}

///|
pub async fn backdate_issue(
  client : @database.Database,
  issue_id : @ids.IssueId,
) -> Int32 {
  client.execute(
    "UPDATE issue SET created_at = '2020-01-02 03:04:05' WHERE id = $1",
    params=[issue_id.0],
  )
}

///|
pub async fn seed_namespace_user(
  client : @database.Database,
  password_hash : String,
) -> Int32 {
  client.execute(
    "INSERT INTO \"user\" (name_key, display_name, email, password_hash) VALUES ('moonhub_invited_admin', 'Invited Admin', 'invited-admin@example.com', $1)",
    params=[password_hash],
  )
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
  let row = client.query_one(
    (
      #|SELECT
      #|  invitation_id,
      #|  status AS status,
      #|  provider_message_id
      #|FROM email_outbox
      #|WHERE id = $1
    ),
    params=[outbox_id],
  )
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
  let row = client.query_one(
    (
      #|SELECT id, status AS status
      #|FROM invitation
      #|WHERE email = 'invited-admin@example.com'
      #|ORDER BY id DESC
      #|LIMIT 1
    ),
  )
  { id: row.get_name("id"), status: row.get_name("status"), }
}

///|
pub async fn fail_invitation_delivery(
  client : @database.Database,
  outbox_id : Int64,
) -> Int32 {
  client.execute(
    (
      #|UPDATE email_outbox
      #|SET status = 'failed',
      #|    attempt_count = 10,
      #|    last_error = 'test delivery failure'
      #|WHERE id = $1
    ),
    params=[outbox_id],
  )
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
  let row = client.query_one(
    (
      #|SELECT
      #|  status AS status,
      #|  attempt_count,
      #|  last_error,
      #|  provider_message_id,
      #|  sent_at AS sent_at
      #|FROM email_outbox
      #|WHERE id = $1
    ),
    params=[outbox_id],
  )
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
  let row = client.query_one(
    (
      #|SELECT status AS status
      #|FROM invitation
      #|WHERE id = $1
    ),
    params=[invitation_id],
  )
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
  let row = client.query_one(
    (
      #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, team_id, team_role, invited_by_user_id)
      #|VALUES ('team_member', 'guest@example.com', 'guest', 'Guest', $1, 3, 'member', 3) RETURNING id
    ),
    params=[password_hash],
  )
  { id: row.get_name("id"), }
}

///|
pub async fn seed_invitation_mail(
  client : @database.DbTransaction,
  id : Int64,
  body : String,
) -> Int32 {
  client.execute(
    "INSERT INTO email_outbox (invitation_id, to_email, subject, body, template) VALUES ($1, 'guest@example.com', 'Invitation', $2, 'team_invitation')",
    params=[id, body],
  )
}

///|
pub async fn set_invitation_delivery(
  client : @database.Database,
  status : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE email_outbox SET status = $1 WHERE invitation_id = $2",
    params=[status, id],
  )
}

///|
pub async fn disable_site_admin(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET is_site_admin = TRUE, status = 'disabled' WHERE id = 3",
  )
}

///|
pub async fn set_invitation_expiry(
  client : @database.Database,
  status : String,
  offset : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE invitation SET status = $1, expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + $2::text::interval, 'YYYY-MM-DD HH24:MI:SS') WHERE id = $3",
    params=[status, offset, id],
  )
}

///|
pub async fn delete_invitation_mail(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute("DELETE FROM email_outbox WHERE invitation_id = $1", params=[
    id,
  ])
}

///|
pub async fn seed_sent_invitation_mail(
  client : @database.Database,
  id : Int64,
  body : String,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO email_outbox (invitation_id, to_email, subject, body, template, status, last_error, sent_at)
      #|VALUES ($1, 'guest@example.com', '<img src=x>', $2, 'team_invitation', 'failed', '<script>error</script>', to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')),
      #|  ($3, 'guest@example.com', 'Other email', 'Unrelated secret', 'plain', 'pending', NULL, NULL)
    ),
    params=[id, body, id],
  )
}

///|
pub async fn invitation_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM invitation").length()
}

///|
pub async fn set_private_member_email(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE \"user\" SET email = 'private-member@example.com' WHERE id = 1",
  )
}

///|
pub async fn expire_team_invitation(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE invitation SET expires_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 second', 'YYYY-MM-DD HH24:MI:SS') WHERE id = $1",
    params=[id],
  )
}

///|
pub async fn set_invitation_status(
  client : @database.Database,
  state : String,
  id : Int64,
) -> Int32 {
  client.execute("UPDATE invitation SET status = $1 WHERE id = $2", params=[
    state, id,
  ])
}

///|
pub async fn set_previous_delivery_error(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE email_outbox SET last_error = 'prior failure' WHERE invitation_id = $1",
    params=[id],
  )
}

///|
pub async fn reject_invitation_mail(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE email_outbox ADD CONSTRAINT \"private-diagnostic-sentinel\" CHECK (false) NOT VALID",
  )
}

///|
pub async fn allow_invitation_mail(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE email_outbox DROP CONSTRAINT \"private-diagnostic-sentinel\"",
  )
}

///|
pub async fn grant_variable_access(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id,user_id,role) SELECT team_id,2,'member' FROM repository WHERE id=1",
  )
}

///|
pub async fn reset_auth_test_data(pool : @database.Database) -> Unit {
  let _ = pool.execute(
    (
      #|DELETE FROM team
      #|WHERE name_key IN ('moonhub_test_root', 'moonhub_test_team')
    ),
  )
  let _ = pool.execute(
    (
      #|DELETE FROM "user"
      #|WHERE name_key IN ('moonhub_test_root', 'moonhub_invited_admin')
    ),
  )
  let _ = pool.execute(
    (
      #|DELETE FROM invitation
      #|WHERE name_key IN ('moonhub_test_root', 'moonhub_invited_admin')
    ),
  )
  let _ = pool.execute(
    (
      #|DELETE FROM email_outbox
      #|WHERE to_email IN ('invited-admin@example.com')
    ),
  )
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
  ignore(
    client.execute("UPDATE \"user\" SET status = $1 WHERE id = $2", params=[
      status,
      user_id.0,
    ]),
  )
}

///|
pub async fn set_site_admin(
  client : @database.Database,
  user_id : @ids.UserId,
  enabled : Bool,
) -> Unit {
  ignore(
    client.execute("UPDATE \"user\" SET is_site_admin = $1 WHERE id = $2", params=[
      enabled,
      user_id.0,
    ]),
  )
}

///|
pub async fn set_team_role(
  client : @database.Database,
  team_id : Int64,
  user_id : @ids.UserId,
  role : String,
) -> Unit {
  ignore(
    client.execute(
      "UPDATE team_member SET role = $1 WHERE team_id = $2 AND user_id = $3",
      params=[role, team_id, user_id.0],
    ),
  )
}
