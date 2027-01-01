///|
// Refreshes can be pending while the last published comparison stays valid.
let merge_check_execution_allowed : String =
  // language = SQL
  #|(
  #|  r.merge_check_id IS NULL
  #|  OR EXISTS (
  #|    SELECT 1
  #|    FROM merge_check c
  #|    JOIN merge_request m ON m.id = c.merge_request_id
  #|    WHERE c.id = r.merge_check_id
  #|      AND m.status = 'open'
  #|      AND m.draft = FALSE
  #|      AND m.comparison_state = 'current'
  #|      AND c.active AND c.head_sha = m.head_sha AND c.target_sha = m.target_sha
  #|      AND c.merge_base_sha = m.merge_base_sha
  #|      AND c.target_branch = m.target_branch
  #|      AND c.candidate_sha = r.commit_sha AND c.candidate_sha = m.test_merge_sha
  #|      AND r.repository_id = m.repository_id AND r.workflow_path = c.workflow_path
  #|      AND c.generation = m.check_generation
  #|      AND c.run_number = r.number
  #|      AND (
  #|        c.automatic = TRUE
  #|        OR EXISTS (
  #|          SELECT 1
  #|          FROM branch_required_check b
  #|          WHERE b.repository_id = m.repository_id
  #|            AND b.branch = m.target_branch
  #|            AND b.workflow_path = c.workflow_path
  #|        )
  #|      )
  #|  )
  #|)
  #|  AND (
  #|    r.merge_group_id IS NULL
  #|    OR EXISTS (
  #|      SELECT 1
  #|      FROM merge_queue_group g
  #|      WHERE g.id = r.merge_group_id
  #|        AND g.state IN ('pending', 'checking', 'merged')
  #|        AND g.head_sha = r.commit_sha
  #|    )
  #|  )

///|
let retired_job_labels_sql : String = "'ubuntu-22.04', 'ubuntu-22.04-arm', 'windows-2022'"

///|
fn retired_job_label_absent_sql(job_id : String) -> String {
  let sql =
    // language = SQL
    #|NOT EXISTS (
    #|  SELECT 1
    #|  FROM pipeline_job_label retired
    $|  WHERE retired.job_id = \{job_id}
    $|    AND retired.label IN (\{retired_job_labels_sql})
    #|)
  sql
}

///|
fn provider_supports_containers_sql(provider : String) -> String {
  let sql =
    // language = SQL
    #|((
    $|  \{provider}.mode = 'vm'
    $|  AND \{provider}.config_json::jsonb ->> 'execution_mode' = 'linux-vm'
    #|  AND EXISTS (
    #|    SELECT 1 FROM pipeline_provider_label linux
    $|    WHERE linux.provider_id = \{provider}.id AND linux.label = 'linux'
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1 FROM pipeline_provider_label other_os
    $|    WHERE other_os.provider_id = \{provider}.id AND other_os.label IN ('windows', 'macos')
    #|  )
    $|) OR (\{provider}.mode = 'asg' AND (\{provider}.config_json::jsonb ->> 'execution_mode') = 'linux-ci'))
  sql
}

///|
fn provider_authorized_for_repo_sql(
  provider : String,
  repository_id : String,
) -> String {
  let sql =
    // language = SQL
    #|(
    $|  \{provider}.repository_scope = 'all'
    #|  OR EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_repository grant_
    $|    WHERE grant_.provider_id = \{provider}.id
    $|      AND grant_.repository_id = \{repository_id}
    #|  )
    #|)
  sql
}

///|
fn provider_matches_job_os_sql(provider : String, job_id : String) -> String {
  let sql =
    // language = SQL
    #|(
    #|  (
    #|    EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job_runner_group g
    $|      WHERE g.job_id = \{job_id}
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job_label os
    $|      WHERE os.job_id = \{job_id}
    #|        AND os.label IN ('linux', 'windows', 'macos')
    #|    )
    #|  )
    #|  OR EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_label os
    $|    WHERE os.provider_id = \{provider}.id
    #|      AND os.label = CASE
    #|        WHEN EXISTS (
    #|          SELECT 1
    #|          FROM pipeline_job_label os
    $|          WHERE os.job_id = \{job_id}
    #|            AND os.label = 'windows'
    #|        ) THEN 'windows'
    #|        WHEN EXISTS (
    #|          SELECT 1
    #|          FROM pipeline_job_label os
    $|          WHERE os.job_id = \{job_id}
    #|            AND os.label = 'macos'
    #|        ) THEN 'macos'
    #|        ELSE 'linux'
    #|      END
    #|  )
    #|)
  sql
}

