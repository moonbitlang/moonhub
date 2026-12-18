///|
pub async fn queue_eligible(
  client : @database.DbClient,
  requested_by_user_id : @ids.UserId,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  client
  .query_opt(
    "SELECT repo.id FROM repository repo JOIN \"user\" u ON u.id = ? LEFT JOIN team_member tm ON tm.team_id = repo.team_id AND tm.user_id = u.id WHERE repo.id = ? AND repo.ready = 1 AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin'))",
    params=[requested_by_user_id, repository_id],
  )
  .map(_ => ())
}

///|
pub struct QueueJob {
  job_key : String
  id : @ids.JobId
  status : String
  requires_containers : Bool
}

///|
fn decode_queue_job(row : @database.DbRow) -> QueueJob raise {
  {
    job_key: row.get_name("job_key"),
    id: row.get_name("id"),
    status: row.get_name("status"),
    requires_containers: row.get_name("requires_containers"),
  }
}

///|
pub async fn queue_jobs(
  client : @database.DbClient,
  id : @ids.RunId,
) -> Array[QueueJob] {
  client
  .query_all(
    "SELECT id, job_key, status, requires_containers FROM pipeline_job WHERE run_id = ? AND status IN ('waiting', 'queued') ORDER BY ordinal",
    params=[id],
  )
  .map(decode_queue_job)
}

///|
pub async fn job_waiting(client : @database.DbClient, id : Int64) -> Unit? {
  client
  .query_opt(
    "SELECT job_id FROM pipeline_job_deployment WHERE job_id=? AND state='pending'",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn concurrency_wait(
  client : @database.DbClient,
  id : @ids.RunId,
  source_id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM pipeline_concurrency_slot WHERE run_id=? AND (job_id IS NULL OR job_id=?) AND admitted=0",
    params=[id, source_id],
  )
  .map(_ => ())
}

///|
pub async fn blocked_job(client : @database.DbClient, id : Int64) -> Unit? {
  client
  .query_opt(
    "SELECT j.id FROM pipeline_job j WHERE j.id=? AND j.matrix_group <> '' AND (SELECT COUNT(*) FROM pipeline_job s WHERE s.run_id=j.run_id AND s.matrix_group=j.matrix_group AND s.status IN ('leased','running')) >= j.max_parallel",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn has_provider(
  client : @database.DbClient,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  client
  .query_opt(
    "SELECT p.id FROM pipeline_provider p WHERE p.revoked=0 AND p.mode='asg' AND json_extract(p.config_json,'$.execution_mode')='linux-ci' AND (p.repository_scope='all' OR EXISTS (SELECT 1 FROM pipeline_provider_repository g WHERE g.provider_id=p.id AND g.repository_id=?))",
    params=[repository_id],
  )
  .map(_ => ())
}

///|
pub async fn has_routing(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Unit? {
  client
  .query_opt("SELECT job_id FROM pipeline_job_runner_group WHERE job_id=?", params=[
    job_id,
  ])
  .map(_ => ())
}

///|
pub async fn assigned_provider(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Unit? {
  client
  .query_opt("SELECT job_id FROM pipeline_provider_job_group WHERE job_id=?", params=[
    job_id,
  ])
  .map(_ => ())
}

///|
pub struct ProviderCandidate {
  matches_labels : Bool
  paused : Bool
  busy : Bool
  last_seen_ms : Int64?
}

///|
fn decode_candidate(row : @database.DbRow) -> ProviderCandidate raise {
  {
    matches_labels: row.get_name("matches_labels"),
    paused: row.get_name("paused"),
    busy: row.get_name("busy"),
    last_seen_ms: row.get_name("last_seen_ms"),
  }
}

///|
pub async fn provider_candidates(
  client : @database.DbClient,
  job_id : @ids.JobId,
  repository_id : @ids.RepositoryId,
) -> Array[ProviderCandidate] {
  client
  .query_all(
    (
      #|SELECT p.paused, p.last_seen_ms,
      #|EXISTS (SELECT 1 FROM pipeline_provider_job_routing candidate
      #|  WHERE candidate.job_id=? AND candidate.provider_id=p.id) AS matches_labels,
      #|EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.provider_id=p.id AND a.status<>'completed')
      #|AND (p.mode='' OR NOT EXISTS (SELECT 1 FROM pipeline_worker w WHERE w.provider_id=p.id
      #|  AND w.state='ready' AND w.draining=0 AND w.applied_revision=p.config_revision
      #|  AND w.last_seen_ms>CAST(strftime('%s','now') AS BIGINT)*1000-180000)) AS busy
      #|FROM pipeline_provider p WHERE p.revoked = 0 AND (p.repository_scope = 'all'
      #|  OR EXISTS (SELECT 1 FROM pipeline_provider_repository g WHERE g.provider_id = p.id AND g.repository_id = ?))
    ),
    params=[job_id, repository_id],
  )
  .map(decode_candidate)
}

///|
pub async fn has_matching_provider(
  client : @database.DbClient,
  job_id : @ids.JobId,
) -> Unit? {
  client
  .query_opt("SELECT job_id FROM pipeline_job_environment WHERE job_id=?", params=[
    job_id,
  ])
  .map(_ => ())
}

///|
pub async fn online_provider(
  client : @database.DbClient,
  job_id : @ids.JobId,
  repository_id : @ids.RepositoryId,
  cutoff : Int64,
) -> Unit? {
  client
  .query_opt(
    (
      #|SELECT 1
      #|FROM pipeline_provider_job_routing route
      #|JOIN pipeline_provider_environment e ON e.id=route.environment_id
      #|JOIN pipeline_provider p ON p.id=route.provider_id
      #|WHERE route.job_id=? AND p.revoked=0 AND p.paused=0
      #|  AND (p.repository_scope='all' OR EXISTS (
      #|    SELECT 1 FROM pipeline_provider_repository grant_
      #|    WHERE grant_.provider_id=p.id AND grant_.repository_id=?))
      #|GROUP BY route.job_id
      #|HAVING MAX(CASE WHEN e.current_environment_id IS NOT NULL THEN 1 ELSE 0 END)=1
      #|  AND MAX(CASE WHEN EXISTS (
      #|    SELECT 1 FROM pipeline_worker w
      #|    JOIN json_each(w.prepared_environments_json) ready ON CAST(ready.value AS BIGINT)=e.id
      #|    WHERE w.provider_id=p.id AND w.state='ready' AND w.draining=0
      #|      AND w.applied_revision=p.config_revision AND w.last_seen_ms>?
      #|  ) THEN 1 ELSE 0 END)=0
    ),
    params=[job_id, repository_id, cutoff],
  )
  .map(_ => ())
}
