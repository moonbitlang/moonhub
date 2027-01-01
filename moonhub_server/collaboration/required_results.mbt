///|
pub fn parse_required_check(value : String) -> @v1.RequiredCheck raise {
  let parts = value.split("::").map(s => s.to_owned()).collect()
  if parts.length() == 1 {
    return Workflow(value)
  }
  if parts.length() == 3 && parts[0] == "app" {
    return Status(parts[1], parts[2])
  }
  guard parts.length() == 3 && ["job", "check"].contains(parts[1]) else {
    raise @domain.BadRequest(
      message="named results use workflow.yml::job::name, workflow.yml::check::name, or app::slug::status",
    )
  }
  if parts[1] == "job" {
    Job(parts[0], parts[2])
  } else {
    Check(parts[0], parts[2])
  }
}

///|
async fn merge_result_rows(
  client : @database.Database,
  repository : @domain.RepositoryId,
  run_id : @ids.RunId,
  candidate : String,
  kind : String,
) -> Array[@store.ResultEntry] {
  if kind == "job" {
    @store.jobs(client, run_id)
  } else {
    @store.check_runs(client, repository, run_id, candidate)
  }
}

///|
async fn named_results_readiness(
  client : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeReadiness {
  let mut waiting : MergeReadiness = Ready
  for rule in @store.named_results(client, scope.id, mr.target) {
    let (path, kind, name) = rule.parts()
    let label = path + " :: " + kind + " :: " + name
    // The current revision/generation and check's latest run identify the exact
    // candidate. Never accept an identically named result from a branch run.
    let run = @store.current_run(client, mr.id, path)
    if run is Some(row) &&
      row.conclusion == Some("skipped") &&
      row.id is None &&
      @store.enabled(client, scope.id, mr.target) is Some(_) {
      continue
    }
    let readiness = named_result_readiness(
      client,
      scope.id,
      run,
      kind,
      name,
      label,
    )
    match readiness {
      Blocked(..) => return readiness
      Waiting(..) if waiting is Ready => waiting = readiness
      _ => ()
    }
  }
  waiting
}

///|
async fn named_result_readiness(
  client : @database.Database,
  repository : @domain.RepositoryId,
  run : @store.Run?,
  kind : String,
  name : String,
  label : String,
  deadline_ms? : Int64,
) -> MergeReadiness {
  let rows = if run is Some(run) && (run.id : @ids.RunId?) is Some(run_id) {
    merge_result_rows(
      client,
      repository,
      run_id,
      run.commit_sha.unwrap_or(""),
      kind,
    )
  } else {
    []
  }
  let state = run.map(row => (row.state : String)).unwrap_or("")
  // An unscheduled job can still resolve to the required name and make it
  // ambiguous. A template's fallback ID is only a display value.
  let pending_name = rows.any(row => row.name_pending)
  let rows = rows.filter(row => {
    !row.name_pending && (row.name : String?) == Some(name)
  })
  if rows.is_empty() {
    let message = if state == "completed" || state == "error" {
      "Required result is missing: " + label
    } else {
      "Waiting for required result: " + label
    }
    incomplete_required_check(state, message)
  } else if rows.length() != 1 {
    Blocked(
      code="checks_failed",
      message="Required result is ambiguous: " + label,
    )
  } else {
    let status : String = rows[0].status
    if status == "completed" && (rows[0].conclusion : String) == "success" {
      let finished : Int64? = rows[0].finished_at_ms
      if deadline_ms is Some(deadline) &&
        finished is Some(time) &&
        time >= deadline {
        Blocked(
          code="checks_failed",
          message="Merge group required checks timed out.",
        )
      } else if pending_name {
        incomplete_required_check(state, "Waiting for job names: " + label)
      } else {
        Ready
      }
    } else {
      let message = "Required result has not passed: " + label
      if ["completed", "cancelled", "lost", "timed_out"].contains(status) {
        Blocked(code="checks_failed", message~)
      } else {
        incomplete_required_check(state, message)
      }
    }
  }
}
