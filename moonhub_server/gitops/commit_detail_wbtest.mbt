///|
async test "commit detail pins raw parents, branch names and complete UTF-8 message prefixes" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    let root = history.commit_detail(
      @domain.RepositoryId::new(1L),
      dir,
      "master",
    )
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
    let detail = TreeHistory::new().commit_detail(
      @domain.RepositoryId::new(1L),
      dir,
      head,
    )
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
    let detail = TreeHistory::new().commit_detail(
      @domain.RepositoryId::new(1L),
      dir,
      head,
    )
    assert_eq(detail.sha, head)
    assert_true(detail.branches.is_empty())
    assert_false(detail.branches_truncated)
  })
}

///|
async test "concurrent branch lookups share one snapshot until expiry and never resolve commits from it" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    let base = branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir, "feature", base, "updated\n",
    )
    let key = BranchTips(@domain.RepositoryId::new(1L))
    for _ in 0..<4 {
      history.slots.acquire()
    }
    @async.with_task_group(group => {
      let first = group.spawn(() => {
        history.branch_labels(@domain.RepositoryId::new(1L), dir, base)
      })
      @async.with_timeout(1000, () => {
        while history.inflight.get(key) is None {
          @async.sleep(0)
        }
      })
      // Only the first loader can succeed. The other SHA must join that flight.
      let second = group.spawn(() => {
        history.branch_labels(@domain.RepositoryId::new(1L), "missing", head)
      })
      @async.with_timeout(1000, () => {
        while history.inflight[key].0.waiters < 2 {
          @async.sleep(0)
        }
      })
      for _ in 0..<4 {
        history.slots.release()
      }
      assert_eq(first.wait(), ["master"])
      let names = second.wait()
      assert_eq(names, ["feature"])
      names.clear()
    })
    guard history.cached(key) is Some(Tips(snapshot)) else {
      fail("missing snapshot")
    }
    for i in 100..<200 {
      let sha = "0".repeat(37) + i.to_string()
      assert_eq(
        history.branch_labels(@domain.RepositoryId::new(1L), "missing", sha),
        [],
      )
    }
    ignore(run_git(dir, ["update-ref", "refs/heads/master", head]))
    ignore(run_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    ignore(run_git(dir, ["update-ref", "refs/heads/new", base]))
    let moved = history.commit_detail(
      @domain.RepositoryId::new(1L),
      dir,
      "master",
    )
    assert_eq(moved.sha, head)
    assert_eq(moved.branches, ["feature"])
    assert_eq(history.branch_labels(@domain.RepositoryId::new(2L), dir, base), [
      "new",
    ])
    assert_true(
      history.cached(key) is Some(Tips(current)) &&
      current.expires_at == snapshot.expires_at,
    )
    let before = history.cache_bytes
    history.remember(key, Tips({ ..snapshot, expires_at: @async.now(), }))
    assert_true(history.cached(key) is None)
    assert_eq(
      history.cache_bytes,
      before - snapshot.bytes - key.retained_bytes(),
    )
    assert_eq(history.branch_labels(@domain.RepositoryId::new(1L), dir, head), [
      "master",
    ])
    assert_eq(history.branch_labels(@domain.RepositoryId::new(1L), dir, base), [
      "new",
    ])
  })
}

///|
async test "invalid UTF-8 affects only its tip and oversized snapshots fall back to live labels" {
  let history = TreeHistory::new()
  let sha = "a".repeat(40)
  let other = "b".repeat(40)
  let raw = @utf8.encode("\{sha}\u{0}a\n\{other}\u{0}valid\n\{sha}\u{0}").to_array()
  raw.append(b"bad-\xff\n".to_array())
  let snapshot = parse_branch_tips(Bytes::from_array(raw), @async.now() + 5000L)
  history.remember(BranchTips(@domain.RepositoryId::new(1L)), Tips(snapshot))
  assert_eq(
    history.branch_labels(@domain.RepositoryId::new(1L), "missing", sha),
    [],
  )
  assert_eq(
    history.branch_labels(@domain.RepositoryId::new(1L), "missing", other),
    ["valid"],
  )
  let many = StringBuilder()
  for i in 10000..<35000 {
    many.write_string("\{sha[:35]}\{i}\u{0}ref-\{i}\n")
  }
  let large = @utf8.encode(many.to_string())
  assert_true(large.length() < 2097152)
  assert_true(parse_branch_tips(large, 0L).by_sha is None)
  @test_support.with_git_test_repo((_, dir) => {
    let head = branch_sha(dir, "master")
    let over = parse_branch_tips(Bytes::make(2097153, 0), @async.now() + 5000L)
    assert_true(over.by_sha is None)
    history.remember(BranchTips(@domain.RepositoryId::new(2L)), Tips(over))
    assert_eq(history.branch_labels(@domain.RepositoryId::new(2L), dir, head), [
      "master",
    ])
    ignore(run_git(dir, ["update-ref", "refs/heads/new", head]))
    assert_eq(history.branch_labels(@domain.RepositoryId::new(2L), dir, head), [
      "master", "new",
    ])
  })
}

