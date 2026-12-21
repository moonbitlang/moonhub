///|
async fn latest_reset_code(pool : @database.Database) -> String {
  pool.with_client(client => {
    let row = @db_test.latest_reset_body(client)
    let body : String = row.body
    let start = body.find("Reset code: ").unwrap() + "Reset code: ".length()
    body[start:start + 32].to_owned()
  })
}

///|
async test "password reset consumes all codes sessions and tokens but preserves unrelated users" {
  @db_test.with_ssh_test_db(pool => {
    let original = hash_password("OriginalPassword123")
    let (alice_session, another_session, bob_session) = pool.with_client(client => {
      let _ = @db_test.set_alice_credentials(client, original)
      client.with_transaction(tx => {
        (
          create_session_token(tx, @domain.UserId::new(1L)),
          create_session_token(tx, @domain.UserId::new(1L)),
          create_session_token(tx, @domain.UserId::new(2L)),
        )
      })
    })
    let alice = active_user_by_name(pool, "alice")
    let bob = active_user_by_name(pool, "bob")
    let alice_token = create_access_token(pool, alice, "Recovery", "merge", 30)
    let bob_token = create_access_token(pool, bob, "Unrelated", "read", 30)
    assert_true(
      !reset_password(pool, "alice@example.com", "invalid", "NewPassword123"),
    )
    assert_eq(
      authenticate_access_token(pool, alice_token, "merge").id,
      alice.id,
    )
    request_password_reset(pool, "  ALICE@EXAMPLE.COM  ")
    let first_code = latest_reset_code(pool)
    pool.with_client(client => {
      let row = @db_test.password_reset_state(client)
      assert_eq((row.token_hash : String), hash_token(first_code))
      assert_true((row.used_at : String?) is None)
      let _ = @db_test.age_reset(client)
    })
    request_password_reset(pool, "alice@example.com")
    let other_code = latest_reset_code(pool)
    assert_true(first_code != other_code)
    assert_true(lookup_session_user(pool, alice_session) is Some(_))
    assert_true(
      authenticate_user(pool, "alice", "OriginalPassword123") is Some(_),
    )
    assert_true(
      reset_password(
        pool,
        "ALICE@EXAMPLE.COM",
        "  \{first_code.to_upper()}  ",
        "NewPassword123",
      ),
    )
    assert_true(
      !reset_password(
        pool, "alice@example.com", first_code, "AnotherPassword123",
      ),
    )
    assert_true(
      !reset_password(
        pool, "alice@example.com", other_code, "AnotherPassword123",
      ),
    )
    assert_true(lookup_session_user(pool, alice_session) is None)
    assert_true(lookup_session_user(pool, another_session) is None)
    assert_true(lookup_session_user(pool, bob_session) is Some(_))
    try authenticate_access_token(pool, alice_token, "read") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("password recovery left the old access token usable")
    }
    assert_eq(authenticate_access_token(pool, bob_token, "read").id, bob.id)
    assert_true(authenticate_user(pool, "alice", "OriginalPassword123") is None)
    let login = authenticate_user(pool, "alice", "NewPassword123").unwrap()
    assert_eq(
      lookup_session_user(pool, login.token).unwrap().id,
      @domain.UserId::new(1L),
    )
    pool.with_client(client => {
      assert_true(@db_test.unused_reset_count(client) == 0)
      for row in @db_test.reset_messages(client) {
        let body : String = row.body
        assert_true(!body.contains(first_code) && !body.contains(other_code))
        assert_eq((row.status : String), "failed")
      }
      let notification = @db_test.password_change_recipient(client)
      assert_eq((notification.to_email : String), "alice@example.com")
      assert_true(@db_test.foreign_keys_valid(client))
    })
  })
}

