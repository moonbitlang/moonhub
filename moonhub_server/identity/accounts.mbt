///|
pub async fn ensure_root_invitation(
  pool : @database.Database,
  root : RootUserConfig,
) -> Unit {
  guard @domain.valid_name_key(root.name_key) else {
    raise @domain.BadRequest(message="invalid or reserved root username")
  }
  pool.with_client(client => {
    let admin_sql =
      #|SELECT id
      #|FROM "user"
      #|WHERE is_site_admin = 1
      #|  AND status = 'active'
      #|LIMIT 1
    if client.query_opt(admin_sql) is Some(_) {
      return
    }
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
    let password_hash = hash_password(root.initial_password)
    let _ = client.execute(sql, params=[
      root.name_key,
      root.name_key,
      root.name_key,
      password_hash,
    ])
  })
}

///|
pub async fn authenticate_user(
  pool : @database.Database,
  identifier : String,
  password : String,
) -> LoginResult? {
  // Usernames cannot contain '@'; the lookup column is never user-supplied SQL.
  let (column, identifier) = if identifier.contains("@") {
    ("email", @domain.normalize_email(identifier))
  } else {
    ("name_key", identifier.trim().to_owned())
  }
  guard !identifier.is_empty() else { return None }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let user_sql =
        $|SELECT id, name_key, display_name, is_site_admin, password_hash, status
        $|FROM "user"
        $|WHERE \{column} = ?
      if tx.query_opt(user_sql, params=[identifier]) is Some(row) {
        guard (row.get_name("status") : String) == "active" else { return None }
        let password_hash : String = row.get_name("password_hash")
        guard verify_password(password, password_hash) else { return None }
        let user : @domain.CurrentUser = {
          id: row.get_name("id"),
          name_key: row.get_name("name_key"),
          display_name: row.get_name("display_name"),
          is_site_admin: row.get_name("is_site_admin"),
          time_zone: None,
        }
        let token = create_session_token(tx, user.id)
        let _ = user
        Some({ token, invitation: None, })
      } else {
        let invitation_sql =
          $|SELECT id, name_key, display_name, password_hash
          $|FROM invitation
          $|WHERE \{column} = ?
          $|  AND invited_user_id IS NULL
          $|  AND status = 'sent'
          $|  AND expires_at > datetime('now')
          $|  AND password_hash <> ''
          $|ORDER BY id DESC
          $|LIMIT 1
        if tx.query_opt(invitation_sql, params=[identifier]) is Some(row) {
          let password_hash : String = row.get_name("password_hash")
          guard verify_password(password, password_hash) else { return None }
          let invitation : InvitationLogin = { id: row.get_name("id"), }
          let token = create_invitation_session_token(tx, invitation.id)
          Some({ token, invitation: Some(invitation), })
        } else {
          None
        }
      }
    })
  })
}

///|
pub async fn lookup_session_user(
  pool : @database.Database,
  token : String,
) -> @domain.CurrentUser? {
  pool.with_client(client => {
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
    let token_hash = hash_token(token)
    if client.query_opt(sql, params=[token_hash]) is Some(row) {
      let _ = client.execute(
        "UPDATE session SET last_seen_at = datetime('now') WHERE token_hash = ?",
        params=[token_hash],
      )
      Some({
        id: row.get_name("id"),
        name_key: row.get_name("name_key"),
        display_name: row.get_name("display_name"),
        is_site_admin: row.get_name("is_site_admin"),
        time_zone: row.get_name("time_zone"),
      })
    } else {
      None
    }
  })
}

///|
pub async fn lookup_invitation_session(
  pool : @database.Database,
  token : String,
) -> InvitationSession? {
  pool.with_client(client => {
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
    let token_hash = hash_token(token)
    if client.query_opt(sql, params=[token_hash]) is Some(row) {
      Some({
        id: row.get_name("invitation_id"),
        name_key: row.get_name("name_key"),
        display_name: row.get_name("display_name"),
        requires_registration_code: row.get_name("requires_registration_code"),
      })
    } else {
      None
    }
  })
}

