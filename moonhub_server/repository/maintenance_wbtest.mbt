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
