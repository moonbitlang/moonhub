///|
pub using @queries {type DeploymentEnvironment}

///|
pub async fn list_deployment_environments(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[DeploymentEnvironment] {
  let scope = @repository.repository_scope(pool, actor, repo)
  @queries.environments(pool, scope.id)
}

///|
pub async fn Coordinator::save_deployment_environment(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  name : String,
  version : Int64,
  reviewers : Array[Int64],
  expected_environment_id? : Int64,
) -> Unit {
  let scope = require_run_author(self.pool, actor, repo)
  guard !name.is_empty() &&
    name.length() <= 100 &&
    name
    .iter()
    .all(c => {
      (
        (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9')
      ) ||
      c == '-' ||
      c == '_' ||
      c == '.'
    }) &&
    reviewers.length() <= 16 &&
    version >= 0L else {
    raise @domain.BadRequest(
      message="Use an environment name containing letters, numbers, dots, underscores or hyphens, and at most 16 reviewers.",
    )
  }
  self.pool.with_transaction(tx => {
    tx.lock(Schedule(scope.id.0))
    tx.lock(PipelineConfig(scope.id.0))
    for reviewer in reviewers {
      guard @queries.valid_reviewer(tx, scope.id, reviewer) else {
        raise @domain.BadRequest(
          message="Reviewers must be active repository members.",
        )
      }
    }
    let previous = @queries.environment_version(tx, scope.id, name)

    if previous is Some(row) {
      let id : Int64 = row.id
      guard (row.version : Int64) == version &&
        expected_environment_id.unwrap_or(id) == id else {
        raise Conflict("Environment changed; reload before saving.")
      }
      guard @queries.update_reviewers(tx, reviewers, id, version) == 1 else {
        raise Conflict("Environment configuration changed. Reload settings.")
      }
      ignore(@queries.cancel_environment_attempts(tx, (self.clock)(), id))
      ignore(@queries.release_environment_slots(tx, id))
      ignore(@queries.reset_environment_jobs(tx, id))
    } else {
      guard version == 0L && expected_environment_id is None else {
        raise Conflict("Environment was deleted; reload before saving.")
      }
      guard (@queries.environment_count(tx, scope.id) : Int64) < 64L else {
        raise @domain.BadRequest(
          message="A repository supports at most 64 deployment environments.",
        )
      }
      guard @queries.insert_environment(
          tx,
          scope.id,
          name.to_lower(),
          reviewers,
        ) ==
        1 else {
        raise Conflict("Environment configuration changed. Reload settings.")
      }
    }
    @audit.record_audit(
      tx,
      scope.id,
      actor.id,
      "deployment_environment_saved",
      name,
    )
  })
  self.reconcile_after_policy_commit()
}

///|
pub async fn Coordinator::delete_deployment_environment(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  name : String,
  version : Int64,
  expected_environment_id? : Int64,
) -> Unit {
  let scope = require_run_author(self.pool, actor, repo)
  self.pool.with_transaction(tx => {
    tx.lock(Schedule(scope.id.0))
    tx.lock(PipelineConfig(scope.id.0))
    let row = @queries.find_environment_version(tx, scope.id, name, version)

    guard row is Some(row) else {
      raise Conflict("Environment changed; reload before deleting.")
    }
    let id = row
    guard expected_environment_id.unwrap_or(id) == id else {
      raise Conflict("Environment changed; reload before deleting.")
    }
    ignore(@queries.cancel_environment_attempts(tx, (self.clock)(), id))
    ignore(@queries.cancel_environment_jobs(tx, id))
    guard @queries.delete_environment(tx, id, version) == 1 else {
      raise Conflict("Environment configuration changed. Reload settings.")
    }
    @audit.record_audit(
      tx,
      scope.id,
      actor.id,
      "deployment_environment_deleted",
      name,
    )
  })
  self.reconcile_after_policy_commit()
}

///|
// The table is selected only by this boolean. None deletes a value; credentials
// never appear in read models, audit details or conflict diagnostics.
pub async fn save_deployment_value(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  environment : String,
  name : String,
  value : String?,
  version : Int64,
  secret~ : Bool,
  expected_environment_id? : Int64,
) -> Unit {
  let scope = require_run_author(pool, actor, repo)
  guard @workflow.valid_secret_name(name) &&
    !["__PROTO__", "PROTOTYPE", "CONSTRUCTOR"].contains(name.to_upper()) &&
    version >= 0L else {
    raise @domain.BadRequest(message="Invalid configuration name or version.")
  }
  if value is Some(value) {
    guard !value.contains("\u{0000}") &&
      @utf8.encode(value).length() <= (if secret { 16384 } else { 49152 }) &&
      (!secret || !value.is_empty()) else {
      raise @domain.BadRequest(
        message="Configuration value exceeds its limit or contains NUL.",
      )
    }
  }
  pool.with_transaction(tx => {
    tx.lock(PipelineConfig(scope.id.0))
    let row = @queries.find_environment(tx, scope.id, environment)

    guard row is Some(row) else {
      if expected_environment_id is Some(_) {
        raise Conflict("Environment was deleted; review the current settings.")
      }
      raise @domain.NotFound(message="Deployment environment not found.")
    }
    let id = row
    guard expected_environment_id.unwrap_or(id) == id else {
      raise Conflict("Environment changed; review the current settings.")
    }
    let previous = @queries.environment_value_version(tx, id, name, secret)

    guard previous.unwrap_or(0L) == version else {
      raise Conflict("Configuration changed; reload before saving.")
    }
    if value is Some(value) {
      guard (@queries.count_other_values(tx, id, name, secret) : Int64) <
        (if secret { 64L } else { 500L }) else {
        raise @domain.BadRequest(
          message="Too many environment configuration values.",
        )
      }
      if !secret {
        let values : Map[String, String] = Map([])
        for row in @queries.environment_variables(tx, id) {
          values[row.name] = row.value
        }
        values[name.to_upper()] = value
        guard @utf8.encode(ToJson::to_json(values).stringify()).length() <=
          262144 else {
          raise @domain.BadRequest(
            message="Environment variables exceed 256 KiB.",
          )
        }
      }
      guard @queries.save_environment_value(
          tx,
          id,
          name.to_upper(),
          value,
          secret,
          version,
        ) ==
        1 else {
        raise Conflict("Environment configuration changed. Reload settings.")
      }
    } else {
      guard @queries.delete_environment_value(tx, id, name, secret, version) ==
        1 else {
        raise Conflict("Environment configuration changed. Reload settings.")
      }
    }
    @audit.record_audit(
      tx,
      scope.id,
      actor.id,
      "deployment_value_changed",
      environment + "/" + name,
    )
  })
}

///|
/// The policy and audit record are durable. The background loop retries scheduling.
async fn Coordinator::reconcile_after_policy_commit(self : Coordinator) -> Unit {
  self.advance_all_runs() catch {
    err if @async.is_being_cancelled() => raise err
    _ =>
      println("pipeline reconciliation after deployment policy commit failed")
  }
}
