///|
let repositories_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let addresses = ctx.require(@web_context.config_ssh_addresses)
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
      { "items": items.map(repo => repo.path()), "has_more": has_more }
    }),
  )
  ctx.post(
    "/repos",
    api_handler(req => {
      let write_token = api_bearer_token(req)
      let actor = @identity.authenticate_access_token(
        pool, write_token, "write",
      )
      let body = api_body(req, ["owner", "name", "visibility"])
      let repo : @domain.RepoId = {
        owner: @common.field(body, "owner"),
        name: @common.field(body, "name"),
      }
      @dto.repository_json(
        @repository.create_empty_repository(
          pool,
          root,
          actor,
          repo,
          @common.field(body, "visibility", fallback="private"),
          addresses,
          write_token~,
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo",
    api_handler(req => {
      let (actor, repo, bound) = repository_api_token(pool, req, "read")
      @dto.repository_json(
        @repository.repository_details(
          pool,
          root,
          actor,
          repo,
          addresses,
          expected_id?=bound,
        ),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/access-tokens",
    api_handler(req => {
      let token = api_bearer_token(req)
      let repo = @web_context.repo_param(req)
      let body = api_body(
        req,
        ["name", "permission", "minutes"],
        body_limit=4096,
      )
      let permission = @common.field(body, "permission")
      let issued = @identity.issue_repository_token(
        pool,
        token,
        repo,
        @common.field(body, "name"),
        permission,
        @common.number(@common.field(body, "minutes")),
      )
      {
        "id": issued.id.to_string(),
        "token": issued.token,
        "repository": repo.path(),
        "permission": permission,
        "expires_at": issued.expires_at,
      }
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
        let fields = if protect {
          api_body(req, [
            "required_approvals", "allow_self_approval", "required_checks", "merge_queue",
          ])
        } else {
          Map([])
        }
        let (approvals, self_approval, checks, merge_queue) = if protect {
          @dto.branch_rule_requirements(fields)
        } else {
          (0L, false, [], None)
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
          merge_queue~,
          preserve_merge_queue=!fields.contains("merge_queue"),
          write_token~,
        )
        { "branch": branch, "protected": protect }
      }),
    )
  }
  ctx.get(
    "/repos/:owner/:repo/merge-queue",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let branch = branch_protection_target(req.search)
      @dto.merge_queue_json(
        branch,
        @collaboration.merge_queue_items(pool, scope, Some(actor), branch),
      )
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
