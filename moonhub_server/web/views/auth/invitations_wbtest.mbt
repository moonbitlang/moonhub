///|
async test "team invitations accepted out of order reference the correct users" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, _) => {
    let password = "InvitationPassword123"
    let password_hash = @identity.hash_password(password)
    pool.with_client(client => {
      let _ = @db_test.seed_team_invitations(client, password_hash)
    })
    let first_cookie = @web_testkit.login_test_user(port, "first", password)
    let second_cookie = @web_testkit.login_test_user(port, "second", password)
    let second_other_cookie = @web_testkit.login_test_user(
      port, "second", password,
    )
    let second_invitation = @identity.lookup_invitation_session(
      pool,
      second_cookie.value,
    ).unwrap()
    let code = @db_test.seed_registration_code(pool)
    let (missing_code, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/change-password", "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123",
      second_cookie,
    )
    assert_eq(missing_code.code, 400)
    let (accepted, body) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/change-password",
      "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123&registration_code=\{code}",
      second_cookie,
    )
    assert_eq(accepted.code, 303, msg=body)
    assert_true(accepted.headers.get("location") is Some("/"))
    let second = @identity.lookup_session_user(pool, accepted.cookies[0].value).unwrap()
    assert_eq(second.id, @domain.UserId::new(4L))
    assert_eq(second.name_key, "second")
    assert_true(!second.is_site_admin)
    assert_true(
      @identity.lookup_invitation_session(pool, second_cookie.value) is None,
    )
    assert_true(
      @identity.lookup_invitation_session(pool, second_other_cookie.value)
      is None,
    )
    assert_true(
      @identity.lookup_invitation_session(pool, first_cookie.value) is Some(_),
    )
    pool.with_client(client => {
      let first = @db_test.pending_invitation(client)
      assert_eq((first.status : String), "sent")
      assert_true((first.accepted_user_id : Int64?) is None)
      assert_true((first.accepted_at : String?) is None)
      let second = @db_test.second_invitation(client)
      assert_eq((second.status : String), "accepted")
      assert_eq((second.accepted_user_id : Int64), 4L)
      assert_true((second.accepted_at : String?) is Some(_))
      assert_eq(@db_test.workshop_role(client, 4L), "member")
    })
    assert_true(
      @identity.accept_invitation(pool, second_invitation, "AnotherPassword123")
      is None,
    )
    let second_login = @identity.authenticate_user(
      pool, "second", "AcceptedPassword123",
    ).unwrap()
    assert_true(second_login.invitation is None)
    assert_eq(
      @identity.lookup_session_user(pool, second_login.token).unwrap().id,
      @domain.UserId::new(4L),
    )
    let code = @db_test.seed_registration_code(pool)
    let (accepted, body) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/change-password",
      "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123&registration_code=\{code}",
      first_cookie,
    )
    assert_eq(accepted.code, 303, msg=body)
    let first = @identity.lookup_session_user(pool, accepted.cookies[0].value).unwrap()
    assert_eq(first.id, @domain.UserId::new(5L))
    assert_eq(first.name_key, "first")
    pool.with_client(client => {
      assert_eq(@db_test.accepted_user_id(client, 4L), 5L)
      assert_eq(@db_test.accepted_user_id(client, 5L), 4L)
      assert_eq(@db_test.workshop_role(client, 5L), "admin")
      assert_true(@db_test.foreign_keys_valid(client))
    })
  })
}

///|
async test "root activation records acceptance when user and invitation sequences differ" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, _) => {
    let password = "RootInvitation123"
    pool.with_client(client => {
      let _ = @db_test.seed_admin_invitation(
        client,
        @identity.hash_password(password),
      )
    })
    let cookie = @web_testkit.login_test_user(port, "new-root", password)
    let invitation = @identity.lookup_invitation_session(pool, cookie.value).unwrap()
    let (accepted, body) = @web_testkit.http_post_path_with_cookie(
      port, "/-/change-password", "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123",
      cookie,
    )
    assert_eq(accepted.code, 303, msg=body)
    let user = @identity.lookup_session_user(pool, accepted.cookies[0].value).unwrap()
    assert_true(user.is_site_admin)
    assert_eq(user.id, @domain.UserId::new(4L))
    assert_true(user.id.0 != invitation.id)
    pool.with_client(client => {
      let row = @db_test.invitation_acceptance(client, invitation.id)
      assert_eq((row.status : String), "accepted")
      assert_eq((row.accepted_user_id : Int64), user.id.0)
      let membership = @db_test.personal_team(client, user.id)
      assert_eq((membership.name_key : String), "new-root")
      assert_eq((membership.kind : String), "personal")
      assert_eq((membership.role : String), "owner")
    })
  })
}

///|
async test "accepting an invitation whose identity was claimed returns a public error" {
  for field in ["email", "name_key"] {
    @web_testkit.with_ssh_settings_app((port, pool, _, _, _) => {
      let id : Int64 = pool.with_client(client => {
        @db_test.seed_conflicting_invitation(client)
      })
      let cookie = pool.with_client(client => {
        client.with_transaction(tx => {
          @web_context.session_cookie(
            @identity.create_invitation_session_token(tx, id),
          )
        })
      })
      pool.with_client(client => {
        let _ = @db_test.conflict_with_guest(client, field)
      })
      let code = @db_test.seed_registration_code(pool)
      let (response, body) = @web_testkit.http_post_path_with_cookie(
        port,
        "/-/change-password",
        "new_password=AcceptedPassword123&confirm_password=AcceptedPassword123&registration_code=\{code}",
        cookie,
      )
      assert_eq(response.code, 400)
      assert_true(body.contains("invitation is no longer valid"))
      assert_true(!body.contains("UNIQUE"))
      assert_true(!body.contains("sql="))
      pool.with_client(client => {
        assert_eq(@db_test.user_count(client), 3)
        assert_eq((@db_test.bob_password_hash(client) : String), "test")
        assert_true(!@db_test.bob_membership(client))
      })
    })
  }
}
