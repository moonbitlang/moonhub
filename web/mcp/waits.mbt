///|
async fn wait_for_tool(
  pool : @database.Database,
  token : String,
  scope : @repository.RepositoryScope,
  id : Int64,
  name : String,
  args : Map[String, Json],
) -> Json {
  let seconds = decimal(string_arg(args, "timeout", fallback="25"))
  guard seconds <= 25L else {
    raise @domain.BadRequest(message="timeout must be between 1 and 25 seconds")
  }
  let mut expected = if args.contains("version") {
    Some(decimal(string_arg(args, "version"), zero=true))
  } else {
    None
  }
  let mut last : Json = Json::null()
  let completed = @async.with_timeout_opt(seconds.to_int() * 1000, () => {
    while true {
      let actor = @identity.authenticate_access_token(pool, token, "read")
      @repository.require_repository_read(pool, Some(actor), scope)
      let status = if name == "moonhub_wait_merge_request_checks" {
        let (version, checks, readiness) = @collaboration.observe_merge_checks(
          pool, actor, scope, id,
        )
        if expected is Some(previous) && previous != version {
          raise @domain.StaleVersion(
            message="The merge request version changed while waiting.",
          )
        }
        expected = Some(version)
        last = @dto.merge_checks_json(version, checks, readiness)
        match readiness {
          Ready => "ready"
          Waiting(_, _) => "waiting"
          Blocked("stale_version", message) =>
            raise @domain.StaleVersion(message~)
          Blocked(_, _) => "blocked"
        }
      } else {
        let run = @runtime.get_run(pool, actor, scope.repo, id)
        let deployments = @runtime.job_deployments(pool, actor, scope.repo, id)
        last = {
          "run": @dto.run_json(run),
          "deployments": ToJson::to_json(deployments),
        }
        match run.state {
          Completed => "completed"
          _ if deployments
            .iter()
            .any(deployment => deployment.state == "pending") => "blocked"
          _ => "waiting"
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
  { "status": completed.unwrap_or("timed_out"), "result": last }
}
