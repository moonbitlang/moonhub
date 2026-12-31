///|
pub type ArtifactSummary = @queries.ArtifactSummary

///|
pub type ArtifactPage = @queries.ArtifactPage

///|
pub async fn Service::list_run_artifacts(
  self : Service,
  coordinator : @runtime.Coordinator,
  token : String,
  repo : @domain.RepoId,
  public_run : @ids.PublicRunId,
  name~ : String = "",
  page~ : Int64 = 1L,
  per_page~ : Int64 = @domain.default_per_page,
) -> ArtifactPage {
  let actor = coordinator.authenticate_job_api(token, repo, ActionsRead)
  let scope = @repository.repository_scope(self.pool, actor, repo)
  @repository.authorize_repository(self.pool, actor, repo, Read)
  guard name.length() <= 255 &&
    page >= 1L &&
    page <= @domain.max_page &&
    per_page >= 1L &&
    per_page <= @domain.max_per_page else {
    raise @domain.BadRequest(message="invalid artifact query")
  }
  guard @queries.latest_run(self.pool, scope.id, public_run) is Some(run_id) else {
    raise @domain.NotFound(message="workflow run not found")
  }
  let now = (self.clock)()
  @queries.list_run_artifacts(self.pool, run_id, now, name, page, per_page)
}

///|
pub async fn Service::artifact_api_download(
  self : Service,
  coordinator : @runtime.Coordinator,
  token : String,
  repo : @domain.RepoId,
  id : Int64,
) -> String {
  let (actor, initial) = coordinator.job_api_access(token, repo, ActionsRead)
  @repository.authorize_repository(self.pool, actor, repo, Read)
  let digest = @identity.hash_token(token)
  self.pool.with_transaction(tx => {
    @runtime_db.lock_attempt(tx, initial.id)
    let attempt = coordinator.authorize_job_api(
      tx.reader(),
      digest,
      repo,
      ActionsRead,
    )
    guard attempt.id == initial.id &&
      attempt.repository_id == initial.repository_id else {
      raise @domain.Unauthorized(message="job API credential changed")
    }
    let now = (self.clock)()
    guard @queries.api_artifact_exists(tx, id, attempt.repository_id, now) else {
      raise @domain.NotFound(message="artifact not found")
    }
    let count : Int64 = @queries.api_download_count(tx, attempt.id, now)
    guard count < 4096L else {
      raise @domain.BadRequest(message="artifact download grant limit exceeded")
    }
    let capability = @identity.random_hex(32)
    @queries.grant_api_download(
      tx,
      @identity.hash_token(capability),
      digest,
      id,
      Int64::min(now + 600000L, attempt.deadline_ms),
    )
    // Mask download URLs if an upstream action logs one.
    @runtime_db.mask_api_download(
      tx,
      attempt.id,
      @identity.hash_token(capability),
      capability,
    )
    capability
  })
}

///|
pub async fn Service::artifact_api_blob(
  self : Service,
  coordinator : @runtime.Coordinator,
  root : String,
  repo : @domain.RepoId,
  id : Int64,
  capability : String,
) -> ArtifactBlob {
  guard capability.length() == 64 else {
    raise @domain.Unauthorized(message="invalid artifact download grant")
  }
  guard @queries.api_download_grant(
      self.pool,
      @identity.hash_token(capability),
      id,
      (self.clock)(),
    )
    is Some((digest, run_id)) else {
    raise @domain.Unauthorized(message="expired artifact download grant")
  }
  let (actor, _) = coordinator.job_api_access_hash(digest, repo, ActionsRead)
  self.user_artifact(root, actor, repo, run_id, id)
}
