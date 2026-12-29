///|
async test "schema 87 rejects other versions and preserves native flags on reopen" {
  let set_schema_version_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = $1
  let update_moonhub_schema_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = 86;
    #|ALTER TABLE merge_request DROP COLUMN merged_by_user_id;
    #|
    #|INSERT INTO "user" (name_key, display_name, password_hash, is_site_admin)
    #|VALUES ('alice', 'Alice', 'hash', true);
    #|
    #|INSERT INTO team (name_key, display_name, kind)
    #|VALUES ('alice', 'Alice', 'personal');
    #|
    #|INSERT INTO repository (team_id, name, ready, pipeline_push_enabled)
    #|VALUES (1, 'demo', false, true);
    #|
    #|INSERT INTO branch_rule (repository_id, branch, required_approvals, allow_self_approval)
    #|VALUES (1, 'main', 1, false);
    #|
    #|INSERT INTO attachment (
    #|  id,
    #|  repository_id,
    #|  uploader_id,
    #|  filename,
    #|  media_type,
    #|  byte_size,
    #|  sha256,
    #|  ready,
    #|  claimed
    #|)
    #|VALUES (repeat('a', 64), 1, 1, 'image.png', 'image/png', 42, 'digest', 2, true);
  let select_admin_flag_sql =
    // language = SQL
    #|SELECT is_site_admin
    #|FROM "user"
    #|WHERE id = 1
  let select_repository_sql =
    // language = SQL
    #|SELECT
    #|  r.id,
    #|  r.ready,
    #|  r.pipeline_push_enabled,
    #|  b.required_approvals,
    #|  b.allow_self_approval,
    #|  a.ready AS attachment_state,
    #|  a.claimed
    #|FROM repository r
    #|JOIN branch_rule b ON b.repository_id = r.id
    #|JOIN attachment a ON a.repository_id = r.id
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    initialize_db(db)
    for version in [80L, 81L, 82L, 83L, 88L] {
      ignore(db.execute(set_schema_version_sql, params=[version]))
      try initialize_db(db) catch {
        @domain.BadRequest(message=_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted unsupported version")
      }
      assert_eq(@db_test.schema_version(db), version)
    }
    ignore(db.execute(set_schema_version_sql, params=[85L]))
    try require_current_schema(db) catch {
      @domain.BadRequest(message=_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted schema 85 before migration")
    }
    db.batch_execute(update_moonhub_schema_sql)
    initialize_db(db)
    assert_true(db.query_one(select_admin_flag_sql).get_name("is_site_admin"))
    assert_eq(@db_test.schema_version(db), 87L)
    let flags = db.query_one(select_repository_sql)
    let repo_id : @domain.RepositoryId = @domain.RepositoryId::new(
      flags.get_name("id"),
    )
    assert_eq(repo_id, @domain.RepositoryId::new(1L))
    assert_false(flags.get_name("ready"))
    assert_true(flags.get_name("pipeline_push_enabled"))
    assert_false(flags.get_name("allow_self_approval"))
    assert_eq((flags.get_name("required_approvals") : Int64), 1L)
    assert_eq((flags.get_name("attachment_state") : Int64), 2L)
    assert_true(flags.get_name("claimed"))
  })
}

