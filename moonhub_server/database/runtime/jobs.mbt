///|
/// Static workflows start at ordinal zero. Matrix and reusable expansions
/// append to the same run and add a barrier dependency for each child.
pub async fn insert_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  jobs : Array[@workflow.Job],
  parent? : @workflow.Job,
) -> Array[JobId] {
  let insert =
    // language = SQL
    #|INSERT INTO pipeline_job (
    #|  run_id, job_key, ordinal, status, matrix_group, max_parallel,
    #|  matrix_fail_fast, requires_containers
    #|)
    #|SELECT $1, job_key, position - 1 + CASE WHEN $2::boolean THEN
    #|  (SELECT COALESCE(MAX(ordinal), 0) + 1 FROM pipeline_job WHERE run_id = $1)
    #|  ELSE 0 END, 'waiting', matrix_group, max_parallel, fail_fast, requires_containers
    #|FROM unnest($3::text[], $4::text[], $5::bigint[], $6::boolean[], $7::boolean[])
    #|  WITH ORDINALITY AS jobs(job_key, matrix_group, max_parallel, fail_fast, requires_containers, position)
    #|RETURNING job_key, id
  let insert_labels =
    // language = SQL
    #|INSERT INTO pipeline_job_label (job_id, label)
    #|SELECT * FROM unnest($1::bigint[], $2::text[])
  let insert_groups =
    // language = SQL
    #|INSERT INTO pipeline_job_runner_group (job_id, group_name)
    #|SELECT * FROM unnest($1::bigint[], $2::text[])
  let insert_needs =
    // language = SQL
    #|INSERT INTO pipeline_job_need (run_id, job_key, needs_job_key)
    #|SELECT $1, job_key, needs_job_key FROM unnest($2::text[], $3::text[]) AS edges(job_key, needs_job_key)
  guard !jobs.is_empty() else { return [] }
  let rows = tx.query_all(insert, params=[
    run_id.0,
    parent is Some(_),
    jobs.map(job => job.id),
    jobs.map(job => job.matrix_group),
    jobs.map(job => job.max_parallel.to_int64()),
    jobs.map(job => job.fail_fast),
    jobs.map(job => job.containers is Some(_)),
  ])
  // RETURNING does not promise the input order.
  let by_key : Map[String, JobId] = Map(
    rows.map(row => (row.get_name("job_key"), @ids.Id::new(row.get_name("id")))),
  )
  let ids : Array[JobId] = []
  let labels : Array[(Int64, String)] = []
  let groups : Array[(Int64, String)] = []
  let edges : Array[(String, String)] = []
  let definitions : Array[(JobId, @workflow.Job)] = []
  for job in jobs {
    guard by_key.get(job.id) is Some(id) else { raise InvalidRecord }
    ids.push(id)
    for label in job.runs_on {
      labels.push((id.0, label))
    }
    if !job.runner_group.is_empty() {
      groups.push((id.0, job.runner_group))
    }
    let needs = Set(job.needs)
    if parent is Some(barrier) {
      for need in barrier.needs {
        needs.insert(need)
      }
      edges.push((barrier.id, job.id))
      // A reusable child with unresolved metadata gets its immutable
      // definition only after its own dependencies have completed.
      if job.scheduled_fields is None {
        definitions.push((id, job))
      }
    }
    for need in needs {
      edges.push((job.id, need))
    }
  }
  if !labels.is_empty() {
    ignore(
      tx.execute(insert_labels, params=[
        labels.map(pair => pair.0),
        labels.map(pair => pair.1),
      ]),
    )
  }
  if !groups.is_empty() {
    ignore(
      tx.execute(insert_groups, params=[
        groups.map(pair => pair.0),
        groups.map(pair => pair.1),
      ]),
    )
  }
  if !edges.is_empty() {
    ignore(
      tx.execute(insert_needs, params=[
        run_id.0,
        edges.map(pair => pair.0),
        edges.map(pair => pair.1),
      ]),
    )
  }
  save_job_definitions(tx, definitions)
  ids
}

///|
/// Retain the first immutable snapshot on a scheduling retry.
pub async fn save_job_definitions(
  tx : @database.DbTransaction,
  definitions : Array[(JobId, @workflow.Job)],
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_definition (job_id, definition_json)
    #|SELECT * FROM unnest($1::bigint[], $2::text[])
    #|ON CONFLICT (job_id) DO NOTHING
  guard !definitions.is_empty() else { return }
  ignore(
    tx.execute(sql, params=[
      definitions.map(pair => pair.0.0),
      definitions.map(pair => ToJson::to_json(pair.1).stringify()),
    ]),
  )
}
