///|
async test "baseline preserves unanchored discussions and prevents moving saved anchors" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'alice', 'Alice', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'alice', 'Alice', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name)
    #|VALUES (1, 1, 'demo');
    #|
    #|INSERT INTO merge_request (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  current_version
    #|)
    #|VALUES (1, 1, 1, 1, 'Upgrade', 'source', 'master', 1);
    #|
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version)
    #|VALUES (10, 1, 1, 'comment', 'Root', 1);
    #|
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version, discussion_id)
    #|VALUES (11, 1, 1, 'comment', 'Reply', 1, 10);
    #|
    #|UPDATE merge_discussion
    #|SET resolved = TRUE,
    #|  state_version = 2,
    #|  state_actor_id = 1
    #|WHERE id = 10;
  let select_merge_discussion_sql =
    // language = SQL
    #|SELECT *
    #|FROM merge_discussion
    #|WHERE id = 10
  let select_collaboration_event_sql =
    // language = SQL
    #|SELECT id
    #|FROM collaboration_event
  let select_merge_activity_sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_activity
    #|WHERE id IN (10, 11)
  let empty_anchor_sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET anchor = '{}'
    #|WHERE id = 10
  let clear_anchor_sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET anchor = NULL
    #|WHERE id = 10
  let move_anchor_sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET anchor = '{"moved":true}'
    #|WHERE id = 10
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    let before = pool.query_all(select_collaboration_event_sql).length()
    initialize_db(pool)
    let thread = pool.query_one(select_merge_discussion_sql)
    assert_eq((thread.get_name("anchor") : String?), None)
    assert_true((thread.get_name("resolved") : Bool))
    assert_eq((thread.get_name("state_version") : Int64), 2L)
    assert_eq(pool.query_all(select_collaboration_event_sql).length(), before)
    assert_eq(pool.query_all(select_merge_activity_sql).length(), 2)
    ignore(pool.execute(empty_anchor_sql))
    for sql in [clear_anchor_sql, move_anchor_sql] {
      try pool.execute(sql) catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("saved anchor was mutable")
      }
    }
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
