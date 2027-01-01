///|
async test "structured diff preserves patch compatibility permissions and validates document anchors" {
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "structured", "write", 1,
      )
      let repo = @test_support.move_demo_to_workshop(pool, root)
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(
        dir, "feature", base, "changed\n",
      )
      let blob = @gitops.merge_git(dir, ["rev-parse", head + ":README.md"])
        .trim()
        .to_owned()
      let other = @gitops.merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input="decoy\n",
        )
        .trim()
        .to_owned()
      ignore(@gitops.run_git(dir, ["replace", blob, other]))
      ignore(@gitops.run_git(dir, ["replace", head, base]))
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Structured", "", "feature", "master", false,
      )
      let url = "/repos/workshop/demo/mrs/1/diff?page=1"
      let (status, legacy) = @http_test.api_request(
        port,
        url + "&mode=invalid",
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      let patch : @v1.DiffResponse[@v1.PatchContent] = @json.from_json(legacy)
      assert_true(patch.content.patch.contains("changed"))
      let (status, manifest) = @http_test.api_request(
        port,
        url + "&format=structured",
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      let page : @v1.DiffResponse[@gitops.DiffManifest] = @json.from_json(
        manifest,
      )
      assert_eq(page.content.protocol, "moonhub-diff/1")
      assert_eq(page.metadata.base_sha.0.0, base)
      let file_id = page.content.files
        .iter()
        .find_first(f => f.new_path == "README.md")
        .unwrap().id
      let file_url = url + "&format=structured&file_id=" + file_id
      let (status, result) = @http_test.api_request(
        port,
        file_url,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      let detail : @v1.DiffResponse[@gitops.FileDiff] = @json.from_json(result)
      assert_eq(detail.content.file.id, file_id)
      assert_eq(detail.content.options.mode, "line")
      let document_id = detail.content.document_id
      let hunk_id = detail.content.document.unwrap().sections[0].hunks[0].id
      let body : Map[String, Json] = {
        "base_sha": Json(base),
        "head_sha": Json(mr.head_sha.unwrap()),
        "target": Json("master"),
        "path": Json("README.md"),
        "side": Json("new"),
        "start_line": Json("1"),
        "end_line": Json("1"),
        "body": Json("Structured comment"),
        "document_id": Json(document_id),
        "file_id": Json(file_id),
        "hunk_id": Json(hunk_id),
        "mode": Json("line"),
        "ignore_comments": Json::boolean(false),
        "ignore_tests": Json::boolean(false),
      }
      let (status, created) = @http_test.api_request(
        port,
        "/repos/workshop/demo/mrs/1/inline-comment",
        token,
        Some(Json(body)),
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(
        created
        is {
          "discussion": { "anchor": { "context": String(context), .. }, .. },
          ..
        } &&
        context.contains("changed"),
      )
      for key in ["document_id", "file_id", "hunk_id"] {
        let partial = body.copy()
        partial.remove(key)
        let (status, _) = @http_test.api_request(
          port,
          "/repos/workshop/demo/mrs/1/inline-comment",
          token,
          Some(Json(partial)),
          prefix="/-/api/v1",
        )
        assert_eq(status, 400)
      }
      body.set("document_id", Json("0".repeat(64)))
      let (status, stale) = @http_test.api_request(
        port,
        "/repos/workshop/demo/mrs/1/inline-comment",
        token,
        Some(Json(body)),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      assert_true(
        stale is { "error": { "code": String("stale_version"), .. }, .. },
      )
      body.set("document_id", Json(document_id))
      body.set("end_line", Json("101"))
      let (status, _) = @http_test.api_request(
        port,
        "/repos/workshop/demo/mrs/1/inline-comment",
        token,
        Some(Json(body)),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      let (status, _) = @http_test.api_request(
        port,
        url + "&format=structured&file_id=" + base,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 404)
      let (status, _) = @http_test.api_request(
        port,
        url + "&format=structured&mode=invalid",
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      let (page, html) = @http_test.http_get_path_with_cookie(
        port, "/workshop/demo/merge-requests/1?tab=changes", cookie,
      )
      assert_eq(page.code, 200)
      assert_true(html.contains("<moonhub-structured-diff"))
      let (page, html) = @http_test.http_get_path_with_cookie(
        port,
        "/workshop/demo/merge-requests/1?tab=changes&file_id=" + file_id,
        cookie,
      )
      assert_eq(page.code, 200)
      assert_true(html.contains("new 1: changed"))
      let (page, response) = @http_test.http_get_path_with_cookie(
        port,
        "/workshop/demo/merge-requests/1/diff?file_id=" + file_id,
        cookie,
      )
      assert_eq(page.code, 200)
      assert_eq(page.headers.get("Cache-Control"), Some("no-store"))
      assert_true(response.contains(document_id))
      assert_eq(mr.range_activity_id, 1L)
      // Cache results never bypass revocation of repository access.
      ignore(@db_test.remove_team_member(pool, scope.team_id, actor.id))
      let (status, _) = @http_test.api_request(
        port,
        file_url,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 404)
    },
    moondiff=true,
  )
}

///|
async test "manifest admission failures return retryable HTTP responses and keep MR comments" {
  let executor = @gitops.DiffExecutor::new()
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "manifest busy", "write", 1,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let head = @test_support.merge_test_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "master"),
        "changed\n",
      )
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Busy manifest", "", "feature", "master", false,
      )
      let prepared = @collaboration.prepare_anchored_merge_discussion(
        pool,
        scope,
        actor,
        mr,
        dir,
        Activity(1L),
        None,
        "README.md",
        "new",
        1L,
        1L,
        "Keep this discussion",
      )
      ignore(
        @collaboration.create_prepared_merge_discussion(
          pool, scope, actor, mr, prepared,
        ),
      )
      executor.slots.acquire()
      defer executor.slots.release()
      let (status, json) = @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/diff?format=structured",
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 503)
      assert_true(
        json is { "error": { "code": String("diff_unavailable"), .. }, .. },
      )
      for
        path in [
          "/alice/demo/merge-requests/1/diff",
          "/alice/demo/commit/\{head}/diff",
        ] {
        let (response, _) = @http_test.http_get_path_with_cookie(
          port, path, cookie,
        )
        assert_eq(response.code, 503)
        assert_eq(response.headers.get("Retry-After"), Some("2"))
      }
      let (response, html) = @http_test.http_get_path_with_cookie(
        port, "/alice/demo/merge-requests/1?tab=changes", cookie,
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("queue wait exceeded"))
      assert_true(html.contains("Keep this discussion"))
    },
    moondiff=true,
    diff_executor=executor,
  )
}

