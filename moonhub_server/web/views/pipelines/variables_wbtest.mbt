///|
async test "variable pages protect changes and display escaped readable values" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let base = "/alice/demo/settings/variables"
    let (empty, html) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_eq(empty.code, 200)
    assert_eq(empty.headers.get("cache-control"), Some("no-store"))
    assert_true(html.contains("No repository variables"))
    assert_eq(@http_test.http_get_path_with_cookie(port, base, bob).0.code, 404)
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let (invalid, retry) = @http_test.http_post_path_with_cookie(
      port,
      base,
      "name=0INVALID&value=%3Cnew%3E&version=0&csrf_token=" + csrf,
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_eq(invalid.headers.get("cache-control"), Some("no-store"))
    assert_true(retry.contains("&lt;new&gt;"))
    let fields = "name=region&value=%3Cscript%3E%26hello%3C%2Fscript%3E&version=0"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, fields, alice).0.code,
      403,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base,
        fields + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    let (_, listing) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_true(listing.contains("REGION"))
    assert_true(listing.contains("&lt;script&gt;&amp;hello&lt;/script&gt;"))
    assert_false(listing.contains("<script>&hello</script>"))
    let (_, edit) = @http_test.http_get_path_with_cookie(
      port,
      base + "/REGION/edit",
      alice,
    )
    assert_true(edit.contains("&lt;script&gt;&amp;hello&lt;/script&gt;"))
    let version = @http_test.extract_attr(edit, "name=\"version\"", "value=\"")
    let (invalid_version, retry) = @http_test.http_post_path_with_cookie(
      port,
      base + "/REGION",
      "value=%3Cdraft%3E&version=bad&csrf_token=" + csrf,
      alice,
    )
    assert_eq(invalid_version.code, 400)
    assert_true(retry.contains("&lt;draft&gt;"))
    assert_eq(
      @http_test.extract_attr(retry, "name=\"version\"", "value=\""),
      version,
    )
    let (stale, rejected) = @http_test.http_post_path_with_cookie(
      port,
      base + "/REGION",
      "value=%3Cnew%3E&version=0&csrf_token=" + csrf,
      alice,
    )
    assert_eq(stale.code, 409)
    assert_false(rejected.contains("&lt;new&gt;"))
    assert_true(rejected.contains("&lt;script&gt;&amp;hello&lt;/script&gt;"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/REGION",
        "value=&version=" + version + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    let (_, deletion) = @http_test.http_get_path_with_cookie(
      port,
      base + "/REGION/delete",
      alice,
    )
    assert_true(deletion.contains("Existing run snapshots"))
    let latest = @http_test.extract_attr(
      deletion, "name=\"version\"", "value=\"",
    )
    let (stale_delete, current) = @http_test.http_post_path_with_cookie(
      port,
      base + "/REGION/delete",
      "version=" + version + "&csrf_token=" + csrf,
      alice,
    )
    assert_eq(stale_delete.code, 409)
    assert_true(current.contains("Variable changed or was deleted."))
    assert_true(current.contains("Edit REGION"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/REGION/delete",
        "version=" + latest + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    assert_true(
      @runtime.list_variables(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        { owner: "alice", name: "demo", },
      ).is_empty(),
    )
  })
}

///|
async test "variable readers can view values but cannot manage them" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let actor = @identity.active_user_by_name(pool, "alice")
    let _ = @runtime.save_variable(
      pool,
      actor,
      { owner: "alice", name: "demo", },
      "REGION",
      "readable",
      0L,
    )
    ignore(@db_test.grant_variable_access(pool))
    let base = "/alice/demo/settings/variables"
    let (response, html) = @http_test.http_get_path_with_cookie(port, base, bob)
    assert_eq(response.code, 200)
    assert_true(html.contains("readable"))
    assert_false(html.contains("Add variable"))
    assert_false(html.contains("Edit variable"))
    assert_eq(
      @http_test.http_get_path_with_cookie(port, base + "/new", bob).0.code,
      403,
    )
    assert_eq(
      @http_test.http_get_path_with_cookie(port, base + "/REGION/edit", bob).0.code,
      403,
    )
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base,
        "name=OTHER&value=no&version=0&csrf_token=" + csrf,
        bob,
      ).0.code,
      403,
    )
  })
}

