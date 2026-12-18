///|
async fn record_mirror_refs(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source_key : String,
  phase : RefPhase,
  updates : Array[RefUpdate],
) -> Unit {
  for update in updates {
    let reference = update.reference.full_name()
    let (old_sha, new_sha) = update.change.object_ids()
    if phase is Prepared {
      ignore(
        @repo_db.prepare_mirror_ref(
          tx, repository_id, source_key, reference, old_sha, new_sha,
        ),
      )
    } else {
      ignore(
        @repo_db.finish_mirror_ref(
          tx,
          phase.intent_state(),
          repository_id,
          source_key,
          reference,
          old_sha,
          new_sha,
        ),
      )
    }
  }
}

///|
async fn recover_mirror_refs_locked(
  pool : @database.Database,
  scope : RepositoryScope,
  git_dir : String,
) -> Unit {
  let rows = pool.with_client(client => @repo_db.mirror_refs(client, scope.id))
  for row in rows {
    let reference : String = row.reference
    let old : String = row.old_sha
    let next : String = row.new_sha
    let (code, output) = @gitops.merge_git_command(git_dir, [
      "rev-parse", "--verify", "--quiet", reference,
    ])
    let state = if (code == 1 && next.iter().all(ch => ch == '0')) ||
      (code == 0 && output.trim() == next) {
      "ready"
    } else if (code == 1 && old.iter().all(ch => ch == '0')) ||
      (code == 0 && output.trim() == old) {
      "aborted"
    } else {
      raise @domain.BadRequest(
        message="unconfirmed mirror ref update; inspect repository refs before further writes",
      )
    }
    let id : Int64 = row.id
    pool.with_client(client => {
      ignore(@repo_db.recover_mirror_ref(client, state, id))
    })
  }
  pool.with_client(client => {
    ignore(@repo_db.cleanup_mirror_refs(client, scope.id))
  })
}
