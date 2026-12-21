///|
async test "schema 81 rejects other versions and preserves native flags on reopen" {
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    initialize_db(db)
    for version in [80L, 82L] {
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
        #|UPDATE moonhub_schema SET version=81;
        #|INSERT INTO "user"(name_key,display_name,password_hash,is_site_admin) VALUES ('alice','Alice','hash',true);
        #|INSERT INTO team(name_key,display_name,kind) VALUES ('alice','Alice','personal');
        #|INSERT INTO repository(team_id,name,ready,pipeline_push_enabled) VALUES (1,'demo',false,true);
        #|INSERT INTO branch_rule(repository_id,branch,required_approvals,allow_self_approval) VALUES(1,'main',1,false);
        #|INSERT INTO attachment(id,repository_id,uploader_id,filename,media_type,byte_size,sha256,ready,claimed)
        #|VALUES(repeat('a',64),1,1,'image.png','image/png',42,'digest',2,true);
      ),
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
  })
}
