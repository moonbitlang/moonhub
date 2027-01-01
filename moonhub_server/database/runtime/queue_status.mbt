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
    #|JOIN namespace ns ON ns.id = repo.namespace_id
    #|JOIN "user" u ON u.id = $1
    #|LEFT JOIN organization_member om ON om.organization_id = ns.organization_id
    #|  AND om.user_id = u.id
    #|WHERE repo.id = $2
    #|  AND repo.ready = TRUE
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR (ns.kind = 'user' AND ns.user_id = u.id) OR om.role IN ('owner', 'admin'))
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
    $|  AND \{provider_supports_containers_sql("p")}
    $|  AND \{provider_authorized_for_repo_sql("p", "$1")}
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
    $|    OR \{provider_supports_containers_sql("p")} AS supports_containers,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_job_routing candidate
    #|    WHERE candidate.job_id = $1
    #|      AND candidate.provider_id = p.id
    #|      AND (candidate.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    $|      AND \{retired_job_label_absent_sql("$1")}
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
    $|  AND \{provider_authorized_for_repo_sql("p", "$2")}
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
    #|  AND (route.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    $|  AND \{retired_job_label_absent_sql("$1")}
    #|  AND p.revoked = FALSE
    #|  AND p.paused = FALSE
    #|  AND (
    #|    NOT EXISTS (SELECT 1 FROM pipeline_job j WHERE j.id = $1 AND j.requires_containers)
    $|    OR \{provider_supports_containers_sql("p")}
    #|  )
    $|  AND \{provider_authorized_for_repo_sql("p", "$2")}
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

///|
pub async fn waiting_deployment_jobs(
  client : @database.Database,
  job_ids : Array[Int64],
) -> Array[Int64] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT DISTINCT job_id
    #|FROM pipeline_job_deployment
    #|WHERE job_id = ANY($1::bigint[])
    #|  AND state = 'pending'
  client
  .query_all(sql, params=[job_ids])
  .map(row => (row.get_name("job_id") : Int64))
}

///|
pub async fn concurrency_wait_jobs(
  client : @database.Database,
  id : @ids.RunId,
  job_ids : Array[Int64],
) -> (Bool, Array[Int64]) {
  if job_ids.is_empty() {
    return (false, [])
  }
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_concurrency_slot
    #|WHERE run_id = $1
    #|  AND admitted = FALSE
    #|  AND (job_id IS NULL OR job_id = ANY($2::bigint[]))
  let mut run_wide = false
  let matched : Array[Int64] = []
  for row in client.query_all(sql, params=[id.0, job_ids]) {
    match (row.get_name("job_id") : Int64?) {
      None => run_wide = true
      Some(job_id) => matched.push(job_id)
    }
  }
  (run_wide, matched)
}

///|
pub async fn blocked_matrix_jobs(
  client : @database.Database,
  run_id : @ids.RunId,
  job_ids : Array[Int64],
) -> Array[Int64] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT j.id
    #|FROM pipeline_job j
    #|LEFT JOIN (
    #|  SELECT matrix_group, COUNT(*) AS active_count
    #|  FROM pipeline_job
    #|  WHERE run_id = $1
    #|    AND matrix_group <> ''
    #|    AND status IN ('leased', 'running')
    #|  GROUP BY matrix_group
    #|) active ON active.matrix_group = j.matrix_group
    #|WHERE j.id = ANY($2::bigint[])
    #|  AND j.matrix_group <> ''
    #|  AND COALESCE(active.active_count, 0) >= j.max_parallel
  client
  .query_all(sql, params=[run_id.0, job_ids])
  .map(row => (row.get_name("id") : Int64))
}

///|
pub async fn job_routing_status(
  client : @database.Database,
  job_ids : Array[Int64],
) -> Array[(Int64, Bool, Bool)] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT
    #|  j.id AS job_id,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_runner_group g
    #|    WHERE g.job_id = j.id
    #|  ) AS has_routing,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_job_group pg
    #|    WHERE pg.job_id = j.id
    #|  ) AS has_assigned
    #|FROM pipeline_job j
    #|WHERE j.id = ANY($1::bigint[])
  client
  .query_all(sql, params=[job_ids])
  .map(row => {
    (
      (row.get_name("job_id") : Int64),
      (row.get_name("has_routing") : Bool),
      (row.get_name("has_assigned") : Bool),
    )
  })
}

