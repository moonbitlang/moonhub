///|
test "MCP discovery describes closing directives preview and link-only issue argument" {
  for
    name in [
      "moonhub_create_merge_request", "moonhub_edit_merge_request", "moonhub_get_merge_request",
      "moonhub_merge_merge_request",
    ] {
    let tool = tool_catalog().filter(tool => tool.call.name() == name)[0]
    guard ToJson::to_json(tool.definition())
      is { "description": String(description), .. } else {
      fail("missing tool description")
    }
    assert_true(description.contains("closing_issue_numbers"), msg=name)
    assert_true(description.contains("merge"), msg=name)
    if name == "moonhub_create_merge_request" ||
      name == "moonhub_edit_merge_request" {
      guard ToJson::to_json(tool.definition())
        is {
          "inputSchema": {
            "properties": {
              "description": { "description": String(help), .. },
              ..
            },
            ..
          },
          ..
        } else {
        fail("missing description schema help")
      }
      assert_true(help.contains("Closes #123"))
    }
    if name == "moonhub_create_merge_request" {
      guard ToJson::to_json(tool.definition())
        is {
          "inputSchema": {
            "properties": { "issue": { "description": String(help), .. }, .. },
            ..
          },
          ..
        } else {
        fail("missing related issue schema help")
      }
      assert_true(help.contains("only links"))
    }
  }
}
