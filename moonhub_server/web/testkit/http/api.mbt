///|
pub async fn api_request(
  port : Int32,
  path : String,
  token : String,
  body : Json?,
  verb? : @client.RequestMethod,
  prefix~ : String,
) -> (Int32, Json) {
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let headers : @client.Headers = {
    "Authorization": "Bearer " + token,
    "Content-Type": "application/json",
  }
  client.request(
    verb.unwrap_or(if body is Some(_) { Post } else { Get }),
    prefix + path,
    extra_headers=headers,
  )
  if body is Some(body) {
    client.text.write(body.stringify())
  }
  let response = client.end_request()
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  (response.code, @json.parse(client.text.read_all()))
}
