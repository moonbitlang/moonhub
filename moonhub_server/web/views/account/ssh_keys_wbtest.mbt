///|
async test "users add and revoke their own SSH keys through the web UI" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let token = @http_test.settings_form_token(port, alice)
    let encoded_key = @test_support.test_ssh_public_key.replace(
      old=" ",
      new="%20",
    )
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys",
      "csrf_token=\{token}&title=Laptop&public_key=\{encoded_key}&user_id=2&user=bob",
      alice,
    )
    assert_eq(response.code, 303)
    assert_true(
      response.headers.get("location") is Some("/-/settings/ssh-keys"),
    )
    let user = @identity.active_user_by_name(pool, "alice")
    let keys = @ssh.user_ssh_keys(pool, user)
    assert_eq(keys.length(), 1)
    assert_eq(keys[0].title, "Laptop")
    assert_eq(
      @ssh.user_ssh_keys(pool, @identity.active_user_by_name(pool, "bob")).length(),
      0,
    )
    let (list, body) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/ssh-keys", alice,
    )
    assert_eq(list.code, 200)
    assert_true(body.contains("Laptop"))
    assert_true(body.contains(keys[0].fingerprint))
    assert_true(body.contains("Never"))
    assert_true(body.contains("1 active"))
    let path = "/-/settings/ssh-keys/\{keys[0].id}/revoke"
    let (confirm, confirm_body) = @http_test.http_get_path_with_cookie(
      port, path, alice,
    )
    assert_eq(confirm.code, 200)
    assert_true(confirm_body.contains("Revocation cannot be undone."))
    assert_true(
      @ssh.authorized_ssh_key(
        pool,
        @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
      )
      is Some(_),
    )
    let csrf = @http_test.extract_attr(
      confirm_body, "name=\"csrf_token\"", "value=\"",
    )
    let (revoked, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      alice,
    )
    assert_eq(revoked.code, 303)
    assert_true(
      @ssh.authorized_ssh_key(
        pool,
        @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
      )
      is None,
    )
    let (_, after) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/ssh-keys", alice,
    )
    assert_true(after.contains("0 active"))
    assert_true(after.contains("Revoked"))
    assert_true(!after.contains("aria-label=\"Revoke Laptop\""))
    let (again, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      alice,
    )
    assert_eq(again.code, 404)
  })
}

///|
async test "access token settings render grouped permissions and create combinations" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/tokens", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("<h3>Repository</h3>"))
    assert_true(body.contains("<h3>Account</h3>"))
    assert_true(body.contains("<h3>Git over HTTPS</h3>"))
    assert_true(!body.contains("permission_group_view"))
    assert_true(body.contains("name=\"permission_git_write\""))
    assert_true(body.contains("name=\"permission_read\" value=\"on\" checked"))
    assert_true(!body.contains("<select aria-label=\"Permission\""))

    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (empty_permissions, empty_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/tokens",
      "csrf_token=\{csrf}&name=NoPermissions&days=30",
      alice,
    )
    assert_eq(empty_permissions.code, 400)
    assert_true(empty_body.contains("select at least one token permission"))

    let (created, created_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/tokens",
      "csrf_token=\{csrf}&name=Combined&permission_read=on&permission_execute=on&permission_ssh=on&permission_git_write=on&days=30",
      alice,
    )
    assert_eq(created.code, 200)
    assert_true(
      created_body.contains(
        "Repository read access, CI execution, SSH keys, Git HTTPS push",
      ),
    )
    let tokens = @identity.access_tokens(
      pool,
      @identity.active_user_by_name(pool, "alice"),
    )
    assert_eq(tokens.length(), 1)
    assert_eq(
      tokens[0].permission.unwrap().encode(),
      "read,execute,ssh,git:write",
    )
  })
}

///|
async test "neither another user nor a site administrator can manage someone else's keys" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let admin = sessions.admin
    let key = @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key)
    let id = @ssh.add_ssh_key(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "Alice private title",
      key,
    )
    let path = "/-/settings/ssh-keys/\{id}/revoke"
    for cookie in [bob, admin] {
      let token = @http_test.settings_form_token(port, cookie)
      let (listed, body) = @http_test.http_get_path_with_cookie(
        port, "/-/settings/ssh-keys", cookie,
      )
      assert_eq(listed.code, 200)
      assert_true(!body.contains("Alice private title"))
      assert_true(!body.contains(key.fingerprint))
      let (confirmation, _) = @http_test.http_get_path_with_cookie(
        port, path, cookie,
      )
      assert_eq(confirmation.code, 404)
      let (denied, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{token}",
        cookie,
      )
      assert_eq(denied.code, 404)
    }
    let (allowed, _) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_eq(allowed.code, 200)
    assert_true(@ssh.authorized_ssh_key(pool, key) is Some(_))
  })
}

