///|
// Administrators grant the consuming repository an exact dependency scope.
// Credentials are write-only and never appear in the public configuration.
pub async fn save_dependency_grant(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  kind : String,
  target : String,
  reference : String,
  credential : String?,
  version : Int64,
  delete~ : Bool = false,
) -> Unit {
  require_provider_admin(pool, actor)
  let scope = @repository.repository_scope(pool, actor, repo)
  let parsed = @actions.parse_reference(
    target + "@" + (if reference.is_empty() { "main" } else { reference }),
  ) catch {
    _ => raise @domain.BadRequest(message="invalid dependency repository/ref")
  }
  guard parsed is GitHub(repository, None, _) &&
    repository.0 == target &&
    ["github", "moonhub"].contains(kind) &&
    version >= 0L else {
    raise @domain.BadRequest(message="invalid dependency scope")
  }
  let source = if kind == "moonhub" {
    guard credential is None &&
      (
        reference.has_prefix("refs/heads/") ||
        reference.has_prefix("refs/tags/") ||
        @gitops.valid_commit_sha(reference)
      ) else {
      raise @domain.BadRequest(
        message="source grant requires an exact full ref or commit",
      )
    }
    Some(
      @repository.repository_scope(
        pool,
        actor,
        @domain.parse_transport_repo(target),
      ),
    )
  } else {
    guard reference.is_empty() &&
      (
        delete ||
        (
          credential is Some(value) &&
          value.length() >= 8 &&
          value.length() <= 4096 &&
          value.iter().all(c => c.to_int() > 32 && c.to_int() < 127)
        )
      ) else {
      raise @domain.BadRequest(
        message="GitHub grants require a repository-scoped download credential",
      )
    }
    None
  }
  pool.with_transaction(tx => {
    authorize_config_write(tx, actor, scope, DependencyGrant(source))
    let existing = @queries.grant_version(tx, scope.id, kind, target, reference)

    guard existing.unwrap_or(0L) == version else {
      raise Conflict("dependency grant changed")
    }
    let count : Int64 = @queries.grant_count(tx, scope.id)

    guard delete || existing is Some(_) || count < 64L else {
      raise @domain.BadRequest(
        message="at most 64 dependency grants per repository",
      )
    }
    // The AUTOINCREMENT identity is also the opaque revision. Replacing
    // the row atomically prevents stale writes after deletion/recreation;
    // in-flight downloads also reject the changed grant identity.
    if existing is Some(_) || delete {
      guard @queries.delete_grant(
          tx,
          scope.id,
          kind,
          target,
          reference,
          version,
        ) ==
        1 else {
        raise Conflict("dependency grant changed")
      }
    }
    if !delete {
      guard @queries.insert_grant(
          tx,
          scope.id,
          kind,
          target,
          reference,
          source.map(repo => repo.id),
          credential,
        )
        is Some(revision) &&
        @queries.set_grant_revision(tx, revision) == 1 else {
        raise Conflict("dependency grant changed")
      }
    }
  })
}

///|
pub async fn dependency_grants(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[@v1.DependencyGrant] {
  require_provider_admin(pool, actor)
  let scope = @repository.repository_scope(pool, actor, repo)
  @queries.grants(pool, scope.id)
}

///|
pub async fn Coordinator::dependency_runtime(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.ExecutionRequest,
) -> @protocol.ApiRuntime {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let row = live_attempt(
      tx.reader(),
      id,
      request.execution_id,
      (self.clock)(),
    )
    guard row.job().dependency_access() == RepositoryGrants else {
      raise @domain.Forbidden(message="job does not require dependency access")
    }
    let count : Int64 = @queries.dependency_runtime_count(tx, id)

    guard count < 128L else {
      raise @domain.BadRequest(message="too many dependency grants")
    }
    let credential = @identity.random_hex(32)
    ignore(
      @queries.insert_dependency_runtime(
        tx,
        @identity.hash_token(credential),
        id,
        request.execution_id,
        row.deadline_ms,
      ),
    )
    ignore(
      @queries.mask_dependency(
        tx,
        id,
        "@dependency",
        @identity.hash_token(credential),
        credential,
      ),
    )
    { token: credential, }
  })
}

///|
async fn Coordinator::dependency_attempt(
  self : Coordinator,
  tx : @database.DbTransaction,
  token : String,
  count_request~ : Bool = true,
) -> LiveAttempt {
  check_token(token)
  let digest = @identity.hash_token(token)
  let initial = @queries.active_dependency(tx, digest, (self.clock)())

  guard initial is Some(initial) else {
    raise @domain.Unauthorized(message="invalid dependency credential")
  }
  if count_request {
    @queries.lock_attempt(tx, initial.attempt_id)
  }
  let now = (self.clock)()
  let grant = if count_request {
    guard @queries.active_dependency(tx, digest, now) is Some(grant) else {
      raise @domain.Unauthorized(message="invalid dependency credential")
    }
    guard grant.attempt_id == initial.attempt_id &&
      grant.execution_id == initial.execution_id else {
      raise @domain.Unauthorized(message="dependency credential changed")
    }
    grant
  } else {
    initial
  }
  let row = live_attempt(tx.reader(), grant.attempt_id, grant.execution_id, now)
  guard row.job().dependency_access() == RepositoryGrants else {
    raise @domain.Forbidden(message="dependency runtime not authorized")
  }
  if !count_request {
    return row
  }
  let count : Int64 = @queries.dependency_requests(tx, row.id)

  guard count < 4096L else {
    raise @domain.BadRequest(message="dependency request budget exceeded")
  }
  ignore(@queries.count_dependency_request(tx, digest))
  row
}

