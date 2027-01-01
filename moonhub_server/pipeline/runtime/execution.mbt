///|
#derive(ToJson)
priv struct CompletionIdentity {
  version : Int32
  conclusion : String
  last_log_sequence : String
  outputs : Array[(String, String)]?
}

///|
/// Keep the pre-outputs hash for empty reports and canonicalize replays.
fn CompletionIdentity::new(
  request : @protocol.CompleteRequest,
) -> CompletionIdentity {
  let outputs = request.outputs.to_array()
  outputs.sort_by((a, b) => a.0.compare(b.0))
  {
    version: request.version,
    conclusion: request.conclusion,
    last_log_sequence: request.last_log_sequence,
    outputs: if outputs.is_empty() {
      None
    } else {
      Some(outputs)
    },
  }
}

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
  id : AttemptId,
  token : String,
) -> @queries.Attempt {
  check_token(token)
  guard @queries.authenticated_attempt(tx, id, @identity.hash_token(token))
    is Some(record) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
  record
}

///|
pub async fn Coordinator::authenticate_attempt(
  self : Coordinator,
  id : AttemptId,
  token : String,
) -> Unit {
  check_token(token)
  guard @queries.authenticate_attempt(
    self.pool,
    id,
    @identity.hash_token(token),
  ) else {
    raise @domain.Unauthorized(message="invalid runner credentials")
  }
}

///|
fn attempt_job(row : @queries.Attempt) -> @workflow.Job raise {
  guard row.job.decode() is Some(job) else { raise InvalidRecord }
  job
}

///|
async fn load_live_attempt(
  tx : @database.DbTransaction,
  id : AttemptId,
  token : String,
  now : Int64,
) -> @queries.Attempt {
  let row = attempt_row(tx, id, token)
  let status : String = row.status
  let lease : Int64? = row.lease_until_ms
  let deadline : Int64? = row.deadline_ms
  let cancel_at : Int64? = row.cancel_at_ms
  guard status != "completed" &&
    lease is Some(lease) &&
    lease > now &&
    !(deadline is Some(value) && value <= now) &&
    !(cancel_at is Some(value) && value + @protocol.cancel_grace_ms <= now) else {
    raise Conflict("attempt is completed or its lease expired")
  }
  let cancelled : Bool = row.cancel_requested
  if cancelled || !@queries.attempt_allowed_now(tx, id) {
    @queries.request_attempt_cancel(tx, id, now)
  }
  attempt_row(tx, id, token)
}

///|
fn lease_state(row : @queries.Attempt, now : Int64) -> @protocol.LeaseState {
  {
    version: @protocol.version,
    execution_id: row.execution_id.unwrap_or(""),
    attempt_id: row.id.to_string(),
    state: row.status,
    lease_until_ms: row.lease_until_ms.unwrap_or(0L).to_string(),
    server_time_ms: now.to_string(),
    deadline_ms: row.deadline_ms.unwrap_or(0L).to_string(),
    cancel_requested: row.cancel_at_ms is Some(_),
    log_sequence: row.log_sequence.to_string(),
    conclusion: row.conclusion.unwrap_or(""),
  }
}

///|
async fn renew_lease(
  tx : @database.DbTransaction,
  row : @queries.Attempt,
  now : Int64,
) -> Unit {
  let mut until = now + @protocol.lease_ms
  if row.deadline_ms is Some(deadline) && deadline < until {
    until = deadline
  }
  if row.cancel_at_ms is Some(cancel_at) &&
    cancel_at + @protocol.cancel_grace_ms < until {
    until = cancel_at + @protocol.cancel_grace_ms
  }
  let id : AttemptId = row.id
  guard row.provider_id is Some(provider_id) else { raise InvalidRecord }
  @queries.provider_seen(tx, provider_id, now)
  @queries.renew_attempt(tx, id, until)
}

///|
async fn finalize_run(
  tx : @database.DbTransaction,
  run_id : RunId,
  now : Int64,
) -> Unit {
  guard !@queries.unfinished_jobs(tx, run_id) else { return }
  let (cancelled, conclusions) = @queries.run_outcomes(tx, run_id)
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
  @queries.finish_run(tx, run_id, conclusion, now)
}

