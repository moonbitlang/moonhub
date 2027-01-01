///|
pub struct StatusApp {
  id : Int64
  repository_id : @domain.RepositoryId
  slug : String
  name : String
  created_at : String
  revoked_at : String?
}

///|
pub struct CreatedStatusApp {
  app : StatusApp
  token : String
}

///|
pub struct CommitStatus {
  id : Int64
  repository_id : @domain.RepositoryId
  app_id : Int64
  app_slug : String
  app_name : String
  commit_sha : String
  context : String
  state : String
  description : String
  target_url : String
  created_at : String
  updated_at : String
}

///|
pub struct MergeExternalStatusDetail {
  context : String
  app_slug : String
  app_name : String
  state : String
  description : String
  target_url : String
  candidate_sha : String
  required : Bool
  other_sources : Array[String]
}

///|
fn status_app_from_row(row : @store.StatusAppRow) -> StatusApp {
  {
    id: row.id,
    repository_id: row.repository_id,
    slug: row.slug,
    name: row.name,
    created_at: row.created_at,
    revoked_at: row.revoked_at,
  }
}

///|
fn commit_status_from_row(row : @store.CommitStatusRow) -> CommitStatus {
  {
    id: row.id,
    repository_id: row.repository_id,
    app_id: row.app_id,
    app_slug: row.app_slug,
    app_name: row.app_name,
    commit_sha: row.commit_sha,
    context: row.context,
    state: row.state,
    description: row.description,
    target_url: row.target_url,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
pub fn valid_status_app_slug(slug : String) -> Bool {
  if slug.is_empty() || slug.length() > 64 {
    return false
  }
  let mut first = true
  for ch in slug.iter() {
    let ok = if first {
      (ch >= 'a' && ch <= 'z') || ch.is_ascii_digit()
    } else {
      (ch >= 'a' && ch <= 'z') || ch.is_ascii_digit() || ch == '-' || ch == '_'
    }
    if !ok {
      return false
    }
    first = false
  }
  true
}

///|
pub fn valid_status_context(context : String) -> Bool {
  !context.trim().is_empty() &&
  context.length() <= 200 &&
  !context.contains("::") &&
  context.iter().all(c => c.to_int() >= 32 && c.to_int() != 127)
}

///|
fn valid_status_sha(sha : String) -> Bool {
  sha.length() == 40 &&
  sha.iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
fn valid_status_token(token : String) -> Bool {
  token.length() == 68 &&
  token.has_prefix("mha_") &&
  token[4:].iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
fn valid_status_target_url(url : String) -> Bool {
  if url.is_empty() {
    return true
  }
  url.length() <= 2048 &&
  (url.has_prefix("https://") || url.has_prefix("http://")) &&
  url.iter().all(c => c.to_int() >= 33 && c.to_int() != 127)
}

///|
pub async fn create_status_app(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  slug : String,
  name : String,
) -> CreatedStatusApp {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  require_branch_rule_manager(pool, actor, scope)
  let clean_slug = slug.trim().to_owned()
  let clean_name = name.trim().to_owned()
  guard valid_status_app_slug(clean_slug) else {
    raise @domain.BadRequest(
      message="App slug must be 1-64 lowercase letters, digits, hyphens, or underscores starting with a letter or digit.",
    )
  }
  guard !clean_name.is_empty() &&
    clean_name.length() <= 100 &&
    clean_name.iter().all(c => c.to_int() >= 32 && c.to_int() != 127) else {
    raise @domain.BadRequest(
      message="App name must be 1-100 printable characters.",
    )
  }
  let token = "mha_" + @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let created = pool.with_transaction(tx => {
    let row = @store.create_status_app(
      tx,
      scope.id,
      clean_slug,
      clean_name,
      token_hash,
      actor.id,
    )
    guard row is Some(app) else {
      raise @domain.BadRequest(
        message="An external status App with slug \"\{clean_slug}\" already exists in this repository.",
      )
    }
    let _ = @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "status_app_created",
      "\{clean_slug} (\{clean_name})",
    )
    app
  })
  { app: status_app_from_row(created), token, }
}

///|
pub async fn list_status_apps(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Array[StatusApp] {
  @repository.require_repository_read(pool, Some(actor), scope)
  require_branch_rule_manager(pool, actor, scope)
  @store.list_status_apps(pool, scope.id).map(status_app_from_row)
}

///|
pub async fn revoke_status_app(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  app_id : Int64,
) -> StatusApp {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  require_branch_rule_manager(pool, actor, scope)
  let row = pool.with_transaction(tx => {
    let revoked = @store.revoke_status_app(tx, scope.id, app_id)
    guard revoked is Some(app) else {
      raise @domain.NotFound(message="external status App not found")
    }
    let _ = @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "status_app_revoked",
      "\{app.slug} (\{app.name})",
    )
    app
  })
  status_app_from_row(row)
}

///|
pub async fn authenticate_status_app(
  pool : @database.Database,
  repo : @domain.RepoId,
  token : String,
) -> (@domain.RepositoryId, StatusApp) {
  guard valid_status_token(token) else {
    raise @domain.Unauthorized(message="invalid external status App token")
  }
  let app = @store.authenticate_status_app_by_token_hash(
    pool,
    repo.owner,
    repo.name,
    @identity.hash_token(token),
  )
  guard app is Some(row) else {
    raise @domain.Unauthorized(message="invalid external status App token")
  }
  (row.repository_id, status_app_from_row(row))
}

///|
pub async fn publish_external_commit_status(
  pool : @database.Database,
  repo : @domain.RepoId,
  token : String,
  commit_sha : String,
  context : String,
  state : String,
  description~ : String = "",
  target_url~ : String = "",
) -> CommitStatus {
  let (repo_id, app) = authenticate_status_app(pool, repo, token)
  let clean_sha = commit_sha.trim().to_owned()
  guard valid_status_sha(clean_sha) else {
    raise @domain.BadRequest(
      message="commit SHA must be a 40-character lowercase hexadecimal SHA",
    )
  }
  let clean_context = context.trim().to_owned()
  guard valid_status_context(clean_context) else {
    raise @domain.BadRequest(
      message="status context must be 1-200 printable characters without '::'",
    )
  }
  guard ["pending", "success", "failure", "error"].contains(state) else {
    raise @domain.BadRequest(
      message="status state must be one of pending, success, failure, error",
    )
  }
  let clean_desc = description.trim().to_owned()
  guard clean_desc.length() <= 500 &&
    clean_desc.iter().all(c => c.to_int() >= 32 && c.to_int() != 127) else {
    raise @domain.BadRequest(
      message="status description must be at most 500 printable characters",
    )
  }
  let clean_url = target_url.trim().to_owned()
  guard valid_status_target_url(clean_url) else {
    raise @domain.BadRequest(
      message="target_url must be an http:// or https:// URL up to 2048 characters",
    )
  }
  let row = pool.with_transaction(tx => {
    @store.upsert_commit_status(
      tx,
      repo_id,
      app.id,
      clean_sha,
      clean_context,
      state,
      clean_desc,
      clean_url,
    )
  })
  commit_status_from_row(row)
}

///|
pub async fn list_commit_statuses_for_user(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  commit_sha : String,
) -> Array[CommitStatus] {
  let scope = @repository.repository_scope(pool, actor, repo)
  let clean_sha = commit_sha.trim().to_owned()
  guard valid_status_sha(clean_sha) else {
    raise @domain.BadRequest(
      message="commit SHA must be a 40-character lowercase hexadecimal SHA",
    )
  }
  @store.list_commit_statuses_for_sha(pool, scope.id, clean_sha).map(
    commit_status_from_row,
  )
}

///|
pub async fn list_commit_statuses_for_app(
  pool : @database.Database,
  repo : @domain.RepoId,
  token : String,
  commit_sha : String,
) -> Array[CommitStatus] {
  let (repo_id, _) = authenticate_status_app(pool, repo, token)
  let clean_sha = commit_sha.trim().to_owned()
  guard valid_status_sha(clean_sha) else {
    raise @domain.BadRequest(
      message="commit SHA must be a 40-character lowercase hexadecimal SHA",
    )
  }
  @store.list_commit_statuses_for_sha(pool, repo_id, clean_sha).map(
    commit_status_from_row,
  )
}

///|
fn evaluate_external_status_row(
  app_slug : String,
  app_name : String,
  context : String,
  matched : @store.CommitStatusRow?,
  other_sources : Array[String],
  deadline_ms? : Int64,
) -> MergeReadiness {
  let source_label = "\{app_name} (\{app_slug})"
  match matched {
    None =>
      if other_sources.is_empty() {
        Waiting(
          code="checks_pending",
          message="Waiting for required external status \"\{context}\" from \{source_label}.",
        )
      } else {
        let others = other_sources.join(", ")
        Waiting(
          code="checks_pending",
          message="Waiting for required external status \"\{context}\" from \{source_label} (received from \{others}).",
        )
      }
    Some(row) =>
      match row.state {
        "success" =>
          if deadline_ms is Some(deadline) && row.updated_at_ms >= deadline {
            Blocked(
              code="checks_failed",
              message="Merge group required external status \"\{context}\" from \{source_label} timed out.",
            )
          } else {
            Ready
          }
        "pending" =>
          Waiting(
            code="checks_pending",
            message="Waiting for required external status \"\{context}\" from \{source_label} (pending).",
          )
        state =>
          Blocked(
            code="checks_failed",
            message="Required external status \"\{context}\" from \{source_label} reported \{state}.",
          )
      }
  }
}

///|
async fn external_statuses_readiness(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeReadiness {
  let required = @store.required_statuses(pool, scope.id, mr.target)
  if required.is_empty() {
    return Ready
  }
  guard mr.test_merge_sha is Some(candidate_sha) else {
    let first = required[0]
    return Waiting(
      code="checks_pending",
      message="Waiting for candidate commit for required external status \"\{first.context}\" from \{first.app_name} (\{first.app_slug}).",
    )
  }
  let statuses = @store.list_commit_statuses_for_sha(
    pool,
    scope.id,
    candidate_sha,
  )
  let mut waiting : MergeReadiness = Ready
  for req in required {
    let mut matched : @store.CommitStatusRow? = None
    let other_sources : Array[String] = []
    for row in statuses {
      if row.context == req.context {
        if row.app_id == req.app_id {
          matched = Some(row)
        } else {
          other_sources.push("\{row.app_name} (\{row.app_slug})")
        }
      }
    }
    let result = evaluate_external_status_row(
      req.app_slug,
      req.app_name,
      req.context,
      matched,
      other_sources,
    )
    match result {
      Blocked(..) => return result
      Waiting(..) if waiting is Ready => waiting = result
      _ => ()
    }
  }
  waiting
}

///|
async fn external_status_readiness_for_sha(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  app_slug : String,
  context : String,
  sha : String,
  deadline_ms? : Int64,
) -> MergeReadiness {
  let app = @store.find_status_app_by_slug_read(pool, repository_id, app_slug)
  guard app is Some(app) else {
    return Blocked(
      code="checks_failed",
      message="Required external status App \"\{app_slug}\" was not found.",
    )
  }
  let statuses = @store.list_commit_statuses_for_sha(pool, repository_id, sha)
  let mut matched : @store.CommitStatusRow? = None
  let other_sources : Array[String] = []
  for row in statuses {
    if row.context == context {
      if row.app_id == app.id {
        matched = Some(row)
      } else {
        other_sources.push("\{row.app_name} (\{row.app_slug})")
      }
    }
  }
  evaluate_external_status_row(
    app.slug,
    app.name,
    context,
    matched,
    other_sources,
    deadline_ms?,
  )
}

///|
pub async fn merge_external_status_details(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  comparison : MergeRevision,
) -> Array[MergeExternalStatusDetail] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = mr.head_sha == Some(comparison.source_sha) &&
    mr.target_sha == Some(comparison.target_sha) &&
    mr.target == comparison.target_branch &&
    mr.merge_base_sha == Some(comparison.base_sha) &&
    mr.status == "open" &&
    !mr.draft
  let candidate_sha = if use_rules {
    mr.test_merge_sha.unwrap_or("")
  } else {
    ""
  }
  let required = if use_rules {
    @store.required_statuses(pool, scope.id, mr.target)
  } else {
    []
  }
  let statuses = if !candidate_sha.is_empty() {
    @store.list_commit_statuses_for_sha(pool, scope.id, candidate_sha)
  } else {
    []
  }
  let details : Array[MergeExternalStatusDetail] = []
  let covered : Map[Int64, Bool] = Map([])
  for req in required {
    let mut matched : @store.CommitStatusRow? = None
    let other_sources : Array[String] = []
    for row in statuses {
      if row.context == req.context {
        if row.app_id == req.app_id {
          matched = Some(row)
          covered[row.id] = true
        } else {
          other_sources.push("\{row.app_name} (\{row.app_slug})")
        }
      }
    }
    match matched {
      Some(row) =>
        details.push({
          context: req.context,
          app_slug: req.app_slug,
          app_name: req.app_name,
          state: row.state,
          description: row.description,
          target_url: row.target_url,
          candidate_sha,
          required: true,
          other_sources,
        })
      None =>
        details.push({
          context: req.context,
          app_slug: req.app_slug,
          app_name: req.app_name,
          state: "waiting",
          description: "",
          target_url: "",
          candidate_sha,
          required: true,
          other_sources,
        })
    }
  }
  for row in statuses {
    if !covered.contains(row.id) {
      details.push({
        context: row.context,
        app_slug: row.app_slug,
        app_name: row.app_name,
        state: row.state,
        description: row.description,
        target_url: row.target_url,
        candidate_sha,
        required: false,
        other_sources: [],
      })
    }
  }
  details
}
