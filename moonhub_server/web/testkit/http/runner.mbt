///|
pub async fn runner_post_json(
  port : Int32,
  path : String,
  body : String,
  token~ : String = "",
  cookie~ : String = "",
  content_type~ : String = "application/json",
) -> (Int32, Json) {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let headers : Map[@client.CaseInsensitiveString, String] = {
    "Content-Type": content_type,
  }
  if !token.is_empty() {
    headers["Authorization"] = "Bearer " + token
  }
  if !cookie.is_empty() {
    headers["Cookie"] = cookie
  }
  let response = client
    ..request(Post, "/-/runner-api/v1" + path, extra_headers=headers)
    ..write(@utf8.encode(body))
    .end_request()
  let text = client.text.read_all()
  assert_true(response.headers.get("cache-control") is Some("no-store"))
  assert_true(response.headers.get("location") is None)
  assert_true(
    response.headers
    .get("content-type")
    .unwrap_or("")
    .has_prefix("application/json"),
  )
  (response.code, @json.parse(text))
}
