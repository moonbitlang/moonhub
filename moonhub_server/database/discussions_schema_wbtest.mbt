///|
async test "baseline projects discussion targets and preserves notification read state" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash, email)
    #|VALUES
    #|  (1, 'alice', 'Alice', 'hash', 'alice@example.invalid'),
    #|  (2, 'bob', 'Bob', 'hash', 'bob@example.invalid');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'alice', 'Alice', 'personal');
    #|
    #|INSERT INTO team_member (team_id, user_id, role)
    #|VALUES (1, 1, 'owner'),
    #|  (1, 2, 'member');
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
    #|INSERT INTO notification_subscription (thread_id, user_id)
    #|SELECT id, 1
    #|FROM collaboration_thread
    #|WHERE merge_request_id = 1;
    #|
    #|INSERT INTO notification_preferences (user_id, email_enabled)
    #|VALUES (1, TRUE);
    #|
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version)
    #|VALUES (10, 1, 2, 'comment', 'Existing root', 1);
    #|
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version, discussion_id)
    #|VALUES (11, 1, 2, 'comment', 'Existing reply', 1, 10);
    #|
    #|UPDATE merge_discussion
    #|SET resolved = TRUE,
    #|  state_version = 2,
    #|  state_actor_id = 2
    #|WHERE id = 10;
    #|
    #|UPDATE collaboration_notification
    #|SET read_at = '2026-10-17 00:00:00';
  let select_collaboration_notification_sql =
    // language = SQL
    #|SELECT id, read_at
    #|FROM collaboration_notification
    #|ORDER BY id
  let count_emails_sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM email_outbox
  let select_activity_event_sql =
    // language = SQL
    #|SELECT discussion_id, comment_id
    #|FROM collaboration_event
    #|WHERE event_key = 'merge-activity:11'
  let select_discussion_event_sql =
    // language = SQL
    #|SELECT discussion_id, comment_id
    #|FROM collaboration_event
    #|WHERE event_key = 'merge-discussion:10:2'
  let insert_merge_activity_sql =
    // language = SQL
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, body, version, discussion_id)
    #|VALUES (13, 1, 2, 'comment', 'New reply', 1, 10)
  let update_merge_discussion_sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET resolved = FALSE,
    #|  state_version = 3,
    #|  state_actor_id = 2
    #|WHERE id = 10
  let select_email_outbox_sql =
    // language = SQL
    #|SELECT body
    #|FROM email_outbox
    #|ORDER BY id DESC
    #|LIMIT 1
  let delete_merge_request_sql =
    // language = SQL
    #|DELETE FROM merge_request
    #|WHERE id = 1
  let select_collaboration_event_sql =
    // language = SQL
    #|SELECT *
    #|FROM collaboration_event
  let select_merge_discussion_sql =
    // language = SQL
    #|SELECT *
    #|FROM merge_discussion
  let select_merge_activity_sql =
    // language = SQL
    #|SELECT *
    #|FROM merge_activity
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    let before : Array[(Int64, String)] = pool
      .query_all(select_collaboration_notification_sql)
      .map(row => (row.get_name("id"), row.get_name("read_at")))
    let mail : Int64 = pool.query_one(count_emails_sql).get_name("n")
    initialize_db(pool)
    let after = pool
      .query_all(select_collaboration_notification_sql)
      .map(row => {
        ((row.get_name("id") : Int64), (row.get_name("read_at") : String))
      })
    assert_eq(after, before)
    assert_eq((pool.query_one(count_emails_sql).get_name("n") : Int64), mail)
    let reply = pool.query_one(select_activity_event_sql)
    assert_eq((reply.get_name("discussion_id") : Int64), 10L)
    assert_eq((reply.get_name("comment_id") : Int64), 11L)
    let state = pool.query_one(select_discussion_event_sql)
    assert_eq((state.get_name("discussion_id") : Int64), 10L)
    assert_eq((state.get_name("comment_id") : Int64?), None)
    ignore(pool.execute(insert_merge_activity_sql))
    let email : String = pool
      .query_one(select_email_outbox_sql)
      .get_name("body")
    assert_true(email.contains("?discussion=10&comment=13#comment-13"))
    ignore(pool.execute(update_merge_discussion_sql))
    let state_email : String = pool
      .query_one(select_email_outbox_sql)
      .get_name("body")
    assert_true(state_email.contains("?discussion=10#discussion-10"))
    ignore(pool.execute(delete_merge_request_sql))
    assert_true(pool.query_all(select_collaboration_event_sql).is_empty())
    assert_true(pool.query_all(select_merge_discussion_sql).is_empty())
    assert_true(pool.query_all(select_merge_activity_sql).is_empty())
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
