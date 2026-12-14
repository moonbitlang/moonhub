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
  $|SELECT j.id, j.run_id FROM pipeline_job j JOIN pipeline_run r ON r.id = j.run_id
  $|JOIN pipeline_provider provider ON provider.id = ?
  $|JOIN repository repo ON repo.id = r.repository_id JOIN "user" u ON u.id = r.requested_by_user_id
  $|LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = repo.team_id
  $|WHERE j.status = 'queued' AND r.status IN ('queued', 'running') AND r.cancel_requested = 0 AND repo.ready = 1
  $|AND (NOT EXISTS (SELECT 1 FROM pipeline_job_deployment d WHERE d.job_id=j.id) OR EXISTS (SELECT 1 FROM pipeline_deployment_admission d WHERE d.job_id=j.id))
  $|AND (j.requires_containers=0 OR (provider.mode='asg' AND json_extract(provider.config_json,'$.execution_mode')='linux-ci'))
  $|AND r.definition_version IN (1, 2, 3, 4, 5, 6, 7, 8, ?)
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
  #|JOIN pipeline_run r ON r.id = j.run_id
  #|JOIN repository repo ON repo.id = r.repository_id JOIN team t ON t.id = repo.team_id
  #|LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id
  #|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id=j.id

///|
fn check_version(version : Int32) -> Unit raise {
  guard version == @protocol.version else {
    raise @domain.BadRequest(message="unsupported runner protocol version")
  }
}

///|
fn parse_protocol_int64(value : String, message : String) -> Int64 raise {
  guard @protocol.parse_decimal(value) is Some(value) else {
    raise @domain.BadRequest(message~)
  }
  value
}

