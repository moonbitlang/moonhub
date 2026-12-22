///|
async test "baseline leaves mirror host trust empty and preserves SSH keys" {
  let insert_repository_mirror_sql =
    // language = SQL
    #|INSERT INTO repository_mirror (id, repository_id, creator_id, url, active, force_push, prune, status)
    #|VALUES (1, 1, 1, 'git@source.example:org/demo.git', FALSE, FALSE, FALSE, 'disabled');
    #|
    #|INSERT INTO mirror_ssh_key (mirror_id, private_key, public_key)
    #|VALUES (1, 'existing-private', 'existing-public');
  let select_repository_mirror_sql =
    // language = SQL
    #|SELECT m.host_keys, k.private_key, k.public_key
    #|FROM repository_mirror m
    #|JOIN mirror_ssh_key k ON k.mirror_id = m.id
    #|WHERE m.id = 1
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(insert_repository_mirror_sql)
    initialize_db(pool)
    let row = pool.query_one(select_repository_mirror_sql)
    assert_eq((row.get_name("host_keys") : String), "")
    assert_eq((row.get_name("private_key") : String), "existing-private")
    assert_eq((row.get_name("public_key") : String), "existing-public")
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
