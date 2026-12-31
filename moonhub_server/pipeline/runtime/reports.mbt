///|
// Reports are masked before truncation so a clipped secret cannot become an
// unrecognizable prefix. Keep the cut on a UTF-8 code point boundary.
fn bounded_report_text(text : String, limit : Int32) -> (String, Bool) {
  let bytes = @utf8.encode(text)
  if bytes.length() <= limit {
    return (text, false)
  }
  let mut cut = limit
  while cut > 0 && bytes[cut].to_int() >= 0x80 && bytes[cut].to_int() <= 0xbf {
    cut -= 1
  }
  (@utf8.decode_lossy(bytes[:cut]), true)
}

///|
pub async fn Coordinator::write_report(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.ReportRequest,
) -> @protocol.LeaseState {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  let report = request.report
  guard report.revision >= 1 &&
    report.revision <= @protocol.report_max_revision &&
    report.entries.length() <= @protocol.report_max_entries else {
    raise @domain.BadRequest(message="invalid report revision or step count")
  }
  let raw = ToJson::to_json(report).stringify()
  guard @utf8.encode(raw).length() <= @protocol.report_max_raw_bytes else {
    raise @domain.BadRequest(message="report exceeds limits")
  }
  let digest = @identity.hash_token(raw)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let now = (self.clock)()
    let live = live_attempt(tx.reader(), id, request.execution_id, now)
    guard live.job().reports else {
      raise @domain.Forbidden(
        message="reporting is unavailable for this snapshot",
      )
    }
    let row = load_live_attempt(tx, id, token, now)
    let previous = @queries.previous_report(tx, id)
    if previous is Some(old) {
      let revision : Int64 = old.revision
      if revision == report.revision.to_int64() &&
        (old.payload_hash : String) == digest {
        return lease_state(row, now)
      }
      guard report.revision.to_int64() > revision else {
        raise Conflict("stale or conflicting report revision")
      }
    }
    let seen : Map[String, Bool] = Map([])
    let mut summary_bytes = 0
    let mut annotation_bytes = 0
    let mut annotation_count = 0
    let mut stored_summary_bytes = 0
    let mut stored_annotation_bytes = 0
    let mut annotations_full = false
    let mut truncated = report.truncated
    let bounded = (text, limit) => {
      let (value, clipped) = bounded_report_text(text, limit)
      truncated = truncated || clipped
      value
    }
    let entries = []
    for entry in report.entries {
      guard !seen.contains(entry.step_id) &&
        @queries.reported_step(tx, id, entry.step_id) is Some(_) else {
        raise @domain.BadRequest(
          message="unknown duplicate or unstarted report step",
        )
      }
      seen[entry.step_id] = true
      summary_bytes += @utf8.encode(entry.summary).length()
      guard summary_bytes <= @protocol.report_summary_limit &&
        !entry.summary.contains("\u{0000}") else {
        raise @domain.BadRequest(message="summary exceeds limits")
      }
      let summary = bounded(
        report_text(tx, live.id, entry.summary, extra=[token]),
        @protocol.report_summary_limit - stored_summary_bytes,
      )
      stored_summary_bytes += @utf8.encode(summary).length()
      let annotations = []
      for a in entry.annotations {
        annotation_count += 1
        annotation_bytes += @utf8.encode(ToJson::to_json(a).stringify()).length()
        guard annotation_count <= @protocol.report_max_annotations &&
          annotation_bytes <= @protocol.report_annotation_limit &&
          ["notice", "warning", "error"].contains(a.severity) &&
          @utf8.encode(a.message).length() <=
          @protocol.report_annotation_message_limit &&
          @utf8.encode(a.title).length() <=
          @protocol.report_annotation_title_limit &&
          @utf8.encode(a.file).length() <=
          @protocol.report_annotation_file_limit &&
          !a.file.iter().any(c => c.to_int() < 32 || c.to_int() == 127) &&
          !a.message.contains("\u{0000}") &&
          !a.title.contains("\u{0000}") &&
          a.line >= 0 &&
          a.end_line >= a.line &&
          a.column >= 0 &&
          a.end_column >= 0 &&
          (a.end_line > a.line || a.end_column >= a.column) &&
          (
            a.line > 0 ||
            (a.end_line == 0 && a.column == 0 && a.end_column == 0)
          ) else {
          raise @domain.BadRequest(
            message="invalid annotation or exceeded report limits",
          )
        }
        if annotations_full {
          continue
        }
        let value = {
          ..a,
          message: bounded(
            report_text(tx, live.id, a.message, extra=[token]),
            @protocol.report_annotation_message_limit,
          ),
          title: bounded(
            report_text(tx, live.id, a.title, extra=[token]),
            @protocol.report_annotation_title_limit,
          ),
          file: bounded(
            report_text(tx, live.id, a.file, extra=[token]),
            @protocol.report_annotation_file_limit,
          ),
        }
        let bytes = @utf8.encode(ToJson::to_json(value).stringify()).length()
        if stored_annotation_bytes + bytes > @protocol.report_annotation_limit {
          truncated = true
          annotations_full = true
        } else {
          stored_annotation_bytes += bytes
          annotations.push(value)
        }
      }
      entries.push({ ..entry, summary, annotations, })
    }
    let content = { ..report, entries, truncated, }
    let existing_size : Int64 = @queries.report_size(tx, live.run_id, id)
    let remaining = 8388608L - existing_size
    let content = if @utf8.encode(ToJson::to_json(content).stringify())
      .length()
      .to_int64() <=
      remaining {
      content
    } else {
      // Keep the last published entries when the shared storage budget
      // fills while this job is running.
      let entries = match previous {
        Some(old) => old.report().entries
        None => []
      }
      { ..report, entries, truncated: true, }
    }
    if @utf8.encode(ToJson::to_json(content).stringify()).length().to_int64() >
      remaining {
      return lease_state(row, now)
    }
    ignore(
      @queries.save_report(tx, id, report.revision.to_int64(), digest, content),
    )
    lease_state(row, now)
  })
}

///|
pub async fn Coordinator::read_report(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
  id : AttemptId,
) -> @protocol.JobReport {
  let run = get_run(self.pool, actor, repo, number)
  guard @queries.attempt_in_run(self.pool, id, run.id) is Some(_) else {
    raise @domain.NotFound(message="attempt not found")
  }
  match @queries.attempt_report(self.pool, id) {
    Some(report) => report
    None => { revision: 0, entries: [], truncated: false, }
  }
}
