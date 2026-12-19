///|
async fn request_comparisons_for_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : BranchName,
) -> Unit {
  let branch = name.0
  ignore(@repo_db.request_comparisons(tx, repository_id, branch))
}

///|
async fn record_comparison_refs(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  phase : RefPhase,
  updates : Array[RefUpdate],
) -> Unit {
  for update in updates {
    let reference = update.reference.full_name()
    let (old_sha, new_sha) = update.change.object_ids()
    if phase is Prepared {
      ignore(
        @repo_db.prepare_comparison(
          tx, repository_id, key, reference, old_sha, new_sha,
        ),
      )
    } else {
      let matched = @repo_db.finish_comparison(
        tx, repository_id, key, reference, old_sha, new_sha,
      )
      if phase is Committed &&
        matched == 1 &&
        update.reference is Branch(branch) {
        request_comparisons_for_ref(tx, repository_id, branch)
      }
    }
  }
}

///|
/// Call after taking the name write lock. An interrupted transaction may or
/// may not have changed Git. Schedule comparison against the current refs.
pub async fn recover_comparison_refs_locked(
  pool : @database.Database,
  scope : RepositoryScope,
) -> Unit {
  pool.with_client(client => {
    let pending = @repo_db.pending_comparisons(client, scope.id)
    if pending is None {
      return
    }
    client.with_transaction(tx => {
      for row in @repo_db.list_comparisons(tx, scope.id) {
        let reference : String = row.reference
        if reference.strip_prefix("refs/heads/") is Some(name) {
          request_comparisons_for_ref(tx, scope.id, BranchName(name.to_owned()))
        }
      }
      ignore(@repo_db.clear_comparisons(tx, scope.id))
    })
  })
}
