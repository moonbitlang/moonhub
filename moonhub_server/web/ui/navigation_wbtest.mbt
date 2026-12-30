///|
async test "all shell breadcrumbs link to existing sections and identify the current destination" {
  @web_testkit.with_ssh_settings_app((port, _, _, _, admin) => {
    for
      (path, current, destinations) in [
        ("/", "Repositories", ["/", "/"]),
        ("/-/teams", "Teams", ["/", "/-/teams"]),
        ("/-/notifications", "Inbox", ["/", "/-/notifications"]),
        ("/alice", "Alice", ["/", "/alice"]),
        (
          "/workshop?tab=members",
          "Members",
          ["/-/teams", "/workshop", "/workshop?tab=members"],
        ),
        (
          "/workshop?tab=invitations",
          "Invitations",
          ["/-/teams", "/workshop", "/workshop?tab=invitations"],
        ),
        ("/alice/demo", "demo", ["/alice"]),
        ("/alice/demo/tree/master", "demo", ["/alice", "/alice/demo"]),
        (
          "/alice/demo/issues",
          "Issues",
          ["/alice", "/alice/demo", "/alice/demo/issues"],
        ),
        (
          "/alice/demo/commits",
          "Commits",
          ["/alice", "/alice/demo", "/alice/demo/commits"],
        ),
        (
          "/alice/demo/merge-requests",
          "Pull requests",
          ["/alice", "/alice/demo", "/alice/demo/merge-requests"],
        ),
        (
          "/alice/demo/pipelines",
          "Actions",
          ["/alice", "/alice/demo", "/alice/demo/pipelines"],
        ),
        (
          "/alice/demo/pipelines?tab=variables",
          "Actions",
          ["/alice", "/alice/demo", "/alice/demo/pipelines"],
        ),
        ("/alice/demo/settings/branches", "Branch protection", ["/alice/demo"]),
        (
          "/alice/demo/settings/deploy-keys",
          "Deploy keys",
          ["/alice/demo", "/alice/demo/settings/deploy-keys"],
        ),
        (
          "/alice/demo/settings/webhooks",
          "Webhooks",
          ["/alice/demo", "/alice/demo/settings/webhooks"],
        ),
        ("/-/settings/profile", "Profile", ["/-/settings/profile"]),
        (
          "/-/settings/ssh-keys",
          "SSH keys",
          ["/-/settings/profile", "/-/settings/ssh-keys"],
        ),
        (
          "/-/settings/tokens",
          "Access tokens",
          ["/-/settings/profile", "/-/settings/tokens"],
        ),
        (
          "/-/change-password",
          "Password",
          ["/-/settings/profile", "/-/change-password"],
        ),
        ("/-/admin/settings/ssh", "SSH access", ["/-/admin/settings/ssh"]),
        (
          "/-/admin/settings/mail",
          "Email delivery",
          ["/-/admin/settings/ssh", "/-/admin/settings/mail"],
        ),
        (
          "/-/admin/settings/metrics",
          "Performance",
          ["/-/admin/settings/ssh", "/-/admin/settings/metrics"],
        ),
        (
          "/-/admin/pipelines/providers",
          "Pipeline providers",
          ["/-/admin/settings/ssh", "/-/admin/pipelines/providers"],
        ),
      ] {
      let (response, html) = @web_testkit.http_get_path_with_cookie(
        port, path, admin,
      )
      assert_eq(response.code, 200, msg=path)
      let trail = html.split("aria-label=\"Breadcrumb\"><ol>").collect()[1]
      let trail = trail[:trail.find("</nav>").unwrap()]
      if path == "/alice/demo/settings/branches" {
        assert_true(trail.contains("aria-current=\"page\">\{current}</span>"))
        assert_true(
          trail.contains("<span class=\"breadcrumb-label\">Settings</span>"),
        )
        assert_eq(trail.split("href=").count(), 2)
      } else if path == "/alice/demo" {
        assert_true(trail.contains("aria-current=\"page\">\{current}</span>"))
        assert_eq(trail.split("<li>").count(), 3)
        assert_false(html.contains("class=\"brand-label\""))
        assert_true(html.contains("href=\"/\" aria-label=\"moonhub home\""))
      } else if path == "/alice/demo/tree/master" {
        assert_true(trail.contains("title=\"\{current}\">\{current}</a>"))
        assert_eq(trail.split("<li>").count(), 3)
      } else {
        assert_true(
          trail.contains("aria-current=\"page\">\{current}</a>"),
          msg=path,
        )
      }
      assert_eq(
        trail.split("aria-current=").count(),
        if path == "/alice/demo/tree/master" {
          1
        } else {
          2
        },
        msg=path,
      )
      for href in destinations {
        assert_true(
          trail.contains("href=\"\{href}\""),
          msg=path + " -> " + href,
        )
        let (target, _) = @web_testkit.http_get_path_with_cookie(
          port, href, admin,
        )
        assert_eq(target.code, 200, msg=href)
      }
    }
  })
}

