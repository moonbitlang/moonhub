///|
#derive(ToJson)
priv struct SchedulingContext {
  github : JobGithub
  inputs : Map[String, Json]
  vars : Map[String, String]
  needs : Map[String, @protocol.JobNeed]
  matrix : Map[String, Json]
  strategy : @protocol.MatrixStrategy
}

///|
async fn advance_run_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  now : Int64,
) -> Unit {
  // Background reconciliation visits active runs too. Avoid decoding a potentially
  // 1-MiB snapshot when every job is already queued or executing.
  if !@queries.has_waiting_job(tx, run_id) {
    return
  }
  if @queries.waiting_for_admission(tx, run_id) {
    return
  }
  let run = @queries.current_run(tx, run_id)
  let github = run_job_github(tx, run)

  // Expanded workflows are bounded to max_workflow_jobs (1024). A fixed point
  // keeps deeper branches from remaining waiting after an upstream failure.
  for _ in 0..<(@workflow.max_workflow_jobs * 2) {
    let mut changed = false
    let waiting = @queries.waiting_jobs(tx, run_id)

    for row in waiting {
      let job_id : JobId = row.id
      let job_key : String = row.job_key
      // Reserving a slot for an earlier job can cancel this job in the same pass.
      guard @queries.still_waiting(tx, job_id) else { continue }
      let (job, expanded) = saved_job(tx, run, job_id, job_key)
      let needs = @queries.dependency_statuses(tx, run_id, job_key)

      if !needs.all(need => need is Completed) {
        continue
      }
      if job.reusable_call is Some(_) && @queries.call_expanded(tx, job_id) {
        complete_call_barrier(tx, run, job_id, job)
        changed = true
        continue
      }
      if job.dynamic_matrix is Some(_) && @queries.matrix_expanded(tx, job_id) {
        complete_matrix_barrier(tx, run, job_id, job_key)
        changed = true
        continue
      }
      // A reusable call exposes its aggregate result to the caller. Its
      // internal barrier edges do not become caller-visible dependencies.
      let ancestors = @queries.ancestor_conclusions(
        tx,
        run_id,
        job_key,
        job.context_prefix,
      )

      let success = ancestors.all(row => row is Some(Success))
      let failure = ancestors.any(row => row is Some(Failure | TimedOut | Lost))
      let cancelled = ancestors.any(row => row is Some(Cancelled))
      let context = job_needs_context(tx, run_id, job)
      let allowed = Some(
        @workflow.job_condition(
          job.condition,
          github.expression_fields(),
          context,
          inputs=job.call_inputs.unwrap_or(
            run.context.map(ctx => ctx.inputs).unwrap_or(Map([])),
          ),
          variables=Some(
            run.context.map(ctx => ctx.variables).unwrap_or(Map([])),
          ),
          success~,
          failure~,
          cancelled~,
        ),
      ) catch {
        @workflow.InvalidWorkflow(_) => None
      }
      let allowed = if allowed == Some(true) {
        try {
          let scheduling : SchedulingContext = {
            github,
            inputs: job.call_inputs.unwrap_or(
              run.context.map(c => c.inputs).unwrap_or(Map([])),
            ),
            vars: run.context.map(c => c.variables).unwrap_or(Map([])),
            needs: context,
            matrix: job.matrix,
            strategy: job.strategy,
          }
          guard ToJson::to_json(scheduling) is Object(context) else {
            abort("expected scheduling context")
          }
          if job.dynamic_matrix is Some(_) {
            expand_run_matrix(tx, run, job_id, job, context)
            changed = true
            continue
          }
          // Expanded jobs can reference secrets in a branch that never runs.
          // Check only after their condition passes, before admitting the job.
          if expanded {
            validate_secret_policy(
              tx,
              run.repository_id,
              run.source_branch,
              run.workflow_path,
              run.context,
              [job],
            )
          }
          if job.containers is Some(_) &&
            job.runs_on.any(label => ["windows", "macos"].contains(label)) {
            raise @domain.BadRequest(
              message="Workflow containers require an isolated Linux CI provider.",
            )
          }
          let job = if job.scheduled_fields is Some(_) {
            let resolved = job.resolve_scheduled_fields(context)
            let original_bytes = @utf8.encode(ToJson::to_json(job).stringify()).length()
            let resolved_bytes = @utf8.encode(
              ToJson::to_json(resolved).stringify(),
            ).length()
            let (_, _, bytes) = expansion_budget(tx, run)
            guard bytes - original_bytes + resolved_bytes <=
              @workflow.max_workflow_plan_bytes else {
              raise @domain.BadRequest(
                message="resolved workflow exceeds 4 MiB",
              )
            }
            @queries.save_job_definitions(tx, [(job_id, resolved)])
            resolved
          } else {
            job
          }
          if !admit_deployment(tx, run, job_id, job, context) {
            continue
          }
          let policy = @workflow.scheduling_expression(
            job.continue_on_error,
            context,
            extended=true,
          )
          guard policy is True || policy is False else {
            raise @domain.BadRequest(
              message="job.continue-on-error must evaluate to boolean",
            )
          }
          if job.concurrency is Some(concurrency) &&
            !@queries.has_slot(tx, job_id) {
            let inputs = if job.reusable_call is Some(call) &&
              call.definition.concurrency is Some(_) {
              resolve_call_inputs(tx, run_id, job, context)
            } else {
              job.call_inputs.unwrap_or(
                run.context.map(ctx => ctx.inputs).unwrap_or(Map([])),
              )
            }
            let (key, cancel) = concurrency.resolve(
              scheduling.github.expression_fields(),
              inputs~,
              variables=Some(
                run.context.map(ctx => ctx.variables).unwrap_or(Map([])),
              ),
              job_context=Some(
                (scheduling.needs, scheduling.matrix, scheduling.strategy),
              ),
            )
            reserve_concurrency(
              tx,
              run,
              Some(job_id),
              key,
              cancel,
              concurrency.queue_max,
              now,
            )
          }
          if job.reusable_call is Some(_) {
            if @queries.waiting_for_slot(tx, job_id) {
              continue
            }
            // Overflow or another holder may have cancelled this caller.
            if @queries.scheduling_status(tx, job_id) != Waiting {
              changed = true
              continue
            }
            expand_reusable_call(tx, run, job_id, job, context)
            changed = true
            continue
          }
          ignore(@queries.set_allow_failure(tx, policy is True, job_id))
          allowed
        } catch {
          @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) => {
            ignore(@queries.record_scheduling_error(tx, message, job_id))
            None
          }
          err => raise err
        }
      } else {
        allowed
      }
      // Invalid data-dependent expressions fail this job, never roll back the
      // producer completion or wedge every claim/lease reconciliation.
      ignore(@queries.resolve_waiting_job(tx, job_id, allowed))
      changed = true
    }
    if !changed {
      return
    }
  }
  raise InvalidRecord
}

