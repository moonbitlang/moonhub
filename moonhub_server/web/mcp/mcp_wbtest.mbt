///|
fn mcp_request(
  rpc_method : String,
  params : Map[String, Json],
  id~ : Json = Json(1),
  version~ : String = "2026-07-28",
) -> Json {
  params["_meta"] = {
    "io.modelcontextprotocol/protocolVersion": version,
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/clientInfo": {
      "name": "moonhub-tests",
      "version": "1",
    },
  }
  { "jsonrpc": "2.0", "id": id, "method": rpc_method, "params": Json(params) }
}

///|
async fn mcp_http(
  port : Int32,
  token : String,
  body : Json,
  overrides~ : Array[(String, String)] = [],
) -> (Int32, Json) {
  let headers : @http.Headers = {
    "Authorization": "Bearer " + token,
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
    "MCP-Protocol-Version": "2026-07-28",
  }
  if body is { "method": String(rpc_method), "params": Object(params), .. } {
    headers["Mcp-Method"] = rpc_method
    if params.get("name") is Some(String(name)) {
      headers["Mcp-Name"] = name
    }
    if params.get("_meta")
      is Some(
        { "io.modelcontextprotocol/protocolVersion": String(version), .. },
      ) {
      headers["MCP-Protocol-Version"] = version
    }
  }
  for (key, value) in overrides {
    headers[@http.CaseInsensitiveString(key)] = value
  }
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client.post("/-/mcp", body.stringify(), extra_headers=headers)
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  assert_eq(response.headers.get("mcp-session-id"), None)
  let text = client.read_all().text()
  (
    response.code,
    if text.is_empty() {
      Json::null()
    } else {
      @json.parse(text)
    },
  )
}

///|
async fn mcp_http_raw(
  port : Int32,
  token : String,
  body : String,
  rpc_method : String,
  tool_name~ : String? = None,
) -> (Int32, Json) {
  let headers : @http.Headers = {
    "Authorization": "Bearer " + token,
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
    "MCP-Protocol-Version": "2026-07-28",
    "Mcp-Method": rpc_method,
  }
  if tool_name is Some(name) {
    headers["Mcp-Name"] = name
  }
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client.post("/-/mcp", body, extra_headers=headers)
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  assert_eq(response.headers.get("mcp-session-id"), None)
  let text = client.read_all().text()
  (
    response.code,
    if text.is_empty() {
      Json::null()
    } else {
      @json.parse(text)
    },
  )
}

///|
async fn mcp_tool(
  port : Int32,
  token : String,
  name : String,
  args : Map[String, Json],
) -> (Int32, Json) {
  let result = mcp_http(
    port,
    token,
    mcp_request("tools/call", { "name": Json(name), "arguments": Json(args) }),
  )
  if result.1 is { "result": { "structuredContent": data, .. }, .. } {
    for tool in tool_catalog() {
      if tool.call.name() == name &&
        !conforms(ToJson::to_json(tool.output_schema()), data) {
        fail("output schema mismatch for " + name)
      }
    }
  }
  result
}

///|
async test "MCP edits target branches with version checks and preserves omitted metadata" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(
      pool, actor, "retarget", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref",
        "refs/heads/release",
        @gitops.branch_sha(dir, "master"),
      ]),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "master"),
        "source\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Original", "Keep body", "feature", "master", false,
    )
    let (status, data) = mcp_tool(port, write, "moonhub_edit_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json(mr.number.to_string()),
      "edit_version": Json("1"),
      "target": Json("release"),
    })
    assert_eq(status, 200)
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "target": String("release"),
            "title": String("Original"),
            "description": String("Keep body"),
            "version": String("2"),
            "edit_version": String("2"),
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, stale) = mcp_tool(port, write, "moonhub_edit_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json(mr.number.to_string()),
      "edit_version": Json("1"),
      "target": Json("master"),
    })
    assert_true(
      stale
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("stale_version"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).target,
      "release",
    )
  })
}