///|
pub async fn revoke_session(pool : @database.Database, token : String) -> Unit {
  pool.with_client(client => {
    let _ = client.execute(
      (
        #|UPDATE session
        #|SET revoked_at = datetime('now')
        #|WHERE token_hash = ?
        #|  AND revoked_at IS NULL
      ),
      params=[hash_token(token)],
    )
    let _ = client.execute(
      (
        #|UPDATE invitation_session
        #|SET revoked_at = datetime('now')
        #|WHERE token_hash = ?
        #|  AND revoked_at IS NULL
      ),
      params=[hash_token(token)],
    )
  })
}

///|
async fn ensure_personal_namespace(
  tx : @database.DbTransaction,
  user : @domain.CurrentUser,
) -> Unit {
  guard @domain.valid_name_key(user.name_key) else {
    raise @domain.BadRequest(message="invalid or reserved username")
  }
  // A name_key already used by another namespace is left untouched: the account
  // then has no personal namespace instead of taking over someone else's team.
  let existing = tx.query_opt(
    "SELECT id FROM team WHERE name_key = ? AND kind = 'personal'",
    params=[user.name_key],
  )
  if existing is None {
    let inserted = tx.query_opt(
      (
        #|INSERT INTO team (name_key, display_name, kind)
        #|VALUES (?, ?, 'personal')
        #|ON CONFLICT (name_key) DO NOTHING
        #|RETURNING id
      ),
      params=[user.name_key, user.display_name],
    )
    guard inserted is Some(_) else { return }
  }
  let _ = tx.execute(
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
    params=[user.name_key, user.id],
  )
}

///|
pub async fn accept_invitation(
  pool : @database.Database,
  invitation_session : InvitationSession,
  new_password : String,
  registration_code~ : String = "",
) -> LoginResult? {
  pool.with_client(client => {
    client.with_transaction(tx => {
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
      if tx.query_opt(invitation_sql, params=[invitation_session.id])
        is Some(row) {
        let kind : String = row.get_name("kind")
        let email : String = row.get_name("email")
        let name_key : String = row.get_name("name_key")
        guard @domain.valid_name_key(name_key) else {
          raise @domain.BadRequest(
            message="invalid or reserved invitation username",
          )
        }
        let display_name : String = row.get_name("display_name")
        let is_site_admin : Bool = row.get_name("is_site_admin")
        let team_id : Int64? = row.get_name("team_id")
        let team_role : String? = row.get_name("team_role")
        let code_id = if kind == "root" {
          None
        } else {
          Some(available_registration_code_id(tx, registration_code))
        }
        let password_hash = hash_password(new_password)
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
        let user_row = tx.query_opt(create_user_sql, params~)
        guard user_row is Some(user_row) else { return None }
        let user : @domain.CurrentUser = {
          id: user_row.get_name("id"),
          name_key: user_row.get_name("name_key"),
          display_name: user_row.get_name("display_name"),
          is_site_admin: user_row.get_name("is_site_admin"),
          time_zone: None,
        }
        // Every activated account owns a personal namespace, which is the only
        // namespace it may create repositories in without an administrator.
        ensure_personal_namespace(tx, user)
        if code_id is Some(id) {
          redeem_registration_code(tx, id, user.id)
        }
        if kind != "root" {
          let member_params : Array[&@database.DbParam] = [
            team_id.unwrap() as &@database.DbParam,
            user.id as &@database.DbParam,
            team_role.unwrap() as &@database.DbParam,
          ]
          let _ = tx.execute(
            (
              #|INSERT INTO team_member (team_id, user_id, role)
              #|VALUES (?, ?, ?)
              #|ON CONFLICT (team_id, user_id) DO UPDATE
              #|SET role = excluded.role
            ),
            params=member_params,
          )
        }
        let _ = tx.execute(
          (
            #|UPDATE invitation
            #|SET status = 'accepted',
            #|    accepted_at = datetime('now'),
            #|    accepted_user_id = ?
            #|WHERE id = ?
          ),
          params=[user.id, invitation_session.id],
        )
        let _ = tx.execute(
          (
            #|UPDATE invitation_session
            #|SET revoked_at = datetime('now')
            #|WHERE invitation_id = ?
          ),
          params=[invitation_session.id],
        )
        let token = create_session_token(tx, user.id)
        let _ = user
        Some({ token, invitation: None, })
      } else {
        None
      }
    })
  })
}

