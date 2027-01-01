///|
/// Accepts any member of the namespace, or a site administrator.
pub async fn require_team_member_access(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
) -> Unit {
  if actor.is_site_admin {
    ()
  } else {
    guard team_role(pool, actor, team.id) is Some(_) else {
      raise @domain.Forbidden(message="team access required")
    }
  }
}

///|
async fn with_org_lock(
  pool : @database.Database,
  team : TeamSummary,
  action : async (@database.DbTransaction, Int64) -> Unit,
) -> Unit {
  guard team.kind == "org" && team.organization_id is Some(org_id) else {
    raise @domain.BadRequest(
      message="personal namespace membership cannot be changed",
    )
  }
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    action(tx, org_id)
  })
}

///|
async fn require_member_manager_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  org_id : Int64,
) -> Bool {
  let actor_role = @queries.org_role_tx(tx, org_id, actor.id)
  let can_manage_owners = actor.is_site_admin || actor_role == Some("owner")
  guard can_manage_owners || actor_role == Some("admin") else {
    raise @domain.Forbidden(message="team admin required")
  }
  can_manage_owners
}

///|
/// Updates an organization member's role inside a namespace-locked transaction,
/// enforcing owner/admin boundaries and last-owner protection.
pub async fn update_team_member_role(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  target_user_id : @domain.UserId,
  new_role : String,
) -> Unit {
  with_org_lock(pool, team, (tx, org_id) => {
    let can_manage_owners = require_member_manager_tx(tx, actor, org_id)
    guard new_role == "owner" || new_role == "admin" || new_role == "member" else {
      raise @domain.BadRequest(message="invalid role")
    }
    guard @queries.org_role_tx(tx, org_id, target_user_id) is Some(current_role) else {
      raise @domain.NotFound(message="team member not found")
    }
    if !can_manage_owners && (current_role == "owner" || new_role == "owner") {
      raise @domain.Forbidden(message="team owner required")
    }
    if current_role == new_role {
      return
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, org_id) > 1L else {
        raise @domain.BadRequest(
          message="An organization must keep at least one owner.",
        )
      }
    }
    guard @queries.update_team_member_role(tx, org_id, target_user_id, new_role) ==
      1 else {
      raise @domain.NotFound(message="team member not found")
    }
  })
}

///|
/// Removes a member from an organization inside a namespace-locked transaction,
/// enforcing owner/admin boundaries and last-owner protection.
pub async fn remove_team_member(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  target_user_id : @domain.UserId,
) -> Unit {
  with_org_lock(pool, team, (tx, org_id) => {
    let can_manage_owners = require_member_manager_tx(tx, actor, org_id)
    guard @queries.org_role_tx(tx, org_id, target_user_id) is Some(current_role) else {
      raise @domain.NotFound(message="team member not found")
    }
    if !can_manage_owners && current_role == "owner" {
      raise @domain.Forbidden(message="team owner required")
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, org_id) > 1L else {
        raise @domain.BadRequest(
          message="An organization must keep at least one owner.",
        )
      }
    }
    guard @queries.delete_team_member(tx, org_id, target_user_id) == 1 else {
      raise @domain.NotFound(message="team member not found")
    }
  })
}

///|
/// Allows any organization member to leave unless they are its last owner.
pub async fn leave_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
) -> Unit {
  with_org_lock(pool, team, (tx, org_id) => {
    guard @queries.org_role_tx(tx, org_id, actor.id) is Some(current_role) else {
      raise @domain.Forbidden(message="team membership required")
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, org_id) > 1L else {
        raise @domain.BadRequest(
          message="You are the last owner of this organization. Promote another member to owner before leaving.",
        )
      }
    }
    guard @queries.delete_team_member(tx, org_id, actor.id) == 1 else {
      raise @domain.Forbidden(message="team membership required")
    }
  })
}

///|
/// Updates an organization's display name and default repository permission
/// inside a namespace-locked transaction.
/// Requires org owner, org admin, or site administrator access.
pub async fn update_org_settings(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  display_name : String,
  default_repo_permission : String,
) -> TeamSummary {
  let trimmed = display_name.trim().to_owned()
  guard !trimmed.is_empty() && trimmed.length() <= 100 else {
    raise @domain.BadRequest(
      message="Display name must be between 1 and 100 characters.",
    )
  }
  let perm = default_repo_permission.trim().to_lower().to_owned()
  guard perm == "none" || perm == "read" || perm == "write" else {
    raise @domain.BadRequest(
      message="Default repository permission must be none, read, or write.",
    )
  }
  with_org_lock(pool, team, (tx, org_id) => {
    ignore(require_member_manager_tx(tx, actor, org_id))
    guard @queries.update_org_settings(tx, org_id, trimmed, perm) == 1 else {
      raise @domain.NotFound(message="organization not found")
    }
  })
  { ..team, display_name: trimmed, default_repo_permission: perm, }
}

///|
/// Updates an organization's display name inside a namespace-locked transaction.
/// Requires org owner, org admin, or site administrator access.
pub async fn update_team_display_name(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  display_name : String,
) -> TeamSummary {
  update_org_settings(
    pool,
    actor,
    team,
    display_name,
    team.default_repo_permission,
  )
}

///|
/// Deletes an empty organization (zero repositories and zero pending incoming
/// transfers) inside a namespace-locked transaction. Requires org owner or
/// site administrator access plus exact handle confirmation.
pub async fn delete_empty_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : TeamSummary,
  confirmation : String,
) -> Unit {
  guard confirmation.trim().to_owned() == team.name_key else {
    raise @domain.BadRequest(
      message="Type the exact organization handle to confirm deletion.",
    )
  }
  with_org_lock(pool, team, (tx, org_id) => {
    let actor_role = @queries.org_role_tx(tx, org_id, actor.id)
    guard actor.is_site_admin || actor_role == Some("owner") else {
      raise @domain.Forbidden(message="team owner required")
    }
    guard @queries.count_team_repositories_tx(tx, org_id) == 0L &&
      @queries.count_team_pending_transfers_tx(tx, org_id) == 0L else {
      raise @domain.BadRequest(
        message="Delete or transfer all repositories before deleting this organization.",
      )
    }
    let invitation_ids = @queries.team_invitation_ids_tx(tx, org_id)
    @outbox.invalidate_invitations(tx, invitation_ids)
    @queries.delete_team_org_resources_tx(tx, org_id)
    guard @queries.delete_org_team_tx(tx, org_id) == 1 else {
      raise @domain.NotFound(message="organization not found")
    }
  })
}
