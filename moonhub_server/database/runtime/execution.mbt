///|
// Refreshes can be pending while the last published comparison stays valid.
let merge_check_execution_allowed : String =
  #|(r.merge_check_id IS NULL OR EXISTS (
  #|  SELECT 1 FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id
  #|  WHERE c.id = r.merge_check_id AND m.status = 'open' AND m.draft = 0 AND m.comparison_state = 'current'
  #|    AND c.version = m.current_version AND c.generation = m.check_generation AND c.run_number = r.number
  #|    AND (c.automatic = 1 OR EXISTS (
  #|      SELECT 1 FROM branch_required_check b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.workflow_path = c.workflow_path
  #|    ))
  #|)) AND (r.merge_group_id IS NULL OR EXISTS (
  #|  SELECT 1 FROM merge_queue_group g WHERE g.id = r.merge_group_id
  #|    AND g.state IN ('pending', 'checking', 'merged') AND g.head_sha = r.commit_sha
  #|))

///|
let provider_job_candidates : String =
  $|SELECT j.id, j.run_id FROM pipeline_job j JOIN pipeline_current_run r ON r.id = j.run_id
  $|JOIN pipeline_provider provider ON provider.id = ?
  $|JOIN repository repo ON repo.id = r.repository_id JOIN "user" u ON u.id = r.requested_by_user_id
  $|LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = repo.team_id
  $|WHERE j.status = 'queued' AND r.status IN ('queued', 'running') AND r.cancel_requested = 0 AND repo.ready = 1
  $|AND (NOT EXISTS (SELECT 1 FROM pipeline_job_deployment d WHERE d.job_id=j.id) OR EXISTS (SELECT 1 FROM pipeline_deployment_admission d WHERE d.job_id=j.id))
  $|AND (j.requires_containers=0 OR (provider.mode='asg' AND json_extract(provider.config_json,'$.execution_mode')='linux-ci'))
  $|AND r.definition_version = ?
  $|AND NOT EXISTS (SELECT 1 FROM pipeline_concurrency_slot s WHERE s.run_id=r.id AND (s.job_id IS NULL OR s.job_id=j.id) AND s.admitted=0)
  $|AND (j.matrix_group='' OR (SELECT COUNT(*) FROM pipeline_job siblings WHERE siblings.run_id=j.run_id AND siblings.matrix_group=j.matrix_group AND siblings.status IN ('leased','running')) < j.max_parallel)
  $|AND \{merge_check_execution_allowed}
  $|AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin'))
  $|AND (provider.repository_scope = 'all' OR EXISTS (SELECT 1 FROM pipeline_provider_repository g WHERE g.provider_id = provider.id AND g.repository_id = r.repository_id))
  $|AND ((EXISTS (SELECT 1 FROM pipeline_job_runner_group g WHERE g.job_id=j.id)
  $|  AND NOT EXISTS (SELECT 1 FROM pipeline_job_label os WHERE os.job_id=j.id AND os.label IN ('linux','windows','macos')))
  $|OR EXISTS (SELECT 1 FROM pipeline_provider_label os WHERE os.provider_id=provider.id AND os.label=
  $|  CASE WHEN EXISTS (SELECT 1 FROM pipeline_job_label os WHERE os.job_id=j.id AND os.label='windows') THEN 'windows'
  $|  WHEN EXISTS (SELECT 1 FROM pipeline_job_label os WHERE os.job_id=j.id AND os.label='macos') THEN 'macos' ELSE 'linux' END))

///|
// Apply routing to each queued candidate. OFFSET 0 prevents PostgreSQL from
// pulling up EXISTS and expanding the routing view across historical jobs.
let provider_job_route_select : String =
  #|SELECT 1 FROM pipeline_provider_job_routing candidate
  #|WHERE candidate.job_id=j.id AND candidate.provider_id=provider.id

///|
let attempt_select : String =
  #|SELECT a.*, j.run_id, j.job_key, r.repository_id, r.requested_by_user_id,
  #|  r.cancel_requested, r.definition_json, r.definition_version, r.commit_sha,
  #|  repo.name AS repo_name, t.name_key AS owner_name, pinned.environment_json, expanded.definition_json AS job_definition_json
  #|FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id = a.job_id
  #|JOIN pipeline_current_run r ON r.id = j.run_id
  #|JOIN repository repo ON repo.id = r.repository_id JOIN team t ON t.id = repo.team_id
  #|LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id
  #|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id=j.id