///|
async test "MCP 2 discovery and tools work without initialization or connection state" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, actor, "mcp-read", "read", 1)
    let (status, data) = mcp_tool(port, read, "moonhub_get_user", Map([]))
    assert_eq(status, 200)
    assert_true(
      data
      is {
        "id": Number(1, ..),
        "result": {
          "resultType": String("complete"),
          "structuredContent": { "username": String("alice"), .. },
          "isError": False,
          ..
        },
        ..
      },
    )
    let (status, discovery) = mcp_http(
      port,
      read,
      mcp_request("server/discover", Map([]), id=Json("discovery")),
    )
    assert_eq(status, 200)
    assert_true(
      discovery
      is {
        "id": String("discovery"),
        "result": {
          "resultType": String("complete"),
          "supportedVersions": [String("2026-07-28")],
          "capabilities": { "tools": Object(_), .. },
          "ttlMs": Number(0, ..),
          "cacheScope": String("private"),
          "_meta": {
            "io.modelcontextprotocol/serverInfo": {
              "name": String("moonhub"),
              ..
            },
            ..
          },
          ..
        },
        ..
      },
    )
    let (status, first) = mcp_http(
      port,
      read,
      mcp_request("tools/list", Map([])),
    )
    assert_eq(status, 200)
    let (_, second) = mcp_http(port, read, mcp_request("tools/list", Map([])))
    assert_eq(first, second)
    guard first is { "result": { "tools": Array(tools), .. }, .. } else {
      abort("missing tools")
    }
    assert_eq(tools.length(), 50)
    assert_true(
      tools
      .iter()
      .any(tool => {
        tool
        is {
          "name": String("moonhub_create_issue"),
          "inputSchema": { "additionalProperties": False, .. },
          "annotations": { "readOnlyHint": False, .. },
          ..
        }
      }),
    )
    for
      name in [
        "moonhub_list_ssh_keys", "moonhub_add_ssh_key", "moonhub_revoke_ssh_key",
        "moonhub_wait_merge_request_checks", "moonhub_watch_run",
      ] {
      assert_true(
        tools
        .iter()
        .any(tool => tool is { "name": String(found), .. } && found == name),
        msg=name,
      )
    }
    let (status, _) = mcp_tool(port, read, "moonhub_list_repositories", Map([]))
    assert_eq(status, 200)
    let (status, _) = mcp_tool(port, read, "moonhub_list_inbox", Map([]))
    assert_eq(status, 200)
    let (status, encoded) = mcp_http(
      port,
      read,
      mcp_request("tools/call", { "name": Json("moonhub_get_user") }),
      overrides=[
        (
          "Mcp-Name",
          "=?base64?" + @base64.encode(@utf8.encode("moonhub_get_user")) + "?=",
        ),
        ("Mcp-Session-Id", "ignored-legacy-session"),
      ],
    )
    assert_eq(status, 200)
    assert_true(encoded is { "result": { "isError": False, .. }, .. })
  })
}

///|
async test "MCP validates metadata mirrored headers versions and request IDs independently" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let read = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "mcp",
      "read",
      1,
    )
    for
      (header, value) in [
        ("Mcp-Method", "tools/call"),
        ("MCP-Protocol-Version", "2025-11-25"),
        ("Mcp-Method", ""),
        ("Mcp-Method", "tools/list, tools/list"),
      ] {
      let (status, data) = mcp_http(
        port,
        read,
        mcp_request("tools/list", Map([])),
        overrides=[(header, value)],
      )
      assert_eq(status, 400)
      assert_true(
        data
        is {
          "id": Number(1, ..),
          "error": { "code": Number(-32020, ..), .. },
          ..
        },
      )
    }
    let (status, data) = mcp_http(
      port,
      read,
      mcp_request("tools/list", Map([]), version="1900-01-01"),
    )
    assert_eq(status, 400)
    assert_true(
      data
      is {
        "error": {
          "code": Number(-32022, ..),
          "data": {
            "supported": [String("2026-07-28")],
            "requested": String("1900-01-01"),
            ..
          },
          ..
        },
        ..
      },
    )
    let (status, exact_decimal_id) = mcp_http_raw(
      port, read, "{\"jsonrpc\":\"2.0\",\"id\":1.0,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/clientInfo\":{\"name\":\"raw-id-test\",\"version\":\"1\"}}}}",
      "tools/list",
    )
    assert_eq(status, 200)
    assert_true(exact_decimal_id is { "id": Number(1, ..), .. })
    let (status, data) = mcp_http(
      port,
      read,
      { "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {} },
      overrides=[("Mcp-Method", "tools/list")],
    )
    assert_eq(status, 400)
    assert_true(data is { "error": { "code": Number(-32602, ..), .. }, .. })
    let (status, _) = mcp_http(
      port,
      read,
      mcp_request("tools/list", { "cursor": Json("bad") }),
    )
    assert_eq(status, 400)
    let (status, data) = mcp_http(
      port,
      read,
      mcp_request("initialize", Map([])),
    )
    assert_eq(status, 404)
    assert_true(data is { "error": { "code": Number(-32601, ..), .. }, .. })
    for value in [Json::null(), Json(true), Json(1.5)] {
      let (status, _) = mcp_http(
        port,
        read,
        mcp_request("tools/list", Map([]), id=value),
      )
      assert_eq(status, 400)
    }
    let (status, data) = mcp_http(
      port,
      read,
      mcp_request("tools/list", Map([]), id=@json.parse("9007199254740993")),
    )
    assert_eq(status, 400)
    assert_true(data is { "error": { "code": Number(-32600, ..), .. }, .. })
    let (status, data) = mcp_http(
      port,
      read,
      mcp_request("tools/list", Map([]), id=Json("9007199254740993")),
    )
    assert_eq(status, 200)
    assert_true(data is { "id": String("9007199254740993"), .. })
    let (status, _) = mcp_http(port, read, [mcp_request("tools/list", Map([]))])
    assert_eq(status, 400)
    for value in ["other", "=?base64?%%%%?="] {
      let (status, _) = mcp_http(
        port,
        read,
        mcp_request("tools/call", { "name": Json("moonhub_get_user") }),
        overrides=[("Mcp-Name", value)],
      )
      assert_eq(status, 400)
    }
    let (status, _) = mcp_http(port, read, mcp_request("tools/list", Map([])))
    assert_eq(status, 200)
  })
}

