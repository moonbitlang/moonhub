///|
async test "production artifact mounts keep browser downloads repository authorized after job completion" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    ignore(
      @test_support.workflow_commit(
        repo.git_dir(root),
        @test_support.single_job_workflow,
      ),
    )
    let coordinator = @runtime.Coordinator::new(pool)
    let results = @results.Service::new(pool)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "browser-artifact",
        "a".repeat(64),
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let run = @pipeline.create_run(
      pool,
      root,
      @identity.active_user_by_name(pool, "alice"),
      repo,
      "pipeline",
      ".github/workflows/build.yml",
    )
    let a = coordinator
      .claim("a".repeat(64), {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "1".repeat(32),
        attempt_token: "b".repeat(64),
      })
      .unwrap()
    let attempt = @runtime.parse_attempt_id(a.attempt_id)
    ignore(
      coordinator.start(attempt, "b".repeat(64), 1, execution_id="e".repeat(32)),
    )
    let origin = "http://127.0.0.1:\{port}"
    let grant = results.artifact_runtime(attempt, "b".repeat(64), {
      version: 1,
      execution_id: "e".repeat(32),
      origin,
    })
    let client = @http.ClientConnection(origin)
    defer client.close()
    let endpoint = "/twirp/github.actions.results.api.v1.ArtifactService/"
    let fields : Map[String, Json] = {
      "workflow_run_backend_id": Json::string(a.run_id),
      "workflow_job_run_backend_id": Json::string(a.attempt_id),
      "name": "browser",
    }
    let create = fields.copy()
    create["version"] = 4
    assert_eq(
      client
      ..request(Post, endpoint + "CreateArtifact", extra_headers={
        "Content-Type": "application/json",
        "Authorization": "Bearer " + grant.token,
      })
      ..write(@utf8.encode(Json::object(create).stringify()))
      .end_request().code,
      200,
    )
    guard @json.parse(client.text.read_all())
      is { "signed_upload_url": String(upload), .. } else {
      fail("missing upload URL")
    }
    let sig = upload.split_once("?sig=").unwrap().1.to_owned()
    let id = @protocol.parse_decimal(
      upload.split_once("?sig=").unwrap().0
      .split("/")
      .last()
      .unwrap()
      .to_owned(),
    ).unwrap()
    results.stage_artifact_block(root, id, sig, "YQ==", b"archive")
    results.commit_artifact_blocks(root, id, sig, ["YQ=="])
    let finalize = fields.copy()
    finalize["size"] = "7"
    finalize["hash"] = "sha256:0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3"
    let _ = results.artifact_rpc(
      grant.token,
      "FinalizeArtifact",
      Json::object(finalize),
    )
    ignore(
      coordinator.update_step(attempt, "b".repeat(64), {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    ignore(
      coordinator.update_step(attempt, "b".repeat(64), {
        version: 1,
        step_id: "check",
        report: Finished(Success),
      }),
    )
    ignore(
      coordinator.complete(attempt, "b".repeat(64), {
        version: 1,
        conclusion: "success",
        last_log_sequence: "0",
        outputs: Map([]),
      }),
    )
    let path = "/alice/demo/actions/runs/\{run.id}/artifacts/\{id}"
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, path, alice,
    )
    assert_eq(response.code, 200)
    assert_eq(body, "archive")
    assert_true(
      response.headers
      .get("content-disposition")
      .unwrap_or("")
      .has_prefix("attachment;"),
    )
    assert_true(
      response.headers.get("cache-control") is Some("private, no-store"),
    )
    assert_eq(@http_test.http_get_path_with_cookie(port, path, bob).0.code, 404)
    assert_true(@http_test.http_get_path(port, path).0.code != 200)
    assert_eq(
      @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/actions/runs/999/artifacts/\{id}",
        alice,
      ).0.code,
      404,
    )
    // Machine routes never accept browser cookies in lieu of runtime credentials.
    assert_eq(
      client
      ..request(Post, endpoint + "ListArtifacts", extra_headers={
        "Content-Type": "application/json",
        "Cookie": alice.name + "=" + alice.value,
      })
      ..write(@utf8.encode("{}"))
      .end_request().code,
      401,
    )
    ignore(client.read_all())
  })
}
