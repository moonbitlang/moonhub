///|
async test "baseline defaults providers to selected scope and preserves grants" {
  let insert_team_sql =
    // language = SQL
    #|INSERT INTO organization (id, name_key, display_name)
    #|VALUES (1, 'team', 'Team');
    #|
    #|INSERT INTO namespace (id, name_key, kind, organization_id)
    #|VALUES (1, 'team', 'organization', 1);
    #|
    #|INSERT INTO repository (id, namespace_id, name, visibility)
    #|VALUES (1, 1, 'repo', 'private');
    #|
    #|INSERT INTO pipeline_provider (id, name, token_hash, paused, revoked)
    #|VALUES (1, 'existing', 'hash', TRUE, FALSE),
    #|  (2, 'revoked', 'other', FALSE, TRUE);
    #|
    #|INSERT INTO pipeline_provider_repository
    #|VALUES (1, 1);
    #|
    #|INSERT INTO pipeline_provider_label
    #|VALUES (1, 'linux'),
    #|  (1, 'self-hosted');
  let list_providers_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
  let select_pipeline_provider_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|WHERE id = 1
  let select_pipeline_provider_repository_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider_repository
  let select_pipeline_provider_label_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider_label
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_team_sql)
    initialize_db(pool)
    for row in pool.query_all(list_providers_sql) {
      assert_eq((row.get_name("repository_scope") : String), "selected")
      assert_true((row.get_name("last_seen_ms") : Int64?) is None)
    }
    let row = pool.query_one(select_pipeline_provider_sql)
    assert_eq((row.get_name("token_hash") : String), "hash")
    assert_true((row.get_name("paused") : Bool))
    assert_false((row.get_name("revoked") : Bool))
    assert_eq(
      pool.query_all(select_pipeline_provider_repository_sql).length(),
      1,
    )
    assert_eq(pool.query_all(select_pipeline_provider_label_sql).length(), 2)
  })
}