///|
// Correlate authorization with one attempt. Keep the deployment and group
// views inside EXISTS so that membership never multiplies result rows.
let attempt_allowed : String =
  $|(NOT EXISTS (SELECT 1 FROM pipeline_job_deployment d WHERE d.job_id=j.id)
  $| OR EXISTS (SELECT 1 FROM pipeline_deployment_admission d WHERE d.job_id=j.id))
  $|AND EXISTS (
  $| SELECT 1 FROM pipeline_provider p JOIN "user" u ON u.id=r.requested_by_user_id
  $| LEFT JOIN team_member tm ON tm.user_id=u.id AND tm.team_id=repo.team_id
  $| WHERE p.id=a.provider_id AND p.revoked=0 AND repo.ready=1 AND u.status='active'
  $| AND (u.is_site_admin=1 OR tm.role IN ('owner','admin'))
  $| AND (p.repository_scope='all' OR EXISTS (SELECT 1 FROM pipeline_provider_repository g WHERE g.provider_id=p.id AND g.repository_id=repo.id))
  $| AND (j.requires_containers=0 OR (p.mode='asg' AND json_extract(p.config_json,'$.execution_mode')='linux-ci'))
  $|)
  $|AND EXISTS (SELECT 1 FROM pipeline_provider_job_group g WHERE g.job_id=j.id AND g.provider_id=a.provider_id)
  $|AND \{merge_check_execution_allowed}

///|
let attempt_from : String =
  #|FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id
  #|JOIN pipeline_current_run r ON r.id=j.run_id JOIN repository repo ON repo.id=r.repository_id

///|
/// Embed as a derived table with ?1 bound to the current time in milliseconds.
/// Check authorized separately so a source reader can persist a revocation.
let running_attempt_sql : String =
  $|SELECT a.id, a.job_id, a.token_hash, a.execution_id, r.id AS run_id,
  $| r.repository_id, r.commit_sha, repo.team_id, repo.name AS repo_name,
  $| (r.cancel_requested=0 AND \{attempt_allowed}) AS authorized
  $|\{attempt_from}
  $|WHERE a.status='running' AND j.status='running' AND r.status='running'
  $| AND a.cancel_at_ms IS NULL AND a.lease_until_ms>?1 AND a.deadline_ms>?1

///|
let expired_attempt_condition : String = "a.status <> 'completed' AND (a.lease_until_ms IS NULL OR a.lease_until_ms <= ? OR a.deadline_ms <= ? OR a.cancel_at_ms + ? <= ?)"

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
) -> Attempt {
  let row = tx.query_opt(
    "\{attempt_select} WHERE a.id = ? AND a.token_hash = ?",
    params=[id, hash],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
  {
    id: row.get_name("id"),
    job_id: row.get_name("job_id"),
    run_id: row.get_name("run_id"),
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
    repository_id: row.get_name("repository_id"),
    commit_sha: row.get_name("commit_sha"),
    job: definition(row),
    environment: (row.get_name("environment_json") : String?).map(text => {
      @json.from_json(@json.parse(text))
    }),
  }
}

///|
pub async fn authenticate_attempt(
  client : @database.DbClient,
  id : @ids.AttemptId,
  hash : String,
) -> Unit {
  guard client.query_opt(
      "SELECT a.id FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id JOIN pipeline_current_run r ON r.id=j.run_id WHERE a.id = ? AND a.token_hash = ?",
      params=[id, hash],
    )
    is Some(_) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
}

///|
pub async fn attempt_allowed_now(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Bool {
  tx.query_opt(
    "SELECT a.id \{attempt_from} WHERE a.id=? AND \{attempt_allowed}",
    params=[id],
  )
  is Some(_)
}

///|
pub async fn request_attempt_cancel(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  now : Int64,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms = COALESCE(cancel_at_ms, ?) WHERE id = ?",
    params=[now, id],
  )
}

///|
pub async fn renew_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  until : Int64,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET lease_until_ms = ? WHERE id = ?",
    params=[until, id],
  )
}

///|
pub async fn unfinished_jobs(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_job WHERE run_id = ? AND status <> 'completed' LIMIT 1",
    params=[run_id],
  )
  is Some(_)
}

///|
pub async fn run_outcomes(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> (Bool, Array[String]) {
  let row = tx.query_one(
    "SELECT cancel_requested FROM pipeline_current_run WHERE id = ?",
    params=[run_id],
  )
  let cancelled : Bool = row.get_name("cancel_requested")
  let conclusions : Array[String] = tx
    .query_all("SELECT conclusion FROM pipeline_job WHERE run_id = ?", params=[
      run_id,
    ])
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
  let _ = tx.execute(
    "UPDATE pipeline_current_run SET status = 'completed', conclusion = ?, finished_at_ms = ?, updated_at = datetime('now') WHERE id = ? AND status <> 'completed'",
    params=[conclusion, now, run_id],
  )
}

///|
pub async fn finish_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  conclusion : String,
  now : Int64,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET status = 'completed', conclusion = ?, finished_at = datetime('now'), finished_at_ms = ? WHERE id = ? AND status <> 'completed'",
    params=[conclusion, now, id],
  )
}

