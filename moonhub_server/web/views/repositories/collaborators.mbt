///|
pub let collaborators_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.get("/:owner/:repo/settings/access", async fn(req, res) {
    let _ = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    res.send_void(
      status=308,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/settings/collaborators",
      ),
    )
  })
  ctx.get("/:owner/:repo/settings/collaborators", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.require_collaborator_manager(pool, actor, repo)
    let collaborators = @repository.list_repository_collaborators(
      pool, actor, repo,
    )
    let org_teams = @identity.list_repository_org_teams(pool, scope.id)
    let notice = match req.query().get("notice") {
      Some("saved") => Some("Collaborator access saved.")
      Some("removed") => Some("Collaborator removed.")
      _ => None
    }
    res.send_html(
      render_collaborators(
        assets,
        actor,
        repo,
        collaborators,
        @web_context.request_form_token(req, "collaborators:\{scope.id}"),
        org_teams~,
        notice~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/settings/collaborators", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.require_collaborator_manager(pool, actor, repo)
    let token_scope = "collaborators:\{scope.id}"
    let form = @web_context.protected_form(req, token_scope)
    let username = form.get("username").unwrap_or("").trim().to_owned()
    let role = form.get("role").unwrap_or("read").trim().to_lower().to_owned()
    let failure = try {
      ignore(
        @repository.upsert_repository_collaborator(
          pool, actor, repo, username, role,
        ),
      )
      None
    } catch {
      @domain.BadRequest(message~) => Some((400, message))
      @domain.NotFound(message~) => Some((404, message))
      err => raise err
    }
    if failure is Some((status, message)) {
      let collaborators = @repository.list_repository_collaborators(
        pool, actor, repo,
      )
      let org_teams = @identity.list_repository_org_teams(pool, scope.id)
      res.send_html(
        render_collaborators(
          assets,
          actor,
          repo,
          collaborators,
          @web_context.request_form_token(req, token_scope),
          org_teams~,
          username~,
          role~,
          error=Some(message),
        ),
        status~,
        headers=@web_context.private_page_headers(),
      )
      return
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/settings/collaborators?notice=saved",
      ),
    )
  })
  ctx.post("/:owner/:repo/settings/collaborators/:username/remove", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.require_collaborator_manager(pool, actor, repo)
    let _ = @web_context.protected_form(req, "collaborators:\{scope.id}")
    let username = @web_context.required_param(req, "username", "collaborator")
    @repository.remove_repository_collaborator(pool, actor, repo, username)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/settings/collaborators?notice=removed",
      ),
    )
  })
})