///|
let provider_job_candidates : String =
  // language = SQL
  #|SELECT j.id, j.run_id
  #|FROM pipeline_job j
  #|JOIN pipeline_current_run r ON r.id = j.run_id
  #|JOIN pipeline_provider provider ON provider.id = $1
  #|JOIN repository repo ON repo.id = r.repository_id
  #|JOIN namespace ns ON ns.id = repo.namespace_id
  #|JOIN "user" u ON u.id = r.requested_by_user_id
  #|LEFT JOIN organization_member om ON om.user_id = u.id
  #|  AND om.organization_id = ns.organization_id
  #|WHERE j.status = 'queued'
  $|  AND \{retired_job_label_absent_sql("j.id")}
  #|  AND r.status IN ('queued', 'running')
  #|  AND r.cancel_requested = FALSE
  #|  AND repo.ready = TRUE
  #|  AND (
  #|    NOT EXISTS (
  #|      SELECT 1
  #|      FROM pipeline_job_deployment d
  #|      WHERE d.job_id = j.id
  #|    )
  #|    OR EXISTS (
  #|      SELECT 1
  #|      FROM pipeline_deployment_admission d
  #|      WHERE d.job_id = j.id
  #|    )
  #|  )
  #|  AND (
  #|    j.requires_containers = FALSE
  $|    OR \{provider_supports_containers_sql("provider")}
  #|  )
  #|  AND r.definition_version = $2
  #|  AND NOT EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_concurrency_slot s
  #|    WHERE s.run_id = r.id
  #|      AND (s.job_id IS NULL OR s.job_id = j.id)
  #|      AND s.admitted = FALSE
  #|  )
  #|  AND (
  #|    j.matrix_group = ''
  #|    OR (
  #|      SELECT COUNT(*)
  #|      FROM pipeline_job siblings
  #|      WHERE siblings.run_id = j.run_id
  #|        AND siblings.matrix_group = j.matrix_group
  #|        AND siblings.status IN ('leased', 'running')
  #|    ) < j.max_parallel
  #|  )
  $|  AND \{merge_check_execution_allowed}
  #|  AND u.status = 'active'
  #|  AND (u.is_site_admin = TRUE OR (ns.kind = 'user' AND ns.user_id = u.id) OR om.role IN ('owner', 'admin') OR (EXISTS (SELECT 1 FROM pipeline_run pr WHERE pr.id = r.id AND pr.untrusted_fork = TRUE) AND repo.fork_pr_check_policy = 'untrusted' AND (repo.visibility = 'public' OR om.role IS NOT NULL OR EXISTS (SELECT 1 FROM repository_collaborator rc WHERE rc.repository_id = repo.id AND rc.user_id = u.id))))
  $|  AND \{provider_authorized_for_repo_sql("provider", "r.repository_id")}
  $|  AND \{provider_matches_job_os_sql("provider", "j.id")}

///|
// Apply routing to each queued candidate. OFFSET 0 prevents PostgreSQL from
// pulling up EXISTS and expanding the routing view across historical jobs.
let provider_job_route_select : String =
  // language = SQL
  #|SELECT 1
  #|FROM pipeline_provider_job_routing candidate
  #|WHERE candidate.job_id = j.id
  #|  AND candidate.provider_id = provider.id
  #|  AND (candidate.environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'

///|
let attempt_select : String =
  // language = SQL
  #|SELECT
  #|  a.*,
  #|  j.run_id,
  #|  j.job_key,
  #|  r.repository_id,
  #|  r.requested_by_user_id,
  #|  r.cancel_requested,
  #|  r.definition_json,
  #|  r.definition_version,
  #|  r.commit_sha,
  #|  repo.name AS repo_name,
  #|  t.name_key AS owner_name,
  #|  pinned.environment_json,
  #|  expanded.definition_json AS job_definition_json
  #|FROM pipeline_job_attempt a
  #|JOIN pipeline_job j ON j.id = a.job_id
  #|JOIN pipeline_current_run r ON r.id = j.run_id
  #|JOIN repository repo ON repo.id = r.repository_id
  #|JOIN namespace t ON t.id = repo.namespace_id
  #|LEFT JOIN pipeline_job_environment pinned ON pinned.job_id = j.id
  #|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id = j.id

