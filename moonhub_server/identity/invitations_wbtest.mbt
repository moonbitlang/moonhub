///|
async test "accepting an invitation cannot mark another invitation accepted for an existing user" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => @db_test.seed_invitations(client))
    let login = accept_invitation(
      pool,
      {
        id: 1L,
        name_key: "guest",
        display_name: "Guest",
        requires_registration_code: true,
      },
      "AcceptedPassword123",
      registration_code=@db_test.seed_registration_code(pool),
    ).unwrap()
    let guest = lookup_session_user(pool, login.token).unwrap()
    assert_eq(guest.id, @domain.UserId::new(4L))
    assert_eq(guest.name_key, "guest")
    pool.with_client(client => {
      let accepted = @db_test.accepted_invitation(client)
      assert_eq((accepted.status : String), "accepted")
      assert_eq((accepted.accepted_user_id : Int64), guest.id.0)
      let pending = @db_test.pending_invitation(client)
      assert_eq((pending.status : String), "sent")
      assert_true((pending.accepted_user_id : Int64?) is None)
      assert_true((pending.accepted_at : String?) is None)
      assert_true(@db_test.foreign_keys_valid(client))
    })
  })
}

///|
async test "failed invitation acceptance rolls back and the same invitation can be retried" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => @db_test.reject_invitation_acceptance(client))
    let token = pool.with_client(client => {
      client.with_transaction(tx => create_invitation_session_token(tx, 4L))
    })
    let invitation = lookup_invitation_session(pool, token).unwrap()
    let code = @db_test.seed_registration_code(pool)
    try
      accept_invitation(
        pool,
        invitation,
        "AcceptedPassword123",
        registration_code=code,
      )
    catch {
      err =>
        assert_true(
          @db_test.server_error_details(err).message.contains(
            "reject_acceptance",
          ),
        )
    } noraise {
      _ => fail("expected acceptance to roll back")
    }
    assert_true(lookup_invitation_session(pool, token) is Some(_))
    pool.with_client(client => {
      assert_true(!@db_test.guest_exists(client))
      assert_true(!@db_test.guest_membership_exists(client))
      assert_true(!@db_test.guest_session_exists(client))
      let row = @db_test.pending_invitation(client)
      assert_eq((row.status : String), "sent")
      assert_true((row.accepted_at : String?) is None)
      assert_true((row.accepted_user_id : Int64?) is None)
      @db_test.allow_invitation_acceptance(client)
    })
    let login = accept_invitation(
      pool,
      invitation,
      "AcceptedPassword123",
      registration_code=code,
    ).unwrap()
    assert_eq(lookup_session_user(pool, login.token).unwrap().name_key, "guest")
    assert_true(lookup_invitation_session(pool, token) is None)
  })
}

///|
test "invitation email validation rejects malformed addresses and control characters" {
  for
    value in [
      "", "@", "guest@", "@example.com", "guest@@example.com", "guest\n@example.com",
      "guest\r@example.com", "guest\t@example.com", "guest\u0000@example.com",
    ] {
    assert_true(!@domain.valid_email(value), msg=value)
  }
  assert_true(@domain.valid_email("guest+team@example.com"))
  assert_true(
    @domain.valid_email(@domain.normalize_email(" GUEST@EXAMPLE.COM ")),
  )
}
