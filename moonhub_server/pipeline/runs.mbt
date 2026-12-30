///|
priv suberror SnapshotError {
  SnapshotError(String)
}

///|
async fn read_workflow_source(
  git_dir : String,
  sha : String,
  path : String,
) -> String {
  let (code, entry) = @gitops.merge_git_command(
    git_dir,
    ["ls-tree", sha, "--", path],
    limit=4096,
  )
  guard code == 0 else {
    raise SnapshotError("could not read workflow tree entry")
  }
  let (meta, name) = entry
    .trim_end(chars="\n")
    .split_once("\t")
    .unwrap_or(("", ""))
  let parts = meta.split(" ").collect()
  guard name == path &&
    parts.length() == 3 &&
    (parts[0] == "100644" || parts[0] == "100755") &&
    parts[1] == "blob" &&
    @gitops.valid_commit_sha(parts[2].to_owned()) else {
    raise @domain.BadRequest(
      message="workflow is missing or is not a regular file",
    )
  }
  let (code, source) = @gitops.merge_git_command(
    git_dir,
    ["cat-file", "blob", parts[2].to_owned()],
    limit=@workflow.max_source_bytes,
    strict_utf8=true,
  )
  guard code == 0 else { raise SnapshotError("could not read workflow blob") }
  source
}

///|
fn parse_nonneg_int64(s : StringView) -> Int64 {
  if s.is_empty() {
    return -1L
  }
  let mut n = 0L
  for ch in s {
    if !ch.is_ascii_digit() {
      return -1L
    }
    n = n * 10L + (ch.to_int() - '0'.to_int()).to_int64()
  }
  n
}

///|
priv struct WorkflowBlobEntry {
  path : String
  blob : String
  valid : Bool
  too_large : Bool
}

///|
priv struct WorkflowDirectoryListing {
  total_entries : Int32
  entries : Array[WorkflowBlobEntry]
}

///|
async fn list_workflow_entries(
  git_dir : String,
  sha : String,
) -> WorkflowDirectoryListing {
  let output = @gitops.merge_git(git_dir, [
    "ls-tree", "-l", sha, ".github/workflows/",
  ])
  let lines = @domain.split_lines(output)
  let entries : Array[WorkflowBlobEntry] = []
  for line in lines {
    guard line.split_once("\t") is Some((meta, name)) else { continue }
    let path = name.to_owned()
    guard path.has_suffix(".yml") || path.has_suffix(".yaml") else { continue }
    let parts = meta.split(" ").filter(s => !s.is_empty()).collect()
    if parts.length() == 4 &&
      (parts[0] == "100644" || parts[0] == "100755") &&
      parts[1] == "blob" &&
      @gitops.valid_commit_sha(parts[2].to_owned()) {
      let size = parse_nonneg_int64(parts[3])
      entries.push({
        path,
        blob: parts[2].to_owned(),
        valid: size >= 0L,
        too_large: size > @workflow.max_source_bytes.to_int64(),
      })
    } else {
      entries.push({ path, blob: "", valid: false, too_large: false, })
    }
  }
  { total_entries: lines.length(), entries, }
}

///|
async fn read_workflow_batch(
  git_dir : String,
  entries : Array[WorkflowBlobEntry],
) -> Map[String, Result[String, Error]] {
  let results : Map[String, Result[String, Error]] = Map([])
  let valid_entries : Array[WorkflowBlobEntry] = []
  for entry in entries {
    if !entry.valid {
      results[entry.path] = Err(
        @domain.BadRequest(
          message="workflow is missing or is not a regular file",
        ),
      )
    } else if entry.too_large {
      results[entry.path] = Err(
        @domain.BadRequest(message="workflow exceeds 64 KiB"),
      )
    } else {
      valid_entries.push(entry)
    }
  }
  if valid_entries.is_empty() {
    return results
  }
  let blobs = @gitops.batch_read_utf8_blobs(
    git_dir,
    valid_entries.map(e => e.blob),
    max_blob_bytes=@workflow.max_source_bytes,
  )
  for i, entry in valid_entries {
    results[entry.path] = blobs[i]
  }
  results
}

///|
fn require_batched_workflow_source(
  sources : Map[String, Result[String, Error]],
  path : String,
) -> String raise {
  match sources.get(path) {
    Some(Ok(text)) => text
    Some(Err(err)) => raise err
    None =>
      raise @domain.BadRequest(
        message="workflow is missing or is not a regular file",
      )
  }
}

///|
pub async fn create_run(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  branch : String,
  workflow_path : String,
  inputs~ : @dispatch.DispatchInputs? = None,
  jobs~ : @dispatch.SelectedJobs? = None,
  runner_group~ : String? = None,
) -> @runtime.Run {
  create_run_event(
    pool,
    root,
    actor,
    @runtime.require_run_author(pool, actor, repo),
    branch,
    workflow_path,
    inputs=inputs.map(i => i.to_map()).unwrap_or(Map([])),
    jobs=jobs.map(j => j.to_array()).unwrap_or([]),
    runner_group~,
  )
}