///|
async test "reset codes reject wrong emails expired disabled changed-email and deleted accounts" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => {
      let _ = @db_test.set_alice_email(client)
    })
    request_password_reset(pool, "alice@example.com")
    let code = latest_reset_code(pool)
    assert_true(
      !reset_password(pool, "bob@example.com", code, "NewPassword123"),
    )
    for
      invalid in [
        "",
        "00000000000000000000000000000000",
        "not-a-code",
        code + "0",
      ] {
      assert_true(
        !reset_password(pool, "alice@example.com", invalid, "NewPassword123"),
      )
    }
    for
      mutation in [
        "expire_password_reset", "disable_alice", "change_alice_email",
      ] {
      pool.with_client(client => @db_test.invalidate_reset(client, mutation))
      assert_true(
        !reset_password(pool, "alice@example.com", code, "NewPassword123"),
      )
      pool.with_client(client => @db_test.restore_reset(client))
    }
    pool.with_client(client => {
      let row = @db_test.alice_password_hash(client)
      assert_eq((row.password_hash : String), "test")
      let _ = @db_test.delete_alice(client)
    })
    assert_true(
      !reset_password(pool, "alice@example.com", code, "NewPassword123"),
    )
  })
}

///|
async test "password recovery ignores unknown disabled and unaccepted accounts and limits email" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => @db_test.seed_reset_accounts(client))
    for
      email in [
        "unknown@example.com", "bob@example.com", "pending@example.com", "bad-email",
        "",
      ] {
      request_password_reset(pool, email)
    }
    pool.with_client(client => {
      assert_true(@db_test.reset_count(client) == 0)
      assert_true(@db_test.outbox_count(client) == 0)
    })
    for i = 0; i < 5; i = i + 1 {
      request_password_reset(pool, "alice@example.com")
      request_password_reset(pool, "ALICE@EXAMPLE.COM")
      pool.with_client(client => {
        assert_eq(@db_test.reset_count(client), i + 1)
        let _ = @db_test.age_reset(client)
      })
    }
    request_password_reset(pool, "alice@example.com")
    pool.with_client(client => {
      assert_eq(@db_test.outbox_count(client), 5)
      let _ = @db_test.age_reset_past_limit(client)
    })
    request_password_reset(pool, "alice@example.com")
    pool.with_client(client => assert_eq(@db_test.outbox_count(client), 6))
  })
}

///|
async test "password reset and outbox insertion failures roll back atomically" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(client => @db_test.reject_reset_mail(client))
    try request_password_reset(pool, "alice@example.com") catch {
      err =>
        assert_eq(@db_test.server_error_details(err).sqlstate, Some("23514"))
    } noraise {
      _ => fail("expected mail failure")
    }
    let session = pool.with_client(client => {
      assert_true(@db_test.reset_count(client) == 0)
      @db_test.allow_reset_mail(client)
      client.with_transaction(tx => {
        create_session_token(tx, @domain.UserId::new(1L))
      })
    })
    let access_token = create_access_token(
      pool,
      active_user_by_name(pool, "alice"),
      "Recovery rollback",
      "read",
      30,
    )
    request_password_reset(pool, "alice@example.com")
    let code = latest_reset_code(pool)
    pool.with_client(client => @db_test.reject_reset_revocation(client))
    try
      reset_password(pool, "alice@example.com", code, "NewPassword123")
    catch {
      err =>
        assert_eq(@db_test.server_error_details(err).sqlstate, Some("23514"))
    } noraise {
      _ => fail("expected reset failure")
    }
    pool.with_client(client => {
      assert_eq(
        (@db_test.alice_password_hash(client).password_hash : String),
        "test",
      )
      assert_true((@db_test.reset_used_at(client) : String?) is None)
      @db_test.allow_reset_revocation(client)
    })
    assert_true(lookup_session_user(pool, session) is Some(_))
    assert_eq(
      authenticate_access_token(pool, access_token, "read").id,
      @domain.UserId::new(1L),
    )
    assert_eq(latest_reset_code(pool), code)
    assert_true(
      reset_password(pool, "alice@example.com", code, "NewPassword123"),
    )
  })
}

///|
test "recovery password policy handles bcrypt byte limits" {
  assert_true(new_password_error("short") is Some(_))
  assert_true(new_password_error("a".repeat(8)) is None)
  assert_true(new_password_error("a".repeat(72)) is None)
  assert_true(new_password_error("a".repeat(73)) is Some(_))
  assert_true(new_password_error("\u4e00".repeat(24)) is None)
  assert_true(new_password_error("\u4e00".repeat(25)) is Some(_))
}