///|
pub async fn allows_failure(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
) -> Bool {
  tx
  .query_one("SELECT allow_failure FROM pipeline_job WHERE id=?", params=[
    job_id,
  ])
  .get_name("allow_failure")
}

///|
pub async fn complete_job(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
  effective : String,
  conclusion : String,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_job SET status='completed',conclusion=?,actual_conclusion=? WHERE id=? AND status<>'completed'",
      params=[effective, conclusion, job_id],
    ),
  )
}

///|
pub async fn has_expired_attempt(
  client : @database.DbClient,
  now : Int64,
  grace : Int64,
) -> Bool {
  client.query_opt(
    "SELECT a.id FROM pipeline_job_attempt a WHERE \{expired_attempt_condition} LIMIT 1",
    params=[now, now, grace, now],
  )
  is Some(_)
}

///|
pub struct ExpiredAttempt {
  id : @ids.AttemptId
  job_id : @ids.JobId
  run_id : @ids.RunId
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
  tx
  .query_all(
    "SELECT a.*, j.run_id FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id = a.job_id WHERE \{expired_attempt_condition} ORDER BY a.lease_until_ms, a.id LIMIT 100",
    params=[now, now, grace, now],
  )
  .map(row => {
    id: row.get_name("id"),
    job_id: row.get_name("job_id"),
    run_id: row.get_name("run_id"),
    status: row.get_name("status"),
    lease_until_ms: row.get_name("lease_until_ms"),
    deadline_ms: row.get_name("deadline_ms"),
    cancel_at_ms: row.get_name("cancel_at_ms"),
  })
}

///|
pub async fn worker_id(tx : @database.DbTransaction, hash : String) -> Int64? {
  tx
  .query_opt("SELECT id FROM pipeline_worker WHERE token_hash=?", params=[hash])
  .map(row => row.get_name("id"))
}

///|
pub async fn provider_label(
  tx : @database.DbTransaction,
  provider_id : Int64,
  runner_os : String,
) -> Bool {
  tx.query_opt(
    "SELECT label FROM pipeline_provider_label WHERE provider_id=? AND label=?",
    params=[provider_id, runner_os],
  )
  is Some(_)
}

///|
pub async fn provider_seen(
  tx : @database.DbTransaction,
  provider_id : Int64,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute("UPDATE pipeline_provider SET last_seen_ms = ? WHERE id = ?", params=[
      now, provider_id,
    ]),
  )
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
  tx
  .query_opt(
    "SELECT a.id, CASE WHEN r.id IS NOT NULL THEN a.token_hash END AS token_hash FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id LEFT JOIN pipeline_current_run r ON r.id=j.run_id WHERE a.provider_id = ? AND a.request_id = ? AND COALESCE(a.worker_id,0) = ?",
    params=[provider_id, request_id, worker_id.unwrap_or(0L)],
  )
  .map(row => {
    id: row.get_name("id"),
    token_hash: row.get_name("token_hash"),
  })
}

///|
pub async fn historical_environment(
  tx : @database.DbTransaction,
  id : Int64,
) -> Bool {
  tx.query_opt(
    "SELECT 1 FROM pipeline_provider_environment WHERE id=? AND current_environment_id IS NOT NULL",
    params=[id],
  )
  is Some(_)
}

///|
pub async fn unused_credentials(
  tx : @database.DbTransaction,
  hash : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_provider WHERE token_hash = ? OR registration_hash = ?",
    params=[hash, hash],
  )
  is None &&
  tx.query_opt("SELECT id FROM pipeline_job_attempt WHERE token_hash = ?", params=[
    hash,
  ])
  is None &&
  tx.query_opt("SELECT id FROM pipeline_worker WHERE token_hash=?", params=[
    hash,
  ])
  is None
}

///|
pub async fn busy_worker(
  tx : @database.DbTransaction,
  provider_id : Int64,
  worker_id : Int64?,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_job_attempt WHERE provider_id = ? AND COALESCE(worker_id,0) = ? AND status <> 'completed' LIMIT 1",
    params=[provider_id, worker_id.unwrap_or(0L)],
  )
  is Some(_)
}

///|
pub async fn active_attempt_count(
  tx : @database.DbTransaction,
  provider_id : Int64,
) -> Int64 {
  tx
  .query_one(
    "SELECT count(*) AS active FROM pipeline_job_attempt WHERE provider_id = ? AND status <> 'completed'",
    params=[provider_id],
  )
  .get_name("active")
}