///|
async test "non UTF8 Git paths are isolated in API and server rendered file lists" {
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "byte paths", "write", 1,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      ignore(@test_support.structured_diff_fixture(dir))
      ignore(
        @collaboration.create_merge_request(
          pool, scope, dir, actor, "Byte paths", "", "paged-head", "paged-base",
          false,
        ),
      )
      let url = "/repos/alice/demo/mrs/1/diff?format=structured"
      let (status, manifest) = @http_test.api_request(
        port,
        url,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      guard manifest is { "files": Array(files), .. } else {
        fail("missing manifest")
      }
      let mut count = 0
      for file in files {
        if file is { "id": String(id), "path_error": String(_), .. } {
          count += 1
          let (status, result) = @http_test.api_request(
            port,
            url + "&file_id=" + id,
            token,
            None,
            prefix="/-/api/v1",
          )
          assert_eq(status, 200)
          assert_true(result is { "error": String(_), "document": Null, .. })
        }
      }
      assert_eq(count, 3)
      let (response, html) = @http_test.http_get_path_with_cookie(
        port, "/alice/demo/merge-requests/1?tab=changes", cookie,
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("non-UTF-8 path"))
      guard files
        .iter()
        .find_first(f => f is { "new_path": String("a-100.txt"), .. })
        is Some({ "id": String(id), .. }) else {
        fail("normal file missing")
      }
      let (status, result) = @http_test.api_request(
        port,
        url + "&file_id=" + id,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(result is { "document": Object(_), .. })
    },
    moondiff=true,
  )
}