///|
test "MCP raw IDs distinguish top-level escaped keys nested data and exact decimals" {
  for
    (body, expected) in [
      ("{\"id\":1,\"params\":{\"id\":2}}", Some("1")),
      (
        "{\"params\":{\"id\":2,\"text\":\"}\\\"id\\\":3\"},\"id\":1.0}",
        Some("1.0"),
      ),
      (
        "{\"params\":[{\"id\":2}],\"i\\u0064\":9007199254740992.5}",
        Some("9007199254740992.5"),
      ),
      ("{\"id\":1,\"id\":1.0000000000000001}", Some("1.0000000000000001")),
      ("{\"params\":{\"id\":2}}", None),
    ] {
    guard @json.parse(body, preserve_number_repr=true) is Object(fields) else {
      fail("object required")
    }
    let value = fields.get("id")
    assert_eq(value.map(item => item.stringify()), expected)
    match expected {
      Some(token) if is_supported_numeric_request_id(token) =>
        assert_eq(
          ToJson::to_json(request_id(value).unwrap()).stringify(),
          token,
        )
      _ => assert_true(request_id(value) is None)
    }
  }
  for
    value in [
      "0", "-0", "1.0", "10e-1", "1e+2", "-9007199254740991", "9007199254740991",
    ] {
    assert_true(is_supported_numeric_request_id(value))
  }
  for
    value in [
      "9007199254740992", "-9007199254740992", "9007199254740992.5", "90071992547409925e-1",
      "1.0000000000000001", "1e-9999", "1e9999",
    ] {
    assert_false(is_supported_numeric_request_id(value))
  }
}

///|
async test "MCP rejects rounded fractional numeric IDs before mutations" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    for
      request_id in [
        "9007199254740992.5", "90071992547409925e-1", "1.0000000000000001",
      ] {
      let body = "{\"jsonrpc\":\"2.0\",\"id\":\{request_id},\"method\":\"tools/call\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/clientInfo\":{\"name\":\"raw-id-test\",\"version\":\"1\"}},\"name\":\"moonhub_create_issue\",\"arguments\":{\"repository\":\"alice/demo\",\"title\":\"must not execute\"}}}"
      let (status, data) = mcp_http_raw(
        port,
        write,
        body,
        "tools/call",
        tool_name=Some("moonhub_create_issue"),
      )
      assert_eq(status, 400)
      assert_true(data is { "error": { "code": Number(-32600, ..), .. }, .. })
    }
    let (_, data) = mcp_tool(port, write, "moonhub_list_issues", {
      "repository": Json("alice/demo"),
    })
    assert_true(
      data is { "result": { "structuredContent": { "items": [], .. }, .. }, .. },
    )
  })
}

///|
async test "MCP authentication origin and media checks reject before business operations" {
  @web_testkit.with_repository_test_app((port, pool, _, cookie, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, actor, "mcp", "read", 1)
    let request = mcp_request("tools/list", Map([]))
    let (status, data) = mcp_http(port, "invalid", request)
    assert_eq(status, 401)
    assert_true(
      data
      is { "error": { "data": { "code": String("unauthorized"), .. }, .. }, .. },
    )
    for
      (header, value) in [
        ("Origin", "https://attacker.invalid"),
        ("Origin", "null"),
        ("Sec-Fetch-Site", "cross-site"),
      ] {
      let (status, _) = mcp_http(port, read, request, overrides=[
        (header, value),
      ])
      assert_eq(status, 403)
    }
    let (status, _) = mcp_http(port, read, request, overrides=[
      ("Content-Type", "text/plain"),
    ])
    assert_eq(status, 415)
    let (status, _) = mcp_http(port, read, request, overrides=[
      ("Accept", "application/json"),
    ])
    assert_eq(status, 406)
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client.post("/-/mcp", request.stringify(), extra_headers={
      "Cookie": "\{cookie.name}=\{cookie.value}",
      "Content-Type": "application/json",
    })
    assert_eq(response.code, 401)
    assert_eq(
      response.headers.get("www-authenticate"),
      Some("Bearer realm=\"moonhub\""),
    )
    client.skip_response_body()
    @identity.revoke_access_token(
      pool,
      actor,
      @identity.access_tokens(pool, actor)[0].id,
    )
    let (status, _) = mcp_http(port, read, request)
    assert_eq(status, 401)
  })
}

