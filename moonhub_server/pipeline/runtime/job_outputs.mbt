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
  ref_name : String
  actor : String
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
fn github_ref_name(reference : String) -> String {
  for prefix in ["refs/heads/", "refs/tags/", "refs/pull/"] {
    if reference.strip_prefix(prefix) is Some(name) {
      return name.to_owned()
    }
  }
  reference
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
  let mr_number : Int64? = @queries.output_merge_number(tx, run.id)
  let event_ref = run_event_ref(run.context, run.source_branch, mr_number~)
  {
    reference: event_ref,
    ref_name: github_ref_name(event_ref),
    actor: @queries.actor_name(tx, run.requested_by_user_id),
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
    event: run.context.map(c => run_event_context(c, event_ref~)),
  }
}

///|
async fn job_needs_context(
  tx : @database.DbTransaction,
  run_id : RunId,
  job : @workflow.Job,
) -> Map[String, @protocol.JobNeed] {
  let result : Map[String, @protocol.JobNeed] = Map([])
  // Matrix output collisions follow completion order, not matrix ordinal.
  let rows = @queries.job_needs(tx, run_id)
  for row in rows {
    let key : String = row.job_key
    let group : String = row.matrix_group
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
    if row.outputs() is Some(saved) {
      for name, value in saved {
        outputs[name] = value
      }
    }
    let current : String = (row.conclusion : String?).unwrap_or("skipped")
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
  row : @queries.Attempt,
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
  guard (row.execution_id : String?) is Some(_) else {
    raise @domain.BadRequest(
      message="job outputs require an execution-bound dataflow assignment",
    )
  }
  let id = row.id
  let masks : Array[String] = []
  for delivery in @queries.output_secrets(tx, id) {
    masks.push_iter(secret_masks(delivery.value).iter())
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
  let stored = @queries.output_bytes(tx, row.run_id)
  guard stored + @utf8.encode(encoded).length().to_int64() <= 262144L else {
    raise @domain.BadRequest(message="run job outputs exceed 256 KiB")
  }
  ignore(@queries.insert_outputs(tx, (row.job_id : JobId), id, outputs))
}

///|
/// Expressions address GitHub fields by name, including optional event data.
fn JobGithub::expression_fields(self : JobGithub) -> Map[String, Json] {
  guard ToJson::to_json(self) is Object(fields) else {
    abort("expected github object")
  }
  fields
}
