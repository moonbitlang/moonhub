///|
pub async fn call_expanded(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  tx.query_opt("SELECT job_id FROM pipeline_call_expansion WHERE job_id=?", params=[
    job_id,
  ])
  is Some(_)
}

///|
pub async fn job_key(tx : @database.DbTransaction, job_id : JobId) -> String {
  let row = tx.query_one("SELECT job_key FROM pipeline_job WHERE id=?", params=[
    job_id,
  ])
  row.get_name("job_key")
}

///|
pub async fn cancel_queued_job(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job SET status='completed',conclusion='cancelled' WHERE id=? AND status IN ('queued','waiting')",
    params=[job_id],
  )
}

///|
pub async fn fence_job(
  tx : @database.DbTransaction,
  now : Int64,
  job_id : JobId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms=COALESCE(cancel_at_ms,?) WHERE job_id=? AND status<>'completed'",
    params=[now, job_id],
  )
}

///|
pub async fn admit_group(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Int32 {
  tx.execute(
    "\{admit_concurrency} AND pending.repository_id=? AND pending.group_key=?",
    params=[repository_id, key],
  )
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
  tx
  .query_all(
    "SELECT run_id,job_id,admitted FROM pipeline_concurrency_live WHERE repository_id=? AND group_key=? ORDER BY id",
    params=[repository_id, key],
  )
  .map(row => {
    run_id: row.get_name("run_id"),
    job_id: row.get_name("job_id"),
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
  tx.query_opt(
    "SELECT s.id FROM pipeline_concurrency_live s JOIN pipeline_job caller ON caller.id=s.job_id JOIN pipeline_job child ON child.id=? AND child.run_id=s.run_id WHERE s.repository_id=? AND s.group_key=? AND substr(child.job_key,1,length(caller.job_key)+1)=caller.job_key||'/' LIMIT 1",
    params=[job_id, repository_id, key],
  )
  is Some(_)
}

///|
pub async fn creates_group_cycle(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  job_id : JobId,
) -> Bool {
  tx.query_opt(
    (
      #|WITH RECURSIVE blocked(id,run_id,job_key) AS (
      #|  SELECT holder.id, holder.run_id, job.job_key FROM pipeline_concurrency_live holder
      #|  LEFT JOIN pipeline_job job ON job.id=holder.job_id
      #|  WHERE holder.repository_id=? AND holder.group_key=? AND holder.admitted=1 AND holder.cancel_requested=0
      #|  UNION
      #|  SELECT holder.id, holder.run_id, job.job_key FROM blocked
      #|  JOIN pipeline_concurrency_live waiter ON waiter.run_id=blocked.run_id
      #|  JOIN pipeline_job child ON child.id=waiter.job_id
      #|  JOIN pipeline_concurrency_live holder ON holder.repository_id=waiter.repository_id AND holder.group_key=waiter.group_key
      #|  LEFT JOIN pipeline_job job ON job.id=holder.job_id
      #|  WHERE waiter.admitted=0 AND waiter.cancel_requested=0 AND holder.admitted=1 AND holder.cancel_requested=0
      #|    AND (blocked.job_key IS NULL OR substr(child.job_key,1,length(blocked.job_key)+1)=blocked.job_key||'/')
      #|)
      #|SELECT blocked.id FROM blocked JOIN pipeline_job arrival ON arrival.id=? AND arrival.run_id=blocked.run_id
      #|WHERE blocked.job_key IS NULL OR substr(arrival.job_key,1,length(blocked.job_key)+1)=blocked.job_key||'/'
      #|LIMIT 1
    ),
    params=[repository_id, key, job_id],
  )
  is Some(_)
}

///|
pub async fn group_active(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_concurrency_live WHERE repository_id=? AND group_key=? AND admitted=1 LIMIT 1",
    params=[repository_id, key],
  )
  is Some(_)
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
  tx.execute(
    "INSERT INTO pipeline_concurrency_slot(run_id,job_id,repository_id,group_key,admitted) VALUES(?,NULLIF(CAST(? AS BIGINT),0),?,?,?)",
    params=[
      run_id,
      job_id.map(id => id.0).unwrap_or(0L),
      repository_id,
      key,
      admitted,
    ],
  )
}

///|

///|
// Evaluate all three guards against the live view. In particular, a cancelled
// holder is still live until acknowledgement or lease expiry.
let admit_concurrency : String =
  #|UPDATE pipeline_concurrency_slot AS pending SET admitted=1 WHERE admitted=0
  #|AND EXISTS (SELECT 1 FROM pipeline_concurrency_live s WHERE s.id=pending.id AND s.cancel_requested=0)
  #|AND NOT EXISTS (SELECT 1 FROM pipeline_concurrency_live active
  #|  WHERE active.repository_id=pending.repository_id AND active.group_key=pending.group_key AND active.admitted=1)
  #|AND NOT EXISTS (SELECT 1 FROM pipeline_concurrency_live older
  #|  WHERE older.repository_id=pending.repository_id AND older.group_key=pending.group_key
  #|    AND older.admitted=0 AND older.cancel_requested=0 AND older.id<pending.id)

///|
pub async fn admit_successors(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Array[RunId] {
  tx
  .query_all(
    (
      #|WITH admitted AS (
      $|\{admit_concurrency}
      #|AND EXISTS (SELECT 1 FROM pipeline_concurrency_slot holder
      #|  WHERE holder.run_id=? AND holder.admitted=1
      #|    AND holder.repository_id=pending.repository_id AND holder.group_key=pending.group_key)
      #|RETURNING pending.run_id)
      #|SELECT DISTINCT run_id FROM admitted ORDER BY run_id LIMIT 100
    ),
    params=[run_id],
  )
  .map(row => row.get_name("run_id"))
}
