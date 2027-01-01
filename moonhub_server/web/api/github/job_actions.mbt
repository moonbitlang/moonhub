///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct PullBranch {
  reference : String
}

///|
#derive(ToJson)
priv struct PullResponse {
  number : Double
  title : String
  body : String
  state : String
  draft : Bool
  head : PullBranch
  base : PullBranch
}

///|
#derive(ToJson)
priv struct CheckPage {
  total_count : Double
  check_runs : Array[CheckResponse]
}

///|
#derive(ToJson)
priv struct JobResponse {
  id : Double
  run_id : Double
  name : String
  status : String
  conclusion : @v1.Nullable[String]
}

///|
#derive(ToJson)
priv struct JobPage {
  total_count : Double
  jobs : Array[JobResponse]
}

///|
#derive(ToJson)
priv struct ArtifactPage {
  total_count : Double
  artifacts : Array[ArtifactResponse]
}

///|
#derive(ToJson)
priv struct PublishedByJobResponse {
  run_id : @v1.Nullable[Double]
  run_number : @v1.Nullable[Double]
  job_key : String
  attempt_id : @v1.Nullable[Double]
  commit_sha : String
}

///|
#derive(ToJson)
priv struct PackageVersionResponse {
  id : Double
  package_type : String
  name : String
  version : String
  sha256 : String
  size_bytes : Double
  created_at : String
  published_by_job : PublishedByJobResponse
}

///|
#derive(ToJson)
priv struct PackageVersionPageResponse {
  total_count : Double
  packages : Array[PackageVersionResponse]
}

///|
fn package_version_json(
  item : @runtime.PackageVersion,
) -> PackageVersionResponse {
  {
    id: item.id.to_double(),
    package_type: item.package_type,
    name: item.package_name,
    version: item.version,
    sha256: item.sha256,
    size_bytes: item.size_bytes.to_double(),
    created_at: item.created_at,
    published_by_job: {
      run_id: @v1.Nullable(item.run_id.map(id => id.0.to_double())),
      run_number: @v1.Nullable(item.run_number.map(n => n.to_double())),
      job_key: item.job_key,
      attempt_id: @v1.Nullable(item.attempt_id.map(id => id.0.to_double())),
      commit_sha: item.commit_sha,
    },
  }
}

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
        token,
        repo,
        PullRequestsWrite,
      )
      let scope = @repository.repository_scope(pool, actor, repo)
      let body = @common.json_body(req, ["title", "body"])
      // No await separates reauthorization and the existing optimistic edit policy.
      ignore(coordinator.authenticate_job_api(token, repo, PullRequestsWrite))
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(
          @web_context.required_param(req, "number", "pull request"),
        ),
      )
      let edit : PullEdit = {
        title: @common.field(body, "title", fallback=mr.title),
        body: @common.field(body, "body", fallback=mr.description),
      }
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        Edit(edit.title, edit.body),
        expected=mr.edit_version,
      )
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      ToJson::to_json(PullResponse::{
        number: current.number.to_double(),
        title: current.title,
        body: current.description,
        state: current.status,
        draft: current.draft,
        head: PullBranch::{ reference: current.source, },
        base: PullBranch::{ reference: current.target, },
      })
    }),
  )
  for update in [false, true] {
    let handler = release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      ignore(coordinator.authenticate_job_api(token, repo, ChecksWrite))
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
      res.send_json(
        ToJson::to_json(check_json(result)),
        status=if update { 200 } else { 201 },
        headers={ "Cache-Control": "no-store" },
      )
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
          coordinator.authenticate_job_api(token, repo, ChecksWrite)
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
      ToJson::to_json(CheckPage::{
        total_count: result.total_count.to_double(),
        check_runs: result.check_runs.map(check_json),
      })
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/packages",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      ignore(coordinator.authenticate_job_api(token, repo, PackagesWrite))
      let fields = @common.json_body(
        req,
        ["package_type", "name", "version", "content_base64", "metadata"],
        body_limit=1500000,
      )
      let metadata_json = match fields.get("metadata") {
        None | Some(Null) => "{}"
        Some(Object(_) as obj) => obj.stringify()
        Some(_) =>
          raise @domain.BadRequest(
            message="package metadata must be a JSON object",
          )
      }
      let published = coordinator.publish_package_version(token, repo, {
        package_type: @common.field(fields, "package_type", fallback="generic"),
        name: @common.field(fields, "name"),
        version: @common.field(fields, "version"),
        content_base64: @common.field(fields, "content_base64"),
        metadata_json,
      })
      res.send_json(
        ToJson::to_json(package_version_json(published)),
        status=201,
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/packages",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, PackagesWrite) catch {
            @domain.Forbidden(_) =>
              coordinator.authenticate_job_api(token, repo, ContentsRead)
            err => raise err
          }
        err => raise err
      }
      let result = @runtime.list_package_versions(
        pool,
        actor,
        repo,
        page=@common.page(req),
        per_page=@common.number(req.query().get("per_page").unwrap_or("30")),
      )
      ToJson::to_json(PackageVersionPageResponse::{
        total_count: result.total_count.to_double(),
        packages: result.packages.map(package_version_json),
      })
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/packages/:package_type/:name/versions/:version",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, PackagesWrite) catch {
            @domain.Forbidden(_) =>
              coordinator.authenticate_job_api(token, repo, ContentsRead)
            err => raise err
          }
        err => raise err
      }
      let item = @runtime.get_package_version(
        pool,
        actor,
        repo,
        @web_context.required_param(req, "package_type", "package type"),
        @web_context.required_param(req, "name", "package name"),
        @web_context.required_param(req, "version", "package version"),
      )
      ToJson::to_json(package_version_json(item))
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/runs/:id/jobs",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, ActionsRead)
        err => raise err
      }
      let id = @v1.PublicRunId::new(@common.resource_id(req, "workflow run"))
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
        ToJson::to_json(JobPage::{
          total_count: count.to_double(),
          jobs: jobs.map(job => JobResponse::{
            id: job.id.0.to_double(),
            run_id: id.0.to_double(),
            name: job.name,
            status: job.status,
            conclusion: @v1.Nullable(job.conclusion),
          }),
        }),
        headers~,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/actions/runs/:id/artifacts",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let token = release_token(req).unwrap_or("")
      let id = @v1.PublicRunId::new(@common.resource_id(req, "workflow run"))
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
      ToJson::to_json(ArtifactPage::{
        total_count: result.total_count.to_double(),
        artifacts: result.artifacts.map(item => artifact_json(item, base)),
      })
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
      @web_context.with_semaphore_timeout(
        transfers,
        10000,
        () => {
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
        },
        timeout_error=@domain.ServiceUnavailable(
          message="artifact download capacity unavailable",
        ),
      )
    }),
  )
})
