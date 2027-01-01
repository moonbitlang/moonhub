///|
async test "schema 89 installs moonhub-cli client and upgrades schema 88 cleanly" {
  let client_sql =
    // language = SQL
    #|SELECT client_id, name, client_type, allowed_grants, max_scopes, enabled
    #|FROM oauth_client WHERE client_id = 'moonhub-cli'
  let bad_row_sql =
    // language = SQL
    #|INSERT INTO oauth_device_code
    #|  (client_id, device_code_hash, user_code_hash, device_name, scope, expires_days, status, expires_at)
    #|VALUES ('moonhub-cli', repeat('a', 64), repeat('b', 64), 'laptop', 'read,write', 30, 'approved', '2099-01-01 00:00:00')
  let mut fresh : Array[(String, String)] = []
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    fresh = schema_catalog(pool)
    let c = pool.query_one(client_sql)
    assert_eq(
      (
        (c.get_name("client_id") : String),
        (c.get_name("name") : String),
        (c.get_name("client_type") : String),
        (c.get_name("allowed_grants") : String),
        (c.get_name("max_scopes") : String),
        (c.get_name("enabled") : Bool),
      ),
      (
        "moonhub-cli", "MoonHub CLI", "public", "device_code", "read,write,execute,merge,ssh",
        true,
      ),
    )
    try pool.execute(bad_row_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted approved device code without user_id")
    }
  })
  @db_test.with_ssh_test_db(fresh=true, legacy=true, pool => {
    upgrade_legacy_to_version(pool, 88L)
    assert_eq(@db_test.schema_version(pool), 88L)
    // Schema 88 -> 89 must not require --pr-ref-evidence.
    initialize_db(pool)
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    assert_eq(schema_catalog(pool), fresh)
  })
}
