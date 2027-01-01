///|
pub fn valid_team_slug(slug : String) -> Bool {
  let len = slug.length()
  if len == 0 || len > 40 {
    return false
  }
  for i = 0; i < len; i = i + 1 {
    let ch = slug[i]
    let is_lower = ch >= 'a' && ch <= 'z'
    let is_digit = ch >= '0' && ch <= '9'
    let is_hyphen = ch == '-'
    if !(is_lower || is_digit || is_hyphen) {
      return false
    }
    if is_hyphen && (i == 0 || i == len - 1) {
      return false
    }
  }
  true
}

///|
fn require_org_id(team : TeamSummary) -> Int64 raise {
  guard team.kind == "org" && team.organization_id is Some(org_id) else {
    raise @domain.BadRequest(message="organization required")
  }
  org_id
}

///|
pub async fn list_org_teams(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
) -> Array[OrgTeamSummary] {
  let org_id = require_org_id(org)
  require_team_member_access(pool, actor, org)
  @queries.list_org_teams(pool, org_id)
}

///|
pub async fn get_org_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
) -> OrgTeamSummary {
  let org_id = require_org_id(org)
  require_team_member_access(pool, actor, org)
  let normalized = slug.trim().to_lower().to_owned()
  guard @queries.find_org_team(pool, org_id, normalized) is Some(found) else {
    raise @domain.NotFound(message="team not found")
  }
  found
}

///|
pub async fn create_org_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  display_name : String,
  description~ : String = "",
) -> OrgTeamSummary {
  let org_id = require_org_id(org)
  let normalized_slug = slug.trim().to_lower().to_owned()
  guard valid_team_slug(normalized_slug) else {
    raise @domain.BadRequest(
      message="Team slug must be 1-40 lowercase letters, numbers, or internal hyphens.",
    )
  }
  let trimmed_name = display_name.trim().to_owned()
  guard !trimmed_name.is_empty() && trimmed_name.length() <= 100 else {
    raise @domain.BadRequest(
      message="Team display name must be between 1 and 100 characters.",
    )
  }
  let trimmed_desc = description.trim().to_owned()
  guard trimmed_desc.length() <= 500 else {
    raise @domain.BadRequest(
      message="Team description must be at most 500 characters.",
    )
  }
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    ignore(require_member_manager_tx(tx, actor, org_id))
    let count : Int64 = @queries.org_team_count_tx(tx, org_id)
    guard count < 256L else {
      raise @domain.BadRequest(
        message="Each organization supports at most 256 teams.",
      )
    }
    guard @queries.insert_org_team(
        tx, org_id, normalized_slug, trimmed_name, trimmed_desc,
      )
      is Some(created) else {
      raise @domain.StaleVersion(
        message="A team with that slug already exists in this organization.",
      )
    }
    created
  })
}

///|
pub async fn update_org_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  new_slug~ : String? = None,
  display_name~ : String? = None,
  description~ : String? = None,
) -> OrgTeamSummary {
  let org_id = require_org_id(org)
  let current_slug = slug.trim().to_lower().to_owned()
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    ignore(require_member_manager_tx(tx, actor, org_id))
    guard @queries.find_org_team_tx(tx, org_id, current_slug) is Some(existing) else {
      raise @domain.NotFound(message="team not found")
    }
    let next_slug = match new_slug {
      Some(value) => value.trim().to_lower().to_owned()
      None => existing.slug
    }
    guard valid_team_slug(next_slug) else {
      raise @domain.BadRequest(
        message="Team slug must be 1-40 lowercase letters, numbers, or internal hyphens.",
      )
    }
    let next_name = match display_name {
      Some(value) => value.trim().to_owned()
      None => existing.display_name
    }
    guard !next_name.is_empty() && next_name.length() <= 100 else {
      raise @domain.BadRequest(
        message="Team display name must be between 1 and 100 characters.",
      )
    }
    let next_desc = match description {
      Some(value) => value.trim().to_owned()
      None => existing.description
    }
    guard next_desc.length() <= 500 else {
      raise @domain.BadRequest(
        message="Team description must be at most 500 characters.",
      )
    }
    if next_slug != existing.slug &&
      @queries.org_team_slug_taken_tx(tx, org_id, next_slug, existing.id) {
      raise @domain.StaleVersion(
        message="A team with that slug already exists in this organization.",
      )
    }
    guard @queries.update_org_team(
        tx,
        existing.id,
        org_id,
        next_slug,
        next_name,
        next_desc,
      )
      is Some(updated) else {
      raise @domain.NotFound(message="team not found")
    }
    updated
  })
}

