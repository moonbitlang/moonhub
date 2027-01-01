///|
fn pipeline_number(req : @moonback.Request) -> @runtime.RunNumber raise {
  @runtime.RunNumber::new(
    @web_context.positive_resource_number(
      @web_context.required_param(req, "number", "pipeline run"),
    ),
  )
}

///|
async fn pipeline_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  req : @moonback.Request,
) -> @repository.RepositoryScope {
  @repository.repository_scope(pool, actor, @web_context.repo_param(req))
}

///|
async fn require_pipeline_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
}

///|
fn parse_provider_access(
  scope : String,
  repositories : String,
) -> (@runtime.ProviderScope, Array[@domain.RepoId]) raise {
  let scope = @runtime.ProviderScope::parse(scope)
  let repos : Array[@domain.RepoId] = []
  if scope is @runtime.SelectedRepositories {
    for path in repositories.split(",") {
      let path = path.trim()
      if !path.is_empty() {
        repos.push(@domain.parse_transport_repo(path.to_owned()))
      }
    }
  }
  (scope, repos)
}

///|
pub let pipeline_pages_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let results = ctx.require(@web_context.pipeline_results_key)
  ctx.use_(pipeline_updates_module)
  ctx.use_(provider_config_module)
  ctx.use_(runner_groups_module)
  ctx.get("/:owner/:repo/actions/runs/:run/artifacts/:artifact", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let run_id = @v1.RunId::new(
      @web_context.positive_resource_number(
        @web_context.required_param(req, "run", "run"),
      ),
    )
    let blob = results.user_artifact(
      root,
      actor,
      repo,
      run_id,
      @web_context.positive_resource_number(
        @web_context.required_param(req, "artifact", "artifact"),
      ),
    )
    let authorize = () => {
      ignore(results.user_artifact(root, actor, repo, run_id, blob.id))
    }
    blob.with_reader(reader => {
      // The bounded download queue and remote open can outlive authorization.
      // Recheck before sending headers as well as between streamed chunks.
      authorize()
      let writer = @async.with_timeout(30000, () => {
        res.respond(headers={
          "Content-Type": "application/zip",
          "Content-Length": blob.size.to_string(),
          "Content-Disposition": "attachment; filename=artifact.zip",
          "Cache-Control": "private, no-store",
          "X-Content-Type-Options": "nosniff",
        })
      })
      @web_context.stream_artifact(() => reader.read(), writer, authorize)
    })
  })
  ctx.get("/-/admin/pipelines/providers", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    res.send_html(
      render_provider_admin(
        assets,
        actor,
        coordinator.list_providers(actor),
        @web_context.request_form_token(req, "pipeline-providers"),
        None,
        None,
        labels_saved=req.query().get("labels_saved") == Some("1"),
        scope_saved=req.query().get("scope_saved") == Some("1"),
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/-/admin/pipelines/providers", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, "pipeline-providers")
    let name = form.get("name").unwrap_or("").trim().to_owned()
    let labels = form
      .get("labels")
      .unwrap_or("")
      .split(",")
      .filter(label => !label.trim().is_empty())
      .map(label => label.trim().to_owned())
      .collect()
    let token = @identity.random_hex(32)
    try {
      let (scope, repositories) = parse_provider_access(
        form.get("scope").unwrap_or("selected"),
        form.get("repositories").unwrap_or(""),
      )
      ignore(
        coordinator.create_provider(
          actor,
          name,
          token,
          labels,
          repositories,
          scope~,
        ),
      )
    } catch {
      @domain.BadRequest(message~)
      | @domain.NotFound(message~)
      | @runtime.Conflict(message) => {
        res.send_html(
          render_provider_admin(
            assets,
            actor,
            coordinator.list_providers(actor),
            @web_context.request_form_token(req, "pipeline-providers"),
            None,
            Some(message),
            registration={
              "name": name,
              "labels": form.get("labels").unwrap_or(""),
              "scope": form.get("scope").unwrap_or("selected"),
              "repositories": form.get("repositories").unwrap_or(""),
            },
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_html(
      render_provider_admin(
        assets,
        actor,
        coordinator.list_providers(actor),
        @web_context.request_form_token(req, "pipeline-providers"),
        Some(token),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get("/-/admin/pipelines/providers/:id/labels", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    let provider = coordinator.require_active_provider(actor, id)
    res.send_html(
      render_provider_labels(
        assets,
        actor,
        provider,
        @web_context.request_form_token(req, "pipeline-providers"),
        provider.labels.join(","),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get("/-/admin/pipelines/providers/:id/access", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    let provider = coordinator.require_active_provider(actor, id)
    res.send_html(
      render_provider_access(
        assets,
        actor,
        provider,
        @web_context.request_form_token(req, "pipeline-providers"),
        provider.scope.value(),
        provider.repositories.join(","),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/-/admin/pipelines/providers/:id/access", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, "pipeline-providers")
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    let provider = coordinator.require_active_provider(actor, id)
    let scope_value = form.get("scope").unwrap_or("")
    let repositories_value = form.get("repositories").unwrap_or("")
    try {
      let (scope, repositories) = parse_provider_access(
        scope_value, repositories_value,
      )
      coordinator.set_provider_scope(actor, id, scope, repositories)
    } catch {
      @domain.BadRequest(message~) | @domain.NotFound(message~) => {
        res.send_html(
          render_provider_access(
            assets,
            actor,
            provider,
            @web_context.request_form_token(req, "pipeline-providers"),
            scope_value,
            repositories_value,
            Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/-/admin/pipelines/providers?scope_saved=1",
      ),
    )
  })
  ctx.post("/-/admin/pipelines/providers/:id/labels", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, "pipeline-providers")
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    let provider = coordinator.require_active_provider(actor, id)
    let value = form.get("labels").unwrap_or("")
    let labels = value
      .split(",")
      .map(label => label.trim().to_owned())
      .collect()
    coordinator.set_provider_labels(actor, id, labels) catch {
      @domain.BadRequest(message~) => {
        res.send_html(
          render_provider_labels(
            assets,
            actor,
            provider,
            @web_context.request_form_token(req, "pipeline-providers"),
            value,
            Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/-/admin/pipelines/providers?labels_saved=1",
      ),
    )
  })
  ctx.post("/-/admin/pipelines/providers/:id/pause", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, "pipeline-providers")
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    coordinator.set_provider_paused(actor, id, form.get("paused") == Some("1"))
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/-/admin/pipelines/providers",
      ),
    )
  })
  ctx.post("/-/admin/pipelines/providers/:id/revoke", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    ignore(@web_context.protected_form(req, "pipeline-providers"))
    let id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "provider"),
    )
    coordinator.revoke_provider(actor, id)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/-/admin/pipelines/providers",
      ),
    )
  })
  ctx.get("/:owner/:repo/pipelines", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    let manager = @identity.can_manage_team(pool, actor, scope.team_id)
    let tab = req.query().get("tab").unwrap_or("runs")
    guard ["runs", "events", "variables", "settings"].contains(tab) else {
      raise @domain.BadRequest(message="invalid pipeline tab")
    }
    if tab == "settings" {
      require_pipeline_manager(pool, actor, scope)
    }
    let page = @web_context.positive_resource_number(
      req.query().get("page").unwrap_or("1"),
    )
    let status = req.query().get("status").unwrap_or("")
    let branch = req.query().get("branch").unwrap_or("")
    let workflow = req.query().get("workflow").unwrap_or("")
    res.send_html(
      render_pipeline_list(
        assets,
        actor,
        scope,
        if tab == "runs" {
          @runtime.list_runs(
            pool,
            actor,
            scope.repo,
            page~,
            status~,
            branch~,
            workflow~,
          )
        } else {
          []
        },
        workflows=if tab == "runs" {
          @pipeline.list_default_branch_workflows(pool, root, actor, scope.repo) catch {
            _ => []
          }
        } else {
          []
        },
        manager,
        if tab == "settings" {
          @repository.pipeline_push_enabled(pool, actor, scope.repo)
        } else {
          false
        },
        fork_pr_check_policy=if tab == "settings" {
          @repository.fork_pr_check_policy(pool, actor, scope.repo)
        } else {
          "disabled"
        },
        @web_context.request_form_token(req, "pipelines:settings"),
        if tab == "events" {
          @runtime.list_trigger_events(pool, actor, scope.repo)
        } else {
          []
        },
        tab,
        variables=if tab == "variables" {
          @runtime.list_variables(pool, actor, scope.repo)
        } else {
          []
        },
        page,
        status,
        branch,
        workflow,
        req.query().get("saved") == Some("1"),
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/pipelines/settings", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    require_pipeline_manager(pool, actor, scope)
    let form = @web_context.protected_form(req, "pipelines:settings")
    @repository.set_pipeline_push_enabled(
      pool,
      root,
      actor,
      scope.repo,
      form.get("push_enabled") == Some("1"),
    )
    if form.get("fork_pr_check_policy") is Some(policy) {
      @repository.set_fork_pr_check_policy(
        pool,
        root,
        actor,
        scope.repo,
        policy,
      )
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location=@web_ui.repo_link(scope.repo) +
          "/pipelines?tab=settings&saved=1",
      ),
    )
  })
  ctx.get("/:owner/:repo/pipelines/new", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    require_pipeline_manager(pool, actor, scope)
    res.send_html(
      render_pipeline_form(
        assets,
        actor,
        scope,
        @web_context.request_form_token(req, "pipelines:create"),
        @pipeline.dispatch_choices(
          pool,
          root,
          actor,
          scope.repo,
          req.query().get("branch").unwrap_or(""),
        ),
        req.query().get("workflow").unwrap_or(""),
        Map([]),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/pipelines", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    require_pipeline_manager(pool, actor, scope)
    // Percent encoding may triple the bounded dispatch input JSON size.
    let form = @web_context.protected_form(
      req,
      "pipelines:create",
      limit=212992,
    )
    let branch = form.get("branch").unwrap_or("").trim().to_owned()
    let workflow = form.get("workflow").unwrap_or("").trim().to_owned()
    let inputs : Map[String, Json] = Map([])
    let values : Map[String, String] = Map([])
    values["__job"] = form.get("job").unwrap_or("")
    for key, value in form {
      if key.strip_prefix("input:") is Some(name) {
        inputs[name.to_owned()] = Json(value)
        values[name.to_owned()] = value
      }
    }
    let run = @pipeline.create_run(
      pool,
      root,
      actor,
      scope.repo,
      branch,
      workflow,
      inputs=Some(
        @dispatch.DispatchInputs::decode(Json(inputs)) catch {
          @dispatch.InvalidDispatch(message) =>
            raise @domain.BadRequest(message~)
        },
      ),
      jobs=if form.get("job").unwrap_or("") is "" {
        None
      } else {
        Some(@dispatch.SelectedJobs::decode([form.get("job").unwrap()]))
      },
    ) catch {
      @domain.BadRequest(message~) => {
        res.send_html(
          render_pipeline_form(
            assets,
            actor,
            scope,
            @web_context.request_form_token(req, "pipelines:create"),
            @pipeline.dispatch_choices(pool, root, actor, scope.repo, branch) catch {
              @domain.BadRequest(_) => {
                let current = @pipeline.dispatch_choices(
                  pool,
                  root,
                  actor,
                  scope.repo,
                  "",
                )
                { ..current, branch, commit: "", workflows: [], }
              }
              err => raise err
            },
            workflow,
            values,
            Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location=@web_ui.repo_link(scope.repo) +
          "/pipelines/" +
          run.number.to_string(),
      ),
    )
  })
  async fn send_run_detail(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    scope : @repository.RepositoryScope,
    number : @runtime.RunNumber,
    status : Int32,
    rerun_error : String?,
    deployment_error : String?,
  ) -> Unit {
    let run = @runtime.get_run(pool, actor, scope.repo, number)
    let jobs = @runtime.list_jobs(pool, actor, scope.repo, number)
    let reasons = coordinator.queue_reasons(actor, scope.repo, number)
    let display = coordinator.read_display(actor, scope.repo, number)
    let pages : Array[PipelineJobPage] = []
    for job in jobs {
      if job.attempt_id is Some(attempt_id) {
        pages.push({
          job,
          display: display.jobs
          .iter()
          .find_first(item => item.id == job.id.to_string())
          .unwrap(),
          report: coordinator.read_report(actor, scope.repo, number, attempt_id),
          logs: Some(
            coordinator.read_log_page(actor, scope.repo, number, attempt_id),
          ),
          reason: reasons.get(job.job_key),
        })
      } else {
        pages.push({
          job,
          display: display.jobs
          .iter()
          .find_first(item => item.id == job.id.to_string())
          .unwrap(),
          report: { revision: 0, entries: [], truncated: false, },
          logs: None,
          reason: reasons.get(job.job_key),
        })
      }
    }
    let manager = @identity.can_manage_team(pool, actor, scope.team_id)
    let merge = @runtime.merge_check_context(pool, actor, scope.repo, number)
    let rerun_change = if manager &&
      merge is Some(_) &&
      run.state is Completed(_) {
      coordinator
      .rerun_environment_changes(actor, scope.repo, [number])
      .get(number)
    } else {
      None
    }
    res.send_html(
      render_pipeline_detail(
        assets,
        actor,
        scope,
        run,
        display,
        pages,
        manager,
        @web_context.request_form_token(req, "pipelines:" + run.id.to_string()),
        merge,
        deployments=@runtime.job_deployments(pool, actor, scope.repo, number),
        attempts=@runtime.run_attempts(pool, actor, scope.repo, number),
        environments=coordinator.job_environments(actor, scope.repo, number),
        selected=req.query().get("job").unwrap_or(""),
        selected_step=req.query().get("step").unwrap_or(""),
        rerun_error~,
        rerun_change~,
        deployment_error~,
      ),
      status~,
      headers=@web_context.private_page_headers(),
    )
  }
  ctx.get("/:owner/:repo/pipelines/:number", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    send_run_detail(
      req,
      res,
      actor,
      scope,
      pipeline_number(req),
      200,
      None,
      None,
    )
  })
  ctx.post("/:owner/:repo/pipelines/:number/cancel", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    let number = pipeline_number(req)
    let run = @runtime.get_run(pool, actor, scope.repo, number)
    ignore(@web_context.protected_form(req, "pipelines:" + run.id.to_string()))
    coordinator.cancel_run(actor, scope.repo, number)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location=@web_ui.repo_link(scope.repo) +
          "/pipelines/" +
          number.to_string(),
      ),
    )
  })
  ctx.post("/:owner/:repo/pipelines/:number/rerun", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    let number = pipeline_number(req)
    let run = @runtime.get_run(pool, actor, scope.repo, number)
    let form = @web_context.protected_form(
      req,
      "pipelines:" + run.id.to_string(),
    )
    let rerun = @pipeline.rerun_run(
      pool,
      root,
      actor,
      scope.repo,
      number,
      selection=match
        (
          form.get("failed_only") == Some("true"),
          form.get("use_saved_runner") == Some("true"),
        ) {
        (true, true) =>
          raise @domain.BadRequest(
            message="Using a saved runner image requires a full merge request check rerun.",
          )
        (true, false) => FailedJobs
        (false, true) => AllJobsOnSavedRunner
        (false, false) => AllJobs
      },
    ) catch {
      @domain.BadRequest(message~) => {
        send_run_detail(
          req,
          res,
          actor,
          scope,
          number,
          400,
          Some(message),
          None,
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location=@web_ui.repo_link(scope.repo) +
          "/pipelines/" +
          rerun.number.to_string(),
      ),
    )
  })
  ctx.post("/:owner/:repo/pipelines/:number/rerun-for-mr", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    let form = @web_context.protected_form(req, "merge-requests")
    let mr_number = @web_context.positive_resource_number(
      form.get("merge_request").unwrap_or(""),
    )
    let number = pipeline_number(req)
    let query = @runtime.merge_check_context(pool, actor, scope.repo, number)
      .map(context => {
        "?tab=discussion&base_sha=\{context.merge_base_sha}&head_sha=\{context.source_sha}&target=\{@web_context.url_escape_path(context.target_branch)}&target_sha=\{context.target_sha}#pr-checks"
      })
      .unwrap_or("?tab=discussion#pr-checks")
    ignore(
      @pipeline.rerun_run(
        pool,
        root,
        actor,
        scope.repo,
        number,
        expected_mr=Some(mr_number),
        selection=if form.get("use_saved_runner") == Some("true") {
          AllJobsOnSavedRunner
        } else {
          AllJobs
        },
      ),
    ) catch {
      @domain.BadRequest(message~) => {
        send_run_detail(
          req,
          res,
          actor,
          scope,
          number,
          400,
          Some(message),
          None,
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(scope.repo)}/merge-requests/\{mr_number}\{query}",
      ),
    )
  })
  ctx.post("/:owner/:repo/pipelines/:number/deployments/:job", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    let number = pipeline_number(req)
    let run = @runtime.get_run(pool, actor, scope.repo, number)
    let form = @web_context.protected_form(
      req,
      "pipelines:" + run.id.to_string(),
    )
    coordinator.review_deployment(
      actor,
      scope.repo,
      number,
      @runtime.JobId::new(
        @web_context.positive_resource_number(
          @web_context.required_param(req, "job", "job"),
        ),
      ),
      @web_context.positive_resource_number(
        form.get("environment_id").unwrap_or(""),
      ),
      @web_context.positive_resource_number(
        form.get("policy_version").unwrap_or(""),
      ),
      form.get("decision").unwrap_or(""),
    ) catch {
      @domain.BadRequest(message~) => {
        send_run_detail(
          req,
          res,
          actor,
          scope,
          number,
          400,
          None,
          Some(message),
        )
        return
      }
      @runtime.Conflict(message) => {
        send_run_detail(
          req,
          res,
          actor,
          scope,
          number,
          409,
          None,
          Some(message),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location=@web_ui.repo_link(scope.repo) +
          "/pipelines/" +
          number.to_string(),
      ),
    )
  })
})
