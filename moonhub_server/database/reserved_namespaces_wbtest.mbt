///|
async test "existing conflicting namespaces and pending identities stop upgrades without deleting data" {
  let insert_team_sql =
    // language = SQL
    #|WITH org_api AS (
    #|  INSERT INTO organization (name_key, display_name) VALUES ('api', 'API') RETURNING id
    #|), ns_api AS (
    #|  INSERT INTO namespace (name_key, kind, organization_id)
    #|  SELECT 'api', 'organization', id FROM org_api RETURNING id
    #|), org_twirp AS (
    #|  INSERT INTO organization (name_key, display_name) VALUES ('twirp', 'RPC') RETURNING id
    #|), ns_twirp AS (
    #|  INSERT INTO namespace (name_key, kind, organization_id)
    #|  SELECT 'twirp', 'organization', id FROM org_twirp RETURNING id
    #|)
    #|INSERT INTO repository (namespace_id, name)
    #|SELECT id, 'v3' FROM ns_api
    #|UNION ALL SELECT id, 'graphql' FROM ns_api
    #|UNION ALL SELECT id, 'github.actions.results.api.v1.ArtifactService' FROM ns_twirp
    #|UNION ALL SELECT id, 'github.actions.results.api.v1.CacheService' FROM ns_twirp;
  let select_repository_sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM repository
  let rename_api_team_sql =
    // language = SQL
    #|UPDATE organization
    #|SET name_key = 'rest'
    #|WHERE name_key = 'api'
  let rename_twirp_team_sql =
    // language = SQL
    #|UPDATE organization
    #|SET name_key = 'rpc'
    #|WHERE name_key = 'twirp'
  let insert_invitation_sql =
    // language = SQL
    #|INSERT INTO invitation (
    #|  kind,
    #|  email,
    #|  name_key,
    #|  display_name,
    #|  password_hash,
    #|  is_site_admin,
    #|  expires_at
    #|)
    #|VALUES ('root', 'api@localhost', 'api', 'API', 'test', TRUE, '2999-01-01')
  let update_invitation_sql =
    // language = SQL
    #|UPDATE invitation
    #|SET status = 'revoked'
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_team_sql)
    for current in [false, true] {
      let rejected = try {
        if current {
          require_current_schema(pool)
        } else {
          initialize_db(pool)
        }
        false
      } catch {
        @domain.BadRequest(message~) =>
          message.contains("api") &&
          message.contains("twirp") &&
          message.contains("docs/api.md#reserved-namespace-recovery")
        err => raise err
      }
      assert_true(rejected)
    }
    {
      assert_eq(
        (pool.query_one(select_repository_sql).get_name("n") : Int64),
        4L,
      )
      ignore(pool.execute(rename_api_team_sql))
      ignore(pool.execute(rename_twirp_team_sql))
    }
    initialize_db(pool)
    ignore(pool.execute(insert_invitation_sql))
    let rejected = try {
      initialize_db(pool)
      false
    } catch {
      @domain.BadRequest(message~) => message.contains("api")
      err => raise err
    }
    assert_true(rejected)
    ignore(pool.execute(update_invitation_sql))
    initialize_db(pool)
  })
}