///|
async test "SSH key mutation rejects missing forged and different-session CSRF tokens" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let other_session = pool.with_transaction(tx => {
      @web_context.session_cookie(
        @identity.create_session_token(tx, @domain.UserId::new(1L)),
      )
    })
    let foreign = @http_test.settings_form_token(port, bob)
    let stale = @http_test.settings_form_token(port, other_session)
    let public_key = @test_support.test_ssh_public_key.replace(
      old=" ",
      new="%20",
    )
    for token in ["", "forged", foreign, stale] {
      let (response, _) = @http_test.http_post_path_with_cookie(
        port,
        "/-/settings/ssh-keys",
        "csrf_token=\{token}&title=Laptop&public_key=\{public_key}",
        alice,
      )
      assert_eq(response.code, 403)
    }
    assert_eq(
      @ssh.user_ssh_keys(pool, @identity.active_user_by_name(pool, "alice")).length(),
      0,
    )
    let id = @ssh.add_ssh_key(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "Laptop",
      @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
    )
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys/\{id}/revoke",
      "",
      alice,
    )
    assert_eq(response.code, 403)
    assert_true(
      @ssh.own_active_ssh_key(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        id,
      ).revoked_at
      is None,
    )
  })
}

///|
async test "cross-site and oversized requests cannot add SSH keys" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let token = @http_test.settings_form_token(port, alice)
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Post, "/-/settings/ssh-keys", extra_headers={
        "Cookie": "\{alice.name}=\{alice.value}",
        "Sec-Fetch-Site": "cross-site",
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode("csrf_token=\{token}"))
      .end_request()
    client.skip_response_body()
    assert_eq(response.code, 403)
    let (large, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys",
      "x".repeat(65537),
      alice,
    )
    assert_eq(large.code, 400)
    assert_eq(
      @ssh.user_ssh_keys(pool, @identity.active_user_by_name(pool, "alice")).length(),
      0,
    )
  })
}

///|
async test "invalid and duplicate keys preserve form names but never echo private keys" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let token = @http_test.settings_form_token(port, alice)
    let prefix = "csrf_token=\{token}&title=Work%20laptop&public_key="
    let (invalid, invalid_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys",
      prefix + "invalid",
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_true(invalid_body.contains("value=\"Work laptop\""))
    assert_true(invalid_body.contains("role=\"alert\""))
    let private_key = "-----BEGIN%20OPENSSH%20PRIVATE%20KEY-----%0Anever-echo-this-secret%0A-----END%20OPENSSH%20PRIVATE%20KEY-----"
    let (private_response, private_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys",
      prefix + private_key,
      alice,
    )
    assert_eq(private_response.code, 400)
    assert_true(!private_body.contains("never-echo-this-secret"))
    assert_true(!private_body.contains("BEGIN OPENSSH PRIVATE KEY"))
    let key = @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key)
    let _ = @ssh.add_ssh_key(
      pool,
      @identity.active_user_by_name(pool, "bob"),
      "Not public metadata",
      key,
    )
    let (duplicate, duplicate_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/ssh-keys",
      prefix + @test_support.test_ssh_public_key.replace(old=" ", new="%20"),
      alice,
    )
    assert_eq(duplicate.code, 400)
    assert_true(duplicate_body.contains("already registered"))
    assert_true(!duplicate_body.contains("Not public metadata"))
    assert_eq(
      @ssh.user_ssh_keys(pool, @identity.active_user_by_name(pool, "alice")).length(),
      0,
    )
  })
}

///|
async test "key names are HTML escaped in lists and revoke confirmation" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let id = @ssh.add_ssh_key(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "<img src=x onerror=alert(1)>",
      @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
    )
    for path in ["/-/settings/ssh-keys", "/-/settings/ssh-keys/\{id}/revoke"] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, path, alice,
      )
      assert_eq(response.code, 200)
      assert_true(!body.contains("<img"))
      assert_true(body.contains("&lt;img"))
    }
  })
}

///|
async test "invalid permissions do not block token management or expose stored text" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(@identity.create_access_token(pool, actor, "Broken", "read", 30))
    let id = @identity.access_tokens(pool, actor)[0].id
    ignore(@db_test.corrupt_account_token(pool, id))
    let path = "/-/settings/tokens"
    let (page, body) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_eq(page.code, 200)
    assert_true(body.contains("Invalid permissions"))
    assert_true(!body.contains("unknown-sentinel"))
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (created, html) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}&name=Replacement&permission_read=on&days=30",
      alice,
    )
    assert_eq(created.code, 200)
    assert_true(html.contains("Invalid permissions"))
    let token = @http_test.extract_attr(html, "Copy your token now", "value=\"")
    assert_eq(
      @identity.authenticate_access_token(pool, token, "read").id,
      actor.id,
    )
    let (_, refreshed) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_true(!refreshed.contains(token))
    let (revoked, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{path}/\{id}/revoke",
      "csrf_token=\{csrf}",
      alice,
    )
    assert_eq(revoked.code, 303)
    assert_true(@identity.access_tokens(pool, actor)[1].revoked_at is Some(_))
  })
}
