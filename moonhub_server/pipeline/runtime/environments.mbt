///|
pub using @queries {type RerunEnvironmentChange, rerun_environment_change}

///|
pub async fn Coordinator::rerun_environment_changes(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  numbers : Array[RunNumber],
) -> Map[RunNumber, RerunEnvironmentChange] {
  if numbers.is_empty() {
    return Map([])
  }
  let scope = require_run_author(self.pool, actor, repo)
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      @queries.rerun_environment_changes(tx, scope.id, numbers)
    })
  })
}

///|
using @queries {provider_environments}

///|
async fn configurable_environments(
  tx : @database.DbReadSnapshot,
  row : @queries.ProviderRecord,
) -> Bool {
  (row.mode : String) == "docker" &&
  row.settings.execution_mode().bind(disposable_runner_os) is None &&
  @queries.linux_provider(tx, (row.id : Int64))
}

///|
async fn validate_environment_provider_labels(
  tx : @database.DbTransaction,
  provider_id : Int64,
  labels : Array[String],
) -> Unit {
  let environments = provider_environments(tx.reader(), provider_id)
  guard environments.is_empty() || labels.contains("linux") else {
    raise @domain.BadRequest(
      message="Remove named Linux environments before changing the provider operating system.",
    )
  }
  for profile in environments {
    guard @environment.is_environment_label(profile.environment.name) ||
      !labels.contains(profile.environment.name) else {
      raise @domain.BadRequest(
        message="Environment names cannot also be shared provider labels.",
      )
    }
  }
}

///|
pub async fn Coordinator::save_provider_environments(
  self : Coordinator,
  actor : @domain.CurrentUser,
  provider_id : Int64,
  revision : Int64,
  values : Array[@environment.Definition],
  default_name : String,
  profile_ids? : Array[String?],
) -> Unit {
  require_provider_admin(self.pool, actor)
  if @environment.validate_set(values, default_name) is Some(message) {
    raise @domain.BadRequest(message~)
  }
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let row = @queries.configured_provider(tx, provider_id)

      guard row is Some(row) else {
        raise @domain.NotFound(message="Provider not found.")
      }
      guard (row.config_revision : Int64) == revision else {
        raise Conflict("Configuration changed. Reload before saving.")
      }
      guard configurable_environments(tx.reader(), row) else {
        raise @domain.BadRequest(
          message="Multiple environments require a Linux Docker provider.",
        )
      }
      guard values.is_empty() || (row.environment_protocol : Int64) >= 1L else {
        raise @domain.BadRequest(
          message="Update and connect moonhub-runner before configuring multiple environments.",
        )
      }
      for value in values {
        if !@environment.is_environment_label(value.name) &&
          @queries.has_provider_label(tx, provider_id, value.name) {
          raise @domain.BadRequest(
            message="An environment name cannot also be a shared provider label.",
          )
        }
      }
      let previous = provider_environments(tx.reader(), provider_id)
      if (
          profile_ids is None ||
          profile_ids == Some(previous.map(profile => Some(profile.id)))
        ) &&
        previous.length() == values.length() &&
        previous
        .iter()
        .zip(values.iter())
        .all(pair => {
          pair.0.environment == pair.1 &&
          pair.0.is_default == (pair.1.name == default_name)
        }) {
        return
      }
      let ids = match profile_ids {
        Some(ids) => {
          guard ids.length() == values.length() else {
            raise @domain.BadRequest(message="Invalid environment identities.")
          }
          ids
        }
        None =>
          values.map(value => {
            previous
            .iter()
            .find_first(profile => profile.environment.name == value.name)
            .map(profile => profile.id)
          })
      }
      let retained : Map[String, Bool] = Map([])
      for id in ids {
        if id is Some(id) {
          guard !retained.contains(id) &&
            previous.any(profile => profile.id == id) else {
            raise Conflict(
              "Environment identity changed. Reload before saving.",
            )
          }
          retained[id] = true
        }
      }
      for profile in previous {
        if !retained.contains(profile.id) {
          ignore(
            @queries.delete_environment_profile(
              tx,
              parse_protocol_int64(profile.id, "Invalid environment identity."),
              provider_id,
            ),
          )
        }
      }
      // Clear unique names/defaults before applying renames and reordering.
      ignore(@queries.clear_profile_defaults(tx, provider_id))
      for ordinal = 0; ordinal < values.length(); ordinal = ordinal + 1 {
        let value = values[ordinal]

        match ids[ordinal] {
          Some(id) => {
            let id = parse_protocol_int64(id, "Invalid environment identity.")
            let old = previous
              .iter()
              .find_first(profile => profile.id == id.to_string())
              .unwrap()
            if old.environment != value {
              ignore(@queries.archive_profile(tx, old.environment.name, id))
            }
            ignore(
              @queries.update_profile(
                tx,
                value,
                value.name == default_name,
                ordinal.to_int64(),
                old.environment == value,
                id,
              ),
            )
          }
          None =>
            ignore(
              @queries.insert_profile(
                tx,
                provider_id,
                value,
                value.name == default_name,
                ordinal.to_int64(),
              ),
            )
        }
      }
      ignore(@queries.publish_profiles(tx, provider_id))
    })
  })
}

///|
pub async fn Coordinator::job_environments(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> Map[String, @environment.Definition] {
  let run = get_run(self.pool, actor, repo, number)
  self.pool.with_client(client => @queries.job_environments(client, run.id))
}
