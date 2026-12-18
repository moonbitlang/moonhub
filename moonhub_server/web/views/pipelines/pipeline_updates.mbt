///|
#derive(ToJson)
priv struct JobUpdate {
  id : String
  report_revision : String
  job : @v1.JobDetail
  reason : String
  display : @runtime.JobDisplay
}

///|
#derive(ToJson)
priv struct PipelineUpdate {
  display : @runtime.RunDisplay
  deployment_signature : String
  run : @v1.RunState
  jobs : Array[JobUpdate]
}

///|
let pipeline_updates_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  ctx.get("/:owner/:repo/pipelines/:number/live/updates", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let number = pipeline_number(req)
    let run = @runtime.get_run(pool, actor, repo, number)
    let reasons = coordinator.queue_reasons(actor, repo, number)
    let environments = coordinator.job_environments(actor, repo, number)
    let visible = @runtime.list_jobs(pool, actor, repo, number)
    let display = coordinator.read_display(actor, repo, number)
    let jobs = [
      for job in visible => {
        let presentation = display.jobs
          .iter()
          .find_first(item => item.id == job.id.to_string())
          .unwrap()
        JobUpdate::{
          id: job.id.to_string(),
          report_revision: job.report_revision.to_string(),
          job: @dto.job_detail(job, environments.get(job.job_key)),
          reason: reasons.get(job.job_key).map(queue_reason_text).unwrap_or(""),
          display: presentation,
        }
      }
    ]
    let update = PipelineUpdate::{
      display,
      deployment_signature: ToJson::to_json(
        @runtime.job_deployments(pool, actor, repo, number),
      ).stringify(),
      run: @dto.run_state(run.summary()),
      jobs,
    }
    res.send_json(
      ToJson::to_json(update),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get("/:owner/:repo/pipelines/:number/live/attempts/:attempt/logs", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let number = pipeline_number(req)
    let attempt = @web_context.positive_resource_number(
      @web_context.required_param(req, "attempt", "job attempt"),
    )
    guard @protocol.parse_decimal(req.query().get("after").unwrap_or("0"))
      is Some(after) else {
      raise @domain.BadRequest(message="invalid log cursor")
    }
    let page = coordinator.read_log_page(
      actor,
      repo,
      number,
      @runtime.AttemptId::new(attempt),
      after~,
    )
    res.send_json(
      ToJson::to_json(page),
      headers=@web_context.private_page_headers(),
    )
  })
})