///|
async fn create_run_event(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  branch : String,
  workflow_path : String,
  inputs~ : Map[String, Json] = Map([]),
  jobs~ : Array[String] = [],
  runner_group~ : String? = None,
  scheduled_minute~ : Int64 = -1L,
  schedule_rules~ : Array[ScheduleRule] = [],
  schedule_revision~ : Int64 = 0L,
) -> @runtime.Run {
  let repo = scope.repo
  @runtime.validate_workflow_path(workflow_path)
  @repository.with_repository_write(pool, root, actor, scope, (scope, git_dir) => {
    ignore(@runtime.require_run_author(pool, actor, repo))
    let runner_group = runner_group.map(name => {
      guard !jobs.is_empty() else {
        raise @domain.BadRequest(
          message="runner_group requires an explicit job selection",
        )
      }
      guard !name.is_empty() && name.length() <= 64 else {
        raise @domain.BadRequest(
          message="runner_group must contain 1 to 64 characters",
        )
      }
      name.to_lower()
    })
    if scheduled_minute >= 0L {
      let previous = {
        let config = @queries.schedule_actor(pool, scope.id)
        guard config is Some(config) &&
          (config.actor_id : @domain.UserId) == actor.id else {
          raise @domain.Forbidden(message="scheduled execution is disabled")
        }
        @queries.scheduled_run(pool, scope.id, workflow_path, scheduled_minute)
      }
      if previous is Some(previous) {
        return @runtime.get_run(pool, actor, repo, previous.number)
      }
    }
    let sha = @gitops.branch_sha(git_dir, branch)
    let pin = "refs/moonhub/pipelines/" + @identity.random_hex(16)
    let mut committed = false
    // Pin first: a crash may leave an orphan pin, but never a committed run whose
    // source is unprotected. Later recovery can reconcile orphan pins.
    ignore(
      @gitops.merge_git(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input="create \{pin} \{sha}\n",
      ),
    )
    defer (if !committed {
      @async.protect_from_cancel(() => {
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref", "--no-deref", "-d", pin, sha,
          ]),
        )
      }) catch {
        _ => println("pipeline snapshot cleanup failed for \{pin}")
      }
    })
    let source = read_workflow_source(git_dir, sha, workflow_path)
    let definition = read_workflow_definition(git_dir, sha, source, jobs~) catch {
      @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
      err => raise err
    }
    let triggers = @workflow.triggers(source)
    guard scheduled_minute >= 0L || triggers.dispatch || !jobs.is_empty() else {
      raise @domain.BadRequest(
        message="workflow does not allow manual dispatch",
      )
    }
    if scheduled_minute >= 0L {
      let retained = triggers.schedules.filter(schedule => {
        schedule_rules.contains({
          path: workflow_path,
          cron: schedule.cron,
          timezone: schedule.timezone,
        })
      })
      let (matches, _) = matching_schedule_minutes(retained, [scheduled_minute])
      guard !matches.is_empty() else {
        raise @domain.BadRequest(
          message="workflow schedule changed before snapshot",
        )
      }
    }
    let inputs = try {
      if scheduled_minute >= 0L {
        Map([])
      } else {
        @workflow.resolve_dispatch_inputs(triggers.inputs, inputs)
      }
    } catch {
      @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
    }
    let run_trigger : @runtime.RunTrigger = if scheduled_minute >= 0L {
      Schedule
    } else {
      Manual(inputs)
    }
    let context = run_trigger.context(repo.path(), sha)
    let definition = try {
      let definition = match runner_group {
        Some(group) => @workflow.restrict_runner_group(definition, group)
        None => definition
      }
      @workflow.resolve_context(definition, context)
    } catch {
      @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
    }
    let run = @runtime.with_source_archive(
      pool,
      git_dir,
      pin,
      sha,
      definition,
      () => {
        // Git subprocesses yield. Recheck permissions after the final await and
        // before the synchronous database transaction publishes the snapshot.
        ignore(@runtime.require_run_author(pool, actor, repo))
        let name = if definition.name.is_empty() {
          workflow_path
        } else {
          definition.name
        }
        let run = pool.with_transaction(tx => {
          if scheduled_minute >= 0L {
            guard @queries.current_schedule(
                tx,
                scope.id,
                actor.id,
                scope.team_id,
                branch,
                schedule_revision,
                scheduled_minute,
              )
              is Some(_) else {
              raise @domain.Forbidden(
                message="schedule changed before snapshot",
              )
            }
          }
          if runner_group is Some(group) {
            guard @queries.available_runner_group(tx, group, scope.id)
              is Some(_) else {
              raise @domain.BadRequest(
                message="runner group is unavailable to this repository",
              )
            }
          }
          if scheduled_minute < 0L {
            for input in triggers.inputs {
              if input.kind == "environment" &&
                inputs.get(input.name) is Some(String(name)) &&
                !name.is_empty() {
                guard @queries.has_environment(tx, scope.id, name.to_lower()) else {
                  raise @domain.BadRequest(
                    message="Unknown repository deployment environment for input " +
                      input.name,
                  )
                }
              }
            }
          }
          let run = insert_run_snapshot(
            tx,
            Initial(run_trigger, {
              repository_id: scope.id,
              actor_id: actor.id,
              workflow_path,
              workflow_name: name,
              branch,
              sha,
              pin,
              source,
              definition,
              repository: context.repository,
            }),
          )
          if scheduled_minute >= 0L {
            ignore(
              @queries.record_schedule(
                tx,
                scope.id,
                workflow_path,
                scheduled_minute,
                run.id,
              ),
            )
          }
          run
        })
        (run, true)
      },
    )
    committed = true
    run
  })
}

