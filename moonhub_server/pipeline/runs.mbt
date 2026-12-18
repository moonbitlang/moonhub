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
      let previous = pool.with_client(c => {
        let config = c.query_opt(
          "SELECT actor_id FROM pipeline_schedule_config WHERE repository_id=? AND enabled=1",
          params=[scope.id],
        )
        guard config is Some(config) &&
          (config.get_name("actor_id") : @domain.UserId) == actor.id else {
          raise @domain.Forbidden(message="scheduled execution is disabled")
        }
        c.query_opt(
          "SELECT r.* FROM pipeline_schedule_tick t JOIN pipeline_run r ON r.id=t.run_id WHERE t.repository_id=? AND t.workflow_path=? AND t.minute=?",
          params=[scope.id, workflow_path, scheduled_minute],
        )
      })
      if previous is Some(previous) {
        return @runtime.get_run(pool, actor, repo, previous.get_name("number"))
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
    let context : @workflow.RunContext = {
      repository: repo.owner + "/" + repo.name,
      sha,
      event_name: if scheduled_minute >= 0L {
        "schedule"
      } else {
        "workflow_dispatch"
      },
      head_ref: "",
      base_ref: "",
      inputs,
      variables: Map([]),
      release_tag: None,
      event: None,
    }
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
        let run = pool.with_client(client => {
          client.with_transaction(tx => {
            if scheduled_minute >= 0L {
              guard tx.query_opt(
                  (
                    #|SELECT s.repository_id FROM pipeline_schedule_config s
                    #|JOIN repository r ON r.id=s.repository_id
                    #|JOIN "user" u ON u.id=s.actor_id
                    #|LEFT JOIN team_member tm ON tm.team_id=r.team_id AND tm.user_id=u.id
                    #|WHERE s.repository_id=? AND s.enabled=1 AND s.actor_id=?
                    #|AND u.status='active' AND (u.is_site_admin=1 OR tm.role IN ('owner','admin'))
                    #|AND r.ready=1 AND r.team_id=? AND r.default_branch=? AND s.scan_revision=?
                    #|AND (s.polled_minute<? OR EXISTS (SELECT 1 FROM pipeline_schedule_retry f
                    #|  WHERE f.repository_id=s.repository_id AND f.minute=?))
                  ),
                  params=[
                    scope.id,
                    actor.id,
                    scope.team_id,
                    branch,
                    schedule_revision,
                    scheduled_minute,
                    scheduled_minute,
                  ],
                )
                is Some(_) else {
                raise @domain.Forbidden(
                  message="schedule changed before snapshot",
                )
              }
            }
            if runner_group is Some(group) {
              guard tx.query_opt(
                  "SELECT g.id FROM pipeline_runner_group g JOIN pipeline_runner_group_repository r ON r.group_id=g.id WHERE g.name=? AND r.repository_id=?",
                  params=[group, scope.id],
                )
                is Some(_) else {
                raise @domain.BadRequest(
                  message="runner group is unavailable to this repository",
                )
              }
            }
            let run = insert_run_snapshot(tx, {
              repository_id: scope.id,
              actor_id: actor.id,
              workflow_path,
              workflow_name: name,
              branch,
              sha,
              pin,
              source,
              definition,
              context: Some(context),
              origin: Initial(
                if scheduled_minute >= 0L {
                  Schedule
                } else {
                  Manual
                },
              ),
            })
            if scheduled_minute >= 0L {
              ignore(
                tx.execute(
                  "INSERT INTO pipeline_schedule_tick(repository_id,workflow_path,minute,run_id) VALUES(?,?,?,?)",
                  params=[scope.id, workflow_path, scheduled_minute, run.id],
                ),
              )
            }
            run
          })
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
  number : Int64,
  failed_only~ : Bool = false,
  expected_mr~ : Int64? = None,
  use_saved_runner~ : Bool = false,
) -> @runtime.Run {
  let scope = @runtime.require_run_author(pool, actor, repo)
  let previous = @runtime.get_run(pool, actor, repo, number)
  guard !previous.context
    .map(context => context.event_name == "merge_group")
    .unwrap_or(false) else {
    raise @domain.BadRequest(
      message="Requeue the pull request to check a new merge group.",
    )
  }
  guard previous.state is Completed else {
    raise @domain.BadRequest(
      message="This run is still in progress. Wait for it to finish, then retry.",
    )
  }
  @repository.with_repository_write(pool, root, actor, scope, (scope, git_dir) => {
    ignore(@runtime.require_run_author(pool, actor, repo))
    let (merge_check_id, mr_number) = pool.with_client(client => {
      client.with_read_snapshot(tx => {
        let merge_check_id : Int64 = tx
          .query_one(
            "SELECT COALESCE(merge_check_id, 0) AS check_id FROM pipeline_current_run WHERE id = ?",
            params=[previous.id],
          )
          .get_name("check_id")
        let mr_number = if merge_check_id == 0L {
          None
        } else {
          Some(
            require_rerunnable_merge_check(
              tx,
              scope.id,
              merge_check_id,
              previous.number,
              failed_only,
              from_merge_request=expected_mr is Some(_),
            ),
          )
        }
        if expected_mr is Some(number) && mr_number != Some(number) {
          raise @domain.BadRequest(
            message="Run does not belong to this merge request.",
          )
        }
        (merge_check_id, mr_number)
      })
    })
    guard !use_saved_runner || (merge_check_id != 0L && !failed_only) else {
      raise @domain.BadRequest(
        message="Using a saved runner image requires a full merge request check rerun.",
      )
    }
    if mr_number is Some(number) {
      validate_merge_check_rerun_refs(pool, scope, git_dir, number)
    }
    let pin = "refs/moonhub/pipelines/" + @identity.random_hex(16)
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
    let run = pool.with_client(client => {
      client.with_transaction(tx => {
        if merge_check_id != 0L {
          // The pull request may have changed while the Git commands ran.
          ignore(
            require_rerunnable_merge_check(
              tx.reader(),
              scope.id,
              merge_check_id,
              previous.number,
              failed_only,
              from_merge_request=expected_mr is Some(_),
            ),
          )
        }
        if use_saved_runner {
          match @runtime.rerun_environment_change(tx.reader(), previous.id) {
            @runtime.Changed | @runtime.MayChange => ()
            @runtime.SavedUnavailable =>
              raise @domain.BadRequest(
                message="A saved runner image is no longer available. Rerun this check with the current runner configuration.",
              )
            @runtime.Unchanged =>
              raise @domain.BadRequest(
                message="There is no different saved runner environment to replay. Rerun this check with the current runner configuration.",
              )
          }
        }
        let rerun = insert_run_snapshot(tx, {
          repository_id: scope.id,
          actor_id: actor.id,
          workflow_path: previous.workflow_path,
          workflow_name: previous.workflow_name,
          branch: previous.source_branch,
          sha: previous.commit_sha,
          pin,
          source: previous.workflow_source,
          definition: previous.definition,
          context: previous.context,
          origin: Rerun({
            source_run: previous.id,
            check: if merge_check_id == 0L {
              None
            } else {
              Some(merge_check_id)
            },
            jobs: if failed_only {
              FailedJobs
            } else {
              AllJobs
            },
            runner: if use_saved_runner {
              SavedRunner
            } else {
              CurrentRunner
            },
          }),
        })
        if merge_check_id == 0L {
          ignore(
            tx.execute(
              "INSERT INTO pipeline_job_environment(job_id,environment_json) SELECT current.id,pinned.environment_json FROM pipeline_job current JOIN pipeline_job old ON old.job_key=current.job_key JOIN pipeline_job_environment pinned ON pinned.job_id=old.id WHERE current.run_id=? AND old.run_id=?",
              params=[rerun.id, previous.id],
            ),
          )
        }
        rerun
      })
    })
    committed = true
    run
  })
}
