///|
pub let test_assets_root : String = "../assets"

///|
pub async fn rendered_blob_page(port : Int32) -> String {
  let (response, body) = @client.get(
    "http://127.0.0.1:\{port}/alice/demo/blob/master/src/main.mbt",
  )
  assert_eq(response.code, 200)
  body.text()
}

///|
pub fn extract_attr(html : String, marker : String, attr : String) -> String {
  if html.find(marker) is Some(marker_start) {
    let attr_start = marker_start + html[marker_start:].find(attr).unwrap()
    let value_start = attr_start + attr.length()
    let value_end = value_start + html[value_start:].find("\"").unwrap()
    html[value_start:value_end].to_owned()
  } else {
    abort("missing marker")
  }
}

///|
pub async fn http_head(port : Int32, path : String) -> @client.ResponseHeader {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  client..request(Head, path).end_request()
}

///|
pub async fn http_get_path(
  port : Int32,
  path : String,
) -> (@client.ResponseHeader, String) {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client..request(Get, path).end_request()
  (response, client.text.read_all())
}

///|
pub async fn http_get_path_with_cookie(
  port : Int32,
  path : String,
  cookie : @client.Cookie,
) -> (@client.ResponseHeader, String) {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client
    ..request(Get, path, extra_headers={
      "Cookie": "\{cookie.name}=\{cookie.value}",
    })
    .end_request()
  (response, client.text.read_all())
}

///|
pub async fn http_post_path_with_cookie(
  port : Int32,
  path : String,
  body : String,
  cookie : @client.Cookie,
) -> (@client.ResponseHeader, String) {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client
    ..request(Post, path, extra_headers={
      "Content-Type": "application/x-www-form-urlencoded",
      "Cookie": "\{cookie.name}=\{cookie.value}",
    })
    ..write(@utf8.encode(body))
    .end_request()
  (response, client.text.read_all())
}

///|
pub async fn login_test_user(
  port : Int32,
  name_key : String,
  password : String,
) -> @client.Cookie {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client
    ..request(Post, "/-/login", extra_headers={
      "Content-Type": "application/x-www-form-urlencoded",
    })
    ..write(@utf8.encode("name_key=\{name_key}&password=\{password}"))
    .end_request()
  client.skip_response_body()
  assert_eq(response.code, 303)
  guard response.cookies.get(0) is Some(cookie) else {
    abort("missing session cookie")
  }
  cookie
}

///|
pub async fn settings_form_token(
  port : Int32,
  cookie : @client.Cookie,
) -> String {
  let (response, body) = http_get_path_with_cookie(
    port, "/-/settings/ssh-keys/new", cookie,
  )
  assert_eq(response.code, 200)
  assert_true(response.headers.get("cache-control") is Some("no-store"))
  assert_true(response.headers.get("x-frame-options") is Some("DENY"))
  assert_true(!body.contains(cookie.value))
  extract_attr(body, "name=\"csrf_token\"", "value=\"")
}

///|
pub async fn repository_test_token(
  port : Int32,
  team : String,
  cookie : @client.Cookie,
) -> String {
  let (response, body) = http_get_path_with_cookie(
    port,
    "/\{team}/-/repositories/new",
    cookie,
  )
  assert_eq(response.code, 200)
  extract_attr(body, "name=\"csrf_token\"", "value=\"")
}

///|
pub async fn danger_form_token(
  port : Int32,
  cookie : @client.Cookie,
  action : String,
) -> String {
  let (response, body) = http_get_path_with_cookie(
    port,
    "/alice/demo/settings/danger-zone/\{action}",
    cookie,
  )
  assert_eq(response.code, 200)
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  extract_attr(body, "name=\"csrf_token\"", "value=\"")
}
