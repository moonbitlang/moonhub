///|
pub(all) enum JobApiOperation {
  ContentsRead
  ContentsWrite
  GitWrite
  ActionsRead
  PullRequestsWrite
  ChecksWrite
  PackagesWrite
}

///|
pub async fn Coordinator::api_runtime(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.ExecutionRequest,
) -> @protocol.ApiRuntime {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let now = (self.clock)()
    let row = live_attempt(tx.reader(), id, request.execution_id, now)
    let run = @queries.api_run(tx.reader(), row.run_id)
    let effective_permissions = if run.untrusted_fork {
      row.job().permissions.untrusted_fork_read_only()
    } else {
      row.job().permissions
    }
    guard effective_permissions.api_mask() != 0 else {
      raise @domain.Forbidden(
        message=if run.untrusted_fork {
          "untrusted fork runs cannot acquire write-capable job tokens"
        } else {
          "job API permissions required"
        },
      )
    }
    let count : Int64 = @queries.api_grant_count(tx, id)
    guard count < 128L else {
      raise @domain.BadRequest(message="too many job API grants")
    }
    let credential = @identity.random_hex(32)
    ignore(
      @queries.insert_api_grant(
        tx,
        @identity.hash_token(credential),
        id,
        request.execution_id,
        row.deadline_ms,
      ),
    )
    ignore(
      @queries.deliver_api_token(
        tx,
        id,
        "@api",
        @identity.hash_token(credential),
        credential,
      ),
    )
    { token: credential, }
  })
}

///|
pub async fn Coordinator::authenticate_job_api(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  permission : JobApiOperation,
) -> @domain.CurrentUser {
  self.job_api_access(token, repo, permission).0
}

///|
pub async fn Coordinator::job_api_access(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  permission : JobApiOperation,
) -> (@domain.CurrentUser, LiveAttempt) {
  check_token(token)
  self.job_api_access_hash(@identity.hash_token(token), repo, permission)
}

///|
// Internal capability consumers use the stored digest, never a user-supplied digest.
pub async fn Coordinator::job_api_access_hash(
  self : Coordinator,
  digest : String,
  repo : @domain.RepoId,
  permission : JobApiOperation,
) -> (@domain.CurrentUser, LiveAttempt) {
  let (username, attempt) = self.pool.with_read_snapshot(tx => {
    let row = self.authorize_job_api(tx, digest, repo, permission)
    let name : String = @queries.api_actor(tx, row.requested_by_user_id)
    (name, row)
  })
  (@identity.active_user_by_name(self.pool, username), attempt)
}

///|
pub async fn Coordinator::authorize_job_api(
  self : Coordinator,
  tx : @database.DbReadSnapshot,
  digest : String,
  repo : @domain.RepoId,
  permission : JobApiOperation,
) -> LiveAttempt {
  let now = (self.clock)()
  let grant = @queries.api_grant(tx, digest, now)
  guard grant is Some(grant) else {
    raise @domain.Unauthorized(message="invalid job API credential")
  }
  let row = live_attempt(tx, grant.attempt_id, grant.execution_id, now)
  guard row.owner_name == repo.owner && row.repo_name == repo.name else {
    raise @domain.Forbidden(message="job API repository mismatch")
  }
  let run = @queries.api_run(tx, row.run_id)
  if run.untrusted_fork &&
    permission
    is (ContentsWrite
    | GitWrite
    | PullRequestsWrite
    | ChecksWrite
    | PackagesWrite) {
    raise @domain.Forbidden(
      message="untrusted fork runs cannot use write-capable job tokens",
    )
  }
  let permissions = if run.untrusted_fork {
    row.job().permissions.untrusted_fork_read_only()
  } else {
    row.job().permissions
  }
  let allowed = match permission {
    ContentsRead => permissions.allows(ContentsRead)
    ContentsWrite | GitWrite => permissions.allows(ContentsWrite)
    ActionsRead => permissions.allows(ActionsRead)
    PullRequestsWrite => permissions.allows(PullRequestsWrite)
    ChecksWrite => permissions.allows(ChecksWrite)
    PackagesWrite => permissions.allows(PackagesWrite)
  }
  guard allowed else {
    raise @domain.Forbidden(message="job API permission denied")
  }
  if permission is (ContentsWrite | GitWrite) {
    let context : @workflow.RunContext = run.context
    if permission is GitWrite {
      require_secret_event(Some(context))
    }
    guard (run.merge_check_id : Int64?) is None &&
      ["push", "workflow_dispatch", "schedule"].contains(context.event_name) else {
      raise @domain.Forbidden(message="untrusted runs cannot publish releases")
    }
  } else if permission is PackagesWrite {
    let context : @workflow.RunContext = run.context
    guard (run.merge_check_id : Int64?) is None &&
      ["push", "workflow_dispatch", "schedule", "release"].contains(
        context.event_name,
      ) else {
      raise @domain.Forbidden(message="untrusted runs cannot publish packages")
    }
  }
  row
}
