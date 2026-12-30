///|
async test "retarget form enforces CSRF preserves errors and shows each revision target" {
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
    let dir = repo.git_dir(root)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref",
        "refs/heads/release",
        @gitops.branch_sha(dir, "master"),
      ]),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "master"),
        "source\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Retarget", "", "feature", "master", false,
    )
    let path = "/alice/demo/merge-requests/" + mr.number.to_string()
    let (_, html) = @http_test.http_get_path_with_cookie(
      port,
      path + "?edit=header",
      cookie,
    )
    assert_true(html.contains("Target branch"))
    assert_true(html.contains("aria-describedby=\"mr-target-notice\""))
    let token = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (denied, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "target=release&edit_version=1",
      cookie,
    )
    assert_eq(denied.code, 403)
    let (invalid, error) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=missing&edit_version=1",
      cookie,
    )
    assert_eq(invalid.code, 400)
    assert_true(error.contains("role=\"alert\""))
    assert_true(error.contains("value=\"missing\" selected"))
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).version,
      1L,
    )
    let (body_saved, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-body?tab=discussion&version=1",
      "csrf_token=\{token}&description=%23+Body+heading&edit_version=1",
      cookie,
    )
    assert_eq(body_saved.code, 303)
    let (stale, stale_html) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-header?tab=discussion&version=1",
      "csrf_token=\{token}&title=Retained+title&target=release&edit_version=1",
      cookie,
    )
    assert_eq(stale.code, 400)
    assert_true(stale_html.contains("merge request changed"))
    assert_true(stale_html.contains("value=\"Retained title\""))
    assert_true(stale_html.contains("value=\"release\" selected"))
    let after_body = @collaboration.require_merge_request(
      pool,
      scope,
      mr.number,
    )
    assert_eq(after_body.title, "Retarget")
    assert_eq(after_body.description, "# Body heading")
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-header",
      "csrf_token=\{token}&title=Retained+title&target=release&edit_version=2",
      cookie,
    )
    assert_eq(saved.code, 303)
    let (_, latest) = @http_test.http_get_path_with_cookie(port, path, cookie)
    assert_true(
      latest.contains(
        "href=\"/alice/demo?rev=refs/heads/release\"><code>release</code></a>",
      ),
    )
    assert_true(latest.contains("Changed target branch from"))
    assert_true(latest.contains("Retained title"))
    assert_true(latest.contains("Body heading"))
    let (_, old) = @http_test.http_get_path_with_cookie(
      port,
      path + "?version=1",
      cookie,
    )
    assert_true(
      old.contains(
        "href=\"/alice/demo?rev=refs/heads/master\"><code>master</code></a>",
      ),
    )
    assert_false(old.contains("action=\"\{path}/retarget\""))
    let (cleared, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-body?tab=discussion&version=2",
      "csrf_token=\{token}&description=&edit_version=3",
      cookie,
    )
    assert_eq(cleared.code, 303)
    let updated = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(updated.title, "Retained title")
    assert_eq(updated.description, "")
    assert_eq(updated.version, 2L)
  })
}
