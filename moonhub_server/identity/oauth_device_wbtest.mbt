///|
async fn assert_token_rejected(
  pool : @database.Database,
  token : String,
  perm : String,
  forbidden~ : Bool = false,
) -> Unit {
  try ignore(authenticate_access_token(pool, token, perm)) catch {
    @domain.Forbidden(_) if forbidden => ()
    @domain.Unauthorized(_) if !forbidden => ()
    err => raise err
  } noraise {
    _ => fail("expected token rejection")
  }
}

///|
test "device user code normalization and OAuth scope parsing" {
  assert_eq(normalize_user_code("abcd-efgh"), Some("ABCD-EFGH"))
  assert_eq(normalize_user_code(" 2345 6789 "), Some("2345-6789"))
  for
    bad in [
      "", "ABCD-EFG", "ABCD-EFGHJ", "ABCD-EFGI", "ABCD-EFGL", "ABCD-EFGO", "ABCD-EFGU",
      "ABCD-EFG!",
    ] {
    assert_eq(normalize_user_code(bad), None, msg=bad)
  }
  let code = generate_user_code()
  assert_eq(normalize_user_code(code), Some(code))
  assert_eq(
    parse_oauth_scopes("write read").map(p => p.encode()),
    Some("read,write"),
  )
  assert_eq(
    parse_oauth_scopes("read,merge,ssh").map(p => p.encode()),
    Some("read,merge,ssh"),
  )
  for bad in ["", "   ", "read read", "read,,write", "read unknown", "openid"] {
    assert_true(parse_oauth_scopes(bad) is None, msg=bad)
  }
  assert_eq(sanitize_device_name(None), "MoonHub CLI")
  assert_eq(
    sanitize_device_name(Some("  dev\u{001b}[31m-box\n ")),
    "dev [31m-box",
  )
  assert_eq(sanitize_device_name(Some("a".repeat(80))).length(), 64)
}

///|
async test "device code lifecycle, slow_down, deny, expiry and scope ceiling" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let poll = async fn(code, now) {
      poll_device_token(pool, "moonhub-cli", code, now_ms?=now)
    }
    assert_true(
      start_device_authorization(pool, "moonhub-cli", "read git:write")
      is Err({ code: "invalid_scope", .. }),
    )
    assert_true(
      start_device_authorization(pool, "unknown-client", "read")
      is Err({ code: "invalid_client", .. }),
    )
    assert_true(
      start_device_authorization(pool, "moonhub-cli", "read", expires_days=91)
      is Err({ code: "invalid_request", .. }),
    )

    guard start_device_authorization(
        pool,
        "moonhub-cli",
        "write read",
        device_name="workstation",
        expires_days=14,
      )
      is Ok(s) else {
      fail("start")
    }
    assert_eq(s.scope, "read write")
    let p = lookup_pending_device_authorization(
      pool,
      s.user_code.to_lower().replace_all(old="-", new=" "),
    ).unwrap()
    assert_eq(
      (p.client_name, p.device_name, p.expires_days, p.permissions.encode()),
      ("MoonHub CLI", "workstation", 14, "read,write"),
    )

    assert_true(
      poll(s.device_code, Some(10000L))
      is Err({ code: "authorization_pending", .. }),
    )
    assert_true(
      poll(s.device_code, Some(12000L))
      is Err({ code: "slow_down", interval: Some(10L), .. }),
    )
    assert_true(
      poll(s.device_code, Some(18000L))
      is Err({ code: "slow_down", interval: Some(15L), .. }),
    )
    assert_true(
      poll(s.device_code, Some(33000L))
      is Err({ code: "authorization_pending", .. }),
    )

    assert_eq(
      decide_device_authorization(pool, alice, s.user_code, approve=true),
      Approved,
    )
    assert_true(lookup_pending_device_authorization(pool, s.user_code) is None)
    guard poll(s.device_code, Some(34000L))
      is Ok({ access_token: tok, expires_in: 1209600L, scope: "read write", }) else {
      fail("expected issued token")
    }
    assert_true(valid_access_token(tok))
    assert_eq(authenticate_access_token(pool, tok, "write").id, alice.id)
    assert_token_rejected(pool, tok, "merge", forbidden=true)
    assert_true(
      poll(s.device_code, Some(99000L)) is Err({ code: "expired_token", .. }),
    )

    let tokens = access_tokens(pool, alice)
    assert_eq(
      (tokens.length(), tokens[0].name),
      (1, "MoonHub CLI (workstation)"),
    )
    revoke_access_token(pool, alice, tokens[0].id)
    assert_token_rejected(pool, tok, "read")

    guard start_device_authorization(pool, "moonhub-cli", "read") is Ok(denied) else {
      fail("denied")
    }
    assert_eq(
      decide_device_authorization(pool, alice, denied.user_code, approve=false),
      Denied,
    )
    assert_true(
      poll(denied.device_code, None) is Err({ code: "access_denied", .. }),
    )

    guard start_device_authorization(pool, "moonhub-cli", "read") is Ok(exp) else {
      fail("exp")
    }
    ignore(
      @db_test.expire_device_code_by_hash(
        pool,
        hash_device_code(exp.device_code),
      ),
    )
    assert_true(
      lookup_pending_device_authorization(pool, exp.user_code) is None,
    )
    assert_true(
      poll(exp.device_code, None) is Err({ code: "expired_token", .. }),
    )
    assert_true(cleanup_expired_device_codes(pool) >= 1)
  })
}

