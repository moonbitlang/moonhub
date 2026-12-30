///|
async test "deployment settings forms require CSRF escape public values and never echo secrets" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let base = "/alice/demo/settings/environments"
    let (_, form) = @http_test.http_get_path_with_cookie(port, base, alice)
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let body = "name=production&version=0&reviewers=alice"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, body, alice).0.code,
      403,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base,
        body + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    assert_eq(@http_test.http_get_path_with_cookie(port, base, bob).0.code, 404)
    let (stale, current) = @http_test.http_post_path_with_cookie(
      port,
      base,
      body + "&csrf_token=" + csrf,
      alice,
    )
    assert_eq(stale.code, 409)
    assert_true(current.contains("Environment changed; reload before saving."))
    assert_true(current.contains("Reviewers: alice"))
    let id = @http_test.extract_attr(
      current, "name=\"environment_id\"", "value=\"",
    )
    let token = "&environment_id=\{id}&csrf_token=\{csrf}"
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/production/variables",
        "name=REGION&version=0&value=%3Cscript%3Ex%3C%2Fscript%3E" + token,
        alice,
      ).0.code,
      303,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/production/secrets",
        "name=TOKEN&version=0&value=environment-private-value" + token,
        alice,
      ).0.code,
      303,
    )
    let (_, saved) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_true(saved.contains("&lt;script&gt;x&lt;/script&gt;"))
    assert_false(saved.contains("<script>x</script>"))
    assert_false(saved.contains("environment-private-value"))
    assert_true(saved.contains("Reviewers: alice"))
    let actor = @identity.active_user_by_name(pool, "alice")
    let config = @runtime.list_deployment_environments(pool, actor, {
        owner: "alice",
        name: "demo",
      })[0]
    assert_eq(config.reviewers, [actor.id.0])
  })
}

///|
async test "stale deployment settings forms cannot change a replacement environment" {
  @page_test.with_test_app(pipeline_module, (port, _, sessions) => {
    let alice = sessions.alice
    let base = "/alice/demo/settings/environments"
    let (_, empty) = @http_test.http_get_path_with_cookie(port, base, alice)
    let csrf = @http_test.extract_attr(empty, "name=\"csrf_token\"", "value=\"")
    let create = "csrf_token=\{csrf}&name=production&version=0&reviewers=alice"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, create, alice).0.code,
      303,
    )
    let (_, original) = @http_test.http_get_path_with_cookie(port, base, alice)
    let id = @http_test.extract_attr(
      original, "name=\"environment_id\"", "value=\"",
    )
    let old = "csrf_token=\{csrf}&environment_id=\{id}"
    let protection = old + "&name=production&version=1"
    let delete = protection + "&delete=true"
    let variable = old + "&version=0&name=REGION&value=old-region"
    let secret = old + "&version=0&name=TOKEN&value=old-secret"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, delete, alice).0.code,
      303,
    )
    let (gone, settings) = @http_test.http_post_path_with_cookie(
      port,
      base + "/production/variables",
      variable,
      alice,
    )
    assert_eq(gone.code, 409)
    assert_true(
      settings.contains("Environment was deleted; review the current settings."),
    )
    assert_true(settings.contains("Add environment"))
    assert_eq(
      @http_test.http_post_path_with_cookie(port, base, create, alice).0.code,
      303,
    )
    for
      (path, body) in [
        (base, protection),
        (base, delete),
        (base + "/production/variables", variable),
        (base + "/production/secrets", secret),
        (base, "csrf_token=\{csrf}&name=production&version=1"),
      ] {
      let (stale, current) = @http_test.http_post_path_with_cookie(
        port, path, body, alice,
      )
      assert_eq(stale.code, 409, msg=path)
      assert_true(current.contains("Reviewers: alice"))
      if path.has_suffix("/variables") {
        assert_true(current.contains("Your unsaved variable value"))
        assert_true(current.contains(">old-region</textarea>"))
      }
      assert_false(current.contains("old-secret"))
    }
    let (_, settings) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_true(settings.contains("Reviewers: alice"))
    assert_false(settings.contains("REGION"))
    assert_false(settings.contains("TOKEN"))
    assert_false(settings.contains("name=\"environment_id\" value=\"\{id}\""))
    assert_true(settings.contains("name=\"version\" value=\"1\""))
  })
}

///|
async test "deployment variable conflicts show both the saved value and the submitted draft" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let coordinator = @runtime.Coordinator::new(pool)
    coordinator.save_deployment_environment(actor, repo, "production", 0L, [])
    @runtime.save_deployment_value(
      pool,
      actor,
      repo,
      "production",
      "REGION",
      Some("current"),
      0L,
      secret=false,
    )
    let environment = @runtime.list_deployment_environments(pool, actor, repo)[0]
    let base = "/alice/demo/settings/environments"
    let (_, page) = @http_test.http_get_path_with_cookie(port, base, alice)
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let (conflict, response) = @http_test.http_post_path_with_cookie(
      port,
      base + "/production/variables",
      "csrf_token=\{csrf}&environment_id=\{environment.id}&name=REGION&version=0&value=%3Cunsaved%3E",
      alice,
    )
    assert_eq(conflict.code, 409)
    assert_true(response.contains(">current</textarea>"))
    assert_true(response.contains("Your unsaved variable value"))
    assert_true(response.contains(">&lt;unsaved&gt;</textarea>"))
    assert_eq(
      @runtime.list_deployment_environments(pool, actor, repo)[0].variables.get(
        "REGION",
      ),
      Some("current"),
    )
  })
}

///|
async test "run page presents deployment review and records rejection with CSRF" {
  @repo_test.with_repository_test_app(@page_test.pages(pipeline_module), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let c = @runtime.Coordinator::new(pool)
    c.save_deployment_environment(actor, repo, "production", 0L, [actor.id.0])
    let source = @test_support.single_job_workflow.replace_all(
      old="    runs-on:",
      new="    environment: production\n    runs-on:",
    )
    ignore(@test_support.workflow_commit(repo.git_dir(root), source))
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let item = @runtime.job_deployments(pool, actor, repo, run.number)[0]
    let path = "/alice/demo/pipelines/" + run.number.to_string()
    let (response, page) = @http_test.http_get_path_with_cookie(
      port, path, alice,
    )
    assert_eq(response.code, 200)
    assert_true(page.contains("Approve deployment"))
    assert_true(page.contains("Waiting for deployment environment approval"))
    assert_true(
      page.contains("Deployment environment: <strong>production</strong>"),
    )
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let fields = "environment_id=" +
      item.environment_id.to_string() +
      "&policy_version=" +
      item.policy_version.to_string() +
      "&decision=rejected"
    let review = path + "/deployments/" + item.job_id.to_string()
    assert_eq(
      @http_test.http_post_path_with_cookie(port, review, fields, alice).0.code,
      403,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        review,
        fields + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    let (_, rejected) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_true(rejected.contains("rejected"))
    assert_false(rejected.contains("Approve deployment"))
    let (stale, current) = @http_test.http_post_path_with_cookie(
      port,
      review,
      fields.replace_all(old="rejected", new="approved") + "&csrf_token=" + csrf,
      alice,
    )
    assert_eq(stale.code, 409)
    assert_true(
      current.contains("This deployment is no longer pending review."),
    )
    assert_true(current.contains("data-run-url=\"\{path}\""))
  })
}
