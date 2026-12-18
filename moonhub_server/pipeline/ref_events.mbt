///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct RefEvent {
  repository : @database.EventRepository
  reference : String
  action : String?
  release : @repository.PublishedRelease?
  before : String?
  after : String?
}

///|
pub async fn run_next_ref_event(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = pool.with_client(client => {
    client.query_opt(
      "SELECT e.id, e.state, e.repository_id, r.team_id, r.name, t.name_key AS owner FROM repository_ref_event e JOIN repository r ON r.id = e.repository_id JOIN team t ON t.id = r.team_id WHERE r.ready = 1 AND e.state IN ('prepared', 'committed', 'ready') AND e.retry_after <= CAST(strftime('%s', 'now') AS BIGINT) ORDER BY e.id LIMIT 1",
    )
  })
  guard row is Some(row) else { return false }
  let id : Int64 = row.get_name("id")
  // A broken repository or temporarily busy writer must not starve other repos.
  errdefer @async.protect_from_cancel(() => {
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE repository_ref_event SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 30, last_error = 'Trigger processing interrupted; retrying.' WHERE id = ? AND state IN ('prepared', 'committed', 'ready')",
          params=[id],
        ),
      )
    }) catch {
      _ => ()
    }
  })
  let scope : @repository.RepositoryScope = {
    id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
  }
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    defer_busy_ref_event(pool, id)
    return true
  }
  defer lifetime.close()
  @repository.require_current_scope(pool, scope)
  let git_dir = @repository.resolve_repository_dir(root, scope.repo)
  if (row.get_name("state") : String) != "ready" {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      defer_busy_ref_event(pool, id)
      return true
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    @repository.recover_ref_events_locked(pool, scope, git_dir)
  }
  let row = pool.with_client(client => {
    client.query_one(
      "SELECT e.*, u.name_key AS actor_name, r.pipeline_push_enabled FROM repository_ref_event e JOIN \"user\" u ON u.id = e.actor_id JOIN repository r ON r.id = e.repository_id WHERE e.id = ?",
      params=[id],
    )
  })
  guard (row.get_name("state") : String) == "ready" else { return true }
  let release_branch : String? = row.get_name("release_branch")
  let mut error = ""
  if release_branch is Some(_) || (row.get_name("pipeline_push_enabled") : Bool) {
    try {
      let actor_name = row.get_name("actor_name")
      let actor = @identity.active_user_by_name(pool, actor_name)
      ignore(@runtime.require_run_author(pool, actor, scope.repo))
      let sha : String = row.get_name("new_sha")
      let (commit_code, commit) = @gitops.merge_git_command(git_dir, [
        "rev-parse",
        "--verify",
        "--quiet",
        sha + "^{commit}",
      ])
      guard commit_code == 0 else {
        raise @domain.BadRequest(
          message="trigger ref does not point to a commit",
        )
      }
      let sha = commit.trim().to_owned()
      let reference : String = row.get_name("reference")
      let (branch, release_tag) = match release_branch {
        Some(branch) =>
          (
            branch,
            Some(reference.strip_prefix("refs/tags/").unwrap().to_owned()),
          )
        None =>
          (
            reference
            .strip_prefix("refs/heads/")
            .unwrap_or_else(() => reference.strip_prefix("refs/tags/").unwrap())
            .to_owned(),
            None,
          )
      }
      let output = @gitops.merge_git(git_dir, [
        "ls-tree", sha, ".github/workflows/",
      ])
      let paths : Array[String] = []
      for line in @domain.split_lines(output) {
        guard line.split_once("\t") is Some((_, path)) else { continue }
        let path = path.to_owned()
        if path.has_suffix(".yml") || path.has_suffix(".yaml") {
          paths.push(path)
        }
      }
      guard paths.length() <= 64 else {
        raise @domain.BadRequest(
          message="trigger revision contains more than 64 workflow files",
        )
      }
      let old : String = row.get_name("old_sha")
      let old = if release_tag is None && old.is_empty() {
        let (code, value) = @gitops.merge_git_command(git_dir, [
          "rev-parse",
          "--verify",
          "--quiet",
          sha + "^1",
        ])
        if code == 0 {
          value.trim().to_owned()
        } else {
          ""
        }
      } else {
        old
      }
      let mut changes : Array[String]? = None
      let mut changes_loaded = false
      for path in paths {
        let exists = pool.with_client(client => {
          client.query_opt(
            "SELECT id FROM pipeline_run WHERE trigger_event_id = ? AND workflow_path = ?",
            params=[id, path],
          )
          is Some(_)
        })
        if exists {
          continue
        }
        try {
          @runtime.validate_workflow_path(path)
          let source = read_workflow_source(git_dir, sha, path)
          let trigger = @workflow.triggers(source)
          let publication : @repository.ReleasePublication? = (
            row.get_name("release_payload") : String?).map(text => {
            @json.from_json(@json.parse(text))
          })
          let release = release_tag.map(tag => {
            publication
            .map(value => value.release)
            .unwrap_or(@repository.PublishedRelease::{
              tag_name: tag,
              target_commitish: sha,
              draft: false,
              prerelease: false,
            })
          })
          if release is Some(value) {
            let prerelease = value.prerelease
            if !trigger.release ||
              (prerelease && !trigger.release_types.contains("published")) {
              continue
            }
          } else {
            if !trigger.matches_push(
                branch,
                tag=reference.has_prefix("refs/tags/"),
              ) {
              continue
            }
            if !reference.has_prefix("refs/tags/") &&
              !changes_loaded &&
              (
                !trigger.push_filters.paths.is_empty() ||
                !trigger.push_filters.paths_ignore.is_empty()
              ) {
              changes = changed_paths(git_dir, old, sha)
              changes_loaded = true
            }
            if !trigger.matches_push(
                branch,
                paths=changes,
                tag=reference.has_prefix("refs/tags/"),
              ) {
              continue
            }
          }
          let snapshot : RefEvent = {
            repository: { full_name: scope.repo.path(), },
            reference,
            release,
            action: release.map(_ => {
              if trigger.release_types.contains("published") {
                "published"
              } else {
                "released"
              }
            }),
            before: if release is None {
              Some(row.get_name("old_sha"))
            } else {
              None
            },
            after: if release is None {
              Some(row.get_name("new_sha"))
            } else {
              None
            },
          }
          guard ToJson::to_json(snapshot) is Object(event) else {
            abort("expected event")
          }
          let context : @workflow.RunContext = {
            repository: scope.repo.owner + "/" + scope.repo.name,
            sha,
            event_name: if release_tag is Some(_) {
              "release"
            } else {
              "push"
            },
            head_ref: "",
            base_ref: "",
            inputs: Map([]),
            variables: Map([]),
            release_tag,
            event: Some(event),
          }
          let definition = @workflow.resolve_context(
            read_workflow_definition(git_dir, sha, source),
            context,
          )
          let pin = "refs/moonhub/pipelines/" +
            (if release_tag is Some(_) { "release-" } else { "push-" }) +
            id.to_string() +
            "/" +
            @identity.hash_token(path)
          let freeze = @runtime.source_archive_needs_freeze(
            git_dir, sha, definition,
          )
          guard @repository.try_repository_write_lock(root, scope.repo)
            is Some(lock) else {
            defer_busy_ref_event(pool, id)
            return true
          }
          defer lock.close()
          @repository.require_current_scope(pool, scope)
          let actor = @identity.active_user_by_name(pool, actor_name)
          ignore(@runtime.require_run_author(pool, actor, scope.repo))
          guard ref_event_eligible(pool, scope.id, id) else {
            error = "Automatic push workflows are disabled."
            break
          }
          let published = pool.with_client(client => {
            client.query_opt(
              "SELECT id FROM pipeline_run WHERE trigger_event_id = ? AND workflow_path = ?",
              params=[id, path],
            )
            is Some(_)
          })
          if published {
            continue
          }
          ignore(
            @gitops.merge_git(git_dir, ["update-ref", "--no-deref", pin, sha]),
          )
          @runtime.with_source_archive(
            pool,
            git_dir,
            pin,
            sha,
            definition,
            () => {
              @repository.require_current_scope(pool, scope)
              ignore(@runtime.require_run_author(pool, actor, scope.repo))
              if !ref_event_eligible(pool, scope.id, id) {
                return ((), false)
              }
              pool.with_client(client => {
                client.with_transaction(tx => {
                  ignore(
                    insert_run_snapshot(
                      tx,
                      scope.id,
                      actor.id,
                      path,
                      if definition.name.is_empty() {
                        path
                      } else {
                        definition.name
                      },
                      branch,
                      sha,
                      pin,
                      source,
                      definition,
                      context=Some(context),
                      event_id=id,
                    ),
                  )
                })
              })
              ((), true)
            },
            freeze~,
          )
        } catch {
          @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) =>
            if error.is_empty() {
              error = path + ": " + message
            }
          err => raise err
        }
      }
    } catch {
      @domain.BadRequest(message~)
      | @domain.Unauthorized(message~)
      | @domain.Forbidden(message~)
      | @domain.NotFound(message~) => error = message
      err => raise err
    }
  } else {
    error = "Automatic push workflows are disabled."
  }
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE repository_ref_event SET state = 'processed', last_error = ? WHERE id = ? AND state = 'ready'",
        params=[error, id],
      ),
    )
  })
  true
}

