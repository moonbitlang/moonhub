///|
pub async fn add_team_member(
  pool : @database.Database,
  team_id : Int64,
  user_id : Int64,
  role : String,
) -> Unit {
  ignore(
    pool.execute(
      "INSERT INTO team_member (team_id, user_id, role) VALUES ($1, $2, $3)",
      params=[team_id, user_id, role],
    ),
  )
}

///|
pub async fn rolled_back_team_member_insert(
  pool : @database.Database,
  team_id : Int64,
  user_id : Int64,
) -> Unit {
  try {
    let _ : Int32 = pool.with_transaction(tx => {
      ignore(
        tx.execute(
          "INSERT INTO team_member (team_id, user_id, role) VALUES ($1, $2, 'member')",
          params=[team_id, user_id],
        ),
      )
      if true {
        raise Failure::Failure("rollback-test")
      }
      0
    })
  } catch {
    Failure(_) => ()
    err => raise err
  }
}

///|
pub async fn team_webhook_event_count(
  pool : @database.Database,
  team_id : Int64,
) -> Int64 {
  pool
  .query_one(
    "SELECT COUNT(*) AS c FROM team_webhook_event WHERE team_id = $1",
    params=[team_id],
  )
  .get_name("c")
}

///|
pub async fn insert_pipeline_environment(
  pool : @database.Database,
  repository_id : Int64,
  name : String,
) -> Int64 {
  pool
  .query_one(
    "INSERT INTO repository_deployment_environment (repository_id, name, reviewers_json) VALUES ($1, $2, '[]') RETURNING id",
    params=[repository_id, name],
  )
  .get_name("id")
}

///|
pub async fn ensure_run_deployment_and_check_run(
  pool : @database.Database,
  repository_id : Int64,
  run_id : Int64,
  actor_id : Int64,
  sha : String,
  env_id : Int64,
  url : String,
) -> Unit {
  let job_id : Int64 = pool
    .query_one("SELECT id FROM pipeline_job WHERE run_id = $1 LIMIT 1", params=[
      run_id,
    ])
    .get_name("id")
  let dep_count : Int64 = pool
    .query_one(
      "SELECT COUNT(*) AS c FROM pipeline_job_deployment WHERE job_id = $1",
      params=[job_id],
    )
    .get_name("c")
  if dep_count == 0L {
    ignore(
      pool.execute(
        "INSERT INTO pipeline_job_deployment (job_id, environment_id, name, url, policy_version, state, variables_json) VALUES ($1, $2, 'preview', $3, 1, 'approved', '{}')",
        params=[job_id, env_id, url],
      ),
    )
  }
  let attempt_id : Int64 = match
    pool.query_opt(
      "SELECT id FROM pipeline_job_attempt WHERE job_id = $1 LIMIT 1",
      params=[job_id],
    ) {
    Some(row) => row.get_name("id")
    None =>
      pool
      .query_one(
        "INSERT INTO pipeline_job_attempt (job_id, number, status, created_at) VALUES ($1, 1, 'running', '2026-01-01 00:00:00') RETURNING id",
        params=[job_id],
      )
      .get_name("id")
  }
  ignore(
    pool.execute(
      "INSERT INTO pipeline_check_run (repository_id, run_id, attempt_id, writer_id, head_sha, name, status, conclusion, output_json, created_at, updated_at) VALUES ($1, $2, $3, $4, $5, 'ci/lint', 'completed', 'success', '{}', '2026-01-01 00:00:00', '2026-01-01 00:00:00')",
      params=[repository_id, run_id, attempt_id, actor_id, sha],
    ),
  )
}

///|
pub async fn seed_mr_deployment_check(
  pool : @database.Database,
  repository_id : Int64,
  actor_id : Int64,
  mr_id : Int64,
  candidate_sha : String,
  https_url : String,
  http_url : String,
) -> Unit {
  let check_id : Int64 = pool
    .query_one(
      "INSERT INTO merge_check (merge_request_id, generation, workflow_path, state, conclusion, run_number, active) SELECT id, check_generation, '.github/workflows/preview.yml', 'completed', 'success', 1, TRUE FROM merge_request WHERE id = $1 RETURNING id",
      params=[mr_id],
    )
    .get_name("id")
  ignore(
    pool.execute("UPDATE merge_check SET candidate_sha = $2 WHERE id = $1", params=[
      check_id, candidate_sha,
    ]),
  )
  let run_id : Int64 = pool
    .query_one(
      "INSERT INTO pipeline_current_run (repository_id, number, requested_by_user_id, workflow_path, workflow_name, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json, merge_check_id, status, conclusion) VALUES ($1, 1, $2, '.github/workflows/preview.yml', 'Preview', 'preview-mr', $3, 'refs/moonhub/runs/1', 10, 'on: pull_request', '{}', $4, 'completed', 'success') RETURNING id",
      params=[repository_id, actor_id, candidate_sha, check_id],
    )
    .get_name("id")
  let env_https = insert_pipeline_environment(pool, repository_id, "preview")
  let env_http = insert_pipeline_environment(pool, repository_id, "insecure")
  let job_https : Int64 = pool
    .query_one(
      "INSERT INTO pipeline_job (run_id, job_key, ordinal, status, conclusion) VALUES ($1, 'deploy-preview', 0, 'completed', 'success') RETURNING id",
      params=[run_id],
    )
    .get_name("id")
  let job_http : Int64 = pool
    .query_one(
      "INSERT INTO pipeline_job (run_id, job_key, ordinal, status, conclusion) VALUES ($1, 'deploy-bad', 1, 'completed', 'success') RETURNING id",
      params=[run_id],
    )
    .get_name("id")
  ignore(
    pool.execute(
      "INSERT INTO pipeline_job_deployment (job_id, environment_id, name, url, policy_version, state, variables_json) VALUES ($1, $2, 'preview', $3, 1, 'approved', '{}')",
      params=[job_https, env_https, https_url],
    ),
  )
  ignore(
    pool.execute(
      "INSERT INTO pipeline_job_deployment (job_id, environment_id, name, url, policy_version, state, variables_json) VALUES ($1, $2, 'insecure', $3, 1, 'approved', '{}')",
      params=[job_http, env_http, http_url],
    ),
  )
}

///|
pub async fn retry_team_delivery(
  pool : @database.Database,
  delivery_id : Int64,
) -> Int32 {
  pool.execute(
    "UPDATE team_webhook_delivery SET next_attempt_at = '2000-01-01 00:00:00' WHERE id = $1 AND status = 'pending'",
    params=[delivery_id],
  )
}

///|
pub async fn expire_team_delivery_claim(
  pool : @database.Database,
  delivery_id : Int64,
) -> Int32 {
  pool.execute(
    "UPDATE team_webhook_delivery SET next_attempt_at = '2000-01-01 00:00:00' WHERE id = $1 AND status = 'sending'",
    params=[delivery_id],
  )
}
