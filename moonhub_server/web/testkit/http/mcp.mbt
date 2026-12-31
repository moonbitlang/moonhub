///|
pub fn mcp_request(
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
pub async fn mcp_http(
  port : Int32,
  token : String,
  body : Json,
  overrides~ : Array[(String, String)] = [],
) -> (Int32, Json) {
  let headers : @client.Headers = {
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
    headers[@client.CaseInsensitiveString(key)] = value
  }
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client
    ..request(Post, "/-/mcp", extra_headers=headers)
    ..write(@utf8.encode(body.stringify()))
    .end_request()
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  assert_eq(response.headers.get("mcp-session-id"), None)
  let text = client.text.read_all()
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
/// Check the subset of JSON Schema emitted by output_schema, including nested
/// required keys and every element of arrays returned by HTTP tools.
pub fn conforms(schema : Json, value : Json) -> Bool {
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
