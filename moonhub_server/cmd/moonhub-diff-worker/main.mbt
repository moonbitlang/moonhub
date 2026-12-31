///|
fn compute_payload(bytes : Bytes) -> Bytes {
  let response = try {
    let request : @protocol.Request = @json.from_json(
      @json.parse(@utf8.decode(bytes)),
    )
    @compute.compute(request)
  } catch {
    _ =>
      @protocol.Response::{
        protocol: @protocol.protocol_version,
        document: None,
        error: Some("invalid worker request"),
      }
  }
  let output = @utf8.encode(Json(response).stringify())
  if output.length() <= @protocol.result_limit {
    output
  } else {
    @utf8.encode(
      Json(@protocol.Response::{
        protocol: @protocol.protocol_version,
        document: None,
        error: Some("result limit exceeded"),
      }).stringify(),
    )
  }
}

///|
async fn serve_loop() -> Unit {
  while @stdio.stdin.text.read_until("\n") is Some(header) {
    let length = @string.parse_int(header.trim()) catch {
      _ => fail("invalid frame length")
    }
    guard length > 0 && length <= @protocol.request_limit else {
      fail("input limit exceeded")
    }
    let output = compute_payload(@stdio.stdin.read_exactly(length))
    @stdio.stdout.text.write("\{output.length()}\n")
    @stdio.stdout.write(output)
  }
}

///|
async fn main {
  if @env.args().get(1) == Some("--serve") {
    serve_loop()
    return
  }
  guard @client_io.read_limited(@stdio.stdin, @protocol.request_limit)
    is Some(bytes) else {
    @stdio.stdout.text.write_json(
      Json(@protocol.Response::{
        protocol: @protocol.protocol_version,
        document: None,
        error: Some("invalid worker request"),
      }),
    )
    return
  }
  @stdio.stdout.write(compute_payload(bytes))
}