///|
async fn attempt_row(
  tx : @database.DbTransaction,
  id : Int64,
  token : String,
) -> @database.DbRow {
  check_token(token)
  let row = tx.query_opt(
    "\{attempt_select} WHERE a.id = ? AND a.token_hash = ?",
    params=[id, @identity.hash_token(token)],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
  row
}

///|
pub async fn Coordinator::authenticate_attempt(
  self : Coordinator,
  id : Int64,
  token : String,
) -> Unit {
  check_token(token)
  self.pool.with_client(client => {
    guard client.query_opt(
        "SELECT id FROM pipeline_job_attempt WHERE id = ? AND token_hash = ?",
        params=[id, @identity.hash_token(token)],
      )
      is Some(_) else {
      raise @domain.Unauthorized(message="invalid runner credentials")
    }
  })
}

///|
fn attempt_job(row : @database.DbRow) -> @workflow.Job raise {
  guard [1L, 2L, 3L, 4L, 5L, 6L, 7L, 8L, @workflow.format_version.to_int64()].contains(
    row.get_name("definition_version"),
  ) else {
    raise InvalidRecord
  }
  if (row.get_name("job_definition_json") : String?) is Some(text) {
    return @json.from_json(@json.parse(text))
  }
  let text : String = row.get_name("definition_json")
  let definition : @workflow.Workflow = @json.from_json(@json.parse(text))
  let key : String = row.get_name("job_key")
  guard definition.jobs.iter().find_first(job => job.id == key) is Some(job) else {
    raise InvalidRecord
  }
  job
}

///|
async fn attempt_authorized(
  tx : @database.DbReadSnapshot,
  row : @database.DbRow,
) -> Bool {
  guard deployment_authorized(tx, row.get_name("job_id")) else { return false }
  if tx.query_opt(
      "SELECT j.id FROM pipeline_job j WHERE j.id=? AND j.requires_containers=1 AND NOT EXISTS (SELECT 1 FROM pipeline_provider p WHERE p.id=? AND p.mode='asg' AND json_extract(p.config_json,'$.execution_mode')='linux-ci')",
      params=[
        (row.get_name("job_id") : Int64),
        (row.get_name("provider_id") : Int64?).unwrap_or(0L),
      ],
    )
    is Some(_) {
    return false
  }
  let actor_id : Int64 = row.get_name("requested_by_user_id")
  let repository_id : Int64 = row.get_name("repository_id")
  let provider_id : Int64? = row.get_name("provider_id")
  guard provider_id is Some(provider_id) else { return false }
  let run_id : Int64 = row.get_name("run_id")
  if tx.query_opt(
      "SELECT 1 FROM pipeline_provider_job_group WHERE job_id=? AND provider_id=?",
      params=[(row.get_name("job_id") : Int64), provider_id],
    )
    is None {
    return false
  }
  guard tx.query_opt(
      "SELECT r.id FROM pipeline_run r WHERE r.id = ? AND \{merge_check_execution_allowed}",
      params=[run_id],
    )
    is Some(_) else {
    return false
  }
  tx.query_opt(
    "SELECT p.id FROM pipeline_provider p JOIN repository repo ON repo.id = ? JOIN \"user\" u ON u.id = ? LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = repo.team_id WHERE p.id = ? AND (p.repository_scope = 'all' OR EXISTS (SELECT 1 FROM pipeline_provider_repository g WHERE g.provider_id = p.id AND g.repository_id = repo.id)) AND p.revoked = 0 AND repo.ready = 1 AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin'))",
    params=[repository_id, actor_id, provider_id],
  )
  is Some(_)
}

///|
async fn load_live_attempt(
  tx : @database.DbTransaction,
  id : Int64,
  token : String,
  now : Int64,
) -> @database.DbRow {
  let row = attempt_row(tx, id, token)
  let status : String = row.get_name("status")
  let lease : Int64? = row.get_name("lease_until_ms")
  let deadline : Int64? = row.get_name("deadline_ms")
  let cancel_at : Int64? = row.get_name("cancel_at_ms")
  guard status != "completed" &&
    lease is Some(lease) &&
    lease > now &&
    !(deadline is Some(value) && value <= now) &&
    !(cancel_at is Some(value) && value + @protocol.cancel_grace_ms <= now) else {
    raise Conflict("attempt is completed or its lease expired")
  }
  let cancelled : Bool = row.get_name("cancel_requested")
  if cancelled || !attempt_authorized(tx.reader(), row) {
    let _ = tx.execute(
      "UPDATE pipeline_job_attempt SET cancel_at_ms = COALESCE(cancel_at_ms, ?) WHERE id = ?",
      params=[now, id],
    )
  }
  attempt_row(tx, id, token)
}

///|
fn lease_state(
  row : @database.DbRow,
  now : Int64,
) -> @protocol.LeaseState raise {
  {
    version: @protocol.version,
    execution_id: (row.get_name("execution_id") : String?).unwrap_or(""),
    attempt_id: (row.get_name("id") : Int64).to_string(),
    state: row.get_name("status"),
    lease_until_ms: (row.get_name("lease_until_ms") : Int64?)
    .unwrap_or(0L)
    .to_string(),
    server_time_ms: now.to_string(),
    deadline_ms: (row.get_name("deadline_ms") : Int64?)
    .unwrap_or(0L)
    .to_string(),
    cancel_requested: (row.get_name("cancel_at_ms") : Int64?) is Some(_),
    log_sequence: (row.get_name("log_sequence") : Int64).to_string(),
    conclusion: (row.get_name("conclusion") : String?).unwrap_or(""),
  }
}

///|
async fn renew_lease(
  tx : @database.DbTransaction,
  row : @database.DbRow,
  now : Int64,
) -> Unit {
  let mut until = now + @protocol.lease_ms
  if (row.get_name("deadline_ms") : Int64?) is Some(deadline) &&
    deadline < until {
    until = deadline
  }
  if (row.get_name("cancel_at_ms") : Int64?) is Some(cancel_at) &&
    cancel_at + @protocol.cancel_grace_ms < until {
    until = cancel_at + @protocol.cancel_grace_ms
  }
  let id : Int64 = row.get_name("id")
  ignore(
    tx.execute("UPDATE pipeline_provider SET last_seen_ms = ? WHERE id = ?", params=[
      now,
      (row.get_name("provider_id") : Int64),
    ]),
  )
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET lease_until_ms = ? WHERE id = ?",
    params=[until, id],
  )
}

///|
async fn finalize_run(
  tx : @database.DbTransaction,
  run_id : Int64,
  now : Int64,
) -> Unit {
  guard tx.query_opt(
      "SELECT id FROM pipeline_job WHERE run_id = ? AND status <> 'completed' LIMIT 1",
      params=[run_id],
    )
    is None else {
    return
  }
  let row = tx.query_one(
    "SELECT cancel_requested FROM pipeline_run WHERE id = ?",
    params=[run_id],
  )
  let cancelled : Bool = row.get_name("cancel_requested")
  let conclusions : Array[String] = tx
    .query_all("SELECT conclusion FROM pipeline_job WHERE run_id = ?", params=[
      run_id,
    ])
    .map(row => row.get_name("conclusion"))
  let conclusion = if conclusions.contains("lost") {
    "lost"
  } else if cancelled {
    "cancelled"
  } else if conclusions.contains("timed_out") {
    "timed_out"
  } else if conclusions.contains("failure") {
    "failure"
  } else if conclusions.contains("cancelled") {
    "cancelled"
  } else {
    "success"
  }
  let _ = tx.execute(
    "UPDATE pipeline_run SET status = 'completed', conclusion = ?, finished_at_ms = ?, updated_at = datetime('now') WHERE id = ? AND status <> 'completed'",
    params=[conclusion, now, run_id],
  )
}

