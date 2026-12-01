///|
async test "tree history uses literal paths in the pinned commit" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let original = commit_at_ref(git_dir, "HEAD").unwrap()
    let old_blob = run_git(git_dir, ["rev-parse", "HEAD:README.md"])
      .trim()
      .to_owned()
    let new_blob = merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="New contents\n",
      )
      .trim()
      .to_owned()
    let make_tree = async fn(child_blob, other_blob) {
      let child = merge_git(
          git_dir,
          ["mktree", "-z"],
          input="100644 blob \{child_blob}\tchild *.txt\u{0}",
        )
        .trim()
        .to_owned()
      merge_git(
        git_dir,
        ["mktree", "-z"],
        input="040000 tree \{child}\tdir *\u{0}100644 blob \{old_blob}\t说明 [1].txt\u{0}100644 blob \{other_blob}\t说明 1.txt\u{0}100644 blob \{old_blob}\t:(glob)*\u{0}",
      )
      .trim()
      .to_owned()
    }
    let make_commit = async fn(tree, parent, subject) {
      merge_git(git_dir, ["commit-tree", tree, "-p", parent, "-m", subject])
      .trim()
      .to_owned()
    }
    let base = make_commit(make_tree(old_blob, old_blob), original, "Add files")
    let nested = make_commit(
      make_tree(new_blob, old_blob),
      base,
      "Update child \u{1f} details",
    )
    let head = make_commit(make_tree(new_blob, new_blob), nested, "")
    ignore(run_git(git_dir, ["update-ref", "refs/heads/master", head]))
    let pinned = commit_at_ref(git_dir, "master").unwrap()
    let entries = list_tree(git_dir, pinned, "")
    // Move the branch after the tree is loaded.
    ignore(run_git(git_dir, ["update-ref", "refs/heads/master", base]))
    let history = TreeHistory::new()
    let commits = history.latest(git_dir, pinned, "", entries)
    assert_eq(entries.map(entry => entry.name), [
      "dir *", ":(glob)*", "说明 1.txt", "说明 [1].txt",
    ])
    assert_eq(commits.map(commit => commit.unwrap().hash), [
      nested, base, head, base,
    ])
    assert_eq(commits[0].unwrap().subject, "Update child \u{1f} details")
    assert_eq(commits[2].unwrap().subject, "")
    let children = list_tree(git_dir, pinned, "dir *")
    assert_eq(children[0].name, "child *.txt")
    let child_history = history.latest(git_dir, pinned, "dir *", children)
    assert_eq(child_history[0].unwrap().hash, nested)
    let current = commit_at_ref(git_dir, "master").unwrap()
    let current_history = history.latest(git_dir, current, "", entries)
    assert_eq(current_history.map(commit => commit.unwrap().hash), [
      base, base, base, base,
    ])
    let merged_tree = make_tree(old_blob, new_blob)
    let side = make_commit(merged_tree, base, "Update another file on a branch")
    let merge = merge_git(git_dir, [
        "commit-tree", merged_tree, "-p", nested, "-p", side, "-m", "Merge side",
      ])
      .trim()
      .to_owned()
    let merged_history = history.latest(git_dir, merge, "", entries)
    assert_eq(merged_history.map(commit => commit.unwrap().hash), [
      base, base, side, base,
    ])
  })
}

///|
async test "tree history times out while waiting for application slots" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let sha = commit_at_ref(git_dir, "HEAD").unwrap()
    let entries = list_tree(git_dir, sha, "")
    let history = TreeHistory::new()
    for _ in 0..<4 {
      assert_true(history.slots.try_acquire())
    }
    assert_false(history.slots.try_acquire())
    let missing = @async.with_timeout(3000, () => {
      history.latest(git_dir, sha, "", entries)
    })
    assert_eq(missing.length(), entries.length())
    assert_true(missing.all(commit => commit is None))
    for _ in 0..<4 {
      history.slots.release()
    }
    let commits = history.latest(git_dir, sha, "", entries)
    assert_eq(commits.map(commit => commit.unwrap().hash), [sha, sha])
    for _ in 0..<4 {
      assert_true(history.slots.try_acquire())
    }
    assert_eq(
      history
      .latest(git_dir, sha, "", entries)
      .map(commit => commit.unwrap().hash),
      [sha, sha],
    )
    for _ in 0..<4 {
      history.slots.release()
    }
    let date = commits[0].unwrap().date
    assert_true(
      date == "2024-01-02T12:00:00Z" || date == "2024-01-02T12:00:00+00:00",
    )
  })
}

///|
async test "tree history batches a wide directory across recent commits" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let blob = run_git(git_dir, ["rev-parse", "HEAD:README.md"])
      .trim()
      .to_owned()
    let files = StringBuilder()
    for index in 0..<3000 {
      files.write_string(
        "100644 blob " + blob + "\tfile-" + index.to_string() + "\n",
      )
    }
    let tree = merge_git(git_dir, ["mktree"], input=files.to_string())
      .trim()
      .to_owned()
    let introduced = merge_git(git_dir, [
        "commit-tree", tree, "-p", "HEAD", "-m", "Wide directory",
      ])
      .trim()
      .to_owned()
    let sha = merge_git(git_dir, [
        "commit-tree", tree, "-p", introduced, "-m", "Checkpoint",
      ])
      .trim()
      .to_owned()
    let entries = list_tree(git_dir, sha, "")
    let history = TreeHistory::new()
    let commits = history.latest(git_dir, sha, "", entries)
    assert_eq(commits.length(), 3000)
    assert_true(
      commits.all(item => item is Some(commit) && commit.hash == introduced),
    )
  })
}
