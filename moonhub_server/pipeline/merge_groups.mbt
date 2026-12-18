///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct MergeGroupEvent {
  action : String
  reference : String
  merge_group : GroupRefs
  repository : @database.WebhookRepository
  sender : GroupSender
  schema_version : Int32?
  event : String?
  occurred_at : String?
}

///|
#derive(ToJson)
priv struct GroupRefs {
  head_sha : String
  head_ref : String
  base_sha : String
  base_ref : String
}

///|
#derive(ToJson)
priv struct GroupSender {
  login : String
  username : String
  id : String
}

///|
async fn publish_merge_group_workflows(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  actor : @domain.CurrentUser,
  row : @database.DbRow,
  event : Map[String, Json],
) -> String {
  let id : Int64 = row.get_name("id")
  let target : String = row.get_name("target_branch")
  let sha : String = row.get_name("head_sha")
  let head_ref : String = row.get_name("head_ref")
  let branch = head_ref
    .strip_prefix("refs/heads/")
    .unwrap_or(head_ref)
    .to_owned()
  let repository = scope.repo.owner + "/" + scope.repo.name
  let context : @workflow.RunContext = {
    repository,
    sha,
    event_name: "merge_group",
    head_ref: "",
    base_ref: "",
    inputs: Map([]),
    variables: Map([]),
    release_tag: None,
    event: Some(event),
  }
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
    if pool.with_client(client => {
        client.query_opt(
          "SELECT id FROM pipeline_run WHERE merge_group_id = ? AND workflow_path = ?",
          params=[id, path],
        )
      })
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
                Initial(MergeGroup(id), {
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
                  context: Some(context),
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
    let rows = client.query_all(
      "SELECT p.id FROM pipeline_current_run p JOIN merge_queue_group g ON g.id = p.merge_group_id WHERE g.state IN ('obsolete', 'failed') AND p.status <> 'completed' AND p.cancel_requested = 0 ORDER BY p.id LIMIT 16",
    )
    if rows.is_empty() {
      return false
    }
    client.with_transaction(tx => {
      for row in rows {
        @runtime.cancel_run_in_transaction(tx, row.get_name("id"))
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
  let row = pool.with_client(client => {
    client.query_opt(
      (
        #|SELECT g.*, m.target_branch, u.name_key AS actor, t.name_key AS owner, r.name AS repository_name
        #|FROM merge_queue_group g JOIN merge_queue_entry q ON q.id = g.entry_id
        #|JOIN merge_job j ON j.merge_request_id = q.merge_request_id
        #|JOIN merge_request m ON m.id = q.merge_request_id JOIN repository r ON r.id = m.repository_id
        #|JOIN team t ON t.id = r.team_id JOIN "user" u ON u.id = j.actor_id
        #|WHERE g.state = 'pending' AND q.active = 1 AND r.ready = 1
        #|  AND g.retry_after <= CAST(strftime('%s', 'now') AS BIGINT)
        #|ORDER BY g.retry_after, g.id LIMIT 1
      ),
    )
  })
  guard row is Some(row) else { return cancelled }
  let id : Int64 = row.get_name("id")
  let repo : @domain.RepoId = {
    owner: row.get_name("owner"),
    name: row.get_name("repository_name"),
  }
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE merge_queue_group SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 5 WHERE id = ? AND state = 'pending'",
        params=[id],
      ),
    )
  })
  try {
    let actor = @identity.active_user_by_name(pool, row.get_name("actor"))
    let scope = @runtime.require_run_author(pool, actor, repo)
    @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
      let pending = pool.with_client(client => {
        client.query_opt(
          "SELECT g.id FROM merge_queue_group g JOIN merge_queue_entry q ON q.id = g.entry_id JOIN merge_request m ON m.id = q.merge_request_id WHERE g.id = ? AND g.state = 'pending' AND q.active = 1 AND m.repository_id = ?",
          params=[id, scope.id],
        )
      })
      guard pending is Some(_) else { return }
      let head_ref : String = row.get_name("head_ref")
      let head_sha : String = row.get_name("head_sha")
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
      let target : String = row.get_name("target_branch")
      let base_sha : String = row.get_name("base_sha")
      let group : MergeGroupEvent = {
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
      guard ToJson::to_json(group) is Object(event) else {
        abort("expected merge group")
      }
      pool.with_client(client => {
        let webhook = {
          ..group,
          schema_version: Some(1),
          event: Some("merge_group"),
          occurred_at: Some(
            client
            .query_one("SELECT datetime('now') AS occurred_at")
            .get_name("occurred_at"),
          ),
        }
        ignore(
          client.execute(
            "INSERT INTO webhook_event(repository_id, event_key, kind, payload) VALUES (?, ?, 'merge_group', ?) ON CONFLICT DO NOTHING",
            params=[
              scope.id,
              "merge-group:" + id.to_string(),
              ToJson::to_json(webhook).stringify(),
            ],
          ),
        )
      })
      let diagnostic = publish_merge_group_workflows(
        pool, scope, dir, actor, row, event,
      ) catch {
        @domain.BadRequest(message~) => message
        err => raise err
      }
      pool.with_client(client => {
        client.with_transaction(tx => {
          ignore(
            tx.execute(
              "UPDATE merge_queue_group SET state = 'checking', last_error = ? WHERE id = ? AND state = 'pending'",
              params=[diagnostic, id],
            ),
          )
          ignore(
            tx.execute(
              "UPDATE merge_queue_entry SET poll_after = 0 WHERE id = ? AND active = 1",
              params=[(row.get_name("entry_id") : Int64)],
            ),
          )
        })
      })
    })
  } catch {
    @domain.Forbidden(_) | @domain.Unauthorized(_) | @domain.NotFound(_) => ()
    @domain.BadRequest(message~) =>
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE merge_queue_group SET state = 'checking', last_error = ? WHERE id = ? AND state = 'pending'",
            params=[message, id],
          ),
        )
      })
    err => raise err
  }
  true
}
