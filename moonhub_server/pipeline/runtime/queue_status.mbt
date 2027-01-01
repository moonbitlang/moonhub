///|
#derive(Eq, Debug)
pub enum QueueReason {
  WaitingDependencies
  WaitingApproval
  ContainerIsolationUnavailable
  WaitingConcurrency
  WaitingMatrixCapacity
  RequesterUnavailable
  NoAuthorizedProvider
  RunnerGroupUnavailable
  NoMatchingLabels
  EnvironmentUnavailable
  ProvidersPaused
  ProvidersBusy
  NoRecentProviderContact
  AwaitingClaim
}

///|
pub async fn Coordinator::queue_reasons(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> Map[String, QueueReason] {
  let run = get_run(self.pool, actor, repo, number)
  self.queue_reasons_for_run(run)
}

///|
async fn Coordinator::queue_reasons_for_run(
  self : Coordinator,
  run : Run,
) -> Map[String, QueueReason] {
  let jobs = @queries.queue_jobs(self.pool, run.id)
  let result : Map[String, QueueReason] = Map([])
  if jobs.is_empty() {
    return result
  }
  let now = (self.clock)()
  let job_ids = jobs.map(job => job.id.0)
  let waiting_deployments : Map[Int64, Unit] = Map([])
  for id in @queries.waiting_deployment_jobs(self.pool, job_ids) {
    waiting_deployments[id] = ()
  }
  let (run_concurrency_wait, concurrency_jobs_list) = @queries.concurrency_wait_jobs(
    self.pool,
    run.id,
    job_ids,
  )
  let concurrency_waits : Map[Int64, Unit] = Map([])
  for id in concurrency_jobs_list {
    concurrency_waits[id] = ()
  }
  let blocked_matrix : Map[Int64, Unit] = Map([])
  for id in @queries.blocked_matrix_jobs(self.pool, run.id, job_ids) {
    blocked_matrix[id] = ()
  }
  let queued : Array[@queries.QueueJob] = []
  for job in jobs {
    let key : String = job.job_key
    let id = job.id.0
    if waiting_deployments.contains(id) {
      result[key] = WaitingApproval
    } else if run_concurrency_wait || concurrency_waits.contains(id) {
      result[key] = WaitingConcurrency
    } else if blocked_matrix.contains(id) {
      result[key] = WaitingMatrixCapacity
    } else if (job.status : String) == "waiting" {
      result[key] = WaitingDependencies
    } else {
      queued.push(job)
    }
  }
  if queued.is_empty() {
    return result
  }
  let eligible = @queries.queue_eligible(
      self.pool,
      run.requested_by_user_id,
      run.repository_id,
    )
    is Some(_)
  if !eligible {
    for job in queued {
      result[job.job_key] = RequesterUnavailable
    }
    return result
  }
  let queued_ids = queued.map(job => job.id.0)
  let unrouted : Map[Int64, Unit] = Map([])
  for entry in @queries.job_routing_status(self.pool, queued_ids) {
    if entry.1 && !entry.2 {
      unrouted[entry.0] = ()
    }
  }
  let routable : Array[@queries.QueueJob] = []
  for job in queued {
    if unrouted.contains(job.id.0) {
      result[job.job_key] = RunnerGroupUnavailable
    } else {
      routable.push(job)
    }
  }
  if routable.is_empty() {
    return result
  }
  // Expose aggregate blockers, never provider identities or other grants.
  let providers = @queries.authorized_providers(self.pool, run.repository_id)
  if providers.is_empty() {
    for job in routable {
      result[job.job_key] = if (job.requires_containers : Bool) {
        ContainerIsolationUnavailable
      } else {
        NoAuthorizedProvider
      }
    }
    return result
  }
  let routable_ids = routable.map(job => job.id.0)
  let matches_by_job : Map[Int64, Map[Int64, Unit]] = Map([])
  for
    pair in @queries.routing_matches(self.pool, routable_ids, run.repository_id) {
    let set = matches_by_job.get_or_init(pair.0, () => Map([]))
    set[pair.1] = ()
  }
  let unmatched_non_container_ids : Array[Int64] = []
  let online_check_ids : Array[Int64] = []
  let pending_online : Array[@queries.QueueJob] = []
  for job in routable {
    let job_matches = matches_by_job.get(job.id.0)
    let matching = providers.filter(p => {
      let label_match = match job_matches {
        Some(set) => set.contains(p.id)
        None => false
      }
      label_match &&
      (!(job.requires_containers : Bool) || p.supports_containers)
    })
    let active = matching.filter(p => !p.paused)
    let idle = active.filter(p => p.idle)
    if matching.is_empty() {
      if (job.requires_containers : Bool) {
        result[job.job_key] = ContainerIsolationUnavailable
      } else {
        unmatched_non_container_ids.push(job.id.0)
      }
    } else if active.is_empty() {
      result[job.job_key] = ProvidersPaused
    } else if idle.is_empty() {
      result[job.job_key] = ProvidersBusy
    } else if !idle.any(p => {
        (p.last_seen_ms : Int64?) is Some(seen) &&
        seen <= now &&
        now - seen < provider_contact_window_ms
      }) {
      result[job.job_key] = NoRecentProviderContact
    } else {
      online_check_ids.push(job.id.0)
      pending_online.push(job)
    }
  }
  if !unmatched_non_container_ids.is_empty() {
    let with_env : Map[Int64, Unit] = Map([])
    for
      id in @queries.jobs_with_environment(
        self.pool,
        unmatched_non_container_ids,
      ) {
      with_env[id] = ()
    }
    for job in routable {
      if !result.contains(job.job_key) &&
        !(job.requires_containers : Bool) &&
        !online_check_ids.contains(job.id.0) {
        result[job.job_key] = if with_env.contains(job.id.0) {
          EnvironmentUnavailable
        } else {
          NoMatchingLabels
        }
      }
    }
  }
  if !online_check_ids.is_empty() {
    let env_unavailable : Map[Int64, Unit] = Map([])
    for
      id in @queries.online_environment_unavailable_jobs(
        self.pool,
        online_check_ids,
        run.repository_id,
        now - provider_contact_window_ms,
      ) {
      env_unavailable[id] = ()
    }
    for job in pending_online {
      result[job.job_key] = if env_unavailable.contains(job.id.0) {
        EnvironmentUnavailable
      } else {
        AwaitingClaim
      }
    }
  }
  result
}
