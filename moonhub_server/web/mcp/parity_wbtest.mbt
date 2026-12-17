///|
async test "REST and MCP share issue versions, assignment and response fields" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "parity", "write", 1)
    let read = @identity.create_access_token(pool, actor, "reader", "read", 1)
    let path = "/repos/alice/demo/issues"
    let (status, created) = @web_testkit.api_request(
      port,
      path,
      write,
      Some({ "title": "Shared", "assignee": actor.id.to_string() }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard created
      is {
        "number": String(number),
        "edit_version": String(version),
        "description": String(""),
        ..
      } else {
      fail("unexpected issue")
    }
    let args : Map[String, Json] = {
      "repository": "alice/demo",
      "number": Json(number),
      "edit_version": Json(version),
      "assignee": Json::null(),
    }
    assert_eq(mcp_tool(port, read, "moonhub_edit_issue", args).0, 403)
    let (_, result) = mcp_tool(port, write, "moonhub_edit_issue", args)
    guard result
      is {
        "result": { "isError": False, "structuredContent": updated, .. },
        ..
      } else {
      fail("edit failed")
    }
    assert_true(updated is { "assignee": Null, .. })
    let detail = path + "/" + number
    let (_, data) = @web_testkit.api_request(
      port,
      detail,
      read,
      None,
      prefix="/-/api/v1",
    )
    guard data is { "issue": issue, .. } else { fail("missing issue") }
    assert_true(issue == updated)
    let stale = Some(Json::object({ "edit_version": Json(version) }))
    assert_eq(
      @web_testkit.api_request(
        port,
        detail + "/close",
        write,
        stale,
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        detail + "/close",
        read,
        stale,
        prefix="/-/api/v1",
      ).0,
      403,
    )
    args["edit_version"] = Json("0")
    assert_true(
      mcp_tool(port, write, "moonhub_edit_issue", args).1
      is { "result": { "isError": True, .. }, .. },
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        detail + "/edit",
        write,
        Some({ "edit_version": "0" }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
  })
}
