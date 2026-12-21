///|
async test "pending webhook deliveries pause during repository transfer and resume after rollback" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let hook = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Push],
      true,
      Policy::new(),
    )
    ping(pool, actor, repo, hook)
    pool.with_client(client => @db_test.begin_demo_transfer(client))
    assert_true(claim(pool) is None)
    pool.with_client(client => {
      assert_eq((@db_test.delivery_status(client) : String), "pending")
      @db_test.restore_transferred_repository(client)
    })
    assert_true(claim(pool) is Some(_))
  })
}
