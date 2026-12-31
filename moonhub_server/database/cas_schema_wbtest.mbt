///|
async test "schema 92 installs collaborators/Xet/CAS tables and upgrades schemas 89, 90, 91 cleanly" {
  let restore_view_sql =
    // language = SQL
    #|CREATE OR REPLACE VIEW collaboration_access AS
    #|SELECT r.id AS repository_id, u.id AS user_id,
    #|       ((u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))) AS contributor
    #|FROM repository r JOIN "user" u ON u.status = 'active'
    #|LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
    #|WHERE r.ready = TRUE AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member') OR r.visibility = 'public');
    #|DROP TABLE repository_collaborator;
  let drop_xet_sql =
    // language = SQL
    #|DROP TABLE cas_xet_download_token;
    #|DROP TABLE cas_xet_xorb_session;
    #|DROP TABLE cas_xet_reconstruction;
    #|DROP TABLE cas_xet_chunk;
    #|DROP TABLE cas_xet_xorb;
  let drop_cas_sql =
    // language = SQL
    #|DROP TABLE cas_lfs_token;
    #|DROP TABLE cas_cleanup_intent;
    #|DROP TABLE cas_manifest;
    #|DROP TABLE cas_upload_session;
    #|DROP TABLE repo_lfs_object;
    #|DROP TABLE cas_object;
  let downgrade_91_sql = restore_view_sql +
    "UPDATE moonhub_schema SET version = 91;"
  let downgrade_90_sql = restore_view_sql +
    drop_xet_sql +
    "UPDATE moonhub_schema SET version = 90;"
  let downgrade_89_sql = restore_view_sql +
    drop_xet_sql +
    drop_cas_sql +
    "UPDATE moonhub_schema SET version = 89;"
  let bad_oid_sql =
    // language = SQL
    #|INSERT INTO cas_object
    #|  (storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at)
    #|VALUES ('repo_1', 'not-a-sha256', 10, 'legacy-fs', 'aa/bb', 'committed', 1, 1)
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    let fresh = schema_catalog(pool)
    try pool.execute(bad_oid_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted invalid sha256 oid in cas_object")
    }
    for downgrade in [downgrade_91_sql, downgrade_90_sql, downgrade_89_sql] {
      pool.batch_execute(downgrade)
      initialize_db(pool)
      assert_eq(@db_test.schema_version(pool), database_schema_version)
      assert_eq(schema_catalog(pool), fresh)
    }
  })
}
