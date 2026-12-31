///|
async test "release browser pages escape text enforce CSRF and stream authorized public assets" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let access = @releases.access(repo, Some(actor))
    let service = @releases.Service::new(pool, root)
    let release = service.create(
      access,
      "v4.0.0",
      @gitops.branch_sha(repo.git_dir(root), "master"),
      "Title <script>alert(1)</script>",
      "<img src=x onerror=alert(1)>",
    )
    let sent = Ref(false)
    let asset = service.upload(
      access,
      release.id,
      "quoted\"file.zip",
      "",
      "application/zip",
      () => {
        if sent.val {
          None
        } else {
          sent.val = true
          Some(b"download payload")
        }
      },
    )
    let client = @http.ClientConnection("http://127.0.0.1:" + port.to_string())
    defer client.close()
    let route = "/alice/demo/releases/" + release.id.to_string()
    let response = client
      ..request(Get, route, extra_headers={
        "Cookie": cookie.name + "=" + cookie.value,
      })
      .end_request()
    assert_eq(response.code, 200)
    let html = client.text.read_all()
    assert_true(
      html.contains("&lt;script&gt;") &&
      !html.contains("<script>alert(1)</script>"),
    )
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let denied = client
      ..request(Post, route + "/publish", extra_headers={
        "Cookie": cookie.name + "=" + cookie.value,
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode("csrf_token=wrong"))
      .end_request()
    assert_eq(denied.code, 403)
    ignore(client.read_all())
    let published = client
      ..request(Post, route + "/publish", extra_headers={
        "Cookie": cookie.name + "=" + cookie.value,
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode("csrf_token=" + csrf))
      .end_request()
    assert_eq(published.code, 303)
    ignore(client.read_all())
    let events = @runtime.list_trigger_events(pool, actor, repo)
    assert_eq(events.length(), 1)
    assert_eq(events[0].reference, "refs/tags/v4.0.0")
    assert_eq(events[0].state, "ready")
    ignore(@db_test.make_repository_public(pool))
    let download = client
      ..request(
        Get,
        "/alice/demo/releases/assets/" + asset.id.to_string() + "/download",
      )
      .end_request()
    assert_eq(download.code, 200)
    assert_eq(download.headers.get("x-content-type-options"), Some("nosniff"))
    assert_true(
      download.headers.get("content-disposition").unwrap().contains("%22"),
    )
    assert_eq(client.read_all(), b"download payload")
    ignore(@db_test.make_repository_private(pool))
    assert_eq(
      client
      ..request(
        Get,
        "/api/v3/repos/alice/demo/release-assets/" +
        asset.id.to_string() +
        "/download",
      )
      .end_request().code,
      404,
    )
    ignore(client.read_all())
  })
}

///|
async test "release job credential publishes only its repository and is revoked by cancellation" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let source =
      #|on: [workflow_dispatch, release]
      #|permissions: {contents: write, actions: read}
      #|jobs:
      #|  publish:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo publish
    let sha = @test_support.workflow_commit(repo.git_dir(root), source)
    ignore(
      @gitops.merge_git(repo.git_dir(root), [
        "update-ref", "refs/heads/master", sha,
      ]),
    )
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let c = @runtime.Coordinator::new(pool)
    let provider = "c".repeat(64)
    let attempt = "d".repeat(64)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "release-api",
        provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let assignment = c
      .claim(provider, {
        environments: None,
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "a".repeat(32),
        attempt_token: attempt,
        runner_os: None,
      })
      .unwrap()
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(c.start(id, attempt, 1, execution_id="e".repeat(32)))
    let grant = c.api_runtime(id, attempt, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    let body : Json = {
      "tag_name": "v5.0.0",
      "target_commitish": sha,
      "name": "Job release",
      "draft": false,
    }
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/releases",
        grant.token,
        Some(body),
        prefix="/api/v3",
      ).0,
      201,
    )
    // Job credentials cannot authenticate the equivalent native capability.
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/releases",
        grant.token,
        None,
        prefix="/-/api/v1",
      ).0,
      401,
    )
    assert_true(@runtime.list_trigger_events(pool, actor, repo).is_empty())
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/bob/demo/releases",
        grant.token,
        Some(body),
        prefix="/api/v3",
      ).0,
      403,
    )
    let (status, history) = @http_test.api_request(
      port,
      "/repos/alice/demo/actions/workflows/build.yml/runs",
      grant.token,
      None,
      prefix="/api/v3",
    )
    assert_eq(status, 200)
    assert_true(history.stringify().contains(sha))
    c.cancel_run(actor, repo, run.number)
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/releases",
        grant.token,
        Some(body),
        prefix="/api/v3",
      ).0,
      401,
    )
  })
}
