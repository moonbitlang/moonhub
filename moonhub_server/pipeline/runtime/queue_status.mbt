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
  let now = (self.clock)()
  self.pool.with_client(client => {
    let result : Map[String, QueueReason] = Map([])
    let eligible = @queries.queue_eligible(
        client,
        run.requested_by_user_id,
        run.repository_id,
      )
      is Some(_)
    for job in @queries.queue_jobs(client, run.id) {
      let key : String = job.job_key
      if @queries.job_waiting(client, job.id.0) is Some(_) {
        result[key] = WaitingApproval
        continue
      }
      if @queries.concurrency_wait(client, run.id, job.id.0) is Some(_) {
        result[key] = WaitingConcurrency
        continue
      }
      if @queries.blocked_job(client, job.id.0) is Some(_) {
        result[key] = WaitingMatrixCapacity
        continue
      }
      if (job.status : String) == "waiting" {
        result[key] = WaitingDependencies
        continue
      }
      if !eligible {
        result[key] = RequesterUnavailable
        continue
      }
      let job_id : JobId = job.id
      if (job.requires_containers : Bool) &&
        @queries.has_provider(client, run.repository_id) is None {
        result[key] = ContainerIsolationUnavailable
        continue
      }
      if @queries.has_routing(client, job_id) is Some(_) &&
        @queries.assigned_provider(client, job_id) is None {
        result[key] = RunnerGroupUnavailable
        continue
      }
      // Expose aggregate blockers, never provider identities or other grants.
      let candidates = @queries.provider_candidates(
        client,
        job_id,
        run.repository_id,
      )
      let matching = candidates.filter(row => (row.matches_labels : Bool))
      let active = matching.filter(row => !(row.paused : Bool))
      let idle = active.filter(row => !(row.busy : Bool))
      result[key] = if candidates.is_empty() {
        NoAuthorizedProvider
      } else if matching.is_empty() {
        if @queries.has_matching_provider(client, job_id) is Some(_) {
          EnvironmentUnavailable
        } else {
          NoMatchingLabels
        }
      } else if active.is_empty() {
        ProvidersPaused
      } else if idle.is_empty() {
        ProvidersBusy
      } else if !idle.any(row => {
          (row.last_seen_ms : Int64?) is Some(seen) &&
          seen <= now &&
          now - seen < provider_contact_window_ms
        }) {
        NoRecentProviderContact
      } else if @queries.online_provider(
          client,
          job_id,
          run.repository_id,
          now - provider_contact_window_ms,
        )
        is Some(_) {
        EnvironmentUnavailable
      } else {
        AwaitingClaim
      }
    }
    result
  })
}