///|
pub async fn delete_org_team(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
) -> Unit {
  let org_id = require_org_id(org)
  let normalized = slug.trim().to_lower().to_owned()
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    ignore(require_member_manager_tx(tx, actor, org_id))
    guard @queries.find_org_team_tx(tx, org_id, normalized) is Some(existing) else {
      raise @domain.NotFound(message="team not found")
    }
    guard @queries.delete_org_team(tx, existing.id, org_id) == 1 else {
      raise @domain.NotFound(message="team not found")
    }
  })
}

///|
pub async fn can_manage_org_team_members(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  team_id : Int64,
) -> Bool {
  if actor.is_site_admin {
    return true
  }
  guard org.kind == "org" && org.organization_id is Some(org_id) else {
    return false
  }
  if can_manage_team(pool, actor, org.id) {
    return true
  }
  @queries.org_team_member_role(pool, team_id, org_id, actor.id) ==
  Some("maintainer")
}

///|
async fn require_org_team_member_manager_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  org_id : Int64,
  team_id : Int64,
) -> Unit {
  if actor.is_site_admin {
    return
  }
  let org_role = @queries.org_role_tx(tx, org_id, actor.id)
  if org_role is Some("owner" | "admin") {
    return
  }
  let team_role = @queries.org_team_member_role_tx(
    tx,
    team_id,
    org_id,
    actor.id,
  )
  guard team_role == Some("maintainer") else {
    raise @domain.Forbidden(
      message="organization admin or team maintainer required",
    )
  }
}

///|
pub async fn list_org_team_members(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
) -> Array[OrgTeamMember] {
  let team = get_org_team(pool, actor, org, slug)
  @queries.list_org_team_members(pool, team.id, team.organization_id)
}

///|
pub async fn set_org_team_member(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  username : String,
  role : String,
) -> OrgTeamMember {
  let org_id = require_org_id(org)
  let normalized_slug = slug.trim().to_lower().to_owned()
  let normalized_role = role.trim().to_lower().to_owned()
  guard normalized_role == "member" || normalized_role == "maintainer" else {
    raise @domain.BadRequest(
      message="Team member role must be member or maintainer.",
    )
  }
  let target = active_user_by_name(pool, username.trim().to_lower().to_owned())
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    guard @queries.find_org_team_tx(tx, org_id, normalized_slug) is Some(team) else {
      raise @domain.NotFound(message="team not found")
    }
    require_org_team_member_manager_tx(tx, actor, org_id, team.id)
    guard @queries.org_role_tx(tx, org_id, target.id) is Some(_) else {
      raise @domain.BadRequest(
        message="Only organization members can be added to a team.",
      )
    }
    let previous_role = @queries.org_team_member_role_tx(
      tx,
      team.id,
      org_id,
      target.id,
    )
    let created_at = @queries.upsert_org_team_member(
      tx,
      team.id,
      org_id,
      target.id,
      normalized_role,
    )
    if previous_role != Some(normalized_role) {
      let action = if previous_role is None { "added" } else { "role_updated" }
      @queries.emit_org_team_membership_webhook(
        tx,
        org_id,
        org.name_key,
        team.id,
        team.slug,
        team.display_name,
        target.id,
        target.name_key,
        normalized_role,
        action,
      )
    }
    let profile = @queries.user_profile(pool, target.id)
    {
      user_id: target.id,
      name_key: target.name_key,
      display_name: target.display_name,
      email: profile.bind(p => p.email),
      role: normalized_role,
      created_at,
    }
  })
}

