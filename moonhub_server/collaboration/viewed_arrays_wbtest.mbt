///|
async test "viewed file IDs preserve special characters and duplicate membership in large pages" {
  @db_test.with_ssh_test_db(pool => {
    @db_test.seed_versioned_merge(pool, "a".repeat(40))
    let special = "{,}\"'\\$雪".repeat(8)
    let actor = @db_test.alice_id
    assert_eq(@store.view_file(pool, actor, 1L, special), 1)
    assert_eq(@store.view_file(pool, actor, 1L, "x".repeat(64)), 1)
    assert_true(@store.viewed(pool, actor, 1L, []).is_empty())
    let files = Array::make(65536, "missing")
    files.push(special)
    files.push(special)
    let rows = @store.viewed(pool, actor, 1L, files)
    assert_eq(rows.map(row => row.file_id), [special])
  })
}
