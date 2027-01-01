///|
pub using @queries {type RepositorySecret, type TeamSecret}

///|
fn require_org_id(team : @identity.TeamSummary) -> Int64 raise {
  guard team.kind == "org" && team.organization_id is Some(org_id) else {
    raise @domain.BadRequest(message="organization required")
  }
  org_id
}

///|
pub async fn list_team_secrets(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Array[TeamSecret] {
  let org_id = require_org_id(team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  @queries.list_team_secrets(pool, org_id)
}

///|
pub async fn save_org_secret(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
  value : String?,
  version : Int64,
  visibility~ : String = "all",
  repositories~ : Array[String] = [],
  branch~ : String = "",
  workflow_path~ : String = "",
) -> TeamSecret {
  let org_id = require_org_id(team)
  guard @workflow.valid_secret_name(name) && version >= 0L else {
    raise @domain.BadRequest(
      message="Use a secret name containing letters, numbers and underscores, without a reserved prefix or leading number.",
    )
  }
  let name = name.to_upper()
  if value is Some(value) {
    guard !value.is_empty() &&
      !value.contains("\u{0000}") &&
      @utf8.encode(value).length() <= 16384 else {
      raise @domain.BadRequest(
        message="Secret values must contain 1 to 16,384 UTF-8 bytes and no NUL characters.",
      )
    }
  }
  let vis = visibility.trim().to_lower().to_owned()
  guard vis == "all" || vis == "selected" else {
    raise @domain.BadRequest(
      message="Organization secret visibility must be all or selected.",
    )
  }
  let branch = branch.trim().to_owned()
  guard !branch.contains("\u{0000}") && branch.length() <= 255 else {
    raise @domain.BadRequest(message="Invalid branch restriction.")
  }
  let workflow_path = workflow_path.trim().to_owned()
  if !workflow_path.is_empty() {
    validate_workflow_path(workflow_path)
  }
  let unique_repos : Array[String] = []
  let seen_repos : Map[String, Unit] = Map([])
  for raw in repositories {
    let repo_name = raw.trim().to_owned()
    if !repo_name.is_empty() && !seen_repos.contains(repo_name) {
      seen_repos[repo_name] = ()
      unique_repos.push(repo_name)
    }
  }
  unique_repos.sort_by((a, b) => a.lexical_compare(b))
  if vis == "all" && !unique_repos.is_empty() {
    raise @domain.BadRequest(
      message="Repository selection requires visibility=selected.",
    )
  }
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    let existing = @queries.find_team_secret(tx, org_id, name)
    if existing is Some(existing) {
      guard (existing.version : Int64) == version else {
        raise Conflict("Secret changed. Reload its settings before saving.")
      }
    } else {
      guard version == 0L else {
        raise Conflict("Secret was deleted. Reload its settings before saving.")
      }
      guard value is Some(_) else {
        raise @domain.BadRequest(message="Enter a value for the new secret.")
      }
      let count : Int64 = @queries.team_secret_count(tx, org_id)
      guard count < 64L else {
        raise @domain.BadRequest(
          message="Each organization supports at most 64 shared secrets.",
        )
      }
    }
    let repository_ids : Array[@domain.RepositoryId] = []
    let repository_names : Array[String] = []
    if vis == "selected" {
      for repo_name in unique_repos {
        guard @queries.find_org_secret_repository_tx(tx, org_id, repo_name)
          is Some((repo_id, canonical_name)) else {
          raise @domain.BadRequest(
            message="Repository \{repo_name} was not found in this organization.",
          )
        }
        repository_ids.push(repo_id)
        repository_names.push(canonical_name)
      }
    }
    let saved_value = value.unwrap_or_else(() => existing.unwrap().value)
    guard @queries.save_team_secret(
        tx,
        org_id,
        name,
        saved_value,
        version,
        visibility=vis,
        branch~,
        workflow_path~,
        repository_ids~,
        repository_names~,
      )
      is Some(saved) else {
      raise Conflict("Secret changed. Reload its settings before saving.")
    }
    saved
  })
}

///|
pub async fn save_team_secret(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
  value : String,
  version : Int64,
  visibility~ : String = "all",
  repositories~ : Array[String] = [],
  branch~ : String = "",
  workflow_path~ : String = "",
) -> TeamSecret {
  save_org_secret(
    pool,
    actor,
    team,
    name,
    Some(value),
    version,
    visibility~,
    repositories~,
    branch~,
    workflow_path~,
  )
}