///|
async test "MCP issue mutations reuse repository access and optimistic concurrency" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, actor, "reader", "read", 1)
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    let outsider = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "bob"),
      "outsider",
      "write",
      1,
    )
    let (status, data) = mcp_tool(port, read, "moonhub_create_issue", {
      "repository": Json("alice/demo"),
      "title": Json("denied"),
    })
    assert_eq(status, 403)
    assert_true(
      data
      is { "error": { "data": { "code": String("forbidden"), .. }, .. }, .. },
    )
    let (status, data) = mcp_tool(port, outsider, "moonhub_create_issue", {
      "repository": Json("alice/demo"),
      "title": Json("denied"),
    })
    assert_eq(status, 200)
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (status, data) = mcp_tool(port, write, "moonhub_create_issue", {
      "repository": Json("alice/demo"),
      "title": Json("MCP issue"),
      "description": Json("body"),
    })
    assert_eq(status, 200)
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "number": String("1"),
            "title": String("MCP issue"),
            "assignee": Null,
            "author": { "id": String(_), "display_name": String(_), .. },
            "edit_version": String("1"),
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, write, "moonhub_edit_issue", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "edit_version": Json("1"),
      "title": Json("Updated"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "edit_version": String("2"), .. },
          ..
        },
        ..
      },
    )
    let (_, stale) = mcp_tool(port, write, "moonhub_close_issue", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "edit_version": Json("1"),
    })
    assert_true(
      stale
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("stale_version"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, write, "moonhub_close_issue", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "edit_version": Json("2"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "status": String("closed"), .. },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, read, "moonhub_get_issue", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "issue": { "title": String("Updated"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    for
      name in [
        "moonhub_create_run", "moonhub_merge_merge_request", "moonhub_approve_merge_checks",
      ] {
      let args : Map[String, Json] = if name == "moonhub_create_run" {
        {
          "repository": Json("alice/demo"),
          "branch": Json("master"),
          "workflow": Json(".github/workflows/test.yml"),
        }
      } else {
        {
          "repository": Json("alice/demo"),
          "number": Json("1"),
          "version": Json("1"),
        }
      }
      let (status, _) = mcp_tool(port, write, name, args)
      assert_eq(status, 403)
    }
  })
}

///|
async test "MCP malformed tool calls and notifications cannot mutate repository state" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let write = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "mcp",
      "write",
      1,
    )
    let (bad, protocol) = mcp_http(
      port,
      write,
      mcp_request("tools/call", {
        "name": "moonhub_create_issue",
        "arguments": [],
      }),
    )
    assert_eq(bad, 400)
    assert_true(protocol is { "error": { "code": Number(-32602, ..), .. }, .. })
    let read = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "read",
      "read",
      1,
    )
    assert_eq(mcp_tool(port, read, "moonhub_create_issue", Map([])).0, 403)
    for
      (name, args) in [
        ("unknown", Map([])),
        ("moonhub_create_issue", { "repository": Json("alice/demo") }),
        (
          "moonhub_create_issue",
          { "repository": Json("alice/demo"), "title": Json(1) },
        ),
        (
          "moonhub_create_issue",
          {
            "repository": Json("alice/demo"),
            "title": Json("bad"),
            "admin": Json("true"),
          },
        ),
      ] {
      let (status, data) = mcp_tool(port, write, name, args)
      if name == "unknown" {
        assert_eq(status, 400)
        assert_true(data is { "error": { "code": Number(-32602, ..), .. }, .. })
      } else {
        assert_eq(status, 200)
        assert_true(
          data
          is {
            "result": {
              "isError": True,
              "structuredContent": {
                "error": { "code": String("invalid_request"), .. },
                ..
              },
              ..
            },
            ..
          },
        )
      }
    }
    let (status, data) = mcp_http(port, write, {
      "jsonrpc": "2.0",
      "method": "tools/call",
      "params": {
        "name": "moonhub_create_issue",
        "arguments": {
          "repository": "alice/demo",
          "title": "notification must not execute",
        },
      },
    })
    assert_eq(status, 400)
    assert_eq(data, Json::null())
    let (_, data) = mcp_tool(port, write, "moonhub_list_issues", {
      "repository": Json("alice/demo"),
    })
    assert_true(
      data is { "result": { "structuredContent": { "items": [], .. }, .. }, .. },
    )
    for value in ["../demo", "alice/demo/extra", "https://example.com"] {
      let (_, data) = mcp_tool(port, write, "moonhub_list_issues", {
        "repository": Json(value),
      })
      assert_true(data is { "result": { "isError": True, .. }, .. })
    }
  })
}

///|
test "MCP rate limiter bounds per-account requests and expires buckets" {
  let limit : RateLimit = { buckets: Map([]), }
  for i in 0..<120 {
    assert_true(limit.admit(@domain.UserId::new(1L), i.to_int64()))
  }
  assert_false(limit.admit(@domain.UserId::new(1L), 120L))
  assert_true(limit.admit(@domain.UserId::new(2L), 120L))
  assert_true(limit.admit(@domain.UserId::new(1L), 60000L))
  let full : RateLimit = { buckets: Map([]), }
  for i in 1..<=4096 {
    assert_true(full.admit(@domain.UserId::new(i.to_int64()), 0L))
  }
  assert_false(full.admit(@domain.UserId::new(4097L), 1L))
  assert_true(full.admit(@domain.UserId::new(4097L), 60000L))
  assert_eq(full.buckets.length(), 1)
}

