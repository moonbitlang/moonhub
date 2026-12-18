///|
fn deployment_form_environment_id(form : Map[String, String]) -> Int64 raise {
  guard @protocol.parse_decimal(form.get("environment_id").unwrap_or(""))
    is Some(id) &&
    id > 0L else {
    raise @runtime.Conflict(
      "Environment form is out of date; review the current settings.",
    )
  }
  id
}

///|
pub let deployment_environments_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let assets = ctx.require(@web_context.asset_paths_key)
  async fn send_environment_settings(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    scope : @repository.RepositoryScope,
    status : Int32,
    error : String?,
    variable_draft : String?,
  ) -> Unit {
    let items = @runtime.list_deployment_environments(pool, actor, scope.repo)
    let manager = @identity.can_manage_team(pool, actor, scope.team_id)
    let base = @web_ui.repo_link(scope.repo) + "/settings/environments"
    let csrf = @web_context.request_form_token(
      req,
      "deployment-settings:" + scope.id.to_string(),
    )
    res.send_html(
      @web_ui.layout(
        "Deployment environments",
        assets,
        Html(b => {
          b <+
            "<section class=\"ssh-settings\"><h1>Deployment environments</h1><p>Jobs wait for required reviewers before starting. Variables are visible configuration; secrets are delivered after approval. Reruns retain saved variables and require a new review.</p>"
          if error is Some(message) {
            b <+ "\{@web_ui.form_error(message)}"
          }
          if variable_draft is Some(value) && manager {
            b <+
              "<div class=\"field\"><label for=\"unsaved-environment-variable\">Your unsaved variable value</label><textarea id=\"unsaved-environment-variable\" readonly rows=\"4\">\{value}</textarea></div>"
          }
          for item in items {
            let environment_id = item.id.to_string()
            b <+
              "<article class=\"ssh-key-item\"><h2>\{item.name}</h2><p>Reviewers: \{if item.reviewer_names.is_empty() { "No approval required" } else { item.reviewer_names.join(", ") }}</p>"
            if manager {
              b <+
                "<form method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"environment_id\" value=\"\{environment_id}\"><input type=\"hidden\" name=\"name\" value=\"\{item.name}\"><input type=\"hidden\" name=\"version\" value=\"\{item.version.to_string()}\"><label>Reviewers (usernames, separated by commas)<input name=\"reviewers\" value=\"\{item.reviewer_names.join(", ")}\"></label><button type=\"submit\">Save protection</button><button type=\"submit\" name=\"delete\" value=\"true\">Delete environment</button></form>"
            }
            for kind in ["variables", "secrets"] {
              b <+
                "<h3>\{if kind=="variables" {"Variables"} else {"Secrets"}}</h3>"
              let versions = if kind == "variables" {
                item.variable_versions
              } else {
                item.secrets
              }
              for name, version in versions {
                let value = if kind == "variables" {
                  item.variables.get(name).unwrap_or("")
                } else {
                  ""
                }
                if manager {
                  b <+
                    "<form method=\"post\" action=\"\{base}/\{item.name}/\{kind}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"environment_id\" value=\"\{environment_id}\"><input type=\"hidden\" name=\"version\" value=\"\{version.to_string()}\"><input type=\"hidden\" name=\"name\" value=\"\{name}\"><label>\{name}"
                  if kind == "secrets" {
                    b <+
                      "<input name=\"value\" type=\"password\" autocomplete=\"new-password\" aria-label=\"New value for \{name}\">"
                  } else {
                    b <+ "<textarea name=\"value\">\{value}</textarea>"
                  }
                  b <+
                    "</label><button type=\"submit\">Save value</button><button type=\"submit\" name=\"delete\" value=\"true\">Delete value</button></form>"
                } else {
                  b <+ "<p><strong>\{name}</strong> \{value}</p>"
                }
              }
              if manager {
                b <+
                  "<form method=\"post\" action=\"\{base}/\{item.name}/\{kind}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"environment_id\" value=\"\{environment_id}\"><input type=\"hidden\" name=\"version\" value=\"0\"><label>Name<input name=\"name\" required maxlength=\"100\"></label><label>Value"
                if kind == "secrets" {
                  b <+
                    "<input type=\"password\" name=\"value\" required autocomplete=\"new-password\">"
                } else {
                  b <+ "<textarea name=\"value\"></textarea>"
                }
                b <+
                  "</label><button type=\"submit\">Add \{if kind=="secrets" {"secret"}else{"variable"}}</button></form>"
              }
            }
            b <+ "</article>"
          }
          if manager {
            b <+
              "<h2>Add environment</h2><form method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"version\" value=\"0\"><label>Name<input name=\"name\" required maxlength=\"100\"></label><label>Reviewers (usernames, separated by commas)<input name=\"reviewers\"></label><button type=\"submit\">Add environment</button></form>"
          }
          b <+ "</section>"
        }),
        current_user=Some(actor),
        navigation=@web_ui.RepositoryNavigation(
          scope.repo,
          "variables",
          manager,
        ),
      ),
      status~,
      headers=@web_context.private_page_headers(),
    )
  }
  ctx.get("/:owner/:repo/settings/environments", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    send_environment_settings(req, res, actor, scope, 200, None, None)
  })
  ctx.post("/:owner/:repo/settings/environments", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = pipeline_scope(pool, actor, req)
    require_pipeline_manager(pool, actor, scope)
    let form = @web_context.protected_form(
      req,
      "deployment-settings:" + scope.id.to_string(),
    )
    try {
      let name = form.get("name").unwrap_or("").trim().to_owned()
      guard @protocol.parse_decimal(form.get("version").unwrap_or(""))
        is Some(version) else {
        raise @domain.BadRequest(message="Invalid environment version.")
      }
      if form.get("delete") == Some("true") {
        coordinator.delete_deployment_environment(
          actor,
          scope.repo,
          name,
          version,
          expected_environment_id=deployment_form_environment_id(form),
        )
      } else {
        let environment_id = if version > 0L {
          Some(deployment_form_environment_id(form))
        } else {
          None
        }
        let reviewers : Array[Int64] = []
        for value in form.get("reviewers").unwrap_or("").split(",") {
          if !value.trim().is_empty() {
            reviewers.push(
              (@identity.active_user_by_name(pool, value.trim().to_owned()) catch {
                @domain.NotFound(_) =>
                  raise @domain.BadRequest(
                    message="Reviewer '\{value.trim()}' was not found. Enter an active repository member's username.",
                  )
                err => raise err
              }).id.0,
            )
          }
        }
        coordinator.save_deployment_environment(
          actor,
          scope.repo,
          name,
          version,
          reviewers,
          expected_environment_id?=environment_id,
        )
      }
    } catch {
      @domain.BadRequest(message~) => {
        send_environment_settings(
          req,
          res,
          actor,
          scope,
          400,
          Some(message),
          None,
        )
        return
      }
      @runtime.Conflict(message) => {
        send_environment_settings(
          req,
          res,
          actor,
          scope,
          409,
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
        location=@web_ui.repo_link(scope.repo) + "/settings/environments",
      ),
    )
  })
  for kind in ["variables", "secrets"] {
    ctx.post("/:owner/:repo/settings/environments/:environment/" + kind, async fn(
      req,
      res,
    ) {
      let actor = @web_context.require_current_user(req)
      let scope = pipeline_scope(pool, actor, req)
      require_pipeline_manager(pool, actor, scope)
      let form = @web_context.protected_form(
        req,
        "deployment-settings:" + scope.id.to_string(),
        limit=163840,
      )
      let delete = form.get("delete") == Some("true")
      let variable_draft = if kind == "variables" && !delete {
        form.get("value")
      } else {
        None
      }
      try {
        guard @protocol.parse_decimal(form.get("version").unwrap_or(""))
          is Some(version) else {
          raise @domain.BadRequest(message="Invalid value version.")
        }
        @runtime.save_deployment_value(
          pool,
          actor,
          scope.repo,
          @web_context.required_param(req, "environment", "environment"),
          form.get("name").unwrap_or(""),
          if delete {
            None
          } else {
            Some(form.get("value").unwrap_or(""))
          },
          version,
          secret=kind == "secrets",
          expected_environment_id=deployment_form_environment_id(form),
        )
      } catch {
        @domain.BadRequest(message~) => {
          send_environment_settings(
            req,
            res,
            actor,
            scope,
            400,
            Some(message),
            variable_draft,
          )
          return
        }
        @runtime.Conflict(message) => {
          send_environment_settings(
            req,
            res,
            actor,
            scope,
            409,
            Some(message),
            variable_draft,
          )
          return
        }
        err => raise err
      }
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(
          location=@web_ui.repo_link(scope.repo) + "/settings/environments",
        ),
      )
    })
  }
})
