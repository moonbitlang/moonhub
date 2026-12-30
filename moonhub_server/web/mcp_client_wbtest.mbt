///|
// Cross-protocol tests check the published schema through the MCP endpoint.
// The MCP package also checks the in-memory tool catalog directly.
async fn mcp_tool(
  port : Int32,
  token : String,
  name : String,
  args : Map[String, Json],
) -> (Int32, Json) {
  let result = @http_test.mcp_http(
    port,
    token,
    @http_test.mcp_request("tools/call", {
      "name": Json(name),
      "arguments": Json(args),
    }),
  )
  if result.1 is { "result": { "structuredContent": data, .. }, .. } {
    let (_, catalog) = @http_test.mcp_http(
      port,
      token,
      @http_test.mcp_request("tools/list", Map([])),
    )
    guard catalog is { "result": { "tools": Array(tools), .. }, .. } else {
      fail("missing tools")
    }
    for tool in tools {
      if tool is { "name": String(key), "outputSchema": schema, .. } &&
        key == name {
        assert_true(
          @http_test.conforms(schema, data),
          msg="output schema mismatch for " + name,
        )
        return result
      }
    }
    fail("missing schema for " + name)
  }
  result
}
