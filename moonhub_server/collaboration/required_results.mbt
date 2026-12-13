///|
fn required_result_selector(value : String) -> (String, String, String) raise {
  let parts = value.split("::").map(s => s.to_owned()).collect()
  if parts.length() == 1 {
    return (value, "", "")
  }
  guard parts.length() == 3 &&
    ["job", "check"].contains(parts[1]) &&
    !parts[2].trim().is_empty() &&
    parts[2].length() <= 200 &&
    !parts[2].iter().any(c => c.to_int() < 32) else {
    raise @domain.BadRequest(
      message="named results use workflow.yml::job::name or workflow.yml::check::name",
    )
  }
  (parts[0], parts[1], parts[2])
}

///|
async fn required_result_strings(
  tx : @database.DbReadSnapshot,
  repository : Int64,
  branch : String,
) -> Array[String] {
  tx
  .query_all(
    "SELECT workflow_path selector FROM branch_required_check WHERE repository_id=? AND branch=? AND whole_workflow=1 UNION ALL SELECT workflow_path || '::' || kind || '::' || name selector FROM branch_required_result WHERE repository_id=? AND branch=? ORDER BY selector",
    params=[repository, branch, repository, branch],
  )
  .map(r => r.get_name("selector"))
}

///|
async fn merge_result_rows(
  client : @database.DbClient,
  repository : Int64,
  run_id : Int64,
  candidate : String,
  kind : String,
) -> Array[@database.DbRow] {
  if kind == "job" {
    client.query_all(
      "SELECT j.id AS job_id, j.job_key, json_extract(COALESCE(d.definition_json,(SELECT value FROM json_each(r.definition_json,'$.jobs') WHERE json_extract(value,'$.id')=j.job_key)),'$.name') AS name, j.status, COALESCE(j.conclusion,'') AS conclusion FROM pipeline_job j JOIN pipeline_run r ON r.id=j.run_id LEFT JOIN pipeline_job_definition d ON d.job_id=j.id WHERE j.run_id=? ORDER BY j.ordinal,j.id",
      params=[run_id],
    )
  } else {
    client.query_all(
      "SELECT a.job_id, '' AS job_key, k.name, CASE WHEN a.status='completed' AND a.conclusion IN ('cancelled','lost','timed_out') THEN a.conclusion WHEN a.status<>'completed' AND k.status='completed' THEN 'pending' ELSE k.status END AS status, k.conclusion FROM pipeline_check_run k JOIN pipeline_job_attempt a ON a.id=k.attempt_id WHERE k.repository_id=? AND k.run_id=? AND k.head_sha=? AND a.number=(SELECT MAX(n.number) FROM pipeline_job_attempt n WHERE n.job_id=a.job_id) ORDER BY k.id",
      params=[repository, run_id, candidate],
    )
  }
}

///|
async fn named_results_readiness(
  client : @database.DbClient,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeReadiness {
  let mut waiting = Ready
  for
    rule in client.query_all(
      "SELECT * FROM branch_required_result WHERE repository_id=? AND branch=? ORDER BY workflow_path,kind,name",
      params=[scope.id, mr.target],
    ) {
    let path : String = rule.get_name("workflow_path")
    let kind : String = rule.get_name("kind")
    let name : String = rule.get_name("name")
    let label = path + " :: " + kind + " :: " + name
    // The current revision/generation and check's latest run identify the exact
    // candidate. Never accept an identically named result from a branch run.
    let run = client.query_opt(
      "SELECT r.id,r.commit_sha,c.state FROM merge_check c JOIN merge_request m ON m.id=c.merge_request_id LEFT JOIN pipeline_run r ON r.merge_check_id=c.id AND r.number=c.run_number AND r.repository_id=m.repository_id WHERE m.id=? AND c.version=m.current_version AND c.generation=m.check_generation AND c.workflow_path=?",
      params=[mr.id, path],
    )
    let rows = if run is Some(run) &&
      (run.get_name("id") : Int64?) is Some(run_id) {
      merge_result_rows(
        client,
        scope.id,
        run_id,
        run.get_name("commit_sha"),
        kind,
      ).filter(row => (row.get_name("name") : String?) == Some(name))
    } else {
      []
    }
    let state = run.map(row => (row.get_name("state") : String)).unwrap_or("")
    let readiness = if rows.is_empty() {
      let message = if state == "completed" || state == "error" {
        "Required result is missing: " + label
      } else {
        "Waiting for required result: " + label
      }
      incomplete_required_check(state, message)
    } else if rows.length() != 1 {
      Blocked("checks_failed", "Required result is ambiguous: " + label)
    } else {
      let status : String = rows[0].get_name("status")
      if status == "completed" &&
        (rows[0].get_name("conclusion") : String) == "success" {
        Ready
      } else {
        let message = "Required result has not passed: " + label
        if ["completed", "cancelled", "lost", "timed_out"].contains(status) {
          Blocked("checks_failed", message)
        } else {
          incomplete_required_check(state, message)
        }
      }
    }
    match readiness {
      Blocked(_, _) => return readiness
      Waiting(_, _) if waiting is Ready => waiting = readiness
      _ => ()
    }
  }
  waiting
}
