///|
async test "fresh installs omit unused columns" {
  let columns =
    // language = SQL
    #|SELECT 1
    #|FROM information_schema.columns
    #|WHERE table_schema = current_schema()
    #|  AND (table_name, column_name) IN (
    #|    ('session', 'last_seen_at'),
    #|    ('merge_request', 'reviews_poll_after'),
    #|    ('email_outbox', 'payload'),
    #|    ('repository', 'display_name'),
    #|    ('repository', 'git_path')
    #|  )
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_true(pool.query_all(columns).is_empty())
  })
}
