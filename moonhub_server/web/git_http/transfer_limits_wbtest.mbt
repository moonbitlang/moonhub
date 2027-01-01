///|
fn git_test_module_with_config(config : TransferConfig) -> @moonback.Module {
  Module(ctx => {
    ignore(@assembly.install_http(ctx))
    ctx.use_(@repo_test.machine_services)
    ctx.provide(
      @web_context.git_hook_binary_key,
      @web_testkit.require_config(
        ctx.config(),
        @web_context.git_hook_binary_key,
      ),
    )
    ctx.use_(git_http_module_with_config(config))
  })
}

///|
async fn open_stalled_receive_pack(
  port : Int32,
  path : String,
  auth : String,
) -> @socket.Tcp {
  let conn = @socket.Tcp::connect(@socket.Addr::parse("127.0.0.1:\{port}"))
  let request = "POST \{path} HTTP/1.1\r\n" +
    "Host: 127.0.0.1:\{port}\r\n" +
    "Authorization: Basic \{auth}\r\n" +
    "Content-Type: application/x-git-receive-pack-request\r\n" +
    "Content-Length: 4096\r\n" +
    "\r\n" +
    "0000"
  conn.write(@utf8.encode(request))
  conn
}

///|
test "parse_slot_limit clamps configured transfer slot bounds" {
  assert_eq(parse_slot_limit(None, 16, 1, 64), 16)
  assert_eq(parse_slot_limit(Some(""), 16, 1, 64), 16)
  assert_eq(parse_slot_limit(Some("  "), 16, 1, 64), 16)
  assert_eq(parse_slot_limit(Some("invalid"), 16, 1, 64), 16)
  assert_eq(parse_slot_limit(Some("0"), 16, 1, 64), 1)
  assert_eq(parse_slot_limit(Some("-5"), 4, 1, 16), 1)
  assert_eq(parse_slot_limit(Some("12"), 16, 1, 64), 12)
  assert_eq(parse_slot_limit(Some("999"), 4, 1, 16), 16)
}

///|
async test "slow Git receive-pack uploads do not starve unrelated pushes and release slots on disconnect" {
  let test_module = git_test_module_with_config({
    staging_slots: 6,
    read_slots: 4,
    write_slots: 4,
    chunk_timeout_ms: 5000,
    receive_timeout_ms: 10000,
    upload_timeout_ms: 5000,
  })
  @repo_test.with_repository_test_app(test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let other : @domain.RepoId = { owner: "alice", name: "other", }
    @repository.create_managed_repository(pool, root, other, "private", false)
    let token = @identity.create_access_token(
      pool, alice, "Slow client test", "git:write", 1,
    )
    let auth = @base64.encode(@utf8.encode("alice:" + token))
    let server = "http://127.0.0.1:\{port}"
    let stalled : Array[@socket.Tcp] = []
    defer (for conn in stalled {
      conn.close()
    })
    // Four slow pushes match the write execution budget (4), but they only
    // occupy staging slots while spooling and must not starve unrelated pushes.
    for _ in 0..<4 {
      stalled.push(
        open_stalled_receive_pack(
          port, "/alice/demo.git/git-receive-pack", auth,
        ),
      )
    }
    @async.sleep(150)
    let (push_res, _) = @http.post(
      server + "/alice/other.git/git-receive-pack",
      b"0000",
      headers={
        "Authorization": "Basic " + auth,
        "Content-Type": "application/x-git-receive-pack-request",
      },
    )
    assert_eq(push_res.code, 200)
    assert_eq(
      push_res.headers.get("content-type"),
      Some("application/x-git-receive-pack-result"),
    )

    // Saturate the remaining staging slots (6 total). An extra upload must
    // receive HTTP 503 with Retry-After, while read advertisements stay available.
    for _ in 0..<2 {
      stalled.push(
        open_stalled_receive_pack(
          port, "/alice/demo.git/git-receive-pack", auth,
        ),
      )
    }
    @async.sleep(150)
    let (rejected, rejected_body) = @http.post(
      server + "/alice/other.git/git-receive-pack",
      b"0000",
      headers={
        "Authorization": "Basic " + auth,
        "Content-Type": "application/x-git-receive-pack-request",
      },
    )
    assert_eq(rejected.code, 503)
    assert_eq(rejected.headers.get("retry-after"), Some("2"))
    assert_eq(rejected_body.text(), "Git transfer capacity reached\n")

    let (info_res, _) = @http.get(
      server + "/alice/other.git/info/refs?service=git-upload-pack",
      headers={ "Authorization": "Basic " + auth },
    )
    assert_eq(info_res.code, 200)

    // Disconnecting the stalled clients must release all staging slots cleanly.
    for conn in stalled {
      conn.close()
    }
    stalled.clear()
    @async.sleep(150)
    let (recovered, _) = @http.post(
      server + "/alice/other.git/git-receive-pack",
      b"0000",
      headers={
        "Authorization": "Basic " + auth,
        "Content-Type": "application/x-git-receive-pack-request",
      },
    )
    assert_eq(recovered.code, 200)
  })
}

///|
async test "timed out Git request spooling returns 408 and releases staging slots" {
  let test_module = git_test_module_with_config({
    staging_slots: 1,
    read_slots: 2,
    write_slots: 1,
    chunk_timeout_ms: 150,
    receive_timeout_ms: 1000,
    upload_timeout_ms: 1000,
  })
  @repo_test.with_repository_test_app(test_module, (port, pool, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, alice, "Timeout test", "git:write", 1,
    )
    let auth = @base64.encode(@utf8.encode("alice:" + token))
    let conn = open_stalled_receive_pack(
      port, "/alice/demo.git/git-receive-pack", auth,
    )
    defer conn.close()
    let buf = StringBuilder()
    while @async.with_timeout(2000, () => conn.read_some(max_len=4096))
          is Some(chunk) {
      buf.write_string(@utf8.decode_lossy(chunk))
    }
    let response = buf.to_string()
    assert_true(response.has_prefix("HTTP/1.1 408"), msg="got: " + response)
    assert_true(
      response.contains("Git request timed out"),
      msg="got: " + response,
    )
    conn.close()
    @async.sleep(50)
    let (recovered, _) = @http.post(
      "http://127.0.0.1:\{port}/alice/demo.git/git-receive-pack",
      b"0000",
      headers={
        "Authorization": "Basic " + auth,
        "Content-Type": "application/x-git-receive-pack-request",
      },
    )
    assert_eq(recovered.code, 200)
  })
}