///|
async test "workspace shell selects the team view and keeps private actions authorized" {
  @web_testkit.with_ssh_settings_app((port, _, alice, bob, _) => {
    for tab in ["repositories", "members", "invitations"] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port,
        "/workshop?tab=\{tab}",
        alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("id=\"app-sidebar\""))
      assert_true(body.contains("id=\"main-content\""))
      let label = match tab {
        "repositories" => "Team repositories"
        "members" => "Members"
        _ => "Invitations"
      }
      assert_true(body.contains("title=\"\{label}\" aria-current=\"page\""))
      assert_true(!body.contains("aria-label=\"Site settings\""))
      assert_true(!body.contains(alice.value))
    }
    let (bad, _) = @web_testkit.http_get_path_with_cookie(
      port, "/workshop?tab=unknown", alice,
    )
    assert_eq(bad.code, 400)
    let (denied, body) = @web_testkit.http_get_path_with_cookie(
      port, "/workshop?tab=members", bob,
    )
    assert_eq(denied.code, 403)
    assert_true(!body.contains("id=\"team-members\""))
  })
}

///|
async test "repository sidebar matches the current page and hides management for members" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, _) => {
    {
      let _ = @db_test.add_bob_to_alice(pool)
    }
    for
      (suffix, label) in [
        ("/issues", "All issues"),
        ("/merge-requests", "Pull requests"),
        ("/settings/branches", "Branch protection"),
      ] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port,
        "/alice/demo\{suffix}",
        alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("title=\"\{label}\" aria-current=\"page\""))
      assert_true(body.contains("href=\"/alice/demo/settings/branches\""))
      assert_true(!body.contains("class=\"tabs\""))
      assert_true(body.contains("aria-label=\"Repository\""))
      assert_false(body.contains("class=\"nav-group-label\">Repository</p>"))
      assert_false(body.contains("class=\"brand-label\""))
    }
    for
      (suffix, title, action) in [
        ("/issues", "Issues", "New issue"),
        ("/merge-requests", "Pull requests", "New pull request"),
        ("/pipelines", "Actions", "Run workflow"),
      ] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port,
        "/alice/demo" + suffix,
        alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("<h1>\{title}</h1>"))
      assert_true(body.contains(">\{action}</a>"))
      assert_false(body.contains("class=\"page-subtitle\">alice/demo"))
      assert_true(body.contains("aria-label=\"Repository sections\""))
      assert_false(body.contains("class=\"nav-group-label\">Repository</p>"))
    }
    for
      suffix in [
        "", "/tree/master/src", "/blob/master/src/main.mbt", "/commits", "/pipelines?tab=variables",
      ] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port,
        "/alice/demo" + suffix,
        alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("workspace-shell--full-width"))
      for
        removed in [
          "id=\"app-sidebar\"", " data-sidebar-open", " data-sidebar-collapse", "Switch workspace",
        ] {
        assert_true(!body.contains(removed), msg=suffix + removed)
      }
    }
    let (response, body) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo", bob,
    )
    assert_eq(response.code, 200)
    assert_true(!body.contains("href=\"/alice/demo/settings/branches\""))
  })
}