///|
pub async fn remove_org_team_member(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  username : String,
) -> Unit {
  let org_id = require_org_id(org)
  let normalized_slug = slug.trim().to_lower().to_owned()
  let target = active_user_by_name(pool, username.trim().to_lower().to_owned())
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    guard @queries.find_org_team_tx(tx, org_id, normalized_slug) is Some(team) else {
      raise @domain.NotFound(message="team not found")
    }
    require_org_team_member_manager_tx(tx, actor, org_id, team.id)
    let previous_role = @queries.org_team_member_role_tx(
      tx,
      team.id,
      org_id,
      target.id,
    )
    guard @queries.delete_org_team_member(tx, team.id, org_id, target.id) == 1 else {
      raise @domain.NotFound(message="team member not found")
    }
    @queries.emit_org_team_membership_webhook(
      tx,
      org_id,
      org.name_key,
      team.id,
      team.slug,
      team.display_name,
      target.id,
      target.name_key,
      previous_role.unwrap_or("member"),
      "removed",
    )
  })
}

///|
pub async fn list_org_team_repositories(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
) -> Array[OrgTeamRepository] {
  let team = get_org_team(pool, actor, org, slug)
  @queries.list_org_team_repositories(pool, team.id, team.organization_id)
}

///|
pub async fn list_repository_org_teams(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RepositoryOrgTeamGrant] {
  @queries.list_repository_org_teams(pool, repository_id)
}

///|
pub async fn set_org_team_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  repo_name : String,
  role : String,
) -> OrgTeamRepository {
  let org_id = require_org_id(org)
  let normalized_slug = slug.trim().to_lower().to_owned()
  let normalized_repo = repo_name.trim().to_owned()
  let normalized_role = role.trim().to_lower().to_owned()
  guard normalized_role == "read" ||
    normalized_role == "write" ||
    normalized_role == "maintain" else {
    raise @domain.BadRequest(
      message="Team repository permission must be read, write, or maintain.",
    )
  }
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    // RFC 0009 §4.3: binding repositories or elevating repository permissions
    // requires organization owner/admin or site admin (never team maintainer).
    ignore(require_member_manager_tx(tx, actor, org_id))
    guard @queries.find_org_team_tx(tx, org_id, normalized_slug) is Some(team) else {
      raise @domain.NotFound(message="team not found")
    }
    guard @queries.find_org_repository_tx(tx, org_id, normalized_repo)
      is Some(repo) else {
      raise @domain.NotFound(
        message="repository not found in this organization",
      )
    }
    let created_at = @queries.upsert_org_team_repository(
      tx,
      team.id,
      org_id,
      repo.id,
      normalized_role,
    )
    {
      repository_id: repo.id,
      name: repo.name,
      visibility: repo.visibility,
      role: normalized_role,
      created_at,
    }
  })
}

///|
pub async fn remove_org_team_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  org : TeamSummary,
  slug : String,
  repo_name : String,
) -> Unit {
  let org_id = require_org_id(org)
  let normalized_slug = slug.trim().to_lower().to_owned()
  let normalized_repo = repo_name.trim().to_owned()
  pool.with_transaction(tx => {
    tx.lock(Namespace(org.name_key))
    ignore(require_member_manager_tx(tx, actor, org_id))
    guard @queries.find_org_team_tx(tx, org_id, normalized_slug) is Some(team) else {
      raise @domain.NotFound(message="team not found")
    }
    guard @queries.find_org_repository_tx(tx, org_id, normalized_repo)
      is Some(repo) else {
      raise @domain.NotFound(
        message="repository not found in this organization",
      )
    }
    guard @queries.delete_org_team_repository(tx, team.id, org_id, repo.id) == 1 else {
      raise @domain.NotFound(message="repository is not assigned to this team")
    }
  })
}
