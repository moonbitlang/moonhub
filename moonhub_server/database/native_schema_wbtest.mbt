///|
async test "schema 83 rejects other versions and preserves native flags on reopen" {
  let set_schema_version_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = $1
  let update_moonhub_schema_sql =
    // language = SQL
    #|UPDATE moonhub_schema
    #|SET version = 83;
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
    for version in [80L, 84L] {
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
    assert_eq(@db_test.schema_version(db), 83L)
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
async test "schema 82 migration allows a replacement name after revocation" {
  let alter_pipeline_provider_sql =
    // language = SQL
    #|DROP INDEX pipeline_provider_active_name;
    #|
    #|ALTER TABLE pipeline_provider ADD CONSTRAINT pipeline_provider_name_key UNIQUE (name);
    #|
    #|INSERT INTO pipeline_provider (name, token_hash, revoked)
    #|VALUES ('linux-vm-asg', 'old-token', TRUE);
    #|
    #|UPDATE moonhub_schema
    #|SET version = 82;
  let insert_pipeline_provider_sql =
    // language = SQL
    #|INSERT INTO pipeline_provider (name, token_hash)
    #|VALUES ($1, $2)
  let select_pipeline_provider_sql =
    // language = SQL
    #|SELECT count(*) AS count
    #|FROM pipeline_provider
    #|WHERE name = 'linux-vm-asg'
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    initialize_db(db)
    db.batch_execute(alter_pipeline_provider_sql)
    initialize_db(db)
    initialize_db(db)
    assert_eq(@db_test.schema_version(db), 83L)
    ignore(
      db.execute(insert_pipeline_provider_sql, params=[
        "linux-vm-asg", "new-token",
      ]),
    )
    let active = try {
      ignore(
        db.execute(insert_pipeline_provider_sql, params=[
          "linux-vm-asg", "duplicate-token",
        ]),
      )
      false
    } catch {
      @pgclient.Database(detail) => detail.code == Some("23505")
      err => raise err
    }
    assert_true(active)
    assert_eq(
      (db.query_one(select_pipeline_provider_sql).get_name("count") : Int64),
      2L,
    )
  })
}

///|
async test "schema 81 migrations roll back on dependencies and retry in place" {
  let alter_pipeline_provider_sql =
    // language = SQL
    #|DROP INDEX pipeline_provider_active_name;
    #|
    #|ALTER TABLE pipeline_provider ADD CONSTRAINT pipeline_provider_name_key UNIQUE (name);
    #|
    #|UPDATE moonhub_schema
    #|SET version = 81;
    #|
    #|CREATE FUNCTION moonhub_utc_time(text, text) RETURNS timestamp LANGUAGE sql RETURN timestamp '2000-01-01';
    #|
    #|CREATE FUNCTION datetime(text, text DEFAULT NULL) RETURNS text LANGUAGE sql RETURN 'legacy'::text;
    #|
    #|CREATE FUNCTION strftime(text, text, text DEFAULT NULL) RETURNS text LANGUAGE sql RETURN 'legacy'::text;
    #|
    #|CREATE FUNCTION strftime(text, numeric, text) RETURNS text LANGUAGE sql RETURN 'legacy'::text;
    #|
    #|ALTER TABLE team ALTER COLUMN created_at
    #|SET DEFAULT datetime('now');
    #|
    #|INSERT INTO team (name_key, display_name, kind)
    #|VALUES ('original', 'Original', 'org');
    #|
    #|CREATE OR REPLACE FUNCTION mh_repository_deploy_key_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM datetime('now'); RETURN OLD; END; $$;
    #|
    #|CREATE VIEW extra_dependency AS
    #|SELECT datetime('now') AS stamp;
  let insert_retry_team_sql =
    // language = SQL
    #|INSERT INTO team (name_key, display_name, kind)
    #|VALUES ('retry', 'Retry', 'org')
    #|RETURNING created_at
  let drop_extra_dependency_sql =
    // language = SQL
    #|DROP VIEW extra_dependency
  let insert_team_sql =
    // language = SQL
    #|INSERT INTO team (name_key, display_name, kind)
    #|VALUES ('new', 'New', 'org')
    #|RETURNING
    #|  created_at <> 'legacy' AS changed,
    #|  (
    #|    SELECT count(*)
    #|    FROM team
    #|    WHERE created_at = 'legacy'
    #|  ) AS preserved,
    #|  NOT EXISTS (
    #|    SELECT
    #|    FROM pg_proc
    #|    WHERE pronamespace = current_schema()::regnamespace
    #|      AND (
    #|        proname IN ('datetime', 'strftime', 'moonhub_utc_time')
    #|        OR prosrc ~ '(datetime|strftime|moonhub_utc_time)\('
    #|      )
    #|  ) AS clean
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    initialize_db(db)
    // Recreate the old signatures and both kinds of consumers. PostgreSQL
    // tracks the default dependency but not references inside PL/pgSQL.
    db.batch_execute(alter_pipeline_provider_sql)
    try initialize_db(db) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("2BP01"))
      err => raise err
    } noraise {
      _ => fail("dropped a function with an external dependency")
    }
    assert_eq(@db_test.schema_version(db), 81L)
    let before = db.query_one(insert_retry_team_sql)
    assert_eq((before.get_name("created_at") : String), "legacy")
    db.batch_execute(drop_extra_dependency_sql)
    initialize_db(db)
    initialize_db(db)
    assert_eq(@db_test.schema_version(db), 83L)
    let after = db.query_one(insert_team_sql)
    assert_true(after.get_name("changed"))
    assert_true(after.get_name("clean"))
    assert_eq((after.get_name("preserved") : Int64), 2L)
  })
}