///|
// Correlate authorization with one attempt. Keep the deployment and group
// views inside EXISTS so that membership never multiplies result rows.
let attempt_allowed : String =
  // language = SQL
  #|(
  #|  NOT EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_job_deployment d
  #|    WHERE d.job_id = j.id
  #|  )
  #|  OR EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_deployment_admission d
  #|    WHERE d.job_id = j.id
  #|  )
  #|)
  #|  AND EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_provider p
  #|    JOIN namespace ns ON ns.id = repo.namespace_id
  #|    JOIN "user" u ON u.id = r.requested_by_user_id
  #|    LEFT JOIN organization_member om ON om.user_id = u.id
  #|      AND om.organization_id = ns.organization_id
  #|    WHERE p.id = a.provider_id
  #|      AND p.revoked = FALSE
  #|      AND repo.ready = TRUE
  #|      AND u.status = 'active'
  #|      AND (u.is_site_admin = TRUE OR (ns.kind = 'user' AND ns.user_id = u.id) OR om.role IN ('owner', 'admin') OR (EXISTS (SELECT 1 FROM pipeline_run pr WHERE pr.id = r.id AND pr.untrusted_fork = TRUE) AND repo.fork_pr_check_policy = 'untrusted' AND (repo.visibility = 'public' OR om.role IS NOT NULL OR EXISTS (SELECT 1 FROM repository_collaborator rc WHERE rc.repository_id = repo.id AND rc.user_id = u.id))))
  $|      AND \{provider_authorized_for_repo_sql("p", "repo.id")}
  #|      AND (
  #|        j.requires_containers = FALSE
  $|        OR \{provider_supports_containers_sql("p")}
  #|      )
  #|  )
  #|  AND EXISTS (
  #|    SELECT 1
  #|    FROM pipeline_provider_job_group g
  #|    WHERE g.job_id = j.id
  #|      AND g.provider_id = a.provider_id
  #|  )
  $|  AND \{merge_check_execution_allowed}

///|
let attempt_from : String =
  // language = SQL
  #|FROM pipeline_job_attempt a
  #|JOIN pipeline_job j ON j.id = a.job_id
  #|JOIN pipeline_current_run r ON r.id = j.run_id
  #|JOIN repository repo ON repo.id = r.repository_id

///|
/// Embed as a derived table with $1 bound to the current time in milliseconds.
/// Check authorized separately so a source reader can persist a revocation.
let running_attempt_sql : String =
  // language = SQL
  #|SELECT
  #|  a.id,
  #|  a.job_id,
  #|  a.token_hash,
  #|  a.execution_id,
  #|  r.id AS run_id,
  #|  r.repository_id,
  #|  r.commit_sha,
  #|  repo.namespace_id AS team_id,
  #|  repo.name AS repo_name,
  $|  (r.cancel_requested = FALSE AND \{attempt_allowed}) AS authorized
  $|\{attempt_from}
  #|WHERE a.status = 'running'
  #|  AND j.status = 'running'
  #|  AND r.status = 'running'
  #|  AND a.cancel_at_ms IS NULL
  #|  AND a.lease_until_ms > $1
  #|  AND a.deadline_ms > $1

///|
let expired_attempt_condition : String =
  // language = SQL
  #|a.status <> 'completed'
  #|  AND (
  #|    a.lease_until_ms IS NULL
  #|    OR a.lease_until_ms <= $1
  #|    OR a.deadline_ms <= $2
  #|    OR a.cancel_at_ms + $3 <= $4
  #|  )

