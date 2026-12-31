///|
async test "workspace index Viewed and discussion cursors enforce read access CSRF and fixed identity" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let outsider = sessions.bob
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let (base, head) = @test_support.structured_diff_fixture(dir)
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Workspace HTTP", "", "paged-head", "paged-base",
        false,
      )
      let (coords, posted) = review_fixture(pool, scope)
      let url = "/alice/demo/merge-requests/1"
      let manifest = executor.manifest(dir, base, head, page=2)
      let file = manifest.files
        .iter()
        .find_first(f => f.new_path == "z-add.txt")
        .unwrap()
      let (index, body) = @http_test.http_get_path_with_cookie(
        port,
        url + "/diff/files?\{coords}&page=2",
        cookie,
      )
      assert_eq(index.code, 200)
      assert_eq(index.headers.get("Cache-Control"), Some("no-store"))
      assert_true(body.contains(file.id))
      let (denied, _) = @http_test.http_get_path_with_cookie(
        port,
        url + "/diff/files?\{coords}",
        outsider,
      )
      assert_eq(denied.code, 404)
      let (_, html) = @http_test.http_get_path_with_cookie(
        port,
        url + "?tab=changes&\{coords}&page=2",
        cookie,
      )
      assert_true(html.contains("data-repo-url=\"/alice/demo\""))
      assert_true(
        html.contains("href=\"/alice/demo/blob/\{base}/z-delete.txt\""),
      )
      assert_true(html.contains("href=\"/alice/demo/blob/\{head}/z-add.txt\""))
      let token = @http_test.extract_attr(
        html, "name=\"csrf_token\"", "value=\"",
      )
      let form = "\{posted}&page=2&file_id=\{file.id}&viewed=true&format=json"
      let (csrf, _) = @http_test.http_post_path_with_cookie(
        port,
        url + "/viewed",
        form,
        cookie,
      )
      assert_eq(csrf.code, 403)
      let (saved, _) = @http_test.http_post_path_with_cookie(
        port,
        url + "/viewed",
        "csrf_token=\{token}&\{form}",
        cookie,
      )
      assert_eq(saved.code, 200)
      let (wrong_page, _) = @http_test.http_post_path_with_cookie(
        port,
        url + "/viewed",
        "csrf_token=\{token}&\{posted}&page=1&file_id=\{file.id}&viewed=true",
        cookie,
      )
      assert_eq(wrong_page.code, 404)
      let result = executor.file(
        dir,
        manifest,
        file.id,
        @gitops.diff_options(mode="line", context_lines=23),
      )
      let hunk = result.document.unwrap().sections[0].hunks[0]
      let rejected_form = "csrf_token=\{token}&\{posted}&document_id=\{result.document_id}&file_id=\{file.id}&hunk_id=\{@web_context.url_escape_path(hunk.id)}&diff_page=2&mode=line&ignore_comments=true&ignore_tests=true&context_lines=23&path=z-add.txt&side=new&start_line=1&end_line=1&body=+++"
      let (rejected, recovery) = @http_test.http_post_path_with_cookie(
        port,
        url + "/inline-comment?tab=changes&\{coords}",
        rejected_form,
        cookie,
      )
      assert_eq(rejected.code, 400)
      assert_true(recovery.contains("data-inline-recovery"))
      assert_true(recovery.contains("Saved location: z-add.txt"))
      assert_true(recovery.contains("value=\"\{result.document_id}\""))
      assert_true(
        recovery.contains("maxlength=\"20000\" rows=\"4\">   </textarea>"),
      )
      assert_true(
        recovery.contains("type=\"hidden\" name=\"side\" value=\"new\""),
      )
      assert_true(!recovery.contains("Enter a code location manually"))
      let missing_file = "f".repeat(64)
      let missing_file_form = rejected_form
        .replace_all(old="file_id=\{file.id}", new="file_id=\{missing_file}")
        .replace_all(old="body=+++", new="body=Keep+my+inline+draft")
      let (unavailable, draft) = @http_test.http_post_path_with_cookie(
        port,
        url + "/inline-comment?tab=changes&\{coords}",
        missing_file_form,
        cookie,
      )
      assert_eq(unavailable.code, 400)
      assert_eq(unavailable.headers.get("Cache-Control"), Some("no-store"))
      assert_true(draft.contains("data-inline-recovery"))
      assert_true(
        draft.contains("The saved file is unavailable in this comparison."),
      )
      assert_true(
        draft.contains("Saved location: z-add.txt · new lines 1–1"),
      )
      assert_true(draft.contains("name=\"head_sha\" value=\"\{head}\""))
      assert_true(draft.contains("name=\"base_sha\" value=\"\{base}\""))
      assert_true(
        draft.contains(
          "href=\"\{url}?tab=changes&amp;\{@repo_test.escaped_coords(coords)}&amp;commit=\"",
        ),
      )
      assert_true(draft.contains("name=\"file_id\" value=\"\{missing_file}\""))
      assert_true(draft.contains(">Keep my inline draft</textarea>"))
      assert_true(draft.contains(">Back to changes</a>"))
      let (conversation, timeline) = @http_test.http_get_path_with_cookie(
        port, url, cookie,
      )
      assert_eq(conversation.code, 200)
      assert_false(timeline.contains("Keep my inline draft"))
      let prepared = @collaboration.prepare_anchored_merge_discussion(
        pool,
        scope,
        actor,
        mr,
        dir,
        Activity(1L),
        None,
        "z-add.txt",
        "new",
        1L,
        1L,
        "Inline thread",
        structured=(
          executor,
          {
            document_id: result.document_id,
            file_id: file.id,
            hunk_id: hunk.id,
            page: 2,
            options: result.options,
          },
        ),
      )
      let id = @collaboration.create_prepared_merge_discussion(
        pool, scope, actor, mr, prepared,
      )
      for i in 0..<53 {
        ignore(
          @collaboration.reply_merge_discussion(
            pool,
            scope,
            actor,
            mr,
            id,
            "Reply \{i}",
          ),
        )
      }
      let endpoint = url +
        "/diff/discussions?\{coords}&page=2&file_id=" +
        file.id
      let (threads, fragments) = @http_test.http_get_path_with_cookie(
        port, endpoint, cookie,
      )
      assert_eq(threads.code, 200)
      assert_true(fragments.contains("data-discussion-page"))
      assert_true(fragments.contains("inline-thread"))
      assert_true(fragments.contains("inline-comment-menu"))
      assert_true(fragments.contains("data-relative-time"))
      assert_true(fragments.contains("data-replies-more"))
      assert_true(fragments.contains("Reply 49"))
      assert_false(fragments.contains("Reply 50"))
      let cursor = @http_test.extract_attr(
        fragments, "data-replies-more", "data-after=\"",
      )
      let (replies, more) = @http_test.http_get_path_with_cookie(
        port,
        endpoint + "&discussion=\{id}&after=\{cursor}",
        cookie,
      )
      assert_eq(replies.code, 200)
      assert_true(more.contains("Reply 50"))
      assert_true(more.contains("inline-comment-menu"))
      assert_true(more.contains("Reply 52"))
      let (empty, none) = @http_test.http_get_path_with_cookie(
        port,
        endpoint + "&after=\{id}",
        cookie,
      )
      assert_eq(empty.code, 200)
      assert_false(none.contains("Inline thread"))
      for _ in 0..<53 {
        ignore(
          @collaboration.create_prepared_merge_discussion(
            pool, scope, actor, mr, prepared,
          ),
        )
      }
      let (_, first_batch) = @http_test.http_get_path_with_cookie(
        port, endpoint, cookie,
      )
      assert_eq(first_batch.split("data-discussion-anchor").count(), 51)
      let next = @http_test.extract_attr(
        first_batch, "data-discussion-page", "data-next=\"",
      )
      let (_, last_batch) = @http_test.http_get_path_with_cookie(
        port,
        endpoint + "&after=" + next,
        cookie,
      )
      assert_eq(last_batch.split("data-discussion-anchor").count(), 5)
    },
    moondiff=true,
    diff_executor=executor,
  )
}

