///|
async test "REST middleware maps bare misses and never rewrites a committed response" {
  let mapped = Ref(0)
  let app = @moonback.App(
    Module(ctx => {
      ctx.add_middleware(
        rest_error_middleware(handler => {
          response_handler(handler, _ => {
            mapped.val += 1
            (422, { "mapped": true })
          })
        }),
      )
      ctx.get("/before", (_, _) => raise @domain.BadRequest(message="before"))
      ctx.get("/after", (_, res) => {
        res.send_text("already sent")
        raise @domain.BadRequest(message="after")
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let listener = @moonback.listen(port=0)
    let server = group.spawn(() => app.serve(listener))
    defer server.cancel()
    let client = @http.ClientConnection(
      "http://127.0.0.1:" + listener.local_addr().port.to_int().to_string(),
    )
    defer client.close()
    for path in ["/before", "/missing"] {
      assert_eq(client..request(Get, path).end_request().code, 422)
      assert_eq(client.text.read_all(), "{\"mapped\":true}")
    }
    assert_eq(mapped.val, 2)
    assert_eq(client..request(Get, "/after").end_request().code, 200)
    assert_eq(client.text.read_all(), "already sent")
    assert_eq(mapped.val, 2)
  })
}
