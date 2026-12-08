///|
async fn request_comparisons_for_ref(
  tx : @database.DbTransaction,
  repository_id : Int64,
  reference : String,
) -> Unit {
  guard reference.strip_prefix("refs/heads/") is Some(branch) else { return }
  let branch = branch.to_owned()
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
  repository_id : Int64,
  key : String,
  phase : String,
  updates : String,
) -> Unit {
  for line in @domain.split_lines(updates) {
    let fields = line.split(" ").map(part => part.to_owned()).collect()
    guard fields.length() == 3 else {
      raise @domain.BadRequest(message="invalid ref update")
    }
    guard fields is [old_sha, new_sha, reference] else { continue }
    if old_sha == new_sha ||
      (
        !reference.has_prefix("refs/heads/") &&
        !reference.has_prefix("refs/tags/")
      ) {
      continue
    }
    guard @gitops.valid_commit_sha(old_sha) && @gitops.valid_commit_sha(new_sha) else {
      raise @domain.BadRequest(message="invalid ref update")
    }
    if phase == "prepared" {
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
      if phase == "committed" && matched == 1 {
        request_comparisons_for_ref(tx, repository_id, reference)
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
        request_comparisons_for_ref(tx, scope.id, row.get_name("reference"))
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