///|
async fn finish_attempt(
  tx : @database.DbTransaction,
  id : AttemptId,
  job_id : JobId,
  run_id : RunId,
  conclusion : String,
  now : Int64,
) -> Unit {
  capture_call_masks(tx, run_id, id)
  flush_log_tails(tx, id)
  finish_interrupted_steps(tx, id, conclusion, now)
  @queries.finish_attempt(tx, id, conclusion, now)
  let allowed : Bool = @queries.allows_failure(tx, job_id)
  let effective = if allowed && conclusion == "failure" {
    "success"
  } else {
    conclusion
  }
  @queries.complete_job(tx, job_id, effective, conclusion)
  cancel_matrix_siblings(tx, job_id, effective, now)
  advance_run_and_successors(tx, run_id, now)
}

///|
pub async fn Coordinator::expire_attempts(self : Coordinator) -> Int32 {
  let now = (self.clock)()
  // Most lease polls have nothing to expire. Check without taking the write
  // lock, then recheck in the transaction before changing any attempt.
  guard @queries.has_expired_attempt(self.pool, now, @protocol.cancel_grace_ms) else {
    return 0
  }
  self.pool.with_transaction(tx => {
    let now = (self.clock)()
    let rows = @queries.expired_attempts(tx, now, @protocol.cancel_grace_ms)
    for row in rows {
      let deadline : Int64? = row.deadline_ms
      let cancel_at : Int64? = row.cancel_at_ms
      let lease : Int64 = row.lease_until_ms.unwrap_or(0L)
      let timed_out = deadline is Some(deadline) &&
        deadline <= now &&
        deadline <= lease &&
        cancel_at is None
      record_expiry(tx, row, now, timed_out)
      finish_attempt(
        tx,
        row.id,
        row.job_id,
        row.run_id,
        if timed_out {
          "timed_out"
        } else {
          "lost"
        },
        now,
      )
    }
    rows.length()
  })
}

