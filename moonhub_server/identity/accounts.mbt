///|
pub async fn ensure_root_invitation(
  pool : @database.Database,
  root : RootUserConfig,
) -> Unit {
  guard @domain.valid_name_key(root.name_key) else {
    raise @domain.BadRequest(message="invalid or reserved root username")
  }
  if @queries.has_site_admin(pool) {
    return
  }

  let password_hash = hash_password_async(root.initial_password)
  let _ = @queries.insert_root_invitation(pool, root.name_key, password_hash)
}

///|
pub async fn authenticate_user(
  pool : @database.Database,
  identifier : String,
  password : String,
) -> LoginResult? {
  // Usernames cannot contain '@'; the lookup column is never user-supplied SQL.
  let by_email = identifier.contains("@")
  let identifier = if by_email {
    @domain.normalize_email(identifier)
  } else {
    identifier.trim().to_owned()
  }

  guard !identifier.is_empty() else { return None }
  guard @queries.lookup_login(pool, identifier, by_email) is Some(row) else {
    return None
  }
  let invitation : Bool = row.invitation
  let status : String = row.status
  guard invitation || status == "active" else { return None }
  let password_hash : String = row.password_hash
  guard verify_password_async(password, password_hash) else { return None }
  let id : Int64 = row.id
  pool.with_transaction(tx => {
    // The winning account or invitation may change during bcrypt verification.
    guard @queries.recheck_login(tx, identifier, by_email) is Some(current) &&
      (current.id : Int64) == id &&
      (current.invitation : Bool) == invitation &&
      (current.status : String) == status &&
      (current.password_hash : String) == password_hash else {
      return None
    }
    if invitation {
      let token = create_invitation_session_token(tx, id)
      Some({ token, invitation: Some({ id, }), })
    } else {
      let token = create_session_token(tx, @domain.UserId::new(id))
      Some({ token, invitation: None, })
    }
  })
}

///|
pub async fn lookup_session_user(
  pool : @database.Database,
  token : String,
) -> @domain.CurrentUser? {
  @queries.session_user(pool, hash_token(token))
}

///|
pub async fn lookup_invitation_session(
  pool : @database.Database,
  token : String,
) -> InvitationSession? {
  let token_hash = hash_token(token)
  if @queries.invitation_session(pool, token_hash) is Some(row) {
    Some(row)
  } else {
    None
  }
}

///|
pub async fn revoke_session(pool : @database.Database, token : String) -> Unit {
  let _ = @queries.revoke_session(pool, hash_token(token))

  let _ = @queries.revoke_invitation_session(pool, hash_token(token))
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
  let existing = @queries.personal_namespace_exists(tx, user.name_key)

  if !existing {
    let inserted = @queries.insert_personal_namespace(
      tx,
      user.name_key,
      user.id,
    )

    guard inserted else { return }
  }
  let _ = @queries.ensure_namespace_owner(tx, user.name_key, user.id)
}

