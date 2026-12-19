///|
// A group-only selector can choose any OS. Bind the actual provider OS into
// the assignment so native validation and runner.os agree on the selected pool.
async fn runner_group_labels(
  tx : @database.DbTransaction,
  job : @workflow.Job,
  provider : Int64,
) -> Array[String] {
  if job.runner_group.is_empty() ||
    job.runs_on.any(label => ["linux", "windows", "macos"].contains(label)) {
    return job.runs_on
  }
  let labels = job.runs_on.copy()
  for row in @queries.group_labels(tx, provider) {
    labels.push(row.label)
  }
  labels
}

///|
pub struct RunnerGroup {
  name : String
  revision : Int64
  providers : Array[Int64]
  repositories : Array[String]
}

///|
pub async fn Coordinator::runner_groups(
  self : Coordinator,
  actor : @domain.CurrentUser,
) -> Array[RunnerGroup] {
  require_provider_admin(self.pool, actor)
  self.pool.with_client(client => {
    let rows = @queries.runner_groups(client)
    [
      for row in rows => {
        let id : Int64 = row.id
        {
          name: row.name,
          revision: row.revision,
          providers: @queries.group_providers(client, id).map(entry => {
            entry.provider_id
          }),
          repositories: @queries.group_repositories(client, id).map(grant_ => {
            grant_.name
          }),
        }
      }
    ]
  })
}

///|
pub async fn Coordinator::save_runner_group(
  self : Coordinator,
  actor : @domain.CurrentUser,
  name : String,
  revision : Int64,
  providers : Array[Int64],
  repositories : Array[@domain.RepoId],
) -> Unit {
  require_provider_admin(self.pool, actor)
  let name = name.to_lower()
  guard name.length() <= 64 &&
    name.get_char(0) is Some(first) &&
    (first.is_ascii_alphabetic() || first == '_') &&
    name
    .iter()
    .all(ch => {
      ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '-' || ch == '_'
    }) &&
    providers.length() <= 100 &&
    repositories.length() <= 100 else {
    raise @domain.BadRequest(
      message="Use a runner group name of 1-64 letters, digits, hyphens or underscores, starting with a letter or underscore, and at most 100 providers and repositories.",
    )
  }
  let repo_ids = [
    for repo in repositories => {
      @repository.repository_scope(self.pool, actor, repo).id
    }
  ]
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let previous = @queries.group_named(tx, name)
      let id : Int64 = match previous {
        Some(row) => {
          guard (row.revision : Int64) == revision else {
            raise Conflict("Runner group changed. Reload before saving.")
          }
          row.id
        }
        None => {
          guard revision == 0L else {
            raise Conflict("Runner group changed. Reload before saving.")
          }
          guard (@queries.group_count(tx) : Int64) < 100L else {
            raise @domain.BadRequest(
              message="At most 100 runner groups are supported.",
            )
          }
          @queries.insert_group(tx, name)
        }
      }
      for provider in providers {
        guard @queries.available_provider(tx, provider) is Some(_) else {
          raise @domain.BadRequest(
            message="Select active registered providers.",
          )
        }
      }
      ignore(@queries.clear_group_providers(tx, id))
      ignore(@queries.clear_group_repositories(tx, id))
      for provider in providers {
        ignore(@queries.add_group_provider(tx, id, provider))
      }
      for repo in repo_ids {
        ignore(@queries.add_group_repository(tx, id, repo))
      }
      if previous is Some(_) {
        ignore(@queries.advance_group(tx, id))
      }
      // Credentials become unusable immediately. Existing execution retains its
      // worker slot until the established cancellation/fencing path finishes.
      ignore(@queries.cancel_group_attempts(tx, (self.clock)(), name))
    })
  })
}