///|
async fn finish_attempt(
  tx : @database.DbTransaction,
  row : @database.DbRow,
  conclusion : String,
  now : Int64,
) -> Unit {
  let id : Int64 = row.get_name("id")
  let job_id : Int64 = row.get_name("job_id")
  let run_id : Int64 = row.get_name("run_id")
  capture_call_masks(tx, run_id, id)
  flush_log_tails(tx, id)
  let _ = tx.execute(
    "UPDATE pipeline_step SET state = ?, exit_code = -1, finished_at_ms = COALESCE(finished_at_ms, ?) WHERE attempt_id = ? AND state = 'running'",
    params=[if conclusion == "success" { "lost" } else { conclusion }, now, id],
  )
  let _ = tx.execute(
    "UPDATE pipeline_step SET state = 'skipped', finished_at_ms = COALESCE(finished_at_ms, ?) WHERE attempt_id = ? AND state = 'pending'",
    params=[now, id],
  )
  let _ = tx.execute(
    "UPDATE pipeline_job_attempt SET status = 'completed', conclusion = ?, finished_at = datetime('now'), finished_at_ms = ? WHERE id = ? AND status <> 'completed'",
    params=[conclusion, now, id],
  )
  let allowed : Bool = tx
    .query_one("SELECT allow_failure FROM pipeline_job WHERE id=?", params=[
      job_id,
    ])
    .get_name("allow_failure")
  let effective = if allowed && conclusion == "failure" {
    "success"
  } else {
    conclusion
  }
  ignore(
    tx.execute(
      "UPDATE pipeline_job SET status='completed',conclusion=?,actual_conclusion=? WHERE id=? AND status<>'completed'",
      params=[effective, conclusion, job_id],
    ),
  )
  cancel_matrix_siblings(tx, job_id, effective, now)
  advance_concurrency(tx)
  advance_run_jobs(tx, run_id, now)
  finalize_run(tx, run_id, now)
}

///|
let expired_attempt_condition : String = "a.status <> 'completed' AND (a.lease_until_ms IS NULL OR a.lease_until_ms <= ? OR a.deadline_ms <= ? OR a.cancel_at_ms + ? <= ?)"