///|
pub async fn delete_team_secret(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
  version : Int64,
) -> Unit {
  let org_id = require_org_id(team)
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.delete_team_secret(tx, org_id, name.to_upper(), version) == 1 else {
      raise Conflict(
        "Secret changed or was deleted. Reload its settings before deleting.",
      )
    }
  })
}

///|
pub async fn list_secrets(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[RepositorySecret] {
  let scope = require_run_author(pool, actor, repo)
  @queries.list_secrets(pool, scope.id)
}

///|
pub async fn save_secret(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  name : String,
  value : String?,
  branch : String,
  workflow_path : String,
  version : Int64,
) -> RepositorySecret {
  ignore(require_run_author(pool, actor, scope.repo))
  guard @workflow.valid_secret_name(name) && version >= 0L else {
    raise @domain.BadRequest(
      message="Use a secret name containing letters, numbers and underscores, without a reserved prefix or leading number.",
    )
  }
  let name = name.to_upper()
  if value is Some(value) {
    guard !value.is_empty() &&
      !value.contains("\u{0000}") &&
      @utf8.encode(value).length() <= 16384 else {
      raise @domain.BadRequest(
        message="Secret values must contain 1 to 16,384 UTF-8 bytes and no NUL characters.",
      )
    }
  }
  validate_workflow_path(workflow_path)
  @repository.with_repository_write(pool, root, actor, scope, (_, dir) => {
    ignore(require_run_author(pool, actor, scope.repo))
    ignore(@gitops.branch_sha(dir, branch)) catch {
      @gitops.Failure(_) =>
        raise @domain.BadRequest(
          message="Choose an existing branch for this secret.",
        )
      err => raise err
    }
    pool.with_transaction(tx => {
      authorize_config_write(tx, actor, scope, Values)
      let existing = @queries.find_secret(tx, scope.id, name)

      if existing is Some(existing) {
        guard (existing.version : Int64) == version else {
          raise Conflict("Secret changed. Reload its settings before saving.")
        }
      } else {
        guard version == 0L else {
          raise Conflict(
            "Secret was deleted. Reload its settings before saving.",
          )
        }
        guard value is Some(_) else {
          raise @domain.BadRequest(message="Enter a value for the new secret.")
        }
        let count : Int64 = @queries.secret_count(tx, scope.id)

        guard count < 64L else {
          raise @domain.BadRequest(
            message="Each repository supports at most 64 secrets.",
          )
        }
      }
      let saved_value = value.unwrap_or_else(() => existing.unwrap().value)
      // The database-generated revision survives deletion/recreation of a name.
      guard @queries.save_secret(
          tx,
          scope.id,
          name,
          saved_value,
          branch,
          workflow_path,
          version,
        )
        is Some(saved) else {
        raise Conflict("Secret changed. Reload its settings before saving.")
      }

      @repo_db.record_audit(tx, scope.id, actor.id, "secret_saved", name)

      saved
    })
  })
}

///|
pub async fn delete_secret(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  name : String,
  version : Int64,
) -> Unit {
  let scope = require_run_author(pool, actor, repo)
  pool.with_transaction(tx => {
    authorize_config_write(tx, actor, scope, Values)
    guard @queries.delete_secret(tx, scope.id, name.to_upper(), version) == 1 else {
      raise Conflict(
        "Secret changed or was deleted. Reload its settings before deleting.",
      )
    }
    @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "secret_deleted",
      name.to_upper(),
    )
  })
}

///|
async fn require_secret_policy(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  branch : String,
  workflow_path : String,
  context : @workflow.RunContext?,
) -> Unit {
  require_secret_event(context)
  if @queries.find_secret(tx, repository_id, name) is Some(_) {
    guard @queries.secret_policy_matches(
      tx, repository_id, name, branch, workflow_path,
    ) else {
      raise @domain.Forbidden(
        message="Secret \{name} is missing or is not allowed for this branch and workflow.",
      )
    }
    return
  }
  guard @queries.team_secret_for_repository(
      tx, repository_id, name, branch, workflow_path,
    )
    is Some(_) else {
    raise @domain.Forbidden(
      message="Secret \{name} is missing or is not allowed for this branch and workflow.",
    )
  }
}

///|
async fn validate_secret_policy(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  workflow_path : String,
  context : @workflow.RunContext?,
  jobs : Array[@workflow.Job],
) -> Unit {
  for job in jobs {
    if !job.deployment_environment.is_empty() {
      continue
    }
    for step in job.steps {
      for _, name in step.kind.secret_bindings(step.settings) {
        require_secret_policy(
          tx, repository_id, name, branch, workflow_path, context,
        ) catch {
          // During planning this is an invalid workflow configuration, not a
          // revocation of the actor's repository-wide execution permission.
          // Push/MR workers can report it for this workflow and keep going.
          // Runtime delivery still returns Forbidden and never issues values.
          @domain.Forbidden(message~) => raise @domain.BadRequest(message~)
          err => raise err
        }
      }
    }
  }
}

