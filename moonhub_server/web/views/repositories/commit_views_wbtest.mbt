///|
async test "structured commit view pins the current file while pagination clears it" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @web_testkit.with_repository_test_app(
    (port, _, root, cookie, _) => {
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let dir = repo.git_dir(root)
      let (base, head) = @test_support.structured_diff_fixture(dir)
      let manifest = executor.manifest(
        dir,
        base,
        head,
        page=2,
        object_mode=RawObjects,
      )
      let file = manifest.files
        .iter()
        .find_first(f => f.new_path == "z-add.txt")
        .unwrap()
      let view_url = "/alice/demo/commit/\{head}?fixed=1&page=2&file_id=\{file.id}"
      for mode in ["lexical", "ast", "line"] {
        let (response, html) = @web_testkit.http_get_path_with_cookie(
          port,
          view_url + "&mode=\{mode}&ignore_comments=false&ignore_tests=true",
          cookie,
        )
        assert_eq(response.code, 200)
        assert_eq(
          @web_testkit.extract_attr(
            html, "moonhub-structured-diff", "data-view-url=\"",
          ).replace_all(old="&amp;", new="&"),
          view_url,
        )
        assert_eq(
          @web_testkit.extract_attr(
            html, "moonhub-structured-diff", "data-page-url=\"",
          ).replace_all(old="&amp;", new="&"),
          "/alice/demo/commit/\{head}?fixed=1",
        )
        for next in ["lexical", "ast", "line"] {
          let link = view_url +
            "&mode=\{next}&ignore_comments=false&ignore_tests=true#diff-code"
          assert_true(
            html.contains("href=\"\{link.replace_all(old="&", new="&amp;")}\""),
          )
        }
        assert_true(
          html.contains(
            "&quot;mode&quot;:&quot;\{mode}&quot;,&quot;ignore_comments&quot;:false,&quot;ignore_tests&quot;:true",
          ),
        )
        assert_true(
          html.contains(
            "&amp;page=1&amp;mode=\{mode}&amp;ignore_comments=false&amp;ignore_tests=true\">Previous files</a>",
          ),
        )
        assert_true(html.contains("</nav></div></moonhub-structured-diff>"))
      }
    },
    moondiff=true,
    diff_executor=executor,
  )
}

///|
async test "commit diff pages and JSON bypass replacement-aware manifest and file caches" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @web_testkit.with_repository_test_app(
    (port, _, root, cookie, _) => {
      let dir = root + "/alice/demo.git"
      let (base, head) = @test_support.structured_diff_fixture(dir)
      let blob = @gitops.run_git(dir, ["rev-parse", head + ":z-add.txt"])
        .trim()
        .to_owned()
      let replacement_blob = @gitops.merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input="Replacement source\n",
        )
        .trim()
        .to_owned()
      let head_entries = @gitops.run_git(dir, ["ls-tree", head])
      let replacement_tree = @gitops.merge_git(
          dir,
          ["mktree"],
          input=head_entries + "100644 blob \{blob}\tz-replacement-only.txt\n",
        )
        .trim()
        .to_owned()
      let replacement = @gitops.merge_git(dir, [
          "commit-tree", replacement_tree, "-m", "Replacement commit",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.run_git(dir, ["replace", head, replacement]))
      ignore(@gitops.run_git(dir, ["replace", blob, replacement_blob]))

      let cached = executor.manifest(dir, base, head, page=2)
      assert_true(
        cached.files.iter().any(f => f.new_path == "z-replacement-only.txt"),
      )
      let id = cached.files
        .iter()
        .find_first(f => f.new_path == "z-add.txt")
        .unwrap().id
      let cached_file = executor.file(dir, cached, id, @gitops.diff_options())
      assert_true(Json(cached_file).stringify().contains("Replacement source"))

      let url = "/alice/demo/commit/\{head}"
      let selected = "&file_id=" + id
      let (response, html) = @web_testkit.http_get_path_with_cookie(
        port,
        url + "?fixed=1&page=2" + selected,
        cookie,
      )
      assert_eq(response.code, 200, msg=html)
      assert_true(html.contains("Paged head"))
      assert_true(html.contains(">after<"))
      assert_false(html.contains("Replacement"))
      assert_false(html.contains("z-replacement-only.txt"))
      let html_manifest = @web_testkit.extract_attr(
        html, "moonhub-structured-diff", "data-manifest=\"",
      )
      let html_file = @web_testkit.extract_attr(
        html, "moonhub-structured-diff", "data-selected=\"",
      )
      for page in [1, 2] {
        let (response, body) = @web_testkit.http_get_path_with_cookie(
          port,
          url + "/diff?fixed=1&page=\{page}",
          cookie,
        )
        assert_eq(response.code, 200, msg=body)
        let manifest : @gitops.DiffManifest = @json.from_json(@json.parse(body))
        assert_eq(manifest.base_sha, base)
        assert_eq(manifest.head_sha, head)
        assert_eq(manifest.page, page)
        assert_false(
          manifest.files.iter().any(f => f.new_path == "z-replacement-only.txt"),
        )
        assert_true(manifest.comparison_id != cached.comparison_id)
        assert_true(html_manifest.contains(manifest.comparison_id))
        assert_true(html_file.contains(manifest.comparison_id))
      }
      let (response, body) = @web_testkit.http_get_path_with_cookie(
        port,
        url + "/diff?fixed=1&page=2" + selected,
        cookie,
      )
      assert_eq(response.code, 200, msg=body)
      guard @json.parse(body)
        is {
          "comparison_id": String(comparison_id),
          "document_id": String(document_id),
          "file": { "id": String(file_id), .. },
          "error": Null,
          "document": Object(_),
          ..
        } else {
        fail("missing structured file document")
      }
      assert_eq(file_id, id)
      assert_true(body.contains("\"text\":\"after\""))
      assert_false(body.contains("Replacement source"))
      assert_true(document_id != cached_file.document_id)
      assert_true(html_manifest.contains(comparison_id))
      assert_true(html_file.contains(document_id))
      assert_eq(
        executor.manifest(dir, base, head, page=2).comparison_id,
        cached.comparison_id,
      )
      assert_eq(
        Json(executor.file(dir, cached, id, @gitops.diff_options())),
        Json(cached_file),
      )
    },
    moondiff=true,
    diff_executor=executor,
  )
}

