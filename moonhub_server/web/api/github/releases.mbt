///|
#derive(ToJson)
priv struct GithubError {
  message : String
}

///|
#derive(ToJson(fields(database_id(rename="databaseId"), is_draft(rename="isDraft"))))
priv struct ReleaseNode {
  database_id : Double
  is_draft : Bool
}

///|
#derive(ToJson)
priv struct RepositoryNode {
  release : @v1.Nullable[ReleaseNode]
}

///|
#derive(ToJson)
priv struct QueryData {
  repository : RepositoryNode
}

///|
#derive(ToJson)
priv struct QueryResponse {
  data : QueryData
}

///|
fn release_token(req : @moonback.Request) -> String? raise {
  @common.authorization_token(
    req,
    ["bearer", "token"],
    "release credential required",
    max_token=80,
  )
}

///|
async fn release_access(
  pool : @database.Database,
  coordinator : @runtime.Coordinator,
  req : @moonback.Request,
  repo : @domain.RepoId,
) -> @releases.Access {
  let token = release_token(req)
  let authenticate : async (Bool) -> @domain.CurrentUser = write => {
    guard token is Some(token) else {
      raise @domain.Unauthorized(message="release credential required")
    }
    @identity.authenticate_access_token(
      pool,
      token,
      if write {
        "write"
      } else {
        "read"
      },
    ) catch {
      @domain.Unauthorized(_) =>
        coordinator.authenticate_job_api(
          token,
          repo,
          if write {
            ContentsWrite
          } else {
            ContentsRead
          },
        )
      err => raise err
    }
  }
  let actor = if token is Some(_) { Some(authenticate(false)) } else { None }
  @releases.access(
    repo,
    actor,
    recheck=write => {
      if token is Some(_) || write {
        ignore(authenticate(write))
      }
    },
    can_trigger_workflows=() => {
      guard token is Some(token) && actor is Some(actor) else { return false }
      // Job credentials never authorize a second workflow via publication.
      let current = @identity.authenticate_access_token(pool, token, "execute") catch {
        @domain.Unauthorized(_) | @domain.Forbidden(_) => return false
        err => raise err
      }
      current.id == actor.id
    },
  )
}

///|
fn release_base(origin : String, repo : @domain.RepoId) -> String raise {
  guard !origin.is_empty() else {
    raise @domain.BadRequest(message="release public origin is not configured")
  }
  origin + "/api/v3/repos/" + repo.path()
}

///|
#derive(ToJson)
priv struct ReleaseAssetResponse {
  id : Double
  node_id : String
  name : String
  label : String
  size : Double
  digest : String
  state : String
  content_type : String
  created_at : String
  updated_at : String
  download_count : Int32
  url : String
  browser_download_url : String
}

///|
#derive(ToJson)
priv struct ReleaseAuthor {
  login : String
  node_id : String
}

///|
#derive(ToJson)
priv struct ReleaseResponse {
  id : Double
  node_id : String
  tag_name : String
  target_commitish : String
  name : String
  body : String
  draft : Bool
  prerelease : Bool
  immutable : Bool
  created_at : String
  published_at : @v1.Nullable[String]
  author : ReleaseAuthor
  url : String
  html_url : String
  upload_url : String
  assets : Array[ReleaseAssetResponse]
}

///|
#derive(ToJson)
priv struct WorkflowRunResponse {
  id : Double
  run_attempt : Double
  record_number : Double
  name : String
  display_title : String
  head_sha : String
  head_branch : String
  status : String
  conclusion : @v1.Nullable[@v1.JobConclusion]
}

///|
#derive(ToJson)
priv struct WorkflowRunsResponse {
  total_count : Double
  workflow_runs : Array[WorkflowRunResponse]
}

///|
fn release_asset_response(
  origin : String,
  repo : @domain.RepoId,
  asset : @releases.Asset,
) -> ReleaseAssetResponse raise {
  let base = release_base(origin, repo)
  {
    id: asset.id.to_double(),
    node_id: "RA_" + asset.id.to_string(),
    name: asset.name,
    label: asset.label,
    size: asset.size.to_double(),
    digest: asset.digest,
    state: "uploaded",
    content_type: asset.media_type,
    created_at: asset.created_at,
    updated_at: asset.created_at,
    download_count: 0,
    url: base + "/releases/assets/" + asset.id.to_string(),
    browser_download_url: origin +
    "/" +
    repo.path() +
    "/releases/assets/" +
    asset.id.to_string() +
    "/download",
  }
}