///|
async fn scan_page(tx : @database.DbTransaction) -> Array[(RunId, Int64)] {
  // Freeze the upper bound so continuous arrivals cannot extend a pass.
  guard @queries.reconciliation_cursor(tx) is Some(cursor) else { return [] }
  let after : Int64 = cursor.after_id
  let upper : Int64 = if after == 0L {
    @queries.last_active_run(tx)
  } else {
    cursor.upper_id
  }
  let runs = @queries.active_runs(tx, after, upper)

  let last : Int64 = if runs.is_empty() {
    0L
  } else {
    runs[runs.length() - 1].0.0
  }
  let done = runs.length() < 100 || last == upper
  if after != 0L || !done {
    ignore(
      @queries.advance_cursor(
        tx,
        if done {
          0L
        } else {
          last
        },
        if done {
          0L
        } else {
          upper
        },
      ),
    )
  }
  runs
}

///|
async fn Coordinator::advance_all_runs(self : Coordinator) -> Unit {
  let page = self.pool.with_transaction(scan_page)
  let groups : Map[Int64, Array[RunId]] = Map([])
  for entry in page {
    let (run, repo) = entry
    match groups.get(repo) {
      Some(ids) => ids.push(run)
      None => groups[repo] = [run]
    }
  }
  for repo, runs in groups {
    self.pool.with_transaction(tx => {
      guard @queries.lock_schedule_scope(tx, repo, wait=false) else { return }
      let after = runs[0].0 - 1L
      let last = runs[runs.length() - 1].0
      let active = @queries.active_schedule_page(tx, repo, after, last)
      if active.is_empty() {
        return
      }
      let now = (self.clock)()
      ignore(@queries.release_stale_deployment_slots(tx, after, last, repo))
      ignore(@queries.recheck_queued_deployments(tx, after, last, repo))
      ignore(@queries.admit_runs(tx, after, last, repo))
      for run_id in active {
        advance_run_jobs(tx, run_id, now)
        finalize_run(tx, run_id, now)
      }
    })
  }
}

///|
async fn cancel_matrix_siblings(
  tx : @database.DbTransaction,
  job_id : JobId,
  conclusion : String,
  now : Int64,
) -> Unit {
  guard ["failure", "timed_out", "lost"].contains(conclusion) else { return }
  let job = @queries.matrix_group(tx, job_id)

  let group : String = job.matrix_group
  guard !group.is_empty() && (job.matrix_fail_fast : Bool) else { return }
  let run = job.run_id
  ignore(@queries.cancel_matrix_waiters(tx, run, group))
  ignore(@queries.fence_matrix_attempts(tx, now, run, group, job_id))
}
