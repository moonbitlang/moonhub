///|
async test "schema 84 rejects other versions and preserves native flags on reopen" {
  let set_schema_version_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = $1
  let update_moonhub_schema_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = 84;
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
    for version in [80L, 81L, 82L, 85L] {
      ignore(db.execute(set_schema_version_sql, params=[version]))
      try initialize_db(db) catch {
        @domain.BadRequest(message=_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted unsupported version")
      }
      assert_eq(@db_test.schema_version(db), version)
    }
    db.batch_execute(update_moonhub_schema_sql)
    initialize_db(db)
    assert_true(db.query_one(select_admin_flag_sql).get_name("is_site_admin"))
    assert_eq(@db_test.schema_version(db), 84L)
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
async test "schema 83 migration rolls back and retries in place" {
  let downgrade =
    // language = SQL
    #|DROP TABLE issue_counter, merge_request_counter, pipeline_run_counter, run_attempt_counter;
    #|DROP INDEX webhook_pending_due, webhook_sending_expiry;
    #|ALTER TABLE pipeline_blob_garbage DROP COLUMN claim_token;
    #|DROP SEQUENCE pipeline_cleanup_token;
    #|UPDATE moonhub_schema SET version = 83
  let repair =
    // language = SQL
    #|DROP TABLE job_attempt_counter
  let seed =
    // language = SQL
    #|INSERT INTO issue(repository_id, number, author_id, title) VALUES (1, 17, 1, 'Keep me');
    #|UPDATE merge_request SET number = 9;
    #|INSERT INTO pipeline_run(repository_id, number, requested_by_user_id, workflow_path,
    #|  workflow_name, source_branch, commit_sha, source_ref, definition_version,
    #|  workflow_source, definition_json, public_run_id, run_attempt)
    #|SELECT repository_id, 7, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, 'refs/moonhub/retry', definition_version,
    #|  workflow_source, definition_json, id, 3 FROM pipeline_run WHERE id = 1;
    #|INSERT INTO pipeline_job(run_id, job_key, ordinal, status) VALUES (1, 'build', 0, 'queued');
    #|INSERT INTO pipeline_job_attempt(job_id, number, status, conclusion, finished_at)
    #|VALUES (1, 4, 'completed', 'success', '2026-01-01 00:00:00');
  let restored =
    // language = SQL
    #|SELECT EXISTS (SELECT 1 FROM issue WHERE number = 17 AND title = 'Keep me')
    #|  AND (SELECT last_number FROM issue_counter WHERE scope_id = 1) = 17
    #|  AND (SELECT last_number FROM merge_request_counter WHERE scope_id = 1) = 9
    #|  AND (SELECT last_number FROM pipeline_run_counter WHERE scope_id = 1) = 7
    #|  AND (SELECT last_number FROM run_attempt_counter WHERE scope_id = 1) = 3
    #|  AND (SELECT last_number FROM job_attempt_counter WHERE scope_id = 1) = 4 AS ok
  @db_test.with_ssh_test_db(fresh=true, db => {
    db.batch_execute(downgrade)
    @db_test.seed_transfer_resources(db)
    db.batch_execute(seed)
    try initialize_db(db) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("42P07"))
      err => raise err
    } noraise {
      _ => fail("expected counter collision")
    }
    assert_eq(@db_test.schema_version(db), 83L)
    db.batch_execute(repair)
    initialize_db(db)
    assert_eq(@db_test.schema_version(db), 84L)
    initialize_db(db)
    assert_true(db.query_one(restored).get_name("ok"))
  })
}
