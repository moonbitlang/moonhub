///|
async test "commit detail pins raw parents, branch names and complete UTF-8 message prefixes" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    let root = history.commit_detail(dir, "master")
    assert_eq(root.parents, [])
    assert_eq(
      root.base_sha,
      merge_git(dir, ["hash-object", "-t", "tree", "--stdin"]).trim().to_owned(),
    )
    assert_true(root.branches.contains("master"))
    assert_false(root.message_truncated)
    let tree = run_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    // Shift the message by one byte so the 2 MiB cap splits a four-byte scalar.
    let message = "x" + "🌙".repeat(530000)
    let head = merge_git(
        dir,
        ["commit-tree", tree, "-p", root.sha],
        input=message,
      )
      .trim()
      .to_owned()
    ignore(run_git(dir, ["replace", head, root.sha]))
    let refs = StringBuilder()
    for i in 100..<201 {
      refs.write_string("create refs/heads/label-\{i} \{head}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=refs.to_string()))
    let detail = history.commit_detail(dir, head)
    assert_eq(detail.sha, head)
    assert_eq(detail.parents, [root.sha])
    assert_eq(detail.base_sha, root.sha)
    assert_eq(detail.author, "Moonhub")
    assert_true(detail.message_truncated)
    assert_true(detail.message.length() > 1000000)
    assert_true(message.has_prefix(detail.message))
    assert_true(detail.message.has_suffix("🌙"))
    assert_true(detail.branches_truncated)
    assert_eq(detail.branches.length(), 100)
    assert_eq(detail.branches[99], "label-199")
  })
}

///|
async test "excess branch output leaves commit metadata usable" {
  @test_support.with_git_test_repo((_, dir) => {
    let head = branch_sha(dir, "master")
    let refs = StringBuilder()
    let prefix = ("a".repeat(180) + "/").repeat(4)
    for i in 0..<101 {
      refs.write_string("create refs/heads/\{prefix}\{i} \{head}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=refs.to_string()))
    let detail = TreeHistory::new().commit_detail(dir, head)
    assert_eq(detail.sha, head)
    assert_true(detail.branches.is_empty())
    assert_false(detail.branches_truncated)
  })
}
