///|
async test "revealing invitation credentials requires an active admin session and scoped CSRF token" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    let id = @web_testkit.seed_legacy_invitation_credentials(pool)
    let path = "/workshop/-/invitations/\{id}/credentials"
    let csrf = @web_context.form_csrf_token(
      admin.value,
      "invitation-credentials:3",
    )
    for
      token in [
        "",
        "invalid",
        @web_context.form_csrf_token(alice.value, "invitation-credentials:3"),
        @web_context.form_csrf_token(admin.value, "invitation-credentials:2"),
        @web_context.form_csrf_token(admin.value, "ssh-key-settings"),
      ] {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{token}",
        admin,
      )
      assert_eq(response.code, 403)
      assert_true(!body.contains("One-time password:"))
    }
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let cross_site = client
      ..request(Post, path, extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
        "Cookie": "\{admin.name}=\{admin.value}",
        "Sec-Fetch-Site": "cross-site",
      })
      ..write(@utf8.encode("csrf_token=\{csrf}"))
      .end_request()
    assert_eq(cross_site.code, 403)
    assert_true(!client.text.read_all().contains("One-time password:"))
    let (get, body) = @http_test.http_get_path_with_cookie(port, path, admin)
    assert_true(get.code != 200)
    assert_true(!body.contains("One-time password:"))
    let (anonymous, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      @web_context.session_cookie("invalid-session"),
    )
    assert_eq(anonymous.code, 303)
    assert_true(anonymous.headers.get("location") is Some("/-/login"))
    let invitation_cookie = pool.with_transaction(tx => {
      @web_context.session_cookie(
        @identity.create_invitation_session_token(tx, id),
      )
    })
    let (invited, _) = @http_test.http_post_path_with_cookie(
      port, path, "", invitation_cookie,
    )
    assert_eq(invited.code, 303)
    assert_true(invited.headers.get("location") is Some("/-/change-password"))
    @db_test.set_site_admin(pool, @db_test.admin_id, false)
    let (demoted, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(demoted.code, 403)
    {
      let _ = @db_test.disable_site_admin(pool)
    }
    let (disabled, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(disabled.code, 303)
    assert_true(disabled.headers.get("location") is Some("/-/login"))
  })
}

///|
async test "invitation credentials reject mismatched teams and unavailable invitations" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let admin = sessions.admin
    let id = @web_testkit.seed_legacy_invitation_credentials(pool)
    for
      (name, team_id, invitation_id) in [("bob", 2L, id), ("alice", 1L, 99999L)] {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        "/\{name}/-/invitations/\{invitation_id}/credentials",
        "csrf_token=\{@web_context.form_csrf_token(admin.value, "invitation-credentials:\{team_id}")}",
        admin,
      )
      assert_eq(response.code, 404)
      assert_true(!body.contains("One-time password:"))
    }
    for state in ["accepted", "revoked", "expired", "elapsed", "missing-email"] {
      {
        let _ = @db_test.set_invitation_expiry(
          pool,
          if state == "elapsed" || state == "missing-email" {
            "sent"
          } else {
            state
          },
          if state == "elapsed" {
            "-1 second"
          } else {
            "+7 days"
          },
          id,
        )
        if state == "missing-email" {
          let _ = @db_test.delete_invitation_mail(pool, id)
        }
      }
      let path = "/workshop/-/invitations/\{id}/credentials"
      let (_, listed) = @http_test.http_get_path_with_cookie(
        port, "/workshop", admin,
      )
      assert_true(!listed.contains(path), msg=state)
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{@web_context.form_csrf_token(admin.value, "invitation-credentials:3")}",
        admin,
      )
      assert_eq(response.code, 404, msg=state)
      assert_true(!body.contains("One-time password:"))
    }
  })
}

///|
async test "invitation detail uses the latest invitation email and escapes all mail content" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let admin = sessions.admin
    let actor = @identity.active_user_by_name(pool, "admin")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let id = @web_testkit.seed_legacy_invitation_credentials(pool)
    let original = @identity.invitation_credentials(pool, actor, team.id, id).body
    {
      let _ = @db_test.seed_sent_invitation_mail(
        pool,
        id,
        original + "\n</pre><script>mail</script>",
      )
    }
    let (response, body) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations/\{id}/credentials",
      "csrf_token=\{@web_context.form_csrf_token(admin.value, "invitation-credentials:3")}",
      admin,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains(original))
    assert_true(body.contains("&lt;img src=x&gt;"))
    assert_true(body.contains("&lt;/pre&gt;&lt;script&gt;mail&lt;/script&gt;"))
    assert_true(body.contains(@domain.email_delivery_error_message))
    assert_true(!body.contains("&lt;script&gt;error&lt;/script&gt;"))
    assert_true(!body.contains("<img src=x>"))
    assert_true(!body.contains("<script>"))
    assert_true(!body.contains("Unrelated secret"))
  })
}