///|
fn release_response(
  origin : String,
  repo : @domain.RepoId,
  release : @releases.Release,
) -> ReleaseResponse raise {
  let base = release_base(origin, repo) + "/releases/" + release.id.to_string()
  {
    id: release.id.to_double(),
    node_id: "R_" + release.id.to_string(),
    tag_name: release.tag,
    target_commitish: release.commit_sha,
    name: release.title,
    body: release.body,
    draft: release.draft,
    prerelease: release.prerelease,
    immutable: !release.draft,
    created_at: release.created_at,
    published_at: @v1.Nullable(release.published_at),
    author: { login: release.author, node_id: "U_" + release.author, },
    url: base,
    html_url: origin + "/" + repo.path() + "/releases/" + release.id.to_string(),
    upload_url: base + "/assets{?name,label}",
    assets: release.assets.map(a => release_asset_response(origin, repo, a)),
  }
}

///|
fn release_handler(
  handler : async (@moonback.Request, @moonback.Responder) -> Unit,
) -> @moonback.Handler {
  @common.response_handler(handler, err => {
    let (status, message) = match err {
      @domain.Unauthorized(message~) => (401, message)
      @domain.Forbidden(message~) => (403, message)
      @domain.NotFound(message~) => (404, message)
      @domain.BadRequest(message~) | @domain.StaleVersion(message~) =>
        (422, message)
      @domain.ServiceUnavailable(message~) => (503, message)
      @releases.Conflict(message) | @runtime.Conflict(message) => (409, message)
      _ => (500, @domain.internal_error_message)
    }
    (status, ToJson::to_json(GithubError::{ message, }))
  })
}

