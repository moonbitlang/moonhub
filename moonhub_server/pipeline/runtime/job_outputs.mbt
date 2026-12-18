///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct RunEvent {
  repository : @database.EventRepository
  reference : String
  inputs : Map[String, String]?
  action : String?
  release : @repository.PublishedRelease?
  before : String?
  after : String?
  number : Double?
  pull_request : PullRequestEvent?
}

///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct JobGithub {
  reference : String
  repository : String
  sha : String
  workflow : String
  event_name : String
  head_ref : String
  base_ref : String
  run_id : String
  run_attempt : String
  run_number : String?
  event : Map[String, Json]?
}

///|
pub fn run_event_ref(
  context : @workflow.RunContext?,
  branch : String,
  mr_number~ : Int64? = None,
) -> String {
  if context is Some({ event: Some(event), .. }) &&
    event.get("ref") is Some(String(value)) {
    return value
  }
  if context is Some({ event_name: "merge_group", .. }) {
    return "refs/heads/gh-readonly-queue/" + branch
  }
  match (mr_number, context) {
    (Some(number), _) => "refs/pull/" + number.to_string() + "/merge"
    (_, Some({ release_tag: Some(tag), .. })) => "refs/tags/" + tag
    _ => "refs/heads/" + branch
  }
}

///|
fn run_event_context(
  context : @workflow.RunContext,
  event_ref~ : String,
) -> Map[String, Json] {
  if context.event is Some(event) {
    return event
  }
  RunEvent::new(context, event_ref).snapshot()
}

///|
fn RunEvent::snapshot(self : RunEvent) -> Map[String, Json] {
  guard ToJson::to_json(self) is Object(event) else { abort("expected event") }
  event
}

///|
fn RunEvent::base(repository : String, reference : String) -> RunEvent {
  {
    repository: { full_name: repository, },
    reference,
    inputs: None,
    action: None,
    release: None,
    before: None,
    after: None,
    number: None,
    pull_request: None,
  }
}

///|
pub fn push_event(
  repository : String,
  reference : String,
  before : String,
  after : String,
) -> Map[String, Json] {
  let event = {
    ..RunEvent::base(repository, reference),
    before: Some(before),
    after: Some(after),
  }
  event.snapshot()
}

///|
pub fn release_event(
  repository : String,
  reference : String,
  release : @repository.PublishedRelease,
  published~ : Bool,
) -> Map[String, Json] {
  let event = {
    ..RunEvent::base(repository, reference),
    release: Some(release),
    action: Some(if published { "published" } else { "released" }),
  }
  event.snapshot()
}

///|
fn RunEvent::new(
  context : @workflow.RunContext,
  event_ref : String,
) -> RunEvent {
  let inputs = if context.event_name == "workflow_dispatch" {
    let inputs : Map[String, String] = Map([])
    for name, value in context.inputs {
      inputs[name] = match value {
        String(text) => text
        _ => value.stringify()
      }
    }
    Some(inputs)
  } else {
    None
  }
  {
    ..RunEvent::base(context.repository, event_ref),
    inputs,
    action: context.release_tag.map(_ => "released"),
    release: context.release_tag.map(tag => @repository.PublishedRelease::{
      tag_name: tag,
      target_commitish: context.sha,
      draft: false,
      prerelease: false,
    }),
  }
}

///|
async fn run_job_github(tx : @database.DbTransaction, run : Run) -> JobGithub {
  let mr_number : Int64? = tx
    .query_one(
      "SELECT m.number FROM pipeline_run r LEFT JOIN merge_check c ON c.id=r.merge_check_id LEFT JOIN merge_request m ON m.id=c.merge_request_id WHERE r.id=?",
      params=[run.id],
    )
    .get_name("number")
  let event_ref = run_event_ref(run.context, run.source_branch, mr_number~)
  {
    reference: event_ref,
    repository: run.context.map(c => c.repository).unwrap_or(""),
    sha: run.commit_sha,
    workflow: run.workflow_name,
    event_name: run.context
    .map(c => c.event_name)
    .unwrap_or("workflow_dispatch"),
    head_ref: run.context.map(c => c.head_ref).unwrap_or(""),
    base_ref: run.context.map(c => c.base_ref).unwrap_or(""),
    run_id: run.public_id.to_string(),
    run_attempt: run.run_attempt.to_string(),
    run_number: run.workflow_run_number.map(n => n.to_string()),
    event: if run.definition_version >= 5 {
      run.context.map(c => run_event_context(c, event_ref~))
    } else {
      None
    },
  }
}