///|
pub async fn rerun_run(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @runtime.RunNumber,
  selection~ : @runtime.RerunSelection = AllJobs,
  expected_mr~ : Int64? = None,
) -> @runtime.Run {
  let scope = @runtime.require_run_author(pool, actor, repo)
  let previous = @runtime.get_run(pool, actor, repo, number)
  guard previous.repository_id == scope.id else {
    raise @domain.NotFound(message="repository has changed")
  }
  let pin = "refs/moonhub/pipelines/" + @identity.random_hex(16)
  let rerun_request = @runtime.RerunRequest::new(
    actor.id,
    pin,
    previous,
    selection,
  )
  @repository.with_repository_write(pool, root, actor, scope, (scope, git_dir) => {
    ignore(@runtime.require_run_author(pool, actor, repo))
    let (merge_check_id, mr_number) = pool.with_read_snapshot(tx => {
      let merge_check_id = previous.merge_check_id
      let mr_number = if merge_check_id is Some(merge_check_id) {
        Some(
          require_rerunnable_merge_check(
            tx,
            scope.id,
            merge_check_id,
            previous.number,
            selection,
            from_merge_request=expected_mr is Some(_),
          ),
        )
      } else {
        None
      }
      if expected_mr is Some(number) && mr_number != Some(number) {
        raise @domain.BadRequest(
          message="Run does not belong to this merge request.",
        )
      }
      (merge_check_id, mr_number)
    })
    if mr_number is Some(number) {
      validate_merge_check_rerun_refs(pool, scope, git_dir, number)
    }
    let mut committed = false
    ignore(
      @gitops.merge_git(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input="create \{pin} \{previous.commit_sha}\n",
      ),
    )
    defer (if !committed {
      @async.protect_from_cancel(() => {
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref",
            "--no-deref",
            "-d",
            pin,
            previous.commit_sha,
          ]),
        )
      }) catch {
        _ => println("pipeline rerun snapshot cleanup failed for \{pin}")
      }
    })
    ignore(@runtime.require_run_author(pool, actor, repo))
    let run = pool.with_transaction(tx => {
      if merge_check_id is Some(merge_check_id) {
        // The pull request may have changed while the Git commands ran.
        ignore(
          require_rerunnable_merge_check(
            tx.reader(),
            scope.id,
            merge_check_id,
            previous.number,
            selection,
            from_merge_request=expected_mr is Some(_),
          ),
        )
      }
      if selection is AllJobsOnSavedRunner {
        match @runtime.rerun_environment_change(tx.reader(), previous.id) {
          Changed | MayChange => ()
          SavedUnavailable =>
            raise @domain.BadRequest(
              message="A saved runner image is no longer available. Rerun this check with the current runner configuration.",
            )
          Unchanged =>
            raise @domain.BadRequest(
              message="There is no different saved runner environment to replay. Rerun this check with the current runner configuration.",
            )
        }
      }
      let rerun = insert_run_snapshot(tx, Rerun(rerun_request))
      if merge_check_id is None {
        ignore(@queries.copy_environments(tx, rerun.id, previous.id))
      }
      if @queries.retired_rerun_label(tx, rerun.id) is Some(label) {
        let (retired, replacement) = if label == "windows-2022" {
          ("Windows Server 2022", "windows-2025")
        } else {
          ("Ubuntu 22.04", "ubuntu-24.04")
        }
        raise @domain.BadRequest(
          message="This rerun requires a retired \{retired} runner. Update the workflow to use \{replacement} and start a new run.",
        )
      }
      rerun
    })
    committed = true
    run
  })
}
