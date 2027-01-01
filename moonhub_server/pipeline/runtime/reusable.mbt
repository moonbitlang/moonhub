///|
async fn resolve_call_inputs(
  tx : @database.DbTransaction,
  run_id : RunId,
  job : @workflow.Job,
  context : Map[String, Json],
) -> Map[String, Json] {
  // Reused children must keep the resolved inputs of the source expansion.
  // A full rerun has no reuse source and evaluates caller expressions again.
  if @queries.saved_call_inputs(tx, run_id, job.id) is Some(row) {
    return row
  }
  @workflow.reusable_inputs(job, context)
}

///|
async fn expand_reusable_call(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  job : @workflow.Job,
  context : Map[String, Json],
) -> Unit {
  let inputs = resolve_call_inputs(tx, run.id, job, context)
  let children = @workflow.instantiate_reusable(job, inputs)
  let (count, steps, bytes) = expansion_budget(tx, run)
  let executable = children.filter(job => {
    job.dynamic_matrix is None && job.reusable_call is None
  })
  guard count + executable.length() <= @workflow.max_workflow_jobs &&
    steps + executable.fold(init=0, (count, job) => count + job.steps.length()) <=
    @workflow.max_workflow_steps &&
    bytes +
    children.fold(init=0, (count, job) => {
      count + @utf8.encode(ToJson::to_json(job).stringify()).length()
    }) <=
    @workflow.max_workflow_plan_bytes else {
    raise @domain.BadRequest(
      message="reusable expansion exceeds workflow job, step or snapshot budget",
    )
  }
  ignore(@queries.insert_jobs(tx, run.id, children, parent=job))
  ignore(@queries.insert_call(tx, job_id, inputs))
  reuse_expanded_jobs(tx, run.id)
}

///|
async fn complete_call_barrier(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  job : @workflow.Job,
) -> Unit {
  let expansion = @queries.call_expansion(tx, job_id)

  let child_context = job_needs_context(
    tx,
    run.id,
    @workflow.call_output_dependencies(job),
  )
  let mut conclusion : Conclusion = if (expansion.cancel_requested : Bool) {
    Cancelled
  } else if child_context.values().any(value => value.result == "failure") {
    Failure
  } else if child_context.values().any(value => value.result == "cancelled") {
    Cancelled
  } else {
    Success
  }
  if conclusion != Cancelled {
    try {
      let inputs = expansion.inputs

      let values = @workflow.reusable_outputs(
        job,
        child_context,
        inputs,
        run_job_github(tx, run).expression_fields(),
      )
      let outputs = filter_aggregate_outputs(tx, run.public_id, values)
      if !outputs.is_empty() {
        let text = ToJson::to_json(outputs).stringify()
        guard @queries.output_bytes(tx, run.id) +
          @utf8.encode(text).length().to_int64() <=
          262144L else {
          raise @domain.BadRequest(message="run job outputs exceed 256 KiB")
        }
        ignore(@queries.insert_call_output(tx, job_id, outputs))
      }
    } catch {
      @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) => {
        conclusion = Failure
        ignore(@queries.record_scheduling_error(tx, message, job_id))
      }
      err => raise err
    }
  }
  ignore(@queries.complete_barrier(tx, conclusion, job_id))
}

///|
async fn cancel_reusable_call(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_id : JobId,
  key : String,
  now : Int64,
) -> Unit {
  let prefix = key + "/"
  ignore(@queries.cancel_call_tree(tx, run_id, job_id, prefix))
  ignore(@queries.cancel_call_jobs(tx, run_id, job_id, prefix))
  ignore(@queries.fence_call_attempts(tx, now, run_id, job_id, prefix))
}
