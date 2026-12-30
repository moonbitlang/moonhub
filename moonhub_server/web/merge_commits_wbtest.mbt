///|
async test "merge request HTTP routes enforce CSRF roles and current revision" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let git_dir = "\{root}/alice/demo.git"
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "feature",
        @gitops.branch_sha(git_dir, "master"),
        "source\n",
      ),
    )
    let (forbidden, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests", bob,
    )
    assert_eq(forbidden.code, 404)
    let (page, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new", alice,
    )
    assert_eq(page.code, 200)
    let token = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let form = "title=Review&source=feature&target=master"
    let (invalid, _) = @http_test.http_post_path_with_cookie(
      port, "/alice/demo/merge-requests", form, alice,
    )
    assert_eq(invalid.code, 403)
    let (created, body) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests",
      "csrf_token=\{token}&\{form}",
      alice,
    )
    assert_eq(created.code, 303, msg=body)
    let (detail, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_eq(detail.code, 200)
    assert_true(detail.headers.get("cache-control") is Some("no-store"))
    assert_true(html.contains("Review"))
    let token = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (self_review, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/review",
      "csrf_token=\{token}&version=1&decision=approved",
      alice,
    )
    assert_eq(self_review.code, 403)
    let (commented, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/review",
      "csrf_token=\{token}&version=1&decision=comment&body=%3Cscript%3Ebad%3C%2Fscript%3E",
      alice,
    )
    assert_eq(commented.code, 303)
    let (_, discussion) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_true(discussion.contains("&lt;script&gt;bad&lt;/script&gt;"))
    assert_true(!discussion.contains("<script>bad</script>"))
    let (changes, diff) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1?tab=changes", alice,
    )
    assert_eq(changes.code, 200)
    assert_true(diff.contains("data-inline-review=\"\"><pre data-patch=\"\">"))
    let (queued, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/merge",
      "csrf_token=\{token}&version=1",
      alice,
    )
    assert_eq(queued.code, 303)
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let (_, merged) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_true(merged.contains("Merged as"))
    let actor = @identity.active_user_by_name(pool, "alice")
    let credit = "data-merged-by=\"\{actor.id.to_string()}\">Merged by \{actor.display_name} (@alice)"
    assert_true(merged.contains(credit))
    let other = @identity.active_user_by_name(pool, "bob")
    @identity.update_profile(pool, actor, other.display_name, None)
    let renamed = "data-merged-by=\"\{actor.id.to_string()}\">Merged by \{other.display_name} (@alice)"
    let sha = @gitops.branch_sha(git_dir, "master")
    for
      route in [
        "merge-requests/1",
        "merge-requests?status=merged",
        "commits",
        "commit/\{sha}",
      ] {
      let (response, page) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/" + route,
        alice,
      )
      assert_eq(response.code, 200)
      assert_eq(page.split(renamed).count(), 2, msg=route)
      assert_false(page.contains("@users.noreply.moonhub.invalid"))
    }
    let source = @gitops.branch_sha(git_dir, "feature")
    let (_, page) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/commit/" + source,
      alice,
    )
    assert_true(page.contains("/merge-requests/1"))
    assert_false(page.contains("data-merged-by="))
  })
}
