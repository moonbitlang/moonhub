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
  run_id : Int64,
  now : Int64,
) -> Unit {
  // Claim reconciliation visits active runs too. Avoid decoding a potentially
  // 1-MiB snapshot when every job is already queued or executing.
  if tx.query_opt(
      "SELECT id FROM pipeline_job WHERE run_id=? AND status='waiting' LIMIT 1",
      params=[run_id],
    )
    is None {
    return
  }
  if tx.query_opt(
      "SELECT run_id FROM pipeline_run_schedule WHERE run_id=? AND admitted=0",
      params=[run_id],
    )
    is Some(_) {
    return
  }
  let run = Run::from_row(
    tx.query_one("SELECT * FROM pipeline_run WHERE id=?", params=[run_id]),
  )
  // Expanded workflows are bounded to 256 jobs. A fixed point keeps
  // deeper branches from remaining waiting after an upstream failure.
  for _ in 0..<512 {
    let mut changed = false
    let waiting = tx.query_all(
      "SELECT id, job_key FROM pipeline_job WHERE run_id = ? AND status = 'waiting' ORDER BY ordinal",
      params=[run_id],
    )
    for row in waiting {
      let job_id : Int64 = row.get_name("id")
      let job_key : String = row.get_name("job_key")
      // Reserving a slot for an earlier job can cancel this job in the same pass.
      guard tx.query_opt(
          "SELECT id FROM pipeline_job WHERE id=? AND status='waiting'",
          params=[job_id],
        )
        is Some(_) else {
        continue
      }
      let (job, expanded) = saved_job(tx, run, job_id, job_key)
      let needs = tx.query_all(
        "SELECT j.status, j.conclusion FROM pipeline_job_need n JOIN pipeline_job j ON j.run_id = n.run_id AND j.job_key = n.needs_job_key WHERE n.run_id = ? AND n.job_key = ?",
        params=[run_id, job_key],
      )
      if !needs.all(need => (need.get_name("status") : String) == "completed") {
        continue
      }
      if job.reusable_call is Some(_) &&
        tx.query_opt(
          "SELECT job_id FROM pipeline_call_expansion WHERE job_id=?",
          params=[job_id],
        )
        is Some(_) {
        complete_call_barrier(tx, run, job_id, job)
        changed = true
        continue
      }
      if job.dynamic_matrix is Some(_) &&
        tx.query_opt(
          "SELECT job_id FROM pipeline_matrix_expansion WHERE job_id=?",
          params=[job_id],
        )
        is Some(_) {
        complete_matrix_barrier(tx, run, job_id, job_key)
        changed = true
        continue
      }
      let allowed = if run.definition_version >= 4 {
        // A reusable call exposes its aggregate result to the caller. Its
        // internal barrier edges do not become caller-visible dependencies.
        let ancestors = tx.query_all(
          "WITH RECURSIVE ancestors(job_key) AS (SELECT needs_job_key FROM pipeline_job_need WHERE run_id=? AND job_key=? UNION SELECT n.needs_job_key FROM pipeline_job_need n JOIN ancestors a ON a.job_key=n.job_key WHERE n.run_id=? AND substr(n.needs_job_key,1,length(n.job_key)+1) <> n.job_key || '/') SELECT j.conclusion FROM ancestors a JOIN pipeline_job j ON j.run_id=? AND j.job_key=a.job_key WHERE substr(j.job_key,1,length(?))=?",
          params=[
            run_id,
            job_key,
            run_id,
            run_id,
            job.context_prefix,
            job.context_prefix,
          ],
        )
        let success = ancestors.all(row => {
          (row.get_name("conclusion") : String?) == Some("success")
        })
        let failure = ancestors.any(row => {
          ["failure", "timed_out", "lost"].contains(
            (row.get_name("conclusion") : String?).unwrap_or(""),
          )
        })
        let cancelled = ancestors.any(row => {
          (row.get_name("conclusion") : String?) == Some("cancelled")
        })
        let github = run_job_github(tx, run)
        let context = job_needs_context(tx, run_id, job)
        Some(
          @workflow.job_condition(
            job.condition,
            github.expression_fields(),
            context,
            inputs=job.call_inputs.unwrap_or(
              run.context.map(ctx => ctx.inputs).unwrap_or(Map([])),
            ),
            variables=if run.definition_version >= 6 {
              Some(run.context.map(ctx => ctx.variables).unwrap_or(Map([])))
            } else {
              None
            },
            success~,
            failure~,
            cancelled~,
          ),
        ) catch {
          @workflow.InvalidWorkflow(_) => None
        }
      } else {
        Some(
          needs.all(need => {
            (need.get_name("conclusion") : String?) == Some("success")
          }),
        )
      }
      let allowed = if allowed == Some(true) {
        try {
          let scheduling : SchedulingContext = {
            github: run_job_github(tx, run),
            inputs: job.call_inputs.unwrap_or(
              run.context.map(c => c.inputs).unwrap_or(Map([])),
            ),
            vars: run.context.map(c => c.variables).unwrap_or(Map([])),
            needs: job_needs_context(tx, run_id, job),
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
            tx.query_opt(
              "SELECT id FROM pipeline_concurrency_slot WHERE job_id=?",
              params=[job_id],
            )
            is None {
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
            if tx.query_opt(
                "SELECT id FROM pipeline_concurrency_slot WHERE job_id=? AND admitted=0",
                params=[job_id],
              )
              is Some(_) {
              continue
            }
            // Overflow or another holder may have cancelled this caller.
            if (
                tx
                .query_one("SELECT status FROM pipeline_job WHERE id=?", params=[
                  job_id,
                ])
                .get_name("status") : String) !=
              "waiting" {
              changed = true
              continue
            }
            expand_reusable_call(tx, run, job_id, job, context)
            changed = true
            continue
          }
          ignore(
            tx.execute(
              "UPDATE pipeline_job SET allow_failure=? WHERE id=? AND status='waiting'",
              params=[policy is True, job_id],
            ),
          )
          allowed
        } catch {
          @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) => {
            ignore(
              tx.execute(
                "UPDATE pipeline_job SET scheduling_error=? WHERE id=?",
                params=[message, job_id],
              ),
            )
            None
          }
          err => raise err
        }
      } else {
        allowed
      }
      // Invalid data-dependent expressions fail this job, never roll back the
      // producer completion or wedge every claim/lease reconciliation.
      ignore(
        tx.execute(
          match allowed {
            Some(true) =>
              "UPDATE pipeline_job SET status='queued' WHERE id=? AND status='waiting'"
            Some(false) =>
              "UPDATE pipeline_job SET status='completed',conclusion='skipped' WHERE id=? AND status='waiting'"
            None =>
              "UPDATE pipeline_job SET status='completed',conclusion='failure' WHERE id=? AND status='waiting'"
          },
          params=[job_id],
        ),
      )
      changed = true
    }
    if !changed {
      return
    }
  }
  raise InvalidRecord
}

