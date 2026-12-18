///|
async fn publish_merge_group_workflows(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  actor : @domain.CurrentUser,
  row : @queries.GroupCandidate,
  event : @runtime.MergeGroupEvent,
) -> String {
  let id : Int64 = row.id
  let target : String = row.target_branch
  let sha : String = row.head_sha
  let head_ref : String = row.head_ref
  let branch = head_ref
    .strip_prefix("refs/heads/")
    .unwrap_or(head_ref)
    .to_owned()
  let repository = scope.repo.owner + "/" + scope.repo.name
  let run_trigger : @runtime.RunTrigger = MergeGroup(
    @runtime.MergeGroupId::new(id),
    event,
  )
  let context = run_trigger.context(repository, sha)
  let output = @gitops.merge_git(dir, ["ls-tree", sha, ".github/workflows/"])
  let paths = @domain.split_lines(output)
    .iter()
    .filter_map(line => line.split_once("\t").map(pair => pair.1.to_owned()))
    .filter(path => path.has_suffix(".yml") || path.has_suffix(".yaml"))
    .collect()
  guard paths.length() <= 64 else {
    raise @domain.BadRequest(
      message="Merge group contains more than 64 workflow files.",
    )
  }
  let mut diagnostic = ""
  for path in paths {
    if pool.with_client(client => @queries.group_run(client, id, path))
      is Some(_) {
      continue
    }
    try {
      @runtime.validate_workflow_path(path)
      let source = read_workflow_source(dir, sha, path)
      let trigger = @workflow.triggers(source)
      guard trigger.matches_merge_group(target) else { continue }
      let definition = @workflow.resolve_context(
        read_workflow_definition(dir, sha, source),
        context,
      )
      let pin = "refs/moonhub/pipelines/merge-group/\{id}/" +
        @identity.hash_token(path)
      ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, sha]))
      @runtime.with_source_archive(pool, dir, pin, sha, definition, () => {
        ignore(@runtime.require_run_author(pool, actor, scope.repo))
        pool.with_client(client => {
          client.with_transaction(tx => {
            ignore(
              insert_run_snapshot(
                tx,
                Initial(run_trigger, {
                  repository_id: scope.id,
                  actor_id: actor.id,
                  workflow_path: path,
                  workflow_name: if definition.name.is_empty() {
                    path
                  } else {
                    definition.name
                  },
                  branch,
                  sha,
                  pin,
                  source,
                  definition,
                  repository: context.repository,
                }),
              ),
            )
          })
        })
        ((), true)
      })
    } catch {
      @workflow.InvalidWorkflow(message)
      | @domain.BadRequest(message~)
      | @gitops.Failure(message~) =>
        if diagnostic.is_empty() {
          diagnostic = path + ": " + message
        }
      err => raise err
    }
  }
  diagnostic
}

///|
async fn cancel_obsolete_merge_groups(pool : @database.Database) -> Bool {
  pool.with_client(client => {
    let rows = @queries.obsolete_group_runs(client)
    if rows.is_empty() {
      return false
    }
    client.with_transaction(tx => {
      for row in rows {
        @runtime.cancel_run_in_transaction(tx, row.id)
      }
    })
    true
  })
}

///|
pub async fn run_next_merge_group_workflow(
  pool : @database.Database,
  root : String,
) -> Bool {
  let cancelled = cancel_obsolete_merge_groups(pool)
  let row = pool.with_client(client => @queries.next_group(client))
  guard row is Some(row) else { return cancelled }
  let id : Int64 = row.id
  let repo : @domain.RepoId = { owner: row.owner, name: row.repository_name, }
  pool.with_client(client => ignore(@queries.defer_group(client, id)))
  try {
    let actor = @identity.active_user_by_name(pool, row.actor)
    let scope = @runtime.require_run_author(pool, actor, repo)
    @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
      let pending = pool.with_client(client => {
        @queries.group_current(client, id, scope.id)
      })
      guard pending is Some(_) else { return }
      let head_ref : String = row.head_ref
      let head_sha : String = row.head_sha
      let (exists, value) = @gitops.merge_git_command(dir, [
        "rev-parse", "--verify", "--quiet", head_ref,
      ])
      if exists != 0 {
        ignore(
          @gitops.merge_git(
            dir,
            ["update-ref", "--no-deref", "--stdin"],
            input="create \{head_ref} \{head_sha}\n",
          ),
        )
      } else {
        guard value.trim() == head_sha else {
          raise @domain.BadRequest(message="Merge group ref is already in use.")
        }
      }
      let target : String = row.target_branch
      let base_sha : String = row.base_sha
      let group : @runtime.MergeGroupEvent = {
        action: "checks_requested",
        reference: head_ref,
        merge_group: {
          head_sha,
          head_ref,
          base_sha,
          base_ref: "refs/heads/" + target,
        },
        repository: { full_name: repo.path(), id: scope.id.to_string(), },
        sender: {
          login: actor.name_key,
          username: actor.name_key,
          id: actor.id.to_string(),
        },
        schema_version: None,
        event: None,
        occurred_at: None,
      }
      pool.with_client(client => {
        let webhook = {
          ..group,
          schema_version: Some(1),
          event: Some("merge_group"),
          occurred_at: Some(@queries.group_timestamp(client)),
        }
        ignore(
          @queries.publish_group_event(
            client,
            scope.id,
            "merge-group:" + id.to_string(),
            ToJson::to_json(webhook).stringify(),
          ),
        )
      })
      let diagnostic = publish_merge_group_workflows(
        pool, scope, dir, actor, row, group,
      ) catch {
        @domain.BadRequest(message~) => message
        err => raise err
      }
      pool.with_client(client => {
        client.with_transaction(tx => {
          ignore(@queries.mark_group_started(tx, diagnostic, id))
          ignore(@queries.wake_queue_entry(tx, (row.entry_id : Int64)))
        })
      })
    })
  } catch {
    @domain.Forbidden(_) | @domain.Unauthorized(_) | @domain.NotFound(_) => ()
    @domain.BadRequest(message~) =>
      pool.with_client(client => {
        ignore(@queries.fail_group(client, message, id))
      })
    err => raise err
  }
  true
}
