///|
pub using @queries {type WorkflowRunJob}

///|
pub async fn workflow_run_jobs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  public_run_id : @ids.PublicRunId,
  page~ : Int32,
  per_page~ : Int32,
) -> (Int64, Array[WorkflowRunJob]) {
  guard page >= 1 && page <= 100000 && per_page >= 1 && per_page <= 100 else {
    raise @domain.BadRequest(message="invalid jobs page")
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      guard @queries.workflow_run_jobs(
          tx,
          scope.id,
          public_run_id,
          page,
          per_page,
        )
        is Some(record) else {
        raise @domain.NotFound(message="workflow run not found")
      }
      record
    })
  })
}
