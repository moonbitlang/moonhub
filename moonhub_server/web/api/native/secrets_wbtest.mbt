///|
async test "secret API requires write scope and repository management returns metadata only and rejects stale writes" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let outside = @identity.create_access_token(pool, bob, "write", "write", 1)
    let route = "/repos/alice/demo/secrets/TOKEN"
    let body : Json = {
      "value": "api-private-value",
      "branch": "master",
      "workflow": ".github/workflows/publish.yml",
      "version": "0",
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        read,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        outside,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      404,
    )
    let (status, result) = @web_testkit.api_request(
      port,
      route,
      write,
      Some(body),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(result is { "name": String("TOKEN"), .. })
    assert_true(!result.stringify().contains("api-private-value"))
    assert_true(!(result is { "value": _, .. }))
    let (_, listed) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/secrets",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(!listed.stringify().contains("api-private-value"))
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      409,
    )
    guard result is { "version": String(version), .. } else {
      fail("missing revision")
    }
    let (saved, rotated) = @web_testkit.api_request(
      port,
      route,
      write,
      Some({
        "value": "rotated-private-value",
        "branch": "master",
        "workflow": ".github/workflows/publish.yml",
        "version": version,
      }),
      prefix="/-/api/v1",
    )
    assert_eq(saved, 200)
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/delete",
        write,
        Some({ "version": version }),
        prefix="/-/api/v1",
      ).0,
      409,
    )
    guard rotated is { "version": String(latest), .. } else {
      fail("missing revision")
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/delete",
        write,
        Some({ "version": latest }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
  })
}

///|
async test "secret API binds scope before reading a delayed JSON body" {
  for rebuild in [false, true] {
    let started = @async.Semaphore(1, initial_value=0)
    @web_testkit.with_repository_test_app(
      (port, pool, root, _, _) => {
        let actor = @identity.active_user_by_name(pool, "alice")
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        let scope = @repository.repository_scope(pool, actor, repo)
        let token = @identity.create_access_token(
          pool, actor, "delayed", "write", 1,
        )
        let payload : Json = {
          "value": "delayed-json-private-value",
          "branch": "pipeline",
          "workflow": ".github/workflows/build.yml",
          "version": "0",
        }
        let (response, body) = @web_testkit.partial_body_request(
          port,
          "/-/api/v1/repos/alice/demo/secrets/TOKEN",
          payload.stringify(),
          {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + token,
          },
          started,
          () => {
            @repository.delete_repository(
              pool,
              root,
              actor,
              repo,
              scope.id.0,
              repo.path(),
            )
            @repository.cleanup_deleted_repositories(pool, root)
            if rebuild {
              @repository.create_managed_repository(
                pool, root, repo, "private", false,
              )
              ignore(
                @test_support.workflow_commit(
                  repo.git_dir(root),
                  @test_support.single_job_workflow,
                ),
              )
              assert_true(
                @repository.repository_scope(pool, actor, repo).id != scope.id,
              )
            }
          },
        )
        assert_eq(response.code, if rebuild { 400 } else { 404 })
        assert_eq(response.headers.get("cache-control"), Some("no-store"))
        assert_false(body.contains("delayed-json-private-value"))
        let result = @json.parse(body)
        assert_true(result is { "error": { "code": String(_), .. }, .. })
        if rebuild {
          assert_true(body.contains("repository has changed"))
          assert_true(@runtime.list_secrets(pool, actor, repo).is_empty())
        }
        pool.with_client(client => {
          assert_true(
            client.query_all("SELECT * FROM repository_secret").is_empty(),
          )
          assert_true(
            client
            .query_all(
              "SELECT * FROM repository_audit WHERE kind='secret_saved'",
            )
            .is_empty(),
          )
        })
      },
      body_read_started=started,
    )
  }
}
