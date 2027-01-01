///|
async test "branch self approval forms enforce CSRF, manager permission and current policy" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let owner = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, owner, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "self",
        @gitops.branch_sha(dir, "master"),
        "source",
      ),
    )
    ignore(@db_test.add_bob_to_alice(pool))
    let settings = "/alice/demo/settings/branches"
    let (_, page) = @http_test.http_get_path_with_cookie(port, settings, alice)
    assert_true(page.contains("name=\"allow_self_approval\">"))
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let fields = "branch=master&approvals=1&allow_self_approval=on&check_policy=strict"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, settings, fields, alice).0.code,
      403,
    )
    assert_true(@collaboration.branch_rules(pool, scope).is_empty())
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        settings,
        "csrf_token=\{csrf}&\{fields}",
        alice,
      ).0.code,
      303,
    )
    let (_, saved) = @http_test.http_get_path_with_cookie(port, settings, alice)
    assert_true(saved.contains("Author approval allowed"))
    assert_true(saved.contains("value=\"strict\" selected"))
    assert_true(saved.contains("name=\"allow_self_approval\" checked"))
    assert_eq(
      @http_test.http_get_path_with_cookie(port, settings, bob).0.code,
      403,
    )
    let (_, create) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new", bob,
    )
    let token = @http_test.extract_attr(
      create, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        settings,
        "csrf_token=\{token}&branch=master&approvals=0",
        bob,
      ).0.code,
      403,
    )
    assert_true(@collaboration.branch_rules(pool, scope)[0].allow_self_approval)
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        "/alice/demo/merge-requests",
        "csrf_token=\{token}&title=Self&source=self&target=master",
        bob,
      ).0.code,
      303,
    )
    let (_, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/1"
    let (_, enabled) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      bob,
    )
    assert_true(enabled.contains("<option value=\"approved\">Approve</option>"))
    assert_false(enabled.contains("cannot approve it yourself"))
    assert_false(enabled.contains("Request changes</option>"))
    assert_true(
      enabled.contains("<option value=\"withdrawn\">Withdraw review</option>"),
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/review",
        "csrf_token=\{token}&\{posted}&decision=approved",
        bob,
      ).0.code,
      303,
    )
    let (_, approved) = @http_test.http_get_path_with_cookie(port, detail, bob)
    assert_true(approved.contains("1 approval · 1 required"))
    assert_true(approved.contains("No conflicts"))
    assert_true(approved.contains(">Ready to merge</h3>"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/review",
        "csrf_token=\{token}&\{posted}&decision=withdrawn&body=Rechecking",
        bob,
      ).0.code,
      303,
    )
    let (_, withdrawn) = @http_test.http_get_path_with_cookie(port, detail, bob)
    assert_true(withdrawn.contains("0 approvals · 1 required"))
    assert_false(withdrawn.contains(">Ready to merge</h3>"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/review",
        "csrf_token=\{token}&\{posted}&decision=approved",
        bob,
      ).0.code,
      303,
    )
    let (_, reapproved) = @http_test.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_true(reapproved.contains("1 approval · 1 required"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/merge",
        "csrf_token=\{token}&\{posted}&edit_version=1",
        bob,
      ).0.code,
      403,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        settings,
        "csrf_token=\{csrf}&branch=master&approvals=1",
        alice,
      ).0.code,
      303,
    )
    let (_, disabled) = @http_test.http_get_path_with_cookie(port, detail, bob)
    assert_true(disabled.contains("cannot approve it yourself"))
    assert_false(
      disabled.contains("<option value=\"approved\">Approve</option>"),
    )
    assert_false(
      disabled.contains("<option value=\"withdrawn\">Withdraw review</option>"),
    )
    assert_true(disabled.contains("0 approvals · 1 required"))
    for decision in ["approved", "withdrawn"] {
      assert_eq(
        @http_test.http_post_path_with_cookie(
          port,
          detail + "/review",
          "csrf_token=\{token}&\{posted}&decision=\{decision}",
          bob,
        ).0.code,
        403,
      )
    }
  })
}
