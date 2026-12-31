///|
async test "file breadcrumbs navigate ancestors at the selected revision and parent rows ascend one level" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let original = @gitops.run_git(git_dir, ["rev-parse", "master"])
      .trim()
      .to_owned()
    let blob = @gitops.run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let mut tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{blob}\tmain.mbt\n",
      )
      .trim()
      .to_owned()
    // Literal percent escapes must not turn into a different path on navigation.
    let directory = "文档 %23 #?&<name>"
    for name in [directory, "src"] {
      tree = @gitops.merge_git(
          git_dir,
          ["mktree", "-z"],
          input="040000 tree \{tree}\t\{name}\u{0}",
        )
        .trim()
        .to_owned()
    }
    let commit = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", original, "-m", "Nested breadcrumb fixture",
      ])
      .trim()
      .to_owned()
    for
      reference in [
        "refs/heads/feature/breadcrumbs", "refs/tags/releases/v3", "refs/heads/feature/%23+中文",
      ] {
      ignore(@gitops.run_git(git_dir, ["update-ref", reference, commit]))
    }
    @async.with_task_group(group => {
      let app = @moonback.App(
        read_only_browser,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      let port = server.local_addr().port.to_int()
      for path in ["%2E%2E", "%FF", "%GG"] {
        let (response, _) = @http_test.http_get_path(
          port,
          "/alice/demo/tree/feature/breadcrumbs/\{path}",
        )
        assert_eq(response.code, 400)
      }
      for href in ["/alice/demo", "/alice/demo/tree"] {
        let (response, html) = @http_test.http_get_path(port, href)
        assert_eq(response.code, 200, msg=href)
        assert_false(html.contains("aria-label=\"File path\""), msg=href)
        assert_true(html.contains("class=\"commit-summary\""), msg=href)
        assert_true(html.contains("class=\"table-frame file-table\""), msg=href)
      }
      for
        rev in [
          "feature/breadcrumbs", "releases/v3", "feature/%23+中文", commit,
        ] {
        let rev = @web_context.url_escape_path(rev)
        let base = "/alice/demo/tree/\{rev}"
        let encoded = @web_context.url_escape_path(directory)
        for kind in ["tree", "blob"] {
          let path = if kind == "tree" {
            "src/\{encoded}"
          } else {
            "src/\{encoded}/main.mbt"
          }
          let (response, html) = @http_test.http_get_path(
            port,
            "/alice/demo/\{kind}/\{rev}/\{path}",
          )
          assert_eq(response.code, 200, msg=html)
          let header = html.split("aria-label=\"Breadcrumb\"><ol>").collect()[1]
          let header = header[:header.find("</nav>").unwrap()]
          assert_eq(header.split("<li>").count(), 3)
          assert_true(
            header.contains("href=\"/alice\" title=\"alice\">alice</a>"),
          )
          assert_true(
            header.contains("href=\"/alice/demo\" title=\"demo\">demo</a>"),
          )
          assert_true(header.contains("aria-hidden=\"true\">/</span>"))
          assert_false(header.contains("aria-current=\"page\""))
          let trail = html.split("aria-label=\"File path\"><ol>").collect()[1]
          let trail = trail[:trail.find("</nav>").unwrap()]
          assert_true(
            trail.contains("href=\"\{base}\" title=\"demo\">demo</a>"),
          )
          assert_true(trail.contains("href=\"\{base}/src\""))
          assert_eq(trail.split("aria-current=\"page\"").count(), 2)
          assert_eq(
            trail.split("aria-hidden=\"true\">/</span>").count(),
            if kind == "blob" {
              4
            } else {
              3
            },
          )
          assert_true(trail.contains("&lt;name&gt;"))
          assert_true(!trail.contains("<name>"))
          if kind == "blob" {
            assert_true(trail.contains("href=\"\{base}/src/\{encoded}\""))
            assert_true(trail.contains(">main.mbt</span></h2>"))
          } else {
            assert_true(
              html.contains(
                "href=\"\{base}/src\" aria-label=\"Parent directory\"",
              ),
            )
          }
        }
        // Follow the targets rather than only checking their spelling.
        for href in ["\{base}/src", "\{base}/src/\{encoded}"] {
          let (response, _) = @http_test.http_get_path(port, href)
          assert_eq(response.code, 200, msg=href)
        }
        let (_, parent) = @http_test.http_get_path(port, "\{base}/src")
        assert_true(
          parent.contains("href=\"\{base}\" aria-label=\"Parent directory\""),
        )
        for href in [base, "/alice/demo?rev=\{rev}"] {
          let (response, root_page) = @http_test.http_get_path(port, href)
          assert_eq(response.code, 200, msg=href)
          assert_false(root_page.contains("aria-label=\"Parent directory\""))
          assert_false(root_page.contains("aria-label=\"File path\""))
          assert_true(root_page.contains("class=\"commit-summary\""))
          assert_true(root_page.contains("class=\"table-frame file-table\""))
        }
      }
    })
  })
}

