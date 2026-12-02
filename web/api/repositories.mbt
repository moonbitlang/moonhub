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
