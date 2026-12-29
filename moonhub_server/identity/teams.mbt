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
  action : async (@database.DbTransaction) -> Unit,
) -> Unit {
  guard team.kind == "org" else {
    raise @domain.BadRequest(
      message="personal namespace membership cannot be changed",
    )
  }
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    action(tx)
  })
}

///|
async fn require_member_manager_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  team_id : Int64,
) -> Bool {
  let actor_role = @queries.team_role_tx(tx, team_id, actor.id)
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
  with_org_lock(pool, team, tx => {
    let can_manage_owners = require_member_manager_tx(tx, actor, team.id)
    guard new_role == "owner" || new_role == "admin" || new_role == "member" else {
      raise @domain.BadRequest(message="invalid role")
    }
    guard @queries.team_role_tx(tx, team.id, target_user_id)
      is Some(current_role) else {
      raise @domain.NotFound(message="team member not found")
    }
    if !can_manage_owners && (current_role == "owner" || new_role == "owner") {
      raise @domain.Forbidden(message="team owner required")
    }
    if current_role == new_role {
      return
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, team.id) > 1L else {
        raise @domain.BadRequest(
          message="An organization must keep at least one owner.",
        )
      }
    }
    guard @queries.update_team_member_role(
        tx,
        team.id,
        target_user_id,
        new_role,
      ) ==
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
  with_org_lock(pool, team, tx => {
    let can_manage_owners = require_member_manager_tx(tx, actor, team.id)
    guard @queries.team_role_tx(tx, team.id, target_user_id)
      is Some(current_role) else {
      raise @domain.NotFound(message="team member not found")
    }
    if !can_manage_owners && current_role == "owner" {
      raise @domain.Forbidden(message="team owner required")
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, team.id) > 1L else {
        raise @domain.BadRequest(
          message="An organization must keep at least one owner.",
        )
      }
    }
    guard @queries.delete_team_member(tx, team.id, target_user_id) == 1 else {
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
  with_org_lock(pool, team, tx => {
    guard @queries.team_role_tx(tx, team.id, actor.id) is Some(current_role) else {
      raise @domain.Forbidden(message="team membership required")
    }
    if current_role == "owner" {
      guard @queries.count_team_owners_tx(tx, team.id) > 1L else {
        raise @domain.BadRequest(
          message="You are the last owner of this organization. Promote another member to owner before leaving.",
        )
      }
    }
    guard @queries.delete_team_member(tx, team.id, actor.id) == 1 else {
      raise @domain.Forbidden(message="team membership required")
    }
  })
}
