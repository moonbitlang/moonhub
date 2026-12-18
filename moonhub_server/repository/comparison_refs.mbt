///|
async fn request_comparisons_for_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : BranchName,
) -> Unit {
  let branch = name.0
  ignore(
    tx.execute(
      "UPDATE merge_request SET comparison_requested = comparison_requested + 1, comparison_poll_after = 0 WHERE repository_id = ? AND status = 'open' AND (source_branch = ? OR target_branch = ?)",
      params=[repository_id, branch, branch],
    ),
  )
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
        tx.execute(
          "INSERT INTO merge_comparison_ref_intent VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING",
          params=[repository_id, key, reference, old_sha, new_sha],
        ),
      )
    } else {
      let matched = tx.execute(
        "DELETE FROM merge_comparison_ref_intent WHERE repository_id = ? AND source_key = ? AND reference = ? AND old_sha = ? AND new_sha = ?",
        params=[repository_id, key, reference, old_sha, new_sha],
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
    let pending = client.query_opt(
      "SELECT 1 AS pending FROM merge_comparison_ref_intent WHERE repository_id = ? LIMIT 1",
      params=[scope.id],
    )
    if pending is None {
      return
    }
    client.with_transaction(tx => {
      for
        row in tx.query_all(
          "SELECT DISTINCT reference FROM merge_comparison_ref_intent WHERE repository_id = ?",
          params=[scope.id],
        ) {
        let reference : String = row.get_name("reference")
        if reference.strip_prefix("refs/heads/") is Some(name) {
          request_comparisons_for_ref(tx, scope.id, BranchName(name.to_owned()))
        }
      }
      ignore(
        tx.execute(
          "DELETE FROM merge_comparison_ref_intent WHERE repository_id = ?",
          params=[scope.id],
        ),
      )
    })
  })
}
