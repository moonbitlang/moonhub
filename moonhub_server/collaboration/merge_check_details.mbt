///|
pub struct MergeCheckResult {
  kind : String
  name : String
  job_id : @ids.JobId?
  state : String
  required : Bool
}

///|
pub struct MergeCheckDetail {
  path : String
  name : String
  state : String
  run_number : @ids.RunNumber?
  candidate : String
  completed : Bool
  error : String
  whole_required : Bool
  recorded_required : Bool
  results : Array[MergeCheckResult]
}

///|
fn check_result_state(status : String, conclusion : String) -> String {
  match status {
    "completed" => conclusion
    "in_progress" | "leased" => "running"
    "pending" | "waiting" | "requested" => "waiting"
    other => other
  }
}

///|
pub async fn merge_check_details(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  comparison : MergeRevision,
) -> Array[MergeCheckDetail] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = mr.head_sha == Some(comparison.source_sha) &&
    mr.target_sha == Some(comparison.target_sha) &&
    mr.target == comparison.target_branch &&
    mr.merge_base_sha == Some(comparison.base_sha) &&
    mr.status == "open" &&
    !mr.draft
  let requirements = if use_rules {
    required_merge_checks(pool, scope, mr.target)
  } else {
    []
  }
  let rules : Map[String, Array[(String, String)]] = Map([])
  let whole : Map[String, Bool] = Map([])
  for rule in requirements {
    let (path, kind, name) = rule.parts()
    if kind.is_empty() {
      whole[path] = true
    } else {
      rules.get_or_init(path, () => []).push((kind, name))
    }
  }
  let rows = @store.details(
    pool,
    mr.id,
    comparison.source_sha,
    comparison.target_sha,
    comparison.target_branch,
    comparison.base_sha,
    use_rules,
  )
  let groups : Map[String, MergeCheckDetail] = Map([])
  for row in rows {
    let path : String = row.workflow_path
    let raw_state : String = row.state
    let candidate = (row.commit_sha : String?).unwrap_or("")
    let run_id : @ids.RunId? = row.run_id
    let deferred = raw_state == "completed" &&
      run_id is None &&
      (row.conclusion : String) == "skipped"
    let results = []
    let selectors = rules.get(path).unwrap_or([])
    for kind in ["job", "check"] {
      let required = selectors.filter_map(pair => {
        let (selector_kind, name) = pair
        if selector_kind == kind {
          Some(name)
        } else {
          None
        }
      })
      let counts : Map[String, Int32] = Map([])
      let entries = if run_id is Some(id) {
        merge_result_rows(pool, scope.id, id, candidate, kind)
      } else {
        []
      }
      for entry in entries {
        if (entry.name : String?) is Some(name) && required.contains(name) {
          counts[name] = counts.get(name).unwrap_or(0) + 1
        }
      }
      for entry in entries {
        let configured_name : String? = entry.name
        let name = configured_name.unwrap_or(entry.job_key)
        let is_required = configured_name is Some(name) &&
          counts.get(name) == Some(1)
        results.push({
          kind,
          name,
          job_id: Some(entry.job_id),
          state: check_result_state(entry.status, entry.conclusion),
          required: is_required,
        })
      }
      for name in required {
        let count = counts.get(name).unwrap_or(0)
        if count != 1 {
          let state = if count > 1 {
            "ambiguous"
          } else if deferred {
            "deferred"
          } else if raw_state == "completed" || raw_state == "error" {
            "missing"
          } else {
            "waiting"
          }
          results.push({ kind, name, state, job_id: None, required: true, })
        }
      }
    }
    groups[path] = {
      path,
      name: (row.workflow_name : String?).unwrap_or(path),
      state: if deferred {
        "deferred"
      } else {
        check_result_state(raw_state, row.conclusion)
      },
      run_number: row.linked_run_number,
      candidate,
      completed: raw_state == "completed",
      error: row.last_error,
      whole_required: whole.contains(path),
      recorded_required: !use_rules && !(row.automatic : Bool),
      results,
    }
  }
  for selector in requirements {
    let (path, _, _) = selector.parts()
    if !groups.contains(path) {
      let results = rules
        .get(path)
        .unwrap_or([])
        .map(pair => {
          let (kind, name) = pair
          { kind, name, state: "waiting", job_id: None, required: true, }
        })
      groups[path] = {
        path,
        name: path,
        state: "waiting",
        run_number: None,
        candidate: "",
        completed: false,
        error: "",
        whole_required: whole.contains(path),
        recorded_required: false,
        results,
      }
    }
  }
  let paths = groups.keys().collect()
  paths.sort()
  paths.map(path => groups[path])
}

///|
// Include detached candidates and earlier attempts, including results replaced
// by a target-only refresh that generated no new source activity.
pub async fn merge_check_history(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[(String, String, Int64)] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @store.merge_check_history(pool, scope.id, mr.id)
}