///|
pub struct Candidate {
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
  tx
  .query_opt(
    (
      $|SELECT queued.id,queued.run_id,j.job_key,r.definition_version,r.definition_json,expanded.definition_json AS job_definition_json
      $|FROM (
      $|  \{provider_job_candidates}
      $|  AND EXISTS (
      $|    \{provider_job_route_select}
      $|    AND (candidate.environment_id IS NULL OR candidate.environment_id IN (SELECT CAST(value AS BIGINT) FROM json_each(?)))
      $|    LIMIT 1 OFFSET 0
      $|  )
      $|  AND j.id > ? ORDER BY j.id LIMIT 1
      $|) queued
      $|JOIN pipeline_job j ON j.id=queued.id
      $|JOIN pipeline_current_run r ON r.id=queued.run_id
      $|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id=j.id
    ),
    params=[
      provider_id,
      @workflow.format_version.to_int64(),
      ToJson::to_json(prepared).stringify(),
      cursor,
    ],
  )
  .map(row => {
    id: row.get_name("id"),
    run_id: row.get_name("run_id"),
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
  let selected = tx.query_one(
    "SELECT environment_json FROM pipeline_provider_job_routing WHERE provider_id=? AND job_id=? AND (environment_id IS NULL OR environment_id IN (SELECT CAST(value AS BIGINT) FROM json_each(?))) ORDER BY is_default DESC,environment_id LIMIT 1",
    params=[provider_id, job_id, ToJson::to_json(prepared).stringify()],
  )
  if (selected.get_name("environment_json") : String?) is Some(environment) {
    ignore(
      tx.execute(
        "INSERT INTO pipeline_job_environment(job_id,environment_json) VALUES(?,?) ON CONFLICT DO NOTHING",
        params=[job_id, environment],
      ),
    )
  }
}

///|
pub async fn claim_job(
  tx : @database.DbTransaction,
  job_id : @ids.JobId,
) -> Bool {
  tx.execute(
    "UPDATE pipeline_job SET status = 'leased' WHERE id = ? AND status = 'queued'",
    params=[job_id],
  ) ==
  1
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
  tx
  .query_one(
    "INSERT INTO pipeline_job_attempt (job_id, number, status, provider_id, request_id, token_hash, lease_until_ms) SELECT ?, COALESCE(MAX(number), 0) + 1, 'leased', ?, ?, ?, ? FROM pipeline_job_attempt WHERE job_id = ? RETURNING id",
    params=[job_id, provider_id, request_id, hash, until, job_id],
  )
  .get_name("id")
}

///|
pub async fn assign_worker(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  worker_id : Int64,
  single_use : Bool,
) -> Unit {
  ignore(
    tx.execute("UPDATE pipeline_job_attempt SET worker_id=? WHERE id=?", params=[
      worker_id, id,
    ]),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_worker SET state='busy',draining=CASE WHEN ? THEN 1 ELSE draining END WHERE id=?",
      params=[single_use, worker_id],
    ),
  )
}

///|
pub async fn mark_run_running(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_current_run SET status = 'running', updated_at = datetime('now') WHERE id = ?",
    params=[run_id],
  )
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
  let row = tx.query_one(
    "SELECT COALESCE(r.public_run_id,r.id) AS public_id,r.run_attempt,r.workflow_run_number,r.source_branch,r.workflow_name,r.context_json,(SELECT name_key FROM \"user\" WHERE id=r.requested_by_user_id) AS actor_name,m.number AS mr_number FROM pipeline_current_run r LEFT JOIN merge_check c ON c.id=r.merge_check_id LEFT JOIN merge_request m ON m.id=c.merge_request_id WHERE r.id = ?",
    params=[run_id],
  )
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
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET execution_id = ? WHERE id = ?",
    params=[execution_id, id],
  )
}

///|
pub async fn insert_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  ordinal : Int64,
) -> Unit {
  let _ = tx.execute(
    "INSERT INTO pipeline_step (attempt_id, step_id, ordinal) VALUES (?, ?, ?)",
    params=[id, step_id, ordinal],
  )
}

///|
pub async fn start_job(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  job_id : @ids.JobId,
  now : Int64,
  deadline : Int64,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET status = 'running', started_at_ms = ?, deadline_ms = ? WHERE id = ?",
    params=[now, deadline, id],
  )
  let _ = tx.execute(
    "UPDATE pipeline_job SET status = 'running' WHERE id = ?",
    params=[job_id],
  )
}

///|
pub async fn steps_succeeded(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Bool {
  tx.query_opt(
    "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND state NOT IN ('success', 'skipped') LIMIT 1",
    params=[id],
  )
  is None
}

///|
pub async fn record_result(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  conclusion : String,
) -> Unit {
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET result_hash = ?, reported_conclusion = ? WHERE id = ?",
    params=[hash, conclusion, id],
  )
}

///|
pub async fn has_active_runs(client : @database.DbClient) -> Bool {
  client.query_opt(
    "SELECT id FROM pipeline_current_run WHERE status IN ('queued','running') LIMIT 1",
  )
  is Some(_)
}