///|
async test "large blob previews offer an exact download and disambiguate README fallback" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let base = @gitops.commit_at_ref(git_dir, "master").unwrap()
    let readme = "x".repeat(262145)
    let lines = "x\n".repeat(2000)
    let hash = async fn(content) {
      @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=content,
      )
      .trim()
      .to_owned()
    }
    let hash_readme = hash(readme)
    let hash_lines = hash(lines)
    let hash_binary = hash("binary\u{0000}fixture")
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{hash_readme}\tREADME.md\n100644 blob \{hash_lines}\tmany-lines.txt\n100644 blob \{hash_binary}\tbinary.dat\n",
      )
      .trim()
      .to_owned()
    let head = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", base, "-m", "Large preview fixture",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.run_git(git_dir, ["update-ref", "refs/heads/master", head]))
    ignore(
      @gitops.run_git(git_dir, [
        "update-ref", "refs/tags/master/README.md", base,
      ]),
    )
    @async.with_task_group(group => {
      let app = @moonback.App(
        read_only_browser,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      let port = server.local_addr().port.to_int()
      let (response, home) = @http_test.http_get_path(port, "/alice/demo")
      assert_eq(response.code, 200)
      let prefix = "/alice/demo/blob/\{head}"
      assert_true(home.contains("href=\"\{prefix}/README.md\">Open README</a>"))
      for
        (filename, expected) in [
          ("README.md", readme),
          ("many-lines.txt", lines),
          ("binary.dat", "binary\u{0000}fixture"),
        ] {
        let path = "\{prefix}/\{filename}"
        let (response, page) = @http_test.http_get_path(port, path)
        assert_eq(response.code, 200)
        assert_true(page.contains("256 KiB and 2,000 lines"))
        assert_true(page.contains("href=\"\{path}?download=1\""))
        assert_false(page.contains("data-file-source"))
        assert_false(page.contains("data-copy-file"))
        let client = @http.ClientConnection("http://127.0.0.1:\{port}")
        defer client.close()
        let response = client..request(Get, path + "?download=1").end_request()
        assert_eq(response.code, 200)
        assert_eq(
          response.headers.get("content-type"),
          Some("application/octet-stream"),
        )
        assert_eq(
          response.headers.get("cache-control"),
          Some("private, no-store"),
        )
        assert_true(
          response.headers
          .get("content-disposition")
          .unwrap()
          .has_prefix("attachment;"),
        )
        assert_eq(client.read_all(), @utf8.encode(expected))
      }
    })
  })
}

///|
async test "generated code links disambiguate a ref from a directory and show gitlinks" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let base = @gitops.commit_at_ref(git_dir, "master").unwrap()
    let blob = @gitops.run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let child = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{blob}\tleaf.txt\n",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{child}\tsrc\n160000 commit \{base}\tvendor\n100644 blob \{blob}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let head = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", base, "-m", "Add submodule and directory",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.run_git(git_dir, ["update-ref", "refs/heads/master", head]))
    let hash_prefixed_branch = base + "/topic"
    ignore(
      @gitops.run_git(git_dir, [
        "update-ref",
        "refs/heads/" + hash_prefixed_branch,
        head,
      ]),
    )
    ignore(
      @gitops.run_git(git_dir, ["update-ref", "refs/tags/master/src", base]),
    )
    @async.with_task_group(group => {
      let app = @moonback.App(
        read_only_browser,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      let port = server.local_addr().port.to_int()
      let (response, home) = @http_test.http_get_path(port, "/alice/demo")
      assert_eq(response.code, 200)
      assert_true(home.contains("href=\"/alice/demo/tree/\{head}/src\""))
      let files_url = "/alice/demo/-/browse/\{head}/files?repo_id=1"
      assert_true(home.contains(files_url))
      assert_false(
        home.contains("href=\"/alice/demo/blob/\{head}/src/leaf.txt\""),
      )
      let (response, files) = @http_test.http_get_path(port, files_url)
      assert_eq(response.code, 200)
      assert_true(files.contains("/alice/demo/blob/\{head}/src/leaf.txt"))
      assert_false(files.contains("vendor"))
      let (response, branch_page) = @http_test.http_get_path(
        port,
        "/alice/demo?rev=" + hash_prefixed_branch,
      )
      assert_eq(response.code, 200)
      assert_true(branch_page.contains("href=\"/alice/demo/tree/\{head}/src\""))
      assert_true(branch_page.contains(files_url))
      assert_true(home.contains("Submodule <code>\{base}</code>"))
      assert_false(home.contains("/vendor\""))
      let (response, directory) = @http_test.http_get_path(
        port,
        "/alice/demo/tree/\{head}/src",
      )
      assert_eq(response.code, 200)
      assert_true(
        directory.contains("href=\"/alice/demo/blob/\{head}/src/leaf.txt\""),
      )
      let (response, blob_page) = @http_test.http_get_path(
        port,
        "/alice/demo/blob/\{head}/src/leaf.txt",
      )
      assert_eq(response.code, 200)
      assert_true(blob_page.contains("href=\"/alice/demo/tree/\{head}/src\""))
      // Existing slash-form ref URLs still resolve to their original revision.
      let (response, tag_page) = @http_test.http_get_path(
        port, "/alice/demo/tree/master/src",
      )
      assert_eq(response.code, 200)
      assert_false(tag_page.contains("leaf.txt"))
      let (response, _) = @http_test.http_get_path(
        port,
        "/alice/demo/blob/\{head}/vendor",
      )
      assert_eq(response.code, 404)
    })
  })
}

