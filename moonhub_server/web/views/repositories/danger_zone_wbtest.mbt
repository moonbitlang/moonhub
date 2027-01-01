///|
async test "Danger Zone visibility forms update anonymous access and reject invalid or stale submissions" {
  @page_test.with_test_app(visibility_pages, (port, pool, sessions) => {
    let alice = sessions.alice
    let base = "/alice/demo/settings/danger-zone"
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, base, alice,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("currently <strong>private</strong>"))
    assert_true(body.contains("aria-label=\"Dangerous settings\""))
    assert_true(body.contains("sidebar-footer--danger"))
    let visibility = @http_test.danger_form_token(port, alice, "visibility")
    let deletion = @http_test.danger_form_token(port, alice, "delete")
    assert_true(visibility != deletion)
    for token in ["", deletion] {
      let (invalid, _) = @http_test.http_post_path_with_cookie(
        port,
        "\{base}/visibility",
        "csrf_token=\{token}&repository_id=1&previous=private&visibility=public",
        alice,
      )
      assert_eq(invalid.code, 403)
    }
    let (wrong_id, wrong_body) = @http_test.http_post_path_with_cookie(
      port,
      "\{base}/visibility",
      "csrf_token=\{visibility}&repository_id=2&previous=private&visibility=public",
      alice,
    )
    assert_eq(wrong_id.code, 400)
    assert_true(wrong_body.contains("repository has changed"))
    for
      (previous, target, anonymous_status) in [
        ("private", "public", 200),
        ("public", "private", 404),
      ] {
      let (changed, _) = @http_test.http_post_path_with_cookie(
        port,
        "\{base}/visibility",
        "csrf_token=\{visibility}&repository_id=1&previous=\{previous}&visibility=\{target}",
        alice,
      )
      assert_eq(changed.code, 303)
      assert_eq(changed.headers.get("location"), Some(base))
      let (anonymous, body) = @http.get("http://127.0.0.1:\{port}/alice/demo")
      ignore(body.text())
      assert_eq(anonymous.code, anonymous_status)
      let (stale, body) = @http_test.http_post_path_with_cookie(
        port,
        "\{base}/visibility",
        "csrf_token=\{visibility}&repository_id=1&previous=\{previous}&visibility=\{target}",
        alice,
      )
      assert_eq(stale.code, 400)
      assert_true(body.contains("visibility has changed"))
      assert_true(body.contains("Confirm visibility change"))
    }
    let actor = @identity.active_user_by_name(pool, "alice")
    assert_eq(
      @repository.repository_settings(pool, actor, {
        owner: "alice",
        name: "demo",
      }).visibility,
      "private",
    )
  })
}

///|
async test "Danger Zone permissions follow settings for owners admins members and outsiders" {
  @test_support.with_git_test_repo((root, _) => {
    @page_test.with_test_app(
      danger_zone_module,
      (port, pool, sessions) => {
        ignore(@test_support.move_demo_to_workshop(pool, root))
        let alice = sessions.alice
        let bob = sessions.bob
        let admin = sessions.admin
        let base = "/workshop/demo/settings/danger-zone"
        for cookie in [alice, admin] {
          for suffix in ["", "/visibility", "/transfer", "/delete"] {
            let (allowed, _) = @http_test.http_get_path_with_cookie(
              port,
              base + suffix,
              cookie,
            )
            assert_eq(allowed.code, 200)
          }
        }
        let (outsider, _) = @http_test.http_get_path_with_cookie(
          port, base, bob,
        )
        assert_eq(outsider.code, 404)
        @db_test.add_team_member(pool, 3L, @db_test.bob_id.0, "member")
        for suffix in ["", "/visibility", "/transfer", "/delete"] {
          let (ordinary, _) = @http_test.http_get_path_with_cookie(
            port,
            base + suffix,
            bob,
          )
          assert_eq(ordinary.code, 403)
        }
        @db_test.set_team_role(pool, 3L, @db_test.bob_id, "admin")
        let token = @http_test.danger_form_token(
          port,
          bob,
          "visibility",
          repo="workshop/demo",
        )
        let (changed, _) = @http_test.http_post_path_with_cookie(
          port,
          base + "/visibility",
          "csrf_token=\{token}&repository_id=1&previous=private&visibility=public",
          bob,
        )
        assert_eq(changed.code, 303)
        @db_test.set_team_role(pool, 3L, @db_test.bob_id, "member")
        let (revoked, _) = @http_test.http_post_path_with_cookie(
          port,
          base + "/visibility",
          "csrf_token=\{token}&repository_id=1&previous=public&visibility=private",
          bob,
        )
        assert_eq(revoked.code, 403)
      },
      repo_root=root,
    )
  })
}

///|
async test "busy repository deletion retains the confirmation page and name" {
  @page_test.with_test_app(danger_zone_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let token = @http_test.danger_form_token(port, alice, "delete")
    @db_test.seed_busy_mirror(pool)
    let (busy, body) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/danger-zone/delete",
      "csrf_token=\{token}&repository_id=1&confirmation=alice%2Fdemo",
      alice,
    )
    assert_eq(busy.code, 400)
    assert_true(body.contains("A mirror is syncing"))
    assert_true(body.contains("value=\"alice/demo\""))
    assert_true(body.contains("Delete this repository"))
  })
}

///|
async test "repository transfer has no form when the actor cannot manage another namespace" {
  @page_test.with_test_app(danger_zone_module, (port, pool, sessions) => {
    let alice = sessions.alice
    @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/danger-zone/transfer", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("You do not manage another namespace"))
    assert_false(body.contains("name=\"target_team_id\""))
  })
}
