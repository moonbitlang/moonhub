///|
// Hold the final byte until the real handler has claimed its body stream.
pub async fn partial_body_request(
  port : Int32,
  path : String,
  body : String,
  headers : @client.Headers,
  started : @async.Semaphore,
  while_reading : async () -> Unit,
) -> (@client.ResponseHeader, String) {
  let body = @utf8.encode(body)
  assert_true(body.length() > 1)
  let headers = headers.copy()
  headers["Content-Length"] = body.length().to_string()
  headers["X-Moonhub-Test-Partial-Body"] = "1"
  let client = @client.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  client.request(Post, path, extra_headers=headers)
  client.write(body[:body.length() - 1])
  client.flush_partial_data()
  @async.with_timeout(5000, () => started.acquire())
  while_reading()
  client.write(body[body.length() - 1:])
  let response = client.end_request()
  (response, client.text.read_all())
}
