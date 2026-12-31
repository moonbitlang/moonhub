///|
async test "anonymous diff requests are concurrency-isolated from authenticated reviewers" {
  let saturated = @async.Semaphore(1)
  saturated.acquire()
  defer saturated.release()
  let isolated_app = @page_test.pages(
    Module(ctx => {
      ctx.provide(@web_context.tree_history_key, @gitops.TreeHistory::new())
      ctx.provide(
        @web_context.git_https_origin_key,
        ctx
        .config()
        .get_custom(@web_context.git_https_origin_key)
        .unwrap_or(None),
      )
      ctx.use_(@repo_test.diff_services)
      ctx.use_(@repo_test.release_service)
      ctx.use_(index_module)
      register_repo_browser(ctx, anon_diff_slots=saturated)
    }),
  )
  @repo_test.with_repository_test_app(isolated_app, (port, pool, root, sessions) => {
    let pub_repo : @domain.RepoId = { owner: "alice", name: "pub-diff", }
    @repository.create_managed_repository(pool, root, pub_repo, "public", false)
    let sha = @test_support.workflow_commit(
      pub_repo.git_dir(root),
      @test_support.single_job_workflow,
    )
    let (anon_status, anon_body) = @http_test.http_get_path(
      port,
      "/alice/pub-diff/commit/\{sha}/diff/files",
    )
    assert_eq(anon_status.code, 503)
    assert_eq(anon_status.headers.get("retry-after"), Some("5"))
    assert_true(anon_body.contains("Anonymous diff capacity reached"))

    // Authenticated reviewer bypasses the anonymous diff pool and succeeds immediately.
    let (auth_status, auth_body) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/pub-diff/commit/\{sha}/diff/files",
      sessions.alice,
    )
    assert_eq(auth_status.code, 200, msg=auth_body)
    assert_true(auth_body.contains("manifest"))
  })
}
