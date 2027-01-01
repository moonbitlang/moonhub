///|
async fn admit_deployment(
  tx : @database.DbTransaction,
  run : Run,
  job_id : JobId,
  job : @workflow.Job,
  context : Map[String, Json],
) -> Bool {
  guard !job.deployment_environment.is_empty() else { return true }
  let current = @queries.job_environment_id(tx, job_id)

  let environment_id : @v1.ResourceId = if current is Some(row) {
    row
  } else {
    let name = @workflow.scheduling_template(
      job.deployment_environment,
      context,
      extended=true,
    ).to_lower()
    let url = @workflow.scheduling_template(
      job.deployment_url,
      context,
      extended=true,
    )
    guard url.is_empty() ||
      (
        url.has_prefix("https://") &&
        url.length() <= 2048 &&
        !url
        .iter()
        .any(c => c.to_int() < 32 || c == '"' || c == '<' || c == '>')
      ) else {
      raise @domain.BadRequest(message="Deployment URL must be an HTTPS URL.")
    }
    let data = @queries.deployment_snapshot(tx, run.id)

    guard data.get(name) is Some(saved) else {
      raise @domain.BadRequest(
        message="Deployment environment is absent from the saved run configuration.",
      )
    }
    let saved_id = @v1.ResourceId::new(saved.id)
    ignore(
      @queries.insert_deployment(
        tx,
        job_id,
        saved_id,
        saved.name,
        url,
        saved.variables,
      ),
    )
    saved_id
  }
  ignore(
    deployment_variables(
      tx,
      job_id,
      run.context.map(ctx => ctx.variables).unwrap_or(Map([])),
    ),
  )
  let policy = @queries.deployment_policy(tx, environment_id, run.repository_id)

  guard policy is Some(policy) else {
    raise @domain.BadRequest(
      message="Saved deployment environment is no longer available.",
    )
  }
  let version = policy.version
  let reviewers = policy.reviewers

  ignore(
    @queries.apply_policy(
      tx,
      version,
      if reviewers.is_empty() {
        Approved
      } else {
        Pending
      },
      job_id,
    ),
  )
  if @queries.deployment_state(tx, job_id) is Rejected {
    raise @domain.BadRequest(message="Deployment was rejected.")
  }
  let admitted = @queries.deployment_admitted(tx, job_id)

  if !admitted {
    ignore(@queries.reset_deployment(tx, job_id))
  }
  admitted
}

///|
async fn deployment_variables(
  tx : @database.DbTransaction,
  job_id : JobId,
  base : Map[String, String],
) -> Map[String, String] {
  let values = base.copy()
  if @queries.deployment_variables(tx, job_id) is Some(row) {
    let saved = row

    for key, value in saved {
      values[key] = value
    }
  }
  guard values.length() <= 500 &&
    @utf8.encode(ToJson::to_json(values).stringify()).length() <= 262144 else {
    raise @domain.BadRequest(
      message="Combined repository and environment variables exceed 500 values or 256 KiB.",
    )
  }
  values
}

///|
pub using @v1 {type JobDeployment, type DeploymentReview}

///|
pub async fn job_deployments(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> Array[JobDeployment] {
  let run = get_run(pool, actor, repo, number)
  job_deployments_for_run(pool, actor, run)
}

///|
async fn job_deployments_for_run(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  run : Run,
) -> Array[JobDeployment] {
  let rows = @queries.deployment_gates(
    pool,
    run.repository_id,
    actor.id,
    run.id,
  )
  let gate_job_ids = rows.map(row => row.job_id.0)
  let reviews_by_job = @queries.deployment_reviews_by_jobs(pool, gate_job_ids)
  [
    for row in rows => {
      let job_id : JobId = row.job_id
      let reviewers = row.reviewers
      let version = row.policy_version
      let state = row.state
      let reviews = reviews_by_job.get(job_id.0).unwrap_or([])
      {
        job_id: row.current_job_id,
        job_key: row.job_key,
        environment_id: row.environment_id,
        name: row.name,
        url: row.url,
        policy_version: version,
        state,
        can_review: state is Pending &&
        row.job_status is Waiting &&
        (row.reviewer_access : Bool) &&
        reviewers.contains(actor.id) &&
        row.current_version == Some(version),
        reviews,
      }
    }
  ]
}

///|
pub async fn Coordinator::review_deployment(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
  job_id : JobId,
  environment_id : Int64,
  policy_version : Int64,
  decision : String,
) -> Unit {
  let run = get_run(self.pool, actor, repo, number)
  let decision = @v1.DeploymentDecision::parse(decision) catch {
    _ => raise @domain.BadRequest(message="Choose approved or rejected.")
  }
  self.pool.with_transaction(tx => {
    tx.lock(Schedule(run.repository_id.0))
    let row = @queries.deployment_for_review(
      tx,
      job_id,
      run.id,
      run.repository_id,
    )

    guard row is Some(row) &&
      row.environment_id.0 == environment_id &&
      row.policy_version.0 == policy_version &&
      row.current_version.0 == policy_version else {
      raise Conflict("Deployment or policy changed; reload before reviewing.")
    }
    let policy_version = row.policy_version
    let environment_id = row.environment_id
    let reviewers = row.reviewers

    guard reviewers.contains(actor.id) &&
      @queries.reviewer_access(tx, run.repository_id, actor.id) else {
      raise @domain.Forbidden(
        message="An authorized environment reviewer is required.",
      )
    }
    if row.state.to_string() == decision.to_string() &&
      @queries.review_exists(tx, job_id, policy_version, actor.id, decision) {
      return
    }
    guard row.state is Pending && row.status is Waiting else {
      raise Conflict("This deployment is no longer pending review.")
    }
    ignore(
      @queries.record_review(
        tx,
        job_id,
        environment_id,
        policy_version,
        actor.id,
        decision,
      ),
    )
    ignore(@queries.apply_decision(tx, decision, job_id))
    let now = (self.clock)()
    advance_run_and_successors(tx, run.id, now)
  })
}