///|
async test "MCP merge requests preserve version guards discussions and execution approval" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    let execute = @identity.create_access_token(
      pool, actor, "executor", "execute", 1,
    )
    let merge = @identity.create_access_token(pool, actor, "merger", "merge", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    ignore(
      @test_support.merge_test_commit(dir, "mcp-feature", base, "feature\n"),
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/build.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let (_, data) = mcp_tool(port, write, "moonhub_create_merge_request", {
      "repository": Json("alice/demo"),
      "title": Json("MCP MR"),
      "source": Json("mcp-feature"),
      "target": Json("master"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "number": String("1"), .. },
          ..
        },
        ..
      },
    )
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].state,
      "awaiting_approval",
    )
    let (status, checks) = mcp_tool(
      port,
      write,
      "moonhub_get_merge_request_checks",
      { "repository": Json("alice/demo"), "number": Json("1") },
    )
    assert_eq(status, 200)
    assert_true(
      checks
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "version": String("1"),
            "merge_readiness": {
              "status": String("blocked"),
              "code": String("checks_approval_required"),
              ..
            },
            ..
          },
          ..
        },
        ..
      },
    )
    for
      name in [
        "moonhub_get_merge_request", "moonhub_get_merge_request_diff", "moonhub_list_merge_discussions",
      ] {
      let (status, data) = mcp_tool(port, write, name, {
        "repository": Json("alice/demo"),
        "number": Json("1"),
      })
      assert_eq(status, 200)
      assert_true(data is { "result": { "isError": False, .. }, .. })
    }
    for
      (key, value) in [
        ("decision", "approved"),
        ("start_line", "1"),
        ("file_id", "partial"),
      ] {
      let invalid : Map[String, Json] = {
        "repository": "alice/demo",
        "number": "1",
        "version": "1",
        "body": "invalid",
      }
      invalid[key] = Json(value)
      let (_, rejected) = mcp_tool(
        port, write, "moonhub_comment_merge_request", invalid,
      )
      assert_true(rejected is { "result": { "isError": True, .. }, .. })
    }
    let (_, data) = mcp_tool(port, write, "moonhub_comment_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
      "body": Json("Review thread"),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    let discussion = @collaboration.list_merge_discussions(
        pool, scope, actor, mr, 1L,
      )[0]
    let (_, data) = mcp_tool(port, write, "moonhub_reply_merge_discussion", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "discussion": Json(discussion.id.to_string()),
      "body": Json("Reply"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "discussion_id": String(did),
            "reply_id": String(_),
            "resolved": False,
            "state_version": String("1"),
            ..
          },
          ..
        },
        ..
      } &&
      did == discussion.id.to_string(),
    )
    let (_, data) = mcp_tool(port, write, "moonhub_resolve_merge_discussion", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "discussion": Json(discussion.id.to_string()),
      "state_version": Json(discussion.state_version.to_string()),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "discussion_id": String(did),
            "reply_id": Null,
            "resolved": True,
            "state_version": String("2"),
            ..
          },
          ..
        },
        ..
      } &&
      did == discussion.id.to_string(),
    )
    assert_true(
      @collaboration.merge_discussion(pool, scope, actor, mr, discussion.id).resolved,
    )
    let (_, stale) = mcp_tool(port, write, "moonhub_reopen_merge_discussion", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "discussion": Json(discussion.id.to_string()),
      "state_version": Json(discussion.state_version.to_string()),
    })
    assert_true(
      stale
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("stale_version"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, write, "moonhub_edit_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "edit_version": Json("1"),
      "title": Json("Updated MR"),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    let (_, data) = mcp_tool(port, write, "moonhub_edit_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "edit_version": Json("1"),
      "title": Json("Stale MR"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (_, data) = mcp_tool(port, merge, "moonhub_merge_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (status, _) = mcp_tool(port, execute, "moonhub_merge_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_eq(status, 403)
    let (status, _) = mcp_tool(port, merge, "moonhub_approve_merge_checks", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_eq(status, 403)
    let (_, data) = mcp_tool(port, execute, "moonhub_approve_merge_checks", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("99"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].state,
      "awaiting_approval",
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_approve_merge_checks", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    assert_eq(@collaboration.merge_checks(pool, mr)[0].state, "pending")
    ignore(
      @test_support.merge_test_commit(
        dir,
        "mcp-feature",
        @gitops.branch_sha(dir, "mcp-feature"),
        "new version\n",
      ),
    )
    let (_, data) = mcp_tool(port, merge, "moonhub_merge_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    assert_eq(@collaboration.require_merge_request(pool, scope, 1L).version, 1L)
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    assert_eq(@collaboration.require_merge_request(pool, scope, 1L).version, 2L)
    let (_, data) = mcp_tool(port, write, "moonhub_get_merge_request_diff", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "version": String("1"), .. },
          ..
        },
        ..
      },
    )
  })
}

///|
async test "MCP discussion detail returns full context and paginates every reply" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, actor, "reader", "read", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let long_line = "x".repeat(120)
    let contents = (long_line + "\n").repeat(6)
    ignore(
      @test_support.merge_test_commit(dir, "mcp-discussion", base, contents),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "MCP discussion detail", "", "mcp-discussion", "master",
      false,
    )
    let root_body = "R".repeat(700)
    let prepared = @collaboration.prepare_anchored_merge_discussion(
      pool,
      scope,
      actor,
      mr,
      dir,
      1L,
      None,
      "README.md",
      "new",
      1L,
      6L,
      root_body,
    )
    let discussion_id = @collaboration.create_prepared_merge_discussion(
      pool, scope, actor, mr, prepared,
    )
    for i in 0..<51 {
      ignore(
        @collaboration.reply_merge_discussion(
          pool,
          scope,
          actor,
          mr,
          discussion_id,
          "reply \{i}",
        ),
      )
    }
    let base_args = {
      "repository": Json("alice/demo"),
      "number": Json(mr.number.to_string()),
    }
    let (_, overview) = mcp_tool(
      port, read, "moonhub_list_merge_discussions", base_args,
    )
    assert_true(
      overview
      is {
        "result": {
          "structuredContent": {
            "items": [
              {
                "root": { "body": String(_), "body_truncated": True, .. },
                "replies": Array(overview_replies),
                "reply_count": String("51"),
                "anchor": {
                  "context": String(_),
                  "context_truncated": True,
                  ..
                },
                ..
              },
            ],
            ..
          },
          ..
        },
        ..
      } &&
      overview_replies.length() == 3,
    )
    let first_page_args = {
      "repository": Json("alice/demo"),
      "number": Json(mr.number.to_string()),
      "discussion": Json(discussion_id.to_string()),
      "page": Json("1"),
    }
    let (_, first_page) = mcp_tool(
      port, read, "moonhub_list_merge_discussions", first_page_args,
    )
    assert_true(
      first_page
      is {
        "result": {
          "structuredContent": {
            "discussion": {
              "root": { "body": String(full_root), "body_truncated": False, .. },
              "replies": Array(first_replies),
              "reply_count": String("51"),
              "anchor": {
                "context": String(full_context),
                "context_truncated": False,
                ..
              },
              ..
            },
            "has_more": True,
            ..
          },
          ..
        },
        ..
      } &&
      full_root == root_body &&
      full_context.iter().count() > 512 &&
      first_replies.length() == 50 &&
      first_replies[0] is { "body": String("reply 0"), .. },
    )
    let second_page_args = {
      "repository": Json("alice/demo"),
      "number": Json(mr.number.to_string()),
      "discussion": Json(discussion_id.to_string()),
      "page": Json("2"),
    }
    let (_, second_page) = mcp_tool(
      port, read, "moonhub_list_merge_discussions", second_page_args,
    )
    assert_true(
      second_page
      is {
        "result": {
          "structuredContent": {
            "discussion": {
              "replies": [{ "body": String("reply 50"), .. }],
              ..
            },
            "has_more": False,
            ..
          },
          ..
        },
        ..
      },
    )
  })
}

