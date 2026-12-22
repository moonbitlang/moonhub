///|
pub async fn call_expanded(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_call_expansion
    #|WHERE job_id = $1
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn job_key(tx : @database.DbTransaction, job_id : JobId) -> String {
  let sql =
    // language = SQL
    #|SELECT job_key
    #|FROM pipeline_job
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[job_id.0])
  row.get_name("job_key")
}

///|
pub async fn cancel_queued_job(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'cancelled'
    #|WHERE id = $1
    #|  AND status IN ('queued', 'waiting')
  tx.execute(sql, params=[job_id.0])
}

///|
pub async fn fence_job(
  tx : @database.DbTransaction,
  now : Int64,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE job_id = $2
    #|  AND status <> 'completed'
  tx.execute(sql, params=[now, job_id.0])
}

///|
pub async fn admit_group(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Int32 {
  let sql =
    // language = SQL
    $|\{admit_concurrency}
    #|  AND pending.repository_id = $1
    #|  AND pending.group_key = $2
  tx.execute(sql, params=[repository_id.0, key])
}

///|
pub struct GroupHolder {
  run_id : RunId
  job_id : JobId?
  admitted : Bool
}

///|
pub async fn group_holders(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Array[GroupHolder] {
  let sql =
    // language = SQL
    #|SELECT run_id, job_id, admitted
    #|FROM pipeline_concurrency_live
    #|WHERE repository_id = $1
    #|  AND group_key = $2
    #|ORDER BY id
  tx
  .query_all(sql, params=[repository_id.0, key])
  .map(row => {
    run_id: @ids.Id::new(row.get_name("run_id")),
    job_id: match (row.get_name("job_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    admitted: row.get_name("admitted"),
  })
}

///|
pub async fn caller_holds_group(
  tx : @database.DbTransaction,
  job_id : JobId,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT s.id
    #|FROM pipeline_concurrency_live s
    #|JOIN pipeline_job caller ON caller.id = s.job_id
    #|JOIN pipeline_job child ON child.id = $1
    #|  AND child.run_id = s.run_id
    #|WHERE s.repository_id = $2
    #|  AND s.group_key = $3
    #|  AND substr(child.job_key, 1, length(caller.job_key) + 1) = caller.job_key || '/'
    #|LIMIT 1
  tx.query_opt(sql, params=[job_id.0, repository_id.0, key]) is Some(_)
}

///|
pub async fn creates_group_cycle(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|WITH RECURSIVE blocked(id, run_id, job_key) AS (
    #|  SELECT holder.id, holder.run_id, job.job_key
    #|  FROM pipeline_concurrency_live holder
    #|  LEFT JOIN pipeline_job job ON job.id = holder.job_id
    #|  WHERE holder.repository_id = $1
    #|    AND holder.group_key = $2
    #|    AND holder.admitted = TRUE
    #|    AND holder.cancel_requested = FALSE
    #|  UNION
    #|  SELECT holder.id, holder.run_id, job.job_key
    #|  FROM blocked
    #|  JOIN pipeline_concurrency_live waiter ON waiter.run_id = blocked.run_id
    #|  JOIN pipeline_job child ON child.id = waiter.job_id
    #|  JOIN pipeline_concurrency_live holder ON holder.repository_id = waiter.repository_id
    #|    AND holder.group_key = waiter.group_key
    #|  LEFT JOIN pipeline_job job ON job.id = holder.job_id
    #|  WHERE waiter.admitted = FALSE
    #|    AND waiter.cancel_requested = FALSE
    #|    AND holder.admitted = TRUE
    #|    AND holder.cancel_requested = FALSE
    #|    AND (
    #|      blocked.job_key IS NULL
    #|      OR substr(child.job_key, 1, length(blocked.job_key) + 1) = blocked.job_key || '/'
    #|    )
    #|)
    #|SELECT blocked.id
    #|FROM blocked
    #|JOIN pipeline_job arrival ON arrival.id = $3
    #|  AND arrival.run_id = blocked.run_id
    #|WHERE blocked.job_key IS NULL
    #|  OR substr(arrival.job_key, 1, length(blocked.job_key) + 1) = blocked.job_key || '/'
    #|LIMIT 1
  tx.query_opt(sql, params=[repository_id.0, key, job_id.0]) is Some(_)
}

///|
pub async fn group_active(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_concurrency_live
    #|WHERE repository_id = $1
    #|  AND group_key = $2
    #|  AND admitted = TRUE
    #|LIMIT 1
  tx.query_opt(sql, params=[repository_id.0, key]) is Some(_)
}

///|
pub async fn reserve_slot(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_id : JobId?,
  repository_id : @domain.RepositoryId,
  key : String,
  admitted : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_concurrency_slot (run_id, job_id, repository_id, group_key, admitted)
    #|VALUES ($1, NULLIF(CAST($2 AS BIGINT), 0), $3, $4, $5)
  tx.execute(sql, params=[
    run_id.0,
    job_id.map(id => id.0).unwrap_or(0L),
    repository_id.0,
    key,
    admitted,
  ])
}

///|

///|
// Evaluate all three guards against the live view. In particular, a cancelled
// holder is still live until acknowledgement or lease expiry.
let admit_concurrency : String =
  // language = SQL
  #|UPDATE pipeline_concurrency_slot AS pending
  #|SET admitted = TRUE
  #|WHERE admitted = FALSE
  #|  AND EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_concurrency_live s
  #|    WHERE s.id = pending.id
  #|      AND s.cancel_requested = FALSE
  #|  )
  #|  AND NOT EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_concurrency_live active
  #|    WHERE active.repository_id = pending.repository_id
  #|      AND active.group_key = pending.group_key
  #|      AND active.admitted = TRUE
  #|  )
  #|  AND NOT EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_concurrency_live older
  #|    WHERE older.repository_id = pending.repository_id
  #|      AND older.group_key = pending.group_key
  #|      AND older.admitted = FALSE
  #|      AND older.cancel_requested = FALSE
  #|      AND older.id < pending.id
  #|  )

///|
pub async fn admit_successors(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Array[RunId] {
  let sql =
    // language = SQL
    #|WITH admitted AS (
    $|  \{admit_concurrency}
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_concurrency_slot holder
    #|    WHERE holder.run_id = $1
    #|      AND holder.admitted = TRUE
    #|      AND holder.repository_id = pending.repository_id
    #|      AND holder.group_key = pending.group_key
    #|  ) RETURNING pending.run_id
    #|)
    #|SELECT DISTINCT run_id
    #|FROM admitted
    #|ORDER BY run_id
    #|LIMIT 100
  tx
  .query_all(sql, params=[run_id.0])
  .map(row => @ids.Id::new(row.get_name("run_id")))
}
