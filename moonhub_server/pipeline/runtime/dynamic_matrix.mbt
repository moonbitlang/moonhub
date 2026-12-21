///|
async fn saved_job(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  key : String,
) -> (@workflow.Job, Bool) {
  let original = run.definition.jobs.iter().find_first(job => job.id == key)
  if @queries.saved_job(tx, job_id) is Some(job) {
    return (job, original is None)
  }
  if original is Some(job) {
    return (job, false)
  }
  // Reusable children with needs-based metadata deliberately have no row in
  // the immutable definition table until their dependencies are complete.
  // Rebuild the child from the saved caller inputs and the pinned workflow
  // closure. This follows nested calls one segment at a time.
  guard key.rev_find("/") is Some(slash) else { raise InvalidRecord }
  let parent = key[:slash].to_owned()
  guard @queries.current_call_inputs(tx, run.id, parent) is Some(inputs) &&
    run.definition.reusable_job(key, inputs) is Some(job) else {
    raise InvalidRecord
  }
  (job, true)
}

///|
async fn expand_run_matrix(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  job : @workflow.Job,
  context : Map[String, Json],
) -> Unit {
  let (count, steps, bytes) = expansion_budget(tx, run)
  // Failed-only attempts retain the previously expanded instance identities.
  // Evaluating again can associate an old successful ordinal with a new target
  // when the expression reads github.run_attempt or changed producer outputs.
  let saved_matrix = @queries.saved_matrix(tx, run.id, job.id)
  let (matrix, children) = @workflow.expand_dynamic_matrix(
    job,
    context,
    remaining_jobs=256 - count,
    remaining_steps=4096 - steps,
    remaining_bytes=1048576 - bytes,
    saved_matrix~,
  )
  let ids = persist_expanded_jobs(tx, run, job, children)
  ignore(@queries.insert_matrix(tx, job_id, matrix))
  reuse_expanded_jobs(tx, run.id)
  if children.any(child => child.scheduled_fields is Some(_)) {
    let pending : Array[(JobId, @workflow.Job, Int32)] = []
    let mut bytes = bytes + @queries.matrix_definition_bytes(tx, run.id, job.id)
    for index, child in children {
      let id = ids[index]
      if child.scheduled_fields is Some(_) && @queries.still_waiting(tx, id) {
        let template_bytes = @utf8.encode(ToJson::to_json(child).stringify()).length()
        bytes += template_bytes
        pending.push((id, child, template_bytes))
      }
    }
    for (id, child, template_bytes) in pending {
      let context = context.copy()
      context["matrix"] = ToJson::to_json(child.matrix)
      context["strategy"] = ToJson::to_json(child.strategy)
      try {
        let resolved = child.resolve_scheduled_fields(context)
        let resolved_bytes = @utf8.encode(ToJson::to_json(resolved).stringify()).length()
        guard bytes - template_bytes + resolved_bytes <= 1048576 else {
          raise @domain.BadRequest(message="resolved workflow exceeds 1 MiB")
        }
        @queries.save_job_definition(tx, id, resolved)
        bytes += resolved_bytes - template_bytes
      } catch {
        @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) => {
          @queries.save_job_definition(tx, id, child)
          ignore(@queries.record_scheduling_error(tx, message, id))
          ignore(@queries.resolve_waiting_job(tx, id, None))
        }
        err => raise err
      }
    }
  }
}

///|
async fn complete_matrix_barrier(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  key : String,
) -> Unit {
  let rows = @queries.matrix_conclusions(tx, run.id, key)

  let conclusion : Conclusion = if rows.any(row => {
      row is Some(Failure | TimedOut | Lost)
    }) {
    Failure
  } else if rows.any(row => row is Some(Cancelled)) {
    Cancelled
  } else {
    Success
  }
  ignore(@queries.complete_barrier(tx, conclusion, job_id))
}

///|
async fn expansion_budget(
  tx : @database.DbTransaction,
  run : Run,
) -> (Int32, Int32, Int32) {
  let expanded = @queries.expanded_jobs(tx, run)

  let mut count = run.definition.jobs
    .filter(job => job.dynamic_matrix is None && job.reusable_call is None)
    .length()
  let mut steps = run.definition.jobs.fold(init=0, (count, job) => {
    count +
    (if job.dynamic_matrix is None && job.reusable_call is None {
      job.steps.length()
    } else {
      0
    })
  })
  let mut bytes = @utf8.encode(ToJson::to_json(run.definition).stringify()).length()
  let originals = Map(run.definition.jobs.map(job => (job.id, job)))
  for row in expanded {
    let saved = row.job
    // A concrete plan for an original job replaces its template in the
    // effective plan. Only matrix and reusable children add jobs and steps.
    if originals.get(saved.id) is Some(original) {
      bytes -= @utf8.encode(ToJson::to_json(original).stringify()).length()
    } else if saved.dynamic_matrix is None && saved.reusable_call is None {
      count += 1
      steps += saved.steps.length()
    }
    bytes += row.bytes
  }
  (count, steps, bytes)
}

///|
async fn persist_expanded_jobs(
  tx : @database.DbTransaction,
  run : Run,
  job : @workflow.Job,
  children : Array[@workflow.Job],
) -> Array[JobId] {
  let ordinal : Int64 = @queries.next_ordinal(tx, run.id)
  let inserted : Array[JobId] = []
  for index, child in children {
    inserted.push(
      @queries.insert_expanded_job(
        tx,
        run.id,
        ordinal + index.to_int64(),
        child,
      ),
    )
  }
  for child in children {
    let needs = child.needs.copy()
    for need in job.needs {
      if !needs.contains(need) {
        needs.push(need)
      }
    }
    for need in needs {
      ignore(@queries.insert_need(tx, run.id, child.id, need))
    }
    ignore(@queries.insert_need(tx, run.id, job.id, child.id))
  }
  inserted
}

///|
async fn reuse_expanded_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Unit {
  if @queries.reuse_source(tx, run_id) is Some(row) {
    reuse_successful_jobs(tx, run_id, row)
  }
}