///|
pub async fn Coordinator::claim(
  self : Coordinator,
  token : String,
  request : @protocol.ClaimRequest,
  require_worker~ : Bool = false,
) -> @protocol.Assignment? {
  check_version(request.version)
  guard request.valid_capabilities() else {
    raise @domain.BadRequest(
      message="Unsupported assignment version or capabilities.",
    )
  }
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
  match @queries.runner_role(self.pool, @identity.hash_token(token)) {
    Some(Worker) => ()
    Some(Standalone) if !require_worker => ()
    Some(Standalone) =>
      raise @domain.Forbidden(
        message="Enroll a VM provider and claim with a worker credential.",
      )
    Some(Controller) =>
      raise @domain.Forbidden(message="Managed controllers cannot claim tasks.")
    None => raise @domain.Unauthorized(message="invalid runner credentials")
  }
  self.pool.with_transaction(tx => {
    let hash = @identity.hash_token(request.attempt_token)
    tx.lock(RunnerCredential(hash))
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let now = (self.clock)()
    let worker_id = @queries.worker_id(tx, @identity.hash_token(token))
    let provider = if worker_id is Some(_) {
      let w = authenticate_worker(tx, token)
      @queries.provider_by_id(tx, w.provider_id)
    } else {
      let p = authenticate_provider(tx.reader(), token)
      guard !require_worker && p.mode.is_empty() else {
        raise @domain.Forbidden(
          message="Managed controllers cannot claim tasks.",
        )
      }
      p
    }
    let provider_id : Int64 = provider.id
    guard ["", "asg", "tart", "vm"].contains(provider.mode) else {
      raise @domain.Forbidden(
        message="This provider mode has retired. Enroll a VM provider.",
      )
    }
    let execution_os = if provider.mode == "vm" &&
      provider.settings.execution_mode() == Some("linux-vm") {
      Some("linux")
    } else {
      provider.settings.execution_mode().bind(disposable_runner_os)
    }
    let single_use = provider.mode == "asg" && execution_os is Some(_)
    let persistent_linux_vm = provider.mode == "vm" &&
      execution_os == Some("linux")
    let runner_os = request.runner_os.unwrap_or("linux")
    guard ["linux", "windows", "macos"].contains(runner_os) else {
      raise @domain.BadRequest(message="Unsupported runner operating system.")
    }
    guard execution_os is None ||
      (execution_os == Some(runner_os) && (single_use || persistent_linux_vm)) else {
      raise @domain.Forbidden(
        message="Runner operating system does not match the provider VM profile.",
      )
    }
    guard @queries.provider_label(tx, provider_id, runner_os) else {
      raise @domain.Forbidden(
        message="Runner operating system does not match provider labels.",
      )
    }
    @queries.provider_seen(tx, provider_id, now)
    let previous = @queries.previous_claim(
      tx,
      provider_id,
      request.request_id,
      worker_id,
    )
    let row = if previous is Some(previous) {
      guard previous.token_hash == Some(hash) else {
        raise Conflict("claim request was reused with different credentials")
      }
      let id : AttemptId = previous.id
      @queries.lock_attempt(tx, id)
      let row = load_live_attempt(tx, id, request.attempt_token, (self.clock)())
      guard row.cancel_at_ms is None else {
        raise Conflict("claim has been cancelled")
      }
      row
    } else {
      if worker_id is Some(_) {
        let w = authenticate_worker(tx, token)
        if w.environment_protocol >= 2L {
          let acknowledged : Array[String] = w.prepared_environments()
          guard prepared.all(id => acknowledged.contains(id)) else {
            raise Conflict(
              "Claim environments have not been prepared and acknowledged.",
            )
          }
        } else {
          let mut includes_history = false
          if prepared.length() <= 8 {
            for id in prepared {
              if @queries.historical_environment(
                  tx,
                  parse_protocol_int64(id, "Invalid environment identity."),
                ) {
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
        guard !w.draining &&
          (!single_use || w.isolation_revision == w.config_revision) &&
          w.state == "ready" &&
          w.applied_revision == w.config_revision &&
          provider.applied_revision == provider.config_revision else {
          return None
        }
      }
      guard @queries.unused_credentials(tx, hash) else {
        raise Conflict(
          "attempt credentials must be unique and distinct from provider and worker credentials",
        )
      }
      if provider.paused || @queries.busy_worker(tx, provider_id, worker_id) {
        return None
      }
      // Workers prepared at the prior limit can outlive a scale-down.
      // Check active attempts in the same transaction that leases the job.
      if single_use &&
        provider.settings.max_workers() is Some(value) &&
        @protocol.parse_decimal(value) is Some(limit) &&
        limit > 0L {
        let active : Int64 = @queries.active_attempt_count(tx, provider_id)
        guard active < limit else { return None }
      }
      let job = for cursor = 0L {
        let candidate = @queries.next_candidate(
          tx, provider_id, prepared, cursor,
        )
        guard candidate is Some(candidate) else { return None }
        guard candidate.job.decode() is Some(job) else { raise InvalidRecord }
        if supports_job(request, job) &&
          (
            job.deployment_environment.is_empty() ||
            tx.try_lock(Schedule(candidate.repository_id), shared=true)
          ) &&
          (
            job.runner_group.is_empty() ||
            @queries.lock_claim_group(tx, job.runner_group)
          ) &&
          @queries.lock_candidate(tx, candidate.run_id, candidate.id) {
          // Use a fresh statement snapshot for matrix limits and routing.
          if @queries.next_candidate(
              tx,
              provider_id,
              prepared,
              candidate.id.0 - 1L,
            )
            is Some(fresh) &&
            fresh.id == candidate.id {
            break fresh
          }
        }
        continue candidate.id.0
      }
      let job_id : JobId = job.id
      let run_id : RunId = job.run_id
      @queries.pin_environment(tx, provider_id, job_id, prepared)
      guard @queries.claim_job(tx, job_id) else {
        raise Conflict("job was already claimed")
      }
      let id : AttemptId = @queries.insert_lease(
        tx,
        job_id,
        provider_id,
        request.request_id,
        hash,
        now + @protocol.lease_ms,
      )
      if worker_id is Some(worker_id) {
        @queries.assign_worker(tx, id, worker_id, single_use)
      }
      @queries.mark_run_running(tx, run_id)
      attempt_row(tx, id, request.attempt_token)
    }
    let owner : String = row.owner_name
    let name : String = row.repo_name
    let job = attempt_job(row)
    guard supports_job(request, job) else {
      raise Conflict("Claim capabilities no longer cover the leased job.")
    }
    let reports = job.reports
    let captured = @queries.claim_context(tx, row.run_id)
    let saved = captured.context
    let run_attempt : Int64 = captured.run_attempt
    let reference = run_event_ref(
      saved,
      captured.source_branch,
      mr_number=captured.mr_number,
    )
    let context : @protocol.ExecutionContext = {
      reference: Some(reference),
      workflow: Some(captured.workflow_name),
      run_number: captured.workflow_run_number.map(n => n.to_string()),
      actor: Some(captured.actor_name),
      dispatch_context: Some("true"),
      variables_context: Some("true"),
      run_id: Some(captured.public_id.to_string()),
      run_attempt: Some(run_attempt.to_string()),
      container_plan: job.containers,
      extensions: Map([]),
      event_name: saved.map(c => c.event_name),
      head_ref: saved.map(c => c.head_ref),
      base_ref: saved.map(c => c.base_ref),
    }
    let (variables, dispatch_inputs, event) = if saved is Some(saved) {
      (
        deployment_variables(tx, row.job_id, saved.variables),
        job.call_inputs.unwrap_or(saved.inputs),
        run_event_context(saved, event_ref=reference),
      )
    } else {
      (Map([]), Map([]), Map([]))
    }
    let untrusted_fork = @queries.is_untrusted_fork_run(tx, row.run_id)
    let effective_permissions = if untrusted_fork {
      job.permissions.untrusted_fork_read_only()
    } else {
      job.permissions
    }
    let effective_dependencies = if untrusted_fork {
      @protocol.DependencyAccess::Denied
    } else {
      job.dependency_access()
    }
    let environment = row.environment
    Some({
      environment,
      version: @protocol.assignment_version,
      attempt_id: row.id.to_string(),
      run_id: row.run_id.to_string(),
      job_id: row.job_id.to_string(),
      repository: "\{owner}/\{name}",
      commit_sha: row.commit_sha,
      lease_until_ms: row.lease_until_ms.unwrap().to_string(),
      server_time_ms: now.to_string(),
      state: row.status,
      job: {
        reports,
        variables,
        dispatch_inputs,
        event,
        outputs: job.outputs,
        needs: job_needs_context(tx, row.run_id, job),
        context,
        dependencies: effective_dependencies,
        permissions: effective_permissions,
        matrix: job.matrix,
        strategy: job.strategy,
        id: if job.matrix_group.is_empty() {
          job.id.strip_prefix(job.context_prefix).unwrap_or(job.id).to_owned()
        } else {
          job.matrix_group
          .strip_prefix(job.context_prefix)
          .unwrap_or(job.matrix_group)
          .to_owned()
        },
        name: job.name,
        runs_on: runner_group_labels(tx, job, provider_id),
        timeout_minutes: job.timeout_minutes,
        steps: job.steps.map(@workflow.Step::plan),
      },
    })
  })
}

///|
pub async fn Coordinator::start(
  self : Coordinator,
  id : AttemptId,
  token : String,
  version : Int32,
  execution_id? : String,
) -> @protocol.LeaseState {
  check_version(version)
  if execution_id is Some(value) {
    guard value.length() == 32 &&
      value.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
      raise @domain.BadRequest(message="invalid execution id")
    }
  }
  self.authenticate_attempt(id, token)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let now = (self.clock)()
    let row = load_live_attempt(tx, id, token, now)
    let bound : String? = row.execution_id
    if row.status == "running" || bound is Some(_) {
      guard bound == execution_id else {
        raise Conflict("attempt belongs to a different execution instance")
      }
    } else if execution_id is Some(execution_id) {
      @queries.bind_execution(tx, id, execution_id)
      for ordinal, step in attempt_job(row).steps {
        @queries.insert_step(tx, id, step.id, ordinal.to_int64())
      }
    }
    if row.status == "leased" && row.cancel_at_ms is None {
      let job = attempt_job(row)
      let job_id : JobId = row.job_id
      @queries.start_job(
        tx,
        id,
        job_id,
        now,
        now + job.timeout_minutes.to_int64() * 60000L,
      )
    }
    renew_lease(tx, attempt_row(tx, id, token), now)
    lease_state(attempt_row(tx, id, token), now)
  })
}

///|
pub async fn Coordinator::heartbeat(
  self : Coordinator,
  id : AttemptId,
  token : String,
  version : Int32,
) -> @protocol.LeaseState {
  check_version(version)
  self.authenticate_attempt(id, token)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id)
    let now = (self.clock)()
    let row = load_live_attempt(tx, id, token, now)
    // A provider cannot indefinitely reserve work without starting its runner.
    if row.status == "running" || row.cancel_at_ms is Some(_) {
      renew_lease(tx, row, now)
    }
    lease_state(attempt_row(tx, id, token), now)
  })
}

