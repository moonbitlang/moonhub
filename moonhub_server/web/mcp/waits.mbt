///|
async fn wait_for_tool(
  pool : @database.Database,
  token : String,
  scope : @repository.RepositoryScope,
  action : Watch,
  seconds : Int32,
) -> &ToJson {
  let mut expected = match action {
    Checks(_, v) => v.map(x => x.0)
    Run(_) => None
  }
  let mut checks_result : @v1.MergeChecksResponse? = None
  let mut run_result : @v1.RunObservation? = None
  let completed = @async.with_timeout_opt(seconds * 1000, () => {
    while true {
      let actor = @identity.authenticate_access_token(pool, token, "read")
      @repository.require_repository_read(pool, Some(actor), scope)
      let status = match action {
        Checks(id, _) => {
          let (version, checks, readiness) = @collaboration.observe_merge_checks(
            pool,
            actor,
            scope,
            id.0,
          )
          if expected is Some(previous) && previous != version {
            raise @domain.StaleVersion(
              message="The merge request version changed while waiting.",
            )
          }
          expected = Some(version)
          checks_result = Some(
            @dto.merge_checks_response(version, checks, readiness),
          )
          match readiness {
            Ready => "ready"
            Waiting(..) => "waiting"
            Blocked(code="stale_version", message~) =>
              raise @domain.StaleVersion(message~)
            Blocked(..) => "blocked"
          }
        }
        Run(id) => {
          let run = @runtime.get_run(pool, actor, scope.repo, id)
          let deployments = @runtime.job_deployments(
            pool,
            actor,
            scope.repo,
            id,
          )
          run_result = Some({
            run: @dto.run_response(run),
            deployments: deployments.map(@dto.deployment),
          })
          match run.state {
            Completed => "completed"
            _ if deployments
              .iter()
              .any(deployment => deployment.state == "pending") => "blocked"
            _ => "waiting"
          }
        }
      }
      if status != "waiting" {
        return status
      }
      @async.sleep(2000)
    }
    "waiting"
  })
  let actor = @identity.authenticate_access_token(pool, token, "read")
  @repository.require_repository_read(pool, Some(actor), scope)
  let status = completed.unwrap_or("timed_out")
  if action is Checks(_, _) {
    return @v1.WaitResult::{ status, result: Nullable(checks_result), }
  }
  @v1.WaitResult::{ status, result: Nullable(run_result), }
}