///|
pub async fn accept_invitation(
  pool : @database.Database,
  invitation_session : InvitationSession,
  new_password : String,
  registration_code~ : String = "",
) -> LoginResult? {
  // Perform bcrypt hashing outside the write transaction so database locks are
  // never held during CPU-intensive password work.
  let password_hash = hash_password_async(new_password)
  pool.with_transaction(tx => {
    if @queries.find_invitation(tx, invitation_session.id) is Some(row) {
      let kind : String = row.kind
      let email : String = row.email
      let name_key : String = row.name_key
      guard @domain.valid_name_key(name_key) else {
        raise @domain.BadRequest(
          message="invalid or reserved invitation username",
        )
      }
      let display_name : String = row.display_name
      let is_site_admin : Bool = row.is_site_admin
      let team_id : Int64? = row.team_id
      let team_role : String? = row.team_role
      let code_id = if kind == "root" {
        None
      } else {
        Some(available_registration_code_id(tx, registration_code))
      }

      let user_row = @queries.insert_invited_user(
        tx, name_key, display_name, email, password_hash, is_site_admin,
      )
      guard user_row is Some(user_row) else { return None }
      let user = user_row

      // Every activated account owns a personal namespace, which is the only
      // namespace it may create repositories in without an administrator.
      ensure_personal_namespace(tx, user)
      if code_id is Some(id) {
        redeem_registration_code(tx, id, user.id)
      }
      if kind != "root" {
        let _ = @queries.upsert_member(
          tx,
          team_id.unwrap(),
          user.id,
          team_role.unwrap(),
        )
      }
      guard @queries.accept_invitation(tx, user.id, invitation_session.id) == 1 else {
        raise @domain.BadRequest(message="Invitation expired.")
      }

      @outbox.invalidate_invitations(tx, [invitation_session.id])
      let _ = @queries.end_invitation_sessions(tx, invitation_session.id)

      let token = create_session_token(tx, user.id)
      let _ = user
      Some({ token, invitation: None, })
    } else {
      None
    }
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
  let display_name = display_name.trim().to_owned()
  guard !display_name.is_empty() && display_name.length() <= 100 else {
    raise @domain.BadRequest(
      message="team display name must be 1-100 characters",
    )
  }
  pool.with_transaction(tx => {
    let reserved = @queries.namespace_reserved(tx, name_key)

    guard !reserved else { return false }
    if @queries.insert_team(tx, name_key, display_name) is Some(team_row) {
      let team_id = team_row

      let _ = @queries.insert_team_owner(tx, team_id, actor.id)
      true
    } else {
      false
    }
  })
}

///|
pub async fn list_teams(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[TeamSummary] {
  let rows = if actor.is_site_admin {
    @queries.all_teams(pool, actor.id)
  } else {
    @queries.member_teams(pool, actor.id)
  }
  rows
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
  if @queries.find_team(pool, name_key) is Some(row) {
    Some(row)
  } else {
    None
  }
}

///|
pub async fn team_role(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
) -> String? {
  @queries.team_role(pool, team_id, actor.id)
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
  @queries.team_role_tx(tx, team_id, actor.id) is Some("owner" | "admin")
}

///|
pub async fn list_team_members(
  pool : @database.Database,
  team : TeamSummary,
) -> Array[TeamMemberSummary] {
  match team.organization_id {
    Some(org_id) => @queries.team_members(pool, org_id)
    None => []
  }
}

///|
pub async fn count_team_members(
  pool : @database.Database,
  team : TeamSummary,
) -> Int64 {
  match team.organization_id {
    Some(org_id) => @queries.count_team_members(pool, org_id)
    None => 0L
  }
}

///|
pub async fn list_invitations(
  pool : @database.Database,
  team : TeamSummary,
) -> Array[InvitationSummary] {
  match team.organization_id {
    Some(org_id) => @queries.invitations(pool, org_id)
    None => []
  }
}

///|
pub async fn invite_team_member(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  recipient : String,
  role : String,
) -> Int64 {
  guard team.kind == "org" && team.organization_id is Some(org_id) else {
    raise @domain.BadRequest(
      message="personal namespace membership cannot be changed",
    )
  }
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
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    guard @queries.find_recipient(tx, recipient, by_email) is Some(user) else {
      raise @domain.BadRequest(
        message="No active account matches this email address or username.",
      )
    }
    let user_id : @domain.UserId = user.id
    let name_key : String = user.name_key
    guard !@queries.is_member(tx, org_id, user_id) else {
      raise @domain.BadRequest(
        message="This user is already a member of the team.",
      )
    }
    let expired = @queries.expire_invitations(tx, org_id, user_id)
    @outbox.invalidate_invitations(tx, expired)
    // Username invitations leave the account's email out of the team history.
    let submitted_email = if by_email { recipient } else { "-" }

    let invitation_row = @queries.invite_member(
      tx,
      submitted_email,
      name_key,
      org_id,
      role,
      actor.id,
      user_id,
    )

    guard invitation_row is Some(invitation_row) else {
      raise @domain.BadRequest(
        message="This user already has a pending invitation to the team.",
      )
    }
    let invitation_id = invitation_row
    guard (user.email : String?) is Some(email) && @domain.valid_email(email) else {
      return invitation_id
    }
    let body =
      $|You have been invited to join \{team.display_name} (\{team.name_key}) on MoonHub as \{role}.
      $|
      $|Sign in with your existing account and open Organizations to accept the invitation.
    let subject = "You have been invited to \{team.display_name} on moonhub"

    let _ = @outbox.enqueue_invitation(tx, invitation_id, email, subject, body)

    invitation_id
  })
}

///|
pub async fn revoke_invitation(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
  invitation_id : Int64,
) -> Bool {
  let row = @queries.invitation_team(pool, invitation_id, team_id)
  let team_id : Int64 = if row is Some(row) {
    row
  } else {
    raise @domain.NotFound(message="invitation not found")
  }
  guard can_manage_team(pool, actor, team_id) else {
    raise @domain.Forbidden(message="team admin required")
  }
  pool.with_transaction(tx => {
    let changed = @queries.revoke_invitation(tx, invitation_id) == 1
    if changed {
      @outbox.invalidate_invitations(tx, [invitation_id])
      let _ = @queries.revoke_invitation_sessions(tx, invitation_id)
    }
    changed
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
  let changed = @outbox.resend_invitation(pool, invitation_id, team_id)

  guard changed == 1 else {
    raise @domain.NotFound(message="failed invitation email not found")
  }
  true
}

///|
pub async fn create_session_token(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> String {
  let token = random_hex(32)
  let _ = @queries.insert_session(tx, user_id, hash_token(token))

  token
}

///|
pub async fn create_invitation_session_token(
  tx : @database.DbTransaction,
  invitation_id : Int64,
) -> String {
  let token = random_hex(32)
  let _ = @queries.insert_invitation_session(
    tx,
    invitation_id,
    hash_token(token),
  )

  token
}

///|
pub async fn active_user_by_name(
  pool : @database.Database,
  name : String,
) -> @domain.CurrentUser {
  let row = @queries.active_user_by_name(pool, name)

  guard row is Some(row) else {
    raise @domain.NotFound(
      message="active user not found; accept the invitation first",
    )
  }
  row
}
