///|
async test "repository collaborators settings UI enforces CSRF, RBAC, and maintainer access" {
  @page_test.with_test_app(collaborators_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let alice_user = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.require_collaborator_manager(pool, alice_user, repo)
    // Non-collaborator bob cannot view collaborators settings
    let (denied, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/collaborators", bob,
    )
    assert_eq(denied.code, 404)
    // Owner views empty collaborators page
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/collaborators", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("No external collaborators."))
    assert_true(body.contains("/alice/demo/settings/collaborators"))
    // Missing CSRF is rejected
    let (no_csrf, _) = @http_test.http_post_path_with_cookie(
      port, "/alice/demo/settings/collaborators", "username=bob&role=read", alice,
    )
    assert_eq(no_csrf.code, 403)
    // Add bob as read collaborator
    let alice_csrf = @web_context.form_csrf_token(
      alice.value,
      "collaborators:\{scope.id}",
    )
    let (added, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/collaborators",
      "csrf_token=\{alice_csrf}&username=bob&role=read",
      alice,
    )
    assert_eq(added.code, 303)
    assert_eq(
      added.headers.get("location"),
      Some("/alice/demo/settings/collaborators?notice=saved"),
    )
    // Read collaborator bob gets 403 on collaborators settings
    let (read_denied, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/collaborators", bob,
    )
    assert_eq(read_denied.code, 403)
    // Promote bob to maintain collaborator
    let (promoted, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/collaborators",
      "csrf_token=\{alice_csrf}&username=bob&role=maintain",
      alice,
    )
    assert_eq(promoted.code, 303)
    // Maintainer bob can now view collaborators settings
    let (maint_page, maint_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/collaborators", bob,
    )
    assert_eq(maint_page.code, 200)
    assert_true(maint_body.contains("bob"))
    assert_true(maint_body.contains("value=\"maintain\" selected"))
    // Nonexistent user returns 404 inline error
    let (missing, missing_body) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/collaborators",
      "csrf_token=\{alice_csrf}&username=nobody&role=read",
      alice,
    )
    assert_eq(missing.code, 404)
    assert_true(missing_body.contains("user not found"))
    // Owner removes bob
    let (removed, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/collaborators/bob/remove",
      "csrf_token=\{alice_csrf}",
      alice,
    )
    assert_eq(removed.code, 303)
    assert_eq(
      removed.headers.get("location"),
      Some("/alice/demo/settings/collaborators?notice=removed"),
    )
    let (after_remove, after_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/collaborators", alice,
    )
    assert_eq(after_remove.code, 200)
    assert_true(after_body.contains("No external collaborators."))
  })
}
