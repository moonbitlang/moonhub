///|
pub async fn pipeline_push_enabled(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Bool {
  let scope = repository_scope(pool, actor, repo)
  pool.with_client(client => @repo_db.push_enabled(client, scope.id))
}

///|
pub async fn set_pipeline_push_enabled(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  enabled : Bool,
) -> Unit {
  let scope = repository_scope(pool, actor, repo)
  with_repository_write(pool, root, actor, scope, (scope, _) => {
    guard @identity.can_manage_team(pool, actor, scope.team_id) else {
      raise @domain.Forbidden(message="repository owner or admin required")
    }
    pool.with_client(client => {
      client.with_transaction(tx => {
        ignore(@repo_db.set_push(tx, enabled, scope.id))
        @repo_db.record_audit(
          tx,
          scope.id,
          actor.id,
          "pipeline_push",
          enabled.to_string(),
        )
      })
    })
  })
}

///|
// Called by Git's trusted reference-transaction hook while the SSH parent owns
// the repository write lock. Prepared intents precede Git's reference commit.
pub async fn record_received_transaction(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  source_key : String,
  phase : String,
  updates : String,
  workflow_events~ : Bool = true,
) -> Unit {
  let scope = repository_scope(pool, actor, repo)
  guard ref_phase(source_key, phase) is Some(phase) else { return }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let updates = parse_ref_updates(tx, scope.id, phase, updates)
      record_comparison_refs(tx, scope.id, source_key, phase, updates)
      record_mirror_refs(tx, scope.id, source_key, phase, updates)
      record_webhook_refs(tx, scope, User(actor.id), source_key, phase, updates)
      let enabled : Bool = @repo_db.requires_push(tx, scope.id)
      for update in updates {
        match update.change {
          Delete(_) => continue
          Create(_) | Update(_, _) => ()
        }
        let reference = update.reference.full_name()
        let (old_sha, new_sha) = update.change.object_ids()
        if phase is Prepared {
          if !enabled || !workflow_events {
            continue
          }
          // Automatic execution does not broaden the existing manager-only run policy.
          guard @identity.can_manage_team_tx(tx, actor, scope.team_id) else {
            continue
          }
          ignore(
            @repo_db.prepare_ref(
              tx,
              scope.id,
              actor.id,
              source_key,
              reference,
              old_sha,
              new_sha,
            ),
          )
        } else {
          ignore(
            @repo_db.finish_ref(
              tx,
              if phase is Committed {
                "committed"
              } else {
                "aborted"
              },
              scope.id,
              source_key,
              reference,
              old_sha,
              new_sha,
            ),
          )
        }
      }
    })
  })
}

///|
// The merge receipt already pins the result, including after a server crash.
pub async fn record_merged_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  merge_id : Int64,
  branch : String,
  sha : String,
  previous~ : String = "",
) -> Unit {
  request_comparisons_for_ref(tx, repository_id, BranchName(branch))
  ignore(
    @repo_db.merged_ref(
      tx,
      actor_id,
      "merge:" + merge_id.to_string(),
      "refs/heads/" + branch,
      previous,
      sha,
      "refs/moonhub/merges/" + merge_id.to_string(),
      repository_id,
    ),
  )
}

///|
pub async fn recover_ref_events_locked(
  pool : @database.Database,
  scope : RepositoryScope,
  git_dir : String,
) -> Unit {
  recover_comparison_refs_locked(pool, scope)
  recover_mirror_refs_locked(pool, scope, git_dir)
  recover_webhook_refs_locked(pool, scope, git_dir)
  recover_pipeline_ref_events_locked(pool, scope, git_dir)
}

///|
/// Confirm and pin event receipts before workflow and MR check authorization.
pub async fn recover_pipeline_ref_events_locked(
  pool : @database.Database,
  scope : RepositoryScope,
  git_dir : String,
) -> Unit {
  let rows = pool.with_client(client => @repo_db.ref_events(client, scope.id))
  for row in rows {
    let id : Int64 = row.id
    let sha : String = row.new_sha
    if (row.state : String) == "prepared" {
      let reference : String = row.reference
      let (code, value) = @gitops.merge_git_command(git_dir, [
        "rev-parse", "--verify", "--quiet", reference,
      ])
      let current = value.trim().to_owned()
      let old : String = row.old_sha
      if (code == 1 && old.iter().all(ch => ch == '0')) ||
        (code == 0 && current == old) {
        pool.with_client(client => ignore(@repo_db.abort_ref(client, id)))
        continue
      }
      guard code == 0 && current == sha else {
        raise @domain.BadRequest(
          message="unconfirmed push event; inspect repository refs before further writes",
        )
      }
    }
    let pin = "refs/moonhub/push-events/" + id.to_string()
    let old : String = row.old_sha
    let reference : String = row.reference
    if reference.has_prefix("refs/heads/") &&
      @gitops.valid_commit_sha(old) &&
      !old.iter().all(ch => ch == '0') {
      // Force pushes can orphan the previous tip needed for path filters.
      // Pin both inputs before detaching workflow discovery from this lock.
      let (code, _) = @gitops.merge_git_command(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input="update \{pin} \{sha}\nupdate refs/moonhub/push-bases/\{id} \{old}\n",
      )
      if code != 0 {
        ignore(
          @gitops.merge_git(git_dir, ["update-ref", "--no-deref", pin, sha]),
        )
      }
    } else {
      ignore(@gitops.merge_git(git_dir, ["update-ref", "--no-deref", pin, sha]))
    }
    pool.with_client(client => ignore(@repo_db.pin_ref(client, pin, id)))
  }
}
