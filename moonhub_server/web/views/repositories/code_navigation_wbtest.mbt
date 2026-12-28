///|
async test "code navigation bounds paths and distinguishes a branch from its same-named tag" {
  @test_support.with_git_test_repo((_, dir) => {
    let original = @gitops.run_git(dir, ["rev-parse", "master"])
      .trim()
      .to_owned()
    let blob = @gitops.run_git(dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let input = StringBuilder()
    for i in 0..<40000 {
      input.write_string("100644 blob \{blob}\tfile-\{i}.md\u{0}")
    }
    let tree = @gitops.merge_git(dir, ["mktree", "-z"], input=input.to_string())
      .trim()
      .to_owned()
    let head = @gitops.merge_git(dir, [
        "commit-tree", tree, "-p", original, "-m", "Many files",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/heads/feature/files", head]),
    )
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/tags/feature/files", original]),
    )
    // Reference enumeration must not drop tags after a large set of branches:
    // otherwise a same-named tag could shadow a supposedly selected branch.
    let references = StringBuilder()
    for i in 0..<5001 {
      references.write_string("create refs/heads/bounded/\{i} \{original}\n")
    }
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input=references.to_string(),
      ),
    )
    let browser = @gitops.TreeHistory::new()
    let navigation = browser.revision(dir, Some(head))
    let summary = browser.summary(@domain.RepositoryId::new(1L), dir, head)
    let (paths, truncated) = browser.files(
      @domain.RepositoryId::new(1L),
      dir,
      summary.tree,
    )
    assert_eq(paths.length(), 5000)
    assert_true(truncated)
    for
      (rev, label, tip) in [
        ("refs/heads/feature/files", "Branch: feature/files", head),
        ("refs/tags/feature/files", "Tag: feature/files", original),
      ] {
      assert_true(navigation.refs.contains((rev, label)))
      assert_true(browser.revision(dir, Some(rev)).sha == Some(tip))
    }
    let small = browser.summary(@domain.RepositoryId::new(1L), dir, original)
    let (paths, truncated) = browser.files(
      @domain.RepositoryId::new(1L),
      dir,
      small.tree,
    )
    assert_false(truncated)
    assert_true(paths.contains("README.md"))
  })
}
