///|
// The comparison worker may only observe the final tip of a burst of pushes.
// Save each confirmed transaction independently of comparison publication.
async fn record_branch_push(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  key : String,
  actor : @domain.UserId?,
  old_sha : String,
  new_sha : String,
  publication_order? : Int64,
  deploy_key? : Int64,
  git_dir? : String,
) -> Unit {
  guard @repo_db.record_latest_push(
      tx, repository_id, branch, key, actor, old_sha, new_sha, publication_order,
    )
    is Some(requests) else {
    return
  }
  ignore(@repo_db.request_comparisons(tx, repository_id, branch))
  // A lost acknowledgement fences prior grants but proves no push.
  guard !requests.is_empty() && !old_sha.is_empty() && !new_sha.is_empty() else {
    return
  }
  let (kind, before, after) = if old_sha.iter().all(ch => ch == '0') {
    ("source_restored", None, Some(new_sha))
  } else if new_sha.iter().all(ch => ch == '0') {
    ("source_deleted", Some(old_sha), None)
  } else {
    let forced = git_dir is Some(dir) &&
      @gitops.confirm_force_push(dir, old_sha, new_sha)
    (
      if forced {
        "force_push"
      } else {
        "source_push"
      },
      Some(old_sha),
      Some(new_sha),
    )
  }
  @repo_db.record_source_push(
    tx, requests, key, actor, deploy_key, kind, before, after,
  )
}

///|
async fn record_comparison_refs(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  phase : RefPhase,
  updates : Array[RefUpdate],
  actor? : @domain.UserId,
  deploy_key? : Int64,
  git_dir? : String,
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
        record_branch_push(
          tx,
          repository_id,
          branch.0,
          key,
          actor,
          old_sha,
          new_sha,
          deploy_key?,
          git_dir?,
        )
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
  let pending = @repo_db.pending_comparisons(pool, scope.id)
  if pending is None {
    return
  }
  pool.with_transaction(tx => {
    for row in @repo_db.list_comparisons(tx, scope.id) {
      let reference : String = row.reference
      if reference.strip_prefix("refs/heads/") is Some(name) {
        // A lost Git acknowledgement leaves the actor uncertain.
        record_branch_push(
          tx,
          scope.id,
          name.to_owned(),
          "uncertain:" + @identity.random_hex(16),
          None,
          "",
          "",
        )
      }
    }
    ignore(@repo_db.clear_comparisons(tx, scope.id))
  })
}
