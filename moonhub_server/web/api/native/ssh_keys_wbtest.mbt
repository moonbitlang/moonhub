///|
async test "SSH key API requires its own token permission and scopes keys to the account" {
  @web_testkit.with_server(native_test_module, (port, pool, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let token = @identity.create_access_token(pool, alice, "ssh", "ssh", 1)
    let outsider = @identity.create_access_token(pool, admin, "ssh", "ssh", 1)
    let endpoint = "/user/ssh-keys"
    let body : Json = {
      "title": "Laptop",
      "public_key": @test_support.test_ssh_public_key,
    }
    assert_eq(
      @http_test.api_request(port, endpoint, "", None, prefix="/-/api/v1").0,
      401,
    )
    for permission in ["read", "write", "execute", "merge"] {
      let other = @identity.create_access_token(
        pool, alice, permission, permission, 1,
      )
      assert_eq(
        @http_test.api_request(port, endpoint, other, None, prefix="/-/api/v1").0,
        403,
      )
      assert_eq(
        @http_test.api_request(
          port,
          endpoint,
          other,
          Some(body),
          prefix="/-/api/v1",
        ).0,
        403,
      )
    }
    assert_eq(
      @http_test.api_request(port, "/user", token, None, prefix="/-/api/v1").0,
      200,
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos",
        token,
        Some({ "owner": "alice", "name": "denied" }),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        endpoint,
        token,
        Some({ "title": "Invalid", "public_key": "invalid" }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let (status, created) = @http_test.api_request(
      port,
      endpoint,
      token,
      Some(body),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard created
      is {
        "id": String(id),
        "title": String("Laptop"),
        "fingerprint": String(fingerprint),
        ..
      } else {
      fail("missing created key details")
    }
    assert_true(fingerprint.has_prefix("SHA256:"))
    assert_eq(
      @http_test.api_request(
        port,
        endpoint,
        token,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let (_, keys) = @http_test.api_request(
      port,
      endpoint,
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      keys is { "items": [{ "id": String(found), "revoked_at": Null, .. }], .. } &&
      found == id,
    )
    let (_, other_keys) = @http_test.api_request(
      port,
      endpoint,
      outsider,
      None,
      prefix="/-/api/v1",
    )
    assert_true(other_keys is { "items": [], .. })
    let revoke = "\{endpoint}/\{id}/revoke"
    let empty = Some(Json::empty_object())
    assert_eq(
      @http_test.api_request(port, revoke, outsider, empty, prefix="/-/api/v1").0,
      404,
    )
    let (status, revoked) = @http_test.api_request(
      port,
      revoke,
      token,
      empty,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      revoked is { "id": String(found), "revoked": True, .. } && found == id,
    )
    assert_eq(
      @http_test.api_request(port, revoke, token, empty, prefix="/-/api/v1").0,
      404,
    )
    let (_, keys) = @http_test.api_request(
      port,
      endpoint,
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      keys
      is { "items": [{ "id": String(found), "revoked_at": String(_), .. }], .. } &&
      found == id,
    )
  })
}

///|
async test "SSH key enrollment rechecks a token revoked during the request body" {
  let started = @async.Semaphore(1, initial_value=0)
  @web_testkit.with_server(
    native_test_module,
    (port, pool, _) => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(pool, alice, "ssh", "ssh", 1)
      let payload : Json = {
        "title": "Laptop",
        "public_key": @test_support.test_ssh_public_key,
      }
      let (response, _) = @http_test.partial_body_request(
        port,
        "/-/api/v1/user/ssh-keys",
        payload.stringify(),
        {
          "Content-Type": "application/json",
          "Authorization": "Bearer " + token,
        },
        started,
        () => {
          @identity.revoke_access_token(
            pool,
            alice,
            @identity.access_tokens(pool, alice)[0].id,
          )
        },
      )
      assert_eq(response.code, 401)
      assert_true(@ssh.user_ssh_keys(pool, alice).is_empty())
    },
    body_read_started=started,
  )
}
