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
    if kind == "status" {
      continue
    }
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
    let (path, kind, _) = selector.parts()
    if kind == "status" {
      continue
    }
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

///|
#derive(ToJson)
pub(all) struct MergeCheckAnnotation {
  workflow : String
  run_number : Int64
  job_id : Int64
  job_name : String
  job_state : String
  step_id : String
  severity : String
  title : String
  message : String
  file : String
  line : Int32
  end_line : Int32
  column : Int32
  end_column : Int32
}

///|
fn normalize_annotation_file(raw : String) -> String {
  let mut normalized = raw.trim().to_owned().replace(old="\\", new="/")
  while normalized.has_prefix("./") {
    normalized = normalized[2:].to_owned()
  }
  while normalized.has_prefix("/") {
    normalized = normalized[1:].to_owned()
  }
  normalized
}

///|
fn annotation_severity_rank(severity : String) -> Int32 {
  match severity {
    "error" => 0
    "warning" => 1
    _ => 2
  }
}

///|
fn json_int_field(fields : Map[String, Json], key : String) -> Int32 {
  match fields.get(key) {
    Some(Number(n, ..)) if n >= 0.0 && n <= 2147483647.0 => n.to_int()
    _ => 0
  }
}

///|
fn json_string_field(fields : Map[String, Json], key : String) -> String {
  match fields.get(key) {
    Some(String(s)) => s
    _ => ""
  }
}

///|
/// Return structured CI diagnostics from persisted check-run reports for one MR
/// comparison revision so the Changes diff workspace can surface failures inline.
pub async fn merge_check_annotations(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  comparison : MergeRevision,
) -> Array[MergeCheckAnnotation] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = mr.head_sha == Some(comparison.source_sha) &&
    mr.target_sha == Some(comparison.target_sha) &&
    mr.target == comparison.target_branch &&
    mr.merge_base_sha == Some(comparison.base_sha) &&
    mr.status == "open" &&
    !mr.draft
  let rows = @store.check_reports(
    pool,
    mr.id,
    comparison.source_sha,
    comparison.target_sha,
    comparison.target_branch,
    comparison.base_sha,
    use_rules,
  )
  let items : Array[MergeCheckAnnotation] = []
  for row in rows {
    let parsed = @json.parse(row.content_json) catch { _ => continue }
    guard parsed is { "entries": Array(entries), .. } else { continue }
    let workflow = row.workflow_name.unwrap_or(row.workflow_path)
    let job_name = row.job_name.unwrap_or(row.job_key)
    let job_state = check_result_state(row.job_status, row.job_conclusion)
    for entry in entries {
      guard entry
        is { "step_id": String(step_id), "annotations": Array(annotations), .. } else {
        continue
      }
      for raw in annotations {
        guard raw is Object(fields) else { continue }
        let severity = json_string_field(fields, "severity")
        guard ["error", "warning", "notice"].contains(severity) else {
          continue
        }
        let message = json_string_field(fields, "message")
        let title = json_string_field(fields, "title")
        if message.is_empty() && title.is_empty() {
          continue
        }
        let file = normalize_annotation_file(json_string_field(fields, "file"))
        let line = json_int_field(fields, "line")
        let end_line = json_int_field(fields, "end_line")
        let column = json_int_field(fields, "column")
        let end_column = json_int_field(fields, "end_column")
        items.push({
          workflow,
          run_number: row.run_number.0,
          job_id: row.job_id.0,
          job_name,
          job_state,
          step_id,
          severity,
          title,
          message,
          file,
          line,
          end_line: if end_line >= line {
            end_line
          } else {
            line
          },
          column,
          end_column,
        })
        if items.length() >= 200 {
          break
        }
      }
      if items.length() >= 200 {
        break
      }
    }
    if items.length() >= 200 {
      break
    }
  }
  items.sort_by((a, b) => {
    let sev = annotation_severity_rank(a.severity).compare(
      annotation_severity_rank(b.severity),
    )
    if sev != 0 {
      sev
    } else if a.file != b.file {
      a.file.compare(b.file)
    } else if a.line != b.line {
      a.line.compare(b.line)
    } else {
      a.job_id.compare(b.job_id)
    }
  })
  items
}

