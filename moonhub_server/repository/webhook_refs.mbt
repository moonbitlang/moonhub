///|
priv enum RefAuthor {
  User(@domain.UserId)
  DeployKey(Int64)
}

///|
// Capture outbound notifications independently of CI execution permission.
async fn record_webhook_refs(
  tx : @database.DbTransaction,
  scope : RepositoryScope,
  author : RefAuthor,
  source_key : String,
  phase : RefPhase,
  updates : Array[RefUpdate],
) -> Unit {
  let (actor_id, deploy_key_id) = match author {
    User(user) => (Some(user), None)
    DeployKey(key) => (None, Some(key))
  }
  for update in updates {
    let reference = update.reference.full_name()
    let (old_sha, new_sha) = update.change.object_ids()
    if phase is Prepared {
      ignore(
        @repo_db.prepare_webhook(
          tx,
          scope.id,
          actor_id,
          deploy_key_id,
          source_key,
          reference,
          old_sha,
          new_sha,
        ),
      )
    } else {
      ignore(
        @repo_db.finish_webhook(
          tx,
          phase.intent_state(),
          scope.id,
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
pub async fn recover_webhook_refs_locked(
  pool : @database.Database,
  scope : RepositoryScope,
  git_dir : String,
) -> Unit {
  let rows = pool.with_client(client => @repo_db.webhook_refs(client, scope.id))
  for row in rows {
    let reference : String = row.reference
    let old : String = row.old_sha
    let next : String = row.new_sha
    let id : Int64 = row.id
    let (code, output) = @gitops.merge_git_command(git_dir, [
      "rev-parse", "--verify", "--quiet", reference,
    ])
    let absent = code == 1
    let current = output.trim()
    let state = if (absent && next.iter().all(ch => ch == '0')) ||
      (code == 0 && current == next) {
      "ready"
    } else if (absent && old.iter().all(ch => ch == '0')) ||
      (code == 0 && current == old) {
      "aborted"
    } else {
      raise @domain.BadRequest(
        message="unconfirmed webhook ref update; inspect repository refs before further writes",
      )
    }
    pool.with_client(client => {
      ignore(@repo_db.recover_webhook(client, state, id))
    })
  }
}

///|
pub async fn record_deploy_key_webhook_transaction(
  pool : @database.Database,
  scope : RepositoryScope,
  key_id : Int64,
  source_key : String,
  phase : String,
  updates : String,
) -> Unit {
  guard ref_phase(source_key, phase) is Some(phase) else { return }
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @repo_db.deploy_key(tx, key_id, scope.id) is Some(_) else {
        raise @domain.Forbidden(
          message="deploy key cannot write this repository",
        )
      }
      let updates = parse_ref_updates(tx, scope.id, phase, updates)
      record_comparison_refs(tx, scope.id, source_key, phase, updates)
      record_mirror_refs(tx, scope.id, source_key, phase, updates)
      record_webhook_refs(
        tx,
        scope,
        DeployKey(key_id),
        source_key,
        phase,
        updates,
      )
    })
  })
}