///|
pub async fn create_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  name_key : String,
  display_name : String,
) -> Bool {
  guard @domain.valid_name_key(name_key) else {
    raise @domain.BadRequest(message="invalid or reserved namespace name")
  }
  pool.with_client(client => {
    client.with_transaction(
      tx => {
        let reserved = tx.query_opt(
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
        guard reserved is None else { return false }
        if tx.query_opt(
            "INSERT INTO team (name_key, display_name, kind) VALUES (?, ?, 'org') ON CONFLICT (name_key) DO NOTHING RETURNING id",
            params=[name_key, display_name],
          )
          is Some(team_row) {
          let team_id : Int64 = team_row.get_name("id")
          let sql =
            #|INSERT INTO team_member (team_id, user_id, role)
            #|VALUES (?, ?, 'owner')
          let params : Array[&@database.DbParam] = [
            team_id as &@database.DbParam,
            actor.id as &@database.DbParam,
          ]
          let _ = tx.execute(sql, params~)
          true
        } else {
          false
        }
      },
      immediate=true,
    )
  })
}

///|
pub async fn list_teams(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[TeamSummary] {
  pool.with_client(client => {
    let rows = if actor.is_site_admin {
      client.query_all(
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
        params=[actor.id],
      )
    } else {
      client.query_all(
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
        params=[actor.id],
      )
    }
    rows.map(row => {
      id: row.get_name("id"),
      name_key: row.get_name("name_key"),
      display_name: row.get_name("display_name"),
      kind: row.get_name("kind"),
      role: row.get_name("role"),
    })
  })
}

///|
pub async fn personal_namespace(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> TeamSummary? {
  match get_team_by_name_key(pool, actor.name_key) {
    Some(team) if team.kind == "personal" => Some(team)
    _ => None
  }
}

///|
pub async fn get_team_by_name_key(
  pool : @database.Database,
  name_key : String,
) -> TeamSummary? {
  pool.with_client(client => {
    if client.query_opt(
        (
          #|SELECT id, name_key, display_name, kind AS kind
          #|FROM team
          #|WHERE name_key = ?
        ),
        params=[name_key],
      )
      is Some(row) {
      Some({
        id: row.get_name("id"),
        name_key: row.get_name("name_key"),
        display_name: row.get_name("display_name"),
        kind: row.get_name("kind"),
        role: None,
      })
    } else {
      None
    }
  })
}

///|
const TEAM_ROLE_QUERY : String = "SELECT role FROM team_member WHERE team_id = ? AND user_id = ?"

///|
pub async fn team_role(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
) -> String? {
  pool.with_client(client => {
    client
    .query_opt(TEAM_ROLE_QUERY, params=[team_id, actor.id])
    .map(row => row.get_name("role"))
  })
}

///|
pub async fn can_manage_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
) -> Bool {
  actor.is_site_admin ||
  team_role(pool, actor, team_id) is Some("owner" | "admin")
}

///|
pub async fn can_manage_team_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  team_id : Int64,
) -> Bool {
  actor.is_site_admin ||
  tx
  .query_opt(TEAM_ROLE_QUERY, params=[team_id, actor.id])
  .map(row => row.get_name("role"))
  is Some("owner" | "admin")
}

///|
pub async fn list_team_members(
  pool : @database.Database,
  team : TeamSummary,
) -> Array[TeamMemberSummary] {
  pool.with_client(client => {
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
      params=[team.id],
    )
    .map(row => {
      name_key: row.get_name("name_key"),
      display_name: row.get_name("display_name"),
      email: row.get_name("email"),
      role: row.get_name("role"),
    })
  })
}

