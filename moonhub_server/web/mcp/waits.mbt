///|
async fn wait_for_tool(
  pool : @database.Database,
  token : String,
  scope : @repository.RepositoryScope,
  action : Watch,
  seconds : Int32,
) -> &ToJson {
  let (head, target) = match action {
    Checks(_, head, target) => (head, target)
    Run(_) => (None, None)
  }
  let mut expected_head = head
  let mut expected_target = target
  let mut checks_result : @v1.MergeChecksResponse? = None
  let mut run_result : @v1.RunObservation? = None
  let completed = @async.with_timeout_opt(seconds * 1000, () => {
    while true {
      let actor = @identity.authenticate_access_token(pool, token, "read")
      @repository.require_repository_read(pool, Some(actor), scope)
      let status = match action {
        Checks(id, _, _) => {
          let (mr, checks, readiness) = @collaboration.observe_merge_checks(
            pool,
            actor,
            scope,
            id.0,
          )
          if expected_target is Some(target) && mr.target != target {
            raise @commands.MergeConflict(
              code="stale_target",
              message="The target branch changed while waiting.",
            )
          }
          if expected_head is Some(sha) && mr.head_sha != Some(sha) {
            raise @commands.MergeConflict(
              code="stale_head",
              message="The pull request head changed while waiting.",
            )
          }
          expected_head = mr.head_sha
          expected_target = Some(mr.target)
          checks_result = Some(
            @dto.merge_checks_response(mr, checks, readiness),
          )
          match readiness {
            Ready => "ready"
            Waiting(code~, message~) if code == "stale_head" ||
              code == "stale_target" =>
              raise @commands.MergeConflict(code~, message~)
            Waiting(..) => "waiting"
            Blocked(code~, message~) if code == "stale_head" ||
              code == "stale_target" =>
              raise @commands.MergeConflict(code~, message~)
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
          run_result = Some({ run: @dto.run_response(run), deployments, })
          match run.state {
            Completed(_) => "completed"
            _ if deployments
              .iter()
              .any(deployment => deployment.state is Pending) => "blocked"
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
  if action is Checks(_, _, _) {
    return @v1.WaitResult::{ status, result: Nullable(checks_result), }
  }
  @v1.WaitResult::{ status, result: Nullable(run_result), }
}
