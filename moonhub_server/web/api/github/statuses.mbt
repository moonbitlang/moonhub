///|
#derive(ToJson)
priv struct StatusAppInfoResponse {
  id : Double
  slug : String
  name : String
}

///|
#derive(ToJson)
priv struct CommitStatusResponse {
  id : Double
  state : String
  context : String
  description : String
  target_url : String
  commit_sha : String
  app : StatusAppInfoResponse
  created_at : String
  updated_at : String
}

///|
#derive(ToJson)
priv struct CombinedStatusResponse {
  state : String
  sha : String
  total_count : Double
  statuses : Array[CommitStatusResponse]
}

///|
fn commit_status_json(
  item : @collaboration.CommitStatus,
) -> CommitStatusResponse {
  {
    id: item.id.to_double(),
    state: item.state,
    context: item.context,
    description: item.description,
    target_url: item.target_url,
    commit_sha: item.commit_sha,
    app: {
      id: item.app_id.to_double(),
      slug: item.app_slug,
      name: item.app_name,
    },
    created_at: item.created_at,
    updated_at: item.updated_at,
  }
}

///|
fn combined_status_state(items : Array[@collaboration.CommitStatus]) -> String {
  if items.is_empty() {
    return "pending"
  }
  if items.iter().any(s => s.state == "failure" || s.state == "error") {
    return "failure"
  }
  if items.iter().any(s => s.state == "pending") {
    return "pending"
  }
  "success"
}

///|
async fn read_commit_statuses_for_request(
  pool : @database.Database,
  req : @moonback.Request,
  repo : @domain.RepoId,
  sha : String,
) -> Array[@collaboration.CommitStatus] {
  let token = release_token(req).unwrap_or("")
  let actor = @identity.authenticate_access_token(pool, token, "read") catch {
    @domain.Unauthorized(_) =>
      return @collaboration.list_commit_statuses_for_app(pool, repo, token, sha)
    err => raise err
  }
  @collaboration.list_commit_statuses_for_user(pool, actor, repo, sha)
}

///|
let github_statuses_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.post(
    "/repos/:owner/:repo/statuses/:sha",
    release_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let sha = @web_context.required_param(req, "sha", "commit")
      let token = release_token(req).unwrap_or("")
      ignore(@collaboration.authenticate_status_app(pool, repo, token))
      let fields = @common.json_body(
        req,
        ["state", "context", "description", "target_url"],
        body_limit=16384,
      )
      let state : String = @common.field(fields, "state")
      let context : String = @common.field(fields, "context")
      let description : String = @common.field(
        fields,
        "description",
        fallback="",
      )
      let target_url : String = @common.field(fields, "target_url", fallback="")
      let created = @collaboration.publish_external_commit_status(
        pool,
        repo,
        token,
        sha,
        context,
        state,
        description~,
        target_url~,
      )
      res.send_json(ToJson::to_json(commit_status_json(created)), status=201, headers={
        "Cache-Control": "no-store",
      })
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/commits/:sha/statuses",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let sha = @web_context.required_param(req, "sha", "commit")
      let statuses = read_commit_statuses_for_request(pool, req, repo, sha)
      ToJson::to_json(statuses.map(commit_status_json))
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/commits/:sha/status",
    github_json_handler(req => {
      let repo = @web_context.repo_param(req)
      let sha = @web_context.required_param(req, "sha", "commit")
      let statuses = read_commit_statuses_for_request(pool, req, repo, sha)
      ToJson::to_json(CombinedStatusResponse::{
        state: combined_status_state(statuses),
        sha,
        total_count: statuses.length().to_double(),
        statuses: statuses.map(commit_status_json),
      })
    }),
  )
})