///|
pub async fn Coordinator::complete(
  self : Coordinator,
  id : AttemptId,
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
  let payload = ToJson::to_json(CompletionIdentity::new(request))
  let hash = @identity.hash_token(payload.stringify())
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, id, scheduling=true)
    let row = attempt_row(tx, id, token)
    if row.status == "completed" {
      guard row.result_hash == Some(hash) else {
        raise Conflict("attempt already completed with a different result")
      }
      return lease_state(row, (self.clock)())
    }
    let row = load_live_attempt(tx, id, token, (self.clock)())
    guard row.log_sequence == last_log_sequence else {
      raise Conflict("completion does not match acknowledged log sequence")
    }
    guard row.status == "running" ||
      request.conclusion == "failure" ||
      request.conclusion == "cancelled" else {
      raise Conflict("attempt has not started")
    }
    if request.conclusion == "success" && row.execution_id is Some(_) {
      guard @queries.steps_succeeded(tx, id) else {
        raise Conflict("not all steps succeeded")
      }
    }
    @queries.record_result(tx, id, hash, request.conclusion)
    let conclusion = if row.cancel_at_ms is Some(_) {
      "cancelled"
    } else {
      request.conclusion
    }
    publish_job_outputs(tx, row, request.outputs, conclusion)
    finish_attempt(
      tx,
      row.id,
      row.job_id,
      row.run_id,
      conclusion,
      (self.clock)(),
    )
    lease_state(attempt_row(tx, id, token), (self.clock)())
  })
}