///|
pub async fn Coordinator::step_secrets(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.SecretRequest,
) -> @protocol.SecretResponse {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id, pipeline_config=true)
    let row = load_live_attempt(tx, id, token, (self.clock)())
    guard (row.status : String) == "running" &&
      (row.cancel_at_ms : Int64?) is None &&
      (row.execution_id : String?) == Some(request.execution_id) &&
      !request.execution_id.is_empty() else {
      raise Conflict("Secrets require the active execution instance.")
    }
    guard @queries.secret_step_running(tx, id, request.step_id) else {
      raise Conflict("Secrets require a running step.")
    }
    let job = attempt_job(row)
    let step = job.steps.iter().find_first(step => step.id == request.step_id)
    guard step is Some(step) else {
      raise @domain.BadRequest(message="Unknown secret step.")
    }
    let run = @queries.secret_run(tx, (row.run_id : RunId))

    let context = run.context

    guard !@queries.is_untrusted_fork_run(tx, row.run_id) else {
      raise @domain.Forbidden(
        message="Fork pull request checks cannot access target repository secrets.",
      )
    }
    guard (run.merge_check_id : Int64?) is None else {
      raise @domain.Forbidden(
        message="MR checks cannot access repository secrets.",
      )
    }
    let env : Map[String, String] = Map([])
    for variable, name in step.kind.secret_bindings(step.settings) {
      require_secret_event(context)
      let environment_secret = @queries.environment_secret(
        tx,
        (row.job_id : JobId),
        name,
      )

      if environment_secret is None {
        require_secret_policy(
          tx,
          row.repository_id,
          name,
          run.source_branch,
          run.workflow_path,
          context,
        )
      }
      let source_environment_id = environment_secret
        .map(secret => (secret.environment_id : Int64))
        .unwrap_or(0L)
      let existing = @queries.delivered_secret(tx, id, step.id, variable)

      let value : String = if existing is Some(delivery) {
        guard (delivery.source_environment_id : Int64) == source_environment_id else {
          raise @domain.Forbidden(
            message="Secret scope changed during execution.",
          )
        }
        delivery.value
      } else {
        let value : String = if environment_secret is Some(secret) {
          secret.value
        } else if @queries.find_secret(tx, row.repository_id, name) is Some(_) {
          guard @queries.secret_policy_matches(
            tx,
            row.repository_id,
            name,
            run.source_branch,
            run.workflow_path,
          ) else {
            raise @domain.Forbidden(
              message="Secret \{name} is missing or is not allowed for this branch and workflow.",
            )
          }
          @queries.repository_secret(
            tx,
            (row.repository_id : @domain.RepositoryId),
            name,
          )
        } else {
          match
            @queries.team_secret_for_repository(
              tx,
              row.repository_id,
              name,
              run.source_branch,
              run.workflow_path,
            ) {
            Some(org_value) => org_value
            None =>
              raise @domain.Forbidden(
                message="Secret \{name} is missing or is not allowed for this branch and workflow.",
              )
          }
        }
        let bytes : Int64 = @queries.secret_delivery_bytes(tx, id)

        guard bytes + @utf8.encode(value).length().to_int64() <= 262144L else {
          raise @domain.BadRequest(message="Job secret values exceed 256 KiB.")
        }
        ignore(
          @queries.record_delivery(
            tx,
            id,
            step.id,
            variable,
            value,
            source_environment_id,
          ),
        )
        value
      }
      env[variable] = value
    }
    { version: @protocol.version, env, }
  })
}

///|
fn require_secret_event(context : @workflow.RunContext?) -> Unit raise {
  guard context is Some(context) &&
    (
      [
        "workflow_dispatch", "push", "schedule", "repository_dispatch", "workflow_run",
      ].contains(context.event_name) ||
      (context.event_name == "release" && context.release_tag is Some(_))
    ) &&
    !(context.event_name == "push" &&
    context.event is Some(event) &&
    event.get("ref") is Some(String(reference)) &&
    reference.has_prefix("refs/tags/")) else {
    raise @domain.Forbidden(
      message="Repository secrets are available only to authorized branch, dispatch, completion, schedule and release workflows, never MR checks, merge groups or tag pushes.",
    )
  }
}