///|
async test "ordinary links and Viewed survive target advances while historical tips remain exact" {
  let executor = @gitops.DiffExecutor::new()
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(
        dir, "feature", base, "topic\n",
      )
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Target advances", "", "feature", "master", false,
      )
      let b = @test_support.merge_test_commit(dir, "master", base, "middle\n")
      let mid = @collaboration.refresh_merge_request(pool, scope, dir, mr)
      let path = "/alice/demo/merge-requests/1"
      let coords = "base_sha=\{base}&head_sha=\{head}&target=master"
      let (_, html) = @http_test.http_get_path_with_cookie(
        port,
        path + "?tab=changes",
        cookie,
      )
      let token = @http_test.extract_attr(
        html, "name=\"csrf_token\"", "value=\"",
      )
      assert_true(
        html.contains(
          "?tab=commits&amp;" + @repo_test.escaped_coords(coords) + "\"",
        ),
      )
      assert_true(
        html.contains(
          "data-draft-range=\"&amp;" + @repo_test.escaped_coords(coords) + "\"",
        ),
      )
      assert_false(html.contains("target_sha=" + b))
      let prepared = @collaboration.prepare_anchored_merge_discussion(
        pool,
        scope,
        actor,
        mid,
        dir,
        Coordinates(base, head, "master", None),
        None,
        "README.md",
        "new",
        1L,
        1L,
        "comment",
      )
      ignore(@test_support.merge_test_commit(dir, "master", b, "last\n"))
      let latest = @collaboration.refresh_merge_request(pool, scope, dir, mid)
      let (reloaded, _) = @http_test.http_get_path_with_cookie(
        port,
        path + "?tab=commits&" + coords,
        cookie,
      )
      assert_eq(reloaded.code, 200)
      let (expired, _) = @http_test.http_get_path_with_cookie(
        port,
        path + "?tab=changes&" + coords + "&target_sha=" + b,
        cookie,
      )
      assert_eq(expired.code, 404)
      let (original, _) = @http_test.http_get_path_with_cookie(
        port,
        path + "?tab=changes&activity=" + mr.range_activity_id.to_string(),
        cookie,
      )
      assert_eq(
        original.headers.get("location"),
        Some(path + "?tab=changes&" + coords + "&target_sha=" + base),
      )
      let file = executor.manifest(dir, base, head).files
        .iter()
        .find_first(f => f.new_path == "README.md")
        .unwrap()
      let (saved, _) = @http_test.http_post_path_with_cookie(
        port,
        path + "/viewed",
        "csrf_token=\{token}&\{coords}&page=1&file_id=\{file.id}&viewed=true&format=json",
        cookie,
      )
      assert_eq(saved.code, 200)
      ignore(
        @collaboration.create_prepared_merge_discussion(
          pool, scope, actor, latest, prepared,
        ),
      )
    },
    diff_executor=executor,
  )
}

