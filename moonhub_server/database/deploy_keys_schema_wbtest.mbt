///|
async test "baseline defaults deploy keys to read only and protects credential identities" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(
      (
        #|INSERT INTO "user" (id, name_key, display_name, password_hash) VALUES (1, 'test', 'Test', 'hash');
        #|INSERT INTO team (id, name_key, display_name, kind) VALUES (1, 'test', 'Test', 'personal');
        #|INSERT INTO repository (id, team_id, name) VALUES (1, 1, 'repo'), (2, 1, 'other');
        #|INSERT INTO ssh_key (user_id, title, public_key, fingerprint) VALUES (1, 'existing', 'user-key', 'user-fingerprint');
      ),
    )
    initialize_db(pool)
    initialize_db(pool)
    let row = pool.query_one("SELECT * FROM ssh_key")
    assert_eq((row.get_name("title") : String), "existing")
    assert_true((row.get_name("revoked_at") : String?) is None)
    ignore(
      pool.execute(
        "INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id) VALUES (1, 'deploy', 'deploy-key', 'deploy-fingerprint', 1)",
      ),
    )
    assert_false(
      (
        pool
        .query_one("SELECT write_access FROM repository_deploy_key")
        .get_name("write_access") : Bool),
    )
    for
      sql in [
        "INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id) VALUES (2, 'duplicate', 'deploy-key', 'deploy-fingerprint', 1)",
        "INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id) VALUES (1, 'collision', 'user-key', 'user-fingerprint', 1)",
        "INSERT INTO ssh_key (user_id, title, public_key, fingerprint) VALUES (1, 'collision', 'deploy-key', 'deploy-fingerprint')",
        "UPDATE ssh_key SET public_key = 'deploy-key'", "UPDATE repository_deploy_key SET repository_id = 2",
        "UPDATE repository_deploy_key SET fingerprint = 'changed'", "UPDATE repository_deploy_key SET public_key = 'changed'",
      ] {
      try pool.execute(sql) catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("credential identity constraint was bypassed")
      }
    }
    ignore(pool.execute("DELETE FROM repository WHERE id = 1"))
    let key = pool.query_one("SELECT * FROM repository_deploy_key")
    assert_true((key.get_name("repository_id") : Int64?) is None)
    assert_true((key.get_name("revoked_at") : String?) is Some(_))
    assert_true(@db_test.foreign_keys_valid(pool))
    assert_eq(
      (
        pool.query_one("SELECT version FROM moonhub_schema").get_name("version") :
        Int64),
      database_schema_version,
    )
  })
}
