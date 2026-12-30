///|
async test "repository deletion validates names cascades data and rejects forms after same-name recreation" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let base = "/alice/demo/settings/danger-zone"
    let deletion = @http_test.danger_form_token(port, alice, "delete")
    let visibility = @http_test.danger_form_token(port, alice, "visibility")
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let key = @ssh.add_repository_deploy_key(
      pool,
      actor,
      repo,
      "Deletion test",
      @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
    )
    for token in ["", visibility] {
      let (invalid, _) = @http_test.http_post_path_with_cookie(
        port,
        base + "/delete",
        "csrf_token=\{token}&repository_id=1&confirmation=alice%2Fdemo",
        alice,
      )
      assert_eq(invalid.code, 403)
    }
    let (wrong, body) = @http_test.http_post_path_with_cookie(
      port,
      base + "/delete",
      "csrf_token=\{deletion}&repository_id=1&confirmation=alice%2FDemo",
      alice,
    )
    assert_eq(wrong.code, 400)
    assert_true(body.contains("value=\"alice/Demo\""))
    assert_true(body.contains("Enter the full repository name exactly"))
    @db_test.seed_deleted_repository_data(pool)
    let (deleted, _) = @http_test.http_post_path_with_cookie(
      port,
      base + "/delete",
      "csrf_token=\{deletion}&repository_id=1&confirmation=alice%2Fdemo",
      alice,
    )
    assert_eq(deleted.code, 303)
    assert_eq(deleted.headers.get("location"), Some("/alice"))
    for path in ["/alice/demo", base, base + "/delete", "/alice/demo/issues/1"] {
      let (missing, _) = @http_test.http_get_path_with_cookie(port, path, alice)
      assert_eq(missing.code, 404)
    }
    {
      for table in ["issue", "merge_request", "branch_rule", "attachment"] {
        assert_true(@db_test.repository_child_count(pool, table) == 0)
      }
      let revoked = @db_test.deleted_deploy_key(pool, key)
      assert_true((revoked.repository_id : Int64?) is None)
      assert_true((revoked.revoked_at : String?) is Some(_))
      assert_eq(@db_test.attachment_garbage_count(pool), 1)
    }
    @repository.cleanup_deleted_repositories(pool, root)
    @repository.create_managed_repository(pool, root, repo, "private", false)
    for
      (action, token, extra) in [
        ("delete", deletion, "confirmation=alice%2Fdemo"),
        ("visibility", visibility, "previous=private&visibility=public"),
      ] {
      let (stale, _) = @http_test.http_post_path_with_cookie(
        port,
        base + "/" + action,
        "csrf_token=\{token}&repository_id=1&\{extra}",
        alice,
      )
      assert_eq(stale.code, 403)
    }
    assert_eq(
      @repository.repository_settings(pool, actor, repo).visibility,
      "private",
    )
  })
}

///|
async test "repository transfer form restricts destinations and preserves data at the new URL" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let base = "/alice/demo/settings/danger-zone"
    let path = base + "/transfer"
    let (settings, body) = @http_test.http_get_path_with_cookie(
      port, base, alice,
    )
    assert_eq(settings.code, 200)
    assert_true(body.contains("href=\"\{path}\">Transfer repository"))
    let (page, body) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_eq(page.code, 200)
    assert_eq(page.headers.get("cache-control"), Some("no-store"))
    assert_true(body.contains("<option value=\"3\">workshop</option>"))
    assert_false(body.contains("<option value=\"2\">bob</option>"))
    assert_false(body.contains("<option value=\"1\">alice</option>"))
    let transfer = @http_test.extract_attr(
      body, "name=\"csrf_token\"", "value=\"",
    )
    let deletion = @http_test.danger_form_token(port, alice, "delete")
    for token in ["", deletion] {
      let (denied, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{token}&repository_id=1&target_team_id=3&confirmation=alice%2Fdemo",
        alice,
      )
      assert_eq(denied.code, 403)
    }
    for (team, status) in [(1, 400), (2, 403), (4, 403)] {
      let (denied, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{transfer}&repository_id=1&target_team_id=\{team}&confirmation=alice%2Fdemo",
        alice,
      )
      assert_eq(denied.code, status)
    }
    let (invalid, body) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{transfer}&repository_id=1&target_team_id=3&confirmation=alice%2FDemo",
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_true(body.contains("Enter the full repository name exactly"))
    assert_true(body.contains("value=\"alice/Demo\""))
    assert_true(
      body.contains("<option value=\"3\" selected=\"\">workshop</option>"),
    )
    @db_test.grant_demo_access(pool)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let form = "csrf_token=\{transfer}&repository_id=1&target_team_id=3&confirmation=alice%2Fdemo"
    let (moved, _) = @http_test.http_post_path_with_cookie(
      port, path, form, alice,
    )
    assert_eq(moved.code, 303)
    assert_eq(moved.headers.get("location"), Some("/workshop/demo"))
    for old in ["/alice/demo", "/alice/demo/issues/1", path] {
      let (missing, _) = @http_test.http_get_path_with_cookie(port, old, alice)
      assert_eq(missing.code, 404)
    }
    let (issue, body) = @http_test.http_get_path_with_cookie(
      port, "/workshop/demo/issues/1", bob,
    )
    assert_eq(issue.code, 200)
    assert_true(body.contains("Transferred issue"))
    let (anonymous, body) = @http.get("http://127.0.0.1:\{port}/workshop/demo")
    ignore(body.text())
    assert_eq(anonymous.code, 404)
    @repository.create_managed_repository(pool, root, repo, "private", false)
    let (stale, _) = @http_test.http_post_path_with_cookie(
      port, path, form, alice,
    )
    assert_eq(stale.code, 403)
  })
}
