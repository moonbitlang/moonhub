///|
async test "HTTP error boundary hides internal diagnostics and preserves public errors" {
  let assets = @web_assets.load_entry_to_asset_path_map(
    @http_test.test_assets_root,
  )
  let app = @moonback.App(
    Module(ctx => {
      ctx.add_middleware(app_error_middleware(assets))
      ctx.get("/:kind", async fn(req, res) {
        match required_param(req, "kind", "kind") {
          "query" =>
            @db_test.simulate_database_error(
              "query", @http_test.private_error_test_detail,
            )
          "type" =>
            @db_test.simulate_database_error(
              "type", @http_test.private_error_test_detail,
            )
          "closed" => @db_test.simulate_database_error("closed", "")
          "git" =>
            ignore(
              @gitops.merge_git("/private-diagnostic-sentinel/missing.git", [
                "status",
              ]),
            )
          "command" =>
            raise @gitops.GitCommandFailed(
              code=128,
              output=@http_test.private_error_test_detail,
            )
          "filesystem" =>
            ignore(@fs.read_file("/private-diagnostic-sentinel/missing"))
          "unknown" => fail(@http_test.private_error_test_detail)
          "bad-request" => raise @domain.BadRequest(message="invalid input")
          "unauthorized" => raise @domain.Unauthorized(message="login required")
          "forbidden" => raise @domain.Forbidden(message="access denied")
          "not-found" => raise @domain.NotFound(message="resource not found")
          "git-validation" => ignore(@gitops.branch_sha("", ""))
          "committed" => {
            res.send_text("already sent")
            @db_test.simulate_database_error(
              "query", @http_test.private_error_test_detail,
            )
          }
          _ => res.send_text("healthy")
        }
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let listener = @moonback.listen(port=0)
    let server = group.spawn(() => app.serve(listener))
    defer server.cancel()
    let port = listener.addr.port()
    for
      kind in [
        "query", "type", "closed", "git", "command", "filesystem", "unknown",
      ] {
      let (response, body) = @http_test.http_get_path(port, "/\{kind}")
      assert_eq(response.code, 500, msg=kind)
      assert_true(body.contains(@domain.internal_error_message), msg=kind)
      assert_true(!body.contains("private-diagnostic-sentinel"), msg=kind)
      assert_true(!body.contains("sql="), msg=kind)
      assert_true(!body.contains("database"), msg=kind)
      assert_true(response.headers.get("cache-control") is Some("no-store"))
    }
    for
      (kind, status, message) in [
        ("bad-request", 400, "invalid input"),
        ("unauthorized", 401, "login required"),
        ("forbidden", 403, "access denied"),
        ("not-found", 404, "resource not found"),
        ("git-validation", 400, "invalid branch name"),
      ] {
      let (response, body) = @http_test.http_get_path(port, "/\{kind}")
      assert_eq(response.code, status)
      assert_true(body.contains(message))
      assert_true(response.headers.get("cache-control") is Some("no-store"))
    }
    let (response, body) = @http_test.http_get_path(port, "/committed")
    assert_eq(response.code, 200)
    assert_eq(body, "already sent")
    let (response, body) = @http_test.http_get_path(port, "/healthy")
    assert_eq(response.code, 200)
    assert_eq(body, "healthy")
  })
}

///|
async test "Git execution failures are not public validation errors" {
  try
    @gitops.merge_git("/private-diagnostic-sentinel/missing.git", ["status"])
  catch {
    @gitops.InternalFailure(details~) =>
      assert_true(details.contains("private-diagnostic-sentinel"))
    err => raise err
  } noraise {
    _ => fail("expected an internal Git failure")
  }
}

///|
test "stored merge blockers allow only known public messages" {
  assert_eq(@domain.public_merge_block_reason(""), "")
  let conflict = "branches have conflicts; resolve them locally and push the source branch"
  assert_eq(@domain.public_merge_block_reason(conflict), conflict)
  let busy = "repository is busy; retry after the current push or merge"
  assert_eq(@domain.public_merge_block_reason(busy), busy)
  assert_eq(
    @domain.public_merge_block_reason(@http_test.private_error_test_detail),
    @domain.merge_error_message,
  )
  assert_eq(
    @domain.public_merge_block_reason(
      conflict + @http_test.private_error_test_detail,
    ),
    @domain.merge_error_message,
  )
  assert_eq(@domain.public_merge_job_error(""), "")
  let changed = "branches changed; reload and review the new version"
  assert_eq(@domain.public_merge_job_error(changed), changed)
  assert_eq(
    @domain.public_merge_job_error(@http_test.private_error_test_detail),
    @domain.merge_error_message,
  )
  assert_eq(
    @domain.public_merge_job_error(
      changed + @http_test.private_error_test_detail,
    ),
    @domain.merge_error_message,
  )
  assert_eq(
    repository_busy_error(
      @domain.ServiceUnavailable(message=@gitops.repository_busy_message),
    ),
    Some(@gitops.repository_busy_message),
  )
  assert_eq(
    repository_busy_error(@domain.BadRequest(message="other git failure")),
    None,
  )
}
