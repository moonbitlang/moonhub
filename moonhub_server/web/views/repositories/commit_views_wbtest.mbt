///|
async test "structured commit view pins the current file while pagination clears it" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @repo_test.with_repository_test_app(
    @page_test.pages(browser_pages),
    (port, _, root, sessions) => {
      let cookie = sessions.alice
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
        let (response, html) = @http_test.http_get_path_with_cookie(
          port,
          view_url + "&mode=\{mode}&ignore_comments=false&ignore_tests=true",
          cookie,
        )
        assert_eq(response.code, 200)
        assert_eq(
          @http_test.extract_attr(
            html, "moonhub-structured-diff", "data-view-url=\"",
          ).replace_all(old="&amp;", new="&"),
          view_url,
        )
        assert_eq(
          @http_test.extract_attr(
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
  @repo_test.with_repository_test_app(
    @page_test.pages(browser_pages),
    (port, _, root, sessions) => {
      let cookie = sessions.alice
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
      let (response, html) = @http_test.http_get_path_with_cookie(
        port,
        url + "?fixed=1&page=2" + selected,
        cookie,
      )
      assert_eq(response.code, 200, msg=html)
      assert_true(html.contains("Paged head"))
      assert_true(html.contains("112 files changed"))
      assert_true(html.contains("class=\"additions\">+110</span>"))
      assert_true(html.contains("class=\"deletions\">−107</span>"))
      assert_true(html.contains(">after<"))
      assert_false(html.contains("Replacement"))
      assert_false(html.contains("z-replacement-only.txt"))
      let html_manifest = @http_test.extract_attr(
        html, "moonhub-structured-diff", "data-manifest=\"",
      )
      let html_file = @http_test.extract_attr(
        html, "moonhub-structured-diff", "data-selected=\"",
      )
      for page in [1, 2] {
        let (response, body) = @http_test.http_get_path_with_cookie(
          port,
          url + "/diff?fixed=1&page=\{page}",
          cookie,
        )
        assert_eq(response.code, 200, msg=body)
        let manifest : @gitops.DiffManifest = @json.from_json(@json.parse(body))
        assert_eq(manifest.base_sha, base)
        assert_eq(manifest.head_sha, head)
        assert_eq(manifest.page, page)
        assert_true(
          manifest.summary
          is Some(
            {
              total_files: 112,
              additions: Some(110L),
              deletions: Some(107L),
              binary_files: 0,
            },
          ),
        )
        assert_false(
          manifest.files.iter().any(f => f.new_path == "z-replacement-only.txt"),
        )
        assert_true(manifest.comparison_id != cached.comparison_id)
        assert_true(html_manifest.contains(manifest.comparison_id))
        assert_true(html_file.contains(manifest.comparison_id))
      }
      let (response, body) = @http_test.http_get_path_with_cookie(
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
    @async.with_task_group(group => {
      let app = @moonback.App(
        read_only_browser,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      for commit in [source, merged] {
        let (response, html) = @http_test.http_get_path(
          server.local_addr().port.to_int(),
          "/alice/demo/commit/\{commit}",
        )
        assert_eq(response.code, 200)
        assert_false(html.contains("<h2>Changes</h2>"))
        assert_true(html.contains("data-copy-sha=\"\{commit}\""))
        assert_true(html.contains("/tree/\{commit}"))
        assert_true(html.contains("/commit/\{original}"))
        assert_true(html.contains("2 files changed"))
        assert_true(html.contains("class=\"additions\">+2</span>"))
        assert_true(html.contains("class=\"deletions\">−2</span>"))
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
      let (response, html) = @http_test.http_get_path(
        server.local_addr().port.to_int(),
        "/alice/demo/commit/\{empty}",
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("No file changes."))
      assert_true(html.contains("0 files changed"))
      assert_true(html.contains("class=\"additions\">+0</span>"))
      assert_true(html.contains("class=\"deletions\">−0</span>"))
      assert_true(!html.contains("<moonhub-commit-diff>"))
    })
  })
}

///|
async test "commit statistics timeout keeps the root navigable and a retry restores cached totals" {
  if @async.platform is Windows {
    return
  }
  let executor = @gitops.DiffExecutor::new()
  @repo_test.with_repository_test_app(
    @page_test.pages(browser_pages),
    (port, _, root, sessions) => {
      let cookie = sessions.alice
      let dir = root + "/alice/demo.git"
      let head = @gitops.branch_sha(dir, "master")
      let url = "/alice/demo/commit/\{head}"
      // A root comparison needs no attributes for --raw. Git reads the FIFO
      // when computing --numstat, so only the statistics command blocks.
      let fifo = dir + "/info/attributes"
      let code = @process.run(
          "mkfifo",
          [fifo],
          stdout=Collect,
          stderr=DuplicateStdout,
        ).exit_code
      assert_eq(code, 0)
      let (response, html) = @async.with_timeout(10000, () => {
        @http_test.http_get_path_with_cookie(port, url, cookie)
      })
      @fs.remove(fifo)
      assert_eq(response.code, 200)
      assert_true(html.contains("Root commit"))
      assert_true(html.contains("2 files changed"))
      assert_true(html.contains("Stats unavailable"))
      assert_false(html.contains("class=\"additions\""))
      assert_true(html.contains("Retry statistics"))
      assert_true(html.contains("README.md"))
      assert_eq(executor.completed, 1)
      assert_eq(executor.cache_hits, 0)
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        url + "/diff/files?page=1&retry_stats=true",
        cookie,
      )
      assert_eq(response.code, 200)
      assert_true(
        @json.parse(body)
        is {
          "manifest": {
            "summary": {
              "total_files": 2,
              "additions": "2",
              "deletions": "0",
              ..
            },
            "files": [
              { "stats_status": "text", .. },
              { "stats_status": "text", .. },
            ],
            ..
          },
          ..
        },
      )
      let (response, html) = @http_test.http_get_path_with_cookie(
        port, url, cookie,
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("class=\"additions\">+2</span>"))
      assert_true(html.contains("class=\"deletions\">−0</span>"))
      assert_false(html.contains("Stats unavailable"))
      assert_eq(executor.completed, 2)
      assert_eq(executor.cache_hits, 1)
    },
    moondiff=true,
    diff_executor=executor,
  )
}

///|
async test "patch pages survive summary queue timeout and reuse stats without a worker" {
  let executor = @gitops.DiffExecutor::new(worker="/missing/diff-worker")
  @web_testkit.with_server(
    @page_test.pages(browser_pages),
    (port, _, sessions) => {
      let cookie = sessions.alice
      let head = @gitops.branch_sha(
        @web_testkit.test_repo_root + "/alice/demo.git",
        "master",
      )
      executor.slots.acquire()
      let (response, html) = @http_test.http_get_path_with_cookie(
        port, "/alice/demo/commit/master", cookie,
      )
      executor.slots.release()
      assert_eq(response.code, 200)
      assert_true(html.contains("<moonhub-commit-diff>"))
      assert_true(html.contains("Stats unavailable"))
      assert_false(html.contains("class=\"additions\""))
      let retry = "/alice/demo/commit/\{head}?retry_stats=true"
      assert_true(html.contains(retry))
      for _ in 0..<2 {
        let (response, html) = @http_test.http_get_path_with_cookie(
          port, retry, cookie,
        )
        assert_eq(response.code, 200)
        assert_true(html.contains("<moonhub-commit-diff>"))
        assert_true(html.contains("2 files changed"))
        assert_true(html.contains("class=\"additions\">+2</span>"))
      }
      assert_eq(executor.completed, 1)
      assert_eq(executor.cache_hits, 1)
    },
    configure=_ => {
      [@moonback.Config::custom(@web_context.diff_executor_key, executor)]
    },
  )
}

///|
async test "commit page marks truncated messages and branches and preserves issue links" {
  @repo_test.with_repository_test_app(
    @page_test.pages(browser_pages),
    (port, _, root, sessions) => {
      let cookie = sessions.alice
      let dir = root + "/alice/demo.git"
      let tree = @gitops.run_git(dir, ["rev-parse", "master^{tree}"])
        .trim()
        .to_owned()
      let head = @gitops.merge_git(
          dir,
          ["commit-tree", tree],
          input="Fix #42\n\n<preview>\n" +
            "月".repeat(700000) +
            "end of message",
        )
        .trim()
        .to_owned()
      let refs = StringBuilder()
      for i in 100..<201 {
        refs.write_string("create refs/heads/topic-\{i} \{head}\n")
      }
      ignore(
        @gitops.merge_git(
          dir,
          ["update-ref", "--stdin"],
          input=refs.to_string(),
        ),
      )
      let (response, html) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/commit/\{head}",
        cookie,
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("href=\"/alice/demo/issues/42\""))
      assert_true(html.contains("&lt;preview&gt;"))
      assert_true(html.contains("Commit message truncated."))
      assert_false(html.contains("end of message"))
      assert_false(html.contains("�"))
      assert_true(html.contains("/tree/topic-199"))
      assert_false(html.contains("/tree/topic-200"))
      assert_true(html.contains("Showing the first 100 branches."))
      assert_true(html.contains("2 files changed"))
    },
    moondiff=true,
  )
}