///|
async test "Actions variables are read-only and use repository read access" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let base = "/alice/demo/pipelines"
    let path = base + "?tab=variables"
    let (empty, empty_html) = @http_test.http_get_path_with_cookie(
      port, path, alice,
    )
    assert_eq(empty.code, 200)
    assert_true(empty_html.contains(">No repository variables.</p>"))
    let actor = @identity.active_user_by_name(pool, "alice")
    let first_lines = "\n<script>&hello</script>\n  "
    let long_line = "x".repeat(49152 - first_lines.length() - 1)
    let value = first_lines + long_line + "\n"
    let _ = @runtime.save_variable(
      pool,
      actor,
      { owner: "alice", name: "demo", },
      "DEPLOY_REGION",
      value,
      0L,
    )
    let (denied, denied_html) = @http_test.http_get_path_with_cookie(
      port, path, bob,
    )
    assert_eq(denied.code, 404)
    assert_false(denied_html.contains("DEPLOY_REGION"))
    ignore(@db_test.make_repository_public(pool))
    let (guest, _) = @http_test.http_get_path(port, path)
    assert_eq(guest.code, 303)
    assert_eq(guest.headers.get("location"), Some("/-/login"))
    for (cookie, manager) in [(bob, false), (alice, true)] {
      let (response, html) = @http_test.http_get_path_with_cookie(
        port, path, cookie,
      )
      assert_eq(response.code, 200)
      assert_eq(response.headers.get("cache-control"), Some("no-store"))
      assert_true(html.contains("<h2>DEPLOY_REGION</h2>"))
      assert_true(
        html.contains(
          "<code>\n&lt;script&gt;&amp;hello&lt;/script&gt;\n  " +
          long_line +
          "\n</code>",
        ),
      )
      assert_true(html.contains("<dt>Updated</dt><dd><time datetime=\""))
      assert_false(html.contains("<script>&hello</script>"))
      assert_eq(html.contains("Manage variables"), manager)
      if manager {
        assert_true(
          html.contains(
            "href=\"/alice/demo/settings/variables\">Manage variables</a>",
          ),
        )
      }
      assert_false(html.contains("Add variable"))
      assert_false(html.contains("Edit variable"))
      assert_false(html.contains("Delete DEPLOY_REGION"))
    }
    for tab in ["runs", "events", "settings"] {
      let (response, html) = @http_test.http_get_path_with_cookie(
        port,
        base + "?tab=" + tab,
        alice,
      )
      assert_eq(response.code, 200)
      assert_false(html.contains("DEPLOY_REGION"))
    }
  })
}

///|
async test "variable forms accept maximum URL-encoded UTF8 values and reject one byte over" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let base = "/alice/demo/settings/variables"
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let value = "%E6%96%87".repeat(16384)
    let fields = "name=TEXT&value=" + value + "&version=0&csrf_token=" + csrf
    assert_true(fields.length() > 65536)
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, fields, alice).0.code,
      303,
    )
    let variables = @runtime.list_variables(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      { owner: "alice", name: "demo", },
    )
    assert_eq(variables[0].value, "文".repeat(16384))
    let (_, edit) = @http_test.http_get_path_with_cookie(
      port,
      base + "/TEXT/edit",
      alice,
    )
    let version = @http_test.extract_attr(edit, "name=\"version\"", "value=\"")
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/TEXT",
        "value=" + value + "x&version=" + version + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      400,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base,
        "name=BIG&value=" + "x".repeat(163840) + "&version=0&csrf_token=" + csrf,
        alice,
      ).0.code,
      400,
    )
  })
}

///|
async test "variable browser mutations reject cross-site and unauthenticated submissions" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let base = "/alice/demo/settings/variables"
    assert_eq(@http_test.http_get_path(port, base).0.code, 303)
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let fields = "name=REGION&value=test&version=0&csrf_token=" + csrf
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let denied = client
      ..request(Post, base, extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
        "Cookie": "\{alice.name}=\{alice.value}",
        "Sec-Fetch-Site": "cross-site",
      })
      ..write(@utf8.encode(fields))
      .end_request()
    assert_eq(denied.code, 403)
    ignore(client.read_all())
    let anonymous = client
      ..request(Post, base, extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode(fields))
      .end_request()
    assert_eq(anonymous.code, 303)
    ignore(client.read_all())
    assert_true(
      @runtime.list_variables(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        { owner: "alice", name: "demo", },
      ).is_empty(),
    )
  })
}
