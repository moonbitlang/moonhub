///|
let job_actions_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let results : @results.Service = ctx.require(
    @web_context.pipeline_results_key,
  )
  let origin = ctx.require(@web_context.release_origin_key)
  let transfers = @async.Semaphore(2)
  ctx.add_route(
    Patch,
    "/repos/:owner/:repo/pulls/:number",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = coordinator.authenticate_job_api(
        token, repo, "pull-requests:write",
      )
      let scope = @repository.repository_scope(pool, actor, repo)
      let body = @common.json_body(req, ["title", "body"])
      // No await separates reauthorization and the existing optimistic edit policy.
      ignore(
        coordinator.authenticate_job_api(token, repo, "pull-requests:write"),
      )
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(
          @web_context.required_param(req, "number", "pull request"),
        ),
      )
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        "edit",
        @common.field(body, "title", fallback=mr.title),
        @common.field(body, "body", fallback=mr.description),
        expected=mr.edit_version,
      )
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      {
        "number": current.number.to_double(),
        "title": current.title,
        "body": current.description,
        "state": current.status,
        "draft": current.draft,
        "head": { "ref": current.source },
        "base": { "ref": current.target },
      }
    }),
  )
  for update in [false, true] {
    let handler = release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      ignore(coordinator.authenticate_job_api(token, repo, "checks:write"))
      let fields = @common.json_body(
        req,
        ["name", "head_sha", "status", "conclusion", "output"],
        body_limit=270000,
      )
      let result = coordinator.write_check_run(
        token,
        repo,
        check_write(fields),
        id?=if update {
          Some(@common.resource_id(req, "check run"))
        } else {
          None
        },
      )
      res.send_json(check_json(result), status=if update { 200 } else { 201 }, headers={
        "Cache-Control": "no-store",
      })
    })
    if update {
      ctx.add_route(Patch, "/repos/:owner/:repo/check-runs/:id", handler)
    } else {
      ctx.post("/repos/:owner/:repo/check-runs", handler)
    }
  }
  ctx.get(
    "/repos/:owner/:repo/commits/:sha/check-runs",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, "checks:write")
        err => raise err
      }
      let result = @runtime.check_runs(
        pool,
        actor,
        repo,
        @web_context.required_param(req, "sha", "commit"),
        page=@common.page(req),
        per_page=@common.number(req.query().get("per_page").unwrap_or("30")),
      )
      {
        "total_count": result.total_count.to_double(),
        "check_runs": result.check_runs.map(check_json),
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/runs/:id/jobs",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, "actions:read")
        err => raise err
      }
      let id = @common.resource_id(req, "workflow run")
      let (page, per_page) = @common.pagination(req)
      guard req.query().get("filter").unwrap_or("latest") == "latest" else {
        raise @domain.BadRequest(
          message="only the latest run attempt is supported",
        )
      }
      let (count, jobs) = @runtime.workflow_run_jobs(
        pool,
        actor,
        repo,
        id,
        page~,
        per_page~,
      )
      let headers = { "Cache-Control": "no-store" }
      if (page * per_page).to_int64() < count {
        let base = release_base(origin, repo)
        headers["Link"] = "<\{base}/actions/runs/\{id}/jobs?page=\{page + 1}&per_page=\{per_page}>; rel=\"next\""
      }
      res.send_json(
        {
          "total_count": count.to_double(),
          "jobs": jobs.map(job => {
            (
              {
                "id": job.id.to_double(),
                "run_id": id.to_double(),
                "name": job.name,
                "status": job.status,
                "conclusion": job.conclusion
                .map(Json::string)
                .unwrap_or(Json::null()),
              } : Json)
          }),
        },
        headers~,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/runs/:id/artifacts",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let id = @common.resource_id(req, "workflow run")
      let base = release_base(origin, repo)
      let result = results.list_run_artifacts(
        coordinator,
        token,
        repo,
        id,
        name=req.query().get("name").unwrap_or(""),
        page=@common.page(req),
        per_page=@common.number(req.query().get("per_page").unwrap_or("30")),
      )
      {
        "total_count": result.total_count.to_double(),
        "artifacts": result.artifacts.map(item => artifact_json(item, base)),
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/artifacts/:id/zip",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let capability = results.artifact_api_download(
        coordinator,
        release_token(req).unwrap_or(""),
        repo,
        @common.resource_id(req, "artifact"),
      )
      let location = release_base(origin, repo) +
        "/actions/artifacts/" +
        @common.resource_id(req, "artifact").to_string() +
        "/archive?sig=" +
        capability
      ignore(
        res.respond(status=302, headers={
          "Location": location,
          "Cache-Control": "private, no-store",
          "Referrer-Policy": "no-referrer",
        }),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/artifacts/:id/archive",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let id = @common.resource_id(req, "artifact")
      let capability = req.query().get("sig").unwrap_or("")
      let authorize = () => {
        ignore(
          results.artifact_api_blob(coordinator, root, repo, id, capability),
        )
      }
      authorize()
      @async.with_timeout(
        10000,
        () => transfers.acquire(),
        error=@domain.BadRequest(
          message="artifact download capacity unavailable",
        ),
      )
      defer transfers.release()
      let blob = results.artifact_api_blob(
        coordinator, root, repo, id, capability,
      )
      blob.with_reader(reader => {
        authorize()
        let writer = @async.with_timeout(30000, () => {
          res.respond(status=200, headers={
            "Content-Type": "application/zip",
            "Content-Length": blob.size.to_string(),
            "Cache-Control": "private, no-store",
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
          })
        })
        @web_context.stream_artifact(() => reader.read(), writer, authorize)
      })
    }),
  )
})