///|
pub async fn list_invitations(
  pool : @database.Database,
  team : TeamSummary,
) -> Array[InvitationSummary] {
  pool.with_client(client => {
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
      params=[team.id],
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
  })
}

///|
pub async fn invite_team_member(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  recipient : String,
  role : String,
) -> Int64 {
  guard can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="team admin required")
  }
  let recipient = recipient.trim().to_owned()
  let by_email = recipient.contains("@")
  let recipient = if by_email {
    @domain.normalize_email(recipient)
  } else {
    recipient
  }
  let valid_recipient = if by_email {
    @domain.valid_email(recipient)
  } else {
    @domain.valid_name_key(recipient)
  }
  guard valid_recipient else {
    raise @domain.BadRequest(
      message="Enter an email address or an existing username.",
    )
  }
  guard @domain.valid_team_invite_role(role) else {
    raise @domain.BadRequest(message="invalid role")
  }
  pool.with_client(client => {
    client.with_transaction(
      tx => {
        let column = if by_email { "email" } else { "name_key" }
        guard tx.query_opt(
            (
              $|SELECT id, name_key, email FROM "user" WHERE \{column} = ? AND status = 'active'
            ),
            params=[recipient],
          )
          is Some(user) else {
          raise @domain.BadRequest(
            message="No active account matches this email address or username.",
          )
        }
        let user_id : Int64 = user.get_name("id")
        let name_key : String = user.get_name("name_key")
        guard tx.query_opt(
            "SELECT 1 FROM team_member WHERE team_id = ? AND user_id = ?",
            params=[team.id, user_id],
          )
          is None else {
          raise @domain.BadRequest(
            message="This user is already a member of the team.",
          )
        }
        ignore(
          tx.execute(
            (
              #|UPDATE invitation SET status = 'expired'
              #|WHERE status = 'sent' AND expires_at <= datetime('now')
              #|  AND team_id = ? AND invited_user_id = ?
            ),
            params=[team.id, user_id],
          ),
        )
        // Username invitations leave the account's email out of the team history.
        let submitted_email = if by_email { recipient } else { "-" }
        let params : Array[&@database.DbParam] = [
          submitted_email as &@database.DbParam,
          name_key as &@database.DbParam,
          team.id as &@database.DbParam,
          role as &@database.DbParam,
          actor.id as &@database.DbParam,
          user_id as &@database.DbParam,
        ]
        let invitation_row = tx.query_opt(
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
            #|  false,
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
        guard invitation_row is Some(invitation_row) else {
          raise @domain.BadRequest(
            message="This user already has a pending invitation to the team.",
          )
        }
        let invitation_id : Int64 = invitation_row.get_name("id")
        guard (user.get_name("email") : String?) is Some(email) &&
          @domain.valid_email(email) else {
          return invitation_id
        }
        let body =
          $|You have been invited to join \{team.display_name} (\{team.name_key}) on MoonHub as \{role}.
          $|
          $|Sign in with your existing account and open Teams to accept the invitation.
        let subject = "You have been invited to \{team.display_name} on moonhub"
        let email_params : Array[&@database.DbParam] = [
          invitation_id as &@database.DbParam,
          email as &@database.DbParam,
          subject as &@database.DbParam,
          body as &@database.DbParam,
        ]
        let _ = tx.execute(
          (
            #|INSERT INTO email_outbox (
            #|  invitation_id,
            #|  to_email,
            #|  subject,
            #|  body,
            #|  template
            #|)
            #|VALUES (
            #|  ?,
            #|  ?,
            #|  ?,
            #|  ?,
            #|  'team_invitation'
            #|)
          ),
          params=email_params,
        )
        invitation_id
      },
      immediate=true,
    )
  })
}

