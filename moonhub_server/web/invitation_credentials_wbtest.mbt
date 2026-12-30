///|
async test "only site administrators can reveal invitation emails without exposing them in lists" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let admin = sessions.admin
    let actor = @identity.active_user_by_name(pool, "admin")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let id = @web_testkit.seed_legacy_invitation_credentials(pool)
    let path = "/workshop/-/invitations/\{id}/credentials"
    let email = @identity.invitation_credentials(pool, actor, team.id, id)
    for cookie in [alice, admin] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, "/workshop", cookie,
      )
      assert_eq(response.code, 200)
      assert_true(response.headers.get("cache-control") is Some("no-store"))
      assert_true(!body.contains("One-time password:"))
      assert_true(!body.contains(email.body))
      assert_eq(body.contains(path), cookie.value == admin.value)
    }
    for role in ["owner", "admin", "member"] {
      @db_test.set_team_role(pool, 3L, @db_test.alice_id, role)
      let (_, listed) = @http_test.http_get_path_with_cookie(
        port, "/workshop", alice,
      )
      assert_true(!listed.contains(path))
      let (denied, body) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{@web_context.form_csrf_token(alice.value, "invitation-credentials:3")}",
        alice,
      )
      assert_eq(denied.code, 403)
      assert_true(!body.contains(email.body))
    }
    let (denied, _) = @http_test.http_post_path_with_cookie(port, path, "", bob)
    assert_eq(denied.code, 403)
    try
      @identity.invitation_credentials(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        team.id,
        id,
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("team member read invitation credentials")
    }
    let (_, listed) = @http_test.http_get_path_with_cookie(
      port, "/workshop", admin,
    )
    let csrf = @http_test.extract_attr(listed, "action=\"\{path}\"", "value=\"")
    for status in ["pending", "failed", "sent"] {
      {
        let _ = @db_test.set_invitation_delivery(pool, status, id)
      }
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{csrf}",
        admin,
      )
      assert_eq(response.code, 200)
      assert_true(response.headers.get("cache-control") is Some("no-store"))
      assert_true(response.headers.get("x-frame-options") is Some("DENY"))
      assert_true(
        response.headers.get("referrer-policy") is Some("same-origin"),
      )
      assert_true(body.contains(email.body))
      assert_true(body.contains(email.email))
      assert_true(body.contains(email.expires_at))
      assert_true(body.contains("<dd>\{status}</dd>"))
    }
    assert_eq(
      @identity.invitation_credentials(pool, actor, team.id, id).body,
      email.body,
    )
    let marker = "One-time password: "
    let start = email.body.find(marker).unwrap() + marker.length()
    let end = start + email.body[start:].find("\n").unwrap()
    let password = email.body[start:end].to_owned()
    let guest_cookie = @http_test.login_test_user(port, "guest", password)
    let code = @db_test.seed_registration_code(pool)
    let (accepted, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/change-password",
      "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123&registration_code=\{code}",
      guest_cookie,
    )
    assert_eq(accepted.code, 303)
    assert_true(@identity.authenticate_user(pool, "guest", password) is None)
    let (unavailable, body) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(unavailable.code, 404)
    assert_true(!body.contains(password))
  })
}