///|
/// Return persisted CI annotations for `mr`'s current comparison when available.
pub async fn current_merge_check_annotations(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[MergeCheckAnnotation] {
  guard mr.head_sha is Some(_) &&
    mr.target_sha is Some(_) &&
    mr.merge_base_sha is Some(_) else {
    return []
  }
  let comparison = current_comparison(mr) catch { _ => return [] }
  merge_check_annotations(pool, scope, mr, comparison)
}

///|
pub struct MergeAcceptanceReport {
  workflow : String
  run_number : Int64
  item : @v1.AcceptanceReportItem
}

///|
/// Load read-only structured acceptance reports for one MR comparison revision
/// using the same RFC 0004 evaluation logic as the Native API, CLI, and MCP.
pub async fn merge_check_acceptance_reports(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  comparison : MergeRevision,
) -> Array[MergeAcceptanceReport] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = mr.head_sha == Some(comparison.source_sha) &&
    mr.target_sha == Some(comparison.target_sha) &&
    mr.target == comparison.target_branch &&
    mr.merge_base_sha == Some(comparison.base_sha) &&
    mr.status == "open" &&
    !mr.draft
  let rows = @store.check_acceptance_reports(
    pool,
    mr.id,
    comparison.source_sha,
    comparison.target_sha,
    comparison.target_branch,
    comparison.base_sha,
    use_rules,
  )
  let parsed : Array[
    (@store.CheckAcceptanceRow, @acceptance.AcceptanceReportDocument),
  ] = []
  let seen : Map[Int64, Bool] = Map([])
  let all_ids : Array[Int64] = []
  for row in rows {
    let doc = @acceptance.parse_and_validate_acceptance_report_json(
      row.payload_json,
    ) catch {
      _ => continue
    }
    for id in doc.artifact_ids() {
      if !seen.contains(id) {
        seen[id] = true
        all_ids.push(id)
      }
    }
    parsed.push((row, doc))
  }
  let available : Map[Int64, Int64] = Map([])
  if !all_ids.is_empty() {
    for pair in @store.available_evidence_runs(pool, scope.id, all_ids) {
      available[pair.0] = pair.1
    }
  }
  let repo = scope.repo
  let out : Array[MergeAcceptanceReport] = []
  for pair in parsed {
    let (row, doc) = pair
    let (summary_status, checks) = @acceptance.evaluate_acceptance_report(doc, resolve_evidence=raw_id => {
      match @acceptance.parse_acceptance_artifact_id(raw_id) {
        Some(art_id) =>
          match available.get(art_id) {
            Some(run_id) =>
              (
                true,
                Some(
                  "/\{repo.owner}/\{repo.name}/actions/runs/\{run_id}/artifacts/\{art_id}",
                ),
              )
            None => (false, None)
          }
        None => (false, None)
      }
    })
    out.push({
      workflow: row.workflow_name.unwrap_or(row.workflow_path),
      run_number: row.run_number.0,
      item: {
        attempt_id: row.attempt_id,
        reused_from_attempt_id: row.reused_from_attempt_id,
        job_id: row.job_id,
        job_key: row.job_key,
        job_name: row.job_name.unwrap_or(row.job_key),
        job_status: row.job_status,
        job_conclusion: row.job_conclusion,
        step_id: row.step_id,
        version: doc.version,
        suite: doc.suite,
        profile: doc.profile,
        candidate_sha: doc.candidate_sha,
        baseline_sha: doc.baseline_sha,
        summary_status,
        created_at: row.created_at,
        checks,
      },
    })
  }
  out
}

///|
pub struct MergeDeploymentLink {
  environment : String
  url : String
  state : String
  job_id : Int64
  job_key : String
  run_number : Int64
  candidate_sha : String
}

///|
/// Return generic HTTPS deployment links strictly bound to the MR's current
/// comparison revision, check generation, and candidate SHA (RFC 0002).
pub async fn merge_check_deployment_links(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  comparison : MergeRevision,
) -> Array[MergeDeploymentLink] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let use_rules = mr.head_sha == Some(comparison.source_sha) &&
    mr.target_sha == Some(comparison.target_sha) &&
    mr.target == comparison.target_branch &&
    mr.merge_base_sha == Some(comparison.base_sha) &&
    mr.status == "open" &&
    !mr.draft
  @store.check_deployment_links(
    pool,
    mr.id,
    comparison.source_sha,
    comparison.target_sha,
    comparison.target_branch,
    comparison.base_sha,
    use_rules,
  )
  .filter(row => row.url.has_prefix("https://"))
  .map(row => {
    environment: row.environment,
    url: row.url,
    state: row.state,
    job_id: row.job_id.0,
    job_key: row.job_key,
    run_number: row.run_number.0,
    candidate_sha: row.candidate_sha,
  })
}

///|
pub async fn current_merge_check_deployment_links(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[MergeDeploymentLink] {
  guard mr.head_sha is Some(_) &&
    mr.target_sha is Some(_) &&
    mr.merge_base_sha is Some(_) else {
    return []
  }
  let comparison = current_comparison(mr) catch { _ => return [] }
  merge_check_deployment_links(pool, scope, mr, comparison)
}