///|
pub async fn revoke_invitation(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
  invitation_id : Int64,
) -> Bool {
  let row = pool.with_client(client => {
    client.query_opt(
      (
        #|SELECT team_id
        #|FROM invitation
        #|WHERE id = ?
        #|  AND team_id = ?
        #|  AND kind = 'team_member'
      ),
      params=[invitation_id, team_id],
    )
  })
  let team_id : Int64 = if row is Some(row) {
    row.get_name("team_id")
  } else {
    raise @domain.NotFound(message="invitation not found")
  }
  guard can_manage_team(pool, actor, team_id) else {
    raise @domain.Forbidden(message="team admin required")
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let changed = tx.execute(
          (
            #|UPDATE invitation
            #|SET status = 'revoked',
            #|    revoked_at = datetime('now')
            #|WHERE id = ?
            #|  AND status = 'sent'
          ),
          params=[invitation_id],
        ) ==
        1
      if changed {
        let _ = tx.execute(
          (
            #|UPDATE invitation_session
            #|SET revoked_at = datetime('now')
            #|WHERE invitation_id = ?
            #|  AND revoked_at IS NULL
          ),
          params=[invitation_id],
        )
      }
      changed
    })
  })
}

///|
pub async fn resend_invitation_email(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
  invitation_id : Int64,
) -> Bool {
  guard can_manage_team(pool, actor, team_id) else {
    raise @domain.Forbidden(message="team admin required")
  }
  pool.with_client(client => {
    let changed = client.execute(
      (
        #|UPDATE email_outbox
        #|SET status = 'pending',
        #|    attempt_count = 0,
        #|    next_attempt_at = datetime('now'),
        #|    locked_at = NULL,
        #|    locked_by = NULL,
        #|    last_error = NULL,
        #|    provider_message_id = NULL,
        #|    sent_at = NULL
        #|WHERE id = (
        #|  SELECT email_outbox.id
        #|  FROM email_outbox
        #|  JOIN invitation ON invitation.id = email_outbox.invitation_id
        #|  WHERE invitation.id = ?
        #|    AND invitation.team_id = ?
        #|    AND invitation.kind = 'team_member'
        #|    AND invitation.status = 'sent'
        #|    AND invitation.expires_at > datetime('now')
        #|    AND email_outbox.status IN ('pending', 'failed')
        #|    AND email_outbox.last_error IS NOT NULL
        #|    AND email_outbox.locked_at IS NULL
        #|  ORDER BY email_outbox.id DESC
        #|  LIMIT 1
        #|)
      ),
      params=[invitation_id, team_id],
    )
    guard changed == 1 else {
      raise @domain.NotFound(message="failed invitation email not found")
    }
    true
  })
}

///|
pub async fn create_session_token(
  tx : @database.DbTransaction,
  user_id : Int64,
) -> String raise @moondb.DbError {
  let token = random_hex(32)
  let _ = tx.execute(
    (
      #|INSERT INTO session (user_id, token_hash, expires_at, last_seen_at)
      #|VALUES (?, ?, datetime('now', '+30 days'), datetime('now'))
    ),
    params=[user_id, hash_token(token)],
  )
  token
}

///|
pub async fn create_invitation_session_token(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> String raise @moondb.DbError {
  let token = random_hex(32)
  let _ = tx.execute(
    (
      #|INSERT INTO invitation_session (invitation_id, token_hash, expires_at)
      #|VALUES (?, ?, datetime('now', '+2 hours'))
    ),
    params=[invitation_id, hash_token(token)],
  )
  token
}

///|
pub async fn active_user_by_name(
  pool : @database.Database,
  name : String,
) -> @domain.CurrentUser {
  pool.with_client(client => {
    let row = client.query_opt(
      (
        #|SELECT id, name_key, display_name, is_site_admin
        #|FROM "user" WHERE name_key = ? AND status = 'active'
      ),
      params=[name],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(
        message="active user not found; accept the invitation first",
      )
    }
    {
      id: row.get_name("id"),
      name_key: row.get_name("name_key"),
      display_name: row.get_name("display_name"),
      is_site_admin: row.get_name("is_site_admin"),
      time_zone: None,
    }
  })
}
