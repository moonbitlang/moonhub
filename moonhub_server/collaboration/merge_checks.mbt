///|
pub struct MergeCheck {
  workflow_path : String
  required : Bool
  state : String
  conclusion : String
  run_number : @ids.RunNumber?
  error : String
}

///|
pub async fn required_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
) -> Array[@v1.RequiredCheck] {
  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      @store.required_results(tx, scope.id, branch)
    })
  })
}

///|
pub async fn merge_checks(
  pool : @database.Database,
  mr : MergeRequest,
  version? : Int64,
) -> Array[MergeCheck] {
  let version = version.unwrap_or(mr.version)
  pool.with_client(client => {
    @store.merge_checks(client, mr.id, version).map(row => {
      workflow_path: row.workflow_path,
      required: !(row.automatic : Bool),
      state: row.state,
      conclusion: row.conclusion,
      run_number: row.run_number,
      error: row.last_error,
    })
  })
}

///|
// Call under the repository write lock. An explicit manager approves this exact
// comparison; otherwise only a durable manager push of the source can authorize it.
pub async fn prepare_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  actor? : @domain.CurrentUser,
  workflows~ : Array[String] = [],
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  if mr.status != "open" || mr.draft || mr.version == 0L {
    return
  }
  let revision = merge_revision(pool, mr)
  let mut approved_by : @domain.UserId? = None
  if actor is Some(actor) &&
    @identity.can_manage_team(pool, actor, scope.team_id) &&
    @repository.can_access_repository(pool, actor, scope.repo, Write) {
    approved_by = Some(actor.id)
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      if approved_by is None {
        if @store.ref_actor(
            tx,
            scope.team_id,
            scope.id,
            "refs/heads/" + mr.source,
            revision.source_sha,
          )
          is Some(row) {
          approved_by = Some(row.actor_id)
        }
      }
      let generation : Int64 = @store.check_generation(tx, mr.id)
      if approved_by is Some(approved_by) {
        ignore(
          @store.approve_execution(
            tx,
            mr.id,
            generation,
            revision.source_sha,
            approved_by,
          ),
        )
      }
      // A target advance requires new results, but not renewed permission to
      // execute the identical source within this ready/reopen generation.
      if approved_by is None {
        if @store.approved_execution(
            tx,
            scope.team_id,
            mr.id,
            generation,
            revision.source_sha,
          )
          is Some(row) {
          approved_by = Some(row.requested_by_user_id)
        }
      }
      let paths = @store.required_paths(tx, scope.id, mr.target)
      let required : Array[String] = paths.map(row => row.workflow_path)
      let selected = required.copy()
      for path in workflows {
        if !selected.contains(path) {
          selected.push(path)
        }
      }
      for row in @store.check_paths(tx, mr.id, mr.version, generation) {
        let path : String = row.workflow_path
        if !selected.contains(path) {
          selected.push(path)
        }
      }
      for path in selected {
        ignore(
          @store.insert_check(
            tx,
            mr.id,
            mr.version,
            generation,
            path,
            !required.contains(path),
          ),
        )
        if approved_by is Some(approved_by) {
          ignore(
            @store.request_check(
              tx,
              approved_by,
              mr.id,
              mr.version,
              generation,
              path,
              actor is Some(_),
            ),
          )
        }
      }
    })
  })
}

///|
pub async fn approve_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  version : Int64,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, Write)
  let mr = require_merge_request(pool, scope, mr.number)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="repository owner or admin required to approve checks",
    )
  }
  require_mutable_merge(mr)
  let reload_message = "Reload and approve the current ready merge request version."
  guard mr.version == version else {
    raise @domain.StaleVersion(message=reload_message)
  }
  guard mr.status == "open" && !mr.draft else {
    raise @domain.BadRequest(message=reload_message)
  }
  guard merge_comparison_status(mr) == "current" else {
    raise @domain.BadRequest(
      message="Wait for the branch comparison to be current before approving checks.",
    )
  }
  prepare_merge_checks(pool, scope, mr, actor~)
  pool.with_client(client => {
    client.with_transaction(tx => {
      ignore(@store.poll_checks(tx, mr.id))
      merge_activity(tx, mr, Some(actor.id), "checks_approved")
    })
  })
}

///|
pub type MergeReadiness = @v1.MergeReadiness

///|
pub async fn observe_merge_checks(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  number : Int64,
) -> (Int64, Array[MergeCheck], MergeReadiness) {
  @repository.require_repository_read(pool, Some(actor), scope)
  let mr = require_merge_request(pool, scope, number)
  let revision = if mr.version == 0L {
    None
  } else {
    Some(merge_revision(pool, mr))
  }
  let readiness : MergeReadiness = if mr.job_status == "pending" ||
    mr.job_status == "running" {
    Blocked(
      code="merge_in_progress",
      message="A merge is already queued or running.",
    )
  } else {
    merge_readiness(pool, scope, mr, revision)
  }
  @repository.require_repository_read(pool, Some(actor), scope)
  (mr.version, merge_checks(pool, mr), readiness)
}

///|
fn incomplete_required_check(
  state : String,
  message : String,
) -> MergeReadiness {
  match state {
    "awaiting_approval" => Blocked(code="checks_approval_required", message~)
    "completed" | "error" => Blocked(code="checks_failed", message~)
    _ => Waiting(code="checks_pending", message~)
  }
}

///|
async fn merge_checks_readiness(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeReadiness {
  pool.with_client(client => {
    guard @store.find_version(client, mr.id, scope.id, mr.version) is Some(_) else {
      return Blocked(
        code="stale_version",
        message="Merge request version changed; reload before merging.",
      )
    }
    let missing = @store.incomplete_check(client, mr.id, scope.id, mr.target)
    let whole = if missing is Some(row) {
      let path : String = row.workflow_path
      incomplete_required_check(
        row.state,
        "Required check has not passed: " + path,
      )
    } else {
      Ready
    }
    if whole is Blocked(..) {
      return whole
    }
    let named = named_results_readiness(client, scope, mr)
    if named is Blocked(..) || whole is Ready {
      named
    } else {
      whole
    }
  })
}