///|
async fn advance_all_runs(tx : @database.DbTransaction, now : Int64) -> Unit {
  // Freeze the upper bound so continuous arrivals cannot extend a pass.
  // Claims, controllers and the lease worker commit progress with the page.
  let cursor = tx.query_one(
    "SELECT after_id,upper_id FROM pipeline_reconciliation WHERE singleton=1 FOR UPDATE",
  )
  let after : Int64 = cursor.get_name("after_id")
  let upper : Int64 = if after == 0L {
    tx
    .query_one(
      "SELECT COALESCE(MAX(id),0) AS last_id FROM pipeline_run WHERE status IN ('queued','running')",
    )
    .get_name("last_id")
  } else {
    cursor.get_name("upper_id")
  }
  let runs = tx.query_all(
    "SELECT id FROM pipeline_run WHERE status IN ('queued', 'running') AND id>? AND id<=? ORDER BY id LIMIT 100",
    params=[after, upper],
  )
  let last : Int64 = if runs.is_empty() {
    0L
  } else {
    runs[runs.length() - 1].get_name("id")
  }
  let done = runs.length() < 100 || last == upper
  if after != 0L || !done {
    ignore(
      tx.execute(
        "UPDATE pipeline_reconciliation SET after_id=?,upper_id=? WHERE singleton=1",
        params=[if done { 0L } else { last }, if done { 0L } else { upper }],
      ),
    )
  }
  guard !runs.is_empty() else { return }
  // Recheck queued approvals before they can consume a provider or a group slot.
  ignore(
    tx.execute(
      "DELETE FROM pipeline_concurrency_slot WHERE job_id IN (SELECT j.id FROM pipeline_job j JOIN pipeline_job_deployment d ON d.job_id=j.id WHERE j.run_id>? AND j.run_id<=? AND j.status='queued' AND NOT EXISTS (SELECT 1 FROM pipeline_deployment_admission a WHERE a.job_id=j.id))",
      params=[after, last],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_job SET status='waiting' WHERE run_id>? AND run_id<=? AND status='queued' AND EXISTS (SELECT 1 FROM pipeline_job_deployment d WHERE d.job_id=pipeline_job.id) AND NOT EXISTS (SELECT 1 FROM pipeline_deployment_admission a WHERE a.job_id=pipeline_job.id)",
      params=[after, last],
    ),
  )
  ignore(
    tx.execute(
      "\{admit_concurrency} AND pending.run_id>? AND pending.run_id<=?",
      params=[after, last],
    ),
  )
  for row in runs {
    let run_id : Int64 = row.get_name("id")
    advance_run_jobs(tx, run_id, now)
    finalize_run(tx, run_id, now)
  }
}

///|
async fn cancel_matrix_siblings(
  tx : @database.DbTransaction,
  job_id : Int64,
  conclusion : String,
  now : Int64,
) -> Unit {
  guard ["failure", "timed_out", "lost"].contains(conclusion) else { return }
  let job = tx.query_one(
    "SELECT run_id,matrix_group,matrix_fail_fast FROM pipeline_job WHERE id=?",
    params=[job_id],
  )
  let group : String = job.get_name("matrix_group")
  guard !group.is_empty() && (job.get_name("matrix_fail_fast") : Bool) else {
    return
  }
  let run : Int64 = job.get_name("run_id")
  ignore(
    tx.execute(
      "UPDATE pipeline_job SET status='completed',conclusion='cancelled' WHERE run_id=? AND matrix_group=? AND status IN ('waiting','queued')",
      params=[run, group],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_job_attempt SET cancel_at_ms=COALESCE(cancel_at_ms,?) WHERE status <> 'completed' AND job_id IN (SELECT id FROM pipeline_job WHERE run_id=? AND matrix_group=? AND id <> ?)",
      params=[now, run, group, job_id],
    ),
  )
}
