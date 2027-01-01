///|
pub async fn run_next_ref_event(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = @queries.next_ref(pool)
  guard row is Some(row) else { return false }
  let id : Int64 = row.id
  // A broken repository or temporarily busy writer must not starve other repos.
  errdefer @async.protect_from_cancel(() => {
    ignore(@queries.defer_ref(pool, id)) catch {
      _ => ()
    }
  })
  let scope : @repository.RepositoryScope = {
    id: row.repository_id,
    team_id: row.team_id,
    repo: { owner: row.owner, name: row.name, },
  }
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    defer_busy_ref_event(pool, id)
    return true
  }
  defer lifetime.close()
  @repository.require_current_scope(pool, scope)
  let git_dir = @repository.resolve_repository_dir(root, scope.repo)
  if (row.state : String) != "ready" {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      defer_busy_ref_event(pool, id)
      return true
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    @repository.recover_ref_events_locked(pool, scope, git_dir)
  }
  let row = @queries.ref_event(pool, id)
  guard (row.state : String) == "ready" else { return true }
  let release_branch : String? = row.release_branch
  let mut error = ""
  if release_branch is Some(_) || (row.pipeline_push_enabled : Bool) {
    try {
      let actor_name = row.actor_name
      let actor = @identity.active_user_by_name(pool, actor_name)
      ignore(@runtime.require_run_author(pool, actor, scope.repo))
      let sha : String = row.new_sha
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
      let reference : String = row.reference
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
      let listing = list_workflow_entries(git_dir, sha)
      guard listing.entries.length() <= 64 else {
        raise @domain.BadRequest(
          message="trigger revision contains more than 64 workflow files",
        )
      }
      let sources = read_workflow_batch(git_dir, listing.entries)
      let old : String = row.old_sha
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
      let mut triggered_count = 0
      let mut skipped_no_push_trigger = 0
      let mut skipped_ref_filter = 0
      let mut skipped_path_filter = 0
      let mut skipped_release_trigger = 0
      for entry in listing.entries {
        let path = entry.path
        let exists = @queries.triggered_run(pool, id, path) is Some(_)
        if exists {
          triggered_count += 1
          continue
        }
        try {
          @runtime.validate_workflow_path(path)
          let source = require_batched_workflow_source(sources, path)
          let trigger = @workflow.triggers(source)
          let publication = row.publication()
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
              skipped_release_trigger += 1
              continue
            }
          } else {
            if !trigger.push {
              skipped_no_push_trigger += 1
              continue
            }
            if !trigger.matches_push(
                branch,
                tag=reference.has_prefix("refs/tags/"),
              ) {
              skipped_ref_filter += 1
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
              skipped_path_filter += 1
              continue
            }
          }
          let event_id = @runtime.RefEventId::new(id)
          let run_trigger : @runtime.RunTrigger = match release {
            Some(value) => {
              guard reference == "refs/tags/" + value.tag_name else {
                raise @domain.BadRequest(
                  message="release tag does not match captured reference",
                )
              }
              Release(
                event_id,
                value,
                if trigger.release_types.contains("published") {
                  Published
                } else {
                  Released
                },
              )
            }
            None =>
              Push(event_id, {
                reference,
                before: row.old_sha,
                after: row.new_sha,
              })
          }
          let context = run_trigger.context(scope.repo.path(), sha)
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
          let published = @queries.triggered_run(pool, id, path) is Some(_)
          if published {
            triggered_count += 1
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
              pool.with_transaction(tx => {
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
              triggered_count += 1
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
      if triggered_count == 0 && error.is_empty() {
        if listing.entries.is_empty() {
          error = "No workflow files were found in .github/workflows at this commit."
        } else if release_tag is Some(_) {
          if skipped_release_trigger > 0 {
            error = "No workflow matched this release event."
          }
        } else {
          let target_label = if reference.has_prefix("refs/tags/") {
            "tag '\{branch}'"
          } else {
            "branch '\{branch}'"
          }
          if skipped_ref_filter > 0 && skipped_path_filter > 0 {
            error = "No workflow matched this push: excluded by branch/tag filters for \{target_label} and by path filters."
          } else if skipped_ref_filter > 0 {
            error = "No workflow matched this push: excluded by branch/tag filters for \{target_label}."
          } else if skipped_path_filter > 0 {
            error = "No workflow matched this push: excluded by path filters for the changed files."
          } else if skipped_no_push_trigger > 0 {
            error = "No workflow at this commit is configured for push triggers."
          }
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
  ignore(@queries.fail_ref(pool, error, id))
  true
}

///|
async fn defer_busy_ref_event(pool : @database.Database, id : Int64) -> Unit {
  ignore(@queries.complete_ref(pool, id))
}

///|
async fn ref_event_eligible(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  id : Int64,
) -> Bool {
  @queries.current_ref(pool, id, repository_id) is Some(_)
}

///|
let ref_event_worker_cond : @async.CondVar = @async.CondVar::Cond()

///|
let ref_event_worker_generation : Ref[Int64] = Ref(0L)

///|
pub fn wake_ref_event_worker() -> Unit {
  ref_event_worker_generation.val += 1L
  ref_event_worker_cond.broadcast()
}

///|
pub fn start_ref_event_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
  idle_wait_ms~ : Int32 = 1000,
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    let mut busy_backoff = 10
    for ;; {
      let seen = ref_event_worker_generation.val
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
      let group_step = run_next_merge_group_workflow_step(pool, root) catch {
        err => {
          println("merge group workflow failed; will retry: \{err}")
          Idle
        }
      }
      if processed || workflow_processed || group_step is Processed {
        busy_backoff = 10
      } else if seen == ref_event_worker_generation.val {
        let wait_ms = if group_step is Busy {
          let current = busy_backoff
          busy_backoff = (busy_backoff * 2).min(200)
          current
        } else {
          busy_backoff = 10
          idle_wait_ms
        }
        ignore(
          @async.with_timeout_opt(wait_ms, () => ref_event_worker_cond.wait()),
        )
      }
    }
  })
}
