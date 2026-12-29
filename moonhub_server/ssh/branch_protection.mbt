///|
pub async fn check_received_refs(
  pool : @database.Database,
  credential : SshCredential,
  repo : @domain.RepoId,
) -> Unit {
  let updates = @git_transport.read_ref_updates()
  @collaboration.check_received_ref_rules(
    pool,
    authorize_git_operation(pool, credential, repo, @repository.Write),
    updates,
  )
}

///|
pub async fn record_ref_transaction(
  pool : @database.Database,
  credential : SshCredential,
  repo : @domain.RepoId,
  source_key : String,
  phase : String,
) -> Unit {
  let updates = @git_transport.read_ref_updates()
  let scope = authorize_git_operation(pool, credential, repo, @repository.Write)
  match credential {
    UserKey(id) =>
      @repository.record_received_transaction(
        pool,
        ssh_key_user(pool, id),
        repo,
        source_key,
        phase,
        updates,
        git_dir=".",
      )
    DeployKey(id) =>
      @repository.record_deploy_key_webhook_transaction(
        pool,
        scope,
        id,
        source_key,
        phase,
        updates,
        git_dir=".",
      )
  }
}
