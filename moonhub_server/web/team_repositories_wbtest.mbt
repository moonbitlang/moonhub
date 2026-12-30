///|
async test "team owners create private repositories without exposing partially prepared data" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice_cookie = sessions.alice
    let csrf = @http_test.repository_test_token(port, "alice", alice_cookie)
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/repositories",
      "csrf_token=\{csrf}&name=new-repo&visibility=private&team=bob",
      alice_cookie,
    )
    assert_eq(response.code, 303)
    assert_true(
      response.headers.get("location")
      is Some("/alice/-/repositories/new-repo/status"),
    )
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "new-repo", }
    assert_true(!@fs.exists(repo.git_dir(root)))
    assert_true(
      !@repository.can_access_repository(pool, alice, repo, @repository.Read),
    )
    let (pending, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/-/repositories/new-repo/status", alice_cookie,
    )
    assert_eq(pending.code, 200)
    assert_true(pending.headers.get("refresh") is Some("2"))
    assert_true(@repository.run_next_repository_job(pool, root, None))
    assert_true(
      @repository.can_access_repository(pool, alice, repo, @repository.Write),
    )
    assert_eq(@gitops.default_ref(repo.git_dir(root)), "main")
    let (ready, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/-/repositories/new-repo/status", alice_cookie,
    )
    assert_eq(ready.code, 303)
    assert_true(ready.headers.get("location") is Some("/alice/new-repo"))
    let (team_response, team_body) = @http_test.http_get_path_with_cookie(
      port, "/alice", alice_cookie,
    )
    assert_eq(team_response.code, 200)
    assert_true(team_body.contains("New repository"))
    assert_true(team_body.contains("/alice/new-repo"))
    assert_true(!@repository.run_next_repository_job(pool, root, None))
  })
}

///|
async test "team repository creation denies outsiders ordinary members and forged CSRF tokens" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let csrf = @http_test.repository_test_token(port, "alice", alice)
    let (outsider, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/repositories",
      "csrf_token=\{csrf}&name=stolen",
      bob,
    )
    assert_eq(outsider.code, 403)
    {
      let _ = @db_test.add_bob_to_alice(pool)
    }
    let (member_response, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/-/repositories/new", bob,
    )
    assert_eq(member_response.code, 403)
    let (missing, _) = @http_test.http_post_path_with_cookie(
      port, "/alice/-/repositories", "name=invalid", alice,
    )
    assert_eq(missing.code, 403)
    let settings_csrf = @http_test.settings_form_token(port, alice)
    let (wrong_scope, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/repositories",
      "csrf_token=\{settings_csrf}&name=invalid",
      alice,
    )
    assert_eq(wrong_scope.code, 403)
    let (unconfigured, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/repositories/import",
      "csrf_token=\{csrf}&name=imported&source_url=git@source.example:repo.git",
      alice,
    )
    assert_eq(unconfigured.code, 400)
  })
}
