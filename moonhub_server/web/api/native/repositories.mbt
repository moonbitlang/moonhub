///|
let repositories_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let addresses = ctx.require(@web_context.config_ssh_addresses)
  let https_origin = ctx
    .config()
    .get_custom(@web_context.git_https_origin_key)
    .unwrap_or(None)
  ctx.get(
    "/repos",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let (items, has_more) = @repository.list_accessible_repositories(
        pool,
        actor,
        req.query().get("namespace"),
        @common.page(req),
      )
      @v1.PageResponse::{ items: items.map(repo => repo.path()), has_more, }
    }),
  )
  ctx.post(
    "/repos",
    api_handler(req => {
      let write_token = api_bearer_token(req)
      let actor = @identity.authenticate_access_token(
        pool, write_token, "write",
      )
      let body : @v1.CreateRepositoryRequest = read_request(req)
      @commands.create_repository(
        pool,
        root,
        actor,
        addresses,
        write_token,
        body,
        https_origin?,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo",
    api_handler(req => {
      let (actor, repo, bound) = repository_api_token(pool, req, "read")
      @repository.repository_details(
        pool,
        root,
        actor,
        repo,
        addresses,
        expected_id?=bound,
        https_origin?,
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/visibility",
    api_handler(req => {
      let write_token = api_bearer_token(req)
      let actor = @identity.authenticate_access_token(
        pool, write_token, "write",
      )
      let repo = @web_context.repo_param(req)
      let body : @v1.SetRepositoryVisibilityRequest = read_request(req)
      @repository.set_repository_visibility(
        pool,
        root,
        actor,
        repo,
        body.visibility,
        addresses,
        write_token~,
        https_origin?,
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/access-tokens",
    api_handler(req => {
      let token = api_bearer_token(req)
      let repo = @web_context.repo_param(req)
      let body : @v1.CreateRepositoryToken = read_request(req, body_limit=4096)
      let permission = match body.permission {
        Read => "read"
        Write => "write"
      }
      let issued = @identity.issue_repository_token(
        pool,
        token,
        repo,
        body.name,
        permission,
        body.minutes.0,
      )
      @v1.IssuedRepositoryToken::{
        id: @v1.ResourceId::new(issued.id),
        token: issued.token,
        repository: repo.path(),
        permission: body.permission,
        expires_at: @dto.timestamp(issued.expires_at),
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/collaborators",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let items = @repository.list_repository_collaborators(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      { "items": Json::array(items.map(ToJson::to_json)) }
    }),
  )
  ctx.add_route(
    Put,
    "/repos/:owner/:repo/collaborators/:username",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let username = req.params["username"].to_owned()
      let body = @common.json_body(req, ["role"], body_limit=4096)
      let role = @common.field(body, "role")
      ToJson::to_json(
        @repository.upsert_repository_collaborator(
          pool,
          actor,
          @web_context.repo_param(req),
          username,
          role,
        ),
      )
    }),
  )
  ctx.add_route(
    Delete,
    "/repos/:owner/:repo/collaborators/:username",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let username = req.params["username"].to_owned()
      @repository.remove_repository_collaborator(
        pool,
        actor,
        @web_context.repo_param(req),
        username,
      )
      ({ "ok": true } : Json)
    }),
  )
  let protection = "/repos/:owner/:repo/branch-protection"
  ctx.get(
    protection,
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      @v1.ListResponse::{
        items: @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_response,
        ),
      }
    }),
  )
  for protect in [true, false] {
    ctx.add_route(
      if protect {
        Post
      } else {
        Delete
      },
      protection,
      api_handler(req => {
        let write_token = api_bearer_token(req)
        let actor = @identity.authenticate_access_token(
          pool, write_token, "write",
        )
        let scope = @repository.repository_scope(
          pool,
          actor,
          @web_context.repo_param(req),
        )
        let branch = branch_protection_target(req.search)
        let input = if protect { Some(read_request(req)) } else { None }
        @commands.protect_branch(
          pool, root, actor, scope, branch, write_token, input,
        )
      }),
    )
  }
  ctx.get(
    "/repos/:owner/:repo/merge-queue",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let branch = branch_protection_target(req.search)
      @v1.MergeQueue::{
        branch,
        items: @collaboration.merge_queue_items(
          pool,
          scope,
          Some(actor),
          branch,
        ),
      }
    }),
  )
  for kind in ["branches", "tree", "file", "commits"] {
    ctx.get(
      "/repos/:owner/:repo/" + kind,
      api_handler(req => {
        let (actor, scope, _) = repository_api_actor(pool, req, "read")
        let query = req.query()
        let revision = query.get("ref")
        let path = query.get("path").unwrap_or("")
        let request : @repository.ContentRequest = match kind {
          "branches" => Branches(@common.page(req))
          "tree" => Tree(revision, path, @common.page(req))
          "file" => File(revision, path)
          _ => Log(revision, @common.page(req))
        }
        @repository.read_repository_content(pool, root, actor, scope, request)
      }),
    )
  }
})

///|
fn branch_protection_target(search : StringView?) -> String raise {
  guard search is Some(query) &&
    !query.contains("&") &&
    query.strip_prefix("branch=") is Some(encoded) else {
    raise @domain.BadRequest(
      message="exactly one branch query parameter is required",
    )
  }
  // General query parsing can replace invalid UTF-8 with a valid ref character.
  let encoded = encoded.to_owned().replace_all(old="+", new=" ")
  let branch = @utf8.decode(@percent.decode_to_bytes(encoded)) catch {
    _ => raise @domain.BadRequest(message="invalid branch query encoding")
  }
  guard !branch.contains_char('\u{0}') else {
    raise @domain.BadRequest(message="invalid branch query encoding")
  }
  branch
}
