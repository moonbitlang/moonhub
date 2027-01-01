///|
async test "ignore_whitespace diff option hides whitespace-only hunks and preserves inline comment line anchoring" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let main_head = @gitops.branch_sha(dir, "master")
      let base_content = "  header one\n\theader two\nline 3\nline 4\nline 5\n  old body\nline 7\n"
      let head_content = "header one\n  header two  \nline 3\nline 4\nline 5\n    new body\nline 7\n"
      let base = @test_support.merge_test_commit(
        dir, "ws-base", main_head, base_content,
      )
      let head = @test_support.merge_test_commit(
        dir, "ws-head", base, head_content,
      )
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Ignore whitespace", "", "ws-head", "ws-base", false,
      )
      let (coords, posted) = review_fixture(pool, scope)
      let url = "/alice/demo/merge-requests/1"
      let manifest = executor.manifest(dir, base, head, object_mode=RawObjects)
      let file = manifest.files
        .iter()
        .find_first(f => f.new_path == "README.md")
        .unwrap()

      // Page renders Ignore whitespace toggle and passes ignore_whitespace=true in diff state.
      let (page_res, html) = @http_test.http_get_path_with_cookie(
        port,
        "\{url}?tab=changes&\{coords}&ignore_whitespace=true",
        cookie,
      )
      assert_eq(page_res.code, 200)
      assert_true(html.contains("Ignore whitespace: true"))
      assert_true(html.contains("&quot;ignore_whitespace&quot;:true"))

      // Diff file endpoint with ignore_whitespace=true hides lines 1-2 while keeping line 6 coordinates.
      let (diff_res, diff_body) = @http_test.http_get_path_with_cookie(
        port,
        "\{url}/diff?\{coords}&file_id=\{file.id}&mode=line&ignore_whitespace=true",
        cookie,
      )
      assert_eq(diff_res.code, 200)
      assert_true(diff_body.contains("\"ignore_whitespace\":true"))
      assert_true(diff_body.contains("    new body"))
      assert_true(!diff_body.contains("header one"))

      // Inline comment anchored to original line 6 succeeds under ignore_whitespace=true.
      let token = @http_test.extract_attr(
        html, "name=\"csrf_token\"", "value=\"",
      )
      let result = executor.file(
        dir,
        manifest,
        file.id,
        @gitops.diff_options(mode="line", ignore_whitespace="true"),
        object_mode=RawObjects,
      )
      let hunk = result.document.unwrap().sections[0].hunks[0]
      let form = "csrf_token=\{token}&\{posted}&document_id=\{result.document_id}&file_id=\{file.id}&hunk_id=\{@web_context.url_escape_path(hunk.id)}&diff_page=1&mode=line&ignore_comments=false&ignore_tests=false&ignore_whitespace=true&path=README.md&side=new&start_line=6&end_line=6&body=Inline+on+line+6"
      let (post_res, _) = @http_test.http_post_path_with_cookie(
        port,
        "\{url}/inline-comment?tab=changes&\{coords}",
        form,
        cookie,
      )
      assert_eq(post_res.code, 303)
      let location = post_res.headers.get("location").unwrap()
      assert_true(location.contains("ignore_whitespace=true"))
      let discussions = @collaboration.list_merge_discussions(
        pool, scope, actor, mr, 1L,
      )
      assert_eq(discussions.length(), 1)
      let anchor = discussions[0].anchor.unwrap()
      assert_eq(anchor.new_path, "README.md")
      assert_eq(anchor.side, "new")
      assert_eq(anchor.start_line, 6L)
      assert_eq(anchor.end_line, 6L)
    },
    moondiff=true,
    diff_executor=executor,
  )
}
