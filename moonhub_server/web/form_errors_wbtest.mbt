///|
async test "legacy repository and merge diagnostics are never rendered" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "alice").unwrap()
    let repo = @repository.enqueue_repository(
      pool, root, actor, team, "failed", "private", "",
    )
    {
      let _ = @db_test.fail_import_job(
        pool, @http_test.private_error_test_detail,
      )
    }
    for suffix in ["status", "discard"] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/-/repositories/\{repo.name}/\{suffix}",
        cookie,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains(@domain.repository_error_message))
      assert_true(!body.contains("private-diagnostic-sentinel"))
    }
    assert_eq(
      @repository.require_repository_job(pool, team, "failed").last_error,
      Some(@http_test.private_error_test_detail),
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let git_dir = repo.git_dir(root)
    let parent = @gitops.branch_sha(git_dir, "master")
    ignore(
      @test_support.merge_test_commit(git_dir, "feature", parent, "feature\n"),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, actor, "Failure audit", "", "feature", "master", false,
    )
    pool.with_transaction(tx => {
      let _ = @db_test.seed_failed_merge(
        tx,
        mr.id,
        actor.id,
        mr.range_activity_id,
        @http_test.private_error_test_detail,
      )
      let _ = @db_test.block_revision(
        tx,
        @http_test.private_error_test_detail,
        mr.id,
      )
      let _ = @db_test.seed_error_activity(
        tx,
        mr.id,
        actor.id,
        @http_test.private_error_test_detail,
        mr.range_activity_id,
      )
    })
    let (response, body) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{mr.number}",
      cookie,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains(@domain.merge_error_message))
    assert_true(!body.contains("private-diagnostic-sentinel"))
    assert_true(!body.contains("password_hash"))
    assert_eq(
      @collaboration.current_comparison(
        @collaboration.require_merge_request(pool, scope, mr.number),
      ).block_reason,
      @domain.merge_error_message,
    )
  })
}

///|
async test "all form entry points reject oversized or invalid UTF8 bodies safely" {
  @web_testkit.with_server(app_module, (port, _, sessions) => {
    let admin = sessions.admin
    for
      path in [
        "/-/login", "/-/change-password", "/-/teams", "/workshop/-/invitations",
      ] {
      for
        (body, message) in [
          (Bytes::make(65537, b'x'), "form is too large"),
          (b"\xff", "invalid form encoding"),
        ] {
        let client = @http.ClientConnection("http://127.0.0.1:\{port}")
        defer client.close()
        let response = client
          ..request(Post, path, extra_headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": "\{admin.name}=\{admin.value}",
          })
          ..write(body)
          .end_request()
        let html = client.text.read_all()
        assert_eq(response.code, 400, msg=path)
        assert_true(html.contains(message), msg=path)
      }
    }
  })
}
