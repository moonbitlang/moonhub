///|
async test "MCP SSH key tools only list add and revoke the authenticated account's keys" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, alice, "ssh tools", "ssh", 1,
    )
    let (status, before) = mcp_tool(
      port,
      token,
      "moonhub_list_ssh_keys",
      Map([]),
    )
    assert_eq(status, 200)
    assert_true(
      before
      is {
        "result": { "structuredContent": { "items": Array([]), .. }, .. },
        ..
      },
    )

    let (status, added) = mcp_tool(port, token, "moonhub_add_ssh_key", {
      "title": Json("MCP key"),
      "public_key": Json(@test_support.test_ssh_public_key),
    })
    assert_eq(status, 200)
    guard added
      is {
        "result": {
          "structuredContent": {
            "id": String(id),
            "fingerprint": String(fingerprint),
            ..
          },
          ..
        },
        ..
      } else {
      fail(added.stringify())
    }
    let (status, listed) = mcp_tool(
      port,
      token,
      "moonhub_list_ssh_keys",
      Map([]),
    )
    assert_eq(status, 200)
    assert_true(
      listed
      is {
        "result": {
          "structuredContent": {
            "items": [
              {
                "id": String(found),
                "fingerprint": String(actual),
                "revoked_at": Null,
                ..
              },
            ],
            ..
          },
          ..
        },
        ..
      } &&
      found == id &&
      actual == fingerprint,
    )
    let bob = @identity.active_user_by_name(pool, "bob")
    let outsider = @identity.create_access_token(
      pool, bob, "ssh other", "ssh", 1,
    )
    let (_, denied) = mcp_tool(port, outsider, "moonhub_revoke_ssh_key", {
      "key_id": Json(id),
    })
    assert_true(
      denied
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("not_found"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    let (status, revoked) = mcp_tool(port, token, "moonhub_revoke_ssh_key", {
      "key_id": Json(id),
    })
    assert_eq(status, 200)
    assert_true(
      revoked
      is { "result": { "structuredContent": { "revoked": True, .. }, .. }, .. },
    )
  })
}
