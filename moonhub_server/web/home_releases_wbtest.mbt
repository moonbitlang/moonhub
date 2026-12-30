///|
async test "repository home summarizes only stable releases using the service latest policy" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let outsider = sessions.bob
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let access = @releases.access(repo, Some(actor))
    let service = @releases.Service::new(pool, root)
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("No stable releases published."))
    assert_true(body.contains("View all releases"))
    let draft = service.create(
      access,
      "draft",
      "master",
      "Private draft",
      "",
      publication=Draft,
    )
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("No stable releases published."))
    assert_true(!body.contains("Private draft"))
    let _ = service.create(
      access,
      "preview",
      "master",
      "Preview only",
      "",
      publication=Publish(Unpinned),
      prerelease=true,
    )
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("No stable releases published."))
    assert_true(!body.contains("Private draft"))
    assert_true(!body.contains("Preview only"))
    let stable = service.create(
      access,
      "v1.0.0",
      "master",
      "Stable <one>",
      "",
      publication=Publish(Latest),
    )
    let _ = service.create(
      access,
      "v2.0.0",
      "master",
      "Unpinned stable",
      "",
      publication=Publish(Unpinned),
    )
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    ignore(
      @gitops.run_git(repo.git_dir(root), [
        "update-ref", "refs/heads/feature/home", sha,
      ]),
    )
    for
      route in [
        "/alice/demo",
        "/alice/demo?rev=feature%2Fhome",
        "/alice/demo/tree",
        "/alice/demo/tree/feature/home",
        "/alice/demo/tree/" + sha,
      ] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=route + body)
      assert_true(body.contains("class=\"repository-releases\""))
      assert_true(body.contains("Stable &lt;one&gt;"))
      assert_true(body.contains("v1.0.0"))
      assert_true(body.contains("Latest</span>"))
      assert_true(body.contains("href=\"/alice/demo/releases/\{stable.id}\""))
      assert_true(body.contains(stable.published_at.unwrap()))
      assert_true(!body.contains("Unpinned stable"))
      assert_true(!body.contains("Private draft"))
    }
    for
      route in [
        "/alice/demo/tree/master/src",
        "/alice/demo/blob/master/src/main.mbt",
        "/alice/demo/commits",
        "/alice/demo/commit/" + sha,
        "/alice/demo/releases",
        "/alice/demo/releases/\{draft.id}",
      ] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=route + body)
      assert_true(!body.contains("class=\"repository-releases\""), msg=route)
    }
    for cookie in [None, Some(outsider)] {
      let (response, body) = if cookie is Some(cookie) {
        @http_test.http_get_path_with_cookie(port, "/alice/demo", cookie)
      } else {
        @http_test.http_get_path(port, "/alice/demo")
      }
      assert_eq(response.code, 404)
      assert_true(!body.contains("Stable &lt;one&gt;"))
    }
    ignore(@db_test.publish_demo(pool))
    let (response, body) = @http_test.http_get_path(port, "/alice/demo")
    assert_eq(response.code, 200)
    assert_true(body.contains("Stable &lt;one&gt;"))
    assert_true(!body.contains("Private draft"))
    {
      ignore(@db_test.make_demo_private(pool))
      ignore(@db_test.add_bob_to_alice(pool))
    }
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", outsider,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("Stable &lt;one&gt;"))
    assert_true(!body.contains("Private draft"))
    assert_true(!body.contains("/settings/branches"))
  })
}