///|
pub struct Attempt {
  id : @ids.AttemptId
  job_id : @ids.JobId
  run_id : @ids.RunId
  status : String
  lease_until_ms : Int64?
  deadline_ms : Int64?
  cancel_at_ms : Int64?
  execution_id : String?
  provider_id : Int64?
  cancel_requested : Bool
  log_sequence : Int64
  log_bytes : Int64
  conclusion : String?
  result_hash : String?
  owner_name : String
  repo_name : String
  repository_id : @ids.RepositoryId
  commit_sha : String
  job : JobDefinition
  environment : @environment.Definition?
}

///|
pub async fn authenticated_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
) -> Attempt? {
  let sql =
    // language = SQL
    $|\{attempt_select}
    #|WHERE a.id = $1
    #|  AND a.token_hash = $2 FOR UPDATE OF a
  let row = tx.query_opt(sql, params=[id.0, hash])
  guard row is Some(row) else { return None }
  Some({
    id: @ids.Id::new(row.get_name("id")),
    job_id: @ids.Id::new(row.get_name("job_id")),
    run_id: @ids.Id::new(row.get_name("run_id")),
    status: row.get_name("status"),
    lease_until_ms: row.get_name("lease_until_ms"),
    deadline_ms: row.get_name("deadline_ms"),
    cancel_at_ms: row.get_name("cancel_at_ms"),
    execution_id: row.get_name("execution_id"),
    provider_id: row.get_name("provider_id"),
    cancel_requested: row.get_name("cancel_requested"),
    log_sequence: row.get_name("log_sequence"),
    log_bytes: row.get_name("log_bytes"),
    conclusion: row.get_name("conclusion"),
    result_hash: row.get_name("result_hash"),
    owner_name: row.get_name("owner_name"),
    repo_name: row.get_name("repo_name"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    commit_sha: row.get_name("commit_sha"),
    job: definition(row),
    environment: (row.get_name("environment_json") : String?).map(text => {
      @json.from_json(@json.parse(text))
    }),
  })
}

///|
pub async fn authenticate_attempt(
  client : @database.Database,
  id : @ids.AttemptId,
  hash : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT a.id
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|JOIN pipeline_current_run r ON r.id = j.run_id
    #|WHERE a.id = $1
    #|  AND a.token_hash = $2
  client.query_opt(sql, params=[id.0, hash]) is Some(_)
}

///|
pub async fn attempt_allowed_now(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT a.id
    $|\{attempt_from}
    #|WHERE a.id = $1
    $|  AND \{attempt_allowed}
  tx.query_opt(sql, params=[id.0]) is Some(_)
}

///|
pub async fn request_attempt_cancel(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE id = $2
  let _ = tx.execute(sql, params=[now, id.0])
}

///|
pub async fn renew_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  until : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET lease_until_ms = $1
    #|WHERE id = $2
  let _ = tx.execute(sql, params=[until, id.0])
}

///|
pub async fn unfinished_jobs(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job
    #|WHERE run_id = $1
    #|  AND status <> 'completed'
    #|LIMIT 1
  tx.query_opt(sql, params=[run_id.0]) is Some(_)
}

///|
pub async fn run_outcomes(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> (Bool, Array[String]) {
  let select_cancellation_sql =
    // language = SQL
    #|SELECT cancel_requested
    #|FROM pipeline_current_run
    #|WHERE id = $1
  let select_pipeline_job_sql =
    // language = SQL
    #|SELECT conclusion
    #|FROM pipeline_job
    #|WHERE run_id = $1
  let row = tx.query_one(select_cancellation_sql, params=[run_id.0])
  let cancelled : Bool = row.get_name("cancel_requested")
  let conclusions : Array[String] = tx
    .query_all(select_pipeline_job_sql, params=[run_id.0])
    .map(row => row.get_name("conclusion"))
  (cancelled, conclusions)
}

///|
pub async fn finish_run(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
  conclusion : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_current_run
    #|SET
    #|  status = 'completed',
    #|  conclusion = $1,
    #|  finished_at_ms = $2,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
    #|  AND status <> 'completed'
  let _ = tx.execute(sql, params=[conclusion, now, run_id.0])
}

///|
pub async fn finish_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  conclusion : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET
    #|  status = 'completed',
    #|  conclusion = $1,
    #|  finished_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  finished_at_ms = $2
    #|WHERE id = $3
    #|  AND status <> 'completed'
  let _ = tx.execute(sql, params=[conclusion, now, id.0])
}