///|
let github_releases_api_module : @moonback.Module = Module(ctx => {
  let service = ctx.require(@web_context.release_service_key)
  let origin = ctx.require(@web_context.release_origin_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let transfers = @async.Semaphore(2)
  ctx.get(
    "/repos/:owner/:repo/actions/workflows/:workflow/runs",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      guard release_token(req) is Some(token) else {
        raise @domain.Unauthorized(message="actions: read required")
      }
      let actor = @identity.authenticate_access_token(pool, token, "read") catch {
        @domain.Unauthorized(_) =>
          coordinator.authenticate_job_api(token, repo, ActionsRead)
        err => raise err
      }
      let path = ".github/workflows/" +
        @web_context.required_param(req, "workflow", "workflow")
      let (count, runs) = @runtime.workflow_run_history(
        pool,
        actor,
        repo,
        path,
        page=@common.number(req.query().get("page").unwrap_or("1")),
        per_page=@common.number(req.query().get("per_page").unwrap_or("30")),
        status=req.query().get("status").unwrap_or(""),
        branch=req.query().get("branch").unwrap_or(""),
      )
      let response = WorkflowRunsResponse::{
        total_count: count.to_double(),
        workflow_runs: runs.map(run => WorkflowRunResponse::{
          id: run.public_id.0.to_double(),
          run_attempt: run.run_attempt.0.to_double(),
          record_number: run.number.0.to_double(),
          name: run.workflow_name,
          display_title: run.display_title,
          head_sha: run.commit_sha,
          head_branch: run.source_branch,
          status: match run.state {
            Completed(_) => "completed"
            Running => "in_progress"
            Queued => "queued"
          },
          conclusion: @v1.Nullable(
            match run.state {
              Completed(c) => Some(@v1.JobConclusion::parse(c.to_string()))
              _ => None
            },
          ),
        }),
      }
      res.send_json(ToJson::to_json(response), headers={
        "Cache-Control": "no-store",
      })
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      let (page, per_page) = @common.pagination(req)
      let releases = service.list(access, page~, per_page~)
      let headers = { "Cache-Control": "no-store" }
      if releases.length() == per_page {
        headers["Link"] = "<" +
          release_base(origin, repo) +
          "/releases?page=" +
          (page + 1).to_string() +
          "&per_page=" +
          per_page.to_string() +
          ">; rel=\"next\""
      }
      res.send_json(
        ToJson::to_json(releases.map(r => release_response(origin, repo, r))),
        headers~,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/latest",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      res.send_json(
        ToJson::to_json(
          release_response(
            origin,
            repo,
            service.latest(release_access(pool, coordinator, req, repo)),
          ),
        ),
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/tags/:tag",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      res.send_json(
        ToJson::to_json(
          release_response(
            origin,
            repo,
            service.by_tag(
              release_access(pool, coordinator, req, repo),
              @web_context.required_param(req, "tag", "tag"),
            ),
          ),
        ),
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/releases",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      let body = @common.json_body(req, [
        "tag_name", "target_commitish", "name", "body", "draft", "prerelease", "make_latest",
      ])
      let create = ReleaseCreate::decode(body)
      let r = service.create(
        access,
        create.tag_name,
        create.target_commitish,
        create.name,
        create.body,
        publication=if create.draft {
          Draft
        } else {
          Publish(if create.make_latest { Latest } else { Unpinned })
        },
        prerelease=create.prerelease,
      )
      res.send_json(
        ToJson::to_json(release_response(origin, repo, r)),
        status=201,
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/:id",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      res.send_json(
        ToJson::to_json(
          release_response(
            origin,
            repo,
            service.get(
              release_access(pool, coordinator, req, repo),
              @common.resource_id(req, "release"),
            ),
          ),
        ),
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.add_route(
    Patch,
    "/repos/:owner/:repo/releases/:id",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      let body = @common.json_body(req, [
        "tag_name", "name", "body", "target_commitish", "draft", "prerelease", "make_latest",
      ])
      if body.contains("tag_name") {
        guard @common.field(body, "tag_name") ==
          service.get(access, @common.resource_id(req, "release")).tag else {
          raise @domain.BadRequest(message="release tag cannot be changed")
        }
      }
      let edit = ReleaseEdit::decode(body)
      res.send_json(
        ToJson::to_json(
          release_response(
            origin,
            repo,
            service.edit(
              access,
              @common.resource_id(req, "release"),
              title?=edit.name,
              body?=edit.body,
              target?=edit.target_commitish,
              publication=if edit.draft == Some(false) || edit.make_latest {
                Publish(if edit.make_latest { Latest } else { Unpinned })
              } else if edit.draft == Some(true) {
                RequireDraft
              } else {
                Preserve
              },
              prerelease?=edit.prerelease,
            ),
          ),
        ),
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.add_route(
    Delete,
    "/repos/:owner/:repo/releases/:id",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      service.delete(
        release_access(pool, coordinator, req, repo),
        @common.resource_id(req, "release"),
      )
      res.respond(status=204).write(b"")
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/releases/:id/assets",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      let reader = req.body.reader(no_buffer=true)
      let a = @web_context.with_semaphore_timeout(
        transfers,
        30000,
        () => {
          service.upload(
            access,
            @common.resource_id(req, "release"),
            req.query().get("name").unwrap_or(""),
            req.query().get("label").unwrap_or(""),
            req.headers
            .get("content-type")
            .map(v => v.to_owned())
            .unwrap_or("application/octet-stream"),
            () => reader.read_some(max_len=65536),
          )
        },
        timeout_error=@domain.ServiceUnavailable(
          message="release upload capacity busy; please retry shortly",
        ),
      )
      res.send_json(
        ToJson::to_json(release_asset_response(origin, repo, a)),
        status=201,
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/assets/:id",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      if req.headers
        .get("accept")
        .unwrap_or("")
        .contains("application/octet-stream") {
        @web_context.download_release_asset(
          res,
          service,
          access,
          @common.resource_id(req, "release asset"),
          transfers,
          cache_control="no-store",
        )
      } else {
        res.send_json(
          ToJson::to_json(
            release_asset_response(
              origin,
              repo,
              service.get_asset(
                access,
                @common.resource_id(req, "release asset"),
              ),
            ),
          ),
          headers={ "Cache-Control": "no-store" },
        )
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/release-assets/:id/download",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      let access = release_access(pool, coordinator, req, repo)
      @web_context.download_release_asset(
        res,
        service,
        access,
        @common.resource_id(req, "release asset"),
        transfers,
        cache_control="no-store",
      )
    }),
  )
  ctx.add_route(
    Delete,
    "/repos/:owner/:repo/releases/assets/:id",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      ignore(release_base(origin, repo))
      service.delete_asset(
        release_access(pool, coordinator, req, repo),
        @common.resource_id(req, "release asset"),
      )
      res.respond(status=204).write(b"")
    }),
  )
})

///|
pub let release_graphql_module : @moonback.Module = Module(ctx => {
  let service = ctx.require(@web_context.release_service_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  ctx.post(
    "/",
    release_handler((req, res) => {
      let body = @common.json_body(req, ["query", "variables", "operationName"])
      let query = @common.field(body, "query")
      guard query.has_prefix("query RepositoryReleaseByTag(") &&
        body.get("variables") is Some(Object(variables)) else {
        raise @domain.BadRequest(message="unsupported GraphQL operation")
      }
      let operation = ReleaseQuery::decode(variables)
      let access = release_access(pool, coordinator, req, operation.repository)
      // Preserve the authorization boundary before rejecting an invalid tag.
      guard operation.tag_name is Some(tag) else {
        raise @domain.BadRequest(message="string field required: tagName")
      }
      let result = try {
        let r = service.by_tag(access, tag)
        Some(ReleaseNode::{ database_id: r.id.to_double(), is_draft: r.draft, })
      } catch {
        @domain.NotFound(_) => None
        err => raise err
      }
      res.send_json(
        ToJson::to_json(QueryResponse::{
          data: QueryData::{
            repository: RepositoryNode::{ release: @v1.Nullable(result), },
          },
        }),
        headers={ "Cache-Control": "no-store" },
      )
    }),
  )
})