///|
async test "MCP CI tools create query cancel rerun and reject out of scope log reads" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let execute = @identity.create_access_token(
      pool, actor, "executor", "execute", 1,
    )
    let outsider = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "bob"),
      "outsider",
      "read",
      1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="workflow_dispatch",
        new="pull_request",
      ),
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let (_, data) = mcp_tool(port, execute, "moonhub_create_run", {
      "repository": Json("alice/demo"),
      "branch": Json("master"),
      "workflow": Json(".github/workflows/build.yml"),
      "jobs": ["build"],
    })
    guard data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "number": String(number), .. },
          ..
        },
        ..
      } else {
      fail("run missing")
    }
    let (_, watched) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "timeout": Json("1"),
    })
    assert_true(
      watched
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "status": String("timed_out"),
            "result": {
              "run": { "status": String("queued" | "running"), .. },
              ..
            },
            ..
          },
          ..
        },
        ..
      },
      msg=watched.stringify(),
    )
    let (_, rejected_wait) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "timeout": Json("26"),
    })
    assert_true(
      rejected_wait
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "status": Number(400, ..), .. },
            ..
          },
          ..
        },
        ..
      },
      msg=rejected_wait.stringify(),
    )
    let coordinator = @runtime.Coordinator::new(pool)
    let provider_token = @identity.random_hex(32)
    let attempt_token = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "mcp-test-provider",
        provider_token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let assignment = coordinator
      .claim(provider_token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token,
      })
      .unwrap()
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.start(attempt, attempt_token, 1))
    ignore(
      coordinator.append_log(attempt, attempt_token, {
        version: 1,
        sequence: "1",
        step_id: "check",
        stream: "stdout",
        text: "MCP log output\n",
      }),
    )
    let (_, logs) = mcp_tool(port, execute, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json(assignment.attempt_id),
    })
    assert_true(
      logs
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "chunks": [{ "text": String("MCP log output\n"), .. }],
            "has_more": False,
            "complete": False,
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_get_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "run": { "run_id": String(_), "run_attempt": String(_), .. },
            "jobs": [
              {
                "attempt_id": String(_),
                "actual_conclusion": _,
                "reused_from": _,
                ..
              },
              ..,
            ],
            ..
          },
          ..
        },
        ..
      },
    )
    let (status, rest) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/runs/" + number,
      execute,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard rest is Object(full) &&
      full.get("run") is Some(Object(identity)) &&
      full.get("jobs") is Some(Array(jobs)) else {
      fail("invalid run detail")
    }
    for key in ["attempts", "deployments"] {
      assert_true(full.contains(key))
      full.remove(key)
    }
    assert_true(identity.contains("context"))
    identity.remove("context")
    for job in jobs {
      guard job is Object(fields) else { fail("invalid job") }
      for key in ["environment", "scheduling_error"] {
        assert_true(fields.contains(key))
        fields.remove(key)
      }
    }
    assert_true(
      data is { "result": { "structuredContent": compact, .. }, .. } &&
      compact == rest,
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_list_runs", {
      "repository": Json("alice/demo"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "items": [_, ..], .. },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, outsider, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json("1"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (_, data) = mcp_tool(port, execute, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json("999"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (_, data) = mcp_tool(port, execute, "moonhub_cancel_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    let (_, pending) = mcp_tool(port, execute, "moonhub_rerun_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(pending is { "result": { "isError": True, .. }, .. })
    ignore(
      coordinator.complete(attempt, attempt_token, {
        version: 1,
        conclusion: "cancelled",
        last_log_sequence: "1",
        outputs: Map([]),
      }),
    )
    let (_, completed) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(
      completed
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "status": String("completed"),
            "result": { "run": { "conclusion": String("cancelled"), .. }, .. },
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_rerun_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
  })
}

///|
async test "MCP HTTP handles unsupported methods malformed JSON and oversized bodies" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let token = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "mcp",
      "read",
      1,
    )
    for verb in [@http.Get, @http.Delete] {
      let client = @http.Client("http://127.0.0.1:\{port}")
      defer client.close()
      client.request(verb, "/-/mcp")
      let response = client.end_request()
      assert_eq(response.code, 405)
      assert_eq(response.headers.get("allow"), Some("POST"))
      client.skip_response_body()
    }
    for body in ["{", " ".repeat(65537)] {
      let client = @http.Client("http://127.0.0.1:\{port}")
      defer client.close()
      let response = client.post("/-/mcp", body, extra_headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
      })
      assert_eq(response.code, 400)
      let result = @json.parse(client.read_all().text())
      assert_true(result is { "error": Object(_), .. })
    }
  })
}

