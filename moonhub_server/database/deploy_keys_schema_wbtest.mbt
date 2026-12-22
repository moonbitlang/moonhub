///|
// language = SQL
let delete_repository_sql : String =
  #|DELETE FROM repository
  #|WHERE id = 1

///|
async test "baseline defaults deploy keys to read only and protects credential identities" {
  // language = SQL
  let insert_user_sql =
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'test', 'Test', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'test', 'Test', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name)
    #|VALUES (1, 1, 'repo'),
    #|  (2, 1, 'other');
    #|
    #|INSERT INTO ssh_key (user_id, title, public_key, fingerprint)
    #|VALUES (1, 'existing', 'user-key', 'user-fingerprint');
  // language = SQL
  let select_ssh_key_sql =
    #|SELECT *
    #|FROM ssh_key
  // language = SQL
  let insert_deploy_key_sql =
    #|INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id)
    #|VALUES (1, 'deploy', 'deploy-key', 'deploy-fingerprint', 1)
  // language = SQL
  let select_write_access_sql =
    #|SELECT write_access
    #|FROM repository_deploy_key
  // language = SQL
  let insert_duplicate_key_sql =
    #|INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id)
    #|VALUES (2, 'duplicate', 'deploy-key', 'deploy-fingerprint', 1)
  // language = SQL
  let insert_colliding_key_sql =
    #|INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, creator_id)
    #|VALUES (1, 'collision', 'user-key', 'user-fingerprint', 1)
  // language = SQL
  let insert_ssh_key_sql =
    #|INSERT INTO ssh_key (user_id, title, public_key, fingerprint)
    #|VALUES (1, 'collision', 'deploy-key', 'deploy-fingerprint')
  // language = SQL
  let update_ssh_key_sql =
    #|UPDATE ssh_key
    #|SET public_key = 'deploy-key'
  // language = SQL
  let change_key_repository_sql =
    #|UPDATE repository_deploy_key
    #|SET repository_id = 2
  // language = SQL
  let change_fingerprint_sql =
    #|UPDATE repository_deploy_key
    #|SET fingerprint = 'changed'
  // language = SQL
  let change_public_key_sql =
    #|UPDATE repository_deploy_key
    #|SET public_key = 'changed'
  // language = SQL
  let select_repository_deploy_key_sql =
    #|SELECT *
    #|FROM repository_deploy_key
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    let row = pool.query_one(select_ssh_key_sql)
    assert_eq((row.get_name("title") : String), "existing")
    assert_true((row.get_name("revoked_at") : String?) is None)
    ignore(pool.execute(insert_deploy_key_sql))
    assert_false(
      (pool.query_one(select_write_access_sql).get_name("write_access") : Bool),
    )
    for
      sql in [
        insert_duplicate_key_sql, insert_colliding_key_sql, insert_ssh_key_sql, update_ssh_key_sql,
        change_key_repository_sql, change_fingerprint_sql, change_public_key_sql,
      ] {
      try pool.execute(sql) catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("credential identity constraint was bypassed")
      }
    }
    ignore(pool.execute(delete_repository_sql))
    let key = pool.query_one(select_repository_deploy_key_sql)
    assert_true((key.get_name("repository_id") : Int64?) is None)
    assert_true((key.get_name("revoked_at") : String?) is Some(_))
    assert_true(@db_test.foreign_keys_valid(pool))
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
  })
}
