///|
async fn schedule_run(
  tx : @database.DbTransaction,
  run : Run,
  now : Int64,
) -> Unit {
  guard run.definition.concurrency is Some(policy) else { return }
  let (key, cancel) = policy.resolve(
    run_job_github(tx, run).expression_fields(),
    inputs=run.context.map(ctx => ctx.inputs).unwrap_or(Map([])),
    variables=Some(run.context.map(ctx => ctx.variables).unwrap_or(Map([]))),
  ) catch {
    @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
    err => raise err
  }
  reserve_concurrency(tx, run, None, key, cancel, policy.queue_max, now)
}

///|
// A cancellation requests fencing; the holder is live until its job/run is
// completed by acknowledgement or lease expiry. Both scopes share one namespace.
async fn cancel_concurrency_holder(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_id : JobId?,
  now : Int64,
) -> Unit {
  guard job_id is Some(job_id) else {
    // The reservation is still replacing its waiters. Do not recursively
    // dispatch one of those runs while iterating the old group membership.
    @queries.cancel_run_jobs(tx, run_id, now)
    advance_run_jobs(tx, run_id, now)
    finalize_run(tx, run_id, now)
    return
  }
  if @queries.call_expanded(tx, job_id) {
    let key : String = @queries.job_key(tx, job_id)

    cancel_reusable_call(tx, run_id, job_id, key, now)
    return
  }
  ignore(@queries.cancel_queued_job(tx, job_id))
  ignore(@queries.fence_job(tx, now, job_id))
}

///|
async fn reserve_concurrency(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId?,
  key : String,
  cancel : Bool,
  queue_max : Bool,
  now : Int64,
) -> Unit {
  // Advance old FIFO waiters before considering this arrival.
  ignore(@queries.admit_group(tx, run.repository_id, key))
  let existing = @queries.group_holders(tx, run.repository_id, key)

  // A job cannot wait for the workflow or reusable call that contains it.
  guard !existing.any(row => {
    job_id is Some(_) &&
    (row.run_id : RunId) == run.id &&
    (row.job_id : JobId?) is None
  }) else {
    raise @domain.BadRequest(
      message="job concurrency group conflicts with its workflow group",
    )
  }
  if job_id is Some(job_id) &&
    @queries.caller_holds_group(tx, job_id, run.repository_id, key) {
    raise @domain.BadRequest(
      message="job concurrency group conflicts with its reusable caller group",
    )
  }
  if queue_max && existing.filter(row => !(row.admitted : Bool)).length() >= 100 {
    cancel_concurrency_holder(tx, run.id, job_id, now)
    return
  }
  // Workflows and reusable calls retain their slots while descendants wait.
  // Walk the admitted holders and reject arrivals that close a dependency cycle.
  if job_id is Some(_) &&
    !cancel &&
    @queries.creates_group_cycle(tx, run.repository_id, key, job_id.unwrap()) {
    raise @domain.BadRequest(
      message="job concurrency would deadlock admitted workflows or reusable calls",
    )
  }
  for row in existing {
    if cancel || (!queue_max && !(row.admitted : Bool)) {
      cancel_concurrency_holder(tx, row.run_id, row.job_id, now)
    }
  }
  let active = @queries.group_active(tx, run.repository_id, key)

  ignore(
    @queries.reserve_slot(tx, run.id, job_id, run.repository_id, key, !active),
  )
}

///|
// Give existing waiters the released job slots before newly ready jobs
// reserve them. Finalizing the workflow can release another slot.
async fn advance_run_and_successors(
  tx : @database.DbTransaction,
  run_id : RunId,
  now : Int64,
) -> Unit {
  let successors = @queries.admit_successors(tx, run_id)
  advance_run_jobs(tx, run_id, now)
  finalize_run(tx, run_id, now)
  for next in @queries.admit_successors(tx, run_id) {
    if !successors.contains(next) {
      successors.push(next)
    }
  }
  // The rotating scan handles further releases and overflow.
  for i, next in successors {
    if i >= 100 {
      break
    }
    advance_run_jobs(tx, next, now)
    finalize_run(tx, next, now)
  }
}
