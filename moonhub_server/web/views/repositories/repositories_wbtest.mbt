///|
async test "concurrent creation reserves a name once and never reinitializes existing data" {
  @repo_test.with_repository_test_app(@page_test.pages(management_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let csrf = @http_test.repository_test_token(port, "alice", alice)
    let results = @async.all([
      () => {
        @http_test.http_post_path_with_cookie(
          port,
          "/alice/-/repositories",
          "csrf_token=\{csrf}&name=unique",
          alice,
        )
      },
      () => {
        @http_test.http_post_path_with_cookie(
          port,
          "/alice/-/repositories",
          "csrf_token=\{csrf}&name=unique",
          alice,
        )
      },
    ])
    assert_true(
      (results[0].0.code == 303 && results[1].0.code == 400) ||
      (results[1].0.code == 303 && results[0].0.code == 400),
    )
    let head = @fs.read_file("\{root}/alice/demo.git/HEAD").text()
    let (duplicate, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/repositories",
      "csrf_token=\{csrf}&name=demo",
      alice,
    )
    assert_eq(duplicate.code, 400)
    assert_eq(@fs.read_file("\{root}/alice/demo.git/HEAD").text(), head)
    assert_true(@repository.run_next_repository_job(pool, root, None))
    assert_true(!@repository.run_next_repository_job(pool, root, None))
  })
}

///|
async test "failed jobs can be discarded and permissions are rechecked before execution" {
  @repo_test.with_repository_test_app(@page_test.pages(management_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let alice = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let repo = @repository.enqueue_repository(
      pool, root, alice, team, "failed", "private", "",
    )
    {
      let _ = @db_test.remove_alice_membership(pool)
    }
    assert_true(@repository.run_next_repository_job(pool, root, None))
    assert_eq(
      @repository.require_repository_job(pool, team, repo.name).status,
      "failed",
    )
    assert_true(!@fs.exists(repo.git_dir(root)))
    {
      let _ = @db_test.restore_alice_membership(pool)
    }
    let (confirmation, body) = @http_test.http_get_path_with_cookie(
      port, "/workshop/-/repositories/failed/discard", alice_cookie,
    )
    assert_eq(confirmation.code, 200)
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (discarded, _) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/repositories/failed/discard",
      "csrf_token=\{csrf}",
      alice_cookie,
    )
    assert_eq(discarded.code, 303)
    ignore(
      @repository.enqueue_repository(
        pool, root, alice, team, "failed", "private", "",
      ),
    )
    assert_true(@repository.run_next_repository_job(pool, root, None))
  })
}
