///|
async test "team repository pages show the same ready public repositories to signed-out and signed-in non-members" {
  let root = @fs.tmpdir(prefix="moonhub-team-public-")
  defer @fs.remove(root, recursive=true)
  @page_test.with_test_app(namespace_module, repo_root=root, (
    port,
    pool,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    ignore(@db_test.seed_org_repositories(pool))
    ignore(@db_test.set_private_member_email(pool))
    let alice_u = @identity.active_user_by_name(pool, "alice")
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    // Leave an unready public repository in the team so readiness filtering is covered.
    ignore(
      @repository.enqueue_repository(
        pool, root, alice_u, workshop, "org-pending", "public", "",
      ),
    )
    // Seed a pending invitation so non-disclosure of invitations is exercised too.
    ignore(
      @identity.invite_team_member(pool, alice_u, workshop, "bob", "member"),
    )

    let assert_public_team_listing = (body : String, label : String) => {
      assert_true(body.contains("href=\"/workshop/org-public\""), msg=label)
      assert_true(!body.contains("/workshop/org-private"), msg=label)
      assert_true(!body.contains("/workshop/org-pending"), msg=label)
      assert_true(!body.contains("/workshop/-/repositories/new"), msg=label)
      assert_true(!body.contains("/workshop/-/repositories/import"), msg=label)
      assert_true(!body.contains("id=\"team-members\""), msg=label)
      assert_true(!body.contains("id=\"team-invitations\""), msg=label)
      assert_true(!body.contains(">Members<"), msg=label)
      assert_true(!body.contains(">Invitations<"), msg=label)
      assert_true(!body.contains("private-member@example.com"), msg=label)
      assert_true(!body.contains("Awaiting acceptance"), msg=label)
    }

    for path in ["/workshop", "/workshop?tab=repositories"] {
      let (anon_res, anon_body) = @http_test.http_get_path(port, path)
      assert_eq(anon_res.code, 200, msg="anon " + path)
      assert_public_team_listing(anon_body, "anon " + path)

      let (bob_res, bob_body) = @http_test.http_get_path_with_cookie(
        port, path, bob,
      )
      assert_eq(bob_res.code, 200, msg="bob " + path)
      assert_public_team_listing(bob_body, "bob " + path)
      // Organization team sidebar uses the team icon and "Public repositories" subtitle, not personal copy.
      assert_true(
        bob_body.contains(
          "<span class=\"context-icon\"><span class=\"ui-icon\" data-icon=\"users\" aria-hidden=\"true\"></span></span><span class=\"context-text\"><strong>Workshop</strong><span>Public repositories</span></span>",
        ),
        msg="bob sidebar " + path,
      )
      assert_true(
        !bob_body.contains("Personal repositories"),
        msg="bob " + path,
      )
    }

    // Personal namespaces keep the personal icon and subtitle for signed-in visitors.
    let (personal_res, personal_body) = @http_test.http_get_path_with_cookie(
      port, "/alice", bob,
    )
    assert_eq(personal_res.code, 200)
    assert_true(
      personal_body.contains(
        "<span class=\"context-icon\"><span class=\"ui-icon\" data-icon=\"user\" aria-hidden=\"true\"></span></span><span class=\"context-text\"><strong>Alice</strong><span>Personal repositories</span></span>",
      ),
    )

    // SPA breadcrumb navigation for a signed-in non-member also succeeds with the filtered list.
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let spa_res = client
      ..request(Get, "/workshop", extra_headers={
        "Cookie": "\{bob.name}=\{bob.value}",
        "Accept": "application/vnd.moonhub.page+json",
      })
      .end_request()
    assert_eq(spa_res.code, 200)
    assert_eq(
      spa_res.headers.get("content-type"),
      Some("application/vnd.moonhub.page+json"),
    )
    let spa_body = client.text.read_all()
    assert_true(spa_body.contains("/workshop/org-public"))
    assert_true(!spa_body.contains("/workshop/org-private"))
    assert_true(!spa_body.contains("/workshop/org-pending"))
    assert_true(!spa_body.contains("private-member@example.com"))

    // Restricted tabs stay inaccessible to both signed-out and signed-in non-members.
    for path in ["/workshop?tab=members", "/workshop?tab=invitations"] {
      let (anon_denied, _) = @http_test.http_get_path(port, path)
      assert_eq(anon_denied.code, 303, msg="anon " + path)
      assert_eq(
        anon_denied.headers.get("location"),
        Some("/-/login"),
        msg="anon " + path,
      )

      let (bob_denied, bob_denied_body) = @http_test.http_get_path_with_cookie(
        port, path, bob,
      )
      assert_eq(bob_denied.code, 403, msg="bob " + path)
      assert_true(
        bob_denied_body.contains("team access required"),
        msg="bob " + path,
      )
      assert_true(
        !bob_denied_body.contains("id=\"team-members\""),
        msg="bob " + path,
      )
      assert_true(
        !bob_denied_body.contains("id=\"team-invitations\""),
        msg="bob " + path,
      )
      assert_true(
        !bob_denied_body.contains("private-member@example.com"),
        msg="bob " + path,
      )
      assert_true(
        !bob_denied_body.contains("/workshop/org-private"),
        msg="bob " + path,
      )
    }

    // Invalid tabs still fail closed with 400 for signed-in non-members.
    let (bad_tab, _) = @http_test.http_get_path_with_cookie(
      port, "/workshop?tab=unknown", bob,
    )
    assert_eq(bad_tab.code, 400)

    // Team members continue to see the full team view with private and pending repositories.
    let (member_res, member_body) = @http_test.http_get_path_with_cookie(
      port, "/workshop", alice,
    )
    assert_eq(member_res.code, 200)
    assert_true(member_body.contains("href=\"/workshop/org-public\""))
    assert_true(member_body.contains("href=\"/workshop/org-private\""))
    assert_true(
      member_body.contains("/workshop/-/repositories/org-pending/status"),
    )
    assert_true(member_body.contains("id=\"team-members\""))
    assert_true(member_body.contains("id=\"team-invitations\""))
  })
}
