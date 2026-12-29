///|
test "all tools publish argument and success schemas" {
  let catalog = tool_catalog()
  assert_eq(catalog.length(), 53)
  let seen : Map[String, Bool] = Map([])
  for tool in catalog {
    assert_false(seen.contains(tool.call.name()))
    seen[tool.call.name()] = true
    guard ToJson::to_json(tool.definition())
      is {
        "inputSchema": {
          "properties": Object(properties),
          "required": Array(required),
          "additionalProperties": False,
          ..
        },
        ..
      } else {
      fail(tool.call.name())
    }
    assert_eq(
      required.length(),
      tool.arguments.filter(a => a.required).length(),
    )
    assert_eq(properties.length(), tool.arguments.length())
    if tool.call
      is Repository(ReviewMergeRequest | MergeMergeRequest | JumpMergeQueue) {
      let keys = [
        "repository", "number", "target", "merge_base_sha", "check_generation",
      ]
      if tool.call is Repository(ReviewMergeRequest) {
        keys.push("commit_id")
        keys.push("decision")
      } else {
        keys.push("sha")
        keys.push("edit_version")
      }
      assert_eq(required.length(), keys.length())
      for key in keys {
        assert_true(required.contains(Json(key)), msg=key)
      }
    }
    for spec in tool.arguments {
      assert_true(properties.contains(spec.name))
      assert_eq(required.contains(Json(spec.name)), spec.required)
    }
    guard ToJson::to_json(tool.output_schema())
      is { "anyOf": Array(variants), .. } else {
      fail(tool.call.name())
    }
    assert_true(variants.length() >= 2)
  }
}

///|
async test "REST and MCP share issue data and distinguish omitted and cleared assignments" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let path = "/repos/alice/demo/issues"
    let (status, issue) = @web_testkit.api_request(
      port,
      path,
      write,
      Some({ "title": "assign", "assignee": alice.id.to_string() }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard issue
      is {
        "number": String(number),
        "assignee": { "id": String(id), .. },
        "edit_version": String(version),
        ..
      } else {
      fail("assignment missing")
    }
    assert_eq(id, alice.id.to_string())
    let (_, detail) = mcp_tool(port, write, "moonhub_get_issue", {
      "repository": "alice/demo",
      "number": number,
    })
    assert_true(
      detail
      is { "result": { "structuredContent": { "issue": other, .. }, .. }, .. } &&
      other == issue,
    )
    let edit = path + "/" + number + "/edit"
    let (_, renamed) = @web_testkit.api_request(
      port,
      edit,
      write,
      Some({ "edit_version": version, "title": "renamed" }),
      prefix="/-/api/v1",
    )
    guard renamed
      is {
        "assignee": { "id": String(same), .. },
        "edit_version": String(next),
        ..
      } else {
      fail("lost assignment")
    }
    assert_eq(same, id)
    let (_, cleared) = mcp_tool(port, write, "moonhub_edit_issue", {
      "repository": "alice/demo",
      "number": number,
      "edit_version": next,
      "assignee": null,
    })
    assert_true(
      cleared
      is { "result": { "structuredContent": { "assignee": Null, .. }, .. }, .. },
    )
    let (bad, _) = @web_testkit.api_request(
      port,
      path + "?assigned=invalid",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(bad, 400)
    let (bad, _) = @web_testkit.api_request(
      port,
      path,
      write,
      Some({ "title": "bad", "assignee": "0" }),
      prefix="/-/api/v1",
    )
    assert_eq(bad, 400)
  })
}

