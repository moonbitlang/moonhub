///|
async test "environment API preserves revisions hides credentials and binds reviews on the native surface" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let read = @identity.create_access_token(pool, actor, "read", "read", 1)
    let write = @identity.create_access_token(pool, actor, "write", "write", 1)
    let execute = @identity.create_access_token(
      pool, actor, "execute", "execute", 1,
    )
    let route = "/repos/alice/demo/environments/production"
    let body : Json = { "version": "0", "reviewers": [actor.id.to_string()] }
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
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      200,
    )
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
    let id = @runtime.list_deployment_environments(pool, actor, repo)[0].id.to_string()
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/secrets/TOKEN",
        write,
        Some({
          "environment_id": id,
          "version": "0",
          "value": "environment-private-token",
        }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/variables/REGION",
        write,
        Some({ "environment_id": id, "version": "0", "value": "saved-region" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let (_, listed) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/environments",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(listed.stringify().contains("saved-region"))
    assert_false(listed.stringify().contains("environment-private-token"))
    let environment = @runtime.list_deployment_environments(pool, actor, repo)[0]
    for
      (path, version) in [
        ("/variables/REGION", environment.variable_versions["REGION"]),
        ("/secrets/TOKEN", environment.secrets["TOKEN"]),
      ] {
      assert_eq(
        @web_testkit.api_request(
          port,
          route + path,
          write,
          Some({
            "environment_id": id,
            "version": version.to_string(),
            "value": null,
          }),
          prefix="/-/api/v1",
        ).0,
        200,
      )
    }
    let cleared = @runtime.list_deployment_environments(pool, actor, repo)[0]
    assert_false(cleared.variables.contains("REGION"))
    assert_false(cleared.secrets.contains("TOKEN"))
    let source = @test_support.single_job_workflow.replace_all(
      old="    runs-on:",
      new="    environment: production\n    runs-on:",
    )
    ignore(@test_support.workflow_commit(repo.git_dir(root), source))
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let deployment = @runtime.job_deployments(pool, actor, repo, run.number)[0]
    let review_route = "/repos/alice/demo/runs/" +
      run.number.to_string() +
      "/deployments/" +
      deployment.job_id.to_string()
    let review : Json = {
      "environment_id": deployment.environment_id.to_string(),
      "policy_version": deployment.policy_version.to_string(),
      "decision": "approved",
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        review_route,
        write,
        Some(review),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        review_route,
        execute,
        Some({
          "environment_id": deployment.environment_id.to_string(),
          "policy_version": "999",
          "decision": "approved",
        }),
        prefix="/-/api/v1",
      ).0,
      409,
    )
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Post, "/-/api/v1" + review_route, extra_headers={
        "Authorization": "Bearer " + execute,
        "Content-Type": "application/json",
      })
      ..write(review.stringify())
      .end_request()
    assert_eq(response.code, 200)
    ignore(client.read_all())
    assert_eq(
      @web_testkit.api_request(
        port,
        review_route,
        execute,
        Some(review),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let (_, detail) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/runs/" + run.number.to_string(),
      read,
      None,
      prefix="/-/api/v1",
    )
    let response : @v1.RunDetail = @json.from_json(detail)
    let approval = response.deployments[0].reviews[0]
    assert_eq(approval.decision, "approved")
    assert_eq(approval.actor_id.0.unwrap().0, actor.id.0)
    assert_false(detail.stringify().contains("environment-private-token"))
  })
}

///|
async test "environment API requires the observed identity for existing environments" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let token = @identity.create_access_token(pool, actor, "write", "write", 1)
    let route = "/repos/alice/demo/environments/production"
    let variable = route + "/variables/REGION"
    let create : Json = { "version": "0", "reviewers": [actor.id.to_string()] }
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        token,
        Some(create),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let old = @runtime.list_deployment_environments(pool, actor, repo)[0]
    let id = old.id.to_string()
    let version = old.version.to_string()
    let delete : Json = { "environment_id": id, "version": version }
    let save_value : Json = {
      "environment_id": id,
      "version": "0",
      "value": "old",
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/delete",
        token,
        Some(delete),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        variable,
        token,
        Some(save_value),
        prefix="/-/api/v1",
      ).0,
      409,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        token,
        Some(create),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let replacement = @runtime.list_deployment_environments(pool, actor, repo)[0]
    assert_true(replacement.id != old.id)
    assert_eq(replacement.version, old.version)
    let checks : Array[(String, Json, Int32)] = [
      (route, { "version": version, "reviewers": [] }, 400),
      (
        route,
        { "environment_id": id, "version": version, "reviewers": [] },
        409,
      ),
      (route + "/delete", delete, 409),
      (variable, save_value, 409),
      (variable, { "version": "0", "value": "old" }, 400),
    ]
    for (path, body, status) in checks {
      assert_eq(
        @web_testkit.api_request(
          port,
          path,
          token,
          Some(body),
          prefix="/-/api/v1",
        ).0,
        status,
        msg=path,
      )
    }
    let current = @runtime.list_deployment_environments(pool, actor, repo)[0]
    assert_eq(current.id, replacement.id)
    assert_eq(current.reviewers, [actor.id.0])
    assert_true(current.variables.is_empty())
    let update : Json = {
      "environment_id": current.id.to_string(),
      "version": current.version.to_string(),
      "reviewers": [],
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        token,
        Some(update),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let updated = @runtime.list_deployment_environments(pool, actor, repo)[0]
    assert_eq(updated.version, current.version + 1L)
    assert_true(updated.reviewers.is_empty())
  })
}