///|
pub async fn Coordinator::cancel_run(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> Unit {
  ignore(require_run_author(self.pool, actor, repo))
  let run = get_run(self.pool, actor, repo, number)
  let now = (self.clock)()
  self.pool.with_transaction(tx => {
    cancel_run_in_transaction(tx, run.id, now=Some(now))
  })
}

///|
pub fn Coordinator::start_lease_worker(
  self : Coordinator,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let mut batches = 0
      while batches < 10 {
        let expired = self.expire_attempts() catch {
          _ => {
            println("pipeline lease reconciliation failed")
            0
          }
        }
        batches += 1
        if expired < 100 {
          break
        }
      }
      @async.sleep(2000)
    }
  })
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      try {
        if @queries.has_active_runs(self.pool) {
          self.reconcile_runs()
        }
      } catch {
        _ => println("pipeline run reconciliation failed")
      }
      @async.sleep(2000)
    }
  })
}

///|
pub async fn Coordinator::reconcile_runs(self : Coordinator) -> Unit {
  self.advance_all_runs()
}

///|
fn supports_job(request : @protocol.ClaimRequest, job : @workflow.Job) -> Bool {
  job.permissions.supported_by(
    request.capabilities,
    job.steps.map(@workflow.Step::plan),
    job.dependency_access(),
    containers=job.containers,
    reports=job.reports,
    outputs=job.outputs,
  )
}