///|
async test "MCP explicit origin policy and rate limits are isolated per application" {
  @web_testkit.with_repository_test_app((_, pool, root, _, _) => {
    let token = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "mcp",
      "read",
      1,
    )
    let fixture_module : @moonback.Module = Module(ctx => {
      ctx.provide(@web_context.diff_executor_key, @gitops.DiffExecutor::new())
      ctx.provide(@web_context.config_db_pool, pool)
      ctx.provide(@web_context.config_root, root)
      ctx.provide(
        @web_context.config_ssh_addresses, @repository.no_ssh_address_config,
      )
      ctx.provide(
        @web_context.pipeline_coordinator_key,
        @runtime.Coordinator::new(pool),
      )
      ctx.provide(allowed_origins_key, ["https://trusted.example"])
      ctx.use_(mcp_module)
    })
    let first = @moonback.App(
      Module(ctx => ctx.mount("/-/mcp", App(fixture_module))),
    )
    defer first.close()
    let second = @moonback.App(
      Module(ctx => ctx.mount("/-/mcp", App(fixture_module))),
    )
    defer second.close()
    @async.with_task_group(group => {
      let listener = @moonback.listen(port=0)
      let server = group.spawn(() => first.serve(listener))
      defer server.cancel()
      let other_listener = @moonback.listen(port=0)
      let other_server = group.spawn(() => second.serve(other_listener))
      defer other_server.cancel()
      let request = mcp_request("server/discover", Map([]))
      let (status, _) = mcp_http(listener.addr.port(), token, request, overrides=[
        ("Origin", "https://trusted.example"),
        ("Sec-Fetch-Site", "cross-site"),
      ])
      assert_eq(status, 200)
      let (status, _) = mcp_http(listener.addr.port(), token, request, overrides=[
        ("Origin", "https://trusted.example, https://evil.example"),
      ])
      assert_eq(status, 403)
      for _ in 1..<120 {
        assert_eq(mcp_http(listener.addr.port(), token, request).0, 200)
      }
      assert_eq(mcp_http(listener.addr.port(), token, request).0, 429)
      assert_eq(mcp_http(other_listener.addr.port(), token, request).0, 200)
    })
  })
}

///|
async test "MCP propagates redacted internal errors instead of business-error results" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let token = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      "mcp",
      "write",
      1,
    )
    ignore(@db_test.reject_issue_write(pool))
    let (status, result) = mcp_tool(port, token, "moonhub_create_issue", {
      "repository": Json("alice/demo"),
      "title": Json("Should roll back"),
    })
    assert_eq(status, 500)
    assert_true(result is { "error": { "code": Number(-32603, ..), .. }, .. })
    assert_false(result.stringify().contains("private-secret"))
    let (_, result) = mcp_tool(port, token, "moonhub_list_issues", {
      "repository": Json("alice/demo"),
    })
    assert_true(
      result
      is { "result": { "structuredContent": { "items": [], .. }, .. }, .. },
    )
  })
}

///|
async test "MCP merge submission requires the merge scope and creates the existing merge job" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let merge = @identity.create_access_token(pool, actor, "merger", "merge", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "mcp-merge",
        @gitops.branch_sha(dir, "master"),
        "merge\n",
      ),
    )
    let (_, data) = mcp_tool(port, merge, "moonhub_create_merge_request", {
      "repository": Json("alice/demo"),
      "title": Json("Merge me"),
      "source": Json("mcp-merge"),
      "target": Json("master"),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    let (status, data) = mcp_tool(port, merge, "moonhub_merge_merge_request", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
    })
    assert_eq(status, 200)
    assert_true(data is { "result": { "isError": False, .. }, .. })
    assert_true(@collaboration.run_next_merge_job(pool, root))
    assert_eq(
      @collaboration.require_merge_request(pool, scope, 1L).status,
      "merged",
    )
  })
}

