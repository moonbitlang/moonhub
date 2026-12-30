///|
async test "REST and MCP share issue data and distinguish omitted and cleared assignments" {
  @web_testkit.with_server(app_module, (port, pool, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let path = "/repos/alice/demo/issues"
    let (status, issue) = @http_test.api_request(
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
    let (_, renamed) = @http_test.api_request(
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
    let (bad, _) = @http_test.api_request(
      port,
      path + "?assigned=invalid",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(bad, 400)
    let (bad, _) = @http_test.api_request(
      port,
      path,
      write,
      Some({ "title": "bad", "assignee": "0" }),
      prefix="/-/api/v1",
    )
    assert_eq(bad, 400)
  })
}
