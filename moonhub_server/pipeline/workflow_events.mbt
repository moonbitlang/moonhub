///|
pub async fn dispatch_repository_event(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  event_type : String,
  payload : Map[String, Json],
  request_id~ : String = "",
) -> Int64 {
  let scope = @runtime.require_run_author(pool, actor, repo)
  guard !event_type.is_empty() &&
    event_type.length() <= 100 &&
    !event_type.contains("\u0000") &&
    payload.length() <= 10 &&
    @utf8.encode(ToJson::to_json(payload).stringify()).length() <= 65535 else {
    raise @domain.BadRequest(
      message="repository dispatch requires an event type and at most 10 payload fields / 65535 bytes",
    )
  }
  guard request_id.length() <= 100 &&
    request_id
    .iter()
    .all(c => {
      c.is_ascii_alphabetic() || c.is_ascii_digit() || ['_', '-'].contains(c)
    }) else {
    raise @domain.BadRequest(message="invalid dispatch request ID")
  }
  let key = "dispatch:" +
    (if request_id.is_empty() { @identity.random_hex(16) } else { request_id })
  @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
    ignore(@runtime.require_run_author(pool, actor, repo))
    let existing = pool.with_client(c => {
      @queries.existing_event(c, scope.id, key)
    })
    if existing is Some(existing) {
      let saved : @runtime.DispatchEvent = @json.from_json(
        @json.parse((existing.payload_json : String)),
      ) catch {
        _ =>
          raise @runtime.Conflict(
            "dispatch request ID already has another payload",
          )
      }
      guard saved.action == event_type && saved.client_payload == payload else {
        raise @runtime.Conflict(
          "dispatch request ID already has another payload",
        )
      }
      return existing.id
    }
    let branch : String = pool.with_client(c => {
      @queries.event_branch(c, scope.id)
    })
    let sha = @gitops.branch_sha(dir, branch)
    let pin = "refs/moonhub/dispatch/" + @identity.hash_token(key)
    let mut committed = false
    ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, sha]))
    defer (if !committed {
      @async.protect_from_cancel(() => {
        ignore(
          @gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", pin, sha]),
        )
      }) catch {
        _ => println("dispatch snapshot cleanup failed")
      }
    })
    ignore(@runtime.require_run_author(pool, actor, repo))
    let event = ToJson::to_json(@runtime.DispatchEvent::{
      action: event_type,
      client_payload: payload,
      repository: { full_name: repo.owner + "/" + repo.name, },
      reference: "refs/heads/" + branch,
    })
    let id : Int64 = pool.with_client(c => {
      @queries.insert_event(
        c,
        scope.id,
        actor.id,
        key,
        branch,
        sha,
        event.stringify(),
      )
    })
    committed = true
    id
  })
}

