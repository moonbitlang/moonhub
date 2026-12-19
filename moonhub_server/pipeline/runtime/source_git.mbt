///|
pub async fn Coordinator::source_runtime(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.ExecutionRequest,
) -> @protocol.ApiRuntime {
  check_version(request.version)
  self.authenticate_attempt(id, token)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let attempt = live_attempt(
        tx.reader(),
        id,
        request.execution_id,
        (self.clock)(),
      )
      guard attempt.job().permissions.allows(Source) else {
        raise @domain.Forbidden(message="job permissions deny contents access")
      }
      if @queries.git_token(tx, id) is Some(old) {
        return { token: old.value, }
      }
      let token = @identity.random_hex(32)
      ignore(@queries.insert_git_token(tx, id, token))
      { token, }
    })
  })
}

///|
async fn source_pull_request_head(
  tx : @database.DbReadSnapshot,
  run_id : RunId,
) -> String? {
  @queries.source_revision(tx, run_id).map(row => row.source_sha)
}

///|
async fn Coordinator::source_git_snapshot(
  self : Coordinator,
  id : AttemptId,
  token : String,
  repo : @domain.RepoId,
  requested_commit : String?,
) -> (@domain.RepositoryId, String, String, String?) {
  check_token(token)
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      guard @queries.git_execution(tx, id, token) is Some(credential) else {
        raise @domain.Unauthorized(message="invalid Git source credential")
      }
      let attempt = live_attempt(
        tx,
        id,
        credential.execution_id,
        (self.clock)(),
      )
      guard attempt.owner_name == repo.owner &&
        attempt.repo_name == repo.name &&
        attempt.job().permissions.allows(Source) else {
        raise @domain.Forbidden(
          message="Git source is outside the authorized snapshot",
        )
      }
      let run = @queries.git_context(tx, attempt.run_id)
      let saved : @workflow.RunContext? = run.context
      let tag = run_event_ref(saved, "")
      let pr_head = if saved is Some({ event_name: "pull_request", .. }) {
        source_pull_request_head(tx, attempt.run_id)
      } else {
        None
      }
      let sha = requested_commit.unwrap_or(attempt.commit_sha)
      guard sha == attempt.commit_sha || pr_head == Some(sha) else {
        raise @domain.Forbidden(
          message="Git source is outside the authorized snapshot",
        )
      }
      (
        attempt.repository_id,
        sha,
        if tag.has_prefix("refs/tags/") {
          tag
        } else {
          ""
        },
        if sha == attempt.commit_sha {
          pr_head
        } else {
          Some(attempt.commit_sha)
        },
      )
    })
  })
}

///|
/// Each Git request gets a view containing the pinned snapshot and its event tag.
/// The shared repository supplies read-only objects while the view owns all refs.
pub async fn Coordinator::with_source_git(
  self : Coordinator,
  root : String,
  id : AttemptId,
  token : String,
  repo : @domain.RepoId,
  requested_commit : String?,
  use_view : async (
    String,
    String,
    String?,
    Map[String, String],
    async () -> Unit,
  ) -> Unit,
) -> Unit {
  let snapshot = self.source_git_snapshot(id, token, repo, requested_commit)
  let (repository_id, sha, tag, other_commit) = snapshot
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.BadRequest(message="invalid source commit")
  }
  let check = () => {
    guard self.source_git_snapshot(id, token, repo, requested_commit) ==
      snapshot else {
      raise @domain.Forbidden(message="Git source changed")
    }
  }
  let lifetime = @repository.repository_reader_lock(root, repository_id)
  defer lifetime.close()
  check()
  let git_dir = @repository.resolve_repository_dir(root, repo)
  validate_archive_tree(git_dir, sha)
  let view = @fs.tmpdir(prefix="moonhub-source-git-")
  defer @async.protect_from_cancel(() => @fs.rmdir(view, recursive=true))
  prepare_source_archive_repository(git_dir, sha, view)
  @fs.write_file(view + "/shallow", sha + "\n", permission=0o600)
  let env = archive_git_env(git_dir)
  run_source_git(
    "set the pinned source ref",
    ["--git-dir", view, "update-ref", "refs/heads/moonhub-source", sha],
    env,
  )
  if !tag.is_empty() {
    run_source_git(
      "set the pinned source tag",
      ["--git-dir", view, "update-ref", tag, sha],
      env,
    )
  }
  check()
  use_view(view, sha, other_commit, env, check)
}