///|
async fn defer_busy_ref_event(pool : @database.Database, id : Int64) -> Unit {
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE repository_ref_event SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 1 WHERE id = ? AND state IN ('prepared', 'committed', 'ready')",
        params=[id],
      ),
    )
  })
}

///|
async fn ref_event_eligible(
  pool : @database.Database,
  repository_id : Int64,
  id : Int64,
) -> Bool {
  pool.with_client(client => {
    client.query_opt(
      "SELECT e.id FROM repository_ref_event e JOIN repository r ON r.id = e.repository_id WHERE e.id = ? AND r.id = ? AND r.ready = 1 AND e.state = 'ready' AND (e.release_branch IS NOT NULL OR r.pipeline_push_enabled = 1)",
      params=[id, repository_id],
    )
    is Some(_)
  })
}

///|
pub fn start_ref_event_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let processed = run_next_ref_event(pool, root) catch {
        _ => {
          println("pipeline ref event failed; will retry")
          false
        }
      }
      let workflow_processed = run_next_workflow_event(pool, root) catch {
        _ => {
          println("workflow event failed; will retry")
          false
        }
      }
      let group_processed = run_next_merge_group_workflow(pool, root) catch {
        err => {
          println("merge group workflow failed; will retry: \{err}")
          false
        }
      }
      if !processed && !workflow_processed && !group_processed {
        @async.sleep(1000)
      }
    }
  })
}