///|
async fn job_needs_context(
  tx : @database.DbTransaction,
  run_id : Int64,
  job : @workflow.Job,
) -> Map[String, @protocol.JobNeed] {
  let result : Map[String, @protocol.JobNeed] = Map([])
  // Matrix output collisions follow completion order, not matrix ordinal.
  let rows = tx.query_all(
    "SELECT j.job_key,j.matrix_group,j.conclusion,COALESCE(o.outputs_json,call_output.outputs_json) AS outputs_json FROM pipeline_job j LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id LEFT JOIN pipeline_job_output o ON o.job_id=COALESCE(reuse.source_job_id,j.id) LEFT JOIN pipeline_call_output call_output ON call_output.job_id=COALESCE(reuse.source_job_id,j.id) WHERE j.run_id=? AND j.status='completed' ORDER BY COALESCE(o.id,0),j.ordinal",
    params=[run_id],
  )
  for row in rows {
    let key : String = row.get_name("job_key")
    let group : String = row.get_name("matrix_group")
    if !job.needs.contains(key) &&
      (group.is_empty() || !job.needs.contains(group)) {
      continue
    }
    let logical = (if group.is_empty() { key } else { group })
      .strip_prefix(job.context_prefix)
      .unwrap_or(if group.is_empty() { key } else { group })
      .to_owned()
    let outputs : Map[String, String] = match result.get(logical) {
      Some(value) => value.outputs
      _ => Map([])
    }
    if (row.get_name("outputs_json") : String?) is Some(text) {
      let saved : Map[String, String] = @json.from_json(@json.parse(text))
      for name, value in saved {
        outputs[name] = value
      }
    }
    let current : String = (row.get_name("conclusion") : String?).unwrap_or(
      "skipped",
    )
    let current = if ["timed_out", "lost"].contains(current) {
      "failure"
    } else {
      current
    }
    let previous = match result.get(logical) {
      Some(value) => value.result
      _ => "success"
    }
    let conclusion = if previous == "failure" || current == "failure" {
      "failure"
    } else if previous == "cancelled" || current == "cancelled" {
      "cancelled"
    } else if previous == "skipped" || current == "skipped" {
      "skipped"
    } else {
      "success"
    }
    result[logical] = { result: conclusion, outputs, }
  }
  result
}

///|
async fn publish_job_outputs(
  tx : @database.DbTransaction,
  row : @database.DbRow,
  values : Map[String, String],
  conclusion : String,
) -> Unit {
  let job = attempt_job(row)
  guard values.length() <= 100 &&
    @utf8.encode(ToJson::to_json(values).stringify()).length() <= 32768 &&
    values
    .iter()
    .all(entry => {
      job.outputs.contains(entry.0) &&
      !entry.1.contains("\u{0000}") &&
      @utf8.encode(entry.1).length() <= 16384
    }) else {
    raise @domain.BadRequest(message="invalid or oversized job outputs")
  }
  if values.is_empty() || !["success", "failure"].contains(conclusion) {
    return
  }
  guard (row.get_name("definition_version") : Int64) >= 4L &&
    (row.get_name("execution_id") : String?) is Some(_) else {
    raise @domain.BadRequest(
      message="job outputs require an execution-bound dataflow assignment",
    )
  }
  let id : Int64 = row.get_name("id")
  let masks : Array[String] = []
  for
    delivery in tx.query_all(
      "SELECT value FROM pipeline_secret_delivery WHERE attempt_id=?",
      params=[id],
    ) {
    masks.push_iter(secret_masks(delivery.get_name("value")).iter())
  }
  let outputs : Map[String, String] = Map([])
  for key, value in values {
    if !value.is_empty() &&
      !masks.any(mask => !mask.is_empty() && value.contains(mask)) {
      outputs[key] = value
    }
  }
  if outputs.is_empty() {
    return
  }
  let encoded = ToJson::to_json(outputs).stringify()
  let stored = stored_output_bytes(tx, row.get_name("run_id"))
  guard stored + @utf8.encode(encoded).length().to_int64() <= 262144L else {
    raise @domain.BadRequest(message="run job outputs exceed 256 KiB")
  }
  ignore(
    tx.execute(
      "INSERT INTO pipeline_job_output(job_id,attempt_id,outputs_json) VALUES(?,?,?)",
      params=[(row.get_name("job_id") : Int64), id, encoded],
    ),
  )
}

///|
async fn stored_output_bytes(
  tx : @database.DbTransaction,
  run_id : Int64,
) -> Int64 {
  tx
  .query_one(
    "SELECT COALESCE(SUM(octet_length(COALESCE(o.outputs_json,c.outputs_json))),0) AS bytes FROM pipeline_job j LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id LEFT JOIN pipeline_job_output o ON o.job_id=COALESCE(reuse.source_job_id,j.id) LEFT JOIN pipeline_call_output c ON c.job_id=COALESCE(reuse.source_job_id,j.id) WHERE j.run_id=?",
    params=[run_id],
  )
  .get_name("bytes")
}

///|
/// Expressions address GitHub fields by name, including optional event data.
fn JobGithub::expression_fields(self : JobGithub) -> Map[String, Json] {
  guard ToJson::to_json(self) is Object(fields) else {
    abort("expected github object")
  }
  fields
}
