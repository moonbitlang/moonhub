///|
pub async fn Coordinator::api_runtime(
  self : Coordinator,
  id : Int64,
  token : String,
  request : @protocol.OidcRuntimeRequest,
) -> @protocol.ApiRuntime {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  self.pool.with_client(c => {
    c.with_transaction(
      tx => {
        let now = (self.clock)()
        let row = live_attempt(tx.reader(), id, request.execution_id, now)
        guard row.definition_version >= 8 && row.job().api_permissions != 0 else {
          raise @domain.Forbidden(message="job API permissions required")
        }
        let count : Int64 = tx
          .query_one(
            "SELECT count(*) n FROM pipeline_api_runtime WHERE attempt_id=?",
            params=[id],
          )
          .get_name("n")
        guard count < 128L else {
          raise @domain.BadRequest(message="too many job API grants")
        }
        let credential = @identity.random_hex(32)
        ignore(
          tx.execute(
            "INSERT INTO pipeline_api_runtime(token_hash,attempt_id,execution_id,expires_ms) VALUES(?,?,?,?)",
            params=[
              @identity.hash_token(credential),
              id,
              request.execution_id,
              row.deadline_ms,
            ],
          ),
        )
        ignore(
          tx.execute(
            "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
            params=[id, "@api", @identity.hash_token(credential), credential],
          ),
        )
        { token: credential, }
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::authenticate_job_api(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  permission : String,
) -> @domain.CurrentUser {
  self.job_api_access(token, repo, permission).0
}

///|
pub async fn Coordinator::job_api_access(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  permission : String,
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
  permission : String,
) -> (@domain.CurrentUser, LiveAttempt) {
  let (username, attempt) = self.pool.with_client(c => {
    c.with_read_snapshot(tx => {
      let now = (self.clock)()
      let grant = tx.query_opt(
        "SELECT * FROM pipeline_api_runtime WHERE token_hash=? AND expires_ms>?",
        params=[digest, now],
      )
      guard grant is Some(grant) else {
        raise @domain.Unauthorized(message="invalid job API credential")
      }
      let row = live_attempt(
        tx,
        grant.get_name("attempt_id"),
        grant.get_name("execution_id"),
        now,
      )
      guard row.owner_name == repo.owner && row.repo_name == repo.name else {
        raise @domain.Forbidden(message="job API repository mismatch")
      }
      let job = row.job()
      let allowed = match permission {
        "contents:read" => job.contents_read
        "contents:write" | "git:write" => job.api_permissions.land(2) != 0
        "actions:read" => job.api_permissions.land(4) != 0
        "pull-requests:write" => job.api_permissions.land(8) != 0
        "checks:write" => job.api_permissions.land(16) != 0
        _ => false
      }
      guard allowed else {
        raise @domain.Forbidden(message="job API permission denied")
      }
      if ["contents:write", "git:write"].contains(permission) {
        let run = tx.query_one(
          "SELECT merge_check_id,context_json FROM pipeline_run WHERE id=?",
          params=[row.run_id],
        )
        let context : @workflow.RunContext = @json.from_json(
          @json.parse((run.get_name("context_json") : String?).unwrap_or("{}")),
        )
        if permission == "git:write" {
          require_secret_event(Some(context))
        }
        guard (run.get_name("merge_check_id") : Int64?) is None &&
          ["push", "workflow_dispatch", "schedule"].contains(context.event_name) else {
          raise @domain.Forbidden(
            message="untrusted runs cannot publish releases",
          )
        }
      }
      let name : String = tx
        .query_one(
          "SELECT name_key FROM \"user\" WHERE id=? AND status='active'",
          params=[row.requested_by_user_id],
        )
        .get_name("name_key")
      (name, row)
    })
  })
  (@identity.active_user_by_name(self.pool, username), attempt)
}