///|
/// Check the subset of JSON Schema emitted by output_schema, including nested
/// required keys and every element of arrays returned by HTTP tools.
fn conforms(schema : Json, value : Json) -> Bool {
  guard schema is Object(rules) else { return false }
  if rules.get("enum") is Some(Array(options)) {
    return options.contains(value)
  }
  if rules.get("anyOf") is Some(Array(options)) {
    return options.iter().any(option => conforms(option, value))
  }
  match (rules.get("type"), value) {
    (Some(String("object")), Object(fields)) => {
      if rules.get("required") is Some(Array(keys)) {
        for key in keys {
          guard key is String(k) && fields.contains(k) else { return false }
        }
      }
      if rules.get("properties") is Some(Object(properties)) {
        for key, child in properties {
          if fields.get(key) is Some(v) && !conforms(child, v) {
            return false
          }
        }
      }
      if rules.get("additionalProperties") is Some(child) {
        for _, v in fields {
          if !conforms(child, v) {
            return false
          }
        }
      }
      true
    }
    (Some(String("array")), Array(items)) =>
      rules.get("items") is Some(child) &&
      items.iter().all(item => conforms(child, item))
    (Some(String("integer")), Number(n, ..)) => n == n.to_int64().to_double()
    (Some(String("boolean")), True | False)
    | (Some(String("string")), String(_))
    | (Some(String("null")), Null) => true
    _ => false
  }
}

///|
test "all output schemas accept encoded responses, alternative branches and tool errors" {
  let error = ToJson::to_json(@v1.ToolErrorResponse::{
    error: { status: 403, code: "forbidden", message: "Denied", },
  })
  for tool in tool_catalog() {
    let schema = ToJson::to_json(tool.output_schema())
    guard schema is { "anyOf": Array(variants), .. } else {
      fail(tool.call.name())
    }
    assert_eq(variants.length(), tool.outputs.length() + 1)
    for i, output in tool.outputs {
      let example = output.encoded_example()
      guard conforms(variants[i], example) else { fail(tool.call.name()) }
      guard example is Object(fields) else { fail(tool.call.name()) }
      for key, _ in fields {
        let missing = fields.copy()
        missing.remove(key)
        guard !conforms(variants[i], Json::object(missing)) else {
          fail(tool.call.name() + " missing " + key)
        }
      }
    }
    assert_true(conforms(schema, error))
    assert_false(
      conforms(schema, { "error": { "message": "missing status and code" } }),
    )
    assert_false(conforms(schema, { "items": [false], "has_more": false }))
    if tool.call.name() == "moonhub_watch_run" ||
      tool.call.name() == "moonhub_wait_merge_request_checks" {
      assert_false(conforms(schema, { "status": "blocked", "result": null }))
      assert_true(conforms(schema, { "status": "timed_out", "result": null }))
    }
  }
}

///|
test "compact run omits only context and compact MR omits REST metadata" {
  guard Output::CompactRunDetail.encoded_example()
    is { "run": Object(compact), .. } &&
    Output::RunResponse.encoded_example() is Object(full) else {
    fail("invalid run")
  }
  assert_true(full.contains("context"))
  full.remove("context")
  assert_true(Json::object(full) == Json::object(compact))
  guard Output::CompactMergeRequest.encoded_example() is Object(mr) else {
    fail("invalid MR")
  }
  assert_eq(mr.length(), 4)
  assert_true(
    mr.contains("mr") &&
    mr.contains("checks") &&
    mr.contains("activity") &&
    mr.contains("has_more"),
  )
}

