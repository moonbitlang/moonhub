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
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  ctx.get("/:owner/:repo/pipelines/:number/live/updates", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let number = pipeline_number(req)
    let snapshot = coordinator.read_live_snapshot(actor, repo, number)
    let display_by_id : Map[String, @runtime.JobDisplay] = Map([])
    for item in snapshot.display.jobs {
      display_by_id[item.id] = item
    }
    let jobs = [
      for job in snapshot.jobs => {
        let id = job.id.to_string()
        let presentation = display_by_id.get(id).unwrap()
        JobUpdate::{
          id,
          report_revision: job.report_revision.to_string(),
          job: @dto.job_detail(job, snapshot.environments.get(job.job_key)),
          reason: snapshot.reasons
          .get(job.job_key)
          .map(queue_reason_text)
          .unwrap_or(""),
          display: presentation,
        }
      }
    ]
    let update = PipelineUpdate::{
      display: snapshot.display,
      deployment_signature: ToJson::to_json(snapshot.deployments).stringify(),
      run: snapshot.run.state,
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
