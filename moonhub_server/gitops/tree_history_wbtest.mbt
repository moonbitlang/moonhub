///|
fn found_path_commit(history : PathHistory) -> PathCommit {
  guard history is Found(commit) else { abort("expected path commit") }
  commit
}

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
    let commits = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      pinned,
      "",
      entries,
    )
    assert_eq(entries.map(entry => entry.name), [
      "dir *", ":(glob)*", "说明 1.txt", "说明 [1].txt",
    ])
    assert_eq(commits.map(commit => found_path_commit(commit).hash), [
      nested, base, head, base,
    ])
    assert_eq(
      found_path_commit(commits[0]).subject,
      "Update child \u{1f} details",
    )
    assert_eq(found_path_commit(commits[2]).subject, "")
    let children = list_tree(git_dir, pinned, "dir *")
    assert_eq(children[0].name, "child *.txt")
    let child_history = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      pinned,
      "dir *",
      children,
    )
    assert_eq(found_path_commit(child_history[0]).hash, nested)
    let current = commit_at_ref(git_dir, "master").unwrap()
    let current_history = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      current,
      "",
      entries,
    )
    assert_eq(current_history.map(commit => found_path_commit(commit).hash), [
      base, base, base, base,
    ])
    let merged_tree = make_tree(old_blob, new_blob)
    let side = make_commit(merged_tree, base, "Update another file on a branch")
    let merge = merge_git(git_dir, [
        "commit-tree", merged_tree, "-p", nested, "-p", side, "-m", "Merge side",
      ])
      .trim()
      .to_owned()
    let merged_history = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      merge,
      "",
      entries,
    )
    assert_eq(merged_history.map(commit => found_path_commit(commit).hash), [
      base, base, side, base,
    ])
    for i, entry in entries {
      let exact = latest_path_commit(git_dir, merge, entry.name).unwrap()
      assert_eq(found_path_commit(merged_history[i]).hash, exact.hash)
    }
    let child = make_commit(merged_tree, merge, "No path changes")
    let linear = linear_tree_history(git_dir, child, "")
    assert_eq(linear.length(), 1)
    assert_eq(linear[0].parent, merge)
    for i, entry in entries {
      assert_true(
        history.history_from_linear(
          @domain.RepositoryId::new(1L),
          entry.name,
          entry.name,
          linear,
        )
        is Found(commit) &&
        commit.hash == found_path_commit(merged_history[i]).hash,
      )
      assert_true(
        history.history_from_linear(
          @domain.RepositoryId::new(2L),
          entry.name,
          entry.name,
          linear,
        )
        is Pending,
      )
    }

    let odd_name = "line\nbreak \t" + base
    let odd_tree = merge_git(
        git_dir,
        ["mktree", "-z"],
        input="100644 blob \{old_blob}\t\{base}\u{0}100644 blob \{new_blob}\t\{odd_name}\u{0}",
      )
      .trim()
      .to_owned()
    let odd_head = make_commit(
      odd_tree, child, "Names that resemble diff headers",
    )
    let odd_entries = list_tree(git_dir, odd_head, "")
    let odd_history = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      odd_head,
      "",
      odd_entries,
    )
    for i, entry in odd_entries {
      assert_eq(
        found_path_commit(odd_history[i]).hash,
        latest_path_commit(git_dir, odd_head, entry.name).unwrap().hash,
      )
    }
    let absent = TreeEntry::{ ..odd_entries[0], name: "absent.txt", }
    assert_true(
      history.history(@domain.RepositoryId::new(1L), git_dir, odd_head, "", [
        absent,
      ])[0]
      is NoHistory,
    )
    assert_true(
      history.cached_history(
        @domain.RepositoryId::new(1L),
        odd_head,
        "absent.txt",
      )
      is NoHistory,
    )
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
    let missing = @async.with_timeout_opt(25, () => {
      history.history(@domain.RepositoryId::new(1L), git_dir, sha, "", entries)
    })
    assert_true(missing is None)
    for _ in 0..<4 {
      history.slots.release()
    }
    let commits = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      sha,
      "",
      entries,
    )
    assert_eq(commits.map(commit => found_path_commit(commit).hash), [sha, sha])
    for _ in 0..<4 {
      assert_true(history.slots.try_acquire())
    }
    assert_eq(
      history
      .history(@domain.RepositoryId::new(1L), git_dir, sha, "", entries)
      .map(commit => found_path_commit(commit).hash),
      [sha, sha],
    )
    for _ in 0..<4 {
      history.slots.release()
    }
    let date = found_path_commit(commits[0]).date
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
    let commits = history.history(
      @domain.RepositoryId::new(1L),
      git_dir,
      sha,
      "",
      entries,
    )
    assert_eq(commits.length(), 3000)
    assert_true(
      commits.all(item => item is Found(commit) && commit.hash == introduced),
    )
  })
}
