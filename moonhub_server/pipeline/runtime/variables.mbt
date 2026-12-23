///|
pub type RepositoryVariable = @v1.Variable

///|
// Variables are nonsecret repository data and are visible to repository readers.
pub async fn list_variables(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[RepositoryVariable] {
  let scope = @repository.repository_scope(pool, actor, repo)
  @queries.list_variables(pool, scope.id)
}

///|
pub async fn save_variable(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  name : String,
  value : String,
  version : Int64,
) -> RepositoryVariable {
  let scope = require_run_author(pool, actor, repo)
  guard @workflow.valid_secret_name(name) &&
    !["__PROTO__", "PROTOTYPE", "CONSTRUCTOR"].contains(name.to_upper()) &&
    version >= 0L else {
    raise @domain.BadRequest(
      message="Use a variable name containing letters, numbers and underscores, without a reserved name, reserved prefix or leading number.",
    )
  }
  guard !value.contains("\u{0000}") && @utf8.encode(value).length() <= 49152 else {
    raise @domain.BadRequest(
      message="Variable values support at most 49,152 UTF-8 bytes and no NUL characters.",
    )
  }
  let name = name.to_upper()
  pool.with_transaction(tx => {
    authorize_config_write(tx, actor, scope, Values)
    let existing = @queries.variable_version(tx, scope.id, name)

    if existing is Some(existing) {
      guard existing.0 == version else {
        raise Conflict("Variable changed. Reload its settings before saving.")
      }
    } else {
      guard version == 0L else {
        raise Conflict(
          "Variable was deleted. Reload its settings before saving.",
        )
      }
    }
    let values = @queries.snapshot_variables(tx, scope.id)
    values[name] = value
    guard values.length() <= 500 else {
      raise @domain.BadRequest(
        message="Each repository supports at most 500 variables.",
      )
    }
    guard @utf8.encode(ToJson::to_json(values).stringify()).length() <= 262144 else {
      raise @domain.BadRequest(
        message="Repository variable values exceed the 256 KiB JSON snapshot limit.",
      )
    }
    // database-generated revisions remain unique after deleting/recreating a name.
    guard @queries.save_variable(tx, scope.id, name, value, version)
      is Some(saved) else {
      raise Conflict("Variable changed. Reload its settings before saving.")
    }
    @repo_db.record_audit(tx, scope.id, actor.id, "variable_saved", name)

    saved
  })
}

///|
pub async fn delete_variable(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  name : String,
  version : Int64,
) -> Unit {
  let scope = require_run_author(pool, actor, repo)
  pool.with_transaction(tx => {
    authorize_config_write(tx, actor, scope, Values)
    guard version > 0L &&
      @queries.delete_variable(
        tx,
        scope.id,
        name.to_upper(),
        @v1.Version::new(version),
      ) ==
      1 else {
      raise Conflict(
        "Variable changed or was deleted. Reload its settings before deleting.",
      )
    }
    @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "variable_deleted",
      name.to_upper(),
    )
  })
}