///|
pub async fn run_next_workflow_event(
  pool : @database.Database,
  root : String,
) -> Bool {
  let selected = pool.with_client(c => @queries.next_event(c))
  guard selected is Some(selected) else { return false }
  let id : Int64 = selected.id
  let repo : @domain.RepoId = { owner: selected.owner, name: selected.repo, }
  errdefer @async.protect_from_cancel(() => {
    pool.with_client(c => ignore(@queries.defer_event(c, id))) catch {
      _ => ()
    }
  })
  let mut diagnostic = ""
  try {
    let actor = @identity.active_user_by_name(pool, selected.actor)
    let scope = @runtime.require_run_author(pool, actor, repo)
    @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
      let row = pool.with_client(c => @queries.load_event(c, id))
      if (row.state : String) != "pending" {
        return
      }
      let branch : String = row.branch
      let name : String = row.event_name
      let pin = "refs/moonhub/workflow-events/" + id.to_string()
      let sha = match (row.commit_sha : String?) {
        Some(sha) => sha
        None => {
          guard !branch.is_empty() && branch != "HEAD" else {
            raise @domain.BadRequest(
              message="completion workflows require a configured default branch",
            )
          }
          let (code, value) = @gitops.merge_git_command(dir, [
            "rev-parse", "--verify", "--quiet", pin,
          ])
          if code == 0 {
            value.trim().to_owned()
          } else {
            @gitops.branch_sha(dir, branch)
          }
        }
      }
      guard @gitops.valid_commit_sha(sha) else {
        raise @domain.BadRequest(message="invalid workflow event commit")
      }
      ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, sha]))
      pool.with_client(c => ignore(@queries.pin_event(c, sha, id)))
      let payload = @json.parse((row.payload_json : String))
      let event_id = @runtime.WorkflowEventId::new(id)
      let run_trigger : @runtime.RunTrigger = match name {
        "workflow_run" => WorkflowCompleted(event_id, @json.from_json(payload))
        "pull_request" => PullRequest(event_id, @json.from_json(payload))
        "repository_dispatch" =>
          RepositoryDispatch(event_id, @json.from_json(payload))
        _ => raise @domain.BadRequest(message="unknown workflow event")
      }
      let context = run_trigger.context(repo.path(), sha)
      let output = @gitops.merge_git(dir, ["ls-tree", sha, ".github/workflows/"])
      let paths = @domain.split_lines(output)
        .iter()
        .filter_map(line => line.split_once("\t").map(p => p.1.to_owned()))
        .filter(p => p.has_suffix(".yml") || p.has_suffix(".yaml"))
        .collect()
      guard paths.length() <= 64 else {
        raise @domain.BadRequest(
          message="event revision contains more than 64 workflows",
        )
      }
      let mut changes : Array[String]? = None
      let mut changes_loaded = false
      for path in paths {
        if pool.with_client(c => @queries.event_run(c, id, path)) is Some(_) {
          continue
        }
        try {
          @runtime.validate_workflow_path(path)
          let source = read_workflow_source(dir, sha, path)
          let trigger = @workflow.triggers(source)
          let matches = match run_trigger {
            RepositoryDispatch(_, value) =>
              trigger.matches_repository_dispatch(value.action)
            WorkflowCompleted(_, value) =>
              trigger.matches_workflow_run(
                value.workflow_run.name,
                value.workflow_run.head_branch,
              )
            PullRequest(_, value) => {
              let action = value.action
              let head_sha = value.pull_request.head.sha
              let base_sha = value.pull_request.base.sha
              let base = value.pull_request.base.reference
              if !changes_loaded &&
                (
                  !trigger.pull_request_filters.paths.is_empty() ||
                  !trigger.pull_request_filters.paths_ignore.is_empty()
                ) {
                changes = try {
                  if @gitops.valid_commit_sha(head_sha) &&
                    @gitops.valid_commit_sha(base_sha) {
                    let (code, output) = @gitops.merge_git_command(dir, [
                      "merge-base", "--all", base_sha, head_sha,
                    ])
                    let bases = @domain.split_lines(output)
                    if code == 0 && bases.length() == 1 {
                      changed_paths(dir, bases[0], head_sha)
                    } else {
                      None
                    }
                  } else {
                    None
                  }
                } catch {
                  @gitops.Failure(_) => None
                  err => raise err
                }
                changes_loaded = true
              }
              trigger.matches_pull_request(action, branch=base, paths=changes)
            }
            _ => false
          }
          if !matches {
            continue
          }
          let definition = @workflow.resolve_context(
            read_workflow_definition(dir, sha, source),
            context,
          )
          let run_pin = pin + "/" + @identity.hash_token(path)
          // Git refs cannot have both a name and its children, so use a separate namespace.
          let run_pin = run_pin.replace_all(
            old="refs/moonhub/workflow-events/",
            new="refs/moonhub/pipelines/events/",
          )
          ignore(
            @gitops.merge_git(dir, ["update-ref", "--no-deref", run_pin, sha]),
          )
          @runtime.with_source_archive(pool, dir, run_pin, sha, definition, () => {
            ignore(@runtime.require_run_author(pool, actor, repo))
            pool.with_client(c => {
              c.with_transaction(tx => {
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
                      pin: run_pin,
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
          @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) =>
            if diagnostic.is_empty() {
              diagnostic = path + ": " + message
            }
          err => raise err
        }
      }
    })
  } catch {
    @domain.BadRequest(message~)
    | @domain.NotFound(message~)
    | @domain.Forbidden(message~)
    | @domain.Unauthorized(message~) => diagnostic = message
    err => raise err
  }
  pool.with_client(c => ignore(@queries.finish_event(c, diagnostic, id)))
  true
}
