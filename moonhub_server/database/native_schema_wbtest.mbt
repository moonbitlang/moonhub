///|
async fn install_schema_80(db : Database) -> Unit {
  db.with_transaction(tx => {
    tx.batch_execute(
      "CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES (80)",
    )
    for
      file in [
        "functions", "tables", "constraints", "triggers", "076_merge_queue", "076_merge_queue_constraints",
        "078_pipeline_scheduling", "079_current_runs",
      ] {
      tx.batch_execute(
        @fs.read_file(database_asset_path("db/postgres/" + file + ".sql")).text(),
      )
    }
  })
}

///|
async test "schema 81 rejects unsupported versions and retries a rolled back upgrade" {
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    install_schema_80(db)
    for version in [79L, 82L] {
      ignore(
        db.execute("UPDATE moonhub_schema SET version=$1", params=[version]),
      )
      try initialize_db(db) catch {
        @domain.BadRequest(message=_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted unsupported version")
      }
      assert_eq(@db_test.schema_version(db), version)
    }
    db.batch_execute(
      (
        #|UPDATE moonhub_schema SET version=80;
        #|INSERT INTO "user"(name_key,display_name,password_hash,is_site_admin) VALUES ('alice','Alice','hash',1);
        #|INSERT INTO team(name_key,display_name,kind) VALUES ('alice','Alice','personal');
        #|INSERT INTO repository(team_id,name,ready,pipeline_push_enabled) VALUES (1,'demo',0,1);
        #|INSERT INTO branch_rule(repository_id,branch,required_approvals,allow_self_approval) VALUES(1,'main',1,0);
        #|INSERT INTO attachment(id,repository_id,uploader_id,filename,media_type,byte_size,sha256,ready,claimed)
        #|VALUES(repeat('a',64),1,1,'image.png','image/png',42,'digest',2,1);
        #|CREATE VIEW retained_admin AS SELECT is_site_admin FROM "user";
      ),
    )
    try initialize_db(db) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("0A000"))
      err => raise err
    } noraise {
      _ => fail("expected dependent view to reject conversion")
    }
    assert_eq(@db_test.schema_version(db), 80L)
    assert_eq(
      (
        db
        .query_one("SELECT is_site_admin FROM retained_admin")
        .get_name("is_site_admin") : Int64),
      1L,
    )
    db.batch_execute(
      (
        #|DROP VIEW retained_admin;
        #|INSERT INTO "user"(name_key,display_name,password_hash,is_site_admin)
        #|SELECT 'member' || n, 'Member', 'hash', 0 FROM generate_series(1,999) n;
      ),
    )
    initialize_db(db)
    assert_true(
      db
      .query_one(
        (
          #|SELECT EXISTS (SELECT FROM pg_stats WHERE schemaname=current_schema()
          #| AND tablename='user' AND attname='is_site_admin'
          #| AND most_common_freqs[1] > 0.99) AS refreshed
        ),
      )
      .get_name("refreshed"),
    )
    initialize_db(db)
    assert_true(
      db
      .query_one("SELECT is_site_admin FROM \"user\" WHERE id=1")
      .get_name("is_site_admin"),
    )
    assert_eq(@db_test.schema_version(db), 81L)
    let flags = db.query_one(
      (
        #|SELECT r.id, r.ready, r.pipeline_push_enabled, b.required_approvals,
        #|       b.allow_self_approval, a.ready AS attachment_state, a.claimed
        #|FROM repository r JOIN branch_rule b ON b.repository_id=r.id
        #|JOIN attachment a ON a.repository_id=r.id
      ),
    )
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
    let fresh = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer fresh.close()
    initialize_db(fresh)
    let catalog = async fn(pool : Database) -> Array[String] {
      pool
      .query_all(
        (
          #|SELECT concat_ws('|',table_name,column_name,data_type,is_nullable,column_default) AS definition
          #|FROM information_schema.columns WHERE table_schema=current_schema()
          #|UNION ALL SELECT conrelid::regclass::text || pg_get_constraintdef(oid)
          #|FROM pg_constraint WHERE connamespace=current_schema()::regnamespace
          #|UNION ALL SELECT indexname || replace(indexdef,current_schema() || '.', '')
          #|FROM pg_indexes WHERE schemaname=current_schema()
          #|UNION ALL SELECT viewname || definition FROM pg_views WHERE schemaname=current_schema()
          #|ORDER BY 1
        ),
      )
      .map(row => (row.get_name("definition") : String))
    }
    assert_true(catalog(db) == catalog(fresh))
  })
}

///|
async test "migration deadline cancels lock wait and confirms rollback before retry" {
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    install_schema_80(db)
    let record = @pgpool.TransactionRecord()
    db.with_transaction(_ => {
      try
        db.write_transaction(
          tx => tx.batch_execute("UPDATE moonhub_schema SET version=81"),
          deadline=@pgpool.Deadline::after_ms(1000),
          record~,
        )
      catch {
        _ => assert_true(record.status() is RolledBack)
      } noraise {
        _ => fail("second writer bypassed the migration lock")
      }
    })
    assert_eq(@db_test.schema_version(db), 80L)
    initialize_db(db)
    assert_eq(@db_test.schema_version(db), 81L)
  })
}