///|
async test "site administrators reach site settings from the global drawer" {
  @web_testkit.with_ssh_settings_app((port, _, alice, _, admin) => {
    for
      path in [
        "/", "/-/teams", "/workshop", "/alice/demo", "/-/settings/profile", "/-/settings/ssh-keys",
        "/-/change-password",
      ] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port, path, admin,
      )
      assert_eq(response.code, 200, msg=path)
      assert_true(body.contains("aria-label=\"Site settings\""), msg=path)
      assert_true(
        body.contains("aria-label=\"Site settings\" title=\"Site settings\""),
        msg=path,
      )
      let administration = body
        .split("<p class=\"nav-group-label\">Administration</p>")
        .collect()[1]
      assert_true(
        administration[:administration.find("</a>").unwrap()].contains(
          "href=\"/-/admin/settings/ssh\"",
        ),
        msg=path,
      )
    }
    let (settings, settings_body) = @web_testkit.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", admin,
    )
    assert_eq(settings.code, 200)
    // The site settings scope and global drawer each keep an Administration group.
    assert_eq(
      settings_body
      .split("<p class=\"nav-group-label\">Administration</p>")
      .to_array()
      .length(),
      3,
    )
    let (member_page, member_body) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo", alice,
    )
    assert_eq(member_page.code, 200)
    assert_true(!member_body.contains("aria-label=\"Site settings\""))
    assert_true(!member_body.contains("Administration"))
  })
}

///|
async test "invalid invitation forms retain entered values in the invitations view" {
  @web_testkit.with_ssh_settings_app((port, _, alice, _, _) => {
    let (response, body) = @web_testkit.http_post_path_with_cookie(
      port, "/workshop/-/invitations", "email=guest@example.com&name_key=INVALID&display_name=%3CGuest%3E&role=admin",
      alice,
    )
    assert_eq(response.code, 400)
    assert_true(body.contains("title=\"Invitations\" aria-current=\"page\""))
    assert_true(body.contains("value=\"guest@example.com\""))
    assert_true(body.contains("value=\"admin\" selected"))
    assert_true(body.contains("role=\"alert\""))
    let (missing, missing_body) = @web_testkit.http_post_path_with_cookie(
      port, "/workshop/-/invitations", "email=guest@example.com&name_key=guest&role=member",
      alice,
    )
    assert_eq(missing.code, 400)
    assert_true(missing_body.contains("value=\"guest@example.com\""))
    assert_true(
      missing_body.contains(
        "No active account matches this email address or username.",
      ),
    )
  })
}

///|
async test "successful invitation submission returns to its list with distinct acceptance and delivery states" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, _) => {
    ignore(@db_test.set_bob_address(pool))
    let (response, _) = @web_testkit.http_post_path_with_cookie(
      port, "/workshop/-/invitations", "email=bob@example.com", alice,
    )
    assert_eq(response.code, 303)
    assert_true(
      response.headers.get("location")
      is Some("/workshop?tab=invitations&notice=invited"),
    )
    let (page, body) = @web_testkit.http_get_path_with_cookie(
      port, "/workshop?tab=invitations&notice=invited", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("Invitation created."))
    assert_true(
      body.contains(
        "data-state=\"sent\" data-tone=\"pending\">Awaiting acceptance",
      ),
    )
    assert_true(body.contains("data-delivery=\"pending\">Queued"))
  })
}

///|
async test "anonymous homepage sets data-ui-enhanced before first paint to prevent filter-bar CLS" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, _) => {
    let (response, html) = @web_testkit.http_get_path(port, "/")
    assert_eq(response.code, 200)
    assert_true(
      html.contains(
        "id=\"sidebar-preference\">document.documentElement.dataset.uiEnhanced='true';try{if(false&&localStorage.getItem('moonhub.sidebar')==='collapsed')",
      ),
      msg=html,
    )
    assert_true(html.contains("data-filter-control"), msg=html)
    assert_true(html.contains(">1 repository</span>"))
    assert_true(
      html.contains(
        "onerror=\"document.documentElement.removeAttribute(&#39;data-ui-enhanced&#39;);document.documentElement.removeAttribute(&#39;data-sidebar-collapsed&#39;)\"",
      ),
      msg=html,
    )
    ignore(@db_test.make_repository_public(pool))
    let (plural_res, plural_html) = @web_testkit.http_get_path(port, "/")
    assert_eq(plural_res.code, 200)
    assert_true(plural_html.contains(">2 repositories</span>"))
  })
}
