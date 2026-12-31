///|
async test "MR Changes selects a commit in context and preserves historical revision scope" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let bob_cookie = sessions.bob
    let git_dir = "\{root}/alice/demo.git"
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir,
      "feature",
      base,
      "one\n",
      preserve_files=true,
    )
    let second = @test_support.merge_test_commit(
      git_dir,
      "feature",
      first,
      "two\n",
      preserve_files=true,
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, alice, "Commit review", "", "feature", "master", false,
    )
    let (coords, _) = review_fixture(pool, scope)
    let url = "/alice/demo/merge-requests/1"
    let (status, html) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&\{coords}",
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(!html.contains("All changes in v1"))
    assert_true(html.contains("id=\"mr-commit\""))
    assert_true(html.contains("+two"))
    let (status, selected) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&\{coords}&commit=" + second,
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(selected.contains("-one\n+two"))
    assert_true(!selected.contains("Compared with parent"))
    assert_true(
      selected.contains("Commits <span class=\"pr-tab-count\">2</span>"),
    )
    assert_true(
      selected.contains("Files changed <span class=\"pr-tab-count\">1</span>"),
    )
    assert_true(selected.contains("Reviews apply to the full pull request."))
    assert_true(selected.contains("name=\"head_sha\" value=\""))
    assert_true(selected.contains("id=\"mr-commit\""))
    assert_true(!selected.contains("Pull request details"))
    let (_, commits) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=commits&\{coords}",
      alice_cookie,
    )
    assert_true(
      commits.contains(
        "?tab=changes&amp;\{@repo_test.escaped_coords(coords)}&amp;commit=" +
        second,
      ),
    )
    let tag = @gitops.merge_git(
        git_dir,
        ["mktag"],
        input="object \{second}\ntype commit\ntag review-tag\ntagger Fixture <fixture@example.invalid> 1704153600 +0000\n\nTag note\n",
      )
      .trim()
      .to_owned()
    let (status, _) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&\{coords}&commit=" + tag,
      alice_cookie,
    )
    assert_eq(status.code, 404)
    let third = @test_support.merge_test_commit(
      git_dir, "feature", second, "three\n",
    )
    reconcile_direct_branch_change(pool, root, mr.id)
    let (status, old) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&\{coords}&commit=" + second,
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(old.contains("Viewing a saved comparison"))
    assert_true(old.contains("-one\n+two"))
    for
      query in [
        "?tab=changes&\{coords}&commit=" + third,
        "?tab=changes&commit=" + base,
      ] {
      let (status, _) = @http_test.http_get_path_with_cookie(
        port,
        url + query,
        alice_cookie,
      )
      assert_eq(status.code, 404)
    }
    for
      query in [
        "?tab=changes&commit=HEAD",
        "?tab=changes&commit_page=100001",
        "?tab=commits&commit=" + second,
      ] {
      let (status, _) = @http_test.http_get_path_with_cookie(
        port,
        url + query,
        alice_cookie,
      )
      assert_eq(status.code, 400)
    }
    let (status, _) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&commit=" + second,
      bob_cookie,
    )
    assert_eq(status.code, 404)
    let tree = @gitops.merge_git(git_dir, ["rev-parse", "\{third}^{tree}"])
      .trim()
      .to_owned()
    let side = @test_support.merge_test_commit(git_dir, "side", base, "side\n")
    let merge = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", third, "-p", side, "-m", "Merge side",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/feature", merge]),
    )
    reconcile_direct_branch_change(pool, root, mr.id)
    let (status, html) = @http_test.http_get_path_with_cookie(
      port,
      url + "?tab=changes&commit=" + merge,
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(!html.contains("Merge commit compared with first parent"))
    assert_true(html.contains("No file changes in this comparison."))
  })
}

///|
async test "MR commit pages keep older selections and escape commit subjects" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let git_dir = "\{root}/alice/demo.git"
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let base = @gitops.branch_sha(git_dir, "master")
    let tree = @gitops.merge_git(git_dir, ["rev-parse", "\{base}^{tree}"])
      .trim()
      .to_owned()
    let mut head = base
    let mut oldest = ""
    for i = 0; i < 102; i = i + 1 {
      head = @gitops.merge_git(git_dir, [
          "commit-tree",
          tree,
          "-p",
          head,
          "-m",
          "<script>Commit \{i}</script>",
        ])
        .trim()
        .to_owned()
      if i == 0 {
        oldest = head
      }
    }
    ignore(@gitops.merge_git(git_dir, ["update-ref", "refs/heads/many", head]))
    ignore(
      @collaboration.create_merge_request(
        pool, scope, git_dir, alice, "Paged commits", "", "many", "master", false,
      ),
    )
    let (coords, _) = review_fixture(pool, scope)
    let url = "/alice/demo/merge-requests/1?\{coords}"
    let (status, html) = @http_test.http_get_path_with_cookie(
      port,
      url + "&tab=commits",
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(html.contains("Newer commits</a>"))
    assert_true(html.contains("commit=" + oldest))
    assert_true(html.contains("&lt;script&gt;Commit"))
    assert_true(!html.contains("<script>Commit"))
    let (status, html) = @http_test.http_get_path_with_cookie(
      port,
      url + "&tab=commits&commit_page=2",
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(html.contains("&amp;commit=" + head + "&amp;commit_page=2"))
    assert_true(html.contains("Older commits</a>"))
    assert_true(!html.contains("Newer commits</a>"))
    let (status, html) = @http_test.http_get_path_with_cookie(
      port,
      url + "&tab=changes&commit=" + oldest,
      alice_cookie,
    )
    assert_eq(status.code, 200)
    assert_true(html.contains("value=\"" + oldest + "\" selected"))
    assert_true(html.contains("commit_page=2&amp;commit=" + oldest))
    assert_true(html.contains("No file changes in this comparison."))
    assert_true(!html.contains("<script>Commit"))
  })
}

///|
async test "large commit subjects do not block all changes or selected small diffs" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let git_dir = "\{root}/alice/demo.git"
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir, "long", base, "small patch\n",
    )
    let tree = @gitops.merge_git(git_dir, ["rev-parse", "\{first}^{tree}"])
      .trim()
      .to_owned()
    let mut head = first
    let preview = "中".repeat(127) + "🌔"
    let subject = preview + "中".repeat(8000)
    for i in 0..<90 {
      head = @gitops.merge_git(
          git_dir,
          ["commit-tree", tree, "-p", head],
          input="\{subject} \{i}\n",
        )
        .trim()
        .to_owned()
    }
    ignore(@gitops.merge_git(git_dir, ["update-ref", "refs/heads/long", head]))
    ignore(
      @collaboration.create_merge_request(
        pool, scope, git_dir, alice, "Large metadata", "", "long", "master", false,
      ),
    )
    let (coords, _) = review_fixture(pool, scope)
    let url = "/alice/demo/merge-requests/1?\{coords}"
    for
      query in [
        "&tab=changes",
        "&tab=changes&commit=" + first,
        "&tab=changes&commit=" + head,
        "&tab=commits",
      ] {
      let (status, html) = @http_test.http_get_path_with_cookie(
        port,
        url + query,
        alice_cookie,
      )
      assert_eq(status.code, 200)
      assert_true(html.length() < 500000)
      assert_true(html.contains(preview + "…"))
      assert_false(html.contains(preview + "中"))
      assert_true(!html.contains("Git output is too large"))
      if query == "&tab=changes" || query == "&tab=changes&commit=" + first {
        assert_true(html.contains("+small patch"))
      }
      if query == "&tab=changes&commit=" + head {
        assert_true(html.contains("No file changes in this comparison."))
      }
    }
  })
}