///|
pub async fn allows_failure(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT allow_failure
    #|FROM pipeline_job
    #|WHERE id = $1
  tx.query_one(sql, params=[job_id.0]).get_name("allow_failure")
}

///|
pub async fn complete_job(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
  effective : String,
  conclusion : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = $1,
    #|  actual_conclusion = $2
    #|WHERE id = $3
    #|  AND status <> 'completed'
  ignore(tx.execute(sql, params=[effective, conclusion, job_id.0]))
}

///|
pub async fn has_expired_attempt(
  client : @database.Database,
  now : Int64,
  grace : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT a.id
    #|FROM pipeline_job_attempt a
    $|WHERE \{expired_attempt_condition}
    #|LIMIT 1
  client.query_opt(sql, params=[now, now, grace, now]) is Some(_)
}

///|
pub struct ExpiredAttempt {
  id : @ids.AttemptId
  job_id : @ids.JobId
  run_id : @ids.RunId
  log_sequence : Int64
  status : String
  lease_until_ms : Int64?
  deadline_ms : Int64?
  cancel_at_ms : Int64?
}

///|
pub async fn expired_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  grace : Int64,
) -> Array[ExpiredAttempt] {
  let scopes =
    // language = SQL
    #|SELECT r.repository_id
    #|FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id
    #|JOIN pipeline_run r ON r.id=j.run_id
    $|WHERE \{expired_attempt_condition}
    #|ORDER BY a.lease_until_ms,a.id LIMIT 100
  let sql =
    // language = SQL
    #|SELECT a.*, j.run_id
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|JOIN pipeline_run r ON r.id=j.run_id
    $|WHERE \{expired_attempt_condition}
    #| AND r.repository_id = ANY($5::bigint[])
    #|ORDER BY a.lease_until_ms, a.id
    #|LIMIT 100 FOR UPDATE OF a SKIP LOCKED
  let repos : Array[Int64] = []
  for row in tx.query_all(scopes, params=[now, now, grace, now]) {
    let repo : Int64 = row.get_name("repository_id")
    if !repos.contains(repo) && tx.try_lock(Schedule(repo)) {
      repos.push(repo)
    }
  }
  if repos.is_empty() {
    return []
  }
  tx
  .query_all(sql, params=[now, now, grace, now, repos])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    job_id: @ids.Id::new(row.get_name("job_id")),
    run_id: @ids.Id::new(row.get_name("run_id")),
    log_sequence: row.get_name("log_sequence"),
    status: row.get_name("status"),
    lease_until_ms: row.get_name("lease_until_ms"),
    deadline_ms: row.get_name("deadline_ms"),
    cancel_at_ms: row.get_name("cancel_at_ms"),
  })
}

///|
let select_pipeline_worker_sql : String =
  // language = SQL
  #|SELECT id
  #|FROM pipeline_worker
  #|WHERE token_hash = $1

///|
pub async fn worker_id(tx : @database.DbTransaction, hash : String) -> Int64? {
  tx
  .query_opt(select_pipeline_worker_sql, params=[hash])
  .map(row => row.get_name("id"))
}

///|
pub async fn provider_label(
  tx : @database.DbTransaction,
  provider_id : Int64,
  runner_os : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT label
    #|FROM pipeline_provider_label
    #|WHERE provider_id = $1
    #|  AND label = $2
  tx.query_opt(sql, params=[provider_id, runner_os]) is Some(_)
}

///|
pub async fn provider_seen(
  tx : @database.DbTransaction,
  provider_id : Int64,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET last_seen_ms = GREATEST(last_seen_ms,$1)
    #|WHERE id IN (SELECT id FROM pipeline_provider WHERE id=$2 FOR UPDATE SKIP LOCKED)
  ignore(tx.execute(sql, params=[now, provider_id]))
}

///|
pub struct PreviousClaim {
  id : @ids.AttemptId
  token_hash : String?
}

