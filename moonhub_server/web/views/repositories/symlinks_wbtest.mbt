///|
async test "git mode 120000 symlinks resolve README targets, directory links, and guard cycles or escapes" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let target_readme = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="# Symlinked MoonBit README\n\nResolved content.\n",
      )
      .trim()
      .to_owned()
    let readme_link = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="README.mbt.md",
      )
      .trim()
      .to_owned()
    let dir_link = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="src",
      )
      .trim()
      .to_owned()
    let broken_link = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="missing.md",
      )
      .trim()
      .to_owned()
    let escape_link = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="../../etc/passwd",
      )
      .trim()
      .to_owned()
    let cycle_a = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="cycle-b",
      )
      .trim()
      .to_owned()
    let cycle_b = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="cycle-a",
      )
      .trim()
      .to_owned()
    let src_tree = @gitops.run_git(git_dir, ["rev-parse", "master:src"])
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{src_tree}\tsrc\n100644 blob \{target_readme}\tREADME.mbt.md\n120000 blob \{readme_link}\tREADME.md\n120000 blob \{dir_link}\tlib-link\n120000 blob \{broken_link}\tbroken-link\n120000 blob \{escape_link}\tescape-link\n120000 blob \{cycle_a}\tcycle-a\n120000 blob \{cycle_b}\tcycle-b\n",
      )
      .trim()
      .to_owned()
    let commit = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-m", "Add symlinks",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/master", commit]),
    )
    @page_test.with_test_app(
      @page_test.pages(browser_pages),
      (port, pool, _) => {
        ignore(@db_test.make_repository_public(pool))
        let (home_res, home) = @http_test.http_get_path(port, "/alice/demo")
        assert_eq(home_res.code, 200)
        // README.md -> README.mbt.md renders target Markdown content, not raw target text.
        assert_true(home.contains("Symlinked MoonBit README"))
        assert_true(home.contains("Resolved content."))
        assert_true(home.contains("/alice/demo/blob/master/README.mbt.md"))
        // Directory symlink links to /tree/... and shows symlink label.
        assert_true(home.contains("href=\"/alice/demo/tree/master/src\""))
        assert_true(home.contains("<span class=\"muted\">symlink</span>"))

        // Blob view on README.md symlink shows Symbolic link notice + target file link,
        // and does NOT render raw target path as a Markdown preview.
        let (blob_res, blob_html) = @http_test.http_get_path(
          port, "/alice/demo/blob/master/README.md",
        )
        assert_eq(blob_res.code, 200)
        assert_true(blob_html.contains("<strong>Symbolic link</strong>"))
        assert_true(blob_html.contains("Open target file (README.mbt.md)"))
        assert_false(blob_html.contains("data-file-preview"))

        // Directory symlink blob view links to /tree/master/src.
        let (dir_res, dir_html) = @http_test.http_get_path(
          port, "/alice/demo/blob/master/lib-link",
        )
        assert_eq(dir_res.code, 200)
        assert_true(dir_html.contains("Open target directory (src)"))
        assert_true(dir_html.contains("href=\"/alice/demo/tree/master/src\""))

        // Broken, escaping, and cyclic symlinks degrade safely without leaking host paths.
        for name in ["broken-link", "escape-link", "cycle-a"] {
          let (res, html) = @http_test.http_get_path(
            port,
            "/alice/demo/blob/master/" + name,
          )
          assert_eq(res.code, 200, msg=name)
          assert_true(html.contains("<strong>Symbolic link</strong>"), msg=name)
          assert_true(
            html.contains(
              "Target cannot be resolved within this repository revision.",
            ),
            msg=name,
          )
        }
      },
      repo_root=root,
    )
  })
}