///|
test "numeric discovery constraints survive descriptions and match operation-specific decoding" {
  let positive = "^[1-9][0-9]*$"
  let nonnegative = "^(0|[1-9][0-9]*)$"
  let page = "^([1-9][0-9]{0,4}|100000)$"
  for
    (name, key, pattern, good, bad) in [
      ("create_merge_request", "issue", positive, "1", "0"),
      ("merge_merge_request", "edit_version", positive, "9", "01"),
      ("jump_merge_queue", "edit_version", positive, "1", "0"),
      ("set_variable", "version", nonnegative, "0", "-1"),
      ("review_merge_request", "check_generation", positive, "3", "0"),
      ("merge_merge_request", "check_generation", positive, "3", "0"),
      ("jump_merge_queue", "check_generation", positive, "3", "0"),
      ("approve_merge_checks", "check_generation", positive, "1", "0"),
      ("delete_variable", "version", positive, "1", "0"),
      ("list_issues", "page", page, "100000", "100001"),
      ("comment_merge_request", "diff_page", page, "100000", "100001"),
      ("watch_run", "timeout", "^([1-9]|1[0-9]|2[0-5])$", "25", "26"),
    ] {
    let tool = tool_catalog()
      .iter()
      .find_first(t => t.call.name() == "moonhub_" + name)
      .unwrap()
    guard ToJson::to_json(tool.definition())
      is { "inputSchema": { "properties": Object(props), .. }, .. } &&
      props.get(key) is Some({ "pattern": String(found), .. }) else {
      fail(name)
    }
    assert_eq(found, pattern)
    let args : Map[String, Json] = Map([])
    for spec in tool.arguments {
      if spec.required {
        args[spec.name] = if spec.constraint is Sha {
          Json("a".repeat(40))
        } else {
          Json("1")
        }
        if spec.name == "repository" {
          args[spec.name] = Json("alice/demo")
        }
      }
    }
    if name == "review_merge_request" {
      args["decision"] = "approved"
    }
    if name == "comment_merge_request" {
      args["base_sha"] = Json("a".repeat(40))
      args["head_sha"] = Json("b".repeat(40))
      args["target"] = "master"
      args["path"] = "file"
      args["side"] = "new"
      args["start_line"] = "1"
    }
    args[key] = Json(good)
    ignore(tool.decode(args))
    for invalid in [Json(bad), Json(1), Json("9223372036854775808")] {
      args[key] = invalid
      try ignore(tool.decode(args)) catch {
        @domain.BadRequest(message~) => assert_true(message.contains(key))
        err => raise err
      } noraise {
        _ => fail(name + " accepted invalid " + key)
      }
    }
  }
}

///|
test "branch policy selectors and queue options have closed shapes" {
  let tool = tool_catalog()
    .iter()
    .find_first(t => t.call.name() == "moonhub_set_branch_protection")
    .unwrap()
  let args : Map[String, Json] = {
    "repository": "alice/demo",
    "branch": "main",
    "required_approvals": "1",
    "allow_self_approval": false,
    "required_checks": [],
  }
  ignore(tool.decode(args))
  for
    queue in [
      Json::null(),
      Json::empty_object(),
      (
        {
          "build_concurrency": "100",
          "timeout_minutes": 1440,
          "only_passing": true,
        } : Json),
    ] {
    args["merge_queue"] = queue
    ignore(tool.decode(args))
  }
  for
    (key, value) in [
      ("merge_queue", ({ "extra": true } : Json)),
      ("merge_queue", { "minimum_batch": 0 }),
      ("merge_queue", { "maximum_batch": "101" }),
      ("merge_queue", { "only_passing": null }),
      (
        "required_checks",
        [{ "kind": "workflow", "workflow": "ci", "name": "x" }],
      ),
      ("required_checks", [{ "kind": "job", "workflow": "ci" }]),
      (
        "required_checks",
        [{ "kind": "workflow", "workflow": "ci", "extra": true }],
      ),
      (
        "required_checks",
        Json(Array::make(17, ({ "kind": "workflow", "workflow": "ci" } : Json))),
      ),
    ] {
    args["merge_queue"] = Json::null()
    args[key] = value
    try ignore(tool.decode(args)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid " + key)
    }
  }
}