///|
async test "concurrent device polls redeem once and enforce quota and password reset" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    guard start_device_authorization(pool, "moonhub-cli", "read write")
      is Ok(race) else {
      fail("race")
    }
    assert_eq(
      decide_device_authorization(pool, alice, race.user_code, approve=true),
      Approved,
    )
    let results : Array[Result[DeviceIssuedToken, DeviceOAuthError]] = []
    @async.with_task_group(group => {
      let t1 = group.spawn(() => {
        poll_device_token(pool, "moonhub-cli", race.device_code)
      })
      let t2 = group.spawn(() => {
        poll_device_token(pool, "moonhub-cli", race.device_code)
      })
      results.push(t1.wait())
      results.push(t2.wait())
    })
    let issued = results.filter_map(r => {
      match r {
        Ok(t) => Some(t.access_token)
        Err(_) => None
      }
    })
    assert_eq(issued.length(), 1)
    assert_eq(
      results.filter(r => r is Err({ code: "expired_token", .. })).length(),
      1,
    )
    assert_eq(authenticate_access_token(pool, issued[0], "read").id, alice.id)

    guard start_device_authorization(pool, "moonhub-cli", "read")
      is Ok(inflight) else {
      fail("inflight")
    }
    assert_eq(
      decide_device_authorization(pool, alice, inflight.user_code, approve=true),
      Approved,
    )
    ignore(
      @db_test.set_alice_credentials(pool, hash_password("OriginalPassword123")),
    )
    request_password_reset(pool, "alice@example.com")
    assert_true(
      reset_password(
        pool,
        "alice@example.com",
        latest_reset_code(pool),
        "NewPassword123",
      ),
    )
    assert_token_rejected(pool, issued[0], "read")
    assert_true(
      poll_device_token(pool, "moonhub-cli", inflight.device_code)
      is Err({ code: "access_denied", .. }),
    )

    for i in 1..<=20 {
      ignore(create_access_token(pool, alice, "Token \{i}", "read", 30))
    }
    guard start_device_authorization(pool, "moonhub-cli", "read") is Ok(over) else {
      fail("over")
    }
    assert_eq(
      decide_device_authorization(pool, alice, over.user_code, approve=true),
      TokenQuotaExceeded,
    )
  })
}
