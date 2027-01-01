///|
async test "repository maintenance pass indexes ready repositories once and skips write-locked ones" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    assert_false(@gitops.has_commit_graph(git_dir))

    // Holding the repository write lock causes maintenance to skip non-blockingly.
    let lock = repository_write_lock(root, repo)
    assert_eq(run_repository_maintenance_pass(pool, root), 0)
    assert_false(@gitops.has_commit_graph(git_dir))
    lock.close()

    // Once unlocked, maintenance indexes the repository and becomes a no-op next pass.
    assert_eq(run_repository_maintenance_pass(pool, root), 1)
    assert_true(@gitops.has_commit_graph(git_dir))
    assert_eq(run_repository_maintenance_pass(pool, root), 0)
  })
}

///|
async test "maintenance releases write lock before object repack while keeping shared reader lock" {
  @test_support.with_repository_test_data((pool, root) => {
    let targets = @repo_db.ready_maintenance_targets(pool)
    guard targets.search_by(t => t.owner == "alice" && t.name == "demo")
      is Some(idx) else {
      fail("expected alice/demo maintenance target")
    }
    let target = targets[idx]
    let repo : @domain.RepoId = { owner: target.owner, name: target.name, }
    let (outcome, resolved_dir, reader_lock, _) = prepare_and_pack_refs(
      root,
      repo,
      Some(target.id),
      128,
      false,
    )
    defer (if reader_lock is Some(lock) { lock.close() })
    assert_true(outcome is Maintained)
    guard resolved_dir is Some(dir) else { fail("expected resolved git dir") }
    assert_true(reader_lock is Some(_))

    // Write lock must already be released so concurrent pushes never stall behind
    // slow repack or commit-graph work.
    guard try_repository_write_lock(root, repo) is Some(write_lock) else {
      fail("expected write lock to be available during object maintenance")
    }
    defer write_lock.close()

    // Shared reader lock must still prevent exclusive deletion/transfer locks.
    let excl_reader = @gitops.try_file_lock(
      repository_reader_lock_path(root, target.id),
    )
    assert_true(excl_reader is None)

    // Object maintenance succeeds even while a concurrent writer holds write_lock,
    // and leaves loose-object pruning deferred until write_lock is available.
    assert_true(@gitops.maintain_repository_objects(dir))
    assert_true(@gitops.has_commit_graph(dir))
    assert_true(prune_packed_with_write_lock(root, repo, dir) is Busy)
  })
}