///|
async test "UTC defaults and epoch boundaries survive a non-UTC session" {
  let query_sql =
    // language = SQL
    #|SET LOCAL TIME ZONE 'America/New_York'
  let insert_invitation_sql =
    // language = SQL
    #|INSERT INTO invitation (kind, email, name_key, display_name, password_hash, is_site_admin)
    #|VALUES ('root', 'root@example.com', 'root', 'Root', 'hash', TRUE)
    #|RETURNING
    #|  created_at::timestamp BETWEEN (statement_timestamp() AT TIME ZONE 'UTC') - interval '1 second' AND (clock_timestamp() AT TIME ZONE 'UTC') AS utc,
    #|  expires_at::timestamp - created_at::timestamp BETWEEN interval '7 days' AND interval '7 days 1 second' AS lifetime
  let select_timestamp_sql =
    // language = SQL
    #|SELECT
    #|  floor(extract(epoch FROM timestamp '1969-12-31 23:59:59.999'))::bigint AS before_epoch,
    #|  to_char(
    #|    to_timestamp(-1 / 1000.0) AT TIME ZONE 'UTC',
    #|    'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
    #|  ) AS millis,
    #|  to_char(
    #|    timestamp '2024-02-29 23:59:59' + interval '1 second',
    #|    'YYYY-MM-DD"T"HH24:MI:SS"Z"'
    #|  ) AS rollover
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    initialize_db(db)
    db.with_transaction(tx => {
      tx.batch_execute(query_sql)
      let invitation = tx.query_one(insert_invitation_sql)
      assert_true(invitation.get_name("utc"))
      assert_true(invitation.get_name("lifetime"))
      let row = tx.query_one(select_timestamp_sql)
      assert_eq((row.get_name("before_epoch") : Int64), -1L)
      assert_eq((row.get_name("millis") : String), "1969-12-31T23:59:59.999Z")
      assert_eq((row.get_name("rollover") : String), "2024-03-01T00:00:00Z")
    })
  })
}

///|
async test "schema 87 rolls back failed backfill and preserves only unambiguous historical mergers" {
  let legacy =
    // language = SQL
    #|ALTER TABLE merge_request DROP COLUMN merged_by_user_id;
    #|UPDATE moonhub_schema SET version = 86;
    #|ALTER TABLE moonhub_schema ADD CONSTRAINT reject_upgrade CHECK (version = 86);
    #|INSERT INTO merge_request (id, repository_id, number, author_id, title, source_branch, target_branch, status, merged_sha)
    #|SELECT i, 1, i, 1, 'historical', 'topic' || i, 'main',
    #|       CASE WHEN i = 9 THEN 'closed' ELSE 'merged' END,
    #|       CASE WHEN i = 8 THEN 'invalid' ELSE repeat('a', 40) END
    #|FROM generate_series(1, 10) i;
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body)
    #|SELECT i, CASE WHEN i = 4 THEN NULL ELSE 3 END, 'merged',
    #|       CASE WHEN i = 5 THEN 'different' WHEN i = 8 THEN 'invalid' ELSE repeat('a', 40) END
    #|FROM unnest(ARRAY[1,3,3,4,5,6,7,8,9,10]) i;
    #|INSERT INTO merge_job (merge_request_id, actor_id, version, status, result_sha)
    #|VALUES (6, 1, 1, 'succeeded', repeat('a',40)), (7, 3, 1, 'succeeded', repeat('b',40)),
    #|       (10, 3, 1, 'succeeded', repeat('a',40));
  let retry =
    // language = SQL
    #|ALTER TABLE moonhub_schema DROP CONSTRAINT reject_upgrade
  let mergers =
    // language = SQL
    #|SELECT id, merged_by_user_id FROM merge_request WHERE merged_by_user_id IS NOT NULL ORDER BY id
  let remove =
    // language = SQL
    #|DELETE FROM merge_activity WHERE kind = 'merged'
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(legacy)
    ignore(@db_test.disable_site_admin(pool))
    try initialize_db(pool) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("expected version update failure")
    }
    assert_eq(@db_test.schema_version(pool), 86L)
    pool.batch_execute(retry)
    initialize_db(pool)
    pool.batch_execute(remove)
    initialize_db(pool)
    assert_eq(@db_test.schema_version(pool), 87L)
    assert_eq(
      pool
      .query_all(mergers)
      .map(row => {
        (
          (row.get_name("id") : Int64),
          (row.get_name("merged_by_user_id") : Int64),
        )
      }),
      [(1L, 3L), (10L, 3L)],
    )
  })
}
