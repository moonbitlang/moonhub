///|
async test "archive downloads preserve short and bounded HTTP error bodies" {
  @async.with_task_group(group => {
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    defer server.close()
    let origin = "http://127.0.0.1:\{server.local_addr().port.to_int()}"
    let detail = "pinned source is unavailable"
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        let message = if req.path.contains("/1/") {
          detail + "\r\n"
        } else {
          detail + " ".repeat(5000)
        }
        conn.send_response(400, "Bad Request")
        conn.text.write(message)
        conn.end_response()
      })
    })
    for id in ["1", "2"] {
      let expected = if id == "1" {
        detail + "  "
      } else {
        detail + " ".repeat(4096 - detail.length())
      }
      try ignore(fetch_source(origin, id, "a".repeat(64))) catch {
        ServiceFailure(400, message) => assert_eq(message, expected)
        err => raise err
      } noraise {
        _ => fail("expected a source service error")
      }
      try
        fetch_implicit_source(origin, id, "a".repeat(64), "unused.tar.gz")
      catch {
        ServiceFailure(400, message) => assert_eq(message, expected)
        err => raise err
      } noraise {
        _ => fail("expected an implicit source service error")
      }
    }
  })
}