///|
pub async fn previous_claim(
  tx : @database.DbTransaction,
  provider_id : Int64,
  request_id : String,
  worker_id : Int64?,
) -> PreviousClaim? {
  let sql =
    // language = SQL
    #|SELECT a.id, CASE WHEN r.id IS NOT NULL THEN a.token_hash END AS token_hash
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|LEFT JOIN pipeline_current_run r ON r.id = j.run_id
    #|WHERE a.provider_id = $1
    #|  AND a.request_id = $2
    #|  AND COALESCE(a.worker_id, 0) = $3
  tx
  .query_opt(sql, params=[provider_id, request_id, worker_id.unwrap_or(0L)])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    token_hash: row.get_name("token_hash"),
  })
}

///|
pub async fn historical_environment(
  tx : @database.DbTransaction,
  id : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_provider_environment
    #|WHERE id = $1
    #|  AND current_environment_id IS NOT NULL
  tx.query_opt(sql, params=[id]) is Some(_)
}

///|
pub async fn unused_credentials(
  tx : @database.DbTransaction,
  hash : String,
) -> Bool {
  let find_provider_by_hash_sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE token_hash = $1
    #|  OR registration_hash = $2
  let select_pipeline_job_attempt_sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE token_hash = $1
  tx.query_opt(find_provider_by_hash_sql, params=[hash, hash]) is None &&
  tx.query_opt(select_pipeline_job_attempt_sql, params=[hash]) is None &&
  tx.query_opt(select_pipeline_worker_sql, params=[hash]) is None
}

///|
pub async fn busy_worker(
  tx : @database.DbTransaction,
  provider_id : Int64,
  worker_id : Int64?,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE provider_id = $1
    #|  AND COALESCE(worker_id, 0) = $2
    #|  AND status <> 'completed'
    #|LIMIT 1
  tx.query_opt(sql, params=[provider_id, worker_id.unwrap_or(0L)]) is Some(_)
}

///|
pub async fn active_attempt_count(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS active
    #|FROM pipeline_job_attempt
    #|WHERE provider_id = $1
    #|  AND status <> 'completed'
  tx.query_one(sql, params=[provider_id]).get_name("active")
}

///|
pub struct Candidate {
  repository_id : Int64
  id : @ids.JobId
  run_id : @ids.RunId
  job : JobDefinition
}

///|
pub async fn next_candidate(
  tx : @database.DbTransaction,
  provider_id : Int64,
  prepared : Array[String],
  cursor : Int64,
) -> Candidate? {
  let sql =
    // language = SQL
    #|SELECT
    #|  queued.id,
    #|  queued.run_id,
    #|  r.repository_id,
    #|  j.job_key,
    #|  r.definition_version,
    #|  r.definition_json,
    #|  expanded.definition_json AS job_definition_json
    #|FROM (
    $|  \{provider_job_candidates}
    #|    AND EXISTS (
    $|      \{provider_job_route_select}
    #|        AND (
    #|          candidate.environment_id IS NULL
    #|          OR candidate.environment_id IN (
    #|            SELECT CAST(value AS BIGINT)
    #|            FROM jsonb_array_elements_text($3::text::jsonb)
    #|          )
    #|        )
    #|      LIMIT 1
    #|      OFFSET 0
    #|    )
    #|    AND j.id > $4
    #|  ORDER BY j.id
    #|  LIMIT 1
    #|) queued
    #|JOIN pipeline_job j ON j.id = queued.id
    #|JOIN pipeline_current_run r ON r.id = queued.run_id
    #|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id = j.id
  tx
  .query_opt(sql, params=[
    provider_id,
    @workflow.format_version.to_int64(),
    ToJson::to_json(prepared).stringify(),
    cursor,
  ])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    run_id: @ids.Id::new(row.get_name("run_id")),
    repository_id: row.get_name("repository_id"),
    job: definition(row),
  })
}

