///|
async test "browser merge forms confirm closing directives with the displayed metadata version" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let number = @collaboration.create_issue(
      pool,
      scope,
      actor,
      "Browser closure",
      "",
      None,
    )
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "closing",
        @gitops.branch_sha(dir, "master"),
        "fix\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Fix",
      "Closes #\{number}",
      "closing",
      "master",
      false,
    )
    let (_, posted) = review_fixture(pool, scope)
    let base = "/alice/demo/merge-requests/\{mr.number}"
    let (_, html) = @http_test.http_get_path_with_cookie(port, base, cookie)
    let merge_start = html.find("action=\"\{base}/merge\"").unwrap()
    let merge_form = html[merge_start:].split_once("</form>").unwrap().0.to_owned()
    assert_true(merge_form.contains("name=\"edit_version\" value=\"1\""))
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    @collaboration.edit_merge_request(
      pool,
      scope,
      actor,
      mr,
      Edit(mr.title, "Fixes #\{number}"),
    )
    let (stale, _) = @http_test.http_post_path_with_cookie(
      port,
      base + "/merge",
      "csrf_token=\{csrf}&\{posted}&edit_version=1",
      cookie,
    )
    assert_eq(stale.code, 409)
    assert_eq(@collaboration.require_issue(pool, scope, number).status, "open")
    let (queued, _) = @http_test.http_post_path_with_cookie(
      port,
      base + "/merge",
      "csrf_token=\{csrf}&\{posted}&edit_version=2",
      cookie,
    )
    assert_eq(queued.code, 303)
    assert_true(@collaboration.run_next_merge_job(pool, root))
    assert_eq(
      @collaboration.require_issue(pool, scope, number).status,
      "closed",
    )
  })
}
