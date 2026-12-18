///|
async fn saved_job(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  key : String,
) -> (@workflow.Job, Bool) {
  if @queries.saved_job(tx, job_id) is Some(job) {
    return (job, true)
  }
  guard run.definition.jobs.iter().find_first(job => job.id == key) is Some(job) else {
    raise InvalidRecord
  }
  (job, false)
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
  persist_expanded_jobs(tx, run, job, children)
  ignore(@queries.insert_matrix(tx, job_id, matrix))
  reuse_expanded_jobs(tx, run.id)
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
  let persisted = @queries.expanded_jobs(tx, run.id)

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
  for row in persisted {
    let saved = row.job

    if saved.dynamic_matrix is None && saved.reusable_call is None {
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
) -> Unit {
  let ordinal : Int64 = @queries.next_ordinal(tx, run.id)

  for index, child in children {
    ignore(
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
