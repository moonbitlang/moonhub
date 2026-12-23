///|
async test "expired cleanup owner cannot acknowledge or postpone a newer claim" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_transaction(tx => {
      @queries.reserve_blob(tx, "legacy-fs", "fixture", 0L)
    })
    let first = @queries.due_blob_cleanup(pool, 3600000L)
    assert_eq(first.length(), 1)
    assert_true(@queries.due_blob_cleanup(pool, 3600000L).is_empty())
    let second = @queries.due_blob_cleanup(pool, 3660000L)
    assert_eq(second.length(), 1)
    assert_true(first[0].3 != second[0].3)
    @queries.finish_blob_cleanup(
      pool,
      "legacy-fs",
      "fixture",
      "object",
      first[0].3,
    )
    pool.with_transaction(tx => {
      @queries.defer_blob_cleanup(
        tx,
        "legacy-fs",
        "fixture",
        "object",
        4000000L,
        first[0].3,
      )
    })
    let third = @queries.due_blob_cleanup(pool, 3720000L)
    assert_eq(third.length(), 1)
    @queries.finish_blob_cleanup(
      pool,
      "legacy-fs",
      "fixture",
      "object",
      third[0].3,
    )
    assert_true(@queries.due_blob_cleanup(pool, 5000000L).is_empty())
  })
}