///|
pub struct AuthorizedProvider {
  id : Int64
  paused : Bool
  last_seen_ms : Int64?
  supports_containers : Bool
  idle : Bool
}

///|
pub async fn authorized_providers(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Array[AuthorizedProvider] {
  let sql =
    // language = SQL
    #|SELECT
    #|  p.id,
    #|  p.paused,
    #|  p.last_seen_ms,
    $|  \{provider_supports_containers_sql("p")} AS supports_containers,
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
    #|        AND w.last_seen_ms > floor(extract(epoch FROM clock_timestamp()))::bigint * 1000 - 180000
    #|    )
    #|  ) AS idle
    #|FROM pipeline_provider p
    #|WHERE p.revoked = FALSE
    #|  AND p.mode IN ('', 'asg', 'tart', 'vm')
    $|  AND \{provider_authorized_for_repo_sql("p", "$1")}
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    id: row.get_name("id"),
    paused: row.get_name("paused"),
    last_seen_ms: row.get_name("last_seen_ms"),
    supports_containers: row.get_name("supports_containers"),
    idle: row.get_name("idle"),
  })
}

///|
pub async fn routing_matches(
  client : @database.Database,
  job_ids : Array[Int64],
  repository_id : @ids.RepositoryId,
) -> Array[(Int64, Int64)] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT DISTINCT candidate.job_id, candidate.provider_id
    #|FROM pipeline_provider_job_routing candidate
    #|JOIN pipeline_provider p ON p.id = candidate.provider_id
    #|WHERE candidate.job_id = ANY($1::bigint[])
    #|  AND (candidate.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    $|  AND \{retired_job_label_absent_sql("candidate.job_id")}
    #|  AND p.revoked = FALSE
    #|  AND p.mode IN ('', 'asg', 'tart', 'vm')
    $|  AND \{provider_authorized_for_repo_sql("p", "$2")}
  client
  .query_all(sql, params=[job_ids, repository_id.0])
  .map(row => {
    ((row.get_name("job_id") : Int64), (row.get_name("provider_id") : Int64))
  })
}

///|
pub async fn jobs_with_environment(
  client : @database.Database,
  job_ids : Array[Int64],
) -> Array[Int64] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT DISTINCT job_id
    #|FROM pipeline_job_environment
    #|WHERE job_id = ANY($1::bigint[])
  client
  .query_all(sql, params=[job_ids])
  .map(row => (row.get_name("job_id") : Int64))
}

///|
pub async fn online_environment_unavailable_jobs(
  client : @database.Database,
  job_ids : Array[Int64],
  repository_id : @ids.RepositoryId,
  cutoff : Int64,
) -> Array[Int64] {
  if job_ids.is_empty() {
    return []
  }
  let sql =
    // language = SQL
    #|SELECT route.job_id
    #|FROM pipeline_provider_job_routing route
    #|JOIN pipeline_provider_environment e ON e.id = route.environment_id
    #|JOIN pipeline_provider p ON p.id = route.provider_id
    #|JOIN pipeline_job j ON j.id = route.job_id
    #|WHERE route.job_id = ANY($1::bigint[])
    #|  AND (route.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    $|  AND \{retired_job_label_absent_sql("route.job_id")}
    #|  AND p.revoked = FALSE
    #|  AND p.paused = FALSE
    #|  AND (
    #|    NOT j.requires_containers
    $|    OR \{provider_supports_containers_sql("p")}
    #|  )
    $|  AND \{provider_authorized_for_repo_sql("p", "$2")}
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
  client
  .query_all(sql, params=[job_ids, repository_id.0, cutoff])
  .map(row => (row.get_name("job_id") : Int64))
}
