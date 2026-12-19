///|
#derive(ToJson)
priv struct PullRequestEvent {
  number : Double
  title : String
  body : String
  draft : Bool
  state : String
  head : @database.PullSide
  base : @database.PullSide
}

///|
async fn capture_run_event(
  tx : @database.DbTransaction,
  context : @workflow.RunContext,
  branch : String,
  trigger : RunTrigger,
) -> @workflow.RunContext {
  if context.event is Some(_) {
    return context
  }
  let mut event = RunEvent::new(context, run_event_ref(Some(context), branch))
  if trigger is MergeCheck(merge_check_id, ..) {
    let source = @queries.merge_event(tx, merge_check_id)

    let number : Int64 = source.number
    event = {
      ..event,
      action: Some(source.workflow_event),
      number: Some(number.to_double()),
      reference: "refs/pull/" + number.to_string() + "/merge",
      pull_request: Some(PullRequestEvent::{
        number: number.to_double(),
        title: (source.title : String),
        body: (source.description : String),
        draft: (source.draft : Bool),
        state: (source.status : String),
        head: @database.PullSide::{
          sha: (source.source_sha : String),
          reference: (source.source_branch : String),
          repo: @database.EventRepository::{ full_name: context.repository, },
        },
        base: @database.PullSide::{
          sha: (source.target_sha : String),
          reference: (source.target_branch : String),
          repo: @database.EventRepository::{ full_name: context.repository, },
        },
      }),
    }
  }
  let fields = event.snapshot()
  guard @utf8.encode(Json::object(fields).stringify()).length() <= 196608 else {
    raise @domain.BadRequest(message="event snapshot exceeds 192 KiB")
  }
  { ..context, event: Some(fields), }
}

///|
async fn reuse_successful_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  source : RunId,
) -> Unit {
  let failed = @queries.failed_job_keys(tx, source)

  guard !failed.is_empty() else {
    raise @domain.BadRequest(message="run has no failed jobs to rerun")
  }
  let affected : Set[String] = Set([])
  for row in failed {
    affected.insert(row)
  }
  let edges = @queries.job_edges(tx, source)

  for _ in 0..<256 {
    let before = affected.length()
    for edge in edges {
      if affected.contains(edge.needs_job_key) {
        affected.insert(edge.job_key)
      }
    }
    if affected.length() == before {
      break
    }
  }
  for row in @queries.reuse_candidates(tx, run_id, source) {
    if !affected.contains(row.job_key) {
      let id = row.id
      ignore(@queries.record_job_reuse(tx, id, row.source))
      ignore(
        @queries.reuse_job_conclusion(
          tx,
          row.conclusion,
          row.actual_conclusion,
          id,
        ),
      )
    }
  }
}
