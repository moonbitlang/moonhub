///|
async test "schema 90 installs CAS/LFS tables and upgrades schema 89 cleanly" {
  let downgrade_sql =
    // language = SQL
    #|DROP TABLE cas_lfs_token;
    #|DROP TABLE cas_cleanup_intent;
    #|DROP TABLE cas_manifest;
    #|DROP TABLE cas_upload_session;
    #|DROP TABLE repo_lfs_object;
    #|DROP TABLE cas_object;
    #|UPDATE moonhub_schema SET version = 89;
  let bad_oid_sql =
    // language = SQL
    #|INSERT INTO cas_object
    #|  (storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at)
    #|VALUES ('repo:1', 'not-a-sha256', 10, 'legacy-fs', 'aa/bb', 'committed', 1, 1)
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    let fresh = schema_catalog(pool)
    try pool.execute(bad_oid_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted invalid sha256 oid in cas_object")
    }
    pool.batch_execute(downgrade_sql)
    // Schema 89 -> 90 must not require --pr-ref-evidence.
    initialize_db(pool)
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    assert_eq(schema_catalog(pool), fresh)
  })
}
