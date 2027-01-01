///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceWriteResponse {
  version : Int32
  attempt_id : @v1.AttemptId
  suite : String
  summary_status : String
  candidate_sha : String
  lease_until_ms : String
  cancel_requested : Bool
}

///|
pub(all) struct AcceptanceWriteOutcome {
  created : Bool
  response : AcceptanceWriteResponse
}

///|
/// Validate, authorize, and store a structured RFC 0004 v1 acceptance report
/// submitted by a running job attempt via `PUT /-/runner-api/v1/attempts/:id/acceptance-reports/:suite`.
pub async fn Coordinator::write_acceptance_report(
  self : Coordinator,
  id : AttemptId,
  token : String,
  path_suite : String,
  raw_body : String,
) -> AcceptanceWriteOutcome {
  guard @utf8.encode(raw_body).length() <=
    @acceptance.acceptance_envelope_max_bytes else {
    raise LogLimit
  }
  @acceptance.reject_duplicate_json_keys(raw_body) catch {
    @acceptance.InvalidAcceptanceReport(msg) =>
      raise @domain.BadRequest(message=msg)
    @acceptance.AcceptanceReportTooLarge(_) => raise LogLimit
  }
  let parsed = @json.parse(raw_body, preserve_number_repr=true) catch {
    _ => raise @domain.BadRequest(message="invalid JSON body")
  }
  guard parsed is Object(fields) else {
    raise @domain.BadRequest(message="JSON object required")
  }
  for key, _ in fields {
    guard ["version", "execution_id", "step_id", "report"].contains(key) else {
      raise @domain.BadRequest(message="unsupported request field: " + key)
    }
  }
  if fields.get("version") is Some(ver) {
    match ver {
      Number(n, repr=raw) => {
        let exact = n == 1.0 &&
          (match raw {
            None => true
            Some(text) =>
              !text.contains(".") && !text.contains("e") && !text.contains("E")
          })
        guard exact else {
          raise @domain.BadRequest(message="unsupported protocol version")
        }
      }
      _ => raise @domain.BadRequest(message="unsupported protocol version")
    }
  }
  let execution_id = match fields.get("execution_id") {
    Some(String(v)) if !v.is_empty() && v.length() <= 128 => v
    _ => raise @domain.BadRequest(message="execution_id is required")
  }
  let step_id = match fields.get("step_id") {
    Some(String(v)) if !v.is_empty() &&
      v.length() <= 256 &&
      !v.iter().any(c => c.to_int() < 32 || c.to_int() == 127) => v
    _ => raise @domain.BadRequest(message="step_id is required")
  }
  let report_json = match fields.get("report") {
    Some(value) => value
    None => raise @domain.BadRequest(message="report object is required")
  }
  let report_text_raw = report_json.stringify()
  let report_bytes = @utf8.encode(report_text_raw).length()
  guard report_bytes <= @acceptance.acceptance_report_max_bytes else {
    raise LogLimit
  }
  let doc = @acceptance.validate_acceptance_report_json(report_json) catch {
    @acceptance.InvalidAcceptanceReport(msg) =>
      raise @domain.BadRequest(message=msg)
    @acceptance.AcceptanceReportTooLarge(_) => raise LogLimit
  }
  guard @acceptance.valid_acceptance_id(path_suite) && path_suite == doc.suite else {
    raise @domain.BadRequest(
      message="suite path parameter must match report.suite",
    )
  }
  self.authenticate_attempt(id, token)
  let digest = @identity.hash_token(raw_body)
  let (summary_status, _) = @acceptance.evaluate_acceptance_report(doc)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let now = (self.clock)()
    let live = live_attempt(tx.reader(), id, execution_id, now)
    guard live.job().reports else {
      raise @domain.Forbidden(
        message="reporting is unavailable for this snapshot",
      )
    }
    let row = load_live_attempt(tx, id, token, now)
    let state = lease_state(row, now)
    guard doc.candidate_sha == live.commit_sha else {
      raise @domain.BadRequest(
        message="acceptance report candidate_sha does not match attempt commit",
      )
    }
    guard @queries.reported_step(tx, id, step_id) is Some(_) else {
      raise @domain.BadRequest(message="unknown or unstarted report step")
    }
    for text in doc.plain_strings() {
      guard report_text(tx, live.id, text, extra=[token]) == text else {
        raise @domain.BadRequest(
          message="acceptance report cannot contain a secret",
        )
      }
    }
    if @queries.existing_acceptance_report(tx, id, doc.suite) is Some(existing) {
      if existing.step_id == step_id && existing.payload_hash == digest {
        return {
          created: false,
          response: {
            version: 1,
            attempt_id: id,
            suite: doc.suite,
            summary_status: existing.summary_status,
            candidate_sha: doc.candidate_sha,
            lease_until_ms: state.lease_until_ms,
            cancel_requested: state.cancel_requested,
          },
        }
      }
      raise Conflict(
        "acceptance report already recorded for this attempt and suite with different content or step",
      )
    }
    let usage = @queries.acceptance_attempt_usage(tx, id)
    guard usage.count < @acceptance.acceptance_attempt_max_reports.to_int64() &&
      usage.total_bytes + report_bytes.to_int64() <=
      @acceptance.acceptance_attempt_max_bytes else {
      raise LogLimit
    }
    let artifact_ids = doc.artifact_ids()
    if !artifact_ids.is_empty() {
      let valid_ids = @queries.valid_attempt_evidence_artifacts(
        tx,
        live.repository_id,
        id,
        artifact_ids,
        now,
      )
      guard valid_ids.length() == artifact_ids.length() else {
        raise @domain.BadRequest(
          message="evidence artifact must be a finalized artifact uploaded by this job attempt",
        )
      }
    }
    ignore(
      @queries.insert_acceptance_report(
        tx,
        id,
        doc.suite,
        step_id,
        doc.candidate_sha,
        doc.baseline_sha,
        doc.profile,
        summary_status,
        digest,
        report_text_raw,
      ),
    )
    {
      created: true,
      response: {
        version: 1,
        attempt_id: id,
        suite: doc.suite,
        summary_status,
        candidate_sha: doc.candidate_sha,
        lease_until_ms: state.lease_until_ms,
        cancel_requested: state.cancel_requested,
      },
    }
  })
}

