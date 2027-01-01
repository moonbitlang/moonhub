///|
#derive(ToJson, Eq, Debug)
pub(all) struct RepositoryCollaborator {
  username : String
  display_name : String
  role : String
  created_at : String
}

///|
fn valid_collaborator_role(role : String) -> Bool {
  role == "read" || role == "write" || role == "maintain"
}

///|
fn can_manage_collaborators(access : @repo_db.Access) -> Bool {
  access.is_site_admin ||
  access.role is Some("owner" | "admin") ||
  access.collaborator_role == Some("maintain")
}

///|
fn can_see_repository_row(access : @repo_db.Access) -> Bool {
  access.is_site_admin ||
  access.role is Some("owner" | "admin" | "member") ||
  access.collaborator_role is Some("read" | "write" | "maintain") ||
  access.visibility == "public"
}

///|
pub async fn require_collaborator_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> RepositoryScope {
  guard @repo_db.access(pool, actor.id, repo.owner, repo.name) is Some(access) &&
    can_see_repository_row(access) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  guard can_manage_collaborators(access) else {
    raise @domain.Forbidden(
      message="only team admins or repository maintainers can manage collaborators",
    )
  }
  { id: access.id, team_id: access.team_id, repo, }
}

///|
pub async fn list_repository_collaborators(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[RepositoryCollaborator] {
  guard @repo_db.access(pool, actor.id, repo.owner, repo.name) is Some(access) &&
    can_see_repository_row(access) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  guard can_manage_collaborators(access) else {
    raise @domain.Forbidden(
      message="only team admins or repository maintainers can view collaborators",
    )
  }
  @repo_db.list_collaborators(pool, access.id).map(row => {
    username: row.username,
    display_name: row.display_name,
    role: row.role,
    created_at: row.created_at,
  })
}

///|
pub async fn upsert_repository_collaborator(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  username : String,
  role : String,
) -> RepositoryCollaborator {
  let target_name = username.trim().to_lower().to_owned()
  let role = role.trim().to_lower().to_owned()
  guard valid_collaborator_role(role) else {
    raise @domain.BadRequest(
      message="collaborator role must be read, write, or maintain",
    )
  }
  guard !target_name.is_empty() && target_name.length() <= 64 else {
    raise @domain.BadRequest(message="invalid collaborator username")
  }
  pool.with_transaction(tx => {
    guard @repo_db.access_tx(tx, actor.id, repo.owner, repo.name)
      is Some(access) &&
      can_see_repository_row(access) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
    guard can_manage_collaborators(access) else {
      raise @domain.Forbidden(
        message="only team admins or repository maintainers can manage collaborators",
      )
    }
    guard @repo_db.find_active_collaborator_target(tx, target_name)
      is Some((target_id, name_key, display_name)) else {
      raise @domain.NotFound(message="user not found")
    }
    let created_at = @repo_db.upsert_collaborator(
      tx,
      access.id,
      target_id,
      role,
      actor.id,
    )
    @repo_db.record_audit(
      tx,
      access.id,
      actor.id,
      "collaborator_saved",
      "\{name_key}:\{role}",
    )
    { username: name_key, display_name, role, created_at, }
  })
}

///|
pub async fn remove_repository_collaborator(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  username : String,
) -> Unit {
  let target_name = username.trim().to_lower().to_owned()
  guard !target_name.is_empty() && target_name.length() <= 64 else {
    raise @domain.BadRequest(message="invalid collaborator username")
  }
  pool.with_transaction(tx => {
    guard @repo_db.access_tx(tx, actor.id, repo.owner, repo.name)
      is Some(access) &&
      can_see_repository_row(access) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
    guard can_manage_collaborators(access) else {
      raise @domain.Forbidden(
        message="only team admins or repository maintainers can manage collaborators",
      )
    }
    guard @repo_db.find_active_collaborator_target(tx, target_name)
      is Some((target_id, name_key, _)) else {
      raise @domain.NotFound(message="user not found")
    }
    guard @repo_db.delete_collaborator(tx, access.id, target_id) == 1 else {
      raise @domain.NotFound(message="collaborator not found")
    }
    @repo_db.record_audit(
      tx,
      access.id,
      actor.id,
      "collaborator_removed",
      name_key,
    )
  })
}
