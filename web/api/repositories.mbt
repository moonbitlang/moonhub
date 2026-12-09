///|
pub let repositories_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let addresses = ctx.require(@web_context.config_ssh_addresses)
  ctx.post(
    "/repos",
    api_handler(req => {
      let write_token = api_bearer_token(req)
      let actor = @identity.authenticate_access_token(
        pool, write_token, "write",
      )
      let body = api_body(req, ["owner", "name", "visibility"])
      let repo : @domain.RepoId = {
        owner: field(body, "owner"),
        name: field(body, "name"),
      }
      @dto.repository_json(
        @repository.create_empty_repository(
          pool,
          root,
          actor,
          repo,
          field(body, "visibility", fallback="private"),
          addresses,
          write_token~,
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let repo = @web_context.repo_param(req)
      @dto.repository_json(
        @repository.repository_details(pool, root, actor, repo, addresses),
      )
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
      {
        "items": @collaboration.managed_branch_rules(pool, actor, scope).map(
          @dto.branch_rule_json,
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
        let actor = api_actor(pool, req, "write")
        let scope = @repository.repository_scope(
          pool,
          actor,
          @web_context.repo_param(req),
        )
        guard req.query().get("branch") is Some(branch) else {
          raise @domain.BadRequest(message="branch query parameter is required")
        }
        let (approvals, self_approval, checks) = if protect {
          @dto.branch_rule_requirements(
            api_body(req, [
              "required_approvals", "allow_self_approval", "required_checks",
            ]),
          )
        } else {
          (0L, false, [])
        }
        @collaboration.change_branch_rule(
          pool,
          root,
          actor,
          scope,
          branch,
          protect,
          approvals,
          allow_self_approval=self_approval,
          checks~,
        )
        { "branch": branch, "protected": protect }
      }),
    )
  }
  for kind in ["branches", "tree", "file", "commits"] {
    ctx.get(
      "/repos/:owner/:repo/" + kind,
      api_handler(req => {
        let actor = api_actor(pool, req, "read")
        let repo = @web_context.repo_param(req)
        let query = req.query()
        let revision = query.get("ref")
        let path = query.get("path").unwrap_or("")
        let request : @repository.ContentRequest = match kind {
          "branches" => Branches(page(req))
          "tree" => Tree(revision, path, page(req))
          "file" => File(revision, path)
          _ => Log(revision, page(req))
        }
        @repository.read_repository_content(pool, root, actor, repo, request)
      }),
    )
  }
})
