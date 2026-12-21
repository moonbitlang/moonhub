///|
async test "login accepts usernames and normalized full emails without changing passwords" {
  @db_test.with_ssh_test_db(pool => {
    let password = " LoginPassword123 "
    pool.with_client(client => {
      let _ = @db_test.set_fixture_password(client, hash_password(password))
      let _ = @db_test.set_work_email(client)
    })
    for
      identifier in [
        "alice", " alice ", "alice+work@example.com", "  ALICE+WORK@EXAMPLE.COM  ",
      ] {
      let login = authenticate_user(pool, identifier, password).unwrap()
      assert_true(login.invitation is None)
      let user = lookup_session_user(pool, login.token).unwrap()
      assert_eq(user.id, @domain.UserId::new(1L))
      assert_eq(user.name_key, "alice")
      revoke_session(pool, login.token)
    }
    let bob = authenticate_user(pool, "bob", password).unwrap()
    assert_eq(
      lookup_session_user(pool, bob.token).unwrap().id,
      @domain.UserId::new(2L),
    )
    for
      identifier in [
        "", "   ", "Alice", "alice+work", "alice@example.com", "alice+work@other.example",
        "bob@example.com", "' OR 1=1 --",
      ] {
      assert_true(
        authenticate_user(pool, identifier, password) is None,
        msg=identifier,
      )
    }
    for invalid_password in ["LoginPassword123", " loginpassword123 ", "wrong"] {
      assert_true(
        authenticate_user(pool, "alice+work@example.com", invalid_password)
        is None,
      )
    }
  })
}

///|
async test "email login respects invitation activation revocation and expiry" {
  @db_test.with_ssh_test_db(pool => {
    let password = "InvitationPassword123"
    pool.with_client(client => {
      let _ = @db_test.seed_guest_invitation(client, hash_password(password))
    })
    for
      identifier in [
        "guest", "guest+team@example.com", " GUEST+TEAM@EXAMPLE.COM ",
      ] {
      let login = authenticate_user(pool, identifier, password).unwrap()
      assert_eq(login.invitation.unwrap().id, 41L)
      assert_true(lookup_session_user(pool, login.token) is None)
      assert_eq(
        lookup_invitation_session(pool, login.token).unwrap().name_key,
        "guest",
      )
    }
    assert_true(
      authenticate_user(pool, "guest+team@example.com", "wrong") is None,
    )
    for
      mutation in [
        "revoke_invitation", "mark_invitation_expired", "accept_invitation", "expire_invitation",
      ] {
      pool.with_client(client => {
        @db_test.invalidate_invitation(client, mutation)
      })
      assert_true(
        authenticate_user(pool, "guest+team@example.com", password) is None,
      )
      pool.with_client(client => {
        let _ = @db_test.restore_invitation(client)
      })
    }
    let login = authenticate_user(pool, "guest+team@example.com", password).unwrap()
    let invitation = lookup_invitation_session(pool, login.token).unwrap()
    let accepted = accept_invitation(
      pool,
      invitation,
      "PermanentPassword123",
      registration_code=@db_test.seed_registration_code(pool),
    ).unwrap()
    let user = lookup_session_user(pool, accepted.token).unwrap()
    let email_login = authenticate_user(
      pool, "GUEST+TEAM@EXAMPLE.COM", "PermanentPassword123",
    ).unwrap()
    assert_true(email_login.invitation is None)
    assert_eq(lookup_session_user(pool, email_login.token).unwrap().id, user.id)
    assert_true(
      authenticate_user(pool, "guest+team@example.com", password) is None,
    )
  })
}

///|
async test "existing accounts never fall back to matching invitation credentials" {
  @db_test.with_ssh_test_db(pool => {
    let password = "AccountPassword123"
    let invitation_password = "InvitationPassword123"
    pool.with_client(client => {
      let _ = @db_test.set_alice_credentials(client, hash_password(password))
      let _ = @db_test.seed_alice_invitation(
        client,
        hash_password(invitation_password),
      )
    })
    for identifier in ["alice", "alice@example.com"] {
      assert_true(
        authenticate_user(pool, identifier, invitation_password) is None,
      )
    }
    pool.with_client(client => {
      @db_test.set_user_status(client, @db_test.alice_id, "disabled")
    })
    for identifier in ["alice", "ALICE@EXAMPLE.COM"] {
      assert_true(authenticate_user(pool, identifier, password) is None)
      assert_true(
        authenticate_user(pool, identifier, invitation_password) is None,
      )
    }
    pool.with_client(client => {
      assert_true(@db_test.session_count(client) == 0)
      assert_true(@db_test.invitation_session_count(client) == 0)
    })
  })
}

///|
async test "concurrent session lookups preserve the row and enforce account and session state" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @domain.UserId::new(1L)
    let token = pool.with_client(client => {
      client.with_transaction(tx => create_session_token(tx, alice))
    })
    let token_hash = hash_token(token)
    let before : String = pool.with_client(client => {
      @db_test.session_revision(client, token_hash)
    })
    @async.with_task_group(group => {
      for _ in 0..<4 {
        group.spawn_bg(() => {
          assert_eq(lookup_session_user(pool, token).unwrap().id, alice)
        })
      }
    })
    assert_eq(lookup_session_user(pool, token).unwrap().id, alice)
    pool.with_client(client => {
      assert_eq(
        (@db_test.session_revision(client, token_hash) : String),
        before,
      )
      @db_test.set_user_status(client, @db_test.alice_id, "disabled")
    })
    assert_true(lookup_session_user(pool, token) is None)
    pool.with_client(client => {
      @db_test.set_user_status(client, @db_test.alice_id, "active")
      ignore(@db_test.expire_session(client, token_hash))
    })
    assert_true(lookup_session_user(pool, token) is None)
  })
}
