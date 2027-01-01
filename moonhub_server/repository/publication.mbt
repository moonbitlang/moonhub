///|
// Always hold the repository write lock through recovery and cleanup.
pub async fn recover_publication_locked(
  pool : @database.Database,
  scope : RepositoryScope,
  dir : String,
) -> Unit {
  pool.with_transaction(tx => {
    if @repo_db.lock_publication(tx, scope.id) is Some(p) {
      @gitops.recover_pull_comparison(
        dir,
        p.number,
        p.id,
        p.before,
        p.after,
        p.committed,
      )
      @repo_db.clear_publication(tx, p.id)
    }
  })
}

///|
// Persist the actual Git state independently of the business transaction.
// The committed marker and PR changes become visible together. Resolve an
// uncertain COMMIT by locking the journal again on a fresh transaction.
pub async fn with_pull_publication(
  pool : @database.Database,
  scope : RepositoryScope,
  dir : String,
  number : Int64,
  source : String,
  revision : @gitops.Revision?,
  initial~ : Bool = false,
  retain_range~ : Bool = true,
  verify_source_head~ : Bool = true,
  write : async (@database.DbTransaction) -> Unit,
) -> Unit {
  recover_publication_locked(pool, scope, dir)
  let before = @gitops.read_pull_refs(dir, number)
  guard !initial ||
    (
      before.head.is_empty() &&
      before.merge.is_empty() &&
      before.target.is_empty() &&
      before.tree.is_empty()
    ) else {
    raise @domain.BadRequest(message="pull request refs already exist")
  }
  let after : @gitops.PullRefs = match revision {
    Some(r) =>
      {
        head: r.source_sha,
        merge: "",
        target: r.target_sha,
        tree: r.merge_tree,
      }
    None => { ..before, merge: "", }
  }
  let id = @repo_db.prepare_publication(pool, scope.id, number, before, after)
  defer @async.protect_from_cancel(() => {
    recover_publication_locked(pool, scope, dir)
  })
  pool.with_transaction(tx => {
    require_current_scope_tx(tx, scope)
    write(tx)
    @repo_db.commit_publication(tx, id)
    @gitops.publish_pull_comparison(
      dir,
      number,
      source,
      revision,
      id,
      before,
      after,
      retain_range~,
      verify_source_head~,
    )
  })
}