///|
async test "MCP structured diff and inline comments use the same fixed document" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "structured mcp", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let _ = @test_support.merge_test_commit(
      dir,
      "structured",
      @gitops.branch_sha(dir, "master"),
      "mcp content\n",
    )
    let _ = @collaboration.create_merge_request(
      pool, scope, dir, actor, "MCP diff", "", "structured", "master", false,
    )
    let (_, manifest) = mcp_tool(
      port,
      token,
      "moonhub_get_merge_request_diff",
      {
        "repository": Json("alice/demo"),
        "number": Json("1"),
        "format": Json("structured"),
      },
    )
    guard manifest
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "version": String("1"),
            "files": Array(files),
            ..
          },
          ..
        },
        ..
      } else {
      fail("missing MCP manifest")
    }
    let file = files
      .iter()
      .find_first(f => f is { "new_path": String("README.md"), .. })
      .unwrap()
    guard file is { "id": String(file_id), .. } else { fail("missing file ID") }
    let (_, result) = mcp_tool(port, token, "moonhub_get_merge_request_diff", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
      "format": Json("structured"),
      "file_id": Json(file_id),
      "context_lines": Json("23"),
    })
    guard result
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "document_id": String(document_id),
            "document": {
              "sections": Array(
                [
                  { "hunks": Array([{ "id": String(hunk_id), .. }, ..]), .. },
                  ..,
                ],
              ),
              ..
            },
            ..
          },
          ..
        },
        ..
      } else {
      fail("missing MCP document")
    }
    let args : Map[String, Json] = {
      "repository": Json("alice/demo"),
      "number": Json("1"),
      "version": Json("1"),
      "body": Json("MCP anchored review"),
      "path": Json("README.md"),
      "side": Json("new"),
      "start_line": Json("1"),
      "document_id": Json("0".repeat(64)),
      "file_id": Json(file_id),
      "hunk_id": Json(hunk_id),
      "mode": Json("line"),
      "ignore_comments": Json::boolean(false),
      "ignore_tests": Json::boolean(false),
      "context_lines": Json("23"),
    }
    let (status, stale) = mcp_tool(
      port, token, "moonhub_comment_merge_request", args,
    )
    assert_eq(status, 200)
    assert_true(
      stale
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("stale_version"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    args.set("document_id", Json(document_id))
    let (_, result) = mcp_tool(
      port, token, "moonhub_comment_merge_request", args,
    )
    assert_true(
      result
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "discussion_id": String(_),
            "reply_id": Null,
            "resolved": False,
            "state_version": String("1"),
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, result) = mcp_tool(port, token, "moonhub_list_merge_discussions", {
      "repository": Json("alice/demo"),
      "number": Json("1"),
    })
    assert_true(
      result
      is {
        "result": {
          "structuredContent": {
            "items": Array(
              [{ "anchor": { "context": String(context), .. }, .. }, ..],
            ),
            ..
          },
          ..
        },
        ..
      } &&
      context.contains("mcp content"),
    )
  })
}

///|
async test "MCP manifest queue failure uses the tool isError response" {
  let executor = @gitops.DiffExecutor::new()
  @web_testkit.with_repository_test_app(
    (port, pool, root, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "busy mcp", "write", 1,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      ignore(
        @test_support.merge_test_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "master"),
          "changed\n",
        ),
      )
      ignore(
        @collaboration.create_merge_request(
          pool, scope, dir, actor, "Busy MCP", "", "feature", "master", false,
        ),
      )
      executor.slots.acquire()
      defer executor.slots.release()
      let (status, json) = mcp_tool(
        port,
        token,
        "moonhub_get_merge_request_diff",
        {
          "repository": Json("alice/demo"),
          "number": Json("1"),
          "format": Json("structured"),
        },
      )
      assert_eq(status, 200)
      assert_true(
        json
        is {
          "result": {
            "isError": True,
            "content": Array([{ "text": String(message), .. }]),
            ..
          },
          ..
        } &&
        message.contains("queue wait exceeded"),
      )
    },
    diff_executor=executor,
  )
}

///|
async test "large diff shares REST, MCP, SSR, and comment identity across cache misses" {
  let executor = @gitops.DiffExecutor::new(cache_limit_bytes=0L)
  @web_testkit.with_repository_test_app(
    (port, pool, root, cookie, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "large diff", "write", 1,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let shared = "x\n".repeat(20000)
      let base = @test_support.merge_test_commit(
        dir,
        "large-base",
        @gitops.branch_sha(dir, "master"),
        shared + "old",
      )
      let head = @test_support.merge_test_commit(
        dir,
        "large-head",
        base,
        shared + "new",
      )
      let _ = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Large", "", "large-head", "large-base", false,
      )
      let file_id = executor.manifest(dir, base, head).files[0].id
      let url = "/repos/alice/demo/mrs/1/diff?version=1&format=structured&file_id=" +
        file_id
      let (status, rest) = @web_testkit.api_request(
        port,
        url,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      guard rest
        is {
          "engine": String("git-myers/1"),
          "document_id": String(id),
          "options": {
            "mode": String("line"),
            "ignore_comments": False,
            "ignore_tests": False,
            ..
          },
          ..
        } else {
        fail("missing fallback")
      }
      let (_, mcp) = mcp_tool(port, token, "moonhub_get_merge_request_diff", {
        "repository": "alice/demo",
        "number": "1",
        "version": "1",
        "format": "structured",
        "file_id": file_id,
      })
      assert_true(
        mcp
        is {
          "result": {
            "structuredContent": { "document_id": String(other), .. },
            ..
          },
          ..
        } &&
        other == id,
      )
      let (_, comment) = mcp_tool(
        port,
        token,
        "moonhub_comment_merge_request",
        {
          "repository": "alice/demo",
          "number": "1",
          "version": "1",
          "body": "Last line",
          "path": "README.md",
          "side": "new",
          "start_line": "20001",
          "document_id": id,
          "file_id": file_id,
          "hunk_id": "0:0",
          "mode": "line",
          "ignore_comments": false,
          "ignore_tests": false,
        },
      )
      assert_true(comment is { "result": { "isError": False, .. }, .. })
      let (_, html) = @web_testkit.http_get_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1?tab=changes&version=1&file_id=" + file_id,
        cookie,
      )
      assert_true(
        html.contains("<strong>Large file</strong>") &&
        html.contains("new 20001: new"),
      )
    },
    moondiff=true,
    diff_executor=executor,
  )
}
