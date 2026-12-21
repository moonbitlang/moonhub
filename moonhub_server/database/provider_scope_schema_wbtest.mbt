///|
async test "baseline defaults providers to selected scope and preserves grants" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(
      (
        #|INSERT INTO team (id, name_key, display_name, kind) VALUES (1, 'team', 'Team', 'org');
        #|INSERT INTO repository (id, team_id, name, visibility) VALUES (1, 1, 'repo', 'private');
        #|INSERT INTO pipeline_provider (id, name, token_hash, paused, revoked) VALUES (1, 'existing', 'hash', TRUE, FALSE), (2, 'revoked', 'other', FALSE, TRUE);
        #|INSERT INTO pipeline_provider_repository VALUES (1, 1);
        #|INSERT INTO pipeline_provider_label VALUES (1, 'linux'), (1, 'self-hosted');
      ),
    )
    initialize_db(pool)
    initialize_db(pool)
    for row in pool.query_all("SELECT * FROM pipeline_provider") {
      assert_eq((row.get_name("repository_scope") : String), "selected")
      assert_true((row.get_name("last_seen_ms") : Int64?) is None)
    }
    let row = pool.query_one("SELECT * FROM pipeline_provider WHERE id = 1")
    assert_eq((row.get_name("token_hash") : String), "hash")
    assert_true((row.get_name("paused") : Bool))
    assert_false((row.get_name("revoked") : Bool))
    assert_eq(
      pool.query_all("SELECT * FROM pipeline_provider_repository").length(),
      1,
    )
    assert_eq(
      pool.query_all("SELECT * FROM pipeline_provider_label").length(),
      2,
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