///|
async test "branch switching preserves existing directories explains root fallbacks and pluralizes file counts" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let master = @gitops.run_git(git_dir, ["rev-parse", "master"])
      .trim()
      .to_owned()
    let blob = @gitops.run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let special_dir = "文档 %23 #?&<name>"
    let mut nested = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{blob}\tmain.mbt\n",
      )
      .trim()
      .to_owned()
    for name in [special_dir, "src"] {
      nested = @gitops.merge_git(
          git_dir,
          ["mktree", "-z"],
          input="040000 tree \{nested}\t\{name}\u{0}",
        )
        .trim()
        .to_owned()
    }
    let feature_commit = @gitops.merge_git(git_dir, [
        "commit-tree", nested, "-p", master, "-m", "Nested directory branch",
      ])
      .trim()
      .to_owned()
    let root_only_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{blob}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let no_src_commit = @gitops.merge_git(git_dir, [
        "commit-tree", root_only_tree, "-p", master, "-m", "Root only branch",
      ])
      .trim()
      .to_owned()
    for
      (reference, sha) in [
        ("refs/heads/feature/breadcrumbs", feature_commit),
        ("refs/heads/no-src", no_src_commit),
        ("refs/heads/feature/context", feature_commit),
        ("refs/tags/feature/context", master),
      ] {
      ignore(@gitops.run_git(git_dir, ["update-ref", reference, sha]))
    }
    @async.with_task_group(group => {
      let app = @moonback.App(
        read_only_browser,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      let port = server.local_addr().port.to_int()
      let (response, src_page) = @http_test.http_get_path(
        port, "/alice/demo/tree/master/src",
      )
      assert_eq(response.code, 200)
      assert_true(
        src_page.contains(
          "href=\"/alice/demo?rev=feature/breadcrumbs&amp;path=src\"",
        ),
      )
      let client = @http.ClientConnection("http://127.0.0.1:\{port}")
      defer client.close()
      let switched = client
        ..request(Get, "/alice/demo?rev=feature/breadcrumbs&path=src")
        .end_request()
      ignore(client.read_all())
      assert_eq(switched.code, 303)
      assert_eq(
        switched.headers.get("location"),
        Some("/alice/demo/tree/feature/breadcrumbs/src"),
      )
      let (target_res, target_html) = @http_test.http_get_path(
        port, "/alice/demo/tree/feature/breadcrumbs/src",
      )
      assert_eq(target_res.code, 200)
      assert_true(target_html.contains("Branch: feature/breadcrumbs"))
      assert_true(target_html.contains("aria-label=\"File path\""))
      assert_true(target_html.contains("&lt;name&gt;"))

      // Disambiguated branch vs tag with same name preserves directory.
      let branch_ctx = client
        ..request(Get, "/alice/demo?rev=refs/heads/feature/context&path=src")
        .end_request()
      ignore(client.read_all())
      assert_eq(branch_ctx.code, 303)
      assert_eq(
        branch_ctx.headers.get("location"),
        Some("/alice/demo/tree/refs/heads/feature/context/src"),
      )

      // Missing directory falls back to repository root with an explanation.
      let (fallback_res, fallback_html) = @http_test.http_get_path(
        port, "/alice/demo?rev=no-src&path=src",
      )
      assert_eq(fallback_res.code, 200)
      assert_false(fallback_html.contains("aria-label=\"File path\""))
      assert_true(fallback_html.contains("README.md"))
      assert_true(
        fallback_html.contains(
          "Showing repository root because directory <code>src</code> does not exist on <code>no-src</code>.",
        ),
      )

      // Escaped special-character directory fallback.
      let encoded_special = @web_context.url_escape_path("src/\{special_dir}")
      let (special_res, special_html) = @http_test.http_get_path(
        port,
        "/alice/demo?rev=master&path=\{encoded_special}",
      )
      assert_eq(special_res.code, 200)
      assert_true(
        special_html.contains("Showing repository root because directory"),
      )
      assert_true(special_html.contains("&lt;name&gt;"))
      assert_false(special_html.contains("<name>"))

      // Invalid path query parameter is rejected.
      let (bad_res, _) = @http_test.http_get_path(
        port, "/alice/demo?rev=master&path=..",
      )
      assert_eq(bad_res.code, 400)

      // Go to file server fallback uses singular noun for count of 1.
      for
        (query, expected) in [
          ("missing", "0 matching files"),
          ("README", "1 matching file"),
          ("", "2 matching files"),
        ] {
        let (search_res, search_html) = @http_test.http_get_path(
          port,
          "/alice/demo/-/browse/\{master}/files?repo_id=1&view=page&q=\{query}",
        )
        assert_eq(search_res.code, 200)
        assert_true(search_html.contains("<p>\{expected}</p>"), msg=query)
      }
    })
  })
}