///|
/// Read structured acceptance reports for a workflow run (or one specific
/// historical attempt within that run), evaluating every check with the shared
/// RFC 0004 evaluator and checking live evidence artifact availability.
pub async fn Coordinator::read_acceptance_reports(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
  attempt_id? : AttemptId,
) -> @v1.RunAcceptanceReports {
  let run = get_run(self.pool, actor, repo, number)
  if attempt_id is Some(aid) {
    guard @queries.attempt_in_run(self.pool, aid, run.id) is Some(_) else {
      raise @domain.NotFound(message="attempt not found")
    }
  }
  let rows = @queries.run_acceptance_reports(self.pool, run.id, attempt_id?)
  let parsed_rows : Array[
    (@queries.RunAcceptanceReportRow, @acceptance.AcceptanceReportDocument),
  ] = []
  let seen_artifacts : Map[Int64, Bool] = Map([])
  let all_artifact_ids : Array[Int64] = []
  for row in rows {
    let doc = @acceptance.parse_and_validate_acceptance_report_json(
      row.payload_json,
    ) catch {
      _ => continue
    }
    for aid in doc.artifact_ids() {
      if !seen_artifacts.contains(aid) {
        seen_artifacts[aid] = true
        all_artifact_ids.push(aid)
      }
    }
    parsed_rows.push((row, doc))
  }
  let available_map : Map[Int64, @ids.RunId] = Map([])
  if !all_artifact_ids.is_empty() {
    for
      art in @queries.available_evidence_artifacts(
        self.pool,
        run.repository_id,
        all_artifact_ids,
        (self.clock)(),
      ) {
      available_map[art.id] = art.run_id
    }
  }
  let items : Array[@v1.AcceptanceReportItem] = []
  for pair in parsed_rows {
    let (row, doc) = pair
    let (summary_status, checks) = @acceptance.evaluate_acceptance_report(doc, resolve_evidence=raw_id => {
      match @acceptance.parse_acceptance_artifact_id(raw_id) {
        Some(art_id) =>
          match available_map.get(art_id) {
            Some(art_run_id) =>
              (
                true,
                Some(
                  "/\{repo.owner}/\{repo.name}/actions/runs/\{art_run_id.0}/artifacts/\{art_id}",
                ),
              )
            None => (false, None)
          }
        None => (false, None)
      }
    })
    items.push({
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
    })
  }
  {
    run_number: number,
    commit_sha: @v1.CommitId::parse(run.commit_sha),
    reports: items,
  }
}
