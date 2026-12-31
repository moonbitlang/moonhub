///|
async test "profile time zones persist in sessions and invalid submissions preserve both fields" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let token = @http_test.profile_form_token(port, alice)
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&display_name=Alice&time_zone=Asia%2FKathmandu",
      alice,
    )
    assert_eq(saved.code, 303)
    let (_, page) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile", alice,
    )
    assert_true(page.contains("data-time-zone=\"Asia/Kathmandu\""))
    assert_true(page.contains("value=\"Asia/Kathmandu\" selected=\"\""))
    let (_, foreign_page) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile", bob,
    )
    assert_true(foreign_page.contains("data-time-zone=\"\""))
    let (invalid, error_page) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&display_name=Unsaved&time_zone=Unknown%2FZone",
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_true(error_page.contains("Choose a valid display time zone."))
    assert_true(error_page.contains("value=\"Unsaved\""))
    assert_true(error_page.contains("value=\"Unknown/Zone\" selected=\"\""))
    let user = @identity.active_user_by_name(pool, "alice")
    assert_eq(@identity.user_profile(pool, user).display_name, "Alice")
    assert_eq(
      @identity.user_profile(pool, user).time_zone,
      Some("Asia/Kathmandu"),
    )
    let (legacy, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&display_name=Alice",
      alice,
    )
    assert_eq(legacy.code, 303)
    assert_eq(
      @identity.user_profile(pool, user).time_zone,
      Some("Asia/Kathmandu"),
    )
    let (cleared, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&display_name=Alice&time_zone=",
      alice,
    )
    assert_eq(cleared.code, 303)
    assert_eq(@identity.user_profile(pool, user).time_zone, None)
  })
}

///|
async test "profile updates reject empty oversized or tokenless submissions" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let token = @http_test.profile_form_token(port, alice)
    for
      (body, message) in [
        ("display_name=", "display name is required"),
        ("display_name=%20%20", "display name is required"),
        ("display_name=a%0Ab", "display name cannot contain control characters"),
        (
          "display_name=\{"a".repeat(121)}",
          "display name must be 120 characters or fewer",
        ),
      ] {
      let (response, response_body) = @http_test.http_post_path_with_cookie(
        port,
        "/-/settings/profile",
        "csrf_token=\{token}&\{body}",
        alice,
      )
      assert_eq(response.code, 400)
      assert_true(response_body.contains(message), msg=body)
    }
    let foreign = @http_test.profile_form_token(port, bob)
    for token in ["", "forged", foreign] {
      let (rejected, _) = @http_test.http_post_path_with_cookie(
        port,
        "/-/settings/profile",
        "csrf_token=\{token}&display_name=Taken%20Over",
        alice,
      )
      assert_eq(rejected.code, 403)
    }
    assert_eq(
      @identity.active_user_by_name(pool, "alice").display_name,
      "Alice",
    )
    assert_eq(@identity.active_user_by_name(pool, "bob").display_name, "Bob")
    assert_eq(
      @identity.get_team_by_name_key(pool, "alice").unwrap().display_name,
      "Alice",
    )
    let (max_len_ok, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&display_name=\{"a".repeat(120)}",
      alice,
    )
    assert_eq(max_len_ok.code, 303)
    assert_eq(
      @identity.active_user_by_name(pool, "alice").display_name,
      "a".repeat(120),
    )
  })
}

///|
async test "profile settings require a full active login" {
  @page_test.with_test_app(account_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let (anonymous, _) = @http_test.http_get_path(port, "/-/settings/profile")
    assert_eq(anonymous.code, 303)
    assert_true(anonymous.headers.get("location") is Some("/-/login"))
    @db_test.set_user_status(pool, @db_test.alice_id, "disabled")
    let (disabled, _) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile", alice,
    )
    assert_eq(disabled.code, 303)
    assert_true(disabled.headers.get("location") is Some("/-/login"))
  })
}
