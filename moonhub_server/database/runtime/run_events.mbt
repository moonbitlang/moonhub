///|
pub struct MergeEvent {
  number : Int64
  workflow_event : String
  title : String
  description : String
  draft : Bool
  status : String
  source_sha : String
  source_branch : String
  target_sha : String
  target_branch : String
}

///|
pub async fn merge_event(
  tx : @database.DbTransaction,
  merge_check_id : MergeCheckId,
) -> MergeEvent {
  let row = tx.query_one(
    "SELECT m.number,m.workflow_event,m.title,m.description,m.draft,m.status,m.source_branch,m.target_branch,v.source_sha,v.target_sha FROM merge_check c JOIN merge_request m ON m.id=c.merge_request_id JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=c.version WHERE c.id=$1",
    params=[merge_check_id.0],
  )
  {
    number: row.get_name("number"),
    workflow_event: row.get_name("workflow_event"),
    title: row.get_name("title"),
    description: row.get_name("description"),
    draft: row.get_name("draft"),
    status: row.get_name("status"),
    source_sha: row.get_name("source_sha"),
    source_branch: row.get_name("source_branch"),
    target_sha: row.get_name("target_sha"),
    target_branch: row.get_name("target_branch"),
  }
}

///|
pub async fn failed_job_keys(
  tx : @database.DbTransaction,
  source : RunId,
) -> Array[String] {
  tx
  .query_all(
    "SELECT job_key FROM pipeline_job WHERE run_id=$1 AND COALESCE(actual_conclusion,conclusion) IN ('failure','timed_out','lost','cancelled')",
    params=[source.0],
  )
  .map(row => row.get_name("job_key"))
}

///|
pub struct JobEdge {
  job_key : String
  needs_job_key : String
}

///|
pub async fn job_edges(
  tx : @database.DbTransaction,
  source : RunId,
) -> Array[JobEdge] {
  tx
  .query_all(
    "SELECT job_key,needs_job_key FROM pipeline_job_need WHERE run_id=$1",
    params=[source.0],
  )
  .map(row => {
    job_key: row.get_name("job_key"),
    needs_job_key: row.get_name("needs_job_key"),
  })
}

///|
pub struct ReuseCandidate {
  job_key : String
  id : JobId
  source : JobId
  conclusion : Conclusion
  actual_conclusion : Conclusion
}

///|
pub async fn reuse_candidates(
  tx : @database.DbTransaction,
  run_id : RunId,
  source : RunId,
) -> Array[ReuseCandidate] {
  tx
  .query_all(
    "SELECT current.id,old.job_key,old.conclusion,COALESCE(old.actual_conclusion,old.conclusion) AS actual_conclusion,COALESCE(reuse.source_job_id,old.id) AS source FROM pipeline_job current JOIN pipeline_job old ON old.job_key=current.job_key LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=old.id WHERE current.run_id=$1 AND old.run_id=$2 AND old.status='completed' AND current.status='waiting' AND NOT EXISTS (SELECT 1 FROM pipeline_matrix_expansion e WHERE e.job_id=old.id)",
    params=[run_id.0, source.0],
  )
  .map(row => {
    job_key: row.get_name("job_key"),
    id: @ids.Id::new(row.get_name("id")),
    source: @ids.Id::new(row.get_name("source")),
    conclusion: Conclusion::parse(row.get_name("conclusion")),
    actual_conclusion: Conclusion::parse(row.get_name("actual_conclusion")),
  })
}

///|
pub async fn record_job_reuse(
  tx : @database.DbTransaction,
  job_id : JobId,
  source : JobId,
) -> Int32 {
  // A reused job skips scheduling. Preserve the source attempt's evaluated
  // names and execution fields along with its outputs and conclusion.
  ignore(
    tx.execute(
      "INSERT INTO pipeline_job_definition(job_id,definition_json) SELECT $1,definition_json FROM pipeline_job_definition WHERE job_id=$2 ON CONFLICT(job_id) DO NOTHING",
      params=[job_id.0, source.0],
    ),
  )
  tx.execute(
    "INSERT INTO pipeline_job_reuse(job_id,source_job_id) VALUES($1,$2)",
    params=[job_id.0, source.0],
  )
}

///|
pub async fn reuse_job_conclusion(
  tx : @database.DbTransaction,
  conclusion : Conclusion,
  actual_conclusion : Conclusion,
  job_id : JobId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job SET status='completed',conclusion=$1,actual_conclusion=$2 WHERE id=$3",
    params=[conclusion.to_string(), actual_conclusion.to_string(), job_id.0],
  )
}