///|
async test "legacy inline drafts require the same raw document, hunk and coordinates" {
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(
        dir,
        "topic",
        base,
        "original\n",
        preserve_files=true,
      )
      ignore(
        @collaboration.create_merge_request(
          pool, scope, dir, actor, "Saved draft", "", "topic", "master", false,
        ),
      )
      let (coords, posted) = review_fixture(pool, scope)
      let url = "/alice/demo/merge-requests/1"
      let (_, html) = @http_test.http_get_path_with_cookie(
        port,
        url + "?tab=changes&\{coords}",
        sessions.alice,
      )
      let token = @http_test.extract_attr(
        html, "name=\"csrf_token\"", "value=\"",
      )
      let executor = @gitops.DiffExecutor::new(
        worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
      )
      let manifest = executor.manifest(dir, base, head)
      let file = manifest.files[0]
      let result = executor.file(
        dir,
        manifest,
        file.id,
        @gitops.diff_options(context_lines=23),
      )
      let hunk = @web_context.url_escape_path(
        result.document.unwrap().sections[0].hunks[0].id,
      )
      // Recreate the old wire encoding independently of the production encoder.
      fn digest(value : Json) -> String {
        @crypto.bytes_to_hex_string(
          @crypto.sha256(@utf8.encode(value.stringify())),
        )
      }
      let comparison = digest([dir, base, head])
      fn legacy_id(engine : String) -> String {
        digest([
          result.protocol,
          engine,
          comparison,
          file.id,
          result.options.to_json(),
        ])
      }
      let legacy = legacy_id(result.engine)
      assert_true(legacy != result.document_id)
      let form = "csrf_token=\{token}&\{posted}&document_id=\{legacy}&file_id=\{file.id}&hunk_id=\{hunk}&diff_page=1&mode=lexical&ignore_comments=true&ignore_tests=true&context_lines=23&path=README.md&side=new&start_line=1&end_line=1&body=Saved+text"
      let endpoint = url + "/inline-comment?tab=changes&\{coords}"
      ignore(@gitops.run_git(dir, ["replace", head, base]))
      for
        (key, value) in [
          ("document_id=\{legacy}", "document_id=\{legacy_id("other")}"),
          ("context_lines=23", "context_lines=24"),
          ("file_id=\{file.id}", "file_id=\{"f".repeat(64)}"),
          ("hunk_id=\{hunk}", "hunk_id=invalid"),
          ("path=README.md", "path=other.md"),
          ("end_line=1", "end_line=2"),
        ] {
        let (response, recovery) = @http_test.http_post_path_with_cookie(
          port,
          endpoint,
          form.replace_all(old=key, new=value),
          sessions.alice,
        )
        assert_eq(response.code, 400, msg=key)
        assert_true(recovery.contains("data-inline-recovery"))
        assert_true(recovery.contains(">Saved text</textarea>"))
        assert_true(recovery.contains("Copy your"))
        let path = if key.has_prefix("path=") {
          "other.md"
        } else {
          "README.md"
        }
        let end = if key.has_prefix("end_line=") { "2" } else { "1" }
        assert_true(
          recovery.contains("Saved location: \{path} · new lines 1–\{end}"),
        )
      }
      let (saved, _) = @http_test.http_post_path_with_cookie(
        port,
        endpoint,
        form,
        sessions.alice,
      )
      assert_eq(saved.code, 303)
      let (_, timeline) = @http_test.http_get_path_with_cookie(
        port,
        url,
        sessions.alice,
      )
      assert_true(timeline.contains("Saved text"))
    },
    moondiff=true,
  )
}