///|
pub async fn pin_environment(
  tx : @database.DbTransaction,
  provider_id : Int64,
  job_id : @ids.JobId,
  prepared : Array[String],
) -> Unit {
  let select_pipeline_provider_job_routing_sql =
    // language = SQL
    #|SELECT environment_json
    #|FROM pipeline_provider_job_routing
    #|WHERE provider_id = $1
    #|  AND job_id = $2
    #|  AND (environment_json::jsonb ->> 'selector') IS DISTINCT FROM 'ubuntu-22.04'
    #|  AND (
    #|    environment_id IS NULL
    #|    OR environment_id IN (
    #|      SELECT CAST(value AS BIGINT)
    #|      FROM jsonb_array_elements_text($3::text::jsonb)
    #|    )
    #|  )
    #|ORDER BY is_default DESC, environment_id
    #|LIMIT 1
  let insert_pipeline_job_environment_sql =
    // language = SQL
    #|INSERT INTO pipeline_job_environment (job_id, environment_json)
    #|VALUES ($1, $2)
    #|ON CONFLICT DO NOTHING
  let selected = tx.query_one(select_pipeline_provider_job_routing_sql, params=[
    provider_id,
    job_id.0,
    ToJson::to_json(prepared).stringify(),
  ])
  if (selected.get_name("environment_json") : String?) is Some(environment) {
    ignore(
      tx.execute(insert_pipeline_job_environment_sql, params=[
        job_id.0,
        environment,
      ]),
    )
  }
}

///|
pub async fn claim_job(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'leased'
    #|WHERE id = $1
    #|  AND status = 'queued'
  tx.execute(sql, params=[job_id.0]) == 1
}

///|
pub async fn insert_lease(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
  provider_id : Int64,
  request_id : String,
  hash : String,
  until : Int64,
) -> @ids.AttemptId {
  let sql =
    // language = SQL
    #|WITH allocated AS (
    #|INSERT INTO job_attempt_counter (scope_id, last_number)
    #|VALUES ($1, 1)
    #|ON CONFLICT (scope_id) DO UPDATE SET last_number = job_attempt_counter.last_number + 1
    #|RETURNING last_number AS number)
    #|INSERT INTO pipeline_job_attempt (job_id, number, status, provider_id, request_id, token_hash, lease_until_ms)
    #|SELECT $1, number, 'leased', $2, $3, $4, $5 FROM allocated
    #|RETURNING id
  @ids.Id::new(
    tx
    .query_one(sql, params=[job_id.0, provider_id, request_id, hash, until])
    .get_name("id"),
  )
}

///|
pub async fn assign_worker(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  worker_id : Int64,
  single_use : Bool,
) -> Unit {
  let update_pipeline_job_attempt_sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET worker_id = $1
    #|WHERE id = $2
  let update_pipeline_worker_sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET state = 'busy',
    #|  draining = CASE WHEN $1 THEN TRUE ELSE draining END
    #|WHERE id = $2
  ignore(tx.execute(update_pipeline_job_attempt_sql, params=[worker_id, id.0]))
  ignore(tx.execute(update_pipeline_worker_sql, params=[single_use, worker_id]))
}

///|
pub async fn mark_run_running(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_current_run
    #|SET
    #|  status = 'running',
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  let _ = tx.execute(sql, params=[run_id.0])
}

///|
pub struct ClaimContext {
  public_id : Int64
  run_attempt : Int64
  workflow_run_number : Int64?
  source_branch : String
  workflow_name : String
  context : @workflow.RunContext?
  actor_name : String
  mr_number : Int64?
}

///|
pub async fn claim_context(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> ClaimContext {
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(r.public_run_id, r.id) AS public_id,
    #|  r.run_attempt,
    #|  r.workflow_run_number,
    #|  r.source_branch,
    #|  r.workflow_name,
    #|  r.context_json,
    #|  (
    #|    SELECT name_key
    #|    FROM "user"
    #|    WHERE id = r.requested_by_user_id
    #|  ) AS actor_name,
    #|  m.number AS mr_number
    #|FROM pipeline_current_run r
    #|LEFT JOIN merge_check c ON c.id = r.merge_check_id
    #|LEFT JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE r.id = $1
  let row = tx.query_one(sql, params=[run_id.0])
  {
    public_id: row.get_name("public_id"),
    run_attempt: row.get_name("run_attempt"),
    workflow_run_number: row.get_name("workflow_run_number"),
    source_branch: row.get_name("source_branch"),
    workflow_name: row.get_name("workflow_name"),
    context: (row.get_name("context_json") : String?).map(
      @workflow.parse_run_context,
    ),
    actor_name: row.get_name("actor_name"),
    mr_number: row.get_name("mr_number"),
  }
}

///|
pub async fn bind_execution(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  execution_id : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET execution_id = $1
    #|WHERE id = $2
  let _ = tx.execute(sql, params=[execution_id, id.0])
}

///|
pub async fn insert_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  ordinal : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_step (attempt_id, step_id, ordinal)
    #|VALUES ($1, $2, $3)
  let _ = tx.execute(sql, params=[id.0, step_id, ordinal])
}