///|
test "operation specific enums reject invalid values without echoing them" {
  for
    (name, key, allowed) in [
      ("list_merge_requests", "status", ["open", "closed", "merged"]),
      ("list_issues", "status", ["open", "closed"]),
      ("list_merge_discussions", "filter", ["all", "unresolved", "resolved"]),
      ("list_inbox", "filter", ["unread", "all", "reviews", "assigned"]),
      ("get_merge_request_diff", "format", ["patch", "structured"]),
      ("get_merge_request_diff", "mode", ["lexical", "ast", "line"]),
    ] {
    let tool = tool_catalog()
      .iter()
      .find_first(t => t.call.name() == "moonhub_" + name)
      .unwrap()
    guard ToJson::to_json(tool.definition())
      is { "inputSchema": { "properties": Object(props), .. }, .. } &&
      props.get(key) is Some({ "enum": choices, .. }) else {
      fail(name)
    }
    assert_eq(choices, ToJson::to_json(allowed))
    let args : Map[String, Json] = Map([])
    for spec in tool.arguments {
      if spec.required {
        args[spec.name] = Json("1")
        if spec.name == "repository" {
          args[spec.name] = Json("alice/demo")
        }
      }
    }
    for value in allowed {
      args[key] = Json(value)
      ignore(tool.decode(args))
    }
    args[key] = Json("sensitive-marker")
    try ignore(tool.decode(args)) catch {
      @domain.BadRequest(message~) =>
        assert_true(
          message.contains(key) && !message.contains("sensitive-marker"),
        )
      err => raise err
    } noraise {
      _ => fail("invalid enum accepted")
    }
  }
}

///|
test "RPC errors distinguish absent ids, version data and access failures" {
  let parse_error = rpc_error(None, -32700, "parse", None)
  assert_eq(
    parse_error,
    (
      { "jsonrpc": "2.0", "error": { "code": -32700, "message": "parse" } } :
      Json),
  )
  let mismatch = rpc_error(
    Some(Text("q")),
    -32022,
    "version",
    Some(
      UnsupportedVersion({ supported: [protocol_version], requested: "old", }),
    ),
  )
  assert_true(
    mismatch
    is {
      "id": "q",
      "error": {
        "data": {
          "requested": "old",
          "supported": Array([String(version)]),
          ..
        },
        ..
      },
      ..
    } &&
    version == protocol_version,
  )
  let denied = rpc_error(
    Some(Integer(17.0, "17")),
    403,
    "denied",
    Some(AccessError({ code: "forbidden", })),
  )
  assert_true(
    denied
    is { "id": 17, "error": { "data": { "code": "forbidden", .. }, .. }, .. },
  )
}

///|
test "decoded tool calls own their parameters and cannot switch operations" {
  let fields : Map[String, Json] = {
    "repository": "alice/demo",
    "number": "7",
    "edit_version": "3",
  }
  let tools = tool_catalog()
  let close = tools
    .iter()
    .find_first(t => t.call.name() == "moonhub_close_issue")
    .unwrap()
  let request = close.decode(fields)
  fields["number"] = "90"
  fields["edit_version"] = "42"
  guard request is Repository(repo, ChangeIssue(number, Close(input))) else {
    fail("wrong issue operation")
  }
  assert_eq(repo.path(), "alice/demo")
  assert_eq(number.0, 7L)
  assert_eq(input.edit_version.0, 3L)
  let set = tools
    .iter()
    .find_first(t => t.call.name() == "moonhub_set_branch_protection")
    .unwrap()
  let remove = tools
    .iter()
    .find_first(t => t.call.name() == "moonhub_remove_branch_protection")
    .unwrap()
  let branch : Map[String, Json] = {
    "repository": "alice/demo",
    "branch": "main",
  }
  assert_true(remove.decode(branch) is Protection(_, "main", None))
  try ignore(set.decode(branch)) catch {
    @domain.BadRequest(_) => ()
    err => raise err
  } noraise {
    _ => fail("a missing policy must not remove branch protection")
  }
}

///|
test "legacy PR code versions prompt upgrades" {
  for tool in tool_catalog() {
    if tool.call
      is Repository(
        ReviewMergeRequest
        | MergeMergeRequest
        | ApproveMergeChecks
        | ReplyMergeDiscussion
        | EditMergeRequest
        | JumpMergeQueue
        | RequestMergeReview
        | CommentMergeRequest,
      ) {
      try ignore(tool.decode({ "version": "1" })) catch {
        @domain.BadRequest(message~) =>
          assert_true(message.contains("Upgrade your client"))
        err => raise err
      } noraise {
        _ => fail(tool.call.name())
      }
    }
  }
}