///|
test "streamed patch markup is escaped without corrupting UTF-8 boundaries" {
  assert_eq(
    escape_html_text_chunk(b"</pre><script>&lt; & text</script>"),
    b"&lt;/pre&gt;&lt;script&gt;&amp;lt; &amp; text&lt;/script&gt;",
  )
  let source = @utf8.encode("<\u{4e2d}\u{6587}> & \u{1f600}")
  let result : Array[Byte] = []
  for byte in source {
    result.append(escape_html_text_chunk(Bytes::from_array([byte])).to_array())
  }
  assert_eq(
    @utf8.decode(Bytes::from_array(result)),
    "&lt;\u{4e2d}\u{6587}&gt; &amp; \u{1f600}",
  )
}

///|
async test "commit changes escape patch content and normalize merge patches" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let original = @gitops.run_git(git_dir, ["rev-parse", "master"])
      .trim()
      .to_owned()
    let source = @test_support.merge_test_commit(
      git_dir, "html-patch", original, "</pre><script>window.patchExecuted = true</script>\n<div>A &amp; B</div>\n",
    )
    let tree = @gitops.run_git(git_dir, ["rev-parse", "\{source}^{tree}"])
      .trim()
      .to_owned()
    let merged = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", original, "-p", source, "-m", "Merge HTML changes",
      ])
      .trim()
      .to_owned()
    let empty = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", merged, "-m", "No content changes",
      ])
      .trim()
      .to_owned()
    // Repository preferences must not change the parser's expected patch format.
    ignore(@gitops.run_git(git_dir, ["config", "color.ui", "always"]))
    ignore(@gitops.run_git(git_dir, ["config", "diff.noprefix", "true"]))
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(repo_root=root),
    )
    defer app.close()
    @async.with_task_group(group => {
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      for commit in [source, merged] {
        let (response, html) = @web_testkit.http_get_path(
          server.addr.port(),
          "/alice/demo/commit/\{commit}",
        )
        assert_eq(response.code, 200)
        assert_false(html.contains("<h2>Changes</h2>"))
        assert_true(html.contains("data-copy-sha=\"\{commit}\""))
        assert_true(html.contains("/tree/\{commit}"))
        assert_true(html.contains("/commit/\{original}"))
        if commit == merged {
          assert_true(html.contains("/commit/\{source}"))
        }
        assert_true(
          html.contains(
            "<pre data-patch=\"\">diff --git a/README.md b/README.md",
          ),
        )
        assert_true(
          html.contains(
            "+&lt;/pre&gt;&lt;script&gt;window.patchExecuted = true&lt;/script&gt;",
          ),
        )
        assert_true(html.contains("+&lt;div&gt;A &amp;amp; B&lt;/div&gt;"))
        assert_true(!html.contains("<script>window.patchExecuted"))
        assert_true(!html.contains("diff --cc "))
        assert_true(!html.contains("\u{1b}["))
      }
      let (response, html) = @web_testkit.http_get_path(
        server.addr.port(),
        "/alice/demo/commit/\{empty}",
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("No file changes."))
      assert_true(!html.contains("<moonhub-commit-diff>"))
    })
  })
}