///|
async test "Git signature comparisons retain names only and frame subjects with NUL" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    let id = @domain.RepositoryId::new(1L)
    let original = branch_sha(dir, "master")
    let tree = merge_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let author : GitIdentity = { name: "Same", email: "one@example.invalid", }
    let subject = "A\u{1f}B"
    let head = create_commit(
      dir,
      tree~,
      parents=[original],
      message=subject + "\n",
      author~,
      committer={ name: "Same", email: "two@example.invalid", },
      failure_message="fixture failed",
    )
    let commits = list_commits(dir, head)
    assert_eq(commits[0].subject, subject)
    assert_eq(commits[0].author, "Same")
    assert_eq(commits[0].committer, Some("Same"))
    assert_eq(commits[0].date.length(), 10)
    assert_eq(commits[1].hash, original)
    assert_true(commits[1].committer is None)
    let detail = history.commit_detail(id, dir, head)
    assert_eq(detail.author, "Same")
    assert_eq(detail.committer, Some("Same"))
    assert_eq(detail.message, subject + "\n")
    assert_eq(history.summary(id, dir, head).commit.committer, Some("Same"))
    assert_true(history.commit_detail(id, dir, original).committer is None)
    ignore(merge_git(dir, ["update-ref", "refs/heads/feature", head]))
    let revision = compare_branches(dir, "feature", "master")
    assert_eq(revision_commits(dir, revision, 1L)[0].committer, Some("Same"))
  })
}

///|
async test "commit detail distinguishes the final NUL at the read limit from one byte over" {
  @test_support.with_git_test_repo((_, dir) => {
    let tree = merge_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let history = TreeHistory::new()
    // A root commit has seven separators plus one final NUL.
    // Pin a nonzero offset so %aI uses 25 bytes even on UTC hosts.
    let overhead = tree.length() +
      8 +
      25 +
      2 * ("Moonhub".length() + "merge@moonhub.invalid".length())
    for extra in [0, 1] {
      let message = "x".repeat(2097152 - overhead + extra)
      let head = create_commit(
        dir,
        tree~,
        parents=[],
        message~,
        author=system_git_identity,
        author_date="@1760000000 +0800",
        committer=system_git_identity,
        failure_message="Could not create boundary test commit.",
      )
      let detail = history.commit_detail(
        @domain.RepositoryId::new(1L),
        dir,
        head,
      )
      assert_eq(detail.message.length(), message.length())
      assert_eq(detail.message_truncated, extra == 1)
    }
  })
}

///|
async test "commit_detail and commit_comparison serve warm SHA hits without front_slots" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    let repo_id = @domain.RepositoryId::new(1L)
    let base = branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir, "feature", base, "cached commit\n",
    )
    let warm_detail = history.commit_detail(repo_id, dir, head)
    assert_eq(warm_detail.sha, head)
    assert_eq(warm_detail.base_sha, base)
    for _ in 0..<4 {
      assert_true(history.front_slots.try_acquire())
    }
    defer (for _ in 0..<4 {
      history.front_slots.release()
    })
    // Warm commit_detail and commit_comparison must not acquire front_slots.
    let cached_detail = history.commit_detail(repo_id, dir, head)
    assert_eq(cached_detail.sha, head)
    assert_eq(cached_detail.message, warm_detail.message)
    assert_eq(history.commit_comparison(repo_id, dir, head), (base, head))
  })
}