///|
pub async fn start_job(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  job_id : @ids.JobId,
  now : Int64,
  deadline : Int64,
) -> Unit {
  let update_pipeline_job_attempt_sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET status = 'running',
    #|  started_at_ms = $1,
    #|  deadline_ms = $2
    #|WHERE id = $3
  let update_pipeline_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'running'
    #|WHERE id = $1
  let _ = tx.execute(update_pipeline_job_attempt_sql, params=[
    now,
    deadline,
    id.0,
  ])
  let _ = tx.execute(update_pipeline_job_sql, params=[job_id.0])
}

///|
pub async fn steps_succeeded(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT step_id
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND state NOT IN ('success', 'skipped')
    #|LIMIT 1
  tx.query_opt(sql, params=[id.0]) is None
}

///|
pub async fn record_result(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  conclusion : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET result_hash = $1,
    #|  reported_conclusion = $2
    #|WHERE id = $3
  let _ = tx.execute(sql, params=[hash, conclusion, id.0])
}

///|
pub async fn has_active_runs(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_current_run
    #|WHERE status IN ('queued', 'running')
    #|LIMIT 1
  client.query_opt(sql) is Some(_)
}

///|
pub async fn lock_provider_credentials(
  tx : @database.DbTransaction,
  hash : String,
) -> Unit {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_provider WHERE token_hash=$1 OR id IN
    #| (SELECT provider_id FROM pipeline_worker WHERE token_hash=$1)
    #| ORDER BY id FOR UPDATE
  ignore(tx.query_all(sql, params=[hash]))
}

///|
pub async fn lock_candidate(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  job : @ids.JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT j.id FROM pipeline_job j JOIN pipeline_run r ON j.run_id=r.id
    #|JOIN repository repo ON repo.id=r.repository_id
    #|JOIN "user" actor ON actor.id=r.requested_by_user_id
    #|WHERE r.id=$1 AND j.id=$2 AND j.status='queued' AND repo.ready
    #|FOR SHARE OF actor SKIP LOCKED FOR KEY SHARE OF repo SKIP LOCKED FOR UPDATE OF r,j SKIP LOCKED
  tx.query_opt(sql, params=[run.0, job.0]) is Some(_)
}

///|
pub async fn lock_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  scheduling~ : Bool = false,
  pipeline_config~ : Bool = false,
) -> Unit {
  let scope =
    // language = SQL
    #|SELECT r.repository_id FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id
    #|JOIN pipeline_run r ON r.id=j.run_id WHERE a.id=$1
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_job_attempt WHERE id=$1 FOR UPDATE
  if (scheduling || pipeline_config) &&
    tx.query_opt(scope, params=[id.0]) is Some(row) {
    let repository_id : Int64 = row.get_name("repository_id")
    if scheduling {
      tx.lock(Schedule(repository_id))
    }
    if pipeline_config {
      tx.lock(PipelineConfig(repository_id), shared=true)
    }
  }
  ignore(tx.query_opt(sql, params=[id.0]))
}

///|
pub(all) enum RunnerRole {
  Standalone
  Controller
  Worker
}

///|
pub async fn runner_role(
  client : @database.Database,
  hash : String,
) -> RunnerRole? {
  let sql =
    // language = SQL
    #|SELECT FALSE AS worker, mode FROM pipeline_provider
    #|WHERE token_hash = $1 AND NOT revoked
    #|UNION ALL
    #|SELECT TRUE, p.mode FROM pipeline_worker w
    #|JOIN pipeline_provider p ON p.id = w.provider_id
    #|WHERE w.token_hash = $1 AND NOT p.revoked
  guard client.query_opt(sql, params=[hash]) is Some(row) else { return None }
  if row.get_name("worker") {
    Some(Worker)
  } else if (row.get_name("mode") : String).is_empty() {
    Some(Standalone)
  } else {
    Some(Controller)
  }
}