///|
priv struct DependencyScope {
  run_id : @ids.PublicRunId
  grant_id : Int64
  sha : String
  credential : String?
  repository_id : @domain.RepositoryId?
}

///|
async fn require_trusted_dependency(
  tx : @database.DbTransaction,
  row : LiveAttempt,
) -> Unit {
  let run = @queries.dependency_context(tx, row.run_id)

  let context = run.context

  require_secret_event(Some(context))
  guard (run.merge_check_id : Int64?) is None &&
    ["push", "workflow_dispatch", "schedule"].contains(context.event_name) else {
    raise @domain.Forbidden(
      message="private dependencies require a trusted run",
    )
  }
}

///|
async fn Coordinator::dependency_scope(
  self : Coordinator,
  token : String,
  kind : String,
  target : String,
  reference : String,
  count_request~ : Bool = true,
) -> DependencyScope {
  let parsed = @actions.parse_reference(target + "@" + reference) catch {
    _ => raise @domain.BadRequest(message="invalid dependency reference")
  }
  guard parsed is GitHub(repository, None, _) && repository.0 == target else {
    raise @domain.BadRequest(message="invalid dependency repository")
  }
  self.pool.with_transaction(tx => {
    let row = self.dependency_attempt(tx, token, count_request~)
    let run = @queries.dependency_run(tx, row.run_id)
    if kind == "moonhub" {
      guard row.job().permissions.allows(Source) else {
        raise @domain.Forbidden(message="job permissions deny contents access")
      }
      if target == row.owner_name + "/" + row.repo_name {
        guard reference == row.commit_sha ||
          source_pull_request_head(tx.reader(), row.run_id) == Some(reference) else {
          raise @domain.Forbidden(
            message="primary checkout must retain the run commit or its captured pull request head",
          )
        }
        return {
          run_id: run,
          grant_id: 0L,
          sha: reference,
          credential: None,
          repository_id: Some(row.repository_id),
        }
      }
    }
    require_trusted_dependency(tx, row)
    let grant = @queries.find_dependency_grant(
      tx,
      row.repository_id,
      kind,
      target,
      if kind == "github" {
        ""
      } else {
        reference
      },
    )

    guard grant is Some(grant) else {
      raise @domain.Forbidden(
        message="dependency repository/ref is not explicitly granted",
      )
    }
    let repository_id = if kind == "moonhub" {
      let repo = @domain.parse_transport_repo(target)
      guard grant.source_repository_id is Some(id) else {
        raise @domain.Forbidden(
          message="source repository grant is no longer current",
        )
      }
      guard @queries.source_repo_matches(tx, id, repo.name, repo.owner) else {
        raise @domain.Forbidden(
          message="source repository grant is no longer current",
        )
      }
      Some(id)
    } else {
      None
    }
    let pinned = @queries.pinned_dependency(tx, run, kind, target, reference)
    {
      run_id: run,
      grant_id: grant.id,
      sha: pinned.unwrap_or(""),
      credential: grant.credential,
      repository_id,
    }
  })
}

///|
async fn Coordinator::pin_dependency(
  self : Coordinator,
  token : String,
  kind : String,
  target : String,
  reference : String,
  scope : DependencyScope,
  sha : String,
) -> String {
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.BadRequest(message="dependency did not resolve to a commit")
  }
  let current = self.dependency_scope(token, kind, target, reference)
  guard current.run_id == scope.run_id &&
    current.grant_id == scope.grant_id &&
    current.credential == scope.credential else {
    raise @domain.Forbidden(message="dependency grant changed during download")
  }
  self.pool.with_transaction(tx => {
    let row = self.dependency_attempt(tx, token)
    guard @queries.dependency_run(tx, row.run_id) == scope.run_id else {
      raise @domain.Unauthorized(message="dependency run changed")
    }
    let existing = @queries.pinned_dependency(
      tx,
      scope.run_id,
      kind,
      target,
      reference,
    )

    if existing is Some(row) {
      return row
    }
    let count : Int64 = @queries.dependency_snapshot_count(tx, scope.run_id)

    guard count < 256L else {
      raise @domain.BadRequest(message="dependency snapshot budget exceeded")
    }
    ignore(
      @queries.pin_dependency(tx, scope.run_id, kind, target, reference, sha),
    )
    @queries.dependency_sha(tx, scope.run_id, kind, target, reference)
  })
}

///|
pub async fn Coordinator::dependency_source(
  self : Coordinator,
  root : String,
  token : String,
  target : String,
  reference : String,
  full_history : Bool,
) -> (String, Bytes) {
  let scope = self.dependency_scope(token, "moonhub", target, reference)
  let repo = @domain.parse_transport_repo(target)
  let lock = @repository.repository_read_lock(root, repo)
  defer lock.close()
  let dir = @repository.resolve_repository_dir(root, repo)
  let sha = if scope.sha.is_empty() {
    @gitops.merge_git(dir, ["rev-parse", "--verify", reference + "^{commit}"])
    .trim()
    .to_owned()
  } else {
    scope.sha
  }
  let sha = if scope.grant_id == 0L {
    sha
  } else {
    self.pin_dependency(token, "moonhub", target, reference, scope, sha)
  }
  let bytes = source_bundle(root, repo, sha, full_history~)
  let current = self.dependency_scope(token, "moonhub", target, reference)
  guard current.run_id == scope.run_id && current.grant_id == scope.grant_id else {
    raise @domain.Forbidden(message="source grant changed during download")
  }
  (sha, bytes)
}