///|
pub async fn Coordinator::expire_attempts(self : Coordinator) -> Int32 {
  self.pool.with_client(client => {
    let now = (self.clock)()
    // Most lease polls have nothing to expire. Check without taking the write
    // lock, then recheck in the transaction before changing any attempt.
    guard client.query_opt(
        "SELECT a.id FROM pipeline_job_attempt a WHERE \{expired_attempt_condition} LIMIT 1",
        params=[now, now, @protocol.cancel_grace_ms, now],
      )
      is Some(_) else {
      return 0
    }
    client.with_transaction(
      tx => {
        let now = (self.clock)()
        let rows = tx.query_all(
          "SELECT a.*, j.run_id FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id = a.job_id WHERE \{expired_attempt_condition} ORDER BY a.lease_until_ms, a.id LIMIT 100",
          params=[now, now, @protocol.cancel_grace_ms, now],
        )
        for row in rows {
          let deadline : Int64? = row.get_name("deadline_ms")
          let cancel_at : Int64? = row.get_name("cancel_at_ms")
          let lease : Int64 = (row.get_name("lease_until_ms") : Int64?).unwrap_or(
            0L,
          )
          let timed_out = deadline is Some(deadline) &&
            deadline <= now &&
            deadline <= lease &&
            cancel_at is None
          finish_attempt(
            tx,
            row,
            if timed_out {
              "timed_out"
            } else {
              "lost"
            },
            now,
          )
        }
        rows.length()
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::claim(
  self : Coordinator,
  token : String,
  request : @protocol.ClaimRequest,
) -> @protocol.Assignment? {
  check_version(request.version)
  check_token(request.attempt_token)
  let prepared = request.environments.unwrap_or([])
  guard prepared.length() <= 9 &&
    prepared.all(id => @protocol.parse_decimal(id) is Some(value) && value > 0L) else {
    raise @domain.BadRequest(message="Invalid prepared environments.")
  }
  guard request.request_id.length() == 32 &&
    request.request_id
    .iter()
    .all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise @domain.BadRequest(
      message="request_id must be 32 lowercase hexadecimal characters",
    )
  }
  check_token(token)
  ignore(self.expire_attempts())
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let now = (self.clock)()
        let worker = tx.query_opt(
          "SELECT id FROM pipeline_worker WHERE token_hash=?",
          params=[@identity.hash_token(token)],
        )
        let worker_id : Int64? = worker.map(row => row.get_name("id"))
        let provider = if worker_id is Some(_) {
          let w = authenticate_worker(tx, token)
          tx.query_one("SELECT * FROM pipeline_provider WHERE id=?", params=[
            (w.get_name("provider_id") : Int64),
          ])
        } else {
          let p = authenticate_provider(tx.reader(), token)
          guard (p.get_name("mode") : String).is_empty() else {
            raise @domain.Forbidden(
              message="Managed controllers cannot claim tasks.",
            )
          }
          p
        }
        let provider_id : Int64 = provider.get_name("id")
        let execution_os = disposable_provider_os(provider)
        let single_use = (provider.get_name("mode") : String) == "asg" &&
          execution_os is Some(_)
        let runner_os = request.runner_os.unwrap_or("linux")
        guard ["linux", "windows", "macos"].contains(runner_os) else {
          raise @domain.BadRequest(
            message="Unsupported runner operating system.",
          )
        }
        guard execution_os is None ||
          (single_use && execution_os == Some(runner_os)) else {
          raise @domain.Forbidden(
            message="Runner operating system does not match the disposable ASG profile.",
          )
        }
        guard tx.query_opt(
            "SELECT label FROM pipeline_provider_label WHERE provider_id=? AND label=?",
            params=[provider_id, runner_os],
          )
          is Some(_) else {
          raise @domain.Forbidden(
            message="Runner operating system does not match provider labels.",
          )
        }
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET last_seen_ms = ? WHERE id = ?",
            params=[now, provider_id],
          ),
        )
        advance_all_runs(tx, now)
        let hash = @identity.hash_token(request.attempt_token)
        let previous = tx.query_opt(
          "SELECT id, token_hash FROM pipeline_job_attempt WHERE provider_id = ? AND request_id = ? AND COALESCE(worker_id,0) = ?",
          params=[provider_id, request.request_id, worker_id.unwrap_or(0L)],
        )
        let row = if previous is Some(previous) {
          guard (previous.get_name("token_hash") : String) == hash else {
            raise Conflict(
              "claim request was reused with different credentials",
            )
          }
          let id : Int64 = previous.get_name("id")
          let row = load_live_attempt(tx, id, request.attempt_token, now)
          guard (row.get_name("cancel_at_ms") : Int64?) is None else {
            raise Conflict("claim has been cancelled")
          }
          row
        } else {
          if worker_id is Some(_) {
            let w = authenticate_worker(tx, token)
            if (w.get_name("environment_protocol") : Int64) >= 2L {
              let acknowledged : Array[String] = @json.from_json(
                @json.parse((w.get_name("prepared_environments_json") : String)),
              )
              guard prepared.all(id => acknowledged.contains(id)) else {
                raise Conflict(
                  "Claim environments have not been prepared and acknowledged.",
                )
              }
            } else {
              let mut includes_history = false
              if prepared.length() <= 8 {
                for id in prepared {
                  if tx.query_opt(
                      "SELECT 1 FROM pipeline_provider_environment WHERE id=? AND current_environment_id IS NOT NULL",
                      params=[
                        parse_protocol_int64(
                          id, "Invalid environment identity.",
                        ),
                      ],
                    )
                    is Some(_) {
                    includes_history = true
                    break
                  }
                }
              }
              if prepared.length() > 8 || includes_history {
                raise @domain.BadRequest(
                  message="Version 1 supports at most eight environments.",
                )
              }
            }
            guard !(w.get_name("draining") : Bool) &&
              (
                !single_use ||
                (w.get_name("isolation_revision") : Int64) ==
                (w.get_name("config_revision") : Int64)
              ) &&
              (w.get_name("state") : String) == "ready" &&
              (w.get_name("applied_revision") : Int64) ==
              (w.get_name("config_revision") : Int64) &&
              (provider.get_name("applied_revision") : Int64) ==
              (provider.get_name("config_revision") : Int64) else {
              return None
            }
          }
          guard tx.query_opt(
              "SELECT id FROM pipeline_provider WHERE token_hash = ? OR registration_hash = ?",
              params=[hash, hash],
            )
            is None &&
            tx.query_opt(
              "SELECT id FROM pipeline_job_attempt WHERE token_hash = ?",
              params=[hash],
            )
            is None &&
            tx.query_opt("SELECT id FROM pipeline_worker WHERE token_hash=?", params=[
              hash,
            ])
            is None else {
            raise Conflict(
              "attempt credentials must be unique and distinct from provider and worker credentials",
            )
          }
          if (provider.get_name("paused") : Bool) ||
            tx.query_opt(
              "SELECT id FROM pipeline_job_attempt WHERE provider_id = ? AND COALESCE(worker_id,0) = ? AND status <> 'completed' LIMIT 1",
              params=[provider_id, worker_id.unwrap_or(0L)],
            )
            is Some(_) {
            return None
          }
          // Workers prepared at the prior limit can outlive a scale-down.
          // Check active attempts in the same transaction that leases the job.
          if single_use &&
            @json.parse((provider.get_name("config_json") : String))
            is { "max_workers": String(value), .. } &&
            @protocol.parse_decimal(value) is Some(limit) &&
            limit > 0L {
            let active : Int64 = tx
              .query_one(
                "SELECT count(*) AS active FROM pipeline_job_attempt WHERE provider_id = ? AND status <> 'completed'",
                params=[provider_id],
              )
              .get_name("active")
            guard active < limit else { return None }
          }
          let job = tx.query_opt(
            (
              $|\{provider_job_candidates}
              $|AND EXISTS (
              $|  \{provider_job_route_select}
              $|  AND (candidate.environment_id IS NULL OR candidate.environment_id IN (SELECT CAST(value AS BIGINT) FROM json_each(?)))
              $|  LIMIT 1 OFFSET 0
              $|)
              $|ORDER BY j.id LIMIT 1
            ),
            params=[
              provider_id,
              @workflow.format_version.to_int64(),
              ToJson::to_json(prepared).stringify(),
            ],
          )
          guard job is Some(job) else { return None }
          let job_id : Int64 = job.get_name("id")
          let run_id : Int64 = job.get_name("run_id")
          let selected = tx.query_one(
            "SELECT environment_json FROM pipeline_provider_job_routing WHERE provider_id=? AND job_id=? AND (environment_id IS NULL OR environment_id IN (SELECT CAST(value AS BIGINT) FROM json_each(?))) ORDER BY is_default DESC,environment_id LIMIT 1",
            params=[provider_id, job_id, ToJson::to_json(prepared).stringify()],
          )
          if (selected.get_name("environment_json") : String?)
            is Some(environment) {
            ignore(
              tx.execute(
                "INSERT INTO pipeline_job_environment(job_id,environment_json) VALUES(?,?) ON CONFLICT DO NOTHING",
                params=[job_id, environment],
              ),
            )
          }
          guard tx.execute(
              "UPDATE pipeline_job SET status = 'leased' WHERE id = ? AND status = 'queued'",
              params=[job_id],
            ) ==
            1 else {
            raise Conflict("job was already claimed")
          }
          let id : Int64 = tx
            .query_one(
              "INSERT INTO pipeline_job_attempt (job_id, number, status, provider_id, request_id, token_hash, lease_until_ms) SELECT ?, COALESCE(MAX(number), 0) + 1, 'leased', ?, ?, ?, ? FROM pipeline_job_attempt WHERE job_id = ? RETURNING id",
              params=[
                job_id,
                provider_id,
                request.request_id,
                hash,
                now + @protocol.lease_ms,
                job_id,
              ],
            )
            .get_name("id")
          if worker_id is Some(worker_id) {
            ignore(
              tx.execute(
                "UPDATE pipeline_job_attempt SET worker_id=? WHERE id=?",
                params=[worker_id, id],
              ),
            )
            ignore(
              tx.execute(
                "UPDATE pipeline_worker SET state='busy',draining=CASE WHEN ? THEN 1 ELSE draining END WHERE id=?",
                params=[single_use, worker_id],
              ),
            )
          }
          let _ = tx.execute(
            "UPDATE pipeline_run SET status = 'running', updated_at = datetime('now') WHERE id = ?",
            params=[run_id],
          )
          attempt_row(tx, id, request.attempt_token)
        }
        let owner : String = row.get_name("owner_name")
        let name : String = row.get_name("repo_name")
        let job = attempt_job(row)
        let reports = job.reports &&
          (row.get_name("definition_version") : Int64) >= 9L
        let captured = tx.query_one(
          "SELECT COALESCE(r.public_run_id,r.id) AS public_id,r.run_attempt,r.workflow_run_number,r.source_branch,r.workflow_name,r.context_json,(SELECT name_key FROM \"user\" WHERE id=r.requested_by_user_id) AS actor_name,m.number AS mr_number FROM pipeline_run r LEFT JOIN merge_check c ON c.id=r.merge_check_id LEFT JOIN merge_request m ON m.id=c.merge_request_id WHERE r.id = ?",
          params=[(row.get_name("run_id") : Int64)],
        )
        let saved : @workflow.RunContext? = (
          captured.get_name("context_json") : String?).map(text => {
          @json.from_json(@json.parse(text))
        })
        let context : Map[String, String] = {
          "ref": run_event_ref(
            saved,
            captured.get_name("source_branch"),
            mr_number=captured.get_name("mr_number"),
          ),
          "workflow": captured.get_name("workflow_name"),
        }
        if (captured.get_name("workflow_run_number") : Int64?) is Some(value) {
          context["run_number"] = value.to_string()
        }
        if (row.get_name("definition_version") : Int64) >= 7L {
          context["actor"] = captured.get_name("actor_name")
        }
        if saved is Some({ event_name: "merge_group", .. }) {
          context["dispatch_context"] = "true"
        }
        let run_attempt : Int64 = captured.get_name("run_attempt")
        if run_attempt > 1L ||
          job.containers is Some(_) ||
          job.source_access ||
          reports {
          context["run_id"] = (captured.get_name("public_id") : Int64).to_string()
          context["run_attempt"] = run_attempt.to_string()
          context["dispatch_context"] = if (
              row.get_name("definition_version") : Int64) >=
            5L {
            "true"
          } else {
            "false"
          }
          context["variables_context"] = if (
              row.get_name("definition_version") : Int64) >=
            6L {
            "true"
          } else {
            "false"
          }
        }
        if reports {
          context["dependency_access"] = job.source_access.to_string()
        }
        if job.containers is Some(plan) {
          context["container_plan"] = ToJson::to_json(plan).stringify()
        }
        let mut variables : Map[String, String] = Map([])
        let mut dispatch_inputs : Map[String, Json] = Map([])
        let mut event : Map[String, Json] = Map([])
        if saved is Some(saved) {
          context["event_name"] = saved.event_name
          context["head_ref"] = saved.head_ref
          context["base_ref"] = saved.base_ref
          if (row.get_name("definition_version") : Int64) >= 6L {
            variables = deployment_variables(
              tx,
              row.get_name("job_id"),
              saved.variables,
            )
          }
          if saved.event_name == "merge_group" ||
            (row.get_name("definition_version") : Int64) >= 5L {
            dispatch_inputs = job.call_inputs.unwrap_or(saved.inputs)
            event = run_event_context(saved, event_ref=context["ref"])
          }
        }
        let api_permissions = if (row.get_name("definition_version") : Int64) >=
          8L {
          job.api_permissions
        } else {
          0
        }
        let environment : @environment.Definition? = (
          row.get_name("environment_json") : String?).map(text => {
          @json.from_json(@json.parse(text))
        })
        Some({
          environment,
          version: if reports {
            @protocol.report_assignment_version
          } else if job.api_permissions.land(24) != 0 {
            @protocol.job_api_assignment_version
          } else if job.source_access {
            @protocol.source_assignment_version
          } else if job.containers is Some(_) {
            @protocol.container_assignment_version
          } else if run_attempt > 1L {
            @protocol.run_attempt_assignment_version
          } else if job.compatibility_runtime {
            @protocol.compatibility_assignment_version
          } else if environment is Some(_) {
            @protocol.profile_assignment_version
          } else if api_permissions != 0 {
            @protocol.release_assignment_version
          } else if job.runs_on.contains("windows-2025") {
            @protocol.environment_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 7L &&
            job.id_token_write {
            @protocol.oidc_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 6L {
            @protocol.variable_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 5L {
            @protocol.dispatch_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 4L {
            @protocol.dataflow_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 3L {
            @protocol.scheduling_assignment_version
          } else if (row.get_name("definition_version") : Int64) >= 2L {
            @protocol.remote_assignment_version
          } else if job.steps.any(step => !step.secret_env.is_empty()) {
            @protocol.secret_assignment_version
          } else if job.steps.any(step => {
              step.uses == Some("moonhub/setup-moonbit@v1")
            }) {
            @protocol.toolchain_assignment_version
          } else if job.steps.any(step => step.uses is Some(_)) {
            @protocol.action_assignment_version
          } else {
            @protocol.version
          },
          attempt_id: (row.get_name("id") : Int64).to_string(),
          run_id: (row.get_name("run_id") : Int64).to_string(),
          job_id: (row.get_name("job_id") : Int64).to_string(),
          repository: "\{owner}/\{name}",
          commit_sha: row.get_name("commit_sha"),
          lease_until_ms: (row.get_name("lease_until_ms") : Int64).to_string(),
          server_time_ms: now.to_string(),
          state: row.get_name("status"),
          job: {
            variables,
            dispatch_inputs,
            event,
            outputs: if (row.get_name("definition_version") : Int64) >= 4L {
              job.outputs
            } else {
              Map([])
            },
            needs: if (row.get_name("definition_version") : Int64) >= 4L {
              job_needs_context(tx, (row.get_name("run_id") : Int64), job)
            } else {
              Map([])
            },
            context,
            contents_read: job.contents_read,
            api_permissions,
            id_token_write: (row.get_name("definition_version") : Int64) >= 7L &&
            job.id_token_write,
            matrix: job.matrix,
            strategy: job.strategy,
            id: if job.matrix_group.is_empty() {
              job.id
              .strip_prefix(job.context_prefix)
              .unwrap_or(job.id)
              .to_owned()
            } else {
              job.matrix_group
              .strip_prefix(job.context_prefix)
              .unwrap_or(job.matrix_group)
              .to_owned()
            },
            name: job.name,
            runs_on: runner_group_labels(tx, job, provider_id),
            timeout_minutes: job.timeout_minutes,
            steps: job.steps.map(step => {
              id: step.id,
              name: step.name,
              run: step.run,
              uses: step.uses.unwrap_or(""),
              moonbit_version: step.moonbit_version.unwrap_or(""),
              remote: step.remote,
              inputs: step.inputs,
              templates: step.templates,
              shell: step.shell.unwrap_or(""),
              working_directory: step.working_directory,
              env: step.env,
              env_overrides: step.env_overrides,
              secret_env: step.secret_env,
              timeout_minutes: step.timeout_minutes.unwrap_or(0),
            }),
          },
        })
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::start(
  self : Coordinator,
  id : Int64,
  token : String,
  version : Int32,
  execution_id~ : String = "",
) -> @protocol.LeaseState {
  check_version(version)
  guard execution_id.is_empty() ||
    (
      execution_id.length() == 32 &&
      execution_id
      .iter()
      .all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f'))
    ) else {
    raise @domain.BadRequest(message="invalid execution id")
  }
  self.authenticate_attempt(id, token)
  ignore(self.expire_attempts())
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let now = (self.clock)()
        let row = load_live_attempt(tx, id, token, now)
        let bound : String? = row.get_name("execution_id")
        if (row.get_name("status") : String) == "running" || bound is Some(_) {
          guard bound.unwrap_or("") == execution_id else {
            raise Conflict("attempt belongs to a different execution instance")
          }
        } else if !execution_id.is_empty() {
          let _ = tx.execute(
            "UPDATE pipeline_job_attempt SET execution_id = ? WHERE id = ?",
            params=[execution_id, id],
          )
          for ordinal, step in attempt_job(row).steps {
            let _ = tx.execute(
              "INSERT INTO pipeline_step (attempt_id, step_id, ordinal) VALUES (?, ?, ?)",
              params=[id, step.id, ordinal.to_int64()],
            )
          }
        }
        if (row.get_name("status") : String) == "leased" &&
          (row.get_name("cancel_at_ms") : Int64?) is None {
          let job = attempt_job(row)
          let job_id : Int64 = row.get_name("job_id")
          let _ = tx.execute(
            "UPDATE pipeline_job_attempt SET status = 'running', started_at_ms = ?, deadline_ms = ? WHERE id = ?",
            params=[now, now + job.timeout_minutes.to_int64() * 60000L, id],
          )
          let _ = tx.execute(
            "UPDATE pipeline_job SET status = 'running' WHERE id = ?",
            params=[job_id],
          )
        }
        renew_lease(tx, attempt_row(tx, id, token), now)
        lease_state(attempt_row(tx, id, token), now)
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::heartbeat(
  self : Coordinator,
  id : Int64,
  token : String,
  version : Int32,
) -> @protocol.LeaseState {
  check_version(version)
  self.authenticate_attempt(id, token)
  ignore(self.expire_attempts())
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let now = (self.clock)()
        let row = load_live_attempt(tx, id, token, now)
        // A provider cannot indefinitely reserve work without starting its runner.
        if (row.get_name("status") : String) == "running" ||
          (row.get_name("cancel_at_ms") : Int64?) is Some(_) {
          renew_lease(tx, row, now)
        }
        lease_state(attempt_row(tx, id, token), now)
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::complete(
  self : Coordinator,
  id : Int64,
  token : String,
  request : @protocol.CompleteRequest,
) -> @protocol.LeaseState {
  check_version(request.version)
  let last_log_sequence = parse_protocol_int64(
    request.last_log_sequence,
    "invalid last log sequence",
  )
  guard ["success", "failure", "cancelled", "timed_out"].contains(
    request.conclusion,
  ) else {
    raise @domain.BadRequest(message="invalid attempt conclusion")
  }
  self.authenticate_attempt(id, token)
  ignore(self.expire_attempts())
  let payload = if request.outputs.is_empty() {
    (
      {
        "version": request.version,
        "conclusion": request.conclusion,
        "last_log_sequence": request.last_log_sequence,
      } : Json)
  } else {
    // JSON object order is not part of a completion's meaning. Canonicalize
    // output entries so a transport can reorder keys during an exact replay.
    let outputs = request.outputs.to_array()
    outputs.sort_by((a, b) => a.0.compare(b.0))
    (
      {
        "version": request.version,
        "conclusion": request.conclusion,
        "last_log_sequence": request.last_log_sequence,
        "outputs": ToJson::to_json(outputs),
      } : Json)
  }
  let hash = @identity.hash_token(payload.stringify())
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = attempt_row(tx, id, token)
        if (row.get_name("status") : String) == "completed" {
          guard (row.get_name("result_hash") : String?) == Some(hash) else {
            raise Conflict("attempt already completed with a different result")
          }
          return lease_state(row, (self.clock)())
        }
        let row = load_live_attempt(tx, id, token, (self.clock)())
        guard (row.get_name("log_sequence") : Int64) == last_log_sequence else {
          raise Conflict("completion does not match acknowledged log sequence")
        }
        guard (row.get_name("status") : String) == "running" ||
          request.conclusion == "failure" ||
          request.conclusion == "cancelled" else {
          raise Conflict("attempt has not started")
        }
        if request.conclusion == "success" &&
          (row.get_name("execution_id") : String?) is Some(_) {
          guard tx.query_opt(
              if (row.get_name("definition_version") : Int64) >= 2L {
                "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND state NOT IN ('success', 'skipped') LIMIT 1"
              } else {
                "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND state <> 'success' LIMIT 1"
              },
              params=[id],
            )
            is None else {
            raise Conflict("not all steps succeeded")
          }
        }
        let _ = tx.execute(
          "UPDATE pipeline_job_attempt SET result_hash = ?, reported_conclusion = ? WHERE id = ?",
          params=[hash, request.conclusion, id],
        )
        let conclusion = if (row.get_name("cancel_at_ms") : Int64?) is Some(_) {
          "cancelled"
        } else {
          request.conclusion
        }
        publish_job_outputs(tx, row, request.outputs, conclusion)
        finish_attempt(tx, row, conclusion, (self.clock)())
        lease_state(attempt_row(tx, id, token), (self.clock)())
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::cancel_run(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : Int64,
) -> Unit {
  ignore(require_run_author(self.pool, actor, repo))
  let run = get_run(self.pool, actor, repo, number)
  let now = (self.clock)()
  self.pool.with_client(client => {
    client.with_transaction(
      tx => cancel_run_in_transaction(tx, run.id, now=Some(now)),
      immediate=true,
    )
  })
}

///|
pub fn Coordinator::start_lease_worker(
  self : Coordinator,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      ignore(self.expire_attempts()) catch {
        _ => println("pipeline lease reconciliation failed")
      }
      @async.sleep(2000)
    }
  })
}
