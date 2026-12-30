///|
async test "repository secret pages protect forms preserve metadata and never echo saved or rejected values" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let base = "/alice/demo/settings/secrets"
    let (empty, html) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_eq(empty.code, 200)
    assert_true(html.contains("No repository secrets"))
    assert_eq(@http_test.http_get_path_with_cookie(port, base, bob).0.code, 404)
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let body = "name=TOKEN&value=page-private-value&branch=master&workflow=.github%2Fworkflows%2Fpublish.yml&version=0"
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
    let (_, listing) = @http_test.http_get_path_with_cookie(port, base, alice)
    assert_true(listing.contains("TOKEN"))
    assert_true(!listing.contains("page-private-value"))
    let (_, edit) = @http_test.http_get_path_with_cookie(
      port,
      base + "/TOKEN/edit",
      alice,
    )
    assert_true(!edit.contains("page-private-value"))
    assert_true(edit.contains("Leave blank to keep"))
    let version = @http_test.extract_attr(edit, "name=\"version\"", "value=\"")
    let bad = "value=rejected-private-value&branch=master&workflow=invalid&version=" +
      version +
      "&csrf_token=" +
      csrf
    let (status, failed) = @http_test.http_post_path_with_cookie(
      port,
      base + "/TOKEN",
      bad,
      alice,
    )
    assert_eq(status.code, 400)
    assert_true(!failed.contains("rejected-private-value"))
    assert_true(failed.contains("value=\"master\""))
    let (invalid_version, retry) = @http_test.http_post_path_with_cookie(
      port,
      base + "/TOKEN",
      "value=uncommitted-private-value&branch=draft-branch&workflow=.github%2Fworkflows%2Fdraft.yml&version=bad&csrf_token=" +
      csrf,
      alice,
    )
    assert_eq(invalid_version.code, 400)
    assert_true(retry.contains("draft-branch"))
    assert_true(retry.contains("draft.yml"))
    assert_false(retry.contains("uncommitted-private-value"))
    let (conflict, latest) = @http_test.http_post_path_with_cookie(
      port,
      base + "/TOKEN",
      "value=discarded-private-value&branch=master&workflow=.github%2Fworkflows%2Fdiscarded.yml&version=0&csrf_token=" +
      csrf,
      alice,
    )
    assert_eq(conflict.code, 409)
    assert_eq(conflict.headers.get("cache-control"), Some("no-store"))
    assert_true(latest.contains("publish.yml"))
    assert_false(latest.contains("discarded"))
    assert_false(latest.contains("page-private-value"))
    let (_, deletion) = @http_test.http_get_path_with_cookie(
      port,
      base + "/TOKEN/delete",
      alice,
    )
    assert_true(deletion.contains("Future steps"))
    assert_true(!deletion.contains("page-private-value"))
    let (stale_delete, current) = @http_test.http_post_path_with_cookie(
      port,
      base + "/TOKEN/delete",
      "version=99&value=rejected-private-value&csrf_token=" + csrf,
      alice,
    )
    assert_eq(stale_delete.code, 409)
    assert_true(current.contains("Secret changed or was deleted."))
    assert_true(current.contains("Edit TOKEN"))
    assert_false(current.contains("page-private-value"))
    assert_false(current.contains("rejected-private-value"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        base + "/TOKEN/delete",
        "version=" + version + "&csrf_token=" + csrf,
        alice,
      ).0.code,
      303,
    )
    assert_true(
      @runtime.list_secrets(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        { owner: "alice", name: "demo", },
      ).is_empty(),
    )
  })
}

///|
async test "secret forms retain their original scope while an incomplete body outlives deletion or replacement" {
  for rebuild in [false, true] {
    let started = @async.Semaphore(1, initial_value=0)
    @repo_test.with_repository_test_app(
      @page_test.pages(pipeline_module),
      (port, pool, root, sessions) => {
        let cookie = sessions.alice
        let actor = @identity.active_user_by_name(pool, "alice")
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        let scope = @repository.repository_scope(pool, actor, repo)
        let base = "/alice/demo/settings/secrets"
        let (_, form) = @http_test.http_get_path_with_cookie(
          port,
          base + "/new",
          cookie,
        )
        let csrf = @http_test.extract_attr(
          form, "name=\"csrf_token\"", "value=\"",
        )
        let (response, body) = @http_test.partial_body_request(
          port,
          base,
          "name=TOKEN&value=delayed-form-private-value&branch=pipeline&workflow=.github%2Fworkflows%2Fbuild.yml&version=0&csrf_token=" +
          csrf,
          {
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": "\{cookie.name}=\{cookie.value}",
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
            assert_false(@fs.exists(repo.git_dir(root)))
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
        assert_false(body.contains("delayed-form-private-value"))
        if rebuild {
          assert_true(body.contains("repository has changed"))
          assert_true(@runtime.list_secrets(pool, actor, repo).is_empty())
        }
        assert_true(@db_test.repository_secret_count(pool) == 0)
        assert_true(@db_test.secret_audit_count(pool) == 0)
      },
      body_read_started=started,
    )
  }
}
