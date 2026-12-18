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
  version : Int64,
) -> Array[MergeCheckDetail] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = version == mr.version && mr.status == "open" && !mr.draft
  let requirements = if use_rules {
    required_merge_checks(pool, scope, mr.target)
  } else {
    []
  }
  let rules : Map[String, Array[(String, String)]] = Map([])
  let whole : Map[String, Bool] = Map([])
  for rule in requirements {
    let (path, kind, name) = required_result_selector(rule)
    if kind.is_empty() {
      whole[path] = true
    } else {
      rules.get_or_init(path, () => []).push((kind, name))
    }
  }
  pool.with_client(client => {
    let sql =
      #|SELECT c.*, r.id AS run_id, r.number AS linked_run_number, r.workflow_name, r.commit_sha
      #|FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id
      #|LEFT JOIN pipeline_current_run r ON r.merge_check_id = c.id AND r.number = c.run_number AND r.repository_id = m.repository_id
      #|WHERE m.id = ? AND c.version = ? AND c.generation = CASE WHEN ? AND c.version = m.current_version
      #|THEN m.check_generation ELSE (SELECT MAX(n.generation) FROM merge_check n WHERE n.merge_request_id = c.merge_request_id AND n.version = c.version) END
      #|ORDER BY c.workflow_path
    let rows = client.query_all(sql, params=[mr.id, version, use_rules])
    let groups : Map[String, MergeCheckDetail] = Map([])
    for row in rows {
      let path : String = row.get_name("workflow_path")
      let raw_state : String = row.get_name("state")
      let candidate = (row.get_name("commit_sha") : String?).unwrap_or("")
      let run_id : @ids.RunId? = row.get_name("run_id")
      let deferred = raw_state == "completed" &&
        run_id is None &&
        (row.get_name("conclusion") : String) == "skipped"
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
          merge_result_rows(client, scope.id, id, candidate, kind)
        } else {
          []
        }
        for entry in entries {
          if (entry.get_name("name") : String?) is Some(name) &&
            required.contains(name) {
            counts[name] = counts.get(name).unwrap_or(0) + 1
          }
        }
        for entry in entries {
          let configured_name : String? = entry.get_name("name")
          let name = configured_name.unwrap_or(entry.get_name("job_key"))
          let is_required = configured_name is Some(name) &&
            counts.get(name) == Some(1)
          results.push({
            kind,
            name,
            job_id: Some(entry.get_name("job_id")),
            state: check_result_state(
              entry.get_name("status"),
              entry.get_name("conclusion"),
            ),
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
        name: (row.get_name("workflow_name") : String?).unwrap_or(path),
        state: if deferred {
          "deferred"
        } else {
          check_result_state(raw_state, row.get_name("conclusion"))
        },
        run_number: row.get_name("linked_run_number"),
        candidate,
        completed: raw_state == "completed",
        error: row.get_name("last_error"),
        whole_required: whole.contains(path),
        recorded_required: !use_rules && !(row.get_name("automatic") : Bool),
        results,
      }
    }
    for selector in requirements {
      let (path, _, _) = required_result_selector(selector)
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
  })
}
