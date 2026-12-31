///|
async test "queued inline diff leaves ordinary HTTP requests and repository writes available" {
  let worker = "../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"
  let executor = @gitops.DiffExecutor::new(worker~)
  @repo_test.with_repository_test_app(
    native_test_module,
    (port, pool, root, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "slow diff", "write", 1,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(
        dir, "feature", base, "changed\n",
      )
      let _ = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Queued", "", "feature", "master", false,
      )
      let manifest = executor.manifest(dir, base, head, object_mode=RawObjects)
      let file = manifest.files
        .iter()
        .find_first(f => f.new_path == "README.md")
        .unwrap()
      let reference = @gitops.DiffExecutor::new(worker~).file(
        dir,
        manifest,
        file.id,
        @gitops.diff_options(mode="line", context_lines=23),
        object_mode=RawObjects,
      )
      let document = reference.document.unwrap()
      let body : Json = {
        "base_sha": base,
        "head_sha": head,
        "target": "master",
        "path": "README.md",
        "side": "new",
        "start_line": "1",
        "end_line": "1",
        "body": "Queued comment",
        "document_id": reference.document_id,
        "file_id": file.id,
        "hunk_id": document.sections[0].hunks[0].id,
        "mode": "line",
        "ignore_comments": false,
        "ignore_tests": false,
        "context_lines": "23",
      }
      executor.slots.acquire()
      let mut held = true
      defer (if held { executor.slots.release() })
      @async.with_task_group(group => {
        let pending = group.spawn(() => {
          @http_test.api_request(
            port,
            "/repos/alice/demo/mrs/1/inline-comment",
            token,
            Some(body),
            prefix="/-/api/v1",
          )
        })
        @async.sleep(50)
        assert_true(pending.try_wait() is None)
        let (status, _) = @http_test.api_request(
          port,
          "/user",
          token,
          None,
          prefix="/-/api/v1",
        )
        assert_eq(status, 200)
        @async.with_timeout(500, () => {
          @repository.with_repository_write(pool, root, actor, scope, (_, _) => {
            ()
          })
        })
        assert_true(pending.try_wait() is None)
        held = false
        executor.slots.release()
        let (status, _) = pending.wait()
        assert_eq(status, 200)
      })
    },
    diff_executor=executor,
  )
}
