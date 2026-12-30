///|
async test "production browser hides unregistered and unauthorized repositories" {
  with_production_test_app((_, port, pool) => {
    let key = @identity.hash_password("sshBrowserPassword")
    {
      let _ = @db_test.seed_browser_user(pool, key)
      let _ = @db_test.seed_browser_team(pool)
      let _ = @db_test.seed_browser_repository(pool)
    }
    let cookie = @http_test.login_test_user(
      port, "ssh_browser", "sshBrowserPassword",
    )
    let (index_response, index) = @http_test.http_get_path_with_cookie(
      port, "/", cookie,
    )
    assert_eq(index_response.code, 200)
    assert_true(!index.contains("alice/demo"))
    let (denied, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(denied.code, 404)
    {
      let _ = @db_test.publish_repositories(pool)
    }
    let (allowed, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(allowed.code, 200)
    {
      let _ = @db_test.delete_repositories(pool)
    }
    let (unregistered, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(unregistered.code, 404)
  })
}
