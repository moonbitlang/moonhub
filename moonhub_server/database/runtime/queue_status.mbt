///|
pub async fn queue_eligible(
  client : @database.Database,
  requested_by_user_id : @ids.UserId,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT repo.id
    #|FROM repository repo
    #|JOIN "user" u ON u.id = $1
    #|LEFT JOIN team_member tm ON tm.team_id = repo.team_id
    #|  AND tm.user_id = u.id
    #|WHERE repo.id = $2
    #|  AND repo.ready = TRUE
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin'))
  client
  .query_opt(sql, params=[requested_by_user_id.0, repository_id.0])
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
fn decode_queue_job(row : @pgclient.Row) -> QueueJob raise {
  {
    job_key: row.get_name("job_key"),
    id: @ids.Id::new(row.get_name("id")),
    status: row.get_name("status"),
    requires_containers: row.get_name("requires_containers"),
  }
}

///|
pub async fn queue_jobs(
  client : @database.Database,
  id : @ids.RunId,
) -> Array[QueueJob] {
  let sql =
    // language = SQL
    #|SELECT id, job_key, status, requires_containers
    #|FROM pipeline_job
    #|WHERE run_id = $1
    #|  AND status IN ('waiting', 'queued')
    #|ORDER BY ordinal
  client.query_all(sql, params=[id.0]).map(decode_queue_job)
}

///|
pub async fn job_waiting(client : @database.Database, id : Int64) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_job_deployment
    #|WHERE job_id = $1
    #|  AND state = 'pending'
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn concurrency_wait(
  client : @database.Database,
  id : @ids.RunId,
  source_id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_concurrency_slot
    #|WHERE run_id = $1
    #|  AND (job_id IS NULL OR job_id = $2)
    #|  AND admitted = FALSE
  client.query_opt(sql, params=[id.0, source_id]).map(_ => ())
}

///|
pub async fn blocked_job(client : @database.Database, id : Int64) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT j.id
    #|FROM pipeline_job j
    #|WHERE j.id = $1
    #|  AND j.matrix_group <> ''
    #|  AND (
    #|    SELECT COUNT(*)
    #|    FROM pipeline_job s
    #|    WHERE s.run_id = j.run_id
    #|      AND s.matrix_group = j.matrix_group
    #|      AND s.status IN ('leased', 'running')
    #|  ) >= j.max_parallel
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn has_provider(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT p.id
    #|FROM pipeline_provider p
    #|WHERE p.revoked = FALSE
    #|  AND p.mode IN ('', 'asg', 'tart', 'vm')
    #|  AND ((p.mode = 'vm' AND p.config_json::jsonb ->> 'execution_mode' = 'linux-vm')
    #|    OR (p.mode = 'asg' AND p.config_json::jsonb ->> 'execution_mode' = 'linux-ci'))
    #|  AND (
    #|    p.repository_scope = 'all'
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_provider_repository g
    #|      WHERE g.provider_id = p.id
    #|        AND g.repository_id = $1
    #|    )
    #|  )
  client.query_opt(sql, params=[repository_id.0]).map(_ => ())
}

///|
pub async fn has_routing(
  client : @database.Database,
  job_id : @ids.JobId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_job_runner_group
    #|WHERE job_id = $1
  client.query_opt(sql, params=[job_id.0]).map(_ => ())
}

///|
pub async fn assigned_provider(
  client : @database.Database,
  job_id : @ids.JobId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_provider_job_group
    #|WHERE job_id = $1
  client.query_opt(sql, params=[job_id.0]).map(_ => ())
}

///|
pub struct ProviderCandidate {
  matches_labels : Bool
  supports_containers : Bool
  paused : Bool
  idle : Bool
  last_seen_ms : Int64?
}

///|
fn decode_candidate(row : @pgclient.Row) -> ProviderCandidate raise {
  {
    matches_labels: row.get_name("matches_labels"),
    supports_containers: row.get_name("supports_containers"),
    paused: row.get_name("paused"),
    idle: row.get_name("idle"),
    last_seen_ms: row.get_name("last_seen_ms"),
  }
}

///|
pub async fn provider_candidates(
  client : @database.Database,
  job_id : @ids.JobId,
  repository_id : @ids.RepositoryId,
) -> Array[ProviderCandidate] {
  let sql =
    // language = SQL
    #|SELECT
    #|  p.paused,
    #|  p.last_seen_ms,
    #|  NOT EXISTS (SELECT 1 FROM pipeline_job j WHERE j.id = $1 AND j.requires_containers)
    #|    OR (p.mode = 'vm' AND p.config_json::jsonb ->> 'execution_mode' = 'linux-vm')
    #|    OR (p.mode = 'asg' AND (p.config_json::jsonb ->> 'execution_mode') = 'linux-ci') AS supports_containers,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_job_routing candidate
    #|    WHERE candidate.job_id = $1
    #|      AND candidate.provider_id = p.id
    #|      AND (candidate.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    #|      AND NOT EXISTS (
    #|        SELECT 1 FROM pipeline_job_label retired
    #|        WHERE retired.job_id = $1 AND retired.label IN ('ubuntu-22.04', 'ubuntu-22.04-arm', 'windows-2022')
    #|      )
    #|  ) AS matches_labels,
    #|  (
    #|    NOT EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job_attempt a
    #|      WHERE a.provider_id = p.id AND a.status <> 'completed'
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_worker w
    #|      WHERE w.provider_id = p.id AND w.state = 'ready' AND w.draining = FALSE
    #|        AND w.applied_revision = p.config_revision
    #|        AND w.last_seen_ms > floor(extract(epoch FROM clock_timestamp()))::bigint * 1000 -180000
    #|    )
    #|  ) AS idle
    #|FROM pipeline_provider p
    #|WHERE p.revoked = FALSE
    #|  AND p.mode IN ('', 'asg', 'tart', 'vm')
    #|  AND (
    #|    p.repository_scope = 'all'
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_provider_repository g
    #|      WHERE g.provider_id = p.id
    #|        AND g.repository_id = $2
    #|    )
    #|  )
  client
  .query_all(sql, params=[job_id.0, repository_id.0])
  .map(decode_candidate)
}

///|
pub async fn has_matching_provider(
  client : @database.Database,
  job_id : @ids.JobId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_job_environment
    #|WHERE job_id = $1
  client.query_opt(sql, params=[job_id.0]).map(_ => ())
}

///|
pub async fn online_provider(
  client : @database.Database,
  job_id : @ids.JobId,
  repository_id : @ids.RepositoryId,
  cutoff : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_provider_job_routing route
    #|JOIN pipeline_provider_environment e ON e.id = route.environment_id
    #|JOIN pipeline_provider p ON p.id = route.provider_id
    #|WHERE route.job_id = $1
    #|  AND p.revoked = FALSE
    #|  AND p.paused = FALSE
    #|  AND (
    #|    p.repository_scope = 'all'
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_provider_repository grant_
    #|      WHERE grant_.provider_id = p.id
    #|        AND grant_.repository_id = $2
    #|    )
    #|  )
    #|GROUP BY route.job_id
    #|HAVING MAX(CASE WHEN e.current_environment_id IS NOT NULL THEN 1 ELSE 0 END) = 1
    #|  AND MAX(
    #|    CASE
    #|      WHEN EXISTS (
    #|        SELECT 1
    #|        FROM pipeline_worker w
    #|        JOIN jsonb_array_elements_text(
    #|          CASE jsonb_typeof(w.prepared_environments_json::jsonb)
    #|            WHEN 'array' THEN w.prepared_environments_json::jsonb
    #|            WHEN 'object' THEN jsonb_path_query_array(w.prepared_environments_json::jsonb, '$.*')
    #|            ELSE '[]'::jsonb
    #|          END
    #|        ) ready ON CAST(ready.value AS BIGINT) = e.id
    #|        WHERE w.provider_id = p.id
    #|          AND w.state = 'ready'
    #|          AND w.draining = FALSE
    #|          AND w.applied_revision = p.config_revision
    #|          AND w.last_seen_ms > $3
    #|      ) THEN 1
    #|      ELSE 0
    #|    END
    #|  ) = 0
  client.query_opt(sql, params=[job_id.0, repository_id.0, cutoff]).map(_ => ())
}
