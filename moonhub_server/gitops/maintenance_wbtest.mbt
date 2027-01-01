///|
async test "browse index maintenance writes commit-graph, packs loose refs, and caches >256 loose refs" {
  @test_support.with_git_test_repo((_, dir) => {
    let head = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    // Create 300 loose refs (> old 256 cap, <= new 4096 cap)
    let updates = StringBuilder()
    for i in 0..<300 {
      updates.write_string("create refs/tags/loose-\{i} \{head}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=updates.to_string()))

    // Fingerprint caching must still work with 300 loose refs.
    assert_true(browse_refs_fingerprint(dir) is Some(_))
    assert_false(has_commit_graph(dir))
    assert_true(loose_refs_exceed(dir, 128))
    assert_true(needs_browse_maintenance(dir, pack_refs_threshold=128))

    maintain_browse_indexes(dir, pack_refs_threshold=128)
    assert_true(has_commit_graph(dir))
    assert_false(loose_refs_exceed(dir, 128))
    assert_false(needs_browse_maintenance(dir, pack_refs_threshold=128))
  })
}

///|
async test "browse maintenance packs internal refs/moonhub buildup and repacks loose objects without pruning" {
  @test_support.with_git_test_repo((_, dir) => {
    let head = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    // Populate internal refs/moonhub/* while keeping refs/heads at a single branch.
    let updates = StringBuilder()
    for i in 0..<140 {
      updates.write_string("create refs/moonhub/archive/test-\{i} \{head}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=updates.to_string()))
    assert_true(loose_refs_exceed(dir, 128))
    assert_true(needs_browse_maintenance(dir, pack_refs_threshold=128))

    // Also create >64 loose blobs (including an unreferenced blob to verify repack never prunes).
    let mut unreferenced = ""
    for i in 0..<80 {
      let blob = merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input="loose-object-payload-\{i}\n",
        )
        .trim()
        .to_owned()
      if i == 0 {
        unreferenced = blob
      }
    }
    assert_true(loose_objects_exceed(dir, 64))

    // Unlocked object maintenance packs loose objects without removing loose
    // fanout directories, avoiding rmdir races with concurrent receive-pack.
    assert_true(maintain_repository_objects(dir, loose_objects_threshold=64))
    assert_true(loose_objects_exceed(dir, 64))

    // Exclusive-locked prune-packed removes the redundant loose copies while
    // keeping unreferenced blobs accessible in the packfile.
    assert_true(prune_packed_objects(dir))
    assert_false(loose_objects_exceed(dir, 64))

    maintain_browse_indexes(
      dir,
      pack_refs_threshold=128,
      loose_objects_threshold=64,
    )
    assert_false(loose_refs_exceed(dir, 128))
    assert_false(loose_objects_exceed(dir, 64))
    assert_false(
      needs_browse_maintenance(
        dir,
        pack_refs_threshold=128,
        loose_objects_threshold=64,
      ),
    )
    assert_eq(
      run_git(dir, ["cat-file", "-t", unreferenced]).trim().to_owned(),
      "blob",
    )
  })
}

///|
async test "browse maintenance packs refs/heads once loose branch count exceeds browse threshold" {
  @test_support.with_git_test_repo((_, dir) => {
    maintain_browse_indexes(dir, pack_refs_threshold=128)
    assert_false(needs_browse_maintenance(dir, pack_refs_threshold=128))
    let head = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    let updates = StringBuilder()
    for i in 0..<40 {
      updates.write_string("create refs/heads/topic-\{i} \{head}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=updates.to_string()))
    // Below 128 total loose refs, yet above the 32-branch browse threshold.
    assert_false(loose_refs_exceed(dir, 128))
    assert_true(needs_browse_maintenance(dir, pack_refs_threshold=128))
    maintain_browse_indexes(dir, pack_refs_threshold=128)
    assert_false(needs_browse_maintenance(dir, pack_refs_threshold=128))
  })
}

///|
async test "TreeHistory::search_files streams matches past the 5,000-entry prefix cap" {
  @test_support.with_git_test_repo((_, dir) => {
    let original = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    let blob = run_git(dir, ["rev-parse", "master:README.md"]).trim().to_owned()
    let input = StringBuilder()
    for i in 0..<5999 {
      input.write_string("100644 blob \{blob}\ta-file-\{i}.mbt\u{0}")
    }
    input.write_string("100644 blob \{blob}\tz-target-5999.mbt\u{0}")
    let tree = merge_git(dir, ["mktree", "-z"], input=input.to_string())
      .trim()
      .to_owned()
    let head = merge_git(dir, [
        "commit-tree", tree, "-p", original, "-m", "6000 files",
      ])
      .trim()
      .to_owned()
    let browser = TreeHistory::new()
    let repo_id = @domain.RepositoryId::new(1L)
    let summary = browser.summary(repo_id, dir, head)

    let (prefix, prefix_truncated) = browser.files(repo_id, dir, summary.tree)
    assert_eq(prefix.length(), 5000)
    assert_true(prefix_truncated)
    assert_false(prefix.contains("z-target-5999.mbt"))

    let (found, search_truncated) = browser.search_files(
      repo_id,
      dir,
      summary.tree,
      "Z-TARGET-5999",
    )
    assert_eq(found, ["z-target-5999.mbt"])
    assert_false(search_truncated)

    let (empty_q, empty_truncated) = browser.search_files(
      repo_id,
      dir,
      summary.tree,
      "",
    )
    assert_eq(empty_q.length(), 5000)
    assert_true(empty_truncated)
  })
}
